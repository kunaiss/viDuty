-- viDuty: playing clips (scripted anims) on people, for police_arrest
-- (require("viduty/clips"); Clips.new(call, log, anims)). Designs and native
-- notes: docs\superpowers\specs\2026-12-08-arrest-anims-design.md and
-- ...-anims-re.md (the params buffer). `anims` false: no clips at all.
local Clips = {}

local BLEND_OUT = 8.0
local BLEND_S = 0.25 -- a clip's blend in and blend out, seconds
-- Your feet: the two lowest bones of the player standing (live).
local FOOT_BONES = { 6, 43 }
local LOWER_WAIT = 30 -- your clip's progress not read by then: it never played
local LOWER_OUT = 0.05 -- once it stops, you're set back up to your height by this much a tick
local LOWER_HOLD = 0.15 -- your feet this far above the lift at full blend: leg IK is still on
local LOWER_OFF = 3 -- that many such ticks: you're held LOWER_HOLD under the lift instead

export type At = { x: number, y: number, z: number, deg: number }
-- A pair of clips: theirs and yours, from one dict, and how much higher than
-- standing yours holds your feet (lift, metres).
export type Pair = { dict: number, them: number, you: number, seconds: number, behind: number, lift: number }

type Call = (name: string, sig: string, ...any) -> (boolean, any, any, any)

function Clips.new(call: Call, log: (string) -> (), anims: boolean)
	local kit = {}
	-- Whether a dict is in the game is asked once.
	local dict_exists: { [number]: boolean } = {}

	local function position(entity: string): (number?, number?, number?)
		local ok, x, y, z = call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", entity, true)
		if not ok or type(x) ~= "number" then
			return nil, nil, nil
		end
		return x, y, z
	end

	-- "ready", "loading" (asked for now if `request`), or "missing".
	function kit.ready(dict: number, request: boolean): string
		if not anims then
			return "missing"
		end
		local known = dict_exists[dict]
		if known == nil then
			local ok, yes = call("STREAMING::DOES_ANIM_DICT_EXIST", "u32->b", dict)
			known = ok and yes == true
			dict_exists[dict] = known
			if not known then
				log(string.format("no clips: dict %08X isn't in the game", dict))
			end
		end
		if not known then
			return "missing"
		end
		local ok, loaded = call("STREAMING::HAS_ANIM_DICT_LOADED", "u32->b", dict)
		if ok and loaded == true then
			return "ready"
		end
		if request then
			call("STREAMING::REQUEST_ANIM_DICT", "u32->", dict)
		end
		return "loading"
	end

	-- PLAY_ENTITY_SCRIPTED_ANIM's params, as the RE (section 4.2) lays them out.
	local function anim_params(dict: number, clip: number, flags: number, at: At?, no_leg_ik: boolean?): buffer
		local b = buffer.create(0x90) -- zero-filled; 0x00-0x07 is never read
		buffer.writeu32(b, 0x08, dict)
		buffer.writeu32(b, 0x0C, clip)
		buffer.writef32(b, 0x14, 1.0)
		buffer.writef32(b, 0x18, 1.0)
		-- Blend in/out are seconds: with 8.0 any clip under 8 s starts blending out at once.
		buffer.writef32(b, 0x20, BLEND_S)
		buffer.writef32(b, 0x24, BLEND_S)
		buffer.writef32(b, 0x50, -1.0) -- the game's own default
		buffer.writei32(b, 0x28, -1) -- play time: -1 = the whole clip (game default); 0 ends it at once
		if bit32.band(flags, 0x20) ~= 0 then
			buffer.writeu32(b, 0x38, 1) -- anim flag bit 0 is what loops the clip
		end
		-- No anim flag 0x1000 (GTA V's AF_EXTRACT_INITIAL_OFFSET) on paired clips: it changed nothing
		-- live; both people still start on the shared start point.
		buffer.writeu32(b, 0x40, flags) -- player flags: 0x20 looped
		if no_leg_ik then
			buffer.writeu32(b, 0x48, 1) -- IK flags: bit 0 is AIK_DISABLE_LEG_IK in the game's own table
		end
		if at ~= nil then
			buffer.writef32(b, 0x58, at.x)
			buffer.writef32(b, 0x5C, at.y)
			buffer.writef32(b, 0x60, at.z)
			buffer.writef32(b, 0x70, at.deg) -- rotation in degrees, about z
		end
		-- 0x88 stays 0: it lands inverted in the task at +0x118, and only then does
		-- the clip lookup use the dict store REQUEST_ANIM_DICT loads into (RE 2026-12-08).
		return b
	end

	function kit.play(ped: string, dict: number, clip: number, flags: number, at: At?, no_leg_ik: boolean?): boolean
		return (call("TASK::PLAY_ENTITY_SCRIPTED_ANIM", "h,buf->", ped, anim_params(dict, clip, flags, at, no_leg_ik)))
	end

	function kit.playing(ped: string, dict: number, clip: number): boolean
		local ok, on = call("ENTITY::IS_ENTITY_PLAYING_ANIM", "h,u32,u32,i32->b", ped, dict, clip, 1)
		return ok and on == true
	end

	function kit.stop(ped: string, dict: number, clip: number)
		call("TASK::STOP_ANIM_TASK", "h,u32,u32,f32->", ped, dict, clip, BLEND_OUT)
	end

	-- Where someone is and which way they face (headings are radians).
	function kit.place(entity: string): At?
		local x, y, z = position(entity)
		local ok, h = call("ENTITY::GET_ENTITY_HEADING", "h->f32", entity)
		if x == nil or y == nil or z == nil or not ok or type(h) ~= "number" then
			return nil
		end
		return { x = x, y = y, z = z, deg = math.deg(h) }
	end

	-- How high someone's feet are (the lower one). Past the last bone the game gives 0, 0, 0.
	function kit.feet_z(ped: string): number?
		local low: number? = nil
		for _, bone in FOOT_BONES do
			local ok, x, y, z = call("ENTITY::GET_WORLD_POSITION_OF_ENTITY_BONE", "h,i32->v3", ped, bone)
			if not ok or type(z) ~= "number" or (x == 0 and y == 0 and z == 0) then
				return nil
			end
			low = if low == nil then z else math.min(low, z)
		end
		return low
	end

	-- Your feet kept on the ground while your cuff clip plays (pair.lift). The clip is
	-- given with leg IK off, so your body follows your height (with it on no set worked live):
	-- - each tick you're set under where the game left you by how far your feet are above where
	--   they stood, at most the clip's lift;
	-- - if at full blend that would be LOWER_HOLD or more over the lift (leg IK still on), from
	--   the LOWER_OFF'th such tick you're held that far under the lift;
	-- - once the clip's progress (0-1; 0 when not playing) stops, back up a step a tick.
	type Lowering = {
		me: string,
		clips: Pair,
		z0: number, -- your height when the clip was given
		ground: number, -- your feet's height then
		n: number, -- ticks since
		read: number, -- the clip's progress at the last read; 0 before the first
		lost: number, -- ticks since it stopped reading
		set: number, -- how far under z0 you were last set
		off: number, -- full-blend ticks your feet were LOWER_HOLD or more over the lift
	}
	local lowering: Lowering? = nil

	-- Starts keeping your feet down for your clip of `pair`, given at height z0
	-- with your feet at `ground`.
	function kit.lower(me: string, pair: Pair, z0: number, ground: number)
		lowering = { me = me, clips = pair, z0 = z0, ground = ground, n = 0, read = 0, lost = 0, set = 0, off = 0 }
	end

	-- Every tick.
	function kit.step_lowering()
		local s = lowering
		if s == nil then
			return
		end
		s.n += 1
		local ease = BLEND_S / s.clips.seconds
		local ok, p = call("ENTITY::GET_ENTITY_ANIM_CURRENT_TIME", "h,u32,u32->f32", s.me, s.clips.dict, s.clips.you)
		if ok and type(p) == "number" and p > 0 then
			s.read, s.lost = p, 0
		elseif s.read > 0 then
			s.lost += 1
		else
			if s.n > LOWER_WAIT then
				lowering = nil -- your clip never played
			end
			return
		end
		if s.lost > 0 and (s.set <= 0 or s.lost > LOWER_WAIT) then
			lowering = nil -- back at your own height
			return
		end
		local x, y, z = position(s.me)
		local feet = kit.feet_z(s.me)
		if x == nil or y == nil or z == nil or feet == nil then
			return
		end
		local lift = s.clips.lift
		local want = s.set - LOWER_OUT
		if s.lost == 0 then
			want = s.z0 - z + feet - s.ground
			if want >= lift + LOWER_HOLD and s.read >= ease and s.read <= 1 - ease then
				s.off += 1
			end
		end
		s.set = if s.lost > 0 then math.max(want, 0) elseif s.off >= LOWER_OFF then lift + LOWER_HOLD else math.clamp(want, 0, lift)
		-- The bools are keep tasks, keep IK, warp: with keep tasks off the first call ended your clip (live).
		call("ENTITY::SET_ENTITY_COORDS_NO_OFFSET", "h,v3,b,b,b,f32->", s.me, x, y, s.z0 - s.set, true, false, false, 0.0)
	end

	return kit
end

return Clips

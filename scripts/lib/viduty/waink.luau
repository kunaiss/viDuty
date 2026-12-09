--!strict
-- Police mod: scan people with the phone's WAiNK app. The game's WAiNK only
-- reads vehicles; on duty, holding its scan button (RB / R1) on a person runs
-- their ID the way Ask for ID does, so the scan and a later Ask for ID show
-- the same name, date of birth and warrant check (police_duty keeps them).
-- The answer comes up in the mod's hint box, titled WAiNK: someone wanted
-- shows their ID as Ask for ID gives it, anyone else only a Doe name
-- (people.scan_text, in police_duty). Aimed at a person, the WAiNK IT
-- button and the brackets in the middle light up the way they do on a car
-- (a picture of the lit text, waink_lit.png, and lines, drawn on VISE's HUD
-- overlay over the game's own). While the button is held
-- on a person, a ring drawn on VISE's HUD overlay fills up the way WAiNK's
-- own button ring does on a car (VISE can't fill the phone's own ring).
--
-- WAiNK being open is read from the buttons the game uses for it: holding
-- D-pad Up opens it, B / Circle closes it. VISE can't read the phone's
-- screens yet (its phone surfaces are NOT_SUPPORTED: the phone is script-heap
-- objects owned by the cellphone script), so this is a guess that follows the
-- game's own prompts ("Hold [D-pad up] to use the WAiNK app", "WAiNK IT" on
-- R1 / RB, "BACK" on Circle / B). On a keyboard: Up arrow, Q and Backspace,
-- the keys VISE's mouse-and-keyboard bridge gives those buttons.
--
-- The person scanned is the one nearest the middle of the screen, within
-- SCAN_M of you and inside SCAN_RADIUS of the middle (screen units, 0-1).
-- A vehicle under the crosshair is left to the game's own scan.
--
-- Works with the other scripts through vise.events only (handles as hex):
--   in:  police.duty {on, ped_type}     on duty, and the people type for the
--                                       entity search
--   out: police.scan_ask {person}       police_duty shows their ID in the
--                                       hint box, titled WAiNK
--        police.ask_stopped             on load: police_duty answers with
--                                       police.duty
--
-- Natives: the ones the other parts use to find people near a point (an
-- itemset of entities), GRAPHICS::GET_SCREEN_COORD_FROM_WORLD_COORD (in
-- VISE's verified list for 1.0.2.1) to place them on screen. When WAiNK
-- opens or closes, the log also shows what the game's phone natives
-- (MOBILE::_IS_CELL_CAM_ACTIVE_FOR_PED, MOBILE::_IS_PED_MOBILE_PHONE_ACTIVE)
-- say, so a live run can tell whether they can replace the button guess.
-- Their signatures are not verified yet; they are only logged.

local Util = require("viduty/util")

return function(vise: any)
local OPEN_HOLD_MS = 400 -- holding D-pad Up this long opens WAiNK
local SCAN_HOLD_MS = 1000 -- holding scan this long scans (the ring fills over it)
local OPEN_FOR_MS = 120000 -- a WAiNK we didn't see close is taken as closed after this
local SCAN_M = 25.0 -- how far away a person can be scanned
local SCAN_RADIUS = 0.08 -- how far from the middle of the screen (0-1 units)
local SCREEN_MIDDLE = 0.5
-- The ring sits on the grey ring round WAiNK IT's RB button, bottom right.
-- Measured on a full 2560x1440 frame: middle 72 px from the right edge and
-- 127 px from the bottom, grey band 22-27 px out. Kept as parts of the
-- screen's height, so it follows the corner at other sizes and shapes.
local RING_RIGHT = 72 / 1440 -- middle, from the right edge
local RING_BOTTOM = 127 / 1440 -- middle, from the bottom
local RING_R = 24.6 / 1440 -- middle of the grey band
local RING_THICKNESS = 5.5 / 1440 -- the band's width
local RING_SEGMENTS = 64
-- The lit WAiNK IT text and RB pill: waink_lit.png, cut from a lit 2560x1440
-- frame (182x52 px), drawn with its top left 230 px from the right edge and
-- 152 px from the bottom. Path from VISE's scripts folder.
local LIT_IMAGE = "lib/viduty/waink_lit.png"
local LIT_W, LIT_H = 182 / 1440, 52 / 1440
local LIT_RIGHT, LIT_BOTTOM = 230 / 1440, 152 / 1440
-- The brackets in the middle, lit: 80x46 px round the middle of the screen,
-- 17 px arms, 2 px lines, the lit grey (137 of 255 under WAiNK's dimming).
local BRACKET_HALF_W, BRACKET_HALF_H = 40 / 1440, 23 / 1440
local BRACKET_ARM = 17 / 1440
local BRACKET_THICKNESS = 2 / 1440
local LIT_GREY = 137 / 255
local HOVER_EVERY_MS = 150 -- how often the person under the crosshair is looked for
local DEFAULT_W, DEFAULT_H = 1920, 1080 -- when the game doesn't say
-- VISE draws its overlay at the size of the game's window (its swap chain),
-- which scripts can't read. GRAPHICS::GET_ACTUAL_SCREEN_RESOLUTION can give
-- the game's render size instead (3840x2160 on a 2560x1440 borderless
-- screen, seen 2026-12-09), which puts the ring off screen. Set this to your
-- screen's size ("2560x1440") when the ring doesn't show; nil asks the game.
local HUD_SIZE: string? = nil

local open_pad, open_key = "DPAD_UP", "UP"
local scan_pad, scan_key = "RB", "Q"
local back_pads, back_keys = { "B" }, { "BACKSPACE", "ESC" }

local on_duty = false
local ped_type: number? = nil
local open = false
local open_since = 0
local open_held_ms = 0
local scan_held_ms = 0
local scanned_this_hold = false
local hold_target: string? = nil -- the person the scan button went down on
local hover_left = 0 -- ms until the next look for a person under the crosshair
local hovering = false -- a person is under the crosshair
-- Read by the HUD callback (the render thread): how full the ring is, 0-1,
-- or -1 when it's hidden; the screen size in pixels.
local ring_fill = -1
local lit = false -- the WAiNK IT button and the brackets are lit
local screen_w, screen_h = DEFAULT_W, DEFAULT_H
-- For the saved status (waink.ring): HUD frames seen, frames the ring was
-- drawn on, and where its middle was last drawn.
local hud_frames, ring_frames = 0, 0
local ring_at = "none"

local function log(message: string)
	vise.log("police_waink: " .. message)
end

local warned: { [string]: boolean } = {}
local function call(name: string, sig: string, ...: any): (boolean, any, any, any)
	local ok, a, b, c = pcall(vise.native.call, name, sig, ...)
	if not ok then
		if not warned[name] then
			warned[name] = true
			log(name .. " failed: " .. tostring(a))
		end
		return false, nil, nil, nil
	end
	return true, a, b, c
end

local function input_down(pad: string, key: string): boolean
	local input = vise.input
	if input == nil then
		return false
	end
	local ok_pad, pad_down = pcall(input.pad_is_down, pad)
	if ok_pad and pad_down == true then
		return true
	end
	local ok_key, key_down = pcall(input.is_down, key)
	return ok_key and key_down == true
end

-- Back pressed since the last step (its own edge, from the held state).
local back_was_down = true -- a Back already held when the mod loads is not a press
local function back_pressed(): boolean
	local down = false
	for i, pad in back_pads do
		if input_down(pad, back_keys[i]) then
			down = true
		end
	end
	for i = #back_pads + 1, #back_keys do
		if input_down("", back_keys[i]) then
			down = true
		end
	end
	local pressed = down and not back_was_down
	back_was_down = down
	return pressed
end

local function player_ped(): string?
	local ok, ped = call("PLAYER::PLAYER_PED_ID", "->h")
	if ok and vise.native.handle_valid(ped) then
		return ped
	end
	return nil
end

local function position(entity: string): (number?, number?, number?)
	local ok, x, y, z = call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", entity, true)
	if ok and type(x) == "number" then
		return x, y, z
	end
	return nil, nil, nil
end

-- The people within SEARCH_M of a point (as police_dispatch finds them).
local function people_near(x: number, y: number, z: number): { string }
	local list: { string } = {}
	local kind = ped_type
	if kind == nil then
		return list
	end
	local ok_set, set = call("ITEMSETS::CREATE_ITEMSET", "b->i32", true)
	if not ok_set then
		return list
	end
	if call("ENTITY::_GET_ENTITIES_NEAR_POINT", "v3,f32,i32,i32->i32", x, y, z, SCAN_M, set, kind) then
		local ok_n, n = call("ITEMSETS::GET_ITEMSET_SIZE", "i32->i32", set)
		for i = 0, (if ok_n then n else 0) - 1 do
			local ok_item, item = call("ITEMSETS::GET_INDEXED_ITEM_IN_ITEMSET", "i32,i32->i32", i, set)
			if ok_item then
				local ok_ped, person = call("MISC::_GET_PED_FROM_INDEXED_ITEM", "i32->h", item)
				if ok_ped and vise.native.handle_valid(person) then
					table.insert(list, person)
				end
			end
		end
	end
	call("ITEMSETS::DESTROY_ITEMSET", "i32->", set)
	return list
end

-- Where a point is on screen (0-1 each way), or nil when it's off screen.
local screen_x = buffer.create(4)
local screen_y = buffer.create(4)
local function on_screen(x: number, y: number, z: number): (number?, number?)
	buffer.writef32(screen_x, 0, -1)
	buffer.writef32(screen_y, 0, -1)
	local ok, shown = call("GRAPHICS::GET_SCREEN_COORD_FROM_WORLD_COORD", "v3,buf,buf->b", x, y, z, screen_x, screen_y)
	if not ok or shown ~= true then
		return nil, nil
	end
	return buffer.readf32(screen_x, 0), buffer.readf32(screen_y, 0)
end

-- The living person nearest the middle of the screen, if one is close enough
-- to it. Their middle is used, not their feet.
local function target(me: string): string?
	local x, y, z = position(me)
	if x == nil or y == nil or z == nil then
		return nil
	end
	local best: string? = nil
	local best_d = SCAN_RADIUS
	for _, person in people_near(x, y, z) do
		if person ~= me then
			local ok_human, human = call("PED::IS_PED_HUMAN", "h->b", person)
			local ok_dead, dead = call("ENTITY::IS_ENTITY_DEAD", "h->b", person)
			if ok_human and human == true and not (ok_dead and dead == true) then
				local px, py, pz = position(person)
				if px ~= nil and py ~= nil and pz ~= nil then
					local sx, sy = on_screen(px, py, pz + 0.3)
					if sx ~= nil and sy ~= nil then
						local d = math.sqrt((sx - SCREEN_MIDDLE) ^ 2 + (sy - SCREEN_MIDDLE) ^ 2)
						if d < best_d then
							best, best_d = person, d
						end
					end
				end
			end
		end
	end
	return best
end

-- What the game's phone natives say (logged only, see the top).
local function phone_says(me: string): string
	local ok_cam, cam = call("MOBILE::_IS_CELL_CAM_ACTIVE_FOR_PED", "h->b", me)
	local ok_phone, phone = call("MOBILE::_IS_PED_MOBILE_PHONE_ACTIVE", "h->b", me)
	return string.format("cell cam %s, phone %s", if ok_cam then tostring(cam) else "?",
		if ok_phone then tostring(phone) else "?")
end

local function set_open(now: boolean, why: string)
	if open == now then
		return
	end
	open = now
	open_since = 0
	scan_held_ms = 0
	scanned_this_hold = false
	hold_target = nil
	ring_fill = -1
	hovering = false
	lit = false
	hover_left = 0
	local me = player_ped()
	log(string.format("WAiNK %s (%s)%s", if now then "open" else "closed", why,
		if me ~= nil then "; " .. phone_says(me) else ""))
end

vise.events.on("police.duty", function(p: any)
	if type(p) ~= "table" then
		return
	end
	if type(p.ped_type) == "number" then
		ped_type = p.ped_type
	end
	on_duty = p.on == true
end)

if not vise.native.available() then
	log("natives are not available, the mod does nothing")
	return
end

-- One step a tick: the buttons, then a scan.
local function step(dt: number)
	-- Open and closed, from the buttons.
	if input_down(open_pad, open_key) then
		open_held_ms += dt
		if open_held_ms >= OPEN_HOLD_MS then
			set_open(true, "held up")
		end
	else
		open_held_ms = 0
	end
	local back = back_pressed()
	if open then
		open_since += dt
		if back then
			set_open(false, "back")
		elseif open_since >= OPEN_FOR_MS then
			set_open(false, "timed out")
		end
	end
	if not open or not on_duty then
		scan_held_ms = 0
		scanned_this_hold = false
		hold_target = nil
		ring_fill = -1
		hovering = false
		lit = false
		return
	end

	-- Lit while a person is under the crosshair, looked for every
	-- HOVER_EVERY_MS (not while the scan button is held: then it's the person
	-- the button went down on).
	if scan_held_ms == 0 then
		hover_left -= dt
		if hover_left <= 0 then
			hover_left = HOVER_EVERY_MS
			local me = player_ped()
			hovering = me ~= nil and target(me) ~= nil
		end
	end

	-- Scanning: the person is picked when the button goes down, the ring
	-- fills while it's held, and once full they're scanned if they're still
	-- the one in the middle. Once per hold.
	if input_down(scan_pad, scan_key) then
		if scan_held_ms == 0 then
			local me = player_ped()
			hold_target = if me ~= nil then target(me) else nil
			if hold_target == nil then
				log("scan: no one in the middle of the screen")
			end
		end
		scan_held_ms += dt
		local person = hold_target
		hovering = person ~= nil
		if person ~= nil and not scanned_this_hold then
			ring_fill = math.min(scan_held_ms / SCAN_HOLD_MS, 1)
			if scan_held_ms >= SCAN_HOLD_MS then
				scanned_this_hold = true
				open_since = 0 -- still using it
				local me = player_ped()
				if me ~= nil and target(me) == person then
					log("scanned a person")
					vise.events.emit("police.scan_ask", { person = Util.to_hex(person) })
				else
					log("scan: they moved out of the middle")
				end
			end
		else
			ring_fill = -1
		end
	else
		scan_held_ms = 0
		scanned_this_hold = false
		hold_target = nil
		ring_fill = -1
	end
	lit = hovering
end

-- The screen size, once: GRAPHICS::GET_ACTUAL_SCREEN_RESOLUTION writes two
-- ints. Not in VISE's verified list; a failed or odd answer keeps 1920x1080.
local function read_screen()
	local sw, sh = string.match(HUD_SIZE or "", "^(%d+)x(%d+)$")
	if sw ~= nil and sh ~= nil then
		screen_w, screen_h = tonumber(sw) :: number, tonumber(sh) :: number
		log(string.format("screen %dx%d for the scan ring (HUD_SIZE)", screen_w, screen_h))
		return
	end
	local bw, bh = buffer.create(4), buffer.create(4)
	local ok = call("GRAPHICS::GET_ACTUAL_SCREEN_RESOLUTION", "buf,buf->", bw, bh)
	local w, h = buffer.readi32(bw, 0), buffer.readi32(bh, 0)
	if ok and w >= 640 and h >= 360 and w <= 16384 and h <= 16384 then
		screen_w, screen_h = w, h
	end
	log(string.format("screen %dx%d for the scan ring", screen_w, screen_h))
end

-- The ring, every rendered frame while it's showing: the filled part of the
-- game's grey ring, white, clockwise from the top.
local ui = vise.ui
if ui ~= nil and ui.on_hud ~= nil then
	ui.on_hud(function()
		hud_frames += 1
		if lit then
			local h = screen_h
			if ui.draw_image ~= nil then
				ui.draw_image(LIT_IMAGE, screen_w - LIT_RIGHT * h, h - LIT_BOTTOM * h, LIT_W * h, LIT_H * h, 1, 1, 1, 1)
			end
			local cx, cy = screen_w / 2, h / 2
			local hw, hh, arm = BRACKET_HALF_W * h, BRACKET_HALF_H * h, BRACKET_ARM * h
			local t = math.max(BRACKET_THICKNESS * h, 1.5)
			local g = LIT_GREY
			for _, sx in { -1, 1 } do
				for _, sy in { -1, 1 } do
					local x, y = cx + sx * hw, cy + sy * hh
					ui.draw_line(x, y, x - sx * arm, y, g, g, g, 1, t)
					ui.draw_line(x, y, x, y - sy * arm, g, g, g, 1, t)
				end
			end
		end
		local fill = ring_fill
		if fill < 0 then
			return
		end
		local cx, cy = screen_w - RING_RIGHT * screen_h, screen_h - RING_BOTTOM * screen_h
		ring_frames += 1
		ring_at = string.format("%.0f,%.0f r%.1f fill %.2f", cx, cy, RING_R * screen_h, fill)
		local r = RING_R * screen_h
		local thick = math.max(RING_THICKNESS * screen_h, 2)
		local lit = math.floor(fill * RING_SEGMENTS + 0.5)
		for i = 0, lit - 1 do
			local a1 = (i / RING_SEGMENTS) * 2 * math.pi - math.pi / 2
			local a2 = ((i + 1) / RING_SEGMENTS) * 2 * math.pi - math.pi / 2
			local x1, y1 = cx + r * math.cos(a1), cy + r * math.sin(a1)
			local x2, y2 = cx + r * math.cos(a2), cy + r * math.sin(a2)
			ui.draw_line(x1, y1, x2, y2, 1, 1, 1, 1, thick)
		end
	end)
else
	log("this VISE has no HUD overlay: scans work, without the ring")
end

-- The ring's status, saved every STATUS_MS so a run can be checked from the
-- save file (scripts\.data\viduty.json, key waink.ring).
local STATUS_MS = 2000
local status_left = 0
local last_status = ""
local function save_status(dt: number)
	status_left -= dt
	if status_left > 0 then
		return
	end
	status_left = STATUS_MS
	local text = string.format("ui=%s screen=%dx%d hud_frames=%d ring_frames=%d last=%s",
		tostring(ui ~= nil and ui.on_hud ~= nil), screen_w, screen_h, hud_frames, ring_frames, ring_at)
	if text ~= last_status then
		last_status = text
		pcall(vise.storage.set, "ring", text)
	end
end

local first = true
vise.on_tick(function(dt_seconds: number?)
	if first then
		first = false
		read_screen()
		vise.events.emit("police.ask_stopped", {}) -- police_duty answers with police.duty
	end
	local dt = if type(dt_seconds) == "number" then dt_seconds * 1000 else 16
	dt = math.clamp(dt, 1, 250)
	step(dt)
	save_status(dt)
end)
end

--!strict
-- Police mod: scan people with the phone's WAiNK app. The game's WAiNK only
-- reads vehicles; on duty, holding its scan button (RB / R1) on a person runs
-- their ID the way Ask for ID does, so the scan and a later Ask for ID show
-- the same name, date of birth and warrant check (police_duty keeps them).
-- The answer comes up in the mod's hint box, titled WAiNK.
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
local SCAN_HOLD_MS = 500 -- holding scan this long scans
local OPEN_FOR_MS = 120000 -- a WAiNK we didn't see close is taken as closed after this
local SCAN_M = 25.0 -- how far away a person can be scanned
local SCAN_RADIUS = 0.08 -- how far from the middle of the screen (0-1 units)
local SCREEN_MIDDLE = 0.5
local STEP_MS = 50 -- how often the buttons are read (vise.wait, as police_duty's loop)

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

-- Back pressed since the last step (its own edge: the steps are STEP_MS
-- apart, so VISE's per-tick just_pressed could be missed).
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

-- One step every STEP_MS: the buttons, then a scan.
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
		return
	end

	-- Scanning: once per hold.
	if input_down(scan_pad, scan_key) then
		scan_held_ms += dt
		if scan_held_ms >= SCAN_HOLD_MS and not scanned_this_hold then
			scanned_this_hold = true
			open_since = 0 -- still using it
			local me = player_ped()
			local person = if me ~= nil then target(me) else nil
			if person ~= nil then
				log("scanned a person")
				vise.events.emit("police.scan_ask", { person = Util.to_hex(person) })
			else
				log("scan: no one in the middle of the screen")
			end
		end
	else
		scan_held_ms = 0
		scanned_this_hold = false
	end
end

vise.on_tick(function()
	vise.events.emit("police.ask_stopped", {}) -- police_duty answers with police.duty
	while true do
		vise.wait(STEP_MS)
		step(STEP_MS)
	end
end)
end

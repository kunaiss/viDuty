-- viDuty: the game's status text (bottom right) and hint box, for one script
-- (require("viduty/hud"); Hud.new(call, log, vise)). Only police_duty shows the
-- hint box: other scripts ask it to with the event police.notify.
--
-- Going on or off duty shows the game's hint box until you press its accept
-- control (A / Cross; Backspace on a keyboard), switch again, or the game
-- clears it. With the box up only INPUT_FEED_MESSAGE_ACCEPT reads A for
-- scripts. Needs VISE::_SHOW_HINT with 0 seconds = until cleared; without
-- it the status text says it instead.
local Hud = {}

-- What closes the hint box: the game's accept control for feed messages, as
-- the game maps it (A on Xbox, Cross on PlayStation). The only input action
-- that still reads while the box is up. Its action is the joaat hash of the
-- name, which is in the exe's table of input actions.
local PLAYER_CONTROL = 0 -- PAD control index for the player's controls
local ACCEPT_ACTION = vise.joaat("INPUT_FEED_MESSAGE_ACCEPT") -- 0x79767699
Hud.ACCEPT_TOKEN = "~INPUT_FEED_MESSAGE_ACCEPT~" -- the game draws this as the button
local DISMISS_KEY = "BACKSPACE" -- keyboard fallback, not shown in the box
local NOTICE_MS = 3000 -- how long a status text line stays
local HINT_UNTIL_CLEARED = 0 -- VISE::_SHOW_HINT seconds: stay up until cleared
local HINT_TYPE = 7 -- the game's HUD message type for its hint box
-- Game text: the HUD reads a game string object whose flags byte is at 0x14
-- (zero: the characters are stored in the object) and whose characters start
-- at 0x28. HUD::_BUSYSPINNER_SET_TEXT reads nothing else and copies the text.
local GAME_TEXT_CHARS = 0x28

-- A game string object holding `text` (see GAME_TEXT_CHARS).
function Hud.game_text(text: string): buffer
	local b = buffer.create(GAME_TEXT_CHARS + #text + 1) -- zero-filled
	buffer.writestring(b, GAME_TEXT_CHARS, text)
	return b
end

-- Text for VISE natives: UTF-8 ending in a zero byte.
function Hud.c_text(text: string): buffer
	local b = buffer.create(#text + 1) -- zero-filled
	buffer.writestring(b, 0, text)
	return b
end

type Call = (name: string, sig: string, ...any) -> (boolean, any)

-- `v` is the script's own vise (so a test's fake game reaches this module too).
function Hud.new(call: Call, log: (string) -> (), v: any)
	local vise = v
	-- Time left on our notice, in ms; 0 when we are not showing one.
	local notice_left = 0
	-- Our hint box: the game's message id (0: none).
	local hint_id = 0
	-- Whether the accept control was down at the last tick while the box was up;
	-- nil until the first look, so a button already held when the box appears
	-- doesn't close it.
	local accept_down: boolean? = nil
	local hint_missing = false -- this VISE can't show the hint box
	-- A hint the previous load of this file left up; taken down on the first check.
	local stale_hint = vise.storage.get("hint_id")

	local hud = {}

	-- Shows `text` in the game's status text for NOTICE_MS.
	function hud.status_text(text: string)
		if buffer == nil then
			return
		end
		local ok_on, on = call("HUD::BUSYSPINNER_IS_ON", "->b")
		if not ok_on or (on and notice_left <= 0) then
			return -- the game is using it (saving, loading): leave it alone
		end
		if call("HUD::_BUSYSPINNER_SET_TEXT", "buf->", Hud.game_text(text)) then
			notice_left = NOTICE_MS
			-- So a reload of this file part-way through still takes it off.
			vise.storage.set("notice_showing", true)
		end
	end

	-- Takes our hint box down, if it is up.
	function hud.clear_hint()
		if hint_id ~= 0 then
			call("HUD::_CLEAR_MESSAGE_REQUEST", "i32,i32->", HINT_TYPE, hint_id)
		end
		hint_id = 0
		accept_down = nil
		vise.storage.remove("hint_id")
	end

	-- Shows the game's hint box until clear_hint. False when it can't (no
	-- VISE::_SHOW_HINT, or the game turned the hint down).
	function hud.show_hint(title: string, body: string): boolean
		if buffer == nil or hint_missing then
			return false
		end
		hud.clear_hint()
		local ok, id = pcall(
			vise.native.call,
			"VISE::_SHOW_HINT",
			"buf,buf,f32,u32,u32,u32,u32->i32",
			Hud.c_text(title),
			Hud.c_text(body),
			HINT_UNTIL_CLEARED,
			0, 0, 0, 0
		)
		if not ok then
			hint_missing = true
			log("the game's hint box is not available (" .. tostring(id) .. "); using the status text")
			return false
		end
		if id == 0 then
			log("the game turned the hint box down; using the status text")
			return false
		end
		hint_id = id
		-- So a reload of this file part-way through still takes it down.
		vise.storage.set("hint_id", id)
		log(string.format("hint box up (game message %d)", id))
		return true
	end

	-- Tells the player about a change: the hint box, else the status text.
	function hud.notify(title: string, body: string)
		if not hud.show_hint(title, body) then
			hud.status_text(title)
		end
	end

	-- Takes a hint box left by the previous load down, and counts the status
	-- text down, taking it off when its time is up. (Our hint box stays until
	-- it's closed.)
	function hud.notice_tick(elapsed_ms: number)
		if type(stale_hint) == "number" and stale_hint ~= 0 then
			if hint_id == 0 then
				hint_id = stale_hint
				hud.clear_hint()
			end
			stale_hint = nil
		end

		if notice_left <= 0 then
			if vise.storage.get("notice_showing") == true then
				-- Left on screen by the previous load of this file.
				call("HUD::BUSYSPINNER_OFF", "->")
				vise.storage.remove("notice_showing")
			end
			return
		end
		notice_left -= elapsed_ms
		if notice_left <= 0 then
			notice_left = 0
			call("HUD::BUSYSPINNER_OFF", "->")
			vise.storage.remove("notice_showing")
		end
	end

	function hud.showing(): boolean
		return hint_id ~= 0
	end

	-- Every tick while the box is up: closes it on a press of the accept
	-- control or Backspace, and says which ("the accept control",
	-- "Backspace"); nil while it stays up.
	function hud.accept(): string?
		-- A press is the control going down since the last tick; polling
		-- "pressed" doesn't miss a tap shorter than a tick, as "just pressed" can.
		local ok, down = call("PAD::IS_CONTROL_PRESSED", "i32,u32->b", PLAYER_CONTROL, ACCEPT_ACTION)
		local by: string? = nil
		if ok then
			if down == true and accept_down == false then
				by = "the accept control"
			end
			accept_down = down == true
		end
		if by == nil and vise.input.just_pressed(DISMISS_KEY) then
			by = "Backspace"
		end
		if by ~= nil then
			log(string.format("hint box closed with %s (game message %d)", by, hint_id))
			hud.clear_hint()
		end
		return by
	end

	return hud
end

return Hud

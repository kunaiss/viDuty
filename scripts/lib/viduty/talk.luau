-- Police mod: the talk list. On a person you've stopped (police_duty's Order),
-- Interact (police_interact) or the lock-on "Talk" row opens the game's own
-- list menu (the fridge-style vertical list) in the middle of the screen:
-- Ask for ID, Frisk, Ask where they're going, Let them go, Arrest, Give a
-- ticket; for someone cuffed the 5th row is Escort and the 6th, Uncuff,
-- takes the cuffs off but keeps
-- them stopped. Give a ticket opens a second list, the offences with their
-- fines: A on one says so on screen and lets the person go, B goes back.
-- D-pad to move, A to choose, B to close. Stopping someone doesn't open it
-- by itself. Design:
-- docs\superpowers\specs\2026-12-08-talk-list-design.md and
-- 2026-12-08-warrants-tickets-design.md; the list's natives:
-- docs\superpowers\specs\2026-12-08-list-ui-re.md (section 9: seen live).
--
-- Works with police_duty through vise.events only (handles as hex strings):
--   in:  police.talk {person}                 open the list on that person
--        police.let_go {person}               they're gone: close for good
--        police.driver {person, on}           a pulled-over driver still seated
--                                             (police_traffic): the driver's rows
--        police.hold / police.unhold {person} cuffed or not: the 4th row
--                                             reads Escort for someone cuffed
--        police.hint_closed                   a result was read: open again
--        police.hint_state {up}               the answer to police.hint_ask:
--                                             with a hint box up the list waits
--        police.talk_here                     answered, so police_duty knows
--                                             the list is here ("Talk" on the
--                                             lock-on row instead of "Frisk")
--   out: police.ticket {person, offence}      a ticket given (police_dispatch counts it)
--        police.traffic_pick {button, person} licence / plate / out, for police_traffic
--        police.hint_ask                      before opening: is a hint box up?
--        police.pick {button, person}         id / frisk / let_go, which
--                                             police_duty does as if pressed
--                                             (let_go also after a ticket)
--        police.arrest {person}               for the arrest script
--        police.uncuff {person}               Uncuff on someone cuffed
--        police.escort {person, on = true}    Escort on someone cuffed: hold
--                                             them by the arm (police_arrest)
--        police.ask_stopped                   on load: police_duty answers with
--                                             police.hold for the cuffed
--
-- Rows need a localized text made from a label the game has; our words go on
-- five borrowed labels (VISE::_SET_TEXT_LABEL) only while the list is open.
-- Every native here was traced first (tools\re\calltrace.ps1, depth 4) and
-- ran live in tools\list_probe.luau on 2026-12-08.
--
-- Not pinned to the person: a pinned list puts the highlighted row on the
-- person's position on screen, which was off screen or at the very bottom
-- (rows cut off) in the live test of 2026-12-08. The plain list is always
-- in the middle.

return function(vise: any)
local ROWS = {
    { key = "id", words = "Ask for ID", label = vise.joaat("INTERACT_TALK") },
    { key = "frisk", words = "Frisk", label = vise.joaat("INTERACT_SIT") },
    -- In the game's text table ("Ler"), checked against the runtime text dump.
    { key = "where", words = "Ask where they're going", label = vise.joaat("INTERACT_READ") },
    { key = "let_go", words = "Let them go", label = vise.joaat("INTERACT_DEFUSE") },
    { key = "arrest", words = "Arrest", label = vise.joaat("INTERACT_HELP") },
    -- A label the game has, found by tools\list_probe.luau on 2026-12-08.
    { key = "ticket", words = "Give a ticket", label = vise.joaat("INTERACT_DRINK") },
}
local TICKET_ROW = 6 -- B in the offence list goes back to this row
-- Someone cuffed: Escort instead of Arrest, Uncuff instead of Give a ticket.
local ESCORT = { key = "escort", words = "Escort", label = ROWS[5].label }
local UNCUFF = { key = "uncuff", words = "Uncuff", label = ROWS[6].label }
local CUFFED_ROWS = { ROWS[1], ROWS[2], ROWS[3], ROWS[4], ESCORT, UNCUFF }
local LABELS = { ROWS[1].label, ROWS[2].label, ROWS[3].label, ROWS[4].label, ROWS[5].label, ROWS[6].label }
-- A driver pulled over and still in their seat (police_traffic): its rows.
local DRIVER_ROWS = {
    { key = "licence", words = "Check licence", label = LABELS[1] },
    { key = "plate", words = "Run the plate", label = LABELS[2] },
    { key = "out", words = "Order out of the car", label = LABELS[3] },
    { key = "let_go", words = "Let them drive off", label = LABELS[4] },
    { key = "ticket", words = "Give a ticket", label = LABELS[5] },
}
local DRIVE_OFF_ROW = 4 -- Let them drive off: highlighted when the list comes back after a ticket
-- Give a ticket: the second list, an offence and its fine on each row.
local OFFENCES = { { "Jaywalking", 50 }, { "Littering", 75 }, { "Disorderly conduct", 150 }, { "Trespassing", 250 } }
local TRAFFIC_OFFENCES = { { "Speeding", 150 }, { "Running a red light", 200 }, { "Phone at the wheel", 100 },
    { "Careless driving", 250 } }
local function fine_rows(offences: { { any } }): { any }
    local rows = {}
    for i, o in offences do
        rows[i] = {
            key = "fine",
            words = string.format("%s $%d", o[1], o[2]),
            label = LABELS[i],
            line = string.format("Ticket: %s, $%d", o[1], o[2]), -- what the screen says
            offence = o[1],
        }
    end
    return rows
end
local FINE_ROWS = fine_rows(OFFENCES)
local TRAFFIC_FINE_ROWS = fine_rows(TRAFFIC_OFFENCES)
local drivers: { [string]: boolean } = {} -- seated pulled-over drivers (police.driver)
local PLAYER_CONTROL = 0
local UP = vise.joaat("INPUT_GAME_MENU_UP")
local DOWN = vise.joaat("INPUT_GAME_MENU_DOWN")
local ACCEPT = vise.joaat("INPUT_GAME_MENU_ACCEPT")
local CANCEL = vise.joaat("INPUT_GAME_MENU_CANCEL")
local CONTROLS = { UP, DOWN, ACCEPT, CANCEL }
-- Ticks to wait before opening after a hint box closes (60 ticks a second),
-- so the A that closed it isn't read as a choice.
local REOPEN_WAIT = 20
-- The game moves its own highlight on each d-pad press, and the highlight
-- setter works while the list is open. Setting it on the press as well made
-- every press move two rows (seen live 2026-12-08). So presses are only
-- followed here, and the setter runs once things are quiet: this many ticks
-- after the last press (or after opening, or after an A that keeps the list
-- open). If the game dropped a press, that puts the screen back in step.
local SYNC_WAIT = 15
-- Ticks between closing one of the two lists and opening the other, so the
-- game has closed the first.
local LIST_GAP = 10
local NOTICE_TICKS = 180 -- the ticket line stays on screen this long

local function log(message: string)
    vise.log("police_talk: " .. message)
end

local function call(name: string, sig: string, ...: any): (boolean, any, any, any)
    local ok, a, b, c = pcall(vise.native.call, name, sig, ...)
    if not ok then
        log(name .. " failed: " .. tostring(a))
        return false, nil, nil, nil
    end
    return true, a, b, c
end

local function to_hex(s: string): string
    return (string.gsub(s, ".", function(c)
        return string.format("%02x", string.byte(c))
    end))
end

local function from_hex(s: string): string
    return (string.gsub(s, "%x%x", function(h)
        return string.char(tonumber(h, 16) :: number)
    end))
end

local function words_buffer(text: string): buffer
    local b = buffer.create(#text + 1) -- zero-filled: ends with the NUL
    buffer.writestring(b, 0, text)
    return b
end

local person: string? = nil -- whose list it is
local cuffed: { [string]: boolean } = {} -- police.hold minus police.unhold / let_go
local is_open = false
local highlight = 0
local want_open: string? = nil -- open on this person next tick
local reopen_in = -1 -- ticks until opening again after a hint box
local labels_set = false
local sync_in = -1 -- ticks until the highlight is set again; -1 = none
local fines = false -- the offence list is the one open, or the one to open next
local notice_left = 0 -- ticks until our status text is taken off

local shown = ROWS -- the rows of the list that is open
-- Presses: a control going down since the last tick. IS_CONTROL_JUST_PRESSED
-- is only true on the game frame it went down, and a script tick doesn't
-- come every frame, so it missed taps the list itself saw; A then chose a
-- row other than the one on screen (seen live 2026-12-08 11:20).
local was_down: { [number]: boolean } = {}

local function control_down(action: number): boolean
    local ok, on = call("PAD::IS_CONTROL_PRESSED", "i32,u32->b", PLAYER_CONTROL, action)
    return ok and on == true
end

-- What's held when the list opens isn't a press.
local function prime()
    for _, action in CONTROLS do
        was_down[action] = control_down(action)
    end
end

local function presses(): { [number]: boolean }
    local now: { [number]: boolean } = {}
    for _, action in CONTROLS do
        local d = control_down(action)
        now[action] = d and not was_down[action]
        was_down[action] = d
    end
    return now
end

-- The ticket line: the game's status text (bottom right), as police_arrest's
-- lines. The HUD reads a game string object, characters at 0x28.
local function notice(text: string)
    log("on screen: " .. text)
    local ok, on = call("HUD::BUSYSPINNER_IS_ON", "->b")
    if not ok or (on == true and notice_left <= 0) then
        return -- the game or another script is using it
    end
    local b = buffer.create(0x28 + #text + 1) -- zero-filled: ends with the NUL
    buffer.writestring(b, 0x28, text)
    if call("HUD::_BUSYSPINNER_SET_TEXT", "buf->", b) then
        notice_left = NOTICE_TICKS
        vise.storage.set("notice", true) -- so a reload takes it off
    end
end

local function give_labels_back()
    if labels_set then
        for _, label in LABELS do
            call("VISE::_CLEAR_TEXT_LABEL", "u32->b", label)
        end
        labels_set = false
    end
end

local function close(why: string)
    if is_open then
        call("HUD::_CLOSE_LIST_MENU", "->")
        is_open = false
        log("list closed (" .. why .. ")")
        vise.events.emit("police.list", { open = false })
    end
    give_labels_back()
end

local function open(who: string)
    if not vise.native.handle_valid(who) then
        return
    end
    if is_open and who == person then
        -- Already open on them (Interact before the reopen after a hint box):
        -- closing and opening again only shakes the highlight.
        reopen_in = -1
        return
    end
    if is_open then
        close("opening again")
    end
    if who ~= person then
        highlight = 0
        fines = false
    end
    local rows = if fines then (if drivers[who] then TRAFFIC_FINE_ROWS else FINE_ROWS)
        elseif cuffed[who] then CUFFED_ROWS elseif drivers[who] then DRIVER_ROWS else ROWS
    -- The game's highlight stops at the last row too.
    highlight = math.min(highlight, #rows - 1)
    labels_set = true
    call("TASK::_TASK_CLEAR_LIST_MENU_ITEMS", "->")
    local made = 0
    for _, row in rows do
        local ok_set, set = call("VISE::_SET_TEXT_LABEL", "u32,buf->b", row.label, words_buffer(row.words))
        local ok_t, text = call("HUD::_CREATE_LOCALIZED_TEXT", "i32,u32,u64->u64", 0, row.label, 0)
        if ok_set and set and ok_t and text ~= nil and text ~= "0x0000000000000000"
            and call("HUD::_INSERT_LIST_MENU_ITEM", "u64,b,b,b,i32->", text, true, true, true, -1) then
            made += 1
        end
    end
    if made < #rows then
        log(string.format("only %d of %d rows could be made; no list", made, #rows))
        call("TASK::_TASK_CLEAR_LIST_MENU_ITEMS", "->")
        give_labels_back()
        return
    end
    call("HUD::_SET_ENTITY_LIST_MENU_HIGHLIGHT", "i32->", highlight)
    if call("HUD::_OPEN_LIST_MENU_AT_COORDS", "v3,f32,i32->", 0.0, 0.0, 0.0, 0.0, 0) then
        person = who
        shown = rows
        is_open = true
        reopen_in = -1
        sync_in = 5
        prime()
        -- police_duty ignores lock-on presses while the list is open: A picks here.
        vise.events.emit("police.list", { open = true })
        log("list open: " .. rows[highlight + 1].words .. " highlighted")
    else
        give_labels_back()
    end
end

-- A row chosen with A.
local function choose(row: { key: string, words: string, label: number, line: string?, offence: string? })
    local who = person
    if who == nil then
        return
    end
    log(row.words .. " chosen")
    if row.key == "ticket" then
        close(row.words)
        fines = true -- the offence list, a moment later
        highlight = 0
        reopen_in = LIST_GAP
        return
    end
    if row.key == "fine" then
        -- The ticket: said on screen. Someone on foot is let go as with Let them
        -- go. A pulled-over driver stays in their seat and the stop goes on
        -- until you end it (a ticket made them get out and walk off, live
        -- 2026-12-09): their list comes back on Let them drive off.
        close(row.words)
        fines = false
        notice(row.line or row.words)
        vise.events.emit("police.ticket", { person = to_hex(who), offence = row.offence or row.words })
        if drivers[who] then
            highlight = DRIVE_OFF_ROW - 1
            reopen_in = REOPEN_WAIT
            return
        end
        vise.events.emit("police.pick", { button = "let_go", person = to_hex(who) })
        person = nil
        return
    end
    if row.key == "licence" or row.key == "plate" or row.key == "out" then
        -- police_traffic answers in a hint box (or gets them out of the car).
        close(row.words)
        vise.events.emit("police.traffic_pick", { button = row.key, person = to_hex(who) })
        if row.key == "out" then
            person = nil -- on foot, Interact opens the usual list
        else
            reopen_in = -2
        end
        return
    end
    if row.key == "arrest" or row.key == "escort" or row.key == "uncuff" then
        local sent = if row.key == "escort" then vise.events.emit("police.escort", { person = to_hex(who), on = true })
            else vise.events.emit("police." .. row.key, { person = to_hex(who) })
        if sent == 0 then
            log("nothing does " .. row.words .. " yet; the list stays open")
            sync_in = 10
        else
            close(row.key)
        end
        return
    end
    close(row.words)
    vise.events.emit("police.pick", { button = row.key, person = to_hex(who) })
    if row.key == "let_go" then
        person = nil
    else
        reopen_in = -2 -- open again once the result's hint box is closed
    end
end

local function on_person(p: any): string?
    if type(p) == "table" and type(p.person) == "string" then
        return from_hex(p.person)
    end
    return nil
end

vise.events.on("police.talk_here", function(_p: any) end)
vise.events.on("police.talk", function(p: any)
    want_open = on_person(p)
end)
vise.events.on("police.let_go", function(p: any)
    local who = on_person(p)
    if who ~= nil then
        cuffed[who] = nil
        drivers[who] = nil
    end
    if who ~= nil and who == person then
        want_open = nil
        reopen_in = -1
        person = nil
        close("they were let go")
    end
end)
vise.events.on("police.driver", function(p: any)
    local who = on_person(p)
    if who ~= nil then
        drivers[who] = if type(p) == "table" and p.on == true then true else nil
    end
end)
vise.events.on("police.hold", function(p: any)
    local who = on_person(p)
    if who ~= nil then
        cuffed[who] = true
    end
end)
vise.events.on("police.unhold", function(p: any)
    local who = on_person(p)
    if who ~= nil then
        cuffed[who] = nil
    end
end)
local hint_up = false -- police_duty's answer: a hint box is up
local held_logged = false
vise.events.on("police.hint_state", function(p: any)
    hint_up = type(p) == "table" and p.up == true
end)
vise.events.on("police.hint_closed", function(_p: any)
    if reopen_in == -2 and person ~= nil then
        reopen_in = REOPEN_WAIT
    end
end)

local first = true
vise.on_tick(function()
    if first then
        -- Natives aren't available while loading. Words a reload left behind
        -- go back, and so does a list it left open.
        first = false
        labels_set = true
        give_labels_back()
        if vise.storage.get("notice") == true then
            call("HUD::BUSYSPINNER_OFF", "->") -- a ticket line the previous load left up
            vise.storage.remove("notice")
        end
        log("loaded: Interact on a stopped person opens the talk list")
        vise.events.emit("police.ask_stopped", {}) -- who is cuffed already?
    end
    if notice_left > 0 then
        notice_left -= 1
        if notice_left == 0 then
            call("HUD::BUSYSPINNER_OFF", "->")
            vise.storage.remove("notice")
        end
    end
    if reopen_in > 0 then
        reopen_in -= 1
        if reopen_in == 0 then
            reopen_in = -1
            if person ~= nil then
                want_open = person
            end
        end
    end
    if want_open ~= nil then
        -- Not over a hint box: its A would also choose a row (live, 2026-12-09).
        hint_up = false
        vise.events.emit("police.hint_ask", {})
        if not hint_up then
            local who = want_open
            want_open = nil
            held_logged = false
            open(who)
        elseif not held_logged then
            held_logged = true
            log("the list waits for the hint box to close")
        end
    end
    if not is_open then
        return
    end
    if person == nil or not vise.native.handle_valid(person) then
        person = nil
        close("the person is gone")
        return
    end
    local pressed = presses()
    if pressed[UP] then
        highlight = (highlight - 1) % #shown -- the game's highlight wraps too
        sync_in = SYNC_WAIT
    elseif pressed[DOWN] then
        highlight = (highlight + 1) % #shown
        sync_in = SYNC_WAIT
    end
    if pressed[ACCEPT] then
        choose(shown[highlight + 1])
    elseif pressed[CANCEL] then
        close("B")
        if fines then
            -- B in the offence list: back to the talk list, on Give a ticket.
            fines = false
            highlight = (if person ~= nil and drivers[person] then #DRIVER_ROWS else TICKET_ROW) - 1
            reopen_in = LIST_GAP
        end
    end
    if is_open and sync_in > 0 then
        sync_in -= 1
        if sync_in == 0 then
            sync_in = -1
            call("HUD::_SET_ENTITY_LIST_MENU_HIGHLIGHT", "i32->", highlight)
        end
    end
end)
end

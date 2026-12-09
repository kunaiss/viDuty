--!strict
-- Police mod: "Interact" on a stopped person. On duty, everyone you've stopped
-- (police_duty's Order) or arrested (cuffed) gets the game's world prompt with
-- the word Interact, on Y like the game's own Rob; Y opens the talk list
-- (police_talk), the way a fridge opens its list. The person you hold by the
-- arm gets Let go instead, on another button (Y stays free for car doors);
-- none on someone in your car, none while the list is open, none once
-- they're let go or you walk away. Designs:
-- docs\superpowers\specs\2026-12-08-interact-prompt-design.md
--
-- Works with the other scripts through vise.events only (handles as hex):
--   in:  police.order {person}       stopped: they get the prompt
--        police.stopped {person}     police_duty's answer to police.ask_stopped
--                                    (sent on load): already stopped (it
--                                    answers with police.duty too)
--        police.hold / unhold        cuffed, or a cuff refused: still a prompt
--        police.escorting {person, on} held by the arm: a Let go prompt instead
--        police.in_car {person, on}  sitting in your car: no prompt
--        police.let_go {person}      let go (the list, or going off duty)
--        police.released {person}    you walked away from them
--        police.list {open}          the talk list is up: no prompts
--        police.duty {on}            on duty: the game's Rob stays off
--   out: police.talk {person}        Y on a prompt: open the talk list
--        police.escort {person, on = false}  Let go pressed (police_arrest)
--        police.ask_stopped          on load: who is stopped already?
--
-- Natives: the interaction-prompt ones reVISE's prompt_helpers uses (all seen
-- live 2026-12-07; kind 0x86466347 on a person shows a world prompt above them
-- and its presses work), VISE::_SET_INTERACTION_PROMPT_TEXT for the words, and
-- ENTITY::GET_ENTITY_COORDS to see that a person is still there.
--
-- The game's own walk-up Rob (kind ROB) also shows on people. On duty (and
-- while anyone is stopped), PLAYER::_GLOBALLY_BLOCK_INTERACTION_BY_NAME
-- switches it off for the frame (the game empties that list every frame, so
-- it comes back once you're off duty). It's global: no Rob on anyone. Traced:
-- native lock and a list append only. docs\superpowers\specs\2026-12-08-interact-prompt-re.md

return function(vise: any)
local DEFINITION = 0x86466347 -- a plain press prompt
local WORDS = "Interact"
-- The Let go prompt: a kind with the same flags and 4 m range as DEFINITION,
-- on INPUT_INTERACT_LOCKON_POS (from the live kind table, 2026-12-08).
local LET_GO_KIND = 0x2957E040
local LET_GO_WORDS = "Let go"
-- Its button is cross (A), the one that picked Escort on the talk list: a
-- press still held then would complete it at once once the game turns its
-- actions back on (seen with the hint box). So a completion only counts once
-- cross has been seen up after the prompt was made.
local LET_GO_ACTION = vise.joaat("INPUT_INTERACT_LOCKON_POS") -- 0xF63A17F9
local PLAYER_CONTROL = 0
local ROB = 0xB60931BC -- the game's Rob interaction (label INTERACT_ROB)
local REMAKE_TICKS = 30 -- a prompt the game dropped is made again at most this often
local CHECK_TICKS = 30 -- how often each stopped person is checked for still being there

local stopped: { [string]: boolean } = {} -- people who should have a prompt
local leaving: { [string]: string } = {} -- from events, handled on the next tick
local ids: { [string]: number } = {} -- person -> prompt id
local was_done: { [number]: boolean } = {} -- the completed flag last tick
local made_at: { [string]: number } = {}
local retry_at: { [string]: number } = {}
local said: { [string]: boolean } = {} -- logged the first prompt on this person
local kinds: { [string]: number } = {} -- person -> the kind of their prompt
local held_arm: { [string]: boolean } = {} -- police.escorting
local in_car: { [string]: boolean } = {} -- police.in_car
local settling: { [string]: boolean } = {} -- Let go made, cross not seen up since
local list_open = false
local on_duty = false -- police_duty says (police.duty)
local rob_off = false -- blocking Rob this tick (for the log)
local rob_failed = false
local ticks = 0

local function log(message: string)
    vise.log("police_interact: " .. message)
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

-- The person in an event's payload, or nil.
local function on_person(p: any): string?
    if type(p) ~= "table" or type(p.person) ~= "string" or #p.person ~= 32 then
        return nil
    end
    local who = from_hex(p.person)
    if not vise.native.handle_valid(who) then
        return nil
    end
    return who
end

local function signed(h: number): number
    return if h >= 0x80000000 then h - 0x100000000 else h
end

local function words_buffer(text: string): buffer
    local b = buffer.create(#text + 1) -- zero-filled: NUL-ended
    buffer.writestring(b, 0, text)
    return b
end
local words = words_buffer(WORDS)
local let_go_words = words_buffer(LET_GO_WORDS)

-- The prompt kind a stopped or arrested person should have now (nil: none).
local function kind_for(person: string): number?
    if in_car[person] then
        return nil
    end
    return if held_arm[person] then LET_GO_KIND else DEFINITION
end

local function valid(id: number): boolean
    -- IS_PLAYER_CONTROL_ON is really "is this interaction valid" (see prompt_helpers).
    local ok, yes = pcall(vise.native.call, "PLAYER::IS_PLAYER_CONTROL_ON", "i32->b", id)
    return ok and yes == true
end

local function make(person: string, kind: number)
    made_at[person] = ticks
    retry_at[person] = nil
    local ok, id = pcall(vise.native.call, "PLAYER::_REGISTER_STANDALONE_INTERACTION",
        "i32,v3,h,v3,b,b,i32,b->i32", signed(kind), 0, 0, 0, person, 0, 0, 0, false, false, 0, false)
    if not ok or type(id) ~= "number" or id == 0 then
        retry_at[person] = ticks + REMAKE_TICKS
        log("the game made no prompt on a stopped person: " .. tostring(id))
        return
    end
    local text_ok, text_err = pcall(vise.native.call, "VISE::_SET_INTERACTION_PROMPT_TEXT", "i32,buf->", id,
        if kind == LET_GO_KIND then let_go_words else words)
    local granted, grant_err = pcall(vise.native.call, "PLAYER::_GRANT_INTERACTION", "i32->", id)
    if not granted then
        pcall(vise.native.call, "PLAYER::_UNREGISTER_STANDALONE_INTERACTION", "i32->", id)
        retry_at[person] = ticks + REMAKE_TICKS
        log("the prompt could not be shown: " .. tostring(grant_err))
        return
    end
    ids[person] = id
    kinds[person] = kind
    was_done[id] = false
    settling[person] = kind == LET_GO_KIND or nil
    if kind == LET_GO_KIND or not said[person] then
        said[person] = true
        log(string.format("\"%s\" on %s (prompt %d)%s", if kind == LET_GO_KIND then LET_GO_WORDS else WORDS,
            if kind == LET_GO_KIND then "the person you hold" else "a stopped person", id,
            if text_ok then "" else "; no words: " .. tostring(text_err)))
    end
end

-- Takes our prompt off a person (they stay stopped unless dropped).
local function remove(person: string)
    local id = ids[person]
    if id == nil then
        return
    end
    ids[person] = nil
    kinds[person] = nil
    settling[person] = nil
    was_done[id] = nil
    retry_at[person] = nil
    if valid(id) then
        pcall(vise.native.call, "PLAYER::_UNREGISTER_STANDALONE_INTERACTION", "i32->", id)
    end
end

local function drop(person: string, why: string)
    if stopped[person] then
        log("no more prompt: " .. why)
    end
    stopped[person] = nil
    said[person] = nil
    made_at[person] = nil
    held_arm[person] = nil
    in_car[person] = nil
    remove(person)
end

local function stays(p: any)
    local who = on_person(p)
    if who ~= nil then
        stopped[who] = true
        leaving[who] = nil
    end
end
vise.events.on("police.order", stays)
vise.events.on("police.unhold", stays)
vise.events.on("police.stopped", stays)
vise.events.on("police.hold", stays)
for event, flags in { ["police.escorting"] = held_arm, ["police.in_car"] = in_car } do
    vise.events.on(event, function(p: any)
        local who = on_person(p)
        if who ~= nil then
            flags[who] = if type(p) == "table" and p.on == true then true else nil
        end
    end)
end
for event, why in { ["police.let_go"] = "let go", ["police.released"] = "you walked away" } do
    vise.events.on(event, function(p: any)
        local who = on_person(p)
        if who ~= nil then
            leaving[who] = why
        end
    end)
end
vise.events.on("police.list", function(p: any)
    list_open = type(p) == "table" and p.open == true
end)
vise.events.on("police.duty", function(p: any)
    on_duty = type(p) == "table" and p.on == true
end)

-- Whether a person is still in the world (a gone handle errors or reads 0,0,0).
local function there(person: string): boolean
    local ok, x, y, z = pcall(vise.native.call, "ENTITY::GET_ENTITY_COORDS", "h,b->v3", person, true)
    return ok and type(x) == "number" and not (x == 0 and y == 0 and z == 0)
end

local first = true
-- Cross is also the controller's sprint button: a Let go completion while
-- you sprint or run is that, not a Let go. Returns which, or nil.
local function hurrying(): string?
    local ok, me = pcall(vise.native.call, "PLAYER::PLAYER_PED_ID", "->h")
    if not ok or type(me) ~= "string" then
        return nil
    end
    local ok_s, sprinting = pcall(vise.native.call, "TASK::IS_PED_SPRINTING", "h->b", me)
    if ok_s and sprinting == true then
        return "sprinting"
    end
    local ok_r, running = pcall(vise.native.call, "TASK::IS_PED_RUNNING", "h->b", me)
    if ok_r and running == true then
        return "running"
    end
    return nil
end

vise.on_tick(function()
    if first then
        first = false
        vise.events.emit("police.ask_stopped", {})
        log("loaded: stopped people get an Interact prompt that opens the talk list")
    end
    ticks += 1
    for person, why in leaving do
        drop(person, why)
    end
    table.clear(leaving)
    if ticks % CHECK_TICKS == 0 then
        local gone: { string } = {}
        for person in stopped do
            if not there(person) then
                table.insert(gone, person)
            end
        end
        for _, person in gone do
            drop(person, "they're gone")
        end
    end
    local block = on_duty or next(stopped) ~= nil
    if block then
        local ok, err = pcall(vise.native.call, "PLAYER::_GLOBALLY_BLOCK_INTERACTION_BY_NAME", "i32->", signed(ROB))
        if not ok and not rob_failed then
            rob_failed = true
            log("switching Rob off failed: " .. tostring(err))
        end
    end
    if block ~= rob_off then
        rob_off = block
        log(if block then "the game's Rob is off (on duty or someone stopped)" else "off duty, nobody stopped: the game's Rob is back")
    end
    if list_open then
        for person in stopped do
            remove(person)
        end
        return
    end
    for person in stopped do
        local want = kind_for(person)
        if ids[person] ~= nil and kinds[person] ~= want then
            remove(person) -- a different prompt now (or none): this one goes
        end
        local id = ids[person]
        if id ~= nil and not valid(id) then
            -- The game dropped it: make it again, but not more than every REMAKE_TICKS.
            ids[person] = nil
            was_done[id] = nil
            retry_at[person] = (made_at[person] or ticks) + REMAKE_TICKS
            id = nil
        end
        if id ~= nil and settling[person] then
            local ok_down, down = pcall(vise.native.call, "PAD::IS_CONTROL_PRESSED", "i32,u32->b", PLAYER_CONTROL, LET_GO_ACTION)
            if ok_down and down ~= true then
                settling[person] = nil
            end
        end
        if id ~= nil then
            local ok, done = pcall(vise.native.call, "PLAYER::_GET_HAS_INTERACTION_BEEN_COMPLETED", "i32->b", id)
            local now = ok and done == true
            if now and not was_done[id] and kinds[person] == LET_GO_KIND and settling[person] then
                log("Let go ignored: cross was still held from picking Escort")
            elseif now and not was_done[id] and kinds[person] == LET_GO_KIND then
                local moving = hurrying()
                if moving ~= nil then
                    log("Let go ignored: you're " .. moving .. " (cross is also the sprint button)")
                else
                    log("Let go pressed")
                    vise.events.emit("police.escort", { person = to_hex(person), on = false })
                end
            elseif now and not was_done[id] then
                log("Interact pressed: opening the talk list")
                vise.events.emit("police.talk", { person = to_hex(person) })
            end
            was_done[id] = now
        elseif want ~= nil and (retry_at[person] == nil or ticks >= retry_at[person]) then
            make(person, want)
        end
    end
end)
end

-- Police mod: go on duty with F8.
--
-- On duty:
--   - your "wanted level disabled" flag is set
--     (LAW::_SET_WANTED_ACTION_IGNORED_FOR_PED); the game turns it off again
--     within a quarter of a second, so it is put back every tick. The most
--     stars you can get is 0 and any wanted level left is cleared (a backstop);
--   - the police ignore you. You stay in your own relationship group: in the
--     police's ("COP") you couldn't shoot their friends, everyone else, either;
--   - the police within 60 m stay calm: twice a second the people near you
--     are listed (ENTITY::_GET_ENTITIES_NEAR_POINT into an itemset) and each
--     officer (PED::_IS_PED_A_COP) has their reactions to events blocked and
--     can't be hurt by your group, so you can't shoot them (kept on purpose);
--     one already running away is stopped. Out of range or off duty they
--     react and can be hurt again.
--   - Order: lock on to a person (not an officer) and press the game's Taunt
--     (INPUT_INTERACT_LOCKON_NEG): they put their hands up like robbery
--     victims (TASK::_TASK_INTIMIDATED_2, you as the threat, their reactions
--     to events blocked) until you're 20 m away or go off duty.
--     (TASK::TASK_HANDS_UP ran but showed nothing.) Twice a second the task
--     (TASK::GET_SCRIPT_TASK_STATUS, task 106) is checked and given again if
--     something replaced it, a few times at most; its state is logged as it
--     changes (TASK::_IS_INTIMIDATED_TASK_IN_STATE). The person is the game's
--     interaction target (PLAYER::GET_PLAYER_INTERACTION_TARGET_ENTITY). That
--     read is empty on about half the presses (live): then the wider read
--     (third flag: free aim and focus; nobody dead or in a vehicle), else
--     the nearest person on foot in front of you (faced_person). If the
--     button doesn't read, their insult answering your taunt
--     (PED::_GET_IS_PED_INSULTING_PED) does. Needs `buf` arguments.
--     The lock-on prompt says "Order" for "Taunt" on duty
--     (VISE::_SET_TEXT_LABEL on INTERACT_INSULT and INTERACT_TAUNT); without
--     that native it says Taunt and Order still works.
--   - The talk menu: locked on to someone you stopped, the lock-on menu
--     offers Frisk (triangle), Ask for ID (cross) and Let them go (square):
--     our options in an interaction group made on the person (see
--     TALK_ROWS). A press is PLAYER::_GET_HAS_INTERACTION_BEEN_COMPLETED
--     going true, or INPUT_INTERACT_LOCKON_POS / _NEG if the game's reworded
--     rows show instead. The ID (made-up name, date of birth, warrant check)
--     and the frisk's find are picked once per person and show in the hint
--     box. Let them go: they walk off (TASK::TASK_WANDER_STANDARD); their
--     answer to your taunt doesn't stop them again for 10 s.
-- Off duty: all of that is undone, and anyone ordered to stop is let go.
--
-- Itemsets need VISE's script-context check (vise.log: "script ticks wait
-- for a game script with a resource container"); without it
-- ITEMSETS::CREATE_ITEMSET crashed the game.
--
-- Which entity type of _GET_ENTITIES_NEAR_POINT lists people is found once
-- (a census written to vise.log) and kept in storage.
--
-- On/off duty is kept in scripts\.data\police_duty.json, so it survives
-- reloads and game restarts.
--
-- Going on or off duty shows the game's hint box (lib\viduty_hud.luau).
-- Shared code: lib\viduty_*.luau (require); install copies scripts\lib too.
--
-- F8 stands in for the mod's in-game menu for now. Story missions that give
-- you a wanted level on purpose may not work on duty: go off duty for them.

return function(vise: any)
local Hud = require("viduty/hud")
local People = require("viduty/people")
local Util = require("viduty/util")
local Resist = require("viduty/resist")

local KEY = "F8"
local PLAYER_CONTROL = 0 -- PAD control index for the player's controls
local ACCEPT_TOKEN = Hud.ACCEPT_TOKEN -- the game draws this as the hint box's button
local CHECK_MS = 250
local CALM_EVERY = 2 -- checks, so twice a second
local CENSUS_EVERY = 20 -- checks, so every 5 seconds while the people type is unknown
local CALM_RADIUS = 60.0
local DEFAULT_MAX_WANTED = 6
-- Relationship groups are joaat hashes of their names, as in GTA 5: the
-- player's group read back as joaat("PLAYER") in game 1.0.2.1, and the exe
-- checks for joaat("COP") by name.
local PLAYER_GROUP = vise.joaat("PLAYER")
local COP_GROUP = vise.joaat("COP")
-- Order (see the top): the game's Taunt while locked on to a person.
local ORDER_ACTION = vise.joaat("INPUT_INTERACT_LOCKON_NEG") -- 0x26A18F47
local ORDER_RELEASE_M = 20.0 -- an ordered person is let go when you're this far away
local ORDER_REACH_M = 8.0 -- Order with no lock-on target read: how far in front of you
-- Some people run or fight instead of stopping (lib\viduty_resist); this scales
-- the chances (0: everyone stops, as in the golden fake runs).
local RESIST_ODDS = 1.0
-- _TASK_INTIMIDATED_2's script task number (ScriptTaskTypes 0x6A, set in
-- its worker 0x044E3D10) and the GET_SCRIPT_TASK_STATUS values that mean
-- it's on. Its int argument picks the reaction: a key into the game's table
-- of 12 reaction definitions (-1 "invalid", 0 to 10; read live).
local INTIMIDATED_TASK = 106
-- The reactions that stand with hands up, tried live: 2, 3 (plain standing)
-- and 6 are good; 4 looks like 2; 0 sits on the ground; 1 kneels; 5 and 7
-- get down on the ground as if surrendering (for a later "get down"
-- order); 8 to 10 not judged. Each order picks one at random so people
-- don't all react the same.
local ORDER_TYPES = { 2, 3, 6 }
local INTIMIDATED_STATES = 16 -- states looked for when logging which one they're in
local TASK_WAITING = 0
local TASK_PERFORMING = 1
local ORDER_TRIES = 6 -- how often a replaced hands-up task is given again
-- The prompt's words while on duty. A text label is the joaat hash of its
-- name; the lock-on prompt's Taunt shows INTERACT_INSULT (seen live).
local ORDER_LABELS = { vise.joaat("INTERACT_INSULT"), vise.joaat("INTERACT_TAUNT") }
local ORDER_WORD = "Order"
local WORDS_EVERY = 16 -- checks between setting the words again while on duty (4 s)
-- The talk menu (see the top). Frisk: the game's group recipe, as logged.
local FRISK = {
    group = 0x40D33625,
    group_flags = { 0x82F0455F, 0x1F243D4A },
    contexts = { 0x48E487D2, 0x43491B04 },
    option = 0x63364687,
    label = 0x1845CA86,
    option_flags = { 0x60AEF3C0, 0xBF4E2F6A, 0x6FB9289D },
    order = 5,
}
-- Ask for ID and Let them go as our own options in that group too: the game
-- greys its own Greet and Taunt rows on a person with their hands up. Kinds
-- from the game's table of interaction kinds (709 kinds, 0x150 bytes each,
-- button at +0x08): 0xDCD2ACDB on INPUT_INTERACT_LOCKON_POS (cross),
-- 0x9E585770 on _NEG (square); Frisk's kind is on INPUT_INTERACT_LOCKON_Y.
-- Presses are also read from the buttons, in case the game's rows show.
local TALK_ROWS = {
    { key = "id", kind = 0xDCD2ACDB },
    { key = "let_go", kind = 0x9E585770 },
}
local ROWS_LOG_AFTER = 4 -- checks (1 s) after the rows are made before their state is logged
local GREET_LABEL = vise.joaat("INTERACT_GREET") -- 0x914B67CF
local ID_ACTION = vise.joaat("INPUT_INTERACT_LOCKON_POS") -- 0xF63A17F9
local TALK_WORDS = { frisk = "Frisk", id = "Ask for ID", let_go = "Let them go" }
local LET_GO_QUIET = 40 -- checks (10 s) in which a let-go person's insult doesn't stop them again
-- For a while after Let them go the game doesn't report that person as your
-- lock-on target; Order with no target read then means them, if still close.
local REORDER_CHECKS = 120 -- 30 s
local REORDER_M = 15
local last_let_go: string? = nil
local last_let_go_at = 0
-- Cross held to close the hint box reaches Greet once the game turns its
-- actions back on (seen live): Ask for ID ignores cross until it has been
-- let go, at least this many checks after the box closed.
local GREET_SETTLE = 2

local on_duty: boolean = vise.storage.get("on_duty") == true
vise.storage.remove("test_police_ignore") -- left by the F7 test version
-- Left by the version that made your group and the police companions (the
-- game already had them so; it didn't stop you shooting police).
vise.storage.remove("police_friends")
vise.storage.remove("feeling_to_police")
vise.storage.remove("feeling_from_police")
local applied_to: string? = nil -- the player ped the duty flags were first set on
local clean = true -- no wanted level or score at the last check
local clears = 0
local warned: { [string]: boolean } = {}
-- Whether the prompt says Order: nil until the first tick sets or clears it.
local words_shown: boolean? = nil
local words_missing = false -- this VISE can't change text labels
-- What the lock-on prompts were last set to: "off" (the game's words),
-- "order" (Taunt says Order) or "talk" (Greet says Ask for ID, Taunt says
-- Let them go).
local words_mode = "off"
local started = false -- the first tick has run
-- The talk menu, by person handle: the Frisk group and option on each
-- stopped person, whether the option read completed at the last tick, when
-- (in checks) someone was let go, and each person's ID and frisk find.
local frisk_group: { [string]: number } = {}
local frisk_option: { [string]: number } = {}
local frisk_done: { [string]: boolean } = {}
local let_go_at: { [string]: number } = {}
local talk_seen: { [string]: string } = {}
-- Our Ask for ID / Let them go options (TALK_ROWS) by person and key, when
-- they were made (in checks), whether their state was logged, and each
-- option's completed flag at the last tick (by option id).
local talk_rows: { [string]: { [string]: number } } = {}
local rows_made_at: { [string]: number } = {}
local rows_logged: { [string]: boolean } = {}
local row_done: { [number]: boolean } = {}
local greet_settle_until: number? = nil -- see GREET_SETTLE; nil: cross counts
local talk_list_open = false -- police_talk's list is up: its presses aren't ours
-- Frisk groups the previous load of this file left; removed on the first tick.
local left_frisks = vise.storage.get("frisk_groups")

-- Which entity type of ENTITY::_GET_ENTITIES_NEAR_POINT (1 to 3) lists
-- people; found by the census.
local stored_type = vise.storage.get("ped_type")
local ped_type: number? = if type(stored_type) == "number" then stored_type else nil

-- Officers whose reactions this mod blocked, by handle. Kept in storage (as
-- hex) so a reload still gives them back.
local calmed: { [string]: boolean } = {}
-- People ordered to stop, by handle; kept in storage the same way.
local ordered: { [string]: boolean } = {}
-- Stopped people another script has taken over (police.hold, e.g. cuffed):
-- their tasks are that script's, so no hands-up again and no letting go when
-- you walk off.
local held: { [string]: boolean } = {}
-- Per ordered person: hands-up tasks given again, and the last status and
-- state seen.
local order_tries: { [string]: number } = {}
local order_status: { [string]: number } = {}
local order_state: { [string]: number } = {}
local order_type: { [string]: number } = {}
-- The person locked on to at the last tick, and whether they were already
-- insulting you then (that alone doesn't count as your taunt).
local last_lock: string? = nil
local was_insulting = false
-- The game's lock-on target drops between lock-ons (and can be gone by the
-- time Taunt reads pressed), so the last person locked on to still counts
-- for RECENT_CHECKS checks of CHECK_MS.
local RECENT_CHECKS = 12 -- 3 s
local recent_person: string? = nil
local recent_check = 0
local NO_TARGET = "the game reports no lock-on target"
local checks = 0 -- CHECK_MS checks done, counted by the loop at the bottom
local calm_summary = ""
local calmed_total = 0
local stopped_total = 0


local function log(message: string)
    vise.log("police_duty: " .. message)
end

if buffer == nil then
    log("this VISE has no buf arguments: no on-screen duty notice (vise.log only)")
end

-- Calls a game command; a failure is logged once per command.
local function call(name: string, sig: string, ...: any): (boolean, any)
    local ok, result = pcall(vise.native.call, name, sig, ...)
    if not ok then
        if not warned[name] then
            warned[name] = true
            log(name .. " failed: " .. tostring(result))
        end
        return false, nil
    end
    return true, result
end

local hud = Hud.new(call, log, vise)
local status_text, show_hint, notify, notice_tick = hud.status_text, hud.show_hint, hud.notify, hud.notice_tick
local c_text = Hud.c_text
local people = People.new(call, log)
local talk_text = people.text
local to_hex, from_hex = Util.to_hex, Util.from_hex
local function load_handles(key: string, into: { [string]: boolean })
    Util.load_handles(vise.storage, key, into)
end
local function save_handles(key: string, from: { [string]: boolean })
    Util.save_handles(vise.storage, key, from)
end

-- Tells other scripts (the arrest script, AFK test runs) what happened to a
-- person: vise.events "police.<what>" with the person as a hex handle.
local function tell(what: string, person: string)
    vise.events.emit("police." .. what, { person = to_hex(person) })
end

-- police_interact keeps the game's Rob off while you're on duty.
local function tell_duty()
    vise.events.emit("police.duty", { on = on_duty, ped_type = ped_type })
end

-- Whether police_talk (the talk list) is loaded: it answers "police.talk_here".
local function talk_list(): boolean
    return vise.events.emit("police.talk_here", {}) > 0
end

load_handles("calmed", calmed)
load_handles("ordered", ordered)

local function save_calmed()
    save_handles("calmed", calmed)
end

local function player_ped(): string?
    local ok, ped = call("PLAYER::PLAYER_PED_ID", "->h")
    if ok and vise.native.handle_valid(ped) then
        return ped
    end
    return nil
end

local function wanted_disabled(ped: string): boolean?
    local ok, disabled = call("PLAYER::_IS_WANTED_LEVEL_DISABLED", "h->b", ped)
    if ok then
        return disabled
    end
    return nil
end

-- Sets (or clears) the duty flags on one ped.
local function set_flags(ped: string, on: boolean)
    call("LAW::_SET_WANTED_ACTION_IGNORED_FOR_PED", "h,b->", ped, on)
    call("PLAYER::SET_POLICE_IGNORE_PLAYER", "h,b->", ped, on)
end

local function group_of(ped: string): number?
    local ok, group = call("PED::GET_PED_RELATIONSHIP_GROUP_HASH", "h->u32", ped)
    if ok then
        return group
    end
    return nil
end

-- Gives the player their own group back, if they are still in the police's
-- (an earlier version of this mod put them there on duty).
local function leave_police(ped: string)
    local saved = vise.storage.get("saved_group")
    local back = if type(saved) == "number" then saved else PLAYER_GROUP
    if group_of(ped) == COP_GROUP then
        call("PED::SET_PED_RELATIONSHIP_GROUP_HASH", "h,u32->", ped, back)
    end
    vise.storage.remove("saved_group")
end

local function player_coords(ped: string): (number?, number?, number?)
    local ok, x, y, z = pcall(vise.native.call, "ENTITY::GET_ENTITY_COORDS", "h,b->v3", ped, true)
    if not ok then
        if not warned["ENTITY::GET_ENTITY_COORDS"] then
            warned["ENTITY::GET_ENTITY_COORDS"] = true
            log("ENTITY::GET_ENTITY_COORDS failed: " .. tostring(x))
        end
        return nil, nil, nil
    end
    return x, y, z
end

local resist = Resist.new({ call = call, log = log, status = status_text, position = player_coords,
    people = people, vise = vise, odds = RESIST_ODDS })

-- The people among the entities of one type within CALM_RADIUS of a point,
-- and how many entities that type listed. The itemset is the game's own list
-- type; it is created and destroyed within this call, so in the same game
-- script (VISE's check makes sure that script can own one).
local function people_near(x: number, y: number, z: number, entity_type: number): ({ string }, number)
    local ok_set, set = call("ITEMSETS::CREATE_ITEMSET", "b->i32", true)
    if not ok_set then
        return {}, 0
    end
    local people: { string } = {}
    local items = 0
    local ok_list, err = pcall(function()
        if not call("ENTITY::_GET_ENTITIES_NEAR_POINT", "v3,f32,i32,i32->i32", x, y, z, CALM_RADIUS, set, entity_type) then
            return
        end
        local ok_n, n = call("ITEMSETS::GET_ITEMSET_SIZE", "i32->i32", set)
        if not ok_n then
            return
        end
        items = n
        for i = 0, n - 1 do
            local ok_item, item = call("ITEMSETS::GET_INDEXED_ITEM_IN_ITEMSET", "i32,i32->i32", i, set)
            if ok_item then
                -- An empty handle when the item is not a person.
                local ok_ped, person = call("MISC::_GET_PED_FROM_INDEXED_ITEM", "i32->h", item)
                if ok_ped and vise.native.handle_valid(person) then
                    table.insert(people, person)
                end
            end
        end
    end)
    if not ok_list then
        log("listing the people near you failed: " .. tostring(err))
    end
    call("ITEMSETS::DESTROY_ITEMSET", "i32->", set)
    return people, items
end

local function is_cop(person: string): boolean
    local ok, cop = call("PED::_IS_PED_A_COP", "h->b", person)
    return ok and cop == true
end

local function is_fleeing(person: string): boolean
    local ok, fleeing = call("PED::IS_PED_FLEEING", "h->b", person)
    return ok and fleeing == true
end

-- Order. The handle buffer the game writes the lock-on target into.
local target_buffer = if buffer ~= nil then buffer.create(32) else nil

-- The person (not an officer) you're locked on to, or nil and why not.
-- wide: the game's wider read (free aim and focus too; callees traced).
local function locked_on_person(ped: string, wide: boolean?): (string?, string)
    if target_buffer == nil then
        return nil, "this VISE has no buf arguments"
    end
    local ok_id, player = call("PLAYER::PLAYER_ID", "->i32")
    if not ok_id then
        return nil, "no player id"
    end
    buffer.fill(target_buffer, 0, 0)
    local ok, got = call("PLAYER::GET_PLAYER_INTERACTION_TARGET_ENTITY", "i32,buf,b,b->b", player, target_buffer, wide == true, false)
    if not ok then
        return nil, "the lock-on target read failed"
    end
    if got ~= true then
        return nil, NO_TARGET
    end
    local person = buffer.readstring(target_buffer, 0, 16)
    if person == ped then
        return nil, "the lock-on target is you"
    end
    if not vise.native.handle_valid(person) then
        return nil, "the lock-on target handle isn't valid"
    end
    local ok_ped, is_ped = call("ENTITY::IS_ENTITY_A_PED", "h->b", person)
    if not ok_ped or is_ped ~= true then
        return nil, "the lock-on target isn't a person"
    end
    local ok_human, human = call("PED::IS_PED_HUMAN", "h->b", person)
    if not ok_human or human ~= true then
        return nil, "the lock-on target is an animal"
    end
    if is_cop(person) then
        return nil, "the lock-on target is an officer"
    end
    return person, ""
end

local function is_insulting(person: string, ped: string): boolean
    local ok, yes = call("PED::_GET_IS_PED_INSULTING_PED", "h,h->b", person, ped)
    return ok and yes == true
end

local function hands_up(ped: string, person: string)
    call("PED::SET_BLOCKING_OF_NON_TEMPORARY_EVENTS", "h,b->", person, true)
    local kind = order_type[person] or ORDER_TYPES[1]
    local ok, given = call("TASK::_TASK_INTIMIDATED_2", "h,h,i32,b,b,b,b,b->b", person, ped, kind,
        false, false, false, false, false)
    if ok and given ~= true then
        log("the game didn't give the ordered person the hands-up task")
    end
end

-- Text buffers for the game, made once per text.
local text_buffers: { [string]: buffer } = {}
local function text_buffer(text: string): buffer
    local b = text_buffers[text]
    if b == nil then
        b = c_text(text)
        text_buffers[text] = b
    end
    return b
end

local function save_frisks()
    local list = {}
    for _, id in frisk_group do
        table.insert(list, tostring(id))
    end
    if #list == 0 then
        vise.storage.remove("frisk_groups")
    else
        vise.storage.set("frisk_groups", table.concat(list, ","))
    end
end

-- Puts Frisk in the lock-on menu on a stopped person.
local function make_frisk(person: string)
    if buffer == nil then
        return
    end
    local ok, group = call("PLAYER::_REGISTER_INTERACTION_GROUP", "u32,v3,h,v3,b,b,i32,b,b->i32",
        FRISK.group, 0, 0, 0, person, 0, 0, 0, true, false, 0, false, false)
    if not ok or type(group) ~= "number" or group == 0 then
        if not warned.frisk then
            warned.frisk = true
            log("the game didn't make the Frisk option (" .. tostring(group) .. ")")
        end
        return
    end
    for _, flag in FRISK.group_flags do
        call("PLAYER::_ADD_INTERACTION_GROUP_FLAG", "i32,u32->", group, flag)
    end
    for _, context in FRISK.contexts do
        call("PLAYER::_ADD_INTERACTION_CONTEXT", "i32,u32->", group, context)
    end
    local ok_option, option = call("PLAYER::_ADD_INTERACTION_OPTION", "i32,u32->i32", group, FRISK.option)
    if not ok_option or type(option) ~= "number" or option == 0 then
        call("PLAYER::_UNREGISTER_INTERACTION_GROUP", "i32->", group)
        if not warned.frisk then
            warned.frisk = true
            log("the game didn't add the Frisk option (" .. tostring(option) .. ")")
        end
        return
    end
    call("PLAYER::_SET_PLAYER_ACTION_PROMPT_LABEL", "i32,u32->", option, FRISK.label)
    for _, flag in FRISK.option_flags do
        call("PLAYER::_ADD_INTERACTION_OPTION_FLAG", "i32,u32->", option, flag)
    end
    call("PLAYER::_SET_PLAYER_ACTION_PROMPT_ORDER", "i32,i32->", option, FRISK.order)
    call("VISE::_SET_INTERACTION_PROMPT_TEXT", "i32,buf->", option, text_buffer(if talk_list() then "Talk" else TALK_WORDS.frisk))
    call("PLAYER::_GRANT_INTERACTION", "i32->", option)
    -- Ask for ID and Let them go, the same way (see TALK_ROWS).
    local rows: { [string]: number } = {}
    for _, row in TALK_ROWS do
        local ok_row, id = call("PLAYER::_ADD_INTERACTION_OPTION", "i32,u32->i32", group, row.kind)
        if ok_row and type(id) == "number" and id ~= 0 and id ~= option then
            for _, flag in FRISK.option_flags do
                call("PLAYER::_ADD_INTERACTION_OPTION_FLAG", "i32,u32->", id, flag)
            end
            call("PLAYER::_SET_PLAYER_ACTION_PROMPT_ORDER", "i32,i32->", id, FRISK.order)
            call("VISE::_SET_INTERACTION_PROMPT_TEXT", "i32,buf->", id, text_buffer(TALK_WORDS[row.key]))
            call("PLAYER::_GRANT_INTERACTION", "i32->", id)
            rows[row.key] = id
        elseif not warned["row " .. row.key] then
            warned["row " .. row.key] = true
            log(string.format("the game didn't add our %s option (%s); the game's own row says it instead",
                TALK_WORDS[row.key], tostring(id)))
        end
    end
    call("PLAYER::_GRANT_INTERACTION_GROUP", "i32->", group)
    frisk_group[person] = group
    frisk_option[person] = option
    frisk_done[person] = nil
    talk_rows[person] = rows
    rows_made_at[person] = checks
    rows_logged[person] = nil
    save_frisks()
end

local function forget_rows(person: string)
    local rows = talk_rows[person]
    if rows ~= nil then
        for _, id in rows do
            row_done[id] = nil
        end
    end
    talk_rows[person] = nil
    rows_made_at[person] = nil
    rows_logged[person] = nil
end

local function drop_frisk(person: string)
    local group = frisk_group[person]
    if group == nil then
        return
    end
    call("PLAYER::_UNREGISTER_INTERACTION_GROUP", "i32->", group)
    frisk_group[person] = nil
    frisk_option[person] = nil
    frisk_done[person] = nil
    forget_rows(person)
    save_frisks()
end

-- Makes Frisk again on a stopped person if they have none or the game
-- dropped it (this also gives it back after a reload).
local function keep_frisk(person: string)
    local group = frisk_group[person]
    if group ~= nil then
        local ok, valid = call("PLAYER::_IS_INTERACTION_GROUP_VALID", "i32->b", group)
        if not ok or valid == true then
            return
        end
        log("the game dropped a Frisk option; making it again")
        frisk_group[person] = nil
        frisk_option[person] = nil
        forget_rows(person)
    end
    make_frisk(person)
end


-- Shows a talk result in the hint box, else the status text.
local function talk_result(title: string, text: string)
    if not show_hint(title, text .. " Press " .. ACCEPT_TOKEN .. " to close this.") then
        status_text(text)
    end
end

-- Whether someone was let go too recently for their insult to stop them again.
local function let_go_lately(person: string): boolean
    local at = let_go_at[person]
    if at == nil then
        return false
    end
    if checks - at > LET_GO_QUIET then
        let_go_at[person] = nil
        return false
    end
    return true
end

local function order_person(ped: string, person: string, why: string, ground: boolean?)
    local types = if ground then Resist.GROUND_TYPES else ORDER_TYPES
    local kind = types[math.random(#types)]
    order_type[person] = kind
    hands_up(ped, person)
    order_tries[person] = 0
    order_status[person] = nil
    order_state[person] = nil
    ordered[person] = true
    save_handles("ordered", ordered)
    make_frisk(person)
    log(string.format("ordered a person to stop, %s (by %s; reaction type %d)", if ground then "on the ground" else "hands up", why, kind))
    tell("order", person)
end

local drivers: { [string]: boolean } = {} -- pulled over (police_traffic): held because they're seated, not cuffed
-- keep_tasks: a driver in their seat; clearing their tasks could take them
-- out of the car, and police_traffic gives them the drive-off task.
local function release_person(person: string, keep_tasks: boolean?)
    held[person] = nil
    if not keep_tasks then
        call("TASK::CLEAR_PED_TASKS", "h,b->", person, false)
    end
    call("PED::SET_BLOCKING_OF_NON_TEMPORARY_EVENTS", "h,b->", person, false)
    drop_frisk(person)
    order_tries[person] = nil
    order_status[person] = nil
    order_state[person] = nil
    order_type[person] = nil
end

-- The state an ordered person's hands-up task is in, or -1 if none matched.
local function intimidated_state(person: string): number
    for state = 0, INTIMIDATED_STATES - 1 do
        local ok, yes = call("TASK::_IS_INTIMIDATED_TASK_IN_STATE", "h,i32->b", person, state)
        if not ok then
            return -1
        end
        if yes == true then
            return state
        end
    end
    return -1
end

-- Gives an ordered person their hands-up task again if something (the
-- taunt's own reaction) replaced it. Logs each status change it sees.
local function keep_hands_up(ped: string, person: string)
    local ok, status = call("TASK::GET_SCRIPT_TASK_STATUS", "h,i32,b->i32", person, INTIMIDATED_TASK, false)
    if not ok or type(status) ~= "number" then
        return
    end
    local state = intimidated_state(person)
    if status ~= order_status[person] or state ~= order_state[person] then
        order_status[person] = status
        order_state[person] = state
        log(string.format("ordered person: hands-up task status %d, state %d, insulting you: %s", status, state,
            tostring(is_insulting(person, ped))))
    end
    if status == TASK_WAITING or status == TASK_PERFORMING then
        return
    end
    local tries = order_tries[person] or 0
    if tries >= ORDER_TRIES then
        return
    end
    order_tries[person] = tries + 1
    call("TASK::CLEAR_PED_TASKS", "h,b->", person, false)
    hands_up(ped, person)
    log(string.format("ordered person's hands-up task was replaced; gave it again (%d of %d)", tries + 1, ORDER_TRIES))
end

local function release_all_ordered()
    local count = 0
    for person in ordered do
        release_person(person)
        tell("let_go", person)
        count += 1
    end
    table.clear(ordered)
    save_handles("ordered", ordered)
    if count > 0 then
        log(string.format("let %d ordered %s go", count, if count == 1 then "person" else "people"))
    end
end

-- A text-label native; when it fails (an older VISE), logs once and gives up
-- on the words for good.
local function label_call(name: string, sig: string, ...: any): (boolean, any)
    local ok, result = pcall(vise.native.call, name, sig, ...)
    if not ok then
        words_missing = true
        log('the prompt keeps saying Taunt: ' .. name .. " failed: " .. tostring(result))
    end
    return ok, result
end

-- Sets the lock-on prompts' words for `mode` (see words_mode). Setting the
-- same words again costs nothing, so on duty this also runs every few
-- seconds (`again`), in case the game dropped its text since.
local function set_words(mode: string, again: boolean?)
    if words_missing or buffer == nil then
        return
    end
    if mode == words_mode and words_shown ~= nil and not again then
        return
    end
    if mode == "off" then
        for _, label in ORDER_LABELS do
            if not label_call("VISE::_CLEAR_TEXT_LABEL", "u32->b", label) then
                return
            end
        end
        if not label_call("VISE::_CLEAR_TEXT_LABEL", "u32->b", GREET_LABEL) then
            return
        end
        if words_shown then
            log('the lock-on prompt says "Taunt" again')
        end
        words_shown = false
    else
        local word = if mode == "talk" then TALK_WORDS.let_go else ORDER_WORD
        local shown = false
        for i, label in ORDER_LABELS do
            local ok, set = label_call("VISE::_SET_TEXT_LABEL", "u32,buf->b", label, text_buffer(word))
            if not ok then
                return
            end
            if i == 1 then
                shown = set == true
            end
        end
        local ok_greet = if mode == "talk"
            then label_call("VISE::_SET_TEXT_LABEL", "u32,buf->b", GREET_LABEL, text_buffer(TALK_WORDS.id))
            else label_call("VISE::_CLEAR_TEXT_LABEL", "u32->b", GREET_LABEL)
        if not ok_greet then
            return
        end
        if shown ~= words_shown or mode ~= words_mode then
            log(if shown then 'the lock-on prompt says "' .. word .. '"' else "the game has no Taunt text loaded yet")
        end
        words_shown = shown
    end
    words_mode = mode
end

-- Let them go: they're released and walk off. A pulled-over driver still in
-- their seat (Let them drive off) gets no walk-off task, which took them out
-- of the car (live 2026-12-09): police_traffic hears police.let_go and has
-- them drive off.
local function let_go(person: string)
    local driver = drivers[person] == true
    drivers[person] = nil
    release_person(person, driver)
    ordered[person] = nil
    save_handles("ordered", ordered)
    if not driver then
        call("TASK::TASK_WANDER_STANDARD", "h,f32,i32->", person, 10.0, 0)
    end
    let_go_at[person] = checks
    last_let_go = person
    last_let_go_at = checks
    log(if driver then "let a pulled-over driver go; they drive off" else "let a person go (Let them go); they walk off")
    tell("let_go", person)
end

-- A Frisk press on any stopped person's option: its completed flag going true.
local function watch_frisks()
    for person, option in frisk_option do
        local ok, completed = call("PLAYER::_GET_HAS_INTERACTION_BEEN_COMPLETED", "i32->b", option)
        local now = ok and completed == true
        if now and not frisk_done[person] then
            if talk_list() then
                log("Talk pressed: the talk list opens")
                tell("talk", person)
            else
                log("Frisk pressed")
                tell("frisk", person)
                talk_result("Frisk", talk_text(person, "frisk"))
            end
        end
        frisk_done[person] = now
    end
    -- Our Ask for ID / Let them go options: the press itself is read from
    -- the button; this only logs that the menu showed ours.
    for _, rows in talk_rows do
        for key, id in rows do
            local ok, completed = call("PLAYER::_GET_HAS_INTERACTION_BEEN_COMPLETED", "i32->b", id)
            local now = ok and completed == true
            if now and not row_done[id] then
                log("our " .. TALK_WORDS[key] .. " option was pressed (the menu showed ours)")
            end
            row_done[id] = now
        end
    end
end

-- Once per stopped person, a second after their options are made and while
-- you're locked on to them: whether the game counts our options (and Frisk,
-- which shows white) as disabled or ready.
local function log_rows(person: string)
    local rows = talk_rows[person]
    local made = rows_made_at[person]
    if rows == nil or made == nil or rows_logged[person] or checks - made < ROWS_LOG_AFTER then
        return
    end
    rows_logged[person] = true
    local function state(id: number): string
        local ok_d, disabled = call("PLAYER::_IS_INTERACTION_DISABLED", "i32->b", id)
        local ok_r, ready = call("PLAYER::_IS_INTERACTION_READY", "i32,b->b", id, false)
        return string.format("disabled=%s ready=%s", if ok_d then tostring(disabled) else "?", if ok_r then tostring(ready) else "?")
    end
    local parts = {}
    local frisk = frisk_option[person]
    if frisk ~= nil then
        table.insert(parts, "Frisk " .. state(frisk))
    end
    for _, row in TALK_ROWS do
        local id = rows[row.key]
        table.insert(parts, TALK_WORDS[row.key] .. " " .. (if id ~= nil then state(id) else "not made"))
    end
    log("talk options on the person you're locked on to: " .. table.concat(parts, "; "))
end

-- A choice made elsewhere: "police.pick" from police_talk's list, or
-- "afk.press" from an AFK test run (tools\afk\afk_driver.luau). A button
-- ("order", "id", "frisk", "let_go") on a person (hex handle), handled by the
-- next watch_orders as if pressed while locked on to them.
local afk_press: { button: string, person: string }? = nil
for _, event in { "afk.press", "police.pick" } do
    vise.events.on(event, function(p: any)
        if type(p) == "table" and type(p.button) == "string" and type(p.person) == "string" then
            afk_press = { button = p.button, person = from_hex(p.person) }
        end
    end)
end

-- police_interact and police_talk ask when they load who is stopped or held
-- (cuffed) and whether you're on duty.
vise.events.on("police.ask_stopped", function(_p: any)
    tell_duty()
    for person in ordered do
        tell(if held[person] and not drivers[person] then "hold" else "stopped", person)
    end
end)

vise.events.on("police.list", function(p: any)
    talk_list_open = type(p) == "table" and p.open == true
    if not talk_list_open then
        greet_settle_until = checks + GREET_SETTLE -- the A that picked a row
    end
end)

-- police_dispatch: a call's box (shown when the hint box and the talk list
-- are free), the suspect's ID and frisk, and the shift report.
local dispatch_notices: { { title: string, body: string } } = {}
local shift_report: string? = nil
vise.events.on("police.notify", function(p: any)
    if type(p) == "table" and type(p.title) == "string" and type(p.body) == "string" then
        table.insert(dispatch_notices, { title = p.title, body = p.body })
    end
end)
vise.events.on("police.profile", function(p: any)
    if type(p) == "table" and type(p.person) == "string" then
        people.preset(from_hex(p.person), p.warrant, p.find, p.charge)
    end
end)
-- police_arrest's booking asks what was found on someone (answered at once).
-- police_talk asks before it opens its list: with a hint box up, one A both
-- closed the box and chose a row (live, 2026-12-09).
vise.events.on("police.hint_ask", function(_p: any)
    vise.events.emit("police.hint_state", { up = hud.showing() })
end)
vise.events.on("police.charges_ask", function(p: any)
    if type(p) == "table" and type(p.person) == "string" then
        local who = from_hex(p.person)
        local charges, days = people.charges(who)
        vise.events.emit("police.charges", { person = p.person, name = people.name(who), charges = charges, days = days })
    end
end)
vise.events.on("police.shift_report", function(p: any)
    if type(p) == "table" and type(p.text) == "string" then
        shift_report = p.text
    end
end)

-- police_traffic: a pulled-over driver is stopped, and held while seated (no
-- hands-up in a car); out of the car they're stopped as usual; left behind,
-- they're let go. Its answers need their ID and name, and it adds charges.
vise.events.on("police.pulled_over", function(p: any)
    if type(p) == "table" and type(p.person) == "string" then
        local who = from_hex(p.person)
        ordered[who] = true
        held[who] = true
        drivers[who] = true
        save_handles("ordered", ordered)
        tell("order", who)
        log("a pulled-over driver is stopped (held while seated)")
    end
end)
vise.events.on("police.out_of_car", function(p: any)
    local ped = player_ped()
    if type(p) == "table" and type(p.person) == "string" and ped ~= nil then
        local who = from_hex(p.person)
        drivers[who] = nil
        if ordered[who] then
            held[who] = nil
            order_type[who] = ORDER_TYPES[math.random(#ORDER_TYPES)]
            hands_up(ped, who)
            make_frisk(who)
            log("the driver is out of the car: hands up")
        end
    end
end)
vise.events.on("police.drop", function(p: any)
    if type(p) == "table" and type(p.person) == "string" then
        local who = from_hex(p.person)
        drivers[who] = nil
        if ordered[who] then
            release_person(who)
            ordered[who] = nil
            save_handles("ordered", ordered)
            log("let a stopped driver go (you left them behind)")
            tell("released", who)
        end
    end
end)
vise.events.on("police.id_ask", function(p: any)
    if type(p) == "table" and type(p.person) == "string" then
        local who = from_hex(p.person)
        if vise.native.handle_valid(who) then
            vise.events.emit("police.id", { person = p.person, text = talk_text(who, "id"), name = people.name(who) })
        end
    end
end)
-- police_waink: a person scanned with the phone's WAiNK app, in the hint box
-- once it and the talk list are free: someone wanted shows their ID as Ask
-- for ID gives it, anyone else a Doe name and their date of birth
-- (people.scan_text). Its own answer, not police.id: police_traffic takes
-- any police.id as its driver's.
vise.events.on("police.scan_ask", function(p: any)
    if on_duty and type(p) == "table" and type(p.person) == "string" then
        local who = from_hex(p.person)
        if vise.native.handle_valid(who) then
            table.insert(dispatch_notices, { title = "WAiNK", body = people.scan_text(who) })
        end
    end
end)
vise.events.on("police.charge", function(p: any)
    if type(p) == "table" and type(p.person) == "string" and type(p.what) == "string" then
        people.add_charge(from_hex(p.person), p.what)
    end
end)

for _, event in { "police.hold", "police.unhold" } do
    vise.events.on(event, function(p: any)
        if type(p) == "table" and type(p.person) == "string" then
            local who = from_hex(p.person)
            if event == "police.unhold" then
                held[who] = nil
            elseif ordered[who] then
                held[who] = true
                log("a stopped person was handed over to another script")
            end
        end
    end)
end

-- The person you just let go, if Order may mean them (see REORDER_CHECKS).
local function just_let_go(ped: string): string?
    local person = last_let_go
    if person == nil or checks - last_let_go_at > REORDER_CHECKS or ordered[person]
        or not vise.native.handle_valid(person) then
        return nil
    end
    local ok_dead, dead = call("ENTITY::IS_ENTITY_DEAD", "h->b", person)
    if not ok_dead or dead == true then
        return nil
    end
    local px, py, pz = player_coords(ped)
    local x, y, z = player_coords(person)
    if px == nil or x == nil then
        return nil
    end
    local d = math.sqrt((x - px) ^ 2 + (y - py) ^ 2 + (z - pz) ^ 2)
    if d > REORDER_M then
        return nil
    end
    return person
end

-- Order with no lock-on target read: the nearest person on foot within 60
-- degrees of where you face. Headings are radians; forward is (-sin, cos).
local function faced_person(ped: string): string?
    local x, y, z = player_coords(ped)
    local ok, h = call("ENTITY::GET_ENTITY_HEADING", "h->f32", ped)
    if x == nil or y == nil or z == nil or not ok or ped_type == nil then
        return nil
    end
    local best, reach = nil, ORDER_REACH_M
    for _, person in people_near(x, y, z, ped_type) do
        local px, py, pz = player_coords(person)
        if px ~= nil and py ~= nil and pz ~= nil and not ordered[person] and math.abs(pz - z) < 2 then
            local dx, dy = px - x, py - y
            local d = math.sqrt(dx * dx + dy * dy)
            if d > 0.2 and d < reach and (dy * math.cos(h) - dx * math.sin(h)) / d > 0.5 and not is_cop(person) then
                local _, human = call("PED::IS_PED_HUMAN", "h->b", person)
                local _, dead = call("ENTITY::IS_ENTITY_DEAD", "h->b", person)
                local _, riding = call("PED::IS_PED_IN_ANY_VEHICLE", "h,b,b,b->b", person, false, true, false)
                if human == true and dead == false and riding == false then
                    best, reach = person, d
                end
            end
        end
    end
    return best
end

-- Every tick on duty: a Taunt at the person you're locked on to orders them;
-- on someone already stopped, the talk menu.
local function watch_orders()
    local ped = player_ped()
    if ped == nil then
        return
    end
    local person, why_not = locked_on_person(ped)
    if person ~= nil then
        recent_person = person
        recent_check = checks
    elseif why_not ~= NO_TARGET then
        recent_person = nil -- locked on to someone or something else
    elseif recent_person ~= nil and checks - recent_check <= RECENT_CHECKS and vise.native.handle_valid(recent_person) then
        person = recent_person
    end
    if person ~= last_lock then
        last_lock = person
        was_insulting = person ~= nil and is_insulting(person, ped)
    end
    local ok_press, pressed = call("PAD::IS_CONTROL_JUST_PRESSED", "i32,u32->b", PLAYER_CONTROL, ORDER_ACTION)
    local taunt = ok_press and pressed == true
    local ok_id, asked = call("PAD::IS_CONTROL_JUST_PRESSED", "i32,u32->b", PLAYER_CONTROL, ID_ACTION)
    local greet = ok_id and asked == true
    if greet_settle_until ~= nil then
        local ok_down, down = call("PAD::IS_CONTROL_PRESSED", "i32,u32->b", PLAYER_CONTROL, ID_ACTION)
        if checks >= greet_settle_until and ok_down and down ~= true then
            greet_settle_until = nil
        elseif greet then
            log("ignored cross: it closed the hint box or the talk list")
            greet = false
        end
    end
    if talk_list_open then
        taunt = false
        greet = false
    end
    if taunt and person == nil and why_not == NO_TARGET then
        person = locked_on_person(ped, true)
        if person ~= nil then
            local x, y = player_coords(ped)
            local px, py = player_coords(person)
            local far = if x and y and px and py then math.sqrt((px - x) ^ 2 + (py - y) ^ 2) else 99
            local _, dead = call("ENTITY::IS_ENTITY_DEAD", "h->b", person)
            local _, riding = call("PED::IS_PED_IN_ANY_VEHICLE", "h,b,b,b->b", person, false, true, false)
            log(string.format("Order: no lock-on target read; the wider read gives someone %.0f m away%s", far,
                if dead ~= false then ", dead" elseif riding ~= false then ", in a vehicle" else ""))
            if far > 30 or dead ~= false or riding ~= false then
                person = nil -- not who you mean
            end
        end
        local back = if person == nil then just_let_go(ped) else nil
        if back ~= nil then
            person = back
            log("Order: the game reports no lock-on target; it means the person you just let go")
        elseif person == nil then
            person = faced_person(ped)
            if person ~= nil then
                log("Order: no lock-on target read; it means the person in front of you")
            end
        end
    end
    -- An AFK test run's stand-in press (see afk_press), on its own person.
    local fake = afk_press
    afk_press = nil
    if fake ~= nil and vise.native.handle_valid(fake.person) then
        person = fake.person
        taunt = fake.button == "order" or fake.button == "let_go"
        greet = fake.button == "id"
        log("press from another script: " .. fake.button)
        if fake.button == "order" and ordered[person] then
            taunt = false -- already stopped: Order on them would let them go
            tell("talk", person)
        end
        if fake.button == "frisk" and ordered[person] then
            log("Frisk pressed")
            tell("frisk", person)
            talk_result("Frisk", talk_text(person, "frisk"))
        end
        if fake.button == "where" and ordered[person] then
            log("Ask where they're going pressed")
            tell("where", person)
            talk_result("Where to?", talk_text(person, "where"))
        end
    end
    -- Before the presses act: Let them go removes the person's options.
    watch_frisks()
    if person ~= nil and ordered[person] then
        log_rows(person)
        if taunt then
            let_go(person)
        elseif greet then
            log("Ask for ID pressed")
            tell("id", person)
            talk_result("ID", talk_text(person, "id"))
        end
    elseif person == nil then
        if taunt then
            log("Taunt pressed, nobody ordered: " .. why_not)
        end
        if greet then
            log("Greet pressed, nobody locked on")
        end
    else
        if greet then
            log("Greet pressed on someone not stopped")
        end
        local insulting = is_insulting(person, ped)
        local why: string? = nil
        if taunt then
            why = "the Taunt button"
        elseif insulting and not was_insulting and not let_go_lately(person) then
            why = "their answer to your taunt"
        end
        was_insulting = insulting
        if why ~= nil then
            local how = resist.on_order(ped, person)
            if how ~= "resisting" then
                order_person(ped, person, why, how == "ground")
            end
        end
    end
    set_words(if person ~= nil and ordered[person] then "talk" else "order")
end

-- Lets ordered people go once you're ORDER_RELEASE_M away, and keeps the rest
-- with their hands up. Twice a second on duty.
local function hold_orders(ped: string)
    if next(ordered) == nil then
        return
    end
    local x, y, z = player_coords(ped)
    if x == nil or y == nil or z == nil then
        return
    end
    local changed = false
    for person in ordered do
        local ok, px, py, pz = pcall(vise.native.call, "ENTITY::GET_ENTITY_COORDS", "h,b->v3", person, true)
        local far = not ok or (px - x) ^ 2 + (py - y) ^ 2 + (pz - z) ^ 2 > ORDER_RELEASE_M ^ 2
        if held[person] then
            keep_frisk(person)
        elseif far then
            release_person(person)
            ordered[person] = nil
            changed = true
            log("let an ordered person go (you walked away)")
            tell("released", person)
        else
            keep_hands_up(ped, person)
            keep_frisk(person)
        end
    end
    if changed then
        save_handles("ordered", ordered)
    end
end

-- Who is around the player, to vise.log. While the people type is unknown it
-- tries all three entity types and keeps the one that lists the most people
-- (on a tie, the one with fewer other things).
local function census(ped: string)
    local x, y, z = player_coords(ped)
    if x == nil or y == nil or z == nil then
        return
    end
    local types = if ped_type ~= nil then { ped_type } else { 1, 2, 3 }
    local best_type, best_people, best_items = nil, 0, 0
    for _, t in types do
        local people, items = people_near(x, y, z, t)
        local cops, fleeing = 0, 0
        for _, person in people do
            if person ~= ped and is_cop(person) then
                cops += 1
                if is_fleeing(person) then
                    fleeing += 1
                end
            end
        end
        log(string.format(
            "within %d m (entity type %d): %d things, %d people, %d police, %d of them running away",
            CALM_RADIUS, t, items, #people, cops, fleeing
        ))
        if #people > best_people or (#people == best_people and #people > 0 and items < best_items) then
            best_type, best_people, best_items = t, #people, items
        end
    end
    if ped_type == nil and best_type ~= nil then
        ped_type = best_type
        vise.storage.set("ped_type", best_type)
        log(string.format("entity type %d lists people: the police near you are kept calm from now on", best_type))
    end
end

local function release_police(cop: string)
    call("PED::SET_BLOCKING_OF_NON_TEMPORARY_EVENTS", "h,b->", cop, false)
    -- "Can be damaged" clears the officer's setting whatever the group.
    call("ENTITY::SET_ENTITY_CAN_BE_DAMAGED_BY_RELATIONSHIP_GROUP", "h,b,u32->", cop, true, PLAYER_GROUP)
end

-- Gives every calmed officer their reactions back.
local function release_all_police()
    for cop in calmed do
        release_police(cop)
    end
    table.clear(calmed)
    save_calmed()
end

-- Keeps the police near the player calm. Runs every CALM_EVERY checks on duty.
local function calm_police(ped: string)
    if ped_type == nil then
        return
    end
    local x, y, z = player_coords(ped)
    if x == nil or y == nil or z == nil then
        return
    end
    local present: { [string]: boolean } = {}
    local count, fleeing = 0, 0
    local changed = false
    local group = group_of(ped)
    local people = people_near(x, y, z, ped_type)
    for _, person in people do
        if person ~= ped and is_cop(person) then
            present[person] = true
            count += 1
            -- Your group can't hurt them. Set every pass: an officer holds
            -- one such group, and yours can change.
            if group ~= nil then
                call("ENTITY::SET_ENTITY_CAN_BE_DAMAGED_BY_RELATIONSHIP_GROUP", "h,b,u32->", person, false, group)
            end
            if not calmed[person] then
                call("PED::SET_BLOCKING_OF_NON_TEMPORARY_EVENTS", "h,b->", person, true)
                calmed[person] = true
                calmed_total += 1
                changed = true
            end
            if is_fleeing(person) then
                fleeing += 1
                call("TASK::CLEAR_PED_TASKS", "h,b->", person, false)
                stopped_total += 1
            end
        end
    end
    -- Police who are no longer near react normally again.
    for cop in calmed do
        if not present[cop] then
            release_police(cop)
            calmed[cop] = nil
            changed = true
        end
    end
    if changed then
        save_calmed()
    end
    -- Temporary, while we test: one line whenever the picture changes.
    local summary = string.format("police within %d m: %d, running away: %d", CALM_RADIUS, count, fleeing)
    if summary ~= calm_summary then
        calm_summary = summary
        log(summary .. (if fleeing > 0 then " (stopped them)" else ""))
    end
end

-- Runs every tick while on duty.
local function keep_flags()
    local ped = player_ped()
    if ped == nil then
        return -- loading, or no player yet
    end

    -- A new player ped (after dying, or a character switch) needs everything.
    if applied_to ~= ped then
        local why = if applied_to == nil then "first time" else "new player character"
        set_flags(ped, true)
        log("duty flags set on the player (" .. why .. "); wanted level disabled = " .. tostring(wanted_disabled(ped)))
        leave_police(ped)
        applied_to = ped
        return
    end

    -- The game keeps turning the wanted flag off: put it back.
    if wanted_disabled(ped) == false then
        call("LAW::_SET_WANTED_ACTION_IGNORED_FOR_PED", "h,b->", ped, true)
    end
end

-- The backstop. Runs every CHECK_MS while on duty.
local function enforce(ped: string)

    -- The game raises the cap itself when it hands out stars: put it back.
    local ok_max, max = call("PLAYER::GET_MAX_WANTED_LEVEL", "->i32")
    if ok_max and max ~= 0 then
        call("PLAYER::SET_MAX_WANTED_LEVEL", "i32->", 0)
    end

    local ok_level, level = call("PLAYER::GET_PLAYER_WANTED_LEVEL", "h->i32", ped)
    local ok_score, score = call("LAW::GET_WANTED_SCORE", "h->i32", ped)
    if (ok_level and level > 0) or (ok_score and score > 0) then
        call("PLAYER::CLEAR_PLAYER_WANTED_LEVEL", "h->", ped)
        clears += 1
        if clean then
            -- One line per incident, not per check.
            log(string.format(
                "wanted level %d, score %d got through; cleared (%d clears so far)",
                if ok_level then level else -1,
                if ok_score then score else -1,
                clears
            ))
        end
        clean = false
    else
        clean = true
    end
end

local function go_on_duty()
    -- Remember the game's own cap once, so going off duty can restore it.
    if vise.storage.get("saved_max_wanted") == nil then
        local ok, max = call("PLAYER::GET_MAX_WANTED_LEVEL", "->i32")
        vise.storage.set("saved_max_wanted", if ok then max else DEFAULT_MAX_WANTED)
    end
    on_duty = true
    applied_to = nil
    clean = true
    clears = 0
    calm_summary = ""
    calmed_total = 0
    stopped_total = 0
    vise.storage.set("on_duty", true)
    tell_duty()
    log("ON DUTY (no wanted level; the police ignore you, stay calm near you and can't be hurt by you)")
    notify(
        "On duty",
        "The police treat you as one of their own: you can't get a wanted level and officers near you stay calm. Press F8 to go off duty. Press "
            .. ACCEPT_TOKEN
            .. " to close this."
    )
    keep_flags()
    set_words("order")
    local ped = player_ped()
    if ped ~= nil then
        enforce(ped)
        calm_police(ped)
    end
end

local function go_off_duty()
    local ped = player_ped()
    if ped ~= nil then
        set_flags(ped, false)
        leave_police(ped)
    end
    shift_report = nil
    vise.events.emit("police.shift_end", {}) -- police_dispatch answers with the report
    release_all_police()
    release_all_ordered()
    resist.clear()
    set_words("off")
    local saved = vise.storage.get("saved_max_wanted")
    call("PLAYER::SET_MAX_WANTED_LEVEL", "i32->", if type(saved) == "number" then saved else DEFAULT_MAX_WANTED)
    vise.storage.remove("saved_max_wanted")
    on_duty = false
    applied_to = nil
    vise.storage.set("on_duty", false)
    tell_duty()
    log(string.format(
        "OFF DUTY (wanted level and police back to normal; %d clears, %d officers calmed, %d stopped running while on duty)",
        clears, calmed_total, stopped_total
    ))
    notify(
        "Off duty",
        (if shift_report ~= nil then shift_report .. " " else "")
            .. "Wanted levels and the police are back to normal. Press F8 to go on duty. Press " .. ACCEPT_TOKEN .. " to close this."
    )
end

if not vise.native.available() then
    log("natives are not available, the mod does nothing")
    return
end

log("loaded, " .. (if on_duty then "ON duty" else "off duty") .. "; press " .. KEY .. " to switch")

-- Every tick: the keys, so a quick press is never missed, and the flag.
vise.on_tick(function()
    if not started then
        -- The first tick: the prompts' words to match the duty state (this
        -- also takes back words an earlier load of this file left), and
        -- Frisk options an earlier load left removed (stopped people get
        -- theirs back from hold_orders).
        started = true
        set_words(if on_duty then "order" else "off")
        tell_duty()
        if type(left_frisks) == "string" then
            local count = 0
            for id in string.gmatch(left_frisks, "%-?%d+") do
                call("PLAYER::_UNREGISTER_INTERACTION_GROUP", "i32->", tonumber(id))
                count += 1
            end
            log(string.format("removed %d Frisk option(s) an earlier load left", count))
            save_frisks()
        end
        left_frisks = nil
    end
    if hud.showing() then
        local by = hud.accept()
        if by ~= nil then
            vise.events.emit("police.hint_closed", {})
            if by == "the accept control" then
                greet_settle_until = checks + GREET_SETTLE
            end
        end
    end
    if #dispatch_notices > 0 and not hud.showing() and not talk_list_open then
        local n = table.remove(dispatch_notices, 1)
        notify(n.title, n.body .. " Press " .. ACCEPT_TOKEN .. " to close this.")
    end
    if vise.input.just_pressed(KEY) then
        -- Until the people type is known, find it now so the police are
        -- kept calm straight away.
        local ped = player_ped()
        if ped ~= nil and ped_type == nil then
            census(ped)
        end
        if on_duty then
            go_off_duty()
        else
            go_on_duty()
        end
    end
    if on_duty then
        keep_flags()
        watch_orders()
    end
end)

-- The backstop four times a second, the police twice a second, and the
-- notice's timer.
vise.on_tick(function()
    while true do
        vise.wait(CHECK_MS)
        checks += 1
        notice_tick(CHECK_MS)
        if on_duty and (words_shown == false or checks % WORDS_EVERY == 0) then
            set_words(if words_mode == "talk" then "talk" else "order", true)
        end
        local ped = player_ped()
        if ped ~= nil then
            if on_duty then
                enforce(ped)
                if checks % CALM_EVERY == 0 then
                    calm_police(ped)
                    hold_orders(ped)
                    for _, person in resist.tick(ped) do
                        order_person(ped, person, "giving up", true)
                    end
                end
                if ped_type == nil and checks % CENSUS_EVERY == 0 then
                    census(ped)
                end
            else
                -- Went off duty while there was no player (loading), or a
                -- reload left officers calmed (or an earlier version left
                -- you in the police's group): finish now.
                if vise.storage.get("saved_group") ~= nil then
                    leave_police(ped)
                end
                if next(calmed) ~= nil then
                    release_all_police()
                end
                if next(ordered) ~= nil then
                    release_all_ordered()
                end
            end
        end
    end
end)
end

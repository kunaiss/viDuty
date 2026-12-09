-- viDuty: Dispatch calls and the shift report.
--
-- On duty, Dispatch sends a call every few minutes: a hint box titled
-- Dispatch (police_duty shows it) and a text from the Dispatch contact on
-- the phone. The suspect is a real person 35-60 m from you who fits the
-- description (sex and age group read from the game). A GPS waypoint marks
-- them and moves when they walk off; within 40 m it goes and a line at the
-- bottom right says where they are ("Suspect: 18 m, to your left"). Their ID
-- and frisk match the call (the warrant, the stolen goods). A ticket or an
-- arrest closes the call, and so does Let them go; the suspect gone or dead,
-- 10 minutes without you near them, or going off duty cancels it. A call
-- that comes while you drive waits until the car stops (the hint box takes
-- the controls); a line says it's there meanwhile.
--
-- Going off duty: the shift report (stops, tickets, arrests, bookings,
-- calls) opens the Off duty box and comes as a text with the career totals.
-- Shift and career counts are kept in storage. No money anywhere.
--
-- Design: docs\superpowers\specs\2026-12-09-dispatch-shift-design.md.
-- Works with the other scripts through vise.events only (handles as hex):
--   in:  police.duty {on, ped_type}          duty, and which entity type lists people
--        police.order {person}               a stop (counted)
--        police.stopped / police.hold {person}  stopped or cuffed: no suspect
--        police.ticket {person, offence}     police_talk gave a ticket
--        police.arrested {person}            police_arrest: the cuffs go on
--        police.booked {person}              police_arrest: booked at a station
--        police.let_go / police.released {person}
--        police.list {open}                  the talk list is up
--        police.shift_end                    police_duty, going off duty
--        police.resist {person, how}         the suspect ran or fought: our line goes quiet
--        police.escaped {person}             a runner got away (police_duty): missed
--        afk.callout {kind?}                 a call now (AFK test runs)
--   out: police.notify {title, body}         police_duty's hint box
--        police.profile {person, kind, warrant?, find?}  the suspect's ID and frisk
--        police.shift_report {text}          the answer to police.shift_end
--        police.ask_stopped                  on load: duty state and who is stopped

return function(vise: any)
local People = require("viduty/people")
local Util = require("viduty/util")

local TICKS_PER_S = 60
local LOOK_EVERY = 30 -- ticks between looks at a call (half a second)
local FIRST_CALL_S = { 60, 120 } -- the first call this long after going on duty
local NEXT_CALL_S = { 120, 300 } -- the next this long after a call ends
local RETRY_S = 20 -- nobody fits, or you're busy: look again this much later
-- People listed this far around you. The near-point list is one pass over
-- every tracked person whatever the radius (traced 2026-12-09, safe to 300 m);
-- 60 m found nobody at the test save spot.
local SEARCH_M = 150.0
local NEAR_M = 35 -- a suspect is at least this far from you
local HEIGHT_M = 8 -- and not more than this above or below you
local ARRIVE_M = 40 -- closer: no waypoint, the line says where they are
local LEAVE_M = 60 -- farther again: the waypoint comes back
local MOVED_M = 25 -- the suspect walked this far from the waypoint: it moves
local GIVE_UP_S = 600 -- a call you don't come near for this long is cancelled
-- The suspect wanders within this of where the call put them (the game's
-- TASK_WANDER_IN_AREA, traced 2026-12-09): in the first live run a suspect
-- left on their own walked 270 m off and was gone.
local STAY_M = 12.0
local KEEP_S = 120.0 -- the suspect is kept from the game's cleanup this long, renewed
local KEEP_EVERY_S = 60
local LINE_S = 4 -- a closing line stays this long
local WAIT_DRIVING_S = 60 -- a call's box waits at most this long for the car to stop

-- The calls. %s is who it is ("A woman in her 20s"), the second %s a charge.
local KINDS = {
	wanted = {
		title = "Wanted person",
		say = "%s wanted for %s was seen near you.",
		charges = { "burglary", "assault", "car theft", "robbery", "failure to appear" },
	},
	shoplifter = {
		title = "Shoplifter",
		say = "%s walked out of a store without paying.",
		finds = { "a watch with the shop's tag still on", "two phone chargers still in the box",
			"a bottle of rum with a security tag", "three packs of razor blades" },
		charge = "shoplifting",
	},
	disturbance = {
		title = "Disturbance",
		say = "%s is shouting at people in the street.",
	},
	drunk = {
		title = "Drunk in public",
		say = "%s is drunk and bothering people.",
		finds = { "a half-empty bottle of vodka", "two open cans of beer" },
		charge = "public intoxication",
	},
}
local KIND_ORDER = { "wanted", "shoplifter", "disturbance", "drunk" }

-- The Dispatch contact: one of the game's message threads (RE:
-- docs\superpowers\specs\2026-12-09-dispatch-thread-re.md). Each text
-- delivers the thread's next message with our words on its label
-- (VISE::_SET_TEXT_LABEL, VISE::_ADD_TEXT_MESSAGE); once all are delivered
-- the same ones are worded again, the newest last. Empty: no phone texts.
local PHONE_NAME = "Dispatch"
local PHONE_NAME_LABEL = nil :: number?
local PHONE_MESSAGES = {} :: { { message: number, label: number } }

local COUNTS = { "stops", "tickets", "arrests", "booked", "answered", "missed", "shifts" }

local function log(message: string)
	vise.log("police_dispatch: " .. message)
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

local to_hex, from_hex = Util.to_hex, Util.from_hex
local people = People.new(call, log)

local function zero(): { [string]: number }
	local t = {}
	for _, k in COUNTS do
		t[k] = 0
	end
	return t
end

local function load_counts(key: string): { [string]: number }
	local stored = vise.storage.get(key)
	local t = zero()
	if type(stored) == "table" then
		for _, k in COUNTS do
			if type(stored[k]) == "number" then
				t[k] = stored[k]
			end
		end
	end
	return t
end

local on_duty = vise.storage.get("on") == true
local shift = load_counts("shift")
local career = load_counts("career")
local ped_type: number? = nil
local ticks = 0
local next_call_at: number? = nil -- tick of the next call
local busy: { [string]: boolean } = {} -- stopped or held by the other scripts
local list_open = false

type Call = {
	kind: string,
	person: string,
	title: string,
	text: string,
	started: number,
	seen: number, -- the last tick you were within ARRIVE_M (or the start)
	mark: { x: number, y: number }?, -- where our waypoint is
	near: boolean,
	stopped: boolean,
	kept_at: number,
	shown: boolean, -- its box was shown
}
local current: Call? = nil

local function save()
	vise.storage.set("shift", shift)
	vise.storage.set("career", career)
	vise.storage.set("on", on_duty)
end

local function pick<T>(list: { T }): T
	return list[math.random(#list)]
end

local function counted(n: number, one: string, many: string): string
	return string.format("%d %s", n, if n == 1 then one else many)
end

local function capital(s: string): string
	return string.upper(string.sub(s, 1, 1)) .. string.sub(s, 2)
end

-- "a woman in her 20s" from what the game says about a person.
local function describe(w: any): string
	local male, age = w.male, w.age
	if male == nil then
		return if age == 1 then "a teenager" elseif age == 5 then "an elderly person" else "someone"
	end
	local noun, their = if male then "a man" else "a woman", if male then "his" else "her"
	if age == 1 then
		return if male then "a teenage boy" else "a teenage girl"
	elseif age == 2 then
		return noun .. " in " .. their .. " 20s"
	elseif age == 3 then
		return noun .. " in " .. their .. " 30s or 40s"
	elseif age == 4 then
		return noun .. " in " .. their .. " 50s or 60s"
	elseif age == 5 then
		return "an elderly " .. (if male then "man" else "woman")
	end
	return noun
end

-- The status text at the bottom right, as the other scripts use it. The HUD
-- reads a game string object, characters at 0x28.
local line_left = 0 -- ticks until our line is taken off; 0: not ours
local function line(text: string, seconds: number)
	local ok, on = call("HUD::BUSYSPINNER_IS_ON", "->b")
	if not ok or (on == true and line_left <= 0) then
		return -- the game or another script is using it
	end
	local b = buffer.create(0x28 + #text + 1) -- zero-filled: ends with the NUL
	buffer.writestring(b, 0x28, text)
	if call("HUD::_BUSYSPINNER_SET_TEXT", "buf->", b) then
		line_left = math.max(1, math.floor(seconds * TICKS_PER_S))
		vise.storage.set("line", true) -- so a reload takes it off
	end
end

local function line_off()
	if line_left > 0 then
		line_left = 0
		call("HUD::BUSYSPINNER_OFF", "->")
		vise.storage.remove("line")
	end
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

-- The people within SEARCH_M of a point: the game's entity list in an
-- itemset, made and destroyed within this call (as police_duty does).
local function people_near(x: number, y: number, z: number): { string }
	local list: { string } = {}
	local ped_kind = ped_type
	if ped_kind == nil then
		return list
	end
	local ok_set, set = call("ITEMSETS::CREATE_ITEMSET", "b->i32", true)
	if not ok_set then
		return list
	end
	if call("ENTITY::_GET_ENTITIES_NEAR_POINT", "v3,f32,i32,i32->i32", x, y, z, SEARCH_M, set, ped_kind) then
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

-- Someone on foot 35-150 m away who could be a suspect: a person (not an
-- animal or an officer), alive, not in a vehicle, not stopped already.
local listed, in_range, why = 0, 0, "" -- for the log when no one fits
local function find_suspect(me: string): string?
	local x, y, z = position(me)
	if x == nil or y == nil or z == nil then
		return nil
	end
	local far: { string } = {}
	local near = people_near(x, y, z)
	listed = #near
	for _, person in near do
		if person ~= me and not busy[person] then
			local px, py, pz = position(person)
			if px ~= nil and py ~= nil and pz ~= nil and math.abs(pz - z) <= HEIGHT_M then
				local d = math.sqrt((px - x) ^ 2 + (py - y) ^ 2)
				if d >= NEAR_M and d <= SEARCH_M then
					table.insert(far, person)
				end
			end
		end
	end
	in_range, why = #far, ""
	-- In a random order; the first that passes every check.
	for i = #far, 2, -1 do
		local j = math.random(i)
		far[i], far[j] = far[j], far[i]
	end
	for _, person in far do
		local _, human = call("PED::IS_PED_HUMAN", "h->b", person)
		local _, cop = call("PED::_IS_PED_A_COP", "h->b", person)
		local _, dead = call("ENTITY::IS_ENTITY_DEAD", "h->b", person)
		local _, riding = call("PED::IS_PED_IN_ANY_VEHICLE", "h,b,b,b->b", person, false, true, false)
		if human == true and cop == false and dead == false and riding == false then
			return person
		end
		why ..= if human ~= true then " animal" elseif cop ~= false then " officer" elseif dead ~= false then " dead" else " in a vehicle"
	end
	return nil
end

local function in_moving_car(me: string): boolean
	local ok, riding = call("PED::IS_PED_IN_ANY_VEHICLE", "h,b,b,b->b", me, false, true, false)
	if not ok or riding ~= true then
		return false
	end
	local ok_car, car = call("PED::GET_VEHICLE_PED_IS_USING", "h->h", me)
	if not ok_car or not vise.native.handle_valid(car) then
		return false
	end
	local ok_stop, stopped = call("VEHICLE::IS_VEHICLE_STOPPED", "h->b", car)
	return ok_stop and stopped == false
end

-- The phone (see PHONE_MESSAGES).
local phone_off = false
local phone_words: { string } = {}
local phone_sent = 0
do
	local w, s = vise.storage.get("phone_words"), vise.storage.get("phone_sent")
	if type(w) == "table" then
		for _, text in w do
			if type(text) == "string" then
				table.insert(phone_words, text)
			end
		end
	end
	phone_sent = if type(s) == "number" then s else 0
end
local labels_set: { [number]: boolean } = {} -- labels given words, cleared on unload

local function set_label(label: number, text: string): boolean
	local ok, set = call("VISE::_SET_TEXT_LABEL", "u32,str->b", label, text)
	if ok and set == true then
		labels_set[label] = true
		return true
	end
	return false
end

-- Each delivered message shows its words: message i the i-th of the newest.
local function phone_label_all()
	if PHONE_NAME_LABEL ~= nil then
		set_label(PHONE_NAME_LABEL, PHONE_NAME)
	end
	local n = math.min(phone_sent, #PHONE_MESSAGES)
	for i = 1, n do
		local text = phone_words[#phone_words - n + i]
		if text ~= nil then
			set_label(PHONE_MESSAGES[i].label, text)
		end
	end
end

local function phone(text: string)
	if phone_off or #PHONE_MESSAGES == 0 then
		return
	end
	table.insert(phone_words, text)
	if phone_sent < #PHONE_MESSAGES then
		local m = PHONE_MESSAGES[phone_sent + 1]
		if PHONE_NAME_LABEL ~= nil then
			set_label(PHONE_NAME_LABEL, PHONE_NAME)
		end
		set_label(m.label, text)
		local ok, added = call("VISE::_ADD_TEXT_MESSAGE", "u32->b", m.message)
		if not ok or added ~= true then
			phone_off = true
			table.remove(phone_words)
			call("VISE::_CLEAR_TEXT_LABEL", "u32->b", m.label)
			log("the phone text wasn't added (" .. tostring(added) .. "); calls come without texts this session")
			return
		end
		phone_sent += 1
		log(string.format("phone text %d delivered", phone_sent))
	end
	while #phone_words > #PHONE_MESSAGES do
		table.remove(phone_words, 1)
	end
	phone_label_all()
	vise.storage.set("phone_words", phone_words)
	vise.storage.set("phone_sent", phone_sent)
end

local function schedule(range: { number })
	next_call_at = ticks + math.random(range[1], range[2]) * TICKS_PER_S
end

local function waypoint_off(c: Call)
	if c.mark ~= nil then
		c.mark = nil
		local ok, active = call("MAP::IS_WAYPOINT_ACTIVE", "->b")
		if ok and active == true then
			call("MAP::SET_WAYPOINT_OFF", "->")
		end
	end
end

local function waypoint_on(c: Call, x: number, y: number, z: number)
	if call("HUD::_SET_NEW_WAYPOINT_AT_COORD", "f32,f32,f32,i32->", x, y, z, 0) then
		c.mark = { x = x, y = y }
		log(string.format("waypoint on the suspect (%.0f, %.0f)", x, y))
	end
end

-- Shows a call's box (police_duty's hint box), unless you're driving: then a
-- line, and the box once the car stops.
local function show_call(c: Call, me: string)
	if in_moving_car(me) and ticks - c.started < WAIT_DRIVING_S * TICKS_PER_S then
		if line_left <= 0 then
			line("Dispatch: " .. c.title .. ". Stop to read the call.", LINE_S)
		end
		return
	end
	c.shown = true
	if vise.events.emit("police.notify", { title = "Dispatch", body = c.text .. " Waypoint set." }) == 0 then
		line("Dispatch: " .. c.title .. ". Waypoint set.", LINE_S)
	end
end

local function start_call(kind_key: string?)
	local me = player_ped()
	if me == nil then
		schedule({ RETRY_S, RETRY_S })
		return
	end
	local person = find_suspect(me)
	if person == nil then
		log(if ped_type == nil then "no call yet: police_duty hasn't found the people type" else string.format("no one fits a call near you (%d people within %d m, %d of them %d-%d m away:%s); looking again soon", listed, SEARCH_M, in_range, NEAR_M, SEARCH_M, why))
		schedule({ RETRY_S, RETRY_S })
		return
	end
	local kind = if kind_key ~= nil and KINDS[kind_key] ~= nil then kind_key else pick(KIND_ORDER)
	local k = KINDS[kind]
	local who = capital(describe(people.who(person)))
	local profile: { [string]: string } = { person = to_hex(person), kind = kind }
	local sentence
	if k.charges ~= nil then
		local charge = pick(k.charges)
		profile.warrant = charge
		sentence = string.format(k.say, who, charge)
	else
		sentence = string.format(k.say, who)
	end
	if k.finds ~= nil then
		profile.find = pick(k.finds)
		profile.charge = k.charge
	end
	vise.events.emit("police.profile", profile)
	local c: Call = {
		kind = kind,
		person = person,
		title = k.title,
		text = k.title .. ": " .. sentence,
		started = ticks,
		seen = ticks,
		mark = nil,
		near = false,
		stopped = false,
		kept_at = ticks,
		shown = false,
	}
	current = c
	next_call_at = nil
	call("PED::_BLOCK_PED_CLEANUP_FOR_TIME", "h,f32->", person, KEEP_S)
	local x, y, z = position(person)
	if x ~= nil and y ~= nil and z ~= nil then
		-- Once per call: task natives can fault when the game's task pool is full.
		call("TASK::TASK_WANDER_IN_AREA", "h,v3,f32,f32,f32,b->", person, x, y, z, STAY_M, 2.0, 6.0, false)
		waypoint_on(c, x, y, z)
	end
	log("call: " .. c.text)
	show_call(c, me)
	phone(c.text)
end

-- A call ends: answered (ticket, arrest, let go), missed (gone, too long) or
-- dropped (off duty: not counted).
local function end_call(how: string, words: string?)
	local c = current
	if c == nil then
		return
	end
	current = nil
	waypoint_off(c)
	line_off()
	-- Not stopped and still here (off duty, or given up on): free to walk off.
	if how ~= "answered" and not c.stopped and vise.native.handle_valid(c.person) then
		call("TASK::TASK_WANDER_STANDARD", "h,f32,i32->", c.person, 10.0, 0)
	end
	if how == "answered" or how == "missed" then
		shift[how] += 1
		save()
	end
	if words ~= nil then
		line(words, LINE_S)
	end
	log(string.format("call %s (%s)", how, c.kind))
	if on_duty then
		schedule(NEXT_CALL_S)
	end
end

-- Where the suspect is from you, for the line: ahead, behind, left, right.
local function where(me: string, x: number, y: number, mx: number, my: number): string
	local ok, h = call("ENTITY::GET_ENTITY_HEADING", "h->f32", me)
	local dx, dy = x - mx, y - my
	local d = math.sqrt(dx * dx + dy * dy)
	if not ok or type(h) ~= "number" or d < 1 then
		return string.format("Suspect: %d m away", math.floor(d + 0.5))
	end
	-- Headings are radians; forward is (-sin, cos), right is (cos, sin).
	local fwd = -dx * math.sin(h) + dy * math.cos(h)
	local right = dx * math.cos(h) + dy * math.sin(h)
	local a = math.deg(math.atan2(right, fwd))
	local side = if math.abs(a) <= 35 then "ahead" elseif math.abs(a) >= 145 then "behind you"
		elseif a > 0 then "to your right" else "to your left"
	return string.format("Suspect: %d m, %s", math.floor(d + 0.5), side)
end

-- Every LOOK_EVERY ticks while a call is open.
local function look(c: Call)
	local person = c.person
	if not vise.native.handle_valid(person) then
		end_call("missed", "Dispatch: the suspect is gone. Call cancelled.")
		return
	end
	local ok_dead, dead = call("ENTITY::IS_ENTITY_DEAD", "h->b", person)
	if ok_dead and dead == true then
		end_call("missed", "Dispatch: the suspect is down. Call cancelled.")
		return
	end
	local me = player_ped()
	if me == nil then
		return
	end
	if not c.shown then
		show_call(c, me)
	end
	if ticks - c.kept_at >= KEEP_EVERY_S * TICKS_PER_S then
		c.kept_at = ticks
		call("PED::_BLOCK_PED_CLEANUP_FOR_TIME", "h,f32->", person, KEEP_S)
	end
	if c.stopped then
		return -- the talk list and the other scripts take it from here
	end
	local x, y, z = position(person)
	local mx, my = position(me)
	if x == nil or y == nil or z == nil or mx == nil or my == nil then
		return
	end
	local d = math.sqrt((x - mx) ^ 2 + (y - my) ^ 2)
	if d <= ARRIVE_M then
		c.seen = ticks
		if not c.near then
			c.near = true
			waypoint_off(c)
			log("you're near the suspect")
		end
		if not list_open then
			line(where(me, x, y, mx, my), 1)
		end
	elseif c.near and d >= LEAVE_M then
		c.near = false
		line_off()
		waypoint_on(c, x, y, z)
	elseif not c.near and c.mark ~= nil and math.sqrt((x - c.mark.x) ^ 2 + (y - c.mark.y) ^ 2) >= MOVED_M then
		waypoint_on(c, x, y, z) -- they walked on
	end
	if ticks - c.seen >= GIVE_UP_S * TICKS_PER_S then
		end_call("missed", "Dispatch: no unit came. Call cancelled.")
	end
end

-- The shift report, built when police_duty asks (police.shift_end).
local function summary(t: { [string]: number }): string
	local calls = t.answered + t.missed
	return string.format("%s, %s, %s, %s, %s", counted(t.stops, "stop", "stops"),
		counted(t.tickets, "ticket", "tickets"), counted(t.arrests, "arrest", "arrests"),
		counted(t.booked, "booking", "bookings"),
		if calls == 0 then "no calls" else string.format("%d of %s answered", t.answered, counted(calls, "call", "calls")))
end

local phone_later: { string } = {} -- texts to send in the next tick
local function end_shift(): string
	local text = "Shift report: " .. summary(shift) .. "."
	for _, k in COUNTS do
		career[k] += shift[k]
	end
	career.shifts += 1
	local totals = string.format("Career: %s, over %s.", summary(career), counted(career.shifts, "shift", "shifts"))
	log(text .. " " .. totals)
	table.insert(phone_later, text .. " " .. totals)
	shift = zero()
	on_duty = false
	next_call_at = nil
	save()
	return text
end

-- Events: handled in the tick (natives belong there), except the shift
-- report, which police_duty waits for.
local pending: { { event: string, person: string?, p: any } } = {}
for _, event in { "police.duty", "police.order", "police.stopped", "police.hold", "police.ticket",
	"police.arrested", "police.booked", "police.let_go", "police.released", "police.resist", "police.escaped", "afk.callout" } do
	vise.events.on(event, function(p: any)
		local person = if type(p) == "table" and type(p.person) == "string" then from_hex(p.person) else nil
		table.insert(pending, { event = event, person = person, p = p })
	end)
end
vise.events.on("police.list", function(p: any)
	list_open = type(p) == "table" and p.open == true
end)
vise.events.on("police.shift_end", function(_p: any)
	if on_duty then
		vise.events.emit("police.shift_report", { text = end_shift() })
	end
end)

local function handle(e: { event: string, person: string?, p: any })
	local event, person, p = e.event, e.person, e.p
	local c = current
	local theirs = c ~= nil and person ~= nil and person == c.person
	if event == "police.duty" then
		if type(p.ped_type) == "number" then
			ped_type = p.ped_type
		end
		local now = p.on == true
		if now and not on_duty then
			on_duty = true
			shift = zero()
			save()
			schedule(FIRST_CALL_S)
			log("on duty: a new shift")
		elseif now and next_call_at == nil and current == nil then
			schedule(FIRST_CALL_S) -- loaded while on duty
		elseif not now then
			if current ~= nil then
				end_call("dropped")
			end
			if on_duty then
				end_shift() -- off duty without a report (police_duty didn't ask)
			end
			next_call_at = nil
		end
	elseif event == "afk.callout" then
		if on_duty and current == nil then
			start_call(if type(p) == "table" and type(p.kind) == "string" then p.kind else nil)
		end
	elseif person ~= nil then
		if event == "police.order" or event == "police.stopped" or event == "police.hold" then
			busy[person] = true
		elseif event == "police.let_go" or event == "police.released" then
			busy[person] = nil
		end
		if event == "police.order" then
			shift.stops += 1
		elseif event == "police.ticket" then
			shift.tickets += 1
		elseif event == "police.arrested" then
			shift.arrests += 1
		elseif event == "police.booked" then
			shift.booked += 1
		end
		save()
		if theirs and c ~= nil then
			if event == "police.order" or event == "police.hold" or event == "police.stopped" then
				if not c.stopped then
					c.stopped = true
					waypoint_off(c)
					line_off()
					log("the suspect is stopped")
				end
			elseif event == "police.ticket" then
				end_call("answered", "Call closed: " .. string.lower(c.title) .. ", ticket given.")
			elseif event == "police.arrested" then
				end_call("answered", "Call closed: " .. string.lower(c.title) .. ", arrested.")
			elseif event == "police.let_go" or event == "police.released" then
				end_call("answered", "Call closed: " .. string.lower(c.title) .. ", let go.")
			elseif event == "police.resist" then
				if not c.stopped then
					c.stopped = true -- police_duty's chase line takes over
					waypoint_off(c)
					line_off()
					log("the suspect resisted")
				end
			elseif event == "police.escaped" then
				end_call("missed", "Call closed: the suspect got away.")
			end
		end
	end
end

if not vise.native.available() then
	log("natives are not available, the mod does nothing")
	return
end

local first = true
vise.on_tick(function()
	if first then
		-- Natives aren't available while loading: a line a reload left up
		-- goes, the phone's words come back, and police_duty says whether
		-- you're on duty.
		first = false
		if vise.storage.get("line") == true then
			call("HUD::BUSYSPINNER_OFF", "->")
			vise.storage.remove("line")
		end
		if #PHONE_MESSAGES > 0 then
			phone_label_all()
		end
		log("loaded: " .. (if on_duty then "on duty" else "off duty") .. "; shift so far: " .. summary(shift))
		vise.events.emit("police.ask_stopped", {})
	end
	ticks += 1
	while #pending > 0 do
		handle(table.remove(pending, 1))
	end
	while #phone_later > 0 do
		phone(table.remove(phone_later, 1))
	end
	if line_left > 0 then
		line_left -= 1
		if line_left == 0 then
			call("HUD::BUSYSPINNER_OFF", "->")
			vise.storage.remove("line")
		end
	end
	if not on_duty then
		return
	end
	local c = current
	if c ~= nil then
		if ticks % LOOK_EVERY == 0 then
			look(c)
		end
	elseif next_call_at ~= nil and ticks >= next_call_at then
		if next(busy) ~= nil then
			schedule({ RETRY_S, RETRY_S }) -- busy with someone: later
		else
			start_call(nil)
		end
	end
end)

-- The words given to labels outlive the script unless cleared.
if vise.on_unload ~= nil then
	vise.on_unload(function(_reason: string)
		for label in labels_set do
			pcall(vise.native.call, "VISE::_CLEAR_TEXT_LABEL", "u32->b", label)
		end
	end)
end
end

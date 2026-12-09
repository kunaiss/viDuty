-- Police mod: arrests. Arrest on the talk list (police_talk) handcuffs the
-- stopped person and they stand still. Escort holds them by the arm; Let go
-- (a prompt) lets go of it. Sit in a car while holding someone and they get
-- in too, in the back only (a car without a back seat is refused); get out
-- and they get out and stand by it. Stop at a police station with them in the
-- back and they are booked: out, faded out, moved to the state prison. Let
-- them go uncuffs and frees them; Uncuff leaves them stopped.
-- Designs and native notes: docs\superpowers\specs\2026-12-08-*.md (arrest,
-- arrest-car, escort, arrest-anims, booking); nothing here reads the current
-- script thread.
--
-- Events (vise.events, handles as hex).
--   in:  police.arrest, police.let_go, police.uncuff {person}; police.escort
--        {person, on}; police.hold {person} (police_duty's answer on load:
--        cuffed ones are taken on); police.duty {on}; police.ask_stopped
--   out: police.hold, police.unhold, police.talk {person}; police.escorting
--        and police.in_car {person, on}; police.ask_stopped on load
--
-- Task natives stop the game if its task pool is full, so the standing task
-- is only given again once it has ended, and at most a few times in a row.

-- Shared code: lib\viduty_util / _clips / _booking.luau (require).
return function(vise: any)
local Util = require("viduty/util")
local Clips = require("viduty/clips")
local Booking = require("viduty/booking")

-- Task status: 0 waiting to start, 1 running, 2 seen running too; 7 ended.
-- Only 3 and up count as ended here: giving a task again while it runs
-- restarts it (seen live 2026-12-08).
local TASK_RUNNING_MAX = 2
local ENTER_SPEED = 1.0 -- walking to the car (0..3; above 2 is a sprint)
local CHECK_TICKS = 30 -- look at each arrested person twice a second
local MAX_AGAIN = 5 -- standing tasks given in a row without one running
local STRAY_M = 1.0 -- an arrested person this far from where they were told to stand walked off
-- An unpinned hold (you were getting in a vehicle, or took their arm from a
-- step away) ends further than this; Escort from further is refused. They're
-- pinned once within PIN_REACH_M, so nobody snaps to your side from afar.
local HOLD_MAX_M, PIN_REACH_M = 4.0, 3.0
-- Holding by the arm = pinned to your side (ATTACH_ENTITY_TO_ENTITY to your
-- root; offset +x right, +y forward, metres; safe in the escort RE). Let go =
-- DETACH_ENTITY. There's no walk cycle for them (no anim natives), so their
-- feet would slide; FEET tries the game's walk/idle motion states on them.
local PIN_RIGHT, PIN_FORWARD = 0.40, 0.15
local FEET = true
local FEET_MOVE_M = 0.4 -- you moved more than this between checks: walking
-- Clips (docs\superpowers\specs\2026-12-08-arrest-anims-design.md; natives and
-- the params buffer: ...-anims-re.md). A cuffing or uncuffing "move" plays a
-- clip on you and one on them from the same start point; the cuffs go on or
-- off when it ends. ANIMS = false: no clips at all, as before 2026-12-08 12:00.
local ANIMS = true -- false = no clips (instant cuff, motion-state legs): the revert switch
-- The paired cuff/uncuff clips (false: instant cuffs, as before the clips).
local PAIRED = true
local CUFF_CLIPS = {
	dict = vise.joaat("scripted@story@bil_preci@ig4_penthouse_arrest"),
	them = vise.joaat("arrest_near_side_lucia"), you = vise.joaat("arrest_near_sidearrest_officer"), seconds = 2.43,
	behind = 0.5, -- your clip starts this many metres behind them (tuned by eye)
	-- With leg IK off it holds your feet this many metres higher above your position than
	-- standing (live: 0.24-0.27): you're set lower by up to this while it plays.
	lift = 0.26,
}
local UNCUFF_CLIPS = {
	dict = vise.joaat("scripted@interactive_events@ie_bchar@ig4_unhandcuffs_ped"),
	them = vise.joaat("ziptie_to_idle_ped"), you = vise.joaat("ziptie_to_idle_jason"), seconds = 4.10,
	behind = 0.5,
	lift = 0,
}
-- Your feet and the lowering while your cuff clip plays: lib\viduty_clips.luau.
-- Their legs while you hold them: the cuffed walk and idle, looped.
local WALK_CLIPS = { dict = vise.joaat("gameplay@locomotion@male_generic@handcuffed"),
	walk = vise.joaat("walk"), idle = vise.joaat("idle") }
-- Player flags (eAnimPlayerFlags): APF_ISPLAYING 0x10 (the clip advances; without
-- it nothing moved live), APF_ISLOOPED 0x20, APF_ISFINISHAUTOREMOVE 0x8000.
local LOOPED = 0x30 -- playing, looped
local ONCE = 0x8010 -- playing, removed when it ends
local LEG_TRIES = 3 -- leg clips given without one seen playing; then motion states for the hold
local LOAD_TICKS = 70 -- about 2 s to load the clips, then the step happens without them
local SHOW_TICKS = 10 -- a clip not seen playing by then didn't play
local ANIM_TASK = 151 -- script task id of a primary scripted anim (RE)
local MOTION_WALK, MOTION_IDLE = 0xD827C3DB, 0x9072A713 -- joaat motionstate_walk / _idle
-- Kept from the game's cleanup while arrested: _BLOCK_PED_CLEANUP_FOR_TIME
-- (safe, no ownership; whether it works isn't proven), refreshed.
local KEEP_TICKS, KEEP_SECONDS = 150, 15.0
-- The car: GET_SCRIPT_TASK_STATUS ids of TASK_ENTER_VEHICLE and
-- TASK_LEAVE_ANY_VEHICLE. Seats: -1 driver, 0 front passenger, 1 and 2 behind.
local ENTER_TASK, LEAVE_TASK = 48, 53
-- Seated people with no task of ours get out again on their own (seen live:
-- half a second after sitting down). A long TASK_PAUSE keeps them sitting
-- (traced: a plain pool task, same give path as TASK_ENTER_VEHICLE, id 138).
local PAUSE_TASK, PAUSE_MS = 138, 600000
local FAST_TICKS = 3 -- while getting in: look this often, so the pause comes at once
local ENTER_WARP_MS = 15000 -- the game puts them in after this long
-- Ticks a person already getting in is given to sit down before the enter
-- task is tried again (seen live: the escort can start getting in by itself,
-- and our enter task then reads 8 although they're on their way in).
local ENTER_WAIT = 300
local CAR_TRIES = 2 -- enter or leave tasks before putting them in or out at once
local FREE_CHECKS = 20 -- let go in a car: checks (10 s) to get out before being taken out
local BACK_M = 0.4 -- seated at least this far behind you, or it isn't a back seat
local NOTICE_TICKS = 150 -- an on-screen line stays this long
-- Booking (stations, waypoint, prison): lib\viduty_booking.luau.

local function log(message: string)
	vise.log("police_arrest: " .. message)
end

local function call(name: string, sig: string, ...: any): (boolean, any, any, any)
	local ok, a, b, c = pcall(vise.native.call, name, sig, ...)
	if not ok then
		log(name .. " failed: " .. tostring(a))
		return false, nil, nil, nil
	end
	return true, a, b, c
end

local to_hex, from_hex = Util.to_hex, Util.from_hex

-- On-screen lines: the game's status text (bottom right), as police_duty
-- shows "On duty". The HUD reads a game string object, characters at 0x28.
local notice_left = 0
local function notice(text: string)
	log("on screen: " .. text)
	local ok, on = call("HUD::BUSYSPINNER_IS_ON", "->b")
	if not ok or (on == true and notice_left <= 0) then
		return -- the game is using it (saving, loading)
	end
	local b = buffer.create(0x28 + #text + 1)
	buffer.writestring(b, 0x28, text)
	if call("HUD::_BUSYSPINNER_SET_TEXT", "buf->", b) then
		notice_left = NOTICE_TICKS
		vise.storage.set("arrest_notice", true) -- so a reload takes it off
	end
end

type Arrested = {
	checked: boolean, -- the cuff was checked (the tick after cuffing)
	held: boolean, -- held by the arm (Escort)
	attached: boolean, -- pinned to your side now (off while you get in a vehicle)
	walking: boolean, -- the walk motion state was forced on them
	clip: number?, -- the walk or idle clip given last while pinned
	clip_unseen: number, -- leg clips given since one was seen playing
	clip_off: boolean, -- leg clips never showed this hold: motion states instead
	last_x: number, last_y: number, -- where you were at the last check while pinned
	again: number, -- standing tasks given since one was last seen running
	told_in_car: boolean, -- police.in_car {on = true} was sent for this ride
	phase: string?, -- nil on foot; "in": getting in or sitting in `car`; "out": getting out
	car: string?,
	seat: number?,
	moved: boolean?, -- put into their back seat once this ride (they sat elsewhere)
	booked: boolean?, -- handed over at a station: getting out, then faded and moved away
	car_tries: number, -- enter or leave tasks given in this phase
	out_checks: number, -- checks left to get out before being taken out
	paused_at: number, -- tick of the last pause task given (0: none)
	entering_at: number, -- tick they were first seen getting in by themselves (0: not)
	car_said: string?, -- the last car line logged, so each shows once
	car_trace: string?, -- the last seated/task trace logged
	rooted: boolean?, -- held still: move speed capped at 0 (standing cuffed)
	stand_x: number?, stand_y: number?, -- where they were last told to stand (nil: not yet seen)
	strays: number?, -- stand-again tasks given in a row for walking off
}

local arrested: { [string]: Arrested } = {}
local wanted: { string } = {} -- people to cuff on the next tick
local escorts: { { person: string, on: boolean } } = {} -- Escort / Let go, done on the next tick
local uncuffs: { string } = {} -- Uncuff, done in the tick
local reported: { string } = {} -- police.hold heard (police_duty's answer on load), looked at next tick
local freeing: { [string]: number } = {} -- let go while in a car: checks left to get out
local ticks = 0

local function player_ped(): string?
	local ok, ped = call("PLAYER::PLAYER_PED_ID", "->h")
	if ok and type(ped) == "string" and vise.native.handle_valid(ped) then
		return ped
	end
	return nil
end

-- Standing still where they are: the same long pause task that keeps seated
-- people sitting (traced safe, and live in cars).
local function stand(person: string): boolean
	return (call("TASK::TASK_PAUSE", "h,i32->", person, PAUSE_MS))
end

-- Held still while they stand cuffed: their move speed capped at 0. The standing task alone
-- doesn't stop someone already walking (after the clips, or let go of, they walked off live).
-- Lifted to escort, ride, uncuff or let go. Both natives only set a byte on the ped (traced).
local function root(person: string, state: Arrested)
	if call("PED::SET_PED_MAX_MOVE_BLEND_RATIO", "h,f32->", person, 0.0) then
		state.rooted = true
	end
end

local function unroot(person: string, state: Arrested?)
	if call("PED::_CLEAR_PED_MAX_MOVE_BLEND_RATIO", "h->", person) and state ~= nil then
		state.rooted = false
	end
end

-- Seated in a vehicle or getting in (safe; the car RE: arg 2 = getting in counts).
local function vehicle_busy(me: string): boolean
	local ok, yes = call("PED::IS_PED_IN_ANY_VEHICLE", "h,b,b,b->b", me, true, false, false)
	return ok and yes == true
end

local function position(entity: string): (number?, number?, number?)
	local ok, x, y, z = call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", entity, true)
	if not ok or type(x) ~= "number" then
		return nil, nil, nil
	end
	return x, y, z
end

-- Clips: lib\viduty_clips.luau.
type At = { x: number, y: number, z: number, deg: number }
local clip_kit = Clips.new(call, log, ANIMS)
local clips_ready, play, playing, stop_clip, place, feet_z = clip_kit.ready, clip_kit.play, clip_kit.playing, clip_kit.stop, clip_kit.place, clip_kit.feet_z

local function motion(person: string, state: Arrested, walking: boolean)
	if FEET and walking ~= state.walking
		and call("PED::FORCE_PED_MOTION_STATE", "h,u32,b,i32,b->b", person, if walking then MOTION_WALK else MOTION_IDLE, false, 0, false) then
		state.walking = walking
		log("held person: feet " .. (if walking then "walking" else "standing"))
	end
end

-- Their legs while pinned: the cuffed walk or idle clip once its dict is
-- loaded (given when you start or stop moving, or when it has ended);
-- the game's motion states until then.
local function legs(person: string, state: Arrested, walking: boolean)
	if state.clip_off or clips_ready(WALK_CLIPS.dict, false) ~= "ready" then
		motion(person, state, walking)
		return
	end
	if state.clip ~= nil then
		local ok_s, status = call("TASK::GET_SCRIPT_TASK_STATUS", "h,i32,b->i32", person, ANIM_TASK, false)
		if playing(person, WALK_CLIPS.dict, state.clip) or (ok_s and type(status) == "number" and status <= TASK_RUNNING_MAX) then
			state.clip_unseen = 0
		end
	end
	local clip = if walking then WALK_CLIPS.walk else WALK_CLIPS.idle
	local again = clip == state.clip
	if again and state.clip_unseen == 0 then
		return -- playing
	end
	local name = if walking then "walk" else "idle"
	if state.clip_unseen >= LEG_TRIES then
		if state.clip ~= nil then
			stop_clip(person, WALK_CLIPS.dict, state.clip)
			state.clip = nil
		end
		state.clip_off = true
		log(string.format("held person: %d leg clips given, none seen playing; motion states for this hold", LEG_TRIES))
		motion(person, state, walking)
		return
	end
	if not play(person, WALK_CLIPS.dict, clip, LOOPED) then
		return
	end
	state.clip = clip
	state.clip_unseen += 1
	log("held person: " .. name .. " clip" .. (if again then " had ended; given again" else ""))
end

local function pin(person: string, state: Arrested, me: string): boolean
	if not call("ENTITY::ATTACH_ENTITY_TO_ENTITY", "h,h,i32,v3,v3,b,b,b,b,i32->", person, me, -1,
		PIN_RIGHT, PIN_FORWARD, 0.0, 0.0, 0.0, 0.0, false, false, false, false, 2) then
		return false
	end
	call("ENTITY::SET_ENTITY_NO_COLLISION_ENTITY", "h,h,b->", person, me, false)
	state.attached = true
	state.last_x, state.last_y = position(me)
	state.last_x, state.last_y = state.last_x or 0, state.last_y or 0
	return true
end

local function unpin(person: string, state: Arrested)
	call("ENTITY::DETACH_ENTITY", "h,b,b->", person, false, false)
	state.attached = false
	if state.clip ~= nil then
		stop_clip(person, WALK_CLIPS.dict, state.clip)
		state.clip = nil
	end
	motion(person, state, false)
end

-- Escort: holding them by the arm, pinned to your side.
local function hold_arm(person: string, state: Arrested, me: string, far: number): boolean
	state.held = true
	if state.rooted then
		unroot(person, state)
	end
	clips_ready(WALK_CLIPS.dict, true) -- start loading the leg clips
	state.clip_unseen = 0
	state.clip_off = false
	vise.events.emit("police.escorting", { person = to_hex(person), on = true })
	if vehicle_busy(me) then
		log("holding them by the arm; you're in a vehicle, so not pinned to your side")
	elseif far > PIN_REACH_M then
		log(string.format("holding them by the arm; %.1f m away, pinned once you're closer", far))
	elseif pin(person, state, me) then
		log("holding them by the arm, pinned to your side")
	end
	return true
end

local function drop_arm(person: string, state: Arrested, why: string, stand_after: boolean)
	if state.attached then
		unpin(person, state)
	end
	state.held = false
	vise.events.emit("police.escorting", { person = to_hex(person), on = false })
	log("let go of their arm: " .. why)
	if stand_after and stand(person) then
		state.again = 0
		root(person, state)
	end
end

local function new_state(checked: boolean): Arrested
	return { checked = checked, held = false, attached = false, walking = false, clip_unseen = 0, clip_off = false, last_x = 0, last_y = 0, again = 0, told_in_car = false, car_tries = 0, out_checks = 0, paused_at = 0, entering_at = 0 }
end

local function forget(person: string)
	local state = arrested[person]
	arrested[person] = nil
	-- Handed back to the game, or not known (cuffed before a reload): free to move.
	if (state == nil or state.rooted) and vise.native.handle_valid(person) then
		unroot(person, nil)
	end
end

-- Kept from cleanup while arrested; to hand them back, the refresh just stops.
local function keep(person: string)
	call("PED::_BLOCK_PED_CLEANUP_FOR_TIME", "h,f32->", person, KEEP_SECONDS)
end

-- The cuffs go on (police.hold was sent already).
local function cuff_now(person: string)
	if not call("TASK::_CUFF_PED", "h->", person) then
		vise.events.emit("police.unhold", { person = to_hex(person) })
		return
	end
	arrested[person] = new_state(false)
end

-- The tick after cuffing: did it take? Then they stand where they are.
local function check_cuff(person: string, state: Arrested)
	state.checked = true
	local ok, cuffed = call("TASK::IS_PED_CUFFED", "h->b", person)
	if not ok or cuffed ~= true then
		log("the game didn't cuff them (cuffed " .. tostring(cuffed) .. "); the talk list opens again")
		forget(person)
		vise.events.emit("police.unhold", { person = to_hex(person) })
		vise.events.emit("police.talk", { person = to_hex(person) })
		return
	end
	keep(person)
	if stand(person) then
		root(person, state)
		state.stand_x, state.stand_y = position(person)
		log("arrested: cuffed, standing where they are")
	end
end

-- Cars only: no boats, bikes, quadbikes, planes or trains (model-table
-- lookups, traced safe). Not IS_THIS_MODEL_A_CAR: no street car passed it
-- live. Model hashes are 64 bits: u64, a hex string in Luau.
local NOT_CARS = { "BOAT", "BIKE", "QUADBIKE", "PLANE", "TRAIN" }
local no_back: { [string]: boolean } = {} -- cars whose seats 1 and 2 weren't behind you
local last_vehicle: string? = nil
local last_is_car = false
local last_why: string? = nil -- the on-screen line when a held person can't ride in it
local function is_car(vehicle: string): boolean
	if vehicle == last_vehicle then
		return last_is_car
	end
	local ok_m, model = call("ENTITY::GET_ENTITY_MODEL", "h->u64", vehicle)
	local car = ok_m and type(model) == "string"
	if car then
		for _, kind in NOT_CARS do
			local ok, yes = call("VEHICLE::IS_THIS_MODEL_A_" .. kind, "u64->b", model)
			if not ok or yes == true then
				car = false
				break
			end
		end
	end
	-- Arrested people ride in the back only: the two seats behind the front ones.
	last_why = nil
	if car then
		local ok, passengers = call("VEHICLE::GET_VEHICLE_MAX_NUMBER_OF_PASSENGERS", "h->i32", vehicle)
		if no_back[vehicle] or not ok or type(passengers) ~= "number" or passengers < 3 then
			car, last_why = false, "This car has no back seat"
		end
	end
	last_vehicle, last_is_car = vehicle, car
	if not last_is_car then
		log(if last_why ~= nil then "your car has no back seat; arrested people stay out of it"
			else "you're in a vehicle that isn't a car; arrested people stay out of it")
	end
	return last_is_car
end

-- The car you're sitting in (not getting in or out), or nil; and whether
-- you're sitting in any vehicle at all.
local function player_car(me: string): (string?, boolean)
	local ok, sitting = call("PED::IS_PED_SITTING_IN_ANY_VEHICLE", "h->b", me)
	if not ok or sitting ~= true then
		return nil, false
	end
	local ok_car, car = call("PED::GET_VEHICLE_PED_IS_USING", "h,b->h", me, false)
	if ok_car and type(car) == "string" and vise.native.handle_valid(car) and is_car(car) then
		return car, true
	end
	return nil, true
end

local function distance(a: string, b: string): number?
	local ok_a, ax, ay, az = call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", a, true)
	local ok_b, bx, by, bz = call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", b, true)
	if not ok_a or not ok_b or ax == nil or bx == nil then
		return nil
	end
	return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2 + (az - bz) ^ 2)
end

-- Why a hold has ended, or nil while it goes on. The game can skip an attach
-- silently, so the pin is checked too. Your own states the pin can't follow
-- you through each end the hold (not vaulting: they come along). All traced
-- safe (...-escort-enders-re.md).
local YOUR_ENDERS = {
	{ "PED::IS_PED_RAGDOLL", "you went limp (ragdoll)" },
	{ "PED::IS_PED_SWIMMING", "you're swimming" },
	{ "PED::IS_PED_SWIMMING_UNDER_WATER", "you're under water" },
	{ "PED::IS_PED_CLIMBING", "you're climbing" },
	{ "PED::_IS_PED_CLIMBING_LADDER", "you're on a ladder" },
}

local function your_ender(me: string): string?
	for _, ender in YOUR_ENDERS do
		local ok, on = call(ender[1], "h->b", me)
		if ok and on == true then
			return ender[2]
		end
	end
	return nil
end

local function lost_hold(person: string, state: Arrested, me: string): string?
	local ok, dead = call("ENTITY::IS_ENTITY_DEAD", "h->b", me)
	if ok and dead == true then
		return "you died"
	end
	local ender = your_ender(me)
	if ender ~= nil then
		return ender
	end
	if state.attached then
		local ok_a, on = call("ENTITY::IS_ENTITY_ATTACHED_TO_ENTITY", "h,h->b", person, me)
		if ok_a and on ~= true then
			return "the pin to your side didn't hold"
		end
	end
	return nil
end

-- Someone pinned to you that this script doesn't know (it reloaded while you
-- held them): unpinned, and police_interact told.
local function unpin_stray(person: string, me: string): boolean
	local ok, on = call("ENTITY::IS_ENTITY_ATTACHED_TO_ENTITY", "h,h->b", person, me)
	if not ok or on ~= true then
		return false
	end
	call("ENTITY::DETACH_ENTITY", "h,b,b->", person, false, false)
	vise.events.emit("police.escorting", { person = to_hex(person), on = false })
	log("unpinned someone held before this script loaded")
	return true
end

local function sitting_in(person: string, car: string): boolean
	local ok, yes = call("PED::IS_PED_SITTING_IN_VEHICLE", "h,h->b", person, car)
	return ok and yes == true
end

-- Sitting in a vehicle or still getting out of one.
local function in_a_car(person: string): boolean
	local ok, yes = call("PED::IS_PED_IN_ANY_VEHICLE", "h,b,b,b->b", person, false, true, false)
	return ok and yes == true
end

-- A free back seat (1 or 2), or nil. A seat someone is still walking to reads
-- as free, so seats given to arrested people count as taken. Only a seat the
-- game just called free is passed on: the enter task doesn't check the number.
local function free_seat(car: string, person: string): number?
	for seat = 1, 2 do
		local ok, yes = call("VEHICLE::IS_VEHICLE_SEAT_FREE", "h,i32->b", car, seat)
		local free = ok and yes == true
		for other, state in arrested do
			if other ~= person and state.phase == "in" and state.car == car and state.seat == seat then
				free = false
			end
		end
		if free then
			return seat
		end
	end
	return nil
end

-- The seat they ended up in (only asked once seated: the getter faults on a
-- vehicle without seat data otherwise).
local function seat_of(person: string): string
	local ok, seat = call("PED::GET_SEAT_PED_IS_USING", "h->i32", person)
	return if ok and type(seat) == "number" then tostring(seat) else "?"
end

-- Seated behind you, measured along the car's nose: the proof that it is a
-- back seat, whatever the seat numbers mean in this car. (Someone put nowhere
-- reads far off.)
local function in_back(person: string, me: string, car: string): boolean
	local px, py = position(person)
	local mx, my = position(me)
	local ok, fx, fy = call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", car)
	if px == nil or py == nil or mx == nil or my == nil or not ok or type(fx) ~= "number" or type(fy) ~= "number" then
		return false
	end
	local along = (px - mx) * fx + (py - my) * fy
	log(string.format("arrested person: seated %.2f m along the car from you (seat %s)", along, seat_of(person)))
	return along <= -BACK_M and along > -6
end

-- True when the line is new.
local function say(state: Arrested, line: string): boolean
	if state.car_said == line then
		return false
	end
	state.car_said = line
	log("arrested person: " .. line)
	return true
end

local function keep_cuffed(person: string)
	if in_a_car(person) then
		-- Not in a vehicle: cuffed again in his seat, he got out by himself seconds later
		-- (live). There their events are blocked again instead; cuffed once out.
		call("PED::SET_BLOCKING_OF_NON_TEMPORARY_EVENTS", "h,b->", person, true)
		return
	end
	local ok, cuffed = call("TASK::IS_PED_CUFFED", "h->b", person)
	if ok and cuffed ~= true and call("TASK::_CUFF_PED", "h->", person) then
		log("arrested person: the cuffs had come off; cuffed again")
	end
end

local function task_ended(person: string, task: number): boolean
	local ok, status = call("TASK::GET_SCRIPT_TASK_STATUS", "h,i32,b->i32", person, task, false)
	return ok and type(status) == "number" and status > TASK_RUNNING_MAX
end

-- Keeps a seated person sitting: a long pause task, given again only when it
-- has ended, and never twice within a check (the task pool).
local function hold_seat(person: string, state: Arrested, now: boolean)
	if ticks - state.paused_at < CHECK_TICKS and state.paused_at > 0 then
		return
	end
	if now or task_ended(person, PAUSE_TASK) then
		if call("TASK::TASK_PAUSE", "h,i32->", person, PAUSE_MS) then
			state.paused_at = ticks
		end
	end
end

local function get_in(person: string, state: Arrested, car: string, seat: number): boolean
	if not call("TASK::TASK_ENTER_VEHICLE", "h,h,i32,i32,f32,i32->", person, car, ENTER_WARP_MS, seat, ENTER_SPEED, 0) then
		return false
	end
	state.phase, state.car, state.seat = "in", car, seat
	state.car_tries += 1
	state.paused_at = 0 -- the enter task replaced any pause
	return true
end

-- A quiet trace of the car steps, logged when it changes: seated, in a
-- vehicle (getting out counts), and the enter or leave task's status.
local function car_trace(person: string, state: Arrested, task: number)
	local car = state.car
	local _, status = call("TASK::GET_SCRIPT_TASK_STATUS", "h,i32,b->i32", person, task, false)
	local _, paused = call("TASK::GET_SCRIPT_TASK_STATUS", "h,i32,b->i32", person, PAUSE_TASK, false)
	local line = string.format("seated %s, in a vehicle %s, %s task %s, pause task %s",
		if car ~= nil then tostring(sitting_in(person, car)) else "?", tostring(in_a_car(person)),
		if task == ENTER_TASK then "enter" else "leave", tostring(status), tostring(paused))
	if line ~= state.car_trace then
		state.car_trace = line
		log(string.format("arrested person (check %d): %s", ticks // CHECK_TICKS, line))
	end
end

local booking_kit = Booking.new({ call = call, log = log, notice = notice, say = say, position = position,
	arrested = arrested, free_checks = FREE_CHECKS, vise = vise })

-- The car part of the escort. Returns true when it looked after the person
-- this check (so the standing task is left alone).
local function car_step(person: string, state: Arrested, me: string, car: string?): boolean
	if car ~= nil then
		if state.phase == "out" and sitting_in(person, car) then
			state.phase, state.car = "in", car -- you got back in before they were out
		end
		if state.phase == "in" and state.car == car then
			car_trace(person, state, ENTER_TASK)
			if sitting_in(person, car) then
				if string.sub(state.car_said or "", 1, 11) ~= "in your car" then
					keep_cuffed(person)
					if not in_back(person, me, car) then
						if not state.moved and state.seat ~= nil then
							state.moved = true
							if call("PED::SET_PED_INTO_VEHICLE", "h,h,i32->", person, car, state.seat) then
								keep_cuffed(person)
								hold_seat(person, state, true)
								say(state, "not in the back; put into seat " .. state.seat)
							end
						else
							no_back[car], last_vehicle = true, nil
							say(state, "not behind you in their seat; this car is refused")
							notice("This car has no back seat")
						end
						return true
					end
					say(state, "in your car (seat " .. seat_of(person) .. ")")
				end
				hold_seat(person, state, false)
			elseif task_ended(person, ENTER_TASK) and state.seat ~= nil then
				if in_a_car(person) and (state.entering_at == 0 or ticks - state.entering_at < ENTER_WAIT) then
					-- On their way in already: let them finish, not start over.
					if state.entering_at == 0 then
						state.entering_at = ticks
						say(state, "already getting in; waiting for them to sit")
					end
				elseif state.car_tries < CAR_TRIES then
					if get_in(person, state, car, state.seat) then
						say(state, string.format("getting in your car again (try %d)", state.car_tries))
					end
				elseif state.car_tries == CAR_TRIES then
					state.car_tries += 1
					if call("PED::SET_PED_INTO_VEHICLE", "h,h,i32->", person, car, state.seat) then
						keep_cuffed(person)
						hold_seat(person, state, true) -- the same tick: no gap to get out in
						say(state, "didn't get in; put them in")
					end
				end
			end
			return true
		end
		local seat = free_seat(car, person)
		if seat == nil then
			if say(state, "no free back seat in your car") then
				notice("No free back seat")
			end
			return state.phase ~= nil
		end
		state.car_tries = 0
		state.entering_at = 0
		state.moved = false
		if get_in(person, state, car, seat) then
			say(state, "getting in your car")
			if not state.told_in_car then
				state.told_in_car = true
				vise.events.emit("police.in_car", { person = to_hex(person), on = true })
			end
		end
		return true
	end
	if state.phase == nil then
		return false
	end
	if state.phase == "in" then
		if in_a_car(person) then
			state.car_tries = 0
			if call("TASK::TASK_LEAVE_ANY_VEHICLE", "h,i32,i32->", person, 0, 0) then
				state.phase = "out"
				state.paused_at = 0
				state.car_tries = 1
				state.out_checks = FREE_CHECKS
				say(state, "getting out")
			end
			return true
		end
	elseif in_a_car(person) then -- "out", still getting out
		car_trace(person, state, LEAVE_TASK)
		-- A leave task can run on and on (a moving vehicle), so the time
		-- is capped as well as the tries.
		state.out_checks -= 1
		if state.car_tries <= CAR_TRIES and (state.out_checks <= 0 or task_ended(person, LEAVE_TASK)) then
			if state.car_tries < CAR_TRIES and state.out_checks > 0 then
				state.car_tries += 1
				call("TASK::TASK_LEAVE_ANY_VEHICLE", "h,i32,i32->", person, 0, 0)
			else
				state.car_tries = CAR_TRIES + 1
				if call("PED::_WARP_PED_OUT_OF_VEHICLE", "h->", person) then
					say(state, "didn't get out; took them out")
				end
			end
		end
		return true
	elseif state.out_checks > 0 and not task_ended(person, LEAVE_TASK) then
		-- Out of the seat but still climbing out ("in a vehicle" turns false first, live). A
		-- stand task now cuts that short: the game kept them in the car, and no pin held.
		state.out_checks -= 1
		car_trace(person, state, LEAVE_TASK)
		return true
	end
	if state.booked then
		-- Handed over: no longer ours. They fade (step_fading) and are moved away.
		forget(person)
		booking_kit.fade(person)
		if state.told_in_car then
			vise.events.emit("police.in_car", { person = to_hex(person), on = false })
		end
		return true
	end
	-- On foot again (or they never got in): they stand by the car.
	keep_cuffed(person)
	state.phase, state.car, state.seat, state.car_tries = nil, nil, nil, 0
	state.again = 0
	if state.told_in_car then
		state.told_in_car = false
		vise.events.emit("police.in_car", { person = to_hex(person), on = false })
	end
	if stand(person) then
		root(person, state)
		say(state, "out; standing by the car")
	end
	return true
end


-- Cuffing and uncuffing moves: a clip on you and one on them from the same
-- start point (their spot and heading), stepped every tick. Every end but
-- "their clip finished" stops your clip, so you're never left in it.
type Move = {
	kind: string, -- "cuff" or "uncuff"
	clips: typeof(CUFF_CLIPS),
	started: number, -- tick the clips were given; 0 while loading
	waited: number, -- ticks spent loading
	seen: boolean, -- their clip was seen playing
	me: string?, -- who got your clip
}


local moves: { [string]: Move } = {}

local function start_move(person: string, kind: string)
	local state = arrested[person]
	if state ~= nil and state.rooted then
		unroot(person, state) -- the uncuffing clips move them
	end
	moves[person] = { kind = kind, clips = if kind == "cuff" then CUFF_CLIPS else UNCUFF_CLIPS, started = 0, waited = 0, seen = false }
end

local function where(at: At?): string
	return if at == nil then "?" else string.format("%.2f, %.2f, %.2f facing %.0f", at.x, at.y, at.z, at.deg)
end

local function stop_pair(person: string, move: Move)
	stop_clip(person, move.clips.dict, move.clips.them)
	if move.me ~= nil then
		stop_clip(move.me, move.clips.dict, move.clips.you)
	end
end

-- Ends a move; does the cuffing (true: cuffed now) or the uncuffing if `step`.
local uncuff_now: (person: string) -> () = function(_person: string) end
local function finish_move(person: string, move: Move, why: string?, step: boolean): boolean
	moves[person] = nil
	if move.started > 0 then
		log(string.format("%s: clips over; they're at %s, you at %s", move.kind, where(place(person)),
			where(if move.me ~= nil then place(move.me) else nil)))
	end
	if why ~= nil then
		log(move.kind .. ": " .. why)
	end
	if not step then
		return false
	end
	if move.kind == "cuff" then
		cuff_now(person)
		return true
	end
	uncuff_now(person)
	return false
end

local function is_dead(ped: string): boolean
	local ok, dead = call("ENTITY::IS_ENTITY_DEAD", "h->b", ped)
	return ok and dead == true
end

local function step_move(person: string, move: Move): boolean
	local clips = move.clips
	if move.started == 0 then
		move.waited += 1
		local ready = clips_ready(clips.dict, move.waited == 1)
		if ready == "missing" then
			return finish_move(person, move, nil, true)
		elseif ready == "loading" then
			if move.waited > LOAD_TICKS then
				return finish_move(person, move, "the clips didn't load in time; done at once", true)
			end
			return false
		end
		if is_dead(person) then
			if move.kind == "cuff" then
				vise.events.emit("police.unhold", { person = to_hex(person) })
			end
			return finish_move(person, move, "they died before the clips; not done", false)
		end
		local me = player_ped()
		local far = if me ~= nil then distance(person, me) else nil
		if me == nil or is_dead(me) or vehicle_busy(me) or far == nil or far > PIN_REACH_M then
			return finish_move(person, move, "you're dead, in a vehicle or too far for the clips; done at once", true)
		end
		-- One start point for both clips (a paired clip is made around a shared origin).
		-- They are turned to face away from you, and yours starts on the line between you
		-- (on their spot you were shoved apart: live), at your own height. Behind them as
		-- they stood can be inside a wall: live, you were put in a building and fell through.
		local at = place(person)
		local mx, my, my_z = position(me)
		local ux, uy = 0.0, 0.0
		if at ~= nil and mx ~= nil and my ~= nil then
			local dx, dy = at.x - mx, at.y - my
			local d = math.sqrt(dx * dx + dy * dy)
			if d > 0.1 then
				ux, uy = dx / d, dy / d
				at.deg = math.deg(math.atan2(-ux, uy)) % 360 -- forward is -sin, cos (live numbers)
			end
		end
		-- Collision between you stays on: with it off you float up on top of them (live).
		if at == nil or not play(person, clips.dict, clips.them, ONCE, at) then
			return finish_move(person, move, "their clip couldn't be given; done at once", true)
		end
		local mine = { x = at.x - ux * clips.behind, y = at.y - uy * clips.behind, z = my_z or at.z, deg = at.deg }
		-- Where your feet stand now (standing, they're 0.85-1.25 m under your position).
		local ground = if clips.lift > 0 then feet_z(me) else nil
		move.me = if play(me, clips.dict, clips.you, ONCE, mine, clips.lift > 0) then me else nil
		if move.me ~= nil and ground ~= nil and mine.z - ground >= 0.85 and mine.z - ground <= 1.25 then
			clip_kit.lower(me, clips, mine.z, ground)
		end
		move.started = ticks
		log(string.format("%s: clips start; they're at %s, you at %s", move.kind, where(place(person)), where(place(me))))
		return false
	end
	if is_dead(person) then
		stop_pair(person, move)
		if move.kind == "cuff" then
			vise.events.emit("police.unhold", { person = to_hex(person) })
		end
		return finish_move(person, move, "they died; clips stopped", false)
	end
	local me = player_ped()
	local far = if me ~= nil then distance(person, me) else nil
	if me == nil or is_dead(me) or far == nil or far > HOLD_MAX_M or ticks - move.started > clips.seconds * 60 + 60 then
		stop_pair(person, move)
		return finish_move(person, move, "cut short (you died, too far apart, or too long); done at once", true)
	end
	-- Their clip counts as playing if the game says so or its task still runs.
	local read = playing(person, clips.dict, clips.them)
	local ok_t, theirs = call("TASK::GET_SCRIPT_TASK_STATUS", "h,i32,b->i32", person, ANIM_TASK, false)
	local on = read or (ok_t and type(theirs) == "number" and theirs <= TASK_RUNNING_MAX)
	if ticks - move.started == 3 then
		log(string.format("%s: 3 ticks in; they're at %s, you at %s", move.kind, where(place(person)), where(place(me))))
	end
	if on then
		move.seen = true
		return false
	end
	if move.seen then
		return finish_move(person, move, nil, true)
	end
	if ticks - move.started >= SHOW_TICKS then
		if move.me ~= nil then
			stop_clip(move.me, clips.dict, clips.you)
		end
		return finish_move(person, move, "their clip didn't play; done at once", true)
	end
	return false
end

-- Every tick while a move runs. True: someone was cuffed (checked next tick).
local function step_moves(): boolean
	local cuffed_now = false
	for person, move in moves do
		if not vise.native.handle_valid(person) then
			moves[person] = nil
			if move.me ~= nil and move.started > 0 then
				stop_clip(move.me, move.clips.dict, move.clips.you)
			end
			log(move.kind .. ": the person is gone")
		elseif step_move(person, move) then
			cuffed_now = true
		end
	end
	return cuffed_now
end

-- Arrest: police_duty stops their hands-up at once (police.hold); the cuffs
-- go on now, or when the cuffing clips end. True: cuffed now.
local function arrest(person: string): boolean
	if arrested[person] ~= nil or moves[person] ~= nil then
		log("already arrested")
		return false
	end
	if not vise.native.handle_valid(person) then
		log("the person is gone; no arrest")
		return false
	end
	vise.events.emit("police.hold", { person = to_hex(person) })
	vise.events.emit("police.arrested", { person = to_hex(person) }) -- counted by police_dispatch
	if ANIMS and PAIRED then
		start_move(person, "cuff")
		return false
	end
	cuff_now(person)
	return true
end

-- Twice a second. Only the person you hold gets in your car (the hold ends
-- as they get in); everyone else stands still, the standing task given again
-- once it has ended.
local function look_after(person: string, state: Arrested, me: string, car: string?, in_vehicle: boolean)
	local ok_dead, dead = call("ENTITY::IS_ENTITY_DEAD", "h->b", person)
	if ok_dead and dead == true then
		if state.held then
			drop_arm(person, state, "they died", false)
		end
		forget(person) -- handed back to the game
		log("an arrested person died")
		return
	end
	if ticks % KEEP_TICKS == 0 then
		keep(person)
	end
	if state.held or state.phase ~= nil then
		state.stand_x, state.stand_y, state.strays = nil, nil, 0 -- a new standing spot once they stand again
		if state.rooted then
			unroot(person, state)
		end
	elseif not state.rooted then
		root(person, state)
	end
	if state.phase ~= nil or (state.held and car ~= nil) then
		if state.held then
			drop_arm(person, state, "you got in a car", false)
		end
		if car_step(person, state, me, if state.booked then nil else car) then
			return
		end
	end
	if state.held then
		local why = if in_vehicle then "you got in a vehicle they can't ride in" else lost_hold(person, state, me)
		if in_vehicle and last_why ~= nil then
			notice(last_why)
		end
		if why == nil and not state.attached then
			-- Not pinned (you were getting in a vehicle, or took their arm
			-- from a step away): pinned once close, let go of if too far.
			-- Pinned, they move with you, teleports too.
			local far = if vehicle_busy(me) then nil else distance(person, me)
			if far ~= nil and far > HOLD_MAX_M then
				why = string.format("they're %.1f m from you", far)
			elseif far ~= nil and far <= PIN_REACH_M and pin(person, state, me) then
				log("held person: pinned to your side")
			end
		end
		if why ~= nil then
			drop_arm(person, state, why, true)
		elseif not state.attached then
			-- waiting: getting in a vehicle, or not close enough yet
		else
			local x, y = position(me)
			if x ~= nil and y ~= nil then
				local moved = math.sqrt((x - state.last_x) ^ 2 + (y - state.last_y) ^ 2)
				state.last_x, state.last_y = x, y
				legs(person, state, moved > FEET_MOVE_M)
			end
		end
		return
	end
	local ok, status = call("TASK::GET_SCRIPT_TASK_STATUS", "h,i32,b->i32", person, PAUSE_TASK, false)
	-- Walked off from where they were told to stand (the task can still read running): told
	-- again and held still again. Measured from that spot, not the last check: slow walkers
	-- never counted that way (live).
	local x, y = position(person)
	if x ~= nil and y ~= nil then
		local walked = if state.stand_x ~= nil and state.stand_y ~= nil then math.sqrt((x - state.stand_x) ^ 2 + (y - state.stand_y) ^ 2) else 0
		if state.stand_x == nil then
			state.stand_x, state.stand_y, state.strays = x, y, 0
		elseif walked <= STRAY_M then
			state.strays = 0
		else
			state.stand_x, state.stand_y = x, y
			local strays = (state.strays or 0) + 1
			state.strays = strays
			if strays <= MAX_AGAIN and stand(person) then
				root(person, state)
				log(string.format("arrested person: walked %.1f m off while told to stand (standing task status %s); told to stand again (%d of %d)",
					walked, tostring(status), strays, MAX_AGAIN))
				if strays == MAX_AGAIN then
					log("arrested person: keeps walking off; left as they are")
				end
				return
			end
		end
	end
	if not ok or type(status) ~= "number" then
		return
	end
	if status <= TASK_RUNNING_MAX then
		state.again = 0
		return
	end
	if state.again >= MAX_AGAIN then
		return
	end
	state.again += 1
	if stand(person) then
		log(string.format("arrested person: stopped standing still; told to stand again (%d of %d)", state.again, MAX_AGAIN))
		if state.again == MAX_AGAIN then
			log("arrested person: the standing task keeps ending; left as they are")
		end
	end
end

-- Escort (on) and Let go (off), from police_talk and police_interact.
local function escort_requests()
	local list = escorts
	escorts = {}
	for _, request in list do
		local person = request.person
		local state = arrested[person]
		if moves[person] ~= nil or (state ~= nil and not state.checked) then
			-- Mid-clip, or cuffed this tick: once that's over.
			table.insert(escorts, request)
			continue
		end
		if state == nil and request.on and vise.native.handle_valid(person) then
			-- Cuffed before this script (re)loaded: taken on now.
			local ok, cuffed = call("TASK::IS_PED_CUFFED", "h->b", person)
			if ok and cuffed == true then
				state = new_state(true)
				arrested[person] = state
				log("escort: cuffed before this script loaded; taken on")
				keep(person)
			end
		end
		local me = player_ped()
		if state == nil or not state.checked then
			log("escort: they aren't arrested")
			if not request.on and me ~= nil and vise.native.handle_valid(person) then
				unpin_stray(person, me)
			end
		elseif request.on and state.held then
			-- police_interact may have lost track (it reloaded): tell it again.
			vise.events.emit("police.escorting", { person = to_hex(person), on = true })
		elseif request.on then
			local far = if me ~= nil then distance(person, me) else nil
			if state.phase ~= nil then
				log("escort: not while they're in your car")
			elseif me == nil or far == nil or far > HOLD_MAX_M then
				log(string.format("escort: they're too far away (%s m)", if far ~= nil then string.format("%.1f", far) else "?"))
			else
				-- One arm at a time: whoever you held stands where they are.
				for other, other_state in arrested do
					if other ~= person and other_state.held then
						drop_arm(other, other_state, "you took someone else's arm", true)
					end
				end
				hold_arm(person, state, me, far)
			end
		elseif state.held then
			drop_arm(person, state, "you let go", true)
		end
	end
end

-- The cuffs come off but they stay stopped; on police.unhold police_duty
-- gives them hands up again. Someone cuffed before this script loaded is
-- unpinned first if still at your side.
uncuff_now = function(person: string)
	local state = arrested[person]
	forget(person)
	if not vise.native.handle_valid(person) then
		return
	end
	if state == nil then
		local me = player_ped()
		if me ~= nil then
			unpin_stray(person, me)
		end
		local ok, cuffed = call("TASK::IS_PED_CUFFED", "h->b", person)
		if not ok or cuffed ~= true then
			return
		end
	end
	if call("TASK::UNCUFF_PED", "h->", person) then
		log("uncuffed; they're stopped again")
	end
	vise.events.emit("police.unhold", { person = to_hex(person) })
end

-- Uncuff from the talk list: not in a car; the arm is let go of first. With
-- clips (someone this script knows), the cuffs come off when they end.
local function uncuff_requests()
	local list = uncuffs
	uncuffs = {}
	for _, person in list do
		local state = arrested[person]
		if moves[person] ~= nil or (state ~= nil and not state.checked) then
			table.insert(uncuffs, person) -- mid-clip, or cuffed this tick: once that's over
		elseif state ~= nil and in_a_car(person) then
			log("no uncuffing in a car; they stay cuffed")
		else
			if state ~= nil and state.held then
				drop_arm(person, state, "uncuffed", false)
			end
			if state ~= nil and ANIMS and PAIRED and vise.native.handle_valid(person) then
				start_move(person, "uncuff")
			else
				uncuff_now(person)
			end
		end
	end
end

-- People let go while in a car: once out, they walk off; if they don't get
-- out in time, they're taken out.
local function free_from_cars()
	for person, left in freeing do
		if not vise.native.handle_valid(person) then
			freeing[person] = nil
		elseif not in_a_car(person) or left <= 0 then
			if left <= 0 then
				call("PED::_WARP_PED_OUT_OF_VEHICLE", "h->", person)
			end
			freeing[person] = nil
			if call("TASK::TASK_WANDER_STANDARD", "h,f32,i32->", person, 10.0, 0) then
				log("let go: out of the car, and they walk off")
			end
		else
			freeing[person] = left - 1
		end
	end
end

vise.events.on("police.arrest", function(p: any)
	if type(p) == "table" and type(p.person) == "string" then
		table.insert(wanted, from_hex(p.person))
	end
end)

vise.events.on("police.escort", function(p: any)
	if type(p) == "table" and type(p.person) == "string" then
		table.insert(escorts, { person = from_hex(p.person), on = p.on == true })
	end
end)

vise.events.on("police.let_go", function(p: any)
	if type(p) ~= "table" or type(p.person) ~= "string" then
		return
	end
	local person = from_hex(p.person)
	local move = moves[person]
	if move ~= nil then
		-- Let go mid-clip (going off duty): both clips stop; never cuffed.
		moves[person] = nil
		if move.started > 0 then
			stop_pair(person, move)
		end
		log(move.kind .. ": let go mid-clip; clips stopped")
		if move.kind == "cuff" then
			return
		end
	end
	local state = arrested[person]
	local known = state ~= nil
	if state ~= nil and state.held then
		drop_arm(person, state, "let go", false)
	end
	forget(person)
	if not vise.native.handle_valid(person) then
		return
	end
	if known and in_a_car(person) then
		-- In a car: out first, then they walk off (free_from_cars).
		if call("TASK::TASK_LEAVE_ANY_VEHICLE", "h,i32,i32->", person, 0, 0) then
			freeing[person] = FREE_CHECKS
		end
	end
	if not known then
		-- Cuffed before this script (re)loaded: still take the cuffs off,
		-- and off your side if they were pinned there.
		local me = player_ped()
		if me ~= nil then
			unpin_stray(person, me)
		end
		local ok, cuffed = call("TASK::IS_PED_CUFFED", "h->b", person)
		if not ok or cuffed ~= true then
			return
		end
	end
	if call("TASK::UNCUFF_PED", "h->", person) then
		log("uncuffed and let go" .. (if known then "" else " (cuffed before this script loaded)"))
	end
end)

-- Uncuff (the talk list), done in the tick (uncuff_requests).
vise.events.on("police.uncuff", function(p: any)
	if type(p) == "table" and type(p.person) == "string" then
		table.insert(uncuffs, from_hex(p.person))
	end
end)

-- After a reload: police_duty answers the ask on load with police.hold for
-- the people it holds; cuffed ones are taken on (next tick).
vise.events.on("police.hold", function(p: any)
	if type(p) == "table" and type(p.person) == "string" then
		table.insert(reported, from_hex(p.person))
	end
end)

-- police_duty (re)loaded or went on duty: it may have lost who's cuffed.
vise.events.on("police.duty", function(p: any)
	if type(p) == "table" and p.on == true then
		for person in arrested do
			vise.events.emit("police.hold", { person = to_hex(person) })
		end
	end
end)

-- police_interact (re)loaded: who's held, and who's in your car.
vise.events.on("police.ask_stopped", function(_p: any)
	for person, state in arrested do
		if state.held then
			vise.events.emit("police.escorting", { person = to_hex(person), on = true })
		end
		if state.told_in_car then
			vise.events.emit("police.in_car", { person = to_hex(person), on = true })
		end
	end
end)

-- Another camera on screen (not the gameplay one, not the idle one) is what a
-- cutscene looks like; the game's own cutscene check isn't safe to call
-- (enders RE doc). Logged only, while it's learned when else that happens
-- (photo mode? the talk list?): it doesn't end a hold yet.
local other_camera = false
local function watch_camera()
	local ok_g, gameplay = call("CAMERA::IS_GAMEPLAY_CAM_RENDERING", "->b")
	local ok_i, idle = call("CAMERA::IS_CINEMATIC_IDLE_CAM_RENDERING", "->b")
	if not ok_g or not ok_i then
		return
	end
	local other = gameplay ~= true and idle ~= true
	if other ~= other_camera then
		other_camera = other
		local holding = false
		for _, state in arrested do
			holding = holding or state.held
		end
		log(if other
			then "another camera is on screen (a cutscene?)" .. (if holding then "; holding someone, the hold stays" else "")
			else "back to the gameplay camera")
	end
end

-- Someone police_duty holds whom this script doesn't know: cuffed before it
-- (re)loaded. Taken on, off your side if still pinned there, standing.
local function take_on_reported()
	local list = reported
	reported = {}
	local me = player_ped()
	for _, person in list do
		if arrested[person] == nil and me ~= nil and vise.native.handle_valid(person) then
			local ok, cuffed = call("TASK::IS_PED_CUFFED", "h->b", person)
			if ok and cuffed == true then
				local state = new_state(true)
				arrested[person] = state
				if not unpin_stray(person, me) then
					vise.events.emit("police.escorting", { person = to_hex(person), on = false })
				end
				keep(person)
				stand(person)
				log("taken on: cuffed before this script loaded")
			end
		end
	end
end

log("loaded: Arrest on the talk list handcuffs the person, and they stand still; Escort holds them by the arm")

vise.on_tick(function()
	ticks += 1
	if notice_left > 0 then
		notice_left -= 1
		if notice_left == 0 then
			call("HUD::BUSYSPINNER_OFF", "->")
			vise.storage.remove("arrest_notice")
		end
	elseif ticks == 1 and vise.storage.get("arrest_notice") == true then
		call("HUD::BUSYSPINNER_OFF", "->") -- left up by the previous load of this file
		vise.storage.remove("arrest_notice")
	end
	clip_kit.step_lowering()
	if booking_kit.fading() then
		booking_kit.step_fading(ticks)
	end
	if ticks == 1 then
		vise.events.emit("police.ask_stopped", {})
	end
	if #reported > 0 then
		take_on_reported()
	end
	if #escorts > 0 then
		escort_requests()
	end
	if #uncuffs > 0 then
		uncuff_requests()
	end
	if #wanted > 0 then
		local list = wanted
		wanted = {}
		local cuffed_now = false
		for _, person in list do
			cuffed_now = arrest(person) or cuffed_now
		end
		if cuffed_now then
			return -- the cuff is checked on the next tick
		end
	end
	if next(moves) ~= nil and step_moves() then
		return -- the cuff is checked on the next tick
	end
	if ticks % CHECK_TICKS == 0 then
		free_from_cars()
	end
	-- The pin comes off as soon as you start getting in a vehicle, so they
	-- aren't dragged through the door; the hold (and the car ride) stays.
	-- Your ragdoll, swim or climb ends it at once too.
	if ticks % FAST_TICKS == 0 then
		local you: string? = nil
		for person, state in arrested do
			if state.attached and vise.native.handle_valid(person) then
				you = you or player_ped()
				if you ~= nil and vehicle_busy(you) then
					unpin(person, state)
					log("held person: you're getting in a vehicle; unpinned from your side")
				elseif you ~= nil then
					local ender = your_ender(you)
					if ender ~= nil then
						drop_arm(person, state, ender, true)
					end
				end
			end
		end
	end
	if ticks % CHECK_TICKS == 0 then
		watch_camera()
	end
	local me: string? = nil
	local car: string? = nil
	local in_vehicle = false
	for person, state in arrested do
		if moves[person] ~= nil then
			continue -- mid-clip: a standing task now would cut it
		end
		if not state.checked or ticks % CHECK_TICKS == 0 or (state.phase == "in" and state.paused_at == 0 and ticks % FAST_TICKS == 0) then
			if not vise.native.handle_valid(person) then
				log("an arrested person is gone")
				forget(person)
			else
				if me == nil then
					me = player_ped()
					if me == nil then
						return
					end
					car, in_vehicle = player_car(me)
				end
				if not state.checked then
					check_cuff(person, state)
				else
					look_after(person, state, me, car, in_vehicle)
				end
			end
		end
	end
	if ticks % CHECK_TICKS == 0 then
		if me ~= nil or booking_kit.routing() then
			booking_kit.run(me or player_ped(), car)
		end
		booking_kit.check_gone(ticks)
	end
end)
end

-- viDuty: traffic stops (feature 5). On duty in a police car, turn the lights
-- on (the game's own siren control) and the car ahead of you pulls over. Once
-- it's stopped its driver counts as stopped: Interact (or Order) on them opens
-- the talk list with the driver's rows: Check licence, Run the plate, Order out
-- of the car, Let them drive off, Give a ticket. Some cars are stolen, and
-- some of those run. Design: docs\superpowers\specs\2026-12-09-traffic-stops-design.md;
-- natives: 2026-12-09-traffic-stops-re.md (all traced; task natives are given
-- once per change, never every tick: the task pool int3s when full).
--
-- Works with the other scripts through vise.events only (handles as hex):
--   in:  police.duty {on}                     on or off duty (police_duty)
--        police.let_go / police.released {person}  the driver let go: drive on
--        police.arrested {person}             the driver arrested: the stop ends
--        police.traffic_pick {button, person}  licence / plate / out (police_talk)
--        police.id {person, text, name}       police_duty's answer to police.id_ask
--        afk.pullover {stolen?, run?}         AFK runs: stop the nearest passing car
--                                             (stolen / run force the rolls)
--   out: police.pulled_over {person}          a driver stopped (police_duty holds them)
--        police.driver {person, on}           a seated stopped driver (police_talk rows)
--        police.out_of_car {person}           ordered out and out: hands up (police_duty)
--        police.drop {person}                 you left them behind: let go (police_duty)
--        police.id_ask {person}               the driver's ID and name, for the answers
--        police.charge {person, what}         a charge (stolen car, suspended licence)
--        police.notify {title, body}          an answer in the hint box (police_duty)
--        police.escaped {person}              a stolen car got away

return function(vise: any)
local Hud = require("viduty/hud")
local Util = require("viduty/util")
local Kit = require("viduty/kit")
local Patrol = require("viduty/patrol")

local POLL_MS = 500
local AHEAD_M = 20.0 -- the scan's centre: this far ahead of your car
local SCAN_M = 24.0 -- and this wide
local PICK_M = 35.0 -- the car ahead: at most this far
local FRONT_DOT = 0.85 -- in front of you (cosine)
local SAME_WAY_DOT = 0.5 -- going your way (cosine)
local PARK_AHEAD_M = 25.0 -- TASK_VEHICLE_PARK's point: this far ahead of them
local PARK_TYPE = 7 -- PullOverImmediate
local PARK_TOLERANCE = 30.0 -- degrees
local HALT_AFTER = 30 -- polls (15 s) still moving: the game's halt
local HALT_M, HALT_MS = 8.0, 60000
local STOPPED_SPEED = 0.5 -- m/s
local STOPPED_POLLS = 2
local LEAVE_M = 80.0 -- drive this far from a stopped car and it drives on
local WINDOW_M, AWAY_M = 3.0, 6.0 -- on foot this close to the driver: the talk list (again after AWAY_M)
local ESCAPE_M = 250.0 -- a runner this far away got away
local CAUGHT_M = 30.0 -- a runner stuck this close for CAUGHT_POLLS: stopped after all
local CAUGHT_POLLS = 6
local LINE_EVERY = 4 -- the chase line, every this many polls
local STOLEN_ONE_IN = 8
local RUN_ONE_IN = 3 -- of the stolen ones
local EXPIRED_ONE_IN = 8
local SUSPENDED_ONE_IN = 12
local DRIVE_SPEED, RUN_SPEED = 15.0, 35.0
local WANDER_FLAGS = 0x104083 -- the game's normal careful driving
local RUN_FLAGS = 0x100300 -- no stopping, off-road and oncoming to get round
local POLICE_CLASS = 18
local NOT_ROAD_CLASSES = { [13] = true, [14] = true, [15] = true, [16] = true, [21] = true }
local VEHICLES = 2 -- _GET_ENTITIES_NEAR_POINT: the vehicle type
local AFK_SEARCH_M = 300.0 -- AFK runs only: the save spot is off the main roads
local KEEP_S = 300.0
local WAIT_ACTION = 1 -- TASK_VEHICLE_TEMP_ACTION: wait
local PARK_TASK, LEAVE_TASK = 212, 53 -- GET_SCRIPT_TASK_STATUS ids (logged: far cars ignore the park task)
local OUT_RETRY, OUT_GIVE_UP = 14, 30 -- polls: give the leave task again, then they stay seated
local OWNERS = { "Maria Delgado", "Tyrone Banks", "Ashley Moreno", "Kevin Tran", "Denise Holloway",
	"Luis Ortega", "Brittany Shaw", "Marcus Webb", "Gloria Reyes", "Dale Whitaker" }

local function log(message: string)
	vise.log("police_traffic: " .. message)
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
local hud = Hud.new(call, log, vise)
local status_text = hud.status_text
-- The duty kit (feature 6): the uniform on duty, own clothes off duty.
local kit = Kit.new({ call = call, log = log, status = status_text, vise = vise })
local patrol = Patrol.new({ call = call, log = log, status = status_text, vise = vise })

type Stop = {
	car: string,
	driver: string,
	state: string, -- pulling, stopped, running, out
	polls: number,
	still: number,
	halted: boolean,
	plate: string,
	stolen: boolean,
	licence: string?, -- valid, expired, suspended: rolled at the first check
	owner: string?,
	talked: boolean, -- the list opened at the window; again once you've stepped away
	leave_m: number, -- this far away and the stop ends (farther for a far AFK pick)
}

local on_duty = false
local stop: Stop? = nil
local siren_was = false
local pending: { { event: string, p: any } } = {}
local id_answer: { text: string, name: string? }? = nil

local function position(entity: string): (number?, number?, number?)
	local ok, x, y, z = call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", entity, true)
	if ok and type(x) == "number" then
		return x, y, z
	end
	return nil, nil, nil
end

local function forward(entity: string): (number?, number?)
	local ok, x, y = call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", entity)
	if ok and type(x) == "number" and type(y) == "number" then
		local len = math.sqrt(x * x + y * y)
		if len > 0.001 then
			return x / len, y / len
		end
	end
	return nil, nil
end

local function task_status(person: string, task: number): string
	local ok, status = call("TASK::GET_SCRIPT_TASK_STATUS", "h,i32,b->i32", person, task, false)
	return if ok then tostring(status) else "?"
end

local function speed(entity: string): number
	local ok, s = call("ENTITY::GET_ENTITY_SPEED", "h->f32", entity)
	return if ok and type(s) == "number" then s else 0
end

local function player_ped(): string?
	local ok, ped = call("PLAYER::PLAYER_PED_ID", "->h")
	if ok and vise.native.handle_valid(ped) then
		return ped
	end
	return nil
end

local function seated(person: string): boolean
	local ok, yes = call("PED::IS_PED_IN_ANY_VEHICLE", "h,b,b,b->b", person, false, true, false)
	return ok and yes == true
end

local function distance(a: string, b: string): number?
	local ax, ay, az = position(a)
	local bx, by, bz = position(b)
	if ax == nil or ay == nil or az == nil or bx == nil or by == nil or bz == nil then
		return nil
	end
	return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2 + (az - bz) ^ 2)
end

-- The vehicles within r of a point: the game's entity list in an itemset,
-- made and destroyed within this call (as for people elsewhere).
local function cars_near(x: number, y: number, z: number, r: number): { string }
	local list: { string } = {}
	local ok_set, set = call("ITEMSETS::CREATE_ITEMSET", "b->i32", true)
	if not ok_set then
		return list
	end
	if call("ENTITY::_GET_ENTITIES_NEAR_POINT", "v3,f32,i32,i32->i32", x, y, z, r, set, VEHICLES) then
		local ok_n, n = call("ITEMSETS::GET_ITEMSET_SIZE", "i32->i32", set)
		for i = 0, (if ok_n then n else 0) - 1 do
			local ok_item, item = call("ITEMSETS::GET_INDEXED_ITEM_IN_ITEMSET", "i32,i32->i32", i, set)
			if ok_item then
				local ok_car, car = call("MISC::_GET_VEHICLE_FROM_INDEXED_ITEM", "i32->h", item)
				if ok_car and vise.native.handle_valid(car) then
					table.insert(list, car)
				end
			end
		end
	end
	call("ITEMSETS::DESTROY_ITEMSET", "i32->", set)
	return list
end

local function is_police_car(car: string): boolean
	local ok, law = call("VEHICLE::_IS_LAW_ENFORCEMENT_VEHICLE", "h->b", car)
	if ok and law == true then
		return true
	end
	local ok_c, class = call("VEHICLE::GET_VEHICLE_CLASS", "h->i32", car)
	return ok_c and class == POLICE_CLASS
end

-- A person driving a road car that isn't police, or nil.
local function stoppable_driver(car: string, me: string): string?
	if is_police_car(car) then
		return nil
	end
	local ok_c, class = call("VEHICLE::GET_VEHICLE_CLASS", "h->i32", car)
	if not ok_c or NOT_ROAD_CLASSES[class] then
		return nil
	end
	local ok_d, driver = call("VEHICLE::GET_PED_IN_VEHICLE_SEAT", "h,i32->h", car, -1)
	if not ok_d or not vise.native.handle_valid(driver) or driver == me then
		return nil
	end
	local ok_h, human = call("PED::IS_PED_HUMAN", "h->b", driver)
	local ok_dead, dead = call("ENTITY::IS_ENTITY_DEAD", "h->b", driver)
	if not ok_h or human ~= true or not ok_dead or dead == true then
		return nil
	end
	return driver
end

-- The car ahead of yours: in front, going your way, the nearest.
local function car_ahead(me: string, mine: string): (string?, string?)
	local x, y, z = position(mine)
	local fx, fy = forward(mine)
	if x == nil or y == nil or z == nil or fx == nil or fy == nil then
		return nil, nil
	end
	local best, best_driver, best_d = nil, nil, PICK_M
	for _, car in cars_near(x + fx * AHEAD_M, y + fy * AHEAD_M, z, SCAN_M) do
		if car ~= mine then
			local cx, cy = position(car)
			local tx, ty = forward(car)
			if cx ~= nil and cy ~= nil and tx ~= nil and ty ~= nil then
				local dx, dy = cx - x, cy - y
				local d = math.sqrt(dx * dx + dy * dy)
				if d > 1 and d < best_d and (dx * fx + dy * fy) / d > FRONT_DOT and tx * fx + ty * fy > SAME_WAY_DOT then
					local driver = stoppable_driver(car, me)
					if driver ~= nil then
						best, best_driver, best_d = car, driver, d
					end
				end
			end
		end
	end
	return best, best_driver
end

-- AFK runs: the nearest moving car with a driver, any direction.
local function passing_car(me: string): (string?, string?)
	local x, y, z = position(me)
	if x == nil or y == nil or z == nil then
		return nil, nil
	end
	local best, best_driver, best_d = nil, nil, AFK_SEARCH_M
	local cars = cars_near(x, y, z, AFK_SEARCH_M)
	local moving, driven = 0, 0
	for _, car in cars do
		local cx, cy, cz = position(car)
		if cx ~= nil and cy ~= nil and cz ~= nil and speed(car) > 2 then
			moving += 1
			local d = math.sqrt((cx - x) ^ 2 + (cy - y) ^ 2 + (cz - z) ^ 2)
			local driver = stoppable_driver(car, me)
			if driver == nil and moving <= 5 then
				local _, class = call("VEHICLE::GET_VEHICLE_CLASS", "h->i32", car)
				local _, law = call("VEHICLE::_IS_LAW_ENFORCEMENT_VEHICLE", "h->b", car)
				local _, seat_m1 = call("VEHICLE::GET_PED_IN_VEHICLE_SEAT", "h,i32->h", car, -1)
				local _, seat_0 = call("VEHICLE::GET_PED_IN_VEHICLE_SEAT", "h,i32->h", car, 0)
				local _, human = call("PED::IS_PED_HUMAN", "h->b", seat_m1)
				log(string.format("AFK: moving vehicle %d m: class %s, law %s, seat -1 %s (human %s), seat 0 %s", math.floor(d),
					tostring(class), tostring(law), tostring(vise.native.handle_valid(seat_m1)), tostring(human),
					tostring(vise.native.handle_valid(seat_0))))
			end
			if driver ~= nil then
				driven += 1
				if d < best_d then
					best, best_driver, best_d = car, driver, d
				end
			end
		end
	end
	log(string.format("AFK: %d vehicle(s) within %d m, %d moving, %d of those with someone to stop", #cars, AFK_SEARCH_M, moving, driven))
	return best, best_driver
end

-- A plate made from the car's handle (no native gives the real one): the
-- same car shows the same plate for the whole stop.
local function make_plate(car: string): string
	local h = 7
	for i = 1, #car do
		h = (h * 31 + string.byte(car, i)) % 2147483647
	end
	local letters = "ABCDEFGHJKLMNPRSTUVWXYZ"
	local function letter(n: number): string
		local k = n % #letters + 1
		return string.sub(letters, k, k)
	end
	return string.format("%d%s%s%s %03d", h % 9 + 1, letter(h // 9), letter(h // 207), letter(h // 4761), (h // 109503) % 1000)
end

local function id_of(person: string): (string?, string?)
	id_answer = nil
	vise.events.emit("police.id_ask", { person = to_hex(person) })
	local a = id_answer
	id_answer = nil
	if a == nil then
		return nil, nil
	end
	return a.text, a.name
end

local function charge(person: string, what: string)
	vise.events.emit("police.charge", { person = to_hex(person), what = what })
end

local function drive_on(s: Stop)
	if s.halted then
		call("VEHICLE::STOP_BRINGING_VEHICLE_TO_HALT", "h->", s.car)
	end
	if vise.native.handle_valid(s.driver) and seated(s.driver) and vise.native.handle_valid(s.car) then
		call("PED::SET_BLOCKING_OF_NON_TEMPORARY_EVENTS", "h,b->", s.driver, false)
		call("TASK::TASK_VEHICLE_DRIVE_WANDER", "h,h,f32,u32,b->", s.driver, s.car, DRIVE_SPEED, WANDER_FLAGS, false)
	end
end

local function end_stop(why: string)
	local s = stop
	if s == nil then
		return
	end
	stop = nil
	if s.state == "stopped" then
		vise.events.emit("police.driver", { person = to_hex(s.driver), on = false })
	end
	log("the stop ended: " .. why)
end

local function stopped(s: Stop, again: boolean?)
	s.state = "stopped"
	s.still = 0
	s.talked = false
	call("TASK::TASK_VEHICLE_TEMP_ACTION", "h,h,i32,i32->", s.driver, s.car, WAIT_ACTION, -1)
	if not again then
		vise.events.emit("police.pulled_over", { person = to_hex(s.driver) })
	end
	vise.events.emit("police.driver", { person = to_hex(s.driver), on = true })
	if again then
		return
	end
	status_text("They've stopped. Walk up and press Interact on the driver.")
	local me = player_ped()
	log(string.format("the car stopped (plate %s%s; %d m from you)", s.plate, if s.stolen then ", stolen" else "",
		math.floor(if me ~= nil then distance(me, s.car) or -1 else -1)))
end

local function run(s: Stop)
	s.state = "running"
	s.polls = 0
	s.still = 0
	call("PED::SET_BLOCKING_OF_NON_TEMPORARY_EVENTS", "h,b->", s.driver, true)
	call("TASK::TASK_VEHICLE_DRIVE_WANDER", "h,h,f32,u32,b->", s.driver, s.car, RUN_SPEED, RUN_FLAGS, false)
	charge(s.driver, "evading police")
	status_text("The car isn't stopping! Chase it.")
	log("a stolen car is running")
end

local function begin(car: string, driver: string, why: string, force: any)
	local stolen = math.random(STOLEN_ONE_IN) == 1
	if type(force) == "table" and type(force.stolen) == "boolean" then
		stolen = force.stolen
	end
	local runs = stolen and math.random(RUN_ONE_IN) == 1
	if type(force) == "table" and type(force.run) == "boolean" then
		runs = stolen and force.run
	end
	local s: Stop = {
		car = car,
		driver = driver,
		state = "pulling",
		polls = 0,
		still = 0,
		halted = false,
		plate = make_plate(car),
		stolen = stolen,
		talked = false,
		leave_m = LEAVE_M,
	}
	stop = s
	local me = player_ped()
	local d = if me ~= nil then distance(me, car) else nil
	if d ~= nil then
		s.leave_m = math.max(LEAVE_M, d + 30)
	end
	call("PED::_BLOCK_PED_CLEANUP_FOR_TIME", "h,f32->", driver, KEEP_S)
	log(string.format("pulling over a car (%s; %.1f m/s%s)", why, speed(car), if s.stolen then "; stolen" else ""))
	if runs then
		run(s)
		return
	end
	call("PED::SET_BLOCKING_OF_NON_TEMPORARY_EVENTS", "h,b->", driver, true)
	local x, y, z = position(car)
	local fx, fy = forward(car)
	local ok_h, heading = call("ENTITY::GET_ENTITY_HEADING", "h->f32", car)
	if x ~= nil and y ~= nil and z ~= nil and fx ~= nil and fy ~= nil and ok_h and type(heading) == "number" then
		call("TASK::TASK_VEHICLE_PARK", "h,h,v3,f32,i32,f32,b->", driver, car,
			x + fx * PARK_AHEAD_M, y + fy * PARK_AHEAD_M, z, heading, PARK_TYPE, PARK_TOLERANCE, false)
	end
	status_text("Pulling over the car ahead.")
end

local function watch(me: string, s: Stop)
	if not vise.native.handle_valid(s.car) or not vise.native.handle_valid(s.driver) then
		end_stop("the car or driver is gone")
		return
	end
	local ok_dead, dead = call("ENTITY::IS_ENTITY_DEAD", "h->b", s.driver)
	if ok_dead and dead == true then
		end_stop("the driver is dead")
		return
	end
	local d = distance(me, s.car) or 0
	s.polls += 1
	if s.state == "running" then
		if d > ESCAPE_M then
			status_text("They got away.")
			vise.events.emit("police.escaped", { person = to_hex(s.driver) })
			end_stop(string.format("the stolen car got away (%d m)", math.floor(d)))
			return
		end
		if d < CAUGHT_M and speed(s.car) < 1 then
			s.still += 1
			if s.still >= CAUGHT_POLLS then
				log("the stolen car is stuck near you")
				stopped(s)
			end
		else
			s.still = 0
		end
		if s.state == "running" and s.polls % LINE_EVERY == 0 then
			status_text(string.format("Chase: %d m.", math.floor(d)))
		end
		return
	end
	if s.state == "out" then
		if not seated(s.driver) then
			vise.events.emit("police.out_of_car", { person = to_hex(s.driver) })
			end_stop("the driver is out")
		elseif s.polls == OUT_RETRY then
			log(string.format("still seated (%d m away, leave task %s): asking again", math.floor(d), task_status(s.driver, LEAVE_TASK)))
			call("TASK::TASK_LEAVE_ANY_VEHICLE", "h,i32,i32->", s.driver, 0, 0)
		elseif s.polls >= OUT_GIVE_UP then
			-- They stay in their seat: the stop goes on (talk to them again).
			log(string.format("didn't get out (%d m away, leave task %s); still stopped", math.floor(d), task_status(s.driver, LEAVE_TASK)))
			stopped(s, true)
			status_text("They won't get out. Talk to them again.")
		end
		return
	end
	if d > s.leave_m then
		if s.state == "stopped" then
			-- police_duty lets them go at once (their tasks cleared), then they drive on.
			vise.events.emit("police.drop", { person = to_hex(s.driver) })
			drive_on(s)
			end_stop("you drove away")
		else
			drive_on(s)
			end_stop("you drove away before they stopped")
		end
		return
	end
	if s.state == "stopped" then
		-- Walk up to the driver: the talk list opens (Interact works too, if the
		-- game shows it on someone seated).
		local near = distance(me, s.driver)
		if near ~= nil and not seated(me) then
			if near <= WINDOW_M and not s.talked then
				s.talked = true
				vise.events.emit("police.talk", { person = to_hex(s.driver) })
				log("at the driver's window: talk list")
			elseif near > AWAY_M then
				s.talked = false
			end
		end
	elseif s.state == "pulling" then
		if speed(s.car) < STOPPED_SPEED then
			s.still += 1
			if s.still >= STOPPED_POLLS then
				stopped(s)
			end
		else
			s.still = 0
			if s.polls % 8 == 0 then
				log(string.format("pulling over: %d m away, %.1f m/s, park task %s", math.floor(d), speed(s.car), task_status(s.driver, PARK_TASK)))
			end
			if s.polls == HALT_AFTER and not s.halted then
				s.halted = true
				call("VEHICLE::_BRING_VEHICLE_TO_HALT_MS", "h,f32,i32,b,b->", s.car, HALT_M, HALT_MS, false, false)
				log("still moving after 15 s: the game's halt")
			end
		end
	end
end

local function licence(s: Stop)
	local text, _ = id_of(s.driver)
	if s.licence == nil then
		s.licence = if math.random(SUSPENDED_ONE_IN) == 1 then "suspended"
			elseif math.random(EXPIRED_ONE_IN) == 1 then "expired" else "valid"
		if s.licence == "suspended" then
			charge(s.driver, "driving while suspended")
		end
	end
	local words = if s.licence == "valid" then "Licence: valid."
		elseif s.licence == "expired" then "Licence: expired."
		else "Licence: suspended. Charge: driving while suspended."
	vise.events.emit("police.notify", { title = "Licence", body = (if text ~= nil then text .. " " else "") .. words })
	log("licence checked: " .. s.licence)
end

local function plate(s: Stop)
	if s.owner == nil then
		local _, name = id_of(s.driver)
		s.owner = if s.stolen or name == nil then OWNERS[math.random(#OWNERS)] else name
		if s.stolen then
			charge(s.driver, "car theft")
		end
	end
	local body = string.format("Plate %s: registered to %s.", s.plate, s.owner :: string)
	body ..= if s.stolen then " Reported stolen. Charge: car theft." else " No reports."
	vise.events.emit("police.notify", { title = "Plate check", body = body })
	log("plate run: " .. (if s.stolen then "stolen" else "clean"))
end

local function order_out(s: Stop)
	if s.state ~= "stopped" then
		return
	end
	if s.halted then
		call("VEHICLE::STOP_BRINGING_VEHICLE_TO_HALT", "h->", s.car)
		s.halted = false
	end
	s.state = "out"
	s.polls = 0
	vise.events.emit("police.driver", { person = to_hex(s.driver), on = false })
	call("TASK::TASK_LEAVE_ANY_VEHICLE", "h,i32,i32->", s.driver, 0, 0)
	status_text("They're getting out.")
	log("ordered out of the car")
end

local function handle(e: { event: string, p: any })
	local p = e.p
	local event = e.event
	if event == "police.duty" then
		local now = type(p) == "table" and p.on == true
		kit.duty(now)
		patrol.duty(now)
		if now ~= on_duty then
			on_duty = now
			siren_was = false
			if not now and stop ~= nil then
				-- police_duty has let a stopped driver go by now (tasks cleared):
				-- whoever is still seated drives on.
				drive_on(stop :: Stop)
				end_stop("off duty")
			end
		end
		return
	end
	if event == "afk.pullover" then
		local me = player_ped()
		if on_duty and stop == nil and me ~= nil then
			local car, driver = passing_car(me)
			if car ~= nil and driver ~= nil then
				begin(car, driver, "AFK test", p)
			else
				log("AFK: no passing car with a driver within reach")
			end
		end
		return
	end
	local s = stop
	if s == nil or type(p) ~= "table" or type(p.person) ~= "string" or from_hex(p.person) ~= s.driver then
		return
	end
	if event == "police.traffic_pick" then
		if p.button == "licence" then
			licence(s)
		elseif p.button == "plate" then
			plate(s)
		elseif p.button == "out" then
			order_out(s)
		end
	elseif event == "police.let_go" or event == "police.released" then
		drive_on(s)
		end_stop("let go")
	elseif event == "police.arrested" then
		end_stop("arrested")
	end
end

for _, event in { "police.duty", "police.let_go", "police.released", "police.arrested", "police.traffic_pick", "afk.pullover" } do
	vise.events.on(event, function(p: any)
		table.insert(pending, { event = event, p = p })
	end)
end
vise.events.on("police.id", function(p: any)
	if type(p) == "table" and type(p.text) == "string" then
		id_answer = { text = p.text, name = if type(p.name) == "string" then p.name else nil }
	end
end)

if not vise.native.available() then
	log("natives are not available, the mod does nothing")
	return
end

local first = true
vise.on_tick(function()
	while true do
		if first then
			first = false
			vise.events.emit("police.ask_stopped", {}) -- police_duty answers with police.duty
			log("loaded")
		end
		while #pending > 0 do
			handle(table.remove(pending, 1))
		end
		hud.notice_tick(POLL_MS)
		kit.poll()
		patrol.poll()
		local me = if on_duty then player_ped() else nil
		if me ~= nil then
			kit.tick(me)
			patrol.tick(me)
			local s = stop
			if s ~= nil then
				watch(me, s)
			end
			local ok_car, car = call("PED::GET_VEHICLE_PED_IS_USING", "h,b->h", me, false)
			if ok_car and vise.native.handle_valid(car) and is_police_car(car) then
				local ok_s, siren = call("VEHICLE::IS_VEHICLE_SIREN_ON", "h->b", car)
				local on = ok_s and siren == true
				if on and not siren_was and stop == nil then
					local target, driver = car_ahead(me, car)
					if target ~= nil and driver ~= nil then
						begin(target, driver, "lights on")
					else
						status_text("No car ahead to stop.")
						log("lights on: no car ahead")
					end
				end
				siren_was = on
			else
				siren_was = false
			end
		end
		vise.wait(POLL_MS)
	end
end)
end

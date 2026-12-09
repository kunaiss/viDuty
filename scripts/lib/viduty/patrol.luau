-- viDuty: the duty kit (feature 6), part 2: a patrol car. police_traffic calls
-- duty(on) on every duty answer (once at load too), poll() every poll and
-- tick(me) on duty. Emits police.patrol_car {car (hex handle), road} when
-- the car is there.
--
-- Once a shift, when you go on duty on foot, a police car is put on the
-- nearest road (PATH::GET_CLOSEST_VEHICLE_NODE_WITH_HEADING, facing the road's
-- way; 8 m along it when you stand on it), or a few metres to your right,
-- facing your way, when no road is within ROAD_M. It comes through
-- VISE::_CREATE_VEHICLE (letilav0/VISE#88): the model is streamed in first
-- (STREAMING::REQUEST_MODEL, then HAS_MODEL_LOADED), the game's create queue
-- takes the request, and the car appears a few ticks later. It is found by its
-- model near the spot, among the cars that weren't there before, and given the
-- police look: the model alone is a plain civilian sedan (seen live
-- 2026-12-09), the police one is its preset PRESET. Without that native there
-- is no car; a probe (model 0, refused before anything happens) finds out
-- before the road lookup, which writes a position through a buf argument and so
-- needs a VISE that passes buf 16-byte aligned (letilav0/VISE#86).
-- Going on duty in a vehicle, or a reload while on duty, gives no car.
-- The car belongs to no script: the game clears it away like any parked car
-- once you're far from it.
-- Natives: the streaming three are traced clean (2026-12-09-duty-kit-re.md
-- section 4.3); the road node, preset, key (owned by the player, hotwiring,
-- needs keys) and engine-on natives traced clean 2026-12-09 (no script-thread
-- lookups);
-- the rest are used live elsewhere in viDuty.

local Patrol = {}

type Call = (name: string, sig: string, ...any) -> (boolean, any, any, any)
export type Ctx = { call: Call, log: (string) -> (), status: (string) -> (), vise: any }

local CREATE = "VISE::_CREATE_VEHICLE"
local MODEL = "0xBF0A70C52349C98F" -- vise-validate: model-hash (stanierg2: a police cruiser model, census 2026-12-09)
-- A stanierg2 police preset: the game's preset catalog lists 22 for this model
-- (entry +0x28 = the model hash); with 4 of them on, the game's law check says
-- yes (tools\preset_probe.luau, 2026-12-09): 2CA274DE 7F8AE636 8BDE041C D75192A7.
local PRESET = 0x2CA274DE
local NODE = "PATH::GET_CLOSEST_VEHICLE_NODE_WITH_HEADING"
local ANY_ROAD = 1 -- node type
local LOOK_M = 6.0 -- the road is looked for from this far ahead of you
local ROAD_M = 40.0 -- a road further away than this: parked beside you instead
local CLEAR_M, ALONG_M = 5.0, 8.0 -- a road node this close to you: the car goes this far along the road
local SIDE_M, AHEAD_M = 4.0, 2.0 -- no road: the car goes to your right, a little ahead
local FIND_M = 12.0 -- the new car is looked for this close to the spot
local LOAD_POLLS = 20 -- polls (10 s) for the model to stream in and the queue to take it
local FIND_POLLS = 20 -- polls (10 s) for the car to appear
local VEHICLES = 2 -- _GET_ENTITIES_NEAR_POINT type

type Order = {
	phase: string, -- "load", then "find"
	polls: number,
	x: number,
	y: number,
	z: number,
	heading: number, -- radians
	px: number, -- where you were
	py: number,
	lx: number, -- where the road is looked for from
	ly: number,
	lz: number,
	probed: boolean, -- the create native is there and the spot is settled
	road: boolean,
	before: { [string]: boolean }, -- cars of the model near the spot before the request
}

function Patrol.new(ctx: Ctx)
	local call, log, status, vise = ctx.call, ctx.log, ctx.status, ctx.vise
	local on: boolean? = nil -- the duty state last told
	local given = false -- this shift's car is done with (there, or given up)
	local no_native = false -- this VISE can't create vehicles
	local order: Order? = nil
	local p = {}

	local function position(entity: string): (number?, number?, number?)
		local ok, x, y, z = call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", entity, true)
		if ok then
			return x, y, z
		end
		return nil, nil, nil
	end

	-- The cars of MODEL within FIND_M of a point (the game's list in an
	-- itemset, made and destroyed within this call), as a set of handles.
	local function cars_near(x: number, y: number, z: number): { [string]: boolean }
		local cars: { [string]: boolean } = {}
		local ok_set, set = call("ITEMSETS::CREATE_ITEMSET", "b->i32", true)
		if not ok_set then
			return cars
		end
		if call("ENTITY::_GET_ENTITIES_NEAR_POINT", "v3,f32,i32,i32->i32", x, y, z, FIND_M, set, VEHICLES) then
			local ok_n, n = call("ITEMSETS::GET_ITEMSET_SIZE", "i32->i32", set)
			for i = 0, (if ok_n then n else 0) - 1 do
				local ok_item, item = call("ITEMSETS::GET_INDEXED_ITEM_IN_ITEMSET", "i32,i32->i32", i, set)
				if ok_item then
					local ok_v, v = call("MISC::_GET_VEHICLE_FROM_INDEXED_ITEM", "i32->h", item)
					if ok_v and vise.native.handle_valid(v) then
						local ok_m, model = call("ENTITY::GET_ENTITY_MODEL", "h->u64", v)
						if ok_m and model == MODEL then
							cars[v] = true
						end
					end
				end
			end
		end
		call("ITEMSETS::DESTROY_ITEMSET", "i32->", set)
		return cars
	end

	-- Ends this shift's order; logs why when it gave up.
	local function finish(why: string?)
		if order ~= nil then
			call("STREAMING::SET_MODEL_AS_NO_LONGER_NEEDED", "u64->", MODEL)
		end
		order = nil
		given = true
		if why ~= nil then
			log("patrol car: none, " .. why)
		end
	end

	local function start(me: string)
		local ok_in, inside = call("PED::IS_PED_IN_ANY_VEHICLE", "h,b,b,b->b", me, true, false, false)
		if not ok_in then
			return
		end
		if inside == true then
			finish("you went on duty in a vehicle")
			return
		end
		local x, y, z = position(me)
		local ok_f, fx, fy = call("ENTITY::GET_ENTITY_FORWARD_VECTOR", "h->v3", me)
		if x == nil or y == nil or z == nil or not ok_f or type(fx) ~= "number" or type(fy) ~= "number" then
			return
		end
		-- Facing (fx, fy); your right is (fy, -fx). Heading 0 faces +y, and
		-- the forward vector is (-sin h, cos h).
		order = {
			phase = "load",
			polls = 0,
			x = x + fy * SIDE_M + fx * AHEAD_M,
			y = y - fx * SIDE_M + fy * AHEAD_M,
			z = z + 0.5,
			heading = math.atan2(-fx, fy),
			px = x,
			py = y,
			lx = x + fx * LOOK_M,
			ly = y + fy * LOOK_M,
			lz = z,
			probed = false,
			road = false,
			before = {},
		}
		call("STREAMING::REQUEST_MODEL", "u64->", MODEL)
		log(string.format("patrol car: asked for one at %.1f, %.1f, %.1f", x, y, z))
	end

	-- Whether this VISE has the create native. Model 0 is refused before anything
	-- happens (an error from the native); a VISE without it can't resolve the name.
	local function create_present(): boolean
		local ok, err = pcall(vise.native.call, CREATE, "u64,v3,f32->i32", "0x0000000000000000", 0, 0, 0, 0)
		return ok or string.find(tostring(err), "resolve", 1, true) == nil
	end

	local function finite(v: number): boolean
		return v == v and math.abs(v) < 1e6
	end

	-- Moves the spot onto the nearest road, if there's one within ROAD_M.
	local function road(o: Order)
		local pos, dir = buffer.create(16), buffer.create(4)
		local ok, found = call(NODE, "v3,buf,buf,u32->b", o.lx, o.ly, o.lz, pos, dir, ANY_ROAD)
		local why = "the road search failed" -- (call() has logged why)
		if ok and found == true then
			local nx, ny, nz = buffer.readf32(pos, 0), buffer.readf32(pos, 4), buffer.readf32(pos, 8)
			local h = buffer.readf32(dir, 0)
			local d = math.sqrt((nx - o.px) ^ 2 + (ny - o.py) ^ 2)
			if not (finite(nx) and finite(ny) and finite(nz) and finite(h)) then
				why = "the road search gave no usable spot"
			elseif d > ROAD_M then
				why = string.format("the nearest road is %.1f m away", d)
			else
				if d < CLEAR_M then
					nx, ny = nx - math.sin(h) * ALONG_M, ny + math.cos(h) * ALONG_M
					log(string.format("patrol car: on the road you're on, %.0f m along it (heading %.2f)", ALONG_M, h))
				else
					log(string.format("patrol car: on a road %.1f m away (heading %.2f)", d, h))
				end
				o.x, o.y, o.z, o.heading, o.road = nx, ny, nz + 0.5, h, true
				return
			end
		elseif ok then
			why = "the game found no road"
		end
		log("patrol car: " .. why .. ", parked beside you")
	end

	local function load_tick(o: Order)
		local ok_l, loaded = call("STREAMING::HAS_MODEL_LOADED", "u64->b", MODEL)
		if not ok_l or loaded ~= true then
			if o.polls >= LOAD_POLLS then
				finish("the model did not load in time")
			end
			return
		end
		if not o.probed then
			o.probed = true
			if not create_present() then
				no_native = true
				finish("this VISE has no " .. CREATE)
				return
			end
			road(o)
		end
		o.before = cars_near(o.x, o.y, o.z)
		local ok, r = call(CREATE, "u64,v3,f32->i32", MODEL, o.x, o.y, o.z, o.heading)
		if not ok then
			no_native = true
			finish("this VISE has no " .. CREATE)
		elseif r == 1 then
			log(string.format("patrol car: the game took the request after %d poll(s)", o.polls))
			o.phase, o.polls = "find", 0
		elseif r == 0 then
			if o.polls >= LOAD_POLLS then
				finish("the game's create queue stayed busy")
			end
		else
			finish(string.format("the game refused the request (%s)", tostring(r)))
		end
	end

	local function find_tick(o: Order)
		for car in cars_near(o.x, o.y, o.z) do
			if not o.before[car] then
				local cx, cy, cz = position(car)
				local d = if cx ~= nil and cy ~= nil and cz ~= nil
					then math.sqrt((cx - o.x) ^ 2 + (cy - o.y) ^ 2 + (cz - o.z) ^ 2)
					else -1
				call("VEHICLE::_APPLY_VEHICLE_PRESET_BY_HASH", "h,u32->", car, PRESET)
				-- Yours, with the keys: no hotwiring when you get in.
				call("VEHICLE::SET_VEHICLE_HAS_BEEN_OWNED_BY_PLAYER", "h,b->", car, true)
				call("VEHICLE::SET_VEHICLE_NEEDS_TO_BE_HOTWIRED", "h,b->", car, false)
				call("VEHICLE::_SET_VEHICLE_NEEDS_KEYS", "h,b->", car, false)
				-- Those three alone still left hotwiring (live 2026-12-09): the
				-- engine is left running, so there's nothing to hotwire.
				call("VEHICLE::SET_VEHICLE_ENGINE_ON", "h,b,b,b->", car, true, true, false)
				local _, running = call("VEHICLE::GET_IS_VEHICLE_ENGINE_RUNNING", "h->b", car)
				log("patrol car: yours, engine running " .. tostring(running))
				local _, law = call("VEHICLE::_IS_LAW_ENFORCEMENT_VEHICLE", "h->b", car)
				local _, class = call("VEHICLE::GET_VEHICLE_CLASS", "h->i32", car)
				log(string.format(
					"patrol car: there after %d poll(s), %.1f m from the spot, law enforcement %s, class %s",
					o.polls, d, tostring(law), tostring(class)
				))
				status(if o.road then "Your patrol car is parked on the road nearby." else "Your patrol car is parked beside you.")
				local hex = string.gsub(car, ".", function(c: string): string
					return string.format("%02x", string.byte(c))
				end)
				vise.events.emit("police.patrol_car", { car = hex, road = o.road })
				finish(nil)
				return
			end
		end
		if o.polls >= FIND_POLLS then
			finish("the car did not appear near the spot")
		end
	end

	function p.duty(now: boolean)
		if now == on then
			return
		end
		local was = on
		on = now
		if not now then
			if order ~= nil then
				finish("you went off duty first")
			end
		else
			-- A reload while on duty is not a new shift.
			given = was == nil
		end
	end

	-- Every poll: moves an order on.
	function p.poll()
		local o = order
		if o == nil then
			return
		end
		o.polls += 1
		if o.phase == "load" then
			load_tick(o)
		else
			find_tick(o)
		end
	end

	function p.tick(me: string)
		if on and not given and not no_native and order == nil then
			start(me)
		end
	end

	return p
end

return Patrol

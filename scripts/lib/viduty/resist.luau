-- viDuty: people who don't stop when ordered (feature 3). police_duty asks
-- on_order before it stops someone, and calls tick twice a second on duty.
-- Design: docs\superpowers\specs\2026-12-09-resisting-suspects-design.md.
-- Natives traced 2026-12-09 (docs\superpowers\specs\2026-12-09-suspects-re.md);
-- task natives are given once per change, never every tick (task-pool int3).
-- Never GIVE_LOADOUT_TO_PED or _GIVE_WEAPON_TO_PED_WITH_OPTIONS: both look up
-- the current script thread.
-- Arming (RE section 15): someone who carries a weapon draws it; the weapon
-- set is only given to someone with an inventory (the game skips a give to
-- anyone without one, which is why both sets gave street people nothing).

local Resist = {}

type Call = (name: string, sig: string, ...any) -> (boolean, any)

local CATCH_M = 8.0 -- Order on a runner this close: they get on the ground
local ESCAPE_M = 150.0 -- a runner this far away got away
local GIVE_UP_HEALTH = 0.6 -- a fighter this hurt gives up on their own
local HURT_HEALTH = 0.9 -- a fighter this hurt gives up when ordered
local LINE_EVERY = 4 -- the chase line, every this many ticks (2 s)
local ARM_READS = 4 -- a weapon set can take a moment: read for this many ticks (2 s)
local NO_INVENTORY = 0xFFFFFFFF -- _INVENTORY_GET_INVENTORY_ID_FROM_PED: none
local COMBAT_TRIES = 2 -- a fight that stops while you're close starts again this often
local FLEE_TASK, COMBAT_TASK = 55, 21 -- GET_SCRIPT_TASK_STATUS ids
local TASK_FINISHED = 8
-- The surrender reactions of _TASK_INTIMIDATED_2 (live: 5 and 7 get down on
-- the ground); police_duty uses them for "ground".
Resist.GROUND_TYPES = { 5, 7 }
-- Weapons: collections with the "LoadOut" reason; the item they give is read
-- back and logged, as their contents aren't proven.
local KNIFE_SET, GUN_SET, LOADOUT = 0x9D5558E1, 0xADBC0C67, 0x066532DD
local UNARMED = 0x5595784F
-- Combat attributes (Combat::Attribute order, RE section 7). Live 2026-12-09:
-- with only AlwaysFight an unarmed person ran from you (you carry a gun).
local FIGHT_ATTRIBUTES = {
	7, -- AlwaysFight
	17, -- CanChaseTargetOnFoot
	23, -- CanFightArmedPedsWhenNotArmed
	85, -- PreferMelee (an armed one still uses their weapon)
	141, -- DisableFleeFromMeleeArmedTargetIfNotMeleeArmed
}
local ALWAYS_FLEE = 8
local NEVER_FLEE = 2 -- SET_PED_FLEE_ATTRIBUTES mask: BF_NeverFlee
local ITEMS: { [number]: string } = { [0x6B992EEE] = "a hunting knife", [0x5875B5DC] = "a pistol" }

-- Chances per person, rolled once, the first time they're ordered.
local ODDS = {
	hiding = { flee = 0.25, fight = 0.10, armed = 0.05 },
	plain = { flee = 0.06, fight = 0.03, armed = 0.0 },
}
local DISTURBANCE_FIGHT = 0.20

export type Ctx = {
	call: Call,
	log: (string) -> (),
	status: (string) -> (),
	position: (string) -> (number?, number?, number?),
	people: any,
	vise: any,
	odds: number,
}

type Active = { how: string, ticks: number, tries: number, item: number?, arming: number, set: string? }

function Resist.new(ctx: Ctx)
	local call, log, status, people, vise = ctx.call, ctx.log, ctx.status, ctx.people, ctx.vise
	local decided: { [string]: string } = {} -- comply / flee / fight / armed
	local active: { [string]: Active } = {}
	local profiles: { [string]: { warrant: string?, kind: string? } } = {}
	local forced: string? = nil -- afk.resist: the next order's outcome (test runs)
	local forced_set: string? = nil -- and "knife" or "gun" for an armed one

	local function from_hex(s: string): string
		return (string.gsub(s, "%x%x", function(h)
			return string.char(tonumber(h, 16) :: number)
		end))
	end
	local function to_hex(s: string): string
		return (string.gsub(s, ".", function(c)
			return string.format("%02x", string.byte(c))
		end))
	end
	vise.events.on("police.profile", function(p: any)
		if type(p) == "table" and type(p.person) == "string" then
			profiles[from_hex(p.person)] = { warrant = p.warrant, kind = p.kind }
		end
	end)
	vise.events.on("afk.resist", function(p: any)
		local known = { comply = true, flee = true, fight = true, armed = true }
		if type(p) == "table" and type(p.how) == "string" and known[p.how] then
			forced = p.how
			forced_set = if type(p.set) == "string" then p.set else nil
		end
	end)

	local function distance(ped: string, person: string): number?
		local ax, ay, az = ctx.position(ped)
		local bx, by, bz = ctx.position(person)
		if ax == nil or ay == nil or az == nil or bx == nil or by == nil or bz == nil then
			return nil
		end
		return math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2 + (az - bz) ^ 2)
	end

	local function health(person: string): number
		local ok_h, h = call("ENTITY::GET_ENTITY_HEALTH", "h->i32", person)
		local ok_m, m = call("PED::GET_PED_MAX_HEALTH", "h->i32", person)
		if not ok_h or not ok_m or type(h) ~= "number" or type(m) ~= "number" or m <= 0 then
			return 1.0
		end
		return h / m
	end

	local function decide(person: string): string
		local f = forced
		if f ~= nil then
			forced = nil
			return f
		end
		if ctx.odds <= 0 then
			return "comply"
		end
		local p = profiles[person]
		local charges = people.charges(person)
		local hiding = p ~= nil or charges ~= ""
		local wanted = (p ~= nil and p.warrant ~= nil) or string.find(charges, "warrant for", 1, true) ~= nil
		local o = if hiding then ODDS.hiding else ODDS.plain
		local armed = (if wanted then o.armed else 0) * ctx.odds
		local fight = (if p ~= nil and p.kind == "disturbance" then DISTURBANCE_FIGHT else o.fight) * ctx.odds
		local flee = o.flee * ctx.odds
		local roll = math.random()
		if roll < armed then
			return "armed"
		elseif roll < armed + fight then
			return "fight"
		elseif roll < armed + fight + flee then
			return "flee"
		end
		return "comply"
	end

	local function fight_attributes(person: string, on: boolean)
		call("PED::SET_PED_COMBAT_ATTRIBUTES", "h,i32,b->", person, ALWAYS_FLEE, false)
		for _, attribute in FIGHT_ATTRIBUTES do
			call("PED::SET_PED_COMBAT_ATTRIBUTES", "h,i32,b->", person, attribute, on)
		end
		call("PED::SET_PED_FLEE_ATTRIBUTES", "h,i32,b->", person, NEVER_FLEE, on)
	end

	local function fight(ped: string, person: string)
		call("PED::SET_BLOCKING_OF_NON_TEMPORARY_EVENTS", "h,b->", person, false)
		fight_attributes(person, true)
		call("TASK::TASK_COMBAT_PED", "h,h,u32,i32,i32,i32->", person, ped, 0, 0, 0, 0)
	end

	-- The weapon a set gave, drawn; nil while there's none yet.
	local function draw(person: string, a: Active): number?
		local ok, item = call("WEAPON::GET_BEST_PED_WEAPON", "h,b,b->u32", person, false, false)
		if not ok or type(item) ~= "number" or item == 0 or item == UNARMED then
			return nil
		end
		call("WEAPON::SET_CURRENT_PED_WEAPON", "h,u32,b,i32,b,b,i32->", person, item, true, 0, false, false, 4)
		local _, held = call("WEAPON::GET_SELECTED_PED_WEAPON", "h->u32", person)
		log(string.format("armed (%s set, read %d): item 0x%08X (%s), holding 0x%08X", a.set or "?", ARM_READS - a.arming + 1,
			item, ITEMS[item] or "unknown", tonumber(held) or 0))
		a.item = item
		a.arming = 0
		local what = ITEMS[item] or "a weapon"
		people.add_charge(person, "assault with a deadly weapon")
		people.set_find(person, what, "assault with a deadly weapon")
		status("They pulled " .. what .. "!")
		return item
	end

	local function inventory(person: string): number?
		local ok, id = call("INVENTORY::_INVENTORY_GET_INVENTORY_ID_FROM_PED", "h->u32", person)
		return if ok and type(id) == "number" then id else nil
	end

	local function arm(person: string, a: Active)
		-- What they carry already.
		a.set = "own"
		a.arming = ARM_READS
		if draw(person, a) ~= nil then
			forced_set = nil
			return
		end
		local inv = inventory(person)
		if inv == nil or inv == NO_INVENTORY then
			a.arming = 0
			forced_set = nil
			log(string.format("armed: nothing to draw and no inventory (%s); a fist fight",
				if inv == nil then "no read" else "none"))
			return
		end
		local set = if forced_set == "gun" then GUN_SET elseif forced_set == "knife" then KNIFE_SET
			elseif math.random(3) == 1 then GUN_SET else KNIFE_SET
		forced_set = nil
		a.set = if set == GUN_SET then "gun" else "knife"
		a.arming = ARM_READS
		call("WEAPON::_GIVE_WEAPON_COLLECTION_TO_PED", "h,u32,u32->", person, set, LOADOUT)
		if draw(person, a) == nil then
			a.arming -= 1
		end
	end

	local function start(ped: string, person: string, how: string)
		local a: Active = { how = how, ticks = 0, tries = 0, arming = 0 }
		active[person] = a
		if how == "flee" then
			call("PED::SET_BLOCKING_OF_NON_TEMPORARY_EVENTS", "h,b->", person, false)
			call("TASK::TASK_FLEE_PED", "h,h,i32,u64->", person, ped, 0, 0)
			people.add_charge(person, "resisting arrest")
			status("They ran. Chase them, and press Order when you're close.")
		else
			-- An armed one fights; the weapon comes with the set (now or in
			-- the next ticks), else it stays a fist fight.
			a.how = "fight"
			fight(ped, person)
			if how == "armed" then
				arm(person, a)
			end
			if a.item == nil then
				people.add_charge(person, "assaulting an officer")
				status("They're fighting back. Subdue them, then order them down.")
			end
		end
		log(string.format("ordered person resisted: %s", how))
		vise.events.emit("police.resist", { person = to_hex(person), how = how })
	end

	-- Off the list: they gave up (ground), got away or are gone.
	local function finish(person: string, how: string)
		local a = active[person]
		active[person] = nil
		decided[person] = "comply"
		if how == "ground" and a ~= nil and a.item ~= nil then
			call("WEAPON::SET_CURRENT_PED_WEAPON", "h,u32,b,i32,b,b,i32->", person, UNARMED, true, 0, false, false, 4)
		end
		if a ~= nil and a.how ~= "flee" and how ~= "gone" then
			fight_attributes(person, false)
		end
	end

	local r = {}

	-- Before police_duty stops someone: "comply" (stop them as usual), "ground"
	-- (stop them with a surrender reaction) or "resisting" (leave them be).
	function r.on_order(ped: string, person: string): string
		local a = active[person]
		if a ~= nil then
			local d = distance(ped, person) or math.huge
			if a.how == "flee" then
				if d <= CATCH_M then
					finish(person, "ground")
					status("Get on the ground!")
					log(string.format("caught the runner at %.1f m: on the ground", d))
					return "ground"
				end
				status(string.format("Too far to stop them: %d m. Get closer.", math.floor(d)))
				return "resisting"
			end
			local h = health(person)
			if h < HURT_HEALTH then
				finish(person, "ground")
				status("Get on the ground!")
				log(string.format("the fighter gave up when ordered (health %d%%)", math.floor(h * 100)))
				return "ground"
			end
			status("They're still fighting. Subdue them first.")
			return "resisting"
		end
		local how = decided[person]
		if how == nil then
			how = decide(person)
			decided[person] = how
			-- How many street people carry something, and have an inventory at
			-- all (one line per person, the first time they're ordered).
			local inv = inventory(person)
			local _, best = call("WEAPON::GET_BEST_PED_WEAPON", "h,b,b->u32", person, false, false)
			log(string.format("weapon check: inventory %s, best weapon 0x%08X; %s",
				if inv == nil then "?" elseif inv == NO_INVENTORY then "none" else string.format("0x%08X", inv),
				tonumber(best) or 0, how))
		end
		if how == "comply" then
			return "comply"
		end
		start(ped, person, how)
		return "resisting"
	end

	-- Twice a second on duty. Returns the people who gave up on their own:
	-- police_duty stops them with a surrender reaction.
	function r.tick(ped: string): { string }
		local gave_up: { string } = {}
		for person, a in active do
			a.ticks += 1
			if not vise.native.handle_valid(person) then
				finish(person, "gone")
				log("a resisting person is gone")
				vise.events.emit("police.escaped", { person = to_hex(person) })
				continue
			end
			local ok_dead, dead = call("ENTITY::IS_ENTITY_DEAD", "h->b", person)
			if ok_dead and dead == true then
				finish(person, "dead")
				log("a resisting person died")
				continue
			end
			local d = distance(ped, person)
			if d ~= nil and d > ESCAPE_M then
				finish(person, "escaped")
				status("They got away.")
				log(string.format("the %s got away (%d m)", if a.how == "flee" then "runner" else "fighter", math.floor(d)))
				vise.events.emit("police.escaped", { person = to_hex(person) })
				continue
			end
			if a.how == "flee" then
				if d ~= nil and a.ticks % LINE_EVERY == 0 then
					status(string.format("Chase: %d m. Press Order when you're close.", math.floor(d)))
				end
				continue
			end
			if a.arming > 0 and draw(person, a) == nil then
				a.arming -= 1
				if a.arming == 0 then
					log(string.format("armed: the %s set gave nothing usable; a fist fight", a.set or "?"))
				end
			end
			local h = health(person)
			if h < GIVE_UP_HEALTH then
				finish(person, "ground")
				status("They gave up. Get on the ground!")
				log(string.format("the fighter gave up (health %d%%)", math.floor(h * 100)))
				table.insert(gave_up, person)
				continue
			end
			local ok_s, s = call("TASK::GET_SCRIPT_TASK_STATUS", "h,i32,b->i32", person, COMBAT_TASK, false)
			if a.ticks % 20 == 0 then -- every 10 s: is it a real fight? (live checks)
				log(string.format("fighting: %s m away, health %d%%, combat task status %s", if d ~= nil then string.format("%.1f", d) else "?", math.floor(h * 100), tostring(s)))
			end
			if ok_s and s == TASK_FINISHED and a.tries < COMBAT_TRIES and d ~= nil and d < 30 then
				a.tries += 1
				fight(ped, person)
				log(string.format("the fight stopped; started it again (%d of %d)", a.tries, COMBAT_TRIES))
			end
		end
		return gave_up
	end

	-- Whether someone is running or fighting right now.
	function r.active(person: string): boolean
		return active[person] ~= nil
	end

	-- Off duty: chases and fights end; they're left to wander off.
	function r.clear()
		local n = 0
		for person, a in active do
			if vise.native.handle_valid(person) then
				if a.how ~= "flee" then
					fight_attributes(person, false)
				end
				call("TASK::CLEAR_PED_TASKS", "h,b->", person, false)
				call("TASK::TASK_WANDER_STANDARD", "h,f32,i32->", person, 10.0, 0)
			end
			n += 1
		end
		table.clear(active)
		if n > 0 then
			log(string.format("off duty: %d chase(s) or fight(s) ended", n))
		end
	end

	-- For the fake tests and the flee task check.
	r.FLEE_TASK = FLEE_TASK
	return r
end

return Resist

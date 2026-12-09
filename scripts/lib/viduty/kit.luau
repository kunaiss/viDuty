-- viDuty: the duty kit (feature 6), part 1: the uniform. police_traffic calls
-- duty(on) on every duty answer (once at load too), poll() every poll and
-- tick(me) twice a second on duty. Emits police.uniform {on} when the uniform
-- goes on or comes off.
--
-- On duty, the clothes of the nearest police officer of your sex (within
-- LOOK_M) are copied into an outfit collection, and your ped is dressed in it;
-- the clothes you had on are copied into a second collection first, and off
-- duty your ped is dressed in that one again. A copy of the uniform also goes
-- into your character's spare stored outfit SPARE, so a later shift with no
-- officer near puts it on from there.
--
-- Dressing a ped from a collection: VISE::_LOAD_OUTFIT_COLLECTION (letilav0/VISE#73)
-- loads its look, MISC::_GET_APPEARANCE_OF_OUTFIT_COLLECTION gives the request
-- (12 bytes, carried as "h"), MISC::_HAS_OUTFIT_REQUEST_LOADED says when it
-- has streamed in, INVENTORY::_APPLY_INVENTORY_ITEM_TO_PED puts it on. Without
-- that native there is no uniform (the census still runs).
-- Switching the character's outfit slots (_SET_ACTIVE_PERSCHAR_OUTFIT_HASH)
-- changes no clothes (3 tries live, 2026-12-09); an older viDuty did that, and
-- unswitch() puts such a switch back.
-- Design: docs\superpowers\specs\2026-12-09-duty-kit-design.md. Natives traced
-- in 2026-12-09-duty-kit-re.md section 2 (clean). Never
-- _SET_HANDLE_OF_PERSCHAR_OUTFIT: it crashed the game on the active outfit.

local Kit = {}

type Call = (name: string, sig: string, ...any) -> (boolean, any, any, any)
export type Ctx = { call: Call, log: (string) -> (), status: (string) -> (), vise: any, uniform: boolean? }

local LOADER = "VISE::_LOAD_OUTFIT_COLLECTION"
local SPARE = 0xEBB951C3 -- the stored outfit game scripts fill with "the clothes you had on"
-- Storage note: the spare holds a uniform for this character. Spares noted
-- under the old key "kit_ready" (before 2026-12-09 11:30) hold a full copy,
-- the officer's head too, and are never used.
local SPARE_KEY = "kit_spare"
-- The outfit a story character normally wears: what an old slot switch goes
-- back to when nothing recorded the outfit before it.
local USUAL = 0x9D26590D
local NO_OUTFIT = 0xFFFF -- _GET_HANDLE_OF_PERSCHAR_OUTFIT: none
local LOOK_M = 150.0 -- an officer this close lends their uniform (in a car too)
local LOOK_EVERY = 4 -- polls (2 s) between looks
local PEOPLE, VEHICLES = 1, 2 -- _GET_ENTITIES_NEAR_POINT types
local LOAD_POLLS = 20 -- polls (10 s) an outfit may take to load
local EMPTY_LO = string.rep("\0", 8) -- the game's default (empty) appearance starts with 8 zero bytes

type Dressing = { coll: number, req: string?, polls: number, what: string, ours: boolean, on: boolean, stored: boolean }

function Kit.new(ctx: Ctx)
	local call, log, status, vise = ctx.call, ctx.log, ctx.status, ctx.vise
	local uniform = ctx.uniform ~= false -- false: the census only
	local storage = vise.storage
	local on: boolean? = nil -- the duty state last told
	local dressed = false
	local gave_up = false -- nothing more to try this shift
	local no_loader = false -- this VISE can't load outfits
	local told_wait = false
	local polls = 0
	local seen: { [string]: boolean } = {} -- models already in the census log
	local own: number? = nil -- collection with the clothes you had on before the uniform
	local dressing: Dressing? = nil
	local k = {}

	local function position(entity: string): (number?, number?, number?)
		local ok, x, y, z = call("ENTITY::GET_ENTITY_COORDS", "h,b->v3", entity, true)
		if ok then
			return x, y, z
		end
		return nil, nil, nil
	end

	-- The entities of one type within r of a point (the game's list in an
	-- itemset, made and destroyed within this call).
	local function near(x: number, y: number, z: number, r: number, kind: number): { string }
		local list: { string } = {}
		local ok_set, set = call("ITEMSETS::CREATE_ITEMSET", "b->i32", true)
		if not ok_set then
			return list
		end
		if call("ENTITY::_GET_ENTITIES_NEAR_POINT", "v3,f32,i32,i32->i32", x, y, z, r, set, kind) then
			local ok_n, n = call("ITEMSETS::GET_ITEMSET_SIZE", "i32->i32", set)
			local from = if kind == PEOPLE then "MISC::_GET_PED_FROM_INDEXED_ITEM" else "MISC::_GET_VEHICLE_FROM_INDEXED_ITEM"
			for i = 0, (if ok_n then n else 0) - 1 do
				local ok_item, item = call("ITEMSETS::GET_INDEXED_ITEM_IN_ITEMSET", "i32,i32->i32", i, set)
				if ok_item then
					local ok_e, e = call(from, "i32->h", item)
					if ok_e and vise.native.handle_valid(e) then
						table.insert(list, e)
					end
				end
			end
		end
		call("ITEMSETS::DESTROY_ITEMSET", "i32->", set)
		return list
	end

	local function census(what: string, entity: string, extra: string)
		local ok, model = call("ENTITY::GET_ENTITY_MODEL", "h->u64", entity)
		if ok and type(model) == "string" and not seen[what .. model] then
			seen[what .. model] = true
			log(string.format("police census: %s model %s%s", what, model, extra))
		end
	end

	-- Your character's record hash (Jason: 0x072B3FF4). The native takes the
	-- player's index (its first byte), which is 0 in story mode; PLAYER_ID
	-- returns an address, not the index (live 2026-12-09: the read was 0
	-- nearly every time with it).
	local function character(): number?
		local ok, char = call("PLAYER::_GET_PLAYER_CHARACTER_HASH", "i32->u32", 0)
		return if ok and type(char) == "number" and char ~= 0 then char else nil
	end

	-- The character's two outfit slots: active (false) and stored (true).
	local function slot(char: number, stored: boolean): number?
		local ok, hash = call("PERSCHAR::_GET_ACTIVE_PERSCHAR_OUTFIT_HASH", "u32,b->u32", char, stored)
		return if ok and type(hash) == "number" then hash else nil
	end

	local function outfit_handle(char: number, hash: number): number?
		local ok, handle = call("PERSCHAR::_GET_HANDLE_OF_PERSCHAR_OUTFIT", "u32,u32->i32", char, hash)
		return if ok and type(handle) == "number" and handle ~= NO_OUTFIT then handle else nil
	end

	-- An older viDuty switched the outfit slots to SPARE (it changed no
	-- clothes); put a switch it left back.
	local function unswitch()
		local worn, kept = storage.get("kit_worn"), storage.get("kit_stored")
		local char = character()
		if char ~= nil then
			if type(worn) ~= "number" and slot(char, false) == SPARE then
				worn, kept = USUAL, USUAL
			end
			if type(worn) == "number" then
				call("PERSCHAR::_SET_ACTIVE_PERSCHAR_OUTFIT_HASH", "u32,u32,b->", char,
					if type(kept) == "number" then kept else worn, true)
				call("PERSCHAR::_SET_ACTIVE_PERSCHAR_OUTFIT_HASH", "u32,u32,b->", char, worn, false)
				log(string.format("uniform: outfit slots switched back to 0x%08X", worn))
			end
		end
		storage.remove("kit_char")
		storage.remove("kit_worn")
		storage.remove("kit_stored")
	end

	local function hex8(s: string): string
		return (string.gsub(string.sub(s, 1, 8), ".", function(c)
			return string.format("%02x", string.byte(c))
		end))
	end

	-- The look request of a loaded outfit collection, or nil.
	local function appearance(coll: number): string?
		local ok_r, req = call("MISC::_GET_APPEARANCE_OF_OUTFIT_COLLECTION", "i32->h", coll)
		if not ok_r or type(req) ~= "string" or #req < 12 or string.sub(req, 1, 8) == EMPTY_LO then
			return nil
		end
		return req
	end

	local function release(coll: number)
		call("MISC::_RELEASE_OUTFIT_COLLECTION", "i32->", coll)
	end

	-- A new collection holding what a ped wears, or nil. `clothes_only`: without
	-- the ped's head and body (a full copy of an officer put his head on you,
	-- live 2026-12-09; _COPY_PED_BASE_OUTFIT_TO_COLLECTION traced clean).
	local function copy_of(ped: string, clothes_only: boolean?): number?
		local ok_c, coll = call("MISC::_REQUEST_OUTFIT_COLLECTION", "->i32")
		if not ok_c or type(coll) ~= "number" then
			return nil
		end
		local _, copied = call(if clothes_only then "MISC::_COPY_PED_BASE_OUTFIT_TO_COLLECTION" else "MISC::_COPY_PED_OUTFIT_TO_COLLECTION",
			"h,i32->b", ped, coll)
		if copied ~= true then
			release(coll)
			return nil
		end
		return coll
	end

	local function finish(d: Dressing)
		if d.ours then
			release(d.coll)
		end
		if dressing == d then
			dressing = nil
		end
	end

	-- Starts dressing your ped in a collection (`ours`: released after). False
	-- when the game won't load it, or this VISE can't. `stored`: applied in the
	-- game's stored-outfit mode, which changes only the clothes. The plain mode
	-- makes the collection your whole look: a clothes-only uniform left you
	-- without a body, and your saved outfit only swapped the pieces it holds,
	-- leaving the uniform's belt and radio on (live 2026-12-09; the apply
	-- native's notes: scripts pass true for a stored item). Your saved outfit
	-- falls back to the plain mode when the stored one is refused; a uniform
	-- doesn't (clothes alone would leave you without a body).
	local function dress(coll: number, what: string, ours: boolean, putting_on: boolean, stored: boolean?): boolean
		if dressing ~= nil then
			finish(dressing :: Dressing)
		end
		local ok, taken = call(LOADER, "i32->b", coll)
		if not ok then
			no_loader = true
		end
		if taken ~= true then
			log(string.format("dress (%s): collection %d not loaded (%s)", what, coll,
				if no_loader then "this VISE has no " .. LOADER else "the game refused it"))
			if ours then
				release(coll)
			end
			return false
		end
		dressing = { coll = coll, req = nil, polls = 0, what = what, ours = ours, on = putting_on, stored = stored == true }
		return true
	end

	local function dress_tick()
		local d = dressing
		if d == nil then
			return
		end
		d.polls += 1
		if d.req == nil then
			d.req = appearance(d.coll)
			if d.req == nil then
				if d.polls >= LOAD_POLLS then
					log(string.format("dress (%s): collection %d never gave a look to load", d.what, d.coll))
					finish(d)
				end
				return
			end
		end
		local _, loaded = call("MISC::_HAS_OUTFIT_REQUEST_LOADED", "h->b", d.req)
		local ok_me, me = call("PLAYER::PLAYER_PED_ID", "->h")
		if loaded == true and ok_me and vise.native.handle_valid(me) then
			local _, applied = call("INVENTORY::_APPLY_INVENTORY_ITEM_TO_PED", "h,h,b->b", me, d.req, d.stored)
			if d.stored and applied ~= true then
				if d.on then
					log(string.format("dress (%s): stored-outfit apply refused, so no uniform", d.what))
				else
					_, applied = call("INVENTORY::_APPLY_INVENTORY_ITEM_TO_PED", "h,h,b->b", me, d.req, false)
					log(string.format("dress (%s): stored-outfit apply refused, plain apply %s", d.what, tostring(applied)))
				end
			end
			log(string.format("dress (%s): request %s loaded after %d poll(s), applied %s%s", d.what,
				hex8(d.req :: string), d.polls, tostring(applied), if d.stored then " (stored outfit)" else ""))
			finish(d)
			if applied == true and d.on and on then
				status("Uniform on.")
				vise.events.emit("police.uniform", { on = true })
			end
		elseif d.polls >= LOAD_POLLS then
			log(string.format("dress (%s): never loaded", d.what))
			finish(d)
		end
	end

	-- Off duty: back into the clothes you had on.
	local function take_off(why: string)
		storage.remove("kit_on")
		dressed = false
		local back, what, ours = own, "own clothes", true
		own = nil
		if back == nil then
			-- The copy is gone (the script reloaded): your character's active
			-- outfit is what you wore before.
			local char = character()
			local active = if char ~= nil then slot(char, false) else nil
			back = if char ~= nil and active ~= nil then outfit_handle(char, active) else nil
			what, ours = "your outfit", false
		end
		log(string.format("uniform off (%s): back into %s", why, what))
		if back ~= nil then
			dress(back :: number, what, ours, false, not ours)
		end
		vise.events.emit("police.uniform", { on = false })
	end

	-- On duty: dress in `coll` (a new copy, or the stored SPARE outfit).
	local function put_on(me: string, coll: number, how: string, ours: boolean): boolean
		if own == nil then
			own = copy_of(me)
		end
		if own == nil then
			log("uniform: your clothes could not be copied, so no uniform")
			if ours then
				release(coll)
			end
			gave_up = true
			return false
		end
		if not dress(coll, "uniform, " .. how, ours, true, true) then
			release(own :: number)
			own = nil
			gave_up = true
			return false
		end
		dressed = true
		storage.set("kit_on", true)
		return true
	end

	-- The nearest officer of your sex within LOOK_M, and the census.
	local function officer(me: string, look_only: boolean?): (string?, number)
		local x, y, z = position(me)
		if x == nil or y == nil or z == nil then
			return nil, 0
		end
		local _, male = call("PED::IS_PED_MALE", "h->b", me)
		local best, best_d, officers = nil, math.huge, 0
		for _, person in near(x, y, z, LOOK_M, PEOPLE) do
			local _, cop = call("PED::_IS_PED_A_COP", "h->b", person)
			if person ~= me and cop == true then
				officers += 1
				local _, m = call("PED::IS_PED_MALE", "h->b", person)
				census("officer", person, if m == true then " (man)" elseif m == false then " (woman)" else "")
				local px, py, pz = position(person)
				if m == male and px ~= nil and py ~= nil and pz ~= nil then
					local d = math.sqrt((px - x) ^ 2 + (py - y) ^ 2 + (pz - z) ^ 2)
					if d < best_d then
						best, best_d = person, d
					end
				end
			end
		end
		for _, car in near(x, y, z, LOOK_M, VEHICLES) do
			local _, law = call("VEHICLE::_IS_LAW_ENFORCEMENT_VEHICLE", "h->b", car)
			if law == true then
				local _, class = call("VEHICLE::GET_VEHICLE_CLASS", "h->i32", car)
				census("car", car, string.format(" (class %s)", tostring(class)))
			end
		end
		if best == nil and not look_only and polls % 40 == 0 then
			log(string.format("uniform: no officer of your sex within %d m (%d officers)", LOOK_M, officers))
		end
		return best, best_d
	end

	local function try(me: string)
		local char = character()
		if char == nil then
			return
		end
		local cop, d = officer(me, not uniform)
		if not uniform then
			return
		end
		if cop ~= nil then
			local coll = copy_of(cop, true)
			if coll == nil then
				log("uniform: the officer's clothes could not be copied")
				return
			end
			-- The spare is written once: a second copy into it said no but left
			-- it half-written, and later shifts put on an invisible uniform
			-- (live 2026-12-09 09:55).
			local spare = "already kept"
			if storage.get(SPARE_KEY) ~= char and outfit_handle(char, SPARE) ~= nil then
				local _, done = call("MISC::_COPY_OUTFIT_COLLECTION_TO_PERSCHAR_OUTFIT", "u32,i32,u32->b", char, coll, SPARE)
				if done == true then
					storage.set(SPARE_KEY, char)
					spare = "kept"
				else
					spare = "the copy failed, so the spare outfit is not used"
				end
			end
			log(string.format("uniform: an officer %.0f m away, collection %d, for later shifts: %s", d, coll, spare))
			put_on(me, coll, "from an officer", true)
		elseif storage.get(SPARE_KEY) == char then
			local handle = outfit_handle(char, SPARE)
			if handle ~= nil then
				log(string.format("uniform: from your spare outfit (collection %d)", handle))
				put_on(me, handle, "from an earlier shift", false)
			end
		elseif not told_wait then
			told_wait = true
			status("Your uniform goes on when a police officer is near.")
		end
		if no_loader and not gave_up then
			gave_up = true
		end
	end

	function k.duty(now: boolean)
		if now == on then
			return
		end
		local was = on
		on = now
		polls = 0
		gave_up = false
		told_wait = false
		if was == nil then
			unswitch()
			storage.remove("kit_ready")
		end
		if not now and (dressed or storage.get("kit_on") ~= nil) then
			take_off(if was == nil then "loaded off duty" else "off duty")
		elseif now and was == nil and storage.get("kit_on") ~= nil then
			dressed = true -- still on from before a reload
		end
	end

	-- Every poll, on duty or off: finishes dressing your ped.
	function k.poll()
		dress_tick()
	end

	function k.tick(me: string)
		if not on or dressed or gave_up or no_loader then
			return
		end
		if polls % LOOK_EVERY == 0 then
			try(me)
		end
		polls += 1
	end

	function k.dressed(): boolean
		return dressed
	end

	return k
end

return Kit

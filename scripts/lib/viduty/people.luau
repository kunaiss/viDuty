-- viDuty: who a stopped person is (require("viduty/people"); People.new(call,
-- log)): sex, age group and affluence read from the game, and a made-up name,
-- date of birth, warrant check and frisk find picked once per person and kept.
local People = {}

local AGE_YEAR = 2026 -- dates of birth count ages back from this year
-- Who a person is, from the game: PED::IS_PED_MALE, and
-- PED::_DOES_VARIATION_FILTER_MATCH_PED "h,buf->b" with a filter that names one
-- thing at a time (read from the game's code 2026-12-08): +0x08 gender (-1 any),
-- +0x0C category 1-5 = the model's age group (child, young, adult, old,
-- ancient; the game's eAgeGroup), +0x10 index 0-4 = the person's affluence
-- (destitute, poor, average, rich, filthy rich; -1 any), +0x18..+0x30 tag
-- arrays (0 none). It only reads.
local AGE_GROUPS = { "child", "young", "adult", "old", "ancient" }
local AGE_RANGES = { { 13, 17 }, { 18, 29 }, { 30, 54 }, { 55, 74 }, { 75, 89 } }
local AGE_UNKNOWN = { 21, 60 }
local AFFLUENCE = { "destitute", "poor", "average", "rich", "filthy rich" }
-- Cash a frisk can find, by affluence (unknown: the middle row).
local CASH = { { 1, 15 }, { 5, 40 }, { 10, 120 }, { 60, 400 }, { 250, 1500 } }
-- First names by sex, then by generation: under 30, 30-54, 55 and over, so the
-- name fits the person's age.
local FIRST_NAMES = {
	male = {
		{ "Tyler", "Jayden", "Brandon", "Austin", "Kevin", "Malik", "Diego", "Ethan", "Jordan", "Cody", "Isaiah", "Mateo" },
		{ "Marcus", "Derek", "Carlos", "Jason", "Chris", "Anthony", "Luis", "Dwayne", "Brian", "Victor", "Eric", "Shawn" },
		{ "Harold", "Walter", "Raymond", "Earl", "Frank", "Gerald", "Roberto", "Leon", "Douglas", "Curtis", "Ernesto", "Lloyd" },
	},
	female = {
		{ "Brianna", "Kayla", "Destiny", "Madison", "Jasmine", "Alyssa", "Sofia", "Taylor", "Mia", "Aaliyah", "Hailey", "Gabriela" },
		{ "Monica", "Tanya", "Crystal", "Ashley", "Nicole", "Angela", "Maria", "Tamika", "Jennifer", "Lisa", "Veronica", "Stephanie" },
		{ "Dorothy", "Linda", "Barbara", "Gloria", "Shirley", "Carol", "Rosa", "Betty", "Patricia", "Brenda", "Delores", "Judith" },
	},
}
local LAST_NAMES = { "Reyes", "Walker", "Delgado", "Brooks", "Nguyen", "Carter", "Simmons", "Ortiz", "Hayes",
	"Bennett", "Morales", "Fisher", "Coleman", "Price", "Vasquez", "Turner", "Jackson", "Ramirez", "Miller",
	"Washington", "Kim", "Sullivan", "Castillo", "Harris" }
-- A frisk finds nothing 6 times in 10; otherwise one of these, or cash. A
-- find with a charge is a crime.
local FINDS = {
	{ text = "a pocket knife", charge = "carrying a concealed knife" },
	{ text = "a small bag of weed", charge = "possession of cannabis" },
	{ text = "a pill bottle with someone else's name on it", charge = "possession of prescription drugs" },
	{ text = "a lighter and a pack of cigarettes" },
}
-- Ask for ID also checks for warrants: one person in WANTED_IN is wanted.
local WANTED_IN = 6
local WARRANTS = { "unpaid fines", "failure to appear", "theft", "assault", "burglary" }
-- Days in a sentence, by charge (warrants by what they're for; a Dispatch
-- call's charges too). Not a legal model: round, game-like numbers.
local DAYS: { [string]: number } = {
	["carrying a concealed knife"] = 30, ["possession of cannabis"] = 5, ["possession of prescription drugs"] = 20,
	["unpaid fines"] = 10, ["failure to appear"] = 30, theft = 60, assault = 120, burglary = 180,
	["car theft"] = 150, robbery = 365, shoplifting = 15, ["public intoxication"] = 2,
	["resisting arrest"] = 30, ["assaulting an officer"] = 180, ["assault with a deadly weapon"] = 365,
	["driving while suspended"] = 10, ["evading police"] = 60,
}
local DEFAULT_DAYS = 30
-- Ask where they're going: most give an ordinary answer; someone with
-- something to hide is often evasive (a hint, not proof).
local ORDINARY = { "Just heading home.", "To work. I'm already late.", "Getting something to eat.",
	"Visiting my sister, she lives a couple of streets over.", "Nowhere really, just out for a walk.",
	"To the store, I ran out of milk.", "Meeting a friend at the beach." }
local EVASIVE = { "Why do you care?", "Nowhere. Am I free to go?", "I... don't remember.",
	"Around. Is this going to take long?", "Do I have to answer that?" }

-- Sex, age group (1-5) and affluence (1-5) of a person, read once and kept;
-- nil parts are unknown.
export type Who = { male: boolean?, age: number?, affluence: number? }

type Call = (name: string, sig: string, ...any) -> (boolean, any)

local function pick(list: { string }): string
	return list[math.random(#list)]
end

-- The first of 1..n the filter matches, or nil when none or all do (a
-- filter that ignores the field would match all).
local function first_match(n: number, test: (number) -> boolean): number?
	local found: number? = nil
	local count = 0
	for i = 1, n do
		if test(i) then
			count += 1
			found = found or i
		end
	end
	return if count == 1 then found else nil
end

function People.new(call: Call, log: (string) -> ())
	local talk_who: { [string]: Who } = {}
	local talk_seen: { [string]: string } = {}
	-- What the officer found out: the name on their ID, and the charges (a
	-- warrant, a find), in the order found.
	local names: { [string]: string } = {}
	local found: { [string]: { string } } = {}
	local function charge(person: string, what: string)
		local list = found[person] or {}
		found[person] = list
		if not table.find(list, what) then
			table.insert(list, what)
		end
	end
	-- Set by a Dispatch call (police.profile): the suspect's warrant, and their
	-- find with its charge.
	local presets: { [string]: { warrant: string?, find: string?, charge: string? } } = {}
	-- Asks the game's variation filter about one thing (see AGE_GROUPS above).
	local who_filter: buffer? = if buffer ~= nil then buffer.create(0x30) else nil

	local function filter_says(person: string, category: number, index: number): boolean
		local f = who_filter
		if f == nil then
			return false
		end
		buffer.fill(f, 0, 0)
		buffer.writei32(f, 0x08, -1)
		buffer.writei32(f, 0x0C, category)
		buffer.writei32(f, 0x10, index)
		local ok, yes = call("PED::_DOES_VARIATION_FILTER_MATCH_PED", "h,buf->b", person, f)
		return ok and yes == true
	end

	local people = {}

	function people.who(person: string): Who
		local w = talk_who[person]
		if w ~= nil then
			return w
		end
		local ok, male = call("PED::IS_PED_MALE", "h->b", person)
		w = {
			male = if ok and type(male) == "boolean" then male else nil,
			age = first_match(5, function(c) return filter_says(person, c, -1) end),
			affluence = first_match(5, function(i) return filter_says(person, 0, i - 1) end),
		}
		talk_who[person] = w
		log(string.format("person read: %s, age group %s, %s", if w.male == nil then "sex unknown" elseif w.male then "man" else "woman",
			if w.age then AGE_GROUPS[w.age] else "unknown", if w.affluence then AFFLUENCE[w.affluence] else "affluence unknown"))
		return w
	end

	-- A Dispatch call's facts about its suspect: their ID shows the warrant,
	-- the frisk finds the goods. Anything picked for them before goes.
	function people.preset(person: string, warrant: string?, find: string?, find_charge: string?)
		presets[person] = { warrant = warrant, find = find, charge = find_charge }
		talk_seen["id" .. person] = nil
		talk_seen["frisk" .. person] = nil
		talk_seen["where" .. person] = nil
		found[person] = nil
	end

	-- A charge from what they did (ran, fought): on the booking sheet.
	function people.add_charge(person: string, what: string)
		charge(person, what)
	end

	-- What the frisk finds from now on (a weapon they pulled), with its charge.
	function people.set_find(person: string, find: string, find_charge: string?)
		local p = presets[person] or {}
		presets[person] = p
		p.find = find
		p.charge = find_charge
		talk_seen["frisk" .. person] = nil
	end

	-- The name on their ID, once asked for.
	function people.name(person: string): string?
		return names[person]
	end

	-- What a WAiNK scan shows (police_waink): someone wanted shows their ID as
	-- Ask for ID gives it; anyone else shows only a Doe name (John for a man,
	-- Jane otherwise) and their date of birth. The ID is still picked and kept,
	-- so a later Ask for ID shows the same person.
	function people.scan_text(person: string): string
		local id = people.text(person, "id")
		if string.find(id, "WANTED:", 1, true) then
			return id
		end
		local w = people.who(person)
		local born = string.match(id, "born (%d+/%d+/%d+)")
		local doe = if w.male == true then "John Doe" else "Jane Doe"
		return if born ~= nil then string.format("%s, born %s.", doe, born) else doe .. "."
	end

	-- The charges found so far, joined with "; ", and the days they add up to.
	function people.charges(person: string): (string, number)
		local list = found[person] or {}
		local days = 0
		for _, c in list do
			local what = string.match(c, "^warrant for (.+)$") or c
			days += DAYS[what] or DEFAULT_DAYS
		end
		return table.concat(list, "; "), days
	end

	-- A person's made-up ID ("id"), frisk find ("frisk") or answer to where
	-- they're going ("where"), picked the first time and kept.
	function people.text(person: string, what: string): string
		local key = what .. person
		local text = talk_seen[key]
		if text ~= nil then
			return text
		end
		local w = people.who(person)
		local preset = presets[person]
		if what == "id" then
			local range = if w.age then AGE_RANGES[w.age] else AGE_UNKNOWN
			local age = math.random(range[1], range[2])
			local male = w.male
			if male == nil then
				male = math.random(2) == 1
			end
			local first_names = FIRST_NAMES[if male then "male" else "female"]
			local generation = if age < 30 then 1 elseif age < 55 then 2 else 3
			local name = pick(first_names[generation]) .. " " .. pick(LAST_NAMES)
			local month, day = math.random(12), math.random(28)
			local warrant = if preset ~= nil and preset.warrant ~= nil then preset.warrant
				elseif math.random(WANTED_IN) == 1 then pick(WARRANTS) else nil
			names[person] = name
			if warrant ~= nil then
				charge(person, "warrant for " .. warrant)
			end
			text = string.format("%s, born %d/%d/%d. %s", name, month, day, AGE_YEAR - age,
				if warrant ~= nil then "WANTED: " .. warrant .. "." else "No warrants.")
		elseif what == "where" then
			local hiding = preset ~= nil or found[person] ~= nil
			text = "\"" .. pick(if (hiding and math.random(3) <= 2) or (not hiding and math.random(8) == 1) then EVASIVE else ORDINARY) .. "\""
		elseif preset ~= nil and preset.find ~= nil then
			text = "Found " .. preset.find .. "."
			if preset.charge ~= nil then
				charge(person, preset.charge)
				text ..= " Charge: " .. preset.charge .. "."
			end
		elseif math.random(10) <= 6 then
			text = "Nothing on them."
		else
			local cash = CASH[w.affluence or 3]
			local n = math.random(#FINDS + 1)
			local find = if n <= #FINDS then FINDS[n] else nil
			text = "Found " .. (if find ~= nil then find.text else string.format("$%d in cash", math.random(cash[1], cash[2]))) .. "."
			if find ~= nil and find.charge ~= nil then
				charge(person, find.charge)
				text ..= " Charge: " .. find.charge .. "."
			end
		end
		talk_seen[key] = text
		log(what .. ": " .. text)
		return text
	end

	return people
end

return People

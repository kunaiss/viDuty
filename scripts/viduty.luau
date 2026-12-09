-- viDuty, a police mod for GTA VI on VISE. This is the one script VISE
-- loads: it loads the mod's parts from lib\viduty\ (duty, arrest, talk,
-- interact, dispatch, traffic, waink), each with its own vise:
--   events  the mod's bus (lib\viduty\bus.luau): the parts hear each other
--           directly, and other scripts still hear them and can answer;
--   storage keys saved under the part's name ("duty.on_duty"), so the parts
--           share this script's save file without clashing;
-- the rest is VISE's own vise. A part that fails while loading is logged and
-- the others still load. Logged once loaded: the parts and the memory used
-- (a VISE script gets 8 MiB), and once a minute while it is over 6 MiB.
-- VISE only reloads a script when its own file changes: install.ps1 writes
-- a stamp of the parts below, so a changed part reloads the mod.
-- build: dev

local Bus = require("viduty/bus")

local PARTS = { "duty", "arrest", "talk", "interact", "dispatch", "traffic", "waink" }
-- Literal module names, so tools can check the paths; each is required inside
-- its part's pcall, so a part that doesn't compile stops only that part.
local MODULES: { [string]: () -> any } = {
	duty = function() return require("viduty/duty") end,
	arrest = function() return require("viduty/arrest") end,
	talk = function() return require("viduty/talk") end,
	interact = function() return require("viduty/interact") end,
	dispatch = function() return require("viduty/dispatch") end,
	traffic = function() return require("viduty/traffic") end,
	waink = function() return require("viduty/waink") end,
}
local MEMORY_WARN_KIB = 6 * 1024
local MEMORY_CHECK_MS = 60000

local function log(m: string)
	vise.log(m)
end

local bus = Bus.new(vise.events, log)

-- A part's storage: its keys get the part's name in front.
local function prefixed(part: string)
	local storage = vise.storage
	local prefix = part .. "."
	return {
		get = function(key: string): any
			return storage.get(prefix .. key)
		end,
		set = function(key: string, value: any)
			return storage.set(prefix .. key, value)
		end,
		remove = function(key: string)
			return storage.remove(prefix .. key)
		end,
	}
end

local function memory_kib(): number
	return math.floor(gcinfo())
end

local loaded: { string } = {}
for _, name in PARTS do
	bus:loading(name)
	local part_vise = setmetatable({ events = bus:part(name), storage = prefixed(name) }, { __index = vise })
	local ok, err = pcall(function()
		MODULES[name]()(part_vise)
	end)
	if ok then
		table.insert(loaded, name)
	else
		log(string.format("viduty: %s didn't load: %s", name, tostring(err)))
	end
end
bus:loaded()

local kib = memory_kib()
log(string.format("viduty: loaded %d of %d parts (%s); memory %d KiB%s", #loaded, #PARTS,
	table.concat(loaded, ", "), kib,
	if kib > MEMORY_WARN_KIB then "; that is over 6 MiB of the 8 MiB a script gets" else ""))

if vise.timer ~= nil then
	vise.timer.every(MEMORY_CHECK_MS, function()
		local now = memory_kib()
		if now > MEMORY_WARN_KIB then
			log(string.format("viduty: memory %d KiB, over 6 MiB of the 8 MiB a script gets", now))
		end
	end)
end

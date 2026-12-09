-- viDuty: events inside the mod (require("viduty/bus"); Bus.new(vise.events,
-- log)). The parts share one reVISE script, and a script may hold at most 64
-- event subscriptions, while the parts listen about 70 times. So the parts'
-- listeners live here, and reVISE's bus gets one subscription per event name
-- (the bridge), which brings in events from other scripts (the AFK driver).
-- An emit reaches the mod's listeners first, then goes out on reVISE's bus for
-- other scripts; the bridge skips that name while it goes out, so nobody in
-- the mod hears it twice. Each part gets bus:part(name): { on, emit }, the
-- vise.events calls the parts make.
local Bus = {}
Bus.__index = Bus

local MAX_DEPTH = 8 -- as reVISE's max_event_emit_depth

type Listener = { fn: (any) -> (), part: string }

function Bus.new(real: any, log: (string) -> ())
	local self = setmetatable({}, Bus)
	self.real = real
	self.log = log
	self.listeners = {} :: { [string]: { Listener } }
	self.bridged = {} :: { [string]: boolean }
	self.forwarding = {} :: { [string]: number } -- names going out on reVISE's bus right now
	self.depth = 0
	return self
end

-- Calls the mod's listeners for name; a listener that errors is logged and
-- the rest still run (as with reVISE, where each listener is its own call).
function Bus.deliver(self: any, name: string, payload: any): number
	local list = self.listeners[name]
	if list == nil then
		return 0
	end
	if self.depth >= MAX_DEPTH then
		self.log(string.format("viduty: bus: %s nested more than %d deep", name, MAX_DEPTH))
		return 0
	end
	self.depth += 1
	local n = 0
	for _, l in table.clone(list) do
		local ok, err = pcall(l.fn, payload)
		if not ok then
			self.log(string.format("viduty: bus: an %s listener in %s failed: %s", name, l.part, tostring(err)))
		end
		n += 1
	end
	self.depth -= 1
	return n
end

function Bus.emit(self: any, name: string, payload: any): number
	local n = self:deliver(name, payload)
	self.forwarding[name] = (self.forwarding[name] or 0) + 1
	local ok, outside = pcall(self.real.emit, name, payload)
	self.forwarding[name] -= 1
	if ok and type(outside) == "number" then
		n += outside - (if self.bridged[name] then 1 else 0)
	elseif not ok then
		self.log(string.format("viduty: bus: %s couldn't go out to other scripts: %s", name, tostring(outside)))
	end
	return n
end

function Bus.listen(self: any, part: string, name: string, fn: (any) -> ())
	local list = self.listeners[name]
	if list == nil then
		list = {}
		self.listeners[name] = list
	end
	table.insert(list, { fn = fn, part = part })
	if not self.bridged[name] then
		self.bridged[name] = true
		self.real.on(name, function(payload: any)
			if (self.forwarding[name] or 0) == 0 then
				self:deliver(name, payload)
			end
		end)
	end
end

-- The events table one part sees as vise.events.
function Bus.part(self: any, part: string)
	return {
		on = function(name: string, fn: (any) -> ())
			self:listen(part, name, fn)
		end,
		emit = function(name: string, payload: any): number
			return self:emit(name, payload)
		end,
	}
end

return Bus

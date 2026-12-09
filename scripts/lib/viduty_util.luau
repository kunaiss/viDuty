-- viDuty: small helpers the viDuty scripts share (require("viduty_util")).
-- Handles travel between scripts as hex (vise.events can't carry the raw bytes
-- safely), and sets of handles are kept in a script's storage the same way.
local Util = {}

function Util.to_hex(s: string): string
	return (string.gsub(s, ".", function(c)
		return string.format("%02x", string.byte(c))
	end))
end

function Util.from_hex(s: string): string
	return (string.gsub(s, "%x%x", function(h)
		return string.char(tonumber(h, 16) :: number)
	end))
end

-- A set of handles in a script's storage (vise.storage), as comma-separated hex.
function Util.load_handles(storage: any, key: string, into: { [string]: boolean })
	local saved = storage.get(key)
	if type(saved) == "string" then
		for hex in string.gmatch(saved, "%x+") do
			if #hex == 32 then
				into[Util.from_hex(hex)] = true
			end
		end
	end
end

function Util.save_handles(storage: any, key: string, from: { [string]: boolean })
	local list = {}
	for handle in from do
		table.insert(list, Util.to_hex(handle))
	end
	if #list == 0 then
		storage.remove(key)
	else
		storage.set(key, table.concat(list, ","))
	end
end

return Util

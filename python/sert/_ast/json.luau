--!strict
-- Compact, deterministic JSON encoder for standalone Luau and Lute.

local Json = {}

local ESCAPES: { [string]: string } = {
	['"'] = '\\"',
	["\\"] = "\\\\",
	["\b"] = "\\b",
	["\f"] = "\\f",
	["\n"] = "\\n",
	["\r"] = "\\r",
	["\t"] = "\\t",
}

local function escapeChar(ch: string): string
	local mapped = ESCAPES[ch]
	if mapped ~= nil then return mapped end
	return string.format("\\u%04x", string.byte(ch))
end

local function encodeString(value: string): string return '"' .. string.gsub(value, '[%z\1-\31"\\]', escapeChar) .. '"' end

local function isArray(tbl: { [any]: any }): (boolean, number)
	local count = 0
	for k in tbl do
		if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then return false, 0 end
		if k > count then count = k end
	end
	if count == 0 then return true, 0 end
	local seen = 0
	for _ in tbl do
		seen += 1
	end
	return seen == count, count
end

local function writeValue(value: any, out: { string })
	local kind = type(value)
	if value == nil then
		out[#out + 1] = "null"
	elseif kind == "boolean" then
		out[#out + 1] = if value then "true" else "false"
	elseif kind == "number" then
		if value ~= value or value == math.huge or value == -math.huge then
			out[#out + 1] = "null"
		elseif value == math.floor(value) and math.abs(value) < 9007199254740992 then
			out[#out + 1] = string.format("%.0f", value)
		else
			out[#out + 1] = string.format("%.17g", value)
		end
	elseif kind == "string" then
		out[#out + 1] = encodeString(value)
	elseif kind == "table" then
		local arr, len = isArray(value)
		if arr then
			out[#out + 1] = "["
			for i = 1, len do
				if i > 1 then out[#out + 1] = "," end
				writeValue(value[i], out)
			end
			out[#out + 1] = "]"
		else
			local keys: { string } = {}
			for k in value do
				if type(k) == "string" then keys[#keys + 1] = k end
			end
			table.sort(keys)
			out[#out + 1] = "{"
			for i = 1, #keys do
				if i > 1 then out[#out + 1] = "," end
				local k = keys[i]
				out[#out + 1] = encodeString(k)
				out[#out + 1] = ":"
				writeValue(value[k], out)
			end
			out[#out + 1] = "}"
		end
	else
		error("json: unsupported value type " .. kind, 2)
	end
end

function Json.encode(value: any): string
	local out: { string } = {}
	writeValue(value, out)
	return table.concat(out)
end

return table.freeze(Json)

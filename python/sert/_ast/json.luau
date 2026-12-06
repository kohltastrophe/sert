--!strict
-- Compact, deterministic JSON encoder for standalone Luau and Lute.

local Json = {}
local ESCAPES =
	{ ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

local function escapeChar(ch: string): string return ESCAPES[ch] or string.format("\\u%04x", string.byte(ch)) end

local function encodeString(value: string): string
	local s = string.gsub(value, '[%z\1-\31"\\]', escapeChar)
	if string.find(s, "\226\128", 1, true) then
		s = string.gsub(string.gsub(s, "\226\128\168", "\\u2028"), "\226\128\169", "\\u2029")
	end
	if string.find(s, "\194\133", 1, true) then s = string.gsub(s, "\194\133", "\\u0085") end
	return '"' .. s .. '"'
end

local function isArray(tbl: { [any]: any }): (boolean, number)
	local maxIdx, seen = 0, 0
	for k in tbl do
		if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then return false, 0 end
		if k > maxIdx then maxIdx = k end
		seen += 1
	end
	return seen == maxIdx, maxIdx
end

local function writeValue(value: any, out: { string })
	local kind = type(value)
	if value == nil then
		out[#out + 1] = "null"
	elseif kind == "boolean" then
		out[#out + 1] = if value then "true" else "false"
	elseif kind == "number" then
		out[#out + 1] = if value ~= value or math.abs(value) == math.huge
			then "null"
			elseif value == math.floor(value) and math.abs(value) < 9007199254740992 then string.format(
				"%.0f",
				value
			)
			else string.format("%.17g", value)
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
				out[#out + 1] = encodeString(keys[i])
				out[#out + 1] = ":"
				writeValue(value[keys[i]], out)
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

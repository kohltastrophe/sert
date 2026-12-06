--!strict
-- Shared internal utilities: datatype tags, stack resolution, cycle-safe deep equality, and deep copy.
local bytes = require("./bytes")

export type CopyOptions = {
	keepMetatables: boolean?,
	map: ((value: any) -> (boolean, any))?,
	depth: number?,
	overflow: ((value: any) -> any)?,
}

local nativeType, nativeTypeof = type, typeof
local SELF_SOURCE = debug.info(1, "s") or ""
local CLEAN_SELF = string.gsub(SELF_SOURCE, "%.luau?$", "")
local ROOT = string.match(CLEAN_SELF, "^(.*)[/\\%.]core[/\\%.]util$")
	or (if CLEAN_SELF == "core/util" or CLEAN_SELF == "core\\util" or CLEAN_SELF == "core.util" then "" else nil)
	or string.match(CLEAN_SELF, "^(.*)[/\\%.]util$")
	or CLEAN_SELF

local util = { EPSILON = 1e-9, UNIX_EPOCH = 1700000000 }

function util.toSet<T>(list: { T }): { [T]: boolean }
	local out: { [T]: boolean } = {}
	for _, k in list do
		out[k] = true
	end
	return out
end

local INTERNAL_SUBDIRS = util.toSet(string.split("init core prop engine env sim roblox", " "))
local STAGE_PREFIXES = string.split(
	"./.sert/stage/lexical/ ./.sert/stage/files/ ./.sert/stage/specs/ ./.sert/fuzz/overlay/ .sert/stage/lexical/ .sert/stage/files/ .sert/stage/specs/ .sert/fuzz/overlay/ ./stage/lexical/ ./stage/files/ ./stage/specs/ stage/lexical/ stage/files/ stage/specs/",
	" "
)

function util.doubleTag(value: any): string?
	if nativeType(value) ~= "table" then return nil end
	local mt = getmetatable(value)
	local tag = if nativeType(mt) == "table" then rawget(mt, "__type") else nil
	if nativeType(tag) == "string" then return tag end
	return if rawget(value, "_isInstance") == true then "Instance" else nil
end

function util.typeof(value: any): string return util.doubleTag(value) or nativeTypeof(value) end

function util.isCallable(v: any): boolean
	local k = nativeType(v)
	if k == "function" then return true end
	if k ~= "table" and k ~= "userdata" then return false end
	local mt: any = getmetatable(v)
	return mt ~= nil and (nativeType(mt) ~= "table" or rawget(mt, "__call") ~= nil)
end

function util.internal(chunk: string): boolean
	if chunk == "[C]" or chunk == SELF_SOURCE then return true end
	local clean = string.gsub(chunk, "%.luau?$", "")
	if ROOT == "" then
		local head = string.match(clean, "^([^/\\%.]+)")
		return head ~= nil and INTERNAL_SUBDIRS[head] == true
	end
	if clean == ROOT then return true end
	if string.sub(clean, 1, #ROOT) ~= ROOT then return false end
	local sep = string.sub(clean, #ROOT + 1, #ROOT + 1)
	return sep == "/" or sep == "\\" or sep == "."
end

function util.stripStagePrefix(text: string): string
	if nativeType(text) ~= "string" or text == "" then return text end
	local out = text
	for _, prefix in STAGE_PREFIXES do
		while true do
			local s, e = string.find(out, prefix, 1, true)
			if s == nil or e == nil then break end
			out = string.sub(out, 1, s - 1) .. string.sub(out, e + 1)
		end
	end
	return out
end

function util.cleanTraceback(raw: string, primaryLocation: string?): string
	if nativeType(raw) ~= "string" or raw == "" then return "" end
	local frames: { string } = {}
	for line in string.gmatch(raw, "[^\r\n]+") do
		local trimmed = string.match(line, "^%s*(.-)%s*$") or ""
		if trimmed ~= "" and trimmed ~= "stack traceback:" then
			local chunk, rest = string.match(trimmed, "^(.-):(%d+.*)$")
			if
				chunk ~= nil
				and chunk ~= "[C]"
				and not util.internal(chunk)
				and string.match(chunk, "%.sert[/\\]run%.luau?$") == nil
			then
				table.insert(frames, `{util.stripStagePrefix(chunk)}:{rest}`)
				if #frames >= 12 then break end
			end
		end
	end
	if #frames == 0 then return "" end
	if #frames == 1 and primaryLocation ~= nil then
		local cleanPrimary = util.stripStagePrefix(primaryLocation)
		if frames[1] == cleanPrimary or string.sub(frames[1], 1, #cleanPrimary + 1) == cleanPrimary .. " " then
			return ""
		end
	end
	for i, frame in frames do
		frames[i] = `      {frame}`
	end
	return table.concat(frames, "\n")
end

function util.outside(): number
	for level = 3, 64 do
		local chunk = debug.info(level, "s")
		if chunk == nil then break end
		if not util.internal(chunk) then return level - 1 end
	end
	return 2
end

local function numEq(a: number, b: number, raw: boolean): boolean
	if a ~= a and b ~= b then return true end
	return a == b and (not raw or a ~= 0 or 1 / a == 1 / b)
end

local function deepEquals(a: any, b: any, seen: { [any]: { [any]: boolean } }?, raw: boolean): boolean
	local typeA = nativeType(a)
	if typeA ~= nativeType(b) then return false end
	if typeA == "number" then
		return numEq(a, b, raw)
	elseif typeA == "vector" then
		return (not raw and a == b) or (numEq(a.x, b.x, raw) and numEq(a.y, b.y, raw) and numEq(a.z, b.z, raw))
	end
	if if raw then rawequal(a, b) else a == b then return true end
	if typeA == "buffer" then return bytes.equal(a, b :: buffer) end
	if typeA ~= "table" then return raw and a == b end
	if not raw and (getmetatable(a :: any) ~= nil or getmetatable(b :: any) ~= nil) then return false end
	local map: { [any]: { [any]: boolean } } = seen or {}
	local seenA = map[a]
	if seenA ~= nil then
		if seenA[b] then return true end
		seenA[b] = true
	else
		map[a] = { [b] = true }
	end
	local countA, countB = 0, 0
	for k, v in next, a do
		countA += 1
		if not deepEquals(v, rawget(b, k), map, raw) then return false end
	end
	for _ in next, b do
		countB += 1
	end
	return countA == countB
end

function util.equal(a: any, b: any, raw: boolean?): boolean return deepEquals(a, b, nil, raw == true) end

local DEFAULT_COPY: CopyOptions = {}
local function cloneBuf(v: buffer): buffer
	local b = buffer.create(buffer.len(v))
	buffer.copy(b, 0, v)
	return b
end

function util.copy(value: any, options: CopyOptions?): any
	local kind = nativeType(value)
	if kind == "buffer" then return cloneBuf(value) end
	if kind ~= "table" then return value end
	local o = options or DEFAULT_COPY
	local keepMt, map, limit, overflow, seen: { [any]: any } =
		o.keepMetatables ~= false, o.map, o.depth or 64, o.overflow, {}
	local function walk(v: any, level: number): any
		local t = nativeType(v)
		if t == "buffer" then return cloneBuf(v) end
		if t ~= "table" then return v end
		if seen[v] ~= nil then return seen[v] end
		if map ~= nil then
			local handled, rep = map(v)
			if handled then return rep end
		end
		if keepMt and util.doubleTag(v) ~= nil then return v end
		if level >= limit then
			if overflow ~= nil then return overflow(v) end
			error(`copy: table exceeds {limit} levels`, 0)
		end
		local out = {}
		seen[v] = out
		for k, item in next, v do
			local ck = walk(k, level + 1)
			if ck ~= nil then out[ck] = walk(item, level + 1) end
		end
		if keepMt then
			local mt = getmetatable(v)
			if nativeType(mt) == "table" then setmetatable(out, mt) end
		end
		return out
	end
	return walk(value, 0)
end

function util.sortedKeys(tbl: { [string]: any }?): { string }
	local keys: { string } = {}
	if tbl == nil then return keys end
	for k in next, tbl do
		if nativeType(k) == "string" then table.insert(keys, k) end
	end
	table.sort(keys)
	return keys
end

return table.freeze(util)

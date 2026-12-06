--!strict
--!native
-- Boundary value cloning and validation for remotes (`serialize.remote`) and cloud stores (`serialize.datastore`).

local Datatypes = require("./datatypes")

export type RemoteOptions = {
	allowInstances: boolean?,
	mapInstance: ((inst: any) -> any)?,
	maxDepth: number?,
	strict: boolean?,
}
export type DataStoreOptions = { maxBytes: number?, label: string? }

local NON_REMOTE_TAGS: { [string]: boolean } =
	{ RBXScriptSignal = true, RBXScriptConnection = true, Enums = true, Enum = true, Random = true }
local TAG_BYTES: { [string]: number } =
	{ Instance = 8, CFrame = 48, Vector3 = 12, Color3 = 12, Vector2 = 8, UDim = 8, UDim2 = 16 }
local PARAM_FIELDS: { [string]: { string } } = {
	RaycastParams = string.split("FilterType,IgnoreWater,CollisionGroup,RespectCanCollide,BruteForceAllSlow", ","),
	OverlapParams = string.split("FilterType,MaxParts,CollisionGroup,RespectCanCollide,BruteForceAllSlow", ","),
	CatalogSearchParams = string.split(
		"SearchKeyword,MinPrice,MaxPrice,SortType,SortAggregation,CategoryFilter,SalesTypeFilter,BundleTypes,AssetTypes,IncludeOffSale,CreatorName,CreatorType,CreatorId,Limit",
		","
	),
}
local DEFAULT_REMOTE: RemoteOptions, DEFAULT_DATASTORE_MAX = {}, 4 * 1024 * 1024

local ESC_EXTRA = buffer.create(256)
for b = 0, 255 do
	if b == 34 or b == 92 or b == 8 or b == 9 or b == 10 or b == 12 or b == 13 then
		buffer.writeu8(ESC_EXTRA, b, 1)
	elseif b < 32 or b == 127 then
		buffer.writeu8(ESC_EXTRA, b, 5)
	end
end

local function cloneBuffer(b: buffer): buffer
	local copy = buffer.create(buffer.len(b))
	buffer.copy(copy, 0, b)
	return copy
end
local function isPosInt(k: any): boolean return type(k) == "number" and k == k and k >= 1 and k % 1 == 0 and k < 2 ^ 31 end

local function quotedJsonLen(text: string): (number, boolean)
	local n, b = #text, buffer.fromstring(text)
	local extra, hi, i, n4 = 2, 0, 0, n - (n % 4)
	while i < n4 do
		local w = buffer.readu32(b, i)
		hi = bit32.bor(hi, w)
		extra += buffer.readu8(ESC_EXTRA, bit32.band(w, 0xFF)) + buffer.readu8(
			ESC_EXTRA,
			bit32.band(bit32.rshift(w, 8), 0xFF)
		) + buffer.readu8(ESC_EXTRA, bit32.band(bit32.rshift(w, 16), 0xFF)) + buffer.readu8(
			ESC_EXTRA,
			bit32.rshift(w, 24)
		)
		i += 4
	end
	local hasNonAscii = bit32.band(hi, 0x80808080) ~= 0
	while i < n do
		local c = buffer.readu8(b, i)
		if c >= 128 then hasNonAscii = true end
		extra, i = extra + buffer.readu8(ESC_EXTRA, c), i + 1
	end
	return n + extra, hasNonAscii
end

local serialize = {}

function serialize.remote(value: any, opts: RemoteOptions?): any
	local o = opts or DEFAULT_REMOTE
	local allowInst, mapInstance, maxDepth, strict =
		o.allowInstances ~= false, o.mapInstance, o.maxDepth or 128, o.strict == true
	local active: { [any]: boolean } = {}
	local function mapInst(v: any): any
		return if not allowInst then nil elseif mapInstance ~= nil then mapInstance(v) else v
	end

	local function walk(v: any, depth: number): any
		local kind = type(v)
		if kind == "nil" or kind == "boolean" or kind == "number" or kind == "string" or kind == "vector" then
			return v
		end
		if kind == "buffer" then return cloneBuffer(v) end
		if kind == "function" or kind == "thread" then error(`Cannot pass {kind} across remote boundary`, 0) end
		if kind ~= "table" then
			local ut = typeof(v)
			if ut == "Instance" then return mapInst(v) end
			if NON_REMOTE_TAGS[ut] then error(`Cannot pass {ut} across remote boundary`, 0) end
			return v
		end
		local tag = Datatypes.doubleTag(v)
		if tag ~= nil then
			if tag == "Instance" then return mapInst(v) end
			if NON_REMOTE_TAGS[tag] then error(`Cannot pass {tag} across remote boundary`, 0) end
			local fields = PARAM_FIELDS[tag]
			if fields == nil then return v end
			local out = (Datatypes :: any)[tag].new()
			for _, field in fields do
				out[field] = v[field]
			end
			if tag == "RaycastParams" or tag == "OverlapParams" then
				local mapped: { any } = {}
				for _, inst in v.FilterDescendantsInstances do
					local m = walk(inst, depth + 1)
					if m ~= nil then table.insert(mapped, m) end
				end
				out.FilterDescendantsInstances = mapped
			end
			return out
		end
		if active[v] then error("Cannot pass cyclic tables across remote boundary", 0) end
		if depth > maxDepth then error(`Remote payload table exceeds maximum depth of {maxDepth}`, 0) end
		active[v] = true
		local intC, strC, maxInt = 0, 0, 0
		for k in next, v do
			if type(k) == "string" then
				strC += 1
			elseif isPosInt(k) then
				intC, maxInt = intC + 1, math.max(maxInt, k)
			elseif strict then
				active[v] = nil
				error(`Cannot pass table with {Datatypes.typeof(k)} keys across remote boundary`, 0)
			end
		end
		local out: { [any]: any }
		if strict then
			if strC > 0 and intC > 0 then
				active[v] = nil
				error("Cannot pass mixed array and dictionary table across remote boundary", 0)
			elseif intC > 0 and maxInt ~= intC then
				active[v] = nil
				error("Cannot pass sparse array with holes across remote boundary", 0)
			end
			out = if intC > 0 then table.create(intC) else {}
			if intC > 0 then
				for i = 1, intC do
					out[i] = walk(rawget(v, i), depth + 1)
				end
			else
				for k, item in next, v do
					out[k] = walk(item, depth + 1)
				end
			end
		else
			out = {}
			if rawget(v, 1) ~= nil then
				local i = 1
				while rawget(v, i) ~= nil do
					out[i], i = walk(rawget(v, i), depth + 1), i + 1
				end
			elseif not (intC > 0 and strC == 0) then
				for k, item in next, v do
					if type(k) == "string" then out[k] = walk(item, depth + 1) end
				end
			end
		end
		active[v] = nil
		return out
	end
	return walk(value, 0)
end

function serialize.estimateRemoteBytes(packed: { [number]: any, n: number }): number
	local seen: { [any]: boolean } = {}
	local function measure(v: any): number
		local kind = type(v)
		if v == nil or kind == "boolean" then return 1 end
		if kind == "number" then return 8 end
		if kind == "string" then return 2 + #v end
		if kind == "buffer" then return 4 + buffer.len(v) end
		if kind == "vector" then return 12 end
		if kind ~= "table" then return TAG_BYTES[typeof(v)] or 16 end
		local tag = Datatypes.doubleTag(v)
		if tag ~= nil then return TAG_BYTES[tag] or 16 end
		if seen[v] then return 4 end
		seen[v] = true
		local total = 2
		for k, item in next, v do
			total += measure(k) + measure(item)
		end
		seen[v] = nil
		return total
	end
	local total = 0
	for i = 1, packed.n do
		total += measure(packed[i])
	end
	return total
end

function serialize.remoteTuple(opts: RemoteOptions?, ...: any): ({ any }, number)
	local n = select("#", ...)
	if n == 0 then return {}, 0 end
	local out = table.create(n)
	for i = 1, n do
		out[i] = serialize.remote(select(i, ...), opts)
	end
	return out, n
end

function serialize.datastore(value: any, opts: DataStoreOptions?): (any, number)
	local maxBytes = if opts ~= nil and opts.maxBytes ~= nil then opts.maxBytes else DEFAULT_DATASTORE_MAX
	local storeName = if opts ~= nil and opts.label ~= nil then opts.label else "data store"
	local ancestors: { [any]: boolean } = {}
	local function failSize(byteSize: number): never
		if maxBytes == DEFAULT_DATASTORE_MAX then error("105: Serialized value exceeds 4MB limit.", 0) end
		error(`105: Serialized value ({byteSize} bytes) exceeds {maxBytes}-byte limit in {storeName}.`, 0)
	end

	local function walk(v: any, depth: number): (any, number)
		local kind = type(v)
		if kind == "nil" then return nil, 4 end
		if kind == "boolean" then return v, if v then 4 else 5 end
		if kind == "buffer" then
			local size = 35 + 4 * math.ceil(buffer.len(v) / 3)
			if size > maxBytes then failSize(size) end
			return cloneBuffer(v), size
		elseif kind == "number" then
			if v ~= v or math.abs(v) == math.huge then error(`104: Cannot store NaN or infinity in {storeName}.`, 0) end
			local norm = if v == 0 then 0 else v
			return norm,
				if norm % 1 == 0 and math.abs(norm) < 2 ^ 53 then #string.format("%d", norm) else #tostring(norm)
		elseif kind == "string" then
			if #v + 2 > maxBytes then failSize(#v + 2) end
			local size, hasNonAscii = quotedJsonLen(v)
			if hasNonAscii and utf8.len(v) == nil then
				error(`104: Cannot store string in {storeName}. Data stores can only accept valid UTF-8 characters.`, 0)
			end
			if size > maxBytes then failSize(size) end
			return v, size
		end
		local named = Datatypes.typeof(v)
		if kind ~= "table" or named ~= "table" then error(`103: {named} is not allowed in data stores.`, 0) end
		if getmetatable(v) ~= nil then error("103: Tables with metatables are not allowed in data stores.", 0) end
		if ancestors[v] then error(`104: Cannot store cyclic tables in {storeName}.`, 0) end
		if depth > 100 then error(`104: Cannot store value in {storeName}: nesting too deep`, 0) end
		ancestors[v] = true
		local count, strings, maxInt, totalBytes, out: { [any]: any } = 0, 0, 0, 2, {}
		for key, item in next, v do
			count += 1
			if type(key) == "string" then
				strings += 1
				local kLen, hasNonAscii = quotedJsonLen(key)
				if hasNonAscii and utf8.len(key) == nil then
					ancestors[v] = nil
					error(
						`104: Cannot store Dictionary in {storeName}. Data stores can only accept valid UTF-8 characters.`,
						0
					)
				end
				totalBytes += kLen + 1
			elseif isPosInt(key) then
				maxInt = math.max(maxInt, key)
			else
				ancestors[v] = nil
				error(`104: Cannot store a table with {Datatypes.typeof(key)} keys in {storeName}.`, 0)
			end
			local clonedItem, itemBytes = walk(item, depth + 1)
			out[key], totalBytes = clonedItem, totalBytes + itemBytes
		end
		ancestors[v] = nil
		if strings > 0 and strings < count then error(`104: Cannot store mixed tables in {storeName}.`, 0) end
		if strings == 0 and count > 0 and maxInt ~= count then
			error(`104: Cannot store arrays with holes in {storeName}.`, 0)
		end
		return out, totalBytes + (if count > 1 then count - 1 else 0)
	end
	local cloned, byteSize = walk(value, 0)
	if byteSize > maxBytes then failSize(byteSize) end
	return cloned, byteSize
end

function serialize.cloneTree(value: any): any
	local kind = type(value)
	if kind == "buffer" then return cloneBuffer(value) end
	if kind ~= "table" then return value end
	local out: { [any]: any } = {}
	for k, item in next, value do
		out[k] = serialize.cloneTree(item)
	end
	return out
end

return table.freeze(serialize)

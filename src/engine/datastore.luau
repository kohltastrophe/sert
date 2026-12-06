--!strict
-- Headless `DataStoreService` and `OrderedDataStore` engine double with JSON cloning, quotas, budgets, and faults.

local Datatypes = require("./datatypes")
local Rng = require("../core/rng")
local serialize = require("./serialize")

local copy = serialize.cloneTree
local DataStore = {}
local NAME_LIMIT, KEY_LIMIT, MAX_USER_IDS, MAX_METADATA_BYTES = 50, 50, 4, 300
local MAX_VALUE, UNMODELLED = 4 * 1024 * 1024, 1000000
DataStore.MAX_VALUE, DataStore.UNMODELLED, DataStore.copy = MAX_VALUE, UNMODELLED, copy

local function reqMap(prefix: string): { [string]: { string } }
	return {
		GetAsync = { prefix .. "Read" },
		SetAsync = { prefix .. "Write" },
		IncrementAsync = { prefix .. "Write" },
		UpdateAsync = { prefix .. "Read", prefix .. "Write" },
		RemoveAsync = { prefix .. "Remove" },
	}
end
local STD_REQ, ORD_REQ = reqMap("Standard"), reqMap("Ordered")
STD_REQ.GetVersionAsync, STD_REQ.ListVersionsAsync, STD_REQ.ListKeysAsync, STD_REQ.RemoveVersionAsync =
	{ "StandardRead" }, { "StandardList" }, { "StandardList" }, { "StandardRemove" }
ORD_REQ.GetSortedAsync = { "OrderedList" }
local REQUEST_TYPES: { [string]: { [string]: { string } } } =
	{ standard = STD_REQ, ordered = ORD_REQ, service = { ListDataStoresAsync = { "StandardList" } } }
DataStore.REQUEST_TYPES = REQUEST_TYPES

local LEGACY_BUCKET: { [string]: string } = {
	GetAsync = "StandardRead",
	GetVersionAsync = "StandardRead",
	SetIncrementAsync = "StandardWrite",
	ListAsync = "StandardList",
	RemoveVersionAsync = "StandardRemove",
	GetSortedAsync = "OrderedList",
	SetIncrementSortedAsync = "OrderedWrite",
}
local function typeName(req: any): string
	local t = tostring(req)
	local name = string.match(t, "([%w_]+)$") or t
	return LEGACY_BUCKET[name] or name
end

export type Budget = {
	rows: { [string]: any },
	set: (self: Budget, requestType: any, units: number?, perMinute: number?) -> (),
	remaining: (self: Budget, requestType: any) -> number?,
	charge: (self: Budget, types: { string }) -> string?,
}
function DataStore.budget(clock: () -> number, units: (number | () -> number?)?): Budget
	local rows: { [string]: any } = {}
	local function cur(name: string): any
		local row, now = rows[name], clock()
		if row == nil then
			local st = if type(units) == "function" then units() else units
			if st == nil then return nil end
			row = { units = st, perMinute = st, max = st, at = now }
			rows[name] = row
		elseif row == false then
			return nil
		end
		row.units, row.at = math.min(row.max, row.units + math.max(0, now - row.at) * row.perMinute / 60), now
		return row
	end
	return {
		rows = rows,
		set = function(_: any, req: any, count: number?, perMin: number?)
			local name = typeName(req)
			local rate = perMin or count or 0
			local function setRow(bucket: string)
				rows[bucket] = if count == nil
					then false
					else { units = count, perMinute = rate, max = math.max(count, rate), at = clock() }
			end
			if name == "UpdateAsync" then
				setRow("StandardRead")
				setRow("StandardWrite")
			else
				setRow(name)
			end
		end,
		remaining = function(_: any, req: any): number?
			local name = typeName(req)
			if name == "UpdateAsync" then
				local rr, rw = cur("StandardRead"), cur("StandardWrite")
				if rr == nil and rw == nil then return nil end
				if rr == nil then return math.floor(rw.units) end
				if rw == nil then return math.floor(rr.units) end
				return math.floor(math.min(rr.units, rw.units))
			end
			local r = cur(name)
			return if r == nil then nil else math.floor(r.units)
		end,
		charge = function(_: any, types: { string }): string?
			local counts: { [string]: number } = {}
			for _, name in types do
				local need = (counts[name] or 0) + 1
				counts[name] = need
				local r = cur(name)
				if r ~= nil and r.units < need then return name end
			end
			for name, need in counts do
				local r = cur(name)
				if r ~= nil then
					r.units -= need
				end
			end
			return nil
		end,
	} :: any
end

local function checkName(what: string, name: any)
	if type(name) ~= "string" then
		error(`{what} must be a string`, 0)
	elseif #name == 0 then
		error(`{what} can't be empty.`, 0)
	elseif #name > NAME_LIMIT then
		error(`{what} exceeds the {NAME_LIMIT} character limit.`, 0)
	end
end
local function checkKey(key: any)
	if type(key) ~= "string" and type(key) ~= "number" then error("101: Key name must be a string.", 0) end
	local t = tostring(key)
	if #t == 0 then
		error("101: Key name can't be empty.", 0)
	elseif #t > KEY_LIMIT then
		error(`102: Key name exceeds the {KEY_LIMIT} character limit.`, 0)
	end
end
local function isFiniteInt(v: any): boolean
	return type(v) == "number" and v == v and math.abs(v) ~= math.huge and v % 1 == 0
end
local function isPlainTbl(v: any): boolean
	return type(v) == "table" and Datatypes.typeof(v) == "table" and getmetatable(v) == nil
end
local function validateUserIds(ids: any): { number }
	if ids == nil then return {} end
	if not isPlainTbl(ids) then error("103: DataStore userIds must be a plain array of integer UserIds.", 0) end
	local count, maxInt = 0, 0
	for k, v in next, ids do
		count += 1
		if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then
			error("104: DataStore userIds must be an array without string or non-integer keys.", 0)
		end
		if k > maxInt then maxInt = k end
		if not isFiniteInt(v) then error("103: DataStore UserId entries must be integers.", 0) end
	end
	if maxInt ~= count then error("104: DataStore userIds array cannot contain holes.", 0) end
	if count > MAX_USER_IDS then error(`106: Max number of UserIds is {MAX_USER_IDS}.`, 0) end
	local out: { number } = table.create(count) :: any
	for i = 1, count do
		local id: number = rawget(ids, i) :: any
		out[i] = if id == 0 then 0 else id
	end
	return out
end
local function validateMetadata(meta: any): { [string]: any }
	if meta == nil then return {} end
	if not isPlainTbl(meta) then error("103: DataStore metadata must be a plain dictionary table.", 0) end
	for k in next, meta do
		if type(k) ~= "string" then error("104: DataStore metadata keys must be strings.", 0) end
	end
	return (serialize.datastore(meta, { maxBytes = MAX_METADATA_BYTES, label = "DataStore metadata" }))
end
function DataStore.check(value: any): number
	local _, size = serialize.datastore(value)
	return size
end
function DataStore.invokeNoYield(where: string, fn: any, ...: any): ...any
	if type(fn) ~= "function" then error(`{where}: transform function expected`, 0) end
	local co = coroutine.create(fn)
	local packed = table.pack(coroutine.resume(co, ...))
	if not packed[1] then error(packed[2], 0) end
	if coroutine.status(co) ~= "dead" then
		pcall(coroutine.close, co)
		error(`{where}: transform function cannot yield`, 0)
	end
	return table.unpack(packed, 2, packed.n)
end

local KEY_INFO_MT = { __type = "DataStoreKeyInfo", __tostring = function(): string return "DataStoreKeyInfo" end }
local function makeKeyInfo(row: any, cloneFn: ((any) -> any)?): any
	if row == nil then return nil end
	local clone: (any) -> any = cloneFn or copy
	local userIds, metadata = clone(row.userIds or {}), clone(row.metadata or {})
	return setmetatable({
		Version = tostring(row.version),
		CreatedTime = row.created,
		UpdatedTime = row.updated,
		GetUserIds = function(_: any) return clone(userIds) end,
		GetMetadata = function(_: any) return clone(metadata) end,
	}, KEY_INFO_MT)
end
DataStore.makeKeyInfo = makeKeyInfo

local function makePages(items: { any }, pageSize: number?, onAdvance: (() -> ())?, cursorOf: ((any) -> string)?): any
	local step, index = math.max(1, math.floor(pageSize or 50)), 1
	local pages: any = { IsFinished = #items <= step }
	local function setCur()
		if cursorOf ~= nil then
			local last = items[math.min(#items, index + step - 1)]
			pages.Cursor = if pages.IsFinished or last == nil then "" else cursorOf(last)
		end
	end
	setCur()
	pages.GetCurrentPage = function(_: any): { any }
		local stop = math.min(#items, index + step - 1)
		local out = table.create(math.max(0, stop - index + 1))
		for i = index, stop do
			table.insert(out, copy(items[i]))
		end
		return out
	end
	pages.AdvanceToNextPageAsync = function(p: any)
		if p.IsFinished then error("AdvanceToNextPageAsync: No more pages", 0) end
		if onAdvance ~= nil then onAdvance() end
		index += step
		p.IsFinished = index + step - 1 >= #items
		setCur()
	end
	return pages
end
DataStore.makePages = makePages

local function listing(names: { string }, prefix: string?, cursor: string?): { string }
	table.sort(names)
	local out = {}
	for _, n in names do
		if
			(prefix == nil or prefix == "" or string.sub(n, 1, #prefix) == prefix)
			and (cursor == nil or cursor == "" or n > cursor)
		then
			table.insert(out, n)
		end
	end
	return out
end
local function extractMeta(opts: any): { [string]: any }?
	if type(opts) ~= "table" then return nil end
	local gm: any = opts.GetMetadata
	if type(gm) == "function" then return (gm :: (any) -> any)(opts) end
	return if type(opts.metadata) == "table" then opts.metadata else nil
end
local function rowOf(h: any, key: string): any
	local raw = h.data[key]
	if raw == nil or not h.ordered or type(raw) ~= "number" then return raw end
	return {
		value = raw,
		version = 1,
		created = h.created,
		updated = h.created,
		userIds = {},
		metadata = {},
		deleted = false,
	}
end
local function writeRow(
	h: any,
	key: string,
	value: any,
	userIds: { number }?,
	meta: { [string]: any }?,
	nowMs: () -> number
): any
	local cleanUsers, cleanMeta, prev, t = validateUserIds(userIds), validateMetadata(meta), rowOf(h, key), nowMs()
	local clonedValue: any
	if h.ordered then
		if not isFiniteInt(value) then error("OrderedDataStore: value must be an integer", 0) end
		clonedValue = if value == 0 then 0 else value
	else
		clonedValue = (serialize.datastore(value))
	end
	local ver = math.max(if prev ~= nil then prev.version + 1 else 1, (h.nextVersion[key] or 0) + 1)
	h.nextVersion[key] = ver
	local row = {
		value = clonedValue,
		version = ver,
		created = if prev ~= nil then prev.created else t,
		updated = t,
		userIds = cleanUsers,
		metadata = cleanMeta,
		deleted = false,
	}
	h.data[key], h.updated = row, t
	if not h.ordered then
		h.versions[key] = h.versions[key] or {}
		h.versions[key][tostring(ver)] = copy(row)
	end
	return row
end

local ALL_SCOPES_OPS = string.split(
	"GetAsync,SetAsync,IncrementAsync,UpdateAsync,RemoveAsync,GetVersionAsync,RemoveVersionAsync,ListVersionsAsync",
	","
)

function DataStore.new(options: { [string]: any }?): any
	local opts: { [string]: any } = options or {}
	local clock: () -> number = opts.clock or function(): number return os.time() end
	local budget, faults: { [string]: any } = DataStore.budget(clock, opts.budget), opts.faults or {}
	local stream = Rng.new(faults.seed or 1)
	local mock: any = { calls = {}, stores = {}, options = opts, failures = {}, conflict = nil, budgets = budget.rows }
	local function nowMs(): number return math.floor(clock() * 1000) end
	mock.budget = function(_: any, req: any, u: number?, pm: number?) budget:set(req, u, pm) end
	mock.GetRequestBudgetForRequestType = function(_: any, req: any): number return budget:remaining(req) or UNMODELLED end
	mock.fail = function(_: any, method: string, msg: string?, after: boolean?)
		table.insert(mock.failures, { method = method, message = msg, after = after == true })
	end

	local function fault(method: string, after: boolean)
		for i, e in mock.failures do
			if e.method == method and e.after == after then
				table.remove(mock.failures, i)
				error(e.message or `DataStore double: injected failure in {method}`, 0)
			end
		end
		local chance = if after then faults.after else faults.before
		if chance ~= nil and chance > 0 and stream:chance(chance) then
			error(
				if after
					then `DataStore double: {method} reply lost`
					else `DataStore double: {method} failed before taking effect`,
				0
			)
		end
	end
	local function guarded(bTypes: { string }, method: string, body: (...any) -> ...any, ...: any): ...any
		local ex = budget:charge(bTypes)
		if ex ~= nil then error(`RequestThrottled: {ex} budget exhausted`, 0) end
		fault(method, false)
		local out = table.pack(body(...))
		fault(method, true)
		return table.unpack(out, 1, out.n)
	end
	local function chargePage(bTypes: { string })
		guarded(bTypes, "AdvanceToNextPageAsync", function() end)
	end
	local function record(sn: string, sc: string, m: string, k: string?)
		table.insert(mock.calls, { store = sn, scope = sc, method = m, key = k })
	end
	local function makeKeyPages(
		present: { [string]: boolean },
		prefix: string?,
		ps: number?,
		cursor: string?,
		bTypes: { string }
	): any
		local names, items = {}, {}
		for k in present do
			table.insert(names, k)
		end
		for _, k in listing(names, prefix, cursor) do
			table.insert(items, { KeyName = k })
		end
		return makePages(items, ps, function() chargePage(bTypes) end, function(it: any): string return it.KeyName end)
	end

	local function createStore(name: string, scope: string?, ordered: boolean): any
		checkName("DataStore name", name)
		local sc = scope or "global"
		checkName("DataStore scope", sc)
		local id = `{if ordered then "o" else "s"}:{#name}:{name}/{sc}`
		if mock.stores[id] ~= nil then return mock.stores[id] end
		local types = REQUEST_TYPES[if ordered then "ordered" else "standard"]
		local h: any = {
			name = name,
			scope = sc,
			ordered = ordered,
			created = nowMs(),
			data = {},
			versions = {},
			nextVersion = {},
		}
		local function defOp(op: string, body: (string, ...any) -> ...any)
			h[op] = function(_: any, key: any, ...: any): ...any
				record(name, sc, op, key)
				checkKey(key)
				return guarded(types[op] or {}, op, body, tostring(key), ...)
			end
		end

		defOp("GetAsync", function(k: string): ...any
			local r = rowOf(h, k)
			if r == nil then return nil, nil end
			return copy(r.value), makeKeyInfo(r)
		end)
		defOp("SetAsync", function(k: string, ...: any): string
			local val: any, ids: { number }?, so: any? = ...
			if select("#", ...) == 0 or val == nil then error("SetAsync: Argument 2 missing or nil", 0) end
			return tostring(writeRow(h, k, val, ids, extractMeta(so), nowMs).version)
		end)
		defOp("IncrementAsync", function(k: string, delta: number?, ids: { number }?, so: any?): ...any
			local prev = rowOf(h, k)
			local cur, step = if prev == nil then 0 else prev.value, if delta ~= nil then delta else 1
			if type(cur) ~= "number" then error("IncrementAsync: current value is not a number", 0) end
			if type(step) ~= "number" or step ~= step or math.abs(step) == math.huge then
				error("IncrementAsync: delta must be a finite number", 0)
			end
			local r = writeRow(h, k, cur + step, ids, extractMeta(so), nowMs)
			return copy(r.value), makeKeyInfo(r)
		end)
		defOp("UpdateAsync", function(k: string, transform: (any, any) -> ...any): ...any
			local function run(): (any, any, any)
				local prev = rowOf(h, k)
				return DataStore.invokeNoYield(
					"UpdateAsync",
					transform,
					if prev ~= nil then copy(prev.value) else nil,
					makeKeyInfo(prev)
				)
			end
			local nxt, ids, meta = run()
			if nxt == nil then return nil, nil end
			local conflict: ((any, string) -> ())? = mock.conflict
			if conflict ~= nil then
				mock.conflict = nil
				conflict(h, k)
				nxt, ids, meta = run()
				if nxt == nil then return nil, nil end
			end
			local r = writeRow(h, k, nxt, ids, meta, nowMs)
			return copy(r.value), makeKeyInfo(r)
		end)
		defOp("RemoveAsync", function(k: string): ...any
			local prev = rowOf(h, k)
			h.data[k] = nil
			if prev == nil then return nil, nil end
			if not ordered then
				local tv, t = math.max(prev.version + 1, (h.nextVersion[k] or 0) + 1), nowMs()
				h.nextVersion[k], h.updated, h.versions[k] = tv, t, h.versions[k] or {}
				h.versions[k][tostring(tv)] = {
					key = k,
					value = nil,
					version = tv,
					deleted = true,
					created = prev.created,
					updated = t,
					userIds = {},
					metadata = {},
				}
			end
			return copy(prev.value), makeKeyInfo(prev)
		end)

		if not ordered then
			defOp("GetVersionAsync", function(k: string, ver: string): ...any
				local map = h.versions[k]
				local r = if map ~= nil then map[tostring(ver)] else nil
				if r == nil then return nil, nil end
				return copy(r.value), makeKeyInfo(r)
			end)
			defOp("RemoveVersionAsync", function(k: string, ver: string)
				local map = h.versions[k]
				if map ~= nil then map[tostring(ver)] = nil end
				if h.data[k] ~= nil and tostring(h.data[k].version) == tostring(ver) then
					local latest: any = nil
					for _, r in map or {} do
						if latest == nil or r.version > latest.version then latest = r end
					end
					h.data[k] = if latest ~= nil and not latest.deleted then copy(latest) else nil
				end
			end)
			defOp("ListVersionsAsync", function(k: string, dir: any?, minD: number?, maxD: number?, ps: number?): any
				local items, desc = {}, tostring(dir or "Ascending"):find("Descending", 1, true) ~= nil
				for ver, r in h.versions[k] or {} do
					if (minD == nil or r.updated >= minD) and (maxD == nil or r.updated <= maxD) then
						table.insert(items, { Version = ver, CreatedTime = r.updated, IsDeleted = r.deleted == true })
					end
				end
				table.sort(items, function(a, b)
					local va, vb = tonumber(a.Version) or 0, tonumber(b.Version) or 0
					return if desc then va > vb else va < vb
				end)
				return makePages(items, ps, function() chargePage(types.ListVersionsAsync) end)
			end)
			h.ListKeysAsync = function(_: any, prefix: string?, ps: number?, cursor: string?, exclDel: boolean?): any
				record(name, sc, "ListKeysAsync", nil)
				return guarded(types.ListKeysAsync, "ListKeysAsync", function(): any
					local present: { [string]: boolean } = {}
					for k in h.data do
						present[k] = true
					end
					if not exclDel then
						for k, map in h.versions do
							if next(map) ~= nil then present[k] = true end
						end
					end
					return makeKeyPages(present, prefix, ps, cursor, types.ListKeysAsync)
				end)
			end
		else
			h.GetSortedAsync = function(_: any, asc: boolean, ps: number, minV: number?, maxV: number?): any
				record(name, sc, "GetSortedAsync", nil)
				if ps ~= nil and (type(ps) ~= "number" or ps < 1 or ps > 100 or ps ~= math.floor(ps)) then
					error("GetSortedAsync: pageSize must be an integer in 1..100", 2)
				end
				if minV ~= nil and maxV ~= nil and minV > maxV then
					error("GetSortedAsync: minValue cannot be greater than maxValue", 2)
				end
				return guarded(types.GetSortedAsync, "GetSortedAsync", function(): any
					local items: { { key: string, value: number } } = {}
					for k, rr in h.data do
						local v = if type(rr) == "table" then rr.value else rr
						if type(v) == "number" and (minV == nil or v >= minV) and (maxV == nil or v <= maxV) then
							table.insert(items, { key = tostring(k), value = v })
						end
					end
					table.sort(
						items,
						function(a: any, b: any)
							return if a.value ~= b.value
								then (if asc then a.value < b.value else a.value > b.value)
								else a.key < b.key
						end
					)
					return makePages(items, ps, function() chargePage(types.GetSortedAsync) end)
				end)
			end
		end
		mock.stores[id] = h
		return h
	end

	local function splitScopedKey(name: string, fullKey: any): (string, string)
		if type(fullKey) ~= "string" then error("AllScopes key must be a string", 0) end
		local hitSc: string?, hitK: string?, bestSc: string?, bestK: string? = nil, nil, nil, nil
		for _, h in mock.stores do
			if type(h) == "table" and h.ordered == false and h.name == name and type(h.scope) == "string" then
				local sc = h.scope
				if #fullKey > #sc + 1 and string.sub(fullKey, 1, #sc + 1) == sc .. "/" then
					local sub = string.sub(fullKey, #sc + 2)
					local has = (type(h.data) == "table" and h.data[sub] ~= nil)
						or (type(h.versions) == "table" and h.versions[sub] ~= nil)
					if has and (hitSc == nil or #sc > #hitSc) then
						hitSc, hitK = sc, sub
					elseif bestSc == nil or #sc > #bestSc then
						bestSc, bestK = sc, sub
					end
				end
			end
		end
		if hitSc ~= nil then return hitSc, hitK :: string end
		if bestSc ~= nil then return bestSc, bestK :: string end
		local slash = string.find(fullKey, "/", 1, true)
		if slash == nil or slash == 1 or slash == #fullKey then
			error(`AllScopes key '{fullKey}' must have format '<scope>/<key>'`, 0)
		end
		return string.sub(fullKey, 1, slash - 1), string.sub(fullKey, slash + 1)
	end

	local allScopes: { [string]: any } = {}
	mock.GetDataStore = function(_: any, name: string, scope: string?, so: any?): any
		if type(so) == "table" and so.AllScopes == true then
			if scope ~= nil and scope ~= "" then
				error("GetDataStore: scope must be empty when AllScopes is true", 0)
			end
			checkName("DataStore name", name)
			if allScopes[name] ~= nil then return allScopes[name] end
			local ah: any = {}
			for _, op in ALL_SCOPES_OPS do
				ah[op] = function(_: any, fullKey: string, ...: any): ...any
					local sc, sub = splitScopedKey(name, fullKey)
					local t = createStore(name, sc, false)
					return t[op](t, sub, ...)
				end
			end
			ah.ListKeysAsync = function(_: any, prefix: string?, ps: number?, cursor: string?, exclDel: boolean?): any
				record(name, "*", "ListKeysAsync", nil)
				return guarded(STD_REQ.ListKeysAsync, "ListKeysAsync", function(): any
					local present: { [string]: boolean } = {}
					for _, h in mock.stores do
						if type(h) == "table" and h.ordered == false and h.name == name and type(h.data) == "table" then
							for k in h.data do
								present[`{h.scope}/{k}`] = true
							end
							if not exclDel and type(h.versions) == "table" then
								for k, map in h.versions do
									if next(map) ~= nil then present[`{h.scope}/{k}`] = true end
								end
							end
						end
					end
					return makeKeyPages(present, prefix, ps, cursor, STD_REQ.ListKeysAsync)
				end)
			end
			allScopes[name] = ah
			return ah
		end
		return createStore(name, scope, false)
	end
	mock.GetGlobalDataStore = function(_: any): any return createStore("_global", "global", false) end
	mock.GetOrderedDataStore = function(_: any, name: string, scope: string?): any return createStore(name, scope, true) end
	mock.ListDataStoresAsync = function(_: any, prefix: string?, ps: number?, cursor: string?): any
		return guarded(REQUEST_TYPES.service.ListDataStoresAsync, "ListDataStoresAsync", function(): any
			local byName: { [string]: { created: number, updated: number } } = {}
			for _, h in mock.stores do
				if type(h) == "table" and h.ordered == false and type(h.name) == "string" then
					local e, u = byName[h.name], h.updated or h.created
					byName[h.name] = if e == nil
						then { created = h.created, updated = u }
						else { created = math.min(e.created, h.created), updated = math.max(e.updated, u) }
				end
			end
			local names, items = {}, {}
			for sn in byName do
				table.insert(names, sn)
			end
			for _, sn in listing(names, prefix, cursor) do
				local e = byName[sn]
				table.insert(items, { DataStoreName = sn, CreatedTime = e.created, UpdatedTime = e.updated })
			end
			return makePages(
				items,
				ps,
				function() chargePage(REQUEST_TYPES.service.ListDataStoresAsync) end,
				function(it: any): string return it.DataStoreName end
			)
		end)
	end
	return mock
end

return table.freeze(DataStore)

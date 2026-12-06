--!strict
-- Headless `MemoryStoreService` engine double (`HashMap`, `SortedMap`, `Queue`) with virtual TTLs, leases, and faults.

local DataStore = require("./datastore")
local serialize = require("./serialize")

local copy = serialize.cloneTree
local MemoryStore = {}
local DEFAULT_INVIS, DEFAULT_WAIT_CAP = 30, 300
local MAX_EXP, MAX_KEY, MAX_SORT, MAX_ITEM = 3888000, 128, 128, 32 * 1024

local function checkStr(where: string, v: any, limit: number, allowEmpty: boolean, utf8Req: boolean, what: string)
	if type(v) ~= "string" or (not allowEmpty and #v == 0) or #v > limit or (utf8Req and utf8.len(v) == nil) then
		error(
			`{where}: {what} must be a valid {if allowEmpty then "" else "non-empty "}UTF-8 string up to {limit} bytes`,
			0
		)
	end
end
local function checkExp(where: string, exp: any)
	if type(exp) ~= "number" or exp ~= exp or exp <= 0 or exp > MAX_EXP then
		error(`{where}: expiration must be a positive number in (0, {MAX_EXP}]`, 0)
	end
end
local function checkSort(where: string, sk: any)
	if sk == nil then return end
	if type(sk) == "number" then
		if sk ~= sk or math.abs(sk) == math.huge then error(`{where}: numeric sortKey must be finite`, 0) end
	elseif type(sk) == "string" then
		checkStr(where, sk, MAX_SORT, true, true, "string sortKey")
	else
		error(`{where}: sortKey must be nil, number, or string`, 0)
	end
end
local function checkVal(where: string, value: any): any
	if value == nil then error(`{where}: value cannot be nil`, 0) end
	return (serialize.datastore(value, { maxBytes = MAX_ITEM, label = "MemoryStore" }))
end
local function checkCount(where: string, c: any)
	if type(c) ~= "number" or c < 1 or c > 200 or c % 1 ~= 0 then
		error(`{where}: count must be an integer in 1..200`, 0)
	end
end
local function rank(v: any): number
	return if v == nil then 0 elseif type(v) == "number" then 1 elseif type(v) == "string" then 2 else 3
end
local function lessSort(a: any, b: any): boolean
	local ra, rb = rank(a), rank(b)
	return if ra ~= rb then ra < rb else a ~= b and a < b
end
local function lessEntry(a: any, b: any): boolean
	return if a.sortKey ~= b.sortKey then lessSort(a.sortKey, b.sortKey) else (a.key or "") < (b.key or "")
end
local function inBound(b: any, e: any, lo: boolean): boolean
	if b.key ~= nil then return if lo then lessEntry(b, e) else lessEntry(e, b) end
	if b.sortKey ~= nil then return if lo then lessSort(b.sortKey, e.sortKey) else lessSort(e.sortKey, b.sortKey) end
	return true
end
local function sortedKeys(t: { [string]: any }): { string }
	local out = {}
	for k in t do
		table.insert(out, k)
	end
	table.sort(out)
	return out
end
local function pruneMap(data: { [string]: any }, now: number, k: string?)
	if k ~= nil then
		if data[k] ~= nil and data[k].expiry <= now then data[k] = nil end
		return
	end
	for key, e in data do
		if e.expiry <= now then data[key] = nil end
	end
end
local function normSort(sorted: boolean, sk: any): any
	return if not sorted then nil elseif type(sk) == "number" and sk == 0 then 0 else sk
end

local function createMap(svc: any, name: string, sorted: boolean): any
	local cls = if sorted then "MemoryStoreSortedMap" else "MemoryStoreHashMap"
	checkStr(
		if sorted then "MemoryStoreService:GetSortedMap" else "MemoryStoreService:GetHashMap",
		name,
		128,
		false,
		false,
		"name"
	)
	local id = `{if sorted then "sorted" else "hash"}:{name}`
	if svc.maps[id] then return svc.maps[id] end
	local m: any = { data = {} }
	local function call(op: string, fn: (...any) -> ...any): (...any) -> ...any
		return function(...: any): ...any
			svc:touch(op, false)
			local res = table.pack(fn(...))
			svc:touch(op, true)
			return table.unpack(res, 1, res.n)
		end
	end
	m.prune = function(self: any, k: string?) pruneMap(self.data, svc.now, k) end
	m.evict = function(self: any, k: string?): string?
		self:prune()
		local tgt = k or sortedKeys(self.data)[1]
		if tgt == nil or self.data[tgt] == nil then return nil end
		self.data[tgt] = nil
		return tgt
	end
	m.entries = function(self: any): { any }
		self:prune()
		local out = {}
		for k, e in self.data do
			table.insert(out, { key = k, value = copy(e.value), sortKey = if sorted then e.sortKey else nil })
		end
		table.sort(out, lessEntry)
		return out
	end
	m.GetAsync = function(self: any, key: string): ...any
		checkStr(`{cls}:GetAsync`, key, MAX_KEY, false, true, "key")
		return call("GetAsync", function(): ...any
			self:prune(key)
			local e = self.data[key]
			if sorted then return if e then copy(e.value) else nil, if e then e.sortKey else nil end
			return if e then copy(e.value) else nil
		end)()
	end
	m.SetAsync = function(self: any, key: string, value: any, expiry: number, sortKey: any?): boolean
		local where = `{cls}:SetAsync`
		checkStr(where, key, MAX_KEY, false, true, "key")
		checkExp(where, expiry)
		if sorted then checkSort(where, sortKey) end
		local cloned = checkVal(where, value)
		return call("SetAsync", function(): boolean
			self:prune(key)
			local ov = self.data[key] ~= nil
			self.data[key] = { value = cloned, expiry = svc.now + expiry, sortKey = normSort(sorted, sortKey) }
			return ov
		end)()
	end
	m.RemoveAsync = function(self: any, key: string)
		checkStr(`{cls}:RemoveAsync`, key, MAX_KEY, false, true, "key")
		call("RemoveAsync", function() self.data[key] = nil end)()
	end
	m.UpdateAsync = function(self: any, key: string, fn: any, expiry: number): ...any
		local where = `{cls}:UpdateAsync`
		checkStr(where, key, MAX_KEY, false, true, "key")
		checkExp(where, expiry)
		return call("UpdateAsync", function(): ...any
			local function invoke(): (any, any)
				self:prune(key)
				local old = self.data[key]
				local ov = if old then copy(old.value) else nil
				if sorted then return DataStore.invokeNoYield(where, fn, ov, if old then old.sortKey else nil) end
				return (DataStore.invokeNoYield(where, fn, ov)), nil
			end
			local value, sortKey = invoke()
			local conflict: ((any, string) -> ())? = svc.conflict
			if conflict ~= nil then
				svc.conflict = nil
				conflict(self, key)
				value, sortKey = invoke()
			end
			if value == nil then
				if sorted then return nil, nil end
				return nil
			end
			if sorted then checkSort(where, sortKey) end
			local cloned, sk = checkVal(where, value), normSort(sorted, sortKey)
			self.data[key] = { value = cloned, expiry = svc.now + expiry, sortKey = sk }
			if sorted then return copy(cloned), sk end
			return copy(cloned)
		end)()
	end

	if not sorted then
		m.ListItemsAsync = function(self: any, count: number?): any
			local ps = if count ~= nil then count else 50
			checkCount("MemoryStoreHashMap:ListItemsAsync", ps)
			return call("ListItemsAsync", function(): any
				self:prune()
				local items: { { key: string, value: any } } = {}
				for k, e in self.data do
					table.insert(items, { key = k, value = copy(e.value) })
				end
				table.sort(items, function(a: any, b: any) return a.key < b.key end)
				return DataStore.makePages(items, ps, function()
					svc:touch("AdvanceToNextPageAsync", false)
					svc:touch("AdvanceToNextPageAsync", true)
				end)
			end)()
		end
	else
		m.GetRangeAsync = function(self: any, dir: any, count: number, lower: any?, upper: any?): { any }
			checkCount("MemoryStoreSortedMap:GetRangeAsync", count)
			if lower ~= nil and type(lower) ~= "table" then
				error("MemoryStoreSortedMap:GetRangeAsync: exclusiveLowerBound must be a table", 0)
			end
			if upper ~= nil and type(upper) ~= "table" then
				error("MemoryStoreSortedMap:GetRangeAsync: exclusiveUpperBound must be a table", 0)
			end
			return call("GetRangeAsync", function(): { any }
				local entries, result = self:entries(), {}
				local desc = dir == "Descending" or string.find(tostring(dir), "Descending", 1, true) ~= nil
				for i = 1, #entries do
					local e = entries[if desc then #entries - i + 1 else i]
					if (lower == nil or inBound(lower, e, true)) and (upper == nil or inBound(upper, e, false)) then
						table.insert(result, e)
						if #result == count then break end
					end
				end
				return result
			end)()
		end
		m.GetSizeAsync = call("GetSizeAsync", function(self: any): number
			self:prune()
			local n = 0
			for _ in self.data do
				n += 1
			end
			return n
		end)
	end
	svc.maps[id] = m
	return m
end

local function pruneQueue(q: any, now: number)
	local data, w = q.data, 1
	for r = 1, #data do
		local e = data[r]
		if e.expiry > now then
			if w ~= r then data[w] = e end
			w += 1
		end
	end
	for i = w, #data do
		data[i] = nil
	end
	for id, r in q.receipts or {} do
		if r.expires < now or (r.expires == now and not r.zeroTtl) then q.receipts[id] = nil end
	end
end

local function createQueue(svc: any, name: string, invisArg: number?, longPoll: ((number) -> ())?): any
	checkStr("MemoryStoreService:GetQueue", name, 128, false, false, "name")
	local invis = if invisArg ~= nil then invisArg else DEFAULT_INVIS
	if type(invis) ~= "number" or invis ~= invis or invis == math.huge or invis < 0 then
		error("MemoryStoreService:GetQueue: invisibilityTimeout must be a finite non-negative number", 0)
	end
	local st: any = svc.queues[name]
	if not st then
		st = { data = {}, receipts = {}, sequence = 0 }
		svc.queues[name] = st
	end
	local q: any = { data = st.data, receipts = st.receipts }
	q.prune = function(self: any) pruneQueue(self, svc.now) end
	q.AddAsync = function(self: any, value: any, expiry: number, priority: number?)
		checkExp("MemoryStoreQueue:AddAsync", expiry)
		if
			priority ~= nil and (type(priority) ~= "number" or priority ~= priority or math.abs(priority) == math.huge)
		then
			error("MemoryStoreQueue:AddAsync: priority must be a finite number", 0)
		end
		local cloned = checkVal("MemoryStoreQueue:AddAsync", value)
		svc:touch("AddAsync", false)
		self:prune()
		st.sequence += 1
		table.insert(self.data, {
			value = cloned,
			expiry = svc.now + expiry,
			visible = svc.now,
			priority = priority or 0,
			order = st.sequence,
		})
		svc:touch("AddAsync", true)
	end
	q.ReadAsync = function(self: any, count: number, allOrNothing: boolean?, waitTimeout: number?): ...any
		checkCount("MemoryStoreQueue:ReadAsync", count)
		local mustAll, wait =
			allOrNothing == true, if waitTimeout == nil or waitTimeout < 0 then DEFAULT_WAIT_CAP else waitTimeout
		svc:touch("ReadAsync", false)
		local function collect(): { any }
			self:prune()
			local avail: { any } = {}
			for _, e in self.data do
				if e.expiry > svc.now and e.visible <= svc.now then table.insert(avail, e) end
			end
			table.sort(
				avail,
				function(a: any, b: any)
					return if a.priority == b.priority then a.order < b.order else a.priority > b.priority
				end
			)
			return avail
		end
		local function short(a: { any }): boolean return #a == 0 or (mustAll and #a < count) end
		local avail = collect()
		if short(avail) then
			local deadline = svc.now + wait
			while short(avail) and svc.now < deadline do
				local before = svc.now
				if longPoll ~= nil then
					(longPoll :: (number) -> ())(math.min(1 / 60, deadline - before))
				else
					local nextVis: number? = nil
					for _, e in self.data do
						if
							e.expiry > before
							and e.visible > before
							and e.visible < e.expiry
							and (nextVis == nil or e.visible < nextVis)
						then
							nextVis = e.visible
						end
					end
					if nextVis ~= nil and nextVis <= deadline then
						svc:step(nextVis - before)
					else
						if waitTimeout ~= nil and waitTimeout > 0 then svc:step(deadline - before) end
						break
					end
				end
				avail = collect()
				if svc.now <= before then break end
			end
			if short(avail) then
				svc:touch("ReadAsync", true)
				return {}, nil
			end
		end
		local values, entries = {}, {}
		st.sequence += 1
		local id = `receipt:{st.sequence}`
		for i = 1, math.min(count, #avail) do
			local e = avail[i]
			e.visible, e.receipt = svc.now + invis, id
			table.insert(entries, e)
			table.insert(values, copy(e.value))
		end
		self.receipts[id] = { entries = entries, expires = svc.now + invis, zeroTtl = invis == 0 }
		svc:touch("ReadAsync", true)
		return values, id
	end
	q.RemoveAsync = function(self: any, id: string)
		svc:touch("RemoveAsync", false)
		local r = self.receipts[id]
		if r and (r.expires > svc.now or (r.zeroTtl and r.expires == svc.now)) then
			for _, e in r.entries do
				if e.receipt == id then e.expiry = svc.now end
			end
		end
		self.receipts[id] = nil
		self:prune()
		svc:touch("RemoveAsync", true)
	end
	q.GetSizeAsync = function(self: any, exclInvis: boolean?): number
		svc:touch("GetSizeAsync", false)
		self:prune()
		local n = 0
		for _, e in self.data do
			if e.expiry > svc.now and (not exclInvis or e.visible <= svc.now) then
				n += 1
			end
		end
		svc:touch("GetSizeAsync", true)
		return n
	end
	q.evict = function(self: any, idx: number?): boolean
		self:prune()
		if #self.data == 0 then return false end
		table.remove(self.data, math.clamp(idx or 1, 1, #self.data))
		return true
	end
	return q
end

function MemoryStore.new(clock: { now: number }?, options: { wait: ((number) -> ())? }?): any
	local s: any = { calls = {}, maps = {}, queues = {}, failures = {}, conflict = nil }
	local longPoll, src: any = if options ~= nil then options.wait else nil, clock
	if src == nil then
		s.now, src = 0, s
	else
		setmetatable(
			s :: any,
			{ __index = function(_: any, k: any): any return if k == "now" then src.now else nil end }
		)
	end
	s.step = function(_: any, sec: number)
		src.now += sec
	end
	s.fail = function(self: any, method: string, msg: string?, after: boolean?)
		table.insert(self.failures, { method = method, message = msg, after = after == true })
	end
	s.touch = function(self: any, method: string, after: boolean)
		if not after then self.calls[method] = (self.calls[method] or 0) + 1 end
		for i, f in self.failures do
			if f.method == method and f.after == after then
				table.remove(self.failures, i)
				error(f.message or `MemoryStore double: injected failure in {method}`, 0)
			end
		end
	end
	s.GetHashMap = function(self: any, name: string): any return createMap(self, name, false) end
	s.GetSortedMap = function(self: any, name: string): any return createMap(self, name, true) end
	s.GetQueue = function(self: any, name: string, invis: number?): any return createQueue(self, name, invis, longPoll) end
	s.stored = function(self: any): { values: number, bytes: number }
		local values, bytes = 0, 0
		local function add(v: any)
			values += 1
			bytes += if type(v) == "buffer" then buffer.len(v) elseif type(v) == "string" then #v else 0
		end
		for _, m in self.maps do
			m:prune()
			for _, e in m.data do
				add(e.value)
			end
		end
		for _, st in self.queues do
			for _, e in st.data do
				if e.expiry > src.now then add(e.value) end
			end
		end
		return { values = values, bytes = bytes }
	end
	s.evict = function(self: any, name: string?, key: string?, pickFn: (({ any }) -> any)?): string?
		if name ~= nil then
			local m = self.maps[`hash:{name}`] or self.maps[`sorted:{name}`] or self.maps[name]
			if m ~= nil then
				local v = m:evict(key)
				return if v ~= nil then `{name}/{v}` else nil
			end
			local q = self.queues[name]
			if q ~= nil then
				pruneQueue(q, self.now)
				if #q.data > 0 then
					table.remove(q.data, 1)
					return `queue:{name}`
				end
			end
			return nil
		end
		local cands: { any } = {}
		for _, id in sortedKeys(self.maps) do
			local m = self.maps[id]
			m:prune()
			local ks: { string } = if key ~= nil
				then (if m.data[key] ~= nil then { key } else {})
				else sortedKeys(m.data)
			for _, k in ks do
				table.insert(cands, { kind = "map", identity = id, map = m, key = k })
			end
		end
		if key == nil then
			for _, qn in sortedKeys(self.queues) do
				local st = self.queues[qn]
				pruneQueue(st, self.now)
				if #st.data > 0 then table.insert(cands, { kind = "queue", name = qn, storage = st }) end
			end
		end
		if #cands == 0 then return nil end
		local ch = if pickFn ~= nil then pickFn(cands) else cands[1]
		if ch.kind == "map" then
			ch.map.data[ch.key] = nil
			return `{ch.identity}/{ch.key}`
		end
		table.remove(ch.storage.data, 1)
		return `queue:{ch.name}`
	end
	s.flush = function(self: any)
		for _, m in self.maps do
			table.clear(m.data)
		end
		for _, st in self.queues do
			table.clear(st.data)
			table.clear(st.receipts)
		end
	end
	return s
end

return table.freeze(MemoryStore)

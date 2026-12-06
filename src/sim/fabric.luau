--!strict
-- Multi-peer VOPR cloud and remote fault fabric (DataStore, MemoryStore, Messaging, Http, Teleport, Marketplace, Remotes).

local DataStore = require("../engine/datastore")
local Datatypes = require("../engine/datatypes")
local EncodingService = require("../engine/encoding_service")
local MemoryStore = require("../engine/memorystore")
local Signal = require("../engine/signal")
local format = require("../core/format")
local serialize = require("../engine/serialize")
local util = require("../core/util")

local copy = DataStore.copy
local Fabric = {}
local HISTORY_DEPTH, UNRELIABLE_MAX_BYTES, RECEIPT_DEADLINE, CACHE_TTL = 4, 900, 30, 4
local REPLICATED_ROOTS = { "ReplicatedStorage", "Workspace", "Players" }

type QueueWaiter = { id: number, active: boolean, wake: () -> () }
type PendingCaller = { id: number, active: boolean, thread: thread, abortIfDead: () -> () }
type Subscription = { id: number, topic: string, server: any, callback: (any) -> (), disconnected: boolean }
type FifoItem = {
	fireAt: number,
	pktId: number,
	payload: { [number]: any, n: number },
	deliver: ({ [number]: any, n: number }) -> (),
}
type FifoQueue = { lastAt: number, items: { FifoItem } }

local function checkAlive(srv: any, op: string)
	if not srv.alive then error(`{op}: server '{srv.name}' has stopped`, 0) end
end
local function fault(w: any, srv: any, svc: string, m: string, key: string, when: string)
	local trig, msg = w:shouldFault(srv, svc, m, key, when)
	if trig then error(msg or `{m}: connection lost (injected {when})`, 0) end
end
local function chanceFault(w: any, rate: number?, tag: string): boolean
	return (rate or 0) > 0 and w.scheduler:chance(rate :: number, tag)
end
local function wakeCo(w: any, co: thread?, ...: any)
	if co ~= nil and coroutine.status(co) == "suspended" then w.scheduler:resume(co, ...) end
end
local function removeItem(list: { any }, target: any)
	local idx = table.find(list, target)
	if idx ~= nil then table.remove(list, idx) end
end
local function unpackV(p: { [number]: any, n: number }): ...any return table.unpack(p, 1, p.n) end
local function setSvc(srv: any, name: string, svc: any)
	srv[name], srv.host[name] = svc, svc
end

local function findClient(srv: any, target: any, reqConn: boolean?): any?
	if target == nil then return nil end
	local uid = if type(target) == "table" then target.UserId else nil
	for _, cli in srv.clients do
		if
			(not reqConn or (cli.connected and cli.server == srv))
			and (cli == target or cli.player == target or cli.userId == target or (uid ~= nil and cli.userId == uid))
		then
			return cli
		end
	end
	return nil
end

function Fabric.makeSignal(w: any, owner: any?, syncFire: boolean?, onErr: ((any) -> ())?, spawnEach: boolean?): any
	local s = w.scheduler
	return Signal.new({
		signalBehavior = if syncFire then "Immediate" else (w.signalBehavior or "Deferred"),
		onError = onErr,
		shouldPark = function(): boolean return s ~= nil and (s:running() or coroutine.running() == s.testThread) end,
		park = function(onPark: (co: thread) -> ()): ...any
			if s:running() then onPark(coroutine.running()) end
			return s:park()
		end,
		deferSignal = if not syncFire and s ~= nil
			then function(fn: (...any) -> (), ...: any) s:deferSignal(owner, fn, ...) end
			else nil,
		dispatch = if not syncFire
				and s ~= nil
				and owner ~= nil
			then (if spawnEach
				then function(fn: (...any) -> (), ...: any) s:spawn(owner, fn, ...) end
				else function(fn: (...any) -> (), ...: any) s:defer(owner, fn, ...) end)
			else nil,
		resume = if s ~= nil
			then function(wt: thread, ...: any)
				s:resume(wt, ...)
				if not s:running() then s:drain() end
			end
			else nil,
	})
end

local function serverCall(
	w: any,
	srv: any,
	svc: string,
	m: string,
	mut: boolean,
	fn: (boolean) -> ...any,
	onAfter: (() -> ())?
): ...any
	checkAlive(srv, m)
	local key = `{svc}.{m}`
	local gate = if w.gates ~= nil then w.gates[key] else nil
	if gate ~= nil then
		gate:enter()
		checkAlive(srv, m)
	end
	local delay = w:latency(svc)
	local late = mut and (w:shouldFault(srv, svc, m, key, "late")) or false
	local settled, entry: any = false, nil
	local function doneInflight()
		settled = true
		if entry == nil or not entry.active then return end
		entry.active = false
		w.pendingCloud = math.max(0, (w.pendingCloud or 0) - 1)
		removeItem(srv.inflightList, entry)
	end
	if mut then
		local caller = coroutine.running()
		entry = {
			id = srv._nextInflightId,
			active = true,
			mutates = true,
			service = svc,
			method = m,
			remainingDelay = math.max(0.05, delay),
			run = function(ack: boolean) return fn(ack) end,
			onCancel = function()
				if not settled then
					settled = true
					wakeCo(w, caller, false, `{m}: server '{srv.name}' stopped during request`)
				end
			end,
		}
		srv._nextInflightId, w.pendingCloud = srv._nextInflightId + 1, (w.pendingCloud or 0) + 1
		table.insert(srv.inflightList, entry)
		if delay > 0 then
			local timer = w.scheduler:after(delay, nil, function()
				if not settled then wakeCo(w, caller, true) end
			end)
			local ok, stopErr = coroutine.yield()
			w.scheduler:cancel(timer)
			if not ok then
				doneInflight()
				error(stopErr, 0)
			end
		end
	elseif delay > 0 then
		w:sleep(delay)
	end
	if not srv.alive then
		doneInflight()
		error(`{m}: server '{srv.name}' has stopped`, 0)
	end
	local okB, errB = pcall(fault :: (...any) -> ...any, w, srv, svc, m, key, "before")
	if not okB then
		doneInflight()
		error(errB, 0)
	end
	if late then
		doneInflight()
		w:detach(math.max(0.05, if delay > 0 then delay * 2 else 0.25), function() pcall(fn, false) end)
		error(`{m}: request timed out (simulated late write)`, 0)
	end
	doneInflight()
	local okRun, res = pcall(function() return table.pack(fn(true)) end)
	if not okRun then error(res, 0) end
	local okA, errA = pcall(fault :: (...any) -> ...any, w, srv, svc, m, key, "after")
	if not okA then
		if onAfter ~= nil then onAfter() end
		error(errA, 0)
	end
	return unpackV(res)
end

local function fwd(w: any, srv: any, svc: string, raw: any, m: string, mut: boolean, pre: ((string) -> ())?)
	return function(_s: any, ...: any): ...any
		local args = table.pack(...)
		return serverCall(w, srv, svc, m, mut, function()
			if pre ~= nil then pre(m) end
			return raw[m](raw, unpackV(args))
		end)
	end
end

local function wrapRetransform(w: any, tag: string, fn: (...any) -> ...any, two: boolean): (...any) -> ...any
	local retry, ran = chanceFault(w, w.faults.retransform, tag), false
	return function(a: any, b: any): ...any
		if retry and not ran then
			ran = true
			if two then
				fn(copy(a), copy(b))
			else
				fn(copy(a))
			end
		end
		if two then return fn(copy(a), copy(b)) end
		return fn(copy(a)), nil
	end
end

-- Backing stores & HttpService ---------------------------------------------------------------------------------------

function Fabric.newBacking(w: any): any
	local backing: any = {
		history = {},
		queueWaiters = {} :: { [string]: { QueueWaiter } },
		queueWakeTimers = {} :: { [string]: thread },
		nextWaiterId = 1,
		datastore = DataStore.new({ clock = function() return w:unix() end, budget = w.datastoreBudget }),
		memorystore = MemoryStore.new(w.scheduler),
	}
	local bus: any = { nextSubId = 1, nextMsgId = 1, subscriptions = {} :: { Subscription }, queue = {} :: { any } }
	function bus.deliver(msg: any)
		if msg.delivered then return end
		msg.delivered = true
		removeItem(bus.queue, msg)
		for _, sub in table.clone(bus.subscriptions) :: { any } do
			if
				not sub.disconnected
				and sub.server.alive
				and sub.topic == msg.topic
				and not w:isPartitioned(msg.origin, sub.server)
			then
				local payload = { Data = copy(msg.data), Sent = msg.sent }
				sub.server:spawn(function()
					if not sub.disconnected and sub.server.alive then sub.callback(payload) end
				end)
			end
		end
	end
	function bus.drain()
		while #bus.queue > 0 do
			local m = table.remove(bus.queue, 1)
			if m ~= nil then bus.deliver(m) end
		end
	end
	backing.messaging = bus
	function backing.notifyQueue(qName: string)
		local waiters: { QueueWaiter }? = backing.queueWaiters[qName]
		if waiters ~= nil then
			for _, wt in table.clone(waiters) do
				if wt.active then wt.wake() end
			end
		end
	end
	return backing
end

local function attachHttpHelpers(t: any)
	local function req(self: any, name: string, opts: any): string
		local r = self:RequestAsync(opts)
		if not r.Success then error(`HttpService:{name} failed ({r.StatusCode} {r.StatusMessage})`, 0) end
		return r.Body
	end
	t.GetAsync = function(self: any, url: string, _nc: boolean?, h: any?)
		return req(self, "GetAsync", { Url = url, Method = "GET", Headers = h })
	end
	t.PostAsync = function(self: any, url: string, data: string, _ct: any?, _cp: boolean?, h: any?)
		return req(self, "PostAsync", { Url = url, Method = "POST", Body = data, Headers = h })
	end
end

function Fabric.newHttpService(w: any): any
	local seq, handlers, requests = 0, {} :: { { match: any, fn: (any) -> any } }, {} :: { any }
	local http: any = {
		HttpEnabled = true,
		_requests = requests,
		JSONEncode = function(_s: any, v: any) return format.json(v) end,
		JSONDecode = function(_s: any, t: string) return format.jsonDecode(t) end,
		UrlEncode = function(_s: any, s: string)
			return (
				string.gsub(
					tostring(s),
					"([^%w%-_%.~])",
					function(ch: string) return string.format("%%%02X", string.byte(ch)) end
				)
			)
		end,
		mock = function(_s: any, matcher: any, fn: (any) -> any) table.insert(handlers, { match = matcher, fn = fn }) end,
		RequestAsync = function(self: any, opts: any) return self:dispatch(opts) end,
	}
	function http.GenerateGUID(_s: any, wrap: boolean?): string
		seq += 1
		local r = w.rng
		local a, b = r:int(0, 0xFFFFFFFF), r:int(0, 0xFFFFFFFF)
		local c, d =
			bit32.bor(bit32.band(r:int(0, 0xFFFFFFFF), 0x0FFF), 0x4000),
			bit32.bor(bit32.band(r:int(0, 0xFFFFFFFF), 0x3FFF), 0x8000)
		local g = string.format(
			"%08x-%04x-%04x-%04x-%08x%04x",
			a,
			bit32.rshift(b, 16),
			c,
			d,
			bit32.band(b, 0xFFFF),
			seq % 0x10000
		)
		return if wrap == false then g else `\{{g}\}`
	end
	function http.dispatch(_s: any, req: any): any
		table.insert(requests, util.copy(req))
		local url = tostring(req.Url or "")
		for i = #handlers, 1, -1 do
			local h = handlers[i]
			local ok = if type(h.match) == "string"
				then string.find(url, h.match, 1, true) ~= nil
				elseif type(h.match) == "function" then (h.match :: (any) -> boolean)(req)
				else true
			if ok then
				local resp = h.fn(util.copy(req))
				if type(resp) == "string" then
					return { Success = true, StatusCode = 200, StatusMessage = "OK", Headers = {}, Body = resp }
				end
				local st = resp.StatusCode or 200
				return {
					Success = if resp.Success ~= nil then resp.Success else (st >= 200 and st < 300),
					StatusCode = st,
					StatusMessage = resp.StatusMessage or (if st == 200 then "OK" else "Error"),
					Headers = util.copy(resp.Headers or {}),
					Body = tostring(resp.Body or ""),
				}
			end
		end
		return { Success = false, StatusCode = 404, StatusMessage = "Not Found", Headers = {}, Body = "" }
	end
	attachHttpHelpers(http)
	return http
end

function Fabric.attachHttp(w: any, srv: any)
	local shared = w.http
	local svc: any = setmetatable({
		RequestAsync = function(_s: any, opts: any)
			return serverCall(w, srv, "HttpService", "RequestAsync", true, function() return shared:dispatch(opts) end)
		end,
	}, { __index = shared })
	attachHttpHelpers(svc)
	setSvc(srv, "HttpService", svc)
end

-- DataStoreService ---------------------------------------------------------------------------------------------------

local function wrapStore(w: any, srv: any, raw: any, ordered: boolean, budget: any): any
	local cache: { [string]: { value: any, info: any, expires: number } }, store: any = {}, {}
	local function charge(m: string)
		local rt = (if ordered then DataStore.REQUEST_TYPES.ordered else DataStore.REQUEST_TYPES.standard)[m]
		if rt == nil then return end
		local ex = budget:charge(rt)
		if ex ~= nil then error(`DataStore request was throttled ({ex} budget exhausted)`, 0) end
		if chanceFault(w, w.faults.budget, "DataStore.budget") then
			error(`DataStore request was throttled (simulated budget fault on {m})`, 0)
		end
	end
	local function setC(key: string, val: any, info: any)
		cache[key] = { value = copy(val), info = copy(info), expires = srv:now() + CACHE_TTL }
	end
	local function mut(key: string, m: string, fn: (boolean) -> ...any): ...any
		return serverCall(w, srv, "DataStore", m, true, function(ack: boolean)
			charge(m)
			return fn(ack)
		end, function() cache[key] = nil end)
	end
	function store.GetAsync(_s: any, key: string, opts: any?): (any, any)
		local useC = type(opts) ~= "table" or opts.UseCache ~= false
		return serverCall(w, srv, "DataStore", "GetAsync", false, function()
			if useC and cache[key] ~= nil and cache[key].expires > srv:now() then
				return copy(cache[key].value), copy(cache[key].info)
			end
			charge("GetAsync")
			local val, info = raw:GetAsync(key, opts)
			if useC then setC(key, val, info) end
			return copy(val), copy(info)
		end)
	end
	function store.SetAsync(_s: any, key: string, val: any, uids: any?, opts: any?): any
		local sv, su = copy(val), copy(uids)
		return mut(key, "SetAsync", function(ack)
			local ver = raw:SetAsync(key, sv, su, opts)
			if ack and srv.alive then
				local _, info = raw:GetAsync(key, { UseCache = false })
				setC(key, sv, info)
			end
			return ver
		end)
	end
	function store.IncrementAsync(_s: any, key: string, delta: number?, uids: any?, opts: any?): (any, any)
		local su = copy(uids)
		return mut(key, "IncrementAsync", function(ack)
			local nv, info = raw:IncrementAsync(key, delta, su, opts)
			if ack and srv.alive then setC(key, nv, info) end
			return copy(nv), copy(info)
		end)
	end
	function store.RemoveAsync(_s: any, key: string): (any, any)
		return mut(key, "RemoveAsync", function(ack)
			local prev, info = raw:RemoveAsync(key)
			if ack and srv.alive then setC(key, nil, nil) end
			return copy(prev), copy(info)
		end)
	end
	function store.UpdateAsync(_s: any, key: string, fn: (any, any) -> (any, any?, any?)): (any, any)
		checkAlive(srv, "UpdateAsync")
		return mut(key, "UpdateAsync", function(ack)
			local val, info = raw:UpdateAsync(key, wrapRetransform(w, "DataStore.retransform", fn, true))
			if ack and srv.alive and info ~= nil then setC(key, val, info) end
			return copy(val), copy(info)
		end)
	end
	local extra: { { any } } = if ordered
		then { { "GetSortedAsync", false } }
		else {
			{ "ListKeysAsync", false },
			{ "ListVersionsAsync", false },
			{ "GetVersionAsync", false },
			{ "RemoveVersionAsync", true },
		}
	for _, spec in extra do
		store[spec[1]] = fwd(w, srv, "DataStore", raw, spec[1], spec[2], charge)
	end
	return store
end

function Fabric.attachDataStore(w: any, srv: any)
	local backing, stores = w.backing.datastore, {} :: { [string]: any }
	local budget = DataStore.budget(function() return srv:now() end, w.datastoreBudget)
	local function getStore(id: string, rawFn: () -> any, ord: boolean): any
		stores[id] = stores[id] or wrapStore(w, srv, rawFn(), ord, budget)
		return stores[id]
	end
	setSvc(srv, "DataStoreService", {
		_budget = budget,
		GetGlobalDataStore = function(self: any) return self:GetDataStore("_global", "global") end,
		GetRequestBudgetForRequestType = function(_s: any, rt: any) return budget:remaining(rt) or DataStore.UNMODELLED end,
		ListDataStoresAsync = fwd(w, srv, "DataStore", backing, "ListDataStoresAsync", false),
		GetDataStore = function(_s: any, name: string, scope: string?, opts: any?): any
			local allS = type(opts) == "table" and opts.AllScopes == true
			if allS and scope ~= nil and scope ~= "" then
				error("GetDataStore: scope must be empty when AllScopes is true", 0)
			end
			local sc = if allS then scope else (scope or "global")
			return getStore(
				if allS then `all:{name}` else `std:{name}:{sc}`,
				function() return backing:GetDataStore(name, sc, opts) end,
				false
			)
		end,
		GetOrderedDataStore = function(_s: any, name: string, scope: string?): any
			local sc = scope or "global"
			return getStore(`ord:{name}:{sc}`, function() return backing:GetOrderedDataStore(name, sc) end, true)
		end,
	})
end

-- MemoryStoreService & MessagingService ------------------------------------------------------------------------------

local function cloneEntries(entries: { any }): { any }
	local out = table.create(#entries)
	for i, e in entries do
		out[i] = { key = e.key, value = copy(e.value), sortKey = copy(e.sortKey) }
	end
	return out
end
local function pushRing(ring: { any }, item: any)
	table.insert(ring, item)
	while #ring > HISTORY_DEPTH do
		table.remove(ring, 1)
	end
end
local function pickStale(w: any, ring: { any }?, tag: string): any?
	if ring == nil or #ring <= 1 then return nil end
	local hist = table.move(ring, 1, #ring - 1, 1, table.create(#ring - 1))
	return if w.mode == "random" then w.scheduler:pick(hist, tag) else hist[#hist]
end

local function wrapMap(w: any, srv: any, history: any, mapId: string, rawMap: any, sorted: boolean): any
	local function recHist(key: string, val: any, sk: any)
		local b = history[mapId] or { keys = {}, _all = {} }
		history[mapId] = b
		b.keys[key] = b.keys[key] or {}
		pushRing(b.keys[key], { value = copy(val), sortKey = sk })
		pushRing(b._all, cloneEntries(rawMap:entries()))
	end
	local function maybeEvict()
		if chanceFault(w, w.faults.evict, "MemoryStore.evict") then rawMap:evict() end
	end
	local map: any = { GetSizeAsync = fwd(w, srv, "MemoryStore", rawMap, "GetSizeAsync", false) }
	function map.GetAsync(_s: any, key: string): ...any
		return serverCall(w, srv, "MemoryStore", "GetAsync", false, function()
			maybeEvict()
			if w:shouldFault(srv, "MemoryStore", "GetAsync", "MemoryStore.GetAsync", "stale") then
				local b = history[mapId]
				local h = pickStale(w, if b then b.keys[key] else nil, "MemoryStore.staleEntry")
				if h ~= nil then return copy(h.value), if sorted then copy(h.sortKey) else nil end
			end
			if sorted then
				local val, sk = rawMap:GetAsync(key)
				return copy(val), copy(sk)
			end
			return copy(rawMap:GetAsync(key))
		end)
	end
	function map.SetAsync(_s: any, key: string, val: any, exp: number, sk: any?): boolean
		local sv, ssk = copy(val), if sorted then copy(sk) else nil
		return serverCall(w, srv, "MemoryStore", "SetAsync", true, function()
			local ok = rawMap:SetAsync(key, sv, exp, ssk)
			recHist(key, sv, ssk)
			return ok
		end)
	end
	function map.RemoveAsync(_s: any, key: string)
		serverCall(w, srv, "MemoryStore", "RemoveAsync", true, function()
			rawMap:RemoveAsync(key)
			recHist(key, nil, nil)
		end)
	end
	function map.UpdateAsync(_s: any, key: string, fn: (any, any?) -> (any, any?), exp: number): ...any
		return serverCall(w, srv, "MemoryStore", "UpdateAsync", true, function()
			local val, sk = rawMap:UpdateAsync(key, wrapRetransform(w, "MemoryStore.retransform", fn, sorted), exp)
			if val ~= nil then recHist(key, val, sk) end
			if sorted then return copy(val), copy(sk) end
			return copy(val)
		end)
	end
	if sorted then
		function map.GetRangeAsync(_s: any, dir: any, count: number, lo: any?, hi: any?): { any }
			return serverCall(w, srv, "MemoryStore", "GetRangeAsync", false, function()
				maybeEvict()
				if w:shouldFault(srv, "MemoryStore", "GetRangeAsync", "MemoryStore.GetRangeAsync", "stale") then
					local b = history[mapId]
					local snap = pickStale(w, if b then b._all else nil, "MemoryStore.staleRange")
					if snap ~= nil then
						local desc, out =
							dir == "Descending" or string.find(tostring(dir), "Descending", 1, true) ~= nil, {}
						for i = 1, math.min(#snap, count) do
							local e = snap[if desc then #snap - i + 1 else i]
							out[i] = { key = e.key, value = copy(e.value), sortKey = copy(e.sortKey) }
						end
						return out
					end
				end
				return cloneEntries(rawMap:GetRangeAsync(dir, count, lo, hi))
			end)
		end
	else
		map.ListItemsAsync = fwd(w, srv, "MemoryStore", rawMap, "ListItemsAsync", false)
	end
	return map
end

local function wrapQueue(w: any, srv: any, backing: any, qName: string, invTimeout: number?): any
	local rawQ = backing.memorystore:GetQueue(qName, if invTimeout ~= nil then invTimeout else 30)
	local function cancelWake()
		local existing = backing.queueWakeTimers[qName]
		if existing ~= nil then
			backing.queueWakeTimers[qName] = nil
			if existing ~= coroutine.running() then w.scheduler:cancel(existing) end
		end
	end
	local function schedWake()
		cancelWake()
		local waiters: { QueueWaiter }? = backing.queueWaiters[qName]
		if waiters == nil or #waiters == 0 then return end
		local now, earliest = w:now(), nil :: number?
		for _, e in rawQ.data do
			if
				e.expiry > now
				and e.visible > now
				and e.expiry > e.visible
				and (earliest == nil or e.visible < earliest)
			then
				earliest = e.visible
			end
		end
		if earliest ~= nil then
			local handle: thread
			handle = w.scheduler:after(math.max(0, earliest - now), nil, function()
				if backing.queueWakeTimers[qName] == handle then backing.queueWakeTimers[qName] = nil end
				backing.notifyQueue(qName)
			end)
			backing.queueWakeTimers[qName] = handle
		end
	end
	return {
		RemoveAsync = function(_s: any, id: string)
			serverCall(w, srv, "MemoryStore", "RemoveAsync", true, function()
				rawQ:RemoveAsync(id)
				schedWake()
			end)
		end,
		GetSizeAsync = function(): number
			return serverCall(w, srv, "MemoryStore", "GetSizeAsync", false, function()
				rawQ:prune()
				return #rawQ.data
			end)
		end,
		AddAsync = function(_s: any, val: any, exp: number, prio: number?)
			local sv = copy(val)
			serverCall(w, srv, "MemoryStore", "AddAsync", true, function()
				rawQ:AddAsync(sv, exp, prio)
				backing.notifyQueue(qName)
			end)
		end,
		ReadAsync = function(_s: any, count: number, allOrNothing: boolean?, waitTimeout: number?): ({ any }, string?)
			checkAlive(srv, "ReadAsync")
			local deadline = w:now() + (if waitTimeout == nil or waitTimeout < 0 then 300 else waitTimeout)
			while true do
				checkAlive(srv, "ReadAsync")
				rawQ:prune()
				local now, vis = w:now(), 0
				for _, e in rawQ.data do
					if e.expiry > now and e.visible <= now then
						vis += 1
					end
				end
				if (vis > 0 and (not allOrNothing or vis >= count)) or now >= deadline then
					return serverCall(w, srv, "MemoryStore", "ReadAsync", true, function()
						local items, rId = rawQ:ReadAsync(count, allOrNothing == true, 0)
						if rId ~= nil then schedWake() end
						return copy(items), rId
					end)
				end
				local caller, list = coroutine.running(), backing.queueWaiters[qName] or {}
				backing.queueWaiters[qName] = list
				local wt: QueueWaiter = { id = backing.nextWaiterId, active = true, wake = function() end }
				backing.nextWaiterId += 1
				local timer: thread? = nil
				local function drop()
					if not wt.active then return end
					wt.active = false
					if timer ~= nil then
						local t = timer
						timer = nil
						if t ~= coroutine.running() then w.scheduler:cancel(t) end
					end
					removeItem(list, wt)
					if #list == 0 then cancelWake() end
				end
				local function finish(ok: boolean, err: string?)
					if wt.active then
						drop()
						wakeCo(w, caller, ok, err)
					end
				end
				wt.wake = function() finish(true) end
				local ce = {
					id = srv._nextInflightId,
					active = true,
					mutates = false,
					onCancel = function() finish(false, `ReadAsync: server '{srv.name}' has stopped`) end,
				}
				srv._nextInflightId += 1
				table.insert(srv.inflightList, ce)
				table.insert(list, wt)
				schedWake()
				timer = w.scheduler:after(math.max(0, deadline - w:now()), nil, wt.wake)
				local ok, err = coroutine.yield()
				ce.active = false
				removeItem(srv.inflightList, ce)
				drop()
				if not ok then error(err, 0) end
			end
		end,
	}
end

function Fabric.attachMemoryStore(w: any, srv: any)
	local b = w.backing
	setSvc(srv, "MemoryStoreService", {
		GetSortedMap = function(_s: any, name: string)
			return wrapMap(w, srv, b.history, `sorted:{name}`, b.memorystore:GetSortedMap(name), true)
		end,
		GetHashMap = function(_s: any, name: string)
			return wrapMap(w, srv, b.history, `hash:{name}`, b.memorystore:GetHashMap(name), false)
		end,
		GetQueue = function(_s: any, name: string, inv: number?) return wrapQueue(w, srv, b, name, inv) end,
	})
end

function Fabric.attachMessaging(w: any, srv: any)
	local bus = w.backing.messaging
	setSvc(srv, "MessagingService", {
		_pump = function() bus.drain() end,
		SubscribeAsync = function(_s: any, topic: string, cb: (any) -> ()): any
			return serverCall(w, srv, "MessagingService", "SubscribeAsync", false, function()
				local sub: Subscription =
					{ id = bus.nextSubId, server = srv, topic = topic, callback = cb, disconnected = false }
				bus.nextSubId += 1
				table.insert(bus.subscriptions, sub)
				return {
					Connected = true,
					Disconnect = function(c: any)
						c.Connected, sub.disconnected = false, true
					end,
				}
			end)
		end,
		PublishAsync = function(_s: any, topic: string, message: any)
			local snap = copy(message)
			serverCall(w, srv, "MessagingService", "PublishAsync", true, function()
				if chanceFault(w, w.faults.drop, "MessagingService.drop") then
					return w:trace(`messagingDrop {topic} from {srv.name}`)
				end
				local copies = if chanceFault(w, w.faults.duplicate, "MessagingService.duplicate") then 2 else 1
				for idx = 1, copies do
					local msg = {
						id = bus.nextMsgId,
						topic = topic,
						data = copy(snap),
						sent = srv:now(),
						origin = srv,
						delivered = false,
					}
					bus.nextMsgId += 1
					table.insert(bus.queue, msg)
					w.scheduler:after(
						math.max(0, w:latency("delivery") + (idx - 1) * 0.005),
						nil,
						function() bus.deliver(msg) end
					)
				end
			end)
		end,
	})
end

-- Cross-Peer Instance Translation & VOPR Remote Packet Pipeline ------------------------------------------------------

local function replicatedChain(inst: any, srvEnv: any): (string?, { any }?)
	if inst == nil or rawget(inst, "_destroyed") then return nil, nil end
	local chain: { any }, cur: any = {}, inst
	while cur ~= nil do
		for _, rName in REPLICATED_ROOTS do
			if cur == srvEnv[rName] then return rName, chain end
		end
		table.insert(chain, cur)
		cur = rawget(cur, "_parent")
	end
	return nil, nil
end

local function makeInstanceMapper(srv: any, cli: any?, s2c: boolean): (any) -> any
	local srvEnv: any, cliEnv: any = rawget(srv, "_env"), if cli ~= nil then rawget(cli, "_env") else nil
	if not s2c then
		return function(inst: any): any
			if cliEnv ~= nil and cliEnv._sourceOf ~= nil then
				local src: any = cliEnv._sourceOf[inst]
				return if src ~= nil and (srvEnv == nil or (replicatedChain(src, srvEnv)) ~= nil) then src else nil
			end
			return if cliEnv == nil and srvEnv == nil then inst else nil
		end
	end
	return function(inst: any): any
		if srvEnv ~= nil and cliEnv ~= nil and cliEnv._mirrorOf ~= nil then
			local rootName, chain = replicatedChain(inst, srvEnv)
			if rootName == nil or chain == nil then return nil end
			local existing = cliEnv._mirrorOf[inst]
			if existing ~= nil and not rawget(existing, "_destroyed") then return existing end
			local node: any = cliEnv[rootName]
			for i = #chain, 1, -1 do
				node = node:FindFirstChild(chain[i].Name)
				if node == nil then return nil end
			end
			return node
		end
		return if srvEnv == nil and cliEnv == nil then inst else nil
	end
end

local function serializeTuple(w: any, mapper: (any) -> any, ...: any): { [number]: any, n: number }
	local n = select("#", ...)
	local out: { [number]: any, n: number } = { n = n }
	if n == 0 then return out end
	local opts = { allowInstances = true, mapInstance = mapper, strict = w ~= nil and w.strictRemotes == true }
	for i = 1, n do
		out[i] = serialize.remote(select(i, ...), opts :: any)
	end
	return out
end

local function remoteTransit(w: any): (number, boolean)
	local s, range = w.scheduler, w.faults.remoteLatencyRange
	local fixed = if w.fixed ~= nil then (w.fixed.Remote or w.fixed.remote or w.fixed.remotes) else nil
	local delay = if type(fixed) == "number"
		then fixed
		elseif type(range) == "table" and #range >= 2 then (function()
			local lo = tonumber(range[1]) or 0
			local hi = math.max(lo, tonumber(range[2]) or lo)
			return if hi <= 0
				then 0
				elseif hi == lo then lo
				else lo + (hi - lo) * ((s:choose(11, "remote.latency") - 1) / 10)
		end)()
		else w:latency("remotes")
	return delay, chanceFault(w, w.faults.remoteReorderRate, "remote.reorder")
end

local function dropPkt(w: any, un: boolean): boolean
	return chanceFault(w, w.faults.remoteDropRate, "remote.drop")
		or (un and chanceFault(w, w.faults.drop, "remotes.unreliableDrop"))
end

local function recRemErr(w: any, peer: string, remote: string, err: any)
	local text = format.errorText(err)
	table.insert(w.remoteErrors, { peer = peer, remote = remote, err = text, time = w:now() })
	w:trace(`remoteError {remote} ({peer}): {text}`)
end

local function resolveSrvPlayer(srv: any, cli: any): any
	local srvEnv: any = rawget(srv, "_env")
	if srvEnv ~= nil and srvEnv.Players ~= nil then
		for _, ch in srvEnv.Players:GetChildren() do
			if ch.ClassName == "Player" and ch.UserId == cli.userId then return ch end
		end
	end
	return cli.player
end

local function enqueuePkt(w: any, info: any): number
	local pktId = (w._nextRemotePacketId or 0) + 1
	w.pendingRemotes, w._nextRemotePacketId, w._inflightRemotes =
		(w.pendingRemotes or 0) + 1, pktId, w._inflightRemotes or {}
	w._inflightRemotes[pktId] = info
	return pktId
end
local function clearPkt(w: any, pktId: number)
	w.pendingRemotes = math.max(0, (w.pendingRemotes or 0) - 1)
	if w._inflightRemotes ~= nil then w._inflightRemotes[pktId] = nil end
end

local function invokeRpc(
	w: any,
	srv: any,
	pending: { PendingCaller },
	rpc: any,
	fromSrv: boolean,
	cli: any,
	...: any
): ...any
	local name = rpc.name
	local function alive(): (boolean, boolean)
		local cOk = cli.connected == true and cli.server == srv
		return if fromSrv then srv.alive == true else cOk, if fromSrv then cOk else (srv.alive == true and cOk)
	end
	local sOk, rOk = alive()
	if not sOk then error(`RemoteFunction '{name}': sender disconnected`, 0) end
	local reqPacked = serializeTuple(w, makeInstanceMapper(srv, cli, fromSrv), ...)
	if dropPkt(w, false) or not rOk then error(`RemoteFunction '{name}': connection lost`, 0) end
	local resMapper, caller, done, replyOk, replyData: any =
		makeInstanceMapper(srv, cli, not fromSrv), coroutine.running(), false, false, nil
	local parkedWt: thread?, parkedList: { thread }? = nil, nil
	local pktId = enqueuePkt(w, { kind = "rpc_req", remote = name, payload = reqPacked })
	local rec: PendingCaller = { id = pktId, active = true, thread = caller, abortIfDead = function() end }
	local function rmCaller()
		if not rec.active then return end
		rec.active = false
		clearPkt(w, pktId)
		removeItem(pending, rec)
	end
	local function failCaller(msg: string)
		if not rec.active then return end
		done, replyOk, replyData = true, false, msg
		local wt, wl = parkedWt, parkedList
		parkedWt, parkedList = nil, nil
		rmCaller()
		if wt ~= nil then
			if wl ~= nil then removeItem(wl, wt) end
			wakeCo(w, wt)
		end
		wakeCo(w, caller)
	end
	rec.abortIfDead = function()
		local a, b = alive()
		if rec.active and not (a and b) then failCaller(`RemoteFunction '{name}': peer disconnected`) end
	end
	table.insert(pending, rec)
	w.scheduler:after(math.max(0, (remoteTransit(w))), nil, function()
		local a, b = alive()
		if not rec.active or not a or not b then return failCaller(`RemoteFunction '{name}': peer disconnected`) end
		if w._inflightRemotes ~= nil then
			w._inflightRemotes[pktId] = { kind = "rpc_exec", remote = name, payload = reqPacked }
		end
		(if fromSrv then cli else srv):spawn(function()
			local function getFn() return if fromSrv then rpc.clientHandlers[cli.id] else rpc.OnServerInvoke end
			local fn = getFn()
			while fn == nil do
				local sa, ra = alive()
				if not rec.active or not sa or not ra then
					return failCaller(`RemoteFunction '{name}': peer disconnected`)
				end
				local wt = coroutine.running()
				if fromSrv then rpc.clientWaiters[cli.id] = rpc.clientWaiters[cli.id] or {} end
				local wl: { thread } = if fromSrv then rpc.clientWaiters[cli.id] else rpc.serverWaiters
				parkedWt, parkedList = wt, wl
				table.insert(wl, wt)
				coroutine.yield()
				parkedWt, parkedList, fn = nil, nil, getFn()
			end
			local okC, res: any = pcall(function()
				if not fromSrv then return table.pack(fn(resolveSrvPlayer(srv, cli), unpackV(reqPacked))) end
				return table.pack(fn(unpackV(reqPacked)))
			end)
			if okC then
				okC, res = pcall(serializeTuple, w, resMapper, unpackV(res))
			end
			if w._inflightRemotes ~= nil and rec.active then
				w._inflightRemotes[pktId] =
					{ kind = "rpc_res", remote = name, ok = okC, payload = if okC then res else format.errorText(res) }
			end
			w.scheduler:after(math.max(0, (remoteTransit(w))), nil, function()
				if not rec.active then return end
				local sa, ra = alive()
				if not sa or not ra or dropPkt(w, false) then
					failCaller(`RemoteFunction '{name}': connection lost before reply`)
				elseif not okC then
					failCaller(format.errorText(res))
				else
					done, replyOk, replyData = true, true, res
					rmCaller()
					wakeCo(w, caller)
				end
			end)
		end)
	end)
	while not done do
		coroutine.yield()
	end
	rmCaller()
	if not replyOk then error(replyData, 0) end
	return unpackV(replyData)
end

function Fabric.attachRemotes(w: any, srv: any): any
	if srv._net ~= nil then return srv._net end
	local events: { [string]: any }, rpcs: { [string]: any }, pending: { PendingCaller }, fifos: { [string]: FifoQueue } =
		{}, {}, {}, {}
	local function mkSig(owner: any, rName: string): any
		return Fabric.makeSignal(w, owner, false, function(err: any) recRemErr(w, owner.name or "?", rName, err) end)
	end
	local function sendEvent(ev: any, target: any, s2c: boolean, rawArgs: { [number]: any, n: number })
		if not srv.alive or target == nil or not target.connected or target.server ~= srv then return end
		local mapper = makeInstanceMapper(srv, target, s2c)
		local first = serializeTuple(w, mapper, unpackV(rawArgs))
		if ev.unreliable and serialize.estimateRemoteBytes(first) > UNRELIABLE_MAX_BYTES then
			return w:trace(`remoteOversizeDrop {ev.name}`)
		end
		if dropPkt(w, ev.unreliable) then return w:trace(`remoteDrop {ev.name}`) end
		local route = if s2c then `{srv.name}->{target.name}` else `{target.name}->{srv.name}`
		local function deliver(packed: { [number]: any, n: number })
			if not srv.alive or not target.connected or target.server ~= srv then return end
			local peer, pArg = if s2c then target else srv, if s2c then nil else resolveSrvPlayer(srv, target)
			peer:spawn(function()
				local ok, err = pcall(function()
					if s2c then
						ev.clientSignal(target):Fire(unpackV(packed))
					else
						ev.OnServerEvent:Fire(pArg, unpackV(packed))
					end
				end)
				if not ok then recRemErr(w, peer.name, ev.name, err) end
			end)
		end
		local copies = if chanceFault(w, w.faults.remoteDuplicateRate, "remote.duplicate") then 2 else 1
		local delay, reordered = remoteTransit(w)
		local now, q: FifoQueue = w:now(), fifos[route] or { lastAt = 0, items = {} }
		fifos[route] = q
		if delay <= 0 and not reordered and (ev.unreliable or #q.items == 0) then
			deliver(first)
			if copies > 1 then deliver(serializeTuple(w, mapper, unpackV(rawArgs))) end
			return
		end
		local targetAt = if reordered
			then math.max(now + delay, q.lastAt) + 0.03
			elseif not ev.unreliable then math.max(now + delay, q.lastAt)
			else now + delay
		if not reordered and not ev.unreliable then q.lastAt = targetAt end
		for i = 1, copies do
			local payload, fireAt =
				if i == 1 then first else serializeTuple(w, mapper, unpackV(rawArgs)), targetAt + (i - 1) * 0.005
			local pktId = enqueuePkt(w, {
				kind = "event",
				dir = if s2c then "s->c" else "c->s",
				remote = ev.name,
				route = route,
				unreliable = ev.unreliable,
				payload = payload,
			})
			if not ev.unreliable and not reordered then
				table.insert(q.items, { fireAt = fireAt, pktId = pktId, payload = payload, deliver = deliver })
				w.scheduler:after(math.max(0, fireAt - now), nil, function()
					local curNow = w:now()
					while #q.items > 0 and q.items[1].fireAt <= curNow + 1e-12 do
						local it = table.remove(q.items, 1) :: FifoItem
						clearPkt(w, it.pktId)
						it.deliver(it.payload)
					end
				end)
			else
				w.scheduler:after(math.max(0, fireAt - now), nil, function()
					clearPkt(w, pktId)
					deliver(payload)
				end)
			end
		end
	end
	local function getEvent(name: string, un: boolean): any
		local k = (if un then "U:" else "R:") .. name
		if events[k] ~= nil then return events[k] end
		local ev: any =
			{ name = name, unreliable = un, OnServerEvent = mkSig(srv, name), clientSignals = {} :: { [number]: any } }
		ev.clientSignal = function(c: any)
			ev.clientSignals[c.id] = ev.clientSignals[c.id] or mkSig(c, name)
			return ev.clientSignals[c.id]
		end
		ev.FireClient = function(_s: any, pl: any, ...: any)
			sendEvent(ev, findClient(srv, pl, true), true, table.pack(...))
		end
		ev.FireAllClients = function(self: any, ...: any)
			if srv.alive then
				for _, c in table.clone(srv.clients) :: { any } do
					if c.connected and c.server == srv then self:FireClient(c.player, ...) end
				end
			end
		end
		events[k] = ev
		return ev
	end
	local function wakeAll(list: { thread }?)
		if list == nil or #list == 0 then return end
		local snap = table.clone(list)
		table.clear(list)
		for _, wt in snap do
			wakeCo(w, wt)
		end
	end
	local net: any = { clients = srv.clients }
	function net.abortDisconnected()
		for _, rec in table.clone(pending) do
			if rec.active then rec.abortIfDead() end
		end
	end
	function net.channel(_s: any, name: string, un: boolean?, cli: any?): any
		local ev = getEvent(name, un == true)
		if cli == nil then return ev end
		return {
			OnClientEvent = ev.clientSignal(cli),
			FireServer = function(_c: any, ...: any) sendEvent(ev, cli, false, table.pack(...)) end,
		}
	end
	function net.rpc(_s: any, name: string, cli: any?): any
		local rpc = rpcs[name]
			or { name = name, OnServerInvoke = nil, clientHandlers = {}, serverWaiters = {}, clientWaiters = {} }
		rpcs[name] = rpc
		local invKey, propKey =
			if cli == nil then "InvokeClient" else "InvokeServer",
			if cli == nil then "OnServerInvoke" else "OnClientInvoke"
		return setmetatable({
			[invKey] = if cli == nil
				then function(_r: any, pl: any, ...: any): ...any
					local target = findClient(srv, pl)
					if target == nil then error(`InvokeClient('{name}'): target player is not connected`, 0) end
					return invokeRpc(w, srv, pending, rpc, true, target, ...)
				end
				else function(_r: any, ...: any): ...any return invokeRpc(w, srv, pending, rpc, false, cli, ...) end,
		}, {
			__index = function(_t: any, k: string): any
				if k ~= propKey then return nil end
				return if cli == nil then rpc.OnServerInvoke else rpc.clientHandlers[cli.id]
			end,
			__newindex = function(_t: any, k: string, v: any)
				if k ~= propKey then return end
				if cli == nil then
					rpc.OnServerInvoke = v
					if v ~= nil then wakeAll(rpc.serverWaiters) end
				else
					rpc.clientHandlers[cli.id] = v
					if v ~= nil then wakeAll(rpc.clientWaiters[cli.id]) end
				end
			end,
		})
	end
	local function bindShortcuts(t: any, cli: any?)
		t.event = function(_s: any, n: string) return net:channel(n, false, cli) end
		t.unreliable = function(_s: any, n: string) return net:channel(n, true, cli) end
		t.func = function(_s: any, n: string) return net:rpc(n, cli) end
		return t
	end
	bindShortcuts(net, nil)
	function net.forClient(_s: any, cli: any): any
		return bindShortcuts({
			channel = function(_c: any, n: string, un: boolean?) return net:channel(n, un, cli) end,
			rpc = function(_c: any, n: string) return net:rpc(n, cli) end,
		}, cli)
	end
	srv._net, srv.remotes, srv.host.remotes = net, net, net
	return net
end

-- Players, TeleportService & MarketplaceService ----------------------------------------------------------------------

function Fabric.attachPlayers(w: any, srv: any)
	local svc: any = {
		PlayerAdded = Fabric.makeSignal(w, srv, false),
		PlayerRemoving = Fabric.makeSignal(w, srv, false),
		GetPlayers = function(): { any }
			local list = {}
			for _, cli in srv.clients do
				if cli.connected and cli.server == srv then table.insert(list, cli.player) end
			end
			return list
		end,
		GetPlayerByUserId = function(_s: any, uid: number): any?
			local cli = findClient(srv, uid, true)
			return if cli ~= nil then cli.player else nil
		end,
	}
	srv.Players, srv.players, srv.host.Players = svc, svc, svc
	return w
end

function Fabric.attachTeleport(w: any, srv: any)
	setSvc(srv, "TeleportService", {
		TeleportInitFailed = Fabric.makeSignal(w, srv, false),
		ReserveServer = function(_s: any, placeId: number): (string, string)
			return serverCall(w, srv, "TeleportService", "ReserveServer", true, function()
				w._nextReserveSeq = (w._nextReserveSeq or 0) + 1
				local code, privId = `access_{placeId}_{w._nextReserveSeq}`, `private_{placeId}_{w._nextReserveSeq}`
				w._reservedPlaces[code] = { placeId = placeId, privateServerId = privId, server = nil }
				return code, privId
			end)
		end,
		TeleportAsync = function(_s: any, placeId: number, players: { any }, opts: any?): any
			local td: any, code: string? = nil, nil
			if type(opts) == "table" then
				local okM, getFn = pcall(function() return opts.GetTeleportData end)
				local props: any = rawget(opts, "_props")
				local rawTd: any = nil
				if okM and type(getFn) == "function" then
					local okC, val = pcall(getFn, opts)
					if okC then rawTd = val end
				else
					rawTd = (if type(props) == "table" then props._teleportData else nil) or opts.TeleportData
				end
				if rawTd ~= nil then td = serialize.remote(rawTd, { allowInstances = false }) end
				local rc = (if type(props) == "table" then props.ReservedServerAccessCode else nil)
					or opts.ReservedServerAccessCode
				if type(rc) == "string" and #rc > 0 then code = rc end
			end
			local targets, raceRate = table.clone(players), w.faults.teleportRaceRate or 0
			return serverCall(w, srv, "TeleportService", "TeleportAsync", true, function()
				local dest: any, privId, info = nil, "", if code ~= nil then w._reservedPlaces[code] else nil
				if info ~= nil then
					privId = info.privateServerId
					dest = if info.server ~= nil and info.server.alive
						then info.server
						else w:server({ placeId = placeId, privateServerId = privId })
					info.server = dest
				end
				if dest == nil then
					for _, c in w.servers do
						if c ~= srv and c.alive and (c.placeId == placeId or placeId == 0) then
							dest = c
							break
						end
					end
				end
				dest = dest or w:server({ placeId = placeId })
				for _, pl in targets do
					local cli = findClient(srv, pl, true)
					if cli ~= nil then
						local mode: "ordered" | "before_removing" | "during_removing" = "ordered"
						if chanceFault(w, raceRate, "teleport.race") then
							mode = w.scheduler:pick({ "before_removing", "during_removing" }, "teleport.raceMode")
							w:trace(`teleportRace ({mode}) userId={cli.userId} {srv.name} -> {dest.name}`)
						end
						w:handoffClient(cli, srv, dest, td, mode)
					end
				end
				return { PrivateServerId = privId, ReservedServerAccessCode = code or "" }
			end)
		end,
	})
end

function Fabric.deliverReceipt(w: any, rec: any, srv: any)
	if rec.granted or rec.inFlight or not srv.alive or findClient(srv, rec.playerId, true) == nil then return end
	local cb: ((any) -> any)?, srvEnv: any = nil, rawget(srv, "_env")
	if srvEnv ~= nil and srvEnv.game ~= nil then
		local okM, mkt: any = pcall(function() return srvEnv.game:GetService("MarketplaceService") end)
		local props = if okM and type(mkt) == "table" then rawget(mkt, "_props") else nil
		if type(props) == "table" and type(props.ProcessReceipt) == "function" then cb = props.ProcessReceipt end
	end
	if cb == nil and type(srv.MarketplaceService.ProcessReceipt) == "function" then
		cb = srv.MarketplaceService.ProcessReceipt
	end
	if cb == nil then return end
	rec.inFlight, rec.attempts = true, rec.attempts + 1
	local info = {
		PurchaseId = rec.purchaseId,
		PlayerId = rec.playerId,
		ProductId = rec.productId,
		PlaceIdWherePurchased = rec.placeId,
		CurrencySpent = rec.currencySpent,
		PurchaseType = Datatypes.Enum.InfoType.Product,
	}
	local settled, timer = false, nil :: thread?
	local function redeliver(reason: string)
		if settled then return end
		settled, rec.inFlight = true, false
		if timer ~= nil then w.scheduler:cancel(timer) end
		w:trace(`receiptRedeliver {rec.purchaseId} (player={rec.playerId}): {reason}`)
		w.scheduler:after(0.1, nil, function()
			if rec.granted then return end
			for _, s in w.servers do
				if s.alive and findClient(s, rec.playerId, true) ~= nil then return Fabric.deliverReceipt(w, rec, s) end
			end
		end)
	end
	timer = w.scheduler:after(RECEIPT_DEADLINE, nil, function() redeliver("ProcessReceipt exceeded deadline") end)
	srv:spawn(function()
		local ok, dec = pcall(cb :: (any) -> any, util.copy(info))
		if settled then return end
		if timer ~= nil then w.scheduler:cancel(timer) end
		local granted = dec == Datatypes.Enum.ProductPurchaseDecision.PurchaseGranted
			or dec == "PurchaseGranted"
			or (util.typeof(dec) == "EnumItem" and (dec :: any).Name == "PurchaseGranted")
		if not srv.alive then
			redeliver("server stopped during ProcessReceipt")
		elseif not ok then
			redeliver(`ProcessReceipt threw: {format.errorText(dec)}`)
		elseif not granted then
			redeliver("NotProcessedYet")
		elseif not rec.duplicatedOnce and chanceFault(w, w.faults.receiptDuplicateRate, "receipt.duplicate") then
			rec.duplicatedOnce = true
			redeliver("simulated ACK loss after PurchaseGranted")
		else
			settled, rec.inFlight, rec.granted = true, false, true
			w:trace(`receiptGranted {rec.purchaseId} (attempts={rec.attempts})`)
		end
	end)
end

function Fabric.flushPlayerReceipts(w: any, srv: any, uid: number)
	for _, r in w.receipts do
		if not r.granted and not r.inFlight and r.playerId == uid then Fabric.deliverReceipt(w, r, srv) end
	end
end

function Fabric.attachMarketplace(w: any, srv: any)
	setSvc(srv, "MarketplaceService", {
		ProcessReceipt = nil :: ((any) -> any)?,
		PromptProductPurchase = function(_s: any, pl: any, pid: number)
			local uid = if type(pl) == "table" then pl.UserId else pl
			if type(uid) == "number" then w:purchaseProduct(uid, pid) end
		end,
	})
end

local function patchSvc(envInst: any, svcName: string, patcher: ({ [string]: any }) -> ())
	local ok, svc: any = pcall(function() return envInst.game:GetService(svcName) end)
	if not ok or type(svc) ~= "table" then return end
	local patched: { [string]: any } = table.clone((rawget(svc, "_methods") :: any) or {})
	patcher(patched)
	rawset(svc, "_methods", patched)
end

function Fabric.bindServerEnv(_w: any, srv: any, envInst: any)
	patchSvc(envInst, "TeleportService", function(m)
		m.TeleportAsync = function(_s: any, p: number, pl: { any }, o: any?)
			return srv.TeleportService:TeleportAsync(p, pl, o)
		end
		m.ReserveServer = function(_s: any, p: number) return srv.TeleportService:ReserveServer(p) end
	end)
	patchSvc(envInst, "MarketplaceService", function(m)
		local orig: any = m.PromptProductPurchase
		m.PromptProductPurchase = function(self: any, pl: any, pid: number)
			if type(orig) == "function" then (orig :: (any, any, number) -> ())(self, pl, pid) end
			srv.MarketplaceService:PromptProductPurchase(pl, pid)
		end
	end)
end

function Fabric.bindClientEnv(_w: any, cli: any, envInst: any)
	patchSvc(envInst, "TeleportService", function(m)
		m.GetLocalPlayerTeleportData = function() return util.copy(cli.teleportData) end
	end)
end

function Fabric.attachAll(w: any, srv: any)
	setSvc(srv, "EncodingService", EncodingService.new())
	for _, attach in
		{
			Fabric.attachHttp,
			Fabric.attachDataStore,
			Fabric.attachMemoryStore,
			Fabric.attachMessaging,
			Fabric.attachRemotes,
			Fabric.attachPlayers,
			Fabric.attachTeleport,
			Fabric.attachMarketplace,
		}
	do
		(attach :: (any, any) -> any)(w, srv)
	end
end

return Fabric

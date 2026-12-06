--!strict
-- Deterministic multi-server and multi-client simulation fleet (`Sim.new`).

local Env = require("../env")
local Fabric = require("./fabric")
local Rng = require("../core/rng")
local Scheduler = require("../engine/scheduler")
local Signal = require("../engine/signal")
local util = require("../core/util")

export type RemoteError = { peer: string, remote: string, err: string, time: number }
export type FaultConfig = {
	profile: string?,
	before: number?,
	after: number?,
	late: number?,
	retransform: number?,
	stale: number?,
	drift: number?,
	crash: number?,
	evict: number?,
	subscribe: number?,
	drop: number?,
	duplicate: number?,
	budget: number?,
	remoteDropRate: number?,
	remoteReorderRate: number?,
	remoteDuplicateRate: number?,
	remoteLatencyRange: { number }?,
	teleportRaceRate: number?,
	rollingShutdownRate: number?,
	receiptDuplicateRate: number?,
}
export type Faults = {
	before: number,
	after: number,
	late: number,
	retransform: number,
	stale: number,
	drift: number,
	crash: number,
	evict: number,
	subscribe: number,
	drop: number,
	duplicate: number,
	budget: number?,
	remoteDropRate: number,
	remoteReorderRate: number,
	remoteDuplicateRate: number,
	remoteLatencyRange: { number }?,
	teleportRaceRate: number,
	rollingShutdownRate: number,
	receiptDuplicateRate: number,
}
export type Options = {
	scheduler: Scheduler.Scheduler?,
	mode: ("manual" | "random")?,
	seed: number?,
	frame: number?,
	faults: (string | FaultConfig | { [string]: any })?,
	swarm: boolean?,
	autoRestart: boolean?,
	placeId: number?,
	datastoreBudget: number?,
	latency: { [string]: number }?,
	coarse: boolean?,
	signalBehavior: Signal.SignalBehavior?,
	strictRemotes: boolean?,
}

local FAULT_SPECS: { [string]: { { number } | number } } = {
	before = { { 0, 0.02, 0.06, 0.15 }, 0.01, 0.02, 0.02 },
	after = { { 0, 0.02, 0.08, 0.2 }, 0.01, 0.02, 0.03 },
	late = { { 0, 0.02, 0.08, 0.2 }, 0, 0.01, 0.03 },
	retransform = { { 0, 0.02, 0.08, 0.2 }, 0, 0.01, 0.03 },
	stale = { { 0, 0.03, 0.1, 0.25 }, 0, 0.02, 0.04 },
	drift = { { 0, 0.02, 0.08, 0.2 }, 0, 0.01, 0.03 },
	crash = { { 0, 0.01, 0.04, 0.1 }, 0, 0, 0.02 },
	evict = { { 0, 0.03, 0.1, 0.25 }, 0, 0.02, 0.04 },
	subscribe = { { 0, 0.02, 0.06, 0.15 }, 0.02, 0.05, 0.03 },
	drop = { { 0, 0.03, 0.1, 0.25 }, 0.02, 0.1, 0.05 },
	duplicate = { { 0, 0.02, 0.06, 0.15 }, 0.01, 0.05, 0.03 },
	remoteDropRate = { { 0, 0.03, 0.1, 0.25 }, 0, 0.02, 0.05 },
	remoteReorderRate = { { 0, 0.03, 0.1, 0.25 }, 0, 0.02, 0.05 },
	remoteDuplicateRate = { { 0, 0.02, 0.06, 0.15 }, 0, 0.01, 0.03 },
	teleportRaceRate = { { 0, 0.1, 0.25, 0.5 }, 0.05, 0.15, 0.25 },
	rollingShutdownRate = { { 0, 0.01, 0.04, 0.1 }, 0, 0.01, 0.02 },
	receiptDuplicateRate = { { 0, 0.05, 0.15, 0.35 }, 0.02, 0.08, 0.15 },
}
local SWARM_KEYS: { string }, SWARM_LEVELS: { [string]: { number } } = util.sortedKeys(FAULT_SPECS), {}
local pNone: any, pLight: any, pHeavy: any, pVopr: any = {}, {}, { budget = 30 }, {}
local PROFILES: { [string]: Faults } = { none = pNone, light = pLight, heavy = pHeavy, vopr = pVopr }
for _, k in SWARM_KEYS do
	local r = FAULT_SPECS[k]
	SWARM_LEVELS[k], pNone[k], pLight[k], pHeavy[k], pVopr[k] = r[1] :: { number }, 0, r[2], r[3], r[4]
end

local SWARM_WEIGHTS, SKEWS, SKEW_WEIGHTS = { 55, 25, 14, 6 }, { 0, 1, -1, 3, -3, 200 }, { 50, 15, 15, 8, 8, 4 }
local KICK_DELAYS, LATE_DELAYS, DRIFT_DELTAS = { 0, 0.25, 0.5, 1 }, { 0.15, 0.4, 1.2, 3 }, { -30, -5, -1, 1, 5, 30 }
local VALID_WHENS: { [string]: boolean } = {}
for _, w in string.split("before after late retransform stale drift crash evict", " ") do
	VALID_WHENS[w] = true
end
local LAT_DEF = { { 0.02, 0.05, 0.1, 0.25 }, { 40, 30, 20, 10 } }
local DS_LAT, MS_LAT =
	{ { 0.05, 0.1, 0.2, 0.5, 1, 3 }, { 30, 30, 20, 12, 6, 2 } }, { { 0.02, 0.05, 0.1, 0.3 }, { 40, 30, 20, 10 } }
local LATENCY: { [string]: { { number } } } = {
	DataStore = DS_LAT,
	DataStoreService = DS_LAT,
	MemoryStore = MS_LAT,
	MemoryStoreService = MS_LAT,
	MessagingService = { { 0.05, 0.1, 0.2, 0.5 }, { 40, 30, 20, 10 } },
	HttpService = { { 0.05, 0.15, 0.4, 1.0 }, { 40, 30, 20, 10 } },
	TeleportService = { { 0.05, 0.15, 0.35, 0.8 }, { 40, 30, 20, 10 } },
	delivery = { { 0.05, 0.1, 0.25, 0.5, 1, 5 }, { 30, 30, 20, 10, 8, 2 } },
	remotes = { { 0.03, 0.06, 0.1, 0.2, 0.5 }, { 30, 30, 20, 15, 5 } },
}
local LAT_ALIAS: { [string]: string } = {}
for _, p in
	string.split(
		"datastore:DataStore datastoreservice:DataStore memorystore:MemoryStore memorystoreservice:MemoryStore messaging:MessagingService messagingservice:MessagingService http:HttpService httpservice:HttpService remote:Remote remotes:Remote",
		" "
	)
do
	local a, b = string.match(p, "^([^:]+):(.+)$")
	if a and b then LAT_ALIAS[a] = b end
end
local SVC_ALIAS: { [string]: string } = { DataStoreService = "DataStore", MemoryStoreService = "MemoryStore" }
local WORLD_TABLES = string.split(
	"servers kicks remoteErrors receipts actions gates scripted partitions serverInitializers _reservedPlaces _inflightRemotes",
	" "
)

local World, Server, Client = {}, {}, {}
World.__index, Server.__index, Client.__index = World, Server, Client

export type World = typeof(World) & {
	scheduler: Scheduler.Scheduler,
	rng: Rng.Rng,
	mode: "manual" | "random",
	seed: number,
	placeId: number,
	servers: { Server },
	kicks: { any },
	remoteErrors: { RemoteError },
	receipts: { any },
	actions: { any },
	profile: string,
	faults: Faults,
	swarm: boolean,
	autoRestart: boolean,
	coarse: boolean,
	signalBehavior: Signal.SignalBehavior,
	strictRemotes: boolean,
	backing: any,
	http: any,
	pendingCloud: number,
	pendingRemotes: number,
	_inflightRemotes: { [number]: any },
	_nextRemotePacketId: number,
}
export type Server = typeof(Server) & {
	world: World,
	n: number,
	slot: number,
	restarts: number,
	name: string,
	jobId: string,
	placeId: number,
	privateServerId: string,
	skew: number,
	state: "up" | "closing" | "crashed" | "down",
	alive: boolean,
	clients: { Client },
	DataStoreService: any,
	MemoryStoreService: any,
	MessagingService: any,
	HttpService: any,
	EncodingService: any,
	TeleportService: any,
	MarketplaceService: any,
	Players: any,
	RunService: any,
	remotes: any,
	host: { [string]: any },
}
export type Client = typeof(Client) & {
	id: number,
	userId: number,
	name: string,
	server: Server,
	world: World,
	connected: boolean,
	skew: number,
	teleportData: any,
	player: { [string]: any },
	remotes: any,
	RunService: any,
	host: { [string]: any },
}

local function addHook(list: { any }, item: any): () -> ()
	table.insert(list, item)
	return function()
		local idx = table.find(list, item)
		if idx ~= nil then table.remove(list, idx) end
	end
end

local function newRunService(w: any, owner: any, isClient: boolean, isStudioFn: () -> boolean): any
	local rs: any = {
		IsServer = function() return not isClient end,
		IsClient = function() return isClient end,
		IsStudio = isStudioFn,
		IsRunning = function() return true end,
		IsRunMode = isStudioFn,
	}
	local evs: { string } = if isClient
		then { "PreRender", "RenderStepped", "PreAnimation", "PreSimulation", "Stepped", "PostSimulation", "Heartbeat" }
		else { "PreAnimation", "PreSimulation", "Stepped", "PostSimulation", "Heartbeat" }
	for _, ev in evs do
		rs[ev] = Fabric.makeSignal(w, owner, false, nil, true)
	end
	function rs._step(dt: number, elapsed: number)
		for _, ev in evs do
			if ev == "Stepped" then
				rs.Stepped:Fire(elapsed, dt)
			else
				rs[ev]:Fire(dt)
			end
		end
	end
	return rs
end

local function makePeerHost(w: any, peer: any, stream: any, hooks: any, extra: { [string]: any }): { [string]: any }
	local host: { [string]: any } = {
		clock = hooks.clock,
		wait = hooks.wait,
		spawn = hooks.spawn,
		defer = hooks.defer,
		deferSignal = hooks.deferSignal,
		resume = hooks.resume,
		unixTime = function() return w:unix() + peer.skew end,
		random = function() return stream:float() end,
		RunService = peer.RunService,
	}
	for k, v in extra do
		host[k] = v
	end
	return host
end

function World.new(options: Options?): World
	local o: Options = options or {}
	local mode: "manual" | "random" = o.mode or "manual"
	local s = o.scheduler or Scheduler.new({ seed = o.seed or 1, random = mode == "random", frame = o.frame })
	local spec = o.faults
	local profile = if type(spec) == "string"
		then spec
		elseif type(spec) == "table" and type((spec :: any).profile) == "string" then (spec :: any).profile
		else "none"
	local base = PROFILES[profile]
	if base == nil then error(`Sim.new: unknown fault profile '{profile}'`, util.outside()) end
	local faults: any, swarm =
		table.clone(base), if o.swarm ~= nil then o.swarm else (profile == "vopr" and mode == "random")
	if swarm then
		for _, k in SWARM_KEYS do
			faults[k] = s:pick(SWARM_LEVELS[k], `swarm.{k}`, SWARM_WEIGHTS)
		end
	end
	if type(spec) == "table" then
		for k, v in spec :: { [string]: any } do
			if k ~= "profile" then faults[k] = v end
		end
	end

	local w: any = setmetatable({}, World)
	w.scheduler, w.rng, w.mode, w.seed, w.placeId = s, Rng.new(s.seed), mode, s.seed, o.placeId or 1
	w.datastoreBudget, w.fixed, w.coarse, w.profile, w.faults, w.swarm =
		o.datastoreBudget or faults.budget,
		if o.latency ~= nil then table.clone(o.latency) else {},
		o.coarse == true,
		profile,
		faults,
		swarm
	w.autoRestart, w.signalBehavior, w.strictRemotes =
		if o.autoRestart ~= nil then o.autoRestart else (profile == "vopr"),
		o.signalBehavior or "Deferred",
		o.strictRemotes == true
	w.count, w.slots, w.nextClientId, w.nextReceiptSeq, w.pendingCloud, w.pendingRemotes, w._nextRemotePacketId, w._nextReserveSeq =
		0, 0, 1, 1, 0, 0, 0, 0
	for _, k in WORLD_TABLES do
		w[k] = {}
	end
	w.http, w.backing = Fabric.newHttpService(w), Fabric.newBacking(w)
	if w.coarse then
		s:onFrame(function(dt: number)
			for _, srv in table.clone(w.servers) :: { any } do
				if srv.state == "up" then srv:_stepFrame(dt) end
			end
		end, nil, true)
	end
	return w
end

function World.now(w: any): number return w.scheduler.now end
function World.unix(w: any): number return util.UNIX_EPOCH + w.scheduler.now end
function World.sleep(w: any, seconds: number): number return w.scheduler:wait(seconds) end
function World.lateDelay(w: any): number
	return if w.mode == "random" then w.scheduler:pick(LATE_DELAYS, "late.delay") else LATE_DELAYS[1]
end
function World.detach(w: any, delay: number, fn: () -> ())
	w.pendingCloud = (w.pendingCloud or 0) + 1
	w.scheduler:after(math.max(0, delay), nil, function()
		local ok, err = pcall(fn :: () -> ...any)
		w.pendingCloud = math.max(0, (w.pendingCloud or 0) - 1)
		if not ok then w:trace(`detached error: {tostring(err)}`) end
	end)
end

local function normLat(k: string): string return LAT_ALIAS[string.lower(k)] or k end
function World.setLatency(w: any, kind: string, seconds: number?) w.fixed[normLat(kind)] = seconds end
function World.latency(w: any, kind: string): number
	local norm = normLat(kind)
	local fixed = w.fixed[norm] or w.fixed[kind]
	if fixed ~= nil then return fixed end
	if w.mode ~= "random" then return 0 end
	local spec = LATENCY[norm] or LATENCY[kind] or LAT_DEF
	if w.coarse then return w.scheduler:pick({ spec[1][1], spec[1][math.max(1, #spec[1] - 1)] }, `{norm}.latency`) end
	return w.scheduler:pick(spec[1], `{norm}.latency`, spec[2])
end

function World.shouldFault(w: any, srv: any, svc: string, m: string, key: string, when: string): (boolean, string?)
	local alt = if svc == "DataStore"
		then `DataStoreService.{m}`
		elseif svc == "MemoryStore" then `MemoryStoreService.{m}`
		else nil
	local keys: { string } = if alt ~= nil then { key, alt } else { key }
	for _, k in keys do
		local q = w.scripted[k]
		if q ~= nil and q[1] ~= nil and q[1].when == when then
			local head = table.remove(q, 1) :: any
			w:trace(`fault {when} {k} on {if srv then srv.name else "?"}: {head.message}`)
			return true, head.message
		end
	end
	if
		srv ~= nil
		and when == "before"
		and (w.faults.drift or 0) > 0
		and w.scheduler:chance(w.faults.drift, `{svc}.drift`)
	then
		srv:drift(w.scheduler:pick(DRIFT_DELTAS, "clock.drift"))
	end
	local field = if m == "SubscribeAsync" then (if when == "before" then "subscribe" else nil) else when
	local prob = if field ~= nil then (w.faults[field] or 0) else 0
	if prob > 0 and w.scheduler:chance(prob, `{svc}.{when}`) then
		w:trace(`fault {when} {key} on {if srv then srv.name else "?"}`)
		return true, `{m}: connection lost (injected {when})`
	end
	return false, nil
end

function World.fail(w: any, svc: string, m: string, when: string, msg: string?)
	if not VALID_WHENS[when] then error(`world:fail: invalid fault phase '{when}'`, util.outside()) end
	local key = `{SVC_ALIAS[svc] or svc}.{m}`
	w.scripted[key] = w.scripted[key] or {}
	table.insert(w.scripted[key], { when = when, message = msg or `{m}: connection lost` })
end

function World.hold(w: any, svc: string, m: string): any
	local key = `{SVC_ALIAS[svc] or svc}.{m}`
	local gate: any = { held = true, waiting = {} :: { thread }, calls = 0 }
	function gate.enter(g: any)
		if not g.held then return end
		g.calls += 1
		local th = coroutine.running()
		table.insert(g.waiting, th)
		while table.find(g.waiting, th) ~= nil do
			w.scheduler:park()
		end
	end
	function gate.release(g: any, n: number?)
		if n == nil then
			g.held = false
			if w.gates[key] == g then w.gates[key] = nil end
		end
		local rem = n or #g.waiting
		while rem > 0 and #g.waiting > 0 do
			local th = table.remove(g.waiting, 1) :: thread
			if coroutine.status(th) == "suspended" then
				rem -= 1
				w.scheduler:resume(th)
			end
		end
	end
	w.gates[key] = gate
	return gate
end

function World.call(w: any, srv: any, svc: string, m: string, body: (...any) -> ...any, ...: any): ...any
	local key = `{svc}.{m}`
	if w.gates[key] ~= nil then w.gates[key]:enter() end
	local d = w:latency(svc)
	if d > 0 then w:sleep(d) end
	if srv ~= nil and not srv.alive then error(`{m}: server '{srv.name}' has stopped`, 0) end
	local tb, mb = w:shouldFault(srv, svc, m, key, "before")
	if tb then error(mb or `{m}: connection lost`, 0) end
	local packed = table.pack(body(...))
	local rd = w:latency(svc)
	if rd > 0 then w:sleep(rd) end
	local ta, ma = w:shouldFault(srv, svc, m, key, "after")
	if ta then error(ma or `{m}: connection lost after commit`, 0) end
	return table.unpack(packed, 1, packed.n)
end

function World.partition(w: any, srv: any, seconds: number)
	local untilAt = w:now() + math.max(0, seconds)
	for _, p in w.partitions do
		if p.server == srv then
			p.untilAt = math.max(p.untilAt, untilAt)
			return
		end
	end
	table.insert(w.partitions, { server = srv, untilAt = untilAt })
end
function World.isolate(w: any, srv: any) w:partition(srv, 1e9) end
function World.isolated(w: any, srv: any): boolean
	local now = w:now()
	for _, p in w.partitions do
		if p.server == srv and p.untilAt > now then return true end
	end
	return false
end
function World.isPartitioned(w: any, a: any, b: any): boolean return a ~= b and (w:isolated(a) or w:isolated(b)) end
function World.heal(w: any) table.clear(w.partitions) end

function World.onFrame(w: any, fn: (dt: number) -> ()): () -> () return w.scheduler:onFrame(fn, nil) end
function World.step(w: any, dt: number?): number return w.scheduler:frame(dt) end
function World.run(w: any, seconds: number)
	local s, stopAt = w.scheduler, w.scheduler.now + seconds
	while s.now + util.EPSILON < stopAt do
		w:step(math.min(1 / 60, stopAt - s.now))
	end
end
function World.fastForward(w: any, seconds: number): number return w.scheduler:fastForward(seconds) end
function World.advance(w: any, seconds: number) w:run(seconds) end
function World.runUntil(w: any, target: number | () -> boolean, limit: number?): boolean
	return w.scheduler:runUntil(target, limit)
end
function World.isQuiescent(w: any): boolean
	return w.scheduler:idle() == true
		and (w.pendingCloud or 0) == 0
		and (w.pendingRemotes or 0) == 0
		and #w.backing.messaging.queue == 0
end

function World.converge(w: any, optOrProj: any?, maybeOpts: any?): boolean
	local proj: ((any) -> any)? = if type(optOrProj) == "function" then optOrProj else nil
	local o: any = if proj ~= nil then (maybeOpts or {}) else (optOrProj or {})
	w:heal()
	for _, key in util.sortedKeys(w.gates) do
		if w.gates[key] ~= nil then w.gates[key]:release() end
	end
	table.clear(w.scripted)
	local savedFaults = w.faults
	w.faults = table.clone(PROFILES.none)
	local function allEq(): boolean
		if proj == nil then return true end
		local ref: any, has = nil, false
		for _, srv in w.servers do
			if srv.state == "up" then
				local cur = proj(srv)
				if not has then
					ref, has = cur, true
				elseif not util.equal(ref, cur, true) then
					return false
				end
			end
		end
		return true
	end
	local function drain()
		w.scheduler:drain()
		w.backing.messaging.drain()
		w.scheduler:drain()
	end
	local converged, timeout, stepDt = false, o.timeout or o.seconds or 15, o.step or (1 / 60)
	local ok, err = pcall(function(): nil
		local elapsed, dur = 0, o.seconds
		while true do
			drain()
			if w:isQuiescent() and allEq() and (dur == nil or elapsed + util.EPSILON >= dur) then
				converged = true
				return nil
			end
			if elapsed + util.EPSILON >= timeout then return nil end
			local dt = math.min(stepDt, timeout - elapsed)
			w:step(dt)
			elapsed += dt
		end
	end)
	w.faults = savedFaults
	if not ok then error(err, 0) end
	if not o.allowErrors then w:assertNoErrors("world:converge") end
	if not converged then
		if o.soft == true then return false end
		error(`world:converge: did not converge within {timeout}s\n{w:summary()}`, 0)
	end
	local invFn: any = o.invariant
	if type(invFn) == "function" then (invFn :: (any) -> ())(w) end
	return true
end

function World.trace(w: any, text: string) w.scheduler:trace(text) end
function World.digest(w: any): number return w.scheduler:digest() end
function World.remotes(w: any, srv: any): any return Fabric.attachRemotes(w, srv) end
function World.onServerStart(w: any, fn: (server: Server) -> ()): () -> () return addHook(w.serverInitializers, fn) end
function World.action(w: any, cmd: string, arg: any?, proj: any?, res: any?): any
	local e = {
		step = #w.actions + 1,
		t = w.scheduler.now,
		command = cmd,
		arg = util.copy(arg),
		result = util.copy(res),
		state = if proj ~= nil then util.copy(proj) else nil,
	}
	table.insert(w.actions, e)
	w:trace(`cmd #{e.step} {cmd}`)
	return e
end

function World.summary(w: any, maxEntries: number?): string
	local s, traced = w.scheduler, (w.scheduler.traced or {}) :: { string }
	local lines = {
		string.format(
			"[world t=%.2fs frames=%d servers=%d errors=%d digest=0x%08x]",
			s.now,
			s.frames,
			#w.servers,
			#s.errors,
			s:digest()
		),
	}
	local af: { string } = {}
	for _, k in SWARM_KEYS do
		if type(w.faults[k]) == "number" and w.faults[k] > 0 then
			table.insert(af, `{k}={string.format("%.2f", w.faults[k])}`)
		end
	end
	if #af > 0 then
		table.insert(
			lines,
			`  [faults profile={w.profile}{if w.swarm then " (swarm)" else ""}: {table.concat(af, " ")}]`
		)
	end
	for i = math.max(1, #traced - (maxEntries or 24) + 1), #traced do
		table.insert(lines, `  {traced[i]}`)
	end
	for _, r in w.remoteErrors do
		table.insert(lines, string.format("  [remoteError t=%.2fs %s (%s)] %s", r.time, r.remote, r.peer, r.err))
	end
	for _, e in s.errors do
		table.insert(lines, `  [error] {e.message}`)
	end
	return table.concat(lines, "\n")
end

function World.assertNoErrors(w: any, label: string)
	local f = w.scheduler.errors[1]
	if f ~= nil then error(`{label}: unhandled scheduler error: {f.message}\n{f.traceback}`, 0) end
end
function World.assertNoRemoteErrors(w: any, label: string)
	local f: RemoteError? = w.remoteErrors[1]
	if f ~= nil then
		error(
			string.format(
				"%s: unhandled remote error on %s (%s at t=%.2fs): %s",
				label,
				f.remote,
				f.peer,
				f.time,
				f.err
			),
			0
		)
	end
end

local function pickLiveServer(w: any, prob: number, cTag: string, pTag: string): (any?, { any })
	if prob <= 0 then return nil, {} end
	local live: { any } = {}
	for _, srv in w.servers do
		if srv.state == "up" then table.insert(live, srv) end
	end
	if #live == 0 or not w.scheduler:chance(prob, cTag) then return nil, live end
	return (if w.mode == "random" then w.scheduler:pick(live, pTag) else live[1]), live
end

function World.maybeCrashStep(w: any): any?
	local victim = pickLiveServer(w, w.faults.crash or 0, "step.crash", "step.crash.server")
	if victim == nil then return nil end
	if w.autoRestart then
		local nxt = victim:restart()
		victim.autoRestarted = true
		return nxt
	end
	victim:crash()
	return victim
end

function World.maybeRollingShutdown(w: any): any?
	local victim, live =
		pickLiveServer(w, w.faults.rollingShutdownRate or 0, "step.rollingShutdown", "step.rollingShutdown.server")
	if victim == nil then return nil end
	local dest: any = nil
	for _, c in live do
		if c ~= victim then
			dest = c
			break
		end
	end
	dest = dest or w:server({ placeId = victim.placeId, build = victim.build })
	w:trace(`rollingShutdown {victim.name} -> migrating {#victim.clients} client(s) to {dest.name}`)
	local rr = w.faults.teleportRaceRate or 0
	for _, cli in table.clone(victim.clients) :: { any } do
		if cli.connected then
			w:handoffClient(
				cli,
				victim,
				dest,
				cli.teleportData,
				if rr > 0 and w.scheduler:chance(rr, "teleport.race") then "during_removing" else "ordered"
			)
		end
	end
	victim:shutdown(30)
	return dest
end

local function detachClientFromServer(w: any, srv: any, cli: any, playerObj: any, crashCli: boolean)
	if cli.server == srv then
		cli.connected, cli.gone = false, true
	end
	local idx = table.find(srv.clients, cli)
	if idx ~= nil then table.remove(srv.clients, idx) end
	if srv._net ~= nil then srv._net.abortDisconnected() end
	if crashCli then w.scheduler:crash(cli) end
	local function destroyPlayer()
		if type(playerObj) == "table" and rawget(playerObj, "_isInstance") == true then
			if not rawget(playerObj, "_destroyed") then playerObj:Destroy() end
			return
		end
		local srvEnv: any = rawget(srv, "_env")
		if srvEnv ~= nil and srvEnv.Players ~= nil then
			for _, p in srvEnv.Players:GetChildren() do
				if p.ClassName == "Player" and p.UserId == cli.userId and not rawget(p, "_destroyed") then
					p:Destroy()
					break
				end
			end
		end
	end
	if srv.alive then
		srv.Players.PlayerRemoving:Fire(playerObj)
		if w.signalBehavior ~= "Immediate" then
			w.scheduler:deferSignal(srv, destroyPlayer)
		else
			destroyPlayer()
		end
	else
		destroyPlayer()
	end
end

function World.handoffClient(
	w: any,
	cli: any,
	src: any,
	dest: any,
	td: any?,
	mode: ("ordered" | "before_removing" | "during_removing")?
)
	local m, uid, oldP = mode or "ordered", cli.userId, cli.player
	local joinInfo = { SourceGameId = w.placeId, SourcePlaceId = src.placeId, TeleportData = util.copy(td) }
	local function detach() detachClientFromServer(w, src, cli, oldP, false) end
	local function attach()
		if dest.alive then dest:client(uid, { teleportData = td, joinData = joinInfo }) end
	end
	if m == "before_removing" then
		attach()
		w.scheduler:after(0.05, nil, detach)
	elseif m == "during_removing" then
		w.scheduler:spawn(src, detach)
		w.scheduler:after(0.01, nil, attach)
	else
		detach()
		local t = w:latency("TeleportService")
		if t > 0 then
			w.scheduler:after(t, nil, attach)
		else
			attach()
		end
	end
end

function World.purchaseProduct(w: any, cliOrUid: any, productId: number, currencySpent: number?): string
	local uid: number, hostSrv: any = 0, nil
	if type(cliOrUid) == "number" then
		uid = cliOrUid
	elseif type(cliOrUid) == "table" then
		uid, hostSrv = cliOrUid.userId or cliOrUid.UserId, cliOrUid.server
	else
		error("world:purchaseProduct: expected Client, Player, or userId number", util.outside())
	end
	if hostSrv == nil then
		for _, srv in w.servers do
			if srv.alive then
				for _, cli in srv.clients do
					if cli.connected and cli.userId == uid then
						hostSrv = srv
						break
					end
				end
			end
			if hostSrv ~= nil then break end
		end
	end
	local seq = w.nextReceiptSeq
	w.nextReceiptSeq += 1
	local rec = {
		purchaseId = string.format("purchase_%d_%d_%d", w.seed, seq, productId),
		playerId = uid,
		productId = productId,
		placeId = if hostSrv ~= nil then hostSrv.placeId else w.placeId,
		currencySpent = currencySpent or 100,
		granted = false,
		inFlight = false,
		duplicatedOnce = false,
		attempts = 0,
	}
	table.insert(w.receipts, rec)
	if hostSrv ~= nil and hostSrv.alive then Fabric.deliverReceipt(w, rec, hostSrv) end
	return rec.purchaseId
end

function World.kick(w: any, srv: any, pl: any, msg: string?)
	local entry = { server = srv, player = pl, userId = pl.UserId, message = msg, at = w:now() }
	table.insert(w.kicks, entry)
	table.insert(srv.kicks, entry)
	w:trace(`kick {pl.UserId} on {srv.name}: {msg or ""}`)
	w.scheduler:after(
		if w.mode == "random" then w.scheduler:pick(KICK_DELAYS, "kick") else 0,
		srv,
		function() srv:leave(pl) end
	)
end

function World.server(w: any, options: { [string]: any }?): Server
	local o: { [string]: any }, s = options or {}, w.scheduler
	w.count += 1
	local n, slot = w.count, o.slot
	if slot == nil or (w.servers[slot] ~= nil and w.servers[slot].state == "up") then
		w.slots += 1
		slot = w.slots
	elseif slot > w.slots then
		w.slots = slot
	end
	local restarts, pinnedSkew = o.restarts or 0, o.skew ~= nil
	local skew = if pinnedSkew then o.skew elseif w.mode == "random" then s:pick(SKEWS, "skew", SKEW_WEIGHTS) else 0
	local placeId, privId = o.placeId or w.placeId, o.privateServerId or ""
	local srv: any = setmetatable({}, Server)
	srv.world, srv.n, srv.slot, srv.restarts, srv.name =
		w, n, slot, restarts, if restarts > 0 then `s{slot}.{restarts}` else `s{slot}`
	srv.jobId, srv.placeId, srv.privateServerId, srv.skew, srv.pinnedSkew, srv.build =
		o.jobId or string.format("%08x-%04x-4000-8000-%012x", n, slot % 65536, restarts),
		placeId,
		privId,
		skew,
		pinnedSkew,
		o.build
	srv.state, srv.alive, srv.studio, srv.closers, srv.inflightList, srv._nextInflightId, srv.clients, srv.kicks =
		"up", true, false, {}, {}, 1, {}, {}
	srv.RunService = newRunService(w, srv, false, function() return srv.studio end)
	srv.host = makePeerHost(w, srv, s:stream(`random/{srv.jobId}`), s:host(srv), {
		bindClose = function(fn: () -> ()) return addHook(srv.closers, { fn = fn }) end,
		jobId = srv.jobId,
		placeId = placeId,
		privateServerId = privId,
	})
	Fabric.attachAll(w, srv)
	if not w.coarse then srv.stopFrame = s:onFrame(function(dt: number) srv:_stepFrame(dt) end, srv, true) end
	w.servers[slot] = srv
	w:trace(`server {srv.name} up {srv.jobId} skew={skew}`)
	local buildFn: any = srv.build
	if type(buildFn) == "function" then (buildFn :: (any) -> ())(srv) end
	for _, initFn in table.clone(w.serverInitializers) :: { (any) -> () } do
		initFn(srv)
	end
	return srv
end

function Server._stepFrame(srv: any, dt: number)
	if srv.state ~= "up" then return end
	local now = srv.world.scheduler.now
	srv.RunService._step(dt, now)
	for _, cli in table.clone(srv.clients) :: { any } do
		if cli.connected and cli.server == srv then cli.RunService._step(dt, now) end
	end
end
function Server.now(s: any): number return s.world:unix() + s.skew end
function Server.BindToClose(s: any, fn: () -> ()): () -> () return s.host.bindClose(fn) end
function Server.spawn(s: any, fn: (...any) -> ...any, ...: any): thread return s.host.spawn(fn, ...) end
function Server.drift(s: any, delta: number)
	s.skew += delta
	s.world:trace(
		string.format("clock drift %s %s%.2fs (skew=%.2fs)", s.name, if delta >= 0 then "+" else "", delta, s.skew)
	)
end

local function createPeerEnv(peer: any, world: any, srv: any, cli: any?, options: Env.Options?): any
	if peer._env ~= nil then return peer._env end
	local m: any = table.clone(options or {})
	m.world, m.server, m.client, m.isServer, m.isClient = world, srv, cli, cli == nil, cli ~= nil
	if cli ~= nil then m.localPlayer = { UserId = cli.userId, Name = cli.name } end
	m.signalBehavior, m.strictRemotes =
		m.signalBehavior or world.signalBehavior,
		if m.strictRemotes ~= nil then m.strictRemotes else world.strictRemotes
	local created = Env.new(m)
	peer._env = created
	if cli == nil then
		Fabric.bindServerEnv(world, srv, created)
	else
		Fabric.bindClientEnv(world, cli, created)
	end
	return created
end
function Server.env(s: any, o: Env.Options?): any return createPeerEnv(s, s.world, s, nil, o) end
function Client.env(c: any, o: Env.Options?): any return createPeerEnv(c, c.world, c.server, c, o) end
function Client.now(c: any): number return c.world:unix() + c.skew end
function Client.spawn(c: any, fn: (...any) -> ...any, ...: any): thread return c.host.spawn(fn, ...) end

function Server.client(
	srv: any,
	uid: number,
	options: { skew: number?, name: string?, teleportData: any?, joinData: any? }?
): Client
	if not srv.alive then error(`server:client: server '{srv.name}' has stopped`, util.outside()) end
	local o: any, w = options or {}, srv.world
	local s, id = w.scheduler, w.nextClientId
	w.nextClientId += 1
	local name, td = o.name or `Player_{uid}`, util.copy(o.teleportData)
	local joinData = o.joinData or { SourceGameId = 0, SourcePlaceId = 0, TeleportData = td }
	local skew = if o.skew ~= nil
		then o.skew
		elseif w.mode == "random" then s:pick(SKEWS, "client.skew", SKEW_WEIGHTS)
		else 0
	local pl: any = {
		UserId = uid,
		Name = name,
		DisplayName = name,
		AccountAge = 365,
		Parent = srv.Players,
		Kick = function(p: any, msg: string?) w:kick(srv, p, msg) end,
		GetJoinData = function() return util.copy(joinData) end,
	}
	local cli: any = setmetatable({}, Client)
	cli.id, cli.userId, cli.name, cli.server, cli.world, cli.connected, cli.gone, cli.skew, cli.teleportData, cli.joinData, cli.player =
		id, uid, name, srv, w, true, false, skew, td, joinData, pl
	cli.RunService = newRunService(w, cli, true, function() return srv.studio end)
	cli.remotes = Fabric.attachRemotes(w, srv):forClient(cli)
	cli.host = makePeerHost(w, cli, s:stream(`client/{id}/{uid}`), s:host(cli), { remotes = cli.remotes })
	table.insert(srv.clients, cli)
	local srvEnv: any = rawget(srv, "_env")
	if srvEnv ~= nil and rawget(srvEnv, "_decoratePlayer") ~= nil then
		local envP: any = srvEnv:_decoratePlayer(pl)
		local patched: { [string]: any } = table.clone(rawget(envP, "_methods") or {})
		patched.GetJoinData = function() return util.copy(joinData) end
		rawset(envP, "_methods", patched)
		cli.player = envP
	end
	srv.Players.PlayerAdded:Fire(cli.player)
	Fabric.flushPlayerReceipts(w, srv, uid)
	return cli
end

function Server.join(s: any, uid: number): any return s:client(uid).player end
function Server.leave(s: any, target: any)
	for i = #s.clients, 1, -1 do
		local c = s.clients[i]
		if c == target or c.player == target or c.userId == target then return c:disconnect() end
	end
end
function Client.disconnect(c: any)
	if c.connected then detachClientFromServer(c.world, c.server, c, c.player, true) end
end
Client.leave = Client.disconnect

local function stopServer(srv: any, nextState: "crashed" | "down")
	local w = srv.world
	if srv.state == "crashed" or srv.state == "down" then return end
	srv.alive, srv.state = false, nextState
	if #srv.inflightList > 0 then
		local pending: { any } = table.clone(srv.inflightList)
		table.clear(srv.inflightList)
		for _, e in pending do
			if e.active then
				e.active = false
				if e.mutates then w.pendingCloud = math.max(0, (w.pendingCloud or 0) - 1) end
				if type(e.onCancel) == "function" then (e.onCancel :: () -> ())() end
				if e.mutates and e.run ~= nil then
					w:trace(`late in-flight {e.service}.{e.method} detached from {nextState} {srv.name}`)
					w:detach(w:lateDelay(), function() pcall(e.run, false) end)
				end
			end
		end
	end
	if type(srv.stopFrame) == "function" then (srv.stopFrame :: () -> ())() end
	local remaining: { any } = table.clone(srv.clients)
	table.clear(srv.clients)
	for _, cli in remaining do
		cli.connected, cli.gone = false, true
		w.scheduler:crash(cli)
	end
	if srv._net ~= nil then srv._net.abortDisconnected() end
	for _, sub in w.backing.messaging.subscriptions do
		if sub.server == srv then sub.disconnected = true end
	end
	w.scheduler:crash(srv)
	w:trace(`server {srv.name} {nextState}`)
end

function Server.crash(srv: any) stopServer(srv, "crashed") end

function Server.shutdown(srv: any, deadline: number?)
	if srv.state ~= "up" then return end
	local w, s = srv.world, srv.world.scheduler
	srv.state = "closing"
	w:trace(`server {srv.name} shutdown`)
	for _, cli in table.clone(srv.clients) :: { any } do
		cli:disconnect()
	end
	s:drain()
	local closers: { { fn: () -> () } } = table.clone(srv.closers)
	local srvEnv: any = rawget(srv, "_env")
	local envClosers: any = if srvEnv ~= nil then rawget(srvEnv, "_closers") else nil
	if type(envClosers) == "table" then
		for _, fn in envClosers do
			table.insert(closers, { fn = fn })
		end
	end
	if #closers == 0 then return stopServer(srv, "down") end
	local finished, running = false, #closers
	local function finalize()
		local st: string = srv.state
		if finished or st ~= "closing" then return end
		finished = true
		s:drain()
		stopServer(srv, "down")
	end
	for _, closer in closers do
		s:spawn(srv, function()
			local ok, err = pcall(closer.fn :: () -> ...any)
			running -= 1
			if running == 0 then s:defer(srv, finalize) end
			if not ok then error(err, 0) end
		end)
	end
	local stNow: string = srv.state
	if not finished and stNow == "closing" then s:after(deadline or 30, nil, finalize) end
end

function Server.restart(srv: any): Server
	local w = srv.world
	local cur = w.servers[srv.slot]
	if cur ~= nil and cur ~= srv then
		if srv.autoRestarted and cur.state == "up" then
			srv.autoRestarted = nil
			return cur
		end
		local nxt = cur:restart()
		srv.replacedBy = nxt
		return nxt
	end
	if srv.state == "up" or srv.state == "closing" then srv:crash() end
	local nxt = w:server({
		slot = srv.slot,
		placeId = srv.placeId,
		skew = if srv.pinnedSkew then srv.skew else nil,
		build = srv.build,
		restarts = srv.restarts + 1,
	})
	srv.replacedBy = nxt
	return nxt
end

return table.freeze(World)

--!strict
-- Deterministic multi-peer simulation, VOPR fault injection, and bounded state-space checking (`sert.sim`).

local Fabric = require("@self/fabric")
local Linearize = require("@self/linearize")
local Scheduler = require("./engine/scheduler")
local Spec = require("@self/spec")
local World = require("@self/world")
local corpus = require("./prop/corpus")
local format = require("./core/format")
local prop = require("./prop")
local propInternal = require("./prop/internal")
local registry = require("./core/registry")
local util = require("./core/util")

export type World = World.World
export type Server = World.Server
export type Client = World.Client
export type WorldOptions = World.Options
export type FaultConfig = World.FaultConfig
export type Faults = World.Faults
export type RemoteError = World.RemoteError
export type Command<State, Sut = any, Arg = any, Res = any> = Spec.Command<State, Sut, Arg, Res>
export type Spec<State, Sut = any> = Spec.Spec<State, Sut>
export type TraceStep = Spec.TraceStep
export type BfsOptions = Spec.BfsOptions
export type BfsResult = Spec.BfsResult
export type Operation<Arg = any, Res = any> = Linearize.Operation<Arg, Res>
export type SequentialModel<State, Arg = any, Res = any> = Linearize.SequentialModel<State, Arg, Res>
export type LinearizeResult = Linearize.LinearizeResult
export type Recorder = Linearize.Recorder
export type OperationHandle = Linearize.OperationHandle
export type ExploreOutcome = Scheduler.ExploreOutcome

export type VoprOptions = {
	runs: number?,
	steps: number?,
	minSteps: number?,
	size: number?,
	seed: number?,
	replay: (number | string)?,
	faults: (string | FaultConfig | { [string]: any })?,
	swarm: boolean?,
	converge: boolean?,
	shrinkBudget: registry.ShrinkBudget?,
	timeout: number?,
	capMutant: boolean?,
}
export type CheckOptions = VoprOptions & BfsOptions & { bfs: boolean?, vopr: boolean? }
export type CheckResult = { states: number, depth: number, truncated: boolean, bfs: BfsResult?, cases: number }
export type ExploreOptions = WorldOptions & {
	maxChoices: number?,
	maxRuns: number?,
	maxBranch: number?,
	stateHash: (false | "backing" | ((world: World) -> (string | number)?))?,
	capMutant: boolean?,
}

local MUTANT_SIM_RUNS, MUTANT_SIM_MAX_STATES, MUTANT_SIM_EXPLORE_RUNS = 3, 20, 3

local function isMutantActive(runOptions: registry.RunOptions?, optCap: boolean?): boolean
	if optCap == false then return false end
	return (runOptions ~= nil and (runOptions.mutant ~= nil or runOptions.mutants ~= nil))
		or (registry.isolateDepth == 0 and registry.mutant.get() ~= nil)
end

local function compareTapes(a: { number }?, b: { number }?): number
	if a == nil or b == nil then return 1 end
	if #a ~= #b then return #a - #b end
	for i = 1, #a do
		if a[i] ~= b[i] then return a[i] - b[i] end
	end
	return 0
end

local function decodeLegacyReplayToken(token: string): (number?, number?, { number }?)
	local sStr, zStr, rest = string.match(token, "^v1:(-?%d+):(%d+):(.*)$")
	local seed, size = if sStr then tonumber(sStr) else nil, if zStr then tonumber(zStr) else nil
	if seed == nil or size == nil or rest == nil then return nil, nil, nil end
	local tape: { number } = {}
	if rest ~= "" then
		for _, numStr in string.split(rest, ",") do
			local n = tonumber(numStr)
			if n == nil or n % 1 ~= 0 then return nil, nil, nil end
			table.insert(tape, n)
		end
	end
	return seed, size, tape
end

local function parseVoprReplay(raw: any): corpus.ReplaySpec?
	local parsed = corpus.parseReplay(raw)
	if parsed ~= nil then return parsed end
	if type(raw) == "string" then
		local seed, size, tape = decodeLegacyReplayToken(raw)
		if seed ~= nil and size ~= nil and tape ~= nil then
			return { kind = "tape", seed = seed, size = size, tape = tape } :: corpus.ReplaySpec
		end
	end
	return nil
end

local function formatVoprFailure(
	name: string,
	heading: string,
	errText: string,
	steps: { string }?,
	world: World?,
	token: string
): string
	local lines = { `VOPR counterexample in "{name}": {errText}` }
	if steps ~= nil and #steps > 0 then
		table.insert(lines, heading)
		for _, st in steps do
			table.insert(lines, `  {st}`)
		end
	end
	if world ~= nil then table.insert(lines, world:summary()) end
	table.insert(lines, `Replay: \{ replay = "{token}" \}`)
	return table.concat(lines, "\n")
end

local function executeVoprTrial<State, Sut>(spec: Spec<State, Sut>, opts: VoprOptions, g: any): (World, { string })
	local maxSteps = opts.steps or 25
	local minSteps = math.min(opts.minSteps or 1, maxSteps)
	local wOpts: WorldOptions = if spec.world ~= nil then table.clone(spec.world) else {}
	local s = Scheduler.new({ seed = g.seed or 1, random = true, frame = wOpts.frame, chooser = Scheduler.fromGen(g) })
	wOpts.scheduler, wOpts.mode, wOpts.seed = s, "random", g.seed or 1
	wOpts.faults = if opts.faults ~= nil then opts.faults elseif wOpts.faults ~= nil then wOpts.faults else "vopr"
	if opts.swarm ~= nil then wOpts.swarm = opts.swarm end
	local w, weightedChoices: { { any } } = World.new(wOpts), {}
	for _, name in Spec.commandNames(spec) do
		table.insert(weightedChoices, { math.max(1, math.floor(spec.commands[name].weight or 1)), name } :: { any })
	end
	local stepTrace: { string }, state: State = {}, Spec.deepClone(spec.init())
	local sut: Sut = if spec.setup ~= nil then spec.setup(w) else w :: any

	local okTrial, trialErr = pcall(function()
		Spec.checkInvariants(spec, state, sut, w)
		for stepIdx = 1, g:int(minSteps, maxSteps) do
			if #weightedChoices == 0 then break end
			local chosenName: string?, chosenArg: any, chosenCmd: Command<State, Sut, any, any>? = nil, nil, nil
			for _ = 1, 6 do
				local candName: string = if #weightedChoices == 1
					then weightedChoices[1][2]
					else g:weighted(weightedChoices)
				local cand, arg: any = spec.commands[candName], nil
				if cand.gen ~= nil then
					arg = cand.gen(Spec.deepClone(state), g)
				elseif type(cand.args) == "function" then
					local list = (cand.args :: (State) -> { any })(Spec.deepClone(state))
					if list == nil or #list == 0 then continue end
					arg = g:pick(list)
				elseif type(cand.args) == "table" then
					local list = cand.args :: { any }
					if #list == 0 then continue end
					arg = g:pick(list)
				end
				if cand.pre == nil or cand.pre(state, arg) then
					chosenName, chosenArg, chosenCmd = candName, arg, cand
					break
				end
			end
			if chosenName == nil or chosenCmd == nil then continue end
			local res: any = if chosenCmd.run ~= nil then chosenCmd.run(sut, Spec.deepClone(chosenArg), w) else nil
			s:drain()
			local working = Spec.deepClone(state)
			local produced = chosenCmd.next(working, Spec.deepClone(chosenArg), Spec.deepClone(res))
			state = if produced ~= nil then produced else working
			local projected = if spec.project ~= nil then spec.project(sut, w) else nil
			w:action(chosenName, chosenArg, projected or state, res)
			local argStr = if chosenArg ~= nil then format.repr(chosenArg, 3) else ""
			local resStr = if res ~= nil then ` -> {format.repr(res, 2)}` else ""
			table.insert(stepTrace, `#{stepIdx} {chosenName}({argStr}){resStr}`)
			if chosenCmd.post ~= nil then chosenCmd.post(state, sut, chosenArg, res, w) end
			Spec.checkInvariants(spec, state, sut, w)
			w:maybeCrashStep()
			w:maybeRollingShutdown()
			Spec.checkInvariants(spec, state, sut, w)
		end
		local shouldConverge = if opts.converge ~= nil then opts.converge else spec.converge
		if shouldConverge ~= false then
			if type(spec.converge) == "function" then
				spec.converge(state, sut, w)
			else
				w:converge()
			end
			Spec.checkInvariants(spec, state, sut, w)
		end
		w:assertNoErrors(spec.name or "Sim.vopr")
		w:assertNoRemoteErrors(spec.name or "Sim.vopr")
	end)

	if spec.teardown ~= nil then
		local okTd, tdErr = pcall(spec.teardown :: (...any) -> ...any, sut, w)
		if okTrial and not okTd then
			okTrial, trialErr = false, tdErr
		end
	end
	if not okTrial then error({ err = trialErr, world = w, steps = stepTrace }, 0) end
	return w, stepTrace
end

local function extractErr(raw: any): (string, World?, { string }?)
	local isTbl = type(raw) == "table"
	local errText = format.errorText(if isTbl and raw.err ~= nil then raw.err else raw)
	return errText, if isTbl then raw.world else nil, if isTbl then raw.steps else nil
end

local function runVoprSuite<State, Sut>(
	name: string,
	spec: Spec<State, Sut>,
	options: VoprOptions?,
	runOptions: registry.RunOptions?,
	capMutant: boolean?
): (boolean, string?, number)
	Spec.define(spec)
	local opts: VoprOptions = options or {}
	local size = opts.size or 40
	local replaySpec = if opts.replay ~= nil then opts.replay elseif runOptions ~= nil then runOptions.replay else nil
	local replaySeed: number? = nil
	if replaySpec ~= nil then
		local parsed = parseVoprReplay(replaySpec)
		if parsed == nil then error(`Sim: malformed replay token {format.repr(replaySpec)}`, util.outside()) end
		if parsed.kind == "tape" then
			local ok, raw: any =
				pcall(executeVoprTrial, spec, opts, propInternal.gen(parsed.seed, parsed.size, parsed.tape))
			if ok then return true, nil, 1 end
			local errText, world, steps = extractErr(raw)
			return false, formatVoprFailure(name, "Steps:", errText, steps, world, tostring(replaySpec)), 1
		end
		replaySeed = parsed.seed
	end
	local bestTape: { number }?, bestWorld: World?, bestSteps: { string }?, bestErr: string? = nil, nil, nil, nil
	local runs = opts.runs or 50
	local effectiveCap = capMutant == true and opts.capMutant ~= false
	if effectiveCap and isMutantActive(runOptions, opts.capMutant) then runs = math.min(runs, MUTANT_SIM_RUNS) end
	local effRunOpts: any = if runOptions ~= nil then table.clone(runOptions) else {}
	if replaySeed ~= nil then effRunOpts.replay = replaySeed end

	local res = prop.run(
		name,
		function(g: any)
			local ok, raw: any = pcall(executeVoprTrial, spec, opts, g)
			if not ok then
				local curTape = propInternal.tape(g)
				local msg, w, st = extractErr(raw)
				if bestTape == nil or compareTapes(curTape, bestTape) < 0 then
					bestTape, bestErr, bestWorld, bestSteps = curTape, msg, w, st
				end
				error(msg, 0)
			end
		end,
		{ runs = runs, size = size, seed = opts.seed, shrinkBudget = opts.shrinkBudget },
		effRunOpts,
		effectiveCap,
		name
	)
	if res.ok then return true, nil, res.cases end
	local finalTape = (res :: any).shrunk or bestTape or {}
	local finalSeed = res.seed or opts.seed or 1
	if (res :: any).shrunk ~= nil and compareTapes(bestTape, finalTape) ~= 0 then
		local okRep, rep: any = pcall(executeVoprTrial, spec, opts, propInternal.gen(finalSeed, size, finalTape))
		if not okRep then
			bestErr, bestWorld, bestSteps = extractErr(rep)
		end
	end
	local token = `v1:{finalSeed}:{size}:{table.concat(finalTape, ",")}`
	return false,
		formatVoprFailure(name, "Shrunk steps:", bestErr or res.message or "failed", bestSteps, bestWorld, token),
		res.cases
end

local function makeVoprBranch(target: string?): any
	local function reg(mode: string?, focus: boolean)
		return function<State, Sut>(name: string, spec: Spec<State, Sut>, options: VoprOptions?)
			Spec.define(spec)
			local api: any = if target ~= nil then (registry.api.test :: any)[target] else registry.api.test
			if mode == "skip" then
				api.skip(name)
				return
			end
			local testOpts: registry.TestOptions? = if options ~= nil and options.timeout ~= nil
				then { timeout = options.timeout }
				else nil
			local body = function()
				local ok, report = runVoprSuite(name, spec, options, registry.currentOptions(), true)
				if not ok then error(report or "Sim.vopr failed", 0) end
			end
			if focus then
				api.focus(name, body, testOpts)
			else
				api(name, body, testOpts)
			end
		end
	end
	local fn = reg(nil, false)
	return setmetatable({ skip = reg("skip", false), focus = reg("run", true) }, {
		__call = function(_self: any, name: string, spec: any, options: VoprOptions?) return fn(name, spec, options) end,
	})
end

local voprApi: any = makeVoprBranch(nil)
for _, target in { "roblox", "server", "client" } do
	voprApi[target] = makeVoprBranch(target)
end

local function projectDataModel(node: any): any
	if type(node) ~= "table" or rawget(node, "_destroyed") == true then return nil end
	local cls = node.ClassName or "?"
	local okA, attrs = pcall(function() return node:GetAttributes() end)
	local okT, tags = pcall(function() return node:GetTags() end)
	local okV, val = false, nil :: any
	if string.sub(cls, -5) == "Value" then
		okV, val = pcall(function() return node.Value end)
	end
	local kids: { any } = {}
	for _, ch in rawget(node, "_children") or {} do
		local p = projectDataModel(ch)
		if p ~= nil then table.insert(kids, p) end
	end
	return {
		c = cls,
		n = node.Name or "?",
		a = if okA then attrs else nil,
		t = if okT then tags else nil,
		v = if okV then val else nil,
		k = kids,
	}
end

local function mapTables<T>(list: { any }?, fn: (any) -> T?): { T }
	local out: { T } = {}
	if list == nil then return out end
	for _, item in list do
		if type(item) == "table" then
			local v = fn(item)
			if v ~= nil then table.insert(out, v) end
		end
	end
	return out
end

local function defaultWorldStateHash(world: World): string
	local w: any = world
	local backing: any = w.backing
	local msNow: number = if w.scheduler ~= nil and type(w.scheduler.now) == "number" then w.scheduler.now else 0
	local dsProj: { [any]: any }, msMaps: { [any]: any }, msQueues: { [any]: any } = {}, {}, {}
	local serversProj: { [string]: any }, dmProj: { [string]: any } = {}, {}

	if backing ~= nil and backing.datastore ~= nil and type(backing.datastore.stores) == "table" then
		for id, h in backing.datastore.stores do
			if type(h) == "table" and type(h.data) == "table" then
				local rows: { [any]: any } = {}
				for k, row in h.data do
					rows[k] = if h.ordered and type(row) == "number"
						then row
						elseif type(row) == "table" then {
							v = row.value,
							ver = row.version,
							del = row.deleted == true,
							u = row.userIds,
							m = row.metadata,
						}
						else row
				end
				if next(rows) ~= nil then dsProj[id] = { o = h.ordered == true, r = rows } end
			end
		end
	end
	if backing ~= nil and backing.memorystore ~= nil then
		local ms = backing.memorystore
		if type(ms.now) == "number" then msNow = ms.now end
		for id, m in ms.maps or {} do
			if type(m) == "table" and type(m.data) == "table" then
				local entries: { [any]: any } = {}
				for k, e in m.data do
					if type(e) == "table" and (type(e.expiry) ~= "number" or e.expiry > msNow) then
						local ttl = if type(e.expiry) == "number" then math.round((e.expiry - msNow) * 1e9) else -1
						entries[k] = { v = e.value, sk = e.sortKey, ttl = ttl }
					end
				end
				if next(entries) ~= nil then msMaps[id] = entries end
			end
		end
		for qname, st in ms.queues or {} do
			if type(st) == "table" and type(st.data) == "table" then
				local items = mapTables(st.data, function(it): any
					if type(it.expiry) == "number" and it.expiry <= msNow then return nil end
					return {
						v = it.value,
						p = it.priority,
						vis = type(it.visible) == "number" and it.visible > msNow,
						rc = it.receipt ~= nil,
					}
				end)
				if #items > 0 then msQueues[qname] = items end
			end
		end
	end
	local msgBus: any = if backing ~= nil and type(backing.messaging) == "table" then backing.messaging else nil
	local msgSubs = mapTables(if msgBus then msgBus.subscriptions else nil, function(sub): string?
		if sub.disconnected then return nil end
		return `{tostring(sub.topic)}@{if sub.server then tostring(sub.server.name) else "nil"}`
	end)
	table.sort(msgSubs)
	local msgQueue = mapTables(if msgBus then msgBus.queue else nil, function(msg): any
		if msg.delivered then return nil end
		return { t = msg.topic, o = if msg.origin then msg.origin.name else nil, d = msg.data }
	end)
	for _, srv in w.servers or {} do
		if type(srv) == "table" then
			local name = tostring(srv.name)
			local cliList = mapTables(
				srv.clients,
				function(cli): any return { id = cli.userId or cli.id, conn = cli.connected == true } end
			)
			table.sort(cliList, function(a: any, b: any): boolean return tostring(a.id) < tostring(b.id) end)
			serversProj[name] = { alive = srv.alive == true, st = srv.state, skew = srv.skew or 0, cli = cliList }
			local srvEnv: any = rawget(srv, "_env")
			if srvEnv ~= nil then
				local svcs: { [string]: any } = {}
				for _, svcName in { "ReplicatedStorage", "Workspace", "Players", "ServerStorage" } do
					local okS, svc = pcall(function() return srvEnv:getService(svcName) end)
					if okS and svc ~= nil then svcs[svcName] = projectDataModel(svc) end
				end
				dmProj[name] = svcs
			end
		end
	end
	local inflight: { string } = {}
	for _, pkt in w._inflightRemotes or {} do
		table.insert(inflight, Spec.canonicalize(pkt))
	end
	table.sort(inflight)
	local receipts = mapTables(
		w.receipts,
		function(r): any
			return {
				id = r.purchaseId,
				pl = r.playerId,
				pr = r.productId,
				gr = r.granted == true,
				inf = r.inFlight == true,
				dup = r.duplicatedOnce == true,
				att = r.attempts or 0,
			}
		end
	)
	local partsProj = mapTables(w.partitions, function(p): string?
		if type(p.untilAt) == "number" and p.untilAt <= msNow then return nil end
		local sn = if type(p.server) == "table" then tostring(p.server.name) else tostring(p.server)
		return `{sn}:{if type(p.untilAt) == "number" then math.round((p.untilAt - msNow) * 1e9) else -1}`
	end)
	table.sort(partsProj)
	local kicks = mapTables(
		w.kicks,
		function(k): any
			return {
				s = if type(k.server) == "table" then k.server.name else k.server,
				u = k.userId,
				m = k.message or "",
			}
		end
	)
	local rerrs = mapTables(w.remoteErrors, function(re): any return { p = re.peer, r = re.remote, e = re.err } end)
	return Spec.canonicalize({
		ds = dsProj,
		ms = { m = msMaps, q = msQueues },
		msg = { s = msgSubs, q = msgQueue },
		sched = if w.scheduler ~= nil then w.scheduler:stateDigest() else nil,
		net = { c = w.pendingCloud or 0, r = w.pendingRemotes or 0, p = inflight, s = serversProj },
		obs = {
			rc = receipts,
			pt = partsProj,
			k = kicks,
			re = rerrs,
			act = w.actions or {},
			http = if type(w.http) == "table" then w.http._requests else nil,
			dm = dmProj,
		},
	})
end

local Sim = {
	Scheduler = Scheduler,
	Fabric = Fabric,
	spec = Spec.define,
	verifyTrace = Spec.verifyTrace,
	toItfJson = Spec.toItfJson,
	canonicalize = Spec.canonicalize,
	linearizable = Linearize.linearizable,
	checkLinearizable = Linearize.check,
	recorder = Linearize.recorder,
	vopr = voprApi,
}

function Sim.new(options: WorldOptions?): World return World.new(options) end

function Sim.check<State, Sut>(spec: Spec<State, Sut>, options: CheckOptions?): CheckResult
	Spec.define(spec)
	local o: CheckOptions = options or {}
	local curRunOpts = registry.currentOptions()
	local mutantActive, hasRuntime, hasFinite = isMutantActive(curRunOpts, o.capMutant), spec.setup ~= nil, true
	for _, cmd in next, spec.commands do
		if cmd.run ~= nil then hasRuntime = true end
		if cmd.gen ~= nil and cmd.args == nil then hasFinite = false end
	end
	local bfsRes: BfsResult? = nil
	if if o.bfs ~= nil then o.bfs else (o.replay == nil and hasFinite) then
		local maxStates = if mutantActive then math.min(o.maxStates or 2000, MUTANT_SIM_MAX_STATES) else o.maxStates
		bfsRes = Spec.bfsCheck(spec, { maxStates = maxStates, maxDepth = o.maxDepth })
	end
	local cases = 0
	if if o.vopr ~= nil then o.vopr else (hasRuntime or o.replay ~= nil or o.runs ~= nil) then
		local ok, report, ranCases = runVoprSuite(spec.name or "Sim.check", spec, o, curRunOpts, o.capMutant ~= false)
		cases = ranCases
		if not ok then error(report or "Sim.check failed", util.outside()) end
	end
	return {
		states = if bfsRes ~= nil then bfsRes.visited else 0,
		depth = if bfsRes ~= nil then bfsRes.maxDepthReached else 0,
		truncated = if bfsRes ~= nil then bfsRes.truncated else false,
		bfs = bfsRes,
		cases = cases,
	}
end

function Sim.explore(optsOrName: any, maybeFn: any?, maybeOpts: ExploreOptions?): Scheduler.ExploreOutcome?
	if type(optsOrName) == "string" then
		local bodyFn: (world: World) -> (), opts: ExploreOptions = maybeFn :: any, maybeOpts or {}
		registry.api.test(optsOrName, function() Sim.explore(opts, bodyFn) end)
		return nil
	end
	local opts: ExploreOptions = if type(optsOrName) == "function" then {} :: ExploreOptions else (optsOrName or {})
	local bodyFn: (world: World) -> () = if type(optsOrName) == "function" then optsOrName else maybeFn :: any
	if type(bodyFn) ~= "function" then
		error("Sim.explore: expected callback function (world) -> ()", util.outside())
	end
	local hashOpt = opts.stateHash
	if hashOpt ~= nil and hashOpt ~= false and hashOpt ~= "backing" and type(hashOpt) ~= "function" then
		error('Sim.explore: stateHash must be false, "backing", or a function', util.outside())
	end
	registry.recordAssertion("sim.explore")
	local activeWorld: World? = nil
	local exploreStateHash: (() -> (string | number)?)? = nil
	if hashOpt ~= nil and hashOpt ~= false then
		exploreStateHash = function(): (string | number)?
			local w = activeWorld
			if w == nil then return nil end
			if hashOpt == "backing" then return defaultWorldStateHash(w) end
			local raw = (hashOpt :: (world: World) -> (string | number)?)(w)
			return if raw ~= nil then `{tostring(raw)}|{w.scheduler:stateDigest()}` else nil
		end
	end
	local maxRuns = opts.maxRuns
	if isMutantActive(registry.currentOptions(), opts.capMutant) then
		maxRuns = math.min(maxRuns or 10000, MUTANT_SIM_EXPLORE_RUNS)
	end
	local failedWorld: World? = nil
	local outcome = Scheduler.explore(function(chooser: Scheduler.Chooser)
		activeWorld = nil
		local s = Scheduler.new({ seed = opts.seed or 1, random = true, frame = opts.frame, chooser = chooser })
		local wOpts: WorldOptions = table.clone(opts :: any)
		wOpts.scheduler, wOpts.mode = s, "random"
		if wOpts.coarse == nil then wOpts.coarse = true end
		local w = World.new(wOpts)
		activeWorld = w
		local ok, err = pcall(bodyFn :: (...any) -> ...any, w)
		if ok then
			ok, err = pcall(w.assertNoErrors :: (...any) -> ...any, w, "Sim.explore")
		end
		if ok then
			ok, err = pcall(w.assertNoRemoteErrors :: (...any) -> ...any, w, "Sim.explore")
		end
		if not ok then
			failedWorld = w
			error(err, 0)
		end
	end, { maxChoices = opts.maxChoices, maxRuns = maxRuns, maxBranch = opts.maxBranch, stateHash = exploreStateHash })
	if outcome.failure ~= nil then
		local summaryBlock = if failedWorld ~= nil then `\n{failedWorld:summary()}` else ""
		error(
			`Sim.explore failed on run #{outcome.runs} (choices = \{ {table.concat(outcome.failure.choices, ", ")} \}):\n{format.errorText(
				outcome.failure.error
			)}{summaryBlock}`,
			util.outside()
		)
	end
	return outcome
end

return Sim

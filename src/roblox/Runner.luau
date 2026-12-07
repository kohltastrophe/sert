--!strict
-- Studio and Open Cloud test runner (`sert.roblox.Runner`): per-side registry isolation, DataModel spec discovery,
-- `ModuleScript:Clone()` warm reloads, N-client aggregation, DataModel sweeping, and `LogService` error capture.

local IS_ROBLOX = typeof(game) == "Instance"
local format = require("../core/format")
local registry = require("../core/registry")
local runner = require("../core/runner")
local sweep = require("./sweep")
local util = require("../core/util")

local Runner = {}

export type Context = {
	sert: any,
	config: Config,
	side: string,
	isServer: boolean,
	isClient: boolean,
	isEdit: boolean,
	[string]: any,
}
export type Side = {
	specs: Instance | { Instance } | () -> Instance | { Instance }?,
	context: ((base: Context) -> { [string]: any }?)?,
	setup: ((ctx: Context) -> (() -> ())?)?,
	beforeEach: ((ctx: Context) -> ())?,
	afterEach: ((ctx: Context) -> ())?,
	timeout: number?,
}
export type Request = {
	runId: string?,
	mode: string?,
	filter: string?,
	filters: { string }?,
	names: { string }?,
	grep: string?,
	exclude: string?,
	excludes: { string }?,
	file: string?,
	files: { string }?,
	side: string?,
	sides: { string }?,
	ci: boolean?,
	allowFocused: boolean?,
	allTargets: boolean?,
	seed: number?,
	seeds: { [string]: number }?,
	replay: (number | string)?,
	runs: number?,
	exhaustive: boolean?,
	budget: number?,
	testTimeout: number?,
	timeout: number?,
	deadline: number?,
	repeatCount: number?,
	["repeat"]: number?,
	retry: number?,
	shuffle: boolean?,
	slowest: number?,
	failFast: boolean?,
	compact: boolean?,
	quiet: boolean?,
	list: boolean?,
	sweep: boolean?,
	failOnScriptErrors: boolean?,
	sequential: boolean?,
	readyAttribute: string?,
	readyTimeout: number?,
	device: string?,
	clients: number?,
	command: string?,
	args: { string }?,
}
export type Config = {
	name: string?,
	sert: (ModuleScript | () -> any)?,
	sides: { [string]: Side }?,
	specs: (Instance | { Instance } | () -> Instance | { Instance }?)?,
	order: { string }?,
	clients: number?,
	sweep: boolean?,
	allTargets: boolean?,
	failOnScriptErrors: boolean?,
	sequential: boolean?,
	readyAttribute: string?,
	readyTimeout: number?,
	excludeSweep: { Instance }?,
	requestName: string?,
	resultName: string?,
	clientTimeout: number?,
	command: string?,
	game: any?,
	env: any?,
}
export type FailureEntry = { side: string, name: string, file: string?, message: string }
export type Counts = { passed: number, failed: number, skipped: number, todo: number, total: number }
export type Verdict = {
	runId: string,
	name: string?,
	mode: string?,
	passed: boolean,
	failed: number,
	durationMs: number,
	counts: Counts,
	sides: { [string]: any },
	failures: { FailureEntry },
	loadErrors: { { side: string, spec: string, error: string } },
	seed: number?,
	seeds: { [string]: number }?,
	listed: boolean?,
	reason: string?,
}

local SKIP_CONTAINERS: { [string]: boolean } =
	{ sert = true, Packages = true, DevPackages = true, ServerPackages = true }
local DIRECT_FIELDS = string.split(
	"filters names grep exclude excludes ci allowFocused seed seeds replay runs exhaustive budget retry shuffle slowest failFast compact quiet list",
	" "
)
local COUNT_FIELDS = string.split("passed failed skipped todo total", " ")
local defaultSert: any = nil
local requiredOnce: { [ModuleScript]: boolean } = setmetatable({} :: any, { __mode = "k" }) :: any
local guidSeq, clientBootSettled = 0, false

local function resolveEnvAndGame(cfg: Config?): (any, any)
	local e: any = if cfg ~= nil and cfg.env ~= nil then cfg.env else registry.activeEnv()
	local dm: any = if cfg ~= nil and cfg.game ~= nil
		then cfg.game
		elseif IS_ROBLOX then game
		elseif e ~= nil then e.game
		else nil
	return e, dm
end
local function getService(dm: any, name: string): any
	if dm == nil then return nil end
	local ok, svc = pcall(dm.GetService, dm, name)
	return if ok then svc else nil
end
local function clockMs(e: any): number
	return math.round(
		(if e ~= nil and type(e.clock) == "function" then (e.clock :: (any) -> number)(e) else os.clock()) * 1000
	)
end
local function jsonEncode(dm: any, v: any): string
	local hs = getService(dm, "HttpService")
	return if hs ~= nil then hs:JSONEncode(v) else format.json(v)
end
local function jsonDecode(dm: any, raw: string): (boolean, any)
	local hs = getService(dm, "HttpService")
	if hs ~= nil then return pcall(hs.JSONDecode, hs, raw) end
	return pcall(function(): any return format.jsonDecode(raw) end)
end
local function nextGuid(dm: any): string
	local hs = getService(dm, "HttpService")
	if hs ~= nil then return hs:GenerateGUID(false) end
	guidSeq += 1
	return string.format("00000000-0000-4000-8000-%012x", guidSeq)
end
local function requireMod(e: any, mod: any): any
	if e ~= nil and type(e.require) == "function" then return (e.require :: any)(e, mod) end
	return (require :: any)(mod)
end
local function emit(kind: string, payload: string) registry.output.print(`[sert-{kind}] {payload}`) end
local function errWithStack(e: any): any
	local msg = format.errorText(e)
	local tb = util.cleanTraceback(debug.traceback(), string.match(msg, "^(.-:%d+):"))
	return if tb ~= "" then `{msg}\n   stack:\n{tb}` else msg
end

function Runner.setDefaultSert(sertMod: any) defaultSert = sertMod end
function Runner.marker(tag: string, text: string) emit(`x:{tag}`, text) end
function Runner.phase(where: string, name: string) emit("phase", `{where} {name} {math.round(os.clock() * 1000)}`) end

function Runner.args(waitSeconds: number?, config: Config?): Request?
	local e, dm = resolveEnvAndGame(config)
	if dm == nil then return nil end
	local limit, waited, ws, sts = waitSeconds or 5, 0, getService(dm, "Workspace"), getService(dm, "StudioTestService")
	local tLib: any = if e ~= nil and e.task ~= nil then e.task else task
	while true do
		local preset = if ws ~= nil then ws:GetAttribute("sert_Args") else nil
		if type(preset) == "string" and preset ~= "" then
			local okDec, given = jsonDecode(dm, preset)
			if okDec and type(given) == "table" then return given :: Request end
		end
		if sts ~= nil then
			local okA, val = pcall((sts :: any).GetTestArgs, sts)
			if okA and type(val) == "table" then return val :: Request end
		end
		if waited >= limit or tLib == nil or tLib.wait == nil then return nil end
		local dt: any = (tLib.wait :: (number) -> number)(0.05)
		waited += if type(dt) == "number" then dt else 0.05
	end
end

local function resolveSert(cfg: Config, e: any, dm: any): any
	if type(cfg.sert) == "function" then return (cfg.sert :: () -> any)() end
	if util.typeof(cfg.sert) == "Instance" and (cfg.sert :: any):IsA("ModuleScript") then
		return requireMod(e, cfg.sert)
	end
	if defaultSert ~= nil then return defaultSert end
	local rs = getService(dm, "ReplicatedStorage")
	local cand: any = if rs ~= nil then rs:FindFirstChild("sert") else nil
	if cand ~= nil and cand:IsA("ModuleScript") then return requireMod(e, cand) end
	local root = if IS_ROBLOX and script.Parent ~= nil then script.Parent.Parent else nil
	return if root ~= nil and root:IsA("ModuleScript") then requireMod(e, root) else nil
end

local function relativeSpecPath(mod: ModuleScript, anchor: Instance?, dm: any): string
	local parts: { string }, cur: Instance? = {}, mod
	while cur ~= nil and cur ~= dm do
		table.insert(parts, 1, cur.Name)
		if anchor ~= nil and cur == anchor then break end
		cur = cur.Parent
	end
	if
		anchor == nil
		and #parts >= 3
		and (parts[1] == "ReplicatedStorage" or parts[1] == "ServerScriptService" or parts[1] == "ServerStorage")
	then
		return table.concat(parts, "/", if parts[2] == "Tests" or parts[2] == "Test" then 3 else 2)
	end
	return table.concat(parts, "/")
end

local function matchFile(rel: string, flt: string): boolean
	if flt == "" then return true end
	local nr, nf = string.lower(registry.normalizeSpecFile(rel)), string.lower(registry.normalizeSpecFile(flt))
	return nr == nf or string.lower(rel) == string.lower(flt) or (#nr > #nf and string.sub(nr, -(#nf + 1)) == "/" .. nf)
end
local function matchesReqFiles(rel: string, req: Request): boolean
	if req.file ~= nil and req.file ~= "" and not matchFile(rel, req.file) then return false end
	if req.files ~= nil and #req.files > 0 then
		for _, w in req.files do
			if matchFile(rel, w) then return true end
		end
		return false
	end
	return true
end
local function sideEnabled(name: string, req: Request): boolean
	if req.side ~= nil and req.side ~= "" and req.side ~= "all" and req.side ~= name then return false end
	if req.sides ~= nil and #req.sides > 0 then
		return table.find(req.sides, name) ~= nil or table.find(req.sides, "all") ~= nil
	end
	return true
end

local function discoverSpecs(
	sideDef: Side?,
	cfg: Config,
	isClient: boolean,
	dm: any
): { { mod: ModuleScript, path: string } }
	local out: { { mod: ModuleScript, path: string } }, seen: { [ModuleScript]: boolean } = {}, {}
	local function walk(node: Instance, anchor: Instance?)
		if SKIP_CONTAINERS[node.Name] then return end
		if node:IsA("ModuleScript") then
			local t = string.sub(node.Name, -5)
			if (t == ".spec" or t == "_spec" or t == ".test") and not seen[node] then
				seen[node] = true
				table.insert(out, { mod = node, path = relativeSpecPath(node, anchor, dm) })
			end
		end
		for _, ch in node:GetChildren() do
			if not SKIP_CONTAINERS[ch.Name] then walk(ch, anchor) end
		end
	end
	local explicit: any = if sideDef ~= nil and sideDef.specs ~= nil then sideDef.specs else cfg.specs
	if type(explicit) == "function" then explicit = (explicit :: () -> any)() end
	if explicit ~= nil then
		local items: { any } = if util.typeof(explicit) == "Instance"
			then { explicit }
			elseif type(explicit) == "table" then explicit
			else {}
		for _, item in items do
			if util.typeof(item) == "Instance" then walk(item, item) end
		end
	else
		local svcs: { string } = if isClient
			then { "ReplicatedStorage", "StarterPlayer" }
			else { "ReplicatedStorage", "ServerScriptService", "ServerStorage" }
		for _, sName in svcs do
			local svc = getService(dm, sName)
			if svc ~= nil then walk(svc, nil) end
		end
		if isClient then
			local players = getService(dm, "Players")
			local lp: Player? = if players ~= nil then players.LocalPlayer else nil
			local ps = if lp ~= nil then lp:FindFirstChildOfClass("PlayerScripts") else nil
			if ps ~= nil then walk(ps, nil) end
		end
	end
	table.sort(
		out,
		function(a: { mod: ModuleScript, path: string }, b: { mod: ModuleScript, path: string }) return a.path < b.path end
	)
	return out
end

local function buildRunOptions(
	req: Request,
	cfg: Config,
	targets: { registry.Target },
	markers: boolean
): registry.RunOptions
	local base: any, reqAny: any = if req.args ~= nil and #req.args > 0 then runner.parseCliArgs(req.args) else {}, req
	for _, f in DIRECT_FIELDS do
		if reqAny[f] ~= nil then base[f] = reqAny[f] end
	end
	if req.filter ~= nil and req.filter ~= "" then base.filter = req.filter end
	if req.file ~= nil and req.file ~= "" then base.file = registry.normalizeSpecFile(req.file) end
	if req.files ~= nil then
		local norm: { string } = {}
		for _, f in req.files do
			table.insert(norm, registry.normalizeSpecFile(f))
		end
		base.files = norm
	end
	if (req.testTimeout or req.timeout) ~= nil then base.testTimeout = req.testTimeout or req.timeout end
	if (req.repeatCount or req["repeat"]) ~= nil then base.repeatCount = req.repeatCount or req["repeat"] end
	base.command = if req.command ~= nil then req.command elseif base.command == nil then cfg.command else base.command
	base.targets, base.markers, base.raise = targets, markers, false
	return base :: registry.RunOptions
end

local function isErrorMsgType(t: any, e: any): boolean
	if t == nil then return false end
	if t == "MessageError" or tostring(t) == "Enum.MessageType.MessageError" then return true end
	if e ~= nil and e.Enum ~= nil and e.Enum.MessageType ~= nil and t == e.Enum.MessageType.MessageError then
		return true
	end
	local okE, rbxErr = pcall(function(): any return (Enum :: any).MessageType.MessageError end)
	return okE and t == rbxErr
end

local function connectErrorCapture(dm: any, e: any, sink: { string }): () -> ()
	local conns: { any } = {}
	local seenRaw: { [string]: number } = {}
	local scriptCtx = getService(dm, "ScriptContext")
	if scriptCtx ~= nil and scriptCtx.Error ~= nil and type(scriptCtx.Error.Connect) == "function" then
		local okS, sConn = pcall(scriptCtx.Error.Connect, scriptCtx.Error, function(msg: any, trace: any, src: any)
			local raw = tostring(msg)
			seenRaw[raw] = (seenRaw[raw] or 0) + 1
			local where = if util.typeof(src) == "Instance" then (src :: any):GetFullName() else "?"
			local traceStr = if type(trace) == "string" and trace ~= "" then "\n" .. trace else ""
			table.insert(sink, `{where}: {raw}{traceStr}`)
		end)
		if okS and sConn ~= nil then table.insert(conns, sConn) end
	end
	local logSvc = getService(dm, "LogService")
	if logSvc ~= nil and logSvc.MessageOut ~= nil and type(logSvc.MessageOut.Connect) == "function" then
		local okL, lConn = pcall(logSvc.MessageOut.Connect, logSvc.MessageOut, function(msg: any, mt: any)
			if isErrorMsgType(mt, e) then
				local raw = tostring(msg)
				local count = seenRaw[raw]
				if count ~= nil and count > 0 then
					if count > 1 then
						seenRaw[raw] = count - 1
					else
						seenRaw[raw] = nil
					end
				else
					table.insert(sink, raw)
				end
			end
		end)
		if okL and lConn ~= nil then table.insert(conns, lConn) end
	end
	return function()
		if e ~= nil and type(e.flush) == "function" then pcall(e.flush, e) end
		for _, c in conns do
			pcall(c.Disconnect, c)
		end
	end
end

local function waitForReadyAttribute(dm: any, e: any, attrName: string, timeoutSec: number)
	local players = getService(dm, "Players")
	if players == nil then return end
	local tLib: any = if e ~= nil and e.task ~= nil then e.task else task
	local deadline = clockMs(e) / 1000 + timeoutSec
	local function pickPlayer(): any
		if players.LocalPlayer ~= nil then return players.LocalPlayer end
		local okP, list = pcall(players.GetPlayers, players)
		return if okP and type(list) == "table" then list[1] else nil
	end
	local player: any = pickPlayer()
	while player == nil and clockMs(e) / 1000 < deadline do
		if tLib ~= nil and tLib.wait ~= nil then
			(tLib.wait :: (number) -> any)(0.05)
		else
			break
		end
		player = pickPlayer()
	end
	if player == nil then error(`no player joined within {timeoutSec}s waiting for attribute "{attrName}"`, 0) end
	local targetPlayer: any = player
	while targetPlayer:GetAttribute(attrName) ~= true and clockMs(e) / 1000 < deadline do
		if tLib ~= nil and tLib.wait ~= nil then
			(tLib.wait :: (number) -> any)(0.05)
		else
			break
		end
		if targetPlayer.Parent == nil then
			local replacement = pickPlayer()
			if replacement ~= nil then targetPlayer = replacement end
		end
	end
	if targetPlayer:GetAttribute(attrName) ~= true then
		error(`player attribute "{attrName}" did not become true within {timeoutSec}s`, 0)
	end
end

local function executeSide(
	sideName: string,
	sideDef: Side?,
	cfg: Config,
	req: Request,
	isClient: boolean,
	isEdit: boolean,
	liveMarkers: boolean
): any
	local e, dm = resolveEnvAndGame(cfg)
	local startAt = clockMs(e)
	local allTargets = if req.allTargets ~= nil then req.allTargets else (cfg.allTargets == true)
	local targets: { registry.Target } = if isClient
		then (if allTargets then { "client", "portable" } else { "client" })
		else (if allTargets then { "roblox", "server", "portable" } else { "roblox", "server" })
	local doSweep = if req.sweep ~= nil then req.sweep else (cfg.sweep ~= false)
	local failOnErr = if req.failOnScriptErrors ~= nil
		then req.failOnScriptErrors
		else (cfg.failOnScriptErrors ~= false)
	local readyAttr = if req.readyAttribute ~= nil then req.readyAttribute else cfg.readyAttribute
	local readyTimeout = if req.readyTimeout ~= nil
		then req.readyTimeout
		else (if cfg.readyTimeout ~= nil then cfg.readyTimeout else 60)

	local ctx: Context = {
		sert = resolveSert(cfg, e, dm),
		config = cfg,
		side = sideName,
		isServer = not isClient and not isEdit,
		isClient = isClient,
		isEdit = isEdit,
	}
	local sideState = registry.newState()
	sideState.side = sideName
	local loadErrors: { { side: string, spec: string, error: string } }, failures: { FailureEntry }, scriptErrors: { string } =
		{}, {}, {}
	local teardown: (() -> ())?, runRes: any, stopErrCapture: (() -> ())? = nil, nil, nil
	local function addErr(spec: string, err: any)
		local msg = format.errorText(err)
		table.insert(loadErrors, { side = sideName, spec = spec, error = msg })
		table.insert(failures, { side = sideName, name = spec, file = spec, message = msg })
	end
	if sideDef ~= nil and sideDef.context ~= nil then
		local ctxFn = sideDef.context
		local okCtx, extra = xpcall(function(): any return ctxFn(ctx) end, errWithStack)
		if not okCtx then
			addErr(`<{sideName}.context>`, extra)
		elseif type(extra) == "table" then
			for k, v in extra do
				ctx[k] = v
			end
		end
	end
	if failOnErr and not req.list then stopErrCapture = connectErrorCapture(dm, e, scriptErrors) end

	registry.withState(sideState, function()
		if readyAttr ~= nil and readyAttr ~= "" and not isEdit and not req.list then
			local attrName: string = readyAttr
			local okR, rErr = xpcall(function(): any
				waitForReadyAttribute(dm, e, attrName, readyTimeout)
				return nil
			end, errWithStack)
			if not okR then return addErr(`<{sideName}.ready>`, rErr) end
		end
		if sideDef ~= nil and sideDef.setup ~= nil then
			local setupFn = sideDef.setup
			local okS, res = xpcall(function(): any return setupFn(ctx) end, errWithStack)
			if not okS then return addErr(`<{sideName}.setup>`, res) end
			if type(res) == "function" then teardown = res end
		end
		if sideDef ~= nil then
			for _, hook in { "beforeEach", "afterEach" } do
				local fn: any = (sideDef :: any)[hook]
				if type(fn) == "function" then
					local cb: (Context) -> (), regHook: any = fn, (registry.api :: any)[hook]
					regHook(function() cb(ctx) end)
				end
			end
		end
		local activeSnap: sweep.Snapshot?, prevPost, prevEnv = nil, registry.getPostTestHook(), registry.activeEnv()
		if e ~= nil then registry.setActiveEnv(e) end
		if doSweep and not req.list then
			table.insert(
				sideState.globalHooks.before,
				1,
				function() activeSnap = sweep.snapshot({ gameRoot = dm, exclude = cfg.excludeSweep }) end
			)
			registry.setPostTestHook(function(tc)
				local snap = activeSnap
				activeSnap = nil
				if snap ~= nil then sweep.restore(snap) end
				if prevPost ~= nil then prevPost(tc) end
			end)
		end
		local clones: { ModuleScript } = {}
		for _, entry in discoverSpecs(sideDef, cfg, isClient, dm) do
			if matchesReqFiles(entry.path, req) then
				local loadStart, mod = clockMs(e), entry.mod
				sideState.file = entry.path
				local cl = if requiredOnce[mod] then mod:Clone() else nil
				if cl ~= nil then
					cl.Parent = mod.Parent
					table.insert(clones, cl)
				else
					requiredOnce[mod] = true
				end
				local okReq, exported: any = pcall(requireMod, e, cl or mod)
				if not okReq then
					addErr(entry.path, exported)
				elseif type(exported) == "function" then
					local okFn, fnErr = xpcall(function(): any
						(exported :: (any) -> ())(ctx)
						return nil
					end, errWithStack)
					if not okFn then addErr(entry.path, fnErr) end
				end
				sideState.file = nil
				if liveMarkers then
					emit("file", `{sideName}|{registry.normalizeSpecFile(entry.path)}|{clockMs(e) - loadStart}`)
				end
			end
		end
		if #sideState.tests > 0 then
			local runOpts = buildRunOptions(req, cfg, targets, liveMarkers)
			if sideDef ~= nil and sideDef.timeout ~= nil and runOpts.testTimeout == nil then
				runOpts.testTimeout = sideDef.timeout
			end
			local okRun, resOrErr = pcall(runner.run, runOpts)
			if okRun then
				runRes = resOrErr
			else
				addErr(`<{sideName}.runner>`, resOrErr)
			end
		end
		for _, cl in clones do
			pcall(cl.Destroy, cl)
		end
		if doSweep and not req.list then registry.setPostTestHook(prevPost) end
		if e ~= nil then registry.setActiveEnv(prevEnv) end
		if teardown ~= nil then
			local okTd, tdErr = xpcall(teardown :: () -> ...any, errWithStack)
			if not okTd then addErr(`<{sideName}.teardown>`, tdErr) end
		end
	end)

	if stopErrCapture ~= nil then (stopErrCapture :: () -> ())() end
	if runRes ~= nil and type(runRes.failures) == "table" then
		for _, f in runRes.failures do
			if type(f) == "string" then
				local pName, pMsg = string.match(f, "^(.-): (.*)$")
				table.insert(failures, { side = sideName, name = pName or f, message = pMsg or f })
			elseif type(f) == "table" then
				table.insert(failures, {
					side = sideName,
					name = tostring(f.name or "?"),
					file = f.file,
					message = tostring(f.error or f.err or f.message or "failed"),
				})
			end
		end
	end
	local scriptFail = if #scriptErrors > 0 then 1 else 0
	if scriptFail > 0 then
		local errName, errMsg = `{sideName} · no script errors`, table.concat(scriptErrors, "\n")
		table.insert(failures, { side = sideName, name = errName, message = errMsg })
		if liveMarkers then
			emit("test", jsonEncode(dm, { side = sideName, name = errName, status = "fail", ms = 0, error = errMsg }))
		end
	end
	local passed, skipped, todo =
		if runRes then (runRes.passed or 0) else 0,
		if runRes then (runRes.skipped or 0) else 0,
		if runRes then (runRes.todo or 0) else 0
	local failed = (if runRes then (runRes.failed or 0) else 0) + #loadErrors + scriptFail
	return {
		side = sideName,
		passed = passed,
		failed = failed,
		skipped = skipped,
		todo = todo,
		total = passed + failed + skipped + todo,
		durationMs = clockMs(e) - startAt,
		failures = failures,
		loadErrors = loadErrors,
		seed = if runRes then runRes.seed else nil,
		seeds = if runRes then runRes.seeds else nil,
		registered = #sideState.tests,
		allTargets = allTargets,
	}
end

local function ensureComms(cfg: Config, e: any, dm: any): (StringValue, RemoteEvent)
	local rs = getService(dm, "ReplicatedStorage")
	if rs == nil then error("Runner: ReplicatedStorage is unavailable in active DataModel", 0) end
	local function ensure(name: string, cls: string, initVal: string?): any
		local inst = rs:FindFirstChild(name)
		if inst ~= nil then return inst end
		inst = if e ~= nil and e.Instance ~= nil then e.Instance.new(cls) else Instance.new(cls :: any)
		inst.Name = name
		if initVal ~= nil then inst.Value = initVal end
		inst.Parent = rs
		return inst
	end
	return ensure(cfg.requestName or "sert.Request", "StringValue", "") :: StringValue,
		ensure(cfg.resultName or "sert.Result", "RemoteEvent", nil) :: RemoteEvent
end

local function runSession(
	cfg: Config,
	req: Request,
	body: (e: any, dm: any, runId: string, startAt: number) -> { any }
): Verdict
	local e, dm = resolveEnvAndGame(cfg)
	local runId, startAt = req.runId or nextGuid(dm), clockMs(e)
	req.runId = runId
	emit("run:start", runId)
	local outcomes = body(e, dm, runId, startAt)
	local counts: any = { passed = 0, failed = 0, skipped = 0, todo = 0, total = 0 }
	local sides: { [string]: any }, failures: { FailureEntry }, loadErrors: { { side: string, spec: string, error: string } } =
		{}, {}, {}
	local seeds: { [string]: number }, primarySeed: number?, skippedPortable = {}, req.seed, 0
	for _, o in outcomes do
		if o.registered ~= nil and o.registered > 0 and o.allTargets == false then
			skippedPortable += o.registered
		end
		local cur = sides[o.side] or { passed = 0, failed = 0, skipped = 0, todo = 0, total = 0, durationMs = 0 }
		sides[o.side] = cur
		for _, k in COUNT_FIELDS do
			counts[k] += o[k]
			cur[k] += o[k]
		end
		cur.durationMs = math.max(cur.durationMs, o.durationMs)
		for _, f in o.failures do
			table.insert(failures, f)
		end
		for _, le in o.loadErrors do
			table.insert(loadErrors, le)
		end
		if primarySeed == nil and o.seed ~= nil then primarySeed = o.seed end
		if o.seeds ~= nil then
			for k, v in o.seeds do
				seeds[k] = v
			end
		end
	end
	local listed = req.list == true
	local reason: string? = if listed
		then `listed {counts.total}`
		elseif counts.failed == 0 and counts.passed == 0 then (if skippedPortable > 0
			then `no test ran: 0 tests matched Studio targets ({skippedPortable} registered test(s) skipped because allTargets = false; tag tests with sert.test.server/client/roblox or set allTargets = true)`
			else "no test ran: nothing matched the selection")
		else nil
	local verdict: Verdict = {
		runId = runId,
		name = cfg.name or "sert",
		mode = req.mode,
		passed = if listed then counts.failed == 0 else (counts.failed == 0 and counts.passed > 0),
		failed = counts.failed,
		durationMs = clockMs(e) - startAt,
		counts = counts,
		sides = sides,
		failures = failures,
		loadErrors = loadErrors,
		seed = primarySeed,
		seeds = if next(seeds) ~= nil then seeds else nil,
		listed = if listed then true else nil,
		reason = reason,
	}
	local enc = jsonEncode(dm, verdict)
	emit("result", enc)
	emit("verdict", enc)
	emit("run:end", runId)
	return verdict
end

function Runner.runOnce(config: Config?, request: Request?): Verdict
	local cfg: Config, req: Request = config or {}, if request ~= nil then table.clone(request) else {}
	return runSession(cfg, req, function(e, dm, runId, startAt)
		local numClients = 0
		if sideEnabled("client", req) then
			if req.clients ~= nil or cfg.clients ~= nil then
				numClients = math.max(0, (req.clients or cfg.clients) :: number)
			else
				local rs = getService(dm, "RunService")
				local okR, isRun = pcall(function() return if rs ~= nil then rs:IsRunMode() else false end)
				numClients = if (okR and isRun) or (cfg.sides ~= nil and cfg.sides.client == nil) then 0 else 1
			end
		end
		local isSequential = if req.sequential ~= nil then req.sequential else (cfg.sequential ~= false)
		local failOnErr = if req.failOnScriptErrors ~= nil
			then req.failOnScriptErrors
			else (cfg.failOnScriptErrors ~= false)
		local outcomes: { any }, clientReports: { any }, seenPlayers: { [any]: boolean }, received = {}, {}, {}, 0
		local reqVal, resRemote = ensureComms(cfg, e, dm)
		local clientConn: RBXScriptConnection? = nil
		local stopLateCapture: (() -> ())? = nil
		local function cleanupConns()
			if clientConn ~= nil then
				local c = clientConn
				clientConn = nil
				pcall(c.Disconnect, c)
			end
			if stopLateCapture ~= nil then
				local stopFn = stopLateCapture
				stopLateCapture = nil
				pcall(stopFn)
			end
		end
		local okBody, bodyErr = xpcall(function(): any
			if numClients > 0 then
				clientConn = resRemote.OnServerEvent:Connect(function(player: Player, payload: any)
					if type(payload) ~= "table" or payload.runId ~= runId then return end
					local pAny: any = player
					local pKey: any = if pAny ~= nil then pAny else received + 1
					if seenPlayers[pKey] then return end
					seenPlayers[pKey], received = true, received + 1
					local outcome: any = payload.outcome
					if type(outcome) ~= "table" then return end
					local label = if numClients > 1
						then `client:{if pAny ~= nil then tostring(pAny.Name) else tostring(received)}`
						else "client"
					outcome.side = label
					if type(payload.markerLines) == "table" then
						for _, line in payload.markerLines do
							if type(line) == "string" then
								local tj = string.match(line, "^%[sert%-test%] (.+)$")
								if tj ~= nil then
									local okD, parsed = jsonDecode(dm, tj)
									if okD and type(parsed) == "table" then
										parsed.side = label
										emit("test", jsonEncode(dm, parsed))
									end
								elseif not (req.list and received > 1) then
									registry.output.print(line)
								end
							end
						end
					end
					table.insert(clientReports, outcome)
				end)
				if not isSequential then reqVal.Value = jsonEncode(dm, req) end
			end
			local serverOutcome: any = nil
			if sideEnabled("server", req) then
				serverOutcome = executeSide(
					"server",
					if cfg.sides ~= nil then cfg.sides.server else nil,
					cfg,
					req,
					false,
					false,
					true
				)
				table.insert(outcomes, serverOutcome)
			end
			if numClients > 0 then
				local lateServerErrors: { string } = {}
				if failOnErr and not req.list then stopLateCapture = connectErrorCapture(dm, e, lateServerErrors) end
				if isSequential then reqVal.Value = jsonEncode(dm, req) end
				local tLib: any, timeoutSec =
					if e ~= nil and e.task ~= nil then e.task else task, req.deadline or cfg.clientTimeout or 60
				local deadline = clockMs(e) / 1000 + timeoutSec
				while received < numClients and clockMs(e) / 1000 < deadline do
					if tLib ~= nil and tLib.wait ~= nil then
						(tLib.wait :: (number) -> any)(0.02)
					else
						break
					end
				end
				cleanupConns()
				if #lateServerErrors > 0 then
					local errName = "server · no script errors (during client)"
					local errMsg = table.concat(lateServerErrors, "\n")
					emit(
						"test",
						jsonEncode(dm, { side = "server", name = errName, status = "fail", ms = 0, error = errMsg })
					)
					if serverOutcome ~= nil then
						serverOutcome.failed += 1
						serverOutcome.total += 1
						table.insert(serverOutcome.failures, { side = "server", name = errName, message = errMsg })
					else
						table.insert(outcomes, {
							side = "server",
							passed = 0,
							failed = 1,
							skipped = 0,
							todo = 0,
							total = 1,
							durationMs = clockMs(e) - startAt,
							failures = { { side = "server", name = errName, message = errMsg } },
							loadErrors = {},
						})
					end
				end
				for _, co in clientReports do
					table.insert(outcomes, co)
				end
				if received < numClients then
					local msg =
						`Timed out after {timeoutSec}s waiting for {numClients - received} of {numClients} client report(s)`
					table.insert(outcomes, {
						side = "client",
						passed = 0,
						failed = 1,
						skipped = 0,
						todo = 0,
						total = 1,
						durationMs = clockMs(e) - startAt,
						failures = { { side = "client", name = "<client-handoff>", message = msg } },
						loadErrors = { { side = "client", spec = "<client-handoff>", error = msg } },
					})
				end
			end
			return nil
		end, errWithStack)
		cleanupConns()
		if not okBody then error(bodyErr, 0) end
		return outcomes
	end)
end

function Runner.server(config: Config?): { stop: () -> (), runOnce: (req: Request?) -> Verdict }
	local cfg: Config = config or {}
	local e, dm = resolveEnvAndGame(cfg)
	local tLib: any, reqVal, lastRunId: string? =
		if e ~= nil and e.task ~= nil then e.task else task, ensureComms(cfg, e, dm), nil
	local function dispatch(req: Request, dedupe: boolean): Verdict?
		if dedupe and req.runId ~= nil and req.runId == lastRunId then return nil end
		local r = table.clone(req)
		lastRunId = r.runId or nextGuid(dm)
		r.runId = lastRunId
		return Runner.runOnce(cfg, r)
	end
	local function onVal(raw: string)
		if raw == "" then return end
		local ok, dec = jsonDecode(dm, raw)
		if ok and type(dec) == "table" then dispatch(dec :: Request, true) end
	end
	local conn = reqVal.Changed:Connect(onVal)
	if reqVal.Value ~= "" then
		tLib.spawn(onVal, reqVal.Value)
	else
		tLib.spawn(function()
			local studioReq = Runner.args(5, cfg)
			local verdict = if studioReq ~= nil then dispatch(studioReq, true) else nil
			if verdict ~= nil then
				local sts = getService(dm, "StudioTestService")
				if sts ~= nil then pcall((sts :: any).EndTest, sts, verdict) end
			end
		end)
	end
	return {
		stop = function() conn:Disconnect() end,
		runOnce = function(req: Request?): Verdict return dispatch(req or {}, false) :: Verdict end,
	}
end

function Runner.client(config: Config?): { stop: () -> () }
	local cfg: Config = config or {}
	local e, dm = resolveEnvAndGame(cfg)
	local tLib: any, rs = if e ~= nil and e.task ~= nil then e.task else task, getService(dm, "ReplicatedStorage")
	if rs == nil then error("Runner.client: ReplicatedStorage is unavailable in active DataModel", 0) end
	local reqName, resName = cfg.requestName or "sert.Request", cfg.resultName or "sert.Result"
	local reqVal, resRemote = rs:WaitForChild(reqName, 30) :: StringValue?, rs:WaitForChild(resName, 30) :: RemoteEvent?
	if reqVal == nil or resRemote == nil then
		error(`Runner.client: timed out waiting for ReplicatedStorage.{reqName} / {resName}`, 0)
	end
	local lastRunId: string?, clientSide = nil, if cfg.sides ~= nil then cfg.sides.client else nil
	local function onReq(raw: string)
		if raw == "" then return end
		local okD, req = jsonDecode(dm, raw)
		if
			not okD
			or type(req) ~= "table"
			or req.runId == nil
			or req.runId == lastRunId
			or not sideEnabled("client", req :: Request)
		then
			return
		end
		lastRunId = req.runId
		if not clientBootSettled and IS_ROBLOX then
			clientBootSettled = true
			local runSvc, gs = getService(dm, "RunService"), getService(dm, "GuiService")
			if runSvc ~= nil and runSvc.RenderStepped ~= nil and gs ~= nil then
				local prevY, stable = -1, 0
				for _ = 1, 15 do
					(runSvc.RenderStepped :: any):Wait()
					local okI, tl = pcall(gs.GetGuiInset, gs)
					local curY = if okI and tl ~= nil then tl.Y else 0
					stable = if curY == prevY then stable + 1 else 0
					prevY = curY
					if (curY > 0 and stable >= 2) or stable >= 4 then break end
				end
			end
		end
		local markers: { string }, outcome: any = {}, nil
		for _, line in
			registry.output.capture(
				function() outcome = executeSide("client", clientSide, cfg, req :: Request, true, false, true) end
			)
		do
			if string.match(line, "^%[sert%-") ~= nil then table.insert(markers, line) end
		end
		(resRemote :: RemoteEvent):FireServer({ runId = req.runId, outcome = outcome, markerLines = markers })
	end
	local conn = (reqVal :: StringValue).Changed:Connect(onReq)
	if (reqVal :: StringValue).Value ~= "" then tLib.spawn(onReq, (reqVal :: StringValue).Value) end
	return { stop = function() conn:Disconnect() end }
end

function Runner.edit(config: Config?, requestOrArgs: (Request | { string })?): Verdict
	local cfg: Config = config or {}
	local req: Request
	if type(requestOrArgs) == "table" then
		local hasKey, hasNonNum = false, false
		for k in next, requestOrArgs :: { [any]: any } do
			hasKey = true
			if type(k) ~= "number" then
				hasNonNum = true
				break
			end
		end
		req = if hasKey and not hasNonNum
			then ({ args = requestOrArgs :: { string } } :: any) :: Request
			else table.clone((requestOrArgs :: any) :: Request)
	else
		local sReq = Runner.args(0, cfg)
		req = if sReq ~= nil then table.clone(sReq) else {} :: Request
	end
	if req.mode == nil then req.mode = "edit" end
	return runSession(cfg, req, function()
		local outcomes: { any } = {}
		if cfg.sides ~= nil then
			for _, sName in (cfg.order or { "server", "client" }) :: { string } do
				local sDef = cfg.sides[sName]
				if sDef ~= nil and sideEnabled(sName, req) then
					table.insert(outcomes, executeSide(sName, sDef, cfg, req, sName == "client", true, true))
				end
			end
		else
			local editReq: Request = table.clone(req)
			if editReq.allTargets == nil then editReq.allTargets = true end
			table.insert(outcomes, executeSide("edit", nil, cfg, editReq, false, true, true))
		end
		return outcomes
	end)
end

function Runner.cloud(config: Config?, request: Request?): Verdict
	local req: Request = if request ~= nil then table.clone(request) else {}
	req.clients, req.mode = 0, req.mode or "cloud"
	return Runner.runOnce(config or {}, req)
end

return Runner

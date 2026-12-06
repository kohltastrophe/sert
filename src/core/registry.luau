--!strict
-- Test registry (`core/registry`): unified namespace builder, hooks, output sinks, state stack, yield drivers, and mutants.
local format = require("./format")
local mutantSlot = require("./mutant")
local util = require("./util")

export type Target = "portable" | "roblox" | "server" | "client"
export type Mode = "run" | "skip"
export type Shard = {
	name: string,
	index: number,
	count: number,
	runLimit: number?,
	only: { string }?,
	except: { string }?,
}
export type ShrinkBudget = { tries: number?, seconds: number? }
export type RunOptions = {
	filter: string?,
	grep: string?,
	greps: { string }?,
	filters: { string }?,
	names: { string }?,
	exclude: string?,
	excludes: { string }?,
	file: string?,
	files: { string }?,
	targets: { Target }?,
	allTargets: boolean?,
	ci: boolean?,
	allowFocused: boolean?,
	seed: number?,
	replay: (number | string)?,
	seeds: { [string]: number }?,
	runs: number?,
	exhaustive: boolean?,
	budget: number?,
	testTimeout: number?,
	timeout: number?,
	repeatCount: number?,
	retry: number?,
	shuffle: boolean?,
	slowest: number?,
	failFast: boolean?,
	quiet: boolean?,
	silent: boolean?,
	compact: boolean?,
	markers: boolean?,
	list: boolean?,
	shard: (Shard | boolean)?,
	command: string?,
	sweep: boolean?,
	raise: boolean?,
	requireTests: boolean?,
	mutant: number?,
	mutants: { number }?,
	mutantTests: { [number]: { number } }?,
	traceMutants: boolean?,
	updateSnapshots: boolean?,
	strictAssertions: boolean?,
	regressions: { [string]: { string } }?,
	snapshots: { [string]: { [string]: string } }?,
	bench: boolean?,
}
export type SkipReason = "explicit" | "roblox" | "server" | "client"
export type SkippedByReason = { explicit: number, roblox: number, server: number, client: number }
export type TautologyRecord = { test: string, kind: string, reason: string, file: string? }
export type AssertionTracker = any
export type BenchContext = {
	iter: (self: BenchContext, fn: () -> ()) -> (),
	stopTimer: (self: BenchContext) -> (),
	startTimer: (self: BenchContext) -> (),
	bytes: (self: BenchContext, n: number) -> (),
}
export type BenchOptions = typeof(table.freeze({} :: {
	target: Target?,
	skip: boolean?,
	focus: boolean?,
	file: string?,
	timeout: number?,
	warmup: number?,
	samples: number?,
	iterations: number?,
	bytes: number?,
}))
export type BenchEntry = any
export type TestContext = typeof(table.freeze(
	{} :: { name: string, file: string, target: Target, defer: (self: any, fn: () -> ...any) -> () }
))
export type TestFn = (ctx: TestContext) -> ...any
export type HookFn = () -> ...any
export type TestOptions = typeof(table.freeze({} :: {
	timeout: number?,
	skip: boolean?,
	focus: boolean?,
	file: string?,
	target: Target?,
	smoke: boolean?,
	tags: { string }?,
}))
export type DescribeOptions = typeof(table.freeze(
	{} :: { separator: string?, file: string?, target: Target?, skip: boolean?, focus: boolean? }
))
export type PropExecResult = any
export type ExhaustiveOption = typeof(table.freeze({} :: { size: number }))
export type PropAttachment = any
export type Hooks = any
export type Scope = any
export type Test = any
export type Current = any
export type Setup = { beforeAll: HookFn?, afterAll: HookFn?, beforeEach: HookFn?, afterEach: HookFn? }
export type EachFormat<T> = string | ((case: T, index: number) -> string)
export type TestEachFn = <T>(
	cases: { T }
) -> (fmt: EachFormat<T>, fn: (case: T, ctx: TestContext) -> (), options: TestOptions?) -> ()
export type TestEachTupleFn = (
	tuples: { { any } }
) -> (fmt: EachFormat<{ any }>, fn: (...any) -> (), options: TestOptions?) -> ()
export type TestSkipApi = typeof(setmetatable(
	{} :: { each: TestEachFn, eachTuple: TestEachTupleFn },
	{} :: { __call: (self: any, name: string, fn: TestFn?, options: TestOptions?) -> () }
))
export type TestFocusApi = typeof(setmetatable(
	{} :: { each: TestEachFn, eachTuple: TestEachTupleFn },
	{} :: { __call: (self: any, name: string, fn: TestFn, options: TestOptions?) -> () }
))
export type TargetTestApi = typeof(setmetatable(
	{} :: { skip: TestSkipApi, focus: TestFocusApi, each: TestEachFn, eachTuple: TestEachTupleFn },
	{} :: { __call: (self: any, name: string, fn: TestFn, options: TestOptions?) -> () }
))
export type TestApi = typeof(setmetatable(
	{} :: {
		skip: TestSkipApi,
		focus: TestFocusApi,
		each: TestEachFn,
		eachTuple: TestEachTupleFn,
		roblox: TargetTestApi,
		server: TargetTestApi,
		client: TargetTestApi,
	},
	{} :: { __call: (self: any, name: string, fn: TestFn, options: TestOptions?) -> () }
))
export type DescribeEachFn = <T>(
	cases: { T }
) -> (fmt: EachFormat<T>, fn: (case: T) -> (), options: DescribeOptions?) -> ()
export type DescribeEachTupleFn = (
	tuples: { { any } }
) -> (fmt: EachFormat<{ any }>, fn: (...any) -> (), options: DescribeOptions?) -> ()
export type DescribeSkipApi = typeof(setmetatable(
	{} :: { each: DescribeEachFn, eachTuple: DescribeEachTupleFn },
	{} :: { __call: (self: any, prefix: string, fn: (() -> ())?, options: DescribeOptions?) -> () }
))
export type DescribeFocusApi = typeof(setmetatable(
	{} :: { each: DescribeEachFn, eachTuple: DescribeEachTupleFn },
	{} :: { __call: (self: any, prefix: string, fn: () -> (), options: DescribeOptions?) -> () }
))
export type TargetDescribeApi = typeof(setmetatable(
	{} :: { skip: DescribeSkipApi, focus: DescribeFocusApi, each: DescribeEachFn, eachTuple: DescribeEachTupleFn },
	{} :: { __call: (self: any, prefix: string, fn: () -> (), options: DescribeOptions?) -> () }
))
export type DescribeApi = typeof(setmetatable(
	{} :: {
		skip: DescribeSkipApi,
		focus: DescribeFocusApi,
		each: DescribeEachFn,
		eachTuple: DescribeEachTupleFn,
		roblox: TargetDescribeApi,
		server: TargetDescribeApi,
		client: TargetDescribeApi,
	},
	{} :: { __call: (self: any, prefix: string, fn: () -> (), options: DescribeOptions?) -> () }
))
export type YieldDriver = (thread: thread, timeout: number) -> (boolean, any)
export type PostTestHook = (ctx: TestContext) -> ()
export type State = any
export type EachSpec = {
	withExtraArg: boolean,
	allowNilSkip: boolean,
	checkOpts: (string, any) -> (),
	emit: (string, any, any, Target?, Mode?, boolean) -> (),
}
export type NamespaceSpec = {
	prefix: string,
	register: (string, any, any, any, Target?, Mode?, boolean) -> (),
	each: EachSpec?,
	makeEach: ((string, Target?, Mode?, boolean) -> any)?,
	makeEachTuple: ((string, Target?, Mode?, boolean) -> any)?,
	targets: boolean?,
}

local function failOut(msg: string): never error(msg, util.outside()) end

-- selene: allow(global_usage)
local SHARED_G: any = if type(_G) == "table" and not table.isfrozen(_G) then _G else setmetatable({}, { __index = _G })
local waitCount, waitMutant: any = 0, nil
local mutant = {
	_sharedG = SHARED_G,
	_slot = mutantSlot,
	installCallerGlobals = nil :: (() -> ())?,
	parsed = nil :: any,
	parsedTrace = nil :: any,
	traceLoadHits = nil :: { [number]: boolean }?,
}
local function installGlobals()
	local fn: (() -> ())? = mutant.installCallerGlobals
	if mutantSlot.robloxGlobals and fn ~= nil then fn() end
end
function mutant.get(): number?
	local id = if type(mutantSlot.id) == "number" and mutantSlot.id > 0
		then mutantSlot.id
		else rawget(SHARED_G, "__SERT_MUTANT")
	return if type(id) == "number" and id > 0 then id else nil
end
function mutant.set(id: number?)
	local n = if id ~= nil and id > 0 then id else 0
	mutantSlot.id, mutantSlot.hits = n, nil
	rawset(SHARED_G, "__SERT_MUTANT", if n > 0 then n else nil)
end
function mutant.setTrace(active: boolean, hits: { [number]: boolean }?)
	mutantSlot.id, mutantSlot.hits = if active then -1 else 0, if active then hits else nil
	rawset(SHARED_G, "__SERT_MUTANT", nil)
end
function mutant.waitGuard()
	local cur = mutant.get() or 0
	if cur <= 0 then return end
	if cur ~= waitMutant then
		waitMutant, waitCount = cur, 0
	end
	waitCount += 1
	if waitCount > 25000 then error("sert.env: task.wait loop limit exceeded during mutation test", 0) end
end

local function emptyHooks(): Hooks return { beforeAll = {}, afterAll = {}, before = {}, after = {} } end
local function freshState(): State
	return {
		tests = {},
		globalHooks = emptyHooks(),
		fileHooks = {},
		fileOrder = {},
		testFiles = {},
		focusing = false,
		scopes = {},
		loaded = {},
		benchmarks = {},
		benchFocusing = false,
	}
end

type Sink = (kind: "print" | "warn", line: string) -> ()
local sinks: { Sink }, FLUSH_PAD, NOOP_SINK: Sink, output = {}, string.rep(" ", 8192), function() end, {}
function output.join(...: any): string
	local n = select("#", ...)
	local p = table.create(n)
	for i = 1, n do
		local ok, t = pcall(tostring, (select(i, ...)))
		p[i] = if ok then t else "<unprintable>"
	end
	return table.concat(p, " ")
end
local function emitOut(kind: "print" | "warn", flush: boolean, ...: any)
	local s = sinks[#sinks]
	if s then
		s(kind, output.join(...))
	elseif flush then
		print(output.join(...) .. FLUSH_PAD)
	elseif kind == "warn" then
		((if (warn :: any) == nil then print else warn) :: (...any) -> ())(...)
	else
		print(...)
	end
end
function output.print(...: any) emitOut("print", false, ...) end
function output.printFlush(...: any) emitOut("print", true, ...) end
function output.warn(...: any) emitOut("warn", false, ...) end
local function within<T...>(sink: Sink, fn: (T...) -> ...any, ...: T...): { n: number, [number]: any }
	sinks[#sinks + 1] = sink
	local res = table.pack(pcall(fn, ...))
	for i = #sinks, 1, -1 do
		if sinks[i] == sink then
			table.remove(sinks, i)
			break
		end
	end
	if not res[1] then error(res[2], 0) end
	return res
end
function output.quiet<T...>(fn: (T...) -> ...any, ...: T...): ...any
	local r = within(NOOP_SINK, fn, ...)
	return table.unpack(r, 2, r.n)
end
function output.capture<T...>(fn: (T...) -> ...any, ...: T...): { string }
	local lines = {}
	within(function(_, line) lines[#lines + 1] = line end, fn, ...)
	return lines
end
function output.marker(line: string)
	for i = #sinks, 1, -1 do
		if sinks[i] ~= NOOP_SINK then return sinks[i]("print", line) end
	end
	print(line)
end
function output.depth(): number return #sinks end
function output.trim(depth: number)
	while #sinks > depth do
		sinks[#sinks] = nil
	end
end

local activeState: State, yieldDriver: YieldDriver?, postTestHook: PostTestHook? = freshState(), nil, nil
local activeEnvRef: { [number]: any } = setmetatable({}, { __mode = "v" }) :: any
local stateStack: { State } = {}
local registry = { output = output, mutant = mutant, state = activeState, isolateDepth = 0 }

function registry.newState(): State return freshState() end
function registry.stateDepth(): number return #stateStack end
function registry.withState<T...>(nextState: State, fn: () -> T...): T...
	local prev = activeState
	stateStack[#stateStack + 1], activeState, registry.state = prev, nextState, nextState
	local res = table.pack(pcall(fn :: () -> ...any))
	stateStack[#stateStack], activeState, registry.state = nil, prev, prev
	if not res[1] then error(res[2], 0) end
	return (table.unpack :: any)(res, 2, res.n)
end
local function copyState(target: State, from: State)
	table.clear(target)
	for k, v in next, from do
		target[k] = v
	end
end
function registry.replaceState(from: State) copyState(activeState, from) end
function registry.restoreState(target: State, from: State, stackDepth: number)
	while #stateStack > stackDepth do
		stateStack[#stateStack] = nil
	end
	activeState, registry.state = target, target
	copyState(target, from)
end
function registry.setYieldDriver(d: YieldDriver?) yieldDriver = d end
function registry.getYieldDriver(): YieldDriver? return yieldDriver end
function registry.setPostTestHook(h: PostTestHook?) postTestHook = h end
function registry.getPostTestHook(): PostTestHook? return postTestHook end
function registry.activeEnv(): any return activeEnvRef[1] end
function registry.setActiveEnv(env: any) activeEnvRef[1] = env end
function registry.beginEnvScope(): () -> ()
	local o = activeEnvRef[1]
	activeEnvRef[1] = nil
	return function() activeEnvRef[1] = o end
end

function registry.normalizeSpecFile(path: string): string
	local c = string.gsub(string.gsub(path, "^[@=]", ""), "%.luau?$", "")
	return (string.gsub(string.gsub(string.gsub(c, "\\", "/"), "^%./", ""), "%.spec$", ""))
end
function registry.normalizeWantedFiles(files: { string }?): { string }?
	if files == nil or #files == 0 then return nil end
	local out: { string } = table.create(#files) :: any
	for i, f in files do
		out[i] = string.lower(registry.normalizeSpecFile(f))
	end
	return out
end
function registry.fileMatches(file: string, wanted: { string }?): boolean
	if wanted == nil then return true end
	local norm = string.lower(registry.normalizeSpecFile(file))
	local base = string.match(norm, "[^/]+$") or norm
	for _, w in wanted do
		if norm == w or base == w or string.sub(norm, -#w - 1) == "/" .. w then return true end
	end
	return false
end
local function specFile(): string
	if activeState.file ~= nil then return registry.normalizeSpecFile(activeState.file) end
	for lvl = 2, 64 do
		local src = debug.info(lvl, "s")
		if src == nil then break end
		if not util.internal(src) then return registry.normalizeSpecFile(src) end
	end
	return "?"
end

local TEST_OPTIONS = string.split("file focus skip smoke tags target timeout", " ")
local DESCRIBE_OPTIONS = string.split("file focus separator skip target", " ")
local BENCH_OPTIONS = string.split("bytes file focus iterations samples skip target timeout warmup", " ")
local RUN_OPTIONS = string.split(
	"allTargets allowFocused bench budget ci command compact exclude excludes exhaustive failFast file files filter filters grep greps list markers mutant mutants mutantTests names quiet raise regressions repeatCount replay requireTests retry runs seed seeds shard shuffle silent slowest snapshots strictAssertions sweep targets testTimeout timeout traceMutants updateSnapshots",
	" "
)
local VALID_TARGETS = util.toSet({ "portable", "roblox", "server", "client" })
local SETUP_HOOKS = string.split("afterAll afterEach beforeAll beforeEach", " ")
registry.TEST_OPTIONS, registry.DESCRIBE_OPTIONS, registry.BENCH_OPTIONS, registry.RUN_OPTIONS =
	TEST_OPTIONS, DESCRIBE_OPTIONS, BENCH_OPTIONS, RUN_OPTIONS

local function label(apiName: string, name: any): string
	return if type(name) == "string" then `sert.{apiName}("{name}")` else `sert.{apiName}`
end
function registry.checkName(apiName: string, name: any)
	if type(name) ~= "string" then failOut(`sert.{apiName}: expected a name string, got {util.typeof(name)}`) end
end
function registry.checkFn(apiName: string, name: any, fn: any, options: any, usage: string?)
	if type(fn) == "function" then return end
	if usage ~= nil and type(options) == "function" then
		failOut(`{label(apiName, name)}: pass the function before the options: sert.{apiName}{usage}`)
	end
	failOut(`{label(apiName, name)}: expected a function, got {util.typeof(fn)}`)
end
function registry.checkKeys(where: string, what: string, given: any, keys: { string })
	if given == nil then return end
	if type(given) ~= "table" then failOut(`{where}: expected a table of {what}s, got {util.typeof(given)}`) end
	for key in next, given :: { [any]: any } do
		if table.find(keys, key) == nil then
			failOut(`{where}: unknown {what} {format.repr(key)} ({what}s: {table.concat(keys, ", ")})`)
		end
	end
end
local function checkTarget(where: string, target: any)
	if target ~= nil and (type(target) ~= "string" or not VALID_TARGETS[target]) then
		failOut(`{where}: invalid target {format.repr(target)} (expected portable, roblox, server, or client)`)
	end
end
local function qualify(name: string): string
	local s = activeState.scopes[#activeState.scopes]
	return if s == nil then name else s.name .. s.separator .. name
end
local NOOP_TEST: TestFn, NOOP_DESCRIBE = function() end, function() end
local function fileKey(file: string, side: string?): string return if side ~= nil then `{side}/{file}` else file end

local function buildEntry(name: string, fn: any, mode: Mode, eTgt: Target?, eFocus: boolean, opts: any): any
	local effMode: Mode = if opts ~= nil and opts.skip == true then "skip" else mode
	local focused, inhTgt: Target?, scopeFile: string? = eFocus or (opts ~= nil and opts.focus == true), nil, nil
	for _, s in activeState.scopes do
		if s.mode == "skip" then
			effMode = "skip"
		elseif s.mode == "focus" then
			focused = true
		end
		inhTgt, scopeFile = s.target or inhTgt, s.file or scopeFile
	end
	local tgt: Target = eTgt or (if opts ~= nil then opts.target else nil) or inhTgt or "portable"
	local nf: string? = if opts ~= nil and opts.file ~= nil then opts.file else scopeFile
	local file = if type(nf) == "string" then registry.normalizeSpecFile(nf) else specFile()
	installGlobals()
	activeState.testFiles[fileKey(file, activeState.side)] = true
	return {
		name = qualify(name),
		fn = fn,
		mode = effMode,
		target = tgt,
		focused = focused,
		file = file,
		side = activeState.side,
		scopes = table.clone(activeState.scopes),
	}
end

function registry.registerEntry(
	name: string,
	fn: TestFn,
	mode: Mode,
	eTgt: Target?,
	eFocus: boolean,
	opts: TestOptions?,
	propInfo: PropAttachment?
): Test
	if activeState.running ~= nil then failOut("cannot register a new test inside a running test") end
	if opts ~= nil and opts.smoke ~= nil and type(opts.smoke) ~= "boolean" then
		failOut(`{label("test", name)}: smoke must be a boolean, got {util.typeof(opts.smoke)}`)
	end
	local tagsCopy: { string }? = nil
	if opts ~= nil and opts.tags ~= nil then
		if type(opts.tags) ~= "table" then
			failOut(`{label("test", name)}: tags must be a table of strings, got {util.typeof(opts.tags)}`)
		end
		tagsCopy = {}
		for i, tag in opts.tags :: { [any]: any } do
			if type(i) ~= "number" or type(tag) ~= "string" then
				failOut(`{label("test", name)}: tags[{tostring(i)}] must be a string`)
			end
			(tagsCopy :: { string })[i] = tag
		end
	end
	local e = buildEntry(name, fn, mode, eTgt, eFocus, opts)
	if e.focused and e.mode ~= "skip" then activeState.focusing = true end
	e.timeout, e.smoke, e.tags, e.prop =
		if opts ~= nil then opts.timeout else nil,
		if opts ~= nil and opts.smoke == true then true else nil,
		tagsCopy,
		propInfo
	if propInfo ~= nil then propInfo.name = e.name end
	activeState.tests[#activeState.tests + 1] = e
	return e
end

function registry.registerBench(name: string, fn: (b: BenchContext) -> (), opts: BenchOptions?): BenchEntry
	if activeState.running ~= nil then failOut("cannot register a new benchmark inside a running test") end
	registry.checkName("bench", name)
	registry.checkFn("bench", name, fn, opts, "(name, fn, opts?)")
	registry.checkKeys(label("bench", name), "option", opts, BENCH_OPTIONS)
	if opts ~= nil then checkTarget(label("bench", name), opts.target) end
	local e = buildEntry(name, fn, "run", nil, false, opts)
	if e.focused and e.mode ~= "skip" then activeState.benchFocusing = true end
	e.options = if opts ~= nil then table.clone(opts) else nil
	activeState.benchmarks[#activeState.benchmarks + 1] = e
	return e
end

function registry.beginTestAssertions(): AssertionTracker
	local t = { count = 0, kinds = {}, tautologies = {}, inlineOrdinals = {}, fileOrdinal = 0 }
	activeState.assertions = t
	return t
end
function registry.endTestAssertions(): AssertionTracker?
	local c = activeState.assertions
	activeState.assertions = nil
	return c
end
function registry.activeTestAssertions(): AssertionTracker? return activeState.assertions end
local function activeTracker(): (State, AssertionTracker?)
	if activeState.assertions ~= nil then return activeState, activeState.assertions end
	for i = #stateStack, 1, -1 do
		if stateStack[i].assertions ~= nil then return stateStack[i], stateStack[i].assertions end
	end
	return activeState, nil
end
function registry.recordFailureDiff(expected: any, actual: any)
	local _, t = activeTracker()
	if t ~= nil then t.lastFailureDiff = { expected = expected, actual = actual } end
end
function registry.recordAssertion(kind: string, tautology: string?)
	local owner, t = activeTracker()
	if t == nil then return end
	t.count, t.kinds[kind] = t.count + 1, (t.kinds[kind] or 0) + 1
	if tautology ~= nil and tautology ~= "" then
		local cur = owner.running
		t.tautologies[#t.tautologies + 1] = {
			test = if cur ~= nil then cur.name else "?",
			kind = kind,
			reason = tautology,
			file = if cur ~= nil then cur.file else nil,
		}
	end
end
function registry.nextInlineSnapshotOrdinal(file: string, line: number): number
	local t = activeState.assertions
	if t == nil then return 1 end
	local k = `{file}:{line}`
	t.inlineOrdinals[k] = (t.inlineOrdinals[k] or 0) + 1
	return t.inlineOrdinals[k]
end
function registry.nextFileSnapshotOrdinal(): number
	local t = activeState.assertions
	if t == nil then return 1 end
	t.fileOrdinal += 1
	return t.fileOrdinal
end
function registry.emptySkippedByReason(): SkippedByReason return { explicit = 0, roblox = 0, server = 0, client = 0 } end
function registry.skipReason(test: Test): SkipReason
	if test.mode == "skip" then return "explicit" end
	local t = test.target
	return if t == "server" or t == "client" or t == "roblox" then t :: SkipReason else "explicit"
end
function registry.inline(): boolean return activeState.running ~= nil end
function registry.currentRun(): Current? return activeState.running end
function registry.currentOptions(): RunOptions? return activeState.options end
function registry.recordInlineSeed(key: string, seed: number)
	if activeState.inlineSeeds ~= nil then activeState.inlineSeeds[key] = seed end
end

function registry.formatEachTitle(fmt: any, rawCase: any, isTuple: boolean, tupleCount: number, index: number): string
	if type(fmt) == "function" then
		local ok, custom = pcall(fmt, rawCase, index)
		if not ok then failOut(`each format callback raised: {format.errorText(custom)}`) end
		return tostring(custom)
	end
	if type(fmt) ~= "string" then failOut(`each: expected format string or function, got {util.typeof(fmt)}`) end
	if string.find(fmt, "%%[^%%]") ~= nil then
		local args: { any } = {}
		if isTuple and type(rawCase) == "table" then
			for i = 1, tupleCount do
				local v = rawCase[i]
				args[i] = if type(v) == "string" or type(v) == "number" then v else format.repr(v)
			end
		else
			args[1], args[2] =
				if type(rawCase) == "string" or type(rawCase) == "number" then rawCase else format.repr(rawCase), index
		end
		local ok, formatted = pcall(string.format, fmt, table.unpack(args, 1, #args))
		if ok and type(formatted) == "string" then return formatted end
	end
	if not isTuple and type(rawCase) == "table" and rawget(rawCase, "name") ~= nil then
		return `{fmt} · {tostring(rawget(rawCase, "name"))}`
	end
	return `{fmt} [{index}]`
end

function registry.makeEach(
	prefix: string,
	isTuple: boolean,
	withExtra: boolean,
	allowNil: boolean,
	checkOpts: (string, any) -> (),
	emit: (string, any, any) -> ()
): (any) -> (any, any, any) -> ()
	local noun, usage, fullApi =
		if isTuple then "tuple rows" else "cases",
		if isTuple then "(tuples)(fmt, fn, opts?)" else "(cases)(fmt, fn, opts?)",
		`{prefix}.{if isTuple then "eachTuple" else "each"}`
	return function(cases: any)
		if type(cases) ~= "table" then
			failOut(`sert.{fullApi}: expected a table of {noun}, got {util.typeof(cases)}`)
		end
		if #cases == 0 and next(cases :: { [any]: any }) ~= nil then
			failOut(`sert.{fullApi}: expected a 1-indexed array of {noun}, got a keyed dictionary`)
		end
		return function(fmt: any, fn: any, options: any)
			if not allowNil or fn ~= nil then registry.checkFn(fullApi, fmt, fn, options, usage) end
			checkOpts(`sert.{fullApi}`, options)
			local fnCall: ((...any) -> ())? = fn
			for i = 1, #cases do
				local item, rLen = cases[i], 1
				if isTuple then
					if type(item) ~= "table" then
						failOut(`sert.{fullApi}: row {i} must be a table, got {util.typeof(item)}`)
					end
					rLen = if type(rawget(item, "n")) == "number" then rawget(item, "n") :: number else #item
				end
				local body: any = nil
				if fnCall ~= nil then
					if isTuple and withExtra then
						body = function(ex: any)
							local u = table.move(item, 1, rLen, 1, {})
							u[rLen + 1] = ex
							fnCall(table.unpack(u, 1, rLen + 1))
						end
					elseif isTuple then
						body = function() fnCall(table.unpack(item, 1, rLen)) end
					elseif withExtra then
						body = function(ex: any) fnCall(item, ex) end
					else
						body = function() fnCall(item) end
					end
				end
				emit(registry.formatEachTitle(fmt, item, isTuple, rLen, i), body, options)
			end
		end
	end
end

function registry.buildNamespace(spec: NamespaceSpec): any
	local regFn, eachSpec = spec.register, spec.each
	local function buildLevel(p: string, tgt: Target?, mode: Mode?, focus: boolean): any
		local ns: { [string]: any } = {}
		if eachSpec ~= nil then
			local es = eachSpec
			local emitB = function(t: string, b: any, o: any) es.emit(t, b, o, tgt, mode, focus) end
			local allowNil = es.allowNilSkip and mode == "skip"
			ns.each = registry.makeEach(p, false, es.withExtraArg, allowNil, es.checkOpts, emitB)
			ns.eachTuple = registry.makeEach(p, true, es.withExtraArg, allowNil, es.checkOpts, emitB)
		else
			if spec.makeEach ~= nil then ns.each = spec.makeEach(p, tgt, mode, focus) end
			if spec.makeEachTuple ~= nil then ns.eachTuple = spec.makeEachTuple(p, tgt, mode, focus) end
		end
		if mode == nil and not focus then
			ns.skip, ns.focus = buildLevel(`{p}.skip`, tgt, "skip", false), buildLevel(`{p}.focus`, tgt, "run", true)
		else
			ns.skip = function(n: any, b: any, o: any) regFn(`{p}.skip`, n, b, o, tgt, "skip", false) end
			ns.focus = function(n: any, b: any, o: any) regFn(`{p}.focus`, n, b, o, tgt, "run", true) end
		end
		return setmetatable(
			ns,
			{ __call = function(_s: any, n: any, b: any, o: any) regFn(p, n, b, o, tgt, mode, focus) end }
		)
	end
	local root = buildLevel(spec.prefix, nil, nil, false)
	if spec.targets ~= false then
		for _, t in { "roblox", "server", "client" } do
			root[t] = buildLevel(`{spec.prefix}.{t}`, t :: Target, nil, false)
		end
	end
	return root
end

local function makeOptCheck(keys: { string }): (string, any) -> ()
	return function(where: string, opts: any)
		registry.checkKeys(where, "option", opts, keys)
		if opts ~= nil then checkTarget(where, opts.target) end
	end
end
local checkTestOpts, checkDescOpts = makeOptCheck(TEST_OPTIONS), makeOptCheck(DESCRIBE_OPTIONS)

local function openScope(
	prefix: string,
	fn: () -> (),
	opts: DescribeOptions?,
	eMode: ("skip" | "focus")?,
	eTarget: Target?
)
	if activeState.running ~= nil then failOut("cannot open a describe block inside a running test") end
	installGlobals()
	local parent = activeState.scopes[#activeState.scopes]
	local sep = if opts ~= nil and opts.separator ~= nil
		then opts.separator
		elseif parent ~= nil then parent.separator
		else " > "
	local sm = eMode
		or (
			if opts ~= nil and opts.skip == true
				then "skip"
				elseif opts ~= nil and opts.focus == true then "focus"
				else nil
		)
	local depth = #activeState.scopes + 1
	activeState.scopes[depth] = {
		name = qualify(prefix),
		separator = sep,
		hooks = emptyHooks(),
		mode = sm,
		target = eTarget or (if opts ~= nil then opts.target else nil),
		file = if opts ~= nil then opts.file else nil,
	}
	local ok, err = pcall(fn :: () -> ...any)
	for i = #activeState.scopes, depth, -1 do
		activeState.scopes[i] = nil
	end
	if not ok then error(err, 0) end
end

local rootTest = registry.buildNamespace({
	prefix = "test",
	register = function(p, name, fn, opts, tgt, mode, focus)
		registry.checkName(p, name)
		if mode ~= "skip" or fn ~= nil then registry.checkFn(p, name, fn, opts, "(name, fn, opts?)") end
		checkTestOpts(label(p, name), opts)
		registry.registerEntry(name, fn or NOOP_TEST, mode or "run", tgt, focus, opts, nil)
	end,
	each = {
		withExtraArg = true,
		allowNilSkip = true,
		checkOpts = checkTestOpts,
		emit = function(t, b, o, tgt, m, f) registry.registerEntry(t, b or NOOP_TEST, m or "run", tgt, f, o, nil) end,
	},
})
local rootDescribe = registry.buildNamespace({
	prefix = "describe",
	register = function(p, prefix, fn, opts, tgt, mode, focus)
		registry.checkName(p, prefix)
		local dm: ("skip" | "focus")? = if mode == "skip" then "skip" elseif focus then "focus" else nil
		if dm ~= "skip" or fn ~= nil then registry.checkFn(p, prefix, fn, opts, "(prefix, fn, opts?)") end
		checkDescOpts(label(p, prefix), opts)
		openScope(prefix, fn or NOOP_DESCRIBE, opts, dm, tgt)
	end,
	each = {
		withExtraArg = false,
		allowNilSkip = false,
		checkOpts = checkDescOpts,
		emit = function(t, b, o, tgt, m, f)
			openScope(t, b, o, if m == "skip" then "skip" elseif f then "focus" else nil, tgt)
		end,
	},
})

local api = { test = rootTest :: TestApi, describe = rootDescribe :: DescribeApi }
local function hooksFor(file: string): Hooks
	installGlobals()
	local scope = activeState.scopes[#activeState.scopes]
	if scope ~= nil then
		return scope.hooks
	elseif file == "?" then
		return activeState.globalHooks
	end
	local k = fileKey(file, activeState.side)
	if activeState.fileHooks[k] == nil then
		activeState.fileHooks[k], activeState.fileOrder[#activeState.fileOrder + 1] = emptyHooks(), k
	end
	return activeState.fileHooks[k]
end
local function regHook(apiName: string, field: string, fn: HookFn)
	if activeState.running ~= nil then failOut(`cannot register {apiName} inside a running test`) end
	registry.checkFn(apiName, nil, fn, nil)
	local list = hooksFor(specFile())[field]
	list[#list + 1] = fn
end
function api.beforeAll(fn: HookFn) regHook("beforeAll", "beforeAll", fn) end
function api.afterAll(fn: HookFn) regHook("afterAll", "afterAll", fn) end
function api.beforeEach(fn: HookFn) regHook("beforeEach", "before", fn) end
function api.afterEach(fn: HookFn) regHook("afterEach", "after", fn) end

function api.setup(hooks: Setup)
	if activeState.running ~= nil then failOut("cannot call sert.setup inside a running test") end
	installGlobals()
	if type(hooks) ~= "table" then failOut(`sert.setup: expected a table of hooks, got {util.typeof(hooks)}`) end
	for k, hook in next, hooks :: { [any]: any } do
		if table.find(SETUP_HOOKS, k) == nil then
			failOut(`sert.setup: unknown hook {format.repr(k)} (hooks: {table.concat(SETUP_HOOKS, ", ")})`)
		elseif type(hook) ~= "function" then
			failOut(`sert.setup: {k} must be a function, got {util.typeof(hook)}`)
		end
	end
	activeState.globalHooks = {
		beforeAll = if hooks.beforeAll then { hooks.beforeAll } else {},
		afterAll = if hooks.afterAll then { hooks.afterAll } else {},
		before = if hooks.beforeEach then { hooks.beforeEach } else {},
		after = if hooks.afterEach then { hooks.afterEach } else {},
	}
	local kept = {}
	for _, f in activeState.fileOrder do
		if activeState.testFiles[f] then
			kept[#kept + 1] = f
		else
			activeState.fileHooks[f] = nil
		end
	end
	activeState.fileOrder = kept
end
function registry.globalChain(): { Hooks }
	local chain = { activeState.globalHooks }
	for _, f in activeState.fileOrder do
		if not activeState.testFiles[f] then chain[#chain + 1] = activeState.fileHooks[f] end
	end
	return chain
end
function registry.chainOf(test: Test, globals: { Hooks }): { Hooks }
	local chain, fh = table.clone(globals), activeState.fileHooks[fileKey(test.file, test.side)]
	if fh ~= nil then chain[#chain + 1] = fh end
	for _, s in test.scopes do
		chain[#chain + 1] = s.hooks
	end
	return chain
end
function registry.autoRestore(fn: HookFn)
	local dst = activeState.deferred or activeState.loaded
	dst[#dst + 1] = fn
end
function api.defer(fn: HookFn)
	registry.checkFn("defer", nil, fn, nil)
	registry.autoRestore(fn)
end
function api.reset() copyState(activeState, freshState()) end

registry.api = api
return registry

--!strict
-- Test runner (`core/runner`): target selection, LIFO hooks, error preservation, CI focus gate, yield pumping, sharding, and CLI parsing.
local format = require("./format")
local perf = require("./perf")
local registry = require("./registry")
local rng = require("./rng")
local util = require("./util")
local mutant, output, errorText = registry.mutant, registry.output, format.errorText

export type Shard = registry.Shard
export type RunOptions = registry.RunOptions
export type Target = registry.Target
export type SkippedByReason = registry.SkippedByReason
export type TautologyRecord = registry.TautologyRecord
export type Failure = string
export type Results = {
	passed: number,
	failed: number,
	flaky: number,
	flakyTests: { string },
	shuffleSeed: number?,
	skipped: number,
	skippedRoblox: number,
	skippedRtest: number,
	skippedByReason: SkippedByReason,
	zeroAssertionTests: { string },
	tautologies: { TautologyRecord },
	todo: number,
	total: number,
	clock: number,
	failures: { string },
	seeds: { [string]: number },
	mutants: { { id: number, killed: boolean } }?,
}
type Test = registry.Test
type BenchContext = registry.BenchContext
type Hooks = registry.Hooks
type HookFn = registry.HookFn
type TestContext = registry.TestContext
type Outcome = any

local IS_ROBLOX, DEFAULT_TIMEOUT, DEFAULT_SEED_BASE = (game :: any) ~= nil, 30, 0x5EED
local YIELDED, SHARD_KEY = "test yielded and was never resumed", "__SERT_SHARD"
local EMPTY_TAUTS: { TautologyRecord } = {}
local shardOverride: { value: Shard? }? = nil
local shardInfo = {}

function shardInfo.get(): Shard?
	local info = if shardOverride ~= nil then shardOverride.value else rawget(mutant._sharedG, SHARD_KEY)
	return if type(info) == "table" and type(info.name) == "string" then info :: Shard else nil
end
function shardInfo.set(info: Shard?, clear: boolean?)
	shardOverride = if info ~= nil or clear then { value = info } else nil
end
local function prefixed(name: string, prefixes: { string }): boolean
	for _, p in prefixes do
		if string.sub(name, 1, #p) == p then return true end
	end
	return false
end
function shardInfo.selects(name: string, info: Shard?): boolean
	local a = info or shardInfo.get()
	return a == nil or ((a.only == nil or prefixed(name, a.only)) and (a.except == nil or not prefixed(name, a.except)))
end

local runner = { shard = shardInfo }
local function appendErr(a: string?, b: string?): string?
	return if b == nil or b == "" then a elseif a == nil or a == "" then b else `{a}\n   teardown also failed — {b}`
end
local function isTruthy(v: any): boolean
	if v == true or v == 1 then return true end
	if type(v) ~= "string" then return false end
	local l = string.lower(v)
	return l ~= "" and l ~= "0" and l ~= "false" and l ~= "no"
end
local function detectCi(opts: RunOptions): boolean
	if opts.ci ~= nil then return opts.ci == true end
	local sc = rawget(mutant._sharedG, "__SERT_CI")
	if sc ~= nil then return isTruthy(sc) end
	local getenv = if type(os) == "table" then rawget(os :: any, "getenv") else nil
	if type(getenv) == "function" then
		local ok, val = pcall(getenv :: (string) -> string?, "CI")
		if ok and isTruthy(val) then return true end
	end
	return false
end
local function resolveTimeout(opts: RunOptions): number return opts.testTimeout or opts.timeout or DEFAULT_TIMEOUT end
local function attachTrace(err: any, th: thread?): string
	local msg = errorText(err)
	if th == nil then return msg end
	local tb = util.cleanTraceback(debug.traceback(th), string.match(msg, "^(.-:%d+):"))
	return if tb == "" then msg else `{msg}\n   stack:\n{tb}`
end

local function invoke(fn: () -> (), timeout: number): (boolean, any)
	local curState, stateDepth, depth = registry.state, registry.stateDepth(), registry.isolateDepth
	local saved, activeMut, activeSlotId, activeHits, sinkDepth =
		table.clone(curState), mutant.get(), mutant._slot.id, mutant._slot.hits, output.depth()
	local function restore()
		local nowState, outerDef = registry.state, saved.deferred or saved.loaded
		for _, src in { nowState.loaded, nowState.deferred } :: { { HookFn }? } do
			if outerDef ~= nil and src ~= nil and src ~= saved.loaded and src ~= saved.deferred and src ~= outerDef then
				table.move(src, 1, #src, #outerDef + 1, outerDef)
			end
		end
		registry.restoreState(curState, saved, stateDepth)
		registry.isolateDepth = depth
		if activeSlotId < 0 then
			mutant.setTrace(true, activeHits)
		else
			mutant.set(activeMut)
		end
		output.trim(sinkDepth)
	end
	local function fail(msg: string, th: thread?, close: boolean?): (boolean, any)
		if close and th ~= nil then pcall(coroutine.close, th) end
		restore()
		return false, msg
	end
	if not IS_ROBLOX then
		local th = coroutine.create(fn)
		local ok, err = coroutine.resume(th)
		if not ok then return fail(attachTrace(err, th)) end
		if coroutine.status(th) == "dead" then return true, nil end
		local driver = registry.getYieldDriver()
		if driver == nil then return fail(YIELDED, th, true) end
		local callOk, drvOk, drvErr = pcall(driver, th, timeout)
		if not callOk then return fail(attachTrace(drvOk, th), th, true) end
		if coroutine.status(th) ~= "dead" then
			local base, tb =
				if drvErr ~= nil then errorText(drvErr) else `test timed out after {timeout} s`,
				util.cleanTraceback(debug.traceback(th))
			return fail(if tb ~= "" then `{base}\n   stack:\n{tb}` else base, th, true)
		end
		if not drvOk then return fail(attachTrace(drvErr, th)) end
		return true, drvErr
	end
	local done, ok, err = false, false, nil
	local th = task.spawn(function()
		ok, err = xpcall(fn, function(e: any) return attachTrace(e, coroutine.running()) end)
		done = true
	end)
	if not done then
		local dl = os.clock() + timeout
		while not done and os.clock() < dl do
			task.wait()
		end
		if not done then
			local tb = util.cleanTraceback(debug.traceback(th))
			task.cancel(th)
			return fail(`test timed out after {timeout} s{if tb ~= "" then `\n   stack:\n{tb}` else ""}`)
		end
	end
	if not ok then restore() end
	return ok, err
end

local function drain(list: { HookFn }, timeout: number): string?
	local failure: string? = nil
	while #list > 0 do
		local ok, err = invoke(table.remove(list) :: HookFn, timeout)
		if not ok then failure = appendErr(failure, `defer: {errorText(err)}`) end
	end
	return failure
end

local function encodeDiff(diff: { expected: any, actual: any }?): { expected: any, actual: any }?
	if diff == nil then return nil end
	local okV, p = pcall(
		function() return { expected = format.jsonValue(diff.expected), actual = format.jsonValue(diff.actual) } end
	)
	if not okV or type(p) ~= "table" then return nil end
	local okJ, enc = pcall(format.json, p)
	return if okJ and type(enc) == "string" and #enc <= 4096 then p else nil
end

local function runTest(test: Test, chain: { Hooks }, opts: RunOptions): Outcome
	local state, timeout = registry.state, test.timeout or resolveTimeout(opts)
	local outerDef, outerSeeds, pending: { HookFn }, inlineSeeds: { [string]: number } =
		state.deferred, state.inlineSeeds, {}, {}
	state.deferred, state.inlineSeeds = pending, inlineSeeds
	local endEnv = registry.beginEnvScope()
	local ctx: TestContext = {
		name = test.name,
		file = test.file,
		target = test.target,
		defer = function(_s: TestContext, fn: () -> ())
			registry.checkFn("ctx:defer", nil, fn, nil)
			pending[#pending + 1] = fn
		end,
	}
	local failure: string?, detail: string?, seed: number?, entered = nil, nil, nil, 0
	for s = 1, #chain do
		for _, hook in chain[s].before do
			local ok, err = invoke(hook, timeout)
			if not ok then
				failure = `beforeEach: {errorText(err)}`
				break
			end
		end
		if failure ~= nil then break end
		entered = s
	end
	local tracker: any, zeroAssertion = nil, false
	if failure == nil then
		registry.beginTestAssertions()
		if test.prop ~= nil then
			local res: any, ro = nil, table.clone(opts)
			if opts.seeds ~= nil and opts.seeds[test.name] ~= nil and ro.replay == nil then
				ro.replay = opts.seeds[test.name]
			end
			local ok, err = invoke(
				function()
					res = test.prop.exec(ro, opts.mutant ~= nil or opts.mutants ~= nil or registry.isolateDepth == 0)
				end,
				timeout
			)
			tracker = registry.endTestAssertions()
			if not ok then
				failure = errorText(err)
			elseif res ~= nil and not res.ok then
				failure, seed = res.report or res.message or "property failed", res.seed
			elseif res ~= nil then
				detail =
					`{res.cases} {if res.exhaustive then "program" else "case"}{if res.cases == 1 then "" else "s"}`
			end
		else
			local ok, err = invoke(function() test.fn(ctx) end, timeout)
			tracker = registry.endTestAssertions()
			if not ok then failure = errorText(err) end
		end
		if failure == nil and tracker ~= nil and tracker.count == 0 and test.smoke ~= true and test.prop == nil then
			zeroAssertion = true
			if opts.strictAssertions == true then
				failure = "test executed 0 assertions (add an assertion or mark { smoke = true })"
			end
		end
		local postHook = registry.getPostTestHook()
		if postHook ~= nil and opts.sweep ~= false then
			local ok, err = invoke(function() postHook(ctx) end, timeout)
			if not ok then failure = appendErr(failure, `postTest: {errorText(err)}`) end
		end
	end
	failure = appendErr(failure, drain(pending, timeout))
	for s = entered, 1, -1 do
		local afterList = chain[s].after
		for h = #afterList, 1, -1 do
			local ok, err = invoke(afterList[h], timeout)
			if not ok then failure = appendErr(failure, `afterEach: {errorText(err)}`) end
		end
	end
	failure, state.deferred, state.inlineSeeds = appendErr(failure, drain(pending, timeout)), outerDef, outerSeeds
	endEnv()
	return {
		failure = failure,
		detail = detail,
		seed = seed,
		inlineSeeds = inlineSeeds,
		zeroAssertion = zeroAssertion,
		tautologies = if tracker ~= nil and #tracker.tautologies > 0 then tracker.tautologies else EMPTY_TAUTS,
		diff = if failure ~= nil and tracker ~= nil then encodeDiff(tracker.lastFailureDiff) else nil,
	}
end

local function traceCsv(
	chain: { Hooks },
	sHits: { [Hooks]: { [number]: boolean } },
	tHits: { [number]: boolean }?
): string
	local m: { [number]: boolean }, nums: { number } = {}, {}
	local function add(src: { [number]: boolean }?)
		if src ~= nil then
			for k in next, src do
				m[k] = true
			end
		end
	end
	add(mutant.traceLoadHits)
	for _, h in chain do
		add(sHits[h])
	end
	add(tHits)
	for k in next, m do
		nums[#nums + 1] = k
	end
	table.sort(nums)
	local s = table.create(#nums)
	for i, k in nums do
		s[i] = tostring(k)
	end
	return table.concat(s, ",")
end

local function execute(
	order: { number },
	plan: { string }?,
	opts: RunOptions,
	withLast: boolean,
	report: (Outcome) -> boolean,
	pass: ((Test, string) -> ())?,
	chainByIdx: { [number]: { Hooks } }?
): ({ string }, number)
	local state = registry.state
	local tests, globals = state.tests, if chainByIdx == nil then registry.globalChain() else nil
	local chains: { [number]: { Hooks } }, first: { [Hooks]: number }, last: { [Hooks]: number }, lastFile: { [string]: number } =
		{}, {}, {}, {}
	for pos, idx in order do
		if plan == nil or plan[idx] == "run" then
			local t = tests[idx]
			local ch: { Hooks } = if chainByIdx ~= nil
				then chainByIdx[idx]
				else registry.chainOf(t, globals :: { Hooks })
			chains[pos] = ch
			for _, h in ch do
				first[h], last[h] = first[h] or pos, pos
			end
			if withLast then lastFile[t.file] = pos end
		end
	end
	local timeout, tracing = resolveTimeout(opts), opts.traceMutants == true
	local started: { Hooks }, done: { [Hooks]: boolean }, baErr: { [Hooks]: string }, defs: { [Hooks]: { HookFn } }, sHits: { [Hooks]: { [number]: boolean } } =
		{}, {}, {}, {}, {}
	local function enter(h: Hooks)
		local list: { HookFn } = {}
		started[#started + 1], defs[h], state.deferred = h, list, list
		if tracing then
			sHits[h] = {}
			mutant.setTrace(true, sHits[h])
		end
		for _, hook in h.beforeAll do
			local ok, err = invoke(hook, timeout)
			if not ok then
				baErr[h] = `beforeAll: {errorText(err)}`
				break
			end
		end
		if tracing then mutant.setTrace(true, nil) end
		state.deferred = nil
	end
	local function leave(h: Hooks): string?
		if done[h] or defs[h] == nil then return nil end
		done[h] = true
		local list, acc: string? = defs[h] :: { HookFn }, nil
		if tracing then mutant.setTrace(true, nil) end
		if baErr[h] == nil then
			state.deferred = list
			for i = #h.afterAll, 1, -1 do
				local ok, err = invoke(h.afterAll[i], timeout)
				if not ok then acc = appendErr(acc, `afterAll: {errorText(err)}`) end
			end
			state.deferred = nil
		end
		return appendErr(acc, drain(list, timeout))
	end
	local maxRetries = if opts.mutant == nil
			and opts.mutants == nil
			and type(opts.retry) == "number"
			and opts.retry > 0
		then math.floor(opts.retry)
		else 0
	local skippedByStop = 0
	for pos, idx in order do
		local test, chain = tests[idx], chains[pos]
		if chain == nil then
			if pass ~= nil and plan ~= nil then pass(test, plan[idx]) end
			continue
		end
		local failure: string? = nil
		for _, h in chain do
			if first[h] == pos then enter(h) end
			if baErr[h] ~= nil then
				failure = baErr[h]
				break
			end
		end
		local clock, o: Outcome, testHits: { [number]: boolean }? =
			os.clock(),
			{ inlineSeeds = {}, zeroAssertion = false, tautologies = EMPTY_TAUTS, flaky = false, attempts = 1 },
			nil
		if failure == nil then
			if tracing then
				testHits = {}
				mutant.setTrace(true, testHits)
			end
			state.running = {
				name = test.name,
				file = test.file,
				target = test.target,
				last = withLast and lastFile[test.file] == pos,
			}
			o = runTest(test, chain, opts)
			o.flaky, o.attempts = false, 1
			if o.failure ~= nil and maxRetries > 0 then
				local firstFail = o.failure
				for _ = 1, maxRetries do
					local nO = runTest(test, chain, opts)
					nO.attempts, nO.firstFailure, nO.flaky, o = o.attempts + 1, firstFail, nO.failure == nil, nO
					if o.failure == nil then break end
				end
			end
			state.running = nil
			if tracing then mutant.setTrace(true, nil) end
		else
			o.failure = failure
		end
		o.test, o.index, o.ms = test, idx, math.round((os.clock() - clock) * 1000)
		if tracing then o.traceCsv = traceCsv(chain, sHits, testHits) end
		for c = #chain, 1, -1 do
			if last[chain[c]] == pos then o.failure = appendErr(o.failure, leave(chain[c])) end
		end
		if report(o) then
			for rest = pos + 1, #order do
				if chains[rest] ~= nil then
					skippedByStop += 1
				elseif pass ~= nil and plan ~= nil then
					pass(tests[order[rest]], plan[order[rest]])
				end
			end
			break
		end
	end
	local leftovers = {}
	for i = #started, 1, -1 do
		local e = leave(started[i])
		if e ~= nil then leftovers[#leftovers + 1] = e end
	end
	return leftovers, skippedByStop
end

local function countStep(plan: { string }, step: string): number
	local n = 0
	for _, s in plan do
		if s == step then
			n += 1
		end
	end
	return n
end

local function enterMutant(opts: RunOptions): (boolean, () -> ())
	local state, batch, isTrace = registry.state, opts.mutants, opts.traceMutants == true
	local owns = opts.mutant ~= nil or batch ~= nil or isTrace
	local oMut, oSlot, oHits, oLoad = mutant.get(), mutant._slot.id, mutant._slot.hits, mutant.traceLoadHits
	if mutant.parsed ~= nil and mutant.parsed.id == opts.mutant then
		oMut, mutant.parsed = mutant.parsed.outer, nil
	end
	if isTrace and mutant.parsedTrace ~= nil then
		local pt = mutant.parsedTrace
		oMut, oSlot, oHits, oLoad, mutant.parsedTrace =
			pt.outerMutant, pt.outerSlotId, pt.outerHits, pt.outerLoadHits, nil
	end
	local mutRun = opts.mutant ~= nil or batch ~= nil or (registry.isolateDepth == 0 and mutant.get() ~= nil)
	if mutRun and opts.failFast == nil then opts.failFast = true end
	if isTrace then
		opts.quiet, mutant.traceLoadHits = true, mutant.traceLoadHits or {}
		mutant.setTrace(true, mutant.traceLoadHits)
	elseif batch ~= nil then
		opts.quiet = true
		mutant.set(nil)
	elseif opts.mutant ~= nil then
		mutant.set(opts.mutant)
	end
	local outerOpts = state.options
	return mutRun,
		function()
			registry.state.options = outerOpts
			if owns then
				mutant.traceLoadHits = oLoad
				if oSlot < 0 then
					mutant.setTrace(true, oHits)
				else
					mutant.set(oMut)
				end
			end
		end
end

local function parseFileFilter(opts: RunOptions)
	local raw: { string } = if opts.files ~= nil then table.clone(opts.files) else {}
	if type(opts.filter) == "string" and string.sub(opts.filter, 1, 6) == "@file=" then
		for part in string.gmatch(string.sub(opts.filter, 7), "[^,]+") do
			local t = string.match(part, "^%s*(.-)%s*$")
			if t ~= nil and t ~= "" then raw[#raw + 1] = t end
		end
		opts.filter = nil
	end
	if opts.file ~= nil then raw[#raw + 1] = opts.file end
	if #raw == 0 then return end
	local dedup: { string }, seen: { [string]: boolean } = {}, {}
	for _, entry in raw do
		local k = string.lower(registry.normalizeSpecFile(entry))
		if not seen[k] then
			seen[k], dedup[#dedup + 1] = true, entry
		end
	end
	opts.files = dedup
end

local function matchPat(name: string, ln: string, q: string, lq: string): boolean
	if string.find(ln, lq, 1, true) ~= nil then return true end
	local ok, found = pcall(function() return string.find(name, q) end)
	return ok and found ~= nil
end
local function anyMatch(list: { { string } }, name: string, ln: string, plain: boolean): boolean
	for _, p in list do
		if plain then
			if string.find(ln, p[1], 1, true) ~= nil then return true end
		elseif matchPat(name, ln, p[1], p[2]) then
			return true
		end
	end
	return false
end
local function toPairs(single: string?, list: { string }?): { { string } }?
	local src: { string }? = if list ~= nil and #list > 0 then list elseif single ~= nil then { single } else nil
	if src == nil then return nil end
	local out: { { string } } = {}
	for _, s in src do
		out[#out + 1] = { s, string.lower(s) }
	end
	if list ~= nil and #list > 0 and single ~= nil then out[#out + 1] = { single, string.lower(single) } end
	return out
end

local function selector(opts: RunOptions): (Shard?, boolean, (Test) -> boolean, (string, string) -> boolean)
	local lowerFilter = if opts.filter ~= nil then string.lower(opts.filter) else nil
	local grepList, excludeList = toPairs(opts.grep, opts.greps), toPairs(opts.exclude, opts.excludes)
	local excludeExact = if opts.excludes ~= nil and #opts.excludes > 0 then util.toSet(opts.excludes) else nil
	local lowerFilters: { { string } }? = nil
	if opts.filters ~= nil and #opts.filters > 0 then
		lowerFilters = {}
		for _, t in opts.filters do
			(lowerFilters :: { { string } })[#(lowerFilters :: { { string } }) + 1] = { string.lower(t) }
		end
	end
	local wantedFiles, named =
		registry.normalizeWantedFiles(opts.files), if opts.names ~= nil then util.toSet(opts.names) else nil
	local explicit = lowerFilter ~= nil or grepList ~= nil or lowerFilters ~= nil or named ~= nil or wantedFiles ~= nil
	local shard: Shard? = if type(opts.shard) == "table"
		then opts.shard
		elseif opts.shard == true or (opts.shard == nil and not explicit) then shardInfo.get()
		else nil

	local function matches(name: string, file: string): boolean
		if shard ~= nil and not shardInfo.selects(name, shard) then return false end
		local ln = string.lower(name)
		if
			(lowerFilter ~= nil and string.find(ln, lowerFilter, 1, true) == nil)
			or (grepList ~= nil and not anyMatch(grepList, name, ln, false))
			or (lowerFilters ~= nil and not anyMatch(lowerFilters, name, ln, true))
			or (named ~= nil and not named[name])
			or (excludeExact ~= nil and excludeExact[name])
			or (excludeList ~= nil and anyMatch(excludeList, name, ln, false))
		then
			return false
		end
		return registry.fileMatches(file, wantedFiles)
	end
	return shard, explicit, function(t: Test) return matches(t.name, t.file) end, matches
end

local function selectionText(opts: RunOptions, shard: Shard?, shuffleSeed: number?): string
	local sel = {}
	local function add(s: string) sel[#sel + 1] = s end
	if opts.filter ~= nil then add(`filter "{opts.filter}"`) end
	if opts.grep ~= nil then
		add(`grep "{opts.grep}"`)
	elseif opts.greps ~= nil and #opts.greps > 0 then
		add(`grep "{table.concat(opts.greps, '" | "')}"`)
	end
	if opts.filters ~= nil and #opts.filters > 0 then add(`filters "{table.concat(opts.filters, '" | "')}"`) end
	if opts.names ~= nil then add(`{#opts.names} named`) end
	if opts.exclude ~= nil then
		add(`exclude "{opts.exclude}"`)
	elseif opts.excludes ~= nil and #opts.excludes > 0 then
		add(`{#opts.excludes} excluded`)
	end
	if opts.files ~= nil and #opts.files > 0 then add(`files {table.concat(opts.files, ", ")}`) end
	if shard ~= nil then add(`shard {shard.name} ({shard.index}/{shard.count})`) end
	if shuffleSeed ~= nil then add(`shuffle seed {shuffleSeed}`) end
	if type(opts.retry) == "number" and opts.retry > 0 then add(`retry {math.floor(opts.retry)}`) end
	if opts.exhaustive then
		add(`exhaustive · budget {opts.budget or 600} s`)
	elseif opts.replay ~= nil then
		add(`replay {tostring(opts.replay)}`)
	elseif opts.seeds ~= nil and next(opts.seeds) ~= nil then
		local n = 0
		for _ in next, opts.seeds do
			n += 1
		end
		add(`{n} seeded`)
	else
		if opts.seed ~= nil then add(`seed {opts.seed}`) end
		if opts.runs ~= nil then add(`{opts.runs} runs`) end
	end
	return if #sel > 0 then " · " .. table.concat(sel, " · ") else ""
end

local function targetSetOf(opts: RunOptions): ({ [string]: boolean }?, boolean)
	if opts.targets == nil then return nil, false end
	local allowed: { [string]: boolean } = util.toSet(opts.targets :: any)
	if opts.allTargets == true then allowed.portable = true end
	return allowed, true
end

local function planTests(opts: RunOptions, selected: (Test) -> boolean, shard: Shard?): ({ string }, boolean, boolean)
	local state, modShard, matched =
		registry.state, shard ~= nil and shard.only == nil and shard.except == nil and shard.count > 1, 0
	local expTargets, hasExp = targetSetOf(opts)
	local plan: { string }, props, focused = {}, false, false
	for idx, t in state.tests do
		if
			(state.side ~= nil and t.side ~= nil and t.side ~= state.side)
			or (hasExp and expTargets ~= nil and not expTargets[t.target])
		then
			plan[idx] = "ignore"
		elseif (state.focusing and not t.focused) or not selected(t) then
			plan[idx] = "out"
		elseif modShard and shard ~= nil and ((matched % shard.count) + 1 ~= shard.index) then
			matched, plan[idx] = matched + 1, "ignore"
		else
			if modShard then
				matched += 1
			end
			local hSkip = not hasExp and not IS_ROBLOX and opts.allTargets ~= true and t.target ~= "portable"
			if
				hSkip
				or (opts.exhaustive == true and (t.prop == nil or t.prop.exhaustive == nil))
				or t.mode == "skip"
			then
				plan[idx] = "skip"
			else
				plan[idx], props, focused = "run", props or t.prop ~= nil, focused or t.focused
			end
		end
	end
	return plan, props, focused
end

local function shuffleScoped(tests: { Test }, seed: number): { number }
	local root: any, state = { children = {}, map = {} }, registry.state
	local function descend(cur: any, key: any): any
		if cur.map[key] == nil then
			local c = { children = {}, map = {} }
			cur.map[key], cur.children[#cur.children + 1] = c, c
		end
		return cur.map[key]
	end
	for idx, t in tests do
		local cur, fk = root, if t.side ~= nil then `{t.side}/{t.file}` else t.file
		if state.fileHooks[fk] ~= nil then cur = descend(cur, fk) end
		for _, s in t.scopes do
			cur = descend(cur, s)
		end
		cur.children[#cur.children + 1] = { testIdx = idx }
	end
	local stream, out: { number } = rng.new(seed), {}
	local function visit(node: any)
		if node.testIdx ~= nil then
			out[#out + 1] = node.testIdx
			return
		end
		stream:shuffle(node.children)
		for _, child in node.children do
			visit(child)
		end
	end
	visit(root)
	return out
end

local function runOrder(opts: RunOptions, mutRun: boolean): ({ number }, number?)
	local tests = registry.state.tests
	if opts.mutant ~= nil and opts.mutantTests ~= nil and opts.mutantTests[opts.mutant] ~= nil then
		local order: { number }, seen: { [number]: boolean } = {}, {}
		for _, idx in opts.mutantTests[opts.mutant] do
			if tests[idx] ~= nil and not seen[idx] then
				seen[idx], order[#order + 1] = true, idx
			end
		end
		for idx = 1, #tests do
			if not seen[idx] then order[#order + 1] = idx end
		end
		return order, nil
	end
	if opts.failFast and mutRun then
		local order: { number }, slow: { number } = {}, {}
		for idx, t in tests do
			local dst = if t.prop ~= nil then slow else order
			dst[#dst + 1] = idx
		end
		return table.move(slow, 1, #slow, #order + 1, order), nil
	end
	if opts.shuffle == true and not mutRun and opts.mutants == nil then
		local s = opts.seed or os.time()
		return shuffleScoped(tests, s), s
	end
	local order: { number } = table.create(#tests) :: any
	for idx = 1, #tests do
		order[idx] = idx
	end
	return order, nil
end

local function runBatch(batch: { number }, order: { number }, plan: { string }, opts: RunOptions, results: Results)
	local tests, globals = registry.state.tests, registry.globalChain()
	local runnable: { number }, runSet: { [number]: boolean }, chainByIdx: { [number]: { Hooks } } = {}, {}, {}
	for _, idx in order do
		if plan[idx] == "run" then
			runnable[#runnable + 1], runSet[idx], chainByIdx[idx] = idx, true, registry.chainOf(tests[idx], globals)
		end
	end
	local mTests, testMs: { [number]: number }, sorted = opts.mutantTests, {}, false
	local verdicts, lastKiller: number?, fastKillers: { number } = {}, nil, {}
	results.total = 0
	for bIdx, id in batch do
		mutant.set(id)
		local allowed = if mTests ~= nil then mTests[id] else nil
		if allowed == nil and not sorted and bIdx > 1 and next(testMs) ~= nil then
			table.sort(runnable, function(a, b) return (testMs[a] or math.huge) < (testMs[b] or math.huge) end)
			sorted = true
		end
		local seq: { number }, added: { [number]: boolean } = {}, {}
		local allowSet: { [number]: boolean }? = if allowed ~= nil then util.toSet(allowed) else nil
		local function push(idx: number)
			if runSet[idx] and (allowSet == nil or allowSet[idx]) and not added[idx] then
				added[idx], seq[#seq + 1] = true, idx
			end
		end
		if lastKiller ~= nil then push(lastKiller) end
		for _, idx in fastKillers do
			push(idx)
		end
		for _, idx in allowed or runnable do
			push(idx)
		end
		local killed = false
		local leftovers = execute(seq, nil, opts, false, function(o: Outcome): boolean
			results.total += 1
			if o.failure == nil then
				results.passed, testMs[o.index] = results.passed + 1, o.ms
				return false
			end
			results.failed, killed, lastKiller = results.failed + 1, true, o.index
			if o.ms <= 100 then
				local ex = table.find(fastKillers, o.index)
				if ex ~= nil then
					table.remove(fastKillers, ex)
				elseif #fastKillers >= 8 then
					table.remove(fastKillers)
				end
				table.insert(fastKillers, 1, o.index)
			end
			return true
		end, nil, chainByIdx)
		killed = killed or #leftovers > 0
		verdicts[#verdicts + 1] = { id = id, killed = killed }
		output.printFlush(`[sert-mutant] {id}={if killed then "KILLED" else "SURVIVED"}`)
	end
	results.mutants = verdicts
end

local function runSelection(
	order: { number },
	plan: { string },
	opts: RunOptions,
	results: Results,
	timings: { any }?,
	out: (...any) -> (),
	shout: (...any) -> (),
	emit: (string) -> ()
)
	local function marker(t: Test, status: string, ms: number, fail: string?, o: Outcome?)
		if not opts.markers then return end
		local p: { [string]: any } =
			{ name = t.name, file = t.file, target = t.target, status = status, ms = ms, err = fail, error = fail }
		if o ~= nil and o.flaky == true then
			p.flaky, p.attempts, p.firstError = true, o.attempts, o.firstFailure
		end
		if o ~= nil and o.diff ~= nil then
			p.expected, p.actual = o.diff.expected, o.diff.actual
		end
		emit(`[sert-test] {format.json(p)}`)
	end
	local seenZero: { [string]: boolean } = {}
	local maxAtt = 1 + (if type(opts.retry) == "number" and opts.retry > 0 then math.floor(opts.retry) else 0)
	local repeats, runCount = math.max(1, opts.repeatCount or 1), countStep(plan, "run")
	if repeats > 1 then
		results.total += runCount * (repeats - 1)
	end
	local function onPass(t: Test, step: string)
		if step == "ignore" then return end
		results.skipped += 1
		if step ~= "skip" then return end
		local reason = registry.skipReason(t)
		if
			reason ~= "explicit"
			and not IS_ROBLOX
			and opts.allTargets ~= true
			and opts.targets == nil
			and opts.exhaustive ~= true
		then
			results.skippedRoblox, results.skippedRtest = results.skippedRoblox + 1, results.skippedRtest + 1
		end
		local sbr: { [string]: number } = results.skippedByReason :: any
		sbr[reason] += 1
		if t.mode == "skip" and not opts.exhaustive then out(`🟡 {t.name}`) end
		marker(t, "skip", 0)
	end
	for iter = 1, repeats do
		local sfx, stopped = if repeats > 1 then ` (iter {iter}/{repeats})` else "", false
		local leftovers, skippedStop = execute(order, plan, opts, iter == repeats, function(o: Outcome): boolean
			local t, fail = o.test :: Test, o.failure :: string?
			if timings ~= nil then timings[#timings + 1] = { name = t.name .. sfx, file = t.file, ms = o.ms } end
			if o.zeroAssertion and not seenZero[t.name] then
				seenZero[t.name], results.zeroAssertionTests[#results.zeroAssertionTests + 1] = true, t.name
			end
			if iter == 1 then
				for _, taut in o.tautologies do
					results.tautologies[#results.tautologies + 1] = taut
				end
			end
			if opts.traceMutants == true and o.traceCsv ~= nil then
				output.print(`[sert-trace] {o.index}|{o.ms}|{o.traceCsv}|{t.file}|{t.name}`)
			end
			if fail == nil then
				results.passed += 1
				if o.flaky == true then
					results.flaky, results.flakyTests[#results.flakyTests + 1] = results.flaky + 1, t.name
					out(`⚠️ FLAKY {t.name}{sfx} · passed on attempt {o.attempts}/{maxAtt} · {o.ms} ms`)
					marker(t, "flaky", o.ms, nil, o)
				else
					if not opts.compact then
						out(`✅ {t.name}{sfx} · {o.ms} ms{if o.detail then " · " .. o.detail else ""}`)
					end
					marker(t, "pass", o.ms, nil, o)
				end
				return false
			end
			for k, s in next, o.inlineSeeds do
				results.seeds[k] = s
				emit(`[sert-seed] {k}|{s}`)
			end
			results.failed, results.failures[#results.failures + 1] = results.failed + 1, `{t.name}{sfx}: {fail}`
			shout(`❌ {t.name}{sfx} · {o.ms} ms\n   ⚠️ {fail}`)
			if t.prop == nil then
				out(string.format("     replay: %s --filter %q", opts.command or "python3 tools/sert.py run", t.name))
			end
			if o.seed ~= nil then
				results.seeds[t.name] = o.seed
				emit(`[sert-seed] {t.name}|{o.seed}`)
			end
			marker(t, "fail", o.ms, fail, o)
			stopped = opts.failFast == true
			return stopped
		end, if iter == 1 then onPass else nil)
		results.skipped += skippedStop
		for _, err in leftovers do
			results.failed, results.total, results.failures[#results.failures + 1] =
				results.failed + 1, results.total + 1, err
			shout(`❌ {err}`)
		end
		if stopped then
			results.skipped += runCount * (repeats - iter)
			break
		end
	end
end

local function percentile(sorted: { number }, p: number): number
	local n = #sorted
	if n <= 1 then return sorted[1] or 0 end
	local pos = 1 + (n - 1) * p
	local lo, hi = math.floor(pos), math.ceil(pos)
	return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - lo)
end

local function runBenchmarks(
	opts: RunOptions,
	matches: (string, string) -> boolean,
	results: Results,
	out: (...any) -> (),
	shout: (...any) -> ()
)
	local state, timeout = registry.state, resolveTimeout(opts)
	local expTargets, hasExp = targetSetOf(opts)
	for _, e in state.benchmarks do
		if
			(state.side ~= nil and e.side ~= nil and e.side ~= state.side)
			or (hasExp and expTargets ~= nil and not expTargets[e.target])
			or (state.benchFocusing and not e.focused)
			or not matches(e.name, e.file)
		then
			continue
		end
		if
			e.mode == "skip" or (not hasExp and not IS_ROBLOX and opts.allTargets ~= true and e.target ~= "portable")
		then
			if e.mode == "skip" then out(`🟡 bench · {e.name}`) end
			continue
		end
		local bo = e.options or {}
		local warm, sCnt, fixed, bpi = bo.warmup or 2, bo.samples or 11, bo.iterations, bo.bytes or 0
		local runT, tStart, elap, iSamp: { number }?, iCh, iAlc, iCalled = false, 0, 0, nil, 1, 0, false
		local function measure(iters: number, body: () -> ()): { number }
			local samp = table.create(sCnt, 0)
			for s = 1, sCnt do
				elap, runT, tStart = 0, true, os.clock()
				body()
				if runT then
					elap, runT = elap + os.clock() - tStart, false
				end
				samp[s] = math.max(0, (elap / iters) * 1e9)
			end
			return samp
		end
		local function runLoop(loopFn: () -> ())
			for _ = 1, warm do
				loopFn()
			end
			local ch = fixed
			if ch == nil then
				local p = 1
				while p < 100000 do
					local t0 = os.clock()
					for _ = 1, p do
						loopFn()
					end
					if os.clock() - t0 >= 0.002 then break end
					p *= 2
				end
				ch = p
			end
			local iters = math.max(1, math.floor(ch :: number))
			local samp = measure(iters, function()
				for _ = 1, iters do
					loopFn()
				end
			end)
			iAlc, iCh, iSamp = perf.allocs(loopFn, 0, math.min(iters, 64)), iters, samp
		end
		local bCtx: BenchContext = {
			bytes = function(_s, n)
				if type(n) == "number" and n >= 0 and n == n then bpi = n end
			end,
			stopTimer = function(_s)
				if runT then
					elap, runT = elap + os.clock() - tStart, false
				end
			end,
			startTimer = function(_s)
				if not runT then
					tStart, runT = os.clock(), true
				end
			end,
			iter = function(_s, loopFn)
				if type(loopFn) ~= "function" then error(`bench("{e.name}"): b:iter expects a function`, 2) end
				if iCalled then error(`bench("{e.name}"): b:iter can only be called once`, 2) end
				iCalled = true
				runLoop(loopFn)
			end,
		}
		local outerDef, pending: { HookFn }, bTo = state.deferred, {}, bo.timeout or timeout
		state.deferred, state.running = pending, { name = e.name, file = e.file, target = e.target, last = false }
		local ok, err = invoke(function() e.fn(bCtx) end, bTo)
		if ok and not iCalled then
			ok, err = invoke(function()
				runLoop(function() e.fn(bCtx) end)
			end, bTo)
		end
		state.running = nil
		local dErr = drain(pending, timeout)
		state.deferred = outerDef
		if not ok or dErr ~= nil then
			local msg = appendErr(if not ok then errorText(err) else nil, dErr) or "benchmark failed"
			results.failed, results.total, results.failures[#results.failures + 1] =
				results.failed + 1, results.total + 1, `bench {e.name}: {msg}`
			shout(`❌ bench · {e.name}\n   ⚠️ {msg}`)
			continue
		end
		local samp = iSamp :: { number }
		table.sort(samp)
		local med = percentile(samp, 0.5)
		local iqr, ops = math.max(0, percentile(samp, 0.75) - percentile(samp, 0.25)), if med > 0 then 1e9 / med else 0
		output.marker(`[sert-x:bench] {format.json({
			name = e.name,
			file = e.file,
			iterations = iCh,
			samples = #samp,
			medianNs = med,
			iqrNs = iqr,
			opsPerSec = ops,
			allocKb = iAlc,
			bytes = if bpi > 0 then bpi else nil,
		})}`)
		out(
			string.format(
				"⚡ bench · %s · %d iters · %.1f ns/op · %.0f ops/s · %.3f KB/op",
				e.name :: string,
				iCh,
				med,
				ops,
				iAlc
			)
		)
	end
end

function runner.holdLoaded(): (timeout: number?) -> string?
	local held = registry.state.loaded
	registry.state.loaded = {}
	return function(timeout: number?): string? return drain(held, timeout or DEFAULT_TIMEOUT) end
end

local function filterHint(filter: string?, tests: { Test }): string
	if type(filter) ~= "string" then return "" end
	local fl = string.find(filter, "|", 1, true) ~= nil or string.find(string.lower(filter), ".spec", 1, true) ~= nil
	if not fl then
		local norm = string.lower(registry.normalizeSpecFile(filter))
		for _, t in tests do
			if string.lower(t.file) == norm then
				fl = true
				break
			end
		end
	end
	return if fl then " (note: --filter matches test names; use --file <Spec> to filter by spec file)" else ""
end

function runner.run(options: RunOptions?): Results
	local state = registry.state
	if state.running ~= nil then error("sert.run: cannot invoke runner inside a running test", 2) end
	local opts: RunOptions, tests = if options ~= nil then table.clone(options) else {}, state.tests
	local mutRun, finish = enterMutant(opts)
	parseFileFilter(opts)
	local isQuiet, noop: (...any) -> () = opts.quiet == true or opts.silent == true, function() end
	local out: (...any) -> (), shout: (...any) -> () =
		if isQuiet then noop else output.print, if isQuiet then noop else output.warn
	local emit: (string) -> () = if opts.silent == true
		then function() end
		elseif opts.markers == true then output.marker
		elseif not isQuiet then function(l: string) out(l) end
		else function() end
	local results: Results = {
		passed = 0,
		failed = 0,
		flaky = 0,
		flakyTests = format.array({}),
		skipped = 0,
		skippedRoblox = 0,
		skippedRtest = 0,
		skippedByReason = registry.emptySkippedByReason(),
		zeroAssertionTests = format.array({}),
		tautologies = format.array({}),
		todo = 0,
		total = #tests,
		clock = 0,
		failures = format.array({}),
		seeds = {},
	}
	local function failSuite(msg: string)
		results.failed, results.total, results.failures[#results.failures + 1] =
			results.failed + 1, results.total + 1, msg
		shout(`❌ {msg}`)
	end
	local function settle()
		local dErr = drain(registry.state.loaded, resolveTimeout(opts))
		if dErr ~= nil then failSuite(dErr) end
		finish()
	end
	local function abort(msg: string): Results
		failSuite(msg)
		settle()
		emit(`[sert-done] {format.json(results)}`)
		if opts.raise ~= false then error(msg, 0) end
		return results
	end
	local shard, explicitSel, selected, matches = selector(opts)
	local plan, props, focusedRan = planTests(opts, selected, shard)
	if opts.mutant ~= nil and opts.mutantTests ~= nil and opts.mutantTests[opts.mutant] ~= nil then
		local allowed = util.toSet(opts.mutantTests[opts.mutant])
		for idx = 1, #plan do
			if plan[idx] == "run" and not allowed[idx] then plan[idx] = "out" end
		end
	end
	if opts.list then
		local listed = 0
		for i, t in tests do
			if plan[i] ~= "out" and plan[i] ~= "ignore" then
				listed += 1
				emit(`[sert-list] {t.file}|{t.name}|{t.target}`)
			end
		end
		results.skipped, results.total = listed, listed
		emit(`[sert-list] end {listed}`)
		emit(`[sert-done] {format.json(results)}`)
		finish()
		return results
	end
	local isSharded = (shard ~= nil and (shard.count or 1) > 1) or (opts :: any)._specSharded == true
	local onlyBench = #tests == 0 and opts.bench == true and #state.benchmarks > 0
	if #tests == 0 and not onlyBench then
		if isSharded then
			emit(`[sert-done] {format.json(results)}`)
			finish()
			return results
		end
		return abort("sert.run: no tests registered")
	end
	local order, shuffleSeed = runOrder(opts, mutRun)
	results.shuffleSeed = shuffleSeed
	local sel = selectionText(opts, shard, shuffleSeed)
	local fTag = if state.focusing or (opts.bench == true and state.benchFocusing) then " · FOCUS" else ""
	out(
		`sert · {#tests} {if #tests == 1 then "test" else "tests"} · {if IS_ROBLOX then "Roblox" else "Luau CLI"}{fTag}{sel}`
	)
	results.total -= countStep(plan, "ignore")
	if props and not opts.exhaustive then emit(`[sert-seed] run {opts.seed or DEFAULT_SEED_BASE}`) end
	if shuffleSeed ~= nil then emit(`[sert-seed] shuffle {shuffleSeed}`) end
	if
		not onlyBench
		and opts.requireTests
		and not isSharded
		and results.total > 0
		and not table.find(plan, "run")
		and not table.find(plan, "skip")
	then
		results.skipped = results.total
		local hint = filterHint(opts.filter or opts.grep or (if opts.greps ~= nil then opts.greps[1] else nil), tests)
		return abort(`sert.run: requireTests: selection{sel} matched none of the {results.total} tests{hint}`)
	end
	state.options = opts
	local t0 = os.clock()
	if opts.mutants ~= nil then
		runBatch(opts.mutants, order, plan, opts, results)
		results.clock = os.clock() - t0
		settle()
		return results
	end
	local timings: { any }? = if opts.slowest ~= nil and opts.slowest > 0 then {} else nil
	if not onlyBench then runSelection(order, plan, opts, results, timings, out, shout, emit) end
	if opts.bench == true and #state.benchmarks > 0 then runBenchmarks(opts, matches, results, out, shout) end
	local anyFocus = focusedRan
		or ((state.focusing or (opts.bench == true and state.benchFocusing)) and not explicitSel)
	if anyFocus and detectCi(opts) and opts.allowFocused ~= true then
		failSuite("focused test (.focus) ran while CI is enabled (pass --allow-focused to override)")
	end
	results.clock = os.clock() - t0
	settle()
	if opts.slowest ~= nil and opts.slowest > 0 and timings ~= nil and #timings > 0 then
		table.sort(timings, function(a: any, b: any) return a.ms > b.ms end)
		local take = math.min(#timings, opts.slowest)
		out(`\nslowest {take} {if take == 1 then "test" else "tests"}:`)
		for i = 1, take do
			out(`  {timings[i].ms} ms · {timings[i].name} ({timings[i].file})`)
		end
	end
	local unsel = countStep(plan, "out")
	local notSel = if unsel > 0 then ` · {unsel} not selected` else ""
	local flakyNote = if results.flaky > 0 then ` ({results.flaky} flaky)` else ""
	local rbxNote = if results.skippedRoblox > 0
		then ` ({results.skippedRoblox} roblox — run 'python3 tools/sert.py studio' to execute engine tests)`
		else ""
	out(
		`\n{results.passed} passed{flakyNote} · {results.failed} failed · {results.skipped - unsel} skipped{rbxNote}{notSel} · {math.round(
			results.clock * 1000
		)} ms`
	)
	if results.failed > 0 and shuffleSeed ~= nil then
		out(
			`   shuffle seed: {shuffleSeed} (replay: {opts.command or "python3 tools/sert.py run"} --shuffle --seed {shuffleSeed})`
		)
	end
	emit(`[sert-done] {format.json(results)}`)
	if results.failed > 0 and opts.raise ~= false then error(`{results.failed} of {results.total} tests failed`, 0) end
	return results
end

local KNOWN_FLAGS =
	"--filter, --grep/-g, --exclude, --file, --seed, --shuffle, --replay, --runs, --retry, --budget, --test-timeout, --repeat, --slowest, --exhaustive, --list, --markers, --quiet, --silent, --compact, --ci, --allow-focused, --all, --no-sweep, -x/--fail-fast, --mutant, --mutants, --trace-mutants, --shard, --update-snapshots/-u, --strict-assertions, --bench"
local SHORT_FLAGS: { [string]: string } = { ["-x"] = "--fail-fast", ["-u"] = "--update-snapshots", ["-g"] = "--grep" }
local NUM_FLAGS: { [string]: { string } }, SWITCH_FLAGS: { [string]: string } = {}, {}
for _, p in
	string.split(
		"seed:seed:seed retry:retry:nnint runs:runs:posint budget:budget:pos test-timeout:testTimeout:pos repeat:repeatCount:posint slowest:slowest:posint",
		" "
	)
do
	local f, k, t = string.match(p, "^([^:]+):([^:]+):(.+)$")
	if f ~= nil then NUM_FLAGS[f] = { k :: string, t :: string } end
end
for _, p in
	string.split(
		"list=list shuffle=shuffle exhaustive=exhaustive markers=markers quiet=quiet silent=quiet compact=compact ci=ci allow-focused=allowFocused all=allTargets update-snapshots=updateSnapshots strict-assertions=strictAssertions trace-mutants=traceMutants bench=bench",
		" "
	)
do
	local f, k = string.match(p, "^([^=]+)=(.+)$")
	if f ~= nil then SWITCH_FLAGS[f] = k :: string end
end
local function failCli(msg: string): never error(`sert.parseCliArgs: {msg}`, 0) end

local function parseMutantItems(ids: string, flag: string, rawVal: string): ({ number }, { [number]: { number } }?)
	local exp = if flag == "mutant" then "a mutant id" else "mutant ids"
	if ids == "" or string.find("," .. ids .. ",", ",,", 1, true) ~= nil then
		failCli(`--{flag} expects {exp}, got "{rawVal}"`)
	end
	local list: { number }, tMap: { [number]: { number } }? = {}, nil
	for _, item in string.split(ids, ",") do
		local idStr, tail = string.match(item, "^(%d+)(.*)$")
		local idNum = if idStr ~= nil then tonumber(idStr) else nil
		if idNum == nil or tail == nil then failCli(`--{flag} expects {exp}, got "{rawVal}"`) end
		list[#list + 1] = idNum :: number
		if tail ~= "" then
			local body = if string.sub(tail :: string, 1, 1) == "@" then string.sub(tail :: string, 2) else ""
			if
				body == ""
				or string.match(body, "^[%d+]+$") == nil
				or string.find("+" .. body .. "+", "++", 1, true) ~= nil
			then
				failCli(`--{flag} expects valid @idx+idx test indices, got "{rawVal}"`)
			end
			local m, idxs: { number } = tMap or {}, {}
			tMap, m[idNum :: number] = m, idxs
			for d in string.gmatch(body, "%d+") do
				idxs[#idxs + 1] = tonumber(d) :: number
			end
		end
	end
	if flag == "mutant" and #list ~= 1 then failCli(`--{flag} expects a mutant id, got "{rawVal}"`) end
	return list, tMap
end

function runner.parseCliArgs(...: any): RunOptions
	local first = select(1, ...)
	local raw: { any } = if select("#", ...) == 1 and type(first) == "table" then first else { ... }
	local opts: { [string]: any }, mutFilter: string? = {}, nil
	local i = if type(raw[1]) == "string"
			and not string.match(raw[1], "^[@%-]")
			and string.match(raw[1], "%.luau?$") ~= nil
		then 2
		else 1
	local function setFilter(f: string)
		if opts.filter ~= nil then
			failCli(`one filter only, got "{opts.filter}" and "{f}" (quote a filter with spaces)`)
		end
		opts.filter = f
	end
	local function addMulti(sk: string, mk: string, val: string)
		if opts[mk] ~= nil then
			opts[mk][#opts[mk] + 1] = val
		elseif opts[sk] == nil then
			opts[sk] = val
		else
			opts[mk], opts[sk] = { opts[sk], val }, nil
		end
	end
	while i <= #raw do
		local arg = raw[i]
		i += 1
		if type(arg) ~= "string" then continue end
		if arg == "-g" and type(raw[i]) ~= "string" then failCli("-g expects a pattern value") end
		arg = SHORT_FLAGS[arg] or arg
		if string.sub(arg, 1, 1) ~= "-" then
			setFilter(arg)
			continue
		end
		local flag, val = string.match(arg, "^%-%-([%w%-]+)=(.*)$")
		flag = flag or string.match(arg, "^%-%-([%w%-]+)$")
		local function take(): string
			if val ~= nil then return val end
			local nxt = raw[i]
			if type(nxt) == "string" and (string.sub(nxt, 1, 1) ~= "-" or string.match(nxt, "^%-%d")) then
				i += 1
				return nxt
			end
			return failCli(`--{flag} expects a value`)
		end
		if flag == nil then
			failCli(`unknown flag {arg} (known: {KNOWN_FLAGS})`)
		elseif flag == "mutant" or flag == "mutants" then
			local v = take()
			local ids, rest = string.match(v, "^([%d,@+]+):(.*)$")
			local list, tMap = parseMutantItems((ids or v) :: string, flag, v)
			opts[flag], opts.failFast = if flag == "mutant" then list[1] else list, true
			if tMap ~= nil then opts.mutantTests = tMap end
			if rest ~= nil and rest ~= "" then mutFilter = rest end
		elseif flag == "fail-fast" then
			if val ~= nil and val ~= "true" and val ~= "false" then
				failCli(`--fail-fast expects true or false, got "{val}"`)
			end
			opts.failFast = val ~= "false"
		elseif flag == "no-sweep" then
			if val ~= nil then failCli(`--no-sweep takes no value, got "{val}"`) end
			opts.sweep = false
		elseif SWITCH_FLAGS[flag] ~= nil then
			if val ~= nil then failCli(`--{flag} takes no value, got "{val}"`) end
			opts[SWITCH_FLAGS[flag]] = true
			if flag == "silent" then opts.silent = true end
		elseif flag == "filter" then
			setFilter(take())
		elseif flag == "grep" then
			addMulti("grep", "greps", take())
		elseif flag == "exclude" then
			addMulti("exclude", "excludes", take())
		elseif flag == "file" then
			opts.files = opts.files or {}
			opts.files[#opts.files + 1] = take()
		elseif flag == "replay" then
			local v = take()
			local n = tonumber(v)
			opts.replay = if n ~= nil and n == math.floor(n) and n >= 0 and math.abs(n) ~= math.huge then n else v
		elseif flag == "shard" then
			local v = take()
			local idx, cnt = tonumber(string.match(v, "^(%d+)/%d+$")), tonumber(string.match(v, "^%d+/(%d+)$"))
			if idx == nil or cnt == nil or idx < 1 or cnt < 1 or idx > cnt then
				failCli(`--shard expects INDEX/COUNT with 1 <= INDEX <= COUNT, got "{v}"`)
			end
			opts.shard = { name = `{idx}/{cnt}`, index = idx, count = cnt, runLimit = 0 }
		elseif NUM_FLAGS[flag] ~= nil then
			local spec, v = NUM_FLAGS[flag], take()
			local key, kind = spec[1], spec[2]
			if kind == "seed" and v == "random" then
				opts.seed = os.time()
			else
				local n = tonumber(v)
				if n == nil or n ~= n or math.abs(n) == math.huge then
					failCli(`--{flag} expects a number{if kind == "seed" then ' or "random"' else ""}, got "{v}"`)
				elseif kind == "posint" and (n < 1 or n ~= math.floor(n)) then
					failCli(`--{flag} expects a whole number from 1, got "{v}"`)
				elseif kind == "nnint" and (n < 0 or n ~= math.floor(n)) then
					failCli(`--retry expects a non-negative integer, got "{v}"`)
				elseif kind == "pos" and n <= 0 then
					failCli(`--{flag} expects a number above 0, got "{v}"`)
				end
				opts[key] = n
				if flag == "test-timeout" then opts.timeout = n end
			end
		else
			failCli(`unknown flag --{flag} (known: {KNOWN_FLAGS})`)
		end
	end
	if opts.filter == nil then opts.filter = mutFilter end
	if opts.mutant ~= nil then
		mutant.parsed = { id = opts.mutant, outer = mutant.get() or 0 }
		mutant.set(opts.mutant)
	elseif opts.traceMutants == true then
		mutant.parsedTrace, mutant.traceLoadHits =
			{
				outerSlotId = mutant._slot.id,
				outerHits = mutant._slot.hits,
				outerMutant = mutant.get(),
				outerLoadHits = mutant.traceLoadHits,
			}, {}
		mutant.setTrace(true, mutant.traceLoadHits)
	end
	return opts :: RunOptions
end

return runner

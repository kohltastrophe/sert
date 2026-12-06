--!strict
-- Generalized property, model, and law regression suite covering historical core/prop bugs (BUG-01..11, BUG-13..17),
-- session bug A4, and all verified INV-CORE-* / INV-PROP-* invariants.

local bytes = require("../src/core/bytes")
local corpus = require("../src/prop/corpus")
local format = require("../src/core/format")
local fuzz = require("../src/prop/fuzz")
local match = require("../src/core/match")
local propInternal = require("../src/prop/internal")
local registry = require("../src/core/registry")
local rng = require("../src/core/rng")
local sert = require("../src")
local util = require("../src/core/util")

local gen = sert.gen
local laws = sert.laws

local function runIsolated(register: () -> (), opts: sert.RunOptions?): sert.Results
	local sub = registry.newState()
	registry.isolateDepth += 1
	local ok, res = pcall(function(): sert.Results
		return registry.withState(sub, function(): sert.Results
			register()
			local merged: sert.RunOptions = if opts ~= nil then table.clone(opts) else {}
			if merged.quiet == nil and merged.silent == nil then merged.quiet = true end
			if merged.raise == nil then merged.raise = false end
			return sert.run(merged)
		end)
	end)
	registry.isolateDepth -= 1
	if not ok then error(res, 0) end
	return res
end

sert.describe("core historical bug property regressions (BUG-01..11)", function()
	-- BUG-01: sert(v) / sert.ok(v) must return the exact object reference (rawequal), never clone; falsy throws.
	sert.prop("BUG-01: sert.ok and callable sert preserve object identity on truthy values", function(g: sert.Gen)
		local v: any = g:draw(gen.any(2))
		if v then
			sert.ok(rawequal(sert.ok(v), v), "sert.ok must return exact reference")
			sert.ok(rawequal(sert(v), v), "callable sert must return exact reference")
		else
			sert.throws(function() sert.ok(v) end)
			sert.throws(function() sert(v) end)
		end
		sert.throws(function() sert.ok(nil) end)
	end, { runs = 40, seed = 101 })

	-- BUG-02: sert.eq on same-reference alias vs deep clone never triggers false-positive tautology warnings.
	sert.prop("BUG-02: sert.eq reference alias produces zero tautologies regardless of message", function(g: sert.Gen)
		local tbl = g:record({ a = gen.int(-50, 50), b = gen.string("abcd", 0, 6) })
		local msg = g:optional(gen.string("xyz ", 0, 8))
		local alias = tbl
		local cloned = util.copy(tbl)
		local res = runIsolated(function()
			sert.test("eq alias", function()
				sert.eq(alias, tbl, msg)
				sert.eq(cloned, tbl, msg)
			end)
		end, { strictAssertions = true })
		sert.eq(res.passed, 1)
		sert.eq(res.failed, 0)
		sert.eq(res.tautologies, {})
		sert.eq(res.zeroAssertionTests, {})
	end, { runs = 15, seed = 102 })

	-- BUG-03: Inline sert.prop and sert.model.check cap runs under mutant mode regardless of test position.
	sert.prop(
		"BUG-03: inline prop and model.check cap runs under active mutant regardless of test position",
		function(g: sert.Gen)
			local nTests = g:int(2, 5)
			local pos = g:int(1, nTests)
			local requestedRuns = g:int(12, 25)
			local mutantOn = g:bool()
			local propCases, modelCases = 0, 0
			local prevSlotId, prevMut = registry.mutant._slot.id, registry.mutant.get()

			local runOpts: sert.RunOptions = if mutantOn then { mutant = 7 } else {}
			local res = runIsolated(function()
				for i = 1, nTests do
					sert.test(`t{i}`, function()
						if i == pos then
							sert.prop("inline p", function(ig: sert.Gen)
								propCases += 1
								sert.ge(ig:int(0, 10), 0)
							end, { runs = requestedRuns, seed = 1 })
							local mRes = sert.model.check({
								init = function() return 0 end,
								commands = {
									inc = {
										run = function(s: any) return (s :: number) + 1 end,
										next = function(s: any) return (s :: number) + 1 end,
									},
								},
							}, { runs = requestedRuns, length = 3, seed = 1 })
							modelCases = mRes.cases
						else
							sert.ne(i, pos)
						end
					end)
				end
			end, runOpts)

			sert.eq(res.failed, 0)
			if mutantOn then
				sert.le(propCases, 5)
				sert.le(modelCases, 5)
			else
				sert.eq(propCases, requestedRuns)
				sert.eq(modelCases, requestedRuns)
			end
			sert.eq(registry.mutant._slot.id, prevSlotId)
			sert.eq(registry.mutant.get(), prevMut)
		end,
		{ runs = 16, seed = 103 }
	)

	-- BUG-04: format.diff & match.explain never throw on throwing __index and render <unreadable>.
	sert.prop("BUG-04: format.diff and match.explain handle throwing __index with <unreadable>", function(g: sert.Gen)
		local key = g:pick({ "x", "y", "nested" })
		local expectedVal = g:int(1, 50)
		local poison = setmetatable({}, {
			__index = function() error("boom index", 0) end,
		})
		local actual = { wrap = poison }
		local expected = { wrap = sert.subset({ [key] = expectedVal }) }
		sert.eq(match.equal(actual, expected), false)
		local ex = match.explain(actual, expected)
		sert.ok(type(ex) == "string" and string.find(ex :: string, "<unreadable>", 1, true) ~= nil)
		local diff = format.diff(actual, expected)
		sert.ok(type(diff) == "string" and string.find(diff :: string, "<unreadable>", 1, true) ~= nil)
	end, { runs = 25, seed = 104 })

	-- BUG-05: CI .focus gate triggers iff ci and not allowFocused and (focusedRan or (anyFocused and not hasExplicitSel)).
	sert.prop("BUG-05: CI focus gate obeys exact selection semantics", function(g: sert.Gen)
		local focusA, focusB = g:bool(), g:bool()
		local ci, allowFocused = g:bool(), g:bool()
		local filterMode = g:pick({ "none", "alpha", "beta" })
		local ran = 0
		local function touch()
			ran += 1
			sert.gt(ran, 0)
		end
		local res = runIsolated(function()
			if focusA then
				sert.test.focus("alpha", touch)
			else
				sert.test("alpha", touch)
			end
			if focusB then
				sert.test.focus("beta", touch)
			else
				sert.test("beta", touch)
			end
		end, {
			ci = ci,
			allowFocused = allowFocused,
			filter = if filterMode == "none" then nil else filterMode,
		})
		local anyFocused = focusA or focusB
		local hasExplicitSel = filterMode ~= "none"
		local focusedRan = (filterMode == "none" and anyFocused)
			or (filterMode == "alpha" and focusA)
			or (filterMode == "beta" and focusB)
		local expectCiFail = ci and not allowFocused and (focusedRan or (anyFocused and not hasExplicitSel))
		sert.eq(res.failed > 0, expectCiFail)
	end, { runs = 30, seed = 105 })

	-- BUG-06: Repeated -g/--grep and --exclude CLI flags preserve order & OR/NOR pattern semantics.
	sert.prop(
		"BUG-06: repeated grep and exclude flags compose monotonically with pattern matching",
		function(g: sert.Gen)
			local names = { "alpha_1", "alpha_2", "beta_1", "beta_2", "gamma_3" }
			local g1 = g:pick({ "alpha", "beta", "_%d$" })
			local g2 = g:pick({ "gamma", "_1$", "beta" })
			local e1 = g:pick({ "_2$", "gamma" })
			local parsed = sert.parseCliArgs({ "-g", g1, "--grep", g2, "--exclude", e1 })
			sert.eq(parsed.greps, { g1, g2 })
			sert.eq(parsed.exclude, e1)

			local function runWith(opts: sert.RunOptions): { [string]: boolean }
				local ran: { [string]: boolean } = {}
				runIsolated(function()
					for _, nm in names do
						sert.test(nm, function()
							ran[nm] = true
							sert.eq(ran[nm], true)
						end)
					end
				end, opts)
				return ran
			end

			local ranSingle = runWith({ grep = g1 })
			local ranUnion = runWith({ greps = { g1, g2 } })
			local ranExcl = runWith({ greps = { g1, g2 }, excludes = { e1, "_3$" } })
			for _, nm in names do
				if ranSingle[nm] then sert.ok(ranUnion[nm], "adding grep must not shrink selection") end
				if ranExcl[nm] then
					sert.ok(ranUnion[nm], "adding exclude must not expand selection")
					sert.eq(string.find(nm, e1), nil)
					sert.eq(string.find(nm, "_3$"), nil)
				end
			end
		end,
		{ runs = 20, seed = 106 }
	)

	-- BUG-07: Snapshot lookup resolves prefixed/separator-variant spec paths without false suffix collisions.
	sert.prop(
		"BUG-07: snapshot bucket lookup resolves path prefixes and avoids partial filename collisions",
		function(g: sert.Gen)
			local dir = g:pick({ "test", "src/sub", "spec/deep" })
			local base = g:pick({ "Alpha", "Beta", "Calc" })
			local prefix = g:pick({ "", "./", "@", "=", ".sert/stage/specs/", "/workspace/" })
			local useBackslash = g:bool()
			local storedKey = `{dir}/{base}.spec.luau`
			local queryFile = `{prefix}{dir}/{base}.spec.luau`
			if useBackslash then queryFile = (string.gsub(queryFile, "/", "\\")) end
			local val = g:int(-100, 100)
			local snapVal = format.snapshot(val)

			local res = runIsolated(function()
				sert.test("snap match", function() sert.snapshot(val, "k") end, { file = queryFile })
				sert.test("no false suffix match", function()
					sert.throws(function() sert.snapshot(val, "k") end, "snapshot")
				end, { file = `{dir}/Extra{base}.spec.luau` })
			end, {
				snapshots = { [storedKey] = { ["snap match :: k"] = snapVal } },
			})
			sert.eq(res.failed, 0)
			sert.eq(res.passed, 2)
		end,
		{ runs = 20, seed = 107 }
	)

	-- BUG-08: Stateful model proving spy:restore() restores original field while preserving call history.
	type SpyModelState = { calls: number, restored: boolean, onceLen: number }
	type SpyModelSut = { obj: { f: any }, orig: any, s: sert.Spy }
	sert.model("BUG-08: spy restore preserves call history and restores original field", {
		init = function(): SpyModelState return { calls = 0, restored = false, onceLen = 0 } end,
		setup = function(): SpyModelSut
			local orig = function(x: number): number return x + 1 end
			local obj = { f = orig }
			local s = sert.spy(obj, "f")
			return { obj = obj, orig = orig, s = s }
		end,
		commands = {
			callSpy = {
				weight = 3,
				gen = gen.int(1, 20),
				run = function(sut: SpyModelSut, x: number) return sut.s(x) end,
				next = function(st: SpyModelState)
					return { calls = st.calls + 1, restored = st.restored, onceLen = math.max(0, st.onceLen - 1) }
				end,
				post = function(st: SpyModelState, sut: SpyModelSut)
					sert.eq(sut.s.callCount, st.calls)
					sert.eq(#sut.s.calls, st.calls)
				end,
			},
			returnsOnce = {
				weight = 2,
				gen = gen.int(100, 200),
				run = function(sut: SpyModelSut, v: number) sut.s:returnsOnce(v) end,
				next = function(st: SpyModelState)
					return { calls = st.calls, restored = st.restored, onceLen = st.onceLen + 1 }
				end,
			},
			restore = {
				weight = 2,
				run = function(sut: SpyModelSut) sut.s:restore() end,
				next = function(st: SpyModelState) return { calls = st.calls, restored = true, onceLen = 0 } end,
				post = function(st: SpyModelState, sut: SpyModelSut)
					sert.ok(rawequal(sut.obj.f, sut.orig), "restore must reinstate original field")
					sert.eq(sut.s.callCount, st.calls, "restore must preserve callCount")
					sert.eq(#sut.s.calls, st.calls, "restore must preserve calls array")
				end,
			},
			reset = {
				weight = 1,
				run = function(sut: SpyModelSut) sut.s:reset() end,
				next = function(st: SpyModelState) return { calls = 0, restored = st.restored, onceLen = 0 } end,
				post = function(_st: SpyModelState, sut: SpyModelSut)
					sert.eq(sut.s.callCount, 0)
					sert.eq(#sut.s.calls, 0)
				end,
			},
		},
	}, { runs = 20, length = 12, seed = 108 })

	-- BUG-09: sert.spy & spy:calls accept callable __call tables and preserve nil holes in args/returns.
	sert.prop(
		"BUG-09: sert.spy accepts callable tables and preserves argument/return tuples with nil holes",
		function(g: sert.Gen)
			local a, b = g:optional(gen.int(-20, 20)), g:optional(gen.string("abc", 0, 4))
			local useTable = g:bool()
			local impl: any = if useTable
				then setmetatable({ tag = 1 }, {
					__call = function(_self: any, x: any, _hole: any, y: any) return y, nil, x end,
				})
				else function(x: any, _hole: any, y: any) return y, nil, x end

			local s1 = sert.spy(impl)
			local r1, r2, r3 = s1(a, nil, b)
			sert.eq(r1, b)
			sert.eq(r2, nil)
			sert.eq(r3, a)
			sert.eq(s1.calls[1].n, 3)

			local obj: { fn: (...any) -> ...any } = { fn = function() return 0 end }
			local s2 = sert.spy(obj, "fn", impl)
			local o1, o2, o3 = obj.fn(a, nil, b)
			sert.eq(o1, b)
			sert.eq(o2, nil)
			sert.eq(o3, a)
			s2:calls(impl)
			local c1, c2, c3 = s2(a, nil, b)
			sert.eq(c1, b)
			sert.eq(c2, nil)
			sert.eq(c3, a)
			s2:restore()
		end,
		{ runs = 30, seed = 109 }
	)

	-- BUG-10: runner.run restores trace/mutant slot state across pass/fail/trace/mutant modes.
	sert.prop("BUG-10: runner restores mutant and trace slot state across failure modes", function(g: sert.Gen)
		local mode = g:pick({ "normal", "mutant", "trace" })
		local shouldFail = g:bool()
		local prevId, prevHits, prevIso = registry.mutant._slot.id, registry.mutant._slot.hits, registry.isolateDepth
		local opts: sert.RunOptions = if mode == "mutant"
			then { mutant = 19 }
			elseif mode == "trace" then { traceMutants = true }
			else {}
		local res: sert.Results
		sert.capture(function()
			res = runIsolated(function()
				sert.test("probe", function()
					if shouldFail then error(".sert/stage/specs/test/X.spec.luau:9: staged failure", 0) end
					sert.eq(shouldFail, false)
				end)
			end, opts)
		end)
		sert.eq(registry.mutant._slot.id, prevId)
		sert.eq(registry.mutant._slot.hits, prevHits)
		sert.eq(registry.isolateDepth, prevIso)
		if shouldFail then
			sert.eq(res.failed, 1)
			sert.eq(string.find(res.failures[1], ".sert/stage/", 1, true), nil)
		else
			sert.eq(res.passed, 1)
		end
	end, { runs = 20, seed = 110 })

	-- BUG-11: format.json(format.jsonValue(v, depth)) always produces valid decodable JSON on adversarial values.
	sert.prop(
		"BUG-11: format.jsonValue always produces decodable RFC 8259 JSON for adversarial inputs",
		function(g: sert.Gen)
			local v = g:draw(gen.adversarial(2))
			local depth = g:int(1, 3)
			local sanitized = format.jsonValue(v, depth)
			local encoded = format.json(sanitized)
			sert.eq(type(encoded), "string")
			sert.doesNotThrow(function() format.jsonDecode(encoded) end)
		end,
		{ runs = 40, seed = 111 }
	)
end)

sert.describe("prop historical bug property regressions (BUG-13..17)", function()
	-- BUG-13: corpus encode/decode full u53 codec law + malformed decode resilience.
	laws.codec("BUG-13: corpus u32/u53 codec roundtrip", {
		gen = gen.record({
			seed = gen.int(-2147483648, 2147483647),
			size = gen.int(0, 500),
			tape = gen.list(gen.oneOf({ gen.int(0, 0xFFFFFFFF), gen.int(0x100000000, 9007199254740991) }), 0, 24),
		}),
		encode = function(x: { seed: number, size: number, tape: { number } }): string
			local tok = corpus.encode(x.seed, x.size, x.tape)
			local needV2 = false
			for _, w in x.tape do
				if w > 0xFFFFFFFF then
					needV2 = true
					break
				end
			end
			sert.eq(string.sub(tok, 1, 3), if needV2 then "v2:" else "v1:")
			return tok
		end,
		decode = function(tok: string): any
			local s, sz, t = corpus.decode(tok)
			sert.ok(s ~= nil and sz ~= nil and t ~= nil)
			return { seed = s :: number, size = sz :: number, tape = t :: { number } }
		end,
	}, { runs = 40, seed = 113 })

	-- BUG-14: g:list with false/boolean elements never stops early; only STOP_LIST terminates.
	sert.prop("BUG-14: g:list preserves false elements and only stops on STOP_LIST sentinel", function(g: sert.Gen)
		local minLen = g:int(1, 15)
		local maxLen = g:int(minLen, 20)
		local items = g:list(gen.oneOf({ gen.bool(), gen.constant(false) }), minLen, maxLen)
		sert.ge(#items, minLen)
		sert.le(#items, maxLen)
		local stopped = g:list(function() return propInternal.STOP_LIST end, 0, 10)
		sert.eq(#stopped, 0)
	end, { runs = 30, seed = 114 })

	-- BUG-15: gen.boundaryFloat shrinks smoothly toward threshold k instead of sticking at ±1e6.
	sert.prop("BUG-15: gen.boundaryFloat hints enable smooth shrinking toward threshold", function(g: sert.Gen)
		local k = g:int(5, 50)
		local s = g:int(1, 500)
		local lastFail = math.huge
		local res: any
		sert.capture(function()
			res = sert.prop.run("bf shrink", function(ig: sert.Gen)
				local x = ig:draw(gen.boundaryFloat(-1e6, 1e6))
				if x == x and math.abs(x) < math.huge and math.abs(x) >= k then
					lastFail = math.abs(x)
					sert.fail("above threshold")
				end
			end, { runs = 40, seed = s })
		end)
		if not res.ok then sert.lt(lastFail, k + 2) end
	end, { runs = 10, seed = 115 })

	-- BUG-16: fuzz.run reproduces regressions keyed under qualifiedName, shortName, or opts.regressions.
	sert.prop(
		"BUG-16: fuzz.run reproduces v1/v2 regressions under qualified, short, or inline keys",
		function(g: sert.Gen)
			local sourceKind = g:pick({ "qualified", "short", "inline" })
			local useV2 = g:bool()
			local big = if useV2 then 0x100000005 else 99
			local tok = corpus.encode(7, 20, { big })
			local cfgRegs: { [string]: { string } }? = if sourceKind == "qualified"
				then { ["grp > needle"] = { tok } }
				elseif sourceKind == "short" then { needle = { tok } }
				else nil
			local inlineRegs: { string }? = if sourceKind == "inline" then { tok } else nil

			local sub = registry.newState()
			local prevIso = registry.isolateDepth
			registry.isolateDepth = 0
			local summary = registry.withState(sub, function()
				return fuzz.run({
					seed = 1,
					budget = 1.0,
					maxRuns = 5,
					regressions = cfgRegs,
					emit = function() end,
					specs = {
						{
							file = "f.spec.luau",
							load = function(): any
								sert.describe("grp", function()
									sert.prop("needle", function(ig: sert.Gen)
										local hi = if useV2 then 0x100000010 else 100
										local v = ig:int(0, hi)
										if v >= big then error("hit needle", 0) end
									end, { runs = 5, regressions = inlineRegs })
								end)
								return nil
							end,
						},
					},
				}, sert)
			end)
			registry.isolateDepth = prevIso
			sert.eq(summary.failed, 1)
		end,
		{ runs = 12, seed = 116 }
	)

	-- BUG-17: laws.complexity accepts valid TEST_OPTIONS and rejects unknown option keys.
	sert.prop("BUG-17: laws.complexity validates TEST_OPTIONS and rejects unknown keys", function(g: sert.Gen)
		local validOpts: sert.TestOptions = {
			timeout = if g:bool() then g:int(1, 10) else nil,
			tags = if g:bool() then { "perf" } else nil,
			skip = if g:bool() then false else nil,
		}
		local res = runIsolated(function()
			laws.complexity("const", {
				bound = "O(1)",
				sizes = { 8, 16 },
				gen = function(n: number) return n end,
				measure = function() return 1 end,
			}, validOpts)
		end)
		sert.eq(res.passed, 1)
		sert.eq(res.failed, 0)

		local badKey = g:pick({ "bogusOpt", "runs", "shrinkBudget" })
		sert.throws(function()
			laws.complexity("bad", {
				bound = "O(1)",
				sizes = { 8, 16 },
				gen = function(n: number) return n end,
				measure = function() return 1 end,
			}, { [badKey] = 1 } :: any)
		end, badKey)
	end, { runs = 15, seed = 117 })
end)

sert.describe("verified INV-CORE-* & A4 invariant properties", function()
	-- INV-CORE-03 & INV-CORE-04: Rng:int unbiased full support & Rng:float strict [lo, hi).
	sert.prop("INV-CORE-03/04: Rng:int unbiased & Rng:float strictly in [lo, hi)", function(g: sert.Gen)
		local seed = g:int(1, 100000)
		local r = rng.new(seed)
		local lo = g:int(-1000, 1000)
		local hi = lo + g:int(0, 1000)
		local iv = r:int(lo, hi)
		sert.ge(iv, lo)
		sert.le(iv, hi)
		-- Tiny 1-ULP float interval must stay strictly < hi.
		local epsHi = 1.0 + 2 ^ -52
		for _ = 1, 20 do
			local fv = r:float(1.0, epsHi)
			sert.ge(fv, 1.0)
			sert.lt(fv, epsHi)
		end
	end, { runs = 40, seed = 201 })

	-- INV-CORE-06 & INV-CORE-07: bytes.hex / bytes.fromHex codec law + validation guards.
	laws.codec("INV-CORE-06: bytes.hex / bytes.fromHex roundtrip", {
		gen = gen.bytes(0, 64),
		encode = function(b: buffer): string return bytes.hex(b) end,
		decode = function(h: string): buffer return bytes.fromHex(h) end,
	}, { runs = 40, seed = 202 })

	sert.prop(
		"INV-CORE-06/07: bytes.fromHex rejects signed hex and bytes.hex rejects NaN/fractional offsets",
		function(g: sert.Gen)
			local badHex = g:pick({ "-1", "+a", "-f", "+0", "zz", "1g" })
			sert.throws(function() bytes.fromHex(badHex) end)
			local badOff = g:pick({ 0 / 0, 0.5, -1, math.huge })
			sert.throws(function() bytes.hex("abcd", badOff, 2) end)
			local badCnt = g:pick({ 0 / 0, 1.5, -1, math.huge })
			sert.throws(function() bytes.hex("abcd", 0, badCnt) end)
		end,
		{ runs = 20, seed = 203 }
	)

	-- INV-CORE-08, INV-CORE-09, INV-CORE-10: NaN vector reflexivity, cyclic subset termination, near/within reflexivity.
	sert.prop(
		"INV-CORE-08/09/10: NaN vector equality, cyclic subset termination, and inf/NaN nearCheck",
		function(g: sert.Gen)
			local x, y = g:float(-10, 10), g:float(-10, 10)
			local nv = vector.create(0 / 0, x, y)
			sert.eq(util.equal(nv, nv, false), true)
			sert.eq(util.equal(nv, nv, true), true)
			sert.eq(match.equal(nv, nv), true)

			local cycA: { [string]: any } = { v = g:int(1, 10) }
			cycA.self = cycA
			local cycP: { [string]: any } = { v = cycA.v }
			cycP.self = sert.subset(cycP)
			sert.eq(match.equal(cycA, sert.subset(cycP)), true)

			local inf = if g:bool() then math.huge else -math.huge
			sert.eq(match.within(inf, 0).matches(inf), true)
			sert.throws(function() match.within(nv) end, "NaN")
		end,
		{ runs = 30, seed = 204 }
	)

	-- INV-CORE-11 / INV-SIM-02: util.copy deep-clones metatable tables (with cycles) without aliasing.
	sert.prop("INV-CORE-11: util.copy isolates tables with metatables including cycles", function(g: sert.Gen)
		local mt = { tag = g:string("abc", 1, 4) }
		local orig: any = setmetatable({ a = g:int(-50, 50), inner = setmetatable({ k = 1 }, mt) }, mt)
		orig.self = orig
		local cloned = util.copy(orig)
		sert.ok(not rawequal(cloned, orig))
		sert.ok(not rawequal(cloned.inner, orig.inner))
		sert.ok(rawequal(cloned.self, cloned), "cycle must be preserved in clone")
		sert.eq(getmetatable(cloned), mt)
		cloned.a = orig.a + 999
		cloned.inner.k = 999
		sert.ne(orig.a, cloned.a)
		sert.eq(orig.inner.k, 1)
	end, { runs = 30, seed = 205 })

	-- INV-CORE-13 & INV-CORE-14: format.json lossless mixed tables & deduped keys; jsonDecode strict RFC 8259.
	sert.prop(
		"INV-CORE-13/14: format.json preserves mixed keys, avoids duplicate keys, and jsonDecode enforces RFC 8259",
		function(g: sert.Gen)
			local v1, v2 = g:int(1, 50), g:string("xyz", 1, 4)
			local mixed: { [any]: any } = { [1] = v1, foo = v2 }
			local decoded = format.jsonDecode(format.json(mixed)) :: { [string]: any }
			sert.eq(decoded["1"], v1)
			sert.eq(decoded.foo, v2)

			local colliding: { [any]: any } = { [2] = "num", ["2"] = v2 }
			local encCol = format.json(colliding)
			local _, keyHits = string.gsub(encCol, '"2":', "")
			sert.eq(keyHits, 1, "must not emit duplicate JSON keys")
			sert.eq((format.jsonDecode(encCol) :: { [string]: any })["2"], v2)

			local invalidJson = g:pick({ "01", "-01", "1.", "1e", '"\\q"', '"\\uD800"', '"\\uDC00"' })
			sert.throws(function() format.jsonDecode(invalidJson) end)
		end,
		{ runs = 25, seed = 206 }
	)

	-- INV-CORE-15: format.snapshot produces deterministic order for table-typed keys.
	sert.prop("INV-CORE-15: format.snapshot sorts table-typed keys deterministically", function(g: sert.Gen)
		local a, b = g:int(1, 50), g:int(51, 100)
		local t1 = { [{ k = a }] = "first", [{ k = b }] = "second" }
		local t2 = { [{ k = b }] = "second", [{ k = a }] = "first" }
		sert.eq(format.snapshot(t1), format.snapshot(t2))
	end, { runs = 25, seed = 207 })

	-- INV-CORE-16: Re-entrant spies align results[i] with calls[i] & stacked spies restore in any order.
	sert.prop(
		"INV-CORE-16: re-entrant spy results align with calls and stacked spies restore in any order",
		function(g: sert.Gen)
			local outerVal, innerVal = g:int(1, 50), g:int(51, 100)
			local s: sert.Spy
			s = sert.spy(function(depth: number): number
				if depth == 0 then
					s(1)
					return outerVal
				end
				return innerVal
			end)
			sert.eq(s(0), outerVal)
			sert.eq(s.calls[1][1], 0)
			sert.eq(s.results[1][1], outerVal)
			sert.eq(s.calls[2][1], 1)
			sert.eq(s.results[2][1], innerVal)

			local orig = function() return "orig" end
			local obj = { f = orig }
			local s1 = sert.spy(obj, "f", function() return "s1" end)
			local s2 = sert.spy(obj, "f", function() return "s2" end)
			if g:bool() then
				s1:restore()
				sert.eq(obj.f(), "s2")
				s2:restore()
			else
				s2:restore()
				sert.eq(obj.f(), "s1")
				s1:restore()
			end
			sert.ok(rawequal(obj.f, orig))
		end,
		{ runs = 25, seed = 208 }
	)

	-- INV-CORE-17, 18, 19, 20 & A4: runner state isolation, hierarchical shuffle, count conservation, hook guard, file dedup.
	sert.prop(
		"INV-CORE-17..20 & A4: runner isolation, hierarchical shuffle, count conservation, hook guards, file dedup",
		function(g: sert.Gen)
			local seed = g:int(1, 1000)
			local repeats = g:int(1, 3)
			local failFast = g:bool()

			-- INV-CORE-18: Sibling describe beforeAll/afterAll never interleave under shuffle.
			local activeScope: string? = nil
			local overlapped = false
			local shufRes = runIsolated(function()
				sert.describe("A", function()
					sert.beforeAll(function()
						if activeScope ~= nil then overlapped = true end
						activeScope = "A"
					end)
					sert.afterAll(function() activeScope = nil end)
					sert.test("a1", function() sert.eq(activeScope, "A") end)
					sert.test("a2", function() sert.eq(activeScope, "A") end)
				end)
				sert.describe("B", function()
					sert.beforeAll(function()
						if activeScope ~= nil then overlapped = true end
						activeScope = "B"
					end)
					sert.afterAll(function() activeScope = nil end)
					sert.test("b1", function() sert.eq(activeScope, "B") end)
					sert.test("b2", function() sert.eq(activeScope, "B") end)
				end)
			end, { shuffle = true, seed = seed })
			sert.eq(overlapped, false)
			sert.eq(shufRes.failed, 0)

			-- INV-CORE-19: passed + failed + skipped == total & failed <= total under repeatCount + failFast.
			local t2Runs = 0
			local cntRes = runIsolated(function()
				sert.test("t1", function() sert.fail("boom") end)
				sert.test("t2", function()
					t2Runs += 1
					sert.gt(t2Runs, 0)
				end)
			end, { repeatCount = repeats, failFast = failFast })
			sert.eq(cntRes.passed + cntRes.failed + cntRes.skipped, cntRes.total)
			sert.le(cntRes.failed, cntRes.total)

			-- INV-CORE-20: Hook registration forbidden inside running test.
			local hookRes = runIsolated(function()
				sert.test("forbid hooks", function()
					sert.throws(function()
						sert.beforeEach(function() end)
					end, "inside a running test")
					sert.throws(function()
						sert.afterAll(function() end)
					end, "inside a running test")
				end)
			end)
			sert.eq(hookRes.failed, 0)

			-- A4: Duplicate --file / options.files entries are deduplicated.
			local dedupRuns = 0
			local dedupRes = runIsolated(function()
				sert.test("only once", function()
					dedupRuns += 1
					sert.eq(dedupRuns, 1)
				end, { file = "Dup.spec.luau" })
			end, { file = "Dup.spec", files = { "Dup.spec", "Dup.spec.luau" } })
			sert.eq(dedupRes.passed, 1)
			sert.eq(dedupRes.total, 1)
		end,
		{ runs = 20, seed = 209 }
	)
end)

sert.describe("verified INV-PROP-* invariant properties", function()
	-- INV-PROP-04: drawFloat strictly in [lo, hi) when hi >= 0 (including hi == 0 and 1-ULP intervals) and reaches lo.
	sert.prop("INV-PROP-04: drawFloat stays strictly in [lo, hi) for hi >= 0 and reaches lo", function(g: sert.Gen)
		local negLo = -g:int(1, 500)
		local f0 = propInternal.drawFloat(propInternal.gen(1, 40, { 0 }), negLo, 0)
		local fMax = propInternal.drawFloat(propInternal.gen(1, 40, { 0xFFFFFFFF }), negLo, 0)
		sert.ge(f0, negLo)
		sert.lt(f0, 0)
		sert.eq(fMax, negLo)

		local epsHi = 1.0 + 2 ^ -52
		local fEps = propInternal.drawFloat(propInternal.gen(1, 40, { 0xFFFFFFFF }), 1.0, epsHi)
		sert.ge(fEps, 1.0)
		sert.lt(fEps, epsHi)
	end, { runs = 30, seed = 301 })

	-- INV-PROP-05 & INV-PROP-06: g:int rejects >u53 ranges; parseReplay rejects non-integer floats.
	sert.prop(
		"INV-PROP-05/06: g:int enforces u53 tape encodability and parseReplay rejects floats",
		function(g: sert.Gen)
			sert.throws(function() g:int(0, 1e18) end, "u53")
			local frac = g:int(1, 100) + 0.5
			sert.eq(corpus.parseReplay(frac), nil)
			sert.eq(corpus.parseReplay(tostring(frac)), nil)
		end,
		{ runs = 25, seed = 302 }
	)

	-- INV-PROP-08, 09, 10: g:dict cardinality & NaN/nil key safety; min > max rejection; uniqueList -0.0/+0.0 consistency.
	sert.prop(
		"INV-PROP-08/09/10: dict cardinality, bounds guards, and uniqueList signed-zero consistency",
		function(g: sert.Gen)
			local d = g:dict(gen.int(1, 20), gen.int(1, 100), 3, 5)
			local n = 0
			for _ in next, d do
				n += 1
			end
			sert.ge(n, 3)
			sert.le(n, 5)
			sert.throws(function() g:dict(gen.int(1, 2), gen.int(1, 5), 4, 6) end, "unique keys")
			sert.throws(function() g:list(gen.int(1, 5), 5, 2) end, "min > max")
			sert.throws(function() g:string("ab", 5, 2) end, "min > max")
			sert.throws(function() g:bytes(5, 2) end, "min > max")

			local scalars = g:draw(gen.uniqueList(gen.pick({ -0.0, 0.0 }), 2, 2))
			local boxed = g:draw(gen.uniqueList(gen.pick({ { -0.0 }, { 0.0 } }), 2, 2))
			sert.eq(#scalars, 2)
			sert.eq(#boxed, 2)
		end,
		{ runs = 25, seed = 303 }
	)

	-- INV-PROP-11, 12 & INV-PROP-02: fuzzCtrl.cmp NaN immunity; laws.algebra inverse guard; non-convex shrink escape.
	sert.prop(
		"INV-PROP-11/12/02: fuzz cmp NaN safety, algebra inverse validation, and non-convex shrink",
		function(g: sert.Gen)
			local op = g:pick({ "<", "<=", ">", ">=", "==" })
			local cmpRecovered = false
			local sub = registry.newState()
			registry.withState(sub, function()
				fuzz.run({
					seed = 1,
					maxRuns = 2,
					budget = 1,
					emit = function() end,
					entries = {
						{
							file = "cmp.luau",
							load = function(): any
								local ctrl = (sert.env :: any)._sharedG.__SERT_FUZZ
								ctrl.reset()
								ctrl.cmp(1, op, math.huge, math.huge)
								local _, impNan = ctrl.step()
								ctrl.cmp(1, "<", 20, 5)
								local _, impFinite = ctrl.step()
								cmpRecovered = (not impNan) and impFinite
								return nil
							end,
						},
					},
				}, sert)
			end)
			sert.eq(cmpRecovered, true)

			sert.throws(function()
				(laws.algebra :: any)("inv without id", {
					gen = gen.int(1, 5),
					op = function(a: number, b: number) return a + b end,
					associative = false,
					inverse = function(a: number) return -a end,
				})
			end, "identity")

			local targetMin = g:pick({ 8, 10, 16 })
			local shrunkVal = 999
			local ncRes: any
			sert.capture(function()
				ncRes = sert.prop.run("non-convex", function(ig: sert.Gen)
					local x = ig:int(0, 200)
					if x == targetMin or x >= 80 then
						shrunkVal = x
						error("fail", 0)
					end
				end, { regressions = { corpus.encode(1, 40, { 155 }) }, runs = 1 })
			end)
			sert.eq(ncRes.ok, false)
			sert.le(shrunkVal, 80)
		end,
		{ runs = 10, seed = 304 }
	)
end)

sert.describe("review bug regressions (F03, F04, F11, F18, F19, F20)", function()
	-- F03: jsonDecode preserves indices across nulls; strict json encoding rejects mixed keys even when cnt == #t.
	sert.test("F03: jsonDecode preserves null-hole indices and strict json rejects mixed-key tables", function()
		local decoded = format.jsonDecode("[null, 1, null, 2]")
		sert.eq(rawget(decoded, 1), nil)
		sert.eq(decoded[2], 1)
		sert.eq(rawget(decoded, 3), nil)
		sert.eq(decoded[4], 2)

		local mixed: { [any]: any } = { [1] = "a", [3] = "c", [4] = "d", foo = "bar" }
		sert.throws(function() format.json(mixed, { strict = true }) end, "mixed or non%-string keys")

		local sparse: { [number]: string } = { [1] = "a", [3] = "c" }
		local encoded = format.json(sparse, { strict = true })
		sert.eq(encoded, '["a",null,"c"]')
		local round = format.jsonDecode(encoded)
		sert.eq(round[1], "a")
		sert.eq(rawget(round, 2), nil)
		sert.eq(round[3], "c")
	end)

	-- F04: failed outer beforeAll aborts entry into inner scopes (never runs inner beforeAll or afterAll).
	sert.test("F04: failed outer beforeAll short-circuits inner scope entry and leave", function()
		local log: { string } = {}
		local res = runIsolated(function()
			sert.describe("outer", function()
				sert.beforeAll(function() error("outer boom", 0) end)
				sert.afterAll(function() table.insert(log, "outer-after") end)
				sert.describe("inner1", function()
					sert.beforeAll(function() table.insert(log, "inner1-before") end)
					sert.afterAll(function() table.insert(log, "inner1-after") end)
					sert.test("t1", function() table.insert(log, "t1") end)
				end)
				sert.describe("inner2", function()
					sert.beforeAll(function() table.insert(log, "inner2-before") end)
					sert.afterAll(function() table.insert(log, "inner2-after") end)
					sert.test("t2", function() table.insert(log, "t2") end)
				end)
			end)
		end)
		sert.eq(res.failed, 2)
		sert.eq(res.passed, 0)
		sert.eq(log, {})
	end)

	-- F11: fuzz setup failures reported, lazy note errors caught, globals restored on unexpected error, tape trimmed.
	sert.test("F11: fuzz setup errors, lazy note pcall, teardown on error, and trimmed failing tape", function()
		local function decodeFuzzLine(line: string): any
			local payload = string.match(line, "^%[sert%-fuzz%] (.+)$")
			return if payload ~= nil then format.jsonDecode(payload) else nil
		end

		-- 1) Failing setup increments propsFailed and emits an error event.
		local setupEvs: { any } = {}
		local sub1 = registry.newState()
		local sum1 = registry.withState(sub1, function()
			return fuzz.run({
				seed = 1,
				maxRuns = 2,
				budget = 1,
				emit = function(line: string)
					local ev = decodeFuzzLine(line)
					if ev ~= nil then table.insert(setupEvs, ev) end
				end,
				setups = {
					{
						file = "bad_setup.luau",
						load = function(): any error("setup boom", 0) end,
					},
				},
			}, sert)
		end)
		sert.eq(sum1.failed, 1)
		local sawSetupErr = false
		for _, ev in setupEvs do
			if
				ev.event == "error"
				and ev.file == "bad_setup.luau"
				and string.find(ev.message, "setup boom", 1, true)
			then
				sawSetupErr = true
			end
		end
		sert.eq(sawSetupErr, true)

		-- 2) Unexpected error inside fuzz body still restores sert.run and __SERT_FUZZ globals before rethrowing.
		local origRun = sert.run
		local sub2 = registry.newState()
		local okThrow, throwErr = pcall(function()
			registry.withState(sub2, function()
				fuzz.run({
					seed = 1,
					maxRuns = 2,
					budget = 1,
					emit = function() error("emit boom", 0) end,
					setups = {
						{
							file = "trigger_emit.luau",
							load = function(): any error("setup fail", 0) end,
						},
					},
				}, sert)
			end)
		end)
		sert.eq(okThrow, false)
		sert.contains(tostring(throwErr), "emit boom")
		sert.ok(rawequal(sert.run, origRun), "sert.run must be restored after unexpected fuzz error")
		-- selene: allow(global_usage)
		sert.eq((_G :: any).__SERT_FUZZ, nil)
		sert.eq((sert.env :: any)._sharedG.__SERT_FUZZ, nil)

		-- 3) Lazy throwing note is caught safely and failing tape trims unconsumed tail draws.
		local failEvs: { any } = {}
		local sub3 = registry.newState()
		registry.withState(sub3, function()
			fuzz.run({
				seed = 7,
				maxRuns = 3,
				budget = 1,
				corpus = {
					["f11-trim-note"] = {
						{ seed = 7, size = 20, tape = { 5, 9, 8, 7, 6, 5, 4, 3, 2, 1 } },
					},
				},
				emit = function(line: string)
					local ev = decodeFuzzLine(line)
					if ev ~= nil then table.insert(failEvs, ev) end
				end,
				entries = {
					{
						file = "f11.luau",
						load = function(): any
							local ctrl = (sert.env :: any)._sharedG.__SERT_FUZZ
							ctrl.runProperty({
								name = "f11-trim-note",
								options = { runs = 3, seed = 7 },
								fn = function(g: any)
									local x = g:int(0, 10)
									g:note(function() error("lazy note boom", 0) end)
									if x >= 0 then error("always fails on first draw", 0) end
								end,
							})
							return nil
						end,
					},
				},
			}, sert)
		end)
		local failEv: any = nil
		for _, ev in failEvs do
			if ev.event == "failure" then
				failEv = ev
				break
			end
		end
		sert.ok(failEv ~= nil, "expected fuzz failure event")
		sert.contains(failEv.counterexample, "note raised: lazy note boom")
		local parsedTok = corpus.parseReplay(failEv.token)
		sert.ok(parsedTok ~= nil and parsedTok.kind == "tape")
		sert.le(#(parsedTok :: any).tape, 2)
	end)

	-- F18: waitFor falls back to wall-clock timeout when active env virtual clock stalls.
	sert.test("F18: waitFor terminates on wall-clock timeout when active env clock stalls", function()
		local steps = 0
		local prevEnv = registry.activeEnv()
		local stalledEnv = {
			now = 0,
			step = function()
				steps += 1
			end,
			advance = function()
				steps += 1
			end,
		}
		registry.setActiveEnv(stalledEnv)
		local ok, err = pcall(function()
			local t0 = os.clock()
			sert.throws(function()
				sert.waitFor(function() return false end, 0.03)
			end, "waitFor timed out")
			sert.throws(function()
				sert.waitFor(function() return false end, 0.03, 0.01)
			end, "waitFor timed out")
			sert.lt(os.clock() - t0, 1.0)
			sert.ge(steps, 2)
		end)
		registry.setActiveEnv(prevEnv)
		if not ok then error(err, 0) end
	end)

	-- F19: explicitly .skip'd Roblox tests do not inflate skippedRoblox / skippedRtest.
	sert.test("F19: explicitly skipped Roblox tests do not inflate skippedRoblox", function()
		local res = runIsolated(function()
			sert.describe.roblox("rbx explicit", function()
				sert.test.skip("explicitly skipped roblox", function() end)
				sert.test("target skipped roblox", function() end)
			end)
		end)
		sert.eq(res.skipped, 2)
		sert.eq(res.skippedByReason.explicit, 1)
		if not sert.isRoblox then
			sert.eq(res.skippedRoblox, 1)
			sert.eq(res.skippedRtest, 1)
			sert.eq(res.skippedByReason.roblox, 1)
		else
			sert.eq(res.skippedRoblox, 0)
		end

		local exhaustiveRes = runIsolated(function()
			sert.test.roblox("non-exhaustive roblox", function() end)
		end, { exhaustive = true })
		sert.eq(exhaustiveRes.skipped, 1)
		sert.eq(exhaustiveRes.skippedRoblox, 0)
		sert.eq(exhaustiveRes.skippedRtest, 0)

		local targetList: { sert.Target } = { "portable" }
		local targetOpts: sert.RunOptions = { targets = targetList }
		local targeted = runIsolated(function()
			sert.test.roblox("target filtered roblox", function() end)
			sert.test("portable kept", function() end)
		end, targetOpts)
		sert.eq(targeted.passed, 1)
		sert.eq(targeted.skipped, 0)
		sert.eq(targeted.skippedRoblox, 0)
		sert.eq(targeted.skippedRtest, 0)
	end)

	-- F20: non-b:iter bench reuses warmup + iterations direct loop with single invoke error isolation.
	sert.test("F20: non-b:iter benchmarks run direct calibrated/fixed loop and isolate late errors", function()
		local directCalls, lateCalls = 0, 0
		local res: sert.Results
		local captured = sert.capture(function()
			res = runIsolated(function()
				sert.bench("f20-direct", function(_b)
					directCalls += 1
				end, { warmup = 2, samples = 3, iterations = 20 })
				sert.bench("f20-late-fail", function(_b)
					lateCalls += 1
					if lateCalls == 5 then error("late bench boom", 0) end
				end, { warmup = 2, samples = 3, iterations = 10 })
			end, { bench = true })
		end)
		sert.eq(res.failed, 1)
		sert.ge(directCalls, 1 + 2 + 3 * 20)
		sert.eq(lateCalls, 5)
		sert.contains(res.failures[1], "late bench boom")
		local sawIters20 = false
		for _, line in captured do
			local jsonPart = string.match(line, "^%[sert%-x:bench%] (.+)$")
			if jsonPart ~= nil then
				local payload = format.jsonDecode(jsonPart)
				if payload.name == "f20-direct" and payload.iterations == 20 then sawIters20 = true end
			end
		end
		sert.eq(sawIters20, true)
	end)
end)

return nil

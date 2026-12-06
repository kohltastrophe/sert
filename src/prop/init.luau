--!strict
-- Property testing engine (`sert.prop`): tape draws, shrinking, bounded-exhaustive enumeration, assumption tracking, and replay.
local corpus = require("@self/corpus")
local format = require("./core/format")
local internal = require("@self/internal")
local registry = require("./core/registry")
local rng = require("./core/rng")
local util = require("./core/util")

export type Shard = registry.Shard
export type RunOptions = registry.RunOptions
export type ShrinkBudget = registry.ShrinkBudget
export type Target = registry.Target
export type Span = internal.Span
export type Hint = internal.Hint
export type GenContext = internal.GenContext
export type Gen = internal.Gen
export type Generator<T> = internal.Generator<T>
export type PropFn = internal.PropFn
export type PropOptions = internal.PropOptions
export type PropResult = {
	ok: boolean,
	cases: number,
	exhaustive: boolean,
	report: string?,
	message: string?,
	original: string?,
	seed: number?,
	replay: string?,
	tape: { number }?,
	shrunk: { number }?,
	notes: { string }?,
	attempts: number,
	stopped: boolean?,
}
export type EachFormat<T> = registry.EachFormat<T>
export type PropEachFn = <T>(
	cases: { T }
) -> (fmt: EachFormat<T>, fn: (case: T, g: GenContext) -> (), options: PropOptions?) -> ()
export type PropEachTupleFn = (
	tuples: { { any } }
) -> (fmt: EachFormat<{ any }>, fn: (...any) -> (), options: PropOptions?) -> ()
export type PropSkipApi = typeof(setmetatable(
	{} :: { each: PropEachFn, eachTuple: PropEachTupleFn },
	{} :: { __call: (self: any, name: string, fn: PropFn?, options: PropOptions?) -> () }
))
export type PropFocusApi = typeof(setmetatable(
	{} :: { each: PropEachFn, eachTuple: PropEachTupleFn },
	{} :: { __call: (self: any, name: string, fn: PropFn, options: PropOptions?) -> () }
))
export type TargetPropApi = typeof(setmetatable(
	{} :: { skip: PropSkipApi, focus: PropFocusApi, each: PropEachFn, eachTuple: PropEachTupleFn },
	{} :: { __call: (self: any, name: string, fn: PropFn, options: PropOptions?) -> () }
))
export type PropNamespace = typeof(setmetatable(
	{} :: {
		skip: PropSkipApi,
		focus: PropFocusApi,
		each: PropEachFn,
		eachTuple: PropEachTupleFn,
		roblox: TargetPropApi,
		server: TargetPropApi,
		client: TargetPropApi,
		run: (
			name: string,
			fn: PropFn,
			options: PropOptions?,
			runOptions: RunOptions?,
			capMutant: boolean?,
			filter: string?
		) -> PropResult,
	},
	{} :: { __call: (self: any, name: string, fn: PropFn, options: PropOptions?) -> () }
))
export type ShrinkCase = any
export type ShrinkEval = (candidate: { number }) -> (boolean, ShrinkCase?)
type GenImpl = internal.GenImpl

local U32, U21, U53, DEFAULT_BASE = internal.U32, internal.U21, internal.U53, internal.DEFAULT_BASE
local SHRINK_ATTEMPTS, SHRINK_SECONDS, TRACE_LINES, MUTANT_RUNS = 500, 2, 200, 5
local MUTANT_SHRINK: ShrinkBudget = { tries = 0, seconds = 0 }
local ASSUME_REJECT, PROP_OPTIONS = internal.ASSUME_REJECT, internal.PROP_OPTIONS
local SHRINK_BLOCKS, SHRINK_CHUNKS, Z_99, MAX_TARGET = { 0, 2, 1 }, { 8, 4, 2, 1 }, 2.3263478740408408, 2
local Z2_99 = Z_99 * Z_99
local xorshift32, fnv1a32 = rng.xorshift32, rng.fnv1a32
local mutant, caseSeedOf, newGen, tapeText = registry.mutant, internal.caseSeedOf, internal.newGen, internal.tapeText
local VALID_TARGETS = util.toSet({ "portable", "roblox", "server", "client" })
local NOOP_TEST: registry.TestFn = function() end
local function failOut(m: string): never error(m, util.outside()) end

local function simpler(a: { number }, b: { number }): boolean
	if #a ~= #b then return #a < #b end
	for i = 1, #a do
		if a[i] ~= b[i] then return a[i] < b[i] end
	end
	return false
end

local function spanRanges(spans: { Span }, size: number): { { number } }
	local lists: { [number]: { Span } }, order: { number }, ranges: { { number } } = {}, {}, {}
	for _, sp in spans do
		if lists[sp.list] == nil then
			lists[sp.list], order[#order + 1] = {}, sp.list
		end
		lists[sp.list][#lists[sp.list] + 1] = sp
	end
	table.sort(order)
	for _, list in order do
		local elems = lists[list]
		table.sort(elems, function(a: Span, b: Span) return a.start < b.start end)
		local n = #elems
		if size > 0 then
			for f = n - size + 1, 1, -1 do
				ranges[#ranges + 1] = { elems[f].start, elems[f + size - 1].stop }
			end
		else
			local blk = n // 2
			while blk > 2 do
				for f = 1 + (n - 1) // blk * blk, 1, -blk do
					ranges[#ranges + 1] = { elems[f].start, elems[math.min(f + blk, n + 1) - 1].stop }
				end
				blk //= 2
			end
		end
	end
	return ranges
end

local function hinted(tape: { number }, hints: { Hint }): { number }?
	if #hints == 0 then return nil end
	local sorted = table.clone(hints)
	table.sort(sorted, function(a: Hint, b: Hint) return a.first > b.first end)
	local out, floor = tape, math.huge
	for _, h in sorted do
		if h.last < floor and #h.draws <= h.last - h.first + 1 then
			local c = table.move(out, 1, h.first - 1, 1, {})
			table.move(h.draws, 1, #h.draws, h.first, c)
			c = table.move(out, h.last + 1, #out, h.first + #h.draws, c)
			if simpler(c, out) then
				out, floor = c, h.first
			end
		end
	end
	return if out ~= tape then out else nil
end

local function resolveNotes(raw: { internal.NoteEntry }): { string }
	local out: { string } = table.create(#raw, "")
	for i, e in raw do
		if type(e) == "function" then
			local ok, t = pcall(e)
			out[i] = if ok then tostring(t) else `(note raised: {format.errorText(t)})`
		else
			out[i] = e
		end
	end
	return out
end

local function caseOf(g: GenImpl, err: any): ShrinkCase
	local s = g._s
	return {
		tape = s.out,
		spans = s.spans,
		hints = s.hints,
		message = format.errorText(err),
		notes = resolveNotes(s.notes),
		exhausted = s.exhausted == true,
	}
end
local function isAssumedOut(g: GenImpl, err: any): boolean return g._s.assumedOut ~= nil or err == ASSUME_REJECT end

local function shrinkWith(
	evalCand: ShrinkEval,
	failing: ShrinkCase,
	limits: ShrinkBudget?
): (ShrinkCase, number, boolean)
	local best, attempts, timedOut = failing, 0, false
	local tries = if limits and limits.tries then limits.tries else SHRINK_ATTEMPTS
	local deadline = os.clock() + (if limits and limits.seconds then limits.seconds else SHRINK_SECONDS)
	local function budget(): boolean
		if attempts >= tries or timedOut then return false end
		if (attempts == 0 or attempts % 16 == 0 or tries <= 32) and os.clock() >= deadline then
			timedOut = true
			return false
		end
		return true
	end
	local function try(cand: { number }): boolean
		if not budget() then return false end
		attempts += 1
		local failed, nxt = evalCand(cand)
		if not failed or nxt == nil or not simpler(nxt.tape, best.tape) then return false end
		best = nxt
		return true
	end
	local function withSlot(i: number, v: number): { number }
		local c = table.clone(best.tape)
		c[i] = v
		return c
	end
	local function without(a: number, b: number): { number }
		return table.move(best.tape, b + 1, #best.tape, a, table.move(best.tape, 1, a - 1, 1, {}))
	end
	local converged = false
	repeat
		local improved = false
		local all = hinted(best.tape, best.hints)
		if all ~= nil and try(all) then
			improved = true
		elseif all ~= nil then
			local cur = 1
			while budget() and best.hints[cur] ~= nil do
				local one = hinted(best.tape, { best.hints[cur] })
				if one ~= nil and try(one) then
					improved = true
				else
					cur += 1
				end
			end
		end
		for _, blocks in SHRINK_BLOCKS do
			local cur, ranges = 1, spanRanges(best.spans, blocks)
			while budget() and ranges[cur] ~= nil do
				if try(without(ranges[cur][1], ranges[cur][2])) then
					improved, ranges, cur = true, spanRanges(best.spans, blocks), 1
				else
					cur += 1
				end
			end
		end
		for _, ch in SHRINK_CHUNKS do
			local i = 1
			while i + ch - 1 <= #best.tape and budget() do
				if try(without(i, i + ch - 1)) then
					improved = true
				else
					i += 1
				end
			end
		end
		local i = 1
		while i <= #best.tape and budget() do
			local v = best.tape[i]
			if v > 0 and (try(withSlot(i, 0)) or (v > 2 and try(withSlot(i, v // 2)))) then
				improved = true
			elseif v > 1 and try(withSlot(i, v - 1)) then
				improved = true
				local lo, hi = if v > 2 then v // 2 else 0, v - 1
				while hi - lo > 1 and budget() and best.tape[i] == hi do
					local mid = lo + (hi - lo) // 2
					if try(withSlot(i, mid)) then
						hi = mid
					else
						lo = mid
					end
				end
			else
				local probe, escaped = v // 4, false
				while probe >= 1 and budget() do
					if try(withSlot(i, probe)) then
						improved, escaped = true, true
						break
					end
					probe //= 2
				end
				if not escaped then
					i += 1
				end
			end
		end
		converged = not improved and budget()
	until converged or not budget()
	return best, attempts, not converged
end

local function indent(text: string, pad: string): string return (string.gsub(text, "\n([^\n])", "\n" .. pad .. "%1")) end

local function classifyBlock(counts: { [string]: number }, total: number, pad: string): { string }
	if total <= 0 or next(counts) == nil then return {} end
	local lines: { string } = {}
	for _, lbl in util.sortedKeys(counts) do
		local hit = counts[lbl]
		lines[#lines + 1] = `{pad}{lbl}: {hit}/{total} ({string.format("%.1f", hit * 100 / total)}%)`
	end
	return lines
end

local function wilsonFailure(coverStats: { [string]: { minPct: number, hits: number } }, total: number): string?
	if total <= 0 or next(coverStats) == nil then return nil end
	for _, lbl in util.sortedKeys(coverStats) do
		local e = coverStats[lbl]
		local pHat = e.hits / total
		if e.minPct > 0 and pHat * 100 < e.minPct then
			local upper = (
				pHat
				+ Z2_99 / (2 * total)
				+ Z_99 * math.sqrt(math.max(0, pHat * (1 - pHat) / total + Z2_99 / (4 * total * total)))
			) / (1 + Z2_99 / total)
			if upper < e.minPct / 100 or (e.minPct == 100 and e.hits < total) then
				return string.format(
					'coverage check failed for "%s": observed %d/%d (%.1f%%, 99%% upper bound %.1f%%) < required %.1f%%',
					lbl,
					e.hits,
					total,
					pHat * 100,
					upper * 100,
					e.minPct
				)
			end
		end
	end
	return nil
end

local function report(name: string, res: PropResult, where: string, replay: string, cLines: { string }): string
	local lines = { `property "{name}" failed: {indent(res.message :: string, "   ")}` }
	if res.original ~= res.message then
		lines[#lines + 1] = `   first failure: {indent(res.original :: string, "   ")}`
	end
	lines[#lines + 1] = `   {where}`
	local tape, shrunk = res.tape :: { number }, res.shrunk :: { number }
	lines[#lines + 1] =
		`   tape: {#tape} draw{if #tape == 1 then "" else "s"} → {#shrunk} after shrinking ({res.attempts} attempt{if res.attempts
				== 1
			then ""
			else "s"}{if res.stopped then ", stopped by the shrink budget" else ""}): {tapeText(shrunk)}`
	local notes = res.notes :: { string }
	if #notes > 0 then
		lines[#lines + 1] = "   trace:"
		for i, note in notes do
			if i > TRACE_LINES then
				lines[#lines + 1] = `      … {#notes - TRACE_LINES} more`
				break
			end
			lines[#lines + 1] = "      " .. indent(note, "      ")
		end
	end
	if #cLines > 0 then
		lines[#lines + 1] = "   classification:"
		table.move(cLines, 1, #cLines, #lines + 1, lines)
	end
	lines[#lines + 1] = `   {replay}`
	if res.replay ~= nil then lines[#lines + 1] = `   replay = "{res.replay}"` end
	return table.concat(lines, "\n")
end

local function fail(fn: PropFn, g: GenImpl, err: any, limits: ShrinkBudget?): PropResult
	local seed, size, exh, first = g.seed, g.size, g.exhaustive, caseOf(g, err)
	local best, attempts, stopped = shrinkWith(function(cand: { number }): (boolean, ShrinkCase?)
		local cg = newGen(seed, size, cand, exh)
		local ok, cErr = pcall(fn :: (GenContext) -> ...any, cg)
		if ok or isAssumedOut(cg, cErr) or (cg._s.exhausted and not first.exhausted) then return false, nil end
		return true, caseOf(cg, cErr)
	end, first, limits)
	local notes = best.notes
	if #notes == 0 then
		if best == first and g._s.recordDraws then
			local auto = internal.autoDraws(g)
			if #auto > 0 then notes = auto end
		elseif limits == nil or limits.tries == nil or limits.tries > 0 then
			local rg = newGen(seed, size, best.tape, exh, true)
			local rOk = pcall(fn :: (GenContext) -> ...any, rg)
			local auto = internal.autoDraws(rg)
			if not rOk and #auto > 0 then
				local resolved = resolveNotes(rg._s.notes)
				notes = if #resolved > 0 then resolved else auto
			end
		end
	end
	return {
		ok = false,
		cases = 0,
		exhaustive = exh,
		message = best.message,
		original = first.message,
		seed = if exh then nil else seed,
		tape = first.tape,
		shrunk = best.tape,
		notes = notes,
		attempts = attempts,
		stopped = stopped,
	}
end

local function tally(mark: (string | boolean)?, vacuous: boolean, why: string?): (boolean, string?)
	if mark == nil then return false, why end
	if type(mark) == "string" and (why == nil or why == "vacuous property") then return vacuous, mark end
	return vacuous, why or "vacuous property"
end

local function collectRegressions(
	propName: string,
	sources: { any },
	fullName: string,
	shortName: string,
	filter: string,
	file: string
): { corpus.ReplaySpec }
	local out: { corpus.ReplaySpec }, seen: { [string]: boolean } = {}, {}
	local function addBucket(b: any)
		local items: { any } = if type(b) == "table"
			then b
			elseif type(b) == "string" or type(b) == "number" then { b }
			else {}
		for i = 1, #items do
			local item = items[i]
			if type(item) ~= "number" and type(item) ~= "string" then
				failOut(`property "{propName}": invalid regression entry {format.repr(item)}`)
			end
			local parsed = corpus.parseReplay(item)
			if parsed == nil then
				error(`property "{propName}": invalid regression token {format.repr(item)}`, util.outside())
			end
			local k = if parsed.kind == "tape" then `tape:{item}` else `seed:{parsed.seed}`
			if not seen[k] then
				seen[k], out[#out + 1] = true, parsed
			end
		end
	end
	local function scan(t: any)
		addBucket(t[fullName])
		if shortName ~= fullName then addBucket(t[shortName]) end
		if filter ~= fullName and filter ~= shortName then addBucket(t[filter]) end
	end
	for _, src in sources do
		if type(src) == "table" then
			if src[1] ~= nil then addBucket(src) end
			scan(src)
			if file ~= "?" and type(src[file]) == "table" and src[file][1] == nil then scan(src[file]) end
		end
	end
	return out
end

local function bitWidth(n: number, cap: number): number
	local b, r = 1, n
	while r >= 2 and b < cap do
		b, r = b + 1, r // 2
	end
	return b
end

local function mutateTape(tape: { number }, ranges: { number }, nextU: () -> number, altPool: { any }?): { number }
	local copy, len = table.clone(tape), #tape
	if len == 0 then return copy end
	for _ = 1, if len > 1 and nextU() % 4 == 0 then 2 else 1 do
		local idx = 1 + nextU() % len
		for _ = 1, 4 do
			if (ranges[idx] or 0) > 0 then break end
			idx = 1 + nextU() % len
		end
		local mv = math.max(ranges[idx] or 0, 0)
		if mv > 0 then
			local cur, op = copy[idx], nextU() % 10
			if op < 3 then
				local step = if mv >= 4 and nextU() % 2 == 0 then 1 + nextU() % math.min(4, mv) else 1
				copy[idx] = math.clamp(cur + (if nextU() % 2 == 0 then step else -step), 0, mv)
			elseif op < 7 then
				local step = math.floor(2 ^ (nextU() % bitWidth(mv, 53)))
				copy[idx] = math.clamp(cur + (if nextU() % 2 == 0 then step else -step), 0, mv)
			elseif op == 7 and mv <= 0xFFFFFFFF and cur <= 0xFFFFFFFF then
				copy[idx] = math.clamp(bit32.bxor(cur, bit32.lshift(1, nextU() % bitWidth(mv, 32))), 0, mv)
			elseif op == 8 then
				local e = nextU() % 3
				copy[idx] = if e == 0 then 0 elseif e == 1 then mv else mv // 2
			elseif mv < U32 - 1 then
				copy[idx] = nextU() % (mv + 1)
			else
				local w = (nextU() % U21) * U32 + nextU() - 1
				copy[idx] = math.clamp(if mv < U53 then w % (mv + 1) else w, 0, mv)
			end
		end
	end
	if len >= 2 and nextU() % 10 == 0 then
		if altPool ~= nil and #altPool > 0 then
			local pt = altPool[1 + nextU() % #altPool]
			if #pt.tape > 1 then
				for i = 1 + nextU() % math.min(len, #pt.tape), #pt.tape do
					copy[i] = math.clamp(pt.tape[i], 0, math.max(ranges[i] or pt.ranges[i] or 0, 0))
				end
			end
		elseif len > 2 then
			local i, j = 1 + nextU() % len, 1 + nextU() % len
			if i ~= j then
				copy[i], copy[j] =
					math.clamp(copy[j], 0, math.max(ranges[i] or 0, 0)),
					math.clamp(copy[i], 0, math.max(ranges[j] or 0, 0))
			end
		end
	end
	return copy
end

local function reportTarget(fc: any, lbl: string, score: number, fullName: string)
	if type(fc) ~= "table" then return end
	if type(fc.onTarget) == "function" then pcall(fc.onTarget, lbl, score, fullName) end
	if type(fc.reportTarget) == "function" then pcall(fc.reportTarget, score, lbl, fullName) end
	if not table.isfrozen(fc) and getmetatable(fc) == nil then
		if fc.maxScore == nil or score > fc.maxScore then fc.maxScore = score end
		fc.targets = fc.targets or {}
		if
			type(fc.targets) == "table"
			and not table.isfrozen(fc.targets)
			and (fc.targets[lbl] == nil or score > fc.targets[lbl])
		then
			fc.targets[lbl] = score
		end
	end
end

local function runProperty(
	name: string,
	filter: string,
	fn: PropFn,
	opts: PropOptions,
	runOpts: RunOptions?,
	capMut: boolean?,
	fileOv: string?,
	shortOv: string?,
	fromReg: boolean?
): PropResult
	local run: RunOptions, cur = runOpts or {}, registry.currentRun()
	local cmd = run.command or "python3 tools/sert.py run"
	local file: string = if fileOv ~= nil and fileOv ~= ""
		then fileOv
		elseif opts.file ~= nil then registry.normalizeSpecFile(opts.file)
		elseif cur ~= nil and cur.file ~= "?" then cur.file
		else "?"
	local shortName: string = shortOv or (string.match(name, " > ([^>]+)$") or name)
	local isMut = capMut == true
		and opts.capMutant ~= false
		and (run.mutant ~= nil or run.mutants ~= nil or (registry.isolateDepth == 0 and mutant.get() ~= nil))
	local shrinkLim: ShrinkBudget? = if isMut then MUTANT_SHRINK else opts.shrinkBudget
	local cCounts: { [string]: number }, cTrials, covStats: { [string]: { minPct: number, hits: number } }, covTrials =
		{}, 0, {}, 0
	local fuzzCtrl: any = rawget(mutant._sharedG, "__SERT_FUZZ")
	local tPools: { [string]: { any } }, tLabels: { string }, repMax: { [string]: number } = {}, {}, {}

	local function simpleFail(cases: number, exh: boolean, msg: string, rep: string?): PropResult
		return {
			ok = false,
			cases = cases,
			exhaustive = exh,
			message = msg,
			original = msg,
			report = rep or `property "{name}" failed: {msg}`,
			attempts = 0,
		}
	end
	local function recClassify(g: GenImpl)
		cTrials += 1
		local cl: { [string]: boolean }? = g._s.classified
		if cl ~= nil then
			for lbl, hit in next, cl do
				cCounts[lbl] = (cCounts[lbl] or 0) + (if hit then 1 else 0)
			end
		end
	end
	local function recPass(g: GenImpl, trackTgt: boolean)
		recClassify(g)
		covTrials += 1
		local covs: { [string]: internal.CoverEntry }? = g._s.covers
		if covs ~= nil then
			for lbl, e in next, covs do
				local st: { minPct: number, hits: number } = covStats[lbl] or { minPct = e.minPct, hits = 0 }
				covStats[lbl], st.minPct = st, math.max(st.minPct, e.minPct)
				if e.hit then
					st.hits += 1
				end
			end
		end
		local tgts: { [string]: number }? = if trackTgt then g._s.targets else nil
		if tgts ~= nil then
			for lbl, sc in next, tgts do
				if repMax[lbl] == nil or sc > repMax[lbl] then
					repMax[lbl] = sc
					if not isMut and type(fuzzCtrl) == "table" then reportTarget(fuzzCtrl, lbl, sc, name) end
				end
				local pool = tPools[lbl]
				if pool == nil then
					pool = {}
					tPools[lbl], tLabels[#tLabels + 1] = pool, lbl
					table.sort(tLabels)
				end
				if #pool < MAX_TARGET or sc > pool[#pool].score then
					pool[#pool + 1] = { score = sc, tape = table.clone(g._s.out), ranges = table.clone(g._s.ranges) }
					table.sort(pool, function(a: any, b: any) return a.score > b.score end)
					while #pool > MAX_TARGET do
						pool[#pool] = nil
					end
				end
			end
		end
	end
	local function printClassify()
		if isMut or run.quiet or run.silent or run.compact or cTrials <= 0 or next(cCounts) == nil then return end
		local lines = { `property "{name}" classification ({cTrials} cases):` }
		local cb = classifyBlock(cCounts, cTrials, "   ")
		table.move(cb, 1, #cb, 2, lines)
		registry.output.print(table.concat(lines, "\n"))
	end
	local function failRun(g: GenImpl, err: any, where: string, cases: number, lim: ShrinkBudget?): PropResult
		local res = fail(fn, g, err, lim or shrinkLim)
		local tokSeed = if g.exhaustive then 0 else g.seed
		local okT, rawT = pcall(corpus.encode, tokSeed, g.size, res.shrunk :: { number })
		local tok: string? = if okT and type(rawT) == "string" then rawT else nil
		res.replay, res.cases = tok, cases
		local rCmd = if g.exhaustive
			then `replay: {cmd} --filter "{filter}" --exhaustive`
			else `replay: {cmd} --filter "{filter}" --replay={tok or tostring(g.seed)}`
		res.report = report(name, res, where, rCmd, classifyBlock(cCounts, cTrials, "      "))
		if not isMut and tok ~= nil and not (registry.isolateDepth > 0 and registry.output.depth() == 0) then
			registry.output.marker(
				`[sert-x:regression] {format.json({ name = name, file = file, seed = tokSeed, token = tok })}`
			)
		end
		return res
	end
	local function finishPass(total: number, exh: boolean, vac: boolean, why: string?): PropResult
		if vac then
			return simpleFail(
				total,
				exh,
				`{why or "assumption failed"} in all {total} {if exh then "programs" else "cases"}`
			)
		end
		local cf = wilsonFailure(covStats, covTrials)
		if cf ~= nil then
			local cl, cb = { `property "{name}" failed: {cf}` }, classifyBlock(cCounts, cTrials, "      ")
			if #cb > 0 then
				cl[#cl + 1] = "   classification:"
				table.move(cb, 1, #cb, 3, cl)
			end
			return simpleFail(total, exh, cf, table.concat(cl, "\n"))
		end
		printClassify()
		return { ok = true, cases = total, exhaustive = exh, attempts = 0 }
	end
	local function runOnce(
		s: number,
		sz: number,
		tape: { number }?,
		exh: boolean,
		recDraws: boolean?
	): (GenImpl, boolean, any)
		local g = newGen(s, sz, tape, exh, recDraws)
		registry.recordAssertion("prop")
		local ok, err = pcall(fn :: (GenContext) -> ...any, g)
		return g, ok, err
	end
	local vac, why: string?, discards = true, nil, 0
	local function handleTrial(
		g: GenImpl,
		ok: boolean,
		err: any,
		where: string,
		cases: number,
		trackTgt: boolean
	): (PropResult?, boolean)
		if not ok and isAssumedOut(g, err) then
			discards, why = discards + 1, why or g._s.assumedOut or "assumption failed"
			return nil, true
		elseif not ok then
			recClassify(g)
			return failRun(g, err, where, cases), false
		end
		vac, why = tally(g._s.vacuous, vac, why)
		if g._s.vacuous == nil then recPass(g, trackTgt) end
		return nil, false
	end

	if run.exhaustive then
		local bound = opts.exhaustive
		if bound == nil then failOut(`sert.prop "{name}": no exhaustive bound`) end
		local budget = run.budget or 600
		local deadline, prefix: { number }, progs = os.clock() + budget, {}, 0
		while true do
			progs += 1
			local g, ok, err = runOnce(0, (bound :: registry.ExhaustiveOption).size, prefix, true)
			local res = handleTrial(
				g,
				ok,
				err,
				`exhaustive · size {(bound :: registry.ExhaustiveOption).size} · program {progs} · tape {tapeText(
					g._s.out
				)}`,
				progs,
				false
			)
			if res ~= nil then return res end
			local out, ranges = g._s.out, g._s.ranges
			local last = #out
			while last > 0 and out[last] >= ranges[last] do
				last -= 1
			end
			if last == 0 then return finishPass(progs, true, vac, why) end
			prefix = table.move(out, 1, last, 1, {})
			prefix[last] += 1
			if os.clock() > deadline then
				return simpleFail(
					progs,
					true,
					`exhaustive budget of {budget} s exceeded after {progs} programs (tape space not exhausted)`
				)
			end
		end
	end

	local base, size = opts.seed or run.seed or DEFAULT_BASE, opts.size or 40
	if run.replay ~= nil then
		local rs = corpus.parseReplay(run.replay)
		if rs == nil then
			error(`property "{name}": malformed replay token {format.repr(run.replay)}`, util.outside())
		end
		local g, ok, err = runOnce(
			rs.seed,
			if rs.kind == "tape" then rs.size else size,
			if rs.kind == "tape" then rs.tape else nil,
			false,
			true
		)
		if not ok and not isAssumedOut(g, err) then
			recClassify(g)
			return failRun(
				g,
				err,
				`seed: base {base} · replay · case seed {rs.seed}`,
				1,
				if rs.kind == "tape" then { tries = 0 } else nil
			)
		end
		if ok and g._s.vacuous == nil then
			recClassify(g)
			printClassify()
		end
		return { ok = true, cases = 1, exhaustive = false, attempts = 0 }
	end

	local targetRuns = if isMut
		then math.min(run.runs or opts.runs or 100, MUTANT_RUNS)
		else (run.runs or opts.runs or 100)
	local nameHash = fnv1a32(name)
	local mutRng = caseSeedOf(nameHash, base, 0x7A96E7)
	if mutRng == 0 then mutRng = 1 end
	local function nextMut(): number
		mutRng = xorshift32(mutRng)
		return mutRng
	end
	local regs = collectRegressions(
		name,
		{ run.regressions, rawget(mutant._sharedG, "__SERT_REGRESSIONS"), opts.regressions },
		name,
		shortName,
		filter,
		file
	)
	local validCases, maxDiscards = 0, math.max(targetRuns * 10, 100)
	local allowFuzz = not isMut
		and type(fuzzCtrl) == "table"
		and type(fuzzCtrl.runProperty) == "function"
		and (
			not fuzzCtrl._isCliFuzzer
			or (
				registry.isolateDepth == 0
				and registry.output.depth() == 0
				and (fromReg == true or not registry.inline())
			)
		)

	if not (allowFuzz and fuzzCtrl._isCliFuzzer == true) then
		for idx, rs in regs do
			local g, ok, err = runOnce(
				rs.seed,
				if rs.kind == "tape" then rs.size else size,
				if rs.kind == "tape" then rs.tape else nil,
				false
			)
			local res, disc = handleTrial(
				g,
				ok,
				err,
				`seed: base {base} · regression {idx} · case seed {rs.seed}`,
				validCases + 1,
				true
			)
			if res ~= nil then return res end
			if not disc then
				validCases += 1
			end
		end
	end
	local regCount = validCases

	if allowFuzz then
		local fCases, fSeq, lastFail: any = 0, 0, nil
		local function fuzzTrial(tapeOv: { number }?, seedOv: number?, sizeOv: number?): { [string]: any }
			fSeq += 1
			local g, ok, err = runOnce(seedOv or caseSeedOf(nameHash, base, fSeq), sizeOv or size, tapeOv, false)
			local info: { [string]: any } = {
				ok = ok,
				assumed = false,
				vacuous = false,
				tape = table.clone(g._s.out),
				ranges = table.clone(g._s.ranges),
				seed = g.seed,
				size = g.size,
			}
			if not ok and isAssumedOut(g, err) then
				discards, why = discards + 1, why or g._s.assumedOut or "assumption failed"
				info.assumed, info.message = true, g._s.assumedOut or "assumption failed"
			elseif not ok then
				fCases += 1
				recClassify(g)
				info.targets, info.message, info._gen, info._err, lastFail =
					if g._s.targets ~= nil then table.clone(g._s.targets) else nil, format.errorText(err), g, err, info
			else
				fCases += 1
				vac, why = tally(g._s.vacuous, vac, why)
				if g._s.vacuous == nil then recPass(g, true) end
				info.vacuous, info.targets =
					g._s.vacuous ~= nil, if g._s.targets ~= nil then table.clone(g._s.targets) else nil
			end
			return info
		end
		local function fuzzShrink(fi: any?, seedOv: number?, sizeOv: number?, limOv: ShrinkBudget?): PropResult
			local tf = if type(fi) == "table" and fi._gen ~= nil then fi else lastFail
			if tf == nil then failOut(`property "{name}": shrinkFn called with no failing trial`) end
			lastFail = nil
			local g = tf._gen
			if seedOv ~= nil then g.seed = seedOv end
			if sizeOv ~= nil then g.size = sizeOv end
			return failRun(g, tf._err, `seed: base {base} · fuzz · case seed {g.seed}`, regCount + fCases, limOv)
		end
		local ctrlRes = (fuzzCtrl.runProperty :: (any) -> any)({
			fn = fn,
			name = name,
			filter = filter,
			options = opts,
			runOptions = run,
			trial = fuzzTrial,
			shrinkFn = fuzzShrink,
			meta = {
				name = name,
				shortName = shortName,
				filter = filter,
				file = file,
				baseSeed = base,
				size = size,
				runs = targetRuns,
				remainingRuns = math.max(0, targetRuns - regCount),
				maxDiscards = maxDiscards,
				regressionCount = regCount,
			},
		})
		if type(ctrlRes) == "table" then
			if ctrlRes._gen ~= nil and ctrlRes.ok == false and ctrlRes.assumed ~= true then
				return fuzzShrink(ctrlRes)
			end
			if ctrlRes.ok == false then
				return if ctrlRes.report == nil and lastFail ~= nil then fuzzShrink(lastFail) else ctrlRes :: PropResult
			end
		elseif lastFail ~= nil then
			return fuzzShrink(lastFail)
		end
		return finishPass(regCount + fCases, false, vac, why)
	end

	local runIdx, validGen, mPhase = 0, 0, 0
	while validGen < targetRuns do
		runIdx += 1
		local cSeed, forced: { number }? = caseSeedOf(nameHash, base, runIdx), nil
		if #tLabels > 0 then
			local ph = mPhase % 10
			mPhase += 1
			if ph == 2 or ph == 5 or ph == 8 then
				local pool = tPools[tLabels[1 + nextMut() % #tLabels]]
				local parent: any = if pool ~= nil and #pool > 0
					then pool[if #pool > 1 and nextMut() % 4 == 0 then 2 else 1]
					else nil
				if type(parent) == "table" and #parent.tape > 0 then
					forced = mutateTape(
						parent.tape,
						parent.ranges,
						nextMut,
						if #tLabels > 1 then tPools[tLabels[1 + nextMut() % #tLabels]] else pool
					)
				end
			end
		end
		local g, ok, err = runOnce(cSeed, size, forced, false)
		local res, disc = handleTrial(
			g,
			ok,
			err,
			`seed: base {base} · run {runIdx} of {targetRuns} · case seed {cSeed}`,
			regCount + validGen + 1,
			true
		)
		if res ~= nil then return res end
		if disc then
			if discards > maxDiscards then
				return simpleFail(
					regCount + validGen,
					false,
					`{why :: string} (discarded {discards} cases, completed {validGen} of {targetRuns} required runs)`
				)
			end
		else
			validGen += 1
		end
	end
	return finishPass(regCount + validGen, false, vac, why)
end

local function validatePropOpts(where: string, opts: PropOptions?)
	if opts == nil then return end
	registry.checkKeys(where, "option", opts, PROP_OPTIONS)
	local tv: any = opts.target
	if tv ~= nil and (type(tv) ~= "string" or not VALID_TARGETS[tv]) then
		failOut(`{where}: invalid target {format.repr(tv)} (expected portable, roblox, server, or client)`)
	end
	if opts.shrinkBudget ~= nil then
		registry.checkKeys(`{where}.shrinkBudget`, "field", opts.shrinkBudget, { "seconds", "tries" })
	end
	if opts.exhaustive ~= nil then
		registry.checkKeys(`{where}.exhaustive`, "field", opts.exhaustive, { "size" })
		local sz = opts.exhaustive.size
		if type(sz) ~= "number" or sz ~= math.floor(sz) or sz < 0 then
			failOut(`{where}.exhaustive: expected integer size >= 0, got {format.repr(sz)}`)
		end
	end
	if opts.runs ~= nil and (type(opts.runs) ~= "number" or opts.runs < 1) then
		failOut(`{where}: expected runs >= 1, got {format.repr(opts.runs)}`)
	end
end

local function definePropEntry(
	name: string,
	fn: PropFn?,
	mode: registry.Mode,
	target: Target?,
	focused: boolean,
	opts: PropOptions?,
	defaultReplay: (number | string)?
)
	local skip = mode == "skip" or (opts ~= nil and opts.skip == true)
	local function withReplay(baseRo: RunOptions?, fallbackSeed: number?): RunOptions?
		local r = defaultReplay or fallbackSeed
		if r == nil or (baseRo ~= nil and baseRo.replay ~= nil) then return baseRo end
		local c: RunOptions = if baseRo ~= nil then table.clone(baseRo) else {}
		c.replay = r
		return c
	end
	if registry.inline() then
		if skip or fn == nil then return end
		local cur, ro = registry.currentRun() :: registry.Current, registry.currentOptions()
		ro = withReplay(ro, if ro ~= nil and ro.seeds ~= nil then ro.seeds[cur.name] else nil)
		local capMut = (ro ~= nil and (ro.mutant ~= nil or ro.mutants ~= nil))
			or (registry.isolateDepth == 0 and mutant.get() ~= nil)
		local res = runProperty(`{cur.name} > {name}`, cur.name, fn, opts or {}, ro, capMut, cur.file, name)
		if not res.ok then
			if res.seed ~= nil then registry.recordInlineSeed(cur.name, res.seed) end
			error(res.report or res.message or "property failed", 0)
		end
		return
	end
	local tOpts: registry.TestOptions? = if opts ~= nil
		then {
			timeout = opts.timeout,
			skip = opts.skip,
			focus = opts.focus,
			smoke = opts.smoke,
			tags = opts.tags,
			file = opts.file,
			target = target or opts.target,
		}
		else nil
	if skip or fn == nil then
		registry.registerEntry(name, NOOP_TEST, "skip", target, focused, tOpts, nil)
		return
	end
	local propFn, att: any, reg: any = fn :: PropFn, nil, nil
	att = {
		name = name,
		exhaustive = if opts ~= nil then opts.exhaustive else nil,
		defaultSeed = if opts ~= nil and opts.seed ~= nil then opts.seed else DEFAULT_BASE,
		exec = function(ro: RunOptions, cm: boolean)
			return runProperty(att.name, att.name, propFn, opts or {}, withReplay(ro, nil), cm, reg.file, name, true)
		end,
	}
	reg = registry.registerEntry(name, function()
		local res = att.exec(registry.currentOptions() or {}, false)
		if not res.ok then error(res.report or res.message or "property failed", 0) end
	end, "run", target, focused, tOpts, att)
end

local prop: { [string]: any } = registry.buildNamespace({
	prefix = "prop",
	register = function(p, name, fn, opts, tgt, mode, focus)
		registry.checkName(p, name)
		if mode ~= "skip" or fn ~= nil then registry.checkFn(p, name, fn, opts, "(name, fn, opts?)") end
		validatePropOpts(if type(name) == "string" then `sert.{p}("{name}")` else `sert.{p}`, opts)
		definePropEntry(name, fn, mode or "run", tgt, focus, opts)
	end,
	each = {
		withExtraArg = true,
		allowNilSkip = true,
		checkOpts = validatePropOpts,
		emit = function(t, b, o, tgt, m, f) definePropEntry(t, b, m or "run", tgt, f, o) end,
	},
})

function prop.run(
	name: string,
	fn: PropFn,
	opts: PropOptions?,
	ro: RunOptions?,
	cm: boolean?,
	filter: string?
): PropResult
	return runProperty(name, filter or name, fn, opts or {}, ro, cm)
end
prop._define, prop._shrinkWith, prop._mutateTape, prop.DEFAULT_BASE, prop.mutant, prop.gen =
	definePropEntry, shrinkWith, mutateTape, DEFAULT_BASE, mutant, internal.gen

return (prop :: any) :: PropNamespace

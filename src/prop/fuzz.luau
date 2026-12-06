--!strict
--!native
-- Coverage- and comparison-guided evolutionary greybox fuzzing driver (`sert fuzz`).
local corpusCodec = require("./corpus")
local format = require("../core/format")
local prop = require("../prop")
local propInternal = require("./internal")
local registry = require("../core/registry")
local rng = require("../core/rng")

export type CorpusItem = { seed: number?, size: number?, tape: { number }? }
export type ModuleItem = { file: string, load: () -> any }
export type FuzzConfig = {
	seed: number?,
	budget: number?,
	maxRuns: number?,
	propCountHint: number?,
	filter: string?,
	grep: string?,
	greps: { string }?,
	files: { string }?,
	dictStrings: { string }?,
	dictNumbers: { number }?,
	corpus: { [string]: { CorpusItem } }?,
	regressions: { [string]: { string } }?,
	setups: { ModuleItem }?,
	specs: { ModuleItem }?,
	entries: { ModuleItem }?,
	emit: ((line: string) -> ())?,
}
export type FuzzSummary = {
	iterations: number,
	passed: number,
	failed: number,
	edges: number,
	bestCmp: number,
	seed: number,
}

local BITMAP_SIZE, dynRequire: (string) -> any, propMod: any = 65536, require :: any, prop
local mutateTapeShared: ({ number }, { number }, () -> number, any?) -> { number } = propMod._mutateTape
local shrinkWithShared: (any, any, any) -> (any, number, boolean) = propMod._shrinkWith

local BUCKET_MASK = buffer.create(256)
for cnt = 1, 255 do
	local b = if cnt <= 3 then cnt elseif cnt <= 7 then 4 elseif cnt <= 15 then 5 elseif cnt <= 31 then 6 else 7
	buffer.writeu8(BUCKET_MASK, cnt, bit32.lshift(1, b))
end

local function strDistance(a: string, b: string): number
	local la, lb = #a, #b
	local d = math.abs(la - lb) * 256
	for idx = 1, math.min(la, lb) do
		local ba, bb = string.byte(a, idx), string.byte(b, idx)
		if ba ~= bb then
			d += 1 + math.abs(ba - bb) / 256
		end
	end
	return d
end
local function clampSlot(val: number, r: number?): number
	return math.clamp(math.floor(val), 0, if r ~= nil and r >= 0 then r else 0xFFFFFFFF)
end
local function evalCmp(op: string, a: any, b: any): boolean
	return if op == "=="
		then a == b
		elseif op == "~=" then a ~= b
		elseif op == "<" then a < b
		elseif op == "<=" then a <= b
		elseif op == ">" then a > b
		elseif op == ">=" then a >= b
		else false
end

local fuzz = {}

function fuzz.run(cfg: FuzzConfig, sertMod: any): FuzzSummary
	local sert: any = sertMod
	local propApi: any = if type(sert) == "table" and type(sert.prop) == "table" then sert.prop else prop
	local emitLine: (string) -> () = if type(cfg.emit) == "function" then cfg.emit :: (string) -> () else print
	local paused = false
	local function withoutTracking<T>(fn: () -> T): T
		local prev = paused
		paused = true
		local ok, res = pcall(fn)
		paused = prev
		if not ok then error(res, 0) end
		return res
	end
	local function encodeToken(sVal: number, szVal: number, tape: { number }): string
		return withoutTracking(function(): string
			local nt = table.create(#tape, 0)
			for i = 1, #tape do
				nt[i] = math.max(0, math.floor(tape[i]))
			end
			return corpusCodec.encode(math.floor(sVal), math.max(0, math.floor(szVal)), nt)
		end)
	end
	local function emitEvent(p: { [string]: any })
		emitLine("[sert-fuzz] " .. withoutTracking(function() return format.json(p) end))
	end

	local prng = rng.new(cfg.seed or 0x5EED)
	local function randU32(): number return prng:next() end
	local function randRange(lo: number, hi: number): number
		return if hi <= lo then lo else lo + (prng:next() % (hi - lo + 1))
	end

	local charsStr: string, charMap: { [string]: number } = propInternal.CHARACTERS, {}
	for ci = 1, #charsStr do
		local ch = string.sub(charsStr, ci, ci)
		if charMap[ch] == nil then charMap[ch] = ci - 1 end
	end

	local seenBuf, hitsBuf = buffer.create(BITMAP_SIZE), buffer.create(BITMAP_SIZE)
	local seenOv: { [number]: number }, hitsOv: { [number]: number }, seenEdgeList: { number } = {}, {}, {}
	local touchedEdges: { number }, touchedN, edgesCovered = table.create(256, 0), 0, 0
	local bestCmpDist: { [number]: number }, bestCmpCount, trialMinDist: { [number]: number }, touchedCmps: { number } =
		{}, 0, {}, {}
	local dynNums: { number }, seenNum: { [number]: boolean }, dynStrs: { string }, seenStr: { [string]: boolean } =
		{}, {}, {}, {}

	local function addNum(v: any, maxN: number, lim: number, skipSmall: boolean)
		if #dynNums >= maxN or type(v) ~= "number" or v ~= v or math.abs(v) >= lim or seenNum[v] then return end
		if skipSmall and (v == 0 or v == 1 or v == -1 or math.floor(v) ~= v) then return end
		seenNum[v], dynNums[#dynNums + 1] = true, v
	end
	local function addStr(v: any, minL: number)
		if #dynStrs >= 128 or type(v) ~= "string" or #v < minL or #v > 64 or seenStr[v] then return end
		seenStr[v], dynStrs[#dynStrs + 1] = true, v
	end
	if cfg.dictNumbers ~= nil then
		for _, n in cfg.dictNumbers do
			addNum(n, 1e9, 1e15, false)
		end
	end
	if cfg.dictStrings ~= nil then
		for _, s in cfg.dictStrings do
			addStr(s, 1)
		end
	end

	local fuzzCtrl: { [string]: any } =
		{ _isCliFuzzer = true, dict = { strings = cfg.dictStrings or {}, numbers = cfg.dictNumbers or {} } }
	function fuzzCtrl.edge(id: number)
		if paused then return end
		if id >= 0 and id < BITMAP_SIZE and id == math.floor(id) then
			local prev = buffer.readu8(hitsBuf, id)
			if prev == 0 then
				buffer.writeu8(hitsBuf, id, 1)
				touchedN += 1
				touchedEdges[touchedN] = id
			elseif prev < 255 then
				buffer.writeu8(hitsBuf, id, prev + 1)
			end
		else
			local prev = hitsOv[id] or 0
			if prev == 0 then
				touchedN += 1
				touchedEdges[touchedN] = id
			end
			hitsOv[id] = prev + 1
		end
	end
	function fuzzCtrl.cmp(id: number, op: string, a: any, b: any): boolean
		local res = evalCmp(op, a, b)
		if paused or res then return res end
		local ta, tb, dist: number? = type(a), type(b), nil
		if ta == "number" and tb == "number" and a == a and b == b then
			local na, nb = a :: number, b :: number
			addNum(na, 256, 1e12, true)
			addNum(nb, 256, 1e12, true)
			dist = if op == "=="
				then math.abs(na - nb)
				elseif op == "<" then (na - nb) + 1e-6
				elseif op == "<=" then na - nb
				elseif op == ">" then (nb - na) + 1e-6
				elseif op == ">=" then nb - na
				elseif op == "~=" then 1
				else nil
		elseif ta == "string" and tb == "string" and (op == "==" or op == "~=") then
			addStr(a, 2)
			addStr(b, 2)
			dist = if op == "==" then strDistance(a :: string, b :: string) else 1
		end
		if dist ~= nil and dist == dist and dist >= 0 and dist < math.huge then
			local pm = trialMinDist[id]
			if pm == nil then
				trialMinDist[id], touchedCmps[#touchedCmps + 1] = dist, id
			elseif dist < pm then
				trialMinDist[id] = dist
			end
		end
		return res
	end
	function fuzzCtrl.score(): number return edgesCovered end
	function fuzzCtrl.bestCmp(): number return bestCmpCount end
	function fuzzCtrl.reset()
		buffer.fill(seenBuf, 0, 0, BITMAP_SIZE)
		buffer.fill(hitsBuf, 0, 0, BITMAP_SIZE)
		seenOv, hitsOv, seenEdgeList, touchedN, edgesCovered = {}, {}, {}, 0, 0
		bestCmpDist, bestCmpCount, trialMinDist, touchedCmps = {}, 0, {}, {}
	end
	function fuzzCtrl.step(): (boolean, boolean)
		local newCov, distImp = false, false
		for i = 1, touchedN do
			local id = touchedEdges[i]
			if id >= 0 and id < BITMAP_SIZE and id == math.floor(id) then
				local cnt = buffer.readu8(hitsBuf, id)
				buffer.writeu8(hitsBuf, id, 0)
				if cnt > 0 then
					local mask, pm = buffer.readu8(BUCKET_MASK, cnt), buffer.readu8(seenBuf, id)
					if pm == 0 then
						edgesCovered += 1
						seenEdgeList[#seenEdgeList + 1] = id
					end
					if bit32.band(pm, mask) == 0 then
						buffer.writeu8(seenBuf, id, bit32.bor(pm, mask))
						newCov = true
					end
				end
			else
				local cnt = hitsOv[id] or 0
				hitsOv[id] = 0
				if cnt > 0 then
					local mask, pm = buffer.readu8(BUCKET_MASK, math.min(cnt, 255)), seenOv[id] or 0
					if pm == 0 then
						edgesCovered += 1
						seenEdgeList[#seenEdgeList + 1] = id
					end
					if bit32.band(pm, mask) == 0 then
						seenOv[id], newCov = bit32.bor(pm, mask), true
					end
				end
			end
		end
		touchedN = 0
		for i = 1, #touchedCmps do
			local id = touchedCmps[i]
			local d = trialMinDist[id]
			trialMinDist[id] = nil
			if d ~= nil and (bestCmpDist[id] == nil or d < bestCmpDist[id]) then
				bestCmpDist[id], bestCmpCount, distImp = d, bestCmpCount + 1, true
			end
		end
		table.clear(touchedCmps)
		return newCov, distImp
	end

	local function spliceNum(tape: { number }, ranges: { number }): boolean
		if #dynNums == 0 or #tape == 0 then return false end
		local num = dynNums[randRange(1, #dynNums)]
		local absN, cands: { number } = math.abs(math.floor(num)), {}
		for i = 1, #tape do
			if (ranges[i] or 0xFFFFFFFF) >= absN and (ranges[i] or 0) > 1 then cands[#cands + 1] = i end
		end
		if #cands == 0 then return false end
		local idx = cands[randRange(1, #cands)]
		local r, hasSign = ranges[idx] or 0xFFFFFFFF, idx > 1 and ranges[idx - 1] == 1
		if num < 0 then
			if hasSign then
				tape[idx - 1], tape[idx] = 1, clampSlot(absN - 1, r)
			else
				tape[idx] = clampSlot(absN, r)
			end
		else
			if hasSign then tape[idx - 1] = 0 end
			local roll = randRange(0, 9)
			tape[idx] = clampSlot(absN + (if roll == 0 then -1 elseif roll == 1 then 1 else 0), r)
		end
		return true
	end
	local function spliceStr(tape: { number }, ranges: { number }): boolean
		if #dynStrs == 0 or #tape == 0 then return false end
		local s, cr, pos: number? = dynStrs[randRange(1, #dynStrs)], #charsStr - 1, nil
		for i = 1, #tape do
			if ranges[i] == cr or ranges[i] == 255 then
				pos = if i > 1 and ranges[i - 1] == 1 then i - 1 else i
				break
			end
		end
		if pos == nil then return false end
		local p = pos :: number
		local isB, hasM, enc: { number } =
			ranges[p] == 255 or (p < #ranges and ranges[p + 1] == 255), ranges[p] == 1, {}
		for ci = 1, #s do
			if hasM then enc[#enc + 1] = 1 end
			enc[#enc + 1] = if isB then string.byte(s, ci) else (charMap[string.sub(s, ci, ci)] or 0)
		end
		if hasM then enc[#enc + 1] = 0 end
		local reb = table.move(tape, 1, p - 1, 1, {})
		table.move(enc, 1, #enc, p, reb)
		table.move(tape, p + #enc, #tape, p + #enc, reb)
		table.clear(tape)
		table.move(reb, 1, #reb, 1, tape)
		return true
	end
	local function mutateEntry(entry: any, corpus: { any }): ({ number }, number, number)
		local tape, ranges, mode = table.clone(entry.tape or {}), entry.ranges or {}, randRange(1, 10)
		if mode <= 2 and #corpus >= 2 and #tape >= 2 and #(corpus[randRange(1, #corpus)].tape or {}) >= 2 then
			local ot = corpus[randRange(1, #corpus)].tape or {}
			if #ot >= 2 then
				local cutA = randRange(1, #tape)
				tape = table.move(ot, randRange(1, #ot), #ot, cutA + 1, table.move(tape, 1, cutA, 1, {}))
			else
				tape = mutateTapeShared(tape, ranges, randU32, corpus)
			end
		elseif mode <= 6 then
			tape = mutateTapeShared(tape, ranges, randU32, corpus)
		elseif mode <= 8 then
			local okS = if randRange(0, 1) == 0 then spliceNum(tape, ranges) else spliceStr(tape, ranges)
			if not okS and not spliceNum(tape, ranges) and not spliceStr(tape, ranges) then
				tape = mutateTapeShared(tape, ranges, randU32, corpus)
			end
		else
			for _ = 1, randRange(2, 4) do
				local roll = randRange(1, 5)
				if roll == 4 then
					spliceNum(tape, ranges)
				elseif roll == 5 then
					spliceStr(tape, ranges)
				else
					tape = mutateTapeShared(tape, ranges, randU32, corpus)
				end
			end
		end
		return tape, entry.seed, entry.size
	end

	local totalIters, propsPassed, propsFailed, curFile = 0, 0, 0, ""
	local cEdgesSeen: { [number]: boolean }, cEdgesCnt, cCmpsSeen: { [number]: boolean }, cCmpsCnt = {}, 0, {}, 0
	local campaignDeadline = os.clock() + (cfg.budget or 5.0)

	local function fuzzSingleProperty(ctx: any): any
		fuzzCtrl.reset()
		local meta = if type(ctx.meta) == "table" then ctx.meta else {}
		local name: string, propFn, trialHook, shrinkHook =
			ctx.name or meta.name or "(property)", ctx.fn, ctx.trial, ctx.shrinkFn
		local opts, rOpts =
			ctx.options or { seed = meta.baseSeed, size = meta.size, file = meta.file }, ctx.runOptions or {}
		local baseSeed: number, size: number, maxRuns =
			opts.seed or rOpts.seed or cfg.seed or propApi.DEFAULT_BASE or 0x5EED, opts.size or 40, cfg.maxRuns
		local slice = math.max(
			0.05,
			(campaignDeadline - os.clock()) / math.max(1, (cfg.propCountHint or 1) - (propsPassed + propsFailed))
		)
		local propDeadline = if maxRuns == nil
			then math.min(campaignDeadline, os.clock() + slice)
			else campaignDeadline + 30.0
		local fileRel: string, propLine: number? = opts.file or meta.file or curFile, nil
		if type(propFn) == "function" then
			local okL, ln = pcall(debug.info :: any, propFn, "l")
			if okL and type(ln) == "number" and ln > 0 then propLine = ln end
		end
		local function evalTrial(sVal: number, szVal: number, forced: { number }?): (boolean, boolean, any, any)
			if type(trialHook) == "function" then
				local tr = (trialHook :: (...any) -> any)(forced, sVal, szVal)
				if type(tr) == "table" then
					local gl = tr._gen
						or { _s = { out = tr.tape or {}, ranges = tr.ranges or {}, targets = tr.targets, notes = {} } }
					if tr.assumed == true then return true, true, nil, gl end
					return tr.ok == true,
						false,
						if tr.ok == true then nil else (tr._err or tr.message or "property failed"),
						gl
				end
			end
			local g: any = propApi.gen(sVal, szVal, forced)
			local ok, err = pcall(propFn, g)
			if not ok and type(err) == "table" and g ~= nil and g._s ~= nil and g._s.assumedOut ~= nil then
				return true, true, nil, g
			end
			return ok, false, err, g
		end
		local corpusList: { any }, initSeeds: { CorpusItem } = {}, {}
		local function addRegs(list: any)
			if type(list) ~= "table" then return end
			for _, tok in list do
				local p = withoutTracking(function() return corpusCodec.parseReplay(tok) end)
				if p ~= nil then
					initSeeds[#initSeeds + 1] = {
						seed = p.seed,
						size = if p.kind == "tape" then p.size else size,
						tape = if p.kind == "tape" then p.tape else nil,
					}
				end
			end
		end
		if cfg.regressions ~= nil then
			addRegs(cfg.regressions[name])
			if type(meta.shortName) == "string" and meta.shortName ~= name then
				addRegs(cfg.regressions[meta.shortName])
			end
		end
		addRegs(opts.regressions)
		if cfg.corpus ~= nil and type(cfg.corpus[name]) == "table" then
			table.move(cfg.corpus[name], 1, #cfg.corpus[name], #initSeeds + 1, initSeeds)
		end

		local failed, failInfo: any, propRuns, bestTgt: { [string]: number } = false, nil, 0, {}
		local function mkCase(t: { number }, s: any, e: any): any
			return {
				tape = t,
				spans = (s and s.spans) or {},
				hints = (s and s.hints) or {},
				message = format.errorText(e),
				notes = {},
			}
		end
		local function record(
			ok: boolean,
			disc: boolean,
			err: any,
			g: any,
			tSeed: number,
			tSize: number,
			used: { number }
		)
			local newCov, distImp = fuzzCtrl.step()
			propRuns, totalIters = propRuns + 1, totalIters + 1
			if disc then return end
			local gs = if g ~= nil then g._s else nil
			if not ok then
				local outRef = if gs and gs.out then gs.out else used
				local trimmed = table.clone(if #outRef > 0 then outRef else used)
				local minTape: { number }, minErr: any, notes: { string }, tok, canRes: any = trimmed, err, {}, "", nil
				if type(shrinkHook) == "function" then
					canRes = withoutTracking(
						function()
							return (shrinkHook :: any)(
								{ _gen = g, _err = err, seed = tSeed, size = tSize },
								tSeed,
								tSize
							)
						end
					)
					if type(canRes) == "table" then
						minTape, minErr =
							if type(canRes.shrunk) == "table" then canRes.shrunk else minTape,
							if canRes.message ~= nil then canRes.message else minErr
						if type(canRes.notes) == "table" then
							for _, nt in canRes.notes do
								notes[#notes + 1] = tostring(nt)
							end
						end
					end
					tok = if type(canRes) == "table" and type(canRes.replay) == "string"
						then canRes.replay
						else encodeToken(tSeed, tSize, minTape)
				else
					local mg: any = nil
					local bc = withoutTracking(function(): any
						local best = shrinkWithShared(function(cand: { number })
							local cOk, cDisc, cErr, cG = evalTrial(tSeed, tSize, cand)
							if cOk or cDisc then return false, nil end
							local cs = if cG then cG._s else nil
							return true, mkCase(if cs and cs.out and #cs.out > 0 then cs.out else cand, cs, cErr)
						end, mkCase(trimmed, gs, err), { tries = 180, seconds = 0.5 })
						local _, _, _, mg2 = evalTrial(tSeed, tSize, best.tape)
						mg = mg2
						return best
					end)
					minTape, minErr, tok = bc.tape, bc.message, encodeToken(tSeed, tSize, bc.tape)
					if mg and mg._s and mg._s.notes then
						for _, nt in mg._s.notes do
							if type(nt) == "function" then
								local nOk, nVal = pcall(nt)
								notes[#notes + 1] = if nOk
									then tostring(nVal)
									else `(note raised: {format.errorText(nVal)})`
							else
								notes[#notes + 1] = tostring(nt)
							end
						end
					end
				end
				local errMsg = format.errorText(minErr or err or "property failed")
				local ce = if #notes > 0
					then table.concat(notes, "; ")
					else string.format("tape[%d] seed=%d", #minTape, tSeed)
				failed, failInfo = true, { message = errMsg, replay = tok, seed = tSeed, propResult = canRes }
				emitEvent({
					event = "failure",
					name = name,
					file = fileRel,
					line = if propLine ~= nil then math.floor(propLine) else nil,
					message = errMsg,
					counterexample = ce,
					token = tok,
					seed = math.floor(tSeed),
					runs = propRuns,
				})
				return
			end
			local tgtImp = false
			if gs and type(gs.targets) == "table" then
				for lbl, sc in gs.targets do
					if type(sc) == "number" and sc == sc and (bestTgt[lbl] == nil or sc > bestTgt[lbl]) then
						bestTgt[lbl], tgtImp = sc, true
					end
				end
			end
			local interesting = newCov or distImp or tgtImp
			if interesting or #corpusList < 12 then
				local outTape = table.clone(if gs and gs.out then gs.out else used)
				corpusList[#corpusList + 1] = {
					seed = tSeed,
					size = tSize,
					tape = outTape,
					ranges = if gs and gs.ranges then table.clone(gs.ranges) else {},
					interesting = interesting,
				}
				if interesting then
					emitEvent({
						event = "corpus",
						prop = name,
						file = fileRel,
						token = encodeToken(tSeed, tSize, outTape),
						edges = edgesCovered,
					})
				end
			end
		end

		for _, item in initSeeds do
			if failed or (maxRuns ~= nil and propRuns >= maxRuns) then break end
			local s, sz = item.seed or baseSeed, item.size or size
			local ok, disc, err, g = evalTrial(s, sz, item.tape)
			record(ok, disc, err, g, s, sz, item.tape or {})
		end
		local randIdx = 0
		while not failed do
			if maxRuns ~= nil then
				if propRuns >= maxRuns then break end
			elseif propRuns % 8 == 0 and os.clock() >= propDeadline then
				break
			end
			if #corpusList < 8 or randRange(1, 5) == 1 then
				randIdx += 1
				local cSeed = propInternal.caseSeed(name, baseSeed, randIdx)
				local ok, disc, err, g = evalTrial(cSeed, size, nil)
				record(ok, disc, err, g, cSeed, size, if g and g._s and g._s.out then g._s.out else {})
			else
				local parent = corpusList[if randRange(0, 1) == 0
					then randRange(math.max(1, #corpusList - 8), #corpusList)
					else randRange(1, #corpusList)]
				local mutTape, mSeed, mSize = mutateEntry(parent, corpusList)
				local ok, disc, err, g = evalTrial(mSeed, mSize, mutTape)
				record(ok, disc, err, g, mSeed, mSize, mutTape)
			end
		end
		for _, ek in seenEdgeList do
			if not cEdgesSeen[ek] then
				cEdgesSeen[ek], cEdgesCnt = true, cEdgesCnt + 1
			end
		end
		for ck in bestCmpDist do
			if not cCmpsSeen[ck] then
				cCmpsSeen[ck], cCmpsCnt = true, cCmpsCnt + 1
			end
		end
		if failed then
			propsFailed += 1
			if type(failInfo.propResult) == "table" then
				local pr: { [string]: any } = table.clone(failInfo.propResult :: any)
				pr.cases = propRuns
				return pr
			end
			return {
				ok = false,
				cases = propRuns,
				exhaustive = false,
				message = failInfo.message,
				original = failInfo.message,
				report = failInfo.message,
				seed = failInfo.seed,
				replay = failInfo.replay,
				attempts = 1,
			}
		end
		propsPassed += 1
		return { ok = true, cases = propRuns, exhaustive = false, attempts = 0 }
	end

	function fuzzCtrl.runProperty(ctx: any)
		return if type(ctx) == "table" and (type(ctx.fn) == "function" or type(ctx.trial) == "function")
			then fuzzSingleProperty(ctx)
			else nil
	end

	local rtMod: any, prevRt: any = nil, nil
	pcall(function()
		local okRt, rt: any = pcall(dynRequire, "@__SERT_FUZZ")
		if okRt and type(rt) == "table" then
			rtMod, prevRt, rt.ctrl = rt, rt.ctrl, fuzzCtrl
		end
	end)
	local slots: { { tbl: any, key: string, prev: any } } = {}
	local function bind(tbl: any, key: string, val: any)
		if type(tbl) == "table" and not table.isfrozen(tbl) then
			slots[#slots + 1] = { tbl = tbl, key = key, prev = rawget(tbl, key) }
			rawset(tbl, key, val)
		end
	end
	-- selene: allow(global_usage)
	bind(_G, "__SERT_FUZZ", fuzzCtrl)
	if type(sert) == "table" and type(sert.env) == "table" then bind(sert.env._sharedG, "__SERT_FUZZ", fuzzCtrl) end
	if type(propApi.mutant) == "table" then
		bind(propApi.mutant._sharedG, "__SERT_FUZZ", fuzzCtrl)
		if cfg.regressions ~= nil then bind(propApi.mutant._sharedG, "__SERT_REGRESSIONS", cfg.regressions) end
	end

	local origRun, ranViaEntry = if type(sert) == "table" then sert.run else nil, false
	local function patchedRun(opts: any)
		ranViaEntry = true
		local m: { [string]: any } = if type(opts) == "table" then table.clone(opts) else {}
		m.filter, m.grep, m.greps = cfg.filter or m.filter, cfg.grep or m.grep, cfg.greps or m.greps
		if cfg.files ~= nil and #cfg.files > 0 then m.files = cfg.files end
		local tlim = math.max((cfg.budget or 5.0) + 30, 120)
		m.seed, m.quiet, m.markers, m.raise, m.timeout, m.testTimeout = cfg.seed, true, false, false, tlim, tlim
		return origRun(m)
	end
	if type(sert) == "table" and type(origRun) == "function" then sert.run = patchedRun end

	local bodyOk, bodyErr = pcall(function()
		local wanted = registry.normalizeWantedFiles(cfg.files)
		local function runMods(list: { ModuleItem }?, bySpec: boolean)
			if list == nil then return end
			for _, item in list do
				if not bySpec or registry.fileMatches(item.file, wanted) then
					curFile = item.file
					local ok, err = pcall(item.load)
					if not ok then
						propsFailed += 1
						emitEvent({ event = "error", file = item.file, message = tostring(err) })
					end
				end
			end
		end
		if cfg.setups ~= nil then
			for _, sItem in cfg.setups do
				local ok, err = pcall(sItem.load)
				if not ok then
					propsFailed += 1
					emitEvent({ event = "error", file = sItem.file, message = tostring(err) })
				end
			end
		end
		runMods(cfg.specs, true)
		runMods(cfg.entries, false)
		if not ranViaEntry and cfg.specs ~= nil and #cfg.specs > 0 and type(origRun) == "function" then
			local ok, err = pcall(patchedRun, {})
			if not ok then
				propsFailed += 1
				emitEvent({ event = "error", file = "", message = tostring(err) })
			end
		end
	end)

	if type(sert) == "table" and type(origRun) == "function" then sert.run = origRun end
	if rtMod ~= nil then rtMod.ctrl = prevRt end
	for i = #slots, 1, -1 do
		rawset(slots[i].tbl, slots[i].key, slots[i].prev)
	end
	if not bodyOk then error(bodyErr, 0) end

	local summary: FuzzSummary = {
		iterations = totalIters,
		passed = propsPassed,
		failed = propsFailed,
		edges = cEdgesCnt,
		bestCmp = cCmpsCnt,
		seed = math.floor(cfg.seed or 0x5EED),
	}
	local doneEv: { [string]: any } = table.clone(summary :: any)
	doneEv.event = "done"
	emitEvent(doneEv)
	return summary
end

return fuzz

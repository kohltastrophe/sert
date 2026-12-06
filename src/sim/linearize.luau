--!strict
-- Wing & Gong / Porcupine concurrent history linearizability checker (`Linearize`) and monotonic concurrency recorder.

local Spec = require("./spec")
local format = require("../core/format")
local registry = require("../core/registry")
local util = require("../core/util")

export type Operation<Arg = any, Res = any> = {
	proc: number | string,
	op: string,
	arg: Arg,
	res: Res,
	callAt: number,
	retAt: number,
	extraRes: { any }?,
	err: string?,
}
export type SequentialModel<State, Arg = any, Res = any> = {
	init: () -> State,
	step: (state: State, op: string, arg: Arg, res: Res) -> (boolean, State),
	hash: ((state: State) -> string | number)?,
	partition: ((op: Operation<Arg, Res>) -> string | number)?,
}
export type LinearizeResult = { ok: boolean, message: string?, timeline: string?, conflicts: { Operation<any, any> }? }
export type OperationHandle = { proc: number | string, op: string, arg: any, callAt: number, seq: number }
export type Recorder = {
	call: (self: Recorder, proc: number | string, op: string, arg: any) -> OperationHandle,
	finish: (self: Recorder, handle: OperationHandle, res: any) -> Operation<any, any>,
	wrap: <R...>(self: Recorder, proc: number | string, op: string, arg: any, fn: () -> R...) -> R...,
	operations: (self: Recorder) -> { Operation<any, any> },
}

type IndexedOp = { op: Operation<any, any>, origIdx: number }
type SolveResult = { ok: boolean, bestDepth: number, blockedOp: Operation<any, any>?, visitedCount: number }

local Linearize = {}
local BIT_MASKS = table.create(32, 0)
for b = 1, 32 do
	BIT_MASKS[b] = bit32.lshift(1, b - 1)
end

local function req(cond: boolean, msg: string)
	if not cond then error(msg, util.outside()) end
end
local function isFinite(n: any): boolean return type(n) == "number" and n == n and math.abs(n) ~= math.huge end
local function opOrder(a: Operation<any, any>, b: Operation<any, any>): boolean
	if a.callAt ~= b.callAt then return a.callAt < b.callAt end
	if a.retAt ~= b.retAt then return a.retAt < b.retAt end
	return tostring(a.proc) < tostring(b.proc)
end

local function stateVisitKey<State>(model: SequentialModel<State, any, any>, state: State): any
	if model.hash ~= nil then
		local h = model.hash(state)
		if type(h) == "number" then return if h ~= h then "n:nan" elseif h == 0 then 0 else h end
		return `s:{tostring(h)}`
	end
	local t = type(state)
	if t == "number" then return if state ~= state then "n:nan" elseif state == 0 then 0 else state end
	if t == "boolean" then return state end
	return Spec.canonicalize(state)
end

local function invokeStep<State>(
	model: SequentialModel<State, any, any>,
	state: State,
	op: Operation<any, any>
): (boolean, State)
	local working = if type(state) == "table" then Spec.deepClone(state) else state
	local arg = if type(op.arg) == "table" then Spec.deepClone(op.arg) else op.arg
	local res = if type(op.res) == "table" then Spec.deepClone(op.res) else op.res
	local okStep, nextState = model.step(working, op.op, arg, res)
	if okStep then return true, if nextState == nil and type(working) == "table" then working else nextState end
	return false, state
end

local function solvePartition<State>(model: SequentialModel<State, any, any>, ops: { Operation<any, any> }): SolveResult
	local n = #ops
	if n == 0 then return { ok = true, bestDepth = 0, blockedOp = nil, visitedCount = 0 } end
	local callSorted: { IndexedOp } = {}
	for i = 1, n do
		callSorted[i] = { op = ops[i], origIdx = i }
	end
	table.sort(callSorted, function(a: IndexedOp, b: IndexedOp): boolean
		if a.op.callAt ~= b.op.callAt then return a.op.callAt < b.op.callAt end
		if a.op.retAt ~= b.op.retAt then return a.op.retAt < b.op.retAt end
		return a.origIdx < b.origIdx
	end)
	local callOps: { Operation<any, any> }, callAts: { number }, retOrder: { number } = {}, {}, {}
	for i = 1, n do
		local op = callSorted[i].op
		callOps[i], callAts[i], retOrder[i] = op, op.callAt, i
	end
	table.sort(retOrder, function(ia: number, ib: number): boolean
		local a, b = callOps[ia], callOps[ib]
		if a.retAt ~= b.retAt then return a.retAt < b.retAt end
		if a.callAt ~= b.callAt then return a.callAt < b.callAt end
		return ia < ib
	end)

	local visitedCount, bestDepth, blockedOp: Operation<any, any>? = 0, -1, nil
	local initState = model.init()
	local initKey, solved = stateVisitKey(model, initState), false

	if n <= 32 then
		local visited: { [number]: { [any]: boolean } } = {}
		local function dfs32(state: State, stateKey: any, mask: number, depth: number, retCur: number): boolean
			if depth == n then
				bestDepth = n
				return true
			end
			local bucket = visited[mask]
			if bucket ~= nil and bucket[stateKey] then return false end
			while retCur <= n and bit32.btest(mask, BIT_MASKS[retOrder[retCur]]) do
				retCur += 1
			end
			local minRetOp = callOps[retOrder[retCur]]
			if depth > bestDepth then
				bestDepth, blockedOp = depth, minRetOp
			end
			for i = 1, n do
				if callAts[i] > minRetOp.retAt then break end
				local bit = BIT_MASKS[i]
				if not bit32.btest(mask, bit) then
					local okStep, nextState = invokeStep(model, state, callOps[i])
					if
						okStep
						and dfs32(nextState, stateVisitKey(model, nextState), bit32.bor(mask, bit), depth + 1, retCur)
					then
						return true
					end
				end
			end
			if bucket == nil then
				bucket = {}
				visited[mask] = bucket
			end
			bucket[stateKey] = true
			visitedCount += 1
			return false
		end
		solved = dfs32(initState, initKey, 0, 0, 1)
	else
		local wc = math.ceil(n / 32)
		local done, sigParts, visited: { [string]: { [any]: boolean } } = table.create(wc, 0), table.create(wc, ""), {}
		local function hasBit(idx: number): boolean
			local z = idx - 1
			return bit32.btest(done[bit32.rshift(z, 5) + 1], BIT_MASKS[(z % 32) + 1])
		end
		local function dfsWide(state: State, stateKey: any, depth: number, retCur: number): boolean
			if depth == n then
				bestDepth = n
				return true
			end
			for w = 1, wc do
				sigParts[w] = string.format("%08x", done[w])
			end
			local sig = table.concat(sigParts)
			local bucket = visited[sig]
			if bucket ~= nil and bucket[stateKey] then return false end
			while retCur <= n and hasBit(retOrder[retCur]) do
				retCur += 1
			end
			local minRetOp = callOps[retOrder[retCur]]
			if depth > bestDepth then
				bestDepth, blockedOp = depth, minRetOp
			end
			for i = 1, n do
				if callAts[i] > minRetOp.retAt then break end
				if not hasBit(i) then
					local okStep, nextState = invokeStep(model, state, callOps[i])
					if okStep then
						local z = i - 1
						local wi, bm = bit32.rshift(z, 5) + 1, BIT_MASKS[(z % 32) + 1]
						done[wi] = bit32.bor(done[wi], bm)
						if dfsWide(nextState, stateVisitKey(model, nextState), depth + 1, retCur) then return true end
						done[wi] = bit32.band(done[wi], bit32.bnot(bm))
					end
				end
			end
			if bucket == nil then
				bucket = {}
				visited[sig] = bucket
			end
			bucket[stateKey] = true
			visitedCount += 1
			return false
		end
		solved = dfsWide(initState, initKey, 0, 1)
	end
	return {
		ok = solved,
		bestDepth = if solved then n else math.max(0, bestDepth),
		blockedOp = if solved then nil else blockedOp,
		visitedCount = visitedCount,
	}
end

local function minimizeConflicts<State>(
	model: SequentialModel<State, any, any>,
	ops: { Operation<any, any> },
	initSolve: SolveResult
): ({ Operation<any, any> }, SolveResult)
	local ordered = table.clone(ops)
	table.sort(ordered, opOrder)
	local windows: { { Operation<any, any> } }, curWin: { Operation<any, any> }, maxRet = {}, {}, -math.huge
	for _, op in ordered do
		if #curWin > 0 and op.callAt > maxRet then
			table.insert(windows, curWin)
			curWin, maxRet = {}, -math.huge
		end
		table.insert(curWin, op)
		if op.retAt > maxRet then maxRet = op.retAt end
	end
	if #curWin > 0 then table.insert(windows, curWin) end
	local function flatten(ws: { { Operation<any, any> } }, upTo: number): { Operation<any, any> }
		local out: { Operation<any, any> } = {}
		for w = 1, upTo do
			for _, op in ws[w] do
				table.insert(out, op)
			end
		end
		return out
	end
	local lo, hi, failWin, curSolve = 1, #windows, #windows, initSolve
	if #windows > 1 then
		while lo <= hi do
			local mid = math.floor((lo + hi) / 2)
			local res = solvePartition(model, flatten(windows, mid))
			if res.ok then
				lo = mid + 1
			else
				failWin, curSolve, hi = mid, res, mid - 1
			end
		end
	end
	local kept: { { Operation<any, any> } }, idx = table.move(windows, 1, failWin, 1, {}), 1
	while idx < #kept and #kept > 2 do
		local cand = table.clone(kept)
		table.remove(cand, idx)
		local rf = solvePartition(model, flatten(cand, #cand))
		if not rf.ok and solvePartition(model, flatten(cand, #cand - 1)).ok then
			kept, curSolve = cand, rf
		else
			idx += 1
		end
	end
	local current, gran = flatten(kept, #kept), 2
	while #current > 2 do
		local len = #current
		if gran > len then gran = len end
		local chunk, shrunk, off = math.max(1, math.floor(len / gran)), false, 1
		while off <= len do
			local stopIdx = math.min(len, off + chunk - 1)
			local rem = stopIdx - off + 1
			if len - rem >= 2 then
				local trial: { Operation<any, any> }, ti = table.create(len - rem) :: any, 0
				for i = 1, len do
					if i < off or i > stopIdx then
						ti += 1
						trial[ti] = current[i]
					end
				end
				local ts = solvePartition(model, trial)
				if not ts.ok and (curSolve.bestDepth - ts.bestDepth) <= rem then
					current, curSolve, gran, shrunk = trial, ts, math.max(2, gran - 1), true
					break
				end
			end
			off = stopIdx + 1
		end
		if not shrunk then
			if gran >= len then break end
			gran = math.min(len, gran * 2)
		end
	end
	table.sort(current, opOrder)
	return current, curSolve
end

local function fmtNum(n: number): string
	return if n == math.floor(n) and math.abs(n) < 1e12 then string.format("%d", n) else string.format("%.6g", n)
end
local function fmtSig(op: Operation<any, any>): string
	return `{op.op}({if op.arg ~= nil then format.repr(op.arg, 2) else ""}) -> {format.repr(op.res, 2)}`
end

local function formatTimeline(
	ops: { Operation<any, any> },
	solve: SolveResult,
	label: string?,
	totalOps: number
): string
	local W, sorted = 40, table.clone(ops)
	table.sort(sorted, opOrder)
	local minT, maxT, procW, sigW = math.huge, -math.huge, 4, 9
	local rows: { { proc: string, sig: string, op: Operation<any, any> } } = table.create(#sorted) :: any
	for i, op in sorted do
		if op.callAt < minT then minT = op.callAt end
		if op.retAt > maxT then maxT = op.retAt end
		local ps, ss = tostring(op.proc), fmtSig(op)
		if #ps > procW then procW = #ps end
		if #ss > sigW then sigW = #ss end
		rows[i] = { proc = ps, sig = ss, op = op }
	end
	local span, minL, maxL = maxT - minT, fmtNum(minT), fmtNum(maxT)
	local axis = `[{minL}{string.rep(" ", math.max(1, W - #minL - #maxL - 2))}{maxL}]`
	local lines: { string } = {
		`{if label ~= nil then `Partition {label}: ` else ""}not linearizable ({#sorted} minimal conflict(s) of {totalOps} op(s); max valid sequential prefix: {solve.bestDepth}/{#sorted}{if solve.blockedOp
				~= nil
			then `; blocked around {tostring(solve.blockedOp.proc)}: {fmtSig(solve.blockedOp)}`
			else ""})`,
		string.format(`%-{procW}s | %-{sigW}s | %s`, "proc", "operation", axis),
		`{string.rep("-", procW)}-+-{string.rep("-", sigW)}-+-{string.rep("-", math.max(W, #axis))}`,
	}
	for _, r in rows do
		local bar = "[==]"
		if span > 0 then
			local slots = W - 2
			local sCol = math.clamp(math.floor(((r.op.callAt - minT) / span) * slots) + 1, 1, slots)
			local pad = string.rep(" ", sCol - 1)
			if r.op.callAt == r.op.retAt then
				bar = `{pad}[]`
			else
				local len = math.clamp(
					math.max(sCol + 1, math.floor(((r.op.retAt - minT) / span) * slots) + 1),
					sCol + 1,
					W
				) - sCol + 1
				bar = if len <= 2 then `{pad}[]` else `{pad}[{string.rep("=", len - 2)}]`
			end
		end
		table.insert(
			lines,
			string.format(
				`%-{procW}s | %-{sigW}s | %-{W}s (%s..%s)`,
				r.proc,
				r.sig,
				bar,
				fmtNum(r.op.callAt),
				fmtNum(r.op.retAt)
			)
		)
	end
	return table.concat(lines, "\n")
end

function Linearize.check<State, Arg, Res>(model: SequentialModel<State, Arg, Res>, history: { Operation<Arg, Res> }): LinearizeResult
	req(type(model) == "table", "Linearize: expected model table")
	req(type(model.init) == "function", "Linearize: model.init must be a function")
	req(type(model.step) == "function", "Linearize: model.step must be a function")
	req(model.hash == nil or type(model.hash) == "function", "Linearize: model.hash must be a function when provided")
	req(
		model.partition == nil or type(model.partition) == "function",
		"Linearize: model.partition must be a function when provided"
	)
	req(type(history) == "table", "Linearize: expected history array")
	for i, e in history :: { Operation<any, any> } do
		req(type(e) == "table", `Linearize: history[{i}] must be an Operation table`)
		req(
			type(e.proc) == "number" or type(e.proc) == "string",
			`Linearize: history[{i}].proc must be a number or string`
		)
		req(type(e.op) == "string" and e.op ~= "", `Linearize: history[{i}].op must be a non-empty string`)
		req(isFinite(e.callAt) and isFinite(e.retAt), `Linearize: history[{i}] callAt/retAt must be finite numbers`)
		req(e.callAt <= e.retAt, `Linearize: history[{i}] has callAt ({e.callAt}) > retAt ({e.retAt})`)
	end
	if #history == 0 then return { ok = true } end

	local groups: { { label: string, ops: { Operation<any, any> } } } = {}
	if model.partition ~= nil then
		local byKey: { [string]: { label: string, ops: { Operation<any, any> } } } = {}
		for _, op in history :: { Operation<any, any> } do
			local rk = model.partition(op :: Operation<Arg, Res>)
			local key = if type(rk) == "number"
				then (if rk ~= rk then "n:nan" elseif rk == 0 then "n:0" else string.format("n:%.17g", rk))
				else `s:{tostring(rk)}`
			local g = byKey[key]
			if g == nil then
				g = { label = format.repr(rk, 2), ops = {} }
				byKey[key] = g
				table.insert(groups, g)
			end
			table.insert(g.ops, op)
		end
	else
		groups[1] = { label = "", ops = table.clone(history :: { Operation<any, any> }) }
	end

	local allConflicts: { Operation<any, any> }, timelines: { string }, failLabels: { string } = {}, {}, {}
	for _, grp in groups do
		local res = solvePartition(model, grp.ops)
		if not res.ok then
			local conflicts, minSolve = minimizeConflicts(model, grp.ops, res)
			for _, c in conflicts do
				table.insert(allConflicts, c)
			end
			local lbl: string? = if model.partition ~= nil then grp.label else nil
			table.insert(timelines, formatTimeline(conflicts, minSolve, lbl, #grp.ops))
			if lbl ~= nil then table.insert(failLabels, lbl) end
		end
	end
	if #timelines == 0 then return { ok = true } end
	local combined = table.concat(timelines, "\n\n")
	local header = if #failLabels > 0
		then `History is not linearizable in partition(s) {table.concat(failLabels, ", ")}`
		else "History is not linearizable under the sequential model"
	return { ok = false, message = `{header}\n{combined}`, timeline = combined, conflicts = allConflicts }
end

function Linearize.linearizable<State, Arg, Res>(
	model: SequentialModel<State, Arg, Res>,
	history: { Operation<Arg, Res> },
	msg: string?
): LinearizeResult
	registry.recordAssertion("linearizable")
	local res = Linearize.check(model, history)
	if not res.ok then
		error(
			`{if msg ~= nil and msg ~= "" then `{msg}: ` else ""}{res.message or "History is not linearizable"}`,
			util.outside()
		)
	end
	return res
end

function Linearize.recorder(clockFn: (() -> number)?): Recorder
	req(clockFn == nil or type(clockFn) == "function", "Linearize.recorder: clockFn must be a function when provided")
	local recorded: { Operation<any, any> }, completedOrder: { [Operation<any, any>]: number }, finished: { [OperationHandle]: boolean } =
		{}, {}, {}
	local seq, lastBase: number?, lastTs: number? = 0, nil, nil
	local function nextTs(): number
		local env = if clockFn == nil then registry.activeEnv() else nil
		local raw = if clockFn ~= nil
			then clockFn()
			elseif env ~= nil and type((env :: any).now) == "number" then (env :: any).now
			else os.clock()
		req(isFinite(raw), "Linearize.recorder: clock returned non-finite timestamp")
		seq += 1
		if lastBase == nil or raw > lastBase then lastBase = raw end
		local base = lastBase :: number
		local cand = base + seq * math.max(1e-9, math.abs(base) * 1e-12)
		if lastTs ~= nil and cand <= lastTs then cand = lastTs + math.max(1e-9, math.abs(lastTs) * 1e-12) end
		lastTs = cand
		return cand
	end
	local rec = {} :: Recorder
	function rec:call(proc: number | string, op: string, arg: any): OperationHandle
		req(
			type(proc) == "number" or type(proc) == "string",
			"Linearize.recorder:call: proc must be a number or string"
		)
		req(type(op) == "string" and op ~= "", "Linearize.recorder:call: op must be a non-empty string")
		return { proc = proc, op = op, arg = arg, callAt = nextTs(), seq = seq }
	end
	function rec:finish(handle: OperationHandle, res: any): Operation<any, any>
		req(
			type(handle) == "table" and type(handle.op) == "string" and isFinite(handle.callAt),
			"Linearize.recorder:finish: invalid OperationHandle"
		)
		req(not finished[handle], "Linearize.recorder:finish: handle was already finished")
		finished[handle] = true
		local entry: Operation<any, any> = {
			proc = handle.proc,
			op = handle.op,
			arg = handle.arg,
			res = res,
			callAt = handle.callAt,
			retAt = nextTs(),
		}
		completedOrder[entry] = handle.seq
		table.insert(recorded, entry)
		return entry
	end
	function rec:wrap<R...>(proc: number | string, op: string, arg: any, fn: () -> R...): R...
		req(type(fn) == "function", "Linearize.recorder:wrap: expected function callback")
		local handle = rec:call(proc, op, arg)
		local packed = table.pack(pcall(fn :: () -> ...any))
		if not packed[1] then
			rec:finish(handle, nil).err = format.errorText(packed[2])
			error(packed[2], 0)
		end
		local entry = rec:finish(handle, if packed.n >= 2 then packed[2] else nil)
		if packed.n > 2 then entry.extraRes = { (table.unpack :: any)(packed, 3, packed.n) } end
		return (table.unpack :: any)(packed, 2, packed.n)
	end
	function rec:operations(): { Operation<any, any> }
		local copy = table.clone(recorded)
		table.sort(
			copy,
			function(a: Operation<any, any>, b: Operation<any, any>): boolean
				return if a.callAt ~= b.callAt
					then a.callAt < b.callAt
					else (completedOrder[a] or 0) < (completedOrder[b] or 0)
			end
		)
		return copy
	end
	return rec
end

return Linearize

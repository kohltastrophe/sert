--!strict
-- Deterministic virtual-time and coroutine scheduler (`Scheduler`) with Roblox deferred-signal cycle semantics.

local format = require("../core/format")
local Rng = require("../core/rng")
local util = require("../core/util")

local MAX_DEFER_DEPTH, TRACE_LIMIT, DEFAULT_LIMIT = 80, 1000, 3600
local MANUAL_FRAME, MIN_FRAME, MAX_FRAME, HITCH, HITCH_CHANCE = 0.1, 1 / 60, 0.25, 1, 0.02
local ON_TEST_THREAD =
	"a yielding call (GetAsync, a signal's Wait, a remote) on the test's own thread: run it inside server:spawn(fn) and advance time with world:run, world:runUntil or world:converge"
local MAIN = table.freeze({})
local BREATHE_FN: (() -> ())? = if (game :: any) ~= nil then (task :: any).wait else nil
local FRAME_LEVELS: { number } = table.create(6, 0)
for i = 1, 6 do
	FRAME_LEVELS[i] = MIN_FRAME + (i - 1) * (MAX_FRAME - MIN_FRAME) / 5
end

export type Chooser = { choose: (self: any, n: number, label: string, weights: { number }?) -> number }
export type Choice = { n: number, label: string, value: number }
export type Failure = { owner: any, message: string, traceback: string, error: any }
export type Options =
	{ seed: number?, random: boolean?, frame: number?, chooser: Chooser?, onError: ((Failure) -> ())? }
export type HostHooks = {
	clock: () -> number,
	wait: (number?) -> number,
	spawn: (any, ...any) -> thread,
	defer: (any, ...any) -> thread,
	deferSignal: ((...any) -> (), ...any) -> (),
	resume: (thread, ...any) -> (),
}
export type ExploreLimits = {
	maxChoices: number?,
	maxRuns: number?,
	maxBranch: number?,
	stateHash: (() -> (string | number)?)?,
}
export type ExploreFailure = { choices: { number }, error: any }
export type ExploreOutcome = {
	runs: number,
	pruned: number,
	truncated: boolean,
	limit: ("maxRuns" | "maxChoices")?,
	failure: ExploreFailure?,
}
export type Scheduler = {
	now: number,
	current: any,
	errors: { Failure },
	frames: number,
	random: boolean,
	seed: number,
	traced: { string },
	testThread: thread?,
	stream: (self: Scheduler, name: string) -> Rng.Rng,
	choose: (self: Scheduler, n: number, label: string?, weights: { number }?) -> number,
	chance: (self: Scheduler, probability: number, label: string?) -> boolean,
	pick: <T>(self: Scheduler, list: { T }, label: string?, weights: { number }?) -> T,
	spawn: (self: Scheduler, owner: any, fn: any, ...any) -> thread,
	defer: (self: Scheduler, owner: any, fn: any, ...any) -> thread,
	deferSignal: (self: Scheduler, ownerOrFn: any, ...any) -> (),
	wait: (self: Scheduler, seconds: number?) -> number,
	after: (self: Scheduler, seconds: number, owner: any, fn: any, ...any) -> thread,
	park: (self: Scheduler) -> ...any,
	resume: (self: Scheduler, thread: thread, ...any) -> (),
	cancel: (self: Scheduler, thread: thread) -> (),
	crash: (self: Scheduler, owner: any) -> (),
	crashed: (self: Scheduler, owner: any) -> boolean,
	onFrame: (self: Scheduler, fn: (dt: number) -> (), owner: any, fast: boolean?) -> () -> (),
	drain: (self: Scheduler) -> (),
	frame: (self: Scheduler, dt: number?) -> number,
	runFor: (self: Scheduler, seconds: number) -> (),
	fastForward: (self: Scheduler, seconds: number) -> number,
	runUntil: (self: Scheduler, target: number | () -> boolean, limit: number?) -> boolean,
	idle: (self: Scheduler) -> boolean,
	running: (self: Scheduler) -> boolean,
	owns: (self: Scheduler, thread: thread) -> boolean,
	wakeDue: (self: Scheduler) -> (),
	host: (self: Scheduler, owner: any) -> HostHooks,
	trace: (self: Scheduler, text: string) -> (),
	digest: (self: Scheduler) -> number,
	stateDigest: (self: Scheduler) -> string,
}

type Packed = { n: number, [number]: any }
type Timer =
	{ wake: number, seq: number, thread: thread, owner: any, args: Packed?, isWait: boolean, cancelled: boolean }
type Deferred = { seq: number, thread: thread, owner: any, args: Packed?, depth: number, cancelled: boolean }
type Hook = { fn: (dt: number) -> (), owner: any, active: boolean, fast: boolean? }
type State = {
	now: number,
	current: any,
	errors: { Failure },
	frames: number,
	random: boolean,
	seed: number,
	traced: { string },
	frameLength: number,
	fixedFrame: boolean,
	chooser: Chooser,
	onError: ((Failure) -> ())?,
	seq: number,
	timers: { Timer },
	dueBatches: { { Timer } },
	queue: { [number]: Deferred },
	head: number,
	tail: number,
	owners: { [thread]: any },
	waits: { [thread]: Timer },
	dead: { [any]: boolean },
	hooks: { Hook },
	depth: number,
	deferDepth: number,
	draining: boolean,
	hash: number,
	testThread: thread?,
	freeThreads: { thread },
}

local Scheduler = {}
Scheduler.__index = Scheduler

local function runPooled(s: State, fn: (...any) -> (), ...: any)
	local co = coroutine.running()
	fn(...)
	local owner = s.owners[co]
	s.owners[co] = nil
	if (owner == nil or not s.dead[owner]) and #s.freeThreads < 64 then table.insert(s.freeThreads, co) end
end
local function poolLoop(s: State)
	while true do
		runPooled(s, coroutine.yield())
	end
end
local function acquirePooled(s: State): thread
	local pool = s.freeThreads
	while #pool > 0 do
		local co = table.remove(pool) :: thread
		if coroutine.status(co) == "suspended" then return co end
	end
	local co = coroutine.create(poolLoop)
	coroutine.resume(co, s)
	return co
end

local function keyOf(o: any): any return if o == nil then MAIN else o end
local function ownerOf(k: any): any return if k == MAIN then nil else k end
local function fold(s: State, text: string) s.hash = Rng.foldFnv1a32(s.hash, text) end
local function foldInt(s: State, prefix: number, value: number)
	local h = bit32.bxor(s.hash, prefix)
	for shift = 0, 24, 8 do
		h = bit32.bxor((bit32.lshift(h, 24) + h * 403) % 4294967296, bit32.band(bit32.rshift(value, shift), 0xff))
	end
	s.hash = (bit32.lshift(h, 24) + h * 403) % 4294967296
end
local function nextSeq(s: State): number
	s.seq += 1
	return s.seq
end
local function packOpt(...: any): Packed? return if select("#", ...) == 0 then nil else table.pack(...) end
local function before(a: Timer, b: Timer): boolean return a.wake < b.wake or (a.wake == b.wake and a.seq < b.seq) end
local function threadOf(fn: any): thread return if type(fn) == "thread" then fn else coroutine.create(fn) end

local function push(heap: { Timer }, timer: Timer)
	table.insert(heap, timer)
	local i = #heap
	while i > 1 do
		local p = i // 2
		if not before(heap[i], heap[p]) then break end
		heap[i], heap[p], i = heap[p], heap[i], p
	end
end
local function pop(heap: { Timer }): Timer
	local top, last = heap[1], table.remove(heap) :: Timer
	local n = #heap
	if n > 0 then
		heap[1] = last
		local i = 1
		while true do
			local l, r, sm = i * 2, i * 2 + 1, i
			if l <= n and before(heap[l], heap[sm]) then sm = l end
			if r <= n and before(heap[r], heap[sm]) then sm = r end
			if sm == i then break end
			heap[i], heap[sm], i = heap[sm], heap[i], sm
		end
	end
	return top
end

local function record(s: State, owner: any, err: any, thread: thread?, trace: string?)
	local f: Failure = {
		owner = ownerOf(owner),
		message = format.errorText(err),
		traceback = trace or (if thread ~= nil then debug.traceback(thread) else ""),
		error = err,
	}
	table.insert(s.errors, f)
	fold(s, "e")
	if s.onError ~= nil then s.onError(f) end
end

local drain: (s: State) -> ()
local function resume(s: State, thread: thread, owner: any, tag: number, ...: any)
	if s.dead[owner] then return end
	local status = coroutine.status(thread)
	if status ~= "suspended" then
		record(s, owner, `cannot resume a {status} thread`, nil)
		return
	end
	s.owners[thread] = owner
	local w = s.waits[thread]
	if w ~= nil then
		w.cancelled, s.waits[thread] = true, nil
	end
	foldInt(s, 114, tag)
	local prev = s.current
	s.current, s.depth = ownerOf(owner), s.depth + 1
	local ok, err = coroutine.resume(thread, ...)
	s.depth, s.current = s.depth - 1, prev
	if not ok then record(s, owner, err, thread) end
	if s.depth == 0 then drain(s) end
end

local function drainStep(s: State)
	while s.head <= s.tail do
		local e = s.queue[s.head]
		s.queue[s.head], s.head = nil, s.head + 1
		if not e.cancelled then
			s.deferDepth = e.depth
			if e.args ~= nil then
				resume(s, e.thread, e.owner, e.seq, table.unpack(e.args, 1, e.args.n))
			else
				resume(s, e.thread, e.owner, e.seq)
			end
			s.deferDepth = 0
		end
	end
	s.head, s.tail = 1, 0
end
function drain(s: State)
	if s.draining then return end
	s.draining = true
	local ok, err = (pcall :: any)(drainStep, s)
	s.deferDepth, s.draining = 0, false
	if not ok then error(err, 0) end
end

local function enqueue(s: State, thread: thread, owner: any, label: string, ...: any)
	local depth = s.deferDepth + 1
	if depth > MAX_DEFER_DEPTH then
		record(s, owner, `Maximum re-entrancy depth ({MAX_DEFER_DEPTH}) exceeded calling {label}`, nil)
		return
	end
	s.owners[thread] = owner
	s.tail += 1
	s.queue[s.tail] =
		{ seq = nextSeq(s), thread = thread, owner = owner, args = packOpt(...), depth = depth, cancelled = false }
end

function Scheduler.new(options: Options?): Scheduler
	local g: Options = options or {}
	local seed, weakK = g.seed or 1, { __mode = "k" }
	local s: State = {
		now = 0,
		current = nil,
		errors = {},
		frames = 0,
		random = g.random == true,
		seed = seed,
		traced = {},
		frameLength = g.frame or MANUAL_FRAME,
		fixedFrame = g.random ~= true or g.frame ~= nil,
		chooser = g.chooser or Scheduler.seeded(seed),
		onError = g.onError,
		seq = 0,
		timers = {},
		dueBatches = {},
		queue = {},
		head = 1,
		tail = 0,
		owners = setmetatable({}, weakK) :: any,
		waits = setmetatable({}, weakK) :: any,
		dead = {},
		hooks = {},
		depth = 0,
		deferDepth = 0,
		draining = false,
		hash = 2166136261,
		freeThreads = {},
	}
	return setmetatable(s :: any, Scheduler) :: any
end

function Scheduler.seeded(seed: number): Chooser
	local streams: { [string]: Rng.Rng } = {}
	return {
		choose = function(_: any, n: number, label: string, weights: { number }?): number
			local rng = streams[label]
			if rng == nil then
				rng = Rng.new(Rng.fnv1a32(`{seed}:choose:{label}`))
				streams[label] = rng
			end
			if weights == nil then return rng:int(1, n) end
			local total = 0
			for i = 1, n do
				total += weights[i] or 0
			end
			local pt = rng:float() * total
			for i = 1, n do
				pt -= weights[i] or 0
				if pt < 0 then return i end
			end
			return n
		end,
	}
end
function Scheduler.replay(list: { any }): Chooser
	local i = 0
	return {
		choose = function(_: any, n: number): number
			i += 1
			local it = list[i]
			local v = if type(it) == "table" then it.value else it
			return if type(v) == "number" and v >= 1 and v <= n then v else 1
		end,
	}
end
function Scheduler.fromGen(g: any, options: { note: boolean? }?): Chooser
	local note = options ~= nil and options.note == true
	return {
		choose = function(_: any, n: number, label: string, weights: { number }?): number
			local v: number
			if weights ~= nil then
				local total, items = 0, table.create(n) :: { { number } }
				for i = 1, n do
					local w = math.max(weights[i] or 0, 0)
					total, items[i] = total + w, { w, i }
				end
				v = if total > 0 then g:weighted(items) else g:int(1, n)
			else
				v = g:int(1, n)
			end
			if note then g:note(`{label}={v}/{n}`) end
			return v
		end,
	}
end
function Scheduler.record(inner: Chooser): Chooser & { choices: { Choice } }
	local rec = { choices = {} :: { Choice } }
	function rec.choose(_: any, n: number, label: string, weights: { number }?): number
		local v = inner:choose(n, label, weights)
		table.insert(rec.choices, { n = n, label = label, value = v })
		return v
	end
	return rec :: any
end

function Scheduler.stream(s: State, name: string): Rng.Rng return Rng.new(Rng.fnv1a32(`{s.seed}:{name}`)) end
function Scheduler.choose(s: State, n: number, label: string?, weights: { number }?): number
	if n <= 1 then return 1 end
	local name = label or "choice"
	local v = s.chooser:choose(n, name, weights)
	if type(v) ~= "number" or v ~= math.floor(v) or v < 1 or v > n then
		error(`chooser answered {tostring(v)} for {name}; expected 1..{n}`, 2)
	end
	foldInt(s, 99, v)
	return v
end
function Scheduler.chance(s: State, p: number, label: string?): boolean
	return if p <= 0 then false elseif p >= 1 then true else Scheduler.choose(s, 2, label or "chance", { 1 - p, p }) == 2
end
function Scheduler.pick<T>(s: State, list: { T }, label: string?, weights: { number }?): T
	return list[Scheduler.choose(s, #list, label or "pick", weights)]
end

function Scheduler.spawn(s: State, owner: any, fn: any, ...: any): thread
	local t = threadOf(fn)
	resume(s, t, keyOf(owner), nextSeq(s), ...)
	return t
end
function Scheduler.defer(s: State, owner: any, fn: any, ...: any): thread
	local t = threadOf(fn)
	enqueue(s, t, keyOf(owner), "task.defer", ...)
	return t
end
function Scheduler.deferSignal(s: State, ownerOrFn: any, ...: any)
	local k = type(ownerOrFn)
	if k == "function" then
		enqueue(s, acquirePooled(s), keyOf(s.current), "Deferred signal", ownerOrFn, ...)
	elseif k == "thread" then
		enqueue(s, ownerOrFn, keyOf(s.current), "Deferred signal", ...)
	else
		local fn = select(1, ...)
		if type(fn) == "function" then
			enqueue(s, acquirePooled(s), keyOf(ownerOrFn), "Deferred signal", fn, select(2, ...))
		else
			enqueue(s, threadOf(fn), keyOf(ownerOrFn), "Deferred signal", select(2, ...))
		end
	end
end

local function yielder(s: State, thread: thread): any
	local owner = if s.depth > 0 then keyOf(s.current) else (s.owners[thread] or keyOf(s.current))
	s.owners[thread] = owner
	return owner
end
local function pushTimer(s: State, seconds: number?, thread: thread, owner: any, args: Packed?, isWait: boolean): Timer
	local delay = if type(seconds) == "number" and seconds > 0 then seconds else 0
	local timer: Timer = {
		wake = s.now + delay,
		seq = nextSeq(s),
		thread = thread,
		owner = owner,
		args = args,
		isWait = isWait,
		cancelled = false,
	}
	push(s.timers, timer)
	return timer
end

function Scheduler.wait(s: State, seconds: number?): number
	if not coroutine.isyieldable() then error("Scheduler.wait must be called from a thread that can yield", 2) end
	local thread = coroutine.running()
	if thread == s.testThread then error(ON_TEST_THREAD, util.outside()) end
	local start = s.now
	local timer = pushTimer(s, seconds, thread, yielder(s, thread), nil, true)
	s.waits[thread] = timer
	coroutine.yield()
	if s.waits[thread] == timer then
		timer.cancelled, s.waits[thread] = true, nil
	end
	return s.now - start
end
function Scheduler.after(s: State, seconds: number, owner: any, fn: any, ...: any): thread
	local thread, key = threadOf(fn), keyOf(owner)
	s.owners[thread] = key
	pushTimer(s, seconds, thread, key, packOpt(...), false)
	return thread
end
function Scheduler.park(s: State): ...any
	local thread = coroutine.running()
	if thread == s.testThread then error(ON_TEST_THREAD, util.outside()) end
	yielder(s, thread)
	return coroutine.yield()
end
function Scheduler.resume(s: State, thread: thread, ...: any)
	enqueue(s, thread, s.owners[thread] or keyOf(s.current), "task.resume", ...)
end

local function cancelMatching(s: State, matchT: (Timer) -> boolean, matchD: (Deferred) -> boolean)
	local cancelled = 0
	for _, t in s.timers do
		if matchT(t) then t.cancelled = true end
		if t.cancelled then
			cancelled += 1
		end
	end
	for _, b in s.dueBatches do
		for _, t in b do
			if matchT(t) then t.cancelled = true end
		end
	end
	if cancelled > 32 and cancelled > #s.timers // 2 then
		local kept = {}
		for _, t in s.timers do
			if not t.cancelled then table.insert(kept, t) end
		end
		table.clear(s.timers)
		for _, t in kept do
			push(s.timers, t)
		end
	end
	for i = s.head, s.tail do
		if matchD(s.queue[i]) then s.queue[i].cancelled = true end
	end
end

function Scheduler.cancel(s: State, thread: thread)
	if type(thread) ~= "thread" then error("task.cancel expects a thread", 2) end
	if thread == s.testThread or thread == coroutine.running() then
		error("task.cancel: cannot cancel running or root thread", 2)
	end
	local st = coroutine.status(thread)
	if st == "running" or st == "normal" then error("task.cancel: cannot cancel active thread", 2) end
	cancelMatching(s, function(t) return t.thread == thread end, function(d) return d.thread == thread end)
	s.waits[thread] = nil
	if st == "suspended" then coroutine.close(thread) end
end
function Scheduler.crash(s: State, owner: any)
	assert(owner ~= nil, "the test's own owner cannot crash")
	s.dead[owner] = true
	cancelMatching(s, function(t) return t.owner == owner end, function(d) return d.owner == owner end)
	for i = #s.hooks, 1, -1 do
		if s.hooks[i].owner == owner then
			s.hooks[i].active = false
			table.remove(s.hooks, i)
		end
	end
	for thread, tOwner in s.owners do
		if tOwner == owner then
			s.waits[thread] = nil
			if thread ~= s.testThread and coroutine.status(thread) == "suspended" then coroutine.close(thread) end
		end
	end
	fold(s, "c")
end
function Scheduler.onFrame(s: State, fn: (dt: number) -> (), owner: any, fast: boolean?): () -> ()
	local hook: Hook = { fn = fn, owner = keyOf(owner), active = true, fast = fast }
	table.insert(s.hooks, hook)
	return function()
		hook.active = false
		local idx = table.find(s.hooks, hook)
		if idx ~= nil then table.remove(s.hooks, idx) end
	end
end
function Scheduler.drain(s: State) drain(s) end

local function permute(s: State, list: { any }, first: number, last: number, label: string)
	for k = first, last - 1 do
		local c = Scheduler.choose(s, last - k + 1, label)
		if c > 1 then table.insert(list, k, table.remove(list, k + c - 1)) end
	end
end
local breathed = os.clock()
local function breathe(s: State)
	if BREATHE_FN ~= nil and s.depth == 0 and coroutine.isyieldable() and os.clock() - breathed >= 1 then
		BREATHE_FN()
		breathed = os.clock()
	end
end

local function wakeTimers(s: State)
	if #s.timers == 0 or s.timers[1].wake > s.now + util.EPSILON then return end
	local due: { Timer } = {}
	while #s.timers > 0 and s.timers[1].wake <= s.now + util.EPSILON do
		local t = pop(s.timers)
		if not t.cancelled then table.insert(due, t) end
	end
	if s.random then
		local first = 1
		for i = 2, #due + 1 do
			if i > #due or math.abs(due[i].wake - due[first].wake) > util.EPSILON then
				permute(s, due, first, i - 1, "tie")
				first = i
			end
		end
	end
	table.insert(s.dueBatches, due)
	for _, t in due do
		if t.cancelled then continue end
		if t.isWait then
			if s.waits[t.thread] == t then resume(s, t.thread, t.owner, t.seq) end
		elseif t.args ~= nil then
			resume(s, t.thread, t.owner, t.seq, table.unpack(t.args, 1, t.args.n))
		else
			resume(s, t.thread, t.owner, t.seq)
		end
	end
	table.remove(s.dueBatches)
end

function Scheduler.frame(s: State, dt: number?): number
	breathe(s)
	drain(s)
	local step: number
	if dt ~= nil then
		if type(dt) ~= "number" or dt ~= dt or dt < 0 then
			error(`Scheduler.frame: dt must be a non-negative number, got {tostring(dt)}`, 2)
		end
		step = dt
	else
		step = if s.fixedFrame
			then s.frameLength
			elseif Scheduler.chance(s, HITCH_CHANCE, "hitch") then HITCH
			else Scheduler.pick(s, FRAME_LEVELS, "frame")
	end
	s.now, s.frames = s.now + step, s.frames + 1
	foldInt(s, 102, s.frames)
	wakeTimers(s)
	if #s.hooks > 0 then
		local hooks = table.clone(s.hooks)
		if s.random then permute(s, hooks, 1, #hooks, "hooks") end
		for _, hook in hooks do
			if not hook.active then continue end
			if hook.fast then
				local owner = hook.owner
				if not s.dead[owner] then
					foldInt(s, 114, nextSeq(s))
					local prev, hookTrace: string? = s.current, nil
					s.current, s.depth = ownerOf(owner), s.depth + 1
					local ok: boolean, err: any = (xpcall :: any)(hook.fn, function(e: any): any
						hookTrace = debug.traceback(nil, 2)
						return e
					end, step)
					s.depth, s.current = s.depth - 1, prev
					if not ok then record(s, owner, err, nil, hookTrace) end
					if s.depth == 0 then drain(s) end
				end
			else
				resume(s, acquirePooled(s), hook.owner, nextSeq(s), hook.fn, step)
			end
		end
	end
	drain(s)
	return step
end
function Scheduler.runFor(s: State, seconds: number)
	local stop = s.now + seconds
	while s.now + util.EPSILON < stop do
		Scheduler.frame(s)
	end
end
function Scheduler.fastForward(s: State, seconds: number): number
	local dur, start = if type(seconds) == "number" and seconds > 0 then seconds else 0, s.now
	breathe(s)
	drain(s)
	if dur <= 0 then return 0 end
	local stop, zeroWakes = start + dur, 0
	while s.now + util.EPSILON < stop do
		while #s.timers > 0 and s.timers[1].cancelled do
			pop(s.timers)
		end
		local nw = if #s.timers > 0 then s.timers[1].wake else nil
		if nw ~= nil and nw <= s.now + util.EPSILON and zeroWakes < 100 then
			zeroWakes += 1
			wakeTimers(s)
			drain(s)
			continue
		end
		zeroWakes = 0
		Scheduler.frame(
			s,
			if nw ~= nil and nw <= stop + util.EPSILON
				then math.min(math.max(nw - s.now, 1 / 60), stop - s.now)
				else stop - s.now
		)
	end
	return s.now - start
end
function Scheduler.runUntil(s: State, target: number | () -> boolean, limit: number?): boolean
	drain(s)
	local stop = s.now + (limit or DEFAULT_LIMIT)
	while not (if type(target) == "number" then s.now + util.EPSILON >= target else (target :: () -> boolean)()) do
		if s.now + util.EPSILON >= stop then return false end
		Scheduler.frame(s)
	end
	return true
end
function Scheduler.idle(s: State): boolean
	for i = s.head, s.tail do
		if not s.queue[i].cancelled then return false end
	end
	for _, t in s.timers do
		if not t.cancelled then return false end
	end
	return true
end
function Scheduler.running(s: State): boolean return s.depth > 0 end
function Scheduler.owns(s: State, thread: thread): boolean return s.owners[thread] ~= nil end
function Scheduler.crashed(s: State, owner: any): boolean return s.dead[owner] == true end
function Scheduler.digest(s: State): number return s.hash end
function Scheduler.wakeDue(s: State)
	drain(s)
	wakeTimers(s)
	drain(s)
end
function Scheduler.host(s: State, owner: any): HostHooks
	return {
		clock = function(): number return s.now end,
		wait = function(sec: number?): number return Scheduler.wait(s, sec) end,
		spawn = function(fn: any, ...: any): thread return Scheduler.spawn(s, owner, fn, ...) end,
		defer = function(fn: any, ...: any): thread return Scheduler.defer(s, owner, fn, ...) end,
		deferSignal = function(fn: (...any) -> (), ...: any) Scheduler.deferSignal(s, owner, fn, ...) end,
		resume = function(t: thread, ...: any) Scheduler.resume(s, t, ...) end,
	}
end
function Scheduler.trace(s: State, text: string)
	local tr = s.traced
	table.insert(tr, text)
	if #tr > 2 * TRACE_LIMIT then
		table.move(tr, TRACE_LIMIT + 1, #tr, 1)
		for i = #tr, #tr - TRACE_LIMIT + 1, -1 do
			tr[i] = nil
		end
	end
	fold(s, "t")
	fold(s, text)
end

local function ownerLabel(ownerKey: any): string
	local o = ownerOf(ownerKey)
	if o == nil then return "main" end
	local ot = type(o)
	if ot == "string" or ot == "number" or ot == "boolean" then return `{ot}:{tostring(o)}` end
	if ot == "table" then
		local rn, inn = rawget(o, "name"), rawget(o, "Name")
		if type(rn) == "string" or type(rn) == "number" then return `peer:{tostring(rn)}` end
		if type(inn) == "string" or type(inn) == "number" then return `name:{tostring(inn)}` end
	end
	return ot
end
function Scheduler.stateDigest(s: State): string
	local nowU, seqs: { number } = math.round(s.now * 1e9), {}
	for i = s.head, s.tail do
		if s.queue[i] ~= nil and not s.queue[i].cancelled then table.insert(seqs, s.queue[i].seq) end
	end
	for _, t in s.timers do
		if not t.cancelled then table.insert(seqs, t.seq) end
	end
	table.sort(seqs)
	local seqOrd: { [number]: number }, ord = {}, 0
	for _, sv in seqs do
		if seqOrd[sv] == nil then
			ord += 1
			seqOrd[sv] = ord
		end
	end
	local qParts: { string }, tList: { { delta: number, ord: number, owner: string } }, dead: { string } = {}, {}, {}
	for i = s.head, s.tail do
		local e = s.queue[i]
		if e ~= nil and not e.cancelled then table.insert(qParts, `{ownerLabel(e.owner)}@{e.depth}#{seqOrd[e.seq]}`) end
	end
	for _, t in s.timers do
		if not t.cancelled then
			local d = math.round(math.max(0, t.wake - s.now) * 1e9)
			table.insert(
				tList,
				{ delta = if d == 0 then 0 else d, ord = seqOrd[t.seq] or 0, owner = ownerLabel(t.owner) }
			)
		end
	end
	table.sort(
		tList,
		function(a: any, b: any)
			return if a.delta ~= b.delta
				then a.delta < b.delta
				elseif a.ord ~= b.ord then a.ord < b.ord
				else a.owner < b.owner
		end
	)
	local tParts = table.create(#tList, "")
	for i, it in tList do
		tParts[i] = `{it.owner}+{it.delta}#{it.ord}`
	end
	for k, v in s.dead do
		if v then table.insert(dead, ownerLabel(k)) end
	end
	table.sort(dead)
	return `t:{if nowU == 0 then 0 else nowU};e:{#s.errors};q:[{table.concat(qParts, ",")}];tm:[{table.concat(
		tParts,
		","
	)}];d:[{table.concat(dead, ",")}]`
end

function Scheduler.explore(body: (chooser: Chooser) -> (), limits: ExploreLimits?): ExploreOutcome
	local g: ExploreLimits = limits or {}
	local maxChoices, maxRuns, maxBranch, stateHash =
		g.maxChoices or 64, g.maxRuns or 10000, g.maxBranch or math.huge, g.stateHash
	local prefix: { number }, clean: { [string]: boolean }, tainted: { [number]: boolean } = {}, {}, {}
	local runs, pruned, branched, limit: ("maxRuns" | "maxChoices")? = 0, 0, false, nil
	while true do
		if runs >= maxRuns then
			return { runs = runs, pruned = pruned, truncated = true, limit = "maxRuns", failure = nil }
		end
		runs += 1
		local vals: { number }, sizes: { number }, keys: { string? }, prunedRun = {}, {}, {}, false
		local chooser: Chooser = {
			choose = function(_: any, n: number): number
				if prunedRun then return 1 end
				local idx = #vals + 1
				if idx > maxChoices then
					limit = "maxChoices"
					for d = 1, #vals do
						tainted[d] = true
					end
					return 1
				end
				if stateHash ~= nil then
					local raw = stateHash()
					if raw ~= nil then
						local key = `{idx}:{if type(raw) == "number"
							then `n:{string.format("%.17g", raw :: number)}`
							else `s:{tostring(raw)}`}`
						if clean[key] then
							pruned, prunedRun = pruned + 1, true
							return 1
						end
						keys[idx] = key
					end
				end
				local v = math.min(prefix[idx] or 1, n)
				vals[idx], sizes[idx] = v, n
				if n > maxBranch then
					branched = true
					for d = 1, idx do
						tainted[d] = true
					end
				end
				return v
			end,
		}
		local ok, err = (pcall :: any)(body, chooser)
		if not ok then
			return {
				runs = runs,
				pruned = pruned,
				truncated = branched or limit ~= nil,
				limit = limit,
				failure = { choices = vals, error = err },
			}
		end
		local depth = #vals
		while depth > 0 and vals[depth] >= math.min(sizes[depth], maxBranch) do
			if keys[depth] ~= nil and not tainted[depth] then clean[keys[depth] :: string] = true end
			tainted[depth], depth = nil, depth - 1
		end
		if depth == 0 then
			return { runs = runs, pruned = pruned, truncated = branched or limit ~= nil, limit = limit, failure = nil }
		end
		for j in tainted do
			if j > depth then tainted[j] = nil end
		end
		prefix = table.move(vals, 1, depth - 1, 1, {})
		prefix[depth] = vals[depth] + 1
	end
end

return Scheduler

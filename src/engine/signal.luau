--!strict
-- `RBXScriptSignal` and `RBXScriptConnection` doubles (`Deferred` default and `Immediate` modes).

export type SignalBehavior = "Deferred" | "Immediate"
export type DispatchFn = (fn: (...any) -> (), ...any) -> ()
export type DeferSignalFn = (fn: (...any) -> (), ...any) -> ()
export type ResumeFn = (co: thread, ...any) -> ()
export type ErrorFn = (err: any) -> ()

export type SignalHost = {
	signalBehavior: SignalBehavior?,
	deferSignal: DeferSignalFn?,
	dispatch: DispatchFn?,
	resume: ResumeFn?,
	wait: ((sig: Signal) -> ...any)?,
	canStep: (() -> boolean)?,
	isMainThread: (() -> boolean)?,
	shouldPark: (() -> boolean)?,
	park: ((onPark: (co: thread) -> ()) -> ...any)?,
	clock: (() -> number)?,
	onError: ErrorFn?,
}
export type Connection = {
	Connected: boolean,
	Disconnect: (self: Connection) -> (),
	disconnect: (self: Connection) -> (),
}
export type Signal = {
	Connect: (self: Signal, fn: (...any) -> ()) -> Connection,
	ConnectParallel: (self: Signal, fn: (...any) -> ()) -> Connection,
	Once: (self: Signal, fn: (...any) -> ()) -> Connection,
	Wait: (self: Signal, yieldFn: (() -> ...any)?) -> ...any,
	connect: (self: Signal, fn: (...any) -> ()) -> Connection,
	connectParallel: (self: Signal, fn: (...any) -> ()) -> Connection,
	wait: (self: Signal, yieldFn: (() -> ...any)?) -> ...any,
	Fire: (self: Signal, ...any) -> (),
	FireImmediate: (self: Signal, ...any) -> (),
	DisconnectAll: (self: Signal) -> (),
	connections: (self: Signal) -> number,
	connected: (self: Signal) -> boolean,
}

type Conn = Connection & {
	_signal: Sig?,
	_fn: ((...any) -> ())?,
	_once: boolean,
	_oncePending: boolean,
	_waitThread: thread?,
	_seq: number,
	_prev: Conn?,
	_next: Conn?,
}
type Sig = Signal & {
	_head: Conn?,
	_tail: Conn?,
	_count: number,
	_nextSeq: number,
	_host: SignalHost?,
	_onEmpty: (() -> ())?,
}

local WAIT_LIMIT = 300
local Connection: any, Signal: any = {}, {}
Connection.__index, Signal.__index = Connection, Signal

local function unlink(sig: Sig, c: Conn)
	local prev, nxt = c._prev, c._next
	if prev ~= nil then
		prev._next = nxt
	else
		sig._head = nxt
	end
	if nxt ~= nil then
		nxt._prev = prev
	else
		sig._tail = prev
	end
	c._prev, sig._count = nil, sig._count - 1
	if sig._count == 0 and sig._onEmpty ~= nil then sig._onEmpty() end
end
function Connection.Disconnect(self: Conn)
	if not self.Connected then return end
	local sig = self._signal
	self.Connected, self._signal = false, nil
	if sig ~= nil then unlink(sig, self) end
end
Connection.disconnect = Connection.Disconnect
local ConnectionMT = {
	__type = "RBXScriptConnection",
	__index = Connection,
	__tostring = function(): string return "RBXScriptConnection" end,
}

local function addConn(self: Sig, fn: ((...any) -> ())?, once: boolean, wt: thread?): Conn
	self._nextSeq += 1
	local tail = self._tail
	local c: Conn = setmetatable({
		Connected = true,
		_signal = self,
		_fn = fn,
		_once = once,
		_oncePending = false,
		_waitThread = wt,
		_seq = self._nextSeq,
		_prev = tail,
		_next = nil,
	}, ConnectionMT) :: any
	if tail ~= nil then
		tail._next = c
	else
		self._head = c
	end
	self._tail, self._count = c, self._count + 1
	return c
end

function Signal.Connect(self: Signal, fn: (...any) -> ()): Connection
	assert(type(fn) == "function", "Connect expects a function")
	return addConn(self :: Sig, fn, false, nil)
end
function Signal.Once(self: Signal, fn: (...any) -> ()): Connection
	assert(type(fn) == "function", "Once expects a function")
	return addConn(self :: Sig, fn, true, nil)
end

local function pollWait(self: Signal, stepFn: () -> (), checkFn: (() -> ())?): ...any
	local results: { any }? = nil
	local conn = self:Once(function(...) results = table.pack(...) end)
	while results == nil and conn.Connected do
		if checkFn ~= nil then
			local ok: boolean, err: any = pcall(checkFn :: any)
			if not ok then
				conn:Disconnect()
				error(err, 3)
			end
		end
		stepFn()
	end
	conn:Disconnect()
	if results == nil then error("Signal:Wait(): signal disconnected while waiting", 3) end
	return table.unpack(results :: any, 1, (results :: any).n)
end

function Signal.Wait(self: Signal, yieldFn: (() -> ...any)?): ...any
	local s = self :: Sig
	if yieldFn ~= nil then return pollWait(self, yieldFn :: any, nil) end
	local h = s._host
	if h ~= nil and h.park ~= nil and (h.shouldPark == nil or h.shouldPark()) then
		return h.park(function(co: thread) addConn(s, nil, true, co) end)
	end
	if
		h ~= nil
		and h.wait ~= nil
		and ((h.canStep == nil or h.canStep()) or (h.isMainThread == nil or h.isMainThread()))
	then
		local waitStep, clock = h.wait, h.clock
		local start, steps = if clock ~= nil then clock() else 0, 0
		return pollWait(self, function()
			steps += 1
			waitStep(self)
		end, function()
			if h.canStep ~= nil and not h.canStep() then
				error("Signal:Wait(): nothing scheduled can fire this signal", 0)
			end
			if (if clock ~= nil then clock() - start else steps / 60) >= WAIT_LIMIT then
				error(`Signal:Wait(): the signal did not fire within {WAIT_LIMIT} virtual seconds`, 0)
			end
		end)
	end
	if not coroutine.isyieldable() then error("Signal:Wait() called on a thread that cannot yield", 2) end
	addConn(s, nil, true, coroutine.running())
	return coroutine.yield()
end

local function callListener(
	c: Conn,
	dispatch: DispatchFn?,
	resume: ResumeFn?,
	onError: ErrorFn?,
	...: any
): (boolean, any)
	if not c.Connected then return true, nil end
	if c._once then c:Disconnect() end
	local wt, fn = c._waitThread, c._fn
	if wt ~= nil then
		if coroutine.status(wt) ~= "suspended" then return true, nil end
		if resume ~= nil then
			resume(wt, ...)
			return true, nil
		end
		local ok, err = coroutine.resume(wt, ...)
		if ok then return true, nil end
		if onError ~= nil then
			onError(err)
			return true, nil
		end
		return false, err
	end
	if fn == nil then return true, nil end
	if dispatch ~= nil then
		if onError ~= nil then
			dispatch(function(...: any)
				local ok: boolean, err: any = pcall(fn :: any, ...)
				if not ok then onError(err) end
			end, ...)
		else
			dispatch(fn, ...)
		end
		return true, nil
	end
	local ok: boolean, err: any = pcall(fn :: any, ...)
	if ok then return true, nil end
	if onError ~= nil then
		onError(err)
		return true, nil
	end
	return false, err
end

local function fireList(sig: Sig, dispatch: DispatchFn?, resume: ResumeFn?, onError: ErrorFn?, ...: any)
	local maxSeq, cur: Conn?, hasErr, firstErr: any = sig._nextSeq, sig._head, false, nil
	while cur ~= nil do
		if cur._seq <= maxSeq and cur.Connected then
			local ok, err = callListener(cur, dispatch, resume, onError, ...)
			if not ok and not hasErr then
				hasErr, firstErr = true, err
			end
		end
		cur = cur._next
	end
	if hasErr then error(firstErr, 0) end
end

function Signal.Fire(self: Signal, ...: any)
	local sig = self :: Sig
	if sig._count == 0 then return end
	local h = sig._host
	local deferSignal, resume, onError =
		if h then h.deferSignal else nil, if h then h.resume else nil, if h then h.onError else nil
	if
		(if h ~= nil and h.signalBehavior ~= nil then h.signalBehavior else "Deferred") == "Deferred"
		and deferSignal ~= nil
	then
		local args: { [number]: any, n: number }? = if select("#", ...) > 0 then table.pack(...) else nil
		local maxSeq, cur = sig._nextSeq, sig._head
		while cur ~= nil do
			local conn = cur
			cur = cur._next
			if conn._seq <= maxSeq and conn.Connected and not conn._oncePending then
				if conn._once then conn._oncePending = true end
				deferSignal(function()
					local ok, err
					if args ~= nil then
						ok, err = callListener(conn, nil, resume, onError, table.unpack(args, 1, args.n))
					else
						ok, err = callListener(conn, nil, resume, onError)
					end
					if not ok then error(err, 0) end
				end)
			end
		end
		return
	end
	fireList(sig, if h ~= nil then h.dispatch else nil, resume, onError, ...)
end

function Signal.FireImmediate(self: Signal, ...: any)
	local sig = self :: Sig
	if sig._count == 0 then return end
	local h = sig._host
	fireList(sig, nil, if h then h.resume else nil, if h then h.onError else nil, ...)
end

function Signal.DisconnectAll(self: Signal)
	local sig = self :: Sig
	local cur = sig._head
	while cur ~= nil do
		local nxt = cur._next
		cur.Connected, cur._signal, cur._prev, cur = false, nil, nil, nxt
	end
	sig._head, sig._tail, sig._count = nil, nil, 0
	if sig._onEmpty ~= nil then sig._onEmpty() end
end

function Signal.connections(self: Signal): number
	local sig = self :: Sig
	local cur = sig._head
	while cur ~= nil do
		local nxt, wt = cur._next, cur._waitThread
		if not cur.Connected or (wt ~= nil and coroutine.status(wt) == "dead") then
			cur.Connected, cur._signal = false, nil
			unlink(sig, cur)
		end
		cur = nxt
	end
	return sig._count
end

function Signal.connected(self: Signal): boolean return self:connections() > 0 end
Signal.ConnectParallel, Signal.connect, Signal.connectParallel, Signal.wait =
	Signal.Connect, Signal.Connect, Signal.Connect, Signal.Wait

local SignalMT =
	{ __type = "RBXScriptSignal", __index = Signal, __tostring = function(): string return "RBXScriptSignal" end }
local Module = {}
function Module.new(host: SignalHost?, onEmpty: (() -> ())?): Signal
	return setmetatable({ _count = 0, _nextSeq = 0, _host = host, _onEmpty = onEmpty }, SignalMT) :: any
end
function Module.fromWorld(world: any, owner: any, onEmpty: (() -> ())?, immediate: boolean?): Signal
	local s = if world ~= nil then world.scheduler else nil
	return Module.new({
		signalBehavior = if immediate then "Immediate" else "Deferred",
		shouldPark = function(): boolean return s ~= nil and (s:running() or coroutine.running() == s.testThread) end,
		park = function(onPark: (co: thread) -> ()): ...any
			if s:running() then onPark(coroutine.running()) end
			return s:park()
		end,
		deferSignal = if s ~= nil
			then function(fn: (...any) -> (), ...: any) s:deferSignal(owner, fn, ...) end
			else nil,
		dispatch = if s ~= nil and owner ~= nil
			then function(fn: (...any) -> (), ...: any) s:spawn(owner, fn, ...) end
			else nil,
		resume = if s ~= nil and owner ~= nil
			then function(wt: thread, ...: any)
				s:resume(wt, ...)
				if not s:running() then s:drain() end
			end
			else nil,
	}, onEmpty)
end
function Module.is(value: any): boolean return type(value) == "table" and getmetatable(value) == SignalMT end

return Module

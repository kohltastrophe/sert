--!strict
-- Standalone and table-method spies (`sert.spy`) with `rawset` installation/restoration and LIFO scope cleanup.
local registry = require("./registry")
local util = require("./util")

export type Call = { n: number, [number]: any }
export type ResultRecord = { ok: boolean, n: number, [number]: any }
export type SpyCalls = typeof(setmetatable(
	{} :: { Call },
	{} :: { __call: <F>(self: any, spyObj: any, fn: F?) -> Spy, __iter: (self: any) -> () -> (number?, Call) }
))
export type Spy = ((...any) -> ...any) & {
	calls: SpyCalls,
	results: { ResultRecord },
	called: boolean,
	callCount: number,
	lastArgs: Call?,
	returns: (self: Spy, ...any) -> Spy,
	returnsOnce: (self: Spy, ...any) -> Spy,
	throws: (self: Spy, err: any?) -> Spy,
	throwsOnce: (self: Spy, err: any?) -> Spy,
	reset: (self: Spy) -> Spy,
	restore: (self: Spy) -> (),
}

local spy = {}
local SPY_MARKER: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any
local restorers: { [any]: () -> () } = setmetatable({}, { __mode = "k" }) :: any
local targetStacks: { [any]: { [any]: { orig: any, stack: { any } } } } = setmetatable({}, { __mode = "k" }) :: any

local function makeReturner(...: any): (...any) -> ...any
	local packed = table.pack(...)
	return function() return table.unpack(packed, 1, packed.n) end
end
local function makeThrower(err: any?): (...any) -> ...any
	local payload = if err == nil then "spy error" else err
	return function(): ...any error(payload, 0) end
end
local function wrapCallable(v: any): ((...any) -> ...any)?
	if type(v) == "function" then return v end
	return if util.isCallable(v) then function(...: any): ...any return (v :: any)(...) end else nil
end

local function createSpy(initialImpl: ((...any) -> ...any)?): Spy
	local currentImpl: ((...any) -> ...any)?, onceQueue: { (...any) -> ...any } = initialImpl, {}
	local spyTable: { [string]: any } = { results = {}, called = false, callCount = 0, lastArgs = nil }
	local callsArray: { Call } = setmetatable({} :: { Call }, {
		__call = function(_t: any, receiver: any, maybeFn: any): Spy
			local fn = if rawequal(receiver, spyTable) then maybeFn else receiver
			if fn == nil then
				currentImpl = nil
			else
				currentImpl = wrapCallable(fn)
				if currentImpl == nil then
					error(`spy:calls: expected a function or nil, got {util.typeof(fn)}`, util.outside())
				end
			end
			return (spyTable :: any) :: Spy
		end,
		__iter = function(tbl: { Call }) return next, tbl end,
	}) :: any
	spyTable.calls = callsArray
	local function setter(factory: (...any) -> (...any) -> ...any, once: boolean)
		return function(self: any, ...: any): Spy
			if once then
				table.insert(onceQueue, factory(...))
			else
				currentImpl = factory(...)
			end
			return self
		end
	end
	spyTable.returns, spyTable.returnsOnce = setter(makeReturner, false), setter(makeReturner, true)
	spyTable.throws, spyTable.throwsOnce = setter(makeThrower, false), setter(makeThrower, true)
	function spyTable.reset(self: any): Spy
		table.clear(callsArray)
		table.clear(self.results)
		table.clear(onceQueue)
		self.called, self.callCount, self.lastArgs = false, 0, nil
		return self
	end
	function spyTable.restore(self: any)
		table.clear(onceQueue)
		currentImpl = initialImpl
		if restorers[self] ~= nil then restorers[self]() end
	end
	local instance: Spy = setmetatable(spyTable, {
		__call = function(self: any, ...: any): ...any
			local args, callIdx = table.pack(...), #callsArray + 1
			callsArray[callIdx], self.results[callIdx] = args, { ok = true, n = 0 }
			self.called, self.callCount, self.lastArgs = true, self.callCount + 1, args
			local nextImpl = if #onceQueue > 0 then table.remove(onceQueue, 1) else currentImpl
			if nextImpl == nil then return end
			local res = table.pack(pcall(nextImpl, ...))
			local rec: ResultRecord = { ok = res[1], n = res.n - 1 }
			for i = 2, res.n do
				rec[i - 1] = res[i]
			end
			self.results[callIdx] = rec
			if not res[1] then error(res[2], 0) end
			return table.unpack(res, 2, res.n)
		end,
	}) :: any
	SPY_MARKER[instance] = true
	return instance
end

function spy.isSpy(value: any): boolean return value ~= nil and SPY_MARKER[value] == true end

function spy.new(fnOrTbl: any?, key: any?, impl: ((...any) -> ...any)?): Spy
	if key == nil then
		if fnOrTbl == nil then return createSpy(nil) end
		local wrapped = wrapCallable(fnOrTbl)
		if wrapped ~= nil then return createSpy(wrapped) end
		error(
			`sert.spy: expected (fn?) or (targetTable, key, impl?), got {util.typeof(fnOrTbl)} without a key`,
			util.outside()
		)
	end
	if type(fnOrTbl) ~= "table" then
		error(`sert.spy: expected a target table as 1st argument, got {util.typeof(fnOrTbl)}`, util.outside())
	end
	if table.isfrozen(fnOrTbl) then error("sert.spy: cannot spy on a frozen table", util.outside()) end
	local implFn = if impl ~= nil then wrapCallable(impl) else nil
	if impl ~= nil and implFn == nil then
		error(
			`sert.spy: expected implementation function or nil as 3rd argument, got {util.typeof(impl)}`,
			util.outside()
		)
	end
	local target: any = fnOrTbl
	local origRaw = rawget(target, key)
	local original = origRaw
	if original == nil and getmetatable(target) ~= nil then
		local ok, inh = pcall(function() return target[key] end)
		if ok then original = inh end
	end
	local s = createSpy(implFn or wrapCallable(original))
	local perKey = targetStacks[target] or {}
	targetStacks[target] = perKey
	local slot = perKey[key] or { orig = origRaw, stack = {} }
	perKey[key] = slot
	table.insert(slot.stack, s)
	local restored = false
	restorers[s] = function()
		if restored then return end
		restored = true
		local idx = table.find(slot.stack, s)
		if idx ~= nil then table.remove(slot.stack, idx) end
		if rawequal(rawget(target, key), s) then
			if #slot.stack > 0 then
				rawset(target, key, slot.stack[#slot.stack])
			else
				rawset(target, key, slot.orig)
				perKey[key] = nil
			end
		elseif #slot.stack == 0 then
			perKey[key] = nil
		end
	end
	rawset(target, key, s)
	registry.autoRestore(function() s:restore() end)
	return s
end

return table.freeze(spy)

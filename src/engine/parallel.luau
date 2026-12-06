--!strict
-- Parallel Luau doubles: `SharedTable`, `SharedTableRegistry`, `Actor` messaging, and per-coroutine desync tracking.

local Parallel = {}
local weakK = { __mode = "k" }
local STATES: { [any]: { data: { [any]: any }, frozen: boolean } } = setmetatable({}, weakK) :: any
local ACTOR_BINDINGS: { [any]: { [string]: { { fn: (...any) -> (), parallel: boolean, active: boolean } } } } =
	setmetatable({}, weakK) :: any
local ALLOWED_DT: { [string]: boolean } = {}
for _, k in
	string.split(
		"Axes,BrickColor,CFrame,Color3,ColorSequence,ColorSequenceKeypoint,DateTime,EnumItem,Faces,Font,NumberRange,NumberSequence,NumberSequenceKeypoint,PhysicalProperties,Ray,Rect,Region3,Region3int16,UDim,UDim2,Vector2,Vector2int16,Vector3,Vector3int16",
		","
	)
do
	ALLOWED_DT[k] = true
end

local SharedTable: any, SharedTableMeta: any = {}, { __type = "SharedTable" }
local function checkState(st: any, op: string, mut: boolean?): { data: { [any]: any }, frozen: boolean }
	local s = if type(st) == "table" then STATES[st] else nil
	if s == nil then error(`SharedTable.{op}: expected a SharedTable, got {typeof(st)}`, 3) end
	if mut and s.frozen then error(`SharedTable.{op}: attempt to modify a frozen SharedTable`, 3) end
	return s
end
local function isValidKey(k: any): boolean
	return type(k) == "string" or (type(k) == "number" and k == k and k % 1 == 0 and math.abs(k) < 9007199254740992)
end
local function isAllowedDt(v: any): boolean
	local mt = getmetatable(v)
	local tag = if mt ~= nil then rawget(mt, "__type") else nil
	return type(tag) == "string" and ALLOWED_DT[tag] == true
end
local function newFromState(data: { [any]: any }, frozen: boolean): any
	local proxy = setmetatable({}, SharedTableMeta)
	STATES[proxy] = { data = data, frozen = frozen }
	return proxy
end
local function wrapValue(value: any, seen: { [any]: any }?, freezeCh: boolean?): any
	if value == nil then return nil end
	local vt = type(value)
	if vt == "boolean" or vt == "number" or vt == "string" or vt == "vector" then return value end
	if vt == "table" then
		if STATES[value] ~= nil then return value end
		if rawget(value, "_isInstance") == true then error("SharedTable cannot store Instance values", 3) end
		if getmetatable(value :: any) ~= nil then
			if isAllowedDt(value) then return value end
			error("SharedTable cannot store tables with custom metatables", 3)
		end
		local tr = seen or {}
		if tr[value] ~= nil then error("SharedTable.new: cyclic table reference", 3) end
		tr[value] = true
		local data: { [any]: any } = {}
		for k, v in next, value do
			if not isValidKey(k) then error(`SharedTable: invalid key type "{typeof(k)}"`, 3) end
			data[k] = wrapValue(v, tr, freezeCh)
		end
		tr[value] = nil
		return newFromState(data, freezeCh == true)
	end
	error(`SharedTable cannot store value of type "{typeof(value)}"`, 3)
end

SharedTableMeta.__index = function(s: any, k: any): any return if STATES[s] ~= nil then STATES[s].data[k] else nil end
SharedTableMeta.__newindex = function(s: any, k: any, v: any)
	local st = checkState(s, "__newindex", true)
	if not isValidKey(k) then error(`SharedTable: invalid key type "{typeof(k)}"`, 2) end
	st.data[k] = wrapValue(v, nil, false)
end
SharedTableMeta.__len = function(s: any): number return if STATES[s] ~= nil then #STATES[s].data else 0 end
SharedTableMeta.__iter = function(s: any): (any, any) return next, if STATES[s] ~= nil then STATES[s].data else {} end
SharedTableMeta.__tostring = function(s: any): string
	return if STATES[s] ~= nil then `SharedTable({SharedTable.size(s)})` else "SharedTable"
end

local function cloneShared(st: any, deep: boolean?, freeze: boolean, op: string, seen: { [any]: any }?): any
	local state = checkState(st, op, false)
	if deep ~= true then return newFromState(table.clone(state.data), freeze) end
	local tr = seen or {}
	if tr[st] ~= nil then return tr[st] end
	local out: { [any]: any } = {}
	local copy = newFromState(out, false)
	tr[st] = copy
	for k, v in next, state.data do
		out[k] = if type(v) == "table" and STATES[v] ~= nil then cloneShared(v, true, freeze, op, tr) else v
	end
	STATES[copy].frozen = freeze
	return copy
end

function SharedTable.new(t: { [any]: any }?): any
	if t == nil then return newFromState({}, false) end
	if type(t) ~= "table" then error(`SharedTable.new: expected table or nil, got {typeof(t)}`, 2) end
	return if STATES[t] ~= nil then cloneShared(t, true, false, "new", nil) else wrapValue(t, nil, false)
end
function SharedTable.clear(st: any) table.clear(checkState(st, "clear", true).data) end
function SharedTable.clone(st: any, deep: boolean?): any return cloneShared(st, deep, false, "clone", nil) end
function SharedTable.cloneAndFreeze(st: any, deep: boolean?): any
	return cloneShared(st, deep, true, "cloneAndFreeze", nil)
end
function SharedTable.isFrozen(st: any): boolean return checkState(st, "isFrozen", false).frozen end
function SharedTable.size(st: any): number
	local n = 0
	for _ in next, checkState(st, "size", false).data do
		n += 1
	end
	return n
end
function SharedTable.increment(st: any, key: any, delta: number): number
	local state = checkState(st, "increment", true)
	if not isValidKey(key) then error(`SharedTable.increment: invalid key type "{typeof(key)}"`, 2) end
	if type(delta) ~= "number" then error(`SharedTable.increment: expected number delta, got {typeof(delta)}`, 2) end
	local prev = state.data[key]
	if prev == nil then
		prev = 0
	elseif type(prev) ~= "number" then
		error(`SharedTable.increment: existing value at key "{tostring(key)}" is not a number`, 2)
	end
	state.data[key] = prev + delta
	return prev
end
function SharedTable.update(st: any, key: any, f: (any) -> any)
	local state = checkState(st, "update", true)
	if not isValidKey(key) then error(`SharedTable.update: invalid key type "{typeof(key)}"`, 2) end
	if type(f) ~= "function" then error(`SharedTable.update: expected function, got {typeof(f)}`, 2) end
	state.data[key] = wrapValue(f(state.data[key]), nil, false)
end
Parallel.SharedTable = table.freeze(SharedTable)

function Parallel.makeThreadTracker(): (() -> boolean, (boolean) -> ())
	local threads: { [thread]: boolean? } = setmetatable({}, weakK) :: any
	return function(): boolean return threads[coroutine.running()] == true end, function(flag: boolean)
		threads[coroutine.running()] = if flag then true else nil
	end
end
function Parallel.assertSerial(env: any?, opLabel: string)
	if env == nil or env.strict ~= true then return end
	local isDesync: any = rawget(env, "_isDesynchronized")
	if type(isDesync) == "function" and (isDesync :: () -> boolean)() == true then
		error(`{opLabel} is not safe to write or call in parallel`, 3)
	end
end
function Parallel.sharedTableRegistryMethods(store: { [string]: any }): { [string]: (...any) -> ...any }
	return {
		GetSharedTable = function(_: any, name: string): any
			assert(type(name) == "string", "SharedTableRegistry:GetSharedTable: expected string name")
			local st = store[name]
			if st == nil then
				st = SharedTable.new()
				store[name] = st
			end
			return st
		end,
		SetSharedTable = function(_: any, name: string, st: any?)
			assert(type(name) == "string", "SharedTableRegistry:SetSharedTable: expected string name")
			if st ~= nil and STATES[st] == nil then
				error(`SharedTableRegistry:SetSharedTable: expected SharedTable or nil, got {typeof(st)}`, 2)
			end
			store[name] = st
		end,
	}
end
function Parallel.cleanupActor(actor: any)
	local byTopic = ACTOR_BINDINGS[actor]
	if byTopic == nil then return end
	for _, list in byTopic do
		for _, e in list do
			e.active = false
		end
	end
	ACTOR_BINDINGS[actor] = nil
end

local function addBinding(actor: any, topic: string, fn: (...any) -> (), parallel: boolean): any
	assert(type(topic) == "string", "Actor:BindToMessage: topic must be a string")
	assert(type(fn) == "function", "Actor:BindToMessage: callback must be a function")
	local entry = { fn = fn, parallel = parallel, active = rawget(actor, "_destroyed") ~= true }
	local list: { any }? = nil
	if entry.active then
		local byT = ACTOR_BINDINGS[actor] or {}
		ACTOR_BINDINGS[actor] = byT
		list = byT[topic] or {}
		byT[topic] = list :: any
		table.insert(list :: { any }, entry)
	end
	return {
		Connected = entry.active,
		Disconnect = function(self: any)
			if not self.Connected then return end
			self.Connected, entry.active = false, false
			local idx = if list ~= nil then table.find(list, entry) else nil
			if idx ~= nil then table.remove(list :: { any }, idx) end
		end,
	}
end

local function cloneArg(v: any, seen: { [any]: any }): any
	local vt = type(v)
	if vt == "buffer" then
		local copy = buffer.create(buffer.len(v))
		buffer.copy(copy, 0, v)
		return copy
	end
	if vt ~= "table" or STATES[v] ~= nil or rawget(v, "_isInstance") == true or isAllowedDt(v) then return v end
	if seen[v] ~= nil then return seen[v] end
	local out: { [any]: any } = {}
	seen[v] = out
	for k, item in next, v do
		out[cloneArg(k, seen)] = cloneArg(item, seen)
	end
	return out
end
local function clonePacked(p: { [number]: any, n: number }): { [number]: any, n: number }
	local out: { [number]: any, n: number }, seen = { n = p.n }, {}
	for i = 1, p.n do
		out[i] = cloneArg(p[i], seen)
	end
	return out
end

Parallel.ActorMethods = {
	BindToMessage = function(self: any, topic: string, fn: (...any) -> ()): any
		return addBinding(self, topic, fn, false)
	end,
	BindToMessageParallel = function(self: any, topic: string, fn: (...any) -> ()): any
		return addBinding(self, topic, fn, true)
	end,
	SendMessage = function(self: any, topic: string, ...: any)
		assert(type(topic) == "string", "Actor:SendMessage: topic must be a string")
		if rawget(self, "_destroyed") == true then return end
		local byT = ACTOR_BINDINGS[self]
		local list = if byT ~= nil then byT[topic] else nil
		if list == nil or #list == 0 then return end
		local env = rawget(self, "_env")
		local taskLib: any, setDesync: any =
			if env ~= nil then env.task else nil, if env ~= nil then rawget(env, "_setDesynchronized") else nil
		local active: { any } = {}
		for _, e in list do
			if e.active then table.insert(active, e) end
		end
		if #active == 0 then return end
		local packed = clonePacked(table.pack(...))
		for idx, entry in active do
			if not entry.active then continue end
			local args = if idx < #active then clonePacked(packed) else packed
			local runner = function()
				if not entry.active or rawget(self, "_destroyed") == true then return end
				if type(setDesync) == "function" then (setDesync :: (boolean) -> ())(entry.parallel) end
				entry.fn(table.unpack(args, 1, args.n))
			end
			if taskLib ~= nil and taskLib.spawn ~= nil then
				(taskLib.spawn :: any)(runner)
			else
				local ok, err = coroutine.resume(coroutine.create(runner))
				if not ok then error(err, 0) end
			end
		end
	end,
}

return Parallel

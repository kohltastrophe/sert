--!strict
-- Unified stateful simulation and bounded model-checking specification (`Sim.spec`), aligned with `src/prop/model.luau`.

local World = require("./world")
local assert = require("../core/assert")
local bytes = require("../core/bytes")
local format = require("../core/format")
local registry = require("../core/registry")
local util = require("../core/util")

export type Command<State, Sut = any, Arg = any, Res = any> = {
	gen: ((state: State, g: any) -> Arg)?,
	args: ({ Arg } | ((state: State) -> { Arg }))?,
	pre: ((state: State, arg: Arg) -> boolean)?,
	run: ((sut: Sut, arg: Arg, world: World.World) -> Res)?,
	next: (state: State, arg: Arg, res: Res) -> ...any,
	post: ((state: State, sut: Sut, arg: Arg, res: Res, world: World.World) -> ())?,
	weight: number?,
}
export type Spec<State, Sut = any> = {
	name: string?,
	init: () -> State,
	setup: ((world: World.World) -> Sut)?,
	teardown: ((sut: Sut, world: World.World) -> ())?,
	commands: { [string]: Command<State, Sut, any, any> },
	invariants: { [string]: (state: State, sut: Sut, world: World.World?) -> any }?,
	converge: (boolean | ((state: State, sut: Sut, world: World.World) -> ()))?,
	project: ((sut: Sut, world: World.World) -> State)?,
	world: World.Options?,
}
export type TraceStep = { command: string, arg: any, result: any?, state: any? }
export type BfsOptions = { maxStates: number?, maxDepth: number? }
export type BfsResult = { visited: number, maxDepthReached: number, truncated: boolean }
type PairEntry = { k: string, pair: string }

local NO_ARG: any = table.freeze({})
local NO_ARG_LIST: { any } = table.freeze({ NO_ARG })
local SpecModule = {}

local function req(cond: boolean, msg: string)
	if not cond then error(msg, util.outside()) end
end

--- Deep-clones `v`, preserving editable metatables and cyclic graphs so isolated branches never alias.
function SpecModule.deepClone(v: any, seen: { [any]: any }?): any
	if type(v) ~= "table" then return v end
	if util.doubleTag(v) ~= nil then return util.copy(v) end
	local map = seen or {}
	if map[v] ~= nil then return map[v] end
	local out: { [any]: any } = {}
	map[v] = out
	for k, item in next, v do
		out[SpecModule.deepClone(k, map)] = SpecModule.deepClone(item, map)
	end
	local mt = getmetatable(v)
	if type(mt) == "table" then setmetatable(out, mt) end
	return out
end

--- Validates `def` and returns it as a typed `Spec<State, Sut>`.
function SpecModule.define<State, Sut>(def: Spec<State, Sut>): Spec<State, Sut>
	req(type(def) == "table", "Sim.spec: expected a table definition")
	req(type(def.init) == "function", "Sim.spec: 'init' must be a function")
	req(type(def.commands) == "table", "Sim.spec: 'commands' must be a table")
	local count = 0
	for name, cmd in next, def.commands do
		req(type(name) == "string", "Sim.spec: command names must be strings")
		req(
			type(cmd) == "table" and type(cmd.next) == "function",
			`Sim.spec: command '{name}' must define a 'next' function`
		)
		count += 1
	end
	req(count > 0, "Sim.spec: 'commands' must contain at least one command")
	return def
end

local function encodeScalar(v: any, t: string): string
	if v == nil then return "nil" end
	if t == "boolean" then return if v then "b:1" else "b:0" end
	if t == "number" then
		if v ~= v then return "n:nan" end
		if v == math.huge then return "n:+inf" end
		if v == -math.huge then return "n:-inf" end
		if v == 0 then return "n:0" end
		return if v == math.floor(v) and math.abs(v) < 1e15 then `n:{tostring(v)}` else string.format("n:%.17g", v)
	end
	if t == "string" then return `s:{#v}:{v}` end
	if t == "buffer" then return `buf:{bytes.hex(v)}` end
	return `u:{util.typeof(v)}:{tostring(v)}`
end

local function pairLess(a: PairEntry, b: PairEntry): boolean return a.k < b.k end

local function encodeAny(v: any, active: { [any]: number }, depth: number): string
	local t = type(v)
	if t ~= "table" then return encodeScalar(v, t) end
	local tag = util.doubleTag(v)
	if tag == "Instance" then
		local instName = "?"
		pcall(function() instName = v:GetFullName() end)
		return `dt:Instance:{v.ClassName or "?"}:{instName}:{rawget(v, "_id") or 0}`
	elseif tag ~= nil and tag ~= "SharedTable" then
		local st = rawget(v, "_state")
		if type(st) == "table" then return `dt:{tag}:{encodeAny(st, active, depth + 1)}` end
		return `dt:{tag}:{format.repr(v, 64)}`
	end
	local prefix, prev = if tag == "SharedTable" then "dt:SharedTable:" else "t:", active[v]
	if prev ~= nil then return `{prefix}<cycle:{depth - prev}>` end
	active[v] = depth
	local pairsList: { PairEntry } = {}
	local function addPair(k: any, item: any)
		local ks = encodeAny(k, active, depth + 1)
		table.insert(pairsList, { k = ks, pair = `{ks}={encodeAny(item, active, depth + 1)}` })
	end
	if tag == "SharedTable" then
		for k, item in v do
			addPair(k, item)
		end
	else
		for k, item in next, v do
			addPair(k, item)
		end
	end
	active[v] = nil
	table.sort(pairsList, pairLess)
	local parts = table.create(#pairsList)
	for i, p in pairsList do
		parts[i] = p.pair
	end
	return `{prefix}\{{table.concat(parts, ",")}\}`
end

--- Produces a deterministic, collision-free canonical string key for `value` with explicit Luau type tags.
function SpecModule.canonicalize(value: any): string
	local t = type(value)
	return if t ~= "table" then encodeScalar(value, t) else encodeAny(value, {}, 1)
end

function SpecModule.checkInvariants<State, Sut>(spec: Spec<State, Sut>, state: State, sut: Sut, world: World.World?)
	local invs = spec.invariants
	if invs == nil then return end
	for _, name in util.sortedKeys(invs) do
		if invs[name](state, sut, world) == false then assert.fail(`Invariant '{name}' returned false`) end
	end
end

function SpecModule.commandNames<State, Sut>(spec: Spec<State, Sut>): { string } return util.sortedKeys(spec.commands) end

local function stepNext(cmd: Command<any, any, any, any>, state: any, arg: any, res: any): any
	local working = SpecModule.deepClone(state)
	local produced = cmd.next(working, arg, res)
	return if produced ~= nil then produced else working
end

--- Replays a recorded `trace` against `spec`'s pure model transitions (`pre`, `next`, `invariants`).
function SpecModule.verifyTrace<State, Sut>(spec: Spec<State, Sut>, trace: { TraceStep }, initialState: State?): State
	registry.recordAssertion("sim.verifyTrace")
	local state: State = SpecModule.deepClone(if initialState ~= nil then initialState else spec.init())
	SpecModule.checkInvariants(spec, state, nil :: any, nil)
	for i, step in trace do
		local cmdName = step.command
		local cmd = spec.commands[cmdName]
		if cmd == nil then assert.fail(`verifyTrace step #{i}: unknown command '{tostring(cmdName)}'`) end
		local argCopy = SpecModule.deepClone(step.arg)
		if cmd.pre ~= nil and not cmd.pre(state, argCopy) then
			assert.fail(`verifyTrace step #{i} ('{cmdName}'): precondition failed for arg {format.repr(step.arg)}`)
		end
		state = stepNext(cmd, state, argCopy, SpecModule.deepClone(step.result))
		if step.state ~= nil and not util.equal(state, step.state) then
			assert.fail(
				`verifyTrace step #{i} ('{cmdName}'): projected state diverged from model\n{format.diff(
					step.state,
					state
				)}`
			)
		end
		SpecModule.checkInvariants(spec, state, nil :: any, nil)
	end
	return state
end

--- Bounded breadth-first state-space exploration over `spec.init()` and `commands`.
function SpecModule.bfsCheck<State, Sut>(spec: Spec<State, Sut>, options: BfsOptions?): BfsResult
	registry.recordAssertion("sim.bfs")
	local o: BfsOptions = options or {}
	local maxStates, maxDepth, names = o.maxStates or 2000, o.maxDepth or 20, SpecModule.commandNames(spec)
	type Node = { state: State, depth: number, parent: number?, command: string?, arg: any }
	local initState: State = SpecModule.deepClone(spec.init())
	local visited: { [string]: boolean } = { [SpecModule.canonicalize(initState)] = true }
	local queue: { Node } = { { state = initState, depth = 0, parent = nil, command = nil, arg = nil } }
	local okInit, initErr = pcall(SpecModule.checkInvariants :: any, spec, initState, nil, nil)
	req(okInit, `Sim.check initial state failed invariant:\n{format.errorText(initErr)}`)
	local head, maxDepthReached, truncated = 1, 0, false
	while head <= #queue do
		local node, parentIdx = queue[head], head
		head += 1
		if node.depth > maxDepthReached then maxDepthReached = node.depth end
		if node.depth >= maxDepth then
			truncated = true
			continue
		end
		for _, cmdName in names do
			local cmd = spec.commands[cmdName]
			local rawArgs = cmd.args
			local argList: { any } = if type(rawArgs) == "function"
				then (rawArgs :: (State) -> { any })(node.state)
				elseif type(rawArgs) == "table" then rawArgs
				else NO_ARG_LIST
			for _, rawArg in argList do
				local arg = if rawArg == NO_ARG then nil else rawArg
				if cmd.pre == nil or cmd.pre(node.state, arg) then
					local nextState = stepNext(cmd, node.state, SpecModule.deepClone(arg), nil)
					local okInv, invErr = pcall(SpecModule.checkInvariants :: any, spec, nextState, nil, nil)
					if not okInv then
						local steps: { string }, cur: number? = {}, parentIdx
						while cur ~= nil do
							local n = queue[cur]
							if n.command ~= nil then
								table.insert(steps, 1, `{n.command}({if n.arg ~= nil then format.repr(n.arg) else ""})`)
							end
							cur = n.parent
						end
						table.insert(steps, `{cmdName}({if arg ~= nil then format.repr(arg) else ""})`)
						error(
							`Sim.check counterexample at depth {node.depth + 1} ({table.concat(steps, " -> ")}):\nState: {format.repr(
								nextState
							)}\n{format.errorText(invErr)}`,
							util.outside()
						)
					end
					local hash = SpecModule.canonicalize(nextState)
					if not visited[hash] then
						if #queue >= maxStates then
							truncated = true
						else
							visited[hash] = true
							table.insert(queue, {
								state = nextState,
								depth = node.depth + 1,
								parent = parentIdx,
								command = cmdName,
								arg = SpecModule.deepClone(arg),
							})
						end
					end
				end
			end
		end
	end
	return { visited = #queue, maxDepthReached = maxDepthReached, truncated = truncated }
end

--- Exports `trace` in Apalache Informal Trace Format (ITF) JSON for TLA+ trace checking.
function SpecModule.toItfJson<State, Sut>(spec: Spec<State, Sut>, trace: { TraceStep }, initialState: State?): string
	local cur: any = SpecModule.deepClone(if initialState ~= nil then initialState else spec.init())
	local varSet: { [string]: boolean }, states: { any } = { _action = true }, {}
	local function push(index: number, label: string, st: any)
		local entry: { [string]: any } = { ["#meta"] = { index = index }, _action = label }
		if type(st) == "table" then
			for k, v in next, st do
				if type(k) == "string" then
					varSet[k] = true
					entry[k] = util.copy(v)
				end
			end
		else
			varSet.value, entry.value = true, util.copy(st)
		end
		table.insert(states, entry)
	end
	push(0, "Init", cur)
	for i, step in trace do
		local cmd = spec.commands[step.command]
		if step.state ~= nil then
			cur = SpecModule.deepClone(step.state)
		elseif cmd ~= nil then
			cur = stepNext(cmd, cur, SpecModule.deepClone(step.arg), SpecModule.deepClone(step.result))
		end
		push(i, step.command, cur)
	end
	return format.json({
		["#meta"] = {
			format = "ITF",
			["format-description"] = "https://apalache.informal.systems/docs/adr/015adr-trace.html",
			source = spec.name or "sert.sim",
		},
		vars = util.sortedKeys(varSet),
		states = states,
	})
end

return SpecModule

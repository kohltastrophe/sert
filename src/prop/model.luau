--!strict
-- Stateful command-sequence model testing (`sert.model`) built on `sert.prop`'s tape.
local format = require("../core/format")
local prop = require("../prop")
local propInternal = require("../prop/internal")
local registry = require("../core/registry")
local util = require("../core/util")

export type GenContext = prop.GenContext
export type Command<State = any, Sut = any, Arg = any, Res = any> = {
	name: string?,
	weight: number?,
	gen: (((state: State, g: GenContext) -> Arg) | ((g: any) -> Arg) | { Arg })?,
	args: ({ Arg } | ((state: State) -> { Arg }))?,
	pre: ((state: State, arg: Arg) -> boolean)?,
	run: ((sut: Sut, arg: Arg, world: any) -> ...any)?,
	next: ((state: State, arg: Arg, res: Res) -> ...any)?,
	post: ((state: State, sut: Sut, arg: Arg, res: Res, world: any) -> ...any)?,
}
export type Spec<State = any, Sut = any> = {
	name: string?,
	init: () -> State,
	setup: ((world: any) -> Sut)?,
	teardown: ((sut: Sut, world: any) -> ...any)?,
	commands: { [string]: Command<State, Sut, any, any> },
	invariants: { [string]: (state: State, sut: Sut, world: any) -> ...any }?,
	converge: (boolean | ((...any) -> ...any))?,
	project: ((...any) -> ...any)?,
	world: { [string]: any }?,
}
export type Options = typeof(table.freeze({} :: {
	length: number?,
	redraw: boolean?,
	maxRedraws: number?,
	world: { [string]: any }?,
	raise: boolean?,
	replay: (number | string)?,
	runs: number?,
	size: number?,
	seed: number?,
	regressions: ({ number } | { string } | { number | string })?,
	exhaustive: registry.ExhaustiveOption?,
	shrinkBudget: prop.ShrinkBudget?,
	timeout: number?,
	skip: boolean?,
	focus: boolean?,
	smoke: boolean?,
	tags: { string }?,
	file: string?,
	target: registry.Target?,
	capMutant: boolean?,
	init: nil,
	commands: nil,
}))
export type Step = { [any]: any }
export type ModelCall = <S, T>(nameOrSpec: string | S, specOrOpts: T?, options: Options?) -> ()
export type ModelMeta = { __call: <S, T>(self: any, nameOrSpec: string | S, specOrOpts: T?, options: Options?) -> () }
export type TargetModelApi = typeof(setmetatable({} :: { skip: ModelCall, focus: ModelCall }, {} :: ModelMeta))
export type ModelPropApi = typeof(setmetatable(
	{} :: { skip: ModelCall, focus: ModelCall, roblox: TargetModelApi, server: TargetModelApi, client: TargetModelApi },
	{} :: ModelMeta
))
export type ModelNamespace = typeof(setmetatable(
	{} :: {
		skip: ModelCall,
		focus: ModelCall,
		roblox: TargetModelApi,
		server: TargetModelApi,
		client: TargetModelApi,
		prop: ModelPropApi,
		property: <State, Sut>(spec: Spec<State, Sut>, options: Options?) -> (g: GenContext) -> (),
		check: <State, Sut>(spec: Spec<State, Sut>, options: Options?) -> prop.PropResult,
		replay: <State, Sut>(spec: Spec<State, Sut>, trace: { Step }, world: { [string]: any }?) -> (State, Sut),
	},
	{} :: ModelMeta
))

local SPEC_FIELDS = string.split("commands converge init invariants name project setup teardown world", " ")
local OPTION_KEYS = string.split(
	"capMutant exhaustive file focus length maxRedraws raise redraw regressions replay runs seed shrinkBudget size skip smoke tags target timeout world",
	" "
)
local COMMAND_FIELDS = string.split("args gen name next post pre run weight", " ")
local sortedKeys, propMod: any = util.sortedKeys, prop
local function failOut(m: string): never error(m, util.outside()) end

local function validateSpec<State, Sut>(raw: any, caller: string?, reqInit: boolean): Spec<State, Sut>
	local w = caller or "sert.model"
	if type(raw) ~= "table" then failOut(`{w}: expected a spec table, got {util.typeof(raw)}`) end
	for k in next, raw :: { [any]: any } do
		if table.find(SPEC_FIELDS, k) == nil then
			failOut(
				`{w}: unknown spec field {tostring(k)}{if table.find(OPTION_KEYS, k) ~= nil
					then " (an option: pass it in options)"
					else ""}`
			)
		end
	end
	if (reqInit or raw.init ~= nil) and type(raw.init) ~= "function" then
		failOut(`{w}: spec.init must be a function, got {util.typeof(raw.init)}`)
	end
	for _, f in { "setup", "teardown" } do
		if raw[f] ~= nil and type(raw[f]) ~= "function" then
			failOut(`{w}: spec.{f} must be a function, got {util.typeof(raw[f])}`)
		end
	end
	if raw.invariants ~= nil and type(raw.invariants) ~= "table" then
		failOut(`{w}: spec.invariants must be a table, got {util.typeof(raw.invariants)}`)
	end
	return raw
end

local function normCmd<State, Sut>(w: string, raw: any, key: any, isArr: boolean): Command<State, Sut, any, any>
	if type(raw) ~= "table" then failOut(`{w}: command {tostring(key)} must be a table, got {util.typeof(raw)}`) end
	if isArr and type(raw.name) ~= "string" then failOut(`{w}: command {tostring(key)} has no name`) end
	local name: string = if isArr then raw.name else key
	for f in next, raw :: { [any]: any } do
		if table.find(COMMAND_FIELDS, f) == nil then
			failOut(`{w}: command "{name}" has unknown field {tostring(f)}`)
		end
	end
	local cmd: Command<State, Sut, any, any> = table.clone(raw)
	cmd.name = name
	local rg: any = raw.gen
	if type(rg) == "table" then
		if #rg == 0 then failOut(`{w}: command "{name}" gen array cannot be empty`) end
		cmd.gen = function(_s: State, g: GenContext): any return g:pick(rg) end
	elseif type(rg) == "function" then
		cmd.gen = if propInternal.isGenerator(rg)
			then function(_s: State, g: GenContext): any return (rg :: any)(g) end
			else rg :: any
	elseif rg == nil and raw.args ~= nil then
		local ra: any = raw.args
		if type(ra) == "function" then
			cmd.gen = function(s: State, g: GenContext): any
				local l = (ra :: any)(s)
				return if #l > 0 then g:pick(l) else nil
			end
		elseif type(ra) == "table" then
			cmd.gen = function(_s: State, g: GenContext): any return if #ra > 0 then g:pick(ra) else nil end
		else
			failOut(`{w}: command "{name}" args must be a table or function`)
		end
	elseif rg ~= nil then
		failOut(`{w}: command "{name}" gen must be a function or array, got {util.typeof(rg)}`)
	end
	if cmd.run == nil and cmd.next == nil and cmd.post == nil then
		failOut(`{w}: command "{name}" must define at least one of run, next, or post`)
	end
	return cmd
end

local function commandList<State, Sut>(rawSpec: Spec<State, Sut>, caller: string?): { Command<State, Sut, any, any> }
	local w = caller or "sert.model"
	local cmds: any = validateSpec(rawSpec, w, false).commands
	if type(cmds) ~= "table" or next(cmds) == nil then failOut(`{w}: spec must define non-empty commands`) end
	if cmds[1] ~= nil then
		local list: { Command<State, Sut, any, any> } = table.create(#cmds) :: any
		for i = 1, #cmds do
			list[i] = normCmd(w, cmds[i], i, true)
		end
		return list
	end
	local names: { string } = {}
	for n in next, cmds do
		if type(n) ~= "string" then failOut(`{w}: command key must be a string, got {util.typeof(n)}`) end
		names[#names + 1] = n
	end
	table.sort(names)
	local list: { Command<State, Sut, any, any> } = table.create(#names) :: any
	for i, n in names do
		list[i] = normCmd(w, cmds[n], n, false)
	end
	return list
end

local function descStep(name: string, arg: any): string return if arg == nil then name else `{name}({format.repr(arg)})` end
local function checkInvs<State, Sut>(spec: Spec<State, Sut>, invKeys: { string }, st: State, sut: Sut, world: any?)
	local invs = spec.invariants
	if invs == nil then return end
	for _, k in invKeys do
		local ok, res = pcall(invs[k], st, sut, world)
		if not ok then
			error(`invariant.{k} failed: {format.errorText(res)}\nstate = {format.repr(st)}`, 0)
		elseif res == false then
			error(`invariant.{k} violated (returned false)\nstate = {format.repr(st)}`, 0)
		end
	end
end
local function stepSpec<State, Sut>(
	spec: Spec<State, Sut>,
	invKeys: { string },
	cmd: Command<State, Sut, any, any>,
	sut: Sut,
	st: State,
	arg: any,
	idx: number,
	world: any?
): (State, any)
	local res: any, nextSt: State = nil, st
	local ok, why = pcall(function()
		if cmd.run ~= nil then res = cmd.run(sut, arg, world) end
		if cmd.next ~= nil then
			local p = cmd.next(nextSt, arg, res)
			if p ~= nil then nextSt = p end
		end
		if cmd.post ~= nil then cmd.post(nextSt, sut, arg, res, world) end
		checkInvs(spec, invKeys, nextSt, sut, world)
	end)
	if not ok then error(`step {idx} ({descStep(cmd.name :: string, arg)}): {format.errorText(why)}`, 0) end
	return nextSt, res
end
local function withSession<State, Sut>(spec: Spec<State, Sut>, world: any?, body: (State, Sut) -> State): (State, Sut)
	local st = spec.init()
	local sut: Sut = if spec.setup ~= nil then spec.setup(world) else st :: any
	local ok, res = pcall(body, st, sut)
	if spec.teardown ~= nil then
		local tdOk, why = pcall(spec.teardown, sut, world)
		if not tdOk then
			error(
				if ok
					then `teardown: {format.errorText(why)}`
					else `{format.errorText(res)}\nteardown: {format.errorText(why)}`,
				0
			)
		end
	end
	if not ok then error(res, 0) end
	return res, sut
end
local function propOptsOf(opts: Options?): prop.PropOptions
	if opts == nil then return {} end
	local o: any = table.clone(opts)
	o.length, o.redraw, o.maxRedraws, o.world, o.raise, o.replay = nil, nil, nil, nil, nil, nil
	return o
end

local function makeProperty<State, Sut>(rawSpec: Spec<State, Sut>, options: Options?): (g: GenContext) -> ()
	local spec: Spec<State, Sut>, opts: Options = validateSpec(rawSpec, "sert.model", true), options or {}
	registry.checkKeys("sert.model", "option", options, OPTION_KEYS)
	local cmds, invKeys = commandList(spec, "sert.model"), sortedKeys(spec.invariants)
	local length, redraw, maxRedraws, hostWorld =
		opts.length or 30, opts.redraw ~= false, opts.maxRedraws or 16, opts.world
	local weighted: { { any } }, drawn: { [any]: number }, live = {}, {}, 0
	for _, c in cmds do
		local w = c.weight or 1
		if w > 0 then
			weighted[#weighted + 1], drawn[c], live = { w :: any, c }, live, live + 1
		end
	end
	if live == 0 then failOut("sert.model: no command has a positive weight") end
	local function choose(g: GenContext, st: State): (Command<State, Sut, any, any>?, any)
		local left, first, redraws, retries: { [any]: number } = weighted, propInternal.mark(g), 0, {}
		while #left > 0 do
			local pick, cmd = propInternal.mark(g), g:weighted(left) :: Command<State, Sut, any, any>
			local gFn = cmd.gen :: ((State, GenContext) -> any)?
			local arg = if gFn ~= nil then gFn(st, g) else nil
			if cmd.pre == nil or cmd.pre(st, arg) then
				if pick > first then propInternal.hint(g, first, pick, { drawn[cmd] }) end
				return cmd, arg
			elseif not redraw or redraws >= maxRedraws then
				return nil, nil
			end
			redraws, retries[cmd] = redraws + 1, (retries[cmd] or 0) + 1
			if gFn == nil or retries[cmd] >= 2 then
				local others = {}
				for _, e in left do
					if e[2] ~= cmd then others[#others + 1] = e end
				end
				left = others
			end
		end
		return nil, nil
	end
	return function(g: GenContext)
		registry.recordAssertion("model")
		withSession(spec, hostWorld, function(st: State, sut: Sut): State
			checkInvs(spec, invKeys, st, sut, hostWorld)
			local executed, refused = 0, false
			g:list(function(sg: GenContext)
				local cmd, arg = choose(sg, st)
				if cmd == nil then
					refused = true
					return propInternal.STOP_LIST
				end
				executed += 1
				local cn = cmd.name :: string
				sg:note(function() return string.format("{ %q, %s },", cn, format.repr(arg)) end)
				st = stepSpec(spec, invKeys, cmd, sut, st, arg, executed, hostWorld)
				return true
			end, 0, length)
			if executed == 0 then propInternal.vacuous(g, if refused then "pre refused every step" else nil) end
			return st
		end)
	end
end

local function registerModelCall(
	p: string,
	nameOrSpec: any,
	specOrOpts: any,
	maybeOpts: any,
	target: registry.Target?,
	mode: registry.Mode?,
	focus: boolean
)
	local w, name: string, spec: Spec<any, any>, opts: Options? = `sert.{p}`, "", nil :: any, nil
	if type(nameOrSpec) == "string" then
		if
			(type(specOrOpts) ~= "table" or (specOrOpts.commands == nil and specOrOpts.init == nil))
			and type(maybeOpts) == "table"
			and maybeOpts.commands ~= nil
		then
			failOut(`{w}: pass the spec before the options: {w}(name, spec, opts?)`)
		end
		name, spec, opts = nameOrSpec, validateSpec(specOrOpts, `{w}("{nameOrSpec}")`, true), maybeOpts
		registry.checkKeys(`{w}("{name}")`, "option", opts, OPTION_KEYS)
	elseif type(nameOrSpec) == "table" then
		spec = validateSpec(nameOrSpec, w, true)
		name, opts = spec.name or "model", specOrOpts
		registry.checkKeys(`{w}("{name}")`, "option", opts, OPTION_KEYS)
	else
		failOut(`{w}: expected a name string or spec table, got {util.typeof(nameOrSpec)}`)
	end
	local po: any = propOptsOf(opts)
	if target ~= nil and po.target == nil then po.target = target end
	if mode == "skip" then
		po.skip = true
		prop.skip(name, nil, po)
		return
	end
	if focus then po.focus = true end
	propMod._define(
		name,
		makeProperty(spec, opts),
		"run",
		target or po.target,
		focus or po.focus == true,
		po,
		if opts ~= nil then opts.replay else nil
	)
end

local model: { [string]: any } = registry.buildNamespace({ prefix = "model", register = registerModelCall })
model.prop = registry.buildNamespace({ prefix = "model.prop", register = registerModelCall })
model.property = makeProperty

function model.check<State, Sut>(rawSpec: Spec<State, Sut>, options: Options?): prop.PropResult
	local spec: Spec<State, Sut>, ro: registry.RunOptions? =
		validateSpec(rawSpec, "sert.model.check", true), registry.currentOptions()
	if options ~= nil and options.replay ~= nil then
		local c: registry.RunOptions = if ro ~= nil then table.clone(ro) else {}
		c.replay, ro = options.replay, c
	end
	local name = spec.name or "model"
	local res = prop.run(
		name,
		makeProperty(spec, options),
		propOptsOf(options),
		ro,
		options == nil or options.capMutant ~= false,
		name
	)
	if not res.ok and (options == nil or options.raise ~= false) then
		failOut(res.report or res.message or "model check failed")
	end
	return res
end

function model.replay<State, Sut>(rawSpec: Spec<State, Sut>, trace: { Step }, world: any?): (State, Sut)
	registry.recordAssertion("model")
	local spec: Spec<State, Sut> = validateSpec(rawSpec, "sert.model.replay", true)
	if type(trace) ~= "table" then failOut(`sert.model.replay: expected a trace table, got {util.typeof(trace)}`) end
	local cmds: { [string]: Command<State, Sut, any, any> } = {}
	for _, c in commandList(spec, "sert.model.replay") do
		cmds[c.name :: string] = c
	end
	local invKeys = sortedKeys(spec.invariants)
	return withSession(spec, world, function(st: State, sut: Sut): State
		checkInvs(spec, invKeys, st, sut, world)
		for idx, step in trace do
			if type(step) ~= "table" then error(`step {idx}: expected a step table, got {util.typeof(step)}`, 0) end
			local name = step.command or step.name or step[1]
			local arg = if step.command ~= nil or step.name ~= nil then step.arg else step[2]
			local cmd = if type(name) == "string" then cmds[name] else nil
			if cmd == nil then error(`step {idx}: no command named {format.repr(name)}`, 0) end
			if cmd.pre ~= nil and not cmd.pre(st, arg) then
				error(`step {idx} ({descStep(name, arg)}): pre refused it`, 0)
			end
			st = stepSpec(spec, invKeys, cmd, sut, st, arg, idx, world)
		end
		return st
	end)
end

return (model :: any) :: ModelNamespace

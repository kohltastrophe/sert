--!strict
-- Property-driven boundary and adversarial payload fuzzer for Roblox remote handlers (`sert.roblox.fuzzRemote`).

local Env = require("../env")
local assert = require("../core/assert")
local format = require("../core/format")
local gen = require("../prop/gen")
local prop = require("../prop")
local registry = require("../core/registry")
local util = require("../core/util")

export type RemoteFuzzSpec = {
	name: string?,
	handler: (player: any, ...any) -> ...any,
	makePlayer: (() -> any)?,
	checkState: ((player: any) -> ())?,
	validGen: any?,
	maxArgs: number?,
	allowError: boolean?,
	allowYield: boolean?,
	runs: number?,
	seed: number?,
	replay: number?,
	target: registry.Target?,
}

local scratchEnv: any = nil
local REMOTE_GEN = gen.remotePayload(3)
local PAYLOAD_KEYS = string.split("action type id itemId quantity amount price position target", " ")

local function makeSpoofedInstance(kind: number): any
	if kind == 1 then
		return {
			ClassName = "Part",
			Name = "SpoofedPart",
			UserId = 1,
			Parent = workspace,
			IsA = function() return true end,
			FindFirstChild = function() return nil end,
		}
	elseif kind == 2 then
		if typeof(game) == "Instance" then return Instance.new("Folder") end
		if scratchEnv == nil then
			local prevActive, prevDriver = registry.activeEnv(), registry.getYieldDriver()
			scratchEnv = Env.new()
			registry.setActiveEnv(prevActive)
			registry.setYieldDriver(prevDriver)
		end
		return scratchEnv.Instance.new("Folder")
	end
	return setmetatable({ ClassName = "Player" }, { __tostring = function() return "Player" end })
end

local function drawAdversarial(g: any, depth: number): any
	local mode = g:int(1, 10)
	if mode <= 5 then return g:draw(REMOTE_GEN) end
	if mode == 6 then
		local len = g:pick({ 0, 1, 1024, 16384 })
		local b = buffer.create(len)
		if len > 0 then buffer.fill(b, 0, g:int(0, 255), len) end
		return b
	elseif mode == 7 and depth < 3 then
		local root: { [any]: any } = {}
		local cur = root
		for i = 1, g:pick({ 8, 24, 68 }) do
			local child: { [any]: any } = { level = i }
			cur.next, cur[1], cur = child, child, child
		end
		return root
	elseif mode == 8 then
		local cyc: { [any]: any } = { id = g:draw(REMOTE_GEN) }
		cyc.self, cyc[1] = cyc, cyc
		return cyc
	elseif mode == 9 then
		return makeSpoofedInstance(g:int(1, 3))
	end
	local dict: { [any]: any } = {}
	for _ = 1, g:int(1, 4) do
		dict[g:pick(PAYLOAD_KEYS)] = if depth < 2 then drawAdversarial(g, depth + 1) else g:draw(REMOTE_GEN)
	end
	return dict
end

local function fmtArgs(args: { [number]: any, n: number }): string
	local parts = table.create(args.n)
	for i = 1, args.n do
		parts[i] = format.repr(args[i], 3)
	end
	return table.concat(parts, ", ")
end

local function invokeHandler(
	spec: RemoteFuzzSpec,
	player: any,
	args: { [number]: any, n: number },
	expectValid: boolean
)
	local co = coroutine.create(spec.handler)
	local ok, resOrErr = coroutine.resume(co, player, table.unpack(args, 1, args.n))
	if coroutine.status(co) == "suspended" and not spec.allowYield then
		coroutine.close(co)
		assert.fail(`fuzzRemote: handler yielded on payload ({fmtArgs(args)})`)
	end
	if not ok and (expectValid or not spec.allowError) then
		assert.fail(
			`fuzzRemote: handler threw on {if expectValid then "valid" else "adversarial"} payload ({fmtArgs(args)}): {format.errorText(
				resOrErr
			)}`
		)
	end
	if spec.checkState ~= nil then spec.checkState(player) end
end

local function executeTrial(spec: RemoteFuzzSpec, g: any)
	local player = if spec.makePlayer ~= nil
		then spec.makePlayer()
		else {
			ClassName = "Player",
			UserId = 1001,
			Name = "FuzzPlayer",
			DisplayName = "FuzzPlayer",
			AccountAge = 0,
			IsA = function(_s: any, cls: string): boolean return cls == "Player" or cls == "Instance" end,
		}
	local maxArgs = spec.maxArgs or 5
	if spec.validGen ~= nil and g:bool(0.25) then
		local val = g:draw(spec.validGen)
		if g:bool(0.5) and type(val) == "table" and util.doubleTag(val) == nil then
			local bad = util.copy(val)
			local keys = util.sortedKeys(bad)
			bad[if #keys > 0 then g:pick(keys) else 1] = drawAdversarial(g, 1)
			invokeHandler(spec, player, { [1] = bad, n = 1 }, false)
		else
			invokeHandler(spec, player, { [1] = val, n = 1 }, true)
		end
		return
	end
	local arity = g:int(1, 4)
	if arity == 1 then
		invokeHandler(spec, player, { n = 0 }, false)
	elseif arity == 2 then
		local k = g:int(2, math.max(2, maxArgs))
		local packed: { [number]: any, n: number } = { n = k }
		packed[k] = drawAdversarial(g, 0)
		invokeHandler(spec, player, packed, false)
	else
		local n = g:int(1, maxArgs)
		local packed: { [number]: any, n: number } = { n = n }
		for i = 1, n do
			packed[i] = drawAdversarial(g, 0)
		end
		invokeHandler(spec, player, packed, false)
	end
end

local function normalizeSpec(
	first: string | ((player: any, ...any) -> ...any) | RemoteFuzzSpec,
	second: (((player: any, ...any) -> ...any) | RemoteFuzzSpec)?,
	third: RemoteFuzzSpec?
): (string?, RemoteFuzzSpec)
	if type(first) == "string" then
		if type(second) == "function" then
			local base: RemoteFuzzSpec = if type(third) == "table" then table.clone(third) else {} :: any
			base.name, base.handler = first, second
			return first, base
		elseif type(second) == "table" then
			local base = table.clone(second)
			base.name = first
			return first, base
		end
		error("fuzzRemote: expected handler function or RemoteFuzzSpec table as second argument", util.outside())
	elseif type(first) == "function" then
		local base: RemoteFuzzSpec = if type(second) == "table"
			then table.clone(second :: RemoteFuzzSpec)
			else {} :: any
		base.handler = first
		return base.name, base
	elseif type(first) == "table" then
		local base = table.clone(first)
		return base.name, base
	end
	error("fuzzRemote: expected (name, handler, opts?) or (handler, opts?) or (spec)", util.outside())
end

local fuzz = {}
function fuzz.fuzzRemote(
	first: string | ((player: any, ...any) -> ...any) | RemoteFuzzSpec,
	second: (((player: any, ...any) -> ...any) | RemoteFuzzSpec)?,
	third: RemoteFuzzSpec?
)
	local name, spec = normalizeSpec(first, second, third)
	if type(spec.handler) ~= "function" then error("fuzzRemote: 'handler' must be a function", util.outside()) end
	local propOpts: any = { runs = spec.runs or 100, seed = spec.seed }
	if name ~= nil and not registry.inline() then
		local reg: any = if spec.target ~= nil then (prop :: any)[spec.target] else prop
		reg(name, function(g: any) executeTrial(spec, g) end, propOpts)
		return
	end
	local runOpts: any = if registry.currentOptions() ~= nil then table.clone(registry.currentOptions() :: any) else {}
	if spec.replay ~= nil then runOpts.replay = spec.replay end
	local label = name or "fuzzRemote"
	local res = prop.run(label, function(g: any) executeTrial(spec, g) end, propOpts, runOpts, false, label)
	if not res.ok then error((res :: any).report or res.message or "fuzzRemote failed", util.outside()) end
end

return fuzz

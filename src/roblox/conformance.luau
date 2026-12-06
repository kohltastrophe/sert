--!strict
-- Dual-target conformance harness (`sert.roblox.conformance`): registers paired portable `sert.env` and Studio runs.

local Env = require("../env")
local registry = require("../core/registry")
local util = require("../core/util")

export type ConformanceTarget = "roblox" | "client"
export type ContainerKind = "workspace" | "PlayerGui"
export type ConformanceOptions = typeof(table.freeze({} :: {
	target: ConformanceTarget?,
	container: ContainerKind?,
	env: Env.Options?,
	tags: { string }?,
	timeout: number?,
	skip: boolean?,
	focus: boolean?,
}))
export type ConformanceContext = {
	isRoblox: boolean,
	target: "portable" | ConformanceTarget,
	env: Env.Env?,
	game: any,
	workspace: any,
	Instance: any,
	task: any,
	Enum: any,
	Vector2: any,
	Vector3: any,
	CFrame: any,
	UDim: any,
	UDim2: any,
	Color3: any,
	Rect: any,
	NumberRange: any,
	TweenInfo: any,
	Font: any,
	ColorSequence: any,
	ColorSequenceKeypoint: any,
	NumberSequence: any,
	NumberSequenceKeypoint: any,
	BrickColor: any,
	RaycastParams: any,
	OverlapParams: any,
	SharedTable: any,
	getService: (name: string) -> any,
	step: (seconds: number?) -> (),
}
export type ConformanceFn = (root: Instance, ctx: ConformanceContext) -> ()
export type ConformanceApi = typeof(setmetatable(
	{} :: {
		skip: (name: string, fn: ConformanceFn, opts: ConformanceOptions?) -> (),
		focus: (name: string, fn: ConformanceFn, opts: ConformanceOptions?) -> (),
	},
	{} :: { __call: (self: any, name: string, fn: ConformanceFn, opts: ConformanceOptions?) -> () }
))

local ALLOWED_OPTS: { [string]: boolean } =
	{ target = true, container = true, env = true, tags = true, timeout = true, skip = true, focus = true }
local DT_NAMES = string.split(
	"Enum Vector2 Vector3 CFrame UDim UDim2 Color3 Rect NumberRange TweenInfo Font ColorSequence ColorSequenceKeypoint NumberSequence NumberSequenceKeypoint BrickColor RaycastParams OverlapParams SharedTable",
	" "
)

local function makeContext(target: "portable" | ConformanceTarget, env: any?): ConformanceContext
	local isRbx, e: any = env == nil, env
	local dm: any = if isRbx then game else e.game
	local ctx: any = {
		isRoblox = isRbx,
		target = if isRbx then target else "portable",
		env = e,
		game = dm,
		workspace = if isRbx then workspace else e.workspace,
		Instance = if isRbx then Instance else e.Instance,
		task = if isRbx then task else e.task,
		getService = if isRbx
			then function(n: string) return dm:GetService(n) end
			else function(n: string) return e:getService(n) end,
		step = if isRbx
			then function(s: number?) task.wait(s) end
			else function(s: number?) e:step(if s ~= nil then s else 1 / 60) end,
	}
	local src: any = if isRbx then Env.datatypes else e.datatypes
	for _, k in DT_NAMES do
		ctx[k] = src[k]
	end
	return ctx
end

local function createContainer(ctx: ConformanceContext, kind: ContainerKind, name: string): any
	local tag = `sert_Conformance_{string.sub(string.gsub(name, "[^%w_%-]", "_"), 1, 48)}`
	if kind ~= "PlayerGui" then
		local folder = ctx.Instance.new("Folder")
		folder.Name, folder.Parent = tag, ctx.workspace
		return folder
	end
	local guiHost: any = nil
	if ctx.env ~= nil then
		local lp = ctx.env.LocalPlayer
		guiHost = (if lp ~= nil then lp:FindFirstChildOfClass("PlayerGui") else ctx.env.playerGui)
			or ctx.getService("StarterGui")
	else
		local okP, plrs = pcall(ctx.getService, "Players")
		local lp = if okP and plrs ~= nil then plrs.LocalPlayer else nil
		guiHost = if lp ~= nil then lp:FindFirstChildOfClass("PlayerGui") else nil
		if guiHost == nil then
			local okS, sg = pcall(ctx.getService, "StarterGui")
			if okS then guiHost = sg end
		end
	end
	local sg = ctx.Instance.new("ScreenGui")
	sg.Name, sg.IgnoreGuiInset = tag, true
	if ctx.isRoblox then sg.ResetOnSpawn = false end
	sg.Parent = guiHost
	return sg
end

local function runCase(
	name: string,
	fn: ConformanceFn,
	target: "portable" | ConformanceTarget,
	kind: ContainerKind,
	env: any?
)
	local container: any = nil
	local ok, err = pcall(function()
		local ctx = makeContext(target, env)
		container = createContainer(ctx, kind, name)
		fn(container :: Instance, ctx)
	end)
	pcall(function()
		if container ~= nil then container:Destroy() end
	end)
	return ok, err
end

local function register(
	apiName: string,
	name: string,
	fn: ConformanceFn,
	opts: ConformanceOptions?,
	forced: ("skip" | "focus")?
)
	if type(name) ~= "string" or name == "" then
		error(`{apiName}: expected non-empty test name, got {util.typeof(name)}`, util.outside())
	end
	if type(fn) ~= "function" then error(`{apiName}: expected callback function as second argument`, util.outside()) end
	if opts ~= nil then
		if type(opts) ~= "table" then
			error(`{apiName}: options must be a table, got {util.typeof(opts)}`, util.outside())
		end
		for k in opts :: { [any]: any } do
			if not ALLOWED_OPTS[k] then error(`{apiName}: unknown option '{tostring(k)}'`, util.outside()) end
		end
	end
	local res: ConformanceOptions = opts or {}
	local studioTarget: ConformanceTarget = res.target or "roblox"
	if studioTarget ~= "roblox" and studioTarget ~= "client" then
		error(`{apiName}: target must be "roblox" or "client", got {tostring(studioTarget)}`, util.outside())
	end
	local kind: ContainerKind = res.container or "workspace"
	if kind ~= "workspace" and kind ~= "PlayerGui" then
		error(`{apiName}: container must be "workspace" or "PlayerGui", got {tostring(kind)}`, util.outside())
	end
	local regOpts: any = {
		tags = res.tags,
		timeout = res.timeout,
		skip = if forced == "skip" or res.skip == true then true else nil,
		focus = if forced == "focus" or res.focus == true then true else nil,
	}

	registry.api.test(`{name} [portable]`, function()
		local prevActive, prevDriver = registry.activeEnv(), registry.getYieldDriver()
		local envOpts: { [string]: any } = if res.env ~= nil then table.clone(res.env :: any) else {}
		if studioTarget == "client" then
			if envOpts.isClient == nil then envOpts.isClient = true end
			if envOpts.isServer == nil then envOpts.isServer = false end
		end
		local env = Env.new(envOpts :: any)
		registry.setActiveEnv(env)
		local ok, err = runCase(name, fn, "portable", kind, env)
		pcall(function() env:destroy() end)
		registry.setActiveEnv(prevActive)
		registry.setYieldDriver(prevDriver)
		if not ok then error(err, 0) end
	end, regOpts)

	local studioApi = if studioTarget == "client" then registry.api.test.client else registry.api.test.roblox
	studioApi(`{name} [{studioTarget}]`, function()
		local ok, err = runCase(name, fn, studioTarget, kind, nil)
		if not ok then error(err, 0) end
	end, regOpts)
end

local conformance = {}
conformance.api = (
	setmetatable({
		skip = function(n: string, f: ConformanceFn, o: ConformanceOptions?)
			register("sert.roblox.conformance.skip", n, f, o, "skip")
		end,
		focus = function(n: string, f: ConformanceFn, o: ConformanceOptions?)
			register("sert.roblox.conformance.focus", n, f, o, "focus")
		end,
	}, {
		__call = function(_s: any, n: string, f: ConformanceFn, o: ConformanceOptions?)
			register("sert.roblox.conformance", n, f, o, nil)
		end,
	}) :: any
) :: ConformanceApi

return conformance

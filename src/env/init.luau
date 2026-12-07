--!strict
--!nolint DeprecatedApi
-- Headless Roblox VM and DataModel sandbox (`sert.env`) for standalone Luau and `sert.sim` peers.

local Audio = require("./engine/audio")
local Datatypes = require("./engine/datatypes")
local Generated = require("./engine/generated")
local InputActions = require("./engine/input_actions")
local InstanceDouble = require("./engine/instance")
local Parallel = require("./engine/parallel")
local Replication = require("@self/replication")
local Scheduler = require("./engine/scheduler")
local ServiceRegistry = require("./engine/services")
local Signal = require("./engine/signal")
local registry = require("./core/registry")
local util = require("./core/util")

local output, nativeRequire, NIL_MODULE, IS_ROBLOX, doubleTag =
	registry.output, require, table.freeze({}), (game :: any) ~= nil, Datatypes.doubleTag
local DATATYPE_GLOBALS, customUtf8 = Datatypes.DATATYPE_GLOBALS, Datatypes.utf8
local FRAME_SIGNALS =
	string.split("PreRender RenderStepped PreAnimation Stepped PreSimulation PostSimulation Heartbeat", " ")
local ENV_EMPTY_FIELDS = string.split(
	"_layerCollectorList _heldUiButtons _loaded _loading _mountedByPath _tags _tagAddedSignals _tagRemovedSignals teleports badges groups friends bans kicks userNames",
	" "
)

local Env =
	{ _sharedG = registry.mutant._sharedG, hooks = { wait = registry.mutant.waitGuard } :: { wait: (() -> ())? } }

export type SignalBehavior = Signal.SignalBehavior
export type SettleOptions = { maxFrames: number?, dt: number? }
export type Kick = { player: any, userId: number, message: string, at: number }
export type Input = {
	press: (self: Input, keyCode: any) -> (),
	release: (self: Input, keyCode: any) -> (),
	move: (self: Input, position: any) -> (),
	click: (self: Input, target: any, button: any?) -> (),
	type: (self: Input, text: string) -> (),
}
export type Host = {
	clock: (() -> number)?,
	unixTime: (() -> number)?,
	spawn: ((fnOrThread: any, ...any) -> thread)?,
	defer: ((fnOrThread: any, ...any) -> thread)?,
	deferSignal: ((fn: (...any) -> (), ...any) -> ())?,
	delay: ((seconds: number?, fnOrThread: any, ...any) -> thread)?,
	wait: ((seconds: number?) -> number)?,
	cancel: ((thread: thread) -> ())?,
	bindClose: ((fn: () -> ()) -> ())?,
}
export type Options = {
	isServer: boolean?,
	isClient: boolean?,
	isStudio: boolean?,
	strict: boolean?,
	strictRemotes: boolean?,
	signalBehavior: SignalBehavior?,
	viewport: any?,
	creatorId: number?,
	creatorType: any?,
	placeId: number?,
	gameId: number?,
	jobId: string?,
	frameRate: number?,
	datatypes: any?,
	host: Host?,
	peerBridge: any?,
	remoteHandler: ((inst: any, method: string, ...any) -> ...any)?,
	localPlayer: (number | string | { UserId: number?, Name: string?, DisplayName: string?, AccountAge: number? })?,
	teleportData: any?,
}
type PeerOptions = Options & { world: any?, server: any?, client: any? }
type DatatypeFields = {
	Random: any,
	Ray: any,
	Color3: any,
	BrickColor: any,
	UDim: any,
	UDim2: any,
	Vector2: any,
	Vector3: any,
	Vector2int16: any,
	Vector3int16: any,
	CFrame: any,
	Rect: any,
	Region3: any,
	Axes: any,
	Faces: any,
	NumberRange: any,
	ColorSequence: any,
	ColorSequenceKeypoint: any,
	NumberSequence: any,
	NumberSequenceKeypoint: any,
	Font: any,
	TweenInfo: any,
	FloatCurveKey: any,
	Enum: any,
	CatalogSearchParams: any,
	RaycastParams: any,
	OverlapParams: any,
	SharedTable: any,
	PhysicalProperties: any,
	PathWaypoint: any,
	DateTime: any,
}
export type Env = DatatypeFields & {
	world: any,
	server: any,
	client: any,
	isServer: boolean,
	isClient: boolean,
	isStudio: boolean,
	strict: boolean,
	strictRemotes: boolean,
	signalBehavior: SignalBehavior,
	now: number,
	frameRate: number,
	viewport: any,
	datatypes: any,
	game: any,
	workspace: any,
	Workspace: any,
	camera: any,
	Players: any,
	LocalPlayer: any,
	localPlayer: any,
	playerGui: any,
	PlayerGui: any,
	services: { [string]: any },
	Instance: any,
	task: any,
	typeof: (value: any) -> string,
	type: (value: any) -> string,
	globals: { [string]: any },
	shared: { [any]: any },
	_G: { [any]: any },
	teleports: { any },
	badges: { [number]: { [number]: boolean } },
	groups: { [number]: any },
	friends: { [number]: { [number]: boolean } },
	bans: { [number]: any },
	kicks: { Kick },
	userNames: { [number]: string },
	marketplace: any,
	textFilter: ((text: string, fromUserId: number) -> string)?,
	httpHandler: ((request: any) -> any)?,
	peerBridge: any?,
	remoteHandler: ((inst: any, method: string, ...any) -> ...any)?,
	step: (self: Env, dt: number?) -> number,
	advance: (self: Env, seconds: number) -> number,
	frames: (self: Env, count: number, dt: number?) -> number,
	settle: (self: Env, opts: SettleOptions?) -> number,
	flush: (self: Env) -> (),
	signal: (self: Env) -> any,
	input: (self: Env) -> Input,
	getService: (selfOrName: any, maybeName: string?) -> any,
	setAbsolute: (self: Env, gui: any, size: any?, position: any?) -> (),
	setViewport: (self: Env, size: any) -> (),
	triggerPrompt: (self: Env, prompt: any, player: any?, holdDuration: number?) -> (boolean, string?),
	createInstance: ((self: Env, className: string, parent: any?, bypassAbstract: boolean?) -> any)
		& ((className: string, parent: any?, bypassAbstract: boolean?) -> any),
	addPlayer: (self: Env, userIdOrSpec: any, name: string?) -> any,
	removePlayer: (self: Env, userIdOrPlayer: any) -> (),
	setBadge: (self: Env, userId: number, badgeId: number, owned: boolean?) -> (),
	setGamePass: (self: Env, userId: number, passId: number, owned: boolean?) -> (),
	setProductInfo: (self: Env, id: number, info: { [string]: any }?) -> (),
	setGroupRank: (self: Env, userId: number, groupId: number, rank: number, role: string?) -> (),
	onHttp: (self: Env, handler: ((request: any) -> any)?) -> (),
	onTextFilter: (self: Env, fn: ((text: string, fromUserId: number) -> string)?) -> (),
	require: (self: Env, target: any, callerScript: any?) -> any,
	find: (self: Env, path: string, root: any?) -> any?,
	bindCompat: (self: Env, target: { [string]: any }) -> { [string]: any },
	mockModule: (self: Env, target: any, valueOrFactory: any) -> any,
	overrideModule: (self: Env, target: any, valueOrFactory: any) -> any,
	mount: (self: Env, stage: any, parent: any?) -> any,
	bind: <F>(self: Env, fn: F) -> F,
	run: (self: Env, fn: (...any) -> ...any, ...any) -> ...any,
	destroy: (self: Env) -> (),
	shutdown: (self: Env) -> (),
}
export type EnvNamespace = DatatypeFields & {
	new: (options: Options?) -> Env,
	active: () -> Env?,
	getService: (selfOrName: any, maybeName: string?) -> any,
	installGlobals: (target: { [string]: any }?) -> { [string]: any },
	datatypes: { [string]: any },
	hooks: { wait: (() -> ())? },
	isRoblox: boolean,
	game: any,
	workspace: any,
	services: { [string]: any },
	Instance: any,
	task: any,
	typeof: (value: any) -> string,
	type: (value: any) -> string,
}

local hostEnv: { [string]: any } = if getfenv ~= nil then (getfenv :: any)(0) else {}
local ROBLOX_DATATYPES: { [string]: any }, FALLBACK_BASE_ENV: { [string]: any } = {}, {}
if IS_ROBLOX then
	ROBLOX_DATATYPES.Enum, ROBLOX_DATATYPES.DateTime = hostEnv.Enum, hostEnv.DateTime
	for _, k in DATATYPE_GLOBALS do
		ROBLOX_DATATYPES[k] = hostEnv[k]
	end
end
for _, k in
	string.split(
		"_VERSION assert bit32 buffer coroutine debug error gcinfo getmetatable ipairs loadstring math newproxy next pairs pcall print rawequal rawget rawlen rawset select setfenv setmetatable string table tonumber tostring unpack utf8 vector xpcall",
		" "
	)
do
	FALLBACK_BASE_ENV[k] = hostEnv[k]
end

local function resumeChecked(th: thread, ...: any)
	local ok, err = coroutine.resume(th, ...)
	if not ok then error(err, 0) end
end

local function forEachGuiRoot(env: any, visit: (any) -> ())
	visit(env.playerGui)
	if env._services ~= nil then visit(env._services.CoreGui) end
	if env.Players ~= nil then
		for _, plr in env.Players:GetPlayers() do
			visit(plr:FindFirstChild("PlayerGui"))
		end
	end
	for _, lc in env._layerCollectorList do
		visit(lc)
	end
end

local function clippedRect(gui: any): (number?, number?, number?, number?)
	local pos, size = gui.AbsolutePosition, gui.AbsoluteSize
	if pos == nil or size == nil then return nil, nil, nil, nil end
	local x0, y0, x1, y1, anc = pos.X, pos.Y, pos.X + size.X, pos.Y + size.Y, gui.Parent
	while anc ~= nil and not anc:IsA("LayerCollector") do
		if anc:IsA("GuiObject") and (anc.ClipsDescendants == true or anc:IsA("ScrollingFrame")) then
			local ap, as = anc.AbsolutePosition, anc.AbsoluteSize
			if ap == nil or as == nil then return nil, nil, nil, nil end
			x0, y0, x1, y1 =
				math.max(x0, ap.X), math.max(y0, ap.Y), math.min(x1, ap.X + as.X), math.min(y1, ap.Y + as.Y)
		end
		anc = anc.Parent
	end
	if x1 <= x0 or y1 <= y0 then return nil, nil, nil, nil end
	return x0, y0, x1, y1
end

local function guiVisible(gui: any): boolean
	local cur = gui
	while cur ~= nil do
		if (cur:IsA("GuiObject") and cur.Visible == false) or (cur:IsA("LayerCollector") and cur.Enabled == false) then
			return false
		end
		cur = cur.Parent
	end
	return true
end

local function guiAbove(Enum: any, a: any, b: any): boolean
	if a.layer ~= b.layer then
		local ad = if a.layer ~= nil and a.layer:IsA("ScreenGui") then a.layer.DisplayOrder or 0 else 0
		local bd = if b.layer ~= nil and b.layer:IsA("ScreenGui") then b.layer.DisplayOrder or 0 else 0
		return if ad ~= bd then ad > bd else a.order > b.order
	end
	if a.layer == nil or a.layer.ZIndexBehavior ~= Enum.ZIndexBehavior.Sibling then
		local az, bz = a.gui.ZIndex or 1, b.gui.ZIndex or 1
		return if az ~= bz then az > bz else a.order > b.order
	end
	for i = 1, math.min(#a.chain, #b.chain) do
		if a.chain[i] ~= b.chain[i] then
			local xz, yz = a.chain[i].ZIndex or 1, b.chain[i].ZIndex or 1
			return if xz ~= yz then xz > yz else a.order > b.order
		end
	end
	return #a.chain > #b.chain
end

local function hitGui(env: any, Enum: any, pt: any): any
	InstanceDouble.flushLayouts(env)
	local root = if env.LocalPlayer ~= nil then env.LocalPlayer:FindFirstChild("PlayerGui") else env.playerGui
	if root == nil then return nil end
	local best: any = nil
	for order, inst in root:GetDescendants() do
		if (inst:IsA("GuiButton") or inst:IsA("TextBox")) and inst.Interactable ~= false and guiVisible(inst) then
			local x0, y0, x1, y1 = clippedRect(inst)
			if
				x0 ~= nil
				and pt.X >= x0
				and pt.Y >= (y0 :: number)
				and pt.X < (x1 :: number)
				and pt.Y < (y1 :: number)
			then
				local chain, cur = {}, inst
				while cur ~= nil and not cur:IsA("LayerCollector") do
					table.insert(chain, 1, cur)
					cur = cur.Parent
				end
				local cand = { gui = inst, order = order, chain = chain, layer = cur }
				if best == nil or guiAbove(Enum, cand, best) then best = cand end
			end
		end
	end
	return if best ~= nil then best.gui else nil
end

local function buildInput(env: any, ctx: any): any
	local Enum, dt, uis, state = ctx.Enum, ctx.dt, ctx.getService("UserInputService"), ctx.inputState
	local function makeIO(uType: any, kCode: any, iState: any, delta: any?): any
		local io = ctx.createInstance("InputObject", nil, true)
		local p = io._props
		io.Name, p.UserInputType, p.KeyCode, p.UserInputState = "InputObject", uType, kCode, iState
		p.Position, p.Delta = dt.Vector3.new(state.mouse.X, state.mouse.Y, 0), delta or dt.Vector3.new(0, 0, 0)
		return io
	end
	local function setLast(t: any)
		if state.lastType ~= t then
			state.lastType = t
			uis.LastInputTypeChanged:Fire(t)
		end
	end
	local function toggle(isBtn: boolean, down: boolean, code: any, gp: boolean): any
		local list, prop = if isBtn then state.buttons else state.keys, if isBtn then "UserInputType" else "KeyCode"
		local uType = if isBtn then code else Enum.UserInputType.Keyboard
		local kCode = if isBtn then Enum.KeyCode.Unknown else code
		if down then
			if not isBtn then
				for _, h in list do
					if h.KeyCode == code then return nil end
				end
			end
			local io = makeIO(uType, kCode, Enum.UserInputState.Begin)
			table.insert(list, io)
			setLast(uType)
			uis.InputBegan:Fire(io, gp)
			return io
		end
		for i, h in list do
			if h[prop] == code then
				table.remove(list, i)
				h._props.UserInputState = Enum.UserInputState.End
				uis.InputEnded:Fire(h, gp)
				return h
			end
		end
		if isBtn then uis.InputEnded:Fire(makeIO(uType, kCode, Enum.UserInputState.End), gp) end
		return nil
	end
	local function isMouse(c: any): boolean return ctx.typeof(c) == "EnumItem" and c.EnumType == Enum.UserInputType end
	local driver: any = {}
	function driver.press(_s: any, code: any)
		local btn = isMouse(code)
		if toggle(btn, true, code, not btn and env._focusedBox ~= nil) == nil then return end
		InputActions.evaluate(env)
		if not btn and env._focusedBox ~= nil and (code == Enum.KeyCode.Return or code == Enum.KeyCode.KeypadEnter) then
			env._focusedBox:ReleaseFocus(true)
		end
	end
	function driver.release(_s: any, code: any)
		local btn = isMouse(code)
		if toggle(btn, false, code, not btn and env._focusedBox ~= nil) ~= nil or btn then
			InputActions.evaluate(env)
		end
	end
	function driver.move(_s: any, pos: any)
		local d = pos - state.mouse
		state.delta, state.mouse = d, pos
		setLast(Enum.UserInputType.MouseMovement)
		local io = makeIO(
			Enum.UserInputType.MouseMovement,
			Enum.KeyCode.Unknown,
			Enum.UserInputState.Change,
			dt.Vector3.new(d.X, d.Y, 0)
		)
		uis.InputChanged:Fire(io, false)
		InputActions.evaluate(env)
	end
	function driver.click(self: any, target: any, button: any?)
		InstanceDouble.flushLayouts(env)
		local mouseBtn, gui: any = button or Enum.UserInputType.MouseButton1, nil
		if ctx.typeof(target) == "Instance" then
			if not guiVisible(target) then error(`env:input():click: {target:GetFullName()} is not visible`, 2) end
			if target.Interactable == false then
				error(`env:input():click: {target:GetFullName()} is not interactable`, 2)
			end
			local pos, size = target.AbsolutePosition, target.AbsoluteSize
			if pos ~= nil and size ~= nil then
				local x0, y0, x1, y1 = clippedRect(target)
				driver.move(
					self,
					if x0 == nil
						then pos + size / 2
						else dt.Vector2.new((x0 + (x1 :: number)) / 2, ((y0 :: number) + (y1 :: number)) / 2)
				)
				if x0 ~= nil then gui = target end
			else
				gui = target
			end
		elseif target ~= nil then
			driver.move(self, target)
			gui = hitGui(env, Enum, target)
		end
		local onGui, x, y, suffix =
			gui ~= nil, state.mouse.X, state.mouse.Y, if mouseBtn == Enum.UserInputType.MouseButton2 then "2" else "1"
		local io, isBtn = toggle(true, true, mouseBtn, onGui), gui ~= nil and gui:IsA("GuiButton")
		if isBtn then env._heldUiButtons[gui] = true end
		InputActions.evaluate(env)
		if isBtn then gui[`MouseButton{suffix}Down`]:Fire(x, y) end
		toggle(true, false, mouseBtn, onGui)
		if isBtn then env._heldUiButtons[gui] = nil end
		InputActions.evaluate(env)
		if isBtn then
			gui[`MouseButton{suffix}Up`]:Fire(x, y)
			gui[`MouseButton{suffix}Click`]:Fire()
			if suffix == "1" then gui.Activated:Fire(io, 1) end
		elseif gui ~= nil and gui:IsA("TextBox") then
			if gui.ClearTextOnFocus ~= false and env._focusedBox ~= gui then gui.Text = "" end
			gui:CaptureFocus()
		elseif env._focusedBox ~= nil then
			env._focusedBox:ReleaseFocus(false)
		end
	end
	function driver.type(_s: any, text: string)
		local box = env._focusedBox
		if box == nil then error("env:input():type: no TextBox is focused (click one or call CaptureFocus)", 2) end
		box.Text = (box.Text or "") .. text
	end
	return table.freeze(driver)
end

local function resolveTarget(env: any, ctx: any, path: string, callerScript: any?, createMissing: boolean?): any?
	if callerScript ~= nil then
		local rel: string?, cur: any = nil, nil
		if string.sub(path, 1, 6) == "@self/" then
			rel, cur = string.sub(path, 7), callerScript
		elseif string.sub(path, 1, 2) == "./" or string.sub(path, 1, 3) == "../" then
			rel, cur = path, rawget(callerScript, "_parent")
		end
		if rel ~= nil then
			for seg in string.gmatch(rel, "[^/]+") do
				if cur == nil then break end
				if seg ~= "." then cur = if seg == ".." then rawget(cur, "_parent") else cur:FindFirstChild(seg) end
			end
			assert(cur ~= nil, `env:require: could not resolve "{path}" from {callerScript:GetFullName()}`)
			return cur
		end
	end
	if not createMissing and env._mountedByPath[path] ~= nil then return env._mountedByPath[path] end
	local segs: { string } = {}
	for seg in string.gmatch(string.gsub(path, "^@?[Gg]ame[./]", ""), "[^/.]+") do
		table.insert(segs, seg)
	end
	local cur: any = env.game
	for i, seg in segs do
		if cur == nil then return nil end
		if i == 1 and env:_hasService(seg) then
			cur = ctx.getService(seg)
		else
			local nxt = cur:FindFirstChild(seg)
			if nxt == nil and createMissing then
				nxt = ctx.createInstance(if i == #segs then "ModuleScript" else "Folder", nil, true)
				nxt.Name, nxt.Parent = seg, cur
			end
			cur = nxt
		end
	end
	return if cur ~= env.game then cur else nil
end

local function runFactory(env: any, ctx: any, key: any, factory: any, scriptInst: any, label: string): any
	local cached = env._loaded[key]
	if cached ~= nil then return if cached == NIL_MODULE then nil else cached end
	assert(not env._loading[key], `env:require: cyclic require on {label}`)
	env._loading[key] = true
	local childEnv = setmetatable({
		script = scriptInst,
		require = function(reqTarget: any): any return env:require(reqTarget, scriptInst) end,
	}, { __index = env.globals, __newindex = ctx.globalTable })
	local nParams, isVar = debug.info(factory :: (...any) -> ...any, "a")
	local results: { [number]: any, n: number }
	if (nParams ~= nil and nParams >= 1) or isVar then
		results = table.pack(pcall(factory, childEnv))
	else
		if setfenv ~= nil then (setfenv :: any)(factory, childEnv) end
		results = table.pack(pcall(factory))
	end
	env._loading[key] = nil
	if not results[1] then error(results[2], 0) end
	if results.n ~= 2 then error(`env:require: {label} did not return exactly one value`, 0) end
	env._loaded[key] = if results[2] == nil then NIL_MODULE else results[2]
	return results[2]
end

local function installLoader(env: any, ctx: any)
	function env.require(_s: any, target: any, callerScript: any?): any
		if type(target) == "string" then target = resolveTarget(env, ctx, target, callerScript, false) or target end
		if type(target) == "function" then
			return runFactory(
				env,
				ctx,
				target,
				target,
				ctx.createInstance("ModuleScript", nil, true),
				"module function"
			)
		end
		if type(target) ~= "table" then return (nativeRequire :: any)(target) end
		if rawget(target, "_isInstance") ~= true then return target end
		local cached = env._loaded[target]
		if cached ~= nil then return if cached == NIL_MODULE then nil else cached end
		local factory: any, loader: any = rawget(target, "_factory"), rawget(target, "_loader")
		if factory == nil and type(loader) == "function" then
			factory = (loader :: () -> any)()
			rawset(target, "_factory", factory)
		end
		if type(factory) == "string" then
			error(`env:require: ModuleScript {target:GetFullName()} failed to load: {factory}`, 0)
		end
		assert(type(factory) == "function", `env:require: ModuleScript {target:GetFullName()} has no staged factory`)
		return runFactory(env, ctx, target, factory, target, `ModuleScript {target:GetFullName()}`)
	end
	function env.find(_s: any, path: string, root: any?): any?
		if path == "" then return nil end
		local clean = string.gsub(path, "^@?[Gg]ame[./]", "")
		if clean == "" then return nil end
		local sep = if string.find(clean, "/", 1, true) ~= nil then "[^/]+" else "[^.]+"
		local cur: any = if root ~= nil then root else env.game
		for seg in string.gmatch(clean, sep) do
			if cur == nil then return nil end
			if cur == env.game and env:_hasService(seg) then
				cur = ctx.getService(seg)
			else
				cur = cur:FindFirstChild(seg)
			end
		end
		return if cur ~= env.game then cur else nil
	end
	function env.bindCompat(_s: any, target: { [string]: any }): { [string]: any }
		if not IS_ROBLOX then
			Datatypes.installGlobals(target)
		else
			for k, v in env.datatypes do
				target[k] = v
			end
			target.typeof = Datatypes.typeof
		end
		target.Instance = setmetatable({}, {
			__index = function(_self: any, key: any): any
				local active: any = registry.activeEnv() or env
				return active.Instance[key]
			end,
		})
		local servicesTbl = if type(target.services) == "table" then target.services else {}
		target.services = servicesTbl
		setmetatable(servicesTbl, {
			__index = function(_self: any, name: string): any
				local active: any = registry.activeEnv() or env
				return active:getService(name)
			end,
		})
		return target
	end
	function env.mockModule(_s: any, target: any, valueOrFactory: any): any
		local inst = if type(target) == "string" then resolveTarget(env, ctx, target, nil, true) else target
		assert(
			type(inst) == "table" and rawget(inst, "_isInstance") == true,
			"env:mockModule: expected a ModuleScript Instance or path"
		)
		env._loaded[inst], env._loading[inst] = nil, nil
		if type(valueOrFactory) == "function" then
			rawset(inst, "_factory", valueOrFactory)
		else
			rawset(inst, "_factory", function() return valueOrFactory end)
			env._loaded[inst] = if valueOrFactory == nil then NIL_MODULE else valueOrFactory
		end
		return inst
	end
	env.overrideModule = env.mockModule
	function env.mount(_s: any, stage: any, parent: any?): any
		local files: { [string]: any }, rootSpec = stage.files or {}, stage.root or stage
		local function buildNode(node: any, intoParent: any?, overrideName: string?, prefix: string?): any
			local cls, name = node.className or "Folder", overrideName or node.name or node.className or "Folder"
			local mountPath, inst: any = if prefix ~= nil and prefix ~= "" then `{prefix}/{name}` else name, nil
			if intoParent == env.game and (cls == "DataModel" or env:_hasService(name)) then
				inst = if cls == "DataModel" then env.game else ctx.getService(name)
			else
				for _, ch in (if intoParent ~= nil then rawget(intoParent, "_children") else nil) or {} do
					if ch._props.Name == name and ch._props.ClassName == cls then
						inst = ch
						break
					end
				end
				if inst == nil then
					inst = ctx.createInstance(cls, nil, true)
					inst.Name = name
					if intoParent ~= nil then inst.Parent = intoParent end
				end
			end
			rawset(inst, "_mountPath", mountPath)
			env._mountedByPath[mountPath] = inst
			if node.value ~= nil then inst.Value = node.value end
			if type(node.props) == "table" then
				for _, k in util.sortedKeys(node.props) do
					if k == "Tags" and type(node.props[k]) == "table" then
						for _, tag in node.props[k] do
							inst:AddTag(tag)
						end
					else
						inst[k] = node.props[k]
					end
				end
			end
			if type(node.attributes) == "table" then
				for _, k in util.sortedKeys(node.attributes) do
					inst:SetAttribute(k, node.attributes[k])
				end
			end
			if type(node.factory) == "function" then rawset(inst, "_factory", node.factory) end
			local ldr = if type(node.loader) == "function"
				then node.loader
				elseif node.file ~= nil then files[node.file]
				else nil
			if ldr ~= nil then rawset(inst, "_loader", ldr) end
			if node.children ~= nil then
				for _, cn in util.sortedKeys(node.children) do
					buildNode(node.children[cn], inst, cn, mountPath)
				end
			end
			return inst
		end
		if rootSpec.className == "DataModel" and parent ~= nil and parent ~= env.game then
			error(`env:mount: a place project (DataModel root) mounts into env.game, not {parent:GetFullName()}`, 2)
		end
		local targetParent = if rootSpec.className == "DataModel" then env.game else (parent or ctx.replicatedStorage)
		return buildNode(rootSpec, targetParent, rootSpec.name, "")
	end
end

local function mergeDatatypes(injected: any): any
	if injected == Datatypes or (injected == nil and not IS_ROBLOX) then
		return setmetatable(
			{ _isDefault = true, typeof = Datatypes.typeof, type = Datatypes.type },
			{ __index = Datatypes }
		)
	end
	local hasInj = injected ~= nil
	local iTo: any, iTy: any = if hasInj then injected.typeof else nil, if hasInj then injected.type else nil
	local tOf: (any) -> string = if type(iTo) == "function"
			and iTo ~= Datatypes.typeof
			and iTo ~= typeof
		then function(v: any): string return doubleTag(v) or (iTo :: (any) -> string)(v) end
		else Datatypes.typeof
	local tFn: (any) -> string = if type(iTy) == "function"
			and iTy ~= Datatypes.type
			and iTy ~= type
		then function(v: any): string return if doubleTag(v) ~= nil then "userdata" else (iTy :: (any) -> string)(v) end
		else Datatypes.type
	return setmetatable({
		_injectedEnum = (hasInj and injected.Enum ~= nil and injected.makeEnum == nil) or IS_ROBLOX,
		typeof = tOf,
		type = tFn,
	}, {
		__index = function(_: any, k: any): any
			if hasInj and injected[k] ~= nil then return injected[k] end
			return if IS_ROBLOX and ROBLOX_DATATYPES[k] ~= nil then ROBLOX_DATATYPES[k] else Datatypes[k]
		end,
	})
end

local function outsideHost(given: Host?, world: any, peer: any): Host?
	if given == nil then return nil end
	assert(world == nil and peer == nil, "sert.env: host is for standalone envs (no world, server or client)")
	assert(type(given.clock) == "function", "sert.env: host.clock must be a function")
	local host: any = table.clone(given :: any)
	local function runNow(fnOrThread: any, ...: any): thread
		local th = if type(fnOrThread) == "thread" then fnOrThread else coroutine.create(fnOrThread)
		resumeChecked(th, ...)
		return th
	end
	host.spawn, host.defer = host.spawn or runNow, host.defer or runNow
	return host
end

local function setOwned(map: { [number]: { [any]: boolean? } }, uid: number, id: any, owned: boolean?)
	map[uid] = map[uid] or {}
	map[uid][id] = if owned == false then nil else true
end

local function attachEnvHelpers(env: any, ctx: any)
	env.setBadge = function(_s: any, u: number, id: number, o: boolean?) setOwned(env.badges, u, id, o) end
	env.setGamePass = function(_s: any, u: number, id: number, o: boolean?)
		setOwned(env.marketplace.gamePasses, u, id, o)
	end
	env.setProductInfo = function(_s: any, id: number, info: { [string]: any }?) env.marketplace.products[id] = info end
	env.onHttp = function(_s: any, h: ((any) -> any)?) env.httpHandler = h end
	env.onTextFilter = function(_s: any, fn: ((string, number) -> string)?) env.textFilter = fn end
	env.setAbsolute = function(_s: any, gui: any, size: any?, pos: any?) InstanceDouble.setAbsolute(gui, size, pos) end
	function env.setGroupRank(_s: any, uid: number, gid: number, rank: number, role: string?)
		local g = env.groups[gid] or { ranks = {}, roles = {} }
		env.groups[gid], g.ranks, g.roles = g, g.ranks or {}, g.roles or {}
		g.ranks[uid], g.roles[uid] = if rank > 0 then rank else nil, if rank > 0 then role else nil
	end
	function env.setViewport(self: any, size: any)
		assert(ctx.typeof(size) == "Vector2", "env:setViewport: size must be a Vector2")
		self.viewport, self._viewport = size, size
		if self.camera ~= nil then
			rawset(self.camera, "_viewportSet", true)
			self.camera._props.ViewportSize = size
		end
		local seen: { [any]: boolean } = {}
		local function update(c: any)
			if c == nil or seen[c] or rawget(c, "_destroyed") == true then return end
			seen[c] = true
			if rawget(c, "_pinnedSize") == nil then c._props.AbsoluteSize = size end
			InstanceDouble.relayout(c)
			for _, d in c:GetDescendants() do
				if d:IsA("LayerCollector") or d:IsA("BasePlayerGui") then update(d) end
			end
		end
		forEachGuiRoot(self, update)
		if self.game ~= nil then
			for _, d in self.game:GetDescendants() do
				if d:IsA("LayerCollector") or d:IsA("BasePlayerGui") then update(d) end
			end
		end
	end
	function env.triggerPrompt(self: any, prompt: any, player: any?, holdDuration: number?): (boolean, string?)
		if type(prompt) ~= "table" or not prompt:IsA("ProximityPrompt") then
			error("env:triggerPrompt: expected a ProximityPrompt Instance", 2)
		end
		if prompt.Enabled == false then return false, "disabled" end
		local p = player
			or self.localPlayer
			or self.LocalPlayer
			or (if self.services.Players then self.services.Players.LocalPlayer else nil)
			or (if self.Players then self.Players:GetPlayers()[1] else nil)
			or ctx.createInstance("Player", nil, true)
		local char, parent = p.Character, prompt.Parent
		local rp = if char ~= nil then (char.PrimaryPart or char:FindFirstChild("HumanoidRootPart")) else nil
		if rp ~= nil and rp:IsA("BasePart") and parent ~= nil then
			local pPos: any = if parent:IsA("BasePart")
				then parent.Position
				elseif parent:IsA("Attachment") then (parent._props.WorldPosition or (if parent.Parent ~= nil
						and parent.Parent:IsA("BasePart")
					then parent.Parent.Position + parent.Position
					else parent.Position))
				elseif parent:IsA("Model") then parent:GetPivot().Position
				else nil
			if pPos ~= nil and (rp.Position - pPos).Magnitude > (prompt.MaxActivationDistance or 10) then
				return false, "out_of_range"
			end
		end
		local pps, reqHold = ctx.getService("ProximityPromptService"), prompt.HoldDuration or 0
		if reqHold > 0 then
			local actual = if holdDuration ~= nil then holdDuration else reqHold
			prompt.PromptButtonHoldBegan:Fire(p)
			pps.PromptButtonHoldBegan:Fire(prompt, p)
			local stepAmt = math.min(actual, reqHold)
			if stepAmt > 0 then self:advance(stepAmt) end
			prompt.PromptButtonHoldEnded:Fire(p)
			pps.PromptButtonHoldEnded:Fire(prompt, p)
			if actual < reqHold then return false, "hold_too_short" end
		end
		prompt.Triggered:Fire(p)
		pps.PromptTriggered:Fire(prompt, p)
		return true, nil
	end
	local inputDriver: any = nil
	function env.input(): any
		inputDriver = inputDriver or buildInput(env, ctx)
		return inputDriver
	end
end

local function mountCoreServices(
	env: any,
	ctx: any,
	gProps: { [string]: any },
	sched: any,
	outside: boolean,
	envOwner: any
)
	local services, builders, gameInst, createInstance, serviceConns: { any } =
		ctx.services, ctx.serviceBuilders, ctx.gameInst, ctx.createInstance, ctx.serviceConnections
	local ws = ServiceRegistry.eager.Workspace(env, ctx)
	ws._props.DistributedGameTime = 0
	ctx.workspaceInst, ctx.cameraInst, ctx.terrainInst = ws, ws._props.CurrentCamera, ws._props.Terrain
	ctx.cameraInst._props.ViewportSize = env.viewport
	if env._viewport ~= nil then rawset(ctx.cameraInst, "_viewportSet", true) end
	env.camera, services.Workspace, env.workspace, env.Workspace = ctx.cameraInst, ws, ws, ws
	for _, name in { "ReplicatedStorage", "CoreGui", "ProximityPromptService" } do
		local svc = createInstance(name, gameInst, true)
		rawset(svc, "_isService", true)
		svc.Name, services[name] = name, svc
		if name == "CoreGui" then svc._props.AbsoluteSize = env.viewport end
	end
	ctx.replicatedStorage = services.ReplicatedStorage
	local rs = ServiceRegistry.eager.RunService(env, ctx)
	services.RunService, ctx.runService = rs, rs
	gProps.Workspace, gProps.workspace, gProps.RunService, gProps.PlaceVersion = ws, ws, rs, 0
	local players = ServiceRegistry.eager.Players(env, ctx)
	services.Players, ctx.playersInst, env.Players, env.localPlayer = players, players, players, env.LocalPlayer
	env.playerGui = if env.LocalPlayer ~= nil
		then env.LocalPlayer:FindFirstChild("PlayerGui")
		else createInstance("PlayerGui", nil, true)
	if env.LocalPlayer == nil then
		env.playerGui.Name, env.playerGui._props.AbsoluteSize = "PlayerGui", env.viewport
	end
	env.PlayerGui = env.playerGui
	for name, builder in ServiceRegistry.lazy do
		builders[name] = function(): any return builder(env, ctx, name) end
	end
	env._hasService = function(_s: any, name: string): boolean return services[name] ~= nil or builders[name] ~= nil end
	local function getService(_s: any, name: string): any
		local found = rawget(services, name)
		if found ~= nil then return found end
		if builders[name] ~= nil then
			local b = builders[name]()
			rawset(services, name, b)
			return b
		end
		if ctx.isStrict or type(name) ~= "string" or not Generated.isService(name) then
			error(`'{tostring(name)}' is not a valid Service name`, 2)
		end
		local dyn = createInstance(name, gameInst, true)
		rawset(dyn, "_isService", true)
		dyn.Name = name
		rawset(services, name, dyn)
		return dyn
	end
	ctx.getService = function(name: string): any return getService(gameInst, name) end
	env.getService = function(a: any, b: any?): any return getService(gameInst, if a == env then b else a) end
	env.services = setmetatable({}, {
		__index = function(_: any, name: any): any
			return if rawget(services, name) ~= nil
				then rawget(services, name)
				elseif type(name) == "string" and (builders[name] ~= nil or Generated.isService(name)) then getService(
					gameInst,
					name
				)
				else nil
		end,
		__newindex = function(_: any, name: any, val: any) rawset(services, name, val) end,
	})
	local closeCallbacks: { () -> () } = {}
	gProps._closeCallbacks = closeCallbacks
	local function disconnectConns()
		for _, c in table.clone(serviceConns) do
			local dc: any = if c ~= nil then c.Disconnect else nil
			if type(dc) == "function" then (dc :: (any) -> ())(c) end
		end
		table.clear(serviceConns)
	end
	local function runClose()
		disconnectConns()
		for _, fn in table.clone(closeCallbacks) do
			fn()
		end
	end
	function env.destroy()
		if rawget(env, "_destroyed") then return end
		rawset(env, "_destroyed", true)
		if registry.activeEnv() == env then
			registry.setActiveEnv(nil)
			local clearDriver: (() -> ())? = rawget(env, "_clearYieldDriver")
			if clearDriver ~= nil then clearDriver() end
		end
		disconnectConns()
		if sched ~= nil then sched:crash(envOwner) end
	end
	function env.shutdown(self: any)
		if rawget(env, "_destroyed") then return end
		local srvShutdown: any = if ctx.isServer and ctx.server ~= nil then ctx.server.shutdown else nil
		if type(srvShutdown) == "function" then
			local fn: (any) -> () = srvShutdown
			self:destroy()
			return fn(ctx.server)
		end
		runClose()
		self:destroy()
		local cliLeave: any = if ctx.client ~= nil then ctx.client.leave else nil
		if type(cliLeave) == "function" then
			local fn: (any) -> () = cliLeave
			fn(ctx.client)
		end
	end
	rawset(gameInst, "_methods", {
		IsLoaded = function() return true end,
		GetService = getService,
		GetObjects = function() return {} end,
		_close = runClose,
		FindService = function(self: any, name: string)
			return if type(name) == "string" and Generated.isService(name) then getService(self, name) else nil
		end,
		BindToClose = function(_s: any, fn: () -> ())
			table.insert(closeCallbacks, fn)
			local bc: any = if ctx.host ~= nil then ctx.host.bindClose else nil
			if type(bc) == "function" then (bc :: (() -> ()) -> ())(fn) end
		end,
	})
	local function syncDgt()
		local t = ctx.getClock()
		if ws._props.DistributedGameTime == t then return end
		ws._props.DistributedGameTime = t
		local ps: any, sigs: any = rawget(ws, "_propSignals"), rawget(ws, "_signals")
		if ps ~= nil and ps.DistributedGameTime ~= nil then ps.DistributedGameTime:Fire() end
		if sigs ~= nil and sigs.Changed ~= nil then sigs.Changed:Fire("DistributedGameTime") end
	end
	env._syncDistributedGameTime = syncDgt
	if sched ~= nil or outside then
		local props = rs._props
		local function drain()
			if sched ~= nil then sched:drain() end
		end
		local function runFrame(step: number)
			if step <= 0 then return end
			syncDgt()
			if ctx.isClient then
				for _, entry in table.clone(ctx.renderSteps) :: { any } do
					if sched ~= nil then
						sched:spawn(envOwner, coroutine.create(entry.fn), step)
					else
						resumeChecked(coroutine.create(entry.fn), step)
					end
				end
				props.PreRender:Fire(step)
				props.RenderStepped:Fire(step)
				drain()
			end
			for _, name in { "PreAnimation", "PreSimulation", "Stepped", "PostSimulation" } do
				if name == "Stepped" then
					props.Stepped:Fire(ctx.getClock(), step)
				else
					props[name]:Fire(step)
				end
				drain()
			end
			for _, fn in table.clone(ctx.frameCallbacks) :: { (number) -> () } do
				fn(step)
			end
			props.Heartbeat:Fire(step)
			drain()
			Audio.advanceAll(env, step)
			drain()
			InstanceDouble.flushLayouts(env)
			drain()
		end
		if sched ~= nil then
			sched:onFrame(runFrame, envOwner)
		else
			env._runFrame = runFrame
		end
	elseif rs._props.PreAnimation ~= nil then
		local conn: any = rs._props.PreAnimation:Connect(syncDgt)
		table.insert(serviceConns, conn)
	end
end

local function buildEnvGlobals(env: any, ctx: any, InstanceLib: any)
	local dt, getClock, getUnixTime, taskOps = ctx.dt, ctx.getClock, ctx.getUnixTime, ctx.task
	local sharedTable: { [any]: any }, globalTable: { [any]: any } =
		{}, setmetatable({}, { __index = Env._sharedG }) :: any
	env.shared, env._G, ctx.globalTable = sharedTable, globalTable, globalTable
	local function setDesync(flag: boolean)
		local fn: any = rawget(env, "_setDesynchronized")
		if type(fn) == "function" then (fn :: (boolean) -> ())(flag) end
	end
	local customTask = table.freeze({
		wait = taskOps.wait,
		spawn = taskOps.spawn,
		defer = taskOps.defer,
		delay = taskOps.delay,
		cancel = taskOps.cancel,
		synchronize = function() setDesync(false) end,
		desynchronize = function() setDesync(true) end,
	})
	env.task, dt.DateTime = customTask, dt.makeDateTime(getUnixTime)
	if not rawget(dt, "_injectedEnum") and type(dt.makeEnum) == "function" then
		dt.Enum = (dt.makeEnum :: any)(ctx.isStrict)
	end
	ctx.Enum = dt.Enum
	local function logTo(msgType: any, ...: any)
		local msg = output.join(...)
		if msgType == ctx.Enum.MessageType.MessageWarning then
			output.warn(msg)
		else
			output.print(msg)
		end
		local ls = ctx.services.LogService
		if ls ~= nil and ls._props.MessageOut ~= nil then ls._props.MessageOut:Fire(msg, msgType) end
	end
	local warnFn = function(...: any) logTo(ctx.Enum.MessageType.MessageWarning, ...) end
	env._warn = warnFn
	local globals: { [string]: any } = {
		game = ctx.gameInst,
		Game = ctx.gameInst,
		workspace = ctx.workspaceInst,
		Workspace = ctx.workspaceInst,
		Instance = InstanceLib,
		shared = sharedTable,
		_G = globalTable,
		task = customTask,
		utf8 = customUtf8,
		os = setmetatable({
			clock = getClock,
			time = function(t: any?): number return if t ~= nil then os.time(t) else math.floor(getUnixTime()) end,
		}, { __index = os }),
		tick = getUnixTime,
		time = getClock,
		elapsedTime = getClock,
		wait = taskOps.wait,
		delay = taskOps.delay,
		spawn = function(fn: (...any) -> ...any) return taskOps.defer(fn) end,
		print = function(...: any) logTo(ctx.Enum.MessageType.MessageOutput, ...) end,
		warn = warnFn,
		type = dt.type,
		typeof = ctx.typeof,
		require = function(target: any): any return env:require(target) end,
		DateTime = dt.DateTime,
		Enum = dt.Enum,
	}
	for _, name in DATATYPE_GLOBALS do
		globals[name], env[name] = dt[name], dt[name]
	end
	env.Enum, env.DateTime, env.typeof, env.type = dt.Enum, dt.DateTime, ctx.typeof, dt.type
	env.globals = setmetatable(globals, { __index = FALLBACK_BASE_ENV })
end

local function frameBusy(env: any): boolean
	local c: any = env._ctx
	if c == nil then return false end
	if #c.renderSteps > 0 or (c.activeTweens ~= nil and #c.activeTweens > 0) or Audio.hasPlaying(env) then
		return true
	end
	if c.runService ~= nil then
		for _, name in FRAME_SIGNALS do
			local sig = c.runService._props[name]
			if sig ~= nil and sig:connections() > 0 then return true end
		end
	end
	return false
end

local function snapshotGuiGeometry(env: any): { [number]: { number } }
	local snap: { [number]: { number } }, visited: { [number]: boolean } = {}, {}
	local function visit(root: any)
		if root == nil or rawget(root, "_destroyed") == true then return end
		local id: number = (rawget(root, "_id") :: any) or 0
		if id > 0 then
			if visited[id] then return end
			visited[id] = true
		end
		if root:IsA("GuiBase2d") then
			local p, sz = root._props.AbsolutePosition, root._props.AbsoluteSize
			snap[id] = { if p then p.X else 0, if p then p.Y else 0, if sz then sz.X else 0, if sz then sz.Y else 0 }
		end
		for _, ch in rawget(root, "_children") or {} do
			visit(ch)
		end
	end
	forEachGuiRoot(env, visit)
	return snap
end

local function sameGeo(prev: { [number]: { number } }, cur: { [number]: { number } }): boolean
	for id, av in prev do
		local bv = cur[id]
		if bv == nil then return false end
		for i = 1, 4 do
			if math.abs(av[i] - bv[i]) > 1e-5 then return false end
		end
	end
	for id in cur do
		if prev[id] == nil then return false end
	end
	return true
end

local function buildSchedulerAndSignals(
	env: any,
	host: Host?,
	world: any,
	peer: any,
	outside: boolean,
	frameDt: number,
	signalBehavior: SignalBehavior
)
	local sched: any = if host == nil and world == nil then Scheduler.new({ frame = frameDt }) else nil
	local isSim = world ~= nil and world.scheduler ~= nil and not world.instant
	local wSched: any = if isSim then world.scheduler else nil
	local envOwner, reported = table.freeze({ owner = "sert.env" }), 0
	env._frameDt, env._sched = frameDt, sched
	local function getClock(): number
		if host ~= nil and host.clock ~= nil then return host.clock() end
		return if world ~= nil and world.scheduler ~= nil
			then world.scheduler.now
			elseif sched ~= nil then sched.now
			else 0
	end
	local function getUnixTime(): number
		if host ~= nil and host.unixTime ~= nil then return host.unixTime() end
		return if world ~= nil then world:unix() else util.UNIX_EPOCH + getClock()
	end
	(setmetatable :: any)(env, {
		__index = function(_: any, key: any): any
			if key == "now" then return getClock() end
			local hasSvc: ((any, string) -> boolean)? = if type(key) == "string"
				then rawget(env, "_hasService")
				else nil
			return if hasSvc ~= nil and hasSvc(env, key) then env:getService(key) else nil
		end,
		__newindex = function(t: any, key: any, value: any)
			if key == "now" then error("env.now is read-only; move time with env:advance or env:step", 2) end
			rawset(t, key, value)
		end,
	})
	local spawnedThreads: { [thread]: boolean } = setmetatable({}, { __mode = "k" }) :: any
	local delayedBy: { [thread]: thread } = setmetatable({}, { __mode = "k" }) :: any
	local function inside(): boolean return sched ~= nil and sched.current == envOwner end
	local function rethrow()
		if sched == nil or inside() or #sched.errors <= reported then return end
		reported = #sched.errors
		error(sched.errors[reported].error, 0)
	end
	local function advance(seconds: number): number
		local s, start, clamped = sched, sched.now, math.max(seconds, 0)
		local target = start + clamped
		s:drain()
		rethrow()
		while s.now + util.EPSILON < target do
			s:frame(math.min(frameDt, target - s.now))
			rethrow()
		end
		if math.abs(s.now - target) <= util.EPSILON then
			s.now = target
			local syncDgt: (() -> ())? = rawget(env, "_syncDistributedGameTime")
			if syncDgt ~= nil then syncDgt() end
			return clamped
		end
		return s.now - start
	end
	local function threadOf(fnOrThread: any): thread
		local th = if type(fnOrThread) == "thread" then fnOrThread else coroutine.create(fnOrThread)
		spawnedThreads[th] = true
		return th
	end
	local function taskWait(seconds: number?): number
		if Env.hooks.wait ~= nil then Env.hooks.wait() end
		if sched == nil then
			local d = seconds or 0.03
			if host ~= nil and host.wait ~= nil and coroutine.isyieldable() and (not isSim or wSched:running()) then
				return host.wait(d)
			end
			if isSim and not wSched:running() then world:run(d) end
			return d
		end
		return if coroutine.isyieldable() and (inside() or spawnedThreads[coroutine.running()])
			then sched:wait(seconds)
			else advance(seconds or frameDt)
	end
	local function scheduleTask(isDefer: boolean, fnOrThread: any, ...: any): thread
		local hostFn: ((any, ...any) -> thread)? = if host ~= nil
			then (if isDefer then host.defer else host.spawn)
			else nil
		if hostFn ~= nil then
			if type(fnOrThread) == "thread" and world ~= nil and world.instant then
				if isDefer then
					return hostFn(function(...: any) resumeChecked(fnOrThread, ...) end, ...)
				end
				resumeChecked(fnOrThread, ...)
				return fnOrThread
			end
			return hostFn(fnOrThread, ...)
		end
		local th = threadOf(fnOrThread)
		if isDefer then
			sched:defer(envOwner, th, ...)
		else
			sched:spawn(envOwner, th, ...)
			rethrow()
		end
		return th
	end
	local function taskDelay(seconds: number?, fnOrThread: any, ...: any): thread
		if isSim then return wSched:after(seconds or 0, peer, fnOrThread, ...) end
		if outside and host ~= nil and host.delay ~= nil then return host.delay(seconds, fnOrThread, ...) end
		if sched == nil then return scheduleTask(false, fnOrThread, ...) end
		local target = if type(fnOrThread) == "thread"
			then threadOf(function(...: any)
				delayedBy[fnOrThread] = nil
				if coroutine.status(fnOrThread) == "suspended" then
					spawnedThreads[fnOrThread] = true
					sched:spawn(envOwner, fnOrThread, ...)
				end
			end)
			else threadOf(fnOrThread)
		if type(fnOrThread) == "thread" then delayedBy[fnOrThread] = target end
		sched:after(seconds or 0, envOwner, target, ...)
		return if type(fnOrThread) == "thread" then fnOrThread else target
	end
	local function taskCancel(thread: thread)
		if sched ~= nil then
			if delayedBy[thread] ~= nil then
				sched:cancel(delayedBy[thread])
				delayedBy[thread] = nil
			end
			sched:cancel(thread)
		elseif world ~= nil and world.scheduler ~= nil then
			pcall(world.scheduler.cancel, world.scheduler, thread)
		elseif outside and host ~= nil and host.cancel ~= nil then
			return host.cancel(thread)
		end
		if type(thread) == "thread" and coroutine.status(thread) == "suspended" then pcall(coroutine.close, thread) end
	end
	local taskOps = {
		wait = taskWait,
		delay = taskDelay,
		cancel = taskCancel,
		spawn = function(fn: any, ...: any) return scheduleTask(false, fn, ...) end,
		defer = function(fn: any, ...: any) return scheduleTask(true, fn, ...) end,
	}
	local function canStepNow(): boolean
		if sched ~= nil then return not inside() and (not sched:idle() or frameBusy(env)) end
		return isSim and not wSched:running() and not wSched:idle()
	end
	env._canStep = canStepNow
	local deferSignalFn: Signal.DeferSignalFn? = if signalBehavior ~= "Deferred"
		then nil
		elseif sched ~= nil then function(fn: (...any) -> (), ...: any) sched:deferSignal(envOwner, fn, ...) end
		elseif host ~= nil and host.deferSignal ~= nil then host.deferSignal
		elseif isSim then function(fn: (...any) -> (), ...: any) wSched:deferSignal(peer, fn, ...) end
		else nil
	env._deferSignal = deferSignalFn
	local signalOpts: Signal.SignalHost = {
		signalBehavior = signalBehavior,
		deferSignal = deferSignalFn,
		canStep = canStepNow,
		clock = getClock,
		dispatch = function(fn: (...any) -> (), ...: any) scheduleTask(false, fn, ...) end,
		wait = function()
			if sched ~= nil then
				advance(frameDt)
			else
				taskWait(frameDt)
			end
		end,
		isMainThread = function(): boolean
			if (sched == nil and ((world == nil and host ~= nil) or (isSim and wSched:running()))) or inside() then
				return false
			end
			return not spawnedThreads[coroutine.running()]
		end,
		resume = function(wt: thread, ...: any)
			if sched ~= nil then
				if coroutine.status(wt) == "suspended" then
					sched:spawn(envOwner, wt, ...)
					rethrow()
				end
			elseif isSim and wSched:owns(wt) then
				wSched:resume(wt, ...)
				if not wSched:running() then wSched:drain() end
			else
				resumeChecked(wt, ...)
			end
		end,
		shouldPark = if isSim
			then function() return wSched:running() or coroutine.running() == wSched.testThread end
			else nil,
		park = if isSim
			then function(onPark: (co: thread) -> ())
				if wSched:running() then onPark(coroutine.running()) end
				return wSched:park()
			end
			else nil,
	}
	local immediateOpts: Signal.SignalHost = table.clone(signalOpts)
	immediateOpts.signalBehavior, immediateOpts.deferSignal = "Immediate", nil
	env.signal = function() return Signal.new(signalOpts) end
	env._immediateSignal = function() return Signal.new(immediateOpts) end
	function env.step(_s: any, seconds: number?): number
		local step = seconds or frameDt
		if sched ~= nil then
			if inside() and coroutine.isyieldable() then return sched:wait(step) end
			sched:drain()
			rethrow()
			sched:frame(step)
			rethrow()
			return step
		elseif outside then
			env._runFrame(step)
			return step
		end
		local d = taskWait(seconds)
		for _, entry in table.clone(env._ctx.renderSteps) :: { any } do
			entry.fn(d)
		end
		return d
	end
	function env.advance(_s: any, seconds: number): number
		if sched ~= nil then return advance(seconds) end
		if outside then return 0 end
		local clamped = math.max(seconds, 0)
		if isSim and clamped > 0 then world:run(clamped) end
		return clamped
	end
	function env.frames(self: any, count: number, dt: number?): number
		assert(type(count) == "number" and count >= 0, "env:frames: count must be a non-negative number")
		local total = 0
		for _ = 1, math.floor(count) do
			total += self:step(dt)
		end
		return total
	end
	function env.settle(self: any, settleOpts: SettleOptions?): number
		local maxF = if settleOpts ~= nil and settleOpts.maxFrames ~= nil then settleOpts.maxFrames else 60
		local stepDt = if settleOpts ~= nil and settleOpts.dt ~= nil then settleOpts.dt else frameDt
		self:flush()
		InstanceDouble.flushLayouts(self)
		if maxF <= 0 then return 0 end
		local prev, stepped = snapshotGuiGeometry(self), 0
		while stepped < maxF do
			self:step(stepDt)
			stepped += 1
			local cur, c: any, ls: any = snapshotGuiGeometry(self), self._ctx, rawget(self, "_layoutState")
			local idle = not (c ~= nil and c.activeTweens ~= nil and #c.activeTweens > 0)
				and not (sched ~= nil and sched.head <= sched.tail)
				and not (ls ~= nil and #ls.dirtyOrder > 0)
			if idle and sameGeo(prev, cur) then break end
			prev = cur
		end
		return stepped
	end
	function env.flush()
		if sched ~= nil then
			sched:drain()
			rethrow()
			sched:wakeDue()
			rethrow()
		elseif world ~= nil and world.scheduler ~= nil then
			world.scheduler:drain()
		end
	end
	return sched, envOwner, getClock, getUnixTime, function() return Signal.new(signalOpts) end, taskOps
end

local function envYieldDriver(thread: thread, timeout: number): (boolean, any)
	local active: any = registry.activeEnv()
	if active == nil or rawget(active, "_destroyed") == true then
		return false, "a test yielded outside Roblox without an active sert.env"
	end
	local sched: any, stepDt: number = rawget(active, "_sched"), (rawget(active, "_frameDt") :: any) or (1 / 60)
	local startErrs, elapsed = if sched ~= nil then #sched.errors else 0, 0
	while coroutine.status(thread) ~= "dead" and elapsed < timeout do
		local ok, err = pcall(active.flush, active)
		if not ok then return false, err end
		if coroutine.status(thread) == "dead" then break end
		if not active:_canStep() then return false, "test yielded with nothing scheduled in sert.env to resume it" end
		ok, err = pcall(active.step, active, stepDt)
		if not ok then return false, err end
		elapsed += stepDt
	end
	if sched ~= nil and #sched.errors > startErrs then return false, sched.errors[startErrs + 1].error end
	if coroutine.status(thread) ~= "dead" then
		return false, string.format("test timed out after %g virtual seconds", timeout)
	end
	return true, nil
end

function Env.new(options: Options?): Env
	local opts: PeerOptions = (options or {}) :: any
	local server, client = opts.server, opts.client
	local world = opts.world or (if server then server.world elseif client then client.world else nil)
	local peer, outside = client or server, opts.host ~= nil
	local host: Host? = outsideHost(opts.host, world, peer) or (if peer ~= nil then peer.host else nil)
	local isClient = if opts.isClient ~= nil then opts.isClient else client ~= nil
	local isServer = if opts.isServer ~= nil then opts.isServer else not isClient
	local signalBehavior: SignalBehavior = opts.signalBehavior or "Deferred"
	assert(
		signalBehavior == "Deferred" or signalBehavior == "Immediate",
		`sert.env: invalid signalBehavior "{tostring(signalBehavior)}" (expected "Deferred" or "Immediate")`
	)
	local frameRate = opts.frameRate or 60
	assert(frameRate > 0, "sert.env: frameRate must be positive")
	local dt: any, isDesync, setDesync = mergeDatatypes(opts.datatypes), Parallel.makeThreadTracker()
	local env: any = {
		world = world,
		server = server,
		client = client,
		isServer = isServer,
		isClient = isClient,
		isStudio = opts.isStudio == true,
		strict = opts.strict ~= false,
		strictRemotes = opts.strictRemotes == true,
		signalBehavior = signalBehavior,
		frameRate = frameRate,
		viewport = opts.viewport or dt.Vector2.new(1920, 1080),
		_viewport = opts.viewport,
		datatypes = dt,
		_isDesynchronized = isDesync,
		_setDesynchronized = setDesync,
		_localTeleportData = if opts.teleportData ~= nil
			then util.copy(opts.teleportData)
			elseif client ~= nil and client.teleportData ~= nil then util.copy(client.teleportData)
			else nil,
		marketplace = { gamePasses = {}, assets = {}, bundles = {}, subscriptions = {}, products = {} },
		peerBridge = opts.peerBridge,
		remoteHandler = opts.remoteHandler,
	}
	for _, k in ENV_EMPTY_FIELDS do
		env[k] = {}
	end
	for _, k in { "_layerCollectors", "_mirrorOf", "_sourceOf" } do
		env[k] = setmetatable({}, { __mode = "k" })
	end
	local sched, envOwner, getClock, getUnixTime, threadedSignal, taskOps =
		buildSchedulerAndSignals(env, host, world, peer, outside, 1 / frameRate, signalBehavior)
	local function trackCreated(inst: any): any
		if inst ~= nil and inst:IsA("LayerCollector") and not env._layerCollectors[inst] then
			env._layerCollectors[inst] = true
			table.insert(env._layerCollectorList, inst)
		end
		return inst
	end
	local function createInstance(a: any, b: any?, c: any?, d: any?): any
		if a == env then return trackCreated(InstanceDouble.createInstance(env, b, c, d ~= false)) end
		return trackCreated(InstanceDouble.createInstance(env, a, b, c ~= false))
	end
	local InstanceLib = table.freeze({
		new = function(cls: string, parent: any?)
			return trackCreated(InstanceDouble.createInstance(env, cls, parent, false))
		end,
		fromExisting = InstanceDouble.fromExisting,
	})
	local services: { [string]: any }, serviceBuilders: { [string]: () -> any } = {}, {}
	local gameInst = createInstance("DataModel", nil, true)
	rawset(gameInst, "_isService", true)
	gameInst.Name, env.createInstance, env.Instance, env._services, env.services, env.game =
		"Game", createInstance, InstanceLib, services, services, gameInst
	local gProps = gameInst._props
	gProps.PlaceId, gProps.GameId, gProps.CreatorId =
		opts.placeId or (if world then world.placeId else 1), opts.gameId or 1, opts.creatorId or 1
	gProps.CreatorType, gProps.PrivateServerOwnerId = opts.creatorType or dt.Enum.CreatorType.User, 0
	gProps.JobId = opts.jobId or (if server then server.jobId else "00000000-0000-4000-8000-000000000001")
	gProps.PrivateServerId = if server ~= nil and type(server.privateServerId) == "string"
		then server.privateServerId
		else ""
	local ctx: any = setmetatable({
		opts = opts,
		host = host,
		peer = peer,
		isStrict = opts.strict ~= false,
		standalone = sched ~= nil or outside,
		dt = dt,
		Enum = dt.Enum,
		typeof = dt.typeof,
		getClock = getClock,
		getUnixTime = getUnixTime,
		upgradePlayer = InstanceDouble.upgradePlayer,
		ensureRemoteBound = InstanceDouble.ensureRemoteBound,
		services = services,
		serviceBuilders = serviceBuilders,
		gameInst = gameInst,
		renderSteps = {},
		frameCallbacks = {},
		serviceConnections = {},
		signal = function() return env:signal() end,
		threadedSignal = threadedSignal,
		task = taskOps,
	}, { __index = env })
	env._ctx = ctx
	mountCoreServices(env, ctx, gProps, sched, outside, envOwner)
	Replication(env, ctx)
	attachEnvHelpers(env, ctx)
	buildEnvGlobals(env, ctx, InstanceLib)
	installLoader(env, ctx)
	env.bind = function<F>(_s: any, fn: F): F
		assert(type(fn) == "function", "env:bind expects a function")
		if setfenv ~= nil then (setfenv :: any)(fn, env.globals) end
		return fn :: any
	end
	env.run = function<T...>(self: any, fn: (T...) -> ...any, ...: T...): ...any
		assert(type(fn) == "function", "env:run expects a function")
		return (self:bind(fn) :: any)(...)
	end
	if server ~= nil and client == nil then
		server._env = env
		for _, cliEnv in ctx.getAttachedClientEnvs() do
			env:_syncClient(cliEnv)
		end
	elseif client ~= nil then
		client._env = env
		local srv = server or client.server
		if srv ~= nil and srv._env ~= nil then srv._env:_syncClient(env) end
	end
	if world == nil then
		env._yieldDriver = envYieldDriver
		env._clearYieldDriver = function()
			if registry.getYieldDriver() == envYieldDriver then registry.setYieldDriver(nil) end
		end
		registry.setActiveEnv(env)
		registry.setYieldDriver(envYieldDriver)
	end
	return env :: Env
end

Env.active, Env._beginTest, Env._yieldDriver = registry.activeEnv :: () -> Env?, registry.beginEnvScope, envYieldDriver
local exportedEnv: any, robloxServiceCache: { [string]: any } = nil, {}
local robloxServicesProxy: any = setmetatable({}, {
	__index = function(_: any, name: any): any
		if not IS_ROBLOX or type(name) ~= "string" then return nil end
		local cached = rawget(robloxServiceCache, name)
		if cached ~= nil then return cached end
		local ok, svc = pcall(game.GetService, game, name)
		if ok and svc ~= nil then
			rawset(robloxServiceCache, name, svc)
			return svc
		end
		return nil
	end,
})
function Env.getService(first: any, second: any?): any
	local name: string, active = if first == Env or first == exportedEnv then second else first, registry.activeEnv()
	if active ~= nil then return active:getService(name) end
	if IS_ROBLOX then
		local svc = rawget(robloxServiceCache, name) or game:GetService(name)
		rawset(robloxServiceCache, name, svc)
		return svc
	end
	error("sert.env: no active Env (create one with sert.env.new())", 2)
end
local PUBLIC_DATATYPES: { [string]: any } = {
	DateTime = if IS_ROBLOX then ROBLOX_DATATYPES.DateTime else Datatypes.DateTime,
	Enum = if IS_ROBLOX then ROBLOX_DATATYPES.Enum else Datatypes.Enum,
}
for _, name in DATATYPE_GLOBALS do
	PUBLIC_DATATYPES[name] = if IS_ROBLOX and ROBLOX_DATATYPES[name] ~= nil
		then ROBLOX_DATATYPES[name]
		else Datatypes[name]
end
table.freeze(PUBLIC_DATATYPES)
local ROBLOX_ROOTS: { [string]: any } = if IS_ROBLOX
	then {
		game = game,
		Game = game,
		workspace = workspace,
		Workspace = workspace,
		Instance = Instance,
		task = task,
		services = robloxServicesProxy,
	}
	else {}
function Env.installGlobals(target: { [string]: any }?): { [string]: any }
	return if IS_ROBLOX then (target or {}) else Datatypes.installGlobals(target)
end
exportedEnv = setmetatable({
	new = Env.new,
	active = Env.active,
	getService = Env.getService,
	installGlobals = Env.installGlobals,
	datatypes = PUBLIC_DATATYPES,
	_beginTest = Env._beginTest,
	_yieldDriver = envYieldDriver,
	hooks = Env.hooks,
	_sharedG = Env._sharedG,
	isRoblox = IS_ROBLOX,
	typeof = Datatypes.typeof,
	type = Datatypes.type,
}, {
	__index = function(_: any, key: any): any
		if type(key) ~= "string" then return nil end
		local active = registry.activeEnv()
		if active ~= nil and (active :: any)[key] ~= nil then return (active :: any)[key] end
		if IS_ROBLOX and (ROBLOX_ROOTS[key] ~= nil or ROBLOX_DATATYPES[key] ~= nil) then
			return ROBLOX_ROOTS[key] or ROBLOX_DATATYPES[key]
		end
		return if PUBLIC_DATATYPES[key] ~= nil then Datatypes[key] else nil
	end,
})

return exportedEnv :: EnvNamespace & { _beginTest: () -> () -> (), _sharedG: { [any]: any } }

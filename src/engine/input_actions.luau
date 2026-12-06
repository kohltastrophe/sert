--!strict
-- Modern Roblox Input Action System (`InputContext`, `InputAction`, `InputBinding`): priority/sink evaluation & signals.

local InputActions = {}
local ACTION_STATES: { [any]: any } = setmetatable({}, { __mode = "k" }) :: any
local BOUND_KEYS = { "KeyCode", "Up", "Down", "Left", "Right", "Forward", "Backward" }

local function dtOf(inst: any): any?
	local env = rawget(inst, "_env")
	return if env ~= nil then env.datatypes else nil
end
local function typeNameOf(a: any): string
	local t = a._props.Type
	return if t ~= nil and t.Name ~= nil then tostring(t.Name) else "Bool"
end
local function defaultFor(tn: string, dt: any?): any
	if tn == "Bool" then return false end
	if tn == "Direction1D" then return 0 end
	if dt == nil then return nil end
	return if tn == "Direction3D"
		then dt.Vector3.zero
		elseif tn == "Direction2D" or tn == "ViewportPosition" then dt.Vector2.zero
		else nil
end
local function coerceState(tn: string, v: any, dt: any?): any
	if tn == "Bool" then
		return if type(v) == "boolean" then v elseif type(v) == "number" then v ~= 0 else v ~= nil
	elseif tn == "Direction1D" then
		return if type(v) == "number" then v elseif type(v) == "boolean" then (if v then 1 else 0) else 0
	elseif tn == "Direction2D" or tn == "ViewportPosition" then
		if dt ~= nil then
			if dt.typeof(v) == "Vector2" then return v end
			if type(v) == "number" then return dt.Vector2.new(v, 0) end
			if type(v) == "boolean" then return dt.Vector2.new(if v then 1 else 0, 0) end
		end
		return defaultFor(tn, dt)
	elseif tn == "Direction3D" then
		return if dt ~= nil and dt.typeof(v) == "Vector3" then v else defaultFor(tn, dt)
	end
	return v
end
local function applyState(action: any, rawState: any)
	local dt, tn = dtOf(action), typeNameOf(action)
	local prev = ACTION_STATES[action]
	if prev == nil then prev = defaultFor(tn, dt) end
	local nxt = coerceState(tn, rawState, dt)
	if prev == nxt then return end
	ACTION_STATES[action] = nxt
	if tn == "Bool" then
		if nxt == true and prev == false then
			action.Pressed:Fire()
		elseif nxt == false and prev == true then
			action.Released:Fire()
		end
	end
	action.StateChanged:Fire(nxt)
end
local function isEnabled(action: any): boolean
	if action._props.Enabled == false then return false end
	local p: any = rawget(action, "_parent")
	return not (p ~= nil and p:IsA("InputContext") and p._props.Enabled == false)
end
local function scaleValue(tn: string, binding: any, v: any, dt: any?): any
	local bp = binding._props
	local s = if type(bp.Scale) == "number" then bp.Scale else 1
	if tn == "Direction1D" and type(v) == "number" then return v * s end
	if dt == nil then return v end
	local is2D, is3D =
		tn == "Direction2D" and dt.typeof(v) == "Vector2", tn == "Direction3D" and dt.typeof(v) == "Vector3"
	if not is2D and not is3D then return v end
	if bp.ClampMagnitudeToOne ~= false and v.Magnitude > 1 then v = v.Unit end
	local vs = if is2D then bp.Vector2Scale else bp.Vector3Scale
	local x, y = v.X * s * (if vs ~= nil then vs.X else 1), v.Y * s * (if vs ~= nil then vs.Y else 1)
	return if is2D then dt.Vector2.new(x, y) else dt.Vector3.new(x, y, v.Z * s * (if vs ~= nil then vs.Z else 1))
end

InputActions.InputActionMethods = {
	GetState = function(self: any): any
		local cur = ACTION_STATES[self]
		return if cur ~= nil then cur else defaultFor(typeNameOf(self), dtOf(self))
	end,
	Fire = function(self: any, state: any)
		if isEnabled(self) then applyState(self, state) end
	end,
}
InputActions.InputBindingMethods = {
	Fire = function(self: any, state: any)
		local p = rawget(self, "_parent")
		if p == nil or not p:IsA("InputAction") or not isEnabled(p) then return end
		local dt, tn = dtOf(p), typeNameOf(p)
		applyState(p, scaleValue(tn, self, coerceState(tn, state, dt), dt))
	end,
}

local function keyIsNone(kc: any): boolean return kc == nil or kc.Name == "None" or kc.Name == "Unknown" end
local function evalBinding(binding: any, tn: string, st: any): any
	local b, dt = binding._props, st.dt
	local function kd(kc: any): boolean return not keyIsNone(kc) and st.hk[kc] == true and not st.sk[kc] end
	local function bd(btn: any): boolean return btn ~= nil and st.hb[btn] == true and not st.sb[btn] end
	if
		(not keyIsNone(b.PrimaryModifier) and not kd(b.PrimaryModifier))
		or (not keyIsNone(b.SecondaryModifier) and not kd(b.SecondaryModifier))
		or (b.UIModifier ~= nil and not bd(b.UIModifier))
	then
		return defaultFor(tn, dt)
	end
	if tn == "Bool" then return kd(b.KeyCode) or bd(b.UIButton) end
	if tn == "Direction1D" then
		return scaleValue(
			tn,
			binding,
			(if kd(b.KeyCode) or kd(b.Up) or bd(b.UIButton) then 1 else 0) - (if kd(b.Down) then 1 else 0),
			dt
		)
	elseif tn == "Direction2D" or tn == "Direction3D" then
		local dx, dy =
			(if kd(b.Right) then 1 else 0) - (if kd(b.Left) then 1 else 0),
			(if kd(b.Up) then 1 else 0) - (if kd(b.Down) then 1 else 0)
		local vec = if tn == "Direction2D"
			then dt.Vector2.new(dx, dy)
			else dt.Vector3.new(dx, dy, (if kd(b.Backward) then 1 else 0) - (if kd(b.Forward) then 1 else 0))
		return scaleValue(tn, binding, vec, dt)
	elseif tn == "ViewportPosition" then
		local kc = b.KeyCode
		local ptr = (kc ~= nil and (kc.Name == "MousePosition" or kc.Name == "TouchPosition" or kc.Name == "Touch"))
			or b.UIButton ~= nil
		return if ptr and st.mouse ~= nil then st.mouse else dt.Vector2.zero
	end
	return defaultFor(tn, dt)
end

function InputActions.evaluate(env: any)
	if env == nil or rawget(env, "_destroyed") == true then return end
	local ctx: any, gameInst = rawget(env, "_ctx"), env.game
	if ctx == nil or gameInst == nil then return end
	local contexts: { any } = {}
	for _, inst in gameInst:GetDescendants() do
		if inst:IsA("InputContext") then table.insert(contexts, inst) end
	end
	if #contexts == 0 then return end
	table.sort(contexts, function(a: any, b: any): boolean
		local pa = if type(a._props.Priority) == "number" then a._props.Priority else 1000
		local pb = if type(b._props.Priority) == "number" then b._props.Priority else 1000
		return if pa ~= pb then pa > pb else (rawget(a, "_id") or 0) < (rawget(b, "_id") or 0)
	end)
	local Enum, state, hk: { [any]: boolean } = ctx.Enum, ctx.inputState, {}
	if state ~= nil then
		for _, io in state.keys do
			if io.KeyCode ~= nil then hk[io.KeyCode] = true end
		end
		local mb = {
			[Enum.UserInputType.MouseButton1] = Enum.KeyCode.MouseLeftButton,
			[Enum.UserInputType.MouseButton2] = Enum.KeyCode.MouseRightButton,
			[Enum.UserInputType.MouseButton3] = Enum.KeyCode.MouseMiddleButton,
		}
		for _, io in state.buttons do
			if mb[io.UserInputType] ~= nil then hk[mb[io.UserInputType]] = true end
		end
	end
	local st = {
		hk = hk,
		hb = rawget(env, "_heldUiButtons") or {},
		sk = {} :: { [any]: boolean },
		sb = {} :: { [any]: boolean },
		mouse = if state ~= nil then state.mouse else nil,
		dt = ctx.dt,
	}
	for _, ic in contexts do
		local enabled = ic._props.Enabled ~= false
		local sink, nSK, nSB: { [any]: boolean } = enabled and ic._props.Sink == true, {}, {}
		for _, child in ic:GetChildren() do
			if not child:IsA("InputAction") then continue end
			local tn = typeNameOf(child)
			if not enabled or child._props.Enabled == false then
				applyState(child, defaultFor(tn, st.dt))
				continue
			end
			local combined: any, hasB = defaultFor(tn, st.dt), false
			for _, binding in child:GetChildren() do
				if not binding:IsA("InputBinding") then continue end
				hasB = true
				local c = evalBinding(binding, tn, st)
				if tn == "Bool" then
					if c == true then combined = true end
				elseif tn == "ViewportPosition" then
					if c ~= nil and c ~= st.dt.Vector2.zero then combined = c end
				else
					combined += c
				end
				if sink then
					local bp = binding._props
					for _, pn in BOUND_KEYS do
						if not keyIsNone(bp[pn]) then nSK[bp[pn]] = true end
					end
					if bp.UIButton ~= nil then nSB[bp.UIButton] = true end
				end
			end
			if hasB then applyState(child, combined) end
		end
		if sink then
			for k in nSK do
				st.sk[k] = true
			end
			for b in nSB do
				st.sb[b] = true
			end
		end
	end
end

return InputActions

--!strict
-- Geometric UI layout assertions, layout settling, and multi-device viewport matrix audits (`sert.roblox.Layout`).

local Datatypes = require("../engine/datatypes")
local Env = require("../env")
local registry = require("../core/registry")
local util = require("../core/util")

local v2: (number?, number?) -> Vector2 = (if Vector2 ~= nil then Vector2.new else Datatypes.Vector2.new) :: any
local Layout = {}

export type Rect = { x: number, y: number, w: number, h: number }
export type PresetName = "Phone" | "SmallPhone" | "Tablet" | "Desktop" | "Console" | "Ultrawide"
export type ViewportPreset = { name: string, size: Vector2 }
export type Margin = number | { top: number?, bottom: number?, left: number?, right: number? }
export type AlignEdge = "left" | "right" | "top" | "bottom" | "centerX" | "centerY"
export type SettleOptions = { maxFrames: number?, stableFrames: number?, tolerance: number?, runService: any? }
export type NoOverlapOptions = { tolerance: number?, ignore: { string | Instance }?, recursive: boolean? }
export type FitsViewportOptions = { viewport: Vector2?, tolerance: number?, ignore: { string | Instance }? }
export type NoTextOverflowOptions = { tolerance: number?, ignore: { string | Instance }? }
export type MinTouchTargetOptions = { minSize: (number | Vector2)?, ignore: { string | Instance }? }
export type AuditOptions = {
	settle: (boolean | SettleOptions)?,
	overlap: (boolean | NoOverlapOptions)?,
	viewport: (boolean | Vector2 | FitsViewportOptions)?,
	textOverflow: (boolean | NoTextOverflowOptions)?,
	touchTargets: (boolean | number | Vector2 | MinTouchTargetOptions)?,
	ignore: { string | Instance }?,
}
export type MatrixOptions = {
	presets: { string | ViewportPreset }?,
	audit: (boolean | AuditOptions)?,
	settle: (boolean | SettleOptions)?,
	check: ((root: Instance, preset: ViewportPreset, env: any) -> ())?,
	target: registry.Target?,
}

local PRESET_MAP: { [string]: Vector2 } = {
	Phone = v2(390, 844),
	SmallPhone = v2(375, 667),
	Tablet = v2(820, 1180),
	Desktop = v2(1920, 1080),
	Console = v2(1920, 1080),
	Ultrawide = v2(2560, 1080),
}
local DEFAULT_PRESETS: { PresetName } = { "Phone", "SmallPhone", "Tablet", "Desktop", "Console", "Ultrawide" }
Layout.PRESETS = table.freeze(PRESET_MAP)

local function fail(msg: string) error(msg, util.outside()) end
local function fmtRange(a: Vector2, b: Vector2): string
	return string.format("%.1f..%.1f, %.1f..%.1f", a.X, b.X, a.Y, b.Y)
end
local function fmtSize(x: number, y: number): string return string.format("%.1fx%.1f", x, y) end
local function fmtBox(a: Vector2, b: Vector2): string
	return string.format("%.1f, %.1f, %.1fx%.1f", a.X, a.Y, b.X - a.X, b.Y - a.Y)
end
local function isFiniteV2(v: Vector2): boolean
	return v.X == v.X and math.abs(v.X) ~= math.huge and v.Y == v.Y and math.abs(v.Y) ~= math.huge
end

local function readRot(gui: GuiObject, localOnly: boolean?): number
	local ok, rot = pcall(function() return (gui :: any)[if localOnly then "Rotation" else "AbsoluteRotation"] end)
	if localOnly or (ok and type(rot) == "number" and rot ~= 0) then
		return if ok and type(rot) == "number" then rot else 0
	end
	if util.doubleTag(gui) ~= nil then
		local sum, cur: Instance? = readRot(gui, true), gui.Parent
		while cur ~= nil and not cur:IsA("LayerCollector") do
			if cur:IsA("GuiObject") then
				sum += readRot(cur, true)
			end
			cur = cur.Parent
		end
		return sum
	end
	return if ok and type(rot) == "number" then rot else 0
end

local function aabbOf(gui: GuiObject): (Vector2, Vector2)
	local pos, size, rot = gui.AbsolutePosition, gui.AbsoluteSize, readRot(gui)
	if rot % 360 == 0 then return pos, v2(pos.X + size.X, pos.Y + size.Y) end
	local cx, cy, rad = pos.X + size.X * 0.5, pos.Y + size.Y * 0.5, math.rad(rot)
	local c, s = math.abs(math.cos(rad)), math.abs(math.sin(rad))
	local hw, hh = (size.X * c + size.Y * s) * 0.5, (size.X * s + size.Y * c) * 0.5
	return v2(cx - hw, cy - hh), v2(cx + hw, cy + hh)
end

local function clipsEffectively(gui: GuiObject): boolean
	if gui:IsA("CanvasGroup") then return true end
	if not gui.ClipsDescendants or readRot(gui) % 360 ~= 0 or readRot(gui, true) % 360 ~= 0 then return false end
	local cur: Instance? = gui.Parent
	while cur ~= nil and not cur:IsA("LayerCollector") do
		if cur:IsA("GuiObject") and readRot(cur, true) % 360 ~= 0 then return false end
		cur = cur.Parent
	end
	return true
end

local function visibleChain(object: GuiObject): boolean
	local cur: Instance? = object
	while cur ~= nil do
		local okC, children = pcall(cur.GetChildren, cur)
		if okC and type(children) == "table" then
			for _, ch in children do
				if ch:IsA("UIScale") then
					local okS, sc = pcall(function() return (ch :: UIScale).Scale end)
					if okS and type(sc) == "number" and not (sc > 0) then return false end
				end
			end
		end
		if cur:IsA("GuiObject") then
			if
				not cur.Visible or (cur:IsA("CanvasGroup") and not ((cur :: CanvasGroup).GroupTransparency < 1 - 1e-6))
			then
				return false
			end
		elseif cur:IsA("LayerCollector") then
			return cur.Enabled
		end
		cur = cur.Parent
	end
	return true
end

local geometry = {}
function geometry.visible(object: GuiObject): boolean
	if not visibleChain(object) then return false end
	local pos, sz = object.AbsolutePosition, object.AbsoluteSize
	return isFiniteV2(pos) and isFiniteV2(sz) and sz.X > 0 and sz.Y > 0
end
function geometry.rect(object: GuiObject, anchor: boolean?): Rect
	if anchor then
		local pos, size, ap = object.AbsolutePosition, object.AbsoluteSize, object.AnchorPoint
		return { x = pos.X + size.X * ap.X, y = pos.Y + size.Y * ap.Y, w = size.X, h = size.Y }
	end
	local bMin, bMax = aabbOf(object)
	return { x = bMin.X, y = bMin.Y, w = bMax.X - bMin.X, h = bMax.Y - bMin.Y }
end
Layout.geometry = geometry

local function stepFrame(runService: any?): number
	local rs: any = runService
	if rs == nil then
		local active: any = registry.activeEnv()
		if active ~= nil and rawget(active, "step") ~= nil then return active:step() end
		if (game :: any) ~= nil then
			local ok, svc = pcall((game :: any).GetService, game, "RunService")
			if ok then rs = svc end
		end
	end
	if rs ~= nil then
		local isCli = false
		pcall(function() isCli = rs:IsClient() end)
		local sig = if isCli and rs.RenderStepped ~= nil then rs.RenderStepped else rs.Heartbeat
		if sig ~= nil then return tonumber((sig :: any):Wait()) or 0 end
	end
	return if task ~= nil and task.wait ~= nil then task.wait() else 1 / 60
end
Layout.stepFrame = stepFrame

local function sameSnap(a: { [GuiBase2d]: { Vector2 } }, b: { [GuiBase2d]: { Vector2 } }, tol: number): boolean
	for inst, ga in a do
		local gb = b[inst]
		if
			not gb
			or math.abs(ga[1].X - gb[1].X) > tol
			or math.abs(ga[1].Y - gb[1].Y) > tol
			or math.abs(ga[2].X - gb[2].X) > tol
			or math.abs(ga[2].Y - gb[2].Y) > tol
		then
			return false
		end
	end
	for inst in b do
		if not a[inst] then return false end
	end
	return true
end

function Layout.settle(root: Instance, opts: SettleOptions?): number
	local maxF, need, tol =
		if opts and opts.maxFrames then opts.maxFrames else 30,
		if opts and opts.stableFrames then opts.stableFrames else 2,
		if opts and opts.tolerance then opts.tolerance else 0.5
	local function snap(): { [GuiBase2d]: { Vector2 } }
		local s: { [GuiBase2d]: { Vector2 } } = {}
		if root:IsA("GuiBase2d") then s[root] = { root.AbsolutePosition, root.AbsoluteSize } end
		for _, d in root:GetDescendants() do
			if d:IsA("GuiBase2d") then s[d] = { d.AbsolutePosition, d.AbsoluteSize } end
		end
		return s
	end
	local prev, stable = snap(), 0
	for frame = 1, maxF do
		stepFrame(if opts then opts.runService else nil)
		local cur = snap()
		stable = if sameSnap(prev, cur, tol) then stable + 1 else 0
		if stable >= need then return frame end
		prev = cur
	end
	return maxF
end

local function clippedBounds(gui: GuiObject, stopAt: Instance?): ({ min: Vector2, max: Vector2 }?, boolean)
	if not geometry.visible(gui) then return nil, false end
	local bMin, bMax = aabbOf(gui)
	local minX: number, minY: number, maxX: number, maxY: number, cur: Instance? =
		bMin.X, bMin.Y, bMax.X, bMax.Y, gui.Parent
	while cur ~= nil and cur ~= stopAt do
		if cur:IsA("LayerCollector") then break end
		if cur:IsA("GuiObject") and clipsEffectively(cur) then
			local cMin, cMax = aabbOf(cur)
			minX = math.max(minX, cMin.X)
			minY = math.max(minY, cMin.Y)
			maxX = math.min(maxX, cMax.X)
			maxY = math.min(maxY, cMax.Y)
			if not (maxX > minX and maxY > minY) then return nil, true end
		end
		cur = cur.Parent
	end
	return { min = v2(minX, minY), max = v2(maxX, maxY) }, false
end

local function resolveViewportBounds(root: Instance, override: Vector2?): (Vector2, Vector2)
	local cur: any, dm: any = root, nil
	while cur ~= nil do
		local okP, parent = pcall(function() return cur.Parent end)
		if not okP or parent == nil then
			local okS, fn = pcall(function() return cur.GetService end)
			if okS and type(fn) == "function" then dm = cur end
			break
		end
		cur = parent
	end
	if dm == nil then
		local active = registry.activeEnv()
		dm = if active ~= nil and active.game ~= nil
			then active.game
			elseif typeof(game) == "Instance" then game
			else nil
	end
	local layer: LayerCollector? = if root:IsA("LayerCollector")
		then root
		else root:FindFirstAncestorWhichIsA("LayerCollector")
	local vp: Vector2?, fromNative = override, false
	if vp == nil and dm ~= nil then
		local okW, ws: any = pcall(dm.GetService, dm, "Workspace")
		if okW and ws ~= nil and ws.CurrentCamera ~= nil then vp = ws.CurrentCamera.ViewportSize end
	end
	if vp == nil and layer ~= nil then
		vp, fromNative = (layer :: any).AbsoluteSize, util.doubleTag(layer) == nil
	end
	local rawVp, lp = vp or v2(1920, 1080), if layer ~= nil then (layer :: any).AbsolutePosition else nil
	local minX, minY, w, h = if lp then lp.X else 0, if lp then lp.Y else 0, rawVp.X, rawVp.Y
	local insetName = if layer ~= nil
			and layer:IsA("ScreenGui")
			and (layer :: any).ScreenInsets ~= nil
		then (layer :: any).ScreenInsets.Name
		else nil
	if
		layer ~= nil
		and layer:IsA("ScreenGui")
		and not layer.IgnoreGuiInset
		and insetName ~= "None"
		and insetName ~= "DeviceSafeInsets"
		and not fromNative
		and dm ~= nil
	then
		local okG, gs: any = pcall(dm.GetService, dm, "GuiService")
		if okG and gs ~= nil then
			local okI, tl, br = pcall(gs.GetGuiInset, gs)
			if okI and tl ~= nil then
				w, h =
					math.max(0, w - tl.X - (if br then br.X else 0)), math.max(0, h - tl.Y - (if br then br.Y else 0))
			end
		end
	end
	return v2(minX, minY), v2(minX + w, minY + h)
end

local function unpackMargin(m: Margin?): (number, number, number, number)
	if m == nil then return 0, 0, 0, 0 end
	if type(m) == "number" then return m, m, m, m end
	return m.left or 0, m.top or 0, m.right or 0, m.bottom or 0
end

local function makeIgnore(ignore: { string | Instance }?): (Instance) -> boolean
	local byName: { [string]: boolean }, byInst: { [Instance]: boolean } = {}, {}
	for _, item in (ignore or {}) :: { string | Instance } do
		if type(item) == "string" then
			byName[item] = true
		else
			byInst[item] = true
		end
	end
	return function(inst: Instance): boolean return byInst[inst] == true or byName[inst.Name] == true end
end

local function boxFits(
	bMin: Vector2,
	bMax: Vector2,
	x0: number,
	y0: number,
	x1: number,
	y1: number,
	eps: number
): boolean
	return bMin.X >= x0 - eps and bMin.Y >= y0 - eps and bMax.X <= x1 + eps and bMax.Y <= y1 + eps
end

function Layout.noOverlap(container: Instance, opts: NoOverlapOptions?)
	registry.recordAssertion("layout")
	local tol, rec, ignored =
		if opts and opts.tolerance then opts.tolerance else 0.5,
		opts ~= nil and opts.recursive == true,
		makeIgnore(if opts then opts.ignore else nil)
	local function check(parent: Instance)
		local boxes: { { gui: GuiObject, min: Vector2, max: Vector2 } }, descend: { GuiObject } = {}, {}
		for _, ch in parent:GetChildren() do
			if ch:IsA("GuiObject") and not ignored(ch) and visibleChain(ch) then
				table.insert(descend, ch)
				if geometry.visible(ch) then
					local bMin, bMax = aabbOf(ch)
					if bMax.X - bMin.X > 0 and bMax.Y - bMin.Y > 0 then
						table.insert(boxes, { gui = ch, min = bMin, max = bMax })
					end
				end
			end
		end
		for i = 1, #boxes do
			local a = boxes[i]
			for j = i + 1, #boxes do
				local b = boxes[j]
				local ow, oh =
					math.min(a.max.X, b.max.X) - math.max(a.min.X, b.min.X),
					math.min(a.max.Y, b.max.Y) - math.max(a.min.Y, b.min.Y)
				if ow > tol and oh > tol then
					fail(
						`Layout.noOverlap failed in {parent:GetFullName()}: sibling "{a.gui.Name}" ({fmtBox(
							a.min,
							a.max
						)}) overlaps "{b.gui.Name}" ({fmtBox(b.min, b.max)}) by {fmtSize(ow, oh)}px`
					)
				end
			end
		end
		if rec then
			for _, g in descend do
				check(g)
			end
		end
	end
	check(container)
end

function Layout.fitsParent(child: GuiObject, margin: Margin?, tolerance: number?)
	registry.recordAssertion("layout")
	local eps, parent = tolerance or 0.5, child.Parent
	local mL, mT, mR, mB = unpackMargin(margin)
	if not parent or not parent:IsA("GuiBase2d") then
		fail(`Layout.fitsParent: {child:GetFullName()} has no GuiBase2d parent`)
	end
	local p = parent :: GuiBase2d
	local pp, ps, cp, csMax = p.AbsolutePosition, p.AbsoluteSize, aabbOf(child)
	local minX, minY, maxX, maxY = pp.X, pp.Y, pp.X + ps.X, pp.Y + ps.Y
	if p:IsA("ScrollingFrame") then
		local dir = p.ScrollingDirection
		local dn = if util.typeof(dir) == "EnumItem" then (dir :: any).Name else tostring(dir)
		local cs, ac = p.CanvasSize, p.AbsoluteCanvasSize
		local cw, ch = math.max(ac.X, ps.X * cs.X.Scale + cs.X.Offset), math.max(ac.Y, ps.Y * cs.Y.Scale + cs.Y.Offset)
		local okCp, cPos: Vector2? = pcall(function() return p.CanvasPosition end)
		local cx, cy = if okCp and cPos then cPos.X else 0, if okCp and cPos then cPos.Y else 0
		if dn == "X" or dn == "XY" or string.find(dn, "%.X$") ~= nil or string.find(dn, "%.XY$") ~= nil then
			minX, maxX = pp.X - cx, pp.X - cx + math.max(ps.X, cw)
		end
		if dn == "Y" or dn == "XY" or string.find(dn, "%.Y$") ~= nil or string.find(dn, "%.XY$") ~= nil then
			minY, maxY = pp.Y - cy, pp.Y - cy + math.max(ps.Y, ch)
		end
	end
	if not boxFits(cp, csMax, minX + mL, minY + mT, maxX - mR, maxY - mB, eps) then
		fail(
			string.format(
				"Layout.fitsParent failed: %s (%.1f, %.1f .. %.1f, %.1f) overflows parent %s (%.1f, %.1f, %.1fx%.1f)",
				child:GetFullName(),
				cp.X,
				cp.Y,
				csMax.X,
				csMax.Y,
				p:GetFullName(),
				pp.X,
				pp.Y,
				ps.X,
				ps.Y
			)
		)
	end
end

function Layout.within(descendant: GuiObject, ancestor: GuiBase2d, margin: Margin?, tolerance: number?)
	registry.recordAssertion("layout")
	local eps, mL, mT, mR, mB = tolerance or 0.5, unpackMargin(margin)
	local ap, aMax =
		ancestor.AbsolutePosition,
		v2(ancestor.AbsolutePosition.X + ancestor.AbsoluteSize.X, ancestor.AbsolutePosition.Y + ancestor.AbsoluteSize.Y)
	if ancestor:IsA("GuiObject") then
		ap, aMax = aabbOf(ancestor)
	end
	local rawMin, rawMax = aabbOf(descendant)
	if not (isFiniteV2(rawMin) and isFiniteV2(rawMax)) then
		fail(`Layout.within failed: {descendant:GetFullName()} has non-finite bounds`)
	end
	local b, clippedOut = clippedBounds(descendant, ancestor)
	if clippedOut then return end
	local cMin, cMax = if b ~= nil then b.min else rawMin, if b ~= nil then b.max else rawMax
	local b0, b1 = v2(ap.X + mL, ap.Y + mT), v2(aMax.X - mR, aMax.Y - mB)
	if not boxFits(cMin, cMax, b0.X, b0.Y, b1.X, b1.Y, eps) then
		fail(
			`Layout.within failed: {descendant:GetFullName()} ({fmtRange(cMin, cMax)}) escapes {ancestor:GetFullName()} ({fmtRange(
				b0,
				b1
			)})`
		)
	end
end

function Layout.fitsViewport(root: Instance, opts: FitsViewportOptions?)
	registry.recordAssertion("layout")
	local eps, ignored =
		if opts and opts.tolerance then opts.tolerance else 0.5, makeIgnore(if opts then opts.ignore else nil)
	local vpMin, vpMax = resolveViewportBounds(root, if opts then opts.viewport else nil)
	local function visit(obj: Instance)
		if ignored(obj) then return end
		if obj:IsA("GuiObject") then
			if not visibleChain(obj) then return end
			local pos, sz = obj.AbsolutePosition, obj.AbsoluteSize
			if not (isFiniteV2(pos) and isFiniteV2(sz)) then
				fail(`Layout.fitsViewport failed: {obj:GetFullName()} has non-finite bounds`)
			end
			if sz.X > 0 and sz.Y > 0 then
				local b, clippedOut = clippedBounds(obj, nil)
				if
					not clippedOut
					and b ~= nil
					and not boxFits(b.min, b.max, vpMin.X, vpMin.Y, vpMax.X, vpMax.Y, eps)
				then
					fail(
						`Layout.fitsViewport failed: {obj:GetFullName()} clipped bounds ({fmtRange(b.min, b.max)}) escape viewport ({fmtRange(
							vpMin,
							vpMax
						)})`
					)
				end
			end
			if clipsEffectively(obj) then return end
		end
		for _, ch in obj:GetChildren() do
			visit(ch)
		end
	end
	visit(root)
end

local function forEachDesc(root: Instance, ignore: { string | Instance }?, fn: (Instance) -> ())
	local ignored = makeIgnore(ignore)
	if not ignored(root) then fn(root) end
	for _, d in root:GetDescendants() do
		if not ignored(d) then fn(d) end
	end
end

function Layout.noTextOverflow(root: Instance, opts: NoTextOverflowOptions?)
	registry.recordAssertion("layout")
	local eps = if opts and opts.tolerance then opts.tolerance else 1.0
	forEachDesc(root, if opts then opts.ignore else nil, function(inst)
		if not (inst:IsA("TextLabel") or inst:IsA("TextButton") or inst:IsA("TextBox")) then return end
		local t = inst :: TextLabel
		if not geometry.visible(t) then return end
		local okCt, ct = pcall(function() return (t :: any).ContentText end)
		local rendered = if okCt and type(ct) == "string" then ct else t.Text
		if #rendered == 0 or not (t.TextTransparency < 1 - 1e-6) then return end
		local sc, cur: Instance? = 1, t
		while cur ~= nil do
			if cur:IsA("GuiBase2d") then
				for _, ch in cur:GetChildren() do
					if ch:IsA("UIScale") and type(ch.Scale) == "number" then
						sc *= if ch.Scale ~= ch.Scale or ch.Scale < 0 then 0 else ch.Scale
					end
				end
			end
			cur = cur.Parent
		end
		local sz, pX, pY = t.AbsoluteSize, 0, 0
		for _, ch in t:GetChildren() do
			if ch:IsA("UIPadding") then
				pX += sz.X * (ch.PaddingLeft.Scale + ch.PaddingRight.Scale) + (ch.PaddingLeft.Offset + ch.PaddingRight.Offset) * sc
				pY += sz.Y * (ch.PaddingTop.Scale + ch.PaddingBottom.Scale) + (ch.PaddingTop.Offset + ch.PaddingBottom.Offset) * sc
			end
		end
		local iw, ih, tb = math.max(0, sz.X - pX), math.max(0, sz.Y - pY), t.TextBounds
		if not t.TextFits or not (tb.X <= iw + eps and tb.Y <= ih + eps) then
			fail(
				`Layout.noTextOverflow failed: {t:GetFullName()} TextBounds ({fmtSize(tb.X, tb.Y)}) overflows inner bounds ({fmtSize(
					iw,
					ih
				)}), TextFits={tostring(t.TextFits)}, ContentText={string.format("%q", string.sub(rendered, 1, 40))}`
			)
		end
	end)
end

function Layout.minTouchTarget(root: Instance, opts: MinTouchTargetOptions?)
	registry.recordAssertion("layout")
	local rawMin = if opts and opts.minSize then opts.minSize else 44
	local minW, minH =
		if type(rawMin) == "number" then rawMin else rawMin.X, if type(rawMin) == "number" then rawMin else rawMin.Y
	forEachDesc(root, if opts then opts.ignore else nil, function(inst)
		if not (inst:IsA("GuiButton") or inst:IsA("TextBox")) then return end
		local g = inst :: GuiObject
		if not g.Active or not visibleChain(g) then return end
		local s, p = g.AbsoluteSize, g.AbsolutePosition
		if isFiniteV2(s) and (s.X <= 0 or s.Y <= 0) then return end
		if not (isFiniteV2(p) and isFiniteV2(s) and s.X + 0.5 >= minW and s.Y + 0.5 >= minH) then
			fail(
				`Layout.minTouchTarget failed: {g:GetFullName()} is {fmtSize(s.X, s.Y)}px, below minimum {fmtSize(
					minW,
					minH
				)}px`
			)
		end
	end)
end

function Layout.visible(gui: GuiObject)
	registry.recordAssertion("layout")
	if not geometry.visible(gui) then
		fail(
			`Layout.visible failed: {gui:GetFullName()} is not effectively visible (Visible={tostring(gui.Visible)}, AbsoluteSize={fmtSize(
				gui.AbsoluteSize.X,
				gui.AbsoluteSize.Y
			)})`
		)
	end
end

local EDGE_COORD: { [string]: (Vector2, Vector2) -> number } = {
	left = function(a, _) return a.X end,
	right = function(_, b) return b.X end,
	top = function(a, _) return a.Y end,
	bottom = function(_, b) return b.Y end,
	centerX = function(a, b) return (a.X + b.X) * 0.5 end,
	centerY = function(a, b) return (a.Y + b.Y) * 0.5 end,
}

function Layout.aligned(elements: { GuiObject }, edge: AlignEdge, tolerance: number?)
	registry.recordAssertion("layout")
	if #elements < 2 then return end
	local fn = EDGE_COORD[edge]
	if fn == nil then fail(`Layout.aligned: unknown edge '{tostring(edge)}'`) end
	local eps, ref = tolerance or 1.0, fn(aabbOf(elements[1]))
	for i = 2, #elements do
		local val = fn(aabbOf(elements[i]))
		if not (math.abs(val - ref) <= eps) then
			fail(
				string.format(
					"Layout.aligned(%q) failed: %s is at %.1fpx vs %s at %.1fpx (delta %.1fpx > %.1fpx)",
					edge,
					elements[i]:GetFullName(),
					val,
					elements[1]:GetFullName(),
					ref,
					math.abs(val - ref),
					eps
				)
			)
		end
	end
end

local function normAuditOpt(opt: any, shared: { string | Instance }?, scalarKey: string?): any
	if type(opt) == "table" and util.typeof(opt) == "table" then
		local out: any = table.clone(opt)
		if shared ~= nil then
			if out.ignore == nil then
				out.ignore = shared
			else
				local m = table.clone(shared)
				for _, item in out.ignore do
					table.insert(m, item)
				end
				out.ignore = m
			end
		end
		return out
	end
	local out: any = { ignore = shared }
	if scalarKey ~= nil and opt ~= true then out[scalarKey] = opt end
	return out
end

function Layout.audit(root: Instance, opts: AuditOptions?)
	registry.recordAssertion("layout")
	local o: any = opts or {}
	local shared = o.ignore
	if o.settle ~= false then Layout.settle(root, if type(o.settle) == "table" then o.settle else nil) end
	if o.viewport ~= false then
		Layout.fitsViewport(root, normAuditOpt(if o.viewport ~= nil then o.viewport else true, shared, "viewport"))
	end
	if o.overlap ~= false then
		local ovArgs = normAuditOpt(if o.overlap ~= nil then o.overlap else true, shared, nil)
		ovArgs.recursive = false
		local ignored = makeIgnore(ovArgs.ignore)
		local function visitOv(node: Instance)
			if ignored(node) then return end
			for _, ch in node:GetChildren() do
				if ch:IsA("UIListLayout") or ch:IsA("UIGridLayout") then
					Layout.noOverlap(node, ovArgs)
					break
				end
			end
			for _, ch in node:GetChildren() do
				if ch:IsA("GuiBase2d") or ch:IsA("Folder") then visitOv(ch) end
			end
		end
		visitOv(root)
	end
	if o.textOverflow ~= false then
		Layout.noTextOverflow(root, normAuditOpt(if o.textOverflow ~= nil then o.textOverflow else true, shared, nil))
	end
	if o.touchTargets ~= nil and o.touchTargets ~= false then
		Layout.minTouchTarget(root, normAuditOpt(o.touchTargets, shared, "minSize"))
	end
end

local function runMatrixOnce(
	mountFn: (container: Instance, preset: ViewportPreset, env: any?) -> any,
	opts: MatrixOptions
)
	registry.recordAssertion("layout")
	local presets: { ViewportPreset } = {}
	for _, entry in (if opts.presets ~= nil then opts.presets else DEFAULT_PRESETS) :: { any } do
		if type(entry) == "string" then
			local sz: Vector2? = PRESET_MAP[entry]
			if sz == nil then fail(`Layout.matrix: unknown device preset '{entry}'`) end
			table.insert(presets, { name = entry, size = sz :: Vector2 })
		elseif type(entry) == "table" and type(entry.name) == "string" and entry.size ~= nil then
			table.insert(presets, entry)
		else
			fail("Layout.matrix: preset entry must be a preset name or { name = string, size = Vector2 }")
		end
	end
	local isStudio = typeof(game) == "Instance"
	for _, preset in presets do
		local scratchEnv: any, container: Instance, screenCleanup: (() -> ())? = nil, nil :: any, nil
		if isStudio then
			local okP, players = pcall(game.GetService, game, "Players")
			local lp: Player? = if okP and players then (players :: Players).LocalPlayer else nil
			local parentGui: Instance? = if lp then lp:FindFirstChildOfClass("PlayerGui") else nil
			if parentGui == nil then
				local okS, sgui = pcall(game.GetService, game, "StarterGui")
				if okS then parentGui = sgui end
			end
			local sg, vf = Instance.new("ScreenGui"), Instance.new("Frame")
			sg.Name, sg.IgnoreGuiInset, sg.ResetOnSpawn, sg.Parent = `sert_Matrix_{preset.name}`, true, false, parentGui
			vf.Name, vf.BackgroundTransparency, vf.Position, vf.Size, vf.Parent =
				preset.name, 1, UDim2.fromOffset(0, 0), UDim2.fromOffset(preset.size.X, preset.size.Y), sg
			container, screenCleanup = vf, function() sg:Destroy() end
		else
			local prevActive, prevDriver = registry.activeEnv(), registry.getYieldDriver()
			scratchEnv = Env.new({ isClient = true, viewport = preset.size })
			registry.setActiveEnv(scratchEnv)
			local sg = scratchEnv.Instance.new("ScreenGui")
			sg.Name, sg.IgnoreGuiInset, sg.Parent = `sert_Matrix_{preset.name}`, true, scratchEnv.playerGui
			container = sg
			screenCleanup = function()
				scratchEnv:shutdown()
				registry.setActiveEnv(prevActive)
				registry.setYieldDriver(prevDriver)
			end
		end
		local okP, errP = pcall(function()
			local mounted = mountFn(container, preset, scratchEnv)
			local subj: Instance, userCleanup: (() -> ())? = container, nil
			if type(mounted) == "table" and util.typeof(mounted) ~= "Instance" and mounted.root ~= nil then
				subj, userCleanup = mounted.root, mounted.cleanup
			elseif mounted ~= nil and util.typeof(mounted) == "Instance" then
				subj = mounted
				if (mounted :: any).Parent == nil then (mounted :: any).Parent = container end
			end
			local okA, errA = pcall(function()
				if opts.settle ~= false then
					Layout.settle(subj, if type(opts.settle) == "table" then opts.settle else nil)
				end
				if opts.audit ~= false then
					local base: AuditOptions = if type(opts.audit) == "table" then table.clone(opts.audit) else {}
					base.settle = false
					if base.viewport == nil or base.viewport == true then
						base.viewport = { viewport = preset.size }
					elseif type(base.viewport) == "table" and base.viewport.viewport == nil then
						local vpCopy = table.clone(base.viewport)
						vpCopy.viewport = preset.size
						base.viewport = vpCopy
					end
					Layout.audit(subj, base)
				end
				if opts.check ~= nil then opts.check(subj, preset, scratchEnv) end
			end)
			if userCleanup ~= nil then pcall(userCleanup) end
			if not okA then error(errA, 0) end
		end)
		if screenCleanup ~= nil then pcall(screenCleanup) end
		if not okP then fail(`Layout.matrix [{preset.name} {preset.size.X}x{preset.size.Y}]: {tostring(errP)}`) end
	end
end

function Layout.matrix(
	nameOrMount: string | ((container: Instance, preset: ViewportPreset, env: any?) -> any),
	maybeMountOrOpts: (((container: Instance, preset: ViewportPreset, env: any?) -> any) | MatrixOptions)?,
	maybeOpts: MatrixOptions?
)
	if type(nameOrMount) == "string" then
		local mountFn = maybeMountOrOpts :: (container: Instance, preset: ViewportPreset, env: any?) -> any
		if type(mountFn) ~= "function" then fail("Layout.matrix: expected mount function as second argument") end
		local opts: MatrixOptions = maybeOpts or {}
		if not registry.inline() then
			local api: any = if opts.target ~= nil then (registry.api.test :: any)[opts.target] else registry.api.test
			return api(nameOrMount, function() runMatrixOnce(mountFn, opts) end)
		end
		runMatrixOnce(mountFn, opts)
	elseif type(nameOrMount) == "function" then
		runMatrixOnce(nameOrMount, (maybeMountOrOpts :: MatrixOptions?) or {})
	else
		fail("Layout.matrix: expected mount function or (name, mountFn, opts?)")
	end
end

return Layout

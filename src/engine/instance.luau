--!strict
-- Prototype-backed virtual `Instance` engine for `sert.env` and `sert.sim`.
-- Shares `InstanceMeta`, COW class default `_props` prototypes, and lazy child/signal/attr/tag tables.

local Util = require("../core/util")
local Audio = require("./audio")
local Datatypes = require("./datatypes")
local Generated = require("./generated")
local InputActions = require("./input_actions")
local Parallel = require("./parallel")
local Serialize = require("./serialize")
local Signal = require("./signal")

local function makeSet(words: string): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for _, w in string.split(words, " ") do
		if w ~= "" then out[w] = true end
	end
	return out
end

-- `Instance:QueryDescendants` selector grammar ----------------------------------------------------------------------
type SelectorAccess = {
	isA: (any, string) -> boolean,
	name: (any) -> string,
	hasTag: (any, string) -> boolean,
	attribute: (any, string) -> any,
	property: (any, string) -> any,
	parent: (any) -> any,
	children: (any) -> { any },
}
type SelectorCheck = (any, any) -> boolean
type SelectorComplex = { compounds: { { SelectorCheck } }, combinators: { string } }
type SelectorList = { SelectorComplex }

local Selector = {}
local function eqSelVal(actual: any, exp: string): boolean
	local k = type(actual)
	if k == "boolean" then return tostring(actual) == exp end
	if k == "number" then return tonumber(exp) == actual end
	if k == "string" then return actual == exp end
	if actual == nil then return false end
	local ok, nm = pcall(function(): any return actual.Name end)
	return (ok and nm == exp) or tostring(actual) == exp
end

local function parseSelector(source: string, access: SelectorAccess): SelectorList
	local pos, len = 1, #source
	local function fail(): never error(`QueryDescendants: invalid selector "{source}"`, 0) end
	local function peek(): string return string.sub(source, pos, pos) end
	local function pat(p: string): string?
		local s, e = string.find(source, p, pos)
		if s == nil then return nil end
		pos = (e :: number) + 1
		return string.sub(source, s, e :: number)
	end
	local function skipWs(): boolean return pat("^%s+") ~= nil end
	local function readVal(): string
		local q = peek()
		if q == '"' or q == "'" then
			local cl = string.find(source, q, pos + 1, true) or fail()
			local t = string.sub(source, pos + 1, (cl :: number) - 1)
			pos = (cl :: number) + 1
			return t
		end
		return pat("^[%w_%-%.]+") or fail()
	end
	local parseList: () -> SelectorList
	local function compound(): { SelectorCheck }?
		local checks: { SelectorCheck } = {}
		if peek() == "*" then
			pos += 1
			table.insert(checks, function(): boolean return true end)
		else
			local cls = pat("^[%a_][%w_%-]*")
			if cls ~= nil then table.insert(checks, function(i: any): boolean return access.isA(i, cls) end) end
		end
		while pos <= len do
			local c = peek()
			if c == "." or c == "#" then
				pos += 1
				local w = pat("^[%a_][%w_%-]*") or fail()
				local fn: SelectorCheck = if c == "."
					then function(i: any): boolean return access.hasTag(i, w) end
					else function(i: any): boolean return access.name(i) == w end
				table.insert(checks, fn)
			elseif c == "[" then
				pos += 1
				skipWs()
				local isAttr = peek() == "$"
				if isAttr then
					pos += 1
				end
				local key = pat("^[%a_][%w_%-]*") or fail()
				skipWs()
				local exp: string? = nil
				if peek() == "=" then
					pos += 1
					skipWs()
					exp = readVal()
					skipWs()
				end
				if peek() ~= "]" then fail() end
				pos += 1
				local rd: (any, string) -> any = if isAttr then access.attribute else access.property
				table.insert(checks, function(i: any): boolean
					local a = rd(i, key)
					return if exp == nil then a ~= nil else eqSelVal(a, exp)
				end)
			elseif c == ":" then
				pos += 1
				local ps = pat("^[%a_][%w_%-]*")
				if (ps ~= "not" and ps ~= "has") or peek() ~= "(" then fail() end
				pos += 1
				local inner = parseList()
				skipWs()
				if peek() ~= ")" then fail() end
				pos += 1
				local fn: SelectorCheck = if ps == "not"
					then function(i: any, sc: any): boolean return not Selector.matchList(i, inner, sc, access) end
					else function(i: any): boolean return Selector.any(i, inner, access) end
				table.insert(checks, fn)
			else
				break
			end
		end
		return if #checks > 0 then checks else nil
	end
	function parseList(): SelectorList
		local list: SelectorList = {}
		repeat
			local res: SelectorComplex = { compounds = {}, combinators = {} }
			skipWs()
			local pending = pat("^>>?") or ">>"
			while true do
				skipWs()
				table.insert(res.compounds, compound() or fail())
				table.insert(res.combinators, pending)
				local sp, ex = skipWs(), pat("^>>?")
				if ex ~= nil then
					pending = ex
				elseif sp and pos <= len and peek() ~= "," and peek() ~= ")" then
					pending = ">>"
				else
					break
				end
			end
			table.insert(list, res)
			skipWs()
			local more = peek() == ","
			if more then
				pos += 1
			end
		until not more
		return list
	end
	local list = parseList()
	skipWs()
	if pos <= len then fail() end
	return list
end

local function matchFrom(inst: any, cx: SelectorComplex, idx: number, scope: any, access: SelectorAccess): boolean
	for _, ch in cx.compounds[idx] do
		if not ch(inst, scope) then return false end
	end
	local link, p = cx.combinators[idx], access.parent(inst)
	if idx == 1 then
		if link == ">" then return p == scope end
		while p ~= nil do
			if p == scope then return true end
			p = access.parent(p)
		end
		return false
	end
	if link == ">" then return p ~= nil and p ~= scope and matchFrom(p, cx, idx - 1, scope, access) end
	while p ~= nil and p ~= scope do
		if matchFrom(p, cx, idx - 1, scope, access) then return true end
		p = access.parent(p)
	end
	return false
end
function Selector.matchList(inst: any, list: SelectorList, scope: any, access: SelectorAccess): boolean
	for _, c in list do
		if matchFrom(inst, c, #c.compounds, scope, access) then return true end
	end
	return false
end
local function walkSel(node: any, access: SelectorAccess, visit: (any) -> boolean): boolean
	for _, ch in access.children(node) do
		if visit(ch) or walkSel(ch, access, visit) then return true end
	end
	return false
end
function Selector.any(scope: any, list: SelectorList, access: SelectorAccess): boolean
	return walkSel(scope, access, function(d) return Selector.matchList(d, list, scope, access) end)
end
function Selector.query(scope: any, source: string, access: SelectorAccess): { any }
	if type(source) ~= "string" then error(`QueryDescendants: invalid selector "{tostring(source)}"`, 0) end
	local list, out = parseSelector(source, access), {}
	walkSel(scope, access, function(d)
		if Selector.matchList(d, list, scope, access) then table.insert(out, d) end
		return false
	end)
	return out
end

-- Core state & lookup sets ------------------------------------------------------------------------------------------
local Color3, UDim2, Vector2, Vector3, CFrame =
	Datatypes.Color3, Datatypes.UDim2, Datatypes.Vector2, Datatypes.Vector3, Datatypes.CFrame
local Rect, Font, Ray, Enum, customTypeof =
	Datatypes.Rect, Datatypes.Font, Datatypes.Ray, Datatypes.Enum, Datatypes.typeof
local rawget: (any, any) -> any = rawget
local InstanceDouble: { [string]: any } = {}
local nextStandaloneId, NONE, EMPTY_LIST: { any } = 0, table.freeze({}), table.freeze({} :: { any })

local function callEnv(env: any, k: string, ...: any): any
	local fn: any = if env ~= nil then env[k] else nil
	if type(fn) == "function" then return (fn :: (...any) -> ...any)(...) end
	return nil
end
local function isStrictEnv(env: any): boolean return if env ~= nil then env.strict ~= false else true end
local function assertSerialProp(env: any?, cls: string, key: any)
	if env == nil or env.strict ~= true then return end
	local isDesync: any = rawget(env, "_isDesynchronized")
	if type(isDesync) == "function" and (isDesync :: () -> boolean)() == true then
		error(`Property {cls}.{tostring(key)} is not safe to write or call in parallel`, 3)
	end
end
local function assertSerialOp(env: any?, label: string)
	if env ~= nil and env.strict == true then Parallel.assertSerial(env, label) end
end

type LayoutState = {
	dirty: { [any]: boolean },
	dirtyOrder: { any },
	hasDirty: boolean,
	flushing: boolean,
	anyGeomSig: boolean,
}
local function newLayoutState(): LayoutState
	return { dirty = {}, dirtyOrder = {}, hasDirty = false, flushing = false, anyGeomSig = false }
end
local standaloneLayout = newLayoutState()
local function getLayoutState(env: any): LayoutState
	if env == nil then return standaloneLayout end
	local st: LayoutState? = rawget(env, "_layoutState")
	if st == nil then
		st = newLayoutState()
		rawset(env, "_layoutState", st)
	end
	return st :: LayoutState
end

local LAYOUT_KEYS = makeSet(
	"Size Position AnchorPoint SizeConstraint AutomaticSize LayoutOrder Visible Name Text TextSize TextScaled TextWrapped RichText CanvasSize CanvasPosition AutomaticCanvasSize ScrollBarThickness ScrollingDirection FillDirection HorizontalAlignment VerticalAlignment SortOrder Padding Circular Wraps CellSize CellPadding FillDirectionMaxCells StartCorner PaddingTop PaddingBottom PaddingLeft PaddingRight Scale MinSize MaxSize AspectRatio AspectType DominantAxis FlexMode GrowRatio ShrinkRatio ItemLineAlignment IgnoreGuiInset ScreenInsets Rotation HorizontalFlex VerticalFlex"
)
local TEXT_CLASSES = makeSet("TextLabel TextButton TextBox")
local LAYOUT_MODS = makeSet(
	"UIListLayout UIGridLayout UIPageLayout UIPadding UIScale UISizeConstraint UIAspectRatioConstraint UIFlexItem"
)
local GEOM_PROPS = makeSet(
	"AbsoluteSize AbsolutePosition AbsoluteRotation AbsoluteContentSize AbsoluteCellSize AbsoluteCellCount AbsoluteCanvasSize AbsoluteWindowSize ContentText TextBounds TextFits"
)
local REMOTE_CLASSES = makeSet("RemoteEvent UnreliableRemoteEvent RemoteFunction")
local INPUT_CLASSES = makeSet("InputContext InputAction InputBinding")
local RAW_KEYS = makeSet("_factory _loader _onPropSet _mountPath _env _methods _kickFn _isService")
local APPEARANCE_CLASSES = makeSet("Accessory Shirt Pants ShirtGraphic BodyColors CharacterMesh Decal")
local ATTR_TYPES = makeSet(
	"boolean number string UDim UDim2 Color3 BrickColor Vector2 Vector3 CFrame Rect NumberRange ColorSequence NumberSequence EnumItem Font"
)
local LAZY_SIGS = makeSet(
	"Changed ChildAdded ChildRemoved DescendantAdded DescendantRemoving DescendantRemoved Destroying AncestryChanged AttributeChanged Activated Deactivated Equipped Unequipped MouseButton1Click MouseButton1Down MouseButton1Up MouseButton2Click MouseButton2Down MouseButton2Up MouseEnter MouseLeave MouseMoved MouseWheelForward MouseWheelBackward SelectionGained SelectionLost InputBegan InputChanged InputEnded Focused FocusLost TouchTap Died Running Jumping FreeFalling Seated HealthChanged StateChanged Touched TouchEnded Triggered PromptButtonHoldBegan PromptButtonHoldEnded PromptTriggered PromptShown PromptHidden Event OnServerEvent OnClientEvent CharacterAdded CharacterRemoving CharacterAppearanceLoaded Chatted Idled Ended Stopped Loaded Paused Resumed PageEnter PageLeave SendingMessage MessageReceived BubbleDisplayed MoveToFinished Completed PlayerAdded PlayerRemoving"
)

local relayout: (any) -> ()
local flushLayouts: (any?) -> ()
local markGeomSig: (any) -> ()
local parentDependsOnChildren: (any) -> boolean
local rebindRemoteSubtree: ((any) -> ())? = nil

-- Class hierarchy & schema ------------------------------------------------------------------------------------------
local SUPER_OVR: { [string]: string } = { CylinderPart = "BasePart" }
local function superclassOf(n: string): string? return SUPER_OVR[n] or Generated.superclass(n) end
local SUPERCLASS: { [string]: string } = setmetatable({}, {
	__index = function(_: any, n: any): string? return if type(n) == "string" then superclassOf(n) else nil end,
	__newindex = function() error("InstanceDouble.SUPERCLASS is read-only (it comes from the generated API dump)", 2) end,
}) :: any
local ANCESTORS: { [string]: { [string]: boolean } } = {}
local function isClass(actual: string, target: string): boolean
	if actual == target or target == "Instance" or target == "Object" then return true end
	local set = ANCESTORS[actual]
	if set == nil then
		set = {}
		local cur = superclassOf(actual)
		while cur ~= nil do
			set[cur], cur = true, superclassOf(cur)
		end
		ANCESTORS[actual] = set
	end
	return set[target] == true
end
InstanceDouble.SUPERCLASS, InstanceDouble.isClass = SUPERCLASS, isClass

export type MemberSpec = {
	kind: "property" | "event" | "method",
	default: any,
	type: string?,
	enum: string?,
	integer: string?,
	readOnly: boolean?,
	pluginRead: boolean?,
	pluginWrite: boolean?,
	fn: ((...any) -> ...any)?,
	generated: boolean?,
}
export type ClassSchema = {
	name: string,
	creatable: boolean,
	members: { [string]: MemberSpec },
	is: { [string]: boolean },
	defaults: { [string]: any },
	defaultsMeta: { __index: { [string]: any } },
	dumpDefaults: { [string]: string },
}

local HAND_SPECS: { [string]: { [string]: any } } = {}
local SERT_CREATABLE = makeSet("EditableImage EditableMesh TextSource")
local PRIM_TYPES: { [string]: string } =
	{ bool = "boolean", int = "number", int64 = "number", float = "number", double = "number", string = "string" }
local STR_DTS = makeSet("Content ContentId ProtectedString BinaryString")

local function genProp(info: Generated.Property): MemberSpec
	local cat, tn = info.category, info.typeName
	local kind: string? = if cat == "Primitive"
		then PRIM_TYPES[tn]
		elseif cat == "Enum" then "EnumItem"
		elseif cat == "Class" then "Instance"
		elseif STR_DTS[tn] then "string"
		elseif cat == "DataType" and Datatypes[tn] ~= nil then tn
		else nil
	local dflt: any = nil
	if info.default ~= nil then
		local ok, v = pcall(Generated.defaultValue, info.owner, info.name, Datatypes)
		if ok then dflt = v end
	end
	return {
		kind = "property",
		default = dflt,
		type = kind,
		enum = if cat == "Enum" then tn else nil,
		integer = if cat == "Primitive" and (tn == "int" or tn == "int64") then tn else nil,
		readOnly = info.readOnly,
		pluginRead = if info.pluginRead then true else nil,
		pluginWrite = if info.pluginWrite then true else nil,
		generated = true,
	}
end

local CLASSES: { [string]: ClassSchema } = {}
local function buildSchema(name: string): ClassSchema?
	local spec, inDump = HAND_SPECS[name], Generated.exists(name)
	if spec == nil and not inDump then return nil end
	local super = superclassOf(name)
	local parent = if super ~= nil then CLASSES[super] else nil
	local members: { [string]: MemberSpec } = if parent ~= nil then table.clone(parent.members) else {}
	local defaults: { [string]: any } = if parent ~= nil then table.clone(parent.defaults) else {}
	local dumpDefaults: { [string]: string } = if parent ~= nil then table.clone(parent.dumpDefaults) else {}
	local is: { [string]: boolean } = { [name] = true, Instance = true, Object = true }
	local cur = super
	while cur ~= nil do
		is[cur], cur = true, superclassOf(cur)
	end
	if inDump then
		local own = (Generated.class(name) :: Generated.Class).own
		for k, info in own.properties do
			local m = genProp(info)
			members[k], defaults[k] = m, m.default
			if m.default ~= nil then dumpDefaults[k] = name end
		end
		for kind, bucket in
			{ event = own.events, method = own.functions, property = own.callbacks } :: { [string]: { [string]: any } }
		do
			for k, info in bucket do
				local pl = if info.plugin then true else nil
				members[k] = { kind = kind :: any, default = nil, pluginRead = pl, pluginWrite = pl, generated = true }
			end
		end
	end
	if spec ~= nil then
		local ro = makeSet("ClassName " .. (spec.ro or ""))
		local props = spec.props or {}
		props.ClassName = name
		for k, d in props do
			local dm = members[k]
			local kd = if d == NONE then (if dm ~= nil then dm.type else "Instance") else customTypeof(d)
			members[k] = {
				kind = "property",
				default = d,
				type = kd,
				enum = if kd == "EnumItem" then tostring(d.EnumType) else nil,
				integer = if dm ~= nil and kd == "number" then dm.integer else nil,
				readOnly = ro[k] == true,
			}
			defaults[k], dumpDefaults[k] = if d == NONE then nil else d, nil
		end
		for k, fn in (spec.methods or {}) :: { [string]: (...any) -> ...any } do
			local dm = members[k]
			members[k] = {
				kind = "method",
				default = nil,
				fn = fn,
				pluginRead = if dm ~= nil then dm.pluginRead else nil,
				pluginWrite = if dm ~= nil then dm.pluginWrite else nil,
			}
		end
	end
	if defaults.Archivable == nil then defaults.Archivable = true end
	local schema: ClassSchema = {
		name = name,
		creatable = if inDump
			then SERT_CREATABLE[name] == true or (Generated.creatable(name) and not Generated.isService(name))
			else spec ~= nil and not spec.abstract,
		members = members,
		is = is,
		defaults = defaults,
		defaultsMeta = { __index = defaults },
		dumpDefaults = dumpDefaults,
	}
	rawset(CLASSES, name, schema)
	return schema
end
setmetatable(
	CLASSES,
	{ __index = function(_: any, n: any): ClassSchema? return if type(n) == "string" then buildSchema(n) else nil end }
)
local function sameProp(a: any, b: any): boolean return a == b or (a ~= a and b ~= b) end

-- Shared Instance signals, hierarchy & spatial tracking -------------------------------------------------------------
local InstanceMeta: { [string]: any } = { __type = "Instance" }
local function makeEnvSignal(env: any): any
	local fn: ((any) -> any)? = if env ~= nil then env.signal else nil
	return if fn ~= nil then fn(env) else Signal.new()
end
local function getSignal(inst: any, name: string): any
	if name == "Changed" and rawget(inst, "_isGui") == true then markGeomSig(inst) end
	local sigs = rawget(inst, "_signals")
	if sigs == nil then
		sigs = {}
		rawset(inst, "_signals", sigs)
	end
	local sig = sigs[name]
	if sig == nil then
		local ps = inst._props[name]
		sig = if ps ~= nil and ps ~= NONE then ps else makeEnvSignal(rawget(inst, "_env"))
		sigs[name] = sig
	end
	return sig
end
local function fireIf(sigs: { [string]: any }?, key: string, ...: any)
	if sigs ~= nil and sigs[key] ~= nil then sigs[key]:Fire(...) end
end
local function firePropChanged(inst: any, key: string, value: any)
	fireIf(rawget(inst, "_propSignals"), key)
	local sigs = rawget(inst, "_signals")
	if sigs ~= nil and sigs.Changed ~= nil then
		if isClass(inst._props.ClassName, "ValueBase") then
			if key == "Value" then sigs.Changed:Fire(if value == NONE then nil else value) end
		else
			sigs.Changed:Fire(key)
		end
	end
end
local function walkDesc(node: any, out: { any })
	for _, c in rawget(node, "_children") or EMPTY_LIST do
		table.insert(out, c)
		walkDesc(c, out)
	end
end
local function collectSubtree(root: any): { any }
	local out = { root }
	walkDesc(root, out)
	return out
end
local function subtreeHasSig(root: any, key: string): boolean
	local sigs = rawget(root, "_signals")
	if sigs ~= nil and sigs[key] ~= nil then return true end
	for _, c in rawget(root, "_children") or EMPTY_LIST do
		if subtreeHasSig(c, key) then return true end
	end
	return false
end
local function findAnc(self: any, match: (any, any) -> boolean, target: any): any
	local cur = rawget(self, "_parent")
	while cur ~= nil do
		if match(cur, target) then return cur end
		cur = rawget(cur, "_parent")
	end
	return nil
end
local function isInDataModel(env: any, inst: any): boolean
	local g = if env ~= nil then env.game else nil
	return g ~= nil and (rawequal(inst, g) or findAnc(inst, rawequal, g) ~= nil)
end
InstanceDouble.isInDataModel = isInDataModel
local function isLockedService(inst: any, env: any): boolean
	if rawget(inst, "_isService") == true then return true end
	local cls = inst._props.ClassName
	return cls == "DataModel"
		or (env ~= nil and env.game == inst)
		or (Generated.isService(cls) and env ~= nil and rawget(inst, "_parent") == env.game)
end
local function parentNameOf(node: any): string
	return if type(node) == "table" and node._props ~= nil then tostring(node._props.Name) else "NULL"
end
local function lockedErr(inst: any, curP: any, newP: any, level: number): never
	error(
		`The Parent property of {inst._props.Name} is locked, current parent: {parentNameOf(curP)}, new parent {parentNameOf(
			newP
		)}`,
		level
	)
end
local function findWsOf(node: any?): any
	local cur = node
	while cur ~= nil do
		if cur._props.ClassName == "Workspace" then return cur end
		cur = rawget(cur, "_parent")
	end
	return nil
end
local function trackSpatial(node: any, oldWs: any, newWs: any)
	if rawget(node, "_hasBasePart") ~= true then return end
	if rawget(node, "_isBasePart") == true then
		if oldWs ~= nil then
			local idxMap = rawget(oldWs, "_spatialIdx")
			local idx = if idxMap ~= nil then idxMap[node] else nil
			if idx ~= nil then
				local list = rawget(oldWs, "_spatialParts")
				local last = #list
				local tail = list[last]
				list[idx], list[last], idxMap[node] = tail, nil, nil
				if idx ~= last then idxMap[tail] = idx end
			end
		end
		if newWs ~= nil then
			local list, idxMap = rawget(newWs, "_spatialParts"), rawget(newWs, "_spatialIdx")
			if list == nil then
				list, idxMap = {}, {}
				rawset(newWs, "_spatialParts", list)
				rawset(newWs, "_spatialIdx", idxMap)
			end
			if idxMap[node] == nil then
				local p = #list + 1
				list[p], idxMap[node] = node, p
			end
		end
	end
	for _, c in rawget(node, "_children") or EMPTY_LIST do
		trackSpatial(c, oldWs, newWs)
	end
end
local function propFlag(start: any, field: string)
	local a = start
	while a ~= nil and rawget(a, field) ~= true do
		rawset(a, field, true)
		a = rawget(a, "_parent")
	end
end
local function validateParent(inst: any, newP: any?)
	if newP == nil then return end
	if type(newP) ~= "table" or rawget(newP, "_isInstance") ~= true then
		error(`invalid argument #3 (Instance expected, got {customTypeof(newP)})`, 4)
	end
	if rawget(newP, "_destroyed") == true or rawget(newP, "_destroying") == true then
		lockedErr(inst, rawget(inst, "_parent"), newP, 5)
	end
	if newP == inst or newP:IsDescendantOf(inst) then
		error(
			`Attempt to set parent of {inst:GetFullName()} to {newP:GetFullName()} would result in circular reference`,
			4
		)
	end
end
local function fireAncestors(start: any, sigName: string, inst: any, cachedSub: { any }?, skipDest: boolean): { any }?
	local anc, sub = start, cachedSub
	while anc ~= nil do
		if not skipDest or not rawget(anc, "_destroying") then
			local sigs = rawget(anc, "_signals")
			if sigs ~= nil and sigs[sigName] ~= nil then
				sub = sub or collectSubtree(inst)
				for _, node in sub :: { any } do
					sigs[sigName]:Fire(node)
				end
			end
		end
		anc = rawget(anc, "_parent")
	end
	return sub
end
local function indexTagNode(env: any, node: any, tag: string, add: boolean, fireSig: boolean)
	local list = env._tags[tag]
	if add then
		if rawget(node, "_destroyed") == true then return end
		if list == nil then
			list = {}
			env._tags[tag] = list
		end
		if table.find(list, node) ~= nil then return end
		local to = rawget(node, "_tagOrder")
		local myOrd, pos = if to ~= nil then to[tag] or math.huge else math.huge, #list + 1
		for i, o in list do
			local om = rawget(o, "_tagOrder")
			if myOrd < (if om ~= nil then om[tag] or math.huge else math.huge) then
				pos = i
				break
			end
		end
		table.insert(list, pos, node)
		if fireSig and env._tagAddedSignals[tag] ~= nil then env._tagAddedSignals[tag]:Fire(node) end
	elseif list ~= nil then
		local idx = table.find(list, node)
		if idx ~= nil then
			table.remove(list, idx)
			if fireSig and env._tagRemovedSignals[tag] ~= nil then env._tagRemovedSignals[tag]:Fire(node) end
		end
	end
end

local function setParent(inst: any, newP: any?, allowDetach: boolean?)
	local env = rawget(inst, "_env")
	if not allowDetach then assertSerialProp(env, inst._props.ClassName, "Parent") end
	if isLockedService(inst, env) then lockedErr(inst, rawget(inst, "_parent"), newP, 4) end
	if not allowDetach and (rawget(inst, "_destroyed") == true or rawget(inst, "_destroying") == true) then
		lockedErr(inst, nil, newP, 4)
	end
	validateParent(inst, newP)
	local oldP = rawget(inst, "_parent")
	if oldP == newP then return end
	local myGen = (rawget(inst, "_reparentGen") or 0) + 1
	rawset(inst, "_reparentGen", myGen)
	local wasInDM = env ~= nil and isInDataModel(env, inst)
	local oldWs = if rawget(inst, "_hasBasePart") == true then findWsOf(oldP) else nil
	local remSub: { any }? = nil
	if oldP ~= nil then
		remSub = fireAncestors(oldP, "DescendantRemoving", inst, nil, true)
		if
			rawget(inst, "_reparentGen") ~= myGen
			or rawget(inst, "_destroyed") == true
			or (not allowDetach and rawget(inst, "_destroying") == true)
		then
			return
		end
		validateParent(inst, newP)
		local oldCh = rawget(oldP, "_children")
		if oldCh ~= nil then
			local idx = table.find(oldCh, inst)
			if idx ~= nil then table.remove(oldCh, idx) end
		end
	end
	rawset(inst, "_parent", newP)
	if newP ~= nil then
		local nCh = rawget(newP, "_children")
		if nCh == nil then
			nCh = {}
			rawset(newP, "_children", nCh)
		end
		table.insert(nCh, inst)
		for _, fl in { "_hasGui", "_subtreeGeomSig", "_hasBasePart", "_hasRemote" } do
			if rawget(inst, fl) == true then propFlag(newP, fl) end
		end
	end
	if rawget(inst, "_hasBasePart") == true then
		local newWs = findWsOf(newP)
		if oldWs ~= newWs then trackSpatial(inst, oldWs, newWs) end
	end
	if rawget(inst, "_hasRemote") == true and rebindRemoteSubtree ~= nil then
		(rebindRemoteSubtree :: (any) -> ())(inst)
	end
	local nowInDM = env ~= nil and isInDataModel(env, inst)
	if oldP ~= nil then
		if not rawget(oldP, "_destroying") then fireIf(rawget(oldP, "_signals"), "ChildRemoved", inst) end
		fireAncestors(oldP, "DescendantRemoved", inst, remSub, true)
	end
	if newP ~= nil and rawget(inst, "_reparentGen") == myGen then
		fireIf(rawget(newP, "_signals"), "ChildAdded", inst)
		fireAncestors(newP, "DescendantAdded", inst, nil, false)
	end
	if rawget(inst, "_reparentGen") ~= myGen then return end
	if subtreeHasSig(inst, "AncestryChanged") then
		for _, node in collectSubtree(inst) do
			fireIf(rawget(node, "_signals"), "AncestryChanged", inst, newP)
		end
	end
	if rawget(inst, "_reparentGen") ~= myGen then return end
	firePropChanged(inst, "Parent", newP)
	if rawget(inst, "_reparentGen") ~= myGen then return end
	if wasInDM ~= nowInDM and env ~= nil then
		for _, node in collectSubtree(inst) do
			for tag in rawget(node, "_tags") or EMPTY_LIST do
				indexTagNode(env, node, tag, nowInDM, true)
			end
		end
	end
	if rawget(inst, "_reparentGen") ~= myGen then return end
	if rawget(inst, "_hasGui") == true then
		if
			oldP ~= nil
			and not rawget(oldP, "_destroying")
			and (LAYOUT_MODS[inst._props.ClassName] or parentDependsOnChildren(oldP))
		then
			relayout(oldP)
		end
		if not rawget(inst, "_destroying") then relayout(inst) end
	end
	local cls = inst._props.ClassName
	if cls == "Wire" then
		Audio.syncWire(inst)
	elseif INPUT_CLASSES[cls] and env ~= nil then
		InputActions.evaluate(env)
	end
	callEnv(env, "_onReparent", inst, newP)
end

-- GUI geometry ------------------------------------------------------------------------------------------------------
local function enumName(v: any, dflt: string): string
	if v == nil then return dflt end
	local k = type(v)
	return if k == "string"
		then v
		elseif (k == "table" or k == "userdata") and v.Name ~= nil then tostring(v.Name)
		else dflt
end
local function containerOf(inst: any): any
	return findAnc(inst, function(c) return isClass(c._props.ClassName, "GuiBase2d") end, nil)
end
local function vec2Of(inst: any): any
	local env = rawget(inst, "_env")
	return (if env ~= nil and env.datatypes ~= nil then env.datatypes else Datatypes).Vector2
end
local function setGeom(inst: any, key: string, val: any)
	if inst._props[key] ~= val then
		inst._props[key] = val
		firePropChanged(inst, key, val)
	end
end
local function udimPx(u: any, basis: number, s: number): number
	return if u == nil then 0 else (u.Scale or 0) * basis + (u.Offset or 0) * s
end
local function udim2Px(d: any, w: number, h: number, s: number): (number, number)
	if d == nil then return 0, 0 end
	return udimPx(d.X, w, s), udimPx(d.Y, h, s)
end
local function safeScale(s: any): number return if type(s) == "number" and s == s and s >= 0 then s else 0 end
local function localScale(inst: any): number
	local f = 1
	for _, c in rawget(inst, "_children") or EMPTY_LIST do
		if c._props.ClassName == "UIScale" and c._props.Scale ~= nil then
			f *= safeScale(c._props.Scale)
		end
	end
	return f
end
local function ancestorScaleRot(node: any): (number, number)
	local f, r, cur = 1, 0, rawget(node, "_parent")
	while cur ~= nil do
		if isClass(cur._props.ClassName, "GuiBase2d") then
			f *= localScale(cur)
			if type(cur._props.Rotation) == "number" then
				r += cur._props.Rotation
			end
		end
		cur = rawget(cur, "_parent")
	end
	return f, r
end
local function paddingOf(c: any, cw: number, ch: number, s: number): (number, number, number, number)
	for _, chld in rawget(c, "_children") or EMPTY_LIST do
		if chld._props.ClassName == "UIPadding" then
			local p = chld._props
			return udimPx(p.PaddingLeft, cw, s),
				udimPx(p.PaddingRight, cw, s),
				udimPx(p.PaddingTop, ch, s),
				udimPx(p.PaddingBottom, ch, s)
		end
	end
	return 0, 0, 0, 0
end
local function innerBox(c: any, s: number): (number, number, number, number, number, number, number, number)
	if c == nil then return 0, 0, 0, 0, 0, 0, 0, 0 end
	local p = c._props
	local cs, cp = p.AbsoluteSize, p.AbsolutePosition
	local cw, ch, cx, cy =
		if cs then cs.X else 0, if cs then cs.Y else 0, if cp then cp.X else 0, if cp then cp.Y else 0
	local pL, pR, pT, pB = 0, 0, 0, 0
	if isClass(p.ClassName, "GuiBase2d") then
		pL, pR, pT, pB = paddingOf(c, cw, ch, s)
	end
	local sp = if isClass(p.ClassName, "ScrollingFrame") then p.CanvasPosition else nil
	local sX, sY = if sp then sp.X or 0 else 0, if sp then sp.Y or 0 else 0
	return cx + pL - sX, cy + pT - sY, math.max(0, cw - pL - pR), math.max(0, ch - pT - pB), pL, pR, pT, pB
end
local function alignPos(align: string, orig: number, avail: number, span: number): number
	return if align == "Center"
		then orig + (avail - span) * 0.5
		elseif align == "Right" or align == "Bottom" then orig + avail - span
		else orig
end
local function applyConstraints(
	inst: any,
	w: number,
	h: number,
	pW: number?,
	pH: number?,
	inhS: number?,
	skipLocal: boolean?
): (number, number)
	local ch = rawget(inst, "_children")
	if ch == nil then return w, h end
	local inh, sf, sc: any, ac: any = if type(inhS) == "number" then safeScale(inhS) else 1, 1, nil, nil
	for _, c in ch do
		local cls = c._props.ClassName
		if cls == "UIScale" and c._props.Scale ~= nil then
			sf *= safeScale(c._props.Scale)
		elseif cls == "UISizeConstraint" and sc == nil then
			sc = c._props
		elseif cls == "UIAspectRatioConstraint" and ac == nil then
			ac = c._props
		end
	end
	if sc ~= nil then
		local mn, mx = sc.MinSize, sc.MaxSize
		local mnX: number, mnY: number = if mn then mn.X * inh else 0, if mn then mn.Y * inh else 0
		local mxX: number = if mx then (if mx.X == math.huge then math.huge else mx.X * inh) else math.huge
		local mxY: number = if mx then (if mx.Y == math.huge then math.huge else mx.Y * inh) else math.huge
		w = math.clamp(w, mnX, math.max(mnX, mxX))
		h = math.clamp(h, mnY, math.max(mnY, mxY))
	end
	if ac ~= nil and type(ac.AspectRatio) == "number" and ac.AspectRatio > 0 then
		local r: number, aT, dom =
			ac.AspectRatio, enumName(ac.AspectType, "FitWithinMaxSize"), enumName(ac.DominantAxis, "Width")
		if aT == "ScaleWithParentSize" then
			if dom == "Height" then
				w = h * r
			else
				h = w / r
			end
			if pW ~= nil and pH ~= nil and pW > 0 and pH > 0 and (w > pW or h > pH) then
				local s = math.min(pW / w, pH / h)
				w, h = w * s, h * s
			end
		elseif w > 0 and h > 0 then
			if w / r <= h then
				h = w / r
			else
				w = h * r
			end
		else
			if dom == "Height" then
				w = h * r
			else
				h = w / r
			end
		end
	end
	return if skipLocal == true then w else w * sf, if skipLocal == true then h else h * sf
end

local function measureText(vis: string, fs: number, wrap: boolean, availW: number): (number, number)
	if #vis == 0 then return 0, 0 end
	local cw, lh, lines, maxW = fs * 0.55, math.ceil(fs * 1.2), 0, 0
	local function push(n: number)
		lines, maxW = lines + 1, math.max(maxW, n * cw)
	end
	for _, para in string.split(vis, "\n") do
		if not wrap or availW <= 0 or #para * cw <= availW + 1e-6 then
			push(#para)
		else
			local words, cur, maxC = string.split(para, " "), 0, math.max(1, math.floor(availW / math.max(cw, 0.1)))
			for _, word in words do
				local wl = #word
				if wl * cw > availW + 1e-6 then
					if cur > 0 then push(cur) end
					local rem = wl
					while rem > maxC do
						push(maxC)
						rem -= maxC
					end
					cur = rem
				elseif cur == 0 then
					cur = wl
				elseif (cur + 1 + wl) * cw <= availW + 1e-6 then
					cur += 1 + wl
				else
					push(cur)
					cur = wl
				end
			end
			if cur > 0 or #words == 0 then push(cur) end
		end
	end
	return math.ceil(maxW - 1e-9), lines * lh
end
InstanceDouble.measureText = measureText

local RICH_ENT: { [string]: string } = { lt = "<", gt = ">", amp = "&", quot = '"', apos = "'" }
local function visibleTextOf(p: any): string
	local t = tostring(p.Text or "")
	return if p.RichText == true
		then (string.gsub(string.gsub(string.gsub(t, "<[bB][rR]%s*/?>", "\n"), "<[^>]+>", ""), "&(%a+);", RICH_ENT))
		else t
end
local function updateTypography(inst: any, absSize: any, effScale: number)
	local p = inst._props
	if not TEXT_CLASSES[p.ClassName] then return end
	local V2, vis = vec2Of(inst), visibleTextOf(p)
	setGeom(inst, "ContentText", vis)
	if #vis == 0 or effScale <= 0 then
		setGeom(inst, "TextBounds", V2.new(0, 0))
		setGeom(inst, "TextFits", true)
		return
	end
	local ts = (if type(p.TextSize) == "number" and p.TextSize > 0 then p.TextSize else 14) * effScale
	local aw, ah = if absSize then absSize.X else 0, if absSize then absSize.Y else 0
	local w, h: number
	if p.TextScaled == true and aw > 0 and ah > 0 then
		local lo, hi, bw, bh = 1, 100, measureText(vis, 1, true, aw)
		while lo <= hi do
			local mid = (lo + hi) // 2
			local mw, mh = measureText(vis, mid, true, aw)
			if mw <= aw + 0.5 and mh <= ah + 0.5 then
				bw, bh, lo = mw, mh, mid + 1
			else
				hi = mid - 1
			end
		end
		w, h = math.min(bw, math.floor(aw)), math.min(bh, math.floor(ah))
	else
		w, h = measureText(vis, ts, p.TextWrapped == true, aw)
	end
	setGeom(inst, "TextBounds", V2.new(w, h))
	setGeom(inst, "TextFits", w <= aw + 0.5 and h <= ah + 0.5)
end
local function childSize(inst: any, cw: number, ch: number, s: number): any
	local pin = rawget(inst, "_absPin")
	if pin ~= nil and pin.size ~= nil then return pin.size end
	local p = inst._props
	local sc = enumName(p.SizeConstraint, "RelativeXY")
	local w, h = udim2Px(p.Size, if sc == "RelativeYY" then ch else cw, if sc == "RelativeXX" then cw else ch, s)
	w, h = applyConstraints(inst, w, h, cw, ch, s)
	return vec2Of(inst).new(w, h)
end
local function childPos(inst: any, sz: any, cx: number, cy: number, cw: number, ch: number, s: number): any
	local pin = rawget(inst, "_absPin")
	if pin ~= nil and pin.position ~= nil then return pin.position end
	local p = inst._props
	local px, py = udim2Px(p.Position, cw, ch, s)
	local a = p.AnchorPoint
	return vec2Of(inst).new(cx + px - (if a then a.X else 0) * sz.X, cy + py - (if a then a.Y else 0) * sz.Y)
end
local FLEX_MODES: { [string]: { number } } = { Grow = { 1, 0 }, Shrink = { 0, 1 }, Fill = { 1, 1 } }
local function flexRatios(inst: any, pMode: string): (number, number)
	for _, c in rawget(inst, "_children") or EMPTY_LIST do
		if c._props.ClassName == "UIFlexItem" then
			local m = enumName(c._props.FlexMode, "None")
			if m == "Custom" then
				return math.max(0, tonumber(c._props.GrowRatio) or 0), math.max(0, tonumber(c._props.ShrinkRatio) or 0)
			end
			local fm = FLEX_MODES[m]
			return if fm then fm[1] else 0, if fm then fm[2] else 0
		end
	end
	return if pMode == "Fill" then 1 else 0, if pMode == "Fill" then 1 else 0
end
local function sortGui(ch: { any }, sortOrder: any): { any }
	local byName = enumName(sortOrder, "LayoutOrder") == "Name"
	local idx: { { c: any, i: number, o: number, n: string } } = {}
	for i, c in ch do
		local ro = c._props.LayoutOrder
		table.insert(idx, { c = c, i = i, o = if type(ro) == "number" then ro else 0, n = tostring(c._props.Name) })
	end
	table.sort(idx, function(a: any, b: any)
		if byName then return if a.n ~= b.n then a.n < b.n else a.i < b.i end
		return if a.o ~= b.o then a.o < b.o else a.i < b.i
	end)
	local out = table.create(#idx)
	for i, e in idx do
		out[i] = e.c
	end
	return out
end
local function partLayout(ch: { any }, sortOrder: any, skipGL: boolean): ({ any }, { any })
	local vis, oth = {}, {}
	for _, c in ch do
		local cls = c._props.ClassName
		if isClass(cls, "GuiObject") then
			table.insert(if c._props.Visible ~= false then vis else oth, c)
		elseif not (skipGL and (cls == "UIListLayout" or cls == "UIGridLayout")) then
			table.insert(oth, c)
		end
	end
	return sortGui(vis, sortOrder), oth
end
local function measureExtent(ch: { any }?, lObj: any?, cx: number, cy: number, rW: number, rH: number): (number, number)
	if lObj ~= nil then
		local acs = lObj._props.AbsoluteContentSize
		if acs ~= nil then return math.max(rW, acs.X), math.max(rH, acs.Y) end
	elseif ch ~= nil then
		for _, c in ch do
			if isClass(c._props.ClassName, "GuiObject") and c._props.Visible ~= false then
				local cp, cs = c._props.AbsolutePosition, c._props.AbsoluteSize
				if cp ~= nil and cs ~= nil then
					rW, rH = math.max(rW, cp.X - cx + cs.X), math.max(rH, cp.Y - cy + cs.Y)
				end
			end
		end
	end
	return rW :: number, rH :: number
end

local layoutSubtree: (any, boolean?, number?, number?) -> ()
function layoutSubtree(node: any, posByLayout: boolean?, inhScaleArg: number?, pRotArg: number?)
	if rawget(node, "_hasGui") ~= true then return end
	local p, V2 = node._props, vec2Of(node)
	local cls = p.ClassName
	local isBase, isObj = isClass(cls, "GuiBase2d"), isClass(cls, "GuiObject")
	local inhS, pRot = inhScaleArg or 0, pRotArg or 0
	if inhScaleArg == nil or pRotArg == nil then
		local aS, aR = ancestorScaleRot(node)
		inhS, pRot = if inhScaleArg ~= nil then inhScaleArg else aS, if pRotArg ~= nil then pRotArg else aR
	end
	local effS = inhS * (if isBase then localScale(node) else 1)
	local absRot = pRot + (if isBase and type(p.Rotation) == "number" then p.Rotation else 0)

	if isBase then
		setGeom(node, "AbsoluteRotation", absRot)
		local pin = rawget(node, "_absPin")
		if isClass(cls, "LayerCollector") then
			if pin ~= nil and pin.size ~= nil then
				setGeom(node, "AbsoluteSize", pin.size)
			else
				local env, par = rawget(node, "_env"), rawget(node, "_parent")
				local bSz: any = if par ~= nil
						and isClass(par._props.ClassName, "BasePlayerGui")
						and par._props.AbsoluteSize ~= nil
					then par._props.AbsoluteSize
					elseif env ~= nil then rawget(env, "_viewport")
					else nil
				if bSz ~= nil then
					local iN = if p.ScreenInsets ~= nil then p.ScreenInsets.Name else nil
					if
						isClass(cls, "ScreenGui")
						and p.IgnoreGuiInset ~= true
						and iN ~= "None"
						and iN ~= "DeviceSafeInsets"
						and env ~= nil
					then
						local gs: any = if env._services ~= nil then env._services.GuiService else nil
						if gs == nil and env.getService ~= nil then
							local ok, s = pcall(env.getService, env, "GuiService")
							if ok then gs = s end
						end
						if gs ~= nil then
							local okI, tl, br = pcall(function(): (any, any) return gs:GetGuiInset() end)
							if okI and tl ~= nil then
								bSz = V2.new(
									math.max(0, bSz.X - tl.X - (if br then br.X else 0)),
									math.max(0, bSz.Y - tl.Y - (if br then br.Y else 0))
								)
							end
						end
					end
					setGeom(node, "AbsoluteSize", bSz)
				end
			end
			if pin ~= nil and pin.position ~= nil then setGeom(node, "AbsolutePosition", pin.position) end
		elseif isObj and not posByLayout then
			local cx, cy, cw, ch = innerBox(containerOf(node), inhS)
			local sz = childSize(node, cw, ch, inhS)
			setGeom(node, "AbsoluteSize", sz)
			setGeom(node, "AbsolutePosition", childPos(node, sz, cx, cy, cw, ch, inhS))
		end
	end
	if TEXT_CLASSES[cls] then updateTypography(node, p.AbsoluteSize, effS) end

	local children = rawget(node, "_children")
	local listL: any, gridL: any, pageL: any = nil, nil, nil
	for _, c in children or EMPTY_LIST do
		local cn = c._props.ClassName
		if cn == "UIListLayout" and listL == nil then
			listL = c
		elseif cn == "UIGridLayout" and gridL == nil then
			gridL = c
		elseif cn == "UIPageLayout" and pageL == nil then
			pageL = c
		end
	end
	local cX, cY, cW, cH, pL, pR, pT, pB = innerBox(node, effS)
	local other: { any }? = children

	if isBase and listL ~= nil and children ~= nil then
		local lp = listL._props
		local ordered: { any }
		ordered, other = partLayout(children, lp.SortOrder, true)
		for _, c in ordered do
			setGeom(c, "AbsoluteSize", childSize(c, cW, cH, effS))
			if enumName(c._props.AutomaticSize, "None") ~= "None" then layoutSubtree(c, true, effS, absRot) end
		end
		local isH = enumName(lp.FillDirection, "Vertical") == "Horizontal"
		local hA, vA = enumName(lp.HorizontalAlignment, "Left"), enumName(lp.VerticalAlignment, "Top")
		local mFlex, mAvail =
			enumName(if isH then lp.HorizontalFlex else lp.VerticalFlex, "None"), if isH then cW else cH
		local gap = udimPx(lp.Padding, mAvail, effS)
		local lines: { { items: { any }, main: number, cross: number } }, cur = {}, { items = {}, main = 0, cross = 0 }
		for _, c in ordered do
			local cs = c._props.AbsoluteSize
			local cm, cc = if isH then cs.X else cs.Y, if isH then cs.Y else cs.X
			if lp.Wraps == true and #cur.items > 0 and mAvail > 0 and cur.main + gap + cm > mAvail + 0.5 then
				table.insert(lines, cur)
				cur = { items = {}, main = 0, cross = 0 }
			end
			if #cur.items > 0 then
				cur.main += gap
			end
			table.insert(cur.items, c)
			cur.main, cur.cross = cur.main + cm, math.max(cur.cross, cc)
		end
		if #cur.items > 0 then table.insert(lines, cur) end
		for _, line in lines do
			local delta = mAvail - line.main
			if math.abs(delta) > 1e-6 and mAvail > 0 then
				local totW, ws: { number } = 0, {}
				for i, c in line.items do
					local pin, w = rawget(c, "_absPin"), 0
					if pin == nil or pin.size == nil then
						local gr, sh = flexRatios(c, mFlex)
						w = if delta > 0 then gr else sh
					end
					ws[i], totW = w, totW + w
				end
				if totW > 0 then
					line.main, line.cross = math.max(0, (#line.items - 1) * gap), 0
					for i, c in line.items do
						local w, cs = ws[i], c._props.AbsoluteSize
						local nw, nh = cs.X, cs.Y
						if w > 0 then
							local adj, cS = delta * (w / totW), effS * localScale(c)
							nw, nh =
								if isH then math.max(0, nw + adj) else nw, if isH then nh else math.max(0, nh + adj)
							nw, nh = applyConstraints(c, nw, nh, cW, cH, cS, true)
							local nv = V2.new(nw, nh)
							setGeom(c, "AbsoluteSize", nv)
							if TEXT_CLASSES[c._props.ClassName] then updateTypography(c, nv, cS) end
						end
						line.main += if isH then nw else nh
						line.cross = math.max(line.cross, if isH then nh else nw)
					end
				end
			end
		end
		local totM, totC = 0, 0
		for i, line in lines do
			totM, totC = math.max(totM, line.main), totC + (if i > 1 then gap else 0) + line.cross
		end
		setGeom(listL, "AbsoluteContentSize", V2.new(if isH then totM else totC, if isH then totC else totM))
		local cCur = if isH then alignPos(vA, cY, cH, totC) else alignPos(hA, cX, cW, totC)
		for _, line in lines do
			local mCur = if isH then alignPos(hA, cX, cW, line.main) else alignPos(vA, cY, cH, line.main)
			local cBox = if #lines == 1 then (if isH then cH else cW) else line.cross
			local cOrig = if #lines == 1 then (if isH then cY else cX) else cCur
			for _, c in line.items do
				local cs, pin = c._props.AbsoluteSize, rawget(c, "_absPin")
				if pin == nil or pin.position == nil then
					setGeom(
						c,
						"AbsolutePosition",
						V2.new(
							if isH then mCur else alignPos(hA, cOrig, cBox, cs.X),
							if isH then alignPos(vA, cOrig, cBox, cs.Y) else mCur
						)
					)
				end
				layoutSubtree(c, true, effS, absRot)
				mCur += (if isH then cs.X else cs.Y) + gap
			end
			cCur += line.cross + gap
		end
	elseif isBase and gridL ~= nil and children ~= nil then
		local gp = gridL._props
		local ordered: { any }
		ordered, other = partLayout(children, gp.SortOrder, true)
		local cellW, cellH = udim2Px(gp.CellSize, cW, cH, effS)
		local padX, padY = udim2Px(gp.CellPadding, cW, cH, effS)
		local isV, maxC, n =
			enumName(gp.FillDirection, "Horizontal") == "Vertical", gp.FillDirectionMaxCells or 0, #ordered
		local prim = math.max(
			1,
			math.floor(
				((if isV then cH else cW) + (if isV then padY else padX))
					/ math.max(1, (if isV then cellH else cellW) + (if isV then padY else padX))
			)
		)
		if maxC > 0 then prim = math.min(prim, maxC) end
		local sec = if n > 0 then math.ceil(n / prim) else 0
		local cols, rows = if isV then sec else prim, if isV then prim else sec
		local uC, uR =
			if n == 0 then 0 elseif isV then cols else math.min(n, cols),
			if n == 0 then 0 elseif isV then math.min(n, rows) else rows
		local tW, tH =
			if n > 0 then uC * cellW + math.max(0, uC - 1) * padX else 0,
			if n > 0 then uR * cellH + math.max(0, uR - 1) * padY else 0
		setGeom(gridL, "AbsoluteContentSize", V2.new(tW, tH))
		setGeom(gridL, "AbsoluteCellSize", V2.new(cellW, cellH))
		setGeom(gridL, "AbsoluteCellCount", V2.new(uC, uR))
		local sc = enumName(gp.StartCorner, "TopLeft")
		local fX, fY = sc == "TopRight" or sc == "BottomRight", sc == "BottomLeft" or sc == "BottomRight"
		local stX, stY =
			alignPos(enumName(gp.HorizontalAlignment, "Left"), cX, cW, tW),
			alignPos(enumName(gp.VerticalAlignment, "Top"), cY, cH, tH)
		for i, c in ordered do
			local c0, r0 =
				if isV then (i - 1) // rows else (i - 1) % cols, if isV then (i - 1) % rows else (i - 1) // cols
			local col, row, pin =
				if fX and uC > 0 then uC - 1 - c0 else c0,
				if fY and uR > 0 then uR - 1 - r0 else r0,
				rawget(c, "_absPin")
			if pin == nil or pin.size == nil then
				local w, h = applyConstraints(c, cellW, cellH, cellW, cellH, effS)
				setGeom(c, "AbsoluteSize", V2.new(w, h))
			end
			if pin == nil or pin.position == nil then
				setGeom(c, "AbsolutePosition", V2.new(stX + col * (cellW + padX), stY + row * (cellH + padY)))
			end
			layoutSubtree(c, true, effS, absRot)
		end
	elseif isBase and pageL ~= nil and children ~= nil then
		local pp = pageL._props
		local ordered: { any }
		ordered, other = partLayout(children, pp.SortOrder, false)
		local n = #ordered
		if n == 0 then
			setGeom(pageL, "AbsoluteContentSize", V2.new(0, 0))
		else
			local isH = enumName(pp.FillDirection, "Horizontal") ~= "Vertical"
			local hA, vA = enumName(pp.HorizontalAlignment, "Left"), enumName(pp.VerticalAlignment, "Top")
			local padPx, curP = udimPx(pp.Padding, if isH then cW else cH, effS), pp.CurrentPage
			if
				curP == NONE
				or curP == nil
				or rawget(curP, "_destroyed") == true
				or rawget(curP, "_parent") ~= node
				or curP._props.Visible == false
			then
				curP = ordered[1]
			end
			local curIdx, stX, stY =
				table.find(ordered, curP) or 1, if isH then cW + padPx else 0, if isH then 0 else cH + padPx
			for i, c in ordered do
				local rel, pin = i - curIdx, rawget(c, "_absPin")
				if pp.Circular == true and n >= 3 then
					rel = if rel > n * 0.5 then rel - n elseif rel < -n * 0.5 then rel + n else rel
				end
				local sz = if pin ~= nil and pin.size ~= nil then pin.size else childSize(c, cW, cH, effS)
				setGeom(c, "AbsoluteSize", sz)
				if pin == nil or pin.position == nil then
					setGeom(
						c,
						"AbsolutePosition",
						V2.new(alignPos(hA, cX + rel * stX, cW, sz.X), alignPos(vA, cY + rel * stY, cH, sz.Y))
					)
				end
				layoutSubtree(c, true, effS, absRot)
			end
			setGeom(
				pageL,
				"AbsoluteContentSize",
				V2.new(
					if isH then math.max(0, n * cW + math.max(0, n - 1) * padPx) else cW,
					if isH then cH else math.max(0, n * cH + math.max(0, n - 1) * padPx)
				)
			)
		end
	end
	for _, c in other or EMPTY_LIST do
		layoutSubtree(c, false, effS, absRot)
	end

	local actL = listL or gridL or pageL
	if isObj then
		local pin, am = rawget(node, "_absPin"), enumName(p.AutomaticSize, "None")
		local aX, aY = am == "X" or am == "XY", am == "Y" or am == "XY"
		if (aX or aY) and (pin == nil or pin.size == nil) then
			local rW, rH = 0, 0
			if TEXT_CLASSES[cls] then
				local ts = (if type(p.TextSize) == "number" and p.TextSize > 0 then p.TextSize else 14) * effS
				if ts > 0 then
					rW, rH = measureText(visibleTextOf(p), ts, p.TextWrapped == true and not aX, cW)
				end
			end
			rW, rH = measureExtent(children, actL, cX, cY, rW, rH)
			local curS = p.AbsoluteSize or V2.new(0, 0)
			local nw, nh = applyConstraints(
				node,
				if aX then math.max(curS.X, rW + pL + pR) else curS.X,
				if aY then math.max(curS.Y, rH + pT + pB) else curS.Y,
				nil,
				nil,
				effS,
				true
			)
			if nw ~= curS.X or nh ~= curS.Y then
				local nSz = V2.new(nw, nh)
				setGeom(node, "AbsoluteSize", nSz)
				if not posByLayout and (pin == nil or pin.position == nil) then
					local cx, cy, cw, ch = innerBox(containerOf(node), inhS)
					setGeom(node, "AbsolutePosition", childPos(node, nSz, cx, cy, cw, ch, inhS))
				end
				if TEXT_CLASSES[cls] then updateTypography(node, nSz, effS) end
			end
		end
	end
	if isClass(cls, "ScrollingFrame") then
		local curS = p.AbsoluteSize or V2.new(0, 0)
		setGeom(node, "AbsoluteWindowSize", curS)
		local cvW, cvH = udim2Px(p.CanvasSize, curS.X, curS.Y, effS)
		local ac = enumName(p.AutomaticCanvasSize, "None")
		if ac ~= "None" then
			local rW, rH = measureExtent(children, actL, cX, cY, 0, 0)
			if ac == "X" or ac == "XY" then cvW = math.max(cvW, rW + pL + pR) end
			if ac == "Y" or ac == "XY" then cvH = math.max(cvH, rH + pT + pB) end
		end
		setGeom(node, "AbsoluteCanvasSize", V2.new(cvW, cvH))
	end
end

function parentDependsOnChildren(par: any): boolean
	local pc = par._props.ClassName
	if not isClass(pc, "GuiBase2d") then return false end
	if isClass(pc, "ScrollingFrame") or enumName(par._props.AutomaticSize, "None") ~= "None" then return true end
	for _, c in rawget(par, "_children") or EMPTY_LIST do
		local n = c._props.ClassName
		if n == "UIListLayout" or n == "UIGridLayout" or n == "UIPageLayout" then return true end
	end
	return false
end
local function findLayoutRoot(inst: any): any
	local root = if LAYOUT_MODS[inst._props.ClassName] then rawget(inst, "_parent") or inst else inst
	local start, cur = root, root
	while cur ~= nil do
		if
			cur ~= start
			and isClass(cur._props.ClassName, "GuiBase2d")
			and enumName(cur._props.AutomaticSize, "None") == "None"
		then
			break
		end
		local par = rawget(cur, "_parent")
		if par == nil then break end
		if isClass(par._props.ClassName, "GuiBase2d") then
			if parentDependsOnChildren(par) then
				root, cur = par, par
			else
				break
			end
		else
			cur = par
		end
	end
	return root
end
local function flushLoop(st: LayoutState)
	while st.hasDirty do
		local order = st.dirtyOrder
		st.hasDirty, st.dirty, st.dirtyOrder = false, {}, {}
		local roots: { [any]: boolean }, rOrd: { any } = {}, {}
		for _, inst in order do
			if rawget(inst, "_destroyed") ~= true and rawget(inst, "_destroying") ~= true then
				local r = findLayoutRoot(inst)
				if not roots[r] then
					roots[r] = true
					table.insert(rOrd, r)
				end
			end
		end
		for _, r in rOrd do
			local hasAnc = findAnc(r, function(a: any): boolean return roots[a] == true end, nil)
			if hasAnc == nil then layoutSubtree(r, false) end
		end
	end
end
function flushLayouts(env: any?)
	local st = getLayoutState(env)
	if not st.hasDirty or st.flushing then return end
	st.flushing = true
	local ok, err = (pcall :: any)(flushLoop, st)
	st.flushing = false
	if not ok then error(err, 0) end
end
function markGeomSig(inst: any)
	local env = rawget(inst, "_env")
	local st = getLayoutState(env)
	if st.hasDirty then flushLayouts(env) end
	st.anyGeomSig = true
	rawset(inst, "_hasGeomSig", true)
	propFlag(inst, "_subtreeGeomSig")
end
function relayout(inst: any)
	if rawget(inst, "_hasGui") ~= true or rawget(inst, "_destroyed") == true then return end
	local env = rawget(inst, "_env")
	local st = getLayoutState(env)
	if not st.dirty[inst] then
		st.dirty[inst] = true
		table.insert(st.dirtyOrder, inst)
	end
	st.hasDirty = true
	if st.anyGeomSig and rawget(findLayoutRoot(inst), "_subtreeGeomSig") == true then flushLayouts(env) end
end
InstanceDouble.flushLayouts = flushLayouts
InstanceDouble.relayout = function(inst: any)
	relayout(inst)
	flushLayouts(rawget(inst, "_env"))
end
function InstanceDouble.setAbsolute(inst: any, size: any?, position: any?)
	if
		type(inst) ~= "table"
		or rawget(inst, "_isInstance") ~= true
		or not isClass(inst._props.ClassName, "GuiBase2d")
	then
		error("setAbsolute: expected a GuiBase2d Instance", 2)
	end
	if size == nil and position == nil then
		rawset(inst, "_absPin", nil)
	else
		local pin = rawget(inst, "_absPin") or {}
		pin.size, pin.position = size or pin.size, position or pin.position
		rawset(inst, "_absPin", pin)
	end
	relayout(inst)
end

-- Base Instance methods ---------------------------------------------------------------------------------------------
local selectorAccess: SelectorAccess = {
	isA = function(i, c) return i:IsA(c) :: boolean end,
	name = function(i) return i._props.Name end,
	hasTag = function(i, t)
		local ts = rawget(i, "_tags")
		return ts ~= nil and ts[t] == true
	end,
	attribute = function(i, n)
		local a = rawget(i, "_attributes")
		return if a ~= nil then a[n] else nil
	end,
	property = function(i, n)
		local env = rawget(i, "_env")
		if GEOM_PROPS[n] and getLayoutState(env).hasDirty then flushLayouts(env) end
		local v = i._props[n]
		return if v == NONE then nil else v
	end,
	parent = function(i) return rawget(i, "_parent") end,
	children = function(i) return rawget(i, "_children") or EMPTY_LIST end,
}

local BaseMethods: { [string]: (self: any, ...any) -> ...any } = {}
function BaseMethods.IsA(self: any, tgt: string): boolean
	local sch = rawget(self, "_schema") or CLASSES[self._props.ClassName]
	return if sch ~= nil then sch.is[tgt] == true else isClass(self._props.ClassName, tgt)
end
function BaseMethods.GetFullName(self: any): string
	local env = rawget(self, "_env")
	local stopAt, parts, cur =
		if env ~= nil then env.game else nil, { tostring(self._props.Name) }, rawget(self, "_parent")
	while cur ~= nil and cur ~= stopAt do
		table.insert(parts, tostring(cur._props.Name))
		cur = rawget(cur, "_parent")
	end
	local n = #parts
	for i = 1, n // 2 do
		parts[i], parts[n - i + 1] = parts[n - i + 1], parts[i]
	end
	return table.concat(parts, ".")
end
function BaseMethods.GetDebugId(self: any): string return tostring(rawget(self, "_id") or 0) end
function BaseMethods.GetChildren(self: any): { any }
	local ch = rawget(self, "_children")
	if ch == nil then return {} end
	if rawget(self, "_destroying") ~= true then return table.clone(ch) end
	local out = {}
	for _, c in ch do
		if rawget(c, "_parent") == self then table.insert(out, c) end
	end
	return out
end
function BaseMethods.GetDescendants(self: any): { any }
	local out = {}
	walkDesc(self, out)
	return out
end
local function findChild(self: any, match: (any, string) -> boolean, tgt: string, rec: boolean?): any
	local ch = rawget(self, "_children")
	if ch == nil then return nil end
	for _, c in ch do
		if match(c, tgt) then return c end
	end
	if rec then
		for _, c in ch do
			local f = findChild(c, match, tgt, true)
			if f ~= nil then return f end
		end
	end
	return nil
end
local function matchName(i: any, n: string): boolean return i._props.Name == n end
local function matchClass(i: any, c: string): boolean return i._props.ClassName == c end
BaseMethods.FindFirstChild = function(s: any, n: string, r: boolean?): any return findChild(s, matchName, n, r) end
BaseMethods.FindFirstChildOfClass = function(s: any, c: string, r: boolean?): any return findChild(s, matchClass, c, r) end
BaseMethods.FindFirstChildWhichIsA = function(s: any, c: string, r: boolean?): any
	return findChild(s, BaseMethods.IsA, c, r)
end
BaseMethods.FindFirstAncestor = function(s: any, n: string): any return findAnc(s, matchName, n) end
BaseMethods.FindFirstAncestorOfClass = function(s: any, c: string): any return findAnc(s, matchClass, c) end
BaseMethods.FindFirstAncestorWhichIsA = function(s: any, c: string): any return findAnc(s, BaseMethods.IsA, c) end
BaseMethods.GetActor = function(s: any): any return findAnc(s, matchClass, "Actor") end
BaseMethods.IsDescendantOf = function(s: any, a: any): boolean return findAnc(s, rawequal, a) ~= nil end
BaseMethods.IsAncestorOf = function(s: any, d: any): boolean
	return type(d) == "table" and rawget(d, "_isInstance") == true and BaseMethods.IsDescendantOf(d, s)
end
BaseMethods.QueryDescendants = function(s: any, sel: string): { any } return Selector.query(s, sel, selectorAccess) end
BaseMethods.ClearAllChildren = function(s: any)
	assertSerialOp(rawget(s, "_env"), "Function Instance.ClearAllChildren")
	local ch = rawget(s, "_children")
	if ch ~= nil then
		for _, c in table.clone(ch) :: { any } do
			if rawget(c, "_parent") == s then c:Destroy() end
		end
	end
end

function BaseMethods.WaitForChild(self: any, name: string, timeOut: number?): any
	local found = BaseMethods.FindFirstChild(self, name)
	if found ~= nil then return found end
	local env = rawget(self, "_env")
	found = callEnv(env, "_resolveMountedServerChild", self, name)
	if found ~= nil then return found end
	if
		rawget(self, "_destroyed") == true
		or (timeOut ~= nil and (timeOut ~= timeOut or timeOut <= 0))
		or (env == nil and (timeOut ~= nil or not coroutine.isyieldable()))
	then
		return nil
	end
	local arrived: any = if env == nil then Signal.new() else callEnv(env, "_immediateSignal", env) or env:signal()
	local conn = self.ChildAdded:Connect(function(c: any)
		if c._props.Name == name then arrived:Fire(c) end
	end)
	local dConn = self.Destroying:Connect(function() arrived:Fire(nil) end)
	local timer: thread?, warnT: thread? = nil, nil
	if env ~= nil then
		if timeOut ~= nil then
			timer = env.task.delay(timeOut, function()
				timer = nil
				arrived:Fire(nil)
			end)
		else
			warnT = env.task.delay(5, function()
				warnT = nil
				if BaseMethods.FindFirstChild(self, name) == nil then
					local wf = (if env.globals ~= nil then env.globals.warn else nil) or env._warn
					if wf ~= nil then wf(`Infinite yield possible on '{self:GetFullName()}:WaitForChild("{name}")'`) end
				end
			end)
		end
	end
	local failure: string? = nil
	while true do
		local ok, res = pcall(arrived.Wait, arrived)
		if ok then
			found = res
			break
		end
		failure = tostring(res)
		if
			env == nil
			or not (timer ~= nil or (env._canStep ~= nil and env._canStep()))
			or string.find(failure :: string, "did not fire within", 1, true) == nil
		then
			break
		end
		failure = nil
	end
	conn:Disconnect()
	dConn:Disconnect()
	if timer ~= nil then env.task.cancel(timer) end
	if warnT ~= nil then env.task.cancel(warnT) end
	if failure ~= nil then
		local reason = string.match(failure, "Signal:Wait%(%): (.*)$")
		if reason == nil then error(failure, 0) end
		reason = if string.find(reason, "nothing scheduled", 1, true) ~= nil
			then "nothing scheduled can add it (pass a timeout, or add the child before waiting)"
			else (string.gsub(reason, "^the signal did not fire", "it did not arrive"))
		error(`WaitForChild("{name}") on {self:GetFullName()}: {reason}`, 2)
	end
	return found
end

local function wakeRpcWaiters(inst: any, prop: string)
	local map = rawget(inst, "_rpcWaiters")
	local list = if type(map) == "table" then map[prop] else nil
	if list == nil then return end
	map[prop] = nil
	local env = rawget(inst, "_env")
	local sched = if env ~= nil then env._sched else nil
	if sched ~= nil then
		for _, wt in list do
			if coroutine.status(wt) == "suspended" then sched:resume(wt) end
		end
	end
end

local function disconnectSignals(node: any, keepDeferred: boolean?, parentDest: boolean?)
	for k, s in rawget(node, "_signals") or EMPTY_LIST do
		if
			Signal.is(s)
			and (not keepDeferred or (k ~= "Destroying" and k ~= "AncestryChanged" and (parentDest or k ~= "Changed")))
		then
			s:DisconnectAll()
		end
	end
	if rawget(node, "_hasPropSignal") == true then
		for _, v in node._props do
			if Signal.is(v) then v:DisconnectAll() end
		end
	end
	for k, s in rawget(node, "_propSignals") or EMPTY_LIST do
		if not keepDeferred or parentDest or k ~= "Parent" then s:DisconnectAll() end
	end
	for _, s in rawget(node, "_attrSignals") or EMPTY_LIST do
		s:DisconnectAll()
	end
end

local function destroyNode(self: any, parentDest: boolean?)
	local env = rawget(self, "_env")
	if isLockedService(self, env) then lockedErr(self, rawget(self, "_parent"), nil, 4) end
	if rawget(self, "_destroyed") == true or rawget(self, "_destroying") == true then return end
	rawset(self, "_destroying", true)
	local sigs = rawget(self, "_signals")
	if sigs ~= nil and sigs.Destroying ~= nil then sigs.Destroying:FireImmediate() end
	if rawget(self, "_parent") ~= nil then
		if not parentDest then
			setParent(self, nil, true)
		else
			rawset(self, "_reparentGen", (rawget(self, "_reparentGen") or 0) + 1)
			rawset(self, "_parent", nil)
		end
	end
	if env ~= nil then
		for tag in rawget(self, "_tags") or EMPTY_LIST do
			indexTagNode(env, self, tag, false, false)
		end
	end
	local ch = rawget(self, "_children")
	if ch ~= nil then
		for i = 1, #ch do
			local c = ch[i]
			if c ~= nil and rawget(c, "_parent") == self then destroyNode(c, true) end
		end
		rawset(self, "_children", nil)
	end
	local cls = self._props.ClassName
	if env ~= nil then
		if env._focusedBox == self then env._focusedBox = nil end
		local cols = env._layerCollectors
		if cols ~= nil and cols[self] then
			cols[self] = nil
			local lc = env._layerCollectorList
			local idx = if lc ~= nil then table.find(lc, self) else nil
			if idx ~= nil then table.remove(lc, idx) end
		end
	end
	rawset(self, "_destroyed", true)
	rawset(self, "_destroying", nil)
	if cls == "Actor" then
		Parallel.cleanupActor(self)
	elseif cls == "Wire" or Audio.isAudioNode(cls) then
		Audio.onInstanceDestroy(self)
	elseif INPUT_CLASSES[cls] and env ~= nil then
		InputActions.evaluate(env)
	elseif REMOTE_CLASSES[cls] then
		self._props.OnServerInvoke, self._props.OnClientInvoke = nil, nil
		for _, f in { "_boundServerChannels", "_boundClientChannels" } do
			local b = rawget(self, f)
			if b ~= nil then
				for _, c in b do
					c:Disconnect()
				end
				table.clear(b)
			end
		end
		wakeRpcWaiters(self, "OnServerInvoke")
		wakeRpcWaiters(self, "OnClientInvoke")
		local rn, rcb = rawget(self, "_boundRpcName"), rawget(self, "_boundRpcCb")
		if rn ~= nil and rcb ~= nil and env ~= nil then
			local srv = env.server or (if env.client then env.client.server else nil)
			local net = env.peerBridge or (if srv ~= nil then srv._net else nil)
			if net ~= nil and net.rpc ~= nil then
				local rpc, prop =
					net:rpc(rn, env.client), if env.client == nil then "OnServerInvoke" else "OnClientInvoke"
				if rpc ~= nil and rpc[prop] == rcb then rpc[prop] = nil end
			end
			rawset(self, "_boundRpcName", nil)
			rawset(self, "_boundRpcCb", nil)
		end
	end
	if
		rawget(self, "_signals") ~= nil
		or rawget(self, "_propSignals") ~= nil
		or rawget(self, "_attrSignals") ~= nil
		or rawget(self, "_hasPropSignal") == true
	then
		local deferFn = if env ~= nil then env._deferSignal else nil
		if deferFn ~= nil then
			disconnectSignals(self, true, parentDest)
			deferFn(disconnectSignals, self)
		else
			disconnectSignals(self)
		end
	end
	callEnv(env, "_onDestroy", self)
end
function BaseMethods.Destroy(self: any)
	assertSerialOp(rawget(self, "_env"), "Function Instance.Destroy")
	destroyNode(self, false)
end

local function copyVal(val: any): any
	return Util.copy(
		val,
		{ map = function(v: any): (boolean, any) return customTypeof(v) ~= "table" and type(v) ~= "buffer", v end }
	)
end
local function copyNode(self: any): any
	local copy = InstanceDouble.createInstance(rawget(self, "_env"), self._props.ClassName, nil, true)
	for k, v in self._props do
		if k ~= "ClassName" and k ~= "Parent" then
			if v == NONE then
				copy._props[k] = NONE
			else
				local kd = customTypeof(v)
				if kd ~= "RBXScriptSignal" and kd ~= "Instance" then
					copy._props[k] = if kd == "table" or type(v) == "buffer" then copyVal(v) else v
				end
			end
		end
	end
	local attrs = rawget(self, "_attributes")
	if attrs ~= nil then
		local cl: { [string]: any } = {}
		for a, v in attrs do
			cl[a] = copyVal(v)
		end
		rawset(copy, "_attributes", cl)
	end
	local tags = rawget(self, "_tags")
	if tags ~= nil then
		local to, ord: { string } = rawget(self, "_tagOrder"), {}
		for t in tags do
			table.insert(ord, t)
		end
		table.sort(ord, function(a: any, b: any)
			local oa, ob =
				if to ~= nil then to[a] or math.huge else math.huge, if to ~= nil then to[b] or math.huge else math.huge
			return if oa ~= ob then oa < ob else a < b
		end)
		for _, t in ord do
			BaseMethods.AddTag(copy, t)
		end
	end
	rawset(copy, "_factory", rawget(self, "_factory"))
	rawset(copy, "_loader", rawget(self, "_loader"))
	return copy
end
local function cloneSubtree(self: any, map: { [any]: any }): any
	if self._props.Archivable == false or isLockedService(self, rawget(self, "_env")) then return nil end
	local copy = copyNode(self)
	map[self] = copy
	for _, c in rawget(self, "_children") or EMPTY_LIST do
		local cc = cloneSubtree(c, map)
		if cc ~= nil then cc.Parent = copy end
	end
	return copy
end
local function cloneInst(self: any, deep: boolean): any
	local env = rawget(self, "_env")
	assertSerialOp(env, if deep then "Function Instance.Clone" else "Function Instance.fromExisting")
	if rawget(self, "_hasGui") == true and getLayoutState(env).hasDirty then flushLayouts(env) end
	local map: { [any]: any } = {}
	local root: any = if deep then cloneSubtree(self, map) else copyNode(self)
	if root == nil then return nil end
	if not deep then map[self] = root end
	for src, copy in map do
		for k, v in src._props do
			if k ~= "ClassName" and k ~= "Parent" and customTypeof(v) == "Instance" then
				copy._props[k] = if not deep
					then v
					elseif map[v] ~= nil then map[v]
					elseif v == self or BaseMethods.IsDescendantOf(v, self) then NONE
					else v
			end
		end
		if deep then
			for a, v in rawget(copy, "_attributes") or EMPTY_LIST do
				if customTypeof(v) == "Instance" then copy._attributes[a] = map[v] or v end
			end
		end
	end
	for _, copy in map do
		if copy._props.ClassName == "Wire" then Audio.syncWire(copy) end
	end
	if isClass(root._props.ClassName, "GuiBase2d") then relayout(root) end
	return root
end
BaseMethods.Clone = function(s: any): any return cloneInst(s, true) end
InstanceDouble.fromExisting = function(ex: any): any return cloneInst(ex, false) end

local function lazyMapSig(self: any, field: string, key: string): any
	local m = rawget(self, field)
	if m == nil then
		m = {}
		rawset(self, field, m)
	end
	if m[key] == nil then m[key] = makeEnvSignal(rawget(self, "_env")) end
	return m[key]
end
function BaseMethods.GetPropertyChangedSignal(self: any, prop: string): any
	if isStrictEnv(rawget(self, "_env")) then
		local sch = rawget(self, "_schema") or CLASSES[self._props.ClassName]
		local m = if sch ~= nil then sch.members[prop] else nil
		if m == nil or m.kind ~= "property" then error(`{prop} is not a valid property name.`, 2) end
	end
	if GEOM_PROPS[prop] and rawget(self, "_isGui") == true then markGeomSig(self) end
	return lazyMapSig(self, "_propSignals", prop)
end
function BaseMethods.GetAttribute(self: any, attr: string): any
	local a = rawget(self, "_attributes")
	return if a ~= nil then a[attr] else nil
end
function BaseMethods.SetAttribute(self: any, attr: string, value: any)
	assertSerialOp(rawget(self, "_env"), "Function Instance.SetAttribute")
	if
		type(attr) ~= "string"
		or not string.match(attr, "^[%w_%.%-/]+$")
		or #attr > 100
		or string.sub(attr, 1, 3) == "RBX"
	then
		error(`Attribute name "{tostring(attr)}" is invalid`, 2)
	end
	local kd = customTypeof(value)
	if value ~= nil and not ATTR_TYPES[kd] then error(`{kd} is not a supported attribute type`, 2) end
	local attrs = rawget(self, "_attributes")
	if attrs == nil then
		if value == nil then return end
		attrs = {}
		rawset(self, "_attributes", attrs)
	end
	if not sameProp(attrs[attr], value) then
		attrs[attr] = value
		fireIf(rawget(self, "_attrSignals"), attr)
		fireIf(rawget(self, "_signals"), "AttributeChanged", attr)
		callEnv(rawget(self, "_env"), "_onAttrSet", self, attr, value)
	end
end
function BaseMethods.GetAttributes(self: any): { [string]: any }
	local a = rawget(self, "_attributes")
	return if a ~= nil then table.clone(a) else {}
end
function BaseMethods.GetAttributeChangedSignal(self: any, attr: string): any
	return lazyMapSig(self, "_attrSignals", attr)
end

local function mutateTag(self: any, tag: string, add: boolean)
	local env = rawget(self, "_env")
	assertSerialOp(env, if add then "Function Instance.AddTag" else "Function Instance.RemoveTag")
	local tags = rawget(self, "_tags")
	if add then
		if tags == nil then
			tags = {}
			rawset(self, "_tags", tags)
		end
		if tags[tag] then return end
		tags[tag] = true
		local to = rawget(self, "_tagOrder")
		if to == nil then
			to = {}
			rawset(self, "_tagOrder", to)
		end
		local seq = (if env ~= nil then env._tagSeq or 0 else 0) + 1
		if env ~= nil then env._tagSeq = seq end
		to[tag] = seq
	else
		if tags == nil or not tags[tag] then return end
		tags[tag] = nil
		local to = rawget(self, "_tagOrder")
		if to ~= nil then to[tag] = nil end
	end
	if env ~= nil then
		if not add or isInDataModel(env, self) then indexTagNode(env, self, tag, add, true) end
		if env.onTagChange ~= nil then env.onTagChange(self, tag, add) end
	end
	for _, fn in rawget(self, "_tagHooks") or EMPTY_LIST do
		fn(tag, add)
	end
end
BaseMethods.AddTag = function(s: any, t: string) mutateTag(s, t, true) end
BaseMethods.RemoveTag = function(s: any, t: string) mutateTag(s, t, false) end
function InstanceDouble.getTagged(env: any, tag: string): { any }
	local out, list = {}, env._tags[tag]
	if list ~= nil then
		local w = 1
		for r = 1, #list do
			local i = list[r]
			local t = rawget(i, "_tags")
			if not rawget(i, "_destroyed") and t ~= nil and t[tag] and isInDataModel(env, i) then
				if w ~= r then list[w] = i end
				w += 1
				table.insert(out, i)
			end
		end
		for idx = w, #list do
			list[idx] = nil
		end
	end
	return out
end
function BaseMethods.HasTag(self: any, tag: string): boolean
	local t = rawget(self, "_tags")
	return t ~= nil and t[tag] == true
end
function BaseMethods.GetTags(self: any): { string }
	local out = {}
	for tag in rawget(self, "_tags") or EMPTY_LIST do
		table.insert(out, tag)
	end
	table.sort(out)
	return out
end

-- Class-specific methods --------------------------------------------------------------------------------------------
local function setCoupledProp(self: any, key: string, value: any)
	local prev = self._props[key]
	if prev == NONE then prev = nil end
	if prev == value then return end
	self._props[key] = if value == nil then NONE else value
	firePropChanged(self, key, value)
	callEnv(rawget(self, "_env"), "_onPropChange", self, key, value)
end

local ModelMethods = {
	GetPivot = function(s: any): any
		local pp = s._props.PrimaryPart
		return if pp ~= nil and pp ~= NONE then pp.CFrame else (s._props.WorldPivot or CFrame.identity)
	end,
	PivotTo = function(s: any, cf: any)
		local oldP, pp, moved = s:GetPivot(), s._props.PrimaryPart, false
		if pp == NONE then pp = nil end
		setCoupledProp(s, "WorldPivot", cf)
		if customTypeof(oldP) == "CFrame" and customTypeof(cf) == "CFrame" then
			for _, d in BaseMethods.GetDescendants(s) do
				if BaseMethods.IsA(d, "BasePart") and customTypeof(d.CFrame) == "CFrame" then
					if d == pp then
						moved, d.CFrame = true, cf
					else
						d.CFrame = cf:ToWorldSpace(oldP:ToObjectSpace(d.CFrame))
					end
				end
			end
		end
		if pp ~= nil and not moved then pp.CFrame = cf end
	end,
	GetBoundingBox = function(): (any, any) return CFrame.identity, Vector3.new(4, 5, 2) end,
	GetExtentsSize = function(): any return Vector3.new(4, 5, 2) end,
	MoveTo = function(s: any, pos: any) s:PivotTo(s:GetPivot().Rotation + pos) end,
	ScaleTo = function(s: any, sc: number) s._props._scale = sc end,
	GetScale = function(s: any): number return s._props._scale or 1 end,
}

local BasePartMethods = {
	GetPivot = function(s: any): any return s._props.CFrame end,
	PivotTo = function(s: any, cf: any) s.CFrame = cf end,
	GetMass = function(s: any): number
		local sz = s._props.Size
		return sz.X * sz.Y * sz.Z
	end,
	ApplyImpulse = function(s: any, imp: any)
		setCoupledProp(s, "AssemblyLinearVelocity", (s._props.AssemblyLinearVelocity or Vector3.zero) + imp)
		s._props._lastImpulse = imp
	end,
	SetNetworkOwner = function() end,
	GetNetworkOwner = function(): any return nil end,
}

local function humHealthChanged(self: any, h: any)
	local sigs = rawget(self, "_signals")
	fireIf(sigs, "HealthChanged", h)
	if type(h) == "number" and h <= 0 and rawget(self, "_died") ~= true then
		rawset(self, "_died", true)
		local old, dead = self._props._state or Enum.HumanoidStateType.Running, Enum.HumanoidStateType.Dead
		self._props._state = dead
		if old ~= dead then fireIf(sigs, "StateChanged", old, dead) end
		fireIf(sigs, "Died")
	end
end
local function setHumDesc(s: any, d: any)
	s._props._appliedDescription, s._props._description = d, d
end
local HumanoidMethods = {
	TakeDamage = function(s: any, amt: number) s.Health = math.max(0, (s._props.Health or 100) - amt) end,
	MoveTo = function(s: any, loc: any, part: any?)
		setCoupledProp(s, "WalkToPoint", loc)
		setCoupledProp(s, "WalkToPart", part)
		getSignal(s, "MoveToFinished"):Fire(true)
	end,
	ChangeState = function(s: any, st: any)
		local old, sigs = s._props._state or Enum.HumanoidStateType.Running, rawget(s, "_signals")
		s._props._state = st
		if old ~= st then fireIf(sigs, "StateChanged", old, st) end
		if st == Enum.HumanoidStateType.Dead and rawget(s, "_died") ~= true then
			rawset(s, "_died", true)
			fireIf(sigs, "Died")
		end
	end,
	GetState = function(s: any): any return s._props._state or Enum.HumanoidStateType.Running end,
	ApplyDescription = setHumDesc,
	ApplyDescriptionReset = setHumDesc,
	GetAppliedDescription = function(s: any): any
		local d = s._props._appliedDescription or s._props._description
		if d == nil then
			d = InstanceDouble.createInstance(rawget(s, "_env"), "HumanoidDescription", nil, true)
			s._props._appliedDescription = d
		end
		return d
	end,
	GetAccessories = function(s: any): { any }
		local out, seen: { [any]: boolean } = {}, {}
		for _, host in { rawget(s, "_parent"), s } do
			for _, c in if host ~= nil then host:GetChildren() else EMPTY_LIST do
				if c._props.ClassName == "Accessory" and not seen[c] then
					seen[c] = true
					table.insert(out, c)
				end
			end
		end
		return out
	end,
	AddAccessory = function(s: any, a: any) a.Parent = rawget(s, "_parent") or s end,
	RemoveAccessories = function(s: any)
		for _, a in s:GetAccessories() do
			a.Parent = nil
		end
	end,
}
local HumanoidDescriptionMethods = {
	GetAccessories = function(s: any): { any }
		return if s._props._accessories ~= nil then Util.copy(s._props._accessories) else {}
	end,
	SetAccessories = function(s: any, l: { any }) s._props._accessories = if l ~= nil then Util.copy(l) else nil end,
}
local TextBoxMethods = {
	IsFocused = function(s: any): boolean
		local env = rawget(s, "_env")
		return if env ~= nil then env._focusedBox == s else s._props._focused == true
	end,
	CaptureFocus = function(s: any)
		local env = rawget(s, "_env")
		if env ~= nil then
			if env._focusedBox == s then return end
			local prev = env._focusedBox
			env._focusedBox = s
			if prev ~= nil then
				prev._props._focused = false
				getSignal(prev, "FocusLost"):Fire(false)
			end
		end
		s._props._focused = true
		getSignal(s, "Focused"):Fire()
	end,
	ReleaseFocus = function(s: any, sub: boolean?)
		local env = rawget(s, "_env")
		if env ~= nil then
			if env._focusedBox == s then
				env._focusedBox = nil
			elseif isStrictEnv(env) then
				return
			end
		end
		s._props._focused = false
		getSignal(s, "FocusLost"):Fire(sub == true)
	end,
}
local SoundMethods = {
	Play = function(s: any) setCoupledProp(s, "Playing", true) end,
	Stop = function(s: any)
		setCoupledProp(s, "Playing", false)
		getSignal(s, "Stopped"):Fire(s._props.SoundId)
	end,
	Pause = function(s: any) setCoupledProp(s, "Playing", false) end,
	Resume = function(s: any) setCoupledProp(s, "Playing", true) end,
}
local function camProject(s: any, v: any): (any, boolean)
	local cf = s._props.CFrame or CFrame.identity
	local vp = if rawget(s, "_viewportSet")
		then (s._props.ViewportSize or Vector2.new(1280, 720))
		else Vector2.new(1280, 720)
	local rel = cf:PointToObjectSpace(v)
	local d, sx, sy = -rel.Z, vp.X * 0.5 + rel.X, vp.Y * 0.5 - rel.Y
	return Vector3.new(sx, sy, d), d > 0 and sx >= 0 and sx <= vp.X and sy >= 0 and sy <= vp.Y
end
local function camRay(s: any, x: number, y: number, d: number?): any
	local cf = s._props.CFrame or CFrame.identity
	return Ray.new(cf.Position + Vector3.new(x, y, d or 0), cf.LookVector)
end
local CameraMethods = {
	WorldToViewportPoint = camProject,
	WorldToScreenPoint = camProject,
	ViewportPointToRay = camRay,
	ScreenPointToRay = camRay,
}
local HapticEffectMethods = {
	SetWaveformKeys = function(s: any, ks: { any }) s._props._waveformKeys = ks end,
	Play = function(s: any) setCoupledProp(s, "Playing", true) end,
	Stop = function(s: any) setCoupledProp(s, "Playing", false) end,
}
local function ptInRect(p: any, sz: any, x: number, y: number): boolean
	return x >= p.X and x <= p.X + sz.X and y >= p.Y and y <= p.Y + sz.Y
end
local function blocksPoint(inst: any, x: number, y: number): boolean
	local p = inst._props
	if BaseMethods.IsA(inst, "LayerCollector") and p.Enabled == false then return true end
	if BaseMethods.IsA(inst, "GuiObject") then
		return not p.Visible
			or (
				(p.ClipsDescendants == true or BaseMethods.IsA(inst, "ScrollingFrame"))
				and not ptInRect(p.AbsolutePosition, p.AbsoluteSize, x, y)
			)
	end
	return false
end
local BasePlayerGuiMethods = {
	GetGuiObjectsAtPosition = function(self: any, x: number, y: number): { any }
		local env = rawget(self, "_env")
		if getLayoutState(env).hasDirty then flushLayouts(env) end
		if blocksPoint(self, x, y) then return {} end
		local out = {}
		for _, desc in BaseMethods.GetDescendants(self) do
			if desc:IsA("GuiObject") and desc.Visible and ptInRect(desc.AbsolutePosition, desc.AbsoluteSize, x, y) then
				local ok, cur = true, rawget(desc, "_parent")
				while cur ~= nil and cur ~= self do
					if blocksPoint(cur, x, y) then
						ok = false
						break
					end
					cur = rawget(cur, "_parent")
				end
				if ok then table.insert(out, desc) end
			end
		end
		return out
	end,
}

local function pageLayoutPages(s: any): { any }
	local par = rawget(s, "_parent")
	if par == nil then return {} end
	local raw = {}
	for _, c in rawget(par, "_children") or EMPTY_LIST do
		if isClass(c._props.ClassName, "GuiObject") and c._props.Visible ~= false then table.insert(raw, c) end
	end
	return sortGui(raw, s._props.SortOrder)
end
local function isValidPage(p: any, par: any): boolean
	return p ~= NONE
		and p ~= nil
		and rawget(p, "_destroyed") ~= true
		and rawget(p, "_parent") == par
		and p._props.Visible ~= false
end
local function stepPage(s: any, delta: number)
	local pages = pageLayoutPages(s)
	local n = #pages
	if n == 0 then return end
	local par, cp = rawget(s, "_parent"), s._props.CurrentPage
	if not isValidPage(cp, par) then cp = pages[1] end
	local tgt = (table.find(pages, cp) or 1) + delta
	if s._props.Circular == true then tgt = ((tgt - 1) % n) + 1 end
	if pages[tgt] ~= nil then s:JumpTo(pages[tgt]) end
end
local UIPageLayoutMethods = {
	JumpTo = function(s: any, page: any)
		local par = rawget(s, "_parent")
		if
			type(page) ~= "table"
			or rawget(page, "_isInstance") ~= true
			or rawget(page, "_destroyed") == true
			or not isClass(page._props.ClassName, "GuiObject")
			or rawget(page, "_parent") ~= par
			or page._props.Visible == false
		then
			return
		end
		local prev = s._props.CurrentPage
		if prev == page then return end
		if prev ~= nil and prev ~= NONE then getSignal(s, "PageLeave"):Fire(prev) end
		setCoupledProp(s, "CurrentPage", page)
		if par ~= nil then relayout(par) end
		getSignal(s, "PageEnter"):Fire(page)
		getSignal(s, "Stopped"):Fire(page)
	end,
	JumpToIndex = function(s: any, idx: number)
		local p = pageLayoutPages(s)[idx + 1]
		if p ~= nil then s:JumpTo(p) end
	end,
	Next = function(s: any) stepPage(s, 1) end,
	Previous = function(s: any) stepPage(s, -1) end,
}

local function makeChatMsg(ch: any, text: string, meta: string?, src: any, id: string): any
	return {
		Text = tostring(text or ""),
		PrefixText = "",
		Metadata = tostring(meta or ""),
		Status = Enum.TextChatMessageStatus.Success,
		TextChannel = ch,
		TextSource = src,
		MessageId = id,
		Translation = "",
	}
end
local TextChannelMethods = {
	AddUserAsync = function(s: any, uid: number): (any, boolean)
		local nm = tostring(uid)
		local ex = s:FindFirstChild(nm)
		if ex ~= nil then return ex, true end
		local src = InstanceDouble.createInstance(rawget(s, "_env"), "TextSource", s, true)
		src.Name, src._props.UserId, src.CanSend = nm, uid, true
		return src, true
	end,
	SetDirectChatRequester = function(s: any, p: any) setCoupledProp(s, "DirectChatRequester", p) end,
	GetDirectChatRequester = function(s: any): any
		local v = s._props.DirectChatRequester
		return if v == NONE then nil else v
	end,
	SendAsync = function(s: any, text: string, meta: string?): any
		local env = rawget(s, "_env")
		local sid = if env ~= nil and env.LocalPlayer ~= nil then env.LocalPlayer.UserId else 1
		local src = s:FindFirstChild(tostring(sid))
		if src == nil then
			src = InstanceDouble.createInstance(env, "TextSource", nil, true)
			src._props.UserId, src.CanSend = sid, true
		end
		local msg = makeChatMsg(s, text, meta, src, "msg-1")
		local sd: any = s._props.ShouldDeliverCallback
		if type(sd) == "function" and (sd :: (any, any) -> any)(msg, src) == false then return msg end
		local function hook(cb: any)
			if type(cb) == "function" then
				local p: any = (cb :: (any) -> any)(msg)
				if type(p) == "table" then
					if p.Text ~= nil and p.Text ~= "" then msg.Text = tostring(p.Text) end
					if p.PrefixText ~= nil and p.PrefixText ~= "" then msg.PrefixText = tostring(p.PrefixText) end
				end
			end
		end
		hook(s._props.OnIncomingMessage)
		if env ~= nil then
			local svcs: any, ctx: any = rawget(env, "_services"), rawget(env, "_ctx")
			local tcs = if svcs ~= nil and svcs.TextChatService ~= nil
				then svcs.TextChatService
				elseif ctx ~= nil and ctx.getService ~= nil then (ctx.getService :: any)("TextChatService")
				else nil
			if tcs ~= nil then
				hook(tcs._props.OnIncomingMessage)
				getSignal(tcs, "SendingMessage"):Fire(msg)
				getSignal(tcs, "MessageReceived"):Fire(msg)
			end
		end
		getSignal(s, "MessageReceived"):Fire(msg)
		return msg
	end,
	DisplaySystemMessage = function(s: any, text: string, meta: string?): any
		local msg = makeChatMsg(s, text, meta, nil, "sys-1")
		getSignal(s, "MessageReceived"):Fire(msg)
		return msg
	end,
}
local BindableEventMethods = { Fire = function(s: any, ...: any) s.Event:Fire(...) end }
local BindableFunctionMethods = {
	Invoke = function(s: any, ...: any): ...any
		local fn: any = s._props.OnInvoke
		if fn ~= nil and fn ~= NONE then return (fn :: (...any) -> ...any)(...) end
		return nil
	end,
}

-- Dynamic RemoteEvent / UnreliableRemoteEvent / RemoteFunction methods ----------------------------------------------
local function getNetFor(inst: any): (any?, any?)
	local env = rawget(inst, "_env")
	if env == nil then return nil, nil end
	if env.peerBridge ~= nil then return env.peerBridge, env.client end
	local srv = env.server or (if env.client then env.client.server else nil)
	if srv == nil then return nil, nil end
	if srv._net == nil and env.world ~= nil then srv._net = env.world:remotes(srv) end
	return srv._net, env.client
end
local function remoteKey(inst: any): string
	local env = rawget(inst, "_env")
	local src = if env ~= nil then rawget(env, "_sourceOf") else nil
	local canon = if src ~= nil and src[inst] ~= nil then src[inst] else inst
	local ok, full = pcall(function() return canon:GetFullName() end)
	return `{canon._props.ClassName}:{if ok
			and type(full) == "string"
			and full ~= ""
		then full
		else (canon._props.Name or "")}`
end
local function remoteOpts(inst: any, s2c: boolean): Serialize.RemoteOptions
	local env = rawget(inst, "_env")
	local g = if env ~= nil then env.game else nil
	return {
		allowInstances = true,
		strict = env ~= nil and env.strictRemotes == true,
		mapInstance = function(t: any): any
			if type(t) ~= "table" then return t end
			if rawget(t, "_parent") == nil and t ~= g then return nil end
			if s2c then
				local c: any = t
				while c ~= nil do
					local cn = c._props and c._props.ClassName
					if cn == "ServerStorage" or cn == "ServerScriptService" then return nil end
					c = rawget(c, "_parent")
				end
			end
			return t
		end,
	}
end
local function ensureRemoteBound(inst: any)
	local cls = inst._props.ClassName
	if not REMOTE_CLASSES[cls] then return end
	local name, net, client = remoteKey(inst), getNetFor(inst)
	if net == nil then return end
	if cls ~= "RemoteFunction" then
		local ch, sigs = net:channel(name, cls == "UnreliableRemoteEvent", client), rawget(inst, "_signals")
		if ch == nil or sigs == nil then return end
		local ev, mf =
			if client == nil then "OnServerEvent" else "OnClientEvent",
			if client == nil then "_boundServerChannels" else "_boundClientChannels"
		local sig, chSig = sigs[ev], ch[ev]
		if sig == nil or chSig == nil then return end
		local bm = rawget(inst, mf)
		if bm == nil then
			bm = {}
			rawset(inst, mf, bm)
		else
			for bn, c in bm do
				if bn ~= name then
					c:Disconnect()
					bm[bn] = nil
				end
			end
		end
		if not bm[name] then
			bm[name] = chSig:Connect(function(...: any)
				if remoteKey(inst) == name and not rawget(inst, "_destroyed") then sig:Fire(...) end
			end)
		end
	else
		local pn, pcb, prop =
			rawget(inst, "_boundRpcName"),
			rawget(inst, "_boundRpcCb"),
			if client == nil then "OnServerInvoke" else "OnClientInvoke"
		if pn ~= nil and pn ~= name and pcb ~= nil then
			local pr = net:rpc(pn, client)
			if pr ~= nil and pr[prop] == pcb then pr[prop] = nil end
		end
		local rcb = inst._props[prop]
		if rcb == NONE then rcb = nil end
		if rcb ~= nil or pcb ~= nil then
			local rpc = net:rpc(name, client)
			if rpc ~= nil then
				local wrapped: ((...any) -> ...any)? = nil
				if rcb ~= nil and not rawget(inst, "_destroyed") then
					wrapped = function(...: any): ...any
						if rawget(inst, "_destroyed") or remoteKey(inst) ~= name then return nil end
						local cb: any = inst._props[prop]
						if cb == nil or cb == NONE then return nil end
						return (cb :: (...any) -> ...any)(...)
					end
				end
				rawset(inst, "_boundRpcName", name)
				rawset(inst, "_boundRpcCb", wrapped)
				rpc[prop] = wrapped
			end
		end
	end
end
InstanceDouble.ensureRemoteBound = ensureRemoteBound

local function rebindRemoteSubtreeImpl(root: any)
	if REMOTE_CLASSES[root._props.ClassName] then
		ensureRemoteBound(root)
		local env = rawget(root, "_env")
		local ctx = if env ~= nil then rawget(env, "_ctx") else nil
		local getCli: any = if ctx ~= nil then ctx.getAttachedClientEnvs else nil
		if type(getCli) == "function" then
			for _, ce in (getCli :: () -> { any })() do
				local m = rawget(ce, "_mirrorOf")
				local ci = if m ~= nil then m[root] else nil
				if ci ~= nil and not rawget(ci, "_destroyed") then ensureRemoteBound(ci) end
			end
		end
	end
	for _, c in rawget(root, "_children") or EMPTY_LIST do
		if rawget(c, "_hasRemote") == true then rebindRemoteSubtreeImpl(c) end
	end
end
rebindRemoteSubtree = rebindRemoteSubtreeImpl

local function fireRemote(self: any, method: string, s2c: boolean, stripFirst: boolean, ...: any)
	local net, client = getNetFor(self)
	if net ~= nil then
		local ch = net:channel(remoteKey(self), self._props.ClassName == "UnreliableRemoteEvent", client)
		if ch ~= nil and ch[method] ~= nil then
			ch[method](ch, ...)
			return
		end
	end
	local env, opts = rawget(self, "_env"), remoteOpts(self, s2c)
	local packed: { any }, n: number
	if stripFirst then
		packed, n = Serialize.remoteTuple(opts, select(2, ...))
	else
		packed, n = Serialize.remoteTuple(opts, ...)
	end
	if self._props.ClassName == "UnreliableRemoteEvent" then
		local box: { [number]: any, n: number } = { n = n }
		for i = 1, n do
			box[i] = packed[i]
		end
		if Serialize.estimateRemoteBytes(box) > 900 then return end
	end
	local handler = if env ~= nil then env.remoteHandler else nil
	if handler ~= nil then
		if stripFirst then
			handler(self, method, select(1, ...), table.unpack(packed, 1, n))
		else
			handler(self, method, table.unpack(packed, 1, n))
		end
	elseif s2c then
		getSignal(self, "OnClientEvent"):Fire(table.unpack(packed, 1, n))
	else
		getSignal(self, "OnServerEvent"):Fire(if env then env.LocalPlayer else nil, table.unpack(packed, 1, n))
	end
end
local RemoteEventMethods = {
	FireServer = function(s: any, ...: any) fireRemote(s, "FireServer", false, false, ...) end,
	FireClient = function(s: any, p: any, ...: any) fireRemote(s, "FireClient", true, true, p, ...) end,
	FireAllClients = function(s: any, ...: any) fireRemote(s, "FireAllClients", true, false, ...) end,
}

local function invokeRemote(self: any, method: string, prop: string, withP: boolean, ...: any): ...any
	if rawget(self, "_destroyed") then return nil end
	local net, client = getNetFor(self)
	if net ~= nil and net.rpc ~= nil then
		local rpc: any = (net.rpc :: any)(net, remoteKey(self), client)
		if rpc ~= nil and rpc[method] ~= nil then return rpc[method](rpc, ...) end
	end
	local env = rawget(self, "_env")
	local handler, reqO, resO =
		if env ~= nil then env.remoteHandler else nil, remoteOpts(self, not withP), remoteOpts(self, withP)
	local req: { any }, reqN: number
	if withP then
		req, reqN = Serialize.remoteTuple(reqO, ...)
	else
		req, reqN = Serialize.remoteTuple(reqO, select(2, ...))
	end
	local res: { any }, resN: number
	if handler ~= nil then
		if withP then
			res, resN = Serialize.remoteTuple(resO, handler(self, method, table.unpack(req, 1, reqN)))
		else
			res, resN = Serialize.remoteTuple(resO, handler(self, method, select(1, ...), table.unpack(req, 1, reqN)))
		end
		return table.unpack(res, 1, resN)
	end
	local cb = self._props[prop]
	if cb == NONE then cb = nil end
	while cb == nil do
		if rawget(self, "_destroyed") then return nil end
		local sched = if env ~= nil then env._sched else nil
		if sched ~= nil and sched:running() and coroutine.isyieldable() then
			local wm = rawget(self, "_rpcWaiters")
			if wm == nil then
				wm = {}
				rawset(self, "_rpcWaiters", wm)
			end
			wm[prop] = wm[prop] or {}
			table.insert(wm[prop], coroutine.running())
			sched:park()
			cb = self._props[prop]
			if cb == NONE then cb = nil end
		else
			return nil
		end
	end
	if withP then
		res, resN = Serialize.remoteTuple(resO, cb(if env then env.LocalPlayer else nil, table.unpack(req, 1, reqN)))
	else
		res, resN = Serialize.remoteTuple(resO, cb(table.unpack(req, 1, reqN)))
	end
	return table.unpack(res, 1, resN)
end
local RemoteFunctionMethods = {
	InvokeServer = function(s: any, ...: any): ...any
		return invokeRemote(s, "InvokeServer", "OnServerInvoke", true, ...)
	end,
	InvokeClient = function(s: any, p: any, ...: any): ...any
		return invokeRemote(s, "InvokeClient", "OnClientInvoke", false, p, ...)
	end,
}

local PlayerMethods: { [string]: any } = {
	GetRankInGroup = function(s: any, gid: number): number
		local env = rawget(s, "_env")
		local g = if env ~= nil and env.groups ~= nil then env.groups[gid] else nil
		return if g ~= nil and g.ranks ~= nil and g.ranks[s.UserId] ~= nil then g.ranks[s.UserId] else 0
	end,
	GetRoleInGroup = function(s: any, gid: number): string
		local r = s:GetRankInGroup(gid)
		if r <= 0 then return "Guest" end
		local env = rawget(s, "_env")
		local g = if env ~= nil and env.groups ~= nil then env.groups[gid] else nil
		return (if g ~= nil and g.roles ~= nil then g.roles[s.UserId] else nil) or `Rank{r}`
	end,
	IsInGroup = function(s: any, gid: number): boolean return s:GetRankInGroup(gid) > 0 end,
	IsFriendsWith = function(s: any, oUid: number): boolean
		local env = rawget(s, "_env")
		local f = if env ~= nil and env.friends ~= nil then env.friends[s.UserId] else nil
		return f ~= nil and f[oUid] == true
	end,
	LoadCharacter = function(s: any)
		local oldChar = s._props.Character
		if oldChar ~= nil and oldChar ~= NONE then
			s.CharacterRemoving:Fire(oldChar)
			s.Character = nil
			if rawget(oldChar, "_destroyed") ~= true then oldChar:Destroy() end
		end
		local env = rawget(s, "_env")
		local char = InstanceDouble.createInstance(env, "Model")
		char.Name = s.Name
		InstanceDouble.createInstance(env, "Humanoid", char).DisplayName = s.DisplayName
		local root = InstanceDouble.createInstance(env, "Part", char)
		root.Name = "HumanoidRootPart"
		InstanceDouble.createInstance(env, "Part", char).Name = "Head"
		char.PrimaryPart = root
		if env ~= nil and env.workspace ~= nil then char.Parent = env.workspace end
		s.Character = char
		s.CharacterAdded:Fire(char)
	end,
	ClearCharacterAppearance = function(s: any)
		local ch = s.Character
		if ch ~= nil and ch ~= NONE then
			for _, c in ch:GetChildren() do
				if APPEARANCE_CLASSES[c._props.ClassName] then c:Destroy() end
			end
		end
	end,
	Kick = function(s: any, msg: string?)
		local ck: ((any, string?) -> ())? = rawget(s, "_kickFn")
		if ck ~= nil then
			ck(s, msg)
			return
		end
		local env = rawget(s, "_env")
		if env ~= nil and env.kicks ~= nil and rawget(s, "_parent") ~= nil then
			table.insert(env.kicks, { player = s, userId = s.UserId, message = msg or "", at = env.now })
			env:removePlayer(s)
		end
	end,
}
PlayerMethods.LoadCharacterWithHumanoidDescription = PlayerMethods.LoadCharacter

-- Data-driven hand-written overrides & methods (omitting defaults already in `generated.luau`) ----------------------
local WHITE, GREY, DARK, SMOOTH =
	Color3.new(1, 1, 1), Color3.fromRGB(163, 162, 165), Color3.fromRGB(27, 42, 53), Enum.SurfaceType.Smooth
local TOK: { [string]: any } = {
	T = true,
	F = false,
	N = NONE,
	W = WHITE,
	G = GREY,
	D = DARK,
	SM = SMOOTH,
	Z2 = Vector2.zero,
	Z3 = Vector3.zero,
	CF = CFrame.identity,
	U0 = UDim2.new(),
}
local function parseVal(raw: string): any
	if TOK[raw] ~= nil then return TOK[raw] end
	if string.sub(raw, 1, 1) == "'" then return string.sub(raw, 2) end
	local tag, body = string.match(raw, "^([A-Z0-9]+):(.+)$")
	if tag == "E" then
		local et, it = string.match(body :: string, "^([^.]+)%.(.+)$")
		return (Enum :: any)[et][it]
	elseif tag ~= nil then
		local ns: { number } = {}
		for n in string.gmatch(body :: string, "[^,]+") do
			table.insert(ns, tonumber(n) :: number)
		end
		if tag == "V2" then return Vector2.new(ns[1], ns[2]) end
		if tag == "V3" then return Vector3.new(ns[1], ns[2], ns[3]) end
		if tag == "C" then return Color3.fromRGB(ns[1], ns[2], ns[3]) end
		if tag == "U" then return UDim2.fromOffset(ns[1], ns[2]) end
		if tag == "R" then return Rect.new(ns[1], ns[2], ns[3], ns[4]) end
	end
	return tonumber(raw)
end
local function parseProps(spec: string?, base: { [string]: any }?): { [string]: any }
	local out: { [string]: any } = if base ~= nil then table.clone(base) else {}
	if spec == nil or spec == "" then return out end
	for _, entry in string.split(spec, " ") do
		local ks, vs = string.match(entry, "^([^=]+)=(.*)$")
		if ks ~= nil then
			local v = parseVal(vs :: string)
			for _, k in string.split(ks, ",") do
				out[k] = v
			end
		end
	end
	return out
end
local function textProps(txt: string, extra: string?): { [string]: any }
	local w, h = measureText(txt, 14, false, 200)
	local p = parseProps(
		"Font=E:Font.Legacy TextColor3=D TextSize=14 TextScaled,TextWrapped,RichText=F TextFits=T Size=U:200,50"
			.. (if extra then " " .. extra else "")
	)
	p.FontFace, p.TextBounds = Font.new("rbxasset://fonts/families/LegacyArial.json"), Vector2.new(w, h)
	return p
end

local DSMetaMethods = {
	SetMetadata = function(s: any, m: { [string]: any }?)
		s._props._metadata = if type(m) == "table" then table.clone(m) else {}
	end,
	GetMetadata = function(s: any): { [string]: any }
		return if type(s._props._metadata) == "table" then table.clone(s._props._metadata) else {}
	end,
}
Audio.configure(setCoupledProp, getSignal)
local TEXT_RO = "TextBounds TextFits ContentText"
local CLASS_DEFS: { { any } } = {
	{ "Instance", true, "Parent=N Archivable=T", nil, BaseMethods },
	{
		"DataModel",
		true,
		"PlaceId,GameId,CreatorId=1 CreatorType=E:CreatorType.User JobId='00000000-0000-4000-8000-000000000001 PrivateServerId=' PrivateServerOwnerId=0",
	},
	{ "Workspace", true, "Gravity=196.2 FallenPartsDestroyHeight=-500 GlobalWind=Z3" },
	{
		"BasePart",
		true,
		"Size=V3:4,1,2 CFrame,PivotOffset=CF Color=G Material=E:Material.Plastic Transparency,Reflectance=0 Anchored,Locked,Massless=F CanCollide,CanQuery,CanTouch,CastShadow,EnableFluidForces=T Shape=E:PartType.Block CollisionGroup='Default MaterialVariant=' Position,Orientation,Rotation,AssemblyLinearVelocity,AssemblyAngularVelocity=Z3 FrontSurface,BackSurface,LeftSurface,RightSurface,TopSurface,BottomSurface=SM",
		nil,
		BasePartMethods,
	},
	{ "CylinderPart" },
	{ "Terrain", true, "WaterColor=C:12,84,92 WaterTransparency=0.3 WaterWaveSize=0.15" },
	{ "Camera", false, "CFrame,Focus=CF ViewportSize=V2:1920,1080", "ViewportSize", CameraMethods },
	{ "Attachment", false, "Orientation,Position,WorldOrientation,WorldPosition=Z3" },
	{ "JointInstance", true, "C0,C1=CF Enabled=T" },
	{ "Light", true, "Brightness=1 Color=W Enabled=T Shadows=F" },
	{ "PointLight", false, "Range=8" },
	{ "SpotLight", false, "Angle=90 Face=E:NormalId.Front Range=16" },
	{ "SurfaceLight", false, "Angle=90 Face=E:NormalId.Front Range=16" },
	{ "GuiBase3d", true, "Transparency=0 Visible=T" },
	{ "Humanoid", false, "JumpHeight=7.2 HipHeight=2 RigType=E:HumanoidRigType.R15", nil, HumanoidMethods },
	{ "Clothing", true, "Color3=W" },
	{ "EditableImage", false, "Size=V2:512,512", "Size" },
	{ "TweenBase", true, "PlaybackState=E:PlaybackState.Begin", "PlaybackState" },
	{
		"HumanoidDescription",
		false,
		"HeadColor,LeftArmColor,LeftLegColor,RightArmColor,RightLegColor,TorsoColor=W",
		nil,
		HumanoidDescriptionMethods,
	},
	{
		"GuiBase2d",
		true,
		"AbsolutePosition,AbsoluteSize=Z2 AbsoluteRotation=0 AutoLocalize=T",
		"AbsolutePosition AbsoluteSize AbsoluteRotation",
	},
	{
		"GuiObject",
		true,
		"Active,ClipsDescendants,Draggable,Selectable=F AnchorPoint=Z2 AutomaticSize=E:AutomaticSize.None BackgroundColor3=G BackgroundTransparency,LayoutOrder,Rotation,SelectionOrder=0 BorderColor3=D BorderMode=E:BorderMode.Outline BorderSizePixel,ZIndex=1 InputSink=E:InputSink.None Interactable,Visible=T Position=U0 Size=U:100,100 SizeConstraint=E:SizeConstraint.RelativeXY",
	},
	{ "ViewportFrame", false, "Ambient=C:200,200,200 LightColor=C:140,140,140" },
	{
		"ScrollingFrame",
		false,
		"Active,ClipsDescendants=T AbsoluteWindowSize=V2:100,100",
		"AbsoluteCanvasSize AbsoluteWindowSize",
	},
	{ "GuiButton", true, "Active,AutoButtonColor,Selectable=T InputSink=E:InputSink.Activate Modal,Selected=F" },
	{ "TextLabel", false, textProps("Label"), TEXT_RO },
	{ "TextButton", false, textProps("Button"), TEXT_RO },
	{
		"TextBox",
		false,
		textProps("TextBox", "Active,Selectable=T PlaceholderColor3=C:178,178,178"),
		TEXT_RO,
		TextBoxMethods,
	},
	{ "LayerCollector", true, "Enabled,ResetOnSpawn=T ZIndexBehavior=E:ZIndexBehavior.Global" },
	{ "SurfaceGuiBase", true, "Active=T Face=E:NormalId.Front" },
	{ "BasePlayerGui", true, nil, nil, BasePlayerGuiMethods },
	{ "BindableFunction", false, "OnInvoke=N", nil, BindableFunctionMethods },
	{ "RemoteFunction", false, "OnServerInvoke,OnClientInvoke=N", nil, RemoteFunctionMethods },
	{ "UIFlexItem", false, "GrowRatio,ShrinkRatio=1" },
	{
		"UIGridStyleLayout",
		true,
		"AbsoluteContentSize=Z2 FillDirection=E:FillDirection.Vertical HorizontalAlignment=E:HorizontalAlignment.Left SortOrder=E:SortOrder.Name VerticalAlignment=E:VerticalAlignment.Top",
		"AbsoluteContentSize",
	},
	{ "UIListLayout", false, "SortOrder=E:SortOrder.LayoutOrder" },
	{
		"UIGridLayout",
		false,
		"CellPadding=U:0,0 FillDirection=E:FillDirection.Horizontal SortOrder=E:SortOrder.LayoutOrder",
	},
	{
		"UIPageLayout",
		false,
		"FillDirection=E:FillDirection.Horizontal SortOrder=E:SortOrder.LayoutOrder",
		nil,
		UIPageLayoutMethods,
	},
	{ "AudioPlayer", false, "IsReady=T TimeLength=1", "IsPlaying IsReady TimeLength", Audio.AudioPlayerMethods },
	{ "HapticEffect", false, "Type=E:HapticEffectType.Custom Playing=F", "Playing", HapticEffectMethods },
	{ "TextChatMessageProperties", false, "Metadata='" },
	{ "TextChannel", false, "ShouldDeliverCallback,OnIncomingMessage=N", nil, TextChannelMethods },
	{ "Sound", false, "IsLoaded=T TimeLength=1", "IsLoaded TimeLength", SoundMethods },
	{ "FaceInstance", true, "Face=E:NormalId.Front" },
	{ "BaseScript", true, "Enabled=T Disabled=F" },
	{
		"Player",
		true,
		"UserId=1 DisplayName='Player AccountAge=365 MembershipType=E:MembershipType.None LocaleId='en-us Neutral=T Backpack,PlayerGui,StarterGear=N",
		nil,
		PlayerMethods,
	},
	{ "Players", true, "MaxPlayers=50 RespawnTime=5 CharacterAutoLoads=T" },
	{
		"GuiService",
		true,
		"MenuIsOpen,ReducedMotionEnabled=F PreferredTextSize=E:PreferredTextSize.Medium PreferredTransparency=1 ViewportDisplaySize=E:DisplaySize.Medium TopbarInset=R:0,0,1280,58 AutoSelectGuiEnabled,GuiNavigationEnabled,TouchControlsEnabled=T",
	},
	{
		"UserInputService",
		true,
		"GamepadEnabled,TouchEnabled,VREnabled=F KeyboardEnabled,MouseEnabled=T PreferredInput=E:PreferredInput.KeyboardAndMouse",
	},
	{ "Lighting", true, "Ambient,OutdoorAmbient=C:127,127,127 Brightness=2 FogColor=C:192,192,192 GlobalShadows=T" },
	{
		"DataStoreOptions",
		false,
		"ExperimentalFeatures=N",
		nil,
		{
			SetExperimentalFeatures = function(s: any, f: { [string]: any }?)
				s._props.ExperimentalFeatures = if type(f) == "table" then table.clone(f) else {}
			end,
		},
	},
	{ "Model", false, nil, nil, ModelMethods },
	{ "BindableEvent", false, nil, nil, BindableEventMethods },
	{ "RemoteEvent", false, nil, nil, RemoteEventMethods },
	{ "UnreliableRemoteEvent", false, nil, nil, RemoteEventMethods },
	{ "Actor", false, nil, nil, Parallel.ActorMethods },
	{ "InputAction", false, nil, nil, InputActions.InputActionMethods },
	{ "InputBinding", false, nil, nil, InputActions.InputBindingMethods },
	{ "AudioAnalyzer", false, nil, nil, Audio.AudioAnalyzerMethods },
	{ "AudioEmitter", false, nil, nil, Audio.AudioEmitterMethods },
	{ "AudioListener", false, nil, nil, Audio.AudioListenerMethods },
	{ "AudioFader", false, nil, nil, Audio.SharedNodeMethods },
	{ "AudioDeviceOutput", false, nil, nil, Audio.SharedNodeMethods },
	{ "DataStoreSetOptions", false, nil, nil, DSMetaMethods },
	{ "DataStoreIncrementOptions", false, nil, nil, DSMetaMethods },
	{
		"TeleportOptions",
		false,
		nil,
		nil,
		{
			SetTeleportData = function(s: any, d: any) s._props._teleportData = copyVal(d) end,
			GetTeleportData = function(s: any): any return copyVal(s._props._teleportData) end,
		},
	},
}
for _, d in CLASS_DEFS do
	local name = d[1] :: string
	local props = if type(d[3]) == "table" then d[3] else parseProps(d[3])
	props.Name = props.Name or name
	HAND_SPECS[name] = { abstract = d[2] == true, props = props, ro = d[4], methods = d[5] }
end
for cls in Audio.NODE_CLASSES do
	if HAND_SPECS[cls] == nil then
		HAND_SPECS[cls] = { abstract = false, props = { Name = cls }, methods = Audio.SharedNodeMethods }
	end
end
InstanceDouble.CLASSES = CLASSES

-- Property coercion & metamethods -----------------------------------------------------------------------------------
local function coerceMember(m: MemberSpec, v: any, dt: any?): any
	local exp = m.type
	if exp == nil then return v end
	local tf, el =
		if dt ~= nil and dt.typeof ~= nil then dt.typeof else customTypeof,
		if dt ~= nil and dt.Enum ~= nil then dt.Enum else Enum
	local kd = tf(v)
	if kd == exp then
		if m.integer == "int" then return if v < 0 then math.ceil(v) else math.floor(v) end
		if m.integer == "int64" then return math.round(v) end
		if m.enum == nil or tostring(v.EnumType) == m.enum then return v end
	elseif v == nil and exp == "Instance" then
		return nil
	elseif m.enum ~= nil and kd == "string" then
		return (el :: any)[m.enum][v]
	elseif exp == "string" and kd == "number" then
		return tostring(v)
	end
	error(`invalid argument #3 ({m.enum or exp} expected, got {kd})`, 3)
end

function InstanceMeta.__tostring(self: any): string return tostring(self._props.Name) end

function InstanceMeta.__index(self: any, key: any): any
	if key == "Parent" then return rawget(self, "_parent") end
	local env = rawget(self, "_env")
	if GEOM_PROPS[key] and getLayoutState(env).hasDirty then flushLayouts(env) end
	local ov = rawget(self, "_overrides")
	if ov ~= nil and ov[key] ~= nil then return ov[key] end
	local cm = rawget(self, "_methods")
	if cm ~= nil and cm[key] ~= nil then return cm[key] end
	local cls = self._props.ClassName
	local sch = rawget(self, "_schema") or CLASSES[cls]
	local m = if sch ~= nil then sch.members[key] else nil
	local strict = isStrictEnv(env)
	if m ~= nil then
		if strict and m.pluginRead == true and not (env ~= nil and env.isStudio == true) then
			error(`The current thread cannot access '{tostring(key)}' (lacking capability Plugin)`, 2)
		end
		if m.kind == "method" then
			if m.fn ~= nil then return m.fn end
		elseif m.kind == "event" then
			local sig = getSignal(self, key)
			if key == "OnServerEvent" or key == "OnClientEvent" then ensureRemoteBound(self) end
			return sig
		elseif m.kind == "property" then
			if cls == "UIPageLayout" and key == "CurrentPage" then
				local v = self._props[key]
				return if isValidPage(v, rawget(self, "_parent")) then v else pageLayoutPages(self)[1]
			elseif cls == "InputAction" and key == "PreferredBinding" then
				local v = self._props[key]
				if
					v ~= NONE
					and type(v) == "table"
					and rawget(v, "_destroyed") ~= true
					and rawget(v, "_parent") == self
				then
					return v
				end
				for _, c in self:GetChildren() do
					if c:IsA("InputBinding") then return c end
				end
				return nil
			end
			if cls == "AudioAnalyzer" then Audio.refreshAnalyzerIfNeeded(self, key) end
			local v = self._props[key]
			return if v == NONE then nil else v
		end
	end
	if BaseMethods[key] ~= nil then return BaseMethods[key] end
	local dbl, df = rawget(self, "_double"), rawget(self, "_doubleFields")
	if dbl ~= nil and df ~= nil and df[key] then return dbl[key] end
	local pv = self._props[key]
	if pv ~= nil then return if pv == NONE then nil else pv end
	if type(key) == "string" then
		for _, c in rawget(self, "_children") or EMPTY_LIST do
			if c._props.Name == key then return c end
		end
		if cls == "DataModel" and callEnv(env, "_hasService", env, key) then return self:GetService(key) end
	end
	if not strict and sch == nil and type(key) == "string" and LAZY_SIGS[key] then
		local sig = getSignal(self, key)
		if key == "OnServerEvent" or key == "OnClientEvent" then ensureRemoteBound(self) end
		return sig
	end
	if m ~= nil and m.kind == "method" then
		local mn = tostring(key)
		return function() error(`{cls}:{mn} is a Roblox method sert's Instance double does not implement`, 2) end
	end
	if strict then error(`{tostring(key)} is not a valid member of {cls} "{self:GetFullName()}"`, 2) end
	return nil
end

local function syncCoupled(cls: string, p: { [string]: any }, key: any, v: any, dt: any?): (string?, any, string?, any)
	local tf = if dt ~= nil and dt.typeof ~= nil then dt.typeof else customTypeof
	local cfL, v3L, el =
		if dt ~= nil and dt.CFrame ~= nil then dt.CFrame else CFrame,
		if dt ~= nil and dt.Vector3 ~= nil then dt.Vector3 else Vector3,
		if dt ~= nil and dt.Enum ~= nil then dt.Enum else Enum
	local ck1: string?, cv1: any, ck2: string?, cv2: any = nil, nil, nil, nil
	if cls == "Humanoid" and key == "MaxHealth" and type(v) == "number" then
		local cap = math.max(v, 0)
		if type(p.Health) == "number" and p.Health > cap then
			p.Health, ck1, cv1 = cap, "Health", cap
		end
	elseif cls == "ScreenGui" and key == "IgnoreGuiInset" and type(v) == "boolean" then
		local cur = enumName(p.ScreenInsets, "CoreUISafeInsets")
		local tgt = if v and (cur == "CoreUISafeInsets" or cur == "TopbarSafeInsets")
			then el.ScreenInsets.DeviceSafeInsets
			elseif not v and (cur == "None" or cur == "DeviceSafeInsets") then el.ScreenInsets.CoreUISafeInsets
			else nil
		if tgt ~= nil then
			p.ScreenInsets, ck1, cv1 = tgt, "ScreenInsets", tgt
		end
	elseif cls == "ScreenGui" and key == "ScreenInsets" then
		local nm = enumName(v, "")
		if nm ~= "" then
			local ni = nm == "None" or nm == "DeviceSafeInsets"
			if p.IgnoreGuiInset ~= ni then
				p.IgnoreGuiInset, ck1, cv1 = ni, "IgnoreGuiInset", ni
			end
		end
	elseif isClass(cls, "BasePart") then
		if key == "CFrame" and tf(v) == "CFrame" then
			local pos = v.Position
			if p.Position ~= pos then
				p.Position, ck1, cv1 = pos, "Position", pos
			end
			local rx, ry, rz = v:ToOrientation()
			local ori = v3L.new(math.deg(rx), math.deg(ry), math.deg(rz))
			if p.Orientation ~= ori then
				p.Orientation, p.Rotation, ck2, cv2 = ori, ori, "Orientation", ori
			end
		elseif key == "Position" and tf(v) == "Vector3" then
			local prev = p.CFrame
			local ncf = if prev ~= nil and tf(prev) == "CFrame" then prev.Rotation + v else cfL.new(v)
			if p.CFrame ~= ncf then
				p.CFrame, ck1, cv1 = ncf, "CFrame", ncf
			end
		elseif (key == "Orientation" or key == "Rotation") and tf(v) == "Vector3" then
			local prev = p.CFrame
			local pos = if prev ~= nil and tf(prev) == "CFrame" then prev.Position else (p.Position or v3L.zero)
			local ncf = cfL.new(pos) * cfL.fromOrientation(math.rad(v.X), math.rad(v.Y), math.rad(v.Z))
			if p.CFrame ~= ncf then
				p.CFrame, ck1, cv1 = ncf, "CFrame", ncf
			end
			local oth = if key == "Orientation" then "Rotation" else "Orientation"
			if p[oth] ~= v then
				p[oth], ck2, cv2 = v, oth, v
			end
		end
	end
	return ck1, cv1, ck2, cv2
end

function InstanceMeta.__newindex(self: any, key: any, value: any)
	if key == "Parent" then
		setParent(self, value)
		return
	end
	if RAW_KEYS[key] then
		rawset(self, key, value)
		return
	end
	local dbl, df = rawget(self, "_double"), rawget(self, "_doubleFields")
	if dbl ~= nil and df ~= nil and df[key] then
		dbl[key] = value
		return
	end
	local p, env = self._props, rawget(self, "_env")
	local cls = p.ClassName
	local sch = rawget(self, "_schema") or CLASSES[cls]
	local m = if sch ~= nil then sch.members[key] else nil
	if not rawget(self, "_replicating") then assertSerialProp(env, cls, key) end
	local dt, strict = if env ~= nil then env.datatypes else nil, isStrictEnv(env)
	if strict then
		if m == nil then
			error(`{tostring(key)} is not a valid member of {cls} "{self:GetFullName()}"`, 2)
		elseif m.pluginWrite == true and not (env ~= nil and env.isStudio == true) then
			error(`The current thread cannot write '{tostring(key)}' (lacking capability Plugin)`, 2)
		elseif m.kind ~= "property" or (m.readOnly and not rawget(self, "_replicating")) then
			error(`Unable to assign property {key}. Property is read only`, 2)
		end
		value = coerceMember(m, value, dt)
	elseif m ~= nil and m.readOnly and key == "ClassName" then
		error(`Unable to assign property {key}. Property is read only`, 2)
	elseif
		(m ~= nil and m.kind == "method")
		or BaseMethods[key] ~= nil
		or (rawget(self, "_methods") ~= nil and self._methods[key] ~= nil)
	then
		local ov = rawget(self, "_overrides")
		if ov == nil then
			ov = {}
			rawset(self, "_overrides", ov)
		end
		ov[key] = value
		return
	end
	if (key == "AbsoluteSize" or key == "AbsolutePosition") and isClass(cls, "GuiBase2d") then
		InstanceDouble.setAbsolute(
			self,
			if key == "AbsoluteSize" then value else nil,
			if key == "AbsolutePosition" then value else nil
		)
		return
	end
	if cls == "Humanoid" and key == "Health" and type(value) == "number" then
		value = math.clamp(value, 0, math.max(p.MaxHealth or 100, 0))
	elseif cls == "UIScale" and key == "Scale" and type(value) == "number" then
		value = safeScale(value)
	end
	local old = p[key]
	if old == NONE then old = nil end
	p[key] = if value == nil and sch ~= nil and sch.defaults[key] ~= nil then NONE else value
	if Signal.is(value) then rawset(self, "_hasPropSignal", true) end
	local ck1, cv1, ck2, cv2 = syncCoupled(cls, p, key, value, dt)
	if key == "Name" and rawget(self, "_hasRemote") == true then
		rebindRemoteSubtreeImpl(self)
	elseif key == "OnServerInvoke" or key == "OnClientInvoke" then
		ensureRemoteBound(self)
		if value ~= nil then wakeRpcWaiters(self, key) end
	end
	local onPS: ((string, any) -> ())? = rawget(self, "_onPropSet")
	if onPS ~= nil then onPS(key, value) end
	rawset(self, "_replicating", nil)
	if not sameProp(old, value) then
		if LAYOUT_KEYS[key] and (isClass(cls, "GuiBase2d") or LAYOUT_MODS[cls]) then relayout(self) end
		firePropChanged(self, key, value)
		if ck1 ~= nil then firePropChanged(self, ck1, cv1) end
		if ck2 ~= nil then firePropChanged(self, ck2, cv2) end
		if cls == "Humanoid" and (key == "Health" or ck1 == "Health") then humHealthChanged(self, p.Health) end
		if
			cls == "Wire"
			and (key == "SourceInstance" or key == "TargetInstance" or key == "SourceName" or key == "TargetName")
		then
			Audio.syncWire(self)
		elseif env ~= nil and INPUT_CLASSES[cls] then
			InputActions.evaluate(env)
		end
		callEnv(env, "_onPropChange", self, key, value)
	end
end

-- Instance creation & Player upgrade --------------------------------------------------------------------------------
local defaultsMetaByDt: { [any]: { [string]: { __index: { [string]: any } } } } = setmetatable({}, { __mode = "k" }) :: any
local rebuildVal: (any, any) -> any
local function rebuildSeq(v: any, ctor: any, kp: any, dt: any, isColor: boolean): any
	local pts: { any } = {}
	for _, p in v.Keypoints do
		table.insert(pts, if isColor then kp(p.Time, rebuildVal(p.Value, dt)) else kp(p.Time, p.Value, p.Envelope))
	end
	return ctor(pts)
end
local REBUILDERS: { [string]: (any, any) -> any } = {
	EnumItem = function(v, dt) return dt.Enum[tostring(v.EnumType)][v.Name] end,
	UDim = function(v, dt) return dt.UDim.new(v.Scale, v.Offset) end,
	UDim2 = function(v, dt) return dt.UDim2.new(v.X.Scale, v.X.Offset, v.Y.Scale, v.Y.Offset) end,
	Vector2 = function(v, dt) return dt.Vector2.new(v.X, v.Y) end,
	Vector3 = function(v, dt) return dt.Vector3.new(v.X, v.Y, v.Z) end,
	Color3 = function(v, dt) return dt.Color3.new(v.R, v.G, v.B) end,
	CFrame = function(v, dt) return dt.CFrame.new(v:GetComponents()) end,
	BrickColor = function(v, dt) return dt.BrickColor.new(v.Number) end,
	Rect = function(v, dt) return dt.Rect.new(v.Min.X, v.Min.Y, v.Max.X, v.Max.Y) end,
	NumberRange = function(v, dt) return dt.NumberRange.new(v.Min, v.Max) end,
	Font = function(v, dt) return dt.Font.new(v.Family, rebuildVal(v.Weight, dt), rebuildVal(v.Style, dt)) end,
	TweenInfo = function(v, dt)
		return dt.TweenInfo.new(
			v.Time,
			rebuildVal(v.EasingStyle, dt),
			rebuildVal(v.EasingDirection, dt),
			v.RepeatCount,
			v.Reverses,
			v.DelayTime
		)
	end,
	ColorSequence = function(v, dt) return rebuildSeq(v, dt.ColorSequence.new, dt.ColorSequenceKeypoint.new, dt, true) end,
	NumberSequence = function(v, dt)
		return rebuildSeq(v, dt.NumberSequence.new, dt.NumberSequenceKeypoint.new, dt, false)
	end,
}
function rebuildVal(v: any, dt: any): any
	if type(v) ~= "table" and type(v) ~= "userdata" then return v end
	local fn = REBUILDERS[customTypeof(v)]
	if fn == nil then return v end
	local ok, rb = pcall(fn, v, dt)
	return if ok and rb ~= nil then rb else v
end
local function schemaMeta(sch: ClassSchema, dt: any): { __index: { [string]: any } }
	if dt == Datatypes or rawget(dt, "_isDefault") then return sch.defaultsMeta end
	local byC = defaultsMetaByDt[dt] or {}
	defaultsMetaByDt[dt] = byC
	local meta = byC[sch.name]
	if meta == nil then
		local tbl = table.clone(sch.defaults)
		for k, v in tbl do
			if sch.dumpDefaults[k] == nil then tbl[k] = rebuildVal(v, dt) end
		end
		for k, o in sch.dumpDefaults do
			local ok, v = pcall(Generated.defaultValue, o, k, dt)
			if ok and v ~= nil then tbl[k] = v end
		end
		meta = { __index = tbl }
		byC[sch.name] = meta
	end
	return meta
end
local function buildProps(cls: string, sch: ClassSchema?, strict: boolean, dt: any?, env: any?): { [string]: any }
	local t: any, p: { [string]: any } = dt or Datatypes, { Name = cls, ClassName = cls }
	if sch ~= nil then
		setmetatable(p, schemaMeta(sch, t))
	else
		p.Archivable = true
	end
	local vp = if env ~= nil and env.viewport ~= nil then env.viewport else t.Vector2.new(1920, 1080)
	if isClass(cls, "BasePlayerGui") or cls == "CoreGui" then
		p.AbsoluteSize = vp
	elseif isClass(cls, "LayerCollector") and env ~= nil and env._viewport ~= nil then
		p.AbsoluteSize = env._viewport
	elseif cls == "Camera" then
		p.ViewportSize = vp
	end
	if not strict then
		if isClass(cls, "LayerCollector") then
			p.ZIndexBehavior, p.AbsoluteSize =
				t.Enum.ZIndexBehavior.Sibling,
				if env ~= nil and env._viewport ~= nil then env._viewport else t.Vector2.new(1280, 720)
		elseif cls == "UIListLayout" or cls == "UIGridLayout" or cls == "UIPageLayout" then
			p.SortOrder = t.Enum.SortOrder.LayoutOrder
		end
	end
	return p
end
local function allocId(env: any?): number
	if env ~= nil then
		local id = (rawget(env, "_nextInstId") or 0) + 1
		rawset(env, "_nextInstId", id)
		return id
	end
	nextStandaloneId += 1
	return nextStandaloneId
end
function InstanceDouble.createInstance(env: any?, cls: string, parent: any?, bypass: boolean?): any
	if not bypass then assertSerialOp(env, "Function Instance.new") end
	local strict, sch = isStrictEnv(env), CLASSES[cls]
	if not bypass and (if sch == nil then strict else not sch.creatable) then
		error(`Unable to create an Instance of type "{cls}"`, 2)
	end
	local isGui, isBP, isRem =
		isClass(cls, "GuiBase2d") or LAYOUT_MODS[cls] == true, isClass(cls, "BasePart"), REMOTE_CLASSES[cls] == true
	local inst: any = setmetatable({
		_id = allocId(env),
		_isInstance = true,
		_schema = sch,
		_env = env,
		_parent = nil,
		_isGui = if isGui then true else nil,
		_hasGui = if isGui then true else nil,
		_isBasePart = if isBP then true else nil,
		_hasBasePart = if isBP then true else nil,
		_hasRemote = if isRem then true else nil,
		_props = buildProps(cls, sch, strict, if env ~= nil then env.datatypes else nil, env),
	}, InstanceMeta)
	if isGui then relayout(inst) end
	if parent ~= nil then setParent(inst, parent) end
	return inst
end
function InstanceDouble.upgradePlayer(env: any, plr: any): any
	if plr == nil then return nil end
	if getmetatable(plr) == InstanceMeta then
		if rawget(plr, "_env") == nil then rawset(plr, "_env", env) end
		if rawget(plr, "_id") == nil then rawset(plr, "_id", allocId(env)) end
		return plr
	end
	local uid, kick = plr.UserId or 1, rawget(plr, "Kick")
	local name = plr.Name or `Player{uid}`
	local disp, age = plr.DisplayName or name, plr.AccountAge or 365
	table.clear(plr)
	local sch = CLASSES.Player
	local p = buildProps("Player", sch, isStrictEnv(env), if env ~= nil then env.datatypes else nil, env)
	p.UserId, p.Name, p.DisplayName, p.AccountAge = uid, name, disp, age
	rawset(plr, "_id", allocId(env))
	rawset(plr, "_isInstance", true)
	rawset(plr, "_schema", sch)
	rawset(plr, "_env", env)
	rawset(plr, "_props", p)
	rawset(plr, "_parent", nil)
	if type(kick) == "function" then rawset(plr, "_kickFn", kick) end
	setmetatable(plr, InstanceMeta)
	for _, cn in { "Backpack", "PlayerGui", "StarterGear" } do
		local c = InstanceDouble.createInstance(env, cn, plr, true)
		c.Name, p[cn] = cn, c
	end
	return plr
end
function InstanceDouble.new(cls: string, parent: any?): any
	return InstanceDouble.createInstance(nil, cls, parent, false)
end

return table.freeze(InstanceDouble)

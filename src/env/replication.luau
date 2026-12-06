--!strict
-- Deterministic Server -> Client DataModel replication for `ReplicatedStorage`, `Workspace`, and `Players`.

local Util = require("../core/util")

local SKIP_PROPS: { [string]: boolean } = {}
local SKIP_STR = "ClassName Parent Backpack PlayerGui StarterGear CurrentCamera Terrain LocalPlayer AbsoluteSize "
	.. "AbsolutePosition AbsoluteRotation AbsoluteCanvasSize AbsoluteWindowSize TextBounds TextFits ContentText "
	.. "OnServerInvoke OnClientInvoke OnInvoke ShouldDeliverCallback OnIncomingMessage"
for _, k in string.split(SKIP_STR, " ") do
	SKIP_PROPS[k] = true
end

type MirrorRecord = { id: number, srv: any, cli: any }
type Replicator = { env: any, ctx: any, refHolders: { [number]: { list: { any }, seen: { [number]: boolean } } } }

local function liveMirror(s: any, c: any): boolean
	return type(s) == "table" and s._props ~= nil and not rawget(s, "_destroyed") and not rawget(c, "_destroyed")
end

local function pairMirror(cliEnv: any, srvNode: any, cliNode: any)
	cliEnv._mirrorOf[srvNode], cliEnv._sourceOf[cliNode] = cliNode, srvNode
	local id: number = rawget(srvNode, "_id") or 0
	local byId: { [number]: MirrorRecord } = rawget(cliEnv, "_mirrorById") or {}
	local list: { MirrorRecord } = rawget(cliEnv, "_mirrorList") or {}
	rawset(cliEnv, "_mirrorById", byId)
	rawset(cliEnv, "_mirrorList", list)
	if byId[id] ~= nil then
		byId[id].srv, byId[id].cli = srvNode, cliNode
	else
		local rec: MirrorRecord = { id = id, srv = srvNode, cli = cliNode }
		byId[id] = rec
		table.insert(list, rec)
	end
end

local function unpairMirror(cliEnv: any, srvNode: any, cliNode: any?)
	cliEnv._mirrorOf[srvNode] = nil
	if cliNode ~= nil then cliEnv._sourceOf[cliNode] = nil end
	local id: number?, byId: { [number]: MirrorRecord }? = rawget(srvNode, "_id"), rawget(cliEnv, "_mirrorById")
	if id ~= nil and byId ~= nil and byId[id] ~= nil then
		byId[id].srv, byId[id].cli, byId[id] = nil, nil, nil
	end
end

local function setRepProp(cliInst: any, key: string, value: any)
	if cliInst._props[key] == value then return end
	rawset(cliInst, "_replicating", true)
	local ok, err = pcall(function() cliInst[key] = value end)
	rawset(cliInst, "_replicating", nil)
	if not ok then error(err, 0) end
end

local function writeProp(cliInst: any, key: string, value: any, useSet: boolean?)
	if useSet then
		setRepProp(cliInst, key, value)
	else
		cliInst._props[key] = value
	end
end

local function isReplicated(rep: Replicator, srvInst: any): boolean
	local ctx = rep.ctx
	if srvInst == ctx.cameraInst then return false end
	local cur, top: any = srvInst, nil
	while cur ~= nil and cur ~= ctx.gameInst do
		top, cur = cur, rawget(cur, "_parent")
	end
	return cur == ctx.gameInst and (top == ctx.replicatedStorage or top == ctx.workspaceInst or top == ctx.playersInst)
end

local function noteRef(rep: Replicator, holder: any, target: any)
	local tid: number?, hid: number? = rawget(target, "_id"), rawget(holder, "_id")
	if tid == nil or hid == nil then return end
	local b = rep.refHolders[tid] or { list = {}, seen = {} }
	rep.refHolders[tid] = b
	if not b.seen[hid] then
		b.seen[hid] = true
		table.insert(b.list, holder)
	end
end

local function forEachHolder(rep: Replicator, srvNode: any, cliEnv: any, fn: (any, any) -> ())
	local tid: number? = rawget(srvNode, "_id")
	local bucket = if tid ~= nil then rep.refHolders[tid] else nil
	if bucket == nil then return end
	for _, h in bucket.list do
		local ch = cliEnv._mirrorOf[h]
		if ch ~= nil and liveMirror(h, ch) then fn(h, ch) end
	end
end

local function resolveMirrorNode(
	srvInst: any,
	cliParent: any?,
	cliEnv: any,
	upgradePlayer: (any, any) -> any
): (any, boolean)
	local cliInst = cliEnv._mirrorOf[srvInst]
	if cliInst ~= nil and rawget(cliInst, "_destroyed") ~= true then return cliInst, true end
	local existed, cls, name = false, srvInst._props.ClassName, srvInst._props.Name
	if cls == "Player" and cliParent == cliEnv.Players then
		for _, ch in cliEnv.Players:GetChildren() do
			if ch.ClassName == "Player" and ch.UserId == srvInst.UserId then
				cliInst, existed = ch, true
				break
			end
		end
		cliInst = cliInst
			or upgradePlayer(cliEnv, {
				UserId = srvInst.UserId,
				Name = name,
				DisplayName = srvInst.DisplayName or name,
				AccountAge = srvInst.AccountAge or 365,
			})
	else
		local srvPath, srvIsSvc = rawget(srvInst, "_mountPath"), rawget(srvInst, "_isService") == true
		if cliParent ~= nil and (srvPath ~= nil or srvIsSvc) then
			for _, ch in rawget(cliParent, "_children") or {} do
				local okSrc = (srvPath ~= nil and rawget(ch, "_mountPath") == srvPath)
					or (srvIsSvc and rawget(ch, "_isService") == true)
				if ch._props.Name == name and ch._props.ClassName == cls and cliEnv._sourceOf[ch] == nil and okSrc then
					cliInst, existed = ch, true
					break
				end
			end
		end
		cliInst = cliInst or cliEnv.createInstance(cls, nil, true)
	end
	pairMirror(cliEnv, srvInst, cliInst)
	return cliInst, existed
end

local function copyScalarPropsAndMeta(
	srvInst: any,
	cliInst: any,
	cliEnv: any,
	customTypeof: (any) -> string,
	existed: boolean
)
	for _, k in Util.sortedKeys(cliInst._props) do
		if not SKIP_PROPS[k] and string.byte(k, 1) ~= 95 and srvInst._props[k] == nil then
			if customTypeof(cliInst._props[k]) == "Instance" then
				writeProp(cliInst, k, nil, existed)
			elseif existed then
				local sv = srvInst[k]
				if sv ~= nil or not cliEnv.strict then setRepProp(cliInst, k, sv) end
			end
		end
	end
	for _, k in Util.sortedKeys(srvInst._props) do
		local v = srvInst._props[k]
		if not SKIP_PROPS[k] and string.byte(k, 1) ~= 95 and type(v) ~= "function" then
			local kind = customTypeof(v)
			if kind ~= "Instance" and kind ~= "RBXScriptSignal" and (type(v) ~= "table" or kind ~= "table") then
				writeProp(cliInst, k, v, existed or k == "Text" or k == "TextSize")
			end
		end
	end
	local mountPath = rawget(srvInst, "_mountPath")
	if mountPath ~= nil then
		rawset(cliInst, "_mountPath", mountPath)
		cliEnv._mountedByPath[mountPath] = cliInst
	end
	for _, f in { "_loader", "_factory" } do
		if rawget(srvInst, f) ~= nil then rawset(cliInst, f, rawget(srvInst, f)) end
	end
	local sAttrs, cAttrs = rawget(srvInst, "_attributes"), rawget(cliInst, "_attributes")
	if cAttrs ~= nil then
		for _, a in Util.sortedKeys(cAttrs) do
			if sAttrs == nil or sAttrs[a] == nil then cliInst:SetAttribute(a, nil) end
		end
	end
	if sAttrs ~= nil then
		for _, a in Util.sortedKeys(sAttrs) do
			if customTypeof(sAttrs[a]) ~= "Instance" then cliInst:SetAttribute(a, sAttrs[a]) end
		end
	end
	local sTags, cTags = rawget(srvInst, "_tags"), rawget(cliInst, "_tags")
	if cTags ~= nil then
		for _, t in Util.sortedKeys(cTags) do
			if sTags == nil or not sTags[t] then cliInst:RemoveTag(t) end
		end
	end
	if sTags ~= nil then
		local order: { [string]: number }?, keys = rawget(srvInst, "_tagOrder") :: any, Util.sortedKeys(sTags)
		if order ~= nil then
			table.sort(keys, function(a: string, b: string): boolean
				local oa, ob = order[a] or math.huge, order[b] or math.huge
				return if oa ~= ob then oa < ob else a < b
			end)
		end
		for _, t in keys do
			if sTags[t] then cliInst:AddTag(t) end
		end
	end
end

local function remapRefs(rep: Replicator, srvInst: any, cliInst: any, cliEnv: any, syncing: boolean, existed: boolean?)
	local customTypeof, mirrorOf = rep.ctx.typeof, cliEnv._mirrorOf
	local function applyMap(
		src: { [string]: any }?,
		skip: boolean,
		getCur: (string) -> any,
		setVal: (string, any) -> ()
	)
		if src == nil then return end
		for _, k in Util.sortedKeys(src) do
			local v = src[k]
			if (not skip or not SKIP_PROPS[k]) and customTypeof(v) == "Instance" then
				local mapped = if isReplicated(rep, v) then mirrorOf[v] else nil
				if syncing then
					noteRef(rep, srvInst, v)
					setVal(k, mapped)
				elseif mapped ~= nil and getCur(k) ~= mapped then
					setVal(k, mapped)
				end
			end
		end
	end
	applyMap(
		srvInst._props,
		true,
		function(k) return cliInst._props[k] end,
		function(k, v) writeProp(cliInst, k, v, not syncing or existed == true) end
	)
	applyMap(
		rawget(srvInst, "_attributes"),
		false,
		function(a) return cliInst:GetAttribute(a) end,
		function(a, v) cliInst:SetAttribute(a, v) end
	)
end

local function clearRefHolders(rep: Replicator, cliEnv: any, srvNode: any, cliTarget: any)
	forEachHolder(rep, srvNode, cliEnv, function(_, ch)
		for _, k in Util.sortedKeys(ch._props) do
			if not SKIP_PROPS[k] and ch._props[k] == cliTarget then setRepProp(ch, k, nil) end
		end
		local attrs: { [string]: any }? = rawget(ch, "_attributes") :: any
		if attrs ~= nil then
			for _, a in Util.sortedKeys(attrs) do
				if attrs[a] == cliTarget then ch:SetAttribute(a, nil) end
			end
		end
	end)
end

local function clearAndUnpairSubtree(rep: Replicator, cliEnv: any, srvNode: any)
	local cliTarget = cliEnv._mirrorOf[srvNode]
	if cliTarget ~= nil then
		clearRefHolders(rep, cliEnv, srvNode, cliTarget)
		unpairMirror(cliEnv, srvNode, cliTarget)
	end
	for _, ch in rawget(srvNode, "_children") or {} do
		clearAndUnpairSubtree(rep, cliEnv, ch)
	end
end

local function syncSubtree(rep: Replicator, srvInst: any, cliEnv: any, touched: { any }?): any
	local ctx = rep.ctx
	if srvInst == ctx.cameraInst then return nil end
	local srvParent = rawget(srvInst, "_parent")
	local cliParent = if srvParent ~= nil then cliEnv._mirrorOf[srvParent] else nil
	if srvParent ~= nil and cliParent == nil and isReplicated(rep, srvParent) then
		cliParent = syncSubtree(rep, srvParent, cliEnv, touched)
	end
	local cliInst, existed = resolveMirrorNode(srvInst, cliParent, cliEnv, ctx.upgradePlayer)
	if touched ~= nil then table.insert(touched, srvInst) end
	copyScalarPropsAndMeta(srvInst, cliInst, cliEnv, ctx.typeof, existed)
	if cliInst._props.ClassName == "Player" then
		for _, p in { "Backpack", "PlayerGui", "StarterGear" } do
			local sc, cc = srvInst._props[p], cliInst._props[p]
			if sc ~= nil and cc ~= nil then
				pairMirror(cliEnv, sc, cc)
				if touched ~= nil then table.insert(touched, sc) end
			end
		end
	end
	for _, ch in rawget(srvInst, "_children") or {} do
		syncSubtree(rep, ch, cliEnv, touched)
	end
	remapRefs(rep, srvInst, cliInst, cliEnv, true, existed)
	if rawget(cliInst, "_parent") ~= cliParent then cliInst.Parent = cliParent end
	ctx.ensureRemoteBound(cliInst)
	return cliInst
end

local function resolveRefsTo(rep: Replicator, cliEnv: any, touched: { any })
	local seen: { [number]: boolean } = {}
	for _, target in touched do
		forEachHolder(rep, target, cliEnv, function(h, ch)
			local hid: number = (rawget(h, "_id") :: any) or 0
			if not seen[hid] then
				seen[hid] = true
				remapRefs(rep, h, ch, cliEnv, false)
			end
		end)
	end
end

return function(env: any, ctx: any)
	local server, client = ctx.server, ctx.client
	local rep: Replicator = { env = env, ctx = ctx, refHolders = {} }

	ctx.getAttachedClientEnvs = function(): { any }
		local out, seen: { [any]: boolean } = {}, {}
		if server == nil then return out end
		for _, list in { server.clients, if server._net ~= nil then server._net.clients else nil } do
			if type(list) == "table" then
				for _, cl in list do
					if cl.connected ~= false and not cl.gone and cl._env ~= nil and not seen[cl._env] then
						seen[cl._env] = true
						table.insert(out, cl._env)
					end
				end
			end
		end
		return out
	end

	function env._syncClient(_self: any, cliEnv: any)
		if cliEnv == nil then return end
		pairMirror(cliEnv, ctx.gameInst, cliEnv.game)
		pairMirror(cliEnv, ctx.workspaceInst, cliEnv.workspace)
		pairMirror(cliEnv, ctx.terrainInst, cliEnv.workspace.Terrain)
		pairMirror(cliEnv, ctx.replicatedStorage, cliEnv._services.ReplicatedStorage)
		pairMirror(cliEnv, ctx.playersInst, cliEnv.Players)
		for _, root in { ctx.replicatedStorage, ctx.workspaceInst, ctx.playersInst } do
			for _, ch in rawget(root, "_children") or {} do
				syncSubtree(rep, ch, cliEnv)
			end
		end
		local list: { MirrorRecord }? = rawget(cliEnv, "_mirrorList") :: any
		if list == nil then return end
		local live: { MirrorRecord } = {}
		for _, r in list do
			if r.srv ~= nil and r.cli ~= nil and liveMirror(r.srv, r.cli) then table.insert(live, r) end
		end
		table.sort(live, function(a: MirrorRecord, b: MirrorRecord): boolean return a.id < b.id end)
		rawset(cliEnv, "_mirrorList", live)
		for _, r in live do
			remapRefs(rep, r.srv, r.cli, cliEnv, false)
		end
	end

	function env._syncChildInto(_self: any, srvChild: any, cliEnv: any, cliParent: any): any
		local sp = rawget(srvChild, "_parent")
		if sp ~= nil then pairMirror(cliEnv, sp, cliParent) end
		local touched = if sp ~= nil then { sp } else {}
		local cliChild = syncSubtree(rep, srvChild, cliEnv, touched)
		resolveRefsTo(rep, cliEnv, touched)
		if cliChild ~= nil then
			if rawget(cliChild, "_parent") ~= cliParent then cliChild.Parent = cliParent end
			ctx.ensureRemoteBound(cliChild)
		end
		return cliChild
	end

	if ctx.isClient then
		env._resolveMountedServerChild = function(inst: any, childName: string): any
			local mp, srv = rawget(inst, "_mountPath"), server or (if client then client.server else nil)
			local srvEnv = if srv then srv._env else nil
			local srvNode = if mp ~= nil
					and srvEnv ~= nil
					and srvEnv._mountedByPath ~= nil
				then srvEnv._mountedByPath[mp]
				else nil
			local srvChild = if srvNode ~= nil then srvNode:FindFirstChild(childName) else nil
			return if srvChild ~= nil then srvEnv:_syncChildInto(srvChild, env, inst) else nil
		end
	end

	if not (ctx.isServer and server ~= nil) then return end
	local function eachMirrored(srvInst: any, checkRep: boolean, fn: (any, any) -> ())
		local envs = ctx.getAttachedClientEnvs()
		if #envs == 0 or (checkRep and not isReplicated(rep, srvInst)) then return end
		for _, cliEnv in envs do
			local ci = cliEnv._mirrorOf[srvInst]
			if ci ~= nil and not rawget(ci, "_destroyed") then fn(cliEnv, ci) end
		end
	end
	local function replicateField(srvInst: any, val: any, apply: (any, any) -> ())
		local isInst = ctx.typeof(val) == "Instance"
		if isInst and isReplicated(rep, srvInst) then noteRef(rep, srvInst, val) end
		local targetRep = isInst and isReplicated(rep, val)
		eachMirrored(
			srvInst,
			true,
			function(cliEnv, ci) apply(ci, if isInst then (if targetRep then cliEnv._mirrorOf[val] else nil) else val) end
		)
	end
	env._onReparent = function(srvInst: any, newParent: any?)
		if newParent == nil and rawget(srvInst, "_destroying") == true then return end
		for _, cliEnv in ctx.getAttachedClientEnvs() do
			if newParent ~= nil and isReplicated(rep, srvInst) then
				local touched = {}
				syncSubtree(rep, srvInst, cliEnv, touched)
				resolveRefsTo(rep, cliEnv, touched)
			else
				local ci = cliEnv._mirrorOf[srvInst]
				if ci ~= nil and not rawget(ci, "_destroyed") then ci.Parent = nil end
				clearAndUnpairSubtree(rep, cliEnv, srvInst)
			end
		end
	end
	env._onPropChange = function(srvInst: any, key: string, val: any)
		if SKIP_PROPS[key] or string.byte(key, 1) == 95 or type(val) == "function" then return end
		replicateField(srvInst, val, function(ci, v) setRepProp(ci, key, v) end)
	end
	env._onAttrSet = function(srvInst: any, attr: string, val: any)
		replicateField(srvInst, val, function(ci, v) ci:SetAttribute(attr, v) end)
	end
	env.onTagChange = function(srvInst: any, tag: string, added: boolean)
		eachMirrored(srvInst, true, function(_, ci)
			if added then
				ci:AddTag(tag)
			else
				ci:RemoveTag(tag)
			end
		end)
	end
	env._onDestroy = function(srvInst: any)
		for _, cliEnv in ctx.getAttachedClientEnvs() do
			local ci = cliEnv._mirrorOf[srvInst]
			if ci ~= nil then
				clearRefHolders(rep, cliEnv, srvInst, ci)
				unpairMirror(cliEnv, srvInst, ci)
				if not rawget(ci, "_destroyed") then ci:Destroy() end
			end
		end
		local tid: number? = rawget(srvInst, "_id")
		if tid ~= nil then rep.refHolders[tid] = nil end
	end
end

--!strict
-- Automatic per-test DataModel instance sweeper (`sert.roblox.sweep`).

local registry = require("../core/registry")

export type SweepOptions = { gameRoot: any?, exclude: { Instance }? }
export type Snapshot = {
	roots: { Instance },
	keep: { [Instance]: boolean },
	excluded: { [Instance]: boolean },
	created: { Instance },
	connections: { RBXScriptConnection },
}

local STATIC_RS: { [string]: boolean } = {}
for _, k in string.split("sert Packages DevPackages ServerPackages Tests Specs sert.Request sert.Result", " ") do
	STATIC_RS[k] = true
end

local sweep = {}

local function safeSvc(dm: any, name: string): Instance?
	local ok, svc = pcall(function() return dm:GetService(name) end)
	return if ok then svc else nil
end

local function isUnderExcluded(inst: Instance, excluded: { [Instance]: boolean }): boolean
	local cur: Instance? = inst
	while cur ~= nil do
		if excluded[cur] then return true end
		local ok, parent = pcall(function() return (cur :: Instance).Parent end)
		cur = if ok then parent else nil
	end
	return false
end

local function walkChildren(node: Instance, excluded: { [Instance]: boolean }, onChild: (Instance) -> ())
	local ok, children = pcall(function() return node:GetChildren() end)
	if not ok or type(children) ~= "table" then return end
	for _, child in children do
		if not excluded[child] then
			onChild(child)
			walkChildren(child, excluded, onChild)
		end
	end
end

function sweep.snapshot(options: SweepOptions?): Snapshot
	local opts: SweepOptions, active = options or {}, registry.activeEnv()
	local dm = opts.gameRoot
		or (if active ~= nil then active.game else nil)
		or (if typeof(game) == "Instance" then game else nil)
	local roots: { Instance } = {}
	local keep: { [Instance]: boolean } = {}
	local excluded: { [Instance]: boolean } = {}
	local created: { Instance } = {}
	local conns: { RBXScriptConnection } = {}
	for _, ex in (opts.exclude or {}) :: { Instance } do
		excluded[ex] = true
	end
	if dm == nil then
		return { roots = roots, keep = keep, excluded = excluded, created = created, connections = conns }
	end

	for _, name in { "Workspace", "Lighting", "SoundService", "ReplicatedStorage" } do
		local svc = safeSvc(dm, name)
		if svc ~= nil then
			table.insert(roots, svc)
			if name == "Workspace" then
				for _, prop in { "Terrain", "CurrentCamera" } do
					local ok, v = pcall(function() return (svc :: any)[prop] end)
					if ok and v ~= nil then keep[v] = true end
				end
			elseif name == "ReplicatedStorage" then
				local okCh, ch = pcall(function() return svc:GetChildren() end)
				if okCh and type(ch) == "table" then
					for _, c in ch do
						if STATIC_RS[c.Name] then excluded[c] = true end
					end
				end
			end
		end
	end
	local plrs = safeSvc(dm, "Players")
	local okLp, lp = pcall(function() return if plrs ~= nil then (plrs :: any).LocalPlayer else nil end)
	local okPg, pg = pcall(
		function() return if okLp and lp ~= nil then lp:FindFirstChildOfClass("PlayerGui") else nil end
	)
	if okPg and pg ~= nil then table.insert(roots, pg) end

	for _, root in roots do
		keep[root] = true
		walkChildren(root, excluded, function(ch) keep[ch] = true end)
		local okC, conn: RBXScriptConnection? = pcall(function()
			return root.DescendantAdded:Connect(function(inst: Instance)
				if not keep[inst] and not isUnderExcluded(inst, excluded) then table.insert(created, inst) end
			end)
		end)
		if okC and conn ~= nil then table.insert(conns, conn) end
	end
	return { roots = roots, keep = keep, excluded = excluded, created = created, connections = conns }
end

function sweep.restore(snap: Snapshot): number
	for _, c in snap.connections do
		pcall(function() c:Disconnect() end)
	end
	table.clear(snap.connections)
	local destroyed = 0
	local function destroyList(list: { Instance }, filter: boolean)
		for i = #list, 1, -1 do
			local inst = list[i]
			if not filter or (not snap.keep[inst] and not isUnderExcluded(inst, snap.excluded)) then
				pcall(function()
					if inst.Parent ~= nil then
						inst:Destroy()
						destroyed += 1
					end
				end)
			end
		end
	end
	destroyList(snap.created, true)
	local stragglers: { Instance } = {}
	for _, root in snap.roots do
		walkChildren(root, snap.excluded, function(ch)
			if not snap.keep[ch] then table.insert(stragglers, ch) end
		end)
	end
	destroyList(stragglers, false)
	return destroyed
end

function sweep.around(fn: () -> (), options: SweepOptions?)
	local snap = sweep.snapshot(options)
	local ok, err = pcall(fn :: () -> ...any)
	sweep.restore(snap)
	if not ok then error(err, 0) end
end

return sweep

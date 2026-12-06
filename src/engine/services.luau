--!strict
-- Unified Roblox peer service builders for `sert.env` and `sert.sim`.

local Util = require("../core/util")
local DataStoreDouble = require("./datastore")
local EncodingDouble = require("./encoding_service")
local InstanceDouble = require("./instance")
local MemoryStoreDouble = require("./memorystore")
local Parallel = require("./parallel")
local Serialize = require("./serialize")
local Spatial = require("./spatial")

type Builder = (env: any, ctx: any, name: string) -> any
local PI, BACK = math.pi, 1.70158

local function bounceOut(t: number): number
	local n1, d1 = 7.5625, 2.75
	if t < 1 / d1 then return n1 * t * t end
	if t < 2 / d1 then
		t -= 1.5 / d1
		return n1 * t * t + 0.75
	end
	if t < 2.5 / d1 then
		t -= 2.25 / d1
		return n1 * t * t + 0.9375
	end
	t -= 2.625 / d1
	return n1 * t * t + 0.984375
end

local EASING_IN: { [string]: (number) -> number } = {
	Linear = function(t) return t end,
	Sine = function(t) return 1 - math.cos(t * PI / 2) end,
	Quad = function(t) return t * t end,
	Cubic = function(t) return t * t * t end,
	Quart = function(t) return t ^ 4 end,
	Quint = function(t) return t ^ 5 end,
	Exponential = function(t) return if t <= 0 then 0 else 2 ^ (10 * t - 10) end,
	Circular = function(t) return 1 - math.sqrt(math.max(0, 1 - t * t)) end,
	Back = function(t) return (BACK + 1) * t * t * t - BACK * t * t end,
	Bounce = function(t) return 1 - bounceOut(1 - t) end,
	Elastic = function(t)
		return if t <= 0
			then 0
			elseif t >= 1 then 1
			else -(2 ^ (10 * t - 10)) * math.sin((t * 10 - 10.75) * (2 * PI / 3))
	end,
}

local function enumName(v: any, d: string): string
	return if v == nil then d elseif type(v) == "string" then v else tostring(v.Name)
end
local Easing = {
	value = function(a: number, style: any?, dir: any?): number
		local t, c, d =
			math.clamp(a, 0, 1), EASING_IN[enumName(style, "Linear")] or EASING_IN.Linear, enumName(dir, "In")
		if d == "Out" then return 1 - c(1 - t) end
		if d == "InOut" then return if t < 0.5 then c(2 * t) / 2 else 1 - c(2 - 2 * t) / 2 end
		return c(t)
	end,
}

local function makeSet(w: string): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for _, k in string.split(w, " ") do
		out[k] = true
	end
	return out
end
local DOUBLE_FIELDS = makeSet("calls stores budgets failures maps queues conflict")
local TWEENABLE = makeSet("number boolean CFrame Rect Color3 UDim UDim2 Vector2 Vector2int16 Vector3 EnumItem")
local function retTrue(): boolean return true end

local function defService(ctx: any, cls: string, methods: { [string]: any }?, props: { [string]: any }?): any
	local inst = ctx.createInstance(cls, ctx.gameInst, true)
	rawset(inst, "_isService", true)
	if props ~= nil then
		for k, v in props do
			inst._props[k] = v
		end
	end
	if methods ~= nil then rawset(inst, "_methods", methods) end
	return inst
end

local function proxyService(ctx: any, cls: string, double: any): any
	local inst, wrapped: { [string]: any } = defService(ctx, cls), {}
	rawset(
		inst,
		"_methods",
		setmetatable({}, {
			__index = function(_: any, k: any): any
				if type(k) ~= "string" or DOUBLE_FIELDS[k] then return nil end
				if wrapped[k] ~= nil then return wrapped[k] end
				local m: any = double[k]
				if type(m) ~= "function" then return nil end
				local fn = function(_: any, ...: any): ...any return (m :: any)(double, ...) end
				wrapped[k] = fn
				return fn
			end,
		})
	)
	rawset(inst, "_double", double)
	rawset(inst, "_doubleFields", DOUBLE_FIELDS)
	return inst
end

local lazy: { [string]: Builder } = {}
local function genericService(_: any, ctx: any, name: string): any return defService(ctx, name) end
for _, n in
	string.split(
		"ReplicatedFirst ServerStorage ServerScriptService StarterPack StarterPlayer Lighting SoundService ProximityPromptService MaterialService LocalizationService AnalyticsService",
		" "
	)
do
	lazy[n] = genericService
end
for _, spec in { { "LogService", "MessageOut" }, { "ScriptContext", "Error" } } do
	lazy[spec[1]] = function(env, ctx) return defService(ctx, spec[1], nil, { [spec[2]] = env:signal() }) end
end

lazy.VRService = function(_, ctx) return defService(ctx, "VRService", nil, { VREnabled = false }) end
lazy.AvatarEditorService = function(_, ctx)
	return defService(
		ctx,
		"AvatarEditorService",
		{ SearchCatalogAsync = function() return DataStoreDouble.makePages({}, 1) end }
	)
end
lazy.Teams = function(_, ctx)
	return defService(ctx, "Teams", { GetTeams = function(s: any) return s:GetChildren() end })
end
lazy.StudioTestService = function(_, ctx)
	return defService(ctx, "StudioTestService", {
		GetTestArgs = function(s: any) return s._props.TestArgs end,
		EndTest = function(s: any, r: any) s._props.EndedResult = r end,
	})
end
lazy.SharedTableRegistry = function(_, ctx)
	ctx.sharedTableRegistry = ctx.sharedTableRegistry or {}
	return defService(ctx, "SharedTableRegistry", Parallel.sharedTableRegistryMethods(ctx.sharedTableRegistry) :: any)
end
lazy.DataStoreService = function(_, ctx)
	return proxyService(
		ctx,
		"DataStoreService",
		if ctx.host and ctx.host.DataStoreService
			then ctx.host.DataStoreService
			else DataStoreDouble.new({ clock = ctx.getUnixTime })
	)
end
lazy.EncodingService = function(_, ctx)
	return proxyService(
		ctx,
		"EncodingService",
		if ctx.host and ctx.host.EncodingService then ctx.host.EncodingService else EncodingDouble.new()
	)
end
lazy.Debris = function(env, ctx)
	return defService(ctx, "Debris", {
		AddItem = function(_: any, item: any, life: number?)
			Parallel.assertSerial(env, "Function Debris.AddItem")
			if item ~= nil then ctx.task.delay(life or 10, function() pcall(item.Destroy, item) end) end
		end,
	})
end
lazy.ContentProvider = function(_, ctx)
	local ok = ctx.Enum.AssetFetchStatus.Success
	return defService(ctx, "ContentProvider", {
		PreloadAsync = function(_: any, assets: { any }, cb: ((string, any) -> ())?)
			if type(assets) == "table" and cb ~= nil then
				for _, a in assets do
					cb(tostring(a), ok)
				end
			end
		end,
	})
end
lazy.PolicyService = function(_, ctx)
	return defService(ctx, "PolicyService", {
		GetPolicyInfoForPlayerAsync = function()
			return {
				AreAdsAllowed = true,
				ArePaidRandomItemsRestricted = false,
				AllowedExternalLinkReferences = { "Discord", "GitHub", "YouTube", "Twitch" },
				IsPaidItemTradingAllowed = true,
				IsSubjectToChinaPolicies = false,
			}
		end,
	})
end
lazy.AssetService = function(_, ctx)
	return defService(ctx, "AssetService", {
		CreateMeshPartAsync = function(_: any, id: any)
			local mp = ctx.createInstance("MeshPart")
			mp._props.MeshId = tostring(id or "")
			return mp
		end,
		CreateEditableImageAsync = function(_: any, o: { Size: any? }?)
			local img = ctx.createInstance("EditableImage")
			if type(o) == "table" and o.Size ~= nil then img._props.Size = o.Size end
			return img
		end,
		CreateEditableMeshAsync = function() return ctx.createInstance("EditableMesh") end,
	})
end
lazy.InsertService = function(_, ctx)
	local ci: any = ctx.createInstance
	return defService(ctx, "InsertService", {
		LoadAsset = function(_: any, id: number)
			local m = ci("Model")
			m.Name = `Asset{id}`
			local t = ci("Tool", m)
			t.Name = `Tool{id}`
			ci("Part", t).Name = "Handle"
			return m
		end,
		CreateMeshPartAsync = function(_: any, id: any) return ctx.getService("AssetService"):CreateMeshPartAsync(id) end,
	})
end
lazy.BadgeService = function(env, ctx)
	return defService(ctx, "BadgeService", {
		UserHasBadgeAsync = function(_: any, uid: number, bid: number)
			return env.badges[uid] ~= nil and env.badges[uid][bid] == true
		end,
		AwardBadge = function(_: any, uid: number, bid: number)
			env.badges[uid] = env.badges[uid] or {}
			env.badges[uid][bid] = true
			return true
		end,
		GetBadgeInfoAsync = function(_: any, bid: number)
			return { Name = `Badge{bid}`, Description = "", IconImageId = bid, IsEnabled = true }
		end,
	})
end
lazy.UserService = function(env, ctx)
	return defService(ctx, "UserService", {
		GetUserInfosByUserIdsAsync = function(_: any, uids: { number })
			local out = {}
			for _, uid in uids do
				local u = env.userNames[uid] or `Player{uid}`
				table.insert(out, { Id = uid, Username = u, DisplayName = u, HasVerifiedBadge = false })
			end
			return out
		end,
	})
end
lazy.StarterGui = function(_, ctx)
	local st: { [string]: any }, en: { [any]: boolean } = {}, {}
	return defService(ctx, "StarterGui", {
		SetCore = function(_: any, n: string, v: any) st[n] = v end,
		GetCore = function(_: any, n: string) return st[n] end,
		SetCoreGuiEnabled = function(_: any, t: any, v: boolean) en[t] = v end,
		GetCoreGuiEnabled = function(_: any, t: any) return en[t] ~= false end,
	})
end
lazy.GuiService = function(_, ctx)
	local V2 = ctx.dt.Vector2
	return defService(ctx, "GuiService", {
		GetGuiInset = function(s: any): (any, any)
			if s._props._guiInset ~= nil then return s._props._guiInset, V2.zero end
			local tb = s._props.TopbarInset
			return V2.new(0, if tb ~= nil and type(tb.Height) == "number" then tb.Height else 58), V2.zero
		end,
		IsTenFootInterface = function() return false end,
	}, { TopbarInset = ctx.dt.Rect.new(0, 0, 1280, 58) })
end
lazy.CollectionService = function(env, ctx)
	local function sig(m: { [string]: any }, t: string)
		m[t] = m[t] or env:signal()
		return m[t]
	end
	return defService(ctx, "CollectionService", {
		AddTag = function(_: any, i: any, t: string) i:AddTag(t) end,
		RemoveTag = function(_: any, i: any, t: string) i:RemoveTag(t) end,
		HasTag = function(_: any, i: any, t: string) return i:HasTag(t) end,
		GetTags = function(_: any, i: any) return i:GetTags() end,
		GetTagged = function(_: any, t: string) return InstanceDouble.getTagged(env, t) end,
		GetAllTags = function(): { string }
			local out: { string } = {}
			if type(env._tags) == "table" then
				for tag, list in env._tags do
					if type(list) == "table" and #list > 0 then table.insert(out, tag) end
				end
				table.sort(out)
			end
			return out
		end,
		GetInstanceAddedSignal = function(_: any, t: string) return sig(env._tagAddedSignals, t) end,
		GetInstanceRemovedSignal = function(_: any, t: string) return sig(env._tagRemovedSignals, t) end,
	})
end
lazy.ContextActionService = function(env, ctx)
	local bound: { [string]: any } = {}
	return defService(ctx, "ContextActionService", {
		BindAction = function(_: any, n: string, fn: any, touch: boolean?, ...: any)
			Parallel.assertSerial(env, "Function ContextActionService.BindAction")
			bound[n] = { fn = fn, createTouchButton = touch, inputTypes = { ... } }
		end,
		BindActionAtPriority = function(_: any, n: string, fn: any, touch: boolean?, _: number, ...: any)
			Parallel.assertSerial(env, "Function ContextActionService.BindActionAtPriority")
			bound[n] = { fn = fn, createTouchButton = touch, inputTypes = { ... } }
		end,
		UnbindAction = function(_: any, n: string)
			Parallel.assertSerial(env, "Function ContextActionService.UnbindAction")
			bound[n] = nil
		end,
		UnbindAllActions = function()
			Parallel.assertSerial(env, "Function ContextActionService.UnbindAllActions")
			table.clear(bound)
		end,
		GetBoundActionInfo = function(_: any, n: string) return bound[n] or {} end,
		GetAllBoundActionInfo = function() return table.clone(bound) end,
	})
end
lazy.GroupService = function(env, ctx)
	return defService(ctx, "GroupService", {
		GetGroupInfoAsync = function(_: any, gid: number)
			local g: any = env.groups[gid] or {}
			return {
				Id = gid,
				Name = g.Name or `Group{gid}`,
				EmblemUrl = g.EmblemUrl or `rbxassetid://{gid}`,
				Description = g.Description or "",
				Owner = g.Owner or { Id = 1, Name = "Player1" },
				Roles = g.Roles
					or { { Name = "Member", Rank = 1 }, { Name = "Admin", Rank = 200 }, { Name = "Owner", Rank = 255 } },
			}
		end,
		GetGroupsAsync = function(_: any, uid: number)
			local ids: { number }, out = {}, {}
			for gid in env.groups do
				table.insert(ids, gid :: number)
			end
			table.sort(ids)
			for _, gid in ids do
				local g = env.groups[gid]
				local rank = if g.ranks then g.ranks[uid] else nil
				if rank and rank > 0 then
					table.insert(out, {
						Id = gid,
						Name = g.Name or `Group{gid}`,
						EmblemUrl = g.EmblemUrl or `rbxassetid://{gid}`,
						Rank = rank,
						Role = (if g.roles then g.roles[uid] else nil) or `Rank{rank}`,
						IsPrimary = false,
					})
				end
			end
			return out
		end,
	})
end
lazy.HttpService = function(env, ctx)
	local hd = if ctx.host and ctx.host.HttpService then ctx.host.HttpService else EncodingDouble.HttpService.new()
	local function fetch(self: any, req: any): string
		local r = self:RequestAsync(req)
		if type(r) ~= "table" or r.Success == false or (type(r.StatusCode) == "number" and r.StatusCode >= 400) then
			error(`HTTP {tostring(r and r.StatusCode or 0)} ({tostring(r and r.StatusMessage or "Error")})`, 3)
		end
		return r.Body
	end
	return defService(ctx, "HttpService", {
		GenerateGUID = function(_: any, w: boolean?) return hd:GenerateGUID(w) end,
		JSONEncode = function(_: any, v: any) return hd:JSONEncode(v) end,
		JSONDecode = function(_: any, t: string) return hd:JSONDecode(t) end,
		UrlEncode = function(_: any, t: string) return hd:UrlEncode(t) end,
		RequestAsync = function(s: any, req: any)
			if not s.HttpEnabled then error("Http requests are not enabled. Enable via game settings", 2) end
			local fn: ((any) -> any)? = env.httpHandler
			return if fn ~= nil
				then fn(req)
				else { Success = true, StatusCode = 200, StatusMessage = "OK", Headers = {}, Body = "{}" }
		end,
		GetAsync = function(s: any, url: string) return fetch(s, { Url = url, Method = "GET" }) end,
		PostAsync = function(s: any, url: string, body: string)
			return fetch(s, { Url = url, Method = "POST", Body = body })
		end,
	}, { HttpEnabled = true })
end
lazy.MemoryStoreService = function(_, ctx)
	local clk = setmetatable({}, {
		__index = function(_: any, k: any): any return if k == "now" then ctx.getClock() else nil end,
		__newindex = function() error("MemoryStoreService: the env owns this clock; advance it with env:advance", 2) end,
	}) :: any
	return proxyService(
		ctx,
		"MemoryStoreService",
		if ctx.host and ctx.host.MemoryStoreService
			then ctx.host.MemoryStoreService
			else MemoryStoreDouble.new(clk, { wait = function(s: number) ctx.task.wait(s) end })
	)
end
lazy.MessagingService = function(env, ctx)
	local dbl: any = if ctx.host and ctx.host.MessagingService then ctx.host.MessagingService else nil
	if dbl == nil then
		local topics: { [string]: any } = {}
		dbl = {
			SubscribeAsync = function(_: any, t: string, cb: (any) -> ())
				topics[t] = topics[t] or env:signal()
				return topics[t]:Connect(cb)
			end,
			PublishAsync = function(_: any, t: string, d: any)
				local p = Util.copy(d)
				if topics[t] ~= nil then topics[t]:Fire({ Data = p, Sent = ctx.getUnixTime() }) end
			end,
		}
	end
	return proxyService(ctx, "MessagingService", dbl)
end
lazy.PhysicsService = function(env, ctx)
	local g: { [string]: { [string]: boolean } } = { Default = { Default = true } }
	return defService(ctx, "PhysicsService", {
		RegisterCollisionGroup = function(_: any, n: string)
			Parallel.assertSerial(env, "Function PhysicsService.RegisterCollisionGroup")
			g[n] = g[n] or { [n] = true }
		end,
		UnregisterCollisionGroup = function(_: any, n: string)
			Parallel.assertSerial(env, "Function PhysicsService.UnregisterCollisionGroup")
			g[n] = nil
			for _, r in g do
				r[n] = nil
			end
		end,
		RenameCollisionGroup = function(_: any, f: string, t: string)
			Parallel.assertSerial(env, "Function PhysicsService.RenameCollisionGroup")
			if f == "Default" or f == t or g[f] == nil then return end
			g[t], g[f] = g[f], nil
			for _, r in g do
				r[t], r[f] = r[f], nil
			end
		end,
		IsCollisionGroupRegistered = function(_: any, n: string) return g[n] ~= nil end,
		CollisionGroupSetCollidable = function(_: any, a: string, b: string, c: boolean)
			Parallel.assertSerial(env, "Function PhysicsService.CollisionGroupSetCollidable")
			g[a], g[b] = g[a] or {}, g[b] or {}
			g[a][b], g[b][a] = c, c
		end,
		CollisionGroupsAreCollidable = function(_: any, a: string, b: string)
			return g[a] ~= nil and g[b] ~= nil and g[a][b] ~= false
		end,
		GetRegisteredCollisionGroups = function()
			local names = Util.sortedKeys(g)
			local out = table.create(#names)
			for i, k in names do
				out[i] = { name = k }
			end
			return out
		end,
	})
end
lazy.ReflectionService = function(env, ctx)
	return defService(ctx, "ReflectionService", {
		GetClass = function(_: any, cls: string): any
			if InstanceDouble.CLASSES[cls] == nil then return nil end
			return {
				Name = cls,
				Superclass = InstanceDouble.SUPERCLASS[cls],
				Permits = { GetService = if env:_hasService(cls) then true else nil },
			}
		end,
		GetPropertiesOfClass = function(_: any, cls: string)
			local sch, out = InstanceDouble.CLASSES[cls], {}
			if sch ~= nil then
				for _, pn in Util.sortedKeys(sch.members) do
					local m = sch.members[pn]
					if m.kind == "property" then
						table.insert(out, {
							Name = pn,
							Type = { ScriptType = m.type, EngineType = m.type },
							Permits = { Read = true, Write = if not m.readOnly then true else nil },
						})
					end
				end
			end
			return out
		end,
	})
end
lazy.TextChatService = function(env, ctx)
	return defService(ctx, "TextChatService", {
		CanUserChatAsync = retTrue,
		CanUsersChatAsync = retTrue,
		DisplayBubble = function(s: any, t: any, msg: string)
			table.insert(s._props._bubbles, { target = t, message = msg })
			s._props.BubbleDisplayed:Fire(t, msg)
		end,
	}, {
		ChatVersion = ctx.Enum.ChatVersion.TextChatService,
		CreateDefaultTextChannels = true,
		CreateDefaultCommands = true,
		BubbleDisplayed = env:signal(),
		_bubbles = {},
	})
end
lazy.TextService = function(env, ctx)
	local function meas(t: any, sz: any, mw: any): any
		local fs, aw =
			if type(sz) == "number" and sz > 0 then sz else 14,
			if type(mw) == "number" and mw > 0 and mw < 1e9 then mw else 0
		local w, h = InstanceDouble.measureText(tostring(t or ""), fs, aw > 0, aw)
		return ctx.dt.Vector2.new(w, h)
	end
	return defService(ctx, "TextService", {
		GetTextSize = function(_: any, t: string, sz: number, _: any, fsz: any?)
			return meas(t, sz, if fsz ~= nil then fsz.X else nil)
		end,
		GetTextBoundsAsync = function(_: any, p: any)
			return meas(if p then p.Text else "", if p then p.Size else nil, if p then p.Width else nil)
		end,
		FilterStringAsync = function(_: any, t: string, uid: number)
			local fn: ((string, number) -> string)? = env.textFilter
			local out = if fn ~= nil then fn(t, uid) else t
			local function get(): string return out end
			return {
				GetNonChatStringForBroadcastAsync = get,
				GetNonChatStringForUserAsync = get,
				GetChatForUserAsync = get,
			}
		end,
	})
end
lazy.Chat = function(env, ctx)
	local function filt(_: any, t: string, from: any): string
		local fn: ((string, number) -> string)? = env.textFilter
		if fn == nil then return t end
		return fn(
			t,
			if type(from) == "number"
				then from
				elseif type(from) == "table" and type(from.UserId) == "number" then from.UserId
				else 0
		)
	end
	return defService(ctx, "Chat", {
		FilterStringAsync = filt,
		FilterStringForBroadcast = filt,
		CanUserChatAsync = retTrue,
		CanUsersChatAsync = retTrue,
	})
end
lazy.UserInputService = function(env, ctx)
	local Enum, V2 = ctx.Enum, ctx.dt.Vector2
	local st = {
		keys = {} :: { any },
		buttons = {} :: { any },
		mouse = V2.new(0, 0),
		delta = V2.new(0, 0),
		lastType = Enum.UserInputType.MouseMovement,
	}
	ctx.inputState = st
	local function has(l: { any }, f: string, v: any): boolean
		for _, io in l do
			if io[f] == v then return true end
		end
		return false
	end
	return defService(ctx, "UserInputService", {
		GetMouseLocation = function(s: any) return s._props._mouseLocation or st.mouse end,
		GetMouseDelta = function() return st.delta end,
		IsKeyDown = function(_: any, kc: any) return has(st.keys, "KeyCode", kc) end,
		IsMouseButtonPressed = function(_: any, b: any) return has(st.buttons, "UserInputType", b) end,
		GetKeysPressed = function() return table.clone(st.keys) end,
		GetMouseButtonsPressed = function() return table.clone(st.buttons) end,
		GetFocusedTextBox = function() return env._focusedBox end,
		GetStringForKeyCode = function(_: any, kc: any)
			local k = type(kc)
			return if (k == "table" or k == "userdata") and kc.Name then kc.Name else tostring(kc)
		end,
		GetLastInputType = function() return st.lastType end,
		GetDeviceForm = function() return Enum.DisplaySize.Medium end,
	})
end

lazy.MarketplaceService = function(env, ctx)
	local gInst, Enum, prompts, seq = ctx.gameInst, ctx.Enum, {} :: { any }, 0
	local m = defService(ctx, "MarketplaceService", nil, {
		PromptGamePassPurchaseFinished = env:signal(),
		PromptPurchaseFinished = env:signal(),
		PromptBundlePurchaseFinished = env:signal(),
		PromptSubscriptionPurchaseFinished = env:signal(),
		PromptProductPurchaseFinished = env:signal(),
		_prompts = prompts,
	})
	local function uidOf(p: any): any return if type(p) == "table" then p.UserId else p end
	local function owns(b: { [any]: { [any]: boolean } }, w: any, id: any): boolean
		local mp = b[uidOf(w)]
		return mp ~= nil and mp[id] == true
	end
	local methods: { [string]: any } = {
		GetProductInfo = function(_: any, id: number)
			return env.marketplace.products[id]
				or {
					AssetId = id,
					Name = `Asset{id}`,
					Description = "",
					PriceInRobux = 100,
					Creator = { Id = gInst.CreatorId, Name = "Creator", CreatorType = "User" },
					AssetTypeId = 8,
					IsForSale = true,
				}
		end,
		UserOwnsGamePassAsync = function(_: any, w: any, id: number) return owns(env.marketplace.gamePasses, w, id) end,
		PlayerOwnsAsset = function(_: any, w: any, id: number) return owns(env.marketplace.assets, w, id) end,
		PlayerOwnsBundle = function(_: any, w: any, id: number) return owns(env.marketplace.bundles, w, id) end,
		CheckUserSubscriptionStatusAsync = function(_: any, w: any, id: string)
			local s = owns(env.marketplace.subscriptions, w, id)
			return { IsSubscribed = s, IsRenewing = s }
		end,
		PromptProductPurchase = function(_: any, plr: any, pid: number)
			table.insert(prompts, { kind = "Product", player = plr, id = pid })
			if ctx.server ~= nil and ctx.server.MarketplaceService ~= nil then return end
			local uid, pr, bought = uidOf(plr), m._props.ProcessReceipt, env.marketplace.autoApprove == true
			if type(pr) == "function" then
				seq += 1
				local info = env.marketplace.products[pid]
				bought = (pr :: (...any) -> any)({
					PurchaseId = string.format("receipt-%d-%d-%d", gInst.PlaceId :: number, tonumber(uid) or 0, seq),
					PlayerId = uid,
					ProductId = pid,
					PlaceIdWherePurchased = gInst.PlaceId,
					CurrencySpent = if type(info) == "table" and type(info.PriceInRobux) == "number"
						then info.PriceInRobux
						else 100,
					PurchaseType = Enum.InfoType.Product,
				}) == Enum.ProductPurchaseDecision.PurchaseGranted
			end
			m._props.PromptProductPurchaseFinished:Fire(uid, pid, bought)
		end,
	}
	for _, sp in
		{
			{ "PromptGamePassPurchase", "GamePass", "gamePasses", "PromptGamePassPurchaseFinished" },
			{ "PromptPurchase", "Asset", "assets", "PromptPurchaseFinished" },
			{ "PromptBundlePurchase", "Bundle", "bundles", "PromptBundlePurchaseFinished" },
			{ "PromptSubscriptionPurchase", "Subscription", "subscriptions", "PromptSubscriptionPurchaseFinished" },
		}
	do
		methods[sp[1]] = function(_: any, plr: any, id: any)
			table.insert(prompts, { kind = sp[2], player = plr, id = id })
			local ok, uid = env.marketplace.autoApprove == true, uidOf(plr)
			if ok and uid ~= nil then
				local b = env.marketplace[sp[3]]
				b[uid] = b[uid] or {}
				b[uid][id] = true
			end
			m._props[sp[4]]:Fire(plr, id, ok)
		end
	end
	methods.GetProductInfoAsync, methods.PlayerOwnsAssetAsync, methods.PlayerOwnsBundleAsync, methods.GetUserSubscriptionStatusAsync =
		methods.GetProductInfo,
		methods.PlayerOwnsAsset,
		methods.PlayerOwnsBundle,
		methods.CheckUserSubscriptionStatusAsync
	rawset(m, "_methods", methods)
	return m
end

lazy.TeleportService = function(env, ctx)
	local seq, reserved: { [string]: string } = 0, {}
	local function reserve(_: any, pid: number): (string, string)
		seq += 1
		local c, s = `access-{pid}-{seq}`, `server-{pid}-{seq}`
		reserved[c] = s
		return c, s
	end
	local function safe(d: any): any return if d ~= nil then Serialize.remote(d, { allowInstances = false }) else nil end
	local function extract(o: any?): any
		if type(o) ~= "table" then return nil end
		local okM, fn = pcall(function() return o.GetTeleportData end)
		if okM and type(fn) == "function" then
			local okC, td = pcall(fn, o)
			if okC and td ~= nil then return safe(td) end
		end
		local p = rawget(o, "_props")
		return if type(p) == "table" and p._teleportData ~= nil then safe(p._teleportData) else nil
	end
	local function rec(kind: string, pid: number, plrs: { any }, td: any, extra: { [string]: any }?)
		local e: { [string]: any } = { kind = kind, placeId = pid, players = plrs, teleportData = safe(td) }
		if extra ~= nil then
			for k, v in extra do
				e[k] = v
			end
		end
		table.insert(env.teleports, e)
	end
	local function onePlr(p: any?): { any }
		local t = p or env.LocalPlayer
		return if t ~= nil then { t } else {}
	end
	return defService(ctx, "TeleportService", {
		ReserveServer = reserve,
		ReserveServerAsync = reserve,
		TeleportAsync = function(s: any, pid: number, plrs: { any }, opts: any?)
			assert(type(plrs) == "table", "TeleportService:TeleportAsync expects an array of Players")
			local code, sid = "", ""
			if type(opts) == "table" then
				local p = rawget(opts, "_props") or opts
				if type(p.ReservedServerAccessCode) == "string" and #p.ReservedServerAccessCode > 0 then
					code, sid = p.ReservedServerAccessCode, reserved[p.ReservedServerAccessCode] or `server-{pid}`
				elseif p.ShouldReserveServer == true then
					code, sid = reserve(s, pid)
				end
			end
			rec(
				"TeleportAsync",
				pid,
				table.clone(plrs),
				nil,
				{ options = opts, teleportData = extract(opts), accessCode = code, privateServerId = sid }
			)
			local r = ctx.createInstance("TeleportAsyncResult", nil, true)
			r._props.PrivateServerId, r._props.ReservedServerAccessCode = sid, code
			return r
		end,
		Teleport = function(_: any, pid: number, p: any?, td: any?, scr: any?)
			rec("Teleport", pid, onePlr(p), td, { customLoadingScreen = scr })
		end,
		TeleportToPrivateServer = function(
			_: any,
			pid: number,
			code: string,
			plrs: { any },
			sp: string?,
			td: any?,
			scr: any?
		)
			rec(
				"TeleportToPrivateServer",
				pid,
				if type(plrs) == "table" then table.clone(plrs) else {},
				td,
				{ accessCode = code, privateServerId = reserved[code] or "", spawnName = sp, customLoadingScreen = scr }
			)
		end,
		TeleportToPlaceInstance = function(
			_: any,
			pid: number,
			iid: string,
			p: any?,
			sp: string?,
			td: any?,
			scr: any?
		)
			rec(
				"TeleportToPlaceInstance",
				pid,
				onePlr(p),
				td,
				{ instanceId = iid, spawnName = sp, customLoadingScreen = scr }
			)
		end,
		SetTeleportData = function(_: any, td: any) env._localTeleportData = safe(td) end,
		GetLocalPlayerTeleportData = function() return Util.copy(env._localTeleportData) end,
	}, { TeleportInitFailed = env:signal(), LocalPlayerArrivedFromTeleport = env:signal() })
end

lazy.TweenService = function(env, ctx)
	local Enum, dt, typeOf, active: { any } = ctx.Enum, ctx.dt, ctx.typeof, {}
	ctx.activeTweens = active
	local function lerp(a: any, b: any, t: number): any
		if a == nil then return b end
		if type(a) == "number" and type(b) == "number" then return a + (b - a) * t end
		local k = typeOf(a)
		if k ~= typeOf(b) then return a end
		if k == "UDim" then
			return dt.UDim.new(a.Scale + (b.Scale - a.Scale) * t, a.Offset + (b.Offset - a.Offset) * t)
		end
		if k == "Vector2" or k == "Vector3" or k == "Color3" or k == "UDim2" or k == "CFrame" then
			return a:Lerp(b, t)
		end
		if k == "Rect" then return dt.Rect.new(a.Min:Lerp(b.Min, t), a.Max:Lerp(b.Max, t)) end
		if k == "Vector2int16" then
			return dt.Vector2int16.new(math.round(a.X + (b.X - a.X) * t), math.round(a.Y + (b.Y - a.Y) * t))
		end
		return if t >= 1 then b else a
	end
	local function stop(st: any)
		st.active, st.runId = false, st.runId + 1
		local idx = table.find(active, st)
		if idx ~= nil then table.remove(active, idx) end
	end
	local function finish(st: any, pb: any)
		stop(st)
		st.elapsed, st.tween._props.PlaybackState = 0, pb
		st.tween.Completed:Fire(pb)
	end
	local function apply(st: any): boolean
		if rawget(st.tween, "_destroyed") == true then
			stop(st)
			return false
		end
		local myRun, info = st.runId, st.info
		local dur, del, rev, reps =
			math.max(info.Time or 0, 0), math.max(info.DelayTime or 0, 0), info.Reverses == true, info.RepeatCount or 0
		local cycles, cycLen = if reps < 0 then math.huge else reps + 1, del + dur * (if rev then 2 else 1)
		local target, done, alpha = st.tween._props.Instance, false, 0
		if cycLen <= 0 then
			done, alpha = reps >= 0, if rev then 0 else 1
		else
			local cyc = math.floor(st.elapsed / cycLen + 1e-9)
			if cyc >= cycles then
				done, alpha = true, if rev then 0 else 1
			else
				local w = math.max(st.elapsed - cyc * cycLen, 0)
				if w < del then
					st.tween._props.PlaybackState = Enum.PlaybackState.Delayed
					return false
				end
				st.tween._props.PlaybackState = Enum.PlaybackState.Playing
				local p = w - del
				alpha = if dur <= 0 then 1 elseif p <= dur then p / dur else 1 - (p - dur) / dur
			end
		end
		local eased = if done then alpha else Easing.value(alpha, info.EasingStyle, info.EasingDirection)
		if target ~= nil then
			for k, goal in st.goals do
				local sv = st.starts[k]
				target[k] = if done then (if alpha >= 1 or sv == nil then goal else sv) else lerp(sv, goal, eased)
				if st.runId ~= myRun or rawget(st.tween, "_destroyed") == true then return false end
			end
		end
		return done
	end
	local function update(step: number)
		if #active == 0 then return end
		for _, st in table.clone(active) do
			if not st.active then continue end
			if rawget(st.tween, "_destroyed") == true then
				stop(st)
				continue
			end
			local myRun = st.runId
			st.elapsed += step
			if apply(st) and st.active and st.runId == myRun then finish(st, Enum.PlaybackState.Completed) end
		end
	end
	if ctx.standalone then
		table.insert(ctx.frameCallbacks, update)
	elseif ctx.runService ~= nil and ctx.runService._props.Heartbeat ~= nil then
		table.insert(ctx.serviceConnections :: { any }, ctx.runService._props.Heartbeat:Connect(update))
	end
	return defService(ctx, "TweenService", {
		Create = function(_: any, target: any, info: any, propTable: { [string]: any })
			Parallel.assertSerial(env, "Function TweenService.Create")
			local sch = if type(target) == "table" and rawget(target, "_isInstance") == true
				then InstanceDouble.CLASSES[target._props.ClassName]
				else nil
			for k, goal in propTable do
				local ok, cur = pcall(function(): any return target[k] end)
				local mem = if sch ~= nil then sch.members[k] else nil
				local isP = if sch ~= nil
					then (mem ~= nil and mem.kind == "property") or target._props[k] ~= nil
					else ok and cur ~= nil and typeOf(cur) ~= "function" and typeOf(cur) ~= "RBXScriptSignal"
				local gk = typeOf(goal)
				local kd = if cur ~= nil then typeOf(cur) elseif mem ~= nil and mem.type ~= nil then mem.type else gk
				if not isP then error(`TweenService:Create no property named '{k}' for object '{target.Name}'`, 2) end
				if not TWEENABLE[kd] then
					error(
						`TweenService:Create property named '{k}' on object '{target.Name}' is not a data type that can be tweened`,
						2
					)
				end
				if gk ~= kd then
					error(
						`TweenService:Create property named '{k}' cannot be tweened due to type mismatch (property is a '{kd}', but given type is '{gk}')`,
						2
					)
				end
			end
			local tween = ctx.createInstance("Tween", nil, true)
			tween._props.Instance, tween._props.TweenInfo, tween._props.PlaybackState =
				target, info, Enum.PlaybackState.Begin
			local st: any = {
				tween = tween,
				info = info,
				goals = table.clone(propTable),
				starts = {},
				elapsed = 0,
				active = false,
				runId = 0,
			}
			rawset(tween, "_methods", {
				Play = function()
					if st.active or rawget(tween, "_destroyed") == true then return end
					if tween._props.PlaybackState ~= Enum.PlaybackState.Paused then
						st.elapsed = 0
						for k in st.goals do
							st.starts[k] = if target ~= nil then target[k] else nil
						end
					end
					for _, o in table.clone(active) do
						if o ~= st and o.tween._props.Instance == target then
							for k in st.goals do
								if o.goals[k] ~= nil then
									finish(o, Enum.PlaybackState.Cancelled)
									break
								end
							end
						end
					end
					st.runId, st.active = st.runId + 1, true
					table.insert(active, st)
					local del, dur = info.DelayTime or 0, info.Time or 0
					local cyc = del + dur * (if info.Reverses then 2 else 1)
					tween._props.PlaybackState = if (
							if cyc > 0 and st.elapsed > 0 then st.elapsed % cyc else st.elapsed
						) < del
						then Enum.PlaybackState.Delayed
						else Enum.PlaybackState.Playing
					if dur <= 0 and del <= 0 and (info.RepeatCount or 0) == 0 then
						local r = st.runId
						apply(st)
						if st.active and st.runId == r then finish(st, Enum.PlaybackState.Completed) end
					end
				end,
				Pause = function()
					if st.active then
						stop(st)
						tween._props.PlaybackState = Enum.PlaybackState.Paused
					end
				end,
				Cancel = function()
					if st.active or tween._props.PlaybackState == Enum.PlaybackState.Paused then
						finish(st, Enum.PlaybackState.Cancelled)
					else
						tween._props.PlaybackState = Enum.PlaybackState.Cancelled
					end
				end,
			})
			return tween
		end,
		GetValue = function(_: any, a: number, s: any?, d: any?) return Easing.value(a, s, d) end,
	})
end

local eager: { [string]: (env: any, ctx: any) -> any } = {}
local WS_SPATIAL: { [string]: any } = {
	Raycast = Spatial.raycast,
	Blockcast = Spatial.blockcast,
	Spherecast = Spatial.spherecast,
	Shapecast = Spatial.shapecast,
	GetPartBoundsInBox = Spatial.getPartBoundsInBox,
	GetPartBoundsInRadius = Spatial.getPartBoundsInRadius,
	GetPartsInPart = Spatial.getPartsInPart,
}
local WS_PHYS = string.split(
	"RegisterCollisionGroup UnregisterCollisionGroup RenameCollisionGroup IsCollisionGroupRegistered CollisionGroupSetCollidable CollisionGroupsAreCollidable GetRegisteredCollisionGroups",
	" "
)
local RUN_SIGNALS =
	string.split("Heartbeat PreRender RenderStepped PreAnimation Stepped PreSimulation PostSimulation", " ")

eager.Workspace = function(_, ctx)
	local ws = defService(ctx, "Workspace")
	local terrain = ctx.createInstance("Terrain", ws, true)
	ws._props.CurrentCamera, ws._props.Terrain = ctx.createInstance("Camera", ws, true), terrain
	local m: { [string]: any } = { GetServerTimeNow = function() return ctx.getUnixTime() end }
	for n, fn in WS_SPATIAL do
		m[n] = function(_: any, ...: any) return (fn :: any)(ws, terrain, ctx, ...) end
	end
	for _, n in WS_PHYS do
		m[n] = function(_: any, ...: any)
			local p: any = ctx.services.PhysicsService or ctx.getService("PhysicsService")
			return p[n](p, ...)
		end
	end
	rawset(ws, "_methods", m)
	return ws
end

eager.RunService = function(env, ctx)
	local rd, isS, isC, isSt, steps =
		if ctx.host ~= nil then ctx.host.RunService else nil,
		ctx.isServer,
		ctx.isClient,
		ctx.isStudio,
		ctx.renderSteps :: { any }
	local rs = defService(ctx, "RunService")
	local p = rs._props
	for _, s in RUN_SIGNALS do
		p[s] = (if rd ~= nil then rd[s] else nil) or ctx.threadedSignal()
	end
	if rd ~= nil and isC and p.PreRender ~= nil then
		local conn: any = p.PreRender:Connect(function(step: number)
			for _, e in table.clone(steps) do
				if e.active ~= false then e.fn(step) end
			end
		end)
		table.insert(ctx.serviceConnections :: { any }, conn)
	end
	p._renderSteps = steps
	local seq = 0
	local function unbind(_: any, name: string)
		Parallel.assertSerial(env, "Function RunService.UnbindFromRenderStep")
		for i = #steps, 1, -1 do
			if steps[i].name == name then
				steps[i].active = false
				table.remove(steps, i)
			end
		end
	end
	rawset(rs, "_methods", {
		IsServer = function() return if p.IsServer ~= nil then p.IsServer else isS end,
		IsClient = function() return if p.IsClient ~= nil then p.IsClient else isC end,
		IsStudio = function() return if p.IsStudio ~= nil then p.IsStudio else isSt end,
		IsRunning = function() return if p.IsRunning ~= nil then p.IsRunning else true end,
		IsRunMode = function() return if p.IsRunMode ~= nil then p.IsRunMode else false end,
		IsEdit = function() return false end,
		BindToRenderStep = function(s: any, name: string, prio: number, fn: (number) -> ())
			Parallel.assertSerial(env, "Function RunService.BindToRenderStep")
			if ctx.isStrict and not isC then
				error("RunService:BindToRenderStep() can only be called from a LocalScript", 2)
			end
			unbind(s, name)
			seq += 1
			local e: any = { name = name, priority = prio or 0, seq = seq, active = true }
			e.fn = function(step: number)
				if e.active then fn(step) end
			end
			table.insert(steps, e)
			table.sort(
				steps,
				function(a: any, b: any) return a.priority < b.priority or (a.priority == b.priority and a.seq < b.seq) end
			)
		end,
		UnbindFromRenderStep = unbind,
	})
	return rs
end

eager.Players = function(env, ctx)
	local srv, cli, isS, isC, pInst, standalone: { any } =
		ctx.server, ctx.client, ctx.isServer, ctx.isClient, defService(ctx, "Players"), {}
	function env._decoratePlayer(_: any, plr: any): any
		if plr == nil then return nil end
		local up = InstanceDouble.upgradePlayer(env, plr)
		if (isS or (srv == nil and cli == nil)) and rawget(up, "_parent") == nil then up.Parent = pInst end
		return up
	end
	local under: any = (if ctx.host ~= nil then ctx.host.Players else nil)
		or (if srv ~= nil then srv.Players or srv.players else nil)
		or (if cli ~= nil and cli.server ~= nil then cli.server.Players or cli.server.players else nil)
	if under ~= nil and isS then
		pInst._props.PlayerAdded, pInst._props.PlayerRemoving = under.PlayerAdded, under.PlayerRemoving
		local pConn: any = under.PlayerAdded:Connect(function(p: any) env:_decoratePlayer(p) end)
		table.insert(ctx.serviceConnections :: { any }, pConn)
		for _, p in under:GetPlayers() do
			env:_decoratePlayer(p)
		end
	else
		pInst._props.PlayerAdded, pInst._props.PlayerRemoving = env:signal(), env:signal()
	end
	local function makePlr(uid: number, name: string, disp: string?, age: number?)
		return InstanceDouble.upgradePlayer(
			env,
			{ UserId = uid, Name = name, DisplayName = disp or name, AccountAge = age or 365 }
		)
	end
	local ls: any = (if ctx.opts ~= nil then ctx.opts.localPlayer else nil) or (if cli ~= nil then cli.player else nil)
	if isC or ls ~= nil then
		local lp = if type(ls) == "table" and rawget(ls, "_isInstance") == true
			then ls
			elseif type(ls) == "table" then makePlr(
				ls.UserId or 1,
				ls.Name or `Player{ls.UserId or 1}`,
				ls.DisplayName,
				ls.AccountAge
			)
			elseif type(ls) == "number" then env:_decoratePlayer({ UserId = ls, Name = `Player{ls}` })
			else env:_decoratePlayer({ UserId = 1, Name = if type(ls) == "string" then ls else "Player1" })
		lp.Parent = pInst
		pInst._props.LocalPlayer, env.LocalPlayer = lp, lp
		table.insert(standalone, lp)
	end
	function env.addPlayer(_: any, spec: any, name: string?): any
		local isT = type(spec) == "table"
		local uid: number = if isT then spec.UserId else spec
		local uname: string = (if isT then spec.Name else name) or `Player{uid}`
		local disp: string = (if isT then spec.DisplayName else nil) or uname
		env.userNames[uid] = uname
		if under ~= nil and srv ~= nil and isS then
			local raw, cfn: ((any, number, any?) -> any)? = under:GetPlayerByUserId(uid), srv.client
			if raw == nil and not isT and cfn ~= nil then raw = cfn(srv, uid, { name = uname }).player end
			if raw ~= nil then
				local p = env:_decoratePlayer(raw)
				p.Name, p.DisplayName = uname, disp
				if pInst.CharacterAutoLoads == true and p.Character == nil and p.Parent == pInst then
					p:LoadCharacter()
				end
				return p
			end
		end
		for _, ex in standalone do
			if ex.UserId == uid then return ex end
		end
		local plr = makePlr(uid, uname, disp, if isT then spec.AccountAge else nil)
		plr.Parent = pInst
		table.insert(standalone, plr)
		if not (isT and under ~= nil and isS) then pInst.PlayerAdded:Fire(plr) end
		if pInst.CharacterAutoLoads == true and plr.Parent == pInst then plr:LoadCharacter() end
		return plr
	end
	function env.removePlayer(_: any, who: any)
		local uid = if type(who) == "table" then who.UserId else who
		if under ~= nil and srv ~= nil and isS then
			local ex, lfn: ((any, any) -> ())? = under:GetPlayerByUserId(uid), srv.leave
			if ex ~= nil and lfn ~= nil then lfn(srv, ex) end
			return
		end
		for i, ex in standalone do
			if ex.UserId == uid then
				table.remove(standalone, i)
				pInst.PlayerRemoving:Fire(ex)
				if ex.Character ~= nil then ex.Character:Destroy() end
				ex.Parent = nil
				break
			end
		end
	end
	local function getPlayers(): { any }
		if under ~= nil and isS then
			local l = under:GetPlayers()
			for _, p in l do
				env:_decoratePlayer(p)
			end
			return l
		end
		local out = {}
		for _, ch in pInst:GetChildren() do
			if ch.ClassName == "Player" then table.insert(out, ch) end
		end
		return if #out > 0 then out else table.clone(standalone)
	end
	local function makeDesc() return ctx.createInstance("HumanoidDescription") end
	local function makeHum()
		local ci: any = ctx.createInstance
		local m = ci("Model")
		ci("Humanoid", m)
		return m
	end
	local methods: { [string]: any } = {
		GetPlayers = getPlayers,
		GetPlayerByUserId = function(_: any, uid: number)
			if under ~= nil and isS then
				local p = under:GetPlayerByUserId(uid)
				return if p then env:_decoratePlayer(p) else nil
			end
			for _, p in getPlayers() do
				if p.UserId == uid then return p end
			end
			return nil
		end,
		GetPlayerFromCharacter = function(_: any, ch: any)
			if ch ~= nil then
				for _, p in getPlayers() do
					if p.Character == ch then return p end
				end
			end
			return nil
		end,
		GetNameFromUserIdAsync = function(_: any, uid: number)
			assert(uid and uid > 0, "GetNameFromUserIdAsync: invalid userId")
			if env.userNames[uid] ~= nil then return env.userNames[uid] end
			local p = pInst:GetPlayerByUserId(uid)
			return if p ~= nil then p.Name else `Player{uid}`
		end,
		GetUserIdFromNameAsync = function(_: any, n: string)
			local lo = string.lower(n)
			for uid, u in env.userNames do
				if string.lower(u) == lo then return uid end
			end
			for _, p in pInst:GetPlayers() do
				if string.lower(p.Name) == lo then return p.UserId end
			end
			local d = string.match(n, "^[Pp]layer(%d+)$")
			if d ~= nil then return tonumber(d) :: number end
			error(`Players:GetUserIdFromNameAsync: unknown user "{n}"`, 0)
		end,
		GetUserThumbnailAsync = function(_: any, uid: number)
			return `rbxthumb://type=AvatarHeadShot&id={uid}&w=420&h=420`, true
		end,
		GetFriendsAsync = function(_: any, uid: number)
			local fids: { number } = {}
			for fid in env.friends[uid] or {} do
				table.insert(fids, fid)
			end
			table.sort(fids)
			local items = table.create(#fids)
			for i, fid in fids do
				items[i] = { Id = fid, Username = `Player{fid}`, DisplayName = `Player{fid}`, IsOnline = false }
			end
			return DataStoreDouble.makePages(items, math.max(#items, 1))
		end,
		BanAsync = function(_: any, cfg: { UserIds: { number }?, DisplayReason: string? })
			for _, uid in (cfg.UserIds or {}) :: { number } do
				env.bans[uid] = cfg
				local p = pInst:GetPlayerByUserId(uid)
				if p ~= nil then p:Kick(cfg.DisplayReason or "Banned") end
			end
		end,
		UnbanAsync = function(_: any, cfg: { UserIds: { number }? })
			for _, uid in (cfg.UserIds or {}) :: { number } do
				env.bans[uid] = nil
			end
		end,
		GetBanHistoryAsync = function(_: any, uid: number)
			local it = env.bans[uid]
			return DataStoreDouble.makePages(if it then { it } else {}, 1)
		end,
	}
	for _, m in
		string.split(
			"GetHumanoidDescriptionFromUserId GetHumanoidDescriptionFromOutfitId GetHumanoidDescriptionFromUserIdAsync GetHumanoidDescriptionFromOutfitIdAsync",
			" "
		)
	do
		methods[m] = makeDesc
	end
	for _, m in
		string.split(
			"CreateHumanoidModelFromDescription CreateHumanoidModelFromUserId CreateHumanoidModelFromDescriptionAsync CreateHumanoidModelFromUserIdAsync",
			" "
		)
	do
		methods[m] = makeHum
	end
	rawset(pInst, "_methods", methods)
	return pInst
end

return table.freeze({ lazy = table.freeze(lazy), eager = table.freeze(eager), Easing = table.freeze(Easing) })

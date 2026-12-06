--!strict
-- Generalized property & stateful model tests covering all 42 verified `INV-ENG-*` engine invariants,
-- historical engine regressions (`BUG-18`..`BUG-33`, `BUG-35`, `BUG-36`), and `sert.env` parity.

local Audio = require("../src/engine/audio")
local DataStore = require("../src/engine/datastore")
local Datatypes = require("../src/engine/datatypes")
local EncodingService = require("../src/engine/encoding_service")
local InstanceDouble = require("../src/engine/instance")
local MemoryStore = require("../src/engine/memorystore")
local Parallel = require("../src/engine/parallel")
local Scheduler = require("../src/engine/scheduler")
local Serialize = require("../src/engine/serialize")
local Signal = require("../src/engine/signal")
local sert = require("../src")

local describe = sert.describe
local prop = sert.prop
local model = sert.model
local gen = sert.gen

describe("Instance hierarchy, lifecycle, attributes, tags, and layout invariants", function()
	prop(
		"INV-ENG-01/02/03: setParent prevents re-entrant cycles, destroyed parents, and stale DescendantAdded",
		function(g: sert.Gen)
			local env = sert.env.new({ signalBehavior = "Immediate" })
			local a = env.Instance.new("Folder", env.workspace)
			local b = env.Instance.new("Folder", a)
			local c = env.Instance.new("Folder", b)
			local d = env.Instance.new("Folder", env.workspace)
			local detachChild = g:bool()
			local attemptCycle = g:bool()
			local added: { any } = {}
			d.DescendantAdded:Connect(function(x: any) table.insert(added, x) end)
			a.DescendantRemoving:Connect(function(x: any)
				if x == b then
					if detachChild then c.Parent = nil end
					if attemptCycle then d.Parent = b end
				end
			end)

			local ok = pcall(function() b.Parent = d end)
			if attemptCycle then
				sert.ok(not ok, "re-entrant 2-cycle must be rejected")
				sert.ok(not (b.Parent == d and d.Parent == b), "parent links must remain acyclic")
			else
				sert.ok(ok)
				if detachChild then
					sert.eq(table.find(added, c), nil)
				else
					sert.ne(table.find(added, c), nil)
				end
			end

			local dead = env.Instance.new("Folder", env.workspace)
			dead:Destroy()
			local live = env.Instance.new("Folder")
			sert.throws(function() live.Parent = dead end)
			sert.eq(#dead:GetChildren(), 0)
		end,
		{ runs = 35 }
	)

	prop(
		"INV-ENG-04: CollectionService tag add/remove signal parity under re-entrant AncestryChanged",
		function(g: sert.Gen)
			local env = sert.env.new({ signalBehavior = "Immediate" })
			local cs: any = env:getService("CollectionService")
			local tag = "Tag_" .. tostring(g:int(1, 50))
			local adds, removes = 0, 0
			cs:GetInstanceAddedSignal(tag):Connect(function()
				adds += 1
			end)
			cs:GetInstanceRemovedSignal(tag):Connect(function()
				removes += 1
			end)

			local p = env.Instance.new("Part", env.workspace)
			p:AddTag(tag)
			local bounces = g:int(1, 3)
			p.AncestryChanged:Connect(function(_: any, newParent: any)
				if newParent == nil and bounces > 0 then
					bounces -= 1
					p.Parent = env.workspace
				end
			end)
			p.Parent = nil
			local diff = adds - removes
			sert.ok(diff >= 0 and diff <= 1, `tag signal imbalance: adds={adds}, removes={removes}`)
			sert.eq(diff, #cs:GetTagged(tag))
		end,
		{ runs = 30 }
	)

	prop(
		"INV-ENG-07 & BUG-28: Clone refuses locked services and clears non-Archivable internal refs",
		function(g: sert.Gen)
			local env = sert.env.new()
			sert.eq(env.game:Clone(), nil)
			sert.eq(env.workspace:Clone(), nil)

			local root = env.Instance.new("Folder", env.workspace)
			local external = env.Instance.new("Part", env.workspace)
			local nNodes = g:int(2, 6)
			local nodes: { any } = {}
			local archivable: { [any]: boolean } = {}
			for i = 1, nNodes do
				local p = env.Instance.new("Part", root)
				p.Name = `P{i}`
				local arch = g:bool()
				p.Archivable = arch
				nodes[i], archivable[p] = p, arch
			end
			local refs: { { name: string, target: any, internal: boolean, keep: boolean } } = {}
			for i = 1, g:int(1, 5) do
				local ov = env.Instance.new("ObjectValue", root)
				ov.Name = `Ref{i}`
				local pick = g:int(0, nNodes)
				if pick == 0 then
					ov.Value = external
					table.insert(refs, { name = ov.Name, target = external, internal = false, keep = true })
				else
					local tgt = nodes[pick]
					ov.Value = tgt
					table.insert(refs, { name = ov.Name, target = tgt, internal = true, keep = archivable[tgt] })
				end
			end

			local copy = root:Clone()
			sert.ne(copy, nil)
			for _, r in refs do
				local ovCopy = copy:FindFirstChild(r.name)
				sert.ne(ovCopy, nil)
				if not r.internal then
					sert.eq(ovCopy.Value, external)
				elseif r.keep then
					sert.ne(ovCopy.Value, nil)
					sert.ne(ovCopy.Value, r.target)
					sert.ok(ovCopy.Value:IsDescendantOf(copy))
				else
					sert.eq(ovCopy.Value, nil)
				end
			end
		end,
		{ runs = 35 }
	)

	prop(
		"INV-ENG-08/09/10: WaitForChild NaN/standalone timeout, flushLayouts recovery, BasePart.Orientation",
		function(g: sert.Gen)
			local env = sert.env.new({ signalBehavior = "Immediate" })
			local folder = env.Instance.new("Folder", env.workspace)
			local nanResult: any = "unset"
			env.task.spawn(function() nanResult = folder:WaitForChild("Missing", 0 / 0) end)
			for _, t in (env :: any)._sched.timers do
				sert.ok(t.wake == t.wake, "NaN timer must never enter scheduler heap")
			end
			sert.eq(nanResult, nil)

			local sa = InstanceDouble.new("Folder")
			local co = coroutine.create(function() return sa:WaitForChild("Missing", g:float(0.01, 1)) end)
			local okCo, saRes = coroutine.resume(co)
			sert.ok(okCo)
			sert.eq(saRes, nil)
			sert.eq(coroutine.status(co), "dead")

			-- INV-ENG-09: throwing AbsoluteSize listener must not wedge flushLayouts
			local sg = env.Instance.new("ScreenGui", env.workspace)
			local f1 = env.Instance.new("Frame", sg)
			f1.Size = env.UDim2.fromOffset(50, 50)
			local _ = f1.AbsoluteSize
			f1:GetPropertyChangedSignal("AbsoluteSize"):Connect(function() error("boom") end)
			pcall(function() f1.Size = env.UDim2.fromOffset(100, 100) end)
			local f2 = env.Instance.new("Frame", sg)
			local w, h = g:int(10, 400), g:int(10, 400)
			f2.Size = env.UDim2.fromOffset(w, h)
			sert.eq(f2.AbsoluteSize.X, w)
			sert.eq(f2.AbsoluteSize.Y, h)

			-- INV-ENG-10: BasePart.Orientation <-> CFrame coupling updates Spatial geometry
			local part = env.Instance.new("Part", env.workspace)
			part.Size = env.Vector3.new(10, 1, 1)
			part.Position = env.Vector3.new(0, 0, 0)
			part.Orientation = env.Vector3.new(0, 90, 0)
			local hitZ = env.workspace:Raycast(env.Vector3.new(0, 5, 4), env.Vector3.new(0, -10, 0))
			local hitX = env.workspace:Raycast(env.Vector3.new(4, 5, 0), env.Vector3.new(0, -10, 0))
			sert.ne(hitZ, nil)
			sert.eq(hitX, nil)
		end,
		{ runs = 30 }
	)

	prop(
		"BUG-18/19/24/25/26/27: RichText, HumanoidDescription copy, Attributes, UIScale, ScreenGui inset, Destroy",
		function(g: sert.Gen)
			local env = sert.env.new({
				isClient = true,
				isServer = false,
				signalBehavior = "Immediate",
				viewport = Datatypes.Vector2.new(g:int(300, 1920), g:int(300, 1080)),
			})
			local word = g:string("abcdef", 1, 10)
			local rich = `<b>{word}</b>&amp;&lt;x&gt;<br/><i>{word}</i>`
			local sg = env.Instance.new("ScreenGui", env.workspace)
			local lbl = env.Instance.new("TextLabel", sg)
			lbl.RichText = false
			lbl.Text = rich
			sert.eq(lbl.ContentText, rich)
			lbl.RichText = true
			sert.eq(lbl.ContentText, `{word}&<x>\n{word}`)

			local hd = env.Instance.new("HumanoidDescription")
			local input = { { AssetId = g:int(1, 999) } }
			hd:SetAccessories(input, true)
			input[1].AssetId = -1
			local got = hd:GetAccessories(true)
			sert.ne(got[1].AssetId, -1)
			got[1].AssetId = -2
			sert.ne(hd:GetAccessories(true)[1].AssetId, -2)

			local attrHost = env.Instance.new("Folder")
			sert.throws(function() attrHost:SetAttribute("Bad", env.Instance.new("Part")) end)
			sert.throws(function() attrHost:SetAttribute("Bad2", { 1, 2 }) end)
			local attrFires = 0
			attrHost.AttributeChanged:Connect(function()
				attrFires += 1
			end)
			attrHost:SetAttribute("N", 0 / 0)
			attrHost:SetAttribute("N", 0 / 0)
			sert.eq(attrFires, 1)

			local scaleVal =
				g:draw(gen.oneOf({ gen.float(0.25, 2.5), gen.constant(0), gen.constant(-2), gen.constant(0 / 0) }))
			local host = env.Instance.new("Frame", sg)
			host.Size = env.UDim2.fromOffset(100, 50)
			local uiScale = env.Instance.new("UIScale", host)
			uiScale.Scale = scaleVal
			local absSz = host.AbsoluteSize
			sert.ok(absSz.X == absSz.X and absSz.Y == absSz.Y and absSz.X >= 0 and absSz.Y >= 0)
			if scaleVal == scaleVal and scaleVal > 0 then
				sert.near(absSz.X, 100 * scaleVal, 1e-4)
				sert.near(absSz.Y, 50 * scaleVal, 1e-4)
			end

			local insetH = g:int(0, 100)
			local gs: any = env:getService("GuiService")
			rawset(gs._props, "_guiInset", env.Vector2.new(0, insetH))
			local ignore = g:bool()
			local sg2 = env.Instance.new("ScreenGui", env.workspace)
			sg2.IgnoreGuiInset = ignore
			local vpH = env.viewport.Y
			sert.eq(sg2.AbsoluteSize.Y, if ignore then vpH else math.max(0, vpH - insetH))

			local syncParent: any = nil
			sg2.Destroying:Connect(function() syncParent = sg2.Parent end)
			sg2:Destroy()
			sert.eq(syncParent, env.workspace)
			local lc = (env :: any)._layerCollectors
			if lc ~= nil then sert.eq(lc[sg2], nil) end
		end,
		{ runs = 35 }
	)

	model("BUG-20: UIPageLayout state machine matches sorted visible pages reference", {
		init = function() return { count = 0 } end,
		setup = function()
			local env = sert.env.new()
			local host = env.Instance.new("Frame", env.workspace)
			local pl = env.Instance.new("UIPageLayout", host)
			return { env = env, host = host, pl = pl, pages = {} :: { any } }
		end,
		commands = {
			add = {
				gen = function(_st: any, g: sert.Gen)
					return { order = g:int(-5, 5), vis = g:bool(), tag = g:int(1, 20) }
				end,
				run = function(sut: any, arg: any)
					local f = sut.env.Instance.new("Frame", sut.host)
					f.Name = `Page_{arg.tag}_{#sut.pages + 1}`
					f.LayoutOrder = arg.order
					f.Visible = arg.vis
					table.insert(sut.pages, f)
				end,
				next = function(st: any) return { count = st.count + 1 } end,
			},
			toggleVis = {
				gen = function(_st: any, g: sert.Gen) return g:int(1, 6) end,
				run = function(sut: any, idx: number)
					if #sut.pages == 0 then return end
					local p = sut.pages[((idx - 1) % #sut.pages) + 1]
					if p.Parent == sut.host then p.Visible = not p.Visible end
				end,
			},
			setCircular = {
				gen = function(_st: any, g: sert.Gen) return g:bool() end,
				run = function(sut: any, flag: boolean) sut.pl.Circular = flag end,
			},
			nextPage = {
				run = function(sut: any) sut.pl:Next() end,
			},
			prevPage = {
				run = function(sut: any) sut.pl:Previous() end,
			},
			jumpIdx = {
				gen = function(_st: any, g: sert.Gen) return g:int(0, 4) end,
				run = function(sut: any, idx: number) sut.pl:JumpToIndex(idx) end,
			},
			destroyOne = {
				gen = function(_st: any, g: sert.Gen) return g:int(1, 6) end,
				run = function(sut: any, idx: number)
					if #sut.pages == 0 then return end
					local pos = ((idx - 1) % #sut.pages) + 1
					local p = table.remove(sut.pages, pos)
					if p ~= nil then p:Destroy() end
				end,
			},
		},
		invariants = {
			validCurrentPage = function(_st: any, sut: any)
				local vis: { any } = {}
				for _, p in sut.pages do
					if p.Parent == sut.host and p.Visible then table.insert(vis, p) end
				end
				local cur = sut.pl.CurrentPage
				if #vis == 0 then
					sert.eq(cur, nil)
				else
					sert.ne(table.find(vis, cur), nil)
				end
			end,
		},
	}, { runs = 25, length = 16 })

	prop(
		"BUG-31 & INV-ENG-42/43: Remote path keying, Unreliable 900B cap, Serialize param/depth guards",
		function(g: sert.Gen)
			local env = sert.env.new({ signalBehavior = "Immediate" })
			local f1, f2 = env.Instance.new("Folder", env.workspace), env.Instance.new("Folder", env.workspace)
			f1.Name, f2.Name = "FA", "FB"
			local r1, r2 = env.Instance.new("RemoteEvent", f1), env.Instance.new("RemoteEvent", f2)
			r1.Name, r2.Name = "Ping", "Ping"
			local c1, c2 = 0, 0
			r1.OnServerEvent:Connect(function()
				c1 += 1
			end)
			r2.OnServerEvent:Connect(function()
				c2 += 1
			end)
			r1:FireServer("hello")
			sert.eq(c1, 1)
			sert.eq(c2, 0)

			local ur = env.Instance.new("UnreliableRemoteEvent", env.workspace)
			local urGot = 0
			ur.OnServerEvent:Connect(function()
				urGot += 1
			end)
			local len = g:int(10, 1200)
			ur:FireServer(string.rep("x", len))
			sert.eq(urGot, if len + 2 > 900 then 0 else 1)

			local rp = Datatypes.RaycastParams.new()
			local part = env.Instance.new("Part", env.workspace)
			rp.FilterDescendantsInstances = { part }
			local stripped = Serialize.remote(rp, { allowInstances = false })
			sert.eq(#stripped.FilterDescendantsInstances, 0)
			local mapped = Serialize.remote(rp, { allowInstances = true, mapInstance = function() return nil end })
			sert.eq(#mapped.FilterDescendantsInstances, 0)

			local deep: any = {}
			local cur = deep
			for _ = 1, 200 do
				local nxt: any = {}
				cur.a = nxt
				cur = nxt
			end
			sert.throws(function() Serialize.datastore(deep) end, "nesting too deep")
		end,
		{ runs = 30 }
	)
end)

describe("Signal and Scheduler invariants", function()
	prop(
		"INV-ENG-14/15/16: Signal dead-waiter _onEmpty, Wait(yieldFn) exit on DisconnectAll, error isolation",
		function(g: sert.Gen)
			local emptyCalls = 0
			local sig = Signal.new();
			(sig :: any)._onEmpty = function()
				emptyCalls += 1
			end
			local deadCo = coroutine.create(function() sig:Wait() end)
			coroutine.resume(deadCo)
			coroutine.close(deadCo)
			sert.eq(sig:connections(), 0)
			sert.eq(emptyCalls, 1)

			local sig2 = Signal.new()
			local ticks = 0
			sert.throws(function()
				sig2:Wait(function()
					ticks += 1
					if ticks == 1 then sig2:DisconnectAll() end
					assert(ticks < 5, "Wait(yieldFn) spun after DisconnectAll")
				end)
			end, "disconnected while waiting")

			local sig3 = Signal.new()
			local nTail = g:int(1, 5)
			local ran = 0
			sig3:Connect(function() error("listener1") end)
			for _ = 1, nTail do
				sig3:Connect(function()
					ran += 1
				end)
			end
			local ok = pcall(function() sig3:Fire() end)
			sert.ok(not ok)
			sert.eq(ran, nTail)
		end,
		{ runs = 30 }
	)

	prop(
		"INV-ENG-18/19/20/21/22 & BUG-35/36: Scheduler NaN, monotonicity, fastForward, idle, drain, batch cancel",
		function(g: sert.Gen)
			local s = Scheduler.new()
			local laterRan = false
			s:after(0 / 0, "a", function() end)
			s:after(g:float(0.05, 1), "a", function() laterRan = true end)
			s:runFor(1.5)
			sert.ok(laterRan)

			sert.throws(function() s:frame(-g:float(0.01, 5)) end)
			sert.throws(function() s:frame(0 / 0) end)

			local s0 = Scheduler.new()
			local firedAt = -1
			s0:after(0, "a", function() firedAt = s0.now end)
			s0:fastForward(g:float(0.5, 5))
			sert.eq(firedAt, 0)

			local s1 = Scheduler.new()
			local co = s1:defer("a", function() end)
			s1:cancel(co)
			sert.ok(s1:idle())

			local s2 = Scheduler.new({ onError = function(f) error(f.message, 0) end })
			s2:defer("a", function() error("boom1") end)
			pcall(function() s2:drain() end)
			local recovered = false
			s2:defer("a", function() recovered = true end)
			s2:drain()
			sert.ok(recovered)

			local s3 = Scheduler.new()
			local t2Ran = false
			local t2: thread
			s3:after(0.1, "a", function() s3:cancel(t2) end)
			t2 = s3:after(0.1, "a", function() t2Ran = true end)
			s3:runFor(0.2)
			sert.ok(not t2Ran)
			sert.eq(#s3.errors, 0)

			local s4 = Scheduler.new()
			local dur = g:float(0.5, 20)
			local order: { number } = {}
			for _ = 1, g:int(2, 8) do
				local delay = g:float(0, dur * 1.2)
				s4:after(delay, "a", function() table.insert(order, s4.now) end)
			end
			s4:fastForward(dur)
			sert.near(s4.now, dur, 1e-6)
			for i = 2, #order do
				sert.ok(order[i] >= order[i - 1] - 1e-9)
			end
		end,
		{ runs = 35 }
	)

	prop("BUG-33: Scheduler.explore stateHash pruning never misses a reachable failure", function(g: sert.Gen)
		local failSum = g:int(2, 4)
		local maxB = g:int(1, 2)
		local sum = 0
		local function body(c: any)
			sum = 0
			sum += c:choose(2, "a")
			sum += c:choose(2, "b")
			if sum == failSum and c:choose(2, "c") == 2 then error("hit") end
		end
		local unpruned = Scheduler.explore(body, { maxBranch = maxB, maxRuns = 16 })
		local pruned = Scheduler.explore(body, {
			maxBranch = maxB,
			maxRuns = 16,
			stateHash = function() return sum end,
		})
		if unpruned.failure ~= nil then
			sert.ne(pruned.failure, nil)
		else
			sert.eq(pruned.failure, nil)
		end
	end, { runs = 30 })
end)

describe("DataStore and MemoryStore invariants", function()
	prop(
		"INV-ENG-25/26/27/28 & Session A6: DataStore store IDs, AllScopes '/', UpdateAsync abort, Pages copy, Options",
		function(g: sert.Gen)
			local ds = DataStore.new()
			local p1, p2, p3 = g:string("abc", 1, 4), g:string("def", 1, 4), g:string("ghi", 1, 4)
			local s1 = ds:GetDataStore(`{p1}/{p2}`, p3)
			local s2 = ds:GetDataStore(p1, `{p2}/{p3}`)
			sert.ne(s1, s2)
			s1:SetAsync("k", "only-s1")
			sert.eq(s2:GetAsync("k"), nil)

			local scopeWithSlash = `{p1}/{p2}`
			local scoped = ds:GetDataStore("Items", scopeWithSlash)
			scoped:SetAsync("item1", 42)
			local opts = InstanceDouble.new("DataStoreOptions")
			opts.AllScopes = true
			opts:SetExperimentalFeatures({ v2 = true })
			local all = ds:GetDataStore("Items", nil, opts)
			local keys = all:ListKeysAsync():GetCurrentPage()
			sert.eq(#keys, 1)
			sert.eq(all:GetAsync(keys[1].KeyName), 42)

			local calls = 0
			ds.conflict = function() return true end
			s1:SetAsync("u", 10)
			local res = s1:UpdateAsync("u", function()
				calls += 1
				return nil
			end)
			sert.eq(res, nil)
			sert.eq(calls, 1)
			ds.conflict = nil

			local ods = ds:GetOrderedDataStore("Scores")
			ods:SetAsync("a", 10)
			local pages = ods:GetSortedAsync(true, 10)
			local page1 = pages:GetCurrentPage()
			page1[1].value = 999
			sert.eq(pages:GetCurrentPage()[1].value, 10)
		end,
		{ runs = 35 }
	)

	model("BUG-23: DataStore version monotonicity and RemoveAsync tombstone immutability", {
		init = function() return { history = {} :: { { ver: string, val: any, deleted: boolean } } } end,
		setup = function()
			local ds = DataStore.new()
			return { store = ds:GetDataStore("M"), history = {} :: { { ver: string, val: any, deleted: boolean } } }
		end,
		commands = {
			set = {
				gen = function(_st: any, g: sert.Gen) return g:int(-100, 100) end,
				run = function(sut: any, v: number)
					local ver = sut.store:SetAsync("k", v)
					table.insert(sut.history, { ver = ver, val = v, deleted = false })
				end,
			},
			inc = {
				gen = function(_st: any, g: sert.Gen) return g:int(1, 5) end,
				run = function(sut: any, d: number)
					local prev = if #sut.history > 0 and not sut.history[#sut.history].deleted
						then sut.history[#sut.history].val
						else 0
					local cur = sut.store:IncrementAsync("k", d)
					sert.eq(cur, prev + d)
					local _, info = sut.store:GetAsync("k")
					table.insert(sut.history, { ver = info.Version, val = cur, deleted = false })
				end,
			},
			remove = {
				run = function(sut: any)
					sut.store:RemoveAsync("k")
					local pages = sut.store:ListVersionsAsync("k")
					local curPage = pages:GetCurrentPage()
					local latest = curPage[#curPage]
					if latest ~= nil and (#sut.history == 0 or sut.history[#sut.history].ver ~= latest.Version) then
						table.insert(sut.history, { ver = latest.Version, val = nil, deleted = true })
					end
				end,
			},
		},
		invariants = {
			immutableVersions = function(_st: any, sut: any)
				local listed: { [string]: boolean } = {}
				for _, item in sut.store:ListVersionsAsync("k"):GetCurrentPage() do
					listed[item.Version] = item.IsDeleted == true
				end
				for i, rec in sut.history do
					local val, info = sut.store:GetVersionAsync("k", rec.ver)
					sert.eq(listed[rec.ver], rec.deleted)
					sert.eq(info.Version, rec.ver)
					if rec.deleted then
						sert.eq(val, nil)
					else
						sert.eq(val, rec.val)
					end
					if i > 1 then
						sert.ok((tonumber(rec.ver) :: number) > (tonumber(sut.history[i - 1].ver) :: number))
					end
				end
			end,
		},
	}, { runs = 25, length = 14 })

	prop(
		"BUG-29 & INV-ENG-30/31/32/33: MemoryStore limits, SortedMap nil sortKey pagination, Queue TTL=0/NaN, UpdateAsync TTL",
		function(g: sert.Gen)
			local clock = { now = 100 }
			local ms = MemoryStore.new(clock)

			local hm = ms:GetHashMap("H")
			sert.throws(function() hm:SetAsync("k", "ok", 0) end)
			sert.throws(function() hm:SetAsync("k", "ok", 0 / 0) end)
			sert.throws(function() hm:SetAsync("k", "ok", 3888001) end)
			sert.throws(function() hm:SetAsync("k", string.rep("a", 32 * 1024), 60) end)

			local sm = ms:GetSortedMap("S")
			sm:SetAsync("z", 1, 60)
			sm:SetAsync("a", 2, 60, g:int(1, 50))
			local p1 = sm:GetRangeAsync("Ascending", 1)
			sert.eq(#p1, 1)
			local p2 = sm:GetRangeAsync("Ascending", 10, { key = p1[1].key, sortKey = p1[1].sortKey })
			sert.eq(#p2, 1)
			sert.eq(p2[1].key, "a")

			sert.throws(function() ms:GetQueue("bad", 0 / 0) end)
			sert.throws(function() ms:GetQueue("bad2", -1) end)
			local q = ms:GetQueue("Q0", 0)
			q:AddAsync("job", 60)
			local items, id = q:ReadAsync(1, false, 0)
			sert.eq(#items, 1)
			q:RemoveAsync(id)
			sert.eq(q:GetSizeAsync(), 0)

			hm:SetAsync("exp", "stale", 5)
			local observed: { any } = {}
			ms.conflict = function()
				clock.now += 10
				return true
			end
			hm:UpdateAsync("exp", function(old: any)
				table.insert(observed, old)
				return "fresh"
			end, 60)
			sert.eq(observed[1], "stale")
			sert.eq(observed[2], nil)
		end,
		{ runs = 35 }
	)
end)

describe("Datatypes and Spatial invariants", function()
	prop(
		"INV-ENG-36/37/38/39/40: CFrame NaN/Euler gimbal, Range/Seq NaN, Color3/BrickColor/Region3, Random/Enum",
		function(g: sert.Gen)
			local CF, V3, C3 = Datatypes.CFrame, Datatypes.Vector3, Datatypes.Color3

			local nanCf = CF.new(0 / 0, 0, 0)
			local goodCf = CF.new(g:float(-10, 10), 0, 0)
			sert.ok(not nanCf:FuzzyEq(goodCf))
			sert.ok(not goodCf:FuzzyEq(nanCf))

			local eps = g:float(1e-4, 4e-3)
			local sign = if g:bool() then 1 else -1
			local a = g:float(-3, 3)
			local b = sign * (math.pi * 0.5 - eps)
			local c = g:float(-3, 3)
			for _, ord in
				{
					Datatypes.Enum.RotationOrder.XYZ,
					Datatypes.Enum.RotationOrder.YXZ,
					Datatypes.Enum.RotationOrder.XZY,
					Datatypes.Enum.RotationOrder.YZX,
					Datatypes.Enum.RotationOrder.ZXY,
					Datatypes.Enum.RotationOrder.ZYX,
				}
			do
				local cf = CF.fromEulerAngles(a, b, c, ord)
				local rx, ry, rz = cf:ToEulerAngles(ord)
				sert.ok(CF.fromEulerAngles(rx, ry, rz, ord):FuzzyEq(cf, 1e-5))
			end

			sert.throws(function() Datatypes.NumberRange.new(0 / 0, 1) end)
			sert.throws(
				function()
					Datatypes.NumberSequence.new({
						Datatypes.NumberSequenceKeypoint.new(0 / 0, 0),
						Datatypes.NumberSequenceKeypoint.new(1, 1),
					})
				end
			)
			local _, sat, _ = C3.new(-2, -1, -0.5):ToHSV()
			sert.ok(sat >= 0)
			sert.throws(function() Datatypes.BrickColor.palette(0 / 0) end)
			local reg = Datatypes.Region3.new(V3.new(0, 0, 0), V3.new(3, 3, 3))
			sert.throws(function() reg:ExpandToGrid(0) end)
			sert.throws(function() reg:ExpandToGrid(-4) end)

			local rng = Datatypes.Random.new(g:int(1, 1000))
			local hi, lo = g:int(10, 20), g:int(1, 9)
			local draw = rng:NextInteger(hi, lo)
			sert.ok(draw >= lo and draw <= hi)

			local looseEnum = Datatypes.newEnumRoot(false)
			local cname = "CustomMat_" .. tostring(g:int(1, 99))
			local custom = looseEnum.Material[cname]
			sert.eq(looseEnum.Material:FromName(cname), custom)
			sert.ne(table.find(looseEnum.Material:GetEnumItems(), custom), nil)
		end,
		{ runs = 40 }
	)

	prop(
		"BUG-22 & INV-ENG-45/46: Spatial rigid-motion invariance, overlap symmetry, Blockcast edge, Cylinder tangent",
		function(g: sert.Gen)
			local env = sert.env.new()
			local CF, V3 = env.CFrame, env.Vector3
			local shapes = { env.Enum.PartType.Block, env.Enum.PartType.Ball, env.Enum.PartType.Cylinder }

			local p1, p2 = env.Instance.new("Part", env.workspace), env.Instance.new("Part", env.workspace)
			p1.Shape, p2.Shape = shapes[g:int(1, 3)], shapes[g:int(1, 3)]
			p1.Size = V3.new(g:float(1, 4), g:float(1, 4), g:float(1, 4))
			p2.Size = V3.new(g:float(1, 4), g:float(1, 4), g:float(1, 4))
			p1.CFrame = CF.new(g:float(-3, 3), g:float(-3, 3), g:float(-3, 3))
				* CF.Angles(g:float(-3, 3), g:float(-3, 3), 0)
			p2.CFrame = CF.new(g:float(-3, 3), g:float(-3, 3), g:float(-3, 3))
				* CF.Angles(g:float(-3, 3), 0, g:float(-3, 3))

			local in1 = table.find(env.workspace:GetPartsInPart(p1), p2) ~= nil
			local in2 = table.find(env.workspace:GetPartsInPart(p2), p1) ~= nil
			sert.eq(in1, in2)

			local orig = p1.Position + V3.new(0, 10, 0)
			local dir = V3.new(0, -20, 0)
			local hit1 = env.workspace:Raycast(orig, dir)
			local T = CF.new(g:float(-20, 20), g:float(-20, 20), g:float(-20, 20))
				* CF.Angles(g:float(-2, 2), g:float(-2, 2), g:float(-2, 2))
			p1.CFrame, p2.CFrame = T * p1.CFrame, T * p2.CFrame
			local hit2 = env.workspace:Raycast(T:PointToWorldSpace(orig), T:VectorToWorldSpace(dir))
			sert.eq(hit1 ~= nil, hit2 ~= nil)
			if hit1 ~= nil and hit2 ~= nil then
				sert.near(hit1.Distance, hit2.Distance, 1e-3)
				sert.near(hit2.Normal.Magnitude, 1, 1e-4)
			end

			local e2 = sert.env.new()
			local target = e2.Instance.new("Part", e2.workspace)
			target.Size = e2.Vector3.new(4, 4, 4)
			target.CFrame = e2.CFrame.new(10, 0, 0) * e2.CFrame.Angles(0, 0, math.pi * 0.25)
			local bHit =
				e2.workspace:Blockcast(e2.CFrame.new(0, 0, 0), e2.Vector3.new(2, 2, 2), e2.Vector3.new(20, 0, 0))
			sert.ne(bHit, nil)
			sert.near(bHit.Position.Y, 0, 0.25)
			sert.near(bHit.Position.Z, 0, 0.25)

			local cyl = e2.Instance.new("Part", e2.workspace)
			cyl.Shape = e2.Enum.PartType.Cylinder
			cyl.Size = e2.Vector3.new(4, 2, 2)
			cyl.CFrame = e2.CFrame.new(0, 20, 0)
			sert.eq(e2.workspace:Raycast(e2.Vector3.new(0, 21, 0), e2.Vector3.new(0, 0, 5)), nil)
		end,
		{ runs = 30 }
	)
end)

describe("Parallel, Services, Audio, and EncodingService invariants", function()
	prop(
		"BUG-30 & INV-ENG-47/48: SharedTable keys/types/cycles and Actor SendMessage isolation/cleanup",
		function(g: sert.Gen)
			local ST: any = Parallel.SharedTable
			local st = ST.new()
			sert.throws(function() st[1.5] = "x" end)
			sert.throws(function() st[0 / 0] = "x" end)
			sert.throws(function() st[true] = "x" end)
			sert.throws(function() st.bad = setmetatable({}, { __type = "FakeType" }) end)

			st.self = st
			local cloned = ST.clone(st, true)
			sert.eq(cloned.self, cloned)
			local frozen = ST.cloneAndFreeze(st, true)
			sert.ok(ST.isFrozen(frozen))
			sert.eq(frozen.self, frozen)

			local env = sert.env.new()
			local actor = env.Instance.new("Actor", env.workspace)
			local got2, seenVal = false, 0
			local c2: any
			actor:BindToMessage("ping", function(payload: any)
				seenVal = payload.v
				payload.v = 999
				c2:Disconnect()
			end)
			c2 = actor:BindToMessage("ping", function() got2 = true end)
			local mtPayload = setmetatable({ v = g:int(1, 50) }, { __index = { extra = 1 } })
			local origV = mtPayload.v
			actor:SendMessage("ping", mtPayload)
			env:step()
			sert.eq(seenVal, origV)
			sert.eq(mtPayload.v, origV)
			sert.ok(not got2)

			local afterDestroy = false
			actor:BindToMessage("after", function() afterDestroy = true end)
			actor:Destroy()
			actor:SendMessage("after")
			env:step()
			sert.ok(not afterDestroy)
		end,
		{ runs = 30 }
	)

	model("BUG-21 & INV-ENG-50: PhysicsService collision group symmetry, clean re-register, and self-rename", {
		init = function() return {} end,
		setup = function()
			local env = sert.env.new()
			return { phys = env:getService("PhysicsService"), names = { "Default", "A", "B", "C", "D" } }
		end,
		commands = {
			reg = {
				gen = function(_st: any, g: sert.Gen) return g:int(2, 5) end,
				run = function(sut: any, idx: number) sut.phys:RegisterCollisionGroup(sut.names[idx]) end,
			},
			unreg = {
				gen = function(_st: any, g: sert.Gen) return g:int(2, 5) end,
				run = function(sut: any, idx: number) sut.phys:UnregisterCollisionGroup(sut.names[idx]) end,
			},
			rename = {
				gen = function(_st: any, g: sert.Gen) return { g:int(2, 5), g:int(2, 5) } end,
				run = function(sut: any, pair: { number })
					sut.phys:RenameCollisionGroup(sut.names[pair[1]], sut.names[pair[2]])
				end,
			},
			setCol = {
				gen = function(_st: any, g: sert.Gen) return { a = g:int(1, 5), b = g:int(1, 5), c = g:bool() } end,
				run = function(sut: any, t: { a: number, b: number, c: boolean })
					local a, b = sut.names[t.a], sut.names[t.b]
					if sut.phys:IsCollisionGroupRegistered(a) and sut.phys:IsCollisionGroupRegistered(b) then
						sut.phys:CollisionGroupSetCollidable(a, b, t.c)
					end
				end,
			},
		},
		invariants = {
			symmetricAndSelfRename = function(_st: any, sut: any)
				sert.ok(sut.phys:IsCollisionGroupRegistered("Default"))
				for _, a in sut.names do
					for _, b in sut.names do
						sert.eq(
							sut.phys:CollisionGroupsAreCollidable(a, b),
							sut.phys:CollisionGroupsAreCollidable(b, a)
						)
					end
				end
				for _, a in sut.names do
					if a ~= "Default" and sut.phys:IsCollisionGroupRegistered(a) then
						sut.phys:RenameCollisionGroup(a, a)
						sert.ok(sut.phys:IsCollisionGroupRegistered(a))
					end
				end
			end,
		},
	}, { runs = 25, length = 16 })

	prop(
		"BUG-32 & INV-ENG-51/52: RunService order/unbind, parallel assertSerial, TextService, Tween:Destroy",
		function(g: sert.Gen)
			local env = sert.env.new({ isClient = true, isServer = false, signalBehavior = "Immediate" })
			local rs: any = env:getService("RunService")
			local order: { string } = {}
			for _, name in
				{
					"PreRender",
					"RenderStepped",
					"PreAnimation",
					"PreSimulation",
					"Stepped",
					"PostSimulation",
					"Heartbeat",
				}
			do
				rs[name]:Connect(function() table.insert(order, name) end)
			end
			local s2Ran = false
			rs:BindToRenderStep("s1", 10, function() rs:UnbindFromRenderStep("s2") end)
			rs:BindToRenderStep("s2", 20, function() s2Ran = true end)
			env:step(1 / 60)
			sert.ok(not s2Ran)
			sert.eq(
				table.concat(order, ","),
				"PreRender,RenderStepped,PreAnimation,PreSimulation,Stepped,PostSimulation,Heartbeat"
			)

			local ts: any = env:getService("TextService")
			local txt = g:string("abc ", 1, 15)
			local fsz, w = g:int(8, 32), g:int(40, 300)
			sert.eq(
				ts:GetTextSize(txt, fsz, env.Enum.Font.SourceSans, env.Vector2.new(w, 200)),
				ts:GetTextBoundsAsync({ Text = txt, Size = fsz, Width = w })
			)

			local twSvc: any = env:getService("TweenService")
			local part = env.Instance.new("Part", env.workspace)
			part.Transparency = 0
			local tw = twSvc:Create(part, env.TweenInfo.new(1), { Transparency = 1 })
			tw:Play()
			tw:Destroy()
			env:advance(0.5)
			sert.eq(part.Transparency, 0)
		end,
		{ runs = 25 }
	)

	prop(
		"INV-ENG-53/54: AudioAnalyzer diamond DAG summation, Wire destroy in WiringChanged, AudioPlayer:Stop in Looped",
		function(g: sert.Gen)
			local env = sert.env.new({ signalBehavior = "Immediate" })
			local ap = env.Instance.new("AudioPlayer", env.workspace)
			ap.Volume = g:float(0.5, 2)
			local f1, f2 = env.Instance.new("AudioFader", env.workspace), env.Instance.new("AudioFader", env.workspace)
			local az = env.Instance.new("AudioAnalyzer", env.workspace)
			for _, pair in { { ap, f1 }, { ap, f2 }, { f1, az }, { f2, az } } do
				local w = env.Instance.new("Wire", env.workspace)
				w.SourceInstance, w.TargetInstance = pair[1], pair[2]
			end
			ap:Play()
			sert.near(az.PeakLevel, ap.Volume * 2, 1e-6)

			local w2 = env.Instance.new("Wire", env.workspace)
			local f3 = env.Instance.new("AudioFader", env.workspace)
			w2.SourceInstance, w2.TargetInstance = ap, f3
			f3.WiringChanged:Connect(function() w2:Destroy() end)
			w2.TargetInstance = f1
			sert.eq(w2.Connected, false)

			local ap2 = env.Instance.new("AudioPlayer", env.workspace)
			ap2.Looping = true
			ap2.LoopRegion = env.NumberRange.new(0, 0.2)
			local loops = 0
			ap2.Looped:Connect(function()
				loops += 1
				ap2:Stop()
			end)
			ap2:Play()
			env:advance(1.0)
			sert.eq(loops, 1)
		end,
		{ runs = 25 }
	)

	prop(
		"INV-ENG-56/57: EncodingService hash string/Enum invariance and HttpService JSONDecode plain tables",
		function(g: sert.Gen)
			local enc = EncodingService.new()
			local http = EncodingService.HttpService.new()
			local payload = g:string(nil, 0, 32)
			for _, alg in { "Sha256", "Sha1", "Md5", "Blake2b", "Blake3" } do
				local enumItem = (Datatypes.Enum.HashAlgorithm :: any)[alg]
				sert.eq(enc:ComputeStringHash(payload, alg), enc:ComputeStringHash(payload, enumItem))
			end

			local t1 = { t = "buffer", base64 = g:int(1, 999) }
			local d1 = http:JSONDecode(http:JSONEncode(t1))
			sert.eq(type(d1), "table")
			sert.eq(d1.base64, t1.base64)

			local t2 = { t = "buffer", base64 = "AAAA" }
			local d2 = http:JSONDecode(http:JSONEncode(t2))
			sert.eq(type(d2), "table")
			sert.eq(d2.t, "buffer")
			sert.eq(d2.base64, "AAAA")
		end,
		{ runs = 35 }
	)
end)

describe("Engine review regressions (F07, F13, F14, F24, F25, F26)", function()
	sert.test("F07: Scheduler pools are per-scheduler and isolate owners across crash", function()
		local s1, s2 = Scheduler.new(), Scheduler.new()
		local coA: thread? = nil
		s1:deferSignal("peerA", function() coA = coroutine.running() end)
		s1:drain()
		sert.ne(coA, nil)
		sert.eq(s1:owns(coA :: thread), false)

		-- Distinct scheduler s2 never borrows s1's pooled coroutine.
		local coS2: thread? = nil
		s2:deferSignal("peerX", function() coS2 = coroutine.running() end)
		s2:drain()
		sert.ne(coS2, nil)
		sert.ne(coS2, coA)

		-- Reusing s1's pooled coroutine for peerB must not be closed by crashing peerA before drain.
		local peerBRan, coB = false, nil :: thread?
		s1:deferSignal("peerB", function()
			peerBRan = true
			coB = coroutine.running()
		end)
		s1:crash("peerA")
		s1:drain()
		sert.eq(peerBRan, true)
		sert.eq(coB, coA)
		sert.eq(#s1.errors, 0)

		-- A pooled coroutine whose owner crashes mid-run is not returned to the pool.
		local coC: thread? = nil
		s1:deferSignal("peerC", function()
			coC = coroutine.running()
			s1:crash("peerC")
		end)
		s1:drain()
		local coD: thread? = nil
		s1:deferSignal("peerD", function() coD = coroutine.running() end)
		s1:drain()
		sert.ne(coD, coC)
	end)

	sert.test(
		"F13: DataStore legacy request types map to canonical buckets including UpdateAsync and RemoveVersionAsync",
		function()
			local RT = Datatypes.Enum.DataStoreRequestType
			local ds = DataStore.new()
			ds:budget("StandardRead", 3)
			ds:budget("StandardWrite", 2)
			ds:budget("StandardList", 2)
			ds:budget("StandardRemove", 2)
			ds:budget("OrderedList", 2)
			ds:budget("OrderedWrite", 2)

			sert.eq(ds:GetRequestBudgetForRequestType(RT.GetAsync), 3)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.GetVersionAsync), 3)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.SetIncrementAsync), 2)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.ListAsync), 2)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.RemoveVersionAsync), 2)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.GetSortedAsync), 2)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.SetIncrementSortedAsync), 2)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.UpdateAsync), 2)

			local store = ds:GetDataStore("Items")
			local ver = store:SetAsync("k", 10)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.SetIncrementAsync), 1)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.UpdateAsync), 1)
			store:GetAsync("k")
			sert.eq(ds:GetRequestBudgetForRequestType(RT.GetAsync), 2)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.GetVersionAsync), 2)
			store:RemoveVersionAsync("k", ver)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.StandardRemove), 1)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.RemoveVersionAsync), 1)

			ds:budget(RT.UpdateAsync, 4)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.StandardRead), 4)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.StandardWrite), 4)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.UpdateAsync), 4)
			store:UpdateAsync("k", function(v: any) return (v or 0) + 1 end)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.StandardRead), 3)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.StandardWrite), 3)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.UpdateAsync), 3)

			ds:budget(RT.GetAsync, 5)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.StandardRead), 5)
			sert.eq(ds:GetRequestBudgetForRequestType(RT.UpdateAsync), 3)
		end
	)

	sert.test(
		"F14: All Audio node classes expose shared methods, clean up wires on Destroy, and sync cloned Wires",
		function()
			local env = sert.env.new({ signalBehavior = "Immediate" })
			local count = 0
			for cls in Audio.NODE_CLASSES do
				count += 1
				local node = env.Instance.new(cls, env.workspace)
				sert.eq(type(node:GetInputPins()), "table")
				sert.eq(type(node:GetOutputPins()), "table")
				sert.eq(type(node:GetConnectedWires("Input")), "table")
			end
			sert.eq(count, 25)

			-- Specialized Audio classes keep their own methods.
			local ap = env.Instance.new("AudioPlayer", env.workspace)
			local az = env.Instance.new("AudioAnalyzer", env.workspace)
			local em = env.Instance.new("AudioEmitter", env.workspace)
			local li = env.Instance.new("AudioListener", env.workspace)
			sert.eq(type(ap.Play), "function")
			sert.eq(type(az.GetSpectrum), "function")
			sert.eq(type(em.GetAudibilityFor), "function")
			sert.eq(type(li.GetInteractingEmitters), "function")

			-- Destroying a previously-unregistered Audio node disconnects attached wires.
			local rev = env.Instance.new("AudioReverb", env.workspace)
			local w = env.Instance.new("Wire", env.workspace)
			w.SourceInstance, w.TargetInstance = ap, rev
			sert.eq(w.Connected, true)
			local disconnected = false
			ap.WiringChanged:Connect(function(connected: boolean)
				if not connected then disconnected = true end
			end)
			rev:Destroy()
			sert.eq(w.Connected, false)
			sert.eq(disconnected, true)

			-- Cloning a container with Audio nodes and Wires syncs the cloned Wire links.
			local rig = env.Instance.new("Folder", env.workspace)
			local p1 = env.Instance.new("AudioPlayer", rig)
			p1.Volume = 0.75
			local eq = env.Instance.new("AudioEqualizer", rig)
			local a1 = env.Instance.new("AudioAnalyzer", rig)
			local w1 = env.Instance.new("Wire", rig)
			w1.SourceInstance, w1.TargetInstance = p1, eq
			local w2 = env.Instance.new("Wire", rig)
			w2.SourceInstance, w2.TargetInstance = eq, a1

			local rig2 = rig:Clone()
			rig2.Parent = env.workspace
			local p2 = rig2:FindFirstChildOfClass("AudioPlayer")
			local eq2 = rig2:FindFirstChildOfClass("AudioEqualizer")
			local a2 = rig2:FindFirstChildOfClass("AudioAnalyzer")
			sert.eq(#eq2:GetConnectedWires("Input"), 1)
			sert.eq(#eq2:GetConnectedWires("Output"), 1)
			p2:Play()
			sert.near(a2.PeakLevel, 0.75, 1e-6)
			sert.near(a1.PeakLevel, 0, 1e-6)
		end
	)

	sert.test("F24: Vector arithmetic rejects invalid scalar operands", function()
		local cases: { any } = {
			Datatypes.Vector3.new(2, 4, 6),
			Datatypes.Vector2.new(2, 4),
			Datatypes.Vector3int16.new(2, 4, 6),
			Datatypes.Vector2int16.new(2, 4),
		}
		for _, v in cases do
			sert.eq((v * 2).X, 4)
			sert.eq((2 * v).X, 4)
			sert.eq((v / 2).X, 1)
			sert.eq((v // 2).X, 1)
			sert.throws(function() return v + 1 end, "attempt to perform arithmetic %(add%)")
			sert.throws(function() return 1 + v end, "attempt to perform arithmetic %(add%)")
			sert.throws(function() return v - 1 end, "attempt to perform arithmetic %(sub%)")
			sert.throws(function() return 1 - v end, "attempt to perform arithmetic %(sub%)")
			sert.throws(function() return 1 / v end, "attempt to perform arithmetic %(div%)")
			sert.throws(function() return 1 // v end, "attempt to perform arithmetic %(idiv%)")
		end
	end)

	sert.test("F25: Player:LoadCharacter fires CharacterRemoving and destroys previous character", function()
		local env = sert.env.new({ signalBehavior = "Immediate" })
		local plr = env:addPlayer(42, "Tester")
		plr:LoadCharacter()
		local char1 = plr.Character
		sert.ne(char1, nil)

		local events: { string } = {}
		local remConn = plr.CharacterRemoving:Connect(function(c: any)
			sert.eq(c, char1)
			table.insert(events, "removing")
		end)
		char1.Destroying:Connect(function() table.insert(events, "destroying") end)
		plr.CharacterAdded:Connect(function() table.insert(events, "added") end)

		plr:LoadCharacter()
		local char2 = plr.Character
		sert.ne(char2, char1)
		sert.eq(char1.Parent, nil)
		sert.eq(char2.Parent, env.workspace)
		sert.eq(events, { "removing", "destroying", "added" })

		-- Safe if a CharacterRemoving handler destroys the old character itself.
		remConn:Disconnect()
		plr.CharacterRemoving:Connect(function(c: any) c:Destroy() end)
		plr:LoadCharacter()
		sert.ne(plr.Character, char2)
		sert.eq(char2.Parent, nil)
	end)

	sert.test(
		"F26: ReflectionService:GetClass returns nil for unknown classes and nil Superclass for Object",
		function()
			local env = sert.env.new()
			local refl: any = env:getService("ReflectionService")
			sert.eq(refl:GetClass("DefinitelyNotARealClass"), nil)
			local obj = refl:GetClass("Object")
			sert.ne(obj, nil)
			sert.eq(obj.Name, "Object")
			sert.eq(obj.Superclass, nil)
			local part = refl:GetClass("Part")
			sert.ne(part, nil)
			sert.eq(part.Name, "Part")
			sert.eq(part.Superclass, InstanceDouble.SUPERCLASS.Part)
		end
	)
end)

return nil

--!strict
-- Generalized property and model regression suite covering all 27 Slice-C invariant fixes (`INV-SIM-02..16`,
-- `INV-ENV-01..03`, `INV-RBX-01..09`), historical `sim`/`env`/`roblox` catalog bugs (`BUG-31`, `BUG-32`, `BUG-34`,
-- `BUG-37`..`BUG-41`), and Session P0/P1 ergonomic fixes (`A5`, `A6`).

local Linearize = require("../src/sim/linearize")
local Spec = require("../src/sim/spec")
local corpus = require("../src/prop/corpus")
local registry = require("../src/core/registry")
local runner = require("../src/core/runner")
local sert = require("../src")

local describe, prop, test = sert.describe, sert.prop, sert.test
local Sim, Env, Rbx = sert.sim, sert.env, sert.roblox
local Layout, Flicker, Runner, fuzzRemote, sweep = Rbx.Layout, Rbx.Flicker, Rbx.Runner, Rbx.fuzzRemote, Rbx.sweep

local function runIsolated(register: () -> (), opts: sert.RunOptions?): sert.Results
	local sub = registry.newState()
	registry.isolateDepth += 1
	local ok, res = pcall(function(): sert.Results
		return registry.withState(sub, function(): sert.Results
			register()
			local merged: sert.RunOptions = if opts ~= nil then table.clone(opts) else {}
			if merged.quiet == nil and merged.silent == nil then merged.quiet = true end
			if merged.raise == nil then merged.raise = false end
			return runner.run(merged)
		end)
	end)
	registry.isolateDepth -= 1
	if not ok then error(res, 0) end
	return res
end

local function captureRunner<T>(fn: () -> T): T
	local result: any = nil
	registry.isolateDepth += 1
	local ok, err = pcall(function()
		registry.output.capture(function() result = fn() end)
	end)
	registry.isolateDepth -= 1
	if not ok then error(err, 0) end
	return result :: T
end

-- 1. Linearizability & Spec Invariants (`INV-SIM-02..06`, `BUG-40`, `BUG-41`) -----------------------------------------

describe("Slice C Regressions: Linearize & Spec", function()
	prop(
		"INV-SIM-02: WGL isolates metatable state across backtracking branches (completeness & soundness)",
		function(g: sert.Gen)
			local initV = g:int(-100, 100)
			local writeV = initV + g:int(1, 50)
			local MT = { __index = { kind = "box" } }
			local function mk(v: number) return setmetatable({ v = v }, MT) end

			-- Completeness: concurrent `write` and `expectInit` must linearize as `expectInit -> write`.
			local okRes = Linearize.check({
				init = function() return mk(initV) end,
				step = function(st: any, op: string)
					if op == "write" then
						st.v = writeV
						return true, st
					end
					return st.v == initV, st
				end,
			}, {
				{ proc = 1, op = "write", arg = nil, res = nil, callAt = 0, retAt = 10 },
				{ proc = 2, op = "expectInit", arg = nil, res = nil, callAt = 1, retAt = 10 },
			})
			sert.eq(okRes.ok, true)

			-- Soundness: speculative mutation in a rejected step must never leak to a sibling branch.
			local badRes = Linearize.check({
				init = function() return mk(initV) end,
				step = function(st: any, op: string)
					if op == "speculate" then
						local was = st.v
						st.v = writeV
						return was == writeV, st
					end
					return st.v == writeV, st
				end,
			}, {
				{ proc = 1, op = "speculate", arg = nil, res = nil, callAt = 0, retAt = 10 },
				{ proc = 2, op = "needWrite", arg = nil, res = nil, callAt = 1, retAt = 10 },
			})
			sert.eq(badRes.ok, false)
		end,
		{ runs = 25, seed = 102 }
	)

	prop("INV-SIM-03: Spec.canonicalize distinguishes non-isomorphic cyclic topologies", function(g: sert.Gen)
		local len = g:int(2, 5)
		local function makeChain(backTarget: number): any
			local nodes: { any } = {}
			for i = 1, len do
				nodes[i] = { id = i }
			end
			for i = 1, len - 1 do
				nodes[i].next = nodes[i + 1]
			end
			nodes[len].next = nodes[backTarget]
			return nodes[1]
		end
		local g1, g2 = makeChain(1), makeChain(len)
		sert.ne(Spec.canonicalize(g1), Spec.canonicalize(g2))
		sert.eq(Spec.canonicalize(g1), Spec.canonicalize(makeChain(1)))
	end, { runs = 20, seed = 103 })

	prop(
		"INV-SIM-04 & BUG-41: Spec.canonicalize separates RaycastParams, OverlapParams, Instances, and order-invariant SharedTables",
		function(g: sert.Gen)
			local e = Env.new()
			local rp1, rp2 = e.RaycastParams.new(), e.RaycastParams.new()
			local iw = g:bool()
			rp1.IgnoreWater, rp2.IgnoreWater = iw, not iw
			sert.ne(Spec.canonicalize(rp1), Spec.canonicalize(rp2))

			local op1, op2 = e.OverlapParams.new(), e.OverlapParams.new()
			local mp = g:int(1, 20)
			op1.MaxParts, op2.MaxParts = mp, mp + g:int(1, 20)
			sert.ne(Spec.canonicalize(op1), Spec.canonicalize(op2))

			-- Distinct Instances with identical ClassName and Name must not collide.
			local p1, p2 = e.Instance.new("Part"), e.Instance.new("Part")
			p1.Name, p2.Name = "Twin", "Twin"
			sert.eq(Spec.canonicalize(p1), Spec.canonicalize(p1))
			sert.ne(Spec.canonicalize(p1), Spec.canonicalize(p2))

			-- SharedTable canonicalization is insertion-order invariant.
			local a, b = g:int(-50, 50), g:int(-50, 50)
			local st1, st2 = e.SharedTable.new(), e.SharedTable.new()
			st1.alpha, st1.beta = a, b
			st2.beta, st2.alpha = b, a
			sert.eq(Spec.canonicalize(st1), Spec.canonicalize(st2))
			e:destroy()
		end,
		{ runs = 20, seed = 104 }
	)

	prop("INV-SIM-05: Linearize.check maps -0.0 and +0.0 into the same partition", function(g: sert.Gen)
		local written = g:int(1, 500)
		local res = Linearize.check({
			init = function(): number return 0 end,
			partition = function(op: any): number return op.arg.key end,
			step = function(st: number, op: string, arg: any, r: any): (boolean, number)
				if op == "w" then return true, arg.val end
				return st == r, st
			end,
		}, {
			{ proc = 1, op = "w", arg = { key = -0.0, val = written } :: any, res = nil :: any, callAt = 0, retAt = 1 },
			{ proc = 2, op = "r", arg = { key = 0.0 } :: any, res = 0 :: any, callAt = 2, retAt = 3 },
		})
		sert.eq(res.ok, false)
	end, { runs = 20, seed = 105 })

	prop(
		"INV-SIM-06: Spec.bfsCheck explores zero-argument commands (args == nil) to exact violation depth",
		function(g: sert.Gen)
			local limit = g:int(1, 5)
			sert.throws(function()
				Spec.bfsCheck(
					{
						init = function(): any return { count = 0 } end,
						commands = {
							inc = {
								next = function(s: any)
									s.count += 1
								end,
							},
						},
						invariants = {
							bounded = function(s: any) return s.count < limit end,
						},
					} :: Spec.Spec<any, any>,
					{ maxStates = 64, maxDepth = limit + 2 }
				)
			end, `depth {limit}`)
		end,
		{ runs = 15, seed = 106 }
	)

	prop(
		"BUG-40: Linearize.recorder:wrap finishes entries on throw and records multi-return extraRes",
		function(g: sert.Gen)
			local rec = Linearize.recorder()
			local nOps = g:int(2, 8)
			for i = 1, nOps do
				if g:bool() then
					local a, b, c = g:int(1, 50), g:int(1, 50), g:int(1, 50)
					local r1, r2, r3 = rec:wrap(i, "multi", i, function() return a, b, c end)
					sert.eq(r1, a)
					sert.eq(r2, b)
					sert.eq(r3, c)
				else
					local tag = `err_{i}_{g:int(1, 99)}`
					sert.throws(function()
						rec:wrap(i, "fail", i, function() error(tag, 0) end)
					end, tag)
				end
			end
			local ops = rec:operations()
			sert.eq(#ops, nOps)
			for _, op in ops do
				sert.ok(op.callAt <= op.retAt)
				if op.op == "multi" then
					sert.ok(op.extraRes ~= nil and #(op.extraRes :: { any }) == 2)
				else
					sert.ok(type(op.err) == "string")
				end
			end
		end,
		{ runs = 20, seed = 140 }
	)
end)

-- 2. Sim World, Fabric, VOPR & Explore Regressions (`INV-SIM-07..16`, `BUG-34`, `BUG-37..39`) ------------------------

describe("Slice C Regressions: Sim World, Fabric & Explore", function()
	prop("INV-SIM-07: world:hold blocks Fabric.serverCall until gate:release()", function(g: sert.Gen)
		local val = g:int(1, 10000)
		local w = Sim.new()
		local s = w:server()
		local ds = s.DataStoreService:GetDataStore("HoldDS")
		local gate = w:hold("DataStore", "SetAsync")
		local done = false
		s:spawn(function()
			ds:SetAsync("k", val)
			done = true
		end)
		w:run(0.1)
		sert.eq(done, false)
		sert.eq(gate.calls, 1)
		gate:release()
		w:run(0.1)
		sert.eq(done, true)
		sert.eq(ds:GetAsync("k"), val)
	end, { runs = 15, seed = 107 })

	prop(
		"INV-SIM-08: Reliable RemoteEvent preserves strict FIFO ordering at remoteReorderRate = 0",
		function(g: sert.Gen)
			local seed = g:int(1, 10000)
			local count = g:int(4, 18)
			local maxLat = g:int(1, 5) * 0.05
			local w = Sim.new({
				mode = "random",
				seed = seed,
				faults = { remoteReorderRate = 0, remoteLatencyRange = { 0, maxLat } },
			})
			local s = w:server()
			local c = s:client(1)
			local ev = s.remotes:event("FifoEv")
			local got: { number } = {}
			ev.OnServerEvent:Connect(function(_p: any, v: number) table.insert(got, v) end)
			local cev = c.remotes:event("FifoEv")
			for i = 1, count do
				cev:FireServer(i)
			end
			w:converge()
			sert.eq(#got, count)
			for i = 1, count do
				sert.eq(got[i], i)
			end
		end,
		{ runs = 20, seed = 108 }
	)

	prop(
		"INV-SIM-09: RemoteFunction snapshots return tables immediately before reply transit delay",
		function(g: sert.Gen)
			local beforeVal = g:int(1, 500)
			local afterVal = beforeVal + g:int(1, 500)
			local lat = g:int(1, 4) * 0.05
			local w = Sim.new({ latency = { remotes = lat } })
			local s = w:server()
			local c = s:client(1)
			local shared = { v = beforeVal }
			s.remotes:func("Snap").OnServerInvoke = function()
				w.scheduler:after(lat * 0.5, nil, function() shared.v = afterVal end)
				return shared
			end
			local received: any = nil
			c:spawn(function() received = c.remotes:func("Snap"):InvokeServer() end)
			w:converge()
			sert.ok(received ~= nil)
			sert.eq(received.v, beforeVal)
			sert.eq(shared.v, afterVal)
		end,
		{ runs = 15, seed = 109 }
	)

	prop("INV-SIM-10: RaycastParams/OverlapParams strip ServerStorage instances across remotes", function(g: sert.Gen)
		local useOverlap = g:bool()
		local w = Sim.new()
		local s = w:server()
		local sEnv = s:env()
		local c = s:client(1)
		local cEnv = c:env()
		local secret = sEnv.Instance.new("Part")
		secret.Name = "SecretPart"
		secret.Parent = sEnv:getService("ServerStorage")
		local pub = sEnv.Instance.new("Part")
		pub.Name = "PublicPart"
		pub.Parent = sEnv.workspace
		local re = sEnv.Instance.new("RemoteEvent")
		re.Name = "ParamEv"
		re.Parent = sEnv:getService("ReplicatedStorage")
		w:run(0.05)

		local cliRe = cEnv:getService("ReplicatedStorage"):FindFirstChild("ParamEv")
		local got: any = nil
		cliRe.OnClientEvent:Connect(function(p: any) got = p end)
		local params = if useOverlap then sEnv.OverlapParams.new() else sEnv.RaycastParams.new()
		params.FilterDescendantsInstances = { secret, pub }
		re:FireClient(c.player, params)
		w:converge()
		sert.ok(got ~= nil)
		sert.eq(#got.FilterDescendantsInstances, 1)
		sert.ne(got.FilterDescendantsInstances[1], pub)
		sert.eq(got.FilterDescendantsInstances[1].Name, "PublicPart")
	end, { runs = 12, seed = 110 })

	prop(
		"INV-SIM-11: PlayerRemoving observes intact Player children and same-tick join+leave never crashes",
		function(g: sert.Gen)
			local uid1, uid2, coins = g:int(1, 5000), g:int(5001, 9999), g:int(10, 9999)
			local w = Sim.new()
			local s = w:server()
			local sEnv = s:env()
			local seenParent: any, seenCoins: any = nil, nil
			sEnv:getService("Players").PlayerRemoving:Connect(function(p: any)
				if p.UserId == uid1 then
					seenParent = p.Parent
					local ls = p:FindFirstChild("leaderstats")
					seenCoins = if ls and ls:FindFirstChild("Coins") then ls.Coins.Value else nil
				end
			end)
			local c1 = s:client(uid1)
			w:run(0.05)
			local ls = sEnv.Instance.new("Folder")
			ls.Name = "leaderstats"
			ls.Parent = c1.player
			local cv = sEnv.Instance.new("IntValue")
			cv.Name = "Coins"
			cv.Value = coins
			cv.Parent = ls
			c1:disconnect()
			w:run(0.05)
			sert.eq(seenParent, sEnv:getService("Players"))
			sert.eq(seenCoins, coins)

			-- Same-tick join + immediate disconnect before deferred signals drain.
			local c2 = s:client(uid2)
			c2:disconnect()
			w:run(0.05)
			w:assertNoErrors("same-tick join+leave")
		end,
		{ runs = 15, seed = 111 }
	)

	prop(
		"INV-SIM-12: world:converge({ seconds }) never claims convergence while pending work remains",
		function(g: sert.Gen)
			local writeLat = g:int(2, 6)
			local w = Sim.new({ latency = { DataStore = writeLat } })
			local s = w:server()
			s:spawn(function() s.DataStoreService:GetDataStore("Slow"):SetAsync("k", 1) end)
			w:run(0.01)
			sert.eq(w:converge({ seconds = 0.05, soft = true }), false)
			sert.eq(w:converge({ timeout = writeLat + 2, soft = true }), true)
		end,
		{ runs = 10, seed = 112 }
	)

	prop("INV-SIM-13 & BUG-39: VOPR checks invariants post-crash and isolates cand.args(state)", function(g: sert.Gen)
		local initN = g:int(1, 50)
		-- BUG-39: mutating `state` inside `cand.args(state)` must not corrupt model state.
		Sim.check(
			{
				init = function(): any return { n = initN } end,
				commands = {
					check = {
						args = function(st: any)
							st.n = -9999
							return { 1 }
						end,
						next = function(st: any) sert.eq(st.n, initN) end,
					},
				},
				invariants = { intact = function(st: any) return st.n == initN end },
			} :: Spec.Spec<any, any>,
			{ bfs = false, vopr = true, runs = 4, steps = 3, seed = g:int(1, 999) }
		)

		-- INV-SIM-13: final-step spontaneous crash invariant violation is caught even with converge = false.
		sert.throws(function()
			Sim.check({
				init = function() return {} end,
				setup = function(w: any) return { server = w:server() } end,
				commands = { noop = { next = function() end } },
				invariants = { alive = function(_st: any, sut: any) return sut.server.alive end },
				converge = false :: boolean,
				world = { faults = { crash = 1.0 }, autoRestart = false },
			}, { bfs = false, vopr = true, runs = 2, steps = 1, seed = g:int(1, 999) })
		end)
	end, { runs = 8, seed = 113 })

	test(
		"INV-SIM-14, INV-SIM-15 & BUG-34: Sim.explore catches remoteErrors, tracks client topology, and records assertions",
		function()
			-- INV-SIM-14
			sert.throws(function()
				Sim.explore({ maxRuns = 4, seed = 1 }, function(w: any)
					local s = w:server({ skew = 0 })
					local c = s:client(1, { skew = 0 })
					s.remotes:event("CrashEv").OnServerEvent:Connect(function() error("BOOM_REMOTE") end)
					c.remotes:event("CrashEv"):FireServer()
					w:run(0.1)
				end)
			end, "BOOM_REMOTE")

			-- INV-SIM-15
			sert.throws(function()
				Sim.explore(
					{ stateHash = "backing" :: "backing", maxRuns = 10, seed = 1, capMutant = false },
					function(w: any)
						local s = w:server({ skew = 0 })
						local c1 = w.scheduler:choose(2, "c1")
						if c1 == 1 then s:client(101, { skew = 0 }) end
						w.scheduler:drain()
						local c2 = w.scheduler:choose(2, "c2")
						if #s.clients == 0 and c2 == 2 then error("NO_CLIENT_BUG") end
					end
				)
			end, "NO_CLIENT_BUG")

			-- BUG-34: Sim entry points pass strictAssertions with zero zeroAssertionTests.
			local iso = runIsolated(function()
				sert.test("bfs only", function()
					Sim.check(
						{
							init = function(): any return { n = 0 } end,
							commands = {
								inc = {
									pre = function(s: any) return s.n < 2 end,
									next = function(s: any)
										s.n += 1
									end,
								},
							},
							invariants = { ok = function(s: any) return s.n <= 2 end },
						} :: Spec.Spec<any, any>,
						{ bfs = true, vopr = false }
					)
				end)
				sert.test("verifyTrace only", function()
					Sim.verifyTrace({
						init = function() return { n = 0 } end,
						commands = { inc = {
							next = function(s: any)
								s.n += 1
							end,
						} },
					}, { { command = "inc", arg = nil } })
				end)
				sert.test("explore only", function()
					Sim.explore({ maxRuns = 2 }, function(w: any) w:server({ skew = 0 }) end)
				end)
			end, { strictAssertions = true })
			sert.eq(iso.failed, 0)
			sert.eq(#iso.zeroAssertionTests, 0)
		end
	)

	prop("INV-SIM-16 & BUG-41: World:server slot ownership on empty and duplicate slots", function(g: sert.Gen)
		local slot = g:int(1, 5)
		local w = Sim.new()
		local s1 = w:server({ slot = slot })
		sert.eq(w.servers[slot], s1)
		local s2 = w:server({ slot = slot })
		sert.ne(s2.slot, s1.slot)
		local nxt = s2:restart()
		sert.eq(s1.alive, true)
		sert.eq(s2.alive, false)
		sert.eq(nxt.slot, s2.slot)
		sert.eq(w.servers[s2.slot], nxt)
	end, { runs = 15, seed = 116 })

	prop(
		"BUG-37: DataStore after-fault invalidates local server cache and aborted UpdateAsync preserves cache",
		function(g: sert.Gen)
			local v1, v2 = g:int(1, 500), g:int(501, 1000)
			local w = Sim.new()
			local s = w:server()
			local ds = s.DataStoreService:GetDataStore("CacheDS")
			ds:SetAsync("k", v1)
			sert.eq(ds:GetAsync("k"), v1)

			-- Aborted UpdateAsync (returns nil) must keep cached v1 intact.
			ds:UpdateAsync("k", function() return nil end)
			sert.eq(ds:GetAsync("k"), v1)

			-- After-fault commits v2 to backing store and must invalidate local read cache.
			w:fail("DataStore", "SetAsync", "after", "lost ack")
			sert.throws(function() ds:SetAsync("k", v2) end, "lost ack")
			sert.eq(ds:GetAsync("k"), v2)
		end,
		{ runs = 15, seed = 137 }
	)

	prop(
		"BUG-38: Same-name reliable/unreliable remotes are isolated, late RPC wakes, and disconnect keeps pendingRemotes == 0",
		function(g: sert.Gen)
			local payload = g:int(1, 999)
			local w = Sim.new({ latency = { remotes = 0.05 } })
			local s = w:server()
			local cA, cB = s:client(1), s:client(2)
			local rGot, uGot = 0, 0
			s.remotes:event("Same").OnServerEvent:Connect(function()
				rGot += 1
			end)
			s.remotes:unreliable("Same").OnServerEvent:Connect(function()
				uGot += 1
			end)
			cA.remotes:event("Same"):FireServer(payload)
			w:converge()
			sert.eq(rGot, 1)
			sert.eq(uGot, 0)

			-- Late OnServerInvoke binding + disconnecting cA aborts InvokeClient(cA) & parked serverWaiter cleanly without disturbing cB.
			local aFailed: boolean = false
			local bVal: any = nil
			cA:spawn(function()
				pcall(function() cA.remotes:func("LateRpc"):InvokeServer(1) end)
			end)
			s:spawn(function()
				local ok = pcall(function() s.remotes:func("LateCliRpc"):InvokeClient(cA.player, 1) end)
				aFailed = not ok
			end)
			cB:spawn(function() bVal = cB.remotes:func("LateRpc"):InvokeServer(payload) end)
			w:run(0.06)
			cA:disconnect()
			s.remotes:func("LateRpc").OnServerInvoke = function(_p: any, x: number) return x * 2 end
			w:converge()
			sert.eq(aFailed, true)
			sert.eq(bVal, payload * 2)
			sert.eq(w.pendingRemotes, 0)
		end,
		{ runs = 12, seed = 138 }
	)
end)

-- 3. Env, Replication, RunService & Session P1 A6 Regressions (`INV-ENV-01..03`, `BUG-31`, `BUG-32`, `A6`) -----------

describe("Slice C Regressions: Env & Replication", function()
	prop(
		"INV-ENV-01 & INV-ENV-02: ServerStorage reparent unpairs mirrors and never hijacks client-local instances",
		function(g: sert.Gen)
			local attrVal = g:int(1, 999)
			local w = Sim.new()
			local s = w:server()
			local sEnv = s:env()
			local c = s:client(1)
			local cEnv = c:env()
			local p = sEnv.Instance.new("Part")
			p.Name = "Shared"
			p.Parent = sEnv:getService("ReplicatedStorage")
			local re = sEnv.Instance.new("RemoteEvent")
			re.Name = "Ping"
			re.Parent = sEnv:getService("ReplicatedStorage")
			w:run(0.05)

			local cliPart = cEnv:getService("ReplicatedStorage"):FindFirstChild("Shared")
			local cliRe = cEnv:getService("ReplicatedStorage"):FindFirstChild("Ping")
			p.Parent = sEnv:getService("ServerStorage")
			local gotCli: any = "UNSET"
			local gotSrv: any = "UNSET"
			cliRe.OnClientEvent:Connect(function(v: any) gotCli = v end)
			re.OnServerEvent:Connect(function(_pl: any, v: any) gotSrv = v end)
			re:FireClient(c.player, p)
			cliRe:FireServer(cliPart)
			w:converge()
			sert.eq(gotCli, nil)
			sert.eq(gotSrv, nil)

			-- INV-ENV-02: client-local Part with same Name/ClassName is never hijacked or wiped.
			local localPart = cEnv.Instance.new("Part")
			localPart.Name = "Same"
			localPart:SetAttribute("localTag", attrVal)
			localPart.Parent = cEnv.workspace
			local srvPart = sEnv.Instance.new("Part")
			srvPart.Name = "Same"
			srvPart.Parent = sEnv.workspace
			w:run(0.05)
			local matches = 0
			for _, ch in cEnv.workspace:GetChildren() do
				if ch.Name == "Same" then
					matches += 1
				end
			end
			sert.eq(matches, 2)
			sert.eq(localPart:GetAttribute("localTag"), attrVal)
		end,
		{ runs = 12, seed = 201 }
	)

	prop(
		"INV-ENV-03: env:input():click(guiInstance) respects ClipsDescendants for clipped vs visible buttons",
		function(g: sert.Gen)
			local clipW, clipH = g:int(60, 120), g:int(60, 120)
			local e = Env.new({ isClient = true, isServer = false })
			local sg = e.Instance.new("ScreenGui")
			sg.Parent = e.playerGui
			local clip = e.Instance.new("Frame")
			clip.Size = e.UDim2.fromOffset(clipW, clipH)
			clip.ClipsDescendants = true
			clip.Parent = sg

			local hiddenBtn = e.Instance.new("TextButton")
			hiddenBtn.Position = e.UDim2.fromOffset(clipW + g:int(20, 100), 10)
			hiddenBtn.Size = e.UDim2.fromOffset(40, 30)
			hiddenBtn.Parent = clip
			local hiddenClicks = 0
			hiddenBtn.Activated:Connect(function()
				hiddenClicks += 1
			end)
			e:input():click(hiddenBtn)
			e:flush()
			sert.eq(hiddenClicks, 0)

			local visBtn = e.Instance.new("TextButton")
			visBtn.Position = e.UDim2.fromOffset(clipW - 15, 10)
			visBtn.Size = e.UDim2.fromOffset(40, 30)
			visBtn.Parent = clip
			local visClicks = 0
			visBtn.Activated:Connect(function()
				visClicks += 1
			end)
			e:input():click(visBtn)
			e:flush()
			sert.eq(visClicks, 1)
			e:destroy()
		end,
		{ runs = 15, seed = 203 }
	)

	prop(
		"BUG-31 & BUG-32: Distinct-folder remotes stay isolated after rename, Unreliable caps 900B, and RunService frame order holds",
		function(g: sert.Gen)
			local e = Env.new({ isClient = true, isServer = true })
			local rs = e:getService("ReplicatedStorage")
			local fA, fB = e.Instance.new("Folder"), e.Instance.new("Folder")
			fA.Name, fB.Name = "FA", "FB"
			fA.Parent, fB.Parent = rs, rs
			local rA, rB = e.Instance.new("RemoteEvent"), e.Instance.new("RemoteEvent")
			rA.Name, rB.Name = "Ping", "Ping"
			rA.Parent, rB.Parent = fA, fB
			fA.Name = `RenamedA_{g:int(1, 99)}`
			local hitA, hitB = 0, 0
			rA.OnServerEvent:Connect(function()
				hitA += 1
			end)
			rB.OnServerEvent:Connect(function()
				hitB += 1
			end)
			rA:FireServer("x")
			e:flush()
			sert.eq(hitA, 1)
			sert.eq(hitB, 0)

			local u = e.Instance.new("UnreliableRemoteEvent")
			u.Name = "Fast"
			u.Parent = rs
			local uHits = 0
			u.OnServerEvent:Connect(function()
				uHits += 1
			end)
			u:FireServer(string.rep("x", g:int(950, 1200)))
			e:flush()
			sert.eq(uHits, 0)
			u:FireServer("ok")
			e:flush()
			sert.eq(uHits, 1)

			-- BUG-32: Exact RunService lifecycle order.
			local order: { string } = {}
			local runSvc = e:getService("RunService")
			for _, evName in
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
				runSvc[evName]:Connect(function() table.insert(order, evName) end)
			end
			e:step(g:int(1, 4) / 120)
			sert.eq(order, {
				"PreRender",
				"RenderStepped",
				"PreAnimation",
				"PreSimulation",
				"Stepped",
				"PostSimulation",
				"Heartbeat",
			})
			e:destroy()
		end,
		{ runs = 12, seed = 231 }
	)

	prop(
		"Session P1 A6: env:require resolves @game/ paths, env:mockModule overrides values/factories, and sert.env.datatypes is populated",
		function(g: sert.Gen)
			local v1, v2 = g:int(1, 500), g:int(501, 1000)
			sert.ok(Env.datatypes.Vector3 ~= nil and Env.datatypes.CFrame ~= nil and Env.datatypes.Enum ~= nil)
			local e = Env.new()
			e:mockModule("@game/ReplicatedStorage/Sub/Cfg", { val = v1 })
			sert.eq(e:require("@game/ReplicatedStorage/Sub/Cfg").val, v1)
			local loads = 0
			e:mockModule("ReplicatedStorage/Sub/Cfg", function()
				loads += 1
				return { val = v2 }
			end)
			sert.eq(e:require("@game/ReplicatedStorage/Sub/Cfg").val, v2)
			sert.eq(e:require("ReplicatedStorage/Sub/Cfg").val, v2)
			sert.eq(loads, 1)
			e:destroy()
		end,
		{ runs = 12, seed = 206 }
	)
end)

-- 4. Roblox Layout, Flicker, Runner, Fuzz & Sweep Regressions (`INV-RBX-01..09`, `A5`) -------------------------------

describe("Slice C Regressions: Roblox Layout, Flicker, Runner, Fuzz & Sweep", function()
	prop(
		"INV-RBX-01..03: Layout checks 0x0 anchor subtrees, rejects NaN, and keeps within() monotonic under clipping",
		function(g: sert.Gen)
			local e = Env.new({ isClient = true, isServer = false, viewport = Env.Vector2.new(800, 600) })
			local sg = e.Instance.new("ScreenGui")
			sg.Parent = e.playerGui

			-- INV-RBX-01: offscreen child under 0x0 non-clipping anchor Frame is caught.
			local anchor = e.Instance.new("Frame")
			anchor.Size = e.UDim2.fromOffset(0, 0)
			anchor.ClipsDescendants = false
			anchor.Parent = sg
			local off = e.Instance.new("Frame")
			off.Position = e.UDim2.fromOffset(g:int(900, 5000), 10)
			off.Size = e.UDim2.fromOffset(100, 50)
			off.Parent = anchor
			sert.throws(function() Layout.fitsViewport(sg :: any) end, "fitsViewport failed")
			anchor:Destroy()

			-- INV-RBX-02: NaN coordinates/sizes fail all 5 Layout predicates.
			local nan = 0 / 0
			local bad = e.Instance.new("TextButton")
			bad.Parent = sg
			e:setAbsolute(bad, e.Vector2.new(nan, nan), e.Vector2.new(nan, nan))
			sert.eq(Layout.geometry.visible(bad :: any), false)
			sert.throws(function() Layout.fitsViewport(sg :: any) end)
			sert.throws(function() Layout.within(bad :: any, sg :: any) end)
			sert.throws(function() Layout.minTouchTarget(sg :: any) end)
			local good = e.Instance.new("TextButton")
			good.Size = e.UDim2.fromOffset(50, 50)
			good.Parent = sg
			sert.throws(function() Layout.aligned({ good :: any, bad :: any }, "left") end)
			bad:Destroy()
			good:Destroy()

			-- INV-RBX-03: Layout.within stays passing when child moves from 1px visible to 100% clipped inside ClipsDescendants.
			local clipW = g:int(60, 120)
			local outer = e.Instance.new("Frame")
			outer.Size = e.UDim2.fromOffset(clipW + 80, 150)
			outer.Parent = sg
			local clip = e.Instance.new("Frame")
			clip.Size = e.UDim2.fromOffset(clipW, 100)
			clip.ClipsDescendants = true
			clip.Parent = outer
			local child = e.Instance.new("Frame")
			child.Size = e.UDim2.fromOffset(50, 40)
			child.Position = e.UDim2.fromOffset(clipW - 1, 10)
			child.Parent = clip
			Layout.within(child :: any, outer :: any)
			child.Position = e.UDim2.fromOffset(clipW + g:int(0, 50), 10)
			Layout.within(child :: any, outer :: any)
			e:destroy()
		end,
		{ runs = 12, seed = 301 }
	)

	prop(
		"INV-RBX-04 & INV-RBX-05: Flicker catches creeping drift and permanently vanished elements",
		function(g: sert.Gen)
			local speed = g:int(1, 9) * 0.1
			local e = Env.new({ isClient = true, isServer = false })
			local sg = e.Instance.new("ScreenGui")
			sg.Parent = e.playerGui
			local f = e.Instance.new("Frame")
			f.Parent = sg
			local x = 0
			e:setAbsolute(f, e.Vector2.new(80, 40), e.Vector2.new(x, 10))
			local res = Flicker.record(f :: any, {
				maxFrames = 15,
				stableFrames = 4,
				tolerance = 1,
				step = function()
					x += speed
					e:setAbsolute(f, e.Vector2.new(80, 40), e.Vector2.new(x, 10))
				end,
			})
			sert.eq(res.ok, false)
			sert.eq(res.problem, "never-settled")

			local vanished = Flicker.judge({
				label = "Vanished",
				frames = 3,
				tolerance = 1,
				samples = {
					{ frame = 0, visible = true, rect = { x = 10, y = 10, w = 80, h = 40 } },
					{ frame = 1, visible = false, rect = nil },
					{ frame = 2, visible = false, rect = nil },
					{ frame = 3, visible = false, rect = nil },
				},
			})
			sert.eq(vanished.ok, false)
			e:destroy()
		end,
		{ runs = 12, seed = 304 }
	)

	prop(
		"INV-RBX-06, INV-RBX-07, INV-RBX-08, INV-RBX-09 & Session P0 A5: Runner, fuzzRemote, matrix, and sweep invariants",
		function(g: sert.Gen)
			local e = Env.new()
			local modeTag = `mode_{g:int(1, 999)}`

			-- INV-RBX-06: Runner.edit honors non-empty dictionary Request tables.
			local mod = e.Instance.new("ModuleScript")
			mod.Name = "EditReq.spec"
			mod.Parent = e:getService("ServerScriptService")
			rawset(mod, "_factory", function()
				return function(ctx: any)
					ctx.sert.test("portable test", function() ctx.sert.eq(mod.Name, "EditReq.spec") end)
				end
			end)
			local vEdit = captureRunner(function()
				return Runner.edit(
					{ env = e, sert = function() return sert end },
					{ mode = modeTag, list = true, filter = "NONE_MATCH" }
				)
			end)
			sert.eq(vEdit.mode, modeTag)
			sert.eq(vEdit.listed, true)
			sert.eq(vEdit.counts.passed, 0)

			-- Session P0 A5: 0-test portable-only run explains allTargets = false, and LogService MessageError fails unless opted out.
			local vZero = captureRunner(function()
				return Runner.runOnce({ env = e, sert = function() return sert end, clients = 0 })
			end)
			sert.eq(vZero.passed, false)
			sert.matches(vZero.reason or "", "allTargets = false")

			local errMod = e.Instance.new("ModuleScript")
			errMod.Name = "LogErr.spec"
			errMod.Parent = e:getService("ServerScriptService")
			rawset(errMod, "_factory", function()
				return function(ctx: any)
					ctx.sert.test.server("emits script error", function()
						e:getService("LogService").MessageOut:Fire("boom script error", e.Enum.MessageType.MessageError)
						ctx.sert.eq(errMod.Name, "LogErr.spec")
					end)
				end
			end)
			local vErr = captureRunner(function()
				return Runner.runOnce({ env = e, sert = function() return sert end, clients = 0 })
			end)
			local vOptOut = captureRunner(function()
				return Runner.runOnce({
					env = e,
					sert = function() return sert end,
					clients = 0,
					failOnScriptErrors = false,
				})
			end)
			sert.eq(vErr.passed, false)
			sert.eq(vOptOut.passed, true)

			-- INV-RBX-07 & INV-RBX-08: fuzzRemote & Layout.matrix preserve activeEnv and yieldDriver.
			sert.eq(Env.active(), e)
			fuzzRemote({ handler = function() end, runs = 25, seed = g:int(1, 999) })
			sert.eq(Env.active(), e)
			Layout.matrix(function(c: any, _p: any, sc: any)
				local f = sc.Instance.new("Frame")
				f.Size = sc.UDim2.fromOffset(10, 10)
				f.Parent = c
				return f
			end, { presets = { "Phone" } })
			sert.eq(Env.active(), e)
			sert.ok(registry.getYieldDriver() ~= nil)

			-- INV-RBX-09: sweep.restore destroys nested chains strictly bottom-up LIFO with exact count in Deferred mode.
			local depth = g:int(2, 5)
			local snap = sweep.snapshot({ gameRoot = e.game })
			local order: { number } = {}
			local parent: any = e.workspace
			for i = 1, depth do
				local node = e.Instance.new("Folder")
				node.Name = `N{i}`
				node.Destroying:Connect(function() table.insert(order, i) end)
				node.Parent = parent
				parent = node
			end
			local destroyed = sweep.restore(snap)
			e:flush()
			sert.eq(destroyed, depth)
			sert.eq(#order, depth)
			for i = 1, depth do
				sert.eq(order[i], depth - i + 1)
			end
			e:destroy()
		end,
		{ runs = 10, seed = 306 }
	)

	test("F08: destroying replicated server subtrees clears client ref holders and destroys client mirrors", function()
		local w = Sim.new({ faults = "none" })
		local srv = w:server({ name = "S1" })
		local srvEnv = srv:env()
		local cli = srv:client(1)
		local cliEnv = cli:env()
		local srvRS, cliRS = srvEnv.ReplicatedStorage, cliEnv.ReplicatedStorage

		local folder = srvEnv.Instance.new("Folder")
		folder.Name = "TargetRoot"
		local child = srvEnv.Instance.new("Part")
		child.Name = "TargetChild"
		child.Parent = folder
		folder.Parent = srvRS

		local holderChild = srvEnv.Instance.new("ObjectValue")
		holderChild.Name = "SurvivingHolderChild"
		holderChild.Value = child
		holderChild.Parent = srvRS

		local holderRoot = srvEnv.Instance.new("ObjectValue")
		holderRoot.Name = "SurvivingHolderRoot"
		holderRoot.Value = folder
		holderRoot.Parent = srvRS

		local cliFolder: any = cliRS:FindFirstChild("TargetRoot")
		local cliChild: any = if cliFolder ~= nil then cliFolder:FindFirstChild("TargetChild") else nil
		local cliHolderChild: any = cliRS:FindFirstChild("SurvivingHolderChild")
		local cliHolderRoot: any = cliRS:FindFirstChild("SurvivingHolderRoot")
		sert.ok(cliFolder ~= nil and cliChild ~= nil and cliHolderChild ~= nil and cliHolderRoot ~= nil)
		sert.eq(cliHolderChild.Value, cliChild)
		sert.eq(cliHolderRoot.Value, cliFolder)

		local destroyedEvents: { string } = {}
		cliFolder.Destroying:Connect(function() table.insert(destroyedEvents, "root") end)
		cliChild.Destroying:Connect(function() table.insert(destroyedEvents, "child") end)

		folder:Destroy()

		sert.eq(#destroyedEvents, 2)
		sert.ok(table.find(destroyedEvents, "root") ~= nil)
		sert.ok(table.find(destroyedEvents, "child") ~= nil)
		sert.eq(rawget(cliFolder, "_destroyed"), true)
		sert.eq(rawget(cliChild, "_destroyed"), true)
		sert.eq(cliFolder.Parent, nil)
		sert.eq(cliChild.Parent, nil)
		sert.eq(cliEnv._mirrorOf[folder], nil)
		sert.eq(cliEnv._mirrorOf[child], nil)
		sert.eq(cliHolderChild.Value, nil)
		sert.eq(cliHolderRoot.Value, nil)
	end)

	test("F09: Sim.vopr replays hex v1/v2 corpus tokens, numeric seed strings, and legacy comma tokens", function()
		local seenDraws: { number } = {}
		local failOnVal = 16
		local spec = {
			name = "ReplayFormats",
			init = function() return { n = 0 } end,
			commands = {
				step = {
					gen = function(_s: any, g: any)
						local v = g:int(0, 255)
						table.insert(seenDraws, v)
						return v
					end,
					next = function(s: { n: number }, arg: number)
						s.n = arg
						return s
					end,
				},
			},
			invariants = {
				noFail = function(s: { n: number })
					if s.n == failOnVal then error("hit failOnVal", 0) end
					return true
				end,
			},
		}

		-- 1) Hex v1 token with all-digit hex body (`00000010` = hex 16, NOT decimal 10):
		--    tape = { 1, 16 } -> steps draw = 1, gen draw = 16 -> triggers invariant failure!
		local v1Hex = corpus.encode(77, 40, { 1, 16 })
		sert.matches(v1Hex, "^v1:77:40:%d+$")
		table.clear(seenDraws)
		local rV1 = runIsolated(
			function() Sim.vopr("v1 hex replay", spec, { steps = 1, minSteps = 1, faults = "none", replay = v1Hex }) end
		)
		sert.eq(rV1.failed, 1)
		sert.eq(seenDraws[1], 16)

		-- 2) Hex v2 token (>u32 entry triggers v2 encoding):
		local v2Hex = corpus.encode(77, 40, { 1, 0x100000010 })
		sert.matches(v2Hex, "^v2:77:40:")
		local rV2 = runIsolated(
			function() Sim.vopr("v2 hex replay", spec, { steps = 1, minSteps = 1, faults = "none", replay = v2Hex }) end
		)
		sert.eq(rV2.passed + rV2.failed, 1)
		sert.eq(string.find(rV2.failures[1] or "", "malformed replay token", 1, true), nil)

		-- 3) Numeric seed string replays deterministically without malformed-token error:
		local passSpec = {
			name = "SeedReplay",
			init = function() return { n = 0 } end,
			commands = {
				inc = {
					args = { 1 },
					next = function(s: { n: number }, d: number)
						s.n += d
						return s
					end,
				},
			},
		}
		local rSeedStr = runIsolated(
			function()
				Sim.vopr(
					"numeric seed string",
					passSpec,
					{ steps = 3, minSteps = 3, faults = "none", replay = "12345" }
				)
			end
		)
		sert.eq(rSeedStr.passed, 1)
		sert.eq(rSeedStr.failed, 0)

		-- 4) Legacy comma-separated token round-trips:
		table.clear(seenDraws)
		local rLegacy = runIsolated(
			function()
				Sim.vopr(
					"legacy comma replay",
					spec,
					{ steps = 1, minSteps = 1, faults = "none", replay = "v1:77:40:1,16" }
				)
			end
		)
		sert.eq(rLegacy.failed, 1)
		sert.eq(seenDraws[1], 16)

		-- 5) Malformed token still raises malformed replay token error:
		local rBad = runIsolated(
			function()
				Sim.vopr("malformed replay", passSpec, { steps = 1, faults = "none", replay = "v1:77:40:not_valid" })
			end
		)
		sert.eq(rBad.failed, 1)
		sert.matches(rBad.failures[1] or "", "malformed replay token")
	end)

	test("F10: MemoryStore queue wake timers only arm with active waiters and cancel on idle/remove", function()
		local w = Sim.new({ faults = "none" })
		local s1, s2 = w:server({ name = "S1" }), w:server({ name = "S2" })
		local q1 = s1.MemoryStoreService:GetQueue("jobs", 30)
		local q2 = s2.MemoryStoreService:GetQueue("jobs", 30)

		-- Idle ReadAsync with no waiters must NOT leave a 30s wake timer that stalls converge().
		q1:AddAsync("job1", 60)
		local items1, rId1 = q1:ReadAsync(1, false, 0)
		sert.eq(#items1, 1)
		sert.ok(rId1 ~= nil)
		sert.eq(w.backing.queueWakeTimers["jobs"], nil)
		local tBefore = w:now()
		w:converge()
		sert.ok(w:now() - tBefore < 1)

		-- Parking a waiter while an item is invisible arms a single wake timer; RemoveAsync cancels it.
		local waiter1Done = false
		s2:spawn(function()
			local got = q2:ReadAsync(1, false, 1)
			waiter1Done = #got == 0
		end)
		w:advance(0.1)
		sert.ok(w.backing.queueWakeTimers["jobs"] ~= nil)
		q1:RemoveAsync(rId1 :: string)
		sert.eq(w.backing.queueWakeTimers["jobs"], nil)
		w:advance(1.5)
		sert.eq(waiter1Done, true)

		-- When last waiter exits via timeout, wake timer for another invisible item is cancelled.
		q1:AddAsync("job2", 60)
		local _, rId2 = q1:ReadAsync(1, false, 0)
		sert.ok(rId2 ~= nil)
		local waiter2Done = false
		s2:spawn(function()
			local got = q2:ReadAsync(1, false, 2)
			waiter2Done = #got == 0
		end)
		w:advance(0.1)
		sert.ok(w.backing.queueWakeTimers["jobs"] ~= nil)
		w:advance(3)
		sert.eq(waiter2Done, true)
		sert.eq(w.backing.queueWakeTimers["jobs"], nil)
		local tAfterExit = w:now()
		w:converge()
		sert.ok(w:now() - tAfterExit < 1)
		q1:RemoveAsync(rId2 :: string)

		-- Active waiter still wakes promptly when invisibility timeout expires.
		local qFast1 = s1.MemoryStoreService:GetQueue("fast", 2)
		local qFast2 = s2.MemoryStoreService:GetQueue("fast", 2)
		qFast1:AddAsync("job3", 60)
		local items3, rId3 = qFast1:ReadAsync(1, false, 0)
		sert.eq(items3[1], "job3")
		sert.ok(rId3 ~= nil)
		local received: any = nil
		s2:spawn(function()
			local got = qFast2:ReadAsync(1, false, 10)
			received = got[1]
		end)
		w:advance(0.5)
		sert.eq(received, nil)
		sert.ok(w.backing.queueWakeTimers["fast"] ~= nil)
		w:advance(2.0)
		sert.eq(received, "job3")
		sert.eq(w.backing.queueWakeTimers["fast"], nil)
	end)

	test("F12: VOPR treats commands with empty dynamic or static args as disabled", function()
		local dispatched: { [string]: number } = { dyn = 0, stat = 0, ok = 0 }
		local spec = {
			name = "EmptyArgsDisabled",
			init = function() return { count = 0 } end,
			commands = {
				emptyDyn = {
					weight = 10,
					args = function(_s: { count: number }) return {} end,
					next = function(s: { count: number }, arg: any)
						dispatched.dyn += 1
						error(`emptyDyn should never dispatch (got {tostring(arg)})`, 0)
						return s
					end,
				},
				emptyStatic = {
					weight = 10,
					args = {},
					next = function(s: { count: number }, arg: any)
						dispatched.stat += 1
						error(`emptyStatic should never dispatch (got {tostring(arg)})`, 0)
						return s
					end,
				},
				inc = {
					weight = 1,
					args = { 1 },
					next = function(s: { count: number }, d: number)
						dispatched.ok += 1
						s.count += d
						return s
					end,
				},
			},
		}
		local res = runIsolated(
			function()
				Sim.vopr("empty args skipped", spec, { runs = 8, steps = 10, minSteps = 5, seed = 42, faults = "none" })
			end
		)
		sert.eq(res.passed, 1)
		sert.eq(res.failed, 0)
		sert.eq(dispatched.dyn, 0)
		sert.eq(dispatched.stat, 0)
		sert.ok(dispatched.ok > 0)
	end)

	test("F22: Runner preserves warm-reloaded ModuleScript clones and child fixtures through test execution", function()
		local e = Env.new()
		local sss = e:getService("ServerScriptService")
		local mod = e.Instance.new("ModuleScript")
		mod.Name = "WarmCloneFixture.spec"
		local fixture = e.Instance.new("StringValue")
		fixture.Name = "Fixture"
		fixture.Value = "intact"
		fixture.Parent = mod
		mod.Parent = sss

		local loadedScripts: { any } = {}
		local sawExportParent, sawTestParent = 0, 0
		rawset(mod, "_factory", function(modEnv: any)
			local selfScript = modEnv.script
			table.insert(loadedScripts, selfScript)
			return function(ctx: any)
				local childAtExport = selfScript:FindFirstChild("Fixture")
				if selfScript.Parent == sss and childAtExport ~= nil and childAtExport.Value == "intact" then
					sawExportParent += 1
				end
				ctx.sert.test.server("clone fixture stays alive during test", function()
					ctx.sert.eq(selfScript.Parent, sss)
					local childAtTest = selfScript:FindFirstChild("Fixture")
					ctx.sert.ok(childAtTest ~= nil)
					ctx.sert.eq(childAtTest.Value, "intact")
					sawTestParent += 1
				end)
			end
		end)

		local v1 = captureRunner(function()
			return Runner.runOnce({ env = e, sert = function() return sert end, clients = 0 })
		end)
		local v2 = captureRunner(function()
			return Runner.runOnce({ env = e, sert = function() return sert end, clients = 0 })
		end)

		sert.eq(v1.passed, true)
		sert.eq(v2.passed, true)
		sert.eq(#loadedScripts, 2)
		sert.eq(loadedScripts[1], mod)
		sert.ok(loadedScripts[2] ~= mod)
		sert.eq(sawExportParent, 2)
		sert.eq(sawTestParent, 2)
		-- Clone is destroyed after runner.run completes, leaving only the original ModuleScript.
		sert.eq(rawget(loadedScripts[2], "_destroyed"), true)
		sert.eq(loadedScripts[2].Parent, nil)
		sert.eq(#sss:GetChildren(), 1)
		e:destroy()
	end)

	test("F23: crashing a server with non-mutating queue waiter does not decrement pendingCloud", function()
		local w = Sim.new({ faults = "none", latency = { DataStore = 0.5 } })
		local s1, s2 = w:server({ name = "S1" }), w:server({ name = "S2" })
		local ds1 = s1.DataStoreService:GetDataStore("Accounts")
		local q2 = s2.MemoryStoreService:GetQueue("work", 30)

		local setDone = false
		s1:spawn(function()
			ds1:SetAsync("k", 99)
			setDone = true
		end)
		s2:spawn(function()
			pcall(function() q2:ReadAsync(1, false, 60) end)
		end)

		w:step(0.05)
		sert.eq(setDone, false)
		sert.eq(w.pendingCloud, 1)

		-- Crashing s2 cancels its non-mutating ReadAsync waiter, leaving s1's in-flight SetAsync counted.
		s2:crash()
		sert.eq(w.pendingCloud, 1)
		sert.eq(w:isQuiescent(), false)

		w:step(1.0)
		sert.eq(setDone, true)
		sert.eq(w.pendingCloud, 0)
		local gotVal: any = nil
		s1:spawn(function() gotVal = ds1:GetAsync("k") end)
		w:step(1.0)
		sert.eq(gotVal, 99)
	end)
end)

return nil

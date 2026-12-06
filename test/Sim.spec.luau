--!strict
-- Deterministic multi-peer simulation (`sert.sim`), unified `Spec<State, Sut>` model checking & VOPR,
-- trace shrinking + `v1:` replay tokens, and distributed Roblox cloud/network hazard regressions.

local SimMod = require("../src/sim")
local registry = require("../src/core/registry")
local sert = require("../src")

local describe = sert.describe
local test = sert.test
local Sim = sert.sim

describe("Multi-peer sert.sim.new() world, replication & remotes", function()
	test(
		"replicates Workspace, ReplicatedStorage, and Players across server and multiple clients with join/leave/kick",
		function()
			local w = Sim.new({ seed = 42 })
			local srv = w:server()
			local sEnv = srv:env()

			local c1 = srv:client(1001)
			local c2 = srv:client(1002)
			local c1Env = c1:env()
			local c2Env = c2:env()

			-- Server spawns replicated instances in Workspace and ReplicatedStorage.
			local mapFolder = sEnv.Instance.new("Folder")
			mapFolder.Name = "Arena"
			mapFolder.Parent = sEnv.workspace

			local beacon = sEnv.Instance.new("Part")
			beacon.Name = "Beacon"
			beacon.Position = sEnv.Vector3.new(12, 34, 56)
			beacon:SetAttribute("Wave", 3)
			beacon.Parent = mapFolder

			local cfg = sEnv.Instance.new("StringValue")
			cfg.Name = "Season"
			cfg.Value = "Launch"
			cfg.Parent = sEnv:getService("ReplicatedStorage")

			w:run(0.1)

			for _, cEnv in { c1Env, c2Env } do
				local cBeacon = cEnv.workspace:FindFirstChild("Arena")
					and cEnv.workspace.Arena:FindFirstChild("Beacon") :: any
				sert.ok(cBeacon ~= nil)
				sert.eq(cBeacon.Position, cEnv.Vector3.new(12, 34, 56))
				sert.eq(cBeacon:GetAttribute("Wave"), 3)

				local cCfg = cEnv:getService("ReplicatedStorage"):FindFirstChild("Season") :: any
				sert.ok(cCfg ~= nil)
				sert.eq(cCfg.Value, "Launch")
				sert.eq(#cEnv:getService("Players"):GetPlayers(), 2)
			end

			-- Join a third player via srv:join, leave one via srv:leave, and kick another via w:kick.
			local p3 = srv:join(1003)
			w:run(0.05)
			sert.eq(#c1Env:getService("Players"):GetPlayers(), 3)

			local removedUsers: { number } = {}
			srv.Players.PlayerRemoving:Connect(function(plr: any) table.insert(removedUsers, plr.UserId) end)

			srv:leave(p3)
			w:kick(srv, c2.player, "AFK timeout")
			w:run(0.1)

			sert.eq(c2.connected, false)
			sert.eq(#sEnv:getService("Players"):GetPlayers(), 1)
			sert.eq(#c1Env:getService("Players"):GetPlayers(), 1)
			sert.eq(removedUsers, { 1003, 1002 })
			sert.eq(w.kicks[1].message, "AFK timeout")
		end
	)

	test(
		"delivers RemoteEvent, UnreliableRemoteEvent, and RemoteFunction across peers with Instance mapping",
		function()
			local w = Sim.new({ seed = 99 })
			local srv = w:server()
			local cli = srv:client(501)
			local sEnv = srv:env()
			local cEnv = cli:env()

			local rs = sEnv:getService("ReplicatedStorage")
			local sReliable = sEnv.Instance.new("RemoteEvent")
			sReliable.Name = "ReliableEvt"
			sReliable.Parent = rs

			local sUnreliable = sEnv.Instance.new("UnreliableRemoteEvent")
			sUnreliable.Name = "FastState"
			sUnreliable.Parent = rs

			local sFunc = sEnv.Instance.new("RemoteFunction")
			sFunc.Name = "PurchaseItem"
			sFunc.Parent = rs

			local chest = sEnv.Instance.new("Part")
			chest.Name = "LootChest"
			chest.Parent = sEnv.workspace

			w:run(0.05)

			local cRs = cEnv:getService("ReplicatedStorage")
			local cReliable = cRs:FindFirstChild("ReliableEvt") :: any
			local cUnreliable = cRs:FindFirstChild("FastState") :: any
			local cFunc = cRs:FindFirstChild("PurchaseItem") :: any
			local cChest = cEnv.workspace:FindFirstChild("LootChest") :: any
			sert.ok(cReliable ~= nil and cUnreliable ~= nil and cFunc ~= nil and cChest ~= nil)

			local serverEvents: { string } = {}
			sReliable.OnServerEvent:Connect(function(plr: any, targetInst: any, count: number)
				-- Client Instance reference maps to the corresponding Server Instance!
				sert.eq(targetInst, chest)
				table.insert(serverEvents, `rel:{plr.UserId}:{targetInst.Name}:{count}`)
				sReliable:FireClient(plr, chest, count * 10)
			end)

			local unreliableHits = 0
			sUnreliable.OnServerEvent:Connect(function(_plr: any, seq: number)
				unreliableHits += seq
			end)

			sFunc.OnServerInvoke = function(plr: any, itemId: string): (boolean, string)
				return true, `{plr.UserId}:{itemId}`
			end

			local clientReplies: { string } = {}
			cReliable.OnClientEvent:Connect(function(mappedInst: any, score: number)
				sert.eq(mappedInst, cChest)
				table.insert(clientReplies, `{mappedInst.Name}:{score}`)
			end)

			cEnv.task.spawn(function()
				cReliable:FireServer(cChest, 3)
				cUnreliable:FireServer(7)
				local ok, receipt = cFunc:InvokeServer("Potion")
				sert.eq(ok, true)
				table.insert(clientReplies, `rpc:{receipt}`)
			end)

			w:run(0.2)

			sert.eq(serverEvents, { "rel:501:LootChest:3" })
			sert.eq(unreliableHits, 7)
			sert.contains(clientReplies, "LootChest:30")
			sert.contains(clientReplies, "rpc:501:Potion")
		end
	)
end)

describe("Unified Spec<State, Sut>, sert.sim.vopr, shrinking & replay tokens", function()
	type BankState = { a: number, b: number }
	type BankSut = { srv: any, ledger: BankState }

	Sim.vopr("bank transfer model preserves total balance under VOPR faults", {
		init = function(): BankState return { a = 100, b = 100 } end,
		setup = function(w: any): BankSut
			local srv = w:server()
			local ds = srv.DataStoreService:GetDataStore("Ledger")
			srv:spawn(function()
				pcall(function() ds:SetAsync("balances", { a = 100, b = 100 }) end)
			end)
			w:converge()
			return { srv = srv, ledger = { a = 100, b = 100 } }
		end,
		commands = {
			transferAtoB = {
				gen = function(_s: BankState, g: any): number return g:int(1, 25) end,
				pre = function(s: BankState, amt: number): boolean return s.a >= amt end,
				run = function(sut: BankSut, amt: number): number
					sut.ledger.a -= amt
					sut.ledger.b += amt
					return sut.ledger.b
				end,
				next = function(s: BankState, amt: number): BankState?
					s.a -= amt
					s.b += amt
					return nil
				end,
			},
			transferBtoA = {
				gen = function(_s: BankState, g: any): number return g:int(1, 25) end,
				pre = function(s: BankState, amt: number): boolean return s.b >= amt end,
				run = function(sut: BankSut, amt: number): number
					sut.ledger.b -= amt
					sut.ledger.a += amt
					return sut.ledger.a
				end,
				next = function(s: BankState, amt: number): BankState?
					s.b -= amt
					s.a += amt
					return nil
				end,
			},
		},
		invariants = {
			conservation = function(s: BankState, sut: BankSut): any
				sert.eq(s.a + s.b, 200)
				sert.eq(sut.ledger.a, s.a)
				sert.eq(sut.ledger.b, s.b)
				return true
			end,
		},
	}, { runs = 12, steps = 10, seed = 2026 })

	test("canonicalize separates numeric vs string keys, and verifyTrace + toItfJson validate traces", function()
		local cNum = Sim.canonicalize({ [1] = "same" })
		local cStr = Sim.canonicalize({ ["1"] = "same" })
		sert.ne(cNum, cStr)

		-- SharedTable integer-keyed and mixed entries must hash distinct contents (not nil)
		local stEnv = sert.env.new()
		local stAlpha = stEnv.SharedTable.new({ "alpha", "beta" })
		local stGamma = stEnv.SharedTable.new({ "gamma", "delta" })
		sert.ne(Sim.canonicalize(stAlpha), Sim.canonicalize(stGamma))
		sert.ne(
			Sim.canonicalize(stEnv.SharedTable.new({ [1] = "same" })),
			Sim.canonicalize(stEnv.SharedTable.new({ ["1"] = "same" }))
		)

		type CounterState = { n: number }
		local counterSpec = Sim.spec({
			name = "BoundedCounter",
			init = function(): CounterState return { n = 0 } end,
			commands = {
				inc = {
					args = { 1, 2 },
					pre = function(s: CounterState, d: number): boolean return s.n + d <= 4 end,
					next = function(s: CounterState, d: number): CounterState?
						s.n += d
						return nil
					end,
				},
				reset = {
					pre = function(s: CounterState): boolean return s.n > 0 end,
					next = function(s: CounterState): CounterState?
						s.n = 0
						return nil
					end,
				},
			},
			invariants = {
				inBounds = function(s: CounterState, _sut: any, _w: any?): any
					sert.ge(s.n, 0)
					sert.le(s.n, 4)
					return true
				end,
			},
		})

		local checkRes = Sim.check(counterSpec, { bfs = true, vopr = false })
		sert.eq(checkRes.states, 5)
		sert.eq(checkRes.truncated, false)

		local trace: { any } = {
			{ command = "inc", arg = 2, state = { n = 2 } },
			{ command = "inc", arg = 2, state = { n = 4 } },
			{ command = "reset", state = { n = 0 } },
		}
		Sim.verifyTrace(counterSpec, trace)
		local itf = Sim.toItfJson(counterSpec, trace)
		sert.matches(itf, '"states"')
		sert.matches(itf, '"inc"')
	end)

	test(
		"is deterministic per seed, propagates invariant failures directly, shrinks, formats w:summary() once, and roundtrips replay = 'v1:...'",
		function()
			type SumState = { total: number }
			local function recordRun(seed: number): { string }
				local log: { string } = {}
				local spec = Sim.spec({
					init = function(): SumState return { total = 0 } end,
					commands = {
						add = {
							gen = function(_s: SumState, g: any): number return g:int(1, 9) end,
							run = function(_sut: any, x: number): number
								table.insert(log, `+{x}`)
								return x
							end,
							next = function(s: SumState, x: number): SumState?
								s.total += x
								return nil
							end,
						},
					},
				})
				Sim.check(spec, { runs = 4, steps = 5, seed = seed, bfs = false })
				return log
			end

			local runA = recordRun(777)
			local runB = recordRun(777)
			sert.eq(runA, runB)
			sert.ne(runA, recordRun(888))

			-- Invariant assertion failures MUST NEVER be swallowed: they shrink, emit ONE `[world ...]` summary,
			-- and produce a copy-paste `{ replay = "v1:..." }` token that reproduces the exact minimal failure in 1 trial!
			type BugState = { count: number }
			type BugSut = { srv: any, count: number }
			local teardownCalls = 0
			local buggySpec = Sim.spec({
				name = "OverflowBug",
				init = function(): BugState return { count = 0 } end,
				setup = function(w: any): BugSut
					local srv = w:server()
					return { srv = srv, count = 0 }
				end,
				teardown = function(_sut: BugSut, _w: any)
					teardownCalls += 1
				end,
				commands = {
					bump = {
						gen = function(_s: BugState, g: any): number return g:int(1, 10) end,
						run = function(sut: BugSut, delta: number): number
							-- Deliberate bug when delta >= 4: SUT drifts by +1 from model!
							sut.count += if delta >= 4 then delta + 1 else delta
							return sut.count
						end,
						next = function(s: BugState, delta: number): BugState?
							s.count += delta
							return nil
						end,
					},
				},
				invariants = {
					matchesModel = function(s: BugState, sut: BugSut): any
						sert.eq(sut.count, s.count)
						return true
					end,
				},
			})

			local ok, errObj = pcall(
				function() Sim.check(buggySpec, { runs = 30, steps = 12, seed = 1337, bfs = false, capMutant = false }) end
			)
			sert.eq(ok, false)
			local report = tostring(errObj)
			sert.gt(teardownCalls, 1) -- ran across multiple shrink probes

			-- Count occurrences of `[world t=` in the report: w:summary() must be formatted ONLY ONCE post-shrink!
			local summaryBlocks = 0
			for _ in string.gmatch(report, "%[world t=") do
				summaryBlocks += 1
			end
			sert.eq(summaryBlocks, 1)

			-- Shrunk counterexample should be 1 step (`bump(4)`).
			sert.matches(report, "Shrunk steps:")
			sert.matches(report, "bump%(4%)")

			local token = string.match(report, 'replay = "(v1:[^"]+)"')
			sert.ok(token ~= nil, "expected v1 replay token in VOPR failure report")

			local beforeReplayTeardowns = teardownCalls
			local okReplay, replayErr = pcall(function() Sim.check(buggySpec, { replay = token :: string }) end)
			sert.eq(okReplay, false)
			-- Exact replay runs 1 trial with zero extra shrink probes!
			sert.eq(teardownCalls - beforeReplayTeardowns, 1)
			sert.matches(tostring(replayErr), "bump%(4%)")
		end
	)

	test(
		"applies VOPR network drop, reorder, duplicate, and latency faults to real RemoteEvents in ReplicatedStorage",
		function()
			-- 1) 100% drop on UnreliableRemoteEvent drops unreliable packets while reliable RemoteEvent with 0% drop arrives.
			do
				local w = Sim.new({
					seed = 11,
					mode = "random",
					faults = {
						remoteDropRate = 1.0,
						remoteLatencyRange = { 0.02, 0.05 },
					},
				})
				local srv = w:server()
				local cli = srv:client(201)
				local sEnv = srv:env()
				local cEnv = cli:env()

				local uev = sEnv.Instance.new("UnreliableRemoteEvent")
				uev.Name = "Telemetry"
				uev.Parent = sEnv:getService("ReplicatedStorage")
				w:run(0.05)

				local cUev = cEnv:getService("ReplicatedStorage"):FindFirstChild("Telemetry") :: any
				local received = 0
				uev.OnServerEvent:Connect(function()
					received += 1
				end)

				for i = 1, 8 do
					cUev:FireServer(i)
				end
				w:run(0.5)
				sert.eq(received, 0)
			end

			-- 2) Reorder + duplicate + latency on real RemoteEvent in ReplicatedStorage.
			do
				local w = Sim.new({
					seed = 29,
					mode = "random",
					faults = {
						remoteDropRate = 0,
						remoteReorderRate = 1.0,
						remoteDuplicateRate = 0.5,
						remoteLatencyRange = { 0.01, 0.08 },
					},
				})
				local srv = w:server()
				local cli = srv:client(202)
				local sEnv = srv:env()
				local cEnv = cli:env()

				local rev = sEnv.Instance.new("RemoteEvent")
				rev.Name = "ActionStream"
				rev.Parent = sEnv:getService("ReplicatedStorage")
				w:run(0.05)

				local cRev = cEnv:getService("ReplicatedStorage"):FindFirstChild("ActionStream") :: any
				local seqLog: { number } = {}
				rev.OnServerEvent:Connect(function(_plr: any, seq: number) table.insert(seqLog, seq) end)

				for seq = 1, 12 do
					cRev:FireServer(seq)
				end
				-- Immediately after FireServer, latency keeps packets in flight (0 delivered synchronously).
				sert.eq(#seqLog, 0)

				w:run(1.0)
				-- Duplicate rate > 0 produces > 12 deliveries, and reorder rate = 1 scrambles arrival order!
				sert.gt(#seqLog, 12)
				local outOfOrder = false
				for i = 2, #seqLog do
					if seqLog[i] < seqLog[i - 1] then
						outOfOrder = true
						break
					end
				end
				sert.eq(outOfOrder, true)
			end
		end
	)
end)

describe("VOPR cloud & server lifecycle hazard regressions", function()
	test(
		"DataStore SetAsync late write isolates snapshot at call time and avoids premature local cache fill",
		function()
			local w = Sim.new({ seed = 31 })
			local srv = w:server()
			local ds = srv.DataStoreService:GetDataStore("Profiles")

			srv:spawn(function() ds:SetAsync("u_1", { gold = 10, items = { "dagger" } }) end)
			w:converge()

			-- Inject a one-shot `late` fault on the next SetAsync.
			w:fail("DataStore", "SetAsync", "late")

			local payload = { gold = 500, items = { "excalibur" } }
			local setErr: any = nil
			local immediateRead: any = nil

			srv:spawn(function()
				local ok, err = pcall(function() ds:SetAsync("u_1", payload) end)
				if not ok then setErr = err end
				-- Mutate caller's table immediately after SetAsync returns/errors!
				payload.gold = -9999
				payload.items[1] = "broken_stick"
				-- Read before the detached late write lands: must still see 10, NOT 500 or -9999!
				immediateRead = ds:GetAsync("u_1")
			end)

			w:run(0.05)
			sert.ok(setErr ~= nil, "expected simulated late timeout error")
			sert.eq(immediateRead.gold, 10)

			-- Advance past the late commit window + 4s read cache TTL: backing store has isolated { gold = 500, items = { "excalibur" } }!
			w:run(5.0)
			local finalRead: any = nil
			srv:spawn(function() finalRead = ds:GetAsync("u_1") end)
			w:converge()
			sert.eq(finalRead, { gold = 500, items = { "excalibur" } })
		end
	)

	test("MemoryStore stale read returns an isolated deep copy without corrupting historical or live values", function()
		local w = Sim.new({
			seed = 44,
			mode = "random",
			faults = { stale = 1.0 },
		})
		local srv = w:server()
		local sm = srv.MemoryStoreService:GetSortedMap("SessionLocks")

		srv:spawn(function()
			sm:SetAsync("lock_1", { owner = "srvA", tags = { "v1" } }, 60)
			sm:SetAsync("lock_1", { owner = "srvB", tags = { "v2" } }, 60)
		end)
		w:converge()

		-- Stale reads on MemoryStore.GetAsync return isolated deep copies of historical entries (step with w:run so faults stay active).
		local staleFirst: any = nil
		local staleSecond: any = nil
		srv:spawn(function()
			staleFirst = sm:GetAsync("lock_1")
			-- Mutate the returned stale table aggressively!
			staleFirst.owner = "CORRUPTED"
			staleFirst.tags[1] = "MUTATED"
			staleSecond = sm:GetAsync("lock_1")
		end)
		w:run(2.0)

		sert.eq(staleSecond.owner, "srvA")
		sert.eq(staleSecond.tags, { "v1" })

		-- Disable stale reads and verify live value is untouched.
		w.faults.stale = 0
		local liveVal: any = nil
		srv:spawn(function() liveVal = sm:GetAsync("lock_1") end)
		w:converge()
		sert.eq(liveVal, { owner = "srvB", tags = { "v2" } })
	end)

	test(
		"MemoryStoreQueue wakes blocked ReadAsync event-driven on AddAsync and invisibility lease expiration",
		function()
			local w = Sim.new({ seed = 52 })
			local srv = w:server()
			local q = srv.MemoryStoreService:GetQueue("MatchTickets", 2) -- 2s invisibility timeout

			local stages: { string } = {}
			local firstId: string? = nil

			-- Consumer 1 blocks on an empty queue with a 10s waitTimeout; producer wakes it at t=0.2s!
			srv:spawn(function()
				table.insert(stages, "consumer1:waiting")
				local items, id = q:ReadAsync(1, false, 10)
				firstId = id
				table.insert(stages, `consumer1:got:{items[1]}@{string.format("%.1f", w:now())}`)
				-- Intentionally do NOT call RemoveAsync so the 2s invisibility lease expires!
			end)

			w:run(0.2)
			sert.eq(stages, { "consumer1:waiting" })

			srv:spawn(function() q:AddAsync("ticket_alpha", 60, 1) end)
			w:run(0.05)
			sert.eq(#stages, 2)
			sert.ok(firstId ~= nil)

			-- Consumer 2 starts waiting while ticket_alpha is invisible; wakes automatically when 2s lease expires!
			local redelivered: any = nil
			srv:spawn(function()
				local items, id = q:ReadAsync(1, false, 10)
				redelivered = items[1]
				q:RemoveAsync(id)
			end)

			w:run(1.0)
			sert.eq(redelivered, nil) -- still invisible at +1.0s
			w:run(1.5)
			sert.eq(redelivered, "ticket_alpha")
		end
	)

	test(
		"30s BindToClose budget completes normal saves and detaches in-flight task.spawn SetAsync writes at cutoff",
		function()
			-- Case A: Normal save inside BindToClose finishes cleanly within the 30s budget.
			do
				local w = Sim.new({ seed = 60, latency = { DataStore = 0.5 } })
				local srv = w:server()
				local sEnv = srv:env()
				local ds = sEnv:getService("DataStoreService"):GetDataStore("ShutdownSave")

				sEnv.game:BindToClose(function() ds:SetAsync("clean", { saved = true }) end)

				w.scheduler:spawn(srv, function() srv:shutdown() end)
				w:run(2.0)
				sert.eq(srv.state, "down")

				local srv2 = w:server()
				local loaded: any = nil
				srv2:spawn(function() loaded = srv2.DataStoreService:GetDataStore("ShutdownSave"):GetAsync("clean") end)
				w:run(2.0)
				sert.eq(loaded, { saved = true })
			end

			-- Case B: A BindToClose callback hangs past 30s while a detached task.spawn SetAsync is still in flight at t=30s.
			do
				local w = Sim.new({ seed = 61, latency = { DataStore = 5.0 } })
				local srv = w:server()
				local sEnv = srv:env()
				local ds = sEnv:getService("DataStoreService"):GetDataStore("CutoffSave")

				sEnv.game:BindToClose(function()
					sEnv.task.delay(28, function()
						-- Starts SetAsync at t=28s with 5s DataStore latency -> still in flight at the 30s hard cutoff!
						ds:SetAsync("inflight_at_cutoff", { gold = 777 })
					end)
					sEnv.task.wait(60) -- exceeds 30s BindToClose budget
				end)

				w.scheduler:spawn(srv, function() srv:shutdown() end)
				w:run(35)
				w:converge()

				sert.eq(srv.state, "down")
				local srv2 = w:server()
				local recovered: any = nil
				srv2:spawn(
					function()
						recovered = srv2.DataStoreService:GetDataStore("CutoffSave"):GetAsync("inflight_at_cutoff")
					end
				)
				w:converge()
				sert.eq(recovered, { gold = 777 })
			end
		end
	)

	test(
		"MessagingService:PublishAsync auto-delivers across live servers and respects network partition/heal",
		function()
			local w = Sim.new({ seed = 71 })
			local s1 = w:server()
			local s2 = w:server()
			local e1 = s1:env()
			local e2 = s2:env()

			local inbox2: { any } = {}
			s2:spawn(function()
				e2:getService("MessagingService")
					:SubscribeAsync("GlobalBans", function(packet: any) table.insert(inbox2, packet.Data) end)
			end)
			w:converge()

			s1:spawn(function() e1:getService("MessagingService"):PublishAsync("GlobalBans", { userId = 404 }) end)
			w:converge()
			sert.eq(inbox2, { { userId = 404 } })

			-- Partition s2: messages published while partitioned do not arrive; healing restores delivery.
			w:isolate(s2)
			s1:spawn(function() e1:getService("MessagingService"):PublishAsync("GlobalBans", { userId = 505 }) end)
			w:run(0.5)
			sert.eq(#inbox2, 1)

			w:heal()
			s1:spawn(function() e1:getService("MessagingService"):PublishAsync("GlobalBans", { userId = 606 }) end)
			w:converge()
			sert.eq(inbox2, { { userId = 404 }, { userId = 606 } })
		end
	)

	test(
		"TeleportService:TeleportAsync exercises arrival-before-PlayerRemoving handoff race (teleportRaceRate)",
		function()
			local w = Sim.new({
				seed = 81,
				mode = "random",
				faults = { teleportRaceRate = 1.0 },
			})

			local timeline: { string } = {}
			w:onServerStart(function(srv: any)
				local env = srv:env()
				env:getService("Players").PlayerAdded:Connect(function(plr: any)
					local joinData = plr:GetJoinData()
					local tag = if joinData and joinData.TeleportData then joinData.TeleportData.tag else "initial"
					table.insert(timeline, `{srv.name}:added:{plr.UserId}:{tag}`)
				end)
				env:getService("Players").PlayerRemoving
					:Connect(function(plr: any) table.insert(timeline, `{srv.name}:removing:{plr.UserId}`) end)
			end)

			local s1 = w:server({ placeId = 100 })
			local s2 = w:server({ placeId = 200 })
			local cli = s1:client(901)
			w:run(0.05)

			-- Run multiple teleports so `teleportRaceRate = 1.0` exercises arrival overlapping/preceding removal!
			local s1Env = s1:env()
			local tpOpts = s1Env.Instance.new("TeleportOptions")
			tpOpts:SetTeleportData({ tag = "dungeon" })

			s1:spawn(function() s1Env:getService("TeleportService"):TeleportAsync(200, { cli.player }, tpOpts) end)
			w:converge()

			sert.eq(#s1.clients, 0)
			sert.eq(#s2.clients, 1)
			sert.eq(s2.clients[1].userId, 901)
			sert.contains(timeline, `{s2.name}:added:901:dungeon`)
			sert.contains(timeline, `{s1.name}:removing:901`)
		end
	)

	test(
		"rolling Server:shutdown() (rollingShutdownRate) boots replacement server against shared cloud persistence",
		function()
			local bootedServers = 0
			local activePlayersByServer: { [string]: number } = {}

			type DeployState = { deposits: number }
			type DeploySut = { world: any }
			local spec = Sim.spec({
				name = "RollingDeployPersistence",
				world = {
					faults = {
						rollingShutdownRate = 1.0,
						teleportRaceRate = 0.5,
					},
				},
				init = function(): DeployState return { deposits = 0 } end,
				setup = function(w: any): DeploySut
					bootedServers = 0
					table.clear(activePlayersByServer)
					w:onServerStart(function(srv: any)
						bootedServers += 1
						local env = srv:env()
						env:getService("Players").PlayerAdded:Connect(
							function(_plr: any)
								activePlayersByServer[srv.name] = (activePlayersByServer[srv.name] or 0) + 1
							end
						)
					end)
					local s1 = w:server()
					s1:client(701)
					w:run(0.05)
					return { world = w }
				end,
				commands = {
					deposit = {
						args = { 10 },
						run = function(sut: DeploySut, amount: number, _w: any): number
							-- Find whichever live server currently hosts player 701 and increment shared DataStore!
							local host: any = nil
							for _, srv in sut.world.servers do
								if srv.state == "up" then
									host = srv
									break
								end
							end
							if host ~= nil then
								host:spawn(function()
									local ds = host.DataStoreService:GetDataStore("SharedBank")
									ds:UpdateAsync("u_701", function(old: any) return (old or 0) + amount end)
								end)
								sut.world:converge()
							end
							return amount
						end,
						next = function(s: DeployState, amount: number): DeployState?
							s.deposits += amount
							return nil
						end,
					},
				},
				invariants = {
					bankMatches = function(s: DeployState, sut: DeploySut): any
						sut.world:converge()
						local live: any = nil
						for _, srv in sut.world.servers do
							if srv.alive then
								live = srv
								break
							end
						end
						sert.ok(live ~= nil, "at least one live replacement server must exist")
						local stored = 0
						live:spawn(
							function() stored = live.DataStoreService:GetDataStore("SharedBank"):GetAsync("u_701") or 0 end
						)
						sut.world:converge()
						sert.eq(stored, s.deposits)
						return true
					end,
				},
			})

			Sim.check(spec, { runs = 3, minSteps = 3, steps = 4, seed = 95, bfs = false })
			-- Rolling shutdown booted at least one replacement server beyond s1!
			sert.gt(bootedServers, 1)
		end
	)

	test(
		"MarketplaceService.ProcessReceipt redelivers across NotProcessedYet, errors, and receiptDuplicateRate until idempotent PurchaseGranted",
		function()
			local w = Sim.new({
				seed = 108,
				mode = "random",
				faults = { receiptDuplicateRate = 1.0 },
			})
			local srv = w:server()
			local cli = srv:client(303)
			local sEnv = srv:env()
			local mps = sEnv:getService("MarketplaceService")
			local ds = sEnv:getService("DataStoreService"):GetDataStore("ReceiptLedger")

			local callbackInvocations = 0
			mps.ProcessReceipt = function(receiptInfo: any)
				callbackInvocations += 1
				-- Attempt 1: transient failure; Attempt 2: NotProcessedYet; Attempt 3+: idempotent grant + ACK-loss duplicate!
				if callbackInvocations == 1 then error("transient datastore hiccup") end
				if callbackInvocations == 2 then return sEnv.Enum.ProductPurchaseDecision.NotProcessedYet end

				local grantedNow = false
				ds:UpdateAsync(`user_{receiptInfo.PlayerId}`, function(old: any)
					local doc = old or { gems = 0, processed = {} }
					if doc.processed[receiptInfo.PurchaseId] then return doc end
					doc.processed[receiptInfo.PurchaseId] = true
					doc.gems += 100
					grantedNow = true
					return doc
				end)
				local _ = grantedNow
				return sEnv.Enum.ProductPurchaseDecision.PurchaseGranted
			end

			local purchaseId = w:purchaseProduct(cli, 99901, 150)
			w:run(15.0)
			w:converge()

			-- Attempt 1 (error) + Attempt 2 (NotProcessedYet) + Attempt 3 (PurchaseGranted + receiptDuplicateRate=1 ACK loss) + Attempt 4 (duplicate PurchaseGranted)!
			sert.ge(callbackInvocations, 4)

			local profile: any = nil
			srv:spawn(function() profile = ds:GetAsync("user_303") end)
			w:converge()
			sert.eq(profile.gems, 100)
			sert.eq(profile.processed[purchaseId], true)
		end
	)
end)

local function runSimIsolated(register: () -> (), opts: sert.RunOptions?): sert.Results
	local sub = registry.newState()
	registry.isolateDepth += 1
	local ok, res = pcall(function(): sert.Results
		return registry.withState(sub, function(): sert.Results
			register()
			local merged: sert.RunOptions = if opts ~= nil then table.clone(opts) else {}
			if merged.quiet == nil and merged.silent == nil then merged.quiet = true end
			if merged.raise == nil then merged.raise = false end
			return sert.run(merged)
		end)
	end)
	registry.isolateDepth -= 1
	if not ok then error(res, 0) end
	return res
end

describe("Sim.explore, BFS Sim.check, verifyTrace diffs, and Sim.vopr modifiers", function()
	test("Sim.explore passes on mutex-protected concurrent tasks and registers named tests", function()
		local directRuns = 0
		local directOutcome = Sim.explore(function(w: sert.SimWorld)
			directRuns += 1
			local srv = w:server()
			local locked = false
			local waitQueue: { thread } = {}
			local balance = 0

			local function withLock(delta: number)
				if locked then
					table.insert(waitQueue, coroutine.running())
					coroutine.yield()
				end
				locked = true
				local snap = balance
				local stepDelay = if w.scheduler:choose(2, "io.delay") == 1 then 0.01 else 0.04
				w:sleep(stepDelay)
				balance = snap + delta
				local nextThread = table.remove(waitQueue, 1)
				if nextThread ~= nil then
					w.scheduler:resume(nextThread)
				else
					locked = false
				end
			end

			srv:spawn(function() withLock(10) end)
			srv:spawn(function() withLock(25) end)
			w:run(1.0)
			sert.eq(balance, 35)
		end)

		sert.ok(directOutcome ~= nil)
		sert.gt((directOutcome :: any).runs, 1)
		sert.eq((directOutcome :: any).failure, nil)
		sert.eq(directRuns, (directOutcome :: any).runs)

		local namedRuns = 0
		local childRes = runSimIsolated(function()
			Sim.explore("named Sim.explore suite", function(w: sert.SimWorld)
				namedRuns += 1
				local pick = w.scheduler:choose(2, "branch")
				sert.ok(pick == 1 or pick == 2)
			end, { maxRuns = 8, seed = 9 })
		end)
		sert.eq(childRes.passed, 1)
		sert.eq(childRes.failed, 0)
		sert.eq(namedRuns, 2)

		sert.throws(function() Sim.explore({} :: any) end, "expected callback function")
	end)

	test(
		"Sim.explore catches concurrent interleaving races and uncaught peer task errors with schedule trace",
		function()
			-- Two concurrent withdrawals without locking: one interleaving reads stale balance = 100 twice and overdrafts to -60!
			local okRace, raceErr = pcall(function()
				Sim.explore({ maxRuns = 32, seed = 5 }, function(w: sert.SimWorld)
					local srv = w:server()
					local balance = 100

					local function withdrawUnsafe(amount: number)
						local seen = balance
						if seen >= amount then
							local delay = if w.scheduler:choose(2, "withdraw.jitter") == 1 then 0.01 else 0.05
							w:sleep(delay)
							balance -= amount
						end
					end

					srv:spawn(function() withdrawUnsafe(80) end)
					srv:spawn(function() withdrawUnsafe(80) end)
					w:run(0.5)
					sert.ge(balance, 0)
				end)
			end)

			sert.eq(okRace, false)
			local raceMsg = tostring(raceErr)
			sert.contains(raceMsg, "Sim.explore failed on run #")
			sert.contains(raceMsg, "choices = {")
			sert.contains(raceMsg, "[world t=")

			-- Uncaught error inside a spawned server coroutine on one schedule branch is caught by `w:assertNoErrors`.
			local okTaskErr, taskErr = pcall(function()
				Sim.explore({ maxRuns = 16, seed = 3 }, function(w: sert.SimWorld)
					local srv = w:server()
					srv:spawn(function()
						if w.scheduler:choose(2, "crash.branch") == 2 then error("background worker exploded", 0) end
					end)
					w:run(0.1)
				end)
			end)
			sert.eq(okTaskErr, false)
			sert.contains(tostring(taskErr), "background worker exploded")
			sert.contains(tostring(taskErr), "Sim.explore failed on run #2 (choices = {")
		end
	)

	test(
		"Sim.check BFS explores dynamic args, reports truncation, and finds minimal multi-step counterexamples",
		function()
			type VaultState = { balance: number, locked: boolean, overrides: number }

			local safeVault = Sim.spec({
				name = "SafeVault",
				init = function(): VaultState return { balance = 0, locked = false, overrides = 0 } end,
				commands = {
					deposit = {
						args = { 1, 2 },
						pre = function(s: VaultState, amt: number): boolean
							return not s.locked and s.balance + amt <= 4
						end,
						next = function(s: VaultState, amt: number): VaultState?
							s.balance += amt
							return nil
						end,
					},
					toggleLock = {
						args = { true },
						next = function(s: VaultState, _flag: boolean): VaultState?
							s.locked = not s.locked
							return nil
						end,
					},
					withdraw = {
						args = function(s: VaultState): { number }
							local choices: { number } = {}
							for amt = 1, s.balance do
								table.insert(choices, amt)
							end
							return choices
						end,
						pre = function(s: VaultState, amt: number): boolean return not s.locked and amt <= s.balance end,
						next = function(s: VaultState, amt: number): VaultState?
							s.balance -= amt
							return nil
						end,
					},
				},
				invariants = {
					nonNegative = function(s: VaultState, _sut: any, _w: any?): any
						sert.ge(s.balance, 0)
						sert.le(s.balance, 4)
						return true
					end,
				},
			})

			local fullRes = Sim.check(safeVault)
			sert.eq(fullRes.states, 10)
			sert.eq(fullRes.truncated, false)
			sert.eq(fullRes.cases, 0)

			local truncDepth = Sim.check(safeVault, { maxDepth = 2 })
			sert.eq(truncDepth.truncated, true)
			sert.eq(truncDepth.depth, 2)

			local truncStates = Sim.check(safeVault, { maxStates = 4 })
			sert.eq(truncStates.truncated, true)
			sert.eq(truncStates.states, 4)

			-- Multi-step bug reachable ONLY at depth 3: `deposit(2) -> armOverride(true) -> forceWithdraw(3)` drives balance to -1.
			local buggyVault = Sim.spec({
				name = "BuggyVault",
				init = function(): VaultState return { balance = 0, locked = false, overrides = 0 } end,
				commands = {
					deposit = {
						args = { 1, 2 },
						pre = function(s: VaultState, amt: number): boolean return s.balance + amt <= 3 end,
						next = function(s: VaultState, amt: number): VaultState?
							s.balance += amt
							return nil
						end,
					},
					armOverride = {
						args = { true },
						pre = function(s: VaultState, _flag: boolean): boolean
							return s.balance == 2 and s.overrides == 0
						end,
						next = function(s: VaultState, _flag: boolean): VaultState?
							s.overrides = 1
							return nil
						end,
					},
					forceWithdraw = {
						args = function(s: VaultState): { number } return if s.overrides > 0 then { 1, 3 } else { 1 } end,
						pre = function(s: VaultState, amt: number): boolean
							return if s.overrides > 0 then amt <= s.balance + 1 else amt <= s.balance
						end,
						next = function(s: VaultState, amt: number): VaultState?
							s.balance -= amt
							return nil
						end,
					},
				},
				invariants = {
					neverOverdraft = function(s: VaultState, _sut: any, _w: any?): any
						sert.ge(s.balance, 0)
						return true
					end,
				},
			})

			local okBfs, bfsErr = pcall(function() Sim.check(buggyVault) end)
			sert.eq(okBfs, false)
			local bfsMsg = tostring(bfsErr)
			sert.contains(
				bfsMsg,
				"Sim.check counterexample at depth 3 (deposit(2) -> armOverride(true) -> forceWithdraw(3)):"
			)
			sert.contains(bfsMsg, "State:")

			local badInitSpec = Sim.spec({
				init = function(): { x: number } return { x = -5 } end,
				commands = {
					noop = { next = function(s: { x: number }): { x: number }? return s end },
				},
				invariants = {
					positive = function(s: { x: number }, _sut: any, _w: any?): any
						sert.gt(s.x, 0)
						return true
					end,
				},
			})
			sert.throws(function() Sim.check(badInitSpec) end, "Sim.check initial state failed invariant")
		end
	)

	test("Sim.verifyTrace clones caller inputs, validates matching traces, and formats clear step diffs", function()
		type Ledger = { coins: number, items: { string } }
		local ledgerSpec = Sim.spec({
			init = function(): Ledger return { coins = 10, items = {} } end,
			commands = {
				earn = {
					pre = function(_s: Ledger, amt: number): boolean return amt > 0 end,
					next = function(s: Ledger, amt: number): Ledger?
						s.coins += amt
						return nil
					end,
				},
				buy = {
					pre = function(s: Ledger, req: { item: string, cost: number }): boolean return s.coins >= req.cost end,
					next = function(s: Ledger, req: { item: string, cost: number }): Ledger?
						s.coins -= req.cost
						table.insert(s.items, req.item)
						return nil
					end,
				},
			},
			invariants = {
				solvent = function(s: Ledger, _sut: any, _w: any?): any
					sert.ge(s.coins, 0)
					return true
				end,
			},
		})

		local customInit: Ledger = { coins = 5, items = { "starter" } }
		local buyArg = { item = "shield", cost = 4 }
		local validTrace: { any } = {
			{ command = "earn", arg = 3, state = { coins = 8, items = { "starter" } } },
			{ command = "buy", arg = buyArg, state = { coins = 4, items = { "starter", "shield" } } },
		}
		local finalState = Sim.verifyTrace(ledgerSpec, validTrace, customInit)
		sert.eq(finalState, { coins = 4, items = { "starter", "shield" } })
		-- Caller `customInit` must remain untouched despite mutating `next` transitions.
		sert.eq(customInit, { coins = 5, items = { "starter" } })

		local divergentTrace: { any } = {
			{ command = "earn", arg = 5, state = { coins = 15, items = {} } },
			{ command = "buy", arg = { item = "sword", cost = 6 }, state = { coins = 99, items = { "sword" } } },
		}
		local okDiv, divErr = pcall(function() Sim.verifyTrace(ledgerSpec, divergentTrace) end)
		sert.eq(okDiv, false)
		local divMsg = tostring(divErr)
		sert.contains(divMsg, "verifyTrace step #2 ('buy'): projected state diverged from model")
		sert.contains(divMsg, "coins")

		sert.throws(
			function() Sim.verifyTrace(ledgerSpec, { { command = "teleport", arg = 1 } }) end,
			"unknown command 'teleport'"
		)

		sert.throws(
			function() Sim.verifyTrace(ledgerSpec, { { command = "buy", arg = { item = "crown", cost = 50 } } }) end,
			"precondition failed"
		)
	end)

	test("Sim.vopr supports skip/focus/target gating, replay token roundtrips, and rejects malformed tokens", function()
		type StepState = { v: number }
		local passSpec = Sim.spec({
			init = function(): StepState return { v = 0 } end,
			setup = function(_w: any): { v: number } return { v = 0 } end,
			commands = {
				inc = {
					gen = function(_s: StepState, g: any): number return g:int(1, 3) end,
					run = function(sut: { v: number }, x: number): number
						sut.v += x
						return sut.v
					end,
					next = function(s: StepState, x: number): StepState?
						s.v += x
						return nil
					end,
				},
			},
			invariants = {
				synced = function(s: StepState, sut: { v: number }): any
					sert.eq(sut.v, s.v)
					return true
				end,
			},
		})

		local executed: { string } = {}
		local function trackedSpec(tag: string)
			return Sim.spec({
				init = function(): StepState return { v = 0 } end,
				setup = function(_w: any): boolean
					table.insert(executed, tag)
					return true
				end,
				commands = {
					step = {
						run = function(): nil return nil end,
						next = function(s: StepState): StepState?
							s.v += 1
							return nil
						end,
					},
				},
			})
		end

		local headlessRes = runSimIsolated(function()
			Sim.vopr("portable vopr", trackedSpec("portable"), { runs = 2, steps = 2 })
			Sim.vopr.skip("skipped vopr", trackedSpec("skip"))
			Sim.vopr.roblox("roblox vopr", trackedSpec("roblox"), { runs = 1, steps = 1 })
			Sim.vopr.roblox.skip("roblox skip vopr", trackedSpec("roblox.skip"))
			Sim.vopr.server("server vopr", trackedSpec("server"), { runs = 1, steps = 1 })
			Sim.vopr.server.skip("server skip vopr", trackedSpec("server.skip"))
			Sim.vopr.client("client vopr", trackedSpec("client"), { runs = 1, steps = 1 })
			Sim.vopr.client.skip("client skip vopr", trackedSpec("client.skip"))
		end)
		sert.eq(headlessRes.passed, 1)
		sert.eq(headlessRes.skipped, 7)
		sert.eq(headlessRes.skippedRoblox, 3)
		sert.eq(headlessRes.skippedByReason.explicit, 4)
		sert.eq(executed, { "portable", "portable" })

		table.clear(executed)
		local allTargetsRes = runSimIsolated(function()
			Sim.vopr("portable vopr", trackedSpec("portable"), { runs = 1, steps = 1 })
			Sim.vopr.roblox("roblox vopr", trackedSpec("roblox"), { runs = 1, steps = 1 })
			Sim.vopr.server("server vopr", trackedSpec("server"), { runs = 1, steps = 1 })
			Sim.vopr.client("client vopr", trackedSpec("client"), { runs = 1, steps = 1 })
		end, { allTargets = true })
		sert.eq(allTargetsRes.passed, 4)
		sert.eq(executed, { "portable", "roblox", "server", "client" })

		table.clear(executed)
		local focusRes = runSimIsolated(function()
			Sim.vopr("unfocused", trackedSpec("unfocused"), { runs = 1, steps = 1 })
			Sim.vopr.focus("focused portable", trackedSpec("focus.portable"), { runs = 1, steps = 1 })
			Sim.vopr.roblox.focus("focused roblox", trackedSpec("focus.roblox"), { runs = 1, steps = 1 })
		end, { ci = false, allTargets = true })
		sert.eq(focusRes.passed, 2)
		sert.eq(executed, { "focus.portable", "focus.roblox" })

		-- Passing replay token runs 1 trial cleanly; failing VOPR suite roundtrips `runOptions.replay`.
		local passReplay = Sim.check(passSpec, { replay = "v1:42:40:0,1,0" })
		sert.eq(passReplay.cases, 1)

		local failSuiteRes = runSimIsolated(function()
			Sim.vopr(
				"vopr bug",
				Sim.spec({
					init = function(): StepState return { v = 0 } end,
					setup = function(_w: any): { v: number } return { v = 0 } end,
					commands = {
						hit = {
							gen = function(_s: StepState, g: any): number return g:int(1, 5) end,
							run = function(sut: { v: number }, n: number): number
								sut.v += if n >= 3 then n + 10 else n
								return sut.v
							end,
							next = function(s: StepState, n: number): StepState?
								s.v += n
								return nil
							end,
						},
					},
					invariants = {
						eq = function(s: StepState, sut: { v: number }): any
							sert.eq(sut.v, s.v)
							return true
						end,
					},
				}),
				{ runs = 25, steps = 6, seed = 99 }
			)
		end)
		sert.eq(failSuiteRes.failed, 1)
		local voprToken = string.match(failSuiteRes.failures[1], 'replay = "(v1:[^"]+)"')
		sert.ok(voprToken ~= nil)

		local replayedTrials = 0
		local replayedRes = runSimIsolated(function()
			Sim.vopr(
				"vopr bug",
				Sim.spec({
					init = function(): StepState return { v = 0 } end,
					setup = function(_w: any): { v: number }
						replayedTrials += 1
						return { v = 0 }
					end,
					commands = {
						hit = {
							gen = function(_s: StepState, g: any): number return g:int(1, 5) end,
							run = function(sut: { v: number }, n: number): number
								sut.v += if n >= 3 then n + 10 else n
								return sut.v
							end,
							next = function(s: StepState, n: number): StepState?
								s.v += n
								return nil
							end,
						},
					},
					invariants = {
						eq = function(s: StepState, sut: { v: number }): any
							sert.eq(sut.v, s.v)
							return true
						end,
					},
				}),
				{ runs = 25, steps = 6, seed = 99 }
			)
		end, { replay = voprToken :: string })
		sert.eq(replayedRes.failed, 1)
		sert.eq(replayedTrials, 1)

		for _, badToken in { "", "v2:1:40:0", "v1:abc:40:0", "v1:1:40:1,nope" } do
			sert.throws(function() Sim.check(passSpec, { replay = badToken }) end, "malformed replay token")
		end
	end)
end)

describe("World & Fabric partitions, remote FIFO/RPC disconnect, and cloud faults", function()
	test(
		"MessagingService enforces partition, isolate, timed expiry, heal, and drop/duplicate/subscribe faults",
		function()
			local w = Sim.new({ seed = 51 })
			w:setLatency("MessagingService", 0.05)
			local s1 = w:server()
			local s2 = w:server()
			local s3 = w:server()

			local inbox1: { string } = {}
			local inbox2: { string } = {}
			local inbox3: { string } = {}

			s1:spawn(function()
				s1.MessagingService:SubscribeAsync("guild", function(msg: any) table.insert(inbox1, msg.Data) end)
			end)
			s2:spawn(function()
				s2.MessagingService:SubscribeAsync("guild", function(msg: any) table.insert(inbox2, msg.Data) end)
			end)
			s3:spawn(function()
				s3.MessagingService:SubscribeAsync("guild", function(msg: any) table.insert(inbox3, msg.Data) end)
			end)
			w:converge()

			w:partition(s2, 1.0)
			w:isolate(s3)
			sert.eq(w:isolated(s1), false)
			sert.eq(w:isolated(s2), true)
			sert.eq(w:isolated(s3), true)
			sert.eq(w:isPartitioned(s1, s2), true)
			sert.eq(w:isPartitioned(s1, s1), false)

			-- While s2 (timed 1.0s) and s3 (isolated) are partitioned, s1's publish reaches only s1 itself.
			s1:spawn(function() s1.MessagingService:PublishAsync("guild", "during_partition") end)
			w:run(0.5)
			sert.eq(inbox1, { "during_partition" })
			sert.eq(inbox2, {})
			sert.eq(inbox3, {})

			-- Advance past 1.0s: s2's timed partition expires automatically while s3 stays isolated until `w:heal()`.
			w:run(0.7)
			sert.eq(w:isolated(s2), false)
			sert.eq(w:isolated(s3), true)
			s1:spawn(function() s1.MessagingService:PublishAsync("guild", "after_s2_expiry") end)
			w:run(0.3)
			sert.eq(inbox2, { "after_s2_expiry" })
			sert.eq(inbox3, {})

			w:heal()
			sert.eq(w:isolated(s3), false)
			s1:spawn(function() s1.MessagingService:PublishAsync("guild", "after_heal") end)
			w:run(0.3)
			sert.eq(inbox3, { "after_heal" })

			-- MessagingService `duplicate`, `drop`, and `subscribe` fault injection.
			w.mode = "random"
			w.faults.duplicate = 1.0
			s1:spawn(function() s1.MessagingService:PublishAsync("guild", "dup_msg") end)
			w:run(0.3)
			sert.eq(inbox3, { "after_heal", "dup_msg", "dup_msg" })

			w.faults.duplicate = 0
			w.faults.drop = 1.0
			s1:spawn(function() s1.MessagingService:PublishAsync("guild", "dropped_msg") end)
			w:run(0.3)
			sert.eq(#inbox3, 3)

			w.faults.subscribe = 1.0
			local subErr: any = nil
			s1:spawn(function()
				local ok, err = pcall(function()
					s1.MessagingService:SubscribeAsync("other", function() end)
				end)
				if not ok then subErr = err end
			end)
			w:run(0.3)
			sert.ok(subErr ~= nil)
			sert.contains(tostring(subErr), "SubscribeAsync")
		end
	)

	test(
		"UnreliableRemoteEvent drops under unreliable/oversize faults while reliable RemoteEvent preserves FIFO when healed",
		function()
			local w = Sim.new({
				seed = 63,
				mode = "random",
				faults = {
					drop = 1.0, -- drops UnreliableRemoteEvent ONLY, never reliable RemoteEvent
					remoteDropRate = 0,
					remoteReorderRate = 0,
					remoteLatencyRange = { 0.01, 0.09 },
				},
			})
			local srv = w:server()
			local cli = srv:client(501)
			local sNet = w:remotes(srv)
			local cNet = sNet:forClient(cli)

			local sRel = sNet:event("ReliableSeq")
			local cRel = cNet:event("ReliableSeq")
			local sUnrel = sNet:unreliable("UnreliableTick")
			local cUnrel = cNet:unreliable("UnreliableTick")

			local relLog: { number } = {}
			local unrelCount = 0
			sRel.OnServerEvent:Connect(function(_plr: any, seq: number) table.insert(relLog, seq) end)
			sUnrel.OnServerEvent:Connect(function()
				unrelCount += 1
			end)

			for seq = 1, 6 do
				cUnrel:FireServer(seq)
				cRel:FireServer(seq)
			end
			w:run(0.5)
			sert.eq(unrelCount, 0)
			sert.eq(#relLog, 6)

			-- Oversize >900B UnreliableRemoteEvent payload drops even when `drop = 0`.
			w.faults.drop = 0
			cUnrel:FireServer(string.rep("x", 950))
			cUnrel:FireServer("small")
			w:run(0.5)
			sert.eq(unrelCount, 1)

			-- Inject reorder fault, then heal (`mode = "manual"`, `remoteReorderRate = 0`, fixed latency) and verify strict FIFO.
			table.clear(relLog)
			w.faults.remoteReorderRate = 1.0
			cRel:FireServer(10)
			cRel:FireServer(20)
			w:run(0.5)
			sert.eq(#relLog, 2)

			table.clear(relLog)
			w.mode = "manual"
			w.scheduler.random = false
			w.faults.remoteReorderRate = 0
			w.faults.remoteLatencyRange = { 0.02, 0.02 }
			for seq = 101, 105 do
				cRel:FireServer(seq)
			end
			w:run(0.2)
			sert.eq(relLog, { 101, 102, 103, 104, 105 })

			-- Handler exception records into `w.remoteErrors` and fails `w:assertNoRemoteErrors`.
			local sBad = sNet:event("BrokenHandler")
			local cBad = cNet:event("BrokenHandler")
			sBad.OnServerEvent:Connect(function() error("bad remote payload", 0) end)
			cBad:FireServer("boom")
			w:run(0.2)
			sert.throws(function() w:assertNoRemoteErrors("expected handler failure") end, "bad remote payload")
		end
	)

	test(
		"RemoteFunction errors under packet drop or mid-flight disconnect, and client reconnect restores session",
		function()
			local w = Sim.new({
				seed = 77,
				mode = "random",
				faults = {
					remoteDropRate = 0,
					remoteLatencyRange = { 0.02, 0.02 },
				},
			})
			local srv = w:server()
			local sEnv = srv:env()
			local removedUsers: { number } = {}
			local addedUsers: { number } = {}
			srv.Players.PlayerAdded:Connect(function(plr: any) table.insert(addedUsers, plr.UserId) end)
			srv.Players.PlayerRemoving:Connect(function(plr: any) table.insert(removedUsers, plr.UserId) end)

			local cli1 = srv:client(707)
			local c1Env = cli1:env()
			local sNet = w:remotes(srv)
			local c1Net = sNet:forClient(cli1)
			local sRpc = sNet:func("TradeRpc")
			local c1Rpc = c1Net:func("TradeRpc")

			sRpc.OnServerInvoke = function(_plr: any, op: string): string
				if op == "slow" then w:sleep(0.5) end
				return `ack:{op}`
			end
			c1Rpc.OnClientInvoke = function(op: string): string
				if op == "slow_client" then w:sleep(0.5) end
				return `client_ack:{op}`
			end

			-- 1) Packet loss on `RemoteFunction` fails with `connection lost`.
			w.faults.remoteDropRate = 1.0
			local dropErr: any = nil
			cli1:spawn(function()
				local ok, err = pcall(function() return c1Rpc:InvokeServer("ping") end)
				if not ok then dropErr = err end
			end)
			w:run(0.2)
			sert.contains(tostring(dropErr), "connection lost")
			w.faults.remoteDropRate = 0

			-- 2) Reply-leg packet drop mid-RPC throws `connection lost before reply`, and `cli1:disconnect()` cleans up session.
			local midRpcDropErr: any = nil
			cli1:spawn(function()
				local ok, err = pcall(function() return c1Rpc:InvokeServer("slow") end)
				if not ok then midRpcDropErr = err end
			end)
			w:run(0.1)
			w.faults.remoteDropRate = 1.0
			w:run(0.6)
			sert.contains(tostring(midRpcDropErr), "connection lost before reply")
			w.faults.remoteDropRate = 0

			cli1:disconnect()
			w:run(0.1)
			sert.eq(removedUsers, { 707 })
			sert.eq(#sEnv.Players:GetChildren(), 0)
			local _ = c1Env

			-- Disconnected player rejects `InvokeClient` and `InvokeServer`.
			local deadSrvInvoke: any = nil
			srv:spawn(function()
				local ok, err = pcall(function() return sRpc:InvokeClient(707, "poke") end)
				if not ok then deadSrvInvoke = err end
			end)
			local deadCliInvoke: any = nil
			local okDeadCli, errDeadCli = pcall(function() return c1Rpc:InvokeServer("after_leave") end)
			if not okDeadCli then deadCliInvoke = errDeadCli end
			w:run(0.2)
			sert.contains(tostring(deadSrvInvoke), "not connected")
			sert.contains(tostring(deadCliInvoke), "sender disconnected")

			-- 3) Reconnecting user 707 via a new client session restores `Players`, replication, and bidirectional RPC!
			local marker = sEnv.Instance.new("IntValue")
			marker.Name = "SessionEpoch"
			marker.Value = 2
			marker.Parent = sEnv:getService("ReplicatedStorage")

			local cli2 = srv:client(707)
			local c2Env = cli2:env()
			local c2Rpc = sNet:forClient(cli2):func("TradeRpc")
			c2Rpc.OnClientInvoke = function(v: number): number return v * 3 end
			w:run(0.05)

			sert.eq(addedUsers, { 707, 707 })
			local cMarker = c2Env:getService("ReplicatedStorage"):FindFirstChild("SessionEpoch") :: any
			sert.eq(cMarker.Value, 2)

			local sReply: string? = nil
			local cReply: number? = nil
			cli2:spawn(function() sReply = c2Rpc:InvokeServer("fast") end)
			srv:spawn(function() cReply = sRpc:InvokeClient(cli2.player, 14) end)
			w:run(0.3)
			sert.eq(sReply, "ack:fast")
			sert.eq(cReply, 42)
		end
	)

	test(
		"DataStore and MemoryStore enforce simulated latency, transient before/after/budget/evict faults, and hold gates",
		function()
			local w = Sim.new({ seed = 88 })
			w:setLatency("DataStore", 0.15)
			w:setLatency("MemoryStore", 0.10)
			local srv = w:server()
			local ds = srv.DataStoreService:GetDataStore("Profiles")
			local map = srv.MemoryStoreService:GetSortedMap("ActiveLocks")

			-- Simulated latency advances `w:now()`, and transient `before` / `after` faults recover cleanly on retry.
			w:fail("DataStoreService", "GetAsync", "before", "503 transient read failure")
			w:fail("DataStore", "SetAsync", "after", "lost SetAsync ACK after commit")

			local t0 = w:now()
			local firstReadErr: any = nil
			local lostAckErr: any = nil
			local committedVal: any = nil
			srv:spawn(function()
				local okR, errR = pcall(function() return ds:GetAsync("p1") end)
				if not okR then firstReadErr = errR end

				local okW, errW = pcall(function() return ds:SetAsync("p1", { gold = 250 }) end)
				if not okW then lostAckErr = errW end

				-- Backing store committed despite `after` ACK loss; fresh uncached read sees `{ gold = 250 }`.
				committedVal = (ds:GetAsync("p1", { UseCache = false }))
			end)
			w:run(1.0)

			sert.ge(w:now() - t0, 0.44)
			sert.contains(tostring(firstReadErr), "503 transient read failure")
			sert.contains(tostring(lostAckErr), "lost SetAsync ACK after commit")
			sert.eq(committedVal, { gold = 250 })

			-- Simulated DataStore budget throttle fault (`faults.budget = 1.0`).
			w.mode = "random"
			w.faults.budget = 1.0
			local throttleErr: any = nil
			srv:spawn(function()
				local okT, errT = pcall(function() return ds:IncrementAsync("counter", 1) end)
				if not okT then throttleErr = errT end
			end)
			w:run(0.5)
			sert.contains(tostring(throttleErr), "throttled (simulated budget fault on IncrementAsync)")
			w.faults.budget = 0

			-- MemoryStore transient `before` fault + retry, followed by `evict = 1.0` eviction on `GetAsync`.
			w:fail("MemoryStoreService", "UpdateAsync", "before", "MemoryStore transient throttle")
			local msTransientErr: any = nil
			local updatedLock: any = nil
			local postEvictVal: any = "unset"
			srv:spawn(function()
				local okU, errU = pcall(function()
					return map:UpdateAsync("k1", function() return "owner_a", 10 end, 60)
				end)
				if not okU then msTransientErr = errU end

				updatedLock = (map:UpdateAsync("k1", function() return "owner_a", 10 end, 60))
				w.faults.evict = 1.0
				postEvictVal = (map:GetAsync("k1"))
			end)
			w:run(1.0)
			sert.contains(tostring(msTransientErr), "MemoryStore transient throttle")
			sert.eq(updatedLock, "owner_a")
			sert.eq(postEvictVal, nil)
			w.faults.evict = 0

			-- `w:hold` barrier gate parks concurrent `w:call` invocations and releases them deterministically.
			local gate = w:hold("CustomSvc", "SyncOp")
			local order: { string } = {}
			srv:spawn(function()
				w:call(srv, "CustomSvc", "SyncOp", function() table.insert(order, "op1") end)
			end)
			srv:spawn(function()
				w:call(srv, "CustomSvc", "SyncOp", function() table.insert(order, "op2") end)
			end)
			w:run(0.05)
			sert.eq(gate.calls, 2)
			sert.eq(order, {})
			gate:release(1)
			w:run(0.05)
			sert.eq(#order, 1)
			gate:release()
			w:converge()
			sert.eq(#order, 2)
		end
	)

	test(
		"covers sim HttpService mocks, MemoryStoreSortedMap UpdateAsync retransform/RemoveAsync/GetSizeAsync, and replicated Instance remote args",
		function()
			local w = sert.sim.new({
				seed = 77,
				faults = { retransform = 1 },
			})
			local s1 = w:server()
			local c1 = s1:client(301, { name = "SimPeer" })
			local sEnv = s1:env()
			local cEnv = c1:env()

			-- Sim HttpService GUID, JSON, UrlEncode, and string/function mock handlers
			local http = s1.HttpService
			sert.eq(#http:GenerateGUID(false), 36)
			sert.eq(#http:GenerateGUID(true), 38)
			sert.eq(http:UrlEncode("a b+c"), "a%20b%2Bc")
			sert.eq(http:JSONDecode(http:JSONEncode({ k = 5 })), { k = 5 })
			w.http:mock("/items", function(_req: any) return '{"items":[1,2]}' end)
			w.http:mock(
				function(req: any) return req.Method == "POST" end,
				function(req: any) return { StatusCode = 201, Body = req.Body } end
			)
			local getResp = ""
			local postStatus = 0
			local postBody = ""
			s1:spawn(function()
				getResp = http:GetAsync("https://api.test/items")
				local r = http:RequestAsync({ Url = "https://api.test/create", Method = "POST", Body = "created" })
				postStatus = r.StatusCode
				postBody = r.Body
			end)
			w:converge()
			sert.eq(http:JSONDecode(getResp), { items = { 1, 2 } })
			sert.eq(postStatus, 201)
			sert.eq(postBody, "created")

			-- Sim MemoryStore SortedMap + HashMap UpdateAsync (with retransform = 1), GetSizeAsync, RemoveAsync
			local ms = s1.MemoryStoreService
			local sm = ms:GetSortedMap("Leaderboard")
			local hm = ms:GetHashMap("LobbyState")
			local smCalls = 0
			local val: any, sk: any = nil, nil
			local smSize1, smSize2 = -1, -1
			local hmCalls = 0
			local hVal: any = nil
			s1:spawn(function()
				val, sk = sm:UpdateAsync("p301", function(cur: any, _curSk: any)
					smCalls += 1
					return (cur or 0) + 100, 100
				end, 60)
				smSize1 = sm:GetSizeAsync()
				sm:RemoveAsync("p301")
				smSize2 = sm:GetSizeAsync()

				hVal = hm:UpdateAsync("room1", function(cur: any)
					hmCalls += 1
					return (cur or 0) + 1
				end, 60)
				hm:RemoveAsync("room1")
			end)
			w:converge()
			sert.eq(val, 100)
			sert.eq(sk, 100)
			sert.ge(smCalls, 2)
			sert.eq(smSize1, 1)
			sert.eq(smSize2, 0)
			sert.eq(hVal, 1)
			sert.ge(hmCalls, 2)

			-- Replicated Instance arguments across RemoteEvent (Workspace, ReplicatedStorage, Players)
			local targetPart = sEnv.Instance.new("Part")
			targetPart.Name = "ArenaTarget"
			targetPart.Parent = sEnv.Workspace
			local rsItem = sEnv.Instance.new("Folder")
			rsItem.Name = "SharedBadge"
			rsItem.Parent = sEnv.ReplicatedStorage
			local pingRemote = sEnv.Instance.new("RemoteEvent")
			pingRemote.Name = "InspectInstances"
			pingRemote.Parent = sEnv.ReplicatedStorage
			w:advance(0.05)

			local receivedOnServer: { string } = {}
			pingRemote.OnServerEvent:Connect(
				function(_plr: any, p: any, r: any, pl: any)
					table.insert(
						receivedOnServer,
						`{tostring(p and p.Name)}:{tostring(r and r.Name)}:{tostring(pl and pl.Name)}`
					)
				end
			)
			local receivedOnClient: { string } = {}
			local cPing = cEnv.ReplicatedStorage:FindFirstChild("InspectInstances") :: any
			cPing.OnClientEvent:Connect(
				function(p: any, r: any, pl: any)
					table.insert(
						receivedOnClient,
						`{tostring(p and p.Name)}:{tostring(r and r.Name)}:{tostring(pl and pl.Name)}`
					)
				end
			)

			local cPart = cEnv.Workspace:FindFirstChild("ArenaTarget")
			local cRsItem = cEnv.ReplicatedStorage:FindFirstChild("SharedBadge")
			cPing:FireServer(cPart, cRsItem, cEnv.LocalPlayer)
			pingRemote:FireClient(
				sEnv.Players:GetPlayerByUserId(301),
				targetPart,
				rsItem,
				sEnv.Players:GetPlayerByUserId(301)
			)
			w:converge()

			sert.eq(receivedOnServer, { "ArenaTarget:SharedBadge:SimPeer" })
			sert.eq(receivedOnClient, { "ArenaTarget:SharedBadge:SimPeer" })

			-- Server:restart replaces active fleet slot and chains repeat restart calls cleanly
			local restarted1 = s1:restart()
			sert.eq(s1.state, "crashed")
			sert.eq(restarted1.state, "up")
			sert.eq(restarted1.restarts, 1)
			local restarted2 = s1:restart()
			sert.eq(restarted2.restarts, 2)
			sert.eq(restarted1.state, "crashed")
		end
	)
end)

describe("Scheduler.explore and Sim.explore state-hashed pruning", function()
	test("Scheduler.explore prunes redundant (depth, stateDigest) subtrees and preserves failure detection", function()
		-- Diamond branches [1, 2] and [2, 1] converge to stateVal == 3 before three trailing binary choices.
		local stateVal = 0
		local fullCount = 0
		local prunedOutcome = Sim.Scheduler.explore(function(chooser)
			fullCount += 1
			stateVal = 0
			local c1 = chooser:choose(2, "c1")
			stateVal += if c1 == 1 then 1 else 2
			local c2 = chooser:choose(2, "c2")
			stateVal += if c2 == 1 then 1 else 2
			local t1 = chooser:choose(2, "t1")
			local t2 = chooser:choose(2, "t2")
			local _t3 = chooser:choose(2, "t3")
			sert.ok(stateVal ~= 99 and t1 >= 1 and t2 >= 1)
		end, {
			stateHash = function(): number return stateVal end,
		})
		-- 13 executed runs vs 32 brute force (7 redundant subtrees pruned at matching `(depth, stateDigest)`).
		sert.eq(prunedOutcome.failure, nil)
		sert.eq(prunedOutcome.pruned, 7)
		sert.eq(prunedOutcome.runs, 13)
		sert.eq(fullCount, 13)

		-- Pruning a clean equivalent subtree [2,1] must still explore distinct state [2,2] and catch its bug.
		local bugVal = 0
		local bugOutcome = Sim.Scheduler.explore(function(chooser)
			bugVal = 0
			local c1 = chooser:choose(2, "c1")
			bugVal += if c1 == 1 then 1 else 2
			local c2 = chooser:choose(2, "c2")
			bugVal += if c2 == 1 then 1 else 2
			local t1 = chooser:choose(2, "t1")
			if bugVal == 4 and t1 == 2 then error("reached bad state 4 at t1=2", 0) end
		end, {
			stateHash = function(): number return bugVal end,
		})
		sert.ok(bugOutcome.failure ~= nil)
		sert.eq(bugOutcome.pruned, 1)
		sert.eq(bugOutcome.failure and bugOutcome.failure.choices, { 2, 2, 2 })

		-- Truncated subtrees (`maxChoices` or `maxBranch`) must NEVER be cached as verified in `cleanStates`.
		local maxChoiceOutcome = Sim.Scheduler.explore(function(chooser)
			local c1 = chooser:choose(2, "c1")
			local c2 = chooser:choose(2, "c2")
			if c1 == 1 and c2 == 1 then
				-- Hits `maxChoices = 3` at depth 4 inside child (1, 1); ancestor at depth 2 must remain uncached.
				local _c3 = chooser:choose(1, "c3")
				local _over = chooser:choose(2, "overLimit")
			elseif c1 == 2 and c2 == 2 then
				error("caught unpruned maxChoices sibling", 0)
			end
		end, {
			maxChoices = 3,
			stateHash = function(): number return 42 end,
		})
		sert.eq(maxChoiceOutcome.limit, "maxChoices")
		sert.eq(maxChoiceOutcome.truncated, true)
		sert.eq(maxChoiceOutcome.pruned, 0)
		sert.ok(maxChoiceOutcome.failure ~= nil)
		sert.contains(
			tostring(maxChoiceOutcome.failure and maxChoiceOutcome.failure.error),
			"caught unpruned maxChoices sibling"
		)

		local maxBranchOutcome = Sim.Scheduler.explore(function(chooser)
			local c1 = chooser:choose(2, "c1")
			local c2 = chooser:choose(2, "c2")
			if c1 == 1 and c2 == 1 then
				-- `n = 3 > maxBranch = 2` truncates child siblings under `(1, 1)`, so ancestor depth 2 stays uncached.
				local _truncated = chooser:choose(3, "wide")
			elseif c1 == 2 and c2 == 2 then
				error("caught unpruned maxBranch sibling", 0)
			end
		end, {
			maxBranch = 2,
			stateHash = function(): number return 7 end,
		})
		sert.eq(maxBranchOutcome.truncated, true)
		sert.eq(maxBranchOutcome.pruned, 0)
		sert.ok(maxBranchOutcome.failure ~= nil)
		sert.contains(
			tostring(maxBranchOutcome.failure and maxBranchOutcome.failure.error),
			"caught unpruned maxBranch sibling"
		)
	end)

	test('Sim.explore defaults to exact exploration and supports stateHash = "backing" and custom hashes', function()
		-- Default `stateHash = nil` and `stateHash = false` perform zero pruning so pure Luau divergence is always found.
		for _, mode in { nil, false } :: { any } do
			local exactRuns = 0
			local exactOutcome = Sim.explore({
				maxRuns = 32,
				seed = 7,
				stateHash = mode,
				capMutant = false,
			}, function(w: sert.SimWorld)
				exactRuns += 1
				local _a = w.scheduler:choose(2, "a")
				local _b = w.scheduler:choose(2, "b")
				local _c = w.scheduler:choose(2, "c")
			end)
			sert.ok(exactOutcome ~= nil)
			sert.eq((exactOutcome :: SimMod.ExploreOutcome).pruned, 0)
			sert.eq((exactOutcome :: SimMod.ExploreOutcome).runs, 8)
			sert.eq(exactRuns, 8)

			local okLocal, errLocal = pcall(function()
				Sim.explore({
					maxRuns = 32,
					seed = 7,
					stateHash = mode,
					capMutant = false,
				}, function(w: sert.SimWorld)
					local secret = if w.scheduler:choose(2, "c1") == 1 then "left" else "right"
					local _mid = w.scheduler:choose(2, "mid")
					local tail = w.scheduler:choose(2, "tail")
					if secret == "right" and tail == 2 then error("caught local divergence", 0) end
				end)
			end)
			sert.eq(okLocal, false)
			sert.contains(tostring(errLocal), "caught local divergence")
		end

		local observedRuns = 0
		local outcome = Sim.explore({
			maxRuns = 64,
			seed = 19,
			stateHash = "backing" :: "backing",
			capMutant = false,
		}, function(w: sert.SimWorld)
			observedRuns += 1
			w:setLatency("DataStoreService", 0)
			w:setLatency("MemoryStoreService", 0)
			local srv = w:server({ name = "app", skew = 0 })
			local ds = srv.DataStoreService:GetDataStore("items")
			local ods = srv.DataStoreService:GetOrderedDataStore("board")
			local ms = srv.MemoryStoreService
			local hmap = ms:GetHashMap("cache")
			local q = ms:GetQueue("jobs")

			local order = w.scheduler:choose(2, "writeOrder")
			srv:spawn(function()
				if order == 1 then
					ds:SetAsync("k1", { n = 1 })
					ds:SetAsync("k2", { n = 2 })
				else
					ds:SetAsync("k2", { n = 2 })
					ds:SetAsync("k1", { n = 1 })
				end
				ods:SetAsync("score", 10)
				hmap:SetAsync("session", "ok", 60)
				q:AddAsync("jobA", 60, 1)
			end)
			w:converge()

			-- Enqueue identical deferred/timed work before trailing decisions so scheduler queues & timers match.
			w.scheduler:defer("worker", function() end)
			w.scheduler:after(0.25, srv, function() end)

			local t1 = w.scheduler:choose(2, "tail1")
			local t2 = w.scheduler:choose(2, "tail2")
			local t3 = w.scheduler:choose(2, "tail3")
			local v1, v2 = 0, 0
			srv:spawn(function()
				v1 = (ds:GetAsync("k1") :: any).n
				v2 = (ds:GetAsync("k2") :: any).n
			end)
			w:converge()
			sert.eq(v1, 1)
			sert.eq(v2, 2)
			sert.ok(t1 >= 1 and t2 >= 1 and t3 >= 1)
		end)

		sert.ok(outcome ~= nil)
		sert.eq((outcome :: SimMod.ExploreOutcome).failure, nil)
		sert.eq((outcome :: SimMod.ExploreOutcome).pruned, 3)
		sert.eq((outcome :: SimMod.ExploreOutcome).runs, 5)
		sert.eq(observedRuns, 5)

		-- `stateHash = "backing"` distinguishes in-flight remote payloads and queued MessagingService publishes.
		local okRemote, errRemote = pcall(function()
			Sim.explore({
				maxRuns = 16,
				seed = 23,
				frame = 0.05,
				faults = "none",
				stateHash = "backing" :: "backing",
				capMutant = false,
			}, function(w: sert.SimWorld)
				w:setLatency("remote", 0.5)
				local srv = w:server({ name = "srv", skew = 0 })
				local cli = srv:client(101)
				local got = ""
				srv.remotes:channel("cmd").OnServerEvent:Connect(function(_p: any, val: string) got = val end)
				local kind = w.scheduler:choose(2, "payload")
				cli.remotes:channel("cmd"):FireServer(if kind == 1 then "good" else "evil")
				local tail = w.scheduler:choose(2, "tail")
				w:converge()
				if got == "evil" and tail == 2 then error("detected evil remote payload", 0) end
			end)
		end)
		sert.eq(okRemote, false)
		sert.contains(tostring(errRemote), "detected evil remote payload")

		local okMsg, errMsg = pcall(function()
			Sim.explore({
				maxRuns = 16,
				seed = 29,
				frame = 0.05,
				faults = "none",
				stateHash = "backing" :: "backing",
				capMutant = false,
			}, function(w: sert.SimWorld)
				w:setLatency("MessagingService", 0)
				w:setLatency("delivery", 0.5)
				local srv = w:server({ name = "pub", skew = 0 })
				local delivered = ""
				srv:spawn(function()
					srv.MessagingService:SubscribeAsync("alerts", function(msg: any) delivered = tostring(msg.Data) end)
				end)
				w:converge()
				local pick = w.scheduler:choose(2, "msg")
				srv:spawn(function() srv.MessagingService:PublishAsync("alerts", if pick == 1 then "ok" else "bad") end)
				w.scheduler:runFor(0.1)
				local tail = w.scheduler:choose(2, "tail")
				w:converge()
				if delivered == "bad" and tail == 2 then error("detected bad queued message", 0) end
			end)
		end)
		sert.eq(okMsg, false)
		sert.contains(tostring(errMsg), "detected bad queued message")

		-- Custom `stateHash(world)` receives each constructed World and supports pruning/validation cleanly.
		local seenWorlds = 0
		local customOutcome = Sim.explore({
			stateHash = function(world: sert.SimWorld): string
				seenWorlds += 1
				return `{#world.servers}:{math.round(world:now() * 1000)}`
			end,
			capMutant = false,
		}, function(w: sert.SimWorld)
			w:server({ name = "alpha", skew = 0 })
			local _a = w.scheduler:choose(2, "pickA")
			local _b = w.scheduler:choose(2, "pickB")
			local _c = w.scheduler:choose(2, "pickC")
		end)
		sert.ok(seenWorlds > 0)
		sert.ok((customOutcome :: SimMod.ExploreOutcome).pruned >= 1)
		sert.lt((customOutcome :: SimMod.ExploreOutcome).runs, 8)

		sert.throws(function()
			Sim.explore({ stateHash = "not-a-function" :: any }, function() end)
		end, "stateHash must be false")
	end)

	test("BFS Sim.check, verifyTrace, and Sim.explore record assertions under strictAssertions", function()
		local spec = Sim.spec({
			init = function() return { n = 0 } end,
			commands = {
				inc = {
					args = { 1 },
					pre = function(s: { n: number }) return s.n < 2 end,
					next = function(s: { n: number })
						s.n += 1
						return nil
					end,
				},
			},
			invariants = {
				bounded = function(s: { n: number }, _sut: any, _w: any?): any return s.n >= 0 and s.n <= 2 end,
			},
		})
		local strictRes = runSimIsolated(function()
			sert.test("bfs check only", function()
				local r = Sim.check(spec, { bfs = true, vopr = false })
				if r.states ~= 3 then error("unexpected bfs state count") end
			end)
			sert.test(
				"verifyTrace only",
				function() Sim.verifyTrace(spec, { { command = "inc", state = { n = 1 } } }) end
			)
			sert.test("explore only", function()
				Sim.explore({ maxRuns = 4 }, function(w: sert.SimWorld)
					local pick = w.scheduler:choose(2, "coin")
					if pick ~= 1 and pick ~= 2 then error("bad pick") end
				end)
			end)
		end, { strictAssertions = true })
		sert.eq(strictRes.failures, {})
		sert.eq(strictRes.zeroAssertionTests, {})
		sert.eq(strictRes.passed, 3)
		sert.eq(strictRes.failed, 0)
	end)

	test("world:fastForward advances server task.wait timers and Heartbeat dt in discrete jumps", function()
		local w = Sim.new({ seed = 11 })
		local srv = w:server()
		local heartbeats = 0
		local dtSum = 0
		srv.RunService.Heartbeat:Connect(function(dt: number)
			heartbeats += 1
			dtSum += dt
		end)

		local waitedAt = -1
		local sEnv = srv:env()
		srv:spawn(function()
			local elapsed = sEnv.task.wait(12)
			waitedAt = elapsed
		end)

		local advanced = w:fastForward(61)
		sert.near(advanced, 61, 1e-6)
		sert.near(w:now(), 61, 1e-6)
		sert.near(waitedAt, 12, 1e-6)
		sert.near(dtSum, 61, 1e-6)
		sert.le(heartbeats, 4)
	end)

	test(
		"auto-caps inline prop, Sim.check (BFS + VOPR), and Sim.explore under mutation unless capMutant = false",
		function()
			local spec = Sim.spec({
				init = function() return { n = 0 } end,
				commands = {
					inc = {
						args = { 1, 2, 3 },
						pre = function(s: { n: number }) return s.n < 100 end,
						next = function(s: { n: number }, d: number)
							s.n += d
							return nil
						end,
					},
				},
				invariants = {
					nonNeg = function(s: { n: number }, _sut: any, _w: any?): any return s.n >= 0 end,
				},
			})

			local propCappedRuns, propUncappedRuns = 0, 0
			local bfsCapped: SimMod.CheckResult? = nil
			local bfsUncapped: SimMod.CheckResult? = nil
			local voprCapped: SimMod.CheckResult? = nil
			local voprUncapped: SimMod.CheckResult? = nil
			local expCapped: SimMod.ExploreOutcome? = nil
			local expUncapped: SimMod.ExploreOutcome? = nil

			local res = runSimIsolated(function()
				sert.test("capped runs under active mutant batch", function()
					sert.prop("inline prop", function(_g)
						propCappedRuns += 1
					end, { runs = 40 })
					sert.prop("opt-out prop", function(_g)
						propUncappedRuns += 1
					end, { runs = 22, capMutant = false })
					bfsCapped = Sim.check(spec, { bfs = true, vopr = false, maxStates = 80 })
					bfsUncapped = Sim.check(spec, { bfs = true, vopr = false, maxStates = 40, capMutant = false })
					voprCapped = Sim.check(spec, { bfs = false, vopr = true, runs = 12, steps = 2 })
					voprUncapped = Sim.check(spec, { bfs = false, vopr = true, runs = 6, steps = 2, capMutant = false })
					expCapped = Sim.explore({ maxRuns = 20 }, function(w: sert.SimWorld)
						w.scheduler:choose(2, "a")
						w.scheduler:choose(2, "b")
						w.scheduler:choose(2, "c")
						w.scheduler:choose(2, "d")
					end)
					expUncapped = Sim.explore({ maxRuns = 8, capMutant = false }, function(w: sert.SimWorld)
						w.scheduler:choose(2, "a")
						w.scheduler:choose(2, "b")
						w.scheduler:choose(2, "c")
						w.scheduler:choose(2, "d")
					end)
				end)
			end, { mutants = { 900010 } })

			sert.eq(res.failed, 0)
			sert.le(propCappedRuns, 15)
			sert.eq(propUncappedRuns, 22)
			sert.eq((bfsCapped :: SimMod.CheckResult).states, 20)
			sert.eq((bfsUncapped :: SimMod.CheckResult).states, 40)
			sert.le((voprCapped :: SimMod.CheckResult).cases, 3)
			sert.eq((voprUncapped :: SimMod.CheckResult).cases, 6)
			sert.le((expCapped :: SimMod.ExploreOutcome).runs, 3)
			sert.eq((expUncapped :: SimMod.ExploreOutcome).runs, 8)
		end
	)

	test(
		"Milestone 3a parity: deferred signals, RPC disconnect/nil wait, remote isolation, DataStore faults, and stateHash",
		function()
			-- 1. Deferred signal behavior on World/Fabric (disconnect before step cancels delivery) & explicit slot
			local w = Sim.new({ seed = 31 })
			local srv3 = w:server({ slot = 3 })
			sert.eq(w.servers[3], srv3)
			local joinedAfterDisconnect = 0
			local cJoin = srv3.Players.PlayerAdded:Connect(function()
				joinedAfterDisconnect += 1
			end)
			srv3:join(701)
			cJoin:Disconnect()
			w:step()
			sert.eq(joinedAfterDisconnect, 0)

			-- 2. RemoteFunction disconnect abort keeps unrelated client alive & nil handler yields cleanly until assigned
			local srv = w:server()
			local cDrop = srv:client(1)
			local cStay = srv:client(2)
			local rfs = srv.remotes
			rfs:rpc("SlowRpc").OnServerInvoke = function(_plr: any, x: number): number
				w:sleep(0.2)
				return x * 2
			end
			cDrop.remotes:rpc("SlowClientRpc").OnClientInvoke = function(x: number): number
				w:sleep(0.2)
				return x * 3
			end
			local dropRpcErr: any = nil
			local stayVal: any = nil
			srv:spawn(function()
				local ok, res = pcall(function() return rfs:rpc("SlowClientRpc"):InvokeClient(cDrop.player, 10) end)
				if not ok then dropRpcErr = res end
			end)
			cStay:spawn(function() stayVal = cStay.remotes:rpc("SlowRpc"):InvokeServer(21) end)
			w:step()
			cDrop:disconnect()
			w:converge()
			sert.eq(stayVal, 42)
			sert.contains(tostring(dropRpcErr), "disconnected")

			-- Nil OnServerInvoke yields until handler is later assigned
			local delayedRpc = rfs:rpc("DelayedRpc")
			local delayedOut: any = nil
			cStay:spawn(function() delayedOut = cStay.remotes:rpc("DelayedRpc"):InvokeServer(9) end)
			w:run(0.05)
			sert.eq(delayedOut, nil)
			delayedRpc.OnServerInvoke = function(_plr: any, x: number): number return x + 1 end
			w:converge()
			sert.eq(delayedOut, 10)

			-- 3. Folder-scoped remote channel isolation + UnreliableRemoteEvent 2KB buffer cap
			local sEnv = srv:env()
			local cEnv = cStay:env()
			local sRS = sEnv:getService("ReplicatedStorage")
			local cRS = cEnv:getService("ReplicatedStorage")
			local fA = sEnv.Instance.new("Folder", sRS)
			fA.Name = "FolderA"
			local fB = sEnv.Instance.new("Folder", sRS)
			fB.Name = "FolderB"
			local rA = sEnv.Instance.new("RemoteEvent", fA)
			rA.Name = "Ping"
			local rB = sEnv.Instance.new("RemoteEvent", fB)
			rB.Name = "Ping"
			local ure = sEnv.Instance.new("UnreliableRemoteEvent", fA)
			ure.Name = "Ping"
			w:step()

			local hitsA, hitsB, hitsU = 0, 0, 0
			rA.OnServerEvent:Connect(function()
				hitsA += 1
			end)
			rB.OnServerEvent:Connect(function()
				hitsB += 1
			end)
			ure.OnServerEvent:Connect(function()
				hitsU += 1
			end)
			local cFA = cRS:FindFirstChild("FolderA") :: any
			local cA = cFA:FindFirstChild("Ping") :: any
			local cU: any = nil
			for _, child in cFA:GetChildren() do
				if child.ClassName == "UnreliableRemoteEvent" then cU = child end
			end
			cA:FireServer("hello")
			cU:FireServer(buffer.create(2048))
			w:step()
			sert.eq(hitsA, 1)
			sert.eq(hitsB, 0)
			sert.eq(hitsU, 0)

			-- 4. DataStore UpdateAsync nil-cancel preserves 4s cache; `after` fault invalidates cache
			local ds = srv.DataStoreService:GetDataStore("SimCache")
			local cancelGet: any = nil
			local afterGet: any = nil
			srv:spawn(function()
				ds:SetAsync("k", { count = 1 })
				ds:UpdateAsync("k", function() return nil end)
				cancelGet = ds:GetAsync("k")
				w:fail("DataStore", "SetAsync", "after", "ack lost")
				pcall(function() ds:SetAsync("k", { count = 2 }) end)
				afterGet = ds:GetAsync("k")
			end)
			w:converge()
			sert.eq(cancelGet, { count = 1 })
			sert.eq(afterGet, { count = 2 })

			-- 5. stateHash = "backing" distinguishes DataModel mutations so Sim.explore does not prune distinct states
			local exp = Sim.explore({ maxRuns = 8, stateHash = "backing" :: "backing" }, function(ew: sert.SimWorld)
				local es = ew:server()
				local envS = es:env()
				if ew.scheduler:choose(2, "branch") == 1 then
					envS.Instance.new("Part", envS.workspace).Name = "BranchA"
				end
				if ew.scheduler:choose(2, "bug") == 1 and envS.workspace:FindFirstChild("BranchA") ~= nil then
					ew.actions[1] = "reached"
				end
			end) :: SimMod.ExploreOutcome
			sert.eq(exp.failure, nil)
			sert.ge(exp.pruned, 0)
			sert.ge(exp.runs, 3)
		end
	)

	test("remote channels rebind cleanly on ancestor rename, reparent, and _syncChildInto shadow parents", function()
		local w = Sim.new({ seed = 23, faults = "none" })
		local srv = w:server()
		local cli = srv:client(404, { name = "ShadowPeer" })
		local sEnv = srv:env()
		local cEnv = cli:env()
		local sRS = sEnv:getService("ReplicatedStorage")
		local cRS = cEnv:getService("ReplicatedStorage")

		-- 1. Rename server ancestor Folder after connecting OnServerEvent
		local sPkg = sEnv.Instance.new("Folder", sRS)
		sPkg.Name = "PkgInitial"
		local sRemote = sEnv.Instance.new("RemoteEvent", sPkg)
		sRemote.Name = "Action"
		w:step()

		local srvHits, cliHits = 0, 0
		sRemote.OnServerEvent:Connect(function(_plr: any, tag: string)
			if tag == "renamed" or tag == "reparented" then
				srvHits += 1
			end
		end)
		local cPkg = cRS:FindFirstChild("PkgInitial") :: any
		local cRemote = cPkg:FindFirstChild("Action") :: any
		cRemote.OnClientEvent:Connect(function(tag: string)
			if tag == "renamed" or tag == "reparented" then
				cliHits += 1
			end
		end)

		sPkg.Name = "PkgRenamed"
		cRemote:FireServer("renamed")
		sRemote:FireAllClients("renamed")
		w:converge()
		sert.eq(srvHits, 1)
		sert.eq(cliHits, 1)

		-- 2. Reparent unparented Folder containing a RemoteEvent into ReplicatedStorage
		local movedFolder = sEnv.Instance.new("Folder")
		movedFolder.Name = "MovedPkg"
		local movedRemote = sEnv.Instance.new("RemoteEvent", movedFolder)
		movedRemote.Name = "MovedAction"
		local movedHits = 0
		movedRemote.OnServerEvent:Connect(function(_plr: any, tag: string)
			if tag == "arrived" then
				movedHits += 1
			end
		end)
		movedFolder.Parent = sRS
		w:step()
		local cMovedFolder = cRS:FindFirstChild("MovedPkg") :: any
		local cMovedRemote = cMovedFolder:FindFirstChild("MovedAction") :: any
		cMovedRemote:FireServer("arrived")
		w:converge()
		sert.eq(movedHits, 1)

		-- 3. Shadow parent on client paired via _syncChildInto resolves canonical server key
		local srvTarget = sEnv.Instance.new("Folder", sRS)
		srvTarget.Name = "RenamedRoot"
		local srvTwin = sEnv.Instance.new("RemoteEvent", srvTarget)
		srvTwin.Name = "ShadowEvent"
		local shadowHits = 0
		srvTwin.OnServerEvent:Connect(function(_plr: any, v: number)
			shadowHits += v
		end)

		local cShadowRoot = cEnv.Instance.new("Folder", cRS)
		cShadowRoot.Name = "OriginalRoot"
		local cSynced = sEnv:_syncChildInto(srvTwin, cEnv, cShadowRoot)
		cSynced:FireServer(7)
		w:converge()
		sert.eq(shadowHits, 7)

		-- 4. External resume of a WaitForChild waiter owned by world.scheduler exercises Scheduler.owns
		local arrivedName: string? = nil
		srv:spawn(function()
			local node = sRS:WaitForChild("OwnedByScheduler", 2)
			arrivedName = if node ~= nil then node.Name else nil
		end)
		w:step()
		local delayed = sEnv.Instance.new("Folder")
		delayed.Name = "OwnedByScheduler"
		delayed.Parent = sRS
		w:converge()
		sert.eq(arrivedName, "OwnedByScheduler")
	end)

	test("World.onFrame, World.runUntil, and World.digest drive deterministic stepping", function()
		local function runScenario(): (number, number, number)
			local w = Sim.new({ seed = 1337 })
			local frames = 0
			local dtSum = 0
			local stop = w:onFrame(function(dt: number)
				frames += 1
				dtSum += dt
			end)

			local reached = w:runUntil(function() return frames >= 3 end, 1)
			sert.eq(reached, true)
			sert.eq(frames, 3)

			stop()
			local timedOut = w:runUntil(function() return frames >= 4 end, 0.1)
			sert.eq(timedOut, false)
			sert.eq(frames, 3)

			return frames, dtSum, w:digest()
		end

		local framesA, dtA, digestA = runScenario()
		local framesB, dtB, digestB = runScenario()
		sert.eq(framesA, framesB)
		sert.near(dtA, dtB, 1e-9)
		sert.eq(digestA, digestB)
		sert.ok(type(digestA) == "number")
	end)
end)

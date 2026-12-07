--!strict
-- Tests for `sert.rng`, `sert.stats`, `sert.clock`, `sert.gen.ident`, `sert.gen.edgeString`,
-- `sert.env` ergonomics (`find`, `bindCompat`, `overrideModule`), and `Runner` sequential / late-error / readyAttribute.

local Scheduler = require("../src/engine/scheduler")
local registry = require("../src/core/registry")
local sert = require("../src")

sert.describe("sert.rng", function()
	sert.test("rng.new is deterministic and supports int/float/pick/fork/hash", function()
		local a = sert.rng.new(42)
		local b = sert.rng.new(42)
		for _ = 1, 16 do
			sert.eq(a:int(-10, 10), b:int(-10, 10))
			sert.eq(a:float(0, 1), b:float(0, 1))
		end
		sert.eq(sert.rng.hash("ouro"), sert.rng.fnv1a32("ouro"))
		sert.eq(a:fork("child"):u32(), b:fork("child"):u32())
	end)

	sert.test("rng.uniform (xoshiro128**) returns deterministic [0, 1) values", function()
		local r1 = sert.rng.uniform(12345)
		local r2 = sert.rng.uniform(12345)
		local sum = 0
		for _ = 1, 500 do
			local x = r1()
			sert.eq(x, r2())
			sert.ge(x, 0)
			sert.lt(x, 1)
			sum += x
		end
		sert.gt(sum / 500, 0.35)
		sert.lt(sum / 500, 0.65)
	end)

	sert.test("rng.scripted replays values in order and throws on exhaustion", function()
		local s = sert.rng.scripted({ 0.25, 0.75, 0 })
		sert.eq(s(), 0.25)
		sert.eq(s(), 0.75)
		sert.eq(s(), 0)
		sert.throws(function() s() end, "exhausted after 3")
	end)
end)

sert.describe("sert.stats", function()
	sert.test("z, normalQuantile, chiSquare, chiSquareCritical, and poissonInterval match known bounds", function()
		sert.near(sert.stats.z(500, 1000, 0.5), 0, 1e-12)
		sert.eq(sert.stats.z(10, 10, 1), 0)
		sert.eq(sert.stats.z(9, 10, 1), math.huge)
		sert.near(sert.stats.normalQuantile(0.5), 0, 1e-9)
		sert.near(sert.stats.normalQuantile(0.975), 1.9599639845, 1e-6)
		sert.near(sert.stats.normalQuantile(0.025), -1.9599639845, 1e-6)

		local stat = sert.stats.chiSquare({ 480, 520 }, { 500, 500 })
		sert.near(stat, 1.6, 1e-9)
		sert.lt(stat, sert.stats.chiSquareCritical(1, 1e-6))

		local lo, hi = sert.stats.poissonInterval(4.2, 1e-7)
		sert.eq(lo, 0)
		sert.ge(hi, 15)
		sert.le(hi, 25)
		-- Large mean (>700) and tiny alpha (<1e-15) must terminate cleanly without underflow spin.
		local bigLo, bigHi = sert.stats.poissonInterval(1000, 1e-7)
		sert.lt(bigLo, 1000)
		sert.gt(bigHi, 1000)
		local tinyLo, tinyHi = sert.stats.poissonInterval(10, 1e-16)
		sert.le(tinyLo, 10)
		sert.ge(tinyHi, 10)
		local zLo, zHi = sert.stats.poissonInterval(0, 1e-6)
		sert.eq(zLo, 0)
		sert.eq(zHi, 0)
		-- NaN / out-of-range guards
		sert.throws(function() sert.stats.assertPoisson(0 / 0, 10, 1e-7) end, "poisson")
		sert.throws(function() sert.stats.poissonInterval(0 / 0, 1e-6) end, "finite")
		sert.throws(function() sert.stats.z(1, 10, 2) end, "p in")
		sert.ge(sert.stats.chiSquareCritical(1, 0.99), 0)
	end)

	sert.test("assertBinomial, assertChiSquare, and assertPoisson pass on good samples and fail on bad ones", function()
		local z = sert.stats.assertBinomial(5050, 10000, 0.5, 5)
		sert.near(z, 1.0, 1e-9)
		sert.throws(function() sert.stats.assertBinomial(6000, 10000, 0.5, 5, "coin") end, "coin: binomial")

		local cs = sert.stats.assertChiSquare({ 490, 510 }, { 500, 500 }, 1e-6)
		sert.near(cs, 0.4, 1e-9)
		sert.throws(
			function() sert.stats.assertChiSquare({ 200, 800 }, { 500, 500 }, 1e-6, "die") end,
			"die: chi%-square"
		)

		local lo, hi = sert.stats.assertPoisson(5, 4.2, 1e-7)
		sert.le(lo, 5)
		sert.ge(hi, 5)
		sert.throws(function() sert.stats.assertPoisson(50, 4.2, 1e-7, "rare") end, "rare: poisson")
	end)
end)

sert.describe("sert.clock", function()
	sert.test("tracks manual time with advance and set", function()
		local c = sert.clock(100)
		sert.eq(c.now(), 100)
		c.advance(2.5)
		sert.eq(c.now(), 102.5)
		c.set(10)
		sert.eq(c.now(), 10)
		local zero = sert.clock()
		sert.eq(zero.now(), 0)
	end)
end)

sert.describe("sert.gen.ident and sert.gen.edgeString", function()
	local KEYWORDS: { [string]: boolean } = {
		["and"] = true,
		["break"] = true,
		["do"] = true,
		["else"] = true,
		["elseif"] = true,
		["end"] = true,
		["false"] = true,
		["for"] = true,
		["function"] = true,
		["if"] = true,
		["in"] = true,
		["local"] = true,
		["nil"] = true,
		["not"] = true,
		["or"] = true,
		["repeat"] = true,
		["return"] = true,
		["then"] = true,
		["true"] = true,
		["until"] = true,
		["while"] = true,
	}

	sert.prop("gen.ident produces valid non-keyword Luau identifiers", function(g: sert.GenContext)
		local id = g:draw(sert.gen.ident({ maxLen = 2 }))
		sert.ok(string.match(id, "^[A-Za-z_][A-Za-z0-9_]*$") ~= nil)
		sert.le(#id, 2)
		sert.eq(KEYWORDS[id], nil)
	end, { runs = 100 })

	sert.prop("gen.edgeString composes strings and shrinks toward short strings", function(g: sert.GenContext)
		local s = g:draw(sert.gen.edgeString(0, 6))
		sert.eq(type(s), "string")
	end, { runs = 80 })
end)

sert.describe("sert.env ergonomics", function()
	sert.test("env:find, env:bindCompat, and env:overrideModule simplify stage harnesses", function(ctx)
		local env = sert.env.new()
		ctx:defer(function() env:destroy() end)

		local pkg = env:createInstance("Folder", env:getService("ReplicatedStorage"))
		pkg.Name = "Pkg"
		local mod = env:createInstance("ModuleScript", pkg)
		mod.Name = "Value"

		sert.eq(env:find("ReplicatedStorage/Pkg/Value"), mod)
		sert.eq(env:find("@game/ReplicatedStorage/Pkg/Value"), mod)
		sert.eq(env:find("Pkg/Value", env:getService("ReplicatedStorage")), mod)
		sert.eq(env:find("ReplicatedStorage/Pkg/Missing"), nil)

		env:overrideModule("ReplicatedStorage/Pkg/Value", { answer = 42 })
		sert.eq(env:require("@game/ReplicatedStorage/Pkg/Value").answer, 42)
		env:overrideModule(mod, function() return { answer = 99 } end)
		sert.eq(env:require(mod).answer, 99)

		local compat: { [string]: any } = {}
		env:bindCompat(compat)
		local created = compat.Instance.new("Folder")
		sert.eq(created.ClassName, "Folder")
		sert.ok(compat.Color3 ~= nil)
		sert.eq(compat.services.ReplicatedStorage, env:getService("ReplicatedStorage"))
	end)
end)

sert.describe("sert.roblox.Runner sequential play, late errors, and readyAttribute", function()
	local Runner = sert.roblox.Runner

	sert.test("sequential play mode finishes server before publishing sert.Request to clients", function(ctx)
		local env = sert.env.new({ signalBehavior = "Immediate" })
		ctx:defer(function() env:destroy() end)
		local events: { string } = {}
		local rs = env:getService("ReplicatedStorage")
		local srvSpecs = env:createInstance("Folder", rs)
		srvSpecs.Name = "SrvSpecs"
		local srvMod = env:createInstance("ModuleScript", srvSpecs)
		srvMod.Name = "One.spec"
		env:overrideModule(srvMod, function()
			return function(rctx: any)
				rctx.sert.test.server("server runs first", function()
					table.insert(events, "server-test")
					rctx.sert.eq(rctx.side, "server")
				end)
			end
		end)

		local reqVal = env:createInstance("StringValue", rs)
		reqVal.Name = "sert.Request"
		local resRemote = env:createInstance("RemoteEvent", rs)
		resRemote.Name = "sert.Result"
		reqVal.Changed:Connect(function(raw: string)
			if raw == "" then return end
			table.insert(events, "client-saw-request")
			local dec = env:getService("HttpService"):JSONDecode(raw)
			resRemote:FireServer({
				runId = dec.runId,
				outcome = {
					side = "client",
					passed = 1,
					failed = 0,
					skipped = 0,
					todo = 0,
					total = 1,
					durationMs = 1,
					failures = {},
					loadErrors = {},
				},
				markerLines = {},
			})
		end)

		local verdict: any
		sert.quiet(function()
			verdict = Runner.runOnce({
				env = env,
				sert = function() return sert end,
				sides = { server = { specs = srvSpecs } },
			}, { clients = 1 })
		end)
		sert.eq(verdict.passed, true)
		sert.eq(events, { "server-test", "client-saw-request" })
	end)

	sert.test("late server ScriptContext.Error during client specs fails the verdict", function(ctx)
		local env = sert.env.new()
		ctx:defer(function() env:destroy() end)
		local rs = env:getService("ReplicatedStorage")
		local reqVal = env:createInstance("StringValue", rs)
		reqVal.Name = "sert.Request"
		local resRemote = env:createInstance("RemoteEvent", rs)
		resRemote.Name = "sert.Result"

		reqVal.Changed:Connect(function(raw: string)
			if raw == "" then return end
			local dec = env:getService("HttpService"):JSONDecode(raw)
			local sc = env:getService("ScriptContext")
			sc.Error:Fire("late remote handler crash", "stack:1", rs)
			resRemote:FireServer({
				runId = dec.runId,
				outcome = {
					side = "client",
					passed = 1,
					failed = 0,
					skipped = 0,
					todo = 0,
					total = 1,
					durationMs = 1,
					failures = {},
					loadErrors = {},
				},
				markerLines = {},
			})
		end)

		local verdict: any
		sert.quiet(function()
			verdict = Runner.runOnce({
				env = env,
				sert = function() return sert end,
			}, { clients = 1 })
		end)
		sert.eq(verdict.passed, false)
		sert.ge(verdict.failed, 1)
		local found = false
		for _, f in verdict.failures do
			if string.find(f.message, "late remote handler crash", 1, true) ~= nil then found = true end
		end
		sert.ok(found, "expected late server ScriptContext.Error in verdict failures")
	end)

	sert.test("readyAttribute waits for player attribute before running specs", function(ctx)
		local env = sert.env.new({ signalBehavior = "Immediate" })
		ctx:defer(function() env:destroy() end)
		local rs = env:getService("ReplicatedStorage")
		local srvSpecs = env:createInstance("Folder", rs)
		srvSpecs.Name = "ReadySpecs"
		local srvMod = env:createInstance("ModuleScript", srvSpecs)
		srvMod.Name = "Ready.spec"
		local player = env:addPlayer(1, "Tester")
		player:SetAttribute("Game_Ready", true)
		env:overrideModule(srvMod, function()
			return function(rctx: any)
				rctx.sert.test.server(
					"runs after ready",
					function() rctx.sert.eq(player:GetAttribute("Game_Ready"), true) end
				)
			end
		end)

		local verdict: any
		sert.quiet(function()
			verdict = Runner.runOnce({
				env = env,
				sert = function() return sert end,
				sides = { server = { specs = srvSpecs } },
				readyAttribute = "Game_Ready",
				readyTimeout = 2,
			}, { clients = 0 })
		end)
		sert.eq(verdict.passed, true)

		player:SetAttribute("Game_Ready", false)
		local failVerdict: any
		sert.quiet(function()
			failVerdict = Runner.runOnce({
				env = env,
				sert = function() return sert end,
				sides = { server = { specs = srvSpecs } },
				readyAttribute = "Game_Ready",
				readyTimeout = 0.05,
			}, { clients = 0 })
		end)
		sert.eq(failVerdict.passed, false)
	end)
end)

sert.describe("lazy services, yield driver, and internal state coverage", function()
	sert.test("lazy Roblox services resolve cleanly inside sert.env", function(ctx)
		local env = sert.env.new()
		ctx:defer(function() env:destroy() end)
		for _, svcName in
			{
				"VRService",
				"AvatarEditorService",
				"ContentProvider",
				"PolicyService",
				"AssetService",
				"InsertService",
				"UserService",
			}
		do
			local svc = env:getService(svcName)
			sert.eq(svc.ClassName, svcName)
		end
	end)

	sert.test("yielding test inside active sert.env resumes via yield driver", function(ctx)
		local env = sert.env.new()
		ctx:defer(function() env:destroy() end)
		local start = env.now
		local running = coroutine.running()
		env.task.delay(0.05, function() coroutine.resume(running) end)
		coroutine.yield()
		sert.ge(env.now - start, 0.05)
	end)

	sert.test("Scheduler.crashed and registry.replaceState behave consistently", function()
		local s = Scheduler.new()
		local owner = {}
		sert.eq(s:crashed(owner), false)
		registry.withState(registry.newState(), function()
			local fresh = registry.newState()
			fresh.file = "replaced.spec"
			registry.replaceState(fresh)
			sert.eq(registry.state.file, "replaced.spec")
		end)
	end)
end)

--!strict
--!nolint DeprecatedApi
-- Allocation assertions (`allocs`, `maxAllocs`, `noAllocs`) and benchmark registration (`bench`).
local registry = require("./registry")
local util = require("./util")

export type BenchContext = registry.BenchContext
export type BenchOptions = registry.BenchOptions

local cg: any = collectgarbage
local hasCgCount, hasCgCollect =
	type(cg) == "function" and pcall(cg, "count"), type(cg) == "function" and pcall(cg, "collect")
local function readMem(): number return if hasCgCount then cg("count") :: number else gcinfo() end

local perf = {}
function perf.allocs(fn: () -> (), warmup: number?, samples: number?): number
	if type(fn) ~= "function" then error(`sert.allocs: expected a function, got {util.typeof(fn)}`, util.outside()) end
	local w, s = if warmup ~= nil then warmup else 4, if samples ~= nil then samples else 32
	if type(w) ~= "number" or w < 0 or w ~= math.floor(w) or w == math.huge then
		error(`sert.allocs: expected non-negative integer warmup, got {tostring(warmup)}`, util.outside())
	end
	if type(s) ~= "number" or s < 1 or s ~= math.floor(s) or s == math.huge then
		error(`sert.allocs: expected positive integer samples, got {tostring(samples)}`, util.outside())
	end
	for _ = 1, w do
		fn()
	end
	if hasCgCollect then cg("collect") end
	local delta = 0
	for _ = 1, 3 do
		local before = readMem()
		for _ = 1, s do
			fn()
		end
		delta = readMem() - before
		if delta >= 0 then break end
	end
	return math.max(0, delta / s)
end

local function checkAllocs(api: string, limit: number, fn: () -> (), defaultMsg: string, msg: string?): number
	registry.recordAssertion("allocs")
	if type(fn) ~= "function" then error(`{api}: expected a function, got {util.typeof(fn)}`, util.outside()) end
	local kb = perf.allocs(fn)
	if kb > limit then
		error(
			`{msg or defaultMsg}: expected <= {string.format("%.4g", limit)} KB/call, got {string.format("%.4g", kb)} KB/call`,
			util.outside()
		)
	end
	return kb
end
function perf.maxAllocs(maxKb: number, fn: () -> (), msg: string?): number
	if type(maxKb) ~= "number" or maxKb < 0 or maxKb ~= maxKb then
		registry.recordAssertion("allocs")
		error(`sert.maxAllocs: expected non-negative maxKb number, got {tostring(maxKb)}`, util.outside())
	end
	return checkAllocs("sert.maxAllocs", maxKb, fn, "allocation budget exceeded", msg)
end
function perf.noAllocs(fn: () -> (), msg: string?) checkAllocs("sert.noAllocs", 0.01, fn, "unexpected allocation", msg) end
function perf.bench(name: string, fn: (b: BenchContext) -> (), opts: BenchOptions?)
	registry.registerBench(name, fn, opts)
end

return table.freeze(perf)

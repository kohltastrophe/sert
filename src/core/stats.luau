--!strict
-- Pure-Luau statistical helpers and strict-assertion wrappers (`sert.stats`) for randomized simulations and drop-rate tests.
local registry = require("./registry")
local util = require("./util")

local stats = {}

-- Acklam's rational approximation coefficients for the standard normal quantile (relative error < 1.2e-9).
local A = {
	-39.69683028665376,
	220.9460984245205,
	-275.9285104469687,
	138.3577518672690,
	-30.66479806614716,
	2.506628277459239,
}
local B = { -54.47609879822406, 161.5858368580409, -155.6989798598866, 66.80131188771972, -13.28068155288572 }
local C = {
	-0.007784894002430293,
	-0.3223964580411365,
	-2.400758277161838,
	-2.549732539343734,
	4.374664141464968,
	2.938163982698783,
}
local D = { 0.007784695709041462, 0.3224671290700398, 2.445134137142996, 3.754408661907416 }
local TAIL = 0.02425

local function fail(msg: string): never error(msg, util.outside()) end
local function isFinite(v: any): boolean return type(v) == "number" and v == v and math.abs(v) ~= math.huge end

local function tail(t: number): number
	return (((((C[1] * t + C[2]) * t + C[3]) * t + C[4]) * t + C[5]) * t + C[6])
		/ ((((D[1] * t + D[2]) * t + D[3]) * t + D[4]) * t + 1)
end

-- Standardized binomial z-score for `count` successes in `n` trials with success probability `p`.
function stats.z(count: number, n: number, p: number): number
	if not isFinite(count) or not isFinite(n) or n < 0 or not isFinite(p) or p < 0 or p > 1 then
		fail(`sert.stats.z: expected finite count, n >= 0, and p in [0, 1], got ({count}, {n}, {p})`)
	end
	local expected = n * p
	local variance = expected * (1 - p)
	if variance <= 0 then return if count == expected then 0 else math.huge end
	return (count - expected) / math.sqrt(variance)
end

-- Standard normal quantile Phi^-1(p) for 0 < p < 1.
function stats.normalQuantile(p: number): number
	if type(p) ~= "number" or not (p > 0 and p < 1) then fail("sert.stats.normalQuantile: p must lie in (0, 1)") end
	if p < TAIL then
		return tail(math.sqrt(-2 * math.log(p)))
	elseif p > 1 - TAIL then
		return -tail(math.sqrt(-2 * math.log(1 - p)))
	end
	local q = p - 0.5
	local r = q * q
	return (((((A[1] * r + A[2]) * r + A[3]) * r + A[4]) * r + A[5]) * r + A[6])
		* q
		/ (((((B[1] * r + B[2]) * r + B[3]) * r + B[4]) * r + B[5]) * r + 1)
end

-- Pearson chi-square statistic sum((o - e)^2 / e) across cells with positive expected counts.
function stats.chiSquare(observed: { number }, expected: { number }): number
	local statistic = 0
	for index, e in expected do
		if e > 0 then
			local o = observed[index] or 0
			statistic += (o - e) ^ 2 / e
		end
	end
	return statistic
end

-- Upper-tail chi-square critical value via the Wilson-Hilferty transform.
function stats.chiSquareCritical(df: number, alpha: number): number
	if not isFinite(df) or not (df > 0) then fail("sert.stats.chiSquareCritical: df must be a finite number > 0") end
	local z = stats.normalQuantile(1 - alpha)
	local k = 2 / (9 * df)
	return df * math.max(0, 1 - k + z * math.sqrt(k)) ^ 3
end

-- Two-sided exact Poisson count interval [lo, hi] with tail probability <= alpha / 2 on each side.
-- Uses exact term-by-term summation for mean <= 700 and a continuity-corrected normal approximation for larger means.
function stats.poissonInterval(mean: number, alpha: number): (number, number)
	if not isFinite(mean) or mean < 0 then fail("sert.stats.poissonInterval: mean must be a finite number >= 0") end
	if type(alpha) ~= "number" or not (alpha > 0 and alpha < 1) then
		fail("sert.stats.poissonInterval: alpha must lie in (0, 1)")
	end
	if mean == 0 then return 0, 0 end
	local half = alpha / 2
	if mean > 700 or half < 1e-15 then
		local z = -stats.normalQuantile(half)
		local spread = z * math.sqrt(mean)
		return math.max(0, math.floor(mean - spread - 0.5)), math.ceil(mean + spread + 0.5)
	end
	local term = math.exp(-mean)
	if term == 0 then
		local z = -stats.normalQuantile(half)
		local spread = z * math.sqrt(mean)
		return math.max(0, math.floor(mean - spread - 0.5)), math.ceil(mean + spread + 0.5)
	end
	local below, lo = 0, 0
	while below + term <= half do
		local nextBelow = below + term
		if nextBelow == below and lo > mean then break end
		below = nextBelow
		lo += 1
		term *= mean / lo
		if term == 0 then break end
	end
	local k, cumulative = lo, below + term
	while 1 - cumulative > half do
		k += 1
		term *= mean / k
		if term == 0 then break end
		local nextCum = cumulative + term
		if nextCum == cumulative then break end
		cumulative = nextCum
	end
	return lo, k
end

-- Asserts |z(count, n, p)| <= maxZ (default 5) and returns the z-score.
function stats.assertBinomial(count: number, n: number, p: number, maxZ: number?, msg: string?): number
	registry.recordAssertion("stats.assertBinomial")
	local limit = if maxZ ~= nil then maxZ else 5
	local z = stats.z(count, n, p)
	if not (math.abs(z) <= limit) then
		local prefix = if msg ~= nil then `{msg}: ` else ""
		fail(
			string.format(
				"%sbinomial count %g/%g (expected %.2f, p=%g) has |z|=%.3f > %g",
				prefix,
				count,
				n,
				n * p,
				p,
				math.abs(z),
				limit
			)
		)
	end
	return z
end

-- Asserts Pearson chi-square statistic <= chiSquareCritical(df, alpha) (default alpha = 1e-6) and returns the statistic.
function stats.assertChiSquare(observed: { number }, expected: { number }, alpha: number?, msg: string?): number
	registry.recordAssertion("stats.assertChiSquare")
	local a = if alpha ~= nil then alpha else 1e-6
	local active = 0
	for _, e in expected do
		if e > 0 then
			active += 1
		end
	end
	if active < 2 then fail("sert.stats.assertChiSquare: expected at least 2 cells with positive expectation") end
	local stat = stats.chiSquare(observed, expected)
	local crit = stats.chiSquareCritical(active - 1, a)
	if not (stat <= crit) then
		local prefix = if msg ~= nil then `{msg}: ` else ""
		fail(
			string.format(
				"%schi-square statistic %.3f exceeds critical value %.3f (df=%d, alpha=%g)",
				prefix,
				stat,
				crit,
				active - 1,
				a
			)
		)
	end
	return stat
end

-- Asserts count lies within poissonInterval(mean, alpha) (default alpha = 1e-7) and returns (lo, hi).
function stats.assertPoisson(count: number, mean: number, alpha: number?, msg: string?): (number, number)
	registry.recordAssertion("stats.assertPoisson")
	local a = if alpha ~= nil then alpha else 1e-7
	local lo, hi = stats.poissonInterval(mean, a)
	if not isFinite(count) or not (count >= lo and count <= hi) then
		local prefix = if msg ~= nil then `{msg}: ` else ""
		fail(string.format("%spoisson count %g outside [%d, %d] (mean=%g, alpha=%g)", prefix, count, lo, hi, mean, a))
	end
	return lo, hi
end

return table.freeze(stats)

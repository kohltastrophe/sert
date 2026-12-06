--!strict
-- Procedural assertions (`ok`, `eq`, `ne`, `equals`, `lt`, `le`, `gt`, `ge`, `near`, `matches`, `contains`, `throws`, `doesNotThrow`, `fail`, `called`, `calledTimes`, `calledWith`, `waitFor`).
local format = require("./format")
local match = require("./match")
local registry = require("./registry")
local spy = require("./spy")
local util = require("./util")
local repr, errorText, isCallable = format.repr, format.errorText, util.isCallable

export type Matcher = match.Matcher
export type Spy = spy.Spy

local assertions = {}
local function failOut(m: string): never error(m, util.outside()) end
local function mismatch(head: string, actual: any, expected: any, raw: boolean?): string
	local ok, text = pcall(format.diff, actual, expected, raw)
	if ok and type(text) == "string" and text ~= "" then
		return if string.find(text, "\n", 1, true) == nil
			then `{head}: {text}`
			else `{head}\n   {(string.gsub(text, "\n", "\n   "))}`
	end
	return `{head}: expected {repr(expected)}, got {repr(actual)}`
end

function assertions.ok<T>(val: T, msg: string?): T
	registry.recordAssertion("ok")
	if not val then failOut(msg or `expected truthy value, got {repr(val)}`) end
	return (val :: any) :: T
end
function assertions.eq<T>(actual: T, expected: any, msg: string?): T
	registry.recordAssertion("eq")
	if not match.equal(actual, expected) then
		registry.recordFailureDiff(expected, actual)
		failOut(mismatch(msg or "values differ", actual, expected, false))
	end
	return actual
end
function assertions.ne<T>(actual: T, unexpected: any, msg: string?): T
	registry.recordAssertion("ne")
	if match.equal(actual, unexpected) then
		failOut(`{msg or "values equal"}: expected not {repr(unexpected)}, got {repr(actual)}`)
	end
	return actual
end
function assertions.equals(a: any, b: any): boolean return match.equal(a, b) end

local function makeOrder(api: string, sym: string, cmp: (any, any) -> boolean): <T>(a: T, b: T, msg: string?) -> T
	return function<T>(a: T, b: T, msg: string?): T
		registry.recordAssertion(api)
		local ta = type(a)
		if ta ~= type(b) or (ta ~= "number" and ta ~= "string") then
			failOut(`sert.{api}: expected two numbers or two strings, got {util.typeof(a)} and {util.typeof(b)}`)
		end
		if not cmp(a, b) then failOut(`{if msg ~= nil then `{msg}: ` else ""}expected {repr(a)} {sym} {repr(b)}`) end
		return a
	end
end
assertions.lt = makeOrder("lt", "<", function(a, b) return a < b end)
assertions.le = makeOrder("le", "<=", function(a, b) return a <= b end)
assertions.gt = makeOrder("gt", ">", function(a, b) return a > b end)
assertions.ge = makeOrder("ge", ">=", function(a, b) return a >= b end)

function assertions.near<T>(actual: T, expected: T, eps: number?, msg: string?): T
	registry.recordAssertion("near")
	local tol = if eps ~= nil then eps else 1e-6
	local pass, misuse, detail = match.nearCheck(actual, expected, tol)
	if misuse ~= nil then failOut(`sert.near: {misuse}`) end
	if not pass then
		registry.recordFailureDiff(expected, actual)
		local sfx = if detail ~= nil and detail ~= "" then ` ({detail})` else ""
		failOut(
			`{msg or "values differ"}: expected {match.describeNear(expected)} ± {tol}, got {match.describeNear(actual)}{sfx}`
		)
	end
	return actual
end

function assertions.matches(str: string, pat: string, msg: string?): string
	registry.recordAssertion("matches")
	if type(str) ~= "string" then
		failOut(`sert.matches: expected string as 1st argument, got {util.typeof(str)}`)
	elseif type(pat) ~= "string" then
		failOut(`sert.matches: expected pattern string as 2nd argument, got {util.typeof(pat)}`)
	end
	local okPat, found = pcall(function() return string.find(str, pat) end)
	if not okPat then
		failOut(`sert.matches: invalid pattern {repr(pat)} ({errorText(found)})`)
	elseif found == nil then
		failOut(`{msg or "pattern mismatch"}: expected {repr(str)} to match pattern {repr(pat)}`)
	end
	return str
end

local function closestTableHint(haystack: { [any]: any }, needle: any): string
	if type(needle) ~= "table" then return "" end
	local count, best: any, bestScore = 0, nil, -1
	local raw = if match.isMatcher(needle) then rawget(needle, "_partial") else needle
	for _, item in next, haystack do
		count += 1
		if count > 32 then return "" end
		if type(item) == "table" or util.typeof(item) == "Instance" then
			local score = 0
			if type(raw) == "table" and getmetatable(raw) == nil then
				for k, v in next, raw do
					local okR, gotV = pcall(function() return (item :: any)[k] end)
					if okR and gotV ~= nil then
						score += if match.equal(gotV, v) then 3 else 1
					end
				end
			end
			if score > bestScore then
				bestScore, best = score, item
			end
		elseif util.typeof(item) == util.typeof(needle) and best == nil then
			best, bestScore = item, 0
		end
	end
	if best == nil then return "" end
	local okEx, ex = pcall(match.explain, best, needle, "closest")
	return if okEx and type(ex) == "string" and ex ~= "" then `\n   closest match: {ex}` else ""
end

function assertions.contains<T>(haystack: T, needle: any, msg: string?): T
	registry.recordAssertion("contains")
	local kind = type(haystack)
	if kind == "string" then
		local s = (haystack :: any) :: string
		if match.isMatcher(needle) then
			if needle.matches(s) then return haystack end
		elseif type(needle) == "string" then
			if string.find(s, needle, 1, true) ~= nil then return haystack end
		else
			failOut(`sert.contains: string haystack expects a string or matcher needle, got {util.typeof(needle)}`)
		end
		failOut(`{msg or "missing substring"}: expected {repr(s)} to contain {repr(needle)}`)
	elseif kind == "table" then
		for _, item in next, (haystack :: any) :: { [any]: any } do
			if match.equal(item, needle) then return haystack end
		end
		failOut(
			`{msg or "missing element"}: expected {repr(haystack)} to contain {repr(needle)}{closestTableHint(
				(haystack :: any) :: { [any]: any },
				needle
			)}`
		)
	end
	return failOut(`sert.contains: expected string or table haystack, got {util.typeof(haystack)}`)
end

local function matchesError(err: any, text: string, m: any): (boolean, string)
	if type(m) == "string" then
		local okPat, found = pcall(function() return string.find(text, m) end)
		if (okPat and found ~= nil) or string.find(text, m, 1, true) ~= nil then return true, "" end
		return false,
			if not okPat
				then string.format("matching %q (invalid Luau pattern: %s)", m, errorText(found))
				else string.format("matching %q", m)
	elseif match.isMatcher(m) then
		return m.matches(err) or m.matches(text), `matching {m.description}`
	elseif type(m) == "function" then
		local okP, res = pcall(m, err)
		if not okP then return false, `satisfying predicate (predicate raised: {errorText(res)})` end
		return res ~= nil and res ~= false, "satisfying predicate"
	end
	error(`sert.throws: expected pattern string, matcher, or predicate function, got {util.typeof(m)}`, util.outside())
end

function assertions.throws(fn: () -> ...any, pat: (string | Matcher | ((err: any) -> boolean))?, msg: string?): string
	registry.recordAssertion("throws")
	if not isCallable(fn) then failOut(`sert.throws: expected a function, got {util.typeof(fn)}`) end
	local tracker = registry.activeTestAssertions()
	local savedDiff = if tracker ~= nil then tracker.lastFailureDiff else nil
	local ok, err = pcall(fn)
	if tracker ~= nil then tracker.lastFailureDiff = savedDiff end
	if ok then failOut(msg or "expected function to throw, but it succeeded") end
	local text = errorText(err)
	if pat ~= nil then
		local matched, wanted = matchesError(err, text, pat)
		if not matched then failOut(`{msg or "wrong error"}: expected error {wanted}, got: {text}`) end
	end
	return text
end
function assertions.doesNotThrow<T...>(fn: () -> T..., msg: string?): T...
	registry.recordAssertion("doesNotThrow")
	if not isCallable(fn) then failOut(`sert.doesNotThrow: expected a function, got {util.typeof(fn)}`) end
	local res = table.pack(pcall(fn :: () -> ...any))
	if not res[1] then
		failOut(`{msg or "unexpected error"}: expected function not to throw, got: {errorText(res[2])}`)
	end
	return (table.unpack :: any)(res, 2, res.n)
end
function assertions.fail(msg: string?): never
	registry.recordAssertion("fail")
	return failOut(msg or "explicit assertion failure")
end

local function requireSpy(api: string, s: any): Spy
	if not spy.isSpy(s) then failOut(`sert.{api}: expected a sert.spy, got {util.typeof(s)}`) end
	return s :: Spy
end
local function formatArgs(packed: { n: number, [number]: any }): string
	local parts = table.create(packed.n, "")
	for i = 1, packed.n do
		parts[i] = repr(packed[i])
	end
	return `({table.concat(parts, ", ")})`
end
function assertions.called(s: Spy, msg: string?)
	registry.recordAssertion("called")
	if requireSpy("called", s).callCount == 0 then
		failOut(`{msg or "spy not called"}: expected spy to have been called at least once`)
	end
end
function assertions.calledTimes(s: Spy, count: number, msg: string?)
	registry.recordAssertion("calledTimes")
	local target = requireSpy("calledTimes", s)
	if type(count) ~= "number" or count ~= math.floor(count) or count < 0 then
		failOut(`sert.calledTimes: expected non-negative integer count, got {repr(count)}`)
	end
	if target.callCount ~= count then
		failOut(
			`{msg or "spy call count mismatch"}: expected {count} {if count == 1 then "call" else "calls"}, got {target.callCount}`
		)
	end
end

local function closestCallHint(list: { spy.Call }, wanted: { n: number, [number]: any }): string
	if #list == 0 then return "" end
	local bestIdx, bestScore = 1, -1
	for i, call in list do
		local score = if call.n == wanted.n then 100 else 0
		for a = 1, math.min(call.n, wanted.n) do
			if match.equal(call[a], wanted[a]) then
				score += 10
			end
		end
		if score >= bestScore then
			bestScore, bestIdx = score, i
		end
	end
	local bc = list[bestIdx]
	for a = 1, math.min(bc.n, wanted.n) do
		if not match.equal(bc[a], wanted[a]) then
			local okEx, ex = pcall(match.explain, bc[a], wanted[a], `arg[{a}]`)
			return if okEx
					and type(ex) == "string"
					and ex ~= ""
				then `\n   closest call #{bestIdx}: {ex}`
				else `\n   closest call #{bestIdx}: arg[{a}] expected {repr(wanted[a])}, got {repr(bc[a])}`
		end
	end
	return if bc.n ~= wanted.n then `\n   closest call #{bestIdx}: expected {wanted.n} args, got {bc.n}` else ""
end

function assertions.calledWith(s: Spy, ...: any)
	registry.recordAssertion("calledWith")
	local list: { spy.Call }, wanted = requireSpy("calledWith", s).calls :: any, table.pack(...)
	for _, call in list do
		if call.n == wanted.n then
			local ok = true
			for a = 1, wanted.n do
				if not match.equal(call[a], wanted[a]) then
					ok = false
					break
				end
			end
			if ok then return end
		end
	end
	local rec = "; it was never called"
	if #list > 0 then
		local take = math.min(#list, 8)
		local parts = table.create(take, "")
		for i = 1, take do
			parts[i] = formatArgs(list[i])
		end
		rec = `; recorded {#list} {if #list == 1 then "call" else "calls"}: {table.concat(parts, ", ")}{if #list
				> 8
			then `, … {#list - 8} more`
			else ""}`
	end
	failOut(`expected spy to have been called with {formatArgs(wanted)}{rec}{closestCallHint(list, wanted)}`)
end

function assertions.waitFor<T>(pred: () -> T?, timeout: number?, interval: number?, msg: string?): T
	registry.recordAssertion("waitFor")
	if not isCallable(pred) then failOut(`sert.waitFor: expected predicate function, got {util.typeof(pred)}`) end
	local limit = if timeout ~= nil then timeout else 1
	if type(limit) ~= "number" or limit < 0 or limit ~= limit then
		failOut(`sert.waitFor: expected non-negative timeout, got {repr(timeout)}`)
	end
	if interval ~= nil and (type(interval) ~= "number" or interval < 0 or interval ~= interval) then
		failOut(`sert.waitFor: expected non-negative interval, got {repr(interval)}`)
	end
	local active: any = registry.activeEnv()
	local startedV: number? = if active ~= nil and type(active.now) == "number" then active.now else nil
	local startedW, stalled, lastErr: any = os.clock(), false, nil
	while true do
		local ok, value = pcall(pred)
		if ok and value then return value :: T end
		lastErr = if ok then nil else value
		local el = if not stalled
				and active ~= nil
				and startedV ~= nil
				and type(active.now) == "number"
			then active.now - startedV
			else os.clock() - startedW
		if el >= limit then break end
		if active ~= nil then
			local beforeNow = active.now
			if interval ~= nil and interval > 0 and type(active.advance) == "function" then
				(active.advance :: (any, number) -> ())(active, interval)
			elseif type(active.step) == "function" then
				(active.step :: (any) -> ())(active)
			else
				failOut("sert.waitFor: active environment does not support step/advance")
			end
			stalled = type(beforeNow) ~= "number" or type(active.now) ~= "number" or active.now <= beforeNow
		elseif (task :: any) ~= nil then
			if interval ~= nil then
				task.wait(interval)
			else
				task.wait()
			end
		else
			failOut("sert.waitFor: requires an active sert.env or Roblox task scheduler")
		end
	end
	return failOut(
		`{msg or "waitFor timed out"} after {limit} s{if lastErr ~= nil
			then ` (last error: {errorText(lastErr)})`
			else ""}`
	)
end

return table.freeze(assertions)

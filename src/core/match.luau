--!strict
-- First-class asymmetric matchers (`any`, `subset`, `within`, `matching`, `exact`).
local format = require("./format")
local util = require("./util")
local repr = format.repr

export type Matcher = {
	kind: string,
	description: string,
	matches: (actual: any) -> boolean,
	check: (actual: any, path: { any }) -> (boolean, { any }?, string?),
}

local MATCHER_MT =
	table.freeze({ __sertMatcher = true, __tostring = function(s: any): string return s.description end })
local match = {}
local function failOut(m: string): never error(m, util.outside()) end
local function failAt(p: { any }, why: string?): (boolean, { any }?, string?) return false, table.clone(p), why end

function match.isMatcher(v: any): boolean return type(v) == "table" and getmetatable(v) == MATCHER_MT end
local function makeMatcher(
	kind: string,
	desc: string,
	check: (any, { any }, { [any]: { [any]: number } }?) -> (boolean, { any }?, string?),
	partial: { [any]: any }?
): Matcher
	return table.freeze(setmetatable({
		kind = kind,
		description = desc,
		check = check,
		_partial = partial,
		matches = function(a: any): boolean return (check(a, {}, nil)) end,
	}, MATCHER_MT :: any)) :: any
end
local function nearComponents(v: any): (string, { { any } }?)
	if util.typeof(v) == "number" then return "number", { { "", v } } end
	return format.datatypeComponents(v)
end
function match.describeNear(v: any): string
	local k, parts = nearComponents(v)
	if k == "number" or parts == nil then return if k == "number" then tostring(v) else repr(v) end
	local shown = table.create(#parts)
	for i, part in parts do
		shown[i] = tostring(part[2])
	end
	return `{k}({table.concat(shown, ", ")})`
end

function match.nearCheck(v: any, expected: any, eps: number): (boolean, string?, string?)
	if type(eps) ~= "number" or eps ~= eps or eps < 0 then
		return false, `tolerance must be a non-negative number, got {repr(eps)}`, nil
	end
	local expKind, want = nearComponents(expected)
	if want == nil then return false, `expected a number or numeric Roblox datatype, got {expKind}`, nil end
	local kind, got = nearComponents(v)
	if kind ~= expKind or got == nil or #got ~= #want then
		return false, nil, `type mismatch: expected {expKind}, got {kind}`
	end
	local mis: { string } = {}
	for i, pair in want do
		local gV, wV = got[i][2] :: number, pair[2] :: number
		if gV ~= wV then
			local d = math.abs(gV - wV)
			if not (d <= eps) then
				if #want == 1 then
					return false,
						nil,
						if gV ~= gV or wV ~= wV
							then "non-finite component (nan)"
							else `|actual - expected| = {format.snapNum(d)} > {format.snapNum(eps)}`
				elseif #mis < 4 then
					mis[#mis + 1] = if d ~= d
						then `{pair[1]}: nan`
						else `{pair[1]}: |Δ|={format.snapNum(d)} > {format.snapNum(eps)}`
				else
					mis[#mis + 1] = "…"
					break
				end
			end
		end
	end
	return #mis == 0, nil, if #mis > 0 then table.concat(mis, ", ") else nil
end

local function isKind(a: any, kind: string): boolean
	if util.typeof(a) == kind or type(a) == kind then return true end
	if type(a) == "table" or type(a) == "userdata" then
		local okM, isA = pcall(function() return (a :: any).IsA end)
		if okM and type(isA) == "function" then
			local okC, res = pcall(isA, a, kind)
			return okC and res == true
		end
	end
	return false
end

function match.any(kp: (string | ((value: any) -> boolean))?): Matcher
	if kp == nil then
		return makeMatcher("any", "any()", function(a, p)
			if a ~= nil then return true, nil, nil end
			return failAt(p, "expected non-nil value")
		end)
	elseif type(kp) == "string" then
		return makeMatcher("any", string.format("any(%q)", kp), function(a, p)
			if isKind(a, kp) then return true, nil, nil end
			return failAt(p, `got {util.typeof(a)}`)
		end)
	elseif type(kp) == "function" then
		return makeMatcher("any", "any(<predicate>)", function(a, p)
			local ok, res = pcall(kp, a)
			if not ok then return failAt(p, `predicate raised: {format.errorText(res)}`) end
			if res ~= nil and res ~= false then return true, nil, nil end
			return failAt(p, nil)
		end)
	end
	return failOut(`sert.any: expected nil, type name string, or predicate function, got {util.typeof(kp)}`)
end

function match.within(expected: any, eps: number?): Matcher
	local tol = if eps ~= nil then eps else 1e-6
	local _, misuse = match.nearCheck(expected, expected, tol)
	if misuse ~= nil then failOut(`sert.within: {misuse}`) end
	local _, parts = nearComponents(expected)
	if parts ~= nil then
		for _, pair in parts do
			if (pair[2] :: number) ~= (pair[2] :: number) then failOut("sert.within: expected value cannot be NaN") end
		end
	end
	return makeMatcher("within", `within({match.describeNear(expected)}, {tol})`, function(a, p)
		local pass, _, detail = match.nearCheck(a, expected, tol)
		if pass then return true, nil, nil end
		return failAt(p, detail)
	end)
end

function match.matching(pat: string): Matcher
	if type(pat) ~= "string" then failOut(`sert.matching: expected pattern string, got {util.typeof(pat)}`) end
	local okPat, patErr = pcall(function() return string.find("", pat) end)
	if not okPat then failOut(`sert.matching: invalid pattern {repr(pat)} ({format.errorText(patErr)})`) end
	return makeMatcher("matching", string.format("matching(%q)", pat), function(a, p)
		if type(a) ~= "string" then return failAt(p, `expected string, got {util.typeof(a)}`) end
		if string.find(a, pat) ~= nil then return true, nil, nil end
		return failAt(p, nil)
	end)
end

function match.exact(expected: any): Matcher
	return makeMatcher("exact", `exact({repr(expected)})`, function(a, p)
		if util.equal(a, expected, true) then return true, nil, nil end
		return failAt(p, format.diff(a, expected, true))
	end)
end

local function readTargetProperty(t: any, k: any): (boolean, any, string?)
	local kind = type(t)
	if kind == "table" then
		local d = rawget(t, k)
		if d ~= nil or getmetatable(t) == nil then return true, d, nil end
		local ok, v = pcall(function() return t[k] end)
		return ok, if ok then v else nil, if ok then nil else `reading {repr(k)} raised: {format.errorText(v)}`
	elseif kind == "userdata" then
		local ok, v = pcall(function() return t[k] end)
		return ok,
			if ok then v else nil,
			if ok then nil else `reading property {tostring(k)} raised: {format.errorText(v)}`
	end
	return false, nil, `expected table or Instance, got {util.typeof(t)}`
end

local function markSeen(seen: { [any]: { [any]: number } }, a: any, b: any, bit: number): boolean
	local sA = seen[a]
	if sA ~= nil then
		local f = sA[b] or 0
		if bit32.band(f, bit) ~= 0 then return true end
		sA[b] = bit32.bor(f, bit)
	else
		seen[a] = { [b] = bit }
	end
	return false
end

local function leafEqual(a: any, b: any): boolean
	if a == b then return true end
	local tA = type(a)
	if tA ~= type(b) then return false end
	if tA == "number" then return a ~= a and b ~= b end
	return (tA == "vector" or tA == "buffer") and util.equal(a, b, false)
end

-- Unified comparator: `path == nil` runs the zero-alloc/zero-sort fast path for `match.equal`.
local function compareNode(
	a: any,
	b: any,
	path: { any }?,
	seen: { [any]: { [any]: number } }?,
	sub: boolean
): (boolean, { any }?, string?)
	if type(b) ~= "table" then
		if leafEqual(a, b) then return true, nil, nil end
		return false, if path ~= nil then table.clone(path) else nil, nil
	end
	if getmetatable(b) == MATCHER_MT then
		local p = rawget(b, "_partial")
		if p ~= nil and b.kind == "subset" then return compareNode(a, p, path, seen, true) end
		return (b :: any).check(a, path or {}, seen)
	end
	if sub and getmetatable(b) == nil and util.doubleTag(b) == nil then
		local tA = type(a)
		if tA ~= "table" and tA ~= "userdata" then
			return false,
				if path ~= nil then table.clone(path) else nil,
				if path ~= nil then `expected table or Instance for subset, got {util.typeof(a)}` else nil
		end
		local map = seen or {}
		if markSeen(map, a, b, 2) then return true, nil, nil end
		if path == nil then
			for k, expV in next, b do
				local okR, actV = readTargetProperty(a, k)
				if not okR or not compareNode(actV, expV, nil, map, true) then return false, nil, nil end
			end
			return true, nil, nil
		end
		for _, k in format.sortedKeys(b) do
			path[#path + 1] = k
			local okR, actV, rErr = readTargetProperty(a, k)
			if not okR then
				local fp = table.clone(path)
				path[#path] = nil
				return false, fp, rErr
			end
			local ok, sp, why = compareNode(actV, rawget(b, k), path, map, true)
			path[#path] = nil
			if not ok then return false, sp, why end
		end
		return true, nil, nil
	end
	if a == b then return true, nil, nil end
	if type(a) ~= "table" or getmetatable(a) ~= nil or getmetatable(b) ~= nil then
		return false, if path ~= nil then table.clone(path) else nil, nil
	end
	local map = seen or {}
	if markSeen(map, a, b, 1) then return true, nil, nil end
	if path == nil then
		for k, expV in next, b do
			if not compareNode(rawget(a, k), expV, nil, map, false) then return false, nil, nil end
		end
		for k in next, a do
			if rawget(b, k) == nil then return false, nil, nil end
		end
		return true, nil, nil
	end
	for _, k in format.mergedKeys(a, b) do
		path[#path + 1] = k
		local ok, sp, why = compareNode(rawget(a, k), rawget(b, k), path, map, false)
		path[#path] = nil
		if not ok then return false, sp, why end
	end
	return true, nil, nil
end

function match.subset(partial: { [any]: any }): Matcher
	if type(partial) ~= "table" then failOut(`sert.subset: expected a table, got {util.typeof(partial)}`) end
	return makeMatcher(
		"subset",
		`subset({repr(partial)})`,
		function(a, p, s) return compareNode(a, partial, p, s or {}, true) end,
		partial
	)
end
function match.equal(a: any, b: any): boolean
	if type(b) ~= "table" then return leafEqual(a, b) end
	return (compareNode(a, b, nil, nil, false))
end

local EXPLAIN_UNREADABLE = table.freeze({})
function match.explain(a: any, b: any, path: string?): string?
	local ok, sp, why = compareNode(a, b, {}, {}, false)
	if ok then return nil end
	local here, there, broken, parts = a, b, false, { path or "$" }
	local failPath: { any } = sp or {}
	for _, k in failPath do
		parts[#parts + 1] = if format.isIdent(k) then `.{k}` else `[{repr(k)}]`
		if match.isMatcher(there) then
			local p = rawget(there :: any, "_partial")
			if type(p) == "table" then
				there = rawget(p, k)
			else
				break
			end
		elseif type(there) == "table" then
			there = rawget(there, k)
		end
		if not broken then
			local okR, nxt = readTargetProperty(here, k)
			if okR then
				here = nxt
			else
				here, broken = EXPLAIN_UNREADABLE, true
			end
		end
	end
	local note = if why ~= nil and why ~= "" then ` ({why})` else ""
	return `{table.concat(parts)}: expected {repr(there)}, got {if here == EXPLAIN_UNREADABLE
		then "<unreadable>"
		else repr(here)}{note}`
end

return table.freeze(match)

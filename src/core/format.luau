--!strict
-- Value formatting (`repr`), structural diffing (`diff`), line diffing (`lineDiff`), snapshots (`snapshot`), and JSON codec.
local bytes = require("./bytes")
local util = require("./util")

local format = {}
local BUFFER_BYTES, MAX_DIFF_LINES, MAX_DIFF_SCAN = 32, 8, 1000
local KEY_RANK: { [string]: number } = { number = 1, string = 2 }
local DEFAULT_LIMITS, DIFF_LIMITS = { depth = 3, items = 8 }, { depth = 5, items = 16 }
local UNREADABLE = table.freeze({})
local arrays: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any

local function safeStr(v: any): (boolean, string)
	local ok, t = pcall(tostring, v)
	return ok and type(t) == "string", if ok and type(t) == "string" then t else `<{util.typeof(v)}>`
end
local function safeGet(o: any, k: any): (boolean, any)
	return pcall(function() return o[k] end)
end
local function safeCall(o: any, m: string, ...: any): (boolean, any)
	local a = table.pack(...)
	return pcall(function() return o[m](o, table.unpack(a, 1, a.n)) end)
end
local function fmtNum(n: number): string
	return if n ~= n then "nan" elseif n == 0 and 1 / n < 0 then "-0" else tostring(n)
end
local function isMatcher(v: any): boolean
	if type(v) ~= "table" then return false end
	local mt = getmetatable(v)
	return type(mt) == "table" and rawget(mt, "__sertMatcher") == true
end
local function isRawDouble(k: string): boolean
	return k == "Instance" or k == "EnumItem" or k == "Enum" or k == "userdata"
end
local function isIdent(k: any): boolean return type(k) == "string" and string.match(k, "^[_%a][_%w]*$") ~= nil end
format.isIdent = isIdent

function format.keyBefore(a: any, b: any): boolean
	local rA, rB = KEY_RANK[type(a)] or 3, KEY_RANK[type(b)] or 3
	if rA ~= rB then return rA < rB end
	if rA == 1 then
		local nA, nB = a ~= a, b ~= b
		if nA or nB then return not nA and nB end
		return if a == b then (a == 0 and 1 / a < 1 / b) else a < b
	end
	return if rA == 2 then a < b else `{type(a)}:{select(2, safeStr(a))}` < `{type(b)}:{select(2, safeStr(b))}`
end
local keyBefore = format.keyBefore
function format.sortedKeys(v: { [any]: any }): { any }
	local keys = {}
	for k in next, v do
		keys[#keys + 1] = k
	end
	table.sort(keys, keyBefore)
	return keys
end
function format.mergedKeys(a: { [any]: any }, b: { [any]: any }): { any }
	local keys, seen: { [any]: boolean } = {}, {}
	for k in next, b do
		seen[k], keys[#keys + 1] = true, k
	end
	for k in next, a do
		if not seen[k] then keys[#keys + 1] = k end
	end
	table.sort(keys, keyBefore)
	return keys
end
local sortedKeys = format.sortedKeys

local ESC: { [string]: string } =
	{ ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
local UNESC: { [string]: string } =
	{ ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
local function quote(s: string): string
	return '"'
		.. string.gsub(s, '[%c"\\]', function(c) return ESC[c] or string.format("\\u%04x", string.byte(c)) end)
		.. '"'
end

local function render(
	v: any,
	lvl: number,
	lim: { depth: number, items: number },
	focus: { any }?,
	fIdx: number,
	anc: { [any]: boolean }
): string
	local t = type(v)
	if t == "string" then
		return string.format("%q", v)
	elseif t == "number" then
		return fmtNum(v)
	elseif t == "buffer" then
		local len = buffer.len(v)
		local take = math.min(len, BUFFER_BYTES)
		local p = table.create(take)
		for o = 0, take - 1 do
			p[o + 1] = string.format("%02x", buffer.readu8(v, o))
		end
		return `buffer({len}){if len > 0 then " " else ""}{table.concat(p, " ")}{if len > BUFFER_BYTES
			then ` … {len - BUFFER_BYTES} more`
			else ""}`
	elseif t == "vector" or t == "userdata" then
		local k, _, txt = util.typeof(v), safeStr(v)
		return if isRawDouble(k) then txt else `{k}({txt})`
	elseif t ~= "table" then
		return select(2, safeStr(v))
	end
	if isMatcher(v) then
		local d = rawget(v, "description")
		return if type(d) == "string" then d else select(2, safeStr(v))
	end
	local dbl = util.doubleTag(v)
	if dbl ~= nil then
		local ok, txt = safeStr(v)
		return if not ok then `<{dbl}>` elseif isRawDouble(dbl) then txt else `{dbl}({txt})`
	end
	local mt = getmetatable(v)
	if type(mt) == "table" and rawget(mt, "__tostring") ~= nil then
		return select(2, safeStr(v))
	elseif mt ~= nil and type(mt) ~= "table" then
		local ok, txt = safeStr(v)
		if not ok or not string.match(txt, "^table: 0x") then return txt end
	end
	if anc[v] then return "<cycle>" end
	local onPath = focus ~= nil and focus[fIdx] ~= nil
	if lvl > lim.depth and not onPath then return "{…}" end
	anc[v] = true
	local fKey, parts, count, elided, arrIdx = if onPath then (focus :: { any })[fIdx] else nil, {}, 0, false, 1
	for _, k in sortedKeys(v) do
		local isF = onPath and rawequal(k, fKey)
		if count >= lim.items and not isF then
			if not elided then
				elided, parts[#parts + 1] = true, "…"
			end
			continue
		end
		count += 1
		local isArr = k == arrIdx and not elided
		local pfx = if isArr then "" elseif isIdent(k) then `{k} = ` else `[{render(k, lvl + 1, lim, nil, 1, anc)}] = `
		if isArr then
			arrIdx += 1
		end
		local nl = if isF then lvl + 1 elseif onPath then math.min(lvl + 1, lim.depth) else lvl + 1
		parts[#parts + 1] = pfx
			.. render(rawget(v, k), nl, lim, if isF then focus else nil, if isF then fIdx + 1 else 1, anc)
	end
	anc[v] = nil
	return if #parts == 0 then "{}" else "{ " .. table.concat(parts, ", ") .. " }"
end

function format.repr(v: any, maxDepth: number?): string
	return render(v, 1, if maxDepth ~= nil then { depth = maxDepth, items = 8 } else DEFAULT_LIMITS, nil, 1, {})
end
local function renderShort(v: any): string return render(v, 1, DEFAULT_LIMITS, nil, 1, {}) end

function format.snapNum(n: number): string
	if n ~= n then
		return "nan"
	elseif n == math.huge then
		return "inf"
	elseif n == -math.huge then
		return "-inf"
	elseif n == 0 then
		return "0"
	elseif n % 1 == 0 and math.abs(n) < 1e15 then
		return tostring(n)
	end
	return string.format("%.6g", n)
end
local snapNum = format.snapNum
local function signedDelta(d: number): string
	if d ~= d then return "nan" end
	local s = snapNum(d)
	return if d > 0 and string.sub(s, 1, 1) ~= "+" then "+" .. s else s
end

local function makeExt(names: { string }): (v: any) -> { { any } }
	return function(v: any): { { any } }
		local out: { { any } } = table.create(#names) :: any
		for i, k in names do
			out[i] = { k, v[k] }
		end
		return out
	end
end
local CFRAME_PARTS = string.split("X Y Z R00 R01 R02 R10 R11 R12 R20 R21 R22", " ")
local EXT_XY, EXT_XYZ = makeExt({ "X", "Y" }), makeExt({ "X", "Y", "Z" })
local COMP_EXTRACTORS: { [string]: (v: any) -> { { any } }? } = {
	vector = makeExt({ "x", "y", "z" }),
	Vector2 = EXT_XY,
	Vector2int16 = EXT_XY,
	Vector3 = EXT_XYZ,
	Vector3int16 = EXT_XYZ,
	Color3 = makeExt({ "R", "G", "B" }),
	UDim = makeExt({ "Scale", "Offset" }),
	NumberRange = makeExt({ "Min", "Max" }),
	UDim2 = function(v)
		return {
			{ "X.Scale", v.X.Scale },
			{ "X.Offset", v.X.Offset },
			{ "Y.Scale", v.Y.Scale },
			{ "Y.Offset", v.Y.Offset },
		}
	end,
	Rect = function(v)
		return { { "Min.X", v.Min.X }, { "Min.Y", v.Min.Y }, { "Max.X", v.Max.X }, { "Max.Y", v.Max.Y } }
	end,
	CFrame = function(v)
		local ok, c = pcall(function() return { v:GetComponents() } end)
		if not ok or type(c) ~= "table" or #c < 12 then return nil end
		local out: { { any } } = table.create(12) :: any
		for i = 1, 12 do
			out[i] = { CFRAME_PARTS[i], c[i] }
		end
		return out
	end,
}

function format.datatypeComponents(v: any): (string, { { any } }?)
	local k = util.typeof(v)
	local ext = COMP_EXTRACTORS[k]
	return k, if ext ~= nil then ext(v) else nil
end

local function datatypeDelta(actual: any, expected: any): string?
	local kA, pA = format.datatypeComponents(actual)
	local kB, pB = format.datatypeComponents(expected)
	if kA ~= kB or pA == nil or pB == nil then return nil end
	local diffs: { string } = {}
	for i = 1, if kA == "CFrame" then 3 else #pA do
		local vA, vB = pA[i][2] :: number, pB[i][2] :: number
		if not (vA ~= vA and vB ~= vB) and vA ~= vB then diffs[#diffs + 1] = `{pA[i][1]}={signedDelta(vA - vB)}` end
	end
	if kA == "CFrame" then
		local maxR, rotD = 0, false
		for i = 4, 12 do
			local d = math.abs((pA[i][2] :: number) - (pB[i][2] :: number))
			if d ~= 0 then
				rotD, maxR = true, if d == d and d > maxR then d else maxR
			end
		end
		if rotD then diffs[#diffs + 1] = `rot max Δ={snapNum(maxR)}` end
	end
	return if #diffs > 0 then `Δ {table.concat(diffs, ", ")}` else nil
end

local INST_PROPS = string.split(
	"Name Parent Value Visible Text Position Size Anchored CanCollide Transparency Color AbsolutePosition AbsoluteSize",
	" "
)
local function instLabel(inst: any): (string, string)
	local okC, cls = safeGet(inst, "ClassName")
	local okF, full = safeCall(inst, "GetFullName")
	local cName = if okC and type(cls) == "string" then cls else "Instance"
	if okF and type(full) == "string" then return cName, full end
	local okN, nm = safeGet(inst, "Name")
	return cName, if okN and type(nm) == "string" then nm else "?"
end

local function instDiff(actual: any, expected: any): string?
	if util.typeof(actual) ~= "Instance" or util.typeof(expected) ~= "Instance" or actual == expected then
		return nil
	end
	local eCls, eFull = instLabel(expected)
	local aCls, aFull = instLabel(actual)
	local hdr, diffs: { string } = string.format("expected %s %q, got %s %q", eCls, eFull, aCls, aFull), {}
	if eCls == aCls then
		for _, prop in INST_PROPS do
			if #diffs >= 6 then break end
			local okA, vA = safeGet(actual, prop)
			local okB, vB = safeGet(expected, prop)
			if okA and okB and vA ~= vB then
				diffs[#diffs + 1] = if prop == "Parent"
					then `Parent: {if vB == nil then "nil" else select(2, instLabel(vB))} -> {if vA == nil
						then "nil"
						else select(2, instLabel(vA))}`
					else `{prop}: {renderShort(vB)} -> {renderShort(vA)}`
			end
		end
		if #diffs < 6 then
			local okAA, aA = safeCall(actual, "GetAttributes")
			local okAB, aB = safeCall(expected, "GetAttributes")
			if okAA and okAB and type(aA) == "table" and type(aB) == "table" then
				for _, k in format.mergedKeys(aA, aB) do
					if #diffs >= 6 then break end
					if type(k) == "string" and aA[k] ~= aB[k] then
						diffs[#diffs + 1] = `attr[{k}]: {renderShort(aB[k])} -> {renderShort(aA[k])}`
					end
				end
			end
		end
		if #diffs < 6 then
			local okTA, tA = safeCall(actual, "GetTags")
			local okTB, tB = safeCall(expected, "GetTags")
			if okTA and okTB and type(tA) == "table" and type(tB) == "table" then
				local sA, sB = table.concat(tA, ","), table.concat(tB, ",")
				if sA ~= sB then diffs[#diffs + 1] = `tags: [{sB}] -> [{sA}]` end
			end
		end
		if #diffs < 6 then
			local okCA, cA = safeCall(actual, "GetChildren")
			local okCB, cB = safeCall(expected, "GetChildren")
			if okCA and okCB and type(cA) == "table" and type(cB) == "table" and #cA ~= #cB then
				diffs[#diffs + 1] = `children: {#cB} -> {#cA}`
			end
		end
	end
	return if #diffs > 0 then `{hdr}; {table.concat(diffs, ", ")}` else hdr
end

local function diffLinesCore(expStr: string, actStr: string, withHdr: boolean): (number, number, string)
	local eL, aL = string.split(expStr, "\n"), string.split(actStr, "\n")
	local n, m = #eL, #aL
	if withHdr and n == m then
		local crlf = true
		for i = 1, n do
			if (string.gsub(eL[i], "\r$", "")) ~= (string.gsub(aL[i], "\r$", "")) then
				crlf = false
				break
			end
		end
		if crlf then return n, m, "  line endings differ (\\r\\n vs \\n)" end
	end
	local ops: { { string } } = {}
	if n * m <= 40000 then
		local dp: { { number } } = table.create(n + 1) :: any
		for i = 1, n + 1 do
			dp[i] = table.create(m + 1, 0)
		end
		for i = n, 1, -1 do
			local row, nxt, el = dp[i], dp[i + 1], eL[i]
			for j = m, 1, -1 do
				row[j] = if el == aL[j] then nxt[j + 1] + 1 else math.max(nxt[j], row[j + 1])
			end
		end
		local i, j = 1, 1
		while i <= n or j <= m do
			if i <= n and j <= m and eL[i] == aL[j] then
				ops[#ops + 1], i, j = { " ", eL[i] }, i + 1, j + 1
			elseif i <= n and (j > m or dp[i + 1][j] >= dp[i][j + 1]) then
				ops[#ops + 1], i = { "-", eL[i] }, i + 1
			else
				ops[#ops + 1], j = { "+", aL[j] }, j + 1
			end
		end
	else
		for idx = 1, math.max(n, m) do
			local e, a = eL[idx], aL[idx]
			if e == a then
				ops[#ops + 1] = { " ", e }
			else
				if e ~= nil then ops[#ops + 1] = { "-", e } end
				if a ~= nil then ops[#ops + 1] = { "+", a } end
			end
		end
	end
	local keep: { [number]: boolean } = {}
	for idx, op in ops do
		if op[1] ~= " " then
			keep[idx], keep[idx - 1], keep[idx + 1] = true, idx > 1 or keep[idx - 1], idx < #ops or keep[idx + 1]
		end
	end
	local out: { string }, emitted, rem, lastK = if withHdr then { "  --- expected", "  +++ actual" } else {}, 0, 0, 0
	local sepLine = if withHdr then "  @@ … @@" else "@@ … @@"
	local function push(line: string)
		if emitted < 24 then
			out[#out + 1], emitted = line, emitted + 1
		else
			rem += 1
		end
	end
	for idx, op in ops do
		if keep[idx] then
			if lastK > 0 and idx > lastK + 1 then push(sepLine) end
			lastK = idx
			local pfx = if withHdr
				then (if op[1] == " " then "   " else ` {op[1]} `)
				else (if op[1] == " " then "  " else `{op[1]} `)
			push(`{pfx}{op[2]}`)
		end
	end
	if rem > 0 then out[#out + 1] = if withHdr then `  … (+{rem} more diff lines)` else `… and {rem} more lines` end
	return n, m, table.concat(out, "\n")
end

function format.lineDiff(expText: string, actText: string): string
	return (select(3, diffLinesCore(expText, actText, false)))
end

local function safeReadField(c: any, k: any, raw: boolean): (boolean, any)
	local t = type(c)
	if t == "table" then
		if isMatcher(c) then return false, nil end
		local d = rawget(c, k)
		if raw or d ~= nil or getmetatable(c) == nil then return true, d end
		local ok, v = safeGet(c, k)
		return ok, if ok then v else nil
	elseif not raw and t == "userdata" then
		local ok, v = safeGet(c, k)
		return ok, if ok then v else nil
	end
	return false, nil
end

local function collectDiffs(a: any, b: any, path: { any }, st: any, raw: boolean)
	if st.total >= MAX_DIFF_SCAN then return end
	local function rec(p: { any }, note: string?)
		st.total += 1
		if #st.diffs < MAX_DIFF_LINES then st.diffs[#st.diffs + 1] = { path = table.clone(p), note = note } end
	end
	if not raw and isMatcher(b) then
		local check = rawget(b, "check")
		if type(check) == "function" then
			local ok, sp, why = (check :: any)(a, path)
			if not ok then rec(sp or path, why) end
			return
		end
	end
	local tA = type(a)
	if tA ~= type(b) then return rec(path, nil) end
	if tA == "number" then
		if a ~= a and b ~= b then return end
		if a ~= b then
			rec(path, nil)
		elseif raw and a == 0 and 1 / a ~= 1 / b then
			rec(path, "signed zero mismatch (-0.0 vs +0.0)")
		end
		return
	elseif tA == "vector" then
		if not util.equal(a, b, raw) then rec(path, datatypeDelta(a, b)) end
		return
	end
	if if raw then rawequal(a, b) else a == b then return end
	if tA == "buffer" then
		if not bytes.equal(a, b) then rec(path, bytes.diff(a, b)) end
		return
	elseif tA ~= "table" then
		if not (raw and a == b) then rec(path, instDiff(a, b) or datatypeDelta(a, b)) end
		return
	end
	if not raw and (getmetatable(a) ~= nil or getmetatable(b) ~= nil) then
		return rec(
			path,
			if util.doubleTag(a) ~= nil or util.doubleTag(b) ~= nil
				then instDiff(a, b) or datatypeDelta(a, b)
				else "tables with metatables compare by identity or __eq; use sert.exact(expected) to compare raw fields"
		)
	end
	local vA, cA = st.visiting[a], st.equalCache[a]
	if (vA ~= nil and vA[b]) or (cA ~= nil and cA[b]) then return end
	vA = vA or {}
	st.visiting[a], vA[b] = vA, true
	local before = st.total
	for _, k in format.mergedKeys(a, b) do
		if st.total >= MAX_DIFF_SCAN then break end
		path[#path + 1] = k
		local _, v1 = safeReadField(a, k, raw)
		local _, v2 = safeReadField(b, k, raw)
		collectDiffs(v1, v2, path, st, raw)
		path[#path] = nil
	end
	vA[b] = nil
	if st.total == before then
		local eqA = st.equalCache[a] or {}
		st.equalCache[a], eqA[b] = eqA, true
	end
end

local function stepField(cur: any, broken: boolean, k: any, isRaw: boolean, allowP: boolean): (any, boolean)
	if broken then return cur, true end
	if allowP and isMatcher(cur) then
		local p = rawget(cur, "_partial")
		if type(p) ~= "table" then return cur, true end
		cur, isRaw = p, false
	end
	local ok, nxt = safeReadField(cur, k, isRaw)
	return if ok then nxt else UNREADABLE, not ok
end

function format.diff(actual: any, expected: any, raw: boolean?): string?
	local isRaw, st: any = raw == true, { diffs = {}, total = 0, visiting = {}, equalCache = {} }
	collectDiffs(actual, expected, {}, st, isRaw)
	if #st.diffs == 0 then return nil end
	local lines: { string } = {}
	for _, d in st.diffs do
		local here, there, hb, tb, pParts = actual, expected, false, false, table.create(#d.path)
		for i, k in d.path do
			pParts[i] = if isIdent(k) then `.{k}` else `[{renderShort(k)}]`
			here, hb = stepField(here, hb, k, isRaw, false)
			there, tb = stepField(there, tb, k, isRaw, true)
		end
		local where, note = if #d.path > 0 then `actual{table.concat(pParts)}: ` else "", d.note
		if
			type(here) == "string"
			and type(there) == "string"
			and here ~= there
			and (string.find(here, "\n", 1, true) ~= nil or string.find(there, "\n", 1, true) ~= nil)
		then
			local ec, ac, blk = diffLinesCore(there, here, true)
			lines[#lines + 1] =
				`{where}multiline strings differ ({ec} expected {if ec == 1 then "line" else "lines"}, {ac} actual {if ac
						== 1
					then "line"
					else "lines"}):\n{blk}`
		else
			local rT = if there == UNREADABLE then "<unreadable>" else format.repr(there)
			local rH = if here == UNREADABLE then "<unreadable>" else format.repr(here)
			lines[#lines + 1] = `{where}expected {rT}, got {rH}{if note and note ~= "" then ` ({note})` else ""}`
		end
	end
	if st.total > MAX_DIFF_LINES then lines[#lines + 1] = `… and {st.total - MAX_DIFF_LINES} more differences` end
	local fp: { any } = st.diffs[1].path
	if #fp > 0 then
		lines[#lines + 1] = `  expected: {render(expected, 1, DIFF_LIMITS, fp, 1, {})}`
		lines[#lines + 1] = `  actual:   {render(actual, 1, DIFF_LIMITS, fp, 1, {})}`
	end
	return table.concat(lines, "\n")
end

function format.errorText(err: any): string
	local ok, txt = pcall(function(): any
		if type(err) == "table" then
			local mt = getmetatable(err)
			if not (type(mt) == "table" and rawget(mt, "__tostring") ~= nil) then return format.repr(err) end
		end
		local sOk, str = safeStr(err)
		if not sOk then error("tostring failed", 0) end
		return str
	end)
	return if ok and type(txt) == "string" then util.stripStagePrefix(txt) else `<{util.typeof(err)} error>`
end

function format.array<T>(list: T): T
	arrays[list] = true
	return list
end

export type JsonOptions = {
	strict: boolean?,
	buffer: ((value: buffer) -> string)?,
	revive: ((object: { [string]: any }) -> any)?,
	prefix: string?,
}
local LENIENT: JsonOptions = {}
local function jsonFail(o: JsonOptions, m: string): never error(`{o.prefix or ""}{m}`, 0) end

local function encodeJsonBuf(v: any, depth: number, o: JsonOptions, seen: { [any]: boolean }, out: { string })
	local strict = o.strict == true
	if depth > 100 then
		if strict then jsonFail(o, "nesting too deep") end
		out[#out + 1] = "null"
		return
	end
	local k = type(v)
	if v == nil then
		out[#out + 1] = "null"
	elseif k == "boolean" then
		out[#out + 1] = if v then "true" else "false"
	elseif k == "number" then
		if v ~= v or v == math.huge or v == -math.huge then
			if strict then jsonFail(o, "can't convert a non-finite number to JSON") end
			out[#out + 1] = "null"
		elseif v % 1 == 0 and math.abs(v) < 2 ^ 53 then
			out[#out + 1] = string.format("%d", v)
		else
			out[#out + 1] = if strict then tostring(v) else string.format("%.17g", v)
		end
	elseif k == "string" then
		out[#out + 1] = quote(v)
	elseif k == "buffer" and o.buffer ~= nil then
		out[#out + 1] = o.buffer(v)
	elseif k == "table" then
		if seen[v] then
			if strict then jsonFail(o, "nesting too deep") end
			out[#out + 1] = "null"
			return
		end
		seen[v] = true
		local n, cnt, maxI, allPos = #v, 0, 0, true
		for key in next, v do
			cnt += 1
			if type(key) == "number" and key >= 1 and key % 1 == 0 then
				if key > maxI then maxI = key end
			else
				allPos = false
			end
		end
		local arrLen: number? = if strict
			then (if allPos and (cnt == n or (cnt > 0 and maxI <= 1024)) then math.max(n, maxI) else nil)
			elseif (cnt > 0 and allPos and cnt == n) or (cnt == 0 and arrays[v]) then n
			else nil
		if arrLen ~= nil then
			out[#out + 1] = "["
			for i = 1, arrLen do
				if i > 1 then out[#out + 1] = "," end
				encodeJsonBuf(rawget(v, i), depth + 1, o, seen, out)
			end
			out[#out + 1], seen[v] = "]", nil
			return
		end
		local byK: { [string]: any }, isStrK: { [string]: boolean }, kList: { string } = {}, {}, {}
		for key: any, item in next, v do
			local isS = type(key) == "string"
			if strict and not isS then jsonFail(o, "can't convert a table with mixed or non-string keys to JSON") end
			local ks = if isS then key :: string else select(2, safeStr(key))
			if byK[ks] == nil and not isStrK[ks] then
				kList[#kList + 1], byK[ks], isStrK[ks] = ks, item, isS
			elseif isS and not isStrK[ks] then
				byK[ks], isStrK[ks] = item, true
			end
		end
		table.sort(kList)
		out[#out + 1] = "{"
		for i, ks in kList do
			if i > 1 then out[#out + 1] = "," end
			out[#out + 1] = quote(ks) .. ":"
			encodeJsonBuf(byK[ks], depth + 1, o, seen, out)
		end
		out[#out + 1], seen[v] = "}", nil
	else
		if strict then jsonFail(o, `can't convert a {util.typeof(v)} to JSON`) end
		out[#out + 1] = quote(select(2, safeStr(v)))
	end
end

function format.json(v: any, o: JsonOptions?): string
	local out: { string } = {}
	encodeJsonBuf(v, 0, o or LENIENT, {}, out)
	return table.concat(out)
end

function format.jsonDecode(text: string, options: JsonOptions?): any
	local o = options or LENIENT
	local revive, at, len = o.revive, 1, #text
	local function fail(m: string): never return jsonFail(o, m) end
	local function skip() at = string.find(text, "[^ \t\r\n]", at) or len + 1 end
	local function expect(lit: string)
		if string.sub(text, at, at + #lit - 1) ~= lit then fail(`invalid JSON at character {at}`) end
		at += #lit
	end
	local function hex4(): number
		local h = string.sub(text, at, at + 3)
		if string.match(h, "^%x%x%x%x$") == nil then fail("invalid \\u escape") end
		at += 4
		return tonumber(h, 16) :: number
	end
	local parseVal: () -> any
	local function parseStr(): string
		expect('"')
		local parts = {}
		while true do
			local stop = string.find(text, '["\\]', at)
			if stop == nil then return fail("unterminated string") end
			parts[#parts + 1], at = string.sub(text, at, stop - 1), stop
			if string.sub(text, at, at) == '"' then
				at += 1
				return table.concat(parts)
			end
			local esc = string.sub(text, at + 1, at + 1)
			if esc == "u" then
				at += 2
				local code = hex4()
				if code >= 0xD800 and code <= 0xDBFF then
					if string.sub(text, at, at + 1) ~= "\\u" then fail("unpaired high surrogate") end
					at += 2
					local low = hex4()
					if low < 0xDC00 or low > 0xDFFF then fail("unpaired high surrogate") end
					code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
				elseif code >= 0xDC00 and code <= 0xDFFF then
					fail("unpaired low surrogate")
				end
				parts[#parts + 1] = utf8.char(code)
			else
				local u = UNESC[esc]
				if u == nil then fail(`invalid escape sequence '\\{esc}'`) end
				parts[#parts + 1], at = u, at + 2
			end
		end
	end
	function parseVal(): any
		skip()
		local ch = string.sub(text, at, at)
		if ch == "{" or ch == "[" then
			local close, isObj, obj: any, arrIdx = if ch == "{" then "}" else "]", ch == "{", {}, 0
			at += 1
			skip()
			if string.sub(text, at, at) ~= close then
				while true do
					if isObj then
						skip()
						local k = parseStr()
						skip()
						expect(":")
						obj[k] = parseVal()
					else
						arrIdx += 1
						obj[arrIdx] = parseVal()
					end
					skip()
					if string.sub(text, at, at) == close then break end
					expect(",")
				end
			end
			at += 1
			return if isObj and revive ~= nil then revive(obj) else obj
		elseif ch == '"' then
			return parseStr()
		elseif ch == "t" then
			expect("true")
			return true
		elseif ch == "f" then
			expect("false")
			return false
		elseif ch == "n" then
			expect("null")
			return nil
		end
		local tok = string.match(text, "^[^ \t\r\n,%]}]+", at)
		if tok == nil then fail(`invalid JSON at character {at}`) end
		local intP, rest = string.match(tok :: string, "^(%-?%d+)(.*)$")
		if intP == nil or string.match(intP, "^%-?0%d") ~= nil then fail(`invalid JSON number at character {at}`) end
		local r = rest :: string
		if
			r ~= ""
			and string.match(r, "^%.%d+$") == nil
			and string.match(r, "^[eE][+-]?%d+$") == nil
			and string.match(r, "^%.%d+[eE][+-]?%d+$") == nil
		then
			fail(`invalid JSON number at character {at}`)
		end
		local parsed = tonumber(tok)
		if parsed == nil then fail(`invalid JSON at character {at}`) end
		at += #(tok :: string)
		return parsed
	end
	local val = parseVal()
	skip()
	if at <= len then fail("trailing characters after JSON value") end
	return val
end

local function sanitizeJson(v: any, depth: number, lim: number, seen: { [any]: boolean }): any
	local k = type(v)
	if v == nil or k == "boolean" then
		return v
	elseif k == "number" then
		return if v == v and math.abs(v) ~= math.huge then v elseif v ~= v then "nan" else tostring(v)
	elseif k == "string" then
		return if #v > 1024 then string.sub(v, 1, 1021) .. "..." else v
	elseif k == "table" and not isMatcher(v) and util.doubleTag(v) == nil and getmetatable(v) == nil then
		if seen[v] then
			return "<cycle>"
		elseif depth > lim then
			return "{…}"
		end
		seen[v] = true
		local keys, n, out: { [any]: any } = sortedKeys(v), #v, {}
		if #keys == n and (n == 0 or (keys[1] == 1 and keys[n] == n)) then
			for i = 1, math.min(n, 16) do
				out[i] = sanitizeJson(rawget(v, i), depth + 1, lim, seen)
			end
			if n > 16 then out[#out + 1] = `… {n - 16} more` end
		else
			for i, key in keys do
				if i > 16 then
					out["…"] = `{#keys - 16} more`
					break
				end
				out[select(2, safeStr(key))] = sanitizeJson(rawget(v, key), depth + 1, lim, seen)
			end
		end
		seen[v] = nil
		return out
	end
	if util.typeof(v) == "Instance" then
		local cls, full = instLabel(v)
		return string.format("%s %q", cls, full)
	end
	return format.repr(v)
end
function format.jsonValue(v: any, maxDepth: number?): any return sanitizeJson(v, 1, maxDepth or 3, {}) end

local function fmtV3(k: string, v: any): string return `{k}.new({snapNum(v.X)}, {snapNum(v.Y)}, {snapNum(v.Z)})` end
local function fmtSeq(name: string, kps: { any }, fn: (any) -> string): string
	local p = table.create(#kps)
	for i, kp in kps do
		p[i] = fn(kp)
	end
	return `{name}.new(\{{table.concat(p, ", ")}})`
end
local DT_FMT: { [string]: (v: any) -> string } = {
	BrickColor = function(v) return `BrickColor.new({quote(v.Name)})` end,
	Region3 = function(v)
		local c, h = v.CFrame.Position, v.Size * 0.5
		return `Region3.new({fmtV3("Vector3", c - h)}, {fmtV3("Vector3", c + h)})`
	end,
	Region3int16 = function(v)
		return `Region3int16.new({fmtV3("Vector3int16", v.Min)}, {fmtV3("Vector3int16", v.Max)})`
	end,
	Ray = function(v) return `Ray.new({fmtV3("Vector3", v.Origin)}, {fmtV3("Vector3", v.Direction)})` end,
	ColorSequence = function(v)
		return fmtSeq("ColorSequence", v.Keypoints, function(kp)
			local c = kp.Value
			return `ColorSequenceKeypoint.new({snapNum(kp.Time)}, Color3.new({snapNum(c.R)}, {snapNum(c.G)}, {snapNum(
				c.B
			)}))`
		end)
	end,
	NumberSequence = function(v)
		return fmtSeq(
			"NumberSequence",
			v.Keypoints,
			function(kp)
				return `NumberSequenceKeypoint.new({snapNum(kp.Time)}, {snapNum(kp.Value)}, {snapNum(kp.Envelope)})`
			end
		)
	end,
	TweenInfo = function(v)
		return `TweenInfo.new({snapNum(v.Time)}, {tostring(v.EasingStyle)}, {tostring(v.EasingDirection)}, {snapNum(
			v.RepeatCount
		)}, {tostring(v.Reverses)}, {snapNum(v.DelayTime)})`
	end,
	Font = function(v) return `Font.new({quote(v.Family)}, {tostring(v.Weight)}, {tostring(v.Style)})` end,
	DateTime = function(v) return `DateTime.fromUnixTimestampMillis({snapNum(v.UnixTimestampMillis)})` end,
	EnumItem = tostring :: any,
	Enum = tostring :: any,
}
local function fmtDatatype(k: string, v: any): string
	if DT_FMT[k] ~= nil then
		local ok, r = pcall(DT_FMT[k], v)
		if ok and type(r) == "string" then return r end
	end
	if COMP_EXTRACTORS[k] ~= nil and k ~= "vector" then
		local ok, comps = pcall(COMP_EXTRACTORS[k], v)
		if ok and comps ~= nil then
			local p = table.create(#comps)
			for i, pair in comps do
				p[i] = snapNum(pair[2] :: number)
			end
			return `{k}.new({table.concat(p, ", ")})`
		end
	end
	local _, txt = safeStr(v)
	return if k == "userdata" then txt else `{k}({txt})`
end

local function appendInstSnap(inst: any, depth: number, firstPfx: string, lines: { string }, anc: { [any]: boolean })
	local pfx = if #lines == 0 and firstPfx ~= "" then firstPfx elseif depth == 0 then "" else string.rep("  ", depth)
	if anc[inst] then
		lines[#lines + 1] = `{pfx}<cycle Instance>`
		return
	end
	anc[inst] = true
	local okC, cls = safeGet(inst, "ClassName")
	local okN, nm = safeGet(inst, "Name")
	local attrs: { string } = {}
	local okG, isGui = safeCall(inst, "IsA", "GuiBase2d")
	if okG and isGui then
		for _, pair in { { "AbsolutePosition", "pos" }, { "AbsoluteSize", "size" } } do
			local okV, vec = safeGet(inst, pair[1])
			if okV and vec ~= nil then
				local okXY, x, y = pcall(function() return vec.X, vec.Y end)
				if okXY and type(x) == "number" and type(y) == "number" then
					attrs[#attrs + 1] = `{pair[2]}=({snapNum(x)}, {snapNum(y)})`
				end
			end
		end
		local okV, vis = safeGet(inst, "Visible")
		if okV and type(vis) == "boolean" then attrs[#attrs + 1] = `visible={tostring(vis)}` end
		local okT, txt = safeGet(inst, "Text")
		if okT and type(txt) == "string" then attrs[#attrs + 1] = `text={quote(txt)}` end
	end
	local sfx = if #attrs > 0 then ` [{table.concat(attrs, " ")}]` else ""
	lines[#lines + 1] = `{pfx}{if okC and type(cls) == "string" then cls else "Instance"} {quote(
		if okN and type(nm) == "string" then nm else ""
	)}{sfx}`
	local okCh, ch = safeCall(inst, "GetChildren")
	if okCh and type(ch) == "table" then
		for _, c in ch do
			appendInstSnap(c, depth + 1, "", lines, anc)
		end
	end
	anc[inst] = nil
end

local function snapRender(v: any, depth: number, anc: { [any]: boolean }): string
	local t = type(v)
	if t == "nil" or t == "boolean" then
		return tostring(v)
	elseif t == "number" then
		return fmtNum(v)
	elseif t == "string" then
		return quote(v)
	elseif t == "buffer" then
		local n = buffer.len(v)
		return if n == 0 then "buffer(0)" else `buffer({n}) {bytes.hex(v)}`
	elseif t == "vector" or t == "userdata" then
		local k = util.typeof(v)
		if k == "Instance" then
			local ls = {}
			appendInstSnap(v, depth, "", ls, anc)
			return table.concat(ls, "\n")
		end
		return fmtDatatype(k, v)
	elseif t ~= "table" then
		return `<{t}>`
	end
	if isMatcher(v) then
		local d = rawget(v, "description")
		return if type(d) == "string" then d else "<matcher>"
	end
	local dbl = util.doubleTag(v)
	if dbl == "Instance" then
		local ls = {}
		appendInstSnap(v, depth, "", ls, anc)
		return table.concat(ls, "\n")
	elseif dbl ~= nil then
		return fmtDatatype(dbl, v)
	end
	if anc[v] then return "<cycle>" end
	local keys = sortedKeys(v)
	if #keys == 0 then return "{}" end
	anc[v] = true
	local rk: { [any]: string }? = nil
	for _, k in keys do
		if type(k) == "table" then
			rk = rk or {}
			(rk :: { [any]: string })[k] = snapRender(k, depth + 1, anc)
		end
	end
	if rk ~= nil then
		local map = rk
		table.sort(keys, function(a, b)
			local rA, rB = KEY_RANK[type(a)] or 3, KEY_RANK[type(b)] or 3
			return if rA ~= rB
				then rA < rB
				elseif type(a) == "table" and type(b) == "table" then map[a] < map[b]
				else keyBefore(a, b)
		end)
	end
	local cInd, lines, arrIdx = string.rep("  ", depth + 1), { "{" }, 1
	for _, k in keys do
		local val = rawget(v, k)
		local kp = if k == arrIdx then "" elseif isIdent(k) then `{k} = ` else `[{snapRender(k, depth + 1, anc)}] = `
		if k == arrIdx then
			arrIdx += 1
		end
		if
			(type(val) == "userdata" and util.typeof(val) == "Instance")
			or (type(val) == "table" and util.doubleTag(val) == "Instance")
		then
			local il: { string } = {}
			appendInstSnap(val, depth + 1, `{cInd}{kp}`, il, anc)
			il[#il] ..= ","
			table.move(il, 1, #il, #lines + 1, lines)
		else
			lines[#lines + 1] = `{cInd}{kp}{snapRender(val, depth + 1, anc)},`
		end
	end
	anc[v] = nil
	lines[#lines + 1] = string.rep("  ", depth) .. "}"
	return table.concat(lines, "\n")
end

function format.snapshot(v: any): string return snapRender(v, 0, {}) end

return table.freeze(format)

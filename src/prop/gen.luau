--!strict
-- Composable property generators (`sert.gen`). Every generator is `(g: GenContext) -> T` drawing from `sert.prop`'s tape.
local prop = require("../prop")
local propInternal = require("./internal")
local util = require("../core/util")

local IS_ROBLOX = (game :: any) ~= nil
local DT: any = if IS_ROBLOX then nil else require("../engine/datatypes")
local Vector2Lib: any, Vector3Lib: any =
	if IS_ROBLOX then Vector2 else DT.Vector2, if IS_ROBLOX then Vector3 else DT.Vector3
local Color3Lib: any, UDimLib: any = if IS_ROBLOX then Color3 else DT.Color3, if IS_ROBLOX then UDim else DT.UDim
local UDim2Lib: any, CFrameLib: any = if IS_ROBLOX then UDim2 else DT.UDim2, if IS_ROBLOX then CFrame else DT.CFrame
local NumberRangeLib: any, RectLib: any =
	if IS_ROBLOX then NumberRange else DT.NumberRange, if IS_ROBLOX then Rect else DT.Rect

local equal, mark, checkBounds = util.equal, propInternal.markGenerator, propInternal.checkBounds
type Gen = prop.GenContext
export type Generator<T> = prop.Generator<T>
export type FloatOptions = { nan: boolean?, inf: boolean?, negZero: boolean? }
export type IdentOptions = { maxLen: number?, allowReserved: boolean? }

local gen = { CHARACTERS = propInternal.CHARACTERS }
local function failOut(m: string): never error(m, util.outside()) end
local function called(api: string, ex: string, first: any)
	if propInternal.isGen(first) then failOut(`{api}(…) makes a generator: pass {ex}, not {api}`) end
end
local function checkDepth(api: string, label: string, d: number?, def: number?): number
	called(api, `{api}()`, d)
	local n = if d ~= nil then d else (def or 2)
	if n ~= math.floor(n) or n < 0 then failOut(`{api}: expected an integer {label} >= 0, got {n}`) end
	return n
end

function gen.custom<T>(fn: Generator<T>): Generator<T>
	if type(fn) ~= "function" then failOut(`gen.custom: expected a function, got {util.typeof(fn)}`) end
	return mark(fn)
end
function gen.int(lo: number, hi: number): Generator<number>
	called("gen.int", "gen.int(1, 10)", lo)
	propInternal.checkIntRange("gen.int", lo, hi)
	return mark(function(g: Gen): number return propInternal.drawInt(g, lo, hi) end)
end
function gen.float(lo: number, hi: number, opts: FloatOptions?): Generator<number>
	called("gen.float", "gen.float(0, 1)", lo)
	propInternal.checkRange("gen.float", lo, hi, false)
	local specials: { number } = {}
	if opts ~= nil then
		for k in next, opts :: any do
			if k ~= "nan" and k ~= "inf" and k ~= "negZero" then
				failOut(`gen.float: unknown option {tostring(k)} (nan, inf, negZero)`)
			end
		end
		if opts.negZero then specials[#specials + 1] = -0.0 end
		if opts.inf then
			specials[#specials + 1], specials[#specials + 2] = math.huge, -math.huge
		end
		if opts.nan then specials[#specials + 1] = 0 / 0 end
	end
	if #specials == 0 then
		return mark(function(g: Gen): number return propInternal.drawFloat(g, lo, hi) end)
	end
	local width = propInternal.floatDrawWidth(lo, hi)
	return mark(function(g: Gen): number
		local tag = propInternal.drawTag(g, #specials, 0.1)
		if tag == 0 then return propInternal.drawFloat(g, lo, hi) end
		for _ = 1, width do
			propInternal.drawZero(g)
		end
		return specials[tag]
	end)
end
function gen.bool(p: number?): Generator<boolean>
	called("gen.bool", "gen.bool()", p)
	if p ~= nil and (type(p) ~= "number" or not (p >= 0 and p <= 1)) then
		failOut(`gen.bool: expected probability p in [0, 1], got {tostring(p)}`)
	end
	return mark(function(g: Gen): boolean return g:bool(p) end)
end
function gen.constant<T>(v: T): Generator<T>
	called("gen.constant", "gen.constant(value)", v)
	return mark(function(_: Gen): T return v end)
end
function gen.pick<T>(list: { T }): Generator<T>
	called("gen.pick", "gen.pick(list)", list)
	if #list == 0 then failOut("gen.pick: an empty list") end
	return mark(function(g: Gen): T return g:pick(list) end)
end
function gen.oneOf(gens: { Generator<any> }): Generator<any>
	called("gen.oneOf", "gen.oneOf(gens)", gens)
	if #gens == 0 then failOut("gen.oneOf: no generators") end
	return mark(function(g: Gen): any return g:pick(gens)(g) end)
end
function gen.frequency(pairs: { { any } }): Generator<any>
	called("gen.frequency", "gen.frequency(pairs)", pairs)
	local total = 0
	for _, p in pairs do
		total += math.max(p[1] :: number, 0)
	end
	if total <= 0 then failOut("gen.frequency: no weight") end
	local items = table.clone(pairs)
	return mark(function(g: Gen): any return (g:weighted(items) :: Generator<any>)(g) end)
end
function gen.optional<T>(src: Generator<T>, absent: number?, present: number?): Generator<T?>
	called("gen.optional", "gen.optional(source)", src)
	return gen.frequency({ { absent or 1, gen.constant(nil) }, { present or 1, src } })
end
function gen.list<T>(el: Generator<T>, min: number?, max: number?): Generator<{ T }>
	called("gen.list", "gen.list(element)", el)
	local least = checkBounds("gen.list", min, max)
	return mark(function(g: Gen): { T } return g:list(el, least, max) end)
end
function gen.record(shape: { [string]: any }): Generator<{ [string]: any }>
	called("gen.record", "gen.record(shape)", shape)
	return mark(function(g: Gen): { [string]: any } return g:record(shape) end)
end
function gen.dict<K, V>(key: Generator<K>, val: Generator<V>, min: number?, max: number?): Generator<{ [K]: V }>
	called("gen.dict", "gen.dict(key, value)", key)
	checkBounds("gen.dict", min, max)
	return mark(function(g: Gen): { [K]: V } return g:dict(key, val, min, max) end)
end
function gen.tuple(first: { Generator<any> } | Generator<any>, ...: Generator<any>): Generator<{ any }>
	called("gen.tuple", "gen.tuple(gens)", first)
	local gens: { Generator<any> } = if type(first) == "table" then first else { first :: Generator<any>, ... }
	return mark(function(g: Gen): { any } return g:tuple(gens) end)
end
function gen.string(charset: (string | Generator<string>)?, min: number?, max: number?): Generator<string>
	called("gen.string", "gen.string()", charset)
	if charset == "" then failOut("gen.string: an empty charset") end
	checkBounds("gen.string", min, max)
	return mark(function(g: Gen): string return g:string(charset, min, max) end)
end
function gen.map<A, B>(src: Generator<A>, fn: (A) -> B): Generator<B>
	called("gen.map", "gen.map(source, fn)", src)
	return mark(function(g: Gen): B return fn(src(g)) end)
end
function gen.bind<A, B>(src: Generator<A>, fn: (A) -> Generator<B>): Generator<B>
	called("gen.bind", "gen.bind(source, fn)", src)
	return mark(function(g: Gen): B return fn(src(g))(g) end)
end
function gen.bytes(min: number?, max: number?): Generator<buffer>
	called("gen.bytes", "gen.bytes()", min)
	local least = checkBounds("gen.bytes", min, max)
	return mark(function(g: Gen): buffer return g:bytes(least, max) end)
end

function gen.filter<T>(src: Generator<T>, pred: (T) -> boolean, maxTries: number?): Generator<T>
	called("gen.filter", "gen.filter(source, predicate)", src)
	local limit = maxTries or 100
	if limit < 1 then failOut("gen.filter: expected maxTries >= 1") end
	local file, line = debug.info(util.outside(), "sl")
	local made = if file ~= nil then `{file}:{line}` else "?"
	return mark(function(g: Gen): T
		local first = propInternal.mark(g)
		for att = 1, limit do
			local aMark, v = propInternal.mark(g), src(g)
			if pred(v) then
				if att > 1 then
					local full = propInternal.tape(g)
					propInternal.hint(g, first, #full, table.move(full, aMark, #full, 1, {}))
				end
				return v
			end
		end
		return propInternal.exhaust(g, `gen.filter ({made}): predicate not satisfied after {limit} attempts`, 0)
	end)
end

local NAN, NEG_ZERO = {}, {}
local function addUnique(out: { any }, seen: { [any]: boolean }, deep: { any }, item: any): boolean
	if item == nil then return false end
	local k = type(item)
	if k == "table" or k == "buffer" then
		for _, o in deep do
			if equal(item, o, true) then return false end
		end
		deep[#deep + 1] = item
	else
		local key: any = if item ~= item then NAN elseif item == 0 and 1 / item < 0 then NEG_ZERO else item
		if seen[key] then return false end
		seen[key] = true
	end
	out[#out + 1] = item
	return true
end

function gen.uniqueList<T>(el: Generator<T>, min: number?, max: number?): Generator<{ T }>
	called("gen.uniqueList", "gen.uniqueList(element)", el)
	local least = checkBounds("gen.uniqueList", min, max)
	return mark(function(g: Gen): { T }
		local out: { T }, seen: { [any]: boolean }, deep: { any } = {}, {}, {}
		for _, item in g:list(el, least, max) do
			addUnique(out, seen, deep, item)
		end
		if #out < least then
			local s = (g :: any)._s
			for _ = 1, math.max(least * 20, 50) do
				if s ~= nil and s.forced ~= nil and #s.out >= #s.forced then break end
				if addUnique(out, seen, deep, el(g)) and #out >= least then break end
			end
			if #out < least then
				propInternal.exhaust(g, `gen.uniqueList: could not draw {least} unique elements`, 2)
			end
		end
		return out
	end)
end

local function compGen(lbl: string, first: Generator<number>?): Generator<number>
	called(lbl, `{lbl}()`, first)
	return first or gen.float(-1000, 1000)
end
function gen.vector2(xG: Generator<number>?, yG: Generator<number>?): Generator<Vector2>
	local gx = compGen("gen.vector2", xG)
	local gy = yG or gx
	return mark(function(g: Gen): Vector2 return Vector2Lib.new(gx(g), gy(g)) end)
end
function gen.vector3(xG: Generator<number>?, yG: Generator<number>?, zG: Generator<number>?): Generator<Vector3>
	local gx = compGen("gen.vector3", xG)
	local gy, gz = yG or gx, zG or gx
	return mark(function(g: Gen): Vector3 return Vector3Lib.new(gx(g), gy(g), gz(g)) end)
end
function gen.color3(...: never): Generator<Color3>
	called("gen.color3", "gen.color3()", (...))
	return mark(function(g: Gen): Color3 return Color3Lib.fromRGB(g:int(0, 255), g:int(0, 255), g:int(0, 255)) end)
end
function gen.udim(sG: Generator<number>?, oG: Generator<number>?): Generator<UDim>
	called("gen.udim", "gen.udim()", sG)
	local gs, go = sG or gen.float(-2, 2), oG or gen.int(-500, 500)
	return mark(function(g: Gen): UDim return UDimLib.new(gs(g), go(g)) end)
end
function gen.udim2(
	xs: Generator<number>?,
	xo: Generator<number>?,
	ys: Generator<number>?,
	yo: Generator<number>?
): Generator<UDim2>
	called("gen.udim2", "gen.udim2()", xs)
	local gxs, gxo = xs or gen.float(-2, 2), xo or gen.int(-500, 500)
	local gys, gyo = ys or gxs, yo or gxo
	return mark(function(g: Gen): UDim2 return UDim2Lib.new(gxs(g), gxo(g), gys(g), gyo(g)) end)
end
function gen.cframe(posG: Generator<Vector3>?): Generator<CFrame>
	called("gen.cframe", "gen.cframe()", posG)
	local gp: Generator<Vector3>, ga = posG or gen.vector3(), gen.float(-math.pi, math.pi)
	return mark(function(g: Gen): CFrame
		local p: any = gp(g)
		return CFrameLib.new(p.X, p.Y, p.Z) * CFrameLib.fromEulerAnglesXYZ(ga(g), ga(g), ga(g))
	end)
end
function gen.numberRange(loG: Generator<number>?, hiG: Generator<number>?): Generator<NumberRange>
	local ga = compGen("gen.numberRange", loG)
	local gb = hiG or ga
	return mark(function(g: Gen): NumberRange
		local a, b = ga(g), gb(g)
		return NumberRangeLib.new(math.min(a, b), math.max(a, b))
	end)
end
function gen.rect(
	x1G: Generator<number>?,
	y1G: Generator<number>?,
	x2G: Generator<number>?,
	y2G: Generator<number>?
): Generator<Rect>
	local gx1 = compGen("gen.rect", x1G)
	local gy1, gx2 = y1G or gx1, x2G or gx1
	local gy2 = y2G or gy1
	return mark(function(g: Gen): Rect
		local x1, y1, x2, y2 = gx1(g), gy1(g), gx2(g), gy2(g)
		return RectLib.new(math.min(x1, x2), math.min(y1, y2), math.max(x1, x2), math.max(y1, y2))
	end)
end

local UTF8_CLASSES: { { any } } =
	{ { 6, { 0x20, 0x5F } }, { 2, { 0x80, 0x780 } }, { 1, { 0x800, 0xF000 } }, { 1, { 0x10000, 0x100000 } } }
function gen.utf8(min: number?, max: number?): Generator<string>
	called("gen.utf8", "gen.utf8()", min)
	local least = checkBounds("gen.utf8", min, max)
	local function cp(g: Gen): string
		local c = g:weighted(UTF8_CLASSES) :: { number }
		local f, n = c[1], if g.exhaustive then math.min(c[2], math.max(g.size, 1)) else c[2]
		local off = g:int(0, n - 1)
		return utf8.char(
			if f == 0x20
				then 0x20 + (off + 0x41) % 0x5F
				elseif f == 0x800 and 0x800 + off >= 0xD800 then 0x1000 + off
				else f + off
		)
	end
	return mark(function(g: Gen): string return table.concat(g:list(cp, least, max)) end)
end

function gen.set<T>(el: Generator<T>, min: number?, max: number?): Generator<{ [T]: true }>
	called("gen.set", "gen.set(element)", el)
	local least = checkBounds("gen.set", min, max)
	local list = gen.uniqueList(
		mark(function(g: Gen): T
			local v = el(g)
			return if v == v then v else nil :: any
		end),
		least,
		max
	)
	return mark(function(g: Gen): { [T]: true }
		local out = {}
		for _, item in list(g) do
			if item == item then out[item] = true end
		end
		return out :: any
	end)
end

function gen.shuffle<T>(list: { T }): Generator<{ T }>
	called("gen.shuffle", "gen.shuffle(list)", list)
	local items = table.clone(list)
	return mark(function(g: Gen): { T }
		local out = table.clone(items)
		for i = 1, #out - 1 do
			local o = i + g:int(0, #out - i)
			out[i], out[o] = out[o], out[i]
		end
		return out
	end)
end

function gen.subset<T>(list: { T }, min: number?, max: number?): Generator<{ T }>
	called("gen.subset", "gen.subset(list)", list)
	local items, count = table.clone(list), #list
	local least, most = min or 0, max or count
	if least < 0 or most > count or least > most then
		failOut(`gen.subset: expected 0 <= min <= max <= {count}, got {least}, {most}`)
	end
	return mark(function(g: Gen): { T }
		local take, idx: { number } = least + g:int(0, most - least), table.create(count, 0)
		for i = 1, count do
			idx[i] = i
		end
		for i = 1, take do
			local o = i + g:int(0, count - i)
			idx[i], idx[o] = idx[o], idx[i]
		end
		local chosen: { number } = table.move(idx, 1, take, 1, {} :: { number })
		table.sort(chosen)
		local out = table.create(take)
		for i, pos in chosen do
			out[i] = items[pos]
		end
		return out
	end)
end

function gen.lazy<T>(fn: () -> Generator<T>): Generator<T>
	called("gen.lazy", "gen.lazy(fn)", fn)
	local built: Generator<T>? = nil
	return mark(function(g: Gen): T
		built = built or fn()
		return (built :: Generator<T>)(g)
	end)
end
function gen.recursive<T>(base: Generator<T>, extend: (Generator<T>) -> Generator<T>, maxDepth: number): Generator<T>
	called("gen.recursive", "gen.recursive(base, extend, maxDepth)", base)
	local lvl = base
	for _ = 1, checkDepth("gen.recursive", "maxDepth", maxDepth) do
		local deeper = extend(lvl)
		lvl = mark(function(g: Gen): T return if g:bool() then deeper(g) else base(g) end)
	end
	return lvl
end
function gen.enum(enumType: any): Generator<any>
	called("gen.enum", "gen.enum(Enum.Material)", enumType)
	local items = table.clone(enumType:GetEnumItems() :: { any })
	if #items == 0 then failOut(`gen.enum: {tostring(enumType)} has no items`) end
	table.sort(items, function(a: any, b: any): boolean return a.Value < b.Value end)
	return gen.pick(items)
end

local function anyOf(depth: number): Generator<any>
	local kinds: { { any } } = {
		{ 2, gen.bool() },
		{ 3, gen.int(-1000, 1000) },
		{ 2, gen.float(-1000, 1000) },
		{ 3, gen.string(nil, 0, 8) },
		{ 1, gen.bytes(0, 8) },
	}
	if depth > 0 then
		local child = anyOf(depth - 1)
		kinds[#kinds + 1], kinds[#kinds + 2] =
			{ 2, gen.list(child, 0, 4) :: any }, { 2, gen.dict(gen.string("abcdefgh", 1, 4), child, 0, 4) :: any }
	end
	return gen.frequency(kinds)
end
function gen.any(depth: number?): Generator<any> return anyOf(checkDepth("gen.any", "depth", depth, 2)) end

local function makeBoundary(
	cands: { number },
	width: number,
	drawBase: (g: Gen) -> number,
	hintFor: (p: number) -> { number }?
): Generator<number>
	return mark(function(g: Gen): number
		local first, tag = propInternal.mark(g), propInternal.drawTag(g, #cands, 0.7)
		if tag == 0 then return drawBase(g) end
		for _ = 1, width do
			propInternal.drawZero(g)
		end
		local p = cands[tag]
		if not g.exhaustive and width > 0 then
			local h = hintFor(p)
			if h ~= nil then propInternal.hint(g, first, first + width, h) end
		end
		return p
	end)
end

function gen.boundaryInt(lo: number?, hi: number?): Generator<number>
	called("gen.boundaryInt", "gen.boundaryInt()", lo)
	local minLo, maxHi = lo or -2147483648, hi or 2147483647
	propInternal.checkIntRange("gen.boundaryInt", minLo, maxHi)
	local raw = {
		0,
		1,
		-1,
		2,
		-2,
		minLo,
		maxHi,
		minLo + 1,
		maxHi - 1,
		127,
		-128,
		255,
		32767,
		-32768,
		65535,
		2147483647,
		-2147483648,
		9007199254740991,
		-9007199254740991,
	}
	local cands: { number }, seen: { [number]: boolean } = {}, {}
	for _, c in raw do
		if c >= minLo and c <= maxHi and c == math.floor(c) and not seen[c] then
			seen[c], cands[#cands + 1] = true, c
		end
	end
	table.sort(cands, function(a: number, b: number)
		local aa, ab = math.abs(a), math.abs(b)
		return if aa ~= ab then aa < ab else a > b
	end)
	return makeBoundary(
		cands,
		propInternal.intDrawWidth(minLo, maxHi),
		function(g: Gen): number
			if not g.exhaustive then return propInternal.drawInt(g, minLo, maxHi) end
			if minLo < 0 and maxHi > 0 then
				local sp = math.max(g.size, 1)
				return propInternal.drawInt(g, math.max(minLo, -sp), math.min(maxHi, sp))
			end
			return if minLo >= 0
				then propInternal.drawInt(g, minLo, math.min(maxHi, minLo + g.size))
				else propInternal.drawInt(g, math.max(minLo, maxHi - g.size), maxHi)
		end,
		function(p: number): { number }
			return if minLo >= 0
				then { 0, p - minLo }
				elseif maxHi <= 0 then { 0, maxHi - p }
				elseif p >= 0 then { 0, 0, p }
				else { 0, 1, -p - 1 }
		end
	)
end

function gen.boundaryFloat(lo: number?, hi: number?): Generator<number>
	called("gen.boundaryFloat", "gen.boundaryFloat()", lo)
	local minLo, maxHi = lo or -1e6, hi or 1e6
	propInternal.checkRange("gen.boundaryFloat", minLo, maxHi, false)
	local raw =
		{ 0.0, 1.0, -1.0, 1e-9, -1e-9, 0.1 + 0.2, math.pi, minLo, maxHi, minLo + 1e-9, maxHi - 1e-9, 1e-308, 1e308 }
	local sp: { number }, seen: { [number]: boolean } = {}, {}
	for _, c in raw do
		if ((lo == nil and hi == nil) or (c >= minLo and c <= maxHi)) and c == c and math.abs(c) < math.huge then
			local n = if c == 0 then 0 else c
			if not seen[n] then
				seen[n], sp[#sp + 1] = true, n
			end
		end
	end
	table.move({ -0.0, math.huge, -math.huge, 0 / 0 }, 1, 4, #sp + 1, sp)
	local w, orig = propInternal.floatDrawWidth(minLo, maxHi), math.clamp(0, minLo, maxHi)
	local up, down, steps = maxHi - orig, orig - minLo, propInternal.U32 - 1
	return makeBoundary(
		sp,
		w,
		function(g: Gen): number return propInternal.drawFloat(g, minLo, maxHi) end,
		function(p: number): { number }
			if p == p and math.abs(p) < math.huge and p >= minLo and p <= maxHi and not (p == 0 and 1 / p < 0) then
				if up <= 0 then
					return {
						0,
						if p == orig or down <= 0
							then 0
							else math.clamp(math.round((orig - p) / down * steps), 0, steps),
					}
				elseif down <= 0 then
					return {
						0,
						if p == orig or up <= 0
							then 0
							else math.clamp(math.round((p - orig) / up * (steps + 1)), 0, steps),
					}
				elseif p < 0 then
					return { 0, 1, math.clamp(math.round((-p / down) * (steps + 1)) - 1, 0, steps) }
				end
				return { 0, 0, math.clamp(math.round((p / up) * (steps + 1)), 0, steps) }
			end
			return if w == 2 then { 0, 0, 0 } else { 0, 0 }
		end
	)
end

local IDENT_HEAD = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_"
local IDENT_TAIL = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"
local LUAU_KEYWORDS: { [string]: boolean } = {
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

function gen.ident(opts: IdentOptions?): Generator<string>
	called("gen.ident", "gen.ident()", opts)
	local maxLen = if opts ~= nil and opts.maxLen ~= nil then opts.maxLen else 12
	if type(maxLen) ~= "number" or maxLen < 1 or maxLen ~= math.floor(maxLen) or maxLen == math.huge then
		failOut(`gen.ident: expected finite integer maxLen >= 1, got {tostring(maxLen)}`)
	end
	local allowReserved = opts ~= nil and opts.allowReserved == true
	local headGen = gen.int(1, #IDENT_HEAD)
	local tailGen = gen.list(gen.int(1, #IDENT_TAIL), 0, maxLen - 1)
	return mark(function(g: Gen): string
		local h = headGen(g)
		local tail = tailGen(g)
		local parts: { string } = table.create(#tail + 1, "")
		parts[1] = string.sub(IDENT_HEAD, h, h)
		for i = 1, #tail do
			local idx = tail[i]
			parts[i + 1] = string.sub(IDENT_TAIL, idx, idx)
		end
		local s = table.concat(parts)
		if not allowReserved and LUAU_KEYWORDS[s] then
			return if #s + 2 <= maxLen then s .. "_v" else "_" .. string.sub(s, 1, maxLen - 1)
		end
		return s
	end)
end

local EDGE_STRING_CHUNKS: { string } = {
	"a",
	"0",
	" ",
	"\n",
	"\r",
	"\r\n",
	"\t",
	"\0",
	"\\",
	'"',
	"'",
	"`",
	"{",
	"}",
	"[=[",
	"]=]",
	"--",
	"\xc3\xa9",
	"\xf0\x9f\x98\x80",
	"\xe2\x80\x8b",
	"\xd0\xb0",
	"\xff",
	"\xc0\xaf",
	"\\z \n x",
	"\\u{1f600}",
	"\\x41",
}

function gen.edgeString(minChunks: number?, maxChunks: number?): Generator<string>
	called("gen.edgeString", "gen.edgeString()", minChunks)
	local least = checkBounds("gen.edgeString", minChunks, maxChunks)
	local chunkGen = gen.pick(EDGE_STRING_CHUNKS)
	local listGen = gen.list(chunkGen, least, maxChunks or math.max(least, 10))
	return mark(function(g: Gen): string return table.concat(listGen(g)) end)
end

local MALFORMED_STRINGS: { string } = {
	"",
	"\0",
	"a\0b\0c",
	"\255\254\128\192",
	"\192\128\244\144\128\128",
	"\r\n\t\b\27[31m",
	"   \t\n  ",
	"%s%s%n%x",
	"^$()%.[]*+-?",
	"nan",
	"-inf",
	"1e999",
	"<font size='99999'><b>unclosed",
	"</font><stroke thickness='99'>",
	"\226\128\139\240\159\145\168\226\128\141\240\159\146\187",
	string.rep("A", 1024),
}
function gen.malformedString(...: never): Generator<string>
	called("gen.malformedString", "gen.malformedString()", (...))
	return mark(function(g: Gen): string return g:pick(MALFORMED_STRINGS) end)
end

function gen.sparseTable<T>(valGen: Generator<T>?): Generator<{ [any]: any }>
	called("gen.sparseTable", "gen.sparseTable()", valGen)
	local vg: Generator<any> = valGen or gen.int(-100, 100)
	return mark(function(g: Gen): { [any]: any }
		local k = g:int(0, 4)
		if k == 0 then return {} end
		local v1, v2 = vg(g), vg(g)
		if k == 2 then return { [1] = v1, foo = v2 } end
		local v3 = vg(g)
		if k == 1 then
			return { [1] = v1, [100] = v2, [10000] = v3 }
		elseif k == 3 then
			return { [0] = v1, [-1] = v2, [1.5] = v3 }
		end
		return { [1] = v1, [100] = v2, [0] = v3, [-1] = v1, [1.5] = v2, foo = v3 }
	end)
end

local function buildRemotePayload(depth: number): Generator<any>
	local bF, bI, mS = gen.boundaryFloat(), gen.boundaryInt(), gen.malformedString()
	local kinds: { { any } } = {
		{ 2, gen.constant(nil) },
		{ 2, gen.bool() },
		{ 3, bI },
		{ 3, bF },
		{ 3, mS },
		{ 2, gen.vector3(bF) },
		{ 2, gen.cframe(gen.vector3(gen.boundaryFloat(-1e6, 1e6))) },
		{ 1, gen.color3() },
		{ 1, gen.udim2(bF, bI, bF, bI) },
	}
	if depth > 0 then
		local ch = buildRemotePayload(depth - 1)
		kinds[#kinds + 1] = { 2, gen.sparseTable(ch) :: any }
		kinds[#kinds + 1] = {
			1,
			mark(function(g: Gen): any
				local n: any = { value = ch(g) }
				for _ = 1, g:int(1, 5) do
					n = { nested = n }
				end
				return n
			end) :: any,
		}
		kinds[#kinds + 1] = {
			1,
			mark(function(g: Gen): any
				local c: { [any]: any } = { id = g:int(0, 10) }
				c.self = c
				return c
			end) :: any,
		}
		kinds[#kinds + 1] = { 1, mark(function(g: Gen): any return table.create(64, g:int(0, 10)) end) :: any }
		kinds[#kinds + 1] =
			{ 2, gen.record({ id = mS, amount = bF, count = bI, items = gen.constant("wrong_type") }) :: any }
	end
	return gen.frequency(kinds)
end
function gen.remotePayload(depth: number?): Generator<any>
	return buildRemotePayload(checkDepth("gen.remotePayload", "depth", depth, 2))
end
function gen.adversarial(depth: number?): Generator<any>
	return gen.frequency({
		{ 6, buildRemotePayload(checkDepth("gen.adversarial", "depth", depth, 2)) },
		{ 1, mark(function(_: Gen): any
			return function() error("adversarial callback", 0) end
		end) },
		{ 1, mark(function(_: Gen): any
			return coroutine.create(function() end)
		end) },
		{ 1, mark(function(_: Gen): any return newproxy(false) end) },
		{ 1, mark(function(g: Gen): any return table.freeze({ id = g:int(0, 10), frozen = true }) end) },
	})
end
function gen.sample<T>(generator: Generator<T>, seed: number?, size: number?): T
	return generator(propInternal.gen(seed, size))
end

return gen

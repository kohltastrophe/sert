--!strict
-- Internal property tape, generator primitives, and shared option schemas across `prop`, `gen`, `model`, `laws`, and `sim`.
local format = require("../core/format")
local registry = require("../core/registry")
local rng = require("../core/rng")
local util = require("../core/util")

export type Shard = registry.Shard
export type RunOptions = registry.RunOptions
export type ShrinkBudget = registry.ShrinkBudget
export type Target = registry.Target
export type Span = { start: number, stop: number, list: number }
export type Hint = { first: number, last: number, draws: { number } }
export type GenContext = {
	size: number,
	seed: number,
	exhaustive: boolean,
	draw: <T>(self: GenContext, gen: (g: GenContext) -> T) -> T,
	assume: (self: GenContext, cond: any, why: string?) -> (),
	int: (self: GenContext, lo: number, hi: number) -> number,
	float: (self: GenContext, lo: number?, hi: number?) -> number,
	bool: (self: GenContext, p: number?) -> boolean,
	pick: <T>(self: GenContext, items: { T }) -> T,
	weighted: (self: GenContext, pairs: { { any } }) -> any,
	optional: <T>(self: GenContext, gen: (g: GenContext) -> T, absent: number?, present: number?) -> T?,
	tuple: (self: GenContext, first: any, ...(g: GenContext) -> any) -> { any },
	record: (self: GenContext, shape: { [string]: any }) -> { [string]: any },
	dict: <K, V>(
		self: GenContext,
		keyGen: (g: GenContext) -> K,
		valueGen: (g: GenContext) -> V,
		min: number?,
		max: number?
	) -> { [K]: V },
	list: <T>(self: GenContext, gen: (g: GenContext) -> T, min: number?, max: number?) -> { T },
	string: (self: GenContext, charset: (string | ((g: GenContext) -> string))?, min: number?, max: number?) -> string,
	bytes: (self: GenContext, min: number?, max: number?) -> buffer,
	note: (self: GenContext, fmt: string | (() -> string), ...any) -> (),
	target: (self: GenContext, score: number, label: string?) -> (),
	classify: (self: GenContext, cond: boolean, label: string) -> (),
	cover: (self: GenContext, minPct: number, cond: boolean, label: string) -> (),
}
export type Gen = GenContext
export type Generator<T> = (g: GenContext) -> T
export type PropFn = (g: GenContext) -> ()
export type PropOptions = typeof(table.freeze({} :: {
	runs: number?,
	size: number?,
	seed: number?,
	regressions: ({ number } | { string } | { number | string })?,
	exhaustive: registry.ExhaustiveOption?,
	shrinkBudget: ShrinkBudget?,
	timeout: number?,
	skip: boolean?,
	focus: boolean?,
	smoke: boolean?,
	tags: { string }?,
	file: string?,
	target: Target?,
	capMutant: boolean?,
}))
export type NoteEntry = string | () -> string
export type CoverEntry = { minPct: number, hit: boolean }
export type GenState = any
export type GenImpl = any

local U32, U21, U53, U16 = 2 ^ 32, 2 ^ 21, 2 ^ 53, 65536
local U32_MAX, U53_MAX = U32 - 1, U53 - 1
local U16_LIMIT = U32_MAX - (U32_MAX % U16)
local GOLDEN, DEFAULT_BASE, SUBNORMAL_MIN = 0x9E3779B9, 0x5EED, 2 ^ -1074
local ASSUME_REJECT, STOP_LIST: any = table.freeze({}), table.freeze({})
local GEN_MARKS: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any
local xorshift32, fnv1a32 = rng.xorshift32, rng.fnv1a32
local function failOut(m: string): never error(m, util.outside()) end

local internal = {
	U32 = U32,
	U21 = U21,
	U53 = U53,
	U53_MAX = U53_MAX,
	DEFAULT_BASE = DEFAULT_BASE,
	CHARACTERS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _-.;:'\"",
	PROP_OPTIONS = string.split(
		"capMutant exhaustive file focus regressions runs seed shrinkBudget size skip smoke tags target timeout",
		" "
	),
	STOP_LIST = STOP_LIST,
	ASSUME_REJECT = ASSUME_REJECT,
	mutant = registry.mutant,
	checkRange = rng.checkRange,
}

function internal.caseSeedOf(h: number, base: number, run: number): number
	return bit32.bxor(h, base % U32, (run * GOLDEN) % U32)
end
function internal.caseSeed(name: string, base: number, run: number): number
	return internal.caseSeedOf(fnv1a32(name), base, run)
end
function internal.markGenerator<T>(fn: Generator<T>): Generator<T>
	GEN_MARKS[fn] = true
	return fn
end
function internal.isGenerator(v: any): boolean return type(v) == "function" and GEN_MARKS[v] == true end

function internal.checkIntRange(api: string, lo: any, hi: any)
	rng.checkRange(api, lo, hi, true)
	local l, h = lo :: number, hi :: number
	local ok = if l >= 0 or h <= 0 then (h - l) <= U53_MAX else (-l - 1) <= U53_MAX and h <= U53_MAX
	if not ok then failOut(`{api}: integer range [{l}, {h}] exceeds encodable u53 tape bound (2^53 - 1)`) end
end

local function checkBounds(api: string, min: number?, max: number?): (number, number?)
	if
		min ~= nil and (type(min) ~= "number" or min ~= min or min < 0 or min ~= math.floor(min) or min == math.huge)
	then
		failOut(`{api}: expected finite integer min >= 0, got {tostring(min)}`)
	end
	if
		max ~= nil and (type(max) ~= "number" or max ~= max or max < 0 or max ~= math.floor(max) or max == math.huge)
	then
		failOut(`{api}: expected finite integer max >= 0, got {tostring(max)}`)
	end
	local low = min or 0
	if max ~= nil and low > max then failOut(`{api}: min > max`) end
	return low, max
end
internal.checkBounds = checkBounds

local function nextU32(self: GenImpl): number
	local s = self._s
	s.rng = xorshift32(s.rng)
	return s.rng
end
local function pushDraw(s: GenState, val: number, range: number): number
	local pos = #s.out + 1
	s.out[pos], s.ranges[pos] = val, range
	return val
end
local function uniformU16(self: GenImpl): number
	while true do
		local u = nextU32(self) - 1
		if u < U16_LIMIT then return u % U16 end
	end
end
local function uniform(self: GenImpl, range: number): number
	if range <= 0 then return 0 end
	if range < U32_MAX then
		local span = range + 1
		local lim = U32_MAX - (U32_MAX % span)
		while true do
			local u = nextU32(self) - 1
			if u < lim then return u % span end
		end
	elseif range == U32_MAX then
		return uniformU16(self) * U16 + uniformU16(self)
	elseif range >= U53_MAX then
		return uniform(self, U21 - 1) * U32 + uniform(self, U32_MAX)
	end
	local span = range + 1
	local lim = U53 - (U53 % span)
	while true do
		local w = uniform(self, U21 - 1) * U32 + uniform(self, U32_MAX)
		if w < lim then return w % span end
	end
end
local function drawUniform(self: GenImpl, range: number): number
	local s = self._s
	return pushDraw(
		s,
		if s.forced ~= nil then math.clamp(s.forced[#s.out + 1] or 0, 0, range) else uniform(self, range),
		range
	)
end

function internal.drawZero(g: GenContext): number return pushDraw((g :: GenImpl)._s, 0, 0) end
function internal.drawTag(g: GenContext, maxTag: number, prob: number): number
	local self: GenImpl = g
	local s = self._s
	if maxTag <= 0 then return pushDraw(s, 0, 0) end
	local v = if s.forced ~= nil
		then math.clamp(s.forced[#s.out + 1] or 0, 0, maxTag)
		elseif (nextU32(self) - 1) / U32_MAX < prob then 1 + uniform(self, maxTag - 1)
		else 0
	return pushDraw(s, v, maxTag)
end
function internal.intDrawWidth(lo: number, hi: number): number return if lo < 0 and hi > 0 then 2 else 1 end
function internal.floatDrawWidth(lo: number, hi: number): number
	return if lo == hi then 0 elseif lo < 0 and hi > 0 then 2 else 1
end

local function checkGen(api: string, g: any)
	if type(g) ~= "function" then
		failOut(`{api}: expected a generator (a function (g) -> value), got {util.typeof(g)}`)
	end
end
local function prevFloat(x: number): number
	if x == 0 then return -SUBNORMAL_MIN end
	local m, e = math.frexp(math.abs(x))
	return x - math.max(math.ldexp(1, if x > 0 and m == 0.5 then e - 54 else e - 53), SUBNORMAL_MIN)
end
local function rawBool(self: GenImpl, p: number?): boolean
	local chance, s = p or 0.5, self._s
	if chance <= 0 or chance >= 1 then
		if s.forced == nil then nextU32(self) end
		pushDraw(s, 0, 0)
		return chance >= 1
	end
	local v = if s.forced ~= nil
		then math.clamp(s.forced[#s.out + 1] or 0, 0, 1)
		elseif (nextU32(self) - 1) / U32_MAX < chance then 1
		else 0
	return pushDraw(s, v, 1) == 1
end

function internal.drawInt(g: GenContext, lo: number, hi: number): number
	local self: GenImpl = g
	if lo >= 0 then
		return lo + drawUniform(self, hi - lo)
	elseif hi <= 0 then
		return hi - drawUniform(self, hi - lo)
	end
	local span = hi - lo + 1
	local pNeg = if span == math.huge then (-lo / hi) / (1 + (-lo / hi)) else -lo / span
	return if rawBool(self, pNeg) then -(1 + drawUniform(self, -lo - 1)) else drawUniform(self, hi)
end

function internal.drawFloat(g: GenContext, low: number, high: number): number
	local self: GenImpl = g
	if low == high then return if low == 0 then 0 else low end
	local orig = math.clamp(0, low, high)
	local up, down, steps = high - orig, orig - low, if self._s.exhaustive then math.max(self.size, 1) else U32_MAX
	local function negFrac(off: number): number
		local v = -((off + 1) / (steps + 1)) * down
		return if v >= 0 then math.max(low, -SUBNORMAL_MIN) else math.max(low, v)
	end
	local function posFrac(base: number, off: number): number
		if off == 0 then return if base == 0 then 0 else base end
		local v = base + (off / (steps + 1)) * up
		return if v >= high then math.max(base, prevFloat(high)) else v
	end
	if up <= 0 then
		local off = drawUniform(self, steps)
		return if orig == 0 then negFrac(off) elseif off == 0 then orig else orig - (off / steps) * down
	elseif down <= 0 then
		return posFrac(orig, drawUniform(self, steps))
	end
	local below, off = rawBool(self, 1 / (1 + up / down)), drawUniform(self, steps)
	return if below then negFrac(off) else posFrac(0, off)
end

local function rawWeighted(self: GenImpl, items: { { any } }): any
	local count, total = 0, 0
	for _, e in items do
		local w = e[1] :: number
		if w > 0 then
			count, total = count + 1, total + w
		end
	end
	if count == 0 then failOut("g:weighted: no item with a positive weight") end
	local s, range = self._s, count - 1
	if s.forced ~= nil then
		local off, seen = pushDraw(s, math.clamp(s.forced[#s.out + 1] or 0, 0, range), range), 0
		for _, e in items do
			if (e[1] :: number) > 0 then
				seen += 1
				if seen == off + 1 then return e[2] end
			end
		end
		return nil
	end
	local roll, idx, off, chosen: any = (nextU32(self) - 1) / U32_MAX * total, 0, range, nil
	for _, e in items do
		local w = e[1] :: number
		if w > 0 then
			chosen, roll = e[2], roll - w
			if roll < 0 then
				off = idx
				break
			end
			idx += 1
		end
	end
	pushDraw(s, off, range)
	return chosen
end

local function rawList(self: GenImpl, gen: Generator<any>, min: number?, max: number?, api: string?): { any }
	local low, maxVal = checkBounds(api or "g:list", min, max)
	local s = self._s
	s.lists += 1
	local listId = s.lists
	local high = math.max(if s.exhaustive then math.min(maxVal or self.size, self.size) else (maxVal or self.size), low)
	local target: number?, items = nil, {}
	for idx = 1, high do
		local start = #s.out + 1
		if idx > low then
			local more: number
			if s.forced ~= nil then
				more = math.clamp(s.forced[start] or 0, 0, 1)
			else
				target = target or (low + uniform(self, high - low))
				more = if idx <= (target :: number) then 1 else 0
			end
			if pushDraw(s, more, 1) == 0 then break end
		end
		local item = gen(self)
		if item == STOP_LIST then break end
		items[idx] = item
		if idx > low then s.spans[#s.spans + 1] = { start = start, stop = #s.out, list = listId } end
	end
	return items
end

function internal.exhaust(g: any, msg: string, level: number?): never
	if type(g) == "table" and type(g._s) == "table" then g._s.exhausted = true end
	error(msg, if level == nil then 2 else level)
end

local function rawDict(
	self: GenImpl,
	kG: Generator<any>,
	vG: Generator<any>,
	min: number?,
	max: number?
): { [any]: any }
	local least, maxVal = checkBounds("g:dict", min, max)
	local out: { [any]: any }, count = {}, 0
	for _, pair in rawList(self, function(g: GenContext) return { kG(g), vG(g) } end, least, maxVal, "g:dict") do
		local k = pair[1]
		if k ~= nil and k == k and out[k] == nil then
			out[k], count = pair[2], count + 1
		end
	end
	if count < least then
		local s = self._s
		for _ = 1, math.max(least * 20, 50) do
			if s.forced ~= nil and #s.out >= #s.forced then break end
			local k, v = kG(self), vG(self)
			if k ~= nil and k == k and out[k] == nil then
				out[k], count = v, count + 1
				if count >= least then break end
			end
		end
		if count < least then internal.exhaust(self, `g:dict: could not draw {least} unique keys`, 2) end
	end
	return out
end

local DEFAULT_OPT_W: { { any } } = { { 1, false }, { 1, true } }
local function wrapDraw(label: string, fn: (GenImpl, ...any) -> any): any
	return function(self: GenImpl, ...: any): any
		local s = self._s
		if not s.recordDraws then return fn(self, ...) end
		local isTop = s.drawDepth == 0
		s.drawDepth += 1
		local ok, val = pcall(fn, self, ...)
		s.drawDepth -= 1
		if not ok then error(val, 0) end
		if isTop then
			local list = s.autoDraws or {}
			s.autoDraws = list
			if #list < 32 then list[#list + 1] = `draw #{#list + 1} ({label}): {format.repr(val)}` end
		end
		return val
	end
end

local GenMethods: { [string]: any } = {
	draw = wrapDraw("draw", function(s, g)
		checkGen("g:draw", g)
		return g(s)
	end),
	int = wrapDraw("int", function(s, lo, hi)
		internal.checkIntRange("g:int", lo, hi)
		return internal.drawInt(s, lo, hi)
	end),
	float = wrapDraw("float", function(s, lo, hi)
		local l, h = if lo == nil then 0 else lo, if hi == nil then 1 else hi
		internal.checkRange("g:float", l, h, false)
		return internal.drawFloat(s, l, h)
	end),
	bool = wrapDraw("bool", rawBool),
	pick = wrapDraw("pick", function(s, items)
		if #items == 0 then failOut("g:pick: empty array") end
		return items[1 + drawUniform(s, #items - 1)]
	end),
	weighted = wrapDraw("weighted", rawWeighted),
	optional = wrapDraw("optional", function(s, g, a, p)
		checkGen("g:optional", g)
		return if rawWeighted(
				s,
				if a == nil and p == nil
					then DEFAULT_OPT_W
					else { { (a or 1) :: any, false }, { (p or 1) :: any, true } }
			)
			then g(s)
			else nil
	end),
	list = wrapDraw("list", function(s, g, min, max)
		checkGen("g:list", g)
		return rawList(s, g, min, max, "g:list")
	end),
	tuple = wrapDraw("tuple", function(s, first, ...)
		local gens: { any } = if type(first) == "table" then first else { first, ... }
		local vals = table.create(#gens)
		for i, each in gens do
			checkGen("g:tuple", each)
			vals[i] = (each :: any)(s)
		end
		return vals
	end),
	record = wrapDraw("record", function(s, shape)
		local val = {}
		for _, k in util.sortedKeys(shape) do
			local f: any = shape[k]
			val[k] = if type(f) == "function" then (f :: any)(s) else f
		end
		return val
	end),
	dict = wrapDraw("dict", function(s, kG, vG, min, max)
		checkGen("g:dict", kG)
		checkGen("g:dict", vG)
		return rawDict(s, kG, vG, min, max)
	end),
	string = wrapDraw("string", function(s, charset, min, max)
		local each: Generator<string>
		if type(charset) == "function" then
			each = charset
		else
			local chars: string = if charset == nil then internal.CHARACTERS else charset
			if #chars == 0 then failOut("g:string: an empty charset") end
			local n = #chars
			each = function(g: any): string
				local i = 1 + drawUniform(g, n - 1)
				return string.sub(chars, i, i)
			end
		end
		return table.concat(rawList(s, each, min, max, "g:string"))
	end),
	bytes = wrapDraw("bytes", function(s, min, max)
		local least, maxVal = checkBounds("g:bytes", min, max)
		local oct = rawList(s, function(g: any) return drawUniform(g, 255) end, least, maxVal, "g:bytes")
		local b = buffer.create(#oct)
		for i, byte in oct do
			buffer.writeu8(b, i - 1, byte)
		end
		return b
	end),
}

function GenMethods.assume(self: GenImpl, cond: any, why: string?)
	if cond then return end
	self._s.assumedOut = if type(why) == "string" and #why > 0 then why else "assumption failed"
	error(ASSUME_REJECT, 0)
end
function GenMethods.note(self: GenImpl, fmt: string | (() -> string), ...: any)
	self._s.notes[#self._s.notes + 1] = if type(fmt) == "function"
		then fmt
		elseif select("#", ...) > 0 then string.format(fmt, ...)
		else fmt
end
function GenMethods.target(self: GenImpl, score: number, label: string?)
	if type(score) ~= "number" or score ~= score then return end
	if label ~= nil and type(label) ~= "string" then
		failOut(`g:target: expected string label or nil, got {util.typeof(label)}`)
	end
	local k, m = label or "_default", self._s.targets or {}
	self._s.targets = m
	if m[k] == nil or score > m[k] then m[k] = score end
end
function GenMethods.classify(self: GenImpl, cond: boolean, label: string)
	if type(label) ~= "string" or #label == 0 then
		failOut(`g:classify: expected non-empty string label, got {util.typeof(label)}`)
	end
	local m = self._s.classified or {}
	self._s.classified, m[label] = m, (m[label] == true) or (if cond then true else false)
end
function GenMethods.cover(self: GenImpl, minPct: number, cond: boolean, label: string)
	if type(minPct) ~= "number" or minPct ~= minPct or minPct < 0 or minPct > 100 then
		failOut(`g:cover: expected minPct in [0, 100], got {format.repr(minPct)}`)
	end
	if type(label) ~= "string" or #label == 0 then
		failOut(`g:cover: expected non-empty string label, got {util.typeof(label)}`)
	end
	local m, hit = self._s.covers or {}, if cond then true else false
	self._s.covers = m
	if m[label] == nil then
		m[label] = { minPct = minPct, hit = hit }
	else
		m[label].minPct, m[label].hit = math.max(m[label].minPct, minPct), m[label].hit or hit
	end
end

local GenMeta = { __index = GenMethods }
function internal.isGen(v: any): boolean return type(v) == "table" and getmetatable(v) == GenMeta end
function internal.newGen(
	seed: number,
	size: number,
	forced: { number }?,
	exhaustive: boolean,
	recordDraws: boolean?
): GenImpl
	local st = rng.new(seed).state
	for _ = 1, 4 do
		st = xorshift32(st)
	end
	return setmetatable({
		size = size,
		seed = seed,
		exhaustive = exhaustive,
		_s = {
			forced = forced,
			rng = st,
			out = {},
			ranges = {},
			spans = {},
			lists = 0,
			hints = {},
			notes = {},
			exhaustive = exhaustive,
			exhausted = false,
			recordDraws = recordDraws == true,
			drawDepth = 0,
		},
	}, GenMeta) :: any
end
function internal.gen(seed: number?, size: number?, tape: { number }?): GenContext
	return internal.newGen(seed or DEFAULT_BASE, size or 40, tape, false, false)
end
function internal.tape(g: GenContext): { number } return table.clone((g :: GenImpl)._s.out) end
function internal.mark(g: GenContext): number return #(g :: GenImpl)._s.out + 1 end
function internal.hint(g: GenContext, first: number, last: number, draws: { number })
	(g :: GenImpl)._s.hints[#(g :: GenImpl)._s.hints + 1] = { first = first, last = last, draws = table.clone(draws) }
end
function internal.vacuous(g: GenContext, why: string?) (g :: GenImpl)._s.vacuous = if why ~= nil then why else true end
function internal.autoDraws(g: GenContext): { string } return (g :: GenImpl)._s.autoDraws or {} end
function internal.tapeText(tape: { number }): string
	local parts = {}
	for i, v in tape do
		if i > 64 then
			parts[#parts + 1] = `… {#tape - 64} more`
			break
		end
		parts[#parts + 1] = tostring(v)
	end
	return "{ " .. table.concat(parts, ", ") .. " }"
end

return internal

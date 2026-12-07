--!strict
--!native
-- Seeded `xorshift32` PRNG and FNV-1a hashing, deterministic across Luau CLI, Lute, Lune, and Roblox.
local U32, U32_MAX, GOLDEN = 2 ^ 32, 2 ^ 32 - 1, 0x9E3779B9

export type ByteKind = "random" | "text" | "runs" | "pattern" | "mixed"
export type Rng = {
	state: number,
	next: (self: Rng) -> number,
	u32: (self: Rng) -> number,
	int: (self: Rng, lo: number, hi: number) -> number,
	float: (self: Rng, lo: number?, hi: number?) -> number,
	chance: (self: Rng, p: number) -> boolean,
	bool: (self: Rng, p: number?) -> boolean,
	pick: <T>(self: Rng, list: { T }) -> T,
	shuffle: <T>(self: Rng, list: { T }) -> { T },
	clone: (self: Rng) -> Rng,
	fork: (self: Rng, label: string?) -> Rng,
	bytes: (self: Rng, count: number, kind: ByteKind?) -> buffer,
}

local rng = {}
function rng.xorshift32(x: number): number
	x = bit32.bxor(x, bit32.lshift(x, 13))
	x = bit32.bxor(x, bit32.rshift(x, 17))
	return bit32.bxor(x, bit32.lshift(x, 5))
end
local function foldFnv1a32(hash: number, text: string): number
	for i = 1, #text do
		hash = bit32.bxor(hash, string.byte(text, i))
		hash = (bit32.lshift(hash, 24) + hash * 0x193) % U32
	end
	return hash
end
rng.foldFnv1a32 = foldFnv1a32
function rng.fnv1a32(text: string): number return foldFnv1a32(0x811C9DC5, text) end
rng.hash = rng.fnv1a32

local Rng = {}
Rng.__index = Rng
function rng.new(seed: number?): Rng
	local s = if seed ~= nil and seed == seed and math.abs(seed) ~= math.huge then math.floor(seed) % U32 else 0
	return setmetatable({ state = if s == 0 then GOLDEN else s }, Rng) :: any
end
function Rng.next(self: Rng): number
	local st = rng.xorshift32(self.state)
	self.state = st
	return st
end
Rng.u32 = Rng.next

function rng.checkRange(api: string, lo: any, hi: any, integer: boolean, maxSpan: number?)
	if
		type(lo) ~= "number"
		or type(hi) ~= "number"
		or not (lo <= hi)
		or math.abs(lo) == math.huge
		or math.abs(hi) == math.huge
		or (integer and (lo ~= math.floor(lo) or hi ~= math.floor(hi)))
		or (maxSpan ~= nil and hi - lo + 1 > maxSpan)
	then
		error(
			`{api}: expected {if integer then "integers " else ""}lo <= hi{if maxSpan ~= nil
				then " spanning at most 2^32"
				else ""}, got {lo}, {hi}`,
			3
		)
	end
end

local function uniformBelow(self: Rng, span: number): number
	if span <= 1 then return 0 end
	if span == U32 then return uniformBelow(self, 65536) * 65536 + uniformBelow(self, 65536) end
	local limit, val = U32_MAX - U32_MAX % span, Rng.next(self) - 1
	while val >= limit do
		val = Rng.next(self) - 1
	end
	return val % span
end

function Rng.int(self: Rng, lo: number, hi: number): number
	rng.checkRange("Rng:int", lo, hi, true, U32)
	return lo + uniformBelow(self, hi - lo + 1)
end
function Rng.float(self: Rng, lo: number?, hi: number?): number
	local unit = (Rng.next(self) - 1) / U32
	if lo == nil and hi == nil then return unit end
	local low, high = lo or 0, hi or 1
	rng.checkRange("Rng:float", low, high, false)
	if low == high then return low end
	local span = high - low
	local val = if span == math.huge then low + unit * high - unit * low else low + unit * span
	if val >= high then
		local eps = math.abs(high) * 2 ^ -52
		val = if eps > 0 then high - eps else low
		if val >= high or val < low then val = low end
	elseif val < low then
		val = low
	end
	return val
end
function Rng.pick<T>(self: Rng, list: { T }): T
	if #list == 0 then error("Rng:pick: an empty list", 2) end
	return list[1 + uniformBelow(self, #list)]
end
function Rng.shuffle<T>(self: Rng, list: { T }): { T }
	for i = #list, 2, -1 do
		local o = 1 + uniformBelow(self, i)
		list[i], list[o] = list[o], list[i]
	end
	return list
end
function Rng.clone(self: Rng): Rng return setmetatable({ state = self.state }, Rng) :: any end
function Rng.chance(self: Rng, p: number): boolean return Rng.float(self) < p end
function Rng.bool(self: Rng, p: number?): boolean return Rng.float(self) < (if p ~= nil then p else 0.5) end
function Rng.fork(self: Rng, label: string?): Rng
	local seed = Rng.next(self)
	return rng.new(if label ~= nil then bit32.bxor(seed, rng.fnv1a32(label)) else seed)
end

local TEXT_WORDS = { "alpha ", "beta ", "gamma ", "delta ", "player ", "score ", "the ", "of " }
local MIXED_MODES: { ByteKind } = { "random", "text", "runs", "pattern" }

local VALID_BYTE_KINDS: { [string]: boolean } =
	{ random = true, text = true, runs = true, pattern = true, mixed = true }

function Rng.bytes(self: Rng, count: number, kind: ByteKind?): buffer
	if type(count) ~= "number" or count ~= count or count < 0 or count ~= math.floor(count) or count == math.huge then
		error(`Rng:bytes: expected non-negative finite integer count, got {tostring(count)}`, 2)
	end
	local mode = kind or "random"
	if not VALID_BYTE_KINDS[mode :: string] then error(`unknown byte kind {mode :: string}`, 2) end
	local b, i = buffer.create(count), 0
	if mode == "random" then
		while i + 4 <= count do
			buffer.writeu32(b, i, Rng.next(self))
			i += 4
		end
		while i < count do
			buffer.writeu8(b, i, uniformBelow(self, 256))
			i += 1
		end
	elseif mode == "text" then
		while i < count do
			local w = TEXT_WORDS[1 + uniformBelow(self, #TEXT_WORDS)]
			local take = math.min(#w, count - i)
			buffer.writestring(b, i, w, take)
			i += take
		end
	elseif mode == "runs" then
		while i < count do
			local len = math.min(1 + uniformBelow(self, 600), count - i)
			buffer.fill(b, i, uniformBelow(self, 256), len)
			i += len
		end
	elseif mode == "pattern" then
		local period = 1 + uniformBelow(self, 300)
		for p = 0, count - 1 do
			buffer.writeu8(b, p, (p % period) * 7 % 256)
		end
	elseif mode == "mixed" then
		while i < count do
			local len = math.min(1 + uniformBelow(self, 2000), count - i)
			buffer.copy(b, i, Rng.bytes(self, len, MIXED_MODES[1 + uniformBelow(self, #MIXED_MODES)]), 0, len)
			i += len
		end
	else
		error(`unknown byte kind {mode :: string}`, 2)
	end
	return b
end

-- Seeded xoshiro128** uniform [0, 1) generator returning `() -> number` (compatible with injectable RNG callbacks).
function rng.uniform(seed: number?): () -> number
	local x = if seed ~= nil
			and seed == seed
			and math.abs(seed) ~= math.huge
		then bit32.bxor(math.floor(seed) % U32, GOLDEN)
		else GOLDEN
	if x == 0 then x = 1 end
	x = rng.xorshift32(x)
	local s0 = x
	x = rng.xorshift32(x)
	local s1 = x
	x = rng.xorshift32(x)
	local s2 = x
	x = rng.xorshift32(x)
	local s3 = x
	local function nextNumber(): number
		local result = bit32.lrotate((s1 * 5) % U32, 7) * 9 % U32
		local t = bit32.lshift(s1, 9)
		s2 = bit32.bxor(s2, s0)
		s3 = bit32.bxor(s3, s1)
		s1 = bit32.bxor(s1, s2)
		s0 = bit32.bxor(s0, s3)
		s2 = bit32.bxor(s2, t)
		s3 = bit32.lrotate(s3, 11)
		return result / U32
	end
	for _ = 1, 16 do
		nextNumber()
	end
	return nextNumber
end

-- Strict scripted RNG callback: replays `values` in order and raises once exhausted.
function rng.scripted(values: { number }): () -> number
	local copy = table.clone(values)
	local index = 0
	return function(): number
		index += 1
		local value = copy[index]
		if value == nil then error(`sert.rng.scripted: exhausted after {#copy} value(s)`, 2) end
		return value
	end
end

rng.Rng = Rng
return table.freeze(rng)

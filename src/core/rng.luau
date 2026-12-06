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

function Rng.bytes(self: Rng, count: number, kind: ByteKind?): buffer
	local b, mode, i = buffer.create(count), kind or "random", 0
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

rng.Rng = Rng
return table.freeze(rng)

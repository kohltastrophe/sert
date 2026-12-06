--!strict
--!native
-- Deterministic byte-tape codec (`v1:<seed>:<size>:<hex>` / `v2:...`) and replay token parser.
local bytes = require("../core/bytes")

export type ReplaySpec = { kind: "seed", seed: number } | { kind: "tape", seed: number, size: number, tape: { number } }

local corpus = {}
local U32_SCALE, U53_MAX = 0x100000000, 9007199254740991
local HEX_PAIR: buffer, NIB: buffer = bytes._hexPair, bytes._nib

local function isFiniteInt(n: any): boolean
	return type(n) == "number" and n == n and n ~= math.huge and n ~= -math.huge and n % 1 == 0
end
local function writeHexWord(buf: buffer, pos: number, word: number, numBytes: number)
	for b = numBytes - 1, 0, -1 do
		buffer.writeu16(
			buf,
			pos + (numBytes - 1 - b) * 2,
			buffer.readu16(HEX_PAIR, bit32.band(bit32.rshift(word, b * 8), 255) * 2)
		)
	end
end
local function readHexNibbles(buf: buffer, pos: number, nibbles: number): number?
	local acc = 0
	for k = 0, nibbles - 1 do
		local d = buffer.readu8(NIB, buffer.readu8(buf, pos + k))
		if d >= 16 then return nil end
		acc = acc * 16 + d
	end
	return acc
end

function corpus.encode(seed: number, size: number, tape: { number }): string
	if not isFiniteInt(seed) then error(`corpus.encode: seed must be a finite integer, got {seed}`, 2) end
	if not isFiniteInt(size) or size < 0 then
		error(`corpus.encode: size must be a non-negative integer, got {size}`, 2)
	end
	if type(tape) ~= "table" then error("corpus.encode: tape must be an array of u53 integers", 2) end
	local count, needU53 = #tape, false
	for i = 1, count do
		local entry = tape[i]
		if not isFiniteInt(entry) or entry < 0 or entry > U53_MAX then
			error(`corpus.encode: tape[{i}] must be a u53 integer, got {entry}`, 2)
		end
		if entry > 0xFFFFFFFF then needU53 = true end
	end
	local prefix = string.format(
		"%s:%.0f:%.0f:",
		if needU53 then "v2" else "v1",
		if seed == 0 then 0 else seed,
		if size == 0 then 0 else size
	)
	if count == 0 then return prefix end
	local out = buffer.create(count * (if needU53 then 14 else 8))
	if needU53 then
		for i = 1, count do
			local entry, off = tape[i], (i - 1) * 14
			local hi = math.floor(entry / U32_SCALE)
			writeHexWord(out, off, hi, 3)
			writeHexWord(out, off + 6, entry - hi * U32_SCALE, 4)
		end
	else
		for i = 1, count do
			local v, off = tape[i], (i - 1) * 8
			buffer.writeu16(out, off, buffer.readu16(HEX_PAIR, bit32.rshift(v, 24) * 2))
			buffer.writeu16(out, off + 2, buffer.readu16(HEX_PAIR, bit32.band(bit32.rshift(v, 16), 255) * 2))
			buffer.writeu16(out, off + 4, buffer.readu16(HEX_PAIR, bit32.band(bit32.rshift(v, 8), 255) * 2))
			buffer.writeu16(out, off + 6, buffer.readu16(HEX_PAIR, bit32.band(v, 255) * 2))
		end
	end
	return prefix .. buffer.tostring(out)
end

function corpus.decode(token: string): (number?, number?, { number }?)
	if type(token) ~= "string" then return nil, nil, nil end
	local ver, seedStr, sizeStr, hex = string.match(token, "^v([12]):([^:]+):([^:]+):(.*)$")
	if
		ver == nil
		or string.match(seedStr :: string, "^-?%d+$") == nil
		or string.match(sizeStr :: string, "^%d+$") == nil
	then
		return nil, nil, nil
	end
	local seedNum, sizeNum = tonumber(seedStr), tonumber(sizeStr)
	if not isFiniteInt(seedNum) or not isFiniteInt(sizeNum) or (sizeNum :: number) < 0 then return nil, nil, nil end
	local isV2, hexStr = ver == "2", hex :: string
	local stride = if isV2 then 14 else 8
	if #hexStr % stride ~= 0 then return nil, nil, nil end
	local count, hexBuf = #hexStr // stride, buffer.fromstring(hexStr)
	local tape: { number } = table.create(count, 0)
	if isV2 then
		for i = 1, count do
			local off = (i - 1) * 14
			local hi, lo = readHexNibbles(hexBuf, off, 6), readHexNibbles(hexBuf, off + 6, 8)
			if hi == nil or lo == nil then return nil, nil, nil end
			local word = hi * U32_SCALE + lo
			if word > U53_MAX then return nil, nil, nil end
			tape[i] = word
		end
	else
		for i = 1, count do
			local off = (i - 1) * 8
			local n0 = buffer.readu8(NIB, buffer.readu8(hexBuf, off))
			local n1 = buffer.readu8(NIB, buffer.readu8(hexBuf, off + 1))
			local n2 = buffer.readu8(NIB, buffer.readu8(hexBuf, off + 2))
			local n3 = buffer.readu8(NIB, buffer.readu8(hexBuf, off + 3))
			local n4 = buffer.readu8(NIB, buffer.readu8(hexBuf, off + 4))
			local n5 = buffer.readu8(NIB, buffer.readu8(hexBuf, off + 5))
			local n6 = buffer.readu8(NIB, buffer.readu8(hexBuf, off + 6))
			local n7 = buffer.readu8(NIB, buffer.readu8(hexBuf, off + 7))
			if bit32.bor(n0, n1, n2, n3, n4, n5, n6, n7) >= 16 then return nil, nil, nil end
			tape[i] = ((((((n0 * 16 + n1) * 16 + n2) * 16 + n3) * 16 + n4) * 16 + n5) * 16 + n6) * 16 + n7
		end
	end
	return seedNum, sizeNum, tape
end

function corpus.parseReplay(raw: (number | string)?): ReplaySpec?
	if type(raw) == "number" then
		return if isFiniteInt(raw) then { kind = "seed", seed = raw } :: ReplaySpec else nil
	end
	if type(raw) ~= "string" then return nil end
	local prefix = string.sub(raw, 1, 3)
	if prefix == "v1:" or prefix == "v2:" then
		local seed, size, tape = corpus.decode(raw)
		return if seed ~= nil
				and size ~= nil
				and tape ~= nil
			then { kind = "tape", seed = seed, size = size, tape = tape } :: ReplaySpec
			else nil
	end
	local n = tonumber(raw)
	return if n ~= nil and isFiniteInt(n) then { kind = "seed", seed = n } :: ReplaySpec else nil
end

return corpus

--!strict
--!native
-- Buffer and string hex formatting, parsing, byte equality, and byte-offset diffing.
local HEX_DIGITS = "0123456789abcdef"
local HEX_PAIR, NIB = buffer.create(512), buffer.create(256)
for b = 0, 255 do
	buffer.writeu16(
		HEX_PAIR,
		b * 2,
		string.byte(HEX_DIGITS, bit32.rshift(b, 4) + 1) + string.byte(HEX_DIGITS, bit32.band(b, 15) + 1) * 256
	)
end
buffer.fill(NIB, 0, 255)
for i = 0, 9 do
	buffer.writeu8(NIB, 48 + i, i)
end
for i = 0, 5 do
	buffer.writeu8(NIB, 65 + i, 10 + i)
	buffer.writeu8(NIB, 97 + i, 10 + i)
end

local bytes = { _hexPair = HEX_PAIR, _nib = NIB }
local function isNonNegInt(n: any): boolean
	return type(n) == "number" and n == n and n >= 0 and n == math.floor(n) and n < math.huge
end

function bytes.hex(value: buffer | string, offset: number?, count: number?): string
	local isStr = type(value) == "string"
	if not isStr and type(value) ~= "buffer" then
		error(`bytes.hex: expected buffer or string, got {typeof(value)}`, 2)
	end
	local src: buffer = if isStr then buffer.fromstring(value :: any) else value :: any
	local total, start = buffer.len(src), if offset ~= nil then offset else 0
	if not isNonNegInt(start) then
		error(`bytes.hex: offset must be a non-negative integer, got {tostring(offset)}`, 2)
	end
	local length = if count ~= nil then count else math.max(0, total - start)
	if not isNonNegInt(length) then
		error(`bytes.hex: count must be a non-negative integer, got {tostring(count)}`, 2)
	end
	if start + length > total then
		error(
			`bytes.hex: range [{start}, {start + length}) out of bounds for {total}-byte {if isStr
				then "string"
				else "buffer"}`,
			2
		)
	end
	if length == 0 then return "" end
	local out = buffer.create(length * 2)
	for i = 0, length - 1 do
		buffer.writeu16(out, i * 2, buffer.readu16(HEX_PAIR, buffer.readu8(src, start + i) * 2))
	end
	return buffer.tostring(out)
end

function bytes.fromHex(hex: string): buffer
	if type(hex) ~= "string" then error(`bytes.fromHex: expected string, got {typeof(hex)}`, 2) end
	local clean = if string.find(hex, "%s") ~= nil then (string.gsub(hex, "%s+", "")) else hex
	if #clean % 2 ~= 0 then error("bytes.fromHex: hex text must have an even length", 2) end
	local byteCount = #clean // 2
	local out = buffer.create(byteCount)
	if byteCount == 0 then return out end
	local src = buffer.fromstring(clean)
	for i = 0, byteCount - 1 do
		local hi, lo = buffer.readu8(NIB, buffer.readu8(src, i * 2)), buffer.readu8(NIB, buffer.readu8(src, i * 2 + 1))
		if hi == 255 or lo == 255 then error(`bytes.fromHex: invalid hex at character {i * 2 + 1}`, 2) end
		buffer.writeu8(out, i, hi * 16 + lo)
	end
	return out
end

function bytes.equal(a: buffer, b: buffer): boolean
	return buffer.len(a) == buffer.len(b) and buffer.tostring(a) == buffer.tostring(b)
end

local function windowHex(b: buffer, center: number): string
	local len = buffer.len(b)
	if len == 0 then return "<empty>" end
	local start, parts: { string } = math.max(0, center - 2), {}
	local stop = math.min(len, start + 8)
	if start > 0 then table.insert(parts, "…") end
	for o = start, stop - 1 do
		local hx = string.format("%02x", buffer.readu8(b, o))
		table.insert(parts, if o == center then `[{hx}]` else hx)
	end
	if stop < len then table.insert(parts, "…") end
	return table.concat(parts, " ")
end

function bytes.diff(a: buffer, b: buffer): string
	local lenA, lenB = buffer.len(a), buffer.len(b)
	for o = 0, math.min(lenA, lenB) - 1 do
		local bA, bB = buffer.readu8(a, o), buffer.readu8(b, o)
		if bA ~= bB then
			return string.format(
				"first different byte at offset %d: got 0x%02x (%s), expected 0x%02x (%s)%s",
				o,
				bA,
				windowHex(a, o),
				bB,
				windowHex(b, o),
				if lenA ~= lenB then ` (lengths {lenA} and {lenB})` else ""
			)
		end
	end
	return if lenA ~= lenB then `buffer lengths differ: got {lenA} bytes, expected {lenB} bytes` else ""
end

return table.freeze(bytes)

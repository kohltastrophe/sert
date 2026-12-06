--!strict
--!native
-- Headless `EncodingService` and `HttpService` doubles (zstd-framed RLE, Base64, deterministic hashes, JSON, GUIDs).

local bytes = require("../core/bytes")
local format = require("../core/format")

local EncodingService = {}
local MAGIC_U32, HEADER = 0xFD2FB528, 8
local ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_ENC, B64_DEC = buffer.fromstring(ALPHABET), buffer.create(256)
buffer.fill(B64_DEC, 0, 255, 256)
for idx = 0, 63 do
	buffer.writeu8(B64_DEC, string.byte(ALPHABET, idx + 1), idx)
end

local HASH_SIZES: { [string]: number } = { Blake2b = 32, Blake3 = 32, Md5 = 16, Sha1 = 20, Sha256 = 32 }
local HASH_IV = { 0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19 }
local MIX_LANES = { { 1, 5, 4, 3, 7, 2 }, { 5, 2, 8, 7, 4, 6 } }

local function checkAlg(alg: any)
	if alg ~= "Zstd" and tostring(alg) ~= "Enum.CompressionAlgorithm.Zstd" then
		error(`EncodingService double: unsupported algorithm {tostring(alg)}`, 3)
	end
end
local function mixState(s: { number })
	for _ = 1, 4 do
		for _, r in MIX_LANES do
			local a, b, c, d, e, f = r[1], r[2], r[3], r[4], r[5], r[6]
			for _, rot in { { 16, 12 }, { 8, 7 } } do
				s[a] = bit32.band(s[a] + s[b], 0xFFFFFFFF)
				s[c] = bit32.lrotate(bit32.bxor(s[c], s[a]), rot[1])
				s[d] = bit32.band(s[d] + s[e], 0xFFFFFFFF)
				s[f] = bit32.lrotate(bit32.bxor(s[f], s[d]), rot[2])
			end
		end
		s[5], s[6], s[7], s[8] = s[6], s[7], s[8], s[5]
	end
end
local function hashBuffer(input: buffer, alg: any): buffer
	local raw = tostring(alg)
	local name = string.match(raw, "^Enum%.HashAlgorithm%.(.+)$") or raw
	local size = HASH_SIZES[name]
	if size == nil then error(`EncodingService double: unsupported hash algorithm {raw}`, 3) end
	local tag = 0
	for i = 1, #name do
		tag = bit32.band(bit32.bxor(tag, string.byte(name, i)) * 16777619, 0xFFFFFFFF)
	end
	local n, s = buffer.len(input), table.clone(HASH_IV)
	s[1], s[2] = bit32.bxor(s[1], tag), bit32.bxor(s[2], n)
	local i = 0
	while i + 4 <= n do
		local lane = (i // 4) % 8 + 1
		s[lane] = bit32.bxor(s[lane], buffer.readu32(input, i))
		mixState(s)
		i += 4
	end
	local tail = 0x80
	for j = n - 1, i, -1 do
		tail = tail * 256 + buffer.readu8(input, j)
	end
	s[1], s[2] = bit32.bxor(s[1], tail), bit32.bxor(s[2], n)
	mixState(s)
	mixState(s)
	local full = buffer.create(32)
	for k = 1, 8 do
		buffer.writeu32(full, (k - 1) * 4, s[k])
	end
	if size == 32 then return full end
	local out = buffer.create(size)
	buffer.copy(out, 0, full, 0, size)
	return out
end

function EncodingService.base64Encode(b: buffer): string
	local n = buffer.len(b)
	local out, at = buffer.create(((n + 2) // 3) * 4), 0
	for i = 0, n - 1, 3 do
		local rem = n - i
		local x = buffer.readu8(b, i) * 65536
			+ (if rem > 1 then buffer.readu8(b, i + 1) * 256 else 0)
			+ (if rem > 2 then buffer.readu8(b, i + 2) else 0)
		buffer.writeu8(out, at, buffer.readu8(B64_ENC, x // 262144))
		buffer.writeu8(out, at + 1, buffer.readu8(B64_ENC, x // 4096 % 64))
		buffer.writeu8(out, at + 2, if rem > 1 then buffer.readu8(B64_ENC, x // 64 % 64) else 61)
		buffer.writeu8(out, at + 3, if rem > 2 then buffer.readu8(B64_ENC, x % 64) else 61)
		at += 4
	end
	return buffer.tostring(out)
end

function EncodingService.base64Decode(text: string): buffer?
	local n = #text
	if n % 4 ~= 0 then return nil end
	local pad = if n >= 2 and string.sub(text, -2) == "=="
		then 2
		elseif n >= 1 and string.sub(text, -1) == "=" then 1
		else 0
	local outLen = n // 4 * 3 - pad
	if outLen < 0 then return nil end
	local src, out, at, padStart = buffer.fromstring(text), buffer.create(outLen), 0, n - pad
	for i = 0, n - 1, 4 do
		local x = 0
		for j = 0, 3 do
			local pos, b = i + j, buffer.readu8(src, i + j)
			if b == 61 then
				if pos < padStart then return nil end
				x *= 64
			else
				local v = buffer.readu8(B64_DEC, b)
				if v >= 64 then return nil end
				x = x * 64 + v
			end
		end
		for shift = 16, 0, -8 do
			if at < outLen then
				buffer.writeu8(out, at, bit32.band(bit32.rshift(x, shift), 0xFF))
				at += 1
			end
		end
	end
	return out
end

local function compress(input: buffer): buffer
	local n = buffer.len(input)
	local out = buffer.create(HEADER + n + n // 128 + 2)
	buffer.writeu32(out, 0, MAGIC_U32)
	buffer.writeu32(out, 4, n)
	local at, i, litStart = HEADER, 0, 0
	local function flush(stop: number)
		while litStart < stop do
			local count = math.min(128, stop - litStart)
			buffer.writeu8(out, at, count - 1)
			buffer.copy(out, at + 1, input, litStart, count)
			at, litStart = at + count + 1, litStart + count
		end
	end
	while i < n do
		local byte, run = buffer.readu8(input, i), 1
		while i + run < n and run < 130 and buffer.readu8(input, i + run) == byte do
			run += 1
		end
		if run >= 3 then
			flush(i)
			buffer.writeu8(out, at, run + 125)
			buffer.writeu8(out, at + 1, byte)
			at, i, litStart = at + 2, i + run, i + run
		else
			i += run
		end
	end
	flush(n)
	local result = buffer.create(at)
	buffer.copy(result, 0, out, 0, at)
	return result
end

local function declared(input: buffer): number?
	if buffer.len(input) < HEADER or buffer.readu32(input, 0) ~= MAGIC_U32 then return nil end
	local size = buffer.readu32(input, 4)
	return if size <= 1073741824 then size else nil
end

local function decompress(input: buffer): buffer
	local size = declared(input)
	if size == nil then error("EncodingService double: not a compressed buffer", 3) end
	local out, at, i, n = buffer.create(size), 0, HEADER, buffer.len(input)
	while i < n do
		local ctrl = buffer.readu8(input, i)
		if ctrl < 128 then
			local count = ctrl + 1
			if i + 1 + count > n or at + count > size then error("EncodingService double: corrupt literal run", 3) end
			buffer.copy(out, at, input, i + 1, count)
			at, i = at + count, i + count + 1
		else
			local count = ctrl - 125
			if i + 2 > n or at + count > size then error("EncodingService double: corrupt repeat run", 3) end
			buffer.fill(out, at, buffer.readu8(input, i + 1), count)
			at, i = at + count, i + 2
		end
	end
	if at ~= size then error("EncodingService double: decompressed size differs from the declared size", 3) end
	return out
end

local function defOps(s: any, ops: { [string]: (...any) -> ...any })
	for k, fn in ops do
		s[k] = function(_: any, ...: any): ...any
			s.calls[k] = (s.calls[k] or 0) + 1
			return fn(...)
		end
	end
	return s
end

function EncodingService.new(): any
	local s: any = { calls = {}, levels = {} }
	return defOps(s, {
		CompressBuffer = function(input: buffer, alg: any, level: number?): buffer
			checkAlg(alg)
			local chosen = level or 1
			if chosen % 1 ~= 0 or chosen < -7 or chosen > 22 then
				error("EncodingService double: zstd level must be an integer from -7 to 22", 2)
			end
			table.insert(s.levels, chosen)
			return compress(input)
		end,
		GetDecompressedBufferSize = function(input: buffer, alg: any): number?
			checkAlg(alg)
			return declared(input)
		end,
		DecompressBuffer = function(input: buffer, alg: any): buffer
			checkAlg(alg)
			return decompress(input)
		end,
		Base64Encode = function(input: buffer): buffer return buffer.fromstring(EncodingService.base64Encode(input)) end,
		Base64Decode = function(input: buffer): buffer
			local dec = EncodingService.base64Decode(buffer.tostring(input))
			if dec == nil then error("EncodingService double: invalid Base64", 2) end
			return dec
		end,
		ComputeBufferHash = function(input: buffer, alg: any): buffer return hashBuffer(input, alg) end,
		ComputeStringHash = function(input: string, alg: any): string
			return bytes.hex(hashBuffer(buffer.fromstring(input), alg))
		end,
	})
end

local HTTP_JSON_PLAIN: format.JsonOptions = {
	strict = true,
	prefix = "HttpService double: ",
	buffer = function(v: buffer): string return `\{"m":null,"t":"buffer","base64":"{EncodingService.base64Encode(v)}"}` end,
}
local HTTP_JSON_REVIVE: format.JsonOptions = {
	strict = true,
	prefix = "HttpService double: ",
	revive = function(obj: { [string]: any }): any
		local b64, keys = obj.base64, 0
		if obj.t ~= "buffer" or type(b64) ~= "string" then return obj end
		for _ in obj do
			keys += 1
		end
		if keys ~= 2 then return obj end
		return EncodingService.base64Decode(b64) or error("HttpService double: invalid buffer Base64", 0)
	end,
}

EncodingService.HttpService = {
	new = function(options: { prefix: number? }?): any
		local g = if options ~= nil then options.prefix else nil
		local prefix = if g ~= nil then string.format("%08X", g % 4294967296) else "0A1B2C3D"
		local fourth = if g ~= nil then string.format("%04X", g % 65536) else "8293"
		local s: any = { calls = {}, guids = 0 }
		return defOps(s, {
			JSONEncode = function(v: any): string return format.json(v, HTTP_JSON_PLAIN) end,
			JSONDecode = function(t: string): any
				return format.jsonDecode(
					t,
					if string.find(t, '"m"%s*:%s*null') ~= nil then HTTP_JSON_REVIVE else HTTP_JSON_PLAIN
				)
			end,
			GenerateGUID = function(wrap: boolean?): string
				s.guids += 1
				local id = string.format("%s-4E5F-4061-%s-%012X", prefix, fourth, s.guids)
				return if wrap == false then id else `\{` .. id .. `}`
			end,
			UrlEncode = function(input: string): string
				return (
					string.gsub(
						tostring(input),
						"([^%w%-_%.~])",
						function(c: string): string return string.format("%%%02X", string.byte(c)) end
					)
				)
			end,
		})
	end,
}

return table.freeze(EncodingService)

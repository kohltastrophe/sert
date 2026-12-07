--!strict
--!optimize 2
--!native
-- Fresh Luau translation of Luau 0.749 Ast/src/Lexer.cpp. Copyright (c) 2019-2026 Roblox Corporation. MIT.
local Token = require("./Token")
local byte, sub, char, find, gsub = string.byte, string.sub, string.char, string.find, string.gsub
local readu8, readu16, readu32, writeu8 = buffer.readu8, buffer.readu16, buffer.readu32, buffer.writeu8
local band, lshift, rshift, countlz = bit32.band, bit32.lshift, bit32.rshift, bit32.countlz
local TOK_Eof, TOK_DoubleColon, TOK_Number, TOK_Name = 0, 264, 280, 281
local TOK_Comment, TOK_BlockComment, TOK_Attribute, TOK_BrokenComment = 282, 283, 284, 287
local TOK_ReservedFunction, TOK_Whitespace = 299, 4000
assert(TOK_Name == Token.Name and TOK_Whitespace == Token.Whitespace, "Lexer Token mismatch")
local Lexer: any = {}
Lexer.__index = Lexer
local CHAR_MASK, HEX_VAL, SCAN_CLASS, EQ_PAIR =
	buffer.create(256), buffer.create(256), buffer.create(256), buffer.create(256)
buffer.fill(HEX_VAL, 0, 255, 256)
buffer.fill(SCAN_CLASS, 128, 13, 128)
for c = 65, 90 do
	writeu8(CHAR_MASK, c, 4)
	writeu8(SCAN_CLASS, c, 1)
	writeu8(CHAR_MASK, c + 32, 4)
	writeu8(SCAN_CLASS, c + 32, 1)
	if c <= 70 then
		writeu8(HEX_VAL, c, c - 55)
		writeu8(HEX_VAL, c + 32, c - 55)
	end
end
writeu8(CHAR_MASK, 95, 4)
writeu8(SCAN_CLASS, 95, 1)
for c = 48, 57 do
	writeu8(CHAR_MASK, c, 2)
	writeu8(HEX_VAL, c, c - 48)
	writeu8(SCAN_CLASS, c, 2)
end
for idx = 1, 6 do
	writeu8(CHAR_MASK, (byte("\t\n\v\f\r ", idx)), 1)
end
for idx, cls in { 3, 4, 4, 5, 6, 0, 7, 8, 9, 9, 10, 11, 12 } do
	writeu8(SCAN_CLASS, (byte("\0\"'-. [`{}/:@", idx)), cls)
end
for idx, eqId in { 14, 16, 19, 20, 1, 2, 3, 4 } do
	local b: number = byte("+*%^=<>~", idx)
	writeu8(EQ_PAIR, b, eqId)
	writeu8(SCAN_CLASS, b, 14)
end
local KEYWORDS: { [number]: number }, KW_TEXT: { [number]: string } = {}, {}
for tok = Token.Reserved_BEGIN, Token.Reserved_END - 1 do
	local w = string.lower(sub(Token.names[tok], 9))
	KW_TEXT[tok] = w
	if #w <= 6 then
		local key, mult = 0, 1
		for j = 1, #w do
			key, mult = key + byte(w, j) * mult, mult * 256
		end
		KEYWORDS[key] = tok
	end
end
table.freeze(KEYWORDS)
table.freeze(KW_TEXT)
local ESCAPES: { [number]: string } =
	{ [97] = "\a", [98] = "\b", [102] = "\f", [110] = "\n", [114] = "\r", [116] = "\t", [118] = "\v" }
local function utf8code(c: number): string?
	return if c < 128
		then char(c)
		elseif c < 2048 then char(192 + rshift(c, 6), 128 + band(c, 63))
		elseif c < 65536 then char(224 + rshift(c, 12), 128 + band(rshift(c, 6), 63), 128 + band(c, 63))
		elseif c < 1114112 then char(
			240 + rshift(c, 18),
			128 + band(rshift(c, 12), 63),
			128 + band(rshift(c, 6), 63),
			128 + band(c, 63)
		)
		else nil
end
local function clearExtras(self: any)
	self.hasExtra, self.error, self.raw, self.codepoint, self.numberParseResult, self.tokenFinish =
		false, nil, nil, nil, nil, nil
end
local function copyExtras(dst: any, src: any)
	dst.hasExtra, dst.error, dst.raw, dst.codepoint, dst.numberParseResult, dst.tokenFinish =
		src.hasExtra, src.error, src.raw, src.codepoint, src.numberParseResult, src.tokenFinish
end
local function fail(self: any, msg: string, tok: number): number
	self.error, self.hasExtra = msg, true
	return tok
end
function Lexer.new(source: string, options: any?, scratch: any?): any
	options = options or {}
	local length, sc = #source, scratch or {}
	local buf: buffer = if sc.buf and buffer.len(sc.buf) >= length + 1 then sc.buf else buffer.create(length + 1)
	buffer.writestring(buf, 0, source)
	writeu8(buf, length, 0)
	local symMap, iv, cp = sc.symbolMap or {}, math.max(1, options.checkpointInterval or 4096), options.checkpoint
	local hasCp, est = cp ~= nil, if options.lossless then math.min(65536, math.max(16, math.floor(length / 4))) else 0
	local tape = if options.lossless
		then { kinds = table.create(est), starts = table.create(est), finishes = table.create(est), count = 0 }
		else nil
	local self: any = if sc.lexer then sc.lexer else setmetatable({ cache = {} }, Lexer)
	if scratch then
		scratch.buf, scratch.lexer = buf, self
	end
	self.source, self.buf, self.length, self.i, self.kind, self.start, self.finish, self.value, self.symbol =
		source, buf, length, 1, 0, 0, 0, nil, 0
	clearExtras(self)
	self.hasCheckpoint, self.header, self.cached, self.inLookahead, self.tailRecorded = hasCp, true, false, false, false
	self.symbols, self.symbolCount, self.symbolMap, self.ownSymbolMap = {}, 0, symMap, if scratch then nil else symMap
	self.shortSymMap, self.braces = sc.shortSymMap or {}, sc.braces or {}
	self.lineStarts, self.lineCount, self.comments, self.hotcomments, self.tape = { 0 }, 1, {}, {}, tape
	self.skipComments, self.captureComments = options.skipComments ~= false, options.captureComments ~= false
	self.checkpoint, self.checkpointInterval, self.nextCheckpoint, self.decodeCheckpoint =
		cp, iv, if hasCp then iv else math.huge, math.huge
	return self
end
local function tickCp(self: any, pos: number): number
	local cp: ((number) -> boolean?)? = self.checkpoint
	if cp and cp(pos - 1) == false then
		error({ parserSignal = "cancelled" }, 0)
	end
	return pos + self.checkpointInterval
end
local function check(self: any, pos: number): number
	self.i = pos
	if pos >= self.nextCheckpoint then
		self.nextCheckpoint = tickCp(self, pos)
	end
	return self.nextCheckpoint
end
local function ret(self: any, pos: number, tok: number): number
	check(self, pos)
	return tok
end
local function bumpLine(self: any, pos: number, c: number)
	if c == 10 then
		self.lineCount += 1
		self.lineStarts[self.lineCount] = pos
	end
end
local function consume(self: any)
	local i: number = self.i
	bumpLine(self, i, readu8(self.buf, i - 1))
	check(self, i + 1)
end
function Lexer.retainTail(self: any)
	local tape = self.tape
	local first = if tape and tape.count > 0 then tape.finishes[tape.count] else 0
	if tape and self.length > first then
		local n: number = tape.count + 1
		tape.kinds[n], tape.starts[n], tape.finishes[n], tape.count = Token.Unparsed, first, self.length, n
	end
	self.tailRecorded = true
end
local function intern(self: any, name: string): number
	local symMap = self.symbolMap
	local id = symMap[name]
	if not id then
		id = self.symbolCount + 1
		self.symbolCount, self.symbols[id], symMap[name] = id, name, id
	end
	return id
end
Lexer._intern = intern
local function separator(self: any): number
	local buf, i = self.buf, self.i
	local delim, count = readu8(buf, i - 1), 0
	i += 1
	check(self, i)
	while readu8(buf, i - 1) == 61 do
		i, count = i + 1, count + 1
		check(self, i)
	end
	self.i = i
	return if readu8(buf, i - 1) == delim then count else -count - 1
end
local function decodeCheck(self: any, i: number)
	if i >= self.decodeCheckpoint then
		self.decodeCheckpoint = tickCp(self, i)
	end
end
local function decode(self: any, first: number, last: number): string?
	local source, buf, pieces, i, run = self.source, self.buf, {}, first, first
	while i < last do
		decodeCheck(self, i)
		local c = readu8(buf, i - 1)
		if c ~= 92 then
			i += 1
			continue
		end
		pieces[#pieces + 1] = sub(source, run, i - 1)
		i += 1
		c = if i < last then readu8(buf, i - 1) else 0
		if i >= last or c == 0 then
			return nil
		end
		i += 1
		local value: string? = nil
		if c == 10 or c == 13 then
			value, i = "\n", i + if c == 13 and i < last and readu8(buf, i - 1) == 10 then 1 else 0
		elseif c == 122 then
			while i < last and readu8(CHAR_MASK, readu8(buf, i - 1)) == 1 do
				decodeCheck(self, i)
				i += 1
			end
			value = ""
		elseif c == 120 then
			local a = if i + 1 < last then readu8(HEX_VAL, readu8(buf, i - 1)) else 255
			local b = if i + 1 < last then readu8(HEX_VAL, readu8(buf, i)) else 255
			value, i = if a <= 15 and b <= 15 then char(lshift(a, 4) + b) else nil, i + 2
		elseif c == 117 then
			if i + 2 >= last or readu8(buf, i - 1) ~= 123 then
				return nil
			end
			i += 1
			local code, count = 0, 0
			while i < last and readu8(buf, i - 1) ~= 125 and count < 16 do
				local h = readu8(HEX_VAL, readu8(buf, i - 1))
				if h > 15 then
					return nil
				end
				code, count, i = (code * 16 + h) % 4294967296, count + 1, i + 1
			end
			value, i = if count > 0 and i < last and readu8(buf, i - 1) == 125 then utf8code(code) else nil, i + 1
		elseif c >= 48 and c <= 57 then
			local code = c - 48
			for _ = 1, 2 do
				local dc = if i < last then readu8(buf, i - 1) else 0
				if dc < 48 or dc > 57 then
					break
				end
				code, i = code * 10 + dc - 48, i + 1
			end
			value = if code <= 255 then char(code) else nil
		else
			value = ESCAPES[c] or char(c)
		end
		if not value then
			return nil
		end
		pieces[#pieces + 1], run = value, i
	end
	pieces[#pieces + 1] = sub(source, run, last - 1)
	return table.concat(pieces)
end
local function stringValue(self: any, first: number, last: number, escaped: boolean?)
	if escaped then
		self.decodeCheckpoint = if self.hasCheckpoint then first + self.checkpointInterval else math.huge
		self.value = decode(self, first, last)
		if self.value == nil then
			self.error, self.raw, self.hasExtra = "Malformed string", sub(self.source, first, last - 1), true
		end
	else
		self.value = sub(self.source, first, last - 1)
	end
end
local function backslash(self: any)
	local buf, i = self.buf, self.i + 1
	check(self, i)
	local c = readu8(buf, i - 1)
	if c == 0 then
		return
	end
	bumpLine(self, i, c)
	i += 1
	check(self, i)
	if c == 13 and readu8(buf, i - 1) == 10 then
		bumpLine(self, i, 10)
		check(self, i + 1)
	elseif c == 122 then
		while readu8(CHAR_MASK, readu8(buf, i - 1)) == 1 do
			bumpLine(self, i, readu8(buf, i - 1))
			i += 1
			check(self, i)
		end
	end
end
local function scanString(self: any, delim: number, endKind: number, fmtKind: number?): number
	local buf, first, escaped = self.buf, self.i, false
	local i, nextCp = first, check(self, first)
	while true do
		local c = readu8(buf, i - 1)
		if c == delim then
			check(self, i + 1)
			stringValue(self, first, i, escaped)
			return endKind
		elseif c == 92 then
			escaped = true
			if fmtKind and readu8(buf, i) == 117 and readu8(buf, i + 1) == 123 then
				i += 3
				nextCp = if i >= nextCp then check(self, i) else nextCp
			else
				self.i = i
				backslash(self)
				i, nextCp = self.i, self.nextCheckpoint
			end
		elseif fmtKind and c == 123 then
			self.braces[#self.braces + 1] = true
			local dbl = readu8(buf, i) == 123
			check(self, i + if dbl then 2 else 1)
			stringValue(self, first, i, escaped)
			if dbl then
				self.tokenFinish = i - 1
				return fail(
					self,
					"Double braces are not permitted within interpolated strings",
					Token.BrokenInterpDoubleBrace
				)
			end
			return fmtKind
		elseif c == 0 or c == 10 or c == 13 then
			self.i = i
			return fail(self, "Unfinished string", Token.BrokenString)
		else
			i += 1
			nextCp = if i >= nextCp then check(self, i) else nextCp
		end
	end
end
local function finishLong(self: any, first: number, last: number, ok: number): number
	if ok ~= Token.RawString then
		self.value = if not self.skipComments then sub(self.source, first, last - 1) else self.value
		return ok
	end
	local b0 = readu8(self.buf, first - 1)
	local off = if b0 == 10 then 1 elseif b0 == 13 and readu8(self.buf, first) == 10 then 2 else 0
	local slice = sub(self.source, first + off, last - 1)
	self.value = if find(slice, "\r\n", 1, true) then (gsub(slice, "\r\n", "\n")) else slice
	return ok
end
local function long(self: any, sep: number, ok: number, broken: number): number
	consume(self)
	local first, buf, i, nextCp = self.i, self.buf, self.i, self.nextCheckpoint
	while true do
		local c = readu8(buf, i - 1)
		if c == 0 then
			break
		elseif c == 93 then
			local last = i
			self.i = i
			if separator(self) == sep then
				consume(self)
				return finishLong(self, first, last, ok)
			end
			i, nextCp = self.i, self.nextCheckpoint
		else
			bumpLine(self, i, c)
			i += 1
			nextCp = if i >= nextCp then check(self, i) else nextCp
		end
	end
	self.i = i
	local msg = if broken == TOK_BrokenComment then "Unfinished long comment" else "Unfinished long string"
	return fail(self, msg, broken)
end
local function numberSlow(self: any, first: number): number
	local buf, source, nextCp, i = self.buf, self.source, self.nextCheckpoint, self.i
	repeat
		i += 1
		nextCp = if i >= nextCp then check(self, i) else nextCp
		local c: number = readu8(buf, i - 1)
	until not ((c >= 48 and c <= 57) or c == 46 or c == 95)
	local c: number = readu8(buf, i - 1)
	if c == 101 or c == 69 then
		i += 1
		c = readu8(buf, i - 1)
		i += if c == 43 or c == 45 then 1 else 0
	end
	while readu8(CHAR_MASK, readu8(buf, i - 1)) >= 2 do
		i += 1
		nextCp = if i >= nextCp then check(self, i) else nextCp
	end
	self.i = i
	local raw = sub(source, first, i - 1)
	local text = if find(raw, "_", 1, true) then (gsub(raw, "_", "")) else raw
	local s2 = byte(text, 2)
	self.decodeCheckpoint = if self.hasCheckpoint then first + self.checkpointInterval else math.huge
	if byte(text, 1) == 48 and (s2 == 98 or s2 == 66 or s2 == 120 or s2 == 88) then
		local base, high, low, valid, ovf = if s2 == 98 or s2 == 66 then 2 else 16, 0, 0, #text > 2, false
		for p = 3, #text do
			decodeCheck(self, first + p - 1)
			local ch: number = byte(text, p)
			local h = readu8(HEX_VAL, ch)
			if h > 15 or h >= base then
				valid = false
				break
			end
			local prod = low * base + h
			high, low = high * base + math.floor(prod / 4294967296), prod % 4294967296
			if high >= 4294967296 then
				ovf, high, low = true, 4294967295, 4294967295
			end
		end
		self.value = if valid then high * 4294967296 + low else nil
		local imp = valid and high >= 0x200000 and band(low, lshift(1, 64 - countlz(high) - 53) - 1) ~= 0
		self.hasExtra = ovf or imp or self.hasExtra
		local ovfRes = if base == 2 then "BinOverflow" else "HexOverflow"
		self.numberParseResult = if ovf then ovfRes elseif imp then "Imprecise" else "Ok"
	else
		local num = tonumber(text)
		self.value, self.numberParseResult = num, "Ok"
		if num and num >= 9007199254740992 and not find(text, "[^0-9]") and string.format("%.0f", num) ~= text then
			self.numberParseResult, self.hasExtra = "Imprecise", true
		end
	end
	if self.value == nil then
		self.raw, self.numberParseResult = raw, "Malformed"
		return fail(self, "Malformed number", TOK_Number)
	end
	return TOK_Number
end
local function internShort(self: any, p: number, q: number, packed: number): (number, any, number)
	local kw = KEYWORDS[packed]
	if kw then
		self.shortSymMap[packed] = -kw
		return kw, KW_TEXT[kw], 0
	end
	local name = sub(self.source, p + 1, q)
	local id = intern(self, name)
	self.shortSymMap[packed] = id
	return TOK_Name, name, id
end
local function scanSlow(self: any, c: number, cls: number, i: number): number
	local buf = self.buf
	if cls == 3 then
		if i <= self.length and not self.tailRecorded and not self.inLookahead then
			Lexer.retainTail(self)
		end
		return TOK_Eof
	elseif cls == 4 then
		self.i = i + 1
		return scanString(self, c, Token.QuotedString)
	elseif cls == 5 then
		local nb = readu8(buf, i)
		if nb == 45 then
			i += 2
			local first, nextCp = i, check(self, i)
			if readu8(buf, i - 1) == 91 then
				local sep = separator(self)
				if sep >= 0 then
					return long(self, sep, TOK_BlockComment, TOK_BrokenComment)
				end
				i, nextCp = self.i, self.nextCheckpoint
			end
			local ch = readu8(buf, i - 1)
			while ch ~= 0 and ch ~= 10 and ch ~= 13 do
				i += 1
				nextCp = if i >= nextCp then check(self, i) else nextCp
				ch = readu8(buf, i - 1)
			end
			self.i = i
			local keep = not (self.skipComments and readu8(buf, first - 1) ~= 33)
			self.value = if keep then sub(self.source, first, i - 1) else self.value
			return TOK_Comment
		end
		local k = if nb == 62 then 263 elseif nb == 61 then 271 else 45
		return ret(self, i + if nb == 62 or nb == 61 then 2 else 1, k)
	elseif cls == 6 then
		local nb = readu8(buf, i)
		if nb == 46 then
			local t = readu8(buf, i + 1)
			local k = if t == 46 then 262 elseif t == 61 then 277 else 261
			return ret(self, i + if t == 46 or t == 61 then 3 else 2, k)
		elseif nb >= 48 and nb <= 57 then
			check(self, i + 1)
			return numberSlow(self, i)
		end
		return ret(self, i + 1, 46)
	elseif cls == 7 then
		local nb = readu8(buf, i)
		if nb ~= 91 and nb ~= 61 then
			return ret(self, i + 1, 91)
		end
		local sep = separator(self)
		if sep >= 0 then
			return long(self, sep, Token.RawString, Token.BrokenString)
		end
		return fail(self, "Invalid long string delimiter", Token.BrokenString)
	elseif cls == 8 then
		check(self, i + 1)
		return scanString(self, 96, Token.InterpStringSimple, Token.InterpStringBegin)
	elseif cls == 9 then
		check(self, i + 1)
		local braces = self.braces
		local n = #braces
		if c == 123 then
			braces[n + 1] = if n > 0 then false else nil
			return 123
		elseif n > 0 then
			local interp = braces[n]
			braces[n] = nil
			if interp then
				return scanString(self, 96, Token.InterpStringEnd, Token.InterpStringMid)
			end
		end
		return 125
	elseif cls == 10 then
		local nb = readu8(buf, i)
		if nb == 47 then
			local eq = readu8(buf, i + 1) == 61
			return ret(self, i + if eq then 3 else 2, if eq then Token.FloorDivAssign else Token.FloorDiv)
		end
		return ret(self, i + if nb == 61 then 2 else 1, if nb == 61 then Token.DivAssign else 47)
	elseif cls == 12 then
		i += 1
		local nextCp, nb, name = check(self, i), readu8(buf, i - 1), ""
		if nb == 91 then
			return ret(self, i + 1, Token.AttributeOpen)
		elseif readu8(CHAR_MASK, nb) == 4 then
			local q = i - 1
			repeat
				q += 1
				nextCp = if q + 1 >= nextCp then check(self, q + 1) else nextCp
			until readu8(CHAR_MASK, readu8(buf, q)) < 2
			self.i, name = q + 1, sub(self.source, i, q)
		end
		self.value, self.symbol = name, intern(self, name)
		return TOK_Attribute
	end
	if c < 192 or c >= 248 then
		check(self, i + 1)
		return fail(self, "Invalid UTF-8 byte", Token.BrokenUnicode)
	end
	local size = if c < 224 then 2 elseif c < 240 then 3 else 4
	local code = band(c, if size == 2 then 31 elseif size == 3 then 15 else 7)
	i += 1
	check(self, i)
	for _ = 2, size do
		local cb: number = readu8(buf, i - 1)
		if cb < 128 or cb >= 192 then
			self.i = i
			return fail(self, "Invalid UTF-8 sequence", Token.BrokenUnicode)
		end
		code, i = lshift(code, 6) + band(cb, 63), i + 1
		check(self, i)
	end
	self.i, self.codepoint, self.value = i, code, code
	return fail(self, "Unexpected Unicode character", Token.BrokenUnicode)
end
function Lexer.rawText(self: any): string
	if self.raw ~= nil then
		return self.raw
	end
	local k, s, f, v = self.kind, self.start, self.finish, self.value
	local sepEnd = if k == Token.RawString then find(self.source, "[", s + 2, true) else nil
	return if k == TOK_Number
		then sub(self.source, s + 1, f)
		elseif k == Token.QuotedString or (k >= Token.InterpStringBegin and k <= Token.InterpStringSimple) then sub(
			self.source,
			s + 2,
			f - 1
		)
		elseif sepEnd then sub(self.source, sepEnd + 1, f - (sepEnd - s))
		elseif type(v) == "string" then v
		elseif v ~= nil then tostring(v)
		else ""
end
local function skipWsCp(self: any, buf: buffer, p: number): (number, number)
	local nextCp: number, i: number, c: number = self.nextCheckpoint, p + 1, readu8(buf, p)
	while readu8(CHAR_MASK, c) == 1 do
		bumpLine(self, i, c)
		i += 1
		nextCp = if i >= nextCp then check(self, i) else nextCp
		c = readu8(buf, i - 1)
	end
	return i - 1, c
end
local function scanIdentCp(self: any, buf: buffer, p: number): number
	local q: number, nextCp: number = p + 1, check(self, p + 2)
	while readu8(CHAR_MASK, readu8(buf, q)) >= 2 do
		q += 1
		nextCp = if q + 1 >= nextCp then check(self, q + 1) else nextCp
	end
	return q
end
local function scanSlowToken(self: any, dst: any, tape: any, p: number, c: number, cls: number): boolean
	local sStart, sVal, sSym = self.start, self.value, self.symbol
	self.i, self.start, self.value, self.symbol = p + 1, p, nil, 0
	local kind: number = scanSlow(self, c, cls, p + 1)
	local rawEnd: number, scannedVal, scannedSym = self.i - 1, self.value, self.symbol
	if dst ~= self then
		self.start, self.value, self.symbol = sStart, sVal, sSym
	end
	local finish: number = if self.hasExtra and self.tokenFinish then self.tokenFinish else rawEnd
	dst.kind, dst.start, dst.finish, dst.value, dst.symbol = kind, p, finish, scannedVal, scannedSym
	if tape and rawEnd > p then
		local n: number = tape.count + 1
		tape.kinds[n], tape.starts[n], tape.finishes[n], tape.count = kind, p, rawEnd, n
	end
	if kind == TOK_Comment or kind == TOK_BlockComment or kind == TOK_BrokenComment then
		if self.captureComments then
			self.comments[#self.comments + 1] = { kind = kind, start = p, finish = finish }
		end
		if kind == TOK_Comment and scannedVal and byte(scannedVal, 1) == 33 then
			local last = #scannedVal
			while last > 0 and readu8(CHAR_MASK, (byte(scannedVal, last))) == 1 do
				last -= 1
			end
			self.hotcomments[#self.hotcomments + 1] =
				{ header = self.header, content = sub(scannedVal, 2, last), start = p, finish = finish }
		end
		return self.skipComments and kind ~= TOK_BrokenComment
	elseif kind ~= TOK_Eof then
		self.header = false
	end
	return false
end
local function popCache(self: any, dst: any): number
	self.cached = false
	local c = self.cache
	dst.kind, dst.start, dst.finish, dst.value, dst.symbol = c.kind, c.start, c.finish, c.value, c.symbol
	if c.hasExtra or self.hasExtra or c.numberParseResult ~= nil then
		if c.hasExtra then
			copyExtras(self, c)
		else
			clearExtras(self)
			self.numberParseResult = c.numberParseResult
		end
	end
	if c.kind == TOK_Eof and self.i <= self.length and not self.tailRecorded then
		Lexer.retainTail(self)
	end
	return c.kind
end
local function scanInto(self: any, dst: any): number
	if self.cached then
		return popCache(self, dst)
	end
	local buf: buffer, tape, hasCp: boolean = self.buf, self.tape, self.hasCheckpoint
	while true do
		local p: number = self.i - 1
		local first: number, c: number = p, readu8(buf, p)
		if not hasCp then
			if c == 32 then
				p += 1
				c = readu8(buf, p)
			end
			if c <= 32 and c ~= 0 then
				local ls, lc: number = self.lineStarts, self.lineCount
				while true do
					if c == 32 or c == 9 or (c >= 11 and c <= 13) then
						p += 1
					elseif c == 10 then
						lc, p = lc + 1, p + 1
						ls[lc] = p
					else
						break
					end
					c = readu8(buf, p)
				end
				self.lineCount = lc
			end
		else
			p, c = skipWsCp(self, buf, p)
		end
		if tape and p > first then
			local n: number = tape.count + 1
			tape.kinds[n], tape.starts[n], tape.finishes[n], tape.count = TOK_Whitespace, first, p, n
		end
		if self.hasExtra then
			clearExtras(self)
		end
		local cls: number = readu8(SCAN_CLASS, c)
		local kind: number, finish: number, val: any, sym: number = 0, 0, nil, 0
		if cls == 1 then
			local q: number = p + 1
			if hasCp then
				q = scanIdentCp(self, buf, p)
			else
				while readu8(CHAR_MASK, readu8(buf, q)) >= 2 do
					q += 1
				end
			end
			self.i, finish = q + 1, q
			local len: number = q - p
			if len <= 6 then
				local packed: number = if len == 1
					then c
					elseif len == 2 then readu16(buf, p)
					elseif len == 3 then readu16(buf, p) + readu8(buf, p + 2) * 65536
					elseif len == 4 then readu32(buf, p)
					elseif len == 5 then readu32(buf, p) + readu8(buf, p + 4) * 4294967296
					else readu32(buf, p) + readu16(buf, p + 4) * 4294967296
				local id: number? = self.shortSymMap[packed]
				if id then
					if id > 0 then
						kind, val, sym = TOK_Name, self.symbols[id], id
					else
						kind = -id
						val = KW_TEXT[kind]
					end
				else
					kind, val, sym = internShort(self, p, q, packed)
				end
			elseif len == 8 and readu32(buf, p) == 0x636E7566 and readu32(buf, p + 4) == 0x6E6F6974 then
				kind, val = TOK_ReservedFunction, "function"
			else
				val = sub(self.source, p + 1, q)
				kind, sym = TOK_Name, intern(self, val)
			end
		elseif cls == 0 or (cls == 9 and #self.braces == 0) then
			local ni: number = p + 2
			self.i, kind, finish = ni, c, p + 1
			if hasCp and ni >= self.nextCheckpoint then
				check(self, ni)
			end
		elseif cls == 14 or cls == 11 then
			local ni: number = p + 2
			if cls == 14 and readu8(buf, p + 1) == 61 then
				ni, kind = p + 3, 256 + readu8(EQ_PAIR, c)
			elseif cls == 11 and readu8(buf, p + 1) == 58 then
				ni, kind = p + 3, TOK_DoubleColon
			else
				kind = c
			end
			self.i, finish = ni, ni - 1
			if hasCp and ni >= self.nextCheckpoint then
				check(self, ni)
			end
		elseif cls == 2 then
			local fastOk = false
			if not hasCp then
				local numVal: number, q: number = c - 48, p + 1
				local nc: number = readu8(buf, q)
				while nc >= 48 and nc <= 57 do
					numVal, q = numVal * 10 + (nc - 48), q + 1
					nc = readu8(buf, q)
				end
				if q - p <= 15 and nc ~= 46 and nc ~= 95 and nc ~= 101 and nc ~= 69 and readu8(CHAR_MASK, nc) < 2 then
					self.i, self.numberParseResult, kind, finish, val, fastOk = q + 1, "Ok", TOK_Number, q, numVal, true
				end
			end
			if not fastOk then
				local sv = self.value
				self.i, self.value = p + 1, nil
				kind = numberSlow(self, p + 1)
				finish, val = self.i - 1, self.value
				self.value = if dst ~= self then sv else self.value
			end
		else
			if scanSlowToken(self, dst, tape, p, c, cls) then
				continue
			end
			return dst.kind
		end
		dst.kind, dst.start, dst.finish, dst.value, dst.symbol = kind, p, finish, val, sym
		if tape and finish > p then
			local n: number = tape.count + 1
			tape.kinds[n], tape.starts[n], tape.finishes[n], tape.count = kind, p, finish, n
		end
		self.header = false
		return kind
	end
end
Lexer._scanInto = scanInto
function Lexer.next(self: any): number
	return scanInto(self, self)
end
function Lexer.lookahead(self: any): (number, any)
	local cache = self.cache
	if self.cached then
		return cache.kind, cache.value
	end
	local hadExtra = self.hasExtra or self.numberParseResult ~= nil
	local hE, err, raw, cp, npr, tf
	if hadExtra then
		hE, err, raw, cp, npr, tf =
			self.hasExtra, self.error, self.raw, self.codepoint, self.numberParseResult, self.tokenFinish
		clearExtras(self)
	end
	self.inLookahead = true
	scanInto(self, cache)
	self.inLookahead = false
	cache.hasExtra, cache.numberParseResult = self.hasExtra, self.numberParseResult
	if self.hasExtra then
		copyExtras(cache, self)
	end
	if hadExtra then
		self.hasExtra, self.error, self.raw, self.codepoint, self.numberParseResult, self.tokenFinish =
			hE, err, raw, cp, npr, tf
	elseif self.hasExtra or self.numberParseResult ~= nil then
		clearExtras(self)
	end
	self.cached = true
	return cache.kind, cache.value
end
return Lexer

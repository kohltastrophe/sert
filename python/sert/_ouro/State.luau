--!strict
--!optimize 2
--!native
-- Fresh Luau translation of parser bookkeeping. Luau upstream MIT LICENSE.md.
local Arena, Diagnostics, Lexer, Profiles, Token =
	require("./Arena"), require("./Diagnostics"), require("./Lexer"), require("./Profiles"), require("./Token")
local arenaList, arenaListFromRange, lexerScanInto, lexerLookahead =
	Arena.list, Arena.listFromRange, Lexer._scanInto, Lexer.lookahead
local ConfusablesMod: { [number]: string }? = nil
local PUNCT: { [number]: string }, ABSTRACT: { [number]: string } = {}, {}
local function fillPairs(dst: { [number]: string }, spec: string)
	for _, entry in string.split(spec, "|") do
		local sep = string.find(entry, "=", 1, true) :: number
		dst[tonumber(string.sub(entry, 1, sep - 1)) :: number] = string.sub(entry, sep + 1)
	end
end
fillPairs(
	PUNCT,
	"0=<eof>|257='=='|258='<='|259='>='|260='~='|261='..'|262='...'|263='->'|264='::'|265='//'|270='+='|271='-='|272='*='|273='/='|274='//='|275='%='|276='^='|277='..='|282=comment|285='@['|286=malformed string|287=unfinished comment|289='{{', which is invalid (did you mean '\\{'?)"
)
fillPairs(
	ABSTRACT,
	"266=the beginning of an interpolated string|267=the middle of an interpolated string|268=the end of an interpolated string|269=interpolated string|278=string|279=string|280=number|288=invalid UTF-8 sequence"
)
local INTERP_FMT: { [number]: string } = { [266] = "`%s{", [267] = "}%s{", [268] = "}%s`", [269] = "`%s`" }
local State: any = {}
State.__index = State
local TOK_Name = Token.Name
function State.new(lexer: any, arena: any, options: any, scratch: any?): any
	local cp, prof, sc = options.checkpoint, options.flags or Profiles.resolve(options.profile), scratch or {}
	local self: any = if sc.state then sc.state else setmetatable({}, State)
	if scratch then
		scratch.state = self
	end
	self.lexer, self.arena, self.source, self.options, self.diagnostics = lexer, arena, lexer.source, options, {}
	self.nodes, self.kinds, self.starts, self.finishes, self.bindings =
		arena.nodes, arena.kinds, arena.starts, arena.finishes, arena.bindings
	self.checkpoint, self.hasCheckpoint, self.recursionLimit, self.profile =
		cp, cp ~= nil, options.recursionLimit or 1000, prof
	self.hasClasses, self.hasExportValue = prof.DebugLuauUserDefinedClasses == true, prof.LuauExportValueSyntax == true
	self.hasIfLocal, self.hasWhileLocal =
		prof.LuauExperimentalIfLocalSyntax == true, prof.LuauExperimentalWhileLocalSyntax == true
	self.locals, self.localStack, self.listScratch, self.auxScratch =
		sc.locals or {}, sc.localStack or {}, sc.listScratch or {}, sc.auxScratch or {}
	self.recoveryStack, self.exportBindings = sc.recoveryStack or {}, sc.exportBindings or {}
	self.nodeCount, self.bindingCount, self.localTop, self.listTop, self.auxTop, self.recoveryTop = 0, 0, 0, 0, 0, 0
	self.functionDepth, self.loopDepth, self.blockDepth, self.depth, self.typeFunctionDepth = 0, 0, 0, 0, 0
	self.vararg, self.inClassMethodBody, self.moduleReturn = true, false, false
	self.kind, self.start, self.finish, self.value, self.symbol = 0, 0, 0, nil, 0
	self.previousStart, self.previousFinish, self.work, self.endMismatchLine, self.endMismatchKind = 0, 0, 0, nil, nil
	return self
end
function State._checkpoint(self: any)
	self.work += 1
	if bit32.band(self.work, 255) == 0 then
		local cp: ((number) -> boolean?)? = self.checkpoint
		if cp and cp(self.start) == false then
			error({ parserSignal = "cancelled" }, 0)
		end
	end
end
local function advance(self: any)
	self.previousStart, self.previousFinish = self.start, self.finish
	lexerScanInto(self.lexer, self)
	if self.hasCheckpoint then
		State._checkpoint(self)
	end
end
State.advance = advance
function State.peek(self: any): (number, any)
	return lexerLookahead(self.lexer)
end
function State.isName(self: any, name: string): boolean
	return self.kind == TOK_Name and self.value == name
end
function State.consume(self: any, kind: number): boolean
	if self.kind ~= kind then
		return false
	end
	advance(self)
	return true
end
function State.sameLine(self: any, a: number, b: number): boolean
	if a >= b or a >= self.lexer.lineStarts[self.lexer.lineCount] then
		return true
	end
	local nl = string.find(self.source, "\n", a + 1, true)
	return nl == nil or nl > b
end
function State.tokenName(self: any, kind: number?): string
	local tok, cur = kind or self.kind, kind == nil
	if PUNCT[tok] then
		return PUNCT[tok]
	elseif tok < 256 then
		return `'{string.char(tok)}'`
	elseif tok == TOK_Name or tok == Token.Attribute then
		return if cur then `'{tostring(self.value)}'` elseif tok == TOK_Name then "identifier" else "attribute"
	elseif tok >= Token.Reserved_BEGIN and tok < Token.Reserved_END then
		return `'{string.lower(string.sub(Token.names[tok], 9))}'`
	elseif not cur then
		return ABSTRACT[tok] or "<unknown>"
	end
	local lex = self.lexer
	lex.kind, lex.start, lex.finish, lex.value = self.kind, self.start, self.finish, self.value
	local raw = tostring(lex:rawText())
	local z = string.find(raw, "\0", 1, true)
	raw = if z then string.sub(raw, 1, z - 1) else raw
	if tok == Token.BrokenUnicode then
		local code = lex.codepoint
		if not code or code == 0 then
			return "invalid UTF-8 sequence"
		end
		ConfusablesMod = ConfusablesMod or require("./Confusables")
		local c = (ConfusablesMod :: { [number]: string })[code]
		return string.format("Unicode character U+%x", code) .. (if c then ` (did you mean '{c}'?)` else "")
	end
	return if tok == Token.QuotedString or tok == Token.RawString
		then `"{raw}"`
		elseif tok == Token.Number then `'{raw}'`
		elseif INTERP_FMT[tok] then string.format(INTERP_FMT[tok], raw)
		else Token.names[tok] or tostring(tok)
end
function State.report(self: any, a: number, b: number, msg: string, code: string?): number
	local diags = self.diagnostics
	local n, lim, noLim = #diags, self.options.errorLimit or 100, self.options.noErrorLimit
	if diags[n] and diags[n].start == a and diags[n].finish == b then
		return n - 1
	elseif not noLim and lim == 1 then
		error({ parserSignal = "limit", start = a, finish = b, message = msg }, 0)
	end
	n += 1
	diags[n] = { start = a, finish = b, message = msg, code = code or "syntax" }
	if not noLim and n >= lim then
		error({ parserSignal = "limit", start = a, finish = b, message = `Reached error limit ({lim})` }, 0)
	end
	return n - 1
end
function State.expect(self: any, kind: number, ctx: string?): boolean
	if self.kind == kind then
		advance(self)
		return true
	end
	local c = if ctx then " when parsing " .. ctx else ""
	self:report(self.start, self.finish, `Expected {self:tokenName(kind)}{c}, got {self:tokenName()}`)
	if self:peek() == kind then
		advance(self)
		advance(self)
	end
	return false
end
function State.recoveryPush(self: any, tok: number)
	self.recoveryTop += 1
	self.recoveryStack[self.recoveryTop] = tok
end
function State.symbolFor(self: any, text: string): number
	return self.lexer:_intern(text)
end
function State.expectName(self: any, ctx: string?): (number, number, number)
	local a: number, b: number = self.start, self.finish
	if self.kind == TOK_Name then
		local sym: number = self.symbol
		advance(self)
		return sym, a, b
	end
	self:report(a, b, `Expected identifier{if ctx then " when parsing " .. ctx else ""}, got {self:tokenName()}`)
	return self:symbolFor("%error-id%"), a, a
end
function State.node(self: any, node: any): number
	local id: number = self.nodeCount + 1
	self.nodeCount = id
	self.nodes[id], self.kinds[id], self.starts[id], self.finishes[id] = node, node.kind, node.start, node.finish
	return id
end
function State.list(self: any, items: { any }): number
	return arenaList(self.arena, items)
end
function State.pushAux(self: any, v: any)
	self.auxTop += 1
	self.auxScratch[self.auxTop] = v
end
function State.commitAux(self: any, base: number): number
	local n: number = self.auxTop - base
	self.auxTop = base
	return if n <= 0 then 0 else arenaListFromRange(self.arena, self.auxScratch, base + 1, n)
end
function State.pushList(self: any, v: any)
	self.listTop += 1
	self.listScratch[self.listTop] = v
end
function State.commitList(self: any, base: number): number
	local n: number = self.listTop - base
	self.listTop = base
	return if n <= 0 then 0 else arenaListFromRange(self.arena, self.listScratch, base + 1, n)
end
function State.bind(self: any, sym: number, a: number, b: number, ann: number?, ic: boolean?): number
	local id: number, locals, top: number = self.bindingCount + 1, self.locals, self.localTop + 1
	local sh: number = locals[sym] or 0
	self.bindingCount, self.localTop, locals[sym], self.localStack[top] = id, top, id, id
	local rec: any = { name = sym, start = a, finish = b, annotation = ann or 0, shadow = sh }
	rec.functionDepth, rec.loopDepth, rec.scopeDepth, rec.isConst, rec.isExported =
		self.functionDepth, self.loopDepth, self.blockDepth, ic or false, false
	self.bindings[id] = rec
	return id
end
function State.raiseRecursion(self: any, ctx: string?)
	local m = `Exceeded allowed recursion depth; simplify your {ctx or "syntax"} to make the code compile`
	error({ parserSignal = "limit", start = self.start, finish = self.finish, message = m }, 0)
end
function State.expectClose(self: any, exp: number, op: number, bg: number, search: boolean?, endM: boolean?): boolean
	if self.kind == exp then
		if endM then
			local ls, lc = self.lexer.lineStarts, self.lexer.lineCount
			local lastLs = ls[lc]
			if bg < lastLs or self.start < lastLs then
				local l, c = Diagnostics.position(ls, bg)
				local cl, cc = if self.start < lastLs then Diagnostics.position(ls, self.start) else lc - 1, 0
				cc = if self.start < lastLs then cc else self.start - lastLs
				if cl ~= l and cc ~= c and (not self.endMismatchLine or self.endMismatchLine < l) then
					self.endMismatchKind, self.endMismatchLine = op, l
				end
			end
		end
		advance(self)
		return true
	end
	local ls = self.lexer.lineStarts
	local l, c = Diagnostics.position(ls, bg)
	local wh = if Diagnostics.position(ls, self.start) == l then `column {c + 1}` else `line {l + 1}`
	local susp = self.endMismatchLine
	local ex = if endM
			and susp
			and susp > l
		then `; did you forget to close {self:tokenName(self.endMismatchKind)} at line {susp + 1}?`
		else ""
	local m = `Expected {self:tokenName(exp)} (to close {self:tokenName(op)} at {wh}), got {self:tokenName()}{ex}`
	self:report(self.start, self.finish, m)
	if search then
		local prevL, stack, rtop = Diagnostics.position(ls, self.previousFinish), self.recoveryStack, self.recoveryTop
		while self.kind ~= 0 and self.kind ~= exp and Diagnostics.position(ls, self.start) == prevL do
			local idx = table.find(stack, self.kind, 1)
			if idx and idx <= rtop then
				break
			end
			advance(self)
		end
		return self:consume(exp)
	elseif self:peek() == exp then
		advance(self)
		advance(self)
		return true
	end
	return false
end
return State

--!strict
--!optimize 2
--!native
-- Derived from Luau 0.749 Parser.cpp, Copyright (c) 2019-2026 Roblox Corporation. MIT.
local T, Arena, Lexer, State = require("./Token"), require("./Arena"), require("./Lexer"), require("./State")
local K, scanInto, aList, aList1, aRange = Arena.Kinds, Lexer._scanInto, Arena.list, Arena.list1, Arena.listFromRange
local expect, expectClose, expectName, sameLine = State.expect, State.expectClose, State.expectName, State.sameLine
local TOK_Eof, TOK_Dot3, TOK_DoubleColon, TOK_Number, TOK_Name = T.Eof, T.Dot3, T.DoubleColon, T.Number, T.Name
local T_Else, T_End, T_Fn, T_Loc = T.ReservedElse, T.ReservedEnd, T.ReservedFunction, T.ReservedLocal
local K_LocE, K_Glb, K_Num, K_Str = K.AstExprLocal, K.AstExprGlobal, K.AstExprConstantNumber, K.AstExprConstantString
local K_Call, K_IndexName, K_Fn, K_Binary = K.AstExprCall, K.AstExprIndexName, K.AstExprFunction, K.AstExprBinary
local K_Loc, K_LocFn, K_For, K_ForIn = K.AstStatLocal, K.AstStatLocalFunction, K.AstStatFor, K.AstStatForIn
local K_In, K_Cast, K_CA, readu8 = K.AstExprInstantiate, K.AstExprTypeAssertion, K.AstStatCompoundAssign, buffer.readu8
local Runtime = {}
local expression: any, block: any, statement: any, primary: any, simple: any, classStat: any
local functionBody: any, attributes: any, parseIf: any, exportValue: any, tableConstructor: any
local BINARY_OP: { [number]: string }, COMPOUND: { [number]: string } = {}, {}
local BINARY_LEFT, BINARY_RIGHT, PRIMARY_SUFFIX = buffer.create(320), buffer.create(320), buffer.create(320)
for _, tok in { 46, 58, 91, 40, 123, T.QuotedString, T.RawString, 60 } do
	buffer.writeu8(PRIMARY_SUFFIX, tok, 1)
end
local B_TOKS = { 43, 45, 42, 47, 37, 94, 60, 62, 265, 261, 260, 257, 258, 259, 291, 305 }
local BO = "Add Sub Mul Div Mod Pow CompareLt CompareGt FloorDiv Concat CompareNe CompareEq CompareLe CompareGe And Or"
local B_L, B_R = "66777:3375333321", "6677793374333321"
for i, n in string.split(BO, " ") do
	local t = B_TOKS[i]
	BINARY_OP[t] = n
	buffer.writeu8(BINARY_LEFT, t, string.byte(B_L, i) - 48)
	buffer.writeu8(BINARY_RIGHT, t, string.byte(B_R, i) - 48)
end
for i, op in string.split("Add Sub Mul Div FloorDiv Mod Pow Concat", " ") do
	COMPOUND[T.AddAssign + i - 1] = op
end
local ZERO_LOC = table.freeze({ start = 0, finish = 0 })
local CONFUSABLE: { [number]: { any } } = {}
CONFUSABLE[38] = { 38, 2, "And", "Unexpected '&&'; did you mean 'and'?" }
CONFUSABLE[124] = { 124, 1, "Or", "Unexpected '||'; did you mean 'or'?" }
CONFUSABLE[33] = { 61, 3, "CompareNe", "Unexpected '!='; did you mean '~='?" }
local ATTR_TYPES: { [string]: string } = { checked = "Checked", native = "Native", deprecated = "Deprecated" }
local function advance(s: any)
	s.previousStart, s.previousFinish = s.start, s.finish
	scanInto(s.lexer, s)
	if s.hasCheckpoint then
		State._checkpoint(s)
	end
end
local function addNode(s: any, node: any): number
	local id: number = s.nodeCount + 1
	s.nodeCount = id
	s.nodes[id], s.kinds[id], s.starts[id], s.finishes[id] = node, node.kind, node.start, node.finish
	return id
end
local function commitList(s: any, base: number): number
	local count: number = s.listTop - base
	s.listTop = base
	return if count == 1
		then aList1(s.arena, s.listScratch[base + 1])
		elseif count <= 0 then 0
		else aRange(s.arena, s.listScratch, base + 1, count)
end
local function pushList(s: any, v: any)
	s.listTop += 1
	s.listScratch[s.listTop] = v
end
local function bumpDepth(s: any, ctx: string)
	local d: number = s.depth + 1
	s.depth = d
	if d > s.recursionLimit then
		s:raiseRecursion(ctx)
	end
end
local function bindLocal(s: any, sym: number, a: number, b: number, ann: number?, isConst: boolean?): number
	local id: number, locals, top: number = s.bindingCount + 1, s.locals, s.localTop + 1
	local sh: number = locals[sym] or 0
	s.bindingCount, s.localTop, locals[sym], s.localStack[top] = id, top, id, id
	s.bindings[id] = {
		name = sym,
		start = a,
		finish = b,
		annotation = ann or 0,
		shadow = sh,
		functionDepth = s.functionDepth,
		loopDepth = s.loopDepth,
		scopeDepth = s.blockDepth,
		isConst = isConst or false,
		isExported = false,
	}
	return id
end
local function restoreScope(s: any, mark: number)
	local stack, bindings, locals = s.localStack, s.bindings, s.locals
	for i = s.localTop, mark + 1, -1 do
		local b = bindings[stack[i]]
		locals[b.name], stack[i] = b.shadow, nil
	end
	s.localTop = if s.localTop > mark then mark else s.localTop
end
local function exprError(s: any, a: number, b: number, msg: string, ch: { number }?): number
	local ix, el = s:report(a, b, msg), if ch then aList(s.arena, ch) else 0
	return addNode(s, { kind = K.AstExprError, start = a, finish = b, expressions = el, messageIndex = ix })
end
local function statError(s: any, a: number, b: number, msg: string, ex: { number }?, st: { number }?): number
	local ix, el, sl = s:report(a, b, msg), if ex then aList(s.arena, ex) else 0, if st then aList(s.arena, st) else 0
	local n = { kind = K.AstStatError, start = a, finish = b, expressions = el, statements = sl, messageIndex = ix }
	return addNode(s, n)
end
local function exprList(s: any): (number, number, number)
	local first = expression(s)
	if s.kind ~= 44 then
		return aList1(s.arena, first), 1, first
	end
	local base: number, last, cnt = s.listTop, first, 1
	pushList(s, first)
	while s.kind == 44 do
		advance(s)
		if s.kind == 41 then
			s:report(s.start, s.finish, "Expected expression after ',' but got ')' instead")
			break
		end
		last = expression(s)
		pushList(s, last)
		cnt += 1
	end
	return commitList(s, base), cnt, last
end
local function binding(s: any): (number, number, number, number)
	local nm: number, a: number, b: number = s.symbol, s.start, s.finish
	if s.kind == TOK_Name then
		advance(s)
	else
		nm, a = expectName(s, "variable name")
	end
	if s.kind ~= 58 then
		return nm, a, b, 0
	end
	advance(s)
	return nm, a, b, s.parseType(s)
end
local function pushBind4(s: any, n: number, a: number, b: number, ann: number)
	local top: number, sc = s.listTop, s.listScratch
	sc[top + 1], sc[top + 2], sc[top + 3], sc[top + 4], s.listTop = n, a, b, ann, top + 4
end
local function commitBindings(s: any, base: number, top: number, isConst: boolean): number
	local sc, outIdx: number = s.listScratch, base
	for idx = base + 1, top, 4 do
		outIdx += 1
		sc[outIdx] = bindLocal(s, sc[idx], sc[idx + 1], sc[idx + 2], sc[idx + 3], isConst)
	end
	s.listTop = outIdx
	return commitList(s, base)
end
local function identExpr(s: any, sym: number, a: number, b: number): number
	local lid: number? = s.locals[sym]
	if lid and lid ~= 0 then
		local rec = s.bindings[lid]
		if s.typeFunctionDepth > 0 and rec.functionDepth < s.typeFunctionDepth then
			return exprError(s, a, b, `Type function cannot reference outer local '{s.arena.symbols[sym]}'`)
		end
		local uv = rec.functionDepth ~= s.functionDepth
		return addNode(s, { kind = K_LocE, start = a, finish = b, ["local"] = lid, upvalue = uv })
	end
	return addNode(s, { kind = K_Glb, start = a, finish = b, name = sym })
end
local function nameExpr(s: any, ctx: string?): number
	local a: number, b: number, sym: number = s.start, s.finish, s.symbol
	if s.kind ~= TOK_Name then
		return exprError(s, a, b, `Expected identifier when parsing {ctx or "expression"}, got {s:tokenName()}`)
	end
	advance(s)
	return identExpr(s, sym, a, b)
end
local function indexName(s: any, ctx: string?, opPos: number): (number, number, number)
	local a: number, b: number, val, tok: number = s.start, s.finish, s.value, s.kind
	if tok == TOK_Name then
		local sym: number = s.symbol
		advance(s)
		return sym, a, b
	end
	s:report(a, b, `Expected identifier{if ctx then " when parsing " .. ctx else ""}, got {s:tokenName()}`)
	if tok >= T.Reserved_BEGIN and tok < T.Reserved_END and sameLine(s, opPos, a) then
		advance(s)
		return s:symbolFor(val), a, b
	end
	return s:symbolFor("%error-id%"), a, a
end
local function mkIdx(s: any, a: number, e: number, i: number, c: number, d: number, o: string, p: any, q: any): number
	return addNode(s, {
		kind = K_IndexName,
		start = a,
		finish = d,
		expr = e,
		index = i,
		indexStart = c,
		indexFinish = d,
		op = o,
		privateAccess = p,
		opPosition = q,
	})
end
local function lvalue(s: any, id: number, forceConst: boolean?): number
	local n = s.nodes[id]
	local k: number = n.kind
	local isC = k == K_LocE and s.bindings[n["local"]].isConst
	if not isC and (k == K_LocE or k == K_Glb or k == K_IndexName or k == K.AstExprIndexExpr) then
		return id
	end
	local msg = if isC and (forceConst or s.hasExportValue)
		then `Variable '{s.arena.symbols[s.bindings[n["local"]].name]}' is constant and may not be reassigned`
		else "Assigned expression must be a variable or a field"
	return exprError(s, n.start, n.finish, msg, { id })
end
local function isPrivateFieldName(name: string?): boolean
	return name ~= nil and string.byte(name, 1) == 95 and string.byte(name, 2) ~= 95
end
local function stringExpr(s: any): number
	local a: number, b: number, v = s.start, s.finish, s.value
	advance(s)
	return if v == nil
		then exprError(s, a, b, "String literal contains malformed escape sequence")
		else addNode(s, { kind = K_Str, start = a, finish = b, value = v })
end
local AMBIG_CALL =
	"Ambiguous syntax: this looks like an argument list for a function call, but could also be a start of new statement; use ';' to separate statements"
local function call(s: any, func: number, selfCall: boolean, typeArgs: number?): number
	local a: number, fnFin: number = s.starts[func], s.finishes[func]
	local args, argS: number, argF: number, openPos: number, tblCall = 0, s.start, s.finish, s.start, false
	if s.kind == 40 then
		if not sameLine(s, fnFin, s.start) then
			s:report(s.start, s.finish, AMBIG_CALL)
		end
		argS = s.finish
		advance(s)
		args, argF = if s.kind ~= 41 then exprList(s) else 0, s.finish
		expectClose(s, 41, 40, openPos)
	elseif s.kind == 123 then
		tblCall, argS = true, s.finish
		local arg = tableConstructor(s)
		args, argF = aList1(s.arena, arg), s.finishes[arg]
	elseif s.kind == T.QuotedString or s.kind == T.RawString then
		args = aList1(s.arena, stringExpr(s))
	else
		local sl = selfCall and not sameLine(s, fnFin, s.start)
		local msg = if sl
			then "Expected function call arguments after '('"
			else "Expected '(', '{' or <string> when parsing function call, got " .. s:tokenName()
		return exprError(s, a, if sl then fnFin else s.start, msg, { func })
	end
	return addNode(s, {
		kind = K_Call,
		start = a,
		finish = argF,
		func = func,
		args = args,
		self = selfCall,
		tableCall = tblCall,
		argStart = argS,
		argFinish = argF,
		typeArguments = typeArgs or 0,
	})
end
local function instantiation(s: any): number
	local a: number = s.start
	expect(s, 60, "type instantiation")
	local types = s.parseTypeParams(s)
	expectClose(s, 62, 60, a)
	return types
end
local function primarySuffix(s: any, a: number, res: number, asStat: boolean?): number
	local chain = 0
	while true do
		local k: number = s.kind
		if k == 46 or k == 58 then
			advance(s)
			local idx, ia, ib = indexName(s, if k == 58 then "method name" else nil, s.previousStart)
			local priv = s.inClassMethodBody == true and isPrivateFieldName(s.arena.symbols[idx])
			res = mkIdx(s, a, res, idx, ia, ib, if k == 58 then ":" else ".", priv)
			res = if k == 58
				then call(s, res, true, if s.kind == 60 and s:peek() == 60 then instantiation(s) else 0)
				else res
		elseif k == 91 then
			local bs: number = s.start
			advance(s)
			local idx, b: number = expression(s), s.finish
			expectClose(s, 93, 91, bs)
			res = addNode(s, { kind = K.AstExprIndexExpr, start = a, finish = b, expr = res, index = idx })
		elseif k == 40 or k == 123 or k == T.QuotedString or k == T.RawString then
			if k == 40 and not asStat and not sameLine(s, s.finishes[res], s.start) then
				s:report(s.start, s.finish, AMBIG_CALL)
				break
			end
			res = call(s, res, false)
		elseif k == 60 and s:peek() == 60 then
			local ts = instantiation(s)
			local n = { kind = K_In, start = a, finish = s.previousFinish, expr = res, typeArguments = ts }
			res = addNode(s, n)
		else
			break
		end
		chain += 1
		bumpDepth(s, "expression")
	end
	s.depth -= chain
	return res
end
function primary(s: any, asStat: boolean?): number
	local a: number, res: number = s.start, 0
	if s.kind == 40 then
		advance(s)
		local inn, b: number, hint, es: number = expression(s), s.finish, s.kind == 61, s.start
		b = if expectClose(s, 41, 40, a) then b else s.previousFinish
		local lastD = s.diagnostics[#s.diagnostics]
		if hint and lastD and lastD.start == es then
			lastD.message ..= "; did you mean to use '{' when defining a table?"
		end
		res = addNode(s, { kind = K.AstExprGroup, start = a, finish = b, expr = inn })
	else
		res = nameExpr(s)
	end
	local k0: number = s.kind
	return if k0 < 320 and readu8(PRIMARY_SUFFIX, k0) == 0 then res else primarySuffix(s, a, res, asStat)
end
function tableConstructor(s: any): number
	local a: number, base: number = s.start, s.listTop
	advance(s)
	while s.kind ~= 125 and s.kind ~= TOK_Eof do
		local before: number, key: number, val: number, ik: string = s.start, 0, 0, "List"
		if s.kind == 91 then
			advance(s)
			key = expression(s)
			expectClose(s, 93, 91, before)
			expect(s, 61, "table field")
			val, ik = expression(s), "General"
		elseif s.kind == TOK_Name and s:peek() == 61 then
			local sym, kn, ns, nf = s.symbol, s.value, s.start, s.finish
			advance(s)
			advance(s)
			key, val, ik = addNode(s, { kind = K_Str, start = ns, finish = nf, value = kn }), expression(s), "Record"
			if s.kinds[val] == K_Fn then
				s.nodes[val].debugname = sym
			end
		else
			val = expression(s)
		end
		pushList(s, { kind = ik, key = key, value = val })
		if s:consume(44) or s:consume(59) then
			continue
		elseif (s.kind == TOK_Name or s.kind == 91) and s.start ~= before then
			s:report(s.start, s.finish, "Expected ',' after table constructor element")
		else
			break
		end
	end
	local items, b: number = commitList(s, base), s.finish
	b = if expectClose(s, 125, 123, a) then b else s.previousFinish
	return addNode(s, { kind = K.AstExprTable, start = a, finish = b, items = items })
end
local function interpString(s: any): number
	local a, strBase, exprBase, segS, b = s.start, s.auxTop, s.listTop, s.start, s.finish
	local function fail(ea: number, eb: number, m: string): number
		s.auxTop, s.listTop = strBase, exprBase
		return exprError(s, ea, eb, m)
	end
	while true do
		local tok = s.kind
		segS, b = s.start, s.finish
		if s.value == nil then
			advance(s)
			return fail(a, b, "Interpolated string literal contains malformed escape sequence")
		end
		s:pushAux(s.value)
		advance(s)
		if tok == T.InterpStringEnd or tok == T.InterpStringSimple then
			break
		elseif s.kind == T.InterpStringMid or s.kind == T.InterpStringEnd or s.kind == T.BrokenString then
			local m = if s.kind == T.BrokenString
				then "Malformed interpolated string; did you forget to add a '`'?"
				else "Malformed interpolated string, expected expression inside '{}'"
			advance(s)
			pushList(s, exprError(s, segS, b, m))
			break
		end
		pushList(s, expression(s))
		if s.kind == T.BrokenInterpDoubleBrace then
			advance(s)
			return fail(segS, b, "Double braces are not permitted within interpolated strings; did you mean '\\{'?")
		elseif s.kind == T.BrokenString or s.kind == TOK_Eof then
			s:consume(T.BrokenString)
			b = s.previousFinish
			local br = s.lexer.braces[#s.lexer.braces]
			if br ~= false then
				local m = `Malformed interpolated string; did you forget to add a '{if br == true then "}" else "`"}'?`
				s:report(s.previousStart, b, m)
			end
			break
		elseif s.kind ~= T.InterpStringBegin and s.kind ~= T.InterpStringMid and s.kind ~= T.InterpStringEnd then
			return fail(segS, b, "Malformed interpolated string, got " .. s:tokenName())
		end
	end
	local st, ex = s:commitAux(strBase), commitList(s, exprBase)
	return addNode(s, { kind = K.AstExprInterpString, start = a, finish = b, strings = st, expressions = ex })
end
local function condBind(s: any, kw: string): (boolean, number, number, number, number, boolean)
	if s.kind == T_Loc or (s.kind == TOK_Name and s.value == "const" and s:peek() == TOK_Name) then
		local ic = s.kind == TOK_Name
		advance(s)
		local bn, bs, bf, ba = binding(s)
		if s.kind == 44 then
			local m = `Expected '=' after variable name in '{kw} local', got ','; only a single binding is allowed`
			s:report(s.start, s.finish, m)
		end
		expect(s, 61, kw .. " local declaration")
		return true, bn, bs, bf, ba, ic
	end
	return false, 0, 0, 0, 0, false
end
function parseIf(s: any, isExpr: boolean): number
	local a: number, hb, bn, bs, bf, ba, bc = s.start, false, 0, 0, 0, 0, false
	advance(s)
	if s.hasIfLocal then
		hb, bn, bs, bf, ba, bc = condBind(s, "if")
	end
	local cond, cS: number, cK: number = expression(s), s.start, s.kind
	local hasThen, mark: number =
		expect(s, T.ReservedThen, if isExpr then "if then else expression" else "if statement"), s.localTop
	local cl = if hb then bindLocal(s, bn, bs, bf, ba, bc) else 0
	local tb = if isExpr then expression(s) else block(s, true)
	restoreScope(s, mark)
	if isExpr then
		local hasElse, fe = s.kind == T_Else or s.kind == T.ReservedElseif, 0
		if s.kind == T.ReservedElseif then
			bumpDepth(s, "expression")
			fe, s.depth = parseIf(s, true), s.depth - 1
		else
			expect(s, T_Else, "if then else expression")
			fe = expression(s)
		end
		local n: any = { kind = K.AstExprIfElse, start = a, finish = s.finishes[fe], condition = cond, trueExpr = tb }
		n.falseExpr, n.hasThen, n.hasElse, n.conditionLocal, n.conditionIsConst = fe, hasThen, hasElse, cl, hb and bc
		return addNode(s, n)
	end
	local eb, b: number = 0, s.finish
	if s.kind == T.ReservedElseif then
		s.nodes[tb].hasEnd = true
		bumpDepth(s, "elseif")
		eb, s.depth = parseIf(s, false), s.depth - 1
		b = s.finishes[eb]
	else
		if s.kind == T_Else then
			s.nodes[tb].hasEnd, cK, cS = true, T_Else, s.start
			advance(s)
			eb = block(s, true)
		end
		b = s.finish
		s.nodes[if eb ~= 0 then eb else tb].hasEnd = expectClose(s, T_End, cK, cS, false, true)
	end
	return addNode(s, {
		kind = K.AstStatIf,
		start = a,
		finish = b,
		condition = cond,
		thenbody = tb,
		elsebody = eb,
		hasThen = hasThen,
		conditionLocal = cl,
		conditionIsConst = hb and bc,
	})
end
function simple(s: any): number
	local k: number, a: number, b: number = s.kind, s.start, s.finish
	if k == TOK_Number then
		local v, pr = s.value, if s.lexer.hasExtra then s.lexer.numberParseResult else nil
		advance(s)
		pr = if pr ~= "Ok" then pr else nil
		return if v == nil
			then exprError(s, a, b, "Malformed number")
			else addNode(s, { kind = K_Num, start = a, finish = b, value = v, parseResult = pr })
	elseif k == T.QuotedString or k == T.RawString or k == T.InterpStringSimple then
		return stringExpr(s)
	elseif k == 123 then
		return tableConstructor(s)
	elseif k == T.ReservedTrue or k == T.ReservedFalse or k == T.ReservedNil then
		advance(s)
		local n: any = if k == T.ReservedNil
			then { kind = K.AstExprConstantNil, start = a, finish = b }
			else { kind = K.AstExprConstantBool, start = a, finish = b, value = k == T.ReservedTrue }
		return addNode(s, n)
	elseif k == T_Fn then
		advance(s)
		return (functionBody(s, a, false))
	elseif k == T.ReservedIf then
		return parseIf(s, true)
	elseif k == T.InterpStringBegin then
		return interpString(s)
	elseif k == TOK_Dot3 then
		advance(s)
		return if s.vararg
			then addNode(s, { kind = K.AstExprVarargs, start = a, finish = b })
			else exprError(s, a, b, "Cannot use '...' outside of a vararg function")
	elseif k == T.Attribute or k == T.AttributeOpen then
		local attrs = attributes(s)
		if s.kind ~= T_Fn then
			local m = `Expected 'function' declaration after attribute, but got {s:tokenName()} instead`
			return exprError(s, a, b, m)
		end
		advance(s)
		return (functionBody(s, a, false, attrs))
	elseif k == T.BrokenString or k == T.BrokenInterpDoubleBrace then
		advance(s)
		local m = if k == T.BrokenString
			then "Malformed string; did you forget to finish it?"
			else "Double braces are not permitted within interpolated strings; did you mean '\\{'?"
		return exprError(s, a, b, m)
	end
	return primary(s, false)
end
function expression(s: any, limit: number?): number
	bumpDepth(s, "expression")
	local a: number, tok0: number, res: number = s.start, s.kind, 0
	if tok0 == 45 or tok0 == 35 or tok0 == T.ReservedNot or tok0 == 33 then
		local op = if tok0 == 45 then "Minus" elseif tok0 == 35 then "Len" else "Not"
		if tok0 == 33 then
			s:report(a, s.finish, "Unexpected '!'; did you mean 'not'?")
		end
		advance(s)
		local inn = expression(s, 8)
		res = addNode(s, { kind = K.AstExprUnary, start = a, finish = s.finishes[inn], op = op, expr = inn })
	else
		if tok0 == TOK_Name then
			local sym: number, b: number = s.symbol, s.finish
			advance(s)
			res = identExpr(s, sym, a, b)
			local nk: number = s.kind
			res = if nk < 320 and readu8(PRIMARY_SUFFIX, nk) ~= 0 then primarySuffix(s, a, res, false) else res
		elseif tok0 == TOK_Number and not s.lexer.hasExtra then
			local b: number, v = s.finish, s.value
			advance(s)
			res = addNode(s, { kind = K_Num, start = a, finish = b, value = v })
		else
			res = simple(s)
		end
		if s.kind == TOK_DoubleColon then
			advance(s)
			local ann = s.parseType(s)
			res = addNode(s, { kind = K_Cast, start = a, finish = s.finishes[ann], expr = res, annotation = ann })
		end
	end
	local mp: number, chain = limit or 0, 0
	while true do
		local tok: number = s.kind
		local lp: number = if tok < 320 then readu8(BINARY_LEFT, tok) else 0
		local rp: number, op: string
		if lp > mp then
			rp, op = readu8(BINARY_RIGHT, tok), BINARY_OP[tok]
		elseif CONFUSABLE[tok] then
			local cfg = CONFUSABLE[tok]
			if s:peek() ~= cfg[1] or s.finish ~= s.lexer.cache.start or cfg[2] <= mp then
				break
			end
			local ss = s.start
			advance(s)
			s:report(ss, s.finish, cfg[4])
			rp, op = cfg[2], cfg[3]
		else
			break
		end
		advance(s)
		local rhs = expression(s, rp)
		res = addNode(s, { kind = K_Binary, start = a, finish = s.finishes[rhs], op = op, left = res, right = rhs })
		chain += 1
		bumpDepth(s, "expression")
	end
	s.depth -= chain + 1
	return res
end
local function atClassKw(s: any): boolean
	if s.kind ~= TOK_Name or (s.value ~= "class" and s.value ~= "open") then
		return false
	end
	local pk, pv = s:peek()
	return pk == TOK_Name and (s.value == "class" or pv == "class")
end
function functionBody(s: any, a: number, isM: boolean?, at: number?, dbg: number?, kwF: number?): (number, number)
	local lSym, lS, lF, lC, kwS: number = s.fnSym, s.fnS, s.fnF, s.fnC, a
	s.fnSym, a = nil, if at and at ~= 0 then s.starts[s.arena:listAt(at, 1)] else a
	local g, gp = 0, 0
	if s.kind == 60 then
		g, gp = s.parseGenerics(s, false)
	end
	local argS: number, argK: number = s.start, s.kind
	expect(s, 40, "function")
	s:recoveryPush(41)
	local bindBase: number, vararg, vAnn, vLoc = s.listTop, false, 0, ZERO_LOC
	if s.kind ~= 41 then
		repeat
			if s.kind == TOK_Dot3 then
				vararg, vLoc = true, { start = s.start, finish = s.finish }
				advance(s)
				vAnn = if s:consume(58) then s.parseTypePack(s, true) else 0
				break
			end
			pushBind4(s, binding(s))
		until not s:consume(44)
	end
	local bindTop: number = s.listTop
	expectClose(s, 41, argK, argS, true)
	s.recoveryTop -= 1
	local retAnn = 0
	if s.kind == 58 or s.kind == T.SkinnyArrow then
		if s.kind == T.SkinnyArrow then
			s:report(s.start, s.finish, "Function return type annotations are written after ':' instead of '->'")
		end
		advance(s)
		retAnn = s.parseTypePack(s)
		if s.kind == 44 then
			local m = "Expected a statement, got ','; did you forget to wrap the list of return types in parentheses?"
			s:report(s.start, s.finish, m)
			advance(s)
		end
	end
	local fnLoc = if lSym then bindLocal(s, lSym, lS, lF, 0, lC) else 0
	local mark: number, oldD: number, oldL: number, oldV = s.localTop, s.functionDepth, s.loopDepth, s.vararg
	s.functionDepth, s.loopDepth, s.vararg = oldD + 1, 0, vararg
	local sb = if isM then bindLocal(s, s:symbolFor("self"), a, kwF or a, 0) else 0
	local args, body = commitBindings(s, bindBase, bindTop, false), block(s, true)
	restoreScope(s, mark)
	s.functionDepth, s.loopDepth, s.vararg = oldD, oldL, oldV
	local b: number = s.finish
	s.nodes[body].hasEnd = expectClose(s, T_End, T_Fn, kwS, false, true)
	return addNode(s, {
		kind = K_Fn,
		start = a,
		finish = b,
		args = args,
		body = body,
		self = sb,
		vararg = vararg,
		generics = g,
		genericPacks = gp,
		attributes = at or 0,
		varargLocation = vLoc,
		varargAnnotation = vAnn,
		functionDepth = oldD + 1,
		debugname = dbg or 0,
		returnAnnotation = retAnn,
	}),
		fnLoc
end
local function functionStatement(s: any, start: number?, attrs: number?): number
	local a, fnS, fnF = start or s.start, s.start, s.finish
	advance(s)
	local nm: number = nameExpr(s, "function name")
	local nn = s.nodes[nm]
	local dbg, method, oldD = nn.name or (if nn["local"] then s.bindings[nn["local"]].name else 0), false, s.depth
	while s.kind == 46 or s.kind == 58 do
		local isC, opPos = s.kind == 58, s.start
		advance(s)
		local idx, ia, ib = expectName(s, if isC then "method name" else "field name")
		dbg = idx
		nm = mkIdx(s, s.starts[nm], nm, idx, ia, ib, if isC then ":" else ".", nil, opPos)
		if isC then
			method = true
			break
		end
		bumpDepth(s, "function name")
	end
	s.depth = oldD
	nm = lvalue(s, nm)
	s:recoveryPush(T_End)
	local kwF = if attrs and attrs ~= 0 then s.finishes[s.arena:listAt(attrs, 1)] else fnF
	local func = functionBody(s, fnS, method, attrs, dbg, kwF)
	s.recoveryTop -= 1
	return addNode(s, { kind = K.AstStatFunction, start = a, finish = s.finishes[func], name = nm, func = func })
end
local function moreBinds(s: any, n1: number, s1: number, f1: number, a1: number): (boolean, number, number, number)
	if s.kind ~= 44 then
		return false, 0, 0, 1
	end
	local base: number = s.listTop
	pushBind4(s, n1, s1, f1, a1)
	while s:consume(44) do
		pushBind4(s, binding(s))
	end
	return true, base, s.listTop, (s.listTop - base) / 4
end
local function localStatement(s: any, start: number?, attrs: number?, isConst: boolean?, kwStart: number?): number
	local a: number, pc = start or s.start, s.parseClass
	if not isConst and s.kind == T_Loc then
		advance(s)
	end
	if s.hasClasses and pc and atClassKw(s) then
		local isOpen = s.value == "open"
		advance(s)
		if attrs and attrs ~= 0 then
			local fa = s.nodes[s.arena:listAt(attrs, 1)]
			s:report(fa.start, fa.finish, "Attributes are not supported on class declarations")
		end
		return classStat(s, a, if isConst then "Const" else "Local", isOpen)
	end
	if s.kind == T_Fn then
		local fnS: number = s.start
		advance(s)
		fnS = if sameLine(s, a, fnS) then a else fnS
		local nm, na, nb = expectName(s, "variable name")
		s:recoveryPush(T_End)
		local ic, kw = isConst == true, if isConst then kwStart else nil
		s.fnSym, s.fnS, s.fnF, s.fnC = nm, na, nb, ic
		local f, lid = functionBody(s, fnS, false, attrs, nm)
		s.recoveryTop -= 1
		local b = s.finishes[f]
		local n = { kind = K_LocFn, start = a, finish = b, name = lid, func = f, isConst = ic, constKeywordBegin = kw }
		return addNode(s, n)
	elseif attrs and attrs ~= 0 then
		local m = `Expected 'function' after local declaration with attribute, but got {s:tokenName()} instead`
		return statError(s, s.start, s.finish, m)
	end
	local cf = isConst == true
	s:recoveryPush(61)
	local n1, s1, f1, a1 = binding(s)
	local multi, bb, bt, varCnt = moreBinds(s, n1, s1, f1, a1)
	s.recoveryTop -= 1
	local vl, vCnt, lastV = 0, 0, 0
	if s.kind == 61 then
		advance(s)
		vl, vCnt, lastV = exprList(s)
	end
	local vs = if multi then commitBindings(s, bb, bt, cf) else aList1(s.arena, bindLocal(s, n1, s1, f1, a1, cf))
	local b: number = if vCnt > 0 then s.finishes[lastV] else s.previousFinish
	if cf and vCnt ~= varCnt and (lastV == 0 or (s.kinds[lastV] ~= K_Call and s.kinds[lastV] ~= K.AstExprVarargs)) then
		s:report(a, b, "Missing initializer in const declaration")
	end
	local n = { kind = K_Loc, start = a, finish = b, vars = vs, values = vl, isConst = cf, isExported = false }
	return addNode(s, n)
end
local function markExport(s: any, bid: number)
	local b, exp = s.bindings[bid], s.exportBindings
	b.isExported = true
	if exp[b.name] then
		s:report(b.start, b.finish, `Duplicate exported identifier '{s.arena.symbols[b.name]}'`)
	end
	exp[b.name] = true
end
function classStat(s: any, a: number, mod: string, isOpen: boolean, es: number?, ef: number?, ee: number?): number
	if isOpen then
		if not s:isName("class") then
			local m = "Incomplete statement: expected a class definition after 'open'"
			return statError(s, es or a, ef or s.finish, m, if ee then { ee } else nil)
		end
		advance(s)
	end
	local cls = s.parseClass(s, a, mod, isOpen)
	if mod == "Export" and s.kinds[cls] == K.AstStatClass then
		markExport(s, s.nodes[cls].localName)
	end
	return cls
end
local function checkExportTop(s: any, a: number, ef: number)
	if s.functionDepth ~= 0 or s.blockDepth ~= 1 then
		s:report(a, ef, "'export' may only be applied to top-level statements")
	end
	if s.moduleReturn then
		s:report(a, ef, "Exporting values is not compatible with top-level return (export/return conflict)")
	end
end
function exportValue(s: any, a: number, attrs: number?): number
	local ef, hc = if attrs and attrs ~= 0 then s.finishes[s.arena:listAt(attrs, 1)] else a + 6, s.hasClasses
	checkExportTop(s, a, ef)
	local msg = "'export' must be followed by an identifier"
		.. if hc then ", 'function', or a class declaration" else " or 'function'"
	if attrs and attrs ~= 0 and s.kind ~= T_Fn then
		local m = `Expected 'function' after export declaration with attribute, but got {s:tokenName()} instead`
		s:report(s.start, s.finish, m)
	end
	local res: number
	if s.kind == T_Fn then
		res = localStatement(s, a, attrs, true)
	elseif s.kind == T_Loc or s:isName("const") then
		local isC = s.kind ~= T_Loc
		advance(s)
		if s.kind == T_Fn or (hc and if isC then atClassKw(s) else s:isName("class")) then
			local hint = if isC then (if hc then "; try removing 'const'" else "") else "; try removing 'local'"
			s:report(a, ef, msg .. hint)
			return localStatement(s, a, nil, true)
		end
		res = localStatement(s, a, nil, isC)
	elseif hc and s.parseClass and atClassKw(s) then
		local isOpen = s.value == "open"
		advance(s)
		return classStat(s, a, "Export", isOpen, a, ef)
	else
		return statError(s, a, s.finish, msg)
	end
	local r = s.nodes[res]
	if r.kind == K_Loc then
		r.isExported = true
		for i = 1, s.arena:listCount(r.vars) do
			markExport(s, s.arena:listAt(r.vars, i))
		end
	elseif r.kind == K_LocFn then
		markExport(s, r.name)
	end
	return res
end
local function loopControl(s: any, isCont: boolean, a: number, b: number): number
	local ctrl = addNode(s, { kind = if isCont then K.AstStatContinue else K.AstStatBreak, start = a, finish = b })
	if s.loopDepth ~= 0 then
		return ctrl
	end
	local m = (if isCont then "continue" else "break") .. " statement must be inside a loop"
	return statError(s, a, b, m, nil, { ctrl })
end
local function loopBodyEnd(s: any, doS: number, doK: number, mark: number): (number, number)
	local body = block(s, true)
	s.loopDepth -= 1
	restoreScope(s, mark)
	local b = s.finish
	s.nodes[body].hasEnd = expectClose(s, T_End, doK, doS, false, true)
	return body, b
end
local function forStatement(s: any): number
	local a = s.start
	advance(s)
	local n1, s1, f1, a1 = binding(s)
	if s.kind == 61 then
		advance(s)
		local fr = expression(s)
		expect(s, 44, "index range")
		local to = expression(s)
		local st, doS, doK = if s:consume(44) then expression(s) else 0, s.start, s.kind
		local hd, mark = expect(s, T.ReservedDo, "for loop"), s.localTop
		s.loopDepth += 1
		local v = bindLocal(s, n1, s1, f1, a1, false)
		local bd, b = loopBodyEnd(s, doS, doK, mark)
		local n = { kind = K_For, start = a, finish = b, var = v, from = fr, to = to, step = st, body = bd, hasDo = hd }
		return addNode(s, n)
	end
	local multi, bb, bt = moreBinds(s, n1, s1, f1, a1)
	local hi, vl, doS, doK = expect(s, T.ReservedIn, "for loop"), exprList(s), s.start, s.kind
	local hd, mark = expect(s, T.ReservedDo, "for loop"), s.localTop
	s.loopDepth += 1
	local vs = if multi then commitBindings(s, bb, bt, false) else aList1(s.arena, bindLocal(s, n1, s1, f1, a1, false))
	local bd, b = loopBodyEnd(s, doS, doK, mark)
	local n = { kind = K_ForIn, start = a, finish = b, vars = vs, values = vl, body = bd, hasIn = hi, hasDo = hd }
	return addNode(s, n)
end
local function isConstExpr(s: any, id: number): boolean
	local n = s.nodes[id]
	local k = n.kind
	if k == K.AstExprTable then
		for i = 1, s.arena:listCount(n.items) do
			local it = s.arena:listAt(n.items, i)
			if it.kind == "General" or (it.key ~= 0 and not isConstExpr(s, it.key)) or not isConstExpr(s, it.value) then
				return false
			end
		end
		return true
	end
	return k == K.AstExprConstantNil or k == K.AstExprConstantBool or k == K_Num or k == K_Str
end
local function checkDep(s: any, a: number, nf: number, al: number, aCnt: number)
	local fa = s.nodes[s.arena:listAt(al, 1)]
	if aCnt > 1 or fa.kind ~= K.AstExprTable then
		local m = if aCnt > 1
			then "@deprecated can be parametrized only by 1 argument"
			else "Unknown argument type for @deprecated"
		s:report(if aCnt > 1 then a else fa.start, if aCnt > 1 then nf else fa.finish, m)
		return
	end
	for i = 1, s.arena:listCount(fa.items) do
		local it = s.arena:listAt(fa.items, i)
		local iv, ik = s.nodes[it.value], if it.key ~= 0 then s.nodes[it.key] else nil
		if it.kind ~= "Record" or not ik then
			local m = "Only constants keys 'use' and 'reason' are allowed for @deprecated attribute"
			s:report(iv.start, iv.finish, m)
		elseif ik.value ~= "use" and ik.value ~= "reason" then
			local m =
				`Unknown argument '{ik.value}' for @deprecated. Only string constants for 'use' and 'reason' are allowed`
			s:report(ik.start, ik.finish, m)
		elseif iv.kind ~= K_Str then
			s:report(iv.start, iv.finish, `Only constant string allowed as value for '{ik.value}'`)
		end
	end
end
function attributes(s: any): number
	local entries: { number }, seen: { [string]: boolean } = {}, {}
	local function addAttr(a: number, b: number, sym: number, al: number, nf: number, aS: number?)
		local nm, aCnt = s.arena.symbols[sym] or "", if al ~= 0 then s.arena:listCount(al) else 0
		local at = if nm == "noinline" and s.profile.LuauNoInline then "NoInline" else ATTR_TYPES[nm]
		for i = 1, aCnt do
			local arg = s.arena:listAt(al, i)
			if not isConstExpr(s, arg) then
				s:report(aS or s.starts[arg], b, "Only literals can be passed as arguments for attributes")
			end
		end
		if not at then
			s:report(a, nf, if nm == "" then "Attribute name is missing" else `Invalid attribute '@{nm}'`)
		elseif seen[at] then
			s:report(a, nf, `Cannot duplicate attribute '@{nm}'`)
		else
			seen[at] = true
		end
		if at == "Deprecated" and aCnt > 0 then
			checkDep(s, a, nf, al, aCnt)
		end
		local n = { kind = K.AstAttr, start = a, finish = b, type = at or "Unknown", name = sym, args = al }
		entries[#entries + 1] = addNode(s, n)
	end
	while s.kind == T.Attribute or s.kind == T.AttributeOpen do
		if s.kind == T.Attribute then
			local a, b, sym = s.start, s.finish, s.symbol
			advance(s)
			addAttr(a, b, sym, 0, b)
		else
			local st = s.start
			advance(s)
			if s.kind == 93 then
				s:report(st, s.finish, "Attribute list cannot be empty")
				local es = s:symbolFor("%error-id%")
				local n = { kind = K.AstAttr, start = st, finish = s.finish, type = "Unknown", name = es, args = 0 }
				entries[#entries + 1] = addNode(s, n)
			else
				repeat
					local sym, a, b = expectName(s, "attribute name")
					local nf, ps, aS, al = b, s.start, if s.kind == 40 or s.kind == 123 then s.finish else s.start, 0
					if s.kind == 40 then
						advance(s)
						al, b = if s.kind ~= 41 then exprList(s) else 0, s.finish
						expectClose(s, 41, 40, ps)
					elseif s.kind == 123 or s.kind == T.RawString or s.kind == T.QuotedString then
						local arg = if s.kind == 123 then tableConstructor(s) else stringExpr(s)
						al, b = aList1(s.arena, arg), s.finishes[arg]
					end
					addAttr(a, b, sym, al, nf, aS)
				until not s:consume(44)
			end
			expectClose(s, 93, T.AttributeOpen, st)
		end
	end
	return aList(s.arena, entries)
end
local function attributedStatement(s: any, a: number): number
	local attrs = attributes(s)
	a = if attrs ~= 0 then s.starts[s.arena:listAt(attrs, 1)] else a
	if s.kind == T_Fn then
		return functionStatement(s, a, attrs)
	elseif s.kind == T_Loc then
		return localStatement(s, a, attrs, false)
	elseif s:isName("const") then
		advance(s)
		return localStatement(s, a, attrs, true, s.previousStart)
	elseif s.hasExportValue and s:isName("export") then
		advance(s)
		return exportValue(s, a, attrs)
	elseif s.options.allowDeclarationSyntax and s:isName("declare") then
		advance(s)
		if s.kind == T_Fn then
			return s.parseDeclaration(s, s.previousStart, attrs)
		end
		local m = `Expected a function type declaration after attribute, but got {s:tokenName()} instead`
		return statError(s, s.start, s.finish, m)
	end
	local m =
		`Expected 'function', 'local function', 'const function', 'declare function' or a function type declaration after attribute, but got {s:tokenName()} instead`
	return statError(s, s.start, s.finish, m)
end
local function identStatement(s: any, a: number, ident: string, rn: any, resId: number): number?
	if ident == "type" then
		return s.parseTypeStatement(s, a, false)
	elseif ident == "export" then
		local isCls = s.hasClasses and (s:isName("class") or s:isName("open"))
		if s.hasExportValue and (s.kind == T_Loc or s:isName("const") or s.kind == T_Fn or isCls) then
			return exportValue(s, a)
		elseif s:isName("type") then
			advance(s)
			return s.parseTypeStatement(s, a, true)
		elseif isCls and s.parseClass then
			checkExportTop(s, a, a + 6)
			local isOpen = s.value == "open"
			advance(s)
			return classStat(s, a, "Export", isOpen, rn.start, rn.finish, resId)
		end
	elseif ident == "continue" then
		return loopControl(s, true, a, rn.finish)
	elseif ident == "const" then
		return localStatement(s, a, nil, true, a)
	elseif ident == "declare" and s.options.allowDeclarationSyntax then
		return s.parseDeclaration(s, a, 0)
	elseif (ident == "class" or ident == "open") and s.hasClasses and s.parseClass then
		return classStat(s, a, "None", ident == "open", rn.start, rn.finish, resId)
	end
	return nil
end
function statement(s: any): number
	local k: number, a: number = s.kind, s.start
	if k ~= TOK_Name then
		if k == T_Loc then
			return localStatement(s)
		elseif k == T.ReservedIf then
			return parseIf(s, false)
		elseif k == T.ReservedReturn then
			advance(s)
			local b: number, listId, fk: number = s.previousFinish, 0, s.kind
			if fk ~= 0 and fk ~= 59 and not (fk >= T_Else and (fk <= T_End or fk == T.ReservedUntil)) then
				local el, _, lastE = exprList(s)
				listId, b = el, s.finishes[lastE]
			end
			if s.hasExportValue and s.functionDepth == 0 then
				if s.exportBindings and next(s.exportBindings) ~= nil then
					s:report(a, b, "Exporting values is not compatible with top-level return (export/return conflict)")
				end
				s.moduleReturn = true
			end
			return addNode(s, { kind = K.AstStatReturn, start = a, finish = b, list = listId })
		elseif k == T.ReservedFor then
			return forStatement(s)
		elseif k == T.ReservedWhile then
			local hb, bn, bs, bf, ba, bc = false, 0, 0, 0, 0, false
			advance(s)
			if s.hasWhileLocal then
				hb, bn, bs, bf, ba, bc = condBind(s, "while")
			end
			local c, doS, doK = expression(s), s.start, s.kind
			local hd, mark = expect(s, T.ReservedDo, "while loop"), s.localTop
			local cl = if hb then bindLocal(s, bn, bs, bf, ba, bc) else 0
			s.loopDepth += 1
			local bd, b = loopBodyEnd(s, doS, doK, mark)
			local n: any = { kind = K.AstStatWhile, start = a, finish = b, condition = c, body = bd, hasDo = hd }
			n.conditionLocal, n.conditionIsConst = if hb then cl else nil, if hb then bc else nil
			return addNode(s, n)
		elseif k == T_Fn then
			return functionStatement(s)
		elseif k == T.ReservedDo then
			advance(s)
			local body = block(s, true)
			local bn, ok = s.nodes[body], expectClose(s, T_End, T.ReservedDo, a, false, true)
			local fin = if ok then s.previousFinish else bn.finish
			bn.start, s.starts[body], bn.finish, s.finishes[body], bn.hasEnd = a, a, fin, fin, ok
			return body
		elseif k == T.ReservedRepeat then
			local mark = s.localTop
			advance(s)
			s.loopDepth += 1
			local body = block(s, false)
			s.loopDepth -= 1
			s.nodes[body].hasEnd = expectClose(s, T.ReservedUntil, T.ReservedRepeat, a, false, true)
			local cond = expression(s)
			restoreScope(s, mark)
			local n = { kind = K.AstStatRepeat, start = a, finish = s.finishes[cond], condition = cond, body = body }
			return addNode(s, n)
		elseif k == T.ReservedBreak then
			advance(s)
			return loopControl(s, false, a, s.previousFinish)
		elseif k == T.Attribute or k == T.AttributeOpen then
			return attributedStatement(s, a)
		end
	end
	local res = primary(s, true)
	local rn = s.nodes[res]
	local rk: number = rn.kind
	if rk == K_Call then
		return addNode(s, { kind = K.AstStatExpr, start = a, finish = rn.finish, expr = res })
	elseif s.kind == 61 or s.kind == 44 then
		local vars: number
		if s.kind == 61 then
			advance(s)
			vars = aList1(s.arena, lvalue(s, res))
		else
			local vb: number = s.listTop
			pushList(s, lvalue(s, res))
			while s:consume(44) do
				pushList(s, lvalue(s, primary(s, true)))
			end
			vars = commitList(s, vb)
			expect(s, 61, "assignment")
		end
		local vals, _, lastV = exprList(s)
		return addNode(s, { kind = K.AstStatAssign, start = a, finish = s.finishes[lastV], vars = vars, values = vals })
	elseif COMPOUND[s.kind] then
		local op = COMPOUND[s.kind]
		advance(s)
		local var, val = lvalue(s, res), expression(s)
		local n = { kind = K_CA, start = a, finish = s.finishes[val], op = op, var = var, value = val }
		return addNode(s, n)
	end
	local sym = if rk == K_Glb then rn.name elseif rk == K_LocE then s.bindings[rn["local"]].name else 0
	local st = if sym ~= 0 then identStatement(s, a, s.arena.symbols[sym], rn, res) else nil
	if st then
		return st
	end
	if s.start == a then
		advance(s)
	end
	return statError(s, a, rn.finish, "Incomplete statement: expected assignment or a function call", { res })
end
function block(s: any, scoped: boolean?): number
	local sd: number, mark: number, a: number, base: number, oldD: number =
		s.blockDepth + 1, s.localTop, s.previousFinish, s.listTop, s.depth
	s.blockDepth = sd
	while true do
		local sk: number = s.kind
		if sk == 0 or (sk >= T_Else and (sk <= T_End or sk == T.ReservedUntil)) then
			break
		end
		local before: number = s.start
		bumpDepth(s, "block")
		local stat = statement(s)
		s.depth = oldD
		if s.kind == 59 then
			advance(s)
			s.nodes[stat].finish, s.finishes[stat] = s.previousFinish, s.previousFinish
		end
		pushList(s, stat)
		local k: number = s.kinds[stat]
		if k == K.AstStatReturn or k == K.AstStatBreak or k == K.AstStatContinue then
			break
		elseif s.start == before and s.kind == TOK_Eof then
			break
		elseif s.start == before then
			advance(s)
		end
	end
	local bd = commitList(s, base)
	if scoped then
		restoreScope(s, mark)
	end
	s.blockDepth -= 1
	local n = { kind = K.AstStatBlock, start = a, finish = s.start, body = bd, hasEnd = true, scopeDepth = sd }
	return addNode(s, n)
end
function Runtime.parseClassReference(s: any): number
	local a, res = s.start, nameExpr(s, "class reference expression")
	if s.kind == 46 then
		advance(s)
		local idx, ia, ib = indexName(s, "class reference expression", s.previousStart)
		local priv = s.inClassMethodBody == true and isPrivateFieldName(s.arena.symbols[idx])
		return mkIdx(s, a, res, idx, ia, ib, ".", priv)
	elseif s.kind == 91 then
		advance(s)
		local idx = expression(s)
		expect(s, 93, "class reference expression")
		return addNode(s, { kind = K.AstExprIndexExpr, start = a, finish = s.previousFinish, expr = res, index = idx })
	end
	return res
end
Runtime.expression, Runtime.functionBody, Runtime.attributes = expression, functionBody, attributes
Runtime.lvalue, Runtime.isPrivateFieldName, Runtime.parseChunk = lvalue, isPrivateFieldName, block
return table.freeze(Runtime)

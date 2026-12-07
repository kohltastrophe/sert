--!strict
--!optimize 2
--!native
-- Fresh translation of Luau 0.749 type/declaration grammar, modified for ID arenas. MIT.
local T, Arena, Lexer, State = require("./Token"), require("./Arena"), require("./Lexer"), require("./State")
local K, advance, addNode, peek, pushAux = Arena.Kinds, State.advance, State.node, Lexer.lookahead, State.pushAux
local expect, expectClose, expectName, commitAux = State.expect, State.expectClose, State.expectName, State.commitAux
local pushList, commitList, list1, T_Dot3, T_Name, T_Arrow =
	State.pushList, State.commitList, Arena.list1, T.Dot3, T.Name, T.SkinnyArrow
local K_Ref, K_Prop, K_Idx, K_Pack = K.AstTypeReference, K.AstTableProp, K.AstTableIndexer, K.AstTypePackExplicit
local TypeParser = {}
local parseType: any, parseSimple: any, parseTypePack: any, parseGenerics: any
local function enterType(s: any): number
	local d: number = s.depth + 1
	s.depth = d
	if d > s.recursionLimit then
		s:raiseRecursion("type annotation")
	end
	return d - 1
end
local function typeError(s: any, a: number, b: number, msg: string, tl: number?): number
	s.arena.hasTypeAnnotations = true
	local ix = s:report(a, b, msg)
	local n = { kind = K.AstTypeError, start = a, finish = b, types = tl or 0, isMissing = false, messageIndex = ix }
	return addNode(s, n)
end
local function isPackKind(k: number): boolean
	return k == K_Pack or k == K.AstTypePackVariadic or k == K.AstTypePackGeneric
end
local function mkRef(s: any, a: number, b: number, nm: number, nb: number, pr: number, hp: boolean, p: any?): number
	return addNode(s, {
		kind = K_Ref,
		start = a,
		finish = b,
		name = nm,
		prefix = if p then p[1] else 0,
		prefixLocal = if p then p[2] else 0,
		prefixStart = if p then p[3] else 0,
		prefixFinish = if p then p[4] else 0,
		nameStart = if p then p[5] else a,
		nameFinish = nb,
		parameters = pr,
		hasParameterList = hp,
	})
end
local function mkPack(s: any, a: number, b: number, tl: number, tail: number): number
	return addNode(s, { kind = K_Pack, start = a, finish = b, types = tl, tailType = tail })
end
local function isPack(s: any): boolean
	return s.kind == T_Dot3 or (s.kind == T_Name and peek(s.lexer) == T_Dot3)
end
local function genericPack(s: any): number
	local a: number = s.start
	if s.kind == T_Dot3 then
		advance(s)
		local inn = parseType(s)
		return addNode(s, { kind = K.AstTypePackVariadic, start = a, finish = s.finishes[inn], variadicType = inn })
	end
	local nm, b: number = expectName(s, "generic name"), s.finish
	expect(s, T_Dot3, "generic type pack annotation")
	return addNode(s, { kind = K.AstTypePackGeneric, start = a, finish = b, genericName = nm })
end
local function mkProp(s: any, a: number, b: number, nm: number, ty: number, ac: number, aS: number?): number
	return addNode(s, { kind = K_Prop, start = a, finish = b, name = nm, type = ty, access = ac, accessStart = aS })
end
local function mkIdx(s: any, a: number, b: number, k: number, v: number, ac: number, aS: number?): number
	local n = { kind = K_Idx, start = a, finish = b, indexType = k, resultType = v, access = ac, accessStart = aS }
	return addNode(s, n)
end
local function suffix(s: any, inner: number, a: number): number
	local oldD, base: number, union, inter, optC = enterType(s), s.listTop, false, false, 0
	if inner ~= 0 then
		pushList(s, inner)
	end
	local last, lim: number = inner, s.options.typeLengthLimit or 1000
	while true do
		local k: number = s.kind
		if k == 124 or k == 38 or k == 63 then
			local oa: number, ob: number = s.start, s.finish
			advance(s)
			if k == 63 then
				last, optC, union = addNode(s, { kind = K.AstTypeOptional, start = oa, finish = ob }), optC + 1, true
			else
				union, inter = union or k == 124, inter or k == 38
				last = parseSimple(s, false, false)
			end
			pushList(s, last)
		elseif k == T_Dot3 then
			s:report(s.start, s.finish, "Unexpected '...' after type annotation")
			advance(s)
		else
			break
		end
		if s.listTop - base > lim + optC then
			s.listTop, s.depth = base, oldD
			local m = "Exceeded allowed type length; simplify your type annotation to make the code compile"
			error({ parserSignal = "limit", start = a, finish = s.previousFinish, message = m }, 0)
		end
	end
	s.depth = oldD
	if s.listTop - base == 1 and not union and not inter then
		s.listTop = base
		return last
	end
	local b: number, tl = if s.listTop > base then s.finishes[last] else s.previousFinish, commitList(s, base)
	if union and inter then
		local m = "Mixing union and intersection types is not allowed; consider wrapping in parentheses."
		return typeError(s, a, b, m, tl)
	end
	local nk = if union then K.AstTypeUnion else K.AstTypeIntersection
	return addNode(s, { kind = nk, start = a, finish = b, types = tl })
end
local function functionType(s: any, allowPack: boolean, attrs: number?, asRetPack: boolean?): number
	local oldD, a: number, forced = enterType(s), s.start, s.kind == 60
	local g, gp = parseGenerics(s, false)
	local pS: number, pK: number = s.start, s.kind
	expect(s, 40, "function parameters")
	s:recoveryPush(T_Arrow)
	local lb: number, ab: number, hasN, tail = s.listTop, s.auxTop, false, 0
	while s.kind ~= 41 and s.kind ~= 0 do
		if isPack(s) then
			tail = genericPack(s)
			break
		end
		local nRec = 0
		if s.kind == T_Name and peek(s.lexer) == 58 then
			local nm: number, ns: number, nf: number = s.symbol, s.start, s.finish
			advance(s)
			nRec, hasN = addNode(s, { kind = K.AstArgumentName, start = ns, finish = nf, name = nm }), true
			expect(s, 58)
		end
		pushList(s, parseType(s))
		pushAux(s, nRec)
		if not s:consume(44) then
			break
		elseif s.kind == 41 then
			s:report(s.start, s.finish, "Expected type after ',' but got ')' instead")
			break
		end
	end
	local fin: number = s.finish
	expectClose(s, 41, pK, pS, true)
	s.recoveryTop -= 1
	local isFn, retP = forced or hasN or s.kind == T_Arrow or s.kind == 58, asRetPack and s.kind ~= T_Arrow and not hasN
	if retP or (not asRetPack and not isFn and (allowPack or (s.listTop - lb == 1 and tail == 0))) then
		s.auxTop, s.depth = ab, oldD
		if (retP and s.listTop - lb ~= 1) or (not retP and allowPack) then
			return mkPack(s, a, if retP then fin else a + 1, commitList(s, lb), tail)
		end
		local inn, flw = s.listScratch[lb + 1], s.kind == 124 or s.kind == 38 or s.kind == 63
		s.listTop = lb
		if not retP then
			return addNode(s, { kind = K.AstTypeGroup, start = pS, finish = fin, type = inn })
		elseif tail == 0 and (not s.profile.LuauSingleTypeOptionalPackReturnsAttributeParens or flw) then
			inn = addNode(s, { kind = K.AstTypeGroup, start = a, finish = fin, type = inn })
		end
		local ty = if flw or s.kind == T_Dot3 then suffix(s, inn, a) else inn
		return mkPack(s, a, fin, list1(s.arena, ty), tail)
	end
	local ar, nm = commitList(s, lb), if hasN then commitAux(s, ab) else 0
	s.auxTop = if hasN then s.auxTop else ab
	if s.kind == 58 then
		advance(s)
		local m = "Return types in function type annotations are written after '->' instead of ':'"
		s:report(s.previousStart, s.previousFinish, m)
	elseif s.kind ~= T_Arrow and g == 0 and gp == 0 and ar == 0 then
		s:report(a, s.previousFinish, "Expected '->' after '()' when parsing function type; did you mean 'nil'?")
		s.depth = oldD
		return mkRef(s, a, a + 1, s:symbolFor("nil"), a + 1, 0, false)
	else
		expect(s, T_Arrow, "function type")
	end
	local ret = parseTypePack(s)
	s.depth = oldD
	local fn = addNode(s, {
		kind = K.AstTypeFunction,
		start = a,
		finish = s.finishes[ret],
		attributes = attrs or 0,
		generics = g,
		genericPacks = gp,
		argTypes = ar,
		argTailType = tail,
		argNames = nm,
		returnTypes = ret,
	})
	return if asRetPack then mkPack(s, a, s.finishes[fn], list1(s.arena, fn), 0) else fn
end
local function parseIndexer(s: any, a: number, ac: number, aS: number?): number
	local k = parseType(s)
	expectClose(s, 93, 91, a)
	expect(s, 58, "table field")
	local v = parseType(s)
	return mkIdx(s, a, s.finishes[v], k, v, ac, aS)
end
local function tableType(s: any, decl: boolean): number
	local oldD, a: number, base: number, idx = enterType(s), s.start, s.listTop, 0
	advance(s)
	while s.kind ~= 125 and s.kind ~= 0 do
		local ac, aS = 3, nil
		if s.kind == T_Name and (s.value == "read" or s.value == "write") and peek(s.lexer) ~= 58 then
			ac, aS = if s.value == "read" then 1 else 2, s.start
			advance(s)
		end
		if s.kind == 91 then
			advance(s)
			local bs: number = s.previousStart
			if (s.kind == T.QuotedString or s.kind == T.RawString) and peek(s.lexer) == 93 then
				local val, bf = s.value, bs + 1
				advance(s)
				expectClose(s, 93, 91, bs)
				expect(s, 58, "table field")
				local ty = parseType(s)
				if type(val) ~= "string" or string.find(val, "\0", 1, true) then
					s:report(bs, bf, "String literal contains malformed escape sequence or \\0")
				else
					pushList(s, mkProp(s, bs, bf, s:symbolFor(val), ty, ac, aS))
				end
			else
				local item = parseIndexer(s, bs, ac, aS)
				if idx ~= 0 then
					s:report(bs, s.previousFinish, "Cannot have more than one table indexer")
				end
				idx = if idx == 0 then item else idx
			end
		elseif s.listTop == base and idx == 0 and not (s.kind == T_Name and peek(s.lexer) == 58) then
			local v = parseType(s)
			idx = mkIdx(s, s.starts[v], s.finishes[v], mkRef(s, a, a, s:symbolFor("number"), a, 0, false), v, ac, aS)
			break
		else
			local nm: number, pa: number, pb: number = expectName(s, "table field")
			if pb == pa then
				break
			end
			expect(s, 58, "table field")
			pushList(s, mkProp(s, pa, pb, nm, parseType(s, decl), ac, aS))
		end
		if s.kind == 44 or s.kind == 59 then
			advance(s)
		else
			break
		end
	end
	local pl, b: number = commitList(s, base), s.finish
	b = if expectClose(s, 125, 123, a, true) then b else s.previousFinish
	s.depth = oldD
	return addNode(s, { kind = K.AstTypeTable, start = a, finish = b, props = pl, indexer = idx })
end
function parseSimple(s: any, allowPack: boolean?, decl: boolean?): number
	local oldD, a: number, b: number, k: number, id: number = enterType(s), s.start, s.finish, s.kind, 0
	if k == T_Name then
		local nm: number, rawNm, na: number, nb: number, pInfo: any, fin: number? = s.symbol, s.value, a, b, nil, nil
		advance(s)
		if s.kind == 46 then
			local dot: number, pfx = s.start, nm
			advance(s)
			nm, na, nb = expectName(s, "field name")
			if na == nb and s.kind >= T.Reserved_BEGIN and s.kind < T.Reserved_END and s:sameLine(dot, s.start) then
				nm, nb = s:symbolFor(s.value), s.finish
				advance(s)
			end
			pInfo = { pfx, s.locals[pfx] or 0, a, b, na }
		elseif s.kind == T_Dot3 then
			s:report(s.start, s.finish, "Unexpected '...' after type name; type pack is not allowed in this context")
			fin = s.finish
			advance(s)
		elseif rawNm == "typeof" then
			local ok: number, os: number = s.kind, s.start
			expect(s, 40, "typeof type")
			local expr, finT: number = s.parseExpression(s), s.finish
			expectClose(s, 41, ok, os)
			s.depth = oldD
			return addNode(s, { kind = K.AstTypeTypeof, start = a, finish = finT, expr = expr })
		end
		local hasP = s.kind == 60
		local params = if hasP then TypeParser.parseTypeParams(s) else 0
		id = mkRef(s, a, if hasP then s.previousFinish else fin or nb, nm, nb, params, hasP, pInfo)
	elseif k == 123 then
		id = tableType(s, decl or false)
	elseif k == 40 or k == 60 then
		id = functionType(s, allowPack or false)
	elseif k == T.ReservedNil or k == T.ReservedTrue or k == T.ReservedFalse then
		advance(s)
		id = if k == T.ReservedNil
			then mkRef(s, a, b, s:symbolFor("nil"), b, 0, false)
			else addNode(s, { kind = K.AstTypeSingletonBool, start = a, finish = b, value = k == T.ReservedTrue })
	elseif k == T.QuotedString or k == T.RawString then
		local v = s.value
		advance(s)
		id = if v ~= nil
			then addNode(s, { kind = K.AstTypeSingletonString, start = a, finish = b, value = v })
			else typeError(s, a, b, "String literal contains malformed escape sequence")
	elseif k == T.Attribute or k == T.AttributeOpen then
		id = if decl
			then functionType(s, allowPack or false, s.parseAttributes(s))
			else typeError(s, a, b, "attributes are not allowed in declaration context")
	elseif k == T.InterpStringBegin or k == T.InterpStringSimple then
		s.parseExpression(s)
		id = typeError(s, a, b, "Interpolated string literals cannot be used as types")
	elseif k == T.BrokenString or k == T.ReservedFunction then
		advance(s)
		local m = if k == T.BrokenString
			then "Malformed string; did you forget to finish it?"
			else "Using 'function' as a type annotation is not supported, consider replacing with a function type annotation e.g. '(...any) -> ...any'"
		id = typeError(s, a, b, m)
	else
		local pa: number, ix = s.previousFinish, s:report(s.previousFinish, b, "Expected type, got " .. s:tokenName())
		local n = { kind = K.AstTypeError, start = pa, finish = a, types = 0, isMissing = true, messageIndex = ix }
		id = addNode(s, n)
	end
	s.depth = oldD
	return id
end
function parseType(s: any, decl: boolean?): number
	s.arena.hasTypeAnnotations = true
	local a: number = s.start
	local inner = if s.kind ~= 124 and s.kind ~= 38 then parseSimple(s, false, decl) else 0
	local nk: number = s.kind
	return if inner ~= 0 and nk ~= 124 and nk ~= 38 and nk ~= 63 and nk ~= T_Dot3 then inner else suffix(s, inner, a)
end
function parseTypePack(s: any, arg: boolean?): number
	s.arena.hasTypeAnnotations = true
	local oldD, a: number = enterType(s), s.start
	local res = if isPack(s)
		then genericPack(s)
		elseif s.kind == 40 and not arg then functionType(s, false, 0, true)
		else 0
	if res == 0 then
		local ty = parseType(s)
		res = if arg
			then addNode(s, { kind = K.AstTypePackVariadic, start = a, finish = s.finishes[ty], variadicType = ty })
			else mkPack(s, a, s.finishes[ty], list1(s.arena, ty), 0)
	end
	s.depth = oldD
	return res
end
function parseGenerics(s: any, defaults: boolean?): (number, number)
	if s.kind ~= 60 then
		return 0, 0
	end
	s.arena.hasTypeAnnotations = true
	local openS: number, tb: number, pb: number, seenP, seenD = s.start, s.listTop, s.auxTop, false, false
	advance(s)
	while true do
		local a: number, b: number = s.start, s.finish
		local nm: number, hasDots = expectName(s), s:consume(T_Dot3)
		if seenP and not hasDots then
			s:report(s.start, s.finish, "Generic types come before generic type packs")
		end
		seenP = seenP or hasDots
		local val = 0
		if defaults and s:consume(61) then
			seenD = true
			if not seenP or isPack(s) then
				val = if seenP then genericPack(s) else parseType(s)
			else
				local vs: number = s.start
				local sv = parseSimple(s, true, false)
				if isPackKind(s.kinds[sv]) then
					val = sv
				else
					local nk: number = s.kind
					local fv = if nk == 124 or nk == 38 or nk == 63 or nk == T_Dot3 then suffix(s, sv, vs) else sv
					s:report(s.starts[fv], s.finishes[fv], "Expected type pack after '=', got type")
				end
			end
		elseif seenD then
			local m = "Expected default type" .. if seenP then " pack after type pack name" else " after type name"
			s:report(s.start, s.finish, m)
		end
		local gk = if seenP then K.AstGenericTypePack else K.AstGenericType
		local item = addNode(s, { kind = gk, start = a, finish = b, name = nm, defaultValue = val });
		(if seenP then pushAux else pushList)(s, item)
		if not s:consume(44) or a == s.start then
			break
		elseif s.kind == 62 then
			s:report(s.start, s.finish, "Expected type after ',' but got '>' instead")
			break
		end
	end
	expectClose(s, 62, 60, openS)
	return commitList(s, tb), commitAux(s, pb)
end
function TypeParser.parseTypeStatement(s: any, start: number?, exported: boolean?): number
	s.arena.hasTypeAnnotations = true
	local a = start or s.start
	if s:isName("type") then
		advance(s)
	end
	local fnS, isFn = s.start, s:consume(T.ReservedFunction)
	local miss, tf, nm, na, nb =
		s.kind ~= T_Name, s.finish, expectName(s, if isFn then "type function name" else "type name")
	nb = if miss then tf else nb
	if isFn then
		local before, oldD, oldCls = #s.diagnostics, s.typeFunctionDepth, s.inClassMethodBody
		s:recoveryPush(T.ReservedEnd)
		s.typeFunctionDepth, s.inClassMethodBody = s.functionDepth + 1, if s.hasClasses then false else oldCls
		local body = s.parseFunction(s, fnS, false, nil, nm)
		s.typeFunctionDepth, s.inClassMethodBody = oldD, oldCls
		s.recoveryTop -= 1
		local n: any = { kind = K.AstStatTypeFunction, start = a, finish = s.finishes[body], name = nm, nameStart = na }
		n.nameFinish, n.body, n.exported, n.hasErrors = nb, body, exported or false, #s.diagnostics > before
		return addNode(s, n)
	end
	local g, gp = parseGenerics(s, true)
	expect(s, 61, "type alias")
	local ty = parseType(s)
	return addNode(s, {
		kind = K.AstStatTypeAlias,
		start = a,
		finish = s.finishes[ty],
		name = nm,
		nameStart = na,
		nameFinish = nb,
		generics = g,
		genericPacks = gp,
		type = ty,
		exported = exported or false,
	})
end
function TypeParser.parseTypeParams(s: any): number
	s.arena.hasTypeAnnotations = true
	local opener: number, base: number = s.start, s.listTop
	expect(s, 60)
	while s.kind ~= 0 and not (s.kind == 62 and s.listTop == base) do
		local gs: number, is40 = s.start, s.kind == 40
		local id = if is40 then parseSimple(s, true, false) elseif isPack(s) then genericPack(s) else parseType(s)
		if is40 then
			local node, flw = s.nodes[id], s.kind == 124 or s.kind == 38 or s.kind == 63
			local nk = node.kind
			if nk == K_Pack and node.tailType == 0 and s.arena:listCount(node.types) == 1 and flw then
				local inn, ul = s.arena:listAt(node.types, 1), s.profile.LuauTypeGroupInTypeArgumentsLocation
				local ga, gb = if ul then gs else s.starts[inn], if ul then s.previousFinish else s.finishes[inn]
				id = suffix(s, addNode(s, { kind = K.AstTypeGroup, start = ga, finish = gb, type = inn }), gs)
			elseif not isPackKind(nk) and (flw or s.kind == T_Dot3) then
				id = suffix(s, id, gs)
			end
		end
		pushList(s, id)
		if not s:consume(44) then
			break
		end
	end
	local listId = commitList(s, base)
	expectClose(s, 62, 60, opener)
	return listId
end
TypeParser.parseType, TypeParser.parseTypePack, TypeParser.parseGenerics = parseType, parseTypePack, parseGenerics
TypeParser.typeError, TypeParser.explicitPack, TypeParser.parseIndexer = typeError, mkPack, parseIndexer
return TypeParser

--!strict
--!optimize 2
-- Fresh Luau 0.749 declaration/class parser translation. Upstream MIT LICENSE.md.
local T, Arena, RT, TP = require("./Token"), require("./Arena"), require("./RuntimeParser"), require("./TypeParser")
local K, typeError, explicitPack, parseIndexer = Arena.Kinds, TP.typeError, TP.explicitPack, TP.parseIndexer
local ZERO_LOC = table.freeze({ start = 0, finish = 0 })
local Declarations = {}
local function mk(s: any, k: number, a: number, b: number, n: any): number
	n.kind, n.start, n.finish = k, a, b
	return s:node(n)
end
local function declErr(s: any, a: number, b: number, msg: string, ix: number?): number
	return mk(s, K.AstStatError, a, b, { expressions = 0, statements = 0, messageIndex = ix or s:report(a, b, msg) })
end
local function eat(s: any, w: string): boolean
	if not s:isName(w) then
		return false
	end
	s:advance()
	return true
end
local function declArgs(s: any, method: boolean?): ({ number }, { number }, number, boolean, any, number)
	local op, st = s.kind, s.start
	s:expect(40, if method then "function parameter list start" else "global function declaration")
	local ps, nms, tail, va, vLoc = {}, {}, 0, false, ZERO_LOC
	if s.kind ~= 41 then
		repeat
			if s.kind == T.Dot3 then
				va, vLoc = true, { start = s.start, finish = s.finish }
				s:advance()
				tail = if s:consume(58) then TP.parseTypePack(s, true) else 0
				break
			end
			local nm, a, b = s:expectName("variable name")
			ps[#ps + 1] = if s:consume(58) then TP.parseType(s) else 0
			nms[#nms + 1] = mk(s, K.AstArgumentName, a, b, { name = nm })
		until not s:consume(44)
	end
	s:expectClose(41, op, st)
	local ret = if s:consume(58) then TP.parseTypePack(s) else explicitPack(s, s.start, s.finish, 0, 0)
	return ps, nms, tail, va, vLoc, ret
end
local function checkKw(s: any, exp: string, pfx: string): boolean
	if eat(s, exp) then
		return true
	end
	local fixU = s.profile.LuauDeclarationFixCrashOnBadUnicode == true
	local got = if fixU and s.kind ~= T.Name then s:tokenName() else tostring(s.value)
	s:report(s.start, s.finish, `{pfx}{got} instead`)
	return false
end
local function declareExternType(s: any): number
	s:advance()
	if not checkKw(s, "type", "Expected `type` keyword after `extern`, but got ") then
		return declErr(s, s.start, s.finish, "", math.max(0, #s.diagnostics - 1))
	end
	local cS, nm = s.start, s:expectName("type name")
	local sup = if eat(s, "extends") then s:expectName("supertype name") else 0
	checkKw(s, "with", "Expected `with` keyword before listing properties of the external type, but got ")
	local props, idx = {}, 0
	local function addP(a: number, b: number, m: number, na: number, nb: number, ty: number, im: boolean, ac: number)
		local n: any = { name = m, nameStart = na, nameFinish = nb, ty = ty, isMethod = im, access = ac }
		props[#props + 1] = mk(s, K.AstDeclaredExternTypeProperty, a, b, n)
	end
	while s.kind ~= T.ReservedEnd do
		local before, at = s.start, 0
		if s.kind == T.Attribute or s.kind == T.AttributeOpen then
			at = RT.attributes(s)
			if s.kind ~= T.ReservedFunction then
				local m = `Expected a method type declaration after attribute, but got {s:tokenName()} instead`
				return declErr(s, s.start, s.finish, m)
			end
		end
		if s.kind == T.ReservedFunction then
			local bg = s.start
			s:advance()
			local mem, a, b = s:expectName("function name")
			local ps, nms, tl, va, _, ret = declArgs(s, true)
			local f, fin = nms[1] and s.nodes[nms[1]], s.previousFinish
			if not f or s.arena.symbols[f.name] ~= "self" or ps[1] ~= 0 then
				local err = typeError(s, bg, fin, "'self' must be present as the unannotated first parameter")
				addP(0, 0, mem, a, b, err, true, 3)
			else
				table.remove(ps, 1)
				table.remove(nms, 1)
				local annMsg = "All declaration parameters aside from 'self' must be annotated"
				for i, ann in ps do
					ps[i] = if ann == 0 then typeError(s, bg, fin, annMsg) else ann
				end
				if va and tl == 0 then
					s:report(bg, bg + 8, annMsg)
				end
				local fn: any = { attributes = at, generics = 0, genericPacks = 0, argTypes = s:list(ps) }
				fn.argTailType, fn.argNames, fn.returnTypes = tl, s:list(nms), ret
				addP(bg, fin, mem, a, b, mk(s, K.AstTypeFunction, bg, fin, fn), true, 3)
			end
		elseif s:consume(91) then
			local bg = s.previousStart
			if (s.kind == T.QuotedString or s.kind == T.RawString) and s:peek() == 93 then
				local v, a, b = s.value, s.start, s.finish
				s:advance()
				s:expectClose(93, 91, bg)
				s:expect(58, "property type annotation")
				local ty = TP.parseType(s)
				if type(v) == "string" and not string.find(v, "\0", 1, true) then
					addP(bg, s.previousFinish, s:symbolFor(v), a, b, ty, false, 3)
				else
					s:report(bg, bg + 1, "String literal contains malformed escape sequence or \\0")
				end
			else
				local item = parseIndexer(s, bg, 3)
				if idx ~= 0 then
					s:report(bg, s.previousFinish, "Cannot have more than one indexer on an extern type")
				end
				idx = if idx == 0 then item else idx
			end
		else
			local acc = 3
			if s.kind == T.Name and s:peek() ~= 58 then
				acc = if s.value == "read" then 1 elseif s.value == "write" then 2 else 3
				if acc == 3 then
					local m = `Expected blank or 'read' or 'write' attribute, got '{tostring(s.value)}'`
					s:report(s.start, s.finish, m)
				end
				s:advance()
			end
			local mem, a, b = s:expectName("property name")
			if a == b then
				break
			end
			s:expect(58, "property type annotation")
			local ty = TP.parseType(s)
			addP(a, s.previousFinish, mem, a, b, ty, false, acc)
		end
		if before == s.start then
			s:advance()
		end
	end
	local fin = s.finish
	if s.kind ~= T.Eof then
		s:advance()
	end
	local n: any = { name = nm, superName = sup, props = s:list(props), indexer = idx }
	return mk(s, K.AstStatDeclareExternType, cS, fin, n)
end
function Declarations.declareStat(s: any, a: number, at: number?): number
	s.arena.hasTypeAnnotations = true
	if s:consume(T.ReservedFunction) then
		local nm, na, nb = s:expectName("global function name")
		local g, gp = TP.parseGenerics(s, false)
		local ps, nms, tl, va, vLoc, ret = declArgs(s)
		if (va and tl == 0) or table.find(ps, 0) ~= nil then
			return declErr(s, a, s.finish, "All declaration parameters must be annotated")
		end
		local n: any = { attributes = at or 0, name = nm, nameStart = na, nameFinish = nb, generics = g }
		n.genericPacks, n.params, n.paramNames, n.paramTailType, n.vararg, n.varargLocation, n.retTypes =
			gp, s:list(ps), s:list(nms), tl, va, vLoc, ret
		return mk(s, K.AstStatDeclareFunction, a, s.finish, n)
	elseif s:isName("extern") then
		return declareExternType(s)
	elseif s.kind == T.Name then
		local nm, na, nb = s:expectName("global variable name")
		s:expect(58, "global variable declaration")
		local ty = TP.parseType(s, true)
		local n = { name = nm, nameStart = na, nameFinish = nb, type = ty }
		return mk(s, K.AstStatDeclareGlobal, a, s.finishes[ty], n)
	end
	local df = s.previousFinish
	s:expectName("global variable name")
	return declErr(s, a, df, "declare must be followed by an identifier, 'function', or 'extern type'")
end
local META: { [string]: boolean } = {}
local META_W =
	"__init __call __concat __unm __add __sub __mul __div __mod __pow __tostring __eq __lt __le __iter __len __idiv"
for _, w in string.split(META_W, " ") do
	META[w] = true
end
local DIS: any = { __index = true, __newindex = true, __mode = true, __metatable = true, __type = true }
local function fieldNameErr(nm: string, acc: string): string?
	return if acc ~= "Private"
		then (if RT.isPrivateFieldName(nm) then "Public class properties cannot begin with '_'" else nil)
		elseif string.sub(nm, 1, 2) == "__" then "Private class properties cannot start with '__'"
		elseif string.byte(nm, 1) ~= 95 then "Private class properties must begin with '_'"
		else nil
end
function Declarations.classDef(s: any, start: number, declMod: string, open: boolean?): number
	local missN, nm, a, b = s.kind ~= T.Name, s:expectName("class name")
	b = if missN then s.finish else b
	local sup, nameLoc, nameExpr = if eat(s, "extends") then RT.parseClassReference(s) else 0, 0, 0
	if declMod == "None" then
		local ex = s.locals[nm] or 0
		if ex ~= 0 and s.typeFunctionDepth > 0 and s.bindings[ex].functionDepth < s.typeFunctionDepth then
			return declErr(s, s.start, s.finish, `Type function cannot assign to outer local '{s.arena.symbols[nm]}'`)
		end
		local uv = ex ~= 0 and s.bindings[ex].functionDepth ~= s.functionDepth
		local n: any = if ex ~= 0 then { ["local"] = ex, upvalue = uv } else { name = nm }
		nameExpr = RT.lvalue(s, mk(s, if ex ~= 0 then K.AstExprLocal else K.AstExprGlobal, a, b, n), true)
	else
		nameLoc = s:bind(nm, a, b, 0, declMod == "Const" or declMod == "Export")
	end
	local members, ns: { [number]: boolean }, privF, privM = {}, {}, 0, 0
	while s.kind ~= T.ReservedEnd and s.kind ~= T.Eof do
		local before, acc: string?, qs: number?, qf: number? = s.start, nil, nil, nil
		if s:isName("public") or s:isName("private") then
			acc, qs, qf = if s.value == "public" then "Public" else "Private", s.start, s.finish
			s:advance()
		end
		if acc ~= nil and s.kind ~= T.ReservedFunction then
			local miss, mem, c, d = s.kind ~= T.Name, s:expectName("class property name")
			if not miss then
				local cs, cf = if s.kind == 58 then s.start else nil, if s.kind == 58 then s.finish else nil
				local ty, text = if s:consume(58) then TP.parseType(s) else 0, s.arena.symbols[mem]
				local dErr = if string.sub(text, 1, 2) == "__" then "Class properties cannot start with '__'" else nil
				local err = fieldNameErr(text, acc)
					or dErr
					or (if ns[mem] then `Duplicate class member '{text}'` else nil)
				if err then
					s:report(c, d, err)
				else
					ns[mem], privF = true, privF + if acc == "Private" then 1 else 0
					local p: any = { name = mem, nameStart = c, nameFinish = d, ty = ty, access = acc }
					p.qualifierStart, p.qualifierFinish, p.typeColonStart, p.typeColonFinish = qs, qf, cs, cf
					members[#members + 1] = mk(s, K.AstClassProperty, c, s.previousFinish, p)
				end
			end
		elseif s.kind == T.ReservedFunction then
			local mAcc, bg, kwF, oldC = acc or "Public", s.start, s.finish, s.inClassMethodBody
			s:advance()
			local mem, c, d = s:expectName("method name")
			s.inClassMethodBody = true
			s:recoveryPush(T.ReservedEnd)
			local func = RT.functionBody(s, bg, false, 0, mem)
			s.recoveryTop -= 1
			s.inClassMethodBody = oldC
			local al = s.nodes[func].args
			local arg = if s.arena:listCount(al) > 0 then s.bindings[s.arena:listAt(al, 1)] else nil
			if arg and s.arena.symbols[arg.name] == "self" and arg.annotation ~= 0 then
				local ty = s.nodes[arg.annotation]
				s:report(ty.start, ty.finish, "The 'self' parameter cannot have a type annotation")
			end
			local text = s.arena.symbols[mem]
			local dis = if DIS[text] then `Classes cannot define '{text}' as a metamethod` else nil
			local rMsg = `Cannot use '{text}' as a method name: names starting with '__' are reserved`
			local nErr = fieldNameErr(text, mAcc)
				or dis
				or if string.sub(text, 1, 2) == "__" and not META[text] then rMsg else nil
			if nErr then
				s:report(c, d, nErr)
			end
			if ns[mem] then
				s:report(c, d, `Duplicate class member '{text}'`)
			else
				ns[mem], privM = true, privM + if mAcc == "Private" then 1 else 0
				local m: any = { functionName = mem, nameStart = c, nameFinish = d, ["function"] = func, access = mAcc }
				m.qualifierStart, m.qualifierFinish, m.functionKeywordStart, m.functionKeywordFinish = qs, qf, bg, kwF
				members[#members + 1] = mk(s, K.AstClassMethod, bg, s.finishes[func], m)
			end
		else
			s:report(s.start, s.finish, "Only class properties and functions can be declared within a class")
			s:advance()
		end
		if before == s.start then
			s:advance()
		end
	end
	if privF > 255 then
		s:report(a, b, "Exceeded the maximum of 255 private fields in a class")
	end
	if privM > 255 then
		s:report(a, b, "Exceeded the maximum of 255 private methods in a class")
	end
	local fin = s.finish
	s:expect(T.ReservedEnd, "class")
	s.arena.hasClasses = true
	local cn: any = { declModifier = declMod, exprName = nameExpr, localName = nameLoc, super = sup }
	cn.open, cn.members = open or false, s:list(members)
	return mk(s, K.AstStatClass, start, fin, cn)
end
return Declarations

--!strict
-- Extracts static audit metadata (tautologies, remote handlers, module exports, spec coverage index)
-- from an Ouro ParseResult.

local Arena = require("../_ouro/Arena")
local Util = require("./util")
local K = Arena.Kinds

local AuditExtract = {}

local EQ_METHODS: { [string]: boolean } = {
	eq = true,
	equals = true,
	equal = true,
	deepEq = true,
	deepEqual = true,
	strictEq = true,
}

local NE_METHODS: { [string]: boolean } = {
	ne = true,
	notEq = true,
	notEqual = true,
}

local OK_METHODS: { [string]: boolean } = {
	ok = true,
	truthy = true,
}

local ASSERT_RECEIVERS: { [string]: boolean } = {
	sert = true,
	t = true,
	expect = true,
	assert = true,
}

local THROWS_METHODS: { [string]: boolean } = {
	throws = true,
	throwsAsync = true,
	rejects = true,
}

local DOES_NOT_THROW_METHODS: { [string]: boolean } = {
	doesNotThrow = true,
	notThrows = true,
}

local function sortedKeys(set: { [string]: boolean }): { string }
	local out: { string } = {}
	for k in set do
		out[#out + 1] = k
	end
	table.sort(out)
	return out
end

local function identNameOf(arena: any, id: number): string?
	local k = arena.kinds[id]
	if k == K.AstExprGlobal then
		return arena.symbols[arena.nodes[id].name]
	elseif k == K.AstExprLocal then
		local b = arena.bindings[arena.nodes[id]["local"]]
		return if b then arena.symbols[b.name] else nil
	end
	return nil
end

local function extractCalleeParts(arena: any, funcId: number): { string }?
	local parts: { string } = {}
	local cur = Util.unwrapGroup(arena, funcId)
	while cur ~= 0 do
		local k = arena.kinds[cur]
		if k == K.AstExprIndexName then
			local n = arena.nodes[cur]
			parts[#parts + 1] = arena.symbols[n.index]
			cur = Util.unwrapGroup(arena, n.expr)
		elseif k == K.AstExprGlobal or k == K.AstExprLocal then
			local name = identNameOf(arena, cur)
			if name == nil then return nil end
			parts[#parts + 1] = name
			break
		else
			return nil
		end
	end
	if #parts == 0 then return nil end
	local n = #parts
	for i = 1, bit32.rshift(n, 1) do
		parts[i], parts[n - i + 1] = parts[n - i + 1], parts[i]
	end
	return parts
end

local function tailIdentName(arena: any, id: number): string
	local cur = Util.unwrapGroup(arena, id)
	if cur == 0 then return "" end
	local k = arena.kinds[cur]
	if k == K.AstExprIndexName then
		return arena.symbols[arena.nodes[cur].index] or ""
	elseif k == K.AstExprGlobal or k == K.AstExprLocal then
		return identNameOf(arena, cur) or ""
	end
	return ""
end

local function isNilLiteral(arena: any, id: number): boolean
	id = Util.unwrapGroup(arena, id)
	return id ~= 0 and arena.kinds[id] == K.AstExprConstantNil
end

local function isNonNilLiteral(arena: any, id: number): boolean
	id = Util.unwrapGroup(arena, id)
	if id == 0 then return false end
	local k = arena.kinds[id]
	if
		k == K.AstExprConstantNumber
		or k == K.AstExprConstantString
		or k == K.AstExprConstantBool
		or k == K.AstExprInterpString
		or k == K.AstExprTable
		or k == K.AstExprFunction
	then
		return true
	elseif k == K.AstExprUnary then
		local op = arena.nodes[id].op
		if op == "Not" then return true end
		if op == "Minus" or op == "Len" then return isNonNilLiteral(arena, arena.nodes[id].expr) end
	end
	return false
end

local function isTruthyLiteral(arena: any, id: number): boolean
	id = Util.unwrapGroup(arena, id)
	if id == 0 then return false end
	local k = arena.kinds[id]
	if
		k == K.AstExprConstantNumber
		or k == K.AstExprConstantString
		or k == K.AstExprInterpString
		or k == K.AstExprTable
		or k == K.AstExprFunction
	then
		return true
	elseif k == K.AstExprConstantBool then
		return arena.nodes[id].value == true
	elseif k == K.AstExprUnary then
		local n = arena.nodes[id]
		if n.op == "Len" then return true end
		if n.op == "Minus" then
			local inner = Util.unwrapGroup(arena, n.expr)
			return inner ~= 0 and arena.kinds[inner] == K.AstExprConstantNumber
		end
	end
	return false
end

local function isEmptyFnCallback(arena: any, id: number): boolean
	id = Util.unwrapGroup(arena, id)
	if id == 0 or arena.kinds[id] ~= K.AstExprFunction then return false end
	local bodyId = arena.nodes[id].body
	if bodyId == 0 or arena.kinds[bodyId] ~= K.AstStatBlock then return false end
	local bodyList = arena.nodes[bodyId].body
	return bodyList == 0 or arena.listCounts[bodyList] == 0
end

local function numericConstantOf(arena: any, id: number): number?
	id = Util.unwrapGroup(arena, id)
	if id == 0 then return nil end
	local k = arena.kinds[id]
	local val: number? = nil
	if k == K.AstExprConstantNumber then
		val = arena.nodes[id].value
	elseif k == K.AstExprUnary and arena.nodes[id].op == "Minus" then
		local inner = Util.unwrapGroup(arena, arena.nodes[id].expr)
		if inner ~= 0 and arena.kinds[inner] == K.AstExprConstantNumber then val = -arena.nodes[inner].value end
	end
	if val == nil or val ~= val or val == math.huge or val == -math.huge then return nil end
	return val
end

local function exprHasCall(arena: any, id: number): boolean
	if id == 0 then return false end
	local k = arena.kinds[id]
	local n = arena.nodes[id]
	if k == K.AstExprCall then
		return true
	elseif k == K.AstExprGroup or k == K.AstExprUnary or k == K.AstExprTypeAssertion or k == K.AstExprInstantiate then
		return exprHasCall(arena, n.expr)
	elseif k == K.AstExprBinary then
		return exprHasCall(arena, n.left) or exprHasCall(arena, n.right)
	elseif k == K.AstExprIndexName then
		return exprHasCall(arena, n.expr)
	elseif k == K.AstExprIndexExpr then
		return exprHasCall(arena, n.expr) or exprHasCall(arena, n.index)
	elseif k == K.AstExprIfElse then
		return exprHasCall(arena, n.condition) or exprHasCall(arena, n.trueExpr) or exprHasCall(arena, n.falseExpr)
	elseif k == K.AstExprInterpString then
		local exprs = n.expressions
		if exprs ~= 0 then
			local first = arena.listFirsts[exprs]
			local count = arena.listCounts[exprs]
			for i = first, first + count - 1 do
				if exprHasCall(arena, arena.listValues[i]) then return true end
			end
		end
	elseif k == K.AstExprTable then
		local items = n.items
		if items ~= 0 then
			local first = arena.listFirsts[items]
			local count = arena.listCounts[items]
			for i = first, first + count - 1 do
				local item = arena.listValues[i]
				if item.kind == "General" and exprHasCall(arena, item.key) then return true end
				if exprHasCall(arena, item.value) then return true end
			end
		end
	end
	return false
end

-- Canonical structural signature for comparing two pure expressions (ignores parens/comments/whitespace).
local function exprSig(arena: any, id: number): string?
	id = Util.unwrapGroup(arena, id)
	if id == 0 then return nil end
	local k = arena.kinds[id]
	local n = arena.nodes[id]
	local symbols = arena.symbols
	if k == K.AstExprConstantNil then
		return "nil"
	elseif k == K.AstExprConstantBool then
		return if n.value then "b:1" else "b:0"
	elseif k == K.AstExprConstantNumber then
		return "n:" .. tostring(n.value)
	elseif k == K.AstExprConstantString then
		return "s:" .. tostring(#n.value) .. ":" .. n.value
	elseif k == K.AstExprVarargs then
		return "..."
	elseif k == K.AstExprGlobal then
		return "id:" .. (symbols[n.name] or "")
	elseif k == K.AstExprLocal then
		local b = arena.bindings[n["local"]]
		return "id:" .. (if b then (symbols[b.name] or "") else "")
	elseif k == K.AstExprUnary then
		local inner = exprSig(arena, n.expr)
		if inner == nil then return nil end
		return "u:" .. tostring(n.op) .. "(" .. inner .. ")"
	elseif k == K.AstExprBinary then
		local l = exprSig(arena, n.left)
		local r = exprSig(arena, n.right)
		if l == nil or r == nil then return nil end
		return "bin:" .. tostring(n.op) .. "(" .. l .. "," .. r .. ")"
	elseif k == K.AstExprIndexName then
		local base = exprSig(arena, n.expr)
		if base == nil then return nil end
		return "idx:" .. base .. tostring(n.op) .. (symbols[n.index] or "")
	elseif k == K.AstExprIndexExpr then
		local base = exprSig(arena, n.expr)
		local idx = exprSig(arena, n.index)
		if base == nil or idx == nil then return nil end
		return "ix:" .. base .. "[" .. idx .. "]"
	elseif k == K.AstExprIfElse then
		local c = exprSig(arena, n.condition)
		local t = exprSig(arena, n.trueExpr)
		local f = exprSig(arena, n.falseExpr)
		if c == nil or t == nil or f == nil then return nil end
		return "if(" .. c .. "," .. t .. "," .. f .. ")"
	elseif k == K.AstExprTypeAssertion then
		return exprSig(arena, n.expr)
	elseif k == K.AstExprTable then
		local items = n.items
		if items == 0 then return "{}" end
		local first = arena.listFirsts[items]
		local count = arena.listCounts[items]
		local parts: { string } = {}
		for i = first, first + count - 1 do
			local item = arena.listValues[i]
			local v = exprSig(arena, item.value)
			if v == nil then return nil end
			if item.kind == "List" then
				parts[#parts + 1] = "L:" .. v
			elseif item.kind == "Record" then
				local kn = arena.nodes[item.key]
				parts[#parts + 1] = "R:" .. tostring(kn.value) .. "=" .. v
			else
				local ks = exprSig(arena, item.key)
				if ks == nil then return nil end
				parts[#parts + 1] = "G:" .. ks .. "=" .. v
			end
		end
		return "{" .. table.concat(parts, ";") .. "}"
	elseif k == K.AstExprInterpString then
		local parts: { string } = {}
		local strs = n.strings
		if strs ~= 0 then
			local sf = arena.listFirsts[strs]
			local sc = arena.listCounts[strs]
			for i = sf, sf + sc - 1 do
				parts[#parts + 1] = "S:" .. tostring(arena.listValues[i])
			end
		end
		local exprs = n.expressions
		if exprs ~= 0 then
			local ef = arena.listFirsts[exprs]
			local ec = arena.listCounts[exprs]
			for i = ef, ef + ec - 1 do
				local es = exprSig(arena, arena.listValues[i])
				if es == nil then return nil end
				parts[#parts + 1] = "E:" .. es
			end
		end
		return "interp(" .. table.concat(parts, ",") .. ")"
	end
	return nil
end

local function extractReqStem(raw: string): string?
	local s = string.gsub(raw, "\\", "/")
	if string.sub(s, -5) == ".luau" then
		s = string.sub(s, 1, -6)
	elseif string.sub(s, -4) == ".lua" then
		s = string.sub(s, 1, -5)
	end
	local tail = string.match(s, "([A-Za-z0-9_.-]+)$")
	return if tail then string.lower(tail) else nil
end

local function extractExports(parsed: any): { any }
	local arena = parsed.arena
	local nodes = arena.nodes
	local kinds = arena.kinds
	local starts = arena.starts
	local finishes = arena.finishes
	local listFirsts = arena.listFirsts
	local listCounts = arena.listCounts
	local listValues = arena.listValues
	local symbols = arena.symbols

	local root = parsed.root
	if root == 0 or kinds[root] ~= K.AstStatBlock then return {} end
	local body = nodes[root].body
	if body == 0 then return {} end

	local namedExports: { { mod: string, name: string, startLine: number, endLine: number } } = {}
	local localFuncsById: { [number]: { startLine: number, endLine: number } } = {}
	local localFuncsByName: { [string]: { startLine: number, endLine: number } } = {}
	local aliasAssigns: { { mod: string, name: string, targetId: number?, targetName: string? } } = {}
	local returnTables: { number } = {}
	local returnedNames: { string } = {}

	local first = listFirsts[body]
	local count = listCounts[body]
	for idx = first, first + count - 1 do
		local stId = listValues[idx]
		local k = kinds[stId]
		local n = nodes[stId]
		if k == K.AstStatLocalFunction then
			local bId: number = n.name
			local b = arena.bindings[bId]
			local span = {
				startLine = Util.lineOf(parsed, starts[stId]),
				endLine = Util.lineOf(parsed, finishes[stId]),
			}
			localFuncsById[bId] = span
			if b and symbols[b.name] then localFuncsByName[symbols[b.name]] = span end
		elseif k == K.AstStatLocal then
			local varsList = n.vars
			local valsList = n.values
			if varsList ~= 0 and valsList ~= 0 then
				local vf = listFirsts[varsList]
				local vc = listCounts[varsList]
				local ef = listFirsts[valsList]
				local ec = listCounts[valsList]
				for i = 0, math.min(vc, ec) - 1 do
					local bId: number = listValues[vf + i]
					local valId = Util.unwrapGroup(arena, listValues[ef + i])
					if valId ~= 0 and kinds[valId] == K.AstExprFunction then
						local b = arena.bindings[bId]
						local span = {
							startLine = Util.lineOf(parsed, starts[stId]),
							endLine = Util.lineOf(parsed, finishes[valId]),
						}
						localFuncsById[bId] = span
						if b and symbols[b.name] then localFuncsByName[symbols[b.name]] = span end
					end
				end
			end
		elseif k == K.AstStatFunction then
			local nameId = Util.unwrapGroup(arena, n.name)
			if nameId ~= 0 and kinds[nameId] == K.AstExprIndexName then
				local idxNode = nodes[nameId]
				local recvId = Util.unwrapGroup(arena, idxNode.expr)
				local modName = if recvId ~= 0 then identNameOf(arena, recvId) else nil
				local fnName = symbols[idxNode.index]
				if modName and fnName then
					namedExports[#namedExports + 1] = {
						mod = modName,
						name = fnName,
						startLine = Util.lineOf(parsed, starts[stId]),
						endLine = Util.lineOf(parsed, finishes[stId]),
					}
				end
			end
		elseif k == K.AstStatAssign then
			local varsList = n.vars
			local valsList = n.values
			if varsList ~= 0 and valsList ~= 0 then
				local vf = listFirsts[varsList]
				local vc = listCounts[varsList]
				local ef = listFirsts[valsList]
				local ec = listCounts[valsList]
				for i = 0, math.min(vc, ec) - 1 do
					local lhsId = Util.unwrapGroup(arena, listValues[vf + i])
					local rhsId = Util.unwrapGroup(arena, listValues[ef + i])
					if lhsId ~= 0 and kinds[lhsId] == K.AstExprIndexName and rhsId ~= 0 then
						local idxNode = nodes[lhsId]
						local recvId = Util.unwrapGroup(arena, idxNode.expr)
						local modName = if recvId ~= 0 then identNameOf(arena, recvId) else nil
						local fnName = symbols[idxNode.index]
						if modName and fnName then
							local rk = kinds[rhsId]
							if rk == K.AstExprFunction then
								namedExports[#namedExports + 1] = {
									mod = modName,
									name = fnName,
									startLine = Util.lineOf(parsed, starts[lhsId]),
									endLine = Util.lineOf(parsed, finishes[rhsId]),
								}
							elseif rk == K.AstExprLocal then
								aliasAssigns[#aliasAssigns + 1] = {
									mod = modName,
									name = fnName,
									targetId = nodes[rhsId]["local"],
									targetName = identNameOf(arena, rhsId),
								}
							elseif rk == K.AstExprGlobal then
								aliasAssigns[#aliasAssigns + 1] = {
									mod = modName,
									name = fnName,
									targetId = nil,
									targetName = identNameOf(arena, rhsId),
								}
							end
						end
					end
				end
			end
		elseif k == K.AstStatReturn then
			local retList = n.list
			if retList ~= 0 and listCounts[retList] >= 1 then
				local firstRet = Util.unwrapGroup(arena, listValues[listFirsts[retList]])
				if firstRet ~= 0 then
					local rk = kinds[firstRet]
					if rk == K.AstExprLocal or rk == K.AstExprGlobal then
						local rn = identNameOf(arena, firstRet)
						if rn then returnedNames[#returnedNames + 1] = rn end
					elseif rk == K.AstExprTable then
						returnTables[#returnTables + 1] = firstRet
					elseif rk == K.AstExprCall then
						-- e.g. `return table.freeze(M)`
						local callArgs = nodes[firstRet].args
						if callArgs ~= 0 and listCounts[callArgs] >= 1 then
							local arg1 = Util.unwrapGroup(arena, listValues[listFirsts[callArgs]])
							local rn = if arg1 ~= 0 then identNameOf(arena, arg1) else nil
							if rn then returnedNames[#returnedNames + 1] = rn end
						end
					end
				end
			end
		end
	end

	local activeMods: { [string]: boolean } = {}
	for i = 1, #returnedNames do
		activeMods[returnedNames[i]] = true
	end
	if #returnedNames == 0 and #namedExports > 0 then activeMods[namedExports[1].mod] = true end

	local exports: { any } = {}
	local seenSpans: { [string]: boolean } = {}

	local function addExport(label: string, dedupName: string, startLine: number, endLine: number)
		local key = dedupName .. ":" .. tostring(startLine) .. ":" .. tostring(endLine)
		if seenSpans[key] then return end
		seenSpans[key] = true
		exports[#exports + 1] = {
			name = label,
			startLine = startLine,
			endLine = endLine,
		}
	end

	for i = 1, #namedExports do
		local item = namedExports[i]
		if activeMods[item.mod] then
			addExport(item.mod .. "." .. item.name, item.name, item.startLine, item.endLine)
		end
	end

	for i = 1, #aliasAssigns do
		local item = aliasAssigns[i]
		if activeMods[item.mod] then
			local span = if item.targetId ~= nil then localFuncsById[item.targetId] else nil
			if span == nil and item.targetName ~= nil then span = localFuncsByName[item.targetName] end
			if span ~= nil then addExport(item.mod .. "." .. item.name, item.name, span.startLine, span.endLine) end
		end
	end

	for i = 1, #returnTables do
		local tblNode = nodes[returnTables[i]]
		local items = tblNode.items
		if items ~= 0 then
			local tf = listFirsts[items]
			local tc = listCounts[items]
			for j = tf, tf + tc - 1 do
				local entry = listValues[j]
				if entry.kind == "Record" and entry.key ~= 0 and entry.value ~= 0 then
					local fieldName: string = nodes[entry.key].value
					local valId = Util.unwrapGroup(arena, entry.value)
					if valId ~= 0 then
						local vk = kinds[valId]
						if vk == K.AstExprFunction then
							addExport(
								fieldName,
								fieldName,
								Util.lineOf(parsed, starts[entry.key]),
								Util.lineOf(parsed, finishes[valId])
							)
						elseif vk == K.AstExprLocal or vk == K.AstExprGlobal then
							local span = if vk == K.AstExprLocal then localFuncsById[nodes[valId]["local"]] else nil
							if span == nil then
								local vn = identNameOf(arena, valId)
								if vn then span = localFuncsByName[vn] end
							end
							if span ~= nil then addExport(fieldName, fieldName, span.startLine, span.endLine) end
						end
					end
				end
			end
		end
	end

	table.sort(exports, function(a, b)
		if a.startLine ~= b.startLine then return a.startLine < b.startLine end
		return a.name < b.name
	end)

	return exports
end

function AuditExtract.extract(parsed: any): { [string]: any }
	local arena = parsed.arena
	local nodes = arena.nodes
	local kinds = arena.kinds
	local starts = arena.starts
	local finishes = arena.finishes
	local listFirsts = arena.listFirsts
	local listCounts = arena.listCounts
	local listValues = arena.listValues
	local symbols = arena.symbols

	local tautologies: { any } = {}
	local remotes: { any } = {}
	local identSet: { [string]: boolean } = {}
	local stringSet: { [string]: boolean } = {}
	local reqStemSet: { [string]: boolean } = {}

	local function recordIdent(name: string?)
		if name and #name > 0 then identSet[name] = true end
	end

	local walkStat: (id: number, inThrows: boolean) -> ()
	local walkExpr: (id: number, inThrows: boolean, valueConsumed: boolean) -> ()

	local function walkBlock(blockId: number, inThrows: boolean)
		if blockId == 0 then return end
		if kinds[blockId] ~= K.AstStatBlock then
			walkStat(blockId, inThrows)
			return
		end
		local body = nodes[blockId].body
		if body == 0 then return end
		local first = listFirsts[body]
		local count = listCounts[body]
		for i = first, first + count - 1 do
			walkStat(listValues[i], inThrows)
		end
	end

	local function walkExprList(listId: number, inThrows: boolean, valueConsumed: boolean)
		if listId == 0 then return end
		local first = listFirsts[listId]
		local count = listCounts[listId]
		for i = first, first + count - 1 do
			walkExpr(listValues[i], inThrows, valueConsumed)
		end
	end

	local function walkFunction(fnId: number, inThrows: boolean)
		if fnId == 0 then return end
		local fn = nodes[fnId]
		local args = fn.args
		if args ~= 0 then
			local first = listFirsts[args]
			local count = listCounts[args]
			for i = first, first + count - 1 do
				local b = arena.bindings[listValues[i]]
				if b then recordIdent(symbols[b.name]) end
			end
		end
		walkBlock(fn.body, inThrows)
	end

	walkExpr = function(id: number, inThrows: boolean, valueConsumed: boolean)
		if id == 0 then return end
		local k = kinds[id]
		local n = nodes[id]
		if k == K.AstExprGroup or k == K.AstExprTypeAssertion or k == K.AstExprInstantiate then
			walkExpr(n.expr, inThrows, valueConsumed)
		elseif k == K.AstExprGlobal then
			recordIdent(symbols[n.name])
		elseif k == K.AstExprLocal then
			local b = arena.bindings[n["local"]]
			if b then recordIdent(symbols[b.name]) end
		elseif k == K.AstExprConstantString then
			stringSet[n.value] = true
		elseif k == K.AstExprUnary then
			walkExpr(n.expr, inThrows, true)
		elseif k == K.AstExprBinary then
			walkExpr(n.left, inThrows, true)
			walkExpr(n.right, inThrows, true)
		elseif k == K.AstExprIndexName then
			recordIdent(symbols[n.index])
			walkExpr(n.expr, inThrows, true)
		elseif k == K.AstExprIndexExpr then
			walkExpr(n.expr, inThrows, true)
			walkExpr(n.index, inThrows, true)
		elseif k == K.AstExprIfElse then
			walkExpr(n.condition, inThrows, true)
			walkExpr(n.trueExpr, inThrows, true)
			walkExpr(n.falseExpr, inThrows, true)
		elseif k == K.AstExprInterpString or k == K.AstExprError then
			walkExprList(n.expressions, inThrows, true)
		elseif k == K.AstExprFunction then
			walkFunction(id, inThrows)
		elseif k == K.AstExprTable then
			local items = n.items
			if items ~= 0 then
				local first = listFirsts[items]
				local count = listCounts[items]
				for i = first, first + count - 1 do
					local item = listValues[i]
					if item.kind == "Record" and item.key ~= 0 then
						recordIdent(nodes[item.key].value)
					elseif item.kind == "General" and item.key ~= 0 then
						walkExpr(item.key, inThrows, true)
					end
					walkExpr(item.value, inThrows, true)
				end
			end
		elseif k == K.AstExprCall then
			local fId = Util.unwrapGroup(arena, n.func)
			local argsList = n.args
			local argCount = if argsList ~= 0 then listCounts[argsList] else 0
			local argFirst = if argsList ~= 0 then listFirsts[argsList] else 0

			-- 1. Remote handler detection: `.OnServerEvent:Connect(...)` / `:Once(...)`
			if n.self and fId ~= 0 and kinds[fId] == K.AstExprIndexName then
				local fNode = nodes[fId]
				local method = symbols[fNode.index]
				if method == "Connect" or method == "Once" then
					local recvId = Util.unwrapGroup(arena, fNode.expr)
					if recvId ~= 0 and kinds[recvId] == K.AstExprIndexName then
						local rNode = nodes[recvId]
						if symbols[rNode.index] == "OnServerEvent" then
							local handlerName = ""
							if argCount >= 1 then
								local arg1 = Util.unwrapGroup(arena, listValues[argFirst])
								if arg1 ~= 0 then handlerName = identNameOf(arena, arg1) or "" end
							end
							remotes[#remotes + 1] = {
								line = Util.lineOf(parsed, rNode.indexStart or starts[recvId]),
								kind = "OnServerEvent",
								remote = tailIdentName(arena, rNode.expr),
								handler = handlerName,
							}
						end
					end
				end
			end

			-- 2. Spec require stems for `_spec_coverage_index`
			if not n.self and fId ~= 0 and argCount >= 1 and identNameOf(arena, fId) == "require" then
				local arg1 = Util.unwrapGroup(arena, listValues[argFirst])
				if arg1 ~= 0 and kinds[arg1] == K.AstExprConstantString then
					local stem = extractReqStem(nodes[arg1].value)
					if stem then reqStemSet[stem] = true end
				end
			end

			-- 3. Tautological assertion detection
			local parts = if fId ~= 0 then extractCalleeParts(arena, fId) else nil
			local childInThrows = inThrows
			if parts ~= nil then
				local method = parts[#parts]
				local hasAssertReceiver = #parts >= 2 and ASSERT_RECEIVERS[parts[#parts - 1]] == true
				if THROWS_METHODS[method] and (#parts == 1 or hasAssertReceiver) then childInThrows = true end

				if not inThrows then
					local isAssertFn = #parts == 1 and (method == "assert" or method == "sert")
					if hasAssertReceiver or isAssertFn then
						local line = Util.lineOf(parsed, starts[fId])
						local callLabel = table.concat(parts, ".")
						if hasAssertReceiver and EQ_METHODS[method] and argCount >= 2 then
							local a0 = listValues[argFirst]
							local a1 = listValues[argFirst + 1]
							local s0 = exprSig(arena, a0)
							local s1 = exprSig(arena, a1)
							local sameSpan = s0 ~= nil and s0 == s1 and not exprHasCall(arena, a0)
							local n0 = numericConstantOf(arena, a0)
							local n1 = numericConstantOf(arena, a1)
							local sameNum = n0 ~= nil and n1 ~= nil and n0 == n1
							if sameSpan or sameNum then
								tautologies[#tautologies + 1] = {
									line = line,
									kind = "tautology-eq",
									call = callLabel,
									lhsStart = starts[a0],
									lhsFinish = finishes[a0],
									rhsStart = starts[a1],
									rhsFinish = finishes[a1],
								}
							end
						elseif ((hasAssertReceiver and OK_METHODS[method]) or isAssertFn) and argCount >= 1 then
							local a0 = listValues[argFirst]
							if not valueConsumed and isTruthyLiteral(arena, a0) then
								tautologies[#tautologies + 1] = {
									line = line,
									kind = "tautology-ok",
									call = callLabel,
									lhsStart = starts[a0],
									lhsFinish = finishes[a0],
								}
							end
						elseif hasAssertReceiver and DOES_NOT_THROW_METHODS[method] and argCount >= 1 then
							if isEmptyFnCallback(arena, listValues[argFirst]) then
								tautologies[#tautologies + 1] = {
									line = line,
									kind = "tautology-does-not-throw",
									call = callLabel,
								}
							end
						elseif hasAssertReceiver and NE_METHODS[method] and argCount >= 2 then
							local a0 = listValues[argFirst]
							local a1 = listValues[argFirst + 1]
							if
								(isNilLiteral(arena, a1) and isNonNilLiteral(arena, a0))
								or (isNilLiteral(arena, a0) and isNonNilLiteral(arena, a1))
							then
								tautologies[#tautologies + 1] = {
									line = line,
									kind = "tautology-ne-nil",
									call = callLabel,
									lhsStart = starts[a0],
									lhsFinish = finishes[a0],
									rhsStart = starts[a1],
									rhsFinish = finishes[a1],
								}
							end
						end
					end
				end
			end

			walkExpr(n.func, inThrows, true)
			walkExprList(argsList, childInThrows, true)
		end
	end

	walkStat = function(id: number, inThrows: boolean)
		if id == 0 then return end
		local k = kinds[id]
		local n = nodes[id]
		if k == K.AstStatBlock then
			walkBlock(id, inThrows)
		elseif k == K.AstStatLocal then
			local varsList = n.vars
			if varsList ~= 0 then
				local vf = listFirsts[varsList]
				local vc = listCounts[varsList]
				for i = vf, vf + vc - 1 do
					local b = arena.bindings[listValues[i]]
					if b then recordIdent(symbols[b.name]) end
				end
			end
			walkExprList(n.values, inThrows, true)
		elseif k == K.AstStatAssign then
			local varsList = n.vars
			local valsList = n.values
			if varsList ~= 0 and valsList ~= 0 then
				local vf = listFirsts[varsList]
				local vc = listCounts[varsList]
				local ef = listFirsts[valsList]
				local ec = listCounts[valsList]
				for i = 0, math.min(vc, ec) - 1 do
					local lhsId = Util.unwrapGroup(arena, listValues[vf + i])
					local rhsId = Util.unwrapGroup(arena, listValues[ef + i])
					if lhsId ~= 0 and kinds[lhsId] == K.AstExprIndexName then
						local lNode = nodes[lhsId]
						if symbols[lNode.index] == "OnServerInvoke" then
							if rhsId ~= 0 and kinds[rhsId] ~= K.AstExprConstantNil then
								remotes[#remotes + 1] = {
									line = Util.lineOf(parsed, lNode.indexStart or starts[lhsId]),
									kind = "OnServerInvoke",
									remote = tailIdentName(arena, lNode.expr),
									handler = identNameOf(arena, rhsId) or "",
								}
							end
						end
					end
				end
			end
			walkExprList(varsList, inThrows, true)
			walkExprList(valsList, inThrows, true)
		elseif k == K.AstStatCompoundAssign then
			walkExpr(n.var, inThrows, true)
			walkExpr(n.value, inThrows, true)
		elseif k == K.AstStatReturn then
			walkExprList(n.list, inThrows, false)
		elseif k == K.AstStatExpr then
			walkExpr(n.expr, inThrows, false)
		elseif k == K.AstStatIf then
			walkExpr(n.condition, inThrows, true)
			walkBlock(n.thenbody, inThrows)
			if n.elsebody ~= 0 then walkStat(n.elsebody, inThrows) end
		elseif k == K.AstStatWhile then
			walkExpr(n.condition, inThrows, true)
			walkBlock(n.body, inThrows)
		elseif k == K.AstStatRepeat then
			walkBlock(n.body, inThrows)
			walkExpr(n.condition, inThrows, true)
		elseif k == K.AstStatFor then
			local b = arena.bindings[n.var]
			if b then recordIdent(symbols[b.name]) end
			walkExpr(n.from, inThrows, true)
			walkExpr(n.to, inThrows, true)
			walkExpr(n.step, inThrows, true)
			walkBlock(n.body, inThrows)
		elseif k == K.AstStatForIn then
			local varsList = n.vars
			if varsList ~= 0 then
				local vf = listFirsts[varsList]
				local vc = listCounts[varsList]
				for i = vf, vf + vc - 1 do
					local b = arena.bindings[listValues[i]]
					if b then recordIdent(symbols[b.name]) end
				end
			end
			walkExprList(n.values, inThrows, true)
			walkBlock(n.body, inThrows)
		elseif k == K.AstStatFunction then
			walkExpr(n.name, inThrows, true)
			walkFunction(n.func, inThrows)
		elseif k == K.AstStatLocalFunction then
			local b = arena.bindings[n.name]
			if b then recordIdent(symbols[b.name]) end
			walkFunction(n.func, inThrows)
		elseif k == K.AstStatClass then
			walkExpr(n.super, inThrows, true)
			local members = n.members
			if members ~= 0 then
				local first = listFirsts[members]
				local count = listCounts[members]
				for i = first, first + count - 1 do
					local mId = listValues[i]
					if kinds[mId] == K.AstClassMethod then walkFunction(nodes[mId]["function"], inThrows) end
				end
			end
		elseif k == K.AstStatError then
			walkExprList(n.expressions, inThrows, true)
			local stmts = n.statements
			if stmts ~= 0 then
				local first = listFirsts[stmts]
				local count = listCounts[stmts]
				for i = first, first + count - 1 do
					walkStat(listValues[i], inThrows)
				end
			end
		end
	end

	walkBlock(parsed.root, false)

	return {
		tautologies = tautologies,
		remotes = remotes,
		exports = extractExports(parsed),
		specIndex = {
			idents = sortedKeys(identSet),
			strings = sortedKeys(stringSet),
			reqStems = sortedKeys(reqStemSet),
		},
	}
end

return table.freeze(AuditExtract)

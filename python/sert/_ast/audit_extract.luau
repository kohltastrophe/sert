--!strict
-- Extracts static audit metadata (tautologies, remote handlers, module exports, spec coverage index).

local Arena = require("../_ouro/Arena")
local Util = require("./util")
local K = Arena.Kinds

local AuditExtract = {}
local EQ_METHODS = { eq = true, equals = true, equal = true, deepEq = true, deepEqual = true, strictEq = true }
local NE_METHODS = { ne = true, notEq = true, notEqual = true }
local OK_METHODS = { ok = true, truthy = true }
local ASSERT_RECEIVERS = { sert = true, t = true, expect = true, assert = true }
local THROWS_METHODS = { throws = true, throwsAsync = true, rejects = true }
local DOES_NOT_THROW_METHODS = { doesNotThrow = true, notThrows = true }
local TRUTHY_KINDS = {
	[K.AstExprConstantNumber] = true,
	[K.AstExprConstantString] = true,
	[K.AstExprInterpString] = true,
	[K.AstExprTable] = true,
	[K.AstExprFunction] = true,
}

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
			local name = Util.identNameOf(arena, cur)
			if name == nil then return nil end
			parts[#parts + 1] = name
			break
		else
			return nil
		end
	end
	if #parts == 0 then return nil end
	for i = 1, bit32.rshift(#parts, 1) do
		parts[i], parts[#parts - i + 1] = parts[#parts - i + 1], parts[i]
	end
	return parts
end

local function tailIdentName(arena: any, id: number): string
	local cur = Util.unwrapGroup(arena, id)
	if cur == 0 then return "" end
	return if arena.kinds[cur] == K.AstExprIndexName
		then (arena.symbols[arena.nodes[cur].index] or "")
		else (Util.identNameOf(arena, cur) or "")
end

local function isNilLiteral(arena: any, id: number): boolean
	id = Util.unwrapGroup(arena, id)
	return id ~= 0 and arena.kinds[id] == K.AstExprConstantNil
end

local function isNonNilLiteral(arena: any, id: number): boolean
	id = Util.unwrapGroup(arena, id)
	if id == 0 then return false end
	local k = arena.kinds[id]
	if TRUTHY_KINDS[k] or k == K.AstExprConstantBool then return true end
	if k == K.AstExprUnary then
		local op = arena.nodes[id].op
		return op == "Not" or ((op == "Minus" or op == "Len") and isNonNilLiteral(arena, arena.nodes[id].expr))
	end
	return false
end

local function isTruthyLiteral(arena: any, id: number): boolean
	id = Util.unwrapGroup(arena, id)
	if id == 0 then return false end
	local k = arena.kinds[id]
	if TRUTHY_KINDS[k] then return true end
	if k == K.AstExprConstantBool then return arena.nodes[id].value == true end
	if k == K.AstExprUnary then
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
	local k, val: number? = arena.kinds[id], nil
	if k == K.AstExprConstantNumber then
		val = arena.nodes[id].value
	elseif k == K.AstExprUnary and arena.nodes[id].op == "Minus" then
		local inner = Util.unwrapGroup(arena, arena.nodes[id].expr)
		if inner ~= 0 and arena.kinds[inner] == K.AstExprConstantNumber then val = -arena.nodes[inner].value end
	end
	return if val ~= nil and val == val and math.abs(val) ~= math.huge then val else nil
end

local function exprHasCall(arena: any, exprId: number): boolean
	local found = false
	Util.makeWalker(arena, {
		onFn = function() return false end,
		onExpr = function(_id: number, k: number)
			if found or k == K.AstExprCall then
				found = true
				return false
			end
			return nil
		end,
	}).expr(exprId)
	return found
end

local function exprSig(arena: any, id: number): string?
	id = Util.unwrapGroup(arena, id)
	if id == 0 then return nil end
	local k, n, symbols = arena.kinds[id], arena.nodes[id], arena.symbols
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
	elseif k == K.AstExprGlobal or k == K.AstExprLocal then
		return "id:" .. (Util.identNameOf(arena, id) or "")
	elseif k == K.AstExprTypeAssertion then
		return exprSig(arena, n.expr)
	elseif k == K.AstExprUnary then
		local inner = exprSig(arena, n.expr)
		return if inner then "u:" .. tostring(n.op) .. "(" .. inner .. ")" else nil
	elseif k == K.AstExprBinary then
		local l, r = exprSig(arena, n.left), exprSig(arena, n.right)
		return if l and r then "bin:" .. tostring(n.op) .. "(" .. l .. "," .. r .. ")" else nil
	elseif k == K.AstExprIndexName then
		local base = exprSig(arena, n.expr)
		return if base then "idx:" .. base .. tostring(n.op) .. (symbols[n.index] or "") else nil
	elseif k == K.AstExprIndexExpr then
		local base, idx = exprSig(arena, n.expr), exprSig(arena, n.index)
		return if base and idx then "ix:" .. base .. "[" .. idx .. "]" else nil
	elseif k == K.AstExprIfElse then
		local c, t, f = exprSig(arena, n.condition), exprSig(arena, n.trueExpr), exprSig(arena, n.falseExpr)
		return if c and t and f then "if(" .. c .. "," .. t .. "," .. f .. ")" else nil
	elseif k == K.AstExprTable then
		if n.items == 0 then return "{}" end
		local parts: { string }, f = {}, arena.listFirsts[n.items]
		for i = f, f + arena.listCounts[n.items] - 1 do
			local item = arena.listValues[i]
			local v = exprSig(arena, item.value)
			if v == nil then return nil end
			if item.kind == "List" then
				parts[#parts + 1] = "L:" .. v
			elseif item.kind == "Record" then
				parts[#parts + 1] = "R:" .. tostring(arena.nodes[item.key].value) .. "=" .. v
			else
				local ks = exprSig(arena, item.key)
				if ks == nil then return nil end
				parts[#parts + 1] = "G:" .. ks .. "=" .. v
			end
		end
		return "{" .. table.concat(parts, ";") .. "}"
	elseif k == K.AstExprInterpString then
		local parts: { string } = {}
		if n.strings ~= 0 then
			local sf = arena.listFirsts[n.strings]
			for i = sf, sf + arena.listCounts[n.strings] - 1 do
				parts[#parts + 1] = "S:" .. tostring(arena.listValues[i])
			end
		end
		if n.expressions ~= 0 then
			local ef = arena.listFirsts[n.expressions]
			for i = ef, ef + arena.listCounts[n.expressions] - 1 do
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
	local s = string.gsub(string.gsub(raw, "\\", "/"), "%.luau?$", "")
	local tail = string.match(s, "([A-Za-z0-9_.-]+)$")
	return if tail then string.lower(tail) else nil
end

local function extractExports(parsed: any): { any }
	local arena, root = parsed.arena, parsed.root
	local nodes, kinds, starts, finishes, symbols =
		arena.nodes, arena.kinds, arena.starts, arena.finishes, arena.symbols
	local listFirsts, listCounts, listValues = arena.listFirsts, arena.listCounts, arena.listValues
	if root == 0 or kinds[root] ~= K.AstStatBlock or nodes[root].body == 0 then return {} end

	local namedExports: { any }, aliasAssigns: { any }, returnTables: { number }, returnedNames: { string } =
		{}, {}, {}, {}
	local localFuncsById: { [number]: { number } }, localFuncsByName: { [string]: { number } } = {}, {}

	local function recordLocalFn(bId: number, startOff: number, endOff: number)
		local span = { Util.lineOf(parsed, startOff), Util.lineOf(parsed, endOff) }
		localFuncsById[bId] = span
		local b = arena.bindings[bId]
		if b and symbols[b.name] then localFuncsByName[symbols[b.name]] = span end
	end

	local function resolveModField(id: number): (string?, string?)
		local idxId = Util.unwrapGroup(arena, id)
		if idxId == 0 or kinds[idxId] ~= K.AstExprIndexName then return nil, nil end
		local idxNode = nodes[idxId]
		local recvId = Util.unwrapGroup(arena, idxNode.expr)
		return if recvId ~= 0 then Util.identNameOf(arena, recvId) else nil, symbols[idxNode.index]
	end

	local body = nodes[root].body
	for idx = listFirsts[body], listFirsts[body] + listCounts[body] - 1 do
		local stId = listValues[idx]
		local k, n = kinds[stId], nodes[stId]
		if k == K.AstStatLocalFunction then
			recordLocalFn(n.name, starts[stId], finishes[stId])
		elseif k == K.AstStatLocal and n.vars ~= 0 and n.values ~= 0 then
			local vf, ef = listFirsts[n.vars], listFirsts[n.values]
			for i = 0, math.min(listCounts[n.vars], listCounts[n.values]) - 1 do
				local valId = Util.unwrapGroup(arena, listValues[ef + i])
				if valId ~= 0 and kinds[valId] == K.AstExprFunction then
					recordLocalFn(listValues[vf + i], starts[stId], finishes[valId])
				end
			end
		elseif k == K.AstStatFunction then
			local modName, fnName = resolveModField(n.name)
			if modName and fnName then
				namedExports[#namedExports + 1] = {
					mod = modName,
					name = fnName,
					s = Util.lineOf(parsed, starts[stId]),
					e = Util.lineOf(parsed, finishes[stId]),
				}
			end
		elseif k == K.AstStatAssign and n.vars ~= 0 and n.values ~= 0 then
			local vf, ef = listFirsts[n.vars], listFirsts[n.values]
			for i = 0, math.min(listCounts[n.vars], listCounts[n.values]) - 1 do
				local lhsId, rhsId =
					Util.unwrapGroup(arena, listValues[vf + i]), Util.unwrapGroup(arena, listValues[ef + i])
				local modName, fnName = resolveModField(lhsId)
				if modName and fnName and rhsId ~= 0 then
					local rk = kinds[rhsId]
					if rk == K.AstExprFunction then
						namedExports[#namedExports + 1] = {
							mod = modName,
							name = fnName,
							s = Util.lineOf(parsed, starts[lhsId]),
							e = Util.lineOf(parsed, finishes[rhsId]),
						}
					elseif rk == K.AstExprLocal or rk == K.AstExprGlobal then
						aliasAssigns[#aliasAssigns + 1] = {
							mod = modName,
							name = fnName,
							tid = if rk == K.AstExprLocal then nodes[rhsId]["local"] else nil,
							tname = Util.identNameOf(arena, rhsId),
						}
					end
				end
			end
		elseif k == K.AstStatReturn and n.list ~= 0 and listCounts[n.list] >= 1 then
			local ret = Util.unwrapGroup(arena, listValues[listFirsts[n.list]])
			if ret ~= 0 then
				local rk = kinds[ret]
				if rk == K.AstExprLocal or rk == K.AstExprGlobal then
					local rn = Util.identNameOf(arena, ret)
					if rn then returnedNames[#returnedNames + 1] = rn end
				elseif rk == K.AstExprTable then
					returnTables[#returnTables + 1] = ret
				elseif rk == K.AstExprCall and nodes[ret].args ~= 0 and listCounts[nodes[ret].args] >= 1 then
					local arg1 = Util.unwrapGroup(arena, listValues[listFirsts[nodes[ret].args]])
					local rn = if arg1 ~= 0 then Util.identNameOf(arena, arg1) else nil
					if rn then returnedNames[#returnedNames + 1] = rn end
				end
			end
		end
	end

	local activeMods: { [string]: boolean }, exports: { any }, seenSpans: { [string]: boolean } = {}, {}, {}
	for _, rn in returnedNames do
		activeMods[rn] = true
	end
	if #returnedNames == 0 and #namedExports > 0 then activeMods[namedExports[1].mod] = true end

	local function addExport(label: string, dedupName: string, s: number, e: number)
		local key = `{dedupName}:{s}:{e}`
		if not seenSpans[key] then
			seenSpans[key] = true
			exports[#exports + 1] = { name = label, startLine = s, endLine = e }
		end
	end
	local function resolveAlias(tid: number?, tname: string?): { number }?
		return (if tid ~= nil then localFuncsById[tid] else nil)
			or (if tname ~= nil then localFuncsByName[tname] else nil)
	end

	for _, it in namedExports do
		if activeMods[it.mod] then addExport(`{it.mod}.{it.name}`, it.name, it.s, it.e) end
	end
	for _, it in aliasAssigns do
		if activeMods[it.mod] then
			local sp = resolveAlias(it.tid, it.tname)
			if sp then addExport(`{it.mod}.{it.name}`, it.name, sp[1], sp[2]) end
		end
	end
	for _, tblId in returnTables do
		local items = nodes[tblId].items
		if items ~= 0 then
			for j = listFirsts[items], listFirsts[items] + listCounts[items] - 1 do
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
							local sp = resolveAlias(
								if vk == K.AstExprLocal then nodes[valId]["local"] else nil,
								Util.identNameOf(arena, valId)
							)
							if sp then addExport(fieldName, fieldName, sp[1], sp[2]) end
						end
					end
				end
			end
		end
	end

	table.sort(
		exports,
		function(a, b) return if a.startLine ~= b.startLine then a.startLine < b.startLine else a.name < b.name end
	)
	return exports
end

function AuditExtract.extract(parsed: any): { [string]: any }
	local arena = parsed.arena
	local nodes, kinds, starts, finishes, symbols =
		arena.nodes, arena.kinds, arena.starts, arena.finishes, arena.symbols
	local listFirsts, listCounts, listValues = arena.listFirsts, arena.listCounts, arena.listValues
	local tautologies: { any }, remotes: { any } = {}, {}
	local identSet: { [string]: boolean }, stringSet: { [string]: boolean }, reqStemSet: { [string]: boolean } =
		{}, {}, {}

	local function recordIdent(name: string?)
		if name and #name > 0 then identSet[name] = true end
	end
	local function recordBindings(listId: number)
		if listId == 0 then return end
		for i = listFirsts[listId], listFirsts[listId] + listCounts[listId] - 1 do
			local b = arena.bindings[listValues[i]]
			if b then recordIdent(symbols[b.name]) end
		end
	end

	-- ctx bitflags: bit 0 (1) = inThrows, bit 1 (2) = valueConsumed
	Util.walkAst(arena, parsed.root, {
		onFn = function(fnId: number, ctx: number)
			recordBindings(nodes[fnId].args)
			return true, bit32.band(ctx, 1)
		end,
		onExpr = function(id: number, k: number, n: any, ctx: number, walk: any)
			local inThrows, valueConsumed, consumedCtx =
				bit32.band(ctx, 1) ~= 0, bit32.band(ctx, 2) ~= 0, bit32.bor(ctx, 2)
			if k == K.AstExprGroup or k == K.AstExprTypeAssertion or k == K.AstExprInstantiate then
				return true, ctx
			elseif k == K.AstExprGlobal or k == K.AstExprLocal then
				recordIdent(Util.identNameOf(arena, id))
				return false
			elseif k == K.AstExprConstantString then
				stringSet[n.value] = true
				return false
			elseif k == K.AstExprIndexName then
				recordIdent(symbols[n.index])
				return true, consumedCtx
			elseif k == K.AstExprTable then
				if n.items ~= 0 then
					for i = listFirsts[n.items], listFirsts[n.items] + listCounts[n.items] - 1 do
						local item = listValues[i]
						if item.kind == "Record" and item.key ~= 0 then recordIdent(nodes[item.key].value) end
					end
				end
				return true, consumedCtx
			elseif k == K.AstExprCall then
				local fId = Util.unwrapGroup(arena, n.func)
				local argCount = if n.args ~= 0 then listCounts[n.args] else 0
				local argFirst = if n.args ~= 0 then listFirsts[n.args] else 0
				if n.self and fId ~= 0 and kinds[fId] == K.AstExprIndexName then
					local fNode = nodes[fId]
					local method = symbols[fNode.index]
					if method == "Connect" or method == "Once" then
						local recvId = Util.unwrapGroup(arena, fNode.expr)
						if
							recvId ~= 0
							and kinds[recvId] == K.AstExprIndexName
							and symbols[nodes[recvId].index] == "OnServerEvent"
						then
							local rNode, arg1 =
								nodes[recvId],
								if argCount >= 1 then Util.unwrapGroup(arena, listValues[argFirst]) else 0
							remotes[#remotes + 1] = {
								line = Util.lineOf(parsed, rNode.indexStart or starts[recvId]),
								kind = "OnServerEvent",
								remote = tailIdentName(arena, rNode.expr),
								handler = if arg1 ~= 0 then (Util.identNameOf(arena, arg1) or "") else "",
							}
						end
					end
				end
				if not n.self and fId ~= 0 and argCount >= 1 and Util.identNameOf(arena, fId) == "require" then
					local arg1 = Util.unwrapGroup(arena, listValues[argFirst])
					if arg1 ~= 0 and kinds[arg1] == K.AstExprConstantString then
						local stem = extractReqStem(nodes[arg1].value)
						if stem then reqStemSet[stem] = true end
					end
				end
				local parts, childCtx = if fId ~= 0 then extractCalleeParts(arena, fId) else nil, consumedCtx
				if parts ~= nil then
					local method = parts[#parts]
					local hasRecv = #parts >= 2 and ASSERT_RECEIVERS[parts[#parts - 1]] == true
					if THROWS_METHODS[method] and (#parts == 1 or hasRecv) then childCtx = 3 end
					local isAssertFn = #parts == 1 and (method == "assert" or method == "sert")
					if not inThrows and (hasRecv or isAssertFn) then
						local line, label = Util.lineOf(parsed, starts[fId]), table.concat(parts, ".")
						if hasRecv and EQ_METHODS[method] and argCount >= 2 then
							local a0, a1 = listValues[argFirst], listValues[argFirst + 1]
							local s0, s1, n0, n1 =
								exprSig(arena, a0),
								exprSig(arena, a1),
								numericConstantOf(arena, a0),
								numericConstantOf(arena, a1)
							if
								(s0 ~= nil and s0 == s1 and not exprHasCall(arena, a0))
								or (n0 ~= nil and n1 ~= nil and n0 == n1)
							then
								tautologies[#tautologies + 1] = {
									line = line,
									kind = "tautology-eq",
									call = label,
									lhsStart = starts[a0],
									lhsFinish = finishes[a0],
									rhsStart = starts[a1],
									rhsFinish = finishes[a1],
								}
							end
						elseif
							((hasRecv and OK_METHODS[method]) or isAssertFn)
							and argCount >= 1
							and not valueConsumed
							and isTruthyLiteral(arena, listValues[argFirst])
						then
							local a0 = listValues[argFirst]
							tautologies[#tautologies + 1] = {
								line = line,
								kind = "tautology-ok",
								call = label,
								lhsStart = starts[a0],
								lhsFinish = finishes[a0],
							}
						elseif
							hasRecv
							and DOES_NOT_THROW_METHODS[method]
							and argCount >= 1
							and isEmptyFnCallback(arena, listValues[argFirst])
						then
							tautologies[#tautologies + 1] =
								{ line = line, kind = "tautology-does-not-throw", call = label }
						elseif hasRecv and NE_METHODS[method] and argCount >= 2 then
							local a0, a1 = listValues[argFirst], listValues[argFirst + 1]
							if
								(isNilLiteral(arena, a1) and isNonNilLiteral(arena, a0))
								or (isNilLiteral(arena, a0) and isNonNilLiteral(arena, a1))
							then
								tautologies[#tautologies + 1] = {
									line = line,
									kind = "tautology-ne-nil",
									call = label,
									lhsStart = starts[a0],
									lhsFinish = finishes[a0],
									rhsStart = starts[a1],
									rhsFinish = finishes[a1],
								}
							end
						end
					end
				end
				walk.expr(n.func, consumedCtx)
				walk.exprList(n.args, childCtx)
				return false
			end
			return true, consumedCtx
		end,
		onStat = function(_id: number, k: number, n: any, ctx: number)
			local base, consumed = bit32.band(ctx, 1), bit32.bor(bit32.band(ctx, 1), 2)
			if k == K.AstStatLocal or k == K.AstStatForIn then
				recordBindings(n.vars)
			elseif k == K.AstStatFor or k == K.AstStatLocalFunction then
				local b = arena.bindings[if k == K.AstStatFor then n.var else n.name]
				if b then recordIdent(symbols[b.name]) end
			elseif k == K.AstStatAssign and n.vars ~= 0 and n.values ~= 0 then
				local vf, ef = listFirsts[n.vars], listFirsts[n.values]
				for i = 0, math.min(listCounts[n.vars], listCounts[n.values]) - 1 do
					local lhsId, rhsId =
						Util.unwrapGroup(arena, listValues[vf + i]), Util.unwrapGroup(arena, listValues[ef + i])
					if
						lhsId ~= 0
						and kinds[lhsId] == K.AstExprIndexName
						and symbols[nodes[lhsId].index] == "OnServerInvoke"
						and rhsId ~= 0
						and kinds[rhsId] ~= K.AstExprConstantNil
					then
						local lNode = nodes[lhsId]
						remotes[#remotes + 1] = {
							line = Util.lineOf(parsed, lNode.indexStart or starts[lhsId]),
							kind = "OnServerInvoke",
							remote = tailIdentName(arena, lNode.expr),
							handler = Util.identNameOf(arena, rhsId) or "",
						}
					end
				end
			end
			local exprCtx = if k == K.AstStatReturn or k == K.AstStatExpr then base else consumed
			return true, exprCtx, base
		end,
	}, 0)

	return {
		tautologies = tautologies,
		remotes = remotes,
		exports = extractExports(parsed),
		specIndex = {
			idents = Util.sortedKeys(identSet),
			strings = Util.sortedKeys(stringSet),
			reqStems = Util.sortedKeys(reqStemSet),
		},
	}
end

return table.freeze(AuditExtract)

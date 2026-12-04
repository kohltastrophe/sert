--!strict
-- Ouro arena extractor for `sert mutate`: emits compact, exact byte-span mutation site descriptors.

local Arena = require("../_ouro/Arena")
local Util = require("./util")
local K = Arena.Kinds

local MutateExtract = {}

local REL_OPS: { [string]: string } = {
	CompareEq = "==",
	CompareNe = "~=",
	CompareLt = "<",
	CompareLe = "<=",
	CompareGt = ">",
	CompareGe = ">=",
}

local ARITH_OPS: { [string]: string } = {
	Add = "+",
	Sub = "-",
	Mul = "*",
	Div = "/",
	FloorDiv = "//",
	Mod = "%",
}

local LOGIC_OPS: { [string]: string } = {
	And = "and",
	Or = "or",
}

local COMPOUND_OPS: { [string]: string } = {
	Add = "+=",
	Sub = "-=",
	Mul = "*=",
	Div = "/=",
	FloorDiv = "//=",
	Mod = "%=",
	Pow = "^=",
	Concat = "..=",
}

local MATH_FNS: { [string]: boolean } = {
	min = true,
	max = true,
	floor = true,
	ceil = true,
}

local function isRemoteConnectCall(arena: any, callId: number): boolean
	local nodes = arena.nodes
	local kinds = arena.kinds
	local symbols = arena.symbols
	local call = nodes[callId]
	if not call.self then return false end
	local fnId = Util.unwrapGroup(arena, call.func)
	if fnId == 0 or kinds[fnId] ~= K.AstExprIndexName then return false end
	local fnNode = nodes[fnId]
	local methodName = symbols[fnNode.index]
	if methodName ~= "Connect" and methodName ~= "Once" then return false end
	local recvId = Util.unwrapGroup(arena, fnNode.expr)
	if recvId == 0 or kinds[recvId] ~= K.AstExprIndexName then return false end
	return symbols[nodes[recvId].index] == "OnServerEvent"
end

local function isOnServerInvokeTarget(arena: any, lhsId: number): boolean
	local id = Util.unwrapGroup(arena, lhsId)
	if id == 0 or arena.kinds[id] ~= K.AstExprIndexName then return false end
	local node = arena.nodes[id]
	return node.op == "." and arena.symbols[node.index] == "OnServerInvoke"
end

local function isTypeCheckCall(arena: any, id: number): boolean
	local unwrapped = Util.unwrapGroup(arena, id)
	if unwrapped == 0 or arena.kinds[unwrapped] ~= K.AstExprCall then return false end
	local call = arena.nodes[unwrapped]
	if call.self or call.args == 0 or arena.listCounts[call.args] < 1 then return false end
	local fnId = Util.unwrapGroup(arena, call.func)
	if fnId == 0 or arena.kinds[fnId] ~= K.AstExprGlobal then return false end
	local fnName = arena.symbols[arena.nodes[fnId].name]
	return fnName == "type" or fnName == "typeof"
end

local function isStringLiteral(arena: any, id: number): boolean
	local unwrapped = Util.unwrapGroup(arena, id)
	return unwrapped ~= 0 and arena.kinds[unwrapped] == K.AstExprConstantString
end

local function isDefensiveLenNonNeg(arena: any, op: string, leftId: number, rightId: number): boolean
	local lhs = Util.unwrapGroup(arena, leftId)
	local rhs = Util.unwrapGroup(arena, rightId)
	if lhs == 0 or rhs == 0 then return false end
	local nodes = arena.nodes
	local kinds = arena.kinds
	if op == "CompareGe" then
		return kinds[lhs] == K.AstExprUnary
			and nodes[lhs].op == "Len"
			and kinds[rhs] == K.AstExprConstantNumber
			and nodes[rhs].value == 0
	elseif op == "CompareLe" then
		return kinds[lhs] == K.AstExprConstantNumber
			and nodes[lhs].value == 0
			and kinds[rhs] == K.AstExprUnary
			and nodes[rhs].op == "Len"
	end
	return false
end

local function isTrivialNilGuardRhs(arena: any, id: number): boolean
	local unwrapped = Util.unwrapGroup(arena, id)
	if unwrapped == 0 then return false end
	local k = arena.kinds[unwrapped]
	if k == K.AstExprConstantNil then return true end
	return k == K.AstExprConstantBool and arena.nodes[unwrapped].value == false
end

local function isOffByOneTarget(arena: any, innerId: number): boolean
	local id = Util.unwrapGroup(arena, innerId)
	if id == 0 then return false end
	local k = arena.kinds[id]
	return k == K.AstExprLocal
		or k == K.AstExprGlobal
		or k == K.AstExprIndexName
		or k == K.AstExprIndexExpr
		or k == K.AstExprCall
end

function MutateExtract.extract(parsed: any): { [string]: any }
	local arena = parsed.arena
	local nodes = arena.nodes
	local kinds = arena.kinds
	local starts = arena.starts
	local finishes = arena.finishes
	local listFirsts = arena.listFirsts
	local listCounts = arena.listCounts
	local listValues = arena.listValues
	local symbols = arena.symbols
	local bindings = arena.bindings

	local sites: { any } = {}
	local hasFunctions = false

	local walkBlock: (blockId: number, fnDepth: number, inRemote: boolean, singleStmtEarlyGuard: boolean) -> ()

	-- Walks an expression to collect mutation descriptors (`exprSites`), whether it has logic ops
	-- or multi-line string literals, and any nested `AstExprFunction` closures to walk separately.
	local function scanExpr(
		exprId: number,
		inRemote: boolean,
		allowNilGuard: boolean,
		outSites: { any },
		closures: { { fnId: number, inRemote: boolean } },
		inTernaryCond: boolean
	): (boolean, boolean)
		if exprId == 0 then return false, false end
		local hasLogic = false
		local hasMultilineString = false

		local function visit(id: number, ternaryCond: boolean, remoteCtx: boolean)
			if id == 0 then return end
			local k = kinds[id]
			local node = nodes[id]

			if k == K.AstExprFunction then
				hasFunctions = true
				closures[#closures + 1] = { fnId = id, inRemote = remoteCtx }
				return
			elseif k == K.AstExprConstantString then
				if Util.lineOf(parsed, starts[id]) ~= Util.lineOf(parsed, math.max(starts[id], finishes[id] - 1)) then
					hasMultilineString = true
				end
				return
			elseif
				k == K.AstExprGroup
				or k == K.AstExprTypeAssertion
				or k == K.AstExprInstantiate
				or k == K.AstExprIndexName
			then
				visit(node.expr, ternaryCond, false)
				return
			elseif k == K.AstExprIfElse then
				if node.conditionLocal == 0 or node.conditionLocal == nil then
					local cId = node.condition
					local unwrappedCond = Util.unwrapGroup(arena, cId)
					if unwrappedCond ~= 0 and kinds[unwrappedCond] ~= K.AstExprConstantBool then
						outSites[#outSites + 1] = {
							op = "cond_inv",
							start = starts[cId],
							finish = finishes[cId],
						}
					end
					visit(cId, true, false)
				end
				visit(node.trueExpr, ternaryCond, false)
				visit(node.falseExpr, ternaryCond, false)
				return
			elseif k == K.AstExprBinary then
				local op: string = node.op
				local leftId: number = node.left
				local rightId: number = node.right
				local leftFinish = finishes[leftId]
				local rightStart = starts[rightId]

				local relTok = REL_OPS[op]
				if relTok ~= nil then
					if not isDefensiveLenNonNeg(arena, op, leftId, rightId) then
						local os, oe = Util.findOpSpan(parsed, leftFinish, rightStart, relTok)
						if os ~= nil and oe ~= nil then
							outSites[#outSites + 1] = {
								op = "rel_flip",
								start = os,
								finish = oe,
								tok = relTok,
							}
						end
					end
					if inRemote and (op == "CompareEq" or op == "CompareNe") then
						if
							(isTypeCheckCall(arena, leftId) and isStringLiteral(arena, rightId))
							or (isStringLiteral(arena, leftId) and isTypeCheckCall(arena, rightId))
						then
							outSites[#outSites + 1] = {
								op = "remote_guard",
								start = starts[id],
								finish = finishes[id],
								rep = if op == "CompareEq" then "true" else "false",
							}
						end
					end
				else
					local arithTok = ARITH_OPS[op]
					if arithTok ~= nil then
						local os, oe = Util.findOpSpan(parsed, leftFinish, rightStart, arithTok)
						if os ~= nil and oe ~= nil then
							outSites[#outSites + 1] = {
								op = "arith_op",
								start = os,
								finish = oe,
								tok = arithTok,
							}
						end
					else
						local logicTok = LOGIC_OPS[op]
						if logicTok ~= nil then
							hasLogic = true
							local os, oe = Util.findOpSpan(parsed, leftFinish, rightStart, logicTok)
							if os ~= nil and oe ~= nil then
								outSites[#outSites + 1] = {
									op = "logic_op",
									start = os,
									finish = oe,
									tok = logicTok,
								}
							end
							if
								op == "Or"
								and allowNilGuard
								and not ternaryCond
								and not isTrivialNilGuardRhs(arena, rightId)
							then
								outSites[#outSites + 1] = {
									op = "nil_guard",
									start = leftFinish,
									finish = finishes[id],
								}
							end
						end
					end
				end

				visit(leftId, ternaryCond, false)
				visit(rightId, ternaryCond, false)
				return
			elseif k == K.AstExprUnary then
				if node.op == "Len" and isOffByOneTarget(arena, node.expr) then
					outSites[#outSites + 1] = {
						op = "off_by_one",
						start = starts[id],
						finish = finishes[id],
					}
				end
				visit(node.expr, ternaryCond, false)
				return
			elseif k == K.AstExprCall then
				local fnId = Util.unwrapGroup(arena, node.func)
				if not node.self and fnId ~= 0 and kinds[fnId] == K.AstExprIndexName then
					local idxNode = nodes[fnId]
					if idxNode.op == "." then
						local recvId = Util.unwrapGroup(arena, idxNode.expr)
						if
							recvId ~= 0
							and kinds[recvId] == K.AstExprGlobal
							and symbols[nodes[recvId].name] == "math"
						then
							local mName = symbols[idxNode.index]
							if MATH_FNS[mName] and idxNode.indexStart ~= nil and idxNode.indexFinish ~= nil then
								outSites[#outSites + 1] = {
									op = "math_fn",
									start = idxNode.indexStart,
									finish = idxNode.indexFinish,
									name = mName,
								}
							end
						end
					end
				end
				local remoteArg = isRemoteConnectCall(arena, id)
				visit(node.func, ternaryCond, false)
				local argsList = node.args
				if argsList ~= 0 then
					local first = listFirsts[argsList]
					local count = listCounts[argsList]
					for i = first, first + count - 1 do
						visit(listValues[i], ternaryCond, remoteArg)
					end
				end
				return
			elseif k == K.AstExprIndexExpr then
				visit(node.expr, ternaryCond, false)
				visit(node.index, ternaryCond, false)
				return
			elseif k == K.AstExprTable then
				local itemsList = node.items
				if itemsList ~= 0 then
					local first = listFirsts[itemsList]
					local count = listCounts[itemsList]
					for i = first, first + count - 1 do
						local item = listValues[i]
						if item.kind == "General" and item.key and item.key ~= 0 then
							visit(item.key, ternaryCond, false)
						end
						visit(item.value, ternaryCond, false)
					end
				end
				return
			elseif k == K.AstExprInterpString then
				if Util.lineOf(parsed, starts[id]) ~= Util.lineOf(parsed, math.max(starts[id], finishes[id] - 1)) then
					hasMultilineString = true
				end
				local exprsList = node.expressions
				if exprsList ~= 0 then
					local first = listFirsts[exprsList]
					local count = listCounts[exprsList]
					for i = first, first + count - 1 do
						visit(listValues[i], ternaryCond, false)
					end
				end
				return
			end
		end

		visit(exprId, inTernaryCond, false)
		return hasLogic, hasMultilineString
	end

	local function walkClosures(closures: { { fnId: number, inRemote: boolean } }, fnDepth: number, inRemote: boolean)
		for i = 1, #closures do
			local c = closures[i]
			local fnNode = nodes[c.fnId]
			if fnNode and fnNode.body ~= 0 then walkBlock(fnNode.body, fnDepth + 1, inRemote or c.inRemote, false) end
		end
	end

	local function describeValueExpr(
		exprId: number,
		inRemote: boolean,
		allowNilGuard: boolean,
		closures: { { fnId: number, inRemote: boolean } },
		remoteRhs: boolean
	): { [string]: any }
		local unwrapped = Util.unwrapGroup(arena, exprId)
		local uk = if unwrapped ~= 0 then kinds[unwrapped] else 0
		local isFn = uk == K.AstExprFunction
		local exprSites: { any } = {}
		local hasLogic = false
		local hasMultilineString = false
		local beforeClosures = #closures
		if isFn then
			hasFunctions = true
			closures[#closures + 1] = { fnId = unwrapped, inRemote = remoteRhs }
		else
			hasLogic, hasMultilineString = scanExpr(exprId, inRemote, allowNilGuard, exprSites, closures, false)
		end
		local s = starts[exprId]
		local e = finishes[exprId]
		return {
			start = s,
			finish = e,
			isBoolLiteral = uk == K.AstExprConstantBool,
			boolValue = if uk == K.AstExprConstantBool then nodes[unwrapped].value == true else nil,
			isNilLiteral = uk == K.AstExprConstantNil,
			isStringLiteral = uk == K.AstExprConstantString or uk == K.AstExprInterpString,
			isFunctionExpr = isFn,
			hasLogic = hasLogic,
			hasClosures = #closures > beforeClosures,
			hasMultilineString = hasMultilineString,
			exprSites = exprSites,
			comments = Util.commentsInRange(parsed, s, e),
		}
	end

	local function emitCondSite(
		kw: string,
		statStart: number,
		condId: number,
		fnDepth: number,
		inRemote: boolean,
		closures: { { fnId: number, inRemote: boolean } }
	)
		local exprSites: { any } = {}
		local beforeClosures = #closures
		local hasLogic, hasMultilineString = scanExpr(condId, inRemote, false, exprSites, closures, false)
		local cs = starts[condId]
		local ce = finishes[condId]
		local unwrappedCond = Util.unwrapGroup(arena, condId)
		sites[#sites + 1] = {
			kind = "cond",
			kw = kw,
			start = statStart,
			finish = ce,
			condStart = cs,
			condFinish = ce,
			line = Util.lineOf(parsed, cs),
			endLine = Util.lineOf(parsed, math.max(cs, ce - 1)),
			topLevel = fnDepth == 0,
			inRemote = inRemote,
			hasLogic = hasLogic,
			hasClosures = #closures > beforeClosures,
			hasMultilineString = hasMultilineString,
			trivialConst = unwrappedCond ~= 0 and kinds[unwrappedCond] == K.AstExprConstantBool,
			exprSites = exprSites,
			comments = Util.commentsInRange(parsed, cs, ce),
		}
	end

	local function walkIfStat(ifId: number, kw: string, fnDepth: number, inRemote: boolean)
		local node = nodes[ifId]
		local closures: { { fnId: number, inRemote: boolean } } = {}
		local condId = node.condition
		if (node.conditionLocal == nil or node.conditionLocal == 0) and condId ~= 0 then
			emitCondSite(kw, starts[ifId], condId, fnDepth, inRemote, closures)
		end
		walkClosures(closures, fnDepth, inRemote)

		local thenBody = node.thenbody
		if thenBody ~= 0 then
			local thenList = nodes[thenBody].body
			local isSingle = thenList ~= 0 and listCounts[thenList] == 1
			walkBlock(thenBody, fnDepth, inRemote, isSingle)
		end

		local elseBody = node.elsebody
		if elseBody ~= 0 then
			if kinds[elseBody] == K.AstStatIf then
				walkIfStat(elseBody, "elseif", fnDepth, inRemote)
			else
				walkBlock(elseBody, fnDepth, inRemote, false)
			end
		end
	end

	local function walkStat(statId: number, fnDepth: number, inRemote: boolean, isEarlyGuard: boolean)
		local k = kinds[statId]
		local node = nodes[statId]

		if k == K.AstStatIf then
			walkIfStat(statId, "if", fnDepth, inRemote)
		elseif k == K.AstStatWhile then
			local closures: { { fnId: number, inRemote: boolean } } = {}
			local condId = node.condition
			if (node.conditionLocal == nil or node.conditionLocal == 0) and condId ~= 0 then
				emitCondSite("while", starts[statId], condId, fnDepth, inRemote, closures)
			end
			walkClosures(closures, fnDepth, inRemote)
			if node.body ~= 0 then walkBlock(node.body, fnDepth, inRemote, false) end
		elseif k == K.AstStatRepeat then
			if node.body ~= 0 then walkBlock(node.body, fnDepth, inRemote, false) end
			local closures: { { fnId: number, inRemote: boolean } } = {}
			local condId = node.condition
			if condId ~= 0 then emitCondSite("until", starts[condId], condId, fnDepth, inRemote, closures) end
			walkClosures(closures, fnDepth, inRemote)
		elseif k == K.AstStatFor then
			local closures: { { fnId: number, inRemote: boolean } } = {}
			if node.from ~= 0 then scanExpr(node.from, inRemote, false, {}, closures, false) end
			if node.to ~= 0 then
				local allToSites: { any } = {}
				local beforeClosures = #closures
				local _, hasMultilineString = scanExpr(node.to, inRemote, false, allToSites, closures, false)
				local oboSites: { any } = {}
				for i = 1, #allToSites do
					if allToSites[i].op == "off_by_one" then oboSites[#oboSites + 1] = allToSites[i] end
				end
				if #oboSites > 0 then
					local ts = starts[node.to]
					local te = finishes[node.to]
					local ss = starts[statId]
					sites[#sites + 1] = {
						kind = "for_num",
						start = ss,
						finish = te,
						toStart = ts,
						toFinish = te,
						line = Util.lineOf(parsed, ss),
						endLine = Util.lineOf(parsed, math.max(ts, te - 1)),
						topLevel = fnDepth == 0,
						inRemote = inRemote,
						hasClosures = #closures > beforeClosures,
						hasMultilineString = hasMultilineString,
						exprSites = oboSites,
						comments = Util.commentsInRange(parsed, ts, te),
					}
				end
			end
			if node.step ~= 0 then scanExpr(node.step, inRemote, false, {}, closures, false) end
			walkClosures(closures, fnDepth, inRemote)
			if node.body ~= 0 then walkBlock(node.body, fnDepth, inRemote, false) end
		elseif k == K.AstStatForIn then
			local closures: { { fnId: number, inRemote: boolean } } = {}
			local valsList = node.values
			if valsList ~= 0 then
				local first = listFirsts[valsList]
				local count = listCounts[valsList]
				for i = first, first + count - 1 do
					scanExpr(listValues[i], inRemote, false, {}, closures, false)
				end
			end
			walkClosures(closures, fnDepth, inRemote)
			if node.body ~= 0 then walkBlock(node.body, fnDepth, inRemote, false) end
		elseif k == K.AstStatReturn then
			local valsList = node.list
			if valsList ~= 0 and listCounts[valsList] > 0 then
				local closures: { { fnId: number, inRemote: boolean } } = {}
				local first = listFirsts[valsList]
				local count = listCounts[valsList]
				local values: { any } = table.create(count)
				for i = 1, count do
					values[i] = describeValueExpr(listValues[first + i - 1], inRemote, true, closures, false)
				end
				local ss = starts[statId]
				local se = finishes[statId]
				if not (count == 1 and values[1].isFunctionExpr) then
					sites[#sites + 1] = {
						kind = "return",
						start = ss,
						finish = se,
						line = Util.lineOf(parsed, ss),
						endLine = Util.lineOf(parsed, math.max(ss, se - 1)),
						topLevel = fnDepth == 0,
						inRemote = inRemote,
						isEarlyGuard = isEarlyGuard,
						values = values,
						comments = Util.commentsInRange(parsed, ss, se),
					}
				end
				walkClosures(closures, fnDepth, inRemote)
			end
		elseif k == K.AstStatLocal then
			local valsList = node.values
			local varsList = node.vars
			if valsList ~= 0 and listCounts[valsList] > 0 and varsList ~= 0 and listCounts[varsList] > 0 then
				local closures: { { fnId: number, inRemote: boolean } } = {}
				local vFirst = listFirsts[valsList]
				local vCount = listCounts[valsList]
				local values: { any } = table.create(vCount)
				for i = 1, vCount do
					values[i] = describeValueExpr(listValues[vFirst + i - 1], inRemote, true, closures, false)
				end
				local numVars = listCounts[varsList]
				local lastBindId = listValues[listFirsts[varsList] + numVars - 1]
				local lastBind = bindings[lastBindId]
				local lastVarEnd = if lastBind.annotation ~= 0 then finishes[lastBind.annotation] else lastBind.finish
				local firstValStart = starts[listValues[vFirst]]
				local eqStart, eqFinish = Util.findOpSpan(parsed, lastVarEnd, firstValStart, "=")
				local ss = starts[statId]
				local se = finishes[statId]
				if eqStart ~= nil and eqFinish ~= nil and not (vCount == 1 and values[1].isFunctionExpr) then
					sites[#sites + 1] = {
						kind = "local",
						isConst = node.isConst == true,
						start = ss,
						finish = se,
						eqStart = eqStart,
						eqFinish = eqFinish,
						numVars = numVars,
						line = Util.lineOf(parsed, ss),
						endLine = Util.lineOf(parsed, math.max(ss, se - 1)),
						topLevel = fnDepth == 0,
						inRemote = inRemote,
						values = values,
						comments = Util.commentsInRange(parsed, ss, se),
					}
				end
				walkClosures(closures, fnDepth, inRemote)
			end
		elseif k == K.AstStatAssign then
			local varsList = node.vars
			local valsList = node.values
			if varsList ~= 0 and listCounts[varsList] > 0 and valsList ~= 0 and listCounts[valsList] > 0 then
				local closures: { { fnId: number, inRemote: boolean } } = {}
				local lhsFirst = listFirsts[varsList]
				local lhsCount = listCounts[varsList]
				local rhsFirst = listFirsts[valsList]
				local rhsCount = listCounts[valsList]
				local values: { any } = table.create(rhsCount)
				for i = 1, rhsCount do
					local remoteRhs = i <= lhsCount and isOnServerInvokeTarget(arena, listValues[lhsFirst + i - 1])
					values[i] = describeValueExpr(listValues[rhsFirst + i - 1], inRemote, true, closures, remoteRhs)
				end
				-- Also walk any closures hidden inside index expressions on the LHS.
				for i = 1, lhsCount do
					scanExpr(listValues[lhsFirst + i - 1], inRemote, false, {}, closures, false)
				end
				local lastVarFinish = finishes[listValues[lhsFirst + lhsCount - 1]]
				local firstValStart = starts[listValues[rhsFirst]]
				local eqStart, eqFinish = Util.findOpSpan(parsed, lastVarFinish, firstValStart, "=")
				local ss = starts[statId]
				local se = finishes[statId]
				if eqStart ~= nil and eqFinish ~= nil and not (rhsCount == 1 and values[1].isFunctionExpr) then
					sites[#sites + 1] = {
						kind = "assign",
						start = ss,
						finish = se,
						lhsFinish = lastVarFinish,
						eqStart = eqStart,
						eqFinish = eqFinish,
						line = Util.lineOf(parsed, ss),
						endLine = Util.lineOf(parsed, math.max(ss, se - 1)),
						topLevel = fnDepth == 0,
						inRemote = inRemote,
						values = values,
						comments = Util.commentsInRange(parsed, ss, se),
					}
				end
				walkClosures(closures, fnDepth, inRemote)
			end
		elseif k == K.AstStatCompoundAssign then
			local closures: { { fnId: number, inRemote: boolean } } = {}
			local varId = node.var
			local valId = node.value
			scanExpr(varId, inRemote, false, {}, closures, false)
			local valInfo = describeValueExpr(valId, inRemote, true, closures, false)
			local opTok = COMPOUND_OPS[node.op]
			if opTok ~= nil then
				local os, oe = Util.findOpSpan(parsed, finishes[varId], starts[valId], opTok)
				local ss = starts[statId]
				local se = finishes[statId]
				if os ~= nil and oe ~= nil then
					sites[#sites + 1] = {
						kind = "compound",
						opTok = opTok,
						start = ss,
						finish = se,
						lhsFinish = finishes[varId],
						opStart = os,
						opFinish = oe,
						line = Util.lineOf(parsed, ss),
						endLine = Util.lineOf(parsed, math.max(ss, se - 1)),
						topLevel = fnDepth == 0,
						inRemote = inRemote,
						value = valInfo,
						comments = Util.commentsInRange(parsed, ss, se),
					}
				end
			end
			walkClosures(closures, fnDepth, inRemote)
		elseif k == K.AstStatExpr then
			local exprId = node.expr
			local unwrapped = Util.unwrapGroup(arena, exprId)
			local closures: { { fnId: number, inRemote: boolean } } = {}
			scanExpr(exprId, inRemote, false, {}, closures, false)
			if unwrapped ~= 0 and kinds[unwrapped] == K.AstExprCall then
				local ss = starts[statId]
				local se = finishes[statId]
				sites[#sites + 1] = {
					kind = "call",
					start = ss,
					finish = se,
					line = Util.lineOf(parsed, ss),
					endLine = Util.lineOf(parsed, math.max(ss, se - 1)),
					topLevel = fnDepth == 0,
					inRemote = inRemote,
					hasClosures = #closures > 0,
				}
			end
			walkClosures(closures, fnDepth, inRemote)
		elseif k == K.AstStatFunction then
			hasFunctions = true
			local fnNode = nodes[node.func]
			if fnNode and fnNode.body ~= 0 then
				local remoteFn = isOnServerInvokeTarget(arena, node.name)
				walkBlock(fnNode.body, fnDepth + 1, inRemote or remoteFn, false)
			end
		elseif k == K.AstStatLocalFunction then
			hasFunctions = true
			local fnNode = nodes[node.func]
			if fnNode and fnNode.body ~= 0 then walkBlock(fnNode.body, fnDepth + 1, inRemote, false) end
		elseif k == K.AstStatBlock then
			walkBlock(statId, fnDepth, inRemote, false)
		elseif k == K.AstStatClass then
			local membersList = node.members
			if membersList ~= 0 then
				local first = listFirsts[membersList]
				local count = listCounts[membersList]
				for i = first, first + count - 1 do
					local mId = listValues[i]
					if kinds[mId] == K.AstClassMethod then
						local fnId = nodes[mId]["function"]
						if fnId and fnId ~= 0 then
							hasFunctions = true
							local fnNode = nodes[fnId]
							if fnNode and fnNode.body ~= 0 then walkBlock(fnNode.body, fnDepth + 1, inRemote, false) end
						end
					end
				end
			end
		end
	end

	walkBlock = function(blockId: number, fnDepth: number, inRemote: boolean, singleStmtEarlyGuard: boolean)
		local bodyList = nodes[blockId].body
		if bodyList == 0 then return end
		local first = listFirsts[bodyList]
		local count = listCounts[bodyList]
		for i = first, first + count - 1 do
			walkStat(listValues[i], fnDepth, inRemote, singleStmtEarlyGuard and count == 1)
		end
	end

	if parsed.root ~= 0 then walkBlock(parsed.root, 0, false, false) end

	return {
		hasFunctions = hasFunctions,
		firstCodeOffset = Util.firstCodeOffset(parsed),
		sites = sites,
	}
end

return table.freeze(MutateExtract)

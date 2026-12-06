--!strict
-- Ouro arena extractor for `sert mutate`: emits exact byte-span mutation site descriptors.

local Arena = require("../_ouro/Arena")
local Util = require("./util")
local K = Arena.Kinds

local MutateExtract = {}
local REL_OPS =
	{ CompareEq = "==", CompareNe = "~=", CompareLt = "<", CompareLe = "<=", CompareGt = ">", CompareGe = ">=" }
local ARITH_OPS = { Add = "+", Sub = "-", Mul = "*", Div = "/", FloorDiv = "//", Mod = "%" }
local LOGIC_OPS = { And = "and", Or = "or" }
local COMPOUND_OPS =
	{ Add = "+=", Sub = "-=", Mul = "*=", Div = "/=", FloorDiv = "//=", Mod = "%=", Pow = "^=", Concat = "..=" }
local MATH_FNS = { min = true, max = true, floor = true, ceil = true }
local OFF_BY_ONE_KINDS = {
	[K.AstExprLocal] = true,
	[K.AstExprGlobal] = true,
	[K.AstExprIndexName] = true,
	[K.AstExprIndexExpr] = true,
	[K.AstExprCall] = true,
}

local function isRemoteConnectCall(arena: any, callId: number): boolean
	local call = arena.nodes[callId]
	if not call.self then return false end
	local fnId = Util.unwrapGroup(arena, call.func)
	if fnId == 0 or arena.kinds[fnId] ~= K.AstExprIndexName then return false end
	local fnNode = arena.nodes[fnId]
	local method = arena.symbols[fnNode.index]
	if method ~= "Connect" and method ~= "Once" then return false end
	local recvId = Util.unwrapGroup(arena, fnNode.expr)
	return recvId ~= 0
		and arena.kinds[recvId] == K.AstExprIndexName
		and arena.symbols[arena.nodes[recvId].index] == "OnServerEvent"
end

local function isOnServerInvokeTarget(arena: any, lhsId: number): boolean
	local id = Util.unwrapGroup(arena, lhsId)
	return id ~= 0
		and arena.kinds[id] == K.AstExprIndexName
		and arena.nodes[id].op == "."
		and arena.symbols[arena.nodes[id].index] == "OnServerInvoke"
end

local function isTypeCheckCall(arena: any, id: number): boolean
	local u = Util.unwrapGroup(arena, id)
	if u == 0 or arena.kinds[u] ~= K.AstExprCall then return false end
	local call = arena.nodes[u]
	if call.self or call.args == 0 or arena.listCounts[call.args] < 1 then return false end
	local fnId = Util.unwrapGroup(arena, call.func)
	if fnId == 0 or arena.kinds[fnId] ~= K.AstExprGlobal then return false end
	local nm = arena.symbols[arena.nodes[fnId].name]
	return nm == "type" or nm == "typeof"
end

local function isDefensiveLenNonNeg(arena: any, op: string, leftId: number, rightId: number): boolean
	local lhs, rhs = Util.unwrapGroup(arena, leftId), Util.unwrapGroup(arena, rightId)
	if lhs == 0 or rhs == 0 then return false end
	local nodes, kinds = arena.nodes, arena.kinds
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

function MutateExtract.extract(parsed: any): { [string]: any }
	local arena = parsed.arena
	local nodes, kinds, starts, finishes, symbols, bindings =
		arena.nodes, arena.kinds, arena.starts, arena.finishes, arena.symbols, arena.bindings
	local listFirsts, listCounts, listValues = arena.listFirsts, arena.listCounts, arena.listValues
	local sites: { any }, hasFunctions = {}, false
	local walkBlock: (blockId: number, fnDepth: number, inRemote: boolean, singleStmtEarlyGuard: boolean) -> ()

	local function scanExpr(
		exprId: number,
		inRemote: boolean,
		allowNilGuard: boolean,
		outSites: { any },
		closures: { { fnId: number, inRemote: boolean } },
		inTernaryCond: boolean
	): (boolean, boolean)
		if exprId == 0 then return false, false end
		local hasLogic, hasMl = false, false
		Util.makeWalker(arena, {
			onFn = function() return false end,
			onExpr = function(id: number, k: number, node: any, ctx: number, walk: any)
				local ternaryCond, remoteCtx = bit32.band(ctx, 1) ~= 0, bit32.band(ctx, 2) ~= 0
				local childCtx = if ternaryCond then 1 else 0
				if k == K.AstExprFunction then
					hasFunctions = true
					closures[#closures + 1] = { fnId = id, inRemote = remoteCtx }
					return false
				elseif k == K.AstExprConstantString or k == K.AstExprInterpString then
					if
						Util.lineOf(parsed, starts[id]) ~= Util.lineOf(parsed, math.max(starts[id], finishes[id] - 1))
					then
						hasMl = true
					end
					return k ~= K.AstExprConstantString, childCtx
				elseif k == K.AstExprIfElse then
					if node.conditionLocal == 0 or node.conditionLocal == nil then
						local cId, uc = node.condition, Util.unwrapGroup(arena, node.condition)
						if uc ~= 0 and kinds[uc] ~= K.AstExprConstantBool then
							outSites[#outSites + 1] = { op = "cond_inv", start = starts[cId], finish = finishes[cId] }
						end
						walk.expr(cId, 1)
					end
					walk.expr(node.trueExpr, childCtx)
					walk.expr(node.falseExpr, childCtx)
					return false
				elseif k == K.AstExprBinary then
					local op: string, leftId, rightId = node.op, node.left, node.right
					local lf, rs = finishes[leftId], starts[rightId]
					local relTok, arithTok, logicTok = REL_OPS[op], ARITH_OPS[op], LOGIC_OPS[op]
					if relTok then
						if not isDefensiveLenNonNeg(arena, op, leftId, rightId) then
							local os, oe = Util.findOpSpan(parsed, lf, rs, relTok)
							if os and oe then
								outSites[#outSites + 1] = { op = "rel_flip", start = os, finish = oe, tok = relTok }
							end
						end
						if inRemote and (op == "CompareEq" or op == "CompareNe") then
							local lStr, rStr = Util.unwrapGroup(arena, leftId), Util.unwrapGroup(arena, rightId)
							if
								(
									isTypeCheckCall(arena, leftId)
									and rStr ~= 0
									and kinds[rStr] == K.AstExprConstantString
								)
								or (
									lStr ~= 0
									and kinds[lStr] == K.AstExprConstantString
									and isTypeCheckCall(arena, rightId)
								)
							then
								outSites[#outSites + 1] = {
									op = "remote_guard",
									start = starts[id],
									finish = finishes[id],
									rep = if op == "CompareEq" then "true" else "false",
								}
							end
						end
					elseif arithTok then
						local os, oe = Util.findOpSpan(parsed, lf, rs, arithTok)
						if os and oe then
							outSites[#outSites + 1] = { op = "arith_op", start = os, finish = oe, tok = arithTok }
						end
					elseif logicTok then
						hasLogic = true
						local os, oe = Util.findOpSpan(parsed, lf, rs, logicTok)
						if os and oe then
							outSites[#outSites + 1] = { op = "logic_op", start = os, finish = oe, tok = logicTok }
						end
						if op == "Or" and allowNilGuard and not ternaryCond then
							local ur = Util.unwrapGroup(arena, rightId)
							if
								not (
									ur ~= 0
									and (
										kinds[ur] == K.AstExprConstantNil
										or (kinds[ur] == K.AstExprConstantBool and nodes[ur].value == false)
									)
								)
							then
								outSites[#outSites + 1] = { op = "nil_guard", start = lf, finish = finishes[id] }
							end
						end
					end
					return true, childCtx
				elseif k == K.AstExprUnary then
					local inner = Util.unwrapGroup(arena, node.expr)
					if node.op == "Len" and inner ~= 0 and OFF_BY_ONE_KINDS[kinds[inner]] then
						outSites[#outSites + 1] = { op = "off_by_one", start = starts[id], finish = finishes[id] }
					end
					return true, childCtx
				elseif k == K.AstExprCall then
					local fnId = Util.unwrapGroup(arena, node.func)
					if not node.self and fnId ~= 0 and kinds[fnId] == K.AstExprIndexName and nodes[fnId].op == "." then
						local idxNode = nodes[fnId]
						local recvId, mName = Util.unwrapGroup(arena, idxNode.expr), symbols[idxNode.index]
						if
							recvId ~= 0
							and kinds[recvId] == K.AstExprGlobal
							and symbols[nodes[recvId].name] == "math"
							and MATH_FNS[mName]
							and idxNode.indexStart
							and idxNode.indexFinish
						then
							outSites[#outSites + 1] = {
								op = "math_fn",
								start = idxNode.indexStart,
								finish = idxNode.indexFinish,
								name = mName,
							}
						end
					end
					walk.expr(node.func, childCtx)
					walk.exprList(
						node.args,
						if isRemoteConnectCall(arena, id) then bit32.bor(childCtx, 2) else childCtx
					)
					return false
				end
				return true, childCtx
			end,
		}).expr(exprId, if inTernaryCond then 1 else 0)
		return hasLogic, hasMl
	end

	local function walkClosures(closures: { { fnId: number, inRemote: boolean } }, fnDepth: number, inRemote: boolean)
		for _, c in closures do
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
		local u = Util.unwrapGroup(arena, exprId)
		local uk = if u ~= 0 then kinds[u] else 0
		local isFn, exprSites, hasLogic, hasMl, before = uk == K.AstExprFunction, {}, false, false, #closures
		if isFn then
			hasFunctions = true
			closures[#closures + 1] = { fnId = u, inRemote = remoteRhs }
		else
			hasLogic, hasMl = scanExpr(exprId, inRemote, allowNilGuard, exprSites, closures, false)
		end
		local s, e = starts[exprId], finishes[exprId]
		return {
			start = s,
			finish = e,
			isBoolLiteral = uk == K.AstExprConstantBool,
			boolValue = if uk == K.AstExprConstantBool then nodes[u].value == true else nil,
			isNilLiteral = uk == K.AstExprConstantNil,
			isStringLiteral = uk == K.AstExprConstantString or uk == K.AstExprInterpString,
			isFunctionExpr = isFn,
			hasLogic = hasLogic,
			hasClosures = #closures > before,
			hasMultilineString = hasMl,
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
		local exprSites, before = {}, #closures
		local hasLogic, hasMl = scanExpr(condId, inRemote, false, exprSites, closures, false)
		local cs, ce, uc = starts[condId], finishes[condId], Util.unwrapGroup(arena, condId)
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
			hasClosures = #closures > before,
			hasMultilineString = hasMl,
			trivialConst = uc ~= 0 and kinds[uc] == K.AstExprConstantBool,
			exprSites = exprSites,
			comments = Util.commentsInRange(parsed, cs, ce),
		}
	end

	local function walkIfStat(ifId: number, kw: string, fnDepth: number, inRemote: boolean)
		local node, closures = nodes[ifId], {}
		if (node.conditionLocal == nil or node.conditionLocal == 0) and node.condition ~= 0 then
			emitCondSite(kw, starts[ifId], node.condition, fnDepth, inRemote, closures)
		end
		walkClosures(closures, fnDepth, inRemote)
		if node.thenbody ~= 0 then
			local thenList = nodes[node.thenbody].body
			walkBlock(node.thenbody, fnDepth, inRemote, thenList ~= 0 and listCounts[thenList] == 1)
		end
		if node.elsebody ~= 0 then
			if kinds[node.elsebody] == K.AstStatIf then
				walkIfStat(node.elsebody, "elseif", fnDepth, inRemote)
			else
				walkBlock(node.elsebody, fnDepth, inRemote, false)
			end
		end
	end

	local function walkStat(statId: number, fnDepth: number, inRemote: boolean, isEarlyGuard: boolean)
		local k, node, ss, se = kinds[statId], nodes[statId], starts[statId], finishes[statId]
		if k == K.AstStatIf then
			walkIfStat(statId, "if", fnDepth, inRemote)
		elseif k == K.AstStatWhile then
			local closures = {}
			if (node.conditionLocal == nil or node.conditionLocal == 0) and node.condition ~= 0 then
				emitCondSite("while", ss, node.condition, fnDepth, inRemote, closures)
			end
			walkClosures(closures, fnDepth, inRemote)
			if node.body ~= 0 then walkBlock(node.body, fnDepth, inRemote, false) end
		elseif k == K.AstStatRepeat then
			if node.body ~= 0 then walkBlock(node.body, fnDepth, inRemote, false) end
			local closures = {}
			if node.condition ~= 0 then
				emitCondSite("until", starts[node.condition], node.condition, fnDepth, inRemote, closures)
			end
			walkClosures(closures, fnDepth, inRemote)
		elseif k == K.AstStatFor then
			local closures = {}
			if node.from ~= 0 then scanExpr(node.from, inRemote, false, {}, closures, false) end
			if node.to ~= 0 then
				local allToSites: { any }, before = {}, #closures
				local _, hasMl = scanExpr(node.to, inRemote, false, allToSites, closures, false)
				local oboSites: { any } = {}
				for _, st in allToSites do
					if st.op == "off_by_one" then oboSites[#oboSites + 1] = st end
				end
				if #oboSites > 0 then
					local ts, te = starts[node.to], finishes[node.to]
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
						hasClosures = #closures > before,
						hasMultilineString = hasMl,
						exprSites = oboSites,
						comments = Util.commentsInRange(parsed, ts, te),
					}
				end
			end
			if node.step ~= 0 then scanExpr(node.step, inRemote, false, {}, closures, false) end
			walkClosures(closures, fnDepth, inRemote)
			if node.body ~= 0 then walkBlock(node.body, fnDepth, inRemote, false) end
		elseif k == K.AstStatForIn then
			local closures = {}
			if node.values ~= 0 then
				for i = listFirsts[node.values], listFirsts[node.values] + listCounts[node.values] - 1 do
					scanExpr(listValues[i], inRemote, false, {}, closures, false)
				end
			end
			walkClosures(closures, fnDepth, inRemote)
			if node.body ~= 0 then walkBlock(node.body, fnDepth, inRemote, false) end
		elseif k == K.AstStatReturn and node.list ~= 0 and listCounts[node.list] > 0 then
			local closures, first, count = {}, listFirsts[node.list], listCounts[node.list]
			local values: { any } = table.create(count)
			for i = 1, count do
				values[i] = describeValueExpr(listValues[first + i - 1], inRemote, true, closures, false)
			end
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
		elseif
			k == K.AstStatLocal
			and node.values ~= 0
			and listCounts[node.values] > 0
			and node.vars ~= 0
			and listCounts[node.vars] > 0
		then
			local closures, vFirst, vCount, numVars =
				{}, listFirsts[node.values], listCounts[node.values], listCounts[node.vars]
			local values: { any } = table.create(vCount)
			for i = 1, vCount do
				values[i] = describeValueExpr(listValues[vFirst + i - 1], inRemote, true, closures, false)
			end
			local lastBind = bindings[listValues[listFirsts[node.vars] + numVars - 1]]
			local eqStart, eqFinish = Util.findOpSpan(
				parsed,
				if lastBind.annotation ~= 0 then finishes[lastBind.annotation] else lastBind.finish,
				starts[listValues[vFirst]],
				"="
			)
			if eqStart and eqFinish and not (vCount == 1 and values[1].isFunctionExpr) then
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
		elseif
			k == K.AstStatAssign
			and node.vars ~= 0
			and listCounts[node.vars] > 0
			and node.values ~= 0
			and listCounts[node.values] > 0
		then
			local closures, lhsFirst, lhsCount, rhsFirst, rhsCount =
				{}, listFirsts[node.vars], listCounts[node.vars], listFirsts[node.values], listCounts[node.values]
			local values: { any } = table.create(rhsCount)
			for i = 1, rhsCount do
				values[i] = describeValueExpr(
					listValues[rhsFirst + i - 1],
					inRemote,
					true,
					closures,
					i <= lhsCount and isOnServerInvokeTarget(arena, listValues[lhsFirst + i - 1])
				)
			end
			local beforeLhs, lhsMl = #closures, false
			for i = 1, lhsCount do
				local _, ml = scanExpr(listValues[lhsFirst + i - 1], inRemote, false, {}, closures, false)
				if ml then lhsMl = true end
			end
			local lastVarFinish = finishes[listValues[lhsFirst + lhsCount - 1]]
			local eqStart, eqFinish = Util.findOpSpan(parsed, lastVarFinish, starts[listValues[rhsFirst]], "=")
			if eqStart and eqFinish and not (rhsCount == 1 and values[1].isFunctionExpr) then
				sites[#sites + 1] = {
					kind = "assign",
					start = ss,
					finish = se,
					lhsFinish = lastVarFinish,
					eqStart = eqStart,
					eqFinish = eqFinish,
					lhsHasClosures = #closures > beforeLhs,
					lhsHasMultilineString = lhsMl,
					line = Util.lineOf(parsed, ss),
					endLine = Util.lineOf(parsed, math.max(ss, se - 1)),
					topLevel = fnDepth == 0,
					inRemote = inRemote,
					values = values,
					comments = Util.commentsInRange(parsed, ss, se),
				}
			end
			walkClosures(closures, fnDepth, inRemote)
		elseif k == K.AstStatCompoundAssign then
			local closures, varId, valId = {}, node.var, node.value
			local _, lhsMl = scanExpr(varId, inRemote, false, {}, closures, false)
			local lhsHasClosures, valInfo, opTok =
				#closures > 0, describeValueExpr(valId, inRemote, true, closures, false), COMPOUND_OPS[node.op]
			if opTok then
				local os, oe = Util.findOpSpan(parsed, finishes[varId], starts[valId], opTok)
				if os and oe then
					sites[#sites + 1] = {
						kind = "compound",
						opTok = opTok,
						start = ss,
						finish = se,
						lhsFinish = finishes[varId],
						opStart = os,
						opFinish = oe,
						lhsHasClosures = lhsHasClosures,
						lhsHasMultilineString = lhsMl,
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
			local closures, u = {}, Util.unwrapGroup(arena, node.expr)
			scanExpr(node.expr, inRemote, false, {}, closures, false)
			if u ~= 0 and kinds[u] == K.AstExprCall then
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
		elseif k == K.AstStatFunction or k == K.AstStatLocalFunction then
			hasFunctions = true
			local fnNode = nodes[node.func]
			if fnNode and fnNode.body ~= 0 then
				walkBlock(
					fnNode.body,
					fnDepth + 1,
					inRemote or (k == K.AstStatFunction and isOnServerInvokeTarget(arena, node.name)),
					false
				)
			end
		elseif k == K.AstStatBlock then
			walkBlock(statId, fnDepth, inRemote, false)
		elseif k == K.AstStatClass and node.members ~= 0 then
			for i = listFirsts[node.members], listFirsts[node.members] + listCounts[node.members] - 1 do
				local mId = listValues[i]
				if kinds[mId] == K.AstClassMethod then
					local fnId = nodes[mId]["function"]
					if fnId and fnId ~= 0 and nodes[fnId] and nodes[fnId].body ~= 0 then
						hasFunctions = true
						walkBlock(nodes[fnId].body, fnDepth + 1, inRemote, false)
					end
				end
			end
		end
	end

	walkBlock = function(blockId: number, fnDepth: number, inRemote: boolean, singleStmtEarlyGuard: boolean)
		local bodyList = nodes[blockId].body
		if bodyList == 0 then return end
		local first, count = listFirsts[bodyList], listCounts[bodyList]
		for i = first, first + count - 1 do
			walkStat(listValues[i], fnDepth, inRemote, singleStmtEarlyGuard and count == 1)
		end
	end

	if parsed.root ~= 0 then walkBlock(parsed.root, 0, false, false) end
	return { hasFunctions = hasFunctions, firstCodeOffset = Util.firstCodeOffset(parsed), sites = sites }
end

return table.freeze(MutateExtract)

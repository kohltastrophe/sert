--!strict
-- Extracts staging, coverage, snapshot, and prop-count metadata from an Ouro ParseResult.

local Arena = require("../_ouro/Arena")
local Util = require("./util")
local K = Arena.Kinds

local StageExtract = {}

local PROP_VARIANTS: { [string]: boolean } = {
	prop = true,
	roblox = true,
	server = true,
	client = true,
	focus = true,
}

local function sortedKeys(set: { [string]: boolean }): { string }
	local out: { string } = {}
	for k in set do
		out[#out + 1] = k
	end
	table.sort(out)
	return out
end

local function sortedNums(set: { [number]: boolean }): { number }
	local out: { number } = {}
	for k in set do
		out[#out + 1] = k
	end
	table.sort(out)
	return out
end

local function isRelativeRequire(val: string): boolean
	return string.sub(val, 1, 2) == "./" or string.sub(val, 1, 3) == "../" or string.sub(val, 1, 6) == "@self/"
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

local function isPropCall(arena: any, funcId: number): boolean
	local nodes = arena.nodes
	local kinds = arena.kinds
	local symbols = arena.symbols
	local cur = Util.unwrapGroup(arena, funcId)
	local sawProp = false
	while cur ~= 0 do
		local k = kinds[cur]
		if k == K.AstExprIndexName then
			local n = nodes[cur]
			local name = symbols[n.index]
			if name == "prop" then
				return true
			elseif PROP_VARIANTS[name] and n.op == "." then
				cur = Util.unwrapGroup(arena, n.expr)
			else
				return sawProp
			end
		elseif k == K.AstExprGlobal or k == K.AstExprLocal then
			return identNameOf(arena, cur) == "prop"
		else
			return sawProp
		end
	end
	return sawProp
end

function StageExtract.extract(parsed: any): { [string]: any }
	local arena = parsed.arena
	local nodes = arena.nodes
	local kinds = arena.kinds
	local starts = arena.starts
	local finishes = arena.finishes
	local listFirsts = arena.listFirsts
	local listCounts = arena.listCounts
	local listValues = arena.listValues
	local symbols = arena.symbols

	local firstCodeOffset = Util.firstCodeOffset(parsed)
	local hasTopLevelReturn = false
	local globalSet: { [string]: boolean } = {}
	local execLineSet: { [number]: boolean } = {}
	local relativeRequires: { any } = {}
	local inlineSnapshots: { any } = {}
	local snapCount = 0
	local snapNameSet: { [string]: boolean } = {}
	local propCalls: { any } = {}

	local function markLine(offset: number) execLineSet[Util.lineOf(parsed, offset)] = true end

	local walkStat: (id: number, fnDepth: number) -> ()
	local walkExpr: (id: number, fnDepth: number) -> ()

	local function walkBlock(blockId: number, fnDepth: number)
		if blockId == 0 then return end
		local bNode = nodes[blockId]
		if kinds[blockId] ~= K.AstStatBlock then
			walkStat(blockId, fnDepth)
			return
		end
		local body = bNode.body
		if body == 0 then return end
		local first = listFirsts[body]
		local count = listCounts[body]
		for i = first, first + count - 1 do
			walkStat(listValues[i], fnDepth)
		end
	end

	local function walkExprList(listId: number, fnDepth: number)
		if listId == 0 then return end
		local first = listFirsts[listId]
		local count = listCounts[listId]
		for i = first, first + count - 1 do
			walkExpr(listValues[i], fnDepth)
		end
	end

	local function walkFunction(fnId: number, fnDepth: number)
		if fnId == 0 then return end
		local fn = nodes[fnId]
		walkBlock(fn.body, fnDepth + 1)
	end

	walkExpr = function(id: number, fnDepth: number)
		if id == 0 then return end
		local k = kinds[id]
		local n = nodes[id]
		if k == K.AstExprGroup or k == K.AstExprTypeAssertion or k == K.AstExprInstantiate then
			walkExpr(n.expr, fnDepth)
		elseif k == K.AstExprGlobal then
			markLine(starts[id])
			local name = symbols[n.name]
			if name then globalSet[name] = true end
		elseif
			k == K.AstExprLocal
			or k == K.AstExprConstantNil
			or k == K.AstExprConstantBool
			or k == K.AstExprConstantNumber
			or k == K.AstExprConstantString
			or k == K.AstExprVarargs
		then
			markLine(starts[id])
		elseif k == K.AstExprUnary then
			markLine(starts[id])
			walkExpr(n.expr, fnDepth)
		elseif k == K.AstExprBinary then
			walkExpr(n.left, fnDepth)
			walkExpr(n.right, fnDepth)
		elseif k == K.AstExprIndexName then
			walkExpr(n.expr, fnDepth)
			markLine(n.indexStart or starts[id])
		elseif k == K.AstExprIndexExpr then
			walkExpr(n.expr, fnDepth)
			walkExpr(n.index, fnDepth)
		elseif k == K.AstExprIfElse then
			markLine(starts[id])
			walkExpr(n.condition, fnDepth)
			walkExpr(n.trueExpr, fnDepth)
			walkExpr(n.falseExpr, fnDepth)
		elseif k == K.AstExprInterpString then
			markLine(starts[id])
			walkExprList(n.expressions, fnDepth)
		elseif k == K.AstExprFunction then
			markLine(starts[id])
			walkFunction(id, fnDepth)
		elseif k == K.AstExprTable then
			local items = n.items
			if items == 0 or listCounts[items] == 0 then
				markLine(starts[id])
			else
				local first = listFirsts[items]
				local count = listCounts[items]
				for i = first, first + count - 1 do
					local item = listValues[i]
					if item.key and item.key ~= 0 then
						if item.kind == "General" then
							walkExpr(item.key, fnDepth)
						else
							markLine(starts[item.key])
						end
					end
					walkExpr(item.value, fnDepth)
				end
			end
		elseif k == K.AstExprCall then
			local funcId = Util.unwrapGroup(arena, n.func)
			local argsList = n.args
			local argCount = if argsList ~= 0 then listCounts[argsList] else 0
			local argFirst = if argsList ~= 0 then listFirsts[argsList] else 0

			-- 1. Relative string `require("./...")` / `require("../...")` / `require("@self/...")`
			if not n.self and argCount >= 1 and identNameOf(arena, funcId) == "require" then
				local firstArg = Util.unwrapGroup(arena, listValues[argFirst])
				if firstArg ~= 0 and kinds[firstArg] == K.AstExprConstantString then
					local val: string = nodes[firstArg].value
					if isRelativeRequire(val) then
						relativeRequires[#relativeRequires + 1] = {
							start = starts[firstArg],
							finish = finishes[firstArg],
							value = val,
						}
					end
				end
			end

			-- 2. `inlineSnapshot(...)` and `snapshot(...)` calls
			local calleeTail: string? = nil
			local calleeLineOffset = starts[funcId]
			if funcId ~= 0 then
				local fk = kinds[funcId]
				if fk == K.AstExprIndexName then
					calleeTail = symbols[nodes[funcId].index]
					calleeLineOffset = nodes[funcId].indexStart or starts[funcId]
				else
					calleeTail = identNameOf(arena, funcId)
				end
			end

			if calleeTail == "inlineSnapshot" then
				local argSpans: { any } = {}
				for i = 0, argCount - 1 do
					local aId = listValues[argFirst + i]
					local unwrapped = Util.unwrapGroup(arena, aId)
					argSpans[i + 1] = {
						start = starts[aId],
						finish = finishes[aId],
						isNil = unwrapped ~= 0 and kinds[unwrapped] == K.AstExprConstantNil,
					}
				end
				inlineSnapshots[#inlineSnapshots + 1] = {
					line = Util.lineOf(parsed, calleeLineOffset),
					args = argSpans,
				}
			elseif calleeTail == "snapshot" then
				snapCount += 1
				if argCount >= 2 then
					local secondArg = Util.unwrapGroup(arena, listValues[argFirst + 1])
					if secondArg ~= 0 and kinds[secondArg] == K.AstExprConstantString then
						snapNameSet[nodes[secondArg].value] = true
					end
				end
			end

			-- 3. `*.prop(...)` calls for fuzz prop estimation
			if funcId ~= 0 and isPropCall(arena, funcId) then
				local nameVal: any = false
				if argCount >= 1 then
					local firstArg = Util.unwrapGroup(arena, listValues[argFirst])
					if firstArg ~= 0 and kinds[firstArg] == K.AstExprConstantString then
						nameVal = nodes[firstArg].value
					end
				end
				propCalls[#propCalls + 1] = nameVal
			end

			walkExpr(n.func, fnDepth)
			walkExprList(argsList, fnDepth)
		elseif k == K.AstExprError then
			walkExprList(n.expressions, fnDepth)
		end
	end

	walkStat = function(id: number, fnDepth: number)
		if id == 0 then return end
		local k = kinds[id]
		local n = nodes[id]
		if k == K.AstStatBlock then
			walkBlock(id, fnDepth)
		elseif k == K.AstStatReturn then
			markLine(starts[id])
			if fnDepth == 0 then hasTopLevelReturn = true end
			walkExprList(n.list, fnDepth)
		elseif k == K.AstStatLocal then
			markLine(starts[id])
			walkExprList(n.values, fnDepth)
		elseif k == K.AstStatAssign then
			markLine(starts[id])
			walkExprList(n.vars, fnDepth)
			walkExprList(n.values, fnDepth)
		elseif k == K.AstStatCompoundAssign then
			markLine(starts[id])
			walkExpr(n.var, fnDepth)
			walkExpr(n.value, fnDepth)
		elseif k == K.AstStatExpr then
			walkExpr(n.expr, fnDepth)
		elseif k == K.AstStatIf then
			markLine(starts[id])
			walkExpr(n.condition, fnDepth)
			walkBlock(n.thenbody, fnDepth)
			if n.elsebody ~= 0 then walkStat(n.elsebody, fnDepth) end
		elseif k == K.AstStatWhile then
			markLine(starts[id])
			walkExpr(n.condition, fnDepth)
			walkBlock(n.body, fnDepth)
		elseif k == K.AstStatRepeat then
			markLine(starts[id])
			walkBlock(n.body, fnDepth)
			walkExpr(n.condition, fnDepth)
		elseif k == K.AstStatFor then
			markLine(starts[id])
			walkExpr(n.from, fnDepth)
			walkExpr(n.to, fnDepth)
			walkExpr(n.step, fnDepth)
			walkBlock(n.body, fnDepth)
		elseif k == K.AstStatForIn then
			markLine(starts[id])
			walkExprList(n.values, fnDepth)
			walkBlock(n.body, fnDepth)
		elseif k == K.AstStatFunction then
			markLine(starts[id])
			if n.name ~= 0 and kinds[n.name] ~= K.AstExprGlobal then walkExpr(n.name, fnDepth) end
			walkFunction(n.func, fnDepth)
		elseif k == K.AstStatLocalFunction then
			markLine(starts[id])
			walkFunction(n.func, fnDepth)
		elseif k == K.AstStatBreak or k == K.AstStatContinue then
			markLine(starts[id])
		elseif k == K.AstStatClass then
			markLine(starts[id])
			walkExpr(n.super, fnDepth)
			local members = n.members
			if members ~= 0 then
				local first = listFirsts[members]
				local count = listCounts[members]
				for i = first, first + count - 1 do
					local mId = listValues[i]
					if kinds[mId] == K.AstClassMethod then walkFunction(nodes[mId]["function"], fnDepth) end
				end
			end
		elseif k == K.AstStatError then
			walkExprList(n.expressions, fnDepth)
			local stmts = n.statements
			if stmts ~= 0 then
				local first = listFirsts[stmts]
				local count = listCounts[stmts]
				for i = first, first + count - 1 do
					walkStat(listValues[i], fnDepth)
				end
			end
		end
		-- AstStatTypeAlias, AstStatTypeFunction, AstStatDeclare* are intentionally skipped.
	end

	walkBlock(parsed.root, 0)

	return {
		firstCodeOffset = firstCodeOffset,
		hasTopLevelReturn = hasTopLevelReturn,
		globals = sortedKeys(globalSet),
		relativeRequires = relativeRequires,
		execLines = sortedNums(execLineSet),
		inlineSnapshots = inlineSnapshots,
		snapCount = snapCount,
		snapNames = sortedKeys(snapNameSet),
		propCalls = propCalls,
		tokenDigest = Util.tokenDigest(parsed.source),
	}
end

return table.freeze(StageExtract)

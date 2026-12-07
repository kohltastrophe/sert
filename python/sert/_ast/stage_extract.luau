--!strict
-- Extracts staging, coverage, snapshot, and prop-count metadata from an Ouro ParseResult.

local Arena = require("../_ouro/Arena")
local Util = require("./util")
local K = Arena.Kinds

local StageExtract = {}

local PROP_VARIANTS: { [string]: boolean } = { prop = true, roblox = true, server = true, client = true, focus = true }

local LEAF_MARK_EXPRS: { [number]: boolean } = {
	[K.AstExprLocal] = true,
	[K.AstExprConstantNil] = true,
	[K.AstExprConstantBool] = true,
	[K.AstExprConstantNumber] = true,
	[K.AstExprConstantString] = true,
	[K.AstExprVarargs] = true,
	[K.AstExprUnary] = true,
	[K.AstExprIfElse] = true,
	[K.AstExprInterpString] = true,
	[K.AstExprFunction] = true,
}

local STAT_NO_MARK: { [number]: boolean } = {
	[K.AstStatBlock] = true,
	[K.AstStatExpr] = true,
	[K.AstStatError] = true,
	[K.AstStatTypeAlias] = true,
	[K.AstStatTypeFunction] = true,
	[K.AstStatDeclareGlobal] = true,
	[K.AstStatDeclareFunction] = true,
	[K.AstStatDeclareExternType] = true,
}

local function isRelativeRequire(val: string): boolean
	return string.sub(val, 1, 2) == "./" or string.sub(val, 1, 3) == "../" or string.sub(val, 1, 6) == "@self/"
end

local function isPropCall(arena: any, funcId: number): boolean
	local nodes, kinds, symbols = arena.nodes, arena.kinds, arena.symbols
	local cur = Util.unwrapGroup(arena, funcId)
	while cur ~= 0 do
		local k = kinds[cur]
		if k == K.AstExprIndexName then
			local n = nodes[cur]
			local name = symbols[n.index]
			if name == "prop" then return true end
			if not (PROP_VARIANTS[name] and n.op == ".") then return false end
			cur = Util.unwrapGroup(arena, n.expr)
		elseif k == K.AstExprGlobal or k == K.AstExprLocal then
			return Util.identNameOf(arena, cur) == "prop"
		else
			return false
		end
	end
	return false
end

function StageExtract.extract(parsed: any): { [string]: any }
	local arena, source: string = parsed.arena, parsed.source
	local nodes, kinds, starts, finishes, symbols =
		arena.nodes, arena.kinds, arena.starts, arena.finishes, arena.symbols
	local listFirsts, listCounts, listValues = arena.listFirsts, arena.listCounts, arena.listValues

	local hasTopLevelReturn, snapCount = false, 0
	local globalSet: { [string]: boolean }, execLineSet: { [number]: boolean }, snapNameSet: { [string]: boolean } =
		{}, {}, {}
	local relativeRequires: { any }, inlineSnapshots: { any }, propCalls: { any } = {}, {}, {}

	local function markLine(offset: number) execLineSet[Util.lineOf(parsed, offset)] = true end

	Util.walkAst(arena, parsed.root, {
		onFn = function(fnId: number, fnDepth: number, walk: any)
			local fn = nodes[fnId]
			if fn and fn.body ~= 0 then walk.block(fn.body, fnDepth + 1) end
			return false
		end,
		onExpr = function(id: number, k: number, n: any, fnDepth: number, walk: any)
			if k == K.AstExprGlobal then
				markLine(starts[id])
				local name = symbols[n.name]
				if name then globalSet[name] = true end
			elseif LEAF_MARK_EXPRS[k] then
				markLine(starts[id])
			elseif k == K.AstExprIndexName then
				markLine(n.indexStart or starts[id])
			elseif k == K.AstExprTable then
				local items = n.items
				if items == 0 or listCounts[items] == 0 then
					markLine(starts[id])
				else
					local f = listFirsts[items]
					for i = f, f + listCounts[items] - 1 do
						local item = listValues[i]
						if item.key and item.key ~= 0 then
							if item.kind == "General" then
								walk.expr(item.key, fnDepth)
							else
								markLine(starts[item.key])
							end
						end
						walk.expr(item.value, fnDepth)
					end
				end
				return false
			elseif k == K.AstExprCall then
				local funcId = Util.unwrapGroup(arena, n.func)
				local argCount = if n.args ~= 0 then listCounts[n.args] else 0
				local argFirst = if n.args ~= 0 then listFirsts[n.args] else 0

				if not n.self and argCount >= 1 and Util.identNameOf(arena, funcId) == "require" then
					local firstArg = Util.unwrapGroup(arena, listValues[argFirst])
					if
						firstArg ~= 0
						and kinds[firstArg] == K.AstExprConstantString
						and isRelativeRequire(nodes[firstArg].value)
					then
						relativeRequires[#relativeRequires + 1] = {
							start = starts[firstArg],
							finish = finishes[firstArg],
							value = nodes[firstArg].value,
						}
					end
				end

				local calleeTail: string? = nil
				local calleeLineOffset = starts[funcId]
				if funcId ~= 0 then
					if kinds[funcId] == K.AstExprIndexName then
						calleeTail = symbols[nodes[funcId].index]
						calleeLineOffset = nodes[funcId].indexStart or starts[funcId]
					else
						calleeTail = Util.identNameOf(arena, funcId)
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
						hasParens = finishes[id] > 0 and string.byte(source, finishes[id]) == 41,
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
			end
			return true
		end,
		onStat = function(id: number, k: number, n: any, fnDepth: number, walk: any)
			if not STAT_NO_MARK[k] then markLine(starts[id]) end
			if k == K.AstStatReturn and fnDepth == 0 then
				hasTopLevelReturn = true
			elseif k == K.AstStatFunction then
				if n.name ~= 0 and kinds[n.name] ~= K.AstExprGlobal then walk.expr(n.name, fnDepth) end
			end
			return true
		end,
	}, 0)

	return {
		firstCodeOffset = Util.firstCodeOffset(parsed),
		hasTopLevelReturn = hasTopLevelReturn,
		globals = Util.sortedKeys(globalSet),
		relativeRequires = relativeRequires,
		execLines = Util.sortedKeys(execLineSet),
		inlineSnapshots = inlineSnapshots,
		snapCount = snapCount,
		snapNames = Util.sortedKeys(snapNameSet),
		propCalls = propCalls,
		tokenDigest = Util.tokenDigest(source),
	}
end

return table.freeze(StageExtract)

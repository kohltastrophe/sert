--!strict
-- Ouro arena extractor for `sert fuzz`: emits exact branch-edge offsets, comparison spans, and literal dictionary.

local Arena = require("../_ouro/Arena")
local Util = require("./util")
local K = Arena.Kinds

local FuzzExtract = {}

local CMP_OPS: { [string]: string } = {
	CompareEq = "==",
	CompareNe = "~=",
	CompareLt = "<",
	CompareLe = "<=",
	CompareGt = ">",
	CompareGe = ">=",
}

local TRIVIAL_NUMBERS: { [number]: boolean } = {
	[0] = true,
	[1] = true,
	[-1] = true,
	[2] = true,
}

function FuzzExtract.extract(parsed: any): { [string]: any }
	local arena = parsed.arena
	local nodes = arena.nodes
	local kinds = arena.kinds
	local starts = arena.starts
	local finishes = arena.finishes
	local listFirsts = arena.listFirsts
	local listCounts = arena.listCounts
	local listValues = arena.listValues

	local edges: { number } = {}
	local cmps: { any } = {}
	local strings: { string } = {}
	local numbers: { number } = {}
	local seenStrings: { [string]: boolean } = {}
	local seenNumbers: { [string]: boolean } = {}

	local function recordString(value: any)
		if type(value) ~= "string" then return end
		local n = #value
		if n < 2 or n > 64 or utf8.len(value) == nil then return end
		if string.sub(value, 1, 1) == "@" or string.sub(value, 1, 2) == "./" or string.sub(value, 1, 3) == "../" then
			return
		end
		if not seenStrings[value] then
			seenStrings[value] = true
			strings[#strings + 1] = value
		end
	end

	local function recordNumber(value: any)
		if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then return end
		if TRIVIAL_NUMBERS[value] then return end
		local key = if value == math.floor(value) and math.abs(value) < 9007199254740992
			then "i:" .. string.format("%.0f", value)
			else "f:" .. string.format("%.17g", value)
		if not seenNumbers[key] then
			seenNumbers[key] = true
			numbers[#numbers + 1] = value
		end
	end

	local walkBlock: (blockId: number) -> ()

	local function walkExpr(id: number, cmpDepth: number)
		if id == 0 then return end
		local k = kinds[id]
		local node = nodes[id]

		if k == K.AstExprConstantString then
			recordString(node.value)
		elseif k == K.AstExprConstantNumber then
			recordNumber(node.value)
		elseif k == K.AstExprUnary then
			if node.op == "Minus" and kinds[node.expr] == K.AstExprConstantNumber then
				recordNumber(-nodes[node.expr].value)
				return
			end
			walkExpr(node.expr, cmpDepth)
		elseif k == K.AstExprBinary then
			local cmpTok = CMP_OPS[node.op]
			local nextDepth = cmpDepth
			if cmpTok ~= nil then
				local os, oe = Util.findOpSpan(parsed, finishes[node.left], starts[node.right], cmpTok)
				if os ~= nil and oe ~= nil then
					nextDepth = cmpDepth + 1
					cmps[#cmps + 1] = {
						lhsStart = starts[node.left],
						opStart = os,
						opFinish = oe,
						rhsFinish = finishes[node.right],
						op = cmpTok,
						depth = nextDepth,
					}
				end
			end
			walkExpr(node.left, nextDepth)
			walkExpr(node.right, nextDepth)
		elseif
			k == K.AstExprGroup
			or k == K.AstExprTypeAssertion
			or k == K.AstExprInstantiate
			or k == K.AstExprIndexName
		then
			walkExpr(node.expr, cmpDepth)
		elseif k == K.AstExprCall then
			walkExpr(node.func, cmpDepth)
			local argsList = node.args
			if argsList ~= 0 then
				local first = listFirsts[argsList]
				local count = listCounts[argsList]
				for i = first, first + count - 1 do
					walkExpr(listValues[i], cmpDepth)
				end
			end
		elseif k == K.AstExprIndexExpr then
			walkExpr(node.expr, cmpDepth)
			walkExpr(node.index, cmpDepth)
		elseif k == K.AstExprIfElse then
			walkExpr(node.condition, cmpDepth)
			walkExpr(node.trueExpr, cmpDepth)
			walkExpr(node.falseExpr, cmpDepth)
		elseif k == K.AstExprTable then
			local itemsList = node.items
			if itemsList ~= 0 then
				local first = listFirsts[itemsList]
				local count = listCounts[itemsList]
				for i = first, first + count - 1 do
					local item = listValues[i]
					if item.kind == "General" and item.key and item.key ~= 0 then walkExpr(item.key, cmpDepth) end
					walkExpr(item.value, cmpDepth)
				end
			end
		elseif k == K.AstExprInterpString then
			local exprsList = node.expressions
			if exprsList ~= 0 then
				local first = listFirsts[exprsList]
				local count = listCounts[exprsList]
				for i = first, first + count - 1 do
					walkExpr(listValues[i], cmpDepth)
				end
			end
		elseif k == K.AstExprFunction then
			if node.body ~= 0 then walkBlock(node.body) end
		end
	end

	local function walkExprList(listId: number)
		if listId == 0 then return end
		local first = listFirsts[listId]
		local count = listCounts[listId]
		for i = first, first + count - 1 do
			walkExpr(listValues[i], 0)
		end
	end

	local function walkStat(statId: number)
		local k = kinds[statId]
		local node = nodes[statId]

		if k == K.AstStatIf then
			walkExpr(node.condition, 0)
			if node.thenbody ~= 0 then
				if node.hasThen then edges[#edges + 1] = starts[node.thenbody] end
				walkBlock(node.thenbody)
			end
			if node.elsebody ~= 0 then
				if kinds[node.elsebody] == K.AstStatIf then
					walkStat(node.elsebody)
				else
					walkBlock(node.elsebody)
				end
			end
		elseif k == K.AstStatWhile then
			walkExpr(node.condition, 0)
			if node.body ~= 0 then
				if node.hasDo then edges[#edges + 1] = starts[node.body] end
				walkBlock(node.body)
			end
		elseif k == K.AstStatRepeat then
			if node.body ~= 0 then
				edges[#edges + 1] = starts[node.body]
				walkBlock(node.body)
			end
			walkExpr(node.condition, 0)
		elseif k == K.AstStatFor then
			walkExpr(node.from, 0)
			walkExpr(node.to, 0)
			walkExpr(node.step, 0)
			if node.body ~= 0 then
				if node.hasDo then edges[#edges + 1] = starts[node.body] end
				walkBlock(node.body)
			end
		elseif k == K.AstStatForIn then
			walkExprList(node.values)
			if node.body ~= 0 then
				if node.hasDo then edges[#edges + 1] = starts[node.body] end
				walkBlock(node.body)
			end
		elseif k == K.AstStatReturn then
			walkExprList(node.list)
		elseif k == K.AstStatExpr then
			walkExpr(node.expr, 0)
		elseif k == K.AstStatLocal then
			walkExprList(node.values)
		elseif k == K.AstStatAssign then
			walkExprList(node.vars)
			walkExprList(node.values)
		elseif k == K.AstStatCompoundAssign then
			walkExpr(node.var, 0)
			walkExpr(node.value, 0)
		elseif k == K.AstStatFunction or k == K.AstStatLocalFunction then
			local fnNode = nodes[node.func]
			if fnNode and fnNode.body ~= 0 then walkBlock(fnNode.body) end
		elseif k == K.AstStatBlock then
			walkBlock(statId)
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
							local fnNode = nodes[fnId]
							if fnNode and fnNode.body ~= 0 then walkBlock(fnNode.body) end
						end
					end
				end
			end
		end
	end

	walkBlock = function(blockId: number)
		local bodyList = nodes[blockId].body
		if bodyList == 0 then return end
		local first = listFirsts[bodyList]
		local count = listCounts[bodyList]
		for i = first, first + count - 1 do
			walkStat(listValues[i])
		end
	end

	if parsed.root ~= 0 then walkBlock(parsed.root) end

	return {
		firstCodeOffset = Util.firstCodeOffset(parsed),
		edges = edges,
		cmps = cmps,
		strings = strings,
		numbers = numbers,
	}
end

return table.freeze(FuzzExtract)

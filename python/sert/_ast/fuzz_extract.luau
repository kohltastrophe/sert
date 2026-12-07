--!strict
-- Ouro arena extractor for `sert fuzz`: emits branch-edge offsets, comparison spans, and literal dictionary.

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
local TRIVIAL_NUMS: { [number]: boolean } = { [0] = true, [1] = true, [-1] = true, [2] = true }

function FuzzExtract.extract(parsed: any): { [string]: any }
	local arena = parsed.arena
	local nodes, kinds, starts, finishes = arena.nodes, arena.kinds, arena.starts, arena.finishes
	local edges: { number }, cmps: { any }, strings: { string }, numbers: { number } = {}, {}, {}, {}
	local seenStrings: { [string]: boolean }, seenNumbers: { [string]: boolean } = {}, {}

	local function recordString(v: any)
		if type(v) ~= "string" or #v < 2 or #v > 64 or utf8.len(v) == nil then return end
		if string.sub(v, 1, 1) == "@" or string.sub(v, 1, 2) == "./" or string.sub(v, 1, 3) == "../" then return end
		if not seenStrings[v] then
			seenStrings[v] = true
			strings[#strings + 1] = v
		end
	end

	local function recordNumber(v: any)
		if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge or TRIVIAL_NUMS[v] then return end
		local key = if v == math.floor(v) and math.abs(v) < 9007199254740992
			then "i:" .. string.format("%.0f", v)
			else "f:" .. string.format("%.17g", v)
		if not seenNumbers[key] then
			seenNumbers[key] = true
			numbers[#numbers + 1] = v
		end
	end

	Util.walkAst(arena, parsed.root, {
		onFn = function(fnId: number, _depth: number, walk: any)
			local fn = nodes[fnId]
			if fn and fn.body ~= 0 then walk.block(fn.body, 0) end
			return false
		end,
		onExpr = function(_id: number, k: number, n: any, cmpDepth: number, walk: any): boolean?
			if k == K.AstExprConstantString then
				recordString(n.value)
				return false
			elseif k == K.AstExprConstantNumber then
				recordNumber(n.value)
				return false
			elseif k == K.AstExprUnary and n.op == "Minus" and kinds[n.expr] == K.AstExprConstantNumber then
				recordNumber(-nodes[n.expr].value)
				return false
			elseif k == K.AstExprBinary then
				local cmpTok = CMP_OPS[n.op]
				local nextDepth = cmpDepth
				if cmpTok ~= nil then
					local os, oe = Util.findOpSpan(parsed, finishes[n.left], starts[n.right], cmpTok)
					if os ~= nil and oe ~= nil then
						nextDepth = cmpDepth + 1
						cmps[#cmps + 1] = {
							lhsStart = starts[n.left],
							opStart = os,
							opFinish = oe,
							rhsFinish = finishes[n.right],
							op = cmpTok,
							depth = nextDepth,
						}
					end
				end
				walk.expr(n.left, nextDepth)
				walk.expr(n.right, nextDepth)
				return false
			end
			return nil
		end,
		onStat = function(_id: number, k: number, n: any, _depth: number, walk: any): boolean?
			if k == K.AstStatIf then
				walk.expr(n.condition, 0)
				if n.thenbody ~= 0 then
					if n.hasThen then edges[#edges + 1] = starts[n.thenbody] end
					walk.block(n.thenbody, 0)
				end
				if n.elsebody ~= 0 then walk.stat(n.elsebody, 0) end
				return false
			elseif k == K.AstStatWhile or k == K.AstStatFor or k == K.AstStatForIn then
				if n.body ~= 0 and n.hasDo then edges[#edges + 1] = starts[n.body] end
			elseif k == K.AstStatRepeat then
				if n.body ~= 0 then edges[#edges + 1] = starts[n.body] end
			end
			return nil
		end,
	}, 0)

	return {
		firstCodeOffset = Util.firstCodeOffset(parsed),
		edges = edges,
		cmps = cmps,
		strings = strings,
		numbers = numbers,
	}
end

return table.freeze(FuzzExtract)

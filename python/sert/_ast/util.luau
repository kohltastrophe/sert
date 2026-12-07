--!strict
-- Shared arena, walker, span, comment, and operator-location helpers for Ouro AST extractors.

local Arena = require("../_ouro/Arena")
local Diagnostics = require("../_ouro/Diagnostics")
local Lexer = require("../_ouro/Lexer")
local Token = require("../_ouro/Token")
local K, T = Arena.Kinds, Token

local Util = {}

function Util.lineOf(parsed: any, offset: number): number
	return Diagnostics.position(parsed.lineStarts, math.clamp(offset, 0, #parsed.source)) + 1
end

function Util.lineColOf(parsed: any, offset: number): (number, number)
	local line0, col0 = Diagnostics.position(parsed.lineStarts, math.clamp(offset, 0, #parsed.source))
	return line0 + 1, col0 + 1
end

function Util.unwrap(arena: any, id: number, stripTypeAssert: boolean?): number
	local nodes, kinds = arena.nodes, arena.kinds
	while id ~= 0 do
		local k = kinds[id]
		if k ~= K.AstExprGroup and not (stripTypeAssert and k == K.AstExprTypeAssertion) then break end
		id = nodes[id].expr
	end
	return id
end

function Util.unwrapGroup(arena: any, id: number): number return Util.unwrap(arena, id, false) end

function Util.identNameOf(arena: any, id: number): string?
	local k = arena.kinds[id]
	if k == K.AstExprGlobal then return arena.symbols[arena.nodes[id].name] end
	if k == K.AstExprLocal then
		local b = arena.bindings[arena.nodes[id]["local"]]
		return if b then arena.symbols[b.name] else nil
	end
	return nil, nil
end

function Util.sortedKeys<K>(set: { [K]: boolean }): { K }
	local out: { K } = {}
	for k in set do
		out[#out + 1] = k
	end
	table.sort(out :: any)
	return out
end

function Util.firstCodeOffset(parsed: any): number
	local source, arena, root = parsed.source, parsed.arena, parsed.root
	local bodyList = if root ~= 0 then arena.nodes[root].body else 0
	if bodyList == 0 or arena.listCounts[bodyList] == 0 then return #source end
	local firstStatId = arena.listValues[arena.listFirsts[bodyList]]
	local firstOffset, firstKind = arena.starts[firstStatId], arena.kinds[firstStatId]
	if firstKind == K.AstStatFunction or firstKind == K.AstStatLocalFunction then
		local fnNode = arena.nodes[arena.nodes[firstStatId].func]
		if fnNode and fnNode.attributes and fnNode.attributes ~= 0 and arena.listCounts[fnNode.attributes] > 0 then
			firstOffset = math.min(firstOffset, arena.starts[arena.listValues[arena.listFirsts[fnNode.attributes]]])
		end
	end
	local line0 = Diagnostics.position(parsed.lineStarts, math.clamp(firstOffset, 0, #source))
	return parsed.lineStarts[line0 + 1] or 0
end

local function nextCommentAt(comments: { any }?, pos0: number): any?
	if comments == nil or #comments == 0 then return nil end
	local lo, hi = 1, #comments
	while lo <= hi do
		local mid = bit32.rshift(lo + hi, 1)
		local c = comments[mid]
		if c.finish <= pos0 then
			lo = mid + 1
		elseif c.start > pos0 then
			hi = mid - 1
		else
			return c
		end
	end
	return nil, nil
end

function Util.findOpSpan(parsed: any, lo0: number, hi0: number, opText: string): (number?, number?)
	local source, comments, opLen = parsed.source, parsed.comments, #opText
	local pos0, limit, firstB = lo0, math.min(hi0, #source), string.byte(opText, 1)
	local isWord = (firstB >= 97 and firstB <= 122) or (firstB >= 65 and firstB <= 90)
	while pos0 + opLen <= limit do
		local b = string.byte(source, pos0 + 1)
		if b == 45 and pos0 + 1 < limit and string.byte(source, pos0 + 2) == 45 then
			local c = nextCommentAt(comments, pos0)
			if c ~= nil and c.finish > pos0 then
				pos0 = c.finish
			else
				pos0 = string.find(source, "\n", pos0 + 3, true) or limit
			end
		elseif b > 32 and string.sub(source, pos0 + 1, pos0 + opLen) == opText then
			if not isWord then return pos0, pos0 + opLen end
			local nb = if pos0 + opLen < limit then string.byte(source, pos0 + opLen + 1) else 0
			if not ((nb >= 97 and nb <= 122) or (nb >= 65 and nb <= 90) or (nb >= 48 and nb <= 57) or nb == 95) then
				return pos0, pos0 + opLen
			end
			pos0 += 1
		else
			pos0 += 1
		end
	end
	return nil, nil
end

function Util.commentsInRange(parsed: any, lo0: number, hi0: number): { { number } }
	local comments = parsed.comments
	if comments == nil or #comments == 0 then return {} end
	local n, lo, hi, firstIdx = #comments, 1, #comments, #comments + 1
	while lo <= hi do
		local mid = bit32.rshift(lo + hi, 1)
		if comments[mid].finish > lo0 then
			firstIdx, hi = mid, mid - 1
		else
			lo = mid + 1
		end
	end
	local out: { { number } } = {}
	for i = firstIdx, n do
		local c = comments[i]
		if c.start >= hi0 then break end
		out[#out + 1] = { math.max(c.start, lo0), math.min(c.finish, hi0) }
	end
	return out
end

local function imul32(a: number, b: number): number
	local aLo, aHi = bit32.band(a, 0xffff), bit32.rshift(a, 16)
	local bLo, bHi = bit32.band(b, 0xffff), bit32.rshift(b, 16)
	return bit32.band(aLo * bLo + bit32.lshift(bit32.band(aLo * bHi + aHi * bLo, 0xffff), 16), 0xffffffff)
end

function Util.tokenDigest(source: string): string
	local lex = Lexer.new(source)
	local h1, h2, h3, h4 = 0x811c9dc5, 0x01000193, 0x9e3779b9, 0x85ebca6b
	local function mix(x: number)
		h1 = imul32(bit32.bxor(h1, x), 16777619)
		h2 = imul32(bit32.bxor(bit32.lrotate(h2, 5), bit32.band(x + 0x9e3779b9, 0xffffffff)), 2246822519)
		h3 = bit32.bxor(bit32.rrotate(h3, 7), imul32(x, 2654435761))
		h4 = imul32(bit32.bxor(bit32.band(h4 + x, 0xffffffff), bit32.lrotate(h1, 13)), 3266489917)
	end
	while true do
		local kind = lex:next()
		if kind == 0 then break end
		if kind ~= T.Comment and kind ~= T.BlockComment and kind ~= T.BrokenComment and kind ~= T.Whitespace then
			mix(kind)
			mix(lex.finish - lex.start)
			for i = lex.start + 1, lex.finish do
				mix(string.byte(source, i))
			end
		end
	end
	return string.format("%08x%08x%08x%08x", h1, h2, h3, h4)
end

-- Generic Ouro Arena AST walker shared by all extractors.
-- Hooks return `false` to stop descent, or `(true, childExprCtx, childStatCtx)` to adjust ctx.
function Util.makeWalker(
	arena: any,
	hooks: {
		onExpr: ((...any) -> ...any)?,
		onStat: ((...any) -> ...any)?,
		onFn: ((...any) -> ...any)?,
	}
): any
	local nodes, kinds, listFirsts, listCounts, listValues =
		arena.nodes, arena.kinds, arena.listFirsts, arena.listCounts, arena.listValues
	local onExpr: any, onStat: any, onFn: any = hooks.onExpr, hooks.onStat, hooks.onFn
	local walk: any = {}

	local function walkExprList(listId: number, ctx: any)
		if listId == 0 then return end
		local f = listFirsts[listId]
		for i = f, f + listCounts[listId] - 1 do
			walk.expr(listValues[i], ctx)
		end
	end

	local function walkBlock(blockId: number, ctx: any)
		if blockId == 0 then return end
		if kinds[blockId] ~= K.AstStatBlock then
			walk.stat(blockId, ctx)
			return
		end
		local body = nodes[blockId].body
		if body == 0 then return end
		local f = listFirsts[body]
		for i = f, f + listCounts[body] - 1 do
			walk.stat(listValues[i], ctx)
		end
	end

	local function walkFn(fnId: number, ctx: any)
		if fnId == 0 then return end
		if onFn then
			local cont, nextCtx = onFn(fnId, ctx, walk)
			if cont == false then return end
			if nextCtx ~= nil then ctx = nextCtx end
		end
		local fn = nodes[fnId]
		if fn and fn.body ~= 0 then walkBlock(fn.body, ctx) end
	end

	local function walkExpr(id: number, ctx: any)
		if id == 0 then return end
		local k, n = kinds[id], nodes[id]
		if onExpr then
			local cont, nextCtx = onExpr(id, k, n, ctx, walk)
			if cont == false then return end
			if nextCtx ~= nil then ctx = nextCtx end
		end
		if
			k == K.AstExprGroup
			or k == K.AstExprTypeAssertion
			or k == K.AstExprInstantiate
			or k == K.AstExprUnary
			or k == K.AstExprIndexName
		then
			walkExpr(n.expr, ctx)
		elseif k == K.AstExprBinary then
			walkExpr(n.left, ctx)
			walkExpr(n.right, ctx)
		elseif k == K.AstExprIndexExpr then
			walkExpr(n.expr, ctx)
			walkExpr(n.index, ctx)
		elseif k == K.AstExprIfElse then
			walkExpr(n.condition, ctx)
			walkExpr(n.trueExpr, ctx)
			walkExpr(n.falseExpr, ctx)
		elseif k == K.AstExprCall then
			walkExpr(n.func, ctx)
			walkExprList(n.args, ctx)
		elseif k == K.AstExprInterpString or k == K.AstExprError then
			walkExprList(n.expressions, ctx)
		elseif k == K.AstExprFunction then
			walkFn(id, ctx)
		elseif k == K.AstExprTable and n.items ~= 0 then
			local f = listFirsts[n.items]
			for i = f, f + listCounts[n.items] - 1 do
				local item = listValues[i]
				if item.kind == "General" and item.key and item.key ~= 0 then walkExpr(item.key, ctx) end
				walkExpr(item.value, ctx)
			end
		end
	end

	local function walkStat(id: number, ctx: any)
		if id == 0 then return end
		local k, n, eCtx, sCtx = kinds[id], nodes[id], ctx, ctx
		if onStat then
			local cont, nextE, nextS = onStat(id, k, n, ctx, walk)
			if cont == false then return end
			if nextE ~= nil then eCtx = nextE end
			if nextS ~= nil then sCtx = nextS end
		end
		if k == K.AstStatBlock then
			walkBlock(id, sCtx)
		elseif k == K.AstStatIf then
			walkExpr(n.condition, eCtx)
			walkBlock(n.thenbody, sCtx)
			if n.elsebody ~= 0 then walkStat(n.elsebody, sCtx) end
		elseif k == K.AstStatWhile then
			walkExpr(n.condition, eCtx)
			walkBlock(n.body, sCtx)
		elseif k == K.AstStatRepeat then
			walkBlock(n.body, sCtx)
			walkExpr(n.condition, eCtx)
		elseif k == K.AstStatFor then
			walkExpr(n.from, eCtx)
			walkExpr(n.to, eCtx)
			walkExpr(n.step, eCtx)
			walkBlock(n.body, sCtx)
		elseif k == K.AstStatForIn then
			walkExprList(n.values, eCtx)
			walkBlock(n.body, sCtx)
		elseif k == K.AstStatReturn then
			walkExprList(n.list, eCtx)
		elseif k == K.AstStatExpr then
			walkExpr(n.expr, eCtx)
		elseif k == K.AstStatLocal then
			walkExprList(n.values, eCtx)
		elseif k == K.AstStatAssign then
			walkExprList(n.vars, eCtx)
			walkExprList(n.values, eCtx)
		elseif k == K.AstStatCompoundAssign then
			walkExpr(n.var, eCtx)
			walkExpr(n.value, eCtx)
		elseif k == K.AstStatFunction or k == K.AstStatLocalFunction then
			if k == K.AstStatFunction then walkExpr(n.name, eCtx) end
			walkFn(n.func, sCtx)
		elseif k == K.AstStatClass then
			if n.super and n.super ~= 0 then walkExpr(n.super, eCtx) end
			if n.members ~= 0 then
				local f = listFirsts[n.members]
				for i = f, f + listCounts[n.members] - 1 do
					local mId = listValues[i]
					if kinds[mId] == K.AstClassMethod then walkFn(nodes[mId]["function"], sCtx) end
				end
			end
		elseif k == K.AstStatError then
			walkExprList(n.expressions, eCtx)
			if n.statements ~= 0 then
				local f = listFirsts[n.statements]
				for i = f, f + listCounts[n.statements] - 1 do
					walkStat(listValues[i], sCtx)
				end
			end
		end
	end

	walk.expr, walk.stat, walk.block, walk.exprList, walk.fn = walkExpr, walkStat, walkBlock, walkExprList, walkFn
	return walk
end

function Util.walkAst(
	arena: any,
	rootId: number,
	hooks: { onExpr: ((...any) -> ...any)?, onStat: ((...any) -> ...any)?, onFn: ((...any) -> ...any)? },
	ctx: any?
)
	if rootId ~= 0 then Util.makeWalker(arena, hooks).block(rootId, ctx) end
end

return table.freeze(Util)

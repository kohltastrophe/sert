--!strict
-- Shared arena, span, comment, and operator-location helpers for Ouro AST extractors.

local Arena = require("../_ouro/Arena")
local Diagnostics = require("../_ouro/Diagnostics")
local Lexer = require("../_ouro/Lexer")
local Token = require("../_ouro/Token")
local K = Arena.Kinds
local T = Token

local Util = {}

function Util.lineOf(parsed: any, offset: number): number
	local srcLen = #parsed.source
	local clamped = if offset < 0 then 0 elseif offset > srcLen then srcLen else offset
	local line0 = Diagnostics.position(parsed.lineStarts, clamped)
	return line0 + 1
end

function Util.lineColOf(parsed: any, offset: number): (number, number)
	local srcLen = #parsed.source
	local clamped = if offset < 0 then 0 elseif offset > srcLen then srcLen else offset
	local line0, col0 = Diagnostics.position(parsed.lineStarts, clamped)
	return line0 + 1, col0 + 1
end

function Util.unwrapGroup(arena: any, id: number): number
	local nodes = arena.nodes
	local kinds = arena.kinds
	while id ~= 0 and kinds[id] == K.AstExprGroup do
		id = nodes[id].expr
	end
	return id
end

function Util.firstCodeOffset(parsed: any): number
	local source: string = parsed.source
	local arena = parsed.arena
	local root = parsed.root
	if root == 0 then return #source end
	local rootNode = arena.nodes[root]
	local bodyList = rootNode.body
	if bodyList == 0 or arena.listCounts[bodyList] == 0 then return #source end
	local firstStatId = arena.listValues[arena.listFirsts[bodyList]]
	local firstOffset = arena.starts[firstStatId]
	local firstNode = arena.nodes[firstStatId]
	local firstKind = arena.kinds[firstStatId]
	if firstKind == K.AstStatFunction or firstKind == K.AstStatLocalFunction then
		local fnNode = arena.nodes[firstNode.func]
		if fnNode and fnNode.attributes and fnNode.attributes ~= 0 and arena.listCounts[fnNode.attributes] > 0 then
			local attrId = arena.listValues[arena.listFirsts[fnNode.attributes]]
			local attrStart = arena.starts[attrId]
			if attrStart < firstOffset then firstOffset = attrStart end
		end
	end
	local line0 = Diagnostics.position(parsed.lineStarts, math.clamp(firstOffset, 0, #source))
	return parsed.lineStarts[line0 + 1] or 0
end

local function nextCommentAt(comments: { any }?, pos0: number): any?
	if comments == nil or #comments == 0 then return nil end
	local lo = 1
	local hi = #comments
	local best: any? = nil
	while lo <= hi do
		local mid = bit32.rshift(lo + hi, 1)
		local c = comments[mid]
		if c.finish <= pos0 then
			lo = mid + 1
		elseif c.start > pos0 then
			hi = mid - 1
		else
			best = c
			break
		end
	end
	return best
end

-- Finds the exact 0-based [start, finish) span of `opText` between `lo0` and `hi0`,
-- skipping whitespace and comments. Handles parentheses/grouping around operands cleanly.
function Util.findOpSpan(parsed: any, lo0: number, hi0: number, opText: string): (number?, number?)
	local source: string = parsed.source
	local comments = parsed.comments
	local opLen = #opText
	local pos0 = lo0
	local limit = math.min(hi0, #source)
	while pos0 + opLen <= limit do
		local b = string.byte(source, pos0 + 1)
		if b == 45 and pos0 + 1 < limit and string.byte(source, pos0 + 2) == 45 then
			local c = nextCommentAt(comments, pos0)
			if c ~= nil and c.finish > pos0 then
				pos0 = c.finish
			else
				local nl = string.find(source, "\n", pos0 + 3, true)
				pos0 = if nl then nl else limit
			end
		elseif
			b ~= 32
			and b ~= 9
			and b ~= 10
			and b ~= 13
			and b ~= 11
			and b ~= 12
			and string.sub(source, pos0 + 1, pos0 + opLen) == opText
		then
			-- For keyword ops (`and`, `or`), verify identifier boundaries so we never match inside a word.
			local firstB = string.byte(opText, 1)
			local isWord = (firstB >= 97 and firstB <= 122) or (firstB >= 65 and firstB <= 90)
			if isWord then
				local nextB = if pos0 + opLen < limit then string.byte(source, pos0 + opLen + 1) else 0
				local nextIdent = (nextB >= 97 and nextB <= 122)
					or (nextB >= 65 and nextB <= 90)
					or (nextB >= 48 and nextB <= 57)
					or nextB == 95
				if not nextIdent then return pos0, pos0 + opLen end
				pos0 += 1
			else
				return pos0, pos0 + opLen
			end
		else
			pos0 += 1
		end
	end
	return nil
end

function Util.commentsInRange(parsed: any, lo0: number, hi0: number): { { number } }
	local comments = parsed.comments
	if comments == nil or #comments == 0 then return {} end
	local n = #comments
	local lo = 1
	local hi = n
	local firstIdx = n + 1
	while lo <= hi do
		local mid = bit32.rshift(lo + hi, 1)
		if comments[mid].finish > lo0 then
			firstIdx = mid
			hi = mid - 1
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

function Util.tokenDigest(source: string): string
	local lex = Lexer.new(source)
	local h1 = 0x811c9dc5
	local h2 = 0x01000193
	local h3 = 0x9e3779b9
	local h4 = 0x85ebca6b
	local function mix(x: number)
		h1 = bit32.band(bit32.bxor(h1, x) * 16777619, 0xffffffff)
		h2 = bit32.band(bit32.bxor(bit32.lrotate(h2, 5), x + 0x9e3779b9) * 2246822519, 0xffffffff)
		h3 = bit32.band(bit32.bxor(bit32.rrotate(h3, 7), x * 2654435761), 0xffffffff)
		h4 = bit32.band(bit32.bxor(h4 + x, bit32.lrotate(h1, 13)) * 3266489917, 0xffffffff)
	end
	while true do
		local kind = lex:next()
		if kind == 0 then break end
		if kind ~= T.Comment and kind ~= T.BlockComment and kind ~= T.BrokenComment and kind ~= T.Whitespace then
			mix(kind)
			local s = lex.start + 1
			local f = lex.finish
			mix(f - lex.start)
			for i = s, f do
				mix(string.byte(source, i))
			end
		end
	end
	return string.format("%08x%08x%08x%08x", h1, h2, h3, h4)
end

return table.freeze(Util)

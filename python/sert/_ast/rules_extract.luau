--!strict
-- Extracts Luau code-standard rule metadata and lexer-stripped code views for `[lint.rules]` / `[[lint.rule]]`.

local Arena = require("../_ouro/Arena")
local Lexer = require("../_ouro/Lexer")
local Token = require("../_ouro/Token")
local Util = require("./util")
local K, T = Arena.Kinds, Token

local RulesExtract = {}

local LEGACY_GLOBALS: { [string]: boolean } = {
	wait = true,
	Wait = true,
	spawn = true,
	Spawn = true,
	delay = true,
	Delay = true,
	tick = true,
	elapsedTime = true,
	ElapsedTime = true,
}

local function preserveNewlines(slice: string, marker: string?): string
	local nlCount = 0
	for _ in string.gmatch(slice, "\n") do
		nlCount += 1
	end
	if marker ~= nil then
		if nlCount == 0 then return marker end
		return marker .. string.rep("\n" .. marker, nlCount)
	end
	if nlCount == 0 then return " " end
	return string.rep("\n", nlCount)
end

local function stripComments(source: string, comments: { { start: number, finish: number } }?): string
	if comments == nil or #comments == 0 then return source end
	local parts: { string } = {}
	local pos = 0
	for _, c in comments do
		if c.start > pos then parts[#parts + 1] = string.sub(source, pos + 1, c.start) end
		if c.finish > pos then
			local cs = math.max(c.start, pos)
			parts[#parts + 1] = preserveNewlines(string.sub(source, cs + 1, c.finish), nil)
			pos = c.finish
		end
	end
	if pos < #source then parts[#parts + 1] = string.sub(source, pos + 1) end
	return table.concat(parts)
end

local function buildCodeViews(source: string, comments: { { start: number, finish: number } }?): (string, string)
	local noComments = stripComments(source, comments)
	local lex = Lexer.new(noComments)
	local code: { string } = {}
	local pos = 0
	while true do
		local kind = lex:next()
		if kind == 0 then break end
		local s, f = lex.start, lex.finish
		if s > pos then code[#code + 1] = string.sub(noComments, pos + 1, s) end
		local slice = string.sub(noComments, s + 1, f)
		if
			kind == T.QuotedString
			or kind == T.RawString
			or kind == T.InterpStringSimple
			or kind == T.InterpStringBegin
			or kind == T.InterpStringMid
			or kind == T.InterpStringEnd
			or kind == T.BrokenString
		then
			code[#code + 1] = preserveNewlines(slice, '""')
		else
			code[#code + 1] = slice
		end
		pos = f
	end
	if pos < #noComments then code[#code + 1] = string.sub(noComments, pos + 1) end
	return noComments, table.concat(code)
end

local function checkHeader(parsed: any): (string, { { line: number, mode: string } })
	local source: string = parsed.source
	local firstCode = Util.firstCodeOffset(parsed)
	local mode = "none"
	local loose: { { line: number, mode: string } } = {}
	for _, c in parsed.comments or {} do
		local text = string.sub(source, c.start + 1, c.finish)
		local dm = string.match(text, "^%-%-!(strict)%f[%W]")
			or string.match(text, "^%-%-!(nonstrict)%f[%W]")
			or string.match(text, "^%-%-!(nocheck)%f[%W]")
		if dm ~= nil then
			if c.start < firstCode then mode = dm end
			if dm == "nonstrict" or dm == "nocheck" then
				loose[#loose + 1] = { line = Util.lineOf(parsed, c.start), mode = dm }
			end
		end
	end
	return mode, loose
end

function RulesExtract.extract(parsed: any): { [string]: any }
	local arena, root = parsed.arena, parsed.root
	local nodes, kinds, listFirsts, listCounts, listValues, bindings, symbols =
		arena.nodes, arena.kinds, arena.listFirsts, arena.listCounts, arena.listValues, arena.bindings, arena.symbols

	local headerMode, looseDirectives = checkHeader(parsed)
	local unannotatedFns: { { line: number, name: string, missing: { string } } } = {}
	local legacyGlobals: { { line: number, name: string } } = {}
	local mutated: { [number]: boolean } = {}
	local localDecls: { { line: number, vars: { number }, names: { string } } } = {}

	local function fnDisplayName(fn: any): string
		local dbg = fn.debugname
		if dbg ~= nil and dbg ~= 0 and symbols[dbg] ~= nil then return symbols[dbg] end
		return "<anonymous>"
	end

	Util.walkAst(arena, root, {
		onFn = function(fnId: number)
			local fn = nodes[fnId]
			local missing: { string } = {}
			local argsList = fn.args or 0
			if argsList ~= 0 then
				local f = listFirsts[argsList]
				for i = f, f + listCounts[argsList] - 1 do
					local b = bindings[listValues[i]]
					if b ~= nil and (b.annotation == nil or b.annotation == 0) then
						missing[#missing + 1] = symbols[b.name] or "?"
					end
				end
			end
			if fn.vararg == true and (fn.varargAnnotation == nil or fn.varargAnnotation == 0) then
				missing[#missing + 1] = "..."
			end
			if fn.returnAnnotation == nil or fn.returnAnnotation == 0 then missing[#missing + 1] = "return" end
			if #missing > 0 then
				unannotatedFns[#unannotatedFns + 1] = {
					line = Util.lineOf(parsed, arena.starts[fnId]),
					name = fnDisplayName(fn),
					missing = missing,
				}
			end
			return true
		end,
		onExpr = function(_id: number, k: number, n: any)
			if k == K.AstExprCall then
				local calleeId = Util.unwrap(arena, n.func, false)
				if calleeId ~= 0 and kinds[calleeId] == K.AstExprGlobal then
					local name = symbols[nodes[calleeId].name]
					if name ~= nil and LEGACY_GLOBALS[name] then
						legacyGlobals[#legacyGlobals + 1] = {
							line = Util.lineOf(parsed, arena.starts[calleeId]),
							name = name,
						}
					end
				end
			end
			return true
		end,
		onStat = function(id: number, k: number, n: any)
			if k == K.AstStatAssign then
				local varsList = n.vars or 0
				if varsList ~= 0 then
					local f = listFirsts[varsList]
					for i = f, f + listCounts[varsList] - 1 do
						local lhs = Util.unwrap(arena, listValues[i], false)
						if lhs ~= 0 and kinds[lhs] == K.AstExprLocal then
							local lid = nodes[lhs]["local"]
							if lid ~= nil then mutated[lid] = true end
						end
					end
				end
			elseif k == K.AstStatCompoundAssign then
				local lhs = Util.unwrap(arena, n.var, false)
				if lhs ~= 0 and kinds[lhs] == K.AstExprLocal then
					local lid = nodes[lhs]["local"]
					if lid ~= nil then mutated[lid] = true end
				end
			elseif k == K.AstStatLocal and not n.isConst then
				local varsList, valsList = n.vars or 0, n.values or 0
				local nVars = if varsList ~= 0 then listCounts[varsList] else 0
				local nVals = if valsList ~= 0 then listCounts[valsList] else 0
				if nVars > 0 and nVals > 0 then
					local allInit = nVals >= nVars
					if not allInit then
						local lastValId = listValues[listFirsts[valsList] + nVals - 1]
						local lk = if lastValId ~= 0 then kinds[lastValId] else 0
						allInit = lk == K.AstExprCall or lk == K.AstExprVarargs
					end
					if allInit then
						local ids: { number }, names: { string } = {}, {}
						local f = listFirsts[varsList]
						for i = f, f + nVars - 1 do
							local bid = listValues[i]
							local b = bindings[bid]
							ids[#ids + 1] = bid
							names[#names + 1] = if b ~= nil then (symbols[b.name] or "?") else "?"
						end
						localDecls[#localDecls + 1] = {
							line = Util.lineOf(parsed, arena.starts[id]),
							vars = ids,
							names = names,
						}
					end
				end
			elseif k == K.AstStatLocalFunction and not n.isConst then
				local bid = n.name
				local b = bindings[bid]
				localDecls[#localDecls + 1] = {
					line = Util.lineOf(parsed, arena.starts[id]),
					vars = { bid },
					names = { if b ~= nil then (symbols[b.name] or "?") else "?" },
				}
			end
			return true
		end,
	})

	local preferConst: { { line: number, name: string } } = {}
	for _, decl in localDecls do
		local anyMutated = false
		for _, bid in decl.vars do
			if mutated[bid] then
				anyMutated = true
				break
			end
		end
		if not anyMutated then
			preferConst[#preferConst + 1] = {
				line = decl.line,
				name = table.concat(decl.names, ", "),
			}
		end
	end

	local noComments, noCommentsOrStrings = buildCodeViews(parsed.source, parsed.comments)
	return {
		headerMode = headerMode,
		looseDirectives = looseDirectives,
		unannotatedFns = unannotatedFns,
		preferConst = preferConst,
		legacyGlobals = legacyGlobals,
		noComments = noComments,
		noCommentsOrStrings = noCommentsOrStrings,
	}
end

return table.freeze(RulesExtract)

--!strict
--!optimize 2
local Lexer = require("./Lexer")
local Arena = require("./Arena")
local CallerError = require("./CallerError")
local State = require("./State")
local RT = require("./RuntimeParser")
local TP = require("./TypeParser")
local Profiles = require("./Profiles")
local Suggest = require("./Suggest")
local Diagnostics = require("./Diagnostics")
local Types = require("./Types")
CallerError.registerSource()
export type ParseOptions = Types.ParseOptions
export type ParseResult = Types.ParseResult
export type ParserContext = Types.ParserContext
export type GrammarFlags = Types.GrammarFlags
local DeclMod: any, ChildOpsMod: { [number]: { any } }? = nil, nil
local OP_MAP: { [string]: number } = { n = 1, l = 2, typelist = 3, items = 4, b = 5, B = 6 }
local function getChildOps(): { [number]: { any } }
	if not ChildOpsMod then
		local ops: { [number]: { any } } = {}
		for k, fields in require("./Schema") :: { [any]: any } do
			if type(k) == "number" then
				local list: { any } = {}
				for _, f in fields do
					local op = OP_MAP[f[2]]
					if op then
						list[#list + 1] = if op == 3 then { op, f[1], f[4] } else { op, f[1] }
					end
				end
				ops[k] = if #list > 0 then list else nil :: any
			end
		end
		ChildOpsMod = ops
	end
	return ChildOpsMod :: { [number]: { any } }
end
State.parseType, State.parseTypePack, State.parseGenerics = TP.parseType, TP.parseTypePack, TP.parseGenerics
State.parseTypeStatement, State.parseTypeParams = TP.parseTypeStatement, TP.parseTypeParams
State.parseExpression, State.parseFunction, State.parseAttributes = RT.expression, RT.functionBody, RT.attributes
local function declFn(k: string)
	return function(...: any)
		DeclMod = DeclMod or require("./Declarations")
		return DeclMod[k](...)
	end
end
State.parseDeclaration, State.parseClass = declFn("declareStat"), declFn("classDef")
local OPT_KIND: { [string]: number } = { profile = 0, checkpoint = 3 }
for _, k in string.split("lossless captureComments allowDeclarationSyntax requireEOF noErrorLimit", " ") do
	OPT_KIND[k] = 1
end
for _, k in string.split("recursionLimit typeLengthLimit errorLimit checkpointInterval", " ") do
	OPT_KIND[k] = 2
end
table.freeze(OPT_KIND)
local DEF_PUB: any = table.freeze({ profile = "upstream", allowDeclarationSyntax = false, captureComments = false })
local DEF_F = Profiles.resolve(nil)
local DEF_OPTS = table.freeze({ flags = DEF_F, allowDeclarationSyntax = false, captureComments = false })
local function completeLines(self: any): { number }
	if self.lineStartsComplete then
		return self.lineStarts
	end
	local frozen = table.isfrozen(self) or table.isfrozen(self.lineStarts)
	local ls: { number } = if frozen then table.clone(self.lineStarts) else self.lineStarts
	local lc, src, cur = #ls, self.source, ls[#ls] + 1
	local at = string.find(src, "\n", cur, true)
	while at do
		lc, ls[lc + 1], cur = lc + 1, at, at + 1
		at = string.find(src, "\n", cur, true)
	end
	if not frozen then
		self.lineStartsComplete = true
	end
	return ls
end
local function eachChild(arena: any, id: number, fn: (number) -> boolean?)
	local node = if id ~= 0 then arena.nodes[id] else nil
	local ops = if node then getChildOps()[node.kind] else nil
	if not ops then
		return
	end
	local lf, lc, lv, bindings = arena.listFirsts, arena.listCounts, arena.listValues, arena.bindings
	for _, op in ops do
		local cat, val = op[1], node[op[2]]
		if val and val ~= 0 and (cat == 1 or cat == 5) then
			local cid = if cat == 5 then bindings[val].annotation else val
			if cid ~= 0 and fn(cid) == false then
				return
			end
		elseif val and val ~= 0 then
			for j = lf[val], lf[val] + lc[val] - 1 do
				local e = lv[j]
				local c1 = if cat == 4 then e.key elseif cat == 6 then bindings[e].annotation else e
				if (c1 ~= 0 and fn(c1) == false) or (cat == 4 and e.value ~= 0 and fn(e.value) == false) then
					return
				end
			end
		end
		local tail = if cat == 3 and op[3] then node[op[3]] else 0
		if tail and tail ~= 0 and fn(tail) == false then
			return
		end
	end
end
local function isInt(v: any): boolean
	return type(v) == "number" and v == math.floor(v)
end
local Result: any = {}
Result.__index = Result
function Result.kind(self: any, id: number): number
	return if id == 0 then 0 else self.arena.kinds[id] or 0
end
function Result.kindName(self: any, id: number): string
	return self.arena:kindName(id)
end
function Result.range(self: any, id: number): (number, number)
	local s = if id == 0 then nil else self.arena.starts[id]
	return if s == nil then 0 else s, if s == nil then 0 else self.arena.finishes[id]
end
function Result.text(self: any, id: number): string
	assert(isInt(id) and id >= 0, "text nodeId must be a non-negative integer")
	local s: number? = if id == 0 then nil else self.arena.starts[id]
	return if s == nil then "" else string.sub(self.source, s + 1, self.arena.finishes[id])
end
function Result.position(self: any, offset: number): (number, number)
	assert(isInt(offset) and offset >= 0 and offset <= #self.source, "offset outside source")
	return Diagnostics.position(completeLines(self), offset)
end
function Result.offset(self: any, line: number, col: number): number
	assert(isInt(line), "line must be an integer")
	assert(isInt(col), "column must be an integer")
	local ls = completeLines(self)
	local s = ls[line + 1]
	assert(s and col >= 0, "invalid source position")
	assert(s + col <= (if ls[line + 2] then ls[line + 2] - 1 else #self.source), "column outside line")
	return s + col
end
function Result.formatDiagnostic(self: any, d: Types.Diagnostic): string
	assert(type(d) == "table", "formatDiagnostic expects a Diagnostic table")
	local okD = isInt(d.start) and isInt(d.finish) and type(d.message) == "string"
	assert(okD, "formatDiagnostic received malformed Diagnostic")
	local ls, src: string = completeLines(self), self.source
	local cs = math.clamp(d.start, 0, #src)
	local l0, c0 = Diagnostics.position(ls, cs)
	local l1, lS = l0 + 1, ls[l0 + 1]
	local lE = if ls[l1 + 1] then ls[l1 + 1] - 1 else #src
	lE -= if lE > lS and string.byte(src, lE) == 13 then 1 else 0
	local txt, lStr = string.sub(src, lS + 1, lE), tostring(l1)
	local cc0, se0 = math.min(c0, #txt), math.min(math.clamp(d.finish, cs, #src) - lS, #txt)
	local tag = if type(d.code) == "string" and #d.code > 0 then ` [{d.code}]` else ""
	local ind, car = string.gsub(string.sub(txt, 1, cc0), "[^\t]", " "), string.rep("^", math.max(1, se0 - cc0))
	return `line {l1}, col {c0 + 1}{tag}: {d.message}\n  {lStr} | {txt}\n  {string.rep(" ", #lStr)} | {ind}{car}`
end
function Result.formatDiagnostics(self: any): string
	local diags, parts = self.diagnostics, table.create(#self.diagnostics)
	for i = 1, #diags do
		parts[i] = self:formatDiagnostic(diags[i])
	end
	return table.concat(parts, "\n\n")
end
function Result.childCount(self: any, id: number): number
	local n = 0
	eachChild(self.arena, id, function(): boolean?
		n += 1
		return nil
	end)
	return n
end
function Result.childAt(self: any, id: number, index: number): number
	assert(isInt(index) and index >= 1, "child index must be positive")
	local n, found = 0, 0
	eachChild(self.arena, id, function(cid): boolean?
		n += 1
		found = if n == index then cid else found
		return if n == index then false else nil
	end)
	return found
end
function Result.forEachChild(self: any, id: number, fn: (number) -> boolean?)
	assert(isInt(id) and id >= 0, "forEachChild nodeId must be a non-negative integer")
	assert(type(fn) == "function", "forEachChild callback must be a function")
	eachChild(self.arena, id, fn)
end
function Result.visit(self: any, visitor: any)
	local onEnter: ((number, number, number) -> boolean?)?, onLeave: ((number, number, number) -> ())? = nil, nil
	if type(visitor) == "function" then
		onEnter = visitor :: (number, number, number) -> boolean?
	else
		assert(type(visitor) == "table", "visit expects a function or AstVisitor table")
		for k, v in visitor do
			assert(k == "enter" or k == "leave", "Unknown AstVisitor key: " .. tostring(k))
			assert(type(v) == "function", `AstVisitor.{k} must be a function`)
		end
		onEnter, onLeave = (visitor :: Types.AstVisitor).enter, (visitor :: Types.AstVisitor).leave
	end
	if self.root == 0 or (onEnter == nil and onLeave == nil) then
		return
	end
	local arena, kinds, depth = self.arena, self.arena.kinds, 0
	local function walk(id: number): boolean?
		local d, k = depth, kinds[id] or 0
		if not (onEnter ~= nil and onEnter(id, k, d) == false) then
			depth = d + 1
			eachChild(arena, id, walk)
			depth = d
		end
		if onLeave ~= nil then
			onLeave(id, k, d)
		end
		return nil
	end
	walk(self.root)
end
function Result.reconstruct(self: any): string
	local tape, src = self.tape, self.source
	if not tape then
		return src
	end
	local parts, cur = table.create(tape.count), 0
	for i = 1, tape.count do
		assert(tape.starts[i] == cur, "lossless tape has a gap or overlap")
		cur = tape.finishes[i]
		parts[i] = string.sub(src, tape.starts[i] + 1, cur)
	end
	assert(cur == #src, "lossless tape does not cover source")
	return table.concat(parts)
end
local function parseEntry(st: any, e: string): number
	st:advance()
	local root = if e == "expression"
		then RT.expression(st)
		elseif e == "type" then TP.parseType(st)
		else RT.parseChunk(st)
	if st.kind ~= 0 and (e == "chunk" or st.options.requireEOF) then
		st:report(st.start, st.finish, "Expected <eof>, got " .. st:tokenName())
	end
	return root
end
local function run(source: string, opts: any, entry: string, scratch: any?): any
	local lex = Lexer.new(source, opts, scratch)
	local arena = Arena.new(lex.symbols, #source, lex.ownSymbolMap)
	local st = State.new(lex, arena, opts, scratch)
	local ok, res: any = pcall(parseEntry, st, entry)
	arena.nodeCount, arena.bindingCount = st.nodeCount, st.bindingCount
	local diags = st.diagnostics
	local status, root = if #diags == 0 then "ok" else "syntaxError", if ok then res else 0
	if not ok then
		if type(res) ~= "table" or not res.parserSignal then
			error(res, 0)
		end
		status = res.parserSignal
		if status == "limit" then
			local m = res.message or "Parser limit exceeded"
			diags[#diags + 1] =
				{ start = res.start or st.start, finish = res.finish or st.finish, message = m, code = "limit" }
		end
	end
	lex:retainTail()
	local prof = if type(opts.profile) == "table" then "custom" else opts.profile or "upstream"
	local r: any =
		setmetatable({ status = status, root = root, arena = arena, source = source, diagnostics = diags }, Result)
	r.lineStarts, r.comments, r.hotcomments, r.tape, r.flags, r.profile =
		lex.lineStarts, lex.comments, lex.hotcomments, lex.tape, opts.flags, prof
	r.lineStartsComplete = ok and st.kind == 0 and lex.i > lex.length
	if ok then
		completeLines(r)
	end
	return r
end
local function options(value: any): (any, ParseOptions)
	if value == nil then
		return DEF_OPTS, DEF_PUB
	elseif type(value) ~= "table" or getmetatable(value) ~= nil then
		local m = if type(value) ~= "table" then "must be a table" else "must not have a metatable"
		CallerError.throw("parse options " .. m, 2)
	end
	local out: { [string]: any } = {}
	for key, val in next, value :: { [any]: any } do
		local k = if type(key) == "string" then OPT_KIND[key] else nil
		if not k then
			CallerError.throw(`Unknown parse option: {tostring(key)}{Suggest.hint(key, OPT_KIND)}`, 2)
		elseif k == 1 and type(val) ~= "boolean" then
			CallerError.throw(key .. " must be a boolean", 2)
		elseif k == 2 and (not isInt(val) or (val :: any) < 1 or (val :: any) >= math.huge) then
			CallerError.throw(key .. " must be a finite positive integer", 2)
		elseif k == 3 and type(val) ~= "function" then
			CallerError.throw("checkpoint must be a function", 2)
		end
		out[key] = val
	end
	local flags = Profiles.resolve(out.profile)
	out.allowDeclarationSyntax = if out.allowDeclarationSyntax == nil then false else out.allowDeclarationSyntax
	out.captureComments = if out.captureComments == nil then out.lossless == true else out.captureComments
	local pub: { [string]: any }, p = table.clone(out), out.profile
	out.flags = flags
	pub.profile = if p == nil then "upstream" elseif type(p) == "table" then table.freeze(table.clone(p)) else p
	return table.freeze(out), (table.freeze(pub) :: unknown) :: ParseOptions
end
local SK_S = "locals localStack recoveryStack symbolMap shortSymMap braces listScratch auxScratch exportBindings"
local SCRATCH_KEYS = string.split(SK_S, " ")
local function newScratch(): { [string]: any }
	local s: { [string]: any } = {}
	for _, k in SCRATCH_KEYS do
		s[k] = {}
	end
	return s
end
local function releaseScratch(s: any): any
	for _, k in SCRATCH_KEYS do
		table.clear(s[k])
	end
	local lex, st = s.lexer, s.state
	if lex ~= nil then
		lex.source, lex.value, lex.cache.value, lex.symbols, lex.lineStarts, lex.comments, lex.hotcomments, lex.tape =
			"", nil, nil, nil, nil, nil, nil, nil
	end
	if st ~= nil then
		st.lexer, st.arena, st.nodes, st.kinds, st.starts, st.finishes, st.bindings = nil, nil, nil, nil, nil, nil, nil
		st.source, st.diagnostics, st.value, st.moduleReturn, st.endMismatchLine, st.endMismatchKind =
			"", nil, nil, false, nil, nil
	end
	return s
end
local Parser: any = {}
local function makeEntry(name: string, entry: string)
	return function(source: string, opts: ParseOptions?): ParseResult
		if type(source) ~= "string" then
			CallerError.throw(`Parser.{name} expected source string, got {type(source)}`, 2)
		end
		return run(source, (options(opts)), entry)
	end
end
Parser.parse, Parser.parseExpression, Parser.parseType =
	makeEntry("parse", "chunk"), makeEntry("parseExpression", "expression"), makeEntry("parseType", "type")
function Parser.newContext(opts: ParseOptions?): ParserContext
	local settings, publicOpts = options(opts)
	local scratch, active: thread?, gen, ctx: any = newScratch(), nil, 0, nil
	local function exec(self: any, src: string, entry: string): any
		if self ~= ctx then
			CallerError.throw("invalid parser context receiver", 2)
		elseif type(src) ~= "string" then
			CallerError.throw("ParserContext expected source string, got " .. type(src), 2)
		elseif active ~= nil and coroutine.status(active) ~= "dead" then
			CallerError.throw("Parser context is already in use", 2)
		elseif active ~= nil then
			ctx:reset()
		end
		gen += 1
		local myGen, rs = gen, scratch
		active, self.busy = coroutine.running(), true
		local ok, res = pcall(run, src, settings, entry, rs)
		if gen == myGen then
			scratch, active, self.busy = if #src > 262144 then newScratch() else releaseScratch(rs), nil, false
		end
		return if ok then res else error(res, 0)
	end
	local function bind(e: string)
		return function(self: any, src: string): any
			return exec(self, src, e)
		end
	end
	local r: any = { busy = false, options = publicOpts, parse = bind("chunk") }
	r.parseExpression, r.parseType = bind("expression"), bind("type")
	r.reset = function(self: any)
		if self ~= ctx then
			CallerError.throw("invalid parser context receiver", 2)
		end
		gen, scratch, active, self.busy = gen + 1, newScratch(), nil, false
	end
	ctx = r
	return r
end
type E = (string, ParseOptions?) -> ParseResult
return table.freeze(
		Parser
	) :: { parse: E, parseExpression: E, parseType: E, newContext: (ParseOptions?) -> ParserContext }

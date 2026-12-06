--!strict
-- Universal property contract suites (`sert.laws`): `codec`, `order`, `algebra`, `differential`, `metamorphic`, and `complexity`.
local assertions = require("../core/assert")
local format = require("../core/format")
local gen = require("./gen")
local prop = require("../prop")
local propInternal = require("./internal")
local registry = require("../core/registry")
local util = require("../core/util")

export type Generator<T> = gen.Generator<T>
export type Equals<T> = (a: T, b: T) -> boolean
export type PropOptions = prop.PropOptions
export type TestOptions = registry.TestOptions
export type CodecSpec<T = any, E = any> = {
	name: string?,
	gen: Generator<T>,
	encode: (value: T) -> E,
	decode: (encoded: E) -> T,
	eq: Equals<T>?,
	decodedEq: Equals<T>?,
	encodedEq: Equals<E>?,
	deterministic: boolean?,
}
export type OrderSpec<T = any> = { name: string?, gen: Generator<T>, lt: (a: T, b: T) -> boolean, eq: Equals<T>? }
export type AlgebraSpec<T = any> = {
	name: string?,
	gen: Generator<T>,
	op: (a: T, b: T) -> T,
	identity: any,
	hasIdentity: boolean?,
	associative: boolean?,
	commutative: boolean?,
	idempotent: boolean?,
	inverse: ((a: T) -> T)?,
	eq: Equals<T>?,
}
export type DifferentialSpec<A = any, B = any> = {
	name: string?,
	gen: Generator<A>,
	sut: (input: A) -> B,
	oracle: (input: A) -> B,
	eq: Equals<B>?,
}
export type MetamorphicRelation<A = any, B = any> = {
	transform: (input: A, g: prop.GenContext) -> A,
	relate: (origInput: A, origOut: B, txInput: A, txOut: B) -> (),
}
export type MetamorphicSpec<A = any, B = any> = {
	name: string?,
	gen: Generator<A>,
	sut: (input: A) -> B,
	relations: { [string]: MetamorphicRelation<A, B> },
}
export type ComplexityBound = "O(1)" | "O(log n)" | "O(n)" | "O(n log n)"
export type ComplexitySpec<Input = any> = {
	name: string?,
	bound: ComplexityBound,
	sizes: { number }?,
	gen: (n: number) -> Input,
	sut: ((input: Input) -> any)?,
	measure: ((input: Input) -> number)?,
}
export type CodecLawFn =
	(<T, E>(name: string, spec: CodecSpec<T, E>, options: PropOptions?) -> ())
	& (<T, E>(spec: CodecSpec<T, E>, options: PropOptions?) -> ())
export type OrderLawFn =
	(<T>(name: string, spec: OrderSpec<T>, options: PropOptions?) -> ())
	& (<T>(spec: OrderSpec<T>, options: PropOptions?) -> ())
export type AlgebraLawFn =
	(<T>(name: string, spec: AlgebraSpec<T>, options: PropOptions?) -> ())
	& (<T>(spec: AlgebraSpec<T>, options: PropOptions?) -> ())
export type DifferentialLawFn =
	(<A, B>(name: string, spec: DifferentialSpec<A, B>, options: PropOptions?) -> ())
	& (<A, B>(spec: DifferentialSpec<A, B>, options: PropOptions?) -> ())
export type MetamorphicLawFn = (
	nameOrSpec: string | MetamorphicSpec<any, any>,
	specOrOpts: (MetamorphicSpec<any, any> | PropOptions)?,
	options: PropOptions?
) -> ()
export type ComplexityLawFn = (
	nameOrSpec: string | ComplexitySpec<any>,
	specOrOpts: (ComplexitySpec<any> | TestOptions)?,
	options: TestOptions?
) -> ()
export type Laws = {
	codec: CodecLawFn,
	order: OrderLawFn,
	algebra: AlgebraLawFn,
	differential: DifferentialLawFn,
	metamorphic: MetamorphicLawFn,
	complexity: ComplexityLawFn,
}

local SPEC_FIELDS: { [string]: { string } } = {
	codec = string.split("decode decodedEq deterministic encode encodedEq eq gen name", " "),
	order = string.split("eq gen lt name", " "),
	algebra = string.split("associative commutative eq gen hasIdentity idempotent identity inverse name op", " "),
	differential = string.split("eq gen name oracle sut", " "),
	metamorphic = string.split("gen name relations sut", " "),
	complexity = string.split("bound gen measure name sizes sut", " "),
}
local VALID_BOUNDS = util.toSet({ "O(1)", "O(log n)", "O(n)", "O(n log n)" })
local DEFAULT_SIZES, repr = { 64, 256, 1024, 4096 }, format.repr
local function failOut(m: string): never error(m, util.outside()) end
local function reqFn(w: string, field: string, v: any): (any) -> any
	if type(v) ~= "function" then failOut(`{w}: expected spec.{field} to be a function, got {util.typeof(v)}`) end
	return v :: any
end

local function resolve(
	kind: string,
	nameOrSpec: any,
	maybeSpec: any,
	maybeOptions: any
): (string, { [string]: any }, any, string)
	local isTable = type(nameOrSpec) == "table"
	if not isTable and type(nameOrSpec) ~= "string" then
		failOut(`sert.laws.{kind}: expected a name string or a spec table, got {util.typeof(nameOrSpec)}`)
	end
	if not isTable and type(maybeSpec) == "table" and maybeSpec.gen == nil and maybeOptions ~= nil then
		failOut(`sert.laws.{kind}: pass the spec before the options: sert.laws.{kind}(name, spec, opts?)`)
	end
	local spec, opts: any = if isTable then nameOrSpec else maybeSpec, if isTable then maybeSpec else maybeOptions
	local name: string = if isTable then (spec.name or `{kind} laws`) else nameOrSpec
	local w = `sert.laws.{kind}("{name}")`
	if type(spec) ~= "table" then failOut(`{w}: expected a spec table, got {util.typeof(spec)}`) end
	registry.checkKeys(w, "spec field", spec, SPEC_FIELDS[kind])
	registry.checkKeys(
		w,
		"option",
		opts,
		if kind == "complexity" then registry.TEST_OPTIONS else propInternal.PROP_OPTIONS
	)
	if type(spec.gen) ~= "function" then
		failOut(`{w}: expected spec.gen to be a generator function, got {util.typeof(spec.gen)}`)
	end
	return name, spec, opts, w
end

local function checkEq(eqFn: ((any, any) -> boolean)?, got: any, want: any, label: string, why: string)
	if eqFn ~= nil then
		assertions.ok(eqFn(got, want), `{label}: expected {repr(want)}, got {repr(got)}`)
	else
		assertions.eq(got, want, why)
	end
end

local laws: { [string]: any } = {}

function laws.codec(a: any, b: any?, c: PropOptions?)
	local name, spec, opts, w = resolve("codec", a, b, c)
	if type(spec.encode) ~= "function" or type(spec.decode) ~= "function" then
		failOut(`{w}: expected spec.encode and spec.decode to be functions`)
	end
	local genFn: Generator<any>, enc: (any) -> any, dec: (any) -> any = spec.gen, spec.encode :: any, spec.decode :: any
	local valEq: ((any, any) -> boolean)?, encEq: ((any, any) -> boolean)?, det =
		spec.decodedEq or spec.eq, spec.encodedEq, spec.deterministic ~= false
	prop(name, function(g)
		local x = genFn(g)
		g:note(function() return `value: {repr(x)}` end)
		local e1, e2 = enc(x), enc(x)
		if det then checkEq(encEq, e1, e2, "codec determinism", "codec determinism: encode(x) must equal encode(x)") end
		local d1 = dec(e1)
		checkEq(valEq, d1, x, "codec round-trip", "codec round-trip: decode(encode(x)) must equal x")
		if det then
			checkEq(
				encEq,
				enc(d1),
				e1,
				"codec idempotence",
				"codec idempotence: encode(decode(encode(x))) must equal encode(x)"
			)
		else
			checkEq(
				valEq,
				dec(e2),
				x,
				"codec second round-trip",
				"codec round-trip: decode(encode(x)) must equal x across non-deterministic encodings"
			)
			checkEq(
				valEq,
				dec(enc(d1)),
				d1,
				"codec decoded stability",
				"codec round-trip: decode(encode(decode(encode(x)))) must equal decode(encode(x))"
			)
		end
	end, opts)
end

function laws.order(a: any, b: any?, c: PropOptions?)
	local name, spec, opts, w = resolve("order", a, b, c)
	local genFn: Generator<any>, lt: (any, any) -> boolean, hasEq =
		spec.gen, reqFn(w, "lt", spec.lt) :: any, spec.eq ~= nil
	local eqFn: (any, any) -> boolean = spec.eq or function() return false end
	prop(name, function(g)
		local x, y, z = genFn(g), genFn(g), genFn(g)
		g:note(function() return `a={repr(x)}, b={repr(y)}, c={repr(z)}` end)
		for _, v in { x, y, z } :: { any } do
			assertions.ok(not lt(v, v), `order irreflexivity failed for {repr(v)}`)
			if hasEq then assertions.ok(eqFn(v, v), `order eq reflexivity failed for {repr(v)}`) end
		end
		local ab, ba, bc, cb, ac, ca = lt(x, y), lt(y, x), lt(y, z), lt(z, y), lt(x, z), lt(z, x)
		for _, p in { { ab, ba, x, y } :: { any }, { bc, cb, y, z }, { ac, ca, x, z } } do
			if p[1] then assertions.ok(not p[2], `order asymmetry failed for {repr(p[3])} and {repr(p[4])}`) end
			if hasEq then
				local inc = not p[1] and not p[2]
				assertions.ok(
					eqFn(p[3], p[4]) == inc and eqFn(p[4], p[3]) == inc,
					`order eq consistency failed for {repr(p[3])} and {repr(p[4])}`
				)
			end
		end
		for _, t in
			{
				{ ab, bc, ac, x, y, z } :: { any },
				{ cb, ba, ca, z, y, x },
				{ ac, cb, ab, x, z, y },
				{ bc, ca, ba, y, z, x },
				{ ba, ac, bc, y, x, z },
				{ ca, ab, cb, z, x, y },
			}
		do
			if t[1] and t[2] then
				assertions.ok(t[3], `order transitivity failed for {repr(t[4])} < {repr(t[5])} < {repr(t[6])}`)
			end
		end
		local eAB, eBC, eAC = not ab and not ba, not bc and not cb, not ac and not ca
		if (eAB and eBC and not eAC) or (eAB and eAC and not eBC) or (eBC and eAC and not eAB) then
			assertions.fail(`order equivalence transitivity failed for {repr(x)}, {repr(y)}, {repr(z)}`)
		end
	end, opts)
end

function laws.algebra(a: any, b: any?, c: PropOptions?)
	local name, spec, opts, w = resolve("algebra", a, b, c)
	local genFn: Generator<any>, op: (any, any) -> any, eqFn: ((any, any) -> boolean)? =
		spec.gen, reqFn(w, "op", spec.op) :: any, spec.eq
	local hasId = if spec.hasIdentity ~= nil then spec.hasIdentity == true else spec.identity ~= nil
	if spec.inverse ~= nil then
		if not hasId then failOut(`{w}: spec.inverse requires spec.identity (or hasIdentity = true)`) end
		reqFn(w, "inverse", spec.inverse)
	end
	local pfx, id = `{name} [algebra laws]`, spec.identity
	local function add(cond: boolean, sfx: string, fn: (g: prop.GenContext) -> ())
		if cond then prop(`{pfx} > {sfx}`, fn, opts) end
	end
	add(spec.associative ~= false, "associative", function(g)
		local x, y, z = genFn(g), genFn(g), genFn(g)
		g:note(function() return `a={repr(x)}, b={repr(y)}, c={repr(z)}` end)
		checkEq(
			eqFn,
			op(op(x, y), z),
			op(x, op(y, z)),
			"algebra associativity",
			"algebra associativity: op(op(a, b), c) must equal op(a, op(b, c))"
		)
	end)
	add(hasId, "identity", function(g)
		local x = genFn(g)
		g:note(function() return `a={repr(x)}, identity={repr(id)}` end)
		checkEq(eqFn, op(x, id), x, "algebra right identity", "algebra right identity: op(a, identity) must equal a")
		checkEq(eqFn, op(id, x), x, "algebra left identity", "algebra left identity: op(identity, a) must equal a")
	end)
	add(spec.commutative == true, "commutative", function(g)
		local x, y = genFn(g), genFn(g)
		g:note(function() return `a={repr(x)}, b={repr(y)}` end)
		checkEq(
			eqFn,
			op(x, y),
			op(y, x),
			"algebra commutativity",
			"algebra commutativity: op(a, b) must equal op(b, a)"
		)
	end)
	add(spec.idempotent == true, "idempotent", function(g)
		local x = genFn(g)
		g:note(function() return `a={repr(x)}` end)
		checkEq(eqFn, op(x, x), x, "algebra idempotence", "algebra idempotence: op(a, a) must equal a")
	end)
	add(spec.inverse ~= nil, "inverse", function(g)
		local x = genFn(g)
		local inv = (spec.inverse :: any)(x)
		g:note(function() return `a={repr(x)}, identity={repr(id)}` end)
		checkEq(
			eqFn,
			op(x, inv),
			id,
			"algebra right inverse",
			"algebra right inverse: op(a, inverse(a)) must equal identity"
		)
		checkEq(
			eqFn,
			op(inv, x),
			id,
			"algebra left inverse",
			"algebra left inverse: op(inverse(a), a) must equal identity"
		)
	end)
end

function laws.differential(a: any, b: any?, c: PropOptions?)
	local name, spec, opts, w = resolve("differential", a, b, c)
	if type(spec.sut) ~= "function" or type(spec.oracle) ~= "function" then
		failOut(`{w}: expected spec.sut and spec.oracle to be functions`)
	end
	local genFn: Generator<any>, sut: (any) -> any, oracle: (any) -> any, eqFn: ((any, any) -> boolean)? =
		spec.gen, spec.sut :: any, spec.oracle :: any, spec.eq
	prop(`{name} [differential laws]`, function(g)
		local x = genFn(g)
		g:note(function() return `input: {repr(x)}` end)
		checkEq(eqFn, sut(x), oracle(x), "differential law", "differential law: sut(x) must equal oracle(x)")
	end, opts)
end

function laws.metamorphic(a: any, b: any?, c: PropOptions?)
	local name, spec, opts, w = resolve("metamorphic", a, b, c)
	local genFn: Generator<any>, sut: (any) -> any, po: PropOptions? = spec.gen, reqFn(w, "sut", spec.sut), opts
	if type(spec.relations) ~= "table" then
		failOut(`{w}: expected spec.relations to be a table, got {util.typeof(spec.relations)}`)
	end
	local keys = util.sortedKeys(spec.relations)
	if #keys == 0 then failOut(`{w}: spec.relations must not be empty`) end
	local compiled: { { key: string, transform: (any, prop.GenContext) -> any, relate: (any, any, any, any) -> () } } =
		{}
	for i, k in keys do
		local rel = spec.relations[k]
		if type(rel) ~= "table" then failOut(`{w}: relation "{k}" must be a table, got {util.typeof(rel)}`) end
		registry.checkKeys(`{w}.relations["{k}"]`, "field", rel, { "relate", "transform" })
		if type(rel.transform) ~= "function" or type(rel.relate) ~= "function" then
			failOut(`{w}: relation "{k}" must define transform and relate functions`)
		end
		compiled[i] = { key = k, transform = rel.transform, relate = rel.relate }
	end
	local dOpts: registry.DescribeOptions? = if po ~= nil
		then { file = po.file, target = po.target, skip = po.skip, focus = po.focus }
		else nil
	registry.api.describe(name, function()
		for _, e in compiled do
			prop(e.key, function(g)
				local oi = genFn(g)
				local ti = e.transform(oi, g)
				local oo, to = sut(oi), sut(ti)
				g:note(
					function()
						return `origInput: {repr(oi)}\ntxInput: {repr(ti)}\norigOut: {repr(oo)}\ntxOut: {repr(to)}`
					end
				)
				e.relate(oi, oo, ti, to)
			end, po)
		end
	end, dOpts)
end

local function theoRatio(bound: string, n1: number, n2: number): number
	if bound == "O(1)" then
		return 1
	elseif bound == "O(log n)" then
		return math.log(math.max(n2, 2)) / math.log(math.max(n1, 2))
	elseif bound == "O(n)" then
		return n2 / n1
	end
	return (n2 * math.log(math.max(n2, 2))) / (n1 * math.log(math.max(n1, 2)))
end
local function timeBatch(fn: (any) -> any, inp: any, iters: number): number
	local s = os.clock()
	for _ = 1, iters do
		local _ = fn(inp)
	end
	return os.clock() - s
end

function laws.complexity(a: any, b: any?, c: TestOptions?)
	local name, spec, rawOpts, w = resolve("complexity", a, b, c)
	local bVal: any = spec.bound
	if type(bVal) ~= "string" or not VALID_BOUNDS[bVal] then
		failOut(`{w}: expected bound "O(1)", "O(log n)", "O(n)", or "O(n log n)", got {repr(bVal)}`)
	end
	local bound: string, mFn: ((any) -> number)?, sutFn: ((any) -> any)? = bVal, spec.measure, spec.sut
	if mFn ~= nil then reqFn(w, "measure", mFn) end
	if sutFn ~= nil then reqFn(w, "sut", sutFn) end
	if mFn == nil and sutFn == nil then failOut(`{w}: expected either spec.measure or spec.sut to be provided`) end
	local rawSizes: any = if spec.sizes ~= nil then spec.sizes else DEFAULT_SIZES
	if type(rawSizes) ~= "table" or #rawSizes < 2 then
		failOut(`{w}: expected spec.sizes array with at least 2 sizes`)
	end
	local sizes: { number } = {}
	for i = 1, #rawSizes do
		local sz = rawSizes[i]
		if type(sz) ~= "number" or sz ~= sz or sz == math.huge or sz < 2 then
			failOut(`{w}: expected sizes[{i}] >= 2, got {repr(sz)}`)
		end
		if i > 1 and sz <= sizes[i - 1] then
			failOut(`{w}: expected strictly increasing sizes ({sizes[i - 1]} < {sz})`)
		end
		sizes[i] = sz
	end
	local genFn: (number) -> any = spec.gen
	registry.api.test(name, function()
		local inputs: { any } = table.create(#sizes)
		for i, n in sizes do
			inputs[i] = genFn(n)
		end
		if mFn ~= nil then
			local fn, slack, costs: { number } = mFn, if bound == "O(1)" then 1.75 else 1.8, table.create(#sizes, 0)
			for i, inp in inputs do
				local cost = fn(inp)
				if type(cost) ~= "number" or cost ~= cost or cost < 0 then
					error(`{w}: measure returned invalid cost {repr(cost)} at n={sizes[i]}`, 0)
				end
				costs[i] = cost
			end
			for i = 1, #sizes - 1 do
				local n1, n2, c1, c2 = sizes[i], sizes[i + 1], costs[i], costs[i + 1]
				local ratio = if c1 == 0 and c2 == 0 then 1 elseif c1 <= 0 then math.huge else c2 / c1
				local lim = slack * theoRatio(bound, n1, n2)
				assertions.le(
					ratio,
					lim,
					`{w} [{bound}] exceeded scaling bound from n={n1} (cost={c1}) to n={n2} (cost={c2}): ratio {string.format(
						"%.3f",
						ratio
					)} > limit {string.format("%.3f", lim)}`
				)
			end
			return
		end
		local fn = sutFn :: (any) -> any
		local function cal(inp: any): number
			local it = 1
			while it < 32768 and timeBatch(fn, inp, it) < 0.001 do
				it *= 2
			end
			return it
		end
		for i = 1, #sizes - 1 do
			local n1, n2, i1, i2 = sizes[i], sizes[i + 1], inputs[i], inputs[i + 1]
			for _ = 1, 3 do
				local _, _ = fn(i1), fn(i2)
			end
			local it1, it2, ratios: { number } = cal(i1), cal(i2), table.create(7, 0)
			for tr = 1, 7 do
				local t1, t2 = 0, 0
				if tr % 2 == 1 then
					t1, t2 = timeBatch(fn, i1, it1), timeBatch(fn, i2, it2)
				else
					t2, t1 = timeBatch(fn, i2, it2), timeBatch(fn, i1, it1)
				end
				ratios[tr] = (math.max(t2, 1e-9) / it2) / (math.max(t1, 1e-9) / it1)
			end
			table.sort(ratios)
			local lim = 2.2 * theoRatio(bound, n1, n2)
			assertions.le(
				ratios[4],
				lim,
				`{w} [{bound}] exceeded timed ratio from n={n1} to n={n2}: median ratio {string.format(
					"%.3f",
					ratios[4]
				)} > limit {string.format("%.3f", lim)}`
			)
		end
	end, rawOpts :: TestOptions?)
end

return (laws :: any) :: Laws

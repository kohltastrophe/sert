--!strict
--!optimize 2
--!native
-- Numeric result-local IDs, fixed-shape records, flat child-list storage.
local Types = require("./Types")
local tc, rshift = table.create, bit32.rshift
local Arena = {}
Arena.__index = Arena
local kindNames: { string } = table.freeze(
	string.split(
		"AstAttr AstExprGroup AstExprConstantNil AstExprConstantBool AstExprConstantNumber AstExprConstantString"
			.. " AstExprLocal AstExprGlobal AstExprVarargs AstExprCall AstExprIndexName AstExprIndexExpr AstExprFunction"
			.. " AstExprTable AstExprUnary AstExprBinary AstExprTypeAssertion AstExprIfElse AstExprInterpString"
			.. " AstExprError AstExprInstantiate AstStatBlock AstStatIf AstStatWhile AstStatRepeat AstStatBreak"
			.. " AstStatContinue AstStatReturn AstStatExpr AstStatLocal AstStatFor AstStatForIn AstStatAssign"
			.. " AstStatCompoundAssign AstStatFunction AstStatLocalFunction AstStatTypeAlias AstStatTypeFunction"
			.. " AstStatDeclareGlobal AstStatDeclareFunction AstStatDeclareExternType AstStatClass AstStatError"
			.. " AstGenericType AstGenericTypePack AstTypeReference AstTypeTable AstTypeFunction AstTypeTypeof"
			.. " AstTypeOptional AstTypeUnion AstTypeIntersection AstTypeError AstTypeSingletonBool"
			.. " AstTypeSingletonString AstTypeGroup AstTypePackExplicit AstTypePackVariadic AstTypePackGeneric"
			.. " AstTableProp AstTableIndexer AstArgumentName AstDeclaredExternTypeProperty AstClassProperty AstClassMethod",
		" "
	)
)
local Kinds: { [string]: number } = {}
for i, name in kindNames do
	Kinds[name] = i
end
table.freeze(Kinds)
export type ArenaImpl = Types.Arena & {
	nodeCount: number,
	numLists: number,
	listValueCount: number,
	bindingCount: number,
	symbolMap: { [string]: number }?,
	add: (self: ArenaImpl, node: any) -> number,
	list: (self: ArenaImpl, items: { any }) -> number,
	list1: (self: ArenaImpl, item: any) -> number,
	listFromRange: (self: ArenaImpl, scratch: { any }, startIdx: number, count: number) -> number,
	listHasProp: (self: ArenaImpl, id: number, prop: string, expected: any) -> boolean,
}
Arena.Kinds, Arena.kindNames, Arena.kindIds = Kinds :: any, kindNames, Kinds :: any
function Arena.new(symbols: { string }?, sourceBytes: number?, symbolMap: { [string]: number }?): ArenaImpl
	local est = if sourceBytes and sourceBytes > 256 then math.min(131072, math.ceil(sourceBytes * 0.3)) else 32
	local estLists = math.max(16, rshift(est, 1))
	return (
		setmetatable({
			nodes = tc(est),
			kinds = tc(est),
			starts = tc(est),
			finishes = tc(est),
			hasTypeAnnotations = false,
			hasClasses = false,
			nodeCount = 0,
			listFirsts = tc(estLists),
			listCounts = tc(estLists),
			numLists = 0,
			listValues = tc(est),
			listValueCount = 0,
			bindings = tc(math.max(16, rshift(est, 2))),
			bindingCount = 0,
			symbols = symbols or {},
			symbolMap = symbolMap,
		}, Arena) :: any
	) :: ArenaImpl
end
function Arena.add(self: ArenaImpl, node: any): number
	local id = self.nodeCount + 1
	self.nodeCount = id
	self.nodes[id], self.kinds[id], self.starts[id], self.finishes[id] =
		node, node.kind, node.start or 0, node.finish or 0
	return id
end
function Arena.kind(self: Types.Arena, id: number): number
	return if id == 0 then 0 else self.kinds[id] or 0
end
function Arena.kindName(self: Types.Arena, id: number): string
	return if id ~= 0 and self.kinds[id] then kindNames[self.kinds[id]] or "" else ""
end
function Arena.list1(self: ArenaImpl, item: any): number
	local first, id = self.listValueCount + 1, self.numLists + 1
	self.listValueCount, self.numLists = first, id
	self.listValues[first], self.listFirsts[id], self.listCounts[id] = item, first, 1
	return id
end
function Arena.listFromRange(self: ArenaImpl, scratch: { any }, startIdx: number, count: number): number
	if count <= 0 then
		return 0
	end
	local values, first, id = self.listValues, self.listValueCount + 1, self.numLists + 1
	self.listValueCount, self.numLists = first + count - 1, id
	if count == 1 then
		values[first] = scratch[startIdx]
	else
		table.move(scratch, startIdx, startIdx + count - 1, first, values)
	end
	self.listFirsts[id], self.listCounts[id] = first, count
	return id
end
function Arena.list(self: ArenaImpl, items: { any }): number
	local n = #items
	return if n == 0 then 0 elseif n == 1 then Arena.list1(self, items[1]) else Arena.listFromRange(self, items, 1, n)
end
function Arena.listCount(self: Types.Arena, id: number): number
	return if type(id) == "number" and id > 0 then self.listCounts[id] or 0 else 0
end
function Arena.listAt(self: Types.Arena, id: number, index: number): any
	local count = if type(id) == "number" and id > 0 then self.listCounts[id] else nil
	return if count and index >= 1 and index <= count then self.listValues[self.listFirsts[id] + index - 1] else nil
end
function Arena.listItems(self: Types.Arena, id: number): { any }
	local n = if type(id) == "number" and id > 0 then self.listCounts[id] else nil
	return if n and n > 0
		then table.move(self.listValues, self.listFirsts[id], self.listFirsts[id] + n - 1, 1, tc(n))
		else {}
end
function Arena.listHasProp(self: ArenaImpl, id: number, prop: string, expected: any): boolean
	if id <= 0 then
		return false
	end
	local first, values, nodes = self.listFirsts[id], self.listValues, self.nodes
	for i = 0, self.listCounts[id] - 1 do
		local item = nodes[values[first + i]]
		if item and item[prop] == expected then
			return true
		end
	end
	return false
end
return table.freeze(Arena)

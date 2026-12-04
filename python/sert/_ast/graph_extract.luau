--!strict
-- Extracts static string and Roblox instance-chain `require(...)` dependencies from an Ouro ParseResult.

local Arena = require("../_ouro/Arena")
local Util = require("./util")
local K = Arena.Kinds

local GraphExtract = {}

type Chain = { root: string, segments: { string } }

local SERVICE_METHODS: { [string]: boolean } = {
	GetService = true,
	getService = true,
	FindService = true,
}

local CHILD_METHODS: { [string]: boolean } = {
	WaitForChild = true,
	FindFirstChild = true,
}

local function unwrapChainExpr(arena: any, id: number): number
	local nodes = arena.nodes
	local kinds = arena.kinds
	while id ~= 0 do
		local k = kinds[id]
		if k == K.AstExprGroup or k == K.AstExprTypeAssertion then
			id = nodes[id].expr
		else
			break
		end
	end
	return id
end

local function cloneChain(c: Chain): Chain
	return {
		root = c.root,
		segments = table.clone(c.segments),
	}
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

local function isRequireCall(arena: any, id: number): boolean
	id = unwrapChainExpr(arena, id)
	if id == 0 or arena.kinds[id] ~= K.AstExprCall then return false end
	local n = arena.nodes[id]
	local fId = Util.unwrapGroup(arena, n.func)
	if fId == 0 then return false end
	if not n.self and identNameOf(arena, fId) == "require" then return true end
	if n.self and arena.kinds[fId] == K.AstExprIndexName and arena.symbols[arena.nodes[fId].index] == "require" then
		return true
	end
	return false
end

local function parseChain(arena: any, id: number, bindingsById: { [number]: Chain }): Chain?
	local nodes = arena.nodes
	local kinds = arena.kinds
	local symbols = arena.symbols
	local listFirsts = arena.listFirsts
	local listCounts = arena.listCounts
	local listValues = arena.listValues

	id = unwrapChainExpr(arena, id)
	if id == 0 then return nil end

	local k = kinds[id]
	local n = nodes[id]

	if k == K.AstExprGlobal then
		local name = symbols[n.name]
		if name == "game" then
			return { root = "game", segments = {} }
		elseif name == "workspace" then
			return { root = "game", segments = { "Workspace" } }
		elseif name == "script" then
			return { root = "script", segments = {} }
		end
		return nil
	elseif k == K.AstExprLocal then
		local localId: number = n["local"]
		local bound = bindingsById[localId]
		if bound ~= nil then return cloneChain(bound) end
		local b = arena.bindings[localId]
		local name = if b then symbols[b.name] else nil
		if name == "game" then
			return { root = "game", segments = {} }
		elseif name == "workspace" then
			return { root = "game", segments = { "Workspace" } }
		elseif name == "script" then
			return { root = "script", segments = {} }
		end
		return nil
	elseif k == K.AstExprIndexName then
		local prop = symbols[n.index]
		local base = parseChain(arena, n.expr, bindingsById)
		if base ~= nil then
			base.segments[#base.segments + 1] = prop
			return base
		end
		-- Handle `<ident>.game` / `<ident>.workspace` (e.g. `env.game`, `env.workspace`)
		local recvId = unwrapChainExpr(arena, n.expr)
		if recvId ~= 0 and (kinds[recvId] == K.AstExprLocal or kinds[recvId] == K.AstExprGlobal) then
			if prop == "game" then
				return { root = "game", segments = {} }
			elseif prop == "workspace" then
				return { root = "game", segments = { "Workspace" } }
			end
		end
		return nil
	elseif k == K.AstExprIndexExpr then
		local base = parseChain(arena, n.expr, bindingsById)
		if base == nil then return nil end
		local idxId = Util.unwrapGroup(arena, n.index)
		if idxId == 0 or kinds[idxId] ~= K.AstExprConstantString then return nil end
		base.segments[#base.segments + 1] = nodes[idxId].value
		return base
	elseif k == K.AstExprCall and n.self then
		local fId = Util.unwrapGroup(arena, n.func)
		if fId == 0 or kinds[fId] ~= K.AstExprIndexName then return nil end
		local fNode = nodes[fId]
		local method = symbols[fNode.index]
		local argsList = n.args
		if argsList == 0 or listCounts[argsList] == 0 then return nil end
		local firstArg = Util.unwrapGroup(arena, listValues[listFirsts[argsList]])
		if firstArg == 0 or kinds[firstArg] ~= K.AstExprConstantString then return nil end
		local argStr: string = nodes[firstArg].value

		if SERVICE_METHODS[method] then
			local base = parseChain(arena, fNode.expr, bindingsById)
			if base ~= nil then
				if base.root == "game" and #base.segments == 0 then
					base.segments[1] = argStr
					return base
				end
				return nil
			end
			-- Handle `<ident>:GetService("Svc")` (e.g. `env:GetService("ReplicatedStorage")`)
			local recvId = unwrapChainExpr(arena, fNode.expr)
			if recvId ~= 0 and (kinds[recvId] == K.AstExprLocal or kinds[recvId] == K.AstExprGlobal) then
				return { root = "game", segments = { argStr } }
			end
			return nil
		elseif CHILD_METHODS[method] then
			local base = parseChain(arena, fNode.expr, bindingsById)
			if base == nil then return nil end
			base.segments[#base.segments + 1] = argStr
			return base
		end
		return nil
	end

	return nil
end

function GraphExtract.extract(parsed: any): { [string]: any }
	local arena = parsed.arena
	local nodes = arena.nodes
	local kinds = arena.kinds
	local listFirsts = arena.listFirsts
	local listCounts = arena.listCounts
	local listValues = arena.listValues
	local symbols = arena.symbols

	local strRequires: { string } = {}
	local chainRequires: { Chain } = {}
	local bindingsById: { [number]: Chain } = {}

	local function recordRequireArg(argId: number)
		local unwrapped = Util.unwrapGroup(arena, argId)
		if unwrapped == 0 then return end
		if kinds[unwrapped] == K.AstExprConstantString then
			strRequires[#strRequires + 1] = nodes[unwrapped].value
		else
			local chain = parseChain(arena, unwrapped, bindingsById)
			if chain ~= nil then chainRequires[#chainRequires + 1] = chain end
		end
	end

	local walkStat: (id: number) -> ()
	local walkExpr: (id: number) -> ()

	local function walkBlock(blockId: number)
		if blockId == 0 then return end
		if kinds[blockId] ~= K.AstStatBlock then
			walkStat(blockId)
			return
		end
		local body = nodes[blockId].body
		if body == 0 then return end
		local first = listFirsts[body]
		local count = listCounts[body]
		for i = first, first + count - 1 do
			walkStat(listValues[i])
		end
	end

	local function walkExprList(listId: number)
		if listId == 0 then return end
		local first = listFirsts[listId]
		local count = listCounts[listId]
		for i = first, first + count - 1 do
			walkExpr(listValues[i])
		end
	end

	walkExpr = function(id: number)
		if id == 0 then return end
		local k = kinds[id]
		local n = nodes[id]
		if
			k == K.AstExprGroup
			or k == K.AstExprTypeAssertion
			or k == K.AstExprInstantiate
			or k == K.AstExprUnary
			or k == K.AstExprIndexName
		then
			walkExpr(n.expr)
		elseif k == K.AstExprBinary then
			walkExpr(n.left)
			walkExpr(n.right)
		elseif k == K.AstExprIndexExpr then
			walkExpr(n.expr)
			walkExpr(n.index)
		elseif k == K.AstExprIfElse then
			walkExpr(n.condition)
			walkExpr(n.trueExpr)
			walkExpr(n.falseExpr)
		elseif k == K.AstExprInterpString or k == K.AstExprError then
			walkExprList(n.expressions)
		elseif k == K.AstExprFunction then
			walkBlock(n.body)
		elseif k == K.AstExprTable then
			local items = n.items
			if items ~= 0 then
				local first = listFirsts[items]
				local count = listCounts[items]
				for i = first, first + count - 1 do
					local item = listValues[i]
					if item.kind == "General" and item.key and item.key ~= 0 then walkExpr(item.key) end
					walkExpr(item.value)
				end
			end
		elseif k == K.AstExprCall then
			local fId = Util.unwrapGroup(arena, n.func)
			local argsList = n.args
			local argCount = if argsList ~= 0 then listCounts[argsList] else 0
			local argFirst = if argsList ~= 0 then listFirsts[argsList] else 0

			if fId ~= 0 and argCount >= 1 then
				if
					(not n.self and identNameOf(arena, fId) == "require")
					or (n.self and kinds[fId] == K.AstExprIndexName and symbols[nodes[fId].index] == "require")
				then
					recordRequireArg(listValues[argFirst])
				elseif not n.self and identNameOf(arena, fId) == "pcall" and argCount >= 2 then
					local fnArg = Util.unwrapGroup(arena, listValues[argFirst])
					if fnArg ~= 0 and identNameOf(arena, fnArg) == "require" then
						recordRequireArg(listValues[argFirst + 1])
					end
				end
			end

			walkExpr(n.func)
			walkExprList(argsList)
		end
	end

	walkStat = function(id: number)
		if id == 0 then return end
		local k = kinds[id]
		local n = nodes[id]
		if k == K.AstStatBlock then
			walkBlock(id)
		elseif k == K.AstStatLocal then
			walkExprList(n.values)
			local varsList = n.vars
			local valsList = n.values
			if varsList ~= 0 and valsList ~= 0 then
				local vFirst = listFirsts[varsList]
				local vCount = listCounts[varsList]
				local eFirst = listFirsts[valsList]
				local eCount = listCounts[valsList]
				local limit = math.min(vCount, eCount)
				for i = 0, limit - 1 do
					local bindingId: number = listValues[vFirst + i]
					local valId: number = listValues[eFirst + i]
					if not isRequireCall(arena, valId) then
						local chain = parseChain(arena, valId, bindingsById)
						if chain ~= nil then bindingsById[bindingId] = chain end
					end
				end
			end
		elseif k == K.AstStatAssign then
			walkExprList(n.vars)
			walkExprList(n.values)
			local varsList = n.vars
			local valsList = n.values
			if varsList ~= 0 then
				local vFirst = listFirsts[varsList]
				local vCount = listCounts[varsList]
				local eFirst = if valsList ~= 0 then listFirsts[valsList] else 0
				local eCount = if valsList ~= 0 then listCounts[valsList] else 0
				for i = 0, vCount - 1 do
					local lhsId = Util.unwrapGroup(arena, listValues[vFirst + i])
					if lhsId ~= 0 and kinds[lhsId] == K.AstExprLocal then
						local localId: number = nodes[lhsId]["local"]
						local valId = if i < eCount then listValues[eFirst + i] else 0
						if valId ~= 0 and not isRequireCall(arena, valId) then
							bindingsById[localId] = parseChain(arena, valId, bindingsById) :: any
						else
							bindingsById[localId] = nil
						end
					end
				end
			end
		elseif k == K.AstStatCompoundAssign then
			walkExpr(n.var)
			walkExpr(n.value)
		elseif k == K.AstStatReturn then
			walkExprList(n.list)
		elseif k == K.AstStatExpr then
			walkExpr(n.expr)
		elseif k == K.AstStatIf then
			walkExpr(n.condition)
			walkBlock(n.thenbody)
			if n.elsebody ~= 0 then walkStat(n.elsebody) end
		elseif k == K.AstStatWhile then
			walkExpr(n.condition)
			walkBlock(n.body)
		elseif k == K.AstStatRepeat then
			walkBlock(n.body)
			walkExpr(n.condition)
		elseif k == K.AstStatFor then
			walkExpr(n.from)
			walkExpr(n.to)
			walkExpr(n.step)
			walkBlock(n.body)
		elseif k == K.AstStatForIn then
			walkExprList(n.values)
			walkBlock(n.body)
		elseif k == K.AstStatFunction or k == K.AstStatLocalFunction then
			if n.func ~= 0 then walkBlock(nodes[n.func].body) end
		elseif k == K.AstStatClass then
			walkExpr(n.super)
			local members = n.members
			if members ~= 0 then
				local first = listFirsts[members]
				local count = listCounts[members]
				for i = first, first + count - 1 do
					local mId = listValues[i]
					if kinds[mId] == K.AstClassMethod then
						local fn = nodes[mId]["function"]
						if fn ~= 0 then walkBlock(nodes[fn].body) end
					end
				end
			end
		elseif k == K.AstStatError then
			walkExprList(n.expressions)
			local stmts = n.statements
			if stmts ~= 0 then
				local first = listFirsts[stmts]
				local count = listCounts[stmts]
				for i = first, first + count - 1 do
					walkStat(listValues[i])
				end
			end
		end
	end

	walkBlock(parsed.root)

	return {
		strRequires = strRequires,
		chainRequires = chainRequires,
	}
end

return table.freeze(GraphExtract)

--!strict
-- Extracts static string and Roblox instance-chain `require(...)` dependencies from an Ouro ParseResult.

local Arena = require("../_ouro/Arena")
local Util = require("./util")
local K = Arena.Kinds

local GraphExtract = {}

type Chain = { root: string, segments: { string } }

local SERVICE_METHODS: { [string]: boolean } = { GetService = true, getService = true, FindService = true }
local CHILD_METHODS: { [string]: boolean } = { WaitForChild = true, FindFirstChild = true }

local function rootChainForName(name: string?): Chain?
	if name == "game" then return { root = "game", segments = {} } end
	if name == "workspace" then return { root = "game", segments = { "Workspace" } } end
	if name == "script" then return { root = "script", segments = {} } end
	return nil
end

local function isRequireCallee(arena: any, fId: number, isSelf: boolean): boolean
	if fId == 0 then return false end
	if not isSelf and Util.identNameOf(arena, fId) == "require" then return true end
	return arena.kinds[fId] == K.AstExprIndexName and arena.symbols[arena.nodes[fId].index] == "require"
end

local function isRequireCall(arena: any, id: number): boolean
	id = Util.unwrap(arena, id, true)
	if id == 0 or arena.kinds[id] ~= K.AstExprCall then return false end
	local n = arena.nodes[id]
	return isRequireCallee(arena, Util.unwrap(arena, n.func, true), n.self == true)
end

local function parseChain(arena: any, id: number, bindingsById: { [number]: Chain }): Chain?
	local nodes, kinds, symbols = arena.nodes, arena.kinds, arena.symbols
	id = Util.unwrap(arena, id, true)
	if id == 0 then return nil end
	local k, n = kinds[id], nodes[id]

	if k == K.AstExprGlobal then
		return rootChainForName(symbols[n.name])
	elseif k == K.AstExprLocal then
		local localId: number = n["local"]
		local bound = bindingsById[localId]
		if bound ~= nil then return { root = bound.root, segments = table.clone(bound.segments) } end
		local b = arena.bindings[localId]
		return rootChainForName(if b then symbols[b.name] else nil)
	elseif k == K.AstExprIndexName then
		local prop = symbols[n.index]
		local base = parseChain(arena, n.expr, bindingsById)
		if base ~= nil then
			base.segments[#base.segments + 1] = prop
			return base
		end
		local recvId = Util.unwrap(arena, n.expr, true)
		if recvId ~= 0 and (kinds[recvId] == K.AstExprLocal or kinds[recvId] == K.AstExprGlobal) then
			if prop == "game" then return { root = "game", segments = {} } end
			if prop == "workspace" then return { root = "game", segments = { "Workspace" } } end
		end
	elseif k == K.AstExprIndexExpr then
		local base = parseChain(arena, n.expr, bindingsById)
		local idxId = Util.unwrapGroup(arena, n.index)
		if base ~= nil and idxId ~= 0 and kinds[idxId] == K.AstExprConstantString then
			base.segments[#base.segments + 1] = nodes[idxId].value
			return base
		end
	elseif k == K.AstExprCall and n.self then
		local fId = Util.unwrapGroup(arena, n.func)
		if fId == 0 or kinds[fId] ~= K.AstExprIndexName or n.args == 0 or arena.listCounts[n.args] == 0 then
			return nil
		end
		local fNode = nodes[fId]
		local method = symbols[fNode.index]
		local firstArg = Util.unwrapGroup(arena, arena.listValues[arena.listFirsts[n.args]])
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
			local recvId = Util.unwrap(arena, fNode.expr, true)
			if recvId ~= 0 and (kinds[recvId] == K.AstExprLocal or kinds[recvId] == K.AstExprGlobal) then
				return { root = "game", segments = { argStr } }
			end
		elseif CHILD_METHODS[method] then
			local base = parseChain(arena, fNode.expr, bindingsById)
			if base ~= nil then
				base.segments[#base.segments + 1] = argStr
				return base
			end
		end
	end
	return nil
end

function GraphExtract.extract(parsed: any): { [string]: any }
	local arena = parsed.arena
	local nodes, kinds = arena.nodes, arena.kinds
	local listFirsts, listCounts, listValues = arena.listFirsts, arena.listCounts, arena.listValues
	local strRequires: { string }, chainRequires: { Chain }, bindingsById: { [number]: Chain } = {}, {}, {}

	local function recordRequireArg(argId: number)
		local unwrapped = Util.unwrap(arena, argId, true)
		if unwrapped == 0 then return end
		if kinds[unwrapped] == K.AstExprConstantString then
			strRequires[#strRequires + 1] = nodes[unwrapped].value
		else
			local chain = parseChain(arena, unwrapped, bindingsById)
			if chain ~= nil then chainRequires[#chainRequires + 1] = chain end
		end
	end

	Util.walkAst(arena, parsed.root, {
		onExpr = function(_id: number, k: number, n: any)
			if k ~= K.AstExprCall or n.args == 0 or listCounts[n.args] == 0 then return nil end
			local fId = Util.unwrap(arena, n.func, true)
			local argFirst, argCount = listFirsts[n.args], listCounts[n.args]
			if isRequireCallee(arena, fId, n.self == true) then
				recordRequireArg(listValues[argFirst])
			elseif not n.self and Util.identNameOf(arena, fId) == "pcall" and argCount >= 2 then
				local fnArg = Util.unwrap(arena, listValues[argFirst], true)
				if fnArg ~= 0 and isRequireCallee(arena, fnArg, false) then
					recordRequireArg(listValues[argFirst + 1])
				end
			end
			return nil
		end,
		onStat = function(_id: number, k: number, n: any, ctx: any, walk: any)
			if k == K.AstStatLocal then
				walk.exprList(n.values, ctx)
				if n.vars ~= 0 and n.values ~= 0 then
					local vf, ef = listFirsts[n.vars], listFirsts[n.values]
					for i = 0, math.min(listCounts[n.vars], listCounts[n.values]) - 1 do
						local valId: number = listValues[ef + i]
						if not isRequireCall(arena, valId) then
							local chain = parseChain(arena, valId, bindingsById)
							if chain ~= nil then bindingsById[listValues[vf + i]] = chain end
						end
					end
				end
				return false
			elseif k == K.AstStatAssign then
				walk.exprList(n.vars, ctx)
				walk.exprList(n.values, ctx)
				if n.vars ~= 0 then
					local vf, vc = listFirsts[n.vars], listCounts[n.vars]
					local ef = if n.values ~= 0 then listFirsts[n.values] else 0
					local ec = if n.values ~= 0 then listCounts[n.values] else 0
					for i = 0, vc - 1 do
						local lhsId = Util.unwrapGroup(arena, listValues[vf + i])
						if lhsId ~= 0 and kinds[lhsId] == K.AstExprLocal then
							local localId: number = nodes[lhsId]["local"]
							local valId = if i < ec then listValues[ef + i] else 0
							bindingsById[localId] = if valId ~= 0 and not isRequireCall(arena, valId)
								then parseChain(arena, valId, bindingsById) :: any
								else nil
						end
					end
				end
				return false
			end
			return true
		end,
	})

	return { strRequires = strRequires, chainRequires = chainRequires }
end

return table.freeze(GraphExtract)

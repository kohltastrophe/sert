--!strict
--[[
Named parser grammar flag profiles (`upstream`, `studio`, `experimental`) pinned to Luau 0.749 (`Ouro.Profiles`).
[Open Documentation](https://ouro.kohl.gg/guide/pipeline/parsing#profiles)
]]
local CallerError = require("./CallerError")
local Grammar = require("./Grammar")
local Suggest = require("./Suggest")
local Types = require("./Types")
CallerError.registerSource()

local defaults = table.clone(Grammar.defaults) :: { [string]: boolean }
local upstream = table.freeze(table.clone(defaults)) :: Types.ResolvedFlags
local studio = table.clone(defaults)
studio.LuauSolverV2 = true
studio.LuauSingleTypeOptionalPackReturnsAttributeParens = true
studio.LuauAllowGlobalDeclarationToBeCalledClass = true
table.freeze(studio)
local experimental = table.clone(defaults)
for name in experimental do
	experimental[name] = true
end
table.freeze(experimental)

local profiles: { [string]: Types.ResolvedFlags } = table.freeze({
	upstream = upstream,
	studio = studio :: Types.ResolvedFlags,
	experimental = experimental :: Types.ResolvedFlags,
} :: { [string]: Types.ResolvedFlags })

local Profiles = {
	--[[ Frozen map of built-in parser profiles keyed by name (`"upstream"`, `"studio"`, `"experimental"`). [Open Documentation](https://ouro.kohl.gg/guide/pipeline/parsing#profiles) ]]
	named = profiles,
}

--[[ Resolves a built-in profile name or validates a custom `GrammarFlags` table against upstream Luau 0.749 defaults (defaults to `"upstream"` when `value` is `nil`). [Open Documentation](https://ouro.kohl.gg/guide/pipeline/parsing#profiles) ]]
function Profiles.resolve(value: (string | Types.GrammarFlags)?): Types.ResolvedFlags
	if value == nil then
		return upstream
	elseif type(value) == "string" then
		return profiles[value]
			or CallerError.throw("Unknown parser profile: " .. value .. Suggest.hint(value, profiles), 2)
	elseif type(value) ~= "table" then
		CallerError.throw("profile must be a name or flag table", 2)
	elseif getmetatable(value :: any) ~= nil then
		CallerError.throw("profile flags table must not have a metatable", 2)
	end
	local result = table.clone(defaults)
	for key, flag in next, value :: { [string]: any } do
		if defaults[key] == nil then
			CallerError.throw("Unknown grammar flag: " .. tostring(key) .. Suggest.hint(key, defaults), 2)
		elseif type(flag) ~= "boolean" then
			CallerError.throw("Grammar flags must be boolean", 2)
		end
		result[key] = flag
	end
	return table.freeze(result) :: Types.ResolvedFlags
end

return table.freeze(Profiles)

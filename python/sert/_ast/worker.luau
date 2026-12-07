--!strict
-- Batched Ouro AST worker invoked by `sert.ouro_ast`.

local Parser = require("../_ouro/Parser")
local Json = require("./json")
local Util = require("./util")

local SENTINEL = "__SERT_AST_JSON__:"
local Worker = {}

local function resolveExtractor(taskName: string): (parsed: any) -> { [string]: any }
	if taskName == "mutate" then return require("./mutate_extract").extract end
	if taskName == "fuzz" then return require("./fuzz_extract").extract end
	if taskName == "rules" then return require("./rules_extract").extract end
	if taskName == "analyze" then
		local StageExtract = require("./stage_extract")
		local GraphExtract = require("./graph_extract")
		local AuditExtract = require("./audit_extract")
		return function(parsed: any): { [string]: any }
			local out = StageExtract.extract(parsed)
			local g = GraphExtract.extract(parsed)
			local a = AuditExtract.extract(parsed)
			out.strRequires, out.chainRequires = g.strRequires, g.chainRequires
			out.tautologies, out.remotes, out.exports, out.specIndex = a.tautologies, a.remotes, a.exports, a.specIndex
			return out
		end
	end
	error("sert _ast worker: unknown task " .. tostring(taskName), 2)
end

local function formatDiagnostics(parsed: any): { any }
	local diags: { any } = {}
	local raw = parsed.diagnostics
	for j = 1, math.min(#raw, 8) do
		local d = raw[j]
		local line, col = Util.lineColOf(parsed, d.start)
		diags[j] = { line = line, col = col, message = d.message, code = d.code }
	end
	return diags
end

function Worker.run(manifest: { task: string, files: { { key: string, source: string } } })
	local taskName = manifest.task
	local extractor = resolveExtractor(taskName)
	local ctx = Parser.newContext({ profile = "studio", captureComments = true })
	for _, item in manifest.files do
		local parsed = ctx:parse(item.source)
		local payload: { [string]: any }
		if parsed.status ~= "ok" then
			payload = if taskName == "analyze" then extractor(parsed) else {}
			payload.ok, payload.status, payload.diagnostics = false, parsed.status, formatDiagnostics(parsed)
		else
			payload = extractor(parsed)
			payload.ok = true
		end
		payload.key = item.key
		print(SENTINEL .. Json.encode(payload))
	end
end

return table.freeze(Worker)

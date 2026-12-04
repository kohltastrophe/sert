--!strict
-- Batched Ouro AST worker invoked by `sert.ouro_ast`.
-- Receives a manifest `{ task = "mutate" | "fuzz" | "analyze", files = { { key = string, source = string }, ... } }`
-- and prints one sentinel-prefixed JSON line per file to stdout.

local Parser = require("../_ouro/Parser")
local Json = require("./json")
local Util = require("./util")
local MutateExtract = require("./mutate_extract")
local FuzzExtract = require("./fuzz_extract")
local StageExtract = require("./stage_extract")
local GraphExtract = require("./graph_extract")
local AuditExtract = require("./audit_extract")

local SENTINEL = "__SERT_AST_JSON__:"

local Worker = {}

local function extractAnalyze(parsed: any): { [string]: any }
	local out = StageExtract.extract(parsed)
	local graph = GraphExtract.extract(parsed)
	local audit = AuditExtract.extract(parsed)
	out.strRequires = graph.strRequires
	out.chainRequires = graph.chainRequires
	out.tautologies = audit.tautologies
	out.remotes = audit.remotes
	out.exports = audit.exports
	out.specIndex = audit.specIndex
	return out
end

local EXTRACTORS: { [string]: (parsed: any) -> { [string]: any } } = {
	mutate = MutateExtract.extract,
	fuzz = FuzzExtract.extract,
	analyze = extractAnalyze,
}

local function formatDiagnostics(parsed: any): { any }
	local diags: { any } = {}
	local rawDiags = parsed.diagnostics
	local limit = math.min(#rawDiags, 8)
	for j = 1, limit do
		local d = rawDiags[j]
		local line, col = Util.lineColOf(parsed, d.start)
		diags[j] = {
			line = line,
			col = col,
			message = d.message,
			code = d.code,
		}
	end
	return diags
end

function Worker.run(manifest: { task: string, files: { { key: string, source: string } } })
	local taskName = manifest.task
	local extractor = EXTRACTORS[taskName]
	if extractor == nil then error("sert _ast worker: unknown task " .. tostring(taskName), 2) end

	local ctx = Parser.newContext({
		profile = "studio",
		captureComments = true,
	})

	local files = manifest.files
	for i = 1, #files do
		local item = files[i]
		local parsed = ctx:parse(item.source)
		if parsed.status ~= "ok" then
			local payload: { [string]: any }
			if taskName == "analyze" then
				payload = extractor(parsed)
			else
				payload = {}
			end
			payload.key = item.key
			payload.ok = false
			payload.status = parsed.status
			payload.diagnostics = formatDiagnostics(parsed)
			print(SENTINEL .. Json.encode(payload))
		else
			local data = extractor(parsed)
			data.key = item.key
			data.ok = true
			print(SENTINEL .. Json.encode(data))
		end
	end
end

return table.freeze(Worker)

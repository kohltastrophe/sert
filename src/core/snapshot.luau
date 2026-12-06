--!strict
-- Snapshot testing (`core/snapshot`): inline source-updated snapshots (`inlineSnapshot`) and `.snap` file snapshots (`snapshot`).
local format = require("./format")
local registry = require("./registry")
local util = require("./util")

local snapshot = {}
local function cleanSourcePath(source: string): string
	return util.stripStagePrefix((string.gsub(string.gsub(string.gsub(source, "^[@=]", ""), "\\", "/"), "^%./", "")))
end
local function callerLocation(): (string, number)
	for lvl = 2, 64 do
		local src, ln = debug.info(lvl, "sl")
		if src == nil then break end
		if not util.internal(src) then return cleanSourcePath(src), ln or 0 end
	end
	local fs, fl = debug.info(util.outside(), "sl")
	return if type(fs) == "string" then cleanSourcePath(fs) else "?", fl or 0
end
local function normNl(text: string): string return (string.gsub(text, "\r\n", "\n")) end
local function renderVal(actual: any): string
	return if type(actual) == "string" then normNl(actual) else format.snapshot(actual)
end

local function lookupBucket(
	store: { [string]: { [string]: string } }?,
	rawFile: string,
	normFile: string
): { [string]: string }?
	if type(store) ~= "table" then return nil end
	local unRaw, unNorm = util.stripStagePrefix(rawFile), util.stripStagePrefix(normFile)
	for _, k in { rawFile, unRaw, normFile, unNorm, string.match(unNorm, "([^/]+)$") } :: { string? } do
		if k ~= nil and type(store[k]) == "table" then return store[k] end
	end
	for _, cand in util.sortedKeys(store) do
		local b = store[cand]
		if type(b) == "table" then
			local cn = util.stripStagePrefix(registry.normalizeSpecFile(cand))
			if
				cn == unNorm
				or cn == normFile
				or (
					cn ~= ""
					and (string.sub(unNorm, -(#cn + 1)) == "/" .. cn or string.sub(normFile, -(#cn + 1)) == "/" .. cn)
				)
			then
				return b
			end
		end
	end
	return nil
end

local function verify(
	expected: string?,
	rendered: string,
	msg: string?,
	missingLbl: string,
	mismatchLbl: string,
	payload: { [string]: any }
)
	local opts = registry.currentOptions()
	if opts ~= nil and opts.updateSnapshots == true then
		if opts.ci == true then error("cannot update snapshots when CI mode is active", util.outside()) end
		if expected == nil or expected ~= rendered then
			registry.output.marker(`[sert-x:snapshot] {format.json(payload)}`)
		end
		return
	end
	local pfx = if msg ~= nil then `{msg}: ` else ""
	if expected == nil then
		error(`{pfx}missing {missingLbl}; run with -u / --update-snapshots to record:\n{rendered}`, util.outside())
	elseif expected ~= rendered then
		error(
			`{pfx}{mismatchLbl}:\n{format.lineDiff(expected, rendered)}\n(run with -u / --update-snapshots to update)`,
			util.outside()
		)
	end
end

function snapshot.inlineSnapshot<T>(actual: T, expected: string?, msg: string?): T
	registry.recordAssertion("snapshot")
	if expected ~= nil and type(expected) ~= "string" then
		error(`sert.inlineSnapshot: expected snapshot string or nil, got {util.typeof(expected)}`, util.outside())
	end
	local file, line = callerLocation()
	local rendered, expNorm = renderVal(actual), if expected ~= nil then normNl(expected) else nil
	verify(expNorm, rendered, msg, "inline snapshot", "inline snapshot mismatch", {
		kind = "inline",
		file = file,
		line = line,
		ordinal = registry.nextInlineSnapshotOrdinal(file, line),
		actual = rendered,
		previous = expNorm,
	})
	return actual
end

function snapshot.snapshot<T>(actual: T, name: string?, msg: string?): T
	registry.recordAssertion("snapshot")
	if name ~= nil and type(name) ~= "string" then
		error(`sert.snapshot: expected snapshot name string or nil, got {util.typeof(name)}`, util.outside())
	end
	local callerFile, current, opts = callerLocation(), registry.currentRun(), registry.currentOptions()
	local testName = if current ~= nil then current.name else "?"
	local normFile = if current ~= nil and current.file ~= "?"
		then current.file
		else registry.normalizeSpecFile(callerFile)
	local emitFile = if callerFile ~= "?" then callerFile else normFile
	local key =
		`{testName} :: {if name ~= nil and name ~= "" then name else tostring(registry.nextFileSnapshotOrdinal())}`
	local rendered = renderVal(actual)
	local bucket = lookupBucket(if opts ~= nil then opts.snapshots else nil, emitFile, normFile)
		or lookupBucket(rawget(registry.mutant._sharedG, "__SERT_SNAPSHOTS"), emitFile, normFile)
	local prevRaw: any = if type(bucket) == "table" then (bucket :: any)[key] else nil
	local prev, keyRepr = if type(prevRaw) == "string" then normNl(prevRaw) else nil, format.repr(key)
	verify(
		prev,
		rendered,
		msg,
		`snapshot {keyRepr}`,
		`snapshot mismatch for {keyRepr}`,
		{ kind = "file", file = emitFile, key = key, actual = rendered, previous = prev }
	)
	return actual
end

return table.freeze(snapshot)

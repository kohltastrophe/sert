--!strict
-- Frame-by-frame UI geometry stability recorder (`sert.roblox.Flicker`).

local Layout = require("./Layout")
local registry = require("../core/registry")
local util = require("../core/util")

local geometry, Flicker = Layout.geometry, {}

export type Sample = { frame: number, visible: boolean, rect: Layout.Rect? }
export type Options = {
	maxFrames: number?,
	stableFrames: number?,
	tolerance: number?,
	anchor: boolean?,
	positionOnly: boolean?,
	fromSettledSize: boolean?,
	label: string?,
	step: (() -> ())?,
	runService: any?,
}
export type Result = {
	label: string?,
	frames: number,
	tolerance: number,
	positionOnly: boolean?,
	fromSettledSize: boolean?,
	samples: { Sample },
	ok: boolean?,
	problem: ("never-visible" | "never-settled" | "blinked" | "jumped" | "jittered")?,
	first: Sample?,
	settled: Sample?,
}

local function sameSize(a: Layout.Rect, b: Layout.Rect, eps: number): boolean
	return math.abs(a.w - b.w) <= eps and math.abs(a.h - b.h) <= eps
end
local function sameRect(a: Layout.Rect, b: Layout.Rect, eps: number, posOnly: boolean?): boolean
	return math.abs(a.x - b.x) <= eps and math.abs(a.y - b.y) <= eps and (posOnly == true or sameSize(a, b, eps))
end

function Flicker.judge(result: Result, options: Options?): Result
	local opts: Options = options or {}
	local eps = opts.tolerance or result.tolerance or 1
	local posOnly = if opts.positionOnly ~= nil then opts.positionOnly else (result.positionOnly == true)
	local fromSize = if opts.fromSettledSize ~= nil then opts.fromSettledSize else (result.fromSettledSize == true)
	local out: Result, shown: { Sample } = table.clone(result), {}
	out.tolerance, out.positionOnly, out.fromSettledSize = eps, posOnly, fromSize
	for _, s in result.samples do
		if s.visible and s.rect ~= nil then table.insert(shown, s) end
	end
	if #shown == 0 then
		out.ok, out.problem, out.first, out.settled = false, "never-visible", nil, nil
		return out
	end
	if fromSize then
		local finalRect, start = shown[#shown].rect :: Layout.Rect, #shown
		while start > 1 and sameSize(shown[start - 1].rect :: Layout.Rect, finalRect, eps) do
			start -= 1
		end
		shown = table.move(shown, start, #shown, 1, {})
	end
	local first, settled = shown[1], shown[#shown]
	out.first, out.settled = first, settled

	local state = 0
	for _, s in result.samples do
		if s.frame >= first.frame then
			if state == 0 and s.visible then
				state = 1
			elseif state == 1 and not s.visible then
				state = 2
			elseif state == 2 and s.visible then
				out.ok, out.problem = false, "blinked"
				return out
			end
		end
	end
	if state == 2 then
		out.ok, out.problem = false, "blinked"
		return out
	end
	local steady = true
	for i = 2, #shown do
		if not sameRect(shown[i].rect :: Layout.Rect, settled.rect :: Layout.Rect, eps, posOnly) then
			steady = false
			break
		end
	end
	local matchedFirst = sameRect(first.rect :: Layout.Rect, settled.rect :: Layout.Rect, eps, posOnly)
	out.ok = matchedFirst and steady
	out.problem = if out.ok then nil elseif not matchedFirst then "jumped" else "jittered"
	return out
end

function Flicker.record(target: (() -> any) | GuiObject | { [string]: any }, options: Options?): Result
	local opts: Options = options or {}
	local maxF, need, eps = opts.maxFrames or 60, opts.stableFrames or 4, opts.tolerance or 1
	local anchor, posOnly, fromSize, stillEps =
		opts.anchor == true,
		opts.positionOnly == true,
		opts.fromSettledSize == true,
		math.min(opts.tolerance or 1, 0.05)

	local mounted: any = if type(target) == "function" then (target :: () -> any)() else target
	local maybeSubj: GuiObject?, cleanup: (() -> ())? = mounted :: any, nil
	if type(mounted) == "table" and util.typeof(mounted) ~= "Instance" and mounted.target ~= nil then
		maybeSubj, cleanup = mounted.target :: GuiObject?, mounted.cleanup
	end
	if maybeSubj == nil or util.typeof(maybeSubj) ~= "Instance" or not maybeSubj:IsA("GuiObject") then
		if cleanup ~= nil then pcall(cleanup :: () -> ...any) end
		error(
			"Flicker.record: target must be or return a GuiObject (or { target = GuiObject, cleanup? })",
			util.outside()
		)
	end
	local subject, samples: { Sample }, settled = maybeSubj :: GuiObject, {}, false
	local function capture(f: number): Sample
		local vis = geometry.visible(subject)
		local s: Sample = { frame = f, visible = vis, rect = if vis then geometry.rect(subject, anchor) else nil }
		table.insert(samples, s)
		return s
	end

	local okRun, runErr = pcall(function()
		local first = capture(0)
		local anchorRect: Layout.Rect?, still = if first.visible then first.rect else nil, 0
		for f = 1, maxF do
			local stepOpt = opts.step
			if stepOpt ~= nil then
				stepOpt()
			elseif opts.runService ~= nil then
				Layout.stepFrame(opts.runService)
			else
				local active: any = registry.activeEnv()
				local stepFn: any = if active ~= nil then active.step else nil
				if type(stepFn) == "function" then
					(stepFn :: (any) -> ())(active)
				else
					Layout.stepFrame(nil)
				end
			end
			local cur = capture(f)
			if cur.visible and cur.rect ~= nil then
				if
					anchorRect ~= nil
					and sameRect(cur.rect, anchorRect, stillEps, posOnly)
					and (not fromSize or sameSize(cur.rect, anchorRect, stillEps))
				then
					still += 1
					if still >= need then
						settled = true
						break
					end
				else
					anchorRect, still = cur.rect, 0
				end
			else
				anchorRect, still = nil, 0
			end
		end
	end)
	if cleanup ~= nil then pcall(cleanup) end
	if not okRun then error(runErr, 0) end

	local raw: Result = {
		label = opts.label or subject.Name,
		frames = #samples - 1,
		tolerance = eps,
		positionOnly = posOnly,
		fromSettledSize = fromSize,
		samples = samples,
	}
	if not settled then
		local anyVis = false
		for _, s in samples do
			if s.visible then
				anyVis = true
				break
			end
		end
		local failed = table.clone(raw)
		failed.ok, failed.problem = false, if anyVis then "never-settled" else "never-visible"
		return failed
	end
	return Flicker.judge(raw, opts)
end

local function fmtRect(r: Layout.Rect?): string
	return if r == nil then "(hidden)" else string.format("(%.1f, %.1f  %.1fx%.1f)", r.x, r.y, r.w, r.h)
end

function Flicker.describe(result: Result, overrideLabel: string?): string
	local judged = if result.ok == nil then Flicker.judge(result) else result
	local who = overrideLabel or judged.label or "element"
	local sRect = fmtRect(if judged.settled then judged.settled.rect else nil)
	if judged.ok then return `{who}: steady at {sRect}` end
	local header = if judged.problem == "never-visible"
		then `{who} never became visible across {judged.frames} frames`
		elseif judged.problem == "never-settled" then `{who} kept moving past {judged.frames} frames`
		elseif judged.problem == "blinked" then `{who} blinked (visible -> hidden -> visible)`
		elseif
			judged.problem == "jumped"
		then `{who} jumped after first paint: frame {(judged.first :: Sample).frame} {fmtRect(
			(judged.first :: Sample).rect
		)} -> frame {(judged.settled :: Sample).frame} {sRect}`
		else `{who} jittered before settling at {sRect}`
	local lines: { string }, prev: Sample? = { header }, nil
	for _, s in judged.samples do
		if
			prev == nil
			or s.visible ~= prev.visible
			or (s.rect ~= nil and prev.rect ~= nil and not sameRect(s.rect, prev.rect, 0.05, judged.positionOnly))
		then
			table.insert(lines, string.format("  f%-3d %s", s.frame, fmtRect(s.rect)))
		end
		prev = s
	end
	return table.concat(lines, "\n")
end

function Flicker.expect(result: Result, label: string?): Result
	registry.recordAssertion("layout")
	local judged: Result = if result.ok == nil then Flicker.judge(result) else table.clone(result :: any) :: Result
	if label ~= nil then judged.label = label end
	if not judged.ok then error(Flicker.describe(judged, label), util.outside()) end
	return judged
end

function Flicker.steady(target: (() -> any) | GuiObject | { [string]: any }, options: Options?): Result
	return Flicker.expect(Flicker.record(target, options))
end

return Flicker

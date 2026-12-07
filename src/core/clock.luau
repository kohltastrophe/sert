--!strict
-- Manual controllable clock (`sert.clock`) for deterministic time-dependent unit tests.

export type Clock = {
	now: () -> number,
	advance: (seconds: number) -> (),
	set: (time: number) -> (),
}

local function checkFinite(api: string, v: any): number
	if type(v) ~= "number" or v ~= v or math.abs(v) == math.huge then
		error(`{api}: expected a finite number, got {tostring(v)}`, 3)
	end
	return v
end

local clock = {}

function clock.new(start: number?): Clock
	local current = if start ~= nil then checkFinite("sert.clock", start) else 0
	return {
		now = function(): number return current end,
		advance = function(seconds: number): ()
			current += checkFinite("clock.advance", seconds)
		end,
		set = function(time: number): () current = checkFinite("clock.set", time) end,
	}
end

return table.freeze(clock)

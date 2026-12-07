--!strict
--!optimize 2
--!native
local rshift = bit32.rshift
local Diagnostics = {}
local function findLine(ls: { number }, lo: number, hi: number, offset: number): number
	while lo <= hi do
		local mid = rshift(lo + hi, 1)
		if ls[mid] <= offset then
			lo = mid + 1
		else
			hi = mid - 1
		end
	end
	return if hi > 1 then hi else 1
end
function Diagnostics.position(ls: { number }, offset: number): (number, number)
	local idx = findLine(ls, 1, #ls, offset)
	return idx - 1, offset - ls[idx]
end
function Diagnostics.location(ls: { number }, start: number, finish: number): string
	return (Diagnostics.locationCursor(ls, start, finish, 1))
end
function Diagnostics.locationCursor(ls: { number }, start: number, finish: number, cur: number): (string, number)
	local n = #ls
	local idx = if cur >= 1 and cur <= n then cur else 1
	if start >= ls[idx] then
		if idx < n and start >= ls[idx + 1] then
			idx = if idx + 1 == n or start < ls[idx + 2] then idx + 1 else findLine(ls, idx + 2, n, start)
		end
	elseif idx > 1 and start >= ls[idx - 1] then
		idx -= 1
	else
		idx = findLine(ls, 1, idx - 1, start)
	end
	local lineStart = ls[idx]
	local sl, sc = idx - 1, start - lineStart
	if idx == n or finish < ls[idx + 1] then
		return `{sl},{sc} - {sl},{finish - lineStart}`, idx
	end
	local idx2 = findLine(ls, idx + 1, n, finish)
	return `{sl},{sc} - {idx2 - 1},{finish - ls[idx2]}`, idx2
end
return table.freeze(Diagnostics)

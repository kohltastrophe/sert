--!strict
-- Close-match option and identifier suggestions ("did you mean ...?") for public API validation errors.

local function editDistance(a: string, b: string, limit: number): number
	local la, lb = #a, #b
	if math.abs(la - lb) > limit then
		return limit + 1
	elseif la == 0 or lb == 0 then
		return la + lb
	end
	local prev, curr = table.create(lb + 1, 0), table.create(lb + 1, 0)
	for j = 0, lb do
		prev[j + 1] = j
	end
	for i = 1, la do
		local ca, rowMin = string.byte(a, i), i
		curr[1] = i
		for j = 1, lb do
			local best = math.min(prev[j + 1] + 1, curr[j] + 1, prev[j] + if ca == string.byte(b, j) then 0 else 1)
			curr[j + 1] = best
			if best < rowMin then
				rowMin = best
			end
		end
		if rowMin > limit then
			return limit + 1
		end
		prev, curr = curr, prev
	end
	return prev[lb + 1]
end

local function closestMatch(input: unknown, validKeys: { [string]: any }): string?
	if type(input) ~= "string" or #input == 0 then
		return nil
	end
	local lower = string.lower(input)
	local len = #lower
	local maxDist = math.min(if len <= 4 then 1 elseif len <= 8 then 2 else 3, len - 1)
	local bestKey: string?, bestDist, prefixHit: string?, prefixCount = nil, maxDist + 1, nil, 0
	for k in validKeys do
		if type(k) == "string" then
			local kl = string.lower(k)
			if kl == lower then
				return k
			end
			if len >= 3 and string.sub(kl, 1, len) == lower then
				prefixCount += 1
				prefixHit = k
			end
			local d = editDistance(lower, kl, maxDist)
			if d < bestDist or (d == bestDist and bestKey ~= nil and k < bestKey) then
				bestDist, bestKey = d, k
			end
		end
	end
	return bestKey or if prefixCount == 1 then prefixHit else nil
end

local function hint(input: unknown, validKeys: { [string]: any }): string
	local m = closestMatch(input, validKeys)
	return if m == nil then "" else " (did you mean '" .. m .. "'?)"
end

return table.freeze({ closestMatch = closestMatch, hint = hint })

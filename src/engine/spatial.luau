--!strict
--!native
-- Exact 3D oriented spatial queries (`Raycast`, `Blockcast`, `Spherecast`, `Shapecast`, `GetPartBoundsInBox`,
-- `GetPartBoundsInRadius`, `GetPartsInPart`) with CollisionGroup and BruteForceAllSlow filtering.

local Spatial = {}
local EPS, PARALLEL_EPS = 1e-6, 1e-12
local EMPTY_FILTER: { any } = table.freeze({} :: { any })
local RAY_BUF: { number } = { 0, 0, 0, 0, 0, 0 }
local GROUP_CACHE: { [string]: boolean } = {}

local function isWithin(inst: any, list: { any }): boolean
	for _, root in list do
		if inst == root or inst:IsDescendantOf(root) then return true end
	end
	return false
end
local function partShape(part: any): string
	local s = part._props.Shape
	local n = if s ~= nil then s.Name else nil
	return if n == "Ball" then "Ball" elseif n == "Cylinder" then "Cylinder" else "Box"
end
local function groupOf(v: any): string return if type(v) == "string" and v ~= "" then v else "Default" end
local function halfExtents(sz: any): (number, number, number)
	return math.max(sz.X * 0.5, 0), math.max(sz.Y * 0.5, 0), math.max(sz.Z * 0.5, 0)
end
local function permute3(i: number, u: number, v: number, w: number, V3: any): any
	return if i == 1 then V3.new(u, v, w) elseif i == 2 then V3.new(v, u, w) else V3.new(v, w, u)
end
local function sourceParts(ws: any): ({ any }, boolean)
	local tracked = rawget(ws, "_spatialParts")
	if tracked ~= nil then return tracked, true end
	return ws:GetDescendants(), false
end
local function makeFilter(ctx: any, params: any?)
	local list: { any } = if params ~= nil then params.FilterDescendantsInstances or EMPTY_FILTER else EMPTY_FILTER
	local inc = params ~= nil and params.FilterType == ctx.Enum.RaycastFilterType.Include
	local rc = params ~= nil and params.RespectCanCollide == true
	local bf = params ~= nil and params.BruteForceAllSlow == true
	local qg = groupOf(if params ~= nil then params.CollisionGroup else nil)
	local phys = ctx.services.PhysicsService
	if phys ~= nil then table.clear(GROUP_CACHE) end
	return list, inc, rc, bf, qg, phys, GROUP_CACHE
end
local function groupAllowed(phys: any, cache: { [string]: boolean }, qg: string, pg: string): boolean
	if phys == nil then return qg == "Default" and pg == "Default" end
	local ok = cache[pg]
	if ok == nil then
		ok = phys:CollisionGroupsAreCollidable(qg, pg) == true
		cache[pg] = ok
	end
	return ok
end

function Spatial.candidates(ws: any, terrain: any, ctx: any, params: any?, excl: any?): { any }
	local filterList, inc, rc, bf, qg, phys, cache = makeFilter(ctx, params)
	local nFilter = #filterList
	if inc and nFilter == 0 then return {} end
	local list, tracked = sourceParts(ws)
	local out: { any } = {}
	for _, inst in list do
		if inst == terrain or inst == excl or (not tracked and not inst:IsA("BasePart")) then continue end
		local p = inst._props
		if
			(not bf and p.CanQuery == false)
			or (rc and p.CanCollide == false)
			or not groupAllowed(phys, cache, qg, groupOf(p.CollisionGroup))
		then
			continue
		end
		local listed = nFilter > 0 and isWithin(inst, filterList)
		if if inc then listed else not listed then table.insert(out, inst) end
	end
	return out
end

function Spatial.limit(list: { any }, params: any?): { any }
	local m = if params ~= nil then params.MaxParts or 0 else 0
	return if m > 0 and #list > m then table.move(list, 1, m, 1, {}) else list
end

local function rayVsShape(
	kind: string,
	cf: { number },
	hx: number,
	hy: number,
	hz: number,
	ray: { number }
): (number?, number, number, number)
	local r00, r01, r02, r10, r11, r12, r20, r21, r22 = cf[4], cf[5], cf[6], cf[7], cf[8], cf[9], cf[10], cf[11], cf[12]
	local rx, ry, rz, dx, dy, dz = ray[1] - cf[1], ray[2] - cf[2], ray[3] - cf[3], ray[4], ray[5], ray[6]
	local px, py, pz = r00 * rx + r10 * ry + r20 * rz, r01 * rx + r11 * ry + r21 * rz, r02 * rx + r12 * ry + r22 * rz
	local ldx, ldy, ldz = r00 * dx + r10 * dy + r20 * dz, r01 * dx + r11 * dy + r21 * dz, r02 * dx + r12 * dy + r22 * dz
	local hitT: number?, nx, ny, nz = nil, 0, 0, 0

	if kind == "Ball" then
		local r, a = math.min(hx, hy, hz), ldx * ldx + ldy * ldy + ldz * ldz
		if r <= 0 or a < PARALLEL_EPS then return nil, 0, 0, 0 end
		local b, c = px * ldx + py * ldy + pz * ldz, px * px + py * py + pz * pz - r * r
		if c < -EPS * math.max(r, 1) or (c <= EPS and b >= 0) then return nil, 0, 0, 0 end
		local disc = b * b - a * c
		if disc < 0 then return nil, 0, 0, 0 end
		local t = (-b - math.sqrt(disc)) / a
		if t < -EPS or t > 1 then return nil, 0, 0, 0 end
		local ct = if t > 0 then t else 0
		hitT = ct
		local lx, ly, lz = px + ldx * ct, py + ldy * ct, pz + ldz * ct
		local mag = math.sqrt(lx * lx + ly * ly + lz * lz)
		if mag > PARALLEL_EPS then
			local inv = 1 / mag
			nx, ny, nz = lx * inv, ly * inv, lz * inv
		else
			local inv = -1 / math.sqrt(a)
			nx, ny, nz = ldx * inv, ldy * inv, ldz * inv
		end
	elseif kind == "Cylinder" then
		local r = math.min(hy, hz)
		if r <= 0 or (math.abs(px) < hx - EPS and py * py + pz * pz < r * r - EPS * math.max(r, 1)) then
			return nil, 0, 0, 0
		end
		if math.abs(ldx) > PARALLEL_EPS then
			for sx = -1, 1, 2 do
				if ldx * sx < 0 then
					local tx = (sx * hx - px) / ldx
					if tx >= -EPS and tx <= 1 then
						local cy, cz = py + tx * ldy, pz + tx * ldz
						if cy * cy + cz * cz <= r * r + 1e-7 then
							local ct = if tx > 0 then tx else 0
							if hitT == nil or ct < hitT then
								hitT, nx, ny, nz = ct, sx, 0, 0
							end
						end
					end
				end
			end
		end
		local a = ldy * ldy + ldz * ldz
		if a > PARALLEL_EPS then
			local b, c = py * ldy + pz * ldz, py * py + pz * pz - r * r
			if not (c <= EPS and b >= 0) then
				local disc = b * b - a * c
				if disc >= 0 then
					local ts = (-b - math.sqrt(disc)) / a
					if ts >= -EPS and ts <= 1 and math.abs(px + ts * ldx) <= hx + 1e-7 then
						local ct = if ts > 0 then ts else 0
						if hitT == nil or ct < hitT then
							local hyP, hzP = py + ct * ldy, pz + ct * ldz
							local mag = math.sqrt(hyP * hyP + hzP * hzP)
							if mag > PARALLEL_EPS then
								hitT, nx, ny, nz = ct, 0, hyP / mag, hzP / mag
							end
						end
					end
				end
			end
		end
		if hitT == nil then return nil, 0, 0, 0 end
	else
		local tE, tX, hAxis, hSign = -math.huge, math.huge, 0, 0
		for axis = 1, 3 do
			local oi = if axis == 1 then px elseif axis == 2 then py else pz
			local di = if axis == 1 then ldx elseif axis == 2 then ldy else ldz
			local h = if axis == 1 then hx elseif axis == 2 then hy else hz
			if math.abs(di) < PARALLEL_EPS then
				if oi < -h - 1e-9 or oi > h + 1e-9 then return nil, 0, 0, 0 end
			else
				local inv = 1 / di
				local t1, t2, s = (-h - oi) * inv, (h - oi) * inv, -1
				if t1 > t2 then
					t1, t2, s = t2, t1, 1
				end
				if t1 > tE then
					tE, hAxis, hSign = t1, axis, s
				end
				if t2 < tX then tX = t2 end
				if tE > tX then return nil, 0, 0, 0 end
			end
		end
		if hAxis == 0 or tX < 0 or tE > 1 or tE < -EPS then return nil, 0, 0, 0 end
		hitT = if tE > 0 then tE else 0
		if hAxis == 1 then
			nx = hSign
		elseif hAxis == 2 then
			ny = hSign
		else
			nz = hSign
		end
	end
	return hitT, r00 * nx + r01 * ny + r02 * nz, r10 * nx + r11 * ny + r12 * nz, r20 * nx + r21 * ny + r22 * nz
end

function Spatial.raycast(ws: any, terrain: any, ctx: any, origin: any, direction: any, params: any?): any
	if origin == nil or direction == nil then return nil end
	local ox, oy, oz, dx, dy, dz = origin.X, origin.Y, origin.Z, direction.X, direction.Y, direction.Z
	local dirLen = math.sqrt(dx * dx + dy * dy + dz * dz)
	if dirLen <= PARALLEL_EPS then return nil end
	local filterList, inc, rc, bf, qg, phys, cache = makeFilter(ctx, params)
	local nFilter = #filterList
	if inc and nFilter == 0 then return nil end
	local rMinX, rMaxX = (if dx < 0 then ox + dx else ox) - 1e-4, (if dx < 0 then ox else ox + dx) + 1e-4
	local rMinY, rMaxY = (if dy < 0 then oy + dy else oy) - 1e-4, (if dy < 0 then oy else oy + dy) + 1e-4
	local rMinZ, rMaxZ = (if dz < 0 then oz + dz else oz) - 1e-4, (if dz < 0 then oz else oz + dz) + 1e-4
	RAY_BUF[1], RAY_BUF[2], RAY_BUF[3], RAY_BUF[4], RAY_BUF[5], RAY_BUF[6] = ox, oy, oz, dx, dy, dz
	local list, tracked = sourceParts(ws)
	local bestT, bestPart: any, bnx, bny, bnz = math.huge, nil, 0, 0, 0
	for _, part in list do
		if part == terrain or (not tracked and not part:IsA("BasePart")) then continue end
		local p = part._props
		if (not bf and p.CanQuery == false) or (rc and p.CanCollide == false) then continue end
		local cf, sz = p.CFrame, p.Size
		local hx, hy, hz, cx, cy, cz =
			math.max(sz.X * 0.5, 0), math.max(sz.Y * 0.5, 0), math.max(sz.Z * 0.5, 0), cf[1], cf[2], cf[3]
		local rx = hx * math.abs(cf[4]) + hy * math.abs(cf[5]) + hz * math.abs(cf[6])
		if cx + rx < rMinX or cx - rx > rMaxX then continue end
		local ry = hx * math.abs(cf[7]) + hy * math.abs(cf[8]) + hz * math.abs(cf[9])
		if cy + ry < rMinY or cy - ry > rMaxY then continue end
		local rz = hx * math.abs(cf[10]) + hy * math.abs(cf[11]) + hz * math.abs(cf[12])
		if cz + rz < rMinZ or cz - rz > rMaxZ then continue end
		if not groupAllowed(phys, cache, qg, groupOf(p.CollisionGroup)) then continue end
		if nFilter > 0 and (if inc then not isWithin(part, filterList) else isWithin(part, filterList)) then
			continue
		end
		local t, nx, ny, nz = rayVsShape(partShape(part), cf, hx, hy, hz, RAY_BUF)
		if t ~= nil and t < bestT then
			bestT, bestPart, bnx, bny, bnz = t, part, nx, ny, nz
			local ex, ey, ez = ox + dx * t, oy + dy * t, oz + dz * t
			rMinX, rMaxX = (if dx < 0 then ex else ox) - 1e-4, (if dx < 0 then ox else ex) + 1e-4
			rMinY, rMaxY = (if dy < 0 then ey else oy) - 1e-4, (if dy < 0 then oy else ey) + 1e-4
			rMinZ, rMaxZ = (if dz < 0 then ez else oz) - 1e-4, (if dz < 0 then oz else ez) + 1e-4
		end
	end
	if bestPart == nil then return nil end
	local V3, nMag = ctx.dt.Vector3, math.sqrt(bnx * bnx + bny * bny + bnz * bnz)
	local invN = if nMag > PARALLEL_EPS then 1 / nMag else 1
	return ctx.dt.newRaycastResult(
		bestPart,
		V3.new(ox + dx * bestT, oy + dy * bestT, oz + dz * bestT),
		V3.new(bnx * invN, bny * invN, bnz * invN),
		dirLen * bestT,
		bestPart._props.Material or ctx.Enum.Material.Plastic
	)
end

local function obbAxes(cf: any): { any } return { cf.RightVector, cf.UpVector, cf.ZVector } end
local function obbProjR(axes: { any }, h: { number }, L: any): number
	return h[1] * math.abs(axes[1]:Dot(L)) + h[2] * math.abs(axes[2]:Dot(L)) + h[3] * math.abs(axes[3]:Dot(L))
end

-- Unified 15-axis SAT test: returns `(hit, tEnter, tExit, normal)` (with `dir == nil` for static overlap).
local function satBoxes(cfA: any, sizeA: any, cfB: any, sizeB: any, dir: any?): (boolean, number, number, any)
	local axA, axB, hA, hB = obbAxes(cfA), obbAxes(cfB), { halfExtents(sizeA) }, { halfExtents(sizeB) }
	local d0, tE, tX, hitN: any = cfA.Position - cfB.Position, -math.huge, math.huge, nil
	local function test(L: any, rTot: number): boolean
		local c0 = d0:Dot(L)
		if dir == nil then return math.abs(c0) <= rTot + 1e-9 end
		local vL = dir:Dot(L)
		if math.abs(vL) < PARALLEL_EPS then return math.abs(c0) <= rTot + 1e-9 end
		local t1, t2, n = (-rTot - c0) / vL, (rTot - c0) / vL, if vL > 0 then -L else L
		if t1 > t2 then
			t1, t2 = t2, t1
		end
		if t1 > tE then
			tE, hitN = t1, n
		end
		tX = math.min(tX, t2)
		return tE <= tX + 1e-9
	end
	for i = 1, 3 do
		if
			not test(axA[i], hA[i] + obbProjR(axB, hB, axA[i])) or not test(axB[i], obbProjR(axA, hA, axB[i]) + hB[i])
		then
			return false, 0, 0, nil
		end
	end
	for i = 1, 3 do
		for j = 1, 3 do
			local c = axA[i]:Cross(axB[j])
			local m = c.Magnitude
			if m > 1e-6 then
				local L = c / m
				if not test(L, obbProjR(axA, hA, L) + obbProjR(axB, hB, L)) then return false, 0, 0, nil end
			end
		end
	end
	return true, tE, tX, hitN
end

local function clampBoxLocal(lp: any, sz: any, V3: any): any
	local hx, hy, hz = halfExtents(sz)
	return V3.new(math.clamp(lp.X, -hx, hx), math.clamp(lp.Y, -hy, hy), math.clamp(lp.Z, -hz, hz))
end
local function overlapSphereBox(center: any, r: number, cf: any, sz: any): boolean
	local hx, hy, hz = halfExtents(sz)
	local lp = cf:PointToObjectSpace(center)
	local dx, dy, dz =
		lp.X - math.clamp(lp.X, -hx, hx), lp.Y - math.clamp(lp.Y, -hy, hy), lp.Z - math.clamp(lp.Z, -hz, hz)
	return dx * dx + dy * dy + dz * dz <= r * r + 1e-9
end
local function overlapSphereShape(center: any, r: number, kB: string, cfB: any, szB: any): boolean
	if kB == "Ball" then
		local rB, d = math.max(math.min(szB.X, szB.Y, szB.Z) * 0.5, 0), center - cfB.Position
		return d:Dot(d) <= (r + rB) * (r + rB) + 1e-9
	elseif kB == "Cylinder" then
		local hx, hy, hz = halfExtents(szB)
		local cylR, lp = math.min(hy, hz), cfB:PointToObjectSpace(center)
		local dx, yzSq, cy, cz = lp.X - math.clamp(lp.X, -hx, hx), lp.Y * lp.Y + lp.Z * lp.Z, lp.Y, lp.Z
		if yzSq > cylR * cylR and yzSq > PARALLEL_EPS then
			local s = cylR / math.sqrt(yzSq)
			cy, cz = lp.Y * s, lp.Z * s
		end
		local dy, dz = lp.Y - cy, lp.Z - cz
		return dx * dx + dy * dy + dz * dz <= r * r + 1e-9
	end
	return overlapSphereBox(center, r, cfB, szB)
end

local function supportPoint(kind: string, cf: any, sz: any, dir: any, V3: any): any
	local hx, hy, hz = halfExtents(sz)
	if kind == "Ball" then
		local m = dir.Magnitude
		return if m > PARALLEL_EPS then cf.Position + (dir / m) * math.min(hx, hy, hz) else cf.Position
	end
	local ld = cf:VectorToObjectSpace(dir)
	if kind == "Cylinder" then
		local yz = math.sqrt(ld.Y * ld.Y + ld.Z * ld.Z)
		local s = if yz > PARALLEL_EPS then math.min(hy, hz) / yz else 0
		return cf:PointToWorldSpace(V3.new(if ld.X >= 0 then hx else -hx, ld.Y * s, ld.Z * s))
	end
	return cf:PointToWorldSpace(
		V3.new(if ld.X >= 0 then hx else -hx, if ld.Y >= 0 then hy else -hy, if ld.Z >= 0 then hz else -hz)
	)
end

type SV = { w: any, a: any, b: any }
local function lerpSV(A: SV, B: SV, t: number): (any, any, any, { SV })
	return A.w + (B.w - A.w) * t, A.a + (B.a - A.a) * t, A.b + (B.b - A.b) * t, { A, B }
end
local function closestTri(s: { SV }): (any, any, any, { SV })
	local A, B, C = s[1], s[2], s[3]
	local ab, ac = B.w - A.w, C.w - A.w
	local d1, d2 = ab:Dot(-A.w), ac:Dot(-A.w)
	if d1 <= 0 and d2 <= 0 then return A.w, A.a, A.b, { A } end
	local d3, d4 = ab:Dot(-B.w), ac:Dot(-B.w)
	if d3 >= 0 and d4 <= d3 then return B.w, B.a, B.b, { B } end
	local vc = d1 * d4 - d3 * d2
	if vc <= 0 and d1 >= 0 and d3 <= 0 then return lerpSV(A, B, d1 / (d1 - d3)) end
	local d5, d6 = ab:Dot(-C.w), ac:Dot(-C.w)
	if d6 >= 0 and d5 <= d6 then return C.w, C.a, C.b, { C } end
	local vb = d5 * d2 - d1 * d6
	if vb <= 0 and d2 >= 0 and d6 <= 0 then return lerpSV(A, C, d2 / (d2 - d6)) end
	local va = d3 * d6 - d5 * d4
	if va <= 0 and d4 - d3 >= 0 and d5 - d6 >= 0 then return lerpSV(B, C, (d4 - d3) / (d4 - d3 + d5 - d6)) end
	local inv = 1 / (va + vb + vc)
	local v, w = vb * inv, vc * inv
	local u = 1 - v - w
	return A.w * u + B.w * v + C.w * w, A.a * u + B.a * v + C.a * w, A.b * u + B.b * v + C.b * w, { A, B, C }
end
local function closestSimplex(s: { SV }): (boolean, any, any, any, { SV })
	local n = #s
	if n == 1 then
		return s[1].w:Dot(s[1].w) <= EPS * EPS, s[1].w, s[1].a, s[1].b, s
	elseif n == 2 then
		local A, B = s[1], s[2]
		local ab = B.w - A.w
		local den = ab:Dot(ab)
		if den <= PARALLEL_EPS then return A.w:Dot(A.w) <= EPS * EPS, A.w, A.a, A.b, { A } end
		local t = math.clamp(-A.w:Dot(ab) / den, 0, 1)
		local w, a, b, kept =
			if t <= 0 then A.w elseif t >= 1 then B.w else A.w + ab * t,
			if t <= 0 then A.a elseif t >= 1 then B.a else A.a + (B.a - A.a) * t,
			if t <= 0 then A.b elseif t >= 1 then B.b else A.b + (B.b - A.b) * t,
			if t <= 0 then { A } elseif t >= 1 then { B } else { A, B }
		return w:Dot(w) <= EPS * EPS, w, a, b, kept
	elseif n == 3 then
		local w, a, b, kept = closestTri(s)
		return w:Dot(w) <= EPS * EPS, w, a, b, kept
	end
	local A, B, C, D = s[1], s[2], s[3], s[4]
	local bestD, bW, bA, bB, bK: any, outside = math.huge, A.w, A.a, A.b, { A }, false
	for _, face in { { { A, B, C }, D.w }, { { A, C, D }, B.w }, { { A, D, B }, C.w }, { { B, D, C }, A.w } } do
		local tri, opp = face[1], face[2]
		local norm = (tri[2].w - tri[1].w):Cross(tri[3].w - tri[1].w)
		if (-tri[1].w:Dot(norm)) * ((opp - tri[1].w):Dot(norm)) < 0 then
			outside = true
			local fw, fa, fb, fk = closestTri(tri)
			local dSq = fw:Dot(fw)
			if dSq < bestD then
				bestD, bW, bA, bB, bK = dSq, fw, fa, fb, fk
			end
		end
	end
	if not outside then return true, A.w * 0, A.a, A.b, s end
	return bestD <= EPS * EPS, bW, bA, bB, bK
end

local function gjkClosest(
	kA: string,
	cfA: any,
	szA: any,
	kB: string,
	cfB: any,
	szB: any,
	V3: any
): (boolean, number, any, any, any)
	local function sv(dir: any): SV
		local pA, pB = supportPoint(kA, cfA, szA, dir, V3), supportPoint(kB, cfB, szB, -dir, V3)
		return { w = pA - pB, a = pA, b = pB }
	end
	local d0 = cfA.Position - cfB.Position
	local v0 = sv(if d0.Magnitude <= PARALLEL_EPS then V3.xAxis else d0)
	local simplex: { SV }, bV, bA, bB = { v0 }, v0.w, v0.a, v0.b
	for _ = 1, 32 do
		local dSq = bV:Dot(bV)
		if dSq <= 1e-12 then return true, 0, bA, bB, V3.zero end
		local nxt = sv(-bV)
		if dSq - bV:Dot(nxt.w) <= 1e-7 * math.max(1, dSq) then
			local d = math.sqrt(dSq)
			return false, d, bA, bB, bV / d
		end
		for _, s in simplex do
			local diff = s.w - nxt.w
			if diff:Dot(diff) <= 1e-11 then
				local d = math.sqrt(dSq)
				return false, d, bA, bB, bV / d
			end
		end
		table.insert(simplex, nxt)
		local hit, w, a, b, kept = closestSimplex(simplex)
		if hit then return true, 0, a, b, V3.zero end
		simplex, bV, bA, bB = kept, w, a, b
	end
	local fd = bV.Magnitude
	return fd <= EPS, if fd <= EPS then 0 else fd, bA, bB, if fd <= EPS then V3.zero else bV / fd
end

local function overlapShapes(kA: string, cfA: any, szA: any, kB: string, cfB: any, szB: any, V3: any): boolean
	if kA == "Box" and kB == "Box" then return (satBoxes(cfA, szA, cfB, szB, nil)) end
	if kA == "Ball" then
		return overlapSphereShape(cfA.Position, math.max(math.min(szA.X, szA.Y, szA.Z) * 0.5, 0), kB, cfB, szB)
	end
	if kB == "Ball" then
		return overlapSphereShape(cfB.Position, math.max(math.min(szB.X, szB.Y, szB.Z) * 0.5, 0), kA, cfA, szA)
	end
	return (satBoxes(cfA, szA, cfB, szB, nil)) and (gjkClosest(kA, cfA, szA, kB, cfB, szB, V3))
end

local function queryOverlaps(ws: any, terrain: any, params: any?, ctx: any, excl: any?, pred: (any) -> boolean): { any }
	local out = {}
	for _, p in Spatial.candidates(ws, terrain, ctx, params, excl) do
		if pred(p) then table.insert(out, p) end
	end
	return Spatial.limit(out, params)
end
function Spatial.getPartBoundsInBox(ws: any, terrain: any, ctx: any, cf: any?, sz: any?, params: any?): { any }
	if cf == nil or sz == nil then return {} end
	local V3 = ctx.dt.Vector3
	return queryOverlaps(
		ws,
		terrain,
		params,
		ctx,
		nil,
		function(p) return overlapShapes("Box", cf, sz, partShape(p), p._props.CFrame, p._props.Size, V3) end
	)
end
function Spatial.getPartBoundsInRadius(ws: any, terrain: any, ctx: any, pos: any?, r: number?, params: any?): { any }
	if pos == nil or r == nil or r < 0 then return {} end
	return queryOverlaps(
		ws,
		terrain,
		params,
		ctx,
		nil,
		function(p) return overlapSphereShape(pos, r, partShape(p), p._props.CFrame, p._props.Size) end
	)
end
function Spatial.getPartsInPart(ws: any, terrain: any, ctx: any, part: any?, params: any?): { any }
	if part == nil then return {} end
	local V3, kA, cfA, szA = ctx.dt.Vector3, partShape(part), part._props.CFrame, part._props.Size
	return queryOverlaps(
		ws,
		terrain,
		params,
		ctx,
		part,
		function(o) return overlapShapes(kA, cfA, szA, partShape(o), o._props.CFrame, o._props.Size, V3) end
	)
end

local function spherecastVsBox(
	origin: any,
	radius: number,
	dir: any,
	boxCf: any,
	boxSize: any,
	V3: any
): (number?, any?, any?)
	if overlapSphereBox(origin, radius - EPS, boxCf, boxSize) then return nil, nil, nil end
	local o, d = boxCf:PointToObjectSpace(origin), boxCf:VectorToObjectSpace(dir)
	local hx, hy, hz = halfExtents(boxSize)
	local bestT: number?, bestC: any, bestN: any = nil, nil, nil
	local function rec(t: number, c: any, n: any)
		if t < -EPS or t > 1 then return end
		local tc = if t > 0 then t else 0
		if bestT == nil or tc < bestT then
			bestT, bestC, bestN = tc, c, n
		end
	end
	local axes = {
		{ o.X, d.X, hx, o.Y, d.Y, hy, o.Z, d.Z, hz, 1 },
		{ o.Y, d.Y, hy, o.X, d.X, hx, o.Z, d.Z, hz, 2 },
		{ o.Z, d.Z, hz, o.X, d.X, hx, o.Y, d.Y, hy, 3 },
	}
	for _, sp in axes do
		local ou, du, hu, ov, dv, hv, ow, dw, hw, idx = table.unpack(sp)
		for s = -1, 1, 2 do
			if du * s < -PARALLEL_EPS then
				local t = (s * (hu + radius) - ou) / du
				local vh, wh = ov + t * dv, ow + t * dw
				if t >= -EPS and t <= 1 and math.abs(vh) <= hv + 1e-7 and math.abs(wh) <= hw + 1e-7 then
					rec(
						t,
						permute3(idx, s * hu, math.clamp(vh, -hv, hv), math.clamp(wh, -hw, hw), V3),
						permute3(idx, s, 0, 0, V3)
					)
				end
			end
		end
		local a = dv * dv + dw * dw
		if radius > 0 and a > PARALLEL_EPS then
			for sv = -1, 1, 2 do
				for sw = -1, 1, 2 do
					local ev, ew = sv * hv, sw * hw
					local pv, pw = ov - ev, ow - ew
					local b = pv * dv + pw * dw
					local disc = b * b - a * (pv * pv + pw * pw - radius * radius)
					if disc >= 0 then
						local t = (-b - math.sqrt(disc)) / a
						local uh = ou + t * du
						if t >= -EPS and t <= 1 and math.abs(uh) <= hu + 1e-7 then
							local nv, nw = pv + t * dv, pw + t * dw
							local m = math.sqrt(nv * nv + nw * nw)
							if nv * dv + nw * dw < 0 and m > PARALLEL_EPS then
								rec(
									t,
									permute3(idx, math.clamp(uh, -hu, hu), ev, ew, V3),
									permute3(idx, 0, nv / m, nw / m, V3)
								)
							end
						end
					end
				end
			end
		end
	end
	if radius > 0 then
		local dSq = d:Dot(d)
		for sx = -1, 1, 2 do
			for sy = -1, 1, 2 do
				for sz = -1, 1, 2 do
					local c = V3.new(sx * hx, sy * hy, sz * hz)
					local p = o - c
					local b = p:Dot(d)
					local disc = b * b - dSq * (p:Dot(p) - radius * radius)
					if disc >= 0 then
						local t = (-b - math.sqrt(disc)) / dSq
						local nv = p + d * t
						local m = nv.Magnitude
						if t >= -EPS and t <= 1 and nv:Dot(d) < 0 and m > PARALLEL_EPS then rec(t, c, nv / m) end
					end
				end
			end
		end
	end
	if bestT == nil then return nil, nil, nil end
	return bestT, boxCf:PointToWorldSpace(bestC), boxCf:VectorToWorldSpace(bestN).Unit
end

local function clipPoly(poly: { any }, axis: any, off: number, sign: number): { any }
	if #poly == 0 then return poly end
	local out, prev = {}, poly[#poly]
	local prevD = (prev:Dot(axis) - off) * sign
	for _, cur in poly do
		local curD = (cur:Dot(axis) - off) * sign
		local cIn, pIn = curD <= 1e-5, prevD <= 1e-5
		if cIn ~= pIn then table.insert(out, prev + (cur - prev) * (prevD / (prevD - curD))) end
		if cIn then table.insert(out, cur) end
		prev, prevD = cur, curD
	end
	return out
end

local function blockcastVsBox(cfA: any, sizeA: any, dir: any, cfB: any, sizeB: any, V3: any): (number?, any?, any?)
	local hit, tE, tX, hitN = satBoxes(cfA, sizeA, cfB, sizeB, dir)
	if not hit or hitN == nil or tE < -EPS or tE > 1 or tX < 0 then return nil, nil, nil end
	local t, cfAt = math.max(0, tE), cfA + dir * math.max(0, tE)
	local hx, hy, hz = halfExtents(sizeA)
	local ld = cfAt:VectorToObjectSpace(-hitN)
	local bestP, raw, supA = -math.huge, {}, {}
	for sx = -1, 1, 2 do
		for sy = -1, 1, 2 do
			for sz = -1, 1, 2 do
				local lp = V3.new(sx * hx, sy * hy, sz * hz)
				local pr = lp:Dot(ld)
				table.insert(raw, { lp = lp, pr = pr })
				if pr > bestP then bestP = pr end
			end
		end
	end
	local tol = 1e-3 * math.max(1, sizeA.Magnitude)
	for _, e in raw do
		if e.pr >= bestP - tol then table.insert(supA, (cfAt:PointToWorldSpace(e.lp))) end
	end
	if #supA == 4 then
		local c = (supA[1] + supA[2] + supA[3] + supA[4]) * 0.25
		local ref = supA[1] - c
		local tan = (-hitN):Cross(ref)
		table.sort(supA, function(p1, p2)
			local d1, d2 = p1 - c, p2 - c
			return math.atan2(d1:Dot(tan), d1:Dot(ref)) < math.atan2(d2:Dot(tan), d2:Dot(ref))
		end)
	end
	local clipped, hB = supA, { halfExtents(sizeB) }
	if #clipped == 2 then
		local b0, b1 = cfB:PointToObjectSpace(clipped[1]), cfB:PointToObjectSpace(clipped[2])
		local seg, sLo, sHi = b1 - b0, 0, 1
		local c0, sc = { b0.X, b0.Y, b0.Z }, { seg.X, seg.Y, seg.Z }
		for i = 1, 3 do
			if math.abs(sc[i]) > PARALLEL_EPS then
				local hb = hB[i] + 1e-4
				local s1, s2 = (-hb - c0[i]) / sc[i], (hb - c0[i]) / sc[i]
				if s1 > s2 then
					s1, s2 = s2, s1
				end
				sLo, sHi = math.max(sLo, s1), math.min(sHi, s2)
			end
		end
		if sLo <= sHi then
			return t, cfB:PointToWorldSpace(clampBoxLocal(b0 + seg * ((sLo + sHi) * 0.5), sizeB, V3)), hitN.Unit
		end
	elseif #clipped >= 3 then
		local axB, cB = obbAxes(cfB), cfB.Position
		for j = 1, 3 do
			clipped = clipPoly(clipPoly(clipped, axB[j], cB:Dot(axB[j]) + hB[j], 1), axB[j], cB:Dot(axB[j]) - hB[j], -1)
		end
	end
	local pts, sum = if #clipped > 0 then clipped else supA, V3.zero
	for _, p in pts do
		sum += p
	end
	local mean = sum / math.max(#pts, 1)
	return t,
		if #clipped > 0 then mean else cfB:PointToWorldSpace(clampBoxLocal(cfB:PointToObjectSpace(mean), sizeB, V3)),
		hitN.Unit
end

local function conservativeAdvance(
	kA: string,
	cfA: any,
	szA: any,
	dir: any,
	kB: string,
	cfB: any,
	szB: any,
	V3: any
): (number?, any?, any?)
	local hit0, dist, pA, pB, n = gjkClosest(kA, cfA, szA, kB, cfB, szB, V3)
	if hit0 then return nil, nil, nil end
	local t = 0
	for _ = 1, 64 do
		if dist <= 1e-4 then return t, pB, n end
		local closing = -dir:Dot(n)
		if closing <= 1e-9 then return nil, nil, nil end
		t += dist / closing
		if t > 1 + 1e-6 then return nil, nil, nil end
		t = math.min(t, 1)
		local over, nd, nA, nB, nN = gjkClosest(kA, cfA + dir * t, szA, kB, cfB, szB, V3)
		if over then return t, pB, n end
		dist, pA, pB, n = nd, nA, nB, nN
		if dist <= 1e-4 then return t, (pA + pB) * 0.5, n end
	end
	return if dist <= 1e-3 then t else nil, pB, n
end

local function sweepCandidates(
	ws: any,
	terrain: any,
	dir: any,
	params: any?,
	ctx: any,
	excl: any?,
	testPart: (any) -> (number?, any?, any?)
): any
	local dirLen = dir.Magnitude
	if dirLen <= PARALLEL_EPS then return nil end
	local bestT, bestP: any, bestPos: any, bestN: any = math.huge, nil, nil, nil
	for _, part in Spatial.candidates(ws, terrain, ctx, params, excl) do
		local t, pos, norm = testPart(part)
		if t ~= nil and t < bestT then
			bestT, bestP, bestPos, bestN = t, part, pos, norm
		end
	end
	if bestP == nil then return nil end
	return ctx.dt.newRaycastResult(
		bestP,
		bestPos,
		bestN,
		dirLen * bestT,
		bestP._props.Material or ctx.Enum.Material.Plastic
	)
end

function Spatial.blockcast(ws: any, terrain: any, ctx: any, cf: any, sz: any, dir: any, params: any?, excl: any?): any
	if cf == nil or sz == nil or dir == nil then return nil end
	local V3 = ctx.dt.Vector3
	return sweepCandidates(ws, terrain, dir, params, ctx, excl, function(part)
		local k, pCf, pSz = partShape(part), part._props.CFrame, part._props.Size
		if k == "Box" then return blockcastVsBox(cf, sz, dir, pCf, pSz, V3) end
		if k == "Ball" then
			local rB, bc = math.min(pSz.X, pSz.Y, pSz.Z) * 0.5, pCf.Position
			local st, _, sn = spherecastVsBox(bc, rB, -dir, cf, sz, V3)
			if st ~= nil and sn ~= nil then return st, bc - sn * rB, -sn end
			return nil, nil, nil
		end
		return conservativeAdvance("Box", cf, sz, dir, k, pCf, pSz, V3)
	end)
end

function Spatial.spherecast(
	ws: any,
	terrain: any,
	ctx: any,
	pos: any,
	r: number,
	dir: any,
	params: any?,
	excl: any?
): any
	if pos == nil or r == nil or dir == nil or r < 0 then return nil end
	local V3, ray = ctx.dt.Vector3, { pos.X, pos.Y, pos.Z, dir.X, dir.Y, dir.Z }
	local sCf, sSz = ctx.dt.CFrame.new(pos), V3.new(r * 2, r * 2, r * 2)
	return sweepCandidates(ws, terrain, dir, params, ctx, excl, function(part)
		local k, pCf, pSz = partShape(part), part._props.CFrame, part._props.Size
		if k == "Box" then return spherecastVsBox(pos, r, dir, pCf, pSz, V3) end
		if k == "Ball" then
			local rB = math.min(pSz.X, pSz.Y, pSz.Z) * 0.5
			local hitT, nx, ny, nz = rayVsShape("Ball", pCf, r + rB, r + rB, r + rB, ray)
			if hitT ~= nil then
				local m = math.sqrt(nx * nx + ny * ny + nz * nz)
				local inv = if m > PARALLEL_EPS then 1 / m else 1
				local hitN = V3.new(nx * inv, ny * inv, nz * inv)
				return hitT, pCf.Position + hitN * rB, hitN
			end
			return nil, nil, nil
		end
		return conservativeAdvance("Ball", sCf, sSz, dir, k, pCf, pSz, V3)
	end)
end

function Spatial.shapecast(
	ws: any,
	terrain: any,
	ctx: any,
	part: any,
	dir: any,
	params: any?,
	cfOvr: any?,
	szOvr: any?
): any
	if part == nil or dir == nil then return nil end
	local cf, sz, k = cfOvr or part._props.CFrame, szOvr or part._props.Size, partShape(part)
	if k == "Ball" then
		return Spatial.spherecast(ws, terrain, ctx, cf.Position, math.min(sz.X, sz.Y, sz.Z) * 0.5, dir, params, part)
	end
	if k == "Box" then return Spatial.blockcast(ws, terrain, ctx, cf, sz, dir, params, part) end
	local V3 = ctx.dt.Vector3
	return sweepCandidates(
		ws,
		terrain,
		dir,
		params,
		ctx,
		part,
		function(o)
			return conservativeAdvance("Cylinder", cf, sz, dir, partShape(o), o._props.CFrame, o._props.Size, V3)
		end
	)
end

return Spatial

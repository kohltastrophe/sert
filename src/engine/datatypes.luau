--!strict
--!native
-- Headless Roblox datatype and Enum doubles for standalone Luau (`sert.env`).

local Rng = require("../core/rng")
local mutantSlot = require("../core/mutant")
local Generated = require("./generated")
local Parallel = require("./parallel")

local Datatypes: any = {}
local nativeType, nativeTypeof = type, typeof
local vectorCreate: ((number, number, number) -> any)? = if (vector :: any) ~= nil then (vector :: any).create else nil
local vector3Cache: { [any]: any } = setmetatable({}, { __mode = "v" }) :: any

local function doubleTag(v: any): string?
	if nativeType(v) ~= "table" then return nil end
	local mt = getmetatable(v)
	if nativeType(mt) == "table" and nativeType(rawget(mt, "__type")) == "string" then
		return rawget(mt, "__type") :: string
	end
	return if rawget(v, "_isInstance") == true then "Instance" else nil
end
local function customTypeof(v: any): string return doubleTag(v) or nativeTypeof(v) end
local function customType(v: any): string return if doubleTag(v) ~= nil then "userdata" else nativeType(v) end
Datatypes.typeof, Datatypes.type, Datatypes.doubleTag, Datatypes.SharedTable =
	customTypeof, customType, doubleTag, Parallel.SharedTable

local DATATYPE_GLOBALS = table.freeze(
	string.split(
		"Random,Ray,Color3,BrickColor,UDim,UDim2,Vector2,Vector3,Vector2int16,Vector3int16,CFrame,Rect,Region3,Region3int16,Axes,Faces,NumberRange,ColorSequence,ColorSequenceKeypoint,NumberSequence,NumberSequenceKeypoint,Font,TweenInfo,FloatCurveKey,Enum,DateTime,CatalogSearchParams,RaycastParams,OverlapParams,PhysicalProperties,PathWaypoint,SharedTable",
		","
	)
)
Datatypes.DATATYPE_GLOBALS = DATATYPE_GLOBALS

local customUtf8 = table.freeze(setmetatable({
	graphemes = function(str: string, i: number?, j: number?)
		local pos, stop = i or 1, j or #str
		return function(): (number?, number?)
			if pos > stop or pos > #str then return nil, nil end
			local first, b = pos, string.byte(str, pos)
			local last =
				math.min(pos + (if b < 0x80 then 1 elseif b < 0xE0 then 2 elseif b < 0xF0 then 3 else 4) - 1, #str)
			pos = last + 1
			return first, last
		end
	end,
	nfcnormalize = function(s: string): string return s end,
	nfdnormalize = function(s: string): string return s end,
}, { __index = utf8 }))
Datatypes.utf8 = customUtf8

local function near(a: number, b: number, eps: number?): boolean return a == b or math.abs(a - b) <= (eps or 1e-5) end
local function clamp01(n: number): number return math.clamp(n, 0, 1) end
local function enumItemName(v: any): string? return if customTypeof(v) == "EnumItem" then v.Name else nil end
local function freezeWith(t: any, mt: any): any return table.freeze(setmetatable(t, mt) :: any) end

local function makeValueMeta(tn: string, eqFields: { string }, toStr: (any) -> string, index: any?, ro: boolean?): any
	return {
		__type = tn,
		__index = index,
		__tostring = toStr,
		__newindex = if ro
			then function(_: any, k: any) error(`{tostring(k)} cannot be assigned to on {tn}`, 2) end
			else nil,
		__eq = function(a: any, b: any): boolean
			if customTypeof(a) ~= tn or customTypeof(b) ~= tn then return false end
			for _, f in eqFields do
				if a[f] ~= b[f] then return false end
			end
			return true
		end,
	}
end

local function defSimple(
	tn: string,
	eqFields: { string },
	toStr: (any) -> string,
	ctor: (...any) -> any,
	ro: boolean?
): any
	local mt = makeValueMeta(tn, eqFields, toStr, nil, ro)
	local api = table.freeze({ new = function(...: any): any return freezeWith(ctor(...), mt) end })
	Datatypes[tn] = api
	return api
end

local Color3: any = {}
local Color3Meta = makeValueMeta("Color3", { "R", "G", "B" }, function(s) return `{s.R}, {s.G}, {s.B}` end, Color3)
function Color3.new(r: number?, g: number?, b: number?): any
	return freezeWith({ R = r or 0, G = g or 0, B = b or 0 }, Color3Meta)
end
function Color3.fromRGB(r: number?, g: number?, b: number?): any
	return Color3.new((r or 0) / 255, (g or 0) / 255, (b or 0) / 255)
end
function Color3.fromHSV(h: number?, s: number?, v: number?): any
	local hh, ss, vv = ((h or 0) % 1) * 6, clamp01(s or 0), clamp01(v or 0)
	local c = vv * ss
	local x, m = c * (1 - math.abs((hh % 2) - 1)), vv - c
	local sec = math.floor(hh) % 6
	local rgb = ({ { c, x, 0 }, { x, c, 0 }, { 0, c, x }, { 0, x, c }, { x, 0, c }, { c, 0, x } })[sec + 1]
	return Color3.new(rgb[1] + m, rgb[2] + m, rgb[3] + m)
end
function Color3.fromHex(hex: string): any
	local clean = if type(hex) == "string" then string.match(hex, "^#?(%x+)$") else nil
	if clean ~= nil then
		if #clean == 3 then clean = string.gsub(clean, ".", "%0%0") end
		if #clean == 6 then
			return Color3.fromRGB(
				tonumber(string.sub(clean, 1, 2), 16),
				tonumber(string.sub(clean, 3, 4), 16),
				tonumber(string.sub(clean, 5, 6), 16)
			)
		end
	end
	error(`Color3.fromHex: invalid hex "{hex}"`, 0)
end
function Color3.ToHSV(self: any): (number, number, number)
	local r, g, b = self.R, self.G, self.B
	local mx, mn = math.max(r, g, b), math.min(r, g, b)
	local d = mx - mn
	local h = if d == 0
		then 0
		else (if mx == r
			then (g - b) / d + (if g < b then 6 else 0)
			elseif mx == g then (b - r) / d + 2
			else (r - g) / d + 4) / 6
	return h, if mx <= 0 then 0 else d / mx, mx
end
Color3.toHSV = Color3.ToHSV
function Color3.ToHex(s: any): string
	return string.format(
		"%02x%02x%02x",
		math.round(clamp01(s.R) * 255),
		math.round(clamp01(s.G) * 255),
		math.round(clamp01(s.B) * 255)
	)
end
function Color3.Lerp(s: any, g: any, a: number): any
	return Color3.new(s.R + (g.R - s.R) * a, s.G + (g.G - s.G) * a, s.B + (g.B - s.B) * a)
end
Datatypes.Color3 = table.freeze(Color3)

local BRICKS: { { any } } = {}
for _, row in
	string.split(
		"White|1|242|243|243;Grey|2|161|165|162;Light yellow|3|249|233|153;Brick yellow|5|215|197|154;Bright red|21|196|40|28;Bright blue|23|13|105|172;Bright yellow|24|245|205|48;Black|26|27|42|53;Dark green|28|40|127|71;Bright green|37|75|151|75;Bright orange|106|218|133|65;Medium stone grey|194|163|162|165;Institutional white|1001|248|248|248;Really black|1003|17|17|17;Really red|1004|255|0|0;Lime green|1020|0|255|0;Really blue|1010|0|0|255;New Yeller|1009|255|255|0",
		";"
	)
do
	local p = string.split(row, "|")
	table.insert(BRICKS, { p[1] :: any, tonumber(p[2]), tonumber(p[3]), tonumber(p[4]), tonumber(p[5]) })
end
local BrickColor: any = {}
local BrickColorMeta = makeValueMeta("BrickColor", { "Number" }, function(s) return s.Name end, BrickColor)
local function makeBrick(e: { any }): any
	local c = Color3.fromRGB(e[3], e[4], e[5])
	return freezeWith({ Name = e[1], Number = e[2], Color = c, r = c.R, g = c.G, b = c.B }, BrickColorMeta)
end
function BrickColor.palette(idx: number): any
	if type(idx) ~= "number" or idx ~= idx or math.abs(idx) == math.huge then
		error("BrickColor.palette: index must be a finite number", 2)
	end
	return makeBrick(BRICKS[(math.abs(math.floor(idx)) % #BRICKS) + 1])
end
function BrickColor.new(a: any, b: number?, c: number?): any
	if type(a) == "string" then
		local lo = string.lower(a)
		for _, e in BRICKS do
			if string.lower(e[1]) == lo then return makeBrick(e) end
		end
	elseif type(a) == "number" and b == nil then
		for _, e in BRICKS do
			if e[2] == a then return makeBrick(e) end
		end
		return BrickColor.palette(a)
	elseif type(a) == "number" and b ~= nil and c ~= nil then
		return BrickColor.new(Color3.new(a, b, c))
	elseif customTypeof(a) == "Color3" then
		local best, bestD = BRICKS[1], math.huge
		for _, e in BRICKS do
			local dr, dg, db = a.R - e[3] / 255, a.G - e[4] / 255, a.B - e[5] / 255
			local d = dr * dr + dg * dg + db * db
			if d < bestD then
				bestD, best = d, e
			end
		end
		return makeBrick(best)
	end
	return makeBrick(BRICKS[12])
end
local brickRng = 1
function BrickColor.random(): any
	brickRng = Rng.xorshift32(brickRng)
	return makeBrick(BRICKS[(brickRng % #BRICKS) + 1])
end
for _, pair in
	string.split("White:White,Black:Black,Red:Bright red,Green:Dark green,Blue:Bright blue,Yellow:Bright yellow", ",")
do
	local m, n = string.match(pair, "^([^:]+):(.+)$")
	BrickColor[m :: string] = function(): any return BrickColor.new(n) end
end
Datatypes.BrickColor = table.freeze(BrickColor)

local UDim: any = {}
local UDimMeta = makeValueMeta("UDim", { "Scale", "Offset" }, function(s) return `{s.Scale}, {s.Offset}` end, UDim)
function UDim.new(s: number?, o: number?): any
	local off = o or 0
	return freezeWith({ Scale = s or 0, Offset = if off >= 0 then math.floor(off) else math.ceil(off) }, UDimMeta)
end
UDimMeta.__add = function(a: any, b: any) return UDim.new(a.Scale + b.Scale, a.Offset + b.Offset) end
UDimMeta.__sub = function(a: any, b: any) return UDim.new(a.Scale - b.Scale, a.Offset - b.Offset) end
UDimMeta.__unm = function(a: any) return UDim.new(-a.Scale, -a.Offset) end
Datatypes.UDim = table.freeze(UDim)

local UDim2: any = {}
local UDim2Meta = makeValueMeta(
	"UDim2",
	{ "X", "Y" },
	function(s) return `\{{s.X.Scale}, {s.X.Offset}\}, \{{s.Y.Scale}, {s.Y.Offset}\}` end,
	UDim2
)
function UDim2.new(a: any?, b: any?, c: number?, d: number?): any
	local pair = customTypeof(a) == "UDim" and customTypeof(b) == "UDim"
	local x, y = if pair then a else UDim.new(a or 0, b or 0), if pair then b else UDim.new(c or 0, d or 0)
	return freezeWith({ X = x, Y = y, Width = x, Height = y }, UDim2Meta)
end
-- selene: allow(roblox_manual_fromscale_or_fromoffset)
function UDim2.fromScale(xs: number?, ys: number?): any return UDim2.new(xs or 0, 0, ys or 0, 0) end
-- selene: allow(roblox_manual_fromscale_or_fromoffset)
function UDim2.fromOffset(xo: number?, yo: number?): any return UDim2.new(0, xo or 0, 0, yo or 0) end
function UDim2.Lerp(s: any, g: any, a: number): any
	return UDim2.new(
		s.X.Scale + (g.X.Scale - s.X.Scale) * a,
		s.X.Offset + (g.X.Offset - s.X.Offset) * a,
		s.Y.Scale + (g.Y.Scale - s.Y.Scale) * a,
		s.Y.Offset + (g.Y.Offset - s.Y.Offset) * a
	)
end
UDim2Meta.__add = function(a: any, b: any) return UDim2.new(a.X + b.X, a.Y + b.Y) end
UDim2Meta.__sub = function(a: any, b: any) return UDim2.new(a.X - b.X, a.Y - b.Y) end
UDim2Meta.__unm = function(a: any) return UDim2.new(-a.X, -a.Y) end
Datatypes.UDim2 = table.freeze(UDim2)

local function toInt16(n: number?): number
	local v = n or 0
	if v ~= v then return 0 end
	return (((if v < 0 then math.ceil(v) else math.floor(v)) + 32768) % 65536) - 32768
end

local VEC_OPS: {
	[string]: {
		fn: (number, number) -> number,
		op: string,
		allowLeftNum: boolean?,
		allowRightNum: boolean?,
	},
} =
	{
		__add = { fn = function(a, b) return a + b end, op = "add" },
		__sub = { fn = function(a, b) return a - b end, op = "sub" },
		__mul = { fn = function(a, b) return a * b end, op = "mul", allowLeftNum = true, allowRightNum = true },
		__div = { fn = function(a, b) return a / b end, op = "div", allowRightNum = true },
		__idiv = { fn = function(a, b) return a // b end, op = "idiv", allowRightNum = true },
	}

local function makeVectorType(tn: string, is3D: boolean, isInt16: boolean): any
	local Vec: any, Meta: any = {}, { __type = tn }
	local function make(x: number?, y: number?, z: number?): any
		if isInt16 then
			return freezeWith(
				if is3D then { X = toInt16(x), Y = toInt16(y), Z = toInt16(z) } else { X = toInt16(x), Y = toInt16(y) },
				Meta
			)
		end
		local vx, vy = x or 0, y or 0
		if is3D then
			local vz, key: any = z or 0, nil
			if vectorCreate ~= nil and vx == vx and vy == vy and vz == vz then
				key = vectorCreate(vx, vy, vz)
				local hit = vector3Cache[key]
				if hit ~= nil and rawequal(hit.X, vx) and rawequal(hit.Y, vy) and rawequal(hit.Z, vz) then
					return hit
				end
			end
			local made = freezeWith({ X = vx, Y = vy, Z = vz, x = vx, y = vy, z = vz }, Meta)
			if key ~= nil and vector3Cache[key] == nil then vector3Cache[key] = made end
			return made
		end
		return freezeWith({ X = vx, Y = vy, x = vx, y = vy }, Meta)
	end
	Vec.new = make
	local function mk(x: number, y: number, z: number): any return if is3D then make(x, y, z) else make(x, y) end
	if not isInt16 then
		Meta.__index = function(s: any, k: string): any
			if k == "Magnitude" then return math.sqrt(s.X * s.X + s.Y * s.Y + (if is3D then s.Z * s.Z else 0)) end
			if k == "Unit" then
				local m = math.sqrt(s.X * s.X + s.Y * s.Y + (if is3D then s.Z * s.Z else 0))
				return mk(s.X / m, s.Y / m, (if is3D then s.Z else 0) / m)
			end
			return Vec[k]
		end
		Vec.Lerp = function(s: any, g: any, a: number): any
			return mk(s.X + (g.X - s.X) * a, s.Y + (g.Y - s.Y) * a, if is3D then s.Z + (g.Z - s.Z) * a else 0)
		end
		Vec.Dot = function(s: any, o: any): number return s.X * o.X + s.Y * o.Y + (if is3D then s.Z * o.Z else 0) end
		Vec.FuzzyEq = function(s: any, o: any, e: number?): boolean
			local ep = e or 1e-5
			return customTypeof(o) == tn
				and near(s.X, o.X, ep)
				and near(s.Y, o.Y, ep)
				and (not is3D or near(s.Z, o.Z, ep))
		end
		for n, fn in
			{ Abs = math.abs, Ceil = math.ceil, Floor = math.floor, Sign = math.sign } :: { [string]: (number) -> number }
		do
			Vec[n] = function(s: any): any return mk(fn(s.X), fn(s.Y), if is3D then fn(s.Z) else 0) end
		end
		for n, fn in { Max = math.max, Min = math.min } :: { [string]: (number, number) -> number } do
			Vec[n] = function(s: any, ...: any): any
				local x, y, z = s.X, s.Y, if is3D then s.Z else 0
				for i = 1, select("#", ...) do
					local v = select(i, ...)
					x, y, z = fn(x, v.X), fn(y, v.Y), if is3D then fn(z, v.Z) else 0
				end
				return mk(x, y, z)
			end
			Vec[string.lower(n)] = function(f: any, ...: any): any
				if customTypeof(f) ~= tn then error(`{tn}.{string.lower(n)} expects at least one {tn}`, 2) end
				return f[n](f, ...)
			end
		end
		Vec.zero, Vec.one, Vec.xAxis, Vec.yAxis = mk(0, 0, 0), mk(1, 1, 1), mk(1, 0, 0), mk(0, 1, 0)
		if is3D then Vec.zAxis = make(0, 0, 1) end
	else
		Meta.__index = Vec
	end
	for mm, spec in VEC_OPS do
		local fn, op = spec.fn, spec.op
		local allowLeft, allowRight = spec.allowLeftNum == true, spec.allowRightNum == true
		Meta[mm] = function(a: any, b: any): any
			if type(a) == "number" then
				if not allowLeft then
					error(`attempt to perform arithmetic ({op}) on {type(a)} and {customTypeof(b)}`, 2)
				end
				return mk(fn(a, b.X), fn(a, b.Y), if is3D then fn(a, b.Z) else 0)
			elseif type(b) == "number" then
				if not allowRight then
					error(`attempt to perform arithmetic ({op}) on {customTypeof(a)} and {type(b)}`, 2)
				end
				return mk(fn(a.X, b), fn(a.Y, b), if is3D then fn(a.Z, b) else 0)
			end
			return mk(fn(a.X, b.X), fn(a.Y, b.Y), if is3D then fn(a.Z, b.Z) else 0)
		end
	end
	Meta.__unm = function(a: any) return mk(-a.X, -a.Y, if is3D then -a.Z else 0) end
	Meta.__eq = function(a: any, b: any): boolean
		return customTypeof(a) == tn
			and customTypeof(b) == tn
			and a.X == b.X
			and a.Y == b.Y
			and (not is3D or a.Z == b.Z)
	end
	Meta.__tostring = function(s: any): string return if is3D then `{s.X}, {s.Y}, {s.Z}` else `{s.X}, {s.Y}` end
	return Vec
end

local Vector2 = makeVectorType("Vector2", false, false)
Vector2.Cross = function(s: any, o: any): number return s.X * o.Y - s.Y * o.X end
Vector2.Angle = function(s: any, o: any, signed: boolean?): number
	if (s.X == 0 and s.Y == 0) or (o.X == 0 and o.Y == 0) then return 0 end
	local c, d = s.X * o.Y - s.Y * o.X, s.X * o.X + s.Y * o.Y
	return if signed then math.atan2(c, d) else math.atan2(math.abs(c), d)
end
Datatypes.Vector2 = table.freeze(Vector2)

local Vector3 = makeVectorType("Vector3", true, false)
Vector3.Cross = function(s: any, o: any): any
	return Vector3.new(s.Y * o.Z - s.Z * o.Y, s.Z * o.X - s.X * o.Z, s.X * o.Y - s.Y * o.X)
end
Vector3.Angle = function(s: any, o: any, ax: any?): number
	if s.Magnitude == 0 or o.Magnitude == 0 then return 0 end
	local c = s:Cross(o)
	local a = math.atan2(c.Magnitude, s:Dot(o))
	return if ax ~= nil and c:Dot(ax) < 0 then -a else a
end
local NORMAL_VECS: { [any]: any } = {}
for i, pair in
	{
		{ "Right", Vector3.xAxis },
		{ "Top", Vector3.yAxis },
		{ "Back", Vector3.zAxis },
		{ "Left", -Vector3.xAxis },
		{ "Bottom", -Vector3.yAxis },
		{ "Front", -Vector3.zAxis },
	}
do
	NORMAL_VECS[pair[1]], NORMAL_VECS[i - 1] = pair[2], pair[2]
end
Vector3.FromNormalId = function(n: any): any
	return NORMAL_VECS[if type(n) == "table" and n.Name then n.Name else n] or NORMAL_VECS[tostring(n)] or Vector3.zero
end
Vector3.fromNormalId = Vector3.FromNormalId
Vector3.FromAxis = function(a: any): any
	local n = if type(a) == "table" and a.Name then a.Name else tostring(a)
	return if n == "X" or a == 0
		then Vector3.xAxis
		elseif n == "Y" or a == 1 then Vector3.yAxis
		elseif n == "Z" or a == 2 then Vector3.zAxis
		else Vector3.zero
end
Vector3.fromAxis = Vector3.FromAxis
Datatypes.Vector3 = table.freeze(Vector3)
local Vector2int16, Vector3int16 =
	makeVectorType("Vector2int16", false, true), makeVectorType("Vector3int16", true, true)
Datatypes.Vector2int16, Datatypes.Vector3int16 = table.freeze(Vector2int16), table.freeze(Vector3int16)

local CFrame: any, CFrameMeta: any = {}, { __type = "CFrame" }
local function cf(t: { number }): any return freezeWith(t, CFrameMeta) end
local CF_SCALAR: { [string]: number } = { X = 1, Y = 2, Z = 3 }
function CFrameMeta.__index(s: any, k: string): any
	local si = CF_SCALAR[k]
	if si ~= nil then return s[si] end
	if k == "Position" or k == "p" then return Vector3.new(s[1], s[2], s[3]) end
	if k == "RightVector" or k == "XVector" then return Vector3.new(s[4], s[7], s[10]) end
	if k == "UpVector" or k == "YVector" then return Vector3.new(s[5], s[8], s[11]) end
	if k == "LookVector" then return Vector3.new(-s[6], -s[9], -s[12]) end
	if k == "ZVector" then return Vector3.new(s[6], s[9], s[12]) end
	if k == "Rotation" then return cf({ 0, 0, 0, s[4], s[5], s[6], s[7], s[8], s[9], s[10], s[11], s[12] }) end
	if k == "_m" then return s end
	return CFrame[k]
end
function CFrame.new(...: any): any
	local n = select("#", ...)
	if n == 1 then
		local v = select(1, ...)
		return cf({ v.X, v.Y, v.Z, 1, 0, 0, 0, 1, 0, 0, 0, 1 })
	end
	if n == 2 then return CFrame.lookAt(select(1, ...), select(2, ...)) end
	if n == 3 then
		local x, y, z = ...
		return cf({ x, y, z, 1, 0, 0, 0, 1, 0, 0, 0, 1 })
	end
	if n == 7 then
		local x, y, z, qx, qy, qz, qw = ...
		local m = math.sqrt(qx * qx + qy * qy + qz * qz + qw * qw)
		if m == 0 then return cf({ x, y, z, 1, 0, 0, 0, 1, 0, 0, 0, 1 }) end
		qx, qy, qz, qw = qx / m, qy / m, qz / m, qw / m
		local xx, yy, zz, xy, xz, yz, wx, wy, wz =
			qx * qx, qy * qy, qz * qz, qx * qy, qx * qz, qy * qz, qw * qx, qw * qy, qw * qz
		return cf({
			x,
			y,
			z,
			1 - 2 * (yy + zz),
			2 * (xy - wz),
			2 * (xz + wy),
			2 * (xy + wz),
			1 - 2 * (xx + zz),
			2 * (yz - wx),
			2 * (xz - wy),
			2 * (yz + wx),
			1 - 2 * (xx + yy),
		})
	end
	if n >= 12 then
		local a, b, c, d, e, f, g, h, i, j, k, l = ...
		return cf({ a, b, c, d, e, f, g, h, i, j, k, l })
	end
	return cf({ 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1 })
end
function CFrame.fromMatrix(p: any, vx: any, vy: any, vz: any?): any
	local z = vz or vx:Cross(vy).Unit
	return cf({ p.X, p.Y, p.Z, vx.X, vy.X, z.X, vx.Y, vy.Y, z.Y, vx.Z, vy.Z, z.Z })
end
function CFrame.lookAlong(at: any, dir: any, up: any?): any
	local fwd = if dir.Magnitude == 0 then -Vector3.zAxis else dir.Unit
	local ac = fwd:Cross(up or Vector3.yAxis)
	local rt = if ac.Magnitude > 1e-6
		then ac.Unit
		elseif math.abs(fwd.X) < 0.999 then (Vector3.xAxis - fwd * fwd.X).Unit
		else fwd:Cross(Vector3.yAxis).Unit
	return CFrame.fromMatrix(at, rt, rt:Cross(fwd).Unit, -fwd)
end
CFrame.lookAt = function(at: any, tgt: any, up: any?): any return CFrame.lookAlong(at, tgt - at, up) end
function CFrame.fromRotationBetweenVectors(from: any, to: any): any
	if from.Magnitude == 0 or to.Magnitude == 0 then return CFrame.identity end
	local u, v = from.Unit, to.Unit
	local d = math.clamp(u:Dot(v), -1, 1)
	if d > 0.999999 then return CFrame.identity end
	if d < -0.999999 then
		return CFrame.fromAxisAngle(
			(if math.abs(u.X) < 0.9 then Vector3.xAxis else Vector3.yAxis):Cross(u).Unit,
			math.pi
		)
	end
	local c = u:Cross(v)
	return CFrame.new(0, 0, 0, c.X, c.Y, c.Z, 1 + d)
end
local function rotAxis(ax: number, a: number): any
	local c, s = math.cos(a), math.sin(a)
	if ax == 1 then return cf({ 0, 0, 0, 1, 0, 0, 0, c, -s, 0, s, c }) end
	if ax == 2 then return cf({ 0, 0, 0, c, 0, s, 0, 1, 0, -s, 0, c }) end
	return cf({ 0, 0, 0, c, -s, 0, s, c, 0, 0, 0, 1 })
end
local function rotOrder(order: any?): string
	if order == nil then return "XYZ" end
	if type(order) == "string" then return order end
	if customTypeof(order) == "EnumItem" and order._typeName == "RotationOrder" then return order.Name end
	error(`invalid RotationOrder "{tostring(order)}"`, 3)
end
local ORDER_AXES: { [string]: { number } } =
	{ XYZ = { 1, 2, 3 }, YXZ = { 2, 1, 3 }, XZY = { 1, 3, 2 }, YZX = { 2, 3, 1 }, ZXY = { 3, 1, 2 }, ZYX = { 3, 2, 1 } }
function CFrame.fromEulerAngles(rx: number?, ry: number?, rz: number?, order: any?): any
	local ord = rotOrder(order)
	local seq = ORDER_AXES[ord] or error(`invalid RotationOrder "{ord}"`, 2)
	local ang = { rx or 0, ry or 0, rz or 0 }
	return rotAxis(seq[1], ang[seq[1]]) * rotAxis(seq[2], ang[seq[2]]) * rotAxis(seq[3], ang[seq[3]])
end
CFrame.fromEulerAnglesXYZ = function(rx: number?, ry: number?, rz: number?): any
	return CFrame.fromEulerAngles(rx, ry, rz, "XYZ")
end
CFrame.fromEulerAnglesYXZ = function(rx: number?, ry: number?, rz: number?): any
	return CFrame.fromEulerAngles(rx, ry, rz, "YXZ")
end
CFrame.Angles, CFrame.fromOrientation = CFrame.fromEulerAnglesXYZ, CFrame.fromEulerAnglesYXZ
function CFrame.fromAxisAngle(v: any, r: number): any
	if v.Magnitude < 1e-6 or r == 0 then return CFrame.identity end
	local u, c, s = v.Unit, math.cos(r), math.sin(r)
	local t, ux, uy, uz = 1 - c, u.X, u.Y, u.Z
	return cf({
		0,
		0,
		0,
		t * ux * ux + c,
		t * ux * uy - s * uz,
		t * ux * uz + s * uy,
		t * ux * uy + s * uz,
		t * uy * uy + c,
		t * uy * uz - s * ux,
		t * ux * uz - s * uy,
		t * uy * uz + s * ux,
		t * uz * uz + c,
	})
end
CFrame.GetComponents = function(s: any): ...number
	return s[1], s[2], s[3], s[4], s[5], s[6], s[7], s[8], s[9], s[10], s[11], s[12]
end
CFrame.components = CFrame.GetComponents
function CFrame.Inverse(s: any): any
	local x, y, z, a, b, c, d, e, f, g, h, i = s[1], s[2], s[3], s[4], s[5], s[6], s[7], s[8], s[9], s[10], s[11], s[12]
	return cf({
		-(a * x + d * y + g * z),
		-(b * x + e * y + h * z),
		-(c * x + f * y + i * z),
		a,
		d,
		g,
		b,
		e,
		h,
		c,
		f,
		i,
	})
end
function CFrame.Orthonormalize(s: any): any
	local zu = if s.ZVector.Magnitude > 1e-9 then s.ZVector.Unit else Vector3.zAxis
	local yp = s.YVector - zu * s.YVector:Dot(zu)
	local yu = if yp.Magnitude > 1e-9
		then yp.Unit
		elseif math.abs(zu.Y) < 0.9 then (Vector3.yAxis - zu * zu.Y).Unit
		else (Vector3.xAxis - zu * zu.X).Unit
	return CFrame.fromMatrix(s.Position, yu:Cross(zu).Unit, yu, zu)
end
local function mapVar(fn: (any) -> any, ...: any): ...any
	local n = select("#", ...)
	if n == 0 then
		return
	elseif n == 1 then
		return fn((select(1, ...)))
	end
	local out = table.create(n)
	for i = 1, n do
		out[i] = fn((select(i, ...)))
	end
	return table.unpack(out, 1, n)
end
local function xformVec(m: any, v: any, world: boolean, point: boolean): any
	local x, y, z =
		if not world and point then v.X - m[1] else v.X,
		if not world and point then v.Y - m[2] else v.Y,
		if not world and point then v.Z - m[3] else v.Z
	if world then
		local ox, oy, oz = if point then m[1] else 0, if point then m[2] else 0, if point then m[3] else 0
		return Vector3.new(
			ox + m[4] * x + m[5] * y + m[6] * z,
			oy + m[7] * x + m[8] * y + m[9] * z,
			oz + m[10] * x + m[11] * y + m[12] * z
		)
	end
	return Vector3.new(
		m[4] * x + m[7] * y + m[10] * z,
		m[5] * x + m[8] * y + m[11] * z,
		m[6] * x + m[9] * y + m[12] * z
	)
end
CFrame.VectorToWorldSpace = function(s: any, ...: any): ...any
	return mapVar(function(v) return xformVec(s, v, true, false) end, ...)
end
CFrame.PointToWorldSpace = function(s: any, ...: any): ...any
	return mapVar(function(v) return xformVec(s, v, true, true) end, ...)
end
CFrame.VectorToObjectSpace = function(s: any, ...: any): ...any
	return mapVar(function(v) return xformVec(s, v, false, false) end, ...)
end
CFrame.PointToObjectSpace = function(s: any, ...: any): ...any
	return mapVar(function(v) return xformVec(s, v, false, true) end, ...)
end
CFrame.ToWorldSpace = function(s: any, ...: any): ...any
	return mapVar(function(c) return s * c end, ...)
end
CFrame.ToObjectSpace = function(s: any, ...: any): ...any
	local inv = s:Inverse()
	return mapVar(function(c) return inv * c end, ...)
end
function CFrame.ToAxisAngle(self: any): (any, number)
	local a, b, c, d, e, f, g, h, i = self[4], self[5], self[6], self[7], self[8], self[9], self[10], self[11], self[12]
	local tr, qx, qy, qz, qw = a + e + i, 0, 0, 0, 1
	if tr > 0 then
		local s = math.sqrt(tr + 1) * 2
		qw, qx, qy, qz = 0.25 * s, (h - f) / s, (c - g) / s, (d - b) / s
	elseif a > e and a > i then
		local s = math.sqrt(1 + a - e - i) * 2
		qw, qx, qy, qz = (h - f) / s, 0.25 * s, (b + d) / s, (c + g) / s
	elseif e > i then
		local s = math.sqrt(1 + e - a - i) * 2
		qw, qx, qy, qz = (c - g) / s, (b + d) / s, 0.25 * s, (f + h) / s
	else
		local s = math.sqrt(1 + i - a - e) * 2
		qw, qx, qy, qz = (d - b) / s, (c + g) / s, (f + h) / s, 0.25 * s
	end
	if qw < 0 then
		qx, qy, qz, qw = -qx, -qy, -qz, -qw
	end
	local sh = math.sqrt(qx * qx + qy * qy + qz * qz)
	return if sh < 1e-7 then Vector3.yAxis else Vector3.new(qx / sh, qy / sh, qz / sh),
		if sh < 1e-7 then 0 else 2 * math.atan2(sh, qw)
end
CFrame.AngleBetween = function(s: any, o: any): number
	local _, th = (s:Inverse() * o):ToAxisAngle()
	return th
end
CFrame.Lerp = function(s: any, g: any, a: number): any
	if a == 0 then
		return s
	elseif a == 1 then
		return g
	end
	local axis, th = (s:Inverse() * g):ToAxisAngle()
	return (if th < 1e-7 then s.Rotation else s.Rotation * CFrame.fromAxisAngle(axis, th * a))
		+ s.Position:Lerp(g.Position, a)
end
local EULER_SPEC: { [string]: { number } } = {
	XYZ = { 6, 1, 2, 9, -1, 12, 5, -1, 4, 11, 1, 8, 1 },
	YXZ = { 9, -1, 1, 6, 1, 12, 7, 1, 8, 10, -1, 4, 2 },
	XZY = { 5, -1, 3, 11, 1, 8, 6, 1, 4, 9, -1, 12, 1 },
	YZX = { 7, 1, 3, 9, -1, 8, 10, -1, 4, 6, 1, 12, 2 },
	ZXY = { 11, 1, 1, 10, -1, 12, 5, -1, 8, 7, 1, 4, 3 },
	ZYX = { 10, -1, 2, 11, 1, 12, 7, 1, 4, 5, -1, 8, 3 },
}
function CFrame.ToEulerAngles(self: any, order: any?): (number, number, number)
	local ord = rotOrder(order)
	local sp = EULER_SPEC[ord] or error(`invalid RotationOrder "{ord}"`, 2)
	local s, out = math.clamp(sp[2] * self[sp[1]], -1, 1), { 0, 0, 0 }
	out[sp[3]] = math.asin(s)
	if math.abs(s) < 1 - 1e-12 then
		local v1, v2 = math.atan2(sp[5] * self[sp[4]], self[sp[6]]), math.atan2(sp[8] * self[sp[7]], self[sp[9]])
		if sp[3] == 1 then
			out[2], out[3] = v1, v2
		elseif sp[3] == 2 then
			out[1], out[3] = v1, v2
		else
			out[1], out[2] = v1, v2
		end
	else
		out[sp[13]] = math.atan2(sp[11] * self[sp[10]], self[sp[12]])
	end
	return out[1], out[2], out[3]
end
CFrame.ToEulerAnglesXYZ = function(s: any): (number, number, number) return s:ToEulerAngles("XYZ") end
CFrame.ToEulerAnglesYXZ = function(s: any): (number, number, number) return s:ToEulerAngles("YXZ") end
CFrame.ToOrientation = CFrame.ToEulerAnglesYXZ
CFrame.FuzzyEq = function(s: any, o: any, eps: number?): boolean
	if customTypeof(o) ~= "CFrame" then return false end
	local e = eps or 1e-5
	for i = 1, 12 do
		if not near(s[i], o[i], e) then return false end
	end
	return true
end
function CFrameMeta.__mul(a: any, b: any): any
	if customTypeof(b) == "Vector3" then return xformVec(a, b, true, true) end
	local ax, ay, az, a0, a1, a2, a3, a4, a5, a6, a7, a8 =
		a[1], a[2], a[3], a[4], a[5], a[6], a[7], a[8], a[9], a[10], a[11], a[12]
	local bx, by, bz, b0, b1, b2, b3, b4, b5, b6, b7, b8 =
		b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12]
	return cf({
		ax + a0 * bx + a1 * by + a2 * bz,
		ay + a3 * bx + a4 * by + a5 * bz,
		az + a6 * bx + a7 * by + a8 * bz,
		a0 * b0 + a1 * b3 + a2 * b6,
		a0 * b1 + a1 * b4 + a2 * b7,
		a0 * b2 + a1 * b5 + a2 * b8,
		a3 * b0 + a4 * b3 + a5 * b6,
		a3 * b1 + a4 * b4 + a5 * b7,
		a3 * b2 + a4 * b5 + a5 * b8,
		a6 * b0 + a7 * b3 + a8 * b6,
		a6 * b1 + a7 * b4 + a8 * b7,
		a6 * b2 + a7 * b5 + a8 * b8,
	})
end
local function shiftCF(a: any, s: number, b: any): any
	local out = table.clone(a)
	out[1], out[2], out[3] = a[1] + s * b.X, a[2] + s * b.Y, a[3] + s * b.Z
	return cf(out)
end
CFrameMeta.__add = function(a: any, b: any): any return shiftCF(a, 1, b) end
CFrameMeta.__sub = function(a: any, b: any): any return shiftCF(a, -1, b) end
CFrameMeta.__eq = function(a: any, b: any): boolean
	if customTypeof(a) ~= "CFrame" or customTypeof(b) ~= "CFrame" then return false end
	for i = 1, 12 do
		if a[i] ~= b[i] then return false end
	end
	return true
end
CFrameMeta.__tostring = function(s: any): string return table.concat(s, ", ") end
CFrame.identity = CFrame.new()
Datatypes.CFrame = table.freeze(CFrame)

defSimple(
	"Rect",
	{ "Min", "Max" },
	function(s) return `{s.Min.X}, {s.Min.Y}, {s.Max.X}, {s.Max.Y}` end,
	function(a: any?, b: any?, c: number?, d: number?)
		local pair = customTypeof(a) == "Vector2" and customTypeof(b) == "Vector2"
		local mn, mx = if pair then a else Vector2.new(a or 0, b or 0), if pair then b else Vector2.new(c or 0, d or 0)
		return { Min = mn, Max = mx, Width = mx.X - mn.X, Height = mx.Y - mn.Y }
	end
)
defSimple("NumberRange", { "Min", "Max" }, function(s) return `{s.Min} {s.Max}` end, function(min: number, max: number?)
	local hi = if max == nil then min else max
	if type(min) ~= "number" or type(hi) ~= "number" or min ~= min or hi ~= hi or hi < min then
		error("NumberRange: invalid range", 3)
	end
	return { Min = min, Max = hi }
end)
local ColorSequenceKeypoint = defSimple(
	"ColorSequenceKeypoint",
	{ "Time", "Value" },
	function(s) return `{s.Time} {s.Value.R} {s.Value.G} {s.Value.B} 0` end,
	function(t: number, v: any)
		if type(t) ~= "number" or t ~= t or customTypeof(v) ~= "Color3" then
			error("ColorSequenceKeypoint.new expects (number, Color3)", 3)
		end
		return { Time = t, Value = v }
	end
)
local NumberSequenceKeypoint = defSimple(
	"NumberSequenceKeypoint",
	{ "Time", "Value", "Envelope" },
	function(s) return `{s.Time} {s.Value} {s.Envelope}` end,
	function(t: number, v: number, env: number?)
		if type(t) ~= "number" or t ~= t or type(v) ~= "number" or v ~= v then
			error("NumberSequenceKeypoint.new expects (number, number, number?)", 3)
		end
		if env ~= nil and (type(env) ~= "number" or env ~= env or env < 0) then
			error("NumberSequenceKeypoint: envelope must be non-negative", 3)
		end
		return { Time = t, Value = v, Envelope = env or 0 }
	end
)
local function makeSequence(tn: string, kpType: string, makeKp: (number, any) -> any, singleType: string): any
	local mt = {
		__type = tn,
		__eq = function(a: any, b: any): boolean
			if customTypeof(a) ~= tn or customTypeof(b) ~= tn or #a.Keypoints ~= #b.Keypoints then return false end
			for i = 1, #a.Keypoints do
				if a.Keypoints[i] ~= b.Keypoints[i] then return false end
			end
			return true
		end,
		__tostring = function(s: any): string
			local parts = table.create(#s.Keypoints)
			for i, kp in s.Keypoints do
				parts[i] = tostring(kp)
			end
			return table.concat(parts, " ")
		end,
	}
	return table.freeze({
		new = function(a: any, b: any?): any
			local kps: { any }
			if type(a) == "table" and customTypeof(a) ~= singleType then
				local n, prev = #a, -math.huge
				if n < 2 then error(`{tn}.new requires at least 2 keypoints`, 2) end
				kps = table.create(n)
				for i = 1, n do
					local kp: any = a[i]
					if customTypeof(kp) ~= kpType then error(`{tn}.new expected {kpType} at index {i}`, 2) end
					if kp.Time ~= kp.Time or kp.Time < prev then
						error(`{tn}.new keypoints must be ordered by ascending Time`, 2)
					end
					prev, kps[i] = kp.Time, kp
				end
				if not (math.abs((kps[1] :: any).Time) <= 1e-6) then
					error(`{tn}.new first keypoint must have Time == 0`, 2)
				end
				if not (math.abs((kps[n] :: any).Time - 1) <= 1e-6) then
					error(`{tn}.new last keypoint must have Time == 1`, 2)
				end
			else
				kps = { makeKp(0, a), makeKp(1, if b ~= nil then b else a) }
			end
			return freezeWith({ Keypoints = table.freeze(kps) }, mt)
		end,
	})
end
Datatypes.ColorSequence = makeSequence("ColorSequence", "ColorSequenceKeypoint", ColorSequenceKeypoint.new, "Color3")
Datatypes.NumberSequence =
	makeSequence("NumberSequence", "NumberSequenceKeypoint", NumberSequenceKeypoint.new, "number")

local EnumItemMeta = {
	__type = "EnumItem",
	__tostring = function(s: any): string return `Enum.{s._typeName}.{s.Name}` end,
	__index = { IsA = function(s: any, n: string): boolean return n == "EnumItem" or n == s._typeName end },
}
type CanonEnum = { proxy: any, byN: { [string]: any }, byV: { [number]: any }, list: { any }, maxV: number }
local canonEnums: { [string]: CanonEnum } = {}
local canonOwner: { [any]: any } = setmetatable({}, { __mode = "k" }) :: any
local function enumEq(a: any, b: any): boolean return rawequal(canonOwner[a] or a, canonOwner[b] or b) end
local function roEnum(_: any, k: any) error(`{tostring(k)} cannot be assigned to`, 2) end

local function buildEnumProxy(
	tn: string,
	strict: boolean,
	canon: CanonEnum?,
	byN: { [string]: any },
	byV: { [number]: any },
	list: { any },
	nextVal: number
): any
	local proxy: any = {}
	if not strict and canon ~= nil then canonOwner[proxy] = canon.proxy end
	local function lookup(k: any): any
		if type(k) ~= "string" then return nil end
		local base = if canon ~= nil then canon.byN else byN
		local it = base[k]
		if it == nil and (canon ~= nil or strict) then
			local al = Generated.enumItem(tn, k)
			if al ~= nil then it = base[al.Name] end
		end
		return if it ~= nil or strict then it else byN[k]
	end
	local function getItems(): { any }
		if canon == nil or strict then return table.clone(list) end
		local out = table.clone(canon.list)
		for _, it in list do
			table.insert(out, it)
		end
		return out
	end
	local function fromName(a: any, b: any?): any return lookup(if type(a) == "table" then b else a) end
	local function fromVal(a: any, b: any?): any
		local v = if type(a) == "table" then b else a
		return if type(v) == "number" then ((if canon ~= nil then canon.byV[v] else nil) or byV[v]) else nil
	end
	setmetatable(proxy, {
		__type = "Enum",
		__eq = enumEq,
		__tostring = function(): string return tn end,
		__newindex = roEnum,
		__index = function(_: any, k: any): any
			if k == "GetEnumItems" then return getItems end
			if k == "FromName" then return fromName end
			if k == "FromValue" then return fromVal end
			local it = lookup(k)
			if it ~= nil then return it end
			if strict then error(`{tostring(k)} is not a valid member of "Enum.{tn}"`, 2) end
			if type(k) ~= "string" then return nil end
			local val = nextVal
			nextVal += 1
			it = freezeWith(
				{ Name = k, Value = val, EnumType = if canon ~= nil then canon.proxy else proxy, _typeName = tn },
				EnumItemMeta
			)
			byN[k], byV[val] = it, it
			table.insert(list, it)
			return it
		end,
	})
	return if strict then table.freeze(proxy :: any) else proxy
end
local function getCanonEnum(tn: string): CanonEnum?
	if canonEnums[tn] ~= nil then return canonEnums[tn] end
	local gen = Generated.enum(tn)
	if gen == nil then return nil end
	local byN: { [string]: any }, byV: { [number]: any }, list: { any }, maxV = {}, {}, {}, -1
	local proxy = buildEnumProxy(tn, true, nil, byN, byV, list, 0)
	for _, e in gen do
		local it = freezeWith({ Name = e.Name, Value = e.Value, EnumType = proxy, _typeName = tn }, EnumItemMeta)
		byN[e.Name], byV[e.Value] = it, byV[e.Value] or it
		if e.Value > maxV then maxV = e.Value end
		table.insert(list, it)
	end
	local rec: CanonEnum = { proxy = proxy, byN = byN, byV = byV, list = list, maxV = maxV }
	canonEnums[tn] = rec
	return rec
end
local function makeEnumRoot(strict: boolean): any
	local locals: { [string]: any } = {}
	local function getEnum(tn: string): any
		if strict then return (getCanonEnum(tn) or error(`{tn} is not a valid member of "Enums"`, 3)).proxy end
		if locals[tn] ~= nil then return locals[tn] end
		local canon = getCanonEnum(tn)
		local p = buildEnumProxy(tn, false, canon, {}, {}, {}, if canon ~= nil then canon.maxV + 1 else 0)
		locals[tn] = p
		return p
	end
	local function getEnums(): { any }
		local names = Generated.enumNames()
		if not strict then
			local seen: { [string]: boolean } = {}
			for _, n in names do
				seen[n] = true
			end
			for n in locals do
				if not seen[n] then table.insert(names, n) end
			end
		end
		local out = table.create(#names)
		for i, n in names do
			out[i] = getEnum(n)
		end
		return out
	end
	return freezeWith({}, {
		__type = "Enums",
		__tostring = function(): string return "Enums" end,
		__newindex = roEnum,
		__index = function(_: any, k: any): any
			if k == "GetEnums" then return getEnums end
			if type(k) ~= "string" then
				if strict then error(`{tostring(k)} is not a valid member of "Enums"`, 2) end
				return nil
			end
			return getEnum(k)
		end,
	})
end
local StrictEnum = makeEnumRoot(true)
Datatypes.newEnumRoot = function(s: boolean?): any return if s == false then makeEnumRoot(false) else StrictEnum end
Datatypes.Enum, Datatypes.StrictEnum, Datatypes.makeEnum = StrictEnum, StrictEnum, Datatypes.newEnumRoot

defSimple(
	"FloatCurveKey",
	{ "Time", "Value", "Interpolation" },
	function(s) return `{s.Time} {s.Value} {s.Interpolation.Name}` end,
	function(t: number, v: number, interp: any?)
		return {
			Time = t,
			Value = v,
			Interpolation = interp or StrictEnum.KeyInterpolationMode.Cubic,
			LeftTangent = 0,
			RightTangent = 0,
		}
	end
)
local Font: any = {}
local FontMeta = makeValueMeta(
	"Font",
	{ "Family", "Weight", "Style" },
	function(s) return `{s.Family}, {s.Weight.Name}, {s.Style.Name}` end,
	Font
)
Font.new = function(fam: string, weight: any?, style: any?): any
	local w, st = weight or StrictEnum.FontWeight.Regular, style or StrictEnum.FontStyle.Normal
	return freezeWith({
		Family = fam,
		Weight = w,
		Style = st,
		Bold = type(w) == "table" and type(w.Value) == "number" and w.Value >= 600,
	}, FontMeta)
end
Font.fromEnum = function(e: any): any
	local n = if type(e) == "table" and e.Name then e.Name else tostring(e)
	return Font.new(`rbxasset://fonts/families/{if n == "Legacy" then "LegacyArial" else n}.json`)
end
Font.fromName = function(n: string, w: any?, s: any?): any return Font.new(`rbxasset://fonts/families/{n}.json`, w, s) end
Font.fromId = function(id: number, w: any?, s: any?): any return Font.new(`rbxassetid://{id}`, w, s) end
Datatypes.Font = table.freeze(Font)

defSimple(
	"TweenInfo",
	{ "Time", "EasingStyle", "EasingDirection", "RepeatCount", "Reverses", "DelayTime" },
	function(s)
		return `{s.Time}, {s.EasingStyle.Name}, {s.EasingDirection.Name}, {s.RepeatCount}, {s.Reverses}, {s.DelayTime}`
	end,
	function(t: number?, st: any?, dir: any?, rep: number?, rev: boolean?, del: number?)
		return {
			Time = t or 1,
			EasingStyle = st or StrictEnum.EasingStyle.Quad,
			EasingDirection = dir or StrictEnum.EasingDirection.Out,
			RepeatCount = rep or 0,
			Reverses = rev == true,
			DelayTime = del or 0,
		}
	end
)

local DateTime: any = {}
local DTMeta = makeValueMeta(
	"DateTime",
	{ "UnixTimestampMillis" },
	function(s) return tostring(s.UnixTimestampMillis) end,
	DateTime
)
local function fromMs(ms: number): any
	local m = math.floor(ms)
	return freezeWith({ UnixTimestamp = math.floor(m / 1000), UnixTimestampMillis = m }, DTMeta)
end
DateTime.fromUnixTimestamp, DateTime.fromUnixTimestampMillis, DateTime.now =
	function(ts: number) return fromMs(ts * 1000) end, fromMs, function() return fromMs(os.time() * 1000) end

local function daysFromCivil(y: number, m: number, d: number): number
	local yr, mo = if m <= 2 then y - 1 else y, if m > 2 then m - 3 else m + 9
	local era = math.floor((if yr >= 0 then yr else yr - 399) / 400)
	local yoe = yr - era * 400
	return era * 146097
		+ yoe * 365
		+ math.floor(yoe / 4)
		- math.floor(yoe / 100)
		+ math.floor((153 * mo + 2) / 5)
		+ d
		- 719469
end
local function civilToSec(y: number?, mo: number?, d: number?, h: number?, mi: number?, s: number?): number
	return daysFromCivil(y or 1970, mo or 1, d or 1) * 86400 + (h or 0) * 3600 + (mi or 0) * 60 + (s or 0)
end
DateTime.fromUniversalTime = function(
	y: number?,
	mo: number?,
	d: number?,
	h: number?,
	mi: number?,
	s: number?,
	ms: number?
): any
	return fromMs(civilToSec(y, mo, d, h, mi, s) * 1000 + (ms or 0))
end
DateTime.fromLocalTime = function(
	y: number?,
	mo: number?,
	d: number?,
	h: number?,
	mi: number?,
	s: number?,
	ms: number?
): any
	local tgt = civilToSec(y, mo, d, h, mi, s)
	local function off(ts: number): number?
		local ok, lt: any = pcall(os.date :: any, "*t", ts)
		return if ok and lt ~= nil then civilToSec(lt.year, lt.month, lt.day, lt.hour, lt.min, lt.sec) - ts else nil
	end
	local o1 = off(tgt)
	return fromMs((tgt - (if o1 ~= nil then (off(tgt - o1) or o1) else 0)) * 1000 + (ms or 0))
end
DateTime.fromIsoDate = function(iso: string): any
	local y, m, d, h, mi, s, frac, tz =
		string.match(iso, "^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)%.?(%d*)(.*)$")
	assert(y and m and d and h and mi and s, `DateTime.fromIsoDate: invalid ISO date "{iso}"`)
	local dt = DateTime.fromUniversalTime(
		tonumber(y),
		tonumber(m),
		tonumber(d),
		tonumber(h),
		tonumber(mi),
		tonumber(s),
		if frac ~= nil and #frac > 0 then math.floor(tonumber(string.sub(frac .. "000", 1, 3)) or 0) else 0
	)
	if tz ~= nil and tz ~= "" and tz ~= "Z" and tz ~= "z" then
		local sign, tzh, tzm = string.match(tz, "^([%+%-])(%d%d):?(%d%d)$")
		if sign ~= nil and tzh ~= nil and tzm ~= nil then
			return fromMs(
				dt.UnixTimestampMillis
					- ((tonumber(tzh) :: number) * 3600 + (tonumber(tzm) :: number) * 60)
						* (if sign == "+" then 1000 else -1000)
			)
		end
	end
	return dt
end
local function decomp(
	ms: number,
	isLocal: boolean
): (number, number, number, number, number, number, number, number, number, number)
	local sec = math.floor(ms / 1000)
	if isLocal then
		local ok, t: any = pcall(os.date :: any, "*t", sec)
		if ok and t ~= nil then
			local ls = civilToSec(t.year, t.month, t.day, t.hour, t.min, t.sec)
			return t.year,
				t.month,
				t.day,
				t.hour,
				t.min,
				t.sec,
				ms - sec * 1000,
				t.yday or (daysFromCivil(t.year, t.month, t.day) - daysFromCivil(t.year, 1, 1) + 1),
				if t.wday ~= nil then (t.wday - 1) % 7 else (math.floor(ls / 86400) + 4) % 7,
				math.round((ls - sec) / 60)
		end
	end
	local days = math.floor(sec / 86400)
	local sod, sh = sec - days * 86400, days + 719468
	local era = math.floor((if sh >= 0 then sh else sh - 146096) / 146097)
	local doe = sh - era * 146097
	local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
	local doy0 = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
	local mp = math.floor((5 * doy0 + 2) / 153)
	local dy, mo = doy0 - math.floor((153 * mp + 2) / 5) + 1, if mp < 10 then mp + 3 else mp - 9
	local yr, hr = yoe + era * 400 + (if mo <= 2 then 1 else 0), math.floor(sod / 3600)
	return yr,
		mo,
		dy,
		hr,
		math.floor((sod - hr * 3600) / 60),
		sod % 60,
		ms - sec * 1000,
		days - daysFromCivil(yr, 1, 1) + 1,
		(days + 4) % 7,
		0
end
DateTime.ToIsoDate = function(s: any): string
	local y, m, d, h, mi, sc = decomp(s.UnixTimestampMillis, false)
	return string.format("%04d-%02d-%02dT%02d:%02d:%02dZ", y, m, d, h, mi, sc)
end
local function timeTbl(ms: number, loc: boolean)
	local y, m, d, h, mi, s, ml = decomp(ms, loc)
	return { Year = y, Month = m, Day = d, Hour = h, Minute = mi, Second = s, Millisecond = ml }
end
DateTime.ToUniversalTime, DateTime.ToLocalTime =
	function(s: any) return timeTbl(s.UnixTimestampMillis, false) end,
	function(s: any) return timeTbl(s.UnixTimestampMillis, true) end

local MONTHS =
	string.split("January,February,March,April,May,June,July,August,September,October,November,December", ",")
local DAYS = string.split("Sunday,Monday,Tuesday,Wednesday,Thursday,Friday,Saturday", ",")
local COMP: { [string]: { [string]: string } } = {}
for k, raw in
	{
		us = "LT=h:mm A|LTS=h:mm:ss A|L=MM/DD/YYYY|l=M/D/YYYY|LL=MMMM D, YYYY|ll=MMM D, YYYY|LLL=MMMM D, YYYY h:mm A|lll=MMM D, YYYY h:mm A|LLLL=dddd, MMMM D, YYYY h:mm A|llll=ddd, MMM D, YYYY h:mm A",
		dmy = "LT=HH:mm|LTS=HH:mm:ss|L=DD/MM/YYYY|l=D/M/YYYY|LL=D MMMM YYYY|ll=D MMM YYYY|LLL=D MMMM YYYY HH:mm|lll=D MMM YYYY HH:mm|LLLL=dddd, D MMMM YYYY HH:mm|llll=ddd, D MMM YYYY HH:mm",
		zh = "LT=HH:mm|LTS=HH:mm:ss|L=YYYY/MM/DD|l=YYYY/M/D|LL=YYYY-MM-DD|ll=YYYY-M-D|LLL=YYYY-MM-DD HH:mm|lll=YYYY-M-D HH:mm|LLLL=dddd YYYY-MM-DD HH:mm|llll=ddd YYYY-M-D HH:mm",
	} :: { [string]: string }
do
	local m: { [string]: string } = {}
	for _, e in string.split(raw, "|") do
		local a, b = string.match(e, "^([^=]+)=(.+)$")
		m[a :: string] = b :: string
	end
	COMP[k] = m
end
local function fmtDT(ms: number, fmt: string?, locale: string?, isLocal: boolean): string
	local loc = string.lower(locale or "en-us")
	local l2 = string.sub(loc, 1, 2)
	local cmap = if l2 == "zh" or l2 == "ja"
		then COMP.zh
		elseif loc == "en-gb" or l2 == "fr" or l2 == "de" then COMP.dmy
		else COMP.us
	local yr, mo, dy, hr, mi, sc, ml, doy, wd0, offMin = decomp(ms, isLocal)
	local h12, mF, dF, oS, aO =
		if hr % 12 == 0 then 12 else hr % 12,
		MONTHS[mo] or tostring(mo),
		DAYS[wd0 + 1] or "",
		if offMin >= 0 then "+" else "-",
		math.abs(offMin)
	local f2 = function(n: number) return string.format("%02d", n) end
	local toks: { [string]: string } = {
		YYYY = string.format("%04d", yr),
		YY = f2(yr % 100),
		MMMM = mF,
		MMM = string.sub(mF, 1, 3),
		MM = f2(mo),
		M = tostring(mo),
		DDDD = string.format("%03d", doy),
		DDD = tostring(doy),
		DD = f2(dy),
		D = tostring(dy),
		dddd = dF,
		ddd = string.sub(dF, 1, 3),
		dd = string.sub(dF, 1, 2),
		d = tostring(wd0),
		HH = f2(hr),
		H = tostring(hr),
		hh = f2(h12),
		h = tostring(h12),
		mm = f2(mi),
		m = tostring(mi),
		ss = f2(sc),
		s = tostring(sc),
		SSS = string.format("%03d", ml),
		SS = f2(ml // 10),
		S = tostring(ml // 100),
		A = if hr >= 12 then "PM" else "AM",
		a = if hr >= 12 then "pm" else "am",
		Z = `{oS}{f2(aO // 60)}:{f2(aO % 60)}`,
		ZZ = `{oS}{f2(aO // 60)}{f2(aO % 60)}`,
		X = tostring(math.floor(ms / 1000)),
		x = tostring(ms),
	}
	local function render(pat: string): string
		local out, i, len = {}, 1, #pat
		while i <= len do
			if string.sub(pat, i, i) == "[" then
				local cl = string.find(pat, "]", i + 1, true)
				if cl ~= nil then
					table.insert(out, string.sub(pat, i + 1, cl - 1))
					i = cl + 1
					continue
				end
			end
			local hit = false
			for w = math.min(4, len - i + 1), 1, -1 do
				local tok = string.sub(pat, i, i + w - 1)
				local comp = cmap[tok] or (if tok == "lt" or tok == "lts" then cmap[string.upper(tok)] else nil)
				if comp ~= nil or toks[tok] ~= nil then
					table.insert(out, if comp ~= nil then render(comp) else toks[tok])
					i += w
					hit = true
					break
				end
			end
			if not hit then
				table.insert(out, string.sub(pat, i, i))
				i += 1
			end
		end
		return table.concat(out)
	end
	return render(fmt or "YYYY-MM-DD HH:mm:ss")
end
DateTime.FormatUniversalTime = function(s: any, f: string?, l: string?): string
	return fmtDT(s.UnixTimestampMillis, f, l, false)
end
DateTime.FormatLocalTime = function(s: any, f: string?, l: string?): string
	return fmtDT(s.UnixTimestampMillis, f, l, true)
end
Datatypes.DateTime = table.freeze(DateTime)
Datatypes.makeDateTime = function(clk: () -> number): any
	return freezeWith({ now = function() return fromMs(clk() * 1000) end }, { __index = DateTime })
end

local RandomLib: any = {}
local RandomMeta = { __index = RandomLib, __type = "Random", __tostring = function() return "Random" end }
local function stepRng(s: any): number
	local x = Rng.xorshift32(s._state)
	s._state = x
	return x
end
RandomLib.new = function(seed: number?): any
	local st = bit32.bxor(math.floor(seed or 1), 0x9E3779B9)
	return setmetatable({ _state = if st == 0 then 0x6D2B79F5 else st }, RandomMeta)
end
RandomLib.NextNumber = function(s: any, mn: number?, mx: number?): number
	local u = stepRng(s) / 4294967296
	return if mn ~= nil and mx ~= nil then mn + u * (mx - mn) else u
end
RandomLib.NextInteger = function(s: any, mn: number, mx: number): number
	if mx < mn then
		mn, mx = mx, mn
	end
	return if mx == mn then mn else mn + (stepRng(s) % ((mx - mn) + 1))
end
RandomLib.NextUnitVector = function(s: any): any
	local th, z = s:NextNumber(0, math.pi * 2), s:NextNumber(-1, 1)
	local r = math.sqrt(math.max(0, 1 - z * z))
	return Vector3.new(r * math.cos(th), r * math.sin(th), z)
end
RandomLib.Shuffle = function(s: any, t: { any })
	for i = #t, 2, -1 do
		local j = s:NextInteger(1, i)
		t[i], t[j] = t[j], t[i]
	end
end
RandomLib.Clone = function(s: any): any return setmetatable({ _state = s._state }, RandomMeta) end
Datatypes.Random = table.freeze(RandomLib)

local Ray: any = {}
local RayMeta = makeValueMeta(
	"Ray",
	{ "Origin", "Direction" },
	function(s) return `\{{s.Origin}\}, \{{s.Direction}\}` end
)
RayMeta.__index = function(s: any, k: string): any
	return if k == "Unit" then Ray.new(s.Origin, s.Direction.Unit) else Ray[k]
end
Ray.new = function(o: any?, d: any?): any
	return freezeWith({ Origin = o or Vector3.zero, Direction = d or Vector3.zero }, RayMeta)
end
Ray.ClosestPoint = function(s: any, p: any): any
	local d = s.Direction
	local l2 = d:Dot(d)
	return if l2 == 0 then s.Origin else s.Origin + d * math.max(0, (p - s.Origin):Dot(d) / l2)
end
Ray.Distance = function(s: any, p: any): number return (p - s:ClosestPoint(p)).Magnitude end
Datatypes.Ray = table.freeze(Ray)

local function paramObject(
	tn: string,
	dflt: () -> { [string]: any },
	arr: { [string]: boolean },
	toStr: ({ [string]: any }) -> string,
	hasAdd: boolean?
): any
	local methods: { [string]: any } = {}
	if hasAdd then
		methods.AddToFilter = function(self: any, insts: any)
			local st: any = rawget(self, "_state")
			local list = table.clone(st.FilterDescendantsInstances)
			if customTypeof(insts) == "Instance" then
				table.insert(list, insts)
			elseif type(insts) == "table" then
				for _, i in insts do
					table.insert(list, i)
				end
			end
			st.FilterDescendantsInstances = list
		end
	end
	local meta = {
		__type = tn,
		__index = function(s: any, k: any): any
			if methods[k] ~= nil then return methods[k] end
			local v = (rawget(s, "_state") :: any)[k]
			if v == nil then error(`{tostring(k)} is not a valid member of {tn}`, 2) end
			return v
		end,
		__newindex = function(s: any, k: any, v: any)
			local st: any = rawget(s, "_state")
			if st[k] == nil then error(`{tostring(k)} is not a valid member of {tn}`, 2) end
			st[k] = if arr[k] then (if v == nil then {} else table.clone(v)) else v
		end,
		__tostring = function(s: any): string return toStr(rawget(s, "_state") :: any) end,
	}
	return table.freeze({
		new = function(init: { [string]: any }?): any
			local self: any = setmetatable({ _state = dflt() }, meta)
			if init ~= nil then
				for k, v in init do
					self[k] = v
				end
			end
			return self
		end,
	})
end
local F_ARR = { FilterDescendantsInstances = true }
local function spatialDefaults(extraK: string, extraV: any)
	local t: { [string]: any } = {
		FilterDescendantsInstances = {},
		FilterType = StrictEnum.RaycastFilterType.Exclude,
		CollisionGroup = "Default",
		RespectCanCollide = false,
		BruteForceAllSlow = false,
	}
	t[extraK] = extraV
	return t
end
Datatypes.RaycastParams = paramObject(
	"RaycastParams",
	function() return spatialDefaults("IgnoreWater", false) end,
	F_ARR,
	function(s)
		return `RaycastParams\{FilterType = {s.FilterType}, #FilterDescendantsInstances = {#s.FilterDescendantsInstances}\}`
	end,
	true
)
Datatypes.OverlapParams = paramObject(
	"OverlapParams",
	function() return spatialDefaults("MaxParts", 0) end,
	F_ARR,
	function(s)
		return `OverlapParams\{FilterType = {s.FilterType}, #FilterDescendantsInstances = {#s.FilterDescendantsInstances}\}`
	end,
	true
)
Datatypes.CatalogSearchParams = paramObject(
	"CatalogSearchParams",
	function()
		return {
			SearchKeyword = "",
			MinPrice = 0,
			MaxPrice = 2147483647,
			SortType = StrictEnum.CatalogSortType.Relevance,
			SortAggregation = StrictEnum.CatalogSortAggregation.AllTime,
			CategoryFilter = StrictEnum.CatalogCategoryFilter.None,
			SalesTypeFilter = StrictEnum.SalesTypeFilter.All,
			BundleTypes = {},
			AssetTypes = {},
			IncludeOffSale = false,
			CreatorName = "",
			CreatorType = StrictEnum.CreatorTypeFilter.All,
			CreatorId = 0,
			Limit = 30,
		}
	end,
	{ BundleTypes = true, AssetTypes = true },
	function(s) return `CatalogSearchParams\{SearchKeyword = "{s.SearchKeyword}", Limit = {s.Limit}\}` end,
	false
)

local RayResMeta = makeValueMeta(
	"RaycastResult",
	{ "Instance", "Position", "Normal", "Distance", "Material" },
	function(s)
		return `RaycastResult\{{if s.Instance ~= nil then tostring(s.Instance) else "nil"} @ {s.Position}; {s.Normal}; {s.Material}\}`
	end
)
Datatypes.newRaycastResult = function(i: any, p: any, n: any, d: number?, m: any?): any
	return freezeWith(
		{ Instance = i, Position = p, Normal = n, Distance = d or 0, Material = m or StrictEnum.Material.Plastic },
		RayResMeta
	)
end

local MAT_PHYS: { [string]: { number } } = {}
for _, row in
	string.split(
		"Plastic:0.7,0.3,0.5;SmoothPlastic:0.7,0.2,0.5;Neon:0.7,0.3,0.2;Wood:0.35,0.48,0.2;WoodPlanks:0.35,0.48,0.2;Marble:2.563,0.2,0.17;Basalt:2.691,0.7,0.15;Slate:2.691,0.4,0.2;CrackedLava:2.691,0.65,0.15;Concrete:2.403,0.7,0.2;Limestone:2.691,0.5,0.15;Granite:2.691,0.4,0.2;Pavement:2.691,0.5,0.17;Brick:1.92,0.8,0.15;Pebble:2.403,0.4,0.17;Cobblestone:2.691,0.5,0.17;Rock:2.691,0.5,0.17;Sandstone:2.691,0.5,0.15;CorrodedMetal:7.85,0.7,0.2;DiamondPlate:7.85,0.35,0.25;Foil:2.7,0.4,0.25;Metal:7.85,0.4,0.25;Grass:0.9,0.4,0.1;LeafyGrass:0.9,0.4,0.1;Sand:1.6,0.5,0.05;Fabric:0.7,0.35,0.05;Snow:0.9,0.3,0.03;Mud:0.9,0.3,0.07;Ground:0.9,0.45,0.1;Asphalt:2.36,0.8,0.2;Salt:2.16,0.5,0.05;Ice:0.919,0.02,0.15;Glacier:0.919,0.05,0.15;Glass:2.4,0.25,0.2;ForceField:2.4,0.25,0.2;Air:0.01,0.01,0.01;Water:1,0.3,0.01",
		";"
	)
do
	local n, vs = string.match(row, "^([^:]+):(.+)$")
	local p = string.split(vs :: string, ",")
	MAT_PHYS[n :: string] = { tonumber(p[1]) :: number, tonumber(p[2]) :: number, tonumber(p[3]) :: number }
end
defSimple(
	"PhysicalProperties",
	{ "Density", "Friction", "Elasticity", "FrictionWeight", "ElasticityWeight" },
	function(s) return `{s.Density}, {s.Friction}, {s.Elasticity}, {s.FrictionWeight}, {s.ElasticityWeight}` end,
	function(density: any, fr: number?, el: number?, fw: number?, ew: number?)
		local mn = enumItemName(density)
		local d, f, e, fwt, ewt
		if mn ~= nil then
			local r = MAT_PHYS[mn] or MAT_PHYS.Plastic
			d, f, e, fwt, ewt = r[1], r[2], r[3], 1, 1
		else
			if type(density) ~= "number" or type(fr) ~= "number" or type(el) ~= "number" then
				error("PhysicalProperties.new expects a Material or (density, friction, elasticity)", 3)
			end
			d, f, e, fwt, ewt = density, fr, el, fw or 1, ew or 1
		end
		return {
			Density = math.max(d, 0.01),
			Friction = math.clamp(f, 0, 2),
			Elasticity = math.clamp(e, 0, 1),
			FrictionWeight = math.clamp(fwt, 0, 100),
			ElasticityWeight = math.clamp(ewt, 0, 100),
		}
	end
)

local Region3: any = {}
local R3Meta = makeValueMeta(
	"Region3",
	{ "_min", "_max" },
	function(s) return `{s.CFrame}; {s.Size}` end,
	Region3,
	true
)
local function makeR3(mn: any, mx: any): any
	local lo, hi = mn:Min(mx), mn:Max(mx)
	return freezeWith({ CFrame = CFrame.new((lo + hi) / 2), Size = hi - lo, _min = lo, _max = hi }, R3Meta)
end
Region3.new = function(mn: any?, mx: any?): any return makeR3(mn or Vector3.zero, mx or Vector3.zero) end
Region3.ExpandToGrid = function(s: any, res: number): any
	if type(res) ~= "number" or res ~= res or res <= 0 or res == math.huge then
		error("Region3:ExpandToGrid: resolution must be a positive finite number", 2)
	end
	local function snap(v: any, fn: (number) -> number): any
		return Vector3.new(fn(v.X / res) * res, fn(v.Y / res) * res, fn(v.Z / res) * res)
	end
	return makeR3(snap(s._min, math.floor), snap(s._max, math.ceil))
end
Datatypes.Region3 = table.freeze(Region3)
defSimple(
	"Region3int16",
	{ "Min", "Max" },
	function(s) return `{s.Min}; {s.Max}` end,
	function(mn: any?, mx: any?) return { Min = mn or Vector3int16.new(0, 0, 0), Max = mx or Vector3int16.new(0, 0, 0) } end,
	true
)

local NORMAL_AXIS: { [string]: string } = { Right = "X", Left = "X", Top = "Y", Bottom = "Y", Back = "Z", Front = "Z" }
local FACE_ORDER = { "Right", "Top", "Back", "Left", "Bottom", "Front" }
local function joinFlags(s: any, ks: { string }): string
	local p = {}
	for _, k in ks do
		if s[k] then table.insert(p, k) end
	end
	return table.concat(p, ", ")
end
defSimple("Axes", { "X", "Y", "Z" }, function(s) return joinFlags(s, { "X", "Y", "Z" }) end, function(...: any)
	local set = { X = false, Y = false, Z = false }
	for i = 1, select("#", ...) do
		local it = select(i, ...)
		local n = enumItemName(it)
		if n ~= nil and it.EnumType == StrictEnum.Axis then
			set[n] = true
		elseif n ~= nil and NORMAL_AXIS[n] ~= nil and it.EnumType == StrictEnum.NormalId then
			set[NORMAL_AXIS[n]] = true
		else
			error(`Axes.new expects Enum.Axis or Enum.NormalId items, got {tostring(it)}`, 3)
		end
	end
	local f: { [string]: boolean } = { X = set.X, Y = set.Y, Z = set.Z }
	for face, ax in NORMAL_AXIS do
		f[face] = set[ax]
	end
	return f
end, true)
defSimple("Faces", FACE_ORDER, function(s) return joinFlags(s, FACE_ORDER) end, function(...: any)
	local f: { [string]: boolean } =
		{ Right = false, Top = false, Back = false, Left = false, Bottom = false, Front = false }
	for i = 1, select("#", ...) do
		local it = select(i, ...)
		local n = enumItemName(it)
		if n == nil or NORMAL_AXIS[n] == nil or it.EnumType ~= StrictEnum.NormalId then
			error(`Faces.new expects Enum.NormalId items, got {tostring(it)}`, 3)
		end
		f[n] = true
	end
	return f
end, true)
defSimple(
	"PathWaypoint",
	{ "Position", "Action", "Label" },
	function(s) return `\{{s.Position}\}, {s.Action}, {s.Label}` end,
	function(pos: any?, act: any?, lbl: string?)
		return { Position = pos or Vector3.zero, Action = act or StrictEnum.PathWaypointAction.Walk, Label = lbl or "" }
	end,
	true
)

local installedEnvs: { [any]: boolean } = setmetatable({}, { __mode = "k" }) :: any
local function populateEnv(env: { [string]: any }, includeType: boolean)
	if table.isfrozen(env) then return end
	for _, n in DATATYPE_GLOBALS do
		if rawget(env, n) == nil then rawset(env, n, Datatypes[n]) end
	end
	rawset(env, "typeof", customTypeof)
	if includeType then rawset(env, "type", customType) end
	local u = rawget(env, "utf8")
	if nativeType(u) ~= "table" or u.graphemes == nil then rawset(env, "utf8", customUtf8) end
end
function Datatypes.installCallerGlobals()
	if getfenv == nil then return end
	local gf = getfenv :: any
	local function one(env: any)
		if nativeType(env) == "table" and not table.isfrozen(env) and not installedEnvs[env] then
			populateEnv(env, false)
			installedEnvs[env] = true
		end
	end
	one(gf(0))
	for level = 2, 10 do
		local ok, ce = pcall(gf, level)
		if not ok then break end
		one(ce)
	end
end
function Datatypes.installGlobals(target: { [string]: any }?): { [string]: any }
	if target == nil then
		mutantSlot.robloxGlobals = true
		Datatypes.installCallerGlobals()
		return if getfenv ~= nil then (getfenv :: any)(0) else nil :: any
	end
	if nativeType(target) ~= "table" or table.isfrozen(target) then return target end
	populateEnv(target, true)
	return target
end

return table.freeze(Datatypes) :: any

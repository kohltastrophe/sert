--!strict
-- Modern Roblox Audio API doubles (`Wire`, `AudioPlayer`, `AudioEmitter`, `AudioListener`, `AudioFader`, `AudioAnalyzer`).

local Audio = {}
local IN_OUT: { [string]: { { string } } } = {}
local PINS_O: { { string } }, PINS_I: { { string } }, PINS_IO: { { string } } =
	{ {}, { "Output" } }, { { "Input" }, {} }, { { "Input" }, { "Output" } }
for _, g in
	{
		{ PINS_O :: any, "AudioPlayer,AudioListener,AudioDeviceInput,AudioTextToSpeech,AudioWindSynthesizer" },
		{ PINS_I :: any, "AudioEmitter,AudioDeviceOutput,AudioRecorder,AudioSpeechToText" },
		{
			PINS_IO :: any,
			"AudioFader,AudioAnalyzer,AudioChorus,AudioCompressor,AudioDistortion,AudioEcho,AudioEqualizer,AudioFilter,AudioFlanger,AudioGate,AudioLimiter,AudioPitchShifter,AudioReverb,AudioTremolo,AudioChannelMixer,AudioChannelSplitter",
		},
	}
do
	for _, cls in string.split(g[2] :: string, ",") do
		IN_OUT[cls] = g[1] :: any
	end
end
local NODE_CLASSES: { [string]: boolean } = {}
for cls in IN_OUT do
	NODE_CLASSES[cls] = true
end
Audio.NODE_CLASSES = table.freeze(NODE_CLASSES)
function Audio.isAudioNode(cls: string): boolean return NODE_CLASSES[cls] == true end

type WireLink = { src: any, srcPin: string, dst: any, dstPin: string }
local weakK = { __mode = "k" }
local WIRE_LINKS: { [any]: WireLink } = setmetatable({}, weakK) :: any
local NODE_PIN_WIRES: { [any]: { [string]: { any } } } = setmetatable({}, weakK) :: any
local NODE_ALL_WIRES: { [any]: { any } } = setmetatable({}, weakK) :: any
local ACTIVE_PLAYERS: { [any]: { any } } = setmetatable({}, weakK) :: any
local NODE_CURVES: { [any]: { [string]: { [number]: number } } } = setmetatable({}, weakK) :: any

local setPropHook: ((any, string, any) -> ())? = nil
local getSignalHook: ((any, string) -> any)? = nil
function Audio.configure(setProp: (any, string, any) -> (), getSignal: (any, string) -> any)
	setPropHook, getSignalHook = setProp, getSignal
end

local function writeProp(inst: any, key: string, value: any)
	if setPropHook ~= nil then
		setPropHook(inst, key, value)
	else
		inst._props[key] = value
	end
end
local function fireEvent(node: any, name: string, ...: any)
	if node == nil or rawget(node, "_destroyed") == true then return end
	if getSignalHook ~= nil then
		getSignalHook(node, name):Fire(...)
	elseif node[name] ~= nil then
		node[name]:Fire(...)
	end
end
local function ensureTbl(map: { [any]: any }, k: any): any
	local t = map[k]
	if t == nil then
		t = {}
		map[k] = t
	end
	return t
end
local function listAdd(list: { any }, item: any)
	if table.find(list, item) == nil then table.insert(list, item) end
end
local function listRemove(list: { any }?, item: any)
	local idx = if list ~= nil then table.find(list, item) else nil
	if idx ~= nil then table.remove(list :: { any }, idx) end
end
local function attachWire(node: any, pin: string, wire: any)
	listAdd(ensureTbl(ensureTbl(NODE_PIN_WIRES, node), pin), wire)
	listAdd(ensureTbl(NODE_ALL_WIRES, node), wire)
end
local function detachWire(node: any, pin: string, wire: any)
	local byPin = NODE_PIN_WIRES[node]
	if byPin ~= nil then listRemove(byPin[pin], wire) end
	listRemove(NODE_ALL_WIRES[node], wire)
end

local function validConn(wire: any): (boolean, any?, string?, any?, string?)
	if rawget(wire, "_destroyed") == true then return false, nil, nil, nil, nil end
	local p = wire._props
	local src, dst, sn, dn = p.SourceInstance, p.TargetInstance, p.SourceName, p.TargetName
	if
		type(src) ~= "table"
		or type(dst) ~= "table"
		or src == dst
		or rawget(src, "_isInstance") ~= true
		or rawget(dst, "_isInstance") ~= true
		or rawget(src, "_destroyed") == true
		or rawget(dst, "_destroyed") == true
	then
		return false, nil, nil, nil, nil
	end
	local sp, dp = IN_OUT[src._props.ClassName], IN_OUT[dst._props.ClassName]
	if sp == nil or dp == nil or type(sn) ~= "string" or type(dn) ~= "string" then return false, nil, nil, nil, nil end
	if table.find(sp[2], sn) == nil or table.find(dp[1], dn) == nil then return false, nil, nil, nil, nil end
	return true, src, sn, dst, dn
end

function Audio.syncWire(wire: any)
	if wire == nil or wire._props.ClassName ~= "Wire" then return end
	local prev, ok, src, sn, dst, dn = WIRE_LINKS[wire], validConn(wire)
	if prev ~= nil then
		if ok and prev.src == src and prev.srcPin == sn and prev.dst == dst and prev.dstPin == dn then return end
		detachWire(prev.src, prev.srcPin, wire)
		detachWire(prev.dst, prev.dstPin, wire)
		WIRE_LINKS[wire] = nil
		writeProp(wire, "Connected", false)
		fireEvent(prev.src, "WiringChanged", false, prev.srcPin, wire, prev.dst)
		fireEvent(prev.dst, "WiringChanged", false, prev.dstPin, wire, prev.src)
		ok, src, sn, dst, dn = validConn(wire)
	end
	if ok and src ~= nil and dst ~= nil and sn ~= nil and dn ~= nil then
		attachWire(src, sn, wire)
		attachWire(dst, dn, wire)
		WIRE_LINKS[wire] = { src = src, srcPin = sn, dst = dst, dstPin = dn }
		writeProp(wire, "Connected", true)
		fireEvent(src, "WiringChanged", true, sn, wire, dst)
		fireEvent(dst, "WiringChanged", true, dn, wire, src)
	elseif wire._props.Connected ~= false then
		writeProp(wire, "Connected", false)
	end
end

local function setActive(ap: any, active: boolean)
	local env = rawget(ap, "_env")
	if env == nil then return end
	if active then
		listAdd(ensureTbl(ACTIVE_PLAYERS, env), ap)
	else
		listRemove(ACTIVE_PLAYERS[env], ap)
	end
end

function Audio.onInstanceDestroy(inst: any)
	if inst == nil or type(inst._props) ~= "table" then return end
	local cls = inst._props.ClassName
	if cls == "Wire" then
		Audio.syncWire(inst)
		return
	end
	if cls == "AudioPlayer" then setActive(inst, false) end
	local wires = NODE_ALL_WIRES[inst]
	if wires ~= nil then
		for _, w in table.clone(wires) do
			Audio.syncWire(w)
		end
		NODE_ALL_WIRES[inst], NODE_PIN_WIRES[inst] = nil, nil
	end
end

local function computeAmp(node: any, active: { [any]: boolean }): number
	if node == nil or rawget(node, "_destroyed") == true or active[node] then return 0 end
	local cls = node._props.ClassName
	if cls == "AudioPlayer" then
		return if node._props.IsPlaying == true then math.max(node._props.Volume or 1, 0) else 0
	end
	local byPin = NODE_PIN_WIRES[node]
	if byPin == nil then return 0 end
	active[node] = true
	local sum = 0
	for _, pin in IN_OUT[cls][1] do
		local ws = byPin[pin]
		if ws ~= nil then
			for _, w in ws do
				if w._props.SourceInstance ~= nil then
					sum += computeAmp(w._props.SourceInstance, active)
				end
			end
		end
	end
	active[node] = nil
	return if cls == "AudioFader" and node._props.Bypass ~= true
		then sum * math.max(node._props.Volume or 1, 0)
		else sum
end

local function effRange(ap: any): (number, number)
	local pb, tl = ap._props.PlaybackRegion, ap._props.TimeLength
	local len = if type(tl) == "number" and tl > 0 then tl else 1
	return if pb ~= nil then math.max(pb.Min, 0) else 0,
		if pb ~= nil then math.max(if pb.Max < 60000 then pb.Max else len, 0) else len
end

function Audio.advanceAll(env: any, dt: number)
	local list = if dt > 0 and env ~= nil then ACTIVE_PLAYERS[env] else nil
	if list == nil or #list == 0 then return end
	for _, ap in table.clone(list) do
		if rawget(ap, "_destroyed") == true or ap._props.IsPlaying ~= true then
			setActive(ap, false)
			continue
		end
		local speed = ap._props.PlaybackSpeed
		if type(speed) ~= "number" or speed <= 0 then continue end
		local sPos, ePos = effRange(ap)
		if ePos <= sPos then
			writeProp(ap, "IsPlaying", false)
			setActive(ap, false)
			fireEvent(ap, "Ended")
			continue
		end
		local pos = (ap._props.TimePosition or 0) + dt * speed
		if ap._props.Looping == true then
			local lr = ap._props.LoopRegion
			local hasLr = lr ~= nil and lr.Max < 60000
			local ls = if hasLr then math.max(lr.Min, 0) else sPos
			local le = if hasLr then math.max(lr.Max, ls) else ePos
			local span = le - ls
			if span <= 0 then
				writeProp(ap, "TimePosition", ls)
				fireEvent(ap, "Looped")
			elseif pos >= le then
				while pos >= le do
					pos -= span
					writeProp(ap, "TimePosition", pos)
					fireEvent(ap, "Looped")
					if rawget(ap, "_destroyed") == true or ap._props.IsPlaying ~= true then break end
				end
			else
				writeProp(ap, "TimePosition", pos)
			end
		elseif pos >= ePos then
			writeProp(ap, "TimePosition", ePos)
			writeProp(ap, "IsPlaying", false)
			setActive(ap, false)
			fireEvent(ap, "Ended")
		else
			writeProp(ap, "TimePosition", pos)
		end
	end
end

function Audio.hasPlaying(env: any): boolean
	local list = if env ~= nil then ACTIVE_PLAYERS[env] else nil
	if list == nil then return false end
	for _, ap in list do
		if rawget(ap, "_destroyed") ~= true and ap._props.IsPlaying == true then return true end
	end
	return false
end

local SharedNodeMethods: { [string]: (...any) -> ...any } = {
	GetConnectedWires = function(self: any, pin: string): { any }
		assert(type(pin) == "string", "GetConnectedWires: pin must be a string")
		local bp = NODE_PIN_WIRES[self]
		return if bp ~= nil and bp[pin] ~= nil then table.clone(bp[pin]) else {}
	end,
	GetInputPins = function(self: any): { string }
		local s = IN_OUT[self._props.ClassName]
		return if s ~= nil then table.clone(s[1]) else {}
	end,
	GetOutputPins = function(self: any): { string }
		local s = IN_OUT[self._props.ClassName]
		return if s ~= nil then table.clone(s[2]) else {}
	end,
}
local function withBase(base: { [string]: (...any) -> ...any }, extra: { [string]: (...any) -> ...any })
	local out = table.clone(base)
	for k, v in extra do
		out[k] = v
	end
	return out
end

local function nodePos(node: any): any?
	local pt = node._props.PositionType
	local inst: any = (
		if pt ~= nil and pt.Name == "Parent" then rawget(node, "_parent") else node._props.PositionInstance
	) or rawget(node, "_parent")
	if inst == nil then return nil end
	if inst:IsA("BasePart") then return inst.Position end
	if inst:IsA("Attachment") then return inst.WorldPosition end
	return if inst:IsA("Camera") then inst.CFrame.Position else nil
end
local function audibility(em: any, li: any): number
	if em == nil or li == nil or em._props.AudioInteractionGroup ~= li._props.AudioInteractionGroup then return 0 end
	local pe, pl = nodePos(em), nodePos(li)
	if pe == nil or pl == nil then return 1 end
	local dist, b = (pe - pl).Magnitude, em._props.DistanceAttenuationBounds
	local mn, mx = if b ~= nil then b.Min else 4, if b ~= nil then b.Max else 10000
	return if dist <= mn then 1 elseif dist >= mx then 0 else math.clamp(1 - (dist - mn) / math.max(mx - mn, 1e-6), 0, 1)
end
local function getInteracting(self: any, cls: string, isEm: boolean): { any }
	local env = rawget(self, "_env")
	if env == nil or env.game == nil then return {} end
	local out = {}
	for _, inst in env.game:GetDescendants() do
		if inst._props.ClassName == cls and (if isEm then audibility(self, inst) else audibility(inst, self)) > 0 then
			table.insert(out, inst)
		end
	end
	return out
end
local function curveGet(k: string)
	return function(self: any)
		local c = NODE_CURVES[self]
		return if c ~= nil and c[k] ~= nil then table.clone(c[k]) else {}
	end
end
local function curveSet(k: string)
	return function(self: any, curve: { [number]: number }) ensureTbl(NODE_CURVES, self)[k] = table.clone(curve) end
end
local SpatialBase = withBase(SharedNodeMethods, {
	GetDistanceAttenuation = curveGet("dist"),
	SetDistanceAttenuation = curveSet("dist"),
	GetAngleAttenuation = curveGet("angle"),
	SetAngleAttenuation = curveSet("angle"),
})

Audio.SharedNodeMethods = SharedNodeMethods
Audio.AudioPlayerMethods = withBase(SharedNodeMethods, {
	Play = function(self: any, atTime: number?): number
		local s, e = effRange(self)
		if atTime ~= nil then
			writeProp(self, "TimePosition", math.max(atTime, 0))
		elseif (self._props.TimePosition or 0) >= e then
			writeProp(self, "TimePosition", s)
		end
		writeProp(self, "IsPlaying", true)
		setActive(self, true)
		return 1
	end,
	Stop = function(self: any): number
		writeProp(self, "IsPlaying", false)
		setActive(self, false)
		return 1
	end,
	Cancel = function(): boolean return false end,
	GetWaveformAsync = function(_: any, _: any, n: number): { number }
		return table.create(math.max(math.floor(n or 0), 0), 0)
	end,
})
Audio.AudioAnalyzerMethods = withBase(SharedNodeMethods, {
	GetSpectrum = function(self: any): { number }
		if self._props.SpectrumEnabled == false then return {} end
		local a = computeAmp(self, {})
		return { a, a * 0.5, a * 0.25 }
	end,
	_sampleLevels = function(self: any): (number, number)
		local a = computeAmp(self, {})
		writeProp(self, "PeakLevel", a)
		writeProp(self, "RmsLevel", a * 0.70710678)
		return a, a * 0.70710678
	end,
})
Audio.AudioEmitterMethods = withBase(SpatialBase, {
	GetInteractingListeners = function(self: any) return getInteracting(self, "AudioListener", true) end,
	GetAudibilityFor = function(self: any, l: any): number return audibility(self, l) end,
})
Audio.AudioListenerMethods = withBase(SpatialBase, {
	GetInteractingEmitters = function(self: any) return getInteracting(self, "AudioEmitter", false) end,
	GetAudibilityFor = function(self: any, e: any): number return audibility(e, self) end,
})
function Audio.refreshAnalyzerIfNeeded(inst: any, key: any)
	if (key == "PeakLevel" or key == "RmsLevel") and inst._props.ClassName == "AudioAnalyzer" then
		Audio.AudioAnalyzerMethods._sampleLevels(inst)
	end
end

return Audio

--[[
	Echo Device - Volume Only - THEORY

	Control4 volume, mute and Do Not Disturb for an Amazon Echo without Fire TV
	(Echo, Echo Dot, Echo Studio, Echo Show without Fire TV...). Everything goes
	through the Alexa cloud, by way of the Alexa Account Agent, which holds the
	one Amazon sign-in for the project.

	Proxy: amplifier (5001) with a room connection (7000, Audio Volume / Audio
	End Point), so the room's volume controls reach the Echo. When first added
	the driver connects 7000 to its room's Audio Volume, once, if the room has
	none (RoomVolume below). Keypad button links, variables, events and
	programming commands for Do Not Disturb and mute come from echo_controls.lua.

	Manufacturer: THEORY   Creator: Steven Stogrin
]]

DRIVER_VERSION = '2026.12.30.5'
UPDATE_REPO = 'theoryav/control4-echo-show'

require('hub_reporter')
require('theory_updater')
require('echo_volume')
require('echo_controls')
require('alexa_link')

local BINDING_PROXY = 5001
local DEFAULT_OUTPUT = 7000
local BINDING_ROOM = 7000
local DEBUG_TIMEOUT_MS = 10 * 60 * 1000

Echo = Echo or {}            -- volume model state (see echo_volume.lua)
Link = Link or {}

--------------------------------------------------------------------------------
-- Debug (default Off, turns itself Off after 10 minutes)
--------------------------------------------------------------------------------

DebugEnabled = false
DebugTimer = nil

function dbg(fmt, ...)
	if (not DebugEnabled) then return end
	local ok, msg = pcall(string.format, fmt, ...)
	print('[EchoVolume] ' .. (ok and msg or tostring(fmt)))
end

function SetDebug(value)
	if (DebugTimer) then DebugTimer:Cancel() DebugTimer = nil end
	DebugEnabled = (value == 'On')
	if (DebugEnabled) then
		print('[EchoVolume] Debug Mode On - turns Off automatically in 10 minutes')
		DebugTimer = C4:SetTimer(DEBUG_TIMEOUT_MS, function()
			DebugTimer = nil
			DebugEnabled = false
			C4:UpdateProperty('Debug Mode', 'Off')
			print('[EchoVolume] Debug Mode turned Off automatically')
		end)
	end
end

local recentCommands = {}
local function recordCommand(cmd, params)
	local parts = {}
	for k, v in pairs(params or {}) do parts[#parts + 1] = tostring(k) .. '=' .. tostring(v) end
	table.sort(parts)
	local line = os.date('%H:%M:%S') .. ' ' .. tostring(cmd)
	if (#parts > 0) then line = line .. ' {' .. table.concat(parts, ', ') .. '}' end
	table.insert(recentCommands, 1, line)
	while (#recentCommands > 10) do table.remove(recentCommands) end
	C4:UpdateProperty('Last Commands Received', table.concat(recentCommands, ' | '))
end

local function setStatus(fmt, ...)
	local ok, msg = pcall(string.format, fmt, ...)
	msg = ok and msg or tostring(fmt)
	if (Properties['Status'] ~= msg) then C4:UpdateProperty('Status', msg) end
	dbg('status: %s', msg)
end

local function myId()
	local id
	pcall(function() id = C4:GetDeviceID() end)
	return id
end

--------------------------------------------------------------------------------
-- The Alexa Account Agent (alexa_link.lua)
--------------------------------------------------------------------------------

local function chosenLabel()
	local l = PersistData and PersistData.alexaDevice
	if (l == nil or l == '' or l == 'none') then return nil end
	return l
end

local function linked() return AlexaLink.linked() end

function SayHello()
	if (not AlexaLink.hello()) then setStatus('Add the Alexa Account Agent to the project') end
end

local function volumePref() return Properties['Volume Method'] or 'Auto' end

local function publishLevel(level)
	C4:UpdateProperty('Volume Level', tostring(level))
	pcall(function() C4:SendToProxy(BINDING_PROXY, 'VOLUME_LEVEL_CHANGED', { LEVEL = level, OUTPUT = Link.output or DEFAULT_OUTPUT }, 'NOTIFY') end)
	EchoControls.onLevel(level)
end

local function publishMute(muted)
	pcall(function() C4:SendToProxy(BINDING_PROXY, 'MUTE_CHANGED', { MUTE = muted and 'True' or 'False', OUTPUT = Link.output or DEFAULT_OUTPUT }, 'NOTIFY') end)
	EchoControls.onMute(muted)
end

local T = AlexaLink.transport(volumePref, Echo)
local EV = EchoVolume.new(Echo, {
	send = T.send, read = T.read, readDnd = T.readDnd, method = T.method,
	status = function(msg) setStatus('%s', msg) end,
	dropSession = function() end, -- the agent keeps the session
	enabled = function() return true end,
	ready = linked,
	isOn = function() return true end,
	onLevel = publishLevel,
	onMute = publishMute,
	onDnd = function(on) EchoControls.onDnd(on) end,
	stepSize = function() return Properties['Volume Step'] end,
	refreshSeconds = function() return nil end, -- the agent pushes feedback
	log = function(msg) dbg('%s', msg) end,
})
EchoDeviceVolume = EV

-- The agent sent the account's device list and status.
local function onDevices(p)
	local labels = AlexaLink.labelList or {}
	local want = chosenLabel()
	Link.listing = true
	if (#labels == 0) then
		C4:UpdatePropertyList('Alexa Device', want or 'none', want or 'none')
	else
		local list = table.concat(labels, ',')
		if (want and not AlexaLink.labels[want]) then list = list .. ',' .. want end
		C4:UpdatePropertyList('Alexa Device', list, want or 'none')
	end
	Link.listing = false
	if (not AlexaLink.signedIn) then
		setStatus('Sign in on the Alexa Account Agent')
	elseif (want == nil) then
		setStatus('Choose the Echo in Alexa Device')
	elseif (#labels > 0) then
		local present = AlexaLink.labels[want] == true
		setStatus(present and 'Connected' or ('"' .. want .. '" is not on the Amazon account'))
		if (present and not Link.readOnce) then
			Link.readOnce = true
			EV.read(nil, true)
			EV.readDnd(nil, true)
		end
	else
		setStatus('%s', (p.STATUS and p.STATUS ~= '') and ('Agent: ' .. p.STATUS) or 'Waiting for the Alexa Account Agent')
	end
end

AlexaLink.setup({
	label = chosenLabel,
	onDevices = onDevices,
	onState = function(entry, dnd)
		if (entry) then EV.applyReading(entry, false) end
		if (dnd ~= nil) then EV.applyDnd(dnd, false) end
	end,
	log = function(m) dbg('%s', m) end,
})

--------------------------------------------------------------------------------
-- Driver entry points
--------------------------------------------------------------------------------

function ReceivedFromProxy(idBinding, strCommand, tParams)
	tParams = tParams or {}
	strCommand = strCommand or ''
	recordCommand(strCommand, tParams)
	if (EchoControls.received(idBinding, strCommand, tParams)) then return end
	if (idBinding ~= BINDING_PROXY) then return end
	if (tonumber(tParams.OUTPUT)) then Link.output = tonumber(tParams.OUTPUT) end
	local ok, err = pcall(function()
		if (EV.handle(strCommand, tParams, function(level)
			C4:SendToProxy(BINDING_PROXY, 'VOLUME_LEVEL_CHANGED', { LEVEL = level, OUTPUT = Link.output or DEFAULT_OUTPUT }, 'NOTIFY')
		end)) then return end
		if (strCommand == 'ON') then
			pcall(function() C4:SendToProxy(BINDING_PROXY, 'ON', {}, 'NOTIFY') end)
		elseif (strCommand == 'OFF') then
			pcall(function() C4:SendToProxy(BINDING_PROXY, 'OFF', {}, 'NOTIFY') end)
		else
			dbg('proxy command not mapped: %s', strCommand)
		end
	end)
	if (not ok) then dbg('error handling %s: %s', strCommand, tostring(err)) end
end

function ExecuteCommand(strCommand, tParams)
	tParams = tParams or {}
	if (strCommand == 'LUA_ACTION' and tParams.ACTION) then strCommand = tParams.ACTION end
	local ok, err = pcall(function()
		if (AlexaLink.handle(strCommand, tParams)) then -- messages from the Alexa Account Agent
		elseif (strCommand == 'Set Volume') then EV.setVolume(tonumber(tParams.Level) or 0)
		elseif (strCommand == 'READ_NOW') then
			EV.read(function(v) print('[EchoVolume] Echo volume: ' .. tostring(v)) end, true)
			EV.readDnd(nil, true)
		elseif (strCommand == 'RECONNECT') then
			Link.readOnce = false
			SayHello()
		elseif (strCommand == 'DIAGNOSTICS') then print(EchoDeviceReport())
		elseif (strCommand == 'ROOM_VOLUME_CONNECT') then RoomVolume.connect(true)
		elseif (EchoControls.execute(strCommand, tParams)) then -- Do Not Disturb, Mute, Volume Up/Down
		else
			dbg('unhandled command: %s', tostring(strCommand))
		end
	end)
	if (not ok) then dbg('error in %s: %s', tostring(strCommand), tostring(err)) end
end

function OnPropertyChanged(strProperty)
	local value = Properties[strProperty]
	if (strProperty == 'Debug Mode') then
		SetDebug(value)
	elseif (strProperty == 'Alexa Device') then
		if (not Link.listing and value and value ~= '' and value ~= 'none' and value ~= chosenLabel()) then
			PersistData = PersistData or {}
			PersistData.alexaDevice = value
			EV.reset()
			Echo.directRefused = nil
			Link.readOnce = false
			SayHello()
		end
	elseif (strProperty == 'Volume Method') then
		Echo.directRefused = nil
	elseif (EchoControls.onPropertyChanged(strProperty)) then -- keypad LED colours
	end
end

--------------------------------------------------------------------------------
-- Room volume: connect Room Selection - Output (7000) to the room's
-- Audio Volume. Automatic once, when the driver is first added; never replaces
-- a connection. 'Connect to Room Volume' runs it again on demand.
--------------------------------------------------------------------------------

RoomVolume = RoomVolume or {}

local function lower(v) return string.lower(tostring(v or '')) end

-- Flatten whatever C4:GetBindingsByDevice returns into a list of bindings
-- {id, name, classes = {CLASS = true}, consumer, bound = true/false/nil}.
function RoomVolume.parseBindings(data)
	local out = {}
	local function isBinding(t)
		return type(t) == 'table' and (t.bindingid or t.bindingId or t.id or t.BindingID) ~= nil
			and (t.name or t.connectionname or t.class or t.classes or t.type) ~= nil
	end
	local function classesOf(t)
		local set = {}
		local function add(v)
			if (type(v) == 'string') then
				for c in string.gmatch(v, '[%w_]+') do set[string.upper(c)] = true end
			elseif (type(v) == 'table') then
				for k, x in pairs(v) do
					if (type(k) == 'string' and (k == 'class' or k == 'classname' or k == 'name')) then add(x)
					elseif (type(x) == 'table' or type(x) == 'string') then add(x) end
				end
			end
		end
		add(t.class) add(t.classes) add(t.classname)
		return set
	end
	local function boundOf(t)
		local b = t.bound or t.isBound or t.IsBound or t.partners or t.boundTo or t.connections or t.devices
		if (b == nil) then return nil end
		if (type(b) == 'boolean') then return b end
		if (type(b) == 'string') then return (b ~= '' and b ~= '0' and lower(b) ~= 'false') end
		if (type(b) == 'number') then return b ~= 0 end
		if (type(b) == 'table') then return next(b) ~= nil end
		return nil
	end
	local seen = {}
	local function walk(t, depth)
		if (type(t) ~= 'table' or depth > 6 or seen[t]) then return end
		seen[t] = true
		if (isBinding(t)) then
			local consumer = t.consumer or t.isConsumer
			if (type(consumer) == 'string') then consumer = (lower(consumer) == 'true' or consumer == '1') end
			out[#out + 1] = { id = tonumber(t.bindingid or t.bindingId or t.id or t.BindingID),
				name = tostring(t.name or t.connectionname or ''), classes = classesOf(t),
				consumer = consumer, bound = boundOf(t) }
		end
		for _, v in pairs(t) do walk(v, depth + 1) end
	end
	walk(data, 0)
	return out
end

-- The room's first Audio Volume binding.
function RoomVolume.findTarget(list)
	local best
	for _, b in ipairs(list) do
		local byName = string.find(lower(b.name), 'audio volume', 1, true)
		if (b.id and b.consumer ~= false and (byName or b.classes.AUDIO_VOLUME)
			and not b.classes.VIDEO_VOLUME and not string.find(lower(b.name), 'video', 1, true)) then
			if (best == nil or (byName and not best.byName) or (byName and best.byName and b.id < best.id)) then
				best = { id = b.id, name = b.name, bound = b.bound, byName = byName and true or false }
			end
		end
	end
	return best
end

local function proxyId()
	local id
	pcall(function()
		local p = C4:GetProxyDevices()
		if (type(p) == 'number') then id = p
		elseif (type(p) == 'string') then id = tonumber(string.match(p, '%d+'))
		elseif (type(p) == 'table') then for k in pairs(p) do id = tonumber(k) break end end
	end)
	return id
end

local function roomId(proxy)
	local id
	pcall(function() if (C4.GetRoomID and proxy) then id = tonumber(C4:GetRoomID(proxy)) end end)
	if (not id or id == 0) then pcall(function() id = tonumber(C4:RoomGetId()) end) end
	if (id == 0) then id = nil end
	return id
end

local function show(text)
	RoomVolume.status = text
	pcall(function() C4:UpdateProperty('Room Volume', text) end)
	dbg('room volume: %s', text)
end

-- Is our room output already connected (to anything)?
local function ourOutputBound(proxy)
	local bound = false
	pcall(function()
		local list = C4:GetBoundConsumerDevices(proxy, BINDING_ROOM)
		if (type(list) == 'table' and next(list) ~= nil) then bound = true end
	end)
	return bound
end

function RoomVolume.connect(manual)
	local proxy = proxyId()
	if (proxy == nil) then show('Not connected - could not find this driver in the project') return false end
	local room = roomId(proxy)
	if (room == nil) then show('Not connected - could not find this driver\'s room') return false end
	local raw
	pcall(function() raw = C4:GetBindingsByDevice(room) end)
	local list = RoomVolume.parseBindings(raw)
	RoomVolume.found = #list
	local target = RoomVolume.findTarget(list)
	if (target == nil) then
		show('Not connected - connect Room Selection - Output to the room\'s Audio Volume in Connections')
		return false
	end
	if (target.bound) then
		if (ourOutputBound(proxy)) then show('Connected to the room\'s Audio Volume') return true end
		show('Not connected - the room already has an Audio Volume device (left as it is)')
		return false
	end
	if (target.bound == nil and not manual) then
		-- can't tell whether something is already there: don't risk replacing it
		show('Not connected - run Connect to Room Volume, or connect it in Connections')
		return false
	end
	local ok, err = pcall(function() C4:Bind(proxy, BINDING_ROOM, room, target.id, 'AUDIO_VOLUME') end)
	if (not ok) then show('Not connected - ' .. tostring(err)) return false end
	show('Connected to the room\'s Audio Volume')
	return true
end

-- First add only: PersistData.roomVolumeTried keeps a removed connection from
-- coming back after a reboot or update.
function RoomVolume.firstAdd()
	PersistData = PersistData or {}
	if (PersistData.roomVolumeTried) then
		local proxy = proxyId()
		if (proxy and ourOutputBound(proxy)) then show('Connected to the room')
		elseif ((Properties['Room Volume'] or '') == '') then show('Not connected - run Connect to Room Volume, or connect it in Connections') end
		return
	end
	PersistData.roomVolumeTried = true
	RoomVolume.connect(false)
end

function EchoDeviceReport()
	return table.concat({
		'Echo Device - Volume Only ' .. DRIVER_VERSION,
		'Status          : ' .. tostring(Properties['Status']),
		'Account agent   : ' .. tostring(Properties['Alexa Account Agent']),
		'Room volume     : ' .. tostring(Properties['Room Volume']) .. ' (room bindings read: ' .. tostring(RoomVolume.found) .. ')',
		'Agent signed in : ' .. tostring(AlexaLink.signedIn and true or false),
		'Echo chosen     : ' .. tostring(chosenLabel() ~= nil),
		'Volume shown    : ' .. tostring(Echo.shown) .. (Echo.muted and ' (muted)' or ''),
		'Volume on Echo  : ' .. tostring(Echo.volume),
		'Volume method   : ' .. tostring(EV and (Properties['Volume Method'] == 'Routine' or Echo.directRefused) and 'routine' or 'direct'),
		'Do Not Disturb  : ' .. tostring(Properties['Do Not Disturb']),
		'Waiting to send : ' .. tostring(Echo.target) .. (Echo.setting and ' (sending)' or '') .. (Echo.cooling and ' (pausing)' or ''),
		'Last commands   : ' .. tostring(Properties['Last Commands Received']),
	}, '\n')
end

function OnDriverInit()
	C4:UpdateProperty('Debug Mode', 'Off')
	SetDebug('Off')
end

local function addonsSetup()
	pcall(function()
		HubReporter.Setup({
			name = 'Echo Device - Volume Only',
			version = DRIVER_VERSION,
			actions = {
				{ id = 'echo_report', label = 'Echo Device Report', readonly = true,
					description = 'Link, volume, mute and Do Not Disturb state (no account details)',
					run = function() return EchoDeviceReport() end },
			},
			state = function()
				return { status = Properties['Status'], volume = Echo.shown, muted = Echo.muted and true or false,
					dnd = Properties['Do Not Disturb'] }
			end,
		})
	end)
	pcall(function()
		TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) dbg('updater: %s', tostring(m)) end })
	end)
end

function OnDriverLateInit()
	addonsSetup()
	EchoControls.setup({
		state = Echo, volume = EV,
		canDnd = linked, canVolume = linked,
		log = function(m) dbg('%s', m) end,
	})
	local want = chosenLabel()
	if (want) then
		Link.listing = true
		C4:UpdatePropertyList('Alexa Device', want, want)
		Link.listing = false
	end
	setStatus('Looking for the Alexa Account Agent')
	SayHello()
	-- connect the room's volume once, a few seconds after the driver is added
	Link.roomTimer = C4:SetTimer(5000, function() Link.roomTimer = nil pcall(RoomVolume.firstAdd) end)
	-- the agent may load after this driver: try again shortly
	Link.retry = C4:SetTimer(15000, function()
		Link.retry = nil
		if (not AlexaLink.signedIn) then SayHello() end
	end)
end

function OnBindingChanged(idBinding, strClass, bIsBound)
	EchoControls.onBindingChanged(idBinding, bIsBound)
end

function OnDriverDestroyed()
	if (DebugTimer) then DebugTimer:Cancel() end
	if (Link.retry) then Link.retry:Cancel() end
	if (Link.roomTimer) then Link.roomTimer:Cancel() end
	pcall(EV.holdStop)
	AlexaLink.bye()
end

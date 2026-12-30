--[[
	Echo Device - Volume Only - THEORY

	Control4 volume, mute and Do Not Disturb for an Amazon Echo without Fire TV
	(Echo, Echo Dot, Echo Studio, Echo Show without Fire TV...). Everything goes
	through the Alexa cloud, by way of the Alexa Account Agent, which holds the
	one Amazon sign-in for the project.

	Proxy: avswitch (5001) with a room audio connection, so the room's volume
	controls reach the Echo. Keypad button links, variables, events and
	programming commands for Do Not Disturb and mute come from echo_controls.lua.

	Manufacturer: THEORY   Creator: Steven Stogrin
]]

DRIVER_VERSION = '2026.12.30.3'
UPDATE_REPO = 'theoryav/control4-echo-show'

require('hub_reporter')
require('theory_updater')
require('echo_volume')
require('echo_controls')
require('alexa_link')

local BINDING_PROXY = 5001
local DEFAULT_OUTPUT = 4000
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
	elseif (strProperty == 'Alexa Account Agent') then
		Link.readOnce = false
		SayHello()
	elseif (strProperty == 'Volume Method') then
		Echo.directRefused = nil
	elseif (EchoControls.onPropertyChanged(strProperty)) then -- keypad LED colours
	end
end

function EchoDeviceReport()
	return table.concat({
		'Echo Device - Volume Only ' .. DRIVER_VERSION,
		'Status          : ' .. tostring(Properties['Status']),
		'Agent found     : ' .. tostring(AlexaLink.agentId() ~= nil),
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
	pcall(EV.holdStop)
	AlexaLink.bye()
end

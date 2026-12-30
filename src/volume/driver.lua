--[[
	Echo Device - Volume Only - THEORY

	Control4 volume, mute and Do Not Disturb for an Amazon Echo without Fire TV
	(Echo, Echo Dot, Echo Studio, Echo Show without Fire TV...). Everything goes
	through the Alexa cloud, by way of the Echo Account Agent, which holds the
	one Amazon sign-in for the project.

	Proxy: avswitch (5001) with a room audio connection, so the room's volume
	controls reach the Echo. Keypad button links, variables, events and
	programming commands for Do Not Disturb and mute come from echo_controls.lua.

	Manufacturer: THEORY   Creator: Steven Stogrin
]]

DRIVER_VERSION = '2026.12.30.2'
UPDATE_REPO = 'theoryav/control4-echo-show'

require('hub_reporter')
require('theory_updater')
require('echo_volume')
require('echo_controls')

local BINDING_PROXY = 5001
local DEFAULT_OUTPUT = 4000
local AGENT_FILE = 'echo_account_agent.c4z'
local REQUEST_TIMEOUT_MS = 30000
local DEBUG_TIMEOUT_MS = 10 * 60 * 1000

Echo = Echo or {}            -- volume model state (see echo_volume.lua)
Link = Link or { reqs = {}, seq = 0 }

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
-- The Echo Account Agent
--------------------------------------------------------------------------------

-- The agent this driver uses: the one picked in Properties, otherwise the only
-- (or first) one in the project.
local function agentId()
	local picked = tonumber(string.match(Properties['Echo Account Agent'] or '', '(%d+)'))
	local agents = C4:GetDevicesByC4iName(AGENT_FILE) or {}
	if (picked and agents[picked]) then return picked end
	local first
	for id in pairs(agents) do
		if (first == nil or id < first) then first = id end
	end
	return first
end

local function chosenLabel()
	local l = PersistData and PersistData.alexaDevice
	if (l == nil or l == '' or l == 'none') then return nil end
	return l
end

local function toAgent(cmd, params)
	local id = agentId()
	if (id == nil) then return false end
	params = params or {}
	params.DEVICE_ID = myId()
	local ok = pcall(function() C4:SendToDevice(id, cmd, params) end)
	return ok
end

local function linked()
	return Link.signedIn and chosenLabel() ~= nil and agentId() ~= nil
end

function SayHello()
	if (agentId() == nil) then
		setStatus('Add the Echo Account Agent to the project')
		return
	end
	toAgent('ECHO_HELLO', { LABEL = chosenLabel() or '' })
end

-- One request to the agent; done(...) is always called once.
local function agentRequest(cmd, params, done)
	if (agentId() == nil) then done(nil) return end
	Link.seq = Link.seq + 1
	local req = tostring(Link.seq)
	local entry = { done = done }
	entry.timer = C4:SetTimer(REQUEST_TIMEOUT_MS, function()
		if (Link.reqs[req] == entry) then
			Link.reqs[req] = nil
			dbg('no answer from the Echo Account Agent (%s)', cmd)
			pcall(done, nil)
		end
	end)
	Link.reqs[req] = entry
	params.REQ = req
	if (not toAgent(cmd, params)) then
		Link.reqs[req] = nil
		entry.timer:Cancel()
		done(nil)
	end
end

local function finishRequest(req, ...)
	local entry = req and Link.reqs[req]
	if (entry == nil) then return false end
	Link.reqs[req] = nil
	if (entry.timer) then entry.timer:Cancel() end
	local ok, err = pcall(entry.done, ...)
	if (not ok) then dbg('request callback error: %s', tostring(err)) end
	return true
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

local function parseState(p)
	local entry
	if (tonumber(p.VOLUME)) then entry = { volume = tonumber(p.VOLUME), muted = (p.MUTED == 'True') } end
	local dnd
	if (p.DND == 'True') then dnd = true elseif (p.DND == 'False') then dnd = false end
	return entry, dnd
end

local EV = EchoVolume.new(Echo, {
	send = function(kind, value, done)
		if (not linked()) then done(nil) return end
		local v = (kind == 'level') and tostring(value) or (value and 'True' or 'False')
		agentRequest('ECHO_SEND', { LABEL = chosenLabel(), KIND = kind, VALUE = v, PREF = volumePref() }, function(p)
			if (p == nil) then done(nil) return end
			local code = tonumber(p.CODE)
			if (p.METHOD == 'routine' and volumePref() == 'Auto') then Echo.directRefused = true end
			done(code, tonumber(p.RETRY_MS), (p.METHOD ~= '' and p.METHOD) or nil)
		end)
	end,
	read = function(done)
		if (not linked()) then done(nil) return end
		agentRequest('ECHO_READ', { LABEL = chosenLabel() }, function(p)
			if (p == nil) then done(nil) return end
			local entry, dnd = parseState(p)
			Echo.lastDndRead = dnd
			done(entry)
		end)
	end,
	readDnd = function(done)
		if (not linked()) then done(nil) return end
		agentRequest('ECHO_READ', { LABEL = chosenLabel() }, function(p)
			if (p == nil) then done(nil) return end
			local _, dnd = parseState(p)
			done(dnd)
		end)
	end,
	method = function()
		local pref = volumePref()
		if (pref == 'Routine') then return 'routine' end
		if (pref == 'Direct') then return 'direct' end
		return Echo.directRefused and 'routine' or 'direct'
	end,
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
	Link.signedIn = (p.SIGNED_IN == 'Yes')
	local labels = {}
	for l in string.gmatch(p.LIST or '', '[^,]+') do labels[#labels + 1] = l end
	local want = chosenLabel()
	Link.listing = true
	if (#labels == 0) then
		C4:UpdatePropertyList('Alexa Device', want or 'none', want or 'none')
	else
		local present = false
		for _, l in ipairs(labels) do if (l == want) then present = true end end
		local list = table.concat(labels, ',')
		if (want and not present) then list = list .. ',' .. want end
		C4:UpdatePropertyList('Alexa Device', list, want or 'none')
	end
	Link.listing = false
	if (not Link.signedIn) then
		setStatus('Sign in on the Echo Account Agent')
	elseif (want == nil) then
		setStatus('Choose the Echo in Alexa Device')
	elseif (#labels > 0) then
		local present = false
		for _, l in ipairs(labels) do if (l == want) then present = true end end
		setStatus(present and 'Connected' or ('"' .. want .. '" is not on the Amazon account'))
		if (present and not Link.readOnce) then
			Link.readOnce = true
			EV.read(nil, true)
			EV.readDnd(nil, true)
		end
	else
		setStatus('%s', (p.STATUS and p.STATUS ~= '') and ('Agent: ' .. p.STATUS) or 'Waiting for the Echo Account Agent')
	end
end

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
		if (strCommand == 'ECHO_DEVICES' or strCommand == 'ECHO_AGENT_HELLO') then
			if (strCommand == 'ECHO_AGENT_HELLO') then SayHello() end
			onDevices(tParams)
		elseif (strCommand == 'ECHO_RESULT') then finishRequest(tParams.REQ, tParams)
		elseif (strCommand == 'ECHO_STATE') then
			if (finishRequest(tParams.REQ, tParams)) then return end
			if (tParams.LABEL ~= chosenLabel()) then return end
			local entry, dnd = parseState(tParams)
			if (entry) then EV.applyReading(entry, false) end
			if (dnd ~= nil) then EV.applyDnd(dnd, false) end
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
	elseif (strProperty == 'Echo Account Agent') then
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
		'Agent found     : ' .. tostring(agentId() ~= nil),
		'Agent signed in : ' .. tostring(Link.signedIn and true or false),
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
	setStatus('Looking for the Echo Account Agent')
	SayHello()
	-- the agent may load after this driver: try again shortly
	Link.retry = C4:SetTimer(15000, function()
		Link.retry = nil
		if (not Link.signedIn) then SayHello() end
	end)
end

function OnBindingChanged(idBinding, strClass, bIsBound)
	EchoControls.onBindingChanged(idBinding, bIsBound)
end

function OnDriverDestroyed()
	if (DebugTimer) then DebugTimer:Cancel() end
	if (Link.retry) then Link.retry:Cancel() end
	pcall(EV.holdStop)
	toAgent('ECHO_BYE', {})
end

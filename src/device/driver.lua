-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
	Echo Device - THEORY

	Control4 volume, mute and Do Not Disturb for an Amazon Echo without Fire TV
	(Echo, Echo Dot, Echo Studio, Echo Show without Fire TV...). Everything goes
	through the Alexa cloud, by way of the Alexa Account Agent, which holds the
	one Amazon sign-in for the project.

	Proxies: media_service (5001) makes the Echo a listen source in the room,
	with now playing, transport and For You browsing in the Navigators;
	amplifier (5002) is the Echo's own speaker. Inside the driver, the source's
	Audio Out (4100) feeds the speaker's Audio In (3000), and the
	speaker's room connection (7000) is the room's audio end point and volume.
	Selecting the Echo turns the room's audio on, and the room's volume and
	mute reach the Echo. Once, after the first init, the driver makes the
	connections that are still empty (RoomConnect below); it never replaces
	one. Keypad button links, variables, events and
	programming commands for Do Not Disturb and mute come from echo_controls.lua.
	Playback control, now playing, browsing and the room settings (Control
	Mode, Room Follows Echo, When Room Turns Off / On) come from echo_playback.lua.

	Manufacturer: THEORY   Creator: Steven Stogrin
]]

DRIVER_VERSION = '2027.01.01.10'
UPDATE_REPO = 'theoryav/control4-echo-show'

require('hub_reporter')
require('theory_updater')
require('echo_volume')
require('echo_controls')
require('alexa_link')
require('echo_playback')

local BINDING_SOURCE = 5001   -- media_service proxy (source)
local BINDING_PROXY = 5002    -- amplifier proxy (speaker, volume)
local BINDING_OUT = 4100      -- source Audio Out
local BINDING_IN = 3000       -- speaker Audio In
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
	helloExtra = function()
		local src, spk = RoomConnect.proxies()
		local room = spk and roomOf(spk)
		return { NP = EchoPlayback.playbackOn() and 'Yes' or 'No', SRC = src and tostring(src) or '',
			SPK = spk and tostring(spk) or '', ROOM = room and tostring(room) or '',
			PAUSE_OFF = tostring(tonumber(Properties['Turn Room Off After Pause (minutes)']) or 0),
			DND_BYPASS = (Properties['DND Bypass'] == 'On') and 'Yes' or 'No',
			ANN_VOL = AnnVolParam() }
	end,
	onNp = function(p) EchoPlayback.pushed(p) end,
	groupVolume = function() return Properties['Volume Controls'] == 'All Echos Playing Together' end,
	onPeers = function(list) GroupConnect.peers = list GroupConnect.run(false) end,
	onGroupStop = function() EchoPlayback.groupStop() end,
	onRoomOn = function() EchoPlayback.forceFollow() end,
	log = function(m) dbg('%s', m) end,
})

EchoPlayback.setup({
	binding = BINDING_SOURCE,
	mode = function() return Properties['Control Mode'] or 'Volume Only' end,
	linked = linked,
	log = function(m) dbg('%s', m) end,
	source = function() return (RoomConnect.proxies()) end,
	room = function() return RoomConnect.room and RoomConnect.room() end,
	setting = function(name) return Properties[name] end,
	setVolume = function(level, done) EV.setVolume(level, done) end,
})

-- Night Mode: property, actions and the NIGHT_MODE variable for programming.
local function setNightMode(on)
	C4:UpdateProperty('Night Mode', on and 'On' or 'Off')
	ShowDependentSettings()
	pcall(function() C4:SetVariable('NIGHT_MODE', on and '1' or '0') end)
end

--------------------------------------------------------------------------------
-- Driver entry points
--------------------------------------------------------------------------------

function ReceivedFromProxy(idBinding, strCommand, tParams)
	tParams = tParams or {}
	strCommand = strCommand or ''
	recordCommand(strCommand, tParams)
	pcall(VolumeTest.note, strCommand, tParams)
	if (strCommand == 'BINDING_CHANGE_ACTION' and tostring(tParams.IS_BOUND) == 'True') then pcall(EchoPlayback.bindingsChanged) end
	if (EchoControls.received(idBinding, strCommand, tParams)) then return end
	if (EchoPlayback.keypad(idBinding, strCommand)) then return end
	if (idBinding == BINDING_SOURCE) then
		-- source proxy: power state, playback control and Navigator requests
		if (strCommand == 'ON' or strCommand == 'OFF') then
			pcall(function() C4:SendToProxy(BINDING_SOURCE, strCommand, {}, 'NOTIFY') end)
			if (strCommand == 'OFF') then EchoPlayback.rooms = {} end
		elseif (not EchoPlayback.received(strCommand, tParams)) then
			dbg('source command not used: %s', strCommand)
		end
		return
	end
	if (idBinding ~= BINDING_PROXY) then return end
	if (tonumber(tParams.OUTPUT)) then Link.output = tonumber(tParams.OUTPUT) end
	local ok, err = pcall(function()
		if (EV.handle(strCommand, tParams, function(level)
			C4:SendToProxy(BINDING_PROXY, 'VOLUME_LEVEL_CHANGED', { LEVEL = level, OUTPUT = Link.output or DEFAULT_OUTPUT }, 'NOTIFY')
		end)) then return end
		if (strCommand == 'SET_INPUT') then
			-- a room playing another Echo Device's source through a Group In: nothing to switch
			Link.input = tonumber(tParams.INPUT)
			pcall(function() C4:SendToProxy(BINDING_PROXY, 'INPUT_OUTPUT_CHANGED', { INPUT = tParams.INPUT, OUTPUT = tParams.OUTPUT }, 'NOTIFY') end)
		elseif (strCommand == 'ON') then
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
		elseif (strCommand == 'ROOM_CONNECT') then RoomConnect.run()
		elseif (strCommand == 'HIDE_SPEAKER') then SpeakerHide.run(true)
		elseif (strCommand == 'GROUP_CONNECT') then GroupConnect.run(true)
		elseif (strCommand == 'NP_READ') then EchoPlayback.read(function() print(EchoPlayback.report()) end)
		elseif (strCommand == 'NP_PLAY') then EchoPlayback.command('Play')
		elseif (strCommand == 'NP_PAUSE') then EchoPlayback.command('Pause')
		elseif (strCommand == 'NP_NEXT') then EchoPlayback.command('Next')
		elseif (strCommand == 'NP_PREVIOUS') then EchoPlayback.command('Previous')
		elseif (strCommand == 'Night Mode') then
			local st = tParams.State or 'Toggle'
			if (st == 'Toggle') then setNightMode(Properties['Night Mode'] ~= 'On') else setNightMode(st == 'On') end
		elseif (strCommand == 'NIGHT_MODE_TOGGLE') then setNightMode(Properties['Night Mode'] ~= 'On')
		elseif (strCommand == 'NIGHT_MODE_ON') then setNightMode(true)
		elseif (strCommand == 'NIGHT_MODE_OFF') then setNightMode(false)
		elseif (EchoControls.execute(strCommand, tParams)) then -- Do Not Disturb, Mute, Volume Up/Down
		else
			dbg('unhandled command: %s', tostring(strCommand))
		end
	end)
	if (not ok) then dbg('error in %s: %s', tostring(strCommand), tostring(err)) end
end

-- Settings that only matter when another setting turns them on are hidden
-- until it does (C4:SetPropertyAttribs: 0 shows, 1 hides).
local DEPENDENT_SETTINGS = {
	{ show = function() return Properties['Control Mode'] == 'Volume and Playback' end,
	  names = { 'Room Follows Echo', 'When Room Turns Off', 'When Room Turns On', 'Turn Room Off After Pause (minutes)' } },
	{ show = function() return Properties['Set Volume When Room Turns On'] == 'On' end, names = { 'Room On Volume' } },
	{ show = function() return Properties['Night Mode'] == 'On' end, names = { 'Night Volume', 'Night Mode Start', 'Night Mode End' } },
	{ show = function() return Properties['Use Announcement Volume'] == 'On' end, names = { 'Announcement Volume' } },
}
-- Use Announcement Volume replaced "0 = off": an Echo saved at 0 comes up Off.
function MigrateAnnouncementVolume()
	if (tonumber(Properties['Announcement Volume']) == 0) then
		C4:UpdateProperty('Use Announcement Volume', 'Off')
		C4:UpdateProperty('Announcement Volume', '50')
	end
end
function AnnVolParam()
	if (Properties['Use Announcement Volume'] ~= 'On') then return '0' end
	return tostring(tonumber(Properties['Announcement Volume']) or 50)
end
function ShowDependentSettings()
	for _, d in ipairs(DEPENDENT_SETTINGS) do
		local hide = d.show() and 0 or 1
		for _, n in ipairs(d.names) do pcall(function() C4:SetPropertyAttribs(n, hide) end) end
	end
end

function OnPropertyChanged(strProperty)
	local value = Properties[strProperty]
	ShowDependentSettings()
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
	elseif (strProperty == 'Control Mode') then
		EchoPlayback.modeChanged()
		AlexaLink.hello() -- tells the agent whether to push now playing
	elseif (strProperty == 'Turn Room Off After Pause (minutes)') then
		AlexaLink.hello() -- the agent runs the paused-room timer
	elseif (strProperty == 'DND Bypass' or strProperty == 'Announcement Volume' or strProperty == 'Use Announcement Volume') then
		AlexaLink.hello() -- the agent makes announcements
	elseif (strProperty == 'Night Mode') then
		pcall(function() C4:SetVariable('NIGHT_MODE', Properties['Night Mode'] == 'On' and '1' or '0') end)
	elseif (strProperty == 'Room Follows Echo') then
		EchoPlayback.schedule(1000)
	elseif (EchoControls.onPropertyChanged(strProperty)) then -- keypad LED colours
	end
end

--------------------------------------------------------------------------------
-- Room connections. Once, at the end of the first OnDriverLateInit (and on
-- demand with 'Connect to Room'), make the connections that are still empty:
--   media player Audio Out (4100) -> speaker Audio In (3000)
--   speaker Room Selection (7000) -> room Audio End-Point (AUDIO_SELECTION)
--   speaker Room Selection (7000) -> room Audio Volume (AUDIO_VOLUME)
-- A connection that already has a device is never replaced.
--------------------------------------------------------------------------------

RoomConnect = RoomConnect or {}

local function lower(v) return string.lower(tostring(v or '')) end

-- Flatten whatever C4:GetBindingsByDevice returns into a list of bindings
-- {id, name, classes = {CLASS = true}, consumer, bound = true/false/nil}.
function RoomConnect.parseBindings(data)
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
	table.sort(out, function(x, y) return (x.id or 0) < (y.id or 0) end)
	return out
end

-- The room's first audio binding of a kind: 'endpoint' (Audio End-Point,
-- AUDIO_SELECTION) or 'volume' (Audio Volume, AUDIO_VOLUME). Video ones are
-- skipped.
function RoomConnect.findTarget(list, kind)
	local class = (kind == 'volume') and 'AUDIO_VOLUME' or 'AUDIO_SELECTION'
	local word = (kind == 'volume') and 'volume' or 'end'
	local best, bestByName
	for _, b in ipairs(list) do
		local n = lower(b.name)
		local isVideo = string.find(n, 'video', 1, true) or b.classes.VIDEO_SELECTION or b.classes.VIDEO_VOLUME
		local byName = string.find(n, 'audio', 1, true) and string.find(n, word, 1, true)
		local fits = b.id and b.consumer ~= false and not isVideo
			and (byName or (b.classes[class] and not (kind == 'endpoint' and b.classes.AUDIO_VOLUME)))
		if (fits and (best == nil or (byName and not bestByName))) then
			best, bestByName = b, byName and true or false
		end
	end
	return best
end

-- Device ids of this driver's two proxies.
function RoomConnect.proxies()
	local function bound(b)
		local id
		pcall(function()
			local t = C4:GetBoundConsumerDevices(0, b)
			if (type(t) == 'table') then for k in pairs(t) do id = tonumber(k) break end end
		end)
		return id
	end
	return bound(BINDING_SOURCE), bound(BINDING_PROXY)
end

function roomOf(proxy)
	local id
	pcall(function() if (C4.GetRoomID and proxy) then id = tonumber(C4:GetRoomID(proxy)) end end)
	if (not id or id == 0) then pcall(function() id = tonumber(C4:RoomGetId()) end) end
	if (id == 0) then id = nil end
	return id
end

function RoomConnect.room()
	local _, spk = RoomConnect.proxies()
	return spk and roomOf(spk), spk
end

-- Provider bound to a consumer binding: device id, false (empty) or nil
-- (couldn't tell).
local function providerOf(dev, binding, parsed)
	local who
	local ok = pcall(function() who = C4:GetBoundProviderDevice(dev, binding) end)
	if (ok and who ~= nil) then
		who = tonumber(who)
		if (who and who ~= 0) then return who end
		return false
	end
	if (parsed ~= nil) then return parsed and true or false end
	return nil
end

local function show(text)
	RoomConnect.status = text
	pcall(function() C4:UpdateProperty('Room Connections', text) end)
	dbg('room connections: %s', text)
end

function RoomConnect.run()
	local src, spk = RoomConnect.proxies()
	if (spk == nil) then show('Not connected - could not find this driver in the project') return false end
	local done, notes = {}, {}
	-- 1. inside the driver: Audio Out -> Audio In
	if (src) then
		local p = providerOf(spk, BINDING_IN)
		if (p == false) then
			local ok = pcall(function() C4:Bind(src, BINDING_OUT, spk, BINDING_IN, 'STEREO') end)
			if (ok) then done[#done + 1] = 'source to speaker' else notes[#notes + 1] = 'source to speaker failed' end
		elseif (p == nil) then notes[#notes + 1] = 'source to speaker: check Connections'
		end
	end
	-- 2. the room
	local room = roomOf(spk)
	if (room == nil) then
		show('Not connected to the room - could not find the room. Run Connect to Room, or connect it in Connections')
		return false
	end
	local raw
	pcall(function() raw = C4:GetBindingsByDevice(room) end)
	local list = RoomConnect.parseBindings(raw)
	RoomConnect.found = #list
	RoomConnect.roomBindings = {}
	for _, b in ipairs(list) do
		local cl = {}
		for c in pairs(b.classes) do cl[#cl + 1] = c end
		table.sort(cl)
		RoomConnect.roomBindings[#RoomConnect.roomBindings + 1] = string.format('%s %s [%s]', tostring(b.id), b.name, table.concat(cl, ' '))
	end
	for _, kind in ipairs({ 'endpoint', 'volume' }) do
		local label = (kind == 'volume') and 'Audio Volume' or 'Audio End-Point'
		local t = RoomConnect.findTarget(list, kind)
		if (t == nil) then
			notes[#notes + 1] = label .. ': not found, connect it in Connections'
		else
			local who = providerOf(room, t.id, t.bound)
			if (who == spk) then
				done[#done + 1] = label .. ' (already)'
			elseif (who) then
				notes[#notes + 1] = label .. ': room already has a device (left as it is)'
			elseif (who == nil) then
				notes[#notes + 1] = label .. ': could not check, connect it in Connections'
			else
				local cls = (kind == 'volume') and 'AUDIO_VOLUME' or 'AUDIO_SELECTION'
				local ok, err = pcall(function() C4:Bind(spk, BINDING_ROOM, room, t.id, cls) end)
				if (ok) then done[#done + 1] = label else notes[#notes + 1] = label .. ': ' .. tostring(err) end
			end
		end
	end
	local text = (#done > 0) and ('Connected: ' .. table.concat(done, ', ')) or 'Nothing connected'
	if (#notes > 0) then text = text .. '. ' .. table.concat(notes, '; ') end
	show(text)
	return #notes == 0
end

-- Once, at the end of the first OnDriverLateInit. PersistData.roomConnectDone
-- keeps a connection removed later from coming back after a reboot or update.
function RoomConnect.firstInit()
	PersistData = PersistData or {}
	if (PersistData.roomConnectDone) then return end
	PersistData.roomConnectDone = true
	RoomConnect.run()
end

--------------------------------------------------------------------------------
-- Group connections: so a room can play another Echo Device's source (rooms
-- linked when Echos play together), every other Echo Device's source feeds
-- this speaker:
--   their Group Out (4101-4107) -> this speaker's Group In (3001-3007)
-- Each Echo Device connects its own Group In connections, once per other
-- Echo Device (PersistData.groupLinked), from the list the agent sends. A
-- connection that already has a device is never replaced; one removed in
-- Composer is not made again.
--------------------------------------------------------------------------------
GroupConnect = GroupConnect or { status = 'Waiting for the Alexa Account Agent', peers = {} }
local GROUP_OUT, GROUP_IN, GROUP_SLOTS = 4100, 3000, 7

local function consumersOf(dev, binding)
	local found = {}
	pcall(function()
		local t = C4:GetBoundConsumerDevices(dev, binding)
		if (type(t) == 'table') then for k in pairs(t) do found[tonumber(k)] = true end end
	end)
	return found
end

function GroupConnect.run(manual)
	local src, spk = RoomConnect.proxies()
	if (spk == nil) then GroupConnect.status = 'This driver\'s speaker was not found' return end
	PersistData = PersistData or {}
	PersistData.groupLinked = PersistData.groupLinked or {}
	local mine = myId and myId()
	local others = {}
	for _, p in ipairs(GroupConnect.peers or {}) do
		if (p.src ~= src and p.spk ~= spk and p.id ~= mine) then others[#others + 1] = p end
	end
	table.sort(others, function(a, b) return a.id < b.id end)
	local made, have, notes = 0, 0, {}
	for _, p in ipairs(others) do
		-- already fed by this source?
		local slot
		for k = 1, GROUP_SLOTS do
			if (providerOf(spk, GROUP_IN + k) == p.src) then slot = k break end
		end
		if (slot) then
			have = have + 1
			PersistData.groupLinked[tostring(p.id)] = true
		elseif (manual or not PersistData.groupLinked[tostring(p.id)]) then
			local inSlot
			for k = 1, GROUP_SLOTS do
				if (providerOf(spk, GROUP_IN + k) == false) then inSlot = k break end
			end
			-- their output: try the slot matching this driver's place among
			-- their peers first, so two drivers connecting at once don't pick the same one
			local outSlot
			local function free(k) return next(consumersOf(p.src, GROUP_OUT + k)) == nil end
			local pref = 1
			for _, q in ipairs(GroupConnect.peers or {}) do if (q.id ~= p.id and q.id < (mine or 0)) then pref = pref + 1 end end
			if (pref <= GROUP_SLOTS and free(pref)) then outSlot = pref
			else for k = 1, GROUP_SLOTS do if (free(k)) then outSlot = k break end end end
			if (inSlot == nil or outSlot == nil) then
				notes[#notes + 1] = 'no free Group connection for device ' .. tostring(p.id)
			else
				local ok, err = pcall(function() C4:Bind(p.src, GROUP_OUT + outSlot, spk, GROUP_IN + inSlot, 'STEREO') end)
				if (ok) then
					made = made + 1
					PersistData.groupLinked[tostring(p.id)] = true
				else
					notes[#notes + 1] = 'device ' .. tostring(p.id) .. ': ' .. tostring(err)
				end
			end
		end
	end
	GroupConnect.status = string.format('%d other Echo Device(s): %d connected before, %d now%s', #others, have, made,
		(#notes > 0) and ('; ' .. table.concat(notes, '; ')) or '')
	dbg('group connections: %s', GroupConnect.status)
end

--------------------------------------------------------------------------------
-- Echo Device Speaker is only the room's volume target: hide it from the
-- Navigators once (every room, every menu). Echo Device stays visible as the
-- source. PersistData.speakerHidden keeps a speaker someone unhid in Composer
-- from being hidden again after a reboot or update.
--------------------------------------------------------------------------------
SpeakerHide = { status = 'Not run' }

function SpeakerHide.run(manual)
	local _, spk = RoomConnect.proxies()
	if (not spk) then
		SpeakerHide.status = 'Speaker device not found'
		return false
	end
	local rooms = 0
	pcall(function()
		for roomId in pairs(C4:GetDevicesByC4iName('roomdevice.c4i') or {}) do
			C4:SendToDevice(roomId, 'SET_DEVICE_HIDDEN_STATE', { PROXY_GROUP = 'ALL', DEVICE_ID = spk, IS_HIDDEN = true })
			rooms = rooms + 1
		end
	end)
	if (rooms == 0) then
		SpeakerHide.status = 'No rooms found'
		return false
	end
	SpeakerHide.status = string.format('Hidden in %d room(s)%s', rooms, manual and ' (by action)' or '')
	dbg('speaker %s %s', tostring(spk), SpeakerHide.status)
	return true
end

function SpeakerHide.firstInit()
	PersistData = PersistData or {}
	if (PersistData.speakerHidden) then
		SpeakerHide.status = 'Hidden once already (left as set in Composer)'
		return
	end
	if (SpeakerHide.run(false)) then PersistData.speakerHidden = true end
end

--------------------------------------------------------------------------------
-- Volume tests for the Driver Hub (not read-only: need "All actions").
-- Level capped at 50; the Echo's level is put back afterwards.
--------------------------------------------------------------------------------

local TEST_MAX = 50

local function testLevel(args)
	local v = tonumber(args and (args.level or args.LEVEL))
	if (v == nil) then return nil end
	v = math.floor(v + 0.5)
	if (v < 0) then v = 0 end
	if (v > TEST_MAX) then v = TEST_MAX end
	return v
end

local function lastCommandsSince(t0)
	local out = {}
	for _, c in ipairs(VolumeTest.log or {}) do
		if (c.seq > t0) then out[#out + 1] = c.text end
	end
	return (#out > 0) and table.concat(out, ' | ') or 'none'
end

VolumeTest = VolumeTest or { log = {}, seq = 0 }

function VolumeTest.note(cmd, params)
	local parts = {}
	for k, v in pairs(params or {}) do parts[#parts + 1] = tostring(k) .. '=' .. tostring(v) end
	table.sort(parts)
	VolumeTest.seq = (VolumeTest.seq or 0) + 1
	table.insert(VolumeTest.log, { seq = VolumeTest.seq, text = cmd .. ' {' .. table.concat(parts, ', ') .. '}' })
	while (#VolumeTest.log > 20) do table.remove(VolumeTest.log, 1) end
end

-- 1. driver -> Echo: set the level in the driver, read it back, put it back.
function VolumeTest.driver(args, ctx)
	local level = testLevel(args)
	if (level == nil) then return 'Give a level, e.g. {"level": 30} (50 at most)', false end
	if (not linked()) then return 'Not connected to the Echo through the Alexa Account Agent', false end
	local before = Echo.volume
	EV.setVolume(level)
	C4:SetTimer(8000, function()
		EV.read(function(after)
			local lines = {
				'Driver to Echo test',
				'Level before    : ' .. tostring(before),
				'Asked for       : ' .. tostring(level) .. ((tonumber(args.level or args.LEVEL) or 0) > TEST_MAX and ' (capped at 50)' or ''),
				'Echo now reads  : ' .. tostring(after),
				'Result          : ' .. ((after == level) and 'OK' or 'Echo did not reach the level'),
			}
			if (before ~= nil) then
				EV.setVolume(before)
				lines[#lines + 1] = 'Put back to     : ' .. tostring(before)
			end
			HubReporter.ActionResult(ctx, table.concat(lines, '\n'), after == level)
		end, true)
	end)
	return nil
end

-- 2. room -> driver: send the level to the room as the slider would, then
-- report what reached the driver and the room's level; put it back.
function VolumeTest.room(args, ctx)
	local level = testLevel(args)
	if (level == nil) then return 'Give a level, e.g. {"level": 30} (50 at most)', false end
	local room = RoomConnect.room()
	if (room == nil) then return 'Could not find this driver\'s room', false end
	local function roomLevel()
		local v
		pcall(function() v = C4:GetDeviceVariable(room, 1011) end)
		return v
	end
	local before, roomBefore, t0 = Echo.volume, roomLevel(), VolumeTest.seq or 0
	local ok, err = pcall(function() C4:SendToDevice(room, 'SET_VOLUME_LEVEL', { LEVEL = tostring(level) }) end)
	if (not ok) then return 'Could not send to the room: ' .. tostring(err), false end
	C4:SetTimer(8000, function()
		local got = lastCommandsSince(t0)
		local roomAfter = roomLevel()
		local after = Echo.volume
		local reached = string.find(got, 'SET_VOLUME_LEVEL', 1, true) ~= nil
		local lines = {
			'Room to driver test',
			'Level before    : Echo ' .. tostring(before) .. ', room ' .. tostring(roomBefore),
			'Sent to room    : SET_VOLUME_LEVEL ' .. tostring(level),
			'Driver received : ' .. got,
			'After 8 s       : Echo ' .. tostring(after) .. ', room ' .. tostring(roomAfter),
			'Result          : ' .. (reached and 'the room passed the level to the driver' or 'the level did NOT reach the driver'),
		}
		if (before ~= nil and after ~= before) then
			EV.setVolume(before)
			lines[#lines + 1] = 'Put back to     : ' .. tostring(before)
		end
		HubReporter.ActionResult(ctx, table.concat(lines, '\n'), reached)
	end)
	return nil
end

function EchoDeviceReport()
	return table.concat({
		'Echo Device ' .. DRIVER_VERSION,
		'Status          : ' .. tostring(Properties['Status']),
		'Account agent   : ' .. tostring(Properties['Alexa Account Agent']),
		'Room            : ' .. tostring(Properties['Room Connections']),
		'Room bindings   : ' .. ((RoomConnect.roomBindings and #RoomConnect.roomBindings > 0) and table.concat(RoomConnect.roomBindings, ' | ') or 'not read yet'),
		'Agent signed in : ' .. tostring(AlexaLink.signedIn and true or false),
		'Echo chosen     : ' .. tostring(chosenLabel() ~= nil),
		'Volume shown    : ' .. tostring(Echo.shown) .. (Echo.muted and ' (muted)' or ''),
		'Volume on Echo  : ' .. tostring(Echo.volume),
		'Volume method   : ' .. tostring(EV and (Properties['Volume Method'] == 'Routine' or Echo.directRefused) and 'routine' or 'direct'),
		'Do Not Disturb  : ' .. tostring(Properties['Do Not Disturb']),
		'Waiting to send : ' .. tostring(Echo.target) .. (Echo.setting and ' (sending)' or '') .. (Echo.cooling and ' (pausing)' or ''),
		'Speaker hidden  : ' .. tostring(SpeakerHide and SpeakerHide.status),
		'Group links     : ' .. tostring(GroupConnect and GroupConnect.status) .. ' | Volume Controls: ' .. tostring(Properties['Volume Controls']),
		EchoPlayback.report(),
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
			name = 'Echo Device',
			version = DRIVER_VERSION,
			actions = {
				{ id = 'volume_test_driver', label = 'Test: Set Echo Volume', readonly = false,
					description = 'Sets the Echo to a level (args {"level": n}, 50 at most) from this driver, reads it back, then puts the old level back',
					run = function(args, ctx) return VolumeTest.driver(args, ctx) end },
				{ id = 'volume_test_room', label = 'Test: Room Volume to Driver', readonly = false,
					description = 'Sends SET_VOLUME_LEVEL (args {"level": n}, 50 at most) to this driver\'s room as the slider would, reports what reached the driver and the room level, then puts the old level back',
					run = function(args, ctx) return VolumeTest.room(args, ctx) end },
				{ id = 'np_report', label = 'Now Playing Report', readonly = true,
					description = 'Reads now playing from Amazon (when Control Mode is Volume and Playback) and reports it with the buttons shown',
					run = function(args, ctx)
						EchoPlayback.read(function() HubReporter.ActionResult(ctx, EchoPlayback.report(), true) end)
						return nil
					end },
				{ id = 'np_command', label = 'Test: Playback Command', readonly = false,
					description = 'Sends one transport command to the Echo (args {"cmd": "Play|Pause|Next|Previous"}) and reports Amazon\'s answer',
					run = function(args, ctx)
						local cmd = args and args.cmd
						if (cmd ~= 'Play' and cmd ~= 'Pause' and cmd ~= 'Next' and cmd ~= 'Previous') then return 'cmd must be Play, Pause, Next or Previous' end
						EchoPlayback.command(cmd, function(code)
							HubReporter.ActionResult(ctx, string.format('%s: HTTP %s', cmd, tostring(code)), code ~= nil and code >= 200 and code < 300)
						end)
						return nil
					end },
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
	pcall(MigrateAnnouncementVolume)
	pcall(function() C4:AddVariable('NIGHT_MODE', Properties['Night Mode'] == 'On' and '1' or '0', 'BOOL') end)
	ShowDependentSettings()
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
	-- Control Mode: a new device starts on Volume and Playback (the default);
	-- one updated from a version without playback stays on Volume Only.
	PersistData = PersistData or {}
	if (PersistData.controlModeSet == nil) then
		if (PersistData.roomConnectDone) then C4:UpdateProperty('Control Mode', 'Volume Only') end
		PersistData.controlModeSet = true
	end
	ShowDependentSettings()
	EchoPlayback.modeChanged()
	-- room connections: once, now that init has finished (first add only)
	local okRoom, errRoom = pcall(RoomConnect.firstInit)
	if (not okRoom) then dbg('room connections: %s', tostring(errRoom)) end
	-- speaker device: hide from the Navigators once (also on an update from an earlier version)
	local okHide, errHide = pcall(SpeakerHide.firstInit)
	if (not okHide) then dbg('speaker hide: %s', tostring(errHide)) end
	-- watch the room's selected device (room settings); again once the project has settled
	pcall(EchoPlayback.roomWatch)
	Link.roomWatch = C4:SetTimer(20000, function() Link.roomWatch = nil pcall(EchoPlayback.roomWatch) end)
	-- the agent may load after this driver: try again shortly
	Link.retry = C4:SetTimer(15000, function()
		Link.retry = nil
		if (not AlexaLink.signedIn) then SayHello() end
	end)
end

function OnBindingChanged(idBinding, strClass, bIsBound)
	EchoControls.onBindingChanged(idBinding, bIsBound)
	if (bIsBound and EchoPlayback.KEYS[idBinding]) then pcall(EchoPlayback.keypadLeds, true) end
	pcall(EchoPlayback.roomWatch)
	if (bIsBound) then pcall(EchoPlayback.bindingsChanged) end
end

function OnWatchedVariableChanged(idDevice, idVariable, strValue)
	local ok, err = pcall(EchoPlayback.roomVariable, idDevice, idVariable, strValue)
	if (not ok) then dbg('room watch: %s', tostring(err)) end
end

function OnDriverDestroyed()
	if (DebugTimer) then DebugTimer:Cancel() end
	if (Link.retry) then Link.retry:Cancel() end
	if (Link.roomWatch) then Link.roomWatch:Cancel() end
	pcall(EV.holdStop)
	AlexaLink.bye()
end

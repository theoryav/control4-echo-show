-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
	Echo Show with FireTV - THEORY

	Treats an Echo Show 15 / 21 as an always-on television whose built-in Fire TV
	is its input, and whose Fire TV apps are mini-app inputs (Control4 Universal
	Minidrivers).

	Control is over the Fire TV's own local remote service - the one Amazon's Fire
	TV phone app uses - so it works on the Echo Show, where ADB is not available:

	  HTTPS :8080  /v1/FireTV?action=<key>        keys (click, or keyDown/keyUp)
	               /v1/media?action=play|scan     transport
	               /v1/FireTV/app/<package>       launch an app
	               /v1/FireTV/pin/display|verify  pairing (4-digit PIN on screen)
	  HTTP  :8009  POST /apps/FireTVRemote         DIAL wake; reopens :8080 when idle

	Headers: x-api-key 0987654321 (fixed, public) and x-client-token <token from
	pairing>. The device uses a self-signed chain, so certificate checks are off.

	Power model, as requested: the Echo is an always-on display. Power On opens the
	Fire TV; Power Off sends 'sleep', which returns the Echo to its Alexa home screen.

	Volume: the local service does not change the Echo's speaker volume, so volume
	optionally goes through the Alexa cloud (Volume Control = Alexa Cloud). Do Not
	Disturb also goes through the Alexa cloud.

	Manufacturer: THEORY   Creator: Steven Stogrin
]]

DRIVER_VERSION = '2027.01.01.8'
UPDATE_REPO = 'theoryav/control4-echo-show'

require('hub_reporter')
require('theory_updater')

local BINDING_PROXY   = 5001
local INPUT_FIRETV    = 1001
local BINDING_TILE    = 5002 -- Echo Show Remote tile (uibutton)
local MINIAPP_FIRST   = 3051 -- tv proxy: inputs above x099 raise no events (SDK)
local MINIAPP_LAST    = 3075
local ROOM_SELECTED_DEVICE = 1000

local API_KEY         = '0987654321'
local PORT_HTTPS      = 8080
local PORT_DIAL       = 8009

local DEBUG_TIMEOUT_MS   = 10 * 60 * 1000
local HOME_DELAY_MS      = 800   -- ON arrives before SET_INPUT; wait so a mini-app launch wins
local LAUNCH_DEDUPE_SEC  = 3
local DIAL_SETTLE_MS     = 600
local SCAN_SECONDS       = '10'

-- App id keys a minidriver may publish, in order of preference. Fire TV apps
-- are Android packages, so the SHIELD id is a sensible fallback.
local APP_ID_KEYS = { 'UM_AMAZON', 'UM_NV_SHIELD', 'APP_ID' }

Driver = Driver or {}
Driver.queue = Driver.queue or {}
Driver.busy = false

--------------------------------------------------------------------------------
-- Debug (default Off, turns itself Off after 10 minutes)
--------------------------------------------------------------------------------

DebugEnabled = false
DebugTimer = nil

function dbg(fmt, ...)
	if (not DebugEnabled) then return end
	local ok, msg = pcall(string.format, fmt, ...)
	print('[EchoShow] ' .. (ok and msg or tostring(fmt)))
end

function SetDebug(value)
	if (DebugTimer) then DebugTimer:Cancel() DebugTimer = nil end
	DebugEnabled = (value == 'On')
	if (DebugEnabled) then
		print('[EchoShow] Debug Mode On - turns Off automatically in 10 minutes')
		DebugTimer = C4:SetTimer(DEBUG_TIMEOUT_MS, function()
			DebugTimer = nil
			DebugEnabled = false
			C4:UpdateProperty('Debug Mode', 'Off')
			print('[EchoShow] Debug Mode turned Off automatically')
		end)
	end
end

local function setStatus(fmt, ...)
	local ok, msg = pcall(string.format, fmt, ...)
	msg = ok and msg or tostring(fmt)
	C4:UpdateProperty('Status', msg)
	dbg('status: %s', msg)
	if (PushUiState) then pcall(PushUiState) end -- only sends when something changed
end

local recentCommands = {}
local function recordCommand(cmd, params)
	local parts = {}
	for k, v in pairs(params or {}) do
		parts[#parts + 1] = tostring(k) .. '=' .. tostring(v)
	end
	table.sort(parts)
	local line = os.date('%H:%M:%S') .. ' ' .. tostring(cmd)
	if (#parts > 0) then line = line .. ' {' .. table.concat(parts, ', ') .. '}' end
	table.insert(recentCommands, 1, line)
	while (#recentCommands > 10) do table.remove(recentCommands) end
	C4:UpdateProperty('Last Commands Received', table.concat(recentCommands, ' | '))
end

--------------------------------------------------------------------------------
-- Token storage
--------------------------------------------------------------------------------

local function getToken()
	local t = PersistData and PersistData.token
	if (t == nil or t == '') then return nil end
	return t
end

local function setToken(t)
	PersistData = PersistData or {}
	PersistData.token = t
	C4:UpdateProperty('Paired', (t and t ~= '') and 'Yes' or 'No')
end

local function deviceIp()
	local ip = Properties['Device IP'] or ''
	ip = ip:gsub('^%s+', ''):gsub('%s+$', '')
	if (ip == '') then return nil end
	return ip
end

local function jsonEscape(s)
	return (tostring(s):gsub('\\', '\\\\'):gsub('"', '\\"'))
end

local function descriptionOf(body)
	return string.match(body or '', '"description"%s*:%s*"(.-)"')
end

--------------------------------------------------------------------------------
-- HTTP transport: one request at a time so keyDown/keyUp never arrive swapped
--------------------------------------------------------------------------------

local function newTransfer()
	return C4:url()
		:SetOption('fail_on_error', false)
		:SetOption('ssl_verify_peer', false)
		:SetOption('ssl_verify_host', false)
		:SetOption('connect_timeout', 3)
		:SetOption('timeout', 8)
end

-- DIAL wake. The :8080 service closes when idle; this reopens it in ~0.5 s.
function DialWake(callback)
	local ip = deviceIp()
	if (ip == nil) then
		if (callback) then callback(false) end
		return
	end
	local url = string.format('http://%s:%d/apps/FireTVRemote', ip, PORT_DIAL)
	dbg('DIAL wake %s', url)
	newTransfer()
		:OnDone(function(_, responses, errCode, errMsg)
			local code = responses and responses[#responses] and responses[#responses].code
			dbg('DIAL wake -> err=%s code=%s %s', tostring(errCode), tostring(code), tostring(errMsg or ''))
			if (callback) then
				C4:SetTimer(DIAL_SETTLE_MS, function() callback(errCode == 0) end)
			end
		end)
		:Post(url, '', { ['x-api-key'] = API_KEY })
end

local processQueue

--[[
	Queue a request.
	opts.auth      send the client token (default true)
	opts.droppable may be skipped if the queue backs up (key repeats)
	callback(code, body)  code is nil when the device never answered
]]
function Request(method, path, body, callback, opts)
	opts = opts or {}
	if (deviceIp() == nil) then
		setStatus('Set Device IP')
		if (callback) then callback(nil, nil) end
		return
	end
	if (opts.auth ~= false and getToken() == nil) then
		setStatus('Not paired - run "Show Pairing PIN on Echo"')
		if (callback) then callback(nil, nil) end
		return
	end
	table.insert(Driver.queue, {
		method = method, path = path, body = body or '',
		callback = callback, opts = opts, retried = false,
	})
	-- Keep key repeats from piling up behind a sleeping device.
	while (#Driver.queue > 20) do
		local dropped = false
		for i, item in ipairs(Driver.queue) do
			if (item.opts.droppable) then table.remove(Driver.queue, i) dropped = true break end
		end
		if (not dropped) then break end
	end
	processQueue()
end

local function send(item)
	local ip = deviceIp()
	local url = string.format('https://%s:%d%s', ip, PORT_HTTPS, item.path)
	local headers = {
		['x-api-key'] = API_KEY,
		['Content-Type'] = 'application/json; charset=utf-8',
	}
	if (item.opts.auth ~= false) then headers['x-client-token'] = getToken() end

	dbg('%s %s %s', item.method, item.path, item.body ~= '' and item.body or '')

	local function done(_, responses, errCode, errMsg)
		local resp = responses and responses[#responses]
		local code = resp and resp.code
		local rbody = resp and resp.body

		-- No answer at all: the remote service is probably idle-closed.
		-- Wake it over DIAL and try exactly once more.
		if ((errCode ~= 0 or code == nil) and not item.retried) then
			dbg('no response (%s %s) - DIAL wake and retry', tostring(errCode), tostring(errMsg))
			item.retried = true
			DialWake(function() send(item) end)
			return
		end

		dbg('  -> %s %s', tostring(code), tostring(rbody or errMsg or ''))

		if (code == 401 or code == 403) and item.opts.auth ~= false then
			setToken(nil)
			setStatus('Pairing lost - run "Show Pairing PIN on Echo" again')
			pcall(C4.FireEvent, C4, 'Pairing Lost')
		elseif (code == nil) then
			setStatus('No response from %s', tostring(ip))
		elseif (code >= 200 and code < 300) then
			if (item.opts.auth ~= false) then setStatus('Connected') end
		elseif (code == 500 and rbody and rbody:find('Exception')) then
			-- The device often applies the key and still answers 500. Do not resend.
			dbg('device returned a Java exception; treating the key as delivered')
		end

		if (item.callback) then
			local ok, err = pcall(item.callback, code, rbody)
			if (not ok) then dbg('callback error: %s', tostring(err)) end
		end

		Driver.busy = false
		processQueue()
	end

	local t = newTransfer():OnDone(done)
	if (item.method == 'GET') then
		t:Get(url, headers)
	else
		t:Post(url, item.body, headers)
	end
end

processQueue = function()
	if (Driver.busy) then return end
	local item = table.remove(Driver.queue, 1)
	if (item == nil) then return end
	Driver.busy = true
	local ok, err = pcall(send, item)
	if (not ok) then
		dbg('request error: %s', tostring(err))
		Driver.busy = false
		processQueue()
	end
end

--------------------------------------------------------------------------------
-- Fire TV operations
--------------------------------------------------------------------------------

-- keyAction: nil = click, 'keyDown' / 'keyUp' = hold and release
function SendKey(action, keyAction, droppable)
	local body = ''
	if (keyAction) then body = string.format('{"keyActionType":"%s"}', keyAction) end
	Request('POST', '/v1/FireTV?action=' .. action, body, nil, { droppable = droppable })
end

function MediaPlayPause()
	Request('POST', '/v1/media?action=play', '')
end

-- direction: 'forward' or 'back'
function MediaScan(direction, keyAction)
	local body = string.format('{"direction":"%s","durationInSeconds":"%s","speed":"1"', direction, SCAN_SECONDS)
	if (keyAction) then
		body = body .. string.format(',"keyAction":{"keyActionType":"%s"}', keyAction)
	end
	Request('POST', '/v1/media?action=scan', body .. '}')
end

local lastLaunch = { pkg = nil, at = 0 }

function LaunchApp(pkg)
	pkg = tostring(pkg or ''):gsub('^%s+', ''):gsub('%s+$', '')
	if (pkg == '') then dbg('Launch App: no package given') return end
	if (lastLaunch.pkg == pkg and os.time() - lastLaunch.at < LAUNCH_DEDUPE_SEC) then
		dbg('Launch App %s: duplicate within %ds, ignored', pkg, LAUNCH_DEDUPE_SEC)
		return
	end
	lastLaunch = { pkg = pkg, at = os.time() }
	CancelPendingHome()
	dbg('launching %s', pkg)
	Request('POST', '/v1/FireTV/app/' .. pkg, '', function(code)
		if (code and code >= 200 and code < 300) then
			setStatus('Launched %s', pkg)
		elseif (code) then
			setStatus('Launch %s failed (HTTP %s)', pkg, tostring(code))
		end
	end)
end

function OpenFireTV()
	SendKey('home')
end

function OpenSettings()
	Request('POST', '/v1/FireTV/app/settings', '')
end

-- Type one or more characters into the focused text field, one at a time.
local function typeChars(text)
	for ch in string.gmatch(text, '.') do
		Request('POST', '/v1/FireTV/text', string.format('{"text":"%s"}', jsonEscape(ch)), nil, { droppable = false })
	end
end

--[[
	Send Text: fill the on-screen text field (search box etc.).
	Newer Fire OS mirrors the whole field with POST /v1/FireTV/keyboard while the
	keyboard is showing; older builds take one character at a time on /text.
]]
function SendText(text)
	text = tostring(text or '')
	if (text == '') then return end
	Request('GET', '/v1/FireTV/keyboard', '', function(code, body)
		local state = string.match(body or '', '"state"%s*:%s*"(.-)"')
		dbg('keyboard state: %s', tostring(state))
		if (code and code < 300 and (state == 'visible' or state == 'text')) then
			Request('POST', '/v1/FireTV/keyboard', string.format('{"text":"%s"}', jsonEscape(text)))
		else
			typeChars(text)
		end
	end)
end

function Sleep()
	SendKey('sleep')
end

--------------------------------------------------------------------------------
-- Power (always-on display)
--------------------------------------------------------------------------------

function CancelPendingHome()
	if (Driver.homeTimer) then
		Driver.homeTimer:Cancel()
		Driver.homeTimer = nil
		dbg('pending Fire TV home cancelled (an app is being launched)')
	end
end

local function setOn(on)
	Driver.isOn = on
	PersistData = PersistData or {}
	PersistData.isOn = on
	if (AlexaOnPower) then AlexaOnPower(on) end
end

function PowerOn()
	C4:SendToProxy(BINDING_PROXY, 'ON', {}, 'NOTIFY')
	setOn(true)
	if (Properties['On Power On'] ~= 'Open Fire TV') then return end
	-- Control4 sends ON before SET_INPUT. Delay the home key so that, when a
	-- mini-app is being selected, the app launch cancels it instead of racing it.
	CancelPendingHome()
	Driver.homeTimer = C4:SetTimer(HOME_DELAY_MS, function()
		Driver.homeTimer = nil
		OpenFireTV()
	end)
end

function PowerOff()
	CancelPendingHome()
	C4:SendToProxy(BINDING_PROXY, 'OFF', {}, 'NOTIFY')
	setOn(false)
	local mode = Properties['On Power Off']
	if (mode == 'Sleep (Alexa home screen)') then
		Sleep()
	elseif (mode == 'Fire TV Home') then
		OpenFireTV()
	end
end

--------------------------------------------------------------------------------
-- Pairing
--------------------------------------------------------------------------------

function PairStart()
	if (deviceIp() == nil) then setStatus('Set Device IP first') return end
	setStatus('Requesting PIN...')
	DialWake(function()
		local name = Properties['Pairing Name']
		if (name == nil or name == '') then name = 'Control4' end
		Request('POST', '/v1/FireTV/pin/display',
			string.format('{"friendlyName":"%s"}', jsonEscape(name)),
			function(code)
				if (code and code >= 200 and code < 300) then
					setStatus('Enter the PIN shown on the Echo in "Pairing PIN"')
				else
					setStatus('Could not show PIN (HTTP %s) - is Device IP right?', tostring(code))
				end
			end, { auth = false })
	end)
end

function SubmitPin(pin)
	pin = tostring(pin or ''):gsub('%s', '')
	if (pin == '') then return end
	setStatus('Verifying PIN...')
	Request('POST', '/v1/FireTV/pin/verify', string.format('{"pin":"%s"}', jsonEscape(pin)),
		function(code, body)
			local token = descriptionOf(body)
			if (code == 429) then
				setStatus('Too many attempts - wait, then show a new PIN')
			elseif (code and code >= 200 and code < 300 and token and token ~= '') then
				setToken(token)
				setStatus('Paired')
				pcall(C4.FireEvent, C4, 'Paired')
			else
				setStatus('Wrong or expired PIN - show a new PIN and try again')
			end
		end, { auth = false })
end

function Unpair()
	setToken(nil)
	setStatus('Unpaired')
end

--------------------------------------------------------------------------------
-- Mini apps (Universal Minidrivers bound to App 1-25)
--------------------------------------------------------------------------------

local function proxyDeviceId()
	local ok, id = pcall(function() return next(C4:GetBoundConsumerDevices(C4:GetDeviceID(), BINDING_PROXY) or {}) end)
	if (ok and id) then return id end
	local ok2, pid = pcall(C4.GetProxyDevices, C4)
	if (ok2) then return tonumber(pid) end
end

local function appVar(deviceId, name)
	for _, var in pairs(C4:GetDeviceVariables(deviceId) or {}) do
		if (var.name == name) then return var.value end
	end
end

local function appIdFor(deviceId)
	for _, key in ipairs(APP_ID_KEYS) do
		local v = appVar(deviceId, key)
		if (v ~= nil and v ~= '') then return v, key end
	end
end

-- Resolve the minidriver bound to an input to { id, key, name }.
local function miniAppOnInput(input)
	local proxyId = proxyDeviceId()
	if (proxyId == nil) then return nil, 'proxy not found' end
	local appProxyId = C4:GetBoundProviderDevice(proxyId, input)
	if (appProxyId == nil or appProxyId == 0) then return nil, 'nothing bound' end
	local appDeviceId = C4:GetBoundProviderDevice(appProxyId, BINDING_PROXY)
	if (appDeviceId == nil or appDeviceId == 0) then return nil, 'no protocol driver' end
	local id, key = appIdFor(appDeviceId)
	local name = appVar(appDeviceId, 'APP_NAME')
	if (id == nil) then return nil, 'no UM_AMAZON / UM_NV_SHIELD id (' .. tostring(name) .. ')' end
	return { id = id, key = key, name = name, proxy = appProxyId }
end

function RefreshMiniApps()
	MiniAppByProxy = {}
	local names = {}
	for input = MINIAPP_FIRST, MINIAPP_LAST do
		local ok, app = pcall(miniAppOnInput, input)
		if (ok and app) then
			MiniAppByProxy[app.proxy] = app
			names[#names + 1] = string.format('App %d: %s (%s)', input - MINIAPP_FIRST + 1,
				tostring(app.name), app.id)
		end
	end
	C4:UpdateProperty('Mini Apps', (#names > 0) and table.concat(names, ' | ') or 'none')
	PushUiStateDirty = true
	if (PushUiState) then pcall(PushUiState) end
	dbg('mini apps: %d', #names)
end

function SelectInput(input)
	C4:SendToProxy(BINDING_PROXY, 'INPUT_CHANGED', { INPUT = input }, 'NOTIFY')
	if (input == INPUT_FIRETV) then
		CancelPendingHome()
		OpenFireTV()
		return
	end
	if (input >= MINIAPP_FIRST and input <= MINIAPP_LAST) then
		local app, why = miniAppOnInput(input)
		if (app == nil) then
			setStatus('App %d: %s', input - MINIAPP_FIRST + 1, tostring(why))
			return
		end
		dbg('input %d -> %s (%s from %s)', input, tostring(app.name), app.id, app.key)
		LaunchApp(app.id)
		return
	end
	dbg('SET_INPUT %d: not a known input', input)
end

function ReselectRoomSource(roomId)
	if (Properties['Reselect Room Source'] ~= 'On') then return end
	local proxyId = proxyDeviceId()
	if (proxyId == nil) then return end
	C4:SetTimer(1000, function()
		C4:SendToDevice(tonumber(roomId), 'SELECT_VIDEO_DEVICE', { deviceid = proxyId })
	end)
end

function RegisterRooms()
	RoomIDs = C4:GetDevicesByC4iName('roomdevice.c4i') or {}
	for roomId, _ in pairs(RoomIDs) do
		C4:UnregisterVariableListener(roomId, ROOM_SELECTED_DEVICE)
		C4:RegisterVariableListener(roomId, ROOM_SELECTED_DEVICE)
	end
end

--------------------------------------------------------------------------------
-- Installed apps (to find package names)
--------------------------------------------------------------------------------

function ListApps()
	local function show(code, body)
		if (code == nil or code >= 300) then
			print('[EchoShow] app list not available (HTTP ' .. tostring(code) .. ')')
			return false
		end
		print('[EchoShow] ---- installed apps ----')
		local n = 0
		for obj in string.gmatch(body or '', '{[^{}]-"appId"[^{}]-}') do
			local id = string.match(obj, '"appId"%s*:%s*"(.-)"')
			local name = string.match(obj, '"name"%s*:%s*"(.-)"') or '?'
			if (id) then print(string.format('[EchoShow]   %-30s %s', name, id)) n = n + 1 end
		end
		print('[EchoShow] ---- ' .. n .. ' apps ----')
		return true
	end
	Request('GET', '/v1/FireTV/appsV2', '', function(code, body)
		if (not show(code, body)) then
			Request('GET', '/v1/FireTV/apps', '', show)
		end
	end)
end

function Diagnostics()
	print('[EchoShow] --- diagnostics ---')
	print('[EchoShow] Version   : ' .. DRIVER_VERSION)
	print('[EchoShow] Device IP : ' .. (deviceIp() and 'set' or 'not set'))
	print('[EchoShow] Paired    : ' .. tostring(getToken() ~= nil))
	print('[EchoShow] Queue     : ' .. #Driver.queue .. (Driver.busy and ' (busy)' or ''))
	RefreshMiniApps()
	print('[EchoShow] Mini apps : ' .. tostring(Properties['Mini Apps']))
	for input = MINIAPP_FIRST, MINIAPP_LAST do
		local ok, app, why = pcall(miniAppOnInput, input)
		if (ok and app == nil and why ~= 'nothing bound') then
			print(string.format('[EchoShow]   App %d: %s', input - MINIAPP_FIRST + 1, tostring(why)))
		end
	end
	print(EchoReport())
	Request('GET', '/v1/FireTV/status', '', function(code, body)
		print('[EchoShow] status    : HTTP ' .. tostring(code) .. ' ' .. tostring(body))
	end)
end

--------------------------------------------------------------------------------
-- Alexa cloud: volume, mute and Do Not Disturb (optional)
--
-- The Echo's speaker volume is not reachable through the local Fire TV service,
-- so volume, mute and Do Not Disturb use the Alexa web service. The Amazon
-- sign-in lives in the Alexa Account Agent (alexa_link.lua talks to it), and
-- the shared volume model is echo_volume.lua.
--
-- Upgrades from versions that signed in here: the driver keeps using its own
-- sign-in (alexa_account.lua) until an Alexa Account Agent is connected and
-- lists this Echo. It hands its sign-in to the agent when asked, and only
-- clears its own copy once the agent confirms. Fire TV control never needs
-- the agent.
--------------------------------------------------------------------------------

require('alexa_account')
require('alexa_link')
require('echo_volume')
require('echo_controls')

local function useVolumeCloud()
	return Properties['Volume Control'] == 'Alexa Cloud'
end
function useVolumeCloudPublic() return useVolumeCloud() end
local alexaStatus = AlexaStatus

-- The sign-in this driver still holds from before the account moved (or nil).
local function ownSignIn() return AlexaRefreshToken() end
function refreshTokenSet() return ownSignIn() ~= nil end

local function chosenLabel()
	local l = PersistData and PersistData.alexaDevice
	if (l == nil or l == '' or l == 'none') then return nil end
	return l
end

-- 'agent' (through the Alexa Account Agent), 'own' (this driver's old
-- sign-in, until the agent takes it over) or 'none'.
function AccountMode()
	if (AlexaLink.linked()) then return 'agent' end
	if (ownSignIn()) then return 'own' end
	return 'none'
end

local function accountText()
	local mode = AccountMode()
	if (mode == 'agent') then return 'Alexa Account Agent' end
	if (mode == 'own') then
		return AlexaLink.agentId() and 'This driver (moving to the Alexa Account Agent)'
			or 'This driver - add the Alexa Account Agent to move it there'
	end
	return 'None - add the Alexa Account Agent'
end

-- Settings that only matter when another setting turns them on are hidden
-- until it does (C4:SetPropertyAttribs: 0 shows, 1 hides). The old sign-in
-- settings show only while this driver still holds its own Amazon sign-in;
-- the Alexa volume settings only when Volume Control is Alexa Cloud.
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
local function hideOldSignInProperties()
	local own = (ownSignIn() ~= nil)
	local cloud = (Properties['Volume Control'] == 'Alexa Cloud')
	pcall(function() C4:SetPropertyAttribs('Alexa Refresh Token', 1) end)
	pcall(function() C4:SetPropertyAttribs('Alexa Region', own and 0 or 1) end)
	pcall(function() C4:SetPropertyAttribs('Volume Refresh', (own and cloud) and 0 or 1) end)
	pcall(function() C4:SetPropertyAttribs('Volume Step', cloud and 0 or 1) end)
	pcall(function() C4:SetPropertyAttribs('Volume Method', cloud and 0 or 1) end)
	pcall(function() C4:SetPropertyAttribs('Announcement Volume', (Properties['Use Announcement Volume'] == 'On') and 0 or 1) end)
end

AlexaHost.appName = 'Control4 Echo Show'
AlexaHost.log = function(msg) dbg('%s', msg) end

-- Own sign-in only: the device list arrived. Keep the chosen Echo; with none
-- chosen, take the first Echo Show.
AlexaHost.onDevices = function(list)
	if (AccountMode() == 'agent') then return #list > 0 end
	if (#list == 0) then
		C4:UpdatePropertyList('Alexa Device', 'none', 'none')
		return false
	end
	local labels = {}
	for _, d in ipairs(list) do labels[#labels + 1] = d.label end
	local want = chosenLabel()
	local pick, missing
	for _, d in ipairs(list) do
		if (want and d.label == want) then pick = d break end
	end
	if (pick == nil) then
		missing = want
		for _, d in ipairs(list) do
			if (d.family == 'KNIGHT') then pick = d break end
		end
		pick = pick or list[1]
	end
	PersistData = PersistData or {}
	PersistData.alexaDevice = pick.label
	Alexa.listing = true
	C4:UpdatePropertyList('Alexa Device', table.concat(labels, ','), pick.label)
	Alexa.listing = false
	if (missing) then dbg('alexa: "%s" is no longer on the account; using "%s"', missing, pick.label) end
	Alexa.deviceType = pick.deviceType
	Alexa.serial = pick.serial
	Alexa.deviceName = pick.name
	alexaStatus(missing and ('Connected - "' .. missing .. '" not found, using ' .. pick.label) or 'Connected')
	return true
end

local function volumePref() return Properties['Volume Method'] or 'Auto' end

local function publishMute(muted)
	PushUiStateDirty = true
	pcall(function() C4:SendToProxy(BINDING_PROXY, 'MUTE_CHANGED', { MUTE = muted and 'True' or 'False', OUTPUT = 4000 }, 'NOTIFY') end)
	EchoControls.onMute(muted)
	if (PushUiState) then pcall(PushUiState) end
end

local function publishLevel(level)
	PushUiStateDirty = true
	C4:UpdateProperty('Volume Level', tostring(level))
	pcall(function() C4:SendToProxy(BINDING_PROXY, 'VOLUME_LEVEL_CHANGED', { LEVEL = level, OUTPUT = 4000 }, 'NOTIFY') end)
	EchoControls.onLevel(level)
	if (PushUiState) then pcall(PushUiState) end
end

local viaAgent = AlexaLink.transport(volumePref, Alexa)

local EV = EchoVolume.new(Alexa, {
	send = function(kind, value, done)
		if (AccountMode() == 'agent') then return viaAgent.send(kind, value, done) end
		if (ownSignIn() == nil) then done(nil) return end
		AlexaApi.send(Alexa, kind, value, volumePref(), done)
	end,
	read = function(done)
		if (AccountMode() == 'agent') then return viaAgent.read(done) end
		if (ownSignIn() == nil) then done(nil) return end
		AlexaApi.readVolumes(function(map) done(map and Alexa.serial and map[Alexa.serial] or nil) end)
	end,
	readDnd = function(done)
		if (AccountMode() == 'agent') then return viaAgent.readDnd(done) end
		if (ownSignIn() == nil) then done(nil) return end
		AlexaApi.readDnd(function(map) if (map and Alexa.serial) then done(map[Alexa.serial]) else done(nil) end end)
	end,
	method = function()
		if (AccountMode() == 'agent') then return viaAgent.method() end
		return AlexaApi.method(Alexa, volumePref())
	end,
	status = function(msg) alexaStatus('%s', msg) end,
	dropSession = function() if (AccountMode() == 'own') then AlexaDropSession() end end,
	enabled = useVolumeCloud,
	ready = function() return AccountMode() ~= 'none' end,
	isOn = function() return Driver.isOn and true or false end,
	signingIn = AlexaSigningIn,
	onLevel = publishLevel,
	onMute = publishMute,
	onDnd = function(on) EchoControls.onDnd(on) end,
	stepSize = function() return Properties['Volume Step'] end,
	refreshSeconds = function()
		if (AccountMode() == 'agent') then return nil end -- the agent pushes readings
		return tonumber(string.match(Properties['Volume Refresh'] or '30 seconds', '^(%d+)'))
	end,
	log = function(msg) dbg('alexa: %s', msg) end,
})
EchoShowVolume = EV

function AlexaVolumeMethod() return EV and (AccountMode() == 'agent' and viaAgent.method() or AlexaApi.method(Alexa, volumePref())) end
function AlexaReadVolume(callback, force) EV.read(callback, force) end
function AlexaSetVolume(level, onDone) EV.setVolume(level, onDone) end
function AlexaStep(direction) EV.step(direction) end
function AlexaHoldStart(direction) EV.holdStart(direction) end
function AlexaHoldStop() EV.holdStop() end
function AlexaSetMute(on) EV.setMute(on) end
function AlexaMuteToggle() EV.muteToggle() end
function AlexaStartRefresh() EV.startRefresh() end
function AlexaStopRefresh() EV.stopRefresh() end
function AlexaOnPower(on) EV.onPower(on) end

function AlexaReset()
	EV.reset()
	Alexa.directRefused = nil
	AlexaForget()
	C4:UpdateProperty('Alexa Account', accountText())
	hideOldSignInProperties()
	local mode = AccountMode()
	if (mode == 'none') then
		if (AlexaLink.agentId() and AlexaLink.signedIn and chosenLabel() == nil) then
			alexaStatus('Choose this Echo Show in Alexa Device')
		elseif (AlexaLink.agentId() and AlexaLink.signedIn) then
			alexaStatus('"%s" is not on the Alexa Account Agent\'s account', chosenLabel())
		elseif (AlexaLink.agentId()) then
			alexaStatus('Waiting for the Alexa Account Agent to sign in')
		else
			alexaStatus('Volume and Do Not Disturb need the Alexa Account Agent')
		end
		return
	end
	if (mode == 'agent') then alexaStatus('Connected (Alexa Account Agent)') end
	if (useVolumeCloud()) then EV.read(nil, true) end
	EV.readDnd(nil, true)
	if (useVolumeCloud()) then EV.startRefresh() end
	if (not useVolumeCloud() and mode == 'own') then
		alexaStatus('Signed in - set Volume Control to Alexa Cloud to use it')
	end
end

-- Returns true when the command was a volume command handled here.
function HandleCloudVolume(cmd, params)
	if (not useVolumeCloud()) then return false end
	return EV.handle(cmd, params, function(level)
		pcall(function() C4:SendToProxy(BINDING_PROXY, 'VOLUME_LEVEL_CHANGED', { LEVEL = level, OUTPUT = 4000 }, 'NOTIFY') end)
	end)
end

-- The agent sent its device list and status.
local function onAgentDevices(p)
	local before = Alexa.accountMode
	local want = chosenLabel()
	-- Hand-over: the agent is connected and lists this Echo, so it can take
	-- over. Only now is this driver's own copy of the sign-in cleared.
	if (ownSignIn() and AlexaLink.signedIn and AlexaLink.connected and want and AlexaLink.labels[want]) then
		C4:UpdateProperty('Alexa Refresh Token', '')
		PersistData = PersistData or {}
		PersistData.accountMoved = true
		print('[EchoShow] The Amazon sign-in now lives in the Alexa Account Agent; this driver\'s copy was cleared')
	end
	if (AccountMode() ~= 'own') then
		local labels = AlexaLink.labelList or {}
		local list = table.concat(labels, ',')
		if (want and not AlexaLink.labels[want]) then list = (list ~= '' and (list .. ',') or '') .. want end
		if (list == '') then list = 'none' end
		Alexa.listing = true
		C4:UpdatePropertyList('Alexa Device', list, want or 'none')
		Alexa.listing = false
	end
	local mode = AccountMode()
	Alexa.accountMode = mode
	if (mode ~= before) then
		AlexaReset()
	else
		C4:UpdateProperty('Alexa Account', accountText())
	end
end

AlexaLink.setup({
	label = chosenLabel,
	helloExtra = function() return { HAS_SIGNIN = ownSignIn() and 'Yes' or 'No', DND_BYPASS = (Properties['DND Bypass'] == 'On') and 'Yes' or 'No', ANN_VOL = AnnVolParam() } end,
	onDevices = onAgentDevices,
	onState = function(entry, dnd)
		if (AccountMode() ~= 'agent') then return end
		if (entry and useVolumeCloud()) then EV.applyReading(entry, false) end
		if (dnd ~= nil) then EV.applyDnd(dnd, false) end
	end,
	log = function(m) dbg('%s', m) end,
})

function AlexaAgentHello()
	AlexaLink.hello()
	C4:UpdateProperty('Alexa Account', accountText())
end

-- The Alexa Account Agent asks for the sign-in this driver still holds. Only
-- answered for a device running the agent's driver file.
function ShareSignIn(params)
	local agent = tonumber(params and params.AGENT_ID)
	local token = ownSignIn()
	if (agent == nil or token == nil) then return end
	local agents = C4:GetDevicesByC4iName(AlexaLink.AGENT_FILE) or {}
	if (agents[agent] == nil) then dbg('sign-in share refused: %s is not an Alexa Account Agent', tostring(agent)) return end
	C4:SendToDevice(agent, 'ALEXA_SHARE_TOKEN', { TOKEN = token, REGION = Properties['Alexa Region'] or 'amazon.com' })
	dbg('sign-in handed to the Alexa Account Agent')
end

--------------------------------------------------------------------------------
-- Echo Show Remote: tabbed remote (Remote, Search, Apps) in Navigator
--
-- www/search/index.html opens from the remote tile (uibutton web view). It sends
-- ECHO_UI {ACTION, KEY, DIR, TEXT, PKG} with C4.sendCommand (async, to the
-- protocol), which arrives in ExecuteCommand. The driver answers with
-- C4:SendDataToUI('ECHO_UI', {STATE = base64(json)}).
--------------------------------------------------------------------------------

local UI_KEYS = {
	home = true, back = true, menu = true, select = true, backspace = true, epg = true,
	volume_up = true, volume_down = true, mute = true,
	dpad_up = true, dpad_down = true, dpad_left = true, dpad_right = true,
}

local function jq(s)
	s = tostring(s == nil and '' or s)
	s = s:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n'):gsub('\r', '\\r'):gsub('\t', '\\t')
	return '"' .. s .. '"'
end

local lastUiStatus
function PushUiState(force)
	local status = Properties['Status'] or ''
	if (not force and status == lastUiStatus and not PushUiStateDirty) then return end
	lastUiStatus = status
	PushUiStateDirty = false
	local apps = {}
	local list = {}
	for _, app in pairs(MiniAppByProxy or {}) do list[#list + 1] = app end
	table.sort(list, function(a, b) return (a.input or 0) < (b.input or 0) end)
	for _, app in ipairs(list) do
		apps[#apps + 1] = '{"name":' .. jq(app.name or app.id) .. ',"pkg":' .. jq(app.id) .. '}'
	end
	local vol = (Alexa and Alexa.shown) and tostring(Alexa.shown) or ''
	local json = '{"status":' .. jq(status) ..
		',"volumeMode":' .. jq(Properties['Volume Control'] or 'Off') ..
		',"volume":' .. jq(vol) ..
		',"muted":' .. ((Alexa and Alexa.muted) and 'true' or 'false') ..
		',"apps":[' .. table.concat(apps, ',') .. ']}'
	pcall(function() C4:SendDataToUI('ECHO_UI', { STATE = C4:Base64Encode(json) }) end)
end

function HandleUi(p)
	p = p or {}
	local act = tostring(p.ACTION or '')
	if (act == 'state') then PushUiState(true) return end
	if (act == 'key' or act == 'down' or act == 'up') then
		local key = tostring(p.KEY or '')
		if (not UI_KEYS[key]) then dbg('ECHO_UI: key %s not allowed', key) return end
		if (act == 'key') then SendKey(key, nil, true)
		else SendKey(key, act == 'down' and 'keyDown' or 'keyUp') end
	elseif (act == 'play') then MediaPlayPause()
	elseif (act == 'scan') then MediaScan(p.DIR == 'back' and 'back' or 'forward')
	elseif (act == 'settings') then OpenSettings()
	elseif (act == 'sleep') then Sleep()
	elseif (act == 'open_firetv') then OpenFireTV()
	elseif (act == 'text') then SendText(p.TEXT)
	elseif (act == 'launch') then
		local pkg = tostring(p.PKG or '')
		if (pkg:match('^[%w%._]+$')) then LaunchApp(pkg) else dbg('ECHO_UI: bad package %s', pkg) end
	elseif (act == 'vol_up' or act == 'vol_down' or act == 'mute') then
		local mode = Properties['Volume Control']
		if (mode == 'Alexa Cloud') then
			if (act == 'mute') then AlexaMuteToggle() else AlexaStep(act == 'vol_up' and 1 or -1) end
		elseif (mode == 'Fire TV Key') then
			SendKey(act == 'mute' and 'mute' or (act == 'vol_up' and 'volume_up' or 'volume_down'))
		end
	else
		dbg('ECHO_UI: unknown action %s', act)
	end
end

-- The remote tile was opened in a room: make the Echo Show that room's source
-- (unless it already is), so the remote controls what is on screen.
function HandleTileSelect(p)
	p = p or {}
	if (Properties['Remote Tile Selects Echo Show'] == 'Off') then return end
	local roomId
	for _, k in ipairs({ 'Device ID', 'DEVICE_ID', 'DEVICEID', 'ROOM_ID', 'ROOMID', 'Room ID', 'idRoom' }) do
		roomId = roomId or tonumber(p[k])
	end
	if (roomId == nil) then
		-- fall back to any numeric parameter that is one of the project's rooms
		local rooms = C4:GetDevicesByC4iName('roomdevice.c4i') or {}
		for _, v in pairs(p) do
			local n = tonumber(v)
			if (n and rooms[n]) then roomId = n break end
		end
	end
	if (roomId == nil) then dbg('tile SELECT without a room id') return end
	local tvProxy = proxyDeviceId()
	if (tvProxy == nil) then return end
	local current = tonumber(C4:GetDeviceVariable(roomId, ROOM_SELECTED_DEVICE) or '') or 0
	if (current == tvProxy) then
		dbg('tile opened in room %s; Echo Show already its source', tostring(roomId))
		return
	end
	dbg('tile opened in room %s; selecting the Echo Show as its source', tostring(roomId))
	C4:SendToDevice(roomId, 'SELECT_VIDEO_DEVICE', { deviceid = tvProxy })
end

--------------------------------------------------------------------------------
-- Proxy commands
--------------------------------------------------------------------------------

local NAV = {
	UP = 'dpad_up', DOWN = 'dpad_down', LEFT = 'dpad_left', RIGHT = 'dpad_right',
	ENTER = 'select', OK = 'select', SELECT = 'select',
	CANCEL = 'back', BACK = 'back', RECALL = 'back', EXIT = 'home',
}

local VOLUME = {
	PULSE_VOL_UP = 'volume_up', PULSE_VOL_DOWN = 'volume_down',
	VOLUME_UP = 'volume_up', VOLUME_DOWN = 'volume_down',
	MUTE_TOGGLE = 'mute', MUTE_ON = 'mute', MUTE_OFF = 'mute',
}

local BUTTON_PROPERTY = {
	MENU = 'MENU Button', GUIDE = 'GUIDE Button', INFO = 'INFO Button',
	PROGRAM_A = 'Red Button', PROGRAM_B = 'Green Button',
	PROGRAM_C = 'Yellow Button', PROGRAM_D = 'Blue Button',
	STAR = 'STAR Button', POUND = 'POUND Button',
}

-- Choices offered for every assignable button (driver.xml lists the same names).
local BUTTON_CHOICES = {
	['Home']             = function() SendKey('home') end,
	['Back']             = function() SendKey('back') end,
	['Menu']             = function() SendKey('menu') end,
	['Guide']            = function() SendKey('epg') end,
	['Backspace']        = function() SendKey('backspace') end,
	['Play/Pause']       = function() MediaPlayPause() end,
	['Fire TV Settings'] = function() OpenSettings() end,
	['Open Fire TV']     = function() OpenFireTV() end,
	['Sleep']            = function() Sleep() end,
}

local function handleProxyCommand(cmd, params)
	if (cmd == 'ON' or cmd == 'SELECT_SOURCE') then PowerOn() return end
	if (cmd == 'OFF' or cmd == 'ROOM_OFF') then PowerOff() return end
	if (cmd == 'SET_INPUT') then SelectInput(tonumber(params.INPUT) or 0) return end

	if (cmd == 'SET_DEFAULT_INPUT') then Driver.defaultInput = tonumber(params.INPUT) return end
	if (cmd == 'GET_DEFAULT_INPUT') then
		C4:SendToProxy(BINDING_PROXY, 'DEFAULT_INPUT', { INPUT = Driver.defaultInput or INPUT_FIRETV }, 'NOTIFY')
		return
	end

	-- Navigation: tap, or START_/STOP_ for press-and-hold (the Echo repeats).
	if (NAV[cmd]) then SendKey(NAV[cmd], nil, true) return end
	local hold = string.match(cmd, '^START_(.+)$')
	if (hold and NAV[hold]) then SendKey(NAV[hold], 'keyDown') return end
	local release = string.match(cmd, '^STOP_(.+)$')
	if (release and NAV[release]) then SendKey(NAV[release], 'keyUp') return end
	if (string.match(cmd, '^END_')) then return end -- release of a tap already sent

	if (BUTTON_PROPERTY[cmd]) then
		local fn = BUTTON_CHOICES[Properties[BUTTON_PROPERTY[cmd]] or '']
		if (fn) then fn() end
		return
	end

	-- Number buttons type digits into the focused text field.
	local digit = string.match(cmd, '^NUMBER_(%d)$')
	if (digit) then
		if (Properties['Number Buttons'] ~= 'Do Nothing') then typeChars(digit) end
		return
	end

	-- Transport
	if (cmd == 'PLAY' or cmd == 'PAUSE' or cmd == 'PLAYPAUSE') then MediaPlayPause() return end
	if (cmd == 'SCAN_FWD' or cmd == 'SKIP_FWD') then MediaScan('forward') return end
	if (cmd == 'SCAN_REV' or cmd == 'SKIP_REV') then MediaScan('back') return end
	if (cmd == 'START_SCAN_FWD') then MediaScan('forward', 'keyDown') return end
	if (cmd == 'STOP_SCAN_FWD') then MediaScan('forward', 'keyUp') return end
	if (cmd == 'START_SCAN_REV') then MediaScan('back', 'keyDown') return end
	if (cmd == 'STOP_SCAN_REV') then MediaScan('back', 'keyUp') return end

	-- Volume (the Echo's own speaker): Alexa cloud, or Fire TV volume keys
	if (HandleCloudVolume(cmd, params)) then return end
	if (Properties['Volume Control'] == 'Fire TV Key') then
		if (VOLUME[cmd]) then SendKey(VOLUME[cmd], nil, true) return end
		if (cmd == 'START_VOL_UP') then SendKey('volume_up', 'keyDown') return end
		if (cmd == 'STOP_VOL_UP') then SendKey('volume_up', 'keyUp') return end
		if (cmd == 'START_VOL_DOWN') then SendKey('volume_down', 'keyDown') return end
		if (cmd == 'STOP_VOL_DOWN') then SendKey('volume_down', 'keyUp') return end
	end

	if (cmd == 'POWER') then Sleep() return end
	dbg('proxy command not mapped: %s', cmd)
end

function ReceivedFromProxy(idBinding, strCommand, tParams)
	tParams = tParams or {}
	strCommand = strCommand or ''
	if (strCommand == 'PASSTHROUGH') then
		strCommand = tParams.PASSTHROUGH_COMMAND or ''
	end
	recordCommand(strCommand, tParams)
	if (EchoControls.received(idBinding, strCommand, tParams)) then return end
	if (idBinding == BINDING_TILE) then
		if (strCommand == 'SELECT') then pcall(HandleTileSelect, tParams) end
		return
	end
	if (idBinding ~= BINDING_PROXY) then return end
	local ok, err = pcall(handleProxyCommand, strCommand, tParams)
	if (not ok) then dbg('error handling %s: %s', strCommand, tostring(err)) end
end

--------------------------------------------------------------------------------
-- Actions, programming commands, properties
--------------------------------------------------------------------------------

function ExecuteCommand(strCommand, tParams)
	tParams = tParams or {}
	if (strCommand == 'LUA_ACTION' and tParams.ACTION) then
		strCommand = tParams.ACTION
	end
	if (strCommand == 'PAIR_START') then PairStart()
	elseif (strCommand == 'UNPAIR') then Unpair()
	elseif (strCommand == 'OPEN_FIRETV' or strCommand == 'Open Fire TV') then OpenFireTV()
	elseif (strCommand == 'OPEN_SETTINGS' or strCommand == 'Open Fire TV Settings') then OpenSettings()
	elseif (strCommand == 'Send Text') then SendText(tParams.Text)
	elseif (strCommand == 'SLEEP' or strCommand == 'Sleep') then Sleep()
	elseif (strCommand == 'LIST_APPS') then ListApps()
	elseif (strCommand == 'REFRESH_MINIAPPS') then RefreshMiniApps()
	elseif (strCommand == 'DIAGNOSTICS') then Diagnostics()
	elseif (strCommand == 'ECHO_UI') then HandleUi(tParams)
	elseif (strCommand == 'ALEXA_SHARE_REQUEST') then ShareSignIn(tParams)
	elseif (AlexaLink.handle(strCommand, tParams)) then -- messages from the Alexa Account Agent
	elseif (EchoControls.execute(strCommand, tParams)) then -- Do Not Disturb, Mute, Volume Up/Down
	elseif (strCommand == 'ALEXA_TEST') then
		AlexaReset()
		AlexaAgentHello()
		AlexaReadVolume(function(v) print('[EchoShow] Alexa volume: ' .. tostring(v)) end, true)
	elseif (strCommand == 'Set Volume') then
		if (Properties['Volume Control'] == 'Alexa Cloud') then AlexaSetVolume(tParams.Level)
		else dbg('Set Volume needs Volume Control = Alexa Cloud') end
	elseif (strCommand == 'Launch App') then LaunchApp(tParams.Package)
	elseif (strCommand == 'Send Key') then
		if (tParams.Key and tParams.Key ~= '') then SendKey(tParams.Key) end
	else
		dbg('unhandled command: %s', tostring(strCommand))
	end
end

function OnPropertyChanged(strProperty)
	local value = Properties[strProperty]
	if (strProperty == 'Volume Control') then hideOldSignInProperties() end
	if (strProperty == 'Use Announcement Volume') then hideOldSignInProperties() end
	if (strProperty == 'DND Bypass' or strProperty == 'Announcement Volume' or strProperty == 'Use Announcement Volume') then pcall(AlexaLink.hello) end
	if (strProperty == 'Debug Mode') then
		SetDebug(value)
	elseif (strProperty == 'Pairing PIN') then
		if (value and value ~= '') then
			C4:UpdateProperty('Pairing PIN', '') -- single use
			SubmitPin(value)
		end
	elseif (strProperty == 'Volume Control' or strProperty == 'Alexa Refresh Token'
		or strProperty == 'Alexa Region') then
		AlexaReset()
	elseif (strProperty == 'Volume Refresh') then
		AlexaStartRefresh()
	elseif (strProperty == 'Volume Method') then
		Alexa.directRefused = nil
	elseif (EchoControls.onPropertyChanged(strProperty)) then -- keypad LED colours
	elseif (strProperty == 'Alexa Device') then
		-- A choice from the list (not the driver refilling it): switch device.
		if (not (Alexa and Alexa.listing) and value and value ~= '' and value ~= 'none'
			and (PersistData == nil or value ~= PersistData.alexaDevice)) then
			PersistData = PersistData or {}
			PersistData.alexaDevice = value
			AlexaReset()
			AlexaAgentHello()
		end
	elseif (strProperty == 'Device IP') then
		Driver.queue = {}
		Driver.busy = false
		if (deviceIp() and getToken()) then setStatus('Ready') end
	end
end

--------------------------------------------------------------------------------
-- Lifecycle
--------------------------------------------------------------------------------

function OnDriverInit()
	C4:UpdateProperty('Debug Mode', 'Off') -- always start Off: debug slows the controller
	SetDebug('Off')
	pcall(function() C4:RegisterSystemEvent(C4SystemEvents.OnPIP, 0) end)
end

-- Text report for Print Diagnostics and the Driver Hub. No IP, token, serial or account details.
function EchoReport()
	local lines = {
		'Echo Show with FireTV ' .. DRIVER_VERSION,
		'Status          : ' .. tostring(Properties['Status']),
		'Device IP set   : ' .. tostring(deviceIp() ~= nil),
		'Paired          : ' .. tostring(getToken() ~= nil),
		'Room on         : ' .. tostring(Driver.isOn),
		'Volume Control  : ' .. tostring(Properties['Volume Control']),
		'Volume Refresh  : ' .. tostring(Properties['Volume Refresh']),
		'Alexa Status    : ' .. tostring(Properties['Alexa Status']),
		'Alexa account   : ' .. tostring(Properties['Alexa Account']),
		'Account agent   : ' .. tostring(Properties['Alexa Account Agent']),
		'Own sign-in kept: ' .. (((Properties['Alexa Refresh Token'] or '') ~= '') and 'yes' or 'no'),
		'Volume shown    : ' .. tostring(Alexa.shown) .. (Alexa.muted and ' (muted)' or ''),
		'Volume on Echo  : ' .. tostring(Alexa.volume),
		'Volume method   : ' .. tostring(AlexaVolumeMethod and AlexaVolumeMethod()),
		'Do Not Disturb  : ' .. tostring(Properties['Do Not Disturb']),
		'Waiting to send : ' .. tostring(Alexa.target) .. (Alexa.setting and ' (sending)' or '') .. (Alexa.cooling and ' (pausing)' or ''),
		'Holding         : ' .. tostring(Alexa.holdDir ~= nil),
		'Mini apps       : ' .. tostring(Properties['Mini Apps']),
		'Last commands   : ' .. tostring(Properties['Last Commands Received']),
	}
	return table.concat(lines, '\n')
end

local function addonsSetup()
	pcall(function()
		HubReporter.Setup({
			name = 'Echo Show with FireTV',
			version = DRIVER_VERSION,
			actions = {
				{ id = 'echo_report', label = 'Echo Show Report', readonly = true,
					description = 'Pairing, power, mini apps and the cloud volume state (no addresses or account details)',
					run = function() return EchoReport() end },
				{ id = 'volume_read', label = 'Read Echo Volume', readonly = true,
					description = 'Reads the Echo volume from Amazon now and reports it',
					run = function(_, ctx)
						if (not useVolumeCloudPublic()) then return 'Volume Control is not Alexa Cloud' end
						AlexaReadVolume(function(v) HubReporter.ActionResult(ctx, 'Echo volume: ' .. tostring(v), v ~= nil) end, true)
						return nil
					end },
			},
			state = function()
				return { status = Properties['Status'], volume = Alexa.shown, muted = Alexa.muted and true or false, dnd = Properties['Do Not Disturb'],
					alexa = Properties['Alexa Status'], on = Driver.isOn and true or false }
			end,
		})
	end)
	pcall(function()
		TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) dbg('updater: %s', tostring(m)) end })
	end)
end

function OnDriverLateInit()
	pcall(MigrateAnnouncementVolume)
	C4:UpdateProperty('Paired', getToken() and 'Yes' or 'No')
	Driver.isOn = not (PersistData and PersistData.isOn == false)
	addonsSetup()
	EchoControls.setup({
		state = Alexa, volume = EchoShowVolume,
		canDnd = function() return AccountMode() ~= 'none' end,
		canVolume = function() return Properties['Volume Control'] == 'Alexa Cloud' end,
		log = function(m) dbg('%s', m) end,
	})
	RegisterRooms()
	RefreshMiniApps()
	Alexa.accountMode = AccountMode()
	AlexaReset()
	AlexaAgentHello()
	-- the agent may load after this driver: say hello again shortly
	Driver.helloRetry = C4:SetTimer(15000, function()
		Driver.helloRetry = nil
		if (AccountMode() ~= 'agent') then AlexaAgentHello() end
	end)
	if (deviceIp() == nil) then
		setStatus('Set Device IP')
	elseif (getToken() == nil) then
		setStatus('Not paired - run "Show Pairing PIN on Echo"')
	else
		setStatus('Ready')
	end
end

function OnDriverDestroyed()
	pcall(function() C4:UnregisterSystemEvent(C4SystemEvents.OnPIP, 0) end)
	if (DebugTimer) then DebugTimer:Cancel() end
	CancelPendingHome()
	pcall(AlexaHoldStop)
	pcall(AlexaStopRefresh)
	if (Driver.helloRetry) then Driver.helloRetry:Cancel() end
	pcall(AlexaLink.bye)
end

function OnSystemEvent(event)
	local name = string.match(tostring(event), '.-name="(.-)"')
	if (name == 'OnPIP') then
		RegisterRooms()
		RefreshMiniApps()
	end
end

function OnBindingChanged(idBinding, strClass, bIsBound)
	EchoControls.onBindingChanged(idBinding, bIsBound)
	RefreshMiniApps()
end

-- Fallback for when SET_INPUT does not arrive: a room selected one of our mini apps.
function OnWatchedVariableChanged(idDevice, idVariable, strValue)
	if (idVariable ~= ROOM_SELECTED_DEVICE) then return end
	local app = MiniAppByProxy and MiniAppByProxy[tonumber(strValue) or 0]
	if (app) then
		dbg('room %s selected mini app %s', tostring(idDevice), tostring(app.name))
		LaunchApp(app.id)
		ReselectRoomSource(idDevice)
	end
end

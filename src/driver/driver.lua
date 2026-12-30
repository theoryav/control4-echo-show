--[[
	Echo Show (Fire TV) - THEORY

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
	optionally goes through the Alexa cloud (Volume Control = Alexa Cloud).

	Manufacturer: THEORY   Creator: Steven Stogrin
]]

DRIVER_VERSION = '2026.12.30.1'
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
-- Alexa cloud volume (optional)
--
-- The Echo's speaker volume is not reachable through the local Fire TV service,
-- so this uses the unofficial Alexa web API:
--   1. refresh token (Atnr|...) -> session cookies   POST api.<amazon>/ap/exchangetoken/cookies
--   2. csrf cookie                                   GET  <alexa>/api/language
--   3. customer id                                   GET  <alexa>/api/users/me
--   4. device type + serial                          GET  <alexa>/api/devices-v2/device
--   5. current volume                                GET  <alexa>/api/devices/deviceType/dsn/audio/v1/allDeviceVolumes
--   6. set volume / mute                             POST <alexa>/api/devices/type/dsn/audio/v2/speakerVolume[/mute]
--      (or, as a fallback, a one-step routine)       POST <alexa>/api/behaviors/preview (Alexa.DeviceControls.Volume)
-- Amazon does not document this; it can change without notice.
--------------------------------------------------------------------------------

local REGIONS = {
	['amazon.com']    = { alexa = 'pitangui.amazon.com',  locale = 'en-US' },
	['amazon.ca']     = { alexa = 'alexa.amazon.ca',      locale = 'en-CA' },
	['amazon.co.uk']  = { alexa = 'alexa.amazon.co.uk',   locale = 'en-GB' },
	['amazon.com.au'] = { alexa = 'alexa.amazon.com.au',  locale = 'en-AU' },
	['amazon.de']     = { alexa = 'alexa.amazon.de',      locale = 'de-DE' },
}
local SESSION_LIFETIME = 20 * 60 * 60
local VOLUME_DEBOUNCE_MS = 350
local BROWSER = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Control4-EchoShow/1.0'

Alexa = Alexa or { jar = {}, queue = {}, busy = false, pendingSteps = 0 }

-- Minimal JSON decoder (objects, arrays, strings, numbers, true/false/null).
local function jsonDecode(s)
	local pos = 1
	local function ws() pos = string.find(s, '[^%s]', pos) or (#s + 1) end
	local value
	local function str()
		pos = pos + 1
		local out = {}
		while true do
			local c = string.sub(s, pos, pos)
			if (c == '') then error('unterminated string') end
			if (c == '"') then pos = pos + 1 break end
			if (c == '\\') then
				local e = string.sub(s, pos + 1, pos + 1)
				local map = { n = '\n', t = '\t', r = '\r', b = '\b', f = '\f' }
				if (e == 'u') then
					local code = tonumber(string.sub(s, pos + 2, pos + 5), 16) or 63
					out[#out + 1] = code < 128 and string.char(code) or '?'
					pos = pos + 6
				else
					out[#out + 1] = map[e] or e
					pos = pos + 2
				end
			else
				out[#out + 1] = c
				pos = pos + 1
			end
		end
		return table.concat(out)
	end
	value = function()
		ws()
		local c = string.sub(s, pos, pos)
		if (c == '{') then
			pos = pos + 1
			local t = {}
			ws()
			if (string.sub(s, pos, pos) == '}') then pos = pos + 1 return t end
			while true do
				ws()
				local k = str()
				ws(); pos = pos + 1 -- :
				t[k] = value()
				ws()
				local d = string.sub(s, pos, pos); pos = pos + 1
				if (d == '}') then return t end
			end
		elseif (c == '[') then
			pos = pos + 1
			local t = {}
			ws()
			if (string.sub(s, pos, pos) == ']') then pos = pos + 1 return t end
			while true do
				t[#t + 1] = value()
				ws()
				local d = string.sub(s, pos, pos); pos = pos + 1
				if (d == ']') then return t end
			end
		elseif (c == '"') then
			return str()
		elseif (string.sub(s, pos, pos + 3) == 'true') then pos = pos + 4 return true
		elseif (string.sub(s, pos, pos + 4) == 'false') then pos = pos + 5 return false
		elseif (string.sub(s, pos, pos + 3) == 'null') then pos = pos + 4 return nil
		else
			local num = string.match(s, '^-?%d+%.?%d*[eE]?[-+]?%d*', pos)
			if (num == nil or num == '') then error('bad json at ' .. pos) end
			pos = pos + #num
			return tonumber(num)
		end
	end
	local ok, result = pcall(value)
	if (ok) then return result end
	return nil
end
AlexaJsonDecode = jsonDecode

local function urlencode(s)
	return (tostring(s):gsub('[^%w%-%._~]', function(c) return string.format('%%%02X', string.byte(c)) end))
end

local function region()
	local r = Properties['Alexa Region'] or 'amazon.com'
	return r, REGIONS[r] or REGIONS['amazon.com']
end

local function alexaStatus(fmt, ...)
	local ok, msg = pcall(string.format, fmt, ...)
	msg = ok and msg or tostring(fmt)
	C4:UpdateProperty('Alexa Status', msg)
	dbg('alexa: %s', msg)
	-- the Alexa Sign-in tab in Composer listens for this
	pcall(function()
		local signed = (Properties['Alexa Refresh Token'] or '') ~= ''
		C4:SendDataToUI('ALEXA_SIGNIN', { STATUS = msg, SIGNED_IN = signed and 'Yes' or 'No' })
	end)
end
function AlexaPushStatus()
	alexaStatus('%s', Properties['Alexa Status'] or 'Not used')
end

local function cookieHeader()
	local parts = {}
	for k, v in pairs(Alexa.jar) do parts[#parts + 1] = k .. '=' .. v end
	table.sort(parts)
	return table.concat(parts, '; ')
end

local function absorbSetCookies(responses)
	for _, resp in ipairs(responses or {}) do
		for name, val in pairs(resp.headers or {}) do
			if (string.lower(name) == 'set-cookie') then
				local list = (type(val) == 'table') and val or { val }
				for _, line in ipairs(list) do
					local k, v = string.match(tostring(line), '^%s*([^=;%s]+)=([^;]*)')
					if (k) then Alexa.jar[k] = v end
				end
			end
		end
	end
end

local function useVolumeCloud()
	return Properties['Volume Control'] == 'Alexa Cloud'
end

local function refreshToken()
	local t = Properties['Alexa Refresh Token'] or ''
	t = t:gsub('^%s+', ''):gsub('%s+$', '')
	if (t == '') then return nil end
	return t
end
function refreshTokenSet() return refreshToken() ~= nil end
function useVolumeCloudPublic() return useVolumeCloud() end

-- Generic Alexa web request (serial).
local alexaProcess
local function alexaRequest(method, url, body, headers, callback)
	table.insert(Alexa.queue, { method = method, url = url, body = body or '', headers = headers or {}, callback = callback })
	alexaProcess()
end

local ALEXA_WATCHDOG_MS = 25000

local function alexaFinish(item)
	if (Alexa.current ~= item) then return end -- already finished (watchdog or late reply)
	Alexa.current = nil
	if (Alexa.watchdog) then Alexa.watchdog:Cancel() Alexa.watchdog = nil end
	Alexa.busy = false
	alexaProcess()
end

alexaProcess = function()
	if (Alexa.busy) then return end
	local item = table.remove(Alexa.queue, 1)
	if (item == nil) then return end
	Alexa.busy = true
	Alexa.current = item
	dbg('alexa %s %s', item.method, item.url)

	-- Whatever happens to this request, the queue moves on.
	Alexa.watchdog = C4:SetTimer(ALEXA_WATCHDOG_MS, function()
		Alexa.watchdog = nil
		if (Alexa.current == item) then
			dbg('alexa request timed out without a reply: %s', item.url)
			if (item.callback) then pcall(item.callback, nil, nil, {}) end
			alexaFinish(item)
		end
	end)

	local started = pcall(function()
		local t = C4:url()
			:SetOption('fail_on_error', false)
			:SetOption('connect_timeout', 5)
			:SetOption('timeout', 15)
		pcall(function() t:SetOptions({ response_headers_duplicates = true }) end)
		t:OnDone(function(_, responses, errCode, errMsg)
			if (Alexa.current ~= item) then return end
			local code, body
			local ok, err = pcall(function()
				absorbSetCookies(responses)
				local resp = responses and responses[#responses]
				code = resp and resp.code
				body = resp and resp.body
				dbg('alexa  -> %s %s', tostring(code), tostring(errMsg or ''))
			end)
			if (not ok) then dbg('alexa reply error: %s', tostring(err)) end
			if (item.callback) then
				local ok2, err2 = pcall(item.callback, code, body, responses)
				if (not ok2) then dbg('alexa callback error: %s', tostring(err2)) end
			end
			alexaFinish(item)
		end)
		if (item.method == 'GET') then t:Get(item.url, item.headers)
		else t:Post(item.url, item.body, item.headers) end
	end)
	if (not started) then
		dbg('alexa request could not start: %s', item.url)
		if (item.callback) then pcall(item.callback, nil, nil, {}) end
		alexaFinish(item)
	end
end

local function webHeaders(json)
	local amazon = region()
	local h = {
		['User-Agent'] = BROWSER,
		['Referer'] = 'https://alexa.' .. amazon .. '/spa/index.html',
		['Origin'] = 'https://alexa.' .. amazon,
		['Cookie'] = cookieHeader(),
		['Accept'] = 'application/json',
	}
	if (Alexa.jar.csrf) then h['csrf'] = Alexa.jar.csrf end
	if (json) then h['Content-Type'] = 'application/json; charset=UTF-8' end
	return h
end

local function alexaBase()
	local _, r = region()
	return 'https://' .. r.alexa
end

-- Step 1-4: build a session and find the device. callback(ok)
local function alexaConnect(callback)
	local token = refreshToken()
	if (token == nil) then
		alexaStatus('Not signed in - run "Alexa: Create Sign-in Link"')
		callback(false)
		return
	end
	local amazon = region()
	Alexa.jar = {}
	Alexa.session = nil
	alexaStatus('Signing in...')
	local form = 'app_name=Amazon%20Alexa&requested_token_type=auth_cookies&domain=www.' .. amazon ..
		'&source_token_type=refresh_token&source_token=' .. urlencode(token)
	alexaRequest('POST', 'https://api.' .. amazon .. '/ap/exchangetoken/cookies', form, {
		['Content-Type'] = 'application/x-www-form-urlencoded',
		['x-amzn-identity-auth-domain'] = 'api.' .. amazon,
		['User-Agent'] = BROWSER,
	}, function(code, body)
		local data = jsonDecode(body or '')
		local cookies = data and data.response and data.response.tokens and data.response.tokens.cookies
		if (code ~= 200 or type(cookies) ~= 'table') then
			alexaStatus('Sign-in failed (HTTP %s) - check the token and Alexa Region', tostring(code))
			callback(false)
			return
		end
		for _, list in pairs(cookies) do
			for _, c in ipairs(list) do
				if (c.Name and c.Value) then Alexa.jar[c.Name] = c.Value end
			end
		end
		-- csrf cookie
		alexaRequest('GET', alexaBase() .. '/api/language', '', webHeaders(false), function()
			local function afterCsrf()
				if (not Alexa.jar.csrf) then
					alexaStatus('Signed in, but no csrf cookie was issued')
					callback(false)
					return
				end
				alexaRequest('GET', alexaBase() .. '/api/users/me', '', webHeaders(false), function(c2, b2)
					local me = jsonDecode(b2 or '')
					Alexa.customerId = me and me.id
					if (c2 == 401 or c2 == 403 or not Alexa.customerId) then
						alexaStatus('Sign-in rejected (HTTP %s)', tostring(c2))
						callback(false)
						return
					end
					alexaRequest('GET', alexaBase() .. '/api/devices-v2/device?cached=false', '', webHeaders(true), function(c3, b3)
						local list = jsonDecode(b3 or '')
						-- Every device with a speaker the Alexa volume command can set.
						local SPEAKERS = { ECHO = true, KNIGHT = true, ROOK = true }
						local devices, labels, seen = {}, {}, {}
						for _, d in ipairs((list and list.devices) or {}) do
							if (SPEAKERS[d.deviceFamily] and d.serialNumber) then
								-- labels go in a comma-separated list, so no commas
								local label = tostring(d.accountName or d.serialNumber):gsub(',', ' ')
								if (seen[label]) then label = label .. ' (' .. tostring(d.serialNumber):sub(-4) .. ')' end
								seen[label] = true
								devices[#devices + 1] = { label = label, d = d }
								labels[#labels + 1] = label
							end
						end
						if (#devices == 0) then
							C4:UpdatePropertyList('Alexa Device', 'none', 'none')
							alexaStatus('No Echo devices found on this Amazon account')
							callback(false)
							return
						end
						-- Keep the chosen device; with none chosen, take the first Echo Show.
						local want = PersistData and PersistData.alexaDevice
						local pick, pickLabel, missing
						for _, e in ipairs(devices) do
							if (want and e.label == want) then pick, pickLabel = e.d, e.label break end
						end
						if (pick == nil) then
							missing = want
							for _, e in ipairs(devices) do
								if (e.d.deviceFamily == 'KNIGHT') then pick, pickLabel = e.d, e.label break end
							end
							if (pick == nil) then pick, pickLabel = devices[1].d, devices[1].label end
						end
						PersistData = PersistData or {}
						PersistData.alexaDevice = pickLabel
						Alexa.listing = true
						C4:UpdatePropertyList('Alexa Device', table.concat(labels, ','), pickLabel)
						Alexa.listing = false
						if (missing) then dbg('alexa: "%s" is no longer on the account; using "%s"', missing, pickLabel) end
						dbg('alexa: using %s (%s, %s)', pickLabel, tostring(pick.deviceType), tostring(pick.serialNumber))
						Alexa.deviceType = pick.deviceType
						Alexa.serial = pick.serialNumber
						Alexa.deviceName = pick.accountName
						Alexa.session = os.time()
						alexaStatus(missing and ('Connected - "' .. missing .. '" not found, using ' .. pickLabel) or 'Connected')
						callback(true)
					end)
				end)
			end
			if (Alexa.jar.csrf) then afterCsrf() return end
			alexaRequest('GET', alexaBase() .. '/templates/oobe/d-device-pick.handlebars', '', webHeaders(false), function()
				if (Alexa.jar.csrf) then afterCsrf() return end
				alexaRequest('GET', alexaBase() .. '/api/devices-v2/device?cached=false', '', webHeaders(false), afterCsrf)
			end)
		end)
	end)
end

local function withSession(callback)
	if (Alexa.session and os.time() - Alexa.session < SESSION_LIFETIME and Alexa.serial) then
		callback(true)
		return
	end
	-- Presses that arrive while signing in wait for that sign-in instead of
	-- starting their own (parallel sign-ins wipe each other's cookies).
	if (Alexa.waiters) then
		table.insert(Alexa.waiters, callback)
		return
	end
	Alexa.waiters = { callback }
	alexaConnect(function(ok)
		local waiters = Alexa.waiters or {}
		Alexa.waiters = nil
		for _, cb in ipairs(waiters) do
			local ok2, err = pcall(cb, ok)
			if (not ok2) then dbg('alexa waiter error: %s', tostring(err)) end
		end
	end)
end

--[[
	Cloud volume model

	Amazon offers two ways to set an Echo's volume from outside:
	  direct  - POST <alexa>/api/devices/<type>/<serial>/audio/v2/speakerVolume
	            {dsn, deviceType, volume, synchronous} and .../speakerVolume/mute
	            {dsn, deviceType, mute, synchronous}. This is the speaker volume
	            call the Alexa app's own device page makes; it is quick and has a
	            real mute.
	  routine - a one-step routine sent to behaviors/preview. Slower, limited by
	            Amazon (HTTP 429) and has no mute (mute = volume 0).
	"Volume Method" picks one; Auto uses direct and drops to routine for the rest
	of the session if Amazon refuses the direct call.

	What Control4 shows is never tied to the speed of those calls:
	  shown   - the level Control4 displays. Presses, holds and the slider change
	            it straight away, so the slider never snaps back.
	  target  - the newest level still to be sent (older ones are skipped).
	  volume  - the last level Amazon reported or accepted.

	Sending: one request at a time with a short gap. On 429 the session is kept,
	Retry-After is honoured when Amazon sends it (otherwise 5 s, 15 s, 30 s,
	60 s), and the gap is widened for a few minutes.

	Feedback: while the Echo is on, the driver reads allDeviceVolumes (a light GET)
	every "Volume Refresh" seconds, so changes made by voice, by the Echo's
	buttons or in the Alexa app show up in Control4. A read is skipped while a
	change is waiting, being sent or settling, so it can never pull the level
	back under a press.
]]

local VOLUME_GAP_DIRECT_MS   = 400    -- between two sends, direct method
local VOLUME_GAP_ROUTINE_MS  = 1200   -- between two sends, routine method
local VOLUME_GAP_SLOW_MS     = 3000   -- for a while after Amazon said 429
local VOLUME_SLOW_FOR_S      = 300
local VOLUME_BACKOFF_MS      = { 5000, 15000, 30000, 60000 }
local VOLUME_SETTLE_S        = 8      -- no feedback reads this long after a change
local HOLD_REPEAT_MS         = 350    -- hold: one step this often
local HOLD_MAX_STEPS         = 40     -- a stuck hold stops by itself

local function clampLevel(v)
	return math.max(0, math.min(100, math.floor((tonumber(v) or 0) + 0.5)))
end

-- Which way volume goes to Amazon right now: 'direct' or 'routine'.
local function volumeMethod()
	local p = Properties['Volume Method'] or 'Auto'
	if (p == 'Routine') then return 'routine' end
	if (p == 'Direct') then return 'direct' end
	if (Alexa.directRefused) then return 'routine' end
	return 'direct'
end
function AlexaVolumeMethod() return volumeMethod() end

local function publishMute(muted)
	PushUiStateDirty = true
	pcall(function() C4:SendToProxy(BINDING_PROXY, 'MUTE_CHANGED', { MUTE = muted and 'True' or 'False', OUTPUT = 4000 }, 'NOTIFY') end)
	if (PushUiState) then pcall(PushUiState) end
end

-- What Control4 shows. Only sends to the proxy when the level really changes.
local function showVolume(level)
	level = clampLevel(level)
	if (Alexa.shown == level) then return end
	Alexa.shown = level
	PushUiStateDirty = true
	C4:UpdateProperty('Volume Level', tostring(level))
	pcall(function() C4:SendToProxy(BINDING_PROXY, 'VOLUME_LEVEL_CHANGED', { LEVEL = level, OUTPUT = 4000 }, 'NOTIFY') end)
	if (PushUiState) then pcall(PushUiState) end
end

local function setMuted(muted)
	muted = muted and true or false
	if (Alexa.muted == muted) then return end
	Alexa.muted = muted
	publishMute(muted)
end

local function volumeBusy()
	return Alexa.setting or Alexa.target ~= nil or Alexa.targetMute ~= nil or Alexa.holdTimer ~= nil
		or (Alexa.lastChange and os.time() - Alexa.lastChange < VOLUME_SETTLE_S)
end

-- Read the Echo's real volume. callback(level or nil). With force = false the
-- reading is ignored if a change started meanwhile (so it can't undo a press).
function AlexaReadVolume(callback, force)
	withSession(function(ok)
		if (not ok) then if (callback) then callback(nil) end return end
		local startedAt = Alexa.changeSeq or 0
		alexaRequest('GET', alexaBase() .. '/api/devices/deviceType/dsn/audio/v1/allDeviceVolumes', '', webHeaders(true), function(code, body)
			local found
			if (code == 200) then
				local data = jsonDecode(body or '')
				for _, v in ipairs((data and data.volumes) or {}) do
					if (v.dsn == Alexa.serial and tonumber(v.speakerVolume)) then found = v end
				end
			elseif (code == 401 or code == 403) then
				Alexa.session = nil
			end
			if (found) then
				local level = clampLevel(found.speakerVolume)
				local stale = (not force) and ((Alexa.changeSeq or 0) ~= startedAt or volumeBusy())
				if (stale) then
					dbg('alexa: volume read %d ignored (a change is in progress)', level)
				else
					Alexa.volume = level
					showVolume(level)
					if (found.speakerMuted == true) then setMuted(true)
					elseif (volumeMethod() == 'direct' or level > 0) then setMuted(false) end
				end
			end
			if (callback) then callback(found and Alexa.shown or nil) end
		end)
	end)
end

local function audioUrl(path)
	return alexaBase() .. '/api/devices/' .. tostring(Alexa.deviceType) .. '/' .. tostring(Alexa.serial) .. '/audio/v2/' .. path
end

-- One request to Amazon. kind = 'level' or 'mute'. done(code, responses, method)
-- is always called once; code is nil when Amazon did not answer.
local function sendOne(kind, value, retried, done)
	withSession(function(ok)
		if (not ok) then done(nil) return end
		local method = volumeMethod()
		local url, body
		if (method == 'direct') then
			if (kind == 'mute') then
				url = audioUrl('speakerVolume/mute')
				body = string.format('{"dsn":"%s","deviceType":"%s","mute":%s,"synchronous":true}',
					jsonEscape(Alexa.serial), jsonEscape(Alexa.deviceType), value and 'true' or 'false')
			else
				url = audioUrl('speakerVolume')
				body = string.format('{"dsn":"%s","deviceType":"%s","volume":%d,"synchronous":true}',
					jsonEscape(Alexa.serial), jsonEscape(Alexa.deviceType), value)
			end
		else
			if (kind == 'mute') then done(200, nil, method) return end -- routine: mute is volume 0, sent as a level
			local _, r = region()
			local node = string.format(
				'{\\"@type\\":\\"com.amazon.alexa.behaviors.model.OpaquePayloadOperationNode\\",\\"type\\":\\"Alexa.DeviceControls.Volume\\",' ..
				'\\"operationPayload\\":{\\"deviceType\\":\\"%s\\",\\"deviceSerialNumber\\":\\"%s\\",\\"customerId\\":\\"%s\\",\\"locale\\":\\"%s\\",\\"value\\":\\"%d\\"}}',
				tostring(Alexa.deviceType), tostring(Alexa.serial), tostring(Alexa.customerId), r.locale, value)
			url = alexaBase() .. '/api/behaviors/preview'
			body = '{"behaviorId":"PREVIEW","sequenceJson":"{\\"@type\\":\\"com.amazon.alexa.behaviors.model.Sequence\\",' ..
				'\\"startNode\\":{\\"@type\\":\\"com.amazon.alexa.behaviors.model.ParallelNode\\",\\"nodesToExecute\\":[' .. node .. ']}}","status":"ENABLED"}'
		end
		alexaRequest('POST', url, body, webHeaders(true), function(code, _, responses)
			if ((code == 401 or code == 403) and not retried) then
				Alexa.session = nil -- session expired: sign in again and retry once
				sendOne(kind, value, true, done)
			elseif (method == 'direct' and (Properties['Volume Method'] or 'Auto') == 'Auto'
				and (code == 400 or code == 403 or code == 404 or code == 405 or code == 501)) then
				-- Amazon refused the direct call: use routines for the rest of this session.
				Alexa.directRefused = true
				dbg('alexa: direct volume refused (HTTP %s); using routines', tostring(code))
				sendOne(kind, value, retried, done)
			else
				done(code, responses, method)
			end
		end)
	end)
end

local function retryAfterMs(responses)
	local resp = responses and responses[#responses]
	for name, val in pairs((resp and resp.headers) or {}) do
		if (string.lower(tostring(name)) == 'retry-after') then
			local v = (type(val) == 'table') and val[1] or val
			local s = tonumber(v)
			if (s and s > 0 and s <= 300) then return math.floor(s * 1000) end
		end
	end
	return nil
end

local runVolume

local function pauseVolume(ms)
	Alexa.cooling = true
	if (Alexa.coolTimer) then Alexa.coolTimer:Cancel() end
	Alexa.coolTimer = C4:SetTimer(ms, function()
		Alexa.coolTimer = nil
		Alexa.cooling = false
		runVolume()
	end)
end

local function sendGap(method)
	if (Alexa.slowUntil and os.time() < Alexa.slowUntil) then return VOLUME_GAP_SLOW_MS end
	return (method == 'routine') and VOLUME_GAP_ROUTINE_MS or VOLUME_GAP_DIRECT_MS
end

runVolume = function()
	if (Alexa.setting or Alexa.cooling) then return end
	local kind, value, onDone
	if (Alexa.targetMute ~= nil) then
		kind, value, onDone = 'mute', Alexa.targetMute, Alexa.targetMuteDone
		Alexa.targetMute, Alexa.targetMuteDone = nil, nil
	elseif (Alexa.target ~= nil) then
		kind, value, onDone = 'level', Alexa.target, Alexa.targetDone
		Alexa.target, Alexa.targetDone = nil, nil
		if (value == Alexa.volume and not onDone) then return runVolume() end -- already there
	else
		return
	end
	Alexa.setting = true
	sendOne(kind, value, false, function(code, responses, method)
		Alexa.setting = false
		Alexa.lastChange = os.time()
		if (code and code >= 200 and code < 300) then
			Alexa.backoff = 0
			if (kind == 'level') then Alexa.volume = value end
			alexaStatus('Connected')
			if (onDone) then pcall(onDone, true) end
			if (method == 'routine' and kind == 'mute') then runVolume() return end -- nothing was sent
			pauseVolume(sendGap(method))
		elseif (code == 429) then
			-- Throttled: keep the session and the shown level; send the newest later.
			Alexa.backoff = math.min((Alexa.backoff or 0) + 1, #VOLUME_BACKOFF_MS)
			Alexa.slowUntil = os.time() + VOLUME_SLOW_FOR_S
			local wait = retryAfterMs(responses) or VOLUME_BACKOFF_MS[Alexa.backoff]
			if (kind == 'mute') then
				if (Alexa.targetMute == nil) then Alexa.targetMute, Alexa.targetMuteDone = value, onDone
				elseif (onDone) then pcall(onDone, false) end
			else
				if (Alexa.target == nil) then Alexa.target, Alexa.targetDone = value, onDone
				elseif (onDone) then pcall(onDone, false) end
			end
			alexaStatus('Amazon is limiting requests - retrying in %d s', math.ceil(wait / 1000))
			pauseVolume(wait)
		else
			-- Other failure: show the Echo's real level again. No reply at all may
			-- mean a dead session, so that case signs in afresh.
			if (code == nil) then Alexa.session = nil end
			if (code == nil) then
				alexaStatus('Volume change failed (no reply from Amazon)')
			else
				alexaStatus('Volume change failed (HTTP %s)', tostring(code))
			end
			if (onDone) then pcall(onDone, false) end
			Alexa.lastChange = nil
			if (Alexa.target == nil and Alexa.targetMute == nil) then AlexaReadVolume(nil, true) end
			pauseVolume(sendGap(method))
		end
	end)
end

local function noteChange()
	Alexa.changeSeq = (Alexa.changeSeq or 0) + 1
	Alexa.lastChange = os.time()
end

-- Ask for a level: shown at once, sent as soon as pacing allows.
function AlexaSetVolume(level, onDone)
	level = clampLevel(level)
	noteChange()
	if (Alexa.targetDone) then pcall(Alexa.targetDone, false) end
	Alexa.target, Alexa.targetDone = level, onDone
	showVolume(level)
	runVolume()
end

-- Ask for mute on/off (direct method only): shown at once, sent first.
local function requestMute(on, onDone)
	noteChange()
	if (Alexa.targetMuteDone) then pcall(Alexa.targetMuteDone, false) end
	Alexa.targetMute, Alexa.targetMuteDone = on, onDone
	setMuted(on)
	runVolume()
end

-- The level a step starts from: whatever Control4 is showing.
local function withBase(apply)
	local base = Alexa.shown or Alexa.volume
	if (base) then apply(base) else AlexaReadVolume(function(v) if (v) then apply(v) end end, true) end
end

local function stepOnce(direction)
	withBase(function(current)
		local size = tonumber(Properties['Volume Step']) or 5
		if (Alexa.muted) then
			if (volumeMethod() == 'direct') then
				-- Up or down while muted unmutes, like the Echo's own buttons.
				requestMute(false, function(ok) if (not ok and Alexa.targetMute == nil) then setMuted(true) end end)
			else
				-- Routine mute is volume 0: continue from the level before mute.
				if (Alexa.unmuteLevel) then current = Alexa.unmuteLevel end
				setMuted(false)
			end
		end
		AlexaSetVolume(current + direction * size)
	end)
end

-- One press. Taps that come quicker than the network simply add up,
-- because every step starts from the shown level.
function AlexaStep(direction)
	stepOnce(direction)
end

function AlexaHoldStart(direction)
	AlexaHoldStop()
	Alexa.holdDir = direction
	Alexa.holdSteps = 0
	stepOnce(direction)
	Alexa.holdTimer = C4:SetTimer(HOLD_REPEAT_MS, function()
		Alexa.holdSteps = (Alexa.holdSteps or 0) + 1
		local edge = (direction > 0 and (Alexa.shown or 0) >= 100) or (direction < 0 and (Alexa.shown or 0) <= 0)
		if (Alexa.holdSteps >= HOLD_MAX_STEPS or edge) then AlexaHoldStop() return end
		stepOnce(direction)
	end, true)
end

function AlexaHoldStop()
	if (Alexa.holdTimer) then Alexa.holdTimer:Cancel() Alexa.holdTimer = nil end
	Alexa.holdDir = nil
end

function AlexaSetMute(on)
	on = on and true or false
	if (volumeMethod() == 'direct') then
		if (Alexa.muted == on and Alexa.targetMute == nil) then return end
		requestMute(on, function(ok)
			if (not ok and Alexa.targetMute == nil) then setMuted(not on) end
		end)
		return
	end
	-- Routine method: mute = volume 0, unmute restores the level before mute.
	withBase(function(current)
		if (on) then
			if (Alexa.muted) then return end
			if (current > 0) then Alexa.unmuteLevel = current end
			setMuted(true)
			AlexaSetVolume(0, function(ok) if (not ok and Alexa.target == nil) then setMuted(false) end end)
		else
			if (not Alexa.muted and current > 0) then return end
			local restore = Alexa.unmuteLevel
			if (restore == nil or restore < 1) then restore = 20 end
			setMuted(false)
			AlexaSetVolume(restore, function(ok) if (not ok and Alexa.target == nil) then setMuted(true) end end)
		end
	end)
end

function AlexaMuteToggle()
	AlexaSetMute(not Alexa.muted)
end

--------------------------------------------------------------------------------
-- Feedback: keep Control4 in step with the Echo's real volume
--------------------------------------------------------------------------------

local function refreshSeconds()
	local v = Properties['Volume Refresh'] or '30 seconds'
	return tonumber(string.match(v, '^(%d+)'))
end

function AlexaStopRefresh()
	if (Alexa.refreshTimer) then Alexa.refreshTimer:Cancel() Alexa.refreshTimer = nil end
end

function AlexaStartRefresh()
	AlexaStopRefresh()
	local s = refreshSeconds()
	if (s == nil or not useVolumeCloud() or not refreshToken()) then return end
	if (not Driver.isOn) then return end -- read again when the room turns on
	Alexa.refreshTimer = C4:SetTimer(s * 1000, function()
		if (volumeBusy() or Alexa.cooling or Alexa.waiters) then return end
		AlexaReadVolume()
	end, true)
end

function AlexaOnPower(on)
	if (not useVolumeCloud()) then return end
	if (on) then
		AlexaStartRefresh()
		if (not volumeBusy()) then AlexaReadVolume() end -- pick up changes made while off
	else
		AlexaStopRefresh()
	end
end

function AlexaReset()
	AlexaHoldStop()
	AlexaStopRefresh()
	Alexa.setting = false
	Alexa.target, Alexa.targetDone = nil, nil
	Alexa.targetMute, Alexa.targetMuteDone = nil, nil
	Alexa.cooling = false
	Alexa.backoff = 0
	Alexa.lastChange = nil
	Alexa.directRefused = nil
	if (Alexa.coolTimer) then Alexa.coolTimer:Cancel() Alexa.coolTimer = nil end
	Alexa.session = nil
	Alexa.jar = {}
	Alexa.volume = nil
	Alexa.shown = nil
	if (useVolumeCloud() and refreshToken()) then
		AlexaReadVolume(nil, true)
		AlexaStartRefresh()
	elseif (useVolumeCloud()) then
		alexaStatus('Not signed in - use the Alexa Sign-in tab')
	elseif (refreshToken()) then
		alexaStatus('Signed in - set Volume Control to Alexa Cloud to use it')
	else
		alexaStatus('Not used')
	end
end

-- Returns true when the command was a volume command handled here.
function HandleCloudVolume(cmd, params)
	if (not useVolumeCloud()) then return false end
	if (cmd == 'PULSE_VOL_UP' or cmd == 'VOLUME_UP') then AlexaStep(1) return true end
	if (cmd == 'PULSE_VOL_DOWN' or cmd == 'VOLUME_DOWN') then AlexaStep(-1) return true end
	if (cmd == 'START_VOL_UP') then AlexaHoldStart(1) return true end
	if (cmd == 'START_VOL_DOWN') then AlexaHoldStart(-1) return true end
	if (cmd == 'STOP_VOL_UP' or cmd == 'STOP_VOL_DOWN') then AlexaHoldStop() return true end
	if (cmd == 'MUTE_TOGGLE') then AlexaMuteToggle() return true end
	if (cmd == 'MUTE_ON') then AlexaSetMute(true) return true end
	if (cmd == 'MUTE_OFF') then AlexaSetMute(false) return true end
	if (cmd == 'SET_VOLUME_LEVEL') then AlexaSetVolume(tonumber(params.LEVEL) or 0) return true end
	if (cmd == 'GET_VOLUME_LEVEL') then
		-- Answer with what is shown; only ask Amazon when nothing is known yet.
		if (Alexa.shown) then
			pcall(function() C4:SendToProxy(BINDING_PROXY, 'VOLUME_LEVEL_CHANGED', { LEVEL = Alexa.shown, OUTPUT = 4000 }, 'NOTIFY') end)
		else
			AlexaReadVolume(nil, true)
		end
		return true
	end
	return false
end

--------------------------------------------------------------------------------
-- Alexa sign-in inside the driver (no download needed)
--
-- Amazon's device-registration sign-in (OAuth with PKCE), done without a proxy:
--   1. "Alexa: Create Sign-in Link" builds an Amazon sign-in link (OAuth + PKCE).
--   2. The user opens it in any browser and signs in. Amazon then shows a mostly
--      blank amazon.com/ap/maplanding page whose address holds a one-time code.
--   3. The user pastes that address into "Alexa Sign-in Address".
--   4. The driver registers with api.amazon.com/auth/register and keeps the
--      refresh token it returns. The user's password never reaches the driver.
--------------------------------------------------------------------------------

local SIGNIN_BASE = 'amazon.com' -- all western marketplaces sign in on amazon.com
local SIGNIN_APP_NAME = 'Control4 Echo Show'
local SIGNIN_APP_VERSION = '2.2.651540.0'
local SIGNIN_USER_AGENT = 'AmazonWebView/Amazon Alexa/2.2.651540.0/iOS/18.3.1/iPhone'
local B64URL = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_'

local seeded = false
local function seedRandom()
	if (seeded) then return end
	local extra = 0
	pcall(function() extra = tonumber(C4:GetDeviceID()) or 0 end)
	math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000) + extra)
	for _ = 1, 10 do math.random() end
	seeded = true
end

local function randomString(n, alphabet)
	seedRandom()
	local out = {}
	for i = 1, n do
		local k = math.random(1, #alphabet)
		out[i] = string.sub(alphabet, k, k)
	end
	return table.concat(out)
end

local function randomBytes(n)
	seedRandom()
	local out = {}
	for i = 1, n do out[i] = string.char(math.random(0, 255)) end
	return table.concat(out)
end

local function toHex(s)
	return (string.gsub(s, '.', function(c) return string.format('%02x', string.byte(c)) end))
end

local function base64url(b64)
	return (b64:gsub('%+', '-'):gsub('/', '_'):gsub('=', ''))
end

local function jsonStr(s)
	return '"' .. tostring(s):gsub('\\', '\\\\'):gsub('"', '\\"') .. '"'
end

function AlexaCreateSignInLink()
	-- client id: hex of a random 32-char hex string, plus hex of "#A2IVLV5VM2W81"
	local deviceId = toHex(toHex(randomBytes(16))) .. '23413249564c5635564d32573831'
	local verifier = randomString(43, B64URL)
	local hash, err = C4:Hash('SHA256', verifier, { return_encoding = 'BASE64' })
	if (hash == nil) then
		alexaStatus('Could not create sign-in link: %s', tostring(err))
		return
	end
	local challenge = base64url(hash)
	PersistData = PersistData or {}
	PersistData.alexaSignIn = { deviceId = deviceId, verifier = verifier, created = os.time() }

	local b = SIGNIN_BASE
	local link = 'https://www.' .. b .. '/ap/signin?openid.return_to=https%3A%2F%2Fwww.' .. b .. '%2Fap%2Fmaplanding' ..
		'&openid.assoc_handle=amzn_dp_project_dee_ios' ..
		'&openid.identity=http%3A%2F%2Fspecs.openid.net%2Fauth%2F2.0%2Fidentifier_select' ..
		'&pageId=amzn_dp_project_dee_ios&accountStatusPolicy=P1' ..
		'&openid.claimed_id=http%3A%2F%2Fspecs.openid.net%2Fauth%2F2.0%2Fidentifier_select' ..
		'&openid.mode=checkid_setup' ..
		'&openid.ns.oa2=http%3A%2F%2Fwww.' .. b .. '%2Fap%2Fext%2Foauth%2F2' ..
		'&openid.oa2.client_id=device%3A' .. deviceId ..
		'&openid.ns.pape=http%3A%2F%2Fspecs.openid.net%2Fextensions%2Fpape%2F1.0' ..
		'&openid.oa2.response_type=code' ..
		'&openid.ns=http%3A%2F%2Fspecs.openid.net%2Fauth%2F2.0' ..
		'&openid.pape.max_auth_age=0&openid.oa2.scope=device_auth_access' ..
		'&openid.oa2.code_challenge_method=S256&openid.oa2.code_challenge=' .. challenge ..
		'&language=en_US'
	C4:UpdateProperty('Alexa Sign-in Link', link)
	print('[EchoShow] Alexa sign-in link (open in a browser, sign in, then copy the address of the page you land on into "Alexa Sign-in Address"):')
	print(link)
	alexaStatus('Open the Alexa Sign-in Link, sign in, then paste the final page address')
end

local function urldecode(s)
	return (tostring(s):gsub('%+', ' '):gsub('%%(%x%x)', function(h) return string.char(tonumber(h, 16)) end))
end

function AlexaCompleteSignIn(address, fromPage)
	address = tostring(address or ''):gsub('^%s+', ''):gsub('%s+$', '')
	if (address == '') then return end
	local code = string.match(address, '[?&]openid%.oa2%.authorization_code=([^&#]+)')
	if (code == nil) then
		alexaStatus('That address has no sign-in code - copy the full address of the page after signing in')
		return
	end
	code = urldecode(code)
	local pending = PersistData and PersistData.alexaSignIn
	if (fromPage) then
		-- The Alexa Sign-in tab makes its own link; it sends the matching values.
		local dev, ver = tostring(fromPage.deviceId or ''), tostring(fromPage.verifier or '')
		if (not dev:match('^%x+$') or #dev < 40 or not ver:match('^[%w%-_]+$') or #ver < 43 or #ver > 128) then
			alexaStatus('The sign-in page sent incomplete data - start again from step 1')
			return
		end
		pending = { deviceId = dev, verifier = ver }
		PersistData = PersistData or {}
		PersistData.alexaSignIn = pending
	end
	if (pending == nil or not pending.verifier) then
		alexaStatus('Run "Alexa: Create Sign-in Link" first, then sign in with that link')
		return
	end

	local frc = C4:Base64Encode(randomBytes(313))
	local body = '{"requested_extensions":["device_info","customer_info"],' ..
		'"cookies":{"website_cookies":[],"domain":".' .. SIGNIN_BASE .. '"},' ..
		'"registration_data":{"domain":"Device","app_version":' .. jsonStr(SIGNIN_APP_VERSION) .. ',' ..
			'"device_type":"A2IVLV5VM2W81","device_name":' .. jsonStr('%FIRST_NAME%\'s%DUPE_STRATEGY_1ST%' .. SIGNIN_APP_NAME) .. ',' ..
			'"os_version":"18.3.1","device_serial":' .. jsonStr(toHex(randomBytes(16))) .. ',' ..
			'"device_model":"iPhone","app_name":' .. jsonStr(SIGNIN_APP_NAME) .. ',"software_version":"1"},' ..
		'"auth_data":{"client_id":' .. jsonStr(pending.deviceId) .. ',"authorization_code":' .. jsonStr(code) .. ',' ..
			'"code_verifier":' .. jsonStr(pending.verifier) .. ',"code_algorithm":"SHA-256","client_domain":"DeviceLegacy"},' ..
		'"user_context_map":{"frc":' .. jsonStr(frc) .. '},' ..
		'"requested_token_type":["bearer","mac_dms","website_cookies"]}'

	alexaStatus('Registering with Amazon...')
	alexaRequest('POST', 'https://api.' .. SIGNIN_BASE .. '/auth/register', body, {
		['User-Agent'] = SIGNIN_USER_AGENT,
		['Accept-Language'] = 'en-US',
		['Accept-Charset'] = 'utf-8',
		['Content-Type'] = 'application/json',
		['Accept'] = 'application/json',
		['x-amzn-identity-auth-domain'] = 'api.' .. SIGNIN_BASE,
	}, function(code2, rbody)
		local data = AlexaJsonDecode(rbody or '')
		local bearer = data and data.response and data.response.success and data.response.success.tokens
			and data.response.success.tokens.bearer
		local token = bearer and bearer.refresh_token
		if (code2 ~= 200 or not token) then
			local reason = data and data.response and data.response.error and data.response.error.message
			alexaStatus('Amazon refused the sign-in (HTTP %s%s) - create a new link and try again',
				tostring(code2), reason and (': ' .. tostring(reason)) or '')
			return
		end
		PersistData.alexaSignIn = nil
		C4:UpdateProperty('Alexa Refresh Token', token)
		C4:UpdateProperty('Alexa Sign-in Link', '')
		-- Signing in means cloud volume is wanted: switch it on.
		if (Properties['Volume Control'] ~= 'Alexa Cloud') then
			C4:UpdateProperty('Volume Control', 'Alexa Cloud')
		end
		alexaStatus('Signed in - connecting')
		AlexaReset()
	end)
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
	elseif (strCommand == 'ALEXA_SIGNIN_LINK') then AlexaCreateSignInLink()
	elseif (strCommand == 'ALEXA_SIGNIN_COMPLETE') then
		AlexaCompleteSignIn(tParams.ADDRESS, { deviceId = tParams.DEVICE_ID, verifier = tParams.VERIFIER })
	elseif (strCommand == 'ALEXA_STATUS_REQUEST') then AlexaPushStatus()
	elseif (strCommand == 'ALEXA_TEST') then
		AlexaReset()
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
	if (strProperty == 'Debug Mode') then
		SetDebug(value)
	elseif (strProperty == 'Pairing PIN') then
		if (value and value ~= '') then
			C4:UpdateProperty('Pairing PIN', '') -- single use
			SubmitPin(value)
		end
	elseif (strProperty == 'Alexa Sign-in Address') then
		if (value and value ~= '') then
			C4:UpdateProperty('Alexa Sign-in Address', '') -- single use
			AlexaCompleteSignIn(value)
		end
	elseif (strProperty == 'Volume Control' or strProperty == 'Alexa Refresh Token'
		or strProperty == 'Alexa Region') then
		AlexaReset()
	elseif (strProperty == 'Volume Refresh') then
		AlexaStartRefresh()
	elseif (strProperty == 'Volume Method') then
		Alexa.directRefused = nil
	elseif (strProperty == 'Alexa Device') then
		-- A choice from the list (not the driver refilling it): switch device.
		if (not (Alexa and Alexa.listing) and value and value ~= '' and value ~= 'none'
			and (PersistData == nil or value ~= PersistData.alexaDevice)) then
			PersistData = PersistData or {}
			PersistData.alexaDevice = value
			AlexaReset()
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
		'Echo Show (Fire TV) ' .. DRIVER_VERSION,
		'Status          : ' .. tostring(Properties['Status']),
		'Device IP set   : ' .. tostring(deviceIp() ~= nil),
		'Paired          : ' .. tostring(getToken() ~= nil),
		'Room on         : ' .. tostring(Driver.isOn),
		'Volume Control  : ' .. tostring(Properties['Volume Control']),
		'Volume Refresh  : ' .. tostring(Properties['Volume Refresh']),
		'Alexa Status    : ' .. tostring(Properties['Alexa Status']),
		'Signed in       : ' .. tostring(refreshTokenSet and refreshTokenSet() or false),
		'Volume shown    : ' .. tostring(Alexa.shown) .. (Alexa.muted and ' (muted)' or ''),
		'Volume on Echo  : ' .. tostring(Alexa.volume),
		'Volume method   : ' .. tostring(AlexaVolumeMethod and AlexaVolumeMethod()),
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
			name = 'Echo Show (Fire TV)',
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
				return { status = Properties['Status'], volume = Alexa.shown, muted = Alexa.muted and true or false,
					alexa = Properties['Alexa Status'], on = Driver.isOn and true or false }
			end,
		})
	end)
	pcall(function()
		TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) dbg('updater: %s', tostring(m)) end })
	end)
end

function OnDriverLateInit()
	C4:UpdateProperty('Paired', getToken() and 'Yes' or 'No')
	Driver.isOn = not (PersistData and PersistData.isOn == false)
	addonsSetup()
	RegisterRooms()
	RefreshMiniApps()
	AlexaReset()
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
end

function OnSystemEvent(event)
	local name = string.match(tostring(event), '.-name="(.-)"')
	if (name == 'OnPIP') then
		RegisterRooms()
		RefreshMiniApps()
	end
end

function OnBindingChanged(idBinding, strClass, bIsBound)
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

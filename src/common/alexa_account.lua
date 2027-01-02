-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
	Alexa account: sign-in, session and Amazon requests for THEORY Echo drivers.
	Shared by the Alexa Account Agent and the Echo Show with FireTV driver.

	Amazon's Alexa web API (unofficial; it can change without notice):
	  1. refresh token (Atnr|...) -> session cookies   POST api.<amazon>/ap/exchangetoken/cookies
	  2. csrf cookie                                   GET  <alexa>/api/language
	  3. customer id                                   GET  <alexa>/api/users/me
	  4. devices on the account                        GET  <alexa>/api/devices-v2/device
	  5. volumes of every device                       GET  <alexa>/api/devices/deviceType/dsn/audio/v1/allDeviceVolumes
	  6. set volume / mute                             POST <alexa>/api/devices/<type>/<serial>/audio/v2/speakerVolume[/mute]
	     (fallback: a one-step routine)                POST <alexa>/api/behaviors/preview (Alexa.DeviceControls.Volume)
	  7. Do Not Disturb of every device                GET  <alexa>/api/dnd/device-status-list
	  8. set Do Not Disturb                            PUT  <alexa>/api/dnd/status {deviceSerialNumber, deviceType, enabled}

	The host driver sets, before use:
	  AlexaHost.onDevices(list) -> ok   list = { {label, deviceType, serial, family, name}, ... }
	  AlexaHost.onSignIn()              a new refresh token was stored
	  AlexaHost.appName                 shown in the Amazon account's device list
	  AlexaHost.log(msg)                debug output
	  AlexaHost.onStatus(msg)           optional: the status text changed
	Properties used: Alexa Region, Alexa Refresh Token, Alexa Status,
	Alexa Sign-in Link.
]]

local function alog(fmt, ...)
	if (AlexaHost.log == nil) then return end
	local ok, msg = pcall(string.format, fmt, ...)
	pcall(AlexaHost.log, ok and msg or tostring(fmt))
end

local REGIONS = {
	['amazon.com']    = { alexa = 'pitangui.amazon.com',  locale = 'en-US' },
	['amazon.ca']     = { alexa = 'alexa.amazon.ca',      locale = 'en-CA' },
	['amazon.co.uk']  = { alexa = 'alexa.amazon.co.uk',   locale = 'en-GB' },
	['amazon.com.au'] = { alexa = 'alexa.amazon.com.au',  locale = 'en-AU' },
	['amazon.de']     = { alexa = 'alexa.amazon.de',      locale = 'de-DE' },
}
local SESSION_LIFETIME = 20 * 60 * 60
local BROWSER = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Control4-Echo/1.0'

Alexa = Alexa or { jar = {}, queue = {}, busy = false }
AlexaHost = AlexaHost or {}

-- Minimal JSON decoder (objects, arrays, strings, numbers, true/false/null).
-- One code point as UTF-8.
function AlexaUtf8(code)
	if (code < 0x80) then return string.char(code) end
	if (code < 0x800) then return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40) end
	if (code < 0x10000) then
		if (code >= 0xD800 and code <= 0xDFFF) then return '?' end
		return string.char(0xE0 + math.floor(code / 0x1000), 0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
	end
	return string.char(0xF0 + math.floor(code / 0x40000), 0x80 + math.floor(code / 0x1000) % 0x40, 0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
end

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
					pos = pos + 6
					if (code >= 0xD800 and code <= 0xDBFF and string.sub(s, pos, pos + 1) == '\\u') then
						local low = tonumber(string.sub(s, pos + 2, pos + 5), 16)
						if (low and low >= 0xDC00 and low <= 0xDFFF) then
							code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
							pos = pos + 6
						end
					end
					out[#out + 1] = AlexaUtf8(code)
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

function AlexaJsonEscape(s)
	return (tostring(s):gsub('\\', '\\\\'):gsub('"', '\\"'))
end
local jsonEscape = AlexaJsonEscape

function AlexaRegion()
	local r = Properties['Alexa Region'] or 'amazon.com'
	return r, REGIONS[r] or REGIONS['amazon.com']
end
local region = AlexaRegion

function AlexaRefreshToken()
	local t = Properties['Alexa Refresh Token'] or ''
	t = t:gsub('^%s+', ''):gsub('%s+$', '')
	if (t == '') then return nil end
	return t
end
local refreshToken = AlexaRefreshToken

function AlexaStatus(fmt, ...)
	local ok, msg = pcall(string.format, fmt, ...)
	msg = ok and msg or tostring(fmt)
	C4:UpdateProperty('Alexa Status', msg)
	alog('alexa: %s', msg)
	-- the Alexa Sign-in tab in Composer listens for this
	pcall(function()
		-- with a link made by "Alexa: Create Sign-in Link" still waiting, the tab gets it too
		local link = (PersistData and PersistData.alexaSignIn and PersistData.alexaSignIn.verifier) and (Properties['Alexa Sign-in Link'] or '') or ''
		C4:SendDataToUI('ALEXA_SIGNIN', { STATUS = msg, SIGNED_IN = refreshToken() and 'Yes' or 'No', LINK = link, SINCE = AlexaHost.signedInSince and AlexaHost.signedInSince() or '' })
	end)
	if (AlexaHost.onStatus) then pcall(AlexaHost.onStatus, msg) end
end
local alexaStatus = AlexaStatus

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

-- Generic Alexa web request. One at a time for the whole account, so every
-- request to Amazon from this driver is paced in one place.
local alexaProcess
-- urgent: goes ahead of everything waiting (playback commands), not ahead of
-- the one already with Amazon.
function AlexaNowMs()
	local ms
	pcall(function() ms = tonumber(C4:GetTime()) end)
	return ms or (os.time() * 1000)
end

function AlexaRequest(method, url, body, headers, callback, urgent)
	-- "Amazon Traffic: Paused" (agent property): nothing at all is sent to Amazon,
	-- reads included; callers get no answer (code nil) and carry on.
	if (AlexaHost.paused) then
		Alexa.pausedSkipped = (Alexa.pausedSkipped or 0) + 1
		if (callback) then pcall(callback, nil, '') end
		return
	end
	local item = { method = method, url = url, body = body or '', headers = headers or {}, callback = callback, queuedAt = AlexaNowMs() }
	if (urgent) then
		local pos = 1
		while (Alexa.queue[pos] and Alexa.queue[pos].urgent) do pos = pos + 1 end
		item.urgent = true
		table.insert(Alexa.queue, pos, item)
	else
		table.insert(Alexa.queue, item)
	end
	alexaProcess()
end
local alexaRequest = AlexaRequest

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
	item.sentAt = AlexaNowMs()
	Alexa.lastSent = item
	alog('alexa %s %s', item.method, item.url)

	-- Whatever happens to this request, the queue moves on.
	Alexa.watchdog = C4:SetTimer(ALEXA_WATCHDOG_MS, function()
		Alexa.watchdog = nil
		if (Alexa.current == item) then
			alog('alexa request timed out without a reply: %s', item.url)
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
				alog('alexa  -> %s %s', tostring(code), tostring(errMsg or ''))
			end)
			if (not ok) then alog('alexa reply error: %s', tostring(err)) end
			if (item.callback) then
				local ok2, err2 = pcall(item.callback, code, body, responses)
				if (not ok2) then alog('alexa callback error: %s', tostring(err2)) end
			end
			alexaFinish(item)
		end)
		if (item.method == 'GET') then t:Get(item.url, item.headers)
		elseif (item.method == 'PUT') then t:Put(item.url, item.body, item.headers)
		elseif (item.method == 'DELETE') then
			if (item.body ~= nil and item.body ~= '') then t:Custom(item.url, 'DELETE', item.body, item.headers)
			else t:Delete(item.url, item.headers) end
		else t:Post(item.url, item.body, item.headers) end
	end)
	if (not started) then
		alog('alexa request could not start: %s', item.url)
		if (item.callback) then pcall(item.callback, nil, nil, {}) end
		alexaFinish(item)
	end
end

function AlexaWebHeaders(json)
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
local webHeaders = AlexaWebHeaders

function AlexaBase()
	local _, r = region()
	return 'https://' .. r.alexa
end
local alexaBase = AlexaBase

-- Every device with a speaker the Alexa volume calls can set.
local SPEAKERS = { ECHO = true, KNIGHT = true, ROOK = true }

AlexaApi = AlexaApi or {}

-- The Echos on the account, then the saved speaker groups (multi-room music
-- groups, family WHA) with their members' serial numbers. A group is listed
-- as "<name> (group)" and only when it has members that are Echos here.
function AlexaApi.deviceList(data)
	local list, seen, bySerial = {}, {}, {}
	local function add(d, suffix)
		-- labels go in a comma-separated list, so no commas
		local label = tostring(d.accountName or d.serialNumber):gsub(',', ' ') .. (suffix or '')
		if (seen[label]) then label = label .. ' (' .. tostring(d.serialNumber):sub(-4) .. ')' end
		seen[label] = true
		local e = { label = label, deviceType = d.deviceType, serial = d.serialNumber, family = d.deviceFamily, name = d.accountName, online = d.online }
		list[#list + 1] = e
		return e
	end
	local devices = (type(data) == 'table' and data.devices) or {}
	local apps = {}
	for _, d in ipairs(devices) do
		if (SPEAKERS[d.deviceFamily] and d.serialNumber) then bySerial[d.serialNumber] = add(d) end
		-- sign-ins like this one (Alexa app device type) are listed too; kept for the report
		if (d.deviceType == 'A2IVLV5VM2W81' and d.serialNumber) then
			apps[#apps + 1] = { serial = d.serialNumber, deviceType = d.deviceType, name = d.accountName,
				mine = string.find(tostring(d.accountName or ''), 'Control4', 1, true) ~= nil }
		end
	end
	AlexaApi.appIdentities = apps
	local raw = {}
	for _, d in ipairs(devices) do if (d.serialNumber) then raw[d.serialNumber] = d end end
	for _, d in ipairs(devices) do
		if (d.deviceFamily == 'WHA' and d.serialNumber and type(d.clusterMembers) == 'table') then
			-- every member counts, also ones that aren't Echos (a Fire TV, another
			-- speaker, one not listed), so a group only matches when its full
			-- member list is the wanted set
			local members, echos = {}, 0
			for _, s in ipairs(d.clusterMembers) do
				local m = bySerial[s]
				if (m) then
					members[#members + 1] = { serial = m.serial, deviceType = m.deviceType, family = m.family }
					echos = echos + 1
				elseif (s) then
					local r = raw[s] or {}
					members[#members + 1] = { serial = s, deviceType = r.deviceType, family = r.deviceFamily, other = true }
				end
			end
			if (echos > 0) then
				local e = add(d, ' (group)')
				e.group, e.members = true, members
			end
		end
	end
	return list
end

local withFullGroups -- set below

-- Step 1-4: build a session and list the devices. callback(ok)
local function alexaConnect(callback)
	local token = refreshToken()
	if (token == nil) then
		alexaStatus('Not signed in - use the Alexa Sign-in tab')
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
			alexaStatus('Sign-in failed (HTTP %s) - check the sign-in and Alexa Region', tostring(code))
			callback(false)
			return
		end
		for _, list in pairs(cookies) do
			for _, c in ipairs(list) do
				if (c.Name and c.Value) then Alexa.jar[c.Name] = c.Value end
			end
		end
		if (AlexaHost.onTokenUsed) then pcall(AlexaHost.onTokenUsed) end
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
					local afterList
					alexaRequest('GET', alexaBase() .. '/api/devices-v2/device?cached=false', '', webHeaders(true), function(c3, b3)
						local data3 = jsonDecode(b3 or '')
						local list = AlexaApi.deviceList(data3)
						if (#list > 0) then
							withFullGroups(list, function() afterList(list) end)
						else
							afterList(list)
						end
					end)
					afterList = function(list)
						Alexa.devices = list
						if (#list == 0) then
							alexaStatus('No Echo devices found on this Amazon account')
							if (AlexaHost.onDevices) then pcall(AlexaHost.onDevices, list) end
							callback(false)
							return
						end
						local ok = true
						if (AlexaHost.onDevices) then
							local fine, res = pcall(AlexaHost.onDevices, list)
							ok = fine and res ~= false
						end
						if (ok) then Alexa.session = os.time() end
						callback(ok)
					end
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

-- The device list leaves an offline Echo out of a group's members, so a group
-- could look smaller than it is. The speaker group list gives the full
-- membership: put it on each group, with the group's category.
-- AUTOMATIC_CATEGORIES are groups Amazon makes and changes by itself.
AlexaApi.AUTOMATIC_CATEGORIES = { WHACS_CREATED_MRM = true }
function AlexaApi.mergeGroups(list, data)
	if (type(list) ~= 'table' or type(data) ~= 'table' or type(data.groups) ~= 'table') then return false end
	local bySerial, byGroup = {}, {}
	for _, e in ipairs(list) do
		if (e.group) then byGroup[e.serial] = e elseif (e.serial) then bySerial[e.serial] = e end
	end
	for _, g in ipairs(data.groups) do
		local e = g.id and byGroup[g.id]
		if (e and type(g.members) == 'table') then
			local members = {}
			for _, m in ipairs(g.members) do
				local dsn = m.dsn or m.deviceSerialNumber
				if (dsn) then
					local d = bySerial[dsn]
					if (d) then members[#members + 1] = { serial = d.serial, deviceType = d.deviceType, family = d.family }
					else members[#members + 1] = { serial = dsn, deviceType = m.deviceType, other = true } end
				end
			end
			if (#members > 0) then e.members = members end
			e.category = g.mrmCategory
			e.automatic = AlexaApi.AUTOMATIC_CATEGORIES[tostring(g.mrmCategory)] == true
			e.fullMembers = true
		end
	end
	return true
end

withFullGroups = function(list, done)
	alexaRequest('GET', alexaBase() .. '/api/wholeHomeAudio/v1/groups', '', webHeaders(true), function(code, body)
		if (code == 200) then pcall(AlexaApi.mergeGroups, list, jsonDecode(body or '')) end
		done(list)
	end, true)
end

-- Read the account's devices and saved groups again (groups added, changed or
-- removed in the Alexa app). done(ok)
function Alexa.refreshDevices(done)
	AlexaWithSession(function(ok)
		if (not ok) then if (done) then done(false) end return end
		alexaRequest('GET', alexaBase() .. '/api/devices-v2/device?cached=false', '', webHeaders(true), function(code, body)
			local list = (code == 200) and AlexaApi.deviceList(jsonDecode(body or '')) or nil
			if (not (list and #list > 0)) then if (done) then done(false) end return end
			withFullGroups(list, function()
				Alexa.devices = list
				Alexa.devicesRead = os.time()
				if (AlexaHost.onDevices) then pcall(AlexaHost.onDevices, list) end
				if (done) then done(true) end
			end)
		end, true)
	end)
end

-- Run callback(ok) with a live session. Calls that arrive while signing in
-- wait for that sign-in instead of starting their own (parallel sign-ins wipe
-- each other's cookies).
function AlexaWithSession(callback)
	if (Alexa.session and os.time() - Alexa.session < SESSION_LIFETIME and Alexa.devices) then
		callback(true)
		return
	end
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
			if (not ok2) then alog('alexa waiter error: %s', tostring(err)) end
		end
	end)
end
local withSession = AlexaWithSession

function AlexaDropSession()
	Alexa.session = nil
end

function AlexaSigningIn() return Alexa.waiters ~= nil end

-- Forget the session and cached readings (sign-in or region changed).
function AlexaForget()
	Alexa.session = nil
	Alexa.jar = {}
	Alexa.devices = nil
	Alexa.volCache, Alexa.dndCache = nil, nil
end

function AlexaFindDevice(label)
	for _, d in ipairs(Alexa.devices or {}) do
		if (d.label == label) then return d end
	end
end

--------------------------------------------------------------------------------
-- Device calls
--------------------------------------------------------------------------------

AlexaApi = AlexaApi or {}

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
AlexaApi.retryAfterMs = retryAfterMs

-- Which way volume goes: 'direct' or 'routine'. pref = 'Auto', 'Direct' or 'Routine'.
function AlexaApi.method(dev, pref)
	pref = pref or 'Auto'
	if (pref == 'Routine') then return 'routine' end
	if (pref == 'Direct') then return 'direct' end
	if (dev and dev.directRefused) then return 'routine' end
	return 'direct'
end

local function audioUrl(dev, path)
	return alexaBase() .. '/api/devices/' .. tostring(dev.deviceType) .. '/' .. tostring(dev.serial) .. '/audio/v2/' .. path
end

--[[
	One change on one device. kind = 'level', 'mute' or 'dnd'.
	dev = { deviceType, serial, directRefused } (directRefused is set here when
	Amazon refuses the direct call and pref is Auto).
	done(code, retryMs, method) is always called once; code is nil when Amazon
	did not answer.
]]
function AlexaApi.send(dev, kind, value, pref, done, retried)
	withSession(function(ok)
		if (not ok) then done(nil) return end
		local method = AlexaApi.method(dev, pref)
		local url, body, verb = nil, nil, 'POST'
		if (kind == 'dnd') then
			verb = 'PUT'
			url = alexaBase() .. '/api/dnd/status'
			body = string.format('{"deviceSerialNumber":"%s","deviceType":"%s","enabled":%s}',
				jsonEscape(dev.serial), jsonEscape(dev.deviceType), value and 'true' or 'false')
		elseif (method == 'direct') then
			if (kind == 'mute') then
				url = audioUrl(dev, 'speakerVolume/mute')
				body = string.format('{"dsn":"%s","deviceType":"%s","mute":%s,"synchronous":true}',
					jsonEscape(dev.serial), jsonEscape(dev.deviceType), value and 'true' or 'false')
			else
				url = audioUrl(dev, 'speakerVolume')
				body = string.format('{"dsn":"%s","deviceType":"%s","volume":%d,"synchronous":true}',
					jsonEscape(dev.serial), jsonEscape(dev.deviceType), value)
			end
		else
			if (kind == 'mute') then done(200, nil, method) return end -- routine: mute is volume 0, sent as a level
			local _, r = region()
			local node = string.format(
				'{\\"@type\\":\\"com.amazon.alexa.behaviors.model.OpaquePayloadOperationNode\\",\\"type\\":\\"Alexa.DeviceControls.Volume\\",' ..
				'\\"operationPayload\\":{\\"deviceType\\":\\"%s\\",\\"deviceSerialNumber\\":\\"%s\\",\\"customerId\\":\\"%s\\",\\"locale\\":\\"%s\\",\\"value\\":\\"%d\\"}}',
				tostring(dev.deviceType), tostring(dev.serial), tostring(Alexa.customerId), r.locale, value)
			url = alexaBase() .. '/api/behaviors/preview'
			body = '{"behaviorId":"PREVIEW","sequenceJson":"{\\"@type\\":\\"com.amazon.alexa.behaviors.model.Sequence\\",' ..
				'\\"startNode\\":{\\"@type\\":\\"com.amazon.alexa.behaviors.model.ParallelNode\\",\\"nodesToExecute\\":[' .. node .. ']}}","status":"ENABLED"}'
		end
		alexaRequest(verb, url, body, webHeaders(true), function(code, _, responses)
			if ((code == 401 or code == 403) and not retried) then
				Alexa.session = nil -- session expired: sign in again and retry once
				AlexaApi.send(dev, kind, value, pref, done, true)
			elseif (kind ~= 'dnd' and method == 'direct' and (pref or 'Auto') == 'Auto'
				and (code == 400 or code == 403 or code == 404 or code == 405 or code == 501)) then
				-- Amazon refused the direct call: use routines for this device from now on.
				dev.directRefused = true
				alog('alexa: direct volume refused (HTTP %s); using routines', tostring(code))
				AlexaApi.send(dev, kind, value, pref, done, retried)
			else
				if (code and code >= 200 and code < 300) then
					-- what was just set is newer than any cached reading
					if (kind == 'dnd') then Alexa.dndCache = nil else Alexa.volCache = nil end
				end
				done(code, retryAfterMs(responses), method)
			end
		end)
	end)
end

-- Shared reader: one GET answers every caller that asks within CACHE_MS.
local CACHE_MS = 1500
local function cachedRead(key, path, parse, callback)
	local c = Alexa[key]
	local nowMs = os.time() * 1000
	if (c and c.data and nowMs - c.at <= CACHE_MS) then callback(c.data, 200) return end
	if (c and c.waiting) then table.insert(c.waiting, callback) return end
	c = { waiting = { callback } }
	Alexa[key] = c
	local function finish(data, code)
		local waiting = c.waiting or {}
		c.waiting = nil
		if (data) then c.data, c.at = data, os.time() * 1000 else Alexa[key] = nil end
		for _, cb in ipairs(waiting) do
			local ok, err = pcall(cb, data, code)
			if (not ok) then alog('alexa read callback error: %s', tostring(err)) end
		end
	end
	withSession(function(ok)
		if (not ok) then finish(nil, nil) return end
		alexaRequest('GET', alexaBase() .. path, '', webHeaders(true), function(code, body)
			if (code == 401 or code == 403) then Alexa.session = nil end
			local data = (code == 200) and parse(jsonDecode(body or '')) or nil
			finish(data, code)
		end)
	end)
end

-- Plain GET of an Alexa path (through the queue). callback(code, body)
function AlexaApi.get(path, callback, retried)
	withSession(function(ok)
		if (not ok) then callback(nil, nil) return end
		alexaRequest('GET', alexaBase() .. path, '', webHeaders(true), function(code, body, responses)
			if ((code == 401 or code == 403) and not retried) then
				Alexa.session = nil
				AlexaApi.get(path, callback, true)
				return
			end
			callback(code, body, retryAfterMs(responses))
		end)
	end)
end

--[[
	Now playing on one Echo: GET /api/np/list-media-sessions for the device.
	callback(np or nil, code, retryMs); np = { state = 'PLAYING'|'PAUSED'|..., title,
	artist, album, art, provider, length (ms), position (ms), at (os.time),
	next, previous, playPause (bool: Amazon shows the button) } or {} when idle.
]]
local function npPick(data, dev)
	local list = type(data) == 'table' and data.mediaSessionList or nil
	if (type(list) ~= 'table') then return nil end
	local best, target, task
	for _, sess in ipairs(list) do
		local mine, group = false, nil
		for _, ep in ipairs(sess.endpointList or {}) do
			local id = ep.id or {}
			if (id.deviceSerialNumber == dev.serial) then mine = true end
			for _, m in ipairs(ep.memberList or {}) do
				if (m.deviceSerialNumber == dev.serial) then
					mine = true
					-- playing on a speaker group: commands go to the group
					if (id.deviceSerialNumber and id.deviceType) then group = { serial = id.deviceSerialNumber, deviceType = id.deviceType } end
				end
			end
		end
		if (mine and type(sess.nowPlayingData) == 'table') then
			local npd = sess.nowPlayingData
			if (best == nil or npd.playerState == 'PLAYING') then best, target, task = npd, group, sess.taskSessionId end
		end
	end
	if (best == nil) then return {} end
	local info = best.infoText or {}
	local art = best.mainArt or {}
	local prov = best.provider or {}
	local prog = best.progress or {}
	local tr = best.transport or {}
	local function on(v) return v == 'ENABLED' end
	return {
		state = tostring(best.playerState or ''),
		-- live radio may give only the station name: show the service as the artist
		title = info.title, artist = info.subText1 or (info.title and prov.providerName) or nil, album = info.subText2,
		art = art.largeUrl or art.fullUrl or art.mediumUrl, -- 256 px, the size the browse lists use
		provider = prov.providerName,
		length = tonumber(prog.mediaLength), position = tonumber(prog.mediaProgress), at = os.time(),
		next = on(tr.next), previous = on(tr.previous), playPause = on(tr.playPause),
		-- SELECTED is taken as "on"; ENABLED = offered; anything else = not offered
		shuffle = tr.shuffle, ['repeat'] = tr['repeat'], thumbsUp = tr.thumbsUp, thumbsDown = tr.thumbsDown,
		mediaId = best.mediaId, task = task,
		target = target, -- { serial, deviceType } of the group playing, or nil (the Echo itself)
	}
end
AlexaApi.npPick = npPick

function AlexaApi.nowPlaying(dev, callback)
	AlexaApi.get('/api/np/list-media-sessions?deviceSerialNumber=' .. tostring(dev.serial) .. '&deviceType=' .. tostring(dev.deviceType),
		function(code, body, retryMs)
			local np = (code == 200) and npPick(jsonDecode(body or ''), dev) or nil
			if (np) then dev.npTarget, dev.npMediaId, dev.npTask = np.target, np.mediaId, np.task end -- where transport commands go
			callback(np, code, retryMs)
		end)
end

-- Every media session in the household with one request (asked through any
-- Echo). callback(data or nil, code, retryMs); pick per Echo with npPick.
function AlexaApi.sessionsAll(dev, callback)
	AlexaApi.get('/api/np/list-media-sessions?deviceSerialNumber=' .. tostring(dev.serial) .. '&deviceType=' .. tostring(dev.deviceType),
		function(code, body, retryMs)
			local data = (code == 200) and jsonDecode(body or '') or nil
			callback(type(data) == 'table' and data or nil, code, retryMs)
		end)
end

-- Transport on one Echo. cmd = 'Play', 'Pause', 'Next' or 'Previous'. done(code, retryMs)
local NP_COMMANDS = { Play = 'PlayCommand', Pause = 'PauseCommand', Next = 'NextCommand', Previous = 'PreviousCommand' }
-- Sent to the speaker group when the Echo is playing as part of one (seen in
-- the last now-playing read), otherwise to the Echo; if the one tried answers
-- 404, the other is tried once.
-- Shuffle and repeat set a state; thumbs go to the media feedback call for
-- the item now playing (mediaId from the last now-playing read).
local NP_STATE_COMMANDS = {
	ShuffleOn = '{"type":"ShuffleCommand","shuffle":true}', ShuffleOff = '{"type":"ShuffleCommand","shuffle":false}',
	RepeatOn = '{"type":"RepeatCommand","repeat":true}', RepeatOff = '{"type":"RepeatCommand","repeat":false}',
}
local function npBody(cmd, to, dev)
	if (NP_COMMANDS[cmd]) then return '/api/np/command', '{"type":"' .. NP_COMMANDS[cmd] .. '"}' end
	if (NP_STATE_COMMANDS[cmd]) then return '/api/np/command', NP_STATE_COMMANDS[cmd] end
	if (cmd == 'ThumbsUp' or cmd == 'ThumbsDown') then
		return (cmd == 'ThumbsUp') and '/api/media/thumbs-up' or '/api/media/thumbs-down',
			string.format('{"deviceSerialNumber":"%s","deviceType":"%s","referenceId":"%s","mediaOwnerCustomerId":"%s","goToNext":%s}',
				tostring(to.serial), tostring(to.deviceType), jsonEscape(tostring(dev.npMediaId or '')), tostring(Alexa.customerId or ''),
				(cmd == 'ThumbsDown') and 'true' or 'false')
	end
	return nil
end
AlexaApi.npBody = npBody

function AlexaApi.npCommand(dev, cmd, done, retried)
	if (npBody(cmd, dev, dev) == nil) then done(nil) return end
	withSession(function(ok)
		if (not ok) then done(nil) return end
		local function send(to, fallback)
			local path, body = npBody(cmd, to, dev)
			local url = alexaBase() .. path .. '?deviceSerialNumber=' .. tostring(to.serial) .. '&deviceType=' .. tostring(to.deviceType)
			local queuedAt = AlexaNowMs()
			local item
			alexaRequest('POST', url, body, webHeaders(true), function(code, _, responses)
				if ((code == 401 or code == 403) and not retried) then
					Alexa.session = nil
					AlexaApi.npCommand(dev, cmd, done, true)
					return
				end
				if (code == 404 and fallback) then
					if (to ~= dev) then dev.npTarget = nil end -- the group is gone
					send(fallback, nil)
					return
				end
				if (code and code >= 200 and code < 300 and to ~= dev) then dev.npTarget = to end
				local cur = Alexa.lastSent or {}
				local timing = { wait = (cur.sentAt or queuedAt) - queuedAt, amazon = AlexaNowMs() - (cur.sentAt or queuedAt) }
				done(code, retryAfterMs(responses), to ~= dev, timing)
			end, true)
		end
		if (dev.npTarget) then send(dev.npTarget, dev) else send(dev, nil) end
	end)
end

--[[
	Moving the music now playing to other speakers: POST /api/np/cast-media-session
	{taskSessionId, targetEndpointList:[one endpoint]}. The target is one Echo
	{serial, deviceType} or a saved group {serial, deviceType, members = {...}}.
	done(code)
]]
local NP_MODEL = 'http://internal.amazon.com/coral/com.amazon.dee.web.coral.model/'
local function npEndpointId(e)
	return string.format('{"__type":"NPEndpointIdentifier:%s","deviceSerialNumber":"%s","deviceType":"%s"}',
		NP_MODEL, jsonEscape(tostring(e.serial)), jsonEscape(tostring(e.deviceType)))
end
function AlexaApi.castBody(task, target)
	local ep
	if (type(target.members) == 'table' and #target.members > 0) then
		local ids = {}
		for _, m in ipairs(target.members) do ids[#ids + 1] = npEndpointId(m) end
		ep = string.format('{"__type":"NPClusterEndpoint:%s","id":%s,"memberList":[%s]}', NP_MODEL, npEndpointId(target), table.concat(ids, ','))
	else
		ep = string.format('{"__type":"NPSingletonEndpoint:%s","id":%s}', NP_MODEL, npEndpointId(target))
	end
	return string.format('{"taskSessionId":"%s","targetEndpointList":[%s]}', jsonEscape(tostring(task)), ep)
end
-- Speaker groups (Alexa "multi-room music" groups).
AlexaApi.GROUP_TYPE = 'A3C9PE6TNYLTCH'
AlexaApi.SPACE_NAME = 'C4'
-- Speaker groups that stand on their own (the app's multi-room music groups,
-- Amazon's USER_CREATED_MRM). A group made under a room (v2 with spaceId) is
-- that room's speaker group, and Amazon then attaches it to the music of any
-- bigger group holding the same Echos, so the agent never makes that kind.
AlexaApi.GROUP_CREATE_PATH = '/api/wholeHomeAudio/v1/groups'
function AlexaApi.spaceBody()
	return string.format('{"groupType":"APPLIANCE","name":"%s","applianceIds":[],"alexaEnabledDeviceIdentifiers":[],"childIds":[]}', AlexaApi.SPACE_NAME)
end
function AlexaApi.groupBody(name, members, spaceId)
	local list = {}
	for _, m in ipairs(members) do
		list[#list + 1] = string.format('{"dsn":"%s","deviceType":"%s","speakerChannel":"all"}', jsonEscape(tostring(m.serial)), jsonEscape(tostring(m.deviceType)))
	end
	if (spaceId) then
		return string.format('{"groupType":"%s","name":"%s","spaceId":"%s","members":[%s]}', AlexaApi.GROUP_TYPE, jsonEscape(tostring(name)), jsonEscape(tostring(spaceId)), table.concat(list, ','))
	end
	-- the Alexa app's multi-room music group: name, type, custom name, members, and
	-- the request context it adds (made by hand in the app)
	return string.format('{"name":"%s","groupType":"%s","isCustomName":true,"members":[%s],"createOrUpdateClusterRequestContext":{"ingressMetadata":{"platform":"APP","category":"UserCreated"}}}',
		jsonEscape(tostring(name)), AlexaApi.GROUP_TYPE, table.concat(list, ','))
end
function AlexaApi.raw(method, path, body, done)
	withSession(function(ok)
		if (not ok) then done(nil, nil) return end
		alexaRequest(method, alexaBase() .. path, body or '', webHeaders(true), function(code, rbody) done(code, rbody) end, true)
	end)
end

-- The JSON object that starts at position i of text (strings and nesting respected).
local function jsonObjectAt(text, i)
	local depth, inStr, esc = 0, false, false
	for j = i, #text do
		local ch = string.sub(text, j, j)
		if (inStr) then
			if (esc) then esc = false elseif (ch == '\\') then esc = true elseif (ch == '"') then inStr = false end
		elseif (ch == '"') then inStr = true
		elseif (ch == '{') then depth = depth + 1
		elseif (ch == '}') then depth = depth - 1 if (depth == 0) then return string.sub(text, i, j) end
		end
	end
	return nil
end

-- From a list-targets answer: the endpoint whose own id is the target's serial,
-- exactly as Amazon wrote it, and its cast eligibility.
function AlexaApi.targetEndpoint(body, serial)
	body = tostring(body or '')
	local from = 1
	while (true) do
		local s = string.find(body, '"endpoint"%s*:%s*{', from)
		if (s == nil) then return nil end
		local open = string.find(body, '{', s, true)
		local ep = jsonObjectAt(body, open)
		if (ep == nil) then return nil end
		local data = AlexaJsonDecode(ep)
		if (type(data) == 'table' and type(data.id) == 'table' and tostring(data.id.deviceSerialNumber) == tostring(serial)) then
			local before = string.sub(body, math.max(1, s - 200), s)
			local class = string.match(before, '.*"classification"%s*:%s*"([%u_]+)"')
			return ep, class
		end
		from = open + #ep
	end
end

-- The Alexa app's move screen sends the picked group AND each of its Echos as
-- single-Echo targets: [group, {Echo 1}, {Echo 2}, ...]. A group sent alone
-- moved Amazon's record of the session but not the Echos (HTTP 500).
function AlexaApi.withMembers(endpointJson)
	local data = AlexaJsonDecode(endpointJson or '')
	if (type(data) ~= 'table' or type(data.memberList) ~= 'table') then return endpointJson, 0 end
	local parts, n = { endpointJson }, 0
	for _, m in ipairs(data.memberList) do
		if (type(m) == 'table' and m.deviceSerialNumber and m.deviceType) then
			parts[#parts + 1] = string.format('{"__type":"NPSingletonEndpoint:http://internal.amazon.com/coral/com.amazon.dee.web.coral.model/","id":{"deviceSerialNumber":"%s","deviceType":"%s","softwareVersion":null}}',
				jsonEscape(tostring(m.deviceSerialNumber)), jsonEscape(tostring(m.deviceType)))
			n = n + 1
		end
	end
	return table.concat(parts, ','), n
end

function AlexaApi.castRaw(task, endpointJson, controllerJson)
	if (controllerJson) then
		return string.format('{"taskSessionId":"%s","controllerEndpoint":%s,"targetEndpointList":[%s]}', jsonEscape(tostring(task)), controllerJson, endpointJson)
	end
	return string.format('{"taskSessionId":"%s","targetEndpointList":[%s]}', jsonEscape(tostring(task)), endpointJson)
end

-- From a list-media-sessions answer: the endpoint that controls the session
-- (a single Echo: Amazon refuses a group there), as Amazon wrote it.
function AlexaApi.controllerEndpoint(body, task, serial)
	body = tostring(body or '')
	local from = 1
	local single
	while (true) do
		local s = string.find(body, '"endpointList"%s*:%s*%[', from)
		if (s == nil) then break end
		local i = string.find(body, '[', s, true) + 1
		local eps = {}
		while (true) do
			local open = string.find(body, '[{%]]', i)
			if (open == nil or string.sub(body, open, open) == ']') then i = open or #body break end
			local ep = jsonObjectAt(body, open)
			if (ep == nil) then break end
			eps[#eps + 1] = ep
			i = open + #ep
		end
		-- the session this list belongs to: the task id follows or precedes it
		local near = string.sub(body, math.max(1, s - 3000), math.min(#body, i + 6000))
		local mine = (task == nil) or string.find(near, tostring(task), 1, true)
		if (mine) then
			-- Amazon wants a single Echo here: the one asked about, else the first listed
			for _, ep in ipairs(eps) do
				if (string.find(ep, 'NPSingletonEndpoint', 1, true)) then
					if (serial and string.find(ep, '"' .. tostring(serial) .. '"', 1, true)) then return ep end
					single = single or ep
				end
			end
		end
		from = i
	end
	return single
end

-- Move a playing session. dev = an Echo in the session (asks Amazon for the
-- targets it offers); the target's endpoint is sent exactly as listed there.
function AlexaApi.cast(task, target, done, dev, opts)
	local function send(body, how)
		withSession(function(ok)
			if (not ok) then done(nil, how) return end
			alexaRequest('POST', alexaBase() .. '/api/np/cast-media-session', body, webHeaders(true), function(code, rbody)
				AlexaApi.lastCast = AlexaApi.lastCast or { body = body }
				AlexaApi.lastCast.code, AlexaApi.lastCast.answer = code, rbody
				done(code, how, rbody)
			end, true)
		end)
	end
	-- with opts.asId (this agent's own sign-in) the targets are read as the Alexa
	-- app reads them, and nothing is sent unless Amazon lists the target
	local asId = opts and opts.asId
	if (asId == nil and (dev == nil or dev.serial == nil)) then send(AlexaApi.castBody(task, target), 'built') return end
	local who = asId or dev
	AlexaApi.get('/api/np/list-targets?deviceSerialNumber=' .. who.serial .. '&deviceType=' .. who.deviceType ..
		'&taskSessionId=' .. urlencode(tostring(task)) .. (asId and '&softwareVersion=1.0' or ''), function(code, body)
		local ep, class = nil, nil
		if (code == 200) then ep, class = AlexaApi.targetEndpoint(body, target.serial) end
		if (ep == nil and asId) then
			AlexaApi.lastCast = { body = 'not sent: target not in the list Amazon gave this sign-in (HTTP ' .. tostring(code) .. ')' }
			done(nil, 'not in targets read as this sign-in (HTTP ' .. tostring(code) .. ')')
			return
		end
		if (ep == nil) then send(AlexaApi.castBody(task, target), 'built (not in targets, HTTP ' .. tostring(code) .. ')') return end
		if (class == 'DISALLOWED') then done(nil, 'Amazon does not allow moving there now') return end
		-- The Alexa app names the controller by id only ({"id":{serial, type}}): the
		-- group (or Echo) the music plays on now. If Amazon refuses that form, the
		-- full single-Echo endpoint from the session is sent instead (worked 11:48).
		if (opts and opts.controllerId) then
			local ctlId = string.format('{"id":{"deviceSerialNumber":"%s","deviceType":"%s"}}', jsonEscape(tostring(opts.controllerId.serial)), jsonEscape(tostring(opts.controllerId.deviceType)))
			local targets, nMembers = AlexaApi.withMembers(ep)
			local body1 = AlexaApi.castRaw(task, targets, ctlId)
			AlexaApi.lastCast = { body = body1, class = class }
			withSession(function(ok)
				if (not ok) then done(nil, 'not signed in') return end
				alexaRequest('POST', alexaBase() .. '/api/np/cast-media-session', body1, webHeaders(true), function(code, rbody)
					AlexaApi.lastCast.code, AlexaApi.lastCast.answer = code, rbody
					local how1 = 'listed' .. (class and (' ' .. class) or '') .. ', controller ' .. tostring(opts.controllerId.kind or 'id') .. (nMembers > 0 and (', group + ' .. nMembers .. ' Echos') or '')
					if (code and code >= 200 and code < 300) then done(code, how1, rbody) return end
					if (code ~= 400 or asId) then done(code, how1, rbody) return end
					AlexaApi.get('/api/np/list-media-sessions?deviceSerialNumber=' .. dev.serial .. '&deviceType=' .. dev.deviceType, function(c2, b2)
						local ctl = (c2 == 200) and AlexaApi.controllerEndpoint(b2, task, dev.serial) or nil
						local body2 = AlexaApi.castRaw(task, ep, ctl)
						AlexaApi.lastCast.body2 = body2
						send(body2, 'listed' .. (class and (' ' .. class) or '') .. ', id form refused (HTTP 400), then ' .. (ctl and 'controller Echo named' or 'no controller found'))
					end)
				end, true)
			end)
			return
		end
		AlexaApi.get('/api/np/list-media-sessions?deviceSerialNumber=' .. dev.serial .. '&deviceType=' .. dev.deviceType, function(c2, b2)
			local ctl = (c2 == 200) and AlexaApi.controllerEndpoint(b2, task, dev.serial) or nil
			local body2 = AlexaApi.castRaw(task, ep, ctl)
			AlexaApi.lastCast = { body = body2, class = class }
			send(body2, 'listed' .. (class and (' ' .. class) or '') .. (ctl and ', controller Echo named' or ', no controller found'))
		end)
	end)
end

--[[
	Browsing what the Alexa app's "For You" screen offers (recently played,
	stations, recommendations), and starting one of its items on an Echo.
	  GET <alexa>/api/entertainment/v1/screen                    sections, each with a content token
	  GET <alexa>/api/entertainment/v1/mediaCollections?contentToken=   a section's items
	Each item carries its own play request (method, path, body template with
	$dsn and $deviceType); a "browse" item carries a content token of its own.
	Items are kept here under short keys so the drivers never handle tokens.
]]
Alexa.browse = Alexa.browse or { n = 0, items = {} }
local BROWSE_KEEP, BROWSE_MAX_ITEMS = 600, 60

local function browseKeep(entry)
	local b = Alexa.browse
	b.n = b.n + 1
	b.items[tostring(b.n)] = entry
	b.items[tostring(b.n - BROWSE_KEEP)] = nil
	return tostring(b.n)
end

local function browseImage(images)
	local first
	for _, im in ipairs(type(images) == 'table' and images or {}) do
		if (type(im) == 'table' and im.url) then
			if (im.type == 'MEDIUM') then return im.url end
			first = first or im.url
		end
	end
	return first
end

local function browseAction(item)
	local acts = type(item.actions) == 'table' and item.actions or {}
	local pick
	for _, a in ipairs(acts) do
		if (type(a) == 'table' and a.id ~= nil and a.id == item.defaultActionId) then pick = a break end
	end
	if (pick == nil) then
		for _, a in ipairs(acts) do
			if (type(a) == 'table' and (a.type == 'play' or a.type == 'browse')) then pick = a break end
		end
	end
	return pick
end

-- callback(code, list); list entries {id, kind = 'folder'|'play', title, subtitle, image}
function AlexaApi.browse(id, callback)
	id = tostring(id or '')
	if (id == '') then
		AlexaApi.get('/api/entertainment/v1/screen', function(code, body)
			local data = (code == 200) and jsonDecode(body or '') or nil
			if (type(data) ~= 'table') then callback(code, nil) return end
			local list, tokens = {}, {}
			for _, sec in ipairs(type(data.sections) == 'table' and data.sections or {}) do
				local token = type(sec) == 'table' and type(sec.mediaCollection) == 'table' and sec.mediaCollection.contentToken
				if (token and sec.title and sec.title ~= '') then
					list[#list + 1] = { id = 'c' .. browseKeep({ token = token, key = tostring(sec.id or '') }), kind = 'folder', title = tostring(sec.title),
						key = tostring(sec.id or sec.title) }
					if (sec.id == 'RECENTLY_PLAYED') then Alexa.recentToken = token end
					tokens[#tokens + 1] = token
				end
			end
			-- each section shows the cover of its first item; sections with no
			-- items (e.g. a service not linked) are left out (kept 10 minutes)
			Alexa.browseArt = Alexa.browseArt or {}
			local i = 0
			local function nextArt()
				i = i + 1
				local e = list[i]
				if (e == nil) then
					local shown = {}
					for _, x in ipairs(list) do if (not x.empty) then shown[#shown + 1] = x end end
					AlexaApi.pinnedRows(shown, function() callback(code, shown) end, 'top')
					return
				end
				local c = Alexa.browseArt[e.key]
				if (c and os.time() - c.at < 600) then e.image, e.empty = c.url, c.empty nextArt() return end
				AlexaApi.get('/api/entertainment/v1/mediaCollections?contentToken=' .. urlencode(tokens[i]), function(code2, body2)
					local d = (code2 == 200) and jsonDecode(body2 or '') or nil
					if (type(d) == 'table' and d.items) then d = { d } end
					local url
					local count = 0
					for _, col in ipairs(type(d) == 'table' and d or {}) do
						for _, item in ipairs(type(col) == 'table' and type(col.items) == 'table' and col.items or {}) do
							count = count + 1
							url = url or (type(item) == 'table' and browseImage(item.images)) or nil
						end
					end
					e.image = url
					e.empty = (type(d) == 'table' and count == 0) -- answered, nothing in it
					if (type(d) == 'table') then Alexa.browseArt[e.key] = { url = url, empty = e.empty, at = os.time() } end
					nextArt()
				end)
			end
			nextArt()
		end)
		return
	end
	local entry = Alexa.browse.items[string.sub(id, 2)]
	if (string.sub(id, 1, 1) ~= 'c' or type(entry) ~= 'table' or not entry.token) then callback(404, nil) return end
	AlexaApi.get('/api/entertainment/v1/mediaCollections?contentToken=' .. urlencode(entry.token), function(code, body)
		local data = (code == 200) and jsonDecode(body or '') or nil
		if (type(data) ~= 'table') then callback(code, nil) return end
		if (data.items) then data = { data } end
		local list = {}
		for _, col in ipairs(data) do
			for _, item in ipairs(type(col) == 'table' and type(col.items) == 'table' and col.items or {}) do
				if (#list >= BROWSE_MAX_ITEMS) then break end
				local a = type(item) == 'table' and browseAction(item)
				local e
				if (a and a.type == 'play' and a.uri and a.payloadTemplate) then
					e = { id = 'p' .. browseKeep({ method = a.method or 'PUT', uri = a.uri, template = a.payloadTemplate }), kind = 'play' }
				elseif (a and a.type == 'browse' and a.contentToken) then
					e = { id = 'c' .. browseKeep({ token = a.contentToken }), kind = 'folder' }
				end
				if (e) then
					e.title = tostring(item.title or '')
					e.subtitle = tostring(item.subtitle or '')
					e.image = browseImage(item.images)
					list[#list + 1] = e
				end
			end
		end
		if (entry.key == AlexaApi.AMAZON_MUSIC_SECTION) then AlexaApi.pinnedRows(list, function() callback(code, list) end, 'section') return end
		callback(code, list)
	end)
end

--[[
	My Likes and My Soundtrack at the top of the Amazon Music section. Amazon
	gives neither a fixed id: a voice request plays each as a queue made for that
	play. My Likes is played from its Recently Played entry (Amazon's own play
	request) when it is there; otherwise, and always for My Soundtrack, the row
	asks the Echo to play it from Amazon Music, the same music step an Alexa
	routine uses (Alexa.Music.PlaySearchPhrase).
]]
AlexaApi.AMAZON_MUSIC_SECTION = 'Mobile.ForYou.AmazonMusicRecommendations'
AlexaApi.ICON_BASE = 'https://raw.githubusercontent.com/theoryav/control4-echo-show/main/src/device/www/icons/browse/'
AlexaApi.PINNED = {
	-- asked for in words (the typed Voice Request), so Alexa keeps them as a
	-- playlist / station with their name; their Recently Played entries load
	-- the songs but Alexa no longer knows them as a playlist
	{ title = 'My Likes', icon = 'my_likes', provider = 'AMAZON_MUSIC', voice = { title = 'My Likes', kind = 'PLAYLIST', provider = 'AMAZON_MUSIC', myLikes = true } },
	{ title = 'My Soundtrack', icon = 'my_soundtrack', provider = 'AMAZON_MUSIC', voice = { title = 'My Soundtrack', provider = 'AMAZON_MUSIC', noShuffle = true } },
}
AlexaApi.PLACE_SECTION, AlexaApi.PLACE_TOP, AlexaApi.PLACE_OFF = 'In Music from Amazon Music', 'First Page, under Now Playing', 'Off'
-- music services Alexa can be asked to play from by name: service name -> id
AlexaApi.PROVIDERS = {
	['amazon music'] = 'AMAZON_MUSIC', ['iheartradio'] = 'I_HEART_RADIO', ['tunein'] = 'TUNEIN', ['spotify'] = 'SPOTIFY',
	['apple music'] = 'APPLE_MUSIC', ['deezer'] = 'DEEZER', ['siriusxm'] = 'SIRIUSXM', ['pandora'] = 'PANDORA',
}
AlexaApi.SERVICE_NAMES = { AMAZON_MUSIC = 'Amazon Music', I_HEART_RADIO = 'iHeartRadio', TUNEIN = 'TuneIn', SPOTIFY = 'Spotify',
	APPLE_MUSIC = 'Apple Music', DEEZER = 'Deezer', SIRIUSXM = 'SiriusXM', PANDORA = 'Pandora' }

function AlexaApi.placement()
	local v = Properties and Properties['My Likes and My Soundtrack']
	if (v == AlexaApi.PLACE_TOP or v == AlexaApi.PLACE_OFF) then return v end
	return AlexaApi.PLACE_SECTION
end
-- Rows captured from what was playing, kept by the agent:
-- { {name, provider, kind, play, slot, cid}, ... } in slot order. slot is the
-- Captured Station field number (fixed: clearing one leaves a gap, the next
-- capture fills the lowest gap). cid is the station's own id ("S1", "S2"...),
-- never reused, so programming keeps playing the same station whatever is
-- renamed or cleared.
function AlexaApi.newCid()
	PersistData = PersistData or {}
	PersistData.captureNextId = (tonumber(PersistData.captureNextId) or 0) + 1
	return 'S' .. PersistData.captureNextId
end
function AlexaApi.captured()
	PersistData = PersistData or {}
	PersistData.capturedRows = PersistData.capturedRows or {}
	local rows = PersistData.capturedRows
	local used = {}
	for _, c in ipairs(rows) do if (c.slot) then used[c.slot] = true end end
	for _, c in ipairs(rows) do
		if (c.slot == nil) then local n = 1 while (used[n]) do n = n + 1 end c.slot = n used[n] = true end
		if (c.cid == nil) then c.cid = AlexaApi.newCid() end
		if (c.title == nil) then c.title = c.name end -- the title Amazon lists it under (the name shown can be edited)
	end
	table.sort(rows, function(a, b) return a.slot < b.slot end)
	return rows
end
function AlexaApi.freeSlot(max)
	local used = {}
	for _, c in ipairs(AlexaApi.captured()) do used[c.slot] = true end
	for n = 1, max do if (not used[n]) then return n end end
	return nil
end
--[[
	How a captured station is played (its own setting, kept with its id):
	  Voice Request (default): the agent types to Alexa the words a person would
	    say ("play <title> playlist from Amazon Music"), so Alexa knows it is a
	    playlist or station and names it when asked. Alexa can sometimes pick
	    something else for the words.
	  Saved Request: Amazon's own play request saved from the Recently Played
	    entry: all the playlist's songs are loaded and play on, but Alexa no
	    longer knows them as a playlist (no playlist name; asked what's
	    playing, it names only the current song), so it can't be captured
	    again while it plays that way.
]]
AlexaApi.METHOD_VOICE = 'Voice Request'
AlexaApi.METHOD_SAVED = 'Saved Request'
function AlexaApi.playMethod(c)
	return (c and c.method == AlexaApi.METHOD_SAVED) and AlexaApi.METHOD_SAVED or AlexaApi.METHOD_VOICE
end
-- Shuffle: only for what Amazon reported as a PLAYLIST at capture. Stations,
-- and anything of unknown type, never get a shuffle word or command (on or
-- off). c.shuffle: nil/true = On. My Likes follows My Likes Shuffle.
function AlexaApi.canShuffle(c)
	return c ~= nil and not c.noShuffle and c.kind == 'PLAYLIST'
end
function AlexaApi.shuffleOn(c)
	if (not AlexaApi.canShuffle(c)) then return nil end
	if (c.myLikes) then return (Properties and Properties['My Likes Shuffle']) ~= 'Off' end
	return c.shuffle ~= false
end
-- A few seconds after the music started: set shuffle as chosen (Off really
-- plays in order, even if shuffle was left on before). Sent to the Echo or
-- group it plays on.
function AlexaApi.applyShuffle(dev, c)
	local on = AlexaApi.shuffleOn(c)
	if (on == nil) then return end
	C4:SetTimer(5000, function()
		AlexaApi.npCommand(dev, on and 'ShuffleOn' or 'ShuffleOff', function(code)
			AlexaApi.lastShuffle = string.format('shuffle %s (HTTP %s)', on and 'on' or 'off', tostring(code))
		end)
	end)
end
-- The words for a Voice Request; dev is the Echo or group it plays on.
function AlexaApi.voicePhrase(c, dev)
	local title = tostring(c.title or c.name)
	local low = string.lower(title)
	local what = ''
	if (c.kind == 'PLAYLIST' and not string.find(low, 'playlist', 1, true)) then what = ' playlist'
	elseif (c.kind == 'STATION' and not string.find(low, 'station', 1, true) and not string.find(low, 'radio', 1, true)) then what = ' station' end
	local service = AlexaApi.SERVICE_NAMES[c.provider or 'AMAZON_MUSIC'] or 'Amazon Music'
	local text = ((AlexaApi.shuffleOn(c) == true) and 'shuffle ' or 'play ') .. title .. what .. ' from ' .. service
	if (dev and dev.group) then text = text .. ' on ' .. tostring(dev.name or string.gsub(tostring(dev.label or ''), '%s*%(group%)$', '')) end
	return text
end
-- Voice Request: typed to Alexa on the Echo (for a group: on one of its Echos,
-- naming the group). A check 8 s later records what started. done(code)
function AlexaApi.playVoice(dev, c, done)
	local on = dev
	if (dev.group) then
		on = nil
		for _, m in ipairs(dev.members or {}) do if (not m.other and m.serial and m.deviceType) then on = m break end end
		if (on == nil) then done(404) return end
	end
	local text = AlexaApi.voicePhrase(c, dev)
	AlexaApi.textCommand(on, text, function(code)
		local sent = string.format('Voice Request "%s" sent to %s (HTTP %s)', text, tostring(dev.label or dev.name or 'the Echo'), tostring(code))
		AlexaApi.lastVoice = sent
		if (AlexaHost.onCaptureNote) then pcall(AlexaHost.onCaptureNote, sent .. '; checking what started...') end
		done(code)
		if (code and code >= 200 and code < 300) then
			AlexaApi.applyShuffle(dev, c)
			C4:SetTimer(8000, function()
				AlexaApi.get(AlexaApi.allSessionsPath(), function(c2, body)
					local data = (c2 == 200) and jsonDecode(body or '') or nil
					local what = 'nothing playing there yet'
					for _, sess in ipairs(type(data) == 'table' and type(data.mediaSessionList) == 'table' and data.mediaSessionList or {}) do
						local hit = false
						for _, ep in ipairs(type(sess) == 'table' and type(sess.endpointList) == 'table' and sess.endpointList or {}) do
							local id = type(ep) == 'table' and type(ep.id) == 'table' and ep.id or {}
							if (id.deviceSerialNumber == on.serial or id.deviceSerialNumber == dev.serial) then hit = true end
						end
						local np = hit and sess.nowPlayingData
						if (type(np) == 'table' and np.playerState == 'PLAYING') then
							local info = type(np.infoText) == 'table' and np.infoText or {}
							local meta = tostring(string.match(tostring(type(np.mediaReference) == 'table' and np.mediaReference.value or ''), 'metadataType\\?"%s*:%s*\\?"(%u+)') or '?')
							what = string.format('now playing "%s" / %s (%s)', tostring(info.title or '?'), tostring(info.subText2 or info.subText1 or ''), meta)
							break
						end
					end
					AlexaApi.lastVoice = sent .. '; after 8 s: ' .. what
					if (AlexaHost.onCaptureNote) then pcall(AlexaHost.onCaptureNote, AlexaApi.lastVoice) end
				end)
			end)
		end
	end)
end
function AlexaApi.capturedById(cid)
	for _, c in ipairs(AlexaApi.captured()) do if (c.cid == cid) then return c end end
	return nil
end
-- Play one captured station on an Echo or group (dev = {serial, deviceType}),
-- the same request the For You row sends. done(code)
function AlexaApi.playCaptured(dev, c, done)
	if (AlexaApi.playMethod(c) == AlexaApi.METHOD_VOICE) then AlexaApi.playVoice(dev, c, done) return end
	if (type(c.play) ~= 'table' or not c.play.uri or not c.play.template) then
		AlexaApi.captureNote = string.format('"%s" has no saved play request: play it again and capture it again', tostring(c.name))
		if (AlexaHost.onCaptureNote) then pcall(AlexaHost.onCaptureNote, AlexaApi.captureNote) end
		done(404) return
	end
	local id = 'p' .. browseKeep({ method = c.play.method or 'PUT', uri = c.play.uri, template = c.play.template, captured = true, title = c.name, row = c })
	AlexaApi.playItem(dev, id, done)
end

-- The rows that belong in one place ('section' = Music from Amazon Music,
-- 'top' = the first page). My Likes and My Soundtrack follow the setting (none
-- when Off); a captured row goes with them when it is from Amazon Music and the
-- setting is the Amazon Music section, otherwise on the first page.
function AlexaApi.rowsFor(where)
	local place = AlexaApi.placement()
	local rows = {}
	local builtin = (place == AlexaApi.PLACE_SECTION and 'section') or (place == AlexaApi.PLACE_TOP and 'top') or nil
	if (builtin == where) then for _, p in ipairs(AlexaApi.PINNED) do rows[#rows + 1] = p end end
	for _, c in ipairs(AlexaApi.captured()) do
		local at = (place == AlexaApi.PLACE_SECTION and c.provider == 'AMAZON_MUSIC') and 'section' or 'top'
		-- Amazon Music: played from its Recently Played entry (Amazon's own play
		-- request for that exact playlist or station) while it is listed there
		if (at == where) then rows[#rows + 1] = { title = c.name, match = c.title or c.name, provider = c.provider, captured = true, kind = c.kind, recent = true, row = c } end
	end
	return rows
end

--[[
	My Likes and My Soundtrack (and captured rows). Amazon gives neither a fixed
	id: a voice request plays each as a queue made for that play. Both are
	asked for in words (Voice Request), like a captured row set to Voice
	Request; a captured row set to Saved Request plays its Recently Played
	entry (by its exact title). Otherwise the Echo is asked to play it from its music service by
	name, the music step an Alexa routine uses (Alexa.Music.PlaySearchPhrase);
	a captured row adds "playlist" or "station" so the search doesn't pick a song.
]]
function AlexaApi.pinnedRows(list, done, where)
	local pins = AlexaApi.rowsFor(where or 'section')
	if (#pins == 0) then done() return end
	local function add(found)
		for i = #pins, 1, -1 do
			local pin = pins[i]
			local a = found[pin.match or pin.title]
			local e
			-- by name (last resort): say what it is, so a search doesn't pick a song
			local phrase = pin.title
			if (pin.kind == 'PLAYLIST' and not string.find(string.lower(phrase), 'playlist', 1, true)) then phrase = phrase .. ' playlist'
			elseif (pin.kind == 'STATION' and not string.find(string.lower(phrase), 'station', 1, true)) then phrase = phrase .. ' station' end
			local saved = pin.row and type(pin.row.play) == 'table' and pin.row.play or nil
			if (a and pin.row) then pin.row.play = { method = a.method or 'PUT', uri = a.uri, template = a.payloadTemplate } end -- kept for when it drops off Recently Played
			if (pin.voice) then
				e = { id = 'v' .. browseKeep({ row = pin.voice, title = pin.title }) }
			elseif (pin.captured and pin.row and AlexaApi.playMethod(pin.row) == AlexaApi.METHOD_VOICE) then
				-- Voice Request: Alexa is asked in words, so it keeps the playlist's name
				e = { id = 'v' .. browseKeep({ captured = true, row = pin.row, title = pin.title }) }
			elseif (a) then
				e = { id = 'p' .. browseKeep({ method = a.method or 'PUT', uri = a.uri, template = a.payloadTemplate, captured = pin.captured, title = pin.title, row = pin.row }) }
			elseif (saved and saved.uri and saved.template) then
				-- Amazon's request saved from Recently Played (never a search by name)
				e = { id = 'p' .. browseKeep({ method = saved.method or 'PUT', uri = saved.uri, template = saved.template, captured = true, title = pin.title, row = pin.row }) }
			elseif (pin.captured) then
				-- captured before requests were saved and no longer listed: nothing to play
				e = { id = 'x' .. browseKeep({ captured = true, title = pin.title }) }
			else
				e = { id = 'r' .. browseKeep({ phrase = phrase, provider = pin.provider or 'AMAZON_MUSIC' }) }
			end
			e.kind, e.title = 'play', pin.title
			e.subtitle = AlexaApi.SERVICE_NAMES[pin.provider or 'AMAZON_MUSIC'] or 'Amazon Music'
			if (pin.icon) then e.image = AlexaApi.ICON_BASE .. pin.icon .. '.png' end
			-- Amazon's own row of the same name (if it ever lists one) is dropped
			for j = #list, 1, -1 do if (list[j].title == pin.title and list[j].kind ~= 'folder') then table.remove(list, j) end end
			table.insert(list, 1, e)
		end
		done()
	end
	local wantRecent = false
	for _, p in ipairs(pins) do if (p.recent) then wantRecent = true end end
	if (not wantRecent or not Alexa.recentToken) then add({}) return end
	AlexaApi.get('/api/entertainment/v1/mediaCollections?contentToken=' .. urlencode(Alexa.recentToken), function(code, body)
		local data = (code == 200) and jsonDecode(body or '') or nil
		if (type(data) == 'table' and data.items) then data = { data } end
		local found = {}
		for _, col in ipairs(type(data) == 'table' and data or {}) do
			for _, item in ipairs(type(col) == 'table' and type(col.items) == 'table' and col.items or {}) do
				local a = type(item) == 'table' and browseAction(item)
				for _, pin in ipairs(pins) do
					if (pin.recent and a and a.type == 'play' and a.uri and a.payloadTemplate and item.title == (pin.match or pin.title) and not found[pin.match or pin.title]
						and (pin.captured or item.providerId == 'AMAZON_MUSIC')) then found[pin.match or pin.title] = a end
				end
			end
		end
		add(found)
	end)
end

-- Capture what is playing: every playlist or station playing now on any Echo
-- (one read of all sessions) becomes a captured row, played again by name.
-- Only a playlist or station (or a radio station) has a name Alexa can be asked
-- for; a song or album played on its own does not. done(added, lines)
function AlexaApi.captureParse(np)
	local info = type(np.infoText) == 'table' and np.infoText or {}
	local service = type(np.provider) == 'table' and tostring(np.provider.providerName or '') or ''
	local provider = AlexaApi.PROVIDERS[string.lower(service)]
	local meta
	local ref = type(np.mediaReference) == 'table' and np.mediaReference.value
	local refData = type(ref) == 'string' and jsonDecode(ref) or nil
	if (type(refData) == 'table' and type(refData.content) == 'table') then meta = refData.content.metadataType end
	local name
	if (meta == 'PLAYLIST' or meta == 'STATION') then name = info.subText2
	elseif (provider and provider ~= 'AMAZON_MUSIC' and (info.subText1 == nil or info.subText1 == '')) then name = info.title end
	name = type(name) == 'string' and (name:gsub('^%s+', ''):gsub('%s+$', '')) or nil
	if (provider == nil) then return nil, string.format('"%s" not captured: %s is not a music service Alexa can be asked to play from', tostring(info.title or '?'), service ~= '' and service or 'its service') end
	if (name == nil or name == '') then return nil, string.format('"%s" skipped: a single song or album (playing or paused on an Echo); only playlists and stations are captured', tostring(info.title or '?')) end
	return { name = name, provider = provider, kind = meta }, service
end

-- Every session in the household: Amazon wants one Echo named in the request
-- (400 without), and the answer lists the sessions on every Echo.
function AlexaApi.allSessionsPath()
	for _, d in ipairs(Alexa.devices or {}) do
		if (not d.group and d.serial and d.deviceType) then
			return '/api/np/list-media-sessions?deviceSerialNumber=' .. tostring(d.serial) .. '&deviceType=' .. tostring(d.deviceType)
		end
	end
	return '/api/np/list-media-sessions'
end
-- Amazon Music play requests in Recently Played, by title. done(map)
function AlexaApi.recentActions(done)
	local function read(token)
		AlexaApi.get('/api/entertainment/v1/mediaCollections?contentToken=' .. urlencode(token), function(code, body)
			local data = (code == 200) and jsonDecode(body or '') or nil
			if (type(data) == 'table' and data.items) then data = { data } end
			local found = {}
			for _, col in ipairs(type(data) == 'table' and data or {}) do
				for _, item in ipairs(type(col) == 'table' and type(col.items) == 'table' and col.items or {}) do
					local a = type(item) == 'table' and browseAction(item)
					if (a and a.type == 'play' and a.uri and a.payloadTemplate and item.title and not found[item.title]) then found[item.title] = a end
				end
			end
			done(found, code)
		end)
	end
	if (Alexa.recentToken) then read(Alexa.recentToken) return end
	AlexaApi.get('/api/entertainment/v1/screen', function(code, body)
		local data = (code == 200) and jsonDecode(body or '') or nil
		for _, sec in ipairs(type(data) == 'table' and type(data.sections) == 'table' and data.sections or {}) do
			if (type(sec) == 'table' and sec.id == 'RECENTLY_PLAYED' and type(sec.mediaCollection) == 'table' and sec.mediaCollection.contentToken) then
				Alexa.recentToken = sec.mediaCollection.contentToken
			end
		end
		if (Alexa.recentToken) then read(Alexa.recentToken) else done({}, code) end
	end)
end
-- Captured Amazon Music rows keep Amazon's own play request from Recently
-- Played (the same request the app sends for that entry), so they play that
-- exact item also after it drops off the list. done(saved count)
function AlexaApi.saveRecentPlays(done)
	local want = false
	for _, c in ipairs(AlexaApi.captured()) do if (c.play == nil) then want = true end end
	if (not want) then done(0) return end
	AlexaApi.recentActions(function(found)
		local n = 0
		for _, c in ipairs(AlexaApi.captured()) do
			local a = found[c.title or c.name]
			if (c.play == nil and a) then
				c.play = { method = a.method or 'PUT', uri = a.uri, template = a.payloadTemplate }
				n = n + 1
			end
		end
		done(n)
	end)
end
function AlexaApi.captureNow(max, done)
	AlexaApi.get(AlexaApi.allSessionsPath(), function(code, body)
		local data = (code == 200) and jsonDecode(body or '') or nil
		if (type(data) ~= 'table') then
			local why = (code == nil) and 'Error: no answer from Amazon (not signed in, or no internet connection)'
				or string.format('Error: Amazon refused the request to read what is playing (HTTP %s)', tostring(code))
			done(0, { why }) return
		end
		local cands, lines, seen, skips = {}, {}, {}, {}
		for _, sess in ipairs(type(data.mediaSessionList) == 'table' and data.mediaSessionList or {}) do
			local np = type(sess) == 'table' and sess.nowPlayingData
			if (type(np) == 'table' and (np.playerState == 'PLAYING' or np.playerState == 'PAUSED')) then
				local row, why = AlexaApi.captureParse(np)
				if (row == nil) then skips[#skips + 1] = why
				elseif (not seen[row.provider .. '|' .. row.name]) then
					seen[row.provider .. '|' .. row.name] = true
					cands[#cands + 1] = { row = row, service = why }
				end
			end
		end
		if (#cands == 0) then
			lines = skips
			if (#lines == 0) then lines[1] = 'nothing is playing on any Echo' end
			done(0, lines)
			return
		end
		AlexaApi.captureCands(cands, skips, max, done)
	end)
end
-- Match candidates (what was playing) against Recently Played and save them.
-- done(added, lines, pending): pending = candidates not in Recently Played yet
-- (their lines are in lines too), so the agent can check again later.
function AlexaApi.captureCands(cands, skips, max, done)
	local lines = {}
	-- only what Recently Played lists is captured, with Amazon's own play
	-- request for that entry (never a search by name)
	AlexaApi.recentActions(function(found, rcode)
		if (rcode ~= 200) then
			lines[#lines + 1] = (rcode == nil) and 'Error: no answer from Amazon when reading Recently Played (not signed in, or no internet connection)'
				or string.format('Error: Amazon refused the request to read Recently Played (HTTP %s)', tostring(rcode))
			done(0, lines, cands, true)
			return
		end
		local rows, added, updated, pending = AlexaApi.captured(), 0, 0, {}
		for _, cd in ipairs(cands) do
			local row, service = cd.row, cd.service
			local a = found[row.name]
			local have
			for _, c in ipairs(rows) do if ((c.title or c.name) == row.name and c.provider == row.provider) then have = c end end
			if (have and a) then
				-- captured again: refresh its saved request, keep its field and id
				local same = type(have.play) == 'table' and have.play.uri == a.uri and have.play.template == a.payloadTemplate
				have.play = { method = a.method or 'PUT', uri = a.uri, template = a.payloadTemplate }
				have.kind = row.kind or have.kind
				if (same) then lines[#lines + 1] = string.format('"%s" (%s) was already captured (Captured Station %d, play request unchanged)', have.name, service, have.slot)
				else updated = updated + 1 lines[#lines + 1] = string.format('updated "%s" (%s): Captured Station %d has a fresh play request, same field and id', have.name, service, have.slot) end
			elseif (a == nil) then
				pending[#pending + 1] = cd
				lines[#lines + 1] = string.format('"%s" (%s) not captured: it is not in Recently Played yet (it can take a minute to show up there); try again shortly', row.name, service)
			elseif (#rows >= max) then lines[#lines + 1] = string.format('"%s" not captured: all %d Captured Station fields are used, clear one first', row.name, max)
			else
				local new = { name = row.name, provider = row.provider, kind = row.kind }
				new.play = { method = a.method or 'PUT', uri = a.uri, template = a.payloadTemplate }
				new.slot, new.cid, new.title = AlexaApi.freeSlot(max), AlexaApi.newCid(), row.name
				rows[#rows + 1] = new
				table.sort(rows, function(x, y) return x.slot < y.slot end)
				added = added + 1
				lines[#lines + 1] = string.format('captured "%s" (%s)', row.name, service)
			end
		end
		for _, l in ipairs(skips or {}) do lines[#lines + 1] = l end -- results first, skipped songs last
		if ((added > 0 or updated > 0) and AlexaHost.onCaptured) then pcall(AlexaHost.onCaptured) end
		done(added, lines, pending)
	end)
end

-- Announcement: typed text that Alexa says on one or more Echos (the routine
-- announcement step). devs = { {serial, deviceType}, ... }. done(code)
function AlexaApi.announce(devs, text, done, retried)
	withSession(function(ok)
		if (not ok) then done(nil) return end
		local _, r = region()
		local targets = {}
		for _, d in ipairs(devs) do
			targets[#targets + 1] = string.format('{"deviceSerialNumber":"%s","deviceTypeId":"%s"}', jsonEscape(tostring(d.serial)), jsonEscape(tostring(d.deviceType)))
		end
		local t = jsonEscape(text)
		local cid = jsonEscape(tostring(Alexa.customerId))
		local payload = string.format('{"expireAfter":"PT5S","content":[{"locale":"%s","display":{"title":"Control4","body":"%s"},"speak":{"type":"text","value":"%s"}}],' ..
			'"target":{"customerId":"%s","devices":[%s]},"customerId":"%s"}', r.locale, t, t, cid, table.concat(targets, ','), cid)
		local node = '{"@type":"com.amazon.alexa.behaviors.model.OpaquePayloadOperationNode","type":"AlexaAnnouncement","skillId":"amzn1.ask.1p.routines.messaging","operationPayload":' .. payload .. '}'
		local seq = '{"@type":"com.amazon.alexa.behaviors.model.Sequence","startNode":{"@type":"com.amazon.alexa.behaviors.model.ParallelNode","nodesToExecute":[' .. node .. ']}}'
		local body = '{"behaviorId":"PREVIEW","sequenceJson":"' .. jsonEscape(seq) .. '","status":"ENABLED"}'
		alexaRequest('POST', alexaBase() .. '/api/behaviors/preview', body, webHeaders(true), function(code, _, responses)
			if ((code == 401 or code == 403) and not retried) then
				Alexa.session = nil
				AlexaApi.announce(devs, text, done, true)
				return
			end
			done(code, retryAfterMs(responses))
		end, true)
	end)
end

-- Play music on one Echo by name from a music service, the routine music step
-- (checked with Amazon first, as the Alexa app does when a routine is saved).
-- done(code)
function AlexaApi.playSearch(dev, phrase, provider, done, retried)
	withSession(function(ok)
		if (not ok) then done(nil) return end
		local _, r = region()
		local payload = string.format('{"deviceType":"%s","deviceSerialNumber":"%s","locale":"%s","customerId":"%s","searchPhrase":"%s","sanitizedSearchPhrase":"%s","musicProviderId":"%s"}',
			jsonEscape(tostring(dev.deviceType)), jsonEscape(tostring(dev.serial)), r.locale, jsonEscape(tostring(Alexa.customerId)),
			jsonEscape(phrase), jsonEscape(string.lower(phrase)), jsonEscape(provider or 'AMAZON_MUSIC'))
		local function run(opPayload)
			local node = '{"@type":"com.amazon.alexa.behaviors.model.OpaquePayloadOperationNode","type":"Alexa.Music.PlaySearchPhrase","operationPayload":' .. opPayload .. '}'
			local seq = '{"@type":"com.amazon.alexa.behaviors.model.Sequence","startNode":{"@type":"com.amazon.alexa.behaviors.model.ParallelNode","nodesToExecute":[' .. node .. ']}}'
			local body = '{"behaviorId":"PREVIEW","sequenceJson":"' .. jsonEscape(seq) .. '","status":"ENABLED"}'
			alexaRequest('POST', alexaBase() .. '/api/behaviors/preview', body, webHeaders(true), function(code, _, responses)
				if ((code == 401 or code == 403) and not retried) then
					Alexa.session = nil
					AlexaApi.playSearch(dev, phrase, provider, done, true)
					return
				end
				done(code, retryAfterMs(responses))
			end, true)
		end
		local check = '{"type":"Alexa.Music.PlaySearchPhrase","operationPayload":"' .. jsonEscape(payload) .. '"}'
		alexaRequest('POST', alexaBase() .. '/api/behaviors/operation/validate', check, webHeaders(true), function(code, rbody)
			local d = (code == 200) and jsonDecode(rbody or '') or nil
			local op = type(d) == 'table' and d.result == 'VALID' and d.operationPayload
			if (type(op) == 'string' and op ~= '') then run(op) else run(payload) end
		end, true)
	end)
end

-- Start a browsed item on one Echo. done(code)
function AlexaApi.playItem(dev, id, done, retried)
	id = tostring(id or '')
	local e = Alexa.browse.items[string.sub(id, 2)]
	if (string.sub(id, 1, 1) == 'v' and type(e) == 'table' and e.row) then AlexaApi.playVoice(dev, e.row, done) return end
	if (string.sub(id, 1, 1) == 'r' and type(e) == 'table' and e.phrase) then AlexaApi.playSearch(dev, e.phrase, e.provider, done) return end
	if (string.sub(id, 1, 1) == 'x' and type(e) == 'table') then
		AlexaApi.captureNote = string.format('"%s" has no saved play request and is no longer in Recently Played: play it again and capture it again', tostring(e.title))
		if (AlexaHost.onCaptureNote) then pcall(AlexaHost.onCaptureNote, AlexaApi.captureNote) end
		done(404) return
	end
	if (string.sub(id, 1, 1) ~= 'p' or type(e) ~= 'table' or not e.uri) then done(404) return end
	local body = string.gsub(e.template, '%$dsn', function() return tostring(dev.serial) end)
	body = string.gsub(body, '%$deviceType', function() return tostring(dev.deviceType) end)
	withSession(function(ok)
		if (not ok) then done(nil) return end
		local path = e.uri
		if (not string.find(path, '^https?://')) then path = alexaBase() .. path end
		alexaRequest(e.method or 'PUT', path, body, webHeaders(true), function(code)
			if ((code == 401 or code == 403) and not retried) then
				Alexa.session = nil
				AlexaApi.playItem(dev, id, done, true)
				return
			end
			if (code and code >= 200 and code < 300 and e.row) then AlexaApi.applyShuffle(dev, e.row) end
			if ((code == nil or code < 200 or code >= 300) and e.captured) then
				AlexaApi.captureNote = string.format('"%s" could not be played (HTTP %s): Amazon no longer accepts its saved request; play it again and capture it again', tostring(e.title), tostring(code))
		if (AlexaHost.onCaptureNote) then pcall(AlexaHost.onCaptureNote, AlexaApi.captureNote) end
			end
			done(code)
		end, true)
	end)
end

-- Stop on one Echo, the same as saying "Alexa, stop" to it: playback ends and
-- the Echo goes back to its home screen. done(code)
function AlexaApi.stopDevice(dev, done, retried)
	withSession(function(ok)
		if (not ok) then done(nil) return end
		local _, r = region()
		local node = string.format(
			'{\\"@type\\":\\"com.amazon.alexa.behaviors.model.OpaquePayloadOperationNode\\",\\"type\\":\\"Alexa.DeviceControls.Stop\\",' ..
			'\\"operationPayload\\":{\\"customerId\\":\\"%s\\",\\"devices\\":[{\\"deviceSerialNumber\\":\\"%s\\",\\"deviceType\\":\\"%s\\"}],' ..
			'\\"isAssociatedDevice\\":false,\\"locale\\":\\"%s\\"}}',
			tostring(Alexa.customerId), tostring(dev.serial), tostring(dev.deviceType), r.locale)
		local body = '{"behaviorId":"PREVIEW","sequenceJson":"{\\"@type\\":\\"com.amazon.alexa.behaviors.model.Sequence\\",' ..
			'\\"startNode\\":{\\"@type\\":\\"com.amazon.alexa.behaviors.model.ParallelNode\\",\\"nodesToExecute\\":[' .. node .. ']}}","status":"ENABLED"}'
		alexaRequest('POST', alexaBase() .. '/api/behaviors/preview', body, webHeaders(true), function(code, _, responses)
			if ((code == 401 or code == 403) and not retried) then
				Alexa.session = nil
				AlexaApi.stopDevice(dev, done, true)
				return
			end
			done(code, retryAfterMs(responses))
		end, true)
	end)
end

-- Say something to one Echo as if it were spoken (e.g. "go home"). done(code)
function AlexaApi.textCommand(dev, text, done, retried)
	withSession(function(ok)
		if (not ok) then done(nil) return end
		local _, r = region()
		local node = string.format(
			'{\\"@type\\":\\"com.amazon.alexa.behaviors.model.OpaquePayloadOperationNode\\",\\"type\\":\\"Alexa.TextCommand\\",' ..
			'\\"skillId\\":\\"amzn1.ask.1p.tellalexa\\",\\"operationPayload\\":{\\"deviceType\\":\\"%s\\",\\"deviceSerialNumber\\":\\"%s\\",' ..
			'\\"customerId\\":\\"%s\\",\\"locale\\":\\"%s\\",\\"text\\":\\"%s\\"}}',
			tostring(dev.deviceType), tostring(dev.serial), tostring(Alexa.customerId), r.locale, jsonEscape(jsonEscape(text)))
		local body = '{"behaviorId":"PREVIEW","sequenceJson":"{\\"@type\\":\\"com.amazon.alexa.behaviors.model.Sequence\\",' ..
			'\\"startNode\\":{\\"@type\\":\\"com.amazon.alexa.behaviors.model.ParallelNode\\",\\"nodesToExecute\\":[' .. node .. ']}}","status":"ENABLED"}'
		alexaRequest('POST', alexaBase() .. '/api/behaviors/preview', body, webHeaders(true), function(code, _, responses)
			if ((code == 401 or code == 403) and not retried) then
				Alexa.session = nil
				AlexaApi.textCommand(dev, text, done, true)
				return
			end
			done(code, retryAfterMs(responses))
		end, true)
	end)
end

-- callback(map serial -> { volume = n, muted = bool } or nil, code)
function AlexaApi.readVolumes(callback)
	cachedRead('volCache', '/api/devices/deviceType/dsn/audio/v1/allDeviceVolumes', function(data)
		if (type(data) ~= 'table') then return nil end
		local map = {}
		for _, v in ipairs(data.volumes or {}) do
			if (v.dsn and tonumber(v.speakerVolume)) then
				map[v.dsn] = { volume = tonumber(v.speakerVolume), muted = (v.speakerMuted == true) }
			end
		end
		return map
	end, callback)
end

-- callback(map serial -> enabled (bool) or nil, code)
function AlexaApi.readDnd(callback)
	cachedRead('dndCache', '/api/dnd/device-status-list', function(data)
		if (type(data) ~= 'table') then return nil end
		local map = {}
		for _, v in ipairs(data.doNotDisturbDeviceStatusList or {}) do
			if (v.deviceSerialNumber) then map[v.deviceSerialNumber] = (v.enabled == true) end
		end
		return map
	end, callback)
end

--------------------------------------------------------------------------------
-- Sign-in inside the driver (no download needed)
--
-- Amazon's device-registration sign-in (OAuth with PKCE), done without a proxy:
--   1. The Alexa Sign-in tab (or "Alexa: Create Sign-in Link") builds an Amazon
--      sign-in link.
--   2. The user opens it in any browser and signs in. Amazon then shows a mostly
--      blank amazon.com/ap/maplanding page whose address holds a one-time code.
--   3. The user pastes that address back.
--   4. The driver registers with api.amazon.com/auth/register and keeps the
--      refresh token it returns. The user's password never reaches the driver.
--------------------------------------------------------------------------------
local SIGNIN_BASE = 'amazon.com' -- all western marketplaces sign in on amazon.com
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
	print('Alexa sign-in link (open in a browser, sign in, then copy the address of the page you land on into "Alexa Sign-in Address"):')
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
	if (fromPage and (fromPage.deviceId or fromPage.verifier)) then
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

	local appName = AlexaHost.appName or 'Control4 Echo'
	local frc = C4:Base64Encode(randomBytes(313))
	local appSerial = toHex(randomBytes(16))
	local body = '{"requested_extensions":["device_info","customer_info"],' ..
		'"cookies":{"website_cookies":[],"domain":".' .. SIGNIN_BASE .. '"},' ..
		'"registration_data":{"domain":"Device","app_version":' .. jsonStr(SIGNIN_APP_VERSION) .. ',' ..
			'"device_type":"A2IVLV5VM2W81","device_name":' .. jsonStr('%FIRST_NAME%\'s%DUPE_STRATEGY_1ST%' .. appName) .. ',' ..
			'"os_version":"18.3.1","device_serial":' .. jsonStr(appSerial) .. ',' ..
			'"device_model":"iPhone","app_name":' .. jsonStr(appName) .. ',"software_version":"1"},' ..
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
		local data = jsonDecode(rbody or '')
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
		-- the identity this sign-in registered as (the Alexa app names itself as a move's controller)
		local info = data.response.success.extensions and data.response.success.extensions.device_info
		PersistData.alexaAppSerial = (info and info.device_serial_number) or appSerial
		C4:UpdateProperty('Alexa Refresh Token', token)
		C4:UpdateProperty('Alexa Sign-in Link', '')
		alexaStatus('Signed in - connecting')
		AlexaForget()
		if (AlexaHost.onSignIn) then pcall(AlexaHost.onSignIn) end
	end)
end

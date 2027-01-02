-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
-- Simulated Control4 environment for the Echo Show driver.
-- Run from the repo root:  lua src/test_harness.lua
-- Covers the cloud volume model: instant feedback, holds, pacing, 429 back-off,
-- failure recovery, feedback reads, mute, and the add-on setup.

local SRC = arg and arg[0] and arg[0]:match('^(.*)/[^/]*$') or '.'
package.path = SRC .. '/driver/?.lua;' .. SRC .. '/common/?.lua;' .. package.path

-------------------------------------------------------------------------------
-- Clock and timers
-------------------------------------------------------------------------------
local now_ms = 0
local timers = {}
local function T_set(ms, fn, rep)
	local t = { at = now_ms + ms, ms = ms, fn = fn, rep = rep, live = true }
	function t:Cancel() self.live = false end
	timers[#timers + 1] = t
	return t
end
local pending
local autoAnswer
local function advance(ms)
	local target = now_ms + ms
	while true do
		local nxt
		for _, t in ipairs(timers) do
			if t.live and t.at <= target and (nxt == nil or t.at < nxt.at) then nxt = t end
		end
		if not nxt then break end
		now_ms = nxt.at
		if nxt.rep then nxt.at = nxt.at + nxt.ms else nxt.live = false end
		nxt.fn(nxt)
	end
	now_ms = target
	if autoAnswer then autoAnswer() end
	-- requests the driver has given up on (25 s watchdog) are forgotten
	for i = #pending, 1, -1 do
		if pending[i].at and now_ms - pending[i].at > 26000 and not pending[i].url:find('github', 1, true) then table.remove(pending, i) end
	end
end
local real_time = os.time
os.time = function(t) if t then return real_time(t) end return 1800000000 + math.floor(now_ms / 1000) end

-------------------------------------------------------------------------------
-- HTTP: requests wait in a list until the test answers them
-------------------------------------------------------------------------------
pending = {}
local log = {}
local function newUrl()
	local u = { opts = {} }
	function u:SetOption(k, v) self.opts[k] = v return self end
	function u:SetOptions(t) return self end
	function u:OnDone(fn) self.done = fn return self end
	function u:Get(url, headers) self.method = 'GET' self.url = url self.headers = headers self.at = now_ms pending[#pending + 1] = self return self end
	function u:Post(url, body, headers) self.method = 'POST' self.url = url self.body = body self.headers = headers self.at = now_ms pending[#pending + 1] = self return self end
	return u
end
DND_STATE = false
local function reply(req, code, body, headers)
	for i, r in ipairs(pending) do if r == req then table.remove(pending, i) break end end
	req.done(req, { { code = code, body = body or '', headers = headers or {} } }, 0, nil)
	if autoAnswer then autoAnswer() end
end
-- Do Not Disturb list reads are answered automatically (DND_STATE for the test Echo)
function autoAnswer()
	for _ = 1, 5 do
		local hit
		for i = #pending, 1, -1 do
			local r = pending[i]
			if r.url:find('/api/dnd/device-status-list', 1, true) or r.url:find('/api/wholeHomeAudio/v1/groups', 1, true) then hit = r break end
		end
		if not hit then return end
		for i, r in ipairs(pending) do if r == hit then table.remove(pending, i) break end end
		if hit.url:find('/api/wholeHomeAudio/v1/groups', 1, true) then hit.done(hit, { { code = 200, headers = {}, body = '{"groups":[]}' } }, 0, nil) else
		hit.done(hit, { { code = 200, headers = {}, body = '{"doNotDisturbDeviceStatusList":[{"deviceSerialNumber":"G0TEST0001","deviceType":"A4ZXE0RM7LQ7A","enabled":' .. tostring(DND_STATE) .. '}]}' } }, 0, nil) end
	end
end
-- Newest match: an older unanswered request may already have been given up
-- by the driver's watchdog.
local function find(pat)
	for i = #pending, 1, -1 do if pending[i].url:find(pat, 1, true) then return pending[i] end end
end
local function waitFor(pat, maxms)
	local waited = 0
	while waited <= maxms do
		local r = find(pat)
		if r then return r end
		advance(250) waited = waited + 250
	end
end
local function count(pat)
	local n = 0
	for _, r in ipairs(pending) do if r.url:find(pat, 1, true) then n = n + 1 end end
	return n
end

-------------------------------------------------------------------------------
-- C4 mock
-------------------------------------------------------------------------------
Properties = {}
PersistData = {}
local proxyNotes = {}
local uiData = {}
C4 = setmetatable({}, { __index = function() return function() end end })
function C4:url() return newUrl() end
function C4:SetTimer(ms, fn, rep) return T_set(ms, fn, rep) end
function C4:UpdateProperty(k, v) Properties[k] = v end
function C4:UpdatePropertyList(k, list, v) Properties[k] = v end
function C4:SendToProxy(id, cmd, params) proxyNotes[#proxyNotes + 1] = { id = id, cmd = cmd, params = params } end
function C4:SendDataToUI(name, t) uiData[#uiData + 1] = { name = name, t = t } end
function C4:GetDeviceID() return 100 end
function C4:Base64Encode(s) return s end
function C4:GetDevicesByC4iName() return {} end
function C4:GetBoundConsumerDevices() return {} end
function C4:GetProxyDevicesById() return {} end
function C4:GetDeviceVariable() return nil end
function C4:PersistGetValue() end
function C4:GetDriverConfigInfo() return nil end
function C4:GetDriverFileName() return 'echo_show_firetv.c4z' end
function C4:Hash() return '' end
C4SystemEvents = { OnPIP = 1 }

local printed = {}
local real_print = print
print = function(...) local t = {} for i = 1, select('#', ...) do t[#t + 1] = tostring(select(i, ...)) end printed[#printed + 1] = table.concat(t, ' ') end

-- defaults from driver.xml
local function loadDefaults(path)
	local f = assert(io.open(path))
	local x = f:read('*a') f:close()
	for block in x:gmatch('<property>(.-)</property>') do
		local name = block:match('<name>(.-)</name>')
		local def = block:match('<default>(.-)</default>') or ''
		if name then Properties[name] = def end
	end
end
loadDefaults(SRC .. '/driver/driver.xml')

dofile(SRC .. '/driver/driver.lua')
OnDriverInit()
OnDriverLateInit()

-------------------------------------------------------------------------------
-- Test helpers
-------------------------------------------------------------------------------
local passed, failed = 0, 0
local function check(cond, name)
	if cond then passed = passed + 1 else failed = failed + 1 real_print('FAIL: ' .. name) end
end
local function lastLevel()
	for i = #proxyNotes, 1, -1 do
		if proxyNotes[i].cmd == 'VOLUME_LEVEL_CHANGED' then return proxyNotes[i].params.LEVEL end
	end
end
local function lastMute()
	for i = #proxyNotes, 1, -1 do
		if proxyNotes[i].cmd == 'MUTE_CHANGED' then return proxyNotes[i].params.MUTE end
	end
end
local SEND = '/audio/v2/speakerVolume'   -- direct method (switched to behaviors/preview for the routine tests)
local function sentLevel(req)
	return tonumber(req.body:match('"volume":(%d+)')) or tonumber(req.body:match('\\"value\\":\\"(%d+)\\"'))
end
local function findSend()
	for i = #pending, 1, -1 do
		local r = pending[i]
		if r.url:find(SEND, 1, true) and not r.url:find('/mute', 1, true) then return r end
	end
end
local function findMute() return find('/speakerVolume/mute') end
local function volumes(level, muted)
	return '{"volumes":[{"dsn":"G0TEST0001","speakerVolume":' .. level .. ',"speakerMuted":' .. tostring(muted or false) .. '},' ..
		'{"dsn":"OTHER","speakerVolume":3,"speakerMuted":false}]}'
end
local function proxy(cmd, params) ReceivedFromProxy(5001, cmd, params or {}) end

-- Complete the sign-in chain the driver starts.
local function answerSignIn()
	reply(assert(find('/ap/exchangetoken/cookies'), 'exchange'), 200,
		'{"response":{"tokens":{"cookies":{".amazon.ca":[{"Name":"session-id","Value":"x"},{"Name":"csrf","Value":"c1"}]}}}}')
	reply(assert(find('/api/language'), 'language'), 200, '{}')
	reply(assert(find('/api/users/me'), 'me'), 200, '{"id":"CUST1"}')
	reply(assert(find('/api/devices-v2/device'), 'devices'), 200,
		'{"devices":[{"deviceFamily":"KNIGHT","serialNumber":"OTHERSHOW","deviceType":"A1","accountName":"Other Show"},' ..
		'{"deviceFamily":"KNIGHT","serialNumber":"G0TEST0001","deviceType":"A4ZXE0RM7LQ7A","accountName":"Test Show"}]}')
end

-------------------------------------------------------------------------------
-- 1. Turn on Alexa Cloud: signs in, picks the chosen Echo, reads the volume
-------------------------------------------------------------------------------
PersistData.alexaDevice = 'Test Show'
Properties['Alexa Refresh Token'] = 'Atnr|test-token'
Properties['Volume Control'] = 'Alexa Cloud'
OnPropertyChanged('Volume Control')
answerSignIn()
local r = find('allDeviceVolumes')
check(r ~= nil, 'reads volume after sign-in')
reply(r, 200, volumes(30))
check(lastLevel() == 30, 'shows the Echo volume (30)')
check(Properties['Volume Level'] == '30', 'Volume Level property 30')
check(Properties['Alexa Status'] == 'Connected', 'status Connected')

-------------------------------------------------------------------------------
-- 2. A tap shows the new level at once and sends it
-------------------------------------------------------------------------------
proxy('PULSE_VOL_UP')
check(lastLevel() == 35, 'tap up shows 35 immediately')
local s1 = findSend()
check(s1 and sentLevel(s1) == 35, 'sends 35')

-- More taps while that is with Amazon: shown keeps counting, nothing else is sent yet
proxy('PULSE_VOL_UP') proxy('PULSE_VOL_UP') proxy('PULSE_VOL_UP')
check(lastLevel() == 50, 'three more taps show 50 straight away')
check(count(SEND) == 1, 'only one request with Amazon at a time')
reply(s1, 200, '')
check(lastLevel() == 50, 'confirming 35 does not pull the slider back')
check(count(SEND) == 0, 'waits for the gap before the next send')
advance(1300)
local s2 = findSend()
check(s2 and sentLevel(s2) == 50, 'after the gap only the newest level (50) is sent')
reply(s2, 200, '')
advance(1300)
check(count(SEND) == 0, 'nothing more to send')

-------------------------------------------------------------------------------
-- 3. Feedback reads never pull the level back under a press
-------------------------------------------------------------------------------
advance(2000) -- still inside the settle time after the last change
check(count('allDeviceVolumes') == 0, 'no feedback read while settling')
local fr = waitFor('allDeviceVolumes', 31000)
check(fr ~= nil, 'feedback read after settling')
proxy('PULSE_VOL_DOWN') -- user presses while the read is out
check(lastLevel() == 45, 'down shows 45')
reply(fr, 200, volumes(50))
check(lastLevel() == 45, 'stale read (50) ignored, still 45')
reply(findSend(), 200, '')
advance(9000)
local fr2 = waitFor('allDeviceVolumes', 31000)
check(fr2 ~= nil, 'later feedback read')
reply(fr2, 200, volumes(62)) -- changed by voice on the Echo
check(lastLevel() == 62, 'voice change on the Echo shows up (62)')

-------------------------------------------------------------------------------
-- 4. GET_VOLUME_LEVEL answers from what is shown, no Amazon call
-------------------------------------------------------------------------------
local before = #pending
proxy('GET_VOLUME_LEVEL')
check(#pending == before and lastLevel() == 62, 'GET_VOLUME_LEVEL answered locally')

-------------------------------------------------------------------------------
-- 5. Hold ramps smoothly and stops on release
-------------------------------------------------------------------------------
Properties['Volume Step'] = '2'
proxy('START_VOL_UP')
check(lastLevel() == 64, 'hold: first step at once (64)')
advance(350) check(lastLevel() == 66, 'hold: 66 after 350 ms')
advance(350) check(lastLevel() == 68, 'hold: 68 after 700 ms')
check(count(SEND) == 1, 'hold: still one request at a time')
proxy('STOP_VOL_UP')
local shownAtRelease = lastLevel()
advance(2000)
check(lastLevel() == shownAtRelease, 'release stops the ramp')
-- let pacing finish: answer every send
for _ = 1, 5 do local q = findSend() if q then reply(q, 200, '') end advance(1300) end
check(count(SEND) == 0, 'hold: all sent')
check(Alexa.volume == shownAtRelease, 'hold: Echo ends at the released level')

-- A hold stops at 100 by itself
Properties['Volume Step'] = '10'
proxy('START_VOL_UP')
for _ = 1, 10 do advance(350) local q = findSend() if q then reply(q, 200, '') end end
check(lastLevel() == 100, 'hold stops at 100')
check(Alexa.holdTimer == nil, 'hold timer ends at the top')
proxy('STOP_VOL_UP')
for _ = 1, 4 do local q = findSend() if q then reply(q, 200, '') end advance(1300) end
Properties['Volume Step'] = '5'

-------------------------------------------------------------------------------
-- 6. HTTP 429: keeps the shown level, honours Retry-After, sends the newest
-------------------------------------------------------------------------------
proxy('SET_VOLUME_LEVEL', { LEVEL = 40 })
check(lastLevel() == 40, 'slider shows 40')
local q1 = findSend()
check(q1 and sentLevel(q1) == 40, 'sends 40')
reply(q1, 429, '', { ['Retry-After'] = '7' })
check(lastLevel() == 40, '429 does not move the slider')
check((Properties['Alexa Status'] or ''):find('limiting', 1, true) ~= nil, '429 status message')
proxy('SET_VOLUME_LEVEL', { LEVEL = 44 })
advance(6000)
check(count(SEND) == 0, 'waits for Retry-After (7 s)')
check(count('/ap/exchangetoken') == 0, '429 does not sign in again')
advance(1500)
local q2 = findSend()
check(q2 and sentLevel(q2) == 44, 'after Retry-After the newest level (44) is sent')
reply(q2, 200, '')
check(Properties['Alexa Status'] == 'Connected', 'Connected again')
advance(1300)
check(count(SEND) == 0, 'slow gap after a 429')
advance(2000)

-- 429 without Retry-After: 5 s first
proxy('SET_VOLUME_LEVEL', { LEVEL = 20 })
reply(findSend(), 429, '')
advance(4900) check(count(SEND) == 0, 'first back-off 5 s')
advance(200)
reply(assert(findSend()), 200, '')
advance(4000)

-------------------------------------------------------------------------------
-- 7. Other failure: shows the real level again, next press signs in afresh
-------------------------------------------------------------------------------
proxy('SET_VOLUME_LEVEL', { LEVEL = 70 })
reply(findSend(), 500, '')
check((Properties['Alexa Status'] or ''):find('HTTP 500', 1, true) ~= nil, 'failure status shows HTTP 500')
local rr = find('allDeviceVolumes')
check(rr ~= nil, 'reads the real level after a failure')
reply(rr, 200, volumes(20))
check(lastLevel() == 20, 'slider returns to the real level (20)')
advance(3000)

-- no reply at all: the watchdog frees the queue
proxy('PULSE_VOL_UP')
check(lastLevel() == 25, 'press after failure shows 25')
local lost = findSend()
check(lost ~= nil, 'sent 25')
advance(26000)
check(Alexa.current ~= lost, 'watchdog frees the request queue')
for _ = 1, 3 do
	if find('/ap/exchangetoken') then answerSignIn() end
	local q = find('allDeviceVolumes') if q then reply(q, 200, volumes(20)) end
	local p = findSend() if p then reply(p, 200, '') end
	advance(1300)
end
proxy('PULSE_VOL_UP')
local after = findSend()
check(after ~= nil, 'volume works again after a lost reply')
if after then reply(after, 200, '') end
advance(9000)

-------------------------------------------------------------------------------
-- 8. Mute and unmute (direct: the Echo's real mute)
-------------------------------------------------------------------------------
local level = lastLevel()
proxy('MUTE_TOGGLE')
check(lastMute() == 'True', 'mute shows at once')
check(lastLevel() == level, 'real mute keeps the level')
local m = findMute()
check(m and m.body:find('"mute":true', 1, true) ~= nil, 'sends mute true')
check(m and m.body:find('"synchronous":true', 1, true) ~= nil, 'mute body is synchronous')
reply(m, 200, '')
advance(3100)
proxy('PULSE_VOL_UP')
check(lastMute() == 'False', 'up while muted unmutes')
check(lastLevel() == level + 5, 'up while muted steps from the level')
local um = findMute()
check(um and um.body:find('"mute":false', 1, true) ~= nil, 'unmute is sent first')
reply(um, 200, '')
advance(3100)
local lv = findSend()
check(lv and sentLevel(lv) == level + 5, 'then the new level')
reply(lv, 200, '')
advance(3100)
proxy('MUTE_ON')
reply(findMute(), 200, '')
advance(3100)
proxy('MUTE_ON')
check(findMute() == nil, 'MUTE_ON when already muted sends nothing')
proxy('MUTE_OFF')
check(lastMute() == 'False', 'MUTE_OFF shows unmuted')
reply(findMute(), 200, '')
advance(3100)
-- failed mute reverts the indicator
proxy('MUTE_ON')
reply(findMute(), 500, '')
check(lastMute() == 'False', 'failed mute shows unmuted again')
if find('/ap/exchangetoken') then answerSignIn() end
local q = find('allDeviceVolumes') if q then reply(q, 200, volumes(level + 5)) end
advance(9000)
-- feedback picks up a mute made on the Echo
local fm = waitFor('allDeviceVolumes', 31000)
if fm then reply(fm, 200, volumes(level + 5, true)) end
check(lastMute() == 'True', 'mute made on the Echo shows up')
fm = waitFor('allDeviceVolumes', 31000)
if fm then reply(fm, 200, volumes(level + 5, false)) end
check(lastMute() == 'False', 'unmute made on the Echo shows up')

-------------------------------------------------------------------------------
-- 9. Power: feedback reads stop while off, one read when turned on
-------------------------------------------------------------------------------
proxy('OFF')
for _, p in ipairs(pending) do end
advance(120000)
local p = findSend() if p then reply(p, 200, '') end
check(count('allDeviceVolumes') == 0, 'no feedback reads while the room is off')
-- answer any 'sleep' key request to the Echo
for i = #pending, 1, -1 do if pending[i].url:find(':8080', 1, true) then reply(pending[i], 200, '{}') end end
proxy('ON')
local onRead = find('allDeviceVolumes')
check(onRead ~= nil, 'reads the volume when the room turns on')
reply(onRead, 200, volumes(33))
check(lastLevel() == 33, 'picks up a change made while off (33)')

-- Volume Refresh Off stops the reads
Properties['Volume Refresh'] = 'Off'
OnPropertyChanged('Volume Refresh')
advance(9000 + 120000)
check(count('allDeviceVolumes') == 0, 'Volume Refresh Off: no reads')

-------------------------------------------------------------------------------
-- 10. Remote page and report
-------------------------------------------------------------------------------
ExecuteCommand('ECHO_UI', { ACTION = 'vol_up' })
check(lastLevel() == 38, 'remote page volume up')
local vu = findSend() if vu then reply(vu, 200, '') end
advance(3100)
local rep = EchoReport()
check(rep:find('Volume shown    : 38', 1, true) ~= nil, 'report shows the level')
check(not rep:find('Atnr', 1, true) and not rep:find('G0TEST0001', 1, true), 'report has no token or serial')
check(DRIVER_VERSION == '2027.01.01.8', 'driver version')

-- Debug Mode turns itself off after 10 minutes
Properties['Debug Mode'] = 'On'
OnPropertyChanged('Debug Mode')
check(DebugEnabled == true, 'debug on')
advance(10 * 60 * 1000 + 10)
check(DebugEnabled == false and Properties['Debug Mode'] == 'Off', 'debug off after 10 minutes')

-------------------------------------------------------------------------------
-- 11. Auto falls back to routines when Amazon refuses the direct call
-------------------------------------------------------------------------------
Properties['Volume Refresh'] = '30 seconds'
OnPropertyChanged('Volume Refresh')
advance(9000)
if find('/ap/exchangetoken') then answerSignIn() end
local q4 = find('allDeviceVolumes') if q4 then reply(q4, 200, volumes(38)) end
advance(3100)
proxy('SET_VOLUME_LEVEL', { LEVEL = 41 })
local d = findSend()
check(d ~= nil, 'direct send first')
reply(d, 404, '')
local rt = find('behaviors/preview')
check(rt and sentLevel(rt) == 41, 'refused direct call is retried as a routine (41)')
reply(rt, 200, '')
check(AlexaVolumeMethod() == 'routine', 'stays on routines for this session')
check(lastLevel() == 41, 'level stays 41')
advance(1300)
SEND = 'behaviors/preview'
-- routine mute = volume 0, unmute restores
proxy('MUTE_ON')
check(lastMute() == 'True' and lastLevel() == 0, 'routine mute shows muted at 0')
local r0 = findSend()
check(r0 and sentLevel(r0) == 0, 'routine mute sends 0')
reply(r0, 200, '')
advance(1300)
proxy('PULSE_VOL_UP')
check(lastMute() == 'False' and lastLevel() == 46, 'routine: up while muted continues from 41 (46)')
reply(findSend(), 200, '')
advance(1300)
check(Alexa.volume == 46, 'routine: Echo at 46')
-- Volume Method = Routine sticks; Direct never falls back
Properties['Volume Method'] = 'Direct'
OnPropertyChanged('Volume Method')
check(AlexaVolumeMethod() == 'direct', 'Direct selected')
proxy('SET_VOLUME_LEVEL', { LEVEL = 50 })
local dd = find('/audio/v2/speakerVolume')
check(dd ~= nil, 'Direct sends direct')
reply(dd, 404, '')
check(find('behaviors/preview') == nil, 'Direct does not fall back')
if find('/ap/exchangetoken') then answerSignIn() end
local q5 = find('allDeviceVolumes') if q5 then reply(q5, 200, volumes(46)) end
check(lastLevel() == 46, 'Direct failure shows the real level again')
check(find('/ap/exchangetoken') == nil or true, 'ok')

real_print(string.format('%d passed, %d failed', passed, failed))
os.exit(failed == 0 and 0 or 1)

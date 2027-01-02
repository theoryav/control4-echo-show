-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
-- Simulated Control4 project with several THEORY Echo drivers at once:
-- Alexa Account Agent, two Echo Device drivers and an Echo Show
-- with FireTV. Each driver runs in its own sandbox with its own C4 object,
-- Properties and PersistData; C4:SendToDevice is delivered between them.
-- Run from the repo root:  lua src/test_family.lua
--
-- Covers: first-time installs (nothing stored yet), the agent taking the Echo
-- Show's sign-in, device lists, volume and mute through the agent, feedback
-- pushed by the agent, Do Not Disturb (both drivers), keypad buttons and LEDs,
-- programming commands, the agent going missing, and per-driver updates.

local SRC = arg and arg[0] and arg[0]:match('^(.*)/[^/]*$') or '.'

-------------------------------------------------------------------------------
-- Clock, timers, HTTP (shared by every driver)
-------------------------------------------------------------------------------
local now_ms = 0
local timers = {}
local function T_set(ms, fn, rep)
	local t = { at = now_ms + ms, ms = ms, fn = fn, rep = rep, live = true }
	function t:Cancel() self.live = false end
	timers[#timers + 1] = t
	return t
end
local pending = {}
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
end
local function settle() advance(5) end
local real_time = os.time
os.time = function(t) if t then return real_time(t) end return 1800000000 + math.floor(now_ms / 1000) end

local function newUrl()
	local u = { opts = {} }
	function u:SetOption(k, v) self.opts[k] = v return self end
	function u:SetOptions() return self end
	function u:OnDone(fn) self.done = fn return self end
	local function add(self, method, url, body, headers)
		self.method, self.url, self.body, self.headers, self.at = method, url, body, headers, now_ms
		pending[#pending + 1] = self
		return self
	end
	function u:Get(url, headers) return add(self, 'GET', url, '', headers) end
	function u:Post(url, body, headers) return add(self, 'POST', url, body, headers) end
	function u:Put(url, body, headers) return add(self, 'PUT', url, body, headers) end
	function u:Delete(url, headers) return add(self, 'DELETE', url, '', headers) end
	function u:Custom(url, method, body, headers) return add(self, method, url, body, headers) end
	return u
end
local function reply(req, code, body, headers)
	for i, r in ipairs(pending) do if r == req then table.remove(pending, i) break end end
	req.done(req, { { code = code, body = body or '', headers = headers or {} } }, 0, nil)
	settle()
end
local function find(pat, method)
	for i = #pending, 1, -1 do
		local r = pending[i]
		if r.url:find(pat, 1, true) and (method == nil or r.method == method) then return r end
	end
end
local function count(pat)
	local n = 0
	for _, r in ipairs(pending) do if r.url:find(pat, 1, true) then n = n + 1 end end
	return n
end

-------------------------------------------------------------------------------
-- Sandboxed drivers
-------------------------------------------------------------------------------
local drivers = {}      -- id -> env
local byFile = {}       -- file -> { [id] = name }

local function loadDefaults(env, path)
	local f = assert(io.open(path))
	local x = f:read('*a') f:close()
	for block in x:gmatch('<property>(.-)</property>') do
		local name = block:match('<name>(.-)</name>')
		local def = block:match('<default>(.-)</default>') or ''
		if name then env.Properties[name] = def end
	end
end

local function newDriver(id, dir, file, persist)
	local env = setmetatable({}, { __index = _G })
	env._G = env
	env.Properties = {}
	env.PersistData = persist or {}
	env.notes = {}      -- SendToProxy log
	env.vars = {}
	env.events = {}
	env.printed = {}
	env.print = function(...) local t = {} for i = 1, select('#', ...) do t[#t + 1] = tostring(select(i, ...)) end env.printed[#env.printed + 1] = table.concat(t, ' ') end
	local C4 = setmetatable({}, { __index = function() return function() end end })
	env.C4 = C4
	function C4:url() return newUrl() end
	function C4:SetTimer(ms, fn, rep) return T_set(ms, fn, rep) end
	function C4:UpdateProperty(k, v) env.Properties[k] = v end
	env.attribs = {}
	function C4:SetPropertyAttribs(k, v) env.attribs[k] = v end
	function C4:UpdatePropertyList(k, list, v) env.Properties[k] = v env.lists = env.lists or {} env.lists[k] = list end
	function C4:SendToProxy(b, cmd, params, kind) env.notes[#env.notes + 1] = { b = b, cmd = cmd, params = params } end
	function C4:GetDeviceID() return id end
	function C4:GetDriverFileName() return file end
	function C4:GetDevicesByC4iName(name)
		local out = {}
		for k, v in pairs(byFile[name] or {}) do out[k] = v end
		return out
	end
	function C4:SendToDevice(target, cmd, params)
		local copy = {}
		for k, v in pairs(params or {}) do copy[k] = (v ~= nil) and tostring(v) or nil end
		T_set(1, function()
			local d = drivers[target]
			if d and d.ExecuteCommand then d.ExecuteCommand(cmd, copy) end
		end)
	end
	function C4:AddVariable(name, val) env.vars[name] = val end
	function C4:SetVariable(name, val) env.vars[name] = val end
	function C4:FireEvent(name) env.events[#env.events + 1] = name end
	function C4:Base64Encode(s) return s end
	function C4:Hash() return 'aGFzaA==' end
	env.persist = {}
	function C4:PersistSetValue(k, v) env.persist[k] = v end
	-- a key never stored returns no value at all (as on the controller)
	function C4:PersistGetValue(k) if (env.persist[k] ~= nil) then return env.persist[k] end end
	function C4:GetBoundConsumerDevices() return {} end
	function C4:GetProxyDevicesById() return {} end
	function C4:GetDeviceVariable() return nil end
	function C4:GetDeviceDisplayName(id) if (tonumber(id) == 99) then return nil end return 'Device ' .. tostring(id) end
	function C4:GetDriverConfigInfo() return nil end
	env.C4SystemEvents = { OnPIP = 1 }
	env.require = function(name)
		env.__loaded = env.__loaded or {}
		if env.__loaded[name] then return env.__loaded[name] end
		local fn
		for _, d in ipairs({ dir, 'common' }) do
			fn = loadfile(SRC .. '/' .. d .. '/' .. name .. '.lua')
			if fn then break end
		end
		assert(fn, 'module not found: ' .. name)
		setfenv(fn, env)
		env.__loaded[name] = fn() or true
		return env.__loaded[name]
	end
	loadDefaults(env, SRC .. '/' .. dir .. '/driver.xml')
	drivers[id] = env
	byFile[file] = byFile[file] or {}
	byFile[file][id] = file
	local fn = assert(loadfile(SRC .. '/' .. dir .. '/driver.lua'))
	setfenv(fn, env)
	fn()
	return env
end

local function start(env)
	env.OnDriverInit()
	env.OnDriverLateInit()
	settle()
end

local function setProp(env, name, value)
	env.Properties[name] = value
	env.OnPropertyChanged(name)
	settle()
end

local function lastNote(env, cmd, binding)
	for i = #env.notes, 1, -1 do
		local n = env.notes[i]
		if n.cmd == cmd and (binding == nil or n.b == binding) then return n.params end
	end
end

-------------------------------------------------------------------------------
-- Amazon fixtures
-------------------------------------------------------------------------------
local DEVICES = '{"devices":[' ..
	'{"deviceFamily":"KNIGHT","serialNumber":"SHOW0001","deviceType":"A4ZXE0RM7LQ7A","accountName":"Test Show"},' ..
	'{"deviceFamily":"ECHO","serialNumber":"DOT00001","deviceType":"A2DOT","accountName":"Test Dot"},' ..
	'{"deviceFamily":"ECHO","serialNumber":"STUDIO01","deviceType":"A3STU","accountName":"Test Studio"},' ..
	'{"deviceFamily":"TABLET","serialNumber":"TAB00001","deviceType":"ATAB","accountName":"Tablet"}]}'
local vol = { SHOW0001 = 30, DOT00001 = 20, STUDIO01 = 40 }
local muted = {}
local dnd = { SHOW0001 = false, DOT00001 = false, STUDIO01 = false }

local function volumesBody()
	local parts = {}
	for _, s in ipairs({ 'SHOW0001', 'DOT00001', 'STUDIO01' }) do
		parts[#parts + 1] = string.format('{"dsn":"%s","speakerVolume":%d,"speakerMuted":%s}', s, vol[s], tostring(muted[s] == true))
	end
	return '{"volumes":[' .. table.concat(parts, ',') .. ']}'
end
local function dndBody()
	local parts = {}
	for _, s in ipairs({ 'SHOW0001', 'DOT00001', 'STUDIO01' }) do
		parts[#parts + 1] = string.format('{"deviceSerialNumber":"%s","deviceType":"X","enabled":%s}', s, tostring(dnd[s]))
	end
	return '{"doNotDisturbDeviceStatusList":[' .. table.concat(parts, ',') .. ']}'
end

-- Answer everything Amazon is asked, like a well-behaved server, until quiet.
-- Changes are applied to the fixtures. Returns the requests answered.
local refuseDirect = false
local function amazon(maxRounds)
	local seen = {}
	for _ = 1, (maxRounds or 40) do
		local r = pending[1]
		if not r then break end
		seen[#seen + 1] = r
		local u = r.url
		if u:find('/ap/exchangetoken/cookies', 1, true) then
			reply(r, 200, '{"response":{"tokens":{"cookies":{".amazon.ca":[{"Name":"session-id","Value":"x"},{"Name":"csrf","Value":"c1"}]}}}}')
		elseif u:find('/api/language', 1, true) then reply(r, 200, '{}')
		elseif u:find('/api/users/me', 1, true) then reply(r, 200, '{"id":"CUST1"}')
		elseif u:find('/api/devices-v2/device', 1, true) then reply(r, 200, DEVICES)
		elseif u:find('allDeviceVolumes', 1, true) then reply(r, 200, volumesBody())
		elseif u:find('/api/dnd/device-status-list', 1, true) then reply(r, 200, dndBody())
		elseif u:find('/api/dnd/status', 1, true) and r.method == 'PUT' then
			local s = r.body:match('"deviceSerialNumber":"([^"]+)"')
			dnd[s] = r.body:find('"enabled":true', 1, true) ~= nil
			reply(r, 200, '{}')
		elseif u:find('/speakerVolume/mute', 1, true) then
			local s = r.body:match('"dsn":"([^"]+)"')
			muted[s] = r.body:find('"mute":true', 1, true) ~= nil
			reply(r, 200, '')
		elseif u:find('/speakerVolume', 1, true) then
			if refuseDirect then reply(r, 404, '') else
				local s = r.body:match('"dsn":"([^"]+)"')
				vol[s] = tonumber(r.body:match('"volume":(%d+)'))
				reply(r, 200, '')
			end
		elseif u:find('behaviors/preview', 1, true) then
			local s = r.body:match('deviceSerialNumber\\":\\"([^\\]+)')
			vol[s] = tonumber(r.body:match('\\"value\\":\\"(%d+)'))
			reply(r, 200, '')
		elseif u:find('raw.githubusercontent.com', 1, true) then
			reply(r, 404, '')
		else
			reply(r, 404, '')
		end
	end
	return seen
end
local function run(ms) -- let time pass while Amazon answers
	local step = 250
	local t = 0
	while t < ms do amazon() advance(step) t = t + step end
	amazon()
end
local function countSeen(list, pat)
	local n = 0
	for _, r in ipairs(list) do if r.url:find(pat, 1, true) then n = n + 1 end end
	return n
end

local passed, failed = 0, 0
local function check(cond, name)
	if cond then passed = passed + 1 else failed = failed + 1 io.stderr:write('FAIL: ' .. name .. '\n') end
end

-------------------------------------------------------------------------------
-- 1. First-time installs, nothing stored anywhere yet
-------------------------------------------------------------------------------
-- The Echo Show with FireTV is already signed in (an existing install).
local show = newDriver(10, 'driver', 'echo_show_firetv.c4z', { alexaDevice = 'Test Show', isOn = true })
show.Properties['Alexa Refresh Token'] = 'Atnr|show-token'
show.Properties['Alexa Region'] = 'amazon.ca'
show.Properties['Volume Control'] = 'Alexa Cloud'
start(show)
run(2000)
check(show.Properties['Alexa Status'] == 'Connected', 'show: existing sign-in still connects')
check(show.Alexa.shown == 30, 'show: reads its volume (30)')
check(show.Properties['Do Not Disturb'] == 'Off', 'show: reads Do Not Disturb (Off)')

-- A brand-new Echo Show with FireTV: nothing set, nothing stored
local fresh = newDriver(11, 'driver', 'echo_show_firetv.c4z')
local okF, errF = pcall(start, fresh)
check(okF, 'show: first start with nothing stored does not error ' .. tostring(errF))
check(fresh.Properties['Status'] == 'Set Device IP', 'show (new): asks for the IP')
check(fresh.Properties['Alexa Status'] == 'Volume and Do Not Disturb need the Alexa Account Agent', 'show (new): says volume and Do Not Disturb need the agent')
check(fresh.Properties['Alexa Account'] == 'None - add the Alexa Account Agent', 'show (new): Alexa Account None')
check(fresh.Properties['Do Not Disturb'] == 'Unknown', 'show (new): Do Not Disturb unknown')
fresh.ExecuteCommand('Do Not Disturb', { State = 'On' })
check(#pending == 0 and fresh.Properties['Do Not Disturb'] == 'Unknown', 'show (new): Do Not Disturb needs a sign-in first')
fresh.ExecuteCommand('ALEXA_SHARE_REQUEST', { AGENT_ID = 30 })
settle()
check(#pending == 0, 'show (new): nothing to share without a sign-in')

-- Echo Device drivers added before the agent: they say what is missing.
local dot = newDriver(20, 'device', 'echo_device.c4z')
local ok1 = pcall(start, dot)
check(ok1, 'volume: first start with empty PersistData does not error')
check(dot.Properties['Status'] == 'Add the Alexa Account Agent to the project', 'volume: asks for the agent')
check(dot.Properties['Alexa Account Agent'] == 'None - add the Alexa Account Agent to the project', 'volume: agent line says none found')
check(dot.vars.DO_NOT_DISTURB == '0' and dot.vars.MUTED == '0', 'volume: variables created')
local studio = newDriver(21, 'device', 'echo_device.c4z', nil)
studio.PersistData = nil -- even no PersistData table at all
local ok2, err2 = pcall(start, studio)
check(ok2, 'volume: first start with no PersistData table does not error ' .. tostring(err2))

-- The agent is added: no sign-in, so it asks the Echo Show for it.
local agent = newDriver(30, 'agent', 'alexa_account_agent.c4z')
local function resetChange()
	if (agent.Agent and agent.Agent.change) then agent.Agent.change = { pending = {} } end
	if (agent.Agent and agent.Agent.np) then agent.Agent.np.at = agent.Agent.np.at or 1 end
	if (agent.Agent) then agent.Agent.groupHold = {} end
end
local ok3, err3 = pcall(start, agent)
check(ok3, 'agent: first start does not error ' .. tostring(err3))
advance(50)
check(agent.Properties['Alexa Refresh Token'] == 'Atnr|show-token', 'agent: took the Echo Show sign-in')
check(agent.Properties['Alexa Region'] == 'amazon.ca', 'agent: took the region too')
run(2000)
check((agent.Properties['Alexa Status'] or ''):find('Connected', 1, true) ~= nil, 'agent: connected')
check(agent.Properties['Echo Devices'] == 'Test Show, Test Dot, Test Studio', 'agent: lists speakers only')
advance(50) run(500)
check(show.Properties['Alexa Refresh Token'] == '', 'upgrade (Echo Show first): Show cleared its copy once the agent confirmed')
check(show.PersistData.accountMoved == true, 'upgrade: hand-over remembered')
check(show.AccountMode() == 'agent', 'upgrade: Show now uses the agent')
check(show.Properties['Alexa Account'] == 'Alexa Account Agent', 'upgrade: Alexa Account says agent')
check(string.find(show.Properties['Alexa Account Agent'] or '', '(connected)', 1, true) ~= nil, 'show: read-only agent line says connected: ' .. tostring(show.Properties['Alexa Account Agent']))
check(string.find(dot.Properties['Alexa Account Agent'] or '', '(connected)', 1, true) ~= nil, 'volume: read-only agent line says connected')
check(show.Properties['Alexa Device'] == 'Test Show', 'upgrade: Show keeps its chosen Echo')

-- The agent's hello reaches the Echo Device drivers (they loaded first)
advance(50) run(500)
check(dot.Properties['Status'] == 'Choose the Echo in Alexa Device', 'volume: asks for an Echo once linked')
check((dot.lists or {})['Alexa Device'] == 'Test Show,Test Dot,Test Studio', 'volume: device list from the agent')
check(agent.Properties['Linked Echo Drivers'] == '4', 'agent: four linked drivers (two Echo Device, two Echo Shows)')

-- A share offer nobody asked for is ignored
agent.ExecuteCommand('ALEXA_SHARE_TOKEN', { TOKEN = 'Atnr|other', REGION = 'amazon.com' })
check(agent.Properties['Alexa Refresh Token'] == 'Atnr|show-token', 'agent: ignores sign-in offers it did not ask for')
-- The Echo Show only shares with a real agent
local before = #pending
show.ExecuteCommand('ALEXA_SHARE_REQUEST', { AGENT_ID = 20 })
advance(10)
check(dot.Properties['Alexa Refresh Token'] == nil, 'show: does not hand its sign-in to a non-agent driver')

-------------------------------------------------------------------------------
-- 2. Choose the Echo: reads its volume and Do Not Disturb
-------------------------------------------------------------------------------
setProp(dot, 'Alexa Device', 'Test Dot')
run(1000)
check(dot.PersistData.alexaDevice == 'Test Dot', 'volume: choice stored')
check(dot.Properties['Status'] == 'Connected', 'volume: Connected')
check(dot.Echo.shown == 20, 'volume: shows the Dot volume (20)')
check(lastNote(dot, 'VOLUME_LEVEL_CHANGED', 5002).LEVEL == 20, 'volume: proxy told 20')
check(dot.Properties['Do Not Disturb'] == 'Off', 'volume: Do Not Disturb Off')
setProp(studio, 'Alexa Device', 'Test Studio')
run(1000)
check(studio.Echo.shown == 40, 'second volume driver: Studio at 40')
-- Use Announcement Volume: an Echo saved at 0 (the old "off") comes up Off, and the level is hidden while Off
dot.Properties['Announcement Volume'] = '0'
dot.MigrateAnnouncementVolume()
dot.ShowDependentSettings()
check(dot.Properties['Use Announcement Volume'] == 'Off' and dot.Properties['Announcement Volume'] == '50' and dot.AnnVolParam() == '0', 'announcement volume: saved 0 comes up as Use Announcement Volume Off')
check(dot.attribs['Announcement Volume'] == 1, 'announcement volume: level hidden while Use Announcement Volume is Off')
setProp(dot, 'Use Announcement Volume', 'On')
check(dot.attribs['Announcement Volume'] == 0 and dot.AnnVolParam() == '50', 'announcement volume: shown and sent when On')
-- Renamed in the Alexa app: the Echo Device follows its Echo by id
do
	local function msg(renameFrom, renameTo)
		local labels, ids = {}, {}
		for _, d in ipairs(agent.Alexa.devices) do
			labels[#labels + 1] = (d.label == renameFrom) and renameTo or d.label
			ids[#ids + 1] = agent.Agent.idOf(d.serial)
		end
		return { LIST = table.concat(labels, ','), IDS = table.concat(ids, ','), STATUS = 'Connected', SIGNED_IN = 'Yes', CONNECTED = 'Yes' }
	end
	check(dot.PersistData.alexaEchoId ~= nil and #dot.PersistData.alexaEchoId == 4, 'ids: the Echo Device keeps its Echo\'s id')
	dot.ExecuteCommand('ALEXA_DEVICES', msg('Test Dot', 'Kitchen Dot'))
	check(dot.PersistData.alexaDevice == 'Kitchen Dot' and dot.Properties['Alexa Device'] == 'Kitchen Dot', 'ids: renamed in the Alexa app: the Echo Device follows it (' .. tostring(dot.Properties['Alexa Device']) .. ')')
	dot.ExecuteCommand('ALEXA_DEVICES', msg())
	check(dot.PersistData.alexaDevice == 'Test Dot', 'ids: and back')
	run(1000)
end

-------------------------------------------------------------------------------
-- 3. Volume and mute through the agent
-------------------------------------------------------------------------------
dot.ReceivedFromProxy(5002, 'PULSE_VOL_UP', { OUTPUT = 7000 })
check(dot.Echo.shown == 25, 'volume: tap shows 25 at once')
run(1000)
check(vol.DOT00001 == 25, 'volume: Dot set to 25 through the agent')
check(vol.STUDIO01 == 40, 'volume: Studio untouched')
dot.ReceivedFromProxy(5002, 'SET_VOLUME_LEVEL', { LEVEL = 55, OUTPUT = 7000 })
run(1000)
check(vol.DOT00001 == 55, 'volume: slider 55')
dot.ReceivedFromProxy(5002, 'MUTE_ON', { OUTPUT = 7000 })
check(lastNote(dot, 'MUTE_CHANGED', 5002).MUTE == 'True', 'volume: mute shown at once')
run(1000)
check(muted.DOT00001 == true, 'volume: Dot muted (real mute)')
check(dot.vars.MUTED == '1', 'volume: MUTED variable')
dot.ReceivedFromProxy(5002, 'MUTE_OFF', {})
run(1000)
check(muted.DOT00001 == false, 'volume: unmuted')

-- Hold ramps and stops
dot.Properties['Volume Step'] = '2'
dot.ReceivedFromProxy(5002, 'START_VOL_DOWN', {})
for _ = 1, 4 do advance(350) amazon() end
dot.ReceivedFromProxy(5002, 'STOP_VOL_DOWN', {})
local released = dot.Echo.shown
run(3000)
check(released < 55 and vol.DOT00001 == released, 'volume: hold ramps down and the Echo ends at the released level')
dot.Properties['Volume Step'] = '5'

-- Requests from two drivers go to Amazon one at a time
dot.ReceivedFromProxy(5002, 'SET_VOLUME_LEVEL', { LEVEL = 33 })
studio.ReceivedFromProxy(5002, 'SET_VOLUME_LEVEL', { LEVEL = 44 })
advance(10)
check(count('/speakerVolume') == 1, 'agent: one request with Amazon at a time')
run(2000)
check(vol.DOT00001 == 33 and vol.STUDIO01 == 44, 'agent: both changes arrive')

-------------------------------------------------------------------------------
-- 4. Feedback pushed by the agent
-------------------------------------------------------------------------------
run(10000) -- past the settle time
vol.DOT00001 = 61 -- changed by voice
dnd.DOT00001 = true -- turned on in the Alexa app
local seen = {}
for _ = 1, 140 do advance(250) for _, r in ipairs(amazon()) do seen[#seen + 1] = r end end
check(dot.Echo.shown == 61, 'feedback: voice change reaches the driver (61)')
check(dot.Properties['Do Not Disturb'] == 'On', 'feedback: Do Not Disturb change reaches the driver')
check(dot.vars.DO_NOT_DISTURB == '1', 'feedback: DO_NOT_DISTURB variable')
local polls = countSeen(seen, 'allDeviceVolumes')
check(polls >= 1 and polls <= 4, 'feedback: one volume read per poll for every Echo (' .. polls .. ' in 35 s)')

-- A push can't undo a press
dot.ReceivedFromProxy(5002, 'SET_VOLUME_LEVEL', { LEVEL = 70 })
dot.ExecuteCommand('ALEXA_STATE', { LABEL = 'Test Dot', VOLUME = '61', MUTED = 'False', DND = 'True' })
check(dot.Echo.shown == 70, 'feedback: a stale push does not pull the level back')
run(2000)
-- A push for another Echo is ignored
dot.ExecuteCommand('ALEXA_STATE', { LABEL = 'Test Studio', VOLUME = '5', MUTED = 'False', DND = 'False' })
check(dot.Echo.shown == 70, 'feedback: pushes for other Echos ignored')

-------------------------------------------------------------------------------
-- 5. Do Not Disturb: keypad button, LED, events, programming
-------------------------------------------------------------------------------
run(10000)
dot.ExecuteCommand('Do Not Disturb', { State = 'Off' })
check(dot.Properties['Do Not Disturb'] == 'Off', 'dnd: programming Off shows at once')
local led = lastNote(dot, 'MATCH_LED_STATE', 300)
check(led and led.STATE == '0', 'dnd: keypad LED off')
run(1000)
check(dnd.DOT00001 == false, 'dnd: sent to Amazon (PUT /api/dnd/status)')
check(dot.events[#dot.events] == 'Do Not Disturb Off', 'dnd: Off event')
-- keypad press toggles
dot.ReceivedFromProxy(300, 'DO_PUSH', {})
dot.ReceivedFromProxy(300, 'DO_CLICK', {})
check(dot.Properties['Do Not Disturb'] == 'On', 'dnd: keypad press turns it on (once, not twice)')
check(lastNote(dot, 'MATCH_LED_STATE', 300).STATE == '1', 'dnd: keypad LED on')
run(1000)
check(dnd.DOT00001 == true, 'dnd: keypad change reached Amazon')
check(dnd.STUDIO01 == false, 'dnd: other Echo untouched')
-- LED colours in the keypad format
dot.ReceivedFromProxy(300, 'REQUEST_BUTTON_COLORS', {})
local col = lastNote(dot, 'BUTTON_COLORS', 300)
check(col and col.ON_COLOR.COLOR_STR == 'ff0000' and col.OFF_COLOR.COLOR_STR == '000000', 'dnd: LED colours sent')
setProp(dot, 'Keypad LED On Color', '0,128,255')
col = lastNote(dot, 'BUTTON_COLORS', 300)
check(col and col.ON_COLOR.COLOR_STR == '0080ff', 'dnd: LED colour property used')
-- mute keypad button
dot.ReceivedFromProxy(301, 'DO_PUSH', {}) dot.ReceivedFromProxy(301, 'DO_RELEASE', {})
run(1000)
check(muted.DOT00001 == true and lastNote(dot, 'MATCH_LED_STATE', 301).STATE == '1', 'keypad: mute button and LED')
-- volume keypad hold
dot.ReceivedFromProxy(302, 'DO_PUSH', {})
advance(700)
dot.ReceivedFromProxy(302, 'DO_RELEASE', {})
run(3000)
check(muted.DOT00001 == false and vol.DOT00001 > 70, 'keypad: volume up hold unmutes and raises')
-- failed Do Not Disturb change shows the real state again
run(10000)
local realDnd = dnd.DOT00001
dot.ExecuteCommand('DND_TOGGLE', {})
advance(10)
local put = find('/api/dnd/status', 'PUT')
check(put ~= nil, 'dnd: toggle sent')
if put then reply(put, 500, '') end
run(1500)
check(dot.Properties['Do Not Disturb'] == (realDnd and 'On' or 'Off'), 'dnd: failure shows the real state again')
check((dot.Properties['Status'] or ''):find('Do Not Disturb change failed', 1, true) ~= nil, 'dnd: failure status')

-- Echo Show with FireTV: Do Not Disturb too
run(10000)
show.ExecuteCommand('Do Not Disturb', { State = 'On' })
run(1500)
check(dnd.SHOW0001 == true and show.Properties['Do Not Disturb'] == 'On', 'show: Do Not Disturb on')
show.ReceivedFromProxy(300, 'DO_PUSH', {})
run(1500)
check(dnd.SHOW0001 == false, 'show: keypad button toggles Do Not Disturb')
check(show.EchoReport():find('Do Not Disturb  : Off', 1, true) ~= nil, 'show: report has Do Not Disturb')

-------------------------------------------------------------------------------
-- 6. Auto falls back to routines per Echo; 429 is passed through
-------------------------------------------------------------------------------
run(10000)
refuseDirect = true
studio.ReceivedFromProxy(5002, 'SET_VOLUME_LEVEL', { LEVEL = 12 })
run(2000)
check(vol.STUDIO01 == 12, 'fallback: refused direct call retried as a routine')
check(studio.EchoDeviceReport():find('routine', 1, true) ~= nil, 'fallback: driver reports routine')
refuseDirect = false
run(10000)
dot.ReceivedFromProxy(5002, 'SET_VOLUME_LEVEL', { LEVEL = 50 })
advance(10)
local q = find('/speakerVolume')
check(q ~= nil, 'direct still used for the Dot')
if q then reply(q, 429, '', { ['Retry-After'] = '4' }) end
advance(10)
check((dot.Properties['Status'] or ''):find('limiting', 1, true) ~= nil, '429 reaches the driver')
advance(3000)
check(count('/speakerVolume') == 0, '429: waits for Retry-After')
run(3000)
check(vol.DOT00001 == 50, '429: sent after Retry-After')

-------------------------------------------------------------------------------
-- 7. Agent missing: requests fail cleanly and the driver recovers
-------------------------------------------------------------------------------
run(10000)
byFile['alexa_account_agent.c4z'] = {}
dot.ReceivedFromProxy(5002, 'SET_VOLUME_LEVEL', { LEVEL = 10 })
run(1000)
check(vol.DOT00001 == 50, 'no agent: nothing sent')
check(dot.Echo.setting ~= true, 'no agent: nothing left hanging')
byFile['alexa_account_agent.c4z'] = { [30] = 'alexa_account_agent.c4z' }
dot.ExecuteCommand('RECONNECT', {})
run(12000)
dot.ReceivedFromProxy(5002, 'SET_VOLUME_LEVEL', { LEVEL = 15 })
run(2000)
check(vol.DOT00001 == 15, 'agent back: volume works again')
-- The agent never answers (e.g. it is reloading): the request times out
drivers[30] = nil
dot.ReceivedFromProxy(5002, 'SET_VOLUME_LEVEL', { LEVEL = 18 })
advance(34000) -- up to 3 s of slow gap (after the 429), then the 30 s timeout
check(dot.Echo.setting ~= true, 'agent silent: request times out after 30 s')
drivers[30] = agent

-------------------------------------------------------------------------------
-- 8. Reports have no secrets; versions; debug turns itself off
-------------------------------------------------------------------------------
local all = agent.AgentReport() .. dot.EchoDeviceReport() .. show.EchoReport()
check(not all:find('Atnr', 1, true) and not all:find('DOT00001', 1, true) and not all:find('SHOW0001', 1, true), 'reports: no token or serial')
check(agent.DRIVER_VERSION == '2027.01.01.28' and dot.DRIVER_VERSION == '2027.01.01.10' and show.DRIVER_VERSION == '2027.01.01.9', 'versions (agent 2027.01.01.28, Echo Device 2027.01.01.10, Show 2027.01.01.9)')
do
	local vc = show.Properties['Volume Control']
	show.Properties['Volume Control'] = 'Fire TV Key' show.OnPropertyChanged('Volume Control')
	check(show.attribs['Volume Step'] == 1 and show.attribs['Volume Method'] == 1, 'hidden: Show volume settings hidden unless Volume Control is Alexa Cloud')
	show.Properties['Volume Control'] = 'Alexa Cloud' show.OnPropertyChanged('Volume Control')
	check(show.attribs['Volume Step'] == 0 and show.attribs['Volume Method'] == 0, 'hidden: Show volume settings shown on Alexa Cloud')
	show.Properties['Volume Control'] = vc show.OnPropertyChanged('Volume Control')
	check(agent.attribs['Stable Days'] == 1, 'hidden: agent Stable Days hidden while Automatic Updates is Off')
	local tl = agent.Agent.probeTitles('[{"items":[{"title":"My Likes","subtitle":"Amazon Music","providerId":"AMAZON_MUSIC","actions":[{"type":"play"}]},{"title":"Station","actions":[{"type":"browse"}]}]}]')
	check(tl == '1. My Likes | Amazon Music | AMAZON_MUSIC | play\n2. Station |  |  | browse', 'probe titles: one line per item: ' .. tostring(tl))
end
setProp(dot, 'Debug Mode', 'On')
advance(10 * 60 * 1000 + 10)
check(dot.Properties['Debug Mode'] == 'Off', 'volume: debug off after 10 minutes')

-------------------------------------------------------------------------------
-- 9. Updates: one release list, each driver only sees its own file
-------------------------------------------------------------------------------
local U = dot.TheoryUpdater
local manifest = { releases = {
	{ version = '2026.12.31.1', status = 'beta', files = {
		['echo_device.c4z'] = { version = '2026.12.31.1', url = 'u', sha256 = 'x' } } },
	{ version = '2026.12.30.3', status = 'beta', files = {
		['echo_show_firetv.c4z'] = { version = '2026.12.30.3', url = 'u', sha256 = 'x' },
		['echo_device.c4z'] = { version = '2026.12.30.3', url = 'u', sha256 = 'x' },
		['alexa_account_agent.c4z'] = { version = '2026.12.30.3', url = 'u', sha256 = 'x' } } },
} }
check(#U.NewerThan(U.EntriesFor(manifest, 'echo_device.c4z'), '2026.12.30.3') == 1, 'updates: volume driver offered its own new release')
check(#U.NewerThan(U.EntriesFor(manifest, 'echo_show_firetv.c4z'), '2026.12.30.3') == 0, 'updates: Echo Show not offered a volume-only release')
check(#U.NewerThan(U.EntriesFor(manifest, 'alexa_account_agent.c4z'), '2026.12.30.3') == 0, 'updates: agent not offered it either')
check(#U.NewerThan(U.EntriesFor(manifest, 'echo_show_firetv.c4z'), '2026.12.30.1') == 1, 'updates: Echo Show 2026.12.30.1 is offered 2026.12.30.3')


-------------------------------------------------------------------------------
-- 10. Upgrade paths for an Echo Show that signed in by itself
-------------------------------------------------------------------------------
local function resetWorld()
	for k in pairs(drivers) do drivers[k] = nil end
	for k in pairs(byFile) do byFile[k] = nil end
	for i = #pending, 1, -1 do pending[i] = nil end
	for _, t in ipairs(timers) do t.live = false end
end
-- A controller reboot: same Properties and PersistData, fresh Lua.
local function reboot(env, id, dir, file)
	local props, persist = env.Properties, env.PersistData
	drivers[id] = nil
	local fresh = newDriver(id, dir, file, persist)
	for k, v in pairs(props) do fresh.Properties[k] = v end
	return fresh
end
local function upgradedShow(id)
	local e = newDriver(id, 'driver', 'echo_show_firetv.c4z', { alexaDevice = 'Test Show', isOn = true, token = 'paired' })
	e.Properties['Alexa Refresh Token'] = 'Atnr|show-token'
	e.Properties['Alexa Region'] = 'amazon.ca'
	e.Properties['Volume Control'] = 'Alexa Cloud'
	e.Properties['Device IP'] = '192.0.2.10'
	return e
end

-- 10a. Agent first: the agent was signed in on its own before the Show updates.
resetWorld()
local ag = newDriver(30, 'agent', 'alexa_account_agent.c4z')
ag.Properties['Alexa Refresh Token'] = 'Atnr|agent-token'
ag.Properties['Alexa Region'] = 'amazon.ca'
start(ag) run(2000)
check((ag.Properties['Alexa Status'] or ''):find('Connected', 1, true) ~= nil, 'agent first: agent connected')
local sh = upgradedShow(10)
start(sh) advance(50) run(1000)
check(ag.Properties['Alexa Refresh Token'] == 'Atnr|agent-token', 'agent first: agent keeps its own sign-in')
check(sh.Properties['Alexa Refresh Token'] == '', 'agent first: Show clears its copy at once')
check(sh.AccountMode() == 'agent', 'agent first: Show uses the agent')
sh.ReceivedFromProxy(5001, 'SET_VOLUME_LEVEL', { LEVEL = 47 })
run(1500)
check(vol.SHOW0001 == 47, 'agent first: Show volume goes through the agent')
check(sh.Properties['Volume Level'] == '47', 'agent first: Show shows 47')
-- the Show no longer reads by itself; the agent pushes readings
run(10000)
vol.SHOW0001 = 22
run(35000)
check(sh.Alexa.shown == 22, 'agent first: voice change pushed by the agent (22)')

-- 10b. Echo Show first, with a reboot halfway through the hand-over.
resetWorld()
sh = upgradedShow(10)
start(sh) run(2000)
check(sh.AccountMode() == 'own' and sh.Properties['Alexa Status'] == 'Connected', 'Show first: keeps working on its own sign-in')
check(sh.Properties['Alexa Account'] == 'This driver - add the Alexa Account Agent to move it there', 'Show first: says the agent will take the account')
sh.ReceivedFromProxy(5001, 'SET_VOLUME_LEVEL', { LEVEL = 35 })
run(1500)
check(vol.SHOW0001 == 35, 'Show first: volume works with no agent')
-- agent added; the controller reboots after the agent took the sign-in but
-- before it connected to Amazon
ag = newDriver(30, 'agent', 'alexa_account_agent.c4z')
start(ag) advance(50)
check(ag.Properties['Alexa Refresh Token'] == 'Atnr|show-token', 'Show first: agent took the sign-in')
check(sh.Properties['Alexa Refresh Token'] == 'Atnr|show-token', 'Show first: Show still has its copy (agent not connected yet)')
resetWorld() -- nothing in flight survives a reboot
local shProps, shPersist = sh.Properties, sh.PersistData
local agProps, agPersist = ag.Properties, ag.PersistData
sh = newDriver(10, 'driver', 'echo_show_firetv.c4z', shPersist)
for k, v in pairs(shProps) do sh.Properties[k] = v end
ag = newDriver(30, 'agent', 'alexa_account_agent.c4z', agPersist)
for k, v in pairs(agProps) do ag.Properties[k] = v end
start(sh) start(ag) advance(50) run(3000)
check(sh.Properties['Alexa Refresh Token'] == '', 'after reboot: hand-over completes, Show copy cleared')
check(sh.AccountMode() == 'agent', 'after reboot: Show uses the agent')
-- a second reboot after the hand-over: still on the agent
resetWorld()
shProps, shPersist = sh.Properties, sh.PersistData
agProps, agPersist = ag.Properties, ag.PersistData
ag = newDriver(30, 'agent', 'alexa_account_agent.c4z', agPersist)
for k, v in pairs(agProps) do ag.Properties[k] = v end
sh = newDriver(10, 'driver', 'echo_show_firetv.c4z', shPersist)
for k, v in pairs(shProps) do sh.Properties[k] = v end
start(sh) start(ag) advance(50) run(3000)
check(sh.AccountMode() == 'agent', 'second reboot: Show back on the agent (either start order)')
sh.ExecuteCommand('Do Not Disturb', { State = 'On' })
run(1500)
check(dnd.SHOW0001 == true, 'second reboot: Do Not Disturb through the agent')

-- 10c. Agent removed after the hand-over: Fire TV still works, volume says why not.
drivers[30] = nil
byFile['alexa_account_agent.c4z'] = nil
sh.ExecuteCommand('ALEXA_DEVICES', { LIST = '', STATUS = 'Alexa Account Agent removed', SIGNED_IN = 'No', CONNECTED = 'No' })
settle()
check(sh.AccountMode() == 'none', 'agent removed: no account')
check(sh.Properties['Alexa Status'] == 'Volume and Do Not Disturb need the Alexa Account Agent', 'agent removed: status explains')
sh.ReceivedFromProxy(5001, 'UP', {})
advance(10)
check(find(':8080/v1/FireTV?action=dpad_up') ~= nil, 'agent removed: Fire TV keys still work')
for i = #pending, 1, -1 do pending[i] = nil end

-- 10d. Agent signed in to a different Amazon account: the Show keeps its sign-in.
resetWorld()
local otherDevices = DEVICES
DEVICES = '{"devices":[{"deviceFamily":"ECHO","serialNumber":"ELSE0001","deviceType":"A2","accountName":"Someone Else"}]}'
ag = newDriver(30, 'agent', 'alexa_account_agent.c4z')
ag.Properties['Alexa Refresh Token'] = 'Atnr|other-account'
start(ag) run(2000)
DEVICES = otherDevices
sh = upgradedShow(10)
start(sh) advance(50) amazon() advance(50)
check(sh.Properties['Alexa Refresh Token'] == 'Atnr|show-token', 'other account: Show keeps its own sign-in')
check(sh.AccountMode() == 'own', 'other account: Show stays on its own sign-in')

-- 11. Room connections (Echo Device: media player + speaker).
resetWorld()
local function roomWorld(opts)
	opts = opts or {}
	local v = newDriver(40, 'device', 'echo_device.c4z')
	local binds, providers = {}, {}
	v.binds = binds
	if (opts.endpointTaken) then providers[4011] = 99 end
	if (opts.volumeTaken) then providers[4013] = 98 end
	function v.C4:GetBoundConsumerDevices(dev, b)
		if (dev == 0 and b == 5001) then return { [41] = 'Echo Device' } end
		if (dev == 0 and b == 5002) then return { [42] = 'Echo Device Speaker' } end
		return {}
	end
	function v.C4:GetRoomID(p) return (p == 42) and 70 or 0 end
	function v.C4:GetBindingsByDevice(room)
		if (room ~= 70 or opts.unreadable) then return nil end
		return { bindings = {
			{ bindingid = 4001, name = 'Video End-Point', class = 'VIDEO_SELECTION', consumer = 'True' },
			{ bindingid = 4011, name = 'Audio End-Point 1', class = 'AUDIO_SELECTION', consumer = 'True' },
			{ bindingid = 4012, name = 'Audio End-Point 2', class = 'AUDIO_SELECTION', consumer = 'True' },
			{ bindingid = 4004, name = 'Video Volume 1', class = 'VIDEO_VOLUME', consumer = 'True' },
			{ bindingid = 4013, name = 'Audio Volume 1', class = 'AUDIO_VOLUME', consumer = 'True' },
			{ bindingid = 4014, name = 'Video Audio End-Point', class = 'AUDIO_SELECTION', consumer = 'True' },
		} }
	end
	function v.C4:GetBoundProviderDevice(dev, b)
		if (dev == 42 and b == 3000) then return providers.internal or 0 end
		if (dev == 70) then return providers[b] or 0 end
		return 0
	end
	function v.C4:Bind(pd, pb, cd, cb, cls)
		binds[#binds + 1] = { pd, pb, cd, cb, cls }
		if (cd == 70) then providers[cb] = pd elseif (cd == 42) then providers.internal = pd end
	end
	return v
end
local function hasBind(v, pd, pb, cd, cb, cls)
	for _, b in ipairs(v.binds) do
		if (b[1] == pd and b[2] == pb and b[3] == cd and b[4] == cb and b[5] == cls) then return true end
	end
	return false
end
local rv = roomWorld()
start(rv) advance(100)
check(hasBind(rv, 41, 4100, 42, 3000, 'STEREO'), 'room: source Audio Out connected to speaker Audio In')
check(hasBind(rv, 42, 7000, 70, 4011, 'AUDIO_SELECTION'), 'room: speaker is the room Audio End-Point 1')
check(hasBind(rv, 42, 7000, 70, 4013, 'AUDIO_VOLUME'), 'room: speaker is the room Audio Volume 1')
check(#rv.binds == 3, 'room: nothing else connected (not End-Point 2 or video)')
check(string.find(rv.Properties['Room Connections'] or '', 'Connected:', 1, true) == 1 and not string.find(rv.Properties['Room Connections'], ';', 1, true), 'room: status lists what was connected: ' .. tostring(rv.Properties['Room Connections']))
check(rv.PersistData.roomConnectDone == true, 'room: runs once (remembered)')
-- reboot after a connection was removed: not made again; the action does it
local again = roomWorld()
again.PersistData = { roomConnectDone = true }
start(again) advance(100)
check(#again.binds == 0, 'room: not reconnected after a reboot')
again.ExecuteCommand('ROOM_CONNECT', {})
check(#again.binds == 3, 'room: Connect to Room action makes the empty connections')
-- room already has an audio end point and volume device: left alone
local taken = roomWorld({ endpointTaken = true, volumeTaken = true })
start(taken) advance(100)
check(not hasBind(taken, 42, 7000, 70, 4011, 'AUDIO_SELECTION') and not hasBind(taken, 42, 7000, 70, 4013, 'AUDIO_VOLUME'), 'room: never replaces existing room devices')
check(string.find(taken.Properties['Room Connections'] or '', 'already has', 1, true) ~= nil, 'room: status says the room already has a device')
-- room bindings unreadable: no guess
local blind = roomWorld({ unreadable = true })
start(blind) advance(100)
check(not hasBind(blind, 42, 7000, 70, 4011, 'AUDIO_SELECTION') and string.find(blind.Properties['Room Connections'] or '', 'Connections', 1, true) ~= nil, 'room: unreadable room -> asks to connect by hand')
-- volume on the speaker proxy, feedback to the room output; source proxy only does power
rv.ReceivedFromProxy(5002, 'SET_VOLUME_LEVEL', { LEVEL = '20', OUTPUT = '7000' })
check(rv.Link.output == 7000, 'room: speaker OUTPUT tracked (7000)')
local n0 = #rv.notes
rv.ReceivedFromProxy(5001, 'ON', {})
check(rv.notes[#rv.notes] and rv.notes[#rv.notes].b == 5001 and rv.notes[#rv.notes].cmd == 'ON', 'room: source ON acknowledged')
rv.ReceivedFromProxy(5001, 'PLAY', {})
check(#rv.notes == n0 + 1, 'room: no fake playback handling')

-- 12. Hub volume tests (Echo Device).
do
	local results = {}
	rv.HubReporter.ActionResult = function(ctx, text, ok) results[#results + 1] = { text = text, ok = ok } end
	rv.Echo.volume = 40
	local before = rv.Echo.volume
	local r = rv.VolumeTest.room({ level = 80 }, {})
	check(r == nil, 'hub test: room test runs (finishes later)')
	advance(9000)
	check(#results == 1 and results[1].ok == false and string.find(results[1].text, 'did NOT reach', 1, true) ~= nil, 'hub test: room that drops the level is reported: ' .. tostring(results[1] and results[1].text))
	check(string.find(results[1].text, 'SET_VOLUME_LEVEL 50', 1, true) ~= nil, 'hub test: level capped at 50')
	-- a room that forwards the level to the driver
	local sent
	function rv.C4:SendToDevice(target, cmd, params)
		if (target == 70 and cmd == 'SET_VOLUME_LEVEL') then
			sent = params.LEVEL
			rv.ReceivedFromProxy(5002, 'SET_VOLUME_LEVEL', { LEVEL = params.LEVEL, OUTPUT = '7000' })
		end
	end
	results = {}
	rv.HubReporter.ActionResult = function(ctx, text, ok) results[#results + 1] = { text = text, ok = ok } end
	rv.VolumeTest.room({ level = 30 }, {})
	advance(9000)
	check(sent == '30' and results[1] and results[1].ok == true, 'hub test: room that forwards the level is reported OK')
	check(rv.VolumeTest.driver({}, {}) ~= nil, 'hub test: driver test needs a level')

	-- speaker hidden from the Navigators once
	local hides = {}
	function rv.C4:SendToDevice(target, cmd, params)
		if (cmd == 'SET_DEVICE_HIDDEN_STATE') then hides[#hides + 1] = { room = target, p = params } end
	end
	function rv.C4:GetDevicesByC4iName(name) if (name == 'roomdevice.c4i') then return { [70] = 'A', [71] = 'B' } end return {} end
	local spkId = select(2, rv.RoomConnect.proxies())
	rv.PersistData.speakerHidden = nil
	rv.SpeakerHide.firstInit()
	check(#hides == 2 and hides[1].p.PROXY_GROUP == 'ALL' and hides[1].p.IS_HIDDEN == true and hides[1].p.DEVICE_ID == spkId and spkId ~= nil, 'speaker: hidden in every room, all menus (speaker ' .. tostring(spkId) .. ')')
	check(rv.PersistData.speakerHidden == true, 'speaker: remembered as hidden once')
	hides = {}
	rv.SpeakerHide.firstInit()
	check(#hides == 0, 'speaker: not hidden again after a reboot or update (stays as set in Composer)')
	rv.ExecuteCommand('LUA_ACTION', { ACTION = 'HIDE_SPEAKER' })
	check(#hides == 2, 'speaker: Hide Speaker from Navigators action hides it again')
	check(string.find(rv.EchoDeviceReport(), 'Speaker hidden', 1, true) ~= nil, 'speaker: report shows hide status')
	rv.PersistData.speakerHidden = nil
	function rv.C4:GetDevicesByC4iName() return {} end
	rv.SpeakerHide.firstInit()
	check(rv.PersistData.speakerHidden == nil, 'speaker: no rooms found, so it tries again next start')
end


-- Toggle Do Not Disturb action (both Echo drivers)
do
	for _, d in ipairs({ show, dot }) do
		local calls = 0
		local V = d.EchoControls.cfg and d.EchoControls.cfg.volume
		if (V) then
			local real = V.dndToggle
			V.dndToggle = function() calls = calls + 1 end
			local realCan = d.EchoControls.cfg.canDnd
			d.EchoControls.cfg.canDnd = function() return true end
			d.ExecuteCommand('LUA_ACTION', { ACTION = 'DND_TOGGLE' })
			V.dndToggle, d.EchoControls.cfg.canDnd = real, realCan
		end
		check(calls == 1, 'Toggle Do Not Disturb action reaches the toggle (' .. tostring(d.DRIVER_VERSION) .. ')')
	end
end

-- 13. Playback control and now playing (Echo Device)
do
	-- agent: pick this Echo's session from list-media-sessions
	local json = '{"mediaSessionList":[{"endpointList":[{"id":{"deviceSerialNumber":"OTHER","deviceType":"T"}}],"nowPlayingData":{"playerState":"PLAYING","infoText":{"title":"Wrong"}}},' ..
		'{"endpointList":[{"id":{"deviceSerialNumber":"CL1","deviceType":"C"},"memberList":[{"deviceSerialNumber":"SER1","deviceType":"T1"}]}],' ..
		'"nowPlayingData":{"playerState":"PLAYING","infoText":{"subText1":"Artist \\u00e9","subText2":"Album","title":"Song"},' ..
		'"mainArt":{"fullUrl":"https://img/600.jpg"},"progress":{"mediaLength":237000,"mediaProgress":47675},"provider":{"providerName":"Amazon Music"},' ..
		'"transport":{"next":"ENABLED","playPause":"ENABLED","previous":"DISABLED"}}}]}'
	local np = agent.AlexaApi.npPick(agent.AlexaJsonDecode(json), { serial = 'SER1' })
	check(np and np.title == 'Song' and np.artist == 'Artist \195\169' and np.album == 'Album' and np.state == 'PLAYING' and np.art == 'https://img/600.jpg'
		and np.length == 237000 and np.next == true and np.previous == false and np.provider == 'Amazon Music', 'playback: agent picks the Echo\'s session (member of a group), UTF-8 text')
	check(np.target and np.target.serial == 'CL1' and np.target.deviceType == 'C', 'playback: Echo playing in a speaker group -> commands go to the group')
	local solo = agent.AlexaApi.npPick(agent.AlexaJsonDecode('{"mediaSessionList":[{"endpointList":[{"id":{"deviceSerialNumber":"SER1","deviceType":"T1"}}],"nowPlayingData":{"playerState":"PAUSED"}}]}'), { serial = 'SER1' })
	check(solo.state == 'PAUSED' and solo.target == nil, 'playback: Echo playing alone -> commands go to the Echo')
	local none = agent.AlexaApi.npPick(agent.AlexaJsonDecode('{"mediaSessionList":[]}'), { serial = 'SER1' })
	check(type(none) == 'table' and none.state == nil, 'playback: nothing playing -> empty')

	-- device: new device defaults to Volume and Playback
	local w = roomWorld()
	start(w) advance(100)
	check(w.Properties['Control Mode'] == 'Volume and Playback', 'playback: new device starts on Volume and Playback')
	-- updated from an earlier version: stays Volume Only
	local old = roomWorld()
	old.PersistData.roomConnectDone = true
	start(old) advance(100)
	check(old.Properties['Control Mode'] == 'Volume Only', 'playback: updated device stays on Volume Only')

	-- Volume Only: no reads, no buttons
	local reads, cmds = 0, {}
	old.AlexaLink.linked = function() return true end
	old.AlexaLink.npRead = function(done) reads = reads + 1 done({ CODE = '200', STATE = 'PLAYING', TITLE = 'T' }) end
	old.AlexaLink.npCommand = function(cmd, done) cmds[#cmds + 1] = cmd done(200) end
	advance(120000)
	check(reads == 0, 'playback: Volume Only makes no now-playing requests')
	local n0 = #old.notes
	old.ReceivedFromProxy(5001, 'GetDashboard', { NAVID = 'n1', SEQ = '5' })
	local dash, reply
	for i = n0 + 1, #old.notes do
		local n = old.notes[i]
		if (n.cmd == 'SEND_EVENT' and n.params.NAME == 'DashboardChanged') then dash = n.params.EVTARGS end
		if (n.cmd == 'DATA_RECEIVED' and n.params.SEQ == '5') then reply = true end
	end
	check(dash == '<Items></Items>' and reply, 'playback: Volume Only shows no buttons; Navigator request answered')
	old.ReceivedFromProxy(5001, 'PLAY', {})
	check(#cmds == 0, 'playback: Volume Only ignores transport commands')

	-- switch to Volume and Playback
	old.Properties['Control Mode'] = 'Volume and Playback'
	old.OnPropertyChanged('Control Mode')
	old.AlexaLink.npRead = function(done)
		reads = reads + 1
		done({ CODE = '200', STATE = 'PLAYING', TITLE = 'Song', ARTIST = 'Artist', ALBUM = 'Album', ART = 'https://img/a.jpg',
			LENGTH = '237000', POSITION = '47675', NEXT = 'True', PREVIOUS = 'True', PLAYPAUSE = 'True' })
	end
	n0 = #old.notes
	advance(1000)
	local media, items, prog
	for i = n0 + 1, #old.notes do
		local n = old.notes[i]
		if (n.cmd == 'UPDATE_MEDIA_INFO') then media = n.params end
		if (n.cmd == 'SEND_EVENT' and n.params.NAME == 'DashboardChanged') then items = n.params.EVTARGS end
		if (n.cmd == 'SEND_EVENT' and n.params.NAME == 'ProgressChanged') then prog = n.params.EVTARGS end
	end
	check(reads == 1 and media and media.TITLE == 'Song' and media.ARTIST == 'Artist - Album' and media.IMAGEURL == 'https://img/a.jpg', 'playback: now playing sent to the media player (artist - album)')
	check(items == '<Items>SkipRev Pause SkipFwd</Items>', 'playback: buttons while playing: ' .. tostring(items))
	check(prog and string.find(prog, '<length>237</length>', 1, true) ~= nil, 'playback: progress sent: ' .. tostring(prog))
	advance(10500)
	check(reads == 2, 'playback: reads every 10 s while playing')
	old.ReceivedFromProxy(5001, 'PAUSE', {})
	old.ReceivedFromProxy(5001, 'SKIP_FWD', {})
	old.ReceivedFromProxy(5001, 'SKIP_REV', {})
	check(cmds[1] == 'Pause' and cmds[2] == 'Next' and cmds[3] == 'Previous', 'playback: transport commands reach Amazon')
	-- read after a command comes quickly
	local r0 = reads
	advance(2000)
	check(reads == r0 + 1, 'playback: reads again shortly after a command')
	-- paused: Play button
	old.AlexaLink.npRead = function(done) reads = reads + 1 done({ CODE = '200', STATE = 'PAUSED', TITLE = 'Song', NEXT = 'False', PREVIOUS = 'False', PLAYPAUSE = 'True' }) end
	old.EchoPlayback.read()
	check(old.EchoPlayback.dashboardItems() == 'Play', 'playback: paused shows Play only (no next/previous when Amazon hides them)')
	-- Amazon limits: back off
	old.AlexaLink.npRead = function(done) reads = reads + 1 done({ CODE = '429', RETRY_MS = '' }) end
	old.EchoPlayback.read()
	old.EchoPlayback.read()
	check(old.EchoPlayback.nextDelay() >= 120000, 'playback: backs off after failures: ' .. tostring(old.EchoPlayback.nextDelay()))
	check(string.find(old.EchoDeviceReport(), 'Control Mode', 1, true) ~= nil, 'playback: report shows Control Mode')
	-- back to Volume Only clears the now playing
	old.Properties['Control Mode'] = 'Volume Only'
	n0 = #old.notes
	old.OnPropertyChanged('Control Mode')
	local cleared
	for i = n0 + 1, #old.notes do
		local n = old.notes[i]
		if (n.cmd == 'UPDATE_MEDIA_INFO' and n.params.TITLE == '') then cleared = true end
	end
	check(cleared and old.EchoPlayback.dashboardItems() == '', 'playback: Volume Only clears now playing and buttons')
	r0 = reads
	advance(300000)
	check(reads == r0, 'playback: no reads after switching to Volume Only')
end

-- 13b. Room media bar (Echo selected in a room)
do
	local w = roomWorld()
	start(w) advance(100)
	local sent = {}
	function w.C4:SendToDevice(target, cmd, params) if (cmd == 'UPDATE_MEDIA_INFO') then sent[#sent + 1] = { room = target, p = params } end end
	w.AlexaLink.linked = function() return true end
	w.AlexaLink.npRead = function(done) done({ CODE = '200', STATE = 'PLAYING', TITLE = 'Song', ARTIST = 'Artist', ALBUM = 'Album', ART = 'https://img/a.jpg', NEXT = 'True', PREVIOUS = 'True', PLAYPAUSE = 'True' }) end
	w.ReceivedFromProxy(5001, 'DEVICE_SELECTED', { ROOM_ID = '95' })
	advance(1000)
	local m = lastNote(w, 'UPDATE_MEDIA_INFO', 5001)
	check(#sent == 0 and m and m.TITLE == 'Song' and m.IMAGEURL == 'https://img/a.jpg', 'playback: now playing goes to the media service only (not to rooms)')
	w.AlexaLink.npRead = function(done) done({ CODE = '200', STATE = 'PLAYING', TITLE = 'Song 2', ART = 'https://m.media-amazon.com/images/I/81sD+kAZ.jpg', NEXT = 'True', PREVIOUS = 'True', PLAYPAUSE = 'True' }) end
	w.EchoPlayback.read()
	m = lastNote(w, 'UPDATE_MEDIA_INFO', 5001)
	check(m and m.IMAGEURL == 'https://m.media-amazon.com/images/I/81sD%2BkAZ.jpg', 'playback: cover art address with + is percent-encoded: ' .. tostring(m and m.IMAGEURL))
	w.ReceivedFromProxy(5001, 'DEVICE_DESELECTED', { ROOM_ID = '95' })
	check(w.EchoPlayback.selectedRooms()[95] == nil, 'playback: deselected')
	w.ReceivedFromProxy(5001, 'SELECT_SOURCE', { ROOM_ID = '96', MEDIA_ID = '0' })
	check(w.EchoPlayback.selectedRooms()[96] == true, 'playback: SELECT_SOURCE marks the room')
	w.ReceivedFromProxy(5001, 'OFF', {})
	check(w.EchoPlayback.selectedRooms()[96] == nil, 'playback: room off forgets the room')
	check(w.EchoPlayback.selectedRooms()[95] == nil, 'playback: deselected room gets no more updates')
end

-- 13c. Browsing For You and room behaviour (Echo Device, media service)
do
	-- agent: For You sections and items
	local realGet = agent.AlexaApi.get
	local screen = '{"sections":[{"id":"RECENTLY_PLAYED","title":"Recently Played","mediaCollection":{"contentToken":"TOKA"}},' ..
		'{"id":"X","title":"No token"},{"id":"R","title":"Radio","mediaCollection":{"contentToken":"TOKB"}}]}'
	local items = '[{"contentToken":"TOKA","items":[' ..
		'{"title":"Song One","subtitle":"Amazon Music","defaultActionId":"a1","images":[{"type":"SMALL","url":"https://s"},{"type":"MEDIUM","url":"https://m"}],' ..
		'"actions":[{"id":"a1","type":"play","method":"PUT","uri":"/api/entertainment/v1/player/queue","payloadTemplate":"{\\"queueId\\":\\"Q1\\",\\"deviceSerialNumber\\":\\"$dsn\\",\\"deviceType\\":\\"$deviceType\\"}"}]},' ..
		'{"title":"Station list","defaultActionId":"b1","actions":[{"id":"b1","type":"browse","contentToken":"TOKC"}]},' ..
		'{"title":"App only","defaultActionId":"o1","actions":[{"id":"o1","type":"openApp"}]}]}]'
	local asked = {}
	agent.AlexaApi.get = function(path, cb)
		asked[#asked + 1] = path
		if (path == '/api/entertainment/v1/screen') then cb(200, screen)
		elseif (string.find(path, 'mediaCollections?contentToken=TOKA', 1, true)) then cb(200, items)
		else cb(404, '') end
	end
	local secs
	agent.AlexaApi.browse('', function(code, list) secs = list end)
	check(secs and #secs == 2 and secs[1].kind == 'folder' and secs[1].title == 'Recently Played' and secs[2].title == 'Radio' and secs[1].image == 'https://m', 'browse: For You sections with content only, each with its first cover')
	local got
	agent.AlexaApi.browse(secs[1].id, function(code, list) got = list end)
	check(got and #got == 2 and got[1].kind == 'play' and got[1].title == 'Song One' and got[1].image == 'https://m'
		and got[2].kind == 'folder' and got[2].title == 'Station list', 'browse: items that play or open a folder; app-only items left out')
	check(string.find(table.concat(asked, ' '), 'TOKA', 1, true) ~= nil, 'browse: section token used by the agent only')
	agent.AlexaApi.get = realGet
	-- play: template filled in for this Echo
	local entry = agent.Alexa.browse.items[string.sub(got[1].id, 2)]
	check(entry and entry.uri == '/api/entertainment/v1/player/queue' and entry.method == 'PUT', 'browse: play request kept by the agent')
	local bad
	agent.AlexaApi.playItem({ serial = 'S1', deviceType = 'T1' }, 'p999999', function(code) bad = code end)
	check(bad == 404, 'browse: unknown item refused')
	-- Amazon Music: My Likes (from Recently Played) and My Soundtrack pinned on top
	local screen2 = '{"sections":[{"id":"RECENTLY_PLAYED","title":"Recently Played","mediaCollection":{"contentToken":"TOKA"}},' ..
		'{"id":"Mobile.ForYou.AmazonMusicRecommendations","title":"Music from Amazon Music","mediaCollection":{"contentToken":"TOKM"}}]}'
	local recent2 = '[{"items":[{"title":"My Likes","providerId":"AMAZON_MUSIC","defaultActionId":"l1",' ..
		'"actions":[{"id":"l1","type":"play","method":"PUT","uri":"/api/entertainment/v1/player/queue","payloadTemplate":"{\\"queueId\\":\\"QL\\"}"}]}]}]'
	local am = '[{"items":[{"title":"Party Mix","providerId":"AMAZON_MUSIC","defaultActionId":"m1",' ..
		'"actions":[{"id":"m1","type":"play","method":"PUT","uri":"/api/entertainment/v1/player/queue","payloadTemplate":"{\\"queueId\\":\\"QM\\"}"}]}]}]'
	local recentBody = recent2
	agent.AlexaApi.get = function(path, cb)
		if (path == '/api/entertainment/v1/screen') then cb(200, screen2)
		elseif (string.find(path, 'contentToken=TOKA', 1, true)) then cb(200, recentBody)
		elseif (string.find(path, 'contentToken=TOKM', 1, true)) then cb(200, am)
		else cb(404, '') end
	end
	local secs2, amList
	agent.AlexaApi.browse('', function(code, list) secs2 = list end)
	agent.AlexaApi.browse(secs2[2].id, function(code, list) amList = list end)
	check(amList and #amList == 3 and amList[1].title == 'My Likes' and amList[2].title == 'My Soundtrack' and amList[3].title == 'Party Mix',
		'pinned: My Likes and My Soundtrack on top of Amazon Music')
	check(string.sub(amList[1].id, 1, 1) == 'v' and string.sub(amList[2].id, 1, 1) == 'v' and string.find(amList[2].image, 'browse/my_soundtrack.png', 1, true) and string.find(amList[1].image, 'browse/my_likes.png', 1, true),
		'pinned: My Likes and My Soundtrack are asked for in words (even when Recently Played lists them); each row has its own picture')
	local realTC, typedB = agent.AlexaApi.textCommand, {}
	agent.AlexaApi.textCommand = function(dev, text, done) typedB[#typedB + 1] = text done(200) end
	local realSearch, searched = agent.AlexaApi.playSearch, nil
	agent.AlexaApi.playSearch = function(dev, phrase, provider, done) searched = phrase done(200) end
	agent.AlexaApi.playItem({ serial = 'S1', deviceType = 'T1' }, amList[1].id, function() end)
	agent.AlexaApi.playItem({ serial = 'S1', deviceType = 'T1' }, amList[2].id, function() end)
	check(typedB[1] == 'shuffle My Likes playlist from Amazon Music' and typedB[2] == 'play My Soundtrack from Amazon Music' and searched == nil, 'pinned: typed as a person would say them: ' .. tostring(typedB[1]) .. ' / ' .. tostring(typedB[2]))
	agent.AlexaApi.playSearch, agent.AlexaApi.textCommand = realSearch, realTC
	recentBody = '[{"items":[]}]'
	-- capture what is playing, captured stations and where the rows go
	local A = agent.AlexaApi
	local function np(service, title, sub1, sub2, meta, state)
		local ref = meta and ('{"content":{"metadataType":"' .. meta .. '"}}') or nil
		return { playerState = state or 'PLAYING', infoText = { title = title, subText1 = sub1, subText2 = sub2 },
			provider = { providerName = service }, mediaReference = ref and { value = ref } or nil }
	end
	local r1 = A.captureParse(np('Amazon Music', 'Song', 'Artist', 'My Likes', 'PLAYLIST'))
	local r2 = A.captureParse(np('iHeartRadio', 'boom 97.3', nil, nil, nil))
	local r3, why3 = A.captureParse(np('Amazon Music', 'Song', 'Artist', 'Album', 'ALBUM'))
	local r4, why4 = A.captureParse(np('Audible', 'Book', 'Author', 'Series', 'PLAYLIST'))
	check(r1 and r1.name == 'My Likes' and r1.provider == 'AMAZON_MUSIC' and r2 and r2.name == 'boom 97.3' and r2.provider == 'I_HEART_RADIO',
		'capture: playlist and radio station names taken')
	check(r3 == nil and string.find(why3, 'song or album', 1, true) and r4 == nil and string.find(why4, 'Audible', 1, true),
		'capture: a song/album or a service Alexa can not play from by name is refused with the reason')
	local sessions = '{"mediaSessionList":[' ..
		'{"nowPlayingData":{"playerState":"PLAYING","infoText":{"title":"T","subText1":"A","subText2":"Road Trip"},"provider":{"providerName":"Amazon Music"},"mediaReference":{"value":"{\\"content\\":{\\"metadataType\\":\\"STATION\\"}}"}}},' ..
		'{"nowPlayingData":{"playerState":"PLAYING","infoText":{"title":"boom 97.3"},"provider":{"providerName":"iHeartRadio"}}},' ..
		'{"nowPlayingData":{"playerState":"PLAYING","infoText":{"title":"Song","subText1":"A","subText2":"Album"},"provider":{"providerName":"Amazon Music"},"mediaReference":{"value":"{\\"content\\":{\\"metadataType\\":\\"ALBUM\\"}}"}}}]}'
	agent.AlexaApi.get = function(path, cb)
		if (string.find(path, '^/api/np/list%-media%-sessions%?deviceSerialNumber=')) then cb(200, sessions)
		elseif (path == '/api/entertainment/v1/screen') then cb(200, screen2)
		elseif (string.find(path, 'contentToken=TOKA', 1, true)) then cb(200, recentBody)
		elseif (string.find(path, 'contentToken=TOKM', 1, true)) then cb(200, am)
		else cb(404, '') end
	end
	agent.PersistData.capturedRows = nil
	local capLines
	-- first, nothing in Recently Played yet: nothing captured, and it says why
	recentBody = '[{"items":[]}]'
	agent.Agent.capture(function(added, lines) capLines = lines end)
	check(#A.captured() == 0 and string.find(table.concat(capLines or {}, ' '), 'not in Recently Played yet', 1, true), 'capture: only what Recently Played lists is captured (says to try again shortly)')
	local cs = tostring(agent.Properties['Capture Status'])
	check(string.find(cs, 'Still capturing:', 1, true) and string.find(cs, '30 s left', 1, true), 'capture: not listed yet -> Capture Status shows it is still capturing, with a countdown: ' .. cs)
	advance(5000)
	check(string.find(tostring(agent.Properties['Capture Status']), '25 s left', 1, true), 'capture: the countdown updates every 5 s')
	advance(30000)
	cs = tostring(agent.Properties['Capture Status'])
	check(not string.find(cs, 'Still capturing', 1, true) and string.find(cs, 'did not show up in Recently Played within 30 s', 1, true) and #A.captured() == 0, 'capture: gives up after 30 s and says so: ' .. cs)
	-- shows up while it waits: captured by itself, with the time it took
	agent.Agent.capture(function() end)
	check(string.find(tostring(agent.Properties['Capture Status']), 'Still capturing', 1, true), 'capture: waiting again')
	local savedRecent = recentBody
	recentBody = '[{"items":[' ..
		'{"title":"Road Trip","providerId":"AMAZON_MUSIC","defaultActionId":"r1","actions":[{"id":"r1","type":"play","method":"PUT","uri":"/api/entertainment/v1/player/queue","payloadTemplate":"{\\"queueId\\":\\"QR\\"}"}]},' ..
		'{"title":"boom 97.3","providerId":"I_HEART_RADIO","defaultActionId":"b1","actions":[{"id":"b1","type":"play","method":"PUT","uri":"/api/entertainment/v1/player/queue","payloadTemplate":"{\\"queueId\\":\\"QB\\"}"}]}]}]'
	advance(10000)
	cs = tostring(agent.Properties['Capture Status'])
	check(not string.find(cs, 'Still capturing', 1, true) and string.find(cs, 'captured "Road Trip"', 1, true) and #A.captured() == 2 and string.find(tostring(agent.Agent.captureNote), 'in Recently Played after 10 s', 1, true), 'capture: saved by itself once it shows up, time logged: ' .. cs)
	agent.PersistData.capturedRows = nil
	agent.Agent.showCaptured()
	recentBody = savedRecent
	-- a restart while still capturing doesn't leave it on the field
	agent.Properties['Capture Status'] = '2027-01-01 18:45: Still capturing: X'
	agent.Agent.captureRestartCheck()
	check(string.find(tostring(agent.Properties['Capture Status']), 'driver restart', 1, true), 'capture: a restart clears "still capturing"')
	recentBody = '[{"items":[' ..
		'{"title":"Road Trip","providerId":"AMAZON_MUSIC","defaultActionId":"r1","actions":[{"id":"r1","type":"play","method":"PUT","uri":"/api/entertainment/v1/player/queue","payloadTemplate":"{\\"queueId\\":\\"QR\\"}"}]},' ..
		'{"title":"boom 97.3","providerId":"I_HEART_RADIO","defaultActionId":"b1","actions":[{"id":"b1","type":"play","method":"PUT","uri":"/api/entertainment/v1/player/queue","payloadTemplate":"{\\"queueId\\":\\"QB\\"}"}]}]}]'
	agent.Agent.capture(function(added, lines) capLines = lines end)
	local ap, at = agent.Properties, agent.attribs
	check(#A.captured() == 2 and ap['Captured Station 1'] == 'Road Trip' and ap['Captured Station 2'] == 'boom 97.3' and at['Captured Station 2'] == 0 and at['Captured Station 3'] == 1,
		'capture: every playlist or station playing is added, one field each, the rest hidden: ' .. table.concat(capLines or {}, ' | '))
	check(ap['Captured Station 1 Play Method'] == 'Voice Request' and at['Captured Station 1 Play Method'] == 0 and at['Captured Station 3 Play Method'] == 1, 'play method: each station shows its method, Voice Request by default; hidden for empty fields')
	-- the tests below use the saved request; Voice Request is tested after them
	ap['Captured Station 1 Play Method'] = 'Saved Request' agent.OnPropertyChanged('Captured Station 1 Play Method')
	ap['Captured Station 2 Play Method'] = 'Saved Request' agent.OnPropertyChanged('Captured Station 2 Play Method')
	check(A.captured()[1].method == 'Saved Request' and A.captured()[2].method == 'Saved Request', 'play method: the choice is kept with the station')
	agent.Agent.capture(function(added, lines) capLines = lines end)
	check(#A.captured() == 2 and string.find(table.concat(capLines, ' '), 'already captured', 1, true), 'capture: the same station is not added twice')
	-- captured again with a new request from Recently Played: refreshed in place (same field and id), also after a rename
	local rt = A.captured()[1]
	local rtCid, rtSlot = rt.cid, rt.slot
	rt.name = 'My Road Trip'
	recentBody = string.gsub(recentBody, 'QR', 'QR2')
	agent.Agent.capture(function(added, lines) capLines = lines end)
	check(#A.captured() == 2 and rt.cid == rtCid and rt.slot == rtSlot and string.find(rt.play.template, 'QR2', 1, true) and rt.name == 'My Road Trip'
		and string.find(table.concat(capLines, ' '), 'updated "My Road Trip"', 1, true), 'capture: capturing again refreshes the saved request in place (same field and id, renamed row matched by its Amazon title)')
	rt.name = 'Road Trip'
	recentBody = string.gsub(recentBody, 'QR2', 'QR')
	agent.Agent.capture(function() end)
	-- where the rows go
	ap['My Likes and My Soundtrack'] = 'In Music from Amazon Music'
	local top, sec
	A.browse('', function(_, l) top = l end)
	A.browse(top[#top].id, function(_, l) sec = l end)
	check(top[1].title == 'boom 97.3' and top[2].kind == 'folder' and sec[1].title == 'My Likes' and sec[2].title == 'My Soundtrack' and sec[3].title == 'Road Trip',
		'placement: Amazon Music section holds the two rows and Amazon captures; other services on the first page')
	ap['My Likes and My Soundtrack'] = 'First Page, under Now Playing'
	A.browse('', function(_, l) top = l end)
	check(top[1].title == 'My Likes' and top[2].title == 'My Soundtrack' and top[3].title == 'Road Trip' and top[4].title == 'boom 97.3' and top[5].kind == 'folder',
		'placement: first page lists the rows before the sections')
	ap['My Likes and My Soundtrack'] = 'Off'
	A.browse('', function(_, l) top = l end)
	A.browse(top[#top].id, function(_, l) sec = l end)
	check(top[1].title == 'Road Trip' and top[2].title == 'boom 97.3' and sec[1].title == 'Party Mix', 'placement: Off hides only My Likes and My Soundtrack')
	check(string.sub(top[1].id, 1, 1) == 'p' and string.sub(top[2].id, 1, 1) == 'p', 'captured: played with Amazon\'s own request from Recently Played (Amazon Music and other services)')
	local roadRow
	for _, c in ipairs(A.captured()) do if (c.name == 'Road Trip') then roadRow = c end end
	check(roadRow and roadRow.play and roadRow.play.uri and roadRow.play.template, 'captured: Amazon\'s request from Recently Played is saved with the row')
	recentBody = '[{"items":[]}]'
	A.browse('', function(_, l) top = l end)
	check(top[1].title == 'Road Trip' and string.sub(top[1].id, 1, 1) == 'p', 'captured: after it drops off Recently Played, the saved request is still used')
	-- captured before requests were saved, and gone from Recently Played: plays nothing, says so
	local keepPlay = roadRow.play
	roadRow.play = nil
	local said
	local realPS = A.playSearch
	A.playSearch = function(dev, phrase, provider, done) said = phrase done(200) end
	A.browse('', function(_, l) top = l end)
	local code
	A.playItem({ serial = 'X', deviceType = 'Y' }, top[1].id, function(c) code = c end)
	check(said == nil and code == 404 and string.find(tostring(A.captureNote), 'capture it again', 1, true), 'captured: never a search by name; says to capture it again')
	check(string.find(tostring(agent.Properties['Capture Status']), 'capture it again', 1, true), 'captured: Capture Status says it needs capturing again')
	A.playSearch = realPS
	recentBody = (string.gsub(recent2, 'My Likes', 'Road Trip'))
	local savedN
	A.saveRecentPlays(function(n) savedN = n end)
	check(savedN == 1 and roadRow.play ~= nil, 'captured: a row from before picks up its request while still in Recently Played')
	recentBody = '[{"items":[]}]'
	ap['My Likes and My Soundtrack'] = 'In Music from Amazon Music'
	-- editing and clearing a field
	ap['Captured Station 1'] = 'Road Trip Mix' agent.OnPropertyChanged('Captured Station 1')
	check(A.captured()[1].name == 'Road Trip Mix' and A.captured()[1].play == roadRow.play, 'captured: editing a field only renames it (same saved request)')
	local roadCid, boomRow = A.captured()[1].cid, A.captured()[2]
	local boomCid = boomRow.cid
	check(roadCid and boomCid and roadCid ~= boomCid and A.captured()[1].slot == 1 and boomRow.slot == 2, 'captured: each station has its own id and a fixed field number')
	ap['Captured Station 1'] = '' agent.OnPropertyChanged('Captured Station 1')
	check(#A.captured() == 1 and ap['Captured Station 1'] == '' and at['Captured Station 1'] == 1 and ap['Captured Station 2'] == 'boom 97.3' and at['Captured Station 2'] == 0, 'captured: clearing a field leaves it empty and hidden, the others keep their numbers')
	check(A.freeSlot(10) == 1, 'captured: the next capture fills the lowest empty field')
	check(A.newCid() ~= roadCid and A.newCid() ~= boomCid, 'captured: ids are never reused')
	-- Play Captured Station (programming)
	local st = agent.GetCommandParamList('Play Captured Station', 'Station')
	local pe = agent.GetCommandParamList('Play Captured Station', 'Echo')
	check(#st == 1 and st[1] == 'boom 97.3 [' .. boomCid .. ']' and pe[1] ~= 'All Echos' and #pe >= 1, 'play station: programming lists captured stations by id and one Echo or group')
	local realPI, played = A.playItem, nil
	A.playItem = function(dev, id, done) played = { dev = dev, e = id } done(200) end
	boomRow.play = { method = 'PUT', uri = '/api/entertainment/v1/player/queue', template = '{"queueId":"QB"}' }
	agent.ExecuteCommand('Play Captured Station', { Station = st[1], Echo = pe[1] })
	run(50)
	check(played and string.sub(played.e, 1, 1) == 'p' and played.dev and agent.Agent.targetItem(played.dev) == pe[1], 'play station: plays the saved request on the chosen Echo')
	check(string.find(tostring(ap['Capture Status']), 'started on', 1, true), 'play station: Capture Status says it started')
	ap['Captured Station 2'] = 'Boom' agent.OnPropertyChanged('Captured Station 2')
	played = nil
	agent.ExecuteCommand('Play Captured Station', { Station = st[1], Echo = pe[1] })
	run(50)
	check(played ~= nil, 'play station: renaming the station keeps programming working (saved by id)')
	played = nil
	agent.ExecuteCommand('Play Captured Station', { Station = 'Road Trip Mix [' .. roadCid .. ']', Echo = pe[1] })
	run(50)
	check(played == nil and string.find(tostring(ap['Capture Status']), 'no longer captured', 1, true), 'play station: a cleared station plays nothing and Capture Status says why')
	A.playItem = realPI
	-- Voice Request: typed to Alexa in words, with the type and service; a group is named
	do
		local realTC, typed = A.textCommand, {}
		A.textCommand = function(dev, text, done) typed[#typed + 1] = { dev = dev, text = text } done(200) end
		ap['Captured Station 2 Play Method'] = 'Voice Request' agent.OnPropertyChanged('Captured Station 2 Play Method')
		boomRow.kind, boomRow.title = 'STATION', 'boom 97.3'
		agent.ExecuteCommand('Play Captured Station', { Station = st[1], Echo = pe[1] })
		run(50)
		check(#typed == 1 and typed[1].text == 'play boom 97.3 station from iHeartRadio', 'voice: Play Captured Station types the words a person would say: ' .. tostring(typed[1] and typed[1].text))
		check(string.find(tostring(ap['Capture Status']), 'Voice Request "play boom 97.3 station from iHeartRadio"', 1, true), 'voice: Capture Status shows what was sent')
		local g = { group = true, name = 'Upstairs', label = 'Upstairs (group)', serial = 'G1', members = { { serial = 'M1', deviceType = 'T1' } } }
		typed = {}
		A.playCaptured(g, boomRow, function() end)
		check(typed[1] and typed[1].dev.serial == 'M1' and typed[1].text == 'play boom 97.3 station from iHeartRadio on Upstairs', 'voice: for a group, typed on one of its Echos, naming the group')
		local rr = { name = 'Road Trip Mix', title = 'Road Trip', kind = 'PLAYLIST', provider = 'AMAZON_MUSIC' }
		check(A.voicePhrase(rr) == 'shuffle Road Trip playlist from Amazon Music', 'voice: uses Amazon\'s original title, not a renamed one; shuffle on by default for a playlist')
		rr.shuffle = false
		check(A.voicePhrase(rr) == 'play Road Trip playlist from Amazon Music', 'shuffle: Off plays it in order')
		local realNp, npSent = A.npCommand, {}
		A.npCommand = function(dev, cmd, done) npSent[#npSent + 1] = cmd done(200) end
		A.playVoice({ serial = 'E5', deviceType = 'T5' }, rr, function() end)
		advance(6000)
		check(npSent[1] == 'ShuffleOff', 'shuffle: Off also turns shuffle off once it plays (it may have been left on)')
		npSent = {}
		A.playVoice({ serial = 'E5', deviceType = 'T5' }, boomRow, function() end)
		advance(6000)
		check(#npSent == 0, 'shuffle: never sent for a station')
		local unknown = { name = 'Mystery', title = 'Mystery', provider = 'AMAZON_MUSIC' }
		check(A.voicePhrase(unknown) == 'play Mystery from Amazon Music' and A.shuffleOn(unknown) == nil, 'shuffle: unknown type is treated as a station (no shuffle word)')
		A.playVoice({ serial = 'E5', deviceType = 'T5' }, unknown, function() end)
		advance(6000)
		check(#npSent == 0, 'shuffle: no shuffle command for an unknown type')
		local st2 = { name = 'Hits Radio', title = 'Hits Radio', kind = 'STATION', provider = 'AMAZON_MUSIC', shuffle = false, play = { uri = '/q', template = '{}' }, method = 'Saved Request' }
		local realPI2 = A.playItem
		A.playCaptured({ serial = 'E5', deviceType = 'T5' }, st2, function() end)
		advance(6000)
		check(#npSent == 0, 'shuffle: no shuffle command for a station played by Saved Request, even with Shuffle Off saved')
		A.npCommand = realNp
		agent.Agent.showCaptured()
		check(at['Captured Station 2 Shuffle'] == 1, 'shuffle: hidden for a station')
		-- For You row with Voice Request
		ap['My Likes and My Soundtrack'] = 'Off'
		local vtop
		A.browse('', function(_, l) vtop = l end)
		local vrow
		for _, e in ipairs(vtop) do if (e.title == 'Boom') then vrow = e end end
		typed = {}
		A.playItem({ serial = 'E9', deviceType = 'T9' }, vrow and vrow.id, function() end)
		check(vrow and string.sub(vrow.id, 1, 1) == 'v' and typed[1] and typed[1].dev.serial == 'E9', 'voice: the For You row uses Voice Request too')
		A.textCommand = realTC
	end
	agent.PersistData.capturedRows = nil
	agent.Agent.showCaptured()
	-- announcements
	for i = 1, 10 do ap['Announcement ' .. i] = '' end
	ap['Announcement Volume (Echos Without a Driver)'] = 0
	for _, c in pairs(agent.Agent.consumers) do c.annVol = nil end -- the agent's own setting (tests below set per-Echo values)
	agent.Agent.showAnnouncements()
	check(at['Announcement 1'] == 0 and at['Announcement 2'] == 1, 'announce: only the first field shows while all are empty')
	ap['Announcement 1'] = 'Dinner is ready' agent.OnPropertyChanged('Announcement 1')
	check(at['Announcement 2'] == 0 and at['Announcement 3'] == 1, 'announce: filling one shows the next field')
	local echos = agent.GetCommandParamList('Announce', 'Echo')
	local saved = agent.GetCommandParamList('Announce', 'Announcement')
	check(echos[1] == 'All Echos' and #echos > 1 and saved[1] == 'Dinner is ready' and #saved == 1, 'announce: programming lists All Echos + each Echo, and the saved announcements')
	local realAnn, sent = A.announce, nil
	local function lab(item) return (string.gsub(tostring(item), '%s*%[%w+%]$', '')) end
	A.announce = function(devs, text, done) sent = { n = #devs, text = text, first = devs[1] and devs[1].label } done(200) end
	agent.ExecuteCommand('Announce', { Announcement = 'Dinner is ready', Echo = 'All Echos' })
	local all = sent and sent.n
	check(sent and sent.text == 'Dinner is ready' and all == #echos - 1, 'announce: All Echos speaks on every Echo (not groups)')
	agent.ExecuteCommand('Announce Text', { Text = 'Hello', Echo = echos[2] })
	check(sent.text == 'Hello' and sent.n == 1 and sent.first == lab(echos[2]), 'announce: typed text on one Echo')
	agent.ExecuteCommand('ALEXA_ANNOUNCE', { TEXT = 'Water the plants', ECHO = '' })
	check(sent.text == 'Water the plants' and sent.n == all, 'announce: other drivers can send ALEXA_ANNOUNCE (no Echo = all)')
	sent = nil
	ap['Test Announcement Echo'] = 'All Echos'
	agent.ExecuteCommand('LUA_ACTION', { ACTION = 'TEST_ANNOUNCEMENT', Announcement = '2' })
	check(sent == nil and string.find(tostring(agent.Agent.announceNote), 'empty', 1, true), 'announce: an empty announcement is not sent')
	agent.Agent.echoListKey = nil agent.Agent.fillEchoList()
	check(agent.lists and agent.lists['Test Announcement Echo'] and string.find(agent.lists['Test Announcement Echo'], '^All Echos,') and ap['Test Announcement Echo'] == 'All Echos',
		'announce: Test Announcement Echo lists All Echos + each Echo')
	ap['Test Announcement Echo'] = echos[2]
	agent.ExecuteCommand('LUA_ACTION', { ACTION = 'TEST_ANNOUNCEMENT', Announcement = '1' })
	check(sent and sent.text == 'Dinner is ready' and sent.n == 1 and sent.first == lab(echos[2]), 'announce: Test Announcement says the chosen field on the Echo picked in Test Announcement Echo')
	sent = nil
	agent.ExecuteCommand('LUA_ACTION', { ACTION = 'TEST_ANNOUNCEMENT', Announcement = '1', ['Echo name (blank: Test Announcement Echo setting)'] = ' ' .. string.upper(lab(echos[3] or echos[2])) })
	check(sent and sent.n == 1 and sent.first == lab(echos[3] or echos[2]), 'announce: an Echo name typed in Test Announcement wins over the setting, any case')
	-- groups and ids
	do
		local AG = agent.Agent
		local devs0 = agent.Alexa.devices
		local e1, e2 = devs0[1], nil
		for _, d in ipairs(devs0) do if (not d.group and d ~= e1 and e2 == nil) then e2 = d end end
		local list = {}
		for _, d in ipairs(devs0) do list[#list + 1] = d end
		local m = { { serial = e1.serial, deviceType = e1.deviceType }, { serial = e2.serial, deviceType = e2.deviceType }, { serial = 'TV1', other = true } }
		list[#list + 1] = { label = 'Upstairs (group)', name = 'Upstairs', serial = 'UG1', deviceType = 'TG', group = true, members = m }
		list[#list + 1] = { label = 'C4 - Den + Bed (group)', name = 'C4 - Den + Bed', serial = 'CG1', deviceType = 'TG', group = true, members = m }
		list[#list + 1] = { label = 'Everywhere (group)', name = 'Everywhere', serial = 'AG1', deviceType = 'TG', group = true, automatic = true, members = m }
		agent.Alexa.devices = list
		local items = AG.targetItems()
		local joined = table.concat(items, '|')
		check(string.find(joined, 'Upstairs (group) [' .. AG.idOf('UG1') .. ']', 1, true) and not string.find(joined, 'C4 - ', 1, true) and not string.find(joined, 'Everywhere', 1, true),
			'targets: the user\'s own groups are listed, not ours or Amazon\'s automatic ones: ' .. joined)
		check(AG.idOf('UG1') == AG.idOf('UG1') and #AG.idOf('UG1') == 4 and AG.idOf('UG1') ~= AG.idOf('UG2') and not string.find(joined, 'UG1', 1, true), 'ids: short, stable, and not the serial')
		sent = nil
		agent.ExecuteCommand('Announce Text', { Text = 'Bed time', Echo = 'Upstairs (group) [' .. AG.idOf('UG1') .. ']' })
		check(sent and sent.n == 2, 'targets: a group speaks on its Echos as they are now (not the TV in it)')
		-- renamed in the Alexa app: the saved choice still works by id
		local saved = AG.targetItem(e1)
		local old = e1.label
		e1.label = 'Renamed Echo'
		sent = nil
		agent.ExecuteCommand('Announce Text', { Text = 'Still here', Echo = saved })
		check(sent and sent.n == 1 and sent.first == 'Renamed Echo', 'ids: programming saved before a rename still reaches the Echo')
		sent = nil
		agent.ExecuteCommand('Announce Text', { Text = 'Old way', Echo = 'Renamed echo' })
		check(sent and sent.n == 1, 'ids: a plain name (saved before ids) still works')
		ap['Test Announcement Echo'] = saved
		AG.echoListKey = nil AG.fillEchoList()
		check(ap['Test Announcement Echo'] == 'Renamed Echo [' .. AG.idOf(e1.serial) .. ']', 'ids: Test Announcement Echo follows the rename: ' .. tostring(ap['Test Announcement Echo']))
		e1.label = old
		agent.Alexa.devices = devs0
		ap['Test Announcement Echo'] = 'All Echos'
	end
	-- values from other drivers in the text
	agent.C4.GetDeviceVariables = function(_, id) if (id == 712) then return { ['1001'] = { name = 'PROBE_TEMP', value = '195.50' }, ['1002'] = { name = 'STATE', value = 'Cooking' } } end end
	agent.C4.GetProjectItems = function() return '<item><id>712</id><name>Traeger Grill</name><type>6</type></item><item><id>5</id><name>Kitchen</name></item>' end
	agent.ExecuteCommand('Announce Text', { Text = 'The brisket is at {Traeger Grill:PROBE_TEMP} degrees, {712:1002}, {Nope:X}', Echo = 'All Echos' })
	check(sent.text == 'The brisket is at 195.5 degrees, Cooking, unknown' and string.find(agent.Agent.announceNote, 'not found: Nope:X', 1, true),
		'announce: {device:variable} filled from other drivers by name or number: ' .. tostring(sent.text))
	agent.C4.GetProjectItems = function() return '<item><id>712</id><name>Backyard Grill</name><type>6</type></item><item><id>5</id><name>Kitchen</name></item>' end
	agent.ExecuteCommand('Announce Text', { Text = 'Now {Traeger Grill:PROBE_TEMP}', Echo = 'All Echos' })
	check(sent.text == 'Now 195.5', 'announce: a device renamed in Composer is still found (id remembered from the name): ' .. tostring(sent.text))
	agent.C4.GetProjectItems = function() return '<item><id>5</id><name>Kitchen</name></item>' end
	agent.ExecuteCommand('Announce Text', { Text = 'Now {Traeger Grill:PROBE_TEMP}', Echo = 'All Echos' })
	check(sent.text == 'Now unknown', 'announce: a removed device is not used')
	agent.C4.GetProjectItems = function() return '<item><id>712</id><name>Traeger Grill</name><type>6</type></item><item><id>5</id><name>Kitchen</name></item>' end
	-- announcement volume: quiet idle Echos turned up, then back
	do
		local devsAll = {}
		for _, d in ipairs(agent.Alexa.devices or {}) do if (not d.group and d.serial) then devsAll[#devsAll + 1] = d end end
		local dA, dB, dC = devsAll[1], devsAll[2], devsAll[3]
		local vols = { [dA.serial] = { volume = 20 }, [dB.serial] = { volume = 70 } }
		if (dC) then vols[dC.serial] = { volume = 10 } end
		local realRV, realRD, realSend, realGet2 = A.readVolumes, A.readDnd, A.send, A.get
		local sets = {}
		A.readVolumes = function(cb) cb(vols) end
		A.readDnd = function(cb) cb({}) end
		A.send = function(dev, kind, value, pref, done) sets[#sets + 1] = dev.serial .. '=' .. value vols[dev.serial] = { volume = value } done(200) end
		A.get = function(path, cb)
			if (string.find(path, '^/api/np/list%-media%-sessions') and dC) then cb(200, '{"mediaSessionList":[{"endpointList":[{"id":{"deviceSerialNumber":"' .. dC.serial .. '"}}],"nowPlayingData":{"playerState":"PLAYING"}}]}')
			else cb(200, '{"mediaSessionList":[]}') end
		end
		ap['Announcement Volume (Echos Without a Driver)'] = 50 ap['Use Announcement Volume (Echos Without a Driver)'] = 'On'
		agent.Agent.annVol = {}
		agent.ExecuteCommand('Announce Text', { Text = 'Hello there', Echo = 'All Echos' })
		check(sets[1] == dA.serial .. '=50' and #sets == 1, 'announce volume: only a quiet Echo not playing music is turned up (not louder ones, not one playing): ' .. table.concat(sets, ','))
		check(agent.Agent.annVol[dA.serial] and agent.Agent.annVol[dA.serial].orig == 20 and agent.PersistData.annRestore[dA.serial].orig == 20, 'announce volume: old volume kept, also across a restart')
		-- per Echo: the Echo's own driver setting wins over the agent's
		agent.Agent.consumers[998] = { label = dA.label, annVol = 35 }
		sets = {} agent.Agent.annVol = {}
		vols[dA.serial] = { volume = 20 }
		agent.ExecuteCommand('Announce Text', { Text = 'Per echo', Echo = dA.label })
		check(sets[1] == dA.serial .. '=35', 'announce volume: each Echo Device or Echo Show sets its own level: ' .. table.concat(sets, ','))
		-- sessions can't be read: nobody is turned up (it might be playing music)
		local realGet3 = A.get
		A.get = function(path, cb) cb(400, '') end
		advance(20000)
		sets = {} agent.Agent.annVol = {}
		vols[dA.serial] = { volume = 20 }
		agent.ExecuteCommand('Announce Text', { Text = 'Unknown', Echo = dA.label })
		check(#sets == 0, 'announce volume: when playback can\'t be read, the volume is left alone')
		A.get = realGet3
		-- Use Announcement Volume Off (sent as 0): the volume is left alone
		agent.Agent.consumers[998].annVol = 0
		advance(20000)
		sets = {} agent.Agent.annVol = {}
		vols[dA.serial] = { volume = 20 }
		agent.ExecuteCommand('Announce Text', { Text = 'Leave it', Echo = dA.label })
		check(#sets == 0, 'announce volume: Use Announcement Volume Off leaves the Echo\'s volume alone: ' .. table.concat(sets, ','))
		ap['Use Announcement Volume (Echos Without a Driver)'] = 'Off'
		check(agent.Agent.announceLevel() == 0, 'announce volume: the agent\'s Use setting Off turns it off for Echos without a driver')
		ap['Use Announcement Volume (Echos Without a Driver)'] = 'On'
		agent.Agent.consumers[998] = nil
		advance(20000)
		sets = {} agent.Agent.annVol = {}
		vols[dA.serial] = { volume = 20 }
		agent.ExecuteCommand('Announce Text', { Text = 'Hello there', Echo = 'All Echos' })
		-- a second announcement before the first is over keeps the first saved volume
		agent.ExecuteCommand('Announce Text', { Text = 'Again', Echo = 'All Echos' })
		check(agent.Agent.annVol[dA.serial].orig == 20, 'announce volume: a second announcement keeps the original volume')
		advance(20000)
		check(sets[#sets] == dA.serial .. '=20' and agent.Agent.annVol[dA.serial] == nil and next(agent.PersistData.annRestore) == nil, 'announce volume: put back when it is over: ' .. table.concat(sets, ','))
		-- changed meanwhile: left alone
		sets = {}
		agent.ExecuteCommand('Announce Text', { Text = 'Hi', Echo = 'All Echos' })
		vols[dA.serial] = { volume = 35 }
		advance(20000)
		check(#sets == 1 and string.find(agent.Agent.annRestoreNote, 'changed meanwhile', 1, true), 'announce volume: not put back when someone changed it meanwhile')
		-- restart with a saved volume
		sets = {}
		vols[dA.serial] = { volume = 50 }
		agent.Agent.annVol = {}
		agent.PersistData.annRestore = { [dA.serial] = { orig = 15, level = 50, raised = true, deviceType = dA.deviceType } }
		agent.Agent.resumeRestore()
		advance(25000)
		check(sets[1] == dA.serial .. '=15', 'announce volume: a restart in between still puts the volume back')
		-- DND Bypass: Do Not Disturb off before, back on after; drivers keep seeing it on
		sets = {}
		agent.Agent.annVol = {}
		vols[dA.serial] = { volume = 60 }
		local dnd = { [dA.serial] = true }
		A.readDnd = function(cb) local c = {} for k, v in pairs(dnd) do c[k] = v end cb(c) end
		local realSend2 = A.send
		A.send = function(dev, kind, value, pref, done) sets[#sets + 1] = dev.serial .. ':' .. kind .. '=' .. tostring(value) if (kind == 'dnd') then dnd[dev.serial] = value end done(200) end
		local function setBypass(on) for _, c in pairs(agent.Agent.consumers) do c.dndBypass = false end
			for _, c in pairs(agent.Agent.consumers) do if (c.label == dA.label) then c.dndBypass = on end end end
		local hasConsumer = false
		for _, c in pairs(agent.Agent.consumers) do if (c.label == dA.label) then hasConsumer = true end end
		if (not hasConsumer) then agent.Agent.consumers[999] = { label = dA.label } end
		setBypass(false)
		agent.ExecuteCommand('Announce Text', { Text = 'Quiet', Echo = dA.label })
		check(#sets == 0, 'DND Bypass Off: an Echo on Do Not Disturb is left alone')
		setBypass(true)
		agent.ExecuteCommand('Announce Text', { Text = 'Loud', Echo = dA.label })
		check(sets[1] == dA.serial .. ':dnd=false' and string.find(agent.Agent.announceNote, 'checked', 1, true), 'DND Bypass: Do Not Disturb turned off and checked before the announcement: ' .. table.concat(sets, ','))
		check(agent.PersistData.annRestore[dA.serial].dnd == true, 'DND Bypass: kept across a restart')
		advance(20000)
		check(sets[#sets] == dA.serial .. ':dnd=true' and dnd[dA.serial] == true, 'DND Bypass: Do Not Disturb back on afterwards: ' .. table.concat(sets, ','))
		setBypass(false) agent.Agent.consumers[999] = nil
		A.send = realSend2
		ap['Announcement Volume (Echos Without a Driver)'] = 0
		A.readVolumes, A.readDnd, A.send, A.get = realRV, realRD, realSend, realGet2
	end
	A.announce = realAnn
	ap['Announcement 1'] = ''
	agent.AlexaApi.get = realGet

	-- device: Browse and SelectItem from the Navigator
	local w = roomWorld()
	start(w) advance(100)
	w.AlexaLink.linked = function() return true end
	local browsed, played = {}, {}
	w.AlexaLink.browse = function(id, done)
		browsed[#browsed + 1] = id
		if (id == '') then done(200, { { id = 'c1', kind = 'folder', title = 'Recently Played' }, { id = 'c2', kind = 'folder', title = 'Radio' } })
		else done(200, { { id = 'p5', kind = 'play', title = 'Song & Co', subtitle = 'Amazon Music', image = 'https://m' } }) end
	end
	w.AlexaLink.playItem = function(id, done) played[#played + 1] = id done(200) end
	local function dataFor(seq)
		for i = #w.notes, 1, -1 do
			local n = w.notes[i]
			if (n.cmd == 'DATA_RECEIVED' and n.params.SEQ == seq) then return n.params.DATA end
		end
	end
	w.ReceivedFromProxy(5001, 'Browse', { NAVID = 'n', SEQ = '10', ARGS = '<args><arg name="screenId">BrowseScreen</arg><arg name="tabId">ForYou</arg></args>' })
	local d = dataFor('10')
	check(d and string.find(d, '<List><item>', 1, true) == 1 and string.find(d, '<title>Recently Played</title>', 1, true) and string.find(d, '<isLink>true</isLink>', 1, true), 'browse: tab lists the sections: ' .. tostring(d))
	w.ReceivedFromProxy(5001, 'SelectItem', { NAVID = 'n', SEQ = '11', ARGS = '<args><arg name="id">c1</arg><arg name="itemType">folder</arg></args>' })
	check(dataFor('11') == '<NextScreen>BrowseScreen</NextScreen>', 'browse: a folder opens the next list')
	w.ReceivedFromProxy(5001, 'Browse', { NAVID = 'n', SEQ = '12', ARGS = '<args><arg name="id">c1</arg><arg name="itemType">folder</arg><arg name="screenDepth">1</arg></args>' })
	d = dataFor('12')
	check(browsed[#browsed] == 'c1' and d and string.find(d, '<title>Song &amp; Co</title>', 1, true) and string.find(d, 'https://m', 1, true), 'browse: folder items, text escaped')
	w.ReceivedFromProxy(5001, 'SelectItem', { NAVID = 'n', SEQ = '13', ARGS = '<args><arg name="id">p5</arg><arg name="itemType">play</arg></args>' })
	check(played[1] == 'p5' and dataFor('13') == '<NextScreen>#nowplaying</NextScreen>', 'browse: selecting an item starts it on the Echo and shows Now Playing')
	w.AlexaLink.playItem = function(id, done) done(500) end
	w.ReceivedFromProxy(5001, 'SelectItem', { NAVID = 'n', SEQ = '14', ARGS = '<args><arg name="id">p5</arg><arg name="itemType">play</arg></args>' })
	local errNote
	for i = #w.notes, 1, -1 do local n = w.notes[i] if (n.cmd == 'DATA_RECEIVED' and n.params.SEQ == '14') then errNote = n.params break end end
	check(errNote and errNote.DATA == '' and errNote.ERROR and string.find(errNote.ERROR, '500', 1, true), 'browse: a failed start stays on the list with the reason')
	w.AlexaLink.playItem = function(id, done) played[#played + 1] = id done(200) end
	check(w.EchoPlayback.safeUrl('https://i.x.com/v3/url/aGR0?ops=fit(256,256)') == 'https://i.x.com/v3/url/aGR0?ops=fit%28256%2C256%29', 'art: commas and brackets percent-encoded')
	local radio = agent.AlexaApi.npPick(agent.AlexaJsonDecode('{"mediaSessionList":[{"endpointList":[{"id":{"deviceSerialNumber":"SER1","deviceType":"T1"}}],"nowPlayingData":{"playerState":"PLAYING","infoText":{"title":"Station 1","subText1":null},"mainArt":{"fullUrl":"https://f","largeUrl":"https://l"},"provider":{"providerName":"iHeartRadio"}}}]}'), { serial = 'SER1' })
	check(radio.title == 'Station 1' and radio.artist == 'iHeartRadio' and radio.art == 'https://l', 'radio: station name, service as artist, 256 px art')

	-- cover art for Now Playing goes Base64 encoded (the form the Album Art Test found)
	do
		local realB64 = w.C4.Base64Encode
		function w.C4:Base64Encode(x) return 'B64(' .. x .. ')' end
		check(w.EchoPlayback.artUrl('https://i.x.com/a b.jpg') == 'B64(https://i.x.com/a%20b.jpg)' and w.EchoPlayback.artUrl('') == '', 'art: Now Playing address Base64 encoded, empty stays empty')
		w.EchoPlayback.np = nil
		w.AlexaLink.npRead = function(done) done({ CODE = '200', STATE = 'PLAYING', TITLE = 'Song', ARTIST = 'A', ART = 'https://c/1.jpg' }) end
		w.EchoPlayback.read()
		local m = lastNote(w, 'UPDATE_MEDIA_INFO', 5001)
		check(m and m.IMAGEURL == 'B64(https://c/1.jpg)', 'art: UPDATE_MEDIA_INFO carries the Base64 form: ' .. tostring(m and m.IMAGEURL))
		w.C4.Base64Encode = realB64
	end

	-- now playing pushed by the agent's shared check
	do
		local reads = 0
		w.AlexaLink.npRead = function(done) reads = reads + 1 done({ CODE = '200', STATE = '' }) end
		w.EchoPlayback.pushAt = nil
		w.EchoPlayback.np = { state = '' }
		local realLabel = w.AlexaLink.cfg.label
		w.AlexaLink.cfg.label = function() return 'Echo One' end
		local label = 'Echo One'
		w.AlexaLink.handle('ALEXA_NP', { PUSH = 'Yes', LABEL = label, CODE = '200', STATE = 'PLAYING', TITLE = 'Pushed song', ARTIST = 'B', ART = '' })
		check(w.EchoPlayback.np.title == 'Pushed song' and w.EchoPlayback.pushActive(), 'push: agent\'s now playing applied')
		check(w.EchoPlayback.nextDelay() == 60000, 'push: own reads slow to once a minute while pushes arrive')
		w.AlexaLink.handle('ALEXA_NP', { PUSH = 'Yes', LABEL = 'some other Echo', CODE = '200', STATE = 'PLAYING', TITLE = 'Not mine' })
		check(w.EchoPlayback.np.title == 'Pushed song', 'push: another Echo\'s push ignored')
		w.EchoPlayback.pushAt = os.time() - 100
		check(not w.EchoPlayback.pushActive(), 'push: old pushes stop counting, own reads resume')
		w.EchoPlayback.pushAt = nil
		w.AlexaLink.cfg.label = realLabel
	end

	-- agent: one shared request, pushed to every Echo Device that asked
	do
		local A = agent
		local label
		for l in pairs(A.Agent.devs) do label = l break end
		local dev = A.Agent.devs[label]
		local realSess, realWith, realSend = A.AlexaApi.sessionsAll, A.AlexaWithSession, A.C4.SendToDevice
		local asked, sent = 0, {}
		A.AlexaWithSession = function(cb) cb(true) end
		A.AlexaApi.sessionsAll = function(d, cb)
			asked = asked + 1
			cb(A.AlexaJsonDecode('{"mediaSessionList":[{"endpointList":[{"id":{"deviceSerialNumber":"' .. dev.serial .. '","deviceType":"' .. dev.deviceType .. '"}}],"nowPlayingData":{"playerState":"PLAYING","infoText":{"title":"T1","subText1":"Art1"},"mainArt":{"largeUrl":"https://l"}}}]}'), 200)
		end
		function A.C4:SendToDevice(target, cmd, params) if (cmd == 'ALEXA_NP') then sent[#sent + 1] = { target = target, p = params } end end
		local saved = A.Agent.consumers
		A.Agent.consumers = { [901] = { label = label, np = true }, [902] = { label = label, np = true }, [903] = { label = label, np = false } }
		local realTok, realSigning = A.AlexaRefreshToken, A.AlexaSigningIn
		A.AlexaRefreshToken = function() return 'tok' end
		A.AlexaSigningIn = function() return false end
		if (A.Agent.np.timer) then A.Agent.np.timer:Cancel() A.Agent.np.timer = nil end
		A.Agent.np.fails = 0
		A.AgentNpSchedule()
		advance(8000)
		check(asked == 1 and #sent == 2 and sent[1].p.PUSH == 'Yes' and sent[1].p.TITLE == 'T1' and sent[1].p.CODE == '200', 'agent: one request every 8 s, pushed to the 2 Echo Devices that asked: ' .. asked .. '/' .. #sent)
		A.AlexaApi.sessionsAll = function(d, cb) asked = asked + 1 cb(nil, 429, 30000) end
		advance(8000)
		local n = asked
		advance(29000)
		check(asked == n, 'agent: waits when Amazon asks it to')
		A.Agent.consumers = {}
		advance(130000)
		A.Agent.consumers = saved
		A.Agent.np.fails = 0
		if (A.Agent.np.timer) then A.Agent.np.timer:Cancel() A.Agent.np.timer = nil end
		A.AlexaApi.sessionsAll, A.AlexaWithSession, A.C4.SendToDevice = realSess, realWith, realSend
		A.AlexaRefreshToken, A.AlexaSigningIn = realTok, realSigning
	end

	-- room on volume and night mode
	do
		local P = w.EchoPlayback
		check(P.parseTime('22:00') == 1320 and P.parseTime('7:05') == 425 and P.parseTime('10:30 PM') == 1350 and P.parseTime('12:15 am') == 15 and P.parseTime('25:00') == nil and P.parseTime('x') == nil, 'night: times read as 24 h or AM/PM')
		local props = w.Properties
		props['Night Mode'], props['Night Mode Start'], props['Night Mode End'] = 'On', '22:00', '07:00'
		props['Night Volume'], props['Room On Volume'], props['Set Volume When Room Turns On'] = '12', '35', 'Off'
		check(P.isNight(23 * 60) and P.isNight(3 * 60) and not P.isNight(7 * 60) and not P.isNight(12 * 60), 'night: window across midnight')
		props['Night Mode Start'], props['Night Mode End'] = '13:00', '15:00'
		check(P.isNight(14 * 60) and not P.isNight(16 * 60), 'night: window inside one day')
		check(P.onVolume(14 * 60) == 12 and P.onVolume(16 * 60) == nil, 'volume: night volume at night, otherwise left alone when the day volume is Off')
		props['Set Volume When Room Turns On'] = 'On'
		check(P.onVolume(16 * 60) == 35, 'volume: day volume when On')
		props['Night Mode'] = 'Off'
		check(P.onVolume(14 * 60) == 35, 'volume: Night Mode Off uses the day volume')
		-- order: volume set before Play; not when the Echo turned the room on
		local order = {}
		local realSet, realRead, realCmd = P.cfg.setVolume, w.AlexaLink.npRead, w.AlexaLink.npCommand
		P.cfg.setVolume = function(l, done) order[#order + 1] = 'vol' .. l done(true) end
		w.AlexaLink.npRead = function(done) done({ CODE = '200', STATE = 'PAUSED', TITLE = 'Song' }) end
		w.AlexaLink.npCommand = function(cmd, done) order[#order + 1] = cmd done(200) end
		props['When Room Turns On'] = 'Resume Music'
		P.followedAt = nil
		P.roomOn(70)
		advance(100)
		check(order[1] == 'vol35' and order[2] == 'Play', 'volume: set before the music resumes: ' .. table.concat(order, ','))
		order = {}
		P.followedAt = os.time()
		P.roomOn(70)
		advance(100)
		check(#order == 0, 'volume: left alone when music started on the Echo turned the room on')
		P.followedAt = nil
		props['Set Volume When Room Turns On'] = 'Off'
		P.cfg.setVolume, w.AlexaLink.npRead, w.AlexaLink.npCommand = realSet, realRead, realCmd
		if (P.rooms) then P.rooms[70] = nil end
		-- night mode actions and variable
		w.ExecuteCommand('NIGHT_MODE_TOGGLE', {})
		check(props['Night Mode'] == 'On' and w.vars['NIGHT_MODE'] == '1', 'night: toggle action turns it on and sets NIGHT_MODE')
		w.ExecuteCommand('NIGHT_MODE_OFF', {})
		check(props['Night Mode'] == 'Off' and w.vars['NIGHT_MODE'] == '0', 'night: off action')
		w.ExecuteCommand('Night Mode', { State = 'On' })
		local on1 = props['Night Mode']
		w.ExecuteCommand('Night Mode', { State = 'Toggle' })
		check(on1 == 'On' and props['Night Mode'] == 'Off', 'night: programming command On and Toggle')
		-- settings that only matter when another setting turns them on are hidden
		local a = w.attribs
		check(a['Night Volume'] == 1 and a['Night Mode Start'] == 1 and a['Night Mode End'] == 1, 'hidden: night settings hidden when Night Mode turns Off')
		w.ExecuteCommand('NIGHT_MODE_ON', {})
		check(a['Night Volume'] == 0 and a['Night Mode Start'] == 0 and a['Night Mode End'] == 0, 'hidden: night settings shown when Night Mode turns On')
		props['Night Mode'] = 'Off' w.OnPropertyChanged('Night Mode')
		check(a['Night Volume'] == 1, 'hidden: night settings hidden again from the property')
		props['Set Volume When Room Turns On'] = 'On' w.OnPropertyChanged('Set Volume When Room Turns On')
		check(a['Room On Volume'] == 0, 'hidden: Room On Volume shown when Set Volume When Room Turns On is On')
		props['Set Volume When Room Turns On'] = 'Off' w.OnPropertyChanged('Set Volume When Room Turns On')
		check(a['Room On Volume'] == 1, 'hidden: Room On Volume hidden when it is Off')
		local mode = props['Control Mode']
		props['Control Mode'] = 'Volume Only' w.OnPropertyChanged('Control Mode')
		check(a['Room Follows Echo'] == 1 and a['When Room Turns Off'] == 1 and a['When Room Turns On'] == 1 and a['Turn Room Off After Pause (minutes)'] == 1,
			'hidden: room playback settings hidden on Volume Only')
		props['Control Mode'] = 'Volume and Playback' w.OnPropertyChanged('Control Mode')
		check(a['Room Follows Echo'] == 0 and a['When Room Turns Off'] == 0 and a['When Room Turns On'] == 0 and a['Turn Room Off After Pause (minutes)'] == 0,
			'hidden: room playback settings shown on Volume and Playback')
		props['Control Mode'] = mode w.OnPropertyChanged('Control Mode')
		props['Automatic Updates'] = 'On' w.OnPropertyChanged('Automatic Updates')
		check(a['Stable Days'] == 0, 'hidden: Stable Days shown when Automatic Updates is On')
		props['Automatic Updates'] = 'Off' w.OnPropertyChanged('Automatic Updates')
		check(a['Stable Days'] == 1, 'hidden: Stable Days hidden when Automatic Updates is Off')
	end

	-- For You: first row is Now Playing when Resume Music is set
	do
		w.Properties['When Room Turns On'] = 'Resume Music'
		w.EchoPlayback.np = { state = 'PAUSED', title = 'Last Song', artist = 'Band', art = 'https://c/2.jpg' }
		w.ReceivedFromProxy(5001, 'Browse', { NAVID = 'n', SEQ = '30', ARGS = '<args><arg name="screenId">BrowseScreen</arg><arg name="tabId">ForYou</arg></args>' })
		local d = dataFor('30')
		check(d and string.find(d, '<List><item><id>nowplaying</id><itemType>nowplaying</itemType><title>Now Playing: Last Song</title>', 1, true) == 1 and string.find(d, 'https://c/2.jpg', 1, true), 'now playing row: first in For You with the last music: ' .. tostring(d))
		local before = #played
		w.ReceivedFromProxy(5001, 'SelectItem', { NAVID = 'n', SEQ = '31', ARGS = '<args><arg name="id">nowplaying</arg><arg name="itemType">nowplaying</arg></args>' })
		check(dataFor('31') == '<NextScreen>#nowplaying</NextScreen>' and #played == before, 'now playing row: opens Now Playing without starting anything')
		w.Properties['When Room Turns On'] = 'Do Nothing'
		w.ReceivedFromProxy(5001, 'Browse', { NAVID = 'n', SEQ = '32', ARGS = '<args><arg name="screenId">BrowseScreen</arg><arg name="tabId">ForYou</arg></args>' })
		check(not string.find(dataFor('32') or '', 'nowplaying', 1, true), 'now playing row: not shown when Resume Music is off')
		w.Properties['When Room Turns On'] = 'Resume Music'
	end

	-- shuffle, repeat, thumbs and the album line
	do
		local P = w.EchoPlayback
		check(P.artistLine({ artist = 'A', album = 'B' }) == 'A - B' and P.artistLine({ artist = 'Station', album = '' }) == 'Station' and P.artistLine({ artist = 'X', album = 'X' }) == 'X', 'album: artist - album, artist alone without an album')
		P.modes = nil
		w.AlexaLink.npRead = function(done) done({ CODE = '200', STATE = 'PLAYING', TITLE = 'T', ARTIST = 'A', ALBUM = 'B', SHUFFLE = 'ENABLED', REPEAT = 'ENABLED', THUMBS_UP = 'ENABLED', THUMBS_DOWN = 'ENABLED' }) end
		w.EchoPlayback.read()
		local q = lastNote(w, 'SEND_EVENT', 5001)
		local t = P.nowPlayingTags()
		check(string.find(t, '<can_shuffle>true</can_shuffle><shufflemode>false</shufflemode>', 1, true) and string.find(t, '<can_thumbs>true</can_thumbs>', 1, true), 'modes: offered and off: ' .. t)
		local sent = {}
		w.AlexaLink.npCommand = function(cmd, done) sent[#sent + 1] = cmd done(200) end
		w.ReceivedFromProxy(5001, 'ToggleShuffle', {})
		check(P.dashboardItems() == 'ThumbDown Pause ThumbUp', 'modes: transport bar: thumbs down, play/pause, thumbs up (shuffle and repeat in the Queue menu): ' .. tostring(P.dashboardItems()))
		check(sent[1] == 'ShuffleOn' and P.np.shuffleOn == true and string.find(P.nowPlayingTags(), '<shufflemode>true</shufflemode>', 1, true), 'modes: shuffle on, icon follows')
		w.EchoPlayback.read() -- Amazon still says ENABLED: keep what the driver set
		w.ReceivedFromProxy(5001, 'ToggleShuffle', {})
		check(sent[2] == 'ShuffleOff', 'modes: second press turns shuffle off')
		w.ReceivedFromProxy(5001, 'ToggleRepeat', {})
		w.ReceivedFromProxy(5001, 'ThumbUp', {})
		check(sent[3] == 'RepeatOn' and sent[4] == 'ThumbsUp' and P.np.thumbUp, 'modes: repeat and thumbs up')
		w.AlexaLink.npRead = function(done) done({ CODE = '200', STATE = 'PLAYING', TITLE = 'Next song', ARTIST = 'A', SHUFFLE = 'SELECTED', REPEAT = 'ENABLED', THUMBS_UP = 'HIDDEN', THUMBS_DOWN = 'HIDDEN' }) end
		w.EchoPlayback.read()
		check(P.np.shuffleOn and not P.np.thumbUp and not P.np.can_thumbs, 'modes: Amazon\'s SELECTED read; thumbs cleared for a new track and hidden when not offered')
		w.AlexaLink.npRead = function(done) done({ CODE = '200', STATE = 'PLAYING', TITLE = 'Radio', ARTIST = 'R', SHUFFLE = 'HIDDEN', REPEAT = 'DISABLED' }) end
		w.EchoPlayback.read()
		check(string.find(P.nowPlayingTags(), '<can_shuffle>false</can_shuffle>', 1, true) and string.find(P.nowPlayingTags(), '<can_repeat>false</can_repeat>', 1, true), 'modes: hidden for a source that does not offer them')
		-- a press shows at once and stays while Amazon still reports the old value
		P.modes = nil
		w.AlexaLink.npRead = function(done) done({ CODE = '200', STATE = 'PLAYING', TITLE = 'Song B', ARTIST = 'A', SHUFFLE = 'ENABLED', REPEAT = 'ENABLED', THUMBS_UP = 'ENABLED', THUMBS_DOWN = 'ENABLED' }) end
		w.EchoPlayback.read()
		local later
		w.AlexaLink.npCommand = function(cmd, done) later = done end
		w.ReceivedFromProxy(5001, 'ThumbUp', {})
		check(P.np.thumbUp and string.find(P.dashboardItems(), 'ThumbUpOn', 1, true), 'modes: thumbs up blue as soon as it is pressed')
		later(200)
		w.EchoPlayback.read()
		check(P.np.thumbUp and string.find(P.dashboardItems(), 'ThumbUpOn', 1, true), 'modes: stays blue while Amazon still says ENABLED')
		w.ReceivedFromProxy(5001, 'ThumbDown', {})
		later(400)
		check(P.np.thumbUp and not P.np.thumbDown, 'modes: refused press goes back to what was shown')
		w.ReceivedFromProxy(5001, 'ToggleRepeat', {})
		later(nil)
		check(P.np.repeatOn, 'modes: no answer (timeout) keeps the press')
		w.AlexaLink.npRead = function(done) done({ CODE = '200', STATE = 'PLAYING', TITLE = 'Song B', ARTIST = 'A', SHUFFLE = 'ENABLED', REPEAT = 'ENABLED', THUMBS_UP = 'SELECTED', THUMBS_DOWN = 'ENABLED' }) end
		w.ReceivedFromProxy(5001, 'ThumbDown', {})
		later(200)
		w.EchoPlayback.read()
		check(P.np.thumbDown and not P.np.thumbUp, 'modes: thumbs down shown even while Amazon still reports the old thumbs up')
		local sent
		w.AlexaLink.npCommand = function(cmd, done) sent = cmd later = done end
		w.ReceivedFromProxy(5001, 'ThumbDown', {})
		check(sent == nil and P.np.thumbDown, 'modes: a second press on a blue thumb sends nothing and leaves it blue')
		P.modes.hold = nil
		P.SWAP_REDRAW = true
		check(P.swappedCustom('ThumbDown SkipRev Pause SkipFwd ThumbUp', 'ThumbDown SkipRev Pause SkipFwd ThumbUpOn') == 'ThumbDown SkipRev Pause SkipFwd Play'
			and P.swappedCustom('SkipRev Play SkipFwd', 'SkipRev Pause SkipFwd') == nil, 'bar: a swapped thumb is first replaced in place by a standard button, then shown')
		-- agent request bodies
		local dev = { serial = 'S', deviceType = 'T', npMediaId = 'm:1' }
		local p1, b1 = agent.AlexaApi.npBody('ShuffleOn', dev, dev)
		local p2, b2 = agent.AlexaApi.npBody('RepeatOff', dev, dev)
		local p3, b3 = agent.AlexaApi.npBody('ThumbsDown', dev, dev)
		check(p1 == '/api/np/command' and b1 == '{"type":"ShuffleCommand","shuffle":true}' and b2 == '{"type":"RepeatCommand","repeat":false}'
			and p3 == '/api/media/thumbs-down' and string.find(b3, '"referenceId":"m:1"', 1, true), 'agent: shuffle, repeat and thumbs requests')
		local np = agent.AlexaApi.npPick(agent.AlexaJsonDecode('{"mediaSessionList":[{"endpointList":[{"id":{"deviceSerialNumber":"SER1","deviceType":"T1"}}],"nowPlayingData":{"playerState":"PLAYING","mediaId":"q:3","infoText":{"title":"x"},"transport":{"shuffle":"ENABLED","repeat":"SELECTED","thumbsUp":"ENABLED","thumbsDown":"ENABLED"}}}]}'), { serial = 'SER1' })
		check(np.shuffle == 'ENABLED' and np['repeat'] == 'SELECTED' and np.mediaId == 'q:3', 'agent: transport modes and media id read')
		P.followedAt, P.np, P.modes, P.stoppedAt = nil, nil, nil, nil
	end

	-- play/pause state held while the speaker group catches up
	do
		local P = w.EchoPlayback
		w.AlexaLink.npRead = function(done) done({ CODE = '200', STATE = 'PAUSED', TITLE = 'T', ARTIST = 'A' }) end
		w.EchoPlayback.read()
		w.AlexaLink.npCommand = function(cmd, done) done(200) end
		P.command('Play')
		w.EchoPlayback.read() -- Amazon still says PAUSED a moment later
		check(P.np.state == 'PLAYING' and string.find(P.dashboardItems(), 'Pause', 1, true), 'state hold: Play stays shown as playing while the group catches up')
		P.stateHold.untilT = os.time() - 1
		w.EchoPlayback.read()
		check(P.np.state == 'PAUSED' and P.stateHold == nil, 'state hold: Amazon\'s state wins after the hold')
		P.followedAt, P.np, P.modes, P.stoppedAt, P.stateHold = nil, nil, nil, nil, nil
	end

	-- default pictures and empty sections
	do
		local P = w.EchoPlayback
		check(string.find(P.defaultIcon({ kind = 'folder', title = 'Popular Radio Stations Near You' }), 'browse/radio.png', 1, true)
			and string.find(P.defaultIcon({ kind = 'folder', title = 'Your Audible Library' }), 'browse/audible.png', 1, true)
			and string.find(P.defaultIcon({ kind = 'folder', title = 'Music from Spotify' }), 'browse/spotify.png', 1, true)
			and string.find(P.defaultIcon({ kind = 'folder', title = 'Stations from iHeartRadio' }), 'browse/iheartradio.png', 1, true)
			and string.find(P.defaultIcon({ kind = 'folder', title = 'Recently Played' }), 'browse/recent.png', 1, true)
			and string.find(P.defaultIcon({ kind = 'folder', title = 'Music from Newservice' }), 'browse/service.png', 1, true)
			and string.find(P.defaultIcon({ kind = 'play', title = 'Station', subtitle = 'TuneIn' }), 'browse/tunein.png', 1, true)
			and string.find(P.defaultIcon({ kind = 'folder', title = 'Something New' }), 'browse/list.png', 1, true)
			and string.find(P.defaultIcon({ kind = 'play', title = 'A Song' }), 'browse/music.png', 1, true)
			and string.find(P.defaultIcon({ kind = 'nowplaying' }), 'browse/nowplaying.png', 1, true), 'icons: radio, book, music, list and now playing defaults')
		local x = table.concat(P.browseXml({ { id = 'c9', kind = 'folder', title = 'Your Audible Library' } }))
		check(string.find(x, 'icons/browse/audible.png', 1, true) ~= nil, 'icons: a row with no cover gets the default picture')
		w.EchoPlayback.np = nil
		check(string.find(P.nowPlayingRow(), 'icons/browse/nowplaying.png', 1, true) ~= nil, 'icons: Now Playing row without a cover')
		local realGet2 = agent.AlexaApi.get
		agent.Alexa.browseArt = {}
		agent.AlexaApi.get = function(path, cb)
			if (path == '/api/entertainment/v1/screen') then
				cb(200, '{"sections":[{"id":"A","title":"Has items","mediaCollection":{"contentToken":"TA"}},{"id":"S","title":"Music from Spotify","mediaCollection":{"contentToken":"TS"}},{"id":"F","title":"Failed","mediaCollection":{"contentToken":"TF"}}]}')
			elseif (string.find(path, 'TA', 1, true)) then cb(200, '[{"items":[{"title":"x","images":[]}]}]')
			elseif (string.find(path, 'TS', 1, true)) then cb(200, '[{"contentToken":"TS","items":[],"placeholder":{"primary":"p"}}]')
			else cb(500, '') end
		end
		local secs2
		agent.AlexaApi.browse('', function(code, list) secs2 = list end)
		check(secs2 and #secs2 == 2 and secs2[1].title == 'Has items' and secs2[2].title == 'Failed', 'browse: empty sections left out, unanswered ones kept')
		agent.AlexaApi.get = realGet2
	end

	-- room behaviour
	local roomSel = 0
	local sentRoom = {}
	function w.C4:GetDeviceVariable(dev, var) if (dev == 70 and var == 1000) then return tostring(roomSel) end end
	function w.C4:SendToDevice(target, cmd, params) sentRoom[#sentRoom + 1] = { target = target, cmd = cmd, params = params } end
	w.EchoPlayback.watchedRoom = nil
	w.EchoPlayback.roomWatch()
	check(w.EchoPlayback.watchedRoom == 70, 'room: watches the driver\'s room')
	local cmds = {}
	local state = 'PAUSED'
	w.AlexaLink.npRead = function(done) done({ CODE = '200', STATE = state, TITLE = 'Song', NEXT = 'True', PREVIOUS = 'True', PLAYPAUSE = 'True' }) end
	local playCode = 200
	w.AlexaLink.npCommand = function(cmd, done) cmds[#cmds + 1] = cmd done(cmd == 'Play' and playCode or 200) end
	-- room turned on with the Echo: resume
	roomSel = 41
	w.OnWatchedVariableChanged(70, 1000, '41')
	advance(100)
	check(cmds[#cmds] == 'Play', 'room: turned on with the Echo -> Play')
	-- room turned off while playing: pause (group) and Stop (home)
	state = 'PLAYING'
	w.EchoPlayback.read()
	cmds = {}
	roomSel = 0
	w.OnWatchedVariableChanged(70, 1000, '0')
	advance(100)
	check(cmds[1] == 'Pause' and cmds[2] == 'Stop', 'room: turned off -> pause and send the Echo home: ' .. table.concat(cmds, ','))
	-- just stopped: Amazon still says playing; the room is not turned back on
	sentRoom = {}
	state = 'PAUSED' w.EchoPlayback.read()
	state = 'PLAYING' w.EchoPlayback.read()
	check(#sentRoom == 0, 'room: no loop right after a stop')
	-- later, music started by voice: room turns on with the Echo
	advance(31000)
	sentRoom = {}
	state = 'PAUSED' w.EchoPlayback.read()
	state = 'PLAYING' w.EchoPlayback.read()
	local s1 = sentRoom[1]
	check(s1 and s1.target == 70 and s1.cmd == 'SELECT_AUDIO_DEVICE' and tostring(s1.params.deviceid) == '41', 'room: Echo starts playing -> room turned on with Echo Device')
	-- the room's selection comes back: no extra Play
	cmds = {}
	roomSel = 41
	w.OnWatchedVariableChanged(70, 1000, '41')
	advance(100)
	check(#cmds == 0, 'room: turned on by the Echo itself -> no Play sent')
	-- room on another source: left alone
	roomSel = 55
	w.OnWatchedVariableChanged(70, 1000, '55')
	advance(31000)
	sentRoom = {}
	state = 'PAUSED' w.EchoPlayback.read()
	state = 'PLAYING' w.EchoPlayback.read()
	check(#sentRoom == 0, 'room: on another source -> not taken over')
	-- a source deleted from the project counts as free
	roomSel = 99
	w.OnWatchedVariableChanged(70, 1000, '99')
	advance(31000)
	sentRoom = {}
	state = 'PAUSED' w.EchoPlayback.read()
	state = 'PLAYING' w.EchoPlayback.read()
	check(#sentRoom == 1, 'room: on a deleted source -> taken over')
	roomSel = 55
	w.OnWatchedVariableChanged(70, 1000, '55')
	advance(31000)
	-- nothing to resume: first Recently Played item
	state = 'PAUSED' w.EchoPlayback.read()
	playCode = 404
	played = {}
	advance(25000)
	w.EchoPlayback.followedAt = nil
	roomSel = 41
	w.OnWatchedVariableChanged(70, 1000, '41')
	advance(100)
	check(played[1] == 'p5', 'room: nothing to resume -> first Recently Played item')
	-- settings off
	w.Properties['When Room Turns Off'] = 'Keep Playing'
	state = 'PLAYING' w.EchoPlayback.read()
	cmds = {}
	roomSel = 0
	w.OnWatchedVariableChanged(70, 1000, '0')
	advance(100)
	check(#cmds == 0, 'room: Keep Playing -> nothing sent on room off')
	-- Volume Only: no room behaviour
	w.Properties['Control Mode'] = 'Volume Only'
	w.OnPropertyChanged('Control Mode')
	cmds = {}
	w.Properties['When Room Turns Off'] = 'Stop Music (Whole Speaker Group)'
	roomSel = 41 w.OnWatchedVariableChanged(70, 1000, '41') advance(100)
	roomSel = 0 w.OnWatchedVariableChanged(70, 1000, '0') advance(100)
	check(#cmds == 0, 'room: Volume Only -> no room behaviour')
end

-- agent: now playing probe masks identifiers
do
	local res
	agent.HubReporter.ActionResult = function(ctx, text, ok) res = { text = text, ok = ok } end
	agent.Alexa.devices = agent.Alexa.devices or {}
	table.insert(agent.Alexa.devices, { label = 'Probe Echo', deviceType = 'TYPEX', serial = 'G0911234567890AB' })
	agent.Agent.devs['Probe Echo'] = agent.Alexa.devices[#agent.Alexa.devices]
	agent.Alexa.customerId = 'CUSTOMER12345'
	local gotPath
	local realGet = agent.AlexaApi.get
	agent.AlexaApi.get = function(path, cb) gotPath = path cb(200, '{"deviceSerialNumber":"G0911234567890AB","customer":"CUSTOMER12345","title":"Song"}') end
	local r = agent.AgentNowPlayingProbe({ label = 'Probe Echo', endpoint = 'player' }, {})
	advance(10)
	check(r == nil and res and res.ok and string.find(res.text, 'G0911234567890AB', 1, true) == nil and string.find(res.text, 'CUSTOMER12345', 1, true) == nil and string.find(res.text, 'Song', 1, true) ~= nil, 'agent: now playing probe masks identifiers: ' .. tostring(res and res.text))
	check(gotPath and string.find(gotPath, '/api/np/player?deviceSerialNumber=', 1, true) == 1, 'agent: probe path ' .. tostring(gotPath))
	agent.AlexaApi.get = realGet
end

-------------------------------------------------------------------------------
-- Speaker groups: saved groups in the Echo list, linked rooms, room off rules,
-- group volume, group connections between Echo Devices
-------------------------------------------------------------------------------
do
	local A = agent
	-- device list: a saved group with members that are Echos here
	local list = A.AlexaApi.deviceList(A.AlexaJsonDecode('{"devices":[' ..
		'{"deviceFamily":"ECHO","serialNumber":"E1","deviceType":"T1","accountName":"Echo One"},' ..
		'{"deviceFamily":"KNIGHT","serialNumber":"E2","deviceType":"T2","accountName":"Echo Two"},' ..
		'{"deviceFamily":"WHA","serialNumber":"G1","deviceType":"TG","accountName":"Pair","clusterMembers":["E1","E2","NOTHERE"]},' ..
		'{"deviceFamily":"WHA","serialNumber":"G2","deviceType":"TG","accountName":"Empty","clusterMembers":["NOTHERE"]}]}'))
	local g
	for _, d in ipairs(list) do if (d.group) then g = d end end
	check(#list == 3 and g and g.label == 'Pair (group)' and #g.members == 3 and g.members[2].family == 'KNIGHT' and g.members[3].other == true, 'groups: saved group listed with all its members (one not an Echo here), empty one left out')
	do
		local saved = A.Agent.devs
		A.Agent.devs = { ['Pair (group)'] = g }
		check(A.Combos.groupFor({ E1 = true, E2 = true }) == nil, 'groups: a saved group with an extra member that is not an Echo is not an exact match')
		A.Agent.devs = saved
	end
	do
		-- the device list left an offline Echo (E3) out of two groups; the speaker group list has it
		local l2 = A.AlexaApi.deviceList(A.AlexaJsonDecode('{"devices":[' ..
			'{"deviceFamily":"ECHO","serialNumber":"E1","deviceType":"T1","accountName":"Echo One","online":true},' ..
			'{"deviceFamily":"KNIGHT","serialNumber":"E2","deviceType":"T2","accountName":"Echo Two","online":true},' ..
			'{"deviceFamily":"KNIGHT","serialNumber":"E3","deviceType":"T3","accountName":"Echo Three","online":false},' ..
			'{"deviceFamily":"WHA","serialNumber":"GA","deviceType":"TG","accountName":"All","clusterMembers":["E1","E2"]},' ..
			'{"deviceFamily":"WHA","serialNumber":"GU","deviceType":"TG","accountName":"Mine","clusterMembers":["E1","E2"]}]}'))
		A.AlexaApi.mergeGroups(l2, A.AlexaJsonDecode('{"groups":[' ..
			'{"id":"GA","mrmCategory":"WHACS_CREATED_MRM","members":[{"dsn":"E1","deviceType":"T1"},{"dsn":"E2","deviceType":"T2"},{"dsn":"E3","deviceType":"T3"}]},' ..
			'{"id":"GU","mrmCategory":"USER_MODIFIED_SPACE_MRM","members":[{"dsn":"E1","deviceType":"T1"},{"dsn":"E2","deviceType":"T2"},{"dsn":"E3","deviceType":"T3"}]}]}'))
		local byName = {}
		for _, d in ipairs(l2) do byName[d.name] = d end
		check(#byName.All.members == 3 and byName.All.automatic == true and #byName.Mine.members == 3 and not byName.Mine.automatic and byName['Echo Three'].online == false, 'groups: full membership from the speaker group list (offline Echo kept), Amazon-made group flagged')
		local saved = A.Agent.devs
		A.Agent.devs = {}
		A.AlexaHost.onDevices(l2)
		check(A.Combos.groupFor({ E1 = true, E2 = true }) == nil, 'groups: a group that only looked smaller because an Echo is offline is not an exact match')
		check(A.Combos.groupFor({ E1 = true, E2 = true, E3 = true }).label == 'Mine (group)', 'groups: an Amazon-made group is never used as a match (the user group is)')
		A.Agent.devs = saved
	end

	-- state and volume for a saved group
	local savedDevs, savedCons, savedVols = A.Agent.devs, A.Agent.consumers, A.Agent.lastVols
	A.Agent.devs = {
		['Echo One'] = { label = 'Echo One', serial = 'E1', deviceType = 'T1' },
		['Echo Two'] = { label = 'Echo Two', serial = 'E2', deviceType = 'T2', family = 'KNIGHT' },
		['Echo Three'] = { label = 'Echo Three', serial = 'E3', deviceType = 'T3' },
		['Pair (group)'] = { label = 'Pair (group)', serial = 'G1', deviceType = 'TG', group = true,
			members = { { serial = 'E1', deviceType = 'T1' }, { serial = 'E2', deviceType = 'T2', family = 'KNIGHT' } } },
	}
	A.Agent.lastVols = { E1 = { volume = 20, muted = false }, E2 = { volume = 40, muted = true }, E3 = { volume = 10, muted = false } }
	local st = A.Agent.groupState(A.Agent.devs['Pair (group)'], A.Agent.lastVols, { E1 = true, E2 = false })
	check(st.volume == 30 and st.muted == false, 'groups: group volume is the members\' average, muted only when all are')
	local sent = {}
	local realSend = A.AlexaApi.send
	A.AlexaApi.send = function(dev, kind, v, pref, done) sent[#sent + 1] = { dev.serial, kind, v } done(200, nil, 'direct') end
	A.Agent.consumers = { [501] = { label = 'Pair (group)', np = true, src = 601, spk = 602, room = 701 } }
	local t, base = A.Agent.volumeTargets(A.Agent.devs['Pair (group)'], 501, false, 'level')
	local ans
	A.Agent.sendEach(t, base, 'level', 40, 'Auto', function(c) ans = c end)
	check(ans == 200 and #sent == 2 and sent[1][3] == 30 and sent[2][3] == 50, 'groups: group slider moves every member by the same amount (30, 50)')
	-- one Echo playing together with others: only with Volume Controls = All Echos Playing Together
	A.Agent.clusters = { G1 = { serial = 'G1', members = { { serial = 'E1', deviceType = 'T1' }, { serial = 'E2', deviceType = 'T2' }, { serial = 'E3', deviceType = 'T3' } }, state = 'PLAYING' } }
	local one = A.Agent.devs['Echo One']
	one.npTarget = { serial = 'G1', deviceType = 'TG' }
	A.Agent.consumers = { [501] = { label = 'Echo One', np = true }, [502] = { label = 'Echo Three', np = true } }
	check(A.Agent.volumeTargets(one, 501, false, 'level') == nil, 'groups: This Echo Only -> just this Echo')
	t, base = A.Agent.volumeTargets(one, 501, true, 'level')
	check(t and #t == 2 and t[2].serial == 'E2' and base == 30, 'groups: All Echos Playing Together -> this Echo and members without their own Echo Device')
	check(A.Agent.volumeTargets(one, 501, true, 'dnd') == nil, 'groups: Do Not Disturb stays on this Echo')
	one.npTarget = nil
	A.AlexaApi.send = realSend

	-- links: two Echo Devices whose Echos play together; one set to the saved group
	A.Agent.links = {}
	A.Agent.consumers = { [501] = { label = 'Echo One', np = true, src = 611, room = 711 }, [502] = { label = 'Echo Two', np = true, src = 612, room = 712 } }
	local roomSrc = { [711] = 0, [712] = 612 }
	function A.C4:GetDeviceVariable(dev, var) if (var == 1000) then return tostring(roomSrc[dev] or 0) end end
	local links = A.Agent.computeLinks(A.Agent.clusters)
	check(links[502] and links[502].role == 'leader' and links[501] and links[501].role == 'follower' and links[501].leader == 502, 'links: the Echo Device whose room is on leads, the other follows')
	A.Agent.links = links
	roomSrc[712] = 0 roomSrc[711] = 611
	links = A.Agent.computeLinks(A.Agent.clusters)
	check(links[502].role == 'leader', 'links: the leader stays the same while the group plays')
	A.Agent.consumers[503] = { label = 'Pair (group)', np = true, src = 613, room = 713 }
	links = A.Agent.computeLinks(A.Agent.clusters)
	check(links[503] and links[503].role == 'leader' and links[503].groupDevice and links[501].role == 'follower' and links[502].role == 'follower', 'links: an Echo Device set to the saved group always leads and is never split')
	A.Agent.consumers[503] = nil
	A.Agent.clusters.G1.state = 'IDLE'
	check(next(A.Agent.computeLinks(A.Agent.clusters)) == nil, 'links: no links when the group is not playing')
	A.Agent.clusters.G1.state = 'PLAYING'
	A.Agent.links = A.Agent.computeLinks(A.Agent.clusters)
	local m = A.Agent.linkFields({}, 501)
	check(m.LINK_ROLE == 'follower' and m.LINK_SRC == '612' and m.LINK_LEADER == '502' and m.LINK_GROUP_DEVICE == 'No', 'links: push carries the link')
	local clusters = A.Agent.readClusters(A.AlexaJsonDecode('{"mediaSessionList":[{"endpointList":[{"id":{"deviceSerialNumber":"G9","deviceType":"TG"},"memberList":[{"deviceSerialNumber":"E1","deviceType":"T1"},{"deviceSerialNumber":"E2","deviceType":"T2"}]}],"nowPlayingData":{"playerState":"PLAYING"}},{"endpointList":[{"id":{"deviceSerialNumber":"E3","deviceType":"T3"}}],"nowPlayingData":{"playerState":"PLAYING"}}]}'))
	check(clusters.G9 and #clusters.G9.members == 2 and clusters.G9.state == 'PLAYING' and clusters.E3 == nil, 'links: groups read from the sessions')
	local lk = A.Agent.computeLinks({ P = { members = { { serial = 'E1' }, { serial = 'E2' } }, state = 'PAUSED' }, K = { members = { { serial = 'E2' }, { serial = 'E9' } }, state = 'PLAYING' } })
	check(lk[501] == nil, 'links: a paused session no longer holds an Echo whose partner is playing something else')
	-- zones are off until seen playing: a paused (or leftover) session links nothing
	local lkP = A.Agent.computeLinks({ P = { members = { { serial = 'E1' }, { serial = 'E2' } }, state = 'PAUSED' } })
	check(next(lkP) == nil, 'links: a paused or leftover session links no rooms (zone off until seen playing)')
	-- after an init or update links start empty and come back on the first read of music playing, with no room turned off
	local keepLinks = A.Agent.links
	A.Agent.links = {}
	local lkG = A.Agent.computeLinks({ P = { members = { { serial = 'E1' }, { serial = 'E2' } }, state = 'PLAYING' } })
	check(lkG[501] ~= nil and lkG[502] ~= nil, 'links: after an init, music seen playing links its rooms again on the first read')
	local offsI, sendWas = 0, A.C4.SendToDevice
	A.C4.SendToDevice = function(self, id, cmd, p) if (cmd == 'ROOM_OFF') then offsI = offsI + 1 end end
	A.Agent.links = lkG
	A.Agent.roomsLeft({})
	A.C4.SendToDevice = sendWas
	check(offsI == 0, 'links: an update while music plays turns no room off')
	A.Agent.links = keepLinks

	-- room off: one linked room off keeps the group playing, all off stops it
	local told = {}
	local realTell = A.C4.SendToDevice
	function A.C4:SendToDevice(target, cmd, params) told[#told + 1] = { target, cmd } end
	roomSrc[711], roomSrc[712] = 0, 612
	resetChange() A.Agent.roomOff(501)
	advance(2100)
	check(#told == 0 and string.find(A.Agent.lastLinkNote or '', 'keeps playing', 1, true), 'room off: one room off, the other still on -> group keeps playing')
	roomSrc[712] = 0
	resetChange() A.Agent.roomOff(502)
	resetChange() A.Agent.roomOff(501)
	advance(2100)
	check(#told == 1 and told[1][1] == 502 and told[1][2] == 'ALEXA_GROUP_STOP', 'room off: every linked room off -> the leader stops the group')
	-- moving the music to the Echos whose rooms are still on
	local casts = {}
	local realCast = A.AlexaApi.cast
	local realRefresh = A.Alexa.refreshDevices
	A.Alexa.refreshDevices = function(done) if (done) then done(true) end end
	A.AlexaApi.cast = function(task, target, done) casts[#casts + 1] = { task, target } done(200) end
	A.AlexaApi.appIdentities = { { serial = 'APP0', deviceType = 'A2IVLV5VM2W81', name = "Sam's Control4 Echo Show", mine = true } }
	for _, d in pairs(A.Agent.devs) do d.npTask = 'TS1' end
	told = {}
	roomSrc[711], roomSrc[712] = 0, 612
	-- an Echo playing with no Echo Device room (E3 here) stays in the music
	A.Agent.devs['Two and Three'] = { label = 'Two and Three', name = 'Two and Three', serial = 'G23', deviceType = 'TG', group = true, members = { { serial = 'E2', deviceType = 'T2' }, { serial = 'E3', deviceType = 'T3' } } }
	resetChange() A.Agent.roomOff(501)
	advance(2100)
	check(#casts == 1 and casts[1][2].serial == 'G23', 'room off: an Echo playing with no Echo Device room stays in the music (target Two + Three)')
	A.Agent.devs['Two and Three'] = nil
	casts = {}
	local fullMembers = A.Agent.clusters.G1.members
	A.Agent.clusters.G1.members = { { serial = 'E1', deviceType = 'T1' }, { serial = 'E2', deviceType = 'T2' } }
	resetChange() A.Agent.roomOff(501)
	advance(2100)
	A.Agent.clusters.G1.members = fullMembers
	check(#casts == 1 and casts[1][1] == 'TS1' and casts[1][2].serial == 'E2' and casts[1][2].members == nil and #told == 0, 'room off: one Echo left -> the music moves to that Echo')
	A.Agent.devs['Duo (group)'] = { label = 'Duo (group)', serial = 'G2', deviceType = 'TG', group = true, members = { { serial = 'E1', deviceType = 'T1' }, { serial = 'E2', deviceType = 'T2' } } }
	A.Agent.consumers[503] = { label = 'Echo Three', np = true, src = 613, room = 713 }
	A.Agent.links = A.Agent.computeLinks(A.Agent.clusters)
	casts = {}
	roomSrc[711], roomSrc[712], roomSrc[713] = 612, 612, 0
	resetChange() A.Agent.roomOff(503)
	advance(2100)
	check(#casts == 1 and casts[1][2].serial == 'G2' and #casts[1][2].members == 2, 'room off: the rooms left match a saved group -> the music moves to that group')
	A.Agent.devs['Duo (group)'] = nil
	-- the playing group itself isn't a match for the rooms left (in this test it has other Echos)
	local pairMembers = A.Agent.devs['Pair (group)'].members
	A.Agent.devs['Pair (group)'].members = { { serial = 'E1', deviceType = 'T1' }, { serial = 'E2', deviceType = 'T2' }, { serial = 'E3', deviceType = 'T3' } }
	casts = {}
	A.Properties['Make C4 Groups'] = 'Off'
	resetChange() A.Agent.roomOff(503)
	advance(2100)
	check(#casts == 0 and string.find(A.Agent.lastLinkNote or '', 'keeps playing', 1, true), 'room off: no match and Make C4 Groups Off -> every Echo keeps playing')
	A.Properties['Make C4 Groups'] = 'On'
	local made = {}
	local realCreate = A.C4Groups.create
	A.C4Groups.create = function(name, members, dev, task, done) made[#made + 1] = { name, members } A.C4Groups.all()['C9'] = { name = name, members = members, last = 1 } done('C9') end
	resetChange() A.Agent.roomOff(503)
	advance(2100)
	check(#made == 1 and string.sub(made[1][1], 1, 5) == 'C4 - ' and #made[1][2] == 2 and #casts == 1 and casts[1][2].serial == 'C9', 'room off: no match -> a C4 group is made and the music moves to it')
	casts, made = {}, {}
	resetChange() A.Agent.roomOff(503)
	advance(2100)
	check(#made == 0 and #casts == 1 and casts[1][2].serial == 'C9', 'room off: the same rooms again -> the C4 group made before is reused')
	-- the move goes straight to the group, once; a refusal is reported, with no detour through one Echo
	casts = {}
	A.AlexaApi.cast = function(task, target, done, dev, opts) casts[#casts + 1] = { task, target, opts } done(500, 'listed DISCOURAGED', '{}') end
	resetChange() A.Agent.roomOff(503)
	advance(8100)
	check(#casts == 1 and casts[1][2].serial == 'C9' and string.find(A.Agent.lastLinkNote or '', 'could not move music to', 1, true), 'room off: the move goes straight to the group once; a refusal is reported, no detour')
	check(casts[1][3] and casts[1][3].controllerId and casts[1][3].controllerId.serial == 'APP0' and casts[1][3].asId.serial == 'APP0', 'room off: the controller is this agent\'s own sign-in, and targets are read as it, as the Alexa app does')
	A.Agent.devs['Pair (group)'].members = pairMembers
	local savedIds = A.AlexaApi.appIdentities
	A.AlexaApi.appIdentities = {}
	casts = {}
	A.Agent.moveCast('TS9', { serial = 'E2', label = 'Two' }, nil)
	check(#casts == 0 and string.find(A.Agent.lastLinkNote or '', 'no move sent', 1, true), 'room off: without this agent\'s own sign-in no move is sent (never the playing group as controller)')
	A.AlexaApi.appIdentities = savedIds
	A.AlexaApi.cast = function(task, target, done, dev, opts) casts[#casts + 1] = { task, target, opts } done(200) end
	-- adding a room: room 713 (Echo Three) picks the leader's source 612
	A.Agent.links = {}
	A.PersistData.C4Groups = {}
	A.C4Groups.create = function(name, members, dev, task, done) made[#made + 1] = { name, members } A.C4Groups.all()['C7'] = { name = name, members = members, last = 1 } done('C7') end
	casts, made = {}, {}
	A.Agent.consumers[502].src = 612
	roomSrc[711], roomSrc[712], roomSrc[713] = 0, 612, 612
	local leaderCid
	for cid, c in pairs(A.Agent.consumers) do if (c.src == 612) then leaderCid = cid end end
	resetChange() A.Agent.roomJoin(503, 612)
	advance(14000)
	check(#made == 1 and #made[1][2] == 2 and #casts == 1 and casts[1][2].serial == 'C7', 'room added: no group has these Echos -> a C4 group is made and the music moves to it')
	check(casts[1] and casts[1][3] and casts[1][3].controllerId and casts[1][3].controllerId.serial == 'APP0' and casts[1][3].asId.serial == 'APP0', 'room added: the same request as a room-off move (this sign-in as controller, targets read as it)')
	casts, made = {}, {}
	A.Agent.links = { [503] = { leader = leaderCid, role = 'follower' } }
	resetChange() A.Agent.roomJoin(503, 612)
	advance(2100)
	check(#made == 0 and #casts == 0, 'room added: a room already playing with that Echo -> nothing sent')
	A.Agent.links = {}
	resetChange() A.Agent.roomJoin(503, 999)
	advance(2100)
	check(#casts == 0, 'room added: a source that is not an Echo Device -> nothing sent')
	-- the exact case seen: one Echo left the music by itself but its room still shows the music;
	-- a third room added -> the target is all three rooms Control4 shows (the 3-Echo saved group)
	local e = {}
	for cid, c in pairs(A.Agent.consumers) do local d = c.label and A.Agent.devs[c.label] if (d and not d.group) then e[cid] = d end end
	local trio = {}
	for _, cid in ipairs({ 501, 502, 503 }) do trio[#trio + 1] = { serial = e[cid].serial, deviceType = e[cid].deviceType } end
	A.Agent.devs['Trio (group)'] = { label = 'Trio (group)', serial = 'G3', deviceType = 'TG', group = true, members = trio }
	A.Agent.links = {}
	roomSrc[711], roomSrc[712], roomSrc[713] = 612, 612, 612
	casts, made = {}, {}
	resetChange() A.Agent.roomJoin(503, 612)
	advance(2100)
	check(#made == 0 and #casts == 1 and casts[1][2].serial == 'G3', 'room added: a room still showing the music counts although its Echo left -> one move to the 3-Echo group')
	-- the jazz case: the leader plays with an Echo that has no Echo Device room; adding a room keeps it
	A.Agent.devs['Trio (group)'] = nil
	local savedClusters = A.Agent.clusters
	A.Agent.clusters = { K = { members = { { serial = e[leaderCid].serial }, { serial = 'E9', deviceType = 'T9' } }, state = 'PLAYING' } }
	A.Agent.devs['Echo Nine'] = { label = 'Echo Nine', serial = 'E9', deviceType = 'T9' }
	A.Agent.devs['Kitchen Plus'] = { label = 'Kitchen Plus', name = 'Kitchen Plus', serial = 'GK3', deviceType = 'TG', group = true, members = { { serial = e[leaderCid].serial }, { serial = 'E9' }, { serial = e[503].serial } } }
	roomSrc[711], roomSrc[712], roomSrc[713] = 0, 612, 612
	casts, made = {}, {}
	resetChange() A.Agent.roomJoin(503, 612)
	advance(2100)
	check(#casts == 1 and casts[1][2].serial == 'GK3', 'room added: an Echo playing with no Echo Device room stays in the music (user group with all three used)')
	A.Agent.devs['Echo Nine'], A.Agent.devs['Kitchen Plus'] = nil, nil
	A.Agent.clusters = savedClusters
	A.Agent.devs['Trio (group)'] = nil
	roomSrc[711], roomSrc[712], roomSrc[713] = 0, 612, 612
	-- a follower room off while its Echo still plays is put back on the group's source, with nothing sent to Amazon
	local sel, toAmazon = {}, 0
	local tellWas, castWas = A.C4.SendToDevice, A.AlexaApi.cast
	A.C4.SendToDevice = function(self, id, cmd, p) if (cmd == 'SELECT_AUDIO_DEVICE') then sel[#sel + 1] = { id, p.deviceid } else return tellWas(self, id, cmd, p) end end
	A.AlexaApi.cast = function() toAmazon = toAmazon + 1 end
	A.Agent.links = { [503] = { leader = leaderCid, role = 'follower', cluster = 'CL1' }, [leaderCid] = { leader = leaderCid, role = 'leader', cluster = 'CL1' } }
	A.Agent.clusters = { CL1 = { state = 'PLAYING' } }
	A.Agent.relinkedAt, A.Agent.offSince = {}, {}
	roomSrc[713] = 0
	A.Agent.relinkAfterFail(leaderCid, 'move refused')
	advance(1600)
	check(#sel == 1 and sel[1][1] == 713 and sel[1][2] == '612' and toAmazon == 0, 'room put back: a refused drop puts the room back on the group source, nothing to Amazon')
	sel = {}
	A.Agent.clusters = { CL1 = { state = 'PAUSED' } }
	A.Agent.relinkedAt = {}
	A.Agent.relinkRooms(nil, 'test')
	check(#sel == 0, 'room put back: not when the music is paused (the group was stopped)')
	A.Agent.clusters = { CL1 = { state = 'PLAYING' } }
	A.Agent.relinkedAt, A.Agent.offSince = {}, {}
	A.Agent.relinkRooms(nil, nil, 1000)
	A.Agent.relinkRooms(nil, nil, 1005)
	check(#sel == 0, 'room put back: a room just turned off waits (a move may still be under way)')
	A.Agent.relinkRooms(nil, nil, 1013)
	check(#sel == 1, 'room put back: still off 12 s later with its Echo playing -> put back')
	-- an Echo that leaves the music by itself: its room (still on the group source) is turned off after 2 checks
	local offs = {}
	A.C4.SendToDevice = function(self, id, cmd, p) if (cmd == 'ROOM_OFF') then offs[#offs + 1] = id end end
	roomSrc[713] = 612
	local prev = { [503] = { leader = leaderCid, role = 'follower', cluster = 'CL1' }, [leaderCid] = { leader = leaderCid, role = 'leader', cluster = 'CL1' } }
	A.Agent.links = { [leaderCid] = { leader = leaderCid, role = 'leader', cluster = 'CL1' } }
	A.Agent.clusters = { CL1 = { state = 'PLAYING' } }
	A.Agent.leftFrom, A.Agent.movingSince = {}, nil
	A.Agent.roomsLeft(prev, 2000)
	check(#offs == 0, 'Echo left: one check is not enough (short dropout)')
	A.Agent.roomsLeft(A.Agent.links, 2008)
	check(#offs == 1 and offs[1] == 713 and toAmazon == 0, 'Echo left: room turned off after 2 checks, nothing to Amazon')
	offs = {}
	A.Agent.leftFrom = {}
	A.Agent.clusters = { CL1 = { state = 'PAUSED' } }
	A.Agent.roomsLeft(prev, 3000) A.Agent.roomsLeft(A.Agent.links, 3008) A.Agent.roomsLeft(A.Agent.links, 3016)
	check(#offs == 0, 'Echo left: not when the music itself is paused')
	A.Agent.clusters = { CL1 = { state = 'PLAYING' } }
	A.Agent.leftFrom, A.Agent.movingSince = {}, 4000
	A.Agent.roomsLeft(prev, 4001) A.Agent.roomsLeft(A.Agent.links, 4009)
	check(#offs == 0, 'Echo left: not while a move is under way')
	A.Agent.movingSince, A.Agent.leftFrom = nil, {}
	-- When All Rooms Are Off: Go Back to One Echo parks the paused music on the Echo whose room went off last
	local parks = {}
	A.AlexaApi.cast = function(task, target, done, dev, opts) parks[#parks + 1] = { task, target, opts } done(200, 'single') end
	for _, d in pairs(A.Agent.devs) do if (not d.group) then d.npTask = 'TS7' end end
	A.Properties['When All Rooms Are Off'] = 'Go Back to One Echo'
	A.Agent.clusters = { CL1 = { state = 'PAUSED', task = 'TS7', members = { { serial = e[leaderCid].serial }, { serial = e[503].serial } } } }
	A.Usage.data = {}
	local pausesTo, npWas = {}, A.AlexaApi.npCommand
	A.AlexaApi.npCommand = function(dev, cmd, done) if (cmd == 'Pause') then pausesTo[#pausesTo + 1] = dev.serial end done(200) end
	A.Agent.parkAfterStop(leaderCid, 503)
	advance(4100)
	A.AlexaApi.npCommand = npWas
	check(#pausesTo == 1 and pausesTo[1] == e[leaderCid].serial, 'all rooms off: the moved music is paused on that Echo (Amazon starts it playing)')
	check(A.Agent.relinkRooms(nil, nil) == 0, 'all rooms off: no room is put back while the music is moved to one Echo')
		check(#parks == 1 and parks[1][1] == 'TS7' and parks[1][2].label == A.Agent.consumers[leaderCid].label and parks[1][2].members == nil and parks[1][3].controllerId.serial == 'APP0', 'all rooms off: no usage yet -> the paused music goes to the lead Echo, same move request')
	check(string.find(A.Agent.parkNote or '', 'no usage yet', 1, true) ~= nil, 'all rooms off: the report says why that Echo')
	advance(5000)
	parks = {}
	A.Usage.data = { [e[503].serial] = { [tonumber(os.date('%Y%m%d'))] = 3600 }, [e[leaderCid].serial] = { [tonumber(os.date('%Y%m%d'))] = 600 } }
	A.Agent.parkAfterStop(leaderCid, leaderCid)
	advance(4100)
	check(#parks == 1 and parks[1][2].label == A.Agent.consumers[503].label, 'all rooms off: the music goes to the most used room\'s Echo')
	-- usage survives a reload: saved and read back from the persist store
	A.Usage.save()
	A.Usage.data = nil
	check(A.Usage.total(e[503].serial) == 3600, 'room usage: kept across a reload')
	-- Keep the Group, then one room turned on with Resume Music: one move to that room's Echo
	do
		advance(30000)
		local rcasts, plays, results = {}, 0, {}
		local castNow = A.AlexaApi.cast
		local npNow = A.AlexaApi.npCommand
		A.AlexaApi.cast = function(task, target, done) rcasts[#rcasts + 1] = { task, target } done(200, 'single') end
		A.AlexaApi.npCommand = function(dev, cmd, done) if (cmd == 'Play') then plays = plays + 1 end done(200) end
		A.Agent.links = { [503] = { leader = leaderCid, role = 'follower', cluster = 'CL1' }, [leaderCid] = { leader = leaderCid, role = 'leader', cluster = 'CL1' } }
		A.Agent.clusters = { CL1 = { state = 'PAUSED', task = 'TS7', members = { { serial = e[leaderCid].serial }, { serial = e[503].serial } } } }
		local c503 = A.Agent.consumers[503]
		roomSrc[711], roomSrc[712], roomSrc[713] = 0, 0, c503.src
		local d503 = e[503]
		d503.npTask = 'TS7'
		check(A.Agent.resumeOnRooms(503, d503, 'R1') == true, 'room on resume: taken by the agent (music paused on a group)')
		advance(2100)
		check(#rcasts == 1 and rcasts[1][1] == 'TS7' and rcasts[1][2].serial == d503.serial and plays == 0, 'room on resume: one move to that room\'s Echo, no Play to the group')
		check(string.find(A.Agent.resumeNote or '', 'moved to', 1, true) ~= nil, 'room on resume: reported')
		-- Amazon refuses the move (music gone): falls back to Play, logged clearly
		advance(30000)
		A.AlexaApi.cast = function(task, target, done) done(404, 'single', 'gone') end
		A.Agent.resumeOnRooms(503, d503, 'R2')
		advance(2100)
		check(plays == 1 and string.find(A.Agent.resumeNote or '', 'FALLBACK', 1, true) ~= nil, 'room on resume: move refused -> Play to the whole group, logged as FALLBACK')
		-- two rooms turned on together: one move to the group with exactly their Echos
		advance(30000)
		local rc2 = {}
		A.AlexaApi.cast = function(task, target, done) rc2[#rc2 + 1] = target done(200, 'group') end
		A.Agent.clusters.CL1 = { state = 'PAUSED', task = 'TS7', members = { { serial = e[leaderCid].serial }, { serial = e[503].serial }, { serial = e[502].serial } } }
		local d502 = e[502] d502.npTask = 'TS7'
		A.Agent.devs['Two (group)'] = { label = 'Two (group)', name = 'Two', serial = 'G2X', deviceType = 'TG', group = true, members = { { serial = d503.serial }, { serial = d502.serial } } }
		A.Agent.resumeOnRooms(503, d503, 'R4')
		A.Agent.resumeOnRooms(502, d502, 'R5')
		advance(2100)
		check(#rc2 == 1 and rc2[1].serial == 'G2X', 'room on resume: two rooms turned on together -> one move to the group with exactly their Echos')
		A.Agent.devs['Two (group)'] = nil
		A.AlexaApi.cast = function(task, target, done) done(404, 'single', 'gone') end
		-- music playing (not paused): not taken, ordinary Play
		A.Agent.clusters.CL1.state = 'PLAYING'
		check(A.Agent.resumeOnRooms(503, d503, 'R3') == false, 'room on resume: not when the music is already playing')
		A.AlexaApi.cast, A.AlexaApi.npCommand = castNow, npNow
		A.Agent.clusters, A.Agent.links = {}, {}
		roomSrc[711], roomSrc[712], roomSrc[713] = 0, 612, 612
	end
	advance(5000)
	check(string.find(A.Agent.parkNote or '', 'state after the move', 1, true) ~= nil, 'all rooms off: the state after the move is read back and reported')
	parks = {}
	A.Properties['When All Rooms Are Off'] = 'Keep the Group'
	A.Agent.parkAfterStop(leaderCid, 503)
	advance(4100)
	check(#parks == 0, 'all rooms off: Keep the Group leaves the music on the group')
	A.Properties['When All Rooms Are Off'] = 'Go Back to One Echo'
	A.Agent.parked = nil
	local m = A.Agent.maskIds('{"id":{"deviceSerialNumber":"858572aabbccdd00e6","deviceType":"A2IVLV5VM2W81"}}')
	check(not string.find(m, '858572', 1, true) and string.find(m, 'e6', 1, true), 'report: an app sign-in serial is masked to its last 2 characters')
	A.C4.SendToDevice, A.AlexaApi.cast = tellWas, castWas
	A.Agent.links, A.Agent.clusters = {}, {}
	A.C4Groups.create = realCreate
	check(A.C4Groups.nameFor({ 'Bedroom 2', 'Dining' }) == 'C4 - Bedroom 2 + Dining', 'C4 group name: prefix plus room names')
	A.PersistData.C4Groups = {}
	local cb = A.AlexaApi.castBody('TS1', { serial = 'G2', deviceType = 'TG', members = { { serial = 'E1', deviceType = 'T1' } } })
	check(string.find(cb, '"taskSessionId":"TS1"', 1, true) and string.find(cb, 'NPClusterEndpoint', 1, true) and string.find(cb, '"memberList":[', 1, true), 'cast: request body for a saved group')
	local tl = '{"targetList":[{"castEligibility":{"classification":"UNCONSTRAINED","reasonCode":null},"endpoint":{"__type":"NPClusterEndpoint:x","clusterType":"CUSTOMER_MRM","encryptedFriendlyName":"a}b","id":{"deviceSerialNumber":"G2","deviceType":"TG"},"memberList":[{"deviceSerialNumber":"E1"}]}},{"castEligibility":{"classification":"DISALLOWED","reasonCode":"X"},"endpoint":{"__type":"NPSingletonEndpoint:x","encryptedFriendlyName":"q","id":{"deviceSerialNumber":"E2","deviceType":"T2"}}}]}'
	local ep, cls = A.AlexaApi.targetEndpoint(tl, 'G2')
	check(ep and string.find(ep, '"encryptedFriendlyName":"a}b"', 1, true) and string.sub(ep, -2) == ']}' and cls == 'UNCONSTRAINED', 'cast: the group endpoint is taken exactly as Amazon lists it')
	local ep2, cls2 = A.AlexaApi.targetEndpoint(tl, 'E2')
	check(ep2 and string.find(ep2, '"E2"', 1, true) and cls2 == 'DISALLOWED', 'cast: a singleton endpoint and its eligibility are found')
	check(A.AlexaApi.targetEndpoint(tl, 'ZZ') == nil, 'cast: an Echo not in the targets list is not found')
	local ms = '{"mediaSessionList":[{"castEligibility":{},"endpointList":[{"__type":"NPSingletonEndpoint:x","id":{"deviceSerialNumber":"E1","deviceType":"T1"}},{"__type":"NPClusterEndpoint:x","clusterType":"CUSTOMER_MRM","id":{"deviceSerialNumber":"C9","deviceType":"TG"},"memberList":[{"deviceSerialNumber":"E1"}]}],"taskSessionId":"TS1"}]}'
	local ctl = A.AlexaApi.controllerEndpoint(ms, 'TS1', 'E1')
	check(ctl and string.find(ctl, '"E1"', 1, true) and not string.find(ctl, 'Cluster', 1, true), 'cast: the controller is the Echo asked about, not its group')
	local ms1 = '{"mediaSessionList":[{"endpointList":[{"__type":"NPSingletonEndpoint:x","id":{"deviceSerialNumber":"E1","deviceType":"T1"}}],"taskSessionId":"TS2"}]}'
	check(string.find(A.AlexaApi.controllerEndpoint(ms1, 'TS2', 'E1') or '', '"E1"', 1, true), 'cast: a single Echo is the controller when no group plays')
	check(string.find(A.AlexaApi.castRaw('TS1', '{"a":1}', '{"b":2}'), '"controllerEndpoint":{"b":2},"targetEndpointList":[{"a":1}]', 1, true), 'cast: request carries the controller and the target')
	local grp = '{"__type":"NPClusterEndpoint:x","clusterType":"CUSTOMER_MRM","id":{"deviceSerialNumber":"G1","deviceType":"TG"},"memberList":[{"deviceSerialNumber":"E1","deviceType":"T1"},{"deviceSerialNumber":"E2","deviceType":"T2"}]}'
	local tg, nm = A.AlexaApi.withMembers(grp)
	check(nm == 2 and string.sub(tg, 1, #grp) == grp and select(2, string.gsub(tg, 'NPSingletonEndpoint', '')) == 2 and string.find(tg, '"deviceSerialNumber":"E2","deviceType":"T2"', 1, true), 'cast: a group target is followed by each of its Echos, as the app sends it')
	local one = '{"__type":"NPSingletonEndpoint:x","id":{"deviceSerialNumber":"E1","deviceType":"T1"}}'
	check(select(2, A.AlexaApi.withMembers(one)) == 0 and A.AlexaApi.withMembers(one) == one, 'cast: a single Echo target is sent alone')
	local sent = 0
	local realReq = A.AlexaRequest
	A.AlexaHost.paused = true
	local got = 'x'
	local qn = #A.Alexa.queue
	A.AlexaRequest('GET', 'https://example/x', '', {}, function(c) got = c end)
	check(got == nil and #A.Alexa.queue == qn, 'pause: nothing is queued for Amazon and the caller gets no answer')
	A.AlexaHost.paused = nil
	local d = A.AlexaApi.deviceList({ devices = { { deviceFamily = 'ECHO', serialNumber = 'E1', deviceType = 'T1', accountName = 'Den' }, { deviceType = 'A2IVLV5VM2W81', serialNumber = 'APP1', accountName = "Sam's Control4 Alexa Agent" } } })
	check(#d == 1 and A.AlexaApi.appIdentities and #A.AlexaApi.appIdentities == 1 and A.AlexaApi.appIdentities[1].mine, 'identity: sign-ins of the app type are noted, not listed as Echos')
	local ac = A.Agent.appController()
	check(ac and ac.serial == 'APP1' and ac.deviceType == 'A2IVLV5VM2W81', 'identity: the only Control4 sign-in is the move controller')
	A.AlexaApi.deviceList({ devices = { { deviceType = 'A2IVLV5VM2W81', serialNumber = 'PH1', accountName = "Sam's Alexa app" } } })
	check(A.Agent.appController() == nil, 'identity: another app sign-in is never used as controller')
	-- sign-in date, pause and token kept across a reload
	check(A.AgentSinceLine():match('^unknown') ~= nil or A.AgentSinceLine() == 'Not signed in', 'since: a sign-in from before the date was kept shows unknown')
	A.AlexaHost.onSignIn()
	check(A.AgentSinceLine():match('^%d%d%d%d%-%d%d%-%d%d %d%d:%d%d') ~= nil or A.AgentSinceLine() == 'Not signed in', 'since: a new sign-in records its date')
	A.AlexaHost.onTokenUsed()
	check(A.AgentSinceLine() == 'Not signed in' or A.AgentSinceLine():find('last used to connect', 1, true) ~= nil, 'since: last connect is shown')
	A.AgentSetPaused(true)
	check(A.AgentKept('AgentTrafficPaused') == 'Paused', 'pause: kept in the store')
	A.AgentSetPaused(false)
	check(A.AgentKept('AgentTrafficPaused') == 'On', 'pause: resume kept in the store')
	A.AlexaApi.cast = realCast
	A.Alexa.refreshDevices = realRefresh
	A.Agent.consumers[503] = nil
	A.C4.SendToDevice = realTell
	A.Agent.devs, A.Agent.consumers, A.Agent.lastVols, A.Agent.links, A.Agent.clusters = savedDevs, savedCons, savedVols, {}, {}
	A.C4.GetDeviceVariable = function() return nil end
	-- sign-out clears the token, the saved identity and the date everywhere
	A.PersistData.alexaAppSerial = 'X'
	A.AgentKeep('AgentSignedInAt', '2026-12-31 15:00')
	local okSo = pcall(A.AgentSignOut)
	check(okSo and A.AgentKept('AgentRefreshToken') == '' and A.AgentKept('AgentSignedInAt') == '' and A.PersistData.alexaAppSerial == nil and A.Properties['Signed In Since'] == 'Not signed in', 'sign-out: token, identity and date cleared')
	check(A.AgentKept('AgentSignedOut') == 'Yes' and A.Agent.shareUntil == nil, 'sign-out: Echo Show sign-in not taken back automatically')
	A.AgentRequestShare(false)
	check(A.Agent.shareUntil == nil, 'sign-out: automatic share request skipped')

	-- the combination table
	local realDelete, realClusters, realDevs, realLoaded = A.C4Groups.delete, A.Agent.clusters, A.Agent.devs, A.Agent.devsLoaded
	local deleted = {}
	A.C4Groups.delete = function(serial, done) deleted[#deleted + 1] = serial A.C4Groups.all()[serial] = nil if (done) then done(true) end end
	A.Agent.clusters = {}
	A.Agent.devsLoaded = true
	local function M(...) local t = {} for _, x in ipairs({ ... }) do t[#t + 1] = { serial = x, deviceType = 'T' .. x } end return t end
	A.PersistData.C4Groups = { OURS = { name = 'C4 - A + B', members = M('E1', 'E2'), last = 1000, made = 1000 } }
	A.Agent.devs = {
		['C4 - A + B'] = { label = 'C4 - A + B', name = 'C4 - A + B', serial = 'OURS', group = true, members = M('E2', 'E1') },
		['Zeta'] = { label = 'Zeta', name = 'Zeta', serial = 'UZ', group = true, members = M('E1', 'E2') },
		['Alpha'] = { label = 'Alpha', name = 'Alpha', serial = 'UA', group = true, members = M('E2', 'E1') },
	}
	local g = A.Combos.groupFor({ E1 = true, E2 = true })
	check(g and g.serial == 'UA' and g.kind == 'user', 'table: a user group wins over ours; of two user groups the first by name, every time')
	A.Agent.clusters = { OURS = { state = 'PLAYING', members = M('E1', 'E2') } }
	A.Combos.sync(5000)
	check(#deleted == 0 and A.C4Groups.all().OURS, 'table: ours made redundant by a user group is kept while it plays')
	A.Agent.clusters = {}
	A.Combos.sync(5000)
	check(deleted[1] == 'OURS' and A.C4Groups.all().OURS == nil, 'table: ours made redundant by a user group is removed once idle')
	deleted = {}
	-- renamed in the app: the user's from then on, never purged or taken back
	A.PersistData.C4Groups = { R1 = { name = 'C4 - C + D', members = M('E3', 'E4'), last = 1000, made = 1000 } }
	A.Agent.devs = { ['C4 - Kids'] = { label = 'C4 - Kids', name = 'C4 - Kids', serial = 'R1', group = true, members = M('E3', 'E4') } }
	A.Combos.sync(5000)
	check(A.C4Groups.all().R1 == nil and A.Combos.forgotten('R1'), 'table: one of ours renamed in the app becomes the user\'s')
	A.Combos.sync(5100)
	check(A.C4Groups.all().R1 == nil and #deleted == 0, 'table: a renamed group is not taken back as ours (even with the C4 prefix) and not deleted')
	g = A.Combos.groupFor({ E3 = true, E4 = true })
	check(g and g.kind == 'user', 'table: the renamed group is used as a user group')
	-- members edited in the app
	A.PersistData.C4Groups = { R2 = { name = 'C4 - E + F', members = M('E5', 'E6'), last = 1000, made = 1000 } }
	A.Agent.devs = { ['C4 - E + F'] = { label = 'C4 - E + F', name = 'C4 - E + F', serial = 'R2', group = true, members = M('E5', 'E6', 'E7') } }
	A.Combos.sync(5000)
	check(A.C4Groups.all().R2 == nil and A.Combos.forgotten('R2'), 'table: one of ours given other Echos in the app becomes the user\'s')
	-- deleted in the app; a group just made and not listed yet is kept
	A.PersistData.C4Groups = { GONE = { name = 'C4 - X', members = M('E8', 'E9'), last = 1000, made = 1000 }, NEW = { name = 'C4 - Y', members = M('E8', 'E10'), last = 4990, made = 4990 } }
	A.Agent.devs = {}
	A.Combos.sync(5000)
	check(A.C4Groups.all().GONE == nil and A.C4Groups.all().NEW ~= nil, 'table: a group deleted in the app leaves the table; one just made is kept')
	-- the record survives a reload through the driver's own store
	local enc = A.C4Groups.encode({ S1 = { name = 'C4 - P + Q', members = M('E1', 'E2'), last = 7, made = 6 } })
	local dec = A.C4Groups.decode(enc)
	check(dec.S1 and dec.S1.name == 'C4 - P + Q' and #dec.S1.members == 2 and dec.S1.members[2].deviceType == 'TE2' and dec.S1.last == 7 and dec.S1.made == 6, 'table: the record is saved and read back')
	-- report: every combination of three Echo Devices
	A.PersistData.C4Groups = {}
	A.Agent.devs = { ['One'] = { label = 'One', serial = 'E1' }, ['Two'] = { label = 'Two', serial = 'E2' }, ['Three'] = { label = 'Three', serial = 'E3' },
		['Trio'] = { label = 'Trio', name = 'Trio', serial = 'U3', group = true, members = M('E1', 'E2', 'E3') } }
	local savedCons = A.Agent.consumers
	A.Agent.consumers = { [1] = { label = 'One', room = 1 }, [2] = { label = 'Two', room = 2 }, [3] = { label = 'Three', room = 3 } }
	local lines = A.Combos.reportLines()
	check(string.find(lines[1], '3 Echo Devices, 4 combinations, 1 with a group', 1, true) and #lines >= 5, 'table: report lists every combination: ' .. tostring(lines[1]))
	A.Agent.consumers = savedCons
	A.C4Groups.delete, A.Agent.clusters, A.Agent.devs, A.Agent.devsLoaded = realDelete, realClusters, realDevs, realLoaded
	A.PersistData.C4Groups = {}
end

-- Echo Device side: following a group, room off rules, group connections
do
	local w = roomWorld()
	local P = w.EchoPlayback
	w.Properties['Control Mode'] = 'Volume and Playback'
	w.Properties['Room Follows Echo'] = 'On'
	w.Properties['When Room Turns Off'] = 'Stop Music (Whole Speaker Group)'
	local roomSel = 0
	local sent = {}
	function w.C4:GetDeviceVariable(dev, var) if (dev == 70 and var == 1000) then return tostring(roomSel) end end
	function w.C4:SendToDevice(target, cmd, params) sent[#sent + 1] = { target = target, cmd = cmd, params = params } end
	local cmds = {}
	w.AlexaLink.npCommand = function(cmd, done) cmds[#cmds + 1] = cmd done(200) end
	w.AlexaLink.agentId = function() return 30 end
	P.watchedRoom = nil
	P.roomWatch()
	-- all rooms off (a stop), then new music by voice within the quiet time: the
	-- room follows on the first read after the quiet time ends
	do
		local readWas = w.AlexaLink.npRead
		P.np, P.link, P.stateHold, P.followPending = { state = 'PAUSED' }, nil, nil, nil
		P.stoppedAt = os.time()
		roomSel = 0
		w.AlexaLink.npRead = function(done) done({ CODE = '200', STATE = 'PLAYING', TITLE = 'New' }) end
		sent = {}
		P.apply({ CODE = '200', STATE = 'PLAYING', TITLE = 'New' })
		check(#sent == 0 and P.followPending == true, 'follow: music started right after a stop waits for the quiet time')
		P.stoppedAt = os.time() - 40
		P.apply({ CODE = '200', STATE = 'PLAYING', TITLE = 'New' })
		local sel
		for _, m in ipairs(sent) do if (m.cmd == 'SELECT_AUDIO_DEVICE') then sel = m end end
		check(sel ~= nil and sel.target == 70 and P.followPending == nil, 'follow: all rooms off, then new music by voice -> the room comes back on once the quiet time is over')
		-- Play Captured Station: the room turns on even with Room Follows Echo Off, once, no resume
		w.Properties['Room Follows Echo'] = 'Off'
		P.np, P.followedAt, P.followPending, P.stoppedAt, P.link = { state = 'PAUSED' }, nil, nil, nil, nil
		roomSel, sent, cmds = 0, {}, {}
		w.AlexaLink.handle('ALEXA_ROOM_ON', { LABEL = 'x' })
		check(#sent == 0 and P.forcedUntil ~= nil, 'play station: room waits until the Echo is seen playing')
		P.apply({ CODE = '200', STATE = 'PLAYING', TITLE = 'Station' })
		local selF
		for _, m in ipairs(sent) do if (m.cmd == 'SELECT_AUDIO_DEVICE') then selF = m end end
		check(selF ~= nil and selF.target == 70 and P.forcedUntil == nil and #cmds == 0, 'play station: room turned on with the Echo, with Room Follows Echo Off, nothing resumed')
		roomSel = 99 sent = {}
		local realName = w.C4.GetDeviceDisplayName
		w.C4.GetDeviceDisplayName = function() return 'TV' end
		P.np = { state = 'PLAYING' }
		w.AlexaLink.handle('ALEXA_ROOM_ON', { LABEL = 'x' })
		local selG
		for _, m in ipairs(sent) do if (m.cmd == 'SELECT_AUDIO_DEVICE') then selG = m end end
		check(selG == nil, 'play station: a room on another source is left alone')
		w.C4.GetDeviceDisplayName = realName
		P.forcedUntil = nil
		w.Properties['Room Follows Echo'] = 'On'
		-- a different session right after a stop (new music by voice): follows straight away
		P.np, P.followedAt, P.followPending = { state = 'PAUSED', task = 'S1' }, nil, nil
		P.stoppedAt, P.stoppedTask = os.time(), 'S1'
		roomSel, sent = 0, {}
		P.apply({ CODE = '200', STATE = 'PLAYING', TITLE = 'Other', TASK = 'S2' })
		local sel3
		for _, m in ipairs(sent) do if (m.cmd == 'SELECT_AUDIO_DEVICE') then sel3 = m end end
		check(sel3 ~= nil, 'follow: a new Amazon session right after a stop follows straight away')
		-- the stopped session itself resuming within the wait: held back
		P.np, P.followedAt, P.followPending = { state = 'PAUSED', task = 'S1' }, nil, nil
		P.stoppedAt, P.stoppedTask = os.time(), 'S1'
		sent = {}
		P.apply({ CODE = '200', STATE = 'PLAYING', TITLE = 'Same', TASK = 'S1' })
		check(#sent == 0, 'follow: the stopped session resuming within the wait is held back')
		P.stoppedTask = nil
		-- after an init (nothing read yet), music seen playing turns the room on at the first read
		P.np, P.stoppedAt, P.followedAt, P.followPending = nil, nil, nil, nil
		roomSel, sent = 0, {}
		P.apply({ CODE = '200', STATE = 'PLAYING', TITLE = 'New' })
		local sel2
		for _, m in ipairs(sent) do if (m.cmd == 'SELECT_AUDIO_DEVICE') then sel2 = m end end
		check(sel2 ~= nil, 'follow: after an init, an Echo seen playing turns its room on at the first read')
		w.AlexaLink.npRead = readWas
		P.stoppedAt, P.followedAt, sent = nil, nil, {}
	end
	P.np = { state = 'PLAYING' }
	-- follower: room off -> put on the leader's source
	P.setLink('follower', 77, false, 500)
	check(sent[#sent] and sent[#sent].cmd == 'SELECT_AUDIO_DEVICE' and sent[#sent].params.deviceid == '77', 'follower: room joins the leader\'s source')
	roomSel = 77 w.OnWatchedVariableChanged(70, 1000, '77') advance(50)
	check(#cmds == 0, 'follower: joining the group is not a room on or off')
	-- room turned off: the agent decides, nothing stopped here
	sent = {}
	roomSel = 0 w.OnWatchedVariableChanged(70, 1000, '0') advance(50)
	check(#cmds == 0 and sent[1] and sent[1].cmd == 'ALEXA_ROOM_OFF', 'follower: room off goes to the agent, music not stopped')
	-- own room-follow waits while linked: puts the room on the group's source instead
	sent = {}
	P.follow()
	check(sent[1] and sent[1].params.deviceid == '77', 'follower: room follow uses the group\'s source')
	-- room on this Echo Device's own source switched to the group: not a room off
	roomSel = 41 P.roomSel = 41
	cmds = {}
	roomSel = 77 w.OnWatchedVariableChanged(70, 1000, '77') advance(50)
	check(#cmds == 0, 'follower: own source -> group source is not a room off')
	-- a connection made while following: the room tries the group's source again
	roomSel = 0 sent = {}
	P.stoppedAt = nil
	w.ReceivedFromProxy(5002, 'BINDING_CHANGE_ACTION', { BINDING_ID = '7000', IS_BOUND = 'True' })
	advance(1600)
	local relinked = false
	for _, x in ipairs(sent) do if (x.cmd == 'SELECT_AUDIO_DEVICE' and x.params.deviceid == '77') then relinked = true end end
	check(relinked, 'follower: a new room connection -> the room joins the group\'s source again')
	roomSel = 77 w.OnWatchedVariableChanged(70, 1000, '77') advance(50)
	-- leader: room off goes to the agent
	P.setLink('leader', 41, false, 40)
	roomSel = 41 P.roomSel = 41
	sent, cmds = {}, {}
	roomSel = 0 w.OnWatchedVariableChanged(70, 1000, '0') advance(50)
	check(#cmds == 0 and sent[1] and sent[1].cmd == 'ALEXA_ROOM_OFF', 'leader: room off with linked rooms goes to the agent')
	w.AlexaLink.handle('ALEXA_GROUP_STOP', {})
	advance(50)
	check(cmds[1] == 'Pause' and cmds[2] == 'Stop', 'leader: every linked room off -> pause and stop')
	-- a saved group device stops at once
	P.setLink('leader', 41, true, 40)
	roomSel = 41 P.roomSel = 41
	cmds = {}
	P.stoppedAt = nil
	P.np = { state = 'PLAYING' }
	roomSel = 0 w.OnWatchedVariableChanged(70, 1000, '0') advance(50)
	check(cmds[1] == 'Pause', 'group device: room off stops the whole group')
	-- link ended: a room left on the old group's source can follow this Echo again
	P.setLink('', nil, false, nil)
	check(P.link == nil and P.lastLinkSrc == 41, 'link ended')
	-- dropped from the group earlier, then the room picks the group's source again: the agent adds this Echo back
	P.lastLinkSrc = 77
	sent, cmds = {}, {}
	roomSel = 0 P.roomSel = 0
	roomSel = 77 w.OnWatchedVariableChanged(70, 1000, '77') advance(50)
	local joined
	for _, x in ipairs(sent) do if (x.cmd == 'ALEXA_ROOM_JOIN') then joined = x end end
	check(joined ~= nil and #cmds == 0, 'room back on the old group\'s source -> join sent to the agent, no Resume Music')
	sent, cmds = {}, {}
	roomSel = 0 w.OnWatchedVariableChanged(70, 1000, '0') advance(50)
	P.lastLinkSrc = 41
	sent = {}
	roomSel = 41 w.OnWatchedVariableChanged(70, 1000, '41') advance(50)
	local joined2
	for _, x in ipairs(sent) do if (x.cmd == 'ALEXA_ROOM_JOIN') then joined2 = x end end
	check(joined2 == nil, 'room on its own source after leading a group: no join sent')
	P.lastLinkSrc = 41
	-- group connections
	local bound = {}
	function w.C4:GetBoundProviderDevice(dev, b)
		if (dev == 42 and b == 3001) then return 0 end
		if (dev == 42 and b == 3002) then return 0 end
		return 0
	end
	function w.C4:GetBoundConsumerDevices(dev, b)
		if (dev == 0 and b == 5001) then return { [41] = 'Echo Device' } end
		if (dev == 0 and b == 5002) then return { [42] = 'Echo Device Speaker' } end
		return {}
	end
	w.binds = {}
	function w.C4:Bind(pd, pb, cd, cb, cls) w.binds[#w.binds + 1] = { pd, pb, cd, cb, cls } end
	w.PersistData.groupLinked = nil
	w.AlexaLink.handle('ALEXA_PEERS', { LIST = '40:41:42;50:51:52;60:61:62' })
	check(#w.binds == 2 and w.binds[1][1] == 51 and w.binds[1][3] == 42 and w.binds[1][4] == 3001 and w.binds[1][5] == 'STEREO'
		and w.binds[2][1] == 61, 'group connections: each other Echo Device\'s Group Out to this speaker\'s Group In')
	w.binds = {}
	w.AlexaLink.handle('ALEXA_PEERS', { LIST = '40:41:42;50:51:52;60:61:62' })
	check(#w.binds == 0, 'group connections: made once per Echo Device (a removed one stays removed)')
	local hello = w.AlexaLink.cfg.helloExtra()
	check(hello.SRC == '41' and hello.SPK == '42' and hello.ROOM == '70', 'hello carries source, speaker and room')
	-- playback keypad buttons
	local kc = {}
	w.AlexaLink.npCommand = function(cmd, done) kc[#kc + 1] = cmd done(200) end
	P.np = { state = 'PLAYING', can_thumbs = true }
	w.notes = {}
	w.ReceivedFromProxy(304, 'DO_PUSH', {}) w.ReceivedFromProxy(304, 'DO_RELEASE', {})
	w.ReceivedFromProxy(305, 'DO_CLICK', {})
	w.ReceivedFromProxy(307, 'DO_PUSH', {})
	check(kc[1] == 'Pause' and kc[2] == 'Next' and kc[3] == 'ThumbsUp' and #kc == 3, 'keypad: play/pause, next (release only), thumbs up, one action per press: ' .. table.concat(kc, ','))
	local led307
	for _, n in ipairs(w.notes) do if (n.b == 307 and n.cmd == 'MATCH_LED_STATE') then led307 = n.params.STATE end end
	check(led307 == '1', 'keypad: thumbs up LED follows')
	w.notes = {}
	w.ReceivedFromProxy(309, 'REQUEST_BUTTON_COLORS', {})
	check(lastNote(w, 'BUTTON_COLORS', 309) ~= nil, 'keypad: colours on request')
	w.Properties['Volume Controls'] = 'All Echos Playing Together'
	check(w.AlexaLink.cfg.groupVolume() == true, 'Volume Controls: All Echos Playing Together')
end

-------------------------------------------------------------------------------
-- Documentation: every property, action, programming command and event in
-- driver.xml is described in the Documentation tab (outside Version history)
-------------------------------------------------------------------------------
do
	local function read(path) local f = io.open(path, 'r') if (not f) then return nil end local t = f:read('*a') f:close() return t end
	local function unescape(t) return (t:gsub('&amp;', '&'):gsub('&lt;', '<'):gsub('&gt;', '>'):gsub('&#39;', "'"):gsub('&quot;', '"')) end
	for _, drv in ipairs({ 'agent', 'device', 'driver' }) do
		local xml, doc = read(drv .. '/driver.xml'), read(drv .. '/www/documentation.html')
		if (xml and doc) then
			doc = unescape(doc)
			local cut = doc:find('<h2 id="history"', 1, true) or doc:find('Version history', 1, true)
			if (cut) then doc = doc:sub(1, cut) end
			doc = doc:gsub('<[^>]*>', ' ')
			local missing = {}
			local function need(name)
				local base = name and name:match('^(.-) %d+$') -- numbered fields are documented once (Name 1..N)
				local pre, post = nil, nil
				if (name) then pre, post = name:match('^(.-) %d+ (.+)$') end -- "Name N Suffix": documented as "Name 1 to N Suffix"
				local numbered = (base and doc:find(unescape(base) .. ' 1', 1, true)) or (pre and doc:find(unescape(pre) .. ' 1 to %d+ ' .. unescape(post)))
				if (name and not name:find('^Header') and not doc:find(unescape(name), 1, true) and not numbered) then missing[#missing + 1] = name end
			end
			for b in xml:gmatch('<property>(.-)</property>') do need(b:match('<name>(.-)</name>')) end
			for b in xml:gmatch('<action>(.-)</action>') do need(b:match('<name>(.-)</name>')) end
			for b in xml:gmatch('<command>(.-)</command>') do if (b:find('<name>', 1, true)) then need(b:match('<name>(.-)</name>')) end end
			for b in xml:gmatch('<event>(.-)</event>') do need(b:match('<name>(.-)</name>')) end
			check(#missing == 0, 'documentation (' .. drv .. '): every property, action, command and event described' .. ((#missing > 0) and (' - missing: ' .. table.concat(missing, ', ')) or ''))
		end
	end
end
-------------------------------------------------------------------------------
-- Room cleanup: a room on an Echo Device source with nothing playing is turned off
-------------------------------------------------------------------------------
do
	local A = agent
	local offs, sendWas, gdvWas = {}, A.C4.SendToDevice, A.C4.GetDeviceVariable
	A.C4.SendToDevice = function(self, id, cmd, p) if (cmd == 'ROOM_OFF') then offs[#offs + 1] = id end end
	local rs = { [811] = 711 }
	function A.C4:GetDeviceVariable(dev, var) if (var == 1000) then return tostring(rs[dev] or 0) end end
	local consWas, devsWas = A.Agent.consumers, A.Agent.devs
	A.Agent.consumers = { [801] = { label = 'Echo C', np = true, src = 711, room = 811 } }
	A.Agent.devs = { ['Echo C'] = { label = 'Echo C', serial = 'EC', deviceType = 'TC' } }
	local d = A.Agent.devs['Echo C']
	A.Agent.roomWatch, A.Agent.movingSince, A.Agent.parkingUntil, A.Agent.resumeWait = {}, nil, nil, {}
	local t = 500000
	-- after an init, a room on with nothing playing: off after the 30 s grace
	d.npState = 'PAUSED'
	A.Agent.roomCleanup(t) A.Agent.roomCleanup(t + 20)
	check(#offs == 0, 'room cleanup: nothing within the 30 s grace')
	A.Agent.roomCleanup(t + 31)
	check(#offs == 1 and offs[1] == 811, 'room cleanup: after an init, a room on an Echo Device source not seen playing is turned off')
	-- playing, then paused by a person: stays on
	offs = {} A.Agent.roomWatch = {}
	d.npState = 'PLAYING' A.Agent.roomCleanup(t + 100)
	d.npState = 'PAUSED' A.Agent.roomCleanup(t + 110) A.Agent.roomCleanup(t + 300)
	check(#offs == 0, 'room cleanup: music paused after playing in that room -> room stays on')
	-- the music ends: off after the grace
	d.npState = nil A.Agent.roomCleanup(t + 310) A.Agent.roomCleanup(t + 345)
	check(#offs == 1, 'room cleanup: music gone -> room turned off after the grace')
	-- a room on another source is never touched
	offs = {} A.Agent.roomWatch = {}
	rs[811] = 999
	A.Agent.roomCleanup(t + 400) A.Agent.roomCleanup(t + 500)
	check(#offs == 0, 'room cleanup: a room on another source is never touched')
	-- nothing during a move
	rs[811] = 711 A.Agent.roomWatch = {}
	A.Agent.movingSince = t + 600
	A.Agent.roomCleanup(t + 601) A.Agent.roomCleanup(t + 615)
	check(#offs == 0, 'room cleanup: nothing during a move')
	-- an Echo Device in Volume Only (no playing state): never touched
	A.Agent.movingSince = nil A.Agent.roomWatch = {}
	A.Agent.consumers[801].np = false
	d.npState = nil
	A.Agent.roomCleanup(t + 700) A.Agent.roomCleanup(t + 800)
	check(#offs == 0, 'room cleanup: an Echo Device in Volume Only is never touched')
	-- a room paused on an old session while the source's Echo plays something else: a leftover, off
	A.Agent.consumers[801].np = true
	A.Agent.consumers[802] = { label = 'Echo D', np = true, src = 712, room = 812 }
	A.Agent.devs['Echo D'] = { label = 'Echo D', serial = 'ED', deviceType = 'TD' }
	local dd = A.Agent.devs['Echo D']
	rs[811], rs[812] = 711, 711
	offs = {} A.Agent.roomWatch = {}
	d.npState, d.npTask, dd.npState, dd.npTask = 'PLAYING', 'T1', 'PLAYING', 'T1'
	A.Agent.roomCleanup(t + 900)
	d.npState, dd.npState = 'PAUSED', 'PAUSED'
	A.Agent.roomCleanup(t + 910) A.Agent.roomCleanup(t + 960)
	check(#offs == 0, 'room cleanup: both rooms paused on the same session (a person\'s pause) -> both stay on')
	d.npState, d.npTask = 'PLAYING', 'T2'
	A.Agent.roomCleanup(t + 970) A.Agent.roomCleanup(t + 1005)
	check(#offs == 1 and offs[1] == 812, 'room cleanup: the source\'s Echo plays new music, this room\'s Echo is paused on the old session -> leftover, turned off')
	-- a pause from our own failed move is not a person's pause
	offs = {} A.Agent.roomWatch = {}
	d.npState, d.npTask, dd.npState, dd.npTask = 'PLAYING', 'T3', 'PLAYING', 'T3'
	A.Agent.roomCleanup(t + 1100)
	d.npState, dd.npState = 'PAUSED', 'PAUSED'
	A.Agent.failedTasks = { T3 = t + 1101 }
	A.Agent.roomCleanup(t + 1110) A.Agent.roomCleanup(t + 1145)
	check(#offs == 2, 'room cleanup: music paused by our own failed move -> rooms turned off (not kept as a person\'s pause)')
	A.Agent.failedTasks = {}
	-- paused timer: two rooms on one source, timers 0 and 5 min -> both off after 5 min
	offs = {} A.Agent.roomWatch = {} A.Agent.pausedSince = {}
	A.Agent.consumers[801].pauseOff, A.Agent.consumers[802].pauseOff = 0, 5
	d.npState, d.npTask, dd.npState, dd.npTask = 'PLAYING', 'T4', 'PLAYING', 'T4'
	A.Agent.roomCleanup(t + 2000)
	d.npState, dd.npState = 'PAUSED', 'PAUSED'
	A.Agent.roomCleanup(t + 2010) A.Agent.roomCleanup(t + 2200)
	check(#offs == 0, 'paused timer: nothing before the shortest timer')
	A.Agent.roomCleanup(t + 2311)
	check(#offs == 2, 'paused timer: rooms playing together all go off on the shortest timer (5 min), also the room set to 0')
	-- every room set to 0: never
	offs = {} A.Agent.roomWatch = {} A.Agent.pausedSince = {}
	A.Agent.consumers[802].pauseOff = 0
	d.npState, dd.npState = 'PLAYING', 'PLAYING'
	A.Agent.roomCleanup(t + 3000)
	d.npState, dd.npState = 'PAUSED', 'PAUSED'
	A.Agent.roomCleanup(t + 3010) A.Agent.roomCleanup(t + 9000)
	check(#offs == 0, 'paused timer: 0 on every room -> never turned off')
	-- playing again resets the timer
	offs = {} A.Agent.roomWatch = {} A.Agent.pausedSince = {}
	A.Agent.consumers[801].pauseOff = 10
	d.npState, dd.npState = 'PLAYING', 'PLAYING' A.Agent.roomCleanup(t + 10000)
	d.npState, dd.npState = 'PAUSED', 'PAUSED' A.Agent.roomCleanup(t + 10010) A.Agent.roomCleanup(t + 10500)
	d.npState, dd.npState = 'PLAYING', 'PLAYING' A.Agent.roomCleanup(t + 10550)
	d.npState, dd.npState = 'PAUSED', 'PAUSED' A.Agent.roomCleanup(t + 10560) A.Agent.roomCleanup(t + 11000)
	check(#offs == 0, 'paused timer: playing again starts the timer over')
	A.Agent.roomCleanup(t + 11161)
	check(#offs == 2, 'paused timer: 10 min after the last pause both rooms go off')
	A.Agent.pausedSince = {}
	A.Agent.consumers[802], A.Agent.devs['Echo D'] = nil, nil
	d.npTask = nil
	A.Agent.movingSince = nil
	A.Agent.consumers, A.Agent.devs, A.Agent.roomWatch = consWas, devsWas, {}
	A.C4.SendToDevice, A.C4.GetDeviceVariable = sendWas, gdvWas
end
-------------------------------------------------------------------------------
-- Group changes: one at a time, failed moves recovered, no delete mid-change
-------------------------------------------------------------------------------
do
	local A = agent
	local nowWas = A.Agent.npCheckNow
	A.Agent.npCheckNow = function(cb) if (cb) then cb() end end
	A.Agent.change = { pending = {} }
	A.Agent.np.at = A.Agent.np.at or 1
	-- where the music is now, as a move target
	A.Agent.clusters = { OLD = { serial = 'OLD', deviceType = 'TG', task = 'TQ', state = 'PLAYING', members = { { serial = 'E1', deviceType = 'T1' }, { serial = 'E2', deviceType = 'T2' } }, listed = { OLD = true } } }
	local from = A.Agent.sessionTarget('TQ')
	check(from and from.serial == 'OLD' and #from.members == 2, 'failed move: the group the session plays on is recorded before the move')
	-- target not listed with the music -> put back where it was
	local sent = {}
	local function castFn(t, cb) sent[#sent + 1] = t.serial if (cb) then cb(false) end end
	A.Agent.recoverMove('TQ', { serial = 'NEW', label = 'New' }, from, nil, castFn, function() end)
	advance(3100)
	check(#sent == 1 and sent[1] == 'OLD', 'failed move: target not listed with the session -> the music is put back on the group it was on')
	check(A.Agent.failedTasks.TQ ~= nil and A.Agent.groupHeld('NEW'), 'failed move: the session is marked as paused by us, and the target group is held from deletion')
	-- target listed with the music -> one retry, then put back when the retry fails
	sent = {}
	A.Agent.clusters.OLD.listed.NEW = true
	A.Agent.recoverMove('TQ', { serial = 'NEW', label = 'New' }, from, nil, castFn, function() end)
	advance(3100)
	check(#sent == 2 and sent[1] == 'NEW' and sent[2] == 'OLD', 'failed move: target listed with the session -> one retry, then put back if it fails')
	-- the session's own group is never deleted
	A.Agent.groupHold = {}
	check(A.Agent.groupHeld('OLD') and not A.Agent.groupHeld('NEW'), 'delete guard: the group a session plays on is held; others are not')
	-- one change at a time: adds while busy wait, newest set only, run once
	local runs = {}
	local addWas = A.Agent.addRooms
	A.Agent.beginChange('room added')
	check(A.Agent.queueChange('join', 900, { [901] = true }) and A.Agent.queueChange('join', 900, { [902] = true }), 'queue: rooms added while a change runs wait')
	check(A.Agent.queueChange('off', 900), 'queue: a room off while a change runs waits')
	A.Agent.addRooms = function(lid, adding) runs[#runs + 1] = { lid, adding } end
	A.Agent.endChange('settled')
	advance(600)
	check(#runs == 1 and runs[1][1] == 900 and runs[1][2][901] and runs[1][2][902], 'queue: after it settles, one move for every room added meanwhile')
	-- every room off drops what waits
	A.Agent.beginChange('room added')
	A.Agent.queueChange('join', 900, { [903] = true })
	A.Agent.dropPending('every room off')
	A.Agent.endChange('settled')
	runs = {}
	advance(600)
	check(#runs == 0, 'queue: every room off drops the waiting changes')
	-- nothing before the first read after a start
	A.Agent.np.at = nil
	check(A.Agent.queueChange('join', 900, { [904] = true }), 'queue: after an init nothing is sent before the first read')
	A.Agent.np.at = 1
	A.Agent.runPending()
	check(#runs == 1, 'queue: the waiting add runs after the first read')
	A.Agent.addRooms = addWas
	-- settled = the session on exactly the target's Echos
	A.Agent.beginChange('room added')
	A.Agent.clusters = { NEW = { serial = 'NEW', task = 'TS', state = 'PLAYING', members = { { serial = 'E1' }, { serial = 'E2' } }, listed = { NEW = true } } }
	A.Agent.settle('TS', { serial = 'NEW', members = { { serial = 'E1' }, { serial = 'E2' } } })
	advance(1600)
	check(not A.Agent.changeBusy() and string.find(A.Agent.change.lastSettle or '', 'settled', 1, true), 'queue: a read with the session on exactly the wanted Echos ends the change')
	A.Agent.beginChange('room added')
	A.Agent.clusters.NEW.members[3] = { serial = 'E9' }
	A.Agent.settle('TS', { serial = 'NEW', members = { { serial = 'E1' }, { serial = 'E2' } } })
	advance(1600)
	check(A.Agent.changeBusy(), 'queue: an extra Echo in the session (Amazon added one) is not settled')
	advance(25000)
	check(not A.Agent.changeBusy() and string.find(A.Agent.change.lastSettle or '', 'not confirmed', 1, true), 'queue: never settled -> released after its checks, reported not confirmed')
	-- an Echo that was not asked for turns up (Amazon added one): a failed move, put back
	local putBack = 0
	A.Agent.beginChange('room added')
	A.Agent.settle('TS', { serial = 'NEW', members = { { serial = 'E1' }, { serial = 'E2' } } }, function() putBack = putBack + 1 end)
	advance(6000)
	check(putBack == 1 and A.Agent.failedTasks.TS ~= nil, 'right group: an extra Echo in the session on two reads -> treated as a failed move, put back once')
	A.Agent.endChange('test')
	-- the new group is checked: Amazon must list it with exactly the wanted Echos
	local body = '{"targetList":[{"endpoint":{"id":{"deviceSerialNumber":"C5"},"memberList":[{"deviceSerialNumber":"E1"},{"deviceSerialNumber":"E2"},{"deviceSerialNumber":"E9"}]}}]}'
	local list = A.Agent.listedMembers(body, 'C5')
	check(list and #list == 3 and not A.Agent.sameMembers(list, { { serial = 'E1' }, { serial = 'E2' } }) and A.Agent.sameMembers({ 'E2', 'E1' }, { { serial = 'E1' }, { serial = 'E2' } }), 'right group: a listed group is compared Echo by Echo with the wanted ones')
	local getWas, res = A.AlexaApi.get, nil
	A.AlexaApi.get = function(path, cb) cb(200, body) end
	A.Agent.waitListed('TS', { serial = 'APP', deviceType = 'A' }, 'C5', function(found, tries, wrong) res = { found, wrong } end, { { serial = 'E1' }, { serial = 'E2' } })
	check(res and res[1] == false and res[2] == true, 'right group: listed with other Echos than asked for -> no move')
	res = nil
	A.Agent.waitListed('TS', { serial = 'APP', deviceType = 'A' }, 'C5', function(found, tries, wrong) res = { found, wrong } end, { { serial = 'E1' }, { serial = 'E2' }, { serial = 'E9' } })
	check(res and res[1] == true, 'right group: listed with exactly the wanted Echos -> move')
	A.AlexaApi.get = getWas
	advance(13000)
	-- a C4 group is not deleted while a change runs
	A.Agent.beginChange('room added')
	check(A.Agent.changeBusy(), 'delete guard: change running (the grown-group delete waits)')
	A.Agent.endChange('settled')
	A.Agent.npCheckNow = nowWas
	A.Agent.clusters, A.Agent.groupHold, A.Agent.failedTasks, A.Agent.change = {}, {}, {}, { pending = {} }
	advance(1000)
end
-------------------------------------------------------------------------------
-- Playback gaps are recorded for the report
-------------------------------------------------------------------------------
do
	local A = agent
	A.Agent.gaps, A.Agent.gapState = {}, {}
	local function cl(state, serials) local m = {} for _, x in ipairs(serials) do m[#m + 1] = { serial = x } end return { G = { members = m, state = state, task = 'TG1' } } end
	A.Agent.gapTrack(cl('PLAYING', { 'E1', 'E2' }), { TG1 = 'Song A' }, 1000)
	A.Agent.gapTrack(cl('PAUSED', { 'E1', 'E2' }), { TG1 = 'Song A' }, 1008)
	check(#A.Agent.gaps == 0 and A.Agent.gapState.TG1.gap ~= nil and string.find(A.AgentReport(), 'stopped now since', 1, true) ~= nil, 'gaps: a stop is shown as stopped now until it plays again')
	A.Agent.gapTrack(cl('PLAYING', { 'E1', 'E2', 'E3' }), { TG1 = 'Song B' }, 1025)
	local g = A.Agent.gaps[1] or ''
	check(#A.Agent.gaps == 1 and string.find(g, 'gap 17 s', 1, true) and string.find(g, '"Song A" -> "Song B"', 1, true) and string.find(g, 'PAUSED', 1, true), 'gaps: a stop and restart is recorded with its length, state and tracks before and after')
	check(string.find(g, 'online', 1, true) ~= nil, 'gaps: the online status of the Echos is recorded')
	A.Agent.gaps, A.Agent.gapState = {}, {}
end
-------------------------------------------------------------------------------
-- Resume after a dropout
-------------------------------------------------------------------------------
do
	local A = agent
	local sent = {}
	local realCmd = A.AlexaApi.npCommand
	A.AlexaApi.npCommand = function(dev, cmd, done) sent[#sent + 1] = { dev = dev, cmd = cmd } done(200) end
	local realRooms = A.Agent.roomsOnFor
	local roomsOn = 1
	A.Agent.roomsOnFor = function() return roomsOn end
	local function cl(state, serials) local m = {} for _, x in ipairs(serials) do m[#m + 1] = { serial = x } end return { G = { members = m, state = state, task = 'T1', deviceType = 'TG' } } end
	local t = 100000
	local function reset() A.Agent.resume = { seen = {}, pending = nil } A.Agent.controlAt = nil sent = {} end
	A.Properties['Resume Music After Dropout (minutes)'] = '10'
	-- an Echo joins (comes back online) and Amazon pauses: resumed once its Echos are steady
	reset()
	A.Agent.resumeCheck(cl('PLAYING', { 'E1', 'E2' }), false, t)
	A.Agent.resumeCheck(cl('PAUSED', { 'E1', 'E2', 'E3' }), false, t + 8)
	A.Agent.resumeCheck(cl('PAUSED', { 'E1', 'E2', 'E3' }), false, t + 16)
	check(#sent == 0, 'dropout: waits for the Echos to be steady')
	A.Agent.resumeCheck(cl('PAUSED', { 'E1', 'E2', 'E3' }), false, t + 24)
	check(#sent == 1 and sent[1].cmd == 'Play' and sent[1].dev.serial == 'G', 'dropout: Echo came back, music paused -> Play sent once to the group')
	A.Agent.resumeCheck(cl('PAUSED', { 'E1', 'E2', 'E3' }), false, t + 32)
	check(#sent == 1, 'dropout: Play is not repeated')
	-- a pause by voice or in the app (same Echos): left paused
	reset()
	A.Agent.resumeCheck(cl('PLAYING', { 'E1', 'E2' }), false, t)
	for i = 1, 4 do A.Agent.resumeCheck(cl('PAUSED', { 'E1', 'E2' }), false, t + 8 * i) end
	check(#sent == 0, 'dropout: a pause with the same Echos (voice, app) is never resumed')
	-- internet out: our reads failed, then the first good read shows it paused
	reset()
	A.Agent.resumeCheck(cl('PLAYING', { 'E1', 'E2' }), false, t)
	A.Agent.resumeCheck(cl('PAUSED', { 'E1', 'E2' }), true, t + 120)
	check(#sent == 1, 'dropout: internet back, music paused -> Play sent on the first good read')
	-- Control4 paused it (room off, transport): left paused
	reset()
	A.Agent.resumeCheck(cl('PLAYING', { 'E1', 'E2' }), false, t)
	A.Agent.controlAt = t + 5
	A.Agent.resumeCheck(cl('PAUSED', { 'E1' }), false, t + 8)
	for i = 2, 4 do A.Agent.resumeCheck(cl('PAUSED', { 'E1' }), false, t + 8 * i) end
	check(#sent == 0, 'dropout: a pause right after a Control4 command is never resumed')
	-- no room on: left paused
	reset()
	roomsOn = 0
	A.Agent.resumeCheck(cl('PLAYING', { 'E1', 'E2' }), false, t)
	A.Agent.resumeCheck(cl('PAUSED', { 'E1', 'E2' }), true, t + 60)
	check(#sent == 0, 'dropout: no room on for that music -> not resumed')
	roomsOn = 1
	-- over the time limit
	reset()
	A.Agent.resumeCheck(cl('PLAYING', { 'E1', 'E2' }), false, t)
	A.Agent.resumeCheck(cl('PAUSED', { 'E1', 'E2', 'E3' }), false, t + 8)
	A.Agent.resumeCheck(cl('PAUSED', { 'E1', 'E2' }), false, t + 700)
	A.Agent.resumeCheck(cl('PAUSED', { 'E1', 'E2' }), false, t + 708)
	A.Agent.resumeCheck(cl('PAUSED', { 'E1', 'E2' }), false, t + 716)
	check(#sent == 0, 'dropout: not resumed after the minutes set')
	-- setting 0 = off
	reset()
	A.Properties['Resume Music After Dropout (minutes)'] = '0'
	A.Agent.resumeCheck(cl('PLAYING', { 'E1', 'E2' }), false, t)
	A.Agent.resumeCheck(cl('PAUSED', { 'E1', 'E2' }), true, t + 60)
	check(#sent == 0, 'dropout: setting 0 turns it off')
	A.Properties['Resume Music After Dropout (minutes)'] = '10'
	A.AlexaApi.npCommand, A.Agent.roomsOnFor = realCmd, realRooms
	reset()
end
io.write(string.format('%d passed, %d failed\n', passed, failed))
os.exit(failed == 0 and 0 or 1)

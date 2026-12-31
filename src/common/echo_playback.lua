--[[
	Playback control and now playing for Echo Device (media player proxy).

	Control Mode (property):
	  Volume Only           no transport buttons, no now-playing information and
	                        no now-playing requests to Amazon.
	  Volume and Playback   play / pause / next / previous on the Navigator's
	                        transport bar (only the buttons that do something
	                        right now), and title, artist, album and cover art.

	Navigator side (media player proxy):
	  GetDashboard            -> SEND_EVENT DashboardChanged {Items}
	  PLAY, PAUSE, PLAYPAUSE, SKIP_FWD, SKIP_REV, STOP -> Alexa transport command
	  now playing             -> UPDATE_MEDIA_INFO {TITLE, ARTIST, ALBUM, IMAGEURL} to the proxy,
	                             and to each room where the Echo is the selected source
	                             and SEND_EVENT ProgressChanged {length, offset, label}
	  every request with NAVID and SEQ gets a DATA_RECEIVED answer.

	Amazon side, through the Alexa Account Agent (one request queue):
	  AlexaLink.npRead (now playing), AlexaLink.npCommand (transport).
	Reads every 10 s while playing, every 60 s otherwise, once right after a
	command, and back off (up to 5 minutes) when Amazon limits or fails them.

	EchoPlayback.setup{ binding, mode(), linked(), log(msg), room(), source() }
	room() = the driver's room, source() = the media player proxy's device id.
]]

EchoPlayback = EchoPlayback or { np = nil, items = nil, media = nil }

local P = EchoPlayback

function AlexaNowMsLocal()
	local ms
	pcall(function() ms = tonumber(C4:GetTime()) end)
	return ms or (os.time() * 1000)
end
local FAST_MS, SLOW_MS, MAX_MS = 10000, 60000, 300000
local AFTER_COMMAND_MS = 1500

local function log(fmt, ...)
	if (P.cfg and P.cfg.log) then
		local ok, msg = pcall(string.format, fmt, ...)
		pcall(P.cfg.log, ok and msg or tostring(fmt))
	end
end

function P.playbackOn()
	return P.cfg ~= nil and P.cfg.mode() == 'Volume and Playback'
end

local function xmlEscape(s)
	s = tostring(s or '')
	s = string.gsub(s, '&', '&amp;')
	s = string.gsub(s, '<', '&lt;')
	s = string.gsub(s, '>', '&gt;')
	s = string.gsub(s, '"', '&quot;')
	return s
end

local function tags(list)
	local out = {}
	for _, kv in ipairs(list) do
		out[#out + 1] = '<' .. kv[1] .. '>' .. xmlEscape(kv[2]) .. '</' .. kv[1] .. '>'
	end
	return table.concat(out)
end

local function sendEvent(name, data)
	pcall(function()
		C4:SendToProxy(P.cfg.binding, 'SEND_EVENT', { NAME = name, EVTARGS = data }, 'COMMAND')
	end)
end

local function clock(sec)
	sec = math.max(0, math.floor(sec or 0))
	return string.format('%d:%02d', math.floor(sec / 60), sec % 60)
end

-- Transport bar: only buttons that do something now.
function P.dashboardItems()
	local np = P.np
	if (not P.playbackOn() or np == nil or np.state == nil or np.state == '') then return '' end
	local items = {}
	if (np.previous) then items[#items + 1] = 'SkipRev' end
	if (np.playPause ~= false) then
		items[#items + 1] = (np.state == 'PLAYING') and 'Pause' or 'Play'
	end
	if (np.next) then items[#items + 1] = 'SkipFwd' end
	return table.concat(items, ' ')
end

function P.updateDashboard(force)
	local items = P.dashboardItems()
	if (not force and items == P.items) then return end
	P.items = items
	sendEvent('DashboardChanged', tags({ { 'Items', items } }))
end

function P.updateMedia(force)
	local np = P.playbackOn() and P.np or nil
	local playing = np and np.state ~= nil and np.state ~= ''
	local m = {
		TITLE = playing and (np.title or '') or '',
		ARTIST = playing and (np.artist or '') or '',
		ALBUM = playing and (np.album or '') or '',
		GENRE = '',
		IMAGEURL = playing and (np.art or '') or '',
	}
	local key = m.TITLE .. '\1' .. m.ARTIST .. '\1' .. m.ALBUM .. '\1' .. m.IMAGEURL
	if (not force and key == P.media) then return end
	P.media = key
	pcall(function() C4:SendToProxy(P.cfg.binding, 'UPDATE_MEDIA_INFO', m, 'COMMAND', true) end)
	-- the room's media bar, in each room where the Echo is the selected source
	local r = {
		LINE1 = m.TITLE, LINE2 = m.ARTIST, LINE3 = m.ALBUM, LINE4 = '',
		TITLE = m.TITLE, ARTIST = m.ARTIST, ALBUM = m.ALBUM, IMAGEURL = m.IMAGEURL,
		MEDIATYPE = 'song', MERGE = 'False',
	}
	for roomId in pairs(P.selectedRooms()) do
		pcall(function() C4:SendToDevice(roomId, 'UPDATE_MEDIA_INFO', r) end)
	end
end

-- Rooms where this Echo is the selected source: from DEVICE_SELECTED, and the
-- driver's own room when its current selection is the Echo (after a restart).
function P.selectedRooms()
	local out = {}
	for id in pairs(P.rooms or {}) do out[id] = true end
	pcall(function()
		local room = P.cfg.room and P.cfg.room()
		local src = P.cfg.source and P.cfg.source()
		if (room and src and tonumber(C4:GetDeviceVariable(room, 1000)) == src) then out[room] = true end
	end)
	return out
end

function P.updateProgress()
	local np = P.playbackOn() and P.np or nil
	if (np == nil or not np.length or np.length <= 0) then
		sendEvent('ProgressChanged', tags({ { 'length', 0 }, { 'offset', 0 }, { 'label', '' } }))
		return
	end
	local len = math.floor(np.length / 1000)
	local pos = math.floor((np.position or 0) / 1000)
	if (np.state == 'PLAYING' and np.at) then pos = pos + (os.time() - np.at) end
	pos = math.min(pos, len)
	sendEvent('ProgressChanged', tags({ { 'length', len }, { 'offset', pos },
		{ 'label', clock(pos) .. ' / -' .. clock(len - pos) } }))
end

function P.refreshUi(force)
	P.updateMedia(force)
	P.updateDashboard(force)
	P.updateProgress()
end

-- One now-playing read. done() optional.
function P.read(done)
	if (not P.playbackOn() or not P.cfg.linked()) then if (done) then done() end return end
	if (P.reading) then if (done) then done() end return end
	P.reading = true
	AlexaLink.npRead(function(p)
		P.reading = false
		P.lastCode = p and tonumber(p.CODE) or nil
		if (p and P.lastCode == 200) then
			P.failures = 0
			local np = { state = p.STATE or '' }
			if (np.state ~= '') then
				np.title, np.artist, np.album = p.TITLE, p.ARTIST, p.ALBUM
				np.art, np.provider = p.ART, p.PROVIDER
				np.length, np.position, np.at = tonumber(p.LENGTH), tonumber(p.POSITION), os.time()
				np.next, np.previous = (p.NEXT == 'True'), (p.PREVIOUS == 'True')
				np.playPause = (p.PLAYPAUSE ~= 'False')
			end
			P.np = np
			P.readAt = os.time()
			P.refreshUi(false)
		else
			P.failures = (P.failures or 0) + 1
			P.retryMs = p and tonumber(p.RETRY_MS) or nil
			log('now playing read failed (HTTP %s)', tostring(p and p.CODE))
		end
		if (done) then pcall(done) end
	end)
end

function P.nextDelay()
	if (P.failures and P.failures > 0) then
		local d = math.min(MAX_MS, SLOW_MS * (2 ^ (P.failures - 1)))
		if (P.retryMs and P.retryMs > d) then d = math.min(MAX_MS, P.retryMs) end
		return d
	end
	if (P.np and P.np.state == 'PLAYING') then return FAST_MS end
	return SLOW_MS
end

function P.schedule(ms)
	if (P.timer) then P.timer:Cancel() P.timer = nil end
	if (not P.playbackOn()) then return end
	P.timer = C4:SetTimer(ms or P.nextDelay(), function()
		P.timer = nil
		P.read(function() P.schedule() end)
	end)
end

function P.start()
	if (P.playbackOn()) then P.schedule(2000) end
end

-- Control Mode changed (or set at start-up).
function P.modeChanged()
	if (P.playbackOn()) then
		P.failures = 0
		P.schedule(500)
	else
		if (P.timer) then P.timer:Cancel() P.timer = nil end
		P.np = nil
	end
	P.refreshUi(true)
end

local COMMANDS = { PLAY = 'Play', PAUSE = 'Pause', STOP = 'Pause', SKIP_FWD = 'Next', SKIP_REV = 'Previous' }

-- A transport command: Play, Pause, Next or Previous. done(code) optional.
function P.command(cmd, done)
	if (not P.playbackOn()) then
		log('playback command ignored (Control Mode is Volume Only)')
		if (done) then done(nil) end
		return
	end
	local t0 = AlexaNowMsLocal()
	AlexaLink.npCommand(cmd, function(code, retryMs, info)
		info = info or {}
		P.lastCommand = string.format('%s -> HTTP %s, to %s, %d ms in all (queue %s ms, Amazon %s ms)', cmd, tostring(code),
			tostring(info.to or '?'), AlexaNowMsLocal() - t0, tostring(info.wait or '?'), tostring(info.amazon or '?'))
		if (code and code >= 200 and code < 300 and P.np) then
			if (cmd == 'Play') then P.np.state = 'PLAYING' elseif (cmd == 'Pause') then P.np.state = 'PAUSED' end
			P.updateDashboard(false)
		end
		P.schedule(AFTER_COMMAND_MS)
		if (done) then pcall(done, code) end
	end)
end

-- Commands from the media player proxy. Returns true when handled.
function P.received(cmd, params)
	params = params or {}
	local handled = true
	if (cmd == 'GetDashboard' or cmd == 'GetQueue') then
		P.updateDashboard(true)
		P.updateProgress()
	elseif (cmd == 'DEVICE_SELECTED' or cmd == 'SELECT_SOURCE') then
		local room = tonumber(params.ROOM_ID or params.ROOMID)
		if (room) then P.rooms = P.rooms or {} P.rooms[room] = true end
		P.refreshUi(true)
		if (P.playbackOn()) then P.schedule(500) end
	elseif (cmd == 'DEVICE_DESELECTED') then
		-- nothing to stop: the Echo keeps its own playback
		local room = tonumber(params.ROOM_ID or params.ROOMID)
		if (room and P.rooms) then P.rooms[room] = nil end
	elseif (COMMANDS[cmd]) then
		P.command(COMMANDS[cmd])
	elseif (cmd == 'PLAYPAUSE') then
		P.command((P.np and P.np.state == 'PLAYING') and 'Pause' or 'Play')
	else
		handled = false
	end
	if (params.NAVID and params.SEQ) then
		pcall(function()
			C4:SendToProxy(P.cfg.binding, 'DATA_RECEIVED', { NAVID = params.NAVID, SEQ = params.SEQ, DATA = '' })
		end)
	end
	return handled
end

function P.report()
	local np = P.np
	local lines = {
		'Control Mode    : ' .. tostring(P.cfg and P.cfg.mode()),
		'Now playing     : ' .. ((np and np.state and np.state ~= '') and string.format('%s - %s / %s / %s (%s)',
			np.state, tostring(np.title), tostring(np.artist), tostring(np.album), tostring(np.provider)) or 'nothing'),
		'Buttons shown   : ' .. tostring(P.items or ''),
		'Cover art       : ' .. ((np and np.art and np.art ~= '') and 'yes' or 'no'),
		'Last read       : ' .. (P.readAt and os.date('%H:%M:%S', P.readAt) or 'never') .. ' (HTTP ' .. tostring(P.lastCode) .. ')',
		'Read failures   : ' .. tostring(P.failures or 0),
		'Last command    : ' .. tostring(P.lastCommand or 'none'),
	}
	return table.concat(lines, '\n')
end

function P.setup(cfg)
	P.cfg = cfg
end

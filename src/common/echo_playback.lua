--[[
	Playback control, now playing, browsing and room behaviour for Echo Device
	(media service proxy).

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
	                             and SEND_EVENT ProgressChanged {length, offset, label}
	  every request with NAVID and SEQ gets a DATA_RECEIVED answer.

	Amazon side, through the Alexa Account Agent (one request queue):
	  AlexaLink.npRead (now playing), AlexaLink.npCommand (transport).
	Reads every 10 s while playing, every 60 s otherwise, once right after a
	command, and back off (up to 5 minutes) when Amazon limits or fails them.

	Browsing (For You tab): Browse / SelectItem from the Navigator, answered
	later with DATA_RECEIVED {NAVID, SEQ, DATA} once the agent has the list.

	Room behaviour (Volume and Playback only), watching the room's selected
	device (room variable 1000):
	  Room Follows Echo     the Echo starts playing by voice or the app and the
	                        room is off: the room turns on with Echo Device.
	                        A room already on another source is left alone.
	  When Room Turns Off   Stop Music: pause the music (the whole speaker group
	                        when the Echo plays in one) and send the Echo home.
	  When Room Turns On    Resume Music: play; when nothing can resume, start
	                        the first Recently Played item.

	EchoPlayback.setup{ binding, mode(), linked(), log(msg), room(), source(), setting(name) }
	room() = the driver's room, source() = the source proxy's device id.
]]

EchoPlayback = EchoPlayback or { np = nil, items = nil, media = nil }

local P = EchoPlayback

function AlexaNowMsLocal()
	local ms
	pcall(function() ms = tonumber(C4:GetTime()) end)
	return ms or (os.time() * 1000)
end
local FAST_MS, SLOW_MS, FOLLOW_MS, MAX_MS = 10000, 60000, 30000, 300000
local QUIET_AFTER_STOP_S = 30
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

local function setting(name)
	local v
	if (P.cfg and P.cfg.setting) then pcall(function() v = P.cfg.setting(name) end) end
	return v
end
P.setting = setting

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

-- Image addresses: Amazon's can hold '+' and commas (crop settings), which
-- the media information does not carry well; send them percent-encoded.
function P.safeUrl(u)
	u = tostring(u or '')
	return (string.gsub(u, '[^%w%-%._~:/%%%?=&]', function(c) return string.format('%%%02X', string.byte(c)) end))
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

-- Now Playing shows the cover only when IMAGEURL is the Base64 of the address
-- (plain addresses showed nothing; checked with the Album Art Test).
function P.artUrl(u)
	u = tostring(u or '')
	if (u == '') then return '' end
	local enc = P.safeUrl(u)
	local ok, b64 = pcall(function() return C4:Base64Encode(enc) end)
	if (ok and type(b64) == 'string' and b64 ~= '') then return b64 end
	return enc
end

function P.updateMedia(force)
	if (P.artTesting) then return end
	local np = P.playbackOn() and P.np or nil
	local playing = np and np.state ~= nil and np.state ~= ''
	local m = {
		TITLE = playing and (np.title or '') or '',
		ARTIST = playing and (np.artist or '') or '',
		ALBUM = playing and (np.album or '') or '',
		GENRE = '',
		IMAGEURL = playing and P.artUrl((np.art and np.art ~= '') and np.art or P.defaultIcon({ title = np.provider or '' })) or '',
	}
	local key = m.TITLE .. '\1' .. m.ARTIST .. '\1' .. m.ALBUM .. '\1' .. m.IMAGEURL
	if (not force and key == P.media) then return end
	P.media = key
	pcall(function() C4:SendToProxy(P.cfg.binding, 'UPDATE_MEDIA_INFO', m, 'COMMAND', true) end)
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

-- Now Playing screen: the current track as a one-item queue.
function P.updateQueue()
	if (P.artTesting) then return end
	local np = P.playbackOn() and P.np or nil
	local list = ''
	if (np and np.state and np.state ~= '' and np.title) then
		local item = { { 'title', np.title }, { 'subtitle', np.artist or '' } }
		local art = (np.art and np.art ~= '') and np.art or P.defaultIcon({ title = np.provider or '' })
		list = '<item>' .. tags(item) .. '<image_list width="300" height="300">' .. xmlEscape(P.safeUrl(art)) .. '</image_list></item>'
	end
	sendEvent('QueueChanged', '<List>' .. list .. '</List><NowPlayingIndex>0</NowPlayingIndex><NowPlaying></NowPlaying>')
end

function P.refreshUi(force)
	local before = P.media
	P.updateMedia(force)
	if (force or P.media ~= before) then P.updateQueue() end
	P.updateDashboard(force)
	P.updateProgress()
end

-- A now-playing answer from the agent (read or push) with CODE 200.
function P.apply(p)
	P.failures = 0
	local np = { state = p.STATE or '' }
	if (np.state ~= '') then
		np.title, np.artist, np.album = p.TITLE, p.ARTIST, p.ALBUM
		np.art, np.provider = p.ART, p.PROVIDER
		np.length, np.position, np.at = tonumber(p.LENGTH), tonumber(p.POSITION), os.time()
		np.next, np.previous = (p.NEXT == 'True'), (p.PREVIOUS == 'True')
		np.playPause = (p.PLAYPAUSE ~= 'False')
	end
	local was = P.np
	P.np = np
	P.readAt = os.time()
	P.refreshUi(false)
	if (was ~= nil and was.state ~= 'PLAYING' and np.state == 'PLAYING') then pcall(P.follow) end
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
			P.apply(p)
		else
			P.failures = (P.failures or 0) + 1
			P.retryMs = p and tonumber(p.RETRY_MS) or nil
			log('now playing read failed (HTTP %s)', tostring(p and p.CODE))
		end
		if (done) then pcall(done) end
	end)
end

-- Now playing pushed by the agent's shared check (about every 8 s for all
-- Echos with one request). While pushes arrive, this driver's own reads slow down.
P.PUSH_FRESH_S = 45
function P.pushed(p)
	if (not P.playbackOn()) then return end
	P.pushes = (P.pushes or 0) + 1
	if (tonumber(p.CODE) ~= 200) then return end
	P.pushAt = os.time()
	P.lastCode = 200
	P.apply(p)
end

function P.pushActive()
	return P.pushAt ~= nil and (os.time() - P.pushAt) <= P.PUSH_FRESH_S
end

function P.nextDelay()
	if (P.pushActive()) then return SLOW_MS end -- the agent's pushes keep it current
	if (P.failures and P.failures > 0) then
		local d = math.min(MAX_MS, SLOW_MS * (2 ^ (P.failures - 1)))
		if (P.retryMs and P.retryMs > d) then d = math.min(MAX_MS, P.retryMs) end
		return d
	end
	if (P.np and P.np.state == 'PLAYING') then return FAST_MS end
	if (setting('Room Follows Echo') == 'On') then return FOLLOW_MS end
	return SLOW_MS
end

function P.schedule(ms)
	if (P.timer) then P.timer:Cancel() P.timer = nil end
	if (not P.playbackOn()) then return end
	P.timer = C4:SetTimer(ms or P.nextDelay(), function()
		P.timer = nil
		if (P.pushActive() and ms == nil) then P.schedule() return end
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
local function ok2xx(code) return code ~= nil and code >= 200 and code < 300 end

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

--------------------------------------------------------------------------------
-- Room behaviour
--------------------------------------------------------------------------------

local function roomSelected(room)
	local v
	pcall(function() v = tonumber(C4:GetDeviceVariable(room, 1000)) end)
	return v
end

-- Watch the driver's room's selected device (called at start-up and when
-- bindings change). OnWatchedVariableChanged goes to P.roomVariable.
function P.roomWatch()
	local room = P.cfg.room and P.cfg.room()
	if (room == nil or room == P.watchedRoom) then return end
	local ok = pcall(function() C4:RegisterVariableListener(room, 1000) end)
	if (ok) then
		P.watchedRoom = room
		P.roomSel = roomSelected(room)
	end
end

function P.note(what)
	P.roomLog = P.roomLog or {}
	table.insert(P.roomLog, 1, os.date('%H:%M:%S') .. ' ' .. tostring(what))
	P.roomLog[6] = nil
	P.lastRoomAction = P.roomLog[1]
	log('room: %s', tostring(what))
end

function P.roomVariable(idDevice, idVariable, value)
	if (tonumber(idDevice) ~= P.watchedRoom or tonumber(idVariable) ~= 1000) then return false end
	local src = P.cfg.source and P.cfg.source()
	local before, now = P.roomSel, tonumber(value)
	P.roomSel = now
	if (src == nil) then return true end
	if (now == src and before ~= src) then
		pcall(P.roomOn, P.watchedRoom)
	elseif (before == src and now ~= src) then
		pcall(P.roomOff, P.watchedRoom, now)
	end
	return true
end

-- The Echo started playing (seen in a read): turn the room on with the Echo
-- when the room is off.
function P.follow()
	if (not P.playbackOn() or setting('Room Follows Echo') ~= 'On') then return end
	if (P.stoppedAt and os.time() - P.stoppedAt < QUIET_AFTER_STOP_S) then return end
	local room = P.cfg.room and P.cfg.room()
	local src = P.cfg.source and P.cfg.source()
	if (room == nil or src == nil) then return end
	local sel = roomSelected(room)
	if (sel == src) then return end
	if (sel ~= nil and sel ~= 0) then P.note('Echo playing; room is on another source, left alone') return end
	P.followedAt = os.time()
	C4:SendToDevice(room, 'SELECT_AUDIO_DEVICE', { deviceid = tostring(src) })
	P.note('Echo started playing; room turned on with Echo Device')
end

-- Start the first Recently Played item. done(code)
function P.playRecent(done)
	AlexaLink.browse('', function(code, sections)
		local folder
		for _, f in ipairs(sections or {}) do
			if (string.find(string.lower(f.title or ''), 'recent', 1, true)) then folder = f break end
		end
		if (folder == nil) then done(code or 404, 'no Recently Played') return end
		AlexaLink.browse(folder.id, function(code2, items)
			for _, it in ipairs(items or {}) do
				if (it.kind == 'play') then
					AlexaLink.playItem(it.id, function(code3) done(code3, it.title) end)
					return
				end
			end
			done(code2 or 404, 'Recently Played is empty')
		end)
	end)
end

-- "HH:MM" (24 h) or "H:MM AM/PM" -> minutes after midnight, or nil.
function P.parseTime(t)
	t = tostring(t or '')
	local h, m = string.match(t, '^%s*(%d%d?):(%d%d)')
	h, m = tonumber(h), tonumber(m)
	if (h == nil or m == nil or m > 59) then return nil end
	local ampm = string.match(string.upper(t), '([AP])%.?M')
	if (ampm == 'P' and h < 12) then h = h + 12 elseif (ampm == 'A' and h == 12) then h = 0 end
	if (h > 23) then return nil end
	return h * 60 + m
end

-- Night mode is on and the time (minutes after midnight, default now) is
-- inside Start..End; a window may cross midnight (22:00 to 07:00).
function P.isNight(now)
	if (setting('Night Mode') ~= 'On') then return false end
	local a, b = P.parseTime(setting('Night Mode Start')), P.parseTime(setting('Night Mode End'))
	if (a == nil or b == nil or a == b) then return false end
	if (now == nil) then local d = os.date('*t') now = d.hour * 60 + d.min end
	if (a < b) then return now >= a and now < b end
	return now >= a or now < b
end

-- Volume to set when the room turns this Echo on, or nil to leave it.
function P.onVolume(now)
	local function level(name)
		local n = tonumber(setting(name))
		if (n == nil) then return nil end
		return math.max(0, math.min(100, math.floor(n)))
	end
	if (P.isNight(now)) then return level('Night Volume'), 'night' end
	if (setting('Set Volume When Room Turns On') == 'On') then return level('Room On Volume'), 'day' end
	return nil
end

function P.roomOn(room)
	P.rooms = P.rooms or {}
	P.rooms[room] = true
	P.refreshUi(true)
	if (P.followedAt and os.time() - P.followedAt < 20) then P.schedule(500) return end -- the Echo turned it on: keep its volume
	local vol, which = P.onVolume()
	if (vol and P.cfg.setVolume) then
		-- volume first, so resumed music never starts loud
		P.cfg.setVolume(vol, function(ok)
			P.note(string.format('room on; %s volume %d%s', which, vol, ok == false and ' (failed)' or ''))
			P.roomResume()
		end)
		return
	end
	P.roomResume()
end

function P.roomResume()
	if (not P.playbackOn()) then return end
	if (setting('When Room Turns On') ~= 'Resume Music') then P.schedule(500) return end
	P.read(function()
		if (P.np and P.np.state == 'PLAYING') then P.note('room on; already playing') P.schedule() return end
		P.command('Play', function(code)
			if (ok2xx(code)) then P.note('room on; resumed (HTTP ' .. tostring(code) .. ')') return end
			P.playRecent(function(c, what)
				P.note(string.format('room on; nothing to resume (HTTP %s), Recently Played: %s (HTTP %s)', tostring(code), tostring(what), tostring(c)))
				P.schedule(2000)
			end)
		end)
	end)
end

function P.roomOff(room, now)
	if (P.rooms) then P.rooms[room] = nil end
	if (not P.playbackOn()) then return end
	if (setting('When Room Turns Off') ~= 'Stop Music (Whole Speaker Group)') then return end
	if (P.np == nil or P.np.state ~= 'PLAYING') then P.note('room off; nothing playing') return end
	P.stoppedAt = os.time()
	P.command('Pause', function(code)
		AlexaLink.npCommand('Stop', function(code2, _, info)
			P.note(string.format('room off; paused (HTTP %s), stop (HTTP %s), go home (HTTP %s)', tostring(code), tostring(code2),
				tostring(info and info.home)))
			P.schedule(2000)
		end)
	end)
end

--------------------------------------------------------------------------------
-- Browsing (For You)
--------------------------------------------------------------------------------

local function parseArgs(xml)
	local a = {}
	for k, v in string.gmatch(tostring(xml or ''), '<arg name="([^"]+)">(.-)</arg>') do a[k] = v end
	return a
end

local function reply(params, data, err)
	pcall(function()
		C4:SendToProxy(P.cfg.binding, 'DATA_RECEIVED', { NAVID = params.NAVID, SEQ = params.SEQ, DATA = data or '', ERROR = err })
	end)
end

local function header(text)
	return '<item>' .. tags({ { 'title', text }, { 'isHeader', 'true' } }) .. '</item>'
end

-- Default pictures (www/icons/browse in this driver's repo) for rows and Now
-- Playing when Amazon gives no cover.
P.ICON_BASE = 'https://raw.githubusercontent.com/theoryav/control4-echo-show/main/src/device/www/icons/browse/'
P.BRANDS = { -- text in a row's title, subtitle or the service name -> picture
	{ 'amazon music', 'amazon_music' }, { 'prime music', 'amazon_music' }, { 'spotify', 'spotify' },
	{ 'iheart', 'iheartradio' }, { 'audible', 'audible' }, { 'apple music', 'apple_music' },
	{ 'tunein', 'tunein' }, { 'sirius', 'siriusxm' }, { 'pandora', 'pandora' }, { 'deezer', 'deezer' },
	{ 'tidal', 'tidal' },
}
function P.defaultIcon(it)
	local t = string.lower(tostring(it and it.title or '') .. ' ' .. tostring(it and it.subtitle or ''))
	local name
	if (it and it.kind == 'nowplaying') then name = 'nowplaying' end
	if (name == nil) then
		for _, b in ipairs(P.BRANDS) do
			if (string.find(t, b[1], 1, true)) then name = b[2] break end
		end
	end
	if (name) then
	elseif (string.find(t, 'recent')) then name = 'recent'
	elseif (string.find(t, 'radio') or string.find(t, 'station') or string.find(t, '%f[%w]fm%f[%W]')) then name = 'radio'
	elseif (string.find(t, 'book') or string.find(t, 'podcast') or string.find(t, 'stor')) then name = 'book'
	elseif (string.find(t, '%f[%w]from%f[%W]')) then name = 'service' -- "Music from <a service we have no picture for>"
	elseif (it and it.kind == 'folder' and not (string.find(t, 'music') or string.find(t, 'song') or string.find(t, 'playlist')
		or string.find(t, 'album'))) then name = 'list'
	else name = 'music' end
	return P.ICON_BASE .. name .. '.png'
end

function P.browseXml(items)
	local out = {}
	for _, it in ipairs(items or {}) do
		local x = { { 'id', it.id }, { 'itemType', it.kind }, { 'title', it.title }, { 'default_action', 'SelectItem' } }
		if (it.subtitle and it.subtitle ~= '') then x[#x + 1] = { 'subtitle', it.subtitle } end
		if (it.kind == 'folder') then x[#x + 1] = { 'isLink', 'true' } end
		local url = (it.image and it.image ~= '') and it.image or P.defaultIcon(it)
		local img = '<image_list width="300" height="300">' .. xmlEscape(P.safeUrl(url)) .. '</image_list>' 
		out[#out + 1] = '<item>' .. tags(x) .. img .. '</item>'
	end
	return out
end

-- First row of For You: what is playing (or was last), opens Now Playing
-- without changing the music.
function P.nowPlayingRow()
	local np = P.np or {}
	local has = np.state and np.state ~= '' and np.title and np.title ~= ''
	local it = { id = 'nowplaying', kind = 'nowplaying',
		title = has and ('Now Playing: ' .. np.title) or 'Now Playing',
		subtitle = has and (np.artist or '') or 'What this Echo is playing',
		image = has and np.art or nil }
	return P.browseXml({ it })[1]
end

-- Layout test (temporary): rows at the end of For You open the first
-- section's items in different forms, titled Grid test A to D, so someone
-- watching can say which one the app shows as tiles.
P.GRID_TESTS = {
	{ id = 'gA', letter = 'A', screen = 'BrowseScreen', what = 'list screen, as now' },
	{ id = 'gB', letter = 'B', screen = 'GridTestB', what = 'collection screen' },
	{ id = 'gC', letter = 'C', screen = 'GridTestC', what = 'pictures and titles only' },
	{ id = 'gD', letter = 'D', screen = 'BrowseScreen', what = 'items marked as albums' },
}
function P.gridTest(id)
	for _, g in ipairs(P.GRID_TESTS) do if (g.id == id) then return g end end
end

function P.gridRows()
	local out = {}
	for _, g in ipairs(P.GRID_TESTS) do
		out[#out + 1] = '<item>' .. tags({ { 'id', g.id }, { 'itemType', 'gridtest' }, { 'title', 'Grid test ' .. g.letter },
			{ 'subtitle', g.what }, { 'default_action', 'SelectItem' }, { 'isLink', 'true' } }) ..
			'<image_list width="300" height="300">' .. xmlEscape(P.safeUrl(P.ICON_BASE .. 'list.png')) .. '</image_list></item>'
	end
	return out
end

-- The first section's items in the form of grid test g.
function P.gridBrowse(params, g)
	local section = P.firstSection
	if (section == nil) then reply(params, '<List>' .. header('Open For You first') .. '</List>') return end
	AlexaLink.browse(section.id, function(code, items)
		if (items == nil) then reply(params, '<List>' .. header('Amazon did not answer (HTTP ' .. tostring(code) .. ')') .. '</List>') return end
		local out = {}
		for _, it in ipairs(items) do
			local url = xmlEscape(P.safeUrl((it.image and it.image ~= '') and it.image or P.defaultIcon(it)))
			local img = '<image_list width="300" height="300">' .. url .. '</image_list>'
			local x = { { 'id', it.id }, { 'itemType', it.kind }, { 'title', it.title }, { 'default_action', 'SelectItem' } }
			if (g.letter == 'C') then
				out[#out + 1] = '<item>' .. tags(x) .. img .. '</item>'
			else
				if (it.subtitle and it.subtitle ~= '') then x[#x + 1] = { 'subtitle', it.subtitle } end
				if (it.kind == 'folder') then x[#x + 1] = { 'isLink', 'true' } end
				if (g.letter == 'D') then
					x[#x + 1] = { 'type', 'album' }
					x[#x + 1] = { 'isContainer', 'true' }
					out[#out + 1] = '<item>' .. tags(x) .. img .. '<ImageUrl>' .. url .. '</ImageUrl></item>'
				else
					out[#out + 1] = '<item>' .. tags(x) .. img .. '</item>'
				end
			end
		end
		local data = '<List>' .. table.concat(out) .. '</List>'
		if (g.letter == 'B') then
			data = '<Collection>' .. tags({ { 'title', section.title or 'For You' }, { 'subtitle', 'Grid test B' } }) ..
				'<image_list width="300" height="300">' .. xmlEscape(P.safeUrl((section.image and section.image ~= '') and section.image or P.defaultIcon(section))) ..
				'</image_list></Collection>' .. data
		end
		reply(params, data)
	end)
end

function P.browse(params, args)
	if (not P.playbackOn()) then
		reply(params, '<List>' .. header('Set Control Mode to Volume and Playback to browse') .. '</List>')
		return
	end
	local g = (args.itemType == 'gridtest') and P.gridTest(args.id) or nil
	if (g) then P.gridBrowse(params, g) return end
	local id = (args.itemType == 'folder') and args.id or ''
	AlexaLink.browse(id, function(code, items)
		if (items == nil) then
			reply(params, '<List>' .. header('Amazon did not answer (HTTP ' .. tostring(code) .. ')') .. '</List>')
			return
		end
		local list = P.browseXml(items)
		if (id == '') then
			if (items[1]) then P.firstSection = items[1] end
			if (setting('When Room Turns On') == 'Resume Music') then table.insert(list, 1, P.nowPlayingRow()) end
			if (#items > 0) then for _, r in ipairs(P.gridRows()) do list[#list + 1] = r end end
		end
		if (#list == 0) then list = { header('Nothing here yet') } end
		reply(params, '<List>' .. table.concat(list) .. '</List>')
	end)
end

function P.selectItem(params, args)
	if (args.itemType == 'gridtest') then
		local g = P.gridTest(args.id)
		reply(params, g and ('<NextScreen>' .. g.screen .. '</NextScreen>') or '')
		return
	end
	if (args.itemType == 'folder') then
		reply(params, '<NextScreen>BrowseScreen</NextScreen>')
		return
	end
	if (args.itemType == 'nowplaying') then
		reply(params, '<NextScreen>#nowplaying</NextScreen>')
		P.schedule(300) -- fresh info for the screen
		return
	end
	if (args.itemType ~= 'play' or not P.playbackOn()) then reply(params, '') return end
	local t0 = AlexaNowMsLocal()
	AlexaLink.playItem(args.id, function(code)
		P.lastCommand = string.format('Play item -> HTTP %s, %d ms', tostring(code), AlexaNowMsLocal() - t0)
		if (ok2xx(code)) then
			reply(params, '<NextScreen>#nowplaying</NextScreen>') -- show what is now playing
		else
			reply(params, '', 'Amazon could not start this (HTTP ' .. tostring(code) .. ')')
		end
		P.schedule(2000)
	end)
end

-- Commands from the source proxy. Returns true when handled.
function P.received(cmd, params)
	params = params or {}
	local handled = true
	if (cmd == 'Browse' or cmd == 'SelectItem') then
		local args = parseArgs(params.ARGS)
		if (cmd == 'Browse') then P.browse(params, args) else P.selectItem(params, args) end
		return true -- answered when the list arrives
	elseif (cmd == 'GetDashboard' or cmd == 'GetQueue') then
		P.updateDashboard(true)
		P.updateProgress()
		if (cmd == 'GetQueue') then P.updateQueue() end
	elseif (cmd == 'DEVICE_SELECTED' or cmd == 'SELECT_SOURCE') then
		local room = tonumber(params.ROOM_ID or params.ROOMID or params.idRoom)
		if (room) then P.rooms = P.rooms or {} P.rooms[room] = true end
		P.refreshUi(true)
		if (P.playbackOn()) then P.schedule(500) end
	elseif (cmd == 'DEVICE_DESELECTED') then
		local room = tonumber(params.ROOM_ID or params.ROOMID or params.idRoom)
		if (room and P.rooms) then P.rooms[room] = nil end
	elseif (COMMANDS[cmd]) then
		P.command(COMMANDS[cmd])
	elseif (cmd == 'PLAYPAUSE') then
		P.command((P.np and P.np.state == 'PLAYING') and 'Pause' or 'Play')
	else
		handled = false
	end
	if (params.NAVID and params.SEQ) then reply(params, '') end
	return handled
end

-- Album art test: shows several forms of the cover on the Now Playing screen,
-- one after another, each titled "Art test A", "Art test B"..., so someone
-- watching can say which one shows a picture. Display only: nothing is sent
-- to the Echo. done(text) when finished.
P.ART_STEP_MS = 20000
function P.artTest(done)
	local np = P.np or {}
	local u = tostring(np.art or '')
	if (u == '') then u = 'https://m.media-amazon.com/images/I/81H0otOQLOL._UL256_.jpg' end
	local enc = P.safeUrl(u)
	local plain = string.gsub(u, '%?.*$', '')
	local b64 = P.artUrl(u)
	local variants = {
		{ 'A', 'plain address', { IMAGEURL = enc } },
		{ 'B', 'http instead of https', { IMAGEURL = (string.gsub(enc, '^https:', 'http:')) } },
		{ 'C', 'picture stored in the driver', { IMAGEURL = 'controller://driver/echo_device/icons/device/device_300.png' } },
		{ 'D', 'room style fields', { IMAGEURL = enc, LINE1 = 'Art test D', LINE2 = 'room style fields', LINE3 = '', LINE4 = '', MEDIATYPE = 'secondary', MERGE = 'False' } },
		{ 'E', 'address Base64 encoded (used for Now Playing)', { IMAGEURL = b64 } },
		{ 'F', 'address without settings after ?', { IMAGEURL = plain } },
	}
	P.artTesting = true
	local i = 0
	local function step()
		i = i + 1
		local v = variants[i]
		if (v == nil) then
			P.artTesting = false
			P.refreshUi(true)
			if (done) then pcall(done, 'Art test finished: A to F shown ' .. (P.ART_STEP_MS / 1000) .. ' s each') end
			return
		end
		local m = { TITLE = 'Art test ' .. v[1], ARTIST = v[2], ALBUM = '', GENRE = '' }
		for k, val in pairs(v[3]) do m[k] = val end
		pcall(function() C4:SendToProxy(P.cfg.binding, 'UPDATE_MEDIA_INFO', m, 'COMMAND', true) end)
		P.artTimer = C4:SetTimer(P.ART_STEP_MS, function() P.artTimer = nil step() end)
	end
	step()
end

function P.report()
	local np = P.np
	local lines = {
		'Control Mode    : ' .. tostring(P.cfg and P.cfg.mode()),
		'Now playing     : ' .. ((np and np.state and np.state ~= '') and string.format('%s - %s / %s / %s (%s)',
			np.state, tostring(np.title), tostring(np.artist), tostring(np.album), tostring(np.provider)) or 'nothing'),
		'Buttons shown   : ' .. tostring(P.items or ''),
		'Cover art       : ' .. ((np and np.art and np.art ~= '') and P.safeUrl(np.art) or 'none'),
		'Last read       : ' .. (P.readAt and os.date('%H:%M:%S', P.readAt) or 'never') .. ' (HTTP ' .. tostring(P.lastCode) .. ')',
		'Read failures   : ' .. tostring(P.failures or 0),
		'Agent pushes    : ' .. tostring(P.pushes or 0) .. (P.pushAt and (' (last ' .. os.date('%H:%M:%S', P.pushAt) .. ')') or ''),
		'Last command    : ' .. tostring(P.lastCommand or 'none'),
		'Room watched    : ' .. tostring(P.watchedRoom ~= nil) .. ' (follows: ' .. tostring(setting('Room Follows Echo')) ..
			', off: ' .. tostring(setting('When Room Turns Off')) .. ', on: ' .. tostring(setting('When Room Turns On')) .. ')',
		'Room on volume  : ' .. (function() local v, w = P.onVolume() return v and (tostring(v) .. ' (' .. w .. ')') or 'leave as is' end)() ..
			' | Night Mode ' .. tostring(setting('Night Mode')) .. ' ' .. tostring(setting('Night Mode Start')) .. '-' .. tostring(setting('Night Mode End')) ..
			(P.isNight() and ' (night now)' or ''),
		'Room events     : ' .. ((P.roomLog and #P.roomLog > 0) and table.concat(P.roomLog, ' | ') or 'none'),
	}
	return table.concat(lines, '\n')
end

function P.setup(cfg)
	P.cfg = cfg
end

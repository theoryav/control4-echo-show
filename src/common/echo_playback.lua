-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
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

local function ok2xx(code) return code ~= nil and code >= 200 and code < 300 end

-- The device a room has selected for listening (room variable 1000).
local function roomSelected(room)
	local v
	pcall(function() v = tonumber(C4:GetDeviceVariable(room, 1000)) end)
	-- a source that was deleted from the project still shows here: count the room as free
	if (v and v ~= 0 and C4.GetDeviceDisplayName) then
		local ok, name = pcall(C4.GetDeviceDisplayName, C4, v)
		if (ok and (name == nil or name == '')) then return 0 end
	end
	return v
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

-- Transport bar: only buttons that do something now. Phones show five:
-- thumbs down, previous, play/pause, next, thumbs up. Shuffle and repeat (and
-- the thumbs again) are in the Queue screen's menu (driver.xml NowPlaying ActionIds).
function P.dashboardItems()
	local np = P.np
	if (not P.playbackOn() or np == nil or np.state == nil or np.state == '') then return '' end
	local items = {}
		local thumbs = np.can_thumbs
	if (thumbs) then items[#items + 1] = np.thumbDown and 'ThumbDownOn' or 'ThumbDown' end
	if (np.previous) then items[#items + 1] = 'SkipRev' end
	if (np.playPause ~= false) then
		items[#items + 1] = (np.state == 'PLAYING') and 'Pause' or 'Play'
	end
	if (np.next) then items[#items + 1] = 'SkipFwd' end
	if (thumbs) then items[#items + 1] = np.thumbUp and 'ThumbUpOn' or 'ThumbUp' end
	return table.concat(items, ' ')
end

-- The open Navigator redraws a standard button that changes (Play <-> Pause)
-- but not one of the driver's own buttons that swaps for another at the same
-- place (ThumbUp <-> ThumbUpOn). So for a moment the swapped button's place
-- holds a standard button (Play or Pause, whichever the bar doesn't show), then
-- the new thumb: the place changes type twice and every other button stays put.
P.REDRAW_MS = 250
P.SWAP_REDRAW = false
local function swappedCustom(old, new)
	if (not P.SWAP_REDRAW) then return nil end
	local a, b = {}, {}
	for w in string.gmatch(old or '', '%S+') do a[#a + 1] = w end
	for w in string.gmatch(new or '', '%S+') do b[#b + 1] = w end
	if (#a ~= #b) then return nil end
	local drop, any = {}, false
	for i = 1, #b do
		if (a[i] ~= b[i] and string.find(a[i], '^Thumb') and string.find(b[i], '^Thumb')) then drop[i] = true any = true end
	end
	if (not any) then return nil end
	local stand = 'Play'
	for i = 1, #b do if (b[i] == 'Play') then stand = 'Pause' end end
	local out = {}
	for i = 1, #b do out[i] = drop[i] and stand or b[i] end
	return table.concat(out, ' ')
end
P.swappedCustom = swappedCustom

function P.updateDashboard(force)
	local items = P.dashboardItems()
	if (not force and items == P.items) then return end
	local interim = swappedCustom(P.items, items)
	P.items = items
	if (interim) then
		sendEvent('DashboardChanged', tags({ { 'Items', interim } }))
		if (P.redrawTimer) then P.redrawTimer:Cancel() end
		P.redrawTimer = C4:SetTimer(P.REDRAW_MS, function()
			P.redrawTimer = nil
			sendEvent('DashboardChanged', tags({ { 'Items', P.items or '' } }))
		end)
		return
	end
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

-- "Artist - Album" (the Now Playing screen shows only two lines); the artist
-- alone when there is no album, as with radio.
function P.artistLine(np)
	local a, b = tostring(np.artist or ''), tostring(np.album or '')
	if (b == '' or b == a) then return a end
	if (a == '') then return b end
	return a .. ' - ' .. b
end

function P.updateMedia(force)
	local np = P.playbackOn() and P.np or nil
	local playing = np and np.state ~= nil and np.state ~= ''
	local m = {
		TITLE = playing and (np.title or '') or '',
		ARTIST = playing and P.artistLine(np) or '',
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
-- Values the Now Playing actions filter on (driver.xml Actions: Shuffle,
-- Repeat, ThumbUp, ThumbDown are hidden when not offered, and change icon when on).
function P.nowPlayingTags()
	local np = P.np or {}
	local live = np.state and np.state ~= ''
	local function b(v) return (live and v) and 'true' or 'false' end
	return tags({ { 'can_shuffle', b(np.can_shuffle) }, { 'shufflemode', b(np.shuffleOn) },
		{ 'can_repeat', b(np.can_repeat) }, { 'repeatmode', b(np.repeatOn) },
		{ 'can_thumbs', b(np.can_thumbs) }, { 'thumbup', b(np.thumbUp) }, { 'thumbdown', b(np.thumbDown) } })
end

function P.updateQueue()
	local np = P.playbackOn() and P.np or nil
	local list = ''
	if (np and np.state and np.state ~= '' and np.title) then
		local item = { { 'title', np.title }, { 'subtitle', P.artistLine(np) } }
		local art = (np.art and np.art ~= '') and np.art or P.defaultIcon({ title = np.provider or '' })
		list = '<item>' .. tags(item) .. '<image_list width="300" height="300">' .. xmlEscape(P.safeUrl(art)) .. '</image_list></item>'
	end
	sendEvent('QueueChanged', '<List>' .. list .. '</List><NowPlayingIndex>0</NowPlayingIndex><NowPlaying>' .. P.nowPlayingTags() .. '</NowPlaying>')
end

--[[
	Keypad button links for playback (LED behaviour "Follow Connection"):
	  304 Play/Pause    LED on while playing
	  305 Next
	  306 Previous
	  307 Thumbs Up     LED on while given
	  308 Thumbs Down   LED on while given
	  309 Shuffle       LED on while on
	  310 Repeat        LED on while on
	A press acts once (DO_PUSH, or a release with no press seen).
]]
P.KEYS = { [304] = 'playpause', [305] = 'next', [306] = 'previous', [307] = 'up', [308] = 'down', [309] = 'shuffle', [310] = 'repeat' }
local keyPressed = {}

function P.keypad(binding, cmd)
	local what = P.KEYS[binding]
	if (what == nil) then return false end
	if (cmd == 'REQUEST_BUTTON_COLORS') then
		pcall(EchoControls.sendColors, binding)
		P.keypadLeds(true)
		return true
	end
	local act = false
	if (cmd == 'DO_PUSH') then keyPressed[binding] = true act = true
	elseif (cmd == 'DO_RELEASE' or cmd == 'DO_CLICK') then
		act = not keyPressed[binding]
		keyPressed[binding] = nil
	end
	if (not act) then return true end
	if (not P.playbackOn()) then log('keypad: playback buttons need Control Mode Volume and Playback') return true end
	if (what == 'playpause') then P.command((P.np and P.np.state == 'PLAYING') and 'Pause' or 'Play')
	elseif (what == 'next') then P.command('Next')
	elseif (what == 'previous') then P.command('Previous')
	else P.modeCommand(what) end
	return true
end

-- LED states for the playback buttons; sent when they change (or all, forced).
function P.keypadLeds(force)
	local np = (P.playbackOn() and P.np) or {}
	local want = { [304] = np.state == 'PLAYING', [307] = np.thumbUp == true, [308] = np.thumbDown == true,
		[309] = np.shuffleOn == true, [310] = np.repeatOn == true }
	P.leds = P.leds or {}
	for b, lit in pairs(want) do
		if (force or P.leds[b] ~= lit) then
			P.leds[b] = lit
			if (force) then pcall(EchoControls.sendColors, b) end
			pcall(EchoControls.sendLed, b, lit)
		end
	end
end

function P.refreshUi(force)
	pcall(P.keypadLeds, false)
	local before = P.media
	P.updateMedia(force)
	local npTags = P.nowPlayingTags()
	if (force or P.media ~= before or npTags ~= P.npTags) then P.npTags = npTags P.updateQueue() end
	P.updateDashboard(force)
	P.updateProgress()
end

-- A now-playing answer from the agent (read or push) with CODE 200.
function P.apply(p)
	P.failures = 0
	local np = { state = p.STATE or '' }
	if (np.state ~= '') then
		np.title, np.artist, np.album = p.TITLE, p.ARTIST, p.ALBUM
		np.task = (p.TASK ~= nil and p.TASK ~= '') and p.TASK or nil
		np.art, np.provider = p.ART, p.PROVIDER
		np.length, np.position, np.at = tonumber(p.LENGTH), tonumber(p.POSITION), os.time()
		np.next, np.previous = (p.NEXT == 'True'), (p.PREVIOUS == 'True')
		np.playPause = (p.PLAYPAUSE ~= 'False')
		P.applyModes(np, p)
	end
	local h = P.stateHold
	if (h and os.time() < h.untilT and np.state ~= '' and np.state ~= h.state) then np.state = h.state
	elseif (h and (os.time() >= h.untilT or np.state == h.state)) then P.stateHold = nil end
	local was = P.np
	P.np = np
	P.readAt = os.time()
	P.refreshUi(false)
	-- also the first read after an init: a zone is off until seen playing, and on once it is
	if ((was == nil or was.state ~= 'PLAYING') and np.state == 'PLAYING') then pcall(P.follow)
	elseif (np.state == 'PLAYING' and P.followPending) then pcall(P.follow) -- started during the quiet time after a stop
	elseif (np.state ~= 'PLAYING') then P.followPending = nil end
	-- a new track: Amazon may fill in its thumbs a moment later, read again soon
	if (was ~= nil and np.title and was.title ~= np.title and not P.trackReread) then
		P.trackReread = true
		C4:SetTimer(2500, function() P.trackReread = nil pcall(P.read) end)
	end
end

-- Shuffle, repeat and thumbs from Amazon's transport values: ENABLED =
-- offered, SELECTED = on. Where Amazon has never shown SELECTED, the state the
-- driver last set is shown instead (thumbs: for the current track only).
local function offered(v) return v == 'ENABLED' or v == 'SELECTED' end
function P.applyModes(np, p)
	P.modes = P.modes or {}
	local m = P.modes
	m.raw = string.format('shuffle %s, repeat %s, thumbs up %s, thumbs down %s', tostring(p.SHUFFLE or '-'), tostring(p.REPEAT or '-'),
		tostring(p.THUMBS_UP or '-'), tostring(p.THUMBS_DOWN or '-'))
	for _, k in ipairs({ { 'shuffle', p.SHUFFLE }, { 'repeat', p.REPEAT } }) do
		local name, v = k[1], k[2]
		np['can_' .. name] = offered(v)
		local held = m.hold and m.hold.which == name and os.time() < m.hold.untilT
		if (v == 'SELECTED' and not held) then m[name .. 'Seen'] = true end
		if (held) then np[name .. 'On'] = (m[name] == true)
		elseif (m[name .. 'Seen']) then np[name .. 'On'] = (v == 'SELECTED') else np[name .. 'On'] = (m[name] == true) end
	end
	np.can_thumbs = offered(p.THUMBS_UP) or offered(p.THUMBS_DOWN)
	local track = tostring(np.title or '') .. '\1' .. tostring(np.artist or '')
	if (m.thumbTrack ~= track) then m.thumbTrack, m.thumb = track, nil end
	local held = m.hold and (m.hold.which == 'up' or m.hold.which == 'down') and os.time() < m.hold.untilT
	if (held) then
		np.thumbUp, np.thumbDown = (m.thumb == 'up'), (m.thumb == 'down')
	else
		np.thumbUp = (p.THUMBS_UP == 'SELECTED' and m.thumb ~= 'down') or m.thumb == 'up'
		np.thumbDown = (p.THUMBS_DOWN == 'SELECTED' and m.thumb ~= 'up') or m.thumb == 'down'
	end
end

-- Now Playing actions (Shuffle, Repeat, Thumbs): pressed on the Navigator.
-- Amazon's own values can lag a press by a long time: for MODE_HOLD_S after a
-- press, the pressed state is shown whatever Amazon reports.
P.MODE_HOLD_S = 30
function P.modeCommand(which)
	local np = P.np or {}
	P.modes = P.modes or {}
	local cmd
	if (which == 'shuffle') then cmd = np.shuffleOn and 'ShuffleOff' or 'ShuffleOn'
	elseif (which == 'repeat') then cmd = np.repeatOn and 'RepeatOff' or 'RepeatOn'
	-- Amazon offers no way to take a like (dislike) back: a second press on a
	-- blue thumb leaves it as it is
	elseif (which == 'up') then if (np.thumbUp) then P.lastMode = os.date('%H:%M:%S') .. ' ThumbsUp again: already set, nothing sent' return end cmd = 'ThumbsUp'
	elseif (which == 'down') then if (np.thumbDown) then P.lastMode = os.date('%H:%M:%S') .. ' ThumbsDown again: already set, nothing sent' return end cmd = 'ThumbsDown' end
	if (cmd == nil) then return end
	-- show the new state right away (Amazon reports it late); put it back
	-- only when Amazon refuses (an HTTP error, not a missing answer)
	local m = P.modes
	local before = { shuffle = m.shuffle, ['repeat'] = m['repeat'], thumb = m.thumb, shuffleSeen = m.shuffleSeen, repeatSeen = m.repeatSeen }
	local function show(st)
		m.shuffle, m['repeat'], m.thumb = st.shuffle, st['repeat'], st.thumb
		m.shuffleSeen, m.repeatSeen = st.shuffleSeen, st.repeatSeen
		if (P.np) then
			if (not m.shuffleSeen) then P.np.shuffleOn = (m.shuffle == true) end
			if (not m.repeatSeen) then P.np.repeatOn = (m['repeat'] == true) end
			P.np.thumbUp, P.np.thumbDown = (m.thumb == 'up'), (m.thumb == 'down')
		end
		P.updateQueue()
		P.updateDashboard(true)
		pcall(P.keypadLeds, false)
	end
	local after = { shuffle = before.shuffle, ['repeat'] = before['repeat'], thumb = before.thumb }
	if (which == 'shuffle') then after.shuffle = (cmd == 'ShuffleOn')
	elseif (which == 'repeat') then after['repeat'] = (cmd == 'RepeatOn')
	else after.thumb = which end
	-- until Amazon shows SELECTED again, trust what was pressed
	after.shuffleSeen = (which ~= 'shuffle') and before.shuffleSeen or nil
	after.repeatSeen = (which ~= 'repeat') and before.repeatSeen or nil
	m.hold = { which = which, untilT = os.time() + P.MODE_HOLD_S }
	show(after)
	P.command(cmd, function(code)
		P.lastMode = string.format('%s %s -> HTTP %s', os.date('%H:%M:%S'), cmd, tostring(code))
		log('%s', P.lastMode)
		if (code and code >= 400) then m.hold = nil show(before) end
	end)
end

P.STATE_HOLD_S = 6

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
	pcall(P.setLink, p.LINK_ROLE, tonumber(p.LINK_SRC), p.LINK_GROUP_DEVICE == 'Yes', tonumber(p.LINK_LEADER))
end

--[[
	Speaker group link, from the agent's pushes:
	  leader     other rooms play this Echo Device's source; its room off waits
	             for the agent (the group stops only when every linked room is off).
	  follower   this Echo plays in the leader's group: with Room Follows Echo
	             On, the room (off, or on this Echo Device) is put on the
	             leader's source. Its own room-follow waits while linked.
	A room put on the leader's source is never treated as this Echo Device's
	room turning off, and turning it off never stops the group by itself.
]]
function P.setLink(role, src, groupDevice, leaderId)
	role = (role == 'leader' or role == 'follower') and role or nil
	local old = P.link
	if (role == nil) then
		if (old) then P.lastLinkSrc = old.src P.note('speaker group link ended') end
		P.link = nil
		return
	end
	P.link = { role = role, src = src, groupDevice = groupDevice, leader = leaderId, since = (old and old.role == role and old.src == src) and old.since or os.time() }
	if (old == nil or old.role ~= role or old.src ~= src) then
		P.note(role == 'leader' and 'speaker group: other rooms join this Echo Device' or ('speaker group: following source ' .. tostring(src)))
		if (role == 'follower') then P.linkRoom() end
	end
end

function P.linkRoom()
	local l = P.link
	if (l == nil or l.role ~= 'follower' or l.src == nil) then return end
	if (setting('Room Follows Echo') ~= 'On') then return end
	local room = P.cfg.room and P.cfg.room()
	local own = P.cfg.source and P.cfg.source()
	if (room == nil) then return end
	local sel = roomSelected(room)
	if (sel == l.src) then return end
	if (sel ~= nil and sel ~= 0 and sel ~= own) then P.note('speaker group: room is on another source, left alone') return end
	if (P.stoppedAt and os.time() - P.stoppedAt < QUIET_AFTER_STOP_S) then return end
	P.linkedAt = os.time()
	C4:SendToDevice(room, 'SELECT_AUDIO_DEVICE', { deviceid = tostring(l.src) })
	P.note('speaker group: room linked to the group\'s source')
end

-- A connection was made (for example the room's audio now goes to this
-- speaker): a follower whose room isn't on the group's source tries again.
function P.bindingsChanged()
	if (P.link == nil or P.link.role ~= 'follower') then return end
	if (P.relinkTimer) then P.relinkTimer:Cancel() end
	P.relinkTimer = C4:SetTimer(1500, function() P.relinkTimer = nil pcall(P.linkRoom) end)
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

-- A transport command: Play, Pause, Next or Previous. done(code) optional.
function P.command(cmd, done, extra)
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
			-- a speaker group takes a few seconds to change: keep the new state
			-- for a moment so a read in between does not flip the button back
			if (cmd == 'Play' or cmd == 'Pause') then P.stateHold = { state = P.np.state, untilT = os.time() + P.STATE_HOLD_S } end
			P.updateDashboard(false)
		end
		P.schedule(AFTER_COMMAND_MS)
		if (done) then pcall(done, code) end
	end, extra)
end

--------------------------------------------------------------------------------
-- Room behaviour
--------------------------------------------------------------------------------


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
	local l = P.link
	local linkSrc = (l and l.role == 'follower') and l.src or P.lastLinkSrc
	if (linkSrc and now == linkSrc) then
		-- the room joined the group's source (from this Echo Device or not): not a room off
		P.rooms = P.rooms or {}
		P.rooms[P.watchedRoom] = nil
		-- no longer in that group (dropped earlier): the agent adds this Echo back
		if (not (l and l.role == 'follower') and before ~= now and now ~= src and P.playbackOn() and AlexaLink.roomJoin) then pcall(AlexaLink.roomJoin, now) end
		return true
	end
	if (linkSrc and before == linkSrc and now ~= linkSrc) then
		if (now == src) then pcall(P.roomOn, P.watchedRoom) return true end
		if (l and l.role == 'follower') then
			P.note('room off (linked to a speaker group): the agent decides')
			AlexaLink.roomOff()
		end
		return true
	end
	if (now and now ~= 0 and now ~= src and now ~= before and not (l and l.role == 'follower') and P.playbackOn()) then
		-- maybe another Echo Device's source: the agent decides whether to add this Echo to its music
		if (AlexaLink.roomJoin) then pcall(AlexaLink.roomJoin, now) end
	end
	if (now == src and before ~= src) then
		pcall(P.roomOn, P.watchedRoom)
	elseif (before == src and now ~= src) then
		pcall(P.roomOff, P.watchedRoom, now)
	end
	return true
end

-- The Echo started playing (seen in a read): turn the room on with the Echo
-- when the room is off.
-- Play Captured Station (agent programming) started music on this Echo: turn
-- the room on with it once it is seen playing, whatever Room Follows Echo says
-- (within 90 s). Never on a room that is on another source.
function P.forceFollow()
	if (not P.playbackOn()) then P.note('Play Captured Station: room not turned on (Control Mode is Volume Only)') return end
	P.forcedUntil = os.time() + 90
	if (P.np and P.np.state == 'PLAYING') then pcall(P.follow) end
end
function P.follow()
	local forced = P.forcedUntil and os.time() <= P.forcedUntil
	if (not P.playbackOn() or (setting('Room Follows Echo') ~= 'On' and not forced)) then return end
	if (forced) then P.forcedUntil = nil end -- once: the first time it is seen playing
	-- music seen playing always brings the room back: if it starts during the
	-- quiet time after a stop, the room follows on the first read after it
	-- the wait only holds back the music that was stopped: a different Amazon
	-- session (new music by voice or in the app) follows straight away
	local newSession = P.np and P.np.task and P.stoppedTask and P.np.task ~= P.stoppedTask
	if (not forced and P.stoppedAt and os.time() - P.stoppedAt < QUIET_AFTER_STOP_S and not newSession) then P.followPending = true return end
	P.followPending = nil
	local why = newSession and (P.stoppedAt and os.time() - P.stoppedAt < QUIET_AFTER_STOP_S) and ' (new session right after a stop)' or ''
	local room = P.cfg.room and P.cfg.room()
	local src = P.cfg.source and P.cfg.source()
	if (room == nil or src == nil) then return end
	if (P.link and P.link.role == 'follower') then P.linkRoom() return end
	local sel = roomSelected(room)
	if (sel == src) then return end
	local fromGroup = P.lastLinkSrc ~= nil and sel == P.lastLinkSrc
	if (sel ~= nil and sel ~= 0 and not fromGroup) then P.note('Echo playing; room is on another source, left alone') return end
	P.followedAt = os.time()
	C4:SendToDevice(room, 'SELECT_AUDIO_DEVICE', { deviceid = tostring(src) })
	P.note((forced and 'Play Captured Station' or 'Echo started playing') .. '; room turned on with Echo Device' .. why)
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
		-- marked as a room-on resume: the agent can move the music to the rooms
		-- that are on instead of starting the whole speaker group
		P.command('Play', function(code)
			if (ok2xx(code)) then P.note('room on; resumed (HTTP ' .. tostring(code) .. ')') return end
			P.playRecent(function(c, what)
				P.note(string.format('room on; nothing to resume (HTTP %s), Recently Played: %s (HTTP %s)', tostring(code), tostring(what), tostring(c)))
				P.schedule(2000)
			end)
		end, { RESUME = 'Yes' })
	end)
end

function P.roomOff(room, now)
	if (P.rooms) then P.rooms[room] = nil end
	if (not P.playbackOn()) then return end
	if (setting('When Room Turns Off') ~= 'Stop Music (Whole Speaker Group)') then return end
	if (P.link and P.link.role == 'leader' and not P.link.groupDevice) then
		P.note('room off (other rooms linked): the agent decides')
		AlexaLink.roomOff()
		return
	end
	P.stopMusic('room off')
end

-- Every linked room is off (agent), or this room turned off on its own.
function P.groupStop()
	if (not P.playbackOn()) then return end
	if (setting('When Room Turns Off') ~= 'Stop Music (Whole Speaker Group)') then P.note('every linked room off; When Room Turns Off leaves the music') return end
	P.stopMusic('every linked room off')
end

function P.stopMusic(why)
	if (P.np == nil or P.np.state ~= 'PLAYING') then P.note(why .. '; nothing playing') return end
	P.stoppedAt = os.time()
	P.stoppedTask = P.np.task
	P.command('Pause', function(code)
		AlexaLink.npCommand('Stop', function(code2, _, info)
			P.note(string.format('%s; paused (HTTP %s), stop (HTTP %s), go home (HTTP %s)', why, tostring(code), tostring(code2),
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

function P.browse(params, args)
	if (not P.playbackOn()) then
		reply(params, '<List>' .. header('Set Control Mode to Volume and Playback to browse') .. '</List>')
		return
	end
	local id = (args.itemType == 'folder') and args.id or ''
	AlexaLink.browse(id, function(code, items)
		if (items == nil) then
			reply(params, '<List>' .. header('Amazon did not answer (HTTP ' .. tostring(code) .. ')') .. '</List>')
			return
		end
		local list = P.browseXml(items)
		if (id == '') then
			if (setting('When Room Turns On') == 'Resume Music') then table.insert(list, 1, P.nowPlayingRow()) end
		end
		if (#list == 0) then list = { header('Nothing here yet') } end
		reply(params, '<List>' .. table.concat(list) .. '</List>')
	end)
end

function P.selectItem(params, args)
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
		P.updateQueue() -- also on GetDashboard: a Navigator opened mid-song gets the Now Playing action values
	elseif (cmd == 'DEVICE_SELECTED' or cmd == 'SELECT_SOURCE') then
		local room = tonumber(params.ROOM_ID or params.ROOMID or params.idRoom)
		if (room) then P.rooms = P.rooms or {} P.rooms[room] = true end
		P.refreshUi(true)
		if (P.playbackOn()) then P.schedule(500) end
	elseif (cmd == 'DEVICE_DESELECTED') then
		local room = tonumber(params.ROOM_ID or params.ROOMID or params.idRoom)
		if (room and P.rooms) then P.rooms[room] = nil end
	elseif (cmd == 'ToggleShuffle') then P.modeCommand('shuffle')
	elseif (cmd == 'ToggleRepeat') then P.modeCommand('repeat')
	elseif (cmd == 'ThumbUp') then P.modeCommand('up')
	elseif (cmd == 'ThumbDown') then P.modeCommand('down')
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

function P.report()
	local np = P.np
	local lines = {
		'Control Mode    : ' .. tostring(P.cfg and P.cfg.mode()),
		'Now playing     : ' .. ((np and np.state and np.state ~= '') and string.format('%s - %s / %s / %s (%s)',
			np.state, tostring(np.title), tostring(np.artist), tostring(np.album), tostring(np.provider)) or 'nothing'),
		'Buttons shown   : ' .. tostring(P.items or '') .. ' | ' .. P.nowPlayingTags(),
		'Amazon modes    : ' .. tostring(P.modes and P.modes.raw or 'not read yet'),
		'Cover art       : ' .. ((np and np.art and np.art ~= '') and P.safeUrl(np.art) or 'none'),
		'Last read       : ' .. (P.readAt and os.date('%H:%M:%S', P.readAt) or 'never') .. ' (HTTP ' .. tostring(P.lastCode) .. ')',
		'Read failures   : ' .. tostring(P.failures or 0),
		'Agent pushes    : ' .. tostring(P.pushes or 0) .. (P.pushAt and (' (last ' .. os.date('%H:%M:%S', P.pushAt) .. ')') or ''),
		'Last command    : ' .. tostring(P.lastCommand or 'none'),
		'Last mode press : ' .. tostring(P.lastMode or 'none'),
		'Play task id    : ' .. (function()
			local function tail(t) t = tostring(t or '') return (#t > 4) and ('...' .. t:sub(-4)) or (t ~= '' and t or 'none') end
			return tail(P.np and P.np.task) .. ' | stopped: ' .. tail(P.stoppedTask)
		end)(),
		'Room watched    : ' .. tostring(P.watchedRoom ~= nil) .. ' (follows: ' .. tostring(setting('Room Follows Echo')) ..
			', off: ' .. tostring(setting('When Room Turns Off')) .. ', on: ' .. tostring(setting('When Room Turns On')) .. ')',
		'Room on volume  : ' .. (function() local v, w = P.onVolume() return v and (tostring(v) .. ' (' .. w .. ')') or 'leave as is' end)() ..
			' | Night Mode ' .. tostring(setting('Night Mode')) .. ' ' .. tostring(setting('Night Mode Start')) .. '-' .. tostring(setting('Night Mode End')) ..
			(P.isNight() and ' (night now)' or ''),
		'Speaker group   : ' .. (P.link and string.format('%s%s (source %s, since %s)', P.link.role, P.link.groupDevice and ' (saved group device)' or '',
			tostring(P.link.src), os.date('%H:%M:%S', P.link.since)) or 'not linked'),
		'Room events     : ' .. ((P.roomLog and #P.roomLog > 0) and table.concat(P.roomLog, ' | ') or 'none'),
	}
	return table.concat(lines, '\n')
end

function P.setup(cfg)
	P.cfg = cfg
end

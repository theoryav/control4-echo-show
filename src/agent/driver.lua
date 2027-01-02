-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
	Alexa Account Agent - THEORY

	One Amazon sign-in for every Echo driver in the project (Echo Show with
	FireTV and Echo Device).
	The agent holds the sign-in, lists the account's Echo devices, sends every
	request to Amazon through one queue (so they are paced in one place), and
	reads volume, mute and Do Not Disturb for all linked Echos with one request
	each, pushing the results to the drivers that use them.

	Sign-in: the Alexa Sign-in tab, or the sign-in an Echo Show with FireTV
	driver had before the account moved to this agent. The agent asks for it at
	startup and when such a driver says hello; it stays on the controller. The
	Echo Show clears its copy once this agent is connected and lists its Echo.

	Messages (C4:SendToDevice, both ways):
	  driver -> agent  ALEXA_HELLO   {DEVICE_ID, LABEL, HAS_SIGNIN}
	                   ALEXA_SEND    {DEVICE_ID, REQ, LABEL, KIND, VALUE, PREF}
	                   ALEXA_READ    {DEVICE_ID, REQ, LABEL}
	                   ALEXA_BYE     {DEVICE_ID}
	  agent -> driver  ALEXA_DEVICES {LIST, STATUS, SIGNED_IN, CONNECTED, AGENT_ID}
	                   ALEXA_RESULT  {REQ, CODE, RETRY_MS, METHOD}
	                   ALEXA_STATE   {LABEL, VOLUME, MUTED, DND, REQ}
	  agent -> Echo Show with FireTV  ALEXA_SHARE_REQUEST {AGENT_ID}
	  Echo Show with FireTV -> agent  ALEXA_SHARE_TOKEN   {TOKEN, REGION}

	Manufacturer: THEORY   Creator: Steven Stogrin
]]

DRIVER_VERSION = '2027.01.01.27'
UPDATE_REPO = 'theoryav/control4-echo-show'

require('hub_reporter')
require('theory_updater')
require('alexa_account')

local DEBUG_TIMEOUT_MS = 10 * 60 * 1000
local SHOW_FILE = 'echo_show_firetv.c4z'
local VOLUME_FILE = 'echo_device.c4z'

Agent = Agent or {}
Agent.consumers = Agent.consumers or {}   -- device id -> { label = , seen = os.time() }
Agent.devs = Agent.devs or {}             -- label -> { deviceType, serial, directRefused }

--------------------------------------------------------------------------------
-- Debug (default Off, turns itself Off after 10 minutes)
--------------------------------------------------------------------------------

DebugEnabled = false
DebugTimer = nil

function dbg(fmt, ...)
	if (not DebugEnabled) then return end
	local ok, msg = pcall(string.format, fmt, ...)
	print('[AlexaAgent] ' .. (ok and msg or tostring(fmt)))
end

function SetDebug(value)
	if (DebugTimer) then DebugTimer:Cancel() DebugTimer = nil end
	DebugEnabled = (value == 'On')
	if (DebugEnabled) then
		print('[AlexaAgent] Debug Mode On - turns Off automatically in 10 minutes')
		DebugTimer = C4:SetTimer(DEBUG_TIMEOUT_MS, function()
			DebugTimer = nil
			DebugEnabled = false
			C4:UpdateProperty('Debug Mode', 'Off')
			print('[AlexaAgent] Debug Mode turned Off automatically')
		end)
	end
end

local function myId()
	local id
	pcall(function() id = C4:GetDeviceID() end)
	return id
end

--------------------------------------------------------------------------------
-- Account hooks
--------------------------------------------------------------------------------

local function deviceLabels()
	local labels = {}
	for _, d in ipairs(Alexa.devices or {}) do labels[#labels + 1] = d.label end
	return labels
end

--[[
	Echo and group ids. Names change when someone renames an Echo or a group in
	the Alexa app, so everything the Echo drivers keep (the Echo an Echo Device
	or Echo Show is linked to, Echos chosen in programming and settings) is kept
	by id. The id is a short code made from Amazon's serial number (the same on
	every agent, also after a reinstall; the serial itself can't be read back
	from it). Names are only shown.
]]
function Agent.idOf(serial)
	if (serial == nil) then return nil end
	local h = 5381
	local str = tostring(serial)
	for i = 1, #str do h = (h * 33 + string.byte(str, i)) % 1679616 end -- 36^4
	local digits, out = '0123456789abcdefghijklmnopqrstuvwxyz', ''
	for _ = 1, 4 do local r = h % 36 out = string.sub(digits, r + 1, r + 1) .. out h = math.floor(h / 36) end
	return out
end
function Agent.deviceById(id)
	if (id == nil or id == '') then return nil end
	for _, d in ipairs(Alexa.devices or {}) do
		if (d.serial and Agent.idOf(d.serial) == id) then return d end
	end
	return nil
end

-- Everything a linked driver needs to know about the account.
local function devicesMessage()
	local ids = {}
	for _, d in ipairs(Alexa.devices or {}) do ids[#ids + 1] = Agent.idOf(d.serial) or '' end
	return {
		LIST = table.concat(deviceLabels(), ','),
		IDS = table.concat(ids, ','),
		STATUS = Properties['Alexa Status'] or '',
		SIGNED_IN = AlexaRefreshToken() and 'Yes' or 'No',
		CONNECTED = (Alexa.devices and #Alexa.devices > 0) and 'Yes' or 'No',
		AGENT_ID = myId(),
	}
end

local function tell(id, cmd, params)
	local ok, err = pcall(function() C4:SendToDevice(id, cmd, params) end)
	if (not ok) then dbg('could not reach device %s: %s', tostring(id), tostring(err)) end
end

local lastBroadcast
local function broadcastDevices(force)
	if (Agent.fillEchoList) then pcall(Agent.fillEchoList) end
	local msg = devicesMessage()
	local key = msg.LIST .. '|' .. msg.STATUS .. '|' .. msg.SIGNED_IN .. '|' .. msg.CONNECTED
	if (not force and key == lastBroadcast) then return end
	lastBroadcast = key
	for id in pairs(Agent.consumers) do tell(id, 'ALEXA_DEVICES', msg) end
end

local function updateCounts()
	local n = 0
	for _ in pairs(Agent.consumers) do n = n + 1 end
	C4:UpdateProperty('Linked Echo Drivers', tostring(n))
end

AlexaHost.appName = 'Control4 Alexa Agent'
AlexaHost.log = function(msg) dbg('%s', msg) end
AlexaHost.onDevices = function(list)
	local labels = {}
	local old, fresh = Agent.devs or {}, {}
	for _, d in ipairs(list) do
		labels[#labels + 1] = d.label
		local keep = old[d.label]
		local same = keep and keep.serial == d.serial
		fresh[d.label] = { deviceType = d.deviceType, serial = d.serial, family = d.family,
			group = d.group, members = d.members, label = d.label,
			online = d.online, category = d.category, automatic = d.automatic, fullMembers = d.fullMembers,
			directRefused = same and keep.directRefused or nil,
			npTarget = same and keep.npTarget or nil, npMediaId = same and keep.npMediaId or nil,
			npTask = same and keep.npTask or nil, npState = same and keep.npState or nil, npChecked = same and keep.npChecked or nil }
	end
	-- a whole new list: groups deleted or renamed in the Alexa app don't linger
	Agent.devs = fresh
	Agent.devsLoaded = true
	for _, d in ipairs(list) do if (Agent.devs[d.label]) then Agent.devs[d.label].name = d.name end end
	-- linked drivers follow their Echo by id when it was renamed
	for _, c in pairs(Agent.consumers or {}) do
		local d = c.echoId and Agent.deviceById(c.echoId)
		if (d and d.label ~= c.label) then
			dbg('linked Echo renamed: %s -> %s', tostring(c.label), tostring(d.label))
			Agent.renamed = Agent.renamed or {}
			if (c.label) then Agent.renamed[c.label] = d.label end
			c.label = d.label
		end
	end
	pcall(C4Groups.adopt)
	C4:UpdateProperty('Echo Devices', (#labels > 0) and table.concat(labels, ', ') or 'none')
	if (#list > 0) then AlexaStatus('Connected - %d Echo device%s', #list, #list == 1 and '' or 's') end
	broadcastDevices(true)
	return #list > 0
end
AlexaHost.onSignIn = function()
	AgentSaveToken()
	AgentKeep('AgentSignedOut', '')
	AgentKeep('AgentSignedInAt', os.date('%Y-%m-%d %H:%M'))
	AgentKeep('AgentTokenUsedAt', '')
	AgentShowSince()
	AgentReset()
end

AlexaHost.onStatus = function() broadcastDevices() end

--------------------------------------------------------------------------------
-- Serving the Echo drivers
--------------------------------------------------------------------------------

-- The device behind a label, once the device list is known.
local function withDevice(label, callback)
	AlexaWithSession(function(ok)
		-- a driver that hasn't heard of a rename yet still finds its Echo
		callback(ok and (Agent.devs[label] or (Agent.renamed and Agent.renamed[label] and Agent.devs[Agent.renamed[label]])) or nil)
	end)
end

-- A saved speaker group's state: the members' average volume, muted when
-- every member is, Do Not Disturb when every member has it on.
local function groupState(dev, vols, dnds)
	local sum, n, muted, dnd, dn = 0, 0, true, true, 0
	for _, m in ipairs(dev.members or {}) do
		local v = vols and vols[m.serial]
		if (v) then sum, n = sum + v.volume, n + 1 muted = muted and v.muted end
		local d = dnds and dnds[m.serial]
		if (d ~= nil) then dn = dn + 1 dnd = dnd and d end
	end
	return (n > 0) and { volume = math.floor(sum / n + 0.5), muted = muted } or nil, (dn > 0) and dnd or nil
end
Agent.groupState = groupState

local function stateFor(label, vols, dnds)
	local dev = Agent.devs[label]
	if (dev == nil) then return nil end
	local v = vols and vols[dev.serial]
	local d = dnds and dnds[dev.serial]
	if (dev.group) then v, d = groupState(dev, vols, dnds) end
	-- changed for an announcement: keep telling the drivers what it was
	local ann = Agent.annVol and Agent.annVol[dev.serial]
	if (ann and ann.dnd) then d = true end
	if (ann and ann.raised and v) then v = { volume = ann.orig, muted = v.muted } end
	return {
		LABEL = label,
		VOLUME = v and tostring(v.volume) or '',
		MUTED = v and (v.muted and 'True' or 'False') or '',
		DND = (d == nil) and '' or (d and 'True' or 'False'),
	}
end

local function handleSend(p)
	local id = tonumber(p.DEVICE_ID)
	local req = p.REQ
	local kind = tostring(p.KIND or '')
	if (id == nil or (kind ~= 'level' and kind ~= 'mute' and kind ~= 'dnd')) then return end
	local value
	if (kind == 'level') then value = math.max(0, math.min(100, math.floor(tonumber(p.VALUE) or 0)))
	else value = (tostring(p.VALUE) == 'True') end
	withDevice(p.LABEL, function(dev)
		if (dev == nil) then
			tell(id, 'ALEXA_RESULT', { REQ = req, CODE = AlexaRefreshToken() and '404' or '', METHOD = '' })
			return
		end
		local function answer(code, retryMs, method)
			tell(id, 'ALEXA_RESULT', { REQ = req, CODE = code and tostring(code) or '',
				RETRY_MS = retryMs and tostring(retryMs) or '', METHOD = method or '' })
		end
		local targets, base = Agent.volumeTargets(dev, id, p.GROUP_VOL == 'Yes', kind)
		if (targets) then Agent.sendEach(targets, base, kind, value, p.PREF or 'Auto', answer) return end
		AlexaApi.send(dev, kind, value, p.PREF or 'Auto', answer)
	end)
end

--[[
	Volume, mute and Do Not Disturb for more than one Echo:
	  - an Echo Device set to a saved speaker group: every member;
	  - an Echo playing in a speaker group with "Volume in a Speaker Group" set
	    to Whole Speaker Group: this Echo and the group's other members that no
	    other Echo Device covers (volume and mute only; Do Not Disturb stays on
	    this Echo).
	A level moves every target by the same amount (from the group's average,
	or from this Echo's level), so a louder Echo stays louder.
	Returns targets, base level, or nil to send to the Echo alone.
]]
local function coveredElsewhere(serial, me)
	for cid, c in pairs(Agent.consumers) do
		local d = (cid ~= me and c.label) and Agent.devs[c.label]
		if (d) then
			if (d.serial == serial) then return true end
			for _, m in ipairs(d.members or {}) do if (m.serial == serial) then return true end end
		end
	end
	return false
end
Agent.coveredElsewhere = coveredElsewhere

function Agent.volumeTargets(dev, me, wholeGroup, kind)
	local vols = Agent.lastVols or {}
	if (dev.group) then
		local avg = groupState(dev, vols, nil)
		return dev.members, avg and avg.volume
	end
	if (not wholeGroup or kind == 'dnd' or dev.npTarget == nil) then return nil end
	local cl = (Agent.clusters or {})[dev.npTarget.serial]
	if (cl == nil) then return nil end
	local list = { { serial = dev.serial, deviceType = dev.deviceType } }
	for _, m in ipairs(cl.members) do
		if (m.serial ~= dev.serial and not coveredElsewhere(m.serial, me)) then list[#list + 1] = m end
	end
	if (#list < 2) then return nil end
	local mine = vols[dev.serial]
	return list, mine and mine.volume
end

-- One request per target, one after the other; answer(code, retryMs, method)
-- with the first failure, or the last answer.
function Agent.sendEach(targets, base, kind, value, pref, answer)
	local vols = Agent.lastVols or {}
	local i, firstBad = 0, nil
	local function nextOne(lastCode, lastRetry, lastMethod)
		i = i + 1
		local m = targets[i]
		if (m == nil) then
			if (firstBad) then answer(firstBad[1], firstBad[2], firstBad[3]) else answer(lastCode, lastRetry, lastMethod) end
			return
		end
		local dev = Agent.memberDev(m)
		local v = value
		if (kind == 'level' and base) then
			local cur = vols[m.serial] and vols[m.serial].volume
			v = math.max(0, math.min(100, cur and (cur + value - base) or value))
		end
		AlexaApi.send(dev, kind, v, pref, function(code, retryMs, method)
			if (vols[m.serial] and kind == 'level' and code and code >= 200 and code < 300) then vols[m.serial].volume = v end
			if (firstBad == nil and not (code and code >= 200 and code < 300)) then firstBad = { code, retryMs, method } end
			nextOne(code, retryMs, method)
		end)
	end
	nextOne()
end

-- The account device for a member (keeps its "direct refused" memory), or a
-- plain one.
function Agent.memberDev(m)
	for _, d in pairs(Agent.devs) do
		if (d.serial == m.serial and not d.group) then return d end
	end
	return { serial = m.serial, deviceType = m.deviceType }
end

local function npMessage(m, np)
	if (np) then
		m.STATE = np.state or ''
		m.TITLE, m.ARTIST, m.ALBUM = np.title or '', np.artist or '', np.album or ''
		m.ART, m.PROVIDER = np.art or '', np.provider or ''
		m.LENGTH, m.POSITION = np.length and tostring(np.length) or '', np.position and tostring(np.position) or ''
		m.NEXT = np.next and 'True' or 'False'
		m.PREVIOUS = np.previous and 'True' or 'False'
		m.PLAYPAUSE = np.playPause and 'True' or 'False'
		m.SHUFFLE, m.REPEAT = tostring(np.shuffle or ''), tostring(np['repeat'] or '')
		m.THUMBS_UP, m.THUMBS_DOWN = tostring(np.thumbsUp or ''), tostring(np.thumbsDown or '')
		m.TASK = tostring(np.task or '') -- Amazon's session id: new music gets a new one
	end
	return m
end

-- Now playing for one Echo (Echo Device with Control Mode "Volume and Playback").
local function handleNpRead(p)
	local id = tonumber(p.DEVICE_ID)
	if (id == nil) then return end
	local req, label = p.REQ, p.LABEL
	withDevice(label, function(dev)
		if (dev == nil) then tell(id, 'ALEXA_NP', { REQ = req, LABEL = label, CODE = '404' }) return end
		AlexaApi.nowPlaying(dev, function(np, code, retryMs)
			tell(id, 'ALEXA_NP', npMessage({ REQ = req, LABEL = label, CODE = code and tostring(code) or '',
				RETRY_MS = retryMs and tostring(retryMs) or '' }, np))
		end)
	end)
end

--[[
	Shared now-playing check: one list-media-sessions request about every 8 s
	(it answers for every Echo in the household), pushed as ALEXA_NP PUSH=Yes to
	each Echo Device that asked for it (ALEXA_HELLO NP=Yes). Backs off on errors
	and when Amazon asks to wait.
]]
--[[
	Speaker groups as linked rooms. From the same shared check: each session
	playing on a speaker group (an endpoint with members). The Echo Devices
	whose Echo is a member are linked: one is the leader, whose source the
	other rooms play (they stay on their own Echo Device Speaker, so each room
	keeps its own volume).
	  - An Echo Device set to the saved group itself is always the leader, and
	    is never split into its members' rooms.
	  - Otherwise the leader stays the same while the group plays; a new one is
	    the Echo Device whose room is on with its own source, else the lowest
	    device id.
	The link goes with every push (LINK_ROLE leader|follower|'', LINK_SRC =
	the leader's source device, LINK_LEADER, LINK_GROUP_DEVICE).
	Room off: a linked Echo Device sends ALEXA_ROOM_OFF instead of stopping.
	2 s later, when no linked room is still on (with the leader's source or its
	own), the leader gets ALEXA_GROUP_STOP. When some are still on and their
	Echos are exactly one Echo or one saved group, the music moves there
	(cast-media-session); otherwise every Echo keeps playing.
	An Echo Device set to a saved group stops at once when its own room turns off.
]]
Agent.links = Agent.links or {}
Agent.clusters = Agent.clusters or {}
local LINK_STATES = { PLAYING = true, PAUSED = true }
local ROOM_OFF_WAIT_MS = 2000

-- One entry per playing session, never per listed group: Amazon lists with a
-- session every group whose Echos are all in it (a smaller saved group, a C4
-- group, the group that was asked for), and the Alexa app may show any one of
-- them. The Echos playing are the single Echos listed with the session; the
-- session's group is the listed group holding exactly those Echos, else the
-- biggest one listed.
function Agent.readClusters(data)
	local out = {}
	for _, sess in ipairs((type(data) == 'table' and data.mediaSessionList) or {}) do
		local npd = type(sess.nowPlayingData) == 'table' and sess.nowPlayingData or {}
		local singles, groups = {}, {}
		for _, ep in ipairs(sess.endpointList or {}) do
			local id = type(ep) == 'table' and ep.id or {}
			if (id.deviceSerialNumber) then
				if (type(ep.memberList) == 'table' and #ep.memberList > 0) then
					groups[#groups + 1] = ep
				else
					singles[#singles + 1] = { serial = id.deviceSerialNumber, deviceType = id.deviceType }
				end
			end
		end
		if (#groups > 0) then
			local playing = {}
			for _, m in ipairs(singles) do playing[m.serial] = true end
			local best, exact
			for _, ep in ipairs(groups) do
				local all, n = true, 0
				for _, m in ipairs(ep.memberList) do
					n = n + 1
					if (not playing[m.deviceSerialNumber]) then all = false end
				end
				if (all and n == #singles and exact == nil) then exact = ep end
				if (best == nil or #ep.memberList > #best.memberList) then best = ep end
			end
			local ep = exact or best
			local members = {}
			if (#singles >= 2) then
				members = singles
			else
				for _, m in ipairs(ep.memberList) do
					if (m.deviceSerialNumber) then members[#members + 1] = { serial = m.deviceSerialNumber, deviceType = m.deviceType } end
				end
			end
			local listed = {}
			for _, g in ipairs(groups) do listed[tostring(g.id.deviceSerialNumber)] = true end
			out[ep.id.deviceSerialNumber] = { serial = ep.id.deviceSerialNumber, deviceType = ep.id.deviceType,
				members = members, state = tostring(npd.playerState or ''), task = sess.taskSessionId, listed = listed }
		end
	end
	return out
end

local function roomSource(room)
	local v
	pcall(function() v = tonumber(C4:GetDeviceVariable(room, 1000)) end)
	return v
end
Agent.roomSource = roomSource

function Agent.computeLinks(clusters)
	local links = {}
	local function devOf(c) return c.label and Agent.devs[c.label] end
	-- an Echo playing something else is not held by a paused session it was in
	local playingNow = {}
	for _, cl in pairs(clusters) do
		if (cl.state == 'PLAYING') then for _, m in ipairs(cl.members or {}) do playingNow[m.serial] = true end end
	end
	for serial, cl in pairs(clusters) do
		local heldElsewhere = false
		if (cl.state ~= 'PLAYING') then
			for _, m in ipairs(cl.members or {}) do if (playingNow[m.serial]) then heldElsewhere = true end end
		end
		-- RULE (Steven): a zone is off until its Echo is seen playing. A paused
		-- or leftover session never links rooms, makes a follower or counts in a
		-- target; only music seen PLAYING does. This also holds after an init,
		-- update or reboot: links start empty and come back on the first good
		-- read of music that is playing. A person turning a room on in Control4
		-- is the one thing that counts straight away (that is how rooms are added).
		if (cl.state == 'PLAYING' and not heldElsewhere) then
			local inCluster = {}
			for _, m in ipairs(cl.members) do inCluster[m.serial] = true end
			local groupLeader, members = nil, {}
			for cid, c in pairs(Agent.consumers) do
				local d = devOf(c)
				if (d and c.np and c.src) then
					if (d.group and d.serial == serial) then
						if (groupLeader == nil or cid < groupLeader) then groupLeader = cid end
					elseif (not d.group and inCluster[d.serial]) then
						members[#members + 1] = cid
					end
				end
			end
			table.sort(members)
			local leader = groupLeader
			if (leader == nil and #members >= 2) then
				for _, cid in ipairs(members) do
					local old = Agent.links[cid]
					if (old and old.role == 'leader' and old.cluster == serial) then leader = cid break end
				end
				if (leader == nil) then
					for _, cid in ipairs(members) do
						local c = Agent.consumers[cid]
						if (c.room and roomSource(c.room) == c.src) then leader = cid break end
					end
				end
				leader = leader or members[1]
			end
			if (leader and (groupLeader or #members >= 2)) then
				links[leader] = { role = 'leader', leader = leader, cluster = serial, groupDevice = groupLeader ~= nil }
				for _, cid in ipairs(members) do
					if (cid ~= leader) then links[cid] = { role = 'follower', leader = leader, cluster = serial, groupDevice = groupLeader ~= nil } end
				end
			end
		end
	end
	return links
end

-- The link fields for one Echo Device's push.
function Agent.linkFields(m, cid)
	local l = Agent.links[cid]
	local leader = l and Agent.consumers[l.leader]
	m.LINK_ROLE = l and l.role or ''
	m.LINK_SRC = (l and leader and leader.src) and tostring(leader.src) or ''
	m.LINK_LEADER = l and tostring(l.leader) or ''
	m.LINK_GROUP_DEVICE = (l and l.groupDevice) and 'Yes' or 'No'
	return m
end

-- How many rooms of a linked set are still on (with the leader's source or
-- their own Echo Device).
function Agent.linkedRoomsOn(leaderId)
	local leader = Agent.consumers[leaderId]
	local n = 0
	for cid, l in pairs(Agent.links) do
		local c = Agent.consumers[cid]
		if (l.leader == leaderId and c and c.room) then
			local sel = roomSource(c.room)
			if (sel and sel ~= 0 and (sel == c.src or (leader and sel == leader.src))) then n = n + 1 end
		end
	end
	return n
end

-- Speaker groups the agent makes itself ("C4 - <rooms>"), filed under one Alexa
-- group named C4 that holds no Echos. Only groups whose name starts with
-- "C4 - " are ever changed or deleted, and never one that is playing.
-- PersistData.C4Groups[clusterSerial] = { name, members = {{serial, deviceType}}, last = os.time() }
C4Groups = C4Groups or {}
C4Groups.PREFIX = 'C4 - '
local function urlEncodeAll(v)
	return (tostring(v):gsub('[^%w%-%._~]', function(c) return string.format('%%%02X', string.byte(c)) end))
end
-- The record of groups this agent made is also kept in the driver's own store
-- (written at once), because a driver update can bring back an older PersistData.
-- One line per group: serial|name|last|made|memberSerial:type,...
function C4Groups.encode(reg)
	local lines = {}
	for serial, e in pairs(reg or {}) do
		local ms = {}
		for _, m in ipairs(e.members or {}) do ms[#ms + 1] = tostring(m.serial) .. ':' .. tostring(m.deviceType) end
		lines[#lines + 1] = table.concat({ tostring(serial), (string.gsub(tostring(e.name or ''), '[|\n]', ' ')), tostring(e.last or 0), tostring(e.made or 0), table.concat(ms, ',') }, '|')
	end
	table.sort(lines)
	return table.concat(lines, '\n')
end
function C4Groups.decode(text)
	local reg = {}
	for line in string.gmatch(tostring(text or ''), '[^\n]+') do
		local serial, name, last, made, ms = string.match(line, '^([^|]+)|([^|]*)|([^|]*)|([^|]*)|(.*)$')
		if (serial) then
			local members = {}
			for ser, typ in string.gmatch(ms, '([^:,]+):([^,]*)') do members[#members + 1] = { serial = ser, deviceType = typ } end
			reg[serial] = { name = name, last = tonumber(last), made = tonumber(made), members = members }
			if (reg[serial].made == 0) then reg[serial].made = nil end
		end
	end
	return reg
end
function C4Groups.all()
	PersistData = PersistData or {}
	if (not C4Groups.loaded) then
		C4Groups.loaded = true
		local kept = AgentKept and AgentKept('AgentC4Groups')
		if (type(kept) == 'string') then PersistData.C4Groups = C4Groups.decode(kept) end
	end
	PersistData.C4Groups = PersistData.C4Groups or {}
	return PersistData.C4Groups
end
function C4Groups.save()
	if (AgentKeep) then AgentKeep('AgentC4Groups', C4Groups.encode(C4Groups.all())) end
end
function C4Groups.nameFor(rooms)
	local name = C4Groups.PREFIX .. table.concat(rooms, ' + ')
	name = string.gsub(name, '[^%w %+%-%._\']', '')
	if (#name > 50) then name = string.sub(name, 1, 50) end
	return name
end
-- -1 = dynamic (removed when its music ends), 0 = never, n = after n unused days
function C4Groups.days()
	return tonumber(string.match(tostring(Properties['Purge C4 Groups After (days)'] or '30'), '%-?%d+')) or 30
end
function C4Groups.used(serial)
	local e = C4Groups.all()[serial]
	if (e) then
		local was = e.last or 0
		e.last = os.time()
		if (e.last - was >= 300) then C4Groups.save() end
	end
end
function C4Groups.isPlaying(serial)
	-- playing when it is a session's group, or listed with a playing session
	for key, cl in pairs(Agent.clusters or {}) do
		if (LINK_STATES[cl.state] and (key == serial or (cl.listed and cl.listed[tostring(serial)]))) then return true end
	end
	return false
end
-- Echos playing in the leader's music that have no Echo Device with a music
-- source in Control4 (for example an Echo Show used only for Fire TV, or an
-- Echo with no driver): they stay in the music when rooms are added or turned
-- off, because no Control4 room speaks for them.
function Agent.unroomedPlaying(leaderId)
	local leader = Agent.consumers[leaderId]
	local ldev = leader and leader.label and Agent.devs[leader.label]
	if (ldev == nil or ldev.serial == nil) then return {} end
	local roomed = {}
	for _, c in pairs(Agent.consumers or {}) do
		local d = c.label and Agent.devs[c.label]
		if (d and d.serial and c.src) then roomed[d.serial] = true end
	end
	local out = {}
	for _, cl in pairs(Agent.clusters or {}) do
		if (cl.state == 'PLAYING') then
			local hasLeader = false
			for _, m in ipairs(cl.members or {}) do if (m.serial == ldev.serial) then hasLeader = true end end
			if (hasLeader) then
				for _, m in ipairs(cl.members or {}) do
					if (not roomed[m.serial]) then
						local d = Agent.memberDev(m)
						out[#out + 1] = { serial = m.serial, deviceType = m.deviceType or d.deviceType, label = d.label or m.serial }
					end
				end
			end
		end
	end
	return out
end

--[[
	The combination table: one row per set of two or more Echos that have an
	Echo Device, with the groups Amazon lists for exactly that set.
	  - A group the user made always wins over one of ours with the same Echos.
	    Two user groups with the same Echos: the one first by name (then id),
	    so the pick never changes between reads.
	  - One of ours made redundant by a user group (made later, or edited to the
	    same Echos) is removed once nothing plays on it.
	  - One of ours renamed or given other Echos in the Alexa app becomes the
	    user's: it leaves our record and is never purged.
	  - A group deleted in the app leaves the table (ours: after 2 minutes, so a
	    group just made and not yet listed isn't dropped).
	Purging only ever touches groups in our record (C4Groups.all()).
]]
Combos = Combos or {}
Combos.MAX_FULL = 8 -- up to this many Echo Devices every combination gets a row
local function setKey(serials)
	local list = {}
	for _, s in ipairs(serials) do list[#list + 1] = tostring(s) end
	table.sort(list)
	return table.concat(list, ',')
end
Combos.setKey = setKey
local function memberKey(members)
	local list = {}
	for _, m in ipairs(members or {}) do list[#list + 1] = m.serial end
	return setKey(list)
end
Combos.memberKey = memberKey

-- Echos that have an Echo Device: { serial, deviceType, room }
function Combos.echos()
	local out, seen = {}, {}
	for _, c in pairs(Agent.consumers or {}) do
		local d = c.label and Agent.devs[c.label]
		if (d and not d.group and d.serial and not seen[d.serial]) then
			seen[d.serial] = true
			local rn
			pcall(function() rn = C4:GetDeviceDisplayName(c.room) end)
			out[#out + 1] = { serial = d.serial, deviceType = d.deviceType, room = tostring(rn or c.label) }
		end
	end
	table.sort(out, function(a, b) return a.room < b.room end)
	return out
end

-- Every group Amazon lists, by its set of Echos: byKey[key] = { user = {...}, ours = {...} }
function Combos.groupsByKey()
	local reg = C4Groups.all()
	local byKey = {}
	for _, d in pairs(Agent.devs or {}) do
		-- groups Amazon makes and changes by itself (Everywhere) are never a match
		if (d.group and d.serial and type(d.members) == 'table' and #d.members >= 2 and not d.automatic) then
			local key = memberKey(d.members)
			byKey[key] = byKey[key] or { user = {}, ours = {} }
			local g = { serial = d.serial, deviceType = d.deviceType or AlexaApi.GROUP_TYPE, members = d.members, label = d.label, name = d.name or d.label }
			if (reg[d.serial]) then table.insert(byKey[key].ours, g) else table.insert(byKey[key].user, g) end
		end
	end
	for _, row in pairs(byKey) do
		table.sort(row.user, function(a, b) if (tostring(a.name) ~= tostring(b.name)) then return tostring(a.name) < tostring(b.name) end return tostring(a.serial) < tostring(b.serial) end)
		table.sort(row.ours, function(a, b) return ((reg[a.serial] or {}).last or 0) > ((reg[b.serial] or {}).last or 0) end)
	end
	return byKey
end

-- The group to use for exactly these Echos (a set: serial -> true), or nil.
-- A user group first, else ours. Groups of ours not yet listed by Amazon (just
-- made) are found from the record.
function Combos.groupFor(want)
	local list = {}
	for serial in pairs(want) do list[#list + 1] = serial end
	local key = setKey(list)
	local row = Combos.groupsByKey()[key]
	if (row and row.user[1]) then local g = row.user[1] return { serial = g.serial, deviceType = g.deviceType, members = g.members, label = g.label, kind = 'user' } end
	if (row and row.ours[1]) then local g = row.ours[1] return { serial = g.serial, deviceType = AlexaApi.GROUP_TYPE, members = g.members, label = (C4Groups.all()[g.serial] or {}).name or g.label, kind = 'ours' } end
	for serial, e in pairs(C4Groups.all()) do
		if (memberKey(e.members) == key) then return { serial = serial, deviceType = AlexaApi.GROUP_TYPE, members = e.members, label = e.name, kind = 'ours' } end
	end
	return nil
end

-- After each read of Amazon's groups: bring our record in line with them.
function Combos.sync(now)
	now = now or os.time()
	local reg = C4Groups.all()
	local listed = {}
	for _, d in pairs(Agent.devs or {}) do if (d.group and d.serial) then listed[d.serial] = d end end
	local changed = false
	for serial, e in pairs(reg) do
		local d = listed[serial]
		if (d == nil) then
			-- deleted in the app (or by us): forget it, unless just made
			if (Agent.devsLoaded and now - (e.made or e.last or 0) > 120) then
				reg[serial] = nil changed = true
				Combos.note = string.format('%s %s is no longer on the account: removed from the table', os.date('%H:%M:%S'), tostring(e.name))
			end
		elseif ((d.name and e.name and d.name ~= e.name) or (type(d.members) == 'table' and #d.members > 0 and memberKey(d.members) ~= memberKey(e.members))) then
			-- renamed or edited in the Alexa app: it is the user's now, never purged
			reg[serial] = nil changed = true
			Combos.setUserOwned(serial)
			Combos.note = string.format('%s %s was changed in the Alexa app: now treated as the user\'s group', os.date('%H:%M:%S'), tostring(e.name))
		end
	end
	-- groups named "C4 - ..." on the account but not in the record (after a
	-- reinstall) are taken back as ours, unless a user group has the same Echos
	local byKey = Combos.groupsByKey()
	for serial, d in pairs(listed) do
		if (reg[serial] == nil and type(d.name) == 'string' and string.sub(d.name, 1, #C4Groups.PREFIX) == C4Groups.PREFIX and type(d.members) == 'table' and not Combos.forgotten(serial)) then
			reg[serial] = { name = d.name, members = d.members, last = now, made = now } changed = true
		end
	end
	byKey = Combos.groupsByKey()
	-- ours made redundant by a user group with the same Echos: remove once idle
	for _, row in pairs(byKey) do
		if (row.user[1]) then
			for _, g in ipairs(row.ours) do
				local e = reg[g.serial]
				if (e and not e.deleting and not C4Groups.isPlaying(g.serial)) then
					e.deleting = true
					Combos.note = string.format('%s %s has the same Echos as the user\'s %s: removing ours', os.date('%H:%M:%S'), tostring(e.name), tostring(row.user[1].name))
					C4Groups.delete(g.serial, function(ok) if (not ok and reg[g.serial]) then reg[g.serial].deleting = nil end end)
				end
			end
		end
	end
	if (changed) then C4Groups.save() end
end
-- A "C4 - " group the user changed is theirs for good, even if its name still starts with "C4 - ".
function Combos.userOwnedSet()
	if (Combos.userOwned == nil) then
		Combos.userOwned = {}
		local kept = AgentKept and AgentKept('AgentUserOwnedGroups')
		for serial in string.gmatch(tostring(kept or ''), '[^,]+') do Combos.userOwned[serial] = true end
	end
	return Combos.userOwned
end
function Combos.setUserOwned(serial)
	local set = Combos.userOwnedSet()
	set[serial] = true
	local list = {}
	for k in pairs(set) do list[#list + 1] = k end
	table.sort(list)
	if (AgentKeep) then AgentKeep('AgentUserOwnedGroups', table.concat(list, ',')) end
end
function Combos.forgotten(serial) return Combos.userOwnedSet()[serial] == true end
C4Groups.adopt = function() Combos.sync() end

-- Report: every combination (up to MAX_FULL Echo Devices) and its group.
function Combos.reportLines()
	local echos = Combos.echos()
	local n = #echos
	local byKey = Combos.groupsByKey()
	local lines = {}
	if (n < 2) then return { 'fewer than two Echo Devices: no combinations' } end
	if (n > Combos.MAX_FULL) then
		lines[1] = string.format('%d Echo Devices: rows are made as needed (only combinations with a group are listed)', n)
	end
	local have, total = 0, 0
	local function row(set)
		local serials, rooms = {}, {}
		for _, e in ipairs(set) do serials[#serials + 1] = e.serial rooms[#rooms + 1] = e.room end
		local r = byKey[setKey(serials)]
		local what = 'no group yet'
		if (r and r.user[1]) then
			what = string.format('%s (user\'s)%s', tostring(r.user[1].name), (#r.user > 1) and string.format(', %d more user groups with the same Echos', #r.user - 1) or '')
			if (r.ours[1]) then what = what .. ', ours to remove: ' .. tostring(r.ours[1].name) end
		elseif (r and r.ours[1]) then
			local e = C4Groups.all()[r.ours[1].serial] or {}
			what = string.format('%s (ours, last used %s)', tostring(e.name or r.ours[1].name), e.last and os.date('%Y-%m-%d %H:%M', e.last) or 'never')
		end
		total = total + 1
		if (what ~= 'no group yet') then have = have + 1 end
		if (n <= Combos.MAX_FULL or what ~= 'no group yet') then lines[#lines + 1] = table.concat(rooms, ' + ') .. ': ' .. what end
	end
	if (n <= Combos.MAX_FULL) then
		for mask = 1, (2 ^ n) - 1 do
			local set, m = {}, mask
			for i = 1, n do
				if (m % 2 == 1) then set[#set + 1] = echos[i] end
				m = math.floor(m / 2)
			end
			if (#set >= 2) then row(set) end
		end
	else
		for key in pairs(byKey) do
			local set = {}
			for _, e in ipairs(echos) do if (string.find(',' .. key .. ',', ',' .. e.serial .. ',', 1, true)) then set[#set + 1] = e end end
			if (#set >= 2 and memberKey(set) == key) then row(set) end
		end
	end
	table.insert(lines, 1, string.format('%d Echo Devices, %d combinations, %d with a group', n, (n <= Combos.MAX_FULL) and total or ((2 ^ n) - n - 1), have))
	if (Combos.note) then lines[#lines + 1] = Combos.note end
	return lines
end

-- The empty Alexa group (room) C4 that earlier versions made as the parent of
-- their speaker groups: found by name only, never made now. done(id) or done(nil)
function C4Groups.findSpace(done)
	AlexaApi.raw('GET', '/api/phoenix/group/', '', function(code, body)
		if (code ~= 200) then done(nil) return end
		local t = AlexaJsonDecode(body or '')
		for _, g in ipairs(type(t) == 'table' and type(t.applianceGroups) == 'table' and t.applianceGroups or {}) do
			if (type(g) == 'table' and g.name == AlexaApi.SPACE_NAME and g.groupId and type(g.applianceIds) == 'table' and #g.applianceIds == 0) then return done(g.groupId) end
		end
		done(nil)
	end)
end

-- (old) The Alexa group (space) C4: found by name, made once with no Echos. done(id) or done(nil, why)
function C4Groups.space(done)
	AlexaApi.raw('GET', '/api/phoenix/group/', '', function(code, body)
		if (code ~= 200) then done(nil, 'reading Alexa groups: HTTP ' .. tostring(code)) return end
		local t = AlexaJsonDecode(body or '')
		for _, g in ipairs(type(t) == 'table' and type(t.applianceGroups) == 'table' and t.applianceGroups or {}) do
			if (type(g) == 'table' and g.name == AlexaApi.SPACE_NAME and g.groupId) then C4Groups.spaceId = g.groupId return done(g.groupId, g) end
		end
		AlexaApi.raw('POST', '/api/phoenix/group/', AlexaApi.spaceBody(), function(c2, b2)
			if (not (c2 and c2 >= 200 and c2 < 300)) then done(nil, 'making Alexa group C4: HTTP ' .. tostring(c2)) return end
			local t2 = AlexaJsonDecode(b2 or '')
			local id = type(t2) == 'table' and (t2.groupId or t2.id) or nil
			if (id) then C4Groups.spaceId = id return done(id) end
			C4Groups.space(done)
		end)
	end)
end

-- Make a speaker group and wait until Amazon offers it for the playing music.
-- done(clusterSerial) or done(nil, why)
function C4Groups.create(name, members, dev, task, done, retried)
	do
		local before = {}
		for _, d in pairs(Agent.devs or {}) do if (d.group and d.serial) then before[d.serial] = true end end
		for serial in pairs(C4Groups.all()) do before[serial] = true end
		AlexaApi.raw('POST', AlexaApi.GROUP_CREATE_PATH, AlexaApi.groupBody(name, members, nil), function(code, body)
			if (not (code and code >= 200 and code < 300)) then
				-- a group of that name still exists (e.g. just deleted): try once with " 2"
				if (string.find(tostring(body or ''), 'DUPLICATE', 1, true) and not string.find(name, ' 2$')) then
					C4Groups.create(string.sub(name, 1, 48) .. ' 2', members, dev, task, done, retried)
					return
				end
				-- maybe a limit: drop the least recently used idle C4 group once and try again
				if (not retried and C4Groups.dropOldest(function() C4Groups.create(name, members, dev, task, done, true) end)) then return end
				done(nil, 'HTTP ' .. tostring(code) .. ' ' .. string.sub(tostring(body or ''), 1, 120))
				return
			end
			local want = {}
			for _, m in ipairs(members) do want[m.serial] = true end
			local tries = 0
			local function poll()
				tries = tries + 1
				AlexaApi.get('/api/np/list-targets?deviceSerialNumber=' .. dev.serial .. '&deviceType=' .. dev.deviceType .. '&taskSessionId=' .. urlEncodeAll(task), function(c2, b2)
					local t = (c2 == 200) and AlexaJsonDecode(b2 or '') or nil
					for _, e in ipairs(type(t) == 'table' and type(t.targetList) == 'table' and t.targetList or {}) do
						local ep = type(e) == 'table' and e.endpoint
						if (type(ep) == 'table' and type(ep.memberList) == 'table' and #ep.memberList == #members and type(ep.id) == 'table' and not before[ep.id.deviceSerialNumber]) then
							local all = true
							for _, m in ipairs(ep.memberList) do if (not want[m.deviceSerialNumber]) then all = false end end
							if (all) then
								C4Groups.all()[ep.id.deviceSerialNumber] = { name = name, members = members, last = os.time(), made = os.time() }
								C4Groups.save()
								done(ep.id.deviceSerialNumber)
								return
							end
						end
					end
					if (tries >= 15) then done(nil, 'made but not offered by Amazon after 15 s') return end
					C4:SetTimer(1000, poll)
				end)
			end
			poll()
		end)
	end
end

-- Is a speaker group still on the account? done(true|false|nil when unknown)
function C4Groups.listed(serial, done)
	AlexaApi.raw('GET', '/api/wholeHomeAudio/v1/groups', '', function(code, body)
		if (code ~= 200) then done(nil) return end
		done(string.find(tostring(body or ''), '"id":"' .. tostring(serial) .. '"', 1, true) ~= nil)
	end)
end

-- Delete a speaker group and check that it is gone (Amazon can answer 200 and
-- keep it). Tries the ways in turn. done(ok, how)
C4Groups.DELETE_WAYS = {
	{ 'DELETE', '/api/lemur/tail/%s', '{"clusterType":"A3C9PE6TNYLTCH"}', 'lemur with group type' },
	{ 'DELETE', '/api/lemur/tail/%s', '', 'lemur, no body' },
	{ 'DELETE', '/api/wholeHomeAudio/v1/groups/%s', '', 'whole-home v1' },
}
function C4Groups.delete(serial, done)
	local tried = {}
	local function try(k)
		local w = C4Groups.DELETE_WAYS[k]
		if (w == nil) then
			C4Groups.deleteNote = os.date('%H:%M:%S') .. ' could not delete a C4 group: ' .. table.concat(tried, ', ')
			if (done) then done(false, table.concat(tried, ', ')) end
			return
		end
		AlexaApi.raw(w[1], string.format(w[2], serial), w[3], function(code)
			C4:SetTimer(1500, function()
				C4Groups.listed(serial, function(still)
					tried[#tried + 1] = string.format('%s HTTP %s%s', w[4], tostring(code), still and ' (still there)' or (still == false and ' (gone)' or ''))
					if (still == false) then
						C4Groups.all()[serial] = nil
						C4Groups.save()
						C4Groups.deleteNote = os.date('%H:%M:%S') .. ' deleted with ' .. w[4]
						if (done) then done(true, table.concat(tried, ', ')) end
						return
					end
					try(k + 1)
				end)
			end)
		end)
	end
	try(1)
end

-- Least recently used idle C4 group: delete it, then call after. false when none.
function C4Groups.dropOldest(after)
	local oldest, at
	for serial, e in pairs(C4Groups.all()) do
		if (not C4Groups.isPlaying(serial) and (at == nil or (e.last or 0) < at)) then oldest, at = serial, e.last or 0 end
	end
	if (oldest == nil) then return false end
	C4Groups.note = os.date('%H:%M:%S') .. ' removed the least recently used C4 group to make room'
	C4Groups.delete(oldest, function() after() end)
	return true
end

-- Remove idle C4 groups: all of them (force), or those unused for the set days.
-- Then remove the Alexa group C4 once no C4 group is left.
function C4Groups.purge(force, done)
	C4Groups.adopt()
	local days = C4Groups.days()
	if (not force and days == 0) then if (done) then done('purge after 0 days = never') end return end
	if (days < 0) then days = 0 end
	local list = {}
	for serial, e in pairs(C4Groups.all()) do
		if (not C4Groups.isPlaying(serial) and (force or os.time() - (e.last or os.time()) >= days * 86400)) then list[#list + 1] = serial end
	end
	local removed = 0
	local function nextOne(i)
		if (i > #list) then
			local left = 0
			for _ in pairs(C4Groups.all()) do left = left + 1 end
			C4Groups.note = string.format('%s purge: %d C4 group(s) removed, %d left', os.date('%H:%M:%S'), removed, left)
			if (left == 0) then
				C4Groups.findSpace(function(id)
					if (id == nil) then if (done) then done(C4Groups.note) end return end
					AlexaApi.raw('DELETE', '/api/phoenix/group/' .. id, '', function(code)
						C4Groups.note = C4Groups.note .. string.format(', empty Alexa group C4 from earlier versions removed (HTTP %s)', tostring(code))
						if (done) then done(C4Groups.note) end
					end)
				end)
			elseif (done) then done(C4Groups.note) end
			return
		end
		C4Groups.delete(list[i], function(ok)
			if (ok) then removed = removed + 1 end
			nextOne(i + 1)
		end)
	end
	nextOne(1)
end

function C4Groups.reportLines()
	local lines = {}
	for serial, e in pairs(C4Groups.all()) do
		lines[#lines + 1] = string.format('%s, last used %s%s', tostring(e.name), e.last and os.date('%Y-%m-%d %H:%M', e.last) or 'never', C4Groups.isPlaying(serial) and ', playing' or '')
	end
	table.sort(lines)
	if (C4Groups.note) then lines[#lines + 1] = C4Groups.note end
	if (C4Groups.deleteNote) then lines[#lines + 1] = C4Groups.deleteNote end
	return lines
end

-- Some linked rooms are still on: when the Echos of those rooms are exactly one
-- Echo or exactly one saved group, the music moves there (the Echo of the room
-- turned off drops out). Otherwise every Echo keeps playing.
function Agent.moveTarget(leaderId)
	local leader = Agent.consumers[leaderId]
	local link = Agent.links[leaderId]
	local want, n, task = {}, 0, nil
	-- the rooms Control4 shows with this music: Echos linked to the leader, and
	-- any Echo Device whose room is on the leader's source (even if Amazon no
	-- longer lists its Echo in the music)
	local function together(cid)
		local l, c = Agent.links[cid], Agent.consumers[cid]
		if (l and l.leader == leaderId) then return true end
		return c ~= nil and c.room ~= nil and leader ~= nil and leader.src ~= nil and roomSource(c.room) == leader.src
	end
	Agent.together = together
	for cid in pairs(Agent.consumers) do
		local c = Agent.consumers[cid]
		local d = c and c.label and Agent.devs[c.label]
		if (together(cid) and c and c.room and d and not d.group) then
			task = task or d.npTask
			local sel = roomSource(c.room)
			if (sel and sel ~= 0 and (sel == c.src or (leader and sel == leader.src))) then
				if (not want[d.serial]) then want[d.serial] = d n = n + 1 end
			end
		end
	end
	if (n == 0 or task == nil) then return nil, task end
	local keepOn = {}
	for _, u in ipairs(Agent.unroomedPlaying(leaderId)) do
		if (not want[u.serial]) then want[u.serial] = u n = n + 1 keepOn[#keepOn + 1] = u end
	end
	if (n == 1) then
		for _, d in pairs(want) do return { serial = d.serial, deviceType = d.deviceType, label = d.label }, task end
	end
	-- the combination table: the user's group for exactly these Echos first, else ours
	local set = {}
	for serial in pairs(want) do set[serial] = true end
	local g = Combos.groupFor(set)
	if (g) then
		if (link and link.cluster == g.serial) then return nil, task end -- already playing there
		return g, task
	end
	if (n > 10) then return nil, task end
	local members, rooms = {}, {}
	for cid in pairs(Agent.consumers) do
		local c = Agent.consumers[cid]
		local d = c and c.label and Agent.devs[c.label]
		if (together(cid) and d and want[d.serial] and not members[d.serial]) then
			members[d.serial] = true
			members[#members + 1] = { serial = d.serial, deviceType = d.deviceType }
			local rn
			pcall(function() rn = C4:GetDeviceDisplayName(c.room) end)
			rooms[#rooms + 1] = tostring(rn or ('Room ' .. tostring(c.room)))
		end
	end
	for _, u in ipairs(keepOn) do
		if (not members[u.serial]) then
			members[u.serial] = true
			members[#members + 1] = { serial = u.serial, deviceType = u.deviceType }
			rooms[#rooms + 1] = tostring(u.label)
		end
	end
	table.sort(rooms)
	return { create = true, members = members, label = C4Groups.nameFor(rooms) }, task
end

local maskIds
-- A room follows whether its Echo really plays. A follower room that is off
-- while its Echo is still in the music (the drop wasn't possible, was refused
-- or failed) is put back on the leader's source: only Control4's room
-- selection, nothing is sent to Amazon and the music isn't touched.
-- Right after a failed drop, and on every shared check once the room has been
-- off RELINK_AFTER_S with no move under way.
local RELINK_AFTER_S, RELINK_AGAIN_S = 12, 60
Agent.offSince = Agent.offSince or {}
Agent.relinkedAt = Agent.relinkedAt or {}
function Agent.relinkRooms(leaderId, why, now)
	now = now or os.time()
	-- music being moved to one Echo after every room went off: no room is put back
	if (Agent.parkingUntil and now < Agent.parkingUntil) then return 0 end
	local moving = Agent.movingSince and (now - Agent.movingSince) < 20
	local n = 0
	for cid, l in pairs(Agent.links or {}) do
		local c, leader = Agent.consumers[cid], Agent.consumers[l.leader]
		local cl = Agent.clusters and Agent.clusters[l.cluster]
		local playing = cl and cl.state == 'PLAYING' and Agent.linkedRoomsOn(l.leader) > 0
		if (playing and l.role == 'follower' and (leaderId == nil or l.leader == leaderId) and c and c.room and leader and leader.src) then
			local sel = roomSource(c.room)
			if (sel == nil or sel == 0) then
				Agent.offSince[cid] = Agent.offSince[cid] or now
				local due = (why ~= nil) or (not moving and not Agent.roomOffTimers[l.leader] and now - Agent.offSince[cid] >= RELINK_AFTER_S)
				if (due and (Agent.relinkedAt[cid] == nil or now - Agent.relinkedAt[cid] >= RELINK_AGAIN_S)) then
					Agent.relinkedAt[cid] = now
					pcall(function() C4:SendToDevice(c.room, 'SELECT_AUDIO_DEVICE', { deviceid = tostring(leader.src) }) end)
					Agent.lastRelink = string.format('%s %s back on the group\'s source (%s; its Echo still plays)', os.date('%H:%M:%S'), tostring(c.label), why or 'room off but Echo still in the music')
					n = n + 1
				end
			else
				Agent.offSince[cid] = nil
			end
		else
			Agent.offSince[cid] = nil
		end
	end
	return n
end
-- The other way round: an Echo that leaves the music by itself while the rest
-- play on (stopped by voice, dropped by Amazon) has its Control4 room turned off
-- when that room is still on the group's source. Only after LEFT_CHECKS shared
-- checks in a row and with no move under way, so a short dropout or a move
-- doesn't turn a room off. Nothing is sent to Amazon.
local LEFT_CHECKS = 2
Agent.leftFrom = Agent.leftFrom or {}
function Agent.roomsLeft(prevLinks, now)
	now = now or os.time()
	-- Echos that were followers and are no longer in any group
	for cid, l in pairs(prevLinks or {}) do
		if (l.role == 'follower' and Agent.links[cid] == nil and Agent.leftFrom[cid] == nil) then
			local leader = Agent.consumers[l.leader]
			if (leader and leader.src) then Agent.leftFrom[cid] = { src = leader.src, leader = l.leader, checks = 0 } end
		end
	end
	local moving = Agent.movingSince and (now - Agent.movingSince) < 20
	for cid, e in pairs(Agent.leftFrom) do
		local c, ll = Agent.consumers[cid], Agent.links[e.leader]
		local cl = ll and Agent.clusters and Agent.clusters[ll.cluster]
		-- the music still plays on the rest (its leader still leads a playing group,
		-- or still plays alone with its room on that source)
		local leaderDev = Agent.consumers[e.leader]
		local ldev = leaderDev and leaderDev.label and Agent.devs[leaderDev.label]
		local stillPlays = (cl and cl.state == 'PLAYING') or (ldev and ldev.npState == 'PLAYING')
		local sel = c and c.room and roomSource(c.room)
		if (Agent.links[cid] ~= nil or c == nil or sel ~= e.src or not stillPlays) then
			Agent.leftFrom[cid] = nil
		elseif (not moving) then
			e.checks = e.checks + 1
			if (e.checks >= LEFT_CHECKS) then
				Agent.leftFrom[cid] = nil
				pcall(function() C4:SendToDevice(c.room, 'ROOM_OFF', {}) end)
				Agent.lastLeft = string.format('%s %s turned off: its Echo left the music by itself (the rest play on)', os.date('%H:%M:%S'), tostring(c.label))
				dbg('%s', Agent.lastLeft)
			end
		end
	end
end

local function relinkAfterFail(leaderId, why)
	Agent.movingSince = nil
	C4:SetTimer(1500, function() pcall(Agent.relinkRooms, leaderId, why) end)
end
Agent.relinkAfterFail = relinkAfterFail

-- Move history: the last moves, newest first, for the report.
Agent.moveHistory = Agent.moveHistory or {}
function Agent.logMove(text)
	table.insert(Agent.moveHistory, 1, os.date('%H:%M:%S') .. ' ' .. tostring(text))
	while (#Agent.moveHistory > 8) do table.remove(Agent.moveHistory) end
end

-- Groups held from deletion: a move to them is pending or failed, recently.
Agent.groupHold = Agent.groupHold or {}
Agent.GROUP_HOLD_S = 300
function Agent.holdGroup(serial) if (serial) then Agent.groupHold[tostring(serial)] = os.time() end end
function Agent.groupHeld(serial)
	local t = serial and Agent.groupHold[tostring(serial)]
	if (t and os.time() - t < Agent.GROUP_HOLD_S) then return true end
	-- the group a session plays on right now
	local cl = Agent.clusters and Agent.clusters[serial]
	if (cl and LINK_STATES[cl.state]) then return true end
	return false
end

-- Sessions whose pause came from our own failed move: never a person's pause.
Agent.failedTasks = Agent.failedTasks or {}

-- Where a session plays now, as a move target: the group Amazon reports for
-- it with its Echos, or the one Echo. nil when the session isn't read.
function Agent.sessionTarget(task)
	if (task == nil) then return nil end
	for key, cl in pairs(Agent.clusters or {}) do
		if (cl.task == task) then
			local label = tostring(key)
			for l, d in pairs(Agent.devs or {}) do if (d.serial == key) then label = l end end
			for k, e in pairs(C4Groups.all()) do if (k == key) then label = tostring(e.name) end end
			local members = cl.members
			if (members and #members < 2) then members = nil end
			return { serial = key, deviceType = cl.deviceType, members = members, label = label }
		end
	end
	return nil
end

-- After a failed move: read the session first. If Amazon lists the target
-- with it, send the move once more; otherwise put the music back where it
-- played before the move (the group as Amazon reported it then, with its
-- Echos). One retry and one put-back at most.
function Agent.recoverMove(task, target, from, dev, castFn, note)
	Agent.failedTasks[task] = os.time()
	Agent.holdGroup(target.serial)
	C4:SetTimer(3000, function()
		local function decide()
			local listed = false
			for _, cl in pairs(Agent.clusters or {}) do
				if (cl.task == task and (cl.serial == target.serial or (cl.listed and cl.listed[tostring(target.serial)]))) then listed = true end
			end
			if (listed) then
				note('move failed, Amazon lists the target with the music: sending it once more')
				Agent.logMove('retry to ' .. tostring(target.label))
				castFn(target, function(ok)
					if (not ok and from) then
						Agent.logMove('put back on ' .. tostring(from.label))
						castFn(from, nil, true)
					end
				end)
			elseif (from) then
				note('move failed, target not listed with the music: putting it back on ' .. tostring(from.label))
				Agent.logMove('put back on ' .. tostring(from.label))
				castFn(from, nil, true)
			else
				note('move failed, and where the music played before is not known: nothing more sent')
				Agent.endChange('move failed')
			end
		end
		if (Agent.npCheckNow) then Agent.npCheckNow(decide) else decide() end
	end)
end

-- One group change at a time (Steven: queue the commands so a change never
-- starts before the last one settled). A change is a move with whatever it
-- needs (making a group, waiting for Amazon to list it, a retry or a put-back).
-- It ends when a read shows the session on exactly the wanted Echos with the
-- target listed, or after CHANGE_LIMIT_S. Rooms added or turned off meanwhile
-- are kept per speaker group, newest state only, and run as one move when the
-- change ends. Every room off stops the music at once and drops what waits.
-- Nothing is sent before the first read after a start (init, update, reboot).
Agent.change = Agent.change or { pending = {} }
Agent.CHANGE_LIMIT_S = 30
function Agent.changeBusy()
	local c = Agent.change
	if (c.busy and c.since and os.time() - c.since >= Agent.CHANGE_LIMIT_S) then
		Agent.logMove('change took too long, queue released: ' .. tostring(c.busy))
		c.busy, c.since = nil, nil
	end
	return c.busy ~= nil
end
function Agent.beginChange(kind)
	local c = Agent.change
	c.busy, c.since, c.n = kind, os.time(), (c.n or 0) + 1
	c.startMs = AlexaNowMs()
	local n = c.n
	C4:SetTimer(Agent.CHANGE_LIMIT_S * 1000 + 500, function()
		if (c.n == n and c.busy) then Agent.endChange('time limit, not confirmed') end
	end)
end
function Agent.endChange(how)
	local c = Agent.change
	if (not c.busy) then return end
	local secs = c.startMs and (AlexaNowMs() - c.startMs) / 1000 or 0
	Agent.logMove(string.format('%s %s after %.1f s', tostring(c.busy), tostring(how), secs))
	c.busy, c.since = nil, nil
	c.lastSettle = string.format('%s %s after %.1f s', tostring(how), os.date('%H:%M:%S'), secs)
	C4:SetTimer(500, function() pcall(Agent.runPending) end)
end
-- true when the change was kept for later
function Agent.queueChange(kind, leaderId, adding)
	local ready = Agent.np and Agent.np.at ~= nil
	if (ready and not Agent.changeBusy()) then return false end
	local c = Agent.change
	local p = c.pending[leaderId] or { join = {} }
	if (kind == 'join') then for cid in pairs(adding or {}) do p.join[cid] = true end p.hasJoin = true else p.off = true end
	c.pending[leaderId] = p
	Agent.logMove(string.format('%s waits (%s)', kind == 'join' and 'room added' or 'room off', ready and ('until ' .. tostring(c.busy) .. ' settles') or 'until the first read'))
	return true
end
function Agent.runPending()
	if (Agent.changeBusy() or not (Agent.np and Agent.np.at)) then return end
	for leaderId, p in pairs(Agent.change.pending) do
		Agent.change.pending[leaderId] = nil
		-- a room add recomputes the Echos from every room on now, so it also covers rooms turned off meanwhile
		if (p.hasJoin) then Agent.addRooms(leaderId, p.join)
		elseif (p.off) then
			local on = Agent.linkedRoomsOn(leaderId)
			if (on > 0) then Agent.moveToRoomsOn(leaderId, on) end
		end
		return -- one at a time
	end
end
function Agent.dropPending(why)
	if (next(Agent.change.pending) ~= nil) then Agent.logMove('waiting changes dropped: ' .. tostring(why)) end
	Agent.change.pending = {}
end
-- Settled: a read shows the session on exactly the target's Echos, with the target listed.
-- An Echo that isn't wanted turning up in the session (two reads in a row), or
-- the session never settling on the wanted Echos, counts as a failed move:
-- onWrong (the put-back) runs then.
function Agent.settle(task, target, onWrong)
	local want = {}
	local n = 0
	for _, m in ipairs(target.members or { { serial = target.serial } }) do want[m.serial] = true n = n + 1 end
	local tries, extraReads = 0, 0
	local function wrong(why)
		Agent.logMove('session not on the wanted Echos (' .. why .. ')')
		if (onWrong) then Agent.failedTasks[task] = os.time() Agent.holdGroup(target.serial) onWrong() else Agent.endChange('not confirmed') end
	end
	local function check()
		tries = tries + 1
		local ok, extra = false, false
		for _, cl in pairs(Agent.clusters or {}) do
			if (cl.task == task and (cl.serial == target.serial or (cl.listed and cl.listed[tostring(target.serial)]) or not target.members)) then
				local same, k = true, 0
				for _, m in ipairs(cl.members or {}) do k = k + 1 if (not want[m.serial]) then same = false extra = true end end
				if (not target.members and k == 0 and cl.serial == target.serial) then k = 1 end
				if (same and k == n) then ok = true end
			end
		end
		if (ok) then return Agent.endChange('settled') end
		extraReads = extra and (extraReads + 1) or 0
		if (extraReads >= 2) then return wrong('an Echo that was not asked for is in it') end
		if (tries >= 10) then return wrong('never settled') end
		C4:SetTimer(2000, function() Agent.npCheckNow(check) end)
	end
	C4:SetTimer(1500, function() Agent.npCheckNow(check) end)
end

-- Wait until Amazon lists a new group as a place for the session before the
-- move (up to WAIT_LISTED_S checks a second apart), then move anyway.
Agent.WAIT_LISTED_S = 8
function Agent.listedMembers(body, serial)
	local t = AlexaJsonDecode(body or '')
	for _, e in ipairs(type(t) == 'table' and type(t.targetList) == 'table' and t.targetList or {}) do
		local ep = type(e) == 'table' and e.endpoint
		if (type(ep) == 'table' and type(ep.id) == 'table' and tostring(ep.id.deviceSerialNumber) == tostring(serial)) then
			local m = {}
			for _, x in ipairs(type(ep.memberList) == 'table' and ep.memberList or {}) do m[#m + 1] = x.deviceSerialNumber end
			return m
		end
	end
	return nil
end
function Agent.sameMembers(list, members)
	if (list == nil) then return false end
	local want, n = {}, 0
	for _, m in ipairs(members or {}) do want[m.serial] = true n = n + 1 end
	if (#list ~= n) then return false end
	for _, x in ipairs(list) do if (not want[x]) then return false end end
	return true
end
-- done(found, tries, wrongMembers)
function Agent.waitListed(task, dev, serial, done, members)
	local tries, finished = 0, false
	local function finish(found) if (finished) then return end finished = true done(found, tries) end
	local function poll()
		if (finished) then return end
		tries = tries + 1
		if (dev == nil or dev.serial == nil) then return finish(false) end
		AlexaApi.get('/api/np/list-targets?deviceSerialNumber=' .. dev.serial .. '&deviceType=' .. dev.deviceType .. '&taskSessionId=' .. Agent.urlEncode(tostring(task)), function(code, body)
			if (finished) then return end
			if (code == 200) then
				local list = Agent.listedMembers(body, serial)
				if (list and (members == nil or Agent.sameMembers(list, members))) then return finish(true) end
				if (list and members) then finished = true return done(false, tries, true) end
			end
			if (tries >= Agent.WAIT_LISTED_S) then return finish(false) end
			C4:SetTimer(1000, poll)
		end)
	end
	-- a safety net in case an answer never comes
	C4:SetTimer((Agent.WAIT_LISTED_S + 4) * 1000, function() finish(false) end)
	poll()
end

function Agent.moveToRoomsOn(leaderId, on)
	if (Agent.queueChange('off', leaderId)) then return end
	local target, task = Agent.moveTarget(leaderId)
	if (target == nil) then
		Agent.lastLinkNote = os.date('%H:%M:%S') .. ' one room off, ' .. on .. ' linked room(s) still on, no single Echo or saved group matches: every Echo keeps playing'
		dbg('%s', Agent.lastLinkNote)
		relinkAfterFail(leaderId, 'no move possible')
		return
	end
	if (task and Agent.refusedTask == task) then
		Agent.lastLinkNote = os.date('%H:%M:%S') .. ' one room off: Amazon refused a move of this music before, so no new move is sent until it starts again: every Echo keeps playing'
		dbg('%s', Agent.lastLinkNote)
		relinkAfterFail(leaderId, 'move refused earlier')
		return
	end
	local leader = Agent.consumers[leaderId]
	local dev = leader and leader.label and Agent.devs[leader.label]
	if (target.create) then
		if (Properties['Make C4 Groups'] == 'Off') then
			Agent.lastLinkNote = os.date('%H:%M:%S') .. ' one room off, ' .. on .. ' linked room(s) still on, no single Echo or saved group matches and Make C4 Groups is Off: every Echo keeps playing'
			relinkAfterFail(leaderId, 'Make C4 Groups is Off')
			return
		end
		local t0 = AlexaNowMs()
		Agent.movingSince = os.time()
		C4Groups.create(target.label, target.members, dev, task, function(serial, why)
			if (serial == nil) then
				Agent.lastLinkNote = string.format('%s one room off: could not make %s (%s): every Echo keeps playing', os.date('%H:%M:%S'), target.label, tostring(why))
				dbg('%s', Agent.lastLinkNote)
				relinkAfterFail(leaderId, 'group not made')
				return
			end
			local made = string.format('made in %.1f s', (AlexaNowMs() - t0) / 1000)
			Agent.moveCast(task, { serial = serial, deviceType = AlexaApi.GROUP_TYPE, members = target.members, label = target.label }, dev, made, nil, leaderId)
		end)
		return
	end
	Agent.movingSince = os.time()
	Agent.moveCast(task, target, dev, nil, nil, leaderId)
end

-- After a move (answered or not), read the session back and report which groups
-- and Echos it is on: Amazon can answer 500 and still half do a move.
function Agent.sessionGroups(body, task)
	local found = {}
	body = tostring(body or '')
	local t = AlexaJsonDecode(body)
	for _, ms in ipairs(type(t) == 'table' and type(t.mediaSessionList) == 'table' and t.mediaSessionList or {}) do
		if (type(ms) == 'table' and (task == nil or ms.taskSessionId == nil or ms.taskSessionId == task)) then
			for _, ep in ipairs(type(ms.endpointList) == 'table' and ms.endpointList or {}) do
				if (type(ep) == 'table' and type(ep.memberList) == 'table' and type(ep.id) == 'table' and ep.id.deviceSerialNumber) then
					found[#found + 1] = tostring(ep.id.deviceSerialNumber)
				end
			end
		end
	end
	return found
end

function Agent.moveReadBack(task, target, dev, extra, second)
	local d = Agent.appController() or dev
	if (d == nil or d.serial == nil) then return end
	AlexaApi.get('/api/np/list-media-sessions?deviceSerialNumber=' .. d.serial .. '&deviceType=' .. d.deviceType, function(code, body)
		if (code ~= 200) then return end
		local groups = Agent.sessionGroups(body, task)
		local echos = 0
		local t = AlexaJsonDecode(body or '')
		for _, ms in ipairs(type(t) == 'table' and type(t.mediaSessionList) == 'table' and t.mediaSessionList or {}) do
			if (type(ms) == 'table' and (ms.taskSessionId == nil or ms.taskSessionId == task)) then
				for _, ep in ipairs(type(ms.endpointList) == 'table' and ms.endpointList or {}) do
					if (type(ep) == 'table' and ep.memberList == nil) then echos = echos + 1 end
				end
			end
		end
		local other = 0
		for _, g in ipairs(groups) do if (g ~= tostring(target.serial)) then other = other + 1 end end
		Agent.lastMoveCheck = string.format('%s read back: session on %d Echo(s), %d group(s) listed%s', os.date('%H:%M:%S'), echos, #groups, other > 0 and (', ' .. other .. ' not the target') or '')

	end)
end

-- What the music plays on now, by id, as the Alexa app names its controller:
-- the session's group when it plays on one, else the Echo asked about.
function Agent.sessionController(task, dev)
	for _, cl in pairs(Agent.clusters or {}) do
		if (cl.task and task and cl.task == task and cl.serial) then return { serial = cl.serial, deviceType = cl.deviceType, kind = 'group id' } end
	end
	if (dev and dev.serial) then return { serial = dev.serial, deviceType = dev.deviceType, kind = 'Echo id' } end
	return nil
end

-- The Alexa app names itself (its own sign-in) as a move's controller. This
-- agent's sign-in is listed by Amazon as an Alexa app device: the one saved at
-- sign-in, else the only one named "...Control4...". nil when not found.
function Agent.appController()
	local saved = PersistData and PersistData.alexaAppSerial
	local named = {}
	for _, a in ipairs(AlexaApi.appIdentities or {}) do
		if (saved and a.serial == saved) then return { serial = a.serial, deviceType = a.deviceType, kind = 'this sign-in' } end
		if (a.mine) then named[#named + 1] = a end
	end
	if (#named == 1) then return { serial = named[1].serial, deviceType = named[1].deviceType, kind = 'this sign-in' } end
	return nil
end

-- Report: the sign-ins of this kind Amazon lists (Alexa app device type),
-- and the one this agent saved at sign-in, masked.
function Agent.appIdentityLine()
	local list = AlexaApi.appIdentities
	local saved = PersistData and PersistData.alexaAppSerial
	local parts = {}
	for _, a in ipairs(list or {}) do
		local tag = (saved and a.serial == saved) and 'saved at sign-in' or (a.mine and 'named Control4' or 'other')
		parts[#parts + 1] = string.format('...%s "%s" (%s)', string.sub(tostring(a.serial), -2), tostring(a.name or ''), tag)
	end
	local ctl = Agent.appController()
	return string.format('%d listed%s; move controller: %s; saved at sign-in: %s',  #parts, #parts > 0 and (': ' .. table.concat(parts, ', ')) or '', ctl and ('this sign-in ...' .. string.sub(tostring(ctl.serial), -2)) or 'none found, so no moves are sent', saved and ('...' .. string.sub(saved, -2)) or 'none (signed in before this build)')
end

function Agent.moveCast(task, target, dev, extra, second, leaderId, recovering, after)
	Agent.controlAt = os.time()
	local from = (not recovering) and Agent.sessionTarget(task) or nil
	if (not recovering) then Agent.beginChange('room off') end
	local app = Agent.appController()
	if (app == nil) then
		relinkAfterFail(leaderId, 'no move sent')
		Agent.endChange('no move sent')
		-- naming the playing group as controller is suspected of leaving Amazon's
		-- record of the session half moved: no move without this agent's own sign-in
		Agent.lastLinkNote = string.format('%s one room off: no move sent to %s: this agent\'s own Amazon sign-in was not found in the device list (see App identity)', os.date('%H:%M:%S'), tostring(target.label))
		dbg('%s', Agent.lastLinkNote)
		return
	end
	AlexaApi.cast(task, target, function(code, how, body)
		local okMove = code and code >= 200 and code < 300
		local why = ''
		if (not okMove and body and body ~= '') then why = ', Amazon said: ' .. string.sub(maskIds(tostring(body)), 1, 160) end
		Agent.lastLinkNote = string.format('%s one room off: %s %s (HTTP %s, target %s%s%s)', os.date('%H:%M:%S'),
			okMove and 'music moved to' or 'could not move music to', tostring(target.label), tostring(code), tostring(how), extra and (', ' .. extra) or '', why)
		dbg('%s', Agent.lastLinkNote)
		Agent.logMove(string.format('room off: %s %s, HTTP %s', recovering and 'again' or 'to', tostring(target.label), tostring(code)))
		if (after) then after(okMove) end
		if (okMove) then
			C4Groups.used(target.serial)
			Agent.settle(task, target, (not recovering and from) and function()
				Agent.lastLinkNote = os.date('%H:%M:%S') .. ' one room off: the music is not on exactly the wanted Echos: putting it back on ' .. tostring(from.label)
				Agent.logMove('put back on ' .. tostring(from.label))
				Agent.moveCast(task, from, dev, nil, nil, leaderId, true)
			end or nil)
		elseif (task) then Agent.refusedTask = task end
		if (not okMove and recovering and after == nil) then Agent.endChange('put back failed') end
		if (not okMove and not task) then Agent.endChange('move refused') end
		if (not okMove) then relinkAfterFail(leaderId, 'move refused') end
		if (not okMove and not recovering and task) then
			Agent.recoverMove(task, target, from, dev, function(t, cb) Agent.moveCast(task, t, dev, nil, nil, leaderId, true, cb) end,
				function(text) Agent.lastLinkNote = os.date('%H:%M:%S') .. ' one room off: ' .. text dbg('%s', Agent.lastLinkNote) end)
		end
		C4:SetTimer(3000, function()
			if (Agent.npCheck) then pcall(Agent.npCheck) end
			Agent.moveReadBack(task, target, dev, extra, second)
		end)
	end, dev, { controllerId = app, asId = app })
end

-- A room with its own Echo Device picked another Echo Device's source: add this
-- room's Echo to that music by moving it to one Echo group made of every room
-- now on it (a saved group, a C4 group made before, or a new C4 group).
-- Rooms the agent links itself never get here: their Echo Device is a follower.
Agent.joinTimers = Agent.joinTimers or {}
Agent.joinWait = Agent.joinWait or {}
function Agent.roomJoin(id, src)
	Agent.controlAt = os.time()
	local joiner = Agent.consumers[id]
	if (joiner == nil or src == nil or joiner.src == src) then return end
	local leaderId
	for cid, c in pairs(Agent.consumers) do if (c.src == src and c.np) then leaderId = cid end end
	if (leaderId == nil) then return end -- not an Echo Device's source
	local l = Agent.links[id]
	if (l and l.leader == leaderId) then return end -- already playing together
	local ll = Agent.links[leaderId]
	if (ll and ll.leader and ll.leader ~= leaderId) then leaderId = ll.leader end
	if (Agent.links[leaderId] and Agent.links[leaderId].groupDevice) then
		Agent.lastJoinNote = os.date('%H:%M:%S') .. ' room joined a saved group device: not changed'
		return
	end
	Agent.joinWait[leaderId] = Agent.joinWait[leaderId] or {}
	Agent.joinWait[leaderId][id] = true
	if (Agent.joinTimers[leaderId]) then return end
	-- wait a moment so rooms added together become one group
	Agent.joinTimers[leaderId] = C4:SetTimer(2000, function()
		Agent.joinTimers[leaderId] = nil
		local adding = Agent.joinWait[leaderId] or {}
		Agent.joinWait[leaderId] = nil
		Agent.addRooms(leaderId, adding)
	end)
end

function Agent.addRooms(leaderId, adding)
	if (Agent.queueChange('join', leaderId, adding)) then return end
	local leader = Agent.consumers[leaderId]
	local ldev = leader and leader.label and Agent.devs[leader.label]
	if (ldev == nil or ldev.group) then return end
	local task = ldev.npTask
	if (task == nil) then
		Agent.lastJoinNote = os.date('%H:%M:%S') .. ' room joined, but nothing is playing on that Echo: nothing moved'
		return
	end
	local want, n, members, rooms = {}, 0, {}, {}
	local function addConsumer(cid)
		local c = Agent.consumers[cid]
		local d = c and c.label and Agent.devs[c.label]
		if (c == nil or d == nil or d.group or want[d.serial]) then return end
		local sel = c.room and roomSource(c.room)
		if (cid ~= leaderId and not (sel and sel ~= 0 and (sel == c.src or sel == leader.src))) then return end
		want[d.serial] = d n = n + 1
		members[#members + 1] = { serial = d.serial, deviceType = d.deviceType }
		local rn
		pcall(function() rn = C4:GetDeviceDisplayName(c.room) end)
		rooms[#rooms + 1] = tostring(rn or ('Room ' .. tostring(c.room)))
	end
	addConsumer(leaderId)
	for cid, l in pairs(Agent.links) do if (l.leader == leaderId) then addConsumer(cid) end end
	-- rooms Control4 shows on this music although Amazon no longer lists their Echo
	for cid, c in pairs(Agent.consumers) do
		if (cid ~= leaderId and c.room and leader.src and roomSource(c.room) == leader.src) then addConsumer(cid) end
	end
	for cid in pairs(adding) do addConsumer(cid) end
	-- Echos playing with no Echo Device room stay in the music
	for _, u in ipairs(Agent.unroomedPlaying(leaderId)) do
		if (not want[u.serial]) then
			want[u.serial] = u n = n + 1
			members[#members + 1] = { serial = u.serial, deviceType = u.deviceType }
			rooms[#rooms + 1] = tostring(u.label)
		end
	end
	if (n < 2 or n > 10) then return end
	local link = Agent.links[leaderId]
	-- the combination table: the user's group for exactly these Echos first, else ours
	local target = Combos.groupFor(want)
	if (link and target and link.cluster == target.serial) then return end
	local function note(fmt, ...) Agent.lastJoinNote = os.date('%H:%M:%S') .. ' ' .. string.format(fmt, ...) dbg('%s', Agent.lastJoinNote) end
	-- where the music plays before this move, as Amazon reports it
	local from = Agent.sessionTarget(task)
	-- the same request as a room-off move: this agent's own sign-in as the
	-- controller, the targets read as it, the group followed by its Echos
	local cast
	cast = function(t, extra, recovering, after)
		local app = Agent.appController()
		if (app == nil) then note('room added: no move sent to %s: this agent\'s own Amazon sign-in was not found (see App identity)', tostring(t.label)) Agent.endChange('no move sent') return end
		AlexaApi.cast(task, t, function(code, how, body)
			local okMove = code and code >= 200 and code < 300
			local why = ''
			if (not okMove and body and body ~= '') then why = ', Amazon said: ' .. string.sub(maskIds(tostring(body)), 1, 160) end
			note('room added: %s %s (HTTP %s, target %s%s%s)', okMove and 'music moved to' or 'could not move music to', tostring(t.label), tostring(code), tostring(how), extra and (', ' .. extra) or '', why)
			Agent.logMove(string.format('room added: %s %s, HTTP %s%s', recovering and 'again' or 'to', tostring(t.label), tostring(code), extra and (', ' .. extra) or ''))
			if (after) then after(okMove) end
			if (okMove) then
				C4Groups.used(t.serial)
				Agent.settle(task, t, (not recovering and from) and function()
					note('room added: the music is not on exactly the wanted Echos: putting it back on %s', tostring(from.label))
					Agent.logMove('put back on ' .. tostring(from.label))
					cast(from, nil, true)
				end or nil)
			end
			if (not okMove and recovering and after == nil) then Agent.endChange('put back failed') end
			if (not okMove and not recovering) then
				Agent.recoverMove(task, t, from, ldev, function(t2, cb) cast(t2, nil, true, cb) end, function(text) note('room added: %s', text) end)
			end
			C4:SetTimer(3000, function()
				if (Agent.npCheck) then pcall(Agent.npCheck) end
				Agent.moveReadBack(task, t, ldev)
			end)
		end, ldev, { controllerId = app, asId = app })
	end
	if (target) then Agent.beginChange('room added') cast(target) return end
	if (Properties['Make C4 Groups'] == 'Off') then note('room added: no saved group has these Echos and Make C4 Groups is Off: nothing moved') return end
	table.sort(rooms)
	local name = C4Groups.nameFor(rooms)
	local t0 = AlexaNowMs()
	Agent.movingSince = os.time()
	Agent.beginChange('room added')
	C4Groups.create(name, members, ldev, task, function(serial, why)
		if (serial == nil) then note('room added: could not make %s (%s)', name, tostring(why)) Agent.endChange('group not made') return end
		Agent.holdGroup(serial)
		local made = (AlexaNowMs() - t0) / 1000
		Agent.waitListed(task, Agent.appController() or ldev, serial, function(found, tries, wrongMembers)
			if (wrongMembers) then
				note('room added: Amazon lists %s with other Echos than asked for: nothing moved', name)
				Agent.logMove('not moved: ' .. name .. ' listed with other Echos')
				return Agent.endChange('group has the wrong Echos')
			end
			cast({ serial = serial, deviceType = AlexaApi.GROUP_TYPE, members = members, label = name },
				string.format('made in %.1f s, %s', made, found and ('listed by Amazon after ' .. tries .. ' check(s)') or ('not listed after ' .. tries .. ' check(s), moved anyway')))
		end, members)
	end)
end

Agent.roomOffTimers = Agent.roomOffTimers or {}
function Agent.roomOff(id)
	Agent.controlAt = os.time()
	local l = Agent.links[id]
	local leaderId = l and l.leader or id
	Agent.lastOffCid = id
	if (l == nil or (l.groupDevice and id == leaderId)) then
		Agent.lastLinkNote = os.date('%H:%M:%S') .. ' room off on ' .. tostring(id) .. ': stop'
		Agent.dropPending('every room off') tell(leaderId, 'ALEXA_GROUP_STOP', {})
		return
	end
	if (Agent.roomOffTimers[leaderId]) then return end -- already waiting for this group
	Agent.roomOffTimers[leaderId] = C4:SetTimer(ROOM_OFF_WAIT_MS, function()
		Agent.roomOffTimers[leaderId] = nil
		local on = Agent.linkedRoomsOn(leaderId)
		if (on == 0) then
			Agent.lastLinkNote = os.date('%H:%M:%S') .. ' every linked room off: stop the group'
			Agent.dropPending('every room off') tell(leaderId, 'ALEXA_GROUP_STOP', {})
			Agent.parkAfterStop(leaderId, Agent.lastOffCid)
		else
			Agent.moveToRoomsOn(leaderId, on)
		end
		dbg('%s', Agent.lastLinkNote)
	end)
end

--[[
	When All Rooms Are Off:
	  Keep the Group       the paused music stays on the group, so Play on a
	                       screen or one room turning on brings every Echo back.
	  Go Back to One Echo  after the stop, the paused music is moved to one Echo
	                       (the one whose room went off last; the group's lead
	                       Echo when they all went off together), with the same
	                       request as any other move. The next Play or room-on
	                       then plays on one Echo only. If another room turns on
	                       first, the music is moved to that room's Echo before
	                       it plays (see the Play handling).
	Whether a paused session stays paused when it is moved is read back and
	reported ("Parked music"), never assumed.
]]
Agent.PARK_AFTER_MS = 4000
-- Room usage, for choosing which Echo keeps the music after every room goes
-- off: seconds each Echo's room was on with its music playing, per day, last
-- 30 days, kept in the persist store (survives restarts and updates).
Usage = Usage or { days = 30, data = nil, lastTick = nil, savedAt = 0 }
local function usageDay(t) return tonumber(os.date('%Y%m%d', t or os.time())) end
function Usage.load()
	if (Usage.data) then return Usage.data end
	Usage.data = {}
	local text = AgentKept and AgentKept('AgentRoomUsage')
	for serial, days in string.gmatch(tostring(text or ''), '([^=;]+)=([^;]*)') do
		local t = {}
		for d, secs in string.gmatch(days, '(%d+):(%d+)') do t[tonumber(d)] = tonumber(secs) end
		Usage.data[serial] = t
	end
	return Usage.data
end
function Usage.save(now)
	local out = {}
	for serial, t in pairs(Usage.load()) do
		local parts = {}
		for d, secs in pairs(t) do parts[#parts + 1] = d .. ':' .. math.floor(secs) end
		table.sort(parts)
		if (#parts > 0) then out[#out + 1] = serial .. '=' .. table.concat(parts, ',') end
	end
	table.sort(out)
	if (AgentKeep) then AgentKeep('AgentRoomUsage', table.concat(out, ';')) end
	Usage.savedAt = now or os.time()
end
function Usage.total(serial, now)
	local t = Usage.load()[tostring(serial)]
	if (t == nil) then return 0 end
	local from = usageDay((now or os.time()) - Usage.days * 86400)
	local n = 0
	for d, secs in pairs(t) do if (d >= from) then n = n + secs end end
	return n
end
-- called on each now-playing check
function Usage.tick(now)
	now = now or os.time()
	local last = Usage.lastTick
	Usage.lastTick = now
	if (last == nil) then return end
	local dt = math.min(60, now - last)
	if (dt <= 0) then return end
	local data = Usage.load()
	local today = usageDay(now)
	local from = usageDay(now - Usage.days * 86400)
	for _, c in pairs(Agent.consumers or {}) do
		local d = c.label and Agent.devs[c.label]
		if (d and d.serial and not d.group and c.room and c.src and d.npState == 'PLAYING') then
			-- the room is on an Echo Device source (its own, or a group leader's)
			local sel = roomSource(c.room)
			local on = false
			if (sel and sel ~= 0) then
				for _, o in pairs(Agent.consumers) do if (o.src == sel) then on = true end end
			end
			if (on) then
				local t = data[d.serial] or {}
				data[d.serial] = t
				t[today] = (t[today] or 0) + dt
				for day in pairs(t) do if (day < from) then t[day] = nil end end
			end
		end
	end
	if (now - (Usage.savedAt or 0) >= 300) then Usage.save(now) end
end
-- Which Echo keeps the music after every room goes off: of the Echos in that
-- session that have an Echo Device room, the most used; on a tie or with no
-- history, the group's lead Echo.
function Usage.pick(task, ldev, now)
	local cl
	for _, c in pairs(Agent.clusters or {}) do if (c.task == task) then cl = c end end
	local inIt = {}
	for _, m in ipairs((cl and cl.members) or {}) do inIt[tostring(m.serial)] = true end
	local best, bestN, tie = nil, 0, false
	for _, c in pairs(Agent.consumers or {}) do
		local d = c.label and Agent.devs[c.label]
		if (d and d.serial and not d.group and inIt[tostring(d.serial)]) then
			local n = Usage.total(d.serial, now)
			if (n > bestN) then best, bestN, tie = d, n, false elseif (n == bestN and n > 0) then tie = true end
		end
	end
	if (best == nil or tie) then return ldev, (best == nil) and 'no usage yet: lead Echo' or 'tie: lead Echo' end
	return best, string.format('most used (%d min in %d days)', math.floor(bestN / 60), Usage.days)
end
function Usage.reportLines(now)
	local lines = {}
	for _, e in ipairs(Combos.echos()) do lines[#lines + 1] = string.format('%s: %d min', e.room, math.floor(Usage.total(e.serial, now) / 60)) end
	return lines
end

function Agent.parkAfterStop(leaderId, lastCid)
	if (Properties['When All Rooms Are Off'] ~= 'Go Back to One Echo') then return end
	local leader = Agent.consumers[leaderId]
	local ldev = leader and leader.label and Agent.devs[leader.label]
	if (ldev == nil or ldev.group) then return end -- a saved group set as one Echo Device stays a group
	local task = ldev.npTask
	if (task == nil) then return end
	local kdev, why = Usage.pick(task, ldev)
	if (kdev == nil or kdev.group) then kdev, why = ldev, 'lead Echo' end
	C4:SetTimer(Agent.PARK_AFTER_MS, function()
		local target = { serial = kdev.serial, deviceType = kdev.deviceType, label = kdev.label }
		Agent.parkMove(task, target, ldev, 'all rooms off, kept on ' .. why)
	end)
end
-- Move a paused session to one Echo and report the state it is in afterwards.
function Agent.parkMove(task, target, dev, why, after)
	local app = Agent.appController()
	if (app == nil) then Agent.parkNote = os.date('%H:%M:%S') .. ' ' .. why .. ': not moved to one Echo (this agent\'s own sign-in not found)' if (after) then after(false) end return end
	Agent.parkingUntil = os.time() + 25
	Agent.controlAt = os.time()
	AlexaApi.cast(task, target, function(code, how, body)
		local ok = code and code >= 200 and code < 300
		Agent.parkNote = string.format('%s %s: music %s %s (HTTP %s, target %s)', os.date('%H:%M:%S'), why, ok and 'moved to' or 'could not be moved to', tostring(target.label), tostring(code), tostring(how))
		if (ok) then
			Agent.parked = { task = task, serial = target.serial, label = target.label, at = os.time() }
			-- Amazon starts the music playing on the Echo it was moved to: pause it there
			AlexaApi.npCommand({ serial = target.serial, deviceType = target.deviceType }, 'Pause', function(pc)
				Agent.parkNote = Agent.parkNote .. '; pause sent (HTTP ' .. tostring(pc) .. ')'
			end)
		end
		C4:SetTimer(3000, function()
			if (Agent.npCheck) then pcall(Agent.npCheck) end
			C4:SetTimer(1500, function()
				local d = target.label and Agent.devs[target.label]
				local st = d and d.npState or 'unknown'
				Agent.parkNote = Agent.parkNote .. '; state after the move: ' .. tostring(st)
				if (ok and st == 'PLAYING' and not after) then
					-- still playing: one more pause, then read it once more
					Agent.parkingUntil, Agent.controlAt = os.time() + 15, os.time()
					AlexaApi.npCommand({ serial = target.serial, deviceType = target.deviceType }, 'Pause', function(pc)
						Agent.parkNote = Agent.parkNote .. '; still playing, paused again (HTTP ' .. tostring(pc) .. ')'
						C4:SetTimer(4000, function()
							if (Agent.npCheck) then pcall(Agent.npCheck) end
							C4:SetTimer(1500, function()
								local d2 = target.label and Agent.devs[target.label]
								Agent.parkNote = Agent.parkNote .. '; then: ' .. tostring(d2 and d2.npState or 'unknown')
							end)
						end)
					end)
				end
				if (after) then after(ok) end
			end)
		end)
	end, dev, { controllerId = app, asId = app })
end

-- Every Echo Device's source and speaker, so each can connect the others to
-- its speaker's Group In connections: "deviceId:source:speaker;..."
function Agent.broadcastPeers()
	local list = {}
	for cid, c in pairs(Agent.consumers) do
		if (c.src and c.spk) then list[#list + 1] = string.format('%d:%d:%d', cid, c.src, c.spk) end
	end
	table.sort(list)
	local text = table.concat(list, ';')
	if (text == Agent.peersSent) then return end
	Agent.peersSent = text
	for cid, c in pairs(Agent.consumers) do
		if (c.src) then tell(cid, 'ALEXA_PEERS', { LIST = text }) end
	end
end

local NP_MS, NP_MAX_MS = 8000, 120000
Agent.np = Agent.np or { fails = 0 }

local function npWatchers()
	local list = {}
	for id, c in pairs(Agent.consumers) do
		if (c.np and c.label) then list[#list + 1] = { id = id, label = c.label } end
	end
	return list
end

local npSchedule
local function npCheck()
	local watchers = npWatchers()
	local function flush() local after = Agent.npAfter Agent.npAfter = {} for _, f in ipairs(after or {}) do pcall(f) end end
	if (#watchers == 0 or not AlexaRefreshToken() or AlexaSigningIn()) then flush() return npSchedule() end
	withDevice(watchers[1].label, function(dev)
		if (dev == nil) then Agent.np.fails = Agent.np.fails + 1 flush() return npSchedule() end
		AlexaApi.sessionsAll(dev, function(data, code, retryMs)
			Agent.np.code, Agent.np.at = code, os.time()
			if (data) then
				local outage = (Agent.np.fails or 0) > 0
				Agent.np.fails, Agent.np.retryMs = 0, nil
				local wasPlaying = false
				for _, cl in pairs(Agent.clusters or {}) do if (LINK_STATES[cl.state]) then wasPlaying = true end end
				Agent.clusters = Agent.readClusters(data)
				local nowPlaying = false
				for _, cl in pairs(Agent.clusters) do if (LINK_STATES[cl.state]) then nowPlaying = true end end
				-- a group session started: read the saved groups again (changed in the app?)
				if (nowPlaying and not wasPlaying and Alexa.refreshDevices) then pcall(Alexa.refreshDevices) end
				for serial, cl in pairs(Agent.clusters) do if (LINK_STATES[cl.state]) then C4Groups.used(serial) end end
				-- a C4 group whose music grew back to a bigger group: Amazon keeps listing
				-- it with that session and the Alexa app then labels the music with it,
				-- so it is removed once seen that way on two checks in a row
				for serial, e in pairs(C4Groups.all()) do
					local grown = false
					for key, cl in pairs(Agent.clusters) do
						if (LINK_STATES[cl.state] and key ~= serial and cl.listed and cl.listed[tostring(serial)] and #(cl.members or {}) > #(e.members or {})) then grown = true end
					end
					if (grown and (Agent.groupHeld(serial) or Agent.changeBusy())) then grown = false end
					if (grown and Agent.movingSince and os.time() - Agent.movingSince < 60) then grown = false end
					if (grown and not e.deleting) then
						e.grownChecks = (e.grownChecks or 0) + 1
						if (e.grownChecks >= 2) then
							e.deleting = true
							C4Groups.note = os.date('%H:%M:%S') .. ' ' .. tostring(e.name) .. ': music grew back to a bigger group, removing it'
							C4Groups.delete(serial, function(ok) if (not ok and C4Groups.all()[serial]) then C4Groups.all()[serial].deleting = nil end end)
						end
					elseif (not grown) then
						e.grownChecks = nil
					end
				end
				if (C4Groups.days() < 0) then
					for serial, e in pairs(C4Groups.all()) do
						if (not C4Groups.isPlaying(serial) and not Agent.groupHeld(serial) and e.last and os.time() - e.last >= 60 and not e.deleting) then
							e.deleting = true
							C4Groups.delete(serial, function(ok) if (not ok and C4Groups.all()[serial]) then C4Groups.all()[serial].deleting = nil end end)
						end
					end
				end
				local prevLinks = Agent.links
				Agent.links = Agent.computeLinks(Agent.clusters)
				pcall(Agent.relinkRooms, nil, nil)
				local titles = {}
				for _, w in ipairs(watchers) do
					local d = Agent.devs[w.label]
					if (d) then
						local np = AlexaApi.npPick(data, d)
						if (np and np.task and np.title) then titles[np.task] = tostring(np.title) end
						if (np) then d.npTarget, d.npMediaId, d.npTask = np.target, np.mediaId, np.task end -- where transport commands go
						d.npState = np and np.state or nil
						tell(w.id, 'ALEXA_NP', Agent.linkFields(npMessage({ PUSH = 'Yes', LABEL = w.label, CODE = np and '200' or '500' }, np), w.id))
					end
				end
				pcall(Agent.gapTrack, Agent.clusters, titles)
				pcall(Agent.roomsLeft, prevLinks)
				pcall(Agent.resumeCheck, Agent.clusters, outage)
				pcall(Usage.tick)
				pcall(Agent.roomCleanup)
			else
				Agent.np.fails = Agent.np.fails + 1
				Agent.np.retryMs = retryMs
			end
			local after = Agent.npAfter
			Agent.npAfter = {}
			for _, f in ipairs(after) do pcall(f) end
			if (not Agent.changeBusy() and next(Agent.change.pending) ~= nil) then pcall(Agent.runPending) end
			npSchedule()
		end)
	end)
end
Agent.npCheck = npCheck
-- Playback gaps: a session that stops playing and plays again (or doesn't),
-- with when, how long, its Echos and track before and after, and each Echo's
-- online status, so the next unexplained stop can be read back. Last 6 kept.
Agent.gaps = Agent.gaps or {}
Agent.gapState = Agent.gapState or {}
function Agent.echoNames(members)
	local names = {}
	for _, m in ipairs(members or {}) do
		local label = tostring(m.serial)
		for l, d in pairs(Agent.devs or {}) do if (d.serial == m.serial and not d.group) then label = l end end
		names[#names + 1] = label
	end
	table.sort(names)
	return table.concat(names, ', ')
end
function Agent.onlineLine()
	local parts = {}
	for _, d in ipairs(Alexa.devices or {}) do
		if (not d.group and d.online == false) then parts[#parts + 1] = tostring(d.label or d.name) end
	end
	return (#parts > 0) and ('offline: ' .. table.concat(parts, ', ')) or 'all Echos online'
end
function Agent.gapTrack(clusters, titles, now)
	now = now or os.time()
	local seen = {}
	for _, cl in pairs(clusters or {}) do
		if (cl.task) then
			seen[cl.task] = true
			local g = Agent.gapState[cl.task]
			local playing = (cl.state == 'PLAYING')
			local echos = Agent.echoNames(cl.members)
			local title = titles and titles[cl.task] or (g and g.title)
			if (g == nil) then
				g = { playing = playing }
				Agent.gapState[cl.task] = g
			elseif (g.playing and not playing) then
				g.gap = { at = now, echos = g.echos, title = g.title, online = Agent.onlineLine(), state = cl.state }
			elseif (not g.playing and playing and g.gap) then
				local x = g.gap
				local line = string.format('%s gap %d s (%s): Echos %s -> %s; track "%s" -> "%s"; %s -> %s',
					os.date('%H:%M:%S', x.at), now - x.at, tostring(x.state), tostring(x.echos), echos, tostring(x.title), tostring(title), tostring(x.online), Agent.onlineLine())
				table.insert(Agent.gaps, 1, line)
				while (#Agent.gaps > 6) do table.remove(Agent.gaps) end
				g.gap = nil
			end
			g.playing, g.echos, g.title = playing, echos, title
		end
	end
	for task in pairs(Agent.gapState) do if (not seen[task]) then Agent.gapState[task] = nil end end
end

Agent.npAfter = Agent.npAfter or {}
function Agent.npCheckNow(cb)
	if (cb) then Agent.npAfter[#Agent.npAfter + 1] = cb end
	pcall(npCheck)
end

-- Room cleanup (RULE, Steven: a zone is off until its Echo is seen playing,
-- also after an init). A room whose selected source is an Echo Device is
-- turned off in Control4 when that Echo isn't playing, after a 30 s grace
-- (a room just turned on, a gap between songs). A room stays on while its
-- music is only paused after being seen playing in that room (a pause by a
-- person). A room on any other source is never touched. Nothing during a move.
Agent.roomWatch = Agent.roomWatch or {}
Agent.ROOM_CLEANUP_S = 30
function Agent.roomCleanup(now)
	now = now or os.time()
	if (Agent.movingSince and now - Agent.movingSince < 20) then return end
	if (Agent.parkingUntil and now < Agent.parkingUntil) then return end
	if (next(Agent.resumeWait or {}) ~= nil) then return end
	local bySrc = {}
	local paused = {} -- source -> { rooms = {}, min = minutes } for music paused on that source
	-- only Echo Devices that read now playing (Volume and Playback); a Volume
	-- Only one has no playing state to go by, so its room is never touched
	for cid, o in pairs(Agent.consumers or {}) do if (o.src and o.np) then bySrc[o.src] = o end end
	for cid, c in pairs(Agent.consumers or {}) do
		local sel = c.room and roomSource(c.room)
		local owner = sel and sel ~= 0 and bySrc[sel]
		if (not owner) then
			Agent.roomWatch[cid] = nil -- off, or on another source: never touched
		else
			local w = Agent.roomWatch[cid]
			if (w == nil or w.sel ~= sel) then w = { sel = sel, onAt = now } Agent.roomWatch[cid] = w end
			local od = owner.label and Agent.devs[owner.label]
			local md = c.label and Agent.devs[c.label]
			local st = od and od.npState
			local task = od and od.npTask
			-- a room with its own Echo goes by that Echo: the source's Echo
			-- playing other music doesn't keep it on
			if (owner ~= c and md and md.npState) then st, task = md.npState, md.npTask end
			-- a leftover: paused by our own failed move, or another Echo of that
			-- session now plays something else (RULE: leftovers never count)
			local leftover = task and (Agent.failedTasks[task] ~= nil or (owner ~= c and od and od.npState == 'PLAYING' and od.npTask and od.npTask ~= task))
			if (st == 'PLAYING') then
				w.seen, w.quietSince = now, nil
			elseif (st == 'PAUSED' and w.seen and not leftover) then
				w.quietSince = nil -- paused after playing here: a person's pause, room stays on
				-- ...until the paused timer: rooms sharing this source form one group
				local p = paused[sel] or { rooms = {}, min = nil }
				p.rooms[#p.rooms + 1] = c.room
				local m = tonumber(c.pauseOff) or 0
				if (m > 0 and (p.min == nil or m < p.min)) then p.min = m end
				paused[sel] = p
			else
				w.quietSince = w.quietSince or now
				if (now - w.quietSince >= Agent.ROOM_CLEANUP_S and now - w.onAt >= Agent.ROOM_CLEANUP_S) then
					local rn
					pcall(function() rn = C4:GetDeviceDisplayName(c.room) end)
					Agent.cleanupNote = string.format('%s %s turned off: its Echo Device source is not playing (%s)', os.date('%H:%M:%S', now), tostring(rn or c.room),
						leftover and 'its music is a leftover session' or w.seen and ('stopped, last seen playing ' .. os.date('%H:%M:%S', w.seen)) or 'not seen playing since it came on or since the driver started')
					dbg('%s', Agent.cleanupNote)
					Agent.roomWatch[cid] = nil
					C4:SendToDevice(c.room, 'ROOM_OFF', {})
				end
			end
		end
	end
	-- Paused timer (Steven): music paused for "Turn Room Off After Pause
	-- (minutes)" turns its room off; rooms playing together (same source) all
	-- go off on whichever room's timer is shortest (0 = that room has none).
	Agent.pausedSince = Agent.pausedSince or {}
	for sel, p in pairs(paused) do
		local since = Agent.pausedSince[sel] or now
		Agent.pausedSince[sel] = since
		if (p.min and now - since >= p.min * 60) then
			local names = {}
			for _, room in ipairs(p.rooms) do
				local rn
				pcall(function() rn = C4:GetDeviceDisplayName(room) end)
				names[#names + 1] = tostring(rn or room)
				C4:SendToDevice(room, 'ROOM_OFF', {})
			end
			Agent.pausedOffNote = string.format('%s %s turned off: music paused for %d min', os.date('%H:%M:%S', now), table.concat(names, ', '), p.min)
			dbg('%s', Agent.pausedOffNote)
			Agent.pausedSince[sel] = nil
			for cid, w in pairs(Agent.roomWatch) do if (w.sel == sel) then Agent.roomWatch[cid] = nil end end
		end
	end
	for sel in pairs(Agent.pausedSince) do if (paused[sel] == nil) then Agent.pausedSince[sel] = nil end end
end

-- Resume after a dropout. Amazon pauses a group's music when one of its Echos
-- drops off or comes back, and the music stops when the internet goes out.
-- A pause counts as a dropout only when, at the same check, the session's
-- Echos changed or our own reads had been failing, and Control4 sent nothing
-- in the 30 s before. A pause by voice, in the app or on the Echo changes
-- neither, so it is never resumed. Play is sent once, when the session's Echos
-- have been steady for two checks (or on the first good read after an outage),
-- if a room playing it is still on, within the minutes set (0 = off).
Agent.resume = Agent.resume or { seen = {}, pending = nil, note = nil }
function Agent.resumeMinutes()
	return math.max(0, math.floor(tonumber(Properties['Resume Music After Dropout (minutes)'] or 10) or 10))
end
local function membersKey(cl)
	local t = {}
	for _, m in ipairs(cl.members or {}) do t[#t + 1] = tostring(m.serial) end
	table.sort(t)
	return table.concat(t, ',')
end
function Agent.roomsOnFor(cl)
	local inIt = {}
	for _, m in ipairs(cl.members or {}) do inIt[tostring(m.serial)] = true end
	local srcs, n = {}, 0
	for _, c in pairs(Agent.consumers or {}) do
		local d = c.label and Agent.devs[c.label]
		if (d and inIt[tostring(d.serial)] and c.src) then srcs[c.src] = true end
	end
	for _, c in pairs(Agent.consumers or {}) do
		local d = c.label and Agent.devs[c.label]
		if (d and inIt[tostring(d.serial)] and c.room) then
			local sel = roomSource(c.room)
			if (sel and sel ~= 0 and srcs[sel]) then n = n + 1 end
		end
	end
	return n
end
-- outage = our reads failed between the last good check and this one
function Agent.resumeCheck(clusters, outage, now)
	now = now or os.time()
	local R = Agent.resume
	local mins = Agent.resumeMinutes()
	local byTask = {}
	for serial, cl in pairs(clusters or {}) do if (cl.task) then byTask[cl.task] = { serial = serial, cl = cl } end end
	local quiet = (Agent.controlAt == nil) or (now - Agent.controlAt > 30)
	-- new dropouts
	for task, prev in pairs(R.seen) do
		local cur = byTask[task]
		if (prev.state == 'PLAYING' and cur and cur.cl.state == 'PAUSED' and mins > 0) then
			local changed = membersKey(cur.cl) ~= prev.key
			if ((changed or outage) and quiet) then
				R.pending = { task = task, serial = cur.serial, since = now, key = membersKey(cur.cl), steady = 0,
					why = outage and 'reads failed (internet?)' or 'its Echos changed' }
				R.note = os.date('%H:%M:%S', now) .. ' music paused when ' .. R.pending.why .. ': waiting to resume'
			elseif (not R.pending or R.pending.task ~= task) then
				R.note = os.date('%H:%M:%S', now) .. ' music paused, not a dropout (' .. (quiet and 'Echos unchanged' or 'Control4 sent a command just before') .. '): left paused'
			end
		end
	end
	-- the waiting one
	local P = R.pending
	if (P) then
		local cur = byTask[P.task]
		if (cur == nil or cur.cl.state ~= 'PAUSED') then
			if (cur and cur.cl.state == 'PLAYING') then R.note = os.date('%H:%M:%S', now) .. ' music playing again by itself or by a person: nothing sent' end
			R.pending = nil
		elseif (mins == 0 or now - P.since > mins * 60) then
			R.note = os.date('%H:%M:%S', now) .. ' dropout not resumed: over ' .. mins .. ' min'
			R.pending = nil
		elseif (not quiet) then
			R.note = os.date('%H:%M:%S', now) .. ' dropout not resumed: Control4 sent a command since'
			R.pending = nil
		else
			local key = membersKey(cur.cl)
			if (P.since == now and not outage) then -- counted from the next check
			elseif (key == P.key) then P.steady = P.steady + 1 else P.key, P.steady = key, 0 end
			if (outage or P.steady >= 2) then
				if (Agent.roomsOnFor(cur.cl) == 0) then
					R.note = os.date('%H:%M:%S', now) .. ' dropout not resumed: no room on for that music'
				else
					local target = { serial = cur.serial, deviceType = cur.cl.deviceType or AlexaApi.GROUP_TYPE, group = true, npTarget = nil }
					R.note = os.date('%H:%M:%S', now) .. ' dropout (' .. P.why .. '): Play sent'
					AlexaApi.npCommand(target, 'Play', function(code)
						R.note = R.note .. ' (HTTP ' .. tostring(code) .. ')'
					end)
				end
				R.pending = nil
			end
		end
	end
	R.seen = {}
	for task, b in pairs(byTask) do R.seen[task] = { state = b.cl.state, key = membersKey(b.cl) } end
end

npSchedule = function()
	if (Agent.np.timer) then Agent.np.timer:Cancel() Agent.np.timer = nil end
	if (#npWatchers() == 0) then return end
	local ms = NP_MS
	if (Agent.np.fails > 0) then
		ms = math.min(NP_MAX_MS, NP_MS * (2 ^ Agent.np.fails))
		if (Agent.np.retryMs and Agent.np.retryMs > ms) then ms = math.min(NP_MAX_MS, Agent.np.retryMs) end
	end
	Agent.np.timer = C4:SetTimer(ms, function() Agent.np.timer = nil pcall(npCheck) end)
end
AgentNpSchedule = function() if (Agent.np.timer == nil) then npSchedule() end end

-- Leaving the music screen after a stop. Which request does this is being
-- tested (hub action screen_home_test); Agent.HOME_WAY picks the one in use.
Agent.HOME_WAY = 'text: go home'
Agent.HOME_WAYS = {
	['text: go home'] = function(dev, done) AlexaApi.textCommand(dev, 'go home', done) end,
	['text: go to the home screen'] = function(dev, done) AlexaApi.textCommand(dev, 'go to the home screen', done) end,
	['stop'] = function(dev, done) AlexaApi.stopDevice(dev, done) end,
}
function Agent.screenHome(dev, done, way)
	local f = Agent.HOME_WAYS[way or Agent.HOME_WAY] or Agent.HOME_WAYS['text: go home']
	f(dev, done)
end

-- Room on with Resume Music, music paused on a group: one move to the Echos
-- whose rooms were just turned on (by a person, within 2 s of each other).
-- Paused sessions link no rooms (zones are off until seen playing), so the
-- session is the one Amazon reports for this Echo, and only the rooms turned
-- on count, never rooms a leftover session once had. Falls back to Play (the
-- whole group) when no move can be made or Amazon refuses it.
Agent.resumeWait = Agent.resumeWait or {}
function Agent.resumeOnRooms(id, dev, req)
	if (dev == nil or dev.group or dev.npTask == nil) then return false end
	local cl
	for _, c in pairs(Agent.clusters or {}) do
		if (c.task == dev.npTask) then
			for _, m in ipairs(c.members or {}) do if (m.serial == dev.serial) then cl = c end end
		end
	end
	if (cl == nil or cl.state ~= 'PAUSED' or #(cl.members or {}) < 2) then return false end
	local w = Agent.resumeWait[cl.task]
	if (w) then w.replies[#w.replies + 1] = { id = id, req = req, dev = dev } return true end
	w = { replies = { { id = id, req = req, dev = dev } }, task = cl.task, cl = cl }
	Agent.resumeWait[cl.task] = w
	Agent.controlAt = os.time()
	C4:SetTimer(2000, function()
		Agent.resumeWait[w.task] = nil
		local members = #(w.cl.members or {})
		local function answer(code, method)
			for _, r in ipairs(w.replies) do
				tell(r.id, 'ALEXA_RESULT', { REQ = r.req, CODE = code and tostring(code) or '', RETRY_MS = '', METHOD = method, WAIT_MS = '', AMAZON_MS = '' })
			end
		end
		local function playGroup(why)
			Agent.resumeNote = os.date('%H:%M:%S') .. ' room on: ' .. why .. ' -> FALLBACK: Play to the whole group (' .. members .. ' Echos; every room may come back on)'
			dbg('%s', Agent.resumeNote)
			AlexaApi.npCommand(dev, 'Play', function(code) Agent.resumeNote = Agent.resumeNote .. ' (HTTP ' .. tostring(code) .. ')' answer(code, 'group') end)
		end
		-- the Echos of the rooms just turned on
		local want, list, rooms = {}, {}, {}
		for _, r in ipairs(w.replies) do
			if (r.dev and r.dev.serial and not want[r.dev.serial]) then
				want[r.dev.serial] = true
				list[#list + 1] = { serial = r.dev.serial, deviceType = r.dev.deviceType }
				local rn
				local c = Agent.consumers[r.id]
				pcall(function() rn = C4:GetDeviceDisplayName(c and c.room) end)
				rooms[#rooms + 1] = tostring(rn or r.dev.label)
			end
		end
		if (#list >= members) then playGroup('every Echo of the group was turned on') return end
		local app = Agent.appController()
		if (app == nil) then playGroup('this agent\'s own sign-in not found') return end
		local function cast(t, extra)
			Agent.movingSince, Agent.controlAt = os.time(), os.time()
			AlexaApi.cast(w.task, t, function(code, how, body)
				local ok = code and code >= 200 and code < 300
				if (not ok) then playGroup('move to ' .. tostring(t.label) .. ' refused (HTTP ' .. tostring(code) .. ')') return end
				if (t.serial) then C4Groups.used(t.serial) end
				Agent.resumeNote = string.format('%s room on: music moved to %s, which starts it there (HTTP %s, target %s%s)', os.date('%H:%M:%S'), tostring(t.label), tostring(code), tostring(how), extra and (', ' .. extra) or '')
				dbg('%s', Agent.resumeNote)
				answer(code, 'move')
				C4:SetTimer(3000, function() if (Agent.npCheck) then pcall(Agent.npCheck) end end)
			end, dev, { controllerId = app, asId = app })
		end
		if (#list == 1) then
			local d = w.replies[1].dev
			cast({ serial = d.serial, deviceType = d.deviceType, label = d.label })
			return
		end
		local g = Combos.groupFor(want)
		if (g) then cast({ serial = g.serial, deviceType = g.deviceType or AlexaApi.GROUP_TYPE, members = g.members, label = g.label }) return end
		if (Properties['Make C4 Groups'] == 'Off') then playGroup('no group fits and Make C4 Groups is Off') return end
		local name = C4Groups.nameFor(rooms)
		local t0 = AlexaNowMs()
		C4Groups.create(name, list, dev, w.task, function(serial, why)
			if (serial == nil) then playGroup('could not make ' .. tostring(name) .. ' (' .. tostring(why) .. ')') return end
			cast({ serial = serial, deviceType = AlexaApi.GROUP_TYPE, members = list, label = name }, string.format('made in %.1f s', (AlexaNowMs() - t0) / 1000))
		end)
	end)
	return true
end

local function handleNpCommand(p)
	Agent.controlAt = os.time()
	local id = tonumber(p.DEVICE_ID)
	if (id == nil) then return end
	local req = p.REQ
	withDevice(p.LABEL, function(dev)
		if (dev == nil) then tell(id, 'ALEXA_RESULT', { REQ = req, CODE = '404', METHOD = '' }) return end
		if (p.CMD == 'Stop') then
			local t0 = AlexaNowMs()
			-- "go home" so a screen Echo leaves the music screen (the music is
			-- already paused by the driver). Amazon limits routines sent close
			-- together: on 429 try once more after the wait it asks for.
			local function home(tries)
				Agent.screenHome(dev, function(homeCode, retryMs)
					if (homeCode == 429 and tries < 2) then
						C4:SetTimer(math.max(3000, math.min(15000, tonumber(retryMs) or 5000)), function() home(tries + 1) end)
						return
					end
					tell(id, 'ALEXA_RESULT', { REQ = req, CODE = homeCode and tostring(homeCode) or '', RETRY_MS = '',
						METHOD = 'echo', WAIT_MS = '', AMAZON_MS = tostring(math.floor(AlexaNowMs() - t0)),
						HOME = homeCode and tostring(homeCode) or '' })
				end)
			end
			if (dev.group) then
				-- a saved group: send its screen Echos home, a few seconds apart
				local shows = {}
				for _, m in ipairs(dev.members or {}) do
					if (m.family == 'KNIGHT' or m.family == 'ROOK') then shows[#shows + 1] = Agent.memberDev(m) end
				end
				for i, m in ipairs(shows) do
					C4:SetTimer(1500 + (i - 1) * 3000, function() AlexaApi.textCommand(m, 'go home', function() end) end)
				end
				tell(id, 'ALEXA_RESULT', { REQ = req, CODE = '200', RETRY_MS = '', METHOD = 'group', WAIT_MS = '', AMAZON_MS = '',
					HOME = (#shows > 0) and 'sent' or 'none' })
				return
			end
			C4:SetTimer(1500, function() home(1) end)
			-- the other Echos that were playing with it get the same, a few seconds apart
			local others = {}
			for _, cl in pairs(Agent.clusters or {}) do
				local inIt = false
				for _, m in ipairs(cl.members or {}) do if (m.serial == dev.serial) then inIt = true end end
				if (inIt) then
					for _, m in ipairs(cl.members or {}) do if (m.serial ~= dev.serial) then others[#others + 1] = Agent.memberDev(m) end end
				end
			end
			for i, m in ipairs(others) do
				C4:SetTimer(4500 + (i - 1) * 3000, function() Agent.screenHome(m, function() end) end)
			end
			return
		end
		local pk = Agent.parked
		if (p.CMD == 'Play' and pk and not dev.group and pk.serial ~= dev.serial and dev.npTask == nil and os.time() - pk.at < 6 * 3600) then
			-- the paused music is parked on another Echo: bring it to this one alone, then play
			Agent.parked = nil
			local holder = Agent.devs[pk.label]
			Agent.parkMove(pk.task, { serial = dev.serial, deviceType = dev.deviceType, label = dev.label }, holder or dev, 'room on elsewhere', function(ok)
				if (ok) then dev.npTask = pk.task end
				AlexaApi.npCommand(dev, 'Play', function(code)
					tell(id, 'ALEXA_RESULT', { REQ = req, CODE = code and tostring(code) or '', RETRY_MS = '', METHOD = 'echo', WAIT_MS = '', AMAZON_MS = '' })
				end)
			end)
			return
		end
		-- a room turned on with Resume Music while its Echo's music is paused on
		-- a bigger group: move the music to the rooms that are on (the move starts
		-- it there), so the rooms that are off stay quiet
		if (p.CMD == 'Play' and p.RESUME == 'Yes' and Agent.resumeOnRooms(id, dev, req)) then return end
		local function go()
			AlexaApi.npCommand(dev, tostring(p.CMD or ''), function(code, retryMs, toGroup, timing)
				tell(id, 'ALEXA_RESULT', { REQ = req, CODE = code and tostring(code) or '', RETRY_MS = retryMs and tostring(retryMs) or '',
					METHOD = toGroup and 'group' or 'echo',
					WAIT_MS = timing and tostring(math.floor(timing.wait)) or '', AMAZON_MS = timing and tostring(math.floor(timing.amazon)) or '' })
			end)
		end
		-- the first command after a restart: read now playing first, to know
		-- whether the Echo is playing as part of a speaker group
		if (dev.npTarget == nil and not dev.npChecked) then
			dev.npChecked = true
			AlexaApi.nowPlaying(dev, function() go() end)
		else
			go()
		end
	end)
end

local function browseField(v)
	return (string.gsub(tostring(v or ''), '[\t\r\n]', ' '))
end

-- ALEXA_BROWSE {ID}: '' lists the For You sections, a folder id lists its items.
-- Answer ALEXA_RESULT {CODE, ITEMS}: one line per item, fields separated by tabs:
-- id, kind (folder|play), title, subtitle, image address.
local function handleBrowse(p)
	local id = tonumber(p.DEVICE_ID)
	if (id == nil) then return end
	local req = p.REQ
	AlexaApi.browse(p.ID or '', function(code, list)
		local lines = {}
		for _, e in ipairs(list or {}) do
			lines[#lines + 1] = table.concat({ browseField(e.id), browseField(e.kind), browseField(e.title),
				browseField(e.subtitle), browseField(e.image) }, '\t')
		end
		tell(id, 'ALEXA_RESULT', { REQ = req, CODE = code and tostring(code) or '', ITEMS = table.concat(lines, '\n'),
			COUNT = tostring(#lines) })
	end)
end

local function handlePlayItem(p)
	local id = tonumber(p.DEVICE_ID)
	if (id == nil) then return end
	local req = p.REQ
	withDevice(p.LABEL, function(dev)
		if (dev == nil) then tell(id, 'ALEXA_RESULT', { REQ = req, CODE = '404' }) return end
		AlexaApi.playItem(dev, p.ID, function(code)
			tell(id, 'ALEXA_RESULT', { REQ = req, CODE = code and tostring(code) or '' })
		end)
	end)
end

local function handleRead(p)
	local id = tonumber(p.DEVICE_ID)
	if (id == nil) then return end
	local label, req = p.LABEL, p.REQ
	AlexaApi.readVolumes(function(vols)
		if (vols) then Agent.lastVols = vols end
		AlexaApi.readDnd(function(dnds)
			local st = stateFor(label, vols, dnds) or { LABEL = label, VOLUME = '', MUTED = '', DND = '' }
			st.REQ = req
			tell(id, 'ALEXA_STATE', st)
		end)
	end)
end

-- Feedback: one read of every volume and every Do Not Disturb state, pushed
-- to each linked driver.
local function poll()
	if (next(Agent.consumers) == nil or not AlexaRefreshToken() or AlexaSigningIn()) then return end
	AlexaApi.readVolumes(function(vols)
		if (vols) then Agent.lastVols = vols end
		AlexaApi.readDnd(function(dnds)
			for id, c in pairs(Agent.consumers) do
				local st = c.label and stateFor(c.label, vols, dnds)
				if (st) then tell(id, 'ALEXA_STATE', st) end
			end
		end)
	end)
end

function AgentStartPoll()
	if (Agent.pollTimer) then Agent.pollTimer:Cancel() Agent.pollTimer = nil end
	local s = tonumber(string.match(Properties['Feedback Refresh'] or '30 seconds', '^(%d+)'))
	if (s == nil) then return end
	Agent.pollTimer = C4:SetTimer(s * 1000, function() pcall(poll) end, true)
end

-- Ask the Echo Show with FireTV drivers for their sign-in.
function AgentRequestShare(manual)
	-- after Sign Out, an Echo Show's old sign-in is only taken when asked for by hand
	if (not manual and AgentKept('AgentSignedOut') == 'Yes') then return end
	if (manual) then AgentKeep('AgentSignedOut', '') end
	local shows = C4:GetDevicesByC4iName(SHOW_FILE) or {}
	local any = false
	Agent.shareUntil = os.time() + 60
	for id in pairs(shows) do
		any = true
		tell(id, 'ALEXA_SHARE_REQUEST', { AGENT_ID = myId() })
	end
	if (manual and not any) then AlexaStatus('No Echo Show with FireTV driver found - use the Alexa Sign-in tab') end
	return any
end

local function acceptShare(p)
	local token = tostring(p.TOKEN or ''):gsub('^%s+', ''):gsub('%s+$', '')
	if (token == '') then return end
	-- only when asked for, and never over a sign-in made here
	if (Agent.shareUntil == nil or os.time() > Agent.shareUntil) then dbg('sign-in offer ignored (not asked for)') return end
	if (AlexaRefreshToken() and not Agent.shareReplace) then dbg('sign-in offer ignored (already signed in)') return end
	Agent.shareUntil, Agent.shareReplace = nil, nil
	if (p.REGION and p.REGION ~= '') then C4:UpdateProperty('Alexa Region', p.REGION) end
	C4:UpdateProperty('Alexa Refresh Token', token)
	AgentKeep('AgentRefreshToken', token)
	AgentKeep('AgentSignedInAt', '')
	AgentKeep('AgentTokenUsedAt', '')
	AlexaStatus('Signed in with the Echo Show with FireTV sign-in - connecting')
	AgentReset()
end

-- Drivers that were linked before a reload say hello again; ask them.
local function findConsumers()
	for _, file in ipairs({ VOLUME_FILE, SHOW_FILE }) do
		for id in pairs(C4:GetDevicesByC4iName(file) or {}) do
			tell(id, 'ALEXA_AGENT_HELLO', devicesMessage())
		end
	end
end

function AgentReset()
	AlexaForget()
	if (AlexaRefreshToken()) then
		AlexaWithSession(function() end) -- sign in and list devices now
	else
		AlexaStatus('Not signed in - use the Alexa Sign-in tab')
		C4:UpdateProperty('Echo Devices', 'none')
		broadcastDevices(true)
	end
end

-- A reload (driver update) can bring back property values from before the last
-- change, so the sign-in and the traffic pause are also kept in the driver's own
-- store, which is written at once, and put back on load.
function AgentKeep(key, value)
	pcall(function() C4:PersistSetValue(key, value) end)
end
function AgentKept(key)
	local ok, v = pcall(function() return (C4:PersistGetValue(key)) end)
	if (ok) then return v end
	return nil
end
-- When this sign-in was made, as "YYYY-MM-DD HH:MM" local time. A token pasted
-- by hand, handed over by an Echo Show, or saved before this was recorded shows
-- as unknown.
function AgentSinceLine()
	local tok = AlexaRefreshToken()
	if (not tok) then return 'Not signed in' end
	local at = AgentKept('AgentSignedInAt')
	local line = (type(at) == 'string' and at ~= '') and at or 'unknown (signed in before this was recorded, or token entered by hand)'
	local used = AgentKept('AgentTokenUsedAt')
	if (type(used) == 'string' and used ~= '') then line = line .. ' - last used to connect ' .. used end
	return line
end
function AgentShowSince()
	C4:UpdateProperty('Signed In Since', AgentSinceLine())
end
AlexaHost.signedInSince = function() return AgentSinceLine() end
AlexaHost.onTokenUsed = function()
	AgentKeep('AgentTokenUsedAt', os.date('%Y-%m-%d %H:%M'))
	AgentShowSince()
end

function AgentSaveToken()
	AgentKeep('AgentRefreshToken', AlexaRefreshToken() or '')
end

function AgentSignOut()
	C4:UpdateProperty('Alexa Refresh Token', '')
	AgentKeep('AgentRefreshToken', '')
	AgentKeep('AgentSignedInAt', '')
	AgentKeep('AgentTokenUsedAt', '')
	C4:UpdateProperty('Signed In Since', 'Not signed in')
	AgentKeep('AgentSignedOut', 'Yes')
	Agent.shareUntil = nil
	PersistData = PersistData or {}
	PersistData.alexaAppSerial, PersistData.alexaSignIn = nil, nil
	C4:UpdateProperty('Alexa Sign-in Link', '')
	AlexaForget()
	C4:UpdateProperty('Echo Devices', 'none')
	AlexaStatus('Signed out')
	broadcastDevices(true)
end

-- Hub probe (read only): what Amazon reports as playing on one Echo.
-- Identifiers are masked in the output.
local NP_PATHS = {
	sessions = function(dev) return '/api/np/list-media-sessions' end,
	sessions_dev = function(dev) return '/api/np/list-media-sessions?deviceSerialNumber=' .. dev.serial .. '&deviceType=' .. dev.deviceType end,
	player = function(dev) return '/api/np/player?deviceSerialNumber=' .. dev.serial .. '&deviceType=' .. dev.deviceType .. '&screenWidth=1440' end,
	state = function(dev) return '/api/media/state?deviceSerialNumber=' .. dev.serial .. '&deviceType=' .. dev.deviceType end,
	queue = function(dev) return '/api/media/queue?deviceSerialNumber=' .. dev.serial .. '&deviceType=' .. dev.deviceType .. '&offset=0&size=10' end,
	history = function(dev) return '/api/media/historical-queue?deviceSerialNumber=' .. dev.serial .. '&deviceType=' .. dev.deviceType .. '&size=10&offset=-1' end,
	recent = function(dev) return '/api/music/recently-played-with-books?size=10' end,
	screen = function(dev) return '/api/entertainment/v1/screen' end,
	collections = function(dev) return '/api/entertainment/v1/mediaCollections' end,
	providers = function(dev) return '/api/music/allowedProviders' end,
	home_groups = function(dev) return '/api/phoenix/group/' end,
	speaker_groups = function(dev) return '/api/wholeHomeAudio/v1/groups' end,
}

maskIds = function(text)
	text = tostring(text or '')
	local function plain(x) return (string.gsub(x, '[%^%$%(%)%%%.%[%]%*%+%-%?]', '%%%0')) end
	for _, d in ipairs(Alexa.devices or {}) do
		if (d.serial and #tostring(d.serial) > 4) then
			text = string.gsub(text, plain(tostring(d.serial)), '<serial ' .. string.sub(tostring(d.serial), -2) .. '>')
		end
	end
	if (Alexa.customerId and #tostring(Alexa.customerId) > 4) then
		text = string.gsub(text, plain(tostring(Alexa.customerId)), '<customer>')
	end
	-- the Alexa app sign-ins (this agent's own included) and anything else that
	-- still looks like a serial
	for _, a in ipairs(AlexaApi.appIdentities or {}) do
		if (a.serial and #tostring(a.serial) > 4) then
			text = string.gsub(text, plain(tostring(a.serial)), '<app ' .. string.sub(tostring(a.serial), -2) .. '>')
		end
	end
	local saved = PersistData and PersistData.alexaAppSerial
	if (saved and #tostring(saved) > 4) then text = string.gsub(text, plain(tostring(saved)), '<app ' .. string.sub(tostring(saved), -2) .. '>') end
	text = string.gsub(text, '("deviceSerialNumber":")(%w+)(%w%w)"', function(a, _, b) return a .. '<serial ' .. b .. '>"' end)
	return text
end
Agent.maskIds = maskIds

local function probeEncode(v)
	return (tostring(v):gsub('[^%w%-%._~]', function(c) return string.format('%%%02X', string.byte(c)) end))
end
Agent.urlEncode = probeEncode

-- Two-step reads: a For You section's items, or the targets a playing session can move to.
local function probeTwoStep(which, dev, args, finish)
	if (which == 'section') then
		AlexaApi.get('/api/entertainment/v1/screen', function(code, body)
			local data = (code == 200) and AlexaJsonDecode(body or '') or nil
			local want = string.lower(tostring(args.section or 'recent'))
			local found
			for _, sec in ipairs((type(data) == 'table' and data.sections) or {}) do
				local id, title = string.lower(tostring(sec.id or '')), string.lower(tostring(sec.title or ''))
				if (string.find(id, want, 1, true) or string.find(title, want, 1, true)) then found = sec break end
			end
			local token = found and type(found.mediaCollection) == 'table' and found.mediaCollection.contentToken
			if (not token) then finish(code, 'section not found: ' .. want) return end
			AlexaApi.get('/api/entertainment/v1/mediaCollections?contentToken=' .. probeEncode(token), finish)
		end)
		return true
	elseif (which == 'targets') then
		AlexaApi.get('/api/np/list-media-sessions?deviceSerialNumber=' .. dev.serial .. '&deviceType=' .. dev.deviceType, function(code, body)
			local data = (code == 200) and AlexaJsonDecode(body or '') or nil
			local s1 = type(data) == 'table' and type(data.mediaSessionList) == 'table' and data.mediaSessionList[1]
			local id = type(s1) == 'table' and s1.taskSessionId
			if (not id) then finish(code, 'no playing session found') return end
			AlexaApi.get('/api/np/list-targets?deviceSerialNumber=' .. dev.serial .. '&deviceType=' .. dev.deviceType ..
				'&taskSessionId=' .. probeEncode(id), finish)
		end)
		return true
	end
	return false
end

-- titles=true: only the title, subtitle, provider and action types of each
-- item, one per line (a For You section is too long to read whole).
function Agent.probeTitles(body)
	local data = AlexaJsonDecode(body or '')
	if (type(data) ~= 'table') then return body end
	local out = {}
	local function walk(t, depth)
		if (type(t) ~= 'table' or depth > 6) then return end
		if (type(t.title) == 'string' and (t.providerId or t.actions)) then
			local kinds = {}
			for _, a in ipairs(type(t.actions) == 'table' and t.actions or {}) do kinds[#kinds + 1] = tostring(a.type) end
			out[#out + 1] = string.format('%d. %s | %s | %s | %s', #out + 1, t.title, tostring(t.subtitle or ''), tostring(t.providerId or ''), table.concat(kinds, ','))
		end
		for k, v in pairs(t) do if (type(v) == 'table' and k ~= 'actions') then walk(v, depth + 1) end end
	end
	walk(data, 0)
	return table.concat(out, '\n')
end

function AgentNowPlayingProbe(args, ctx)
	args = args or {}
	local which = tostring(args.endpoint or 'player')
	if (NP_PATHS[which] == nil and which ~= 'section' and which ~= 'targets') then return 'endpoint must be one of: sessions, sessions_dev, player, state, queue, history, recent, screen, collections, providers, section, targets, home_groups, speaker_groups' end
	local label = args.label
	if (label == nil or label == '') then
		for _, c in pairs(Agent.consumers) do if (c.label) then label = c.label break end end
	end
	local max = math.max(500, math.min(6000, tonumber(args.max) or 4000))
	withDevice(label, function(dev)
		if (dev == nil) then HubReporter.ActionResult(ctx, 'Echo not found: ' .. tostring(label), false) return end
		local function finish(code, body)
			if (args.titles and code == 200) then body = Agent.probeTitles(body) end
			local text = maskIds(body or '')
			local total = #text
			local from = math.max(1, tonumber(args.offset) or 1)
			if (from > 1) then text = string.sub(text, from) end
			if (#text > max) then text = string.sub(text, 1, max) .. ' ...(' .. total .. ' chars, next offset ' .. (from + max) .. ')' end
			HubReporter.ActionResult(ctx, string.format('%s for %s: HTTP %s\n%s', which, tostring(label), tostring(code), text), code == 200)
		end
		if (not probeTwoStep(which, dev, args, finish)) then AlexaApi.get(NP_PATHS[which](dev), finish) end
	end)
	return nil
end

-- Group timing test: create "C4 - Test" from the Echos of two linked Echo
-- Devices, time until Amazon offers it as a place to move the playing music,
-- then delete it. Only ever touches the group it made.
Agent.groupTest = Agent.groupTest or { lines = {} }
local function gtNote(fmt, ...)
	local g = Agent.groupTest
	local line = string.format('%s +%.1fs ', os.date('%H:%M:%S'), (AlexaNowMs() - (g.t0 or AlexaNowMs())) / 1000) .. string.format(fmt, ...)
	g.lines[#g.lines + 1] = line
	while (#g.lines > 12) do table.remove(g.lines, 1) end
	dbg('group test: %s', line)
end
local function gtShort(body) return string.sub(maskIds(tostring(body or '')), 1, 200) end

function AgentGroupTest()
	local g = Agent.groupTest
	if (g.running) then return 'already running' end
	local picks, task, leader = {}, nil, nil
	local labels = {}
	for _, c in pairs(Agent.consumers) do if (c.label and c.np) then labels[#labels + 1] = c.label end end
	table.sort(labels)
	for _, label in ipairs(labels) do
		local d = Agent.devs[label]
		if (d and not d.group and #picks < 2) then
			picks[#picks + 1] = d
			if (d.npTask and task == nil) then task, leader = d.npTask, d end
		end
	end
	if (not g.cleaned) then g.lines = {} end
	g.t0, g.running, g.again, g.created = AlexaNowMs(), true, false, false
	if (#picks < 2) then gtNote('needs two linked Echos, found %d', #picks) g.running = false return 'needs two linked Echos' end
	local name = 'C4 - Test'
	for _, d in pairs(Agent.devs) do
		if (d.group and d.label and string.find(d.label, name, 1, true) and not g.cleaned) then
			g.cleaned = true
			gtNote('%s is left from an earlier test: deleting it first', name)
			C4Groups.delete(d.serial, function(ok, how)
				gtNote('delete left-over: %s (%s)', ok and 'gone' or 'NOT deleted', tostring(how))
				g.running = false
				if (ok) then Agent.devs[d.label] = nil AgentGroupTest() end
			end)
			return 'cleaning up first: see Group test in the agent report'
		end
	end
	local want, before = {}, {}
	for _, d in ipairs(picks) do want[d.serial] = true end
	for _, d in pairs(Agent.devs) do if (d.group and d.serial) then before[d.serial] = true end end
	gtNote('creating %s with %s + %s', name, tostring(picks[1].label), tostring(picks[2].label))
	local function finish()
		if (not g.again and g.created) then
			g.again = true
			gtNote('creating %s again straight after the delete', name)
			AlexaApi.raw('POST', AlexaApi.GROUP_CREATE_PATH, AlexaApi.groupBody(name, picks, nil), function(code, body)
				gtNote('create again: HTTP %s %s', tostring(code), gtShort(body))
				g.created = false
				if (not (code and code >= 200 and code < 300)) then g.running = false gtNote('done') return end
				C4:SetTimer(2000, function()
					AlexaApi.get('/api/np/list-targets?deviceSerialNumber=' .. (leader or picks[1]).serial .. '&deviceType=' .. (leader or picks[1]).deviceType .. '&taskSessionId=' .. probeEncode(task or ''), function(c2, b2)
						local t = (c2 == 200) and AlexaJsonDecode(b2 or '') or nil
						local found
						for _, e in ipairs(type(t) == 'table' and type(t.targetList) == 'table' and t.targetList or {}) do
							local ep = type(e) == 'table' and e.endpoint
							if (type(ep) == 'table' and type(ep.memberList) == 'table' and #ep.memberList == 2 and type(ep.id) == 'table' and not before[ep.id.deviceSerialNumber]) then
								local all = true
								for _, m in ipairs(ep.memberList) do if (not want[m.deviceSerialNumber]) then all = false end end
								if (all) then found = ep.id.deviceSerialNumber end
							end
						end
						if (found == nil) then gtNote('second group not found to delete: remove %s in the Alexa app', name) g.running = false gtNote('done') return end
						C4Groups.delete(found, function(ok, how)
							gtNote('delete again: %s (%s)', ok and 'gone' or 'NOT deleted', tostring(how))
							g.running = false gtNote('done')
						end)
					end)
				end)
			end)
			return
		end
		g.running, g.cleaned = false, nil gtNote('done')
	end
	local function delete(id, ctype)
		if (id == nil) then gtNote('no group id to delete: remove %s in the Alexa app', name) return finish() end
		C4Groups.delete(id, function(ok, how)
			gtNote('delete: %s (%s)', ok and 'gone' or 'NOT deleted', tostring(how))
			finish()
		end)
	end
	local function findSpace(body)
		local t = AlexaJsonDecode(body or '')
		local list = type(t) == 'table' and (t.applianceGroups or t.groups or t) or {}
		for _, g in ipairs(type(list) == 'table' and list or {}) do
			if (type(g) == 'table' and g.name == AlexaApi.SPACE_NAME) then return g.entityId or g.groupId or g.id, g.type end
		end
		return nil
	end
	local function withSpace(go)
		if (true) then return go(nil) end -- speaker groups now stand on their own, no Alexa group needed
		AlexaApi.raw('GET', '/api/phoenix/group/', '', function(code, body)
			local sid = (code == 200) and findSpace(body) or nil
			if (sid) then gtNote('Alexa group %s found', AlexaApi.SPACE_NAME) return go(sid) end
			if (code ~= 200) then gtNote('reading Alexa groups: HTTP %s %s', tostring(code), gtShort(body)) return finish() end
			gtNote('creating Alexa group %s (no Echos in it)', AlexaApi.SPACE_NAME)
			AlexaApi.raw('POST', '/api/phoenix/group/', AlexaApi.spaceBody(), function(c2, b2)
				gtNote('create Alexa group: HTTP %s %s', tostring(c2), gtShort(b2))
				if (not (c2 and c2 >= 200 and c2 < 300)) then return finish() end
				local t = AlexaJsonDecode(b2 or '')
				local sid2 = type(t) == 'table' and (t.entityId or t.groupId or t.id) or nil
				if (sid2) then return go(sid2) end
				AlexaApi.raw('GET', '/api/phoenix/group/', '', function(c3, b3)
					local sid3 = (c3 == 200) and findSpace(b3) or nil
					if (sid3 == nil) then gtNote('Alexa group %s not found after creating it', AlexaApi.SPACE_NAME) return finish() end
					go(sid3)
				end)
			end)
		end)
	end
	withSpace(function(spaceFull)
	g.t0 = AlexaNowMs()
	g.spaceId = nil
	local tries = { false }
	local function createWith(k, after)
		local sid = tries[k]
		AlexaApi.raw('POST', AlexaApi.GROUP_CREATE_PATH, AlexaApi.groupBody(name, picks, sid or nil), function(code, body)
			if (code == 400 and k < #tries) then
				gtNote('create with %s id: HTTP 400 %s', k == 1 and 'short' or 'full', gtShort(body))
				return createWith(k + 1, after)
			end
			after(code, body)
		end)
	end
	createWith(1, function(code, body)
		gtNote('create: HTTP %s %s', tostring(code), gtShort(body))
		if (not (code and code >= 200 and code < 300)) then return finish() end
		g.created = true
		local data = AlexaJsonDecode(body or '') or {}
		local id = type(data) == 'table' and (data.groupId or data.id or data.clusterId) or nil
		if (task == nil or leader == nil) then gtNote('nothing playing on these Echos: move timing skipped') return delete(id) end
		local tries = 0
		local function poll()
			tries = tries + 1
			AlexaApi.get('/api/np/list-targets?deviceSerialNumber=' .. leader.serial .. '&deviceType=' .. leader.deviceType .. '&taskSessionId=' .. probeEncode(task), function(c2, b2)
				local found, ctype, class = nil, nil, nil
				local t = (c2 == 200) and AlexaJsonDecode(b2 or '') or nil
				for _, e in ipairs(type(t) == 'table' and type(t.targetList) == 'table' and t.targetList or {}) do
					local ep = type(e) == 'table' and e.endpoint
					if (type(ep) == 'table' and type(ep.memberList) == 'table' and #ep.memberList == 2) then
						local all = true
						for _, m in ipairs(ep.memberList) do if (not want[m.deviceSerialNumber]) then all = false end end
						if (all and type(ep.id) == 'table' and not before[ep.id.deviceSerialNumber]) then found, ctype = ep.id.deviceSerialNumber, ep.clusterType class = type(e.castEligibility) == 'table' and e.castEligibility.classification end
					end
				end
				if (found) then
					gtNote('listed as a place to move music after %d check(s) (%s)', tries, tostring(class))
					return delete(id or found, ctype)
				end
				if (tries >= 30) then gtNote('not listed after 30 checks') return delete(id, ctype) end
				C4:SetTimer(1000, poll)
			end)
		end
		poll()
	end)
	end)
	return 'started: see Group test in the agent report'
end

function AgentMoveMusic()
	local done, n = {}, 0
	for _, l in pairs(Agent.links) do
		if (l.leader and not done[l.leader]) then
			done[l.leader] = true
			local on = Agent.linkedRoomsOn(l.leader)
			if (on > 0) then Agent.moveToRoomsOn(l.leader, on) n = n + 1 end
		end
	end
	return string.format('move sent for %d speaker group(s): see Last room off in the agent report', n)
end

function AgentReport()
	local list = {}
	for id, c in pairs(Agent.consumers) do list[#list + 1] = tostring(c.label or '(no Echo chosen)') end
	table.sort(list)
	local methods = {}
	for label, d in pairs(Agent.devs) do
		if (d.directRefused) then methods[#methods + 1] = label .. ': routine' end
	end
	return table.concat({
		'Alexa Account Agent ' .. DRIVER_VERSION,
		'Alexa Status    : ' .. tostring(Properties['Alexa Status']),
		'Signed in       : ' .. tostring(AlexaRefreshToken() ~= nil),
		'Alexa Region    : ' .. tostring(Properties['Alexa Region']),
		'Echo devices    : ' .. tostring(#(Alexa.devices or {})),
		'Linked drivers  : ' .. tostring(#list) .. ((#list > 0) and (' (' .. table.concat(list, ', ') .. ')') or ''),
		'Requests queued : ' .. tostring(#(Alexa.queue or {})) .. (Alexa.busy and ' (one with Amazon)' or ''),
		'Routine method  : ' .. ((#methods > 0) and table.concat(methods, ', ') or 'none'),
		'Feedback        : ' .. tostring(Properties['Feedback Refresh']),
		'Now playing     : ' .. tostring(#npWatchers()) .. ' Echo Device(s) get the shared check every ' .. (NP_MS / 1000) .. ' s' ..
			(Agent.np.at and (', last ' .. os.date('%H:%M:%S', Agent.np.at) .. ' (HTTP ' .. tostring(Agent.np.code) .. ')') or '') ..
			((Agent.np.fails > 0) and (', ' .. Agent.np.fails .. ' failure(s), backing off') or ''),
		'Speaker groups  : ' .. Agent.linkReport(),
		'Last room off   : ' .. tostring(Agent.lastLinkNote or 'none'),
		'Groups read     : ' .. (Alexa.devicesRead and os.date('%H:%M:%S', Alexa.devicesRead) or 'at sign-in') .. ' (when a group session starts, then every 10 min while one plays)',
		'Move check      : ' .. tostring(Agent.lastMoveCheck or 'none'),
		'Move request    : ' .. (AlexaApi.lastCast and string.sub(maskIds(tostring(AlexaApi.lastCast.body2 or AlexaApi.lastCast.body)), 1, 1400) or 'none'),
		'Move answer     : ' .. (AlexaApi.lastCast and (tostring(AlexaApi.lastCast.code) .. ' ' .. string.sub(maskIds(tostring(AlexaApi.lastCast.answer or '')), 1, 300)) or 'none'),
		'Amazon traffic  : ' .. (AlexaHost.paused and ('PAUSED since ' .. tostring(Alexa.pausedSince) .. ', ' .. tostring(Alexa.pausedSkipped or 0) .. ' request(s) not sent') or 'on'),
		'Move refused    : ' .. (Agent.refusedTask and 'yes: no more moves on this music until a new session starts' or 'no'),
		'App identity    : ' .. Agent.appIdentityLine(),
		'Signed in since : ' .. AgentSinceLine(),
		'All rooms off   : ' .. tostring(Properties['When All Rooms Are Off'] or 'Keep the Group'),
		'Parked music    : ' .. tostring(Agent.parkNote or 'none'),
		'Room usage      : ' .. (function() local l = Usage.reportLines() return (#l > 0) and (table.concat(l, ', ') .. ' (music playing with the room on, last ' .. Usage.days .. ' days)') or 'none' end)(),
		'Room cleanup    : ' .. tostring(Agent.cleanupNote or 'nothing turned off yet') .. ' (rooms on an Echo Device source with nothing playing, after ' .. Agent.ROOM_CLEANUP_S .. ' s)',
		'Room on resume  : ' .. tostring(Agent.resumeNote or 'nothing yet'),
		'Announcements   : ' .. tostring(#Agent.announcements()) .. ' saved | volume (no driver) ' .. (Agent.announceLevel() > 0 and Agent.announceLevel() or 'left alone') .. ' | last: ' .. tostring(Agent.announceNote or 'none') .. ' | put back: ' .. tostring(Agent.annRestoreNote or 'none'),
		'Captured        : ' .. tostring(#AlexaApi.captured()) .. ' station(s) | My Likes and My Soundtrack: ' .. AlexaApi.placement() .. ' | last capture: ' .. tostring(Agent.captureNote or 'none'),
		'Dropout resume  : ' .. (Agent.resumeMinutes() > 0 and ('within ' .. Agent.resumeMinutes() .. ' min') or 'off') .. ' | ' .. tostring(Agent.resume.note or 'nothing yet'),
		'Screen test     : ' .. tostring(Agent.screenTest or 'not run') .. ' (stop uses: ' .. Agent.HOME_WAY .. ')',
		'Room put back   : ' .. tostring(Agent.lastRelink or 'none'),
		'Room turned off : ' .. tostring(Agent.lastLeft or 'none'),
		'Last room added : ' .. tostring(Agent.lastJoinNote or 'none'),
		'Group changes   : ' .. (Agent.change.busy and ('running: ' .. tostring(Agent.change.busy)) or 'idle') .. (next(Agent.change.pending) and ', changes waiting' or '') .. (Agent.change.lastSettle and (' | last ' .. Agent.change.lastSettle) or ''),
		'Playback gaps   : ' .. ((#Agent.gaps > 0) and table.concat(Agent.gaps, ' | ') or 'none seen') .. (function()
			for _, g in pairs(Agent.gapState) do if (g.gap) then return ' | stopped now since ' .. os.date('%H:%M:%S', g.gap.at) end end
			return ''
		end)(),
		'Paused room off : ' .. tostring(Agent.pausedOffNote or 'nothing yet') .. (function()
			local parts = {}
			for sel, t in pairs(Agent.pausedSince or {}) do parts[#parts + 1] = 'source ' .. tostring(sel) .. ' paused since ' .. os.date('%H:%M:%S', t) end
			return (#parts > 0) and (' | ' .. table.concat(parts, ', ')) or ''
		end)(),
		'Move history    : ' .. ((#Agent.moveHistory > 0) and table.concat(Agent.moveHistory, ' | ') or 'none'),
		'Combinations    : \n  ' .. table.concat(Combos.reportLines(), '\n  '),
		'C4 groups       : ' .. ((#C4Groups.reportLines() > 0) and ('\n  ' .. table.concat(C4Groups.reportLines(), '\n  ')) or 'none') .. ' (' .. ((C4Groups.days() < 0) and 'removed when their music ends' or (C4Groups.days() == 0 and 'kept' or ('purged after ' .. C4Groups.days() .. ' unused days'))) .. ')',
		'Group test      : ' .. ((#Agent.groupTest.lines > 0) and ('\n  ' .. table.concat(Agent.groupTest.lines, '\n  ')) or 'not run'),
		'Saved groups    : ' .. (function()
			local g = {}
			for label, d in pairs(Agent.devs) do
				if (d.group) then
					local others = 0
					for _, m in ipairs(d.members or {}) do if (m.other) then others = others + 1 end end
					local notes = { #(d.members or {}) .. ' members' }
					if (others > 0) then notes[#notes + 1] = others .. ' not an Echo here' end
					notes[#notes + 1] = d.fullMembers and 'full list' or 'device list only (offline Echos may be missing)'
					if (d.automatic) then notes[#notes + 1] = 'made by Amazon, never used as a match' end
					g[#g + 1] = label .. ' (' .. table.concat(notes, ', ') .. ')'
				end
			end
			table.sort(g)
			return (#g > 0) and ('\n  ' .. table.concat(g, '\n  ')) or 'none'
		end)(),
		'Echos on account: ' .. (function()
			local driven = {}
			for _, e in ipairs(Combos.echos()) do driven[e.serial] = true end
			local g = {}
			for label, d in pairs(Agent.devs) do
				if (not d.group) then
					g[#g + 1] = string.format('%s (%s, %s)', label, (d.online == true and 'online') or (d.online == false and 'OFFLINE') or 'online unknown', driven[d.serial] and 'Echo Device' or 'no driver')
				end
			end
			table.sort(g)
			return (#g > 0) and ('\n  ' .. table.concat(g, '\n  ')) or 'none'
		end)(),
	}, '\n')
end

function Agent.linkReport()
	local playing, out = 0, {}
	for _, cl in pairs(Agent.clusters or {}) do if (LINK_STATES[cl.state]) then playing = playing + 1 end end
	local ids = {}
	for cid in pairs(Agent.links) do ids[#ids + 1] = cid end
	table.sort(ids)
	for _, cid in ipairs(ids) do
		local l = Agent.links[cid]
		local c = Agent.consumers[cid] or {}
		out[#out + 1] = string.format('%s %s%s', tostring(c.label or cid), l.role, l.role == 'follower' and (' of ' .. tostring((Agent.consumers[l.leader] or {}).label or l.leader)) or '')
	end
	return string.format('%d playing%s', playing, (#out > 0) and (': ' .. table.concat(out, ', ')) or ', no Echo Devices linked')
end

--------------------------------------------------------------------------------
-- Driver entry points
--------------------------------------------------------------------------------

function ExecuteCommand(strCommand, tParams)
	tParams = tParams or {}
	if (strCommand == 'LUA_ACTION' and tParams.ACTION) then strCommand = tParams.ACTION end
	local ok, err = pcall(function()
		if (strCommand == 'ALEXA_HELLO') then
			local id = tonumber(tParams.DEVICE_ID)
			if (id == nil) then return end
			local label = tParams.LABEL
			if (label == '' or label == 'none') then label = nil end
			local echoId = (tParams.ECHO_ID ~= '' and tParams.ECHO_ID) or nil
			local byId = echoId and Agent.deviceById(echoId)
			if (byId) then label = byId.label end -- renamed in the Alexa app: the id wins
			Agent.consumers[id] = { label = label, echoId = echoId, seen = os.time(), np = (tParams.NP == 'Yes'),
				src = tonumber(tParams.SRC), spk = tonumber(tParams.SPK), room = tonumber(tParams.ROOM),
				pauseOff = tonumber(tParams.PAUSE_OFF) or 0, dndBypass = (tParams.DND_BYPASS == 'Yes'), annVol = tonumber(tParams.ANN_VOL) }
			updateCounts()
			Agent.peersSent = nil
			Agent.broadcastPeers()
			AgentNpSchedule()
			tell(id, 'ALEXA_DEVICES', devicesMessage())
			if (AlexaRefreshToken()) then
				if (not Alexa.devices) then AlexaWithSession(function() end) end
			elseif (tParams.HAS_SIGNIN == 'Yes' and AgentKept('AgentSignedOut') ~= 'Yes' and (C4:GetDevicesByC4iName(SHOW_FILE) or {})[id]) then
				-- an Echo Show with FireTV still holding its own sign-in: take it over
				Agent.shareUntil = os.time() + 60
				tell(id, 'ALEXA_SHARE_REQUEST', { AGENT_ID = myId() })
			end
		elseif (strCommand == 'ALEXA_BYE') then
			local id = tonumber(tParams.DEVICE_ID)
			if (id) then Agent.consumers[id] = nil Agent.links[id] = nil updateCounts() Agent.broadcastPeers() end
		elseif (strCommand == 'ALEXA_ROOM_OFF') then
			local id = tonumber(tParams.DEVICE_ID)
			if (id) then Agent.roomOff(id) end
		elseif (strCommand == 'ALEXA_ROOM_JOIN') then
			local id = tonumber(tParams.DEVICE_ID)
			if (id) then Agent.roomJoin(id, tonumber(tParams.SRC)) end
		elseif (strCommand == 'ALEXA_SEND') then handleSend(tParams)
		elseif (strCommand == 'ALEXA_READ') then handleRead(tParams)
		elseif (strCommand == 'ALEXA_NP_READ') then handleNpRead(tParams)
		elseif (strCommand == 'ALEXA_NP_COMMAND') then handleNpCommand(tParams)
		elseif (strCommand == 'ALEXA_BROWSE') then handleBrowse(tParams)
		elseif (strCommand == 'ALEXA_PLAY_ITEM') then handlePlayItem(tParams)
		elseif (strCommand == 'ALEXA_SHARE_TOKEN') then acceptShare(tParams)
		elseif (strCommand == 'ALEXA_SIGNIN_LINK') then AlexaCreateSignInLink()
		elseif (strCommand == 'ALEXA_SIGNIN_COMPLETE') then
			AlexaCompleteSignIn(tParams.ADDRESS, { deviceId = tParams.DEVICE_ID, verifier = tParams.VERIFIER })
		elseif (strCommand == 'ALEXA_STATUS_REQUEST') then AlexaPushStatus()
		elseif (strCommand == 'USE_SHOW_SIGNIN') then
			Agent.shareReplace = true
			AgentRequestShare(true)
		elseif (strCommand == 'REFRESH_DEVICES') then AgentReset()
		elseif (strCommand == 'SIGN_OUT') then AgentSignOut()
		elseif (strCommand == 'DIAGNOSTICS') then print(AgentReport())
		elseif (strCommand == 'GROUP_TIMING_TEST') then print(AgentGroupTest())
		elseif (strCommand == 'MOVE_MUSIC') then print(AgentMoveMusic())
		elseif (strCommand == 'PURGE_C4_GROUPS') then C4Groups.purge(true, function(m) print(m) end)
		elseif (strCommand == 'Announce') then Agent.announce(tParams.Announcement, tParams.Echo)
		elseif (strCommand == 'Announce Text') then Agent.announce(tParams.Text, tParams.Echo)
		elseif (strCommand == 'Play Captured Station') then Agent.playStation(tParams.Station, tParams.Echo)
		elseif (strCommand == 'ALEXA_ANNOUNCE') then Agent.announce(tParams.TEXT, tParams.ECHO)
		elseif (strCommand == 'TEST_ANNOUNCEMENT') then
			local n = tonumber(tParams.Announcement) or 1
			local typed = tostring(tParams['Echo name (blank: Test Announcement Echo setting)'] or ''):gsub('^%s+', ''):gsub('%s+$', '')
			local echo = (typed ~= '') and typed or (Properties['Test Announcement Echo'] or Agent.ALL_ECHOS)
			Agent.announce(Properties['Announcement ' .. n], echo, function(_, note) print('Test Announcement: ' .. note) end)
		elseif (strCommand == 'CAPTURE_NOW') then Agent.capture(function(_, lines) print('Capture What\'s Playing: ' .. table.concat(lines, ' | ')) end)
		else
			dbg('unhandled command: %s', tostring(strCommand))
		end
	end)
	if (not ok) then dbg('error in %s: %s', tostring(strCommand), tostring(err)) end
end

-- Captured Stations: fixed fields "Captured Station 1".."N" (Control4 can't add
-- properties at run time). A field shows once something is captured into it.
-- Clearing a field removes that row; editing it changes the name Alexa is asked for.
Agent.CAPTURE_MAX = 10
function Agent.showCaptured()
	local rows = AlexaApi.captured()
	local bySlot = {}
	for _, c in ipairs(rows) do bySlot[c.slot] = c end
	for i = 1, Agent.CAPTURE_MAX do
		local name = 'Captured Station ' .. i
		local c = bySlot[i]
		local text = c and c.name or ''
		if (Properties[name] ~= text) then C4:UpdateProperty(name, text) end
		pcall(function() C4:SetPropertyAttribs(name, c and 0 or 1) end)
		local mname = name .. ' Play Method'
		local m = c and AlexaApi.playMethod(c) or AlexaApi.METHOD_VOICE
		if (Properties[mname] ~= m) then C4:UpdateProperty(mname, m) end
		pcall(function() C4:SetPropertyAttribs(mname, c and 0 or 1) end)
		-- Shuffle: playlists only (a station has no order)
		local sname = name .. ' Shuffle'
		local sh = c and AlexaApi.shuffleOn(c)
		local sv = (sh == false) and 'Off' or 'On'
		if (Properties[sname] ~= sv) then C4:UpdateProperty(sname, sv) end
		pcall(function() C4:SetPropertyAttribs(sname, (sh ~= nil) and 0 or 1) end)
	end
	pcall(function() C4:SetPropertyAttribs('My Likes Shuffle', (AlexaApi.placement() ~= AlexaApi.PLACE_OFF) and 0 or 1) end)
end
function Agent.shuffleEdited(i)
	local v = Properties['Captured Station ' .. i .. ' Shuffle']
	for _, c in ipairs(AlexaApi.captured()) do
		if (c.slot == i) then c.shuffle = (v ~= 'Off') break end
	end
	Agent.showCaptured()
end
-- Each station's own play method (Voice Request / Saved Request), kept with it.
function Agent.methodEdited(i)
	local v = Properties['Captured Station ' .. i .. ' Play Method']
	for _, c in ipairs(AlexaApi.captured()) do
		if (c.slot == i) then c.method = (v == AlexaApi.METHOD_SAVED) and AlexaApi.METHOD_SAVED or AlexaApi.METHOD_VOICE break end
	end
	Agent.showCaptured()
end
-- Field numbers are fixed: clearing one leaves it empty (hidden), the others
-- keep their numbers; editing one renames the row (what plays doesn't change).
function Agent.capturedEdited(i)
	local rows = AlexaApi.captured()
	local v = tostring(Properties['Captured Station ' .. i] or ''):gsub('^%s+', ''):gsub('%s+$', '')
	for k, c in ipairs(rows) do
		if (c.slot == i) then
			if (v == '') then table.remove(rows, k) else c.name = v end
			break
		end
	end
	Agent.showCaptured()
end
-- Play Captured Station (programming): the station by its own id, on one Echo
-- or one of the user's own groups (by id), through the same request as the
-- For You row.
function Agent.stationItems()
	local list = {}
	for _, c in ipairs(AlexaApi.captured()) do list[#list + 1] = tostring(c.name) .. ' [' .. tostring(c.cid) .. ']' end
	return list
end
function Agent.resolveOne(echo)
	echo = tostring(echo or ''):gsub('^%s+', ''):gsub('%s+$', '')
	local id = string.match(echo, '%[(%w+)%]%s*$')
	local dev = id and Agent.deviceById(id)
	if (dev == nil) then
		local want = string.lower(string.gsub(echo, '%s*%[%w+%]%s*$', ''))
		for _, d in ipairs(Alexa.devices or {}) do
			if (d.serial and string.lower(tostring(d.label or '')) == want and (not d.group or Agent.userGroup(d))) then dev = d break end
		end
	end
	return dev
end
-- After Play Captured Station: ask the Echo Device driver of each Echo it
-- plays on (each member of a group) to turn its Control4 room on once it sees
-- that Echo playing, without a resume or room-on volume. Returns report text.
function Agent.roomsOn(dev)
	local members = { dev }
	if (dev.group) then
		local devs = Agent.resolveTarget(Agent.targetItem(dev))
		members = devs or {}
	end
	local n = 0
	for _, m in ipairs(members) do
		local mid = m.serial and Agent.idOf(m.serial)
		for cid, cons in pairs(Agent.consumers) do
			if ((mid and cons.echoId == mid) or (cons.echoId == nil and cons.label == m.label)) then
				tell(cid, 'ALEXA_ROOM_ON', { LABEL = tostring(cons.label or m.label) })
				n = n + 1
			end
		end
	end
	return (n > 0) and string.format('; asked %d Echo driver%s to turn %s room on', n, n == 1 and '' or 's', n == 1 and 'its' or 'their') or '; no Echo driver to turn a room on'
end
function Agent.playStation(station, echo, cb)
	local function fin(msg) if (AlexaHost.onCaptureNote) then AlexaHost.onCaptureNote(msg) end if (cb) then cb(msg) end end
	local cid = string.match(tostring(station or ''), '%[(S%d+)%]%s*$')
	local c = cid and AlexaApi.capturedById(cid)
	if (c == nil) then
		local want = string.lower(string.gsub(tostring(station or ''), '%s*%[S%d+%]%s*$', ''))
		if (cid == nil) then for _, r in ipairs(AlexaApi.captured()) do if (string.lower(tostring(r.name)) == want) then c = r end end end
	end
	if (c == nil) then fin(string.format('Play Captured Station: "%s" is no longer captured (it was cleared): nothing played', tostring(station))) return end
	AlexaWithSession(function(ok)
		if (not ok) then fin('Play Captured Station: Error: not connected to Amazon (not signed in, or no internet connection)') return end
		local dev = Agent.resolveOne(echo)
		if (dev == nil) then fin(string.format('Play Captured Station: no Echo or group found for "%s": nothing played', tostring(echo))) return end
		AlexaApi.playCaptured(dev, c, function(code)
			if (code and code >= 200 and code < 300) then
				local rooms = Agent.roomsOn(dev)
				if (AlexaApi.playMethod(c) == AlexaApi.METHOD_VOICE) then
					fin(string.format('Play Captured Station: %s%s; checking what started...', tostring(AlexaApi.lastVoice), rooms))
				else
					fin(string.format('Play Captured Station: "%s" started on %s by Saved Request (HTTP %s)%s', tostring(c.name), tostring(dev.label), tostring(code), rooms))
				end
			elseif (code ~= 404) then fin(string.format('Play Captured Station: "%s" on %s: Error: Amazon refused it (HTTP %s); play it again and capture it again', tostring(c.name), tostring(dev.label), tostring(code))) end
		end)
	end)
end
AlexaHost.onCaptured = function() Agent.showCaptured() end

-- Capture What's Playing (agent action): every playlist or station playing now
-- on any Echo is added as a captured station.
-- Capture Status (read only, always shown): the last capture, or a captured
-- row that could not be played, with the controller's local time
function Agent.captureStatus(text)
	local line = os.date('%Y-%m-%d %H:%M') .. ': ' .. tostring(text or '')
	if (#line > 250) then line = string.sub(line, 1, 247) .. '...' end
	pcall(function() C4:UpdateProperty('Capture Status', line) end)
end
AlexaHost.onCaptureNote = function(note) Agent.captureNote = os.date('%H:%M:%S') .. ' ' .. tostring(note) Agent.captureStatus(note) end
-- Capture keeps checking by itself while something playing is not in Recently
-- Played yet: Recently Played asked every CAPTURE_CHECK_S, Capture Status
-- counts down every 5 s, gives up after CAPTURE_WAIT_S. The items are the ones
-- playing when capture was pressed; pressing it again starts over.
Agent.CAPTURE_WAIT_S = 30
Agent.CAPTURE_CHECK_S = 10
Agent.CAPTURE_TICK_S = 5
function Agent.capture(cb)
	Agent.captureGen = (Agent.captureGen or 0) + 1
	local gen = Agent.captureGen
	local pressed = os.time()
	AlexaApi.captureNow(Agent.CAPTURE_MAX, function(added, lines, pending)
		if (gen ~= Agent.captureGen) then return end
		if (cb) then cb(added, lines) end
		Agent.captureLog = {}
		if (pending == nil or #pending == 0) then Agent.captureDone(lines) return end
		-- keep the results of this first check, minus the "not yet" lines
		local keep, names = {}, {}
		for _, cd in ipairs(pending) do names[#names + 1] = cd.row.name end
		for _, l in ipairs(lines) do
			local isPending = false
			for _, n in ipairs(names) do if (string.find(l, '"' .. n .. '"', 1, true) == 1 and string.find(l, 'not in Recently Played yet', 1, true)) then isPending = true end end
			if (not isPending) then keep[#keep + 1] = l end
		end
		local st = { gen = gen, pending = pending, keep = keep, pressed = pressed, ends = pressed + Agent.CAPTURE_WAIT_S, checks = 1, nextCheck = os.time() + Agent.CAPTURE_CHECK_S }
		Agent.capturing = st
		Agent.captureShowWaiting()
		Agent.captureTick(st)
	end)
end
function Agent.captureShowWaiting()
	local st = Agent.capturing
	if (st == nil) then return end
	local names = {}
	for _, cd in ipairs(st.pending) do names[#names + 1] = cd.row.name end
	local left = math.max(0, st.ends - os.time())
	local text = string.format('Still capturing: %s, waiting for Recently Played (%d s left, checked %d time%s)', table.concat(names, ', '), left, st.checks, st.checks == 1 and '' or 's')
	if (#st.keep > 0) then text = text .. '; ' .. table.concat(st.keep, '; ') end
	Agent.captureStatus(text)
end
function Agent.captureTick(st)
	C4:SetTimer(Agent.CAPTURE_TICK_S * 1000, function()
		if (Agent.capturing ~= st or st.gen ~= Agent.captureGen) then return end
		local now = os.time()
		if (st.busy or now < st.nextCheck) then
			if (now >= st.ends and not st.busy) then Agent.captureGiveUp(st) return end
			Agent.captureShowWaiting()
			Agent.captureTick(st)
			return
		end
		st.busy = true
		AlexaApi.captureCands(st.pending, nil, Agent.CAPTURE_MAX, function(added, lines, pending, failed)
			st.busy = false
			if (Agent.capturing ~= st or st.gen ~= Agent.captureGen) then return end
			st.checks = st.checks + 1
			st.nextCheck = os.time() + Agent.CAPTURE_CHECK_S
			if (not failed) then
				local still = {}
				for _, cd in ipairs(pending or {}) do still[cd.row.name] = true end
				for _, cd in ipairs(st.pending) do
					if (not still[cd.row.name]) then
						dbg('capture: "%s" showed up in Recently Played %d s after capture was pressed', cd.row.name, os.time() - st.pressed)
						Agent.captureLog[#Agent.captureLog + 1] = string.format('"%s" in Recently Played after %d s', cd.row.name, os.time() - st.pressed)
					end
				end
				for _, l in ipairs(lines) do
					if (not string.find(l, 'not in Recently Played yet', 1, true)) then st.keep[#st.keep + 1] = l end
				end
				st.pending = pending or {}
			end
			if (#st.pending == 0) then Agent.capturing = nil Agent.captureDone(st.keep) return end
			if (os.time() >= st.ends) then Agent.captureGiveUp(st) return end
			Agent.captureShowWaiting()
			Agent.captureTick(st)
		end)
	end)
end
function Agent.captureGiveUp(st)
	Agent.capturing = nil
	local lines = {}
	for _, cd in ipairs(st.pending) do
		dbg('capture: "%s" not in Recently Played %d s after capture was pressed', cd.row.name, os.time() - st.pressed)
		Agent.captureLog[#Agent.captureLog + 1] = string.format('"%s" not in Recently Played after %d s', cd.row.name, os.time() - st.pressed)
		lines[#lines + 1] = string.format('"%s" not captured: it did not show up in Recently Played within %d s; let it play a little longer and capture again', cd.row.name, Agent.CAPTURE_WAIT_S)
	end
	for _, l in ipairs(st.keep) do lines[#lines + 1] = l end
	Agent.captureDone(lines)
end
function Agent.captureRestartCheck()
	if (string.find(tostring(Properties['Capture Status'] or ''), 'Still capturing', 1, true)) then
		Agent.captureStatus('capture stopped by a driver restart before it finished; press Capture What\'s Playing again')
	end
end
function Agent.captureDone(lines)
	Agent.capturing = nil
	Agent.captureNote = os.date('%H:%M:%S') .. ' ' .. table.concat(lines, ' | ')
	if (Agent.captureLog and #Agent.captureLog > 0) then Agent.captureNote = Agent.captureNote .. ' | timing: ' .. table.concat(Agent.captureLog, ', ') end
	dbg('capture: %s', Agent.captureNote)
	Agent.captureStatus(table.concat(lines, '; '))
end

-- Announcements: fixed fields "Announcement 1".."N"; the next empty one shows
-- once the one before it is filled in.
Agent.ANNOUNCE_MAX = 10
Agent.ALL_ECHOS = 'All Echos'
function Agent.showAnnouncements()
	local prevFilled = true
	for i = 1, Agent.ANNOUNCE_MAX do
		local name = 'Announcement ' .. i
		local filled = tostring(Properties[name] or '') ~= ''
		pcall(function() C4:SetPropertyAttribs(name, (filled or prevFilled) and 0 or 1) end)
		prevFilled = filled
	end	-- "0 = off" from before the switch: saved 0 comes up Off
	if (tonumber(Properties['Announcement Volume (Echos Without a Driver)']) == 0) then
		C4:UpdateProperty('Use Announcement Volume (Echos Without a Driver)', 'Off')
		C4:UpdateProperty('Announcement Volume (Echos Without a Driver)', '50')
	end
	pcall(function() C4:SetPropertyAttribs('Announcement Volume (Echos Without a Driver)', (Properties['Use Announcement Volume (Echos Without a Driver)'] == 'On') and 0 or 1) end)
end
function Agent.announcements()
	local list = {}
	for i = 1, Agent.ANNOUNCE_MAX do
		local t = tostring(Properties['Announcement ' .. i] or ''):gsub('^%s+', ''):gsub('%s+$', '')
		if (t ~= '') then list[#list + 1] = t end
	end
	return list
end
-- Echos on the account (not groups), by label
function Agent.echoLabels()
	local labels = {}
	for _, d in ipairs(Alexa.devices or {}) do
		if (not d.group and d.label and d.serial) then labels[#labels + 1] = d.label end
	end
	table.sort(labels)
	return labels
end
-- Announcement targets: every Echo, then the user's own Alexa groups (not the
-- groups this agent makes, and not Amazon's automatic ones such as Everywhere).
-- Shown as "Name [id]": the id is what counts, so a rename in the Alexa app
-- doesn't break saved programming or settings.
function Agent.userGroup(d)
	if (not d.group or d.automatic or d.serial == nil) then return false end
	local name = tostring(d.name or d.label or '')
	if (name == 'C4' or string.sub(name, 1, #C4Groups.PREFIX) == C4Groups.PREFIX) then return false end
	if (C4Groups.all()[d.serial]) then return false end
	return true
end
function Agent.targetItem(d) return tostring(d.label) .. ' [' .. tostring(Agent.idOf(d.serial)) .. ']' end
function Agent.targetItems()
	local echos, groups = {}, {}
	for _, d in ipairs(Alexa.devices or {}) do
		if (d.serial and d.label) then
			if (not d.group) then echos[#echos + 1] = Agent.targetItem(d)
			elseif (Agent.userGroup(d)) then groups[#groups + 1] = Agent.targetItem(d) end
		end
	end
	table.sort(echos) table.sort(groups)
	local list = { Agent.ALL_ECHOS }
	for _, l in ipairs(echos) do list[#list + 1] = l end
	for _, l in ipairs(groups) do list[#list + 1] = l end
	return list
end
-- The Echos a choice stands for, read now (a group's members as they are now).
-- Accepts "Name [id]", a bare id, or (from before ids) a name in any case.
-- Returns devs, where (text for the report), or nil, why.
function Agent.resolveTarget(echo)
	echo = tostring(echo or ''):gsub('^%s+', ''):gsub('%s+$', '')
	local echosOnly = {}
	for _, d in ipairs(Alexa.devices or {}) do if (not d.group and d.serial) then echosOnly[#echosOnly + 1] = d end end
	if (echo == '' or string.lower(echo) == string.lower(Agent.ALL_ECHOS)) then return echosOnly, 'all ' .. #echosOnly .. ' Echos' end
	local id = string.match(echo, '%[(%w+)%]%s*$') or (string.match(echo, '^%w%w%w%w$') and echo)
	local dev = id and Agent.deviceById(id)
	if (dev == nil) then
		local want = string.lower(string.gsub(echo, '%s*%[%w+%]%s*$', ''))
		for _, d in ipairs(Alexa.devices or {}) do
			local l = string.lower(tostring(d.label or ''))
			if (d.serial and (l == want or (d.group and string.lower(tostring(d.name or '')) == want))) then
				if (not d.group or Agent.userGroup(d)) then dev = d break end
			end
		end
	end
	if (dev == nil) then return nil, 'no Echo or group found for "' .. echo .. '"' end
	if (not dev.group) then return { dev }, tostring(dev.label) end
	local devs = {}
	for _, m in ipairs(dev.members or {}) do
		if (not m.other) then
			for _, d in ipairs(echosOnly) do if (d.serial == m.serial) then devs[#devs + 1] = d end end
		end
	end
	if (#devs == 0) then return nil, 'group "' .. tostring(dev.label) .. '" has no Echos' end
	return devs, tostring(dev.label) .. ' (' .. #devs .. ' Echos)'
end

-- Values from other drivers in the text: {device:VARIABLE}, where device is the
-- device id or its name as shown in Composer, and VARIABLE is the variable's name
-- (as listed in Programming) or its number. "The brisket is at {Traeger
-- Grill:PROBE_TEMP_F} degrees" says the probe's value now. A value that can't be
-- found is said as "unknown" and named in the report.
function Agent.findDevice(key)
	local id = tonumber(key)
	if (id) then return id end
	local want = string.lower((tostring(key):gsub('^%s+', ''):gsub('%s+$', '')))
	local xml
	pcall(function() xml = C4:GetProjectItems('LIMIT_DEVICE_DATA', 'NO_ROOT_TAGS') end)
	local seen = {}
	for item in string.gmatch(tostring(xml or ''), '<item>(.-)</item>') do
		local n, i = string.match(item, '<name>(.-)</name>'), string.match(item, '<id>(%d+)</id>')
		if (i) then seen[tonumber(i)] = true end
		if (n and i and string.lower(n) == want) then
			-- remembered, so the text keeps working after the device is renamed
			PersistData = PersistData or {}
			PersistData.placeIds = PersistData.placeIds or {}
			PersistData.placeIds[want] = tonumber(i)
			return tonumber(i)
		end
	end
	local kept = PersistData and PersistData.placeIds and PersistData.placeIds[want]
	if (kept and (xml == nil or seen[kept])) then return kept end -- renamed since: still the same device
	return nil
end
function Agent.fillText(text)
	local missing = {}
	local out = string.gsub(tostring(text or ''), '{([^{}:]+):([^{}]+)}', function(dev, var)
		local id = Agent.findDevice(dev)
		local vars
		if (id) then pcall(function() vars = C4:GetDeviceVariables(id) end) end
		local wantName = string.lower((var:gsub('^%s+', ''):gsub('%s+$', '')))
		for k, v in pairs(type(vars) == 'table' and vars or {}) do
			local name = type(v) == 'table' and (v.name or v.NAME) or tostring(k)
			local value = type(v) == 'table' and (v.value or v.VALUE) or v
			if (tostring(k) == wantName or string.lower(tostring(name)) == wantName) then
				value = tostring(value or '')
				if (string.match(value, '^%-?%d+%.%d+$')) then value = (value:gsub('0+$', ''):gsub('%.$', '')) end
				return value
			end
		end
		missing[#missing + 1] = dev .. ':' .. var
		return 'unknown'
	end)
	return out, missing
end

-- Say text on one Echo (by label) or on every Echo on the account.
function Agent.announce(text, echo, cb)
	text = tostring(text or ''):gsub('^%s+', ''):gsub('%s+$', '')
	local function fin(ok, note)
		Agent.announceNote = os.date('%H:%M:%S') .. ' ' .. note
		dbg('announcement: %s', Agent.announceNote)
		if (cb) then cb(ok, note) end
	end
	if (text == '') then fin(false, 'nothing to say (empty announcement)') return end
	local missing
	text, missing = Agent.fillText(text)
	local gaps = (#missing > 0) and (' (not found: ' .. table.concat(missing, ', ') .. ')') or ''
	if (string.len(text) > 250) then text = string.sub(text, 1, 250) end
	local devs, where = Agent.resolveTarget(echo)
	if (devs == nil or #devs == 0) then fin(false, where or 'no Echo found') return end
	Agent.prepareAnnouncement(devs, text, function(raisedNote)
		AlexaApi.announce(devs, text, function(code)
			local ok = code and code >= 200 and code < 300
			fin(ok, string.format('"%s" on %s: HTTP %s%s%s', text, where, tostring(code), gaps, raisedNote or ''))
		end)
	end)
end

--[[
	Before and after an announcement, for each chosen Echo:
	  Announcement Volume (each Echo Device / Echo Show driver; the agent's own
	  setting for Echos without a driver; 0 = leave volumes alone): an Echo quieter than that
	  level and not playing music is turned up to it, and goes back to its old
	  volume afterwards unless someone changed the volume in the meantime. It only
	  ever turns an Echo up, never down.
	  DND Bypass (set on each Echo Device / Echo Show driver, Off by default): an
	  Echo with Do Not Disturb on has it turned off (and checked) before the
	  announcement, and on again afterwards, always, also after a failed
	  announcement. With it Off, or for an Echo with no driver, an Echo on Do Not
	  Disturb is left alone.
	"Afterwards" is once the announcement should be over (chime plus about 80 ms
	a character). A second announcement before the first is over keeps what the
	first saved and moves the put-back later. What was changed is kept in
	PersistData, so a restart in between still puts it back. While changed, the
	Echo drivers keep being told the old volume and Do Not Disturb on, so their
	Do Not Disturb events and keypad LEDs don't react.
]]
Agent.annVol = Agent.annVol or {}
-- Announcement Volume is set per Echo on its Echo Device or Echo Show driver;
-- the agent's own setting is for Echos that have no driver.
local function clampLevel(v) return math.max(0, math.min(100, math.floor(tonumber(v) or 0))) end
function Agent.announceLevel()
	if (Properties['Use Announcement Volume (Echos Without a Driver)'] ~= 'On') then return 0 end
	return clampLevel(Properties['Announcement Volume (Echos Without a Driver)'])
end
function Agent.levelFor(serial)
	for _, c in pairs(Agent.consumers) do
		local d = c.label and Agent.devs[c.label]
		if (c.annVol and d and d.serial == serial) then return clampLevel(c.annVol) end
	end
	return Agent.announceLevel()
end
function Agent.anyLevel()
	if (Agent.announceLevel() > 0) then return true end
	for _, c in pairs(Agent.consumers) do if ((tonumber(c.annVol) or 0) > 0) then return true end end
	return false
end
-- DND Bypass is set per Echo, on its Echo Device or Echo Show driver
function Agent.dndBypass(serial)
	for _, c in pairs(Agent.consumers) do
		local d = c.label and Agent.devs[c.label]
		if (c.dndBypass and d and d.serial == serial) then return true end
	end
	return false
end
function Agent.anyBypass()
	for _, c in pairs(Agent.consumers) do if (c.dndBypass) then return true end end
	return false
end
local function annSave()
	PersistData = PersistData or {}
	local keep = {}
	for serial, e in pairs(Agent.annVol) do keep[serial] = { orig = e.orig, level = e.level, raised = e.raised, dnd = e.dnd, deviceType = e.deviceType, label = e.label } end
	PersistData.annRestore = keep
end
function Agent.annDurationMs(text)
	return math.max(6000, 5000 + 80 * string.len(tostring(text or '')))
end
function Agent.prepareAnnouncement(devs, text, go)
	if (not Agent.anyLevel() and not Agent.anyBypass()) then go(nil) return end
	AlexaApi.readVolumes(function(vols)
		AlexaApi.readDnd(function(dnds)
			AlexaApi.get(AlexaApi.allSessionsPath(), function(code, body)
				local playing = {}
				local known = (code == 200)
				local data = (code == 200) and AlexaJsonDecode(body or '') or nil
				for _, sess in ipairs(type(data) == 'table' and type(data.mediaSessionList) == 'table' and data.mediaSessionList or {}) do
					local np = type(sess) == 'table' and sess.nowPlayingData
					if (type(np) == 'table' and np.playerState == 'PLAYING') then
						for _, ep in ipairs(type(sess.endpointList) == 'table' and sess.endpointList or {}) do
							if (type(ep) == 'table' and type(ep.id) == 'table' and ep.id.deviceSerialNumber) then playing[ep.id.deviceSerialNumber] = true end
							for _, m in ipairs(type(ep) == 'table' and type(ep.memberList) == 'table' and ep.memberList or {}) do
								if (type(m) == 'table' and m.deviceSerialNumber) then playing[m.deviceSerialNumber] = true end
							end
						end
					end
				end
				local steps, raised, dndOff, skipped = {}, 0, 0, 0
				local untilMs = AlexaNowMs() + Agent.annDurationMs(text)
				for _, d in ipairs(devs) do
					local v = type(vols) == 'table' and vols[d.serial] or nil
					local dndOn = type(dnds) == 'table' and dnds[d.serial] == true
					local e = Agent.annVol[d.serial]
					local level = Agent.levelFor(d.serial)
					local override = Agent.dndBypass(d.serial)
					if (dndOn and not override and not (e and e.dnd)) then
						skipped = skipped + 1 -- on Do Not Disturb: it won't speak, leave it alone
					else
						if (e == nil) then
							e = { level = level, deviceType = d.deviceType, label = d.label }
						end
						e.untilMs = math.max(e.untilMs or 0, untilMs) -- a second announcement keeps what the first saved
						if (dndOn and override and not e.dnd) then
							e.dnd = true
							steps[#steps + 1] = { dev = d, kind = 'dnd', value = false }
							dndOff = dndOff + 1
						end
						if (level > 0 and v and known and not playing[d.serial]) then -- music or unknown: leave it
							if (not e.raised and v.volume < level) then e.raised, e.orig = true, v.volume end
							if (e.raised and v.volume < level) then steps[#steps + 1] = { dev = d, kind = 'level', value = level } raised = raised + 1 end
						end
						if (e.raised or e.dnd) then Agent.annVol[d.serial] = e end
					end
				end
				annSave()
				local i = 0
				local function nextStep()
					i = i + 1
					local st = steps[i]
					if (st == nil) then
						local function done(check)
							Agent.scheduleRestore()
							go(string.format(' (turned up: %d, Do Not Disturb off: %d%s, left alone: %d)', raised, dndOff, check or '', skipped))
						end
						if (dndOff == 0) then done() return end
						AlexaApi.readDnd(function(after) -- check it really is off
							local still = 0
							for serial, e in pairs(Agent.annVol) do if (e.dnd and type(after) == 'table' and after[serial]) then still = still + 1 end end
							done(still > 0 and (', still on: ' .. still) or ', checked')
						end)
						return
					end
					AlexaApi.send({ serial = st.dev.serial, deviceType = st.dev.deviceType }, st.kind, st.value, 'Auto', function() nextStep() end)
				end
				nextStep()
			end)
		end)
	end)
end
function Agent.scheduleRestore()
	if (Agent.restoreTimer) then pcall(function() Agent.restoreTimer:Cancel() end) Agent.restoreTimer = nil end
	local soonest
	for _, e in pairs(Agent.annVol) do if (soonest == nil or (e.untilMs or 0) < soonest) then soonest = e.untilMs or 0 end end
	if (soonest == nil) then return end
	local wait = math.max(500, soonest - AlexaNowMs())
	Agent.restoreTimer = C4:SetTimer(wait, function() Agent.restoreTimer = nil pcall(Agent.restoreVolumes) end)
end
function Agent.restoreVolumes()
	local now = AlexaNowMs()
	local due = {}
	for serial, e in pairs(Agent.annVol) do if ((e.untilMs or 0) <= now) then due[serial] = e end end
	if (next(due) == nil) then Agent.scheduleRestore() return end
	AlexaApi.readVolumes(function(vols)
		local notes = {}
		for serial, e in pairs(due) do
			Agent.annVol[serial] = nil
			local name = tostring(e.label or serial:sub(-2))
			if (e.dnd) then
				AlexaApi.send({ serial = serial, deviceType = e.deviceType }, 'dnd', true, 'Auto', function() end)
				notes[#notes + 1] = name .. ' Do Not Disturb back on'
			end
			if (e.raised) then
				local v = type(vols) == 'table' and vols[serial]
				if (v and v.volume == e.level) then
					AlexaApi.send({ serial = serial, deviceType = e.deviceType }, 'level', e.orig, 'Auto', function() end)
					notes[#notes + 1] = name .. ' volume back to ' .. tostring(e.orig) .. ' (was at ' .. tostring(e.level) .. ')'
				else
					notes[#notes + 1] = name .. ' volume left (changed meanwhile)'
				end
			end
		end
		annSave()
		Agent.annRestoreNote = os.date('%H:%M:%S') .. ' ' .. table.concat(notes, ', ')
		Agent.scheduleRestore()
	end)
end
-- after a restart: what was changed before it is put back once the Echos are read
function Agent.resumeRestore()
	local kept = PersistData and PersistData.annRestore
	if (type(kept) ~= 'table') then return end
	for serial, e in pairs(kept) do
		if (Agent.annVol[serial] == nil) then
			Agent.annVol[serial] = { orig = tonumber(e.orig), level = tonumber(e.level), raised = e.raised, dnd = e.dnd,
				deviceType = e.deviceType, label = e.label, untilMs = AlexaNowMs() + 20000 }
		end
	end
	Agent.scheduleRestore()
end

-- Test Announcement Echo: All Echos + each Echo (a property, because Composer
-- doesn't fill a dynamic list in an action's parameters).
function Agent.fillEchoList()
	local list = Agent.targetItems()
	local cur = tostring(Properties['Test Announcement Echo'] or '')
	local curId = string.match(cur, '%[(%w+)%]%s*$')
	local keep = Agent.ALL_ECHOS
	for _, l in ipairs(list) do
		-- same id (renamed in the Alexa app), or a name saved before ids
		if (l == cur or (curId and string.match(l, '%[(%w+)%]%s*$') == curId) or (curId == nil and string.lower(string.gsub(l, '%s*%[%w+%]$', '')) == string.lower(cur))) then keep = l end
	end
	local key = table.concat(list, ',') .. '|' .. keep
	if (key == Agent.echoListKey) then return end
	Agent.echoListKey = key
	C4:UpdatePropertyList('Test Announcement Echo', table.concat(list, ','), keep)
end

function GetCommandParamList(commandName, paramName)
	if (paramName == 'Echo' and commandName == 'Play Captured Station') then
		local list = Agent.targetItems()
		table.remove(list, 1) -- one Echo or group, not All Echos
		return list
	elseif (paramName == 'Station') then
		return Agent.stationItems()
	elseif (paramName == 'Echo') then
		return Agent.targetItems()
	elseif (paramName == 'Announcement') then
		return Agent.announcements()
	end
	return {}
end

function OnPropertyChanged(strProperty)
	local value = Properties[strProperty]
	if (strProperty == 'Debug Mode') then
		SetDebug(value)
	elseif (strProperty == 'Alexa Sign-in Address') then
		if (value and value ~= '') then
			C4:UpdateProperty('Alexa Sign-in Address', '') -- single use
			AlexaCompleteSignIn(value)
		end
	elseif (strProperty == 'Alexa Refresh Token' or strProperty == 'Alexa Region') then
		if (strProperty == 'Alexa Refresh Token') then
			AgentSaveToken()
			if (AlexaRefreshToken()) then AgentKeep('AgentSignedOut', '') end
			AgentKeep('AgentSignedInAt', '')
			AgentKeep('AgentTokenUsedAt', '')
			AgentShowSince()
		end
		AgentReset()
	elseif (strProperty == 'Feedback Refresh') then
		AgentStartPoll()
	elseif (strProperty == 'Amazon Traffic') then
		AgentSetPaused(value == 'Paused')
	elseif (string.match(strProperty, '^Announcement %d+$') or strProperty == 'Use Announcement Volume (Echos Without a Driver)') then
		Agent.showAnnouncements()
	elseif (string.match(strProperty, '^Captured Station (%d+)$')) then
		Agent.capturedEdited(tonumber(string.match(strProperty, '(%d+)$')))
	elseif (string.match(strProperty, '^Captured Station %d+ Play Method$')) then
		Agent.methodEdited(tonumber(string.match(strProperty, '(%d+)')))
	elseif (string.match(strProperty, '^Captured Station %d+ Shuffle$')) then
		Agent.shuffleEdited(tonumber(string.match(strProperty, '(%d+)')))
	elseif (strProperty == 'My Likes and My Soundtrack') then
		Agent.showCaptured()
	end
end

-- Amazon Traffic: Paused stops every request to Amazon (reads, polls, moves,
-- commands from the Echo Devices), to test the Alexa app with this agent silent.
function AgentSetPaused(on)
	local was = AlexaHost.paused
	AlexaHost.paused = on and true or nil
	AgentKeep('AgentTrafficPaused', on and 'Paused' or 'On')
	if (on and not was) then
		Alexa.pausedSince, Alexa.pausedSkipped = os.date('%H:%M:%S'), 0
		Alexa.queue = {}
	elseif (was and not on) then
		Alexa.pausedSince = nil
		-- saved groups may have changed while paused: read them before any move
		if (Alexa.refreshDevices) then pcall(Alexa.refreshDevices, function() end) end
		AgentStartPoll()
		if (Agent.npCheck) then pcall(Agent.npCheck) end
	end
	if (Properties['Amazon Traffic'] ~= (on and 'Paused' or 'On')) then C4:UpdateProperty('Amazon Traffic', on and 'Paused' or 'On') end
	return on and 'Amazon traffic paused: nothing is sent to Amazon' or 'Amazon traffic on'
end

function OnDriverInit()
	C4:UpdateProperty('Debug Mode', 'Off')
	SetDebug('Off')
end

local function addonsSetup()
	pcall(function()
		HubReporter.Setup({
			name = 'Alexa Account Agent',
			version = DRIVER_VERSION,
			actions = {
				{ id = 'np_probe', label = 'Now Playing Probe', readonly = true,
					description = 'Reads what Amazon reports as playing on one Echo or what it offers to play (args {"label": "...", "endpoint": "player|sessions|sessions_dev|state|queue|history|recent|screen|collections|providers|section|targets", "section": "id or title words", "titles": true for one line per item, "max": n, "offset": n}); read only, identifiers masked',
					run = function(args, ctx) return AgentNowPlayingProbe(args, ctx) end },
				{ id = 'amazon_traffic', label = 'Pause or Resume Amazon Traffic', readonly = false,
					description = 'args {"state": "Paused"|"On"}: Paused sends nothing at all to Amazon (reads, polls, moves, commands) until set On again',
					run = function(args) return AgentSetPaused(type(args) == 'table' and tostring(args.state or ''):lower() == 'paused') end },
				{ id = 'move_music', label = 'Move Music to the Rooms Still On', readonly = false,
					description = 'Moves the playing music of linked rooms to the Echo or saved group of the rooms still on (changes playback); the answer shows in agent_report',
					run = function() return AgentMoveMusic() end },
				{ id = 'group_test', label = 'Speaker Group Timing Test', readonly = false,
					description = 'Creates a speaker group named "C4 - Test" from two linked Echos, times how soon Amazon offers it for the playing music, then deletes it (changes the Amazon account briefly); result in agent_report',
					run = function() return AgentGroupTest() end },
				{ id = 'purge_c4_groups', label = 'Purge C4 Groups', readonly = false,
					description = 'Deletes every speaker group the agent made ("C4 - ...") that is not playing, then the empty Alexa group C4; result in agent_report',
					run = function() C4Groups.purge(true) return 'purge started: see C4 groups in agent_report' end },
				{ id = 'screen_home_test', label = 'Screen Home Test (one request to one Echo)', readonly = false,
					run = function(args)
						args = args or {}
						local way = tostring(args.way or '')
						if (Agent.HOME_WAYS[way] == nil) then
							local names = {}
							for k in pairs(Agent.HOME_WAYS) do names[#names + 1] = k end
							table.sort(names)
							return 'way must be one of: ' .. table.concat(names, ' | ')
						end
						local want = string.lower(tostring(args.echo or ''))
						local dev
						for label, d in pairs(Agent.devs) do
							if (not d.group and want ~= '' and string.find(string.lower(label), want, 1, true)) then dev = d end
						end
						if (dev == nil) then return 'no Echo whose name contains "' .. tostring(args.echo) .. '"' end
						Agent.screenTest = os.date('%H:%M:%S') .. ' sent "' .. way .. '" to ' .. dev.label
						Agent.screenHome(dev, function(code) Agent.screenTest = Agent.screenTest .. ': HTTP ' .. tostring(code) end, way)
						return Agent.screenTest .. ' (answer in agent_report, Screen test)'
					end },
				{ id = 'agent_report', label = 'Alexa Agent Report', readonly = true,
					description = 'Sign-in state, Echo device count and linked drivers (no account details)',
					run = function() return AgentReport() end },
			},
			state = function()
				local n = 0
				for _ in pairs(Agent.consumers) do n = n + 1 end
				return { alexa = Properties['Alexa Status'], devices = #(Alexa.devices or {}), linked = n }
			end,
		})
	end)
	pcall(function()
		TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) dbg('updater: %s', tostring(m)) end })
	end)
end

function OnDriverLateInit()
	addonsSetup()
	Agent.captureRestartCheck()
	-- the pause and the sign-in as last set (not as a reload may have restored them)
	local keptPause = AgentKept('AgentTrafficPaused')
	if (keptPause == 'Paused') then AgentSetPaused(true)
	elseif (Properties['Amazon Traffic'] ~= 'On') then C4:UpdateProperty('Amazon Traffic', 'On') end
	local keptToken = AgentKept('AgentRefreshToken')
	if (type(keptToken) == 'string' and keptToken ~= (AlexaRefreshToken() or '')) then
		C4:UpdateProperty('Alexa Refresh Token', keptToken)
	elseif (keptToken == nil and AlexaRefreshToken()) then
		AgentSaveToken()
	end
	AgentShowSince()
	pcall(Agent.resumeRestore)
	Agent.showAnnouncements()
	Agent.showCaptured()
	if (Agent.purgeTimer) then Agent.purgeTimer:Cancel() end
	Agent.purgeTimer = C4:SetTimer(6 * 3600 * 1000, function() pcall(C4Groups.purge, false) end, true)
	-- saved Alexa groups change in the app: read them again every 10 minutes
	if (Agent.groupsTimer) then pcall(function() Agent.groupsTimer:Cancel() end) end
	Agent.groupsTimer = C4:SetTimer(10 * 60 * 1000, function()
		local playing = false
		for _, cl in pairs(Agent.clusters or {}) do if (LINK_STATES[cl.state]) then playing = true end end
		if (playing) then pcall(Alexa.refreshDevices) end
	end, true)
	updateCounts()
	AgentStartPoll()
	if (AlexaRefreshToken()) then
		AgentReset()
	else
		AlexaStatus('Not signed in - use the Alexa Sign-in tab')
		C4:UpdateProperty('Echo Devices', 'none')
		AgentRequestShare(false) -- an Echo Show with FireTV may already be signed in
	end
	findConsumers()
end

function OnDriverDestroyed()
	if (DebugTimer) then DebugTimer:Cancel() end
	if (Agent.pollTimer) then Agent.pollTimer:Cancel() Agent.pollTimer = nil end
	for id in pairs(Agent.consumers) do tell(id, 'ALEXA_DEVICES', { LIST = '', STATUS = 'Alexa Account Agent removed', SIGNED_IN = 'No', CONNECTED = 'No', AGENT_ID = '' }) end
end

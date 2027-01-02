-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
	Link from an Echo driver to the Alexa Account Agent, which holds the Amazon
	sign-in for the project. Shared by Echo Show with FireTV and Echo Device -
	Echo Device.

	Messages (C4:SendToDevice):
	  driver -> agent  ALEXA_HELLO   {DEVICE_ID, LABEL, ECHO_ID, HAS_SIGNIN}
	                   ALEXA_SEND    {DEVICE_ID, REQ, LABEL, KIND, VALUE, PREF}
	                   ALEXA_READ    {DEVICE_ID, REQ, LABEL}
	                   ALEXA_NP_READ {DEVICE_ID, REQ, LABEL}
	                   ALEXA_NP_COMMAND {DEVICE_ID, REQ, LABEL, CMD = Play|Pause|Next|Previous|Stop|ShuffleOn|ShuffleOff|RepeatOn|RepeatOff|ThumbsUp|ThumbsDown}
	                   ALEXA_BROWSE  {DEVICE_ID, REQ, LABEL, ID}  ('' = For You sections)
	                   ALEXA_PLAY_ITEM {DEVICE_ID, REQ, LABEL, ID}
	                   ALEXA_ROOM_OFF {DEVICE_ID}  (Echo Device linked to a speaker group: its room turned off)
	                   ALEXA_BYE     {DEVICE_ID}
	                   (ALEXA_HELLO from Echo Device adds NP, SRC, SPK, ROOM; ALEXA_SEND adds GROUP_VOL)
	  agent -> driver  ALEXA_DEVICES {LIST, IDS, STATUS, SIGNED_IN, CONNECTED, AGENT_ID}
	                   (IDS: each Echo's id, in LIST order. The driver keeps its Echo's id in
	                    PersistData.alexaEchoId and follows it when the Echo is renamed.)
	                   ALEXA_AGENT_HELLO (same fields; the agent started)
	                   ALEXA_RESULT  {REQ, CODE, RETRY_MS, METHOD} (browse adds ITEMS, COUNT)
	                   ALEXA_STATE   {LABEL, VOLUME, MUTED, DND, REQ}
	                   ALEXA_NP      {REQ, LABEL, CODE, RETRY_MS, STATE, TITLE, ARTIST, ALBUM, ART,
	                                  PROVIDER, LENGTH, POSITION, NEXT, PREVIOUS, PLAYPAUSE,
		                                  SHUFFLE, REPEAT, THUMBS_UP, THUMBS_DOWN (Amazon's ENABLED/SELECTED/...)}
	                                 (PUSH = Yes and no REQ: the agent's shared check, about every 8 s;
	                                  adds LINK_ROLE, LINK_SRC, LINK_LEADER, LINK_GROUP_DEVICE)
	                   ALEXA_PEERS   {LIST = "deviceId:source:speaker;..."} every Echo Device
	                   ALEXA_GROUP_STOP {}  every linked room is off: stop the music

	cfg for AlexaLink.setup:
	  label()            the Echo this driver controls (agent's label), or nil
	  helloExtra()       optional: extra fields for ALEXA_HELLO
	  onDevices(p)       the agent sent its device list / status
	  onState(entry, dnd) a reading pushed by the agent for this driver's Echo
	  onNp(p)            optional: now playing pushed by the agent (ALEXA_NP with PUSH = Yes)
	  groupVolume()      optional: true to move every Echo playing together (Volume Controls)
	  onPeers(list)      optional: ALEXA_PEERS, list of { id, src, spk }
	  onGroupStop()      optional: ALEXA_GROUP_STOP
	  log(msg)
]]

AlexaLink = AlexaLink or { reqs = {}, seq = 0 }

local L = AlexaLink
local AGENT_FILE = 'alexa_account_agent.c4z'
local REQUEST_TIMEOUT_MS = 30000
L.AGENT_FILE = AGENT_FILE

local function log(fmt, ...)
	if (L.cfg and L.cfg.log) then
		local ok, msg = pcall(string.format, fmt, ...)
		pcall(L.cfg.log, ok and msg or tostring(fmt))
	end
end

local function myId()
	local id
	pcall(function() id = C4:GetDeviceID() end)
	return id
end

-- The agent to use: the only (or first) one in the project.
function L.agentId()
	local agents = C4:GetDevicesByC4iName(AGENT_FILE) or {}
	local first
	for id in pairs(agents) do
		if (first == nil or id < first) then first = id end
	end
	return first, first and agents[first]
end

-- Read-only "Alexa Account Agent" property: which agent is linked, and its state.
function L.showAgent()
	local id, name = L.agentId()
	local text
	if (id == nil) then
		text = 'None - add the Alexa Account Agent to the project'
	else
		local state
		if (L.signedIn == nil) then state = 'waiting for it to answer'
		elseif (not L.signedIn) then state = 'not signed in'
		elseif (not L.connected) then state = 'connecting'
		else state = 'connected' end
		text = string.format('%s (%s)', tostring(name or 'Alexa Account Agent'), state)
	end
	if (text ~= L.shown) then
		L.shown = text
		pcall(function() C4:UpdateProperty('Alexa Account Agent', text) end)
	end
	return text
end

function L.toAgent(cmd, params)
	local id = L.agentId()
	if (id == nil) then return false end
	params = params or {}
	params.DEVICE_ID = myId()
	return pcall(function() C4:SendToDevice(id, cmd, params) end)
end

function L.hello()
	if (L.agentId() == nil) then L.signedIn = nil L.showAgent() return false end
	L.showAgent()
	local label = (L.cfg and L.cfg.label and L.cfg.label()) or ''
	-- the id of the Echo chosen by name (a new choice, or from before ids)
	if (L.idOfLabel and L.idOfLabel[label]) then
		PersistData = PersistData or {}
		PersistData.alexaEchoId = L.idOfLabel[label]
	end
	local p = { LABEL = label, ECHO_ID = (PersistData and PersistData.alexaEchoId) or '' }
	if (L.cfg and L.cfg.helloExtra) then
		for k, v in pairs(L.cfg.helloExtra() or {}) do p[k] = v end
	end
	return L.toAgent('ALEXA_HELLO', p)
end

-- The agent is there, signed in, and lists this driver's Echo.
function L.linked()
	local label = L.cfg and L.cfg.label and L.cfg.label()
	if (not L.signedIn or label == nil or L.agentId() == nil) then return false end
	return L.labels ~= nil and L.labels[label] == true
end

-- One request to the agent; done(params or nil) is always called once.
function L.request(cmd, params, done)
	if (L.agentId() == nil) then done(nil) return end
	L.seq = L.seq + 1
	local req = tostring(L.seq)
	local entry = { done = done }
	entry.timer = C4:SetTimer(REQUEST_TIMEOUT_MS, function()
		if (L.reqs[req] == entry) then
			L.reqs[req] = nil
			log('no answer from the Alexa Account Agent (%s)', cmd)
			pcall(done, nil)
		end
	end)
	L.reqs[req] = entry
	params.REQ = req
	if (not L.toAgent(cmd, params)) then
		L.reqs[req] = nil
		entry.timer:Cancel()
		done(nil)
	end
end

local function finish(req, p)
	local entry = req and L.reqs[req]
	if (entry == nil) then return false end
	L.reqs[req] = nil
	if (entry.timer) then entry.timer:Cancel() end
	local ok, err = pcall(entry.done, p)
	if (not ok) then log('request callback error: %s', tostring(err)) end
	return true
end

function L.parseState(p)
	local entry
	if (tonumber(p.VOLUME)) then entry = { volume = tonumber(p.VOLUME), muted = (p.MUTED == 'True') } end
	local dnd
	if (p.DND == 'True') then dnd = true elseif (p.DND == 'False') then dnd = false end
	return entry, dnd
end

-- Transport functions for echo_volume.lua (send, read, readDnd).
-- pref() gives the Volume Method; S is the volume state table.
function L.transport(pref, S)
	local T = {}
	function T.send(kind, value, done)
		if (not L.linked()) then done(nil) return end
		local v = (kind == 'level') and tostring(value) or (value and 'True' or 'False')
		local groupVol = (L.cfg.groupVolume and L.cfg.groupVolume()) and 'Yes' or 'No'
		L.request('ALEXA_SEND', { LABEL = L.cfg.label(), KIND = kind, VALUE = v, PREF = pref(), GROUP_VOL = groupVol }, function(p)
			if (p == nil) then done(nil) return end
			if (p.METHOD == 'routine' and pref() == 'Auto') then S.directRefused = true end
			done(tonumber(p.CODE), tonumber(p.RETRY_MS), (p.METHOD ~= '' and p.METHOD) or nil)
		end)
	end
	function T.read(done)
		if (not L.linked()) then done(nil) return end
		L.request('ALEXA_READ', { LABEL = L.cfg.label() }, function(p)
			if (p == nil) then done(nil) return end
			local entry = L.parseState(p)
			done(entry)
		end)
	end
	function T.readDnd(done)
		if (not L.linked()) then done(nil) return end
		L.request('ALEXA_READ', { LABEL = L.cfg.label() }, function(p)
			if (p == nil) then done(nil) return end
			local _, dnd = L.parseState(p)
			done(dnd)
		end)
	end
	function T.method()
		local p = pref()
		if (p == 'Routine') then return 'routine' end
		if (p == 'Direct') then return 'direct' end
		return S.directRefused and 'routine' or 'direct'
	end
	return T
end

-- Now playing (done(params or nil)) and transport (done(code, retryMs)).
function L.npRead(done)
	if (not L.linked()) then done(nil) return end
	L.request('ALEXA_NP_READ', { LABEL = L.cfg.label() }, done)
end

function L.npCommand(cmd, done, extra)
	if (not L.linked()) then done(nil) return end
	local params = { LABEL = L.cfg.label(), CMD = cmd }
	for k, v in pairs(extra or {}) do params[k] = v end
	L.request('ALEXA_NP_COMMAND', params, function(p)
		if (p == nil) then done(nil) return end
		done(tonumber(p.CODE), tonumber(p.RETRY_MS), { to = p.METHOD, wait = tonumber(p.WAIT_MS), amazon = tonumber(p.AMAZON_MS), home = tonumber(p.HOME) })
	end)
end

-- For You browsing: done(code, items) with items {id, kind, title, subtitle, image}.
function L.browse(id, done)
	if (not L.linked()) then done(nil, nil) return end
	L.request('ALEXA_BROWSE', { LABEL = L.cfg.label(), ID = id or '' }, function(p)
		if (p == nil) then done(nil, nil) return end
		local items = {}
		for line in string.gmatch(p.ITEMS or '', '[^\n]+') do
			local f = {}
			for v in string.gmatch(line .. '\t', '([^\t]*)\t') do f[#f + 1] = v end
			if (f[1] and f[1] ~= '') then
				items[#items + 1] = { id = f[1], kind = f[2], title = f[3] or '', subtitle = f[4] or '', image = f[5] or '' }
			end
		end
		done(tonumber(p.CODE), items)
	end)
end

-- Start a browsed item on this Echo. done(code)
function L.playItem(id, done)
	if (not L.linked()) then done(nil) return end
	L.request('ALEXA_PLAY_ITEM', { LABEL = L.cfg.label(), ID = id }, function(p)
		done(p and tonumber(p.CODE) or nil)
	end)
end

-- The Echo (or group) renamed in the Alexa app: follow it by id. Both Echo
-- drivers keep their choice in PersistData.alexaDevice (shown in Alexa Device).
function L.followRename(p)
	L.idOfLabel, L.labelOfId = {}, {}
	local ids = {}
	for id in string.gmatch((p.IDS or '') .. ',', '([^,]*),') do ids[#ids + 1] = id end
	if (p.IDS == nil or #ids ~= #L.labelList) then return end
	for i, l in ipairs(L.labelList) do
		if (ids[i] ~= '') then L.idOfLabel[l] = ids[i] L.labelOfId[ids[i]] = l end
	end
	PersistData = PersistData or {}
	local id, cur = PersistData.alexaEchoId, PersistData.alexaDevice
	local now = id and L.labelOfId[id]
	if (now and cur ~= now) then
		log('the linked Echo was renamed in the Alexa app: "%s" is now "%s"', tostring(cur), now)
		PersistData.alexaDevice = now
		L.renamed = true
		if (L.cfg and L.cfg.onRenamed) then pcall(L.cfg.onRenamed, now, cur) end
		L.hello()
	elseif (now == nil and cur and L.idOfLabel[cur]) then
		PersistData.alexaEchoId = L.idOfLabel[cur] -- first list since the update: note the id
	end
end

-- Messages from the agent. Returns true when handled.
function L.handle(cmd, p)
	if (cmd == 'ALEXA_DEVICES' or cmd == 'ALEXA_AGENT_HELLO') then
		if (cmd == 'ALEXA_AGENT_HELLO') then L.hello() end
		L.signedIn = (p.SIGNED_IN == 'Yes')
		L.connected = (p.CONNECTED == 'Yes')
		L.labels, L.labelList = {}, {}
		for l in string.gmatch(p.LIST or '', '[^,]+') do
			L.labels[l] = true
			L.labelList[#L.labelList + 1] = l
		end
		L.followRename(p)
		L.status = p.STATUS
		L.showAgent()
		if (L.cfg and L.cfg.onDevices) then
			local ok, err = pcall(L.cfg.onDevices, p)
			if (not ok) then log('device list error: %s', tostring(err)) end
		end
		return true
	end
	if (cmd == 'ALEXA_RESULT') then finish(p.REQ, p) return true end
	if (cmd == 'ALEXA_NP') then
		if (p.PUSH == 'Yes') then
			local label = L.cfg and L.cfg.label and L.cfg.label()
			if (label and p.LABEL == label and L.cfg.onNp) then
				local ok, err = pcall(L.cfg.onNp, p)
				if (not ok) then log('now playing push error: %s', tostring(err)) end
			end
			return true
		end
		finish(p.REQ, p)
		return true
	end
	if (cmd == 'ALEXA_PEERS') then
		local list = {}
		for id, src, spk in string.gmatch(p.LIST or '', '(%d+):(%d+):(%d+)') do
			list[#list + 1] = { id = tonumber(id), src = tonumber(src), spk = tonumber(spk) }
		end
		if (L.cfg and L.cfg.onPeers) then
			local ok, err = pcall(L.cfg.onPeers, list)
			if (not ok) then log('peers error: %s', tostring(err)) end
		end
		return true
	end
	if (cmd == 'ALEXA_ROOM_ON') then
		if (L.cfg and L.cfg.onRoomOn) then pcall(L.cfg.onRoomOn, p) end
		return true
	end
	if (cmd == 'ALEXA_GROUP_STOP') then
		if (L.cfg and L.cfg.onGroupStop) then pcall(L.cfg.onGroupStop) end
		return true
	end
	if (cmd == 'ALEXA_STATE') then
		if (finish(p.REQ, p)) then return true end
		local label = L.cfg and L.cfg.label and L.cfg.label()
		if (label == nil or p.LABEL ~= label) then return true end
		local entry, dnd = L.parseState(p)
		if (L.cfg and L.cfg.onState) then pcall(L.cfg.onState, entry, dnd) end
		return true
	end
	return false
end

function L.setup(cfg)
	L.cfg = cfg
end

function L.roomOff()
	return L.toAgent('ALEXA_ROOM_OFF', {})
end

-- The room picked another Echo Device's source: the agent may add this Echo to that music.
function L.roomJoin(src)
	return L.toAgent('ALEXA_ROOM_JOIN', { SRC = tostring(src) })
end

function L.bye()
	L.toAgent('ALEXA_BYE', {})
end

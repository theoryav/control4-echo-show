-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
	Echo volume, mute and Do Not Disturb model for THEORY Echo drivers.
	Shared by the Echo Show with FireTV driver and the Echo Device
	driver. It knows nothing about how requests reach Amazon: the host passes
	functions that do that.

	What Control4 shows is never tied to the speed of those requests:
	  shown   - the level Control4 displays. Presses, holds and the slider change
	            it straight away, so the slider never snaps back.
	  target  - the newest level still to be sent (older ones are skipped).
	  volume  - the last level Amazon reported or accepted.
	Do Not Disturb works the same way (dnd = shown state, dndTarget = to send).

	Sending: one change at a time with a short gap. On 429 the shown level is
	kept, Retry-After is honoured when Amazon sends it (otherwise 5 s, 15 s,
	30 s, 60 s), and the gap is widened for a few minutes.

	Feedback: readings (from a timer here, or pushed by an agent) are ignored
	while a change is waiting, being sent or settling, so a reading can never
	pull the level back under a press.

	Host functions (H):
	  send(kind, value, done(code, retryMs, method))  kind = 'level' | 'mute' | 'dnd'
	  read(done(entry or nil))                         entry = { volume = n, muted = bool }
	  readDnd(done(enabled or nil))                    optional
	  method() -> 'direct' | 'routine'
	  status(msg)        connection status text
	  dropSession()      a request got no reply at all
	  enabled()          cloud volume is in use
	  ready()            signed in / linked, so reads can be made
	  isOn()             the room is on (timer reads only run while on)
	  signingIn()        optional: skip timer reads while signing in
	  onLevel(level), onMute(muted), onDnd(on)   publish to Control4
	  stepSize(), refreshSeconds()
	  log(msg)
]]

EchoVolume = EchoVolume or {}

local GAP_DIRECT_MS   = 400    -- between two sends, direct method
local GAP_ROUTINE_MS  = 1200   -- between two sends, routine method
local GAP_SLOW_MS     = 3000   -- for a while after Amazon said 429
local SLOW_FOR_S      = 300
local BACKOFF_MS      = { 5000, 15000, 30000, 60000 }
local SETTLE_S        = 8      -- readings are ignored this long after a change
local HOLD_REPEAT_MS  = 350    -- hold: one step this often
local HOLD_MAX_STEPS  = 40     -- a stuck hold stops by itself

EchoVolume.SETTLE_S = SETTLE_S

function EchoVolume.clamp(v)
	return math.max(0, math.min(100, math.floor((tonumber(v) or 0) + 0.5)))
end
local clampLevel = EchoVolume.clamp

-- S: state table (kept by the host so it survives reloads of this file)
-- H: host functions (see above)
function EchoVolume.new(S, H)
	local V = { S = S, H = H }

	local function log(fmt, ...)
		if (H.log == nil) then return end
		local ok, msg = pcall(string.format, fmt, ...)
		pcall(H.log, ok and msg or tostring(fmt))
	end
	local function status(fmt, ...)
		local ok, msg = pcall(string.format, fmt, ...)
		pcall(H.status, ok and msg or tostring(fmt))
	end

	local function showVolume(level)
		level = clampLevel(level)
		if (S.shown == level) then return end
		S.shown = level
		pcall(H.onLevel, level)
	end

	local function setMuted(muted)
		muted = muted and true or false
		if (S.muted == muted) then return end
		S.muted = muted
		pcall(H.onMute, muted)
	end

	local function setDndShown(on)
		on = on and true or false
		if (S.dnd == on) then return end
		S.dnd = on
		if (H.onDnd) then pcall(H.onDnd, on) end
	end

	function V.busy()
		return S.setting or S.target ~= nil or S.targetMute ~= nil or S.holdTimer ~= nil
			or (S.lastChange and os.time() - S.lastChange < SETTLE_S)
	end
	local volumeBusy = V.busy

	local function dndBusy()
		return S.dndTarget ~= nil or S.dndSending
			or (S.lastDndChange and os.time() - S.lastDndChange < SETTLE_S)
	end

	-- A reading of the Echo's real volume. With force = false it is ignored if
	-- a change started meanwhile (startedAt = changeSeq when the read began).
	function V.applyReading(entry, force, startedAt)
		if (entry == nil or tonumber(entry.volume) == nil) then return end
		local level = clampLevel(entry.volume)
		local stale = (not force) and (((startedAt ~= nil) and (S.changeSeq or 0) ~= startedAt) or volumeBusy())
		if (stale) then
			log('volume reading %d ignored (a change is in progress)', level)
			return
		end
		S.volume = level
		showVolume(level)
		if (entry.muted == true) then setMuted(true)
		elseif (H.method() == 'direct' or level > 0) then setMuted(false) end
	end

	function V.applyDnd(on, force, startedAt)
		if (on == nil) then return end
		local stale = (not force) and (((startedAt ~= nil) and (S.dndSeq or 0) ~= startedAt) or dndBusy())
		if (stale) then log('Do Not Disturb reading ignored (a change is in progress)') return end
		S.dndEcho = on and true or false
		setDndShown(on)
	end

	-- Read the Echo's real volume now. callback(level or nil)
	function V.read(callback, force)
		local startedAt = S.changeSeq or 0
		H.read(function(entry)
			if (entry) then V.applyReading(entry, force, startedAt) end
			if (callback) then callback(entry and S.shown or nil) end
		end)
	end

	function V.readDnd(callback, force)
		if (H.readDnd == nil) then if (callback) then callback(nil) end return end
		local startedAt = S.dndSeq or 0
		H.readDnd(function(on)
			if (on ~= nil) then V.applyDnd(on, force, startedAt) end
			if (callback) then callback(on) end
		end)
	end

	local run

	local function pause(ms)
		S.cooling = true
		if (S.coolTimer) then S.coolTimer:Cancel() end
		S.coolTimer = C4:SetTimer(ms, function()
			S.coolTimer = nil
			S.cooling = false
			run()
		end)
	end

	local function sendGap(method)
		if (S.slowUntil and os.time() < S.slowUntil) then return GAP_SLOW_MS end
		return (method == 'routine') and GAP_ROUTINE_MS or GAP_DIRECT_MS
	end

	-- Put an unsent change back so the newest one still goes out later.
	local function requeue(kind, value, onDone)
		local tk, dk = 'target', 'targetDone'
		if (kind == 'mute') then tk, dk = 'targetMute', 'targetMuteDone'
		elseif (kind == 'dnd') then tk, dk = 'dndTarget', 'dndTargetDone' end
		if (S[tk] == nil) then S[tk], S[dk] = value, onDone
		elseif (onDone) then pcall(onDone, false) end
	end

	run = function()
		if (S.setting or S.cooling) then return end
		local kind, value, onDone
		if (S.dndTarget ~= nil) then
			kind, value, onDone = 'dnd', S.dndTarget, S.dndTargetDone
			S.dndTarget, S.dndTargetDone = nil, nil
			if (value == S.dndEcho and not onDone) then return run() end -- already there
		elseif (S.targetMute ~= nil) then
			kind, value, onDone = 'mute', S.targetMute, S.targetMuteDone
			S.targetMute, S.targetMuteDone = nil, nil
		elseif (S.target ~= nil) then
			kind, value, onDone = 'level', S.target, S.targetDone
			S.target, S.targetDone = nil, nil
			if (value == S.volume and not onDone) then return run() end -- already there
		else
			return
		end
		S.setting = true
		if (kind == 'dnd') then S.dndSending = true end
		H.send(kind, value, function(code, retryMs, method)
			S.setting = false
			S.dndSending = false
			if (kind == 'dnd') then S.lastDndChange = os.time() else S.lastChange = os.time() end
			if (code and code >= 200 and code < 300) then
				S.backoff = 0
				if (kind == 'level') then S.volume = value end
				if (kind == 'dnd') then S.dndEcho = value end
				status('Connected')
				if (onDone) then pcall(onDone, true) end
				if (method == 'routine' and kind == 'mute') then run() return end -- nothing was sent
				pause(sendGap(method))
			elseif (code == 429) then
				-- Throttled: keep the shown state; send the newest later.
				S.backoff = math.min((S.backoff or 0) + 1, #BACKOFF_MS)
				S.slowUntil = os.time() + SLOW_FOR_S
				local wait = retryMs or BACKOFF_MS[S.backoff]
				requeue(kind, value, onDone)
				status('Amazon is limiting requests - retrying in %d s', math.ceil(wait / 1000))
				pause(wait)
			else
				-- Other failure: show the Echo's real state again. No reply at all
				-- may mean a dead session, so that case signs in afresh.
				if (code == nil) then pcall(H.dropSession) end
				local what = (kind == 'dnd') and 'Do Not Disturb change' or 'Volume change'
				if (code == nil) then
					status('%s failed (no reply from Amazon)', what)
				else
					status('%s failed (HTTP %s)', what, tostring(code))
				end
				if (onDone) then pcall(onDone, false) end
				if (kind == 'dnd') then
					S.lastDndChange = nil
					if (S.dndTarget == nil) then V.readDnd(nil, true) end
				else
					S.lastChange = nil
					if (S.target == nil and S.targetMute == nil) then V.read(nil, true) end
				end
				pause(sendGap(method))
			end
		end)
	end

	local function noteChange()
		S.changeSeq = (S.changeSeq or 0) + 1
		S.lastChange = os.time()
	end

	-- Ask for a level: shown at once, sent as soon as pacing allows.
	function V.setVolume(level, onDone)
		level = clampLevel(level)
		noteChange()
		if (S.targetDone) then pcall(S.targetDone, false) end
		S.target, S.targetDone = level, onDone
		showVolume(level)
		run()
	end

	-- Ask for mute on/off (direct method only): shown at once, sent first.
	local function requestMute(on, onDone)
		noteChange()
		if (S.targetMuteDone) then pcall(S.targetMuteDone, false) end
		S.targetMute, S.targetMuteDone = on, onDone
		setMuted(on)
		run()
	end

	-- The level a step starts from: whatever Control4 is showing.
	local function withBase(apply)
		local base = S.shown or S.volume
		if (base) then apply(base) else V.read(function(v) if (v) then apply(v) end end, true) end
	end

	local function stepOnce(direction)
		withBase(function(current)
			local size = tonumber(H.stepSize()) or 5
			if (S.muted) then
				if (H.method() == 'direct') then
					-- Up or down while muted unmutes, like the Echo's own buttons.
					requestMute(false, function(ok) if (not ok and S.targetMute == nil) then setMuted(true) end end)
				else
					-- Routine mute is volume 0: continue from the level before mute.
					if (S.unmuteLevel) then current = S.unmuteLevel end
					setMuted(false)
				end
			end
			V.setVolume(current + direction * size)
		end)
	end

	-- One press. Taps that come quicker than the network simply add up,
	-- because every step starts from the shown level.
	function V.step(direction)
		stepOnce(direction)
	end

	function V.holdStart(direction)
		V.holdStop()
		S.holdDir = direction
		S.holdSteps = 0
		stepOnce(direction)
		S.holdTimer = C4:SetTimer(HOLD_REPEAT_MS, function()
			S.holdSteps = (S.holdSteps or 0) + 1
			local edge = (direction > 0 and (S.shown or 0) >= 100) or (direction < 0 and (S.shown or 0) <= 0)
			if (S.holdSteps >= HOLD_MAX_STEPS or edge) then V.holdStop() return end
			stepOnce(direction)
		end, true)
	end

	function V.holdStop()
		if (S.holdTimer) then S.holdTimer:Cancel() S.holdTimer = nil end
		S.holdDir = nil
	end

	function V.setMute(on)
		on = on and true or false
		if (H.method() == 'direct') then
			if (S.muted == on and S.targetMute == nil) then return end
			requestMute(on, function(ok)
				if (not ok and S.targetMute == nil) then setMuted(not on) end
			end)
			return
		end
		-- Routine method: mute = volume 0, unmute restores the level before mute.
		withBase(function(current)
			if (on) then
				if (S.muted) then return end
				if (current > 0) then S.unmuteLevel = current end
				setMuted(true)
				V.setVolume(0, function(ok) if (not ok and S.target == nil) then setMuted(false) end end)
			else
				if (not S.muted and current > 0) then return end
				local restore = S.unmuteLevel
				if (restore == nil or restore < 1) then restore = 20 end
				setMuted(false)
				V.setVolume(restore, function(ok) if (not ok and S.target == nil) then setMuted(true) end end)
			end
		end)
	end

	function V.muteToggle()
		V.setMute(not S.muted)
	end

	-- Do Not Disturb on/off: shown at once, sent before volume changes.
	function V.setDnd(on)
		on = on and true or false
		S.dndSeq = (S.dndSeq or 0) + 1
		S.lastDndChange = os.time()
		if (S.dndTargetDone) then pcall(S.dndTargetDone, false) end
		local before = S.dnd
		S.dndTarget, S.dndTargetDone = on, function(ok)
			if (not ok and S.dndTarget == nil) then setDndShown(before) end
		end
		setDndShown(on)
		run()
	end

	function V.dndToggle()
		V.setDnd(not S.dnd)
	end

	----------------------------------------------------------------------------
	-- Feedback timer (used when the host reads for itself)
	----------------------------------------------------------------------------

	function V.stopRefresh()
		if (S.refreshTimer) then S.refreshTimer:Cancel() S.refreshTimer = nil end
	end

	function V.startRefresh()
		V.stopRefresh()
		local s = H.refreshSeconds()
		if (s == nil or not H.enabled() or not H.ready()) then return end
		if (not H.isOn()) then return end -- read again when the room turns on
		S.refreshTimer = C4:SetTimer(s * 1000, function()
			if (S.cooling or (H.signingIn and H.signingIn())) then return end
			if (not volumeBusy()) then V.read() end
			if (H.readDnd and not dndBusy()) then V.readDnd() end
		end, true)
	end

	function V.onPower(on)
		if (not H.enabled()) then return end
		if (on) then
			V.startRefresh()
			if (not volumeBusy()) then V.read() end -- pick up changes made while off
			if (H.readDnd and not dndBusy()) then V.readDnd() end
		else
			V.stopRefresh()
		end
	end

	-- Forget everything in flight (sign-in, device or method changed).
	function V.reset()
		V.holdStop()
		V.stopRefresh()
		S.setting = false
		S.dndSending = false
		S.target, S.targetDone = nil, nil
		S.targetMute, S.targetMuteDone = nil, nil
		S.dndTarget, S.dndTargetDone = nil, nil
		S.cooling = false
		S.backoff = 0
		S.lastChange = nil
		S.lastDndChange = nil
		if (S.coolTimer) then S.coolTimer:Cancel() S.coolTimer = nil end
		S.volume = nil
		S.shown = nil
		S.dndEcho = nil
	end

	-- Proxy volume commands. Returns true when handled.
	-- report(level) answers GET_VOLUME_LEVEL.
	function V.handle(cmd, params, report)
		params = params or {}
		if (cmd == 'PULSE_VOL_UP' or cmd == 'VOLUME_UP') then V.step(1) return true end
		if (cmd == 'PULSE_VOL_DOWN' or cmd == 'VOLUME_DOWN') then V.step(-1) return true end
		if (cmd == 'START_VOL_UP') then V.holdStart(1) return true end
		if (cmd == 'START_VOL_DOWN') then V.holdStart(-1) return true end
		if (cmd == 'STOP_VOL_UP' or cmd == 'STOP_VOL_DOWN') then V.holdStop() return true end
		if (cmd == 'MUTE_TOGGLE') then V.muteToggle() return true end
		if (cmd == 'MUTE_ON') then V.setMute(true) return true end
		if (cmd == 'MUTE_OFF') then V.setMute(false) return true end
		if (cmd == 'SET_VOLUME_LEVEL') then V.setVolume(tonumber(params.LEVEL) or 0) return true end
		if (cmd == 'GET_VOLUME_LEVEL') then
			-- Answer with what is shown; only ask Amazon when nothing is known yet.
			if (S.shown) then
				if (report) then pcall(report, S.shown) end
			else
				V.read(nil, true)
			end
			return true
		end
		return false
	end

	return V
end

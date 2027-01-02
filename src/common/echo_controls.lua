-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
	Keypad buttons, variables, events and programming commands for Do Not
	Disturb, mute and volume. Shared by the THEORY Echo drivers.

	Keypad button links (connect a keypad button, LED behaviour "Follow Connection"):
	  300 Do Not Disturb   press toggles, LED on while Do Not Disturb is on
	  301 Mute             press toggles, LED on while muted
	  302 Volume Up        press steps, hold ramps
	  303 Volume Down      press steps, hold ramps

	Variables: DO_NOT_DISTURB (bool), MUTED (bool), VOLUME (number)
	Events:    10 Do Not Disturb On, 11 Do Not Disturb Off
]]

EchoControls = EchoControls or {}

local LINK_DND, LINK_MUTE, LINK_UP, LINK_DOWN = 300, 301, 302, 303
local EVENT_DND_ON, EVENT_DND_OFF = 10, 11

EchoControls.LINK_DND = LINK_DND

local C = EchoControls

local function log(fmt, ...)
	if (C.cfg and C.cfg.log) then
		local ok, msg = pcall(string.format, fmt, ...)
		pcall(C.cfg.log, ok and msg or tostring(fmt))
	end
end

-- "r,g,b" from a COLOR_SELECTOR property -> "rrggbb"
local function hexColor(value, fallback)
	local r, g, b = string.match(tostring(value or ''), '(%d+)%s*,%s*(%d+)%s*,%s*(%d+)')
	if (r == nil) then return fallback end
	return string.format('%02x%02x%02x', math.min(255, tonumber(r)), math.min(255, tonumber(g)), math.min(255, tonumber(b)))
end

local function sendColors(binding)
	local on = hexColor(Properties['Keypad LED On Color'], 'ff0000')
	local off = hexColor(Properties['Keypad LED Off Color'], '000000')
	pcall(function()
		C4:SendToProxy(binding, 'BUTTON_COLORS', { ON_COLOR = { COLOR_STR = on }, OFF_COLOR = { COLOR_STR = off } }, 'NOTIFY')
	end)
end

local function sendLed(binding, lit)
	pcall(function() C4:SendToProxy(binding, 'MATCH_LED_STATE', { STATE = lit and '1' or '0' }) end)
end

C.sendColors, C.sendLed = sendColors, sendLed

function C.refreshLeds()
	local S = C.cfg and C.cfg.state or {}
	for _, b in ipairs({ LINK_DND, LINK_MUTE }) do sendColors(b) end
	sendLed(LINK_DND, S.dnd == true)
	sendLed(LINK_MUTE, S.muted == true)
end

local varsAdded = false
local function addVars()
	if (varsAdded) then return end
	varsAdded = true
	pcall(function() C4:AddVariable('DO_NOT_DISTURB', '0', 'BOOL') end)
	pcall(function() C4:AddVariable('MUTED', '0', 'BOOL') end)
	pcall(function() C4:AddVariable('VOLUME', '0', 'NUMBER') end)
end

-- cfg = { state = S, volume = V (EchoVolume object), canDnd = fn, canVolume = fn, log = fn }
function C.setup(cfg)
	C.cfg = cfg
	addVars()
	C4:UpdateProperty('Do Not Disturb', 'Unknown')
	C.refreshLeds()
end

function C.onDnd(on)
	C4:UpdateProperty('Do Not Disturb', on and 'On' or 'Off')
	pcall(function() C4:SetVariable('DO_NOT_DISTURB', on and '1' or '0') end)
	pcall(function() C4:FireEvent(on and 'Do Not Disturb On' or 'Do Not Disturb Off') end)
	sendLed(LINK_DND, on)
end

function C.onMute(muted)
	pcall(function() C4:SetVariable('MUTED', muted and '1' or '0') end)
	sendLed(LINK_MUTE, muted)
end

function C.onLevel(level)
	pcall(function() C4:SetVariable('VOLUME', tostring(level)) end)
end

local function setDnd(mode)
	local V = C.cfg and C.cfg.volume
	if (V == nil) then return end
	if (C.cfg.canDnd and not C.cfg.canDnd()) then log('Do Not Disturb needs an Alexa sign-in') return end
	if (mode == 'Toggle') then V.dndToggle() else V.setDnd(mode == 'On') end
end

local function volumeAllowed()
	if (C.cfg.canVolume and not C.cfg.canVolume()) then log('volume needs Alexa cloud volume') return false end
	return true
end

local pressed = {}

-- Keypad button links. Returns true when the binding is one of ours.
function C.received(idBinding, cmd, params)
	if (idBinding ~= LINK_DND and idBinding ~= LINK_MUTE and idBinding ~= LINK_UP and idBinding ~= LINK_DOWN) then
		return false
	end
	local V = C.cfg and C.cfg.volume
	if (cmd == 'REQUEST_BUTTON_COLORS') then
		sendColors(idBinding)
		C.refreshLeds()
		return true
	end
	if (V == nil) then return true end
	if (cmd == 'DO_PUSH') then
		pressed[idBinding] = true
		if (idBinding == LINK_DND) then setDnd('Toggle')
		elseif (idBinding == LINK_MUTE) then if (volumeAllowed()) then V.muteToggle() end
		elseif (idBinding == LINK_UP) then if (volumeAllowed()) then V.holdStart(1) end
		elseif (idBinding == LINK_DOWN) then if (volumeAllowed()) then V.holdStart(-1) end end
	elseif (cmd == 'DO_RELEASE' or cmd == 'DO_CLICK') then
		local wasPressed = pressed[idBinding]
		pressed[idBinding] = nil
		if (idBinding == LINK_UP or idBinding == LINK_DOWN) then
			if (wasPressed) then V.holdStop()
			elseif (volumeAllowed()) then V.step(idBinding == LINK_UP and 1 or -1) end
		elseif (not wasPressed) then
			-- a release without a press: act on it once
			if (idBinding == LINK_DND) then setDnd('Toggle')
			elseif (volumeAllowed()) then V.muteToggle() end
		end
	end
	return true
end

-- Programming commands. Returns true when handled.
function C.execute(cmd, params)
	params = params or {}
	local V = C.cfg and C.cfg.volume
	if (V == nil) then return false end
	if (cmd == 'Do Not Disturb') then setDnd(params.State or 'Toggle') return true end
	if (cmd == 'DND_ON') then setDnd('On') return true end
	if (cmd == 'DND_OFF') then setDnd('Off') return true end
	if (cmd == 'DND_TOGGLE') then setDnd('Toggle') return true end
	if (cmd == 'Mute') then
		if (not volumeAllowed()) then return true end
		local s = params.State or 'Toggle'
		if (s == 'Toggle') then V.muteToggle() else V.setMute(s == 'On') end
		return true
	end
	if (cmd == 'Volume Up') then if (volumeAllowed()) then V.step(1) end return true end
	if (cmd == 'Volume Down') then if (volumeAllowed()) then V.step(-1) end return true end
	return false
end

function C.onBindingChanged(idBinding, bound)
	if (bound and (idBinding == LINK_DND or idBinding == LINK_MUTE)) then
		sendColors(idBinding)
		C.refreshLeds()
	end
end

function C.onPropertyChanged(name)
	if (name == 'Keypad LED On Color' or name == 'Keypad LED Off Color') then
		C.refreshLeds()
		if (EchoPlayback and EchoPlayback.keypadLeds) then pcall(EchoPlayback.keypadLeds, true) end
		return true
	end
	return false
end

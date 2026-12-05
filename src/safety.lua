---------------------------------------------------------------- Safety loop

local function readSensor()
  local ok, heat, limit, blueprint = try(readReactor)
  if ok then
    state.heat, state.limit, state.blueprint = heat, limit, blueprint
    state.sensorFault, state.badReads = nil, 0
    if heat >= limit * CONFIG.tripAt then
      trip(("Overheating: %d / %d Q"):format(heat, limit), "fault")
    end
  else
    state.sensorFault, state.badReads = tostring(heat), state.badReads + 1
    if state.badReads >= MAX_BAD_READS then trip("Sensor lost: " .. state.sensorFault, "fault") end
  end
end

-- Buttons other than STOP wait here, so a check never sees them change halfway through.
local commands = {}
local COMMANDS = {
  start = function() state.restartRequested = state.mode == "TRIPPED" end,
  reset = function() state.resetRequested = state.mode == "TRIPPED" end,
  auto = function()
    state.autoEnabled = not state.autoEnabled
    saveSettings()
  end,
  demand = function()
    state.demandMode = not state.demandMode
    saveSettings()
  end,
}

local function applyCommands()
  while #commands > 0 do COMMANDS[table.remove(commands, 1)]() end
end

local function check()
  applyCommands()
  readSensor()
  if state.mode ~= "TRIPPED" then
    local ready, fault = try(requireShutdownPath)
    -- S may have been pressed while the network calls were running.
    if state.mode ~= "TRIPPED" then
      fault = state.sensorFault or (not ready and tostring(fault)) or nil
      setMode(fault and "WAITING" or "ARMED", fault)
    end
  end
  if state.mode == "TRIPPED" then
    ejectFuel()
    tryRestart()
  end
end

local function safetyLoop()
  while true do
    local ok, err = try(check)
    if not ok then trip("Program error: " .. tostring(err), "manual") end
    sleep(CONFIG.interval)
  end
end


---------------------------------------------------------------- Restart

local function isCool()
  return not state.sensorFault and state.heat and state.heat < state.limit * CONFIG.tripAt
end

local function chestFuel()
  local wanted, found = {}, 0
  for _, origin in pairs(latch.origins) do wanted[origin.name] = true end
  for _, item in pairs(peripheral.call(requireDumpChest(), "list")) do
    if wanted[item.name] then found = found + item.count end
  end
  return found
end

-- Raises the reason the reactor must not be refuelled yet.
local function requireRestartConditions()
  if state.sensorFault then error(state.sensorFault, 0) end
  if not isCool() then error("Still too hot", 0) end
  if not state.blueprint then error("No blueprint in the controller", 0) end
  if next(latch.origins) == nil then error("No removed fuel on record (press RESET)", 0) end
  if chestFuel() == 0 then error("Dump chest has no reactor fuel", 0) end
  local supply = readSupply()
  local coolant = coolantLevel(supply.coolant)
  if coolant == "low" or coolant == "ok" then error("Waiting for coolant", 0) end
  if coolant == "unknown" and latchKind().auto == "guarded" and not state.restartRequested then
    -- A person must check the coolant before restarting after a fault.
    error("Coolant not monitored - press START", 0)
  end
  -- Margin, so burning one rod does not shut it down again.
  local graphite = math.min(64, math.ceil(state.blueprint.countCooledRod * 1.5))
  if supply.graphite < graphite then
    error(("Waiting for graphite: %d / %d"):format(supply.graphite, graphite), 0)
  end
end

-- Puts each input's fuel back where it came from. Returns rods moved.
local function refuel()
  local total = 0
  for input, origin in pairs(latch.origins) do
    local left = origin.count
    for slot, item in pairs(peripheral.call(CONFIG.dumpChest, "list")) do
      if item.name == origin.name and left > 0 then
        local moved = peripheral.call(CONFIG.dumpChest, "pushItems", input, slot, left)
        left, total = left - moved, total + moved
      end
    end
  end
  return total
end

local function clearLatch(what)
  fs.delete(LATCH)
  event(what)
  setMode("WAITING", "Checking") -- the next check arms it
end

local function recentRestarts()
  local time, recent = now(), {}
  for _, t in ipairs(restarts) do
    if time - t < CONFIG.restartWindow then recent[#recent + 1] = t end
  end
  restarts = recent
  return #recent
end

local function saveSettings()
  settings.set("reactor.restarts", restarts)
  settings.set("reactor.autoRestart", state.autoEnabled)
  settings.set("reactor.demandMode", state.demandMode)
  settings.set("reactor.inputTypes", inputTypes)
  settings.save()
end

-- Why this shutdown must not restart by itself; or nil, and why it may.
local function autoBlocked()
  local auto = latchKind().auto
  if auto == "demand" then return demandBlocked() end
  if not auto then return "Fuel removed - press START" end
  if not state.autoEnabled then return "Auto restart is off - press START" end
  if recentRestarts() >= CONFIG.maxRestarts then return "Too many restarts - press START" end
end

local function tryRestart()
  if not state.fuelCleared then return end
  if state.resetRequested then
    state.resetRequested = false
    if isCool() then clearLatch("Reset by hand") else state.note = "Cannot reset: hot or no sensor" end
    return
  end

  local manual, blocked, why = state.restartRequested, nil, nil
  if not manual then blocked, why = autoBlocked() end
  if blocked then
    state.goodSince, state.note = nil, blocked
    return
  end
  local guarded = not manual and latchKind().auto == "guarded"
  local ready, fault = try(requireRestartConditions)
  if not ready then
    state.goodSince, state.note = nil, tostring(fault)
    return
  end
  state.goodSince = state.goodSince or os.clock()
  local wait = CONFIG.restartDelay - (os.clock() - state.goodSince)
  if guarded and wait > 0 then
    state.note = ("Restarting in %ds"):format(math.ceil(wait))
    return
  end
  -- STOP may have been pressed during the network calls above; other buttons wait for the next check.
  local function stillWanted() return state.restartRequested or latch.kind ~= "manual" end
  if not stillWanted() then return end

  state.note = "Refuelling"
  if guarded then -- count first, so a crash still counts
    restarts[#restarts + 1] = now()
    saveSettings()
  end
  local ok, moved = try(refuel)
  -- The latch is still set: unless it is cleared here, the next check ejects again.
  if not ok or moved == 0 then
    trip("Refuel failed: " .. (ok and "inputs full" or tostring(moved)), "manual")
  elseif stillWanted() then
    local how = manual and "by hand" or why or "automatically"
    clearLatch(("Restarted %s, %d rods returned"):format(how, moved))
  end
end


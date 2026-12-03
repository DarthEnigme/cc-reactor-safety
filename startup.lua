-- Create: Nuclear safety controller (CC: Tweaked + Advanced Peripherals)
-- Watches the Reactor Controller through a Block Reader. If it gets too hot,
-- every rod except graphite is moved from the Rod Inputs to a dump chest.
-- When coolant and graphite are available again, the fuel is put back.
--
-- Required once:  set reactor.dumpChest minecraft:chest_0
-- Automatic restart needs a wired modem on the Fluid Input(s).
-- Optional: Stressometer on the network (measured SU), monitors, speaker.

local CONFIG = {
  tripAt       = 0.90,   -- fraction of the danger limit (meltdown starts above 1.00)
  interval     = 0.25,   -- seconds between safety checks
  dumpChest    = settings.get("reactor.dumpChest"),
  permitSide   = "back", -- ON only while ARMED
  alarmSide    = "top",  -- ON while TRIPPED
  restartDelay = 15,     -- seconds conditions must stay good before refuelling
  maxRestarts  = 3,      -- automatic restarts allowed per restartWindow...
  restartWindow = 600,   -- ...seconds; after that, a person must press R
  -- Must match [ReactorHeat] in config/createnuclear-server.toml
  danger       = { [5] = 256, [7] = 1024, [9] = 4096 },
  graphite     = "createnuclear:graphite_rod",
  -- Minimum mB before restarting: twice what the mod needs to count as cooled
  coolants     = { ["minecraft:water"] = 2000, ["createnuclear:nitrogen"] = 200 },
  -- Reactor Output: 1 RPM per 32 Q, 64000 SU per RPM
  heatPerRpm   = 32,
  suPerRpm     = 64000,
}

local LATCH = ".reactor_tripped"
local CONTROLLER = "createnuclear:reactor_controller"
local MAX_BAD_READS = 3

-- mode: WAITING (cannot protect yet), ARMED, or TRIPPED (latched)
local state = {
  mode = "WAITING", reason = "Starting", badReads = 0, note = "",
  autoEnabled = settings.get("reactor.autoRestart", true),
  fuelCleared = false, restartRequested = false, resetRequested = false,
}
-- Saved to disk while tripped, so a reboot cannot lose it.
local latch = { reason = "", auto = false, origins = {} }
local restarts = settings.get("reactor.restarts", {})
local telemetry, history = {}, {}

-- pcall that still lets Ctrl+T stop the program.
local function try(fn, ...)
  local result = table.pack(pcall(fn, ...))
  if not result[1] and result[2] == "Terminated" then error("Terminated", 0) end
  return table.unpack(result, 1, result.n)
end

---------------------------------------------------------------- State

local function setMode(mode, reason)
  state.mode, state.reason = mode, reason
  redstone.setOutput(CONFIG.permitSide, mode == "ARMED")
  redstone.setOutput(CONFIG.alarmSide, mode == "TRIPPED")
end

local function saveLatch()
  try(function()
    local f = fs.open(LATCH, "w")
    f.write(textutils.serialize(latch))
    f.close()
  end)
end

local function enterTripped()
  state.fuelCleared, state.note, state.goodSince = false, "Removing fuel", nil
  state.restartRequested, state.resetRequested = false, false
  setMode("TRIPPED", latch.reason) -- cuts the feed before ejecting
end

-- auto: whether this kind of shutdown may restart by itself.
local function trip(reason, auto)
  if state.mode == "TRIPPED" then
    if auto then return end
    -- A manual stop overrides a pending restart.
    latch.reason, latch.auto, state.reason = reason, false, reason
    state.restartRequested, state.resetRequested = false, false
  else
    latch = { reason = reason, auto = auto, origins = {} }
    enterTripped()
  end
  saveLatch()
end

local function loadLatch()
  if not fs.exists(LATCH) then return end
  local f = fs.open(LATCH, "r")
  local text = f.readAll()
  f.close()
  local saved = textutils.unserialize(text)
  -- Anything unreadable (or from an older version) needs a person to restart it.
  latch = type(saved) == "table" and type(saved.origins) == "table" and saved
    or { reason = text, auto = false, origins = {} }
  enterTripped()
end

---------------------------------------------------------------- Reading

-- Returns heat, limit, blueprint rod counts. Raises a readable message on a fault.
local function readReactor()
  local reader = peripheral.find("block_reader")
  if not reader then error("No Block Reader connected", 0) end
  local block = reader.getBlockName()
  if block ~= CONTROLLER then
    error("Block Reader sees " .. (block or "air") .. ", not the controller", 0)
  end
  local data = reader.getBlockData()
  if not data then error("Controller data unreadable", 0) end
  local limit = CONFIG.danger[data.reactorSize]
  if not limit then error("Reactor not assembled", 0) end

  local blueprint = data.items
  if not (blueprint and blueprint.id) then return 0, limit, nil end -- cannot run
  local components = blueprint.components or {}
  local heat = components["createnuclear:heat"]
  if type(heat) ~= "number" then error("Controller reports no heat value", 0) end
  return heat, limit, components["createnuclear:reactor_blue_print_data"]
end

local function networked(kind)
  local names = {}
  for _, name in ipairs(peripheral.getNames()) do
    if name:find("createnuclear:", 1, true) and peripheral.hasType(name, kind) then
      names[#names + 1] = name
    end
  end
  return names
end

local function rodInputs() return networked("inventory") end

-- What is in the reactor's inputs right now.
local function readSupply()
  local supply = { fuel = 0, graphite = 0 }
  for _, input in ipairs(rodInputs()) do
    for _, item in pairs(peripheral.call(input, "list")) do
      local key = item.name == CONFIG.graphite and "graphite" or "fuel"
      supply[key] = supply[key] + item.count
    end
  end
  for _, input in ipairs(networked("fluid_storage")) do
    supply.coolant = supply.coolant or 0
    for _, tank in pairs(peripheral.call(input, "tanks")) do
      if CONFIG.coolants[tank.name] then
        supply.coolant, supply.coolantName = supply.coolant + tank.amount, tank.name
      end
    end
  end
  return supply
end

local function requireDumpChest()
  local chest = CONFIG.dumpChest
  if not chest then error("Run: set reactor.dumpChest <name>", 0) end
  -- Side names such as "left" cannot exchange items over the cable network.
  if not chest:find(":", 1, true) or not peripheral.isPresent(chest)
    or not peripheral.hasType(chest, "inventory") then
    error("Dump chest not on network: " .. chest, 0)
  end
  return chest
end

-- Raises a readable message if a shutdown would not work right now.
local function requireShutdownPath()
  local inputs = rodInputs()
  if #inputs == 0 then error("No Rod Inputs on the network", 0) end
  local chest, used = requireDumpChest(), 0
  for _ in pairs(peripheral.call(chest, "list")) do used = used + 1 end
  if peripheral.call(chest, "size") - used < #inputs then -- each input holds one stack
    error("Dump chest needs " .. #inputs .. " free slots", 0)
  end
end

---------------------------------------------------------------- Shutdown

local function ejectFrom(input)
  for slot, item in pairs(peripheral.call(input, "list")) do
    if item.name ~= CONFIG.graphite then
      local moved = peripheral.call(input, "pushItems", CONFIG.dumpChest, slot)
      if moved > 0 then -- remember where it came from, for refuelling
        local origin = latch.origins[input]
        local before = origin and origin.name == item.name and origin.count or 0
        latch.origins[input] = { name = item.name, count = before + moved }
        saveLatch()
      end
      if moved < item.count then error("Dump chest full", 0) end
    end
  end
end

local function ejectFuel()
  state.fuelCleared = false
  if not CONFIG.dumpChest then
    state.note = "FUEL NOT REMOVED: reactor.dumpChest not set"
    return
  end
  local inputs, jobs, fault = rodInputs(), {}, nil
  if #inputs == 0 then fault = "No Rod Inputs on the network" end
  for i, input in ipairs(inputs) do
    jobs[i] = function()
      local ok, err = try(ejectFrom, input)
      if not ok then fault = tostring(err) end -- keep emptying the other inputs
    end
  end
  parallel.waitForAll(table.unpack(jobs))
  state.fuelCleared = fault == nil
  if fault then state.note = "FUEL NOT REMOVED: " .. fault end
end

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
  if next(latch.origins) == nil then error("No removed fuel on record (M to reset)", 0) end
  if chestFuel() == 0 then error("Dump chest has no reactor fuel", 0) end
  local supply = readSupply()
  if not supply.coolant then error("No modem on the Fluid Input", 0) end
  local need = CONFIG.coolants[supply.coolantName]
  if not need or supply.coolant < need then error("Waiting for coolant", 0) end
  local graphite = state.blueprint.countCooledRod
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

local function clearLatch()
  fs.delete(LATCH)
  setMode("WAITING", "Checking") -- the next check arms it
end

local function recentRestarts()
  local now, recent = os.epoch("utc") / 1000, {}
  for _, t in ipairs(restarts) do
    if now - t < CONFIG.restartWindow then recent[#recent + 1] = t end
  end
  restarts = recent
  return #recent
end

local function saveSettings()
  settings.set("reactor.restarts", restarts)
  settings.set("reactor.autoRestart", state.autoEnabled)
  settings.save()
end

-- Why this shutdown must not restart by itself, or nil.
local function autoBlocked()
  if not state.autoEnabled then return "Auto restart is off - press R" end
  if not latch.auto then return "Fuel removed - press R to restart" end
  if recentRestarts() >= CONFIG.maxRestarts then return "Too many restarts - press R" end
end

local function tryRestart()
  if not state.fuelCleared then return end
  if state.resetRequested then
    state.resetRequested = false
    if isCool() then clearLatch() else state.note = "Cannot reset: hot or no sensor" end
    return
  end

  local manual = state.restartRequested
  local blocked = not manual and autoBlocked()
  if blocked then
    state.goodSince, state.note = nil, blocked
    return
  end
  local ready, fault = try(requireRestartConditions)
  if not ready then
    state.goodSince, state.note = nil, tostring(fault)
    return
  end
  state.goodSince = state.goodSince or os.clock()
  local wait = CONFIG.restartDelay - (os.clock() - state.goodSince)
  if not manual and wait > 0 then
    state.note = ("Restarting in %ds"):format(math.ceil(wait))
    return
  end
  -- S or A may have been pressed during the network calls above.
  local function stillWanted()
    return state.restartRequested or (latch.auto and state.autoEnabled)
  end
  if not stillWanted() then return end

  state.note = "Refuelling"
  if not manual then -- count it before fuel moves, so a crash still counts
    restarts[#restarts + 1] = os.epoch("utc") / 1000
    saveSettings()
  end
  local ok, moved = try(refuel)
  -- The latch is still set: unless it is cleared here, the next check ejects again.
  if not ok or moved == 0 then
    trip("Refuel failed: " .. (ok and "inputs full" or tostring(moved)), false)
  elseif stillWanted() then
    clearLatch()
  end
end

---------------------------------------------------------------- Safety loop

local function readSensor()
  local ok, heat, limit, blueprint = try(readReactor)
  if ok then
    state.heat, state.limit, state.blueprint = heat, limit, blueprint
    state.sensorFault, state.badReads = nil, 0
    if heat >= limit * CONFIG.tripAt then
      trip(("Overheating: %d / %d Q"):format(heat, limit), true)
    end
  else
    state.sensorFault, state.badReads = tostring(heat), state.badReads + 1
    if state.badReads >= MAX_BAD_READS then trip("Sensor lost: " .. state.sensorFault, true) end
  end
end

local function check()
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
    if not ok then trip("Program error: " .. tostring(err), false) end
    sleep(CONFIG.interval)
  end
end

---------------------------------------------------------------- Telemetry

-- Display only: kept apart so slow reads never delay the safety loop.
local function readTelemetry()
  local t = readSupply()
  local gauge = peripheral.find("Create_Stressometer")
  if gauge then t.stress, t.capacity = gauge.getStress(), gauge.getStressCapacity() end
  return t
end

local function telemetryLoop()
  while true do
    local ok, result = try(readTelemetry)
    telemetry = ok and result or {}
    if state.limit and not state.sensorFault then
      history[#history + 1] = state.heat
      if #history > 200 then table.remove(history, 1) end
    end
    sleep(1)
  end
end

---------------------------------------------------------------- Screen

local STYLE = {
  WAITING = { title = "NOT PROTECTED", color = colors.orange },
  ARMED   = { title = "ARMED", color = colors.green },
  TRIPPED = { title = "SHUT DOWN", color = colors.red },
}
local buttons = {} -- screen name -> list of { x1, x2, y, action }

local ACTIONS = {
  s = function() trip("Manual shutdown", false) end,
  r = function() state.restartRequested = state.mode == "TRIPPED" end,
  m = function() state.resetRequested = state.mode == "TRIPPED" end,
  a = function()
    state.autoEnabled = not state.autoEnabled
    saveSettings()
  end,
}

local function short(n)
  if n >= 1e6 then return ("%.2fM"):format(n / 1e6) end
  if n >= 1e3 then return ("%.1fk"):format(n / 1e3) end
  return ("%d"):format(n)
end

local function heatColor(frac)
  return frac >= CONFIG.tripAt and colors.red or frac >= 0.75 and colors.orange or colors.lime
end

local function drawScreen(name, target)
  local w, h = target.getSize()
  local t = window.create(target, 1, 1, w, h, false) -- buffered: no flicker
  t.setBackgroundColor(colors.black)
  t.clear()

  local function text(x, y, s, fg, bg)
    if y < 1 or y > h or x < 1 or x > w then return end
    t.setCursorPos(x, y)
    t.setTextColor(fg or colors.white)
    t.setBackgroundColor(bg or colors.black)
    t.write(s:sub(1, w - x + 1))
  end
  local function bar(y, label, value, max, shown, color)
    local frac = max > 0 and math.max(0, math.min(1, value / max)) or 0
    local width = math.max(1, w - 12 - #shown)
    text(2, y, label, colors.lightGray)
    text(11, y, (" "):rep(width), nil, colors.gray)
    text(11, y, (" "):rep(math.floor(width * frac + 0.5)), nil, color)
    text(math.max(12, w - #shown), y, shown)
  end

  local style = STYLE[state.mode]
  text(1, 1, (" "):rep(w), nil, style.color)
  text(2, 1, "REACTOR", colors.white, style.color)
  text(math.max(10, w - #style.title), 1, style.title, colors.white, style.color)
  local reasonColor = state.mode == "ARMED" and colors.lime or style.color
  text(2, 2, state.reason or "Operating normally", reasonColor)
  if state.mode == "TRIPPED" then
    text(2, 3, state.note, state.fuelCleared and colors.yellow or colors.red)
  end

  local heat, limit, blueprint = state.heat or 0, state.limit, state.blueprint
  if limit then
    bar(4, "Heat", heat, limit, ("%d/%d Q"):format(heat, limit), heatColor(heat / limit))
  else
    text(2, 4, "Heat     no reading", colors.orange)
  end
  local fuel, graphite = telemetry.fuel or 0, telemetry.graphite or 0
  local graphiteLow = blueprint and graphite < blueprint.countCooledRod
  bar(5, "Fuel", fuel, math.max(64, fuel), tostring(fuel), colors.lime)
  bar(6, "Graphite", graphite, math.max(64, graphite), tostring(graphite),
    graphiteLow and colors.red or colors.lightGray)
  if telemetry.coolant then
    local need = CONFIG.coolants[telemetry.coolantName]
    local low = not need or telemetry.coolant < need
    bar(7, "Coolant", telemetry.coolant, math.max(144000, telemetry.coolant),
      short(telemetry.coolant) .. " mB", low and colors.red or colors.blue)
  else
    text(2, 7, "Coolant  no modem on Fluid Input", colors.orange)
  end

  local rpm = math.floor(math.max(0, heat) / CONFIG.heatPerRpm)
  text(2, 8, "Output", colors.lightGray)
  text(11, 8, ("~%s SU (%d RPM total)"):format(short(rpm * CONFIG.suPerRpm), rpm), colors.cyan)
  if telemetry.capacity then
    text(2, 9, "Network", colors.lightGray)
    text(11, 9, ("%s / %s SU used"):format(short(telemetry.stress), short(telemetry.capacity)),
      telemetry.stress > telemetry.capacity and colors.red or colors.cyan)
  end

  -- Heat graph: newest sample on the right, dashed line at the trip point.
  local top, bottom, gw = 11, h - 2, w - 2
  if limit and bottom - top >= 2 and gw > 0 then
    local rows, shown = bottom - top + 1, math.min(#history, gw)
    text(2, 10, ("Heat, last %ds"):format(shown), colors.lightGray)
    for i = 0, shown - 1 do
      local frac = math.max(0, math.min(1, history[#history - i] / limit))
      for y = bottom - math.ceil(rows * frac) + 1, bottom do
        text(w - 1 - i, y, " ", nil, heatColor(frac))
      end
    end
    text(2, bottom - math.ceil(rows * CONFIG.tripAt) + 1, ("- "):rep(math.ceil(gw / 2)):sub(1, gw), colors.red)
  end

  local x, row, tripped = 2, {}, state.mode == "TRIPPED"
  for _, b in ipairs({
    { "s", "[S]top", not tripped or latch.auto },
    { "r", "[R]estart", tripped },
    { "m", "[M]anual reset", tripped },
    { "a", state.autoEnabled and "[A]uto:on" or "[A]uto:off", true },
  }) do
    text(x, h, b[2], b[3] and colors.yellow or colors.gray)
    row[#row + 1] = { x1 = x, x2 = x + #b[2] - 1, y = h, action = ACTIONS[b[1]] }
    x = x + #b[2] + 1
  end
  buttons[name] = row
  t.setVisible(true)
end

-- Display and sound errors must never stop the safety loop.
local function screenLoop()
  local frame = 0
  while true do
    try(drawScreen, "term", term.current())
    for _, name in ipairs(peripheral.getNames()) do
      try(function()
        if peripheral.hasType(name, "monitor") then
          local monitor = peripheral.wrap(name)
          monitor.setTextScale(0.5)
          drawScreen(name, monitor)
        end
      end)
    end
    frame = frame + 1
    if state.mode == "TRIPPED" and frame % 2 == 0 then
      local speaker = peripheral.find("speaker")
      if speaker then try(speaker.playNote, "bit", 3, 18) end
    end
    sleep(0.5)
  end
end

local function click(name, x, y)
  for _, b in ipairs(buttons[name] or {}) do
    if y == b.y and x >= b.x1 and x <= b.x2 then return b.action() end
  end
end

local function inputLoop()
  while true do
    local event, a, x, y = os.pullEvent()
    if event == "char" then
      local action = ACTIONS[a:lower()]
      if action then action() end
    elseif event == "mouse_click" then click("term", x, y)
    elseif event == "monitor_touch" then click(a, x, y) end
  end
end

---------------------------------------------------------------- Start

setMode("WAITING", "Starting")
loadLatch()
local ok, err = pcall(parallel.waitForAny, safetyLoop, telemetryLoop, screenLoop, inputLoop)
pcall(redstone.setOutput, CONFIG.permitSide, false)
pcall(redstone.setOutput, CONFIG.alarmSide, true)
term.setBackgroundColor(colors.black)
term.clear()
term.setCursorPos(1, 1)
if not ok then printError(err) end
print("Reactor protection is OFF. Run reboot to restart it.")

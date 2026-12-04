-- Create: Nuclear safety controller (CC: Tweaked + Advanced Peripherals)
-- Watches the Reactor Controller through a Block Reader. If it gets too hot,
-- every rod except graphite is moved from the Rod Inputs to a dump chest.
-- When coolant and graphite are available again, the fuel is put back.
--
-- Required once:  set reactor.dumpChest minecraft:chest_0
-- A wired modem on every Fluid Input enables coolant checks and automatic restart
-- after a fault. Without it, check the coolant yourself and press START.
-- Optional: Stressometer (measured SU), monitors, speaker, Chat Box (alerts).
-- Optional settings:
--   set reactor.supplyChest minecraft:barrel_0   refill rods from this inventory
--   set reactor.webhook <url>                    Discord alerts

local CONFIG = {
  tripAt       = 0.90,   -- fraction of the danger limit (meltdown starts above 1.00)
  interval     = 0.25,   -- seconds between safety checks
  dumpChest    = settings.get("reactor.dumpChest"),
  supplyChest  = settings.get("reactor.supplyChest"),
  webhook      = settings.get("reactor.webhook"),
  updateUrl    = "https://raw.githubusercontent.com/DarthEnigme/cc-reactor-safety/main/startup.lua",
  permitSide   = "back", -- ON only while ARMED
  alarmSide    = "top",  -- ON while TRIPPED, except when idling
  demandSide   = "left", -- redstone here means power is wanted (demand mode)
  idleBelow    = 0.05,   -- demand mode: idle when this share of SU or less is used...
  idleAfter    = 60,     -- ...for this many seconds
  idleRetry    = 300,    -- demand cannot be measured while off, so try again after this
  refillBelow  = 32,     -- refill a Rod Input at or below this many rods
  restartDelay = 15,     -- seconds conditions must stay good before refuelling
  maxRestarts  = 3,      -- automatic restarts allowed per restartWindow...
  restartWindow = 600,   -- ...seconds; after that, a person must press START
  -- Must match [ReactorHeat] in config/createnuclear-server.toml
  danger       = { [5] = 256, [7] = 1024, [9] = 4096 },
  graphite     = "createnuclear:graphite_rod",
  rods         = { ["createnuclear:uranium_rod"] = true, ["createnuclear:thorium_rod"] = true,
                   ["createnuclear:graphite_rod"] = true },
  -- Shut down below this many mB (twice the mod's minimum); restart at double this
  coolants     = { ["minecraft:water"] = 2000, ["createnuclear:nitrogen"] = 200 },
  -- Reactor Output: 1 RPM per 32 Q, 64000 SU per RPM
  heatPerRpm   = 32,
  suPerRpm     = 64000,
}

local LATCH = ".reactor_tripped"
local CONTROLLER = "createnuclear:reactor_controller"
local MAX_BAD_READS = 3
local LOG_FILE, LOG_LINES = "reactor_log.txt", 100
local UPDATE_MARKER = "-- Create: Nuclear safety controller"

-- mode: WAITING (cannot protect yet), ARMED, or TRIPPED (latched)
local state = {
  mode = "WAITING", reason = "Starting", badReads = 0, note = "",
  autoEnabled = settings.get("reactor.autoRestart", true),
  demandMode = settings.get("reactor.demandMode", false),
  fuelCleared = false, restartRequested = false, resetRequested = false,
  lowReads = 0, page = "main",
}
-- Saved to disk while tripped, so a reboot cannot lose it.
-- kind: "fault" (may restart by itself), "manual" (needs a person) or "idle"
local latch = { reason = "", kind = "manual", origins = {} }
local inputTypes = settings.get("reactor.inputTypes", {}) -- Rod Input -> rod it holds
local log, alerts = {}, {}
local restarts = settings.get("reactor.restarts", {})
local telemetry, history, suHistory = {}, {}, {} -- histories hold shares of the limit

-- pcall that still lets Ctrl+T stop the program.
local function try(fn, ...)
  local result = table.pack(pcall(fn, ...))
  if not result[1] and result[2] == "Terminated" then error("Terminated", 0) end
  return table.unpack(result, 1, result.n)
end

local function now() return os.epoch("utc") / 1000 end

---------------------------------------------------------------- Log

local function event(text)
  log[#log + 1] = os.date("%d %b %H:%M ") .. text
  while #log > LOG_LINES do table.remove(log, 1) end
  alerts[#alerts + 1] = text
  while #alerts > 10 do table.remove(alerts, 1) end
  try(function()
    local f = fs.open(LOG_FILE, "w")
    f.write(table.concat(log, "\n"))
    f.close()
  end)
end

local function loadLog()
  if not fs.exists(LOG_FILE) then return end
  local f = fs.open(LOG_FILE, "r")
  local text = f.readAll()
  f.close()
  for line in text:gmatch("[^\n]+") do log[#log + 1] = line end
end

---------------------------------------------------------------- State

local function setMode(mode, reason)
  state.mode, state.reason = mode, reason
  redstone.setOutput(CONFIG.permitSide, mode == "ARMED")
  redstone.setOutput(CONFIG.alarmSide, mode == "TRIPPED" and latch.kind ~= "idle")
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

local function trip(reason, kind)
  if state.mode == "TRIPPED" then
    -- Only a manual stop changes an existing shutdown: it cancels a pending restart.
    if kind ~= "manual" then return end
    latch.reason, latch.kind = reason, kind
    state.restartRequested, state.resetRequested = false, false
    setMode("TRIPPED", reason)
  else
    latch = { reason = reason, kind = kind, since = now(), origins = {} }
    enterTripped()
  end
  saveLatch()
  event((kind == "idle" and "Idle: " or "SHUT DOWN: ") .. reason)
end

local function loadLatch()
  if not fs.exists(LATCH) then return end
  local f = fs.open(LATCH, "r")
  local text = f.readAll()
  f.close()
  local saved = textutils.unserialize(text)
  -- Anything unreadable (or from an older version) needs a person to restart it.
  latch = type(saved) == "table" and type(saved.origins) == "table" and saved
    or { reason = text, origins = {} }
  latch.kind = latch.kind or "manual"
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
  state.rodInputCount = #(data.ReactorInput or {})
  state.fluidInputCount = #(data.ReactorInputFluid or {})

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
  local fluidInputs = networked("fluid_storage")
  -- A partial total would look like low coolant, so only trust a complete one.
  supply.allFluidsWired = #fluidInputs >= (state.fluidInputCount or 0)
  for _, input in ipairs(fluidInputs) do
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
  if #inputs < (state.rodInputCount or 0) then
    error(("Only %d of %d Rod Inputs have a modem"):format(#inputs, state.rodInputCount), 0)
  end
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
  if next(latch.origins) == nil then error("No removed fuel on record (press RESET)", 0) end
  if chestFuel() == 0 then error("Dump chest has no reactor fuel", 0) end
  local supply = readSupply()
  if supply.coolant and supply.allFluidsWired then
    local need = CONFIG.coolants[supply.coolantName]
    if not need or supply.coolant < need * 2 then error("Waiting for coolant", 0) end
  elseif latch.kind == "fault" and not state.restartRequested then
    -- Coolant is unknown: a person must check it before restarting after a fault.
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

-- Why this shutdown must not restart by itself, or nil.
local function autoBlocked()
  if latch.kind == "idle" then
    local left = CONFIG.idleRetry - (now() - (latch.since or 0))
    if not state.demandMode or left <= 0 or redstone.getInput(CONFIG.demandSide) then return end
    return ("Low demand - next try in %ds"):format(math.ceil(left))
  end
  if not state.autoEnabled then return "Auto restart is off - press START" end
  if latch.kind ~= "fault" then return "Fuel removed - press START" end
  if recentRestarts() >= CONFIG.maxRestarts then return "Too many restarts - press START" end
end

local function tryRestart()
  if not state.fuelCleared then return end
  if state.resetRequested then
    state.resetRequested = false
    if isCool() then clearLatch("Reset by hand") else state.note = "Cannot reset: hot or no sensor" end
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
  if not manual and latch.kind == "fault" and wait > 0 then
    state.note = ("Restarting in %ds"):format(math.ceil(wait))
    return
  end
  -- S or A may have been pressed during the network calls above.
  local function stillWanted()
    return state.restartRequested or latch.kind == "idle"
      or (latch.kind == "fault" and state.autoEnabled)
  end
  if not stillWanted() then return end

  state.note = "Refuelling"
  if not manual and latch.kind == "fault" then -- count first, so a crash still counts
    restarts[#restarts + 1] = now()
    saveSettings()
  end
  local ok, moved = try(refuel)
  -- The latch is still set: unless it is cleared here, the next check ejects again.
  if not ok or moved == 0 then
    trip("Refuel failed: " .. (ok and "inputs full" or tostring(moved)), "manual")
  elseif stillWanted() then
    clearLatch((manual and "Restarted by hand, " or "Restarted, ") .. moved .. " rods returned")
  end
end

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
    if not ok then trip("Program error: " .. tostring(err), "manual") end
    sleep(CONFIG.interval)
  end
end

---------------------------------------------------------------- Telemetry

-- Kept apart so slow reads never delay the heat check.
local function readTelemetry()
  local t = readSupply()
  local gauge = peripheral.find("Create_Stressometer")
  if gauge then t.stress, t.capacity = gauge.getStress(), gauge.getStressCapacity() end
  return t
end

-- Why the reactor is about to overheat, or nil.
local function lowSupply(t)
  if not state.blueprint or t.fuel == 0 then return end
  if t.graphite < state.blueprint.countCooledRod then
    return ("Low graphite: %d / %d"):format(t.graphite, state.blueprint.countCooledRod)
  end
  if t.coolant and t.allFluidsWired then
    local need = CONFIG.coolants[t.coolantName]
    if not need or t.coolant < need then return ("Low coolant: %d mB"):format(t.coolant) end
  end
end

local function checkSupply(t)
  local low = state.mode ~= "TRIPPED" and lowSupply(t)
  state.lowReads = low and state.lowReads + 1 or 0
  if state.lowReads >= MAX_BAD_READS then trip(low, "fault") end
end

local function checkDemand(t)
  local idle = state.demandMode and state.mode == "ARMED" and not redstone.getInput(CONFIG.demandSide)
    and t.capacity and t.capacity > 0 and t.stress <= t.capacity * CONFIG.idleBelow
  state.idleSince = idle and (state.idleSince or os.clock()) or nil
  if idle and os.clock() - state.idleSince >= CONFIG.idleAfter then
    trip("Low SU demand", "idle")
  end
end

-- Time left is measured from real use; a refill or shutdown starts a new measurement.
local usage = {}
local function trackUsage(key, value)
  local u = usage[key]
  if state.mode ~= "ARMED" or not value then usage[key] = nil return end
  if not u or value > u.last then
    usage[key] = { start = value, since = os.clock(), last = value }
    return
  end
  u.last = value
  local used, elapsed = u.start - value, os.clock() - u.since
  if used > 0 and elapsed >= 30 then u.left = value * elapsed / used end
end

local function record(list, value)
  list[#list + 1] = value
  if #list > 200 then table.remove(list, 1) end
end

local function telemetryLoop()
  while true do
    local ok, result = try(readTelemetry)
    telemetry = ok and result or {}
    if ok then
      checkSupply(result)
      checkDemand(result)
      for _, key in ipairs({ "fuel", "graphite", "coolant" }) do trackUsage(key, result[key]) end
    end
    if state.limit and not state.sensorFault then
      record(history, state.heat / state.limit)
    end
    if telemetry.capacity then
      local cap = telemetry.capacity
      record(suHistory, cap > 0 and telemetry.stress / cap or 0)
    end
    sleep(1)
  end
end

---------------------------------------------------------------- Refill

-- Fuel is only added while ARMED; graphite always, so a restart can become possible.
local function mayRefill(rod)
  return CONFIG.rods[rod] and (rod == CONFIG.graphite or state.mode == "ARMED")
end

local function refillInput(input)
  local item = peripheral.call(input, "list")[1]
  if item and inputTypes[input] ~= item.name then
    inputTypes[input] = item.name
    saveSettings()
  end
  local rod, have = inputTypes[input], item and item.count or 0
  if not rod or have > CONFIG.refillBelow then return end
  for slot, stored in pairs(peripheral.call(CONFIG.supplyChest, "list")) do
    if have >= 64 then return end
    if stored.name == rod and mayRefill(rod) then -- checked again before every move
      have = have + peripheral.call(CONFIG.supplyChest, "pushItems", input, slot, 64 - have)
    end
  end
end

local function refillAll()
  local chest = CONFIG.supplyChest
  if chest == CONFIG.dumpChest then error("Supply and dump chest must differ", 0) end
  if not chest:find(":", 1, true) or not peripheral.isPresent(chest) then
    error("Supply chest not on network: " .. chest, 0)
  end
  for _, input in ipairs(rodInputs()) do refillInput(input) end
end

local function refillLoop()
  while true do
    if CONFIG.supplyChest then
      local ok, err = try(refillAll)
      state.refillFault = not ok and tostring(err) or nil
    end
    sleep(5)
  end
end

---------------------------------------------------------------- Alerts

local function sendAlert(text)
  local box = peripheral.find("chat_box")
  if box then try(box.sendMessage, text, { prefix = "Reactor" }) end
  if CONFIG.webhook and http then
    try(function()
      local response = http.post({
        url = CONFIG.webhook, timeout = 5, headers = { ["Content-Type"] = "application/json" },
        body = textutils.serializeJSON({ content = "[Reactor] " .. text, allowed_mentions = { parse = textutils.empty_json_array } }),
      })
      if response then response.close() end
    end)
  end
end

local function alertLoop()
  while true do
    if #alerts > 0 then sendAlert(table.remove(alerts, 1)) end
    sleep(2) -- the Chat Box has a cooldown
  end
end

---------------------------------------------------------------- Update

local function safeToUpdate() return state.mode == "TRIPPED" and state.fuelCleared end

local function update()
  if not http then error("HTTP is disabled on this server", 0) end
  local response, err = http.get({ url = CONFIG.updateUrl .. "?t=" .. os.epoch("utc"), timeout = 15 })
  if not response then error("Download failed: " .. tostring(err), 0) end
  local code = response.readAll()
  response.close()
  if code:sub(1, #UPDATE_MARKER) ~= UPDATE_MARKER then error("Download is not this program", 0) end
  local compiled, problem = load(code, "update", "t", {})
  if not compiled then error("Download is broken: " .. tostring(problem), 0) end

  local program = shell.getRunningProgram()
  local current = fs.open(program, "r")
  local same = current.readAll() == code
  current.close()
  if same then return "Already up to date" end

  local f = fs.open("startup.new", "w")
  f.write(code)
  f.close()
  if not safeToUpdate() then error("Shut the reactor down first", 0) end
  fs.delete("startup.old")
  fs.move(program, "startup.old")
  fs.move("startup.new", program)
  event("Updated from GitHub")
  os.reboot() -- the shutdown is saved, so it comes back TRIPPED
end

local function updateLoop()
  while true do
    if state.updateRequested then
      state.updateRequested = false
      if safeToUpdate() then
        state.updateNote, state.updateNoteUntil = "Downloading update", nil
        local ok, result = try(update)
        state.updateNote = ok and result or ("Update: " .. tostring(result))
      else
        state.updateNote = "Update: press STOP first"
      end
      state.updateNoteUntil = os.clock() + 8
    end
    sleep(0.5)
  end
end

---------------------------------------------------------------- Screen

local STYLE = {
  WAITING = { title = "NOT PROTECTED", color = colors.orange },
  ARMED   = { title = "ARMED", color = colors.green },
  TRIPPED = { title = "SHUT DOWN", color = colors.red },
  IDLE    = { title = "IDLE", color = colors.blue },
}
local buttons = {} -- screen name -> list of { x1, x2, y1, y2, action }

local ACTIONS = {
  s = function() trip("Manual shutdown", "manual") end,
  r = function() state.restartRequested = state.mode == "TRIPPED" end,
  m = function() state.resetRequested = state.mode == "TRIPPED" end,
  a = function()
    state.autoEnabled = not state.autoEnabled
    saveSettings()
  end,
  d = function()
    state.demandMode = not state.demandMode
    saveSettings()
  end,
  l = function() state.page = state.page == "main" and "log" or "main" end,
  u = function() state.updateRequested = true end,
}

local function short(n)
  if n >= 1e6 then return ("%.2fM"):format(n / 1e6) end
  if n >= 1e3 then return ("%.1fk"):format(n / 1e3) end
  return ("%d"):format(n)
end

local function heatColor(frac)
  return frac >= CONFIG.tripAt and colors.red or frac >= 0.75 and colors.orange or colors.lime
end

local function suColor(frac)
  return frac >= 1 and colors.red or frac >= 0.9 and colors.orange
    or frac <= CONFIG.idleBelow and colors.lightBlue or colors.cyan
end

local function timeLeft(key)
  local left = usage[key] and usage[key].left
  if not left then return "" end
  if left >= 3600 then return (" %.1fh"):format(left / 3600) end
  return left >= 60 and (" %dm"):format(left / 60) or (" %ds"):format(left)
end

-- The most useful line to show under the status, and its color.
local function statusNote()
  if state.updateNote and os.clock() < (state.updateNoteUntil or math.huge) then
    return state.updateNote, colors.yellow
  end
  if state.mode == "TRIPPED" then
    return state.note, state.fuelCleared and colors.yellow or colors.red
  end
  if state.refillFault then return state.refillFault, colors.orange end
  if telemetry.coolant and not telemetry.allFluidsWired then
    return "Not every Fluid Input has a modem", colors.orange
  end
  return ("Auto restart %s, demand mode %s"):format(state.autoEnabled and "on" or "off",
    state.demandMode and "on" or "off"), colors.gray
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

  local style = STYLE[state.mode == "TRIPPED" and latch.kind == "idle" and "IDLE" or state.mode]
  text(1, 1, (" "):rep(w), nil, style.color)
  text(2, 1, "REACTOR", colors.white, style.color)
  text(math.max(10, w - #style.title), 1, style.title, colors.white, style.color)
  local reasonColor = state.mode == "ARMED" and colors.lime or style.color
  text(2, 2, state.reason or "Operating normally", reasonColor)
  local note, noteColor = statusNote()
  text(2, 3, note, noteColor)

  local buttonHeight = h >= 17 and 3 or 1
  local buttonTop = h - buttonHeight + 1

  local function drawLog()
    local rows = buttonTop - 5
    for i = 0, rows - 1 do
      local line = log[#log - i]
      if line then text(2, 4 + i, line, i == 0 and colors.white or colors.lightGray) end
    end
  end

  local function drawMain()
    local heat, limit, blueprint = state.heat or 0, state.limit, state.blueprint
    if limit then
      bar(4, "Heat", heat, limit, ("%d/%d Q"):format(heat, limit), heatColor(heat / limit))
    else
      text(2, 4, "Heat     no reading", colors.orange)
    end
    local fuel, graphite = telemetry.fuel or 0, telemetry.graphite or 0
    local graphiteLow = blueprint and graphite < blueprint.countCooledRod
    bar(5, "Fuel", fuel, math.max(64, fuel), fuel .. timeLeft("fuel"), colors.lime)
    bar(6, "Graphite", graphite, math.max(64, graphite), graphite .. timeLeft("graphite"),
      graphiteLow and colors.red or colors.lightGray)
    if telemetry.coolant then
      local need = CONFIG.coolants[telemetry.coolantName]
      local low = not need or telemetry.coolant < need
      bar(7, "Coolant", telemetry.coolant, math.max(144000, telemetry.coolant),
        short(telemetry.coolant) .. " mB" .. timeLeft("coolant"), low and colors.red or colors.blue)
    else
      text(2, 7, "Coolant  not monitored", colors.orange)
    end

    local rpm = math.floor(math.max(0, heat) / CONFIG.heatPerRpm)
    text(2, 8, "Output", colors.lightGray)
    text(11, 8, ("~%s SU (%d RPM total)"):format(short(rpm * CONFIG.suPerRpm), rpm), colors.cyan)
    if telemetry.capacity then
      text(2, 9, "Network", colors.lightGray)
      text(11, 9, ("%s / %s SU used"):format(short(telemetry.stress), short(telemetry.capacity)),
        telemetry.stress > telemetry.capacity and colors.red or colors.cyan)
    end

    -- Newest sample on the right; the dashed line is the trip point.
    local top, bottom = 11, buttonTop - 2
    local rows = bottom - top + 1
    local function graph(x, width, title, samples, colorOf, scale, lineAt)
      text(x, 10, title:sub(1, width), colors.lightGray)
      text(x, bottom, ("_"):rep(width), colors.gray) -- baseline, visible at zero
      for i = 0, math.min(#samples, width) - 1 do
        local frac = math.max(0, math.min(1, samples[#samples - i]))
        local height = math.min(rows, math.ceil(rows * frac / scale))
        for y = bottom - height + 1, bottom do
          text(x + width - 1 - i, y, " ", nil, colorOf(frac))
        end
      end
      if lineAt then
        text(x, bottom - math.ceil(rows * lineAt) + 1,
          ("- "):rep(math.ceil(width / 2)):sub(1, width), colors.red)
      end
    end
    if rows >= 3 and w > 2 then
      local both = telemetry.capacity and w >= 30
      local half = both and math.floor((w - 4) / 2) or w - 2
      if limit then
        graph(2, half, ("Heat, last %ds"):format(math.min(#history, half)), history, heatColor, 1, CONFIG.tripAt)
      end
      if both then
        -- Scaled to the highest visible use, so low use is still readable.
        local peak = 0.01
        for i = math.max(1, #suHistory - half + 1), #suHistory do peak = math.max(peak, suHistory[i]) end
        local share = suHistory[#suHistory] or 0
        local scale = math.min(1, peak)
        graph(w - half, half, ("SU %.1f%% (top %d%%)"):format(share * 100, math.ceil(scale * 100)),
          suHistory, suColor, scale)
      end
    end
  end

  if state.page == "log" then drawLog() else drawMain() end

  local row, tripped = {}, state.mode == "TRIPPED"
  local specs = {
    { "s", "STOP", not tripped or latch.kind ~= "manual", colors.red },
    { "r", "START", tripped, colors.green },
    { "m", "RESET", tripped, colors.orange },
    { "a", "AUTO", state.autoEnabled, colors.blue },
    { "d", "DEMAND", state.demandMode, colors.blue },
    { "l", "LOG", true, colors.purple },
    { "u", "UPDATE", safeToUpdate(), colors.cyan },
  }
  for i, spec in ipairs(specs) do
    local key, label, enabled, color = table.unpack(spec)
    local x1 = math.floor((i - 1) * w / #specs) + 1
    local x2 = math.floor(i * w / #specs) - (i < #specs and 1 or 0) -- one-column gap
    local width = x2 - x1 + 1
    if width > 0 then
      local bg = enabled and color or colors.gray
      for y = buttonTop, h do text(x1, y, (" "):rep(width), nil, bg) end
      local full = label .. " (" .. key:upper() .. ")"
      local shown = (#full <= width and full or label):sub(1, width)
      text(x1 + math.floor((width - #shown) / 2), buttonTop + math.floor(buttonHeight / 2), shown,
        enabled and colors.white or colors.lightGray, bg)
      row[#row + 1] = { x1 = x1, x2 = x2, y1 = buttonTop, y2 = h, action = ACTIONS[key] }
    end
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
    if state.mode == "TRIPPED" and latch.kind ~= "idle" and frame % 2 == 0 then
      local speaker = peripheral.find("speaker")
      if speaker then try(speaker.playNote, "bit", 3, 18) end
    end
    sleep(0.5)
  end
end

local function click(name, x, y)
  for _, b in ipairs(buttons[name] or {}) do
    if y >= b.y1 and y <= b.y2 and x >= b.x1 and x <= b.x2 then return b.action() end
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
loadLog()
loadLatch()
local ok, err = pcall(parallel.waitForAny, safetyLoop, telemetryLoop, screenLoop,
  refillLoop, alertLoop, updateLoop, inputLoop)
pcall(redstone.setOutput, CONFIG.permitSide, false)
pcall(redstone.setOutput, CONFIG.alarmSide, true)
term.setBackgroundColor(colors.black)
term.clear()
term.setCursorPos(1, 1)
if not ok then printError(err) end
print("Reactor protection is OFF. Run reboot to restart it.")

-- Create: Nuclear safety controller (CC: Tweaked + Advanced Peripherals)
-- Built from src/ by tools/build.py: change those files, not this one.
-- Watches the Reactor Controller through a Block Reader. If it gets too hot,
-- every rod except graphite is moved from the Rod Inputs to a dump chest.
-- When coolant and graphite are available again, the fuel is put back.
--
-- Required once:  set reactor.dumpChest minecraft:chest_0
-- Coolant checks (low-coolant shutdown, automatic restart after a fault) need either
-- a wired modem on every Fluid Input, or, when a pipe uses the Fluid Input's face,
-- the tank that feeds that pipe:  set reactor.coolantTank create:fluid_tank_0
-- The tank's level is not the reactor's: a stopped pump or a broken pipe between
-- them is not detected (the overheat shutdown still is). Without either, check the
-- coolant yourself and press START.
-- Optional: Stressometer (measured SU), monitors, speaker, Chat Box (alerts).
-- Optional settings:
--   set reactor.supplyChest minecraft:barrel_0   refill rods from this inventory
--   set reactor.webhook <url>                    Discord alerts
--   set reactor.energyStores advancedEnergyCube_0,inductionPort_0
--                                                demand mode follows the charge of these
--                                                Mekanism Energy Cubes / Induction Matrix
--                                                ports (found by itself when not set)
--   set reactor.energyIdleAt 95                 ...idle at or above this % full
--   set reactor.energyWakeAt 30                  ...restart at or below this %

-- A list setting: a table, or names separated by commas or spaces.
local function nameList(value)
  local list = {}
  if type(value) == "table" then
    for _, name in ipairs(value) do list[#list + 1] = name end
  elseif type(value) == "string" then
    for name in value:gmatch("[^,%s]+") do list[#list + 1] = name end
  end
  return list
end

-- A share setting, given as 0-1 or as a percentage.
local function share(name, default)
  local value = tonumber(settings.get(name)) or default
  return value > 1 and value / 100 or value
end

local CONFIG = {
  tripAt       = 0.90,   -- fraction of the danger limit (meltdown starts above 1.00)
  interval     = 0.25,   -- seconds between safety checks
  dumpChest    = settings.get("reactor.dumpChest"),
  supplyChest  = settings.get("reactor.supplyChest"),
  coolantTank  = settings.get("reactor.coolantTank"),
  energyStores = nameList(settings.get("reactor.energyStores") or settings.get("reactor.energyCube")),
  energyIdleAt = share("reactor.energyIdleAt", 0.95),
  energyWakeAt = share("reactor.energyWakeAt", 0.30), -- between the two, nothing changes
  webhook      = settings.get("reactor.webhook"),
  updateUrl    = "https://raw.githubusercontent.com/DarthEnigme/earlgrey-cc/main/reactor-safety/startup.lua",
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
  energyIdleAfter = 5,   -- seconds the energy storage must stay full before idling
}
local badEnergyLevels = not (0 <= CONFIG.energyWakeAt and CONFIG.energyWakeAt < CONFIG.energyIdleAt
  and CONFIG.energyIdleAt <= 1)
if badEnergyLevels then CONFIG.energyIdleAt, CONFIG.energyWakeAt = 0.95, 0.30 end

---------------------------------------------------------------- Shared state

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
local latch = { reason = "", kind = "manual", origins = {} }
-- How each kind of shutdown behaves. auto: who may restart it without a person.
--   "guarded": AUTO, after restartDelay, counted, and only with coolant monitored
--   "demand":  demand mode, when power is wanted again
local KINDS = {
  fault  = { alarm = true,  prefix = "SHUT DOWN: ", auto = "guarded" },
  manual = { alarm = true,  prefix = "SHUT DOWN: " },
  idle   = { alarm = false, prefix = "Idle: ", auto = "demand", style = "IDLE" },
}
local function latchKind() return KINDS[latch.kind] end
local inputTypes = settings.get("reactor.inputTypes", {}) -- Rod Input -> rod it holds
local log, alerts = {}, {}
local restarts = settings.get("reactor.restarts", {})
-- History of heat (share of the limit), SU { used, produced }, the energy storage's net
-- rate (J/s) and, when it reports them, its { used = output, produced = input } (J/t).
local telemetry, history, suHistory, energyHistory, flowHistory = {}, {}, {}, {}, {}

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

---------------------------------------------------------------- Latch

local function setMode(mode, reason)
  state.mode, state.reason = mode, reason
  redstone.setOutput(CONFIG.permitSide, mode == "ARMED")
  redstone.setOutput(CONFIG.alarmSide, mode == "TRIPPED" and latchKind().alarm)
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
  event(KINDS[kind].prefix .. reason)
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
  if not KINDS[latch.kind] then latch.kind = "manual" end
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

-- Returns name if a peripheral of that type is attached, else raises a readable message.
local function requirePeripheral(name, ptype, label)
  if not peripheral.isPresent(name) or (ptype and not peripheral.hasType(name, ptype)) then
    error(label .. " not found: " .. name, 0)
  end
  return name
end

-- Side names such as "left" cannot exchange items over the cable network.
local function requireNetworkedInventory(name, label)
  if not name:find(":", 1, true) then error(label .. " not on network: " .. name, 0) end
  return requirePeripheral(name, "inventory", label)
end

-- Coolant in the named tanks: { amount, need (shutdown level, nil if no coolant), source }
local function coolantIn(names, source)
  local coolant = { amount = 0, source = source }
  for _, name in ipairs(names) do
    for _, tank in pairs(peripheral.call(name, "tanks")) do
      local need = CONFIG.coolants[tank.name]
      if need then coolant.amount, coolant.need = coolant.amount + tank.amount, need end
    end
  end
  return coolant
end

-- The coolant reading, nil when nothing is set up to measure it, or raises why it is unknown.
-- Prefers the Fluid Inputs themselves; the supply tank cannot see a stopped pump or broken pipe.
local function readCoolant()
  local inputs = networked("fluid_storage")
  -- A partial total would look like low coolant, so only trust a complete one.
  if #inputs > 0 and #inputs >= (state.fluidInputCount or 0) then
    return coolantIn(inputs, "inputs")
  end
  if CONFIG.coolantTank then
    return coolantIn({ requirePeripheral(CONFIG.coolantTank, "fluid_storage", "Coolant tank") }, "tank")
  end
  if #inputs > 0 then error("Not every Fluid Input has a modem", 0) end
end

-- "unknown", "low" (shut down), "ok", or "plenty" (twice the shutdown level: may restart)
local function coolantLevel(coolant)
  if not coolant then return "unknown" end
  if not coolant.need or coolant.amount < coolant.need then return "low" end
  return coolant.amount < coolant.need * 2 and "ok" or "plenty"
end

-- What is in the reactor's inputs right now. A coolant problem never hides the rods.
local function readSupply()
  local supply = { fuel = 0, graphite = 0 }
  for _, input in ipairs(rodInputs()) do
    for _, item in pairs(peripheral.call(input, "list")) do
      local key = item.name == CONFIG.graphite and "graphite" or "fuel"
      supply[key] = supply[key] + item.count
    end
  end
  local ok, coolant = try(readCoolant)
  supply.coolant, supply.coolantFault = ok and coolant or nil, not ok and tostring(coolant) or nil
  return supply
end

local function requireDumpChest()
  if not CONFIG.dumpChest then error("Run: set reactor.dumpChest <name>", 0) end
  return requireNetworkedInventory(CONFIG.dumpChest, "Dump chest")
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

---------------------------------------------------------------- Energy storage

local function isEnergyStore(name)
  local lower = name:lower() -- basicEnergyCube_0, advancedEnergyCube_0, ..., inductionPort_0
  return lower:find("energycube", 1, true) or lower:find("inductionport", 1, true)
end

-- The configured Energy Cubes and Induction Matrix ports. With none set, every one on the
-- network is found once and remembered; to change the list later, set it by hand.
local function findEnergyStores()
  if #CONFIG.energyStores > 0 then return CONFIG.energyStores end
  for _, name in ipairs(peripheral.getNames()) do
    if isEnergyStore(name) then CONFIG.energyStores[#CONFIG.energyStores + 1] = name end
  end
  if #CONFIG.energyStores > 0 then
    settings.set("reactor.energyStores", CONFIG.energyStores)
    settings.save()
    event("Energy storage found: " .. table.concat(CONFIG.energyStores, ", "))
  end
  return CONFIG.energyStores
end

local function hasMethod(name, method)
  for _, m in ipairs(peripheral.getMethods(name) or {}) do if m == method then return true end end
  return false
end

-- All stores together, in Joules: { stored, fraction, count, rate (J/s), and input and output
-- (J/t) when every store reports them, as an Induction Matrix does }. Readable while the
-- reactor is off. A missing store makes the whole reading unknown: a partial total would
-- look like an empty store.
local lastEnergy
local function readEnergy()
  local energy = { stored = 0, max = 0, input = 0, output = 0, time = os.clock() }
  local names = findEnergyStores()
  energy.count = #names
  for _, name in ipairs(names) do
    requirePeripheral(name, nil, "Energy store")
    local stored, max = peripheral.call(name, "getEnergy"), peripheral.call(name, "getMaxEnergy")
    if type(stored) ~= "number" or type(max) ~= "number" then
      error("Energy store gave no reading: " .. name, 0)
    end
    energy.stored, energy.max = energy.stored + stored, energy.max + max
    if energy.input and hasMethod(name, "getLastInput") then
      energy.input = energy.input + peripheral.call(name, "getLastInput")
      energy.output = energy.output + peripheral.call(name, "getLastOutput")
    else
      energy.input, energy.output = nil, nil
    end
  end
  if energy.max <= 0 then error("Energy storage gave no reading", 0) end
  energy.fraction = math.max(0, math.min(1, energy.stored / energy.max))
  local last = lastEnergy
  if last and energy.time > last.time then -- per second, smoothed
    local rate = (energy.stored - last.stored) / (energy.time - last.time)
    energy.rate = last.rate and last.rate * 0.8 + rate * 0.2 or rate
  end
  lastEnergy = energy
  return energy
end

local function percent(fraction) return ("%d%%"):format(math.floor(fraction * 100 + 0.5)) end

---------------------------------------------------------------- Demand

-- Where demand mode looks. idleReason(t): why power is not wanted now, or nil.
-- wakeBlocked(t): why the idle reactor must stay idle; or nil, and why it may restart.
local suDemand = {
  idleAfter = CONFIG.idleAfter,
  idleReason = function(t)
    if t.capacity and t.capacity > 0 and t.stress <= t.capacity * CONFIG.idleBelow then
      return "Low SU demand"
    end
  end,
  -- SU cannot be measured while the reactor is off, so try again after a while.
  wakeBlocked = function()
    local left = CONFIG.idleRetry - (now() - (latch.since or 0))
    if left > 0 then return ("Low demand - next try in %ds"):format(math.ceil(left)) end
    return nil, "to check demand"
  end,
}

-- Hysteresis: full at energyIdleAt, empty enough at energyWakeAt. Unreadable storage
-- changes nothing.
local energyDemand = {
  idleAfter = CONFIG.energyIdleAfter,
  idleReason = function(t)
    if t.energy and t.energy.fraction >= CONFIG.energyIdleAt then
      return "Energy store full: " .. percent(t.energy.fraction)
    end
  end,
  wakeBlocked = function(t)
    if not t.energy then return "Energy storage unreadable - staying idle" end
    if t.energy.fraction > CONFIG.energyWakeAt then
      return ("Energy %s, restart at %s"):format(percent(t.energy.fraction), percent(CONFIG.energyWakeAt))
    end
    return nil, "at " .. percent(t.energy.fraction) .. " charge"
  end,
}

-- Energy storage takes over from SU once there is some.
local function demandSource() return #CONFIG.energyStores > 0 and energyDemand or suDemand end

local function checkDemand(t)
  local reason = state.demandMode and state.mode == "ARMED"
    and not redstone.getInput(CONFIG.demandSide) and demandSource().idleReason(t)
  state.idleSince = reason and (state.idleSince or os.clock()) or nil
  if reason and os.clock() - state.idleSince >= demandSource().idleAfter then trip(reason, "idle") end
end

-- For an idle shutdown: why it must stay idle; or nil, and why it may restart.
local function demandBlocked()
  if not state.demandMode then return nil, "with demand mode off" end
  if redstone.getInput(CONFIG.demandSide) then return nil, "on request" end
  return demandSource().wakeBlocked(telemetry)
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

---------------------------------------------------------------- Telemetry

-- Kept apart so slow reads never delay the heat check.
-- Each part is read on its own, so one missing peripheral does not hide the others.
local function readTelemetry()
  local ok, t = try(readSupply)
  t = ok and t or { supplyFault = tostring(t) }
  local gauge = peripheral.find("Create_Stressometer")
  if gauge then
    try(function() t.stress, t.capacity = gauge.getStress(), gauge.getStressCapacity() end)
  end
  if #findEnergyStores() > 0 then
    local read, energy = try(readEnergy)
    t.energy, t.energyFault = read and energy or nil, not read and tostring(energy) or nil
  end
  return t
end

-- Why the reactor is about to overheat, or nil.
local function lowSupply(t)
  if not state.blueprint or t.fuel == 0 then return end
  if t.graphite < state.blueprint.countCooledRod then
    return ("Low graphite: %d / %d"):format(t.graphite, state.blueprint.countCooledRod)
  end
  if coolantLevel(t.coolant) == "low" then
    local where = t.coolant.source == "tank" and " in supply tank" or ""
    return ("Low coolant%s: %d mB"):format(where, t.coolant.amount)
  end
end

local function checkSupply(t)
  local low = state.mode ~= "TRIPPED" and lowSupply(t)
  state.lowReads = low and state.lowReads + 1 or 0
  if state.lowReads >= MAX_BAD_READS then trip(low, "fault") end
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
      if not result.supplyFault then checkSupply(result) end
      checkDemand(result)
      trackUsage("fuel", result.fuel)
      trackUsage("graphite", result.graphite)
      trackUsage("coolant", result.coolant and result.coolant.amount)
    end
    if state.limit and not state.sensorFault then
      record(history, state.heat / state.limit)
    end
    if telemetry.capacity then
      record(suHistory, { used = telemetry.stress, produced = telemetry.capacity })
    end
    local energy = telemetry.energy
    if energy and energy.rate then record(energyHistory, energy.rate) end
    if energy and energy.input then record(flowHistory, { used = energy.output, produced = energy.input }) end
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
  requireNetworkedInventory(chest, "Supply chest")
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

---------------------------------------------------------------- Display

local function short(n)
  if n >= 1e6 then return ("%.2fM"):format(n / 1e6) end
  if n >= 1e5 then return ("%dk"):format(n / 1e3) end
  if n >= 1e3 then return ("%.1fk"):format(n / 1e3) end
  if n < 100 and n % 1 ~= 0 then return ("%.1f"):format(n) end
  return ("%d"):format(n)
end

local function heatColor(frac)
  return frac >= CONFIG.tripAt and colors.red or frac >= 0.75 and colors.orange or colors.lime
end

local function suColor(used, produced)
  return used > produced and colors.red or used >= produced * 0.9 and colors.orange or colors.cyan
end

local function energyColor(frac)
  return frac <= CONFIG.energyWakeAt and colors.orange or colors.yellow
end

-- Mekanism reports Joules; its helper API converts them to FE when it is there.
local function energyUnits(joules)
  local helper = mekanismEnergyHelper
  if helper and helper.joulesToFE then
    local ok, fe = try(helper.joulesToFE, 1000000)
    if ok and type(fe) == "number" and fe > 0 then return joules * fe / 1000000, "FE" end
  end
  return joules, "J"
end

-- "+1.2k FE/t" from Joules per second.
local function rateText(joulesPerSecond)
  local value, unit = energyUnits(joulesPerSecond / 20)
  return ("%s%s %s/t"):format(value < 0 and "-" or "+", short(math.abs(value)), unit)
end

-- Rows a bar fills; too small a share to see draws nothing.
local function barRows(share, rows)
  if share < 0.05 then return 0 end
  return math.min(rows, math.max(1, math.floor(rows * share + 0.5)))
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
  local fault = state.refillFault or telemetry.coolantFault or telemetry.energyFault
  if fault then return fault, colors.orange end
  return ("Auto restart %s, demand mode %s%s"):format(state.autoEnabled and "on" or "off",
    state.demandMode and "on" or "off", #CONFIG.energyStores > 0 and " (energy)" or ""), colors.gray
end

-- Rows for the Supply and Power sections: { label, value, color }.
local function supplyRows()
  local fuel, graphite, coolant = telemetry.fuel or 0, telemetry.graphite or 0, telemetry.coolant
  local graphiteLow = state.blueprint and graphite < state.blueprint.countCooledRod
  local rows = {
    { "Fuel", fuel .. timeLeft("fuel"), colors.white },
    { "Graphite", graphite .. timeLeft("graphite"), graphiteLow and colors.red or colors.white },
  }
  if coolant then
    rows[3] = { coolant.source == "tank" and "Tank" or "Coolant", short(coolant.amount) .. " mB" .. timeLeft("coolant"),
      coolantLevel(coolant) == "low" and colors.red or colors.lightBlue }
  else
    rows[3] = { "Coolant", "not monitored", colors.orange }
  end
  return rows
end

-- "1.2k FE/t" from Joules per tick.
local function flowText(joulesPerTick)
  local value, unit = energyUnits(joulesPerTick)
  return ("%s %s/t"):format(short(value), unit)
end

local function powerRows()
  local rows, energy = {}, telemetry.energy
  if energy then
    local stored, unit = energyUnits(energy.stored)
    rows[#rows + 1] = { "Energy", ("%s  %s %s"):format(percent(energy.fraction), short(stored), unit),
      energyColor(energy.fraction) }
    -- Green while charging, red while draining.
    if energy.input then
      rows[#rows + 1] = { "In/Out", ("%s / %s"):format(short(energyUnits(energy.input)), flowText(energy.output)),
        energy.output > energy.input and colors.red or colors.lime }
    elseif energy.rate then
      rows[#rows + 1] = { "Rate", rateText(energy.rate), energy.rate < 0 and colors.red or colors.lime }
    end
  elseif #CONFIG.energyStores > 0 then
    rows[#rows + 1] = { "Energy", "unreadable", colors.orange }
  end
  if telemetry.capacity then
    rows[#rows + 1] = { "SU", ("%s / %s"):format(short(telemetry.stress), short(telemetry.capacity)),
      suColor(telemetry.stress, telemetry.capacity) }
  end
  if #rows == 0 then rows[1] = { "Nothing", "connected", colors.gray } end
  return rows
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
  s = function() trip("Manual shutdown", "manual") end, -- at once: cuts the permit straight away
  r = function() commands[#commands + 1] = "start" end,
  m = function() commands[#commands + 1] = "reset" end,
  a = function() commands[#commands + 1] = "auto" end,
  d = function() commands[#commands + 1] = "demand" end,
  l = function() state.page = state.page == "main" and "log" or "main" end,
  u = function() state.updateRequested = true end,
}

local function drawScreen(name, target)
  local w, h = target.getSize()
  local t = window.create(target, 1, 1, w, h, false) -- buffered: no flicker
  t.setBackgroundColor(colors.black)
  t.clear()

  -- Writes s at x, y, cut to width and to the screen's edge.
  local function text(x, y, s, fg, bg, width)
    if y < 1 or y > h or x < 1 or x > w then return end
    t.setCursorPos(x, y)
    t.setTextColor(fg or colors.white)
    t.setBackgroundColor(bg or colors.black)
    t.write(s:sub(1, math.min(width or w, w - x + 1)))
  end
  local function cell(x, y, color) text(x, y, " ", nil, color) end
  -- A section title on a gray strip: parts are { text, color } pairs.
  local function header(x, y, width, ...)
    text(x, y, (" "):rep(width), nil, colors.gray)
    local at = x + 1
    for _, part in ipairs({ ... }) do
      text(at, y, part[1], part[2] or colors.white, colors.gray, x + width - at)
      at = at + #part[1]
    end
  end
  local function fields(x, y, width, rows)
    for i, row in ipairs(rows) do
      text(x, y + i - 1, row[1], colors.lightGray, nil, width)
      if width > 9 then text(x + 9, y + i - 1, row[2], row[3], nil, width - 9) end
    end
  end

  local style = STYLE[state.mode == "TRIPPED" and latchKind().style or state.mode]
  text(1, 1, (" "):rep(w), nil, style.color)
  text(2, 1, "REACTOR", colors.white, style.color)
  text(math.max(10, w - #style.title), 1, style.title, colors.white, style.color)
  local reasonColor = state.mode == "ARMED" and colors.lime or style.color
  text(2, 2, state.reason or "Operating normally", reasonColor)
  local note, noteColor = statusNote()
  text(2, 3, note, noteColor)

  local buttonHeight = h >= 24 and 3 or 1
  local buttonTop = h - buttonHeight + 1

  local function drawLog()
    local rows = buttonTop - 5
    for i = 0, rows - 1 do
      local line = log[#log - i]
      if line then text(2, 4 + i, line, i == 0 and colors.white or colors.lightGray) end
    end
  end

  -- Newest sample on the right.
  local function heatGraph(x, top, width, rows)
    for i = 0, math.min(#history, width) - 1 do
      local frac = math.max(0, math.min(1, history[#history - i]))
      for r = 0, math.min(rows, math.ceil(rows * frac)) - 1 do
        cell(x + width - 1 - i, top + rows - 1 - r, heatColor(frac))
      end
    end
  end

  -- Used as bars, produced as a green mark above them; scaled to the most of either.
  local function flowGraph(top, height, samples, title, show)
    local width, rows, last = w - 2, height - 1, samples[#samples]
    header(1, top, w, { title .. "  " }, { "produced " .. show(last.produced), colors.lime },
      { "  " }, { "used " .. show(last.used), colors.cyan })
    local scale, first = 1, math.max(1, #samples - width + 1)
    for i = first, #samples do scale = math.max(scale, samples[i].produced, samples[i].used) end
    local bottom = top + rows
    for i = 0, #samples - first do
      local s, x = samples[#samples - i], 1 + width - i
      local used = math.min(rows, math.ceil(rows * s.used / scale)) -- any use shows
      local produced = barRows(s.produced / scale, rows)
      for r = 0, used - 1 do cell(x, bottom - r, suColor(s.used, s.produced)) end
      if produced > used then cell(x, bottom - produced + 1, colors.lime) end
    end
  end
  local function suGraph(top, height) flowGraph(top, height, suHistory, "SU", short) end
  local function energyFlowGraph(top, height) flowGraph(top, height, flowHistory, "Energy", flowText) end

  -- The storage's net rate: charging rises above the line, draining hangs below it.
  local function rateGraph(top, height)
    local width, rows, energy = w - 2, height - 1, telemetry.energy
    header(1, top, w, { "Energy  " }, { rateText(energyHistory[#energyHistory]),
      energyHistory[#energyHistory] < 0 and colors.red or colors.lime }, { "  " .. percent(energy.fraction) })
    local up = math.ceil(rows / 2)
    local zero, down = top + up, rows - up
    local scale, first = 20, math.max(1, #energyHistory - width + 1) -- at least 1 J/t
    for i = first, #energyHistory do scale = math.max(scale, math.abs(energyHistory[i])) end
    text(2, zero, ("_"):rep(width), colors.gray)
    for i = 0, #energyHistory - first do
      local rate, x = energyHistory[#energyHistory - i], 1 + width - i
      for r = 0, barRows(rate / scale, up) - 1 do cell(x, zero - r, colors.lime) end
      for r = 1, barRows(-rate / scale, down) do cell(x, zero + r, colors.red) end
    end
  end

  local function drawMain(bottom)
    local heat, limit = state.heat or 0, state.limit
    local y = 4

    -- Reactor: numbers on the left, a small heat graph on the right.
    local graphW = w >= 40 and math.floor((w - 2) * 0.45) or 0
    local leftW = w - 2 - (graphW > 0 and graphW + 1 or 0)
    header(1, y, w, { "Reactor" })
    local rpm = math.floor(math.max(0, heat) / CONFIG.heatPerRpm)
    fields(2, y + 1, leftW, {
      limit and { "Heat", ("%d / %d Q  %d%%"):format(heat, limit, heat / limit * 100), heatColor(heat / limit) }
        or { "Heat", "no reading", colors.orange },
      { "Shutdown", limit and ("at %d Q"):format(limit * CONFIG.tripAt) or "-", colors.lightGray },
      { "Output", ("~%s SU  %d RPM"):format(short(rpm * CONFIG.suPerRpm), rpm), colors.cyan },
    })
    if graphW > 0 and limit then
      text(w - graphW, y, ("Heat, last %ds"):format(math.min(#history, graphW)), colors.white, colors.gray, graphW)
      heatGraph(w - graphW, y + 1, graphW, 3)
    end
    y = y + 4

    -- Supply and Power side by side when there is room, else one under the other.
    local supply, power = supplyRows(), powerRows()
    local count = telemetry.energy and telemetry.energy.count or 0
    local powerTitle = count > 1 and ("Power (%d stores)"):format(count) or "Power"
    if w >= 44 then
      local half = math.min(math.floor((w - 1) / 2), 24) -- Supply needs less room than Power
      header(1, y, half, { "Supply" })
      header(half + 2, y, w - half - 1, { powerTitle })
      fields(2, y + 1, half - 1, supply)
      fields(half + 3, y + 1, w - half - 3, power)
      y = y + 1 + math.max(#supply, #power)
    else
      header(1, y, w, { "Supply" })
      fields(2, y + 1, w - 2, supply)
      y = y + 1 + #supply
      header(1, y, w, { powerTitle })
      fields(2, y + 1, w - 2, power)
      y = y + 1 + #power
    end

    -- Power graphs share what is left; each needs a title and two rows.
    local graphs = {}
    if telemetry.capacity and #suHistory > 0 then graphs[#graphs + 1] = suGraph end
    local energy = telemetry.energy
    if energy and energy.input and #flowHistory > 0 then
      graphs[#graphs + 1] = energyFlowGraph
    elseif energy and #energyHistory > 0 then
      graphs[#graphs + 1] = rateGraph
    end
    local space = bottom - y + 1
    while #graphs > 0 and math.floor(space / #graphs) < 3 do graphs[#graphs] = nil end
    for i, graph in ipairs(graphs) do
      local each = math.floor(space / #graphs)
      graph(y + (i - 1) * each, i == #graphs and space - (i - 1) * each or each)
    end
  end

  if state.page == "log" then drawLog() else drawMain(buttonTop - 1) end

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
    if state.mode == "TRIPPED" and latchKind().alarm and frame % 2 == 0 then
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
if badEnergyLevels then event("Energy levels invalid, using 95% / 30%") end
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

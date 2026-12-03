-- Create: Nuclear safety controller (CC: Tweaked + Advanced Peripherals)
-- A Block Reader watches the Reactor Controller. If the reactor gets too hot,
-- every rod except graphite is moved from the Rod Inputs to a dump chest.
-- The shutdown latches until you press R.
--
-- Required once:  set reactor.dumpChest minecraft:chest_0
-- (use the name shown in chat when you right-click the chest's wired modem)

local CONFIG = {
  tripAt     = 0.90,   -- fraction of the danger limit (meltdown starts above 1.00)
  interval   = 0.25,   -- seconds between checks
  dumpChest  = settings.get("reactor.dumpChest"),
  permitSide = "back", -- ON only while ARMED
  alarmSide  = "top",  -- ON while TRIPPED
  -- Must match [ReactorHeat] in config/createnuclear-server.toml
  danger     = { [5] = 256, [7] = 1024, [9] = 4096 },
  keepRods   = { ["createnuclear:graphite_rod"] = true },
}

local LATCH = ".reactor_tripped"
local CONTROLLER = "createnuclear:reactor_controller"
local MAX_BAD_READS = 3

-- mode: WAITING (cannot protect yet), ARMED, or TRIPPED (latched)
local state = { mode = "WAITING", reason = "Starting", badReads = 0, ejected = 0,
                fuelCleared = false, ejectNote = "" }

local function setMode(mode, reason)
  state.mode, state.reason = mode, reason
  redstone.setOutput(CONFIG.permitSide, mode == "ARMED")
  redstone.setOutput(CONFIG.alarmSide, mode == "TRIPPED")
end

local function trip(reason)
  if state.mode == "TRIPPED" then return end
  state.ejected, state.fuelCleared, state.ejectNote = 0, false, "Removing fuel"
  setMode("TRIPPED", reason) -- cuts the feed before ejecting
  pcall(function()
    local f = fs.open(LATCH, "w")
    f.write(reason)
    f.close()
  end)
end

-- pcall that still lets Ctrl+T stop the program.
local function try(fn, ...)
  local result = table.pack(pcall(fn, ...))
  if not result[1] and result[2] == "Terminated" then error("Terminated", 0) end
  return table.unpack(result, 1, result.n)
end

-- Returns heat, limit. Raises a readable message for any sensor fault.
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
  if not (blueprint and blueprint.id) then return 0, limit end -- no blueprint: cannot run
  local heat = blueprint.components and blueprint.components["createnuclear:heat"]
  if type(heat) ~= "number" then error("Controller reports no heat value", 0) end
  return heat, limit
end

local function rodInputs()
  local inputs = {}
  for _, name in ipairs(peripheral.getNames()) do
    if name:find("createnuclear:", 1, true) and peripheral.hasType(name, "inventory") then
      inputs[#inputs + 1] = name
    end
  end
  return inputs
end

-- Raises a readable message if a shutdown would not work right now.
local function requireShutdownPath()
  local inputs = rodInputs()
  if #inputs == 0 then error("No Rod Inputs on the network", 0) end
  local chest = CONFIG.dumpChest
  if not chest then error("Run: set reactor.dumpChest <name>", 0) end
  -- Side names such as "left" cannot receive items over the cable network.
  if not chest:find(":", 1, true) or not peripheral.isPresent(chest)
    or not peripheral.hasType(chest, "inventory") then
    error("Dump chest not on network: " .. chest, 0)
  end
  local used = 0
  for _ in pairs(peripheral.call(chest, "list")) do used = used + 1 end
  if peripheral.call(chest, "size") - used < #inputs then -- each input holds one stack
    error("Dump chest needs " .. #inputs .. " free slots", 0)
  end
end

local function ejectFrom(input)
  for slot, item in pairs(peripheral.call(input, "list")) do
    if not CONFIG.keepRods[item.name] then
      local moved = peripheral.call(input, "pushItems", CONFIG.dumpChest, slot)
      state.ejected = state.ejected + moved
      if moved < item.count then error("Dump chest full", 0) end
    end
  end
end

local function ejectFuel()
  local inputs, jobs, fault = rodInputs(), {}, nil
  if #inputs == 0 then fault = "No Rod Inputs on the network" end
  if not CONFIG.dumpChest then
    state.fuelCleared = false
    state.ejectNote = "FUEL NOT REMOVED: reactor.dumpChest not set"
    return
  end
  for i, input in ipairs(inputs) do
    jobs[i] = function()
      local ok, err = try(ejectFrom, input)
      if not ok then fault = tostring(err) end -- keep emptying the other inputs
    end
  end
  parallel.waitForAll(table.unpack(jobs))
  state.fuelCleared = fault == nil
  state.ejectNote = fault and ("FUEL NOT REMOVED: " .. fault) or "All fuel removed"
end

local function readSensor()
  local ok, heat, limit = try(readReactor)
  if ok then
    state.heat, state.limit, state.sensorFault, state.badReads = heat, limit, nil, 0
    if heat >= limit * CONFIG.tripAt then
      trip(("Overheating: %d / %d Q"):format(heat, limit))
    end
  else
    state.sensorFault, state.badReads = tostring(heat), state.badReads + 1
    if state.badReads >= MAX_BAD_READS then trip("Sensor lost: " .. state.sensorFault) end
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
  if state.mode == "TRIPPED" then ejectFuel() end
end

local function tryReset()
  if state.mode == "TRIPPED" and state.fuelCleared and not state.sensorFault
    and state.heat and state.heat < state.limit * CONFIG.tripAt then
    fs.delete(LATCH)
    setMode("WAITING", "Checking") -- the next check arms it
  end
end

local STYLE = {
  WAITING = { title = "WAITING - NOT PROTECTED", color = colors.orange, help = "Press S for manual shutdown" },
  ARMED   = { title = "ARMED", color = colors.lime, help = "Press S for manual shutdown" },
  TRIPPED = { title = "SHUT DOWN", color = colors.red, help = "Press R to reset" },
}

local function draw(t)
  local w = t.getSize()
  local style = STYLE[state.mode]
  local function line(y, text, color)
    t.setCursorPos(1, y)
    t.setTextColor(color or colors.white)
    t.write(text:sub(1, w))
  end
  t.setBackgroundColor(colors.black)
  t.clear()
  line(1, "REACTOR SAFETY", colors.yellow)
  line(3, style.title, style.color)
  line(4, state.reason or "", style.color)
  if state.mode == "TRIPPED" then
    line(5, ("Ejected: %d"):format(state.ejected))
    line(6, state.ejectNote, state.fuelCleared and colors.lime or colors.red)
  end
  line(8, style.help, colors.lightGray)
  if state.limit then
    local frac = math.max(0, state.heat / state.limit)
    line(10, ("Heat: %d / %d Q (%d%%)"):format(state.heat, state.limit, frac * 100))
    line(11, ("|"):rep(math.min(w, math.floor(w * frac))),
      frac >= CONFIG.tripAt and colors.red or frac >= 0.75 and colors.orange or colors.lime)
  end
end

-- Display and sound errors must never stop the safety loop.
local function report()
  try(draw, term.current())
  local monitor = peripheral.find("monitor")
  if monitor then try(draw, monitor) end
  local speaker = state.mode == "TRIPPED" and peripheral.find("speaker")
  if speaker then try(speaker.playNote, "bit", 3, 18) end
end

local function safetyLoop()
  while true do
    local ok, err = try(check)
    if not ok then trip("Program error: " .. tostring(err)) end
    report()
    sleep(CONFIG.interval)
  end
end

local function keyLoop()
  while true do
    local _, key = os.pullEvent("key")
    if key == keys.s then trip("Manual shutdown") elseif key == keys.r then tryReset() end
  end
end

setMode("WAITING", "Starting")
if fs.exists(LATCH) then
  local f = fs.open(LATCH, "r")
  local reason = f.readAll()
  f.close()
  trip(reason)
end

local ok, err = pcall(parallel.waitForAny, safetyLoop, keyLoop)
pcall(redstone.setOutput, CONFIG.permitSide, false)
pcall(redstone.setOutput, CONFIG.alarmSide, true)
if not ok then printError(err) end

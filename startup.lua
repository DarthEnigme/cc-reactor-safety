-- Create: Nuclear safety controller (CC: Tweaked + Advanced Peripherals)
-- Block Reader watches the Reactor Controller. If the reactor gets too hot,
-- every fuel rod is pulled from the Rod Inputs into a dump chest.
-- Graphite (cooling) rods stay in. The shutdown latches until you press R.

local CONFIG = {
  tripAt     = 0.90,   -- fraction of the danger limit (meltdown starts above 1.00)
  interval   = 0.25,   -- seconds between checks
  dumpChest  = nil,    -- e.g. "minecraft:chest_0"; nil = any other networked inventory
  permitSide = "back", -- ON while safe, OFF when tripped or the computer is off
  alarmSide  = "top",  -- ON while tripped
  -- Must match [ReactorHeat] in config/createnuclear-server.toml
  danger     = { [5] = 256, [7] = 1024, [9] = 4096 },
  keepRods   = { ["createnuclear:graphite_rod"] = true },
}

local LATCH = ".reactor_tripped"
local CONTROLLER = "createnuclear:reactor_controller"
local MAX_BAD_READS = 3

local state = { heat = 0, limit = nil, tripped = nil, sensor = nil,
                ejected = 0, remaining = nil, note = "", bad = 0 }

if fs.exists(LATCH) then
  local f = fs.open(LATCH, "r")
  state.tripped = f.readAll()
  f.close()
end

-- No fuel permit until the first good reading.
local function setOutputs(safe)
  redstone.setOutput(CONFIG.permitSide, safe)
  redstone.setOutput(CONFIG.alarmSide, state.tripped ~= nil)
end
setOutputs(false)

local function inventories()
  local inputs, chests = {}, {}
  for _, name in ipairs(peripheral.getNames()) do
    if peripheral.hasType(name, "inventory") then
      if name:find("createnuclear:", 1, true) then
        inputs[#inputs + 1] = name
      elseif name:find(":", 1, true) and (not CONFIG.dumpChest or name == CONFIG.dumpChest) then
        chests[#chests + 1] = name
      end
    end
  end
  return inputs, chests
end

local function readReactor()
  local reader = peripheral.find("block_reader") or peripheral.find("blockReader")
  if not reader then return nil, "No Block Reader found" end
  if reader.getBlockName() ~= CONTROLLER then
    return nil, "Block Reader is not facing the controller"
  end
  local data = reader.getBlockData()
  if type(data) ~= "table" then return nil, "Controller data unreadable" end
  local limit = CONFIG.danger[tonumber(data.reactorSize)]
  if not limit then return nil, "Reactor not assembled" end

  local blueprint = data.items
  if type(blueprint) ~= "table" or not blueprint.id then return 0, limit end
  local components = blueprint.components or {}
  return tonumber(components["createnuclear:heat"] or 0) or 0, limit
end

-- Returns the number of fuel rods that could not be removed.
local function ejectFuel()
  local inputs, chests = inventories()
  if #inputs == 0 then state.note = "NO ROD INPUTS ON NETWORK"; return nil end
  local remaining, unreadable, jobs = 0, false, {}
  for _, input in ipairs(inputs) do
    jobs[#jobs + 1] = function()
      local ok, items = pcall(peripheral.call, input, "list")
      if not ok or not items then unreadable = true; return end
      for slot, item in pairs(items) do
        if not CONFIG.keepRods[item.name] then
          local left = item.count
          for _, chest in ipairs(chests) do
            if left <= 0 then break end
            local moved, n = pcall(peripheral.call, input, "pushItems", chest, slot)
            if moved and n then left = left - n; state.ejected = state.ejected + n end
          end
          remaining = remaining + math.max(left, 0)
        end
      end
    end
  end
  parallel.waitForAll(table.unpack(jobs))
  if unreadable then state.note = "CANNOT READ A ROD INPUT"; return nil end
  if remaining > 0 then
    state.note = #chests == 0 and "NO DUMP CHEST ON NETWORK" or "DUMP CHEST FULL OR UNREACHABLE"
  else
    state.note = "All fuel removed"
  end
  return remaining
end

local function trip(reason)
  if state.tripped then return end
  state.tripped, state.ejected = reason, 0
  setOutputs(false)                       -- cut the feed before ejecting
  pcall(function()
    local f = fs.open(LATCH, "w")
    f.write(reason)
    f.close()
  end)
end

local function check()
  local ok, heat, info = pcall(readReactor)
  if not ok then
    if heat == "Terminated" then error(heat, 0) end
    heat, info = nil, tostring(heat)  -- a reader error counts as a bad reading
  end
  if heat then
    state.heat, state.limit, state.sensor, state.bad = heat, info, nil, 0
    if heat >= info * CONFIG.tripAt then
      trip(("Overheating: %d / %d Q"):format(heat, info))
    end
  else
    state.sensor, state.bad = info, state.bad + 1
    if state.bad >= MAX_BAD_READS then trip("Sensor lost: " .. info) end
  end

  setOutputs(not state.tripped and state.sensor == nil)
  if state.tripped then state.remaining = ejectFuel() end
end

local function draw(t)
  local w = t.getSize()
  local function line(y, text, color)
    t.setCursorPos(1, y)
    t.clearLine()
    t.setTextColor(color or colors.white)
    t.write(text:sub(1, w))
  end
  t.setBackgroundColor(colors.black)
  t.clear()
  line(1, "REACTOR SAFETY", colors.yellow)
  if state.tripped then
    line(3, "SHUT DOWN", colors.red)
    line(4, state.tripped, colors.red)
    line(5, ("Ejected: %d"):format(state.ejected))
    line(6, state.note, state.remaining == 0 and colors.lime or colors.red)
    line(8, "Press R to reset", colors.lightGray)
  else
    line(3, state.sensor and "WAITING" or "ARMED", state.sensor and colors.orange or colors.lime)
    if state.sensor then line(4, state.sensor, colors.orange) end
    line(8, "Press S for manual shutdown", colors.lightGray)
  end
  if state.limit then
    local frac = math.max(0, state.heat / state.limit)
    line(10, ("Heat: %d / %d Q (%d%%)"):format(state.heat, state.limit, frac * 100))
    local fill = math.min(w, math.floor(w * frac))
    line(11, ("|"):rep(fill), frac >= CONFIG.tripAt and colors.red
      or frac >= 0.75 and colors.orange or colors.lime)
  end
end

local function safetyLoop()
  while true do
    local ok, err = pcall(check)
    if not ok then
      if err == "Terminated" then error(err, 0) end
      trip("Program error: " .. tostring(err))
      pcall(setOutputs, false)
    end
    -- Display errors must never stop the safety loop.
    pcall(draw, term.current())
    local monitor = peripheral.find("monitor")
    if monitor then pcall(draw, monitor) end
    if state.tripped then
      local speaker = peripheral.find("speaker")
      if speaker then pcall(speaker.playNote, "bit", 3, 18) end
    end
    sleep(CONFIG.interval)
  end
end

local function keyLoop()
  while true do
    local _, key = os.pullEvent("key")
    if key == keys.s then
      trip("Manual shutdown")
    elseif key == keys.r and state.tripped and not state.sensor
      and state.limit and state.heat < state.limit * CONFIG.tripAt
      and state.remaining == 0 then
      fs.delete(LATCH)
      state.tripped, state.note, state.remaining = nil, "", nil
      setOutputs(true)
    end
  end
end

local ok, err = pcall(parallel.waitForAny, safetyLoop, keyLoop)
pcall(redstone.setOutput, CONFIG.permitSide, false)
pcall(redstone.setOutput, CONFIG.alarmSide, true)
if not ok then printError(err) end

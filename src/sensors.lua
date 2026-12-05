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


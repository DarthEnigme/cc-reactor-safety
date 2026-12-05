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


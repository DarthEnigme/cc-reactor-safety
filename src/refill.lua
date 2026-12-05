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


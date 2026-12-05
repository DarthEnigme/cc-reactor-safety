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


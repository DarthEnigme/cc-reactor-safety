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


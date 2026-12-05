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


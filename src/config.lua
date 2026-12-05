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


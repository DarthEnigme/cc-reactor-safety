-- Draws a running reactor (heat, Stressometer, a charging then draining cube) as text.
local source = ...
local W = makeWorld()
W.inventory("createnuclear:reactor_input_0", 1).add("createnuclear:uranium_rod", 20)
W.inventory("createnuclear:reactor_input_1", 1).add("createnuclear:graphite_rod", 10)
W.inventory("minecraft:chest_0", 27)
W.tank("create:fluid_tank_0", "minecraft:water", 42000)
local cube = W.cube("advancedEnergyCube_0", 40e6, 80e6)
local stress = 200000
W.peripherals.gauge = { types = { Create_Stressometer = true }, methods = {
  getStress = function() return stress end, getStressCapacity = function() return 640000 end } }
local P = loadProgram(W, source, { ["reactor.dumpChest"] = "minecraft:chest_0",
  ["reactor.coolantTank"] = "create:fluid_tank_0", ["reactor.demandMode"] = true })
P.env.mekanismEnergyHelper = { joulesToFE = function(j) return j / 2.5 end }
for i = 1, 80 do
  W.heat = 120 + 60 * math.sin(i / 8)
  stress = 200000 + 250000 * math.abs(math.sin(i / 11))
  cube.stored = cube.stored + (i < 45 and 60000 or -90000)
  P.tick()
end
for _, s in ipairs({ { 51, 19 }, { 57, 24 }, { 79, 38 } }) do
  print(("=== %dx%d"):format(s[1], s[2])) print(P.screen(s[1], s[2]))
end

-- Scenarios for startup.lua: coolant tank, energy cube, screen, and existing safety behaviour.
local source = ...
local passed, failed = 0, 0
local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then passed = passed + 1 print("PASS " .. name)
  else failed = failed + 1 print("FAIL " .. name .. "\n     " .. tostring(err)) end
end
local function eq(a, b, what)
  if a ~= b then error(("%s: expected %s, got %s"):format(what or "value", tostring(b), tostring(a)), 2) end
end
local function has(s, part, what)
  if not tostring(s):find(part, 1, true) then
    error(("%s: %q does not contain %q"):format(what or "text", tostring(s), part), 2)
  end
end

local URANIUM, GRAPHITE = "createnuclear:uranium_rod", "createnuclear:graphite_rod"

-- Reactor with 2 Rod Inputs (fuel, graphite) and one Fluid Input (unwired unless asked).
local function world(opts)
  opts = opts or {}
  local W = makeWorld()
  W.inventory("createnuclear:reactor_input_0", 1).add(URANIUM, 20)
  W.inventory("createnuclear:reactor_input_1", 1).add(GRAPHITE, 10)
  W.inventory("minecraft:chest_0", 27)
  if opts.fluidInput then W.tank("createnuclear:reactor_fluid_input_0", "minecraft:water", opts.fluidInput) end
  if opts.tank then W.tank("create:fluid_tank_0", "minecraft:water", opts.tank) end
  if opts.cube then W.cube("basicEnergyCube_0", opts.cube * 1000, 1000) end
  local s = { ["reactor.dumpChest"] = "minecraft:chest_0" }
  if opts.tank then s["reactor.coolantTank"] = "create:fluid_tank_0" end
  if opts.cube then s["reactor.energyCube"] = "basicEnergyCube_0" s["reactor.demandMode"] = true end
  for k, v in pairs(opts.settings or {}) do s[k] = v end
  return W, loadProgram(W, source, s)
end

---------------------------------------------------------------- Issue 1

test("tank: arms and reads coolant from the supply tank", function()
  local W, P = world({ tank = 50000 })
  P.tick() P.tick()
  eq(P.state.mode, "ARMED", "mode")
  local c = P.getTelemetry().coolant
  eq(c.source, "tank", "source") eq(c.amount, 50000, "amount")
  has(P.screen(51, 19), "Tank     50.0k mB", "screen")
end)

test("tank: low supply tank shuts down as a fault after 3 reads", function()
  local W, P = world({ tank = 50000 })
  P.tick()
  W.peripherals["create:fluid_tank_0"].amount = 1500
  P.tick() P.tick()
  eq(P.state.mode, "ARMED", "still armed after 2 low reads")
  P.tick()
  eq(P.state.mode, "TRIPPED", "mode")
  eq(P.getLatch().kind, "fault", "kind")
  has(P.getLatch().reason, "Low coolant in supply tank: 1500 mB")
  eq(W.outputs.back, false, "permit off") eq(W.outputs.top, true, "alarm on")
  eq(W.peripherals["minecraft:chest_0"].count(URANIUM), 20, "fuel dumped")
  eq(W.peripherals["createnuclear:reactor_input_1"].count(GRAPHITE), 10, "graphite stays")
end)

test("tank: restarts by itself once the tank has twice the minimum", function()
  local W, P = world({ tank = 50000 })
  P.tick()
  W.peripherals["create:fluid_tank_0"].amount = 1500
  P.tick() P.tick() P.tick()
  eq(P.state.mode, "TRIPPED")
  W.peripherals["create:fluid_tank_0"].amount = 3000 -- between 1x and 2x
  P.tick()
  eq(P.state.note, "Waiting for coolant", "note")
  W.peripherals["create:fluid_tank_0"].amount = 4000
  P.tick()
  has(P.state.note, "Restarting in", "delay note")
  P.tick(16)
  eq(P.state.mode, "WAITING", "latch cleared")
  P.tick()
  eq(P.state.mode, "ARMED", "armed again")
  eq(W.peripherals["createnuclear:reactor_input_0"].count(URANIUM), 20, "fuel back")
  has(P.log[#P.log], "Restarted automatically, 20 rods returned")
end)

test("tank: wired Fluid Inputs are preferred over the tank", function()
  local W, P = world({ tank = 50000, fluidInput = 8000 })
  P.tick()
  eq(P.getTelemetry().coolant.source, "inputs") eq(P.getTelemetry().coolant.amount, 8000)
end)

test("tank: missing tank warns and blocks automatic restart after a fault", function()
  local W, P = world({ tank = 50000 })
  P.tick()
  W.peripherals["create:fluid_tank_0"] = nil
  P.tick()
  has(P.getTelemetry().coolantFault, "Coolant tank not found")
  has(P.screen(51, 19), "Coolant tank not found", "warning on screen")
  W.heat = 240 -- 256 * 0.9 = 230.4
  P.tick()
  eq(P.state.mode, "TRIPPED")
  W.heat = 10
  P.tick(20)
  eq(P.state.note, "Coolant not monitored - press START")
  P.ACTIONS.r()
  P.tick()
  eq(P.state.mode, "WAITING", "START still works")
end)

test("no tank, unwired Fluid Input: no warning, coolant not monitored", function()
  local W, P = world()
  P.tick() P.tick()
  eq(P.state.mode, "ARMED")
  eq(P.getTelemetry().coolant, nil) eq(P.getTelemetry().coolantFault, nil)
  has(P.screen(51, 19), "not monitored")
end)

test("partly wired Fluid Inputs without a tank: warns", function()
  local W, P = world({ fluidInput = 8000 })
  W.fluidInputs = 2
  P.tick() P.tick()
  eq(P.getTelemetry().coolantFault, "Not every Fluid Input has a modem")
end)

---------------------------------------------------------------- Issue 2

local function armedWithCube(level, extra)
  local opts = { cube = level, tank = 50000 }
  for k, v in pairs(extra or {}) do opts[k] = v end
  local W, P = world(opts)
  P.tick() P.tick()
  eq(P.state.mode, "ARMED", "armed")
  return W, P, W.peripherals.basicEnergyCube_0
end

test("cube: idles at 95% after energyIdleAfter, without alarm", function()
  local W, P, cube = armedWithCube(0.5)
  cube.stored = 960
  P.tick() P.tick(2) P.tick(2)
  eq(P.state.mode, "ARMED", "not yet")
  P.tick(2)
  eq(P.state.mode, "TRIPPED") eq(P.getLatch().kind, "idle")
  has(P.getLatch().reason, "Energy store full: 96%")
  eq(W.outputs.top, false, "no alarm")
  has(P.log[#P.log], "Idle: Energy store full")
  has(P.screen(51, 19), "IDLE")
end)

test("cube: stays idle in between, restarts at 30% or below", function()
  local W, P, cube = armedWithCube(0.99)
  P.tick(6) P.tick()
  eq(P.getLatch().kind, "idle")
  cube.stored = 500
  P.tick(400) -- longer than the SU retry: must not matter with a cube
  eq(P.state.note, "Energy 50%, restart at 30%")
  cube.stored = 280
  P.tick()
  eq(P.state.mode, "WAITING", "restarted")
  has(P.log[#P.log], "Restarted at 28% charge, 20 rods returned")
  P.tick()
  eq(P.state.mode, "ARMED")
end)

test("cube: unreadable while idle stays idle with a warning", function()
  local W, P, cube = armedWithCube(0.99)
  P.tick(6) P.tick()
  cube.broken = true
  cube.stored = 100
  P.tick()
  eq(P.state.mode, "TRIPPED")
  eq(P.state.note, "Energy storage unreadable - staying idle")
end)

test("cube: unreadable while running does not idle", function()
  local W, P, cube = armedWithCube(0.5)
  cube.broken = true
  P.tick(10) P.tick(10)
  eq(P.state.mode, "ARMED")
  has(P.getTelemetry().energyFault, "cube broken")
  has(P.screen(51, 19), "unreadable")
end)

test("cube: STOP while idle needs a person", function()
  local W, P, cube = armedWithCube(0.99)
  P.tick(6) P.tick()
  P.ACTIONS.s()
  cube.stored = 100
  P.tick()
  eq(P.getLatch().kind, "manual") eq(P.state.mode, "TRIPPED")
  eq(P.state.note, "Fuel removed - press START")
  eq(W.outputs.top, true, "alarm on")
end)

test("cube: waking from idle still checks coolant", function()
  local W, P, cube = armedWithCube(0.99)
  P.tick(6) P.tick()
  W.peripherals["create:fluid_tank_0"].amount = 1000
  cube.stored = 100
  P.tick()
  eq(P.state.note, "Waiting for coolant")
  eq(P.state.mode, "TRIPPED")
end)

test("cube: redstone demand wakes it, demand mode off never idles", function()
  local W, P, cube = armedWithCube(0.99)
  P.tick(6) P.tick()
  eq(P.getLatch().kind, "idle")
  W.inputs.left = true
  P.tick()
  has(P.log[#P.log], "Restarted on request")
  P.tick()
  W.inputs.left = false
  P.ACTIONS.d() -- demand mode off
  P.tick(10) P.tick(10)
  eq(P.state.mode, "ARMED")
end)

test("cube: idle survives a reboot", function()
  local W, P = armedWithCube(0.99)
  P.tick(6) P.tick()
  local P2 = loadProgram(W, source, W.settings)
  eq(P2.state.mode, "TRIPPED") eq(P2.getLatch().kind, "idle")
  has(P2.getLatch().reason, "Energy store full")
end)

test("screen: sections, cube stored and rate, rate graph", function()
  local W, P, cube = armedWithCube(0.5)
  cube.stored = 600
  P.tick()
  local s = P.screen(51, 19)
  has(s, "Reactor") has(s, "Supply") has(s, "Power")
  has(s, "Energy   60%  600 J") has(s, "Rate     +1 J/t") has(s, "Energy  +1 J/t  60%")
  cube.stored = 400
  P.tick() P.tick()
  has(P.screen(51, 19), "Rate     -1.0 J/t")
  for _, size in ipairs({ { 39, 13 }, { 26, 10 }, { 15, 6 }, { 7, 5 }, { 79, 38 } }) do
    P.screen(size[1], size[2])
  end
end)

test("screen: Mekanism's helper turns Joules into FE", function()
  local W, P, cube = armedWithCube(0.5)
  P.env.mekanismEnergyHelper = { joulesToFE = function(j) return j / 2.5 end }
  cube.stored = 1000
  P.tick()
  local s = P.screen(51, 19)
  has(s, "400 FE") has(s, "FE/t")
end)

test("cube: found by itself when not set, and remembered", function()
  local W = makeWorld()
  W.inventory("createnuclear:reactor_input_0", 1).add(URANIUM, 20)
  W.inventory("createnuclear:reactor_input_1", 1).add(GRAPHITE, 10)
  W.inventory("minecraft:chest_0", 27)
  W.cube("advancedEnergyCube_0", 500, 1000)
  local P = loadProgram(W, source, { ["reactor.dumpChest"] = "minecraft:chest_0" })
  P.tick()
  eq(P.CONFIG.energyStores[1], "advancedEnergyCube_0")
  eq(W.settings["reactor.energyStores"][1], "advancedEnergyCube_0", "saved")
  has(P.log[#P.log], "Energy storage found: advancedEnergyCube_0")
  eq(P.getTelemetry().energy.fraction, 0.5)
end)

test("no cube and no Stressometer: power says nothing connected, no graphs", function()
  local W, P = world({ tank = 50000 })
  P.tick() P.tick()
  has(P.screen(51, 19), "Nothing  connected")
end)

test("energy levels can be percentages; bad levels fall back", function()
  local _, P = world({ cube = 0.5, settings = { ["reactor.energyIdleAt"] = 80, ["reactor.energyWakeAt"] = 0.2 } })
  eq(P.CONFIG.energyIdleAt, 0.8) eq(P.CONFIG.energyWakeAt, 0.2)
  local _, P2 = world({ cube = 0.5, settings = { ["reactor.energyIdleAt"] = 20, ["reactor.energyWakeAt"] = 50 } })
  eq(P2.CONFIG.energyIdleAt, 0.95) eq(P2.CONFIG.energyWakeAt, 0.30)
end)

test("storage: several cubes and a matrix count as one store", function()
  local W = makeWorld()
  W.inventory("createnuclear:reactor_input_0", 1).add(URANIUM, 20)
  W.inventory("createnuclear:reactor_input_1", 1).add(GRAPHITE, 10)
  W.inventory("minecraft:chest_0", 27)
  W.tank("create:fluid_tank_0", "minecraft:water", 50000)
  W.cube("basicEnergyCube_0", 100, 1000)
  W.cube("advancedEnergyCube_0", 900, 1000)
  local P = loadProgram(W, source, { ["reactor.dumpChest"] = "minecraft:chest_0",
    ["reactor.coolantTank"] = "create:fluid_tank_0", ["reactor.demandMode"] = true })
  P.tick() P.tick()
  eq(#P.CONFIG.energyStores, 2, "both found") eq(P.getTelemetry().energy.fraction, 0.5, "combined")
  eq(P.getTelemetry().energy.input, nil, "cubes report no flows")
  local s = P.screen(51, 19) has(s, "Power (2 stores)") has(s, "50%  1.0k J")
  -- One store missing: the total is unknown rather than wrong.
  W.peripherals.basicEnergyCube_0 = nil
  P.tick()
  eq(P.getTelemetry().energy, nil)
  has(P.getTelemetry().energyFault, "Energy store not found: basicEnergyCube_0")
end)

test("storage: a matrix shows what goes in and out, and drives demand", function()
  local W = makeWorld()
  W.inventory("createnuclear:reactor_input_0", 1).add(URANIUM, 20)
  W.inventory("createnuclear:reactor_input_1", 1).add(GRAPHITE, 10)
  W.inventory("minecraft:chest_0", 27)
  W.tank("create:fluid_tank_0", "minecraft:water", 50000)
  local matrix = W.matrix("inductionPort_0", 5e6, 1e7, 3000, 1200)
  local P = loadProgram(W, source, { ["reactor.dumpChest"] = "minecraft:chest_0",
    ["reactor.coolantTank"] = "create:fluid_tank_0", ["reactor.demandMode"] = true })
  P.tick() P.tick()
  eq(P.getTelemetry().energy.input, 3000) eq(P.getTelemetry().energy.output, 1200)
  local s = P.screen(51, 19)
  has(s, "In/Out   3.0k / 1.2k J/t") has(s, "Energy  produced 3.0k J/t  used 1.2k J/t")
  matrix.stored = 9.7e6
  P.tick() P.tick(6) -- full, then full for longer than energyIdleAfter
  eq(P.getLatch().kind, "idle", "idles when full: " .. tostring(P.getLatch().reason))
  matrix.stored = 2e6
  P.tick()
  eq(P.state.mode, "WAITING", "restarts when low")
end)

---------------------------------------------------------------- Buttons

test("buttons: AUTO and DEMAND wait for the next safety check", function()
  local W, P = world({ tank = 50000 })
  P.tick()
  P.ACTIONS.a() P.ACTIONS.d()
  eq(P.state.autoEnabled, true, "auto before check") eq(P.state.demandMode, false, "demand before check")
  P.check()
  eq(P.state.autoEnabled, false, "auto after check") eq(P.state.demandMode, true, "demand after check")
  eq(W.settings["reactor.autoRestart"], false, "saved")
end)

test("buttons: STOP during refuelling keeps it shut down", function()
  local W, P = world({ tank = 50000 })
  P.tick()
  W.heat = 240
  P.tick()
  W.heat = 10
  P.tick() -- cool: the restart delay starts
  eq(P.state.mode, "TRIPPED", "tripped")
  local chest, stopped = W.peripherals["minecraft:chest_0"], false
  chest.onPush = function()
    if not stopped then stopped = true P.ACTIONS.s() end
  end
  P.tick(16)
  eq(stopped, true, "STOP pressed while refuelling")
  eq(P.state.mode, "TRIPPED") eq(P.getLatch().kind, "manual")
  chest.onPush = nil
  P.tick()
  eq(W.peripherals["createnuclear:reactor_input_0"].count(URANIUM), 0, "fuel removed again")
end)

---------------------------------------------------------------- Unchanged behaviour

test("SU demand mode still idles and retries without a cube", function()
  local W, P = world({ tank = 50000, settings = { ["reactor.demandMode"] = true } })
  W.peripherals.gauge = { types = { Create_Stressometer = true }, methods = {
    getStress = function() return 10 end, getStressCapacity = function() return 1000 end } }
  P.tick() P.tick()
  P.tick(30) P.tick(31)
  eq(P.getLatch().kind, "idle") eq(P.getLatch().reason, "Low SU demand")
  P.tick()
  has(P.state.note, "Low demand - next try in")
  P.tick(301)
  has(P.log[#P.log], "Restarted to check demand")
  has(P.screen(51, 19), "SU ")
end)

test("overheat still trips and too many restarts need a person", function()
  local W, P = world({ tank = 50000 })
  for _ = 1, 4 do
    P.tick()
    W.heat = 240
    P.tick()
    eq(P.state.mode, "TRIPPED")
    W.heat = 10
    P.tick() P.tick(16)
  end
  eq(P.state.note, "Too many restarts - press START")
end)

test("manual STOP with AUTO off reports fuel removed", function()
  local W, P = world({ tank = 50000 })
  P.tick() P.ACTIONS.a() P.ACTIONS.s() P.tick()
  eq(P.state.note, "Fuel removed - press START")
end)

print(("%d passed, %d failed"):format(passed, failed))
return failed

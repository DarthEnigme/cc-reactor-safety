---------------------------------------------------------------- Start

setMode("WAITING", "Starting")
loadLog()
if badEnergyLevels then event("Energy levels invalid, using 95% / 30%") end
loadLatch()
local ok, err = pcall(parallel.waitForAny, safetyLoop, telemetryLoop, screenLoop,
  refillLoop, alertLoop, updateLoop, inputLoop)
pcall(redstone.setOutput, CONFIG.permitSide, false)
pcall(redstone.setOutput, CONFIG.alarmSide, true)
term.setBackgroundColor(colors.black)
term.clear()
term.setCursorPos(1, 1)
if not ok then printError(err) end
print("Reactor protection is OFF. Run reboot to restart it.")

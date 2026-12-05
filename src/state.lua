---------------------------------------------------------------- Shared state

local LATCH = ".reactor_tripped"
local CONTROLLER = "createnuclear:reactor_controller"
local MAX_BAD_READS = 3
local LOG_FILE, LOG_LINES = "reactor_log.txt", 100
local UPDATE_MARKER = "-- Create: Nuclear safety controller"

-- mode: WAITING (cannot protect yet), ARMED, or TRIPPED (latched)
local state = {
  mode = "WAITING", reason = "Starting", badReads = 0, note = "",
  autoEnabled = settings.get("reactor.autoRestart", true),
  demandMode = settings.get("reactor.demandMode", false),
  fuelCleared = false, restartRequested = false, resetRequested = false,
  lowReads = 0, page = "main",
}
-- Saved to disk while tripped, so a reboot cannot lose it.
local latch = { reason = "", kind = "manual", origins = {} }
-- How each kind of shutdown behaves. auto: who may restart it without a person.
--   "guarded": AUTO, after restartDelay, counted, and only with coolant monitored
--   "demand":  demand mode, when power is wanted again
local KINDS = {
  fault  = { alarm = true,  prefix = "SHUT DOWN: ", auto = "guarded" },
  manual = { alarm = true,  prefix = "SHUT DOWN: " },
  idle   = { alarm = false, prefix = "Idle: ", auto = "demand", style = "IDLE" },
}
local function latchKind() return KINDS[latch.kind] end
local inputTypes = settings.get("reactor.inputTypes", {}) -- Rod Input -> rod it holds
local log, alerts = {}, {}
local restarts = settings.get("reactor.restarts", {})
-- History of heat (share of the limit), SU { used, produced }, the energy storage's net
-- rate (J/s) and, when it reports them, its { used = output, produced = input } (J/t).
local telemetry, history, suHistory, energyHistory, flowHistory = {}, {}, {}, {}, {}

-- pcall that still lets Ctrl+T stop the program.
local function try(fn, ...)
  local result = table.pack(pcall(fn, ...))
  if not result[1] and result[2] == "Terminated" then error("Terminated", 0) end
  return table.unpack(result, 1, result.n)
end

local function now() return os.epoch("utc") / 1000 end


---------------------------------------------------------------- Demand

-- Where demand mode looks. idleReason(t): why power is not wanted now, or nil.
-- wakeBlocked(t): why the idle reactor must stay idle; or nil, and why it may restart.
local suDemand = {
  idleAfter = CONFIG.idleAfter,
  idleReason = function(t)
    if t.capacity and t.capacity > 0 and t.stress <= t.capacity * CONFIG.idleBelow then
      return "Low SU demand"
    end
  end,
  -- SU cannot be measured while the reactor is off, so try again after a while.
  wakeBlocked = function()
    local left = CONFIG.idleRetry - (now() - (latch.since or 0))
    if left > 0 then return ("Low demand - next try in %ds"):format(math.ceil(left)) end
    return nil, "to check demand"
  end,
}

-- Hysteresis: full at energyIdleAt, empty enough at energyWakeAt. Unreadable storage
-- changes nothing.
local energyDemand = {
  idleAfter = CONFIG.energyIdleAfter,
  idleReason = function(t)
    if t.energy and t.energy.fraction >= CONFIG.energyIdleAt then
      return "Energy store full: " .. percent(t.energy.fraction)
    end
  end,
  wakeBlocked = function(t)
    if not t.energy then return "Energy storage unreadable - staying idle" end
    if t.energy.fraction > CONFIG.energyWakeAt then
      return ("Energy %s, restart at %s"):format(percent(t.energy.fraction), percent(CONFIG.energyWakeAt))
    end
    return nil, "at " .. percent(t.energy.fraction) .. " charge"
  end,
}

-- Energy storage takes over from SU once there is some.
local function demandSource() return #CONFIG.energyStores > 0 and energyDemand or suDemand end

local function checkDemand(t)
  local reason = state.demandMode and state.mode == "ARMED"
    and not redstone.getInput(CONFIG.demandSide) and demandSource().idleReason(t)
  state.idleSince = reason and (state.idleSince or os.clock()) or nil
  if reason and os.clock() - state.idleSince >= demandSource().idleAfter then trip(reason, "idle") end
end

-- For an idle shutdown: why it must stay idle; or nil, and why it may restart.
local function demandBlocked()
  if not state.demandMode then return nil, "with demand mode off" end
  if redstone.getInput(CONFIG.demandSide) then return nil, "on request" end
  return demandSource().wakeBlocked(telemetry)
end


---------------------------------------------------------------- Latch

local function setMode(mode, reason)
  state.mode, state.reason = mode, reason
  redstone.setOutput(CONFIG.permitSide, mode == "ARMED")
  redstone.setOutput(CONFIG.alarmSide, mode == "TRIPPED" and latchKind().alarm)
end

local function saveLatch()
  try(function()
    local f = fs.open(LATCH, "w")
    f.write(textutils.serialize(latch))
    f.close()
  end)
end

local function enterTripped()
  state.fuelCleared, state.note, state.goodSince = false, "Removing fuel", nil
  state.restartRequested, state.resetRequested = false, false
  setMode("TRIPPED", latch.reason) -- cuts the feed before ejecting
end

local function trip(reason, kind)
  if state.mode == "TRIPPED" then
    -- Only a manual stop changes an existing shutdown: it cancels a pending restart.
    if kind ~= "manual" then return end
    latch.reason, latch.kind = reason, kind
    state.restartRequested, state.resetRequested = false, false
    setMode("TRIPPED", reason)
  else
    latch = { reason = reason, kind = kind, since = now(), origins = {} }
    enterTripped()
  end
  saveLatch()
  event(KINDS[kind].prefix .. reason)
end

local function loadLatch()
  if not fs.exists(LATCH) then return end
  local f = fs.open(LATCH, "r")
  local text = f.readAll()
  f.close()
  local saved = textutils.unserialize(text)
  -- Anything unreadable (or from an older version) needs a person to restart it.
  latch = type(saved) == "table" and type(saved.origins) == "table" and saved
    or { reason = text, origins = {} }
  if not KINDS[latch.kind] then latch.kind = "manual" end
  enterTripped()
end


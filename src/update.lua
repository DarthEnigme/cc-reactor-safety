---------------------------------------------------------------- Update

local function safeToUpdate() return state.mode == "TRIPPED" and state.fuelCleared end

local function update()
  if not http then error("HTTP is disabled on this server", 0) end
  local response, err = http.get({ url = CONFIG.updateUrl .. "?t=" .. os.epoch("utc"), timeout = 15 })
  if not response then error("Download failed: " .. tostring(err), 0) end
  local code = response.readAll()
  response.close()
  if code:sub(1, #UPDATE_MARKER) ~= UPDATE_MARKER then error("Download is not this program", 0) end
  local compiled, problem = load(code, "update", "t", {})
  if not compiled then error("Download is broken: " .. tostring(problem), 0) end

  local program = shell.getRunningProgram()
  local current = fs.open(program, "r")
  local same = current.readAll() == code
  current.close()
  if same then return "Already up to date" end

  local f = fs.open("startup.new", "w")
  f.write(code)
  f.close()
  if not safeToUpdate() then error("Shut the reactor down first", 0) end
  fs.delete("startup.old")
  fs.move(program, "startup.old")
  fs.move("startup.new", program)
  event("Updated from GitHub")
  os.reboot() -- the shutdown is saved, so it comes back TRIPPED
end

local function updateLoop()
  while true do
    if state.updateRequested then
      state.updateRequested = false
      if safeToUpdate() then
        state.updateNote, state.updateNoteUntil = "Downloading update", nil
        local ok, result = try(update)
        state.updateNote = ok and result or ("Update: " .. tostring(result))
      else
        state.updateNote = "Update: press STOP first"
      end
      state.updateNoteUntil = os.clock() + 8
    end
    sleep(0.5)
  end
end


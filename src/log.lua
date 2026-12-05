---------------------------------------------------------------- Log

local function event(text)
  log[#log + 1] = os.date("%d %b %H:%M ") .. text
  while #log > LOG_LINES do table.remove(log, 1) end
  alerts[#alerts + 1] = text
  while #alerts > 10 do table.remove(alerts, 1) end
  try(function()
    local f = fs.open(LOG_FILE, "w")
    f.write(table.concat(log, "\n"))
    f.close()
  end)
end

local function loadLog()
  if not fs.exists(LOG_FILE) then return end
  local f = fs.open(LOG_FILE, "r")
  local text = f.readAll()
  f.close()
  for line in text:gmatch("[^\n]+") do log[#log + 1] = line end
end


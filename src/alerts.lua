---------------------------------------------------------------- Alerts

local function sendAlert(text)
  local box = peripheral.find("chat_box")
  if box then try(box.sendMessage, text, { prefix = "Reactor" }) end
  if CONFIG.webhook and http then
    try(function()
      local response = http.post({
        url = CONFIG.webhook, timeout = 5, headers = { ["Content-Type"] = "application/json" },
        body = textutils.serializeJSON({ content = "[Reactor] " .. text, allowed_mentions = { parse = textutils.empty_json_array } }),
      })
      if response then response.close() end
    end)
  end
end

local function alertLoop()
  while true do
    if #alerts > 0 then sendAlert(table.remove(alerts, 1)) end
    sleep(2) -- the Chat Box has a cooldown
  end
end


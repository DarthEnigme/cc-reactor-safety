---------------------------------------------------------------- Screen

local STYLE = {
  WAITING = { title = "NOT PROTECTED", color = colors.orange },
  ARMED   = { title = "ARMED", color = colors.green },
  TRIPPED = { title = "SHUT DOWN", color = colors.red },
  IDLE    = { title = "IDLE", color = colors.blue },
}
local buttons = {} -- screen name -> list of { x1, x2, y1, y2, action }

local ACTIONS = {
  s = function() trip("Manual shutdown", "manual") end, -- at once: cuts the permit straight away
  r = function() commands[#commands + 1] = "start" end,
  m = function() commands[#commands + 1] = "reset" end,
  a = function() commands[#commands + 1] = "auto" end,
  d = function() commands[#commands + 1] = "demand" end,
  l = function() state.page = state.page == "main" and "log" or "main" end,
  u = function() state.updateRequested = true end,
}

local function drawScreen(name, target)
  local w, h = target.getSize()
  local t = window.create(target, 1, 1, w, h, false) -- buffered: no flicker
  t.setBackgroundColor(colors.black)
  t.clear()

  -- Writes s at x, y, cut to width and to the screen's edge.
  local function text(x, y, s, fg, bg, width)
    if y < 1 or y > h or x < 1 or x > w then return end
    t.setCursorPos(x, y)
    t.setTextColor(fg or colors.white)
    t.setBackgroundColor(bg or colors.black)
    t.write(s:sub(1, math.min(width or w, w - x + 1)))
  end
  local function cell(x, y, color) text(x, y, " ", nil, color) end
  -- A section title on a gray strip: parts are { text, color } pairs.
  local function header(x, y, width, ...)
    text(x, y, (" "):rep(width), nil, colors.gray)
    local at = x + 1
    for _, part in ipairs({ ... }) do
      text(at, y, part[1], part[2] or colors.white, colors.gray, x + width - at)
      at = at + #part[1]
    end
  end
  local function fields(x, y, width, rows)
    for i, row in ipairs(rows) do
      text(x, y + i - 1, row[1], colors.lightGray, nil, width)
      if width > 9 then text(x + 9, y + i - 1, row[2], row[3], nil, width - 9) end
    end
  end

  local style = STYLE[state.mode == "TRIPPED" and latchKind().style or state.mode]
  text(1, 1, (" "):rep(w), nil, style.color)
  text(2, 1, "REACTOR", colors.white, style.color)
  text(math.max(10, w - #style.title), 1, style.title, colors.white, style.color)
  local reasonColor = state.mode == "ARMED" and colors.lime or style.color
  text(2, 2, state.reason or "Operating normally", reasonColor)
  local note, noteColor = statusNote()
  text(2, 3, note, noteColor)

  local buttonHeight = h >= 24 and 3 or 1
  local buttonTop = h - buttonHeight + 1

  local function drawLog()
    local rows = buttonTop - 5
    for i = 0, rows - 1 do
      local line = log[#log - i]
      if line then text(2, 4 + i, line, i == 0 and colors.white or colors.lightGray) end
    end
  end

  -- Newest sample on the right.
  local function heatGraph(x, top, width, rows)
    for i = 0, math.min(#history, width) - 1 do
      local frac = math.max(0, math.min(1, history[#history - i]))
      for r = 0, math.min(rows, math.ceil(rows * frac)) - 1 do
        cell(x + width - 1 - i, top + rows - 1 - r, heatColor(frac))
      end
    end
  end

  -- Used as bars, produced as a green mark above them; scaled to the most of either.
  local function flowGraph(top, height, samples, title, show)
    local width, rows, last = w - 2, height - 1, samples[#samples]
    header(1, top, w, { title .. "  " }, { "produced " .. show(last.produced), colors.lime },
      { "  " }, { "used " .. show(last.used), colors.cyan })
    local scale, first = 1, math.max(1, #samples - width + 1)
    for i = first, #samples do scale = math.max(scale, samples[i].produced, samples[i].used) end
    local bottom = top + rows
    for i = 0, #samples - first do
      local s, x = samples[#samples - i], 1 + width - i
      local used = math.min(rows, math.ceil(rows * s.used / scale)) -- any use shows
      local produced = barRows(s.produced / scale, rows)
      for r = 0, used - 1 do cell(x, bottom - r, suColor(s.used, s.produced)) end
      if produced > used then cell(x, bottom - produced + 1, colors.lime) end
    end
  end
  local function suGraph(top, height) flowGraph(top, height, suHistory, "SU", short) end
  local function energyFlowGraph(top, height) flowGraph(top, height, flowHistory, "Energy", flowText) end

  -- The storage's net rate: charging rises above the line, draining hangs below it.
  local function rateGraph(top, height)
    local width, rows, energy = w - 2, height - 1, telemetry.energy
    header(1, top, w, { "Energy  " }, { rateText(energyHistory[#energyHistory]),
      energyHistory[#energyHistory] < 0 and colors.red or colors.lime }, { "  " .. percent(energy.fraction) })
    local up = math.ceil(rows / 2)
    local zero, down = top + up, rows - up
    local scale, first = 20, math.max(1, #energyHistory - width + 1) -- at least 1 J/t
    for i = first, #energyHistory do scale = math.max(scale, math.abs(energyHistory[i])) end
    text(2, zero, ("_"):rep(width), colors.gray)
    for i = 0, #energyHistory - first do
      local rate, x = energyHistory[#energyHistory - i], 1 + width - i
      for r = 0, barRows(rate / scale, up) - 1 do cell(x, zero - r, colors.lime) end
      for r = 1, barRows(-rate / scale, down) do cell(x, zero + r, colors.red) end
    end
  end

  local function drawMain(bottom)
    local heat, limit = state.heat or 0, state.limit
    local y = 4

    -- Reactor: numbers on the left, a small heat graph on the right.
    local graphW = w >= 40 and math.floor((w - 2) * 0.45) or 0
    local leftW = w - 2 - (graphW > 0 and graphW + 1 or 0)
    header(1, y, w, { "Reactor" })
    local rpm = math.floor(math.max(0, heat) / CONFIG.heatPerRpm)
    fields(2, y + 1, leftW, {
      limit and { "Heat", ("%d / %d Q  %d%%"):format(heat, limit, heat / limit * 100), heatColor(heat / limit) }
        or { "Heat", "no reading", colors.orange },
      { "Shutdown", limit and ("at %d Q"):format(limit * CONFIG.tripAt) or "-", colors.lightGray },
      { "Output", ("~%s SU  %d RPM"):format(short(rpm * CONFIG.suPerRpm), rpm), colors.cyan },
    })
    if graphW > 0 and limit then
      text(w - graphW, y, ("Heat, last %ds"):format(math.min(#history, graphW)), colors.white, colors.gray, graphW)
      heatGraph(w - graphW, y + 1, graphW, 3)
    end
    y = y + 4

    -- Supply and Power side by side when there is room, else one under the other.
    local supply, power = supplyRows(), powerRows()
    local count = telemetry.energy and telemetry.energy.count or 0
    local powerTitle = count > 1 and ("Power (%d stores)"):format(count) or "Power"
    if w >= 44 then
      local half = math.min(math.floor((w - 1) / 2), 24) -- Supply needs less room than Power
      header(1, y, half, { "Supply" })
      header(half + 2, y, w - half - 1, { powerTitle })
      fields(2, y + 1, half - 1, supply)
      fields(half + 3, y + 1, w - half - 3, power)
      y = y + 1 + math.max(#supply, #power)
    else
      header(1, y, w, { "Supply" })
      fields(2, y + 1, w - 2, supply)
      y = y + 1 + #supply
      header(1, y, w, { powerTitle })
      fields(2, y + 1, w - 2, power)
      y = y + 1 + #power
    end

    -- Power graphs share what is left; each needs a title and two rows.
    local graphs = {}
    if telemetry.capacity and #suHistory > 0 then graphs[#graphs + 1] = suGraph end
    local energy = telemetry.energy
    if energy and energy.input and #flowHistory > 0 then
      graphs[#graphs + 1] = energyFlowGraph
    elseif energy and #energyHistory > 0 then
      graphs[#graphs + 1] = rateGraph
    end
    local space = bottom - y + 1
    while #graphs > 0 and math.floor(space / #graphs) < 3 do graphs[#graphs] = nil end
    for i, graph in ipairs(graphs) do
      local each = math.floor(space / #graphs)
      graph(y + (i - 1) * each, i == #graphs and space - (i - 1) * each or each)
    end
  end

  if state.page == "log" then drawLog() else drawMain(buttonTop - 1) end

  local row, tripped = {}, state.mode == "TRIPPED"
  local specs = {
    { "s", "STOP", not tripped or latch.kind ~= "manual", colors.red },
    { "r", "START", tripped, colors.green },
    { "m", "RESET", tripped, colors.orange },
    { "a", "AUTO", state.autoEnabled, colors.blue },
    { "d", "DEMAND", state.demandMode, colors.blue },
    { "l", "LOG", true, colors.purple },
    { "u", "UPDATE", safeToUpdate(), colors.cyan },
  }
  for i, spec in ipairs(specs) do
    local key, label, enabled, color = table.unpack(spec)
    local x1 = math.floor((i - 1) * w / #specs) + 1
    local x2 = math.floor(i * w / #specs) - (i < #specs and 1 or 0) -- one-column gap
    local width = x2 - x1 + 1
    if width > 0 then
      local bg = enabled and color or colors.gray
      for y = buttonTop, h do text(x1, y, (" "):rep(width), nil, bg) end
      local full = label .. " (" .. key:upper() .. ")"
      local shown = (#full <= width and full or label):sub(1, width)
      text(x1 + math.floor((width - #shown) / 2), buttonTop + math.floor(buttonHeight / 2), shown,
        enabled and colors.white or colors.lightGray, bg)
      row[#row + 1] = { x1 = x1, x2 = x2, y1 = buttonTop, y2 = h, action = ACTIONS[key] }
    end
  end
  buttons[name] = row
  t.setVisible(true)
end

-- Display and sound errors must never stop the safety loop.
local function screenLoop()
  local frame = 0
  while true do
    try(drawScreen, "term", term.current())
    for _, name in ipairs(peripheral.getNames()) do
      try(function()
        if peripheral.hasType(name, "monitor") then
          local monitor = peripheral.wrap(name)
          monitor.setTextScale(0.5)
          drawScreen(name, monitor)
        end
      end)
    end
    frame = frame + 1
    if state.mode == "TRIPPED" and latchKind().alarm and frame % 2 == 0 then
      local speaker = peripheral.find("speaker")
      if speaker then try(speaker.playNote, "bit", 3, 18) end
    end
    sleep(0.5)
  end
end

local function click(name, x, y)
  for _, b in ipairs(buttons[name] or {}) do
    if y >= b.y1 and y <= b.y2 and x >= b.x1 and x <= b.x2 then return b.action() end
  end
end

local function inputLoop()
  while true do
    local event, a, x, y = os.pullEvent()
    if event == "char" then
      local action = ACTIONS[a:lower()]
      if action then action() end
    elseif event == "mouse_click" then click("term", x, y)
    elseif event == "monitor_touch" then click(a, x, y) end
  end
end


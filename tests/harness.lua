-- Fake CC: Tweaked world for running startup.lua's functions outside Minecraft.
-- Usage: local W = makeWorld(); local P = loadProgram(W, source, settingsTable)

-- Cobalt (CC's Lua) truncates floats for %d; Lua 5.4 raises. Emulate Cobalt.
local realFormat = string.format
string.format = function(fmt, ...)
  local args, i = table.pack(...), 0
  for spec in fmt:gmatch("%%[-+ #0]*%d*%.?%d*([%a%%])") do
    if spec ~= "%" then
      i = i + 1
      if (spec == "d" or spec == "x") and type(args[i]) == "number" then
        args[i] = math.tointeger(args[i]) or math.floor(args[i])
      end
    end
  end
  return realFormat(fmt, table.unpack(args, 1, args.n))
end

function makeWorld()
  local W = { clock = 0, epoch = 1e12, peripherals = {}, outputs = {}, inputs = {}, files = {},
    settings = {}, saved = {} }

  function W.inventory(name, size)
    local inv = { types = { inventory = true }, slots = {}, size = size or 27 }
    inv.methods = {
      list = function()
        local out = {}
        for s, it in pairs(inv.slots) do out[s] = { name = it.name, count = it.count } end
        return out
      end,
      size = function() return inv.size end,
      pushItems = function(to, slot, limit)
        if inv.onPush then inv.onPush() end -- lets a test act in the middle of a transfer
        local it = inv.slots[slot]
        if not it then return 0 end
        local target = W.peripherals[to]
        local n = math.min(it.count, limit or 64)
        local moved = target.add(it.name, n)
        it.count = it.count - moved
        if it.count == 0 then inv.slots[slot] = nil end
        return moved
      end,
    }
    function inv.add(item, n)
      for s = 1, inv.size do
        local it = inv.slots[s]
        if it and it.name == item and it.count < 64 then
          local m = math.min(n, 64 - it.count)
          it.count = it.count + m
          return m
        end
      end
      for s = 1, inv.size do
        if not inv.slots[s] then
          local m = math.min(n, 64)
          inv.slots[s] = { name = item, count = m }
          return m
        end
      end
      return 0
    end
    function inv.count(item)
      local c = 0
      for _, it in pairs(inv.slots) do if not item or it.name == item then c = c + it.count end end
      return c
    end
    W.peripherals[name] = inv
    return inv
  end

  function W.tank(name, fluid, amount)
    local t = { types = { fluid_storage = true }, fluid = fluid, amount = amount }
    t.methods = { tanks = function()
      if t.amount <= 0 then return {} end
      return { { name = t.fluid, amount = t.amount } }
    end }
    W.peripherals[name] = t
    return t
  end

  -- An Induction Matrix port: like a cube, plus what went in and out last tick (J/t).
  function W.matrix(name, stored, max, input, output)
    local m = W.cube(name, stored, max)
    m.input, m.output = input, output
    m.methods.getLastInput = function() return m.input end
    m.methods.getLastOutput = function() return m.output end
    return m
  end

  function W.cube(name, stored, max)
    local c = { types = { basicEnergyCube = true }, stored = stored, max = max }
    c.methods = {
      getEnergy = function() if c.broken then error("cube broken") end return c.stored end,
      getMaxEnergy = function() return c.max end,
    }
    W.peripherals[name] = c
    return c
  end

  W.heat, W.rodInputs, W.fluidInputs = 0, 2, 1
  W.peripherals.left = { types = { block_reader = true }, methods = {
    getBlockName = function() return "createnuclear:reactor_controller" end,
    getBlockData = function()
      local function n(k) local t = {} for i = 1, k do t[i] = {} end return t end
      return { reactorSize = 5, ReactorInput = n(W.rodInputs), ReactorInputFluid = n(W.fluidInputs),
        items = { id = "createnuclear:reactor_blue_print", components = {
          ["createnuclear:heat"] = W.heat,
          ["createnuclear:reactor_blue_print_data"] = { countCooledRod = 4 } } } }
    end } }
  return W
end

local function wrap(W, name)
  local p = W.peripherals[name]
  if not p then return nil end
  local obj = {}
  for k, f in pairs(p.methods) do obj[k] = f end
  return obj
end

function makeEnv(W, userSettings)
  -- Strict: reading an unknown global is an error, so a function that uses a local
  -- defined further down (and so gets a nil global) fails the tests.
  local OPTIONAL = { mekanismEnergyHelper = true } -- globals that may be absent in-game
  local env = setmetatable({}, { __index = function(_, k)
    local v = _G[k]
    if v == nil and not OPTIONAL[k] then error("unknown global: " .. tostring(k), 2) end
    return v
  end })
  for k, v in pairs(userSettings or {}) do W.settings[k] = v end
  local names = function()
    local out = {}
    for n in pairs(W.peripherals) do out[#out + 1] = n end
    table.sort(out)
    return out
  end
  env.peripheral = {
    getNames = names,
    isPresent = function(n) return W.peripherals[n] ~= nil end,
    hasType = function(n, t) local p = W.peripherals[n] return p and p.types[t] or false end,
    call = function(n, m, ...)
      local p = W.peripherals[n]
      if not p then error("No peripheral " .. tostring(n)) end
      return p.methods[m](...)
    end,
    wrap = function(n) return wrap(W, n) end,
    getMethods = function(n)
      local p, out = W.peripherals[n], {}
      if not p then return nil end
      for m in pairs(p.methods) do out[#out + 1] = m end
      return out
    end,
    find = function(t)
      for _, n in ipairs(names()) do if W.peripherals[n].types[t] then return wrap(W, n) end end
    end,
  }
  env.settings = {
    get = function(k, d) local v = W.settings[k] if v == nil then return d end return v end,
    set = function(k, v) W.settings[k] = v end,
    save = function() end,
  }
  env.redstone = {
    setOutput = function(s, v) W.outputs[s] = v end,
    getInput = function(s) return W.inputs[s] or false end,
  }
  W.store = W.store or {}
  local store = W.store
  env.textutils = {
    serialize = function(t) store[#store + 1] = t return "SER" .. #store end,
    unserialize = function(s) return store[tonumber(s:match("^SER(%d+)$") or -1)] end,
  }
  env.fs = {
    exists = function(p) return W.files[p] ~= nil end,
    delete = function(p) W.files[p] = nil end,
    move = function(a, b) W.files[b], W.files[a] = W.files[a], nil end,
    open = function(p, mode)
      if mode == "w" then
        local buf = {}
        return { write = function(s) buf[#buf + 1] = s end,
          close = function() W.files[p] = table.concat(buf) end }
      end
      return { readAll = function() return W.files[p] end, close = function() end }
    end,
  }
  env.os = setmetatable({
    clock = function() return W.clock end,
    epoch = function() return W.epoch end,
    reboot = function() error("REBOOT") end,
  }, { __index = os })
  env.sleep = function() error("SLEEP", 0) end
  env.parallel = { waitForAll = function(...) for _, f in ipairs({ ... }) do f() end end }
  env.colors = setmetatable({}, { __index = function(_, k) return k end })
  local function screen(w, h)
    local s = { lines = {}, bg = {} }
    local cx, cy, bg = 1, 1, "black"
    s.getSize = function() return w, h end
    s.setBackgroundColor, s.setTextColor = function(c) bg = c end, function() end
    s.clear = function()
      for y = 1, h do s.lines[y], s.bg[y] = (" "):rep(w), {} end
    end
    s.clear()
    s.setCursorPos = function(x, y) cx, cy = x, y end
    s.write = function(t)
      local l = s.lines[cy]
      if l then
        s.lines[cy] = (l:sub(1, cx - 1) .. t .. l:sub(cx + #t)):sub(1, w)
        for i = 0, #t - 1 do s.bg[cy][cx + i] = bg end
      end
      cx = cx + #t
    end
    -- Text, with colored blank cells shown as symbols so graphs are visible.
    local GLYPH = { cyan = "#", lime = "+", red = "-", orange = "o", yellow = "=" }
    s.render = function()
      local out = {}
      for y = 1, h do
        local row = {}
        for x = 1, w do
          local ch = s.lines[y]:sub(x, x)
          row[x] = ch == " " and GLYPH[s.bg[y][x]] or ch
        end
        out[y] = table.concat(row)
      end
      return table.concat(out, "\n")
    end
    s.setVisible = function() end
    return s
  end
  env.window = { create = function(_, _, _, w, h) local s = screen(w, h) W.lastScreen = s return s end }
  env.term = { current = function() return screen(51, 19) end }
  env.makeScreen = screen
  return env
end

-- Loads startup.lua without its start-up section and returns its local functions.
function loadProgram(W, source, userSettings)
  local body = source:match("^(.-)%-+ Start\n")
  assert(body, "no Start section")
  body = body .. [[
setMode("WAITING", "Starting")
loadLatch()
return {
  check = check, telemetryLoop = telemetryLoop, drawScreen = drawScreen, ACTIONS = ACTIONS,
  state = state, CONFIG = CONFIG, getLatch = function() return latch end,
  getTelemetry = function() return telemetry end, log = log,
}]]
  local env = makeEnv(W, userSettings)
  local chunk = assert(load(body, "=startup.lua", "t", env))
  local P = chunk()
  P.env = env
  -- One pass of a loop that ends in sleep().
  function P.once(loop)
    local ok, err = pcall(loop)
    if not ok and err ~= "SLEEP" then error(err, 0) end
  end
  function P.tick(seconds)
    W.clock, W.epoch = W.clock + (seconds or 1), W.epoch + (seconds or 1) * 1000
    P.once(P.telemetryLoop)
    P.check()
  end
  function P.screen(w, h)
    P.drawScreen("t", P.env.makeScreen(w, h))
    return W.lastScreen.render()
  end
  return P
end

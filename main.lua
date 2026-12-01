-- Ports demo: Port A I2C, M5-Bus ADC / PWM / GPIO edges, the debug UART and
-- SPI, one button or key each, plus the M6 port self-check (palette).
--   S scans Port A, A reads the ADC (G picks the pin), P PWM on/off (F frequency, +/- duty),
--   O UART monitor on/off, W watches bus.G2 for presses, I probes SPI, X releases everything
local ui    = require "tb.ui"
local i2c   = require "tb.i2c"
local gpio  = require "tb.gpio"
local adc   = require "tb.adc"
local pwm   = require "tb.pwm"
local uart  = require "tb.uart"
local spi   = require "tb.spi"
local timer = require "tb.timer"
local check = require "selfcheck"

local ADC_PINS  = { "bus.G16", "bus.G17", "bus.G51", "bus.G52", "ext.G49" }
local PWM_FREQS = { 500, 1000, 2000, 5000, 10000 }
local adc_idx, freq_idx = 1, 2
local s = ui.state{ table = "", status = "", log = {} }
local pwm_ch, duty, watch, presses = nil, 0.5, nil, 0
local monitor
local compact = false
local last_mv, last_scan = nil, nil

local function khz(hz) return hz >= 1000 and (hz // 1000) .. " kHz" or hz .. " Hz" end
local function short(pin) return compact and pin:gsub("^%a+%.", "") or pin end

-- The state table (mono): one aligned row per port function.
local function update_status()
  local pct = math.floor(duty * 100 + 0.5)
  local rows
  if compact then
    rows = {
      string.format("I2C   PA   %s", last_scan or "not scanned"),
      string.format("ADC   %-4s %s", short(ADC_PINS[adc_idx]), last_mv and (last_mv .. " mV") or "-"),
      string.format("PWM   G17  %-3s %s %d%%", pwm_ch and "on" or "off", khz(PWM_FREQS[freq_idx]), pct),
      string.format("Watch G2   %-3s %d", watch and "on" or "off", presses),
      string.format("UART  G6/7 %s", monitor and "on" or "off"),
    }
  else
    rows = {
      string.format("I2C    Port A    %s", last_scan or "not scanned"),
      string.format("ADC    %-8s  %s", ADC_PINS[adc_idx], last_mv and (last_mv .. " mV") or "not read"),
      string.format("PWM    bus.G17   %-3s  %s, duty %d%%", pwm_ch and "on" or "off", khz(PWM_FREQS[freq_idx]), pct),
      string.format("Watch  bus.G2    %-3s  %d press%s", watch and "on" or "off", presses, presses == 1 and "" or "es"),
      string.format("UART   debug     %-3s  115200 8N1, RX on bus.G7", monitor and "on" or "off"),
    }
  end
  s.table = table.concat(rows, "\n")
end

-- The log is rebuilt at most 4 times a second (a chatty UART can't flood the UI).
local log_lines, log_dirty, log_tmr = {}, false, nil
local EMPTY_LOG = {}
local function log_flush()
  log_tmr = nil
  if log_dirty then log_dirty = false s.log = #log_lines > 0 and log_lines or EMPTY_LOG end
end
local function log(line)
  table.insert(log_lines, 1, os.date("%H:%M:%S  ") .. line)
  if #log_lines > 150 then table.remove(log_lines) end
  log_dirty = true
  if not log_tmr then log_tmr = timer.after(250, log_flush) end
end
local function status(t) s.status = t or "" end

local function hex(t)
  local out = {}
  for i, v in ipairs(t) do out[i] = string.format("0x%02X", v) end
  return table.concat(out, " ")
end

local function scan()
  local found, err = i2c.scan("porta")
  if not found then log("Port A scan: " .. tostring(err)) status("Scan failed: " .. tostring(err)) return end
  last_scan = #found == 0 and "no devices" or hex(found)
  log(#found == 0 and "Port A: no devices" or ("Port A: " .. hex(found)))
  status(string.format("Port A scanned: %d device%s", #found, #found == 1 and "" or "s"))
  update_status()
end

local function read_adc()
  local pin = ADC_PINS[adc_idx]
  local mv, raw = adc.read(pin, 16)
  last_mv = mv
  log(mv and string.format("%s: %d mV (raw %d)", pin, mv, raw) or ("ADC " .. pin .. ": " .. tostring(raw)))
  update_status()
end

local function toggle_pwm()
  if pwm_ch then
    pwm_ch:close()
    pwm_ch = nil
    log("PWM off")
  else
    local hz = PWM_FREQS[freq_idx]
    local ok, ch = pcall(pwm.open, "bus.G17", hz, duty)
    if not ok then status("PWM: " .. tostring(ch):gsub("^.-:%d+: ", "")) return end
    pwm_ch = ch
    log(string.format("PWM on bus.G17: %s, duty %d%%", khz(hz), math.floor(duty * 100 + 0.5)))
  end
  update_status()
end

local function set_duty(d)
  duty = math.max(0, math.min(1, d))
  if pwm_ch then pwm_ch:duty(duty) end
  log(string.format("PWM duty %d%%", math.floor(duty * 100 + 0.5)))
  update_status()
end

local function cycle_freq()
  freq_idx = freq_idx % #PWM_FREQS + 1
  if pwm_ch then pwm_ch:freq(PWM_FREQS[freq_idx]) end
  log("PWM frequency " .. khz(PWM_FREQS[freq_idx]))
  update_status()
end

local function toggle_monitor()
  if monitor then
    monitor:close()
    monitor = nil
    log("UART monitor off")
    update_status()
    return
  end
  local ok, m = pcall(uart.open, "debug", { baud = 115200 })
  if not ok then status("UART: " .. tostring(m):gsub("^.-:%d+: ", "")) return end
  monitor = m
  monitor:on_line(function(n, line)
    print("PORTDEMO rx " .. line)
    log("rx: " .. line)
  end)
  log("UART monitor on bus.G7 (RX), 115200 8N1")
  update_status()
end

local function toggle_watch()
  if watch then
    watch:close()
    watch = nil
    log("Stopped watching bus.G2")
    update_status()
    return
  end
  watch = gpio.open("bus.G2", { pull = "up", edge = "falling", debounce = 10 }, function(level)
    presses = presses + 1
    log("bus.G2 pressed (" .. presses .. ")")
    update_status()
  end)
  log("Watching bus.G2: connect it to GND")
  update_status()
end

local function test_spi()
  local ok, d = pcall(spi.open, "bus", { cs = "bus.G45", mode = 0, hz = 1000000 })
  if not ok or not d then log("SPI open failed: " .. tostring(d)) return end
  local r = d:transfer{ 0x9F, 0x00, 0x00, 0x00 }
  d:close()
  log(r and ("SPI JEDEC ID (CS bus.G45): " .. hex(r)) or "SPI transfer failed")
end

local function release_all()
  if pwm_ch then pwm_ch:close(); pwm_ch = nil end
  if watch then watch:close(); watch = nil end
  if monitor then monitor:close(); monitor = nil end
  log("Released every port handle")
  update_status()
end

-- Buttons and keys: a refused permission or a busy pin is a status line, not a crash.
local function safe(fn)
  return function(...)
    local ok, err = pcall(fn, ...)
    if not ok then status((tostring(err):gsub("^.-:%d+: ", ""))) end
  end
end
scan, read_adc, toggle_pwm, toggle_monitor, toggle_watch, test_spi, cycle_freq =
  safe(scan), safe(read_adc), safe(toggle_pwm), safe(toggle_monitor), safe(toggle_watch), safe(test_spi), safe(cycle_freq)

local function on_resize(w, width, height)
  w:find("log"):hide(height < 320)   -- an overlay corner: the table and the buttons
  -- Short labels below ~900 px (the four buttons need that much); the
  -- table goes short in a split pane.
  local short_labels = width < 900
  for id, l in pairs{ b_scan = { "Scan Port A", "Scan" }, b_adc = { "Read ADC", "ADC" },
                      b_pwm = { "PWM on/off", "PWM" }, b_uart = { "UART monitor", "UART" } } do
    w:find(id):set_text(short_labels and l[2] or l[1])
  end
  local c = width < 720
  if c == compact then return end
  compact = c
  update_status()
end
local win = ui.window{
  title = "Ports demo",
  on_resize = on_resize,
  ui.column{ grow = 1,
    ui.text{ s.bind.table, style = "mono" },
    ui.row{
      ui.button{ "Scan Port A", id = "b_scan", key = "s", on_press = scan },
      ui.button{ "Read ADC", id = "b_adc", key = "a", on_press = read_adc },
      ui.button{ "PWM on/off", id = "b_pwm", key = "p", on_press = toggle_pwm },
      ui.button{ "UART monitor", id = "b_uart", key = "o", on_press = toggle_monitor },
    },
    ui.list{ items = s.bind.log, id = "log", grow = 1, empty = "Nothing is opened until you press a button" },
    ui.text{ s.bind.status, style = "small" },
  },
}
win:command{ id = "adc_pin", title = "Next ADC pin", keys = "g", fn = function()
  adc_idx = adc_idx % #ADC_PINS + 1
  read_adc()
end }
win:command{ id = "freq", title = "Next PWM frequency", keys = "f", fn = cycle_freq }
win:command{ id = "duty_up", title = "PWM duty +10%", keys = "+", fn = function() set_duty(duty + 0.1) end }
win:command{ id = "duty_dn", title = "PWM duty -10%", keys = "-", fn = function() set_duty(duty - 0.1) end }
win:command{ id = "watch", title = "Watch bus.G2 for presses", keys = "w", fn = toggle_watch }
win:command{ id = "spi", title = "Probe SPI (JEDEC ID)", keys = "i", fn = test_spi }
win:command{ id = "release", title = "Release all", keys = "x", fn = release_all }
win:command{ id = "clear", title = "Clear log", keys = "Ctrl+K", fn = function()
  log_lines, log_dirty = {}, false
  s.log = EMPTY_LOG
end }

-- ---- self-check (M6: Port A I2C, M5-Bus GPIO/ADC/PWM, UART, SPI) ----------------------------

local function selfcheck()
  release_all()
  local found = {}
  return check.run{
    { "porta_i2c_open", function()
        local d = i2c.open("porta", 0x44, { speed = 100000 })
        local dup, msg = check.refused("already open", i2c.open, "porta", 0x44)
        d:close()
        local again = i2c.open("porta", 0x44)
        again:close()
        if not dup then return "FAIL", "duplicate open not refused: " .. msg end
        return "PASS", "open, duplicate refused, close, reopen"
      end },
    { "porta_i2c_scan", function()
        local list, err = i2c.scan("porta")
        if not list then return "FAIL", err end
        found = list
        return "PASS", #list == 0 and "bus idle, no devices" or ("found " .. hex(list))
      end },
    { "porta_i2c_module", function()
        if #found == 0 then return "SKIP", "no Grove module on Port A" end
        local d = i2c.open("porta", found[1])
        local r, err = d:read(1)
        d:close()
        if not r then return "FAIL", string.format("0x%02x: %s", found[1], err) end
        return "PASS", string.format("0x%02x read 0x%02x", found[1], r[1])
      end },
    { "sys_i2c_reserved", function()
        local ok, msg = check.refused("reserved", i2c.open, "sys", 0x68)
        return ok and "PASS" or "FAIL", ok and "IMU address refused" or msg
      end },
    { "bus_gpio_out", function()
        local p = gpio.open("bus.G2", { mode = "out", value = 1 })
        local a = p:read()
        p:write(0)
        local b = p:read()
        p:close()
        if a ~= 1 or b ~= 0 then return "FAIL", string.format("read back %d, %d", a, b) end
        return "PASS", "bus.G2 driven 1 then 0"
      end },
    { "bus_gpio_pull", function()
        local p = gpio.open("bus.G3", { pull = "up" })
        local up = p:read()
        p:close()
        p = gpio.open("bus.G3", { pull = "down" })
        local down = p:read()
        p:close()
        if up ~= 1 or down ~= 0 then
          return "FAIL", string.format("pull-up read %d, pull-down %d (something attached?)", up, down)
        end
        return "PASS", "bus.G3 pull-up 1, pull-down 0"
      end },
    { "bus_gpio_edge", function()
        local seen = {}
        local p = gpio.open("bus.G4", { mode = "od", pull = "up", value = 1, edge = "both", debounce = 2 },
          function(level) seen[#seen + 1] = level end)
        timer.sleep(30)
        p:write(0)
        timer.sleep(60)
        p:write(1)
        timer.sleep(60)
        p:close()
        if #seen ~= 2 or seen[1] ~= 0 or seen[2] ~= 1 then
          return "FAIL", "callbacks: " .. table.concat(seen, ",")
        end
        return "PASS", "2 edge callbacks (0 then 1) on bus.G4"
      end },
    { "bus_gpio_loopback", function() return "SKIP", "needs a jumper from bus.G2 to bus.G3" end },
    { "strapping_warning", function()
        local p, warn = gpio.open("bus.G37")
        p:close()
        if not warn then return "FAIL", "no warning for G37" end
        return "PASS", warn
      end },
    { "bus_adc", function()
        local mv, raw = adc.read("bus.G16", 16)
        if not mv then return "FAIL", raw end
        if mv < 0 or mv > 3300 then return "FAIL", mv .. " mV out of range" end
        local ok = check.refused("no ADC", adc.read, "bus.G2")
        if not ok then return "FAIL", "bus.G2 (no ADC) not refused" end
        return "PASS", string.format("bus.G16 floating at %d mV (raw %d)", mv, raw)
      end },
    { "bus_pwm", function()
        local p = pwm.open("bus.G17", 1000, 0.5)
        p:duty(0.25)
        p:freq(2000)
        local hz, d = p:freq(), p:duty()
        local q = pwm.open("bus.G45", { freq = 2000, duty = 0.75 })
        q:close()
        p:close()
        if hz ~= 2000 or math.abs(d - 0.25) > 1e-6 then return "FAIL", string.format("%d Hz %.2f", hz, d) end
        return "PASS", "bus.G17 1 kHz 50% -> 2 kHz 25%, second channel on bus.G45"
      end },
    { "bus_pwm_measure", function() return "SKIP", "needs a jumper to an input to measure the duty" end },
    { "uart_debug", function()
        local u = uart.open("debug", { baud = 115200 })
        local n = u:write("tab5os selfcheck\n")
        local got = u:read(64, 200)
        u:close()
        if n ~= 17 then return "FAIL", "wrote " .. tostring(n) end
        return "PASS", string.format("open 115200 8N1, wrote %d, read %d (nothing attached)", n, #got)
      end },
    { "uart_loopback", function() return "SKIP", "needs a jumper from bus.G6 (TX) to bus.G7 (RX)" end },
    { "spi_bus", function()
        local d = spi.open("bus", { cs = "bus.G45", mode = 0, hz = 1000000 })
        local r = d:transfer{ 0x9F, 0, 0, 0 }
        local big = d:transfer(string.rep("\0", 256))
        d:close()
        if not r or #r ~= 4 or not big or #big ~= 256 then return "FAIL", "short transfer" end
        return "PASS", string.format("4 + 256 bytes clocked, MISO idle 0x%02x", r[2])
      end },
    { "spi_device", function() return "SKIP", "no SPI module on the M5-Bus" end },
    { "pins_released", function()
        local busy = {}
        for _, name in ipairs{ "bus.G2", "bus.G3", "bus.G4", "bus.G16", "bus.G17", "bus.G37", "bus.G45",
                               "bus.G6", "bus.G7", "porta.G53", "porta.G54" } do
          local st = gpio.info(name).state
          if st ~= "free" then busy[#busy + 1] = name .. "=" .. st end
        end
        if #busy > 0 then return "FAIL", table.concat(busy, " ") end
        return "PASS", "every pin used is free again"
      end },
  }
end

function on_command(id)
  if id == "selfcheck" then
    status("Self-check running...")
    local ok, n = selfcheck()
    status(string.format("Self-check %s: %d pass, %d skip, %d fail", ok and "passed" or "FAILED",
                         n.PASS, n.SKIP, n.FAIL))
    log(s.status)
  elseif id == "scan" then
    scan()
  elseif id == "monitor" then
    toggle_monitor()
  end
end

update_status()
s.log = EMPTY_LOG

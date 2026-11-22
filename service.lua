-- Started by the gpio:bus.G48:falling trigger (a button from G48 to GND):
-- logs the press and exits. While the service runs it doesn't hold G48, so
-- every press while it's gone starts it again (at most once a second).
local fs = require "tb.fs"

local n = tonumber(fs.read("data:/presses.txt") or "0") or 0
function on_trigger(why)
  n = n + 1
  fs.write("data:/presses.txt", tostring(n))
  print("PORTDEMO trigger " .. why .. " presses=" .. n)
end

-- layout and focus are the same functions the one-shot commands use.
local catalog = layout()
if not (rex.json and rex.json.encode and rex.json.decode and io and io.lines and io.write and io.flush) then
  return catalog
end

local function emit(value)
  io.write(rex.json.encode(value), "\n")
  io.flush()
end

-- Distinguish this live reader from an older CLI returning only its layout.
catalog.imux_focus_connection = true
emit(catalog)
for line in io.lines() do
  -- focus returns its classified failures. Anything raised is a script error,
  -- after which Rust cannot tell whether the select was sent.
  local ok, result = pcall(function() return focus(rex.json.decode(line), nil) end)
  emit(ok and result or {error = tostring(result), outcome = "unknown", uncaught = true})
end

-- layout and focus are the same functions the one-shot commands use.
local catalog = layout()
if not (rex.json and rex.json.encode and rex.json.decode and io and io.lines and io.write and io.flush) then
  return catalog
end

local function emit(value)
  io.write(rex.json.encode(value), "\n")
  io.flush()
end

-- layout() checked this server's host id against the requested one, so focus
-- can check each target with one scoped lookup instead of a bootstrap, and
-- answer as soon as the Mac switched (emit), before focusing.
local conn = { host_id = catalog.host_id, emit = emit }

-- `rex do` never reconnects: once its server connection drops, every call
-- fails with a transport error, and the slot would keep failing each Enter to
-- this host. A classified failure is about the target or the Mac's client, so
-- one cheap call after it tells the two apart. A perform failure with a `code`
-- is the server's own answer and needs no check.
local function connection_lost()
  local ok, status = pcall(rex.call, "server.status", {})
  return not ok or status == nil
end

-- Distinguish this live reader from an older CLI returning only its layout.
catalog.imux_focus_connection = true
emit(catalog)
for line in io.lines() do
  -- focus returns its classified failures. Anything raised is a script error,
  -- after which Rust cannot tell whether the select was sent.
  local ok, result = pcall(function() return focus(rex.json.decode(line), conn) end)
  if not ok or result == nil then
    result = {error = tostring(result), outcome = "unknown", uncaught = true}
  elseif type(result) == "table" and result.error ~= nil and result.code == nil and connection_lost() then
    result.connection_lost = true
  end
  emit(result)
end

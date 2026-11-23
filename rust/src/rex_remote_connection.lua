-- The Enter connection (M-798). Rust puts the marker line
-- `-- imux:enter-connection v1` first and defines `focus` above this wrapper:
-- the same function the one-shot command runs. One connection per remote
-- host, kept across opens. It verifies its host itself, answers pings, and
-- runs one commit per input line. It never bootstraps or attaches every
-- session, so it holds no session while idle; a commit attaches its target
-- only to focus it, and this wrapper detaches it after the reply.
local args = rex.args
if not (rex.json and rex.json.encode and rex.json.decode and io and io.lines and io.write and io.flush) then
  -- An older CLI that cannot stream lines: Rust keeps no connection for it.
  return { imux_enter_legacy = true }
end

local function emit(value)
  io.write(rex.json.encode(value), "\n")
  io.flush()
end

local status, status_error = rex.call("server.status", {})
if not status then error(status_error, 0) end
if type(args) ~= "table" or status.host_id ~= args.host_id then error("The Rex host changed.", 0) end
-- This connection verified the host, so focus checks each target with one
-- scoped lookup instead of a bootstrap, answers as soon as the Mac switched
-- (emit), and attaches the target session only to focus it (conn.attached).
local conn = { host_id = status.host_id, emit = emit, attach_on_demand = true }

-- `rex do` never reconnects: once its server connection drops, every call
-- fails with a transport error, and the slot would keep failing each Enter to
-- this host. A classified failure is about the target or the Mac's client, so
-- one cheap call after it tells the two apart. A perform failure with a `code`
-- is the server's own answer and needs no check.
local function connection_lost()
  local ok, value = pcall(rex.call, "server.status", {})
  return not ok or value == nil
end

emit({ imux_enter_connection = true, host_id = status.host_id })
for line in io.lines() do
  local decoded, request = pcall(rex.json.decode, line)
  if decoded and type(request) == "table" and request.op == "ping" then
    local alive, whoami = pcall(rex.call, "server.whoami", {})
    emit((alive and whoami ~= nil) and { pong = true } or { error = "ping failed" })
  else
    conn.attached = nil
    -- focus returns its classified failures. Anything raised is a script error,
    -- after which Rust cannot tell whether the select was sent.
    local ok, result = decoded, request
    if decoded then ok, result = pcall(focus, request, conn) end
    if not ok or result == nil then
      result = { error = tostring(result), outcome = "unknown", uncaught = true }
    elseif type(result) == "table" and result.error ~= nil and result.code == nil and connection_lost() then
      result.connection_lost = true
    end
    emit(result)
    -- After the reply, so it never delays one. A session left attached would
    -- send all its events to this idle reader, so Rust ends the connection
    -- when the detach fails.
    local detached = true
    if conn.attached then
      local called, value = pcall(rex.call, "session.detach", { session_id = conn.attached })
      detached = called and value ~= nil
    end
    emit({ done = true, detached = detached })
  end
end

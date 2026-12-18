-- imux-local-connection v1
-- The native helper's warm local connection (M-813): one `rex do -e` child
-- that answers one JSON request per line until its stdin closes, or until it
-- has answered a request marked `last`. Rust prepends `snapshot`
-- (rex_snapshot.lua as a function) and `history` (rex_history.lua, loaded
-- once). Test stubs recognise this child by the first line above, so keep it
-- the script's first line.
--
-- A collection subscribes this connection to events (the snapshot's
-- session.attach_all; session methods fail on a connection that has not
-- attached), and the CLI keeps every event it is sent for the rest of its
-- life. session.detach does not end that: on a private server (preview.21) a
-- child that ran session.attach then session.detach on every session grew by
-- the same ~25 MB per 20,000 session-scope events as an attach_all one, while
-- a child that never attached stayed flat. So the helper marks each
-- collection or local jump `last`, and the child exits right after its reply; a fresh
-- spare (handshake only, no subscription) waits for the next open.
if not (rex.json and rex.json.encode and rex.json.decode and io and io.read and io.lines and io.write and io.flush) then
  return "imux-local-oneshot"
end

local function emit(value)
  io.write(rex.json.encode(value), "\n")
  io.flush()
end

-- The handshake carries this child's pid and uid. A spare blocked here
-- returns when the helper exits and its stdin closes.
local handshake = io.read("*l")
if not handshake then return end

-- One `server.whoami` per connection proves a direct local peer: the child
-- pid is fixed for the connection's life (the rule of DISCOVER_CLIENTS).
local instance_id
local ready_ok, ready = pcall(function()
  local pid, uid = handshake:match("^(%d+) (%d+)$")
  if not pid then return { imux_local = 1, ready = false, error = "malformed handshake" } end
  imux_collector_pid, imux_collector_uid = tonumber(pid), tonumber(uid)
  local identity, identity_error = rex.call("server.whoami", {})
  if not identity then return { imux_local = 1, ready = false, error = tostring(identity_error) } end
  local peer = identity.principal
  if not peer or peer.kind ~= "peer" or peer.transport ~= "unix"
      or peer.pid ~= imux_collector_pid or peer.uid ~= imux_collector_uid
      or (peer.path ~= nil and (type(peer.path) ~= "table" or next(peer.path) ~= nil)) then
    return { imux_local = 1, ready = false, not_local = true }
  end
  local status, status_error = rex.call("server.status", {})
  if not status then return { imux_local = 1, ready = false, error = tostring(status_error) } end
  -- The snapshot skips its own whoami on this connection.
  imux_collector_identity = identity
  instance_id = status.instance_id
  return { imux_local = 1, ready = true, instance_id = status.instance_id,
    host_id = status.host_id, exit_empty = status.exit_empty == true }
end)
if not ready_ok then ready = { imux_local = 1, ready = false, error = tostring(ready) } end
emit(ready)
if not ready.ready then return end

local function collect(request)
  -- The collector and the MRU read their arguments from rex.args.
  rex.args = type(request.args) == "table" and request.args or {}
  local reply = {}
  if request.op == "collect_native" then
    -- Fresh on every open: a client that disconnected since is rejected.
    local clients, err = rex.call("client.list", { kinds = { "app" } })
    if not clients then error(err, 0) end
    reply.clients = clients
  end
  reply.snapshot = history.enrich(snapshot())
  return reply
end

-- A state change runs only on the server this connection was proven on.
local function precheck()
  local ok, now = pcall(rex.call, "server.status", {})
  if not ok or type(now) ~= "table" then return { not_run = "status_failed" } end
  if now.instance_id ~= instance_id then return { not_run = "instance_changed" } end
end

local function jump(args)
  local failed = precheck()
  if failed then return failed end
  local result = activate(args)
  if result.selected then history.remember(args.session_id, nil, args.history_origin_session) end
  return result
end

local function call(request)
  if request.kind == "state" then
    local failed = precheck()
    if failed then return failed end
  elseif request.kind ~= "read" then error("unknown call kind", 0) end
  local result, err = rex.call(request.method, type(request.params) == "table" and request.params or {})
  if result == nil then error(err, 0) end
  return { result = result }
end

for line in io.lines() do
  local seq, last
  local ok, reply = pcall(function()
    local request = rex.json.decode(line)
    seq = request.seq
    last = request.last == true
    if request.op == "collect_native" or request.op == "collect" then return collect(request) end
    if request.op == "activate" and last then return jump(request.args) end
    if request.op == "call" then return call(request) end
    error("unknown op " .. tostring(request.op), 0)
  end)
  if not ok then reply = { error = tostring(reply) } end
  reply.seq = seq
  emit(reply)
  -- Even after an in-band error: the request may have subscribed already.
  if last then return end
end

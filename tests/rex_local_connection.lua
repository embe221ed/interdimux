-- The helper's resident local connection (M-813), with no live Rex server.
-- The script is assembled exactly as rust/src/rex_local.rs assembles it.
local root = arg[1] or "."
local function read(path)
  local file = assert(io.open(root .. "/" .. path, "r"))
  local text = file:read("*a"); file:close(); return text
end
local source = table.concat({
  "-- imux-local-connection v1",
  "local function snapshot()", read("rust/src/rex_snapshot.lua"), "end",
  "local history=(function()", read("rust/src/rex_history.lua"), "end)()",
  "local activate=(function()", read("rust/src/rex_activate.lua"), "end)()",
  read("rust/src/rex_local_connection.lua"),
}, "\n")
assert(read("rust/src/rex_local_connection.lua"):sub(1, 27) == "-- imux-local-connection v1",
  "stubs recognise the resident child by its first line")

local saved_io, saved_rex = io, rex
local PID, UID = 4242, 501

-- Runs the script once. `requests` are decoded tables (or raw strings).
local function run(options)
  local server = { instance_id = "instance:1", exit_empty = options.exit_empty or false }
  local calls, seen_args = {}, {}
  local written = {}
  local requests = options.requests or {}
  local read_handshake, lines_called = false, false
  local function count(method) calls[method] = (calls[method] or 0) + 1 end
  rex = {
    args = { from_cli = true },
    json = not options.no_json and {
      encode = function(value) return value end,
      -- Like Rex: undecodable text yields nil rather than raising.
      decode = function(line) if type(line) == "table" then return line end end,
    } or nil,
    call = function(method, params)
      count(method)
      if method == "server.whoami" then
        return { principal = { kind = "peer", transport = "unix", pid = options.peer_pid or PID, uid = UID } }
      elseif method == "server.status" then
        if options.status_fails or server.down then return nil, "server gone" end
        return { instance_id = server.instance_id, host_id = "host:local", exit_empty = server.exit_empty }
      elseif method == "client.list" then
        assert(params.kinds[1] == "app")
        return { clients = { { client_id = "client:mac", connection_state = options.connection } } }
      elseif method == "session.attach" then
        assert(params.session_id == "session:a")
        return { view = { session_id = options.attached or "session:a",
          windows = { { window_id = "window:tab", layers = { { blocks = { { block_id = "block:pane" } } } } } } } }
      elseif method == "client.perform" then
        assert(params.client_id == "client:mac" and params.action == "session.select")
        assert(params.args.session_id == "session:a" and params.args.window_id == options.window)
        if options.perform_error then return nil, options.perform_error end
        return { performed_by = options.performed_by or params.client_id }
      elseif method == "session.attach_all" then
        seen_args[#seen_args + 1] = { scope = params.event_scope, args = rex.args }
        return { sessions = { { session_id = "session:a", label = "a" } } }
      elseif method == "client.action" then
        if options.on_action then options.on_action(server) end
        return { echoed = params }
      end
      return nil, "no handler for method " .. method
    end,
    session = {
      view = function() count("session.view"); return { windows = {} } end,
      focus_block = function(params)
        count("session.focus_block")
        assert(params.session_id == "session:a" and params.block_id == "block:pane")
        return {}
      end,
      focus_window = function(params)
        count("session.focus_window")
        assert(params.session_id == "session:a" and params.window_id == "window:tab")
        return {}
      end,
    },
  }
  io = {
    read = function() read_handshake = true; return options.handshake end,
    lines = function()
      lines_called = true
      local index = 0
      return function()
        index = index + 1
        local request = requests[index]
        if type(request) == "function" then request = request(server) end
        return request
      end
    end,
    write = function(value) written[#written + 1] = value end,
    flush = function() end,
    open = function() return nil end,
  }
  imux_collector_pid, imux_collector_uid, imux_collector_identity = nil, nil, nil
  local chunk = assert(load(source, "=rex_local_connection"))
  local ok, result = pcall(chunk)
  io, rex = saved_io, saved_rex
  assert(ok, tostring(result))
  return { result = result, written = written, calls = calls, seen_args = seen_args,
    read_handshake = read_handshake, lines_called = lines_called }
end

-- A CLI that cannot stream lines returns the capability marker at once.
local legacy = run({ no_json = true, handshake = PID .. " " .. UID })
assert(legacy.result == "imux-local-oneshot" and #legacy.written == 0 and not legacy.read_handshake)

-- The helper exited before the handshake: nothing to do.
local gone = run({ handshake = nil })
assert(#gone.written == 0 and not gone.lines_called and gone.calls["server.whoami"] == nil)

-- Another process's pid (a forwarded or remote peer) is not local.
local foreign = run({ handshake = PID .. " " .. UID, peer_pid = PID + 1 })
assert(#foreign.written == 1 and foreign.written[1].ready == false and foreign.written[1].not_local == true)
assert(not foreign.lines_called and foreign.calls["server.status"] == nil)

local malformed = run({ handshake = "not a pid" })
assert(malformed.written[1].imux_local == 1 and malformed.written[1].ready == false and not malformed.lines_called)
assert(malformed.calls["server.whoami"] == nil)

local unready = run({ handshake = PID .. " " .. UID, status_fails = true })
assert(unready.written[1].ready == false and unready.written[1].error == "server gone" and not unready.lines_called)

-- The full protocol on one connection.
local session = run({
  handshake = PID .. " " .. UID,
  exit_empty = true,
  requests = {
    { seq = 1, op = "collect_native", args = { picker_block_id = "block:picker" } },
    { seq = 2, op = "collect", args = { live_refresh = true } },
    { seq = 3, op = "call", kind = "state", method = "client.action", params = { action = "probe" } },
    -- The server restarted since the handshake: the state call must not run.
    function(server) server.instance_id = "instance:2"
      return { seq = 4, op = "call", kind = "state", method = "client.action", params = {} } end,
    { seq = 5, op = "call", kind = "read", method = "client.action", params = { action = "read" } },
    "not json",
    { seq = 7, op = "call", kind = "read", method = "missing.method", params = {} },
    { seq = 8, op = "bogus" },
    { seq = 9, op = "collect_native" },
  },
})
local w = session.written
assert(#w == 10, tostring(#w))
local ready = w[1]
assert(ready.imux_local == 1 and ready.ready == true and ready.instance_id == "instance:1"
  and ready.host_id == "host:local" and ready.exit_empty == true)
-- open: fresh clients and an enriched snapshot that proves a local peer.
assert(w[2].seq == 1 and w[2].clients.clients[1].client_id == "client:mac")
assert(w[2].snapshot.version == 1 and w[2].snapshot.instance_id == "instance:1"
  and w[2].snapshot.local_host_id == "host:local")
-- Cmd+R: the snapshot only.
assert(w[3].seq == 2 and w[3].clients == nil and w[3].snapshot.version == 1)
-- rex.args is each request's own arguments.
assert(session.seen_args[1].args.picker_block_id == "block:picker" and session.seen_args[1].scope == "session")
assert(session.seen_args[2].args.live_refresh == true and session.seen_args[2].args.picker_block_id == nil
  and session.seen_args[2].scope == "all")
assert(session.seen_args[3].args.from_cli == nil and next(session.seen_args[3].args) == nil)
-- A state call: precheck, then the method.
assert(w[4].seq == 3 and w[4].result.echoed.action == "probe" and w[4].error == nil)
assert(w[5].seq == 4 and w[5].not_run == "instance_changed" and w[5].result == nil)
-- A read call skips the precheck.
assert(w[6].seq == 5 and w[6].result.echoed.action == "read")
-- Errors come back in-band and the loop goes on.
assert(w[7].seq == nil and type(w[7].error) == "string")
assert(w[8].seq == 7 and w[8].error:find("no handler for method missing.method", 1, true))
assert(w[9].seq == 8 and w[9].error:find("unknown op", 1, true))
assert(w[10].seq == 9 and w[10].snapshot.version == 1 and w[10].clients)
-- One whoami per connection; one client.list per open; one status per
-- collection plus the handshake and each state precheck.
assert(session.calls["server.whoami"] == 1, tostring(session.calls["server.whoami"]))
assert(session.calls["client.list"] == 2)
assert(session.calls["client.action"] == 2, "the call after an instance change ran")
assert(session.calls["server.status"] == 1 + 3 + 2, tostring(session.calls["server.status"]))

-- A precheck that cannot reach server.status reports it and calls nothing.
local down = run({
  handshake = PID .. " " .. UID,
  requests = {
    function(server) server.down = true
      return { seq = 1, op = "call", kind = "state", method = "client.action", params = {} } end,
    { seq = 2, op = "call", kind = "sideways", method = "client.action", params = {} },
  },
})
assert(down.written[2].seq == 1 and down.written[2].not_run == "status_failed" and down.written[2].result == nil)
assert(down.written[3].seq == 2 and down.written[3].error:find("unknown call kind", 1, true))
assert(down.calls["client.action"] == nil, "a state call ran without its precheck")

-- A warm spare (M-813): a call leaves it in place; the collection marked
-- `last` is answered, then the child ends, so the subscription that
-- collection took cannot outlive it. Later lines are never read.
local read_after_last = false
local spare = run({
  handshake = PID .. " " .. UID,
  requests = {
    { seq = 1, op = "call", kind = "read", method = "client.action", params = { action = "probe" } },
    { seq = 2, op = "collect_native", args = {}, last = true },
    function() read_after_last = true; return { seq = 3, op = "collect" } end,
  },
})
assert(#spare.written == 3 and spare.written[2].seq == 1 and spare.written[2].result)
assert(spare.written[3].seq == 2 and spare.written[3].snapshot.version == 1 and spare.written[3].clients)
assert(not read_after_last, "the child read a request after its last collection")
assert(spare.seen_args[1].scope == "session" and #spare.seen_args == 1)
-- Even a last request that fails in-band ends the child.
local failed_last = run({
  handshake = PID .. " " .. UID,
  requests = {
    { seq = 1, op = "bogus", last = true },
    function() read_after_last = true; return { seq = 2, op = "collect" } end,
  },
})
assert(#failed_last.written == 2 and failed_last.written[2].seq == 1 and failed_last.written[2].error)
assert(not read_after_last, "the child read a request after a failed last request")

-- A local jump spends the connection too. Validate IDs against the attachment
-- once, before focus. Never select a tab when the client or pane disappeared.
local function jump(options)
  options.handshake = PID .. " " .. UID
  options.requests = {
    function(server)
      if options.restart then server.instance_id = "instance:changed" end
      return { seq = 1, op = "activate", last = true, args = {
        client_id = "client:mac", session_id = "session:a", check_client = true,
        window_id = options.window, block_id = options.block, history_origin_session = "session:other",
      } }
    end,
    function() error("read another request after a jump") end,
  }
  local result = run(options)
  assert(#result.written == 2 and result.written[2].seq == 1 and not result.calls["session.view"])
  return result.written[2], result.calls
end
for _, target in ipairs({ {}, { window = "window:tab" }, { window = "window:tab", block = "block:pane" } }) do
  local reply, calls = jump(target)
  assert(reply.selected and calls["session.attach"] == 1 and calls["client.perform"] == 1, reply.error)
  assert(calls["session.focus_window"] == (target.window and not target.block and 1 or nil))
  assert(calls["session.focus_block"] == (target.block and 1 or nil))
  assert(calls["server.whoami"] == 2, "MRU update must recheck the peer after selection")
end
for _, problem in ipairs({
  { window = "window:gone" }, { window = "window:tab", block = "block:moved" },
  { attached = "session:other" }, { connection = "lost" }, { restart = true },
}) do
  local reply, calls = jump(problem)
  assert((reply.failure and reply.outcome == "none") or reply.not_run == "instance_changed")
  assert(not calls["session.focus_window"] and not calls["session.focus_block"] and not calls["client.perform"])
  assert(calls["server.whoami"] == 1, "failed jumps must not alter history")
  if problem.connection or problem.restart then assert(not calls["session.attach"]) end
end
local refused, calls = jump({ window = "window:tab", perform_error = "app refused" })
assert(refused.failure == "app refused" and refused.outcome == "unknown"
  and calls["session.focus_window"] == 1 and calls["client.perform"] == 1)
assert(calls["server.whoami"] == 1, "failed selections must not alter history")
local wrong = jump({ performed_by = "client:another" })
assert(wrong.failure and wrong.outcome == "unknown", "require the exact originating app's acknowledgment")

print("passed: capability marker, local-peer handshake, exit_empty, per-request args, seq echo, state precheck, in-band errors, last collection ends the child")

local root = arg[1] or "."
local function read(path)
  local file = assert(io.open(path, "r"))
  local text = file:read("a")
  file:close()
  return text
end
local body = read(root .. "/rust/src/rex_focus_remote.lua")
-- The one-shot command wraps the body exactly like this (mac_picker_remote.rs).
local one_shot = assert(load("local function focus(target, conn)\n" .. body .. "\nend\nreturn focus(rex.args, nil)\n",
                             "=rex_focus_remote"))

local mine = "client:mine"
local target = {
  host_id = "host:remote", session_id = "session:remote", window_id = "window:target",
  client_id = mine, check_attached = false,
}
local view = {
  session_id = target.session_id, active_window_id = "window:other",
  windows = {
    {window_id = "window:target", layers = {{blocks = {{block_id = "block:terminal"}, {block_id = "block:target"}}}}},
    {window_id = "window:other", layers = {{blocks = {{block_id = "block:other"}}}}},
  },
}
local connected = {client_id = mine, connection_state = "connected", info = {kind = "app", platform = "macos"},
                   session_ids = {target.session_id}}
local lookalike = {client_id = "client:lookalike", connection_state = "connected",
                   info = {kind = "app", platform = "macos"}, session_ids = {target.session_id}}

local function copy(value)
  if type(value) ~= "table" then return value end
  local result = {}
  for key, item in pairs(value) do result[key] = copy(item) end
  return result
end

-- Run the one-shot script against a fake destination. `expected` lists the
-- reply's fields; any field not listed must be absent, except `error`, which is
-- matched as a substring.
local function exercise(opts, expected_calls, expected)
  local args = copy(target)
  for key, value in pairs(opts.args or {}) do args[key] = value end
  local calls = {}
  local status = {host_id = opts.host_id or target.host_id}
  local selected = opts.view or view
  -- Start on the origin while the destination remembers another tab.
  local active_window, displayed_window = selected.active_window_id, "window:origin"
  local displayed = {}
  local focused_blocks = {["window:other"] = "block:other", ["window:target"] = "block:terminal"}
  rex = {
    args = args,
    call = function(method, call_args)
      calls[#calls + 1] = method:gsub("^session%.", "")
      if method == "session.bootstrap" then
        assert(call_args.event_scope == "session" and #call_args.attach_session_ids == 1)
        assert(call_args.attach_session_ids[1] == target.session_id)
        if opts.bootstrap_error then return nil, opts.bootstrap_error end
        return {server_status = status, attached_sessions = {{view = selected}}}
      end
      if method == "server.status" then return status end
      if method == "client.list" then
        assert(call_args.session_id == target.session_id and #call_args.kinds == 1 and call_args.kinds[1] == "app")
        if opts.list_error then return nil, opts.list_error end
        return {clients = opts.clients or {connected}}
      end
      if method == "client.perform" then
        -- Only the exact id Rust proved is ever addressed.
        assert(call_args.client_id == args.client_id and call_args.action == "session.select")
        assert(call_args.timeout_ms == 7000)
        assert(call_args.args.session_id == target.session_id and call_args.args.window_id == target.window_id)
        if opts.select_error then return nil, opts.select_error end
        displayed_window = call_args.args.window_id
        displayed[#displayed + 1] = displayed_window
        -- Switching tabs brings the Mac's remembered pane back into focus.
        focused_blocks[displayed_window] = "block:terminal"
        return {performed_by = opts.performed_by or call_args.client_id}
      end
      if method == "target.resolve" then
        assert(call_args.scope.session == target.session_id and call_args.scope.window == target.window_id)
        assert(call_args.queries[1] == args.block_id and call_args.kinds[1] == "block")
        if opts.resolve_error then return nil, opts.resolve_error end
        return {results = {{status = opts.match_status or "resolved", target = {
          session_id = target.session_id, window_id = opts.window_after_select or target.window_id,
          block_id = opts.block_after_select or args.block_id,
        }}}}
      end
      assert(call_args.session_id == target.session_id)
      if method == "session.attach" then return {view = selected} end
      if method == "session.focus_block" then assert(call_args.block_id == args.block_id)
      elseif method == "session.focus_window" then assert(call_args.window_id == target.window_id)
      else error("Unexpected API call: " .. method) end
      if opts.focus_error then return nil, opts.focus_error end
      active_window = target.window_id
      if method == "session.focus_block" then focused_blocks[active_window] = call_args.block_id end
      return {}
    end,
    exec = function() error("The focus script must never start a lookup process") end,
  }
  local ok, result = pcall(one_shot)
  assert(ok, "The script raised instead of returning: " .. tostring(result))
  assert(type(result) == "table", "No reply table")
  assert(table.concat(calls, ",") == expected_calls, table.concat(calls, ","))
  for key, value in pairs(result) do
    if key == "error" then
      assert(expected.error and value:find(expected.error, 1, true), "error: " .. tostring(value))
    else
      assert(expected[key] == value, key .. " = " .. tostring(value))
    end
  end
  for key in pairs(expected) do assert(result[key] ~= nil, "missing " .. key) end
  if result.focused then
    assert(table.concat(displayed, ",") == target.window_id, "Displayed tabs: " .. table.concat(displayed, ","))
    assert(active_window == target.window_id)
    if args.block_id then
      assert(focused_blocks[displayed_window] == args.block_id,
             "Mac restored " .. focused_blocks[displayed_window] .. " after selecting " .. args.block_id)
    end
  elseif result.outcome == "none" then
    assert(#displayed == 0 and displayed_window == "window:origin", "Nothing should have changed in the app")
  end
  return result
end

local select = "bootstrap,client.perform"
local checked = "bootstrap,client.list,client.perform"

-- A known-attached session goes straight to the perform; client.list is never called.
exercise({}, select .. ",focus_window", {focused = true})
-- Fields only a connection wrapper may supply are ignored on the one-shot path.
exercise({args = {connection_host_id = target.host_id, attach_on_demand = true, on_selected = true}},
         select .. ",focus_window", {focused = true})
-- A session not yet known to be attached is checked for the exact id first.
exercise({args = {check_attached = true}}, checked .. ",focus_window", {focused = true, attached_checked = true})
exercise({args = {check_attached = true}, clients = {lookalike, connected}}, checked .. ",focus_window",
         {focused = true, attached_checked = true})
exercise({args = {check_attached = true}, clients = {{client_id = mine, info = connected.info,
         session_ids = connected.session_ids}}}, checked .. ",focus_window", {focused = true, attached_checked = true})
-- Without the exact attached entry nothing is sent; Rust looks the id up again.
local not_attached = {not_attached = true, outcome = "none", error = "has not opened"}
for _, case in ipairs({
    {list_error = 'unknown field "kinds"'}, {clients = {}}, {clients = {lookalike}},
    {clients = {connected, connected}}, {clients = {"malformed"}},
}) do
  case.args = {check_attached = true}
  exercise(case, "bootstrap,client.list", not_attached)
end
for _, changes in ipairs({
    {connection_state = "lost"}, {info = {kind = "cli", platform = "macos"}},
    {info = {kind = "app", platform = "ios"}}, {session_ids = {"session:other"}},
}) do
  local client = copy(connected)
  for field, value in pairs(changes) do client[field] = value end
  exercise({args = {check_attached = true}, clients = {client}}, "bootstrap,client.list", not_attached)
end
-- A lookalike confirmation fails the switch, with a passed check or without one.
exercise({performed_by = "client:lookalike"}, select,
         {outcome = "unknown", stale_client = true, error = "did not confirm"})
exercise({args = {check_attached = true}, performed_by = "client:lookalike"}, checked,
         {outcome = "unknown", stale_client = true, attached_checked = true, error = "did not confirm"})
exercise({args = {client_id = "invalid"}}, "bootstrap", {outcome = "none", error = "did not name"})

-- Each perform failure is one client.perform, classified by its exact code.
for _, case in ipairs({
    {"Rex RPC code=not_found: no connected client", {code = "not_found", stale_client = true, outcome = "none"}},
    {"Rex RPC code=client_unavailable: reconnecting", {code = "client_unavailable", stale_client = true, outcome = "unknown"}},
    {"Rex RPC code=timeout: no answer", {code = "timeout", outcome = "unknown"}},
    {"Rex RPC code=refused: denied", {code = "refused", outcome = "none"}},
    {"Rex RPC code=not_supported: no", {code = "not_supported", outcome = "none"}},
    {"Rex RPC code=bad_request: no", {code = "bad_request", outcome = "none"}},
    {"Rex RPC code=internal: SessionNotFoundOnServerError(session:remote)", {code = "internal", outcome = "none"}},
    {"Rex RPC code=internal: the app crashed", {code = "internal", outcome = "unknown"}},
    -- A substring test would read this as not_found.
    {"Rex RPC code=session_not_found: gone", {code = "session_not_found", outcome = "unknown"}},
    {"connection closed", {outcome = "unknown"}},
}) do
  local reason, expected = case[1], case[2]
  expected.error = reason
  exercise({select_error = reason}, select, expected)
  expected.attached_checked = true
  exercise({args = {check_attached = true}, select_error = reason}, checked, expected)
end
local timed_out = exercise({select_error = "Rex RPC code=timeout"}, select, {code = "timeout", outcome = "unknown",
                                                                            error = "in time"})
assert(timed_out.stale_client == nil)

-- A step after the select can fail with not_found too. It is never a stale id.
exercise({focus_error = "Rex RPC code=not_found: window"}, select .. ",focus_window",
         {outcome = "switched", error = "The session opened, but"})
exercise({args = {check_attached = true}, focus_error = "tab closed"}, checked .. ",focus_window",
         {outcome = "switched", attached_checked = true, error = "The session opened, but"})

-- Checks before dispatch change nothing in the app.
exercise({host_id = "host:other"}, "bootstrap", {outcome = "none", error = "host changed"})
exercise({bootstrap_error = "code=method_not_found"}, "bootstrap,server.status,attach,client.perform,focus_window",
         {focused = true})
exercise({bootstrap_error = 'unknown field "attach_session_ids"'},
         "bootstrap,server.status,attach,client.perform,focus_window", {focused = true})
exercise({bootstrap_error = "server unavailable"}, "bootstrap", {outcome = "none", error = "server unavailable"})
exercise({host_id = "host:other", bootstrap_error = "code=method_not_found"},
         "bootstrap,server.status", {outcome = "none", error = "host changed"})
exercise({view = {session_id = "session:other", windows = view.windows}}, "bootstrap",
         {outcome = "none", error = "session no longer exists"})
exercise({view = {session_id = target.session_id}}, "bootstrap", {outcome = "none", error = "tab no longer exists"})

-- Pane rows focus the exact pane after the select.
target.block_id = "block:other"
exercise({}, "bootstrap", {outcome = "none", error = "pane moved or closed"})
target.block_id = "block:target"
exercise({}, select .. ",target.resolve,focus_block", {focused = true})
exercise({args = {check_attached = true}}, checked .. ",target.resolve,focus_block",
         {focused = true, attached_checked = true})
exercise({bootstrap_error = "code=method_not_found"},
         "bootstrap,server.status,attach,client.perform,target.resolve,focus_block", {focused = true})
local switched = {outcome = "switched", error = "The session opened, but"}
exercise({match_status = "not_found"}, select .. ",target.resolve", switched)
exercise({window_after_select = "window:other"}, select .. ",target.resolve",
         {outcome = "switched", error = "pane moved or closed"})
exercise({block_after_select = "block:other"}, select .. ",target.resolve",
         {outcome = "switched", error = "pane moved or closed"})
exercise({resolve_error = "code=method_not_found"}, select .. ",target.resolve,attach,focus_block", {focused = true})
exercise({resolve_error = "permission denied"}, select .. ",target.resolve",
         {outcome = "switched", error = "permission denied"})
exercise({focus_error = "pane closed"}, select .. ",target.resolve,focus_block", switched)
target.block_id = nil

-- The kept layout connection calls focus(request, nil) per line, and tags a raised error.
do
  local connection = read(root .. "/rust/src/rex_remote_connection.lua")
  local lines, written, received = {'{"window_id":"window:target"}', '{"raise":true}', "not json"}, {}, {}
  local saved_io = io
  rex = {json = {
    encode = function(value) return value end,
    decode = function(line)
      if line == '{"window_id":"window:target"}' then return {window_id = "window:target"} end
      if line == '{"raise":true}' then return {raise = true} end
      error("malformed request")
    end,
  }}
  io = {
    lines = function() local index = 0; return function() index = index + 1; return lines[index] end end,
    write = function(value) written[#written + 1] = value end,
    flush = function() end,
  }
  local chunk = assert(load(table.concat({
    "local function layout() return {host_id = 'host:remote', layouts = {}} end",
    "local function focus(request, conn)",
    "  RECEIVED[#RECEIVED + 1] = {request = request, conn = conn}",
    "  if request.raise then error('attempt to index a nil value') end",
    "  return {focused = true}",
    "end",
    connection,
  }, "\n"), "=rex_remote_connection"))
  RECEIVED = received
  local ok, err = pcall(chunk)
  io = saved_io
  RECEIVED = nil
  assert(ok, tostring(err))
  assert(#received == 2 and received[1].request.window_id == "window:target" and received[1].conn == nil)
  assert(written[1].imux_focus_connection == true and written[1].host_id == "host:remote")
  assert(#written == 4 and written[2].focused == true)
  for _, index in ipairs({3, 4}) do
    assert(written[index].outcome == "unknown" and written[index].uncaught == true, tostring(index))
  end
  assert(tostring(written[3].error):find("attempt to index", 1, true))
  assert(tostring(written[4].error):find("malformed request", 1, true))
end

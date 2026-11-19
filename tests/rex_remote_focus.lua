local root = arg[1] or "."
local target = {
  host_id = "host:remote", session_id = "session:remote",
  window_id = "window:target",
  identify = {"imux", "macos-serve", "--identify-remote-client", "123", "birth", "remote",
              "session:remote", "client:local", "host:remote", ""},
}
local view = {
  session_id = target.session_id, active_window_id = "window:other",
  windows = {
    {window_id = "window:target", layers = {{blocks = {{block_id = "block:terminal"}, {block_id = "block:target"}}}}},
    {window_id = "window:other", layers = {{blocks = {{block_id = "block:other"}}}}},
  },
}

local prepared_id = "client:prepared"
local connected = {client_id = prepared_id, connection_state = "connected", info = {kind = "app", platform = "macos"},
                   session_ids = {target.session_id}}

local function exercise(opts, expected_calls, expected_error)
  local calls = {}
  local status = {host_id = opts.host_id or target.host_id}
  local selected = opts.view or view
  -- Start on the origin while the destination remembers another tab.
  local active_window, displayed_window = selected.active_window_id, "window:origin"
  local displayed = {}
  local function display(window)
    displayed_window = window
    displayed[#displayed + 1] = window
  end
  local focused_blocks = {["window:other"] = "block:other", ["window:target"] = "block:terminal"}
  local fresh_id = "client:origin-remote"
  local app_client = opts.use_prepared and prepared_id or fresh_id
  local identified = '{"client_id":"' .. fresh_id .. '"}'
  rex = {
    args = target,
    json = {decode = function(line)
      if line == identified then return {client_id = fresh_id} end
      assert(line == "{}")
      return {}
    end},
    call = function(method, args)
      calls[#calls + 1] = method:gsub("^session%.", "")
      if method == "session.bootstrap" then
        assert(args.event_scope == "session" and #args.attach_session_ids == 1)
        assert(args.attach_session_ids[1] == target.session_id)
        if opts.bootstrap_error then return nil, opts.bootstrap_error end
        return {server_status = status, attached_sessions = {{view = selected}}}
      end
      if method == "server.status" then return status end
      if method == "client.list" then
        assert(args.session_id == target.session_id and #args.kinds == 1 and args.kinds[1] == "app")
        if opts.list_error then return nil, opts.list_error end
        return {clients = opts.clients or {connected}}
      end
      if method == "client.perform" then
        assert(args.client_id == app_client and args.action == "session.select")
        assert(args.args.session_id == target.session_id and args.args.window_id == target.window_id)
        if opts.select_error then return nil, opts.select_error end
        display(args.args.window_id)
        -- Switching tabs brings the Mac's remembered pane back into focus.
        focused_blocks[displayed_window] = "block:terminal"
        return {performed_by = opts.performed_by or app_client}
      end
      if method == "target.resolve" then
        assert(args.scope.session == target.session_id and args.scope.window == target.window_id)
        assert(args.queries[1] == target.block_id and args.kinds[1] == "block")
        if opts.resolve_error then return nil, opts.resolve_error end
        return {results = {{status = opts.match_status or "resolved", target = {
          session_id = target.session_id, window_id = opts.window_after_select or target.window_id,
          block_id = opts.block_after_select or target.block_id,
        }}}}
      end
      assert(args.session_id == target.session_id)
      if method == "session.attach" then return {view = selected} end
      if method == "session.focus_block" then assert(args.block_id == target.block_id)
      elseif method == "session.focus_window" then assert(args.window_id == target.window_id)
      else error("Unexpected API call: " .. method) end
      if opts.focus_error then return nil, opts.focus_error end
      active_window = target.window_id
      if method == "session.focus_block" then focused_blocks[active_window] = args.block_id end
      return {}
    end,
    exec = function(argv)
      assert(argv == target.identify)
      calls[#calls + 1] = "identify"
      return {ok = not opts.identify_error, stderr = opts.identify_error, stdout = opts.no_client and "{}" or identified}
    end,
  }
  local ok, result = pcall(dofile, root .. "/rust/src/rex_focus_remote.lua")
  if expected_error then
    assert(not ok and tostring(result):find(expected_error, 1, true), tostring(result))
    if not expected_calls:find("client.perform", 1, true) or opts.select_error then
      assert(#displayed == 0 and displayed_window == "window:origin", "Lookup failure navigated away from the origin")
      assert(not tostring(result):find("The session opened", 1, true), "Rex reported opening a session before selection")
    end
  else
    assert(ok and result.focused == true, tostring(result))
    assert(result.prepared_client_used == (opts.use_prepared == true))
    assert(table.concat(displayed, ",") == target.window_id, "Displayed tabs: " .. table.concat(displayed, ","))
    assert(active_window == target.window_id)
    assert(displayed_window == target.window_id,
           "Mac displays " .. tostring(displayed_window) .. " after selecting " .. target.window_id)
    if target.block_id then
      assert(focused_blocks[displayed_window] == target.block_id,
             "Mac restored " .. focused_blocks[displayed_window] .. " after selecting " .. target.block_id)
    end
  end
  assert(table.concat(calls, ",") == expected_calls, table.concat(calls, ","))
end

exercise({}, "bootstrap,identify,client.perform,focus_window")
exercise({focus_error = "tab closed"}, "bootstrap,identify,client.perform,focus_window", "The session opened, but")
exercise({no_client = true}, "bootstrap,identify", "did not identify")
exercise({select_error = "client disconnected"}, "bootstrap,identify,client.perform", "client disconnected")
exercise({performed_by = "client:lookalike"}, "bootstrap,identify,client.perform", "did not confirm")

target.prepared_client_id = prepared_id
local warm = "bootstrap,client.list,client.perform"
local fallback = "bootstrap,client.list,identify,client.perform,focus_window"
exercise({use_prepared = true}, warm .. ",focus_window")
exercise({use_prepared = true, clients = {{client_id = prepared_id, info = connected.info,
         session_ids = connected.session_ids}}}, warm .. ",focus_window")
exercise({use_prepared = true, select_error = "timeout"}, warm, "timeout")
exercise({use_prepared = true, performed_by = "client:lookalike"}, warm, "did not confirm")
exercise({list_error = 'unknown field "kinds"'}, fallback)
exercise({clients = {}}, fallback)
exercise({clients = {}, identify_error = "Rex app closed"}, "bootstrap,client.list,identify", "Rex app closed")
exercise({clients = {connected, connected}}, fallback)
exercise({clients = {"malformed"}}, fallback)
for _, changes in ipairs({
    {connection_state = "lost"}, {info = {kind = "cli", platform = "macos"}},
    {info = {kind = "app", platform = "ios"}}, {session_ids = {"session:other"}},
    {client_id = "client:lookalike"},
}) do
  local client = {}
  for field, value in pairs(connected) do client[field] = value end
  for field, value in pairs(changes) do client[field] = value end
  exercise({clients = {client}}, fallback)
end
exercise({host_id = "host:other"}, "bootstrap", "host changed")
target.block_id = "block:target"
exercise({use_prepared = true}, warm .. ",target.resolve,focus_block")
target.prepared_client_id = "invalid"
exercise({}, "bootstrap,identify,client.perform,target.resolve,focus_block")
target.prepared_client_id = nil

exercise({}, "bootstrap,identify,client.perform,target.resolve,focus_block")
exercise({bootstrap_error = "code=method_not_found"}, "bootstrap,server.status,attach,identify,client.perform,target.resolve,focus_block")
exercise({bootstrap_error = 'unknown field "attach_session_ids"'},
         "bootstrap,server.status,attach,identify,client.perform,target.resolve,focus_block")
exercise({bootstrap_error = "server unavailable"}, "bootstrap", "server unavailable")
exercise({host_id = "host:other"}, "bootstrap", "host changed")
exercise({host_id = "host:other", bootstrap_error = "code=method_not_found"},
         "bootstrap,server.status", "host changed")
exercise({view = {session_id = "session:other", windows = view.windows}}, "bootstrap", "session no longer exists")
exercise({view = {session_id = target.session_id}}, "bootstrap", "tab no longer exists")

target.block_id = "block:other"
exercise({}, "bootstrap", "pane moved or closed")
target.block_id = "block:target"
exercise({identify_error = "Rex app closed"}, "bootstrap,identify", "Rex app closed")
exercise({match_status = "not_found"}, "bootstrap,identify,client.perform,target.resolve", "The session opened, but")
exercise({window_after_select = "window:other"}, "bootstrap,identify,client.perform,target.resolve", "pane moved or closed")
exercise({block_after_select = "block:other"}, "bootstrap,identify,client.perform,target.resolve", "pane moved or closed")
exercise({resolve_error = "code=method_not_found"}, "bootstrap,identify,client.perform,target.resolve,attach,focus_block")
exercise({resolve_error = "permission denied"}, "bootstrap,identify,client.perform,target.resolve", "permission denied")
exercise({focus_error = "pane closed"}, "bootstrap,identify,client.perform,target.resolve,focus_block", "The session opened, but")

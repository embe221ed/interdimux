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
-- The Enter connection defines the same function and calls it with its own conn.
local focus = assert(load("local function focus(target, conn)\n" .. body .. "\nend\nreturn focus\n",
                          "=rex_focus_remote"))()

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

-- The exact tab or pane in the destination's current layout, as target.resolve
-- finds it. The lookup needs no attachment, so it is the same for a session
-- outside the layout's attached batch.
local function locate(layout, block_id)
  if layout.session_id ~= target.session_id then return nil end
  for _, window in ipairs(layout.windows or {}) do
    if window.window_id == target.window_id then
      if not block_id then return {kind = "window", session_id = layout.session_id, window_id = window.window_id} end
      for _, layer in ipairs(window.layers or {}) do
        for _, block in ipairs(layer.blocks or {}) do
          if block.block_id == block_id then
            return {kind = "block", session_id = layout.session_id, window_id = window.window_id, block_id = block_id}
          end
        end
      end
    end
  end
end

-- Run the script against a fake destination: the one-shot command, or with
-- `conn` a connection that verified its host (`conn_host_id` overrides that
-- host; `on_demand` makes it the Enter connection, which holds no session).
-- `expected` lists the reply's fields; any field not listed must be absent,
-- except `error`, which is matched as a substring. The early line a connection
-- may emit is recorded as the call `emit`. Returns the reply, the early line
-- and the connection.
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
  local performed, emitted = false, {}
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
        performed = true
        if opts.select_error then return nil, opts.select_error end
        displayed_window = call_args.args.window_id
        displayed[#displayed + 1] = displayed_window
        -- Switching tabs brings the Mac's remembered pane back into focus.
        focused_blocks[displayed_window] = "block:terminal"
        return {performed_by = opts.performed_by or call_args.client_id}
      end
      if method == "target.resolve" and not performed then
        -- Before dispatch: the exact tab, or the exact pane of a pane row or a single-pane tab.
        assert(call_args.scope.session == target.session_id and #call_args.kinds == 1 and #call_args.queries == 1)
        if args.block_id then
          assert(call_args.kinds[1] == "block" and call_args.queries[1] == args.block_id)
          assert(call_args.scope.window == target.window_id)
        else
          assert(call_args.kinds[1] == "window" and call_args.queries[1] == target.window_id)
          assert(call_args.scope.window == nil)
        end
        if opts.precheck_error then return nil, opts.precheck_error end
        local found = locate(selected, args.block_id)
        local result = {query = call_args.queries[1], status = found and "resolved" or "not_found",
                        target = found, reason = opts.reason}
        if opts.precheck_status then result.status, result.target = opts.precheck_status, nil end
        if opts.precheck_target then
          -- The server answers with another target than the one asked for (or,
          -- with precheck_status, the exact one under another status).
          result.target = copy(found or {})
          for key, value in pairs(opts.precheck_target) do result.target[key] = value end
        end
        return {results = {result}}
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
      if method == "session.attach" then
        if opts.attach_error then return nil, opts.attach_error end
        return {view = performed and opts.view_after_select or selected}
      end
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
  local ok, result, conn
  if opts.conn then
    conn = {host_id = opts.conn_host_id or target.host_id, emit = function(value)
      calls[#calls + 1] = "emit"
      assert(displayed_window == target.window_id, "The early line came before the Mac switched")
      emitted[#emitted + 1] = value
    end, attach_on_demand = opts.on_demand}
    ok, result = pcall(focus, args, conn)
  else
    ok, result = pcall(one_shot)
  end
  assert(ok, "The script raised instead of returning: " .. tostring(result))
  assert(type(result) == "table", "No reply table")
  assert(table.concat(calls, ",") == expected_calls, table.concat(calls, ","))
  -- A verified connection checks with target.resolve, which needs no attachment
  -- (verified live and read-only on 23 Nov, design section 1). So it never
  -- bootstraps or attaches before the perform, for any session, including one
  -- outside the layout's attached batch. Only a server without target.resolve
  -- falls back to the bootstrap.
  if opts.conn and (opts.conn_host_id or target.host_id) == args.host_id
      and not tostring(opts.precheck_error):find("method_not_found", 1, true) then
    for _, call in ipairs(calls) do
      if call == "client.perform" then break end
      assert(call ~= "bootstrap" and call ~= "attach", "A verified connection attached before the perform")
    end
  end
  -- At most one early line, right after the select, never for a pane of a split tab.
  assert(#emitted <= 1)
  if emitted[1] then
    assert(opts.conn and (not args.block_id or args.single_pane), "An early line for a pane of a split tab")
    assert(expected_calls:find("client.perform,emit", 1, true))
    local line = emitted[1]
    assert(line.selected == true and line.focus_pending == true and line.attached_checked == result.attached_checked)
    for key in pairs(line) do
      assert(key == "selected" or key == "focus_pending" or key == "attached_checked", "early line has " .. key)
    end
  end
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
  -- The Enter connection detaches whatever this commit attached: every attach
  -- names the session in conn.attached, and nothing else does.
  if conn then
    local attached = false
    for _, call in ipairs(calls) do attached = attached or call == "attach" end
    if opts.on_demand then
      assert((conn.attached ~= nil) == attached, "conn.attached does not match the attach calls")
      assert(conn.attached == nil or conn.attached == target.session_id)
    else
      assert(conn.attached == nil)
    end
  end
  return result, emitted[1], conn
end

local select = "bootstrap,client.perform"
local checked = "bootstrap,client.list,client.perform"
local done = {selected = true, focused = true}
local done_checked = {selected = true, focused = true, attached_checked = true}

-- The one-shot path (conn == nil) keeps the bootstrap, its host check and the view check.
-- A known-attached session goes straight to the perform; client.list is never called.
exercise({}, select .. ",focus_window", done)
-- Fields only a connection wrapper may supply are ignored on the one-shot path.
exercise({args = {connection_host_id = target.host_id, attach_on_demand = true, on_selected = true,
                  conn = {host_id = target.host_id}, emit = true}},
         select .. ",focus_window", done)
-- A session not yet known to be attached is checked for the exact id first.
exercise({args = {check_attached = true}}, checked .. ",focus_window", done_checked)
exercise({args = {check_attached = true}, clients = {lookalike, connected}}, checked .. ",focus_window", done_checked)
exercise({args = {check_attached = true}, clients = {{client_id = mine, info = connected.info,
         session_ids = connected.session_ids}}}, checked .. ",focus_window", done_checked)
-- Without the exact attached entry nothing is sent; Rust looks the id up again.
-- Each prepared-client case that fell back to an inline lookup before M-804 keeps
-- a defined outcome (design 4.6): an error or malformed list, a duplicate id, a
-- lost client, a wrong kind or platform, or a client not attached to the session.
local not_attached = {not_attached = true, outcome = "none", error = "has not opened"}
local unattached_cases = {
  {list_error = 'unknown field "kinds"'}, {clients = {}}, {clients = {lookalike}},
  {clients = {connected, connected}}, {clients = {"malformed"}},
}
for _, changes in ipairs({
    {connection_state = "lost"}, {info = {kind = "cli", platform = "macos"}},
    {info = {kind = "app", platform = "ios"}}, {session_ids = {"session:other"}},
}) do
  local client = copy(connected)
  for field, value in pairs(changes) do client[field] = value end
  unattached_cases[#unattached_cases + 1] = {clients = {client}}
end
for _, case in ipairs(unattached_cases) do
  case.args = {check_attached = true}
  exercise(case, "bootstrap,client.list", not_attached)
  case.conn = true
  exercise(case, "target.resolve,client.list", not_attached)
end
-- A lookalike confirmation fails the switch, with a passed check or without one.
exercise({performed_by = "client:lookalike"}, select,
         {outcome = "unknown", stale_client = true, error = "did not confirm"})
exercise({args = {check_attached = true}, performed_by = "client:lookalike"}, checked,
         {outcome = "unknown", stale_client = true, attached_checked = true, error = "did not confirm"})
exercise({args = {client_id = "invalid"}}, "bootstrap", {outcome = "none", error = "did not name"})

-- Each perform failure is one client.perform, classified by its exact code, on
-- both paths, and a connection sends no early line for it. Without a check, a
-- lost client answers client_unavailable, and a client of the wrong kind or
-- platform not_supported or refused: never retried (Rust, M-804).
local perform_cases = {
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
}
for _, case in ipairs(perform_cases) do
  local reason, expected = case[1], case[2]
  expected.error = reason
  exercise({select_error = reason}, select, expected)
  exercise({conn = true, select_error = reason}, "target.resolve,client.perform", expected)
  expected.attached_checked = true
  exercise({args = {check_attached = true}, select_error = reason}, checked, expected)
  exercise({conn = true, args = {check_attached = true}, select_error = reason},
           "target.resolve,client.list,client.perform", expected)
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
         done)
exercise({bootstrap_error = 'unknown field "attach_session_ids"'},
         "bootstrap,server.status,attach,client.perform,focus_window", done)
exercise({bootstrap_error = "server unavailable"}, "bootstrap", {outcome = "none", error = "server unavailable"})
exercise({host_id = "host:other", bootstrap_error = "code=method_not_found"},
         "bootstrap,server.status", {outcome = "none", error = "host changed"})
exercise({view = {session_id = "session:other", windows = view.windows}}, "bootstrap",
         {outcome = "none", error = "session no longer exists"})
exercise({view = {session_id = target.session_id}}, "bootstrap", {outcome = "none", error = "tab no longer exists"})

-- M-799: a connection that verified this host checks the exact tab with one
-- scoped target.resolve instead of a bootstrap, replies once the Mac switched,
-- then focuses the tab.
local resolved = "target.resolve,client.perform"
local early, line = exercise({conn = true}, resolved .. ",emit,focus_window", done)
assert(line and early.focused)
exercise({conn = true, args = {check_attached = true}}, "target.resolve,client.list,client.perform,emit,focus_window",
         done_checked)
-- A session outside the layout's attached batch takes this same path: the
-- script never asks which sessions are attached, and exercise() asserts that
-- no verified call order attaches or bootstraps before the perform.
-- A connection to another host proves nothing about this one.
exercise({conn = true, conn_host_id = "host:other"}, select .. ",emit,focus_window", done)
exercise({conn = true, conn_host_id = "host:other", host_id = "host:other"}, "bootstrap",
         {outcome = "none", error = "host changed"})
-- A focus failure after the early line: the Mac switched, so it is never a stale id.
local late, late_line = exercise({conn = true, focus_error = "Rex RPC code=not_found: window"},
                                 resolved .. ",emit,focus_window", {outcome = "switched", error = "The session opened, but"})
assert(late_line and late.code == nil and late.stale_client == nil)
-- A tab closed, or its session gone, since the picker opened: nothing is sent,
-- with today's text and the server's reason when it gives one.
local closed = {session_id = target.session_id, active_window_id = "window:other", windows = {view.windows[2]}}
exercise({conn = true, view = closed}, "target.resolve", {outcome = "none", error = "tab no longer exists. Refresh"})
local gone = exercise({conn = true, view = closed, reason = "No window has the ID window:target."}, "target.resolve",
                      {outcome = "none", error = "Refresh the picker. (No window has the ID window:target.)"})
assert(gone.error:find("tab no longer exists", 1, true))
exercise({conn = true, view = {session_id = "session:other", windows = view.windows}, reason = "No session matches."},
         "target.resolve", {outcome = "none", error = "tab no longer exists. Refresh the picker. (No session matches.)"})
exercise({conn = true, precheck_status = "ambiguous", reason = " "}, "target.resolve",
         {outcome = "none", error = "tab no longer exists. Refresh the picker."})
-- Only the exact ids, resolved, count: a tab the server finds in another
-- session or under another id, or the exact tab under any other status.
local function wrong_targets(missing, cases)
  for _, case in ipairs(cases) do
    case.conn = true
    exercise(case, "target.resolve", {outcome = "none", error = missing})
  end
end
wrong_targets("tab no longer exists", {
  {precheck_target = {session_id = "session:other"}}, {precheck_target = {window_id = "window:other"}},
  {precheck_status = "ambiguous", precheck_target = {}}, {precheck_status = "not_found", precheck_target = {}},
})
exercise({conn = true, precheck_error = "permission denied"}, "target.resolve",
         {outcome = "none", error = "permission denied"})
exercise({conn = true, args = {client_id = "invalid"}}, "target.resolve", {outcome = "none", error = "did not name"})
-- A lookalike confirmation fails on this path too, with no early line.
exercise({conn = true, performed_by = "client:lookalike"}, resolved,
         {outcome = "unknown", stale_client = true, error = "did not confirm"})
-- Older servers without target.resolve fall back to the bootstrap and its checks.
exercise({conn = true, precheck_error = "Rex RPC code=method_not_found"},
         "target.resolve,bootstrap,client.perform,emit,focus_window", done)
exercise({conn = true, precheck_error = "Rex RPC code=method_not_found", host_id = "host:other"},
         "target.resolve,bootstrap", {outcome = "none", error = "host changed"})
exercise({conn = true, precheck_error = "Rex RPC code=method_not_found", view = closed},
         "target.resolve,bootstrap", {outcome = "none", error = "tab no longer exists"})

-- Pane rows focus the exact pane after the select.
target.block_id = "block:other"
exercise({}, "bootstrap", {outcome = "none", error = "pane moved or closed"})
exercise({conn = true}, "target.resolve", {outcome = "none", error = "pane moved or closed"})
target.block_id = "block:target"
-- A pane the server finds in another window or session, another block, or the
-- exact pane under another status: nothing is sent, for a pane row and for a
-- single-pane tab bound to that pane.
for _, args in ipairs({{}, {single_pane = true}}) do
  wrong_targets("pane moved or closed", {
    {args = args, precheck_target = {window_id = "window:other"}},
    {args = args, precheck_target = {session_id = "session:other"}},
    {args = args, precheck_target = {block_id = "block:other"}},
    {args = args, precheck_status = "ambiguous", precheck_target = {}},
  })
end
exercise({}, select .. ",target.resolve,focus_block", done)
exercise({args = {check_attached = true}}, checked .. ",target.resolve,focus_block", done_checked)
exercise({bootstrap_error = "code=method_not_found"},
         "bootstrap,server.status,attach,client.perform,target.resolve,focus_block", done)
local switched = {outcome = "switched", error = "The session opened, but"}
exercise({match_status = "not_found"}, select .. ",target.resolve", switched)
exercise({window_after_select = "window:other"}, select .. ",target.resolve",
         {outcome = "switched", error = "pane moved or closed"})
exercise({block_after_select = "block:other"}, select .. ",target.resolve",
         {outcome = "switched", error = "pane moved or closed"})
exercise({resolve_error = "code=method_not_found"}, select .. ",target.resolve,attach,focus_block", done)
exercise({resolve_error = "permission denied"}, select .. ",target.resolve",
         {outcome = "switched", error = "permission denied"})
exercise({focus_error = "pane closed"}, select .. ",target.resolve,focus_block", switched)
-- A pane of a split tab on a connection: checked before dispatch, then checked
-- again and focused before the only reply. No early line, so keys typed after
-- the reply reach the exact pane.
exercise({conn = true}, resolved .. ",target.resolve,focus_block", done)
exercise({conn = true, args = {check_attached = true}},
         "target.resolve,client.list,client.perform,target.resolve,focus_block", done_checked)
exercise({conn = true, block_after_select = "block:other"}, resolved .. ",target.resolve",
         {outcome = "switched", error = "pane moved or closed"})
exercise({conn = true, focus_error = "pane closed"}, resolved .. ",target.resolve,focus_block", switched)
exercise({conn = true, precheck_error = "code=method_not_found"},
         "target.resolve,bootstrap,client.perform,target.resolve,focus_block", done)

-- A tab with a single pane activates with that pane's id (the combined row). Its
-- pane is checked before dispatch, so after the select one focus_block keeps
-- that exact pane, even if the tab was split since the picker opened (this
-- fake's tab has two panes). On a connection the early line comes first.
local single = {single_pane = true}
exercise({conn = true, args = single}, resolved .. ",emit,focus_block", done)
exercise({conn = true, args = {single_pane = true, check_attached = true}},
         "target.resolve,client.list,client.perform,emit,focus_block", done_checked)
exercise({args = single}, select .. ",focus_block", done)
exercise({conn = true, args = single, focus_error = "pane closed"}, resolved .. ",emit,focus_block", switched)
exercise({conn = true, args = single, precheck_error = "code=method_not_found"},
         "target.resolve,bootstrap,client.perform,emit,focus_block", done)
exercise({conn = true, args = single, select_error = "Rex RPC code=timeout"}, resolved,
         {code = "timeout", outcome = "unknown", error = "in time"})
target.block_id = "block:other"
exercise({conn = true, args = single}, "target.resolve", {outcome = "none", error = "pane moved or closed"})
exercise({args = single}, "bootstrap", {outcome = "none", error = "pane moved or closed"})
target.block_id = nil

-- M-798: on the Enter connection (attach_on_demand) nothing holds the session
-- while idle. The check before dispatch needs no attachment; the focus phase
-- attaches the target after the select (and after the early line), names it in
-- conn.attached for the wrapper to detach, and for a pane of a split tab uses
-- that attach's view as the membership check instead of a second resolve.
local enter = {conn = true, on_demand = true}
local function on_demand(changes)
  local opts = copy(enter)
  for key, value in pairs(changes or {}) do opts[key] = value end
  return opts
end
local _, enter_line, enter_conn = exercise(on_demand(), resolved .. ",emit,attach,focus_window", done)
assert(enter_line and enter_conn.attached == target.session_id)
exercise(on_demand({args = {check_attached = true}}),
         "target.resolve,client.list,client.perform,emit,attach,focus_window", done_checked)
-- A failed perform, a failed check and a closed tab attach nothing.
local _, _, nothing = exercise(on_demand({select_error = "Rex RPC code=timeout"}), resolved,
                               {code = "timeout", outcome = "unknown", error = "in time"})
assert(nothing.attached == nil)
exercise(on_demand({args = {check_attached = true}, clients = {}}), "target.resolve,client.list", not_attached)
exercise(on_demand({view = closed}), "target.resolve", {outcome = "none", error = "tab no longer exists"})
-- After the select a failure is "switched", and the session is still detached.
local _, _, failed = exercise(on_demand({focus_error = "Rex RPC code=not_found: window"}),
                              resolved .. ",emit,attach,focus_window", switched)
assert(failed.attached == target.session_id)
exercise(on_demand({attach_error = "permission denied"}), resolved .. ",emit,attach",
         {outcome = "switched", error = "permission denied"})
-- A server without target.resolve: the attach's view checks the tab, never a
-- bootstrap, which would keep this connection subscribed.
exercise(on_demand({precheck_error = "Rex RPC code=method_not_found"}),
         "target.resolve,attach,client.perform,emit,attach,focus_window", done)
exercise(on_demand({precheck_error = "Rex RPC code=method_not_found", view = closed}), "target.resolve,attach",
         {outcome = "none", error = "tab no longer exists"})
target.block_id = "block:target"
exercise(on_demand({args = single}), resolved .. ",emit,attach,focus_block", done)
-- A pane of a split tab: no early line; the attach's view confirms the pane.
exercise(on_demand(), resolved .. ",attach,focus_block", done)
local moved = {session_id = target.session_id, windows = {
  {window_id = "window:target", layers = {{blocks = {{block_id = "block:terminal"}}}}}}}
exercise(on_demand({view_after_select = moved}), resolved .. ",attach",
         {outcome = "switched", error = "pane moved or closed"})
exercise(on_demand({view_after_select = {session_id = target.session_id, windows = {view.windows[2]}}}),
         resolved .. ",attach", {outcome = "switched", error = "tab no longer exists"})
target.block_id = nil

-- The Enter connection (M-798): it checks its own host with server.status,
-- emits a ready line, then for each line a pong or one commit. Each commit is
-- focus(request, conn) with the same verified conn, tagged when it raised,
-- probed with server.status when it failed without a perform code, and always
-- followed by {done, detached}: detached is false only when the session focus
-- attached could not be detached. It never bootstraps or attaches all sessions.
do
  local connection = read(root .. "/rust/src/rex_remote_connection.lua")
  local function run(lines, options)
    options = options or {}
    local written, received, calls, probes = {}, {}, {}, 0
    local saved_io = io
    local dead, detach_fails, whoami_fails = false, false, false
    rex = {
      args = options.args or {host_id = "host:remote"},
      json = {
        encode = function(value) return value end,
        decode = function(line)
          if line == "not json" then error("malformed request") end
          local key = line:match('^{"([%w_]+)"')
          if key == "window_id" then return {window_id = "window:target"} end
          if key == "op" then return {op = line:match('"op":"([%w_]+)"')} end
          return {[key] = true}
        end,
      },
      call = function(method, call_args)
        calls[#calls + 1] = method
        if method == "server.status" then
          probes = probes + 1
          if dead then return nil, "reading API control: failed to read frame header: EOF" end
          return {host_id = options.host_id or "host:remote"}
        elseif method == "server.whoami" then
          if whoami_fails then return nil, "EOF" end
          return {client_id = "client:cli"}
        elseif method == "session.detach" then
          assert(call_args.session_id == "session:remote")
          if detach_fails then return nil, "Rex RPC code=internal" end
          return {}
        end
        error("Unexpected API call: " .. method)
      end,
    }
    io = options.io or {
      lines = function() local index = 0; return function() index = index + 1; return lines[index] end end,
      write = function(value) written[#written + 1] = value end,
      flush = function() end,
    }
    local chunk = assert(load(table.concat({
      "local function focus(request, conn)",
      "  RECEIVED[#RECEIVED + 1] = {request = request, conn = conn, probes = PROBES(), attached = conn.attached}",
      "  if request.raise then error('attempt to index a nil value') end",
      "  if request.attach or request.stuck then conn.attached = 'session:remote' end",
      "  if request.stuck then DETACH_FAILS() end",
      "  if request.early then conn.emit({selected = true, focus_pending = true}) end",
      "  if request.missing then return {error = 'The selected Rex tab no longer exists.', outcome = 'none'} end",
      "  if request.dead then DEAD(); return {error = 'reading API control: EOF', outcome = 'none'} end",
      "  if request.coded then return {error = 'Rex RPC code=timeout', code = 'timeout', outcome = 'unknown'} end",
      "  if request.late_dead then",
      "    conn.emit({selected = true, focus_pending = true})",
      "    return {error = 'The session opened, but Rex could not focus the selection: EOF', outcome = 'switched'}",
      "  end",
      "  if request.quiet then WHOAMI_FAILS() end",
      "  return {selected = true, focused = true}",
      "end",
      connection,
    }, "\n"), "=rex_remote_connection"))
    RECEIVED, PROBES = received, function() return probes end
    DEAD, DETACH_FAILS = function() dead = true end, function() detach_fails = true end
    WHOAMI_FAILS = function() whoami_fails = true end
    local ok, result = pcall(chunk)
    io = saved_io
    RECEIVED, PROBES, DEAD, DETACH_FAILS, WHOAMI_FAILS = nil, nil, nil, nil, nil
    for _, method in ipairs(calls) do
      assert(method ~= "session.bootstrap" and method ~= "session.attach_all", "an idle subscription: " .. method)
    end
    return ok, result, written, received
  end

  local ok, err, written, received = run({'{"op":"ping"}', '{"window_id":"window:target"}', '{"early":true}',
    '{"raise":true}', "not json", '{"attach":true}', '{"missing":true}', '{"stuck":true}', '{"dead":true}',
    '{"coded":true}', '{"late_dead":true}', '{"quiet":true}', '{"op":"ping"}'})
  assert(ok, tostring(err))
  assert(written[1].imux_enter_connection == true and written[1].host_id == "host:remote")
  assert(written[2].pong == true)
  -- The same verified context for every commit, with nothing attached at its start.
  assert(#received == 10)
  for _, entry in ipairs(received) do
    local conn = entry.conn
    assert(conn == received[1].conn and conn.host_id == "host:remote" and type(conn.emit) == "function")
    assert(conn.attach_on_demand == true and entry.attached == nil)
  end
  -- Each commit's lines, then its done line.
  local index = 3
  local function commit(check, detached)
    local lines = {}
    while not written[index].done do lines[#lines + 1] = written[index]; index = index + 1 end
    assert(written[index].detached == detached, "detached at " .. index)
    index = index + 1
    check(lines)
  end
  commit(function(lines) assert(#lines == 1 and lines[1].focused == true) end, true)
  -- The early line, then the final one, for the same commit.
  commit(function(lines) assert(#lines == 2 and lines[1].focus_pending == true and lines[2].focused == true) end, true)
  for _, needle in ipairs({"attempt to index", "malformed request"}) do
    commit(function(lines)
      assert(#lines == 1 and lines[1].outcome == "unknown" and lines[1].uncaught == true)
      assert(lines[1].connection_lost == nil and tostring(lines[1].error):find(needle, 1, true))
    end, true)
  end
  -- The session focus attached is detached after the reply.
  commit(function(lines) assert(#lines == 1 and lines[1].focused == true) end, true)
  -- A missing tab is probed, and the connection answers, so the slot stays.
  commit(function(lines) assert(lines[1].outcome == "none" and lines[1].connection_lost == nil) end, true)
  -- The session could not be detached: Rust ends the connection.
  commit(function(lines) assert(lines[1].focused == true) end, false)
  -- The connection itself failed: the same answer, marked.
  commit(function(lines) assert(lines[1].outcome == "none" and lines[1].connection_lost == true) end, true)
  -- A perform failure with a code is the server's own answer: no probe.
  commit(function(lines) assert(lines[1].code == "timeout" and lines[1].connection_lost == nil) end, true)
  -- After an early line, a failed focus on a dead connection is marked too.
  commit(function(lines)
    assert(#lines == 2 and lines[1].focus_pending == true and lines[2].outcome == "switched")
    assert(lines[2].connection_lost == true)
  end, true)
  commit(function(lines) assert(lines[1].focused == true) end, true)
  -- A ping the server does not answer.
  assert(written[index].error == "ping failed" and #written == index)
  assert(received[4].probes == 1 and received[5].probes == 1 and received[6].probes == 2)
  assert(received[7].probes == 2 and received[8].probes == 3)

  -- Another host behind this endpoint: no connection.
  local changed, reason, nothing_written = run({}, {host_id = "host:other"})
  assert(not changed and tostring(reason):find("host changed", 1, true) and #nothing_written == 0)
  local unnamed, why = run({}, {args = {}})
  assert(not unnamed and tostring(why):find("host changed", 1, true))
  -- An older CLI that cannot stream lines says so instead.
  local legacy_ok, legacy = run({}, {io = {write = function() end}})
  assert(legacy_ok and legacy.imux_enter_legacy == true)
end

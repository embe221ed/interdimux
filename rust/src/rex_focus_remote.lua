-- The body of `local function focus(target, conn)`. The one-shot command calls
-- it with rex.args and no connection; the Enter connection calls it per line.
-- `target` names the exact tab or pane and the client id Rust proved:
-- {host_id, session_id, window_id, block_id, single_pane, client_id, check_attached}.
-- `conn` exists only on a connection that verified its host itself:
-- {host_id, emit, attach_on_demand}. Nothing in `target` can stand in for it.
-- With attach_on_demand the connection holds no session: this script attaches
-- the target to focus it and names it in conn.attached, which the connection
-- detaches after the reply.
-- Failures are returned, never raised, with what they mean for the Mac:
-- outcome "none" (nothing changed), "unknown" (it may have switched) or
-- "switched" (the select succeeded and a later step failed).
local function call(method, args)
  local value, err = rex.call(method, args)
  if value == nil then error(err, 0) end
  return value
end

local pane_missing = "The selected Rex pane moved or closed. Refresh the picker."
local tab_missing = "The selected Rex tab no longer exists. Refresh the picker."
local function check_view(view)
  if not view or view.session_id ~= target.session_id then
    error("The selected Rex session no longer exists. Refresh the picker.", 0)
  end
  for _, window in ipairs(view.windows or {}) do
    if window.window_id == target.window_id then
      if not target.block_id then return end
      for _, layer in ipairs(window.layers or {}) do
        for _, block in ipairs(layer.blocks or {}) do
          if block.block_id == target.block_id then return end
        end
      end
      error(pane_missing, 0)
    end
  end
  error(tab_missing, 0)
end

-- Bootstrap gets the server identity and this session's exact view in one RPC.
-- Older servers can still provide the two pieces separately.
local function check_destination()
  local opened, err = rex.call("session.bootstrap", {
    event_scope = "session", attach_session_ids = { target.session_id },
  })
  local status, view
  if opened then
    status = opened.server_status
    for _, entry in ipairs(opened.attached_sessions or {}) do
      if entry.view and entry.view.session_id == target.session_id then view = entry.view; break end
    end
  else
    local reason = tostring(err)
    if not reason:find("code=method_not_found", 1, true)
        and not reason:find('unknown field "attach_session_ids"', 1, true) then
      error(err, 0)
    end
    status = call("server.status", {})
  end
  if not status or status.host_id ~= target.host_id then
    error("The Rex host changed. Refresh the picker before switching.", 0)
  end
  if not opened then view = call("session.attach", { session_id = target.session_id }).view end
  check_view(view)
end

-- A connection that verified this host checks the exact tab, or the exact pane
-- of a pane row or a single-pane tab, with one scoped lookup. It needs no
-- attachment. Returns false only when the server lacks the method.
local function resolve_destination()
  local found, err
  if target.block_id then
    found, err = rex.call("target.resolve", {
      kinds = {"block"}, queries = {target.block_id},
      scope = { session = target.session_id, window = target.window_id },
    })
  else
    found, err = rex.call("target.resolve", {
      kinds = {"window"}, queries = {target.window_id}, scope = { session = target.session_id },
    })
  end
  if not found then
    if tostring(err):find("code=method_not_found", 1, true) then return false end
    error(err, 0)
  end
  local result = (found.results or {})[1]
  local match = result and result.status == "resolved" and result.target
  if not match or match.session_id ~= target.session_id or match.window_id ~= target.window_id
      or (target.block_id and match.block_id ~= target.block_id) then
    -- Shown to the person, never parsed.
    local reason = type(result) == "table" and type(result.reason) == "string" and result.reason or ""
    local text = target.block_id and pane_missing or tab_missing
    error(reason:find("%S") and text .. " (" .. reason .. ")" or text, 0)
  end
  return true
end

-- The target session on this connection, for focus. The Enter connection
-- detaches it after the reply.
local function attach_view()
  conn.attached = target.session_id
  return call("session.attach", { session_id = target.session_id }).view
end

local verified = conn ~= nil and type(conn.host_id) == "string" and conn.host_id == target.host_id
local checked, check_error = pcall(function()
  if verified and resolve_destination() then return end
  if verified and conn.attach_on_demand then
    -- A server without target.resolve. The host is verified, and a bootstrap
    -- would leave this idle connection subscribed to the session's events.
    check_view(attach_view())
  else
    check_destination()
  end
end)
if not checked then return { error = tostring(check_error), outcome = "none" } end

local client_id = target.client_id
if type(client_id) ~= "string" or not client_id:match("^client:.+") then
  return { error = "The picker did not name this Mac's Rex connection.", outcome = "none" }
end

-- Only a session not yet known to be attached for this exact id is checked.
-- Nothing is sent when the check fails; Rust then looks the id up again.
local attached_checked = false
if target.check_attached then
  local listed = rex.call("client.list", {kinds = {"app"}, session_id = target.session_id})
  local match, valid = nil, type(listed) == "table" and type(listed.clients) == "table"
  for _, client in ipairs(valid and listed.clients or {}) do
    if type(client) ~= "table" then valid = false; break end
    if client.client_id == client_id then
      if match then valid = false; break end
      match = client
    end
  end
  local attached = false
  if valid and match and match.connection_state ~= "lost" and type(match.info) == "table"
      and match.info.kind == "app" and match.info.platform == "macos" and type(match.session_ids) == "table" then
    for _, session_id in ipairs(match.session_ids) do
      if session_id == target.session_id then attached = true; break end
    end
  end
  if not attached then
    return { error = "This Mac's Rex connection has not opened the selected session.",
             outcome = "none", not_attached = true }
  end
  attached_checked = true
end

local function reply(value)
  if attached_checked then value.attached_checked = true end
  return value
end

-- Select the session and tab in one client action. Rex can restore the tab's
-- previous pane during selection, so apply exact pane focus after its reply.
-- The app takes about 5 s to answer for a session it cannot find (M-800).
local performed, perform_error = rex.call("client.perform", {
  client_id = client_id, action = "session.select",
  args = { session_id = target.session_id, window_id = target.window_id },
  origin = "cli", timeout_ms = 7000,
})
if performed == nil then
  local reason = tostring(perform_error)
  -- Exact codes only: a substring test would read session_not_found as not_found.
  local code = reason:match("code=([%w_]+)")
  local failure = { error = reason, code = code, outcome = "unknown" }
  if code == "not_found" then
    -- No connected client has this id, unless the app answered itself.
    failure.stale_client, failure.outcome = true, "none"
  elseif code == "client_unavailable" then
    -- Reconnecting, a full line, or gone while the request waited.
    failure.stale_client = true
  elseif code == "timeout" then
    failure.error = "Rex did not confirm the switch in time: " .. reason
  elseif code == "refused" or code == "not_supported" or code == "bad_request" then
    failure.outcome = "none"
  elseif code == "internal" and reason:find("SessionNotFoundOnServerError", 1, true) then
    failure.outcome = "none"
  end
  return reply(failure)
end
if type(performed) ~= "table" or performed.performed_by ~= client_id then
  return reply({ error = "The originating Rex app did not confirm the selected tab.",
                 outcome = "unknown", stale_client = true })
end

-- The Mac switched. A tab row, or a tab with one pane, can let the picker go
-- now: the pane it lands on is the intended one. A pane of a split tab waits
-- for its exact focus, or keys typed meanwhile could reach another pane.
if conn and conn.emit and (not target.block_id or target.single_pane) then
  conn.emit(reply({ selected = true, focus_pending = true }))
end

local function focus_selection()
  if conn and conn.attach_on_demand then
    -- The Enter connection holds no session while idle: attach this one to
    -- focus it. For a pane of a split tab, the view after the select is the
    -- membership check.
    local attached = attach_view()
    if target.block_id and not target.single_pane then check_view(attached) end
    if target.block_id then
      call("session.focus_block", { session_id = target.session_id, block_id = target.block_id })
    else
      call("session.focus_window", { session_id = target.session_id, window_id = target.window_id })
    end
  elseif target.block_id and target.single_pane then
    -- Its pane was checked before dispatch; this keeps that exact pane even if
    -- the tab was split since the picker opened.
    call("session.focus_block", { session_id = target.session_id, block_id = target.block_id })
  elseif target.block_id then
    local found, err = rex.call("target.resolve", {
      kinds = {"block"}, queries = {target.block_id},
      scope = { session = target.session_id, window = target.window_id },
    })
    if found then
      local result = (found.results or {})[1]
      local pane = result and result.status == "resolved" and result.target
      if not pane or pane.session_id ~= target.session_id or pane.window_id ~= target.window_id
          or pane.block_id ~= target.block_id then
        error(pane_missing, 0)
      end
    elseif tostring(err):find("code=method_not_found", 1, true) then
      check_view(call("session.attach", { session_id = target.session_id }).view)
    else
      error(err, 0)
    end
    call("session.focus_block", { session_id = target.session_id, block_id = target.block_id })
  else
    call("session.focus_window", { session_id = target.session_id, window_id = target.window_id })
  end
end

-- A later step can fail with not_found too; that never reads as a stale id.
local focused, focus_error = pcall(focus_selection)
if not focused then
  return reply({ error = "The session opened, but Rex could not focus the selection: " .. tostring(focus_error),
                 outcome = "switched" })
end
return reply({ selected = true, focused = true })

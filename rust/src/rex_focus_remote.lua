local target = rex.args

local function call(method, args)
  local value, err = rex.call(method, args)
  if value == nil then error(err, 0) end
  return value
end

-- Bootstrap gets the server identity and this session's exact view in one RPC.
-- Older servers can still provide the two pieces separately.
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

local pane_missing = "The selected Rex pane moved or closed. Refresh the picker."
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
  error("The selected Rex tab no longer exists. Refresh the picker.", 0)
end
if not opened then view = call("session.attach", { session_id = target.session_id }).view end
check_view(view)

local function prepared_client()
  local id = target.prepared_client_id
  if type(id) ~= "string" or not id:match("^client:.+") then return end
  -- The picker already obtained this ID from the originating Mac. Check that
  -- exact connection on the destination without fetching its action catalog.
  local listed = rex.call("client.list", {kinds = {"app"}, session_id = target.session_id})
  if type(listed) ~= "table" or type(listed.clients) ~= "table" then return end
  local match
  for _, client in ipairs(listed.clients) do
    if type(client) ~= "table" then return end
    if client.client_id == id then
      if match then return end
      match = client
    end
  end
  if not match or match.connection_state == "lost" or type(match.info) ~= "table"
      or match.info.kind ~= "app" or match.info.platform ~= "macos" or type(match.session_ids) ~= "table" then return end
  for _, session_id in ipairs(match.session_ids) do
    if session_id == target.session_id then return id end
  end
end

local function identify_client()
  -- The app identifies its destination connection without changing what it shows.
  -- Allow 12 seconds for Apple Events and 5 for each local configuration call.
  local identified, identify_error = rex.exec(target.identify, { timeout = 23 })
  if not identified then error(identify_error, 0) end
  if not identified.ok then
    error(identified.stderr ~= "" and identified.stderr or "Could not identify the Rex app's connection.", 0)
  end
  local proof = rex.json.decode(identified.stdout)
  if type(proof) ~= "table" or type(proof.client_id) ~= "string"
      or not proof.client_id:match("^client:.+") then
    error("The originating Rex app did not identify its connection to the selected session.", 0)
  end
  return proof.client_id
end

-- Select the session and tab in one client action. Rex can restore the tab's
-- previous pane during selection, so apply exact pane focus after its reply.
local prepared = prepared_client()
local client_id = prepared or identify_client()
local performed = call("client.perform", {
  client_id = client_id, action = "session.select",
  args = { session_id = target.session_id, window_id = target.window_id },
  origin = "cli", timeout_ms = 5000,
})
if performed.performed_by ~= client_id then
  error("The originating Rex app did not confirm the selected tab.", 0)
end
local function focus()
  if target.block_id then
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

local ok, focus_error = pcall(focus)
if not ok then error("The session opened, but Rex could not focus the selection: " .. tostring(focus_error), 0) end
return { focused = true, prepared_client_used = prepared ~= nil }

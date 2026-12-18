-- Loaded by the native coordinator or embedded in imux's direct CLI fallback.
-- Selection is strictly scoped by the CLI or the resident child's attachment. Cancellation is
-- best effort: an origin closed while filtering must not strand an error float.
local function already_restored(args, window)
  if not window.focused_block_id then return false end
  if window.focused_block_id == args.picker_block_id then
    -- Standalone picker still open above a tile that Rex kept zoomed.
    return window.tiled_zoomed_block_id and not args.origin_zoomed_block_id
  end
  -- Closing a float normally restores focus. Respect an intentional pane
  -- change, and avoid reselecting a tab that is already focused.
  if window.focused_block_id == args.block_id and args.origin_zoomed_block_id == args.block_id
      and window.zoomed_block_id ~= args.block_id and window.tiled_zoomed_block_id ~= args.block_id then
    -- Legacy servers lose zoom on focus changes. A floating origin can
    -- also lose its own zoom above a zoomed tile.
    rex.session.zoom_block { session_id = args.session_id, block_id = args.block_id, zoom = true }
  end
  return true
end

local function activate(args)
if args.check_client then
  -- The Mac app may have disconnected while the picker was open. Do not
  -- change shared focus for a client that can no longer show the result.
  local listed, err = rex.call("client.list", { kinds = { "app" } })
  if not listed then error(err, 0) end
  local connected = false
  for _, client in ipairs(listed.clients or {}) do
    if client.client_id == args.client_id and client.connection_state ~= "lost" then
      connected = true
      break
    end
  end
  if not connected then error("The Rex app disconnected. Reopen the picker from Rex.", 0) end
end
if args.restore then
  local listed, list_err = rex.call("session.attach_all", { event_scope = "session" })
  if listed == nil then error(list_err, 0) end
  local session_found = false
  for _, session in ipairs(listed.sessions or {}) do
    if session.session_id == args.session_id then session_found = true end
  end
  if not session_found then return end
end
local view, err
if args.check_client then
  -- Native jumps have no --session. Attach to this exact ID and reuse
  -- the current view returned by Rex for the normal membership checks.
  local attached, attach_error = rex.call("session.attach", { session_id = args.session_id })
  if not attached then error(attach_error, 0) end
  if not attached.view or attached.view.session_id ~= args.session_id then
    error("The selected Rex session is no longer available. Refresh the picker.", 0)
  end
  view = attached.view
else
  view, err = rex.session.view{ session_id = args.session_id }
end
if view == nil then
  if args.restore then return end
  error(err, 0)
end

-- A persistent picker may have swapped the origin into another window.
-- Cancellation follows that exact block; ordinary selections remain strict.
local original_window = args.window_id
if args.restore and args.block_id then
  if view.active_window_id and view.active_window_id ~= original_window then return end
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        if block.block_id == args.block_id then args.window_id = window.window_id end
      end
    end
  end
end

local window_found = args.window_id == nil
local block_found = args.block_id == nil
local zoom_found = false
for _, window in ipairs(view.windows or {}) do
  if args.window_id == nil or window.window_id == args.window_id then
    window_found = true
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        if block.block_id == args.block_id then
          block_found = true
          if args.restore and window.window_id == original_window and already_restored(args, window) then return end
        end
        if block.block_id == args.origin_zoomed_block_id then zoom_found = true end
      end
    end
  end
end
if not window_found then
  if args.restore then return end
  error("The selected Rex window no longer exists", 0)
end
if not block_found then
  if args.restore then return end
  error("The selected Rex pane no longer exists", 0)
end

-- Once focus or client.perform is in flight, a transport error can leave
-- the Mac on either tab. Let the native picker suppress duplicate Enter.
if args.check_client then args.dispatched = true end
if args.block_id ~= nil then
  local focused, focus_err = rex.session.focus_block{
    session_id = args.session_id, block_id = args.block_id,
  }
  if focused == nil then
    if args.restore then return end
    error(focus_err, 0)
  end
elseif args.window_id ~= nil then
  local focused, focus_err = rex.session.focus_window{
    session_id = args.session_id, window_id = args.window_id,
  }
  if focused == nil then
    if args.restore then return end
    error(focus_err, 0)
  end
end

local selection = { session_id = args.session_id }
if args.window_id ~= nil then selection.window_id = args.window_id end
local performed, perform_err = rex.call("client.perform", {
  client_id = args.client_id,
  action = "session.select",
  args = selection,
  origin = "cli",
  timeout_ms = 5000,
})
if performed == nil then error(perform_err, 0) end
if args.check_client and performed.performed_by ~= args.client_id then
  error("The originating Rex app did not confirm the switch.", 0)
end

-- Successful navigation must never inherit the old pane's zoom state.
if args.restore and args.origin_zoomed_block_id ~= nil and zoom_found then
  rex.session.zoom_block{
    session_id = args.session_id,
    block_id = args.origin_zoomed_block_id,
    zoom = true,
  }
end
end

return function(args)
  if not args.check_client then return activate(args) end
  local ok, failure = pcall(activate, args)
  if not ok then
    return { failure = tostring(failure), outcome = args.dispatched and "unknown" or "none" }
  end
  return { selected = true }
end

-- Local AppKit entry points; terminal actions remain available separately.
local M = {}

local function encode(value)
  return (value:gsub("[^A-Za-z0-9._~-]", function(byte)
    return string.format("%%%02X", byte:byte())
  end))
end

local function readable(path)
  local file = io.open(path, "rb")
  if not file then return false end
  file:close()
  return true
end

-- The open trace's origin field (M-802); anything else is reported as "other".
local telemetry_origins = { key = true, palette = true, cli = true }

local rex_context_env = {
  REX_CLIENT = false, REX_SESSION = false, REX_WINDOW = false, REX_BLOCK = false, REX_SERVER = false,
}

-- The bundle files every trigger needs; feature markers are checked after these.
local bundle_files = { "MacOS/InterdimuxPicker", "Helpers/imux", "Resources/build-stamp" }

local function rex_binary(options)
  local explicit = options.rex_binary or os.getenv("INTERDIMUX_REX_BIN")
  if explicit and explicit ~= "" then return explicit end
  for directory in (os.getenv("PATH") or ""):gmatch("[^:]+") do
    local path = directory .. "/rex"
    if readable(path) then return path end
  end
  local suffix = "/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
  for _, parent in ipairs({ "/Applications", (os.getenv("HOME") or "") .. "/Applications" }) do
    for _, app in ipairs({ "Rex Beta.app", "Rex.app" }) do
      local path = parent .. "/" .. app .. suffix
      if readable(path) then return path end
    end
  end
  error("Cannot find the Rex CLI; set INTERDIMUX_REX_BIN", 0)
end

function M.setup(options)
  options = options or {}
  local root = assert(options.root, "interdimux_macos.setup requires its checkout root")
  local app = root .. "/macos/build/Interdimux Picker.app"
  -- Each trigger carries `press=<load token>-<n>` for correlating trace
  -- records. A configuration reload makes a new token and restarts n.
  -- Telemetry must never keep the actions from registering.
  local made, load_token = pcall(function()
    local token = string.format("%x", os.time())
    if type(os.clock) == "function" then
      token = token .. string.format("%x", math.floor(os.clock() * 1e6))
    end
    return token
  end)
  if not made then load_token = "0" end
  local presses = 0

  local function app_clients(origin_server)
    if not origin_server then return rex.call("client.list", { kinds = { "app" } }) end
    -- The key action runs in the home server, while its Rex API calls route
    -- to the server that owns the focused pane. Look up the app's home client
    -- locally and let the picker collect the remote sessions in the background.
    local result, run_error = rex.exec({ rex_binary(options), "--autostart=false", "--color=never",
      "--timeout=1s", "api", "call", "client.list", '{"kinds":["app"]}',
    }, { env = rex_context_env, timeout = 2 })
    if not result then return nil, run_error end
    if not result.ok then return nil, "Could not list local Rex app clients: " .. result.stderr end
    return rex.json.decode(result.stdout)
  end

  -- Rex supplies the calling connection's ID. A later key or palette action
  -- from that connection proves it is still live; a new ID is checked afresh.
  local last_app_caller
  local function local_app_id(ctx, arguments, optional)
    local override = arguments and arguments.client_id
    local client_id = override or ctx.client_id
    local interactive = not override and (ctx.origin == "key" or ctx.origin == "palette")
    if interactive and client_id and client_id == last_app_caller then return client_id end
    local listed, list_error = app_clients(ctx.server)
    if not listed then error(list_error, 0) end
    for _, client in ipairs(listed.clients or {}) do
      if client.client_id == client_id and client.connection_state ~= "lost" then
        local principal, info = client.principal or {}, client.info or {}
        if info.platform == "macos" and principal.kind == "peer" and principal.transport == "unix"
            and (principal.path == nil or (type(principal.path) == "table" and next(principal.path) == nil)) then
          if interactive then last_app_caller = client_id end
          return client_id
        end
      end
    end
    if last_app_caller == client_id then last_app_caller = nil end
    if optional then return nil end
    error("The native picker requires a local macOS Rex app. CLI callers must pass client_id=<local app ID> (-C is not action context).", 0)
  end

  local function launch(ctx, arguments, host, verified_id)
    -- os.clock is undocumented in Rex's config Lua but measured as a wall
    -- clock there, so this action's own time (lua_ms) is best effort.
    local clock = type(os.clock) == "function" and os.clock or nil
    local started = clock and clock()
    local standalone = host == "health" or host == "jobs"
    if not standalone and (not ctx.session_id or (not ctx.server and not ctx.block_id)) then
      error("Open the native picker from a focused Rex pane", 0)
    end
    local client_id = verified_id or local_app_id(ctx, arguments)
    local url = "interdimux-picker://" .. host .. "?client_id=" .. encode(client_id)
    if standalone then
      if ctx.session_id and not ctx.server then url = url .. "&session_id=" .. encode(ctx.session_id) end
    elseif ctx.server then
      url = url .. "&origin_server=" .. encode(ctx.server) .. "&origin_session_id=" .. encode(ctx.session_id)
      -- Rex may supply only the session when invoked from a remote palette.
      if ctx.block_id then url = url .. "&origin_block_id=" .. encode(ctx.block_id) end
      if type(ctx.window_id) == "string" and ctx.window_id ~= "" then
        url = url .. "&origin_window_id=" .. encode(ctx.window_id)
      end
    else
      local placed, list_error = rex.call("session.list_blocks", { session_id = ctx.session_id })
      if not placed then error(list_error, 0) end
      local window_id
      for _, block in ipairs(placed.blocks or {}) do
        if block.block_id == ctx.block_id and block.placement == "placed" then
          window_id = block.window_id
          break
        end
      end
      if not window_id then error("The originating Rex pane no longer exists", 0) end
      url = url .. "&session_id=" .. encode(ctx.session_id) .. "&window_id=" .. encode(window_id)
        .. "&block_id=" .. encode(ctx.block_id)
    end
    -- The hotkey already proved the exact local app and origin. Launch
    -- Services can deliver its URL directly, without two Python startups,
    -- another client-list CLI, or a source-tree walk on every keypress.
    -- open.sh --check-build remains the explicit development staleness audit.
    for _, file in ipairs(bundle_files) do
      if not readable(app .. "/Contents/" .. file) then
        error("Build the native picker first: " .. root .. "/macos/build.sh", 0)
      end
    end
    if not verified_id and (standalone or host == "schedule") and not readable(app .. "/Contents/Resources/native-tools") then
      error("Rebuild the picker for native tools: " .. root .. "/macos/build.sh", 0)
    end
    -- A bundle built with the socket trigger hands the URL to its resident
    -- picker through `imux macos-poke`, which runs the same `open` itself
    -- when nothing listens. `direct_trigger = false` keeps Launch Services.
    local direct = options.direct_trigger ~= false and readable(app .. "/Contents/Resources/socket-trigger")
    -- rex.server only knows labels supplied by the calling app. Pass those
    -- names as a hint for choosing between CLI aliases of the same host.
    -- Leave room for telemetry under the picker's 16 KiB trigger limit.
    if not (arguments and arguments.client_id) and rex.servers then
      local ok, field = pcall(function()
        local names = rex.servers()
        return "&app_servers=" .. encode(#names == 0 and "[]" or rex.json.encode(names))
      end)
      if ok and #url + #field <= 16 * 1024 - 128 then url = url .. field end
    end
    -- Telemetry goes last, after the context keys: origin, press, lua_ms.
    -- Older pickers ignore these keys. Nothing runs after the start below.
    presses = presses + 1
    url = url .. "&origin=" .. (telemetry_origins[ctx.origin] and ctx.origin or "other")
      .. "&press=" .. load_token .. "-" .. string.format("%d", presses)
    local lua_ms = started and (clock() - started) * 1000
    if lua_ms and lua_ms >= 0 and lua_ms < 10000 then
      url = url .. "&lua_ms=" .. string.format("%.2f", lua_ms)
    end
    local function start(argv)
      return rex.exec.start(argv, {
        detach = true, stdout = false, stderr = false,
        env = rex_context_env,
      })
    end
    local open_argv = { "/usr/bin/open", "-g", "-a", app, url }
    local job, launch_error = start(direct and { app .. "/Contents/Helpers/imux", "macos-poke", app, url } or open_argv)
    if not job and direct then job, launch_error = start(open_argv) end
    if not job then error(launch_error, 0) end
  end
  local function register(name, title, description, host)
    rex.action {
      name = name, title = "Interdimux: " .. title,
      category = "Interdimux", keywords = "interdimux imux native macos " .. host,
      description = description, args = { client_id = "string?" },
      run = function(ctx, arguments) launch(ctx, arguments, host) end,
    }
  end
  register("interdimux_macos", "Native macOS Picker", "Search and switch sessions, tabs and panes", "open")
  register("interdimux_macos_dashboard", "Native macOS Dashboard", "Open Interdimux actions and tools", "dashboard")

  -- Use the same entry points for the Rex palette and the AppKit dashboard.
  -- Older bundles have no direct tool URLs. Keep their actions usable until
  -- the picker is rebuilt, and preserve the terminal path for non-Mac apps.
  local companion = package.loaded["interdimux.rex.companion"]
  if companion and companion.root == root then
    local routes = { dashboard = "dashboard", agents = "attention", rename = "rename", kill = "close",
      swap = "swap", zoom = "zoom", send = "send", dirs = "projects",
      schedule = "schedule", jobs = "jobs", doctor = "health" }
    companion.open = function(ctx, arguments, mode)
      local host = routes[mode]
      if not host or not readable(app .. "/Contents/Resources/native-tools") then return false end
      local client_id = local_app_id(ctx, arguments, true)
      if not client_id then return false end
      launch(ctx, arguments, host, client_id)
      return true
    end
  else
    register("interdimux_macos_schedule", "Schedule", "Send text or a key to a local pane later", "schedule")
    register("interdimux_macos_jobs", "Jobs", "Inspect or cancel scheduled sends", "jobs")
    register("interdimux_macos_health", "Health", "Check Rex and Interdimux setup", "health")
  end

  -- The app has a different client ID on each server. The helper names the
  -- destination, then a PID-targeted Apple Event asks this Mac's own connection
  -- to identify itself there while the originating tab is still displayed.
  local function register_lookup(name, title, background)
    -- A late response for a highlighted row must not replace an explicit
    -- selection's request on this Mac, even when both lookups overlap.
    local requests = {}
    local function identify(ctx, args)
      if args and args.phase then
        if not args.client_id or not args.token or args.token == "" then
          error("Invalid remote picker request.", 0)
        end
        if args.phase == "prepare" and args.host and args.host_id and args.session_id then
          requests[args.client_id] = { token = args.token, host = args.host, host_id = args.host_id,
            session_id = args.session_id }
          return
        end
        local request = requests[args.client_id]
        if args.phase == "take" and request and request.token == args.token
            and (request.remote_client or request.error) then
          requests[args.client_id] = nil
          if request.remote_client then return { client_id = request.remote_client } end
          return { error = request.error }
        end
        error("The remote picker request changed. Reopen the picker.", 0)
      end

      local request = requests[ctx.client_id]
      if not request then
        if background then return end -- A reload can discard a pending preparation.
        error("Reopen the picker from the Rex app.", 0)
      end
      request.remote_client, request.error = nil, nil
      -- The picker's Apple Event no longer reads the host and session first
      -- (M-796), so this action's own failure is kept for `take`, once.
      local available, server = pcall(rex.server, request.host)
      if not available then
        request.error = "Connect this Rex app to " .. request.host .. ", then reopen the picker."
        return
      end
      local ok, failure = pcall(function()
        local status, status_error = server.call("server.status", {})
        if not status then error(status_error, 0) end
        if status.host_id ~= request.host_id then error("The Rex host changed. Refresh the picker.", 0) end
        local attached, attach_error = server.call("session.attach", { session_id = request.session_id })
        if not attached then error(attach_error, 0) end
        if not attached.view or attached.view.session_id ~= request.session_id or not attached.client_id then
          error("The selected Rex session is no longer available. Refresh the picker.", 0)
        end
        request.remote_client = attached.client_id
      end)
      if not ok then
        request.error = tostring(failure)
        -- Rex shows raised errors even for speculative Apple Events. The
        -- helper collects a failed preparation through take and can retry on Enter.
        if not background then error(failure, 0) end
      end
    end
    rex.action {
      name = name, title = title, category = "Interdimux", run = identify,
      args = { phase = "string?", token = "string?", client_id = "string?", host = "string?",
               host_id = "string?", session_id = "string?" },
    }
  end
  register_lookup("interdimux_macos_remote_client", "Identify Remote Picker Connection")
  register_lookup("interdimux_macos_prepare_remote_client", "Prepare Remote Picker Connection", true)
  rex.bind(options.key or "ctrl+b>f", "interdimux_macos")
  rex.bind(options.dashboard_key or "ctrl+b>g", "interdimux_macos_dashboard")

  -- Prewarm (M-809): start the picker hidden at configuration load, so the
  -- first press finds it running with cached rows. A running picker treats
  -- this as a no-op. `-g` keeps focus where it is and `--prewarm` keeps the
  -- panel hidden; `-j` is left out, since a hidden app may keep its panel
  -- hidden later. `rex config check` and reload run it too. Only a bundle with
  -- the `prewarm` marker understands it; `prewarm = false` opts out. Nothing
  -- here may keep the actions and bindings above from loading.
  if options.prewarm ~= false then
    pcall(function()
      for _, file in ipairs(bundle_files) do
        if not readable(app .. "/Contents/" .. file) then return end
      end
      if not readable(app .. "/Contents/Resources/prewarm") then return end
      rex.exec.start({ "/usr/bin/open", "-g", "-a", app, "interdimux-picker://prewarm", "--args", "--prewarm" },
        { detach = true, stdout = false, stderr = false, env = rex_context_env })
    end)
  end
end

return M

-- Optional macOS binding: mocked Rex only, with no process or UI launches.
local root = arg[1] or "."
local started
local terminal_actions = { interdimux_schedule = {}, interdimux_jobs = {}, interdimux_health = {} }
local actions, bindings = {}, { ["ctrl+b>w"] = "interdimux" }
for name, definition in pairs(terminal_actions) do actions[name] = definition end
local checked_files, list_calls, block_calls, local_list_calls = {}, 0, 0, 0
local missing_file, expected_session = nil, "session"
local real_open = io.open
io.open = function(path, mode)
  assert(mode == "rb")
  checked_files[#checked_files + 1] = path
  if path == missing_file then return nil, "missing" end
  return { close = function() end }
end
local clients = {
  { client_id = "app", info = { platform = "macos" }, principal = { kind = "peer", transport = "unix" } },
  { client_id = "remote", info = { platform = "macos" }, principal = { kind = "peer", transport = "unix", path = { "login-server" } } },
  { client_id = "ios", info = { platform = "ios" }, principal = { kind = "peer", transport = "unix" } },
  { client_id = "lost", info = { platform = "macos" }, principal = { kind = "peer", transport = "unix" }, connection_state = "lost" },
}
local blocks = {
  { window_id = "wrong-window", block_id = "other-pane", placement = "placed" },
  { window_id = "exact-window", block_id = "origin-pane", placement = "placed" },
  { block_id = "detached-pane", placement = "detached" },
  { window_id = "wrong-window", block_id = "unknown-placement", placement = "unknown" },
}
local start_error, local_list_error
-- Every start attempt, and how many of the next starts fail (M-805's fallback).
local starts, start_failures = {}, 0
-- The order of Rex calls and process starts within one action.
local events = {}
-- Telemetry follows the context keys, last and in order: origin, press, lua_ms.
local function split_telemetry(url)
  local base, origin, press, lua_ms = url:match("^(.-)&origin=(%l+)&press=([%x]+%-%d+)&lua_ms=(%d+%.%d%d)$")
  if not base then
    base, origin, press = url:match("^(.-)&origin=(%l+)&press=([%x]+%-%d+)$")
  end
  assert(base, "trigger telemetry must come last, in order: " .. url)
  assert(not press:find("%u"), "press tokens are lowercase hex")
  return base, { origin = origin, press = press, lua_ms = lua_ms }
end
local function strip_telemetry(url) return (split_telemetry(url)) end
local app = root .. "/macos/build/Interdimux Picker.app"
local sender = app .. "/Contents/Helpers/imux"
local marker = app .. "/Contents/Resources/socket-trigger"
-- The trigger URL is the last argument of both the sender and `open`.
local function trigger_url(launch) return launch.command[#launch.command] end
rex = {
  action = function(definition) actions[definition.name] = definition end,
  bind = function(key, name) bindings[key] = name end,
  call = function(method, args)
    events[#events + 1] = method
    if method == "session.list_blocks" then
      assert(args.session_id == expected_session)
      block_calls = block_calls + 1
      return { blocks = blocks }
    end
    assert(method == "client.list" and #args.kinds == 1 and args.kinds[1] == "app")
    list_calls = list_calls + 1
    return { clients = clients }
  end,
  json = { decode = function(data)
    assert(data == "local-client-list")
    return { clients = clients }
  end },
  exec = setmetatable({
    start = function(command, options)
      events[#events + 1] = "start"
      starts[#starts + 1] = { command = command, options = options }
      if start_error then return nil, start_error end
      if start_failures > 0 then
        start_failures = start_failures - 1
        return nil, "cannot start the sender"
      end
      started = { command = command, options = options }
      return {}
    end,
  }, { __call = function(_, command, options)
    events[#events + 1] = "exec"
    local_list_calls = local_list_calls + 1
    assert(table.concat(command, "|") == '/path/to/rex|--autostart=false|--color=never|--timeout=1s|api|call|client.list|{"kinds":["app"]}')
    assert(options.env.REX_SERVER == false and options.env.REX_SESSION == false and options.timeout == 2)
    if local_list_error then return { ok = false, stderr = local_list_error } end
    return { ok = true, stdout = "local-client-list" }
  end }),
}
dofile(root .. "/integrations/rex_macos.lua").setup { root = root, rex_binary = "/path/to/rex" }
assert(bindings["ctrl+b>f"] == "interdimux_macos" and bindings["ctrl+b>g"] == "interdimux_macos_dashboard")
assert(bindings["ctrl+b>w"] == "interdimux" and bindings["ctrl+b>u"] == nil,
  "native defaults must leave terminal/optional alias bindings untouched")
for name, definition in pairs(terminal_actions) do
  assert(actions[name] == definition, "terminal Schedule/Jobs/Health actions must remain registered")
end

local function check_action(name, host)
  local action = assert(actions[name])
  checked_files, list_calls, block_calls, local_list_calls = {}, 0, 0, 0
  expected_session = "session"
  blocks[2].window_id, blocks[2].block_id = "exact-window", "origin-pane"
  local origin = { client_id = "app", session_id = "session", block_id = "origin-pane" }
  events = {}
  action.run(origin)
  assert(table.concat(started.command, "|", 1, 3) == sender .. "|macos-poke|" .. app and #started.command == 4
    and strip_telemetry(started.command[4])
      == "interdimux-picker://" .. host .. "?client_id=app&session_id=session&window_id=exact-window&block_id=origin-pane",
    "a bundle with the socket trigger must start its sender with the app and the URL")
  assert(events[#events] == "start" and #events == 3, "the trigger start must be the action's last step")
  assert(#checked_files == 4 and checked_files[4] == marker and list_calls == 1 and block_calls == 1
    and local_list_calls == 0,
    "hotkey must only inspect the bundle and use existing Rex calls, without a blocking child process")
  assert(started.options.detach and started.options.stdout == false and started.options.stderr == false)
  assert(started.options.env.REX_CLIENT == false and started.options.env.REX_SERVER == false)
  for _, client_id in ipairs({ "remote", "ios", "lost", "cli", "missing" }) do
    checked_files, started = {}, nil
    local ok, err = pcall(action.run, { client_id = client_id, session_id = "session", block_id = "origin-pane" })
    assert(not ok and tostring(err):find("local macOS Rex app", 1, true))
    assert(#checked_files == 0 and not started, "unsupported clients must fail before reading or spawning anything")
  end
  local cli = { client_id = "cli", session_id = "session", block_id = "origin-pane" }
  action.run(cli, { client_id = "app" })
  assert(trigger_url(started):find("client_id=app&", 1, true) and cli.client_id == "cli",
    "explicit app target must not mutate caller context")
  for _, file in ipairs({ "MacOS/InterdimuxPicker", "Helpers/imux", "Resources/build-stamp" }) do
    missing_file, started = app .. "/Contents/" .. file, nil
    local ok, err = pcall(action.run, origin)
    assert(not ok and tostring(err):find("Build the native picker first", 1, true) and not started,
      "missing bundle parts must produce a visible error before launch")
  end
  missing_file, start_error = nil, "cannot start launcher"
  local ok, err = pcall(action.run, origin)
  assert(not ok and tostring(err):find(start_error, 1, true))
  start_error = nil
  for _, block_id in ipairs({ "closed-pane", "detached-pane", "unknown-placement" }) do
    started = nil
    ok, err = pcall(action.run, { client_id = "app", session_id = "session", block_id = block_id })
    assert(not ok and tostring(err):find("originating Rex pane", 1, true) and not started)
  end
  assert(not pcall(action.run, { client_id = "app" }), "missing origin must fail early")

  -- URL fields are bytes, not a shell command. Quotes, Unicode, metacharacters,
  -- and delimiters must round-trip without creating extra query parameters.
  local hostile = "session:a & b/é?$(touch nope)#fragment'\"+%東京"
  expected_session = hostile
  local hostile_block = "block:[]'\"&é"
  blocks[2].window_id, blocks[2].block_id = "window:+/東京", hostile_block
  action.run { client_id = "app", session_id = hostile, block_id = hostile_block }
  local values, count = {}, 0
  for key, value in strip_telemetry(trigger_url(started)):gmatch("[?&]([^=]+)=([^&]+)") do
    count = count + 1
    values[key] = value:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
  end
  assert(count == 4 and values.client_id == "app" and values.session_id == hostile
    and values.window_id == blocks[2].window_id and values.block_id == hostile_block)
  assert(trigger_url(started):find("interdimux-picker://" .. host .. "?", 1, true) == 1)
  assert(#started.command == 4 and started.command[3] == app, "launch arguments must remain separate")

  checked_files, list_calls, block_calls, local_list_calls, started = {}, 0, 0, 0, nil
  local remote = { client_id = "app", server = "dev & build", session_id = "session:remote", block_id = "block:/é" }
  action.run(remote)
  assert(strip_telemetry(trigger_url(started)) == "interdimux-picker://" .. host
    .. "?client_id=app&origin_server=dev%20%26%20build&origin_session_id=session%3Aremote&origin_block_id=block%3A%2F%C3%A9")
  assert(#checked_files == 4 and list_calls == 0 and block_calls == 0 and local_list_calls == 1,
    "a remote-origin launch must not issue any host-routed API calls")
  remote.window_id = "window:remote tab"
  action.run(remote)
  assert(strip_telemetry(trigger_url(started)):match("&origin_window_id=window%%3Aremote%%20tab$"),
    "a known remote tab must round-trip without an additional API lookup")
  remote.block_id, remote.window_id = nil, nil
  action.run(remote)
  assert(strip_telemetry(trigger_url(started)) == "interdimux-picker://" .. host
    .. "?client_id=app&origin_server=dev%20%26%20build&origin_session_id=session%3Aremote"
    and list_calls == 0 and block_calls == 0,
    "a remote palette with only a session must launch without waiting for the host")
  remote.client_id, started = "remote", nil
  ok, err = pcall(action.run, remote)
  assert(not ok and tostring(err):find("local macOS Rex app", 1, true) and not started)
  remote.client_id, local_list_error = "app", "local lookup failed"
  ok, err = pcall(action.run, remote)
  assert(not ok and tostring(err):find(local_list_error, 1, true) and not started)
  local_list_error = nil
end
check_action("interdimux_macos", "open")
check_action("interdimux_macos_dashboard", "dashboard")
local integration = dofile(root .. "/integrations/rex_macos.lua")
-- Standalone tools must work without a focused pane, including when there
-- is no session to inspect. Scheduling still requires a workspace.
for _, tool in ipairs({ "health", "jobs" }) do
  local before = block_calls
  actions["interdimux_macos_" .. tool].run { client_id = "app", origin = "palette" }
  assert(block_calls == before and strip_telemetry(trigger_url(started)) ==
    "interdimux-picker://" .. tool .. "?client_id=app")
end
assert(not pcall(actions.interdimux_macos_schedule.run, { client_id = "app", origin = "key" }))
missing_file, started = app .. "/Contents/Resources/native-tools", nil
local built, message = pcall(actions.interdimux_macos_health.run, { client_id = "app", origin = "palette" })
assert(not built and tostring(message):find("Rebuild the picker", 1, true) and not started)
missing_file = nil

-- Use the same registration order as the documented two-module setup.
-- Reuse the existing actions so Rex shows only one entry per command.
do
  local options = { root = root, rex_binary = "/path/to/rex", prewarm = false, key = "ctrl+b>w" }
  dofile(root .. "/integrations/rex.lua").setup(options)
  local health = actions.interdimux_health
  integration.setup { root = root, rex_binary = "/path/to/rex", prewarm = false }
  assert(actions.interdimux_health == health and bindings["ctrl+b>w"] == "interdimux")
  expected_session = "session"
  blocks[2].window_id, blocks[2].block_id = "exact-window", "origin-pane"
  local origin = { client_id = "app", origin = "palette", session_id = "session", block_id = "origin-pane" }
  for name, host in pairs({ dashboard = "dashboard", agents = "attention", rename = "rename",
      kill = "close", swap = "swap", zoom = "zoom", send = "send", dirs = "projects",
      schedule = "schedule", jobs = "jobs", health = "health" }) do
    started = nil
    actions["interdimux_" .. name].run(origin)
    assert(started and trigger_url(started):find("picker://" .. host .. "?", 1, true),
      name .. " must launch the native " .. host .. " surface")
  end
  local bridge = package.loaded["interdimux.rex.companion"]
  started = nil
  assert(not bridge.open(origin, nil, "switch"))
  assert(not bridge.open({ client_id = "ios", origin = "key" }, nil, "doctor"))
  missing_file = app .. "/Contents/Resources/native-tools"
  assert(not bridge.open(origin, nil, "jobs") and not started)
  missing_file = nil
end
local config = { root = root, rex_binary = "/path/to/rex" }
integration.setup(config)
local remote_key = { origin = "key", client_id = "app", server = "build", session_id = "session:remote" }
local_list_calls = 0
actions.interdimux_macos.run(remote_key)
assert(local_list_calls == 1, "first remote hotkey must verify its originating app")
remote_key.origin = "palette"
actions.interdimux_macos_dashboard.run(remote_key, {})
assert(local_list_calls == 1 and trigger_url(started):find("picker://dashboard?", 1, true),
  "a repeated action from the same connected app must not start a validation CLI")
local_list_error = "unavailable"
for _, call in ipairs({
    { remote_key, { client_id = "app" } },
    { { origin = "cli", client_id = "app", server = "build", session_id = "s" } },
    { { origin = "key", client_id = "reconnected", server = "build", session_id = "s" } },
}) do
  started = nil
  local ok, err = pcall(actions.interdimux_macos.run, call[1], call[2])
  assert(not ok and tostring(err):find("unavailable", 1, true) and not started,
    "an override, CLI request or new connection must obtain its own verification")
end
local_list_error = nil
clients[1].connection_state = "lost"
assert(not pcall(actions.interdimux_macos.run, remote_key, { client_id = "app" }))
assert(not pcall(actions.interdimux_macos.run, remote_key),
  "fresh evidence of disconnection must clear the previously verified caller")
clients[1].connection_state = nil
integration.setup(config)
local_list_calls = 0
expected_session = "session"
blocks[2].window_id, blocks[2].block_id = "exact-window", "origin-pane"
actions.interdimux_macos.run { origin = "key", client_id = "app", session_id = "session", block_id = "origin-pane" }
actions.interdimux_macos.run(remote_key)
assert(local_list_calls == 0, "a key verified in a local tab must be reusable from a remote tab")
integration.setup(config)
actions.interdimux_macos.run(remote_key)
assert(local_list_calls == 1, "reloading the configuration must clear the verified caller")

-- Only the app's own request knows which CLI host labels its actions can use.
rex.servers = function() return { "dev & build", "東京" } end
rex.json.encode = function(names)
  assert(names[1] == "dev & build" and names[2] == "東京")
  return '["dev & build","東京"]'
end
actions.interdimux_macos.run(remote_key)
assert(strip_telemetry(trigger_url(started)):find("&app_servers=%5B%22dev%20%26%20build%22%2C%22%E6%9D%B1%E4%BA%AC%22%5D", 1, true))
rex.json.encode = function() return string.rep("a", 16 * 1024) end
actions.interdimux_macos.run(remote_key)
assert(not trigger_url(started):find("app_servers", 1, true), "long server lists must not break the trigger")
rex.servers = function() return {} end
actions.interdimux_macos_dashboard.run { origin = "palette", client_id = "app", session_id = "session", block_id = "origin-pane" }
assert(strip_telemetry(trigger_url(started)):find("&app_servers=%5B%5D", 1, true))
actions.interdimux_macos.run(remote_key, { client_id = "app" })
assert(not trigger_url(started):find("app_servers", 1, true), "an override cannot supply the app's servers")
rex.servers = function() error("unavailable") end
actions.interdimux_macos.run(remote_key)
assert(not trigger_url(started):find("app_servers", 1, true), "optional host hints must not prevent opening")
rex.servers, rex.json.encode = nil, nil

-- Trigger telemetry for the picker's open trace (M-802).
local real_clock = os.clock
local function launch_with(origin, action)
  started = nil
  local ctx = { origin = origin, client_id = "app", session_id = "session", block_id = "origin-pane" }
  ;(action or actions.interdimux_macos).run(ctx)
  local _, telemetry = split_telemetry(trigger_url(started))
  return telemetry
end
local function clock_sequence(values)
  local index = 0
  return function()
    index = index + 1
    return assert(values[index], "os.clock was called more often than expected")
  end
end
-- The load token is hex os.time() followed by hex floor(os.clock() * 1e6).
local function setup_token(suffix)
  local before = os.time()
  integration.setup(config)
  local after = os.time()
  local tokens = {}
  for second = before, after do tokens[string.format("%x", second) .. suffix] = true end
  return tokens
end
os.clock = clock_sequence({ 5 })
local tokens = setup_token("4c4b40")
local origins = {}
for _, origin in ipairs({ "key", "palette", "cli" }) do
  os.clock = clock_sequence({ 1.000, 1.0042 })
  local telemetry = launch_with(origin)
  assert(telemetry.origin == origin and telemetry.lua_ms == "4.20",
    "telemetry must name the caller kind and the action's own time")
  origins[#origins + 1] = telemetry
end
for _, origin in ipairs({ false, "KEY", "key&x=1", "mcp", {} }) do
  os.clock = clock_sequence({ 1, 1 })
  local telemetry = launch_with(origin or nil)
  assert(telemetry.origin == "other" and telemetry.lua_ms == "0.00", "unknown callers must be reported as other")
  origins[#origins + 1] = telemetry
end
local token = origins[1].press:match("^(%x+)%-1$")
assert(token and tokens[token], "the load token must combine os.time and os.clock in hex: " .. origins[1].press)
for index, telemetry in ipairs(origins) do
  assert(telemetry.press == token .. "-" .. index, "press must count launches in one configuration load")
end
os.clock = clock_sequence({ 1, 1.5 })
local dashboard = launch_with("key", actions.interdimux_macos_dashboard)
assert(dashboard.press == token .. "-" .. (#origins + 1) and dashboard.lua_ms == "500.00",
  "both actions share one press counter")
-- Implausible clock deltas are omitted; so is a missing os.clock.
for _, sequence in ipairs({ { 2, 1 }, { 1, 11 } }) do
  os.clock = clock_sequence(sequence)
  assert(launch_with("key").lua_ms == nil, "an implausible lua_ms must be omitted")
end
os.clock = nil
local missing = launch_with("key")
assert(missing.lua_ms == nil and missing.press == token .. "-" .. (#origins + 4), "a missing os.clock omits lua_ms")
-- A reload makes a new token (os.time alone without os.clock) and restarts n.
tokens = setup_token("")
local reloaded = launch_with("key")
local new_token = reloaded.press:match("^(%x+)%-1$")
assert(new_token and tokens[new_token] and reloaded.lua_ms == nil,
  "a configuration reload must start a new token and count from 1: " .. reloaded.press)
-- A clock that cannot be read never keeps the actions from registering.
os.clock = function() error("clock unavailable") end
actions.interdimux_macos = nil
integration.setup(config)
os.clock = nil
assert(actions.interdimux_macos and launch_with("key").press == "0-1", "a failed token must fall back to 0")
os.clock = real_clock
-- A failed start reports its error, and nothing runs after the trigger start.
start_error, events = "cannot start launcher", {}
assert(not pcall(actions.interdimux_macos.run, { origin = "key", client_id = "app", session_id = "session", block_id = "origin-pane" }))
assert(events[#events] == "start", "nothing may run after the trigger start")
start_error = nil

-- Sender choice (M-805): the bundle's socket-trigger marker selects
-- `imux macos-poke`; a missing marker, `direct_trigger = false` or a failed
-- sender start keeps today's Launch Services argv, with the same options.
local function same_options(options)
  return options.detach == true and options.stdout == false and options.stderr == false
    and options.env.REX_CLIENT == false and options.env.REX_SESSION == false and options.env.REX_WINDOW == false
    and options.env.REX_BLOCK == false and options.env.REX_SERVER == false
end
local function is_open(command, url)
  return #command == 5 and table.concat(command, "|", 1, 4) == "/usr/bin/open|-g|-a|" .. app and command[5] == url
end
local function press(config_options)
  checked_files, starts, started, events = {}, {}, nil, {}
  expected_session = "session"
  blocks[2].window_id, blocks[2].block_id = "exact-window", "origin-pane"
  return pcall(actions.interdimux_macos.run, { origin = "key", client_id = "app", session_id = "session",
    block_id = "origin-pane" })
end
local function probed(path)
  for _, checked in ipairs(checked_files) do if checked == path then return true end end
  return false
end
-- Prewarm (M-809): loading the configuration starts exactly one hidden
-- launch of a bundle with the `prewarm` marker, and never a sender, whatever
-- the sender option. Nothing else runs at load.
local prewarm_marker = app .. "/Contents/Resources/prewarm"
local prewarm_argv = { "/usr/bin/open", "-g", "-a", app, "interdimux-picker://prewarm", "--args", "--prewarm" }
local function is_prewarm(start)
  return start and table.concat(start.command, "|") == table.concat(prewarm_argv, "|") and same_options(start.options)
end
local function load(extra)
  events, starts, checked_files = {}, {}, {}
  local loaded = { root = root, rex_binary = "/path/to/rex" }
  for key, value in pairs(extra or {}) do loaded[key] = value end
  actions.interdimux_macos, actions.interdimux_macos_dashboard, bindings["ctrl+b>f"] = nil, nil, nil
  local ok, err = pcall(integration.setup, loaded)
  assert(ok, "setup must succeed: " .. tostring(err))
  assert(actions.interdimux_macos and actions.interdimux_macos_dashboard and bindings["ctrl+b>f"] == "interdimux_macos",
    "the actions and bindings must be registered whatever the prewarm does")
end
for _, extra in ipairs({ {}, { direct_trigger = false }, { direct_trigger = true }, { prewarm = true } }) do
  load(extra)
  assert(#starts == 1 and is_prewarm(starts[1]) and #events == 1 and events[1] == "start",
    "loading the configuration must start the prewarm once, with today's options, and nothing else")
  assert(probed(prewarm_marker) and not probed(marker), "loading must probe the prewarm marker, never the sender's")
end
-- A bundle built before the marker, or an incomplete bundle, is never launched.
for _, missing in ipairs({ prewarm_marker, app .. "/Contents/Resources/build-stamp", app .. "/Contents/Helpers/imux" }) do
  missing_file = missing
  load()
  assert(#starts == 0 and #events == 0, "a bundle without " .. missing .. " must not be prewarmed")
end
missing_file = nil
-- The opt-out skips the probe too.
load { prewarm = false }
assert(#starts == 0 and #events == 0 and #checked_files == 0, "prewarm = false must start and probe nothing at load")
-- A start that fails or raises never fails the configuration load.
start_error = "cannot start open"
load()
assert(#starts == 1 and is_prewarm(starts[1]), "a failed prewarm start must be attempted once")
start_error = nil
local real_start = rex.exec.start
rex.exec.start = function(command, options)
  real_start(command, options)
  error("rex.exec.start is unavailable here")
end
load()
assert(#starts == 1, "a raising prewarm start must be attempted once")
rex.exec.start = real_start
local real_exec = rex.exec
rex.exec = nil
load()
rex.exec = real_exec
-- Presses after the load start only their own sender; the prewarm is not repeated.
load()
assert(press() and #starts == 1 and starts[1].command[2] == "macos-poke",
  "a press must start only its sender, separately from the load-time prewarm")
integration.setup(config)
assert(press() and #starts == 1 and #checked_files == 4 and checked_files[4] == marker,
  "the default press must probe the marker once and start one process")
local url = trigger_url(started)
assert(#started.command == 4 and started.command[1] == sender and started.command[2] == "macos-poke"
  and started.command[3] == app and url:find("^interdimux%-picker://open%?client_id=app&") and same_options(started.options),
  "with the marker the press must start {helper, macos-poke, app, url} with today's options")
-- A bundle built before the marker existed keeps `open`.
missing_file = marker
assert(press() and #starts == 1 and #checked_files == 4 and is_open(started.command, trigger_url(started))
  and same_options(started.options), "a bundle without the marker must keep the open argv")
missing_file = nil
-- The opt-out skips the probe even when the marker exists.
integration.setup { root = root, rex_binary = "/path/to/rex", direct_trigger = false }
assert(press() and #starts == 1 and #checked_files == 3 and not probed(marker)
  and is_open(started.command, trigger_url(started)) and same_options(started.options),
  "direct_trigger = false must keep the open argv and never probe the marker")
start_error = "cannot start open"
local ok, err = press()
assert(not ok and tostring(err):find(start_error, 1, true) and #starts == 1,
  "with the opt-out a failed open must be reported without a retry")
start_error = nil
-- A sender that cannot start falls back to `open` with the same URL and options.
integration.setup(config)
start_failures = 1
assert(press() and #starts == 2 and starts[1].command[2] == "macos-poke"
  and is_open(starts[2].command, trigger_url(starts[1])) and same_options(starts[2].options)
  and started.command == starts[2].command and events[#events] == "start",
  "a failed sender start must retry once with the open argv, as the action's last step")
-- Both failing reports the visible error.
start_error = "cannot start anything"
ok, err = press()
assert(not ok and tostring(err):find(start_error, 1, true) and #starts == 2 and starts[2].command[1] == "/usr/bin/open",
  "a failed sender and a failed open must report the error")
start_error, start_failures = nil, 0

dofile(root .. "/integrations/rex_macos.lua").setup {
  root = root, key = "ctrl+b>u", dashboard_key = "ctrl+b>d",
}
assert(bindings["ctrl+b>u"] == "interdimux_macos" and bindings["ctrl+b>d"] == "interdimux_macos_dashboard")
assert(bindings["ctrl+b>w"] == "interdimux")

-- The Mac can route to the destination while the originating tab is still
-- displayed. Two apps can have separate connections to the same physical host.
local identify = actions.interdimux_macos_remote_client.run
local target_session, target_host = "session:chosen", "build"
local remote_client, physical_host, attach_error, before_attach
local calls = {}
rex.call = function() error("The current host must not supply the destination connection") end
rex.server = function(host)
  assert(host == target_host, "routed to the source host instead of the chosen host")
  return { call = function(method, args)
    calls[#calls + 1] = method
    if method == "server.status" then return { host_id = physical_host } end
    assert(method == "session.attach" and args.session_id == target_session,
      "identifying the app must not select a session, tab, or pane")
    if before_attach then before_attach() end
    if attach_error then return nil, attach_error end
    return { client_id = remote_client, view = { session_id = target_session } }
  end }
end
local helper = { client_id = "helper" }
local function prepare(app, token, action)
  local run = action or identify
  run(helper, { phase = "prepare", client_id = app, token = token, host = target_host,
    host_id = "physical-build", session_id = target_session })
end
local function take(app, token, action)
  local run = action or identify
  return run(helper, { phase = "take", client_id = app, token = token })
end
local function on_mac(app, token, remote, origin_host, origin_session)
  prepare(app, token)
  remote_client = remote
  identify({ client_id = app, server = origin_host, session_id = origin_session })
end
physical_host = "physical-build"
on_mac("mac-a", "one", "client:remote-a", nil, "session:local-origin")
on_mac("mac-b", "two", "client:remote-b", "another-host", "session:remote-origin")
assert(#calls == 4 and calls[1] == "server.status" and calls[2] == "session.attach")
assert(not pcall(take, "unknown", "two"))
assert(not pcall(take, "mac-a", "two"))
assert(take("mac-a", "one").client_id == "client:remote-a")
assert(take("mac-b", "two").client_id == "client:remote-b")
assert(not pcall(take, "mac-a", "one"), "a consumed proof cannot be reused")

on_mac("mac-a", "old", "client:old", target_host, target_session)
before_attach = function() prepare("mac-a", "new") end
identify({ client_id = "mac-a" })
before_attach = nil
assert(not pcall(take, "mac-a", "old"), "an earlier callback overwrote a newer request")
assert(not pcall(take, "mac-a", "new"), "a prior callback supplied proof for another request")
remote_client = "client:new"
identify({ client_id = "mac-a", server = target_host, session_id = target_session })
assert(take("mac-a", "new").client_id == "client:new")

-- Enter on another host can finish while the Mac is still answering a
-- speculative lookup. Either caller must be able to take its own result.
local background = assert(actions.interdimux_macos_prepare_remote_client).run
prepare("mac-a", "highlight", background)
before_attach = function()
  before_attach = nil
  local host, session = target_host, target_session
  target_host, target_session = "other-build", "session:enter"
  on_mac("mac-a", "enter", "client:on-other-build")
  target_host, target_session = host, session
  remote_client = "client:on-build"
end
background({ client_id = "mac-a" })
assert(not pcall(take, "mac-a", "highlight"))
assert(not pcall(take, "mac-a", "enter", background))
assert(take("mac-a", "enter").client_id == "client:on-other-build")
assert(take("mac-a", "highlight", background).client_id == "client:on-build")

-- The host can disconnect between the trigger and the app's Apple Event.
-- Rex displays any raised action error in the app, even for background work.
local connected = rex.server
rex.server = function(host)
  error('rex.server: no server named "' .. host .. '": the request being handled did not list one')
end
prepare("mac-a", "gone", background)
background({ client_id = "mac-a" })
local gone = take("mac-a", "gone", background)
assert(not gone.client_id and gone.error:find("Connect", 1, true) and gone.error:find(target_host, 1, true))
assert(not pcall(take, "mac-a", "gone", background))
background({ client_id = "mac-a" }) -- An event with no pending request is harmless.
prepare("mac-a", "retry")
identify({ client_id = "mac-a" })
assert(take("mac-a", "retry").error == gone.error, "Enter must get the recovery message through take")
rex.server = connected
prepare("mac-a", "lost", background)
attach_error = "disconnected"
background({ client_id = "mac-a" })
assert(take("mac-a", "lost", background).error == "disconnected")
attach_error = nil

prepare("mac-a", "changed")
physical_host, calls = "replacement", {}
assert(not pcall(identify, { client_id = "mac-a" }) and #calls == 1,
  "a reassigned host label must fail before attaching")
-- M-796: the picker's Apple Event no longer reads the host first, so take
-- returns the action's own failure instead of a proof, once, for its token only.
assert(not pcall(take, "mac-a", "other"), "a mismatched token must still fail")
local changed = take("mac-a", "changed")
assert(changed.client_id == nil and changed.error == "The Rex host changed. Refresh the picker.",
  "take must return the action's own failure")
assert(not pcall(take, "mac-a", "changed"), "an action failure must be reported once")
prepare("mac-a", "changed")
physical_host, attach_error = "physical-build", "disconnected"
assert(not pcall(identify, { client_id = "mac-a" }))
local failed = take("mac-a", "changed")
assert(failed.client_id == nil and failed.error == "disconnected", "a failed attachment produced a usable connection")
-- A rerun clears an earlier failure, and a failure never outlives a newer prepare.
prepare("mac-a", "rerun")
attach_error = "disconnected"
assert(not pcall(identify, { client_id = "mac-a" }))
attach_error, remote_client = nil, "client:rerun"
identify({ client_id = "mac-a" })
assert(take("mac-a", "rerun").client_id == "client:rerun", "a rerun kept an earlier failure")
prepare("mac-a", "stale")
attach_error = "disconnected"
assert(not pcall(identify, { client_id = "mac-a" }))
attach_error = nil
prepare("mac-a", "fresh")
assert(not pcall(take, "mac-a", "stale") and not pcall(take, "mac-a", "fresh"),
  "an earlier failure reached a newer request")
io.open = real_open
print("passed: native picker/dashboard bindings, origin validation, direct launch, sender choice and fallback, config-load prewarm, and verified remote tab routing")

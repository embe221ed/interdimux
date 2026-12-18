-- Cancellation must leave the focus and retained zoom that Rex has restored
-- alone. No server, foreground app or terminal is involved.
local activate = dofile((arg[1] or ".") .. "/rust/src/rex_activate.lua")
local function cancel(options)
  local calls = {}
  local window = {
    window_id = "tab", focused_block_id = options.focus or "tile",
    zoomed_block_id = options.zoom, tiled_zoomed_block_id = options.tiled,
    layers = {
      { kind = "tiled", blocks = { { block_id = "other" }, { block_id = "tile" } } },
      { kind = "floating", blocks = { { block_id = "user" } } },
      { kind = "floating", blocks = { { block_id = "picker" } } },
    },
  }
  rex = {
    call = function(method)
      assert(method == "session.attach_all", "unexpected client action: " .. method)
      return { sessions = { { session_id = "home" } } }
    end,
    session = {
      view = function() return { active_window_id = options.active or "tab", windows = { window } } end,
      focus_block = function() error("unexpected pane focus") end,
      zoom_block = function(args)
        assert(args.zoom and args.session_id == "home")
        calls[#calls + 1] = args.block_id
      end,
    },
  }
  activate { restore = true, session_id = "home", window_id = "tab", block_id = options.origin or "tile",
    picker_block_id = "picker", client_id = "app", origin_zoomed_block_id = options.saved }
  return table.concat(calls, ",")
end
assert(cancel({ tiled = "tile", zoom = "tile" }) == "")
assert(cancel({ tiled = "tile", focus = "picker" }) == "")
assert(cancel({ tiled = "other", zoom = "other", focus = "other" }) == "")
assert(cancel({}) == "", "respect explicit unzoom")
assert(cancel({ active = "switched", saved = "tile" }) == "")
assert(cancel({ origin = "closed", saved = "closed" }) == "")
assert(cancel({ saved = "tile" }) == "tile", "legacy servers lose the saved zoom")
assert(cancel({ saved = "tile", zoom = "tile" }) == "")
assert(cancel({ origin = "user", focus = "user", tiled = "tile" }) == "")
assert(cancel({ origin = "user", focus = "user", tiled = "tile", saved = "user" }) == "user")
print("passed: tiled zoom, nested floats, legacy fallback, changed focus, closed origins")

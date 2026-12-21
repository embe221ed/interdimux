#!/bin/bash
set -euo pipefail
macos_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# The launcher uses only the standard library. Prefer the system interpreter
# over potentially expensive shell/version-manager shims on the hotkey path.
python=/usr/bin/python3
if [[ ! -x "$python" ]]; then python=$(command -v python3); fi
exec "$python" - "$macos_dir" "$@" <<'PY'
import argparse
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
from urllib.parse import urlencode, quote


def bundle(macos, parser, build_missing):
    app = macos / "build/Interdimux Picker.app"
    executable = app / "Contents/MacOS/InterdimuxPicker"
    helper = app / "Contents/Helpers/imux"
    stamp = app / "Contents/Resources/build-stamp"
    instruction = "run " + shlex.quote(str(macos / "build.sh")) + " (it restarts a picker running from this bundle)"
    if not executable.is_file() or not helper.is_file():
        if not build_missing:
            parser.error("build the native picker first: " + instruction)
        subprocess.run([str(macos / "build.sh")], check=True)
    else:
        root = macos.parent
        sources = [macos / "build.sh", macos / "Info.plist", root / "rust/Cargo.toml", root / "rust/Cargo.lock",
                   root / "integrations/rex_operations.lua", root / "scripts/interdimux-list.sh"]
        sources.extend((macos / "Sources").glob("*.swift"))
        sources.extend((root / "rust/src").rglob("*.rs"))
        sources.extend((root / "rust/src").rglob("*.lua"))
        sources.extend((root / "rust/src").rglob("*.js"))
        sources.extend((root / "rust/vendor").rglob("*.rs"))
        sources.extend((root / "rust/vendor").rglob("Cargo.toml"))
        stamped = stamp.stat().st_mtime_ns if stamp.is_file() else 0
        if not stamped or any(path.stat().st_mtime_ns > stamped for path in sources if path.is_file()):
            parser.error("the app bundle is stale; " + instruction)
    return app


def main():
    macos = Path(sys.argv[1])
    parser = argparse.ArgumentParser(description="Open the experimental native Interdimux picker on this Mac.")
    parser.add_argument("--client", default=os.environ.get("REX_CLIENT"))
    parser.add_argument("--session")
    parser.add_argument("--window")
    parser.add_argument("--block")
    surface = parser.add_mutually_exclusive_group()
    for tool in ("dashboard", "health", "jobs", "schedule"):
        surface.add_argument("--" + tool, dest="surface", action="store_const", const=tool,
                             help="open the native " + tool + " panel")
    parser.add_argument("--print-url", action="store_true", help="validate the target and print its URL without building or opening the app")
    parser.add_argument("--check-build", action="store_true", help="check that the bundle exists and is current, without contacting Rex or opening a window")
    args = parser.parse_args(sys.argv[2:])
    # A window and pane from the invoking terminal are a pair in its session.
    # Switching either explicitly can move the origin to a different tab.
    requested_session, requested_window, requested_block = args.session, args.window, args.block
    inherited_session = os.environ.get("REX_SESSION")
    if args.session is None:
        args.session = inherited_session
    if args.session == inherited_session:
        inherited_window, inherited_block = os.environ.get("REX_WINDOW"), os.environ.get("REX_BLOCK")
        if args.block is None and (args.window is None or args.window == inherited_window):
            args.block = inherited_block
        if not args.block and args.window is None:
            args.window = inherited_window
    if sys.platform != "darwin":
        parser.error("the native picker requires macOS 13 or later")
    if args.check_build:
        bundle(macos, parser, build_missing=False)
        return
    # Local reports and job history need no workspace or connected Mac app.
    # Health must still be able to diagnose an absent Rex installation.
    if args.surface in ("health", "jobs"):
        url = "interdimux-picker://" + args.surface
        if args.print_url:
            print(url)
        else:
            app = bundle(macos, parser, build_missing=True)
            subprocess.run(["/usr/bin/open", "-g", "-a", str(app), url], check=True)
        return
    inherited_server = os.environ.get("REX_SERVER")
    if inherited_server and not inherited_server.startswith("unix:///"):
        parser.error("remote/custom REX_SERVER launch is unsupported; use the local default Rex server")

    rex = os.environ.get("INTERDIMUX_REX_BIN") or shutil.which("rex")
    if not rex:
        for base in (Path("/Applications"), Path.home() / "Applications"):
            for name in ("Rex Beta.app", "Rex.app"):
                candidate = base / name / "Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
                if candidate.is_file():
                    rex = str(candidate)
                    break
            if rex:
                break
    if not rex:
        parser.error("cannot find Rex; set INTERDIMUX_REX_BIN to its CLI path")
    command = [rex, "--autostart=false", "--color=never", "--timeout=5s"]
    local_env = {k: v for k, v in os.environ.items()
                 if k not in ("REX_SERVER", "REX_SESSION", "REX_WINDOW", "REX_BLOCK", "REX_CLIENT")}
    # Current Rex terminals export only REX_BLOCK. Older terminals can keep
    # stale session/window IDs when a tab moves, but the pane ID moves with it.
    resolve_origin = args.block and not (requested_session and requested_window and requested_block)
    if inherited_server or resolve_origin:
        # Local Rex panes export their socket too. Ask the default server
        # where it is rather than connecting to an inherited custom socket.
        location_env = local_env.copy()
        if resolve_origin:
            location_env["REX_BLOCK"] = args.block
            if args.session:
                location_env["REX_SESSION"] = args.session
        location = json.loads(subprocess.check_output(command + ["whoami", "--json"],
                                                      text=True, timeout=10, env=location_env))
        if inherited_server and inherited_server != location.get("endpoint"):
            parser.error("custom REX_SERVER launch is unsupported; use the local default Rex server")
        if resolve_origin:
            session, window = location.get("session_id"), location.get("window_id")
            if (location.get("block_id") == args.block and session and window
                    and (not requested_session or requested_session == session)
                    and (not requested_window or requested_window == window)):
                args.session, args.window = session, window
            elif requested_block:
                parser.error("cannot locate the requested pane in the specified Rex context")
            else:
                # A closed or detached inherited pane cannot establish an
                # origin. Keep only the IDs the caller explicitly requested.
                args.session, args.window, args.block = requested_session, requested_window, None
    listed = json.loads(subprocess.check_output(command + ["api", "call", "client.list", '{"kinds":["app"]}'],
                                                text=True, timeout=10, env=local_env))
    clients = []
    for client in listed.get("clients") or []:
        principal = client.get("principal") or {}
        if (client.get("connection_state") != "lost"
                and (client.get("info") or {}).get("platform") == "macos"
                and principal.get("kind") == "peer" and principal.get("transport") == "unix"
                and not principal.get("path")):
            clients.append(client)
    if args.client:
        clients = [client for client in clients if client.get("client_id") == args.client]
    if len(clients) != 1:
        parser.error("choose a connected local Rex app with --client <full app ID>; remote app launch is unsupported")
    context = {"client_id": clients[0]["client_id"]}
    for name in ("session", "window", "block"):
        value = getattr(args, name)
        if value:
            context[name + "_id"] = value
    host = args.surface or "open"
    url = "interdimux-picker://" + host + "?" + urlencode(context, quote_via=quote, safe="")
    if args.print_url:
        print(url)
        return

    app = bundle(macos, parser, build_missing=True)
    # The nonactivating panel takes keyboard focus itself. Keep Rex frontmost
    # until URL delivery so the picker can remember where to return on Escape.
    subprocess.run(["/usr/bin/open", "-g", "-a", str(app), url], check=True)


try:
    main()
except (OSError, ValueError, subprocess.SubprocessError) as error:
    print("Interdimux native picker: " + str(error), file=sys.stderr)
    sys.exit(1)
PY

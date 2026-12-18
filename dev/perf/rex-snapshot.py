#!/usr/bin/env python3
"""Measure Rex CLI + production snapshot collection on a disposable Unix server.

Run with python3 dev/perf/rex-snapshot.py. Each sample includes a new CLI and
connection. The server and its synthetic panes stay hot between samples.

  python3 dev/perf/rex-snapshot.py --jump --sizes 2 32 --samples 20
Compare local jumps from a fresh CLI and a pre-started spare. The app list and
acknowledgment are simulated. Rex actually focuses each tab, and we verify it.

Remote mode requires an imux built with --features macos-picker. For example
  python3 dev/perf/rex-snapshot.py --helper rust/target/debug/imux --sizes 1 12 100 --samples 12
This compares two CLI requests with one warm bootstrap on the private socket,
then verifies tab refresh and recovery through macos-serve. The local app,
registrations and outages are simulated. No actual SSH or app control is used.
"""
import argparse
import json
import math
import os
from pathlib import Path
import select
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
COLLECTOR = ROOT / "rust/src/rex_snapshot.lua"


def report(size, path, times, **extra):
    print(json.dumps({"panes": size, "path": path, **extra, "samples": len(times),
                      "median_ms": round(statistics.median(times), 2),
                      "p95_ms": round(sorted(times)[math.ceil(.95 * len(times)) - 1], 2)}), flush=True)


def jump_timings(root, endpoint, env, script, sid, size, samples):
    """Time through the selection reply. Spare startup and reaping happen outside that interval."""
    view = script(f'return assert(rex.session.attach{{session_id={json.dumps(sid)}}}).view')
    windows = view["windows"]
    env = dict(env, XDG_STATE_HOME=str(root))  # Keep the MRU in this fixture.
    command = ["rex", "--autostart=false", "--color=never", "--timeout=10s", "-S", endpoint, "do"]
    shim = """
        local call = rex.call
        rex.call = function(method, params)
          if method == "client.list" then return { clients = { { client_id = "client:bench" } } } end
          if method == "client.perform" then
            local view = assert(rex.session.view{session_id=params.args.session_id})
            assert(view.active_window_id == params.args.window_id, "wrong active tab")
            return { performed_by = params.client_id }
          end
          return call(method, params)
        end
    """
    src = COLLECTOR.parent
    history = f"local history=(function()\n{(src / 'rex_history.lua').read_text()}\nend)()\n"
    activate = f"local activate=(function()\n{(src / 'rex_activate.lua').read_text()}\nend)()\n"
    direct = (shim + activate + "local result=activate(rex.args)\nif result.selected then\n" + history
              + "history.remember(rex.args.session_id,nil,rex.args.history_origin_session)\nend\nreturn result")
    spare = (shim + f"local function snapshot()\n{COLLECTOR.read_text()}\nend\n" + history + activate
             + (src / "rex_local_connection.lua").read_text())

    def exchange(child, line):
        print(line, file=child.stdin, flush=True)
        if not select.select([child.stdout], [], [], 15)[0]:
            raise TimeoutError("Rex did not answer the benchmark request")
        return json.loads(child.stdout.readline())

    timings = {"one-shot jump": [], "warm jump": []}
    target = -1 if view["active_window_id"] == windows[0]["window_id"] else 0
    for trial in range(1 + samples):
        for mode in (reversed(timings) if trial % 2 else timings):
            window = windows[target]
            target = -1 if target == 0 else 0
            args = dict(session_id=sid, window_id=window["window_id"], block_id=window["focused_block_id"],
                        client_id="client:bench", check_client=True, history_origin_session=sid)
            warm = mode == "warm jump"
            argv = ["-e", spare] if warm else ["-", "--args", json.dumps(args)]
            start = time.perf_counter()
            with subprocess.Popen(command + argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  text=True, env=env) as child:
                try:
                    if warm:
                        ready = exchange(child, f"{child.pid} {os.getuid()}")
                        if not ready.get("ready"):
                            raise RuntimeError(f"Spare failed its handshake: {ready}")
                        start = time.perf_counter()
                        reply = exchange(child, json.dumps(dict(seq=1, op="activate", args=args, last=True)))
                    else:
                        proof = f"local imux_collector_pid, imux_collector_uid = {child.pid}, {os.getuid()}\n"
                        reply = json.loads(child.communicate(proof + direct, timeout=15)[0])
                    elapsed = (time.perf_counter() - start) * 1000
                    if child.wait(timeout=5) or not reply.get("selected"):
                        raise RuntimeError(f"Jump failed: {reply}")
                finally:
                    if child.poll() is None:
                        child.kill()
            if trial:
                timings[mode].append(elapsed)
    for mode, times in timings.items():
        report(size, mode, times)


def remote_timings(call, sid, size, samples):
    """Include CLI startup and JSON decoding. Exclude metadata and rendering."""
    layouts = (ROOT / "rust/src/rex_remote_layouts.lua").read_text()
    timings = {"inventory then layouts": [], "combined bootstrap": []}
    expected = None
    for trial in range(1 + samples):
        for mode in (reversed(timings) if trial % 2 else timings):
            combined = mode == "combined bootstrap"
            started = time.perf_counter()
            opened = call("api", "call", "session.bootstrap", json.dumps({
                "event_scope": "session", "attach_session_ids": [sid] if combined else [],
            }))
            listing = opened["attach_all"]["sessions"]
            if combined:
                view = opened["attached_sessions"][0]["view"]
                if view["session_id"] != sid:
                    raise RuntimeError("Wrong session in bootstrap view")
                windows = view["windows"]
            else:
                reply = call("do", "-e", layouts, "--args", json.dumps({
                    "host_id": opened["server_status"]["host_id"], "session_ids": [sid],
                }))
                windows = reply["layouts"][sid]
            elapsed = (time.perf_counter() - started) * 1000
            ids = [window["window_id"] for window in windows]
            if ([s["session_id"] for s in listing] != [sid] or len(ids) != size
                    or (expected is not None and ids != expected)):
                raise RuntimeError("Remote inventory or tab order changed during measurement")
            expected = ids
            if trial:
                timings[mode].append(elapsed)
    for mode, times in timings.items():
        report(size, mode, times)


# Only the fixture destination reaches the real CLI. The synthetic Mac has no
# process ID, so the helper cannot open an Enter connection or send app events.
SHIM = r'''#!/bin/sh
set -eu
root=${0%/*}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --autostart=*|--timeout=*|--color=*) shift ;;
        *) break ;;
    esac
done
case "$1" in
    hosts) exec /bin/cat "$root/hosts.json" ;;
    do)
        case "$(/bin/cat)" in
            *client.list*) exec /bin/cat "$root/open.json" ;;
            *) exec /bin/cat "$root/local.json" ;;
        esac ;;
    --server=fixture) shift ;;
    *) exit 2 ;;
esac
if [ -f "$root/offline" ]; then exit 1; fi
if [ -f "$root/replaced" ]; then exec /bin/cat "$root/replacement.json"; fi
case "$*" in
    "api call session.bootstrap "*) echo bootstrap >> "$root/requests" ;;
    "do -e "*picker_block*) echo layout >> "$root/requests" ;;
    "do -e "*com.superlogical.terminal.title*) echo metadata >> "$root/requests" ;;
    *) exit 3 ;;
esac
exec "$IMUX_REX" --autostart=false --color=never --timeout=5s -S "$IMUX_ENDPOINT" "$@"
'''


def check_recovery(root, endpoint, call, sid, helper):
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(ROOT / "macos"))
    from benchmark import Protocol, stop_owned

    # Keep every session and tab ID unchanged when substituting the host.
    replacement = call("api", "call", "session.bootstrap", json.dumps({
        "event_scope": "session", "attach_session_ids": [sid],
    }))
    host = {"label": "fixture", "host_id": replacement["server_status"]["host_id"]}
    replacement["server_status"]["host_id"] = "replacement"
    (root / "replacement.json").write_text(json.dumps(replacement))
    snapshot = {"version": 1, "local_host_id": "local", "sessions": [{"session_id": "session:local"}],
                "views": {"session:local": {"windows": []}}}
    app = {"client_id": "client:mac", "info": {"kind": "app", "platform": "macos"},
           "principal": {"kind": "peer", "transport": "unix"}}
    (root / "hosts.json").write_text(json.dumps({"hosts": [host]}))
    (root / "local.json").write_text(json.dumps(snapshot))
    (root / "open.json").write_text(json.dumps({"clients": {"clients": [app]}, "snapshot": snapshot}))
    shim = root / "rex-shim"
    shim.write_text(SHIM)
    shim.chmod(0o700)
    env = {"HOME": str(root), "PATH": "/usr/bin:/bin", "IMUX_REX": str(Path(shutil.which("rex")).absolute()),
           "IMUX_ENDPOINT": endpoint, "INTERDIMUX_REX_BIN": str(shim), "INTERDIMUX_LOCAL_CONNECTION": "off",
           "INTERDIMUX_SHOW_DIRS": "off"}
    process = subprocess.Popen([helper, "macos-serve"], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               bufsize=0, start_new_session=True)
    protocol = Protocol(process)

    def rows(first=False):
        if first:
            protocol.request("open", context={"client_id": app["client_id"], "session_id": "session:local"})
        else:
            protocol.request("refresh")
        until = time.monotonic() + 15
        while protocol.request("remote_update")[0]["pending"]:
            if time.monotonic() >= until:
                raise RuntimeError("Remote discovery did not finish")
            time.sleep(.02)
        results, _ = protocol.request("query", query="r:", scope="window")
        return [r for r in results["rows"] if r["kind"] == "window"]

    try:
        cold = rows(first=True)
        if not cold or cold[0]["session_id"] != sid:
            raise RuntimeError("No tab from the private server")
        title = "Renamed during refresh"
        call("do", "-e", "assert(rex.session.attach{session_id=rex.args.session_id}); "
             'return assert(rex.call("session.set_window_label",rex.args))', "--args",
             json.dumps({"session_id": sid, "window_id": cold[0]["window_id"], "label": title}))
        warm = rows()
        if ([r["id"] for r in warm] != [r["id"] for r in cold] or warm[0]["title"] != title
                or any(r["stale"] for r in warm)):
            raise RuntimeError("Warm refresh lost tabs or missed the new label")
        requests = (root / "requests").read_text().splitlines()
        if requests.count("bootstrap") != 2 or requests.count("layout") != 1:
            raise RuntimeError(f"Unexpected discovery requests {requests}")
        (root / "offline").touch()
        if rows() != [dict(r, stale=True) for r in warm]:
            raise RuntimeError("Disconnect did not preserve the cached tabs as stale")
        (root / "offline").unlink()
        if rows() != warm:
            raise RuntimeError("Reconnection did not restore fresh tabs")
        (root / "replaced").touch()
        if rows():
            raise RuntimeError("A changed host retained its predecessor's tabs")
        (root / "replaced").unlink()
        if rows() != warm:
            raise RuntimeError("Restored host did not repopulate its tabs")
        process.stdin.close()
        if process.wait(timeout=5):
            raise RuntimeError("Picker helper exited unsuccessfully")
        print(json.dumps({"recovery": "passed", "cold_and_warm_requests": requests}), flush=True)
    finally:
        stop_owned(process)
        process.stdin.close()
        process.stdout.close()


def run(root, sizes, samples, delay_ms, helper=None, jump=False):
    socket = root / "server.sock"
    endpoint = "unix://" + str(socket)
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("REX_", "INTERDIMUX_"))}
    config = root / "init.lua"
    config.touch()
    with (root / "server.log").open("w") as log:
        server = subprocess.Popen([
            "rex", "server", "run", "--listen", endpoint, "--state-dir", str(root / "state"),
            "--config", str(config), "--max-windows", str(max(sizes)), "--restore=false",
        ], env=env, stdout=subprocess.DEVNULL, stderr=log)

    def call(*args):
        raw = subprocess.check_output([
            "rex", "--autostart=false", "--color=never", "-S", endpoint, *args,
        ], env=env, timeout=45)
        return json.loads(raw)

    def script(code):
        return call("do", "-e", code, "--json")

    try:
        for _ in range(200):
            if server.poll() is not None:
                raise RuntimeError((root / "server.log").read_text())
            if socket.exists():
                break
            time.sleep(.025)
        else:
            raise RuntimeError("The private Rex server did not start")
        # One long-lived direct child per pane, without shell initialization.
        new_window = """rex.layout.block { flavor = "com.superlogical.terminal.shell",
            options = { shell = "none", command = { "/bin/cat" }, login = false } }"""
        sid = script('return assert(rex.call("session.create", { label = "bench" }))')["session_id"]
        count = 0
        for size in sizes:
            script(f"""
                local sid = {json.dumps(sid)}
                assert(rex.session.attach {{ session_id = sid }})
                for i = 1, {size - count} do
                    local window = assert(rex.session.new_window {{
                        session_id = sid, focus = false, layout = {new_window}
                    }})
                    assert(rex.session.disown_block {{ session_id = sid, block_ids = window.block_ids }})
                end
                return true
            """)
            count = size
            if jump:
                jump_timings(root, endpoint, env, script, sid, size, samples)
                continue
            if helper:
                remote_timings(call, sid, size, samples)
                if size == sizes[0]:
                    check_recovery(root, endpoint, call, sid, helper)
                continue
            for catalog in [False, True]:
                # Instrument only collector RPCs. The artificial delay simulates
                # serial transport latency. It is additional to local IPC.
                lua = f"""
                    local api = rex
                    local calls = 0
                    local function wrap(method)
                        return function(...)
                            calls = calls + 1
                            if {delay_ms} > 0 then api.sleep({delay_ms / 1000}) end
                            return method(...)
                        end
                    end
                    rex = {{ call = wrap(api.call), session = {{ view = wrap(api.session.view) }},
                        args = {{ sessions_only = {str(catalog).lower()} }} }}
                    local snapshot = dofile({json.dumps(str(COLLECTOR))})
                    local n = 0
                    for _ in pairs(snapshot.metadata) do n = n + 1 end
                    assert(not next(snapshot.errors) and not next(snapshot.incomplete_metadata))
                    return {{ sessions = #snapshot.sessions, metadata = n, calls = calls }}
                """
                times = []
                for i in range(1 + samples):
                    start = time.perf_counter()
                    result = script(lua)
                    elapsed = (time.perf_counter() - start) * 1000
                    assert result["sessions"] == 1 and result["metadata"] == (0 if catalog else size), result
                    if i:
                        times.append(elapsed)
                report(size, "session list" if catalog else "full snapshot", times,
                       delay_per_rpc_ms=delay_ms, rpcs=result["calls"])
    finally:
        server.terminate()
        try:
            server.wait(timeout=10)
        except subprocess.TimeoutExpired:
            server.kill()
            server.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sizes", type=int, nargs="+")
    parser.add_argument("--samples", type=int, default=20)
    parser.add_argument("--rpc-delay-ms", type=float, default=0, help="simulated delay per collector RPC")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--helper", type=Path, help="run the remote comparison and recovery check with this imux")
    mode.add_argument("--jump", action="store_true", help="compare one-shot and warm local tab jumps")
    args = parser.parse_args()
    args.sizes = args.sizes or [2 if args.jump else 1, 10, 100]
    if args.jump and args.sizes[0] < 2:
        parser.error("--jump needs at least two tabs")
    if args.helper:
        args.helper = args.helper.resolve()
        if not args.helper.is_file() or not os.access(args.helper, os.X_OK):
            parser.error("--helper must name an executable imux")
    if (args.helper or args.jump) and args.rpc_delay_ms:
        parser.error("--rpc-delay-ms only applies to the local snapshot collector")
    if not 0 <= args.rpc_delay_ms <= 10:
        parser.error("use an RPC delay from 0 to 10 ms")
    if not (args.samples > 0 and args.sizes == sorted(set(args.sizes)) and 0 < args.sizes[0] <= args.sizes[-1] <= 500):
        parser.error("use positive samples and increasing unique sizes from 1 to 500")
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="imux-rex-") as tmp:
        run(Path(tmp), args.sizes, args.samples, args.rpc_delay_ms, args.helper, args.jump)

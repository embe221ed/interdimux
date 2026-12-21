#!/usr/bin/env python3
"""A counting `rex` stand-in for the resident local connection (M-813).

Never contacts a server. Control files live in $IMUX_TEST_ROOT:
  spawns       one line per invocation: "resident|oneshot|other <pid>"
  requests     one line per request the resident child read: "<pid> <line>"
  exits        "<pid> last": a child that exited after a request marked last
  readies      "<pid>": a child that has answered ready=true (its instance_id
               is fixed from then on)
  unread_requests  a line written before `ready` was read, on a child that
               answers ready=false ("<pid> <line>"): a state-changing call
               must never put one here
  mode         ok (default) | stall (sleep 30 s) | eof (exit) | bad (junk) |
               error (an in-band error, as after a server restart)
  instance     instance_id for the handshake and each snapshot ("instance:1")
  ready_fails  N: the next N resident children answer ready=false, after
               waiting 300 ms for a request written ahead of `ready`
  ready_delay  seconds a resident child waits before answering ready=true
  oneshot      exists: print the capability marker, like a legacy CLI
  exit_empty   exists: the server reports exit_empty
  no_app       exists: client.list has no app client
  local_tab    exists: include a tab with two panes for activation tests
  job_tab      exists: include a single-pane tab for the scheduling tests
  new_host     exists: the live recipient is now on a different physical server
  two_apps     exists: client.list has two local macOS app clients
  call_stall   seconds a `call` sleeps before replying
  call_error   exists: a `call` returns this in-band error text
  call_not_run exists: a state `call` reports a failed precheck
  actions      one line per lookup `client.action` a `call` served (M-796):
               "<pid> <action> <phase> <token>"; `take` answers
               "client:on-fast", or the action's own failure in take_error
Environment: IMUX_TEST_APP_PID, when set, is the app client's peer pid, so
the helper can identify the Rex app (remote switching needs it).
"""
import json
import os
import select
import sys
import time

root = os.environ["IMUX_TEST_ROOT"]


def path(name):
    return os.path.join(root, name)


def text(name, default=None):
    try:
        with open(path(name)) as handle:
            return handle.read().strip()
    except FileNotFoundError:
        return default


def log(name, line):
    with open(path(name), "a") as handle:
        handle.write(line + "\n")


class Stdin:
    """Lines straight from fd 0. Python's buffered stdin could hold a line
    that select() then cannot see; this reader keeps its own buffer."""

    def __init__(self):
        self.buffer = b""

    def readline(self, timeout=None):
        """The next line ("" at EOF), or None if none came within timeout."""
        deadline = None if timeout is None else time.monotonic() + timeout
        while b"\n" not in self.buffer:
            if deadline is not None:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([0], [], [], remaining)[0]:
                    return None
            chunk = os.read(0, 65536)
            if not chunk:
                rest, self.buffer = self.buffer, b""
                return rest.decode()
            self.buffer += chunk
        line, self.buffer = self.buffer.split(b"\n", 1)
        return line.decode() + "\n"


def emit(value):
    sys.stdout.write((value if isinstance(value, str) else json.dumps(value)) + "\n")
    sys.stdout.flush()


def clients():
    if os.path.exists(path("no_app")):
        return {"clients": []}
    app = {"client_id": "client:mac", "info": {"kind": "app", "platform": "macos"},
           "principal": {"kind": "peer", "transport": "unix"}}
    if os.environ.get("IMUX_TEST_APP_PID"):
        app["principal"]["pid"] = int(os.environ["IMUX_TEST_APP_PID"])
    if os.path.exists(path("two_apps")):
        return {"clients": [app, dict(app, client_id="client:second-mac")]}
    return {"clients": [app]}


def snapshot():
    windows = []
    if os.path.exists(path("local_tab")):
        windows.append({"window_id": "window:tab", "label": "Editor", "layers": [
            {"blocks": [{"block_id": "block:left"}, {"block_id": "block:right"}]}]})
    if os.path.exists(path("job_tab")):
        windows.append({"window_id": "window:job", "label": "Build", "layers": [
            {"blocks": [{"block_id": "block:job"}]}]})
    return {"version": 1, "host_id": "local", "local_host_id": "local",
            "instance_id": text("instance", "instance:1"),
            "sessions": [{"session_id": "session:local", "label": "Local workspace"}],
            "views": {"session:local": {"windows": windows}}}


def resident():
    log("spawns", f"resident {os.getpid()}")
    if os.path.exists(path("oneshot")):
        emit('"imux-local-oneshot"')
        return
    stdin = Stdin()
    handshake = stdin.readline()
    if not handshake:
        return
    log("handshakes", f"{os.getpid()} {handshake.strip()}")
    fails = int(text("ready_fails", "0") or 0)
    if fails > 0:
        with open(path("ready_fails"), "w") as handle:
            handle.write(str(fails - 1))
        # A request written before `ready` was read shows up here. Logged
        # before answering, so the helper's kill cannot race the log.
        early = stdin.readline(timeout=0.3)
        if early:
            log("unread_requests", f"{os.getpid()} {early.strip()}")
        emit({"imux_local": 1, "ready": False, "error": "server starting"})
        return
    if handshake.strip() != f"{os.getpid()} {os.getuid()}":
        emit({"imux_local": 1, "ready": False, "not_local": True})
        return
    delay = text("ready_delay")
    if delay:
        time.sleep(float(delay))
    emit({"imux_local": 1, "ready": True, "instance_id": text("instance", "instance:1"),
          "host_id": "local", "exit_empty": os.path.exists(path("exit_empty"))})
    log("readies", str(os.getpid()))
    while True:
        line = stdin.readline()
        if not line:
            return
        log("requests", f"{os.getpid()} {line.strip()}")
        mode = text("mode", "ok")
        if mode == "stall":
            time.sleep(30)
        if mode == "eof":
            return
        if mode == "bad":
            emit("not json")
            continue
        request = json.loads(line)
        reply = {"seq": request["seq"]}
        if mode == "error":
            reply["error"] = "reading API control: EOF"
        elif request["op"] in ("collect_native", "collect"):
            if request["op"] == "collect_native":
                reply["clients"] = clients()
            reply["snapshot"] = snapshot()
        elif request["op"] == "activate":
            assert request["last"]
            if os.path.exists(path("call_not_run")):
                reply["not_run"] = "instance_changed"
            else:
                reply["selected"] = True
        elif request["op"] == "call":
            stall = text("call_stall")
            if stall:
                time.sleep(float(stall))
            if os.path.exists(path("call_error")):
                reply["error"] = text("call_error")
            elif request["kind"] == "state" and os.path.exists(path("call_not_run")):
                reply["not_run"] = "instance_changed"
            elif request["method"] == "client.action" and isinstance(request["params"].get("args"), dict) \
                    and request["params"]["args"].get("phase"):
                # The lookup action (integrations/rex_macos.lua): prepare keeps the
                # request, take returns the proof or the action's own failure.
                args = request["params"]["args"]
                log("actions", f"{os.getpid()} {request['params']['action']} {args['phase']} {args['token']}")
                reply["result"] = {"client_actions": []}
                if args["phase"] == "take":
                    error = text("take_error")
                    reply["result"]["result"] = {"error": error} if error else {"client_id": "client:on-fast"}
            else:
                reply["result"] = {"method": request["method"], "params": request["params"]}
        else:
            reply["error"] = "unknown op"
        emit(reply)
        # Like rex_local_connection.lua: a request marked last ends the child.
        if request.get("last"):
            log("exits", f"{os.getpid()} last")
            return


def main():
    argv = sys.argv[1:]
    if argv == ["--version"]:
        emit("rex test stub")
        return 0
    if "-e" in argv:
        script = argv[argv.index("-e") + 1]
        if "imux-local-connection" in script:
            return resident()
        if "session.list" in script and "server.status" in script:
            assert "client.action" not in script and "session.attach" not in script
            log("spawns", f"health {os.getpid()}")
            if text("mode") == "eof":
                print("Rex disconnected", file=sys.stderr)
                return 1
            args = json.loads(argv[argv.index("--args") + 1])
            emit({"instance_id": "instance:1", "api_revision": 31,
                  "clients": clients(), "sessions": 1, "origin": args["session_id"] == "session:local"})
            return 0
        log("spawns", f"other {os.getpid()}")
        return 1
    if "do" in argv and "-" in argv:
        log("spawns", f"oneshot {os.getpid()}")
        source = sys.stdin.read()
        if "return {clients=clients,snapshot=" in source:
            emit({"clients": clients(), "snapshot": snapshot()})
        elif "local request = rex.args.request" in source and os.path.exists(path("job_tab")):
            request = json.loads(argv[argv.index("--args") + 1])["request"]
            log("job-requests", json.dumps(request))
            if request["operation"] == "schedule-target":
                assert request["target"] == {"session_id": "session:local", "window_id": "window:job",
                                             "block_id": "block:job"}
                host = "new" if os.path.exists(path("new_host")) else "local"
                emit({"backend": "rex", "label": "Local / Build / Shell",
                      "target": {"session_id": "session:local", "block_id": "block:job"},
                      "guard": {"host_id": host, "instance_id": "instance:1"}})
            else:
                assert request["operation"] == "job-send"
                emit({"sent": 1})
        elif "client.perform" in source:
            args = json.loads(argv[argv.index("--args") + 1])
            assert args["check_client"] and "--session" not in argv
            if os.path.exists(path("no_app")):
                emit({"failure": "client disconnected", "outcome": "none"})
            elif text("mode") == "eof":
                return 0
            else:
                emit({"selected": True})
        else:
            emit(snapshot())
        return 0
    log("spawns", f"other {os.getpid()}")
    return 1


sys.exit(main() or 0)

#!/usr/bin/env python3
"""Benchmark remote session switches or cold picker rows on a connected Rex Mac.

The helper receives the picker's JSON protocol. In switch mode an independent
Apple Event observer times the Mac's selected session. In cold mode each trial
starts a fresh helper and times its first local results and a verified remote row.
The timers exclude keyboard dispatch, Launch Services, and display painting.

Switch mode can also record the Rex event streams of the destination server and,
optionally, of the home server (--events), and sample the SSH tunnel's byte
counters (--tunnel-bytes). Each trial then reports when the Mac answered the
select (T1), resized the target tab (T2), reopened its terminal stream (T3) and
stopped receiving bytes (T4). Each trial also records which route served Enter
(the helper's parked connection or a one-shot `rex do`), from the helper's
descendant processes.

Lookup trials (B10, M-796): --fresh-lookup forgets the host's client id before
each tab or pane Enter, so the trial measures a lookup. Helpers named with
--native-lookup run it as the resident picker does, through this checkout's
Swift driver.
"""
import argparse
from contextlib import ExitStack, contextmanager
import ctypes
import json
import os
from pathlib import Path
import plistlib
import pty
import select
import signal
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import uuid

from test_live_actions import MACOS, Helper, Rex, local_app, require, rex_binary


OSASCRIPT = "/usr/bin/osascript"
JS = 'function run(a){ObjC.import("AppKit"); const r=Application(Number(a[0]));'
FRONT = "Number($.NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier)"
# a[4] is the observation budget in seconds. Failed activations keep observing
# for the server's client.perform timeout, so the budget exceeds the helper's 25 s.
OBSERVE = JS + """
    if (r.currentSession.id() !== a[1]) throw Error("Original session changed");
    console.log("ready");
    const start = Number($.NSProcessInfo.processInfo.systemUptime);
    const budget = Number(a[4] || 20);
    while (Number($.NSProcessInfo.processInfo.systemUptime)-start < budget) {
        const id = r.currentSession.id();
        const now = Number($.NSProcessInfo.processInfo.systemUptime);
        if (id === a[2]) {
            if (a[3] === "probe") r.perform("pane.zoom");
            return now.toString();
        }
        if (id !== a[1]) throw Error("Session changed outside the trial");
        delay(0.015);
    }
    throw Error("Timed out observing the destination");
}"""
OBSERVE_BUDGET_S = 60

TARGETS = ("session", "window", "pane", "single", "same")
ROW_KIND = {"session": "session", "window": "window", "pane": "pane", "single": "window", "same": "window"}
# Reply fields newer helpers may add. Absent fields are recorded as null.
REPLY_FIELDS = ("prepared_client_used", "served_by_parked_connection", "timing_ms", "client_source",
                "focus_pending", "outcome")
CELL_KEYS = ("target", "origin", "load", "prior_tab", "dwell_ms", "enter_after_open_ms", "target_drawn_before",
             "fresh_lookup")
METRICS = ("app_selected_ms", "ack_ms", "t1_ms", "t2_ms", "t3_ms", "t4_ms", "t4_after_ms",
           "home_client_changed_ms", "open_to_row_ms", "open_reply_ms", "prepare_ack_ms", "enter_late_ms",
           "helper_idle_s", "route_idle_s", "burst_bytes_in", "burst_bytes_out",
           "tunnel_bytes_in", "tunnel_bytes_out", "focus_done_ms", "background_lookup_ms", "enter_lookup_ms",
           "fresh_to_enter_ms")
ROUTE_METRICS = ("app_selected_ms", "ack_ms", "t1_ms", "t2_ms", "t3_ms", "t4_ms")
SOURCE_METRICS = ("app_selected_ms", "ack_ms", "enter_lookup_ms", "background_lookup_ms", "fresh_to_enter_ms")
FLAGS = ("prepared_client_used", "served_by_parked_connection", "prepare_sent", "row_in_open_reply",
         "parked_at_enter", "oneshot_focus", "lookup_started", "parked_same_process", "ui_enter",
         "displayed_check", "marks_valid", "burst_complete", "focus_first_read_matched")
MISSING = object()
# Before M-798 the layout-parked connection idled out after 45 s (IDLE, with a 120 s
# LIFETIME, in bc7c61a's rust/src/mac_picker_connection.rs), so a cold Enter on such a
# helper needed 46 s of idle. From M-798 the Enter connection stays until 30 min after
# the last open (4 h at most), so no --idle-s below that gives a newer helper a cold Enter.
PARKED_IDLE_S = 45
# The first line of the M-798 Enter connection's script, which ps shows after "do -e".
ENTER_CONNECTION = "-- imux:enter-connection v1"
IDLE_FOR_COLD_ENTER_S = PARKED_IDLE_S + 1
# client.perform timeout_ms in rex_focus_remote.lua (7 s), plus one round trip. Killing
# the CLI does not retract a perform the server already queued for the app.
PERFORM_WINDOW_S = 8.0
# A reply with focus_pending (M-799) comes before the destination focuses the tab or
# pane. The post-reply checks poll for that focus within this bound (B7).
FOCUS_WAIT_S = 1.0
FOCUS_POLL_S = .025
# The helper reads a pending focus's result under its commit deadline (commit_cap, 15 s,
# in mac_picker_remote.rs), which began before the reply; plus one round trip. Killing
# the CLI then does not retract a focus RPC the server already took.
FOCUS_PHASE_S = 16.0
# Above the helper's 25 s Enter budget (ENTER_BUDGET in mac_picker_remote.rs).
ACTIVATE_TIMEOUT_S = 30
# An old helper ignores `wait` and starts a row lookup, which the stagger cancels at once.
# A home-server exchange it already sent can still land within its 2 s bound (bc7c61a
# mac_picker_focus.rs), so the next instance opens only after that.
OLD_HELPER_PREFILL_PAUSE_S = 2.0
# Colored filler lines for --pane-lines; the awk program contains no single quote.
FILL = ('BEGIN{for(i=1;i<=%d;i++)printf "\\033[3%%dm%%06d interdimux benchmark filler %%s\\033[0m\\n",'
        'i%%7+1,i,"0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz"}')
# One short line every 100 ms, for the destination that has another pane streaming output.
STREAM = ("/bin/sh", "-c", "i=0; while :; do i=$((i+1)); "
          "printf '%06d interdimux benchmark stream\\n' \"$i\"; sleep 0.1; done")
SETTLE_LABELS = ("block_event:size_changed", "block_event:process_changed")


class StopRun(Exception):
    """An activation ended without a helper reply; the trial row is kept for the report."""

    def __init__(self, row, message):
        super().__init__(message)
        self.row = row


class RexApp:
    def __init__(self, pid):
        self.pid = str(pid)

    def script(self, body, *args):
        return json.loads(subprocess.check_output(
            [OSASCRIPT, "-l", "JavaScript", "-e", JS + body + "}", "--", self.pid, *map(str, args)],
            text=True, timeout=12))

    def view(self):
        return self.script("return JSON.stringify({id:r.currentSession.id(), front:" + FRONT + "});")

    def info(self):
        # Read-only: the app's version property and its bundle's Info.plist.
        data = self.script("""
            const app=$.NSRunningApplication.runningApplicationWithProcessIdentifier(Number(a[0]));
            return JSON.stringify({version:r.version(), bundle:app ? app.bundleURL.path.js : null});
        """)
        if data.get("bundle"):
            with open(Path(data["bundle"]) / "Contents/Info.plist", "rb") as file:
                plist = plistlib.load(file)
            data.update(build=plist.get("CFBundleVersion"), short_version=plist.get("CFBundleShortVersionString"))
        return data

    def host_key(self, host):
        return self.script("""
            const list=r.hosts.whose({name:a[1]})();
            if(list.length!==1) throw Error("Host name is ambiguous");
            const h=list[0].properties();
            if(!h.connected || h.name!==a[1]) throw Error("Host unavailable");
            return JSON.stringify(h.id);
        """, host)

    def local_scripting_id(self, session_id, timeout=6):
        # Read-only: the scripting ID of a session on the home server.
        deadline = time.monotonic() + timeout
        while True:
            ids = self.script("""
                const ids=r.sessions.id(), remote=r.sessions.remote();
                return JSON.stringify(ids.filter((id,i)=>!remote[i] && (id===a[1] || id.endsWith("/"+a[1]))));
            """, session_id)
            if len(ids) == 1:
                return ids[0]
            require(not ids and time.monotonic() < deadline, "The Rex app does not list the local origin session")
            time.sleep(.2)

    def show_origin(self, previous, source):
        ok = self.script('if(r.currentSession.id()!==a[1] || ' + FRONT + '''!==Number(a[2]))
            throw Error("Rex view or foreground app changed outside the trial");
            r.show(r.sessions.byId(a[3]));
            return JSON.stringify(r.currentSession.id()===a[3]);
        ''', previous["id"], previous["front"], source)
        require(ok, "Rex did not select the disposable origin session")

    def timed_show(self, source, destination):
        return self.script("""
            if (r.currentSession.id()!==a[1]) throw Error("Rex view changed outside the trial");
            const session=r.sessions.byId(a[2]);
            const start=Number($.NSProcessInfo.processInfo.systemUptime);
            r.show(session);
            const finish=Number($.NSProcessInfo.processInfo.systemUptime);
            return JSON.stringify([start,finish]);
        """, source, destination)

    def perform(self, session, action):
        self.script("""
            if (r.currentSession.id()!==a[1]) throw Error("Rex view changed outside the trial");
            r.perform(a[2]);
            return "true";
        """, session, action)

    def restore(self, previous, owned):
        # Only restore a view still owned by this measurement. Preserve a different
        # application if the user switched to it while Rex was selected.
        return self.script("""
            const id=r.currentSession.id();
            if(!a.slice(3).includes(id)) return JSON.stringify(id===a[1]);
            const frontBefore=""" + FRONT + """;
            r.show(r.sessions.byId(a[1]));
            const restore=frontBefore===Number(a[0]) ? Number(a[2]) : frontBefore;
            if (restore!==Number(a[0]) && """ + FRONT + """===Number(a[0])) {
                const app=$.NSRunningApplication.runningApplicationWithProcessIdentifier(restore);
                if(app) app.activateWithOptions(0);
            }
            return JSON.stringify(r.currentSession.id()===a[1]);
        """, previous["id"], previous["front"], *owned)

    @contextmanager
    def observer(self, source, destination, probe_first_tab=False, budget=OBSERVE_BUDGET_S):
        with subprocess.Popen([OSASCRIPT, "-l", "JavaScript", "-e", OBSERVE, "--",
                               self.pid, source, destination, "probe" if probe_first_tab else "time", str(budget)],
                              text=True, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as watcher:
            try:
                readable, _, _ = select.select([watcher.stderr], [], [], 8)
                require(readable and watcher.stderr.readline().strip() == "ready",
                        "Rex selection changed or observer failed to start")
                yield watcher
            finally:
                if watcher.poll() is None:
                    watcher.kill()


def forwarded_mac_client(clients, pid):
    """The Mac app's client on a server reached through the SSH forward.

    It shares the forward's peer process with this CLI connection, so match that
    pid only. Never fall back to "the only macOS app client"; routing must not either.
    """
    if pid is None:
        return None
    same = [c for c in clients if (c.get("info") or {}).get("kind", "app") == "app"
            and (c.get("info") or {}).get("platform") == "macos" and c.get("connection_state") != "lost"
            and (c.get("principal") or {}).get("kind") == "peer"
            and (c.get("principal") or {}).get("transport") == "unix"
            and (c.get("principal") or {}).get("pid") == pid]
    return same[0]["client_id"] if len(same) == 1 else None


class Server:
    """Disposable sessions on one Rex server. Every CLI use of the route is stamped."""

    def __init__(self, rex, route=None):
        self.rex, self.route = rex, route
        self.owned = {}
        self.last_used = None
        self.physical = None

    def command(self, *args):
        try:
            return self.rex.command(*(["--server=" + self.route] if self.route else []), *args)
        finally:
            self.last_used = time.monotonic()

    def api(self, method, **arguments):
        return self.command("api", "call", method, json.dumps(arguments))

    def new(self, label, window="First", command=("/bin/cat",)):
        session = self.command("new", label, "-c", "/tmp", "--window", window,
                               "--shell=none", "--json", "--", *command)["session_id"]
        self.owned[session] = label
        return session

    def tab(self, session, label, command=("/bin/cat",)):
        require(session in self.owned, "Unknown test session")
        self.command("run", "-s", session, "-c", "/tmp", "--label", label,
                     "--focus=false", "--shell=none", "--json", "--", *command)

    def split(self, session, block, label, command=("/bin/cat",)):
        require(session in self.owned, "Unknown test session")
        self.command("split", "-s", session, "-b", block, "-c", "/tmp", "--label", label,
                     "--focus=false", "--shell=none", "--json", "--", *command)

    def close_window(self, session, window):
        require(session in self.owned, "Unknown test session")
        self.api("session.close_window", session_id=session, window_id=window)

    def view(self, session):
        require(session in self.owned, "Unknown test session")
        data = self.api("session.bootstrap", event_scope="session", attach_session_ids=[session])
        require(data["server_status"]["host_id"] == self.physical, "Server host changed")
        return next(s["view"] for s in data["attached_sessions"] if s["session"]["session_id"] == session)

    def destroy(self, sid, label):
        self.command("do", "-e", """
            local a=rex.args
            local reply,e=rex.call("session.bootstrap",{event_scope="session",attach_session_ids={a.sid}})
            assert(reply,tostring(e)); assert(reply.server_status.host_id==a.host,"Cleanup found another host")
            for _,entry in ipairs(reply.attached_sessions or {}) do
                if entry.session.session_id==a.sid then
                    assert(entry.session.label==a.label,"Disposable session label changed")
                    local done,err=rex.call("session.destroy",{session_id=a.sid})
                    assert(done,tostring(err)); break
                end
            end
            return true
        """, "--args", json.dumps({"sid": sid, "label": label, "host": self.physical}))

    def cleanup(self):
        # Try every session, then check what is left, so one failure leaves no others behind.
        errors = []
        for sid, label in list(self.owned.items()):
            try:
                self.destroy(sid, label)
            except (RuntimeError, ValueError, subprocess.SubprocessError) as error:
                errors.append(f"{label}: {error}")
        try:
            left = self.owned.keys() & {s["session_id"] for s in self.api("session.list")["sessions"]}
            if left:
                errors.append("Disposable sessions still present: " + ", ".join(sorted(self.owned[s] for s in left)))
        except (RuntimeError, ValueError, subprocess.SubprocessError) as error:
            errors.append("session.list: " + str(error))
        require(not errors, "; ".join(errors))

    def reset_focus(self, session, blocks):
        require(session in self.owned, "Unknown test session")
        self.command("do", "-e", """
            local a=rex.args
            local reply,e=rex.call("session.bootstrap",{event_scope="session",attach_session_ids={a.session}})
            assert(reply,tostring(e)); assert(reply.server_status.host_id==a.host)
            for _,block in ipairs(a.blocks) do
                local ok,err=rex.call("session.focus_block",{session_id=a.session,block_id=block})
                assert(ok,tostring(err))
            end
            return true
        """, "--args", json.dumps({"session": session, "host": self.physical, "blocks": blocks}))


class Home(Server):
    """The Mac's own server, used only for a disposable local origin session."""

    def __init__(self, rex):
        super().__init__(rex)
        self.physical = self.api("server.status")["host_id"]


class Remote(Server):
    def __init__(self, rex, host):
        super().__init__(rex)
        self.physical = next(entry["host"]["host_id"] for entry in rex.command("hosts", "list", "--json")["hosts"]
                             if entry["host"]["label"] == host)
        for socket in (Path.home() / "Library/Application Support/rex/ssh").glob("*.sock"):
            self.route = str(socket)
            try:
                if self.api("server.status")["host_id"] == self.physical:
                    return
            except RuntimeError:
                pass
        raise RuntimeError("No verified SSH forward for " + host)

    def mac_client(self):
        # Measurement only, never used for routing.
        me = (self.api("server.whoami").get("principal") or {}).get("pid")
        client = forwarded_mac_client(self.api("client.list", kinds=["app"]).get("clients") or [], me)
        return client, ("pid" if client else "none")


def blocks(view):
    return {b["block_id"]: w["window_id"] for w in view["windows"]
            for layer in w["layers"] for b in layer["blocks"]}


def pane_command(lines):
    if not lines:
        return ("/bin/cat",)
    return ("/bin/sh", "-c", "awk '" + FILL % lines + "'; exec /bin/cat")


def load_name(lines):
    return "lines:%d" % lines if lines else "empty"


def load_commands(load):
    """(pane command, streaming command) for a destination load."""
    if load == "stream":
        return ("/bin/cat",), STREAM
    if load.startswith("lines:"):
        return pane_command(int(load.split(":", 1)[1])), None
    return ("/bin/cat",), None


class Destination:
    """A disposable session with tabs First and Second of two panes each.

    With the stream load, the split in First (never a target) prints a line every 100 ms.
    """
    family = "multi"

    def __init__(self, remote, key, label, load):
        command, stream = load_commands(load)
        self.label, self.load = label, load
        self.session = remote.new(label, command=command)
        self.first = next(iter(blocks(remote.view(self.session))))
        remote.tab(self.session, "Second", command)
        self.tabs = blocks(remote.view(self.session))
        self.other = next(block for block in self.tabs if block != self.first)
        remote.split(self.session, self.other, "Split", command)
        self.pane = next(block for block in blocks(remote.view(self.session)) if block not in self.tabs)
        # Give Zoom Pane a split to operate on even when the Mac stays on First.
        remote.split(self.session, self.first, "First split", stream or command)
        self.layout = blocks(remote.view(self.session))
        self.scripting_id = key + "/" + self.session

    def tab_blocks(self, window):
        return [block for block, tab in self.layout.items() if tab == window]


class Solo:
    """A disposable session with single-pane tabs, like the owner's remote session.

    Drawn-before trials alternate between tabs A and B, which setup displays once,
    so the target is never the tab the Mac displayed last in this session.
    Never-drawn trials target a new tab created for that trial and closed after it.
    """
    family = "solo"

    def __init__(self, remote, key, label, load):
        command, stream = load_commands(load)
        self.remote, self.label, self.load, self.command = remote, label, load, command
        self.session = remote.new(label, window="Solo A", command=command)
        first = next(iter(blocks(remote.view(self.session))))
        remote.tab(self.session, "Solo B", command)
        second = next(block for block in blocks(remote.view(self.session)) if block != first)
        if stream:
            remote.tab(self.session, "Solo stream", stream)
        self.refresh()
        self.order = [first, second]
        self.last = None
        self.drawn = set()
        self.fresh = 0
        self.scripting_id = key + "/" + self.session

    def refresh(self):
        self.layout = self.tabs = blocks(self.remote.view(self.session))

    def next_drawn(self):
        return self.order[0] if self.last == self.order[1] else self.order[1]

    def add_fresh(self):
        self.fresh += 1
        known = set(self.layout)
        self.remote.tab(self.session, "Fresh %d" % self.fresh, self.command)
        self.refresh()
        new = [block for block in self.layout if block not in known]
        require(len(new) == 1, "Could not identify the new single-pane tab")
        return new[0]

    def close(self, block):
        self.remote.close_window(self.session, self.tabs[block])
        self.refresh()

    def tab_blocks(self, window):
        return [block for block, tab in self.layout.items() if tab == window]


def mac_focused_block(app, remote, session, scripting_id):
    # The remote server's active_window_id can disagree with the tab Rex displays.
    # Zoom through the Mac, observe which disposable pane received it, then undo it.
    require(session in remote.owned, "Focus probe needs a disposable session")
    app.perform(scripting_id, "pane.zoom")
    return read_zoomed_block(remote, session)


def try_zoomed_block(remote, session, timeout=3):
    deadline = time.monotonic() + timeout
    while True:
        zoomed = [w for w in remote.view(session)["windows"] if w.get("zoomed_block_id")]
        if zoomed:
            require(len(zoomed) == 1, "Ambiguous zoom in the disposable session")
            window = zoomed[0]
            remote.api("session.zoom_block", session_id=session, window_id=window["window_id"], zoom=False)
            return window["zoomed_block_id"]
        if time.monotonic() >= deadline:
            return None
        time.sleep(.04)


def read_zoomed_block(remote, session):
    block = try_zoomed_block(remote, session)
    require(block, "No disposable pane received Zoom Pane from the Mac")
    return block


def picker_target(helper, context, label, session, window, block, kind, exact_block=False):
    helper.request("open", context=context)
    deadline = time.monotonic() + 35
    while True:
        helper.request("remote_update", expected="remote_update")
        result = helper.request("query", scope="all", query=label)
        for row in result["rows"]:
            if row.get("session_id") != session or row.get("stale"):
                continue
            if (row["kind"] == kind and (kind == "session" or row.get("window_id") == window)
                    and (kind != "pane" or row.get("block_id") == block)
                    and (not exact_block or row.get("block_id") == block)):
                return row["id"]
        require(time.monotonic() < deadline, "Picker did not publish exact " + kind)
        time.sleep(.04)


@contextmanager
def native_driver(directory, catalog=False):
    # A cold-row driver only accepts read-only catalog requests. The switch driver
    # reveals sessions, and runs client lookups (B10) for requests naming `lookup`.
    lookup = 'RemoteSessionAutomation.lookup(%s, request: request, beforePrompt: {})'
    operation = ('["hosts": RemoteSessionAutomation.boundedCatalog(RemoteSessionAutomation.readCatalog(request), '
                 'token: request["token"] as? UInt64 ?? 0)]' if catalog else
                 '(request["lookup"] as? String == "prepare" ? %s : request["lookup"] as? String == "identify" '
                 '? %s : RemoteSessionAutomation.reveal(request))'
                 % (lookup % ".prepareRemoteClient", lookup % ".identifyRemoteClient"))
    main = directory / "main.swift"
    main.write_text("""
import Foundation
while let line = readLine() {
    guard let request = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        else { exit(2) }
    let result: [String: Any] = OPERATION
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result))
    FileHandle.standardOutput.write(Data([10]))
}
""".replace("OPERATION", operation))
    binary = directory / "native-driver"
    subprocess.run(["xcrun", "swiftc", "-O", str(MACOS / "Sources/RemoteSessionAutomation.swift"),
                    str(main), "-framework", "AppKit", "-o", str(binary)], check=True)
    with subprocess.Popen([str(binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as driver:
        try:
            yield driver
        finally:
            driver.stdin.close()
            if driver.poll() is None:
                driver.terminate()


def send_native(driver, request):
    driver.stdin.write(json.dumps(request) + "\n")
    driver.stdin.flush()


def read_native(driver):
    require(select.select([driver.stdout], [], [], 25)[0], "Native driver timed out")
    return json.loads(driver.stdout.readline())


class NativeLookups:
    """A helper driven as the resident picker drives it (B10, M-796).

    Every open advertises `native_lookup`. A background lookup grant on any reply
    is run by the Swift driver and answered with `native_lookup_done`, whose reply
    can carry the next grant; the answers are attached to the reply as
    `native_lookup_replies`. With `hold` the next grant is left unanswered, so an
    Enter right after a fresh lookup runs that lookup itself. `activate()` sends an
    Enter's own lookup (`identify_remote`) to `lookup_driver`.
    """

    def __init__(self, helper, driver):
        self.helper, self.lookup_driver = helper, driver
        self.hold = False
        self.held = []

    def __getattr__(self, name):
        return getattr(self.helper, name)

    def request(self, request_type, expected="results", **fields):
        if request_type == "open":
            fields["native_lookup"] = True
        reply = self.helper.request(request_type, expected=expected, **fields)
        if request_type == "open" and reply.get("type") == "results" and reply.get("native_lookups") is not True:
            # Its lookups would take the process path, so the arm would not measure native lookups.
            raise RuntimeError("--native-lookup: the helper did not take native lookups (a standalone or pre-M-796 "
                               "build, or one outside the app bundle)")
        grant = reply.get("native_lookup")
        while grant:
            if self.hold:
                self.hold = False
                self.held.append(grant)
                break
            send_native(self.lookup_driver, dict(grant, lookup="prepare"))
            done = self.helper.request("native_lookup_done", expected="native_lookup_done", token=grant["token"],
                                       result=read_native(self.lookup_driver))
            reply.setdefault("native_lookup_replies", []).append(done)
            grant = done.get("native_lookup")
        return reply


def activate(helper, target, driver):
    """The raw reply. An error that carries `outcome` (helpers from M-804 on) is
    returned for the trial row; an older helper's error still raises."""
    lookups = getattr(helper, "lookup_driver", None)
    expected = ("activated", "error") + (("identify_remote",) if lookups else ())
    if driver is None:
        reply = helper.request("activate", expected=expected, target_id=target, timeout=ACTIVATE_TIMEOUT_S)
        while reply.get("type") == "identify_remote":
            # B10: the resident picker runs this Enter's lookup, then the helper commits.
            send_native(lookups, dict(reply, lookup="identify"))
            reply = helper.request("complete_remote_identify", expected=expected, activation_id=reply["id"],
                                   token=reply["token"], result=read_native(lookups), timeout=ACTIVATE_TIMEOUT_S)
    else:
        request = helper.request("activate", expected="reveal_remote", target_id=target, native_reveal=True,
                                 timeout=ACTIVATE_TIMEOUT_S)
        send_native(driver, request)
        reply = helper.request("complete_remote_reveal", expected=("activated", "error"), activation_id=request["id"],
                               result=read_native(driver), timeout=ACTIVATE_TIMEOUT_S)
    if reply.get("type") == "error" and "outcome" not in reply:
        raise RuntimeError("Helper activate failed: " + str(reply.get("message", "error")))
    return reply


def switch_cases(kinds, compare_remembered_tab, reverse):
    for kind in kinds:
        if kind not in ("window", "pane"):
            yield kind, None
            continue
        states = ("inactive", "remembered") if compare_remembered_tab else ("inactive",)
        for state in (reversed(states) if reverse else states):
            yield kind, state


def trial_cases(targets, compare_remembered_tab, dwell_ms, enter_after_open_ms,
                origins=("remote",), loads=("empty",)):
    """Every cell, in the order one round runs them.

    A single-pane target has a drawn-before and a never-drawn case. A tab change
    inside the session on screen has no separate origin.
    """
    timings = ([{"enter_after_open_ms": n} for n in enter_after_open_ms] if enter_after_open_ms
               else [{"dwell_ms": n} for n in dwell_ms])
    for kind, prior in switch_cases(targets, compare_remembered_tab, False):
        for drawn in ((True, False) if kind == "single" else (None,)):
            for origin in ((None,) if kind == "same" else origins):
                for load in loads:
                    for timing in timings:
                        case = {"target": kind, "load": load, **timing}
                        if prior:
                            case["prior_tab"] = prior
                        if drawn is not None:
                            case["target_drawn_before"] = drawn
                        if origin:
                            case["origin"] = origin
                        yield case


def app_client(rex, requested):
    clients = [c for c in rex.api("client.list", kinds=["app"])["clients"] if local_app(c)
               and (not requested or c["client_id"] == requested)]
    require(len(clients) == 1, "Select exactly one local Rex app with --client")
    return clients[0]


def ms(start, end):
    return round((end - start) * 1000, 2)


def await_focus(remote, session, window, block, until):
    """The first time the destination's active tab, and with `block` that tab's focused
    pane, match, and how many reads that took; (None, reads) once `until` passes.
    Read-only: it never changes the focus."""
    reads = 0
    while True:
        state = remote.view(session)
        reads += 1
        chosen = next((w for w in state.get("windows") or () if w.get("window_id") == window), None)
        if state.get("active_window_id") == window and (block is None or (chosen or {}).get("focused_block_id") == block):
            return time.monotonic(), reads
        if time.monotonic() >= until:
            return None, reads
        time.sleep(FOCUS_POLL_S)


def sleep_until(deadline):
    remaining = deadline - time.monotonic()
    if remaining > 0:
        time.sleep(remaining)


def sends_prepare(delay_ms, wait_ms):
    """The native picker submits preparation once a row stays highlighted for the
    delay; Enter cancels a timer that has not fired. A zero delay sends it at once."""
    return delay_ms == 0 or delay_ms < wait_ms


def reply_fields(reply):
    fields = {key: reply.get(key) for key in REPLY_FIELDS}
    extra = {key: value for key, value in reply.items() if key not in ("id", "type", *REPLY_FIELDS)}
    if extra:
        fields["reply_extra"] = extra
    return fields


# Helper descendants. libproc reads one process tree in well under a millisecond;
# `ps -axww` takes about 90 ms here, too slow to see a one-shot focus start.

class LibProc:
    """Children and arguments of processes from libproc and sysctl(KERN_PROCARGS2)."""
    CTL_KERN, KERN_PROCARGS2, PROC_PIDTBSDINFO, BSDINFO_SIZE, SZOMB = 1, 49, 3, 136, 5

    def __init__(self):
        self.libc = ctypes.CDLL(None, use_errno=True)
        self.lib = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
        self.lib.proc_listchildpids.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
        self.lib.proc_listchildpids.restype = ctypes.c_int
        self.lib.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
        self.lib.proc_pidinfo.restype = ctypes.c_int
        self.libc.sysctl.argtypes = [ctypes.POINTER(ctypes.c_int), ctypes.c_uint, ctypes.c_void_p,
                                     ctypes.POINTER(ctypes.c_size_t), ctypes.c_void_p, ctypes.c_size_t]
        self.libc.sysctl.restype = ctypes.c_int
        self.pids = (ctypes.c_int * 4096)()
        self.args = ctypes.create_string_buffer(1 << 20)
        self.info = ctypes.create_string_buffer(self.BSDINFO_SIZE)
        self.lock = threading.Lock()

    def children(self, pid):
        with self.lock:
            count = self.lib.proc_listchildpids(pid, self.pids, ctypes.sizeof(self.pids))
            return [self.pids[i] for i in range(min(max(count, 0), len(self.pids))) if self.pids[i] > 0]

    def alive(self, pid):
        # A zombie or a vanished process has no BSD info.
        with self.lock:
            size = self.lib.proc_pidinfo(pid, self.PROC_PIDTBSDINFO, 0, self.info, self.BSDINFO_SIZE)
            return size == self.BSDINFO_SIZE and int.from_bytes(self.info.raw[4:8], "little") != self.SZOMB

    def command(self, pid):
        with self.lock:
            mib = (ctypes.c_int * 3)(self.CTL_KERN, self.KERN_PROCARGS2, pid)
            size = ctypes.c_size_t(ctypes.sizeof(self.args))
            if self.libc.sysctl(mib, 3, self.args, ctypes.byref(size), None, 0) != 0:
                return None
            raw = ctypes.string_at(self.args, size.value)
        return procargs_command(raw)


def procargs_command(raw):
    """Arguments joined by spaces from a KERN_PROCARGS2 buffer: argc, exec path, padding, argv."""
    if len(raw) < 4:
        return None
    argc = int.from_bytes(raw[:4], "little")
    rest = raw[4:]
    end = rest.find(b"\0")
    rest = rest[end:].lstrip(b"\0") if end >= 0 else b""
    return " ".join(part.decode(errors="replace") for part in rest.split(b"\0")[:argc])


_LIBPROC = []


def libproc():
    if not _LIBPROC:
        try:
            _LIBPROC.append(LibProc())
        except (OSError, AttributeError):
            _LIBPROC.append(None)
    return _LIBPROC[0]


def ps_table():
    return subprocess.run(["ps", "-axww", "-o", "pid=,ppid=,args="], capture_output=True,
                          text=True, timeout=5).stdout


def parse_ps(ps_text):
    children, commands = {}, {}
    for line in ps_text.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) < 2 or not parts[0].isdigit() or not parts[1].isdigit():
            continue
        pid, parent = int(parts[0]), int(parts[1])
        children.setdefault(parent, []).append(pid)
        commands[pid] = parts[2] if len(parts) > 2 else ""
    return children, commands


def descendants(roots, children, command, alive=None):
    """{pid: (root, command)} for every live descendant of each root."""
    found = {}
    for root in roots:
        stack = list(children(root))
        while stack:
            pid = stack.pop()
            if pid in found or pid in roots or (alive and not alive(pid)):
                continue
            found[pid] = (root, command(pid) or "")
            stack.extend(children(pid))
    return found


def process_table(roots):
    lib = libproc()
    if lib:
        return descendants(roots, lib.children, lib.command, lib.alive)
    children, commands = parse_ps(ps_table())
    return descendants(roots, lambda pid: children.get(pid, ()), commands.get)


def process_alive(pid):
    lib = libproc()
    if lib:
        return lib.alive(pid)
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def process_kind(command, endpoints):
    """What a helper descendant is doing, from its arguments.

    parked: a kept connection that serves Enter: before M-798 the layout+focus connection
    ("local function layout()"), from M-798 the Enter connection, whose script starts with its
    marker line ("-- imux:enter-connection v1", mac_picker_connection.rs script()).
    oneshot: a one-shot focus. From M-804 its script is rex_focus_remote.lua wrapped as
    "local function focus(target, conn)"; before, it started with the file's first line.
    lookup: an Enter-time client lookup (the helper or, from M-804, the picker binary with
    --identify-remote-client). prepare: a background lookup.
    """
    command = command or ""
    via = any(("--server=" + endpoint) in command for endpoint in endpoints if endpoint)
    if via and (" do -e local function layout()" in command or " do -e " + ENTER_CONNECTION in command):
        return "parked"
    if via and (" do -e local target = rex.args" in command or " do -e local function focus(target, conn)" in command):
        return "oneshot"
    if "--identify-remote-client" in command:
        return "lookup"
    if "--prepare-remote-client" in command or "interdimux_macos_prepare_remote_client" in command:
        return "prepare"
    return None


def own_parked(table, root, endpoints):
    return sorted(pid for pid, (owner, command) in table.items()
                  if owner == root and process_kind(command, endpoints) == "parked")


def route_evidence(at_enter, samples, root, endpoints, start):
    """What the helper's descendants show about the route that served Enter.

    at_enter: the process table read just before Enter; samples: (stamp, table)
    pairs from Enter until the reply. Only processes absent at Enter count as started.
    """
    def own(table):
        return {pid: process_kind(command, endpoints) for pid, (owner, command) in table.items() if owner == root}
    enter = own(at_enter)
    first = {}
    for stamp, table in samples:
        for pid, kind in own(table).items():
            if kind and pid not in enter and kind not in first:
                first[kind] = stamp
    seen = lambda kind: ms(start, first[kind]) if kind in first else None
    parked = sorted(pid for pid, kind in enter.items() if kind == "parked")
    return {"parked_at_enter": len(parked), "parked_pids_at_enter": parked,
            "parked_all_helpers_at_enter": len([pid for pid, (_, command) in at_enter.items()
                                                if process_kind(command, endpoints) == "parked"]),
            "prepare_lookup_at_enter": "prepare" in enter.values(),
            "oneshot_focus": "oneshot" in first, "oneshot_seen_ms": seen("oneshot"),
            "lookup_started": "lookup" in first, "lookup_seen_ms": seen("lookup")}


def enter_route(reply, evidence, native=False):
    """(route, source): the helper's reply field wins; otherwise infer it from processes."""
    if native:
        return "native", "driver"
    served = (reply or {}).get("served_by_parked_connection")
    if isinstance(served, bool):
        return ("parked" if served else "oneshot"), "reply"
    if evidence.get("oneshot_focus"):
        return "oneshot", "processes"
    if reply is not None and evidence.get("parked_at_enter"):
        return "parked", "processes"
    return "unknown", None


class ProcessWatch:
    """Snapshots of the helpers' descendants every `interval` seconds until stopped."""

    def __init__(self, roots, interval=.02):
        self.roots, self.interval = list(roots), interval
        self.samples = []
        self.done = threading.Event()
        self.thread = threading.Thread(target=self._run, name="process-watch", daemon=True)

    def start(self):
        self.thread.start()
        return self

    def _run(self):
        while True:
            self.samples.append((time.monotonic(), process_table(self.roots)))
            if self.done.wait(self.interval):
                return

    def stop(self):
        self.done.set()
        self.thread.join(timeout=3)
        self.samples.append((time.monotonic(), process_table(self.roots)))
        return self.samples


def kill_tree(roots, timeout=5):
    """Stop and kill every descendant of the roots, then wait until none is left.

    The whole tree is collected and stopped first: a child whose parent dies is
    adopted by launchd and would leave the walk. CLI children of the helper run in
    their own process groups (rust/src/dirs.rs:133), so killing the helper's group
    does not reach them. The roots themselves are not signalled.
    """
    roots = set(roots)
    me = os.getpid()
    victims = []

    def send(pid, sig):
        try:
            os.kill(pid, sig)
        except ProcessLookupError:
            pass

    for _ in range(10):
        found = [pid for pid in process_table(roots) if pid not in victims and pid != me]
        if not found:
            break
        for pid in found:
            victims.append(pid)
            send(pid, signal.SIGSTOP)
    for pid in victims:
        send(pid, signal.SIGKILL)
    deadline = time.monotonic() + timeout
    while True:
        extra = [pid for pid in process_table(roots) if pid not in victims and pid != me]
        for pid in extra:
            victims.append(pid)
            send(pid, signal.SIGKILL)
        left = [pid for pid in victims if process_alive(pid)]
        if not left and not extra:
            return len(victims)
        require(time.monotonic() < deadline, "Helper child processes survived: " + ", ".join(map(str, left)))
        time.sleep(.05)


# Event marks. `rex events --json` prints one object per line; a session event is
# wrapped in session_event and a terminal event once more in block_event.

def unwrap_event(event):
    """Return (label, session_id, block_id, payload) for one event object."""
    kind = event.get("type")
    payload = event.get("payload") if isinstance(event.get("payload"), dict) else {}
    if kind != "session_event":
        return kind, None, None, payload
    inner = payload.get("event") if isinstance(payload.get("event"), dict) else {}
    inner_payload = inner.get("payload") if isinstance(inner.get("payload"), dict) else {}
    if inner.get("type") != "block_event":
        return inner.get("type"), payload.get("session_id"), inner_payload.get("block_id"), inner_payload
    name = str(inner_payload.get("name") or "").rsplit(".", 1)[-1]
    data = inner_payload.get("payload") if isinstance(inner_payload.get("payload"), dict) else {}
    return "block_event:" + name, payload.get("session_id"), inner_payload.get("block_id"), data


def mentions(value, needle):
    if value == needle:
        return True
    if isinstance(value, dict):
        return any(mentions(item, needle) for item in value.values())
    if isinstance(value, list):
        return any(mentions(item, needle) for item in value)
    return False


def error_code(payload):
    error = payload.get("error")
    if isinstance(error, dict):
        return error.get("code") or error.get("message") or True
    return error or payload.get("code")


def trial_marks(events, start, end, client_id=None, target_blocks=(), session_blocks=()):
    """Extract T1-T3 from (receipt time, event) pairs in receipt order.

    T1: the first client_performed naming the client (session.select when the
    event names its action). T2: the first size_changed of a target block owned
    by the client. T3: the first process_changed of a target block whose
    generation differs from the last one seen before the trial. Times are ms
    after `start`; only events received before `end` count. Missing marks are None.
    Without a client id, nothing is filtered by owner and the owners seen are listed.
    """
    targets = set(target_blocks)
    scope = targets | set(session_blocks)
    generations = {}
    marks = {"t1_ms": None, "t1_action": None, "t1_error": None,
             "t2_ms": None, "t2_block": None, "t2_owner_matched": None,
             "t3_ms": None, "t3_block": None, "t3_generation": None, "t3_previous_generation": None,
             "client_changed_ms": None}
    resized, restarted, first, owners = set(), set(), {}, set()
    for stamp, event in events:
        if stamp >= end:
            break
        label, _, block, payload = unwrap_event(event)
        if stamp < start:
            if label == "block_event:process_changed":
                generations[block] = payload.get("generation")
            continue
        offset = ms(start, stamp)
        if label not in first and len(first) < 40:
            first[label] = offset
        if label == "client_performed":
            action = payload.get("action")
            if (marks["t1_ms"] is None and (client_id is None or mentions(payload, client_id))
                    and action in (None, "session.select")):
                marks.update(t1_ms=offset, t1_action=action, t1_error=error_code(payload))
        elif label == "client_changed":
            if marks["client_changed_ms"] is None and client_id is not None and mentions(payload, client_id):
                marks["client_changed_ms"] = offset
        elif label == "block_event:size_changed" and block in scope:
            owner = payload.get("owner")
            if client_id is None:
                owners.add(str(owner))
            elif owner is not None and owner != client_id:
                continue
            resized.add(block)
            if block in targets and marks["t2_ms"] is None:
                marks.update(t2_ms=offset, t2_block=block,
                             t2_owner_matched=None if owner is None or client_id is None else True)
        elif label == "block_event:process_changed" and block in scope:
            generation = payload.get("generation")
            previous = generations.get(block, MISSING)
            if previous is not MISSING and generation is not None and generation == previous:
                continue
            generations[block] = generation
            restarted.add(block)
            if block in targets and marks["t3_ms"] is None:
                marks.update(t3_ms=offset, t3_block=block, t3_generation=generation,
                             t3_previous_generation=None if previous is MISSING else previous)
    marks.update(size_changed_blocks=len(resized), process_changed_blocks=len(restarted), first_ms=first)
    if client_id is None:
        marks["size_changed_owners"] = sorted(owners)
    return marks


def keeps_line(line, owned):
    """Cheap pre-filter: a session event line is parsed only if it names an owned session."""
    return b"session_event" not in line or any(session.encode() in line for session in owned)


class EventRecorder:
    """Run `rex events --all --json` and stamp each line with time.monotonic() on receipt.

    Session events are kept only for sessions `owned()` lists (the disposable ones).
    Other session lines are counted without being parsed, so terminal content of
    other sessions never reaches memory or the log file.
    """

    def __init__(self, rex, name, server=None, owned=None, log_dir=None):
        self.name = name
        self.owned = owned or (lambda: ())
        self.lock = threading.Lock()
        self.items = []
        self.dropped = {}
        self.prefiltered = 0
        self.unparsed = 0
        self.last_event = {}
        self.closed_at = None
        self.raw = (log_dir / f"events-{name}.jsonl").open("w") if log_dir else None
        self.stderr = (log_dir / f"events-{name}.stderr").open("w+b") if log_dir else tempfile.TemporaryFile()
        command = [rex.executable, "--autostart=false", "--color=never",
                   *(["--server=" + server] if server else []), "events", "--all", "--json"]
        self.process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                        stderr=self.stderr, env=rex.environment, bufsize=0,
                                        start_new_session=True)
        self.thread = threading.Thread(target=self._read, name="events-" + name, daemon=True)
        self.thread.start()

    def _read(self):
        descriptor = self.process.stdout.fileno()
        pending = b""
        while True:
            try:
                chunk = os.read(descriptor, 65536)
            except OSError:
                break
            stamp = time.monotonic()
            if not chunk:
                break
            pending += chunk
            *lines, pending = pending.split(b"\n")
            for line in lines:
                if line.strip():
                    self._add(stamp, line)
        self.closed_at = time.monotonic()

    def _add(self, stamp, line):
        owned = list(self.owned())
        if not keeps_line(line, owned):
            with self.lock:
                self.prefiltered += 1
            return
        try:
            event = json.loads(line)
        except ValueError:
            self.unparsed += 1
            return
        if not isinstance(event, dict):
            self.unparsed += 1
            return
        if event.get("type") == "session_event":
            session = (event.get("payload") or {}).get("session_id")
            label = unwrap_event(event)[0]
            if session not in owned:
                with self.lock:
                    self.dropped[label] = self.dropped.get(label, 0) + 1
                return
            if label in SETTLE_LABELS:
                self.last_event[session] = stamp
        with self.lock:
            self.items.append((stamp, event))
            if self.raw:
                self.raw.write(json.dumps({"t": round(stamp, 6), "event": event}) + "\n")
                self.raw.flush()

    def events(self, since=None):
        with self.lock:
            if since is None:
                return list(self.items)
            index = len(self.items)
            while index and self.items[index - 1][0] >= since:
                index -= 1
            return self.items[index:]

    def alive(self):
        return self.process.poll() is None and self.closed_at is None

    def joined(self, since, until):
        return sum(1 for stamp, event in self.events(since=since)
                   if stamp < until and event.get("type") == "client_joined")

    def last_session_event(self, session):
        return self.last_event.get(session)

    def verify(self, call, attempts=3, timeout=2):
        """Positive control: a read-only CLI call must show up as client_joined.

        The stream gives no ready signal and connects through the tunnel more
        slowly than a short call, so a call that ends before it starts is retried.
        """
        for _ in range(attempts):
            started = time.monotonic()
            try:
                call()
            except RuntimeError:
                return False
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                if any(event.get("type") == "client_joined" for _, event in self.events(since=started)):
                    return True
                if self.process.poll() is not None:
                    return False
                time.sleep(.05)
        return False

    def stop(self):
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=3)
        self.thread.join(timeout=3)
        self.process.stdout.close()
        self.stderr.seek(0)
        tail = self.stderr.read()[-400:].decode(errors="replace").strip()
        self.stderr.close()
        if self.raw:
            self.raw.close()
        return {"server": self.name, "events_kept": len(self.items), "dropped": self.dropped,
                "prefiltered": self.prefiltered, "unparsed": self.unparsed,
                "closed_early": self.closed_at is not None and self.process.returncode not in (None, -15),
                "stderr_tail": tail}


def parse_nettop(text, pid):
    for line in text.splitlines():
        parts = line.strip().split(",")
        if len(parts) >= 3 and parts[0].endswith("." + str(pid)) and parts[1].isdigit() and parts[2].isdigit():
            return int(parts[1]), int(parts[2])
    return None


def tunnel_pid(ps_text, route):
    """The ssh process forwarding the route, from `ps -o pid=,ppid=,args=` output."""
    for line in ps_text.splitlines():
        parts = line.strip().split(None, 2)
        if len(parts) == 3 and parts[0].isdigit():
            command = parts[2]
            if command.split(" ", 1)[0].endswith("ssh") and ("-L " + route + ":") in command:
                return int(parts[0])
    return None


class TunnelBytes:
    """Cumulative bytes of the SSH tunnel process, read with one nettop sample.

    nettop prints nothing and does not exit when its output is not a terminal,
    so each sample runs it under a pseudo-terminal and stops it after one line.
    One sample takes about 120 ms; nettop accepts only whole-second intervals.
    """

    def __init__(self, route):
        self.pid = tunnel_pid(ps_table(), route)
        require(self.pid, "No ssh tunnel process found for " + route)

    def sample(self, timeout=4):
        master, slave = pty.openpty()
        try:
            process = subprocess.Popen(["nettop", "-P", "-x", "-L", "1", "-J", "bytes_in,bytes_out",
                                        "-p", str(self.pid)], stdin=slave, stdout=slave, stderr=slave,
                                       start_new_session=True)
        except OSError:
            os.close(master)
            os.close(slave)
            return None
        os.close(slave)
        output, result, deadline = b"", None, time.monotonic() + timeout
        try:
            while result is None and time.monotonic() < deadline:
                if not select.select([master], [], [], .1)[0]:
                    continue
                try:
                    chunk = os.read(master, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                output += chunk
                result = parse_nettop(output.decode(errors="replace"), self.pid)
        finally:
            if process.poll() is None:
                process.kill()
            process.wait()
            os.close(master)
        return result


def measure_baseline(tunnel, seconds):
    """Byte rate of the tunnel with the recorders and helpers running and no trial."""
    first, started = tunnel.sample(), time.monotonic()
    time.sleep(seconds)
    second, finished = tunnel.sample(), time.monotonic()
    if not first or not second:
        return None
    span = finished - started
    return {"seconds": round(span, 2), "bytes_in_per_s": round((second[0] - first[0]) / span, 1),
            "bytes_out_per_s": round((second[1] - first[1]) / span, 1)}


def burst_quiet(samples, not_before, quiet_bytes, window_s, baseline_in=0.0):
    """True once bytes_in rose less than quiet_bytes (beyond the baseline) over the
    last window_s, in a window that starts no earlier than not_before."""
    if not samples:
        return False
    last = samples[-1]
    starts = [s for s in samples if s[0] >= not_before and last[0] - s[0] >= window_s]
    if not starts:
        return False
    base = starts[-1]
    return last[1] - base[1] < quiet_bytes + baseline_in * (last[0] - base[0])


def burst_stats(samples, enter, baseline=(0.0, 0.0), rise_bytes=1024):
    """T4 and burst bytes from (stamp, bytes_in, bytes_out) samples.

    T4 is the first sample after the last rise of bytes_in above rise_bytes plus
    the baseline; the rise happened between t4_after_ms and t4_ms. Burst bytes run
    from the last sample at or before Enter to the last sample, minus the baseline.
    """
    before = [s for s in samples if s[0] <= enter]
    after = [s for s in samples if s[0] > enter]
    if not before or not after:
        return {}
    base, last = before[-1], after[-1]
    previous, t4 = base, None
    for sample in after:
        if sample[1] - previous[1] > rise_bytes + baseline[0] * (sample[0] - previous[0]):
            t4 = (previous[0], sample[0])
        previous = sample
    span = last[0] - base[0]
    return {"t4_ms": ms(enter, t4[1]) if t4 else None, "t4_after_ms": ms(enter, t4[0]) if t4 else None,
            "burst_bytes_in": round(last[1] - base[1] - baseline[0] * span),
            "burst_bytes_out": round(last[2] - base[2] - baseline[1] * span),
            "burst_from_ms": ms(enter, base[0]), "burst_to_ms": ms(enter, last[0])}


class TunnelWatch:
    """nettop samples about every 150 ms from before the open until the burst is over.

    The burst is over when bytes_in stays quiet for 500 ms in a window starting
    after the helper's reply, or after max_s from Enter.
    """
    INTERVAL, WINDOW = .15, .5

    def __init__(self, tunnel, baseline_in=0.0, quiet_bytes=4096, max_s=10.0):
        self.tunnel, self.baseline_in, self.quiet_bytes, self.max_s = tunnel, baseline_in, quiet_bytes, max_s
        self.samples = []
        self.enter = self.not_before = None
        self.capped = False
        self.stopping = threading.Event()
        self.done = threading.Event()
        self.thread = threading.Thread(target=self._run, name="tunnel-watch", daemon=True)

    def start(self):
        self.thread.start()
        return self

    def _run(self):
        try:
            next_at = time.monotonic()
            while not self.stopping.is_set():
                value = self.tunnel.sample()
                stamp = time.monotonic()
                if value:
                    self.samples.append((stamp, value[0], value[1]))
                if self.enter is not None:
                    if stamp - self.enter >= self.max_s:
                        self.capped = True
                        return
                    if self.not_before is not None and burst_quiet(self.samples, self.not_before, self.quiet_bytes,
                                                                   self.WINDOW, self.baseline_in):
                        return
                next_at += self.INTERVAL
                self.stopping.wait(max(0, next_at - time.monotonic()))
        finally:
            self.done.set()

    def wait(self, timeout):
        return self.done.wait(timeout)

    def stop(self):
        self.stopping.set()
        self.thread.join(timeout=6)


def percentile(values, q):
    values = sorted(values)
    if len(values) == 1:
        return values[0]
    position = (len(values) - 1) * q
    low = int(position)
    high = min(low + 1, len(values) - 1)
    return values[low] + (values[high] - values[low]) * (position - low)


def numbers(rows, metric):
    return [r[metric] for r in rows if isinstance(r.get(metric), (int, float)) and not isinstance(r.get(metric), bool)]


def summarize(rows, arm_order):
    """Median and p95 per cell and arm, with a split by the route that served Enter.
    Failed trials count as errors only."""
    cells, groups = [], {}
    for row in rows:
        cell = tuple((key, row[key]) for key in CELL_KEYS if row.get(key) is not None)
        if cell not in groups:
            cells.append(cell)
            groups[cell] = {}
        groups[cell].setdefault(row["helper"], []).append(row)
    summaries = []
    for cell in cells:
        for arm in sorted(groups[cell], key=lambda name: arm_order.index(name) if name in arm_order else len(arm_order)):
            trials = groups[cell][arm]
            ok = [r for r in trials if not r.get("error")]
            summary = {"helper": arm, **dict(cell), "trials": len(trials), "errors": len(trials) - len(ok)}
            # Trials whose focus never landed after an early reply (B7); their arrival still counts.
            focus_errors = sum(1 for r in trials if r.get("trial_error"))
            if focus_errors:
                summary["trial_errors"] = focus_errors
            median, p95 = {}, {}
            for metric in METRICS:
                values = numbers(ok, metric)
                if values:
                    median[metric] = round(statistics.median(values), 2)
                    p95[metric] = round(percentile(values, .95), 2)
                    median[metric + "_n"] = len(values)
            for metric in ("app_selected_ms", "ack_ms"):
                summary[metric] = median.get(metric)
            summary.update(median=median, p95=p95)
            for flag in FLAGS:
                values = [r[flag] for r in trials if r.get(flag) is not None]
                if values:
                    summary[flag + "_trials"] = sum(1 for value in values if value)
                    summary[flag + "_reported"] = len(values)
            # Where each Enter's client id came from, and what each failure meant for the Mac.
            for field, name in (("client_source", "client_sources"), ("outcome", "outcomes")):
                counts = {}
                for r in trials:
                    if isinstance(r.get(field), str):
                        counts[r[field]] = counts.get(r[field], 0) + 1
                if counts:
                    summary[name] = counts
            # B10: a lookup cell's medians per source, so a joined background lookup
            # (helpers before M-796) is never mixed with an Enter-time one.
            sources = {}
            for r in trials:
                if isinstance(r.get("client_source"), str):
                    sources.setdefault(r["client_source"], []).append(r)
            if any(r.get("fresh_lookup") for r in trials) and sources:
                summary["by_source"] = {}
                for source, group in sources.items():
                    good = [r for r in group if not r.get("error")]
                    entry = {"trials": len(group), "errors": len(group) - len(good)}
                    for metric in SOURCE_METRICS:
                        values = numbers(good, metric)
                        if values:
                            entry[metric] = round(statistics.median(values), 2)
                    summary["by_source"][source] = entry
            # A helper that never reports its route, with a kept connection alive at
            # some Enters and not at others: the cell may mix both routes.
            parked = [r["parked_at_enter"] for r in trials if isinstance(r.get("parked_at_enter"), int)]
            if (parked and min(parked) == 0 < max(parked)
                    and not any(isinstance(r.get("served_by_parked_connection"), bool) for r in trials)):
                summary["parked_possible"] = True
            routes = {}
            for r in trials:
                if r.get("enter_route"):
                    routes.setdefault(r["enter_route"], []).append(r)
            if routes:
                summary["routes"] = {route: len(group) for route, group in routes.items()}
                summary["by_route"] = {}
                for route, group in routes.items():
                    good = [r for r in group if not r.get("error")]
                    entry = {"trials": len(group), "errors": len(group) - len(good)}
                    for metric in ROUTE_METRICS:
                        values = numbers(good, metric)
                        if values:
                            entry[metric] = round(statistics.median(values), 2)
                    summary["by_route"][route] = entry
            summaries.append(summary)
    return summaries


class UiEmulation:
    """What the native picker (bc7c61a main.swift) sends between showing rows and Enter.

    Remote polling starts only if the open reply says remote_pending (:626). The
    first poll follows 50 ms later. The UI adds five more 50 ms polls only when the
    opening frame had no remote rows or waits for the previous session (:762-765),
    and otherwise doubles the delay up to 200 ms (:552-556). A changed poll
    re-queries and restarts at 50 ms. Preparation goes only to the selected,
    visible, non-stale remote row (:915-919); here that is the target when it ranks
    first in the latest results. It is sent once that has lasted the delay (:950).
    Each keystroke sends a query and cancels the timer and any sent preparation
    (:1030). Enter wins a tie with the timer or a keystroke.
    """
    FIRST_POLL = .05

    def __init__(self, helper, target, prepare, delay_s, text="", keystroke_s=.07):
        self.helper, self.target = helper, target
        self.prepare, self.delay_s = prepare, delay_s
        self.keys, self.keystroke_s = list(text or ""), keystroke_s
        self.query = ""
        self.sent = False
        self.sent_row = None
        self.prepare_at = None
        self.first_prepare = None
        self.rank = None
        self.stats = {"polls": 0, "requeries": 0, "keystrokes": 0, "prepares": 0, "cancels": 0}

    def cancel(self):
        self.helper.request("cancel_remote_focus", expected="remote_focus_cancelled", target_id=self.target)
        self.sent = False
        self.stats["cancels"] += 1

    def results(self, reply, now):
        rows = reply.get("rows") or []
        self.rank = next((index for index, row in enumerate(rows) if row.get("id") == self.target), None)
        top = rows[0] if rows else {}
        if self.rank == 0 and not top.get("stale"):
            if self.prepare and not self.sent and self.prepare_at is None:
                self.prepare_at = now + self.delay_s
            self.sent_row = top
            return
        self.prepare_at = None
        # The UI keeps a sent preparation when the new selection is in the same session.
        same = (self.sent_row and top.get("host") == self.sent_row.get("host")
                and top.get("session_id") and top.get("session_id") == self.sent_row.get("session_id"))
        if self.sent and not same:
            self.cancel()

    def run(self, opened, shown, until, hooks=()):
        hooks = sorted(hooks, key=lambda hook: hook[0])
        self.results(opened, shown)
        pending = opened.get("remote_pending") is True
        remote_rows = any(row.get("host") for row in opened.get("rows") or [])
        extra = 5 if pending and (opened.get("previous_session_pending") is True or not remote_rows) else 0
        delay = self.FIRST_POLL
        next_poll = shown + delay if pending else None
        next_key = shown + self.keystroke_s if self.keys else None
        while True:
            due = [t for t in (next_poll, next_key, self.prepare_at) if t is not None]
            sleep_until(min([until] + due + [hook[0] for hook in hooks]))
            now = time.monotonic()
            if hooks and now >= hooks[0][0]:
                hooks.pop(0)[1]()
                continue
            if now >= until:
                return
            if next_key is not None and now >= next_key:
                self.query += self.keys.pop(0)
                self.stats["keystrokes"] += 1
                self.prepare_at = None
                if self.sent:
                    self.cancel()
                self.results(self.helper.request("query", scope="all", query=self.query), time.monotonic())
                next_key = now + self.keystroke_s if self.keys else None
                continue
            if self.prepare_at is not None and now >= self.prepare_at:
                sent = time.monotonic()
                self.helper.request("prepare_remote_focus", expected="remote_focus_prepared", target_id=self.target)
                self.first_prepare = self.first_prepare or (sent, time.monotonic())
                self.sent, self.prepare_at = True, None
                self.stats["prepares"] += 1
                continue
            if next_poll is not None and now >= next_poll:
                change = self.helper.request("remote_update", expected="remote_update")
                self.stats["polls"] += 1
                pending = change.get("pending") is True
                if change.get("changed"):
                    extra, delay = 0, self.FIRST_POLL
                    self.results(self.helper.request("query", scope="all", query=self.query), time.monotonic())
                    self.stats["requeries"] += 1
                elif pending and extra > 0:
                    extra -= 1
                else:
                    extra, delay = 0, min(.2, delay * 2)
                next_poll = time.monotonic() + delay if pending else None


class Instance:
    def __init__(self, arm, index, helper):
        self.arm, self.index, self.helper = arm, index, helper
        self.last_end = None
        self.last_used = None
        self.ids = {}

    def last_active(self):
        stamps = [t for t in (self.last_end, self.last_used) if t is not None]
        return max(stamps) if stamps else None


class LiveRun:
    def __init__(self, args, helpers, rex, driver):
        self.args, self.rex, self.driver = args, rex, driver
        self.instances = {name: [Instance(name, index, helper) for index, helper in enumerate(group)]
                          for name, group in helpers.items()}
        self.arms = list(helpers) + (["rex-show"] if args.reference else [])
        self.results = []
        self.turns = {}
        self.uses = {}
        self.last_trial_end = None
        self.recorders = {}
        self.tunnel = None
        self.tunnel_watch = None
        self.baseline = None
        self.dest_client = None
        self.single_zoom = None
        self.home = None
        self.origins = {}
        self.parked_open = []

    def helper_pids(self):
        return [instance.helper.process.pid for group in self.instances.values() for instance in group]

    def endpoints(self):
        return (self.remote.route, self.args.host)

    def owned_ids(self):
        return ([self.key + "/" + sid for sid in self.remote.owned]
                + [origin["origin_id"] for name, origin in self.origins.items() if name == "local"])

    def source_context(self):
        return {"client_id": self.client_id, "origin_server": self.args.host, "origin_session_id": self.source,
                "origin_window_id": self.source_tab, "origin_block_id": self.source_block}

    def connect(self):
        args = self.args
        client = app_client(self.rex, args.client)
        self.client_id = client["client_id"]
        self.app = RexApp(client["principal"]["pid"])
        self.remote = Remote(self.rex, args.host)
        self.home = Home(self.rex) if "local" in args.origins else None
        self.original = self.app.view()
        self.key = self.app.host_key(args.host)

    def run(self):
        args = self.args
        self.connect()
        token = "imux-latency-" + uuid.uuid4().hex[:12]
        stopped = None
        try:
            self.setup(token)
            cases = list(trial_cases(args.targets, args.compare_remembered_tab, args.dwell_ms,
                                     args.enter_after_open_ms, args.origins, args.loads))
            try:
                for round_no in range(args.rounds):
                    forward = round_no % 2 == 0
                    for case in (cases if forward else list(reversed(cases))):
                        for arm in (self.arms if forward else list(reversed(self.arms))):
                            if arm == "rex-show" and (case["target"] != "session" or case is not self.first_session(cases)):
                                continue
                            row = self.trial(case, arm, round_no)
                            print(json.dumps(row), flush=True)
                            self.results.append(row)
            except StopRun as stop:
                print(json.dumps(stop.row), flush=True)
                self.results.append(stop.row)
                stopped = stop
            for summary in summarize(self.results, self.arms):
                print(json.dumps(summary), flush=True)
            if stopped:
                raise RuntimeError("Run stopped after an activation without a reply: " + str(stopped))
        finally:
            self.teardown()

    def teardown(self):
        errors = []
        if self.tunnel_watch:
            self.tunnel_watch.stop()
        try:
            # No helper child may deliver a select after the view is restored.
            kill_tree(self.helper_pids())
        except RuntimeError as error:
            errors.append(str(error))
        restored = None
        try:
            self.app.restore(self.original, self.owned_ids())
            restored = self.app.view()
        except (RuntimeError, ValueError, subprocess.SubprocessError) as error:
            errors.append("restore: " + str(error))
        for server in (self.remote, self.home):
            if server is not None:
                try:
                    server.cleanup()
                except RuntimeError as error:
                    errors.append(str(error))
        # A late select would show up as a view that moved after the restore.
        try:
            after = self.app.view()
            print(json.dumps({"post_restore_view": {"view": after, "changed": restored is not None and after != restored,
                                                    "original": after == self.original}}), flush=True)
        except (RuntimeError, ValueError, subprocess.SubprocessError) as error:
            errors.append("post-restore view: " + str(error))
        for recorder in self.recorders.values():
            print(json.dumps({"events_recorder": recorder.stop()}), flush=True)
        if errors and sys.exc_info()[0] is None:
            raise RuntimeError("; ".join(errors))
        for error in errors:
            print("teardown: " + error, file=sys.stderr)

    @staticmethod
    def first_session(cases):
        return next(case for case in cases if case["target"] == "session")

    def setup(self, token):
        args, remote, app = self.args, self.remote, self.app
        self.source = remote.new(token + "-from")
        self.source_block, self.source_tab = next(iter(blocks(remote.view(self.source)).items()))
        self.source_id = self.key + "/" + self.source
        self.origins["remote"] = {"context": self.source_context(), "origin_id": self.source_id}
        if self.home:
            sid = self.home.new(token + "-local")
            block, tab = next(iter(blocks(self.home.view(sid)).items()))
            self.origins["local"] = {"context": {"client_id": self.client_id, "session_id": sid,
                                                 "window_id": tab, "block_id": block},
                                     "origin_id": app.local_scripting_id(sid)}
        copies = 2 if args.alternate_sessions else 1
        suffix = lambda index: "" if index == 0 else str(index + 1)
        tag = lambda load: "" if len(args.loads) == 1 else "-" + load.replace(":", "")
        self.families = {}
        for load in args.loads:
            if {"session", "window", "pane", "same"} & set(args.targets):
                self.families[("multi", load)] = [Destination(remote, self.key, token + "-to" + tag(load) + suffix(i), load)
                                                  for i in range(copies)]
            if "single" in args.targets:
                self.families[("solo", load)] = [Solo(remote, self.key, token + "-solo" + tag(load) + suffix(i), load)
                                                 for i in range(copies)]
        header = {"started": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "host": args.host, "route": remote.route,
                  "token": token, "home_client": self.client_id, "warnings": args.warnings, "notes": args.notes,
                  "options": {key: getattr(args, key) for key in (
                      "targets", "origins", "loads", "rounds", "dwell_ms", "prepare_delay_ms", "prepare_focus",
                      "resident", "enter_after_open_ms", "reopen_after_s", "type_query", "keystroke_ms",
                      "idle_s", "idle_scope", "instances", "alternate_sessions", "compare_remembered_tab",
                      "check_first_tab", "events", "marks_wait_ms", "tunnel_bytes", "burst_quiet_bytes",
                      "burst_max_s", "baseline_s", "native_lookup", "fresh_lookup")},
                  "helpers": {name: describe_binary(path) for name, path in args.helper_paths.items()},
                  "destinations": [{"label": dest.label, "session": dest.session, "family": dest.family,
                                    "load": dest.load, "panes_in_session": len(dest.layout),
                                    "panes_per_tab": [len(dest.tab_blocks(window)) for window in dict.fromkeys(dest.layout.values())]}
                                   for group in self.families.values() for dest in group]}
        for name, read in (("app", app.info), ("cli", lambda: self.rex.command("version", "--json")),
                           ("home_server", lambda: server_summary(self.rex.api("server.status"))),
                           ("destination_server", lambda: server_summary(remote.api("server.status"))),
                           ("rtt", lambda: measure_rtt(remote))):
            try:
                header[name] = read()
            except (RuntimeError, OSError, ValueError, subprocess.SubprocessError) as error:
                header[name] = {"error": str(error)}
        if args.events:
            client, rule = remote.mac_client()
            self.dest_client = client
            header.update(destination_client=client, destination_client_rule=rule)
            streams = {"destination": (remote.route, lambda: remote.api("server.status"), lambda: remote.owned),
                       "home": (None, lambda: self.rex.api("server.status"),
                                lambda: self.home.owned if self.home else ())}
            for name in args.events:
                server, call, owned = streams[name]
                recorder = EventRecorder(self.rex, name, server, owned=owned, log_dir=args.log_dir)
                self.recorders[name] = recorder
                header.setdefault("events_verified", {})[name] = recorder.verify(call)
        if args.tunnel_bytes:
            self.tunnel = TunnelBytes(remote.route)
            header["tunnel_pid"] = self.tunnel.pid
        print(json.dumps({"run": header}), flush=True)
        # Abort, with cleanup, before the first GUI action when a stream is not reading.
        failed = [name for name, ok in header.get("events_verified", {}).items() if not ok]
        require(not failed, "Event stream positive control failed: " + ", ".join(failed))
        ready = {}
        solos = [dest for (family, _), group in self.families.items() if family == "solo" for dest in group]
        if solos:
            ready["single_predraw"] = [self.prepare_solo(solo) for solo in solos]
            ready["single_zoom"] = self.single_zoom
        ready["prefill"] = self.stagger_prefill()
        if args.enter_after_open_ms:
            self.warm_instances()
        if self.tunnel:
            self.baseline = measure_baseline(self.tunnel, args.baseline_s)
            ready["tunnel_baseline"] = self.baseline
        print(json.dumps({"setup": ready}), flush=True)
        self.last_trial_end = time.monotonic()

    def baseline_rates(self):
        if not self.baseline:
            return (0.0, 0.0)
        return (max(0.0, self.baseline["bytes_in_per_s"]), max(0.0, self.baseline["bytes_out_per_s"]))

    def single_displayed(self, solo):
        """The single-pane tab the Mac displays, read with Zoom Pane; None if a single pane cannot zoom.

        The first call finds out whether a single pane takes Zoom Pane on this build.
        """
        if self.single_zoom is False:
            return None
        self.app.perform(solo.scripting_id, "pane.zoom")
        block = try_zoomed_block(self.remote, solo.session, 2 if self.single_zoom is None else 3)
        if self.single_zoom is None:
            self.single_zoom = block is not None
        else:
            require(block, "No single-pane tab received Zoom Pane from the Mac")
        return block

    def prepare_solo(self, solo):
        # Display tabs A and B once, so drawn-before trials have two drawn tabs.
        app, remote = self.app, self.remote
        first, second = solo.order
        remote.reset_focus(solo.session, [first])
        before = app.view()
        require(before == self.original, "Rex selection or foreground app changed outside the run")
        seen = []
        try:
            app.show_origin(before, solo.scripting_id)
            seen.append(self.single_displayed(solo))
            for _ in range(len(set(solo.layout.values()))):
                if (set(solo.order) <= set(seen)) if self.single_zoom else len(seen) >= 2:
                    break
                app.perform(solo.scripting_id, "client.tab.next")
                seen.append(self.single_displayed(solo))
        finally:
            require(app.restore(before, self.owned_ids()), "Rex selection changed externally, preserving it")
        if self.single_zoom:
            require(set(solo.order) <= set(seen), "Setup could not display both single-pane tabs")
            solo.drawn, solo.last = set(seen), seen[-1]
        else:
            solo.drawn, solo.last = set(solo.order), second
        return {"session": solo.session, "load": solo.load, "expected": solo.order, "displayed": seen,
                "verified": bool(self.single_zoom)}

    def targets_for(self, kind, dest):
        if kind == "session":
            return [(None, None)]
        if kind == "single":
            return [(dest.tabs[block], block) for block in dest.order]
        if kind == "pane":
            return [(dest.tabs[dest.other], dest.pane)]
        return [(dest.tabs[dest.other], None)]

    def stagger_prefill(self):
        """Open each helper once and let its client-id prefill finish before the next opens.

        Two helpers that prefill at once replace each other's staged request in the
        Mac app's lookup action, and the loser fails ("The remote picker request
        changed"). Helpers from M-804 on wait with `wait`; an older one's row lookup is
        cancelled, then it gets a pause.
        """
        kind = next((k for k in ("window", "pane", "single", "same") if k in self.args.targets), None)
        if kind is None:
            return []
        family = "solo" if kind == "single" else "multi"
        dest = next(group[0] for (name, _), group in self.families.items() if name == family)
        window, block = self.targets_for("window" if kind == "same" else kind, dest)[0]
        context = self.origins["remote"]["context"]
        report = []
        for group in self.instances.values():
            for instance in group:
                target = picker_target(instance.helper, context, dest.label, dest.session, window, block,
                                       ROW_KIND[kind], exact_block=kind == "single")
                reply = instance.helper.request("prepare_remote_focus", expected="remote_focus_prepared",
                                                target_id=target, wait=True)
                # A native helper (M-796) cannot wait: its grant was answered with the reply.
                reply = dict(reply, **{key: value for key, value in (reply.get("native_lookup_replies") or [{}])[0].items()
                                       if key in ("client_state", "lookup_ms")})
                if "client_state" not in reply:
                    # An old helper has no prefill: this request started a row lookup in it,
                    # which could replace the next helper's staged request. Stop it at once.
                    instance.helper.request("cancel_remote_focus", expected="remote_focus_cancelled",
                                            target_id=target)
                    time.sleep(OLD_HELPER_PREFILL_PAUSE_S)
                instance.last_used = time.monotonic()
                report.append({"helper": instance.arm, "instance": instance.index + 1,
                               "client_state": reply.get("client_state"), "lookup_ms": reply.get("lookup_ms")})
        return report

    def warm_instances(self):
        # Learn each exact row ID once, so open-then-Enter trials can use cached rows.
        context = self.origins["remote"]["context"]
        for group in self.instances.values():
            for instance in group:
                for (family, _), dests in self.families.items():
                    for kind in self.args.targets:
                        if (family == "solo") != (kind == "single"):
                            continue
                        for dest in dests:
                            for window, block in self.targets_for(kind, dest):
                                instance.ids[(dest.session, kind, window, block)] = picker_target(
                                    instance.helper, context, dest.label, dest.session, window, block,
                                    ROW_KIND[kind], exact_block=kind == "single")
                instance.last_used = time.monotonic()

    def pick_instance(self, arm):
        use = self.uses.get(arm, 0)
        self.uses[arm] = use + 1
        group = self.instances[arm]
        return group[use % len(group)]

    def wait_idle(self, instance):
        if not self.args.idle_s:
            return
        reference = instance.last_active() if instance and self.args.idle_scope == "helper" else self.last_trial_end
        if reference is not None:
            sleep_until(reference + self.args.idle_s)

    def positive_control(self):
        # One read-only call per stream; its client_joined proves the stream reads during this trial.
        if not self.recorders:
            return None
        stamp = time.monotonic()
        if "destination" in self.recorders:
            self.remote.api("server.status")
        if "home" in self.recorders:
            self.rex.api("server.status")
        return stamp

    def settle(self, dest, quiet=.3, cap=3.0):
        # A resize or stream reopen caused by priming must not land after Enter.
        recorder = self.recorders.get("destination")
        if recorder is None:
            return None
        deadline = time.monotonic() + cap
        while True:
            last, now = recorder.last_session_event(dest.session), time.monotonic()
            if last is None or now - last >= quiet:
                return {"last": last, "settled": True}
            if now >= deadline:
                return {"last": last, "settled": False}
            time.sleep(.05)

    def before_open(self, row, instance):
        now = time.monotonic()
        if instance:
            active = instance.last_active()
            row["helper_idle_s"] = round(now - active, 2) if active else None
            self.parked_open = own_parked(process_table([instance.helper.process.pid]),
                                          instance.helper.process.pid, self.endpoints())
            row["parked_before_open"] = len(self.parked_open)
        row["since_last_trial_s"] = round(now - self.last_trial_end, 2) if self.last_trial_end else None
        if self.tunnel:
            self.tunnel_watch = TunnelWatch(self.tunnel, self.baseline_rates()[0], self.args.burst_quiet_bytes,
                                            self.args.burst_max_s).start()

    def mark_enter(self, timing, start):
        timing["route_idle_s"] = round(start - self.remote.last_used, 2) if self.remote.last_used else None
        if self.tunnel_watch:
            self.tunnel_watch.enter = start

    def prime_tab(self, dest, block):
        app, remote = self.app, self.remote
        if dest.layout[mac_focused_block(app, remote, dest.session, dest.scripting_id)] != dest.tabs[block]:
            action = "client.tab.next" if block == dest.other else "client.tab.previous"
            app.perform(dest.scripting_id, action)
            require(dest.layout[mac_focused_block(app, remote, dest.session, dest.scripting_id)] == dest.tabs[block],
                    "Could not prime the Mac on the expected tab")

    def trial(self, case, arm, round_no):
        args, app, remote = self.args, self.app, self.remote
        kind, load = case["target"], case["load"]
        family = "solo" if kind == "single" else "multi"
        dests = self.families[(family, load)]
        instance = None if arm == "rex-show" else self.pick_instance(arm)
        # Each helper process alternates destinations on its own consecutive Enters.
        lane = (arm, instance.index if instance else 0, family, load)
        turn = self.turns.get(lane, 0)
        self.turns[lane] = turn + 1
        dest = dests[turn % len(dests)]
        row = {"round": round_no + 1, "helper": arm, "target": kind, "load": load}
        if case.get("origin"):
            row["origin"] = case["origin"]
        if len(dests) > 1:
            row["destination"] = turn % len(dests) + 1
        if instance and len(self.instances[arm]) > 1:
            row["instance"] = instance.index + 1
        fresh = None
        if kind == "single":
            if case["target_drawn_before"]:
                block = dest.next_drawn()
                require(block in dest.drawn and block != dest.last, "No drawn single-pane tab other than the last one")
            else:
                block = fresh = dest.add_fresh()
            window = dest.tabs[block]
            row.update(prior_tab="inactive", target_drawn_before=case["target_drawn_before"])
        elif kind == "session":
            window = block = None
        else:
            window, block = dest.tabs[dest.other], (dest.pane if kind == "pane" else None)
            if kind == "same":
                row["prior_tab"] = "same-session"
        for key in ("prior_tab", "dwell_ms", "enter_after_open_ms"):
            if key in case:
                row[key] = case[key]
        if arm == "rex-show":
            row.pop("dwell_ms", None)
            row.pop("enter_after_open_ms", None)
        row.update(panes_in_tab=len(dest.tab_blocks(window)) if window else None, panes_in_session=len(dest.layout))
        origin = self.origins[case.get("origin") or "remote"]
        context, origin_id = origin["context"], origin["origin_id"]
        before = app.view()
        require(before == self.original, "Rex selection or foreground app changed outside the trial")
        restored = False
        try:
            # Priming comes first: the Mac's state stays put during the idle wait.
            if fresh and instance and "enter_after_open_ms" in case:
                instance.ids[(dest.session, kind, window, block)] = picker_target(
                    instance.helper, context, dest.label, dest.session, window, block, ROW_KIND[kind], exact_block=True)
                instance.last_used = time.monotonic()
            remembered = None
            if kind in ("window", "pane"):
                remembered = dest.other if case.get("prior_tab") == "remembered" else dest.first
                remote.reset_focus(dest.session, [dest.first, dest.other] if remembered == dest.other else [dest.other, dest.first])
            elif kind == "same":
                remote.reset_focus(dest.session, [dest.other, dest.first])
            if kind in ("window", "pane"):
                # Always request Second. Change only which tab the Mac last used.
                app.show_origin(before, dest.scripting_id)
                self.prime_tab(dest, remembered)
                primed = app.view()
                require(primed["id"] == dest.scripting_id and primed["front"] in (int(app.pid), before["front"]),
                        "Rex selection or foreground app changed while priming the remembered tab")
                app.show_origin(primed, origin_id)
            elif kind == "same":
                # The destination stays on screen; only its tab changes.
                app.show_origin(before, dest.scripting_id)
                self.prime_tab(dest, dest.first)
                primed = app.view()
                require(primed["id"] == dest.scripting_id and primed["front"] in (int(app.pid), before["front"]),
                        "Rex selection or foreground app changed while priming the first tab")
                context = {"client_id": self.client_id, "origin_server": args.host, "origin_session_id": dest.session,
                           "origin_window_id": dest.tabs[dest.first], "origin_block_id": dest.first}
                origin_id = dest.scripting_id
            else:
                app.show_origin(before, origin_id)
            control = self.positive_control()
            self.wait_idle(instance)
            settled = self.settle(dest)
            self.switch(row, case, kind, arm, instance, dest, window, block, context, origin_id, control, settled)
            return row
        finally:
            if self.tunnel_watch:
                self.tunnel_watch.stop()
                self.tunnel_watch = None
            try:
                restored = app.restore(before, self.owned_ids())
            finally:
                self.last_trial_end = time.monotonic()
                if instance:
                    instance.last_end = self.last_trial_end
            if restored and fresh:
                try:
                    dest.close(fresh)
                except RuntimeError as error:
                    print("Could not close a never-drawn tab: " + str(error), file=sys.stderr)
            require(restored, "Rex selection changed externally, preserving it")

    def switch(self, row, case, kind, arm, instance, dest, window, block, context, origin_id, control, settled):
        args, app, remote = self.args, self.app, self.remote
        timing = {}
        probe_first_tab = args.check_first_tab and kind == "window"
        error = reply = None
        no_reply = False
        with ExitStack() as stack:
            observers = []

            def start_observer():
                if kind != "same" and not observers:
                    observers.append(stack.enter_context(app.observer(origin_id, dest.scripting_id, probe_first_tab)))

            if arm == "rex-show":
                self.before_open(row, None)
                start_observer()
                start, finished = app.timed_show(origin_id, dest.scripting_id)
                self.mark_enter(timing, start)
            else:
                start, finished, reply, error, no_reply = self.helper_switch(
                    row, case, kind, arm, instance, dest, window, block, context, timing, start_observer)
            if self.tunnel_watch:
                self.tunnel_watch.not_before = finished
            if error:
                # A select the server already forwarded can still reach the Mac until its
                # perform timeout. Watch for it, so it cannot land in the next trial.
                until = finished + PERFORM_WINDOW_S
                stamp = observed_arrival(observers[0], True, until) if observers else None
                if stamp is None:
                    sleep_until(until)
            else:
                stamp = observed_arrival(observers[0], False) if observers else None
        if stamp is not None:
            require(stamp >= start, "The Mac switched sessions before activation")
        row.update(timing)
        row.update(enter_mono=round(start, 4), app_selected_ms=ms(start, stamp) if stamp is not None else None,
                   ack_ms=ms(start, finished))
        if settled:
            row.update(settled=settled["settled"],
                       last_target_event_before_start_ms=ms(settled["last"], start) if settled["last"] else None)
        if reply is not None:
            row.update(reply_fields(reply))
            # B10: an Enter-time lookup. A helper that ignores `queue: false` (before M-796)
            # started a background lookup at the fresh request, and its Enter joined it:
            # that lookup is counted from the fresh request, not from Enter.
            phases = reply.get("timing_ms")
            if row.get("fresh_lookup") == "enter" and isinstance(phases, dict):
                lookup = (phases.get("wait") or 0) + (phases.get("lookup") or 0)
                joined = reply.get("client_source") == "joined"
                if joined:
                    lookup += row.get("fresh_to_enter_ms") or 0
                row.update(enter_lookup_ms=round(lookup, 2), enter_lookup_from="fresh_request" if joined else "enter")
            if timing.get("prepare_sent") and not isinstance(reply.get("prepared_client_used"), bool):
                # Recorded rather than fatal, so one helper change cannot end a live window.
                row["warning"] = "Activation did not report whether it used the prepared client"
        if arm != "rex-show":
            row["enter_route"], row["enter_route_source"] = enter_route(reply, timing, timing.get("native_reveal"))
        if error:
            row["error"] = error
        if self.recorders:
            self.await_marks(row, start, finished, kind, dest, window, block, control)
        self.finish_tunnel(row, start)
        if instance:
            row["parked_after_reply"] = len(own_parked(process_table([instance.helper.process.pid]),
                                                       instance.helper.process.pid, self.endpoints()))
        # B7: a reply with focus_pending came before the destination focused the tab or pane.
        # Poll for it, after the marks and the tunnel bytes, so the Zoom Pane probe and the
        # checks below never race the focus phase. A focus that never lands is this trial's
        # error, not the run's.
        if not error and reply is not None and reply.get("focus_pending") is True and kind != "session":
            focus_block = block if kind in ("pane", "single") else None
            began = time.monotonic()
            done, reads = await_focus(remote, dest.session, window, focus_block, began + FOCUS_WAIT_S)
            # A match on the first read is no landing time: the reads begin after the marks
            # and the tunnel bytes, and the destination may have shown the target before
            # Enter. focus_done_ms is kept only when the reads saw the focus land.
            first = done is not None and reads == 1
            row.update(focus_wait_started_ms=ms(start, began), focus_first_read_matched=first,
                       focus_done_ms=ms(start, done) if done is not None and not first else None)
            if first:
                row["focus_done_by_ms"] = ms(start, done)
                # Its focus phase may still be running. It ends in the same state, but it
                # must not reach the probes below or the next trial's priming.
                sleep_until(finished + FOCUS_WAIT_S)
            elif done is None:
                row["trial_error"] = "The destination did not focus the selected %s within %d ms" % (
                    "pane" if focus_block else "tab", round(FOCUS_WAIT_S * 1000))
                # It can still land until the helper's commit deadline. Keep watching, so it
                # cannot change the destination under the next trial.
                late, _ = await_focus(remote, dest.session, window, focus_block, finished + FOCUS_PHASE_S)
                row["focus_late_ms"] = ms(start, late) if late is not None else None
        # Arrival bookkeeping runs whether or not the helper reported an error.
        if kind == "single" and stamp is not None:
            shown = block
            if self.single_zoom and app.view()["id"] == dest.scripting_id:
                shown = mac_focused_block(app, remote, dest.session, dest.scripting_id)
                row["displayed_block_matched"] = shown == block
            dest.last = shown
            dest.drawn.add(shown)
        if no_reply:
            raise StopRun(row, error)
        if error:
            return
        # An outside change, so it still stops the run.
        require(app.view()["id"] == dest.scripting_id, "Mac selected another session")
        if row.get("trial_error"):
            return
        if probe_first_tab:
            first_displayed = read_zoomed_block(remote, dest.session)
            require(dest.layout.get(first_displayed) == window,
                    "Mac displayed the remembered tab before the selected tab")
            row["first_tab_matched"] = True
        state = remote.view(dest.session)
        if kind != "session":
            require(state["active_window_id"] == window, "Remote selected another tab")
        if kind in ("pane", "single"):
            chosen = next(w for w in state["windows"] if w["window_id"] == window)
            require(chosen["focused_block_id"] == block, "Remote selected another pane")
        if kind in ("window", "pane", "same"):
            displayed = mac_focused_block(app, remote, dest.session, dest.scripting_id)
            require(dest.layout.get(displayed) == window, "Mac still displays the previously active tab")
            if kind == "pane":
                require(displayed == block, "Mac focused another pane in the selected tab")
        if kind == "single":
            if self.single_zoom:
                row["displayed_check"] = "zoom"
                require(row.get("displayed_block_matched"), "Mac displays another single-pane tab")
            else:
                owned = (row.get("marks") or {}).get("t2_owner_matched") is True
                row["displayed_check"] = "size_changed" if row.get("t2_block") == block and owned else False

    def helper_switch(self, row, case, kind, arm, instance, dest, window, block, context, timing, start_observer):
        args = self.args
        helper = instance.helper
        root = helper.process.pid
        prepare = arm in args.prepare_focus and kind != "session"
        delay = args.prepare_delay_ms / 1000
        planned = None
        reopen = None
        if "dwell_ms" in case:
            start_observer()
            self.before_open(row, instance)
            opened = time.monotonic()
            target = picker_target(helper, context, dest.label, dest.session, window, block, ROW_KIND[kind],
                                   exact_block=kind == "single")
            row_ready = time.monotonic()
            dwell = case["dwell_ms"]
            if prepare:
                timing["prepare_sent"] = sends_prepare(args.prepare_delay_ms, dwell)
                if timing["prepare_sent"]:
                    sleep_until(row_ready + delay)
                    sent = time.monotonic()
                    helper.request("prepare_remote_focus", expected="remote_focus_prepared", target_id=target)
                    timing.update(prepare_sent_ms=ms(row_ready, sent), prepare_ack_ms=ms(sent, time.monotonic()))
            sleep_until(row_ready + dwell / 1000)
            timing.update(open_to_row_ms=ms(opened, row_ready), row_to_request_ms=ms(row_ready, time.monotonic()))
        else:
            target = instance.ids[(dest.session, kind, window, block)]
            enter_s = case["enter_after_open_ms"] / 1000
            if args.reopen_after_s:
                before_first = own_parked(process_table([root]), root, self.endpoints())
                first = time.monotonic()
                picker_target(helper, context, dest.label, dest.session, window, block, ROW_KIND[kind],
                              exact_block=kind == "single")
                timing["first_open_to_row_ms"] = ms(first, time.monotonic())
                after_first = own_parked(process_table([root]), root, self.endpoints())
                sleep_until(first + args.reopen_after_s - .3)
                self.before_open(row, instance)
                sleep_until(first + args.reopen_after_s)
                reopen = {"before_first": before_first, "after_first": after_first,
                          "created": sorted(set(after_first) - set(before_first)),
                          "at_reopen": own_parked(process_table([root]), root, self.endpoints())}
                timing.update(parked_created_by_first_open=reopen["created"], parked_pids_at_reopen=reopen["at_reopen"])
            else:
                self.before_open(row, instance)
            late = enter_s > 3
            if not late:
                start_observer()
            opened = time.monotonic()
            result = helper.request("open", context=context)
            shown = time.monotonic()
            ui = UiEmulation(helper, target, prepare, delay, args.type_query, args.keystroke_ms / 1000)
            planned = opened + enter_s
            ui.run(result, shown, planned, [(planned - 2, start_observer)] if late else [])
            timing.update(open_reply_ms=ms(opened, shown),
                          row_in_open_reply=any(r.get("id") == target for r in result.get("rows") or []),
                          ui=ui.stats, target_rank=ui.rank, ui_enter=ui.rank == 0)
            if ui.keys:
                timing["keystrokes_left"] = len(ui.keys)
                row["warning"] = "Enter came before every typed keystroke"
            if prepare:
                timing.update(prepare_sent=ui.stats["prepares"] > 0, prepare_live_at_enter=ui.sent)
                if ui.first_prepare:
                    timing.update(prepare_sent_ms=ms(opened, ui.first_prepare[0]),
                                  prepare_ack_ms=ms(*ui.first_prepare))
        fresh_sent = None
        if args.fresh_lookup and kind != "session":
            fresh, fresh_sent = self.fresh_lookup(helper, target)
            timing.update(fresh)
        driver = self.driver if arm in args.resident and kind == "session" else None
        roots = self.helper_pids()
        # When the read of the kept connections began, so the field says how old it is at Enter.
        sampled = time.monotonic()
        at_enter = process_table(roots)
        start = time.monotonic()
        watch = ProcessWatch(roots).start()
        self.mark_enter(timing, start)
        timing["parked_sampled_ms_before_enter"] = ms(sampled, start)
        if fresh_sent is not None:
            timing["fresh_to_enter_ms"] = ms(fresh_sent, start)
        if planned is not None:
            timing["enter_late_ms"] = ms(planned, start)
        reply = error = None
        no_reply = False
        try:
            reply = activate(helper, target, driver)
            if reply.get("type") == "error":
                # A classified failure (M-804): `none`, or `unknown` when the Mac may have switched.
                error = "Helper activate failed: " + str(reply.get("message"))
                timing["outcome"] = reply["outcome"]
                reply = None
        except RuntimeError as failure:
            error = str(failure)
            # An error reply leaves the helper usable; a timeout or lost pipe does not.
            no_reply = driver is not None or not error.startswith("Helper activate failed")
        except BaseException:
            # Interrupted while the activation was in flight: nothing it started may land later.
            watch.stop()
            self.silence_helper(helper, root)
            raise
        finished = time.monotonic()
        samples = watch.stop()
        evidence = route_evidence(at_enter, samples, root, self.endpoints(), start)
        timing.update(evidence, native_reveal=driver is not None)
        # A kept connection this trial's own open created, rather than one left by an earlier trial.
        timing["parked_new_since_open"] = len(set(evidence["parked_pids_at_enter"]) - set(self.parked_open))
        if reopen is not None:
            # A kept process alive from the first open through the reopen to Enter. Before M-798
            # the first open's layout read created it; from M-798 the Enter connection outlives the
            # trial (30 min after each open), so from a helper's second trial on it is carried over.
            throughout = (set(reopen["after_first"]) & set(reopen["at_reopen"])
                          & set(evidence["parked_pids_at_enter"]))
            created = set(reopen["created"])
            timing["parked_same_process"] = len(throughout) == 1 or (len(created) == 1 and created <= throughout)
            timing["parked_carried_from_earlier_trial"] = bool(throughout & set(reopen["before_first"]))
        if no_reply:
            # The helper is stuck in this activation: stop it and every process it started.
            timing["killed_after_error"] = self.silence_helper(helper, root, wait=False)
        elif error:
            # Nothing this helper started may still deliver a select.
            timing["killed_after_error"] = kill_tree([root])
        return start, finished, reply, error, no_reply

    def fresh_lookup(self, helper, target):
        """B10: forget the host's client id right before Enter, so the trial measures
        a lookup rather than a cache hit (`prepare_remote_focus` with `fresh`).
        Returns the row fields and when the request was sent.

        background: the lookup runs before Enter. Helpers from M-804 on wait for it
        and report `lookup_ms`; a native helper (M-796) cannot wait, so its grant is
        answered through the driver, whose `native_lookup_done` reply reports it.
        enter: `queue: false` leaves the lookup to Enter, which reports it in
        `timing_ms`: in two steps for a native helper, inline (with the picker and
        CLI processes) for any other helper from M-796 on. An older helper ignores
        `queue` and starts a background lookup that its Enter joins (`client_source`
        `joined`); `enter_lookup_ms` then counts from this request, so it measures
        that whole background lookup. A grant a native helper sends anyway is held
        for the Enter.
        """
        mode = self.args.fresh_lookup
        native = isinstance(helper, NativeLookups)
        helper.hold = native and mode == "enter"
        fields = {"fresh": True, "wait": mode == "background"}
        if mode == "enter":
            fields["queue"] = False
        sent = time.monotonic()
        try:
            reply = helper.request("prepare_remote_focus", expected="remote_focus_prepared", target_id=target,
                                   **fields)
        finally:
            if native:
                helper.hold = False
        result = {"fresh_lookup": mode, "fresh_ack_ms": ms(sent, time.monotonic()), "fresh_queued": reply.get("queued")}
        if mode == "background":
            source = (reply.get("native_lookup_replies") or [reply])[0]
            result.update(background_lookup_ms=source.get("lookup_ms"),
                          background_client_state=source.get("client_state"))
        return result, sent

    @staticmethod
    def silence_helper(helper, root, wait=True):
        """Kill a helper and its descendants, then (with `wait`) let a select the
        server already queued for the app time out before anything else runs.

        The CLI children run in their own process groups (rust/src/dirs.rs:133), so
        killing the helper's group misses them; kill_tree walks the process tree.
        The helper is stopped first, so it starts nothing new, and killed last, so
        its children are still in its tree while they are found.
        """
        if helper.process.poll() is None:
            os.kill(root, signal.SIGSTOP)
        killed = kill_tree([root])
        if helper.process.poll() is None:
            helper.process.kill()
            helper.process.wait(timeout=5)
        if wait:
            time.sleep(PERFORM_WINDOW_S)
        return killed

    def await_marks(self, row, start, finished, kind, dest, window, block, control):
        dest_recorder, home = self.recorders.get("destination"), self.recorders.get("home")
        if kind == "session":
            targets = list(dest.layout)
        elif kind == "pane":
            targets = [block]
        else:
            targets = dest.tab_blocks(window)
        session_blocks = list(dest.layout)
        deadline = max(start + self.args.marks_wait_ms / 1000, finished + .3)
        while dest_recorder and time.monotonic() < deadline:
            # Only the events since Enter decide when to stop waiting; the final pass reads all.
            marks = trial_marks(dest_recorder.events(since=start), start, float("inf"), self.dest_client,
                                targets, session_blocks)
            if marks["t2_ms"] is not None and marks["t3_ms"] is not None:
                sleep_until(min(deadline, time.monotonic() + .25))
                break
            time.sleep(.05)
        # Zoom Pane probes resize panes, so later size_changed events are not marks.
        end = time.monotonic()
        health = {name: {"alive": recorder.alive(),
                         "control_joined": recorder.joined(control, end) if control is not None else 0}
                  for name, recorder in self.recorders.items()}
        valid = all(item["alive"] and item["control_joined"] for item in health.values())
        row.update(events_health=health, marks_valid=valid)
        if dest_recorder:
            marks = trial_marks(dest_recorder.events(), start, end, self.dest_client, targets, session_blocks)
            for key in ("t1_ms", "t2_ms", "t3_ms", "t2_block"):
                value = marks.pop(key)
                # A dead reader or a missing control makes an absent mark meaningless.
                row[key] = value if valid else ("invalid" if key != "t2_block" else None)
            row["marks"] = marks
        if home:
            marks = trial_marks(home.events(), start, end, self.client_id)
            row["home_client_changed_ms"] = marks["client_changed_ms"] if valid else "invalid"
            row["home_first_ms"] = marks["first_ms"]
        row["marks_window_ms"] = ms(start, end)

    def finish_tunnel(self, row, start):
        watch = self.tunnel_watch
        if watch is None:
            return
        watch.wait(self.args.burst_max_s + 5)
        watch.stop()
        samples = watch.samples
        if samples:
            row.update(tunnel_bytes_in=samples[-1][1] - samples[0][1], tunnel_bytes_out=samples[-1][2] - samples[0][2])
        row.update(burst_stats(samples, start, self.baseline_rates()))
        row.update(burst_complete=not watch.capped, tunnel_samples=len(samples))


def observed_arrival(observer, failed, until=None):
    timeout = max(.5, until - time.monotonic()) if failed and until else (6 if failed else 21)
    try:
        stamp, error = observer.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        if failed:
            return None
        raise RuntimeError("Observer did not finish")
    if observer.returncode == 0:
        return float(stamp)
    if failed and "Timed out observing" in (error or ""):
        return None
    raise RuntimeError(error or "Observer failed")


def measure_rtt(remote, calls=20, repeats=3):
    """Round trip through the route: N server.status calls on one `rex do` connection,
    minus the same script with no calls, divided by N."""
    def run(count):
        started = time.monotonic()
        remote.command("do", "-e", "for i=1,%d do local s,e=rex.call('server.status',{}); "
                                   "assert(s,tostring(e)) end return true" % count)
        return time.monotonic() - started
    empty = statistics.median(run(0) for _ in range(repeats))
    full = statistics.median(run(calls) for _ in range(repeats))
    return {"rtt_ms": round((full - empty) * 1000 / calls, 2), "calls": calls, "repeats": repeats,
            "empty_script_ms": round(empty * 1000, 2)}


def server_summary(status):
    return {key: status.get(key) for key in ("api_revision", "instance_id", "host_id", "started_at", "pid")}


def describe_binary(path):
    try:
        stat = Path(path).stat()
        return {"path": str(path), "size": stat.st_size,
                "modified": time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(stat.st_mtime))}
    except OSError as error:
        return {"path": str(path), "error": str(error)}


@contextmanager
def isolated_helper(rex, binary, log=None):
    with tempfile.TemporaryDirectory(prefix="imux-picker-helper-") as temp:
        directory = Path(temp)
        env = rex.environment.copy()
        for key in ("XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_DATA_HOME"):
            path = directory / key
            path.mkdir()
            env[key] = str(path)
        helper = Helper(binary, env, log or directory / "helper.log")
        try:
            yield helper
        finally:
            try:
                # Helper.stop() signals only the helper's own process group.
                kill_tree([helper.process.pid])
            finally:
                helper.stop()


def measure_cold_rows(helper, context, host, physical, session, early_poll, driver=None):
    sid, label = session["session_id"], session["label"]
    target = f"remote:{physical}:{sid}"
    start = time.monotonic()
    result = helper.request("open", context=context, **({"native_catalog": True} if driver else {}))
    local_ms = (time.monotonic() - start) * 1000
    require(any(r["kind"] == "session" and not r.get("host") for r in result["rows"]),
            "First response is missing local session rows")
    delay = .05
    brief_polls = 6 if early_poll else 1
    next_poll = time.monotonic() + delay
    token = None
    offered = submitted_target = changed = False

    def start_catalog(message):
        nonlocal token, offered
        if driver and (offer := message.get("native_catalog")):
            require(not offered and offer["token"] > 0, "Unexpected duplicate or invalid catalog grant")
            send_native(driver, offer)
            token, offered = offer["token"], True

    start_catalog(result)
    while True:
        if any(r["id"] == target and r.get("host") == host and r.get("host_id") == physical
               and r.get("session_id") == sid and r["kind"] == "session" and not r.get("stale")
               and not r.get("context_only") for r in result["rows"]):
            sample = {"local_first_ms": round(local_ms, 2),
                      "remote_row_ms": round((time.monotonic() - start) * 1000, 2)}
            if driver:
                if token is not None:
                    read_native(driver)  # Drain the losing hint after recording the row time.
                sample.update(catalog_offered=offered, catalog_submitted_target=submitted_target,
                              catalog_changed=changed)
            return sample
        require(time.monotonic() - start < 20, "Timed out waiting for the verified remote session")
        remaining = max(0, next_poll - time.monotonic())
        pipes = [driver.stdout] if token is not None else []
        if select.select(pipes, [], [], remaining)[0]:
            hosts = read_native(driver)["hosts"]
            fields = {"token": token, "catalog": hosts}
            # Match the helper's input limit, including the Python sender's envelope.
            line = json.dumps(dict(fields, type="native_catalog", id=helper.serial + 1), ensure_ascii=False)
            if len(line.encode()) + 1 > 64 * 1024:
                fields["catalog"] = []
            submitted_target = any(h["label"] == host and h["host_id"] == physical
                                   and any(s["session_id"] == sid for s in h["sessions"]) for h in fields["catalog"])
            changed = helper.request("native_catalog", expected="native_catalog", **fields)["changed"]
            token = None
            if changed:
                result = helper.request("query", scope="session", query=label)
                start_catalog(result)
            continue
        change = helper.request("remote_update", expected="remote_update")
        start_catalog(change)
        if change["changed"]:
            result = helper.request("query", scope="session", query=label)
            start_catalog(result)
            brief_polls, delay = 1, .05
        elif brief_polls > 1:
            brief_polls -= 1
        else:
            delay = min(.2, delay * 2)
        next_poll = time.monotonic() + delay


def cold_rows(args, paths, rex, driver):
    client = app_client(rex, args.client)
    app = RexApp(client["principal"]["pid"])
    current = app.script("const s=r.currentSession.properties();"
                         "return JSON.stringify({id:s.id,remote:s.remote,host:s.hostName});")
    sid = current["id"].rsplit("/", 1)[-1]
    context = {"client_id": client["client_id"]}
    if current["remote"]:
        context.update(origin_server=current["host"], origin_session_id=sid)
    else:
        context["session_id"] = sid
    remote = Remote(rex, args.host)
    sessions = remote.api("session.list")["sessions"]
    require(sessions, "Choose a connected host with an existing session")
    arms = list(paths)
    records = {name: [] for name in arms}
    for round_no in range(args.rounds):
        offset = round_no % len(arms)
        for name in arms[offset:] + arms[:offset]:
            with isolated_helper(rex, paths[name]) as helper:
                sample = measure_cold_rows(helper, context, args.host, remote.physical,
                                           sessions[0], name in args.early_poll,
                                           driver if name in args.resident_catalog else None)
                records[name].append(sample)
                print(json.dumps({"helper": name, "round": round_no + 1, **sample}), flush=True)
    for name, samples in records.items():
        summary = {"helper": name, "trials": len(samples), "early_poll": name in args.early_poll,
                   **{k: statistics.median(s[k] for s in samples) for k in ("local_first_ms", "remote_row_ms")}}
        if name in args.resident_catalog:
            summary.update({k + "_trials": sum(s[k] for s in samples)
                            for k in ("catalog_offered", "catalog_submitted_target", "catalog_changed")})
        print(json.dumps(summary))


LIVE_ONLY = ("enter_after_open_ms", "reopen_after_s", "type_query", "idle_s", "alternate_sessions", "pane_lines",
             "streaming_pane", "origins", "events", "tunnel_bytes", "log_dir")


def run_warnings(args):
    """Option combinations that run but measure something other than they suggest."""
    warnings, notes = [], []
    if args.enter_after_open_ms and args.idle_s < IDLE_FOR_COLD_ENTER_S:
        warnings.append("--enter-after-open-ms with --idle-s below %d: on a helper before M-798, Enter can find the "
                        "connection parked by the previous trial (it idled out after %d s). From M-798 the Enter "
                        "connection stays 30 min after each open whatever --idle-s is; read enter_route"
                        % (IDLE_FOR_COLD_ENTER_S, PARKED_IDLE_S))
    if args.prepare_focus and not args.enter_after_open_ms and args.prepare_delay_ms > 0:
        if all(dwell <= args.prepare_delay_ms for dwell in args.dwell_ms):
            warnings.append("every --dwell-ms is at or below --prepare-delay-ms %d, so --prepare-focus sends no "
                            "preparation" % args.prepare_delay_ms)
        notes.append("preparation is sent %d ms after the row is found, like the UI; a like-for-like re-take of "
                     "M-759 (prepare at the row, then dwell) needs --prepare-delay-ms 0" % args.prepare_delay_ms)
    return warnings, notes


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--run-live", action="store_true", help="switch the Mac app through disposable sessions")
    mode.add_argument("--cold-rows", action="store_true", help="read first local and remote rows from fresh helpers without switching sessions")
    parser.add_argument("--host", required=True, help="connected SSH host label")
    parser.add_argument("--client", help="exact local Mac app client ID")
    parser.add_argument("--helper", action="append", required=True, metavar="NAME=PATH", help="bundled imux helper")
    parser.add_argument("--resident", action="append", default=[], metavar="NAME",
                        help="use this checkout's resident Swift reveal for the named helper; repeat to compare supported builds")
    parser.add_argument("--prepare-focus", action="append", default=[], metavar="NAME",
                        help="send the selected tab or pane to this helper for preparation before activation "
                             "(a host-level hint for helpers from M-804 on, which fill client ids at open)")
    parser.add_argument("--prepare-delay-ms", type=int, default=80,
                        help="send preparation once the row has been highlighted this long, like the native UI (default 80; "
                             "0 sends it as soon as the row is found, as M-759 measured). Enter before the delay sends none")
    parser.add_argument("--native-lookup", action="append", default=[], metavar="NAME",
                        help="drive this helper as the resident picker does (M-796): advertise native_lookup and run "
                             "its client lookups in this checkout's Swift driver")
    parser.add_argument("--fresh-lookup", choices=("background", "enter"),
                        help="forget the host's client id before each tab or pane Enter, so the trial measures a "
                             "lookup: before Enter (background) or in it (enter)")
    parser.add_argument("--resident-catalog", action="append", default=[], metavar="NAME",
                        help="read the verified Mac app catalog in the resident Swift driver for this cold-row helper")
    parser.add_argument("--targets", nargs="+", choices=TARGETS,
                        help="live switch targets (default: session, window and pane). single: a single-pane tab, whose row "
                             "activates with its pane ID; same: a tab change inside the destination session already on screen")
    parser.add_argument("--origins", nargs="+", choices=("remote", "local"),
                        help="where the Mac is before Enter: a disposable session on the host (default) or on the home server")
    parser.add_argument("--check-first-tab", action="store_true",
                        help="probe the tab shown when the Mac first reports the destination during a window trial")
    parser.add_argument("--compare-remembered-tab", action="store_true",
                        help="select the same exact tab or pane with the target tab previously inactive and previously displayed")
    parser.add_argument("--early-poll", action="append", default=[], metavar="NAME",
                        help="use the current picker's six initial 50 ms cold polls for this helper; others use the previous 50/100/200 ms cadence")
    parser.add_argument("--reference", action="store_true", help="also time Rex's direct session Show with a known exact ID")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--dwell-ms", type=int, nargs="+", metavar="MS",
                        help="time between finding the exact row and activating it, including preparation; "
                             "several values make one cell each (default 0)")
    parser.add_argument("--enter-after-open-ms", type=int, nargs="+", metavar="MS",
                        help="open-then-Enter cells: send open, then activate the row ID learned on an earlier open this "
                             "many ms after sending it, without waiting for a fresh row")
    parser.add_argument("--reopen-after-s", type=float, metavar="S",
                        help="with --enter-after-open-ms: open and wait for the fresh row first, reopen this many seconds "
                             "later, then Enter (for example 40 with 10000 for Enter at 50 s)")
    parser.add_argument("--type-query", metavar="TEXT",
                        help="with --enter-after-open-ms: type TEXT one character per keystroke after the rows appear")
    parser.add_argument("--keystroke-ms", type=int, default=70, help="time between typed keystrokes (default 70)")
    parser.add_argument("--idle-s", type=float, default=0,
                        help="before each trial, wait until this many seconds passed since the previous trial; "
                             "open-then-Enter cells need %d for a cold Enter on a helper before M-798" % IDLE_FOR_COLD_ENTER_S)
    parser.add_argument("--idle-scope", choices=("helper", "all"), default="helper",
                        help="count --idle-s from the same helper instance's previous use (default) or from any trial")
    parser.add_argument("--instances", type=int, default=1,
                        help="isolated helper processes per arm, used in turn; shortens --idle-s runs")
    parser.add_argument("--alternate-sessions", action="store_true",
                        help="alternate each arm's trials between two destination sessions on the host")
    parser.add_argument("--pane-lines", type=int, nargs="+", metavar="N",
                        help="fill each destination pane with N colored lines; several values make one destination and "
                             "cell each, for example 0 10000")
    parser.add_argument("--streaming-pane", action="store_true",
                        help="also run a destination where a pane outside the target tab prints a line every 100 ms")
    parser.add_argument("--events", nargs="*", metavar="STREAM",
                        help="record rex events --all --json and report T1-T3; streams: destination (the default) "
                             "and home (adds home_client_changed_ms)")
    parser.add_argument("--marks-wait-ms", type=int, default=2000,
                        help="with --events: wait up to this long after Enter for the T2 and T3 marks (default 2000)")
    parser.add_argument("--tunnel-bytes", action="store_true",
                        help="sample the SSH tunnel's bytes with nettop about every 150 ms and report T4 and burst bytes")
    parser.add_argument("--burst-quiet-bytes", type=int, default=4096,
                        help="with --tunnel-bytes: the burst is over when fewer bytes than this (beyond the baseline) "
                             "arrive in 500 ms after the reply (default 4096)")
    parser.add_argument("--burst-max-s", type=float, default=10, help="with --tunnel-bytes: stop sampling this long after Enter")
    parser.add_argument("--baseline-s", type=float, default=5,
                        help="with --tunnel-bytes: measure the idle byte rate this long before the first trial")
    parser.add_argument("--log-dir", type=Path, help="keep the recorded event streams and helper logs here")
    args = parser.parse_args()
    explicit_dwell = args.dwell_ms is not None
    args.dwell_ms = args.dwell_ms or [0]
    if args.rounds < 1 or min(args.dwell_ms) < 0 or args.prepare_delay_ms < 0 or args.instances < 1:
        parser.error("choose positive round and instance counts and nonnegative delays")
    if (args.cold_rows and (args.resident or args.reference or explicit_dwell or args.targets
                            or args.native_lookup or args.fresh_lookup
                            or any(getattr(args, key) not in (None, False, 0) for key in LIVE_ONLY)
                            or args.instances > 1)) \
            or (args.run_live and (args.early_poll or args.resident_catalog)):
        parser.error("use --early-poll and --resident-catalog with --cold-rows and --targets, --resident, --reference, "
                     "--native-lookup, --fresh-lookup, --dwell-ms and the other switch options with --run-live")
    if args.reference and args.targets and "session" not in args.targets:
        parser.error("--reference requires the session target")
    if args.check_first_tab and (args.cold_rows or (args.targets and "window" not in args.targets)):
        parser.error("--check-first-tab requires a live window trial")
    if args.events is not None:
        unknown = set(args.events) - {"home", "destination"}
        if unknown:
            parser.error("--events streams are destination and home, not " + ", ".join(sorted(unknown)))
        args.events = list(dict.fromkeys(args.events or ["destination"]))
    if args.events and args.check_first_tab:
        parser.error("--check-first-tab ends each window trial's marks at the probe, before T2 and T3 arrive; "
                     "run it without --events")
    args.targets = args.targets or ("session", "window", "pane")
    if "single" in args.targets and args.run_live and "destination" not in (args.events or ()):
        parser.error("--targets single needs --events: the server's tab state does not show what the Mac displays")
    if (args.prepare_focus or args.compare_remembered_tab or args.fresh_lookup) and (args.cold_rows or not {"window", "pane", "single", "same"}.intersection(args.targets)):
        parser.error("--prepare-focus, --compare-remembered-tab and --fresh-lookup require a live tab or pane trial")
    if args.enter_after_open_ms and (explicit_dwell or min(args.enter_after_open_ms) < 0):
        parser.error("choose either --dwell-ms or nonnegative --enter-after-open-ms")
    if (args.reopen_after_s is not None or args.type_query) and not args.enter_after_open_ms:
        parser.error("--reopen-after-s and --type-query require --enter-after-open-ms")
    if args.reopen_after_s is not None and args.reopen_after_s <= 1:
        parser.error("--reopen-after-s must exceed one second")
    if args.idle_s < 0 or args.marks_wait_ms < 0 or args.keystroke_ms < 0 or min(args.pane_lines or [0]) < 0 \
            or args.burst_quiet_bytes < 0 or args.burst_max_s <= 0 or args.baseline_s <= 0:
        parser.error("choose nonnegative idle, line, wait, keystroke and byte values")
    if args.type_query and len(args.type_query) * args.keystroke_ms >= min(args.enter_after_open_ms):
        parser.error("--type-query needs len(TEXT) x --keystroke-ms below every --enter-after-open-ms, "
                     "so every keystroke comes before Enter")
    args.loads = [load_name(n) for n in dict.fromkeys(args.pane_lines or [0])] + (["stream"] if args.streaming_pane else [])
    args.origins = list(dict.fromkeys(args.origins or ["remote"]))
    args.warnings, args.notes = run_warnings(args)
    for warning in args.warnings:
        print("warning: " + warning, file=sys.stderr)
    if args.log_dir:
        args.log_dir.mkdir(parents=True, exist_ok=True)
    paths = {}
    for value in args.helper:
        name, separator, path = value.partition("=")
        if not name or not separator or not path or name in paths or name == "rex-show":
            parser.error("each helper needs a unique NAME=PATH other than rex-show")
        paths[name] = Path(path).resolve()
    args.helper_paths = paths
    if not (set(args.resident) | set(args.early_poll) | set(args.resident_catalog) | set(args.prepare_focus)
            | set(args.native_lookup)).issubset(paths):
        parser.error("--resident, --resident-catalog, --prepare-focus, --native-lookup and --early-poll names must "
                     "match a --helper")
    rex = Rex(rex_binary(None))
    with tempfile.TemporaryDirectory(prefix="imux-switch-") as directory, ExitStack() as stack:
        if args.cold_rows:
            driver = stack.enter_context(native_driver(Path(directory), catalog=True)) if args.resident_catalog else None
            cold_rows(args, paths, rex, driver)
            return
        log = (lambda name, index: args.log_dir / f"helper-{name}-{index + 1}.log") if args.log_dir else (lambda *_: None)
        helpers = {name: [stack.enter_context(isolated_helper(rex, path, log(name, index)))
                          for index in range(args.instances)] for name, path in paths.items()}
        driver = stack.enter_context(native_driver(Path(directory))) if args.resident or args.native_lookup else None
        for name in args.native_lookup:
            helpers[name] = [NativeLookups(helper, driver) for helper in helpers[name]]
        LiveRun(args, helpers, rex, driver).run()


if __name__ == "__main__":
    main()

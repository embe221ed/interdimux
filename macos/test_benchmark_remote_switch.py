#!/usr/bin/env python3
"""Offline checks of the remote-switch benchmark's pure functions. Contacts no Rex server.

The process checks start and kill only their own `sleep` processes.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import threading
import time
import unittest
from contextlib import contextmanager
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import benchmark_remote_switch as bench  # noqa: E402


MAC = "client:mac"
OTHER = "client:ipad"
ROUTE = "/Users/u/Library/Application Support/rex/ssh/f.sock"
SCRIPT = Path(__file__).resolve().parent / "benchmark_remote_switch.py"


def block_event(session, block, name, **payload):
    return {"type": "session_event", "payload": {"session_id": session, "event": {
        "type": "block_event", "payload": {"block_id": block, "creator_name": "com.superlogical.terminal",
                                           "name": name, "payload": payload}}}}


def lines(*pairs):
    # Canned `rex events --json` lines with receipt times, parsed like the recorder does.
    return [(stamp, json.loads(json.dumps(event))) for stamp, event in pairs]


class EventMarks(unittest.TestCase):
    def test_unwrap_shapes(self):
        self.assertEqual(bench.unwrap_event({"type": "client_left", "payload": {"client_id": "c"}}),
                         ("client_left", None, None, {"client_id": "c"}))
        self.assertEqual(bench.unwrap_event(block_event("s", "b", "size_changed", columns=80))[:3],
                         ("block_event:size_changed", "s", "b"))
        self.assertEqual(bench.unwrap_event(block_event("s", "b", "com.superlogical.terminal.process_changed"))[0],
                         "block_event:process_changed")
        window = {"type": "session_event", "payload": {"session_id": "s", "event": {
            "type": "active_window_changed", "payload": {"window_id": "w"}}}}
        self.assertEqual(bench.unwrap_event(window), ("active_window_changed", "s", None, {"window_id": "w"}))
        self.assertEqual(bench.unwrap_event({"type": None, "payload": []})[0], None)

    def test_marks_from_canned_lines(self):
        events = lines(
            (9.0, block_event("s", "b2", "process_changed", generation=4)),
            (9.5, block_event("s", "b1", "process_changed", generation=7)),
            (10.02, {"type": "client_joined", "payload": {"client": {"client_id": "client:cli"}}}),
            (10.05, block_event("s", "b1", "size_changed", columns=90, rows=21, owner=OTHER)),
            (10.10, block_event("s", "b1", "process_changed", generation=7)),
            (10.12, {"type": "client_performed", "payload": {"client_id": MAC, "action": "pane.zoom"}}),
            (10.15, {"type": "client_performed", "payload": {"client_id": MAC, "action": "session.select",
                                                             "performed_by": MAC}}),
            (10.20, block_event("s", "b2", "process_changed", generation=5)),
            (10.25, block_event("s", "b1", "process_changed", generation=8)),
            (10.30, block_event("s", "b1", "size_changed", columns=184, rows=43, owner=MAC,
                                principal={"pid": 7415})),
            (10.40, block_event("s", "b9", "size_changed", owner=MAC)),
            (11.50, block_event("s", "b1", "size_changed", owner=MAC)),
        )
        marks = bench.trial_marks(events, 10.0, 11.0, MAC, ["b1"], ["b1", "b2"])
        self.assertEqual(marks["t1_ms"], 150.0)
        self.assertEqual(marks["t1_action"], "session.select")
        self.assertIsNone(marks["t1_error"])
        # The other client's resize and the unchanged generation are not marks.
        self.assertEqual((marks["t2_ms"], marks["t2_block"], marks["t2_owner_matched"]), (300.0, "b1", True))
        self.assertEqual((marks["t3_ms"], marks["t3_block"]), (250.0, "b1"))
        self.assertEqual((marks["t3_generation"], marks["t3_previous_generation"]), (8, 7))
        self.assertEqual(marks["process_changed_blocks"], 2)
        self.assertEqual(marks["size_changed_blocks"], 1)
        self.assertEqual(marks["first_ms"]["client_joined"], 20.0)
        self.assertEqual(marks["first_ms"]["block_event:size_changed"], 50.0)
        self.assertNotIn("size_changed_owners", marks)

    def test_missing_marks_are_none(self):
        marks = bench.trial_marks([], 1.0, 2.0, MAC, ["b"], ["b"])
        self.assertTrue(all(marks[key] is None for key in ("t1_ms", "t2_ms", "t3_ms", "client_changed_ms")))
        self.assertEqual(marks["first_ms"], {})
        # A first process_changed with no earlier generation counts; an owner-less resize is unverified.
        events = lines((1.1, block_event("s", "b", "process_changed", generation=1)),
                       (1.2, block_event("s", "b", "size_changed")))
        marks = bench.trial_marks(events, 1.0, 2.0, MAC, ["b"], [])
        self.assertEqual((marks["t3_ms"], marks["t3_previous_generation"]), (100.0, None))
        self.assertEqual((marks["t2_ms"], marks["t2_owner_matched"]), (200.0, None))
        # Without a known client id any client_performed is T1, and errors are reported.
        failed = lines((1.3, {"type": "client_performed", "payload": {"error": {"code": "internal", "message": "x"}}}))
        marks = bench.trial_marks(failed, 1.0, 2.0)
        self.assertEqual((marks["t1_ms"], marks["t1_error"]), (300.0, "internal"))

    def test_unknown_client_lists_owners_instead_of_filtering(self):
        events = lines((1.1, block_event("s", "b", "size_changed", owner=OTHER)),
                       (1.2, block_event("s", "b", "size_changed", owner=MAC)))
        marks = bench.trial_marks(events, 1.0, 2.0, None, ["b"], ["b"])
        self.assertEqual((marks["t2_ms"], marks["t2_owner_matched"]), (100.0, None))
        self.assertEqual(marks["size_changed_owners"], sorted([OTHER, MAC]))

    def test_home_client_changed(self):
        events = lines((5.2, {"type": "client_changed", "payload": {"client": {"client_id": "client:other"}}}),
                       (5.3, {"type": "client_changed", "payload": {"client": {"client_id": MAC}}}))
        self.assertEqual(bench.trial_marks(events, 5.0, 6.0, MAC)["client_changed_ms"], 300.0)

    def test_prefilter_parses_only_owned_session_lines(self):
        owned = {"session:mine": "label"}
        self.assertTrue(bench.keeps_line(b'{"type":"client_joined","payload":{}}', owned))
        self.assertTrue(bench.keeps_line(json.dumps(block_event("session:mine", "b", "size_changed")).encode(), owned))
        self.assertFalse(bench.keeps_line(json.dumps(block_event("session:other", "b", "title_changed")).encode(), owned))
        self.assertFalse(bench.keeps_line(b'{"type": "session_event", "payload": {}}', ()))


class Clients(unittest.TestCase):
    def client(self, client_id, pid, **overrides):
        client = {"client_id": client_id, "connection_state": "connected",
                  "info": {"kind": "app", "platform": "macos"},
                  "principal": {"kind": "peer", "transport": "unix", "pid": pid}}
        client.update(overrides)
        return client

    def test_pid_match_only(self):
        self.assertEqual(bench.forwarded_mac_client([self.client(MAC, 42), self.client(OTHER, 7)], 42), MAC)
        # The single macOS app is not chosen when its pid differs: no "only app" fallback.
        self.assertIsNone(bench.forwarded_mac_client([self.client(MAC, 7)], 42))
        self.assertIsNone(bench.forwarded_mac_client([self.client(MAC, 42)], None))
        self.assertIsNone(bench.forwarded_mac_client([self.client(MAC, 42, connection_state="lost")], 42))
        tcp = self.client(MAC, 42, principal={"kind": "peer", "transport": "tcp", "pid": 42})
        self.assertIsNone(bench.forwarded_mac_client([tcp], 42))
        self.assertIsNone(bench.forwarded_mac_client([self.client(MAC, 42), self.client(OTHER, 42)], 42))


class FakeServer(bench.Server):
    def __init__(self, failing):
        super().__init__(rex=None)
        self.failing, self.destroyed = failing, []
        self.owned = {"s1": "a", "s2": "b", "s3": "c"}

    def destroy(self, sid, label):
        if sid in self.failing:
            raise RuntimeError("transient")
        self.destroyed.append(sid)

    def api(self, method, **arguments):
        return {"sessions": [{"session_id": sid} for sid in self.failing]}


class Cleanup(unittest.TestCase):
    def test_every_session_is_tried_before_failing(self):
        server = FakeServer({"s1"})
        with self.assertRaises(RuntimeError) as raised:
            server.cleanup()
        self.assertEqual(server.destroyed, ["s2", "s3"])
        self.assertIn("a: transient", str(raised.exception))
        self.assertIn("still present: a", str(raised.exception))
        FakeServer(set()).cleanup()


class Processes(unittest.TestCase):
    PS = "\n".join([
        "  100     1 /usr/bin/ssh -N -T -o ControlPath=none -L " + ROUTE + ":/run/user/1/rex/server.sock -- ssh://h",
        "  200     1 /path/imux macos-serve",
        "  201   200 /path/rex --autostart=false --server=" + ROUTE + " do -e local function layout()\n-- x",
        "  202   200 /path/rex --autostart=false --server=" + ROUTE + " do -e -- Only read the layout",
        "  203   201 /path/rex --server=" + ROUTE + " do -e local function layout()",
        "  204   200 /path/rex --autostart=false --server=krootabulon do -e local target = rex.args\nlocal x",
        "  205   204 /path/imux macos-serve --identify-remote-client 7415 birth host session:x",
        "  206   200 /path/InterdimuxPicker --prepare-remote-client 7415 birth",
        "  300     1 /path/rex --server=" + ROUTE + " do -e local function layout()",
        "  400     1 /path/imux macos-serve",
        "  401   400 /path/rex --server=" + ROUTE + " do -e local function layout()",
        "  402   400 /path/rex --autostart=false --server=" + ROUTE + " do -e -- imux:enter-connection v1\nlocal",
        "  403   400 /path/rex --server=elsewhere do -e -- imux:enter-connection v1",
        "garbage",
    ])

    def table(self, roots, keep=None):
        children, commands = bench.parse_ps(self.PS)
        table = bench.descendants(roots, lambda pid: children.get(pid, ()), commands.get)
        return {pid: entry for pid, entry in table.items() if keep is None or pid in keep}

    def test_tunnel_and_kinds(self):
        self.assertEqual(bench.parse_nettop(",bytes_in,bytes_out,\r\nssh.30461,9029103,464290,\r\n", 30461),
                         (9029103, 464290))
        self.assertIsNone(bench.parse_nettop(",bytes_in,bytes_out,\r\n", 30461))
        self.assertEqual(bench.tunnel_pid(self.PS, ROUTE), 100)
        self.assertIsNone(bench.tunnel_pid(self.PS, "/elsewhere.sock"))
        table = self.table([200, 400])
        self.assertEqual(sorted(table), [201, 202, 203, 204, 205, 206, 401, 402, 403])
        self.assertEqual(table[205][0], 200)
        endpoints = (ROUTE, "krootabulon")
        kinds = {pid: bench.process_kind(command, endpoints) for pid, (_, command) in table.items()}
        # From M-798 the Enter connection is the parked process; another route's is not.
        self.assertEqual(kinds, {201: "parked", 202: None, 203: "parked", 204: "oneshot", 205: "lookup",
                                 206: "prepare", 401: "parked", 402: "parked", 403: None})
        # From M-804 the one-shot script is the focus body wrapped as a function, and
        # an inline lookup is the picker binary started by the helper itself.
        current = ("/path/rex --autostart=false --server=" + ROUTE
                   + " do -e local function focus(target, conn)\n-- body")
        self.assertEqual(bench.process_kind(current, endpoints), "oneshot")
        self.assertEqual(bench.process_kind("/p/InterdimuxPicker --identify-remote-client 7415 b h s", endpoints), "lookup")
        self.assertEqual(bench.own_parked(table, 200, endpoints), [201, 203])
        self.assertEqual(bench.own_parked(table, 200, ("/elsewhere.sock",)), [])
        self.assertEqual(bench.own_parked(table, 400, endpoints), [401, 402])

    def test_route_evidence(self):
        endpoints = (ROUTE, "krootabulon")
        at_enter = self.table([200, 400], keep={201, 206, 401})
        samples = [(10.02, self.table([200, 400], keep={201, 206, 401})),
                   (10.04, self.table([200, 400], keep={201, 204, 401})),
                   (10.30, self.table([200, 400], keep={201, 204, 205, 401}))]
        evidence = bench.route_evidence(at_enter, samples, 200, endpoints, 10.0)
        self.assertEqual((evidence["parked_at_enter"], evidence["parked_pids_at_enter"]), (1, [201]))
        self.assertEqual(evidence["parked_all_helpers_at_enter"], 2)
        self.assertTrue(evidence["prepare_lookup_at_enter"])
        self.assertEqual((evidence["oneshot_focus"], evidence["oneshot_seen_ms"]), (True, 40.0))
        self.assertEqual((evidence["lookup_started"], evidence["lookup_seen_ms"]), (True, 300.0))
        self.assertEqual(bench.enter_route({"type": "activated"}, evidence), ("oneshot", "processes"))
        quiet = bench.route_evidence(at_enter, [(10.1, at_enter)], 200, endpoints, 10.0)
        self.assertFalse(quiet["oneshot_focus"] or quiet["lookup_started"])
        self.assertEqual(bench.enter_route({"type": "activated"}, quiet), ("parked", "processes"))
        self.assertEqual(bench.enter_route(None, quiet), ("unknown", None))
        # The helper's own field wins when it reports one.
        self.assertEqual(bench.enter_route({"served_by_parked_connection": False}, quiet), ("oneshot", "reply"))
        self.assertEqual(bench.enter_route({"served_by_parked_connection": True}, evidence), ("parked", "reply"))
        self.assertEqual(bench.enter_route(None, evidence, native=True), ("native", "driver"))

    def test_procargs(self):
        raw = (3).to_bytes(4, "little") + b"/bin/rex\0\0\0rex\0do\0-e\0local target = rex.args\nx\0ENV=1\0"
        self.assertEqual(bench.procargs_command(raw), "rex do -e")
        raw = (4).to_bytes(4, "little") + b"/bin/rex\0\0rex\0do\0-e\0local target = rex.args\nx\0ENV=1\0"
        self.assertEqual(bench.procargs_command(raw), "rex do -e local target = rex.args\nx")
        self.assertIsNone(bench.procargs_command(b"\0"))

    @unittest.skipUnless(sys.platform == "darwin", "libproc is macOS only")
    def test_live_tree_walk_and_kill(self):
        # A shell with a child and a grandchild; kill_tree must reach the grandchild too.
        root = subprocess.Popen(["/bin/sh", "-c", "/bin/sh -c '/bin/sleep 30; :' & /bin/sleep 31; wait"],
                                start_new_session=True)
        try:
            deadline = time.monotonic() + 3
            while True:
                table = bench.process_table([root.pid])
                if sum(command.startswith("/bin/sleep ") for _, command in table.values()) == 2:
                    break
                self.assertLess(time.monotonic(), deadline, table)
                time.sleep(.02)
            started = time.monotonic()
            bench.process_table([root.pid])
            self.assertLess(time.monotonic() - started, .05)
            pids = list(table)
            self.assertEqual(bench.kill_tree([root.pid]), len(pids))
            self.assertFalse(any(bench.process_alive(pid) for pid in pids))
            self.assertEqual(bench.process_table([root.pid]), {})
        finally:
            root.kill()
            root.wait()


class Burst(unittest.TestCase):
    def test_quiet_window_starts_after_the_reply(self):
        samples = [(0.0, 100, 10), (0.15, 100, 10), (0.30, 100, 10), (0.45, 100, 10), (0.60, 100, 10)]
        # Quiet right after Enter does not end the watch before the reply.
        self.assertFalse(bench.burst_quiet(samples, 0.3, 4096, .5))
        self.assertTrue(bench.burst_quiet(samples, 0.0, 4096, .5))
        busy = samples + [(0.75, 90000, 11)]
        self.assertFalse(bench.burst_quiet(busy, 0.0, 4096, .5))
        # The baseline rate is allowed on top of the quiet threshold.
        self.assertTrue(bench.burst_quiet([(0, 0, 0), (1.0, 5000, 0)], 0, 4096, .5, baseline_in=1000))

    def test_t4_and_bytes(self):
        samples = [(9.9, 1000, 100), (10.1, 1200, 150), (10.25, 60000, 400), (10.4, 900000, 900),
                   (10.55, 900500, 950), (10.7, 900600, 960), (10.85, 900700, 970)]
        stats = bench.burst_stats(samples, 10.0, baseline=(0.0, 0.0))
        self.assertEqual((stats["t4_ms"], stats["t4_after_ms"]), (400.0, 250.0))
        self.assertEqual(stats["burst_bytes_in"], 900700 - 1000)
        self.assertEqual(stats["burst_bytes_out"], 970 - 100)
        self.assertEqual(stats["burst_from_ms"], -100.0)
        with_baseline = bench.burst_stats(samples, 10.0, baseline=(100.0, 0.0))
        self.assertEqual(with_baseline["burst_bytes_in"], round(900700 - 1000 - 100 * .95))
        self.assertEqual(bench.burst_stats(samples[:1], 10.0), {})
        flat = bench.burst_stats([(9.9, 5, 5), (10.2, 5, 5)], 10.0)
        self.assertIsNone(flat["t4_ms"])


class Helpers(unittest.TestCase):
    def test_prepare_follows_the_ui_timer(self):
        self.assertTrue(bench.sends_prepare(0, 0))
        self.assertFalse(bench.sends_prepare(80, 0))
        self.assertFalse(bench.sends_prepare(80, 80))
        self.assertTrue(bench.sends_prepare(80, 250))

    def test_reply_fields_tolerate_old_helpers(self):
        self.assertEqual(bench.reply_fields({"id": 3, "type": "activated"}),
                         {"prepared_client_used": None, "served_by_parked_connection": None, "timing_ms": None,
                          "client_source": None, "focus_pending": None, "outcome": None})
        fields = bench.reply_fields({"id": 3, "type": "activated", "prepared_client_used": True,
                                     "served_by_parked_connection": False, "client_source": "cache",
                                     "timing_ms": {"wait": 0.1, "lookup": 0.0, "check_and_perform": 51.2},
                                     "route": "parked"})
        self.assertEqual(fields["timing_ms"]["check_and_perform"], 51.2)
        self.assertEqual(fields["client_source"], "cache")
        self.assertEqual(fields["reply_extra"], {"route": "parked"})

    def test_parked_possible_marks_a_cell_whose_old_helper_routes_mix(self):
        rows = [{"helper": "old", "target": "window", "dwell_ms": 0, "parked_at_enter": n, "ack_ms": 1.0}
                for n in (0, 1, 1)]
        self.assertTrue(bench.summarize(rows, ["old"])[0]["parked_possible"])
        self.assertNotIn("parked_possible", bench.summarize(rows[1:], ["old"])[0])
        # A helper that reports its route needs no label.
        reported = [dict(row, served_by_parked_connection=bool(row["parked_at_enter"])) for row in rows]
        self.assertNotIn("parked_possible", bench.summarize(reported, ["old"])[0])

    def test_helper_request_timeout_and_reply_types(self):
        import tempfile
        from test_live_actions import Helper
        with tempfile.TemporaryDirectory() as temp:
            fake = Path(temp) / "imux"
            fake.write_text("#!/bin/sh\nread line\nsleep \"$IMUX_FAKE_DELAY\"\n"
                            "echo '{\"id\":1,\"type\":\"error\",\"message\":\"m\",\"outcome\":\"none\"}'\n"
                            "exec sleep 30\n")
            fake.chmod(0o700)
            for delay, timeout, ok in (("0", 5, True), ("2", .3, False)):
                helper = Helper(fake, dict(os.environ, IMUX_FAKE_DELAY=delay), Path(temp) / "log")
                try:
                    started = time.monotonic()
                    if ok:
                        reply = helper.request("activate", expected=("activated", "error"), timeout=timeout)
                        self.assertEqual(reply["outcome"], "none")
                    else:
                        with self.assertRaisesRegex(RuntimeError, "Helper timed out"):
                            helper.request("activate", expected=("activated", "error"), timeout=timeout)
                        self.assertLess(time.monotonic() - started, 1.5)
                finally:
                    helper.stop()

    def test_cases(self):
        cases = list(bench.trial_cases(("session", "window", "single"), True, [0, 500], None))
        self.assertEqual([(c["target"], c.get("prior_tab"), c.get("target_drawn_before"), c["dwell_ms"]) for c in cases], [
            ("session", None, None, 0), ("session", None, None, 500),
            ("window", "inactive", None, 0), ("window", "inactive", None, 500),
            ("window", "remembered", None, 0), ("window", "remembered", None, 500),
            ("single", None, True, 0), ("single", None, True, 500),
            ("single", None, False, 0), ("single", None, False, 500)])
        self.assertTrue(all(c["load"] == "empty" and c["origin"] == "remote" for c in cases))
        cases = list(bench.trial_cases(("pane", "same"), False, [0], [200, 1000], ("remote", "local"),
                                       ("empty", "lines:10000")))
        pane = [(c["origin"], c["load"], c["enter_after_open_ms"]) for c in cases if c["target"] == "pane"]
        self.assertEqual(len(pane), 8)
        self.assertEqual(pane[:3], [("remote", "empty", 200), ("remote", "empty", 1000), ("remote", "lines:10000", 200)])
        same = [c for c in cases if c["target"] == "same"]
        self.assertEqual(len(same), 4)
        self.assertTrue(all("origin" not in c for c in same))

    def test_summary(self):
        rows = [{"helper": "new", "target": "window", "load": "empty", "prior_tab": "inactive", "dwell_ms": 0,
                 "app_selected_ms": v, "ack_ms": v + 100, "t2_ms": "invalid" if v > 250 else None,
                 "prepared_client_used": v > 150, "enter_route": "parked" if v < 250 else "oneshot",
                 "displayed_check": False, "marks_valid": v < 250}
                for v in (100.0, 200.0, 300.0)]
        rows += [{"helper": "old", "target": "window", "load": "empty", "prior_tab": "inactive", "dwell_ms": 0,
                  "app_selected_ms": 400.0, "ack_ms": 500.0, "prepared_client_used": False, "enter_route": "oneshot"},
                 {"helper": "old", "target": "window", "load": "empty", "prior_tab": "inactive", "dwell_ms": 0,
                  "error": "Helper activate failed: x", "ack_ms": 5000.0, "app_selected_ms": None,
                  "enter_route": "unknown"}]
        old, new = bench.summarize(rows, ["old", "new"])
        self.assertEqual((old["helper"], old["trials"], old["errors"], old["ack_ms"]), ("old", 2, 1, 500.0))
        self.assertEqual((new["app_selected_ms"], new["p95"]["app_selected_ms"]), (200.0, 290.0))
        self.assertNotIn("t2_ms", new["median"])
        self.assertEqual((new["prepared_client_used_trials"], new["prepared_client_used_reported"]), (2, 3))
        self.assertEqual((new["displayed_check_trials"], new["displayed_check_reported"]), (0, 3))
        self.assertEqual((new["marks_valid_trials"], new["marks_valid_reported"]), (2, 3))
        self.assertEqual(new["routes"], {"parked": 2, "oneshot": 1})
        self.assertEqual(new["by_route"]["parked"]["app_selected_ms"], 150.0)
        self.assertEqual(new["by_route"]["oneshot"]["ack_ms"], 400.0)
        self.assertEqual(old["by_route"]["unknown"], {"trials": 1, "errors": 1})
        self.assertNotIn("client_sources", old)
        rows[0].update(client_source="inline")
        rows[1].update(client_source="cache")
        rows[2].update(client_source="cache")
        rows[4].update(outcome="unknown")
        old, new = bench.summarize(rows, ["old", "new"])
        self.assertEqual((new["client_sources"], old["outcomes"]), ({"inline": 1, "cache": 2}, {"unknown": 1}))
        self.assertEqual(bench.percentile([5.0], .95), 5.0)

    def test_pane_command_and_loads(self):
        self.assertEqual(bench.pane_command(0), ("/bin/cat",))
        command = bench.pane_command(10000)
        self.assertEqual(command[:2], ("/bin/sh", "-c"))
        self.assertIn("i<=10000", command[2])
        self.assertTrue(command[2].endswith("; exec /bin/cat"))
        self.assertEqual((bench.load_name(0), bench.load_name(10000)), ("empty", "lines:10000"))
        self.assertEqual(bench.load_commands("empty"), (("/bin/cat",), None))
        self.assertEqual(bench.load_commands("lines:5")[0], bench.pane_command(5))
        self.assertEqual(bench.load_commands("stream"), (("/bin/cat",), bench.STREAM))

    def test_warnings(self):
        class Args:
            enter_after_open_ms, idle_s, prepare_focus, prepare_delay_ms, dwell_ms = [500], 0, [], 80, [0]
        warnings, notes = bench.run_warnings(Args)
        self.assertEqual(len(warnings), 1)
        self.assertIn("before M-798", warnings[0])
        self.assertIn("idled out after 45 s", warnings[0])
        Args.idle_s = 46
        self.assertEqual(bench.run_warnings(Args), ([], []))
        Args.enter_after_open_ms, Args.prepare_focus, Args.dwell_ms = None, ["current"], [0, 80]
        warnings, notes = bench.run_warnings(Args)
        self.assertIn("sends no preparation", warnings[0])
        self.assertIn("--prepare-delay-ms 0", notes[0])
        Args.dwell_ms = [0, 500]
        self.assertEqual(len(bench.run_warnings(Args)[0]), 0)

    def test_rejected_option_combinations(self):
        base = [sys.executable, str(SCRIPT), "--run-live", "--host", "h", "--helper", "a=/nonexistent"]
        for extra, message in (
                (["--targets", "window", "--events", "--check-first-tab"], "without --events"),
                (["--targets", "single"], "--targets single needs --events"),
                (["--targets", "single", "--events", "home"], "--targets single needs --events"),
                (["--targets", "window", "--events", "elsewhere"], "destination and home"),
                (["--targets", "window", "--enter-after-open-ms", "200", "--type-query", "abc"], "every keystroke"),
                (["--targets", "window", "--ui-keeps-prepare", "a"], "unrecognized"),
                (["--targets", "session", "--fresh-lookup", "enter"], "--fresh-lookup require a live tab"),
                (["--targets", "window", "--native-lookup", "b"], "must match a --helper"),
                (["--targets", "window", "--fresh-lookup", "later"], "invalid choice")):
            process = subprocess.run(base + extra, capture_output=True, text=True, timeout=20,
                                     env={**os.environ, "INTERDIMUX_REX_BIN": "/nonexistent"})
            self.assertEqual(process.returncode, 2, (extra, process.stderr))
            self.assertIn(message, process.stderr, extra)


class FakeHelper:
    """Replies like the helper; the target ranks first only once the query is complete."""

    def __init__(self, pending_polls=2, ranked_at=""):
        self.sent = []
        self.pending_polls = pending_polls
        self.ranked_at = ranked_at

    def rows(self, query):
        target = {"id": "t", "kind": "window", "host": "h", "session_id": "s"}
        other = {"id": "o", "kind": "session", "session_id": "x"}
        return [target, other] if query == self.ranked_at else [other, target]

    def request(self, request_type, expected="results", **fields):
        self.sent.append((request_type, fields.get("query")))
        if request_type == "remote_update":
            self.pending_polls -= 1
            return {"type": "remote_update", "pending": self.pending_polls > 0, "changed": self.pending_polls == 1}
        return {"type": expected, "rows": self.rows(fields.get("query"))}


def opened(helper, pending=True, remote_rows=True, query=""):
    rows = helper.rows(query) if remote_rows else [{"id": "o", "kind": "session"}]
    return {"type": "results", "remote_pending": pending, "rows": rows}


@contextmanager
def simulated_time():
    """Advance by the requested sleep even if the runner pauses between events."""
    class Clock:
        now = 100.0
        strftime = staticmethod(time.strftime)

        def monotonic(self):
            return self.now

        def sleep(self, seconds):
            self.now += seconds

    # Keep helper and app timestamps on the same clock as the benchmark.
    # Leave the system time module alone for subprocess and threading.
    clock = Clock()
    with patch.object(bench, "time", clock), patch.object(sys.modules[__name__], "time", clock):
        yield


class UiTimeline(unittest.TestCase):
    @simulated_time()
    def run_ui(self, helper, reply, seconds, hooks=(), **options):
        ui = bench.UiEmulation(helper, "t", **options)
        now = time.monotonic()
        ui.run(reply, now, now + seconds, [(now + offset, hook) for offset, hook in hooks])
        return ui, [t for t, _ in helper.sent]

    def test_typing_resets_preparation_like_bc7c61a(self):
        helper = FakeHelper(ranked_at="ab")
        hooked = []
        ui, types = self.run_ui(helper, opened(helper), .3, [(.01, lambda: hooked.append(True))],
                                prepare=True, delay_s=.05, text="ab", keystroke_s=.02)
        self.assertEqual(hooked, [True])
        self.assertEqual([q for t, q in helper.sent if t == "query"][:2], ["a", "ab"])
        # One preparation, only after the last keystroke made the target rank first, and none cancelled.
        self.assertEqual(types.count("prepare_remote_focus"), 1)
        self.assertGreater(types.index("prepare_remote_focus"), max(i for i, (t, q) in enumerate(helper.sent) if q == "ab"))
        self.assertEqual((ui.stats["cancels"], ui.rank), (0, 0))

    def test_poll_cadence_follows_the_open_reply(self):
        # Not pending at open: the UI never polls.
        helper = FakeHelper(pending_polls=5)
        ui, types = self.run_ui(helper, opened(helper, pending=False), .2, prepare=False, delay_s=.08)
        self.assertNotIn("remote_update", types)
        # Cached remote rows: 50, then 100, then 200 ms (polls at about 50, 150 and 350 ms).
        helper = FakeHelper(pending_polls=99)
        ui, types = self.run_ui(helper, opened(helper), .3, prepare=False, delay_s=.08)
        self.assertEqual(ui.stats["polls"], 2)
        # No remote rows in the opening frame: six polls 50 ms apart.
        helper = FakeHelper(pending_polls=99)
        ui, types = self.run_ui(helper, opened(helper, remote_rows=False), .38, prepare=False, delay_s=.08)
        self.assertEqual(ui.stats["polls"], 6)

    def test_no_preparation_unless_the_target_is_selected(self):
        helper = FakeHelper(pending_polls=0, ranked_at="never")
        ui, types = self.run_ui(helper, opened(helper), .2, prepare=True, delay_s=.02)
        self.assertNotIn("prepare_remote_focus", types)
        self.assertEqual(ui.rank, 1)
        helper = FakeHelper(pending_polls=0)
        ui, types = self.run_ui(helper, opened(helper), .1, prepare=True, delay_s=.02)
        self.assertEqual((types.count("prepare_remote_focus"), ui.rank, ui.sent), (1, 0, True))

    def test_enter_before_the_timer_sends_nothing(self):
        helper = FakeHelper(pending_polls=0)
        ui, types = self.run_ui(helper, opened(helper), .05, prepare=True, delay_s=.2)
        self.assertNotIn("prepare_remote_focus", types)

    def test_enter_wins_a_tie_with_a_keystroke_and_preparation(self):
        helper = FakeHelper()
        ui, types = self.run_ui(helper, opened(helper, pending=False), .05,
                                prepare=True, delay_s=.05, text="x", keystroke_s=.05)
        self.assertEqual(types, [])
        self.assertEqual(ui.keys, ["x"])

    def test_keystroke_cancels_a_sent_preparation(self):
        helper = FakeHelper(pending_polls=0, ranked_at="x")
        helper.ranked_at = None
        # The target ranks first at open and after typing "x".
        helper.rows = lambda query: [{"id": "t", "kind": "window", "host": "h", "session_id": "s"}]
        ui, types = self.run_ui(helper, opened(helper), .15, prepare=True, delay_s=.01, text="x", keystroke_s=.06)
        self.assertEqual(types.count("cancel_remote_focus"), 1)
        self.assertEqual(types.count("prepare_remote_focus"), 2)
        self.assertEqual(ui.stats["keystrokes"], 1)


class Recorder(unittest.TestCase):
    def test_reader_filters_stamps_and_reports_health(self):
        import tempfile
        with tempfile.TemporaryDirectory() as temp:
            stream = Path(temp) / "events.jsonl"
            events = [{"type": "client_joined", "payload": {"client": {"client_id": "client:cli"}}},
                      block_event("session:mine", "b", "size_changed", owner=MAC),
                      block_event("session:other", "x", "title_changed", title="secret"),
                      block_event("session:mine", "b", "title_changed", title="t")]
            stream.write_text("".join(json.dumps(e) + "\n" for e in events) + "not json\n")
            fake = Path(temp) / "rex"
            # Print the canned stream, then stay connected like `rex events` does.
            fake.write_text("#!/bin/sh\ncat '%s'\nexec /bin/sleep 30\n" % stream)
            fake.chmod(0o700)
            rex = type("FakeRex", (), {"executable": str(fake), "environment": dict(os.environ)})()
            started = time.monotonic()
            recorder = bench.EventRecorder(rex, "destination", "/tmp/fake.sock", owned=lambda: {"session:mine": "l"})
            try:
                deadline = time.monotonic() + 5
                while len(recorder.events()) < 3:
                    self.assertLess(time.monotonic(), deadline)
                    time.sleep(.02)
                time.sleep(.1)
                self.assertTrue(recorder.alive())
                self.assertEqual(recorder.joined(started, time.monotonic()), 1)
                self.assertIsNotNone(recorder.last_session_event("session:mine"))
                self.assertIsNone(recorder.last_session_event("session:other"))
                self.assertEqual(recorder.prefiltered, 1)
                self.assertEqual(recorder.unparsed, 1)
                self.assertNotIn("secret", json.dumps(recorder.events()))
            finally:
                report = recorder.stop()
            self.assertFalse(recorder.alive())
            self.assertEqual((report["events_kept"], report["prefiltered"], report["closed_early"]), (3, 1, False))


class FakeTunnel:
    def __init__(self, values):
        self.values = list(values)

    def sample(self):
        time.sleep(bench.TunnelWatch.INTERVAL)
        return self.values.pop(0) if len(self.values) > 1 else self.values[0]


class TunnelWatching(unittest.TestCase):
    def setUp(self):
        self.interval = bench.TunnelWatch.INTERVAL, bench.TunnelWatch.WINDOW
        bench.TunnelWatch.INTERVAL, bench.TunnelWatch.WINDOW = .02, .1

    def tearDown(self):
        bench.TunnelWatch.INTERVAL, bench.TunnelWatch.WINDOW = self.interval

    @simulated_time()
    def test_stops_when_quiet_after_the_reply(self):
        values = [(100, 1)] * 5 + [(5000, 2), (90000, 3), (200000, 4)] + [(200100, 5)] * 30
        watch = bench.TunnelWatch(FakeTunnel(values), quiet_bytes=1000, max_s=5)
        # With one 20 ms sample per tick, Enter and the reply both precede the burst.
        watch.enter = time.monotonic() + .05
        watch.not_before = watch.enter + .05
        watch.start()
        self.assertTrue(watch.wait(3))
        watch.stop()
        self.assertFalse(watch.capped)
        stats = bench.burst_stats(watch.samples, watch.enter)
        self.assertIsNotNone(stats["t4_ms"])
        self.assertGreater(stats["burst_bytes_in"], 190000)

    def test_caps_a_link_that_never_goes_quiet(self):
        counter = iter(range(0, 10 ** 9, 50000))
        tunnel = type("Busy", (), {"sample": lambda self: (time.sleep(.01), (next(counter), 0))[1]})()
        watch = bench.TunnelWatch(tunnel, quiet_bytes=1000, max_s=.2).start()
        watch.enter = watch.not_before = time.monotonic()
        self.assertTrue(watch.wait(3))
        watch.stop()
        self.assertTrue(watch.capped)


class FakeRemote:
    """An in-memory Rex server with the calls LiveRun makes."""

    def __init__(self, physical="phys", single_zoom=True):
        self.route, self.physical, self.owned, self.last_used = "/tmp/imux-fake.sock", physical, {}, None
        self.sessions, self.counter, self.single_zoom, self.cleaned = {}, 0, single_zoom, False

    def next_id(self, prefix):
        self.counter += 1
        return "%s:%d" % (prefix, self.counter)

    def touch(self):
        self.last_used = time.monotonic()

    def window(self, session, block):
        return next(w for w in self.sessions[session]["windows"] if block in w["blocks"])

    def new(self, label, window="First", command=()):
        sid = self.next_id("session")
        self.owned[sid] = label
        block = self.next_id("block")
        self.sessions[sid] = {"windows": [{"window_id": self.next_id("window"), "blocks": [block],
                                           "focused": block, "zoomed": None}]}
        self.sessions[sid]["active"] = self.sessions[sid]["windows"][0]["window_id"]
        self.touch()
        return sid

    def tab(self, session, label, command=()):
        block = self.next_id("block")
        self.sessions[session]["windows"].append({"window_id": self.next_id("window"), "blocks": [block],
                                                  "focused": block, "zoomed": None})
        self.touch()

    def split(self, session, block, label, command=()):
        self.window(session, block)["blocks"].append(self.next_id("block"))
        self.touch()

    def close_window(self, session, window):
        self.sessions[session]["windows"] = [w for w in self.sessions[session]["windows"] if w["window_id"] != window]
        self.touch()

    def view(self, session):
        assert session in self.owned
        self.touch()
        data = self.sessions[session]
        return {"active_window_id": data["active"],
                "windows": [{"window_id": w["window_id"], "focused_block_id": w["focused"],
                             "zoomed_block_id": w["zoomed"],
                             "layers": [{"blocks": [{"block_id": b} for b in w["blocks"]]}]} for w in data["windows"]]}

    def focus(self, session, block):
        window = self.window(session, block)
        window["focused"] = block
        self.sessions[session]["active"] = window["window_id"]

    def reset_focus(self, session, blocks):
        for block in blocks:
            self.focus(session, block)
        self.touch()

    def api(self, method, **arguments):
        self.touch()
        if method == "session.zoom_block":
            for w in self.sessions[arguments["session_id"]]["windows"]:
                if w["window_id"] == arguments["window_id"]:
                    w["zoomed"] = None
            return {}
        return {"host_id": self.physical}

    def command(self, *args):
        self.touch()
        return True

    def cleanup(self):
        self.cleaned = True

    def mac_client(self):
        return "client:mac-on-host", "pid"


class FakeObserver:
    def __init__(self, app, destination):
        self.app, self.destination, self.returncode = app, destination, None

    def communicate(self, timeout=None):
        if self.app.current == self.destination:
            self.returncode = 0
            return str(self.app.arrived_at), ""
        raise subprocess.TimeoutExpired("observer", timeout)

    def poll(self):
        return 0


class FakeApp:
    pid = "7415"

    def __init__(self, remote):
        self.remote, self.current, self.displayed, self.arrived_at = remote, "home/session:original", {}, None

    def view(self):
        return {"id": self.current, "front": 7415}

    def info(self):
        return {"version": "fake"}

    def show(self, scripting_id, window=None):
        self.current = scripting_id
        sid = scripting_id.split("/", 1)[-1]
        if sid in self.remote.sessions:
            self.displayed[sid] = window or self.displayed.get(sid) or self.remote.sessions[sid]["active"]

    def show_origin(self, previous, source):
        assert previous["id"] == self.current
        self.show(source)

    def perform(self, scripting_id, action):
        assert self.current == scripting_id, (self.current, scripting_id)
        sid = scripting_id.split("/", 1)[-1]
        windows = self.remote.sessions[sid]["windows"]
        index = next(i for i, w in enumerate(windows) if w["window_id"] == self.displayed[sid])
        if action == "pane.zoom":
            if len(windows[index]["blocks"]) > 1 or self.remote.single_zoom:
                windows[index]["zoomed"] = windows[index]["focused"]
        else:
            step = 1 if action == "client.tab.next" else -1
            self.displayed[sid] = windows[(index + step) % len(windows)]["window_id"]

    def restore(self, previous, owned):
        self.current = previous["id"]
        return True

    def timed_show(self, source, destination):
        start = time.monotonic()
        self.arrive(destination)
        return [start, time.monotonic()]

    def arrive(self, scripting_id, window=None):
        self.show(scripting_id, window)
        self.arrived_at = time.monotonic()

    def observer(self, source, destination, probe_first_tab=False):
        assert self.current == source, (self.current, source)
        app = self

        class Context:
            def __enter__(self):
                return FakeObserver(app, destination)

            def __exit__(self, *exc):
                return False
        return Context()

    def local_scripting_id(self, sid):
        return "home/" + sid


class DryHelper:
    """Rows for every fake session; activation moves the fake Mac like the helper's focus."""

    def __init__(self, remote, app, failures=(), waits=True, focus_delay=None, old_lookup=False):
        self.remote, self.app, self.failures = remote, app, list(failures)
        # B10: the last fresh preparation, which the next Enter's reply reports. A
        # helper before M-796 (`old_lookup`) ignores `queue: false`, so its Enter
        # joins the background lookup the fresh request started.
        self.fresh = None
        self.old_lookup = old_lookup
        # M-799: with a delay, tab rows (single-pane ones included) reply with focus_pending
        # and the destination focuses that long after the reply; "never" leaves it unfocused.
        self.focus_delay = focus_delay
        # Like the kept connection, a later activation waits for the previous focus phase.
        # Each wait counts here: the benchmark itself should have let it finish.
        self.pending_focus = None
        self.focus_still_running = 0
        self.process = subprocess.Popen(["/bin/sleep", "60"])
        self.serial = 0
        self.activated = []
        self.sent = []
        # Helpers from M-804 on answer `prepare_remote_focus{wait}` with the lookup's state.
        self.waits = waits

    def rows(self):
        rows = []
        for sid, data in self.remote.sessions.items():
            rows.append({"id": "S|" + sid, "kind": "session", "session_id": sid, "host": "h"})
            for w in data["windows"]:
                single = w["blocks"][0] if len(w["blocks"]) == 1 else None
                rows.append({"id": "W|%s|%s" % (sid, w["window_id"]), "kind": "window", "host": "h",
                             "session_id": sid, "window_id": w["window_id"], "block_id": single})
                rows += [{"id": "P|%s|%s|%s" % (sid, w["window_id"], b), "kind": "pane", "host": "h",
                          "session_id": sid, "window_id": w["window_id"], "block_id": b} for b in w["blocks"]]
        return rows

    def request(self, request_type, expected="results", timeout=25, **fields):
        self.serial += 1
        self.sent.append((request_type, fields, time.monotonic()))
        if request_type == "prepare_remote_focus":
            reply = {"type": "remote_focus_prepared"}
            if self.waits and fields.get("wait"):
                reply.update(client_state="ready", lookup_ms=12.5)
            if fields.get("fresh"):
                self.fresh = fields
                if not self.old_lookup:
                    reply["queued"] = fields.get("queue") is not False
            return reply
        if request_type in ("open", "query"):
            return {"type": "results", "rows": self.rows(), "remote_pending": False}
        if request_type == "remote_update":
            return {"type": "remote_update", "pending": False, "changed": False}
        if request_type == "activate":
            if self.pending_focus is not None:
                if self.pending_focus.is_alive():
                    self.focus_still_running += 1
                self.pending_focus.join()
                self.pending_focus = None
            if self.failures:
                failure = self.failures.pop(0)
                if isinstance(failure, dict):
                    return failure
                if isinstance(failure, BaseException):
                    raise failure
                raise RuntimeError(failure)
            kind, sid, *rest = fields["target_id"].split("|")
            window = rest[0] if rest else None
            block = rest[1] if len(rest) > 1 else None
            if kind == "W":
                w = next(w for w in self.remote.sessions[sid]["windows"] if w["window_id"] == window)
                block = w["blocks"][0] if len(w["blocks"]) == 1 else None

            def focus():
                if block:
                    self.remote.focus(sid, block)
                elif kind == "W":
                    self.remote.sessions[sid]["active"] = window
            pending = self.focus_delay is not None and kind == "W"
            if not pending:
                focus()
            elif self.focus_delay != "never":
                timer = threading.Timer(self.focus_delay, focus)
                timer.daemon = True
                timer.start()
                self.pending_focus = timer
            self.app.arrive("hostkey/" + sid, window)
            self.activated.append(fields["target_id"])
            reply = {"type": "activated", "focus_pending": True} if pending else {"type": "activated"}
            fresh, self.fresh = self.fresh, None
            if fresh is not None:
                if fresh.get("wait"):
                    source, phases = "cache", {"wait": 0.0, "lookup": 0.0}
                elif fresh.get("queue") is False and not self.old_lookup:
                    source, phases = "inline", {"wait": 0.0, "lookup": 40.0}
                else:
                    source, phases = "joined", {"wait": 25.0, "lookup": 0.0}
                reply.update(client_source=source, timing_ms=dict(phases, check_and_perform=5.0))
            return reply
        return {"type": expected}


class NativeDryHelper(DryHelper):
    """A helper with native lookups on (M-796): a grant on an open while the host's id
    is unknown and on each fresh preparation; an Enter whose grant went unanswered gets
    `identify_remote`, and its completion switches like an ordinary Enter."""

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.grants = 0
        self.out = None
        self.cached = False
        self.identify = None

    def grant(self):
        self.grants += 1
        self.out = "grant-%d" % self.grants
        return {"token": self.out, "pid": 4242, "birth": "macos:1:2"}

    def record(self, request_type, fields):
        self.serial += 1
        self.sent.append((request_type, fields, time.monotonic()))

    def request(self, request_type, expected="results", timeout=25, **fields):
        if request_type == "open":
            assert fields.get("native_lookup") is True, fields
            reply = super().request(request_type, expected, timeout, **fields)
            reply["native_lookups"] = True
            if not self.cached and self.out is None:
                reply["native_lookup"] = self.grant()
            return reply
        if request_type == "prepare_remote_focus" and fields.get("fresh"):
            self.record(request_type, fields)
            self.cached = False
            if fields.get("queue") is False:
                # Nothing is queued: the next Enter looks the id up itself.
                return {"type": "remote_focus_prepared", "queued": False}
            # A native lookup cannot be waited for: the reply carries its grant instead.
            return {"type": "remote_focus_prepared", "client_state": "pending", "lookup_ms": None, "queued": True,
                    "native_lookup": self.grant()}
        if request_type == "native_lookup_done":
            self.record(request_type, fields)
            ok = fields["token"] == self.out and fields["result"] == {"identified": True}
            self.out = None
            self.cached = self.cached or ok
            return {"type": "native_lookup_done", "client_state": "ready" if ok else "ignored",
                    "lookup_ms": 42.0 if ok else None}
        if request_type == "activate" and not self.cached:
            self.record(request_type, fields)
            # The Enter takes over an unanswered grant and asks the picker for its own lookup.
            self.out = None
            self.identify = (self.serial, fields)
            return {"type": "identify_remote", "id": self.serial, "token": "enter-%d" % self.serial,
                    "pid": 4242, "birth": "macos:1:2", "timeout_ms": 11000}
        if request_type == "complete_remote_identify":
            serial, activation = self.identify
            assert (fields["activation_id"], fields["token"], fields["result"]) == \
                   (serial, "enter-%d" % serial, {"identified": True}), fields
            self.identify, self.cached = None, True
            reply = super().request("activate", expected, timeout, **activation)
            reply.update(client_source="inline", prepared_client_used=False,
                         timing_ms={"wait": 0.1, "lookup": 30.0, "check_and_perform": 5.0})
            return reply
        reply = super().request(request_type, expected, timeout, **fields)
        if request_type == "activate" and reply.get("type") == "activated":
            reply.update(client_source="cache", prepared_client_used=True,
                         timing_ms={"wait": 0.0, "lookup": 0.0, "check_and_perform": 5.0})
        return reply


@contextmanager
def fake_driver(log):
    """Stands in for the Swift driver: every lookup or reveal is identified, and logged."""
    script = ("import json, sys\n"
              "for line in sys.stdin:\n"
              "    open(%r, 'a').write(line)\n"
              "    print(json.dumps({'identified': True}), flush=True)\n" % str(log))
    process = subprocess.Popen([sys.executable, "-c", script], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               text=True)
    try:
        yield process
    finally:
        process.stdin.close()
        process.wait(timeout=5)
        process.stdout.close()


def driver_log(log):
    return [json.loads(line) for line in Path(log).read_text().splitlines()] if Path(log).exists() else []


class FakeRex:
    def command(self, *args):
        return {"version": "fake"}

    def api(self, method, **arguments):
        return {"host_id": "home"}


class DryRun(bench.LiveRun):
    def __init__(self, args, single_zoom=True, failures=(), waits=True, focus_delay=None, driver=None,
                 old_lookup=False):
        self.fake_remote = FakeRemote(single_zoom=single_zoom)
        self.fake_app = FakeApp(self.fake_remote)
        kind = NativeDryHelper if driver else DryHelper
        self.dry_helpers = [kind(self.fake_remote, self.fake_app, failures, waits, focus_delay, old_lookup=old_lookup)
                            for _ in range(args.instances)]
        # B10: a --native-lookup arm is driven through the wrapper, as main() does.
        arm = [bench.NativeLookups(helper, driver) for helper in self.dry_helpers] if driver else self.dry_helpers
        super().__init__(args, {"current": arm}, FakeRex(), None)

    def connect(self):
        self.client_id, self.remote, self.app = "client:mac", self.fake_remote, self.fake_app
        self.home = FakeRemote(physical="home") if "local" in self.args.origins else None
        self.original, self.key = self.app.view(), "hostkey"

    def close(self):
        for helper in self.dry_helpers:
            helper.process.kill()
            helper.process.wait()


def dry_args(**overrides):
    values = dict(targets=("session", "window", "pane", "single", "same"), origins=["remote"], loads=["empty"],
                  rounds=2, dwell_ms=[0], prepare_delay_ms=80, prepare_focus=["current"], resident=[],
                  enter_after_open_ms=None, reopen_after_s=None, type_query=None, keystroke_ms=70, idle_s=0,
                  idle_scope="helper", instances=1, alternate_sessions=False, compare_remembered_tab=True,
                  check_first_tab=False, events=None, marks_wait_ms=0, tunnel_bytes=False, burst_quiet_bytes=4096,
                  burst_max_s=1, baseline_s=1, helper_paths={"current": Path("/nonexistent")}, warnings=[],
                  notes=[], log_dir=None, reference=True, host="h", client=None, native_lookup=[], fresh_lookup=None)
    values.update(overrides)
    return type("Args", (), values)


def dry_output(run, expect_error=None):
    import contextlib
    import io
    output = io.StringIO()
    try:
        with contextlib.redirect_stdout(output):
            if expect_error:
                with unittest.TestCase().assertRaises(RuntimeError) as raised:
                    run.run()
                assert expect_error in str(raised.exception), raised.exception
            else:
                run.run()
    finally:
        run.close()
    return [json.loads(line) for line in output.getvalue().splitlines()]


class DryRunTests(unittest.TestCase):
    """LiveRun end to end against fakes: no Rex server, no Mac app, no GUI action."""

    def test_every_target_with_zoom_on_single_panes(self):
        run = DryRun(dry_args(origins=["remote", "local"], loads=["empty", "lines:10000"], alternate_sessions=True))
        lines = dry_output(run)
        rows = [line for line in lines if "round" in line]
        summaries = [line for line in lines if "trials" in line and "round" not in line]
        self.assertTrue(rows)
        self.assertEqual([row for row in rows if row.get("error")], [])
        self.assertEqual({row["load"] for row in rows}, {"empty", "lines:10000"})
        self.assertEqual({row.get("origin") for row in rows if row["target"] != "same"}, {"remote", "local"})
        single = [row for row in rows if row["target"] == "single"]
        self.assertEqual({row["target_drawn_before"] for row in single}, {True, False})
        self.assertTrue(all(row["displayed_check"] == "zoom" and row["displayed_block_matched"] for row in single))
        self.assertTrue(all(row["enter_route"] == "unknown" for row in rows if row["helper"] == "current"))
        self.assertTrue(all(isinstance(row["route_idle_s"], float) for row in rows))
        setup = next(line["setup"] for line in lines if "setup" in line)
        self.assertTrue(setup["single_zoom"])
        self.assertTrue(all(item["verified"] for item in setup["single_predraw"]))
        # Never-drawn tabs are closed again; only A and B remain in each solo session.
        solos = [sid for sid, label in run.fake_remote.owned.items() if "-solo" in label]
        self.assertTrue(solos)
        self.assertTrue(all(len(run.fake_remote.sessions[sid]["windows"]) == 2 for sid in solos))
        self.assertTrue(run.fake_remote.cleaned and run.home.cleaned)
        self.assertEqual(run.fake_app.current, "home/session:original")
        self.assertTrue(any(s["helper"] == "rex-show" for s in summaries))
        # Two drawn-before single trials in a row never target the tab shown last.
        drawn = [row for row in single if row["target_drawn_before"]]
        self.assertTrue(drawn)

    def test_single_panes_without_zoom_and_open_then_enter(self):
        run = DryRun(dry_args(targets=("single", "window"), enter_after_open_ms=[30, 60],
                              compare_remembered_tab=False, reference=False, instances=2), single_zoom=False)
        lines = dry_output(run)
        rows = [line for line in lines if "round" in line]
        self.assertEqual([row for row in rows if row.get("error")], [])
        single = [row for row in rows if row["target"] == "single"]
        self.assertTrue(all(row["displayed_check"] is False for row in single))
        self.assertTrue(all("ui" in row and "target_rank" in row and "enter_late_ms" in row for row in rows))
        self.assertEqual({row.get("instance") for row in rows}, {1, 2})
        setup = next(line["setup"] for line in lines if "setup" in line)
        self.assertFalse(setup["single_zoom"])

    @simulated_time()
    def test_reopen_cell_records_the_kept_connection(self):
        run = DryRun(dry_args(targets=("window",), enter_after_open_ms=[50], reopen_after_s=1.1, rounds=1,
                              compare_remembered_tab=False, reference=False, type_query="x", keystroke_ms=20))
        rows = [line for line in dry_output(run) if "round" in line]
        self.assertEqual(len(rows), 1)
        row = rows[0]
        self.assertIsNone(row.get("error"))
        self.assertEqual((row["parked_created_by_first_open"], row["parked_pids_at_reopen"]), ([], []))
        self.assertIs(row["parked_same_process"], False)
        self.assertIs(row["parked_carried_from_earlier_trial"], False)
        self.assertEqual(row["ui"]["keystrokes"], 1)
        self.assertNotIn("keystrokes_left", row)

    def test_reopen_cell_counts_an_enter_connection_carried_over_from_an_earlier_trial(self):
        # From M-798 the Enter connection outlives the trial that started it: one already
        # kept before the first open, alive at the reopen and at Enter, is "one process
        # throughout" though the first open created none.
        real = bench.process_table
        kept = 2 ** 31 - 1  # never a real pid, so nothing can signal another process
        route = []

        def with_enter_connection(roots):
            table = dict(real(roots))
            for root in roots:
                table[kept] = (root, "/path/rex --autostart=false --server=%s do -e %s\nlocal"
                               % (route[0], bench.ENTER_CONNECTION))
            return table
        run = DryRun(dry_args(targets=("window",), enter_after_open_ms=[50], reopen_after_s=1.1, rounds=2,
                              compare_remembered_tab=False, reference=False))
        route.append(run.fake_remote.route)
        bench.process_table = with_enter_connection
        try:
            rows = [line for line in dry_output(run) if "round" in line]
        finally:
            bench.process_table = real
        self.assertEqual(len(rows), 2)
        for row in rows:
            self.assertIsNone(row.get("error"), row)
            self.assertEqual((row["parked_created_by_first_open"], row["parked_pids_at_reopen"]), ([], [kept]))
            self.assertEqual(row["parked_pids_at_enter"], [kept])
            self.assertIs(row["parked_same_process"], True)
            self.assertIs(row["parked_carried_from_earlier_trial"], True)

    def test_error_reply_is_recorded_and_watched(self):
        bench_window = bench.PERFORM_WINDOW_S
        bench.PERFORM_WINDOW_S = .2
        try:
            run = DryRun(dry_args(targets=("window",), compare_remembered_tab=False, reference=False, rounds=1),
                         failures=["Helper activate failed: code=internal"])
            started = time.monotonic()
            rows = [line for line in dry_output(run) if "round" in line]
            self.assertGreaterEqual(time.monotonic() - started, .2)
        finally:
            bench.PERFORM_WINDOW_S = bench_window
        self.assertEqual(rows[0]["error"], "Helper activate failed: code=internal")
        self.assertEqual(rows[0]["killed_after_error"], 0)

    def test_activation_without_reply_stops_the_run(self):
        bench_window = bench.PERFORM_WINDOW_S
        bench.PERFORM_WINDOW_S = .1
        try:
            run = DryRun(dry_args(targets=("session", "window"), compare_remembered_tab=False, reference=False),
                         failures=["Helper timed out: activate"])
            started = time.monotonic()
            lines = dry_output(run, expect_error="without a reply")
            self.assertGreaterEqual(time.monotonic() - started, .1)
        finally:
            bench.PERFORM_WINDOW_S = bench_window
        rows = [line for line in lines if "round" in line]
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["error"], "Helper timed out: activate")
        self.assertTrue(any("trials" in line and "round" not in line for line in lines))
        self.assertTrue(run.fake_remote.cleaned)
        self.assertEqual(run.fake_app.current, "home/session:original")
        # The stuck helper itself was stopped, and the view was read again after cleanup.
        self.assertIsNotNone(run.dry_helpers[0].process.poll())
        after = next(line["post_restore_view"] for line in lines if "post_restore_view" in line)
        self.assertEqual((after["changed"], after["original"]), (False, True))

    def test_classified_error_reply_is_recorded_without_raising(self):
        bench_window = bench.PERFORM_WINDOW_S
        bench.PERFORM_WINDOW_S = .1
        try:
            # Two trials: the error reply keeps the helper usable, so the run goes on.
            run = DryRun(dry_args(targets=("window",), compare_remembered_tab=True, reference=False, rounds=1),
                         failures=[{"type": "error", "message": "build: code=timeout The switch may still happen.",
                                    "outcome": "unknown"}])
            lines = dry_output(run)
        finally:
            bench.PERFORM_WINDOW_S = bench_window
        failed, passed = [line for line in lines if "round" in line]
        self.assertEqual((failed["error"], failed["outcome"]),
                         ("Helper activate failed: build: code=timeout The switch may still happen.", "unknown"))
        self.assertIsInstance(failed["parked_sampled_ms_before_enter"], float)
        self.assertNotIn("error", passed)
        summary = next(line for line in lines if line.get("trials") == 1 and line.get("errors") == 1)
        self.assertEqual(summary["helper"], "current")

    def test_an_interrupt_during_activation_stops_the_helper_and_waits(self):
        class Interrupted(BaseException):
            pass
        bench_window = bench.PERFORM_WINDOW_S
        bench.PERFORM_WINDOW_S = .2
        try:
            run = DryRun(dry_args(targets=("window",), compare_remembered_tab=False, reference=False, rounds=1),
                         failures=[Interrupted()])
            started = time.monotonic()
            with self.assertRaises(Interrupted):
                dry_output(run)
            self.assertGreaterEqual(time.monotonic() - started, .2)
        finally:
            bench.PERFORM_WINDOW_S = bench_window
        self.assertIsNotNone(run.dry_helpers[0].process.poll())
        self.assertTrue(run.fake_remote.cleaned)
        self.assertEqual(run.fake_app.current, "home/session:original")

    def test_prefill_is_staggered_across_helpers_before_the_first_trial(self):
        for waits in (True, False):
            pause = bench.OLD_HELPER_PREFILL_PAUSE_S
            bench.OLD_HELPER_PREFILL_PAUSE_S = .15
            try:
                run = DryRun(dry_args(targets=("window",), compare_remembered_tab=False, reference=False, rounds=1,
                                      instances=2), waits=waits)
                lines = dry_output(run)
            finally:
                bench.OLD_HELPER_PREFILL_PAUSE_S = pause
            prefill = next(line["setup"]["prefill"] for line in lines if "setup" in line)
            self.assertEqual([entry["instance"] for entry in prefill], [1, 2])
            self.assertEqual({entry["client_state"] for entry in prefill}, {"ready"} if waits else {None})
            first, second = run.dry_helpers
            prepared = [(fields, stamp) for kind, fields, stamp in first.sent if kind == "prepare_remote_focus"]
            self.assertEqual(len(prepared), 1)
            self.assertTrue(prepared[0][0]["wait"])
            second_open = next(stamp for kind, _, stamp in second.sent if kind == "open")
            # The second helper opens only after the first one's prefill (or pause) ended.
            self.assertGreaterEqual(second_open - prepared[0][1], 0 if waits else .15)
            self.assertTrue(all(kind != "open" for kind, _, stamp in second.sent if stamp < prepared[0][1]))
            for helper in run.dry_helpers:
                kinds = [kind for kind, _, _ in helper.sent]
                if waits:
                    self.assertNotIn("cancel_remote_focus", kinds)
                else:
                    # An old helper's row lookup is stopped before its pause, not left to run.
                    after = helper.sent[kinds.index("prepare_remote_focus") + 1]
                    self.assertEqual((after[0], after[1]["target_id"]),
                                     ("cancel_remote_focus", prepared[0][0]["target_id"]))

    def test_the_parked_sample_records_how_long_before_enter_it_was_read(self):
        real = bench.process_table

        def slow(roots):
            time.sleep(.03)
            return real(roots)
        bench.process_table = slow
        try:
            run = DryRun(dry_args(targets=("window",), compare_remembered_tab=False, reference=False, rounds=1))
            rows = [line for line in dry_output(run) if "round" in line]
        finally:
            bench.process_table = real
        self.assertTrue(rows)
        for row in rows:
            self.assertGreaterEqual(row["parked_sampled_ms_before_enter"], 30, row)

    def test_a_pending_focus_is_awaited_before_the_post_reply_checks(self):
        # B7: the destination focuses 80 ms after the reply; the checks wait for it.
        run = DryRun(dry_args(targets=("window", "pane", "single", "same"), compare_remembered_tab=False,
                              reference=False, rounds=1), focus_delay=.08)
        lines = dry_output(run)
        rows = [line for line in lines if "round" in line]
        self.assertEqual([row for row in rows if row.get("error") or row.get("trial_error")], [])
        pending = [row for row in rows if row.get("focus_pending")]
        self.assertEqual({row["target"] for row in pending}, {"window", "single", "same"})
        for row in pending:
            self.assertIsInstance(row["focus_first_read_matched"], bool, row)
            if row["focus_first_read_matched"]:
                # Already shown at the first read: only an upper bound, never a landing time.
                self.assertIsNone(row["focus_done_ms"], row)
                self.assertLessEqual(row["focus_wait_started_ms"], row["focus_done_by_ms"], row)
            else:
                self.assertLessEqual(row["focus_wait_started_ms"], row["focus_done_ms"], row)
        # These trials first focus another tab, so the reads see the focus land.
        for row in pending:
            if row["target"] in ("window", "same"):
                self.assertFalse(row["focus_first_read_matched"], row)
                self.assertGreaterEqual(row["focus_done_ms"], 80, row)
        # A drawn single-pane tab its destination already shows matches at once; the trial
        # still lets that focus phase end before the next activation.
        self.assertTrue(any(row["focus_first_read_matched"] for row in pending if row["target"] == "single"))
        self.assertEqual([helper.focus_still_running for helper in run.dry_helpers], [0])
        # A pane of a split tab is answered after its focus: there is nothing to wait for.
        panes = [row for row in rows if row["target"] == "pane"]
        self.assertTrue(panes)
        self.assertTrue(all("focus_done_ms" not in row for row in panes))
        summary = next(line for line in lines if line.get("target") == "window" and "round" not in line
                       and "trials" in line)
        self.assertGreaterEqual(summary["median"]["focus_done_ms"], 80)
        self.assertEqual(summary["focus_first_read_matched_reported"], 1)
        self.assertEqual(summary["focus_first_read_matched_trials"], 0)
        self.assertNotIn("trial_errors", summary)

    def patched_focus_bounds(self, wait, phase):
        saved = bench.FOCUS_WAIT_S, bench.FOCUS_PHASE_S
        bench.FOCUS_WAIT_S, bench.FOCUS_PHASE_S = wait, phase
        self.addCleanup(lambda: setattr(bench, "FOCUS_WAIT_S", saved[0]))
        self.addCleanup(lambda: setattr(bench, "FOCUS_PHASE_S", saved[1]))

    def test_a_focus_that_never_lands_is_a_trial_error_and_the_run_goes_on(self):
        self.patched_focus_bounds(.1, .3)
        run = DryRun(dry_args(targets=("window", "pane"), compare_remembered_tab=False, reference=False,
                              rounds=2), focus_delay="never")
        started = time.monotonic()
        lines = dry_output(run)
        rows = [line for line in lines if "round" in line]
        tabs = [row for row in rows if row["target"] == "window"]
        self.assertEqual(len(tabs), 2)
        # Each failed trial kept watching for a late focus until the helper's commit ended.
        self.assertGreaterEqual(time.monotonic() - started, .6)
        for row in tabs:
            self.assertIsNone(row["focus_done_ms"])
            self.assertIsNone(row["focus_late_ms"])
            self.assertIn("did not focus the selected tab", row["trial_error"])
            self.assertNotIn("error", row)
            # The Mac still arrived, so the arrival is kept.
            self.assertIsInstance(row["app_selected_ms"], float)
        # The run went on, and the pane trials were checked as usual.
        panes = [row for row in rows if row["target"] == "pane"]
        self.assertEqual(len(panes), 2)
        self.assertTrue(all("trial_error" not in row and "error" not in row for row in panes))
        summary = next(line for line in lines if line.get("target") == "window" and "round" not in line
                       and "trials" in line)
        self.assertEqual((summary["trials"], summary["errors"], summary["trial_errors"]), (2, 0, 2))

    def test_a_focus_that_lands_late_is_awaited_before_the_next_trial(self):
        # The focus lands after the 50 ms bound: a trial error, and the trial watches until it
        # lands, so it cannot turn the next trial's primed tab into its target.
        self.patched_focus_bounds(.05, 2)
        run = DryRun(dry_args(targets=("window",), compare_remembered_tab=False, reference=False, rounds=2),
                     focus_delay=.2)
        lines = dry_output(run)
        rows = [line for line in lines if "round" in line]
        self.assertEqual(len(rows), 2)
        for row in rows:
            self.assertIn("did not focus the selected tab within 50 ms", row["trial_error"])
            self.assertFalse(row["focus_first_read_matched"], row)
            self.assertNotIn("error", row)
            self.assertGreaterEqual(row["focus_late_ms"], 200, row)
            self.assertLess(row["focus_late_ms"], 2000, row)
        self.assertEqual([helper.focus_still_running for helper in run.dry_helpers], [0])


class NativeLookupArms(unittest.TestCase):
    """B10 (M-796): a --native-lookup arm answers its grants and its Enter-time lookups
    through the driver; --fresh-lookup makes each trial measure a lookup."""

    class Scripted:
        def __init__(self, replies):
            self.replies, self.sent, self.timeouts = replies, [], []

        def request(self, request_type, expected="results", timeout=25, **fields):
            self.sent.append((request_type, fields))
            self.timeouts.append(timeout)
            reply = dict(self.replies[request_type].pop(0))
            self.assertion(reply["type"] in (expected if isinstance(expected, tuple) else (expected,)), reply)
            return reply

        @staticmethod
        def assertion(ok, reply):
            assert ok, reply

    def test_grants_are_answered_chained_or_held(self):
        import tempfile
        with tempfile.TemporaryDirectory() as temp, fake_driver(Path(temp) / "log") as driver:
            helper = self.Scripted({
                "open": [{"type": "results", "native_lookups": True,
                          "native_lookup": {"token": "t1", "pid": 7, "birth": "b"}}],
                "native_lookup_done": [{"type": "native_lookup_done", "client_state": "ready", "lookup_ms": 9.0,
                                        "native_lookup": {"token": "t2", "pid": 7, "birth": "b"}},
                                       {"type": "native_lookup_done", "client_state": "ready", "lookup_ms": 8.0}],
                "remote_update": [{"type": "remote_update", "native_lookup": {"token": "t3", "pid": 7, "birth": "b"}}],
            })
            native = bench.NativeLookups(helper, driver)
            reply = native.request("open", context={"client_id": "c"})
            self.assertEqual(helper.sent[0], ("open", {"context": {"client_id": "c"}, "native_lookup": True}))
            self.assertEqual([r["lookup_ms"] for r in reply["native_lookup_replies"]], [9.0, 8.0])
            self.assertEqual([(kind, fields["token"], fields["result"]) for kind, fields in helper.sent[1:]],
                             [("native_lookup_done", "t1", {"identified": True}),
                              ("native_lookup_done", "t2", {"identified": True})])
            self.assertEqual([(r["lookup"], r["token"]) for r in driver_log(Path(temp) / "log")],
                             [("prepare", "t1"), ("prepare", "t2")])
            # Held: the next grant is left for the Enter, and nothing reaches the driver.
            native.hold = True
            native.request("remote_update", expected="remote_update")
            self.assertEqual((native.hold, [g["token"] for g in native.held]), (False, ["t3"]))
            self.assertEqual(len(driver_log(Path(temp) / "log")), 2)
            self.assertFalse(any(kind == "native_lookup_done" and fields["token"] == "t3"
                                 for kind, fields in helper.sent), "the held grant was answered")

    def test_a_helper_that_did_not_take_native_lookups_stops_the_arm(self):
        import tempfile
        with tempfile.TemporaryDirectory() as temp, fake_driver(Path(temp) / "log") as driver:
            # A standalone or older helper: no `native_lookups` (or false) in its open reply.
            for reply in ({"type": "results"}, {"type": "results", "native_lookups": False}):
                helper = self.Scripted({"open": [reply]})
                with self.assertRaisesRegex(RuntimeError, "did not take native lookups"):
                    bench.NativeLookups(helper, driver).request("open", context={"client_id": "c"})
            self.assertEqual(driver_log(Path(temp) / "log"), [])

    def test_an_enter_time_lookup_completes_through_the_driver(self):
        import tempfile
        with tempfile.TemporaryDirectory() as temp, fake_driver(Path(temp) / "log") as driver:
            helper = self.Scripted({
                "activate": [{"type": "identify_remote", "id": 5, "token": "e", "pid": 7, "birth": "b",
                              "timeout_ms": 11000}],
                "complete_remote_identify": [{"type": "activated", "client_source": "inline"}],
            })
            reply = bench.activate(bench.NativeLookups(helper, driver), "row", None)
            self.assertEqual(reply["client_source"], "inline")
            kind, fields = helper.sent[1]
            self.assertEqual((kind, fields["activation_id"], fields["token"], fields["result"]),
                             ("complete_remote_identify", 5, "e", {"identified": True}))
            self.assertEqual(helper.timeouts, [bench.ACTIVATE_TIMEOUT_S] * 2)
            self.assertEqual(driver_log(Path(temp) / "log")[0]["lookup"], "identify")
            # Without the wrapper an identify_remote is not an expected reply.
            helper = self.Scripted({"activate": [{"type": "identify_remote", "id": 6, "token": "e"}]})
            with self.assertRaises(AssertionError):
                bench.activate(helper, "row", None)

    def dry(self, mode, temp):
        log = Path(temp) / "driver"
        with fake_driver(log) as driver:
            run = DryRun(dry_args(targets=("session", "window"), compare_remembered_tab=False, reference=False,
                                  rounds=2, native_lookup=["current"], fresh_lookup=mode), driver=driver)
            lines = dry_output(run)
        return lines, driver_log(log), run

    def test_background_lookup_trials_report_the_native_answer(self):
        import tempfile
        with tempfile.TemporaryDirectory() as temp:
            lines, driven, run = self.dry("background", temp)
        rows = [line for line in lines if "round" in line]
        self.assertEqual([row for row in rows if row.get("error")], [])
        tabs = [row for row in rows if row["target"] == "window"]
        self.assertEqual(len(tabs), 2)
        for row in tabs:
            self.assertEqual((row["fresh_lookup"], row["background_lookup_ms"], row["background_client_state"]),
                             ("background", 42.0, "ready"))
            self.assertEqual(row["client_source"], "cache")
            self.assertNotIn("enter_lookup_ms", row)
        # Session rows switch with Show and keep no client id: no fresh lookup.
        self.assertTrue(all("fresh_lookup" not in row for row in rows if row["target"] == "session"))
        summary = next(line for line in lines if line.get("target") == "window" and "round" not in line
                       and "trials" in line)
        self.assertEqual((summary["fresh_lookup"], summary["median"]["background_lookup_ms"]), ("background", 42.0))
        # Every grant (the opening's and one per trial) was run as a background lookup.
        self.assertEqual({r["lookup"] for r in driven}, {"prepare"})
        self.assertEqual(len(driven), run.dry_helpers[0].grants)
        options = next(line["run"]["options"] for line in lines if "run" in line)
        self.assertEqual((options["native_lookup"], options["fresh_lookup"]), (["current"], "background"))

    def test_enter_lookup_trials_leave_the_grant_to_the_enter(self):
        import tempfile
        with tempfile.TemporaryDirectory() as temp:
            lines, driven, run = self.dry("enter", temp)
        rows = [line for line in lines if "round" in line and line["target"] == "window"]
        self.assertEqual(len(rows), 2)
        for row in rows:
            self.assertIsNone(row.get("error"))
            self.assertEqual((row["fresh_lookup"], row["client_source"], row["enter_lookup_ms"]), ("enter", "inline", 30.1))
        # Each trial's fresh request queued nothing (`queue: false`): the driver ran one
        # identify per trial, and the only background lookup was the first opening's.
        self.assertEqual([r["lookup"] for r in driven].count("identify"), 2)
        self.assertEqual([r["lookup"] for r in driven].count("prepare"), 1)
        fresh = [fields for kind, fields, _ in run.dry_helpers[0].sent if kind == "prepare_remote_focus"
                 and fields.get("fresh")]
        self.assertTrue(fresh and all(f["queue"] is False and f["wait"] is False for f in fresh), fresh)
        self.assertTrue(all(row["fresh_queued"] is False and row["enter_lookup_from"] == "enter" for row in rows))
        summary = next(line for line in lines if line.get("target") == "window" and "round" not in line
                       and "trials" in line)
        self.assertEqual(summary["median"]["enter_lookup_ms"], 30.1)
        self.assertEqual(summary["client_sources"], {"inline": 2})
        self.assertEqual(summary["by_source"]["inline"]["enter_lookup_ms"], 30.1)

    def process_path(self, mode, old_lookup=False):
        run = DryRun(dry_args(targets=("window",), compare_remembered_tab=False, reference=False, rounds=2,
                              fresh_lookup=mode), old_lookup=old_lookup)
        lines = dry_output(run)
        rows = [line for line in lines if "round" in line and line["target"] == "window"]
        summary = next(line for line in lines if line.get("target") == "window" and "round" not in line
                       and "trials" in line)
        fresh = [fields for kind, fields, _ in run.dry_helpers[0].sent if kind == "prepare_remote_focus"
                 and fields.get("fresh")]
        self.assertEqual(len(rows), 2)
        self.assertEqual(len(fresh), 2)
        self.assertEqual([row.get("error") for row in rows], [None, None])
        return rows, summary, fresh

    def test_process_path_lookup_trials_measure_the_lookup_in_both_modes(self):
        # Background: the helper waits for its background lookup and reports it.
        rows, summary, fresh = self.process_path("background")
        self.assertTrue(all(f["wait"] is True and "queue" not in f for f in fresh), fresh)
        for row in rows:
            self.assertEqual((row["background_lookup_ms"], row["background_client_state"], row["client_source"]),
                             (12.5, "ready", "cache"))
            self.assertNotIn("enter_lookup_ms", row)
        self.assertEqual(summary["median"]["background_lookup_ms"], 12.5)
        # Enter: `queue: false` leaves the lookup to the Enter, which runs it inline.
        rows, summary, fresh = self.process_path("enter")
        self.assertTrue(all(f["queue"] is False and f["wait"] is False for f in fresh), fresh)
        for row in rows:
            self.assertEqual((row["client_source"], row["enter_lookup_ms"], row["enter_lookup_from"],
                              row["fresh_queued"]), ("inline", 40.0, "enter", False))
            self.assertGreaterEqual(row["fresh_to_enter_ms"], 0)
        self.assertEqual(set(summary["by_source"]), {"inline"})
        self.assertEqual({key: summary["by_source"]["inline"][key] for key in ("trials", "errors", "enter_lookup_ms")},
                         {"trials": 2, "errors": 0, "enter_lookup_ms": 40.0})

    def test_an_older_helpers_joined_lookup_counts_from_the_fresh_request(self):
        # A helper before M-796 ignores `queue`: its Enter joins the lookup the fresh
        # request started, so the cell measures that whole background lookup.
        rows, summary, _ = self.process_path("enter", old_lookup=True)
        for row in rows:
            self.assertEqual((row["client_source"], row["enter_lookup_from"], row["fresh_queued"]),
                             ("joined", "fresh_request", None))
            self.assertEqual(row["enter_lookup_ms"], round(25.0 + row["fresh_to_enter_ms"], 2))
        self.assertEqual(set(summary["by_source"]), {"joined"})
        self.assertGreaterEqual(summary["by_source"]["joined"]["enter_lookup_ms"], 25.0)

if __name__ == "__main__":
    unittest.main()

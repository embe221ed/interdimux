#!/usr/bin/env python3
"""Check the trace dump against synthetic trace files; never reads the real log."""
import importlib.util
import io
import json
from contextlib import redirect_stdout
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parent / "trace.py"
spec = importlib.util.spec_from_file_location("picker_trace", SCRIPT)
trace = importlib.util.module_from_spec(spec)
spec.loader.exec_module(trace)

OLD, NEW = "20261124T091000Z", "20261125T080000Z"


def record(second, build=NEW, **fields):
    base = {"v": 1, "event": "open", "t": f"2026-11-25T08:{second // 60:02d}:{second % 60:02d}.000Z", "build": build,
            "surface": "picker", "transport": "apple_event", "origin": "key", "press": f"abc-{second}",
            "process_state": "warm", "key_age_ms": 60.0, "key_age_note": None, "key_read_lag_ms": 0.01,
            "open_ms": 3.0, "frame_ms": 9.0, "panel_key": True, "cached_rows": True,
            "round_trip_ms": 76.0, "rx_ms": 75.0, "queued_ms": 1.0, "helper_elapsed_ms": 70.0,
            "helper": {"client_snapshot": 68.0, "open": 69.0, "total": 70.0, "helper_first_open": False},
            "reply_bytes": 17000, "row_count": 34, "rows_changed": False, "rows_ms": 84.0, "outcome": "rows"}
    base.update(fields)
    return base


def prewarm_record(second, build=NEW, **fields):
    # The keys and order of PickerOpenTracer.prewarmKeys (M-809).
    base = {"v": 1, "event": "prewarm", "t": f"2026-11-25T07:{second // 60:02d}:{second % 60:02d}.000Z",
            "build": build, "process_age_ms": 310.5, "outcome": "rows", "ok": True, "row_count": 34,
            "collect_ms": 82.0}
    base.update(fields)
    return base


class TraceDumpTests(unittest.TestCase):
    def setUp(self):
        self.directory = Path(tempfile.mkdtemp(prefix="imux-trace-dump-"))

    def tearDown(self):
        for path in self.directory.iterdir():
            path.unlink()
        self.directory.rmdir()

    def write(self, name, lines):
        (self.directory / name).write_text("".join(
            (line if isinstance(line, str) else json.dumps(line)) + "\n" for line in lines))

    def dump(self, *arguments):
        output = io.StringIO()
        with redirect_stdout(output):
            self.assertEqual(trace.main(["--dir", str(self.directory), *arguments]), 0)
        return output.getvalue()

    def fixture(self):
        # The rotated file holds the older build; one of its records is newer
        # than a current-file record, so ordering must follow `t`, not files.
        self.write("picker-trace.1.jsonl", [
            record(1, OLD, process_state="cold", key_age_ms=None, key_age_note="over_2s", frame_ms=40.0,
                   cached_rows=False, rows_changed=True, helper={"client_snapshot": 90.0, "open": 91.0, "total": 91.0}),
            record(2, OLD, round_trip_ms=80.0, rx_ms=78.0, queued_ms=2.0, helper_elapsed_ms=74.0),
            "not json",
            "{\"v\":1,\"event\":\"open\"",
            "[1, 2]",
            record(20, OLD, panel_key=False),
        ])
        self.write("picker-trace.jsonl", [
            record(10, process_state="cold", transport="socket", outcome="busy", open_ms=None, frame_ms=None,
                   cached_rows=None, round_trip_ms=None, rx_ms=None, queued_ms=None, helper_elapsed_ms=None,
                   helper=None, reply_bytes=None, row_count=None, rows_changed=None, rows_ms=None),
            {"v": 2, "event": "open", "t": "2026-11-25T08:00:11.000Z"},
            prewarm_record(12),
            # Missing fields entirely, and a non-numeric value where a number belongs.
            {"v": 1, "event": "open", "t": "2026-11-25T08:00:30.000Z", "build": NEW, "outcome": "error",
             "frame_ms": "fast", "lua_ms": True},
            record(40, key_age_ms=None, key_age_note="origin", origin="cli", lua_ms=0.84, rows_changed=True),
            record(50, frame_ms=12.0, rows_ms=100.0),
        ])

    def test_summary_orders_files_by_time_and_skips_malformed_lines(self):
        self.fixture()
        records = trace.read_records(self.directory)
        self.assertEqual([item.get("press", "no press") for item in records],
                         ["abc-1", "abc-2", "abc-10", "abc-20", "no press", "abc-40", "abc-50"])
        result = json.loads(self.dump("--json"))
        self.assertEqual(result["records"], 7)
        self.assertEqual(result["builds"], [OLD, NEW])
        overall = result["all"]
        self.assertEqual(overall["counts"]["outcome"], {"busy": 1, "error": 1, "rows": 5})
        self.assertEqual((overall["counts"]["cached_rows"], overall["counts"]["rows_changed"],
                          overall["counts"]["panel_key_false"]), (4, 2, 1))
        stages = overall["stages"]
        # Key age keeps only stored values: two records have null key ages.
        self.assertEqual(stages["key_age_ms"], {"n": 4, "p50": 60.0, "p95": 60.0})
        # frame_ms samples 40, 9, 9, 9, 12 (the string is skipped): nearest rank.
        self.assertEqual(stages["frame_ms"], {"n": 5, "p50": 9.0, "p95": 40.0})
        self.assertEqual(stages["lua_ms"], {"n": 1, "p50": 0.84, "p95": 0.84})
        # Derived: round trip - queued - helper elapsed, and round trip - rx.
        self.assertEqual(stages["transport_ms"]["n"], 5)
        self.assertEqual(stages["transport_ms"]["p50"], 5.0)
        self.assertEqual(stages["parse_hop_ms"], {"n": 5, "p50": 1.0, "p95": 2.0})
        self.assertEqual((stages["reply_bytes"]["n"], stages["row_count"]["p50"]), (5, 34))
        # Two builds: helper.total is not compared across them; helper.open is per build.
        self.assertNotIn("helper.total", stages)
        self.assertNotIn("helper.helper_first_open", stages)
        self.assertEqual(stages["helper.open"]["n"], 5)
        self.assertEqual(result["helper_open_by_build"][OLD], {"n": 3, "p50": 69.0, "p95": 91.0})
        self.assertEqual(result["helper_open_by_build"][NEW], {"n": 2, "p50": 69.0, "p95": 69.0})
        groups = {(group["process_state"], group["transport"], group["build"]): group for group in result["groups"]}
        self.assertEqual(set(groups), {("cold", "apple_event", OLD), ("warm", "apple_event", OLD),
                                       ("cold", "socket", NEW), ("unknown", "unknown", NEW),
                                       ("warm", "apple_event", NEW)})
        self.assertEqual(groups[("cold", "socket", NEW)]["counts"]["outcome"], {"busy": 1})
        self.assertEqual(groups[("cold", "apple_event", OLD)]["stages"]["helper.total"]["p50"], 91.0)
        self.assertEqual(list(stages)[:3], ["key_age_ms", "key_read_lag_ms", "lua_ms"])

    def test_last_keeps_the_newest_records_and_one_build_keeps_total(self):
        self.fixture()
        result = json.loads(self.dump("--json", "--last", "2"))
        self.assertEqual(result["records"], 2)
        self.assertEqual(result["builds"], [NEW])
        self.assertIn("helper.total", result["all"]["stages"])
        self.assertNotIn("helper_open_by_build", result)
        self.assertEqual(result["all"]["stages"]["rows_ms"], {"n": 2, "p50": 84.0, "p95": 100.0})

    def test_fewer_than_requested_and_other_events(self):
        self.write("picker-trace.jsonl", [record(5), prewarm_record(1)])
        self.assertEqual(json.loads(self.dump("--json"))["records"], 1)
        prewarm = json.loads(self.dump("--json", "--event", "prewarm"))
        self.assertEqual(prewarm["records"], 1)

    def test_prewarm_records(self):
        # M-809: one record per config-load prewarm, grouped by build alone
        # (a prewarm has no trigger), with outcome and ok counts only.
        self.write("picker-trace.1.jsonl", [prewarm_record(1, OLD, process_age_ms=900.0, collect_ms=120.0)])
        self.write("picker-trace.jsonl", [
            record(5),
            prewarm_record(2),
            prewarm_record(3, process_age_ms=250.0, collect_ms=60.0, row_count=20),
            prewarm_record(4, outcome="error", ok=False, row_count=None, collect_ms=4000.0),
            prewarm_record(5, outcome="abandoned", ok=False, row_count=None, collect_ms=None),
        ])
        result = json.loads(self.dump("--json", "--event", "prewarm"))
        self.assertEqual(result["records"], 5)
        overall = result["all"]
        self.assertEqual(list(overall["stages"]), ["process_age_ms", "collect_ms", "row_count"])
        self.assertEqual(overall["stages"]["process_age_ms"], {"n": 5, "p50": 310.5, "p95": 900.0})
        self.assertEqual(overall["stages"]["collect_ms"], {"n": 4, "p50": 82.0, "p95": 4000.0})
        self.assertEqual(overall["stages"]["row_count"], {"n": 3, "p50": 34, "p95": 34})
        self.assertEqual(overall["counts"], {"outcome": {"abandoned": 1, "error": 1, "rows": 3}, "ok": 3})
        groups = {tuple(group[key] for key in trace.PREWARM_GROUP_KEYS): group for group in result["groups"]}
        self.assertEqual(set(groups), {(OLD,), (NEW,)})
        self.assertEqual(groups[(NEW,)]["n"], 4)
        self.assertEqual(groups[(NEW,)]["counts"], {"outcome": {"abandoned": 1, "error": 1, "rows": 2}, "ok": 2})
        self.assertEqual(groups[(OLD,)]["counts"], {"outcome": {"rows": 1}, "ok": 1})
        text = self.dump("--event", "prewarm")
        self.assertIn("\n" + NEW + " (n=4)\n", text)
        self.assertIn("ok=2", text)
        self.assertIn("outcomes: abandoned=1 error=1 rows=2", text)
        for absent in ("unknown", "cached_rows", "rows_changed", "panel_key"):
            self.assertNotIn(absent, text)

    def test_switch_records(self):
        # M-795: one record per Enter, in the same files as the opens.
        def switch(second, **fields):
            base = {"v": 1, "event": "switch", "t": f"2026-11-25T09:00:{second:02d}.000Z", "build": NEW,
                    "kind": "window", "remote": True, "hidden": True, "hidden_ms": 0.4, "marker_ms": None,
                    "resigned_key_ms": None, "reply_ms": 250.0, "panel_key": True, "handed_off": False,
                    "outcome": "activated", "prepared_client_used": True, "served_by_parked_connection": True,
                    "client_source": "cache", "focus_pending": True,
                    "timing_ms": {"wait": 0, "lookup": 0, "check_and_perform": 200.0}}
            base.update(fields)
            return base
        local = dict(kind="session", remote=False, prepared_client_used=None, served_by_parked_connection=None,
                     client_source=None, focus_pending=None, timing_ms=None)
        self.write("picker-trace.jsonl", [record(5), switch(1), switch(2, reply_ms=450.0, resigned_key_ms=120.0,
                                                                      panel_key=False, handed_off=True,
                                                                      timing_ms={"wait": 0, "lookup": 0,
                                                                                 "check_and_perform": 400.0}),
                                          switch(3, hidden=False, hidden_ms=None, outcome="unknown", reply_ms=7000.0,
                                                 client_source="inline", prepared_client_used=False, timing_ms=None),
                                          switch(4, reply_ms=40.0, **local), switch(5, reply_ms=60.0, **local)])
        result = json.loads(self.dump("--json", "--event", "switch"))
        self.assertEqual(result["records"], 5)
        overall = result["all"]
        stages = overall["stages"]
        self.assertEqual(stages["hidden_ms"], {"n": 4, "p50": 0.4, "p95": 0.4})
        self.assertEqual(stages["reply_ms"], {"n": 5, "p50": 250.0, "p95": 7000.0})
        self.assertEqual(stages["resigned_key_ms"]["n"], 1)
        # The helper's stages per reply, flattened; booleans are never samples.
        self.assertEqual(stages["timing.check_and_perform"], {"n": 2, "p50": 200.0, "p95": 400.0})
        self.assertEqual(list(stages), ["hidden_ms", "resigned_key_ms", "reply_ms",
                                        "timing.wait", "timing.lookup", "timing.check_and_perform"])
        self.assertNotIn("hidden", stages)
        counts = overall["counts"]
        self.assertEqual(counts["outcome"], {"activated": 4, "unknown": 1})
        self.assertEqual((counts["panel_key_false"], counts["handed_off"], counts["prepared_client_used"],
                          counts["served_by_parked_connection"], counts["focus_pending"]), (1, 1, 2, 3, 3))
        self.assertEqual(counts["client_source"], {"cache": 2, "inline": 1})
        self.assertNotIn("cached_rows", counts)
        # Local and remote routes, and hidden and visible Enters, never pool.
        groups = {(group["kind"], group["remote"], group["hidden"], group["build"]): group for group in result["groups"]}
        self.assertEqual(set(groups), {("session", "local", "hidden", NEW), ("window", "remote", "hidden", NEW),
                                       ("window", "remote", "visible", NEW)})
        self.assertEqual(groups[("session", "local", "hidden", NEW)]["stages"]["reply_ms"], {"n": 2, "p50": 40.0, "p95": 60.0})
        remote = groups[("window", "remote", "hidden", NEW)]
        self.assertEqual((remote["n"], remote["stages"]["reply_ms"]["p95"], remote["counts"]["handed_off"]), (2, 450.0, 1))
        self.assertEqual(groups[("window", "remote", "visible", NEW)]["counts"]["outcome"], {"unknown": 1})
        text = self.dump("--event", "switch")
        self.assertIn("window · remote · hidden · " + NEW + " (n=2)", text)
        self.assertIn("handed_off=1 prepared_client_used=2", text)
        self.assertIn("client_source: cache=2 inline=1", text)
        self.assertNotIn("cached_rows", text)
        self.assertEqual(json.loads(self.dump("--json"))["records"], 1)

    def test_row_fade_records(self):
        # M-807: one probe record per update that grew the list, in the same
        # files; grouped by the RowInsertFade setting, panel visibility and build.
        def fade(second, fade, alphas, build=NEW, controls=None, opacities=None, control_opacities=None,
                 visible=True, **fields):
            controls = controls or [1.0] * len(alphas)
            opacities = opacities or alphas
            control_opacities = control_opacities or controls
            taken = [{"ms": ms, "at_ms": ms + 0.5, "alpha": alpha, "opacity": opacity,
                      "control_alpha": control, "control_opacity": control_opacity}
                     for ms, alpha, opacity, control, control_opacity
                     in zip((0, 16, 33, 100, 250), alphas, opacities, controls, control_opacities)]
            base = {"v": 1, "event": "row_fade", "t": f"2026-11-25T10:00:{second:02d}.000Z", "build": build,
                    "fade": fade, "visible": visible, "inserted": 40, "existing": 6, "samples": taken}
            base.update(fields)
            return base
        self.write("picker-trace.1.jsonl", [fade(1, True, [0.0, 0.0, 0.15, 0.65, 1.0], OLD)])
        self.write("picker-trace.jsonl", [
            record(5),
            fade(2, False, [1.0] * 5),
            fade(3, False, [1.0] * 5, inserted=3, existing=0, controls=[None] * 5),
            fade(4, True, [0.0, 0.0, 0.15, 0.4, 0.88]),
            fade(5, True, [None] * 5),
            fade(6, True, [0.0, 1.0, 1.0, 1.0, 1.0], controls=[1.0, 0.5, 1.0, 1.0, 1.0],
                 samples_note="ignored"),
            # Only alpha: a missing opacity falls back to it.
            fade(7, False, [1.0], samples=["bad", {"ms": None}, {"ms": 0, "alpha": 1.0}]),
            # A fade carried by the presentation layer while the model alpha
            # is already 1, for the inserted row and for the kept one.
            fade(8, True, [1.0] * 5, opacities=[0.0, 0.6, 1.0, 1.0, 1.0],
                 control_opacities=[1.0, 0.7, 1.0, 1.0, 1.0]),
            # A hidden panel (a prewarm): AppKit's fade never advances there.
            fade(9, True, [0.0] * 5, visible=False),
        ])
        result = json.loads(self.dump("--json", "--event", "row_fade"))
        self.assertEqual(result["records"], 9)
        self.assertEqual(result["builds"], [OLD, NEW])
        self.assertNotIn("helper_open_by_build", result)
        overall = result["all"]
        stages = overall["stages"]
        self.assertEqual(list(stages)[:3], ["opaque_ms", "inserted", "existing"])
        self.assertEqual([key for key in stages if key.startswith("alpha.")],
                         ["alpha.0", "alpha.16", "alpha.33", "alpha.100", "alpha.250"])
        self.assertEqual([key for key in stages if key.endswith(".16")],
                         ["alpha.16", "opacity.16", "control_alpha.16", "control_opacity.16", "at_ms.16"])
        self.assertEqual(stages["alpha.0"], {"n": 8, "p50": 0.0, "p95": 1.0})
        self.assertEqual(stages["opacity.0"], {"n": 7, "p50": 0.0, "p95": 1.0})
        # Never opaque within 250 ms and no row view leave no opaque_ms.
        self.assertEqual(stages["opaque_ms"], {"n": 6, "p50": 0, "p95": 250})
        self.assertEqual(stages["at_ms.16"]["p50"], 16.5)
        self.assertEqual(overall["counts"], {"faded_first_frame": 5, "never_opaque": 2, "no_row_view": 1,
                                             "control_changed": 2})
        groups = {(group["fade"], group["visible"], group["build"]): group for group in result["groups"]}
        self.assertEqual(set(groups), {("fade", "visible", NEW), ("fade", "visible", OLD),
                                       ("no fade", "visible", NEW), ("fade", "hidden", NEW)})
        self.assertEqual(groups[("no fade", "visible", NEW)]["n"], 3)
        self.assertEqual(groups[("no fade", "visible", NEW)]["counts"]["faded_first_frame"], 0)
        self.assertEqual(groups[("no fade", "visible", NEW)]["stages"]["opaque_ms"], {"n": 3, "p50": 0, "p95": 0})
        visible = groups[("fade", "visible", NEW)]
        self.assertEqual(visible["n"], 4)
        self.assertEqual(visible["counts"], {"faded_first_frame": 3, "never_opaque": 1,
                                             "no_row_view": 1, "control_changed": 2})
        # Opaque by alpha from the first frame, but its layer reached 1 only at 33 ms.
        self.assertEqual(visible["stages"]["opaque_ms"], {"n": 2, "p50": 16, "p95": 33})
        self.assertEqual(groups[("fade", "hidden", NEW)]["counts"], {"faded_first_frame": 1, "never_opaque": 1,
                                                                    "no_row_view": 0, "control_changed": 0})
        self.assertNotIn("opaque_ms", groups[("fade", "hidden", NEW)]["stages"])
        self.assertEqual(groups[("fade", "visible", OLD)]["stages"]["opaque_ms"], {"n": 1, "p50": 250, "p95": 250})
        text = self.dump("--event", "row_fade")
        self.assertIn("\nno fade · visible · " + NEW + " (n=3)\n", text)
        self.assertIn("\nfade · hidden · " + NEW + " (n=1)\n", text)
        self.assertIn("faded_first_frame=3 never_opaque=1 no_row_view=1 control_changed=2", text)
        for absent in ("outcomes", "cached_rows", "panel_key", "unknown"):
            self.assertNotIn(absent, text)
        # Open records are unaffected, and an empty probe log names its own flag.
        self.assertEqual(json.loads(self.dump("--json"))["records"], 1)
        for path in self.directory.iterdir():
            path.unlink()
        self.assertIn("RowFadeProbe -bool YES", self.dump("--event", "row_fade"))

    def test_text_report_and_empty_directory(self):
        self.assertIn("No records", self.dump())
        self.fixture()
        text = self.dump()
        self.assertIn("7 records", text)
        self.assertIn("helper.total is left out across builds", text)
        self.assertIn("cold · socket · " + NEW + " (n=1)", text)
        self.assertIn("outcomes: busy=1 error=1 rows=5", text)
        # The command line works with the standard library alone.
        completed = subprocess.run([sys.executable, "-I", str(SCRIPT), "--dir", str(self.directory), "--last", "200"],
                                   capture_output=True, text=True, check=True)
        self.assertIn("All records (n=7)", completed.stdout)

    def test_a_duplicate_press_counts_as_an_outcome_but_adds_no_samples(self):
        # M-805: the socket line and the open fallback carried the same press;
        # the second is recorded as duplicate with the same lua_ms.
        first = record(5, transport="socket", lua_ms=0.5, press="abc-5")
        duplicate = {key: first[key] for key in ("v", "event", "build", "surface", "origin", "press", "lua_ms",
                                                 "process_state")}
        duplicate.update(t="2026-11-25T08:00:06.000Z", transport="apple_event", outcome="duplicate",
                         key_age_ms=None, open_ms=None)
        self.write("picker-trace.jsonl", [first, duplicate, record(7, lua_ms=0.9)])
        result = json.loads(self.dump("--json"))
        overall = result["all"]
        self.assertEqual(overall["n"], 3)
        self.assertEqual(overall["counts"]["outcome"], {"duplicate": 1, "rows": 2})
        self.assertEqual(overall["stages"]["lua_ms"], {"n": 2, "p50": 0.5, "p95": 0.9})
        groups = {(group["process_state"], group["transport"], group["build"]): group for group in result["groups"]}
        fallback = groups[("warm", "apple_event", NEW)]
        self.assertEqual(fallback["counts"]["outcome"], {"duplicate": 1, "rows": 1})
        self.assertEqual(fallback["stages"]["lua_ms"], {"n": 1, "p50": 0.9, "p95": 0.9})

    def test_client_snapshot_per_connection_kind(self):
        # M-813: the helper reports how it collected; strings are not samples.
        def served(second, kind, snapshot):
            return record(second, helper={"client_snapshot": snapshot, "open": snapshot + 1, "total": snapshot + 2,
                                          "connection": kind, "connection_uses": 2})
        self.write("picker-trace.jsonl", [served(1, "oneshot", 70.0), served(2, "spare", 24.0),
                                          served(3, "resident", 21.0), served(4, "resident", 23.0), record(5)])
        result = json.loads(self.dump("--json"))
        self.assertEqual(result["client_snapshot_by_connection"], {
            "oneshot": {"n": 1, "p50": 70.0, "p95": 70.0}, "resident": {"n": 2, "p50": 21.0, "p95": 23.0},
            "spare": {"n": 1, "p50": 24.0, "p95": 24.0}})
        self.assertNotIn("helper.connection", result["all"]["stages"])
        self.assertEqual(result["all"]["stages"]["helper.connection_uses"]["n"], 4)
        self.assertIn("helper.client_snapshot per connection:", self.dump())
        self.write("picker-trace.jsonl", [record(1)])
        self.assertNotIn("client_snapshot_by_connection", json.loads(self.dump("--json")))

    def test_percentile_is_nearest_rank(self):
        values = list(range(1, 21))
        self.assertEqual((trace.percentile(values, 50), trace.percentile(values, 95)), (10, 19))
        self.assertEqual((trace.percentile([7], 50), trace.percentile([7], 95)), (7, 7))


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Summarise the native picker's opt-in trace: p50/p95 per stage of recent opens.

Turn the trace on with `defaults write dev.interdimux.picker Trace -bool YES`
(read at every open; no restart). The picker appends one JSON line per real
open to ~/Library/Logs/Interdimux/picker-trace.jsonl and keeps one rotated
file, picker-trace.1.jsonl. This reads both, orders records by time, and
prints n / p50 / p95 (nearest rank) per stage for the last N records, overall
and per process state x transport x build.

`helper.total` changed meaning in M-802 (it now includes building the
results), so across builds compare `helper.open`, the old `total`.

A `duplicate` record is a press that already arrived by the other transport
(M-805). It counts as an outcome but adds no stage samples: it carries the
same press's `lua_ms`, which the first arrival already contributed.

`helper.connection` says how the helper collected (M-813): `spare` (a
pre-started child, which serves one collection), `oneshot` (a new `rex`
CLI), or `resident` (a child's later exchange; only a debug build set to
reuse children reports it). The dump also gives `helper.client_snapshot`
per connection kind.

`--event prewarm` summarises the config-load prewarms (M-809) per build:
process age, `collect_ms`, `row_count`, outcomes (`rows`, `error`,
`abandoned`) and how many were `ok`. The first open after one has
`process_state` `prewarmed`.

`--event switch` summarises the Enter records (M-795) per row kind x
local/remote x hidden/visible at Enter x build: the times from Enter
(`hidden_ms`, `marker_ms`, `resigned_key_ms`, `reply_ms`), the helper's
`timing.<stage>` for the reply, and counts of outcomes, hand-offs, route
flags and client sources.

`--event row_fade` reads the row fade probe (M-807; `defaults write
dev.interdimux.picker RowFadeProbe -bool YES`, independent of `Trace`),
per RowInsertFade setting (`fade` / `no fade`) x panel state at the update
(`visible` / `hidden`; a prewarm or late rows after a dismissal update a
hidden panel, where AppKit's fade never advances) x build. Each record is
one update that grew the list: the first inserted row view's `alpha` and
layer `opacity` at the first commit after the update (`.0`, the first
frame submitted) and 16, 33, 100 and 250 ms after it, a kept row's
`control_alpha` and `control_opacity`, and `at_ms`, when each sample
actually ran. A row's opacity in a sample is the lower of its alpha and
its layer opacity (a null is ignored), since an animated fade can move
either one. `opaque_ms` is the first sample at full opacity. Counts:
`faded_first_frame` (below 1 in the first frame), `never_opaque` (below 1
at every sample), `no_row_view` (no inserted row view to sample) and
`control_changed` (a kept row below 1).
"""
import argparse
from collections import Counter
import json
import math
from pathlib import Path
import sys

DEFAULT_DIRECTORY = Path.home() / "Library/Logs/Interdimux"
FILES = ("picker-trace.1.jsonl", "picker-trace.jsonl")
# Stored stages, then helper stages, then the derived ones, in display order.
OPEN_STAGES = ("key_age_ms", "key_read_lag_ms", "lua_ms", "open_ms", "frame_ms", "rows_ms",
               "round_trip_ms", "queued_ms", "helper_elapsed_ms")
HELPER_ORDER = ("client_snapshot", "agents", "rows", "projects", "index", "open", "total")
DERIVED = ("transport_ms", "parse_hop_ms")
SIZES = ("reply_bytes", "row_count")
GROUP_KEYS = ("process_state", "transport", "build")
# Prewarm records (M-809) have no trigger: they group by build alone.
PREWARM_STAGES = ("process_age_ms", "collect_ms")
PREWARM_GROUP_KEYS = ("build",)
# Switch records (M-795): their times from Enter, the helper's stages, the
# flags counted per group, and the keys that split local from remote routes.
SWITCH_STAGES = ("hidden_ms", "marker_ms", "resigned_key_ms", "reply_ms")
TIMING_ORDER = ("wait", "lookup", "check_and_perform", "focus")
SWITCH_FLAGS = ("handed_off", "prepared_client_used", "served_by_parked_connection", "focus_pending")
SWITCH_GROUP_KEYS = ("kind", "remote", "hidden", "build")
SWITCH_LABELS = {"remote": ("remote", "local"), "hidden": ("hidden", "visible")}
# Row fade probe records (M-807): per-sample values flattened as
# `<value>.<nominal ms>`, grouped by the RowInsertFade setting, whether the
# panel was visible at the update, and build.
ROW_FADE_VALUES = ("alpha", "opacity", "control_alpha", "control_opacity", "at_ms")
ROW_FADE_STAGES = ("opaque_ms", "inserted", "existing")
ROW_FADE_FLAGS = ("faded_first_frame", "never_opaque", "no_row_view", "control_changed")
ROW_FADE_GROUP_KEYS = ("fade", "visible", "build")
ROW_FADE_LABELS = {"fade": ("fade", "no fade"), "visible": ("visible", "hidden")}


def number(value):
    """A finite JSON number; booleans and nulls are not samples."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    return value if math.isfinite(value) else None


def read_records(directory, event="open"):
    """Valid version-1 records of one event from both files, ordered by `t`."""
    records = []
    for name in FILES:
        try:
            text = (Path(directory) / name).read_text(encoding="utf-8", errors="replace")
        except (FileNotFoundError, NotADirectoryError):
            continue
        for line in text.splitlines():
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if isinstance(record, dict) and record.get("v") == 1 and record.get("event") == event:
                records.append(record)
    # Stable: records with equal or missing times keep their file order.
    records.sort(key=lambda record: str(record.get("t") or ""))
    return records


def fade_samples(record):
    """A row_fade record's samples as (nominal ms, sample), in time order."""
    taken = []
    for sample in record.get("samples") if isinstance(record.get("samples"), list) else []:
        if isinstance(sample, dict) and number(sample.get("ms")) is not None:
            taken.append((int(sample["ms"]), sample))
    return sorted(taken, key=lambda item: item[0])


def shown(sample, row=""):
    """How opaque a row was in one sample: the lower of its view's alpha and
    its layer's presentation opacity, ignoring a null; None when neither was
    sampled. `row` is "" for the inserted row and "control_" for the kept one."""
    values = [number(sample.get(row + key)) for key in ("alpha", "opacity")]
    values = [value for value in values if value is not None]
    return min(values) if values else None


def fade_flags(record):
    """The row_fade counts one record contributes to."""
    taken = fade_samples(record)
    rows = [shown(sample) for _, sample in taken]
    seen = [value for value in rows if value is not None]
    first = rows[0] if rows and taken[0][0] == 0 else None
    controls = [shown(sample, "control_") for _, sample in taken]
    return {"faded_first_frame": first is not None and first < 1,
            "never_opaque": bool(seen) and all(value < 1 for value in seen),
            "no_row_view": not seen,
            "control_changed": any(value is not None and value < 1 for value in controls)}


def samples(record, event="open"):
    """Every numeric stage of one record, including helper and derived stages."""
    if event == "row_fade":
        values = {key: number(record.get(key)) for key in ("inserted", "existing")}
        for ms, sample in fade_samples(record):
            for key in ROW_FADE_VALUES:
                values[f"{key}.{ms}"] = number(sample.get(key))
        opaque = [ms for ms, sample in fade_samples(record) if (shown(sample) or 0) >= 1]
        values["opaque_ms"] = opaque[0] if opaque else None
        return {key: value for key, value in values.items() if value is not None}
    if event == "switch":
        values = {key: number(record.get(key)) for key in SWITCH_STAGES}
        timing = record.get("timing_ms")
        if isinstance(timing, dict):
            for key, value in timing.items():
                values["timing." + str(key)] = number(value)
        return {key: value for key, value in values.items() if value is not None}
    if event != "open":
        return {key: value for key, value in record.items()
                if key != "v" and number(value) is not None}
    values = {key: number(record.get(key)) for key in OPEN_STAGES + SIZES}
    helper = record.get("helper")
    if isinstance(helper, dict):
        for key, value in helper.items():
            values["helper." + str(key)] = number(value)
    trip, queued, elapsed = values["round_trip_ms"], values["queued_ms"], values["helper_elapsed_ms"]
    rx = number(record.get("rx_ms"))
    # Serialise, write, parse and the main-queue hop; then parse and hop alone.
    if None not in (trip, queued, elapsed):
        values["transport_ms"] = trip - queued - elapsed
    if None not in (trip, rx):
        values["parse_hop_ms"] = trip - rx
    return {key: value for key, value in values.items() if value is not None}


def percentile(ordered, percent):
    """Nearest rank on an ascending list."""
    rank = max(1, math.ceil(percent / 100 * len(ordered)))
    return ordered[rank - 1]


def stage_order(keys):
    helpers = sorted((key for key in keys if key.startswith("helper.")),
                     key=lambda key: (HELPER_ORDER.index(key[7:]) if key[7:] in HELPER_ORDER else len(HELPER_ORDER), key))
    timing = sorted((key for key in keys if key.startswith("timing.")),
                    key=lambda key: (TIMING_ORDER.index(key[7:]) if key[7:] in TIMING_ORDER else len(TIMING_ORDER), key))
    fade = sorted((key for key in keys if key.split(".")[0] in ROW_FADE_VALUES and key.split(".")[-1].isdigit()),
                  key=lambda key: (ROW_FADE_VALUES.index(key.split(".")[0]), int(key.split(".")[-1])))
    known = (OPEN_STAGES + tuple(helpers) + DERIVED + PREWARM_STAGES + SIZES + SWITCH_STAGES + tuple(timing)
             + ROW_FADE_STAGES + tuple(fade))
    return [key for key in known if key in keys] + sorted(key for key in keys if key not in known)


def summarize(records, event="open", exclude=()):
    collected = {}
    for record in records:
        if event == "open" and record.get("outcome") == "duplicate":
            continue
        for key, value in samples(record, event).items():
            if key not in exclude:
                collected.setdefault(key, []).append(value)
    stages = {}
    for key in stage_order(collected):
        ordered = sorted(collected[key])
        stages[key] = {"n": len(ordered), "p50": percentile(ordered, 50), "p95": percentile(ordered, 95)}
    if event == "row_fade":
        # A probe record has no outcome: only its fade counts.
        flags = [fade_flags(record) for record in records]
        return {"n": len(records), "stages": stages,
                "counts": {flag: sum(item[flag] for item in flags) for flag in ROW_FADE_FLAGS}}
    counts = {"outcome": dict(sorted(Counter(str(record.get("outcome")) for record in records).items()))}
    if event == "switch":
        for flag in SWITCH_FLAGS:
            counts[flag] = sum(record.get(flag) is True for record in records)
        counts["client_source"] = dict(sorted(Counter(
            record["client_source"] for record in records if isinstance(record.get("client_source"), str)).items()))
    elif event == "prewarm":
        # A prewarm never shows the panel: it has no key or row-change flags.
        counts["ok"] = sum(record.get("ok") is True for record in records)
        return {"n": len(records), "stages": stages, "counts": counts}
    else:
        counts["cached_rows"] = sum(record.get("cached_rows") is True for record in records)
        counts["rows_changed"] = sum(record.get("rows_changed") is True for record in records)
    counts["panel_key_false"] = sum(record.get("panel_key") is False for record in records)
    return {"n": len(records), "stages": stages, "counts": counts}


def label(value):
    return "unknown" if value is None else str(value)


def group_keys(event):
    if event == "switch":
        return SWITCH_GROUP_KEYS
    if event == "row_fade":
        return ROW_FADE_GROUP_KEYS
    return PREWARM_GROUP_KEYS if event == "prewarm" else GROUP_KEYS


def group_label(event, key, value):
    """A group value; switch flags read as remote/local and hidden/visible,
    the row fade setting as fade/no fade."""
    labels = SWITCH_LABELS if event == "switch" else ROW_FADE_LABELS if event == "row_fade" else {}
    if key in labels and isinstance(value, bool):
        return labels[key][0 if value else 1]
    return label(value)


def report(records, last=200, event="open"):
    selected = records[-last:] if last > 0 else []
    builds = sorted({label(record.get("build")) for record in selected})
    several = len(builds) > 1
    result = {"event": event, "records": len(selected), "builds": builds,
              "all": summarize(selected, event, exclude=("helper.total",) if several else ())}
    if several and event == "open":
        result["helper_open_by_build"] = {
            build: summarize([record for record in selected if label(record.get("build")) == build], event)
                   ["stages"].get("helper.open")
            for build in builds}
    if event == "open":
        by_connection = {}
        for record in selected:
            helper = record.get("helper")
            if isinstance(helper, dict) and isinstance(helper.get("connection"), str):
                by_connection.setdefault(helper["connection"], []).append(record)
        if by_connection:
            result["client_snapshot_by_connection"] = {
                name: summarize(members, event)["stages"].get("helper.client_snapshot")
                for name, members in sorted(by_connection.items())}
    keys = group_keys(event)
    groups = {}
    for record in selected:
        groups.setdefault(tuple(group_label(event, key, record.get(key)) for key in keys), []).append(record)
    result["groups"] = [dict(zip(keys, key), **summarize(members, event))
                        for key, members in sorted(groups.items())]
    return result


def format_value(value):
    return f"{value:.2f}" if isinstance(value, float) else str(value)


def table(summary, indent="  "):
    lines = [f"{indent}{'stage':<26}{'n':>6}{'p50':>12}{'p95':>12}"]
    for key, stage in summary["stages"].items():
        lines.append(f"{indent}{key:<26}{stage['n']:>6}{format_value(stage['p50']):>12}{format_value(stage['p95']):>12}")
    counts = summary["counts"]
    if "outcome" not in counts:
        lines.append(indent + " ".join(f"{flag}={counts[flag]}" for flag in ROW_FADE_FLAGS))
        return lines
    outcomes = " ".join(f"{name}={count}" for name, count in counts["outcome"].items())
    lines.append(f"{indent}outcomes: {outcomes or 'none'}")
    if "client_source" in counts:
        flags = " ".join(f"{flag}={counts[flag]}" for flag in SWITCH_FLAGS)
        lines.append(f"{indent}{flags} panel_key=false: {counts['panel_key_false']}")
        sources = " ".join(f"{name}={count}" for name, count in counts["client_source"].items())
        lines.append(f"{indent}client_source: {sources or 'none'}")
    elif "ok" in counts:
        lines.append(f"{indent}ok={counts['ok']}")
    else:
        lines.append(f"{indent}cached_rows={counts['cached_rows']} rows_changed={counts['rows_changed']} "
                     f"panel_key=false: {counts['panel_key_false']}")
    return lines


def render(result, directory):
    lines = [f"Picker trace ({result['event']}): {result['records']} records from {directory}"]
    if not result["records"]:
        flag = "RowFadeProbe" if result["event"] == "row_fade" else "Trace"
        lines.append(f"No records. Enable with: defaults write dev.interdimux.picker {flag} -bool YES")
        return "\n".join(lines)
    lines.append("Builds: " + ", ".join(result["builds"]))
    lines.append("")
    lines.append(f"All records (n={result['all']['n']})")
    lines.extend(table(result["all"]))
    if "helper_open_by_build" in result:
        lines.append("  helper.total is left out across builds (its meaning changed); helper.open per build:")
        for build, stage in result["helper_open_by_build"].items():
            text = "no samples" if stage is None else \
                f"n={stage['n']} p50={format_value(stage['p50'])} p95={format_value(stage['p95'])}"
            lines.append(f"    {build:<20} {text}")
    if "client_snapshot_by_connection" in result:
        lines.append("  helper.client_snapshot per connection:")
        for name, stage in result["client_snapshot_by_connection"].items():
            text = "no samples" if stage is None else \
                f"n={stage['n']} p50={format_value(stage['p50'])} p95={format_value(stage['p95'])}"
            lines.append(f"    {name:<20} {text}")
    for group in result["groups"]:
        lines.append("")
        lines.append(" · ".join(group[key] for key in group_keys(result["event"])) + f" (n={group['n']})")
        lines.extend(table(group))
    return "\n".join(lines)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--dir", type=Path, default=DEFAULT_DIRECTORY, help="trace directory (default: %(default)s)")
    parser.add_argument("--last", type=int, default=200, help="records to summarise (default: %(default)s)")
    parser.add_argument("--event", default="open", help="record kind (default: %(default)s)")
    parser.add_argument("--json", action="store_true", help="print the summary as JSON")
    args = parser.parse_args(argv)
    if args.last < 1:
        parser.error("--last must be positive")
    result = report(read_records(args.dir, args.event), args.last, args.event)
    if args.json:
        json.dump(result, sys.stdout, indent=2, sort_keys=False)
        sys.stdout.write("\n")
    else:
        print(render(result, args.dir))
    return 0


if __name__ == "__main__":
    sys.exit(main())

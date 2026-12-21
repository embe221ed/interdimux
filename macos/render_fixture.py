#!/usr/bin/env python3
"""Render actual picker views to PNG without opening or activating a window."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile


def search_examples(helper, fixture, directory):
    """Keep the original render cases intact and ask Nucleo for the search examples."""
    sys.dont_write_bytecode = True
    from benchmark import Protocol, stop_owned

    sample = json.loads(fixture.read_text())
    rows = list(sample["rows"])
    # Extend only the bundled demo. A custom fixture must never acquire
    # unrelated rows or have its IDs/metadata rewritten.
    if fixture == Path(__file__).resolve().parent / "Tests/fixtures/projects.json":
        rows.extend([
            {"id": "session:docs", "kind": "session", "title": "Docs", "host": "studio-mac"},
            {"id": "window:publish-docs", "parent_id": "session:docs", "kind": "window", "title": "Publish docs",
             "host": "studio-mac", "combined": True, "detail": "nvim", "path": "~/projects/docs"},
            {"id": "window:api-tests", "parent_id": "session:work", "kind": "window", "title": "API tests",
             "combined": True, "detail": "cargo test", "path": "~/projects/interdimux/api/tests"},
            {"id": "window:preview", "parent_id": "session:studio", "kind": "window", "title": "👩🏽‍💻 東京 preview",
             "combined": True, "detail": "pnpm dev", "path": "~/studio/design-system"},
        ])
    catalog = directory / "catalog.json"
    catalog.write_text(json.dumps({"rows": rows}, ensure_ascii=False))
    originals = {row["id"]: row for row in rows}
    searches = {}
    env = {"HOME": str(directory), "PATH": "/usr/bin:/bin", "INTERDIMUX_REX_BIN": str(directory / "no-rex")}
    process = subprocess.Popen([str(helper), "macos-serve", "--fixture", str(catalog)],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               env=env, bufsize=0, start_new_session=True)
    try:
        protocol = Protocol(process)
        protocol.request("open", context={})
        for name, query, scope, field in [
            ("quick-jump", "pblsh", "all", "all"),
            ("match-path", "api", "window", "path"),
            ("match-unicode", "東京", "all", "all"),
        ]:
            result, _ = protocol.request("query", query=query, scope=scope, search_field=field, allow_create=False)
            if not result["rows"]:
                continue
            # Fixture mode omits host routes and combined-tab state. Restore
            # only those display hints, preserving helper order, dim parents,
            # preferred selection and all field-specific UTF-16 match spans.
            for row in result["rows"]:
                original = originals[row["id"]]
                for key in ("host", "combined", "stale"):
                    if key in original:
                        row[key] = original[key]
            searches[name] = result
        process.stdin.close()
        if process.wait(timeout=5):
            raise RuntimeError("The fixture helper exited unsuccessfully")
    finally:
        stop_owned(process)
        process.stdin.close()
        process.stdout.close()
    rendered = directory / "render.json"
    rendered.write_text(json.dumps({"rows": sample["rows"], "searches": searches}, ensure_ascii=False))
    return rendered


def main():
    if sys.platform != "darwin":
        raise SystemExit("Native fixture rendering requires macOS.")
    root = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fixture", type=Path, default=root / "Tests/fixtures/projects.json")
    parser.add_argument("--helper", type=Path, help="imux helper for dark and light fuzzy search examples (fixture mode only)")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="interdimux-render-fixture-") as directory:
        binary = Path(directory) / "render-fixture"
        fixture = args.fixture.resolve()
        if args.helper:
            fixture = search_examples(args.helper.resolve(), fixture, Path(directory))
        sources = ["Backend.swift", "TreeLayout.swift", "PickerNavigation.swift", "PickerView.swift", "PickerPreviewView.swift"]
        subprocess.run([
            "xcrun", "swiftc", *[str(root / "Sources" / source) for source in sources],
            str(root / "Tests/RenderFixture.swift"), "-framework", "AppKit", "-o", str(binary)
        ], check=True)
        subprocess.run([str(binary), str(fixture), str(args.output.resolve())], check=True, timeout=30)


if __name__ == "__main__":
    main()

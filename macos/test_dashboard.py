#!/usr/bin/env python3
"""Check native dashboard behavior and optionally render offscreen fixture PNGs."""
import argparse
from pathlib import Path
import subprocess
import tempfile


def main():
    root = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--capture", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="interdimux-dashboard-tests-") as directory:
        binary = Path(directory) / "dashboard-tests"
        sources = [root / "Sources" / name for name in (
            "Backend.swift", "TreeLayout.swift", "PickerNavigation.swift", "PickerView.swift",
            "PickerPreviewView.swift", "DashboardModel.swift", "DashboardView.swift",
        )]
        subprocess.run(["xcrun", "swiftc", *map(str, sources), str(root / "Tests/DashboardTests.swift"),
                        "-framework", "AppKit", "-o", str(binary)], check=True)
        subprocess.run([str(binary), *([str(args.capture.resolve())] if args.capture else [])], check=True, timeout=20)


if __name__ == "__main__":
    main()

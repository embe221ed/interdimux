#!/usr/bin/env python3
"""Exercise and optionally capture native Health, Jobs and Schedule without a Rex server."""
import argparse
from pathlib import Path
import subprocess
import tempfile


def main():
    root = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--capture", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="interdimux-tools-") as directory:
        binary = Path(directory) / "dashboard-tools-tests"
        names = ["Backend.swift", "TreeLayout.swift", "PickerNavigation.swift", "PickerView.swift",
                 "PickerPreviewView.swift", "DashboardTools.swift"]
        subprocess.run(["xcrun", "swiftc", *[str(root / "Sources" / name) for name in names],
                        str(root / "Tests/DashboardToolsTests.swift"), "-framework", "AppKit",
                        "-o", str(binary)], check=True)
        subprocess.run([str(binary)] + ([str(args.capture.resolve())] if args.capture else []),
                       check=True, timeout=30)


if __name__ == "__main__":
    main()

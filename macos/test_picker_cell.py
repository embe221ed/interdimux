#!/usr/bin/env python3
"""Check native row reuse without opening an application window."""
from pathlib import Path
import subprocess
import sys
import tempfile


def main():
    if sys.platform != "darwin":
        raise SystemExit("Swift picker cell checks require macOS.")
    root = Path(__file__).resolve().parent
    with tempfile.TemporaryDirectory(prefix="interdimux-cell-tests-") as directory:
        binary = Path(directory) / "cell-tests"
        sources = ["Backend.swift", "TreeLayout.swift", "PickerView.swift", "PickerPreviewView.swift"]
        subprocess.run([
            "xcrun", "swiftc", *[str(root / "Sources" / source) for source in sources],
            str(root / "Tests/PickerCellTests.swift"), "-framework", "AppKit", "-o", str(binary)
        ], check=True)
        # Bound hangs across the entire AppKit run, including table layout
        # and repeated bitmap renders on a busy runner.
        subprocess.run([str(binary)], check=True, timeout=30)


if __name__ == "__main__":
    main()

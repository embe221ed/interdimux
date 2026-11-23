#!/usr/bin/env python3
"""Check the shared trigger parser and the resident picker's socket listener.

Compiles PickerTrigger.swift alone (Foundation and Darwin, no AppKit). Every
socket lives in a fresh short directory under /tmp; nothing touches ~/Library.

Then runs the real listener against the real `imux macos-poke` (a debug build,
the only kind that honours INTERDIMUX_POKE_OPEN), so the two implementations of
the socket path, the line and the ack are checked against each other. The
sender's fallback runs a recording stub, never /usr/bin/open.
"""
import json
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

OPEN_URL = "interdimux-picker://open?client_id=client%3Aapp&session_id=s&origin=key&press=5ca1-1&lua_ms=0.42"
LATE_URL = "interdimux-picker://dashboard?client_id=client%3Aapp&origin=key&press=5ca1-2"


def debug_imux(macos):
    """Builds and returns a debug `imux`, or None without cargo."""
    cargo = shutil.which("cargo")
    if cargo is None:
        return None
    completed = subprocess.run([
        cargo, "build", "--quiet", "--locked", "--features", "macos-picker", "--bin", "imux",
        "--message-format=json-render-diagnostics", "--manifest-path", str(macos.parent / "rust/Cargo.toml"),
    ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if completed.returncode != 0:
        sys.stderr.write(completed.stderr)
        raise SystemExit("cargo could not build a debug imux")
    for line in completed.stdout.splitlines():
        message = json.loads(line)
        if (message.get("reason") == "compiler-artifact" and message.get("target", {}).get("name") == "imux"
                and message.get("executable")):
            # Without debug assertions the stub is ignored and the fallback
            # would run the real open: never use such a build here.
            assert message["profile"]["debug_assertions"] is True, "the imux build has no debug assertions"
            return message["executable"]
    raise AssertionError("cargo built no imux executable")


def deliveries(path, count, timeout=5.0):
    """The listener's delivery records once there are `count`, then settles."""
    end = time.monotonic() + timeout
    while True:
        records = [json.loads(line) for line in path.read_text().splitlines()]
        if len(records) >= count or time.monotonic() > end:
            break
        time.sleep(0.02)
    time.sleep(0.3)
    return [json.loads(line) for line in path.read_text().splitlines()]


def cross_check(listener_binary, imux):
    # A short root: the socket path must fit in sun_path's 103 bytes.
    with tempfile.TemporaryDirectory(prefix="imux-x-", dir="/tmp") as directory:
        root = Path(directory)
        home = root / "h"
        (home / "Library/Application Support").mkdir(parents=True)
        bundle = root / "B.app"
        bundle.mkdir()
        stub, record, delivered = root / "open", root / "argv", root / "deliveries"
        stub.write_text('#!/bin/sh\nfor arg in "$@"; do printf \'%s\\n\' "$arg"; done > "$POKE_RECORD"\n')
        stub.chmod(0o755)
        environment = {"HOME": str(home), "PATH": "/usr/bin:/bin",
                       "INTERDIMUX_POKE_OPEN": str(stub), "POKE_RECORD": str(record)}

        def poke(url):
            started = time.monotonic()
            completed = subprocess.run([imux, "macos-poke", str(bundle), url], env=environment,
                                       capture_output=True, text=True, timeout=30)
            return completed, time.monotonic() - started

        listener = subprocess.Popen([listener_binary, "--listen", str(home), str(bundle), str(delivered)],
                                    stdout=subprocess.PIPE, text=True)
        socket_path = None
        try:
            ready, _, _ = select.select([listener.stdout], [], [], 10)
            assert ready, "the listener did not start"
            socket_path = Path(listener.stdout.readline().strip())
            assert socket_path.is_socket() and str(socket_path).startswith(str(home)), socket_path

            # A warm press: acked over the socket, so open never starts.
            completed, _ = poke(OPEN_URL)
            assert completed.returncode == 0, completed
            assert not record.exists(), "an acked press started open: " + record.read_text()
            assert deliveries(delivered, 1) == [{"context": {"client_id": "client:app", "session_id": "s"},
                                                 "host": "open", "press": "5ca1-1", "transport": "socket"}]

            # A stopped picker: the sender falls back to open after its 500 ms
            # deadline; once resumed, the picker gets the line exactly once.
            os.kill(listener.pid, signal.SIGSTOP)
            try:
                completed, elapsed = poke(LATE_URL)
                assert completed.returncode == 0, completed
                assert record.read_text().splitlines() == ["-g", "-a", str(bundle), LATE_URL], record.read_text()
                assert elapsed >= 0.45, f"fell back after {elapsed:.3f} s, before the 500 ms deadline"
                assert len(deliveries(delivered, 2, timeout=0)) == 1, "a stopped listener delivered"
            finally:
                os.kill(listener.pid, signal.SIGCONT)
            late = deliveries(delivered, 2)
            assert len(late) == 2 and late[1] == {"context": {"client_id": "client:app"}, "host": "dashboard",
                                                  "press": "5ca1-2", "transport": "socket"}, late
        finally:
            listener.terminate()
            listener.wait(timeout=10)
        assert listener.returncode == 0, f"the listener exited {listener.returncode}"
        assert socket_path is not None and not socket_path.exists(), "the stopped listener left its socket"


def main():
    if sys.platform != "darwin":
        raise SystemExit("Swift trigger checks require macOS.")
    root = Path(__file__).resolve().parent
    with tempfile.TemporaryDirectory(prefix="interdimux-trigger-tests-") as directory:
        binary = Path(directory) / "trigger-tests"
        subprocess.run([
            "xcrun", "swiftc", str(root / "Sources/PickerTrigger.swift"),
            str(root / "Tests/TriggerTests.swift"), "-o", str(binary),
        ], check=True)
        subprocess.run([str(binary)], check=True, timeout=60)
        imux = debug_imux(root)
        if imux is None:
            print("Skipped the listener and sender run: no cargo to build a debug imux")
            return
        cross_check(str(binary), imux)
        print("Listener and sender checks passed: the real imux macos-poke reaches the real listener (same path, "
              "line and ack, no open), and a stopped listener gets a late line once after open ran")


if __name__ == "__main__":
    main()

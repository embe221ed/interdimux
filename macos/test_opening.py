#!/usr/bin/env python3
"""Exercise the real opening controller offscreen with a local transport stub."""
from pathlib import Path
import subprocess
import sys
import tempfile


BACKEND = '''
final class PickerBackend {
    var onMessage: (([String: Any]) -> Void)?
    var onFailure: ((String, Int?) -> Void)?
    var serial = 0
    var connection = 0
    var requests: [(type: String, fields: [String: Any])] = []
    var isRunning = true
    var lastSentNS: UInt64 = 0
    var stops = 0
    func start() throws {}
    @discardableResult func send(_ type: String, fields: [String: Any] = [:]) -> Int {
        requests.append((type: type, fields: fields))
        serial += 1
        lastSentNS = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        return serial
    }
    func stop() { stops += 1 }
}
'''


def run(controller_source=None):
    if sys.platform != "darwin":
        raise SystemExit("Swift opening checks require macOS.")
    root = Path(__file__).resolve().parent
    source = controller_source if controller_source is not None else (root / "Sources/main.swift").read_text()
    marker = "\n// Native process entry point."
    assert marker in source
    # Compile the actual controller's open/receive/table paths. Expose its state
    # to this test and suppress window presentation; never send system events.
    # Each suppressed presentation is counted (testPanelPresentations, declared
    # in OpeningTests.swift), so a test can prove nothing asked to show the panel.
    source = source.split(marker, 1)[0].replace("private ", "")
    present = "panel.makeKeyAndOrderFront(nil)"
    assert source.count(present) == 2, source.count(present)
    source = source.replace(present, "panel.orderOut(nil); testPanelPresentations += 1")
    # Effects outside this process: no test may activate the running Rex app,
    # ask macOS for an Automation decision, or speak through VoiceOver. Tests
    # that check these calls inject their own closures. A client lookup sends
    # Rex an action (M-796), so the harness never runs the real one.
    for real, inert in (("= PickerApplication.activateRex\n", "= { _ in }\n"),
                        ("= PickerApplication.postAnnouncement\n", "= { _ in }\n"),
                        ("= RemoteSessionAutomation.permissionReady\n", "= { _, _ in false }\n"),
                        ("= RemoteSessionAutomation.lookup\n",
                         "= { _, _, _ in [\"error\": \"No Apple Events in tests\"] }\n")):
        assert source.count(real) == 1, real
        source = source.replace(real, inert)
    item_source = (root / "Sources/Backend.swift").read_text().split("/// One local process", 1)[0]
    with tempfile.TemporaryDirectory(prefix="interdimux-opening-tests-") as directory:
        work = Path(directory)
        controller = work / "Controller.swift"
        controller.write_text(source)
        backend = work / "Backend.swift"
        backend.write_text(item_source + BACKEND)
        sources = [path for path in sorted((root / "Sources").glob("*.swift"))
                   if path.name not in ("main.swift", "Backend.swift")]
        binary = work / "opening-tests"
        subprocess.run(["xcrun", "swiftc", str(controller), str(backend),
                        *map(str, sources), str(root / "Tests/OpeningTests.swift"),
                        "-framework", "AppKit", "-o", str(binary)], check=True)
        # About 15 s on a loaded Mac before M-795 added its checks; the bound only catches a hang.
        result = subprocess.run([str(binary)], timeout=60, stdout=subprocess.PIPE, text=True)
        sys.stdout.write(result.stdout)
        if result.returncode != 0:
            raise SystemExit(result.returncode)
        # A stray NSApp.terminate (say, Cmd+Q quitting again) would exit 0
        # early: every suite must have reported, the last one included.
        for passed in ("Prewarm checks passed", "Row fade checks passed", "Opening checks passed"):
            assert passed in result.stdout, "the opening checks ended before: " + passed


if __name__ == "__main__":
    run()

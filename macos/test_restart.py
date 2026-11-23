#!/usr/bin/env python3
"""Check restart.sh's same-bundle guard on synthetic process tables (M-809).

Never runs a real `ps`, `kill` or `open`. Every `stop`, and every build.sh
run, sets INTERDIMUX_PS_OUTPUT, which replaces `ps` and forces `stop` into
dry-run. A `ps` on PATH that fails loudly catches any call that bypassed the
seam. The one live process named in a table is a `sleep` this test starts, in
a bundle without the `prewarm` marker, so even a broken guard could only stop
that sleep and could never run `open`. The locale check runs `find` alone
(which never signals) against a `ps` shim on PATH. build.sh runs from a copy
in a temporary directory with cargo, xcrun, plutil and uname stubbed, and the
picker pid it names cannot exist.
"""
import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest

MACOS = Path(__file__).resolve().parent
SCRIPT = MACOS / "restart.sh"
OWNER = "/opt/tools/interdimux/macos/build/Interdimux Picker.app/Contents/MacOS/InterdimuxPicker"
STARTED = "Thu Nov 19 12:07:30 2026"


class RestartGuardTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="interdimux-restart-")
        self.addCleanup(temporary.cleanup)
        # Canonical, as `cd -P` resolves it (macOS temp paths are symlinks).
        self.root = Path(os.path.realpath(temporary.name))
        self.app = self.bundle("build/Interdimux Picker.app", marker=True)
        self.exe = str(self.app / "Contents/MacOS/InterdimuxPicker")
        self.shims = self.root / "bin"
        self.shims.mkdir()
        self.real_ps = self.root / "real-ps-called"
        shim = self.shims / "ps"
        shim.write_text(f"#!/bin/sh\ntouch {shlex.quote(str(self.real_ps))}\nexit 97\n")
        shim.chmod(0o700)

    def tearDown(self):
        self.assertFalse(self.real_ps.exists(), "restart.sh ran ps despite INTERDIMUX_PS_OUTPUT")

    def bundle(self, relative, marker):
        app = self.root / relative
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/Resources").mkdir(parents=True)
        if marker:
            (app / "Contents/Resources/prewarm").touch()
        return app

    def table(self, lines, name="ps.txt"):
        path = self.root / name
        path.write_text("".join(line + "\n" for line in lines))
        return path

    def run_script(self, args, table, stdin=""):
        env = dict(os.environ, INTERDIMUX_PS_OUTPUT=str(table), PATH=str(self.shims) + os.pathsep + "/usr/bin:/bin")
        return subprocess.run(["bash", str(SCRIPT), *args], input=stdin, env=env, text=True,
                              capture_output=True, timeout=30)

    def find(self, table, app=None):
        result = self.run_script(["find", str(app or self.app)], table)
        self.assertEqual(result.returncode, 0, result.stderr)
        return [line.split("\t") for line in result.stdout.splitlines()]

    def stop(self, found, table, dry_run=True, app=None):
        args = ["stop", str(app or self.app)] + (["--dry-run"] if dry_run else [])
        result = self.run_script(args, table, "".join(f"{pid}\t{started}\n" for pid, started in found))
        self.assertEqual(result.returncode, 0, result.stderr)
        commands = []
        for line in result.stdout.splitlines():
            self.assertTrue(line.startswith("would run: "), line)
            commands.append(shlex.split(line[len("would run: "):]))
        return commands

    def prewarm(self, app=None):
        return ["/usr/bin/open", "-g", "-a", str(app or self.app), "interdimux-picker://prewarm", "--args", "--prewarm"]

    def test_find_selects_only_this_bundles_resident_picker(self):
        exe = self.exe
        previous = self.root / "build/.bundle.abc/previous.app/Contents/MacOS/InterdimuxPicker"
        table = self.table([
            "  PID STARTED COMMAND",
            "",
            f"  101 {STARTED}     {exe}",
            f"  102 Thu Nov 19 12:07:31 2026     {exe} --prewarm",
            f"  103 Thu Nov 19 12:07:32 2026     {exe} --dashboard",
            # Odd whitespace in the pid and lstart columns, and after the command.
            f"\t 104   Thu  Nov  9 02:07:30   2026 \t  {exe}   \t",
            # The same executable doing other jobs: Apple Event senders, benchmarks, fixtures, captures.
            f"  201 {STARTED} {exe} --show-remote-session 123 macos:1:2 host session",
            f"  202 {STARTED} {exe} --prepare-remote-client 7415 birth host session",
            f"  203 {STARTED} {exe} --identify-remote-client 7415 birth host session",
            f"  204 {STARTED} {exe} --remote-session-catalog 123 birth",
            f"  205 {STARTED} {exe} --benchmark-open-output /tmp/x.json",
            f"  206 {STARTED} {exe} --benchmark-open-output /tmp/x.json --dashboard",
            f"  207 {STARTED} {exe} --fixture f.json --capture x.png",
            f"  208 {STARTED} {exe} --benchmark-output /tmp/y.json",
            f"  209 {STARTED} {exe} --prewarm --dashboard",
            f"  210 {STARTED} {exe} --prewarmed",
            # Other paths: the owner's checkout, a lookalike suffix, the swapped-out
            # bundle, the bundle's own helper, and a picker one directory away.
            f"  301 {STARTED} {OWNER}",
            f"  302 {STARTED} {OWNER} --prewarm",
            f"  303 {STARTED} {exe}-old",
            f"  304 {STARTED} {previous}",
            f"  305 {STARTED} {self.app}/Contents/Helpers/imux macos-serve",
            f"  306 {STARTED} /other{exe}",
            f"  307 {STARTED} {exe[:-1]}",
            f"  308 {STARTED} x{exe}",
        ])
        self.assertEqual(self.find(table), [
            ["101", STARTED], ["102", "Thu Nov 19 12:07:31 2026"], ["103", "Thu Nov 19 12:07:32 2026"],
            ["104", "Thu Nov 9 02:07:30 2026"],
        ])

    def test_find_canonicalises_the_bundle_and_accepts_a_missing_one(self):
        table = self.table([f"  101 {STARTED} {self.exe}"])
        (self.root / "link").symlink_to(self.root / "build", target_is_directory=True)
        self.assertEqual(self.find(table, self.root / "link/Interdimux Picker.app"), [["101", STARTED]])
        # A first build has no bundle yet: nothing is found and find succeeds.
        self.assertEqual(self.find(table, self.root / "missing/Interdimux Picker.app"), [])

    def test_stop_kills_only_pickers_that_still_match_then_prewarms(self):
        found = [["101", STARTED], ["102", STARTED], ["103", STARTED], ["104", STARTED]]
        table = self.table([
            f"  101 {STARTED} {self.exe}",
            # Pid reuse: the same pid with another start time.
            f"  102 Thu Nov 19 13:00:00 2026 {self.exe}",
            # The pid now runs the executable for another job.
            f"  103 {STARTED} {self.exe} --benchmark-open-output /tmp/x.json",
            # 104 has exited.
        ])
        self.assertEqual(self.stop(found, table), [["kill", "-TERM", "101"], self.prewarm()])

    def test_no_stopped_picker_means_no_prewarm(self):
        table = self.table([f"  101 Thu Nov 19 13:00:00 2026 {self.exe}"])
        self.assertEqual(self.stop([["101", STARTED]], table), [])
        self.assertEqual(self.stop([], table), [])
        # Malformed input lines are ignored.
        result = self.run_script(["stop", str(self.app), "--dry-run"], table, "x\tThu\n101\n\n")
        self.assertEqual((result.returncode, result.stdout), (0, ""), result.stderr)

    def test_missing_marker_means_no_prewarm(self):
        old = self.bundle("old/Interdimux Picker.app", marker=False)
        exe = old / "Contents/MacOS/InterdimuxPicker"
        table = self.table([f"  101 {STARTED} {exe}"])
        self.assertEqual(self.stop([["101", STARTED]], table, app=old), [["kill", "-TERM", "101"]])

    def test_the_seam_forces_dry_run_even_for_a_live_process(self):
        # A fake picker: a live process this test owns, in a bundle without the marker.
        fake = self.bundle("fake/Interdimux Picker.app", marker=False)
        sleeper = subprocess.Popen(["sleep", "30"])
        self.addCleanup(sleeper.wait)
        self.addCleanup(sleeper.kill)
        table = self.table([f"  {sleeper.pid} {STARTED} {fake}/Contents/MacOS/InterdimuxPicker"])
        self.assertEqual(self.stop([[str(sleeper.pid), STARTED]], table, dry_run=False, app=fake),
                         [["kill", "-TERM", str(sleeper.pid)]])
        self.assertIsNone(sleeper.poll(), "restart.sh signalled a real process under INTERDIMUX_PS_OUTPUT")
        # With the marker it prints the prewarm too, and runs nothing. The pid is
        # not a valid one, so even a broken guard would stop nothing and prewarm nothing.
        table = self.table([f"  4000000 {STARTED} {self.exe}"])
        self.assertEqual(self.stop([["4000000", STARTED]], table, dry_run=False),
                         [["kill", "-TERM", "4000000"], self.prewarm()])

    def test_usage_errors(self):
        table = self.table([])
        for args in ([], ["find"], ["find", str(self.app), "extra"], ["stop", str(self.app), "--force"], ["kill", "x"]):
            result = self.run_script(args, table)
            self.assertEqual(result.returncode, 2, args)
            self.assertIn("usage:", result.stderr)
        result = self.run_script(["stop", str(self.root / "missing.app"), "--dry-run"], table, f"101\t{STARTED}\n")
        self.assertEqual((result.returncode, result.stdout), (1, ""), result.stderr)

    def test_the_script_never_escalates(self):
        source = SCRIPT.read_text()
        for forbidden in ("KILL", "kill -9", "-SIGKILL", "pkill", "killall"):
            self.assertNotIn(forbidden, source)

    def test_find_reads_the_process_table_in_the_c_locale(self):
        # lstart follows the locale (four words in ja_JP), which would shift the
        # command field. A ps shim answers in the locale it was given; only
        # `find` runs, so nothing can be signalled.
        shims = self.root / "locale-bin"
        shims.mkdir()
        log = self.root / "ps-environment"
        shim = shims / "ps"
        shim.write_text("#!/bin/sh\n"
                        f"printf '%s|%s\\n' \"${{LC_ALL-unset}}\" \"$*\" > {shlex.quote(str(log))}\n"
                        "if [ \"${LC_ALL-}\" = C ]; then started='Mon Nov 23 21:22:13 2026'; "
                        "else started='\u6708 11/23 21:22:13 2026'; fi\n"
                        f"printf '  101 %s %s\\n' \"$started\" {shlex.quote(self.exe)}\n", encoding="utf-8")
        shim.chmod(0o700)
        env = {key: value for key, value in os.environ.items() if key != "INTERDIMUX_PS_OUTPUT"}
        env.update(PATH=str(shims) + os.pathsep + "/usr/bin:/bin", LANG="ja_JP.UTF-8", LC_ALL="ja_JP.UTF-8")
        result = subprocess.run(["bash", str(SCRIPT), "find", str(self.app)], env=env, text=True,
                                capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(log.read_text(encoding="utf-8"), "C|-axww -o pid=,lstart=,args=\n")
        self.assertEqual(result.stdout, "101\tMon Nov 23 21:22:13 2026\n")

    def test_build_restarts_only_when_asked(self):
        # The real build.sh and restart.sh, copied with stubbed compilers. The
        # seam's table names this copy's picker under a pid that cannot exist.
        source = self.root / "checkout"
        macos = source / "macos"
        (macos / "Sources").mkdir(parents=True)
        for name in ("build.sh", "restart.sh"):
            (macos / name).write_text((MACOS / name).read_text())
        (macos / "Info.plist").write_text("stub plist\n")
        (macos / "Sources/main.swift").write_text("// stubbed Swift build\n")
        tools = {
            "uname": '#!/bin/sh\nif [ "$1" = -s ]; then echo Darwin; else /usr/bin/uname "$@"; fi\n',
            "cargo": '#!/bin/sh\nif [ "$1" = --version ]; then echo "cargo 1.0.0"; echo "host: aarch64-apple-darwin"; exit 0; fi\n'
                     'while [ "$#" -gt 0 ]; do\n  case $1 in --target) host=$2; shift ;; --target-dir) dir=$2; shift ;; esac\n'
                     '  shift\ndone\nmkdir -p "$dir/$host/release"\nprintf "#!/bin/sh\\nexit 0\\n" > "$dir/$host/release/imux"\n'
                     'chmod +x "$dir/$host/release/imux"\n',
            "xcrun": '#!/bin/sh\nwhile [ "$#" -gt 0 ]; do\n'
                     '  if [ "$1" = -o ]; then shift; printf "#!/bin/sh\\nexit 0\\n" > "$1"; chmod +x "$1"; exit; fi\n'
                     '  shift\ndone\nexit 1\n',
            "plutil": "#!/bin/sh\nexit 0\n",
        }
        for name, text in tools.items():
            (self.shims / name).write_text(text)
            (self.shims / name).chmod(0o700)
        app = macos / "build/Interdimux Picker.app"
        table = self.table([f"  4000000 {STARTED} {app}/Contents/MacOS/InterdimuxPicker"])

        def build(*args, **extra):
            env = {key: value for key, value in os.environ.items() if key != "INTERDIMUX_NO_RESTART"}
            env.update(INTERDIMUX_PS_OUTPUT=str(table), PATH=str(self.shims) + os.pathsep + "/usr/bin:/bin", **extra)
            result = subprocess.run(["bash", str(macos / "build.sh"), *args], env=env, text=True,
                                    capture_output=True, timeout=60)
            commands = [shlex.split(line[len("would run: "):]) for line in result.stdout.splitlines()
                        if line.startswith("would run: ")]
            return result, commands

        # A first build: no bundle yet, so nothing runs from it.
        result, commands = build()
        self.assertEqual((result.returncode, commands), (0, []), result.stdout + result.stderr)
        self.assertTrue((app / "Contents/Resources/prewarm").is_file())
        # A rebuild finds the picker before the swap and stops it after, then prewarms.
        result, commands = build()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(commands, [["kill", "-TERM", "4000000"], self.prewarm(app)])
        self.assertLess(result.stdout.index("Built "), result.stdout.index("would run: "))
        # Either opt-out only builds.
        for args, extra in ((["--no-restart"], {}), ([], {"INTERDIMUX_NO_RESTART": "1"})):
            result, commands = build(*args, **extra)
            self.assertEqual((result.returncode, commands), (0, []), (args, extra, result.stdout + result.stderr))
            self.assertIn("Built ", result.stdout)
        result, commands = build("--restart")
        self.assertEqual((result.returncode, commands), (2, []), result.stdout + result.stderr)
        self.assertIn("usage: build.sh [--no-restart]", result.stderr)

    def test_build_finds_before_the_swap_and_stops_after_it(self):
        lines = (MACOS / "build.sh").read_text().splitlines()

        def index(needle):
            matches = [number for number, line in enumerate(lines) if needle in line and not line.lstrip().startswith("#")]
            self.assertEqual(len(matches), 1, needle)
            return matches[0]

        self.assertLess(index('restart.sh" find "$app"'), index('mv "$bundle" "$app"'))
        self.assertLess(index('mv "$bundle" "$app"'), index('restart.sh" stop "$app"'))
        self.assertLess(index('touch "$bundle/Contents/Resources/prewarm"'), index('mv "$bundle" "$app"'))
        index("--no-restart) restart=0")
        index("INTERDIMUX_NO_RESTART")


if __name__ == "__main__":
    if sys.platform != "darwin":
        raise SystemExit("restart.sh checks require macOS.")
    unittest.main(verbosity=1)

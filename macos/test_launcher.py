#!/usr/bin/env python3
"""Launcher checks with synthetic clients and mocked processes; never opens UI."""
import contextlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

SOURCE = (Path(__file__).parent / "open.sh").read_text().split("<<'PY'\n", 1)[1].rsplit("\nPY", 1)[0]
CODE = compile(SOURCE, "open.sh embedded Python", "exec")


def app(client_id="client:local"):
    return {"client_id": client_id, "info": {"platform": "macos"},
            "principal": {"kind": "peer", "transport": "unix"}}


class LauncherTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="interdimux launch '")
        self.addCleanup(self.temp.cleanup)
        self.macos = Path(self.temp.name) / "macos"
        self.macos.mkdir()

    def launch(self, args=(), clients=None, env=None, platform="darwin", endpoint="unix:///default.sock"):
        output, errors = io.StringIO(), io.StringIO()
        def reply(command, **options):
            if command[-2:] == ["whoami", "--json"]:
                # The full pane ID determines its live location, even when
                # the inherited session still names the source of a transfer.
                locations = {
                    "block:mine": ("session:mine", "window:mine"),
                    "block:other": ("session:other", "window:other"),
                    "block:tab2": ("session:mine", "window:tab2"),
                    "block:detached": ("session:mine", None),
                }
                sid, bid = (options["env"].get(key) for key in ("REX_SESSION", "REX_BLOCK"))
                session, window = locations.get(bid, (sid, None))
                return json.dumps({"endpoint": endpoint, "session_id": session,
                                   "block_id": bid if bid in locations else None, "window_id": window})
            return json.dumps({"clients": clients if clients is not None else [app()]})

        with patch.object(sys, "argv", ["open.sh", str(self.macos), *args]), \
                patch.object(sys, "platform", platform), \
                patch.dict(os.environ, env or {}, clear=True), \
                patch("shutil.which", return_value="/fake/rex"), \
                patch("subprocess.check_output", side_effect=reply) as query, \
                patch("subprocess.run") as run, \
                contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
            status = 0
            try:
                exec(CODE, {})
            except SystemExit as error:
                status = error.code
            return status, output.getvalue(), errors.getvalue(), query.call_args_list, run.call_args_list

    def built(self):
        bundle = self.macos / "build/Interdimux Picker.app/Contents"
        for name in ("MacOS/InterdimuxPicker", "Helpers/imux", "Resources/build-stamp"):
            path = bundle / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.touch()
        return bundle

    def test_context_is_url_encoded_without_shell_interpolation(self):
        hostile = "session:a & b/é?$(touch nope)#fragment"
        status, out, _, _, calls = self.launch(["--client", "client:local", "--session", hostile, "--window", "window:+", "--block", "block:[]", "--print-url"])
        self.assertEqual(status, 0)
        self.assertEqual(parse_qs(urlsplit(out.strip()).query), {"client_id": ["client:local"], "session_id": [hostile], "window_id": ["window:+"], "block_id": ["block:[]"]})
        self.assertFalse(calls)

    def test_standalone_launch_discovers_only_the_app(self):
        status, out, _, _, _ = self.launch(["--print-url"])
        self.assertEqual(status, 0)
        self.assertEqual(parse_qs(urlsplit(out.strip()).query), {"client_id": ["client:local"]})

    def test_dashboard_preserves_encoded_context_and_explicit_app(self):
        hostile = "session:a & b/é?$(touch nope)#fragment"
        status, out, _, queries, calls = self.launch(["--dashboard", "--client", "client:local",
            "--session", hostile, "--window", "window:+", "--block", "block:[]", "--print-url"])
        self.assertEqual(status, 0)
        url = urlsplit(out.strip())
        self.assertEqual(url.netloc, "dashboard")
        self.assertEqual(parse_qs(url.query), {"client_id": ["client:local"], "session_id": [hostile],
                                            "window_id": ["window:+"], "block_id": ["block:[]"]})
        self.assertEqual(len(queries), 1)
        self.assertFalse(calls)

    def test_native_tool_surfaces(self):
        for surface in ("health", "jobs"):
            status, out, _, queries, calls = self.launch(["--" + surface, "--print-url"], clients=[])
            self.assertEqual((status, out.strip(), queries, calls), (0, "interdimux-picker://" + surface, [], []))
        status, out, _, queries, calls = self.launch(["--schedule", "--print-url"])
        self.assertEqual((status, urlsplit(out.strip()).netloc, len(queries), calls), (0, "schedule", 1, []))
        self.assertNotEqual(self.launch(["--jobs", "--schedule"])[0], 0)

    def test_dashboard_launch_uses_same_bundle_and_local_guard(self):
        bundle = self.built()
        status, _, _, _, calls = self.launch(["--dashboard"])
        self.assertEqual(status, 0)
        self.assertEqual(calls[0].args[0], ["/usr/bin/open", "-g", "-a", str(bundle.parent),
                                          "interdimux-picker://dashboard?client_id=client%3Alocal"])
        remote = app(); remote["principal"]["path"] = ["remote"]
        status, _, error, _, calls = self.launch(["--dashboard"], [remote])
        self.assertEqual(status, 2)
        self.assertIn("local Rex app", error)
        self.assertFalse(calls)

    def test_ambiguous_remote_and_nonmac_clients_fail(self):
        remote = app(); remote["principal"]["path"] = ["login-server"]
        ios = app(); ios["info"]["platform"] = "ios"
        lost = app(); lost["connection_state"] = "lost"
        for clients in ([], [app(), app("client:other")], [remote], [ios], [lost]):
            with self.subTest(clients=clients):
                status, _, error, _, calls = self.launch(["--print-url"], clients)
                self.assertEqual(status, 2)
                self.assertIn("local Rex app", error)
                self.assertFalse(calls)

    def test_existing_bundle_preserves_origin_while_launching_exact_app(self):
        bundle = self.built()
        status, _, _, _, calls = self.launch()
        self.assertEqual(status, 0)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0].args[0], ["/usr/bin/open", "-g", "-a", str(bundle.parent), "interdimux-picker://open?client_id=client%3Alocal"])

    def test_missing_bundle_builds_once_before_open(self):
        status, _, _, _, calls = self.launch()
        self.assertEqual(status, 0)
        self.assertEqual(calls[0].args[0], [str(self.macos / "build.sh")])
        self.assertEqual(calls[1].args[0][0], "/usr/bin/open")

    def test_check_build_never_contacts_rex_or_opens_ui(self):
        status, _, _, queries, calls = self.launch(["--check-build"])
        self.assertEqual(status, 2)
        self.assertFalse(queries or calls)
        self.built()
        status, _, _, queries, calls = self.launch(["--check-build"])
        self.assertEqual(status, 0)
        self.assertFalse(queries or calls)

    def test_stale_sources_report_rebuild_instead_of_launching(self):
        bundle = self.built()
        source = self.macos / "Info.plist"
        source.touch()
        stamp = bundle / "Resources/build-stamp"
        os.utime(stamp, ns=(1, 1))
        status, _, error, _, calls = self.launch()
        self.assertEqual(status, 2)
        self.assertIn("bundle is stale", error)
        self.assertIn("build.sh", error)
        self.assertFalse(calls)

    def test_nonmac_and_custom_server_fail_before_rpc(self):
        for kwargs in ({"platform": "linux"}, {"env": {"REX_SERVER": "remote"}}):
            status, _, _, queries, calls = self.launch(**kwargs)
            self.assertEqual(status, 2)
            self.assertFalse(queries or calls)

    def test_local_rex_terminal_inherits_default_socket_and_pane(self):
        endpoint = "unix:///Users/test/Library/Application%20Support/rex/server.sock"
        status, out, _, queries, calls = self.launch(["--print-url"], env={
            "REX_SERVER": endpoint, "REX_SESSION": "session:mine", "REX_BLOCK": "block:mine"
        }, endpoint=endpoint)
        self.assertEqual(status, 0)
        self.assertEqual(parse_qs(urlsplit(out.strip()).query)["window_id"], ["window:mine"])
        self.assertEqual(len(queries), 2)
        self.assertNotIn("REX_SERVER", queries[0].kwargs["env"])
        self.assertFalse(calls)

    def test_other_unix_socket_fails_after_local_only_lookup(self):
        status, _, error, queries, calls = self.launch(["--dashboard"], env={"REX_SERVER": "unix:///other.sock"})
        self.assertEqual(status, 2)
        self.assertIn("default Rex server", error)
        self.assertEqual(len(queries), 1)
        self.assertNotIn("REX_SERVER", queries[0].kwargs["env"])
        self.assertFalse(calls)

    def test_block_alone_resolves_live_origin_on_the_default_server(self):
        for arguments, env in (
                ([], {"REX_BLOCK": "block:mine"}),
                (["--dashboard"], {"REX_BLOCK": "block:mine", "REX_SERVER": "unix:///default.sock"}),
                (["--block", "block:mine"], {})):
            with self.subTest(arguments=arguments):
                status, out, _, queries, calls = self.launch([*arguments, "--print-url"], env=env)
                self.assertEqual(status, 0)
                self.assertEqual(parse_qs(urlsplit(out.strip()).query), {
                    "client_id": ["client:local"], "session_id": ["session:mine"],
                    "window_id": ["window:mine"], "block_id": ["block:mine"]})
                self.assertEqual(len(queries), 2)
                self.assertEqual(queries[0].kwargs["env"], {"REX_BLOCK": "block:mine"})
                self.assertEqual(queries[1].kwargs["env"], {})
                self.assertFalse(calls)

    def test_transferred_block_replaces_only_inherited_ids(self):
        env = {"REX_SESSION": "session:mine", "REX_WINDOW": "window:mine", "REX_BLOCK": "block:other"}
        for arguments in ([], ["--block", "block:other"]):
            with self.subTest(arguments=arguments):
                status, out, _, queries, _ = self.launch([*arguments, "--print-url"], env=env)
                self.assertEqual(status, 0)
                self.assertEqual(parse_qs(urlsplit(out.strip()).query), {
                    "client_id": ["client:local"], "session_id": ["session:other"],
                    "window_id": ["window:other"], "block_id": ["block:other"]})
                self.assertNotIn("REX_WINDOW", queries[0].kwargs["env"])
        status, out, _, _, _ = self.launch(["--session", "session:mine", "--print-url"], env=env)
        self.assertEqual(status, 0)
        self.assertEqual(parse_qs(urlsplit(out.strip()).query), {
            "client_id": ["client:local"], "session_id": ["session:mine"]})
        for arguments in (["--session", "session:mine"], ["--window", "window:mine"]):
            status, _, error, _, calls = self.launch([*arguments, "--block", "block:other"], env=env)
            self.assertEqual(status, 2)
            self.assertIn("requested pane", error)
            self.assertFalse(calls)

    def test_missing_or_detached_inherited_pane_drops_stale_origin(self):
        for block in ("block:gone", "block:detached"):
            env = {"REX_SESSION": "session:mine", "REX_WINDOW": "window:mine", "REX_BLOCK": block}
            status, out, _, _, _ = self.launch(["--print-url"], env=env)
            self.assertEqual(status, 0)
            self.assertEqual(parse_qs(urlsplit(out.strip()).query), {"client_id": ["client:local"]})

    def test_explicit_origin_resolves_its_own_window(self):
        env = {"REX_SESSION": "session:mine", "REX_BLOCK": "block:mine", "REX_WINDOW": "window:mine"}
        for arguments, session, block, window in (
                (["--session", "session:other", "--block", "block:other"], "session:other", "block:other", "window:other"),
                (["--block", "block:tab2"], "session:mine", "block:tab2", "window:tab2")):
            with self.subTest(arguments=arguments):
                status, out, _, queries, _ = self.launch(["--dashboard", "--print-url", *arguments], env=env)
                self.assertEqual(status, 0)
                self.assertEqual(parse_qs(urlsplit(out.strip()).query), {
                    "client_id": ["client:local"], "session_id": [session], "window_id": [window], "block_id": [block]})
                self.assertEqual(len(queries), 2)
                self.assertNotIn("REX_WINDOW", queries[0].kwargs["env"])

    def test_partial_override_drops_unrelated_inherited_ids(self):
        env = {"REX_SESSION": "session:mine", "REX_WINDOW": "window:mine", "REX_BLOCK": "block:mine"}
        for arguments, expected in (
                (["--session", "session:other"], {"session_id": ["session:other"]}),
                (["--window", "window:other"], {"session_id": ["session:mine"], "window_id": ["window:other"]})):
            with self.subTest(arguments=arguments):
                status, out, _, queries, _ = self.launch(["--print-url", *arguments], env=env)
                self.assertEqual(status, 0)
                self.assertEqual(parse_qs(urlsplit(out.strip()).query), {"client_id": ["client:local"], **expected})
                self.assertEqual(len(queries), 1)

    def test_changed_vendored_matcher_requires_rebuild(self):
        bundle = self.built()
        source = self.macos.parent / "rust/vendor/nucleo-matcher/src/exact.rs"
        source.parent.mkdir(parents=True)
        source.write_text("// changed matcher\n")
        stamp = bundle / "Resources/build-stamp"
        newer = stamp.stat().st_mtime_ns + 1_000_000
        os.utime(source, ns=(newer, newer))
        status, _, error, queries, calls = self.launch(["--check-build"])
        self.assertEqual(status, 2)
        self.assertIn("bundle is stale", error)
        self.assertFalse(queries or calls)


if __name__ == "__main__":
    unittest.main()

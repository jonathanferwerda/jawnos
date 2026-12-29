#!/usr/bin/env python3
# tests-for: desktop/jawnos_desktop/jawn_web_shell.py desktop/jawnos_desktop/jawn_web_panel.py desktop/jawnos_desktop/bridge.py desktop/jawnos_desktop/video_wayland.py desktop/jawnos_desktop/video_native.py
"""Tests for the jawn-web desktop shell adapter (job 00000248).

Pure checks of the injected record/bridge shim, the host argv, the bridge
actions and the loopback proxy (with a fake HTTP upstream and a real bridge
POST); no Wayland, Qt or live Manager is needed.
"""

import contextlib
import http.cookiejar
import http.server
import io
import json
import os
import shutil
import sys
import tempfile
import threading
import unittest
import unittest.mock
import urllib.error
import urllib.request

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from jawnos_desktop import engine, jawn_web_shell as shell  # noqa: E402


class _FakeNative:
    def windows(self):
        return [{"id": 1, "title": "window"}]

    def action(self, window_id, action):
        return {"ok": True, "id": window_id, "action": action}

    def switch_desk(self, desk):
        return {"ok": True, "desk": desk}

    def report_page_windows(self, windows, active_desk):
        return {"ok": True, "windows": windows, "desk": active_desk}


class _FakeApps:
    def catalog(self, icon_data=None):
        return [{"id": "foot", "name": "foot"}]

    def launch(self, app_id):
        return {"ok": True, "id": app_id}


class _FakeInhibitor:
    def __init__(self):
        self.calls = []

    def inhibit(self, reason=""):
        self.calls.append(("inhibit", reason))

    def uninhibit(self):
        self.calls.append(("uninhibit", ""))


class ShellAdapterTests(unittest.TestCase):
    def test_capability_record_publishes_the_honest_floor_and_withdraws_shims(self):
        js = shell.capability_js()
        self.assertIn("window.JawnDesktop.engine", js)
        self.assertIn('"kind": "jawn-web"', js)
        self.assertIn('"rtc": false', js)
        self.assertIn('"getUserMedia": false', js)
        self.assertIn('"displayCapture": false', js)
        self.assertIn("RTCPeerConnection = undefined", js)
        self.assertIn("getUserMedia = undefined", js)
        self.assertIn("getDisplayMedia = undefined", js)
        self.assertIn("window.JawnBrowse", js)
        self.assertIn("media_state", js)
        # With every row true the shims stay installed.
        kept = shell.degrade_js({"rtc": True, "getUserMedia": True,
                                 "displayCapture": True})
        self.assertNotIn("undefined", kept)

    def test_bridge_shim_posts_to_the_token_endpoint(self):
        js = shell.bridge_shim_js("tok123")
        self.assertIn("/__jawn_bridge/tok123", js)
        self.assertIn("messageHandlers.jawnos", js)
        self.assertIn("jawnos_browse", js)
        self.assertIn("__jawnAppResult", js)
        self.assertIn("xhr.send(text)", js)

    def test_inject_head_puts_the_script_first(self):
        html = ("<!doctype html><html><head><title>x</title>"
                "<script>var a=1;</script></head><body></body></html>")
        out = shell.inject_head(html, "INJECT")
        self.assertLess(out.index("INJECT"), out.index("var a=1"))
        self.assertIn("<head>\n<script>\nINJECT\n</script>", out)
        out2 = shell.inject_head("<html><body>hi</body></html>", "INJECT")
        self.assertTrue(out2.startswith("<html>\n<script>"))
        out3 = shell.inject_head("<p>hi</p>", "INJECT")
        self.assertTrue(out3.startswith("\n<script>"))

    def test_rewrite_ws_url_tunnels_the_absolute_manager_socket(self):
        html = ("<html><body><script>var ws_url = "
                "'wss://host:45545/manager/ws?ws_token=abc';</script></body></html>")
        out = shell.rewrite_ws_url(html, "http://127.0.0.1:9999")
        self.assertIn("var ws_url = 'ws://127.0.0.1:9999/__jawn_ws/", out)
        self.assertNotIn("wss://host:45545", out)
        token = out.split("/__jawn_ws/", 1)[1].split("'", 1)[0]
        padded = token + "=" * (-len(token) % 4)
        import base64
        self.assertEqual(
            base64.urlsafe_b64decode(padded.encode()).decode(),
            "wss://host:45545/manager/ws?ws_token=abc")
        relative = "<script>var ws_url = '/manager/ws?ws_token=abc';</script>"
        self.assertEqual(shell.rewrite_ws_url(relative, "http://127.0.0.1:9999"),
                         relative)
        self.assertEqual(shell.rewrite_ws_url(html, ""), html)
        mail = ("<script>var mail_ws_url = 'wss://host:45545/mail/ws';"
                "</script>")
        mail_out = shell.rewrite_ws_url(mail, "http://127.0.0.1:9999")
        self.assertIn("var mail_ws_url = 'ws://127.0.0.1:9999/__jawn_ws/", mail_out)
        self.assertNotIn("wss://host:45545", mail_out)
        boy = "<script>var paperboy_url = 'wss://host:45545/observer/ws';</script>"
        boy_out = shell.rewrite_ws_url(boy, "http://127.0.0.1:9999")
        self.assertIn("var paperboy_url = 'ws://127.0.0.1:9999/__jawn_ws/", boy_out)
        self.assertNotIn("wss://host:45545", boy_out)
        plain = "<script>var ad_url = 'https://host:45545/a';</script>"
        self.assertEqual(shell.rewrite_ws_url(plain, "http://127.0.0.1:9999"), plain)

    def test_ws_tunnel_target_must_be_rewritten_and_same_host(self):
        # The tunnel token is unsigned base64: a crafted token must not be
        # able to point the proxy at an arbitrary host/port (SSRF) or smuggle
        # controls into the forwarded request. Manager sockets share the
        # upstream hostname but run on their own ws port, so the port differs.
        upstream = "https://host:3000"
        self.assertTrue(shell._ws_tunnel_target_ok(
            "wss://host:45545/manager/ws?x=1", upstream))
        self.assertTrue(shell._ws_tunnel_target_ok(
            "ws://host:45545/mail/ws", upstream))
        self.assertFalse(shell._ws_tunnel_target_ok(
            "wss://attacker.example:443/manager/ws", upstream))
        self.assertFalse(shell._ws_tunnel_target_ok(
            "https://host:3000/manager/ws", upstream))
        self.assertFalse(shell._ws_tunnel_target_ok(
            "wss://user@host:45545/manager/ws", upstream))
        self.assertFalse(shell._ws_tunnel_target_ok(
            "wss://host:45545/manager/ws\r\nInjected: 1", upstream))
        self.assertFalse(shell._ws_tunnel_target_ok(
            "wss://host:99999/manager/ws", upstream))
        # Only URLs actually rewritten into a served page are tunnelled.
        targets = set()
        shell.rewrite_ws_url(
            "<script>var ws_url = 'wss://host:45545/manager/ws';</script>",
            "http://127.0.0.1:9999", targets)
        self.assertEqual(targets, {"wss://host:45545/manager/ws"})
        view = shell.Shell("/bin/true", "jawnjs", upstream + "/manager")
        self.assertEqual(view._ws_tunnel_targets, set())
        view.start_proxy()
        try:
            view.injected_page(
                "<html><head></head><body><script>var ws_url = "
                "'wss://host:45545/manager/ws';</script></body></html>")
        finally:
            view.stop_proxy()
        self.assertIn("wss://host:45545/manager/ws", view._ws_tunnel_targets)

    def test_injected_page_rewrites_the_ws_socket(self):
        view = shell.Shell("/bin/true", "jawnjs", "https://host:3000/manager")
        view.local_origin = "http://127.0.0.1:1234"
        page = view.injected_page(
            "<html><head></head><body><script>var ws_url = "
            "'wss://host:45545/manager/ws?ws_token=abc';</script></body></html>")
        self.assertIn("ws://127.0.0.1:1234/__jawn_ws/", page)
        self.assertIn("window.webkit.messageHandlers.jawnos", page)
        self.assertIn("window.JawnDesktop.engine", page)

    def test_host_argv_uses_the_staged_host_and_the_local_origin(self):
        view = shell.Shell("/opt/perl/web/jawn-web", "jawnjs",
                           "https://host:3000/manager", width=900, height=600,
                           title="JawnOS")
        view.local_origin = "http://127.0.0.1:1234"
        argv = view.host_argv()
        self.assertEqual(argv[0], "/opt/perl/web/jawn-web")
        self.assertEqual(argv[1], "host")
        self.assertIn("--url", argv)
        self.assertEqual(argv[argv.index("--url") + 1],
                         "http://127.0.0.1:1234/manager")
        self.assertEqual(argv[argv.index("--runtime") + 1], "jawnjs")
        self.assertIn("--first-party", argv)
        self.assertIn("--route-bridge", argv)
        self.assertEqual(argv[argv.index("--width") + 1], "900")
        self.assertEqual(argv[argv.index("--height") + 1], "600")
        self.assertEqual(argv[argv.index("--title") + 1], "JawnOS")

    def test_host_argv_names_the_desktop_window_for_the_compositor(self):
        view = shell.Shell("/opt/perl/web/jawn-web", "jawnjs",
                           "https://host:3000/manager")
        argv = view.host_argv()
        self.assertEqual(argv[argv.index("--window-id") + 1], "jawnos-desktop")
        self.assertNotIn("--content-view", argv)

    def test_capability_js_advertises_the_jawn_web_video_host(self):
        with unittest.mock.patch("jawnos_desktop.video_wayland.available",
                                 return_value=True):
            js = shell.capability_js()
        self.assertIn("window.jawnosVideoHost", js)
        self.assertIn('"kind": "jawn-web"', js)
        self.assertIn('"native": true', js)
        self.assertIn('"captions": false', js)
        self.assertIn('"canEmbed": false', js)
        with unittest.mock.patch("jawnos_desktop.video_wayland.available",
                                 return_value=False):
            plain = shell.capability_js()
        self.assertNotIn('"native": true', plain)

    def test_place_desktop_window_restores_the_saved_geometry(self):
        calls = []
        responses = [
            {"ok": True, "usable": [0, 30, 1366, 738],
             "windows": [{"kind": "native", "id": 3, "app": "other"}]},
            {"ok": True, "usable": [0, 30, 1366, 738],
             "windows": [{"kind": "native", "id": 5, "app": "jawnos-desktop",
                          "x": 205, "y": 141, "w": 956, "h": 516}]},
            {"ok": True},
        ]

        def request(cmd):
            calls.append(cmd)
            return responses.pop(0) if len(responses) > 1 else responses[0]

        settings = {"window_x": 0, "window_y": 0,
                    "window_width": 1366, "window_height": 738}
        out = shell.place_desktop_window(settings, request=request, timeout=10.0,
                                         sleep=lambda s: None,
                                         now=iter(range(0, 100)).__next__)
        self.assertTrue(out["ok"])
        self.assertEqual(out["window"], 5)
        self.assertIn("move 5 0 30 1366 738", calls)

    def test_place_desktop_window_fullscreen_and_maximized(self):
        def fake_request(calls):
            def request(cmd):
                calls.append(cmd)
                if cmd == "list":
                    return {"ok": True, "usable": [0, 30, 1366, 738],
                            "windows": [{"kind": "native", "id": 5,
                                         "app": "jawnos-desktop"}]}
                return {"ok": True}
            return request

        calls = []
        out = shell.place_desktop_window({"fullscreen": True},
                                         request=fake_request(calls), timeout=0.5,
                                         sleep=lambda s: None,
                                         now=iter(range(0, 100)).__next__)
        self.assertTrue(out["fullscreen"])
        self.assertIn("fullscreen 5", calls)
        calls = []
        out = shell.place_desktop_window(
            {"maximized": True, "window_width": 400, "window_height": 300},
            request=fake_request(calls), timeout=0.5, sleep=lambda s: None,
            now=iter(range(0, 100)).__next__)
        self.assertEqual(out["rect"], [0, 30, 1366, 738])
        calls = []
        out = shell.place_desktop_window({}, request=fake_request(calls),
                                         timeout=0.5, sleep=lambda s: None,
                                         now=iter(range(0, 100)).__next__)
        self.assertFalse(out["ok"])
        self.assertIn("geometry", out["error"])

    def test_video_native_bridge_shows_the_wayland_picture(self):
        class Host:
            def __init__(self):
                self.shown = []
                self.moved = []
                self.hidden = 0
                self.paused = []
            def show(self, port, rect, behind=False, start_test=False):
                self.shown.append((port, rect, behind))
                return {"ok": True, "sink": "waylandsink"}
            def move(self, rect):
                self.moved.append(rect)
                return True
            def set_behind(self, on):
                return not on
            def set_paused(self, on):
                self.paused.append(on)
                return True
            def hide(self):
                self.hidden += 1

        host = Host()
        token = "a" * 40
        record = {"v": 1, "port": 8123, "stream": "fmp4",
                  "exp": 9999999999.0, "route": "/manager/music/video/mse",
                  "token": token}

        def request(cmd):
            if cmd == "list":
                return {"ok": True, "windows": [{
                    "kind": "native", "id": 5, "app": "jawnos-desktop",
                    "x": 100, "y": 40, "w": 1000, "h": 800}]}
            return {"ok": True}

        def read_record(tok, *args, **kwargs):
            return record if tok == token else None

        actions = shell.BridgeActions(view_size=(1000, 800),
                                      video_host=lambda: host, request=request)
        with unittest.mock.patch("jawnos_desktop.video_native.read_native_record",
                                 side_effect=read_record):
            shown = actions.handle({
                "action": "video_native", "op": "show", "port": 8123,
                "stream": "fmp4", "token": token,
                "rect": {"x": 10, "y": 20, "width": 300, "height": 200},
                "dpr": 1.0})
            self.assertTrue(shown["ok"])
            self.assertEqual(host.shown[0], (8123, (110, 60, 300, 200), False))
            rect = actions.handle({
                "action": "video_native", "op": "rect", "token": token,
                "dpr": 1.0,
                "rect": {"x": 30, "y": 40, "width": 200, "height": 100}})
            self.assertTrue(rect["ok"])
            self.assertEqual(host.moved[-1], (130, 80, 200, 100))
            behind = actions.handle({
                "action": "video_native", "op": "behind", "behind": True,
                "token": token})
            self.assertFalse(behind["ok"])
            self.assertIn("behind", behind["error"])
            paused = actions.handle({
                "action": "video_native", "op": "pause", "token": token})
            self.assertTrue(paused["ok"])
            self.assertEqual(host.paused[-1], True)
            hidden = actions.handle({
                "action": "video_native", "op": "hide", "token": token})
            self.assertTrue(hidden["ok"])
            self.assertEqual(host.hidden, 1)
            unauthorized = actions.handle({
                "action": "video_native", "op": "show", "port": 1,
                "stream": "x", "token": "bad"})
            self.assertFalse(unauthorized["ok"])
            embed = actions.handle({"action": "video_embed", "op": "show"})
            self.assertFalse(embed["ok"])

    def test_untrusted_argv_never_uses_first_party_or_the_route_bridge(self):
        argv = shell.untrusted_host_argv(
            "/opt/perl/web/jawn-web", "https://example.test/page", "jawnjs",
            title="example", width=900, height=600)
        self.assertEqual(argv[0], "/opt/perl/web/jawn-web")
        self.assertEqual(argv[1], "host")
        self.assertEqual(argv[argv.index("--url") + 1], "https://example.test/page")
        self.assertEqual(argv[argv.index("--runtime") + 1], "jawnjs")
        self.assertNotIn("--first-party", argv)
        self.assertNotIn("--route-bridge", argv)
        self.assertNotIn("--content-view", argv)
        self.assertEqual(argv[argv.index("--width") + 1], "900")
        self.assertEqual(argv[argv.index("--height") + 1], "600")

    def test_untrusted_argv_binds_a_content_view_row(self):
        argv = shell.untrusted_host_argv(
            "/opt/perl/web/jawn-web", "https://example.test/page", "jawnjs",
            app_id="window_10")
        self.assertIn("--content-view", argv)
        self.assertEqual(argv[argv.index("--app-id") + 1], "window_10")
        self.assertNotIn("--first-party", argv)
        self.assertNotIn("--route-bridge", argv)

    def test_url_is_manager_classifies_origins(self):
        manager = "https://house.example:3000"
        self.assertTrue(shell.url_is_manager("https://house.example:3000/manager", manager))
        self.assertTrue(shell.url_is_manager("https://HOUSE.example:3000/manager/x", manager))
        self.assertFalse(shell.url_is_manager("https://example.test/", manager))
        self.assertFalse(shell.url_is_manager("http://house.example:3000/manager", manager))
        self.assertFalse(shell.url_is_manager("https://house.example:3001/manager", manager))
        self.assertFalse(shell.url_is_manager("javascript:alert(1)", manager))
        self.assertFalse(shell.url_is_manager("", manager))
        self.assertFalse(shell.url_is_manager("https://house.example:3000/manager", ""))

    def test_run_untrusted_view_fetches_and_omits_the_manager_session(self):
        spawned = []

        def fake_popen(argv, env=None, **kwargs):
            spawned.append((argv, env))

            class _Proc:
                def wait(self, timeout=None):
                    return 0
            return _Proc()

        with tempfile.TemporaryDirectory() as tmp:
            with unittest.mock.patch.object(shell.subprocess, "Popen", side_effect=fake_popen), \
                 unittest.mock.patch.object(shell, "state_dir", return_value=tmp):
                rc = shell.run_untrusted_view(
                    "/opt/perl/web/jawn-web", "jawnjs", "https://example.test/page",
                    html="<p>hello</p>", timeout=1, app_id="window_10")
            self.assertEqual(rc, 0)
            self.assertEqual(len(spawned), 1)
            argv, _env = spawned[0]
            self.assertNotIn("--first-party", argv)
            self.assertNotIn("--route-bridge", argv)
            self.assertIn("--content-view", argv)
            page = argv[-1]
            self.assertTrue(page.endswith(".html"))
            self.assertFalse(os.path.exists(page), "the temp page is removed")

        fetched = []

        def fake_fetch(url):
            fetched.append(url)
            return "<p>remote</p>"

        seen = {}

        def capture_popen(argv, env=None, **kwargs):
            with open(argv[-1], encoding="utf-8") as fh:
                seen["html"] = fh.read()

            class _Proc:
                def wait(self, timeout=None):
                    return 0
            return _Proc()

        with tempfile.TemporaryDirectory() as tmp:
            with unittest.mock.patch.object(shell.subprocess, "Popen", side_effect=capture_popen), \
                 unittest.mock.patch.object(shell, "state_dir", return_value=tmp):
                rc = shell.run_untrusted_view(
                    "/opt/perl/web/jawn-web", "jawnjs", "https://example.test/",
                    fetch=fake_fetch, timeout=1)
        self.assertEqual(rc, 0)
        self.assertEqual(fetched, ["https://example.test/"])
        self.assertEqual(seen.get("html"), "<p>remote</p>")

    def test_shell_run_respawns_after_abnormal_host_exit(self):
        # Job 00000625: a crashed render host must not leave the session
        # shell alive with a dead view; a clean exit still returns.
        def make_view():
            view = shell.Shell("/bin/true", "jawnjs", "https://host:3000/manager")
            view.place_window = False
            view.start_proxy = lambda: None
            view.stop_proxy = lambda: None
            view.injected_page = lambda html=None: "<html>page</html>"
            return view

        def fake_popen_factory(codes, spawned):
            def fake_popen(argv, env=None, **kwargs):
                spawned.append(argv)
                code = codes.pop(0)

                class _Proc:
                    def wait(self, timeout=None):
                        if isinstance(code, BaseException):
                            raise code
                        return code

                    def terminate(self):
                        pass

                    def kill(self):
                        pass
                return _Proc()
            return fake_popen

        with tempfile.TemporaryDirectory() as tmp:
            with unittest.mock.patch.object(shell.subprocess, "Popen",
                                             side_effect=fake_popen_factory([-15, 0], [])), \
                 unittest.mock.patch.object(shell, "state_dir", return_value=tmp):
                spawned = []
                fake = fake_popen_factory([-15, 0], spawned)
                with unittest.mock.patch.object(shell.subprocess, "Popen", side_effect=fake):
                    rc = make_view().run(timeout=None)
                self.assertEqual(rc, 0)
                self.assertEqual(len(spawned), 2, "abnormal exit respawned once")

            # A bounded run (timeout given) never respawns.
            spawned = []
            with unittest.mock.patch.object(shell, "state_dir", return_value=tmp), \
                 unittest.mock.patch.object(shell.subprocess, "Popen",
                                             side_effect=fake_popen_factory([-15], spawned)):
                rc = make_view().run(timeout=5)
            self.assertEqual(rc, -15)
            self.assertEqual(len(spawned), 1)

            # Crash loop: five abnormal exits inside a minute stop the loop.
            spawned = []
            with unittest.mock.patch.object(shell, "state_dir", return_value=tmp), \
                 unittest.mock.patch.object(shell.subprocess, "Popen",
                                             side_effect=fake_popen_factory([-15] * 10, spawned)):
                rc = make_view().run(timeout=None)
            self.assertEqual(rc, -15)
            self.assertEqual(len(spawned), 5)

    def test_main_routes_an_external_url_through_the_isolated_host(self):
        seen = {}

        def fake_run(host, runtime, url, **kwargs):
            seen["host"] = host
            seen["url"] = url
            seen["app_id"] = kwargs.get("app_id")
            return 0

        env = dict(os.environ)
        env["WAYLAND_DISPLAY"] = "wayland-test"
        env["JAWNOS_PAGE_ID"] = "window_7"
        facts = {"available": True, "runtime": {"selected": "jawnjs"}}
        with unittest.mock.patch.dict(os.environ, env, clear=False), \
             unittest.mock.patch.object(shell.engine, "jawn_web_host",
                                       return_value="/opt/perl/web/jawn-web"), \
             unittest.mock.patch.object(shell, "probe_facts", return_value=facts), \
             unittest.mock.patch.object(shell, "manager_base",
                                       return_value="https://house.example:3000"), \
             unittest.mock.patch.object(shell, "run_untrusted_view",
                                       side_effect=fake_run) as mocked:
            rc = shell.main(["--url", "https://example.test/page",
                             "--width", "800", "--height", "600"])
        self.assertEqual(rc, 0)
        self.assertEqual(seen.get("host"), "/opt/perl/web/jawn-web")
        self.assertEqual(seen.get("url"), "https://example.test/page")
        self.assertEqual(seen.get("app_id"), "window_7")
        self.assertTrue(mocked.called)

    def test_bridge_actions_answer_the_house_contract(self):
        spawned = []

        def spawn(argv, log):
            spawned.append((argv, log))
            return True

        actions = shell.BridgeActions(
            manager_url="https://host:3000/manager", spawn=spawn,
            launcher=lambda: ["/usr/bin/jawnos-browse"],
            pubkey=lambda: "PEM", sign=lambda message: "SIG:" + message,
            sidecar=lambda call: ["jawnos-desktop", "--engine", "qt",
                                  "--call", call],
            native=_FakeNative(), apps=_FakeApps(),
            inhibitor=_FakeInhibitor())
        self.assertEqual(actions.handle({"action": "app_pubkey"}),
                         {"ok": True, "pubkey": "PEM", "kind": "ed25519"})
        self.assertEqual(
            actions.handle({"action": "app_sign", "args": {"message": "b64"}}),
            {"ok": True, "signature": "SIG:b64"})
        self.assertEqual(
            actions.handle({"action": "media_state", "audio": True,
                            "video": False}),
            {"ok": True})
        self.assertEqual(actions.media, {"audio": True, "video": False})
        self.assertEqual(actions.inhibitor.calls[-1],
                         ("inhibit", "media playing"))
        actions.handle({"action": "media_state", "audio": False,
                        "video": False})
        admin = []
        actions.admin = lambda: admin.append(True)
        self.assertEqual(actions.handle({"action": "admin_console"}),
                         {"ok": True})
        self.assertEqual(admin, [True])

    def test_upstream_headers_authenticate_and_rewrite(self):
        actions.handle({"action": "media_state", "audio": False,
                        "video": True})
        self.assertEqual(actions.inhibitor.calls[-1],
                         ("inhibit", "media playing"))
        actions.shutdown()
        self.assertEqual(actions.inhibitor.calls[-1], ("uninhibit", ""))
        browse = actions.handle({
            "action": "browse", "url": "https://example.test/x",
            "mode": "measure", "app": "internet"})
        self.assertTrue(browse["ok"])
        self.assertIn("--manager", spawned[-1][0])
        self.assertIn("measure", spawned[-1][0])
        self.assertFalse(actions.handle(
            {"action": "browse", "url": "javascript:alert(1)"})["ok"])
        self.assertTrue(actions.handle(
            {"action": "rtc_sidecar", "call": "abc"})["ok"])
        self.assertIn("abc", spawned[-1][0])
        self.assertEqual(actions.handle({"action": "screen_list"}),
                         {"ok": True})
        self.assertEqual(actions.handle({"action": "sway_windows"})["windows"],
                         [{"id": 1, "title": "window"}])
        self.assertEqual(
            actions.handle({"action": "native_apps"})["apps"],
            [{"id": "foot", "name": "foot"}])
        self.assertTrue(actions.handle(
            {"action": "page_windows", "args": {"windows": [{"id": "w"}],
                                                "active_desk": 2}})["ok"])
        self.assertFalse(actions.handle({"action": "unknown"})["ok"])
        self.assertFalse(actions.handle("not a dict")["ok"])

    def test_jawn_web_panel_module_exposes_the_control_panel_entry(self):
        from jawnos_desktop import jawn_web_panel
        self.assertIn(type(jawn_web_panel.available()), (bool,))
        self.assertTrue(callable(jawn_web_panel.run_desktop))
        self.assertTrue(callable(jawn_web_panel.focus_view_window))

    def test_upstream_headers_authenticate_and_rewrite(self):
        headers = shell.upstream_headers({
            "Cookie": "client=leak", "Accept": "text/html",
            "Origin": "http://127.0.0.1:9", "Referer": "http://127.0.0.1:9/",
            "Content-Type": "application/json",
        }, "https://host:3000", body_length=12)
        self.assertNotIn("Cookie", headers)
        self.assertEqual(headers["Origin"], "https://host:3000")
        self.assertEqual(headers["Referer"], "https://host:3000/manager")
        self.assertEqual(headers["X-Requested-With"], "XMLHttpRequest")
        self.assertEqual(headers["Host"], "host:3000")
        self.assertEqual(headers["Content-Length"], "12")
        self.assertEqual(headers["Accept"], "text/html")
        self.assertEqual(
            shell.rewrite_location("https://host:3000/manager",
                                   "https://host:3000",
                                   "http://127.0.0.1:1234"),
            "http://127.0.0.1:1234/manager")
        self.assertEqual(
            shell.rewrite_location("https://else.test/x",
                                   "https://host:3000",
                                   "http://127.0.0.1:1234"),
            "https://else.test/x")

    def test_probe_facts_reports_the_staged_host_and_runtime(self):
        tmp = tempfile.mkdtemp()
        try:
            host = os.path.join(tmp, "jawn-web")
            with open(host, "w", encoding="utf-8") as handle:
                handle.write("#!/bin/sh\necho '{\"jsBackends\":[\"none\","
                             "\"jawnjs\"],\"auto\":\"jawnjs\"}'\n")
            os.chmod(host, 0o755)
            facts = shell.probe_facts(host, "auto")
            self.assertTrue(facts["available"])
            self.assertEqual(facts["host"], host)
            self.assertEqual(facts["runtime"]["selected"], "jawnjs")
            self.assertEqual(facts["capabilities"]["kind"], "jawn-web")
            missing = shell.probe_facts(os.path.join(tmp, "absent"), "auto")
            self.assertFalse(missing["available"])
            self.assertEqual(missing["runtime"]["selected"], "none")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_main_without_host_prints_the_build_hint(self):
        with unittest.mock.patch.object(engine, "jawn_web_host",
                                        return_value=None):
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                code = shell.main(["--probe", "--webview", "--no-start"])
        self.assertEqual(code, 2)
        self.assertIn("build_web.pl", err.getvalue())

    def test_proxy_bridge_endpoint_answers_and_refuses_wrong_token(self):
        actions = shell.BridgeActions(pubkey=lambda: "PEM", sign=lambda m: "SIG")
        view = shell.Shell("/bin/true", "jawnjs", "https://host:3000/manager",
                           upstream="http://127.0.0.1:9", actions=actions,
                           token="secret")
        server = shell._ProxyServer(view)
        view._server = server
        view.local_origin = "http://127.0.0.1:%d" % server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            body = json.dumps({"action": "app_pubkey"}).encode("utf-8")
            request = urllib.request.Request(
                view.local_origin + "/__jawn_bridge/secret", data=body,
                headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(request, timeout=5) as response:
                self.assertEqual(
                    json.loads(response.read().decode("utf-8")),
                    {"ok": True, "pubkey": "PEM", "kind": "ed25519"})
            wrong = urllib.request.Request(
                view.local_origin + "/__jawn_bridge/wrong", data=body,
                headers={"Content-Type": "application/json"})
            with self.assertRaises(urllib.error.HTTPError) as caught:
                urllib.request.urlopen(wrong, timeout=5)
            self.assertNotEqual(caught.exception.code, 200)
        finally:
            server.shutdown()
            server.server_close()

    def test_proxy_forwards_authenticated_get_and_rewrites_location(self):
        received = {}
        base = {"origin": ""}

        class Upstream(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def do_GET(self):
                received["path"] = self.path
                received["headers"] = dict(self.headers.items())
                if self.path.startswith("/redirect"):
                    self.send_response(302)
                    self.send_header("Location", base["origin"] + "/manager")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                body = b"<html>ok</html>"
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        upstream_server = http.server.ThreadingHTTPServer(("127.0.0.1", 0),
                                                          Upstream)
        threading.Thread(target=upstream_server.serve_forever, daemon=True).start()
        upstream = "http://127.0.0.1:%d" % upstream_server.server_address[1]
        base["origin"] = upstream
        jar = http.cookiejar.CookieJar()
        jar.set_cookie(http.cookiejar.Cookie(
            0, "session", "abc", None, False, "127.0.0.1", False, False, "/",
            True, False, None, False, None, None, {}, False))
        opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(jar))
        view = shell.Shell("/bin/true", "jawnjs", upstream + "/manager",
                           opener=opener, jar=jar, upstream=upstream)
        view.start_proxy()
        try:
            with urllib.request.urlopen(view.local_origin + "/manager",
                                        timeout=5) as response:
                self.assertEqual(response.read(), b"<html>ok</html>")
            self.assertEqual(received["path"], "/manager")
            self.assertEqual(received["headers"].get("Cookie"), "session=abc")
            self.assertEqual(received["headers"].get("X-Requested-With"),
                             "XMLHttpRequest")
            self.assertEqual(received["headers"].get("Origin"), upstream)

            class NoRedirect(urllib.request.HTTPRedirectHandler):
                def redirect_request(self, *args, **kwargs):
                    return None
            opener2 = urllib.request.build_opener(NoRedirect)
            try:
                opener2.open(view.local_origin + "/redirect", timeout=5)
                self.fail("expected the 302 to surface")
            except urllib.error.HTTPError as error:
                self.assertEqual(error.code, 302)
                self.assertEqual(error.headers.get("Location"),
                                 view.local_origin + "/manager")
        finally:
            view.stop_proxy()
            upstream_server.shutdown()
            upstream_server.server_close()

class JawnWebLiveMeasurementTests(unittest.TestCase):
    """A11.2: sample a live host process from a fake /proc tree."""

    def _fake_proc(self, root, pid, *, utime, stime, rss_kb, wakeups, pss_kb):
        base = os.path.join(root, str(pid))
        os.makedirs(base, exist_ok=True)
        fields = "R " + " ".join(["0"] * 10) + " %d %d " % (utime, stime) + " ".join(["0"] * 10)
        with open(os.path.join(base, "stat"), "w", encoding="utf-8") as handle:
            handle.write("%d (jawn-web) %s\n" % (pid, fields))
        with open(os.path.join(base, "status"), "w", encoding="utf-8") as handle:
            handle.write(
                "Name:\tjawn-web\nVmRSS:\t    %d kB\nvoluntary_ctxt_switches:\t%d\n"
                "nonvoluntary_ctxt_switches:\t2\n" % (rss_kb, wakeups))
        with open(os.path.join(base, "smaps_rollup"), "w", encoding="utf-8") as handle:
            handle.write("Pss:\t   %d kB\n" % pss_kb)

    def test_sample_host_reads_cpu_pss_rss_and_wakeups(self):
        tmp = tempfile.mkdtemp()
        try:
            pid = 4242
            self._fake_proc(tmp, pid, utime=100, stime=20, rss_kb=2048, wakeups=10, pss_kb=1024)
            calls = {"now": 0}

            def fake_now():
                calls["now"] += 1
                return 0.0 if calls["now"] == 1 else 2.0

            def fake_sleep(seconds):
                # Advance the process: +20 user ticks, +20 wakeups over 2 s.
                self._fake_proc(tmp, pid, utime=120, stime=20, rss_kb=2048, wakeups=30, pss_kb=1024)

            sample = shell.sample_host(pid, seconds=2.0, proc_root=tmp,
                                       clock_ticks=100, sleep_fn=fake_sleep, now_fn=fake_now)
            self.assertTrue(sample["ok"], sample)
            self.assertAlmostEqual(sample["cpu_pct"], 10.0)
            self.assertAlmostEqual(sample["pss_mb"], 1.0)
            self.assertAlmostEqual(sample["rss_mb"], 2.0)
            self.assertAlmostEqual(sample["wakeups_per_s"], 10.0)
            self.assertEqual(sample["targets"], {"idle_cpu_pct": 3.0, "pss_mb": 800.0})
            self.assertFalse(sample["meets_targets"]["idle_cpu"])
            self.assertTrue(sample["meets_targets"]["pss"])
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_sample_host_reports_a_missing_process(self):
        tmp = tempfile.mkdtemp()
        try:
            sample = shell.sample_host(999999, seconds=0.1, proc_root=tmp)
            self.assertFalse(sample["ok"])
            self.assertIn("error", sample)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_cli_measure_pid_prints_json(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = shell.main(["--measure-pid", str(os.getpid()), "--measure-seconds", "0.1"])
        self.assertEqual(rc, 0)
        data = json.loads(out.getvalue())
        self.assertTrue(data["ok"])
        self.assertEqual(data["pid"], os.getpid())


class WindowDimensionTests(unittest.TestCase):
    def test_saved_dimensions_restore_when_cli_is_unset(self):
        args = unittest.mock.Mock(width=None, height=None)
        width, height = shell.resolve_window_dimensions(
            args, {"window_width": 1366, "window_height": 738})
        self.assertEqual((width, height), (1366, 738))

    def test_explicit_cli_dimensions_override_saved_geometry(self):
        args = unittest.mock.Mock(width=1000, height=700)
        width, height = shell.resolve_window_dimensions(
            args, {"window_width": 1366, "window_height": 738})
        self.assertEqual((width, height), (1000, 700))

    def test_invalid_saved_dimensions_fall_back_to_defaults(self):
        args = unittest.mock.Mock(width=None, height=None)
        width, height = shell.resolve_window_dimensions(
            args, {"window_width": "bad", "window_height": 0})
        self.assertEqual((width, height),
                         (shell.DEFAULT_WIDTH, shell.DEFAULT_HEIGHT))

    def test_missing_settings_uses_default_dimensions(self):
        args = unittest.mock.Mock(width=None, height=None)
        self.assertEqual(shell.resolve_window_dimensions(args, None),
                         (shell.DEFAULT_WIDTH, shell.DEFAULT_HEIGHT))


class JawnWebProgressCaptureTests(unittest.TestCase):
    """--capture: the repeatable WebUI progress screenshot path."""

    def test_capture_mode_script_saves_the_layout_and_draws_it(self):
        js = shell.capture_mode_script("desk")
        self.assertIn("localStorage.setItem('layout', mode)", js)
        self.assertIn('var mode = "desk"', js)
        self.assertIn("graphicalize(response)", js)
        self.assertIn("deskShow()", js)
        self.assertIn("headerPrinter", js)
        self.assertIn("typeof leaderboardPrinter === 'function'",
                      shell.capture_mode_script("leaderboard"))
        self.assertIn("jawnosLoadLayout", js)
        self.assertIn("calculator()", js)
        self.assertIn("clothesLineAtRest", js)
        self.assertIn("jawn_painting_resting", js)
        self.assertIn("__jawnCapturePayload", js)
        self.assertIn("window.jawnos_app_scripts", js)
        self.assertIn("window.jawnos_chunk_apps", js)
        self.assertIn("ctx.arcTo = function", js)
        self.assertIn("jawnosCanvas", js)
        self.assertEqual(shell.capture_mode_script(""), "")
        with self.assertRaises(ValueError):
            shell.capture_mode_script("nope")

    def test_inject_capture_mode_places_the_script_before_body(self):
        html = "<html><body><p>x</p></body></html>"
        out = shell.inject_capture_mode(html, "leaderboard")
        self.assertIn('var mode = "leaderboard"', out)
        self.assertLess(out.index("<script>"), out.index("</body>"))
        self.assertEqual(shell.inject_capture_mode(html), html)
        self.assertTrue(
            shell.inject_capture_mode("<p>x</p>", "desk").endswith("</script>"))
        with_payload = shell.inject_capture_mode(
            html, "leaderboard", {"appts": {"__specs": {"a": 1}},
                                   "clothesline": []})
        self.assertIn("window.__jawnCapturePayload", with_payload)
        self.assertIn('"__specs"', with_payload)
        self.assertLess(with_payload.index("__jawnCapturePayload"),
                        with_payload.index('var mode = "leaderboard"'))

    def test_capture_argv_is_a_first_party_render_of_the_manager(self):
        argv = shell.capture_argv(
            "/opt/perl/web/jawn-web", "jawnjs",
            "http://127.0.0.1:1234/manager", "/tmp/shot.ppm",
            "/tmp/page.html", width=1280, height=800, settle_ms=2500)
        self.assertEqual(argv[:2], ["/opt/perl/web/jawn-web", "render"])
        self.assertEqual(argv[argv.index("--width") + 1], "1280")
        self.assertEqual(argv[argv.index("--height") + 1], "800")
        self.assertEqual(argv[argv.index("--runtime") + 1], "jawnjs")
        self.assertEqual(argv[argv.index("--url") + 1],
                         "http://127.0.0.1:1234/manager")
        self.assertEqual(argv[argv.index("--settle-ms") + 1], "2500")
        self.assertEqual(argv[argv.index("--out") + 1], "/tmp/shot.ppm")
        self.assertEqual(argv[-1], "/tmp/page.html")
        self.assertIn("--first-party", argv)

    def test_parse_capture_output_reads_scripts_and_pump_errors(self):
        record = shell.parse_capture_output(
            "jawn-web: JS runtime jawnjs ready\n"
            "jawn-web: page scripts: 16 executed, 1 skipped, 2 failures\n"
            "jawn-web: pump: [timer id=1] boom\n")
        self.assertEqual(record["scripts_executed"], 16)
        self.assertEqual(record["scripts_skipped"], 1)
        self.assertEqual(record["scripts_failed"], 2)
        self.assertEqual(record["pump_errors"], ["[timer id=1] boom"])
        self.assertEqual(shell.parse_capture_output(""), {
            "scripts_executed": 0, "scripts_skipped": 0,
            "scripts_failed": 0, "pump_errors": []})

    def test_capture_page_renders_and_records_mode_and_scripts(self):
        tmp = tempfile.mkdtemp()
        upstream_server = None
        try:
            class Upstream(http.server.BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"

                def log_message(self, fmt, *args):
                    return

                def do_GET(self):
                    if self.path.startswith("/manager/appointment_viewer"):
                        body = json.dumps({
                            "appts": {"__specs": {"timestamp": 1},
                                      "row": {}},
                            "clothesline": [],
                        }).encode("utf-8")
                        self.send_response(200)
                        self.send_header("Content-Type", "application/json")
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)
                        return
                    body = b"<html><body><p>manager</p></body></html>"
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

            upstream_server = http.server.ThreadingHTTPServer(
                ("127.0.0.1", 0), Upstream)
            threading.Thread(target=upstream_server.serve_forever,
                             daemon=True).start()
            upstream = "http://127.0.0.1:%d" % upstream_server.server_address[1]
            host = os.path.join(tmp, "jawn-web")
            with open(host, "w", encoding="utf-8") as handle:
                handle.write(
                    "#!/bin/sh\nout=''; last=''\n"
                    "while [ $# -gt 0 ]; do\n"
                    "  case \"$1\" in --out) out=\"$2\"; shift 2;;\n"
                    "    *) last=\"$1\"; shift;; esac\n"
                    "done\n"
                    "cp \"$last\" \"$out.page.html\"\n"
                    "printf 'P6\\n1 1\\n255\\n\\377\\0\\0' > \"$out\"\n"
                    "echo 'jawn-web: page scripts: 16 executed, 0 skipped, "
                    "0 failures' >&2\n")
            os.chmod(host, 0o755)
            jar = http.cookiejar.CookieJar()
            opener = urllib.request.build_opener(
                urllib.request.HTTPCookieProcessor(jar))
            out = os.path.join(tmp, "progress.png")
            record = shell.capture_page(
                out, host, "jawnjs", upstream + "/manager", width=1280,
                height=800, settle_ms=600, mode="leaderboard", opener=opener,
                jar=jar, upstream=upstream)
            self.assertTrue(record["ok"], record)
            self.assertEqual(record["mode"], "leaderboard")
            self.assertEqual(record["scripts_executed"], 16)
            self.assertEqual(record["scripts_failed"], 0)
            self.assertTrue(record["payload"])
            self.assertGreater(record["payload_bytes"], 0)
            self.assertIn(record["format"], ("png", "ppm"))
            self.assertGreater(record["bytes"], 0)
            self.assertTrue(record["out"].startswith(out))
            with open(out + ".ppm.page.html", encoding="utf-8") as handle:
                page = handle.read()
            self.assertIn('var mode = "leaderboard"', page)
            self.assertIn("window.__jawnCapturePayload", page)
            self.assertIn('"__specs"', page)
            self.assertIn("window.JawnDesktop.engine", page)
        finally:
            if upstream_server is not None:
                upstream_server.shutdown()
                upstream_server.server_close()
            shutil.rmtree(tmp, ignore_errors=True)

    def test_inject_capture_apps_mounts_prefetched_windows(self):
        html = "<html><body><p>x</p></body></html>"
        out = shell.inject_capture_apps(
            html, [{"name": "music",
                    "html": '<div class="wind">m</div>'}])
        self.assertIn("window.__jawnCaptureApps", out)
        self.assertIn("createDocumentFragment", out)
        self.assertIn("windowMaker(", out)
        self.assertIn("musicInit()", out)
        self.assertLess(out.index("__jawnCaptureApps"), out.index("</body>"))
        self.assertEqual(shell.inject_capture_apps(html, []), html)

    def test_capture_page_mounts_an_app_window_and_records_cpu(self):
        tmp = tempfile.mkdtemp()
        upstream_server = None
        try:
            class Upstream(http.server.BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"

                def log_message(self, fmt, *args):
                    return

                def do_GET(self):
                    if self.path.startswith("/manager/music"):
                        body = json.dumps({
                            "locked": 0,
                            "window": '<div class="wind" id="window_1" '
                                      'app="music">Music</div>',
                        }).encode("utf-8")
                        self.send_response(200)
                        self.send_header("Content-Type", "application/json")
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)
                        return
                    body = b"<html><body><p>manager</p></body></html>"
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

            upstream_server = http.server.ThreadingHTTPServer(
                ("127.0.0.1", 0), Upstream)
            threading.Thread(target=upstream_server.serve_forever,
                             daemon=True).start()
            upstream = "http://127.0.0.1:%d" % upstream_server.server_address[1]
            host = os.path.join(tmp, "jawn-web")
            with open(host, "w", encoding="utf-8") as handle:
                handle.write(
                    "#!/bin/sh\nout=''; last=''\n"
                    "while [ $# -gt 0 ]; do\n"
                    "  case \"$1\" in --out) out=\"$2\"; shift 2;;\n"
                    "    *) last=\"$1\"; shift;; esac\n"
                    "done\n"
                    "cp \"$last\" \"$out.page.html\"\n"
                    "printf 'P6\\n1 1\\n255\\n\\377\\0\\0' > \"$out\"\n"
                    "echo 'jawn-web: page scripts: 16 executed, 0 skipped, "
                    "0 failures' >&2\n")
            os.chmod(host, 0o755)
            jar = http.cookiejar.CookieJar()
            opener = urllib.request.build_opener(
                urllib.request.HTTPCookieProcessor(jar))
            out = os.path.join(tmp, "app.png")
            record = shell.capture_page(
                out, host, "jawnjs", upstream + "/manager", width=1280,
                height=800, settle_ms=100, apps=("music",), opener=opener,
                jar=jar, upstream=upstream)
            self.assertTrue(record["ok"], record)
            self.assertEqual(record["apps"], ["music"])
            self.assertIn("wall_ms", record)
            self.assertGreaterEqual(record["wall_ms"], 0)
            self.assertIn("cpu_ms", record)
            self.assertIn("cpu_pct", record)
            with open(out + ".ppm.page.html", encoding="utf-8") as handle:
                page = handle.read()
            self.assertIn("window.__jawnCaptureApps", page)
            self.assertIn("windowMaker(", page)
            self.assertIn('app=\\"music\\"', page)
        finally:
            if upstream_server is not None:
                upstream_server.shutdown()
                upstream_server.server_close()
            shutil.rmtree(tmp, ignore_errors=True)

    def test_capture_app_windows_posts_for_folders(self):
        upstream_server = None
        bodies = []
        try:
            class Handler(http.server.BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"

                def log_message(self, fmt, *args):
                    return

                def do_POST(self):
                    length = int(self.headers.get("Content-Length") or 0)
                    bodies.append(self.rfile.read(length).decode("utf-8"))
                    body = json.dumps({
                        "html": '<div class="wind" app="folders">f</div>',
                    }).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

            upstream_server = http.server.ThreadingHTTPServer(
                ("127.0.0.1", 0), Handler)
            threading.Thread(target=upstream_server.serve_forever,
                             daemon=True).start()
            origin = "http://127.0.0.1:%d" % upstream_server.server_address[1]
            windows = shell.capture_app_windows(origin, ("folders",),
                                                folder="/tmp/demo")
            self.assertEqual([w["name"] for w in windows], ["folders"])
            self.assertIn('app="folders"', windows[0]["html"])
            self.assertEqual(len(bodies), 1)
            self.assertIn("folder=%2Ftmp%2Fdemo", bodies[0])
        finally:
            if upstream_server is not None:
                upstream_server.shutdown()
                upstream_server.server_close()

    def test_capture_page_rejects_an_unknown_app(self):
        with self.assertRaises(ValueError):
            shell.capture_page("/tmp/x.png", "/bin/true", "jawnjs",
                               "https://host:3000/manager", apps=("nope",))

    def test_cli_capture_prints_the_json_record(self):
        record = {"ok": True, "out": "/tmp/x.png", "format": "png",
                  "bytes": 12, "mode": "desk", "runtime": "jawnjs",
                  "scripts_executed": 16, "scripts_failed": 0,
                  "pump_errors": []}
        with unittest.mock.patch.object(
                shell.core, "load_settings",
                return_value={"jawn_dir": "/tmp"}), \
             unittest.mock.patch.object(
                 engine, "jawn_web_host", return_value="/opt/jawn-web"), \
             unittest.mock.patch.object(
                 shell, "probe_facts",
                 return_value={"available": True,
                               "runtime": {"selected": "jawnjs"}}), \
             unittest.mock.patch.object(
                 shell, "login_session",
                 return_value=(None, None, "https://host:3000")), \
             unittest.mock.patch.object(
                 shell, "capture_page", return_value=record) as captured:
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = shell.main(["--capture", "/tmp/x.png", "--mode",
                                   "desk", "--settle-ms", "1200",
                                   "--app", "music", "--folder", "/tmp/demo",
                                   "--json"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out.getvalue())["out"], "/tmp/x.png")
        self.assertEqual(captured.call_args.args[0], "/tmp/x.png")
        self.assertEqual(captured.call_args.kwargs["mode"], "desk")
        self.assertEqual(captured.call_args.kwargs["settle_ms"], 1200)
        self.assertEqual(captured.call_args.kwargs["apps"], ("music",))
        self.assertEqual(captured.call_args.kwargs["folder"], "/tmp/demo")

    def test_login_session_skips_a_ticket_the_manager_refuses(self):
        upstream_server = None
        try:
            class Handler(http.server.BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"

                def log_message(self, fmt, *args):
                    return

                def _send(self, code, body, cookie=None):
                    self.send_response(code)
                    if cookie:
                        self.send_header("Set-Cookie", cookie)
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

                def do_GET(self):
                    cookie = self.headers.get("Cookie") or ""
                    if self.path == "/box_office/stale":
                        self._send(200, b"denied", "session=stale; Path=/")
                    elif self.path == "/box_office/live":
                        self._send(200, b"minted", "session=live; Path=/")
                    elif self.path == "/manager":
                        xhr = "XMLHttpRequest" in (
                            self.headers.get("X-Requested-With") or "")
                        if xhr and "session=live" in cookie:
                            self._send(200, b"manager")
                        elif xhr:
                            self._send(401, b'{"error": "session lapsed"}')
                        else:
                            # The Gate page also answers 200 to a plain GET.
                            self._send(200, b"<title>Gate</title>")
                    else:
                        self._send(404, b"")

            upstream_server = http.server.ThreadingHTTPServer(
                ("127.0.0.1", 0), Handler)
            threading.Thread(target=upstream_server.serve_forever,
                             daemon=True).start()
            port = upstream_server.server_address[1]
            origin = "http://127.0.0.1:%d" % port
            with unittest.mock.patch(
                    "jawnos_desktop.qt_shell.ticket_candidates",
                    return_value=[origin + "/box_office/stale",
                                  origin + "/box_office/live"]), \
                 unittest.mock.patch.object(
                    shell.core, "jawn_working_port", return_value=port):
                _opener, jar, base = shell.login_session()
            self.assertEqual(base, "http://127.0.0.1:%d" % port)
            self.assertEqual([c.value for c in jar], ["live"])
        finally:
            if upstream_server is not None:
                upstream_server.shutdown()
                upstream_server.server_close()
    def test_main_accepts_an_x11_display_without_wayland(self):
        seen = {}

        def fake_run(host, runtime, url, **kwargs):
            seen["host"] = host
            seen["url"] = url
            return 0

        env = dict(os.environ)
        env.pop("WAYLAND_DISPLAY", None)
        env["DISPLAY"] = ":0"
        facts = {"available": True, "runtime": {"selected": "jawnjs"}}
        with unittest.mock.patch.dict(os.environ, env, clear=True), \
             unittest.mock.patch.object(shell.engine, "jawn_web_host",
                                       return_value="/opt/perl/web/jawn-web"), \
             unittest.mock.patch.object(shell, "probe_facts", return_value=facts), \
             unittest.mock.patch.object(shell, "manager_base",
                                       return_value="https://house.example:3000"), \
             unittest.mock.patch.object(shell, "run_untrusted_view",
                                       side_effect=fake_run):
            rc = shell.main(["--url", "https://example.test/page",
                             "--width", "800", "--height", "600"])
        self.assertEqual(rc, 0)
        self.assertEqual(seen.get("url"), "https://example.test/page")

    def test_login_session_accepts_a_locked_house_and_serves_the_locked_page(self):
        upstream_server = None
        try:
            class Handler(http.server.BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"

                def log_message(self, fmt, *args):
                    return

                def _send(self, code, body, cookie=None):
                    self.send_response(code)
                    if cookie:
                        self.send_header("Set-Cookie", cookie)
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

                def do_GET(self):
                    cookie = self.headers.get("Cookie") or ""
                    xhr = "XMLHttpRequest" in (
                        self.headers.get("X-Requested-With") or "")
                    if self.path == "/box_office/live":
                        self._send(200, b"minted", "session=live; Path=/")
                    elif self.path == "/manager":
                        if "session=live" not in cookie:
                            self._send(401, b"denied")
                        elif xhr:
                            self._send(423, b'{"error":"locked","locked":1}')
                        else:
                            self._send(423, b"<html><body>locked</body></html>")
                    else:
                        self._send(404, b"")

            upstream_server = http.server.ThreadingHTTPServer(
                ("127.0.0.1", 0), Handler)
            threading.Thread(target=upstream_server.serve_forever,
                             daemon=True).start()
            port = upstream_server.server_address[1]
            origin = "http://127.0.0.1:%d" % port
            with unittest.mock.patch(
                    "jawnos_desktop.qt_shell.ticket_candidates",
                    return_value=[origin + "/box_office/live"]), \
                 unittest.mock.patch.object(
                    shell.core, "jawn_working_port", return_value=port):
                opener, jar, base = shell.login_session()
                self.assertEqual(base, origin)
                self.assertEqual([c.value for c in jar], ["live"])
                view = shell.Shell("/opt/jawn-web", "jawnjs",
                                   origin + "/manager", opener=opener,
                                   jar=jar, upstream=origin)
                page = view.fetch_page()
            self.assertIn("locked", page)
            self.assertNotIn('"error"', page)
        finally:
            if upstream_server is not None:
                upstream_server.shutdown()
                upstream_server.server_close()


if __name__ == "__main__":
    unittest.main()

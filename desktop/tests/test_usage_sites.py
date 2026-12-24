"""Outside-browser site accounting for the Sway usage watcher.

The compositor tells us which app is focused; the accessibility helper tells us
which page an outside browser is showing. These cover the pure pieces without a
display or a live manager:

    python3 -m unittest discover -s desktop/tests -p 'test_usage_sites.py'
"""

import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import sites, usage  # noqa: E402


class SiteKeyTests(unittest.TestCase):
    def test_registrable_domain_is_etld_plus_one(self):
        self.assertEqual(sites.registrable_domain("https://www.Example.com/a"), "example.com")
        self.assertEqual(sites.registrable_domain("https://news.bbc.co.uk/x"), "bbc.co.uk")
        self.assertEqual(sites.registrable_domain("https://192.0.2.10/x"), "192.0.2.10")
        self.assertEqual(sites.registrable_domain("about:blank"), "")

    def test_normalise_url_accepts_http_and_bare_hosts(self):
        self.assertEqual(sites.normalise_url("https://example.com/a"), "https://example.com/a")
        self.assertEqual(sites.normalise_url("example.com/a"), "https://example.com/a")
        self.assertIsNone(sites.normalise_url("Search the web"))
        self.assertIsNone(sites.normalise_url("about:blank"))


class BrowserDetectionTests(unittest.TestCase):
    def test_known_browsers(self):
        for key in ("firefox", "google-chrome", "chromium", "brave-browser",
                    "org.mozilla.firefox", "vivaldi-stable"):
            self.assertTrue(usage.is_browser_app(key), key)

    def test_other_apps_are_not_browsers(self):
        for key in ("foot", "org.gnome.Terminal", "org.gnome.Nautilus", ""):
            self.assertFalse(usage.is_browser_app(key), key)


class FocusWatcherTests(unittest.TestCase):
    def setUp(self):
        self.clock = {"now": 1_000}
        self._old_now = usage.now_ms
        usage.now_ms = lambda: self.clock["now"]
        self._old_log = usage.LOG
        usage.LOG = mock.Mock()

    def tearDown(self):
        usage.now_ms = self._old_now
        usage.LOG = self._old_log

    def watcher(self, probe):
        watcher = usage.FocusWatcher(site_probe=probe, dry_run=True)
        watcher.log = mock.Mock()
        return watcher

    def test_browser_page_becomes_a_site_span(self):
        watcher = self.watcher(
            lambda key, title: {"url": "https://www.example.com/a", "title": title})
        watcher._set_focus("firefox", "Example - Firefox")
        self.clock["now"] += 5_000
        watcher._close_locked()
        records = list(watcher._queue)
        site = [r for r in records if r["kind"] == "site"]
        app = [r for r in records if r["kind"] == "app"]
        self.assertEqual(len(site), 1)
        self.assertEqual(site[0]["key"], "example.com")
        self.assertEqual(site[0]["source"], "browser")
        self.assertEqual(site[0]["url"], "https://www.example.com/a")
        self.assertEqual(len(app), 1)
        self.assertEqual(app[0]["title"], "Example - Firefox")

    def test_same_site_stays_one_visit(self):
        watcher = self.watcher(
            lambda key, title: {"url": "https://example.com/" + title.split()[0]})
        watcher._set_focus("firefox", "One - Firefox")
        self.clock["now"] += 4_000
        watcher._set_focus("firefox", "Two - Firefox")
        self.clock["now"] += 4_000
        watcher._close_locked()
        site = [r for r in watcher._queue if r["kind"] == "site"]
        self.assertEqual(len(site), 1)
        self.assertEqual(site[0]["started_at"], 1_000)
        self.assertEqual(site[0]["ended_at"], 9_000)

    def test_a_new_domain_splits_the_site_span(self):
        pages = {"One - Firefox": "https://example.com/",
                 "Two - Firefox": "https://other.test/"}
        watcher = self.watcher(lambda key, title: {"url": pages.get(title, "")})
        watcher._set_focus("firefox", "One - Firefox")
        self.clock["now"] += 4_000
        watcher._set_focus("firefox", "Two - Firefox")
        self.clock["now"] += 4_000
        watcher._close_locked()
        site = [r for r in watcher._queue if r["kind"] == "site"]
        self.assertEqual([r["key"] for r in site], ["example.com", "other.test"])
        self.assertEqual(site[0]["ended_at"], 5_000)
        self.assertEqual(site[1]["started_at"], 5_000)

    def test_non_browser_closes_the_site_span(self):
        watcher = self.watcher(
            lambda key, title: {"url": "https://example.com/"})
        watcher._set_focus("firefox", "Example - Firefox")
        self.clock["now"] += 4_000
        watcher._set_focus("foot", "Terminal")
        self.clock["now"] += 4_000
        watcher._close_locked()
        site = [r for r in watcher._queue if r["kind"] == "site"]
        self.assertEqual(len(site), 1)
        self.assertEqual(site[0]["ended_at"], 5_000)
        self.assertEqual(watcher._current_site, None)

    def test_empty_probe_does_not_invent_a_site(self):
        watcher = self.watcher(lambda key, title: None)
        watcher._set_focus("firefox", "Example - Firefox")
        self.clock["now"] += 4_000
        watcher._close_locked()
        self.assertEqual([r for r in watcher._queue if r["kind"] == "site"], [])

    def test_probe_is_cached_while_the_title_is_unchanged(self):
        calls = []
        def probe(key, title):
            calls.append((key, title))
            return {"url": "https://example.com/"}
        watcher = self.watcher(probe)
        watcher._set_focus("firefox", "Example - Firefox")
        watcher._set_focus("firefox", "Example - Firefox")
        watcher._set_focus("firefox", "Example - Firefox")
        self.assertEqual(len(calls), 1)

    def test_focus_event_carries_the_window_title(self):
        watcher = self.watcher(lambda key, title: {"url": "https://example.com/"})
        watcher._handle_event(json.dumps({
            "change": "focus",
            "container": {"app_id": "firefox", "name": "Example - Firefox",
                          "focused": True},
        }))
        self.assertEqual(watcher._current["key"], "firefox")
        self.assertEqual(watcher._current["title"], "Example - Firefox")
        self.assertEqual(watcher._current_site["key"], "example.com")

    def test_private_window_records_nothing(self):
        watcher = self.watcher(lambda key, title: {"url": "https://example.com/"})
        watcher._handle_event(json.dumps({
            "change": "focus",
            "container": {"app_id": "firefox",
                          "name": "Private Browsing - Firefox",
                          "focused": True},
        }))
        self.assertIsNone(watcher._current)
        self.assertIsNone(watcher._current_site)


class CompositorFocusTests(unittest.TestCase):
    def test_focused_native_and_page_rows(self):
        res = {"ok": True, "active_desk": 1, "windows": [
            {"kind": "native", "id": 1, "app": "foot", "title": "shell",
             "focused": True, "mapped": True, "minimized": False,
             "desk": 1},
            {"kind": "page", "id": "window_9", "app": "mail",
             "title": "Inbox", "focused": False, "visible": True,
             "mapped": True, "surface": True, "occluded": False,
             "desk": 1},
        ]}
        self.assertEqual(usage.focused_detail_from_list(res),
                         ("foot", "shell", True))
        res["windows"][0]["focused"] = False
        res["windows"][1]["focused"] = True
        self.assertEqual(usage.focused_detail_from_list(res),
                         ("mail", "Inbox", True))

    def test_hidden_minimized_and_unmapped_rows_are_ignored(self):
        cases = [
            {"kind": "page", "id": "window_1", "app": "mail",
             "focused": True, "visible": False, "mapped": True,
             "surface": True},
            {"kind": "page", "id": "window_1", "app": "mail",
             "focused": True, "visible": True, "mapped": False,
             "surface": True},
            {"kind": "page", "id": "window_1", "app": "mail",
             "focused": True, "visible": True, "mapped": True,
             "surface": False},
            {"kind": "page", "id": "window_1", "app": "mail",
             "focused": True, "visible": True, "mapped": True,
             "surface": True, "occluded": True},
            {"kind": "native", "id": 4, "app": "foot",
             "focused": True, "mapped": True, "minimized": True},
            {"kind": "native", "id": 4, "app": "foot",
             "focused": True, "mapped": False, "minimized": False},
        ]
        for row in cases:
            res = {"ok": True, "active_desk": 1, "windows": [row]}
            self.assertEqual(usage.focused_detail_from_list(res),
                             ("", "", True), row)

    def test_off_desk_and_private_rows(self):
        res = {"ok": True, "active_desk": 1, "windows": [
            {"kind": "native", "id": 1, "app": "foot", "focused": True,
             "mapped": True, "desk": 2},
        ]}
        self.assertEqual(usage.focused_detail_from_list(res),
                         ("", "", True))
        res["windows"][0]["desk"] = 1
        res["windows"][0]["title"] = "Private Browsing - Firefox"
        res["windows"][0]["app"] = "firefox"
        self.assertEqual(usage.focused_detail_from_list(res),
                         ("", "", True))

    def test_failed_response_and_request_wrapper(self):
        self.assertEqual(usage.focused_detail_from_list({"ok": False}),
                         (None, "", False))
        with mock.patch.object(usage.compositor_ipc, "request",
                               return_value={"ok": True, "active_desk": 1,
                                             "windows": [
                                                 {"kind": "native", "id": 1,
                                                  "app": "zed",
                                                  "title": "jawnos",
                                                  "focused": True,
                                                  "mapped": True,
                                                  "desk": 1}]}) as req:
            self.assertEqual(usage.focused_detail_from_compositor(),
                             ("zed", "jawnos", True))
            req.assert_called_once_with("list")


class ProbeActiveSiteTests(unittest.TestCase):
    def _done(self, payload, returncode=0):
        return subprocess.CompletedProcess(
            args=[], returncode=returncode,
            stdout=json.dumps(payload).encode("utf-8"), stderr=b"")

    def test_reads_and_normalises_the_helper_url(self):
        result = usage.probe_active_site(
            "/tmp/jawn", "firefox", "Example - Firefox",
            runner=lambda: self._done({
                "ok": 1, "service_connected": 1, "app": "Firefox",
                "window_title": "Example - Firefox", "url": "example.com/a",
            }))
        self.assertEqual(result["url"], "https://example.com/a")
        self.assertEqual(result["title"], "Example - Firefox")

    def test_paused_or_blocked_answers_nothing(self):
        for extra in ({"paused": 1}, {"blocked": 1}, {"url": ""}):
            payload = {"ok": 1, "service_connected": 1, "url": "https://example.com/"}
            payload.update(extra)
            result = usage.probe_active_site(
                "/tmp/jawn", "firefox", "Example - Firefox",
                runner=lambda payload=payload: self._done(payload))
            self.assertIsNone(result, extra)

    def test_non_browser_is_not_probed(self):
        called = []
        def runner():
            called.append(True)
            return self._done({"ok": 1, "url": "https://example.com/"})
        self.assertIsNone(usage.probe_active_site("/tmp/jawn", "foot", "Terminal",
                                                  runner=runner))
        self.assertEqual(called, [])

    def test_bad_json_is_ignored(self):
        done = subprocess.CompletedProcess(args=[], returncode=0,
                                           stdout=b"not json", stderr=b"")
        self.assertIsNone(usage.probe_active_site("/tmp/jawn", "firefox", "Example",
                                                  runner=lambda: done))


class X11ParsingTests(unittest.TestCase):
    def test_active_window_id(self):
        self.assertEqual(
            usage.parse_active_window("_NET_ACTIVE_WINDOW(WINDOW): window id # 0x3a00007"),
            "0x3a00007")
        self.assertEqual(usage.parse_active_window("_NET_ACTIVE_WINDOW: window id # 0x0"), "")
        self.assertEqual(usage.parse_active_window("_NET_ACTIVE_WINDOW:  not found."), "")

    def test_window_class_and_title(self):
        text = ('WM_CLASS(STRING) = "Navigator", "Firefox"\n'
                '_NET_WM_NAME(UTF8_STRING) = "Example - Firefox"\n')
        props = usage.parse_window_props(text)
        self.assertEqual(props["instance"], "Navigator")
        self.assertEqual(props["class"], "Firefox")
        self.assertEqual(props["title"], "Example - Firefox")

    def test_wm_name_is_the_title_fallback(self):
        text = ('WM_CLASS(STRING) = "chromium", "Chromium"\n'
                'WM_NAME(STRING) = "Example"\n')
        props = usage.parse_window_props(text)
        self.assertEqual(props["title"], "Example")

    def test_utf8_title_wins_over_wm_name(self):
        text = ('_NET_WM_NAME(UTF8_STRING) = "Caf\u00e9 - Firefox"\n'
                'WM_NAME(STRING) = "Cafe - Firefox"\n')
        props = usage.parse_window_props(text)
        self.assertEqual(props["title"], "Caf\u00e9 - Firefox")

    def test_browser_key_uses_class_and_navigator(self):
        self.assertEqual(usage.x11_app_key("Navigator", "Firefox"), "firefox")
        self.assertEqual(usage.x11_app_key("google-chrome", "Google-chrome"), "google-chrome")
        self.assertEqual(usage.x11_app_key("code", "Code"), "Code")
        self.assertTrue(usage.is_browser_app("Navigator"))


class X11FocusTests(unittest.TestCase):
    @staticmethod
    def runner(root, props):
        def run(args):
            if args[:2] == ["-root", "_NET_ACTIVE_WINDOW"]:
                return root
            if args and args[0] == "-id":
                return props
            return None
        return run

    def test_firefox_window(self):
        run = self.runner(
            "_NET_ACTIVE_WINDOW(WINDOW): window id # 0x3a00007",
            'WM_CLASS(STRING) = "Navigator", "Firefox"\n'
            '_NET_WM_NAME(UTF8_STRING) = "Example - Firefox"\n')
        key, title, ok = usage.focused_detail_from_x11(run)
        self.assertTrue(ok)
        self.assertEqual(key, "firefox")
        self.assertEqual(title, "Example - Firefox")

    def test_private_window_is_empty(self):
        run = self.runner(
            "_NET_ACTIVE_WINDOW(WINDOW): window id # 0x3a00007",
            'WM_CLASS(STRING) = "Navigator", "Firefox"\n'
            '_NET_WM_NAME(UTF8_STRING) = "Private Browsing - Firefox"\n')
        key, title, ok = usage.focused_detail_from_x11(run)
        self.assertTrue(ok)
        self.assertEqual((key, title), ("", ""))

    def test_lock_screen_is_empty(self):
        run = self.runner(
            "_NET_ACTIVE_WINDOW(WINDOW): window id # 0x3a00007",
            'WM_CLASS(STRING) = "i3lock", "i3lock"\n')
        key, title, ok = usage.focused_detail_from_x11(run)
        self.assertTrue(ok)
        self.assertEqual((key, title), ("", ""))

    def test_no_active_window(self):
        run = self.runner("_NET_ACTIVE_WINDOW:  not found.", "")
        self.assertEqual(usage.focused_detail_from_x11(run), ("", "", True))

    def test_xprop_failure_leaves_the_span_open(self):
        self.assertEqual(usage.focused_detail_from_x11(lambda args: None),
                         (None, "", False))


class SourceSelectionTests(unittest.TestCase):
    def test_explicit_source_wins(self):
        self.assertEqual(usage.resolve_source("x11"), "x11")
        self.assertEqual(usage.resolve_source("sway"), "sway")
        self.assertEqual(usage.resolve_source("compositor"), "compositor")

    def test_auto_prefers_compositor_when_its_socket_exists(self):
        with mock.patch.dict(os.environ, {
                "XDG_SESSION_TYPE": "wayland", "WAYLAND_DISPLAY": "wayland-0",
                "SWAYSOCK": "/tmp/sway"}, clear=True), \
                mock.patch.object(usage.compositor_ipc, "available", return_value=True), \
                mock.patch.object(usage, "swaymsg_available", return_value=True), \
                mock.patch.object(usage, "x11_available", return_value=True):
            self.assertEqual(usage.resolve_source("auto"), "compositor")

    def test_auto_prefers_sway_when_its_socket_is_present(self):
        with mock.patch.dict(os.environ, {"SWAYSOCK": "/tmp/sway"}, clear=True), \
                mock.patch.object(usage, "swaymsg_available", return_value=True), \
                mock.patch.object(usage, "x11_available", return_value=True):
            self.assertEqual(usage.resolve_source("auto"), "sway")

    def test_auto_falls_back_to_x11(self):
        with mock.patch.dict(os.environ, {"DISPLAY": ":0"}, clear=True), \
                mock.patch.object(usage, "swaymsg_available", return_value=False), \
                mock.patch.object(usage, "x11_available", return_value=True):
            self.assertEqual(usage.resolve_source("auto"), "x11")

    def test_auto_refuses_other_wayland(self):
        with mock.patch.dict(os.environ, {
                "XDG_SESSION_TYPE": "wayland", "WAYLAND_DISPLAY": "wayland-0",
                "DISPLAY": ":0"}, clear=True), \
                mock.patch.object(usage, "swaymsg_available", return_value=False), \
                mock.patch.object(usage, "x11_available", return_value=True):
            self.assertEqual(usage.resolve_source("auto"), "")
            self.assertEqual(usage.resolve_source("x11"), "x11")

    def test_focused_detail_from_compositor(self):
        payload = {
            "ok": True, "active_desk": 1,
            "windows": [
                {"app": "jawnos", "name": "JawnOS", "focused": False,
                 "desk": 1, "mapped": True},
                {"app": "foot", "name": "~/jawnos - foot", "focused": True,
                 "desk": 1, "mapped": True},
                {"app": "zed", "name": "other desk", "focused": True,
                 "desk": 2, "mapped": True},
            ],
        }
        with mock.patch.object(usage.compositor_ipc, "request",
                               return_value=payload):
            self.assertEqual(usage.focused_detail_from_compositor(),
                             ("foot", "~/jawnos - foot", True))
            watcher = usage.FocusWatcher(source="compositor", dry_run=True)
            watcher.log = mock.Mock()
            watcher.poll_state()
            self.assertEqual(watcher._current["key"], "foot")

    def test_compositor_private_window_is_not_recorded(self):
        payload = {"ok": True, "active_desk": 1,
                   "windows": [{"app": "firefox",
                                "title": "Private browsing", "focused": True,
                                "desk": 1}]}
        with mock.patch.object(usage.compositor_ipc, "request",
                               return_value=payload):
            self.assertEqual(usage.focused_detail_from_compositor(),
                             ("", "", True))

    def test_compositor_query_failure_leaves_the_span_open(self):
        with mock.patch.object(usage.compositor_ipc, "request",
                               return_value={"ok": False, "error": "unavailable"}):
            self.assertEqual(usage.focused_detail_from_compositor(),
                             (None, "", False))

    def test_no_source(self):
        with mock.patch.dict(os.environ, {}, clear=True), \
                mock.patch.object(usage, "swaymsg_available", return_value=False), \
                mock.patch.object(usage, "x11_available", return_value=False):
            self.assertEqual(usage.resolve_source("auto"), "")


class X11WatcherTests(unittest.TestCase):
    def setUp(self):
        self.clock = {"now": 1_000}
        self._old_now = usage.now_ms
        usage.now_ms = lambda: self.clock["now"]

    def tearDown(self):
        usage.now_ms = self._old_now

    def test_poll_uses_the_x11_source_and_tags_the_span(self):
        watcher = usage.FocusWatcher(
            site_probe=lambda key, title: {"url": "https://example.com/"},
            dry_run=True, source="x11")
        watcher.log = mock.Mock()
        with mock.patch.object(usage, "focused_detail_from_x11",
                               return_value=("firefox", "Example - Firefox", True)):
            watcher.poll_state()
        self.assertEqual(watcher._current["key"], "firefox")
        self.assertEqual(watcher._current_site["key"], "example.com")
        self.clock["now"] += 4_000
        watcher._close_locked()
        app = [r for r in watcher._queue if r["kind"] == "app"]
        self.assertEqual(app[0]["source"], "x11")
        self.assertEqual(app[0]["title"], "Example - Firefox")


class StopProcessTests(unittest.TestCase):
    class FakeProc:
        def __init__(self, wait_times=None):
            self.calls = []
            self.waits = 0
            self._wait_times = list(wait_times or [])

        def terminate(self):
            self.calls.append("terminate")

        def wait(self, timeout=None):
            self.calls.append("wait")
            self.waits += 1
            if self._wait_times:
                outcome = self._wait_times.pop(0)
                if outcome is not None:
                    raise outcome

        def kill(self):
            self.calls.append("kill")

    def test_terminate_and_wait_is_enough(self):
        proc = self.FakeProc()
        usage.stop_process(proc)
        self.assertEqual(proc.calls, ["terminate", "wait"])

    def test_a_wait_timeout_kills_and_reaps(self):
        proc = self.FakeProc([subprocess.TimeoutExpired("swaymsg", 2)])
        usage.stop_process(proc)
        self.assertEqual(proc.calls, ["terminate", "wait", "kill", "wait"])
        self.assertEqual(proc.waits, 2)

    def test_a_failed_kill_still_tries_to_reap(self):
        class BadKill(self.FakeProc):
            def kill(self):
                self.calls.append("kill")
                raise OSError("gone")

        proc = BadKill([subprocess.TimeoutExpired("swaymsg", 2)])
        usage.stop_process(proc)
        self.assertEqual(proc.calls[-1], "wait")
        self.assertEqual(proc.waits, 2)

    def test_none_is_a_noop(self):
        usage.stop_process(None)


class CodeStampTests(unittest.TestCase):
    def test_stamp_moves_with_content(self):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "usage.py")
            with open(path, "w", encoding="utf-8") as fh:
                fh.write("one")
            first = usage.code_stamp("/none", files=[path])
            with open(path, "w", encoding="utf-8") as fh:
                fh.write("two")
            second = usage.code_stamp("/none", files=[path])
        self.assertNotEqual(first, second)

    def test_a_missing_file_is_stable(self):
        missing = ["/no/such/watcher-file"]
        self.assertEqual(usage.code_stamp("/none", files=missing),
                         usage.code_stamp("/none", files=missing))


class SelfRestartTests(unittest.TestCase):
    def test_a_changed_stamp_asks_for_a_restart(self):
        stamps = iter(["one", "one", "two"])
        watcher = usage.FocusWatcher(dry_run=True,
                                     code_stamp=lambda: next(stamps))
        watcher.log = mock.Mock()
        with mock.patch.object(usage.core, "git_update_in_progress",
                               return_value=False):
            self.assertFalse(watcher._check_restart())
            self.assertTrue(watcher._check_restart())
        self.assertTrue(watcher.restart_requested)
        self.assertTrue(watcher.stop.is_set())

    def test_a_pull_in_flight_waits(self):
        stamps = iter(["one", "two"])
        watcher = usage.FocusWatcher(dry_run=True,
                                     code_stamp=lambda: next(stamps))
        watcher.log = mock.Mock()
        with mock.patch.object(usage.core, "git_update_in_progress",
                               return_value=True):
            self.assertFalse(watcher._check_restart())
        self.assertFalse(watcher.restart_requested)

    def test_without_a_stamp_it_never_restarts(self):
        watcher = usage.FocusWatcher(dry_run=True)
        self.assertFalse(watcher._check_restart())


if __name__ == "__main__":
    unittest.main()

"""The Browse local control socket: validation, server, single instance and read.

These cover the pure pieces without Qt or a display:

    python3 -m unittest discover -s desktop/tests -p 'test_browse_control.py'
"""

import json
import os
import socket
import stat
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import browser  # noqa: E402


def _args(**kwargs):
    values = {"url": "", "mode": "browse", "check": False}
    values.update(kwargs)
    return type("Args", (), values)()


class ControlPathTests(unittest.TestCase):
    def test_environment_override(self):
        with mock.patch.dict(os.environ, {browser.CONTROL_SOCKET_ENV: "/tmp/ctl.sock"}):
            self.assertEqual(browser.control_socket_path(), "/tmp/ctl.sock")

    def test_default_under_state_dir(self):
        with mock.patch.dict(os.environ, {browser.CONTROL_SOCKET_ENV: ""}), \
                mock.patch.object(browser, "state_dir", return_value="/state"):
            self.assertEqual(
                browser.control_socket_path(),
                os.path.join("/state", browser.CONTROL_SOCKET_NAME))


class RequestValidationTests(unittest.TestCase):
    def test_open_normalises_a_bare_host(self):
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "open", "url": "facebook.com"}))
        self.assertIsNone(error)
        self.assertEqual(request, {"cmd": "open", "url": "https://facebook.com",
                                   "new_tab": True})

    def test_navigate_is_open_and_new_tab_is_kept(self):
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "navigate", "url": "https://example.com/a",
                        "new_tab": False}))
        self.assertIsNone(error)
        self.assertEqual(request["cmd"], "open")
        self.assertFalse(request["new_tab"])

    def test_open_refuses_bad_addresses(self):
        for url in ("", "javascript:alert(1)", "file:///etc/passwd", "not a url"):
            request, error = browser.control_parse_request(
                json.dumps({"cmd": "open", "url": url}))
            self.assertIsNone(request, url)
            self.assertTrue(error, url)

    def test_new_tab_must_be_a_bool(self):
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "open", "url": "https://example.com", "new_tab": "yes"}))
        self.assertIsNone(request)
        self.assertIn("new_tab", error)

    def test_read_and_snapshot_share_one_read_only_command(self):
        for cmd in ("read", "snapshot"):
            request, error = browser.control_parse_request(json.dumps({"cmd": cmd}))
            self.assertIsNone(error)
            self.assertEqual(request, {"cmd": "read"})

    def test_click_fill_type_scroll_and_history(self):
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "click", "target": "b3"}))
        self.assertIsNone(error)
        self.assertEqual(request, {"cmd": "click", "target": "b3"})
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "fill", "target": "f1", "text": "Donnie Darko"}))
        self.assertIsNone(error)
        self.assertEqual(request["cmd"], "fill")
        self.assertEqual(request["text"], "Donnie Darko")
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "type", "target": "f1", "text": " more"}))
        self.assertEqual(request["cmd"], "type")
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "scroll", "direction": "up", "amount": "5"}))
        self.assertEqual(request, {"cmd": "scroll", "direction": "up", "amount": 5})
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "scroll", "direction": "forward", "amount": 99}))
        self.assertEqual(request["direction"], "down")
        self.assertEqual(request["amount"], 20)
        for cmd in ("back", "forward", "reload"):
            request, error = browser.control_parse_request(json.dumps({"cmd": cmd}))
            self.assertEqual(request, {"cmd": cmd})

    def test_search_and_expect(self):
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "search", "query": "Donnie Darko Tubi"}))
        self.assertIsNone(error)
        self.assertEqual(request, {"cmd": "search", "query": "Donnie Darko Tubi"})
        request, error = browser.control_parse_request(json.dumps({
            "cmd": "click", "target": "b3",
            "expect": {"url_contains": "tubitv", "title_contains": "Donnie"},
        }))
        self.assertIsNone(error)
        self.assertEqual(request["expect"]["url_contains"], "tubitv")

    def test_hover_select_and_key_requests(self):
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "hover", "target": "b2"}))
        self.assertIsNone(error)
        self.assertEqual(request, {"cmd": "hover", "target": "b2"})
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "select", "target": "f2", "text": "HD"}))
        self.assertIsNone(error)
        self.assertEqual(request, {"cmd": "select", "target": "f2", "text": "HD"})
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "select", "target": "f2", "value": "hd"}))
        self.assertIsNone(error)
        self.assertEqual(request["text"], "hd")
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "key", "key": "Enter"}))
        self.assertIsNone(error)
        self.assertEqual(request, {"cmd": "key", "key": "enter"})
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "key", "key": "Tab", "mods": "shift"}))
        self.assertIsNone(error)
        self.assertEqual(request, {"cmd": "key", "key": "tab", "mods": ["shift"]})
        request, error = browser.control_parse_request(
            json.dumps({"cmd": "key", "name": "down", "modifiers": ["shift"]}))
        self.assertIsNone(error)
        self.assertEqual(request["key"], "down")
        cases = [
            {"cmd": "key"},
            {"cmd": "key", "key": "f13"},
            {"cmd": "key", "key": "Delete"},
            {"cmd": "key", "key": "Backspace"},
            {"cmd": "key", "key": "a", "mods": "ctrl"},
            {"cmd": "key", "key": "a", "mods": "alt"},
            {"cmd": "key", "key": "tab", "mods": "super"},
            {"cmd": "hover"},
            {"cmd": "select", "target": "f2"},
            {"cmd": "select", "text": "HD"},
        ]
        for payload in cases:
            request, error = browser.control_parse_request(json.dumps(payload))
            self.assertIsNone(request, payload)
            self.assertTrue(error, payload)

    def test_action_requests_need_their_fields(self):
        cases = [
            {"cmd": "click"},
            {"cmd": "fill", "target": "f1"},
            {"cmd": "fill", "text": "x"},
            {"cmd": "type", "target": "f1", "text": 5},
            {"cmd": "scroll", "direction": "sideways"},
            {"cmd": "scroll", "amount": "lots"},
            {"cmd": "search"},
            {"cmd": "read", "expect": {"other": "x"}},
            {"cmd": "click", "target": "b3", "expect": "nope"},
        ]
        for payload in cases:
            request, error = browser.control_parse_request(json.dumps(payload))
            self.assertIsNone(request, payload)
            self.assertTrue(error, payload)

    def test_focus_and_ping(self):
        self.assertEqual(browser.control_parse_request('{"cmd":"focus"}'), ({"cmd": "focus"}, None))
        self.assertEqual(browser.control_parse_request('{"cmd":"ping"}'), ({"cmd": "ping"}, None))

    def test_tabs_switch_new_and_close_requests(self):
        self.assertEqual(browser.control_parse_request('{"cmd":"tabs"}'),
                         ({"cmd": "tabs"}, None))
        self.assertEqual(browser.control_parse_request('{"cmd":"switch_tab","target":2}'),
                         ({"cmd": "switch_tab", "target": 2}, None))
        self.assertEqual(browser.control_parse_request('{"cmd":"switch_tab","target":"Red Green"}'),
                         ({"cmd": "switch_tab", "target": "Red Green"}, None))
        self.assertEqual(browser.control_parse_request('{"cmd":"close_tab"}'),
                         ({"cmd": "close_tab"}, None))
        self.assertEqual(browser.control_parse_request('{"cmd":"new_tab","url":"example.com"}'),
                         ({"cmd": "new_tab", "url": "https://example.com"}, None))
        self.assertEqual(browser.control_parse_request('{"cmd":"new_tab"}'),
                         ({"cmd": "new_tab"}, None))
        for payload in ({"cmd": "switch_tab"}, {"cmd": "switch_tab", "target": True},
                        {"cmd": "new_tab", "url": "ftp://example.com"}):
            request, error = browser.control_parse_request(json.dumps(payload))
            self.assertIsNone(request, payload)
            self.assertTrue(error, payload)

    def test_wait_for_find_and_media_requests(self):
        request, error = browser.control_parse_request(
            '{"cmd":"wait_for","text":"Now playing","timeout":10}')
        self.assertIsNone(error)
        self.assertEqual(request, {"cmd": "wait_for",
                                   "want": {"text_contains": "Now playing"}, "timeout": 10})
        request, _ = browser.control_parse_request(
            '{"cmd":"wait","url_contains":"tubi","label":"Play","timeout":999}')
        self.assertEqual(request["timeout"], 60)
        self.assertEqual(request["want"]["label"], "Play")
        self.assertEqual(browser.control_parse_request('{"cmd":"find","query":"episode"}'),
                         ({"cmd": "find", "query": "episode", "next": False}, None))
        self.assertEqual(browser.control_parse_request('{"cmd":"media","action":"full-screen"}'),
                         ({"cmd": "media", "action": "fullscreen"}, None))
        self.assertEqual(browser.control_parse_request('{"cmd":"media","media_action":"stop"}'),
                         ({"cmd": "media", "action": "pause"}, None))
        for payload in ({"cmd": "wait_for"}, {"cmd": "wait_for", "timeout": "soon"},
                        {"cmd": "wait_for", "text": 3},
                        {"cmd": "find"}, {"cmd": "find", "query": "x", "next": "yes"},
                        {"cmd": "media"}, {"cmd": "media", "action": "rewind"}):
            request, error = browser.control_parse_request(json.dumps(payload))
            self.assertIsNone(request, payload)
            self.assertTrue(error, payload)

    def test_resolve_tab_target_by_index_or_unique_text(self):
        tabs = [{"index": 0, "title": "Tubi", "url": "https://tubitv.com/", "active": True},
                {"index": 1, "title": "Red Green S1E4", "url": "https://tubitv.com/shows/1", "active": False},
                {"index": 2, "title": "News", "url": "https://example.com/news", "active": False}]
        self.assertEqual(browser.resolve_tab_target(tabs, 1), (1, None))
        self.assertEqual(browser.resolve_tab_target(tabs, "red green"), (1, None))
        self.assertEqual(browser.resolve_tab_target(tabs, "tubitv.com/shows"), (1, None))
        _, error = browser.resolve_tab_target(tabs, "tubitv")
        self.assertIn("More than one tab", error)
        _, error = browser.resolve_tab_target(tabs, 9)
        self.assertIn("no tab 9", error)
        _, error = browser.resolve_tab_target(tabs, "missing")
        self.assertTrue(error)

    def test_snapshot_media_and_wait_match(self):
        media = browser.snapshot_media([
            {"kind": "video", "label": " Show ", "paused": False, "muted": True,
             "time": 42.7, "duration": 1800},
            {"kind": "track", "paused": True},
            {"kind": "audio", "paused": True, "muted": False, "time": "x", "duration": None},
        ])
        self.assertEqual(len(media), 2)
        self.assertEqual(media[0], {"kind": "video", "label": "Show", "paused": False,
                                    "muted": True, "time": 42, "duration": 1800})
        self.assertEqual(media[1]["time"], 0)
        snap = {"url": "https://tubitv.com/shows/1", "title": "Now Playing",
                "text": "Season 1 Episode 4", "controls": [{"label": "Play"}]}
        self.assertTrue(browser.wait_want_match(
            snap, {"text_contains": "episode 4", "label": "play"}))
        self.assertFalse(browser.wait_want_match(
            snap, {"text_contains": "episode 4", "title_contains": "news"}))
        payload = browser.snapshot_payload("https://x/", "T", False, "body", media=media)
        self.assertEqual(payload["media"], media)
        self.assertFalse(payload["focused"])
        focused = browser.snapshot_payload("https://x/", "T", False, "body", focused=True)
        self.assertTrue(focused["focused"])

    def test_seek_and_download_requests(self):
        self.assertEqual(browser.control_parse_request(
            '{"cmd":"media","action":"seek","position":120}'),
            ({"cmd": "media", "action": "seek", "position": 120.0}, None))
        self.assertEqual(browser.control_parse_request(
            '{"cmd":"media","action":"seek","percent":50}'),
            ({"cmd": "media", "action": "seek", "percent": 50.0}, None))
        self.assertEqual(browser.control_parse_request(
            '{"cmd":"download","url":"example.com/report.pdf","filename":"report.pdf"}'),
            ({"cmd": "download", "url": "https://example.com/report.pdf",
              "filename": "report.pdf"}, None))
        self.assertEqual(browser.control_parse_request(
            '{"cmd":"download","target":"b3"}'),
            ({"cmd": "download", "target": "b3"}, None))
        for payload in ({"cmd": "media", "action": "seek"},
                        {"cmd": "media", "action": "seek", "position": "soon"},
                        {"cmd": "download"},
                        {"cmd": "download", "url": "ftp://example.com/x"},
                        {"cmd": "download", "target": 3}):
            request, error = browser.control_parse_request(json.dumps(payload))
            self.assertIsNone(request, payload)
            self.assertTrue(error, payload)

    def test_bad_requests_are_refused(self):
        cases = ["", "not json", "[]", "{}", '{"cmd":"eval"}',
                 json.dumps({"cmd": "open"}),
                 json.dumps({"cmd": "x" * (browser.CONTROL_MAX_REQUEST + 1)})]
        for raw in cases:
            request, error = browser.control_parse_request(raw)
            self.assertIsNone(request, raw[:40])
            self.assertTrue(error, raw[:40])

    def test_snapshot_payload_caps_text(self):
        payload = browser.snapshot_payload("https://example.com/", "Example",
                                           True, "x" * 20, limit=5)
        self.assertEqual(payload["text"], "xxxxx")
        self.assertTrue(payload["truncated"])
        self.assertEqual(payload["url"], "https://example.com/")
        self.assertEqual(payload["title"], "Example")
        self.assertTrue(payload["loading"])
        self.assertEqual(payload["controls"], [])
        pay = browser.snapshot_payload(None, None, None, None)
        self.assertEqual(pay["url"], "")
        self.assertFalse(pay["truncated"])

    def test_snapshot_controls_are_sanitized_and_capped(self):
        raw = [
            {"key": "b1", "role": "button", "label": "  Search   now ", "field": False},
            {"key": "f1", "role": "textbox", "label": "Query", "field": True,
             "value": "a" * 300},
            {"key": "x9", "role": "button", "label": "bad key"},
            {"key": "b1", "role": "button", "label": "duplicate"},
            {"key": "b2", "role": "link", "label": "Film",
             "href": "https://tubitv.com/movies/1", "checked": 1},
            "not a dict",
        ]
        out = browser.snapshot_controls(raw)
        self.assertEqual([c["key"] for c in out], ["b1", "f1", "b2"])
        self.assertEqual(out[0]["label"], "Search now")
        self.assertEqual(len(out[1]["value"]), 140)
        self.assertTrue(out[1]["field"])
        self.assertEqual(out[2]["href"], "https://tubitv.com/movies/1")
        self.assertTrue(out[2]["checked"])
        self.assertEqual(len(browser.snapshot_controls(raw, limit=1)), 1)

    def test_snapshot_controls_keep_select_options(self):
        raw = [{
            "key": "f2", "role": "select", "label": "Quality", "field": True,
            "value": "auto", "options": [
                {"label": "Auto", "value": "auto", "selected": True},
                {"label": "HD", "value": "hd"},
                {"label": "", "value": ""},
                "bad option",
            ],
        }]
        out = browser.snapshot_controls(raw)
        self.assertEqual(out[0]["role"], "select")
        self.assertEqual([o["value"] for o in out[0]["options"]], ["auto", "hd"])
        self.assertTrue(out[0]["options"][0]["selected"])
        self.assertNotIn("selected", out[0]["options"][1])

    def test_resolve_control_target_by_key_or_unique_label(self):
        controls = [
            {"key": "b1", "label": "Search"},
            {"key": "b2", "label": "Play"},
            {"key": "b3", "label": "Play trailer"},
        ]
        self.assertEqual(browser.resolve_control_target(controls, "b2"), ("b2", None))
        self.assertEqual(browser.resolve_control_target(controls, "search"), ("b1", None))
        self.assertEqual(browser.resolve_control_target(controls, "Play"), ("b2", None))
        key, error = browser.resolve_control_target(controls, "Pla")
        self.assertIsNone(key)
        self.assertIn("More than one", error)
        key, error = browser.resolve_control_target(controls, "b9")
        self.assertIsNone(key)
        self.assertIn("read the page again", error)
        key, error = browser.resolve_control_target(controls, "missing")
        self.assertIsNone(key)
        self.assertIn("could not find", error)

    def test_destructive_labels_and_expect_check(self):
        for label in ("Delete", "Buy now", "Sign out", "Pay"):
            self.assertTrue(browser.control_is_destructive({"label": label}), label)
        for label in ("Search", "Play", "Sign in"):
            self.assertFalse(browser.control_is_destructive({"label": label}), label)
        snap = browser.snapshot_payload(
            "https://tubitv.com/movies/1", "Donnie Darko", False, "Watch now")
        result = browser.control_expect_check(snap, {
            "url_contains": "tubitv", "title_contains": "donnie",
            "text_contains": "watch"})
        self.assertEqual(result["verified"], 1)
        self.assertEqual(result["verify_miss"], [])
        result = browser.control_expect_check(snap, {"title_contains": "Other"})
        self.assertEqual(result["verified"], 0)
        self.assertEqual(result["verify_miss"], ["title_contains"])
        self.assertEqual(browser.control_expect_check(snap, {}), {})


class ServerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = os.path.join(self.tmp.name, "ctl.sock")
        self.seen = []

    def _handler(self, request):
        self.seen.append(request)
        if request["cmd"] == "ping":
            return {"ok": True, "app": "fake"}
        if request["cmd"] == "read":
            return browser.snapshot_payload(
                "https://example.com/", "Example", False, "Hello page")
        return {"ok": True}

    def _start(self):
        listener = browser.control_listen(self.path)
        self.assertIsNotNone(listener)
        server = browser.BrowseControlServer.start_listener(
            listener, self.path, self._handler)
        self.addCleanup(server.stop)
        return server

    def _raw(self, payload):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(2.0)
        try:
            sock.connect(self.path)
            sock.sendall(payload)
            raw = b""
            while b"\n" not in raw and len(raw) < 65536:
                chunk = sock.recv(4096)
                if not chunk:
                    break
                raw += chunk
        finally:
            sock.close()
        return json.loads(raw.split(b"\n", 1)[0].decode("utf-8"))

    def test_socket_is_user_only(self):
        self._start()
        self.assertEqual(stat.S_IMODE(os.stat(self.path).st_mode), 0o600)

    def test_round_trip_ping_and_read(self):
        self._start()
        ping = browser.control_request({"cmd": "ping"}, socket_path=self.path)
        self.assertEqual(ping, {"ok": True, "app": "fake"})
        for cmd in ("read", "snapshot"):
            answer = browser.control_request({"cmd": cmd}, socket_path=self.path)
            self.assertTrue(answer["ok"])
            self.assertEqual(answer["title"], "Example")
            self.assertEqual(answer["text"], "Hello page")
        self.assertEqual([r["cmd"] for r in self.seen], ["ping", "read", "read"])

    def test_bad_json_and_unknown_command_answer_with_an_error(self):
        self._start()
        bad = self._raw(b"not json\n")
        self.assertFalse(bad["ok"])
        self.assertTrue(bad["error"])
        unknown = self._raw(b'{"cmd":"eval"}\n')
        self.assertFalse(unknown["ok"])
        self.assertIn("unknown", unknown["error"])

    def test_a_live_listener_keeps_its_socket(self):
        self._start()
        self.assertIsNone(browser.control_listen(self.path))

    def test_a_stale_socket_file_is_replaced(self):
        stale = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        stale.bind(self.path)
        stale.close()
        self.assertTrue(os.path.exists(self.path))
        listener = browser.control_listen(self.path)
        try:
            self.assertIsNotNone(listener)
        finally:
            listener.close()
            os.unlink(self.path)

    def test_forward_to_running_sends_open_or_focus(self):
        self._start()
        answer = browser.forward_to_running(_args(url="example.com"),
                                            socket_path=self.path)
        self.assertTrue(answer["ok"])
        self.assertEqual(self.seen[-1], {"cmd": "open", "url": "https://example.com",
                                         "new_tab": True})
        answer = browser.forward_to_running(_args(), socket_path=self.path)
        self.assertTrue(answer["ok"])
        self.assertEqual(self.seen[-1], {"cmd": "focus"})

    def test_measure_and_check_never_forward(self):
        self._start()
        self.assertIsNone(browser.forward_to_running(
            _args(url="https://example.com", mode="measure"), socket_path=self.path))
        self.assertIsNone(browser.forward_to_running(
            _args(url="https://example.com", check=True), socket_path=self.path))
        self.assertEqual(self.seen, [])

    def test_invalid_address_is_not_forwarded(self):
        self._start()
        self.assertIsNone(browser.forward_to_running(
            _args(url="not a url"), socket_path=self.path))
        self.assertEqual(self.seen, [])

    def test_no_listener_returns_none(self):
        missing = os.path.join(self.tmp.name, "missing.sock")
        self.assertIsNone(browser.forward_to_running(
            _args(url="https://example.com"), socket_path=missing))
        self.assertIsNone(browser.control_request({"cmd": "ping"},
                                                   socket_path=missing))


if __name__ == "__main__":
    unittest.main()

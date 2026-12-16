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


if __name__ == "__main__":
    unittest.main()

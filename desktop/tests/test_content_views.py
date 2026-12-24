"""Per-window content views: plan, solo URL, binding title and visibility.

Runs without a compositor or Qt: the module is pure planning over the rows the
Manager page reports.

    python3 -m unittest discover -s desktop/tests -p 'test_content_views.py'
"""

import os
import sys
import unittest
from urllib.parse import parse_qs, urlparse

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import content_views  # noqa: E402


class SoloUrlTests(unittest.TestCase):
    def test_window_stamp(self):
        self.assertEqual(content_views.window_stamp("window_1700001"), "1700001")
        self.assertEqual(content_views.window_stamp("window_abc"), "")
        self.assertEqual(content_views.window_stamp("page_mail_0"), "")
        self.assertEqual(content_views.window_stamp(""), "")

    def test_solo_url_carries_app_timestamp_and_state(self):
        url = content_views.solo_url(
            "https://table:3040/manager",
            {"id": "window_1700001", "app": "terminal",
             "terminal_id": "t1", "window_id": "w2", "workspace": "ws-main"})
        parsed = urlparse(url)
        self.assertEqual(parsed.scheme, "https")
        self.assertEqual(parsed.netloc, "table:3040")
        self.assertEqual(parsed.path, "/manager")
        query = parse_qs(parsed.query)
        self.assertEqual(query["solo"], ["1"])
        self.assertEqual(query["app"], ["terminal"])
        self.assertEqual(query["timestamp"], ["1700001"])
        self.assertEqual(query["browser_tab_id"], ["solo_1700001"])
        self.assertEqual(query["terminal_id"], ["t1"])
        self.assertEqual(query["window_id"], ["w2"])
        self.assertEqual(query["workspace"], ["ws-main"])

    def test_solo_url_refuses_bad_base_or_row(self):
        self.assertEqual(content_views.solo_url("", {"id": "window_1",
                                                      "app": "mail"}), "")
        self.assertEqual(content_views.solo_url("file:///tmp/x",
                                                {"id": "window_1",
                                                 "app": "mail"}), "")
        self.assertEqual(content_views.solo_url(
            "https://box/manager", {"id": "page_0", "app": "mail"}), "")
        self.assertEqual(content_views.solo_url(
            "https://box/manager", {"id": "window_1", "app": ""}), "")


class RowStampTests(unittest.TestCase):
    def test_row_stamp_prefers_the_window_id_then_a_stamp_field(self):
        self.assertEqual(content_views.row_stamp({"id": "window_42"}), "42")
        self.assertEqual(content_views.row_stamp(
            {"id": "assistant_view", "stamp": " 1700000000 "}),
            "1700000000")
        self.assertEqual(content_views.row_stamp(
            {"id": "custom", "timestamp": "88"}), "88")
        self.assertEqual(content_views.row_stamp({"id": "custom",
                                                  "stamp": "0"}), "")
        self.assertEqual(content_views.row_stamp({"id": "custom",
                                                  "stamp": "bad"}), "")
        self.assertEqual(content_views.row_stamp(None), "")

    def test_solo_url_and_plan_accept_a_stamp_field(self):
        row = {"id": "assistant_view", "app": "assistant",
               "title": "Guide", "stamp": "1700000000"}
        url = content_views.solo_url("https://box/manager", row)
        query = parse_qs(urlparse(url).query)
        self.assertEqual(query["timestamp"], ["1700000000"])
        self.assertEqual(query["browser_tab_id"], ["solo_1700000000"])
        plan = content_views.plan([row], [])
        self.assertEqual([r["id"] for r in plan["open"]],
                         ["assistant_view"])
        plan = content_views.plan([
            {"id": "plain", "app": "mail", "stamp": ""},
        ], [])
        self.assertEqual(plan["open"], [])


class SurfaceTitleTests(unittest.TestCase):
    def test_title_binds_row_and_collapses_whitespace(self):
        self.assertEqual(
            content_views.surface_title(
                {"id": "window_10", "title": "  Inbox\n mail  "}),
            "jawnos-window:window_10 Inbox mail")
        self.assertEqual(
            content_views.surface_title({"id": "window_10", "app": "mail"}),
            "jawnos-window:window_10 mail")
        self.assertEqual(content_views.surface_title({"id": ""}), "")

    def test_should_show_honours_visible_and_occluded(self):
        self.assertTrue(content_views.should_show(
            {"visible": True, "occluded": False}))
        self.assertFalse(content_views.should_show(
            {"visible": True, "occluded": True}))
        self.assertFalse(content_views.should_show(
            {"visible": False, "occluded": False}))
        self.assertFalse(content_views.should_show(None))


class PlanTests(unittest.TestCase):
    def test_plan_opens_updates_and_closes(self):
        rows = [
            {"id": "window_1", "app": "mail", "title": "Inbox"},
            {"id": "window_2", "app": "notes", "title": "Notes"},
            {"id": "window_2", "app": "notes", "title": "duplicate"},
            {"id": "page_bad", "app": "mail", "title": "no stamp"},
            {"id": "window_3", "app": "", "title": "no app"},
            "not a row",
        ]
        plan = content_views.plan(rows, ["window_2", "window_gone"])
        self.assertEqual([r["id"] for r in plan["open"]], ["window_1"])
        self.assertEqual([r["id"] for r in plan["update"]], ["window_2"])
        self.assertEqual(plan["update"][0]["title"], "Notes")
        self.assertEqual(plan["close"], ["window_gone"])

    def test_plan_closes_everything_when_no_rows(self):
        plan = content_views.plan([], ["window_1", "window_2"])
        self.assertEqual(plan["open"], [])
        self.assertEqual(plan["close"], ["window_1", "window_2"])


if __name__ == "__main__":
    unittest.main()

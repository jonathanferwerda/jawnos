#!/usr/bin/env python3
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


class EngineSelectionTests(unittest.TestCase):
    def test_default_engine_is_qt(self):
        self.assertEqual(content_views.view_engine({}, {}), "qt")
        self.assertEqual(content_views.view_engine(None, {}), "qt")
        self.assertFalse(content_views.jawn_web_enabled({}, {}))

    def test_env_selects_jawn_web_and_overrides_the_setting(self):
        env = {"JAWNOS_CONTENT_VIEW_ENGINE": "jawn-web"}
        self.assertEqual(content_views.view_engine({}, env), "jawn-web")
        self.assertEqual(
            content_views.view_engine({"content_view_engine": "qt"}, env),
            "jawn-web")
        self.assertEqual(
            content_views.view_engine({}, {"JAWNOS_CONTENT_VIEW_ENGINE": "jawn_web"}),
            "jawn-web")
        # The display name (job 649) is an alias spelling, stored as jawn-web.
        self.assertEqual(
            content_views.view_engine({}, {"JAWNOS_CONTENT_VIEW_ENGINE": "jawnternet"}),
            "jawn-web")
        self.assertTrue(content_views.jawn_web_enabled({}, env))

    def test_setting_selects_jawn_web_and_unknown_falls_back_to_qt(self):
        self.assertEqual(
            content_views.view_engine({"content_view_engine": "jawn-web"}, {}),
            "jawn-web")
        self.assertEqual(
            content_views.view_engine({"content_view_engine": "mystery"}, {}),
            "qt")
        self.assertEqual(
            content_views.view_engine({}, {"JAWNOS_CONTENT_VIEW_ENGINE": "mystery"}),
            "qt")


class RowSizeTests(unittest.TestCase):
    def test_row_size_uses_reported_box_with_floor_and_default(self):
        self.assertEqual(content_views.row_size({"w": 500, "h": 400}), (500, 400))
        self.assertEqual(content_views.row_size({"width": 700, "height": 500}),
                         (700, 500))
        self.assertEqual(content_views.row_size({"w": 100, "h": 50}), (240, 160))
        self.assertEqual(content_views.row_size({}), (480, 320))
        self.assertEqual(content_views.row_size({"w": "bad", "h": None}),
                         (480, 320))


class JawnWebArgvTests(unittest.TestCase):
    def test_host_argv_selects_a_content_view_for_the_row(self):
        row = {"id": "window_10", "app": "mail", "title": "Inbox",
               "w": 500, "h": 400}
        argv = content_views.jawn_web_host_argv(
            "/staged/jawn-web", "jawnjs",
            "http://127.0.0.1:9000/manager?solo=1", row)
        self.assertEqual(argv[0], "/staged/jawn-web")
        self.assertEqual(argv[1], "host")
        self.assertIn("--content-view", argv)
        self.assertEqual(argv[argv.index("--app-id") + 1], "jawnos-window:window_10")
        self.assertEqual(argv[argv.index("--runtime") + 1], "jawnjs")
        self.assertIn("--first-party", argv)
        self.assertIn("--route-bridge", argv)
        self.assertEqual(argv[argv.index("--url") + 1],
                         "http://127.0.0.1:9000/manager?solo=1")
        self.assertEqual(argv[argv.index("--title") + 1],
                         "jawnos-window:window_10 Inbox")
        self.assertEqual(argv[argv.index("--width") + 1], "500")
        self.assertEqual(argv[argv.index("--height") + 1], "400")

    def test_host_argv_is_empty_without_host_or_id(self):
        row = {"id": "window_10", "app": "mail"}
        self.assertEqual(content_views.jawn_web_host_argv("", "jawnjs", "u", row), [])
        self.assertEqual(content_views.jawn_web_host_argv("/h", "jawnjs", "u", {}), [])

    def test_solo_query_matches_solo_url(self):
        row = {"id": "window_10", "app": "mail", "terminal_id": "t1"}
        query = content_views.solo_query(row)
        self.assertIn("solo=1", query)
        self.assertIn("app=mail", query)
        self.assertIn("timestamp=10", query)
        self.assertIn("browser_tab_id=solo_10", query)
        self.assertIn("terminal_id=t1", query)
        url = content_views.solo_url("https://box/manager", row)
        self.assertTrue(url.endswith("?" + query))


class SelfReportTests(unittest.TestCase):
    def test_self_report_marker_enables_host_windows_on_a_solo_view(self):
        js = content_views.self_report_js()
        self.assertIn("window.JawnDesktop.hostWindows = true", js)
        self.assertIn("window.JawnDesktop.hostSoloView = true", js)

    def test_merge_rows_deduplicates_by_id_and_accepts_snapshots(self):
        merged = content_views.merge_rows(
            {"windows": [{"id": "window_1", "app": "mail"},
                          {"id": "window_2", "app": "notes"}]},
            [{"id": "window_1", "app": "mail", "title": "Inbox"},
             {"id": "window_3", "app": "clock"},
             "not a row"])
        self.assertEqual([r["id"] for r in merged],
                         ["window_1", "window_2", "window_3"])
        self.assertEqual(merged[0]["title"], "Inbox")

    def test_rows_covered_requires_a_self_report_for_every_row(self):
        rows = [{"id": "window_1", "app": "mail"},
                {"id": "window_2", "app": "notes"}]
        reports = {"window_1": [{"id": "window_1", "app": "mail"}]}
        self.assertFalse(content_views.rows_covered(rows, reports))
        reports["window_2"] = [{"id": "window_2", "app": "notes"}]
        self.assertTrue(content_views.rows_covered(rows, reports))
        self.assertFalse(content_views.rows_covered([], reports))

    def test_rows_covered_ignores_hidden_uncoverable_rows(self):
        rows = [{"id": "window_1", "app": "mail"},
                {"id": "assistant_view", "app": "assistant",
                 "visible": False}]
        reports = {"window_1": [{"id": "window_1", "app": "mail"}]}
        self.assertTrue(content_views.rows_covered(rows, reports))
        visible_plain = rows + [{"id": "page_bad", "app": "mail",
                                 "visible": True}]
        self.assertFalse(content_views.rows_covered(visible_plain, reports))
        hidden_plain_empty = [{"id": "assistant_view", "app": "assistant",
                               "visible": False}]
        self.assertFalse(content_views.rows_covered(hidden_plain_empty, reports))

    def test_view_ident_for_maps_an_open_view_to_its_row(self):
        view_obj = object()
        views = {"window_1": {"view": view_obj},
                 "window_2": {"view": None}}
        self.assertEqual(content_views.view_ident_for(views, view_obj),
                         "window_1")
        self.assertEqual(content_views.view_ident_for(views, None), "")
        self.assertEqual(content_views.view_ident_for(views, object()), "")

    def test_saved_window_rows_read_the_tab_window_storage(self):
        raw = {
            "mail||ws-main": {
                "type": "window", "app": "mail", "left": "40",
                "top": "70", "width": "500", "height": "400",
                "timestamp": "123", "zindex": "7", "ws_visible": "yes",
            },
            "notes||ws-main": {
                "type": "window", "app": "notes", "timestamp": "",
            },
            "broken": {"type": "window", "app": "", "timestamp": "9"},
            "window_stacks": {"piles": []},
        }
        rows = content_views.saved_window_rows(raw)
        self.assertEqual(len(rows), 1)
        row = rows[0]
        self.assertEqual(row["id"], "window_123")
        self.assertEqual((row["app"], row["x"], row["y"], row["w"], row["h"]),
                         ("mail", 40, 70, 500, 400))
        self.assertTrue(row["visible"])
        self.assertEqual(content_views.saved_window_rows("not json"), [])


if __name__ == "__main__":
    unittest.main()

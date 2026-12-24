"""Sway window list for the JawnOS session bar (jawnos-shell).

These cover the pure window-selection helper without a compositor or Qt:

    python3 -m unittest discover -s desktop/tests -p 'test_shell_windows.py'
"""

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import shell  # noqa: E402


def tree():
    return {
        "type": "root",
        "nodes": [
            {
                "type": "output",
                "name": "DP-3",
                "nodes": [
                    {
                        "type": "workspace",
                        "name": "1",
                        "nodes": [
                            {"type": "con", "id": 10, "app_id": "jawnos",
                             "name": "JawnOS", "pid": 1, "visible": True,
                             "focused": False, "scratchpad_state": "none",
                             "floating": "auto_off"},
                            {"type": "con", "id": 11, "app_id": "foot",
                             "name": "~/jawnos - foot", "pid": 2, "visible": True,
                             "focused": True, "scratchpad_state": "none",
                             "floating": "auto_off"},
                            {"type": "con", "id": 12, "app_id": "", "name": "Zed",
                             "pid": 3, "visible": True, "focused": False,
                             "scratchpad_state": "none",
                             "window_properties": {"class": "dev.zed.Zed",
                                                   "instance": "zed"}},
                            {"type": "con", "id": 13, "app_id": "jawnos-session",
                             "name": "JawnOS", "pid": 4, "visible": True},
                            {"type": "floating_con", "id": 14,
                             "app_id": "jawnos-voice-widget", "name": "Jawn",
                             "pid": 5, "visible": True, "focused": True},
                            {"type": "con", "id": 15, "app_id": "scratch-app",
                             "name": "Scratch", "pid": 6, "visible": True,
                             "scratchpad_state": "fresh"},
                            {"type": "con", "id": 16, "app_id": "hidden-app",
                             "name": "Hidden", "pid": 7, "visible": False},
                            {"type": "floating_con", "id": 18,
                             "app_id": "org.gnome.Nautilus", "name": "Home",
                             "pid": 8, "visible": True, "focused": False,
                             "floating": "user_on",
                             "scratchpad_state": "none"},
                        ],
                    },
                    {
                        "type": "workspace",
                        "name": "2",
                        "nodes": [
                            {"type": "con", "id": 17, "app_id": "other-desk",
                             "name": "Other", "pid": 9, "visible": False},
                        ],
                    },
                ],
            }
        ],
    }


class WindowListTests(unittest.TestCase):
    def test_visible_windows_in_tree_order(self):
        rows = shell.sway_windows(tree())
        self.assertEqual([r["id"] for r in rows], [10, 11, 12, 18])
        self.assertEqual([r["app"] for r in rows],
                         ["jawnos", "foot", "dev.zed.Zed", "org.gnome.Nautilus"])

    def test_focused_and_floating_flags(self):
        rows = {r["id"]: r for r in shell.sway_windows(tree())}
        self.assertTrue(rows[11]["focused"])
        self.assertFalse(rows[11]["floating"])
        self.assertTrue(rows[18]["floating"])
        self.assertFalse(rows[10]["focused"])

    def test_panel_widgets_and_scratchpad_are_skipped(self):
        ids = {r["id"] for r in shell.sway_windows(tree())}
        self.assertNotIn(13, ids)   # jawnos-session (the bar)
        self.assertNotIn(14, ids)   # jawnos-voice-widget
        self.assertNotIn(15, ids)   # scratchpad
        self.assertNotIn(16, ids)   # hidden
        self.assertNotIn(17, ids)   # another workspace

    def test_custom_skip_list(self):
        rows = shell.sway_windows(
            tree(), skip_apps=("jawnos", "jawnos-session", "jawnos-voice-widget"))
        self.assertEqual([r["id"] for r in rows], [11, 12, 18])

    def test_bad_tree(self):
        self.assertEqual(shell.sway_windows(None), [])
        self.assertEqual(shell.sway_windows([]), [])
        self.assertEqual(shell.sway_windows({}), [])

    def test_compositor_bar_rows_skip_panel_apps(self):
        rows = shell.bar_windows([
            {"id": 1, "app": "jawnos-session", "name": "JawnOS"},
            {"id": 2, "app": "foot", "name": "shell", "focused": True},
            {"id": 3, "app": "jawnos-voice-widget", "name": "Jawn"},
            {"id": 4, "app": "", "name": "blank"},
            "bad",
        ])
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["id"], 2)
        self.assertEqual(rows[0]["app"], "foot")
        self.assertTrue(rows[0]["focused"])
        self.assertFalse(rows[0]["minimized"])
        self.assertEqual(shell.bar_windows(None), [])


if __name__ == "__main__":
    unittest.main()

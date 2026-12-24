"""Native Sway windows as JawnOS windows (native_windows).

These cover the shared selection helper, the page-facing list (the JawnOS
page itself left out) and the whitelisted actions, with a fake swaymsg runner:

    python3 -m unittest discover -s desktop/tests -p 'test_native_windows.py'
"""

import os
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import native_windows  # noqa: E402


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
                             "name": "JawnOS", "visible": True,
                             "focused": False, "scratchpad_state": "none"},
                            {"type": "con", "id": 11, "app_id": "foot",
                             "name": "~/jawnos - foot", "visible": True,
                             "focused": True, "scratchpad_state": "none",
                             "floating": "user_on"},
                            {"type": "floating_con", "id": 12,
                             "app_id": "blueman-manager",
                             "name": "Bluetooth Devices", "visible": True,
                             "focused": False, "scratchpad_state": "none"},
                            {"type": "con", "id": 13, "app_id": "jawnos-session",
                             "name": "JawnOS", "visible": True},
                            {"type": "floating_con", "id": 14,
                             "app_id": "jawnos-voice-widget", "name": "Jawn",
                             "visible": True, "focused": True},
                            {"type": "con", "id": 15, "app_id": "scratch-app",
                             "name": "Scratch", "visible": True,
                             "scratchpad_state": "fresh"},
                        ],
                    },
                ],
            }
        ],
    }


class WindowListTests(unittest.TestCase):
    def test_visible_windows_in_tree_order_without_the_bar_or_widget(self):
        rows = native_windows.sway_windows(tree())
        self.assertEqual([r["id"] for r in rows], [10, 11, 12])
        self.assertEqual([r["app"] for r in rows],
                         ["jawnos", "foot", "blueman-manager"])

    def test_page_list_leaves_the_jawnos_surface_out(self):
        calls = []

        def runner(args):
            calls.append(args)
            return tree()

        rows = native_windows.windows(runner=runner)
        self.assertEqual(calls, [["-t", "get_tree"]])
        self.assertEqual([r["id"] for r in rows], [11, 12])
        self.assertEqual([r["focused"] for r in rows], [True, False])
        self.assertTrue(rows[0]["floating"])


class ActionTests(unittest.TestCase):
    def test_whitelisted_actions_build_the_criteria_command(self):
        from jawnos_desktop import native_windows as mod
        expected = {
            "focus": "focus",
            "close": "kill",
            "fullscreen": "fullscreen toggle",
            "floating": "floating toggle",
        }
        self.assertEqual(mod.ACTIONS, expected)
        for name, command in expected.items():
            seen = []

            def runner(args):
                seen.append(args)
                return [{"success": True}]

            out = native_windows.action(12, name, runner=runner)
            self.assertEqual(out, {"ok": True})
            self.assertEqual(seen, [["-t", "command",
                                     "[con_id=12] %s" % command]])

    def test_unknown_action_and_bad_window_are_refused(self):
        calls = []

        def runner(args):
            calls.append(args)
            return [{"success": True}]

        self.assertEqual(native_windows.action(12, "move to desk",
                                               runner=runner),
                         {"ok": False, "error": "unknown action"})
        self.assertEqual(native_windows.action("nope", "focus",
                                               runner=runner),
                         {"ok": False, "error": "bad window"})
        self.assertEqual(native_windows.action(0, "focus", runner=runner),
                         {"ok": False, "error": "bad window"})
        self.assertEqual(calls, [])

    def test_sway_refusal_is_reported(self):
        self.assertEqual(
            native_windows.action(12, "focus",
                                  runner=lambda args: [{"success": False}]),
            {"ok": False, "error": "could not reach the window"})

    def test_compositor_minimize_and_restore(self):
        calls = []

        def request(command):
            calls.append(command)
            return {"ok": True}

        with mock.patch.object(native_windows.compositor_ipc,
                               "available", return_value=True), \
                mock.patch.object(native_windows.compositor_ipc,
                                  "request", side_effect=request):
            self.assertEqual(
                native_windows.action(12, "minimize"),
                {"ok": True, "id": 12, "minimized": True})
            self.assertEqual(calls, ["minimize 12"])
            calls.clear()
            self.assertEqual(
                native_windows.action(12, "restore"),
                {"ok": True, "id": 12, "minimized": False})
            self.assertEqual(calls, ["minimize 12 0", "focus 12"])

    def test_compositor_minimize_failure_is_reported(self):
        with mock.patch.object(native_windows.compositor_ipc,
                               "available", return_value=True), \
                mock.patch.object(native_windows.compositor_ipc,
                                  "request",
                                  return_value={"ok": False,
                                                "error": "no such window"}):
            self.assertEqual(
                native_windows.action(12, "minimize"),
                {"ok": False, "error": "no such window"})


class DeskTests(unittest.TestCase):
    def test_workspace_name_is_internal_and_safe(self):
        self.assertEqual(native_windows.desk_workspace_name("ws-main"),
                         "jawnos-ws-main")
        self.assertEqual(native_windows.desk_workspace_name("desk 1/a"),
                         "jawnos-desk-1-a")
        self.assertEqual(native_windows.desk_workspace_name(""),
                         "jawnos-main")

    def test_first_sync_renames_the_plain_force_workspace(self):
        commands = native_windows.desk_switch_commands("1", "jawnos-ws-main",
                                                      False)
        self.assertEqual(commands,
                         ['rename workspace "1" to "jawnos-ws-main"'])

    def test_later_switch_moves_the_page_and_focuses_the_desk(self):
        commands = native_windows.desk_switch_commands("jawnos-a", "jawnos-b",
                                                      False)
        self.assertEqual(commands, [
            '[app_id="^(jawnos|jawnos-desktop)$"] move container to workspace "jawnos-b"',
            'workspace "jawnos-b"',
        ])

    def test_same_workspace_needs_no_commands(self):
        self.assertEqual(
            native_windows.desk_switch_commands("jawnos-a", "jawnos-a", True),
            [])

    def test_switch_desk_uses_the_focused_workspace(self):
        calls = []

        def runner(args):
            calls.append(args)
            if args[:2] == ["-t", "get_workspaces"]:
                return [
                    {"name": "1", "focused": True},
                    {"name": "jawnos-other", "focused": False},
                ]
            return [{"success": True}]

        out = native_windows.switch_desk("ws-main", runner=runner)
        self.assertTrue(out["ok"])
        self.assertEqual(out["workspace"], "jawnos-ws-main")
        self.assertEqual(calls[1],
                         ["-t", "command",
                          'rename workspace "1" to "jawnos-ws-main"'])

    def test_switch_desk_already_there_does_nothing(self):
        calls = []

        def runner(args):
            calls.append(args)
            return [{"name": "jawnos-ws-main", "focused": True}]

        out = native_windows.switch_desk("ws-main", runner=runner)
        self.assertEqual(out["commands"], [])
        self.assertTrue(out["ok"])
        self.assertEqual(len(calls), 1)


if __name__ == "__main__":
    unittest.main()

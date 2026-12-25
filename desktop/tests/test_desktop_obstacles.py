# tests-for: desktop/jawnos_desktop/desktop_obstacles.py
"""Unit tests for the OS-level obstacle reader and its parsers.

The live X11/AT-SPI readers need a display and an accessibility bus; these
cover the pure parsers, role tiers, Sway tree mapping and the watcher's
newest-snapshot/change callback contract.
"""

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import desktop_obstacles as do  # noqa: E402


class DesktopObstacleTests(unittest.TestCase):
    def test_parse_client_list(self):
        text = ("_NET_CLIENT_LIST_STACKING(WINDOW): window id # "
                "0x1400007, 0x1600003, 0x0")
        self.assertEqual(do.parse_client_list(text), [0x1400007, 0x1600003])
        self.assertEqual(do.parse_client_list("_NET_CLIENT_LIST(WINDOW) = 12, 34"),
                         [12, 34])
        self.assertEqual(do.parse_client_list(""), [])

    def test_parse_geometry_from_xwininfo_and_xdotool(self):
        xdotool = "X=100\nY=200\nWIDTH=800\nHEIGHT=600\nSCREEN=0\n"
        self.assertEqual(do.parse_x11_geometry(xdotool),
                         {"left": 100, "top": 200, "width": 800, "height": 600})
        xwininfo = (
            "  Absolute upper-left X:  14\n"
            "  Absolute upper-left Y:  36\n"
            "  Width:  900\n"
            "  Height: 700\n"
        )
        self.assertEqual(do.parse_x11_geometry(xwininfo),
                         {"left": 14, "top": 36, "width": 900, "height": 700})
        self.assertIsNone(do.parse_x11_geometry("Width: 0\nHeight: 0\n"))
        self.assertIsNone(do.parse_x11_geometry("nonsense"))

    def test_parse_props_and_frame_extents(self):
        text = (
            'WM_CLASS(STRING) = "jawn", "JawnOS"\n'
            '_NET_WM_NAME(UTF8_STRING) = "JawnOS"\n'
            '_NET_WM_PID(CARDINAL) = 4321\n'
            '_NET_WM_STATE(ATOM) = _NET_WM_STATE_MAXIMIZED_HORZ, '
            '_NET_WM_STATE_FOCUSED\n'
            '_NET_WM_WINDOW_TYPE(ATOM) = _NET_WM_WINDOW_TYPE_NORMAL\n'
            '_NET_FRAME_EXTENTS(CARDINAL) = 1, 2, 30, 3\n'
        )
        props = do.parse_x11_props(text)
        self.assertEqual(props["app"], "JawnOS")
        self.assertEqual(props["pid"], 4321)
        self.assertEqual(props["frame_extents"], (1, 2, 30, 3))
        self.assertIn("_NET_WM_STATE_FOCUSED", props["state"])
        self.assertEqual(props["types"], ["_NET_WM_WINDOW_TYPE_NORMAL"])

    def test_window_box_adds_frame_extents(self):
        box = do.window_box(
            {"left": 100, "top": 200, "width": 800, "height": 600},
            (1, 2, 30, 3))
        self.assertEqual(box, {"left": 99, "top": 170,
                               "right": 902, "bottom": 803})
        self.assertIsNone(do.window_box({"left": 0, "top": 0,
                                         "width": 0, "height": 10}))

    def test_accessibility_roles_are_tiered(self):
        self.assertEqual(do.element_kind("push button"), "control")
        self.assertEqual(do.element_kind("check_box"), "control")
        self.assertEqual(do.element_kind("link"), "control")
        self.assertEqual(do.element_kind("text entry"), "control")
        self.assertEqual(do.element_kind("label"), "text")
        self.assertEqual(do.element_kind("paragraph"), "text")
        self.assertEqual(do.element_kind("heading"), "text")
        self.assertEqual(do.element_kind("frame"), "")
        self.assertEqual(do.element_kind("document web"), "")
        rect = {"left": 10, "top": 20, "right": 110, "bottom": 60}
        button = do.make_element_obstacle(rect, "button", "Firefox")
        self.assertEqual(button["kind"], "control")
        self.assertEqual(button["weight"], do.CONTROL_WEIGHT)
        self.assertEqual(button["app"], "Firefox control")
        text = do.make_element_obstacle(rect, "label", "Firefox")
        self.assertEqual(text["kind"], "text")
        self.assertEqual(text["weight"], do.TEXT_WEIGHT)
        self.assertIsNone(do.make_element_obstacle(
            {"left": 0, "top": 0, "right": 2, "bottom": 2}, "button"))

    def test_dedupe_drops_exact_repeats(self):
        one = {"left": 1, "top": 2, "right": 30, "bottom": 40,
               "weight": 4, "kind": "control", "app": "a control"}
        two = dict(one, left=5)
        self.assertEqual(do.dedupe_obstacles([one, dict(one), two]), [one, two])

    def test_sway_windows_maps_visible_leaves(self):
        tree = {
            "type": "root", "nodes": [
                {"type": "output", "rect": {"x": 0, "y": 0,
                                            "width": 1920, "height": 1080},
                 "nodes": [
                     {"type": "con", "name": "Firefox", "app_id": "firefox",
                      "pid": 111, "focused": True,
                      "rect": {"x": 0, "y": 0,
                               "width": 1200, "height": 900}},
                     {"type": "con", "name": "JawnOS", "app_id": "jawnos",
                      "pid": 222,
                      "rect": {"x": 10, "y": 10,
                               "width": 900, "height": 700}},
                     {"type": "con", "name": "Hidden", "app_id": "hidden",
                      "pid": 333, "visible": False,
                      "rect": {"x": 0, "y": 0, "width": 50, "height": 50}},
                     {"type": "con", "name": "Scratch", "app_id": "scratch",
                      "pid": 444, "scratchpad_state": "fresh",
                      "rect": {"x": 0, "y": 0, "width": 50, "height": 50}},
                 ]},
            ],
        }
        windows = do.sway_windows(tree, own_pid=222)
        self.assertEqual(len(windows), 1)
        self.assertEqual(do.sway_windows(tree, own_pid=0, exclude_pids=[111, 222]), [])
        self.assertEqual(windows[0]["app"], "firefox")
        self.assertTrue(windows[0]["active"])
        self.assertEqual((windows[0]["left"], windows[0]["top"],
                          windows[0]["right"], windows[0]["bottom"]),
                         (0.0, 0.0, 1200.0, 900.0))

    def test_compositor_windows_maps_native_and_page_surfaces(self):
        response = {
            "ok": True,
            "active_desk": 1,
            "windows": [
                {"kind": "native", "id": 1, "app": "foot", "name": "foot",
                 "x": 100, "y": 80, "w": 600, "h": 400, "desk": 1,
                 "mapped": True, "focused": True, "minimized": False},
                {"kind": "page", "id": "music", "app": "Music",
                 "name": "Music", "x": 200, "y": 120, "w": 420, "h": 300,
                 "desk": 1, "mapped": True, "visible": True,
                 "surface": True, "occluded": False, "focused": False},
                {"kind": "page", "id": "jawnos", "app": "jawnos",
                 "name": "JawnOS", "x": 0, "y": 0, "w": 1280, "h": 720,
                 "desk": 1, "mapped": True, "visible": True,
                 "surface": False, "focused": False},
                {"kind": "page", "id": "hidden-app", "app": "Hidden",
                 "name": "Hidden", "x": 10, "y": 10, "w": 200, "h": 200,
                 "desk": 1, "mapped": True, "visible": True,
                 "surface": True, "occluded": True, "focused": False},
                {"kind": "native", "id": 2, "app": "other", "name": "Other",
                 "x": 0, "y": 0, "w": 300, "h": 300, "desk": 2,
                 "mapped": True, "minimized": False},
                {"kind": "native", "id": 3, "app": "minimized",
                 "name": "Minimized", "x": 0, "y": 0, "w": 300,
                 "h": 300, "desk": 1, "mapped": True, "minimized": True},
                {"kind": "native", "id": 4, "app": "jawnos-voice-widget",
                 "name": "jawn", "x": 0, "y": 0, "w": 50, "h": 50,
                 "desk": 1, "mapped": True, "minimized": False},
            ],
        }
        windows = do.compositor_windows(response)
        self.assertEqual([w["app"] for w in windows], ["foot", "Music"])
        foot, music = windows
        self.assertTrue(foot["active"])
        self.assertEqual((foot["left"], foot["top"], foot["right"], foot["bottom"]),
                         (100.0, 80.0, 700.0, 480.0))
        self.assertEqual((music["left"], music["top"], music["right"], music["bottom"]),
                         (200.0, 120.0, 620.0, 420.0))
        self.assertFalse(music["active"])
        self.assertEqual(do.compositor_windows({"ok": False}), [])

    def test_clickable_roles_cover_browser_chrome_and_action_icons(self):
        self.assertEqual(do.element_kind("page tab list"), "control")
        self.assertEqual(do.element_kind("tab list"), "control")
        self.assertEqual(do.element_kind("column header"), "control")
        self.assertEqual(do.element_kind("switch"), "control")
        self.assertEqual(do.element_kind("static text"), "text")
        # An icon or generic panel exposing an action is clickable, not soft.
        self.assertEqual(do.element_kind("icon", clickable=True), "control")
        self.assertEqual(do.element_kind("panel", clickable=True), "control")
        self.assertEqual(do.element_kind("icon", clickable=False), "text")
        # A whole document carrying an action is still a container, not a control.
        self.assertEqual(do.element_kind("document web", clickable=True), "")
        rect = {"left": 10, "top": 20, "right": 110, "bottom": 60}
        icon = do.make_element_obstacle(rect, "icon", "Chromium", True)
        self.assertEqual(icon["kind"], "control")
        self.assertEqual(icon["weight"], do.CONTROL_WEIGHT)

    def test_browse_window_is_not_excluded_but_the_manager_is(self):
        self.assertTrue(do.app_excluded("JawnOS", ("jawnos",)))
        self.assertTrue(do.app_excluded("jawnos-voice-widget", ("jawnos",)))
        self.assertFalse(do.app_excluded("JawnOS Browse", ("jawnos",)))
        self.assertFalse(do.app_excluded("Chromium", ("jawnos",)))

    def test_element_reader_walks_branches_fairly_and_reads_actions(self):
        class _States:
            def __init__(self, showing):
                self.showing = showing

            def contains(self, _state):
                return self.showing

        class _Node:
            def __init__(self, role, rect=(0, 0, 100, 30), children=(),
                         name="", showing=True, actions=0):
                self.role = role
                self.rect = rect
                self.children = list(children)
                self.name = name
                self.showing = showing
                self.actions = actions

            def get_role_name(self):
                return self.role

            def get_name(self):
                return self.name

            def get_child_count(self):
                return len(self.children)

            def get_child(self, index):
                return self.children[index]

            def get_state_set(self):
                return _States(self.showing)

            def get_n_actions(self):
                return self.actions

        class _StateType:
            SHOWING = 1

        class _CoordType:
            SCREEN = 0

        class _Component:
            @staticmethod
            def get_extents(node, _coord):
                return node.rect

        # A huge document branch listed first must not starve the shallow
        # toolbar branch where the back button and tab close live.
        document = _Node("document web", children=[
            _Node("paragraph", rect=(0, 100 + i, 100, 120 + i),
                  name="line %d" % i)
            for i in range(400)
        ])
        toolbar = _Node("tool bar", children=[
            _Node("push button", rect=(8, 8, 48, 40), name="Back"),
            _Node("icon", rect=(60, 8, 84, 40), name="Close tab", actions=1),
        ])
        window = _Node("frame", rect=(0, 0, 800, 600), name="Chromium",
                        children=[document, toolbar])
        app = _Node("application", name="Chromium", children=[window])
        desktop = _Node("desktop", children=[app])

        class _Action:
            @staticmethod
            def get_n_actions(node):
                return node.actions

        class _Atspi:
            CoordType = _CoordType
            StateType = _StateType
            Component = _Component
            Action = _Action

            def get_desktop(self, _index):
                return desktop

        reader = do.DesktopElementReader()
        reader.Atspi = _Atspi()
        reader.CoordType = _CoordType
        reader.StateType = _StateType
        reader.Action = _Action
        obstacles = reader.read(excluded_apps=("jawnos",), per_window=40)
        controls = [item for item in obstacles if item["kind"] == "control"]
        self.assertGreaterEqual(len(controls), 3,
                                "the toolbar branch keeps its share")
        roles = {(item["left"], item["top"]): item["kind"]
                 for item in obstacles}
        self.assertEqual(roles.get((8, 8)), "control")
        self.assertEqual(roles.get((60, 8)), "control")
        self.assertTrue(any(item["app"].startswith("Chromium")
                            for item in obstacles))

    def test_watcher_snapshots_and_calls_on_change_when_moved(self):
        state = {"boxes": [do.make_window_obstacle(
            {"left": 0, "top": 0, "right": 200, "bottom": 200},
            app="app", active=True)]}
        changed = []
        clock = [100.0]
        watcher = do.DesktopObstacleWatcher(
            reader=lambda _pid, _xid: list(state["boxes"]),
            on_change=lambda: changed.append(clock[0]),
            clock=lambda: clock[0])
        watcher.poll_now()
        self.assertEqual(len(changed), 1)
        self.assertEqual(watcher.snapshot()[0][0]["right"], 200.0)
        # Unchanged obstacles do not wake the UI again.
        clock[0] = 101.0
        watcher.poll_now()
        self.assertEqual(len(changed), 1)
        # A moved OS window changes the signature.
        state["boxes"] = [do.make_window_obstacle(
            {"left": 300, "top": 20, "right": 500, "bottom": 220},
            app="app", active=True)]
        clock[0] = 102.0
        watcher.poll_now()
        self.assertEqual(changed, [100.0, 102.0])
        self.assertEqual(watcher.snapshot()[0][0]["left"], 300.0)

    def test_element_reader_falls_back_to_the_helper(self):
        import json
        from unittest import mock
        reader = do.DesktopElementReader(script="/tmp/fake-accessibility.pl")
        reader.Atspi = None
        reader.perl = "/usr/bin/perl"
        answer = {"ok": 1, "obstacles": [
            {"left": 10, "top": 20, "right": 110, "bottom": 60,
             "role": "button", "app": "App"},
            {"left": 200, "top": 20, "right": 300, "bottom": 90,
             "role": "label", "app": "App"},
        ]}
        class Done:
            returncode = 0
            stdout = json.dumps(answer)
        with mock.patch.object(os.path, "isfile", return_value=True), \
                mock.patch("subprocess.run", return_value=Done()) as run:
            self.assertTrue(reader.available)
            obstacles = reader.read()
            self.assertGreaterEqual(reader.poll_seconds, 1.0)
        self.assertEqual(run.call_args[0][0][1:3],
                         ["/tmp/fake-accessibility.pl", "--obstacles"])
        self.assertEqual([item["kind"] for item in obstacles],
                         ["control", "text"])
        self.assertEqual(obstacles[0]["weight"], do.CONTROL_WEIGHT)

    def test_watcher_merges_accessibility_elements(self):
        class Elements:
            def read(self):
                return [do.make_element_obstacle(
                    {"left": 60, "top": 70, "right": 160, "bottom": 110},
                    "button", "App")]
        watcher = do.DesktopObstacleWatcher(
            reader=lambda _pid, _xid: [], elements=Elements(),
            clock=lambda: 200.0)
        obstacles = watcher.poll_now()
        self.assertEqual(len(obstacles), 1)
        self.assertEqual(obstacles[0]["kind"], "control")


if __name__ == "__main__":
    unittest.main()

"""Compositor window IPC: the client, its row shape and native_windows routing.

Runs without a compositor: a fake AF_UNIX server answers one request per
connection the way desktop/compositor/ipc.c does.

    python3 -m unittest discover -s desktop/tests -p 'test_compositor_ipc.py'
"""

import io
import json
import os
import socket
import sys
import tempfile
import threading
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import compositor_ctl, compositor_ipc, native_windows  # noqa: E402


class FakeCompositor:
    def __init__(self, responses):
        self.responses = list(responses)
        self.requests = []
        self.dir = tempfile.TemporaryDirectory()
        self.path = os.path.join(self.dir.name, "jawnos-compositor.sock")
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(self.path)
        self.sock.listen(8)
        self.sock.settimeout(0.2)
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.thread.start()

    def _serve(self):
        for response in self.responses:
            while not self.stop.is_set():
                try:
                    conn, _ = self.sock.accept()
                except socket.timeout:
                    continue
                except OSError:
                    return
                with conn:
                    data = conn.recv(4096)
                    self.requests.append(data.decode("utf-8").strip())
                    if isinstance(response, str):
                        payload = response
                    else:
                        payload = json.dumps(response)
                    conn.sendall((payload + "\n").encode("utf-8"))
                break
            if self.stop.is_set():
                return

    def close(self):
        self.stop.set()
        try:
            self.sock.close()
        except OSError:
            pass
        self.thread.join(timeout=1.0)
        self.dir.cleanup()


def list_response():
    return {
        "ok": True,
        "backend": "jawnos-compositor",
        "page_surfaces": True,
        "active_desk": 1,
        "usable": [0, 30, 1280, 690],
        "windows": [
            {"id": 1, "app": "jawnos", "name": "JawnOS", "title": "JawnOS",
             "x": 0, "y": 30, "w": 1280, "h": 690, "floating": False,
             "minimized": False, "fullscreen": False, "focused": True,
             "mapped": True, "desk": 1, "stack": 2},
            {"id": 7, "app": "foot", "name": "~/jawnos - foot",
             "title": "~/jawnos - foot", "x": 192, "y": 108, "w": 896,
             "h": 504, "floating": True, "minimized": False,
             "fullscreen": False, "focused": False, "mapped": True,
             "desk": 1, "stack": 3},
            {"id": 8, "app": "zed", "name": "jawnos",
             "title": "jawnos", "x": 100, "y": 100, "w": 600, "h": 400,
             "floating": True, "minimized": False, "fullscreen": False,
             "focused": False, "mapped": True, "desk": 2, "stack": 4},
            {"id": 9, "app": "jawnos-session", "name": "JawnOS",
             "title": "JawnOS", "x": 0, "y": 30, "w": 10, "h": 10,
             "floating": False, "minimized": False, "fullscreen": False,
             "focused": False, "mapped": True, "desk": 1, "stack": 1},
            {"kind": "page", "id": "window_10", "app": "mail",
             "name": "Inbox", "title": "Inbox", "x": 40, "y": 70,
             "w": 500, "h": 400, "floating": False, "minimized": False,
             "fullscreen": False, "focused": True, "mapped": True,
             "visible": True, "surface": True, "desk": 1, "stack": 5},
        ],
    }


class SocketPathTests(unittest.TestCase):
    def test_explicit_socket_env_wins(self):
        with mock.patch.dict(os.environ, {"JAWNOS_COMPOSITOR_SOCKET": "/tmp/x.sock",
                                          "XDG_RUNTIME_DIR": "/run/user/1"}):
            self.assertEqual(compositor_ipc.socket_path(), "/tmp/x.sock")

    def test_runtime_dir_is_used_without_explicit_env(self):
        env = {"XDG_RUNTIME_DIR": "/run/user/1"}
        with mock.patch.dict(os.environ, env, clear=True):
            self.assertEqual(compositor_ipc.socket_path(),
                             "/run/user/1/jawnos-compositor.sock")

    def test_fallback_names_uid(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(compositor_ipc.socket_path(),
                             "/tmp/jawnos-compositor-%d.sock" % os.getuid())


class AvailabilityTests(unittest.TestCase):
    def test_available_requires_a_unix_socket(self):
        fake = FakeCompositor([])
        try:
            self.assertTrue(compositor_ipc.available(fake.path))
        finally:
            fake.close()
        with tempfile.TemporaryDirectory() as tmp:
            regular = os.path.join(tmp, "jawnos-compositor.sock")
            with open(regular, "w", encoding="utf-8") as handle:
                handle.write("not a socket")
            self.assertFalse(compositor_ipc.available(regular))
            self.assertFalse(compositor_ipc.available(tmp))
        self.assertFalse(compositor_ipc.available("/nonexistent/x.sock"))


class RequestTests(unittest.TestCase):
    def test_request_round_trip(self):
        fake = FakeCompositor([{"ok": True, "windows": []}])
        try:
            res = compositor_ipc.request("list", path=fake.path)
            self.assertTrue(res["ok"])
            self.assertEqual(fake.requests, ["list"])
        finally:
            fake.close()

    def test_bad_socket_is_a_clean_failure(self):
        res = compositor_ipc.request("list", path="/nonexistent/jawnos.sock")
        self.assertFalse(res["ok"])
        self.assertIn("error", res)

    def test_malformed_response_is_a_clean_failure(self):
        fake = FakeCompositor(["not json"])
        try:
            res = compositor_ipc.request("list", path=fake.path)
            self.assertFalse(res["ok"])
            self.assertEqual(res["error"], "bad response")
        finally:
            fake.close()

    def test_empty_command_does_not_connect(self):
        res = compositor_ipc.request("   ", path="/nonexistent/jawnos.sock")
        self.assertFalse(res["ok"])
        self.assertEqual(res["error"], "empty command")


class WindowsTests(unittest.TestCase):
    def test_windows_shapes_rows_and_filters_active_desk(self):
        fake = FakeCompositor([list_response()])
        try:
            rows = compositor_ipc.windows(path=fake.path)
            self.assertEqual([r["id"] for r in rows], [1, 7, 9])
            self.assertEqual(rows[1]["app"], "foot")
            self.assertEqual(rows[1]["name"], "~/jawnos - foot")
            self.assertTrue(rows[1]["floating"])
            self.assertEqual(rows[1]["width"], 896)
            self.assertEqual(rows[1]["height"], 504)
            self.assertEqual(rows[1]["desk"], 1)
            self.assertTrue(rows[0]["focused"])
        finally:
            fake.close()

    def test_windows_can_list_every_desk(self):
        fake = FakeCompositor([list_response()])
        try:
            rows = compositor_ipc.windows(active_only=False, path=fake.path)
            self.assertEqual([r["id"] for r in rows], [1, 7, 8, 9])
        finally:
            fake.close()

    def test_windows_returns_empty_on_failure(self):
        self.assertEqual(compositor_ipc.windows(path="/nonexistent/x.sock"), [])

    def test_page_rows_from_response_ignores_failures(self):
        self.assertEqual(compositor_ipc.page_rows_from_response({"ok": False}), [])
        rows = compositor_ipc.page_rows_from_response(list_response())
        self.assertEqual([r["id"] for r in rows], ["window_10"])

    def test_page_rows_are_separate_from_native_windows(self):
        fake = FakeCompositor([list_response()])
        try:
            rows = compositor_ipc.page_rows(path=fake.path)
            self.assertEqual([r["id"] for r in rows], ["window_10"])
            self.assertEqual(rows[0]["app"], "mail")
            self.assertEqual(rows[0]["width"], 500)
            self.assertEqual(rows[0]["height"], 400)
            self.assertEqual(rows[0]["stack"], 5)
            self.assertTrue(rows[0]["visible"])
            self.assertTrue(rows[0]["focused"])
            self.assertTrue(rows[0]["surface"])
        finally:
            fake.close()

    def test_page_surface_app_id_and_focus(self):
        self.assertEqual(compositor_ipc.page_surface_app_id("window 10"),
                         "jawnos-window:window_10")
        self.assertEqual(compositor_ipc.page_surface_app_id("window_10"),
                         "jawnos-window:window_10")
        self.assertEqual(compositor_ipc.page_surface_app_id(""), "")
        fake = FakeCompositor([{"ok": True, "page_window": "window_10"}])
        try:
            self.assertTrue(compositor_ipc.page_focus(
                "window_10", path=fake.path)["ok"])
            self.assertEqual(fake.requests, ["page-focus window_10"])
        finally:
            fake.close()
        self.assertFalse(compositor_ipc.page_focus("")["ok"])

    def test_page_surface_capability_comes_from_status(self):
        fake = FakeCompositor([{"ok": True, "backend": "jawnos-compositor",
                                "page_surfaces": True}])
        try:
            self.assertTrue(compositor_ipc.supports_page_surfaces(
                path=fake.path))
            self.assertEqual(fake.requests, ["status"])
        finally:
            fake.close()
        fake = FakeCompositor([{"ok": True, "backend": "jawnos-compositor"}])
        try:
            self.assertFalse(compositor_ipc.supports_page_surfaces(
                path=fake.path))
        finally:
            fake.close()

    def test_page_snapshot_sends_the_window_and_path(self):
        payload = {"ok": True, "page_window": "window_10",
                   "path": "/tmp/p.ppm", "width": 500, "height": 400,
                   "x": 40, "y": 70, "scale": 2}
        fake = FakeCompositor([payload])
        try:
            res = compositor_ipc.page_snapshot(
                "window_10", "/tmp/p.ppm", scale=2, ipc_path=fake.path)
            self.assertTrue(res["ok"])
            self.assertEqual(res["scale"], 2)
            self.assertEqual(fake.requests,
                             ["page-snapshot window_10 /tmp/p.ppm 2"])
        finally:
            fake.close()
        self.assertEqual(compositor_ipc.page_snapshot(
            "", "/tmp/p.ppm")["error"], "bad window")
        self.assertEqual(compositor_ipc.page_snapshot(
            "w", "/tmp/a b.ppm")["error"], "bad path")
        self.assertEqual(compositor_ipc.page_snapshot(
            "w", "/tmp/p.ppm", scale=9)["error"], "bad scale")

    def test_page_window_commands_are_shaped_and_escaped(self):
        fake = FakeCompositor([
            {"ok": True},
            {"ok": True, "page_window": "window_10"},
        ])
        try:
            self.assertTrue(compositor_ipc.page_windows_clear(
                path=fake.path)["ok"])
            answer = compositor_ipc.page_window_set(
                "window_10", "mail", 2, 10, 20, 500, 400, 7, True,
                "  Inbox\n mail  ", path=fake.path)
            self.assertTrue(answer["ok"])
            self.assertEqual(fake.requests, [
                "page-windows clear",
                "page-window window_10 mail 2 10 20 500 400 7 1 Inbox mail",
            ])
        finally:
            fake.close()

    def test_page_window_fullscreen_sends_state(self):
        fake = FakeCompositor([
            {"ok": True, "page_window": "window_10", "fullscreen": True},
            {"ok": True, "page_window": "window_10", "fullscreen": False},
        ])
        try:
            res = compositor_ipc.page_window_fullscreen(
                "window_10", True, path=fake.path)
            self.assertEqual(res, {"ok": True, "page_window": "window_10",
                                   "fullscreen": True})
            res = compositor_ipc.page_window_fullscreen(
                "window_10", False, path=fake.path)
            self.assertFalse(res["fullscreen"])
            self.assertEqual(fake.requests, [
                "page-window-fullscreen window_10 1",
                "page-window-fullscreen window_10 0",
            ])
        finally:
            fake.close()
        self.assertEqual(compositor_ipc.page_window_fullscreen(
            "", True)["error"], "bad window")

    def test_page_window_refuses_bad_rows(self):
        self.assertEqual(compositor_ipc.page_window_set(
            "", "mail", 1, 0, 0, 10, 10, 1, True)["error"], "bad window")
        self.assertEqual(compositor_ipc.page_window_set(
            "w", "mail", 1, "x", 0, 10, 10, 1, True)["error"],
            "bad geometry")
        self.assertEqual(compositor_ipc.page_window_set(
            "w", "mail", 1, 0, 0, -1, 10, 1, True)["error"],
            "bad geometry")


class ActionTests(unittest.TestCase):
    def test_actions_use_the_whitelisted_ipc_verb(self):
        fake = FakeCompositor([{"ok": True, "id": 7}] * 4)
        try:
            for name in ("focus", "close", "fullscreen", "floating"):
                res = compositor_ipc.action(7, name, path=fake.path)
                self.assertTrue(res["ok"])
            self.assertEqual(fake.requests,
                             ["focus 7", "close 7", "fullscreen 7", "floating 7"])
        finally:
            fake.close()

    def test_bad_action_and_bad_id_are_refused(self):
        self.assertFalse(compositor_ipc.action(7, "kill")["ok"])
        self.assertFalse(compositor_ipc.action(0, "focus")["ok"])
        self.assertFalse(compositor_ipc.action("x", "focus")["ok"])

    def test_switch_desk_is_numeric_and_uses_desk_verb(self):
        fake = FakeCompositor([{"ok": True}])
        try:
            res = compositor_ipc.switch_desk("2", path=fake.path)
            self.assertTrue(res["ok"])
            self.assertEqual(fake.requests, ["desk 2"])
        finally:
            fake.close()

    def test_switch_desk_refuses_non_numeric_id(self):
        res = compositor_ipc.switch_desk("main", path="/nonexistent/x.sock")
        self.assertFalse(res["ok"])
        self.assertEqual(res["error"], "bad desk")

    def test_cycle_direction_is_validated(self):
        fake = FakeCompositor([{"ok": True}, {"ok": True}])
        try:
            self.assertTrue(compositor_ipc.cycle(path=fake.path)["ok"])
            self.assertTrue(compositor_ipc.cycle(-1, path=fake.path)["ok"])
            self.assertEqual(fake.requests, ["cycle 1", "cycle -1"])
        finally:
            fake.close()
        self.assertEqual(compositor_ipc.cycle("next")["error"], "bad direction")
        self.assertEqual(compositor_ipc.cycle(None)["error"], "bad direction")


class SnapshotTests(unittest.TestCase):
    def test_snapshot_sends_the_window_and_path(self):
        payload = {"ok": True, "id": 7, "path": "/tmp/w.ppm",
                   "width": 896, "height": 504}
        fake = FakeCompositor([payload])
        try:
            res = compositor_ipc.snapshot(7, "/tmp/w.ppm", ipc_path=fake.path)
            self.assertTrue(res["ok"])
            self.assertEqual(res["width"], 896)
            self.assertEqual(fake.requests, ["snapshot 7 /tmp/w.ppm"])
        finally:
            fake.close()

    def test_snapshot_refuses_bad_paths_and_ids(self):
        self.assertEqual(compositor_ipc.snapshot(7, "/tmp/a b.ppm")["error"], "bad path")
        self.assertEqual(compositor_ipc.snapshot(7, "")["error"], "bad path")
        self.assertEqual(compositor_ipc.snapshot(0, "/tmp/a.ppm")["error"], "bad window")
        self.assertEqual(compositor_ipc.snapshot(7, "/tmp/a.ppm", scale=9)["error"],
                         "bad scale")
        res = compositor_ipc.snapshot(7, "/tmp/a.ppm", ipc_path="/nonexistent/x.sock")
        self.assertFalse(res["ok"])

    def test_snapshot_scale_and_origin_round_trip(self):
        payload = {"ok": True, "id": 7, "path": "/tmp/w.ppm",
                   "width": 1792, "height": 1008, "x": 10, "y": 20,
                   "scale": 2}
        fake = FakeCompositor([payload])
        try:
            res = compositor_ipc.snapshot(7, "/tmp/w.ppm", scale=2,
                                          ipc_path=fake.path)
            self.assertTrue(res["ok"])
            self.assertEqual(res["x"], 10)
            self.assertEqual(res["scale"], 2)
            self.assertEqual(fake.requests, ["snapshot 7 /tmp/w.ppm 2"])
        finally:
            fake.close()


class ScreenshotDpmsTests(unittest.TestCase):
    def test_screenshot_and_dpms_send_the_new_verbs(self):
        fake = FakeCompositor([
            {"ok": True, "path": "/tmp/s.ppm", "width": 800, "height": 600},
            {"ok": True, "path": "/tmp/s.ppm", "width": 800, "height": 600},
            {"ok": True, "dpms": "off"},
            {"ok": True, "dpms": "on"},
        ])
        try:
            self.assertTrue(compositor_ipc.screenshot(
                "/tmp/s.ppm", ipc_path=fake.path)["ok"])
            self.assertTrue(compositor_ipc.screenshot(
                "/tmp/s.ppm", "HEADLESS-1", ipc_path=fake.path)["ok"])
            self.assertTrue(compositor_ipc.dpms(False, path=fake.path)["ok"])
            self.assertTrue(compositor_ipc.dpms(True, path=fake.path)["ok"])
            self.assertEqual(fake.requests, [
                "screenshot /tmp/s.ppm",
                "screenshot /tmp/s.ppm HEADLESS-1",
                "dpms off",
                "dpms on",
            ])
        finally:
            fake.close()

    def test_screenshot_refuses_bad_path_or_output(self):
        self.assertEqual(compositor_ipc.screenshot("/tmp/a b.ppm")["error"],
                         "bad path")
        self.assertEqual(compositor_ipc.screenshot("/tmp/a.ppm", "a b")["error"],
                         "bad output")

    def test_compositor_ctl_dpms_main(self):
        fake = FakeCompositor([{"ok": True, "dpms": "off"}])
        try:
            self.assertEqual(
                compositor_ctl.main(["dpms", "off", "--socket", fake.path]), 0)
            self.assertEqual(fake.requests, ["dpms off"])
        finally:
            fake.close()
        self.assertEqual(
            compositor_ctl.main(["dpms", "off", "--socket",
                                 "/nonexistent/x.sock"]), 1)


class NativeWindowsCompositorTests(unittest.TestCase):
    def test_windows_prefers_compositor_and_skips_page_and_bar(self):
        fake = FakeCompositor([list_response()])
        try:
            with mock.patch.dict(os.environ,
                                 {"JAWNOS_COMPOSITOR_SOCKET": fake.path}):
                rows = native_windows.windows()
            self.assertEqual([r["id"] for r in rows], [7])
            self.assertEqual(rows[0]["app"], "foot")
            self.assertTrue(rows[0]["floating"])
        finally:
            fake.close()

    def test_action_and_switch_desk_use_compositor_when_available(self):
        fake = FakeCompositor([{"ok": True, "id": 7}, {"ok": True}])
        try:
            with mock.patch.dict(os.environ,
                                 {"JAWNOS_COMPOSITOR_SOCKET": fake.path}):
                self.assertTrue(native_windows.action(7, "focus")["ok"])
                self.assertTrue(native_windows.switch_desk(2)["ok"])
            self.assertEqual(fake.requests, ["focus 7", "desk 2"])
        finally:
            fake.close()

    def test_explicit_runner_stays_on_the_sway_path(self):
        calls = []

        def runner(args):
            calls.append(args)
            return {"type": "root", "nodes": []}

        rows = native_windows.windows(runner=runner)
        self.assertEqual(rows, [])
        self.assertEqual(calls, [["-t", "get_tree"]])

    def test_page_window_rows_shape_the_page_snapshot(self):
        rows = native_windows.page_window_rows([
            {"id": "window_1", "app": "mail", "title": "Inbox",
             "desk": "2", "x": "10", "y": 20, "width": 300,
             "height": 200, "z": 7, "visible": 1},
            {"id": "window_2", "app": "notes", "stack": 9,
             "visible": False},
            {"id": "", "app": "bad"},
            "not a row",
        ])
        self.assertEqual([r["id"] for r in rows], ["window_1", "window_2"])
        self.assertEqual(rows[0]["width"], 300)
        self.assertEqual(rows[0]["height"], 200)
        self.assertEqual(rows[0]["stack"], 7)
        self.assertTrue(rows[0]["visible"])
        self.assertEqual(rows[1]["title"], "notes")
        self.assertEqual(rows[1]["stack"], 9)
        self.assertFalse(rows[1]["visible"])

    def test_report_page_windows_sends_desk_clear_and_rows(self):
        fake = FakeCompositor([
            {"ok": True},
            {"ok": True},
            {"ok": True, "page_window": "window_10"},
            {"ok": True, "page_window": "window_10", "fullscreen": True},
            {"ok": True, "actions": [
                {"id": "window_10", "action": "close"},
            ]},
        ])
        try:
            res = native_windows.report_page_windows([
                {"id": "window_10", "app": "mail", "title": "Inbox",
                 "desk": 2, "x": 40, "y": 70, "w": 500, "h": 400,
                 "z": 101, "visible": True, "fullscreen": True},
                {"id": "", "app": "skip"},
            ], active_desk=2, path=fake.path)
            self.assertEqual(res, {
                "ok": True, "reported": 1,
                "actions": [{"id": "window_10", "action": "close"}],
            })
            self.assertEqual(fake.requests, [
                "desk 2",
                "page-windows clear",
                "page-window window_10 mail 2 40 70 500 400 101 1 Inbox",
                "page-window-fullscreen window_10 1",
                "page-actions",
            ])
        finally:
            fake.close()

    def test_report_page_windows_stops_on_desk_error(self):
        fake = FakeCompositor([{"ok": False, "error": "no such desk"}])
        try:
            res = native_windows.report_page_windows([
                {"id": "window_10", "app": "mail", "title": "Inbox",
                 "desk": 2, "x": 40, "y": 70, "w": 500, "h": 400,
                 "z": 101, "visible": True},
            ], active_desk=2, path=fake.path)
            self.assertEqual(res, {"ok": False, "error": "no such desk"})
            self.assertEqual(fake.requests, ["desk 2"])
        finally:
            fake.close()

    def test_report_page_windows_skips_without_a_compositor(self):
        self.assertEqual(
            native_windows.report_page_windows([], path="/nonexistent/x.sock"),
            {"ok": True, "reported": 0, "skipped": True})

    def test_action_refuses_unknown_name_before_ipc(self):
        fake = FakeCompositor([])
        try:
            with mock.patch.dict(os.environ,
                                 {"JAWNOS_COMPOSITOR_SOCKET": fake.path}):
                res = native_windows.action(7, "kill")
            self.assertFalse(res["ok"])
            self.assertEqual(res["error"], "unknown action")
            self.assertEqual(fake.requests, [])
        finally:
            fake.close()


class BackgroundTests(unittest.TestCase):
    def test_background_colour_and_image_send_the_new_verbs(self):
        fake = FakeCompositor([
            {"ok": True, "background": "plain", "colour": "#102030"},
            {"ok": True, "background": "image", "path": "/tmp/b.ppm",
             "width": 800, "height": 600},
            {"ok": True, "background": "image", "path": "/tmp/b.ppm",
             "width": 800, "height": 600, "colour": "#102030"},
        ])
        try:
            self.assertTrue(compositor_ipc.background_colour(
                "#102030", path=fake.path)["ok"])
            self.assertTrue(compositor_ipc.background_image(
                "/tmp/b.ppm", path=fake.path)["ok"])
            self.assertTrue(compositor_ipc.background_image(
                "/tmp/b.ppm", "#102030", path=fake.path)["ok"])
            self.assertEqual(fake.requests, [
                "background plain #102030",
                "background image /tmp/b.ppm",
                "background image /tmp/b.ppm #102030",
            ])
        finally:
            fake.close()

    def test_background_refuses_bad_paths_and_colours(self):
        self.assertEqual(compositor_ipc.background_colour("")["error"],
                         "bad colour")
        self.assertEqual(compositor_ipc.background_colour("red green")["error"],
                         "bad colour")
        self.assertEqual(compositor_ipc.background_image("/tmp/a b.ppm")["error"],
                         "bad path")
        self.assertEqual(compositor_ipc.background_image(
            "/tmp/a.ppm", "#00 00")["error"], "bad colour")

    def test_compositor_ctl_background_main(self):
        fake = FakeCompositor([
            {"ok": True, "background": "plain", "colour": "#abcdef"},
            {"ok": True, "background": "image", "path": "/tmp/b.ppm",
             "width": 1, "height": 1},
        ])
        try:
            self.assertEqual(compositor_ctl.main([
                "background", "plain", "#abcdef", "--socket", fake.path]), 0)
            self.assertEqual(compositor_ctl.main([
                "background", "image", "/tmp/b.ppm", "--socket", fake.path]), 0)
            self.assertEqual(fake.requests, [
                "background plain #abcdef",
                "background image /tmp/b.ppm",
            ])
        finally:
            fake.close()


class OutputTests(unittest.TestCase):
    def test_outputs_parse_box_mode_scale_and_modes(self):
        fake = FakeCompositor([{
            "ok": True,
            "outputs": [
                {"name": "eDP-1", "x": 0, "y": 0, "w": 1366,
                 "h": 768, "mode_width": 1366, "mode_height": 768,
                 "scale": 1.0, "transform": "normal", "enabled": True,
                 "modes": ["1366x768", "1280x720", "1366x768"]},
                {"name": "HDMI-1", "x": 1366, "y": 0, "w": 1920,
                 "h": 1080, "mode_width": 1920, "mode_height": 1080,
                 "scale": 1.5, "transform": "flipped-90", "enabled": True,
                 "modes": ["1920x1080"]},
            ],
        }])
        try:
            rows = compositor_ipc.outputs(path=fake.path)
            self.assertEqual(fake.requests, ["outputs"])
            self.assertEqual([r["name"] for r in rows], ["eDP-1", "HDMI-1"])
            self.assertEqual(rows[0]["mode"], "1366x768")
            self.assertEqual(rows[0]["width"], 1366)
            self.assertEqual(rows[0]["modes"], ["1366x768", "1280x720"])
            self.assertEqual(rows[1]["x"], 1366)
            self.assertAlmostEqual(rows[1]["scale"], 1.5)
            self.assertEqual(rows[0]["transform"], "normal")
            self.assertEqual(rows[1]["transform"], "flipped-90")
            self.assertTrue(rows[0]["enabled"])
        finally:
            fake.close()

    def test_outputs_failure_is_empty(self):
        self.assertEqual(compositor_ipc.outputs(path="/nonexistent/x.sock"),
                         [])
        self.assertEqual(compositor_ipc.output_rows({"ok": False}), [])
        self.assertEqual(compositor_ipc.output_rows("nope"), [])

    def test_output_mode_sends_name_and_mode(self):
        fake = FakeCompositor([{"ok": True, "name": "HDMI-1",
                                "mode": "1366x768"}])
        try:
            res = compositor_ipc.output_mode("HDMI-1", 1366, 768,
                                             path=fake.path)
            self.assertTrue(res["ok"])
            self.assertEqual(res["mode"], "1366x768")
            self.assertEqual(fake.requests, ["output HDMI-1 mode 1366x768"])
        finally:
            fake.close()
        self.assertEqual(compositor_ipc.output_mode("", 1, 1)["error"],
                         "bad output")
        self.assertEqual(compositor_ipc.output_mode("HDMI 1", 1, 1)["error"],
                         "bad output")
        self.assertEqual(compositor_ipc.output_mode("HDMI-1", 0, 1)["error"],
                         "bad mode")
        self.assertEqual(compositor_ipc.output_mode("HDMI-1", "x", 1)["error"],
                         "bad mode")

    def test_output_enable_sends_state_and_ctl_enable(self):
        fake = FakeCompositor([
            {"ok": True, "name": "HDMI-1", "enabled": False},
            {"ok": True, "name": "HDMI-1", "enabled": True},
        ])
        out = io.StringIO()
        try:
            res = compositor_ipc.output_enable("HDMI-1", False,
                                               path=fake.path)
            self.assertTrue(res["ok"])
            self.assertFalse(res["enabled"])
            with mock.patch("sys.stdout", out):
                self.assertEqual(compositor_ctl.main([
                    "output", "HDMI-1", "enable", "--socket",
                    fake.path]), 0)
            self.assertEqual(fake.requests, [
                "output HDMI-1 disable",
                "output HDMI-1 enable",
            ])
            self.assertIn("HDMI-1 enabled", out.getvalue())
        finally:
            fake.close()
        self.assertEqual(compositor_ipc.output_enable("", True)["error"],
                         "bad output")
        self.assertEqual(compositor_ipc.output_enable("HDMI 1", True)["error"],
                         "bad output")

    def test_output_scale_sends_name_and_scale(self):
        fake = FakeCompositor([
            {"ok": True, "name": "HDMI-1", "scale": 1.5},
            {"ok": True, "name": "HDMI-1", "scale": 2.0},
        ])
        out = io.StringIO()
        try:
            res = compositor_ipc.output_scale("HDMI-1", 1.5,
                                              path=fake.path)
            self.assertTrue(res["ok"])
            self.assertAlmostEqual(res["scale"], 1.5)
            with mock.patch("sys.stdout", out):
                self.assertEqual(compositor_ctl.main([
                    "output", "HDMI-1", "scale", "2",
                    "--socket", fake.path]), 0)
            self.assertEqual(fake.requests, [
                "output HDMI-1 scale 1.5",
                "output HDMI-1 scale 2",
            ])
            self.assertIn("HDMI-1 scale 2", out.getvalue())
        finally:
            fake.close()
        self.assertEqual(compositor_ipc.output_scale("", 1.5)["error"],
                         "bad output")
        self.assertEqual(compositor_ipc.output_scale("HDMI 1", 1.5)["error"],
                         "bad output")
        self.assertEqual(compositor_ipc.output_scale("HDMI-1", 0.4)["error"],
                         "bad scale")
        self.assertEqual(compositor_ipc.output_scale("HDMI-1", 9)["error"],
                         "bad scale")
        self.assertEqual(compositor_ipc.output_scale("HDMI-1", "x")["error"],
                         "bad scale")
        self.assertEqual(compositor_ctl.main([
            "output", "HDMI-1", "scale", "bad", "--socket",
            "/nonexistent/x.sock"]), 2)
        self.assertEqual(compositor_ctl.parse_scale("1.5"), 1.5)
        self.assertIsNone(compositor_ctl.parse_scale("bad"))
        self.assertIsNone(compositor_ctl.parse_scale("9"))

    def test_output_transform_sends_name_and_transform(self):
        fake = FakeCompositor([
            {"ok": True, "name": "HDMI-1", "transform": "90"},
            {"ok": True, "name": "HDMI-1", "transform": "flipped-90"},
            {"ok": True, "name": "HDMI-1", "transform": "180"},
        ])
        out = io.StringIO()
        try:
            res = compositor_ipc.output_transform("HDMI-1", "90",
                                                  path=fake.path)
            self.assertTrue(res["ok"])
            self.assertEqual(res["transform"], "90")
            res = compositor_ipc.output_transform("HDMI-1", "FLIPPED-90",
                                                  path=fake.path)
            self.assertTrue(res["ok"])
            self.assertEqual(res["transform"], "flipped-90")
            with mock.patch("sys.stdout", out):
                self.assertEqual(compositor_ctl.main([
                    "output", "HDMI-1", "transform", "180",
                    "--socket", fake.path]), 0)
            self.assertEqual(fake.requests, [
                "output HDMI-1 transform 90",
                "output HDMI-1 transform flipped-90",
                "output HDMI-1 transform 180",
            ])
            self.assertIn("HDMI-1 transform 180", out.getvalue())
        finally:
            fake.close()
        self.assertEqual(compositor_ipc.output_transform("", "90")["error"],
                         "bad output")
        self.assertEqual(compositor_ipc.output_transform("HDMI 1", "90")["error"],
                         "bad output")
        self.assertEqual(compositor_ipc.output_transform("HDMI-1", "")["error"],
                         "bad transform")
        self.assertEqual(compositor_ipc.output_transform("HDMI-1", "sideways")["error"],
                         "bad transform")
        self.assertEqual(compositor_ctl.main([
            "output", "HDMI-1", "transform", "bad", "--socket",
            "/nonexistent/x.sock"]), 2)
        self.assertEqual(compositor_ctl.parse_transform("90"), "90")
        self.assertEqual(compositor_ctl.parse_transform("FLIPPED-90"),
                         "flipped-90")
        self.assertIsNone(compositor_ctl.parse_transform("sideways"))
        self.assertIsNone(compositor_ctl.parse_transform(""))

    def test_compositor_ctl_outputs_json_and_output_main(self):
        fake = FakeCompositor([
            {"ok": True, "outputs": [
                {"name": "HEADLESS-1", "x": 0, "y": 0, "w": 800,
                 "h": 600, "mode_width": 800, "mode_height": 600,
                 "scale": 1.0, "enabled": True, "modes": ["800x600"]},
            ]},
            {"ok": True, "name": "HEADLESS-1", "mode": "800x600"},
        ])
        out = io.StringIO()
        try:
            with mock.patch("sys.stdout", out):
                self.assertEqual(compositor_ctl.main([
                    "outputs", "--json", "--socket", fake.path]), 0)
            rows = json.loads(out.getvalue())
            self.assertEqual(rows[0]["name"], "HEADLESS-1")
            self.assertEqual(rows[0]["mode"], "800x600")
            self.assertEqual(compositor_ctl.main([
                "output", "HEADLESS-1", "mode", "800x600",
                "--socket", fake.path]), 0)
            self.assertEqual(fake.requests, [
                "outputs",
                "output HEADLESS-1 mode 800x600",
            ])
        finally:
            fake.close()
        self.assertEqual(compositor_ctl.main([
            "output", "HEADLESS-1", "mode", "bad", "--socket",
            "/nonexistent/x.sock"]), 2)
        self.assertEqual(compositor_ctl.parse_mode("1366x768"), (1366, 768))
        self.assertIsNone(compositor_ctl.parse_mode("1366"))

    def test_compositor_ctl_outputs_text_shows_scale_and_transform(self):
        fake = FakeCompositor([{
            "ok": True,
            "outputs": [
                {"name": "eDP-1", "x": 0, "y": 0, "w": 1366,
                 "h": 768, "mode_width": 1366, "mode_height": 768,
                 "scale": 1.0, "transform": "normal", "enabled": True,
                 "modes": ["1366x768"]},
                {"name": "HDMI-1", "x": 1366, "y": 0, "w": 960,
                 "h": 540, "mode_width": 1920, "mode_height": 1080,
                 "scale": 2.0, "transform": "flipped-90", "enabled": True,
                 "modes": ["1920x1080"]},
            ],
        }])
        out = io.StringIO()
        try:
            with mock.patch("sys.stdout", out):
                self.assertEqual(compositor_ctl.main([
                    "outputs", "--socket", fake.path]), 0)
            lines = out.getvalue().splitlines()
            self.assertEqual(lines, [
                "eDP-1 1366x768 1366x768 scale 1 transform normal",
                "HDMI-1 1920x1080 960x540 scale 2 transform flipped-90",
            ])
        finally:
            fake.close()

    def test_compositor_ctl_status_prints_the_window_list(self):
        fake = FakeCompositor([{
            "ok": True, "backend": "jawnos-compositor",
            "active_desk": 1, "usable": [0, 0, 800, 600], "windows": [],
        }])
        out = io.StringIO()
        try:
            with mock.patch("sys.stdout", out):
                self.assertEqual(compositor_ctl.main([
                    "status", "--socket", fake.path]), 0)
            row = json.loads(out.getvalue())
            self.assertEqual(row["usable"], [0, 0, 800, 600])
            self.assertEqual(fake.requests, ["status"])
        finally:
            fake.close()


class CtlWindowActionTests(unittest.TestCase):
    def test_ctl_window_focus_and_minimize_and_restore(self):
        fake = FakeCompositor([{"ok": True, "id": 7}])
        out = io.StringIO()
        try:
            with mock.patch("sys.stdout", out):
                self.assertEqual(compositor_ctl.main([
                    "window", "7", "focus", "--socket", fake.path]), 0)
            self.assertEqual(fake.requests, ["focus 7"])
            self.assertIn("focus 7", out.getvalue())
        finally:
            fake.close()
        fake = FakeCompositor([{"ok": True}])
        try:
            self.assertEqual(compositor_ctl.main([
                "window", "7", "minimize", "--socket", fake.path]), 0)
            self.assertEqual(fake.requests, ["minimize 7"])
        finally:
            fake.close()
        fake = FakeCompositor([{"ok": True}, {"ok": True}])
        try:
            self.assertEqual(compositor_ctl.main([
                "window", "7", "restore", "--socket", fake.path]), 0)
            self.assertEqual(fake.requests, ["minimize 7 0", "focus 7"])
        finally:
            fake.close()
        self.assertEqual(compositor_ctl.window_action(0, "focus")["error"],
                         "bad window")
        self.assertEqual(compositor_ctl.window_action("x", "focus")["error"],
                         "bad window")

    def test_ctl_desk_and_cycle(self):
        fake = FakeCompositor([{"ok": True, "desk": 3}, {"ok": True}])
        out = io.StringIO()
        try:
            with mock.patch("sys.stdout", out):
                self.assertEqual(compositor_ctl.main([
                    "desk", "3", "--socket", fake.path]), 0)
                self.assertEqual(compositor_ctl.main([
                    "cycle", "-1", "--socket", fake.path]), 0)
            self.assertEqual(fake.requests, ["desk 3", "cycle -1"])
            self.assertIn("desk 3", out.getvalue())
            self.assertIn("cycled -1", out.getvalue())
        finally:
            fake.close()

    def test_ctl_snapshot_and_screenshot(self):
        snap = {"ok": True, "id": 7, "path": "/tmp/a.ppm", "width": 800,
                "height": 600, "x": 0, "y": 30, "scale": 2}
        shot = {"ok": True, "path": "/tmp/s.ppm", "width": 1280,
                "height": 720, "x": 0, "y": 0}
        fake = FakeCompositor([snap, shot])
        out = io.StringIO()
        try:
            with mock.patch("sys.stdout", out):
                self.assertEqual(compositor_ctl.main([
                    "snapshot", "7", "/tmp/a.ppm", "2", "--socket",
                    fake.path]), 0)
                self.assertEqual(compositor_ctl.main([
                    "screenshot", "/tmp/s.ppm", "HDMI-1", "--socket",
                    fake.path]), 0)
            self.assertEqual(fake.requests, [
                "snapshot 7 /tmp/a.ppm 2",
                "screenshot /tmp/s.ppm HDMI-1",
            ])
            lines = [json.loads(line) for line in out.getvalue().splitlines()]
            self.assertEqual(lines[0]["width"], 800)
            self.assertEqual(lines[1]["path"], "/tmp/s.ppm")
        finally:
            fake.close()

    def test_ctl_window_failure_is_reported(self):
        fake = FakeCompositor([{"ok": False, "error": "no such window"}])
        err = io.StringIO()
        try:
            with mock.patch("sys.stderr", err):
                self.assertEqual(compositor_ctl.main([
                    "window", "7", "close", "--socket", fake.path]), 1)
            self.assertIn("no such window", err.getvalue())
        finally:
            fake.close()


class CtlPageTests(unittest.TestCase):
    def test_ctl_page_queues_one_action(self):
        fake = FakeCompositor([
            {"ok": True, "id": "window_10", "action": "close"},
        ])
        out = io.StringIO()
        try:
            with mock.patch("sys.stdout", out):
                self.assertEqual(compositor_ctl.main([
                    "page", "window_10", "close", "--socket",
                    fake.path]), 0)
            self.assertEqual(fake.requests,
                             ["page-action window_10 close"])
            self.assertIn("close window_10", out.getvalue())
        finally:
            fake.close()

    def test_ctl_pages_lists_rows_as_json_or_lines(self):
        payload = {"ok": True, "active_desk": 1, "usable": [0, 0, 800, 600],
                   "windows": [
                       {"kind": "page", "id": "window_10", "app": "mail",
                        "name": "Inbox", "title": "Inbox", "x": 10, "y": 20,
                        "w": 300, "h": 200, "visible": True,
                        "mapped": True, "focused": True, "surface": True,
                        "occluded": False, "desk": 1, "stack": 5},
                       {"kind": "page", "id": "window_11", "app": "notes",
                        "name": "Notes", "title": "Notes", "x": 0, "y": 30,
                        "w": 400, "h": 300, "visible": False,
                        "mapped": True, "focused": False, "surface": True,
                        "occluded": True, "desk": 1, "stack": 4},
                   ]}
        fake = FakeCompositor([payload, payload])
        out = io.StringIO()
        try:
            with mock.patch("sys.stdout", out):
                self.assertEqual(compositor_ctl.main([
                    "pages", "--json", "--socket", fake.path]), 0)
            rows = json.loads(out.getvalue())
            self.assertEqual([r["id"] for r in rows],
                             ["window_10", "window_11"])
            out2 = io.StringIO()
            with mock.patch("sys.stdout", out2):
                self.assertEqual(compositor_ctl.main([
                    "pages", "--socket", fake.path]), 0)
            text = out2.getvalue()
            self.assertIn("window_10 mail Inbox 300x200 focused", text)
            self.assertIn("window_11 notes Notes 400x300 occluded hidden",
                          text)
        finally:
            fake.close()

    def test_ctl_pages_reports_list_errors(self):
        fake = FakeCompositor([{"ok": False, "error": "list refused"}])
        out, err = io.StringIO(), io.StringIO()
        try:
            with mock.patch("sys.stdout", out), mock.patch("sys.stderr", err):
                self.assertEqual(compositor_ctl.main([
                    "pages", "--json", "--socket", fake.path]), 1)
            self.assertEqual(out.getvalue(), "")
            self.assertIn("list refused", err.getvalue())
        finally:
            fake.close()
        err2 = io.StringIO()
        with mock.patch("sys.stderr", err2):
            self.assertEqual(compositor_ctl.main([
                "pages", "--socket", "/nonexistent/x.sock"]), 1)
        self.assertIn("unavailable", err2.getvalue())


class PageActionTests(unittest.TestCase):
    def test_page_actions_drains_queued_controls(self):
        fake = FakeCompositor([{"ok": True, "actions": [
            {"id": "window_10", "action": "close"},
            {"id": "window 11", "action": "minimize"},
            {"id": "window_12", "action": "fullscreen"},
            {"id": "", "action": "close"},
            {"id": "window_13", "action": "explode"},
            "bad",
        ]}])
        try:
            rows = compositor_ipc.page_actions(path=fake.path)
            self.assertEqual(rows, [
                {"id": "window_10", "action": "close"},
                {"id": "window_11", "action": "minimize"},
                {"id": "window_12", "action": "fullscreen"},
            ])
            self.assertEqual(fake.requests, ["page-actions"])
        finally:
            fake.close()
        self.assertEqual(compositor_ipc.page_actions(
            path="/nonexistent/x.sock"), [])

    def test_page_action_queues_one_control(self):
        fake = FakeCompositor([
            {"ok": True, "id": "window_10", "action": "close"},
        ])
        try:
            res = compositor_ipc.page_action("window_10", "close",
                                            path=fake.path)
            self.assertEqual(res, {"ok": True, "id": "window_10",
                                   "action": "close"})
            self.assertEqual(fake.requests,
                             ["page-action window_10 close"])
        finally:
            fake.close()
        self.assertEqual(compositor_ipc.page_action("", "close")["error"],
                         "bad window")
        self.assertEqual(compositor_ipc.page_action("w", "explode")["error"],
                         "bad action")


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
# tests-for: desktop/jawnos_desktop/video_wayland.py
"""Tests for the Qt-free Wayland video picture host (video_wayland.py).

Pure checks: page rect to compositor rect, sink/decoder availability, window
row lookup, and the helper-process lifecycle with fake spawn/compositor calls.
No GStreamer pipeline, Wayland session or compositor socket is touched.
"""

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from jawnos_desktop import video_wayland as vw  # noqa: E402


class VideoWaylandTests(unittest.TestCase):
    def test_page_to_screen_rect_scales_inside_the_window_row(self):
        row = {"x": 100, "y": 40, "w": 1000, "h": 800}
        self.assertEqual(
            vw.page_to_screen_rect(
                {"x": 10, "y": 20, "width": 300, "height": 200}, 1.0, (1000, 800), row),
            (110, 60, 300, 200))
        self.assertEqual(
            vw.page_to_screen_rect(
                {"x": 100, "y": 100, "width": 200, "height": 100}, 1.0, (500, 400), row),
            (300, 240, 400, 200))
        self.assertIsNone(vw.page_to_screen_rect(
            {"x": 0, "y": 0, "width": 0, "height": 10}, 1.0, (1000, 800), row))
        self.assertIsNone(vw.page_to_screen_rect(
            {"x": 0, "y": 0, "width": 10, "height": 10}, 1.0, (0, 0), row))
        self.assertIsNone(vw.page_to_screen_rect(
            {"x": 0, "y": 0, "width": 10, "height": 10}, 1.0, (1000, 800), None))

    def test_available_needs_the_wayland_sink_and_a_decoder(self):
        names = {"waylandsink": 1, "h264parse": 1, "qtdemux": 1,
                 "videoconvert": 1, "avdec_h264": 1}
        self.assertTrue(vw.available(env={}, find=lambda n: names.get(n)))
        self.assertFalse(vw.available(env={"JAWN_VIDEO_NATIVE": "0"},
                                      find=lambda n: names.get(n)))
        names.pop("waylandsink")
        self.assertFalse(vw.available(env={}, find=lambda n: names.get(n)))

    def test_window_row_matches_the_app_identity(self):
        def request(cmd):
            self.assertEqual(cmd, "list")
            return {"ok": True, "windows": [
                {"kind": "native", "id": 1, "app": "JawnOS", "name": "JawnOS"},
                {"kind": "native", "id": 7, "app": "jawnos-video-picture", "name": "gst"},
            ]}
        row = vw.window_row("jawnos-video-picture", request)
        self.assertEqual(row["id"], 7)
        self.assertIsNone(vw.window_row("missing", request))

    def test_host_shows_places_moves_pauses_and_hides(self):
        calls = []

        class Proc:
            def __init__(self):
                self.signals = []
                self.terminated = False
                self.returncode = None
            def poll(self):
                return self.returncode
            def send_signal(self, sig):
                self.signals.append(sig)
            def terminate(self):
                self.terminated = True
                self.returncode = 0
            def wait(self, timeout=None):
                return 0
            def kill(self):
                self.returncode = -9

        proc = Proc()
        rows = [{"ok": True, "windows": []},
                {"ok": True, "windows": [{"kind": "native", "id": 9,
                                          "app": "jawnos-video-picture"}]}]

        def request(cmd):
            calls.append(cmd)
            if cmd == "list":
                return rows.pop(0) if len(rows) > 1 else rows[0]
            return {"ok": True}

        host = vw.WaylandVideoHost(spawn=lambda port: proc, request=request,
                                   sleep=lambda s: None,
                                   now=iter(range(0, 100)).__next__)
        out = host.show(8123, (10, 20, 300, 200))
        self.assertTrue(out["ok"])
        self.assertEqual(out["sink"], "waylandsink")
        self.assertEqual(host.window_id, 9)
        self.assertIn("move 9 10 20 300 200", calls)
        self.assertTrue(host.move((1, 2, 3, 4)))
        self.assertIn("move 9 1 2 3 4", calls)
        self.assertTrue(host.set_paused(True))
        self.assertTrue(host.set_paused(False))
        self.assertTrue(proc.signals)
        self.assertTrue(host.set_behind(False))
        self.assertFalse(host.set_behind(True))
        behind = host.show(8123, (0, 0, 10, 10), behind=True)
        self.assertFalse(behind["ok"])
        self.assertIn("behind", behind["error"])
        self.assertFalse(host.show(0, (0, 0, 10, 10))["ok"])
        host.hide()
        self.assertTrue(proc.terminated)
        self.assertIsNone(host.window_id)

    def test_host_reports_a_process_that_exits(self):
        class Proc:
            returncode = 3
            def poll(self):
                return 3
            def terminate(self):
                pass
            def wait(self, timeout=None):
                return 0

        host = vw.WaylandVideoHost(spawn=lambda port: Proc(),
                                   request=lambda cmd: {"ok": True, "windows": []},
                                   sleep=lambda s: None,
                                   now=iter(range(0, 100)).__next__)
        out = host.show(8123, (0, 0, 10, 10))
        self.assertFalse(out["ok"])
        self.assertIn("exited", out["error"])

    def test_host_reports_a_window_that_never_maps(self):
        class Proc:
            returncode = None
            def poll(self):
                return None
            def send_signal(self, sig):
                pass
            def terminate(self):
                self.returncode = 0
            def wait(self, timeout=None):
                return 0
            def kill(self):
                pass

        host = vw.WaylandVideoHost(spawn=lambda port: Proc(),
                                   request=lambda cmd: {"ok": True, "windows": []},
                                   sleep=lambda s: None,
                                   now=iter(range(0, 100)).__next__,
                                   wait_ms=50)
        out = host.show(8123, (0, 0, 10, 10))
        self.assertFalse(out["ok"])
        self.assertIn("did not map", out["error"])


if __name__ == "__main__":
    unittest.main()

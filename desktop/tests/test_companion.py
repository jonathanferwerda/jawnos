"""Unit tests for the desktop app's ownership of the floating Jawn.

The widget itself needs GTK and a display; these cover the lifetime rules the
shell depends on: pid-file reading, a real start/stop of a stand-in process,
and the display/systemd seams.
"""

import os
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import companion  # noqa: E402


WIDGET_STAND_IN = """#!/usr/bin/env python3
import os, sys, time
path = os.environ["TEST_WIDGET_PID"]
with open(path, "w", encoding="utf-8") as fh:
    fh.write(str(os.getpid()))
time.sleep(30)
"""


class CompanionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old = {key: os.environ.get(key) for key in (
            "XDG_STATE_HOME", "XDG_CONFIG_HOME", "DISPLAY", "WAYLAND_DISPLAY",
            "JAWNOS_WIDGET", "JAWNOS_NO_SYSTEMD", "TEST_WIDGET_PID")}
        os.environ["XDG_STATE_HOME"] = os.path.join(self.tmp.name, "state")
        os.environ["XDG_CONFIG_HOME"] = os.path.join(self.tmp.name, "config")
        os.environ["JAWNOS_NO_SYSTEMD"] = "1"
        os.environ["DISPLAY"] = ":99"
        os.environ.pop("WAYLAND_DISPLAY", None)
        self.script = os.path.join(self.tmp.name, "jawnos-voice-widget")
        with open(self.script, "w", encoding="utf-8") as fh:
            fh.write(WIDGET_STAND_IN)
        os.chmod(self.script, 0o755)
        os.environ["JAWNOS_WIDGET"] = self.script
        os.environ["TEST_WIDGET_PID"] = companion.pid_path()
        os.makedirs(os.path.dirname(companion.pid_path()), exist_ok=True)

    def tearDown(self):
        try:
            companion.stop(wait=1.0)
        except Exception:
            pass
        for key, value in self.old.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        self.tmp.cleanup()

    def test_pid_roundtrip_and_liveness(self):
        self.assertEqual(companion.read_pid(), 0)
        self.assertFalse(companion.alive(0))
        self.assertFalse(companion.alive("not a pid"))
        self.assertTrue(companion.alive(os.getpid()))
        self.assertFalse(companion.running())

    def test_a_real_widget_is_started_and_stopped(self):
        self.assertTrue(companion.start(os.getpid()))
        deadline = time.time() + 5
        while time.time() < deadline and not companion.running():
            time.sleep(0.05)
        self.assertTrue(companion.running(), "the stand-in widget writes its pid")
        pid = companion.read_pid()
        self.assertTrue(companion.alive(pid))
        self.assertTrue(companion.stop(wait=3.0))
        self.assertFalse(companion.alive(pid))
        self.assertEqual(companion.read_pid(), 0)

    def test_a_stale_pid_is_not_signalled(self):
        with open(companion.pid_path(), "w", encoding="utf-8") as fh:
            fh.write(str(os.getpid()))
        # This process is alive, but its command line is not the widget's.
        self.assertFalse(companion.running())
        self.assertFalse(companion.stop(wait=0.1))

    def test_a_widget_tied_to_an_older_app_is_replaced(self):
        self.assertTrue(companion.start(1))
        deadline = time.time() + 5
        while time.time() < deadline and not companion.running():
            time.sleep(0.05)
        old = companion.read_pid()
        self.assertEqual(companion.desktop_owner(old), 1)
        self.assertTrue(companion.start(os.getpid()))
        deadline = time.time() + 5
        while time.time() < deadline:
            if companion.running() and companion.read_pid() != old:
                break
            time.sleep(0.05)
        fresh = companion.read_pid()
        self.assertNotEqual(fresh, old, "the stale session's widget is replaced")
        self.assertEqual(companion.desktop_owner(fresh), os.getpid())

    def test_webui_surface_skips_the_overlay(self):
        from jawnos_desktop import session, voice_service
        session.set_surface('webui')
        with mock.patch.object(voice_service, 'start', return_value=True) as start, \
                mock.patch.object(companion, 'start') as face:
            self.assertFalse(companion.session_start(os.getpid()))
            start.assert_called_once_with()
            face.assert_not_called()
        self.assertEqual(session.surface(), 'webui')
        session.set_surface('desktop')
        self.assertEqual(session.surface(), 'desktop')

    def test_no_display_means_no_start(self):
        os.environ.pop("DISPLAY", None)
        os.environ.pop("WAYLAND_DISPLAY", None)
        self.assertFalse(companion.has_display())
        self.assertFalse(companion.start(os.getpid()))

    def test_missing_widget_is_a_quiet_no_op(self):
        os.environ["JAWNOS_WIDGET"] = os.path.join(self.tmp.name, "missing")
        self.assertFalse(companion.start(os.getpid()))

    def test_systemd_is_skipped_when_asked(self):
        os.environ["JAWNOS_NO_SYSTEMD"] = "1"
        self.assertFalse(companion._systemctl("stop"))


if __name__ == "__main__":
    unittest.main()

"""Unit tests for the listener's desktop-app lifetime and its pid marker.

The real microphone and the systemd unit are hardware; these cover the
session marker, the enabled/helper gates, and a real start/stop of a stand-in
daemon.
"""

import os
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import companion, session, voice_service  # noqa: E402


FAKE_DAEMON = """#!/usr/bin/env python3
import os, sys, time
state = os.environ["XDG_STATE_HOME"]
os.makedirs(os.path.join(state, "jawnos"), exist_ok=True)
path = os.path.join(state, "jawnos", "jawnos-voice.pid")
with open(path, "w", encoding="utf-8") as fh:
    fh.write(str(os.getpid()))
time.sleep(30)
"""

FAKE_APP = """#!/bin/sh
sleep 30
"""


def _write(path, text, mode=0o755):
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text)
    os.chmod(path, mode)


class ListenerLifetimeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old = {key: os.environ.get(key) for key in (
            "XDG_STATE_HOME", "XDG_CONFIG_HOME", "JAWNOS_WAKEWORD",
            "JAWNOS_VOICE_DAEMON", "JAWNOS_VOICE_UNIT", "JAWNOS_NO_SYSTEMD")}
        os.environ["XDG_STATE_HOME"] = os.path.join(self.tmp.name, "state")
        os.environ["XDG_CONFIG_HOME"] = os.path.join(self.tmp.name, "config")
        os.environ["JAWNOS_NO_SYSTEMD"] = "1"
        self.state = os.path.join(self.tmp.name, "state", "jawnos")
        os.makedirs(self.state, exist_ok=True)
        self.helper = os.path.join(self.tmp.name, "jawnos-wakeword")
        _write(self.helper, "#!/bin/sh\nexit 0\n")
        os.environ["JAWNOS_WAKEWORD"] = self.helper
        self.daemon = os.path.join(self.tmp.name, "jawnos-voice-daemon")
        _write(self.daemon, FAKE_DAEMON)
        os.environ["JAWNOS_VOICE_DAEMON"] = self.daemon
        os.environ["JAWNOS_VOICE_UNIT"] = os.path.join(
            self.tmp.name, "missing.service")

    def tearDown(self):
        try:
            voice_service.stop(wait=1.0)
        except Exception:
            pass
        for key, value in self.old.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        self.tmp.cleanup()

    def _settings(self, enabled=True):
        path = voice_service.voice.settings_path()
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write('{"enabled": %s, "mode": "hey_jawn"}' %
                     ("true" if enabled else "false"))

    def test_marker_roundtrip_and_a_dead_app_is_gone(self):
        app = os.path.join(self.tmp.name, "jawnos-desktop")
        _write(app, FAKE_APP)
        proc = subprocess.Popen([app])
        try:
            self.assertTrue(session.mark(proc.pid))
            self.assertEqual(session.read_pid(), proc.pid)
            self.assertTrue(session.app_alive())
            self.assertFalse(session.app_left())
        finally:
            proc.terminate()
            proc.wait(timeout=3)
        deadline = time.time() + 3
        while time.time() < deadline and session.app_alive():
            time.sleep(0.05)
        self.assertFalse(session.app_alive())
        self.assertTrue(session.app_left())
        session.clear()
        self.assertFalse(session.app_left())

    def test_disabled_or_unbuilt_is_a_no_op(self):
        self._settings(enabled=False)
        self.assertFalse(voice_service.start())
        self._settings(enabled=True)
        os.chmod(self.helper, 0o644)
        self.assertFalse(voice_service.start())

    def test_a_real_stand_in_listener_starts_and_stops(self):
        self._settings(enabled=True)
        self.assertTrue(voice_service.start())
        deadline = time.time() + 5
        while time.time() < deadline and not voice_service.running():
            time.sleep(0.05)
        self.assertTrue(voice_service.running())
        pid = voice_service.voice.read_pid()
        self.assertTrue(pid)
        self.assertTrue(voice_service.stop(wait=3.0))
        self.assertFalse(session.pid_alive(pid))

    def test_the_session_starts_the_listener_and_drops_the_marker(self):
        with mock.patch.object(voice_service, "start", return_value=True) as start, \
                mock.patch.object(companion, "start", return_value=True) as face:
            self.assertTrue(companion.session_start(os.getpid()))
            start.assert_called_once_with()
            face.assert_called_once()
            self.assertEqual(session.read_pid(), os.getpid())
        with mock.patch.object(voice_service, "stop", return_value=True) as stop, \
                mock.patch.object(companion, "stop", return_value=True) as face:
            self.assertTrue(companion.session_stop())
            stop.assert_called_once_with()
            face.assert_called_once_with()
            self.assertEqual(session.read_pid(), 0)


if __name__ == "__main__":
    unittest.main()

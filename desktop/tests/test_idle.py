"""Idle policy on Sway (jawnos_desktop.idle).

These cover the pure swayidle argv builder and the idle.json reader without
swayidle, swaymsg or a display:

    python3 -m unittest discover -s desktop/tests -p 'test_idle.py'
"""

import json
import os
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import compositor_ipc, idle  # noqa: E402


class ConfigTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = os.path.join(self.tmp.name, "idle.json")

    def write(self, value):
        with open(self.path, "w", encoding="utf-8") as handle:
            if isinstance(value, str):
                handle.write(value)
            else:
                json.dump(value, handle)

    def test_missing_file_is_never(self):
        self.assertEqual(idle.read_config(self.path),
                         {"screen_timeout": 0, "lock_on_sleep": False})

    def test_reads_minutes_and_lock(self):
        self.write({"screen_timeout": 5, "lock_on_sleep": 1})
        self.assertEqual(idle.read_config(self.path),
                         {"screen_timeout": 5, "lock_on_sleep": True})

    def test_bad_values_are_ignored(self):
        self.write("{not json")
        self.assertEqual(idle.read_config(self.path)["screen_timeout"], 0)
        self.write({"screen_timeout": "nope", "lock_on_sleep": 0})
        self.assertEqual(idle.read_config(self.path)["screen_timeout"], 0)
        self.write({"screen_timeout": -4})
        self.assertEqual(idle.read_config(self.path)["screen_timeout"], 0)


class ArgsTests(unittest.TestCase):
    def test_never_and_no_lock_runs_nothing(self):
        self.assertIsNone(idle.swayidle_args(
            {"screen_timeout": 0, "lock_on_sleep": False},
            swayidle="/usr/bin/swayidle", swaylock="/usr/bin/swaylock",
            swaymsg="/usr/bin/swaymsg"))

    def test_timeout_locks_turns_dpms_off_and_resumes(self):
        args = idle.swayidle_args(
            {"screen_timeout": 5, "lock_on_sleep": False},
            swayidle="/usr/bin/swayidle", swaylock="/usr/bin/swaylock",
            swaymsg="/usr/bin/swaymsg")
        self.assertEqual(args, [
            "/usr/bin/swayidle", "-w",
            "timeout", "300", "/usr/bin/swaylock -f -c 000000",
            "timeout", "300", "/usr/bin/swaymsg output '*' dpms off",
            "resume", "/usr/bin/swaymsg output '*' dpms on",
        ])

    def test_suspend_lock_adds_before_sleep(self):
        args = idle.swayidle_args(
            {"screen_timeout": 0, "lock_on_sleep": True},
            swayidle="swayidle", swaylock="/bin/swaylock", swaymsg="/bin/swaymsg")
        self.assertEqual(args, [
            "swayidle", "-w",
            "before-sleep", "/bin/swaylock -f -c 000000",
        ])

    def test_missing_tools_drop_only_their_events(self):
        none = idle.swayidle_args(
            {"screen_timeout": 5, "lock_on_sleep": False},
            swayidle="swayidle", swaylock="", swaymsg="")
        self.assertIsNone(none)
        lock_only = idle.swayidle_args(
            {"screen_timeout": 5, "lock_on_sleep": False},
            swayidle="swayidle", swaylock="/bin/swaylock", swaymsg="")
        self.assertEqual(lock_only, [
            "swayidle", "-w", "timeout", "300", "/bin/swaylock -f -c 000000",
        ])
        dpms_only = idle.swayidle_args(
            {"screen_timeout": 5, "lock_on_sleep": False},
            swayidle="swayidle", swaylock="", swaymsg="/bin/swaymsg")
        self.assertEqual(dpms_only, [
            "swayidle", "-w",
            "timeout", "300", "/bin/swaymsg output '*' dpms off",
            "resume", "/bin/swaymsg output '*' dpms on",
        ])

    def test_compositor_timeout_uses_jawnos_lock_and_ctl(self):
        args = idle.swayidle_args(
            {"screen_timeout": 5, "lock_on_sleep": False},
            swayidle="/usr/bin/swayidle", source="compositor",
            jawnos_lock="/usr/bin/jawnos-lock",
            compositor_ctl="/usr/bin/jawnos-compositor-ctl")
        self.assertEqual(args, [
            "/usr/bin/swayidle", "-w",
            "timeout", "300", "/usr/bin/jawnos-lock",
            "timeout", "300",
            "/usr/bin/jawnos-compositor-ctl dpms off",
            "resume", "/usr/bin/jawnos-compositor-ctl dpms on",
        ])

    def test_compositor_suspend_lock_uses_jawnos_lock(self):
        args = idle.swayidle_args(
            {"screen_timeout": 0, "lock_on_sleep": True},
            swayidle="swayidle", source="compositor",
            jawnos_lock="/bin/jawnos-lock", compositor_ctl="")
        self.assertEqual(args, [
            "swayidle", "-w", "before-sleep", "/bin/jawnos-lock",
        ])

    def test_compositor_missing_tools_drop_only_their_events(self):
        self.assertIsNone(idle.swayidle_args(
            {"screen_timeout": 5, "lock_on_sleep": True},
            swayidle="swayidle", source="compositor",
            jawnos_lock="", compositor_ctl=""))
        dpms_only = idle.swayidle_args(
            {"screen_timeout": 5, "lock_on_sleep": False},
            swayidle="swayidle", source="compositor",
            jawnos_lock="", compositor_ctl="/bin/ctl")
        self.assertEqual(dpms_only, [
            "swayidle", "-w",
            "timeout", "300", "/bin/ctl dpms off",
            "resume", "/bin/ctl dpms on",
        ])

    def test_resolve_source_prefers_the_compositor_socket(self):
        self.assertEqual(idle.resolve_source("sway"), "sway")
        self.assertEqual(idle.resolve_source("compositor"), "compositor")
        with mock.patch.object(compositor_ipc, "available", return_value=True):
            self.assertEqual(idle.resolve_source("auto"), "compositor")
        with mock.patch.object(compositor_ipc, "available", return_value=False):
            self.assertEqual(idle.resolve_source("auto"), "sway")


class RunnerTests(unittest.TestCase):
    def test_runner_starts_swayidle_then_stops_on_change(self):
        import threading
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        path = os.path.join(tmp.name, "idle.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump({"screen_timeout": 5, "lock_on_sleep": 0}, handle)
        stop = threading.Event()
        spawned = []

        class Proc:
            def __init__(self):
                self.stopped = False

            def terminate(self):
                self.stopped = True

            def wait(self, timeout=None):
                return 0

            def kill(self):
                self.stopped = True

        def popen(argv):
            spawned.append(list(argv))
            stop.set()
            return Proc()

        which = lambda name: "/usr/bin/" + name
        runner = idle.IdleRunner(stop_event=stop, interval=0.2, path=path,
                                 popen=popen, which=which)
        runner.run()
        self.assertEqual(len(spawned), 1)
        self.assertIn("timeout", spawned[0])
        self.assertIn("300", spawned[0])

    def test_missing_swayidle_warns_once_not_every_poll(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        path = os.path.join(tmp.name, "idle.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump({"screen_timeout": 5, "lock_on_sleep": 0}, handle)

        class Log:
            def __init__(self):
                self.warnings = []

            def warning(self, message, *args):
                self.warnings.append(message % args if args else message)

            def info(self, *_args):
                pass

        log = Log()
        have = {"swayidle": False}

        def which(name):
            if name == "swayidle":
                return "/usr/bin/swayidle" if have["swayidle"] else ""
            return "/usr/bin/" + name

        runner = idle.IdleRunner(path=path, which=which, logger=log)
        self.assertIsNone(runner._desired())
        self.assertIsNone(runner._desired())
        self.assertEqual(len(log.warnings), 1)
        self.assertIn("swayidle is not installed", log.warnings[0])
        have["swayidle"] = True
        self.assertIsNotNone(runner._desired())
        have["swayidle"] = False
        self.assertIsNone(runner._desired())
        self.assertEqual(len(log.warnings), 2)

    def test_compositor_runner_uses_jawnos_lock_and_ctl(self):
        import threading
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        path = os.path.join(tmp.name, "idle.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump({"screen_timeout": 2, "lock_on_sleep": 1}, handle)
        stop = threading.Event()
        spawned = []

        class Proc:
            def terminate(self):
                pass

            def wait(self, timeout=None):
                return 0

            def kill(self):
                pass

        def popen(argv):
            spawned.append(list(argv))
            stop.set()
            return Proc()

        which = lambda name: "/usr/bin/" + name
        runner = idle.IdleRunner(stop_event=stop, interval=0.2, path=path,
                                 popen=popen, which=which, source="compositor")
        runner.run()
        self.assertEqual(len(spawned), 1)
        self.assertIn("/usr/bin/jawnos-lock", spawned[0])
        self.assertIn("/usr/bin/jawnos-compositor-ctl dpms off", spawned[0])
        self.assertIn("before-sleep", spawned[0])


if __name__ == "__main__":
    unittest.main()

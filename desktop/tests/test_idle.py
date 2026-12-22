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

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import idle  # noqa: E402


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


if __name__ == "__main__":
    unittest.main()

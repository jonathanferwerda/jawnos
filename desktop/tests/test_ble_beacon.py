"""Unit tests for the gateway beacon child.

The advertisement itself is BlueZ's; these cover the child the bridge manages:
start, stop, the env switch, and the restart path.
"""

import os
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))


class BeaconTests(unittest.TestCase):
    def setUp(self):
        try:
            from jawnos_desktop import ble
        except Exception as exc:  # pragma: no cover - no D-Bus/BlueZ here
            self.skipTest("the desktop BLE bridge cannot load here: %s" % exc)
        self.ble = ble
        self.bridge = ble.Bridge(log=lambda *a: None)
        self.proc = mock.Mock()
        self.proc.stdin = mock.Mock()
        self.proc.poll.return_value = None

    def test_start_turns_advertising_on(self):
        with mock.patch.object(self.ble.subprocess, "Popen",
                               return_value=self.proc) as popen:
            self.bridge._start_advertisement()
        popen.assert_called_once()
        self.assertEqual(popen.call_args[0][0], ["bluetoothctl"])
        self.proc.stdin.write.assert_called_with("advertise on\n")
        self.proc.stdin.flush.assert_called()
        self.assertIs(self.bridge._adv_process, self.proc)

    def test_stop_turns_advertising_off(self):
        self.bridge._adv_process = self.proc
        self.bridge._stop_advertisement()
        self.proc.stdin.write.assert_called_with("advertise off\n")
        self.proc.stdin.close.assert_called()
        self.proc.wait.assert_called()
        self.assertIsNone(self.bridge._adv_process)

    def test_the_switch_disables_it(self):
        with mock.patch.dict(os.environ, {"JAWNOS_BLE_GATEWAY": "0"}):
            with mock.patch.object(self.ble.subprocess, "Popen") as popen:
                self.bridge._start_advertisement()
        popen.assert_not_called()
        self.assertIsNone(self.bridge._adv_process)

    def test_a_dead_child_is_started_again(self):
        self.proc.poll.return_value = 1
        self.bridge._adv_process = self.proc
        self.bridge._adv_next_try = 0
        with mock.patch.dict(os.environ, {"JAWNOS_BLE_GATEWAY": "1"}):
            with mock.patch.object(self.ble.subprocess, "Popen",
                                   return_value=self.proc) as popen:
                self.bridge._maintain()
        popen.assert_called_once()

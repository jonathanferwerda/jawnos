"""Unit tests for the desktop BLE scan's bookkeeping.

The radio and D-Bus are not needed: these cover the rules that made a repeat
scan report 0 - the seed without an RSSI, the live update that only moves the
RSSI, and the median over a window.

``python3 -m unittest discover -s desktop/tests -p 'test_ble_scan.py'``
"""

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import ble_scan  # noqa: E402

WATCH = "64:E8:33:4B:38:39"
SEED = {
    "Address": WATCH,
    "Alias": "T-",
    "UUIDs": ["6e400001-b5a3-f393-e0a9-e50e24dcca9e"],
    "ManufacturerData": {65535: [0x4A, 0x57, 0x01, 0x01, 0x01,
                                 0x34, 0x39, 0x32, 0x39, 0x35, 0x39, 0x32]},
}


class RssiTests(unittest.TestCase):
    def test_zero_and_missing_are_not_measurements(self):
        self.assertIsNone(ble_scan.rssi_value({}))
        self.assertIsNone(ble_scan.rssi_value({"RSSI": 0}))
        self.assertIsNone(ble_scan.rssi_value({"RSSI": None}))
        self.assertIsNone(ble_scan.rssi_value({"RSSI": "not a number"}))

    def test_a_real_reading_is_kept(self):
        self.assertEqual(ble_scan.rssi_value({"RSSI": -47}), -47)


class FieldTests(unittest.TestCase):
    def test_event_fields_match_the_scan_payload(self):
        name, uuids, manufacturer = ble_scan.event_fields(SEED)
        self.assertEqual(name, "T-")
        self.assertEqual(uuids, ["6e400001-b5a3-f393-e0a9-e50e24dcca9e"])
        self.assertEqual(manufacturer, {"65535": "4a5701010134393239353932"})

    def test_merge_applies_changes_and_invalidations(self):
        merged = ble_scan.merge_props(
            {"RSSI": -47, "Alias": "T-"}, {"RSSI": -44}, ["Alias"])
        self.assertEqual(merged, {"RSSI": -44})


class MedianTests(unittest.TestCase):
    def test_odd_and_even_counts(self):
        self.assertEqual(ble_scan.median([-41, -40, -50]), -41)
        self.assertEqual(ble_scan.median([-40, -50]), -45)
        self.assertIsNone(ble_scan.median([]))


class ScanStateTests(unittest.TestCase):
    def test_seed_without_rssi_does_not_hide_the_live_value(self):
        state = ble_scan.ScanState()
        # The cached view BlueZ hands before discovery: no RSSI.
        self.assertTrue(state.observe(WATCH, dict(SEED)))
        self.assertEqual(state.summary(), [])
        # The advertisement updates RSSI but changes nothing descriptive, so
        # no second first-sight event - but the sample is collected.
        self.assertFalse(state.observe(WATCH, {"RSSI": -47}, live=True))
        summary = state.summary()
        self.assertEqual(len(summary), 1)
        self.assertEqual(summary[0]["address"], WATCH)
        self.assertEqual(summary[0]["rssi"], -47)
        self.assertEqual(summary[0]["rssi_min"], -47)
        self.assertEqual(summary[0]["rssi_max"], -47)
        self.assertEqual(summary[0]["samples"], 1)

    def test_median_over_a_window(self):
        state = ble_scan.ScanState()
        state.observe(WATCH, dict(SEED))
        for value in (-52, -47, -49, -47):
            state.observe(WATCH, {"RSSI": value}, live=True)
        summary = state.summary()[0]
        self.assertEqual(summary["rssi"], -48)
        self.assertEqual(summary["rssi_min"], -52)
        self.assertEqual(summary["rssi_max"], -47)
        self.assertEqual(summary["samples"], 4)

    def test_seed_rssi_is_the_fallback(self):
        state = ble_scan.ScanState()
        state.observe(WATCH, dict(SEED, RSSI=-60))
        summary = state.summary()[0]
        self.assertEqual(summary["rssi"], -60)
        self.assertEqual(summary["samples"], 0)
        # One live reading outranks the older seed.
        state.observe(WATCH, {"RSSI": -50}, live=True)
        self.assertEqual(state.summary()[0]["rssi"], -50)

    def test_descriptive_growth_reports_again(self):
        state = ble_scan.ScanState()
        bare = {"Address": WATCH, "Alias": "T-"}
        self.assertTrue(state.observe(WATCH, bare))
        self.assertTrue(state.observe(WATCH, {"ManufacturerData": {65535: [0x4A, 0x57]}},
                                      live=True))
        _, _, manufacturer = ble_scan.event_fields(state.props[WATCH])
        self.assertEqual(manufacturer, {"65535": "4a57"})

    def test_invalidated_rssi_does_not_erase_a_sample(self):
        state = ble_scan.ScanState()
        state.observe(WATCH, dict(SEED, RSSI=-60))
        state.observe(WATCH, {"RSSI": -50}, live=True)
        state.observe(WATCH, {}, live=True, invalidated=["RSSI"])
        summary = state.summary()[0]
        self.assertEqual(summary["rssi"], -50)
        self.assertEqual(summary["samples"], 1)

    def test_path_mapping_is_case_insensitive(self):
        state = ble_scan.ScanState()
        state.remember_path("/org/bluez/hci0/dev_64_E8_33_4B_38_39", WATCH.lower())
        self.assertEqual(state.address_for("/org/bluez/hci0/dev_64_E8_33_4B_38_39"),
                         WATCH)

    def test_reset_clears_the_window(self):
        state = ble_scan.ScanState()
        state.observe(WATCH, dict(SEED, RSSI=-47))
        state.reset()
        self.assertEqual(state.summary(), [])
        self.assertEqual(state.props, {})


if __name__ == "__main__":
    unittest.main()


class BridgeScanTests(unittest.TestCase):
    """The bridge wiring: a seeded known device, a live RSSI, one summary."""

    def setUp(self):
        try:
            from jawnos_desktop import ble
        except Exception as exc:  # pragma: no cover - no D-Bus/BlueZ here
            self.skipTest("the desktop BLE bridge cannot load here: %s" % exc)
        self.ble = ble
        self.events = []
        self.bridge = ble.Bridge(log=lambda *a: None)
        self.bridge.emit = self.events.append
        # discovery is adapter-wide and needs a real bus; the wiring under
        # test is the property merge and the summary, not StartDiscovery
        self.bridge._stop_discovery = lambda owner: None
        self.bridge._any_waiting = lambda except_link=None: False
        self.bridge.scanning = True

    def test_repeat_scan_reports_the_live_rssi(self):
        path = "/org/bluez/hci0/dev_64_E8_33_4B_38_39"
        self.bridge._on_interfaces_added(
            path, {self.ble.DEVICE_IFACE: dict(SEED)})
        for value in (-52, -47, -49, -47):
            self.bridge._on_properties_changed(
                self.ble.DEVICE_IFACE, {"RSSI": value}, [], path=path)
        self.bridge._stop_scan()

        scans = [event for event in self.events if event.get("event") == "scan"]
        self.assertTrue(scans)
        # first sight is the seed, which has no RSSI: 0 for old callers
        self.assertEqual(scans[0]["rssi"], 0)
        # the last is the window summary: the live median, not the seed
        summary = scans[-1]
        self.assertEqual(summary["mac"], WATCH)
        self.assertEqual(summary["rssi"], -48)
        self.assertEqual(summary["rssi_min"], -52)
        self.assertEqual(summary["rssi_max"], -47)
        self.assertEqual(summary["samples"], 4)
        self.assertEqual(summary["manufacturer_data"]["65535"],
                         "4a5701010134393239353932")
        self.assertEqual(self.events[-1], {"event": "scan_done"})

    def test_a_connected_device_without_rssi_stays_out_of_the_summary(self):
        path = "/org/bluez/hci0/dev_64_E8_33_4B_38_39"
        props = dict(SEED, Connected=True)
        props.pop("RSSI", None)
        self.bridge._on_interfaces_added(path, {self.ble.DEVICE_IFACE: props})
        self.bridge._stop_scan()
        scans = [event for event in self.events if event.get("event") == "scan"]
        self.assertEqual(len(scans), 1)
        self.assertEqual(scans[0]["rssi"], 0)

    def test_a_cached_seed_without_rssi_is_not_announced_as_zero(self):
        path = "/org/bluez/hci0/dev_64_E8_33_4B_38_39"
        self.bridge.scan_state.remember_path(path, WATCH)
        self.bridge._emit_scan(dict(SEED), address=WATCH, seed=True)
        self.assertEqual(self.events, [])
        self.bridge._on_properties_changed(
            self.ble.DEVICE_IFACE, {"RSSI": -47}, [], path=path)
        self.bridge._stop_scan()
        scans = [event for event in self.events if event.get("event") == "scan"]
        self.assertEqual(len(scans), 1)
        self.assertEqual(scans[0]["rssi"], -47)
        self.assertEqual(scans[0]["samples"], 1)

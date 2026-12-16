"""Unit tests for the gateway beacon's pure builder."""

import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import ble_adv  # noqa: E402


class NameTests(unittest.TestCase):
    def test_the_adapter_name_is_the_beacon_name(self):
        self.assertEqual(ble_adv.local_name("jawnos-table"), "jawnos-table")

    def test_a_long_name_is_truncated(self):
        self.assertEqual(len(ble_adv.local_name("x" * 80)), ble_adv.MAX_NAME)

    def test_an_empty_name_has_a_fallback(self):
        self.assertEqual(ble_adv.local_name("   "), "jawnos-gateway")
        self.assertEqual(ble_adv.local_name(None), "jawnos-gateway")


class AdapterNameTests(unittest.TestCase):
    def test_the_alias_wins_over_the_host_name(self):
        self.assertEqual(
            ble_adv.adapter_name({"Alias": "jawnos-table", "Name": "table"}, "x"),
            "jawnos-table")

    def test_the_name_is_the_fallback(self):
        self.assertEqual(ble_adv.adapter_name({"Name": "table"}, "x"), "table")

    def test_the_host_is_the_last_resort(self):
        self.assertEqual(ble_adv.adapter_name({}, "Laptop"), "Laptop")


class PayloadTests(unittest.TestCase):
    def test_the_beacon_carries_its_own_magic(self):
        props = ble_adv.gateway_props("jawnos-table")
        self.assertEqual(props["Type"], "peripheral")
        self.assertEqual(props["LocalName"], "jawnos-table")
        # The 31-byte advertising packet has no room for a 128-bit UUID
        # beside the name and the manufacturer data.
        self.assertNotIn("ServiceUUIDs", props)
        self.assertEqual(props["ManufacturerData"][0xFFFF], b"JG\x01")
        self.assertEqual(props["Includes"], ["local-name"])

    def test_it_is_not_the_board_payload(self):
        # The manager's adoption scan matches "JW"; a gateway must not look
        # like a board it should try to connect to.
        self.assertNotEqual(ble_adv.GATEWAY_MAGIC, b"JW")

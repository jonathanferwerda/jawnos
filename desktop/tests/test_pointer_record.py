"""The desktop pointer listener describes X RECORD at its C widths.

# tests-for: desktop/jawnos_desktop/pointer.py
"""

import ctypes
import inspect
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import pointer

LP64 = ctypes.sizeof(ctypes.c_void_p) == 8


def _record_range():
    """The module's XRecordRange mirror, found by its fields, not its name."""
    for name in dir(pointer):
        obj = getattr(pointer, name)
        if not (isinstance(obj, type) and issubclass(obj, ctypes.Structure)):
            continue
        fields = [field[0] for field in getattr(obj, "_fields_", [])]
        if "device_events" in fields and "client_started" in fields:
            return obj
    return None


class RecordRangeTest(unittest.TestCase):
    """The server reads the range byte for byte; a mismatch is BadMatch."""

    def test_the_range_mirror_is_present(self):
        self.assertIsNotNone(_record_range())

    def test_small_ranges_keep_their_c_width(self):
        self.assertEqual(ctypes.sizeof(pointer._XRange8), 2)
        self.assertEqual(ctypes.sizeof(pointer._XRange16), 4)
        self.assertEqual(ctypes.sizeof(pointer._XExtRange), 6)

    @unittest.skipUnless(LP64, "the 32-byte layout is the LP64 one")
    def test_the_whole_range_is_32_bytes(self):
        self.assertEqual(ctypes.sizeof(_record_range()), 32)

    @unittest.skipUnless(LP64, "the offsets below are the LP64 ones")
    def test_device_events_and_the_bool_members_sit_where_the_server_reads(self):
        rng = _record_range()
        self.assertEqual(rng.device_events.offset, 18)
        self.assertEqual(rng.client_started.offset, 24)
        self.assertEqual(rng.client_died.offset, 28)

    def test_device_events_is_a_two_byte_range(self):
        rng = _record_range()
        self.assertEqual(rng.device_events.size, 2)

    def test_the_two_bool_members_are_ints_not_bytes(self):
        rng = _record_range()
        self.assertEqual(rng.client_started.size, ctypes.sizeof(ctypes.c_int))
        self.assertEqual(rng.client_died.size, ctypes.sizeof(ctypes.c_int))

    def test_the_extension_blocks_are_full_ext_ranges(self):
        rng = _record_range()
        self.assertEqual(rng.ext_requests.size, ctypes.sizeof(pointer._XExtRange))
        self.assertEqual(rng.ext_replies.size, ctypes.sizeof(pointer._XExtRange))


class AllClientsSpecTest(unittest.TestCase):
    def test_all_clients_is_three(self):
        self.assertEqual(pointer.XRECORD_ALL_CLIENTS, 3)

    def test_create_context_asks_for_all_clients(self):
        src = inspect.getsource(pointer.PointerListener)
        self.assertIn("XRECORD_ALL_CLIENTS", src)


if __name__ == "__main__":
    unittest.main()

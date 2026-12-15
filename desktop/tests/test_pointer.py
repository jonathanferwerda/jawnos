"""The desktop Jawn's eyes follow an event-driven pointer source.

# tests-for: desktop/jawnos_desktop/pointer.py
"""

import ctypes
import inspect
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import pointer


class GazeForTest(unittest.TestCase):
    """gaze_for takes a root pointer and the window origin, like the poll did."""

    def test_rests_when_pointer_is_centred(self):
        self.assertEqual(pointer.gaze_for(10, 10, 0, 0, 20, 20), (0, 0))

    def test_right_and_left_use_step(self):
        self.assertEqual(pointer.gaze_for(50, 10, 0, 0, 20, 20), (6, 0))
        self.assertEqual(pointer.gaze_for(-50, 10, 0, 0, 20, 20), (-6, 0))

    def test_down_and_up_use_step(self):
        self.assertEqual(pointer.gaze_for(10, 50, 0, 0, 20, 20), (0, 6))
        self.assertEqual(pointer.gaze_for(10, -50, 0, 0, 20, 20), (0, -6))

    def test_diagonal(self):
        self.assertEqual(pointer.gaze_for(50, 50, 0, 0, 20, 20), (6, 6))

    def test_window_origin_moves_the_rest_point(self):
        # Window at (300, 400): the face centre is (310, 410).
        self.assertEqual(pointer.gaze_for(310, 410, 300, 400, 20, 20), (0, 0))
        self.assertEqual(pointer.gaze_for(350, 410, 300, 400, 20, 20), (6, 0))

    def test_slack_thresholds(self):
        # Centre for a 20x20 face at the origin is (10, 10); slack 40 and 30.
        self.assertEqual(pointer.gaze_for(49, 10, 0, 0, 20, 20), (0, 0))
        self.assertEqual(pointer.gaze_for(50, 10, 0, 0, 20, 20), (6, 0))
        self.assertEqual(pointer.gaze_for(10, 39, 0, 0, 20, 20), (0, 0))
        self.assertEqual(pointer.gaze_for(10, 40, 0, 0, 20, 20), (0, 6))

    def test_custom_step(self):
        self.assertEqual(pointer.gaze_for(50, 50, 0, 0, 20, 20, step=2),
                         (2, 2))

    def test_matches_the_widget_fallback(self):
        """The widget's own arithmetic and the listener agree cell for cell."""
        def fallback(px, py, wx, wy, face_w=20, face_h=20, step=6):
            dx = px - (wx + face_w / 2.0)
            dy = py - (wy + face_h / 2.0)
            gx = 0 if abs(dx) < 40 else (step if dx > 0 else -step)
            gy = 0 if abs(dy) < 30 else (step if dy > 0 else -step)
            return gx, gy

        import random
        rng = random.Random(7)
        for _ in range(200):
            px = rng.randint(-200, 400)
            py = rng.randint(-200, 400)
            wx = rng.randint(-50, 50)
            wy = rng.randint(-50, 50)
            self.assertEqual(pointer.gaze_for(px, py, wx, wy, 20, 20),
                             fallback(px, py, wx, wy))


class StructLayoutTest(unittest.TestCase):
    """The ctypes mirrors keep the C width the X server expects."""

    def test_range8_is_two_bytes(self):
        self.assertEqual(ctypes.sizeof(pointer._XRange8), 2)

    def test_range16_is_four_bytes(self):
        self.assertEqual(ctypes.sizeof(pointer._XRange16), 4)

    def test_ext_range_is_six_bytes(self):
        self.assertEqual(ctypes.sizeof(pointer._XExtRange), 6)

    def test_record_range_holds_the_three_sub_ranges(self):
        self.assertEqual(
            [name for name, _ in pointer._XRecordRange._fields_],
            ["core_requests", "core_replies", "ext_requests",
             "ext_replies", "delivered_events", "device_events",
             "errors", "client_started", "client_died"],
        )

    def test_client_spec_is_a_c_ulong(self):
        spec = ctypes.c_ulong * 1
        self.assertEqual(ctypes.sizeof(spec), ctypes.sizeof(ctypes.c_ulong))


class RecordBindingTest(unittest.TestCase):
    """_bind names the symbol and never aborts on one this lib lacks."""

    def test_bind_tolerates_a_symbol_this_libxtst_does_not_export(self):
        """A missing XRecordFree must not abort the whole record binding.

        Some libXtst builds export XRecordFreeContext and XRecordFreeData but
        no bare XRecordFree, so touching that name raised "undefined symbol"
        before and the listener never started.
        """
        class _Lib:
            pass

        lib = _Lib()
        self.assertIsNone(pointer._bind(lib, "XRecordFree", [], None))
        self.assertIsNone(pointer._bind(lib, "XRecordFreeData", [], None))

    def test_bind_describes_a_symbol_this_build_does_export(self):
        class _Fn:
            """Stand-in for a ctypes _FuncPtr: callable, writable argtypes."""

            argtypes = None
            restype = None

            def __call__(self, *a):
                return "called"

        class _Lib:
            pass

        lib = _Lib()
        lib.here = _Fn()
        fn = pointer._bind(lib, "here", [], None)
        self.assertIsNotNone(fn)
        self.assertEqual(fn(), "called")
        self.assertEqual(fn.argtypes, [])
        self.assertIsNone(fn.restype)

    def test_record_loop_does_not_touch_a_bare_XRecordFree(self):
        src = inspect.getsource(pointer.PointerListener._record_loop)
        self.assertNotIn("XRecordFree(", src)
        self.assertNotIn("XRecordFreeData(", src)
        self.assertNotIn("XRecordFreeContext(", src)


class InterceptCallbackTest(unittest.TestCase):
    """The XRecord callback receives (closure, data), in that order.

    libXtst declares XRecordInterceptProc as (XPointer closure,
    XRecordInterceptData *data). Swapping the two made data_ptr the NULL
    closure on every event, so the floating face's eyes never moved.
    """

    def test_intercept_fields_match_the_c_structure(self):
        self.assertEqual(
            [name for name, _ in pointer._XRecordInterceptData._fields_],
            ["id_base", "server_time", "client_seq", "category",
             "client_swapped", "data", "data_len"],
        )

    def test_the_callback_type_puts_the_closure_first(self):
        src = inspect.getsource(pointer.PointerListener._record_loop)
        self.assertIn(
            "ctypes.CFUNCTYPE(\n            None, ctypes.c_void_p, "
            "ctypes.POINTER(_XRecordInterceptData))",
            src,
        )

    def test_a_motion_event_after_the_closure_reaches_on_move(self):
        seen = []
        listener = pointer.PointerListener(lambda x, y: seen.append((x, y)))
        listener._stop.clear()
        event = bytearray(32)
        event[0] = pointer.MOTION_NOTIFY
        event[20:22] = (321).to_bytes(2, "little", signed=True)
        event[22:24] = (123).to_bytes(2, "little", signed=True)
        buf = (ctypes.c_ubyte * 32).from_buffer(event)
        data = pointer._XRecordInterceptData()
        data.category = pointer.RECORD_FROM_SERVER
        data.data = ctypes.cast(buf, ctypes.c_void_p).value
        data.data_len = 8
        listener._on_intercept(None, ctypes.pointer(data))
        self.assertEqual(seen, [(321, 123)])


class PointerListenerTest(unittest.TestCase):
    """start() fails closed when there is no DISPLAY to listen on."""

    def setUp(self):
        self._saved = os.environ.pop("DISPLAY", None)

    def tearDown(self):
        if self._saved is not None:
            os.environ["DISPLAY"] = self._saved

    def test_start_returns_false_without_a_display(self):
        listener = pointer.PointerListener(lambda x, y: None)
        self.assertFalse(listener.start())
        self.assertFalse(listener.running)

    def test_stop_is_safe_before_start(self):
        listener = pointer.PointerListener(lambda x, y: None)
        listener.stop()
        self.assertFalse(listener.running)


if __name__ == "__main__":
    unittest.main()

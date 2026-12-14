"""The desktop Jawn's eyes follow an event-driven pointer source.

# tests-for: desktop/jawnos_desktop/pointer.py
"""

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
            px, py = rng.randint(-500, 2500), rng.randint(-500, 1500)
            wx, wy = rng.randint(0, 1800), rng.randint(0, 1000)
            self.assertEqual(pointer.gaze_for(px, py, wx, wy, 20, 20),
                             fallback(px, py, wx, wy))


class PointerListenerTest(unittest.TestCase):
    def setUp(self):
        self._saved = os.environ.get("DISPLAY")

    def tearDown(self):
        if self._saved is None:
            os.environ.pop("DISPLAY", None)
        else:
            os.environ["DISPLAY"] = self._saved

    def test_start_without_display_returns_false(self):
        os.environ["DISPLAY"] = ""
        calls = []
        listener = pointer.PointerListener(lambda x, y: calls.append((x, y)))
        self.assertFalse(listener.start())
        self.assertFalse(listener.running)
        self.assertEqual(calls, [])

    def test_stop_without_start_is_noop(self):
        listener = pointer.PointerListener(lambda x, y: None)
        listener.stop()
        self.assertFalse(listener.running)
        listener.stop()
        self.assertFalse(listener.running)


class RecordBindingTest(unittest.TestCase):
    """A libXtst without a bare XRecordFree must not kill the listener."""

    class _Lib:
        def __init__(self, names):
            for name in names:
                setattr(self, name, lambda *args: 0)

    def test_missing_symbol_is_none_not_an_error(self):
        lib = self._Lib(["XRecordFreeContext"])
        self.assertIsNone(pointer._bind(lib, "XRecordFree", [], None))

    def test_present_symbol_gets_its_signature(self):
        lib = self._Lib(["XRecordFreeContext"])
        fn = pointer._bind(lib, "XRecordFreeContext", [int], int)
        self.assertIsNotNone(fn)
        self.assertEqual(fn.argtypes, [int])
        self.assertEqual(fn.restype, int)

    def test_the_record_loop_binds_no_bare_xrecordfree(self):
        import inspect
        src = inspect.getsource(pointer.PointerListener._record_loop)
        self.assertNotIn("XRecordFree.", src)
        self.assertNotIn("XRecordFree(", src)
        self.assertIn("XRecordFreeContext", src)


    def test_bind_tolerates_a_symbol_this_libxtst_does_not_export(self):
        """A missing XRecordFree must not abort the whole record binding.

        Some libXtst builds export XRecordFreeContext and XRecordFreeData but
        no bare XRecordFree. Touching that name raised "undefined symbol"
        before the record context existed, so the listener died naming a
        function it never called. _bind answers None instead of raising.
        """

        class _Lib:
            pass

        lib = _Lib()
        self.assertIsNone(pointer._bind(lib, "XRecordFree", [], None))
        self.assertIsNone(pointer._bind(lib, "XRecordFreeData", [], None))

    def test_bind_describes_a_symbol_this_build_does_export(self):
        class _Lib:
            def here(self, *a):
                return "called"

        lib = _Lib()
        fn = pointer._bind(lib, "here", [], None)
        self.assertIsNotNone(fn)
        self.assertEqual(fn(), "called")


if __name__ == "__main__":
    unittest.main()

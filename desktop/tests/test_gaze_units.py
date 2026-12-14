"""The pointer listener and the floating face agree on gaze units, and the
pushed character payload is the only authority for which face is up.

The face is pre-rendered into one pixbuf per cell of GAZE_OFFSETS (multiples
of GAZE=2.5). gaze_for defaults to step=6, which is not a key of that table,
so the widget must ask for step=GAZE or every lookup misses and the eyes sit
still while the listener fires perfectly. These tests write that contract
down, plus the guard that stopped two writers swapping the face back and
forth with no app change.

# tests-for: desktop/jawnos_desktop/pointer.py desktop/jawnos_desktop/widget.py
"""
import os
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)

from jawnos_desktop import pointer  # noqa: E402

WIDGET = os.path.join(ROOT, "jawnos_desktop", "widget.py")
GAZE = 2.5


def widget_source():
    with open(WIDGET, "r", encoding="utf-8") as fh:
        return fh.read()


class GazeUnitsTest(unittest.TestCase):
    def test_the_face_renders_one_cell_per_gaze_offset(self):
        src = widget_source()
        self.assertIn("GAZE = 2.5", src)
        self.assertIn("GAZE_OFFSETS", src)
        self.assertIn("self.pix_gaze.get((self.gaze_x, self.gaze_y)", src)

    def test_the_widget_asks_the_listener_for_its_own_units(self):
        src = widget_source()
        self.assertIn("step=GAZE", src)

    def test_step_units_land_on_the_cells_the_face_renders(self):
        for px, py, wx, wy in ((900, 400, 100, 100), (100, 100, 700, 500),
                               (400, 100, 100, 500), (100, 400, 700, 100)):
            cell = pointer.gaze_for(px, py, wx, wy, 160, 160, step=GAZE)
            for value in cell:
                self.assertIn(round(value, 3), (0.0, -GAZE, GAZE), (cell,))

    def test_a_live_cell_is_a_key_of_the_rendered_table(self):
        # The regression: a cell the listener hands the widget must be one the
        # face pre-rendered, or _apply_face quietly draws the resting face.
        offsets = set()
        for dx in (0.0, -GAZE, GAZE):
            for dy in (0.0, -GAZE, GAZE):
                offsets.add((dx, dy))
        cell = pointer.gaze_for(900, 400, 100, 100, 160, 160, step=GAZE)
        self.assertIn((float(cell[0]), float(cell[1])), offsets, cell)

    def test_the_pushed_character_is_the_only_authority(self):
        src = widget_source()
        self.assertIn('character = str(layout.get("character") or "")', src)
        # The widget must not fetch the front app's character behind the
        # page's back: two writers swapped the face back and forth.
        self.assertNotRegex(src, r"wellness\?app_host")

    def test_a_failed_fetch_releases_the_character_guard(self):
        src = widget_source()
        self.assertGreaterEqual(src.count('self.face_requested = ""'), 3)


if __name__ == "__main__":
    unittest.main()

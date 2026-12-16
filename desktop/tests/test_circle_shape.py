"""Unit tests for the circled-area shape classification in the GTK widget.

The classifier is pure (trail in, shape name out), mirrored from the WebUI
companion's thejawnCompanionShapeClassify. Importing the widget needs GTK;
these tests run where the other widget tests run.
"""

import ast
import math
import os
import unittest

# The widget module needs GTK/Rsvg at import; the circle tracker is pure, so
# lift just its functions and constants out of the real source and exec them.
_SRC = os.path.join(os.path.dirname(__file__), os.pardir,
                    "jawnos_desktop", "widget.py")
with open(_SRC, encoding="utf-8") as fh:
    _tree = ast.parse(fh.read())
_ns = {"math": math}
_keep = {"CIRCLE_START_DEG", "CIRCLE_COMPLETE_DEG", "CIRCLE_CLOSE_DEG",
         "CIRCLE_CANCEL_DEG", "CIRCLE_MIN_STEP", "CIRCLE_MIN_SPAN",
         "circle_new", "circle_box", "circle_classify", "circle_add"}
for _node in _tree.body:
    if isinstance(_node, ast.FunctionDef) and _node.name in _keep:
        exec(compile(ast.Module(body=[_node], type_ignores=[]), _SRC, "exec"), _ns)
    elif isinstance(_node, ast.Assign) and _node.targets \
            and isinstance(_node.targets[0], ast.Name) \
            and _node.targets[0].id in _keep:
        exec(compile(ast.Module(body=[_node], type_ignores=[]), _SRC, "exec"), _ns)
circle_add = _ns["circle_add"]
circle_classify = _ns["circle_classify"]
circle_new = _ns["circle_new"]


def circle_pts(cx, cy, rx, ry, n=140):
    return [(cx + rx * math.cos(2 * math.pi * i / (n - 1)),
             cy + ry * math.sin(2 * math.pi * i / (n - 1))) for i in range(n)]


def rect_pts(x0, y0, x1, y1, n=160):
    per = 2 * ((x1 - x0) + (y1 - y0))
    pts = []
    for i in range(n):
        d = per * i / (n - 1)
        if d < (x1 - x0):
            pts.append((x0 + d, y0))
        elif d < (x1 - x0) + (y1 - y0):
            pts.append((x1, y0 + (d - (x1 - x0))))
        elif d < 2 * (x1 - x0) + (y1 - y0):
            pts.append((x1 - (d - (x1 - x0) - (y1 - y0)), y1))
        else:
            pts.append((x0, y1 - (d - 2 * (x1 - x0) - (y1 - y0))))
    return pts


def feed(pts):
    state = circle_new()
    for x, y in pts:
        circle_add(state, x, y)
    return state


class CircleShapeTests(unittest.TestCase):
    def test_circle_classifies_as_circle(self):
        self.assertEqual(circle_classify(circle_pts(400, 300, 150, 150)), "circle")

    def test_wide_oval_classifies_as_ellipse(self):
        self.assertEqual(circle_classify(circle_pts(400, 300, 200, 120)), "ellipse")

    def test_wide_perimeter_classifies_as_rectangle(self):
        self.assertEqual(circle_classify(rect_pts(200, 150, 600, 450)), "rectangle")

    def test_square_perimeter_classifies_as_square(self):
        self.assertEqual(circle_classify(rect_pts(250, 150, 550, 450)), "square")

    def test_wobbly_rectangle_still_classifies_as_rectangle(self):
        def wobble(pts, phase):
            out = []
            for i, (x, y) in enumerate(pts):
                s = 1 + 0.06 * math.sin(i * 1.3 + phase)
                out.append((400 + (x - 400) * s, 300 + (y - 300) * s))
            return out
        self.assertEqual(circle_classify(wobble(rect_pts(200, 150, 600, 450), 0)),
                         "rectangle")
        self.assertEqual(circle_classify(wobble(rect_pts(250, 150, 550, 450), 2)),
                         "square")

    def test_rounded_rectangle_classifies_as_rectangle(self):
        pts = []
        for i in range(160):
            a = 2 * math.pi * i / 159
            c, s = math.cos(a), math.sin(a)
            pts.append((400 + 200 * (1 if c >= 0 else -1) * abs(c) ** 0.4,
                        300 + 150 * (1 if s >= 0 else -1) * abs(s) ** 0.4))
        self.assertEqual(circle_classify(pts), "rectangle")

    def test_open_trail_does_not_classify(self):
        self.assertIsNone(circle_classify([(100, 300), (200, 300)]))

    def test_rectangle_drag_completes_as_rectangle(self):
        state = feed(rect_pts(200, 150, 600, 450))
        self.assertTrue(state["complete"])
        self.assertEqual(state["shape"], "rectangle")

    def test_square_drag_completes_as_square(self):
        state = feed(rect_pts(250, 150, 550, 450))
        self.assertTrue(state["complete"])
        self.assertEqual(state["shape"], "square")

    def test_circle_drag_completes_as_circle(self):
        state = feed(circle_pts(400, 300, 150, 150))
        self.assertTrue(state["complete"])
        self.assertEqual(state["shape"], "circle")


if __name__ == "__main__":
    unittest.main()

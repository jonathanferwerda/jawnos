"""Unit tests for the native cairo Health body renderer.

The tests run headless: health_cairo/face_cairo need only pycairo and
xml.etree, no GTK, librsvg or display.
"""

import os
import sys
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "desktop"))

import cairo  # noqa: E402

from jawnos_desktop import face_cairo, health_cairo  # noqa: E402


def pixels(surface):
    surface.flush()
    data = bytes(surface.get_data())
    stride = surface.get_stride()
    w, h = surface.get_width(), surface.get_height()
    out = bytearray()
    for y in range(h):
        out.extend(data[y * stride:y * stride + w * 4])
    return w, h, bytes(out)


def nonblank(surface):
    w, h, data = pixels(surface)
    return sum(1 for i in range(3, len(data), 4) if data[i] > 0)


class HealthCairoTest(unittest.TestCase):
    PROFILE = {
        "sex": "neutral", "age": 40, "height_cm": 175, "weight_kg": 75,
    }

    def test_render_surface_whole_body(self):
        surface = health_cairo.render_surface(self.PROFILE, None, 220, 460)
        self.assertEqual(surface.get_format(), cairo.FORMAT_ARGB32)
        self.assertEqual((surface.get_width(), surface.get_height()), (220, 460))
        self.assertGreater(nonblank(surface), 8000)

    def test_view_front_and_back_differ(self):
        front = health_cairo.render_surface(self.PROFILE, {"view": "front"}, 220, 460)
        back = health_cairo.render_surface(self.PROFILE, {"view": "back"}, 220, 460)
        self.assertNotEqual(pixels(front)[2], pixels(back)[2])
        svg_back = health_cairo.figure_svg(self.PROFILE, "back")
        self.assertIn('data-part="torso"', svg_back)

    def test_profile_shapes_the_body(self):
        tall = health_cairo.render_surface(
            {"sex": "male", "age": 70, "height_cm": 205, "weight_kg": 70}, None, 220, 460)
        short = health_cairo.render_surface(
            {"sex": "female", "age": 20, "height_cm": 150, "weight_kg": 90}, None, 220, 460)
        self.assertNotEqual(pixels(tall)[2], pixels(short)[2])
        svg = health_cairo.figure_svg({"sex": "female", "age": 70})
        self.assertIn('fill="#b9b9b4"', svg)

    def test_clothing_draws(self):
        bare = health_cairo.render_surface(self.PROFILE, {"clothing": []}, 220, 460)
        dressed = health_cairo.render_surface(
            self.PROFILE, {"clothing": ["sweater", "trousers", "shoes", "glasses", "hat"]}, 220, 460)
        self.assertNotEqual(pixels(bare)[2], pixels(dressed)[2])
        svg = health_cairo.figure_svg(self.PROFILE, "front", ["sweater", "trousers"])
        self.assertIn('class="health_wear"', svg)

    def test_reproductive_anatomy_by_sex(self):
        female = health_cairo.figure_svg({**self.PROFILE, "sex": "female"})
        male = health_cairo.figure_svg({**self.PROFILE, "sex": "male"})
        neutral = health_cairo.figure_svg(self.PROFILE)
        self.assertIn('data-part="body_vulva"', female)
        self.assertIn('data-part="body_breast_left"', female)
        self.assertNotIn('data-part="body_penis"', female)
        self.assertIn('data-part="body_penis"', male)
        self.assertIn('data-part="body_scrotum"', male)
        self.assertNotIn('data-part="body_vulva"', male)
        self.assertIn('data-part="body_genitals"', neutral)
        self.assertNotIn('data-part="body_vulva"', neutral)
        back = health_cairo.figure_svg({**self.PROFILE, "sex": "female"}, "back")
        self.assertNotIn('health_anatomy', back)

    def test_clothing_layers_and_undergarments(self):
        styles = health_cairo.style_map()
        for name in ('health_anatomy', 'health_anatomy_line', 'health_wear_alt',
                     'health_wear_chino', 'health_wear_denim', 'health_wear_trim',
                     'health_wear_detail', 'health_glasses_lens'):
            self.assertIn(name, styles)
        svg = health_cairo.figure_svg(
            {**self.PROFILE, "sex": "female"}, clothing=["underwear", "bra"])
        self.assertIn('health_wear_alt', svg)
        self.assertIn('health_wear_trim', svg)
        self.assertGreater(svg.index('health_wear_alt'), svg.index('body_vulva'))
        jeans = health_cairo.figure_svg(self.PROFILE, clothing=["jeans"])
        self.assertIn('health_wear_denim', jeans)
        self.assertIn('health_wear_button', jeans)
        sweater = health_cairo.figure_svg(self.PROFILE, clothing=["sweater", "glasses"])
        self.assertIn('health_wear_trim', sweater)
        self.assertIn('health_glasses_lens', sweater)
        trousers = health_cairo.figure_svg(self.PROFILE, clothing=["trousers"])
        self.assertNotIn('health_glasses_lens', trousers)
        self.assertNotIn('health_wear_denim', trousers)

    def test_glow_and_marker_extras(self):
        bare = health_cairo.render_surface(self.PROFILE, None, 220, 460)
        state = {
            "glow": [{"zone": "head", "kind": "pain", "severity": 0.8}],
            "markers": [{"zone": "chest", "count": 2}],
        }
        marked = health_cairo.render_surface(self.PROFILE, state, 220, 460)
        self.assertNotEqual(pixels(bare)[2], pixels(marked)[2])
        svg = health_cairo.figure_svg(
            self.PROFILE, glow=state["glow"], markers=state["markers"])
        self.assertIn('class="health_glow"', svg)
        self.assertIn('filter="url(#health_blur)"', svg)
        self.assertIn('class="health_marker_count"', svg)
        self.assertIn('>2</text>', svg)

    def test_custom_closeup_svg_uses_health_style_map(self):
        svg = (
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">'
            '<circle class="health_figure" cx="50" cy="50" r="30"></circle>'
            '<text class="health_marker_count" x="50" y="54">3</text>'
            '</svg>'
        )
        surface = health_cairo.render_surface(None, {"svg": svg}, 100, 100)
        w, h, data = pixels(surface)
        self.assertGreater(nonblank(surface), 1000)
        # The figure paints skin #ffe3c2 and the marker text its blue ink.
        skin = blue = 0
        for i in range(0, len(data), 4):
            b, g, r, a = data[i:i + 4]
            if a > 0 and r > 230 and g > 200 and b > 170:
                skin += 1
            if a > 0 and 20 <= r <= 60 and 80 <= g <= 120 and 120 <= b <= 170:
                blue += 1
        self.assertGreater(skin, 1000)
        self.assertGreater(blue, 0)

    def test_cartoon_style_and_gaze(self):
        styles = health_cairo.style_map()
        for name in ('health_eye_white', 'health_eye_iris', 'health_eye_pupil',
                     'health_brow', 'health_mouth', 'health_shadow',
                     'health_hair_glint'):
            self.assertIn(name, styles)
        self.assertIn('fill:#6f93a8', styles['health_eye_iris'])
        front = health_cairo.figure_svg(self.PROFILE, "front")
        self.assertIn('class="health_eye_white"', front)
        self.assertIn('data-gaze="left"', front)
        self.assertIn('data-gaze="right"', front)
        back = health_cairo.figure_svg(self.PROFILE, "back")
        self.assertNotIn('health_eye_white', back)
        right = health_cairo.figure_svg(self.PROFILE, "front", gaze={"x": 1, "y": 0})
        left = health_cairo.figure_svg(self.PROFILE, "front", gaze={"x": -1, "y": 0})
        self.assertIn('cx="102.7"', right)
        self.assertIn('cx="99.3"', left)
        centre = health_cairo.figure_svg(self.PROFILE, "front")
        self.assertIn('cx="101"', centre)

    def test_head_ratio_never_outgrows_narrow_shoulders(self):
        g = health_cairo.health_geom({
            "height_cm": 150, "weight_kg": 45, "sex": "female", "age": 20,
        })
        self.assertGreaterEqual(g["shoulderHalf"], g["headRx"] * 1.05 - 0.001)
        self.assertGreater(g["headRx"], 20.0)
        self.assertLess(g["headRx"], 24.0)
        normal = health_cairo.health_geom(self.PROFILE)
        self.assertAlmostEqual(normal["headRy"], 21.0)
        self.assertAlmostEqual(normal["chinY"], 70.0)

    def test_gaze_changes_rendered_pixels(self):
        right = health_cairo.render_surface(
            self.PROFILE, {"gaze": {"x": 1, "y": 0}}, 220, 460)
        left = health_cairo.render_surface(
            self.PROFILE, {"gaze": {"x": -1, "y": 0}}, 220, 460)
        self.assertNotEqual(pixels(right)[2], pixels(left)[2])

    def test_style_map_exposed(self):
        styles = health_cairo.style_map()
        self.assertIn('health_figure', styles)
        self.assertIn('stroke:#2a3a33', styles['health_figure'].replace(' ', ''))

    def test_face_cairo_style_map_and_text(self):
        svg = (
            '<svg viewBox="0 0 100 100">'
            '<rect class="box" x="10" y="10" width="80" height="80"></rect>'
            '<text class="label" x="50" y="54">X</text></svg>'
        )
        surface = face_cairo.render_surface(svg, {
            "style_map": {
                "box": "fill:#ff0000;stroke:none",
                "label": "fill:#ffffff;font-size:20px;text-anchor:middle;font-weight:bold",
            }
        }, 100, 100)
        self.assertGreater(nonblank(surface), 5000)

    def test_bad_surface_size_raises(self):
        with self.assertRaises(ValueError):
            health_cairo.render_surface(self.PROFILE, None, 0, 100)


if __name__ == "__main__":
    unittest.main()

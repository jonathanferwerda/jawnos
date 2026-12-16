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

    def test_default_clothes(self):
        # render_surface with nothing worn dresses the figure in everyday
        # clothes, unlike the bare figure_svg level which stays bare.
        dressed = health_cairo.render_surface(self.PROFILE, {"clothing": []}, 220, 460)
        bare = health_cairo.render_surface(self.PROFILE, {"clothing": ["sweater", "trousers", "shoes", "glasses", "hat"]}, 220, 460)
        self.assertNotEqual(pixels(dressed)[2], pixels(bare)[2])
        svg = health_cairo.figure_svg(self.PROFILE, clothing=[])
        self.assertNotIn("health_wear", svg)

    def test_stocky_figure_and_covered_crotch(self):
        prof = {"sex": "male", "age": 45, "height_cm": 175, "weight_kg": 78.5,
                "shoulders_cm": 46, "hips_cm": 102, "pant_length_cm": 81}
        g = health_cairo.health_geom(prof)
        self.assertGreaterEqual(g["headRy"], 25)
        self.assertGreaterEqual(g["waistHalf"], g["chestHalf"] * 0.66)
        # The trouser crotch paints over the anatomy: the centre below the
        # pelvis cover is chino, the same fill as the trouser leg.
        surf = health_cairo.render_surface(prof, {"clothing": ["shirt", "trousers"]}, 220, 460)
        w, h, data = pixels(surf)
        def px(x, y):
            i = (int(round(y)) * w + int(round(x))) * 4
            return data[i:i + 4]
        self.assertEqual(px(g["cx"], g["hipY"] + 10),
                         px(g["cx"] - g["hipDx"], g["hipY"] + 40))
        # The short sleeve sits on the upper-arm line: a point part-way
        # from shoulder to elbow is shirt fabric, not bare arm skin.
        sx = (g["cx"] - g["shoulderHalf"] + 1.5)
        ex = g["cx"] - g["elbowDx"]
        mx = sx + (ex - sx) * 0.2
        my = (g["shoulderY"] + 8) + (g["elbowY"] - g["shoulderY"] - 8) * 0.2
        below = (g["cx"] - g["elbowDx"] + (g["cx"] - g["wristDx"] - (g["cx"] - g["elbowDx"])) * 0.5)
        self.assertEqual(px(mx, my), px(g["cx"] + 10, g["shoulderY"] + 40))
        self.assertNotEqual(px(mx, my), px(below, (g["elbowY"] + g["wristY"]) / 2))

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

    def test_body_layers(self):
        prof = {**self.PROFILE, "sex": "male"}
        clothes = health_cairo.figure_svg(prof, clothing=["shirt", "trousers"], layer="clothes")
        self.assertIn('health_wear', clothes)
        skin = health_cairo.figure_svg(prof, clothing=["shirt", "trousers"], layer="skin")
        self.assertNotIn('health_wear', skin)
        self.assertIn('data-part="body_penis"', skin)
        nervous = health_cairo.figure_svg(prof, clothing=["shirt"], layer="nervous")
        self.assertIn('data-part="spinal_cord"', nervous)
        self.assertIn('data-part="brain"', nervous)
        self.assertNotIn('health_wear"', nervous)
        self.assertEqual(health_cairo.health_figure_layer("skeleton"), "skeletal")
        self.assertEqual(health_cairo.health_figure_layer(None), "clothes")
        styles = health_cairo.style_map()
        for name in ("health_nerve_brain", "health_nerve_line", "health_nerve_dot"):
            self.assertIn(name, styles)

    def test_skeleton_layer_front_and_back(self):
        styles = health_cairo.style_map()
        for name in ('health_bone', 'health_bone_soft', 'health_bone_line',
                     'health_bone_outline', 'health_bone_shaft', 'health_bone_rib',
                     'health_skin_epidermis', 'health_skin_dermis',
                     'health_skin_subcutis', 'health_skin_follicle',
                     'health_skin_gland', 'health_skin_nerve', 'health_skin_nail'):
            self.assertIn(name, styles)
        self.assertIn('fill:#f4ead2', styles['health_bone'])
        front = health_cairo.figure_svg(
            self.PROFILE, "front", ["sweater"], gaze={"x": 1, "y": 0}, layer="skeleton")
        back = health_cairo.figure_svg(
            self.PROFILE, "back", ["sweater"], layer="skeleton")
        self.assertIn('class="health_bone"', front)
        self.assertIn('data-part="skull"', front)
        self.assertIn('data-part="spine"', front)
        self.assertIn('data-part="pelvis"', front)
        self.assertIn('data-part="sternum"', front)
        self.assertIn('data-part="hand"', front)
        self.assertIn('data-part="foot"', front)
        self.assertIn('health_eye_white', front)
        self.assertIn('data-gaze="left"', front)
        self.assertIn('data-gaze="right"', front)
        self.assertNotIn('health_wear', front)
        self.assertNotIn('health_figure', front)
        self.assertNotIn('health_hair', front)
        self.assertIn('data-part="shoulder_blade_left"', back)
        self.assertNotIn('health_eye_white', back)
        self.assertNotIn('health_wear', back)
        self.assertNotEqual(front, back)
        alias = health_cairo.figure_svg(
            self.PROFILE, "front", ["sweater"], gaze={"x": 1, "y": 0}, layer="bones")
        self.assertEqual(front, alias)
        skin = health_cairo.figure_svg(self.PROFILE, "front")
        self.assertIn('class="health_figure"', skin)
        self.assertNotIn('class="health_bone"', skin)

    def test_skeleton_layer_class_counts_match_browser(self):
        def counts(svg):
            out = {}
            import re
            for cls in re.findall(r'class="([^"]+)"', svg):
                for token in cls.split():
                    out[token] = out.get(token, 0) + 1
            return out
        front = counts(health_cairo.figure_svg(self.PROFILE, "front", layer="skeleton"))
        back = counts(health_cairo.figure_svg(self.PROFILE, "back", layer="skeleton"))
        self.assertEqual(front, {
            'health_art': 1, 'health_shadow': 1, 'health_bone': 38,
            'health_bone_soft': 5, 'health_eye_white': 2, 'health_eye_iris': 2,
            'health_eye_pupil': 2, 'health_eye_glint': 4,
            'health_eye_glint_small': 2, 'health_brow': 2, 'health_feature': 1,
            'health_bone_line': 6, 'health_bone_outline': 16,
            'health_bone_rib': 8, 'health_bone_shaft': 14,
        })
        self.assertEqual(back, {
            'health_art': 1, 'health_shadow': 1, 'health_bone': 39,
            'health_bone_soft': 3, 'health_bone_line': 4,
            'health_bone_outline': 16, 'health_bone_rib': 8,
            'health_bone_shaft': 14,
        })

    def test_skeleton_layer_renders_and_keeps_gaze(self):
        skin = health_cairo.render_surface(self.PROFILE, {"layer": "skin"}, 220, 460)
        skeleton = health_cairo.render_surface(
            self.PROFILE, {"layer": "skeleton"}, 220, 460)
        self.assertGreater(nonblank(skeleton), 3000)
        self.assertNotEqual(pixels(skin)[2], pixels(skeleton)[2])
        back = health_cairo.render_surface(
            self.PROFILE, {"healthLayer": "skeleton", "view": "back"}, 220, 460)
        self.assertNotEqual(pixels(skeleton)[2], pixels(back)[2])
        right = health_cairo.render_surface(
            self.PROFILE, {"layer": "skeleton", "gaze": {"x": 1, "y": 0}}, 220, 460)
        left = health_cairo.render_surface(
            self.PROFILE, {"layer": "skeleton", "gaze": {"x": -1, "y": 0}}, 220, 460)
        self.assertNotEqual(pixels(right)[2], pixels(left)[2])

    def test_head_ratio_never_outgrows_narrow_shoulders(self):
        g = health_cairo.health_geom({
            "height_cm": 150, "weight_kg": 45, "sex": "female", "age": 20,
        })
        self.assertGreaterEqual(g["shoulderHalf"], g["headRx"] * 1.05 - 0.001)
        self.assertGreater(g["headRx"], 20.0)
        self.assertLess(g["headRx"], g["shoulderHalf"])
        normal = health_cairo.health_geom(self.PROFILE)
        self.assertAlmostEqual(normal["headRy"], 25.5)
        self.assertAlmostEqual(normal["chinY"], 74.5)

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

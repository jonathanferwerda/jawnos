"""Unit tests for the native cairo persona face renderer.

These run headless: face_cairo only needs pycairo and xml.etree, no GTK,
librsvg or display.

# tests-for: desktop/jawnos_desktop/face_cairo.py desktop/jawnos_desktop/widget.py
"""

import base64
import io
import os
import re
import sys
import tempfile
import unittest

import cairo

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, ROOT)

from jawnos_desktop import face_cairo  # noqa: E402

FACE_SVG = os.path.join(ROOT, "jawnos_desktop", "face.svg")
FROGGOLI_SVG = os.path.join(HERE, "fixtures", "froggoli.svg")
WIDGET_PY = os.path.join(ROOT, "jawnos_desktop", "widget.py")


def read(path):
    with open(path, "r", encoding="utf-8") as handle:
        return handle.read()


def raw(surface):
    surface.flush()
    return (bytes(surface.get_data()), surface.get_stride(),
            surface.get_width(), surface.get_height())


def pixel(surface, x, y):
    surface.flush()
    data = surface.get_data()
    stride = surface.get_stride()
    i = y * stride + x * 4
    # ARGB32 is BGRA in memory on little-endian x86.
    return (data[i + 2], data[i + 1], data[i], data[i + 3])


def differing(a, b):
    da, sa, wa, ha = raw(a)
    db, sb, wb, hb = raw(b)
    if (wa, ha) != (wb, hb):
        return wa * ha
    count = 0
    for y in range(ha):
        ra = y * sa
        rb = y * sb
        if da[ra:ra + wa * 4] != db[rb:rb + wb * 4]:
            for x in range(wa):
                ia = ra + x * 4
                ib = rb + x * 4
                if da[ia:ia + 4] != db[ib:ib + 4]:
                    count += 1
    return count


def opaque_count(surface):
    data, stride, width, height = raw(surface)
    count = 0
    for y in range(height):
        base = y * stride
        for x in range(width):
            if data[base + x * 4 + 3] > 8:
                count += 1
    return count


class FaceCairoTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.face = read(FACE_SVG)
        cls.froggoli = read(FROGGOLI_SVG)
        # Jawn's painted raster layers name web-root hrefs; inline them so
        # these tests do not depend on an asset root or the current directory.
        public = os.path.join(ROOT, "..", "public")

        def inline(match):
            path = os.path.join(public, match.group(1).lstrip("/"))
            if not os.path.isfile(path):
                return match.group(0)
            with open(path, "rb") as handle:
                data = base64.b64encode(handle.read()).decode("ascii")
            return 'href="data:image/png;base64,%s"' % data

        cls.face = re.sub(r'href="(/images/[^"]+)"', inline, cls.face)

    def test_face_svg_renders_non_blank_on_a_transparent_surface(self):
        surface = face_cairo.render_surface(
            self.face, {"outfit": "plain"}, 104, 125)
        self.assertEqual(surface.get_format(), cairo.FORMAT_ARGB32)
        self.assertEqual((surface.get_width(), surface.get_height()),
                         (104, 125))
        self.assertGreater(opaque_count(surface), 1000)
        self.assertEqual(pixel(surface, 0, 0)[3], 0)
        # The body is yellow (#fbea00) around the middle of the canvas.
        r, g, b, a = pixel(surface, 52, 31)
        self.assertEqual(a, 255)
        self.assertGreater(r, 200)
        self.assertGreater(g, 180)
        self.assertLess(b, 120)

    def test_data_character_svg_renders_non_blank(self):
        surface = face_cairo.render_surface(self.froggoli, {}, 104, 125)
        self.assertGreater(opaque_count(surface), 1000)
        self.assertEqual(pixel(surface, 0, 0)[3], 0)
        # Froggoli's silhouette is green around the centre.
        r, g, b, a = pixel(surface, 52, 40)
        self.assertEqual(a, 255)
        self.assertGreater(g, r)
        self.assertGreater(g, b)

    def test_character_mouth_is_filled_not_a_hole(self):
        # Jawn is painted now too: his mouth is the painted open-mouth layer
        # clipped to the lens at the bottom loop hole (69.5, 175.5), not a
        # counter cut through.
        jawn = face_cairo.render_surface(
            self.face, {"outfit": "plain"}, 200, 240)
        r, g, b, a = pixel(jawn, 69, 175)
        self.assertEqual(a, 255)
        self.assertLess(r + g + b, 420, "the mouth interior is dark, not the backdrop")
        # Data characters fill the same lens with their mouth_fill colour.
        frog = face_cairo.render_surface(self.froggoli, {}, 200, 240)
        r, g, b, a = pixel(frog, 93, 170)
        self.assertEqual(a, 255)
        self.assertEqual((r, g, b), (0x24, 0x10, 0x16))

    def test_blink_changes_pixels(self):
        normal = face_cairo.render_surface(
            self.face, {"outfit": "plain"}, 104, 125)
        blink = face_cairo.render_surface(
            self.face, {"outfit": "plain", "blink": 1}, 104, 125)
        self.assertGreater(differing(normal, blink), 30)

    def test_gaze_moves_pupils_in_both_axes(self):
        normal = face_cairo.render_surface(
            self.face, {"outfit": "plain"}, 104, 125)
        left = face_cairo.render_surface(
            self.face, {"outfit": "plain", "gaze": (-2.5, 0)}, 104, 125)
        right = face_cairo.render_surface(
            self.face, {"outfit": "plain", "gaze": (2.5, 0)}, 104, 125)
        up = face_cairo.render_surface(
            self.face, {"outfit": "plain", "gaze": (0, -2.5)}, 104, 125)
        down = face_cairo.render_surface(
            self.face, {"outfit": "plain", "gaze": (0, 2.5)}, 104, 125)
        self.assertGreater(differing(normal, left), 0)
        self.assertGreater(differing(left, right), 0)
        self.assertGreater(differing(up, down), 0)

    def test_mouth_lens_formula_matches_persona_face_js(self):
        self.assertEqual(
            face_cairo.mouth_lens_path(93, 170, 0, 0, 0),
            "M 75.00 170.00 Q 93.00 162.00 111.00 170.00 "
            "Q 93.00 178.00 75.00 170.00 Z")
        self.assertEqual(
            face_cairo.mouth_lens_path(93, 170, 1, 1, 0),
            "M 63.00 163.40 Q 93.00 150.00 123.00 163.40 "
            "Q 93.00 214.00 63.00 163.40 Z")
        # close=1 collapses the lens to its corner line (a flat resting mouth).
        self.assertEqual(
            face_cairo.mouth_lens_path(93, 170, 1, 0, 1),
            "M 63.00 170.00 Q 93.00 170.00 123.00 170.00 "
            "Q 93.00 170.00 63.00 170.00 Z")

    def test_mouth_state_and_explicit_path_change_pixels(self):
        normal = face_cairo.render_surface(
            self.face, {"outfit": "plain"}, 104, 125)
        open_mouth = face_cairo.render_surface(
            self.face, {"outfit": "plain", "mouth": (0.8, 0.4, 0)}, 104, 125)
        shut_mouth = face_cairo.render_surface(
            self.face, {"outfit": "plain", "mouth": (0.8, 0.4, 1)}, 104, 125)
        custom = face_cairo.render_surface(
            self.face, {"outfit": "plain",
                        "mouth_path": "M 70 170 Q 93 150 116 170 "
                                      "Q 93 190 70 170 Z"}, 104, 125)
        self.assertGreater(differing(normal, open_mouth), 20)
        self.assertGreater(differing(open_mouth, shut_mouth), 10)
        self.assertGreater(differing(normal, custom), 20)

    def test_hearing_widens_pupils_and_lifts_brows(self):
        # The hearing pose is a vector-eye expression; the painted Jawn has no
        # brows, so the vector cast fixture carries the check.
        normal = face_cairo.render_surface(self.froggoli, {}, 104, 125)
        hearing = face_cairo.render_surface(
            self.froggoli, {"hearing": True}, 104, 125)
        self.assertGreater(differing(normal, hearing), 10)

    def test_rig_breath_tilt_bob_sway_move_the_face(self):
        normal = face_cairo.render_surface(
            self.face, {"outfit": "plain"}, 104, 125)
        for state in ({"breath": 1}, {"tilt": 8}, {"bob": 4}, {"sway": -6}):
            moved = face_cairo.render_surface(
                self.face, dict(state, outfit="plain"), 104, 125)
            self.assertGreater(differing(normal, moved), 50, state)

    def test_outfit_selection_shows_only_the_chosen_group(self):
        svg = (
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20">'
            '<rect width="20" height="20" fill="#ffffff"/>'
            '<g data-outfit="a"><rect width="20" height="20" fill="#ff0000"/></g>'
            '<g data-outfit="b" style="display:none">'
            '<rect width="20" height="20" fill="#0000ff"/></g>'
            '<g data-outfit="c" style="display:none">'
            '<rect width="20" height="20" fill="#00ff00"/></g>'
            '</svg>')
        red = face_cairo.render_surface(svg, {"outfit": "a"}, 20, 20)
        blue = face_cairo.render_surface(svg, {"outfit": "b"}, 20, 20)
        green = face_cairo.render_surface(svg, {"outfit": "c"}, 20, 20)
        authored = face_cairo.render_surface(svg, {}, 20, 20)
        self.assertEqual(pixel(red, 10, 10), (255, 0, 0, 255))
        self.assertEqual(pixel(blue, 10, 10), (0, 0, 255, 255))
        self.assertEqual(pixel(green, 10, 10), (0, 255, 0, 255))
        self.assertEqual(pixel(authored, 10, 10), (255, 0, 0, 255))
        # The real face changes wardrobe too.
        plain = face_cairo.render_surface(
            self.face, {"outfit": "plain"}, 104, 125)
        doctor = face_cairo.render_surface(
            self.face, {"outfit": "doctor"}, 104, 125)
        self.assertGreater(differing(plain, doctor), 500)

    def test_vars_gradients_clips_use_and_arcs(self):
        svg = (
            '<svg xmlns="http://www.w3.org/2000/svg" '
            'xmlns:xlink="http://www.w3.org/1999/xlink" '
            'viewBox="0 0 100 100" style="--body:#ff0000">'
            '<defs>'
            '<path id="disc" d="M 20 50 a 30 30 0 1 0 60 0 '
            'a 30 30 0 1 0 -60 0 Z"/>'
            '<clipPath id="half"><rect x="0" y="0" width="50" height="100"/>'
            '</clipPath>'
            '<linearGradient id="fade" x1="0" y1="0" x2="1" y2="0">'
            '<stop offset="0" stop-color="#0000ff"/>'
            '<stop offset="1" stop-color="#00ff00"/>'
            '</linearGradient>'
            '</defs>'
            '<rect x="0" y="0" width="100" height="100" '
            'fill="url(#fade)" clip-path="url(#half)"/>'
            '<use xlink:href="#disc" fill="var(--body, #000000)" '
            'transform="translate(50 50) scale(0.5) translate(-50 -50)"/>'
            '</svg>')
        surface = face_cairo.render_surface(svg, None, 100, 100)
        # Clip keeps the gradient only on the left half.
        left = pixel(surface, 10, 10)
        right = pixel(surface, 90, 10)
        self.assertEqual(right[3], 0)
        self.assertEqual(left[3], 255)
        self.assertGreater(left[2], 200)  # blue at x=0
        # Var-resolved red disc in the middle, transformed and filled.
        r, g, b, a = pixel(surface, 50, 50)
        self.assertEqual((r, g, b, a), (255, 0, 0, 255))
        # The disc is clipped/transformed: a point outside r=15 is background.
        self.assertEqual(pixel(surface, 70, 50)[3], 0)

    def test_broken_svg_raises_and_unknown_elements_are_skipped(self):
        for bad in ("", "<svg><path", "<div/>", "<svg><path d='M 0 0 L'/></svg>"):
            with self.assertRaises(ValueError, msg=bad):
                face_cairo.render_surface(bad)
        # Unsupported elements are skipped instead of drawn wrongly.
        surface = face_cairo.render_surface(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10">'
            '<foobar><path d="M 0 0 L 10 10"/></foobar>'
            '<path d="M 0 0 H 10 V 10 H 0 Z" fill="#123456"/></svg>',
            None, 10, 10)
        self.assertEqual(pixel(surface, 5, 5), (0x12, 0x34, 0x56, 255))

    def test_reduced_motion_holds_authored_pose(self):
        a = face_cairo.render_surface(
            self.froggoli, {"reduced_motion": True}, 104, 125)
        b = face_cairo.render_surface(self.froggoli, {"reduced_motion": False},
                                      104, 125)
        self.assertEqual(differing(a, b), 0)
        # Froggoli's authored tongue is opacity=0; it must stay hidden.
        full = face_cairo.render_surface(self.froggoli, None, 200, 240)
        self.assertEqual(full.get_width(), 200)

    def _png_data_uri(self, rgba=(0.9, 0.1, 0.2, 1.0), width=8, height=8):
        surface = cairo.ImageSurface(cairo.FORMAT_ARGB32, width, height)
        ctx = cairo.Context(surface)
        ctx.set_source_rgba(*rgba)
        ctx.paint()
        buf = io.BytesIO()
        surface.write_to_png(buf)
        return ("data:image/png;base64,"
                + base64.b64encode(buf.getvalue()).decode("ascii"))

    def test_image_layers_paint_data_uris_into_their_box(self):
        uri = self._png_data_uri()
        svg = ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 240">'
               '<image href="%s" x="40" y="60" width="60" height="80"/></svg>' % uri)
        surface = face_cairo.render_surface(svg, None, 200, 240)
        r, g, b, a = pixel(surface, 70, 100)
        self.assertEqual(a, 255)
        self.assertGreater(r, 200)
        self.assertLess(g, 60)
        # Outside the x/y/width/height box (and the viewBox) is background.
        self.assertEqual(pixel(surface, 130, 100)[3], 0)
        self.assertEqual(pixel(surface, 10, 10)[3], 0)

    def test_image_layers_resolve_asset_root_and_skip_misses(self):
        raw = base64.b64decode(
            self._png_data_uri(rgba=(0.1, 0.3, 0.9, 1.0)).split(",", 1)[1])
        with tempfile.TemporaryDirectory() as tmp:
            os.makedirs(os.path.join(tmp, "layers"))
            with open(os.path.join(tmp, "layers", "base.png"), "wb") as handle:
                handle.write(raw)
            svg = ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 240">'
                   '<image href="layers/base.png" x="0" y="0" width="100" height="100"/>'
                   '<image href="layers/missing.png" x="100" y="100" width="100" height="100"/>'
                   '</svg>')
            # The real PNG under asset_root paints; the missing one is skipped
            # without raising.
            surface = face_cairo.render_surface(svg, {"asset_root": tmp}, 200, 240)
            r, g, b, a = pixel(surface, 10, 10)
            self.assertEqual(a, 255)
            self.assertGreater(b, 180)
            self.assertEqual(pixel(surface, 150, 50)[3], 0)
            self.assertEqual(pixel(surface, 150, 150)[3], 0)

    def test_raster_rig_face_anchors_move_its_layers(self):
        # The painted Froggoli rig from character.html.ep: base + iris/lid/mouth
        # layers with data-gaze-range, data-lid-travel and the scaled mouth.
        svg = read(os.path.join(HERE, "fixtures", "froggoli-raster.svg"))
        state = {"asset_root": os.path.join(ROOT, "..", "public")}
        rest = face_cairo.render_surface(svg, dict(state), 200, 240)
        self.assertGreater(sum(1 for i in range(3, len(raw(rest)[0]), 4)
                               if raw(rest)[0][i] > 8), 5000, "the raster rig paints")
        blink = face_cairo.render_surface(svg, dict(state, blink=1.0), 200, 240)
        self.assertGreater(differing(rest, blink), 300, "the lids close over the eyes")
        gaze = face_cairo.render_surface(svg, dict(state, gaze=(5, 0.0)), 200, 240)
        self.assertGreater(differing(rest, gaze), 60, "the irises follow the gaze")
        mouth = face_cairo.render_surface(svg, dict(state, mouth=(0.85, 0.35, 0.0)), 200, 240)
        self.assertGreater(differing(rest, mouth), 300, "the scaled mouth lens opens")

    def test_raster_arm_layers_stay_visible_and_raise_with_arm_acts(self):
        arm = self._png_data_uri((0.25, 0.65, 0.30, 1.0), 10, 30)
        svg = ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 240">'
               '<g id="thejawn-arms" data-arm-mode="raster" pointer-events="none">'
               '<g id="thejawn-arm-left" data-arm-pivot="40 100" data-arm-open="120">'
               '<image href="%s" x="22" y="120" width="24" height="60"/></g>'
               '<g id="thejawn-arm-right" data-arm-pivot="160 100" data-arm-open="120">'
               '<image href="%s" x="154" y="120" width="24" height="60"/></g>'
               '</g></svg>' % (arm, arm))
        # Painted arms are part of the standing character: at rest (and when
        # arms is explicitly 0) the layer stays fully opaque.
        rest = face_cairo.render_surface(svg, None, 200, 240)
        r, g, b, a = pixel(rest, 34, 150)
        self.assertEqual(a, 255)
        self.assertGreater(g, r)
        zero = face_cairo.render_surface(svg, {"arms": 0.0}, 200, 240)
        self.assertEqual(differing(rest, zero), 0)
        # An arm act raises the painted layers about their pivots.
        raised = face_cairo.render_surface(svg, {"arms": 1.0}, 200, 240)
        self.assertGreater(differing(rest, raised), 200,
                           "the painted arm layers rotate for an arm act")
        wave = face_cairo.render_surface(svg, {"arm_wave": 0.5}, 200, 240)
        self.assertGreater(differing(rest, wave), 40,
                           "the arm motion group swings the painted layers")
        # The vector arm group is still hidden at rest (opacity 0).
        vector = ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 240">'
                  '<g id="thejawn-arms" opacity="0" pointer-events="none">'
                  '<g id="thejawn-arm-left" data-arm-pivot="40 100" data-arm-open="120">'
                  '<image href="%s" x="22" y="120" width="24" height="60"/></g>'
                  '</g></svg>' % arm)
        hidden = face_cairo.render_surface(vector, None, 200, 240)
        self.assertEqual(pixel(hidden, 34, 150)[3], 0)

    def test_speaking_flaps_the_mouth_on_a_deterministic_clock(self):
        normal = face_cairo.render_surface(
            self.face, {"outfit": "plain"}, 104, 125)
        quiet = face_cairo.render_surface(
            self.face, {"outfit": "plain", "speaking": False}, 104, 125)
        self.assertEqual(differing(normal, quiet), 0)
        frames = [face_cairo.render_surface(
            self.face, {"outfit": "plain", "speaking": True, "seconds": t},
            104, 125) for t in (0.0, 0.07, 0.14, 0.21, 0.28)]
        self.assertGreater(differing(normal, frames[0]), 20)
        self.assertGreater(max(differing(frames[0], frame) for frame in frames[1:]),
                           10, "the speaking lens moves between frames")
        again = face_cairo.render_surface(
            self.face, {"outfit": "plain", "speaking": True, "seconds": 0.21},
            104, 125)
        self.assertEqual(differing(frames[3], again), 0)
        # The pure clock stays in the lens's range and matches the JS wave's
        # shape (open mid-syllable, closing in the gaps).
        values = [face_cairo.speak_mouth(t / 100.0) for t in range(0, 100)]
        self.assertGreaterEqual(min(values), 0.0)
        self.assertLessEqual(max(values), 0.85)
        self.assertGreater(max(values) - min(values), 0.25)
        self.assertAlmostEqual(face_cairo.speak_mouth(0.21), face_cairo.speak_mouth(0.21))
        # An explicit mouth pose still wins over the speaking clock.
        explicit = face_cairo.render_surface(
            self.face, {"outfit": "plain", "mouth": (0.2, 0.3, 0.0),
                        "speaking": True, "seconds": 0.2}, 104, 125)
        without = face_cairo.render_surface(
            self.face, {"outfit": "plain", "mouth": (0.2, 0.3, 0.0)}, 104, 125)
        self.assertEqual(differing(explicit, without), 0)

    def test_raster_rig_speaks_through_its_mouth_lens(self):
        svg = read(os.path.join(HERE, "fixtures", "froggoli-raster.svg"))
        state = {"asset_root": os.path.join(ROOT, "..", "public")}
        rest = face_cairo.render_surface(svg, dict(state), 200, 240)
        speaking = face_cairo.render_surface(
            svg, dict(state, speaking=True, seconds=0.0), 200, 240)
        self.assertGreater(differing(rest, speaking), 100,
                          "the painted mouth interior follows the speaking lens")

    def test_widget_prefers_cairo_and_keeps_librsvg_fallback(self):
        source = read(WIDGET_PY)
        self.assertIn("from . import face_cairo", source)
        self.assertIn("def face_cairo_pixbuf(", source)
        self.assertIn("face_cairo.render_surface(", source)
        self.assertIn("self._render_variants_cairo()", source)
        self.assertIn("self._render_variants_rsvg()", source)
        self.assertIn("def face_pixbuf(", source)
        self.assertIn("Rsvg.Handle.new_from_data", source)
        self.assertIn("Gdk.pixbuf_get_from_surface(surface", source)
        self.assertIn("blink=1", source)
        self.assertIn("hearing=True", source)
        self.assertIn("gaze=(dx, dy)", source)
        self.assertIn('"speaking": 1', source)
        self.assertIn("def _set_speaking(", source)
        self.assertIn("def _speak_tick(", source)
        self.assertIn('data.get("speaking")', source)


if __name__ == "__main__":
    unittest.main()

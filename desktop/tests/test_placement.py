import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), os.pardir))

from jawnos_desktop import placement


class PlacementTest(unittest.TestCase):
    def test_overlap_and_gap(self):
        a = placement.box(0, 0, 10, 10)
        b = placement.box(5, 5, 10, 10)
        c = placement.box(20, 0, 5, 5)
        self.assertTrue(placement.overlaps(a, b))
        self.assertFalse(placement.overlaps(a, c))
        self.assertEqual(placement.gap(a, b), 0)
        self.assertEqual(placement.gap(a, c), 10)

    def test_clear_saved_spot_is_the_number_two(self):
        obstacles = [dict(placement.box(500, 500, 300, 300), active=True)]
        spots = [
            {"left": 600, "top": 600, "count": 9},
            {"left": 20, "top": 700, "count": 4},
        ]
        plan = placement.choose_spot(
            {"left": 600, "top": 600}, spots, obstacles,
            800, 800, 100, 100, top=0, bottom=0)
        self.assertTrue(plan["free"])
        self.assertEqual((plan["left"], plan["top"]), (20, 700))
        self.assertEqual(plan["source"], "spot")

    def test_nearest_clear_grid_cell(self):
        obstacles = [placement.box(0, 0, 500, 500)]
        plan = placement.choose_spot(
            {"left": 450, "top": 450}, [], obstacles,
            800, 800, 100, 100, top=0, bottom=0, step=20)
        self.assertTrue(plan["free"])
        self.assertFalse(placement.overlaps(
            placement.box(plan["left"], plan["top"], 100, 100), obstacles[0]))

    def test_active_window_is_the_last_resort(self):
        # Two windows fill the desk. With no free cell, the quieter one (not
        # the active front window) wins even though it still overlaps.
        active = dict(placement.box(0, 0, 300, 800), active=True, weight=3)
        quiet = placement.box(300, 0, 300, 800)
        plan = placement.choose_spot(
            {"left": 0, "top": 0}, [], [active, quiet],
            600, 800, 100, 100, top=0, bottom=0, step=20)
        self.assertFalse(plan["free"])
        self.assertGreaterEqual(plan["left"], 300)

    def test_remember_spot_ranks_and_caps(self):
        import time
        now = time.time()
        spots = [{"left": 10, "top": 10, "count": 5, "last": now - 10}]
        spots = placement.remember_spot(spots, 12, 12, now)
        self.assertEqual(len(spots), 1)
        self.assertEqual(spots[0]["count"], 6)
        for i in range(5):
            spots = placement.remember_spot(
                spots, 200 + i * 100, 300, now + i, limit=3)
        self.assertEqual(len(spots), 3)
        self.assertEqual(spots[0]["left"], 12.0)
        self.assertIn(600.0, [spot["left"] for spot in spots])

    def test_default_spots_are_corners(self):
        spots = placement.default_spots(800, 600, 100, 100)
        self.assertEqual((spots[0]["left"], spots[0]["top"]), (700, 492))
        self.assertEqual((spots[1]["left"], spots[1]["top"]), (0, 492))
        self.assertEqual((spots[2]["left"], spots[2]["top"]), (700, 40))
        self.assertEqual((spots[3]["left"], spots[3]["top"]), (0, 40))


    def test_first_free_spot_is_the_highest_clear_rank(self):
        obstacles = [placement.box(600, 600, 200, 200)]
        spots = [
            {"left": 600, "top": 600, "count": 9},
            {"left": 20, "top": 700, "count": 4},
            {"left": 20, "top": 40, "count": 1},
        ]
        home = placement.first_free_spot(
            spots, obstacles, 800, 800, 100, 100)
        # 700 clamps to the lowest standable top (800 - 100 - 8).
        self.assertEqual(home, {"left": 20.0, "top": 692.0})

    def test_first_free_spot_none_when_all_covered(self):
        obstacles = [placement.box(0, 0, 800, 800)]
        spots = [{"left": 600, "top": 600, "count": 9}]
        self.assertIsNone(placement.first_free_spot(
            spots, obstacles, 800, 800, 100, 100))

    def test_first_free_spot_with_no_obstacles_is_number_one(self):
        spots = [{"left": 600, "top": 600, "count": 9},
                 {"left": 20, "top": 700, "count": 4}]
        home = placement.first_free_spot(spots, [], 800, 800, 100, 100)
        self.assertEqual((home["left"], home["top"]), (600.0, 600.0))

    def test_text_obstacles_are_soft_not_hard(self):
        self.assertTrue(placement.is_soft({"kind": "text"}))
        self.assertFalse(placement.is_soft({"kind": "window"}))
        self.assertFalse(placement.is_soft({"kind": "control"}))
        self.assertFalse(placement.is_soft({}))

    def test_first_free_spot_treats_text_as_soft_fallback(self):
        # A full-screen text/picture box is the soft tier: it must not make
        # every ranked home look permanently covered.
        soft = dict(placement.box(0, 0, 800, 800), kind="text", weight=1)
        spots = [{"left": 600, "top": 600, "count": 9}]
        home = placement.first_free_spot(spots, [soft], 800, 800, 100, 100)
        self.assertIsNotNone(home)
        self.assertEqual((home["left"], home["top"]), (600.0, 600.0))

    def test_first_free_spot_prefers_clear_over_soft(self):
        soft = dict(placement.box(500, 500, 200, 200), kind="text", weight=1)
        spots = [{"left": 600, "top": 600, "count": 9},
                 {"left": 20, "top": 700, "count": 4}]
        home = placement.first_free_spot(spots, [soft], 800, 800, 100, 100)
        # 700 clamps to the lowest standable top (800 - 100 - 8).
        self.assertEqual(home, {"left": 20.0, "top": 692.0})

    def test_choose_spot_keeps_home_under_full_screen_text(self):
        # The page's full-screen soft box used to pick the far left edge by
        # minimizing overlap area, jumping him across the desk.
        soft = dict(placement.box(0, 0, 1920, 1015), kind="text", weight=1)
        spots = [{"left": 1854, "top": 994, "count": 1000}]
        plan = placement.choose_spot(
            {"left": 1848, "top": 980}, spots, [soft], 1920, 1080, 78, 92,
            over={"left": 6, "right": 6})
        self.assertFalse(plan["free"])
        self.assertTrue(plan["soft"])
        self.assertEqual(plan["source"], "spot")
        self.assertGreater(plan["left"], 1500)

    def test_choose_spot_picks_the_nearest_soft_cell(self):
        soft = dict(placement.box(0, 0, 1920, 1015), kind="text", weight=1)
        plan = placement.choose_spot(
            {"left": 1848, "top": 976}, [], [soft], 1920, 1080, 78, 92,
            over={"left": 6, "right": 6})
        self.assertFalse(plan["free"])
        self.assertTrue(plan["soft"])
        self.assertEqual(plan["source"], "grid")
        self.assertGreater(plan["left"], 1500)

    def test_choose_spot_prefers_a_clear_cell_over_soft_home(self):
        soft = dict(placement.box(500, 500, 200, 200), kind="text", weight=1)
        spots = [{"left": 600, "top": 600, "count": 9}]
        plan = placement.choose_spot(
            {"left": 600, "top": 600}, spots, [soft], 800, 800, 100, 100,
            top=0, bottom=0, step=20)
        self.assertTrue(plan["free"])
        self.assertEqual(plan["source"], "grid")
        self.assertFalse(placement.overlaps(
            placement.box(plan["left"], plan["top"], 100, 100), soft))

    def test_choose_spot_control_over_number_one_picks_number_two(self):
        # The shared phone/desktop story: #1 sits on the right under a
        # clickable control, so the landing is the clear #2 spot (also on
        # the right half) - never a grid cell on the opposite edge and
        # never the covered #1.
        control = dict(placement.box(600, 600, 200, 200), kind="control", weight=4)
        spots = [{"left": 650, "top": 650, "count": 999},
                 {"left": 650, "top": 100, "count": 2}]
        plan = placement.choose_spot(
            {"left": 0, "top": 600}, spots, [control], 800, 800, 100, 100)
        self.assertEqual(plan["source"], "spot")
        self.assertEqual((plan["left"], plan["top"]), (650.0, 100.0))

    def test_displaced_spot_is_a_home_candidate(self):
        # The spot an escape pushed him from, appended last, still wins
        # over staying on the escape's grid cell when it is the only
        # ranked spot that clears.
        obstacles = [placement.box(600, 600, 200, 200)]
        spots = [{"left": 600, "top": 600, "count": 999},
                 {"left": 300, "top": 300, "count": 0}]
        home = placement.first_free_spot(
            spots, obstacles, 800, 800, 100, 100)
        self.assertEqual((home["left"], home["top"]), (300.0, 300.0))

    def test_obstacle_signature_ignores_order_and_active(self):
        ide = {"left": 0, "top": 48, "right": 960, "bottom": 1015,
               "app": "ide", "active": False}
        music = {"left": 960, "top": 48, "right": 1920, "bottom": 1015,
                 "app": "music"}
        signature = placement.obstacle_signature([ide, music])
        self.assertEqual(signature,
                         placement.obstacle_signature([music, ide]))
        self.assertEqual(signature,
                         placement.obstacle_signature(
                             [dict(ide, active=True), music]))
        moved = dict(music, left=961, right=1921)
        self.assertNotEqual(signature,
                            placement.obstacle_signature([ide, moved]))

    def test_bubble_side_accounts_for_row_margins(self):
        # 16px row margins + 72 face + 12 gap + 320 bubble = 420.
        self.assertEqual(placement.bubble_side(800, 72, 320, 1280), "right")
        # At 880 the right side would end at 1300, past the glass.
        self.assertEqual(placement.bubble_side(880, 72, 320, 1280), "left")
        self.assertEqual(placement.bubble_side(100, 72, 320, 1280), "right")
        # A glass too narrow for both keeps the face visible with bubble right.
        self.assertEqual(placement.bubble_side(20, 72, 320, 360), "right")

    def test_anchor_window_origin_clamps_the_whole_window(self):
        self.assertEqual(
            placement.anchor_window_origin(1000, 300, 348, 16, 436, 130,
                                           1280, 800),
            (652, 284))
        # Face at the right edge plus a left-side bubble would overhang 8px;
        # the window is pulled left so the bubble stays on the glass.
        self.assertEqual(
            placement.anchor_window_origin(1250, 300, 348, 16, 436, 130,
                                           1280, 800),
            (844, 284))
        # A tall bubble near the bottom is pulled up too.
        self.assertEqual(
            placement.anchor_window_origin(300, 780, 16, 16, 436, 240,
                                           1280, 800),
            (284, 560))

    def test_viewport_origin_prefers_the_measured_origin(self):
        # An embedded WebView can sit under the desktop shell's bars; the exact
        # pointer-measured viewport origin beats the outer-window estimate.
        screen = {
            "x": 100, "y": 200, "chrome_x": 80, "chrome_y": 120,
            "viewport_x": 140, "viewport_y": 360,
        }
        self.assertEqual(placement.viewport_origin(screen), (140, 360))
        self.assertEqual(
            placement.viewport_origin(
                {"x": 100, "y": 200, "chrome_x": 80, "chrome_y": 120}),
            (140, 320))
        self.assertEqual(placement.viewport_origin({}), (0, 0))

    def test_origin_for_spot_keeps_a_remembered_face_on_the_glass(self):
        # Adaptive restores the face by its spot, not the window's origin:
        # an open bubble may have widened the window while he was hidden.
        self.assertEqual(
            placement.origin_for_spot(600, 500, 260, 0, 1920, 1080, 104, 125),
            (340, 500))
        self.assertEqual(
            placement.origin_for_spot(600, 500, 0, 40, 1920, 1080, 104, 125),
            (600, 460))

    def test_origin_for_spot_clamps_by_the_visible_figure(self):
        over = {"left": 8, "top": 10, "right": 8, "bottom": 10}
        self.assertEqual(
            placement.origin_for_spot(-40, -40, 6, 6, 800, 600, 100, 120,
                                      over=over),
            (-14, -16))
        self.assertEqual(
            placement.origin_for_spot(900, 700, 0, 0, 800, 600, 100, 120,
                                      over=over),
            (708, 490))
    def test_tickle_meter_fills_only_on_fast_movement_over_him(self):
        state = {"heat": 0, "at": 0}
        state = placement.tickle_step(
            state, {"now": 999999, "speed": 1.0, "over": True},
            full=200)
        self.assertEqual(state["heat"], 0.0,
                         "the first sample starts the clock")
        state = placement.tickle_step(
            {"heat": 0, "at": 1000},
            {"now": 1100, "speed": 0.8, "over": True},
            rapid=0.5, full=200, cool=0.5)
        self.assertEqual(state["heat"], 100.0)
        self.assertFalse(state["triggered"])
        state = placement.tickle_step(state, {"now": 1200, "speed": 0.8,
                                               "over": True},
                                       rapid=0.5, full=200, cool=0.5)
        self.assertEqual(state["heat"], 200.0)
        self.assertTrue(state["triggered"])
        cooled = placement.tickle_step(
            {"heat": 150, "at": 1000},
            {"now": 1100, "speed": 0.1, "over": True},
            rapid=0.5, full=200, cool=0.5)
        self.assertEqual(cooled["heat"], 100.0)
        away = placement.tickle_step(
            {"heat": 150, "at": 1000},
            {"now": 1100, "speed": 0.8, "over": False},
            rapid=0.5, full=200, cool=0.5)
        self.assertEqual(away["heat"], 100.0)
        floor = placement.tickle_step(
            {"heat": 190, "at": 1000},
            {"now": 1100, "speed": 0.0, "over": False},
            rapid=0.5, full=200, cool=5)
        self.assertEqual(floor["heat"], 0.0)
        capped = placement.tickle_step(
            {"heat": 999, "at": 1000},
            {"now": 1100, "speed": 1.0, "over": True}, full=200)
        self.assertEqual(capped["heat"], 200.0)

    def test_hinted_spot_is_shunned_until_it_expires(self):
        hint = {"left": 100, "top": 100, "until": 1000}
        self.assertTrue(placement.spot_hinted(
            {"left": 110, "top": 95}, hint, 500))
        self.assertFalse(placement.spot_hinted(
            {"left": 200, "top": 100}, hint, 500))
        self.assertFalse(placement.spot_hinted(
            {"left": 100, "top": 100}, hint, 1000))
        self.assertFalse(placement.spot_hinted(
            {"left": 100, "top": 100}, None, 500))
        self.assertFalse(placement.spot_hinted(None, hint, 500))

    def test_movement_line_names_cause_endpoints_and_obstacles(self):
        line = placement.movement_line(
            "escape", (10, 20), (30, 40),
            obstacles=[
                {"kind": "window"}, {"kind": "text"}, {"kind": "text"},
            ],
            surface="desktop", extra={"source": "spot", "manual": 1})
        self.assertEqual(
            line,
            "thejawn reason=escape from=10,20 to=30,40 surface=desktop "
            "obstacles=3(text=2,window=1) manual=1 source=spot")
        self.assertEqual(
            placement.movement_line("hide", surface="adaptive"),
            "thejawn reason=hide surface=adaptive")
        self.assertEqual(
            placement.movement_line("escape", None, (5.6, 7.2), obstacles=[]),
            "thejawn reason=escape from=? to=6,7 obstacles=0")

    def test_layout_beat_file_roundtrip(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(placement.layout_beat_read(tmp), 0.0)
            path = placement.layout_beat_path(tmp)
            self.assertTrue(path.endswith(placement.LAYOUT_BEAT_FILENAME))
            with open(path, "w", encoding="utf-8") as fh:
                fh.write("1234.5")
            self.assertEqual(placement.layout_beat_read(tmp), 1234.5)
            with open(path, "w", encoding="utf-8") as fh:
                fh.write("not a number")
            self.assertEqual(placement.layout_beat_read(tmp), 0.0)

    def test_layout_freshness_covers_the_page_heartbeat(self):
        self.assertEqual(placement.LAYOUT_HEARTBEAT_SECONDS, 30.0)
        self.assertGreater(placement.LAYOUT_FRESH_SECONDS,
                           placement.LAYOUT_HEARTBEAT_SECONDS)
        self.assertTrue(placement.layout_report_fresh(
            100, 100 + placement.LAYOUT_HEARTBEAT_SECONDS))
        self.assertTrue(placement.layout_report_fresh(
            100, 100 + placement.LAYOUT_FRESH_SECONDS))
        self.assertFalse(placement.layout_report_fresh(
            100, 100 + placement.LAYOUT_FRESH_SECONDS + 0.1))
        self.assertFalse(placement.layout_report_fresh(0, 100))
        self.assertTrue(placement.layout_report_fresh(100, 104, max_age=8))
        self.assertFalse(placement.layout_report_fresh(100, 120, max_age=8))

    def test_page_obstacles_only_apply_while_the_page_is_focused(self):
        page = {"focused": True, "visible": True}
        self.assertTrue(placement.layout_obstacles_fresh(page, 100, 104))
        self.assertFalse(placement.layout_obstacles_fresh(
            {"focused": False, "visible": True}, 100, 104))
        self.assertFalse(placement.layout_obstacles_fresh(
            {"focused": True, "visible": False}, 100, 104))
        self.assertTrue(placement.layout_obstacles_fresh(page, 100, 130))
        self.assertFalse(placement.layout_obstacles_fresh(page, 100, 141))
        self.assertFalse(placement.layout_obstacles_fresh({}, 0, 1))
        self.assertFalse(placement.layout_obstacles_fresh(None, 0, 1))
        # An older report without the focus field keeps its old meaning.
        self.assertTrue(placement.layout_obstacles_fresh(
            {"windows": []}, 100, 104))


    def test_shared_placement_vectors(self):
        # The same language-neutral fixture the JS core runs in t/1602: the
        # Python port and the shared JS decisions must agree vector for vector.
        import json
        import re
        fixture = os.path.join(os.path.dirname(__file__),
                               "fixtures", "placement_vectors.json")
        with open(fixture, "r", encoding="utf-8") as fh:
            doc = json.load(fh)
        vectors = doc.get("vectors", doc)
        self.assertGreaterEqual(len(vectors), 15)

        def py_name(fn):
            return re.sub(r'([a-z0-9])([A-Z])', r'\1_\2', fn).lower()

        def matches(actual, expected, path):
            if isinstance(expected, dict):
                self.assertIsInstance(actual, dict, path)
                for key, value in expected.items():
                    self.assertIn(key, actual, path + "." + key)
                    matches(actual[key], value, path + "." + key)
            elif isinstance(expected, list):
                self.assertIsInstance(actual, list, path)
                self.assertEqual(len(actual), len(expected), path + " length")
                for i, value in enumerate(expected):
                    matches(actual[i], value, path + "[%d]" % i)
            else:
                self.assertEqual(actual, expected, path)

        ran = 0
        for vector in vectors:
            fn = vector["fn"]
            func = getattr(placement, py_name(fn))
            result = func(*vector.get("args", []))
            matches(result, vector.get("expect"),
                     vector.get("name") or fn)
            ran += 1
        self.assertGreaterEqual(ran, 15)


if __name__ == "__main__":
    unittest.main()

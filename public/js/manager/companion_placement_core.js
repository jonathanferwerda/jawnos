/* One pure placement core for the floating companion.
 *
 * The in-page companion (public/js/manager/thejawn_companion.js), the phone
 * overlay (public/js/manager/companion_overlay.js) and the native desktop
 * widget (desktop/jawnos_desktop/placement.py) all decide where the face may
 * stand from the same rules: ranked usual spots first, soft text/pictures as
 * the fallback tier, strict hard controls, a nearest-free grid escape and a
 * return home that never mistakes soft text for a cover. Those rules used to
 * be three drifted copies; this module is the single JS source of them and
 * desktop/tests/fixtures/placement_vectors.json pins the Python port to the
 * same vectors so a drift fails tests.
 *
 * No DOM, GTK, X11 or network access lives here: every function takes plain
 * rectangles ({left, top, right, bottom}) and options, so the same code runs
 * in the manager bundle, the phone overlay WebView and a node vm. Each surface
 * passes its own glass bounds:
 *   - desktop widget: top=40 / bottom=8 (the shell panels), the Python defaults;
 *   - in-page WebUI:  top=taskbar limit, bottom=taskbar/bar height, plus the
 *     visible-figure overscan `over`;
 *   - phone overlay:  top=0 / bottom=0, with system bars carried by `over`
 *     (the native window reports the insets).
 */
(function (root, factory) {
	var api = factory();
	if (typeof module === 'object' && module.exports) { module.exports = api; }
	if (root) { root.CompanionPlacement = api; }
})(typeof window !== 'undefined' ? window
	: (typeof globalThis !== 'undefined' ? globalThis : this), function () {
	'use strict';

	var DEFAULT_TOP = 40;
	var DEFAULT_BOTTOM = 8;
	var DEFAULT_STEP = 24;
	var DEFAULT_MARGIN = 6;
	var HINT_RADIUS = 40;

	function num(value, fallback) {
		var n = Number(value);
		return isFinite(n) ? n : fallback;
	}

	/* A rectangle from a left/top origin plus width/height. */
	function box(left, top, width, height) {
		var l = num(left, 0), t = num(top, 0);
		var w = Math.max(0, num(width, 0)), h = Math.max(0, num(height, 0));
		return { left: l, top: t, right: l + w, bottom: t + h };
	}

	/* True when two rectangles touch or overlap. `margin` grows b by that many
	 * pixels on every side. Null boxes never overlap. The strict inequalities
	 * match placement.overlaps exactly: a.right + m > b.left, etc. */
	function overlaps(a, b, margin) {
		if (!a || !b) { return false; }
		var m = Math.max(0, num(margin, 0));
		return a.right + m > b.left && a.left - m < b.right
			&& a.bottom + m > b.top && a.top - m < b.bottom;
	}

	/* The soft tier is text and pictures the face may stand on; windows and
	 * clickable controls are hard. */
	function isSoft(obstacle) {
		return String((obstacle && obstacle.kind) || '').trim().toLowerCase() === 'text';
	}

	/* Shortest distance between two rectangles; 0 when they overlap or touch. */
	function gap(a, b) {
		if (!a || !b) { return 0; }
		var dx = Math.max(0, Math.max(a.left, b.left) - Math.min(a.right, b.right));
		var dy = Math.max(0, Math.max(a.top, b.top) - Math.min(a.bottom, b.bottom));
		return Math.sqrt(dx * dx + dy * dy);
	}

	function overlapArea(a, b) {
		if (!a || !b) { return 0; }
		var w = Math.max(0, Math.min(a.right, b.right) - Math.max(a.left, b.left));
		var h = Math.max(0, Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top));
		return w * h;
	}

	function clamp(value, low, high) {
		low = num(low, 0);
		high = num(high, low);
		if (high < low) { high = low; }
		var v = num(value, low);
		return Math.max(low, Math.min(v, high));
	}

	/* The transparent padding around the painted figure the window may hang
	 * past a glass edge. Missing sides are 0; clamped to non-negative. */
	function overPx(over) {
		over = over || {};
		return {
			left: Math.max(0, num(over.left, 0)),
			top: Math.max(0, num(over.top, 0)),
			right: Math.max(0, num(over.right, 0)),
			bottom: Math.max(0, num(over.bottom, 0))
		};
	}

	/* The four ranked corners a fresh widget tries, in order #3, #2, #1, #0.
	 * `top`/`bottom` are the shell strips to stay inside; `over` is the visible
	 * figure's overscan padding. */
	function defaultSpots(vw, vh, width, height, top, bottom, over) {
		top = (top === undefined || top === null) ? DEFAULT_TOP : top;
		bottom = (bottom === undefined || bottom === null) ? DEFAULT_BOTTOM : bottom;
		var o = overPx(over);
		var right = vw - width + o.right;
		var low = Math.max(top - o.top, vh - height - bottom + o.bottom);
		return [
			{ left: right, top: low, count: 3 },
			{ left: -o.left, top: low, count: 2 },
			{ left: right, top: top - o.top, count: 1 },
			{ left: -o.left, top: top - o.top, count: 0 }
		];
	}

	/* Clamp stored ranked spots into the current glass, dropping unparsable
	 * ones. Mirrors placement._prepared. */
	function prepared(spots, vw, vh, width, height, top, bottom, over) {
		top = (top === undefined || top === null) ? DEFAULT_TOP : top;
		bottom = (bottom === undefined || bottom === null) ? DEFAULT_BOTTOM : bottom;
		var o = overPx(over);
		var minLeft = -o.left;
		var minTop = top - o.top;
		var maxLeft = Math.max(minLeft, vw - width + o.right);
		var maxTop = Math.max(minTop, vh - height - bottom + o.bottom);
		var out = [];
		var list = spots || [];
		for (var i = 0; i < list.length; i++) {
			var spot = list[i] || {};
			var left = num(spot.left, NaN);
			var at = num(spot.top, NaN);
			if (!isFinite(left) || !isFinite(at)) { continue; }
			out.push({
				left: clamp(left, minLeft, maxLeft),
				top: clamp(at, minTop, maxTop),
				count: parseInt(spot.count, 10) || 0,
				last: num(spot.last, 0)
			});
		}
		return out;
	}

	/* Score one candidate box against the obstacles. Soft text/pictures never
	 * add hard weight or count as active; they only set softHit when covered.
	 * Clearance measures hard obstacles only, matching placement._score. */
	function score(candidate, obstacles, current) {
		var hit = 0;
		var activeHit = false;
		var softHit = false;
		var clearance = 100000;
		var list = obstacles || [];
		for (var i = 0; i < list.length; i++) {
			var obstacle = list[i] || {};
			if (isSoft(obstacle)) {
				if (overlaps(candidate, obstacle, 0)) { softHit = true; }
				continue;
			}
			if (overlaps(candidate, obstacle, 0)) {
				hit += overlapArea(candidate, obstacle) * Math.max(1, num(obstacle.weight, 1));
				if (obstacle.active) { activeHit = true; }
			}
			clearance = Math.min(clearance, gap(candidate, obstacle));
		}
		var dx = candidate.left - (current && current.left);
		var dy = candidate.top - (current && current.top);
		return {
			hit: hit,
			active: activeHit,
			soft: softHit,
			clearance: clearance,
			distance: Math.sqrt(dx * dx + dy * dy)
		};
	}

	/* Pick where the face should stand. A clear ranked spot is the strongest
	 * answer; a ranked spot that only covers soft text is the soft fallback;
	 * otherwise the nearest clear grid cell, then the nearest soft/hard-free
	 * cell, then the quietest, then the least-covered. `top`/`bottom` are the
	 * shell strips (desktop 40/8, phone 0/0 with insets in `over`); `step` is
	 * the grid pitch. `margin` is accepted for signature parity with the
	 * Python port; candidate scoring stays strict (overlap margin 0). */
	function chooseSpot(current, spots, obstacles, vw, vh, width, height,
		top, bottom, step, margin, over) {
		top = (top === undefined || top === null) ? DEFAULT_TOP : top;
		bottom = (bottom === undefined || bottom === null) ? DEFAULT_BOTTOM : bottom;
		step = (step === undefined || step === null) ? DEFAULT_STEP : step;
		obstacles = obstacles || [];
		var o = overPx(over);
		var minLeft = -o.left;
		var minTop = top - o.top;
		var maxLeft = Math.max(minLeft, vw - width + o.right);
		var maxTop = Math.max(minTop, vh - height - bottom + o.bottom);
		var cur = {
			left: clamp(current && current.left, minLeft, maxLeft),
			top: clamp(current && current.top, minTop, maxTop)
		};

		var usual = prepared(spots, vw, vh, width, height, top, bottom, o);
		var softSpot = null;
		for (var i = 0; i < usual.length; i++) {
			var spotBox = box(usual[i].left, usual[i].top, width, height);
			var s = score(spotBox, obstacles, cur);
			if (s.hit === 0 && !s.active) {
				var entry = {
					left: usual[i].left, top: usual[i].top,
					free: !s.soft, soft: s.soft,
					clearance: s.clearance, distance: s.distance, source: 'spot'
				};
				if (!s.soft) { return entry; }
				if (softSpot === null) { softSpot = entry; }
			}
		}

		var bestFree = null, bestSoft = null, bestQuiet = null, bestAny = null;
		var left = minLeft;
		while (left <= maxLeft + 0.5) {
			var at = minTop;
			while (at <= maxTop + 0.5) {
				var candidate = box(left, at, width, height);
				var sc = score(candidate, obstacles, cur);
				var hardFree = sc.hit === 0 && !sc.active;
				var e = {
					left: left, top: at,
					free: hardFree && !sc.soft, soft: sc.soft,
					clearance: sc.clearance, distance: sc.distance
				};
				if (hardFree && !sc.soft) {
					if (bestFree === null
							|| e.distance < bestFree.distance - 0.01
							|| (Math.abs(e.distance - bestFree.distance) <= 0.01
								&& e.clearance > bestFree.clearance)) {
						bestFree = e;
					}
				}
				if (hardFree) {
					if (bestSoft === null
							|| e.distance < bestSoft.distance - 0.01
							|| (Math.abs(e.distance - bestSoft.distance) <= 0.01
								&& e.clearance > bestSoft.clearance)) {
						bestSoft = e;
					}
				}
				var key = [sc.hit, -sc.clearance, sc.distance];
				if (!sc.active) {
					if (bestQuiet === null || key[0] < bestQuiet.key[0]
							|| (key[0] === bestQuiet.key[0]
								&& (key[1] < bestQuiet.key[1]
									|| (key[1] === bestQuiet.key[1] && key[2] < bestQuiet.key[2])))) {
						bestQuiet = { key: key, entry: e };
					}
				}
				if (bestAny === null || key[0] < bestAny.key[0]
						|| (key[0] === bestAny.key[0]
							&& (key[1] < bestAny.key[1]
								|| (key[1] === bestAny.key[1] && key[2] < bestAny.key[2])))) {
					bestAny = { key: key, entry: e };
				}
				at += step;
			}
			left += step;
		}

		if (bestFree !== null) { bestFree.source = 'grid'; return bestFree; }
		if (softSpot !== null) { return softSpot; }
		if (bestSoft !== null) { bestSoft.source = 'grid'; return bestSoft; }
		if (bestQuiet !== null) { bestQuiet.entry.source = 'grid'; return bestQuiet.entry; }
		if (bestAny !== null) { bestAny.entry.source = 'grid'; return bestAny.entry; }
		return { left: cur.left, top: cur.top, free: false, clearance: 0, source: 'current' };
	}

	/* The highest-ranked usual spot that is hard-clear now; soft text/pictures
	 * are a fallback, never a permanent cover. Grid cells are never home.
	 *
	 * Argument order keeps `over` seventh to match the historical Python
	 * first_free_spot(spots, obstacles, vw, vh, w, h, over=None); `top`/`bottom`
	 * follow so a surface with different shell strips (the phone passes 0/0
	 * and carries system bars in `over`) can share the one algorithm. Returns
	 * {left, top} or null, exactly like placement.first_free_spot. */
	function firstFreeSpot(spots, obstacles, vw, vh, width, height, over, top, bottom) {
		top = (top === undefined || top === null) ? DEFAULT_TOP : top;
		bottom = (bottom === undefined || bottom === null) ? DEFAULT_BOTTOM : bottom;
		obstacles = obstacles || [];
		var o = overPx(over);
		var usual = prepared(spots, vw, vh, width, height, top, bottom, o);
		var fallback = null;
		for (var i = 0; i < usual.length; i++) {
			var candidate = box(usual[i].left, usual[i].top, width, height);
			var soft = false;
			var blocked = false;
			for (var j = 0; j < obstacles.length; j++) {
				var obstacle = obstacles[j];
				if (!overlaps(candidate, obstacle, 0)) { continue; }
				if (isSoft(obstacle)) {
					soft = true;
				} else {
					blocked = true;
					break;
				}
			}
			if (blocked) { continue; }
			if (!soft) { return { left: usual[i].left, top: usual[i].top }; }
			if (fallback === null) {
				fallback = { left: usual[i].left, top: usual[i].top };
			}
		}
		return fallback;
	}

	/* True when a spot is the place a tickle just pushed him off, until the
	 * hint expires. Mirrors placement.spot_hinted. */
	function spotHinted(spot, hint, now, radius) {
		if (!spot || !hint || typeof spot !== 'object' || typeof hint !== 'object') { return false; }
		var at = num(now, (typeof Date !== 'undefined' && Date.now) ? Date.now() : 0);
		var until = num(hint.until, 0);
		if (until > 0 && at >= until) { return false; }
		var r = Math.max(0, num(radius, HINT_RADIUS));
		return Math.abs(num(hint.left, 0) - num(spot.left, 0)) <= r
			&& Math.abs(num(hint.top, 0) - num(spot.top, 0)) <= r;
	}

	/* Clamp a face position to the glass with shell strips and visible-figure
	 * overscan, rounding to whole pixels. The in-page companion's taskbar
	 * limit/bar and the desktop/phone bounds all flow through this one math. */
	function clampToGlass(pos, width, height, vw, vh, top, bottom, over) {
		pos = pos || {};
		top = (top === undefined || top === null) ? DEFAULT_TOP : top;
		bottom = (bottom === undefined || bottom === null) ? DEFAULT_BOTTOM : bottom;
		var o = overPx(over);
		var w = Math.max(0, num(width, 0));
		var h = Math.max(0, num(height, 0));
		var glassW = Math.max(w, num(vw, w));
		var glassH = Math.max(h, num(vh, h));
		var minLeft = -o.left;
		var maxLeft = Math.max(minLeft, glassW - w + o.right);
		var minTop = top - o.top;
		var maxTop = Math.max(minTop, glassH - h - bottom + o.bottom);
		var left = clamp(num(pos.left, maxLeft), minLeft, maxLeft);
		var at = clamp(num(pos.top, maxTop), minTop, maxTop);
		return { left: Math.round(left), top: Math.round(at) };
	}

	return {
		DEFAULT_TOP: DEFAULT_TOP,
		DEFAULT_BOTTOM: DEFAULT_BOTTOM,
		DEFAULT_STEP: DEFAULT_STEP,
		DEFAULT_MARGIN: DEFAULT_MARGIN,
		HINT_RADIUS: HINT_RADIUS,
		num: num,
		box: box,
		overlaps: overlaps,
		isSoft: isSoft,
		gap: gap,
		overlapArea: overlapArea,
		clamp: clamp,
		overPx: overPx,
		defaultSpots: defaultSpots,
		prepared: prepared,
		score: score,
		chooseSpot: chooseSpot,
		firstFreeSpot: firstFreeSpot,
		spotHinted: spotHinted,
		clampToGlass: clampToGlass
	};
});

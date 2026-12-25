/* The draggable Jawn on the desktop — the clippy-shaped front door to the
   Guide associate, with a real model behind it.

   Opt-in, from Health's Guide pill (the house-wide `health/thejawn_companion`
   setting, off until the person turns it on). When it is on, the manager shell
   ships the face hidden; this file shows it, remembers where it was left (the
   same window_places store the floating panels use), toggles his speech
   bubble on a click that was not a drag, and opens the associate on a
   double-click. Dragging him onto a picture or a control is
   NOT wired here: the associate's own anchor icon already does that job
   (assistantIconInitializer), and a second drop gesture would fight it.

   The drag is plain Pointer Events, not jQuery UI: the companion is not a
   window, joins no tile pile, and must never be moved by the window manager.
   The pure helpers at the top (clamp, moved, default spot) touch no DOM, so a
   test can drive them in a node sandbox the way persona_face.js is driven. */

var thejawnCompanionDragPixels = 8;
var thejawnCompanionMovedPx = 0;
var thejawnCompanionHomeMood = 'calm';
var thejawnCompanionAreaRadius = 72;
var thejawnCompanionAreaMax = 3;
var thejawnCompanionWeekMs = 7 * 24 * 60 * 60 * 1000;
var thejawnCompanionDropsMax = 60;
var thejawnCompanionControlMargin = 4;
var thejawnCompanionSoftMargin = 4;
var thejawnCompanionSuppressClickUntil = 0;
var thejawnCompanionAreas = [];
var thejawnCompanionManualSpot = null;

/* Every automatic move is logged with its reason, both endpoints and the
   obstacles that drove it, so a companion that wanders while the desk is
   still can be read from the browser console. The last 200 lines are also
   kept on window.thejawnCompanionLogLines. Logging never throws and never
   changes a placement decision. */
var thejawnCompanionLogLines = [];
var thejawnCompanionAvoidState = '';

function thejawnCompanionLog(message) {
	var line = '[thejawn] ' + String(message || '');
	thejawnCompanionLogLines.push(line);
	if (thejawnCompanionLogLines.length > 200) { thejawnCompanionLogLines.shift(); }
	if (typeof window !== 'undefined') { window.thejawnCompanionLogLines = thejawnCompanionLogLines; }
	try {
		if (typeof console !== 'undefined' && console.log) { console.log(line); }
	} catch (e) { /* logging must never break him */ }
}

function thejawnCompanionObstacleSummary(windows, controls, soft) {
	return 'windows=' + ((windows || []).length)
		+ ' controls=' + ((controls || []).length)
		+ ' soft=' + ((soft || []).length);
}

/* The three desktop statuses, from the right-click / long-press menu. Active is
   the full life; calm keeps him still apart from a short blink, the pointer
   gaze, a hover reaction and one quiet act every couple of minutes; idle is no
   animation at all. */
var THEJAWN_COMPANION_STATUSES = ['active', 'calm', 'idle'];

/* A finite number, or the fallback. Mirrors the face module's clamp. */
function thejawnCompanionNum(value, fallback) {
	var n = Number(value);
	return isFinite(n) ? n : fallback;
}

/* Keep a box of w x h inside a vw x vh glass, never above `limit` (the
   taskbar/clothesline ceiling the panels obey) and never under the taskbar
   box `barHeight`. A box bigger than the glass pins to the near edge. */
/* The overshoot past each glass edge the box may take, in pixels: the
   character rig's transparent padding (data-frame-inset, see
   thejawnCompanionFrameOver). Clamping by the visible figure rather than the
   box lets the painted character stand right at the screen edge, with the
   box and its listening ring hanging off the glass. Missing sides are 0, so
   every older caller clamps exactly as before. */
function thejawnCompanionOverPx(over) {
	over = over || {};
	return {
		left: Math.max(0, thejawnCompanionNum(over.left, 0)),
		top: Math.max(0, thejawnCompanionNum(over.top, 0)),
		right: Math.max(0, thejawnCompanionNum(over.right, 0)),
		bottom: Math.max(0, thejawnCompanionNum(over.bottom, 0))
	};
}

function thejawnCompanionClampPos(pos, w, h, vw, vh, limit, barHeight, over) {
	pos = pos || {};
	var o = thejawnCompanionOverPx(over);
	var width = Math.max(0, thejawnCompanionNum(w, 0));
	var height = Math.max(0, thejawnCompanionNum(h, 0));
	var glassW = Math.max(width, thejawnCompanionNum(vw, width));
	var glassH = Math.max(height, thejawnCompanionNum(vh, height));
	var topLimit = Math.max(0, thejawnCompanionNum(limit, 0));
	var bottomBar = Math.max(0, thejawnCompanionNum(barHeight, 0));
	var minLeft = -o.left;
	var maxLeft = Math.max(minLeft, glassW - width + o.right);
	var minTop = topLimit - o.top;
	var maxTop = Math.max(minTop, glassH - height - bottomBar + o.bottom);
	var left = thejawnNumClamp(thejawnCompanionNum(pos.left, maxLeft), minLeft, maxLeft);
	var top = thejawnNumClamp(thejawnCompanionNum(pos.top, maxTop), minTop, maxTop);
	return { left: Math.round(left), top: Math.round(top) };
}

function thejawnNumClamp(value, low, high) {
	return value < low ? low : (value > high ? high : value);
}

/* The browser viewport's origin on the desk, in the same CSS pixels as an
   element's fixed left/top. `screenX` is the outer window on a desktop browser,
   so the fallback adds half the horizontal chrome and the whole vertical
   chrome; an embedded WebView has its own shell above the page that those
   numbers do not include. A real pointer event carries the truth:
   screenX - clientX is the viewport's left edge on the screen. Remember it and
   shift it when the window moves, so both adaptive surfaces convert through the
   same origin and a hand-over never lands offset. */
var thejawnCompanionPointerOrigin = null;
var thejawnCompanionPointerOriginBase = null;

function thejawnCompanionOriginFromEvent(e) {
	if (!e) { return null; }
	var sx = Number(e.screenX), sy = Number(e.screenY);
	var cx = Number(e.clientX), cy = Number(e.clientY);
	if (!isFinite(sx) || !isFinite(sy) || !isFinite(cx) || !isFinite(cy)) { return null; }
	return { x: sx - cx, y: sy - cy };
}

function thejawnCompanionWindowOrigin() {
	var winX = thejawnCompanionNum((typeof window !== 'undefined') ? window.screenX : 0, 0);
	var winY = thejawnCompanionNum((typeof window !== 'undefined') ? window.screenY : 0, 0);
	var chromeX = Math.max(0, thejawnCompanionNum(
		((typeof window !== 'undefined') ? window.outerWidth : 0)
		- ((typeof window !== 'undefined') ? window.innerWidth : 0), 0));
	var chromeY = Math.max(0, thejawnCompanionNum(
		((typeof window !== 'undefined') ? window.outerHeight : 0)
		- ((typeof window !== 'undefined') ? window.innerHeight : 0), 0));
	return {
		x: winX + chromeX / 2,
		y: winY + chromeY,
		winX: winX, winY: winY, chromeX: chromeX, chromeY: chromeY
	};
}

function thejawnCompanionNoteOrigin(e) {
	var point = thejawnCompanionOriginFromEvent(e);
	if (!point) { return null; }
	thejawnCompanionPointerOrigin = point;
	thejawnCompanionPointerOriginBase = thejawnCompanionWindowOrigin();
	return point;
}

function thejawnCompanionViewportOrigin() {
	var now = thejawnCompanionWindowOrigin();
	var point = thejawnCompanionPointerOrigin;
	var base = thejawnCompanionPointerOriginBase;
	if (point && base) {
		return {
			x: point.x + (now.winX - base.winX) + (now.chromeX - base.chromeX) / 2,
			y: point.y + (now.winY - base.winY) + (now.chromeY - base.chromeY)
		};
	}
	return { x: now.x, y: now.y };
}

/* The page stores viewport pixels; the native overlay reports screen pixels.
   One pure conversion keeps both directions inverse of each other. */
function thejawnCompanionViewportSpot(spot, origin) {
	spot = spot || {};
	origin = origin || {};
	return {
		left: Math.round(Number(spot.left) - thejawnCompanionNum(origin.x, 0)),
		top: Math.round(Number(spot.top) - thejawnCompanionNum(origin.y, 0))
	};
}

/* Where he sits the first time: bottom-right, just above the taskbar. */
function thejawnCompanionDefaultPos(w, h, vw, vh, limit, barHeight, over) {
	var width = Math.max(0, thejawnCompanionNum(w, 72));
	var height = Math.max(0, thejawnCompanionNum(h, 86));
	return thejawnCompanionClampPos(
		{ left: thejawnCompanionNum(vw, 0) - width - 16, top: thejawnCompanionNum(vh, 0) - height - thejawnCompanionNum(barHeight, 0) - 16 },
		width, height, vw, vh, limit, barHeight, over);
}

/* True when a press travelled past the drag threshold, so the click that
   follows a drag is not mistaken for a tap. Euclidean, in pixels. */
function thejawnCompanionMoved(from, to, threshold) {
	var dx = thejawnCompanionNum(to && to.x, 0) - thejawnCompanionNum(from && from.x, 0);
	var dy = thejawnCompanionNum(to && to.y, 0) - thejawnCompanionNum(from && from.y, 0);
	var limit = thejawnCompanionNum(threshold, thejawnCompanionDragPixels);
	return Math.sqrt(dx * dx + dy * dy) > limit;
}

/* True when a drag is a throw: it travelled past the real-travel floor and
   finished inside the 250 ms fling window. The clock alone decides, so a
   long, fast drag is a drag and not a fling. */
function thejawnCompanionIsFling(movedPx, duration) {
	var travel = thejawnCompanionNum(movedPx, 0);
	var ms = thejawnCompanionNum(duration, THEJAWN_FLING_QUICK_MS);
	return travel > THEJAWN_FLING_QUICK_PX && ms < THEJAWN_FLING_QUICK_MS;
}

/* --- the three usual spots ------------------------------------------------
   A drop is a place the person likes him. Up to three are kept: a drop inside
   the radius of one refines that one (and bumps its count), a distant drop
   adds a new one, and past three the least-used, then the oldest, falls off.
   The stored value is still the panels store, so the old {left,top} shape
   reads as one place. All of this is pure and tested in t/777. */

function thejawnCompanionSpotValid(spot) {
	return !!(spot && typeof spot === 'object'
		&& isFinite(Number(spot.left)) && isFinite(Number(spot.top)));
}

/* One area, with only the drops inside the last week kept. A stored area
   without a `drops` list is the old shape: its count is treated as that many
   drops at its last time (or now, when it had no time at all). */
function thejawnCompanionAreaNormalize(area, now, weekMs) {
	if (!thejawnCompanionSpotValid(area)) { return null; }
	var at = thejawnCompanionNum(now, Date.now());
	var week = Math.max(1, thejawnCompanionNum(weekMs, thejawnCompanionWeekMs));
	var cutoff = at - week;
	var drops = [];
	if (Array.isArray(area.drops)) {
		for (var i = 0; i < area.drops.length; i++) {
			var t = Number(area.drops[i]);
			if (isFinite(t) && t >= cutoff) { drops.push(t); }
		}
	}
	else {
		var last = thejawnCompanionNum(area.last, 0);
		var legacy = Math.max(0, Math.round(thejawnCompanionNum(area.count, 0)));
		if (!last && legacy) { last = at; }
		if (last >= cutoff) { for (var k = 0; k < legacy; k++) { drops.push(last); } }
	}
	drops.sort(function (a, b) { return a - b; });
	if (drops.length > thejawnCompanionDropsMax) {
		drops = drops.slice(drops.length - thejawnCompanionDropsMax);
	}
	return {
		left: Math.round(Number(area.left)), top: Math.round(Number(area.top)),
		vw: thejawnCompanionNum(area.vw, 0), vh: thejawnCompanionNum(area.vh, 0),
		drops: drops,
		count: drops.length,
		last: drops.length ? drops[drops.length - 1] : 0
	};
}

/* Whether a viewport recorded with a spot is near enough to this one that its
   absolute coordinates still mean the same place. A resize within a few percent
   keeps the spots; a desktop-to-phone move or a rotation does not. A spot with no
   recorded viewport (the old shape) is judged by whether it lies on this glass. */
function thejawnCompanionViewportNear(vw, vh, curVw, curVh) {
	var a = thejawnCompanionNum(vw, 0), b = thejawnCompanionNum(vh, 0);
	var c = thejawnCompanionNum(curVw, 0), d = thejawnCompanionNum(curVh, 0);
	if (!(a > 0 && b > 0 && c > 0 && d > 0)) { return true; }
	var tolW = Math.max(24, c * 0.15), tolH = Math.max(24, d * 0.15);
	return Math.abs(a - c) <= tolW && Math.abs(b - d) <= tolH;
}

function thejawnCompanionSpotFits(spot, vw, vh) {
	if (!thejawnCompanionSpotValid(spot)) { return false; }
	var cw = thejawnCompanionNum(vw, 0), ch = thejawnCompanionNum(vh, 0);
	if (!(cw > 0 && ch > 0)) { return true; }
	if (thejawnCompanionNum(spot.vw, 0) > 0 && thejawnCompanionNum(spot.vh, 0) > 0
		&& !thejawnCompanionViewportNear(spot.vw, spot.vh, cw, ch)) { return false; }
	return Number(spot.left) <= cw && Number(spot.top) <= ch;
}

/* An area is usable when its own viewport (or, for an old area that has none,
   the payload's) is near this one and its point lies on this glass. */
function thejawnCompanionAreaFits(area, vw, vh, payloadVw, payloadVh) {
	if (!thejawnCompanionSpotFits(area, vw, vh)) { return false; }
	if (thejawnCompanionNum(area.vw, 0) <= 0 || thejawnCompanionNum(area.vh, 0) <= 0) {
		return thejawnCompanionViewportNear(payloadVw, payloadVh, vw, vh);
	}
	return true;
}

function thejawnCompanionAreasStored(raw, now, weekMs, vw, vh) {
	var data = raw;
	if (typeof raw === 'string' && raw.length) {
		try { data = JSON.parse(raw); } catch (e) { data = null; }
	}
	var at = thejawnCompanionNum(now, Date.now());
	var areas = [], spot = null, manual = null;
	if (data && typeof data === 'object') {
		var payloadNear = thejawnCompanionViewportNear(data.vw, data.vh, vw, vh);
		if (thejawnCompanionSpotValid(data.manual) && payloadNear && thejawnCompanionSpotFits(data.manual, vw, vh)) {
			manual = { left: Math.round(Number(data.manual.left)), top: Math.round(Number(data.manual.top)) };
		}
		if (Array.isArray(data.areas)) {
			for (var i = 0; i < data.areas.length; i++) {
				var area = thejawnCompanionAreaNormalize(data.areas[i], at, weekMs);
				if (area && thejawnCompanionAreaFits(area, vw, vh, data.vw, data.vh)) { areas.push(area); }
			}
		}
		if (thejawnCompanionSpotValid(data) && payloadNear && thejawnCompanionSpotFits(data, vw, vh)) {
			spot = { left: Math.round(Number(data.left)), top: Math.round(Number(data.top)) };
			if (!areas.length) {
				var legacy = thejawnCompanionAreaNormalize(
					{ left: spot.left, top: spot.top, vw: data.vw, vh: data.vh, count: 1, last: thejawnCompanionNum(data.last, at) },
					at, weekMs);
				if (legacy && thejawnCompanionAreaFits(legacy, vw, vh, data.vw, data.vh)) { areas.push(legacy); }
			}
		}
	}
	areas.sort(function (a, b) {
		var d = thejawnCompanionNum(b.count, 0) - thejawnCompanionNum(a.count, 0);
		return d !== 0 ? d : thejawnCompanionNum(b.last, 0) - thejawnCompanionNum(a.last, 0);
	});
	if (areas.length > thejawnCompanionAreaMax) { areas = areas.slice(0, thejawnCompanionAreaMax); }
	if (!spot && areas.length) { spot = { left: areas[0].left, top: areas[0].top }; }
	return { areas: areas, spot: spot, manual: manual };
}

function thejawnCompanionRememberArea(areas, spot, now, radius, max, weekMs, vw, vh) {
	var at = thejawnCompanionNum(now, Date.now());
	var list = [];
	if (Array.isArray(areas)) {
		for (var i = 0; i < areas.length; i++) {
			var area = thejawnCompanionAreaNormalize(areas[i], at, weekMs);
			if (area) { list.push(area); }
		}
	}
	if (!thejawnCompanionSpotValid(spot)) { return list; }
	var limit = Math.max(1, thejawnCompanionNum(radius, thejawnCompanionAreaRadius));
	var keep = Math.max(1, Math.round(thejawnCompanionNum(max, thejawnCompanionAreaMax)));
	var point = { left: Math.round(Number(spot.left)), top: Math.round(Number(spot.top)) };
	var best = -1, bestDistance = Infinity;
	for (var j = 0; j < list.length; j++) {
		var dx = list[j].left - point.left, dy = list[j].top - point.top;
		var distance = Math.sqrt(dx * dx + dy * dy);
		if (distance <= limit && distance < bestDistance) { best = j; bestDistance = distance; }
	}
	if (best >= 0) {
		list[best].left = point.left;
		list[best].top = point.top;
		list[best].drops.push(at);
		if (list[best].drops.length > thejawnCompanionDropsMax) {
			list[best].drops = list[best].drops.slice(list[best].drops.length - thejawnCompanionDropsMax);
		}
		list[best].count = list[best].drops.length;
		list[best].last = at;
		if (thejawnCompanionNum(vw, 0) > 0 && thejawnCompanionNum(vh, 0) > 0) {
			list[best].vw = thejawnCompanionNum(vw, 0);
			list[best].vh = thejawnCompanionNum(vh, 0);
		}
	}
	else {
		list.push({ left: point.left, top: point.top,
			vw: thejawnCompanionNum(vw, 0), vh: thejawnCompanionNum(vh, 0),
			drops: [at], count: 1, last: at });
	}
	list.sort(function (a, b) {
		var d = thejawnCompanionNum(b.count, 0) - thejawnCompanionNum(a.count, 0);
		return d !== 0 ? d : thejawnCompanionNum(b.last, 0) - thejawnCompanionNum(a.last, 0);
	});
	return list.slice(0, keep);
}

function thejawnCompanionAreaBest(areas) {
	if (!Array.isArray(areas) || !areas.length) { return null; }
	var best = null;
	for (var i = 0; i < areas.length; i++) {
		var a = areas[i];
		if (!thejawnCompanionSpotValid(a)) { continue; }
		if (!best
			|| thejawnCompanionNum(a.count, 0) > thejawnCompanionNum(best.count, 0)
			|| (thejawnCompanionNum(a.count, 0) === thejawnCompanionNum(best.count, 0)
				&& thejawnCompanionNum(a.last, 0) > thejawnCompanionNum(best.last, 0))) {
			best = a;
		}
	}
	return best ? { left: Math.round(Number(best.left)), top: Math.round(Number(best.top)) } : null;
}

/* The clamped point when he may stand there: no window and no hard control
   substantially over him (a graze of a bow's depth at an edge is tolerated,
   see thejawnCompanionBlocking). Text and pictures are soft, so they do not take the spot;
   the returned `soft` flag says it covers one (the caller prefers a clear spot
   but may fall back to this one). Null when the spot is hard-taken. */
function thejawnCompanionFreeSpot(spot, o) {
	o = o || {};
	if (!thejawnCompanionSpotValid(spot)) { return null; }
	var w = Math.max(0, thejawnCompanionNum(o.w, 72));
	var h = Math.max(0, thejawnCompanionNum(o.h, 86));
	var vw = Math.max(w, thejawnCompanionNum(o.vw, w));
	var vh = Math.max(h, thejawnCompanionNum(o.vh, h));
	var limit = Math.max(0, thejawnCompanionNum(o.limit, 0));
	var bar = Math.max(0, thejawnCompanionNum(o.bar, 0));
	var margin = Math.max(0, thejawnCompanionNum(o.margin, thejawnCompanionAvoidMargin));
	var controlMargin = Math.max(0, thejawnCompanionNum(o.controlMargin, thejawnCompanionControlMargin));
	var softMargin = Math.max(0, thejawnCompanionNum(o.softMargin, thejawnCompanionSoftMargin));
	var over = thejawnCompanionOverPx(o.over);
	var minLeft = -over.left, minTop = limit - over.top;
	var maxLeft = Math.max(minLeft, vw - w + over.right);
	var maxTop = Math.max(minTop, vh - h - bar + over.bottom);
	var left = thejawnNumClamp(Math.round(Number(spot.left)), minLeft, maxLeft);
	var top = thejawnNumClamp(Math.round(Number(spot.top)), minTop, maxTop);
	var box = thejawnCompanionBox(left, top, w, h);
	var windows = o.windows || [], controls = o.controls || [], soft = o.soft || [], i;
	for (i = 0; i < windows.length; i++) {
		if (thejawnCompanionBlocking(box, windows[i], margin)) { return null; }
	}
	for (i = 0; i < controls.length; i++) {
		if (thejawnCompanionBlocking(box, controls[i], controlMargin)) { return null; }
	}
	var softHit = false;
	for (i = 0; i < soft.length; i++) {
		if (thejawnCompanionOverlaps(box, soft[i], softMargin)) { softHit = true; break; }
	}
	return { left: left, top: top, soft: softHit };
}

/* The most-used usual spot that is clear now, for a return or a fresh load.
   A spot that covers text or a picture is only a fallback: the highest clear
   spot wins, and the highest soft one is used only when no clear one is free. */
function thejawnCompanionAreaHome(areas, o) {
	if (!Array.isArray(areas) || !areas.length) { return null; }
	o = o || {};
	var list = areas.slice().sort(function (a, b) {
		var d = thejawnCompanionNum(b.count, 0) - thejawnCompanionNum(a.count, 0);
		return d !== 0 ? d : thejawnCompanionNum(b.last, 0) - thejawnCompanionNum(a.last, 0);
	});
	var fallback = null;
	for (var i = 0; i < list.length; i++) {
		if (thejawnCompanionHinted(list[i], o.hint, o.now)) { continue; }
		var spot = thejawnCompanionFreeSpot(list[i], o);
		if (!spot) { continue; }
		if (!spot.soft) { return spot; }
		if (!fallback) { fallback = spot; }
	}
	return fallback;
}

/* The manual spot clamped to the glass, obstacles ignored: a person put
   him there, so a window, button or input covering that spot does not
   evict him from it. Only the glass (and the taskbar strip) clamps it. */
function thejawnCompanionClampedSpot(spot, o) {
	o = o || {};
	if (!thejawnCompanionSpotValid(spot)) { return null; }
	var w = Math.max(0, thejawnCompanionNum(o.w, 72));
	var h = Math.max(0, thejawnCompanionNum(o.h, 86));
	var vw = Math.max(w, thejawnCompanionNum(o.vw, w));
	var vh = Math.max(h, thejawnCompanionNum(o.vh, h));
	var limit = Math.max(0, thejawnCompanionNum(o.limit, 0));
	var bar = Math.max(0, thejawnCompanionNum(o.bar, 0));
	var over = thejawnCompanionOverPx(o.over);
	var minLeft = -over.left, minTop = limit - over.top;
	var maxLeft = Math.max(minLeft, vw - w + over.right);
	var maxTop = Math.max(minTop, vh - h - bar + over.bottom);
	return { left: thejawnNumClamp(Math.round(Number(spot.left)), minLeft, maxLeft),
		top: thejawnNumClamp(Math.round(Number(spot.top)), minTop, maxTop), soft: false };
}

/* True from pointerdown to pointerup/cancel: a press in flight (even one
   that has not crossed the drag threshold yet) is the person's to place,
   so no automatic pass may relocate him meanwhile. */
function thejawnCompanionHeld(el) {
	if (thejawnCompanionDragStartedAt) { return true; }
	var node = el && el.length ? el : thejawnCompanionEl();
	return !!(node && node.length && node.hasClass && node.hasClass('thejawn_companion_dragging'));
}

/* Where he should stand now. A manual drop holds even when a more-used spot
   is free, so preferred spots can drift as he is placed differently over the
   weeks. A drop on text or a picture holds too: it was the person's own
   choice, and it counts as a usual spot. A manual drop holds even when a
   window or a control covers it: the person put him there, and the avoid
   pass never evicts a manual spot (see thejawnCompanionAvoid). With no
   manual spot, the ranking takes over: most-used clear, then second, then
   third, then nothing (out of the way). */
function thejawnCompanionHomeTarget(manualSpot, areas, o) {
	o = o || {};
	var manual = (thejawnCompanionSpotValid(manualSpot)
		&& !thejawnCompanionHinted(manualSpot, o.hint, o.now))
		? thejawnCompanionClampedSpot(manualSpot, o) : null;
	if (manual) { return { spot: manual, manual: manual }; }
	var home = thejawnCompanionAreaHome(areas, o);
	if (home) { return { spot: home, manual: null }; }
	return { spot: manual, manual: null };
}

/* --- reading the room ------------------------------------------------------
   Two desktop behaviours live here, and both are pure enough to drive in a
   node sandbox: the eyes follow the pointer, and when a window covers him he
   steps aside. A spot is free when his box, grown by a small margin, touches
   no visible window. When the desktop has no free spot at all, the nearest
   window cell wins, so a covered desk does not make him wander. */

var thejawnCompanionAvoidStep = 24;
var thejawnCompanionAvoidMargin = 8;
var thejawnCompanionGazeScale = 1.4;
var thejawnCompanionGazeIdleMs = 2500;

/* The drag reaction is chosen from the pointer speed and how long the drag
   has lasted. The old hover annoyance is gone: a still hover no longer winds
   him up. Only a tickle (rapid movement over him) fills the chase meter, and
   the meter alone walks him up the mood ladder below. */
var THEJAWN_DRAG_RAGE_MS = 10000;
var THEJAWN_DRAG_MEDIUM = 0.25;
var THEJAWN_DRAG_FAST = 0.80;
var THEJAWN_FLING_QUICK_MS = 250;
var THEJAWN_FLING_QUICK_PX = 80;

/* Rapid pointer movement over him is a chase. A meter fills while the pointer
   is over him and moving fast, cools when it slows or wanders away, and at the
   top he slips off the edge of the glass. He peeks back from a corner; keep at
   him and he hides again and peeks from another corner, and once the pointer
   leaves him alone he makes his way slowly home. The numbers are the feel:
   about a second and a half of real back-and-forth fills the meter. */
var THEJAWN_CHASE_RAPID = 0.5;        /* px/ms counts as a chase */
var THEJAWN_CHASE_FULL_MS = 1500;     /* rapid movement over him to fill */
var THEJAWN_CHASE_COOL = 0.2;         /* heat lost per ms when not rapid */
var THEJAWN_HIDE_PEEK_MS = 900;       /* hidden this long, then a peek */
var THEJAWN_PEEK_PATIENCE_MS = 5000;  /* after the pointer next moves, go home */
var THEJAWN_RETURN_MS = 1600;         /* the slow way back */
var THEJAWN_PEEK_FRACTION = 0.3;      /* how much of him peeks out */
/* A tickle means "not here": his current spot is shunned for a while so the
   slow way home lands somewhere else rather than the place that annoyed him. */
var THEJAWN_HINT_MS = 300000;
var THEJAWN_HINT_RADIUS = 40;

/* True when a spot is the place a tickle just pushed him off, until the hint
   expires. Pure, so t/777 can drive it. */
function thejawnCompanionHinted(spot, hint, now, radius) {
	if (!spot || !hint || typeof spot !== 'object' || typeof hint !== 'object') { return false; }
	var at = thejawnCompanionNum(now, Date.now());
	var until = thejawnCompanionNum(hint.until, 0);
	if (until > 0 && at >= until) { return false; }
	var r = Math.max(0, thejawnCompanionNum(radius, THEJAWN_HINT_RADIUS));
	return Math.abs(thejawnCompanionNum(hint.left, 0) - thejawnCompanionNum(spot.left, 0)) <= r
		&& Math.abs(thejawnCompanionNum(hint.top, 0) - thejawnCompanionNum(spot.top, 0)) <= r;
}

function thejawnCompanionBox(left, top, w, h) {
	return { left: left, top: top, right: left + w, bottom: top + h };
}

function thejawnCompanionOverlaps(a, b, margin) {
	if (!a || !b) { return false; }
	var m = Math.max(0, thejawnCompanionNum(margin, 0));
	return a.left < b.right + m && a.right > b.left - m
		&& a.top < b.bottom + m && a.bottom > b.top - m;
}

/* How far box a reaches into box b (b grown by margin): the overlap's
   width and height, whichever is the smaller being the penetration depth
   from whichever edge he crossed. A companion standing in the very bottom
   corner with only her bow (the clear top of her rig) over the foot of the
   start-menu sheet penetrates it by a few pixels, however wide the sheet
   is; a companion half-swallowed by a window penetrates by half her size. */
function thejawnCompanionIntrusion(a, b, margin) {
	if (!a || !b) { return { w: 0, h: 0, area: 0 }; }
	var m = Math.max(0, thejawnCompanionNum(margin, 0));
	var w = Math.min(a.right, b.right + m) - Math.max(a.left, b.left - m);
	var h = Math.min(a.bottom, b.bottom + m) - Math.max(a.top, b.top - m);
	if (w <= 0 || h <= 0) { return { w: 0, h: 0, area: 0 }; }
	return { w: w, h: h, area: w * h };
}

/* Blocking is overlap with intent: he only steps aside when he is
   substantially into the element - past a bow's worth of graze. The
   threshold is the larger of 24px and a little over a third of his own
   smaller side, so a phone-sized companion tolerates a top-of-the-head
   overlap (a bow, a leaf sprout, a hat brim) over a sheet's foot or a
   window's edge, while anything covering a real part of him still sends
   him to another spot. This tolerance guards the two "am I covered?"
   decisions - whether his current spot is blocked and whether a usual
   spot may be stood on again. Candidate ranking in thejawnCompanionAvoidSpot
   stays strict, so a spot he moves TO still prefers fully clear cells.
   Soft text and pictures keep the strict read in their own checks; this
   tolerance is for windows and clickables. */
function thejawnCompanionBlocking(a, b, margin) {
	if (!a || !b || !thejawnCompanionOverlaps(a, b, margin)) { return false; }
	var cut = thejawnCompanionIntrusion(a, b, margin);
	var depth = Math.min(cut.w, cut.h);
	var ownW = Math.max(0, thejawnCompanionNum(a.right, 0) - thejawnCompanionNum(a.left, 0));
	var ownH = Math.max(0, thejawnCompanionNum(a.bottom, 0) - thejawnCompanionNum(a.top, 0));
	return depth > Math.max(24, Math.min(ownW, ownH) * 0.35);
}

/* The gap between two boxes: 0 when they touch or overlap. */
function thejawnCompanionGap(a, b) {
	if (!a || !b) { return 0; }
	var dx = Math.max(a.left - b.right, b.left - a.right, 0);
	var dy = Math.max(a.top - b.bottom, b.top - a.bottom, 0);
	return Math.sqrt(dx * dx + dy * dy);
}

/* Where to stand when a window, a clickable control or a used text field
   covers him. Four tiers, best first:

   1. fully clear: no window, no clickable control, no text or picture. Among
      them the nearest, then the most window clearance. (Ranking here is
      strict; the bow-depth graze tolerance in thejawnCompanionBlocking only
      decides whether where he already stands counts as covered at all.)
   2. soft: no window and no clickable control, but it covers text or a picture.
      Those are allowed when the desktop offers nothing clear.
   3. window: no clickable control, but a window still covers him. Standing on
      a window is a last resort; the nearest cell wins, so a covered desk does
      not make him wander.
   4. control: only when every cell touches something clickable; then the cell
      with the fewest clickable controls, then the nearest. He would rather be
      on a window than on a button, and never calls a clickable spot free.
      The start toggle counts far heavier than any other clickable here, so
      he is never put on the button that opened the menu he is dodging while
      any other cell exists.

   Always inside the same glass. */
function thejawnCompanionAvoidSpot(o) {
	o = o || {};
	var w = Math.max(0, thejawnCompanionNum(o.w, 72));
	var h = Math.max(0, thejawnCompanionNum(o.h, 86));
	var vw = Math.max(w, thejawnCompanionNum(o.vw, w));
	var vh = Math.max(h, thejawnCompanionNum(o.vh, h));
	var limit = Math.max(0, thejawnCompanionNum(o.limit, 0));
	var bar = Math.max(0, thejawnCompanionNum(o.bar, 0));
	var step = Math.max(8, thejawnCompanionNum(o.step, thejawnCompanionAvoidStep));
	var margin = Math.max(0, thejawnCompanionNum(o.margin, thejawnCompanionAvoidMargin));
	var controlMargin = Math.max(0, thejawnCompanionNum(o.controlMargin, thejawnCompanionControlMargin));
	var softMargin = Math.max(0, thejawnCompanionNum(o.softMargin, thejawnCompanionSoftMargin));
	var windows = o.windows || [];
	var controls = o.controls || [];
	var soft = o.soft || [];
	var pos = o.pos || {};
	var posLeft = thejawnCompanionNum(pos.left, vw - w);
	var posTop = thejawnCompanionNum(pos.top, vh - h - bar);
	var over = thejawnCompanionOverPx(o.over);
	var minLeft = -over.left, minTop = limit - over.top;
	var maxLeft = Math.max(minLeft, vw - w + over.right);
	var maxTop = Math.max(minTop, vh - h - bar + over.bottom);
	var bestFree = null, freeClear = -1, freeDist = Infinity;
	var bestSoft = null, softClear = -1, softDist = Infinity;
	var bestQuiet = null, quietClear = -1, quietDist = Infinity;
	var bestControl = null, controlHits = Infinity, controlDist = Infinity;
	for (var left = minLeft; left <= maxLeft + 0.5; left += step) {
		for (var top = minTop; top <= maxTop + 0.5; top += step) {
			var box = thejawnCompanionBox(left, top, w, h);
			var clear = Infinity, hitWindow = false, hitControl = false, hitSoft = false, controlCount = 0;
			for (var i = 0; i < windows.length; i++) {
				if (thejawnCompanionOverlaps(box, windows[i], margin)) { hitWindow = true; }
				var gap = thejawnCompanionGap(box, windows[i]);
				if (gap < clear) { clear = gap; }
			}
			for (var c = 0; c < controls.length; c++) {
				if (thejawnCompanionOverlaps(box, controls[c], controlMargin)) {
					hitControl = true;
					/* Standing on the start toggle would cover the very button
					   that opened what he is dodging (and the way back), so a
					   toggle counts far heavier than any other clickable: only
					   a desktop with literally nowhere else puts him there. */
					controlCount += controls[c].toggle ? 100 : 1;
				}
			}
			for (var s = 0; s < soft.length; s++) {
				if (thejawnCompanionOverlaps(box, soft[s], softMargin)) { hitSoft = true; break; }
			}
			if (!isFinite(clear)) { clear = 0; }
			var dist = Math.sqrt((left - posLeft) * (left - posLeft) + (top - posTop) * (top - posTop));
			if (!hitWindow && !hitControl && !hitSoft
				&& (dist < freeDist - 0.01 || (Math.abs(dist - freeDist) <= 0.01 && clear > freeClear))) {
				freeClear = clear; freeDist = dist;
				bestFree = { left: left, top: top, free: true, soft: false, clearance: clear, distance: dist };
			}
			if (!hitWindow && !hitControl
				&& (dist < softDist - 0.01 || (Math.abs(dist - softDist) <= 0.01 && clear > softClear))) {
				softClear = clear; softDist = dist;
				bestSoft = { left: left, top: top, free: false, soft: true, clearance: clear, distance: dist };
			}
			if (!hitControl
				&& (clear > quietClear + 0.01
					|| (Math.abs(clear - quietClear) <= 0.01 && dist < quietDist))) {
				quietClear = clear; quietDist = dist;
				bestQuiet = { left: left, top: top, free: false, soft: hitSoft, clearance: clear, distance: dist };
			}
			if (hitControl
				&& (controlCount < controlHits
					|| (controlCount === controlHits && dist < controlDist))) {
				controlHits = controlCount; controlDist = dist;
				bestControl = { left: left, top: top, free: false, control: true, clearance: clear, distance: dist };
			}
		}
	}
	if (bestFree) { return bestFree; }
	if (bestSoft) { return bestSoft; }
	if (bestQuiet) { return bestQuiet; }
	if (bestControl) { return bestControl; }
	return { left: thejawnNumClamp(posLeft, minLeft, maxLeft), top: thejawnNumClamp(posTop, minTop, maxTop), free: false };
}

/* The landing for one step out of the way, looked at before he moves. A fully
   clear usual spot is where he would settle anyway (he goes home whenever one
   is clear), so going straight there keeps a single obstruction to a single
   move. A clear cell anywhere is next; a usual spot that only covers text or a
   picture still beats an arbitrary fallback. Pure, so t/777 drives it. */
function thejawnCompanionStepSpot(home, avoid) {
	if (home && !home.soft) { return home; }
	if (avoid && avoid.free) { return avoid; }
	return home || avoid || null;
}

/* The gaze vector from his face to a pointer, in the rig's -1..1 range.
   Normalised against a local span, not half the glass: a pointer just below
   him used to move the pupil by a fraction of a pixel and read as a straight
   stare, so he never seemed to look down. */
function thejawnCompanionGaze(rect, px, py, vw, vh) {
	rect = rect || {};
	var cx = thejawnCompanionNum(rect.left, 0) + thejawnCompanionNum(rect.width, 0) / 2;
	var cy = thejawnCompanionNum(rect.top, 0) + thejawnCompanionNum(rect.height, 0) / 2;
	var spanX = Math.max(140, Math.min(thejawnCompanionNum(vw, 0) * 0.22, 380));
	var spanY = Math.max(90, Math.min(thejawnCompanionNum(vh, 0) * 0.14, 240));
	return {
		x: thejawnNumClamp((thejawnCompanionNum(px, cx) - cx) / spanX * thejawnCompanionGazeScale, -1, 1),
		y: thejawnNumClamp((thejawnCompanionNum(py, cy) - cy) / spanY * thejawnCompanionGazeScale, -1, 1)
	};
}

/* The tickle mood ladder: a fifth of the chase meter reads perturbed, half
   reads annoyed, four-fifths reads raging with the arms going, and full sends
   him off the edge. Pure, so t/777 drives every step. */
function thejawnCompanionChaseMoodFor(heat, full) {
	var h = Math.max(0, thejawnCompanionNum(heat, 0));
	var f = Math.max(1, thejawnCompanionNum(full, THEJAWN_CHASE_FULL_MS));
	var ratio = h / f;
	if (ratio >= 0.8) { return 'raging'; }
	if (ratio >= 0.5) { return 'annoyed'; }
	if (ratio >= 0.2) { return 'perturbed'; }
	return '';
}

/* One chase sample: the pointer's speed and whether it is over him. While it
   is over him and moving at least `rapid` px/ms the meter fills by the elapsed
   time; otherwise it cools. Full means he has had enough. Pure, so t/777 can
   drive it with made-up samples. */
function thejawnCompanionChaseStep(state, sample, o) {
	state = state || {};
	sample = sample || {};
	o = o || {};
	var now = thejawnCompanionNum(sample.now, 0);
	var at = thejawnCompanionNum(state.at, 0);
	/* No previous sample means no elapsed time: the first fast move over him
	   starts the clock rather than filling the meter with the whole page age. */
	var dt = at > 0 ? Math.max(0, now - at) : 0;
	var heat = Math.max(0, thejawnCompanionNum(state.heat, 0));
	var rapid = Math.max(0, thejawnCompanionNum(o.rapid, THEJAWN_CHASE_RAPID));
	var full = Math.max(1, thejawnCompanionNum(o.full, THEJAWN_CHASE_FULL_MS));
	var cool = Math.max(0, thejawnCompanionNum(o.cool, THEJAWN_CHASE_COOL));
	var speed = Math.max(0, thejawnCompanionNum(sample.speed, 0));
	if (sample.over && speed >= rapid) { heat += dt; }
	else { heat -= dt * cool; }
	heat = thejawnNumClamp(heat, 0, full);
	return { heat: heat, at: now, hide: heat >= full };
}

/* A peek's return waits for a real pointer move: a still pointer can hold him
   at the corner as long as it likes. The first move arms the patience timer
   once; later movement does not restart it. Pure, so t/777 drives every case. */
function thejawnCompanionPeekWait(prev, moved, patience) {
	var state = prev || {};
	if (state.moved || !moved) { return { moved: !!state.moved, wait: 0 }; }
	return { moved: true, wait: Math.max(0, thejawnCompanionNum(patience, THEJAWN_PEEK_PATIENCE_MS)) };
}

/* The next corner to peek from: any of the four but the one he just used. */
function thejawnCompanionPeekCorner(exclude, count, roll) {
	var n = Math.max(1, Math.round(thejawnCompanionNum(count, 4)));
	var skip = Math.round(thejawnCompanionNum(exclude, -1));
	var allowed = [];
	for (var i = 0; i < n; i++) { if (i !== skip) { allowed.push(i); } }
	if (!allowed.length) { return 0; }
	var r = thejawnCompanionNum(roll, Math.random());
	r = ((r % 1) + 1) % 1;
	return allowed[Math.min(allowed.length - 1, Math.floor(r * allowed.length))];
}

/* Where a corner puts him. `showW`/`showH` are the pixels of him left visible:
   zero hides him completely past that edge, a small number leaves a corner of
   his face peeking back onto the glass. Corners are 0 top-left, 1 top-right,
   2 bottom-left, 3 bottom-right. Pure. */
function thejawnCompanionCornerSpot(corner, w, h, vw, vh, limit, bar, showW, showH) {
	var width = Math.max(0, thejawnCompanionNum(w, 72));
	var height = Math.max(0, thejawnCompanionNum(h, 86));
	var glassW = Math.max(width, thejawnCompanionNum(vw, width));
	var glassH = Math.max(height, thejawnCompanionNum(vh, height));
	var topEdge = Math.max(0, thejawnCompanionNum(limit, 0));
	var bottomEdge = Math.max(topEdge, glassH - Math.max(0, thejawnCompanionNum(bar, 0)));
	var sw = thejawnNumClamp(thejawnCompanionNum(showW, 0), 0, width);
	var sh = thejawnNumClamp(thejawnCompanionNum(showH, 0), 0, height);
	var c = ((Math.round(thejawnCompanionNum(corner, 0)) % 4) + 4) % 4;
	var left, top;
	/* A peek keeps its sliver on the visible side of the taskbar; a full hide
	   goes past the real edge of the glass, since he draws above the bar. */
	if (c === 0) { left = -width + sw; top = sh > 0 ? topEdge - height + sh : -height; }
	else if (c === 1) { left = glassW - sw; top = sh > 0 ? topEdge - height + sh : -height; }
	else if (c === 2) { left = -width + sw; top = sh > 0 ? bottomEdge - sh : glassH; }
	else { left = glassW - sw; top = sh > 0 ? bottomEdge - sh : glassH; }
	return { left: Math.round(left), top: Math.round(top) };
}

/* --- the circled-area gesture ---------------------------------------------
   While he is dragged, the pointer trail is watched for a circle: the
   cumulative heading change (the path's turning) is the sweep. At 90
   degrees of sweep the gesture is a circle being drawn, and the fitted
   circle starts to be drawn on the glass; at 330 degrees net sweep the
   circle is complete and the area inside its bounding box is what he looks
   at. Samples closer than a few pixels are dropped, so a shaky hand does
   not inflate the sweep. Pure, so t/777 drives it in a node sandbox. */
var THEJAWN_CIRCLE_START_DEG = 90;
var THEJAWN_CIRCLE_COMPLETE_DEG = 330;
/* Closing the loop counts too: a coarse trail undershoots the heading
   sweep, so returning near the start after this much sweep completes it. */
var THEJAWN_CIRCLE_CLOSE_DEG = 270;
/* Backtracking cancels: once green, unwinding this much sweep against the
   peak turns the circle yellow again and the release is a plain drop. */
var THEJAWN_CIRCLE_CANCEL_DEG = 45;
var THEJAWN_CIRCLE_MIN_STEP = 4;
/* A circle worth reading needs room for text: both box sides at least
   this many pixels. Below it the gesture stays a plain drag. */
var THEJAWN_CIRCLE_MIN_SPAN = 100;

function thejawnCompanionCircleNew(stepPx) {
	return { points: [], sweep: 0, lastHeading: null, started: false, complete: false,
		dir: 0, peak: 0, cancelled: false, shape: null,
		step: Math.max(1, thejawnCompanionNum(stepPx, THEJAWN_CIRCLE_MIN_STEP)) };
}

function thejawnCompanionCircleBox(state) {
	var pts = (state && state.points) || [];
	if (!pts.length) { return null; }
	var minX = pts[0].x, maxX = pts[0].x, minY = pts[0].y, maxY = pts[0].y;
	for (var i = 1; i < pts.length; i++) {
		if (pts[i].x < minX) { minX = pts[i].x; }
		if (pts[i].x > maxX) { maxX = pts[i].x; }
		if (pts[i].y < minY) { minY = pts[i].y; }
		if (pts[i].y > maxY) { maxY = pts[i].y; }
	}
	return { left: minX, top: minY, right: maxX, bottom: maxY,
		w: maxX - minX, h: maxY - minY };
}

function thejawnCompanionCircleAdd(state, x, y) {
	if (!state) { return state; }
	var px = thejawnCompanionNum(x, NaN), py = thejawnCompanionNum(y, NaN);
	if (!isFinite(px) || !isFinite(py)) { return state; }
	var pts = state.points;
	if (pts.length) {
		var last = pts[pts.length - 1];
		var dx0 = px - last.x, dy0 = py - last.y;
		if (Math.sqrt(dx0 * dx0 + dy0 * dy0) < state.step) { return state; }
		var heading = Math.atan2(dy0, dx0);
		if (state.lastHeading !== null && state.lastHeading !== undefined) {
			var d = heading - state.lastHeading;
			while (d > Math.PI) { d -= 2 * Math.PI; }
			while (d < -Math.PI) { d += 2 * Math.PI; }
			state.sweep += d * 180 / Math.PI;
		}
		state.lastHeading = heading;
	}
	pts.push({ x: px, y: py });
	var box = thejawnCompanionCircleBox(state);
	var span = box ? Math.max(box.w, box.h) : 0;
	if (Math.abs(state.sweep) >= THEJAWN_CIRCLE_START_DEG && span >= THEJAWN_CIRCLE_MIN_SPAN) {
		state.started = true;
	}
	if (state.started) {
		if (!state.dir) { state.dir = state.sweep >= 0 ? 1 : -1; }
		var signedSweep = state.sweep * state.dir;
		if (signedSweep > state.peak) { state.peak = signedSweep; }
		if (state.complete && state.peak - signedSweep >= THEJAWN_CIRCLE_CANCEL_DEG) {
			state.complete = false; state.cancelled = true;
		}
	}
	if (state.started && !state.cancelled && box && box.w >= THEJAWN_CIRCLE_MIN_SPAN && box.h >= THEJAWN_CIRCLE_MIN_SPAN) {
		var sweep = Math.abs(state.sweep);
		var first = pts[0];
		var closeDx = px - first.x, closeDy = py - first.y;
		var closed = sweep >= THEJAWN_CIRCLE_CLOSE_DEG - 5
			&& Math.sqrt(closeDx * closeDx + closeDy * closeDy)
				<= Math.max(30, Math.min(box.w, box.h) * 0.25);
		if (sweep >= THEJAWN_CIRCLE_COMPLETE_DEG || closed) {
			state.complete = true;
			state.shape = thejawnCompanionShapeClassify(pts);
		}
	}
	return state;
}

/* What closed shape the trail drew: 'circle', 'ellipse', 'square' or
   'rectangle', or null when the trail carries no closed shape yet. Each
   point's mean distance to the ideal rectangle perimeter (the box edges)
   is set against its mean distance to the ideal ellipse through the box
   centre, and the closer ideal wins: a hand-drawn rectangle wobbles off
   its edges by a few percent and rounds its corners, yet still sits far
   closer to the rectangle than to any ellipse, and a wobbly circle the
   reverse. Aspect then splits circle/ellipse and square/rectangle.
   Pure, so t/777 drives it. */
function thejawnCompanionShapeClassify(points) {
	var pts = points || [];
	if (pts.length < 12) { return null; }
	var box = thejawnCompanionCircleBox({ points: pts });
	if (!box || box.w < 1 || box.h < 1) { return null; }
	var cx = (box.left + box.right) / 2, cy = (box.top + box.bottom) / 2;
	var rx = box.w / 2, ry = box.h / 2;
	var edges = [
		[box.left, box.top, box.right, box.top],
		[box.right, box.top, box.right, box.bottom],
		[box.right, box.bottom, box.left, box.bottom],
		[box.left, box.bottom, box.left, box.top]
	];
	var dRect = 0, dEllipse = 0;
	for (var i = 0; i < pts.length; i++) {
		var px = pts[i].x, py = pts[i].y;
		var best = Infinity;
		for (var e = 0; e < edges.length; e++) {
			var ax = edges[e][0], ay = edges[e][1];
			var bx = edges[e][2] - ax, by = edges[e][3] - ay;
			var lenSq = bx * bx + by * by;
			var t = lenSq > 0 ? ((px - ax) * bx + (py - ay) * by) / lenSq : 0;
			t = Math.max(0, Math.min(1, t));
			var ex = px - (ax + t * bx), ey = py - (ay + t * by);
			var d = Math.sqrt(ex * ex + ey * ey);
			if (d < best) { best = d; }
		}
		dRect += best;
		var nx = (px - cx) / rx, ny = (py - cy) / ry;
		var s = Math.sqrt(nx * nx + ny * ny);
		if (s > 1e-9) {
			var dx = px - cx, dy = py - cy;
			var bx2 = cx + dx / s, by2 = cy + dy / s;
			dEllipse += Math.sqrt((px - bx2) * (px - bx2) + (py - by2) * (py - by2));
		}
	}
	dRect /= pts.length;
	dEllipse /= pts.length;
	var aspect = box.w / box.h;
	var squareish = (aspect >= 0.82 && aspect <= 1.22);
	if (dRect <= dEllipse) {
		return squareish ? 'square' : 'rectangle';
	}
	return squareish ? 'circle' : 'ellipse';
}

/* Algebraic (Kasa) circle fit over the trail points: centre and radius of
   the circle being drawn, or null when the trail does not carry one yet. */
function thejawnCompanionCircleFit(points) {
	var pts = points || [];
	var n = pts.length;
	if (n < 8) { return null; }
	var sx = 0, sy = 0, sxx = 0, syy = 0, sxy = 0, sz = 0, sxz = 0, syz = 0, i;
	for (i = 0; i < n; i++) {
		var x = pts[i].x, y = pts[i].y, z = x * x + y * y;
		sx += x; sy += y; sxx += x * x; syy += y * y; sxy += x * y;
		sz += z; sxz += x * z; syz += y * z;
	}
	var a = [
		[sxx, sxy, sx, sxz],
		[sxy, syy, sy, syz],
		[sx, sy, n, sz]
	];
	for (i = 0; i < 3; i++) {
		var piv = i;
		for (var r = i + 1; r < 3; r++) { if (Math.abs(a[r][i]) > Math.abs(a[piv][i])) { piv = r; } }
		if (Math.abs(a[piv][i]) < 1e-9) { return null; }
		if (piv !== i) { var t = a[i]; a[i] = a[piv]; a[piv] = t; }
		var div = a[i][i];
		for (var j = i; j < 4; j++) { a[i][j] /= div; }
		for (var r2 = 0; r2 < 3; r2++) {
			if (r2 === i) { continue; }
			var f = a[r2][i];
			for (var j2 = i; j2 < 4; j2++) { a[r2][j2] -= f * a[i][j2]; }
		}
	}
	var cx = a[0][3] / 2, cy = a[1][3] / 2;
	var radSq = a[2][3] + (a[0][3] * a[0][3] + a[1][3] * a[1][3]) / 4;
	if (!(radSq > 0) || !isFinite(cx) || !isFinite(cy)) { return null; }
	return { cx: cx, cy: cy, r: Math.sqrt(radSq) };
}

/* What a drag does to him: happy when slow, dizzy at a medium pace, sick at
   speed, and raging once it has lasted ten seconds. Pure. */
function thejawnCompanionDragReaction(speed, held) {
	var pxPerMs = thejawnCompanionNum(speed, 0);
	var ms = thejawnCompanionNum(held, 0);
	if (ms >= THEJAWN_DRAG_RAGE_MS) { return 'rage'; }
	if (pxPerMs >= THEJAWN_DRAG_FAST) { return 'puke'; }
	if (pxPerMs >= THEJAWN_DRAG_MEDIUM) { return 'dizzy'; }
	return 'happy';
}

/* True once the pointer has been still long enough that he should stop
   following it and look straight back at the person. */
function thejawnCompanionGazeIdle(nowMs, lastMs, idleMs) {
	var now = thejawnCompanionNum(nowMs, 0);
	var last = thejawnCompanionNum(lastMs, 0);
	if (!now || !last) { return false; }
	return now - last >= Math.max(0, thejawnCompanionNum(idleMs, thejawnCompanionGazeIdleMs));
}

/* His greeting, in his own voice: a short, conversational opener. The day's
   rotation through the agenda may follow as what he is up to, but the words no
   longer introduce him or explain what he is — the face and the surface already
   say that — and the old drag instruction is gone. Deterministic for a fixed
   state, and pure: a test drives it in a node sandbox. */
/* A greeting word goes through the page translator when there is one; the
   node sandbox that drives this pure helper has none and gets the English. */
function thejawnGreetingWord(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function thejawnGreetingLine(state) {
	state = state || {};
	var agenda = [];
	if (typeof Array !== 'undefined' && Array.isArray && Array.isArray(state.agenda)) {
		for (var i = 0; i < state.agenda.length; i++) {
			var line = String(state.agenda[i] == null ? '' : state.agenda[i]).replace(/^\s+|\s+$/g, '');
			if (line) { agenda.push(line); }
		}
	}
	var seed = thejawnCompanionNum(state.daySeed, 0);
	var doing = agenda.length ? agenda[Math.abs(Math.floor(seed)) % agenda.length] : '';
	var hour = thejawnCompanionNum(state.hour, 12);
	var mood = String(state.mood || 'calm').toLowerCase();
	var text;
	if (mood === 'tired' || hour < 5) { text = thejawnGreetingWord('Hey.'); }
	else if (hour < 12) { text = thejawnGreetingWord('Morning!'); }
	else if (hour < 18) { text = thejawnGreetingWord('Hey there.'); }
	else { text = thejawnGreetingWord('Evening!'); }
	if (doing) {
		text += ' ' + doing.charAt(0).toUpperCase() + doing.slice(1);
		if (!/[.!?]$/.test(doing)) { text += '.'; }
	}
	return text;
}

/* Canned openers for the moment the bubble is opened by hand. Opening the
   bubble shows one of these at once, locally: no fetch, no model call, no
   waiting on the initiative tick's line. A real pending notice still
   arrives through the bubble poll and replaces the greeting. The server owns
   the pools (`Voice.pm` voice_companion_greetings) and the last reading is
   cached here; the object below is the pre-fetch fallback and t/1631 keeps
   it in step. */
var THEJAWN_GREETINGS = {
	tired: ['Hey.', 'Hey. Quiet out.', 'Hey. Still here.'],
	morning: ['Morning!', 'Morning. Good to see you.', 'Morning! What are we doing today?', 'Hey, morning.'],
	day: ['Hey there.', 'Hey. What is on your mind?', 'Hello!', 'Hey there. I am here.', 'Hi - what is on your mind?'],
	evening: ['Evening!', 'Evening. Good to see you.', 'Hey, evening.']
};
var thejawnCompanionGreetings = null;
var thejawnCompanionSizes = null;
var thejawnCompanionSizesMobile = null;
var thejawnGreetingOpenCount = 0;
var thejawnGreetingLastPick = '';

/* Adopt the server's companion spec (`/manager/sound/wake`): the greeting
   pools, the wardrobe order and the six size boxes. Each stays local until
   the first reading lands, so a tap still greets without a fetch. */
function thejawnCompanionAdoptSpec(reading) {
	if (!reading || typeof reading !== 'object') { return false; }
	var changed = false;
	if (reading.greetings && typeof reading.greetings === 'object') {
		thejawnCompanionGreetings = reading.greetings;
		changed = true;
	}
	if (reading.outfits && typeof thejawnFaceSetOutfits === 'function'
			&& thejawnFaceSetOutfits(reading.outfits)) {
		changed = true;
	}
	if (reading.sizes && typeof reading.sizes === 'object') {
		thejawnCompanionSizes = reading.sizes;
		changed = true;
	}
	if (reading.sizes_mobile && typeof reading.sizes_mobile === 'object') {
		thejawnCompanionSizesMobile = reading.sizes_mobile;
		changed = true;
	}
	return changed;
}

function thejawnCompanionGreetingPools() {
	return (thejawnCompanionGreetings && typeof thejawnCompanionGreetings === 'object')
		? thejawnCompanionGreetings : THEJAWN_GREETINGS;
}

function thejawnGreetingPick(state) {
	state = state || {};
	var pools = thejawnCompanionGreetingPools();
	var hour = thejawnCompanionNum(state.hour, new Date().getHours());
	var mood = String(state.mood || 'calm').toLowerCase();
	var pool = (mood === 'tired' || hour < 5) ? pools.tired
		: hour < 12 ? pools.morning
		: hour < 18 ? pools.day
		: pools.evening;
	if (!pool || typeof pool.length !== 'number' || !pool.length) {
		return thejawnGreetingLine(state);
	}
	thejawnGreetingOpenCount += 1;
	var seed = Math.abs(Math.floor(thejawnCompanionNum(state.daySeed, 0)))
		+ Math.floor(hour) + thejawnGreetingOpenCount;
	var text = pool[seed % pool.length];
	if (text === thejawnGreetingLastPick && pool.length > 1) {
		text = pool[(seed + 1) % pool.length];
	}
	thejawnGreetingLastPick = text;
	return thejawnGreetingWord(text);
}

/* How big he is drawn, chosen in Health's Guide pill (per-machine
   health/thejawn_companion_size). Heights keep the rig's 200:240 shape. A
   phone's sizes are one step down, so Medium is the old Small. */
var THEJAWN_COMPANION_SIZES = {
	small: [56, 67],
	medium: [72, 86],
	large: [96, 115],
	xl: [128, 154],
	gigantic: [192, 230],
	humungous: [256, 307]
};

var THEJAWN_COMPANION_SIZES_COMPACT = {
	small: [44, 53],
	medium: [56, 67],
	large: [72, 86],
	xl: [96, 115],
	gigantic: [128, 154],
	humungous: [160, 192]
};

function thejawnCompanionSizePx(size, compact) {
	var key = String(size || 'medium').toLowerCase();
	var table = compact
		? (thejawnCompanionSizesMobile || THEJAWN_COMPANION_SIZES_COMPACT)
		: (thejawnCompanionSizes || THEJAWN_COMPANION_SIZES);
	var dims = table[key] || table.medium;
	return { w: dims[0], h: dims[1] };
}

/* A stored size is a closed set, the Guide pill's six; anything else is
   Medium. The labels are that pill's, so the menu and the pill read alike. */
var THEJAWN_COMPANION_SIZE_LABELS = {
	small: 'Small',
	medium: 'Medium',
	large: 'Large',
	xl: 'Extra large',
	gigantic: 'Gigantic',
	humungous: 'Humungous'
};

function thejawnCompanionSizeName(value) {
	var name = String(value || '').toLowerCase();
	return THEJAWN_COMPANION_SIZE_LABELS.hasOwnProperty(name) ? name : 'medium';
}

function thejawnCompanionSizeLabel(value) {
	return THEJAWN_COMPANION_SIZE_LABELS[thejawnCompanionSizeName(value)];
}

function thejawnCompanionSizeNow(el) {
	return thejawnCompanionSizeName(el && el.length ? el.attr('data-size') : '');
}

/* A bubble is current for a day from when the tick wrote it; older lines
   are history, not something to say now. Pure, like the clamp helpers. */
function thejawnBubbleFresh(bubble, nowMs) {
	if (!bubble || typeof bubble !== 'object') { return false; }
	var ts = Number(bubble.ts);
	var now = thejawnCompanionNum(nowMs, 0);
	if (!isFinite(ts) || !now) { return false; }
	/* A notice carries its own expiry; past it the words are history. */
	if (bubble.until !== undefined && bubble.until !== null && String(bubble.until).length) {
		var until = Number(bubble.until);
		if (isFinite(until) && until < now) { return false; }
	}
	return ts >= now - 86400000 && ts <= now + 60000;
}

/* Where the bubble hangs: the nearest side of his face that is fully inside
   the glass and, of those, the one that covers the fewest clickable controls
   (then the fewest windows). Beside him first - right, then left - then above,
   then below. `left`/`top` are relative to his own box; `arrowX`/`arrowY` are
   relative to the bubble. Pure: face, glass, bubble and obstacle boxes in. */
function thejawnBubblePlacement(face, vw, vh, bubbleW, bubbleH, controls, windows) {
	face = face || {};
	var faceLeft = thejawnCompanionNum(face.left, 0);
	var faceTop = thejawnCompanionNum(face.top, 0);
	var faceW = Math.max(0, thejawnCompanionNum(face.w, 72));
	var faceH = Math.max(0, thejawnCompanionNum(face.h, 86));
	var bw = Math.max(0, thejawnCompanionNum(bubbleW, 240));
	var bh = Math.max(0, thejawnCompanionNum(bubbleH, 110));
	var glassW = Math.max(bw, thejawnCompanionNum(vw, faceLeft + faceW + bw + 16));
	var glassH = Math.max(bh, thejawnCompanionNum(vh, faceTop + faceH + bh + 16));
	var margin = 8, gap = 12;
	var maxLeft = Math.max(margin, glassW - bw - margin);
	var maxTop = Math.max(margin, glassH - bh - margin);
	var controlBoxes = Array.isArray(controls) ? controls : [];
	var windowBoxes = Array.isArray(windows) ? windows : [];

	function overlapArea(box, rect, pad) {
		if (!rect) { return 0; }
		var m = Math.max(0, thejawnCompanionNum(pad, 0));
		var left = Math.max(box.left, thejawnCompanionNum(rect.left, 0) - m);
		var top = Math.max(box.top, thejawnCompanionNum(rect.top, 0) - m);
		var right = Math.min(box.right, thejawnCompanionNum(rect.right, 0) + m);
		var bottom = Math.min(box.bottom, thejawnCompanionNum(rect.bottom, 0) + m);
		return (right > left && bottom > top) ? (right - left) * (bottom - top) : 0;
	}
	function covered(list, box, pad) {
		var total = 0;
		for (var i = 0; i < list.length; i++) { total += overlapArea(box, list[i], pad); }
		return total;
	}

	var options = [
		{ side: 'right', rank: 0, left: faceLeft + faceW + gap, top: faceTop + faceH / 2 - bh / 2,
			fits: (faceLeft + faceW + gap + bw) <= (glassW - margin) },
		{ side: 'left', rank: 1, left: faceLeft - bw - gap, top: faceTop + faceH / 2 - bh / 2,
			fits: (faceLeft - bw - gap) >= margin },
		{ side: 'above', rank: 2, left: faceLeft + faceW / 2 - bw / 2, top: faceTop - bh - gap,
			fits: (faceTop - bh - gap) >= margin },
		{ side: 'below', rank: 3, left: faceLeft + faceW / 2 - bw / 2, top: faceTop + faceH + gap,
			fits: (faceTop + faceH + gap + bh) <= (glassH - margin) }
	];
	function better(a, b) {
		if (a.fits !== b.fits) { return a.fits; }
		if (a.controlArea !== b.controlArea) { return a.controlArea < b.controlArea; }
		if (a.windowArea !== b.windowArea) { return a.windowArea < b.windowArea; }
		return a.rank < b.rank;
	}
	var best = null;
	for (var i = 0; i < options.length; i++) {
		var c = options[i];
		c.left = thejawnNumClamp(c.left, margin, maxLeft);
		c.top = thejawnNumClamp(c.top, margin, maxTop);
		c.box = { left: c.left, top: c.top, right: c.left + bw, bottom: c.top + bh };
		c.controlArea = covered(controlBoxes, c.box, 4);
		c.windowArea = covered(windowBoxes, c.box, 0);
		if (!best || better(c, best)) { best = c; }
	}
	if (!best) {
		return { left: 0, top: 0, below: false, side: 'above', arrowX: bw / 2, arrowY: bh / 2 };
	}
	var absLeft = faceLeft + best.left, absTop = faceTop + best.top;
	var minX = Math.min(18, bw / 2), maxX = Math.max(minX, bw - 18);
	var minY = Math.min(18, bh / 2), maxY = Math.max(minY, bh - 18);
	/* The side tail leaves from the mouth, not the middle of the body, so it
	   reads as the character speaking. */
	var mouthY = faceTop + faceH * 0.62;
	return {
		left: Math.round(best.left - faceLeft),
		top: Math.round(best.top - faceTop),
		below: best.side === 'below',
		side: best.side,
		arrowX: Math.round(thejawnNumClamp(faceLeft + faceW / 2 - absLeft, minX, maxX)),
		arrowY: Math.round(thejawnNumClamp(mouthY - absTop, minY, maxY))
	};
}

/* The calendar day number the outfit rotation and the agenda rotation share. */
function thejawnDayIndex(date) {
	var d = (date instanceof Date) ? date : new Date();
	return Math.floor(Date.UTC(d.getFullYear(), d.getMonth(), d.getDate()) / 86400000);
}

function thejawnCompanionEl() {
	return $('#thejawn_companion');
}

/* A stored status is a closed set; a missing or hand-made value is Active. */
function thejawnCompanionStatusName(value) {
	var name = String(value || '').toLowerCase();
	return THEJAWN_COMPANION_STATUSES.indexOf(name) >= 0 ? name : 'active';
}

function thejawnCompanionStatus() {
	var el = thejawnCompanionEl();
	return thejawnCompanionStatusName(el.length ? el.attr('data-status') : 'active');
}

/* The glass the person can actually see: the visual viewport when the browser
   exposes one, so a phone's soft keyboard shortens the room he (and his bubble)
   must stay inside, and a pinch-zoom offset still leaves him reachable. */
function thejawnCompanionVisualViewport() {
	var vv = (typeof window !== 'undefined' && window.visualViewport) ? window.visualViewport : null;
	var fallbackW = (typeof window !== 'undefined' && window.innerWidth) ? window.innerWidth : $(window).width();
	var fallbackH = (typeof window !== 'undefined' && window.innerHeight) ? window.innerHeight : $(window).height();
	if (vv && vv.width && vv.height) {
		return {
			w: Math.max(1, vv.width),
			h: Math.max(1, vv.height),
			top: thejawnCompanionNum(vv.offsetTop, 0),
			left: thejawnCompanionNum(vv.offsetLeft, 0)
		};
	}
	return { w: Math.max(1, fallbackW), h: Math.max(1, fallbackH), top: 0, left: 0 };
}

/* The rig's transparent padding for `el`'s character, in pixels: fractions
   (left,top,right,bottom) of the box from data-frame-inset, scaled by the
   box. Absent or malformed is all-zero, the old box clamp. Pure, so t/777
   drives it. */
function thejawnCompanionFrameOver(attr, w, h) {
	var parts = String(attr || '').split(',');
	var frac = function (i) {
		var n = thejawnCompanionNum(parts[i], 0);
		return (n >= 0 && n <= 0.5) ? n : 0;
	};
	var width = Math.max(0, thejawnCompanionNum(w, 0));
	var height = Math.max(0, thejawnCompanionNum(h, 0));
	return {
		left: Math.round(frac(0) * width), top: Math.round(frac(1) * height),
		right: Math.round(frac(2) * width), bottom: Math.round(frac(3) * height)
	};
}

function thejawnCompanionGlass(el) {
	/* He is a desktop character, not a floating panel: the glass is the whole
	   visual viewport, so he can be dragged to either edge of the screen. The
	   glass is measured from the visual viewport's own origin: when the page
	   is scrolled (or a soft keyboard has panned it) the visible band starts
	   at offsetTop, and clamping into a box that starts at 0 would leave him
	   floating a viewport-offset too high, with empty glass below him. The
	   height therefore runs from the layout origin to the band's foot, and
	   the ceiling (`limit`) is the band's top.

	   The taskbar is furniture he must not cover. A phone's crowded bar carries
	   the search box and the notification and clock widgets, and landing on it
	   hid them; the edge it stands on reserves its own strip, so no clamp or
	   pick can put him there. */
	var view = thejawnCompanionVisualViewport();
	var edge = thejawnCompanionTaskbarEdge();
	var gw = el.outerWidth() || 72;
	var gh = el.outerHeight() || 86;
	return {
		w: gw,
		h: gh,
		vw: view.w + view.left,
		vh: view.h + view.top,
		limit: Math.max(view.top, edge.top),
		bar: Math.max(0, edge.bottom),
		over: thejawnCompanionFrameOver(el.attr('data-frame-inset'), gw, gh)
	};
}

/* The strip the primary taskbar owns at the edge it stands on: `top` is the
   ceiling a top bar imposes, `bottom` the height a bottom bar owns. A hidden
   or absent bar reserves nothing, and an added desk bar is not the primary. */
function thejawnCompanionTaskbarEdge() {
	if (typeof document === 'undefined' || !document.getElementById) { return { top: 0, bottom: 0 }; }
	var bar = document.getElementById('taskbar');
	if (!bar || !bar.getBoundingClientRect) { return { top: 0, bottom: 0 }; }
	var pos = String(bar.getAttribute('position') || 'bottom');
	if (pos === 'hidden') { return { top: 0, bottom: 0 }; }
	/* A display:none bar (the hidden position, full-app mode) has a zero rect. */
	var r = bar.getBoundingClientRect();
	if (!r || r.width < 2 || r.height < 2) { return { top: 0, bottom: 0 }; }
	/* A tucked (auto-hidden) bar still owns its full height, so he never sits
	   where it will slide back in. */
	return pos === 'top' ? { top: Math.max(r.bottom, r.height), bottom: 0 } : { top: 0, bottom: r.height };
}

function thejawnCompanionPlace(el, pos) {
	var g = thejawnCompanionGlass(el);
	var clamped = thejawnCompanionClampPos(pos, g.w, g.h, g.vw, g.vh, g.limit, g.bar, g.over);
	el.css({ left: clamped.left + 'px', top: clamped.top + 'px', right: 'auto', bottom: 'auto' });
	return clamped;
}

/* Auto-relocation of the floating Guide. By default he glides to the new
   spot (the CSS left/top transition). When "Play a transition when he
   moves" is on (data-relocate-transition, written by the Intelligence panel
   and rendered on the companion), he instead plays the chosen character
   transition: out at the old spot, placed at the new one at mid-swap, then
   in again there. */
function thejawnCompanionRelocateTransitionOn(el) {
	return String(el.attr('data-relocate-transition') || '') === '1';
}

function thejawnCompanionRelocateEffect(el) {
	var choice = String(el.attr('data-character-transition') || 'shuffle').toLowerCase();
	var count = (window.__jawnosCompanionRelocateSwaps || 0) + 1;
	window.__jawnosCompanionRelocateSwaps = count;
	if (typeof thejawnFaceTransitionForChoice === 'function') {
		return thejawnFaceTransitionForChoice(choice, count);
	}
	if (choice === 'none') { return 'none'; }
	if (typeof THEJAWN_FACE_TRANSITIONS !== 'undefined' && THEJAWN_FACE_TRANSITIONS.length) {
		if (choice !== 'shuffle' && THEJAWN_FACE_TRANSITIONS.indexOf(choice) >= 0) { return choice; }
		return THEJAWN_FACE_TRANSITIONS[count % THEJAWN_FACE_TRANSITIONS.length];
	}
	return 'none';
}

function thejawnCompanionGlideTo(el, target, opts) {
	opts = opts || {};
	var slow = !!opts.slow;
	if (slow) {
		el.removeClass('thejawn_companion_moving');
		el.addClass('thejawn_companion_moving thejawn_companion_returning');
	}
	else { el.addClass('thejawn_companion_moving'); }
	if (opts.reflow && el[0] && el[0].offsetWidth !== undefined) { void el[0].offsetWidth; }
	thejawnCompanionPlace(el, target);
	thejawnCompanionSave(el);
	if (typeof thejawnBubblePlace == 'function') { thejawnBubblePlace(el); }
	setTimeout(function () {
		el.removeClass(slow ? 'thejawn_companion_moving thejawn_companion_returning' : 'thejawn_companion_moving');
		thejawnCompanionSettleBubble(el);
	}, slow ? (THEJAWN_RETURN_MS + 120) : (opts.ms || 340));
}

function thejawnCompanionRelocate(el, target, opts) {
	opts = opts || {};
	if (!thejawnCompanionRelocateTransitionOn(el)) { thejawnCompanionGlideTo(el, target, opts); return true; }
	var effect = thejawnCompanionRelocateEffect(el);
	var svg = el.find('svg')[0];
	var place = function () {
		el.removeClass('thejawn_companion_moving thejawn_companion_returning');
		thejawnCompanionPlace(el, target);
		thejawnCompanionSave(el);
		if (typeof thejawnBubblePlace == 'function') { thejawnBubblePlace(el); }
	};
	if (!svg || effect === 'none' || typeof thejawnFaceRelocate !== 'function') {
		place();
		if (typeof thejawnCompanionSettleBubble == 'function') { thejawnCompanionSettleBubble(el); }
		return true;
	}
	var faceChoice = String(el.attr('data-face-choice') || el.attr('data-character-choice') || '');
	thejawnFaceRelocate(svg, effect, place, {
		mood: el.attr('data-mood') || svg.getAttribute('data-mood') || 'calm',
		outfit: el.attr('data-outfit-lock') || svg.getAttribute('data-outfit') || undefined,
		daily: true,
		motion: thejawnCompanionStatusName(el.attr('data-status')),
		shuffle: faceChoice === 'shuffle',
		shuffleMinutes: parseFloat(el.attr('data-shuffle-minutes')) || 720,
		transition: String(el.attr('data-character-transition') || 'shuffle')
	});
	if (typeof thejawnCompanionSettleBubble == 'function') { thejawnCompanionSettleBubble(el); }
	return true;
}

function thejawnCompanionRestore(el) {
	var raw = (typeof jawnosPanelSpotGet == 'function') ? jawnosPanelSpotGet('thejawn_companion') : null;
	var g = thejawnCompanionGlass(el);
	/* A spot is a place on a screen: the stored viewport decides whether its
	   coordinates still mean the same place (see thejawnCompanionSpotFits). */
	var stored = thejawnCompanionAreasStored(raw, Date.now(), thejawnCompanionWeekMs, g.vw, g.vh);
	thejawnCompanionAreas = stored.areas;
	var obstacles = thejawnCompanionObstacles(true);
	var o = {
		w: g.w, h: g.h, vw: g.vw, vh: g.vh, limit: g.limit, bar: g.bar,
		windows: thejawnCompanionWindows(),
		controls: obstacles.controls,
		soft: obstacles.soft,
		hint: thejawnCompanionHint,
		margin: thejawnCompanionAvoidMargin, over: g.over,
		controlMargin: thejawnCompanionControlMargin,
		softMargin: thejawnCompanionSoftMargin
	};
	/* A clear manual drop holds; otherwise the weekly ranking decides. */
	var plan = thejawnCompanionHomeTarget(stored.manual, thejawnCompanionAreas, o);
	thejawnCompanionManualSpot = plan.manual;
	var spot = plan.spot
		|| thejawnCompanionAreaBest(thejawnCompanionAreas)
		|| stored.spot;
	/* A tickled-off spot is not home: if the fallback lands on it, pick a
	   nearby cell that clears the hinted box. */
	if (spot && thejawnCompanionHinted(spot, thejawnCompanionHint, Date.now())) {
		var hintedBox = {
			left: thejawnCompanionNum(thejawnCompanionHint.left, 0),
			top: thejawnCompanionNum(thejawnCompanionHint.top, 0),
			right: thejawnCompanionNum(thejawnCompanionHint.left, 0) + g.w,
			bottom: thejawnCompanionNum(thejawnCompanionHint.top, 0) + g.h
		};
		var alt = thejawnCompanionAvoidSpot({
			pos: thejawnCompanionDefaultPos(g.w, g.h, g.vw, g.vh, g.limit, g.bar, g.over),
			w: g.w, h: g.h, vw: g.vw, vh: g.vh, limit: g.limit, bar: g.bar,
			windows: thejawnCompanionWindows(), controls: [ hintedBox ],
			soft: obstacles.soft, over: g.over
		});
		spot = (alt && !thejawnCompanionHinted(alt, thejawnCompanionHint, Date.now())) ? alt : null;
	}
	if (spot) {
		var placed = thejawnCompanionPlace(el, spot);
		thejawnCompanionLog('restore from=' + Math.round(stored.spot ? stored.spot.left : 0)
			+ ',' + Math.round(stored.spot ? stored.spot.top : 0)
			+ ' to=' + placed.left + ',' + placed.top
			+ ' source=' + (plan.manual ? 'manual' : 'spot'));
		/* A saved manual spot holds even when it is no longer clear: the
		   person put him there, so a load never evicts it. (The save below
		   only fires if a future plan ever drops a manual spot.) */
		if (stored.manual && !plan.manual) { thejawnCompanionSave(el); }
		return placed;
	}
	thejawnCompanionManualSpot = null;
	var fallback = thejawnCompanionPlace(el, thejawnCompanionDefaultPos(g.w, g.h, g.vw, g.vh, g.limit, g.bar, g.over));
	thejawnCompanionLog('restore to=' + fallback.left + ',' + fallback.top + ' source=default');
	if (stored.manual) { thejawnCompanionSave(el); }
	return fallback;
}

function thejawnCompanionSave(el) {
	if (typeof jawnosPanelSpotSet != 'function') { return; }
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (!isFinite(left) || !isFinite(top)) { return; }
	var g = thejawnCompanionGlass(el);
	var payload = { left: Math.round(left), top: Math.round(top),
		vw: Math.round(g.vw), vh: Math.round(g.vh), areas: thejawnCompanionAreas,
		/* The stamp orders a page drop against the desktop overlay's report in
		   adaptive: the newest position either surface has wins. */
		at: Date.now() };
	if (thejawnCompanionManualSpot) { payload.manual = thejawnCompanionManualSpot; }
	jawnosPanelSpotSet('thejawn_companion', JSON.stringify(payload));
}

/* A person's drop is a usual spot when it lands clear of every window and
   clickable control. Text and pictures are allowed: the person put him there
   deliberately, so the drop holds and counts, even though his own automatic
   steps prefer clear space. A drop over a window or a clickable does not
   vote for the ranking, but it is still the manual spot: the person put him
   there, so he stays there regardless of what it covers, until the next
   deliberate drop or pin replaces it. Programmatic steps never reach here. */
function thejawnCompanionRecordArea(el) {
	thejawnCompanionHint = null;
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (!isFinite(left) || !isFinite(top)) { return; }
	var g = thejawnCompanionGlass(el);
	var obstacles = thejawnCompanionObstacles(true);
	var clear = thejawnCompanionFreeSpot({ left: left, top: top }, {
		w: g.w, h: g.h, vw: g.vw, vh: g.vh, limit: g.limit, bar: g.bar,
		windows: thejawnCompanionWindows(),
		controls: obstacles.controls,
		soft: obstacles.soft,
		margin: thejawnCompanionAvoidMargin, over: g.over,
		controlMargin: thejawnCompanionControlMargin,
		softMargin: thejawnCompanionSoftMargin
	});
	if (clear) {
		thejawnCompanionAreas = thejawnCompanionRememberArea(
			thejawnCompanionAreas, { left: left, top: top }, Date.now(),
			thejawnCompanionAreaRadius, thejawnCompanionAreaMax, thejawnCompanionWeekMs,
			g.vw, g.vh);
	}
	var clamped = thejawnCompanionClampedSpot({ left: left, top: top }, {
		w: g.w, h: g.h, vw: g.vw, vh: g.vh, limit: g.limit, bar: g.bar, over: g.over
	});
	thejawnCompanionManualSpot = clamped
		? { left: clamped.left, top: clamped.top }
		: { left: Math.round(left), top: Math.round(top) };
	thejawnCompanionSave(el);
}

/* The face rect still reads the old spot at the start of a 0.28s step. Once
   the step settles, re-place the bubble against the destination so it cannot
   be left hanging where he used to be. */
function thejawnCompanionSettleBubble(el) {
	if (!el || !el.length || !el[0] || el[0].style.display === 'none') { return; }
	if (typeof thejawnBubblePlace == 'function') { thejawnBubblePlace(el); }
}

/* Keep him out of a soft keyboard: when the visible band shrinks (a phone's
   keyboard opens, a zoom changes the offset) nudge him up or down into it. The
   bubble hangs around him, so this is also what keeps the bubble's input on
   screen. Guarded against a band shorter than he is, where nudging would
   oscillate. */
function thejawnCompanionKeepVisible(el) {
	if (thejawnCompanionHeld(el)) { return false; }
	if (!el || !el.length || !el[0] || el[0].style.display === 'none') { return false; }
	if (thejawnCompanionHideState) { return false; }
	var view = thejawnCompanionVisualViewport();
	var rect = el[0].getBoundingClientRect ? el[0].getBoundingClientRect() : null;
	if (!rect || rect.height < 2) { return false; }
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (!isFinite(left) || !isFinite(top)) { return false; }
	var pad = 8;
	var safeTop = view.top + pad;
	var safeBottom = view.top + view.h - pad;
	/* The in-app dock does not shrink the visual viewport, so its top edge
	   is a floor of its own: he never overlaps the keys. */
	var dockTop = thejawnCompanionDockTop();
	if (dockTop) { safeBottom = Math.min(safeBottom, dockTop - pad); }
	/* Judge the visible figure, not the box: padding may hang off the band. */
	var over = thejawnCompanionFrameOver(el.attr('data-frame-inset'), rect.width, rect.height);
	var visTop = rect.top + over.top, visBottom = rect.bottom - over.bottom;
	var dy = 0;
	if (safeBottom - safeTop >= visBottom - visTop) {
		if (visTop < safeTop) { dy = safeTop - visTop; }
		else if (visBottom > safeBottom) { dy = safeBottom - visBottom; }
	}
	else if (visTop > safeTop) { dy = safeTop - visTop; }
	if (!dy) { return false; }
	thejawnCompanionLog('move viewport from=' + Math.round(left) + ',' + Math.round(top)
		+ ' to=' + Math.round(left) + ',' + Math.round(top + dy) + ' dy=' + Math.round(dy));
	thejawnCompanionRelocate(el, { left: left, top: top + dy });
	return true;
}

/* A phone's soft keyboard does not always resize the visual viewport: some
   browsers overlay it. When a text field outside the companion takes focus on
   a touch screen, park him just above the keys - at the in-app keyboard
   dock's own top edge when that dock is up, else at the foot of a visual
   viewport the browser shrank for a native keyboard - and put him back when
   the keyboard is done. Only an overlay keyboard whose height nothing
   reports falls back to parking a fifth down the band. A drag while the
   keyboard is open is the person's own new spot and is kept. */
var thejawnCompanionDodgeFrom = null;
var thejawnCompanionDodgeTo = null;
var thejawnCompanionDodgeTimer = null;

function thejawnCompanionTextInputFocused() {
	var a = (typeof document !== 'undefined') ? document.activeElement : null;
	if (!a || !a.tagName) { return false; }
	var tag = String(a.tagName).toLowerCase();
	if (tag === 'input') {
		var type = String(a.type || 'text').toLowerCase();
		if (type === 'checkbox' || type === 'radio' || type === 'button'
			|| type === 'submit' || type === 'reset' || type === 'range'
			|| type === 'color' || type === 'file') { return false; }
	}
	else if (tag !== 'textarea' && tag !== 'select' && !a.isContentEditable) { return false; }
	var el = thejawnCompanionEl();
	if (el.length && el[0] === a) { return false; }
	return !(typeof $ !== 'undefined' && $(a).closest('#thejawn_companion').length);
}

/* The top edge of the in-app soft keyboard dock while it is up, or null.
   The dock is page furniture, so the visual viewport does not shrink for
   it: it has to be asked for directly. */
function thejawnCompanionDockTop() {
	try {
		if (typeof document === 'undefined' || !document.querySelector) { return null; }
		if (typeof window === 'undefined' || !window.getComputedStyle) { return null; }
		var dock = document.querySelector('#jawn_soft_keyboard');
		if (!dock || !dock.getBoundingClientRect) { return null; }
		if (dock.hidden || dock.getAttribute && dock.getAttribute('aria-hidden') === 'true') { return null; }
		var style = window.getComputedStyle(dock);
		if (style && (style.display === 'none' || style.visibility === 'hidden')) { return null; }
		var rect = dock.getBoundingClientRect();
		if (!rect || rect.height <= 2 || rect.top <= 0) { return null; }
		return rect.top;
	} catch (err) { return null; }
}

function thejawnCompanionDodgeKeyboard() {
	if (thejawnCompanionHeld()) { return false; }
	var dockTop = thejawnCompanionDockTop();
	/* Hover-capable devices (a laptop with the in-app dock) still dodge for
	   a dock that is actually up; the hover exemption is only for a native
	   keyboard no dock reports. */
	if (!dockTop && thejawnCompanionCanHover()) { return false; }
	if (thejawnCompanionHideState) { return false; }
	if (!dockTop && !thejawnCompanionTextInputFocused()) { return false; }
	if (thejawnCompanionDodgeFrom) { return false; }
	var el = thejawnCompanionEl();
	if (!el.length || !el[0] || el[0].style.display === 'none') { return false; }
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (!isFinite(left) || !isFinite(top)) { return false; }
	var view = thejawnCompanionVisualViewport();
	thejawnCompanionDodgeFrom = { left: left, top: top };
	var elH = el.outerHeight() || 86;
	var layoutH = (typeof window !== 'undefined' && window.innerHeight) ? window.innerHeight : view.h;
	var parkTop = null;
	if (dockTop) { parkTop = dockTop - elH - 8; }
	if (parkTop === null && view.h < layoutH - 120) {
		parkTop = view.top + view.h - elH - 8;
	}
	if (parkTop === null) { parkTop = Math.max(48, Math.round(view.h * 0.18)); }
	var g = thejawnCompanionGlass(el);
	var to = thejawnCompanionClampPos({
		left: left,
		top: Math.max(48, Math.round(parkTop))
	}, g.w, g.h, g.vw, g.vh, g.limit, g.bar, g.over);
	thejawnCompanionDodgeTo = { left: to.left, top: to.top };
	thejawnCompanionLog('move keyboard from=' + Math.round(left) + ',' + Math.round(top)
		+ ' to=' + to.left + ',' + to.top);
	/* The keyboard is a kick: the manual place no longer holds, and the
	   undodge returns to the ranking's highest clear spot. */
	thejawnCompanionManualSpot = null;
	thejawnCompanionRelocate(el, to);
	return true;
}

function thejawnCompanionUndodgeKeyboard() {
	if (thejawnCompanionHeld()) { return false; }
	if (!thejawnCompanionDodgeFrom) { return false; }
	if (thejawnCompanionHideState) { return false; }
	if (thejawnCompanionTextInputFocused()) { return false; }
	/* While the dock is up he stays dodged. A native keyboard shrinking the
	   visual viewport does not block the return: the spot is chosen inside
	   the glass (the visual viewport), so he lands clear of the keys. */
	if (thejawnCompanionDockTop()) { return false; }
	var el = thejawnCompanionEl();
	if (!el.length || !el[0]) { return false; }
	var from = thejawnCompanionDodgeFrom;
	var to = thejawnCompanionDodgeTo;
	thejawnCompanionDodgeFrom = null;
	thejawnCompanionDodgeTo = null;
	if (!to) { return false; }
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (!isFinite(left) || !isFinite(top)) { return false; }
	if (Math.abs(left - to.left) > 3 || Math.abs(top - to.top) > 3) { return false; }
	var g = thejawnCompanionGlass(el);
	var obstacles = thejawnCompanionObstacles(true);
	var geometry = {
		w: g.w, h: g.h, vw: g.vw, vh: g.vh, limit: g.limit, bar: g.bar,
		windows: thejawnCompanionWindows(),
		controls: obstacles.controls,
		soft: obstacles.soft,
		hint: thejawnCompanionHint,
		margin: thejawnCompanionAvoidMargin, over: g.over,
		controlMargin: thejawnCompanionControlMargin,
		softMargin: thejawnCompanionSoftMargin
	};
	/* The keyboard was an interruption, not a new place: go to the highest-ranked
	   usual spot that is clear, and only to the spot he left when none is. */
	var target = thejawnCompanionAreaHome(thejawnCompanionAreas, geometry) || from;
	thejawnCompanionLog('move keyboard-return from=' + Math.round(left) + ',' + Math.round(top)
		+ ' to=' + Math.round(target.left) + ',' + Math.round(target.top));
	thejawnCompanionRelocate(el, target);
	return true;
}

var thejawnCompanionDockWatcher = null;
var thejawnCompanionDodgeTimer2 = null;
function thejawnCompanionWatchDock() {
	if (thejawnCompanionDockWatcher || typeof MutationObserver === 'undefined') { return; }
	if (typeof document === 'undefined' || !document.querySelector) { return; }
	var dock = document.querySelector('#jawn_soft_keyboard');
	if (!dock) { return; }
	thejawnCompanionDockWatcher = new MutationObserver(function () {
		thejawnCompanionScheduleDodge();
		/* the bubble rides the keys' top edge while they are up, and the dock's
		   class change is the signal to lift it or give it back its own size */
		var el = thejawnCompanionEl();
		if (el.length) { thejawnBubblePlace(el); }
	});
	thejawnCompanionDockWatcher.observe(dock, { attributes: true, attributeFilter: ['hidden', 'aria-hidden', 'class', 'style'] });
}

function thejawnCompanionScheduleDodge() {
	thejawnCompanionWatchDock();
	clearTimeout(thejawnCompanionDodgeTimer);
	clearTimeout(thejawnCompanionDodgeTimer2);
	/* The bubble's own input settles above the keyboard by itself; do not undo
	   the dodge underneath it. */
	var active = (typeof document !== 'undefined') ? document.activeElement : null;
	if (active && typeof $ !== 'undefined' && $(active).closest('#thejawn_companion').length) { return; }
	var attempt = function () {
		thejawnCompanionDodgeTimer = null;
		thejawnCompanionDodgeTimer2 = null;
		if (thejawnCompanionDockTop() || thejawnCompanionTextInputFocused()) { thejawnCompanionDodgeKeyboard(); }
		else { thejawnCompanionUndodgeKeyboard(); }
	};
	/* The dock animates up after focus; a second attempt once it has landed
	   catches the height the first beat measured mid-animation. */
	thejawnCompanionDodgeTimer = setTimeout(attempt, 300);
	thejawnCompanionDodgeTimer2 = setTimeout(attempt, 1000);
}

/* Mount the face rig once. persona_face.js is core now, so this is normally
   present; without it the static SVG still shows, just still. */
function thejawnCompanionMountFace(el, force) {
	var svg = el.find('svg')[0];
	if (!svg) { return; }
	thejawnCompanionHomeMood = el.attr('data-mood') || svg.getAttribute('data-mood') || 'calm';
	if (typeof thejawnFaceMount != 'function') { return; }
	var status = thejawnCompanionStatusName(el.attr('data-status'));
	if (!svg.__thejawnFace || force) {
		/* A different coat a day, shared with the Guide pill's faces. Jawn
		   rotates his wardrobe; another character rotates its own outfits
		   (persona_face.js thejawnFaceOutfitFor). */
		var character = svg.getAttribute('data-character') || 'jawn';
		var lockedOutfit = String(el.attr('data-outfit-lock') || '');
		var outfit = lockedOutfit || ((character === 'jawn' && typeof thejawnOutfitForDay == 'function')
			? thejawnOutfitForDay(thejawnDayIndex())
			: ((typeof thejawnFaceOutfitFor == 'function') ? thejawnFaceOutfitFor(svg) : (svg.getAttribute('data-default-outfit') || undefined)));
		/* What is mounted (an app host's face, or the house choice) lives in
		   data-face-choice; data-character-choice stays the house setting.
		   The house row is only the seed. */
		var faceChoice = String(el.attr('data-face-choice') || '');
		if (!faceChoice) { faceChoice = String(el.attr('data-character-choice') || ''); }
		thejawnFaceMount(svg, { mood: thejawnCompanionHomeMood, outfit: outfit, daily: true,
			motion: status,
			shuffle: faceChoice === 'shuffle',
			shuffleMinutes: parseFloat(el.attr('data-shuffle-minutes')) || 720,
			transition: String(el.attr('data-character-transition') || 'shuffle').toLowerCase() });
	}
}

function thejawnCompanionSetFaceMood(el, mood) {
	var svg = el.find('svg')[0];
	if (svg && typeof thejawnFaceSetMood == 'function') { thejawnFaceSetMood(svg, mood); }
}

/* Is the person using him right now? A hover or an open bubble suspends the
   idle repertoire; the eyes still follow the pointer. */
var thejawnCompanionHovering = false;

/* A finger has no hover: on a touch-only screen a tap must not latch the
   attentive state and freeze the idle repertoire. */
function thejawnCompanionCanHover() {
	return !(typeof window !== 'undefined' && window.matchMedia
		&& window.matchMedia('(hover: none)').matches);
}

function thejawnCompanionSetAttentive(el, on) {
	var svg = (el && el.find) ? el.find('svg')[0] : null;
	var state = svg && svg.__thejawnFace;
	if (!state) { return; }
	state.opts = state.opts || {};
	state.opts.attentive = !!on;
}

function thejawnCompanionRefreshAttentive() {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	var bubble = thejawnBubbleEl();
	thejawnCompanionSetAttentive(el,
		thejawnCompanionHovering || !!(bubble.length && !bubble.attr('hidden')));
}

/* The screen's last input. The face's idle clock is re-anchored here, so the
   repertoire (and the resting mouth) waits for 30 seconds without a pointer,
   key, wheel or touch event; persona_face.js owns that threshold. */
function thejawnCompanionFaceNow(state) {
	var now = (typeof performance !== 'undefined' && performance.now)
		? performance.now() / 1000 : Date.now() / 1000;
	var start = Number(state && state.start);
	return isFinite(start) ? now - start : 0;
}

/* Whether the manager window is really the one in front. A background window
   receives no pointer or key events, so without this latch he would finish the
   idle wait behind another app and start acting there. */
var thejawnCompanionWindowActive = (function () {
	if (typeof document === 'undefined') { return true; }
	if (document.visibilityState === 'hidden') { return false; }
	if (typeof document.hasFocus === 'function') { return document.hasFocus(); }
	return true;
})();

function thejawnCompanionSetWindowActive(on) {
	thejawnCompanionWindowActive = !!on;
	thejawnCompanionNoteActivity();
}

function thejawnCompanionNoteActivity() {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	var svg = el.find('svg')[0];
	var state = svg && svg.__thejawnFace;
	if (!state) { return; }
	state.opts = state.opts || {};
	state.opts.idleBase = thejawnCompanionFaceNow(state);
	state.opts.idlePaused = !thejawnCompanionWindowActive;
}

/* A double-click toggles the wake listener: the first one arms the desk's own
   microphone, a second one puts it down. It deliberately does not open the
   Guide: the bubble says what it heard and answers in place. */
function thejawnCompanionListen() {
	if (thejawnVoiceListening()) {
		thejawnVoiceStop();
		return;
	}
	thejawnVoiceStart();
}

/* Kept for the bubble's own open control: it opens the existing Guide
   associate in conversation mode — no second chat backend, no second voice. */
function thejawnCompanionConverse() {
	if (typeof assistantOpen != 'function') { thejawnCompanionOpen(); return; }
	var panel = assistantOpen();
	if (panel && panel.length && typeof assistantConversationOn == 'function') {
		assistantConversationOn(panel);
		if (typeof assistantConversationListen == 'function') { assistantConversationListen(panel); }
	}
}
function thejawnCompanionOpen() {
	if (typeof assistantOpen == 'function') { return assistantOpen(); }
	if (typeof appWindowOpener == 'function') { appWindowOpener('help', Date.now(), { visible: 'yes' }); }
	return null;
}

/* A fling toggles the Guide: a second throw closes the panel the first one
   opened. Close through the header button so the panel is forgotten, not just
   hidden; the fallback covers a panel without its close control. */
function thejawnCompanionClose() {
	var panel = (typeof jawnos_assistant_last !== 'undefined'
		&& jawnos_assistant_last && jawnos_assistant_last.length
		&& jawnos_assistant_last.is(':visible'))
		? jawnos_assistant_last
		: $('.assistant_view').filter(':visible').first();
	if (!panel || !panel.length) { return false; }
	var close = panel.find('.assistant_close').first();
	if (close.length) { close.trigger('click'); return true; }
	panel.hide();
	if (typeof jawnosAgentOpenForget == 'function') {
		jawnosAgentOpenForget('guide:' + (panel.attr('conversation') || 'thejawn_bubble'));
	}
	return true;
}
function thejawnCompanionToggle() {
	if (thejawnCompanionClose()) { return null; }
	return thejawnCompanionOpen();
}

/* The circle being drawn, on a glass-wide overlay that never takes a
   pointer: the person's trail, and the fitted circle once the trail's
   sweep passes 90 degrees. */
function thejawnCompanionCircleOverlayEl() {
	var o = $('#thejawn_circle_overlay');
	if (!o.length) {
		o = $('<div id="thejawn_circle_overlay" style="position:fixed;left:0;top:0;right:0;bottom:0;background:transparent;pointer-events:none;z-index:10060"></div>');
		$('body').append(o);
	}
	return o;
}

function thejawnCompanionCircleDraw(state) {
	/* Yellow while being drawn, green once the circle completes. */
	var ink = (state && state.complete) ? '#35d461' : '#fbea00';
	var o = thejawnCompanionCircleOverlayEl();
	var pts = (state && state.points) || [];
	var points = '';
	for (var i = 0; i < pts.length; i++) {
		points += (i ? ' ' : '') + Math.round(pts[i].x) + ',' + Math.round(pts[i].y);
	}
	var svg = '<svg width="100%" height="100%" style="display:block">';
	if (points) {
		svg += '<polyline points="' + points + '" fill="none" stroke="' + ink + '" stroke-width="3" stroke-linejoin="round" stroke-linecap="round"/>';
	}
	var shape = state && state.complete
		? (state.shape || thejawnCompanionShapeClassify(pts)) : null;
	var cbox = thejawnCompanionCircleBox(state);
	if ((shape === 'square' || shape === 'rectangle') && cbox) {
		svg += '<rect x="' + Math.round(cbox.left) + '" y="' + Math.round(cbox.top)
			+ '" width="' + Math.round(cbox.w) + '" height="' + Math.round(cbox.h)
			+ '" fill="none" stroke="' + ink + '" stroke-width="3" stroke-dasharray="10 7"/>';
	}
	else if ((shape === 'circle' || shape === 'ellipse') && cbox) {
		svg += '<ellipse cx="' + Math.round((cbox.left + cbox.right) / 2)
			+ '" cy="' + Math.round((cbox.top + cbox.bottom) / 2)
			+ '" rx="' + Math.round(cbox.w / 2) + '" ry="' + Math.round(cbox.h / 2)
			+ '" fill="none" stroke="' + ink + '" stroke-width="3" stroke-dasharray="10 7"/>';
	}
	else {
		var fit = thejawnCompanionCircleFit(pts);
		if (fit) {
			svg += '<circle cx="' + Math.round(fit.cx) + '" cy="' + Math.round(fit.cy)
				+ '" r="' + Math.round(fit.r) + '" fill="none" stroke="' + ink + '" stroke-width="3" stroke-dasharray="10 7"/>';
		}
	}
	svg += '</svg>';
	o.html(svg).show();
}

function thejawnCompanionCircleHide() {
	var o = $('#thejawn_circle_overlay');
	if (o.length) { o.hide(); o.html(''); }
}

/* A completed circle: ask the manager to snapshot the circled area (the
   manager host's screen, cropped to the circle's box) and describe it with
   the vision role; the answer lands in the speech bubble. True when the
   gesture completed and the look was sent. */
function thejawnCompanionCircleLook(el, state) {
	if (!state || !state.complete) { return false; }
	var box = thejawnCompanionCircleBox(state);
	if (!box) { return false; }
	var view = thejawnCompanionVisualViewport();
	var frac = function (v, total) {
		var n = thejawnCompanionNum(v, 0) / Math.max(1, thejawnCompanionNum(total, 1));
		return Math.max(0, Math.min(1, n));
	};
	var data = {
		op: 'capture',
		x: frac(box.left - view.left, view.w), y: frac(box.top - view.top, view.h),
		w: frac(box.w, view.w), h: frac(box.h, view.h),
		shape: state.shape || thejawnCompanionShapeClassify(state.points) || 'circle'
	};
	/* The drawn outline itself, down-sampled: the server masks everything
	   outside this polygon to black, so only what is inside the shape the
	   person drew reaches the vision model. */
	var pts = state.points || [];
	var step = Math.max(1, Math.ceil(pts.length / 64));
	var poly = [];
	for (var pi = 0; pi < pts.length; pi += step) {
		poly.push(frac(pts[pi].x - view.left, view.w).toFixed(4) + ','
			+ frac(pts[pi].y - view.top, view.h).toFixed(4));
	}
	if (poly.length >= 3) { data.poly = poly.join(';'); }
	/* The search must never leave the wallpaper gone: a poll during the
	   wait can hide or clear #background, and its same-picture guard then
	   never repaints it. Do not repaint at the start (the async redraw is
	   itself a disturbance a mid-wait poll can strand); repaint when the
	   answer lands, and again twice more shortly after, so a poll that
	   lands just after the answer cannot hide it last. */
	var repaint = function () {
		try {
			if (typeof backgroundPrinterRefresh == 'function' && backgroundPrinterRefresh()) { return; }
			$('#background').show();
		} catch (err) {}
	};
	var repaintSoon = function () {
		repaint();
		setTimeout(repaint, 800);
		setTimeout(repaint, 2500);
	};
	/* Capture only: no model call. The masked crop and its text stay in
	   memory until the person chooses Read, Copy, Screenshot, Translate or
	   Detect in the bubble. A capture is not a conversation turn and never
	   touches the bubble thread or localStorage. */
	thejawnBubbleCapture = null;
	thejawnBubbleLoading = true;
	thejawnBubbleOrigin = 'circle';
	var looking = (typeof thejawnBubbleT == 'function') ? thejawnBubbleT('Looking…') : 'Looking…';
	if (typeof thejawnBubbleShowLocal == 'function') { thejawnBubbleShowLocal(looking, false, true, true); }
	$.ajax({
		url: '/manager/sound/wake/look', type: 'POST', dataType: 'json', data: data,
		success: function (r) {
			repaintSoon();
			thejawnBubbleLoading = false;
			if (!r || !r.ok) {
				thejawnBubbleCapture = null;
				thejawnBubbleOrigin = '';
				var err = (r && r.error) || ((typeof thejawnBubbleT == 'function') ? thejawnBubbleT('I could not look at that just now.') : 'I could not look at that just now.');
				if (typeof thejawnBubbleShowLocal == 'function') { thejawnBubbleShowLocal(err, false); }
				return;
			}
			var kind = (r.kind === 'text') ? 'text' : ((r.kind === 'image' || (r.image && r.image.data)) ? 'image' : 'text');
			var capture = {
				kind: kind,
				text: String(r.text || ''),
				image: (kind === 'image' && r.image) ? r.image : null,
				shape: r.shape || data.shape || 'circle',
				origin: 'circle',
				speak: r.speak
			};
			thejawnBubbleCapture = capture;
			thejawnBubbleOrigin = 'circle';
			if (typeof thejawnBubbleShowCapture == 'function') { thejawnBubbleShowCapture(capture); }
			else if (typeof thejawnBubbleShowLocal == 'function') {
				thejawnBubbleShowLocal((typeof thejawnBubbleT == 'function') ? thejawnBubbleT('Captured') : 'Captured', false, true, true);
			}
		},
		error: function () {
			repaintSoon();
			thejawnBubbleLoading = false;
			thejawnBubbleCapture = null;
			thejawnBubbleOrigin = '';
			var err = (typeof thejawnBubbleT == 'function') ? thejawnBubbleT('I could not look at that just now.') : 'I could not look at that just now.';
			if (typeof thejawnBubbleShowLocal == 'function') { thejawnBubbleShowLocal(err, false); }
		}
	});
	return true;
}

function thejawnCompanionArmDrag(el) {
	if (el.attr('data-armed') === '1') { return; }
	el.attr('data-armed', '1');
	var press = null;
	el.on('pointerdown', function (e) {
		/* The bubble's own buttons press; they never start a drag. */
		if ($(e.target).closest('.thejawn_bubble, .thejawn_suggestions').length) { return; }
		/* A hiding or peeking companion is not there to be grabbed. */
		if (thejawnCompanionHideState) { return; }
		if (e.button !== undefined && e.button !== 0) { return; }
		var box = el[0].getBoundingClientRect();
		var started = Date.now();
		press = {
			x: e.clientX, y: e.clientY,
			lastX: e.clientX, lastY: e.clientY, lastT: started, speed: 0,
			left: box.left, top: box.top,
			moved: false, startedAt: started,
			circle: thejawnCompanionCircleNew()
		};
		thejawnCompanionMovedPx = 0;
		/* A fresh press is a fresh tap: a new pointerdown is the one thing a
		   synthesised post-drag click never has, so it ends the suppression.
		   The menu-dismiss handler (document, bubbling after this one) may
		   still claim this press for the menu right after. */
		thejawnCompanionSuppressClickUntil = 0;
		thejawnCompanionMenuPressSeen = false;
		thejawnCompanionDragStartedAt = started;
		thejawnCompanionDragReactionState = '';
		thejawnCompanionChaseReset();
		thejawnCompanionSetFaceAct('');
		thejawnCompanionSetFaceMood(el, thejawnCompanionHomeMood);
		el.removeClass('thejawn_companion_moving');
		thejawnCompanionSetAttentive(el, true);
		try { el[0].setPointerCapture(e.pointerId); } catch (err) {}
		e.preventDefault();
	});
	el.on('pointermove', function (e) {
		if (!press) { return; }
		var dx = e.clientX - press.x, dy = e.clientY - press.y;
		thejawnCompanionMovedPx = Math.sqrt(dx * dx + dy * dy);
		if (!press.moved && thejawnCompanionMoved({ x: press.x, y: press.y }, { x: e.clientX, y: e.clientY })) {
			press.moved = true;
			el.addClass('thejawn_companion_dragging');
		}
		if (press.moved) {
			var now = (e.timeStamp && isFinite(e.timeStamp)) ? e.timeStamp : Date.now();
			var dt = Math.max(1, now - press.lastT);
			var step = Math.sqrt((e.clientX - press.lastX) * (e.clientX - press.lastX)
				+ (e.clientY - press.lastY) * (e.clientY - press.lastY));
			var speed = step / dt;
			press.speed = press.speed ? (press.speed * 0.65 + speed * 0.35) : speed;
			press.lastX = e.clientX;
			press.lastY = e.clientY;
			press.lastT = now;
			thejawnCompanionCircleAdd(press.circle, e.clientX, e.clientY);
			if (press.circle.started) { thejawnCompanionCircleDraw(press.circle); }
			thejawnCompanionPlace(el, { left: press.left + dx, top: press.top + dy });
			thejawnCompanionApplyDragReaction(
				thejawnCompanionDragReaction(press.speed, Date.now() - press.startedAt));
		}
	});
	var finish = function (e) {
		if (!press) { return; }
		var wasMoved = press.moved;
		var startedAt = press.startedAt;
		var movedPx = thejawnCompanionMovedPx;
		var homeLeft = press.left;
		var homeTop = press.top;
		var circle = press.circle;
		press = null;
		thejawnCompanionDragStartedAt = 0;
		thejawnCompanionDragReactionState = '';
		el.removeClass('thejawn_companion_dragging');
		thejawnCompanionSetFaceAct('');
		thejawnCompanionSetFaceMood(el, thejawnCompanionHomeMood);
		if (!thejawnCompanionHovering) { thejawnCompanionRefreshAttentive(); }
		var circled = (circle && circle.complete) ? circle : null;
		if (circle && circle.complete) {
			/* Hold the green circle a beat so the completion reads, then look. */
			thejawnCompanionCircleDraw(circle);
			setTimeout(function () {
				thejawnCompanionCircleHide();
				thejawnCompanionCircleLook(el, circle);
			}, 650);
		}
		else if (circle && circle.started) { thejawnCompanionCircleHide(); }
		if (wasMoved) {
			/* A completed circle is a look, not a drop: snapshot the circled
			   area and answer in the bubble (see thejawnCompanionCircleLook). */
			if (circled) {
				thejawnCompanionSuppressClickUntil = Date.now() + 350;
				return;
			}
			/* A fling is the old pseudonym gesture: a quick, fast throw. It
			   opens the chat panel instead of only choosing a new spot. Only
			   the drag's duration decides, so a long, fast drag is a drag. */
			var duration = Math.max(1, Date.now() - startedAt);
			var flung = thejawnCompanionIsFling(movedPx, duration);
			if (flung) {
				/* The throw is a gesture, not a new home. Boomerang him back
				   to where the drag began: otherwise the chat would leave him
				   at the edge (or under the Guide panel that just opened),
				   which is exactly where a person loses him. The Guide panel
				   is a window to the avoidance pass, so if it opens over this
				   spot he steps out from under it. A second fling closes the
				   panel the first one opened. */
				thejawnCompanionLog('fling-return to=' + Math.round(homeLeft) + ',' + Math.round(homeTop));
				thejawnCompanionRelocate(el, { left: homeLeft, top: homeTop }, { ms: 320, reflow: true });
				thejawnCompanionSuppressClickUntil = Date.now() + 350;
				thejawnCompanionToggle();
				return;
			}
			/* A drop is one of the three usual spots, and it is where he will
			   return to when a window that covered it moves away. */
			thejawnCompanionLog('drop from=' + Math.round(homeLeft) + ',' + Math.round(homeTop)
				+ ' to=' + Math.round(parseFloat(el.css('left')) || 0)
				+ ',' + Math.round(parseFloat(el.css('top')) || 0));
			thejawnCompanionRecordArea(el);
			/* A bubble left hanging where he was dragged to may now hang
			   off the glass; re-place it at the new edge. */
			if (typeof thejawnBubblePlace == 'function') { thejawnBubblePlace(el); }
			/* The click a touch browser synthesises after a drag must not open
			   the bubble. The distance is left standing (a new press clears it),
			   and this window covers the click either way. */
			thejawnCompanionSuppressClickUntil = Date.now() + 350;
		}
	};
	el.on('pointerup pointercancel', finish);
	/* A face is a picture; dragging it must move him, not drag an image. */
	el.on('dragstart', function (e) { e.preventDefault(); });
}

/* Resize him where he stands (Health's size select calls this live), then
   re-clamp against the glass at the new size and keep the spot. */
function thejawnCompanionSize(size) {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	/* A size change while he is off the glass brings him back at the new size
	   rather than clamping the hidden spot onto the screen. */
	if (thejawnCompanionHideState) { thejawnCompanionHideCancel(el); }
	var px = thejawnCompanionSizePx(size, el.attr('data-compact') === '1');
	el.attr('data-size', String(size || 'medium').toLowerCase());
	el.css({ width: px.w + 'px', height: px.h + 'px' });
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (isFinite(left) && isFinite(top)) {
		var placed = thejawnCompanionPlace(el, { left: left, top: top });
		if (placed && (placed.left !== Math.round(left) || placed.top !== Math.round(top))) {
			thejawnCompanionLog('move size from=' + Math.round(left) + ',' + Math.round(top)
				+ ' to=' + placed.left + ',' + placed.top + ' size=' + String(size || 'medium'));
		}
		thejawnCompanionSave(el);
	}
}

/* --- the speech bubble -----------------------------------------------------
   When he has something unprompted to say, the initiative tick writes the
   bubble row (after its claim, budget and padlock gates — never needy, at
   most the learned lines a day). This polls it while he is shown and offers
   the quick replies: Tell me more opens the associate on that line, More
   like this / Less often are the learned verdicts, × just settles it. */
var thejawnBubbleTimer = null;
var thejawnBubbleShownId = '';
var thejawnCompanionCharacterSeen = '';
var thejawnCompanionAppHostActive = false;

function thejawnBubbleEl() {
	return $('#thejawn_companion .thejawn_bubble');
}

/* The character on the glass right now. Shuffle's event sets it before the
   swap's transition finishes; otherwise the mounted rig names itself. */
function thejawnCompanionCharacterId() {
	if (thejawnCompanionCharacterSeen) { return thejawnCompanionCharacterSeen; }
	var el = thejawnCompanionEl();
	var svg = el.find('svg')[0];
	var id = svg ? String(svg.getAttribute('data-character') || '') : '';
	if (!id) {
		var choice = String(el.attr('data-character-choice') || '');
		if (choice && choice !== 'shuffle') { id = choice; }
	}
	return id;
}

/* An initiative agenda line was written in the old character's voice; once
   Shuffle has turned, showing it under the new name would put the last
   character's words in this one's mouth. Notices and health hints are not
   persona lines, so they stay. Pure, so a test drives it. */
function thejawnBubbleCharacterStale(bubble, character) {
	if (!bubble || String(bubble.kind || '') !== 'agenda') { return false; }
	var wrote = String(bubble.character || '');
	var now = String(character || '');
	return !!(wrote && now && wrote !== now);
}

/* The composer starts on one line and grows as the words wrap, using the
   associate's own sizing; a taller bubble is re-placed so it still hangs on
   the glass. */
function thejawnBubbleGrowInput(input) {
	var box = (input && input.jquery) ? input : $(input);
	if (!box.length || typeof assistantGrowInput != 'function') { return; }
	var before = box.outerHeight();
	assistantGrowInput(box);
	if (box.outerHeight() !== before) { thejawnBubblePlace(thejawnCompanionEl()); }
}

/* --- circle capture, context-aware tap and the shared thread ---------------
   A circle is captured first and kept in memory; the bubble offers Read,
   Copy, Screenshot, Translate and Detect without calling a model on capture.
   A tap asks the server what the front window is and offers its actions.
   Neither a circle nor an unsolicited line is a conversation turn. */
var thejawnBubbleCapture = null;
var thejawnBubbleLoading = false;
var thejawnBubbleOrigin = '';
var thejawnBubbleContext = null;
var thejawnBubbleContextSent = null;
var thejawnBubbleContextSeq = 0;
var thejawnBubbleThreadSeq = 0;
var thejawnBubbleSuggestTimer = null;
var thejawnBubbleSuggestSeq = 0;

function thejawnBubbleT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(String(text || '')) : String(text || '');
}

function thejawnBubbleCaptureActive() {
	return thejawnBubbleOrigin === 'circle' && (!!thejawnBubbleCapture || thejawnBubbleLoading);
}

function thejawnBubbleStatus(text) {
	var bubble = thejawnBubbleEl();
	if (!bubble.length) { return; }
	bubble.find('.thejawn_bubble_status').text(String(text || ''));
}

/* Put the bubble back into its ordinary chat shape: no capture, context or
   screenshot chooser rows. The capture state in memory is the caller's. */
function thejawnBubbleResetPanels(bubble) {
	bubble = bubble || thejawnBubbleEl();
	if (!bubble.length) { return; }
	thejawnBubbleContext = null;
	thejawnBubbleContextSent = null;
	thejawnBubbleContextSeq++;
	bubble.removeAttr('data-mode');
	bubble.find('.thejawn_bubble_capture, .thejawn_bubble_context, .thejawn_bubble_screenshot, .thejawn_screenshot_suggestions')
		.attr('hidden', 'hidden');
	bubble.find('.thejawn_bubble_row, .thejawn_bubble_actions').removeAttr('hidden');
	bubble.find('.thejawn_bubble_context_label, .thejawn_bubble_context_detail, .thejawn_bubble_context_actions, .thejawn_screenshot_suggestions').empty();
	bubble.find('.thejawn_bubble_status').text('');
}

/* The house voice, the same path the bubble and associate use. */
function thejawnBubbleSpeak(text, kind) {
	text = $.trim(String(text == null ? '' : text));
	if (!text) { return; }
	kind = String(kind || 'answer');
	if (typeof assistantSpeak === 'function') { assistantSpeak(text, kind); return; }
	$.post('/manager/assistant/say', { text: text.slice(0, 800), kind: kind });
}

/* The capture request body for detect/read/translate: text when there is text,
   otherwise the captured image (already a data URI or raw base64). Pure so a
   test can drive it. */
function thejawnBubbleCapturePayload(op) {
	var capture = thejawnBubbleCapture || {};
	var data = { op: String(op || '') };
	if (capture.shape) { data.shape = String(capture.shape); }
	if (capture.kind === 'text' && capture.text) {
		data.text = String(capture.text);
	}
	else if (capture.image && capture.image.data) {
		var mime = String(capture.image.mime || 'image/png');
		data.image = 'data:' + mime + ';base64,' + String(capture.image.data);
	}
	return data;
}

function thejawnBubbleShowCapture(capture, statusText) {
	capture = capture || thejawnBubbleCapture;
	if (!capture) { return false; }
	var el = thejawnBubbleEl();
	if (!el.length) { return false; }
	thejawnBubbleOrigin = 'circle';
	thejawnBubbleLoading = false;
	thejawnBubbleShownId = '';
	thejawnBubbleHiddenId = '';
	thejawnBubbleChatClear(el);
	thejawnBubbleResetPanels(el);
	el.attr('data-mode', 'capture');
	el.find('.thejawn_bubble_capture').removeAttr('hidden');
	el.find('.thejawn_bubble_row, .thejawn_bubble_actions').attr('hidden', 'hidden');
	el.attr('data-kind', 'capture');
	el.attr('data-bubble-id', '');
	el.attr('data-character', '');
	el.find('.thejawn_bubble_more, .thejawn_bubble_less, .thejawn_bubble_up, .thejawn_bubble_down').css('display', 'none');
	var preview = statusText || thejawnBubbleT('Captured');
	if (!statusText && capture.kind === 'text' && capture.text) {
		var words = String(capture.text).replace(/\s+/g, ' ').replace(/^\s+|\s+$/g, '');
		if (words.length > 160) { words = words.slice(0, 160) + '…'; }
		if (words) { preview = thejawnBubbleT('Captured') + ': ' + words; }
	}
	el.find('.thejawn_bubble_text').text(preview);
	el.removeAttr('hidden');
	thejawnBubbleGrowInput(el.find('.thejawn_bubble_input').first());
	thejawnBubblePlace(thejawnCompanionEl());
	thejawnCompanionRefreshAttentive();
	thejawnBubbleIdleClear();
	return true;
}

function thejawnBubbleCopied(ok) {
	thejawnBubbleStatus(thejawnBubbleT(ok ? 'Copied.' : 'I could not copy that.'));
}

function thejawnBubbleExecCopy(text) {
	try {
		if (typeof document == 'undefined' || !document.body || !document.execCommand) { return false; }
		var ta = document.createElement('textarea');
		ta.value = String(text || '');
		ta.setAttribute('readonly', '');
		ta.style.position = 'fixed';
		ta.style.left = '-9999px';
		ta.style.top = '0';
		document.body.appendChild(ta);
		ta.select();
		var ok = false;
		try { ok = document.execCommand('copy'); } catch (e) { ok = false; }
		document.body.removeChild(ta);
		return !!ok;
	} catch (e) { return false; }
}

function thejawnBubbleCopyText(text) {
	text = String(text == null ? '' : text);
	if (!text) { return; }
	var clip = (typeof navigator != 'undefined' && navigator.clipboard && navigator.clipboard.writeText) ? navigator.clipboard : null;
	if (clip) {
		try {
			var p = clip.writeText(text);
			if (p && typeof p.then === 'function') {
				p.then(function () { thejawnBubbleCopied(true); }, function () {
					if (thejawnBubbleExecCopy(text)) { thejawnBubbleCopied(true); }
					else { thejawnBubbleCopied(false); }
				});
			}
			else { thejawnBubbleCopied(true); }
			return;
		} catch (e) { /* fall through to execCommand */ }
	}
	if (thejawnBubbleExecCopy(text)) { thejawnBubbleCopied(true); }
	else { thejawnBubbleCopied(false); }
}

function thejawnBubbleCopyImage(image) {
	if (!image || !image.data) { return; }
	var mime = String(image.mime || 'image/png');
	var data = String(image.data);
	var finish = function (blob) {
		if (!blob) { thejawnBubbleCopied(false); return; }
		try {
			if (typeof ClipboardItem == 'undefined' || typeof navigator == 'undefined'
				|| !navigator.clipboard || !navigator.clipboard.write) {
				thejawnBubbleCopied(false);
				return;
			}
			var item = new ClipboardItem({ 'image/png': blob });
			var p = navigator.clipboard.write([item]);
			if (p && typeof p.then === 'function') {
				p.then(function () { thejawnBubbleCopied(true); }, function () { thejawnBubbleCopied(false); });
			}
			else { thejawnBubbleCopied(true); }
		} catch (e) { thejawnBubbleCopied(false); }
	};
	try {
		var img = new Image();
		img.onload = function () {
			try {
				var canvas = document.createElement('canvas');
				var w = img.naturalWidth || img.width || image.width || 1;
				var h = img.naturalHeight || img.height || image.height || 1;
				canvas.width = w;
				canvas.height = h;
				var ctx = canvas.getContext('2d');
				if (!ctx) { finish(null); return; }
				ctx.drawImage(img, 0, 0, w, h);
				if (canvas.toBlob) { canvas.toBlob(finish, 'image/png'); }
				else { finish(null); }
			} catch (e) { finish(null); }
		};
		img.onerror = function () { finish(null); };
		img.src = 'data:' + mime + ';base64,' + data;
	} catch (e) { finish(null); }
}

function thejawnBubbleCopyCapture(capture) {
	capture = capture || thejawnBubbleCapture;
	if (!capture) { return; }
	if (capture.kind === 'text') {
		if (capture.text) { thejawnBubbleCopyText(capture.text); }
		return;
	}
	if (capture.image && capture.image.data) { thejawnBubbleCopyImage(capture.image); return; }
	if (capture.text) { thejawnBubbleCopyText(capture.text); }
}

function thejawnBubbleScreenshotShow(capture) {
	capture = capture || thejawnBubbleCapture;
	if (!capture) { return; }
	if (!capture.image || !capture.image.data) {
		thejawnBubbleStatus(thejawnBubbleT('No picture to save.'));
		return;
	}
	var el = thejawnBubbleEl();
	if (!el.length) { return; }
	var row = el.find('.thejawn_bubble_screenshot').first();
	if (!row.length) { return; }
	row.find('.thejawn_screenshot_suggestions').attr('hidden', 'hidden').empty();
	row.find('.thejawn_screenshot_app').val('').removeAttr('data-app');
	row.removeAttr('hidden');
	thejawnBubbleStatus('');
	row.find('.thejawn_screenshot_app').first().focus();
}

function thejawnBubbleSuggestFetch(q) {
	var el = thejawnBubbleEl();
	if (!el.length) { return; }
	var box = el.find('.thejawn_screenshot_suggestions').first();
	if (!box.length) { return; }
	var seq = ++thejawnBubbleSuggestSeq;
	$.ajax({
		url: '/manager/thejawn/apps/suggest', type: 'GET', dataType: 'json',
		data: { q: String(q || ''), limit: 6 },
		success: function (r) {
			if (seq !== thejawnBubbleSuggestSeq) { return; }
			var apps = (r && r.ok && r.apps && Object.prototype.toString.call(r.apps) === '[object Array]') ? r.apps : [];
			thejawnBubbleSuggestRender(box, apps);
		}
	});
}

function thejawnBubbleSuggestRender(box, apps) {
	if (!box || !box.length) { return; }
	box.empty();
	if (!apps || !apps.length) { box.attr('hidden', 'hidden'); return; }
	for (var i = 0; i < apps.length; i++) {
		var row = apps[i] || {};
		var app = String(row.app || '');
		if (!app) { continue; }
		var title = String(row.title || app);
		var btn = $('<button type="button" class="thejawn_screenshot_suggestion"></button>')
			.attr('data-app', app).attr('data-title', title)
			.attr('aria-label', title).attr('hint', title).text(title);
		box.append(btn);
	}
	if (box.children().length) { box.removeAttr('hidden'); }
	else { box.attr('hidden', 'hidden'); }
}

function thejawnBubbleScreenshotSave() {
	var el = thejawnBubbleEl();
	var capture = thejawnBubbleCapture;
	if (!el.length || !capture) { return; }
	if (!capture.image || !capture.image.data) {
		thejawnBubbleStatus(thejawnBubbleT('No picture to save.'));
		return;
	}
	var row = el.find('.thejawn_bubble_screenshot').first();
	var input = row.find('.thejawn_screenshot_app').first();
	var chosen = String(input.attr('data-app') || '');
	var typed = $.trim(String(input.val() || ''));
	var app = chosen || typed;
	var data = {
		image: 'data:' + String(capture.image.mime || 'image/png') + ';base64,' + String(capture.image.data),
		shape: capture.shape || 'circle'
	};
	if (app) { data.app = app; }
	var btn = row.find('.thejawn_screenshot_save').first();
	btn.prop('disabled', true);
	thejawnBubbleStatus(thejawnBubbleT('Saving…'));
	$.ajax({
		url: '/manager/thejawn/capture/save', type: 'POST', dataType: 'json', data: data,
		success: function (r) {
			btn.prop('disabled', false);
			if (!r || !r.ok) {
				thejawnBubbleStatus((r && r.error) || thejawnBubbleT('I could not save that.'));
				return;
			}
			row.attr('hidden', 'hidden');
			row.find('.thejawn_screenshot_suggestions').attr('hidden', 'hidden').empty();
			var name = String(r.app_name || r.app || '');
			if (!name || r.unclaimed || name.toLowerCase() === 'camera') { name = thejawnBubbleT('Camera'); }
			thejawnBubbleStatus(thejawnBubbleT('Saved to') + ' ' + name);
		},
		error: function () {
			btn.prop('disabled', false);
			thejawnBubbleStatus(thejawnBubbleT('I could not save that.'));
		}
	});
}

function thejawnBubbleCaptureAction(op) {
	var capture = thejawnBubbleCapture;
	if (!capture) { return; }
	op = String(op || '');
	if (op === 'copy') { thejawnBubbleCopyCapture(capture); return; }
	if (op === 'screenshot') { thejawnBubbleScreenshotShow(capture); return; }
	if (op !== 'detect' && op !== 'read' && op !== 'translate') { return; }
	var data = thejawnBubbleCapturePayload(op);
	if (!data.text && !data.image) {
		thejawnBubbleStatus(thejawnBubbleT('Nothing to look at.'));
		return;
	}
	thejawnBubbleStatus(thejawnBubbleT('Working…'));
	$.ajax({
		url: '/manager/sound/wake/look', type: 'POST', dataType: 'json', data: data,
		success: function (r) {
			if (thejawnBubbleCapture !== capture) { return; }
			if (!r || !r.ok) {
				thejawnBubbleStatus((r && r.error) || thejawnBubbleT('I could not look at that just now.'));
				return;
			}
			var out = (op === 'translate') ? String(r.translation || r.text || '') : String(r.text || '');
			if (!out) { thejawnBubbleStatus(thejawnBubbleT('Nothing came back.')); return; }
			thejawnBubbleStatus('');
			var el = thejawnBubbleEl();
			el.find('.thejawn_bubble_text').text(out);
			thejawnBubblePlace(thejawnCompanionEl());
			if (op === 'read' && r.speak) { thejawnBubbleSpeak(out, 'answer'); }
		},
		error: function () {
			if (thejawnBubbleCapture === capture) {
				thejawnBubbleStatus(thejawnBubbleT('I could not look at that just now.'));
			}
		}
	});
}

/* The front web window, when one is open: its title and iframe address ride
   the context so the server can offer the website actions. */
function thejawnBubbleWebUrl() {
	var url = '';
	try {
		var wt = $('#web_title').first();
		if (wt.length) { url = $.trim(String(wt.val() || wt.text() || '')); }
		if (!url && typeof document !== 'undefined' && document.querySelector) {
			var ifr = document.querySelector('.web_browser_iframe');
			if (ifr && ifr.src) { url = String(ifr.src); }
		}
		if (!url && typeof document !== 'undefined' && document.querySelector) {
			var b = document.querySelector('[id^="browser_"]');
			if (b && b.src) { url = String(b.src); }
		}
		if (!url) {
			var web = $('.web_browser_iframe').first();
			if (web.length && web.attr('src')) { url = String(web.attr('src')); }
		}
	} catch (e) { url = ''; }
	return url;
}

/* Text selected inside the front web window: the site is served from the
   same origin through /manager/browser, so its iframe selection can be read
   here when the person picked words on the page. Falls back to this page's
   own selection. */
function thejawnBubbleWebSelection() {
	var out = '';
	try {
		var frames = document.querySelectorAll('.web_browser_iframe, [id^="browser_"]');
		for (var i = 0; i < frames.length && !out; i++) {
			try {
				var win = frames[i].contentWindow;
				if (win && win.getSelection) { out = String(win.getSelection().toString() || ''); }
			} catch (e) { /* cross-origin or detached frame */ }
		}
	} catch (e) { out = ''; }
	if (!out) {
		try { out = (typeof window !== 'undefined' && window.getSelection) ? String(window.getSelection().toString() || '') : ''; } catch (e) { out = ''; }
	}
	return $.trim(out);
}

function thejawnBubbleContextNow() {
	var ctx = {};
	try { if (typeof helpContextNow === 'function') { ctx = helpContextNow() || {}; } } catch (e) { ctx = {}; }
	try { ctx = $.extend({}, ctx); } catch (e) { ctx = (ctx && typeof ctx === 'object') ? ctx : {}; }
	var url = thejawnBubbleWebUrl();
	if (url) {
		ctx.url = url;
		if (!ctx.app) { ctx.app = 'web'; }
	}
	var site = $('#website_title').first();
	if (site.length) {
		var site_title = $.trim(String(site.text() || ''));
		if (site_title && (!ctx.title || String(ctx.app || '') === 'web')) { ctx.title = site_title; }
	}
	var selection = thejawnBubbleWebSelection();
	if (selection.length > 1000) { selection = selection.slice(0, 1000); }
	if (selection) { ctx.selection = selection; }
	var character = (typeof thejawnCompanionCharacterId === 'function') ? thejawnCompanionCharacterId() : '';
	if (character) { ctx.character = character; }
	return ctx;
}

function thejawnBubbleContextFetch() {
	var bubble = thejawnBubbleEl();
	if (!bubble.length || thejawnBubbleCaptureActive() || thejawnBubbleOrigin === 'circle') { return; }
	var ctx = thejawnBubbleContextNow();
	var seq = ++thejawnBubbleContextSeq;
	$.ajax({
		url: '/manager/thejawn/context', type: 'POST', dataType: 'json',
		data: { context: JSON.stringify(ctx) },
		success: function (r) {
			if (seq !== thejawnBubbleContextSeq) { return; }
			if (!r || !r.ok) { return; }
			if (thejawnBubbleCaptureActive() || thejawnBubbleOrigin === 'circle') { return; }
			var el = thejawnBubbleEl();
			if (!el.length || el.attr('hidden')) { return; }
			thejawnBubbleContext = r;
			thejawnBubbleContextSent = ctx;
			thejawnBubbleRenderContext(r, ctx);
		}
	});
}

function thejawnBubbleRenderContext(r, sent) {
	var el = thejawnBubbleEl();
	if (!el.length) { return; }
	var row = el.find('.thejawn_bubble_context').first();
	if (!row.length) { return; }
	var label = String((r && r.label) || '');
	var detail = String((r && r.detail) || '');
	var actions = (r && r.actions && Object.prototype.toString.call(r.actions) === '[object Array]') ? r.actions : [];
	row.find('.thejawn_bubble_context_label').text(label ? thejawnBubbleT(label) : '');
	row.find('.thejawn_bubble_context_detail').text(detail ? thejawnBubbleT(detail) : '');
	var box = row.find('.thejawn_bubble_context_actions').empty();
	for (var i = 0; i < actions.length; i++) {
		var action = actions[i] || {};
		if (!action.id && !action.op) { continue; }
		var text = thejawnBubbleT(String(action.label || action.id || action.op || ''));
		var btn = $('<button type="button" class="thejawn_bubble_context_act"></button>')
			.attr('data-context-op', String(action.op || action.id || ''))
			.attr('aria-label', text).attr('hint', text).text(text)
			.data('thejawnAction', action);
		box.append(btn);
	}
	if (!label && !detail && !box.children().length) {
		row.attr('hidden', 'hidden');
		return;
	}
	row.removeAttr('hidden');
	thejawnBubblePlace(thejawnCompanionEl());
}

function thejawnBubbleWebMeasure(action, ctx) {
	action = action || {};
	ctx = ctx || {};
	/* The manager page owns the Web window: this restores and raises it and
	   starts its own measure toggle, whether the window was behind another,
	   minimised, or the page had been away; with a site URL and no window it
	   opens the site in a real Web window first. */
	if (typeof window.jawnosWebMeasureOpen === 'function') {
		var status = String(window.jawnosWebMeasureOpen({
			url: String(action.url || ctx.url || ''),
			app: String(action.app || ''),
			title: String(action.title || ctx.title || '')
		}) || '');
		if (status === 'clicked' || status === 'already') {
			thejawnBubbleStatus(thejawnBubbleT('Choose the value to measure on the page.'));
			return;
		}
		if (status === 'opening') {
			thejawnBubbleStatus(thejawnBubbleT('Opening the website…'));
			return;
		}
		thejawnBubbleStatus(thejawnBubbleT('Open a website in Web to use its data as a measure.'));
		return;
	}
	var toggle = $('#web_measure_toggle');
	if (toggle.length) {
		if (toggle.attr('toggle') !== 'on') { toggle.trigger('click'); }
		thejawnBubbleStatus(thejawnBubbleT('Choose the value to measure on the page.'));
		return;
	}
	thejawnBubbleStatus(thejawnBubbleT('Open a website in Web to use its data as a measure.'));
}

function thejawnBubbleWebSave(action, ctx) {
	action = action || {};
	ctx = ctx || {};
	var text = String(action.text || ctx.selection || '');
	if (!text) { text = thejawnBubbleWebSelection(); }
	text = $.trim(text);
	if (!text) {
		thejawnBubbleStatus(thejawnBubbleT('Select the text you want to save first.'));
		return;
	}
	thejawnBubbleStatus(thejawnBubbleT('Saving…'));
	$.ajax({
		url: '/manager/note_save', type: 'POST', dataType: 'json',
		data: { text: text, category: '', timestamp: Date.now() },
		success: function (r) {
			if (r && (r.ok === 0 || r.error)) {
				thejawnBubbleStatus((r && r.error) || thejawnBubbleT('I could not save that.'));
				return;
			}
			thejawnBubbleStatus(thejawnBubbleT('Saved to Notes.'));
		},
		error: function () { thejawnBubbleStatus(thejawnBubbleT('I could not save that.')); }
	});
}

function thejawnBubbleContextAct(action, button) {
	action = action || {};
	var op = String(action.op || action.id || '');
	if (!op) { return; }
	var ctx = thejawnBubbleContextSent || {};
	if (op === 'web_measure') { thejawnBubbleWebMeasure(action, ctx); return; }
	if (op === 'web_save') { thejawnBubbleWebSave(action, ctx); return; }
	if (op !== 'reconcile' && op !== 'save_transcript' && op !== 'save_selection'
		&& op !== 'translate_selection' && op !== 'read_selection') {
		thejawnBubbleStatus(thejawnBubbleT('I do not know how to do that.'));
		return;
	}
	var data = { op: op };
	var pack = String(action.package || ctx.package || '');
	var app = String(action.app || ctx.app || '');
	var text = String(action.text || ctx.selection || ctx.text || '');
	var to = String(action.to || '');
	if (pack) { data.package = pack; }
	if (app) { data.app = app; }
	if (text) { data.text = text; }
	if (to) { data.to = to; }
	if (action.account) { data.account = String(action.account); }
	var btn = (button && button.jquery) ? button : $();
	if (btn.length) { btn.prop('disabled', true); }
	thejawnBubbleStatus(thejawnBubbleT('Working…'));
	$.ajax({
		url: '/manager/thejawn/context/act', type: 'POST', dataType: 'json', data: data,
		success: function (r) {
			if (btn.length) { btn.prop('disabled', false); }
			if (!r || r.ok === 0 || r.error) {
				thejawnBubbleStatus((r && r.error) || thejawnBubbleT('That action could not be completed.'));
				return;
			}
			if (r.suggestions) { thejawnSuggestionsApply(r.suggestions); }
			var msg = '';
			if (op === 'translate_selection') { msg = String(r.translation || r.text || thejawnBubbleT('Translated.')); }
			else if (op === 'read_selection') {
				msg = String(r.text || '');
				if (r.speak) { thejawnBubbleSpeak(msg || text, 'answer'); }
			}
			else if (r.text) { msg = String(r.text); }
			else if (op === 'reconcile') { msg = thejawnBubbleT('Checked.'); }
			else { msg = thejawnBubbleT('Saved.'); }
			thejawnBubbleStatus(msg);
		},
		error: function () {
			if (btn.length) { btn.prop('disabled', false); }
			thejawnBubbleStatus(thejawnBubbleT('That action could not be completed.'));
		}
	});
}

/* The bubble and the Guide panel share the thejawn_bubble thread with the
   other devices. Merge the archive's last turns with what this page already
   holds without replacing a longer local thread with an older archived one. */
function thejawnBubbleTurnSame(a, b) {
	if (!a || !b) { return false; }
	return String(a.role || '') === String(b.role || '')
		&& String(a.content || '') === String(b.content || '');
}

function thejawnBubbleThreadMerge(local, remote) {
	var clean = function (rows) {
		var out = [];
		rows = (rows && Object.prototype.toString.call(rows) === '[object Array]') ? rows : [];
		for (var i = 0; i < rows.length; i++) {
			var m = rows[i] || {};
			out.push({ role: String(m.role || ''), content: String(m.content || '') });
		}
		return out;
	};
	var l = clean(local);
	var r = clean(remote);
	if (!r.length) { return l; }
	if (!l.length) { return r; }
	var lLast = l[l.length - 1];
	var rLast = r[r.length - 1];
	if (thejawnBubbleTurnSame(lLast, rLast)) {
		if (r.length > l.length) {
			var match = true;
			for (var k = 0; k < l.length; k++) {
				if (!thejawnBubbleTurnSame(l[k], r[r.length - l.length + k])) { match = false; break; }
			}
			if (match) { return r; }
		}
		return l;
	}
	for (var i = r.length - 1; i >= 0; i--) {
		if (thejawnBubbleTurnSame(r[i], lLast)) { return r; }
	}
	for (var j = l.length - 1; j >= 0; j--) {
		if (thejawnBubbleTurnSame(l[j], rLast)) { return l; }
	}
	return r;
}

function thejawnBubbleThreadLoad() {
	if (thejawnBubbleCaptureActive() || thejawnBubbleOrigin === 'circle') { return; }
	var character = (typeof thejawnCompanionCharacterId === 'function') ? thejawnCompanionCharacterId() : '';
	var seq = ++thejawnBubbleThreadSeq;
	var data = { limit: 6 };
	if (character) { data.character = character; }
	$.ajax({
		url: '/manager/thejawn/thread', type: 'GET', dataType: 'json', data: data,
		success: function (r) {
			if (seq !== thejawnBubbleThreadSeq) { return; }
			if (thejawnBubbleCaptureActive() || thejawnBubbleOrigin === 'circle') { return; }
			if (!r || !r.ok) { return; }
			var turns = (r.turns && Object.prototype.toString.call(r.turns) === '[object Array]') ? r.turns : [];
			if (!turns.length) { return; }
			thejawnBubbleThreadApply(turns);
		}
	});
}

function thejawnBubbleThreadPanelSync() {
	if (typeof assistantThread !== 'function' || typeof assistantOpenThread !== 'function') { return; }
	var panel = $('.assistant_view').filter(function () {
		return (String($(this).attr('conversation') || '') === 'thejawn_bubble');
	}).first();
	if (!panel.length) { return; }
	var held = assistantThread(panel) || [];
	if (thejawnBubbleThread.length <= held.length) { return; }
	var draft = panel.find('.assistant_question').val();
	assistantOpenThread('thejawn_bubble', '', thejawnBubbleThread);
	if (draft) { panel.find('.assistant_question').val(draft); }
}

function thejawnBubbleThreadApply(turns) {
	if (thejawnBubbleCaptureActive() || thejawnBubbleOrigin === 'circle') { return false; }
	if (!turns || !turns.length) { return false; }
	var merged = thejawnBubbleThreadMerge(thejawnBubbleThread, turns);
	if (!merged.length) { return false; }
	thejawnBubbleThread = merged.slice(-60);
	var pairs = thejawnBubblePairs();
	var last = pairs.length ? pairs[pairs.length - 1] : null;
	if (last) {
		if (last.reply) { thejawnBubbleLastReplyText = last.reply; }
		if (!thejawnBubbleLastExchangeAt) { thejawnBubbleLastExchangeAt = Date.now(); }
		thejawnBubbleRememberLast();
	}
	thejawnBubbleThreadPanelSync();
	var bubble = thejawnBubbleEl();
	if (!bubble.length || bubble.attr('hidden') || thejawnBubbleCaptureActive()) { return true; }
	if (thejawnBubbleChatOpen) { thejawnBubbleRenderTurns(); return true; }
	if (String(bubble.attr('data-kind') || '') === 'local') {
		thejawnBubbleChatShow(bubble);
		thejawnBubblePlace(thejawnCompanionEl());
	}
	return true;
}

/* The panel's Back to bubble returns the last couple exchanges from its live
   thread, unless the bubble was showing a circle capture, which it restores
   instead. The circle capture never enters the conversation thread. */
function thejawnBubbleFromPanel(thread) {
	var el = thejawnBubbleEl();
	if (!el.length) { return false; }
	if (thejawnBubbleOrigin === 'circle' && (thejawnBubbleCapture || thejawnBubbleLoading)) {
		if (thejawnBubbleCapture) { return thejawnBubbleShowCapture(thejawnBubbleCapture); }
		thejawnBubbleShowLocal(thejawnBubbleT('Looking…'), false, true, true);
		return true;
	}
	var clean = [];
	var list = (thread && Object.prototype.toString.call(thread) === '[object Array]') ? thread : [];
	for (var i = 0; i < list.length; i++) {
		var m = list[i] || {};
		var role = String(m.role || '');
		var content = String(m.content || '');
		if (!content) { continue; }
		if (role === 'user') { clean.push({ role: 'user', content: content }); }
		else if (role === 'assistant' && content.charAt(0) !== '{') { clean.push({ role: 'assistant', content: content }); }
	}
	if (clean.length) {
		thejawnBubbleThread = clean.slice(-60);
		var pairs = thejawnBubblePairs();
		var last = pairs.length ? pairs[pairs.length - 1] : null;
		if (last && last.reply) { thejawnBubbleLastReplyText = last.reply; }
		thejawnBubbleLastExchangeAt = Date.now();
		thejawnBubbleRememberLast();
	}
	thejawnBubbleCapture = null;
	thejawnBubbleOrigin = '';
	thejawnBubbleLoading = false;
	thejawnBubbleShownId = '';
	thejawnBubbleHiddenId = '';
	if (!clean.length) { thejawnBubbleRestoreLast(); }
	thejawnBubbleResetPanels(el);
	el.attr('data-kind', 'local').attr('data-bubble-id', '').attr('data-character', '');
	el.find('.thejawn_bubble_more, .thejawn_bubble_less, .thejawn_bubble_up, .thejawn_bubble_down').css('display', 'none');
	if (thejawnBubblePairs().length) {
		thejawnBubbleChatShow(el);
	}
	else {
		el.find('.thejawn_bubble_text').text(thejawnGreetingPick(thejawnCompanionPersonaState()));
	}
	el.removeAttr('hidden');
	thejawnBubbleGrowInput(el.find('.thejawn_bubble_input').first());
	thejawnBubblePlace(thejawnCompanionEl());
	thejawnCompanionRefreshAttentive();
	thejawnBubbleIdleClear();
	el.find('.thejawn_bubble_input').first().focus();
	return true;
}

var thejawnBubbleChatOpen = false;
var thejawnBubbleChatSeq = 0;
/* The stamp the turn started at, so a client that outlived the request can ask
   the ledger for this turn (the server's followup path) instead of re-running
   it or reporting it lost. */
var thejawnBubbleSince = '';
/* The last exchange, kept so closing and reopening the bubble brings the
   same conversation back instead of a fresh greeting. The thread above
   carries the words to the Guide; this pair is what the bubble shows. */
var thejawnBubbleLastReplyText = '';
var thejawnBubbleLastExchangeAt = 0;
/* The last Guide line the poll saw, held or shown: tapping him shows this
   (when it is newer than the last exchange) instead of a canned greeting. */
var thejawnBubbleLastLineId = '';
var thejawnBubbleLastLineText = '';
var thejawnBubbleLastLineKind = '';
var thejawnBubbleLastLineTs = 0;
var thejawnBubbleLineTappedId = '';
var thejawnBubbleLastRestored = false;
var THEJAWN_BUBBLE_LAST_KEY = 'jawnos.tjawn.bubble.last';

function thejawnBubbleRememberLast() {
	try {
		if (typeof localStorage == 'undefined') { return; }
		var pairs = (typeof thejawnBubblePairs == 'function') ? thejawnBubblePairs() : [];
		var prev = pairs.length > 1 ? pairs[pairs.length - 2] : null;
		localStorage.setItem(THEJAWN_BUBBLE_LAST_KEY, JSON.stringify({
			you: thejawnBubbleLastSaid(),
			reply: thejawnBubbleLastReplyText,
			at: thejawnBubbleLastExchangeAt,
			prevYou: prev ? prev.you : '',
			prevReply: prev ? prev.reply : ''
		}));
	} catch (e) { /* private mode etc: in-memory thread still persists */ }
}

function thejawnBubbleRestoreLast() {
	if (thejawnBubbleLastRestored) { return; }
	thejawnBubbleLastRestored = true;
	try {
		if (typeof localStorage == 'undefined') { return; }
		var saved = JSON.parse(localStorage.getItem(THEJAWN_BUBBLE_LAST_KEY) || 'null');
		if (!saved) { return; }
		if (typeof thejawnBubbleThread == 'object' && !thejawnBubbleThread.length) {
			if (saved.prevYou) { thejawnBubbleThread.push({ role: 'user', content: String(saved.prevYou) }); }
			if (saved.prevReply) { thejawnBubbleThread.push({ role: 'assistant', content: String(saved.prevReply) }); }
		}
		if (saved.you && typeof thejawnBubbleThread == 'object' && !thejawnBubbleThread.length) {
			thejawnBubbleThread.push({ role: 'user', content: String(saved.you) });
		}
		else if (saved.you && typeof thejawnBubbleThread == 'object'
			&& thejawnBubbleThread.length && saved.prevYou
			&& String((thejawnBubbleThread[thejawnBubbleThread.length - 1] || {}).content || '') !== String(saved.you)) {
			thejawnBubbleThread.push({ role: 'user', content: String(saved.you) });
		}
		thejawnBubbleLastExchangeAt = thejawnCompanionNum(saved.at, 0);
		if (saved.reply) {
			thejawnBubbleLastReplyText = String(saved.reply);
			if (typeof thejawnBubbleThread == 'object' && !thejawnBubbleThread.length) {
				thejawnBubbleThread.push({ role: 'assistant', content: String(saved.reply) });
			}
		}
	} catch (e) { /* a stale save must not break the bubble */ }
}

function thejawnBubbleRememberLine(bubble) {
	if (!bubble) { return; }
	var text = String(bubble.text || '');
	if (!text) { return; }
	thejawnBubbleLastLineId = String(bubble.id || '');
	thejawnBubbleLastLineText = text;
	thejawnBubbleLastLineKind = String(bubble.kind || '');
	thejawnBubbleLastLineTs = thejawnCompanionNum(bubble.ts, 0);
}

/* Whether a tap should show the last Guide line: there is one, and the
   person's last bubble exchange is not newer than it. */
function thejawnBubbleTapLine() {
	if (!thejawnBubbleLastLineText) { return false; }
	if (thejawnBubbleLastExchangeAt && thejawnBubbleLastLineTs
		&& thejawnBubbleLastLineTs < thejawnBubbleLastExchangeAt) { return false; }
	return true;
}

/* Clear the in-place chat so the next bubble is an initiative line or a
   greeting. A pending answer is invalidated with the sequence. */
function thejawnBubbleChatClear(bubble) {
	bubble = bubble || thejawnBubbleEl();
	thejawnBubbleChatOpen = false;
	thejawnBubbleChatSeq++;
	// The visible chat clears, but the thread and the staged proposal stay: the
	// person may hide the bubble and come back to finish the same thought.
	if (!bubble || !bubble.length) { return; }
	var chat = bubble.find('.thejawn_bubble_chat');
	if (chat.length) {
		chat.attr('hidden', 'hidden');
		chat.find('.thejawn_bubble_you, .thejawn_bubble_reply').text('');
	}
	bubble.find('.thejawn_bubble_text').removeAttr('hidden');
}

function thejawnBubbleChatShow(bubble) {
	var chat = bubble.find('.thejawn_bubble_chat');
	if (!chat.length) { return; }
	bubble.find('.thejawn_bubble_text').attr('hidden', 'hidden');
	bubble.find('.thejawn_bubble_more, .thejawn_bubble_less, .thejawn_bubble_up, .thejawn_bubble_down').css('display', 'none');
	chat.removeAttr('hidden');
	thejawnBubbleChatOpen = true;
	/* Engaged chat is sticky: no idle timeout under the person. */
	thejawnBubbleIdleClear();
	thejawnBubbleRenderTurns();
}

/* The last line the person typed, for the "you" row under his answer. The
   bubble shows the last two turns: his answer above, the person's below. */
function thejawnBubbleLastSaid() {
	for (var i = thejawnBubbleThread.length - 1; i >= 0; i--) {
		var m = thejawnBubbleThread[i] || {};
		if (m.role === 'user') { return String(m.content || ''); }
	}
	return '';
}

/* The thread as exchanges: each user line with the assistant answer that
   followed it. The bubble shows the last two pairs. Pure. */
function thejawnBubblePairs() {
	var pairs = [];
	var cur = null;
	for (var i = 0; i < thejawnBubbleThread.length; i++) {
		var m = thejawnBubbleThread[i] || {};
		var c = String(m.content || '');
		if (m.role === 'user') {
			cur = { you: c, reply: '' };
			pairs.push(cur);
		}
		else if (m.role === 'assistant' && c && c.charAt(0) !== '{' && cur && !cur.reply) {
			cur.reply = c;
		}
	}
	return pairs;
}

function thejawnBubbleRenderTurns() {
	var bubble = thejawnBubbleEl();
	if (!bubble.length) { return; }
	thejawnBubbleRestoreLast();
	var pairs = thejawnBubblePairs();
	var last = pairs.length ? pairs[pairs.length - 1] : null;
	var prev = pairs.length > 1 ? pairs[pairs.length - 2] : null;
	var chat = bubble.find('.thejawn_bubble_chat');
	var said = (last && last.you) || thejawnBubbleLastSaid();
	if (said) { chat.find('.thejawn_bubble_you:not(.thejawn_bubble_prev)').text(said); }
	var reply = thejawnBubbleLastReplyText || (last && last.reply) || '';
	if (reply) { chat.find('.thejawn_bubble_reply:not(.thejawn_bubble_prev)').text(reply); }
	chat.find('.thejawn_bubble_prev').css('display', prev ? '' : 'none');
	if (prev) {
		chat.find('.thejawn_bubble_you.thejawn_bubble_prev').text(prev.you);
		chat.find('.thejawn_bubble_reply.thejawn_bubble_prev').text(prev.reply);
	}
}

function thejawnBubbleChatReply(text) {
	var bubble = thejawnBubbleEl();
	if (!bubble.length) { return; }
	thejawnBubbleLastReplyText = String(text || '');
	thejawnBubbleLastExchangeAt = Date.now();
	thejawnBubbleRememberLast();
	var chat = bubble.find('.thejawn_bubble_chat');
	chat.find('.thejawn_bubble_reply:not(.thejawn_bubble_prev)').text(String(text || ''));
	var said = thejawnBubbleLastSaid();
	if (said) { chat.find('.thejawn_bubble_you:not(.thejawn_bubble_prev)').text(said); }
	/* Fill in the previous exchange behind this one. */
	thejawnBubbleRenderTurns();
	thejawnBubblePlace(thejawnCompanionEl());
}

/* Settle a server initiative line the person answered in the bubble without
   hiding the bubble (the ack helper closes it, which would lose the chat). */
function thejawnBubbleConsumeLine() {
	var id = thejawnBubbleShownId;
	if (!id) { return; }
	$.ajax({
		url: '/manager/thejawn/bubble/ack',
		type: 'POST',
		dataType: 'json',
		data: { op: 'seen', id: id }
	});
	thejawnBubbleHiddenId = id;
	if (thejawnPendingNotice && thejawnPendingNotice.id === id) { thejawnPendingNotice = null; }
	thejawnBubbleShownId = '';
}

/* The bubble runs the same acting turn as the Guide's associate: the action
   endpoint, the same whitelisted executor, and the same staged proposal a
   "yes" saves. The prose ask route could only tell the person how to do
   something, never do it. */
var thejawnBubbleThread = [];
var thejawnBubbleStore = {};
var thejawnBubblePanel = {
	data: function (key, value) {
		if (arguments.length > 1) { thejawnBubbleStore[key] = value; return this; }
		return thejawnBubbleStore[key];
	},
	removeData: function (key) { delete thejawnBubbleStore[key]; return this; }
};

/* Only the turn in progress: the newest USER line and everything after it.
   The server rebuilds the rest of the thread from the synced guide_turn
   archive, so the bubble no longer re-sends its history on every step. The
   act loop still carries the tool and assistant lines that belong to this
   turn, because the next step answers what this one observed. */
function thejawnBubbleWindow() {
	var start = 0;
	for (var i = thejawnBubbleThread.length - 1; i >= 0; i--) {
		var m = thejawnBubbleThread[i] || {};
		if (m.role === 'user') { start = i; break; }
	}
	return thejawnBubbleThread.slice(start);
}

function thejawnBubbleAsk(said, seq) {
	thejawnBubbleSince = String(Date.now());
	thejawnBubbleThread.push({ role: 'user', content: String(said || '') });
	thejawnBubbleThread.splice(0, Math.max(0, thejawnBubbleThread.length - 60));
	// A confirmation is answered here, not by the model: the proposal is already
	// staged with a uuid, and a weak model could stage it again or lose the
	// thread entirely. "yes" promotes it, "no" discards it.
	if (typeof helpDoAction === 'function' && thejawnBubbleStore['staged']) {
		if (thejawnBubbleAffirmative(said)) { thejawnBubbleResolveStaged('promote', seq); return; }
		if (thejawnBubbleNegative(said)) { thejawnBubbleResolveStaged('discard', seq); return; }
	}
	thejawnBubbleStep(0, seq, null);
}

function thejawnBubbleAffirmative(text) {
	return /^\s*(?:yes|yeah|yep|yup|ok|okay|sure|please|please do|do it|go ahead|save it|save|confirm|book it|that'?s right)\b/i.test(String(text || ''));
}

function thejawnBubbleNegative(text) {
	return /^\s*(?:no|nope|don'?t|do not|cancel|discard|forget it)\b/i.test(String(text || ''));
}

function thejawnBubbleResolveStaged(action, seq) {
	var turn = thejawnBubbleStore['turn'] || null;
	helpDoAction({ action: action }, function (obs, friendly, result) {
		if (seq !== thejawnBubbleChatSeq) { return; }
		thejawnBubbleThread.push({ role: 'tool', content: obs || '' });
		if (friendly) { thejawnBubbleThread.push({ role: 'assistant', content: friendly }); }
		thejawnBubbleChatReply(friendly || obs || (action === 'promote' ? 'Saved.' : 'Discarded.'));
	}, turn, thejawnBubblePanel);
}

function thejawnBubbleStep(n, seq, run) {
	if (seq !== thejawnBubbleChatSeq) { return; }
	if (n >= 6) {
		thejawnBubbleChatReply((run && run.obs) || 'I did not finish that in a few steps.');
		return;
	}
	if (typeof helpDoAction !== 'function') {
		thejawnBubbleChatReply('The Guide is not ready in this window.');
		return;
	}
	var model = $.trim($('.assistant_model').first().text() || '');
	if (!model && $('#help_model').length) { model = $('#help_model').val() || ''; }
	/* A host that keeps the bubble outside the page (the phone overlay) knows
	   the house's selected model even when no Help window is mounted. */
	if (!model) { model = window.jawnosCompanionGuideModel || ''; }
	var context = (typeof helpContextNow === 'function') ? helpContextNow() : {};
	/* The thread follows the character the person is talking to. Send the one
	   on the glass so the key does not change when an app host (or a Shuffle
	   slot) makes the server resolve a different avatar. */
	var character = thejawnCompanionCharacterId();
	if (context && typeof context === 'object' && character) { context.character = character; }
	var bubble_data = {
		transcript: JSON.stringify(thejawnBubbleWindow()),
		context: JSON.stringify(context || {}),
		topic: '',
		conversation: 'thejawn_bubble',
		model: model,
		since: thejawnBubbleSince,
		// The Guide's request timer reads this: the bubble is its own front
		// door, and its thread name alone does not say who is speaking.
		source: 'companion',
		unlock: (context || {}).unlock || ''
	};
	// A few recent gaze samples, when eye tracking is on, so the Guide knows
	// which window the person was looking at. No sample is stored. Submitting
	// the turn refreshes the bounded camera session to cover the answer too.
	if (typeof window.jawnosFaceTurnSession === 'function') { window.jawnosFaceTurnSession(); }
	if (typeof window.jawnosGazeTurn === 'function') {
		var gaze_turn = window.jawnosGazeTurn();
		if (gaze_turn) { bubble_data.gaze = JSON.stringify(gaze_turn); }
	}
	$.ajax({
		url: '/manager/help/act',
		type: 'POST',
		dataType: 'json',
		timeout: 20000,
		data: bubble_data,
		success: function (r) {
			if (seq !== thejawnBubbleChatSeq) { return; }
			if (r && r.error) { thejawnBubbleChatReply(String(r.error)); return; }
			var a = (r && r.action) || {};
			if (a.action === 'say' || a.action === 'ask' || a.action === 'done') {
				var text = a.text || '';
				thejawnBubbleThread.push({ role: 'assistant', content: text });
				thejawnBubbleChatReply(text || thejawnGreetingWord('I did not get an answer.'));
				return;
			}
			// The same action twice is not a new attempt: answer with what the
			// first one observed rather than looping.
			var sig = (typeof helpActionSig === 'function') ? helpActionSig(a) : JSON.stringify(a);
			if (run && run.sig === sig) {
				thejawnBubbleChatReply(run.obs || 'I already tried that.');
				return;
			}
			thejawnBubbleThread.push({ role: 'assistant', content: JSON.stringify(a) });
			helpDoAction(a, function (obs, friendly, result) {
				if (seq !== thejawnBubbleChatSeq) { return; }
				result = result || { ok: false };
				obs = obs || '';
				if (result.staged && r && r.turn) { thejawnBubbleStore['turn'] = r.turn; }
				thejawnBubbleThread.push({ role: 'tool', content: obs });
				if (friendly) {
					thejawnBubbleThread.push({ role: 'assistant', content: friendly });
					thejawnBubbleChatReply(friendly);
					return;
				}
				var final = !!(r && r.final);
				// A staged write waits for the person's yes; a verified, terminal
				// or finalized action has done its work; anything else may be a
				// step on the way, so let the model name the next one.
				if (result.staged || result.verified
					|| (result.terminal && result.ok)
					|| (final && result.ok)) {
					thejawnBubbleChatReply(obs || 'Done.');
					return;
				}
				var nextOk = (result.ok && result.outcome !== 'unverified' && obs)
					? { obs: obs } : (run && run.lastOk);
				thejawnBubbleStep(n + 1, seq, { sig: sig, obs: obs, result: result, lastOk: nextOk });
			}, r && r.turn, thejawnBubblePanel);
		},
		error: function () {
			if (seq !== thejawnBubbleChatSeq) { return; }
			thejawnBubbleFollowup(seq, thejawnBubbleSince, thejawnBubbleLastUser(), 0);
		}
	});
}

/* The last user line of this turn, for the ledger's followup lookup. */
function thejawnBubbleLastUser() {
	for (var i = thejawnBubbleThread.length - 1; i >= 0; i--) {
		var m = thejawnBubbleThread[i] || {};
		if (m.role === 'user') { return String(m.content || ''); }
	}
	return '';
}

/* The request outlived the browser's patience: ask the turn ledger for the
   answer the house finished, rather than reporting the turn lost. The panel
   does the same (assistantFollowup); the bubble had only a dead-end line. */
function thejawnBubbleFollowup(seq, since, question, tries) {
	tries = tries || 0;
	if (tries >= 4) {
		thejawnBubbleChatReply(thejawnGreetingWord('I lost the Guide\'s answer. If that was a command, it may still have run.'));
		return;
	}
	setTimeout(function () {
		if (seq !== thejawnBubbleChatSeq) { return; }
		var context = (typeof helpContextNow === 'function') ? helpContextNow() : {};
		var character = thejawnCompanionCharacterId();
		if (context && typeof context === 'object' && character) { context.character = character; }
		$.ajax({
			url: '/manager/help/act', type: 'POST', dataType: 'json',
			data: {
				followup: 1,
				since: since,
				question: question || '',
				conversation: 'thejawn_bubble',
				topic: '',
				context: JSON.stringify(context || {})
			},
			success: function (r) {
				if (seq !== thejawnBubbleChatSeq) { return; }
				var a = (r && r.action) || {};
				if (a.action === 'say' && a.text) {
					thejawnBubbleThread.push({ role: 'assistant', content: a.text });
					thejawnBubbleChatReply(a.text);
					return;
				}
				thejawnBubbleFollowup(seq, since, question, tries + 1);
			},
			error: function () { thejawnBubbleFollowup(seq, since, question, tries + 1); }
		});
	}, tries === 0 ? 1500 : 2500);
}

function thejawnBubbleHide(force) {
	if (thejawnBubbleChatOpen && !force) { return; }
	thejawnBubbleIdleClear();
	var bubble = thejawnBubbleEl();
	if (bubble.length) { bubble.attr('hidden', 'hidden'); }
	thejawnBubbleChatClear(bubble);
	thejawnCompanionRefreshAttentive();
}

/* The band a soft keyboard takes off the foot of the glass: the in-app dock's
   published height while it is up (the same --soft_kb_h the search row reads),
   or a native keyboard that shrank the visual viewport without shrinking the
   layout viewport, as Android's adjustResize does. Returns pixels, else 0. */
function thejawnCompanionKeyboardLift() {
	if (typeof document === 'undefined') { return 0; }
	var innerH = (typeof window !== 'undefined' && window.innerHeight) ? window.innerHeight : 0;
	var body = document.body;
	if (body && body.classList && body.classList.contains('soft_kb_open')) {
		var h = 0;
		try {
			h = parseFloat(window.getComputedStyle(body).getPropertyValue('--soft_kb_h')) || 0;
		} catch (err) { h = 0; }
		if (!(h > 0)) {
			var dockTop = thejawnCompanionDockTop();
			if (dockTop && innerH > dockTop) { h = innerH - dockTop; }
		}
		if (h > 0) { return h; }
	}
	var view = thejawnCompanionVisualViewport();
	var bandBottom = thejawnCompanionNum(view.top, 0) + thejawnCompanionNum(view.h, 0);
	if (innerH > 0 && bandBottom > 0 && innerH - bandBottom > 120) {
		return innerH - bandBottom;
	}
	return 0;
}

/* Lift the bubble into the strip just above the keys while the keyboard is up,
   the same fixed strip the search row takes: pinned left and right, its foot on
   the keys' top edge. Returns true when the keys own its place; removing the
   class on the frame they go returns it to its own size beside his face. */
function thejawnBubbleAnchor(bubble, lift) {
	if (!bubble || !bubble.length) { return false; }
	var node = bubble[0];
	if (!(lift > 0)) {
		bubble.removeClass('thejawn_bubble_kb');
		if (node && node.style && node.style.removeProperty) { node.style.removeProperty('--thejawn_bubble_kb'); }
		return false;
	}
	bubble.addClass('thejawn_bubble_kb');
	if (node && node.style && node.style.setProperty) {
		node.style.setProperty('--thejawn_bubble_kb', Math.round(lift) + 'px');
	}
	return true;
}

/* Hang the bubble on the side of his face that stays on the glass and covers
   the fewest clickable controls. Called on show, after a drag and on resize; a
   hidden bubble has nothing to place. The glass is the visual viewport, so a
   phone keyboard's shorter pane counts as the edge; while the keys are up the
   bubble rides their top edge instead (the search row's lifted strip) so it
   never flashes while the keyed container resizes. */
function thejawnBubblePlace(el) {
	var bubble = el.find('.thejawn_bubble');
	if (!bubble.length || bubble.attr('hidden')) { return; }
	if (thejawnBubbleAnchor(bubble, thejawnCompanionKeyboardLift())) { return; }
	var view = thejawnCompanionVisualViewport();
	/* The in-app keyboard dock covers the foot of the glass without
	   shrinking the visual viewport; the bubble (and its input) must be
	   placed against the dock's top edge, not the viewport's foot. */
	var dockTop = thejawnCompanionDockTop();
	if (dockTop) {
		view = { w: view.w, h: Math.max(80, Math.min(view.h, dockTop - view.top)),
			top: view.top, left: view.left };
	}
	var rect = el[0].getBoundingClientRect();
	var obstacles = (typeof thejawnCompanionObstacles == 'function') ? thejawnCompanionObstacles(thejawnCompanionSearchOpen()) : { controls: [] };
	var controls = [];
	var rawControls = obstacles.controls || [];
	for (var i = 0; i < rawControls.length; i++) {
		var c = rawControls[i];
		controls.push({ left: c.left - view.left, top: c.top - view.top, right: c.right - view.left, bottom: c.bottom - view.top });
	}
	var windows = [];
	var rawWindows = (typeof thejawnCompanionWindows == 'function') ? thejawnCompanionWindows() : [];
	for (var w = 0; w < rawWindows.length; w++) {
		var r = rawWindows[w];
		windows.push({ left: r.left - view.left, top: r.top - view.top, right: r.right - view.left, bottom: r.bottom - view.top });
	}
	var placed = thejawnBubblePlacement(
		{ left: rect.left - view.left, top: rect.top - view.top, w: rect.width, h: rect.height },
		view.w, view.h,
		bubble.outerWidth() || 320, bubble.outerHeight() || 110,
		controls, windows);
	bubble.css({ left: placed.left + 'px', top: placed.top + 'px', bottom: 'auto', transform: 'none' });
	bubble.toggleClass('thejawn_bubble_above', placed.side === 'above');
	bubble.toggleClass('thejawn_bubble_below', placed.side === 'below');
	bubble.toggleClass('thejawn_bubble_left', placed.side === 'left');
	bubble.toggleClass('thejawn_bubble_right', placed.side === 'right');
	var node = bubble[0];
	if (node && node.style && node.style.setProperty) {
		node.style.setProperty('--thejawn-arrow-x', placed.arrowX + 'px');
		node.style.setProperty('--thejawn-arrow-y', placed.arrowY + 'px');
	}
}

/* The keyboard animates in after focus; wait it out, then step him above it.
   The animation outlasts a single beat on some phones, so settle again at
   each beat until it has landed: he must never be left covering the keys. */
function thejawnBubbleSettle() {
	var settle = function () {
		var el = thejawnCompanionEl();
		if (el.length) {
			thejawnCompanionKeepVisible(el);
			// The search row and the keyboard settle after the focus event, so a
			// cached read could still hold the old, hidden geometry. Read the
			// obstacles again before choosing a side for the bubble.
			thejawnCompanionObstaclesCache = { at: 0, controls: [], soft: [] };
			thejawnBubblePlace(el);
		}
	};
	setTimeout(settle, 280);
	setTimeout(settle, 650);
	setTimeout(settle, 1200);
}

$(window).on('resize', function () {
	var el = thejawnCompanionEl();
	if (el.length && el.css('display') !== 'none') { thejawnBubblePlace(el); }
});

var thejawnBubbleHiddenId = '';

/* An unsolicited bubble is not a permanent label: it goes away ten seconds
   after it appears unless the person touches it, types in it or hovers it.
   A bubble opened by tapping him never arms this timer. */
var thejawnBubbleIdleMs = 10000;
var thejawnBubbleIdleTimer = null;

function thejawnBubbleIdleClear() {
	clearTimeout(thejawnBubbleIdleTimer);
	thejawnBubbleIdleTimer = null;
}

function thejawnBubbleIdleArm() {
	thejawnBubbleIdleClear();
	var bubble = thejawnBubbleEl();
	if (!bubble.length || bubble.attr('hidden')) { return; }
	thejawnBubbleIdleTimer = setTimeout(function () {
		thejawnBubbleIdleTimer = null;
		/* An engaged chat never times out from under the person. */
		if (thejawnBubbleChatOpen) { return; }
		var now = thejawnBubbleEl();
		if (!now.length || now.attr('hidden')) { return; }
		thejawnBubbleHide(true);
	}, thejawnBubbleIdleMs);
}

function thejawnBubbleIdleReset() {
	if (thejawnBubbleChatOpen) { return; }
	var bubble = thejawnBubbleEl();
	if (!bubble.length || bubble.attr('hidden')) { return; }
	thejawnBubbleIdleArm();
}

$(document).on('mouseenter mousemove pointerdown keydown focusin',
	'#thejawn_companion .thejawn_bubble', function () {
		thejawnBubbleIdleReset();
	});

function thejawnBubbleShow(bubble, focusInput) {
	if (!thejawnBubbleFresh(bubble, Date.now())) { return; }
	if (thejawnBubbleCaptureActive()) { return; }
	if (thejawnBubbleCharacterStale(bubble, thejawnCompanionCharacterId())) {
		thejawnBubbleHide(true);
		return;
	}
	if (thejawnBubbleChatOpen) { return; }
	var el = thejawnBubbleEl();
	if (!el.length) { return; }
	thejawnBubbleCapture = null;
	thejawnBubbleOrigin = '';
	thejawnBubbleLoading = false;
	var id = String(bubble.id || '');
	if (!id) { return; }
	if (thejawnBubbleHiddenId === id) { return; }
	if (thejawnBubbleShownId === id && !el.attr('hidden')) { return; }
	thejawnBubbleShownId = id;
	thejawnBubbleRememberLine(bubble);
	thejawnBubbleChatClear(el);
	thejawnBubbleResetPanels(el);
	var kind = String(bubble.kind || 'agenda');
	el.find('.thejawn_bubble_text').text(String(bubble.text || ''));
	el.attr('data-bubble-id', id);
	el.attr('data-kind', kind);
	el.attr('data-character', String(bubble.character || ''));
	/* Notices and local words carry no budget verdict to give. */
	var verdicts = (kind === 'rest' || kind === 'agenda');
	el.find('.thejawn_bubble_more, .thejawn_bubble_less, .thejawn_bubble_up, .thejawn_bubble_down').css('display', verdicts ? '' : 'none');
	el.removeAttr('hidden');
	thejawnBubbleGrowInput(el.find('.thejawn_bubble_input').first());
	thejawnBubblePlace(thejawnCompanionEl());
	thejawnCompanionRefreshAttentive();
	thejawnBubbleIdleArm();
	/* Ready for input when he was clicked to it — a poll that merely
	   appears never steals the caret. */
	if (focusInput) {
		el.find('.thejawn_bubble_input').first().focus();
		thejawnBubbleSettle();
	}
}

/* His own words, locally composed: the greeting line from the persona the
   shell shipped with the associate panel. No server id, so the verdict
   buttons stay hidden and Tell me more simply opens the conversation. */
/* sticky: opened by tapping him, so it stays until he is tapped or closed
   again -- the idle timeout is only for unsolicited lines. */
function thejawnBubbleShowLocal(text, focusInput, sticky, keepCapture) {
	var el = thejawnBubbleEl();
	if (!el.length) { return; }
	if (!keepCapture) {
		thejawnBubbleCapture = null;
		thejawnBubbleOrigin = '';
		thejawnBubbleLoading = false;
	}
	thejawnBubbleShownId = '';
	thejawnBubbleHiddenId = '';
	thejawnBubbleChatClear(el);
	thejawnBubbleResetPanels(el);
	el.find('.thejawn_bubble_text').text(String(text || ''));
	el.attr('data-bubble-id', '');
	el.attr('data-kind', 'local');
	el.attr('data-character', '');
	el.find('.thejawn_bubble_more, .thejawn_bubble_less, .thejawn_bubble_up, .thejawn_bubble_down').css('display', 'none');
	el.removeAttr('hidden');
	thejawnBubbleGrowInput(el.find('.thejawn_bubble_input').first());
	thejawnBubblePlace(thejawnCompanionEl());
	thejawnCompanionRefreshAttentive();
	if (sticky) { thejawnBubbleIdleClear(); }
	else { thejawnBubbleIdleArm(); }
	if (focusInput) {
		el.find('.thejawn_bubble_input').first().focus();
		thejawnBubbleSettle();
	}
}

function thejawnCompanionPersonaState() {
	var panel = $('.assistant_view').first();
	var agenda = [];
	try { agenda = JSON.parse(panel.find('.thejawn_persona_agenda').first().text() || '[]') || []; } catch (e) { agenda = []; }
	var now = new Date();
	return {
		name: panel.find('.thejawn_persona_name').first().text() || 'Jawn',
		selfDescription: panel.find('.thejawn_persona_self').first().text() || '',
		agenda: agenda,
		mood: (thejawnCompanionEl().attr('data-mood') || 'calm'),
		hour: now.getHours(),
		daySeed: thejawnDayIndex(now)
	};
}

/* Shuffle can change who is on the glass while the shell's persona text still
   names the character the page loaded with. Write the live name, self line and
   agenda into the same hidden spans the bubble greeting and the associate read,
   and retitle the composer, so the person asks the character they can see and
   the next answer comes from that character. */
function thejawnCompanionApplyPersona(data) {
	if (!data) { return false; }
	var name = $.trim(String(data.name || ''));
	if (!name) { return false; }
	if (data.id) { thejawnCompanionCharacterSeen = String(data.id); }
	var panels = $('.assistant_view');
	if (panels.length) {
		panels.find('.thejawn_persona_name').text(name);
		panels.find('.assistant_speaker_name').text(name);
		panels.attr('data-character-name', name);
		if (typeof data.selfDescription === 'string') {
			panels.find('.thejawn_persona_self').text(data.selfDescription);
		}
		if (data.agenda && typeof data.agenda.length === 'number') {
			var agenda = [];
			for (var i = 0; i < data.agenda.length; i++) {
				var line = $.trim(String(data.agenda[i] == null ? '' : data.agenda[i]));
				if (line) { agenda.push(line); }
			}
			panels.find('.thejawn_persona_agenda').text(JSON.stringify(agenda));
		}
		if (typeof jawnosGuidePanelsRefresh === 'function') { jawnosGuidePanelsRefresh(); }
	}
	var companion = $('#thejawn_companion');
	if (companion.length) {
		companion.find('.thejawn_bubble_text, .thejawn_bubble_reply').attr('data-name', name);
	}
	$('.help_window').attr('data-character-name', name);
	var el = thejawnCompanionEl();
	if (el.length) {
		var ask = (typeof jawnosT === 'function') ? jawnosT('Ask') : 'Ask';
		el.attr('aria-label', name);
		el.find('.thejawn_bubble_input')
			.attr('placeholder', ask + ' ' + name + '\u2026')
			.attr('aria-label', ask + ' ' + name);
	}
	var bubble = thejawnBubbleEl();
	if (bubble.length && !bubble.attr('hidden') && !thejawnBubbleChatOpen) {
		var kind = String(bubble.attr('data-kind') || '');
		var stale = thejawnBubbleCharacterStale(
			{ kind: kind, character: bubble.attr('data-character') || '' },
			thejawnCompanionCharacterSeen);
		if (stale) {
			/* The line on screen is the old character's voice. Put the new
			   character's greeting there now, rather than leaving the last
			   character's words under the new name. */
			thejawnBubbleShownId = '';
			thejawnBubbleHiddenId = '';
			thejawnBubbleShowLocal(thejawnGreetingLine(thejawnCompanionPersonaState()), false);
		}
		else if (kind === 'local') {
			/* His greeting is his own words, so it changes with him at once
			   instead of waiting for the next click. */
			bubble.find('.thejawn_bubble_text').text(thejawnGreetingLine(thejawnCompanionPersonaState()));
			thejawnBubbleGrowInput(bubble.find('.thejawn_bubble_input').first());
			thejawnBubblePlace(el);
		}
	}
	thejawnCompanionFaceSettled();
	return true;
}

/* A face that just changed reports its layout on this frame, not on the next
   poll: the desktop widget's file monitor and the Android bridge both read
   the new character at once. Hoisted, so the persona writer above can name it
   even though the report itself lives further down the file. */
function thejawnCompanionFaceSettled() {
	if (typeof thejawnVoiceLayoutReport == 'function') { thejawnVoiceLayoutReport(); }
}

/* persona_face.js draws the new slot's rig and announces the same speaking
   persona that goes with it; the bubble and the associate read that now.
   A Health pill or room face may still be shuffling while the companion is an
   app host (Health in front), so a house-shuffle announcement must not rename
   the app host on the glass. */
if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('jawnos:character-changed', function (e) {
		var detail = e && e.detail;
		if (!detail) { return; }
		if (thejawnCompanionAppHostActive && String(detail.value || '') === 'shuffle') { return; }
		thejawnCompanionApplyPersona(detail);
	});
}

/* Adopt the face an app host (or the house) names. The argument is the
   /manager/wellness?app_host= reply: it carries the effective choice
   (`value`: a character id, or `shuffle` from the house slot), the resolved
   character and its rendered rig (`html`), and the speaking persona. The
   mounted choice lives in data-face-choice; data-character-choice stays the
   house setting, so a later house change is not lost while an app is in
   front. */
var thejawnCompanionFaceSwaps = 0;

function thejawnCompanionAdoptCharacter(data) {
	if (!data || typeof data !== 'object') { return false; }
	var el = thejawnCompanionEl();
	if (!el.length) { return false; }
	/* A chat assignment can name an app that is not in front, while the
	   person is looking at a different one: keep the face they can see; the
	   follow tick will adopt the new host when that app is raised. */
	var frontApp = (typeof thejawnCompanionFrontApp === 'function') ? thejawnCompanionFrontApp() : '';
	var replyApp = (data.app === undefined || data.app === null) ? null : String(data.app);
	if (String(data.source || '') === 'app' && replyApp !== null && replyApp !== frontApp) {
		return false;
	}
	var character = String(data.character || data.id || '');
	var choice = String(data.value == null ? character : data.value);
	if (!choice) { choice = character; }
	/* Shuffle belongs to the house. An app host always names a character,
	   and its face must stay put rather than rotate on the half-day slot. */
	var shuffle = choice === 'shuffle' && String(data.source || 'house') !== 'app';
	thejawnCompanionAppHostActive = String(data.source || '') === 'app';
	if (choice) { el.attr('data-face-choice', choice); }
	if (data.style && typeof data.style === 'string') { el.attr('data-character-style', data.style); }
	var minutes = parseFloat(data.minutes);
	if (isFinite(minutes) && minutes > 0) {
		el.attr('data-shuffle-minutes', String(minutes));
	}
	var svg = el.find('svg')[0];
	if (svg && data.html && typeof thejawnFaceSwapAndMount == 'function') {
		var mood = el.attr('data-mood') || svg.getAttribute('data-mood') || 'calm';
		var transitionChoice = String(el.attr('data-character-transition') || 'shuffle').toLowerCase();
		var effect = 'poof';
		if (typeof thejawnFaceTransitionForChoice === 'function') {
			effect = thejawnFaceTransitionForChoice(transitionChoice, thejawnCompanionFaceSwaps);
		}
		else if (transitionChoice === 'none') { effect = 'none'; }
		else if (typeof THEJAWN_FACE_TRANSITIONS !== 'undefined' && THEJAWN_FACE_TRANSITIONS.length) {
			effect = THEJAWN_FACE_TRANSITIONS[thejawnCompanionFaceSwaps % THEJAWN_FACE_TRANSITIONS.length];
		}
		thejawnCompanionFaceSwaps++;
		thejawnFaceSwapAndMount(svg, data.html, effect, {
			mood: mood, daily: true,
			shuffle: shuffle,
			shuffleMinutes: parseFloat(el.attr('data-shuffle-minutes')) || 720,
			transition: transitionChoice
		});
	}
	thejawnCompanionApplyPersona({
		id: String(data.id || character),
		name: String(data.name || ''),
		role: String(data.role || ''),
		selfDescription: String(data.self_description == null ? '' : data.self_description),
		agenda: (data.agenda && typeof data.agenda.length === 'number') ? data.agenda : []
	});
	/* The reply names the app it answered for (POST /manager/wellness
	   carries it too). Record it, so the next follow tick notices when the
	   app in front is not the one just adopted. */
	if (data.app !== undefined && data.app !== null) {
		thejawnCompanionFollowAppSeen = String(data.app);
	}
	/* The swap is mounted and the persona written; hand the new character to
	   the layout report now, not on the next heartbeat. */
	thejawnCompanionFaceSettled();
	return true;
}

/* A click toggles the bubble. Opening shows a canned greeting at once,
   locally composed: no fetch and no model call on open. A real pending
   bubble (a notice, an agenda line) still rides the bubble poll, which
   runs every few seconds while the bubble is up, and replaces the
   greeting when one lands; the poll never hides a local greeting.
   Hiding by click is remembered for this screen, so the next poll does
   not resurrect it. */
/* Reopen the same exchange the person closed, if there is one: the last
   pair comes back in chat mode instead of a fresh canned greeting. */
function thejawnBubbleShowAgain(focusInput) {
	var el = thejawnBubbleEl();
	if (!el.length) { return false; }
	thejawnBubbleCapture = null;
	thejawnBubbleOrigin = '';
	thejawnBubbleLoading = false;
	thejawnBubbleRestoreLast();
	if (!thejawnBubbleLastSaid() && !thejawnBubbleLastReplyText) { return false; }
	thejawnBubbleShownId = '';
	thejawnBubbleHiddenId = '';
	thejawnBubbleResetPanels(el);
	el.attr('data-kind', 'local');
	el.attr('data-bubble-id', '');
	thejawnBubbleChatShow(el);
	el.removeAttr('hidden');
	thejawnBubbleGrowInput(el.find('.thejawn_bubble_input').first());
	thejawnBubblePlace(thejawnCompanionEl());
	thejawnCompanionRefreshAttentive();
	if (focusInput) {
		el.find('.thejawn_bubble_input').first().focus();
		thejawnBubbleSettle();
	}
	return true;
}

/* A tap shows the last thing the Guide said -- the held at-load line counts
   -- when there is one newer than the last exchange. Showing it settles the
   hold: the poll will not park it again for a later turn. */
function thejawnBubbleShowLastLine(focusInput) {
	var el = thejawnBubbleEl();
	if (!el.length || !thejawnBubbleTapLine()) { return false; }
	thejawnBubbleCapture = null;
	thejawnBubbleOrigin = '';
	thejawnBubbleLoading = false;
	thejawnBubbleShownId = thejawnBubbleLastLineId;
	thejawnBubbleHiddenId = '';
	thejawnBubbleLineTappedId = thejawnBubbleLastLineId;
	if (thejawnPendingNotice && thejawnPendingNotice.id === thejawnBubbleLastLineId) {
		thejawnPendingNotice = null;
	}
	thejawnBubbleChatClear(el);
	thejawnBubbleResetPanels(el);
	var kind = thejawnBubbleLastLineKind || 'agenda';
	el.find('.thejawn_bubble_text').text(thejawnBubbleLastLineText);
	el.attr('data-bubble-id', thejawnBubbleLastLineId);
	el.attr('data-kind', kind);
	el.attr('data-character', '');
	var verdicts = (kind === 'rest' || kind === 'agenda');
	el.find('.thejawn_bubble_more, .thejawn_bubble_less, .thejawn_bubble_up, .thejawn_bubble_down').css('display', verdicts ? '' : 'none');
	el.removeAttr('hidden');
	thejawnBubbleGrowInput(el.find('.thejawn_bubble_input').first());
	thejawnBubblePlace(thejawnCompanionEl());
	thejawnCompanionRefreshAttentive();
	/* Opened by tapping him: stays until tapped/closed again. The idle
	   timeout is only for unsolicited lines. */
	thejawnBubbleIdleClear();
	if (focusInput) {
		el.find('.thejawn_bubble_input').first().focus();
		thejawnBubbleSettle();
	}
	return true;
}

/* --- companion suggestions -------------------------------------------------
   Ledger checks and other house suggestions park here instead of popping his
   speech bubble: a small dot and a class on his corner say he has something,
   and a tap opens the list of actions (Record, Dismiss, ...). */
var thejawnSuggestionsPayload = null;

function thejawnSuggestionsT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(String(text || '')) : String(text || '');
}

function thejawnSuggestionsPanel() {
	return $('#thejawn_companion .thejawn_suggestions');
}

function thejawnSuggestionsCount() {
	if (!thejawnSuggestionsPayload) { return 0; }
	var rows = thejawnSuggestionsPayload.suggestions;
	if (Object.prototype.toString.call(rows) === '[object Array]') { return rows.length; }
	return thejawnCompanionNum(thejawnSuggestionsPayload.count, 0);
}

function thejawnSuggestionsHide() {
	var panel = thejawnSuggestionsPanel();
	if (panel.length) {
		panel.attr('hidden', 'hidden');
		panel.find('.thejawn_suggestions_status').text('');
	}
}

function thejawnSuggestionsApply(payload) {
	var rows = (payload && payload.suggestions && Object.prototype.toString.call(payload.suggestions) === '[object Array]')
		? payload.suggestions : [];
	thejawnSuggestionsPayload = rows.length ? { meta: payload, suggestions: rows } : null;
	var el = thejawnCompanionEl();
	var count = thejawnSuggestionsCount();
	el.toggleClass('thejawn_companion_has_suggestions', count > 0);
	var badge = el.find('.thejawn_suggestions_badge');
	if (badge.length) { if (count > 0) { badge.removeAttr('hidden'); } else { badge.attr('hidden', 'hidden'); } }
	var panel = thejawnSuggestionsPanel();
	if (!count) {
		thejawnSuggestionsHide();
		return;
	}
	if (panel.length && !panel.attr('hidden')) { thejawnSuggestionsRender(); }
}

function thejawnSuggestionsRender() {
	var panel = thejawnSuggestionsPanel();
	if (!panel.length) { return; }
	var payload = thejawnSuggestionsPayload;
	if (!payload || !thejawnSuggestionsCount()) { thejawnSuggestionsHide(); return; }
	var meta = payload.meta || {};
	var metaText = '';
	if (meta.account) {
		metaText = String(meta.account);
		if (meta.lines_count !== undefined) { metaText += ' · ' + meta.lines_count + ' ' + thejawnSuggestionsT('lines'); }
		if (meta.matched_count !== undefined) { metaText += ' · ' + meta.matched_count + ' ' + thejawnSuggestionsT('matched'); }
		if (meta.near_count !== undefined && Number(meta.near_count) > 0) { metaText += ' · ' + meta.near_count + ' ' + thejawnSuggestionsT('amount changed'); }
		if (meta.ledger_only_count !== undefined && Number(meta.ledger_only_count) > 0) { metaText += ' · ' + meta.ledger_only_count + ' ' + thejawnSuggestionsT('not on screen'); }
		if (meta.snapshot_date) { metaText += ' · ' + thejawnSuggestionsT('snapshot') + ' ' + meta.snapshot_date; }
		var delta = meta.delta;
		if (meta.delta_defined && delta !== undefined && delta !== null && isFinite(Number(delta))) {
			metaText += ' · ' + thejawnSuggestionsT('difference') + ' $' + Number(delta).toFixed(2);
		}
	}
	panel.find('.thejawn_suggestions_meta').text(metaText);
	var list = panel.find('.thejawn_suggestions_list').empty();
	for (var i = 0; i < payload.suggestions.length; i++) {
		var row = payload.suggestions[i] || {};
		var card = $('<div class="thejawn_suggestion"></div>');
		card.append($('<div class="thejawn_suggestion_title"></div>').text(String(row.title || '')));
		if (row.detail) {
			card.append($('<div class="thejawn_suggestion_detail"></div>').text(String(row.detail)));
		}
		var actions = (row.actions && Object.prototype.toString.call(row.actions) === '[object Array]') ? row.actions : [];
		if (actions.length) {
			var box = $('<div class="thejawn_suggestion_actions"></div>');
			for (var j = 0; j < actions.length; j++) {
				var act = actions[j] || {};
				if (!act.id) { continue; }
				var actLabel = thejawnSuggestionsT(String(act.label || act.id));
				var actionButton = $('<button type="button" class="thejawn_suggestion_action"></button>')
					.attr('data-suggestion-id', String(row.id || ''))
					.attr('data-suggestion-op', String(act.id))
					.attr('hint', actLabel)
					.attr('aria-label', actLabel)
					.text(actLabel);
				if (act.app) { actionButton.attr('data-suggestion-app', String(act.app)); }
				box.append(actionButton);
			}
			card.append(box);
		}
		list.append(card);
	}
}

function thejawnSuggestionsToggle() {
	if (!thejawnSuggestionsCount()) { return false; }
	var panel = thejawnSuggestionsPanel();
	if (panel.length && !panel.attr('hidden')) {
		thejawnSuggestionsHide();
		return true;
	}
	thejawnBubbleHide(true);
	if (!panel.length) { return true; }
	thejawnSuggestionsRender();
	panel.removeAttr('hidden');
	return true;
}

$(document).on('click', '.thejawn_suggestions_close', function (e) {
	e.preventDefault();
	e.stopPropagation();
	thejawnSuggestionsHide();
});

$(document).on('click', '.thejawn_suggestion_action', function (e) {
	e.preventDefault();
	e.stopPropagation();
	var button = $(this);
	var panel = thejawnSuggestionsPanel();
	var id = button.attr('data-suggestion-id') || '';
	var op = button.attr('data-suggestion-op') || '';
	var app = button.attr('data-suggestion-app') || '';
	if (!id || !op) { return; }
	button.prop('disabled', true);
	panel.find('.thejawn_suggestions_status').text(thejawnSuggestionsT('Working…'));
	$.ajax({
		url: '/manager/accessibility/suggestions/act',
		type: 'POST',
		dataType: 'json',
		data: { id: id, op: op, app: app },
		success: function (r) {
			button.prop('disabled', false);
			if (!r || r.ok === 0) {
				panel.find('.thejawn_suggestions_status').text((r && r.error) || thejawnSuggestionsT('That action could not be completed.'));
				return;
			}
			if (r.suggestions) { thejawnSuggestionsApply(r.suggestions); }
			var done = '';
			if (op === 'record') { done = thejawnSuggestionsT('Recorded.'); }
			else if (op === 'move') { done = thejawnSuggestionsT('Moved.'); }
			else if (op === 'note' || op === 'save_app' || op === 'save_note') { done = thejawnSuggestionsT('Saved.'); }
			else if (op === 'speak') { done = thejawnSuggestionsT('Reading aloud.'); }
			else if (op === 'translate') {
				done = r.translation ? (thejawnSuggestionsT('Translation:') + ' ' + String(r.translation)) : thejawnSuggestionsT('Translated.');
			}
			panel.find('.thejawn_suggestions_status').text(done);
		},
		error: function () {
			button.prop('disabled', false);
			panel.find('.thejawn_suggestions_status').text(thejawnSuggestionsT('That action could not be completed.'));
		}
	});
});

function thejawnBubbleToggle() {
	if (thejawnSuggestionsToggle()) { return; }
	var el = thejawnBubbleEl();
	if (el.length && !el.attr('hidden')) {
		thejawnBubbleHiddenId = thejawnBubbleShownId;
		if (thejawnPendingNotice && thejawnPendingNotice.id === thejawnBubbleShownId) { thejawnPendingNotice = null; }
		thejawnBubbleHide(true);
		return;
	}
	if (thejawnBubbleOrigin === 'circle' && (thejawnBubbleCapture || thejawnBubbleLoading)) {
		if (thejawnBubbleCapture) { thejawnBubbleShowCapture(thejawnBubbleCapture); }
		else { thejawnBubbleShowLocal(thejawnBubbleT('Looking…'), true, true, true); }
		return;
	}
	thejawnBubbleThreadLoad();
	var opened = false;
	if (thejawnBubbleShowLastLine(true)) { opened = true; }
	else if (thejawnBubbleShowAgain(true)) { opened = true; }
	else {
		thejawnBubbleShowLocal(thejawnGreetingPick(thejawnCompanionPersonaState()), true, true);
		opened = true;
	}
	/* A tap while in an app still asks what the app is: the context row sits
	   above the chat or last line, never replaces it. */
	if (opened) { thejawnBubbleContextFetch(); }
}

/* Poll cadence: a conversation in progress (or a bubble already up) gets a
   five-second ear, so a notice can land — and be spoken — in the next gap
   like a person interjecting, instead of up to a minute late. Pure. */
function thejawnBubblePollDelay(talking, visible) {
	return (talking || visible) ? 5000 : 60000;
}

function thejawnBubbleTalking() {
	if ($('.assistant_view[talking="yes"]').length) { return true; }
	return (typeof jawnos_help_talking !== 'undefined' && jawnos_help_talking) ? true : false;
}

function thejawnBubbleTalkingClip() {
	return (typeof jawnClipListening == 'function' && jawnClipListening()) ? true : false;
}

/* A notice may interrupt, like a person: spoken in a gap, never over the
   person's own words. Initiative lines join them only when the tick left
   the voice to this screen (a live conversation): its voiced stamp, or
   eight seconds of age with no stamp, settles which mouth speaks — never
   both, never twice for the same bubble id. */
var thejawnBubbleSpokenId = '';
var thejawnPendingNotice = null;

/* He takes the hint: an interjection deferred at two consecutive turn
   boundaries goes bubble-only — the words stay on screen, but he stops
   trying to speak them. Pure, so the count is testable. */
var THEJAWN_BUBBLE_IGNORE_LIMIT = 2;

function thejawnBubbleTakeHint(ignored) {
	var n = thejawnCompanionNum(ignored, 0);
	return n >= THEJAWN_BUBBLE_IGNORE_LIMIT;
}

function thejawnBubbleSpeakNotice(notice) {
	var id = String((notice && notice.id) || '');
	var text = String((notice && notice.text) || '');
	if (!id || !text || id === thejawnBubbleSpokenId) { return; }
	thejawnBubbleSpokenId = id;
	if (thejawnPendingNotice && thejawnPendingNotice.id === id) { thejawnPendingNotice = null; }
	if (typeof assistantSpeak == 'function') { assistantSpeak(text); }
}

function thejawnBubbleHold(notice) {
	/* A poll can re-hold the same bubble while a clip is still recording;
	   keep its deferral count rather than giving it fresh chances forever. */
	var prior = (thejawnPendingNotice && thejawnPendingNotice.id === notice.id) ? thejawnPendingNotice : null;
	thejawnPendingNotice = {
		id: notice.id, text: notice.text, kind: notice.kind,
		ts: thejawnCompanionNum(notice.ts, 0),
		deferred: prior ? thejawnCompanionNum(prior.deferred, 0) : 0
	};
}

function thejawnBubbleMaybeSpeak(bubble) {
	if (!bubble) { return; }
	var kind = String(bubble.kind || '');
	var id = String(bubble.id || '');
	if (!id || id === thejawnBubbleSpokenId) { return; }
	var notice = { id: id, text: String(bubble.text || ''), kind: kind, ts: thejawnCompanionNum(bubble.ts, 0) };
	if (kind === 'rest' || kind === 'agenda') {
		/* The tick speaks these house-wide — unless a conversation is live,
		   in which case this screen owns the voice. Its voiced stamp says
		   which happened; younger than the stamp can land, wait rather
		   than risk doubling its voice. */
		if (bubble.voiced === 1 || bubble.voiced === '1') { thejawnBubbleSpokenId = id; return; }
		var age = Date.now() - thejawnCompanionNum(bubble.ts, 0);
		if (!(age >= 8000)) { thejawnBubbleHold(notice); return; }
	}
	else if (kind !== 'notice') { return; }
	if (thejawnBubbleTalkingClip()) {
		/* Mid-utterance: hold it for the gap, like a polite interruption. */
		thejawnBubbleHold(notice);
		return;
	}
	thejawnBubbleSpeakNotice(notice);
}

/* Called at the turn boundary: the person's words are in, the guide has not
   answered yet — the notice gets its beat first. Still no-op while a clip
   is recording (a held segment is still their sentence). */
function thejawnBubbleFlushPending() {
	if (!thejawnPendingNotice) { return; }
	var pending = thejawnPendingNotice;
	/* Still recording, or an initiative line younger than its tick's voiced
	   stamp: this turn could not take it. Count it — two in a row means he
	   takes the hint and leaves it in the bubble instead of pushing in a
	   third time. */
	var blocked = thejawnBubbleTalkingClip()
		|| ((pending.kind === 'rest' || pending.kind === 'agenda') && pending.ts && Date.now() - pending.ts < 8000);
	if (blocked) {
		var deferred = thejawnCompanionNum(pending.deferred, 0) + 1;
		if (thejawnBubbleTakeHint(deferred)) {
			thejawnBubbleSpokenId = pending.id;
			thejawnPendingNotice = null;
		}
		else { pending.deferred = deferred; }
		return;
	}
	thejawnBubbleSpeakNotice(pending);
}

/* The conversation heartbeat: while this screen is in a live conversation
   with the guide, the initiative tick leaves its line to this screen's
   voice (spoken in a gap above) instead of talking over the conversation
   from another room. Beaten with every poll while talking, off once when
   it stops. */
var thejawnPresenceOn = false;

function thejawnPresenceBeat() {
	var talking = thejawnBubbleTalking();
	if (talking) {
		thejawnPresenceOn = true;
		$.ajax({ url: '/manager/thejawn/presence', type: 'POST', dataType: 'json', data: { on: '1' } });
	}
	else if (thejawnPresenceOn) {
		thejawnPresenceOn = false;
		$.ajax({ url: '/manager/thejawn/presence', type: 'POST', dataType: 'json', data: { on: '0' } });
	}
}

/* The line already waiting when this page loaded stays waiting: loading
   the page must not pop the bubble up unasked. Only a bubble first seen by
   a later poll arrived while the person was here. The first poll's id (or
   its absence) is the baseline. Pure apart from that baseline. */
var thejawnBubbleAtLoadId = null;

function thejawnBubbleArrivedAfterLoad(bubble) {
	var id = String((bubble && bubble.id) || '');
	if (thejawnBubbleAtLoadId === null) {
		thejawnBubbleAtLoadId = id;
		return false;
	}
	return !!id && id !== thejawnBubbleAtLoadId;
}

/* Hold a polled line for the next turn boundary instead of speaking it
   now: the person initiates, then the waiting line gets its beat. A line
   the house already voiced elsewhere is settled, not held. */
function thejawnBubbleHoldLine(bubble) {
	if (!bubble) { return; }
	var kind = String(bubble.kind || '');
	var id = String(bubble.id || '');
	if (!id || id === thejawnBubbleSpokenId) { return; }
	/* Already shown on a tap: settling it there ends the hold. */
	if (id === thejawnBubbleLineTappedId) { return; }
	if ((kind === 'rest' || kind === 'agenda') && (bubble.voiced === 1 || bubble.voiced === '1')) {
		thejawnBubbleSpokenId = id;
		return;
	}
	thejawnBubbleHold({
		id: id, text: String(bubble.text || ''), kind: kind,
		ts: thejawnCompanionNum(bubble.ts, 0)
	});
}

/* What a polled line may do here: 'show' (speak it and put the bubble up)
   for one that arrived after load, 'hold' for the baseline line that was
   already waiting -- delayed until the person next initiates a turn, when
   the turn boundary flushes it, and never popped up for a line that
   predates the page -- and '' while a chat is open. Pure apart from the
   baseline. */
function thejawnBubblePollDisposition(bubble, chatOpen) {
	if (!bubble || chatOpen) { return ''; }
	return thejawnBubbleArrivedAfterLoad(bubble) ? 'show' : 'hold';
}

function thejawnBubblePoll() {
	$.ajax({
		url: '/manager/thejawn/bubble',
		type: 'GET',
		dataType: 'json',
		success: function (r) {
			if (r && Object.prototype.hasOwnProperty.call(r, 'suggestions')) {
				thejawnSuggestionsApply(r.suggestions);
			}
			if (r && r.bubble && !thejawnBubbleCharacterStale(r.bubble, thejawnCompanionCharacterId())) {
				thejawnBubbleRememberLine(r.bubble);
				var disposition = thejawnBubblePollDisposition(r.bubble, thejawnBubbleChatOpen);
				/* While a suggestion is waiting, keep the speech bubble out of
				   the way; his corner dot carries the news until he is tapped. */
				if (thejawnSuggestionsCount() && disposition === 'show') { disposition = 'hold'; }
				/* A circle capture owns the bubble until its options are done. */
				if (thejawnBubbleCaptureActive()) { disposition = 'hold'; }
				if (disposition === 'show') {
					thejawnBubbleMaybeSpeak(r.bubble);
					thejawnBubbleShow(r.bubble);
				}
				else if (disposition === 'hold') {
					thejawnBubbleHoldLine(r.bubble);
				}
			}
			else {
				/* First poll with nothing pending still sets the at-load
				   baseline, so the next line to arrive can show. */
				thejawnBubbleArrivedAfterLoad(null);
				/* No server line pending: settle nothing, and never hide a
				   locally shown canned greeting or capture for that. */
				var el = thejawnBubbleEl();
				var shown_kind = el.length ? String(el.attr('data-kind') || '') : '';
				if (el.length && shown_kind !== 'local' && shown_kind !== 'capture' && !thejawnBubbleCaptureActive()) {
					thejawnBubbleHide(); thejawnBubbleShownId = '';
				}
			}
		}
	});
}

function thejawnBubblePollLoop() {
	thejawnPresenceBeat();
	thejawnBubblePoll();
	var bubble = thejawnBubbleEl();
	var visible = !!(bubble.length && !bubble.attr('hidden'));
	var delay = thejawnBubblePollDelay(thejawnBubbleTalking(), visible);
	thejawnBubbleTimer = setTimeout(thejawnBubblePollLoop, delay);
}

function thejawnBubbleStart() {
	if (thejawnBubbleTimer) { return; }
	thejawnBubblePollLoop();
}

function thejawnBubbleStop(keepVisible) {
	if (thejawnBubbleTimer) { clearTimeout(thejawnBubbleTimer); thejawnBubbleTimer = null; }
	if (thejawnPresenceOn) {
		thejawnPresenceOn = false;
		$.ajax({ url: '/manager/thejawn/presence', type: 'POST', dataType: 'json', data: { on: '0' } });
	}
	if (!keepVisible) { thejawnBubbleHide(true); }
}

function thejawnBubbleAck(op) {
	var id = thejawnBubbleShownId;
	if (!id) { return null; }
	var req = $.ajax({
		url: '/manager/thejawn/bubble/ack',
		type: 'POST',
		dataType: 'json',
		data: { op: op, id: id }
	});
	req.done(function (r) {
		if (r && r.ok) {
			thejawnBubbleHiddenId = id;
			if (thejawnPendingNotice && thejawnPendingNotice.id === id) { thejawnPendingNotice = null; }
			thejawnBubbleHide(true);
			thejawnBubbleShownId = '';
		}
	});
	return req;
}

/* Send what was typed in the bubble as an in-place chat. The associate does
   not open: the question and the answer stay in the bubble, one pair at a
   time. A new message replaces the previous question at once, and the
   previous answer is replaced as the new one arrives. */
function thejawnBubbleSend(text) {
	var said = $.trim(String(text || ''));
	if (!said) { return; }
	var bubble = thejawnBubbleEl();
	if (!bubble.length) { return; }
	var input = bubble.find('.thejawn_bubble_input');
	input.val('');
	thejawnBubbleGrowInput(input);
	thejawnBubbleConsumeLine();
	var chat = bubble.find('.thejawn_bubble_chat');
	if (!chat.length) { return; }
	chat.find('.thejawn_bubble_you').text(said);
	thejawnBubbleChatShow(bubble);
	// A new line is not answered yet. Clear the old reply at once, so a turn
	// that cannot reach the model can never leave the previous "saved" line
	// looking like this answer.
	thejawnBubbleChatReply((typeof jawnosT === 'function') ? jawnosT('Thinking…') : 'Thinking…');
	thejawnBubblePlace(thejawnCompanionEl());
	var seq = ++thejawnBubbleChatSeq;
	thejawnBubbleAsk(said, seq);
}

/* The bubble is the Guide in brief: expanding it opens the same conversation in
   the associate, seeded with the bubble's live thread and the staged write, so
   the person does not have to repeat the question or re-stage the proposal. */
function thejawnBubbleHandoff(panel) {
	if (!panel || !panel.length || typeof panel.data != 'function') { return panel; }
	panel.data('greeted', 1);
	/* Keep the conversation under the character the person was just talking to,
	   even if the panel's app host wears another one. */
	var character = thejawnCompanionCharacterId();
	if (character) { panel.data('guide_character', character); }
	if (thejawnBubbleStore['staged']) { panel.data('staged', thejawnBubbleStore['staged']); }
	if (thejawnBubbleStore['staged_alarm']) { panel.data('staged_alarm', thejawnBubbleStore['staged_alarm']); }
	if (thejawnBubbleStore['turn']) { panel.data('turn', thejawnBubbleStore['turn']); }
	return panel;
}

function thejawnBubbleOpen() {
	var bubble = thejawnBubbleEl();
	var input = bubble.find('.thejawn_bubble_input').first();
	var draft = input.length ? $.trim(input.val() || '') : '';
	thejawnBubbleAck('seen');
	thejawnBubbleHide(true);
	thejawnBubbleShownId = '';
	/* An open icon on a circle capture still opens the shared Guide thread;
	   the capture itself is not part of the conversation. */
	if (!thejawnBubbleCaptureActive() && thejawnBubbleOrigin !== 'circle') { thejawnBubbleThreadLoad(); }
	var panel = null;
	if (typeof assistantOpenThread == 'function') {
		panel = assistantOpenThread('thejawn_bubble', '', thejawnBubbleThread);
	} else {
		panel = thejawnCompanionOpen();
	}
	thejawnBubbleHandoff(panel);
	var moved = false;
	if (panel && panel.length) {
		var question = panel.find('.assistant_question').first();
		/* A line begun in the bubble moves to the full panel instead of making
		   the person type it again. It is not sent: the panel waits for them. */
		if (draft && question.length) {
			question.val(draft);
			if (typeof assistantGrowInput == 'function') { assistantGrowInput(question); }
			moved = true;
		}
		question.focus();
		if (draft && question.length && question[0].setSelectionRange) {
			question[0].setSelectionRange(draft.length, draft.length);
		}
	}
	/* Keep the draft when there was nowhere to put it, rather than losing it. */
	if (moved && input.length) {
		input.val('');
		thejawnBubbleGrowInput(input);
	}
}

$(document).on('click', '.thejawn_bubble_open', function (e) {
	e.stopPropagation();
	thejawnBubbleOpen();
});

$(document).on('keydown', '.thejawn_bubble_input', function (e) {
	/* Enter sends; Shift+Enter is the person's own line break. */
	if ((e.key === 'Enter' || e.which === 13) && !e.shiftKey) {
		e.preventDefault();
		e.stopPropagation();
		thejawnBubbleSend($(this).val());
	}
	else if (e.key === 'Escape' || e.which === 27) {
		e.stopPropagation();
		thejawnBubbleHide(true);
	}
});
/* Words that outgrow the bubble's width wrap, and the composer grows a line
   rather than hiding the rest. */
$(document).on('input', '.thejawn_bubble_input', function () {
	thejawnBubbleGrowInput(this);
});
/* The Ask button is the webui's ask pair: it sends what is typed, and the
   answer lands in his row under the person's line. */
$(document).on('click', '.thejawn_bubble_send', function (e) {
	e.stopPropagation();
	var bubble = thejawnBubbleEl();
	var input = bubble.find('.thejawn_bubble_input').first();
	thejawnBubbleSend(input.length ? input.val() : '');
});

$(document).on('click', '.thejawn_capture_read', function (e) {
	e.preventDefault(); e.stopPropagation();
	thejawnBubbleCaptureAction('read');
});
$(document).on('click', '.thejawn_capture_copy', function (e) {
	e.preventDefault(); e.stopPropagation();
	thejawnBubbleCaptureAction('copy');
});
$(document).on('click', '.thejawn_capture_screenshot', function (e) {
	e.preventDefault(); e.stopPropagation();
	thejawnBubbleCaptureAction('screenshot');
});
$(document).on('click', '.thejawn_capture_translate', function (e) {
	e.preventDefault(); e.stopPropagation();
	thejawnBubbleCaptureAction('translate');
});
$(document).on('click', '.thejawn_capture_detect', function (e) {
	e.preventDefault(); e.stopPropagation();
	thejawnBubbleCaptureAction('detect');
});
$(document).on('input', '.thejawn_screenshot_app', function () {
	var input = $(this);
	input.removeAttr('data-app');
	clearTimeout(thejawnBubbleSuggestTimer);
	var q = $.trim(String(input.val() || ''));
	thejawnBubbleSuggestTimer = setTimeout(function () { thejawnBubbleSuggestFetch(q); }, 180);
});
$(document).on('click', '.thejawn_screenshot_suggestion', function (e) {
	e.preventDefault(); e.stopPropagation();
	var btn = $(this);
	var row = btn.closest('.thejawn_bubble_screenshot');
	var input = row.find('.thejawn_screenshot_app').first();
	input.val(String(btn.attr('data-title') || btn.attr('data-app') || ''));
	input.attr('data-app', String(btn.attr('data-app') || ''));
	row.find('.thejawn_screenshot_suggestions').attr('hidden', 'hidden').empty();
	thejawnBubbleSuggestSeq++;
});
$(document).on('click', '.thejawn_screenshot_save', function (e) {
	e.preventDefault(); e.stopPropagation();
	thejawnBubbleScreenshotSave();
});
$(document).on('click', '.thejawn_screenshot_cancel', function (e) {
	e.preventDefault(); e.stopPropagation();
	var row = $(this).closest('.thejawn_bubble_screenshot');
	row.attr('hidden', 'hidden');
	row.find('.thejawn_screenshot_suggestions').attr('hidden', 'hidden').empty();
	thejawnBubbleSuggestSeq++;
});
$(document).on('click', '.thejawn_bubble_context_act', function (e) {
	e.preventDefault(); e.stopPropagation();
	var btn = $(this);
	thejawnBubbleContextAct(btn.data('thejawnAction') || {}, btn);
});

$(document).on('click', '.thejawn_bubble_more', function (e) {
	e.stopPropagation();
	thejawnBubbleAck('accept');
});
$(document).on('click', '.thejawn_bubble_less', function (e) {
	e.stopPropagation();
	thejawnBubbleAck('dismiss');
});
/* Thumbs are the same verdicts in short form: up accepts, down dismisses. */
$(document).on('click', '.thejawn_bubble_up', function (e) {
	e.stopPropagation();
	thejawnBubbleAck('accept');
});
$(document).on('click', '.thejawn_bubble_down', function (e) {
	e.stopPropagation();
	thejawnBubbleAck('dismiss');
});
$(document).on('click', '.thejawn_bubble_close', function (e) {
	e.stopPropagation();
	/* A local greeting bubble has no server row to settle. */
	if (!thejawnBubbleShownId) { thejawnBubbleHide(true); return; }
	thejawnBubbleAck('seen');
});
/* Mute the reply speaking now. The shared helper (voice_card.js) posts the
   route and stops this page's audio; if it is not loaded, stop the local
   speech and post the same route here so the bubble's Mute never no-ops. */
$(document).on('click', '.thejawn_bubble_mute', function (e) {
	e.preventDefault();
	e.stopPropagation();
	if (typeof jawnVoiceMute === 'function') { jawnVoiceMute(); return; }
	if (typeof jawnosSpeechStop === 'function') { jawnosSpeechStop(); }
	if (typeof thejawnFaceAnnounceSpeaking === 'function') { thejawnFaceAnnounceSpeaking(false, 0, ''); }
	try { $('.assistant_view').removeData('speaking_until'); } catch (err) { }
	$.post('/manager/say/mute', {});
});

/* --- the living desktop ----------------------------------------------------
   The pointer aim, the tickle chase, the drag reactions and the window-avoidance poll. These
   touch the DOM, so the pure helpers above carry the decisions and this block
   only reads boxes, writes the mood and moves him. */

var thejawnCompanionAvoidTimer = null;
var thejawnCompanionLastMoveAt = 0;
var thejawnCompanionDragStartedAt = 0;
var thejawnCompanionDragReactionState = '';
/* The chase meter and the hide/peek trip it can end in. A hidden or peeking
   companion is off the glass, so the avoidance poll and the keyboard keep
   their hands off him until he is home again. */
var thejawnCompanionChaseHeat = 0;
var thejawnCompanionChaseAt = 0;
var thejawnCompanionChaseLast = null;
var thejawnCompanionChaseMood = '';
var thejawnCompanionHint = null;
var thejawnCompanionHideState = '';
var thejawnCompanionHideCorner = -1;
var thejawnCompanionHideTimer = null;
var thejawnCompanionReturnTimer = null;
/* A peek holds until the pointer actually moves again; then its patience
   timer starts once and carries him home. */
var thejawnCompanionPeekMoved = false;

function thejawnCompanionViewport() {
	var view = thejawnCompanionVisualViewport();
	return { w: view.w, h: view.h };
}

/* Visible windows as viewport boxes. `.wind` is the shell's window class.
   The start menu sheet is one too, though it wears no wind class: on a phone
   it stands edge-to-edge over the foot of the glass, and counting only its
   rows as controls let the picker land him on the very button that opened
   it. Counting the sheet itself as a window makes the tiers treat the whole
   panel as covered desk space, exactly as its rows already were. */
function thejawnCompanionWindows() {
	var out = [];
	var v = thejawnCompanionViewport();
	/* Shell windows and the Guide associate. The associate is fixed-position
	   and is not a `.wind`, so it has to be named here: opening the chat over
	   his spot otherwise left him hidden behind the panel with no obstacle to
	   step around. */
	var nodes = (typeof document !== 'undefined' && document.querySelectorAll) ? document.querySelectorAll('.wind, .assistant_view') : [];
	var sheet = (typeof document !== 'undefined' && document.querySelector) ? document.querySelector('#start_menu') : null;
	var total = nodes.length + (sheet ? 1 : 0);
	for (var i = 0; i < total; i++) {
		var n = i < nodes.length ? nodes[i] : sheet;
		if (!n || !n.getBoundingClientRect) { continue; }
		var style = (typeof window !== 'undefined' && window.getComputedStyle) ? window.getComputedStyle(n) : null;
		if (style && (style.display === 'none' || style.visibility === 'hidden' || Number(style.opacity) === 0)) { continue; }
		var r = n.getBoundingClientRect();
		if (!r || r.width < 2 || r.height < 2) { continue; }
		if (r.right < 0 || r.bottom < 0 || r.left > v.w || r.top > v.h) { continue; }
		out.push({ left: r.left, top: r.top, right: r.right, bottom: r.bottom });
	}
	return out;
}

/* The desktop's obstacles, in three tiers outside a window (a window is
   already avoided as a whole, so its own contents are covered by its box).

   Hard — he never stands on these: anything the person would click (a button,
   a link, a desktop or folders icon, a start-menu row, a label, a checkbox or
   another non-text form control), and a text field while it is focused, because
   that one is in use.

   Soft — text and pictures. He steps off them when a clear spot exists, but may
   stand on them when the desktop leaves no other choice.

   Neutral — a text field that is not being used. He may stand on it; the moment
   it takes focus it becomes hard and he steps away.

   His own face and bubble are never obstacles. One 700 ms cache keeps the
   300 ms avoidance tick from reading every rect several times a second, and a
   focus change clears it so a field that is picked up is seen at once. */
var thejawnCompanionClickSelector = 'button, a[href], summary, select, [role="button"], [role="menuitem"], [role="menuitemcheckbox"], [role="menuitemradio"], [role="link"], [role="tab"], [role="option"], [role="checkbox"], [role="radio"], [role="switch"], [role="combobox"], [role="slider"], [role="spinbutton"], [role="treeitem"], [data-jw-action], [data-jw-change], [data-jw-input], [data-jw-keydown], .jonathan, .desk_file, .folders_file, .start_menu_list, .start_menu_more_item, .manager_search_result, label, input[type="button"], input[type="submit"], input[type="reset"], input[type="checkbox"], input[type="radio"], input[type="file"], input[type="color"], input[type="range"], #search_entanglement, .taskbar_widget, #taskbar_clock, .window_toggle, .taskbar_pin';
var thejawnCompanionInputSelector = 'input, textarea, select, [contenteditable="true"], [role="textbox"]';
var thejawnCompanionSoftSelector = 'p, h1, h2, h3, h4, h5, h6, img, picture, figure, canvas, video';
var thejawnCompanionObstaclesCache = { at: 0, controls: [], soft: [] };

function thejawnCompanionFocused(n) {
	var a = (typeof document !== 'undefined') ? document.activeElement : null;
	if (!a || !n) { return false; }
	return a === n || (n.contains && n.contains(a));
}

/* The search row is lifted above the keyboard while it is in use. Its buttons
   are imgs inside the row, so the row itself is the hard control; while it is
   open its own geometry is still settling, so the obstacle cache is skipped. */
function thejawnCompanionSearchOpen() {
	if (typeof document === 'undefined' || !document.querySelector) { return false; }
	return !!(document.querySelector('#search_entanglement.soft_kb_search_lifted')
		|| document.querySelector('#pseudonym_home.search_capsule_open #search_entanglement'));
}

function thejawnCompanionObstacles(force) {
	var now = Date.now();
	if (!force && now - thejawnCompanionObstaclesCache.at < 700) {
		return thejawnCompanionObstaclesCache;
	}
	var controls = [], soft = [];
	if (typeof document !== 'undefined' && document.querySelectorAll) {
		var v = thejawnCompanionViewport();
		var selector = thejawnCompanionClickSelector + ', ' + thejawnCompanionInputSelector + ', ' + thejawnCompanionSoftSelector;
		var nodes = document.querySelectorAll(selector);
		for (var i = 0; i < nodes.length; i++) {
			var n = nodes[i];
			if (!n || !n.getBoundingClientRect) { continue; }
			/* The desktop wallpaper and the icon canvas are the wall, not content
			   he steps off. Counted as soft, every cell read as soft-covered, so a
			   clear corner never looked clear and he kept hunting for a spot. */
			if (n.id === 'background' || n.id === 'desk') { continue; }
			/* A window's own contents are covered by its box, so they are not
			   separate obstacles. The start menu is a window too, and its body
			   scrolls: rows clipped below the sheet still report rects down there,
			   which made the clear band under an open menu look full of controls.
			   Skip the sheet's contents and let its box (thejawnCompanionWindows)
			   stand for the menu. */
			if (n.closest && n.closest('#start_menu')) { continue; }
			/* His own status menu is not an obstacle: its rows are buttons, and
			   reading them as clickables stepped him off the spot he had just
			   right-clicked, so "Set as number 1 position" pinned the dodge. */
			if (n.closest && n.closest('#thejawn_companion, .thejawn_bubble, .thejawn_companion_menu, .wind, .assistant_view')) { continue; }
			var matches = n.matches || n.msMatchesSelector || n.webkitMatchesSelector;
			if (!matches) { continue; }
			var clickable = matches.call(n, thejawnCompanionClickSelector);
			var input = !clickable && matches.call(n, thejawnCompanionInputSelector);
			if (input && !thejawnCompanionFocused(n)) { continue; }
			var isSoft = !clickable && !input && matches.call(n, thejawnCompanionSoftSelector);
			if (!clickable && !input && !isSoft) { continue; }
			var r = n.getBoundingClientRect();
			if (!r || r.width < 8 || r.height < 8) { continue; }
			if (r.right < 0 || r.bottom < 0 || r.left > v.w || r.top > v.h) { continue; }
			var box = { left: r.left, top: r.top, right: r.right, bottom: r.bottom };
			/* The start button that opened the menu he is dodging must stay
			   pressable: tag it so the picker's last resort never stands on
			   it while any other cell exists. */
			if (n.id === 'start_menu_toggle' || String(n.className || '').indexOf('start_menu_toggle_copy') >= 0) {
				box.toggle = true;
			}
			if (clickable || input) { controls.push(box); }
			else { soft.push(box); }
		}
	}
	thejawnCompanionObstaclesCache = { at: now, controls: controls, soft: soft };
	return thejawnCompanionObstaclesCache;
}

function thejawnCompanionControls(force) {
	return thejawnCompanionObstacles(force).controls;
}

function thejawnCompanionSoft(force) {
	return thejawnCompanionObstacles(force).soft;
}

/* If a visible window or a clickable control covers him, step to the best spot:
   a usual spot that is clear, else a clear cell, then soft text/picture, then a
   window, then the least-clickable when the desktop is full. The usual spot is
   chosen up front so one obstruction costs one move rather than a step away and
   a step home. A text field he is merely resting on is not a blocker; focusing
   it makes it one, and the focus handler calls back in. Returns true when he
   moved. */
function thejawnCompanionAvoid() {
	var el = thejawnCompanionEl();
	if (!el.length || !el[0] || el[0].style.display === 'none') { return false; }
	/* He is off the glass on purpose; the avoid poll must not haul him back. */
	if (thejawnCompanionHideState) { return false; }
	/* Mid-press/mid-drag he is the person's to place: nothing relocates
	   him until the release, whatever he is covering. */
	if (thejawnCompanionHeld(el)) { return false; }
	var rect = el[0].getBoundingClientRect ? el[0].getBoundingClientRect() : null;
	if (!rect || rect.width < 2 || rect.height < 2) { return false; }
	var windows = thejawnCompanionWindows();
	var obstacles = thejawnCompanionObstacles(thejawnCompanionSearchOpen());
	var controls = obstacles.controls;
	var soft = obstacles.soft;
	var g = thejawnCompanionGlass(el);
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	/* Look at where he is settling, not at the pixels of a step in flight: the
	   CSS transition leaves the rect over the window he just left, so the next
	   tick read him as still covered and stepped him again. The placed left/top
	   is the destination the move is animating toward. */
	var me = (isFinite(left) && isFinite(top))
		? thejawnCompanionBox(left, top, g.w, g.h)
		: { left: rect.left, top: rect.top, right: rect.right, bottom: rect.bottom };
	var blocked = false, i;
	for (i = 0; i < windows.length; i++) {
		if (thejawnCompanionBlocking(me, windows[i], thejawnCompanionAvoidMargin)) { blocked = true; break; }
	}
	if (!blocked) {
		for (i = 0; i < controls.length; i++) {
			if (thejawnCompanionBlocking(me, controls[i], thejawnCompanionControlMargin)) { blocked = true; break; }
		}
	}
	var softCovered = false;
	for (i = 0; i < soft.length; i++) {
		if (thejawnCompanionOverlaps(me, soft[i], thejawnCompanionSoftMargin)) { softCovered = true; break; }
	}
	var avoidState = (blocked ? 'blocked' : 'clear') + '|' + (softCovered ? 'soft' : 'clear');
	if (avoidState !== thejawnCompanionAvoidState) {
		thejawnCompanionAvoidState = avoidState;
		thejawnCompanionLog('state ' + avoidState
			+ ' at=' + Math.round(isFinite(left) ? left : me.left)
			+ ',' + Math.round(isFinite(top) ? top : me.top)
			+ ' ' + thejawnCompanionObstacleSummary(windows, controls, soft));
	}
	var geometry = {
		w: g.w, h: g.h, vw: g.vw, vh: g.vh, limit: g.limit, bar: g.bar,
		windows: windows, controls: controls, soft: soft,
		hint: thejawnCompanionHint,
		margin: thejawnCompanionAvoidMargin, over: g.over, controlMargin: thejawnCompanionControlMargin,
		softMargin: thejawnCompanionSoftMargin
	};
	if (!blocked) {
		/* A clear manual drop holds, even when a more-used spot is free. Once
		   that drop is covered, the weekly ranking takes over: first, then
		   second, then third, then staying out of the way. */
		var plan = thejawnCompanionHomeTarget(thejawnCompanionManualSpot, thejawnCompanionAreas, geometry);
		if (plan.manual) {
			thejawnCompanionManualSpot = { left: plan.manual.left, top: plan.manual.top };
		}
		else if (thejawnCompanionManualSpot) {
			thejawnCompanionManualSpot = null;
			thejawnCompanionSave(el);
		}
		var target = plan.spot;
		var moveReason = plan.manual ? 'manual-home' : 'home';
		/* The person's own drop holds, even when it covers text or a picture.
		   Only an automatic target gives way to a fully clear spot. */
		var manualHold = !!plan.manual;
		if (!manualHold && target && target.soft && !softCovered) { target = null; }
		if (!manualHold && softCovered && (!target || target.soft)) {
			var clearSpot = thejawnCompanionAvoidSpot({
				pos: { left: isFinite(left) ? left : g.vw - g.w - 16, top: isFinite(top) ? top : g.vh - g.h - g.bar - 16 },
				w: g.w, h: g.h, vw: g.vw, vh: g.vh, limit: g.limit, bar: g.bar,
				windows: windows, controls: controls, soft: soft, over: g.over
			});
			if (clearSpot && clearSpot.free) { target = clearSpot; moveReason = 'soft'; }
		}
		if (!target) { return false; }
		if (isFinite(left) && isFinite(top)
			&& Math.abs(target.left - left) < 2 && Math.abs(target.top - top) < 2) {
			return false;
		}
		thejawnCompanionLog('move ' + moveReason
			+ ' from=' + Math.round(isFinite(left) ? left : me.left)
			+ ',' + Math.round(isFinite(top) ? top : me.top)
			+ ' to=' + Math.round(target.left) + ',' + Math.round(target.top)
			+ ' ' + thejawnCompanionObstacleSummary(windows, controls, soft));
		thejawnCompanionRelocate(el, target);
		return true;
	}
	/* A window or a control covering a manual spot does not evict him:
	   the person put him there deliberately. Only a manual spot he is no
	   longer standing on (moved by a non-avoid pass) gives way here. */
	if (thejawnCompanionManualSpot && isFinite(left) && isFinite(top)
		&& Math.abs(thejawnCompanionManualSpot.left - left) <= 2
		&& Math.abs(thejawnCompanionManualSpot.top - top) <= 2) {
		return false;
	}
	/* Look before he steps. If a usual spot is clear he lands there directly:
	   the nearest clear cell is only a way-station he would leave again on the
	   next tick (he goes home whenever a usual spot is clear), so choosing it
	   would spend two moves on one obstruction. */
	var avoid = thejawnCompanionAvoidSpot({
		pos: { left: isFinite(left) ? left : g.vw - g.w - 16, top: isFinite(top) ? top : g.vh - g.h - g.bar - 16 },
		w: g.w, h: g.h, vw: g.vw, vh: g.vh, limit: g.limit, bar: g.bar,
		windows: windows, controls: controls, soft: soft, over: g.over
	});
	var home = thejawnCompanionAreaHome(thejawnCompanionAreas, geometry);
	var spot = thejawnCompanionStepSpot(home, avoid);
	if (!spot) { return false; }
	/* No fully free spot and he is already at the best partial one: stay put
	   rather than twitching against the same control every tick. */
	if (isFinite(left) && isFinite(top)
		&& Math.abs(spot.left - left) < 2 && Math.abs(spot.top - top) < 2) {
		return false;
	}
	thejawnCompanionLog('move escape from=' + Math.round(isFinite(left) ? left : me.left)
		+ ',' + Math.round(isFinite(top) ? top : me.top)
		+ ' to=' + Math.round(spot.left) + ',' + Math.round(spot.top)
		+ ' source=' + (spot === avoid ? 'grid' : 'home')
		+ ' ' + thejawnCompanionObstacleSummary(windows, controls, soft));
	thejawnCompanionRelocate(el, spot);
	return true;
}

/* --- following the app in front -------------------------------------------
   A character is the Guide's face for the app currently in front. The
   avoidance tick asks topWindow() which app is raised ('' when the desktop
   is bare), and the server resolves that to an app host or the house choice.
   The check is throttled to about every 700ms and only fetches when the app
   changed; a sequence number drops a reply that answers an older app. */
var thejawnCompanionFollowAt = 0;
var thejawnCompanionFollowAppSeen = null;
var thejawnCompanionFollowSeq = 0;
var THEJAWN_COMPANION_FOLLOW_MS = 700;

function thejawnCompanionFrontApp() {
	if (typeof topWindow != 'function') { return ''; }
	var app = topWindow();
	return app ? String(app) : '';
}

function thejawnCompanionFollowApp(force) {
	var el = thejawnCompanionEl();
	if (!el.length || el.css('display') === 'none') { return false; }
	var now = Date.now();
	if (!force && now - thejawnCompanionFollowAt < THEJAWN_COMPANION_FOLLOW_MS) { return false; }
	var app = thejawnCompanionFrontApp();
	if (!force && thejawnCompanionFollowAppSeen !== null && app === thejawnCompanionFollowAppSeen) { return false; }
	thejawnCompanionFollowAt = now;
	thejawnCompanionFollowAppSeen = app;
	var seq = ++thejawnCompanionFollowSeq;
	$.ajax({
		url: '/manager/wellness?app_host=' + encodeURIComponent(app),
		type: 'GET',
		dataType: 'json',
		success: function (r) {
			/* Only the newest app's answer may change a face. */
			if (seq !== thejawnCompanionFollowSeq) { return; }
			if (!r || r.ok === false || !r.character) { return; }
			var wantCharacter = String(r.character);
			var wantChoice = String(r.value == null ? wantCharacter : r.value);
			var haveCharacter = thejawnCompanionCharacterId();
			var haveChoice = String(el.attr('data-face-choice') || el.attr('data-character-choice') || '');
			var wantStyle = String(r.style || '');
			var haveStyle = String(el.attr('data-character-style') || 'cartoon');
			if (wantCharacter !== haveCharacter || wantChoice !== haveChoice
				|| (wantStyle && wantStyle !== haveStyle)) {
				thejawnCompanionAdoptCharacter(r);
			}
		},
		error: function () {
			/* A failed check is not a known app: try again on the next tick. */
			if (seq === thejawnCompanionFollowSeq) { thejawnCompanionFollowAppSeen = null; }
		}
	});
	return true;
}

function thejawnCompanionAvoidTick() {
	if (thejawnCompanionGazeIdle(Date.now(), thejawnCompanionLastMoveAt, thejawnCompanionGazeIdleMs)) {
		var el = thejawnCompanionEl();
		var svg = el.length ? el.find('svg')[0] : null;
		var state = svg && svg.__thejawnFace;
		if (state) {
			state.opts = state.opts || {};
			var gaze = state.opts.gaze;
			if (!gaze || gaze.x !== 0 || gaze.y !== 0) {
				state.opts.gaze = { x: 0, y: 0 };
				if (state.motion !== 'idle' && typeof state.wake === 'function') { state.wake(); }
			}
		}
	}
	var drag_el = thejawnCompanionEl();
	if (drag_el.length && drag_el.hasClass('thejawn_companion_dragging') && thejawnCompanionDragStartedAt
		&& Date.now() - thejawnCompanionDragStartedAt >= THEJAWN_DRAG_RAGE_MS) {
		thejawnCompanionApplyDragReaction('rage');
	}
	if (drag_el.length && typeof thejawnFaceWatchShuffle === 'function') {
		var watchSvg = drag_el.find('svg')[0];
		if (watchSvg) { thejawnFaceWatchShuffle(watchSvg); }
	}
	thejawnCompanionFollowApp();
	thejawnCompanionChaseIdleTick();
	thejawnCompanionAvoid();
}

function thejawnCompanionAvoidStart() {
	if (thejawnCompanionAvoidTimer) { return; }
	thejawnCompanionAvoidTimer = setInterval(thejawnCompanionAvoidTick, 1000);
}

function thejawnCompanionAvoidStop() {
	if (thejawnCompanionAvoidTimer) { clearInterval(thejawnCompanionAvoidTimer); thejawnCompanionAvoidTimer = null; }
}

function thejawnCompanionSetFaceAct(act, loop, speed) {
	var el = thejawnCompanionEl();
	var svg = el.length ? el.find('svg')[0] : null;
	var state = svg && svg.__thejawnFace;
	if (!state) { return; }
	state.opts = state.opts || {};
	if (act) {
		state.opts.act = act;
		state.opts.actPhase = 0;
		state.opts.actLoop = !!loop;
		state.opts.actSpeed = speed || 1;
	}
	else {
		state.opts.act = '';
		state.opts.actPhase = 0;
		state.opts.actLoop = false;
		delete state.opts.actSpeed;
	}
}

/* The tickle mood ladder in the DOM: apply a step only when it changes, so the
   face rig blends once and the arms do not restart every pointer sample. */
function thejawnCompanionChaseMoodApply(el, mood) {
	mood = mood || '';
	if (mood === thejawnCompanionChaseMood) { return; }
	thejawnCompanionChaseMood = mood;
	if (mood === 'raging') {
		thejawnCompanionSetFaceMood(el, 'raging');
		thejawnCompanionSetFaceAct('rage', true, 2.4);
	}
	else if (mood) {
		thejawnCompanionSetFaceMood(el, mood);
		thejawnCompanionSetFaceAct('');
	}
	else {
		thejawnCompanionSetFaceAct('');
		thejawnCompanionSetFaceMood(el, thejawnCompanionHomeMood);
	}
}

/* Put him at an exact spot, off the glass included: hide and peek use this,
   since the ordinary place clamps him back inside the glass. */
function thejawnCompanionPlaceExact(el, pos) {
	pos = pos || {};
	el.css({
		left: Math.round(thejawnCompanionNum(pos.left, 0)) + 'px',
		top: Math.round(thejawnCompanionNum(pos.top, 0)) + 'px',
		right: 'auto', bottom: 'auto'
	});
}

function thejawnCompanionChaseReset() {
	thejawnCompanionChaseHeat = 0;
	thejawnCompanionChaseAt = 0;
	thejawnCompanionChaseLast = null;
	thejawnCompanionChaseMood = '';
}

function thejawnCompanionHideClearTimers() {
	if (thejawnCompanionHideTimer) { clearTimeout(thejawnCompanionHideTimer); thejawnCompanionHideTimer = null; }
	if (thejawnCompanionReturnTimer) { clearTimeout(thejawnCompanionReturnTimer); thejawnCompanionReturnTimer = null; }
}

/* He has had enough of the chase: slide out past the edge he came in by and
   wait before peeking. Hiding from a peek keeps that same corner so the move
   is a straight retreat, not a visible sweep across the screen; the next peek
   picks a different corner while he is still fully off the glass. */
function thejawnCompanionHideNow() {
	var el = thejawnCompanionEl();
	if (!el.length || !el[0] || el[0].style.display === 'none') { return false; }
	thejawnCompanionHideClearTimers();
	thejawnCompanionChaseReset();
	thejawnCompanionPeekMoved = false;
	thejawnCompanionHovering = false;
	thejawnCompanionSetFaceAct('');
	thejawnCompanionSetFaceMood(el, thejawnCompanionHomeMood);
	thejawnBubbleHide(true);
	/* The tickle is a hint: "not here". Remember the spot as shunned and drop
	   a pin on it before sliding off the glass, so the return home goes
	   somewhere else. Save while he still has the real coordinates. */
	var hereLeft = parseFloat(el.css('left')), hereTop = parseFloat(el.css('top'));
	if (isFinite(hereLeft) && isFinite(hereTop)) {
		thejawnCompanionHint = { left: Math.round(hereLeft), top: Math.round(hereTop),
			until: Date.now() + THEJAWN_HINT_MS };
		var dropped = false;
		if (thejawnCompanionManualSpot
			&& Math.abs(thejawnCompanionManualSpot.left - hereLeft) <= 2
			&& Math.abs(thejawnCompanionManualSpot.top - hereTop) <= 2) {
			thejawnCompanionManualSpot = null;
			dropped = true;
		}
		var keptAreas = [];
		for (var ai = 0; ai < thejawnCompanionAreas.length; ai++) {
			if (thejawnCompanionHinted(thejawnCompanionAreas[ai], thejawnCompanionHint, Date.now())) {
				dropped = true;
			} else {
				keptAreas.push(thejawnCompanionAreas[ai]);
			}
		}
		if (dropped) {
			thejawnCompanionAreas = keptAreas;
			thejawnCompanionSave(el);
		}
	}
	var g = thejawnCompanionGlass(el);
	var corner = thejawnCompanionHideCorner;
	if (corner < 0) { corner = thejawnCompanionPeekCorner(-1); }
	thejawnCompanionHideCorner = corner;
	var off = thejawnCompanionCornerSpot(corner, g.w, g.h, g.vw, g.vh, g.limit, g.bar, 0, 0);
	thejawnCompanionHideState = 'hidden';
	el.removeClass('thejawn_companion_returning');
	el.addClass('thejawn_companion_moving');
	thejawnCompanionPlaceExact(el, off);
	thejawnCompanionHideTimer = setTimeout(function () {
		thejawnCompanionHideTimer = null;
		thejawnCompanionPeek(el);
	}, THEJAWN_HIDE_PEEK_MS);
	return true;
}

/* Peek back from a corner after the hidden beat. The move to a new corner is
   made with no transition while he is still fully off the glass, so the only
   part the person sees is the corner easing back into view. */
function thejawnCompanionPeek(el) {
	if (!el || !el.length) { el = thejawnCompanionEl(); }
	if (!el.length || !el[0] || el[0].style.display === 'none') { return; }
	if (thejawnCompanionHideState !== 'hidden') { return; }
	thejawnCompanionHideClearTimers();
	var g = thejawnCompanionGlass(el);
	var corner = thejawnCompanionPeekCorner(thejawnCompanionHideCorner);
	thejawnCompanionHideCorner = corner;
	var pw = Math.max(8, Math.round(g.w * THEJAWN_PEEK_FRACTION));
	var ph = Math.max(8, Math.round(g.h * THEJAWN_PEEK_FRACTION));
	var off = thejawnCompanionCornerSpot(corner, g.w, g.h, g.vw, g.vh, g.limit, g.bar, 0, 0);
	var peek = thejawnCompanionCornerSpot(corner, g.w, g.h, g.vw, g.vh, g.limit, g.bar, pw, ph);
	el.removeClass('thejawn_companion_moving');
	thejawnCompanionPlaceExact(el, off);
	if (el[0].offsetWidth !== undefined) { void el[0].offsetWidth; }
	thejawnCompanionHideState = 'peek';
	thejawnCompanionPeekMoved = false;
	el.addClass('thejawn_companion_moving');
	thejawnCompanionPlaceExact(el, peek);
	thejawnCompanionSetFaceMood(el, 'annoyed');
}

/* Any real pointer move while he peeks starts the patience timer once; a still
   pointer leaves him at the corner indefinitely, and a rapid move over him is
   still free to fill the chase meter and send him back into hiding. */
function thejawnCompanionPeekArm(el) {
	if (thejawnCompanionHideState !== 'peek') { return false; }
	var step = thejawnCompanionPeekWait({ moved: thejawnCompanionPeekMoved }, true,
		THEJAWN_PEEK_PATIENCE_MS);
	thejawnCompanionPeekMoved = step.moved;
	if (!step.wait) { return false; }
	if (!el || !el.length) { el = thejawnCompanionEl(); }
	thejawnCompanionHideTimer = setTimeout(function () {
		thejawnCompanionHideTimer = null;
		if (thejawnCompanionHideState === 'peek') { thejawnCompanionReturnHomeSlow(el); }
	}, step.wait);
	return true;
}

/* The coast is clear: let him walk his usual spot back under him over a slow
   transition, then hand him back to the ordinary desktop manners. */
function thejawnCompanionReturnHomeSlow(el) {
	if (!el || !el.length) { el = thejawnCompanionEl(); }
	if (!el.length || !el[0]) { return false; }
	thejawnCompanionHideClearTimers();
	thejawnCompanionChaseReset();
	thejawnCompanionHideState = 'returning';
	thejawnCompanionHideCorner = -1;
	thejawnCompanionPeekMoved = false;
	thejawnCompanionHovering = false;
	thejawnCompanionSetFaceAct('');
	thejawnCompanionSetFaceMood(el, thejawnCompanionHomeMood);
	el.removeClass('thejawn_companion_moving');
	el.addClass('thejawn_companion_moving thejawn_companion_returning');
	thejawnCompanionRestore(el);
	thejawnCompanionReturnTimer = setTimeout(function () {
		thejawnCompanionReturnTimer = null;
		thejawnCompanionHideState = '';
		el.removeClass('thejawn_companion_moving thejawn_companion_returning');
		thejawnCompanionSettleBubble(el);
	}, THEJAWN_RETURN_MS + 120);
	return true;
}

/* Forget a hide, a peek or a return at once (he was turned off, his status
   changed, or the page is being resized out from under him). */
function thejawnCompanionHideCancel(el) {
	var was = thejawnCompanionHideState;
	thejawnCompanionHideClearTimers();
	thejawnCompanionHideState = '';
	thejawnCompanionHideCorner = -1;
	thejawnCompanionPeekMoved = false;
	thejawnCompanionChaseReset();
	if (!el || !el.length) { el = thejawnCompanionEl(); }
	if (el.length) {
		el.removeClass('thejawn_companion_moving thejawn_companion_returning');
		if (was) { thejawnCompanionRestore(el); }
	}
	return was;
}

function thejawnCompanionApplyDragReaction(reaction) {
	if (thejawnCompanionStatus() !== 'active') { return; }
	if (!reaction || reaction === thejawnCompanionDragReactionState) { return; }
	thejawnCompanionDragReactionState = reaction;
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	if (reaction === 'happy') {
		thejawnCompanionSetFaceMood(el, 'pleased');
		thejawnCompanionSetFaceAct('');
	}
	else if (reaction === 'dizzy') {
		thejawnCompanionSetFaceMood(el, 'dizzy');
		thejawnCompanionSetFaceAct('dizzy', true, 0.9);
	}
	else if (reaction === 'puke') {
		thejawnCompanionSetFaceMood(el, 'concerned');
		thejawnCompanionSetFaceAct('puke', true, 1.4);
	}
	else if (reaction === 'rage') {
		thejawnCompanionSetFaceMood(el, 'raging');
		thejawnCompanionSetFaceAct('rage', true, 2.6);
	}
}

/* When the pointer stops tickling, the chase meter cools and the mood steps
   back down to calm. The 300ms poll calls this; an active pointer resets
   ChaseAt on every sample, so this never fights a live tickle. */
function thejawnCompanionChaseIdleTick() {
	if (!thejawnCompanionChaseHeat && !thejawnCompanionChaseMood) { return; }
	if (thejawnCompanionHideState) { return; }
	var el = thejawnCompanionEl();
	if (!el.length || !el[0] || el[0].style.display === 'none') { return; }
	if (thejawnCompanionStatus() === 'idle') { return; }
	var now = Date.now();
	var dt = thejawnCompanionChaseAt > 0 ? Math.max(0, now - thejawnCompanionChaseAt) : 0;
	if (dt < 180) { return; }
	var heat = Math.max(0, thejawnCompanionChaseHeat - dt * THEJAWN_CHASE_COOL);
	thejawnCompanionChaseHeat = heat;
	thejawnCompanionChaseAt = now;
	thejawnCompanionChaseMoodApply(el, thejawnCompanionChaseMoodFor(heat, THEJAWN_CHASE_FULL_MS));
}

/* One pointer sample: aim the eyes at the pointer. */
function thejawnCompanionTrackPointer(e) {
	var el = thejawnCompanionEl();
	if (!el.length || !el[0] || el[0].style.display === 'none') { return; }
	/* A drag is the person moving him, not the pointer bothering him. */
	if (el.hasClass('thejawn_companion_dragging')) { return; }
	var x = thejawnCompanionNum(e && e.clientX, 0);
	var y = thejawnCompanionNum(e && e.clientY, 0);
	thejawnCompanionLastMoveAt = Date.now();
	/* Calm follows the pointer too; only Idle, the completely still status,
	   keeps the preset's forward look. The activity clock above still runs, so
	   idle acts keep waiting. */
	if (thejawnCompanionStatus() === 'idle') { return; }
	var rect = el[0].getBoundingClientRect ? el[0].getBoundingClientRect() : null;
	if (!rect) { return; }
	var svg = el[0].querySelector ? el[0].querySelector('svg') : null;
	var state = svg && svg.__thejawnFace;
	if (state) {
		var v = thejawnCompanionViewport();
		state.opts = state.opts || {};
		var hadGaze = !!(state.opts.gaze
			&& (state.opts.gaze.x !== 0 || state.opts.gaze.y !== 0));
		state.opts.gaze = thejawnCompanionGaze(rect, x, y, v.w, v.h);
		/* A calm face rests on a one-second timer, but follows an active gaze
		   at its own frame rate. Only the first aim after a rest wakes it; the
		   running gaze loop reads the newer target on its next pass. */
		if (!hadGaze && state.motion !== 'idle' && typeof state.wake === 'function') {
			state.wake();
		}
	}
}

/* Pointer samples feed the chase meter. Speed is measured between any two
   samples, but only a fast sample over him heats it; the bubble is the person
   talking to him, not chasing him. A peeking corner counts: keep at it and he
   hides again, and the peek's patience is what eventually takes him home. */
function thejawnCompanionChaseSample(e) {
	var now = Date.now();
	var x = thejawnCompanionNum(e && e.clientX, 0);
	var y = thejawnCompanionNum(e && e.clientY, 0);
	var last = thejawnCompanionChaseLast;
	var speed = 0;
	if (last && now > last.at) {
		var dx = x - last.x, dy = y - last.y;
		speed = Math.sqrt(dx * dx + dy * dy) / (now - last.at);
	}
	thejawnCompanionChaseLast = { x: x, y: y, at: now };
	var el = thejawnCompanionEl();
	if (!el.length || !el[0] || el[0].style.display === 'none'
		|| thejawnCompanionStatus() === 'idle') {
		thejawnCompanionChaseReset();
		return;
	}
	if (el.hasClass('thejawn_companion_dragging')) { thejawnCompanionChaseReset(); return; }
	if (thejawnCompanionHideState === 'hidden') { thejawnCompanionChaseReset(); return; }
	/* A peek's return waits for a real move; this is that move. */
	if (thejawnCompanionHideState === 'peek') { thejawnCompanionPeekArm(el); }
	var rect = el[0].getBoundingClientRect ? el[0].getBoundingClientRect() : null;
	if (!rect) { return; }
	var onBubble = !!(e && e.target && typeof $ !== 'undefined'
		&& $(e.target).closest('.thejawn_bubble').length);
	var over = !onBubble && x >= rect.left && x <= rect.right
		&& y >= rect.top && y <= rect.bottom;
	var step = thejawnCompanionChaseStep(
		{ heat: thejawnCompanionChaseHeat, at: thejawnCompanionChaseAt },
		{ now: now, speed: speed, over: over },
		{ rapid: THEJAWN_CHASE_RAPID, full: THEJAWN_CHASE_FULL_MS, cool: THEJAWN_CHASE_COOL });
	thejawnCompanionChaseHeat = step.heat;
	thejawnCompanionChaseAt = step.at;
	thejawnCompanionChaseMoodApply(el, thejawnCompanionChaseMoodFor(step.heat, THEJAWN_CHASE_FULL_MS));
	if (step.hide) { thejawnCompanionHideNow(); }
}

/* Show or hide him, live: the Health toggle calls this in the tab it was
   pressed in, and the server-rendered data-on decides every fresh load. */
function thejawnCompanionSet(on) {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	if (on) {
		thejawnCompanionMountFace(el);
		thejawnCompanionArmDrag(el);
		el.css('display', '');
		thejawnCompanionHideClearTimers();
		thejawnCompanionHideState = '';
		thejawnCompanionHideCorner = -1;
		thejawnCompanionPeekMoved = false;
		thejawnCompanionChaseReset();
		el.removeClass('thejawn_companion_returning');
		thejawnCompanionHovering = false;
		thejawnCompanionLastMoveAt = 0;
		thejawnCompanionDragStartedAt = 0;
		thejawnCompanionDragReactionState = '';
		thejawnCompanionRestore(el);
		thejawnCompanionRefreshAttentive();
		thejawnCompanionNoteActivity();
		thejawnCompanionScheduleDodge();
		thejawnBubbleStart();
		thejawnCompanionAvoidStart();
		thejawnCompanionAvoid();
	} else {
		thejawnCompanionAvoidStop();
		thejawnBubbleStop();
		/* A fresh turn-on checks the app in front again, even if it is the
		   one he was last following. */
		thejawnCompanionFollowAt = 0;
		thejawnCompanionFollowAppSeen = null;
		thejawnCompanionFollowSeq++;
		thejawnCompanionMenuClose();
		thejawnCompanionHideClearTimers();
		thejawnCompanionHideState = '';
		thejawnCompanionHideCorner = -1;
		thejawnCompanionPeekMoved = false;
		thejawnCompanionChaseReset();
		el.removeClass('thejawn_companion_moving thejawn_companion_returning');
		thejawnCompanionHovering = false;
		clearTimeout(thejawnCompanionDodgeTimer);
		thejawnCompanionDodgeTimer = null;
		thejawnCompanionDodgeFrom = null;
		thejawnCompanionDodgeTo = null;
		thejawnCompanionManualSpot = null;
		thejawnCompanionSuppressClickUntil = 0;
		thejawnCompanionObstaclesCache = { at: 0, controls: [], soft: [] };
		thejawnCompanionDragStartedAt = 0;
		thejawnCompanionDragReactionState = '';
		thejawnCompanionSetFaceAct('');
		var svg = el.find('svg')[0];
		if (svg && svg.__thejawnFace && svg.__thejawnFace.stop) { svg.__thejawnFace.stop(); }
		el.css('display', 'none');
	}
}

/* Switching status is live: the face remounts on the new motion mode, any
   running drag act is dropped, and the choice is saved for this machine
   through the shell's generic setting setter. */
function thejawnCompanionStopReactions() {
	thejawnCompanionHideCancel();
	thejawnCompanionDragStartedAt = 0;
	thejawnCompanionDragReactionState = '';
	thejawnCompanionSetFaceAct('');
}

function thejawnCompanionSetStatus(status) {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	var next = thejawnCompanionStatusName(status);
	if (thejawnCompanionStatusName(el.attr('data-status')) === next) { return; }
	el.attr('data-status', next);
	thejawnCompanionStopReactions();
	thejawnCompanionMountFace(el, true);
	thejawnCompanionNoteActivity();
	thejawnCompanionRefreshAttentive();
	if (typeof $ !== 'undefined' && $.post) {
		$.post('/manager/setting_setter', {
			app: 'health', setting: 'thejawn_companion_status',
			value: next, timestamp: Date.now()
		}, function () {}, 'json');
	}
}

/* The menu's Size rows write the same per-machine setting the Intelligence
   Guide pill writes, then resize him live; an open Guide pill follows. */
function thejawnCompanionSetSize(size) {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	var next = thejawnCompanionSizeName(size);
	if (thejawnCompanionSizeNow(el) === next) { return; }
	thejawnCompanionSize(next);
	if ($('#health_thejawn_size').length) { $('#health_thejawn_size').val(next); }
	if (typeof $ !== 'undefined' && $.post) {
		$.post('/manager/setting_setter', {
			app: 'health', setting: 'thejawn_companion_size',
			value: next, timestamp: Date.now()
		}, function () {}, 'json');
	}
}

/* The status menu itself: right-click on a desk, long-press on a phone (the
   shell's long-press helper dispatches the same contextmenu event). */
var thejawnCompanionMenu = null;
var thejawnCompanionSubmenu = null;
var thejawnCompanionSubmenuTimer = null;
/* A press that opens, uses or dismisses the context menu is not a tap on
   him: the stamp covers the opening press's own synthesised click, and the
   flag covers a press that began while the menu stood open (its pointerdown
   put the menu away, but its click is still his). */
var thejawnCompanionMenuOpenedAt = 0;
var thejawnCompanionMenuPressSeen = false;

/* The person's number 1 position: where he should stand by default, chosen by
   hand from the menu. It is written as the manual spot (which the home target
   already prefers over the ranking) and as the first usual spot, so it leads
   the ranking too when the manual spot is covered. Returns true when there was
   a clear spot to pin. */
function thejawnCompanionPinFirst() {
	var el = thejawnCompanionEl();
	if (!el.length || !el[0]) { return false; }
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (!isFinite(left) || !isFinite(top)) { return false; }
	var g = thejawnCompanionGlass(el);
	var obstacles = thejawnCompanionObstacles(true);
	var clear = thejawnCompanionFreeSpot({ left: left, top: top }, {
		w: g.w, h: g.h, vw: g.vw, vh: g.vh, limit: g.limit, bar: g.bar,
		windows: thejawnCompanionWindows(),
		controls: obstacles.controls,
		soft: obstacles.soft,
		margin: thejawnCompanionAvoidMargin, over: g.over,
		controlMargin: thejawnCompanionControlMargin,
		softMargin: thejawnCompanionSoftMargin
	});
	if (!clear) { return false; }
	var spot = { left: clear.left, top: clear.top };
	thejawnCompanionManualSpot = spot;
	thejawnCompanionHint = null;
	var list = [];
	for (var i = 0; i < thejawnCompanionAreas.length; i++) {
		var a = thejawnCompanionAreas[i];
		if (Math.abs(Number(a.left) - spot.left) <= 2 && Math.abs(Number(a.top) - spot.top) <= 2) { continue; }
		list.push(a);
	}
	var now = Date.now();
	/* A pinned spot keeps a week's worth of drops at its time, so it stays
	   ahead of a spot that only gathered a few drops by hand. */
	var drops = [];
	for (var d = 0; d < thejawnCompanionDropsMax; d++) { drops.push(now); }
	list.unshift({ left: spot.left, top: spot.top, vw: g.vw, vh: g.vh,
		drops: drops, count: drops.length, last: now });
	if (list.length > thejawnCompanionAreaMax) { list = list.slice(0, thejawnCompanionAreaMax); }
	thejawnCompanionAreas = list;
	thejawnCompanionSave(el);
	return true;
}

/* Is where he stands now the pinned number 1 spot? */
function thejawnCompanionPinActive(el) {
	if (!el || !el.length || !el[0] || !thejawnCompanionManualSpot) { return false; }
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (!isFinite(left) || !isFinite(top)) { return false; }
	return Math.abs(thejawnCompanionManualSpot.left - left) <= 2
		&& Math.abs(thejawnCompanionManualSpot.top - top) <= 2;
}

function thejawnCompanionMenuLabel(text) {
	return (typeof jawnosT == 'function') ? jawnosT(text) : text;
}

function thejawnCompanionMenuSubmenuClose() {
	clearTimeout(thejawnCompanionSubmenuTimer);
	thejawnCompanionSubmenuTimer = null;
	if (thejawnCompanionSubmenu) {
		thejawnCompanionSubmenu.remove();
		thejawnCompanionSubmenu = null;
	}
}

function thejawnCompanionMenuClose() {
	thejawnCompanionMenuSubmenuClose();
	if (thejawnCompanionMenu) { thejawnCompanionMenu.remove(); thejawnCompanionMenu = null; }
}

/* The one menu both Jawns show. The server owns the rows (labels, order,
   which are radio choices); this surface only fills in the local check marks
   and maps each id to a page action. The native GTK widget reads the same
   endpoint, so a row added here appears there too. */
var thejawnCompanionMenuFallbackSpec = {
	listening: 0,
	groups: [
		{ head: 'Activity', submenu: 1, items: [
			{ id: 'status:active', label: 'Active', kind: 'radio' },
			{ id: 'status:calm', label: 'Calm', kind: 'radio' },
			{ id: 'status:idle', label: 'Idle', kind: 'radio' }
		] },
		{ head: 'Size', submenu: 1, items: [
			{ id: 'size:small', label: 'Small', kind: 'radio' },
			{ id: 'size:medium', label: 'Medium', kind: 'radio' },
			{ id: 'size:large', label: 'Large', kind: 'radio' },
			{ id: 'size:xl', label: 'Extra large', kind: 'radio' },
			{ id: 'size:gigantic', label: 'Gigantic', kind: 'radio' },
			{ id: 'size:humungous', label: 'Humungous', kind: 'radio' }
		] },
		{ head: 'Jawn', items: [
			{ id: 'surface:webui', label: 'WebUI Jawn', kind: 'radio' },
			{ id: 'surface:desktop', label: 'Desktop overlay', kind: 'radio' },
			{ id: 'surface:adaptive', label: 'Adaptive', kind: 'radio' }
		] },
		{ head: 'Position', items: [
			{ id: 'position:pin', label: 'Set as number 1 position', kind: 'radio' }
		] },
		{ head: null, items: [
			{ id: 'chat:open', label: 'Chat', kind: 'item' },
			{ id: 'outfit:next', label: 'Change outfit', kind: 'item' },
			{ id: 'listen:toggle', label: 'Start listening', kind: 'item' },
			{ id: 'open:webui', label: 'Open WebUI', kind: 'item' },
			{ id: 'open:desktop', label: 'Open Desktop', kind: 'item' },
			{ id: 'quit:jawn', label: 'Quit the floating Jawn', kind: 'item' }
		] }
	]
};

function thejawnCompanionMenuChecked(id, el) {
	if (id.indexOf('status:') === 0) { return id.slice(7) === thejawnCompanionStatus(); }
	if (id.indexOf('size:') === 0) { return thejawnCompanionSizeName(id.slice(5)) === thejawnCompanionSizeNow(el); }
	if (id.indexOf('character:') === 0) {
		return id.slice(10) === String(el.attr('data-character-choice') || 'jawn');
	}
	if (id === 'position:pin') { return thejawnCompanionPinActive(el); }
	if (id === 'surface:webui') { return String(el.attr('data-voice-surface') || '') === 'webui'; }
	if (id === 'surface:desktop') { return String(el.attr('data-voice-surface') || '') === 'desktop'; }
	if (id === 'surface:adaptive') { return String(el.attr('data-voice-surface') || '') === 'adaptive'; }
	return false;
}

function thejawnVoiceListening() {
	var el = thejawnCompanionEl();
	return !!(thejawnVoiceActive
		|| (el.length && el.attr('data-voice-on') === '1')
		|| (el.length && el.hasClass('thejawn_companion_listening')));
}

function thejawnVoiceStart() {
	var el = thejawnCompanionEl();
	$.ajax({
		url: '/manager/sound/wake', type: 'POST',
		data: { action: 'enable' }, dataType: 'json',
		success: function (r) {
			if (r && r.ok) {
				el.attr('data-voice-on', '1');
				thejawnVoiceShow();
			}
			else {
				thejawnBubbleShowLocal((r && r.error) || 'I could not start listening.', false);
			}
		},
		error: function () {
			thejawnBubbleShowLocal('I could not start listening.', false);
		}
	});
}

/* The same rotation the native menu offers: step to the next coat, in the
   house's wardrobe order, and hold it on the mounted face. */
function thejawnCompanionNextOutfit() {
	var el = thejawnCompanionEl();
	var svg = el.length ? el.find('svg')[0] : null;
	if (!svg || typeof thejawnFaceMount != 'function') { return; }
	var list = (typeof THEJAWN_OUTFITS !== 'undefined' && THEJAWN_OUTFITS.length) ? THEJAWN_OUTFITS : [];
	if (!list.length) { return; }
	var current = String(el.attr('data-outfit-lock') || '');
	if (!current) {
		var character = svg.getAttribute('data-character') || 'jawn';
		current = (character === 'jawn' && typeof thejawnOutfitToday == 'function')
			? thejawnOutfitToday()
			: (svg.getAttribute('data-default-outfit') || 'plain');
	}
	var index = list.indexOf(current);
	index = (index < 0) ? 0 : ((index + 1) % list.length);
	el.attr('data-outfit-lock', list[index]);
	thejawnCompanionMountFace(el, true);
	thejawnCompanionNoteActivity();
}

/* The Character rows write the same house-wide choice the Intelligence Guide
   pill writes, then mount the returned rig and persona at once so the face
   changes without a reload. Shuffle is a choice, not a character: the server
   resolves this slot's character and the face keeps rotating from there. */
function thejawnCompanionSetCharacter(value) {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	$.ajax({
		url: '/manager/intelligence/guide', type: 'POST', dataType: 'json',
		data: {
			op: 'guide_character',
			value: value,
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : ''
		},
		success: function (r) {
			if (!r || r.ok === false) { return; }
			var choice = String(r.value == null ? value : r.value);
			el.attr('data-character-choice', choice);
			thejawnCompanionAdoptCharacter(r);
		}
	});
}

function thejawnCompanionMenuAct(id) {
	if (!id) { return; }
	if (id === 'chat:open') { thejawnCompanionOpen(); return; }
	if (id.indexOf('status:') === 0) { thejawnCompanionSetStatus(id.slice(7)); return; }
	if (id.indexOf('size:') === 0) { thejawnCompanionSetSize(id.slice(5)); return; }
	if (id.indexOf('character:') === 0) { thejawnCompanionSetCharacter(id.slice(10)); return; }
	if (id === 'position:pin') { thejawnCompanionPinFirst(); return; }
	if (id === 'outfit:next') { thejawnCompanionNextOutfit(); return; }
	if (id === 'listen:toggle') {
		if (thejawnVoiceListening()) { thejawnVoiceStop(); }
		else { thejawnVoiceStart(); }
		return;
	}
	if (id === 'open:webui') { thejawnCompanionOpenWebUI(); return; }
	if (id === 'open:desktop') { thejawnCompanionOpenDesktop(); return; }
	if (id === 'surface:webui') { thejawnCompanionUseWebUI(); return; }
	if (id === 'surface:desktop') { thejawnCompanionUseDesktop(); return; }
	if (id === 'surface:adaptive') { thejawnCompanionUseAdaptive(); return; }
	if (id === 'quit:jawn') { thejawnCompanionSet(false); return; }
}

function thejawnCompanionSurfacePost(surface, done) {
	$.post('/manager/sound/wake/surface', { surface: surface }, function (r) {
		if (r && r.ok) { done(r); return; }
		thejawnBubbleShowLocal((r && r.error) || 'I could not switch Jawn just now.', false);
	}, 'json').fail(function () {
		thejawnBubbleShowLocal('I could not switch Jawn just now.', false);
	});
}

/* Tell the phone's native overlay which surface this machine chose, when
   that bridge exists. The desktop widget learns the same setting by polling
   the wake reading, so this is a no-op in a plain browser. */
function thejawnCompanionNoteSurface(surface) {
	if (typeof window !== 'undefined' && window.JawnOverlay
			&& typeof window.JawnOverlay.surface === 'function') {
		try { window.JawnOverlay.surface(String(surface || '')); } catch (e) { }
	}
}

/* Take the overlay off the glass and show the in-page companion. */
function thejawnCompanionUseWebUI() {
	thejawnCompanionSurfacePost('webui', function () {
		var el = thejawnCompanionEl();
		thejawnCompanionLog('surface webui; page face on, native overlay off');
		thejawnCompanionNoteSurface('webui');
		el.attr('data-voice-surface', 'webui');
		el.removeAttr('data-voice-native');
		el.attr('data-on', 'on');
		el.css('display', '');
		thejawnCompanionSet(true);
		thejawnCompanionGazeNotice();
		thejawnBubbleShowLocal('Jawn is in the WebUI now.', false);
	});
}

/* Hand him to the native overlay, if this machine has one. */
function thejawnCompanionUseDesktop() {
	thejawnCompanionSurfacePost('desktop', function (r) {
		var el = thejawnCompanionEl();
		/* The phone's overlay is native, so the server's GTK widget reading is
		   not the authority there: the bridge is. */
		var nativeOverlay = (typeof window !== 'undefined' && window.JawnOverlay
			&& typeof window.JawnOverlay.surface === 'function');
		if (!r || (!r.widget_running && !nativeOverlay)) {
			/* The manager could not put the overlay on the glass: it needs the
			   desktop app running, or the widget binary under the tree. Leave
			   the page companion where he is and keep the menu honest, so a
			   switch that did not happen never reads as if it did. */
			el.attr('data-voice-surface', 'webui');
			el.removeAttr('data-voice-native');
			thejawnBubbleShowLocal('The desktop overlay is not available on this machine.', false);
			return;
		}
		thejawnCompanionLog('surface desktop; handing the face to the native overlay');
		thejawnCompanionNoteSurface('desktop');
		el.attr('data-voice-surface', 'desktop');
		el.attr('data-voice-native', '1');
		el.attr('data-on', 'off');
		thejawnCompanionSet(false);
		thejawnVoiceLayoutLast = '';
		thejawnVoiceLayoutReport();
		thejawnCompanionGazeNotice();
		/* The native window watches its own pid on the desktop; the phone's
		   overlay is kept alive by its activity. */
		if (!nativeOverlay) { thejawnVoiceNativeWatch(); }
	});
}

/* Keep the page face while this window is in front and hand the glass to the
   native companion the moment it is not. The desktop widget and the Android
   overlay read the same choice; the page reports focus on the layout beat so
   the widget can step aside and come back without a reload. */
function thejawnCompanionUseAdaptive() {
	thejawnCompanionSurfacePost('adaptive', function (r) {
		var el = thejawnCompanionEl();
		thejawnCompanionLog('surface adaptive; page in front, native overlay when not');
		thejawnCompanionNoteSurface('adaptive');
		el.attr('data-voice-surface', 'adaptive');
		el.removeAttr('data-voice-native');
		el.attr('data-on', 'on');
		el.css('display', '');
		thejawnVoiceAdaptiveStart(r && r.widget_running);
		thejawnCompanionGazeNotice();
		thejawnBubbleShowLocal('Jawn stays on the page while it is in front and steps to the desktop when it is not.', false);
	});
}

function thejawnCompanionOpenWebUI() {
	try { window.open(location.href, '_blank', 'noopener'); } catch (e) {}
}

/* Desktop means the app's own dashboard/control panel. The Qt/WebKit shell
   answers `admin_console`; a plain browser has no desktop to bring forward. */
function thejawnCompanionOpenDesktop() {
	var bridge = (window.webkit && window.webkit.messageHandlers
		&& window.webkit.messageHandlers.jawnos) || window.JawnAdmin;
	if (bridge && typeof jawnosAdminConsole === 'function') {
		jawnosAdminConsole();
		return;
	}
	thejawnBubbleShowLocal('The JawnOS desktop app is on the computer.', false);
}

function thejawnCompanionMenuRow(item, el) {
	var id = String(item.id || '');
	if (!id) { return null; }
	var radio = item.kind === 'radio';
	var checked = radio && thejawnCompanionMenuChecked(id, el);
	var row = $('<button type="button" class="thejawn_companion_menu_row"></button>')
		.attr('role', radio ? 'menuitemradio' : 'menuitem')
		.attr('data-menu-id', id)
		.attr('aria-checked', radio ? (checked ? 'true' : 'false') : null);
	if (radio) {
		row.append($('<span class="thejawn_companion_menu_check" aria-hidden="true"></span>')
			.text(checked ? '\u2713' : ''));
	}
	row.append($('<span class="thejawn_companion_menu_name"></span>')
		.text(thejawnCompanionMenuLabel(item.label || id)));
	return row;
}

function thejawnCompanionSubmenuCloseSoon() {
	clearTimeout(thejawnCompanionSubmenuTimer);
	thejawnCompanionSubmenuTimer = setTimeout(function () {
		thejawnCompanionSubmenuTimer = null;
		thejawnCompanionMenuSubmenuClose();
	}, 180);
}

/* A submenu opens toward the side that has room: right of the parent row,
   or left when the right edge is too near; it is clamped vertically too. */
function thejawnCompanionMenuSubmenuShow(parent, group, el) {
	thejawnCompanionMenuSubmenuClose();
	var items = (group && group.items) || [];
	if (!items.length) { return; }
	var menu = $('<div class="thejawn_companion_menu thejawn_companion_submenu" role="menu"></div>');
	for (var i = 0; i < items.length; i++) {
		var row = thejawnCompanionMenuRow(items[i] || {}, el);
		if (row) { menu.append(row); }
	}
	menu.on('click', '.thejawn_companion_menu_row', function (e) {
		e.preventDefault();
		e.stopPropagation();
		var id = $(this).attr('data-menu-id');
		thejawnCompanionMenuClose();
		thejawnCompanionMenuAct(id);
	});
	menu.on('mouseenter', function () {
		clearTimeout(thejawnCompanionSubmenuTimer);
		thejawnCompanionSubmenuTimer = null;
	});
	menu.on('mouseleave', thejawnCompanionSubmenuCloseSoon);
	$('body').append(menu);
	var parentBox = parent[0].getBoundingClientRect();
	var w = menu.outerWidth() || 150;
	var h = menu.outerHeight() || 120;
	var vw = (typeof window !== 'undefined' && window.innerWidth) ? window.innerWidth : $(window).width();
	var vh = (typeof window !== 'undefined' && window.innerHeight) ? window.innerHeight : $(window).height();
	var left = parentBox.right + 4;
	if (left + w > vw - 8) { left = parentBox.left - w - 4; }
	left = Math.max(8, Math.min(left, vw - w - 8));
	var top = parentBox.top;
	if (top + h > vh - 8) { top = Math.max(8, vh - h - 8); }
	menu.css({ left: left + 'px', top: top + 'px' });
	thejawnCompanionSubmenu = menu;
}

function thejawnCompanionMenuRender(spec, x, y) {
	var el = thejawnCompanionEl();
	if (!el.length || !el[0]) { return; }
	thejawnCompanionMenuClose();
	thejawnCompanionMenuOpenedAt = Date.now();
	/* The spec is fetched fresh for this open, so its house choice is the
	   truth even when an earlier change came from the Intelligence pill. */
	if (spec && typeof spec.character === 'string' && spec.character) {
		el.attr('data-character-choice', spec.character);
	}
	var groups = (spec && spec.groups && spec.groups.length)
		? spec.groups : thejawnCompanionMenuFallbackSpec.groups;
	var menu = $('<div class="thejawn_companion_menu" role="menu"></div>');
	for (var g = 0; g < groups.length; g++) {
		var group = groups[g] || {};
		if (group.submenu) {
			var label = String(group.head || 'Activity');
			if (group.head === 'Status' || group.head === 'Activity') {
				var status = thejawnCompanionStatus();
				label = 'Activity: ' + status.charAt(0).toUpperCase() + status.slice(1);
			}
			else if (group.head === 'Size') {
				label += ': ' + thejawnCompanionSizeLabel(thejawnCompanionSizeNow(el));
			}
			else if (group.head === 'Character') {
				var characterChoice = String(el.attr('data-character-choice') || 'jawn');
				var characterItems = group.items || [];
				for (var ci = 0; ci < characterItems.length; ci++) {
					if (String(characterItems[ci].id || '') === 'character:' + characterChoice) {
						label += ': ' + String(characterItems[ci].label || characterChoice);
						break;
					}
				}
			}
			var parent = $('<button type="button" class="thejawn_companion_menu_row thejawn_companion_menu_parent"></button>')
				.attr('role', 'menuitem')
				.attr('aria-haspopup', 'true')
				.data('submenu-group', group);
			parent.append($('<span class="thejawn_companion_menu_name"></span>')
				.text(thejawnCompanionMenuLabel(label)));
			parent.append($('<span class="thejawn_companion_menu_arrow" aria-hidden="true">\u203a</span>'));
			parent.on('mouseenter', function () {
				clearTimeout(thejawnCompanionSubmenuTimer);
				thejawnCompanionMenuSubmenuShow($(this), $(this).data('submenu-group'), el);
			});
			parent.on('mouseleave', thejawnCompanionSubmenuCloseSoon);
			parent.on('click', function (e) {
				e.preventDefault();
				e.stopPropagation();
				thejawnCompanionMenuSubmenuShow($(this), $(this).data('submenu-group'), el);
			});
			menu.append(parent);
		}
		else {
			if (group.head) {
				menu.append($('<div class="thejawn_companion_menu_head"></div>')
					.text(thejawnCompanionMenuLabel(group.head)));
			}
			var items = group.items || [];
			for (var i = 0; i < items.length; i++) {
				var row = thejawnCompanionMenuRow(items[i] || {}, el);
				if (row) { menu.append(row); }
			}
		}
		if (g < groups.length - 1) {
			menu.append($('<div class="thejawn_companion_menu_sep" role="separator"></div>'));
		}
	}
	menu.on('click', '.thejawn_companion_menu_row', function (e) {
		if ($(this).hasClass('thejawn_companion_menu_parent')) { return; }
		e.preventDefault();
		e.stopPropagation();
		var id = $(this).attr('data-menu-id');
		if (!id) { return; }
		thejawnCompanionMenuClose();
		thejawnCompanionMenuAct(id);
	});
	menu.on('mouseleave', thejawnCompanionSubmenuCloseSoon);
	menu.on('mouseenter', function () {
		clearTimeout(thejawnCompanionSubmenuTimer);
		thejawnCompanionSubmenuTimer = null;
	});
	$('body').append(menu);
	var w = menu.outerWidth() || 160;
	var h = menu.outerHeight() || 160;
	var vw = (typeof window !== 'undefined' && window.innerWidth) ? window.innerWidth : $(window).width();
	var vh = (typeof window !== 'undefined' && window.innerHeight) ? window.innerHeight : $(window).height();
	/* Beside him, never over him: at the pointer the menu covered his face, so
	   the person choosing a row could not see the spot being pinned. It goes
	   to his right, flips to his left when the edge is near, and only the
	   clamped result can touch him on a very narrow screen. */
	var box = el[0].getBoundingClientRect ? el[0].getBoundingClientRect() : null;
	var left = NaN, top = NaN;
	if (box && box.width > 0) {
		left = box.right + 8;
		if (left + w > vw - 8) { left = box.left - w - 8; }
		top = box.top;
	}
	if (!isFinite(left)) { left = x; }
	if (!isFinite(top)) { top = y; }
	left = Math.max(8, Math.min(left, vw - w - 8));
	top = Math.max(8, Math.min(top, vh - h - 8));
	menu.css({ left: left + 'px', top: top + 'px' });
	thejawnCompanionMenu = menu;
	/* Put the keyboard on the current row, so the menu is usable without a
	   pointer once it is open. */
	var checked = menu.find('.thejawn_companion_menu_row[aria-checked="true"]').first();
	if (!checked.length) { checked = menu.find('.thejawn_companion_menu_row').first(); }
	if (checked.length && checked[0].focus) { try { checked[0].focus(); } catch (e) {} }
}

function thejawnCompanionMenuShow(x, y) {
	thejawnCompanionMenuClose();
	var el = thejawnCompanionEl();
	if (!el.length || !el[0]) { return; }
	if (!isFinite(x) || !isFinite(y)) {
		var box = el[0].getBoundingClientRect();
		x = box.right;
		y = box.bottom;
	}
	if (typeof $ !== 'undefined' && $.get) {
		$.get('/manager/sound/wake/menu', function (spec) {
			thejawnCompanionMenuRender(spec, x, y);
		}, 'json').fail(function () {
			thejawnCompanionMenuRender(thejawnCompanionMenuFallbackSpec, x, y);
		});
	}
	else {
		thejawnCompanionMenuRender(thejawnCompanionMenuFallbackSpec, x, y);
	}
}

$(function () {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	if (el.attr('data-on') === 'on') { thejawnCompanionSet(true); }
});

/* One tap is his bubble; a second tap inside the beat arms the wake
   listener. We time the taps ourselves rather than relying on the browser's
   dblclick: on a phone a slow double tap can fire dblclick after the
   single-tap timer has already opened the bubble. */
var thejawnCompanionClickTimer = null;
var thejawnCompanionClickAt = 0;
var thejawnCompanionDoubleMs = 320;

/* A tap still waiting out its double-tap beat is cancelled outright when
   the menu opens: it was a tap, but the person's next act was the menu. */
function thejawnCompanionTapCancel() {
	clearTimeout(thejawnCompanionClickTimer);
	thejawnCompanionClickTimer = null;
	thejawnCompanionClickAt = 0;
}

$(document).on('click', '#thejawn_companion', function (e) {
	/* Only the primary button taps him: the right press that opened his
	   menu must not also count as the tap that opens his bubble. */
	if (e.button !== undefined && e.button !== 0) { return; }
	/* A click on the context menu (or a submenu) is a menu choice, never
	   a tap on him, wherever the menu happens to hang. */
	if ($(e.target).closest('.thejawn_companion_menu').length) {
		thejawnCompanionMenuPressSeen = false;
		return;
	}
	/* This press began while his menu stood open: it put the menu away,
	   and that is all it was. */
	if (thejawnCompanionMenuPressSeen) {
		thejawnCompanionMenuPressSeen = false;
		return;
	}
	/* The press that opened the menu can still deliver a delayed click
	   (a long-press release, a right-click in some engines): it belongs
	   to the menu, not to him. */
	if (thejawnCompanionMenuOpenedAt && Date.now() - thejawnCompanionMenuOpenedAt < 1000) { return; }
	/* A bubble button already handled its own press. */
	if ($(e.target).closest('.thejawn_bubble, .thejawn_suggestions').length) { return; }
	/* A hiding or peeking corner is not a button. */
	if (thejawnCompanionHideState) { return; }
	/* A drag never opens the bubble, even when a phone synthesises a click at
	   the end of it. The distance guard is the second half of the same rule. */
	if (Date.now() < thejawnCompanionSuppressClickUntil) { return; }
	if (thejawnCompanionMovedPx > thejawnCompanionDragPixels) { return; }
	var now = Date.now();
	if (thejawnCompanionClickTimer && now - thejawnCompanionClickAt <= thejawnCompanionDoubleMs) {
		clearTimeout(thejawnCompanionClickTimer);
		thejawnCompanionClickTimer = null;
		thejawnCompanionClickAt = 0;
		thejawnBubbleHide(true);
		thejawnCompanionListen();
		return;
	}
	clearTimeout(thejawnCompanionClickTimer);
	thejawnCompanionClickAt = now;
	thejawnCompanionClickTimer = setTimeout(function () {
		thejawnCompanionClickTimer = null;
		thejawnCompanionClickAt = 0;
		thejawnBubbleToggle();
	}, thejawnCompanionDoubleMs);
});

$(document).on('keydown', '#thejawn_companion', function (e) {
	/* Enter/Space on a bubble button is that button's press, not his. */
	if ($(e.target).closest('.thejawn_bubble, .thejawn_suggestions').length) { return; }
	if (thejawnCompanionHideState) { return; }
	/* The keyboard's context-menu key (or Shift+F10) opens the status menu at
	   his foot, so the status is reachable without a right-click. */
	if (e.key === 'ContextMenu' || (e.shiftKey && e.key === 'F10')) {
		e.preventDefault();
		var box = this.getBoundingClientRect ? this.getBoundingClientRect() : null;
		thejawnCompanionMenuShow(box ? box.right : 0, box ? box.bottom : 0);
		return;
	}
	if (e.key === 'Enter' || e.key === ' ' || e.which === 13 || e.which === 32) {
		e.preventDefault();
		thejawnBubbleToggle();
	}
});

/* A right-click on a desk, or the long-press the shell's helper turns into the
   same event on a phone, opens the status menu. */
$(document).on('contextmenu', '#thejawn_companion', function (e) {
	if ($(e.target).closest('.thejawn_bubble, .thejawn_suggestions').length) { return; }
	if (thejawnCompanionHideState) { return; }
	e.preventDefault();
	e.stopPropagation();
	thejawnCompanionTapCancel();
	thejawnCompanionMenuShow(e.clientX, e.clientY);
});
if (typeof jawnosContextMenuOn == 'function') { jawnosContextMenuOn('#thejawn_companion'); }

/* Any press elsewhere, or Escape, puts the menu away. */
$(document).on('pointerdown.jawnosCompanionMenu click.jawnosCompanionMenu', function (e) {
	/* A press on him while the menu stands open dismisses the menu; mark
	   it so the click that ends the press is not read as a tap on him. */
	if (e.type === 'pointerdown' && thejawnCompanionMenu
			&& $(e.target).closest('#thejawn_companion').length) {
		thejawnCompanionMenuPressSeen = true;
	}
	if (!$(e.target).closest('.thejawn_companion_menu').length) { thejawnCompanionMenuClose(); }
});
$(document).on('keydown.jawnosCompanionMenu', function (e) {
	if (e.key === 'Escape' || e.which === 27) { thejawnCompanionMenuClose(); }
});

/* A hover only holds his attention: it suspends the idle repertoire while the
   person is with him, and leaves the mood alone. Tickling (rapid pointer
   movement over him) is what fills the chase meter and walks him up the mood
   ladder; a still hover never winds him up. */
$(document).on('mouseenter', '#thejawn_companion', function () {
	/* A peek is a test: the pointer finding him again sends him straight back
	   into hiding, and the next peek picks another corner. */
	if (thejawnCompanionHideState === 'peek') {
		thejawnCompanionHideNow();
		return;
	}
	thejawnCompanionHovering = thejawnCompanionCanHover();
	thejawnCompanionRefreshAttentive();
});
$(document).on('mouseleave', '#thejawn_companion', function () {
	thejawnCompanionHovering = false;
	thejawnCompanionRefreshAttentive();
});

/* A focused bubble input is the person using him on a phone: keep the bubble
   and the face above the soft keyboard as it opens and if the pane moves. */
$(document).on('focusin', '#thejawn_companion .thejawn_bubble_input', function () {
	thejawnCompanionRefreshAttentive();
	thejawnBubbleSettle();
});

/* Any other text field taking focus is in use and moves him clear before the
   keyboard finishes opening (a phone) or the person starts typing (a desktop).
   The field becomes a hard obstacle at once: the cache is cleared both now and
   after the focus settles, because focusout fires before activeElement moves.
   The bubble's own input is excluded from the obstacle read, so its own settle
   above the keyboard is not undone. */
$(document).on('focusin focusout', function (e) {
	thejawnCompanionNoteActivity();
	thejawnCompanionObstaclesCache = { at: 0, controls: [], soft: [] };
	thejawnCompanionAvoid();
	setTimeout(function () {
		thejawnCompanionObstaclesCache = { at: 0, controls: [], soft: [] };
		thejawnCompanionAvoid();
	}, 0);
	thejawnCompanionScheduleDodge();
});

/* One reflow for every viewport change: the browser window, the keyboard and a
   pinch-zoom all shrink or move the visual viewport. */
function thejawnCompanionReflow() {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	/* The hide/peek trip owns his position until it is over; re-clamping a
	   hidden spot would drag him back onto the glass. */
	if (thejawnCompanionHideState) { return; }
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (isFinite(left) && isFinite(top)) { thejawnCompanionPlace(el, { left: left, top: top }); }
	thejawnBubblePlace(el);
	thejawnCompanionKeepVisible(el);
	thejawnCompanionAvoid();
	thejawnCompanionScheduleDodge();
}

/* The eyes follow the pointer anywhere on the desktop. Any pointer, key, wheel
   or touch input also re-anchors the idle clock, so the repertoire waits for 30
   quiet seconds. One arming with the module. */
$(document).on('pointermove', function (e) {
	thejawnCompanionNoteActivity();
	thejawnCompanionTrackPointer(e);
	thejawnCompanionChaseSample(e);
});
$(document).on('keydown pointerdown wheel touchstart input', function () {
	thejawnCompanionNoteActivity();
});
/* Idle acts belong to a window the person could actually be watching. A blur
   pauses them at once; a focus re-anchors the clock, so there is another 30
   quiet seconds before the first act. */
$(window).on('blur', function () { thejawnCompanionSetWindowActive(false); });
$(window).on('focus', function () { thejawnCompanionSetWindowActive(true); });
$(document).on('visibilitychange', function () {
	thejawnCompanionSetWindowActive(
		typeof document.visibilityState === 'string' ? document.visibilityState !== 'hidden' : true);
});
$(window).on('resize', thejawnCompanionReflow);
$(window).on('orientationchange', thejawnCompanionReflow);
if (typeof window !== 'undefined' && window.visualViewport && window.visualViewport.addEventListener) {
	window.visualViewport.addEventListener('resize', thejawnCompanionReflow);
	window.visualViewport.addEventListener('scroll', thejawnCompanionReflow);
}

/* The shell says the search capsule opened, once the keyboard has settled. The
   lifted row is then a hard control, so his bubble picks a side clear of its
   Cancel and search buttons instead of hanging over them. The shell never
   names the companion; it only announces the open. */
$(document).on('jawnos:search-capsule-open.jawnosCompanion', function () {
	if (typeof thejawnCompanionObstacles == 'function') { thejawnCompanionObstacles(true); }
	if (typeof thejawnCompanionAvoid == 'function') { thejawnCompanionAvoid(); }
	if (typeof thejawnBubblePlace == 'function') { thejawnBubblePlace($('#thejawn_companion')); }
});

/* A free Guide associate shares the windows' z order on a phone's re-cascade.
   The shell lays in the layers its features provide; this returns the visible
   associate panels and the z each wears, so the shell never reads them itself. */
function thejawnCompanionStackLayers() {
	var layers = [];
	$('.assistant_view').filter(':visible').each(function () {
		layers.push({ el: this, z: parseInt($(this).css('z-index'), 10) || 0 });
	});
	return layers;
}
if (typeof jawnosWindowStackAddLayer == 'function' && !window.thejawnCompanionStackLayerProvider) {
	window.thejawnCompanionStackLayerProvider = thejawnCompanionStackLayers;
	jawnosWindowStackAddLayer(window.thejawnCompanionStackLayerProvider);
}

/* ---- the voice listener on the desk ---------------------------------------
   The desktop wake listener publishes its state over the manager socket
   (`type: voice`, from POST /manager/sound/wake/notice). While it is on, Jawn
   is shown even if the companion setting is off and his face wears the
   listening ring and dot. Listening itself opens no speech bubble: the bubble
   is for what he heard, answers and notices, and its × only puts the bubble
   away, leaving the listener running. */
var thejawnVoiceActive = false;
var thejawnVoiceWasOn = false;
var thejawnVoiceReplyAt = 0;
var thejawnVoiceCloseTimer = null;
var thejawnVoiceFailedTimer = null;

/* The voice listener's own speech estimate (the same words/2.5 + 0.8 ceiling
   the server gives the associate's TTS route), so the companion's mouth flaps
   while the listener reads the reply aloud. */
function thejawnVoiceSpeakSeconds(text) {
	var words = String(text || '').replace(/^\s+|\s+$/g, '').split(/\s+/);
	var n = 0;
	for (var i = 0; i < words.length; i++) { if (words[i]) { n++; } }
	return n ? (0.8 + n / 2.5) : 0;
}

function thejawnVoiceShow() {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	/* The native XFCE widget owns the floating Jawn on this machine. */
	if (el.attr('data-voice-native') === '1') { return; }
	/* Adaptive has handed the face to the native companion while this window
	   is away; the listening state will re-show him when it comes back. */
	if (String(el.attr('data-voice-surface') || '') === 'adaptive'
			&& !thejawnVoiceAdaptivePageFront()) { return; }
	if (!thejawnVoiceActive) {
		thejawnVoiceActive = true;
		thejawnVoiceWasOn = el.attr('data-on') === 'on';
	}
	if (el.css('display') === 'none' || el.attr('data-voice-armed') !== '1') {
		thejawnCompanionSet(true);
		el.attr('data-voice-armed', '1');
	}
	/* The initiative poll speaks for the character too; while the voice has
	   the floor, it must not replace the bubble the person already opened. */
	thejawnBubbleStop(true);
	el.addClass('thejawn_companion_listening');
	thejawnCompanionRefreshAttentive();
}

function thejawnVoiceClearFailed(el) {
	if (thejawnVoiceFailedTimer) {
		clearTimeout(thejawnVoiceFailedTimer);
		thejawnVoiceFailedTimer = null;
	}
	if (el) { el.removeClass('thejawn_companion_failed'); }
}

function thejawnVoiceState(data) {
	data = data || {};
	var state = String(data.state || '');
	var text = String(data.text || '');
	if (state === 'off' || state === 'idle' || state === 'test') {
		if (state !== 'test') { thejawnVoiceCleanup(); }
		return;
	}
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	if (el.attr('data-voice-native') === '1') { return; }
	if (String(el.attr('data-voice-surface') || '') === 'adaptive'
			&& !thejawnVoiceAdaptivePageFront()) { return; }
	thejawnVoiceShow();
	if (state !== 'listening' && state !== 'error') { thejawnVoiceClearFailed(el); }
	var bubble = el.find('.thejawn_bubble');
	if (state === 'reply') {
		thejawnVoiceReplyAt = Date.now();
		el.removeClass('thejawn_companion_hearing thejawn_companion_understood');
		bubble.attr('data-voice', 'reply');
		thejawnBubbleShowLocal(text || '', false);
		if (text && typeof thejawnFaceAnnounceSpeaking === 'function') {
			thejawnFaceAnnounceSpeaking(true, thejawnVoiceSpeakSeconds(text), text);
		}
		return;
	}
	if (state === 'error') {
		el.removeClass('thejawn_companion_hearing thejawn_companion_understood');
		el.addClass('thejawn_companion_failed');
		if (thejawnVoiceFailedTimer) { clearTimeout(thejawnVoiceFailedTimer); }
		thejawnVoiceFailedTimer = setTimeout(function () {
			thejawnVoiceFailedTimer = null;
			el.removeClass('thejawn_companion_failed');
		}, 4000);
		bubble.attr('data-voice', 'error');
		thejawnBubbleShowLocal(text || 'I could not listen.', false);
		return;
	}
	if (state === 'wake') {
		el.removeClass('thejawn_companion_understood');
		el.addClass('thejawn_companion_hearing');
		return;
	}
	if (state === 'partial') {
		el.removeClass('thejawn_companion_understood');
		el.addClass('thejawn_companion_hearing');
		if (thejawnVoiceReplyAt && Date.now() - thejawnVoiceReplyAt < 8000
				&& bubble.attr('data-voice') === 'reply') {
			return;
		}
		bubble.attr('data-voice', state);
		if (text) { thejawnBubbleShowLocal(text, false); }
		return;
	}
	if (state === 'heard') {
		el.removeClass('thejawn_companion_hearing');
		el.addClass('thejawn_companion_understood');
		bubble.attr('data-voice', state);
		thejawnBubbleShowLocal(text || 'I heard you.', false);
		thejawnBubblePlace(el);
		clearTimeout(thejawnVoiceCloseTimer);
		thejawnVoiceCloseTimer = setTimeout(function () {
			el.removeClass('thejawn_companion_understood');
		}, 8000);
		return;
	}
	/* listening: the ring and dot carry it; no status bubble opens. A fresh
	   answer stays readable for a few seconds before its own idle clock
	   settles it back to the face. */
	el.removeClass('thejawn_companion_hearing thejawn_companion_understood');
	if (thejawnVoiceReplyAt && Date.now() - thejawnVoiceReplyAt < 8000
			&& bubble.attr('data-voice') === 'reply') {
		return;
	}
	if (state === 'listening') { return; }
	if (text) {
		bubble.attr('data-voice', state || 'partial');
		thejawnBubbleShowLocal(text, false);
	}
}

/* The shell speaks a generic `jawnos:voice` event; this feature owns what to
   do with it. That keeps the websocket dispatcher from naming the companion. */
if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('jawnos:voice', function (e) {
		thejawnVoiceState(e && e.detail ? e.detail : {});
	});
	/* The native overlay asks for the Guide chat through the manager; the
	   page owns the panel, so this is the one place it opens. A frame that
	   names a device opens only on that device: a fling on one machine must
	   not raise the Guide on another machine's page. */
	document.addEventListener('jawnos:chat', function (e) {
		var target = (e && e.detail) ? String(e.detail.target || '') : '';
		if (target) {
			var mine = (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '';
			if (!mine || mine !== target) { return; }
		}
		var action = (e && e.detail) ? String(e.detail.action || 'open') : 'open';
		if (action === 'toggle') { thejawnCompanionToggle(); return; }
		thejawnCompanionOpen();
	});
}

function thejawnVoiceCleanup() {
	thejawnVoiceActive = false;
	thejawnVoiceReplyAt = 0;
	if (typeof thejawnFaceAnnounceSpeaking === 'function') { thejawnFaceAnnounceSpeaking(false, 0, ''); }
	clearTimeout(thejawnVoiceCloseTimer);
	clearTimeout(thejawnVoiceFailedTimer);
	thejawnVoiceFailedTimer = null;
	var el = thejawnCompanionEl();
	el.attr('data-voice-on', '0');
	el.removeClass('thejawn_companion_listening thejawn_companion_hearing thejawn_companion_understood thejawn_companion_failed');
	el.removeAttr('data-voice-armed');
	el.find('.thejawn_bubble').removeAttr('data-voice');
	thejawnBubbleHide(true);
	if (thejawnVoiceWasOn) {
		thejawnBubbleStart();
	}
	else {
		thejawnCompanionSet(false);
	}
	thejawnVoiceWasOn = false;
}

function thejawnVoiceStop() {
	thejawnVoiceActive = false;
	if (typeof thejawnFaceAnnounceSpeaking === 'function') { thejawnFaceAnnounceSpeaking(false, 0, ''); }
	clearTimeout(thejawnVoiceFailedTimer);
	thejawnVoiceFailedTimer = null;
	var el = thejawnCompanionEl();
	el.removeClass('thejawn_companion_listening thejawn_companion_hearing thejawn_companion_understood thejawn_companion_failed');
	el.removeAttr('data-voice-armed');
	el.find('.thejawn_bubble').removeAttr('data-voice');
	thejawnBubbleHide(true);
	$.ajax({
		url: '/manager/sound/wake',
		type: 'POST',
		data: { action: 'disable' },
		dataType: 'json',
		error: function () {
			thejawnBubbleShowLocal('I could not stop listening.', false);
		}
	});
	setTimeout(function () {
		if (!thejawnVoiceActive) { thejawnVoiceCleanup(); }
	}, 5000);
}

/* A fresh page while the listener is already armed still shows him: the
   socket's voice frames are events, and this page was not there for the last
   one. One read on load is enough; the frames carry every change after it. */
var thejawnVoiceNativeTimer = null;
var thejawnVoiceLayoutTimer = null;

/* The page owns the in-app windows the native widget floats over. Once a
   second or two, tell the manager where the music player (and any other open
   window) is, plus the companion's ranked spots, so the widget can step to its
   number 2 instead of covering the player. */
function thejawnVoiceLayoutWindows() {
	var out = [];
	if (typeof document === 'undefined' || !document.querySelectorAll) { return out; }
	var nodes = document.querySelectorAll('.wind');
	for (var i = 0; i < nodes.length; i++) {
		var n = nodes[i];
		if (!n || !n.getBoundingClientRect) { continue; }
		var style = window.getComputedStyle ? window.getComputedStyle(n) : null;
		if (style && (style.display === 'none' || style.visibility === 'hidden'
				|| Number(style.opacity) === 0)) { continue; }
		var r = n.getBoundingClientRect();
		if (!r || r.width < 2 || r.height < 2) { continue; }
		if (r.right < 0 || r.bottom < 0 || r.left > window.innerWidth || r.top > window.innerHeight) { continue; }
		out.push({
			left: r.left, top: r.top, right: r.right, bottom: r.bottom,
			app: String(n.getAttribute('app') || '')
		});
	}
	/* The soft keyboard is a window too: the in-app dock and a native
	   keyboard that shrank the visual viewport both take the bottom of the
	   glass. Sending it in this same report is what lets the native overlay
	   and the desktop widget step clear on the frame the keys appear, instead
	   of waiting for a poll that never knew about them. */
	var innerW = (typeof window !== 'undefined' && window.innerWidth) ? window.innerWidth : 0;
	var innerH = (typeof window !== 'undefined' && window.innerHeight) ? window.innerHeight : 0;
	var keyboardTop = null;
	try { keyboardTop = thejawnCompanionDockTop(); } catch (e) { keyboardTop = null; }
	if (keyboardTop === null) {
		var view = thejawnCompanionVisualViewport();
		var bandBottom = thejawnCompanionNum(view.top, 0) + thejawnCompanionNum(view.h, 0);
		if (innerH > 0 && bandBottom > 0 && innerH - bandBottom > 120) {
			keyboardTop = bandBottom;
		}
	}
	if (keyboardTop !== null && isFinite(keyboardTop) && keyboardTop > 0
			&& innerW > 0 && innerH > keyboardTop) {
		out.push({
			left: 0, top: Math.round(keyboardTop),
			right: innerW, bottom: innerH, app: 'keyboard'
		});
	}
	return out;
}

function thejawnVoiceLayoutBoxes(list) {
	var out = [];
	if (!Array.isArray(list)) { return out; }
	for (var i = 0; i < list.length && out.length < 160; i++) {
		var box = list[i] || {};
		var left = Number(box.left), top = Number(box.top);
		var right = Number(box.right), bottom = Number(box.bottom);
		if (!isFinite(left) || !isFinite(top) || !isFinite(right) || !isFinite(bottom)) { continue; }
		if (right - left < 4 || bottom - top < 4) { continue; }
		out.push({ left: left, top: top, right: right, bottom: bottom });
	}
	return out;
}

function thejawnVoiceLayoutPayload() {
	var el = thejawnCompanionEl();
	var raw = (typeof jawnosPanelSpotGet == 'function')
		? jawnosPanelSpotGet('thejawn_companion') : null;
	var spots = null;
	if (raw) {
		try {
			var full = JSON.parse(raw);
			if (full && typeof full === 'object') {
				var areas = [];
				var list = full.areas || [];
				for (var i = 0; i < list.length; i++) {
					var a = list[i] || {};
					areas.push({ left: a.left, top: a.top, count: a.count, last: a.last });
				}
				spots = {
					left: full.left, top: full.top,
					manual: (full.manual && typeof full.manual === 'object')
						? { left: full.manual.left, top: full.manual.top } : null,
					areas: areas,
					/* When the page last saved this spot. The widget orders it against
					   its own last move, so the newest position wins across adaptive. */
					at: Number(full.at) || 0
				};
			}
		} catch (e) { spots = null; }
	}
	var pageObstacles = (typeof thejawnCompanionObstacles == 'function')
		? thejawnCompanionObstacles(false) : { controls: [], soft: [] };
	return {
		at: Date.now(),
		screen: (function () {
		var origin = thejawnCompanionViewportOrigin();
		return {
			x: window.screenX || 0,
			y: window.screenY || 0,
			chrome_x: Math.max(0, (window.outerWidth || 0) - (window.innerWidth || 0)),
			chrome_y: Math.max(0, (window.outerHeight || 0) - (window.innerHeight || 0)),
			/* The exact viewport origin measured from a live pointer event,
			   or the best browser fallback. The widget converts through this
			   same origin, so embedded shells do not add their own offset. */
			viewport_x: origin.x,
			viewport_y: origin.y,
			w: window.innerWidth || 0,
			h: window.innerHeight || 0
		};
	})(),
		windows: thejawnVoiceLayoutWindows(),
		/* The page's hard controls and soft text/pictures are obstacles too:
		   the native overlay avoids them in the desktop surface just as the
		   in-page companion does. */
		controls: thejawnVoiceLayoutBoxes(pageObstacles.controls),
		soft: thejawnVoiceLayoutBoxes(pageObstacles.soft),
		spots: spots,
		character: (function () {
			var svg = el.length ? el.find('svg')[0] : null;
			var mounted = svg ? String(svg.getAttribute('data-character') || '') : '';
			var chosen = el.length
				? String(el.attr('data-face-choice') || el.attr('data-character-choice') || '')
				: '';
			/* The page knows which character an app host put in front: it is
			   recorded when that host's face is adopted. While an app host is up
			   that name is the effective one - the rig may still be mid-swap and
			   the house row may say shuffle. Otherwise the mounted rig names
			   itself, and the mounted or house choice is the fallback. */
			var seen = (typeof thejawnCompanionCharacterSeen !== 'undefined')
				? String(thejawnCompanionCharacterSeen || '') : '';
			if (typeof thejawnCompanionAppHostActive !== 'undefined'
					&& thejawnCompanionAppHostActive && seen) { return seen; }
			return mounted || seen || chosen;
		})(),
		status: el.length ? String(el.attr('data-status') || 'active') : 'active',
		size: el.length ? thejawnCompanionSizeName(el.attr('data-size')) : 'medium',
		character_transition: el.length
			? String(el.attr('data-character-transition') || 'shuffle') : 'shuffle',
		relocate_transition: el.length
			? String(el.attr('data-relocate-transition') || '') === '1' : false,
		fullscreen: !!(document.fullscreenElement || document.webkitFullscreenElement),
		front: (typeof topWindow == 'function') ? String(topWindow() || '') : '',
		/* Whether this page window is actually on the glass. Adaptive uses it
		   to hand the face to the native companion on blur and take it back on
		   focus; the desktop widget hides while it is true. */
		focused: (typeof document.hasFocus === 'function') ? !!document.hasFocus() : true,
		visible: (typeof document.visibilityState !== 'undefined')
			? document.visibilityState !== 'hidden' : true
	};
}

var THEJAWN_VOICE_LAYOUT_BEAT_MS = 30000;
var thejawnVoiceLayoutLast = "";
var thejawnVoiceLayoutLastPayload = null;
var thejawnVoiceLayoutPostedAt = 0;

/* Which payload fields changed since the last report, for the move log. */
function thejawnVoiceLayoutChangedFields(prev, next) {
	if (!prev) { return ['initial']; }
	var keys = {}, k;
	for (k in prev) { if (Object.prototype.hasOwnProperty.call(prev, k)) { keys[k] = true; } }
	for (k in next) { if (Object.prototype.hasOwnProperty.call(next, k)) { keys[k] = true; } }
	var names = Object.keys(keys).sort();
	var out = [];
	for (var i = 0; i < names.length; i++) {
		if (JSON.stringify(prev[names[i]]) !== JSON.stringify(next[names[i]])) {
			out.push(names[i]);
		}
	}
	return out;
}

/* The native window (desktop widget or phone overlay) needs the page's desk
   report. Adaptive keeps the page face, but the widget still needs the same
   report so it can hide while the page is in front and place itself when it
   takes over. */
function thejawnVoiceLayoutOwner(el) {
	if (!el || !el.length) { return false; }
	return el.attr('data-voice-native') === '1'
		|| el.attr('data-voice-overlay') === '1'
		|| String(el.attr('data-voice-surface') || '') === 'adaptive';
}

function thejawnVoiceLayoutReport() {
	clearTimeout(thejawnVoiceLayoutTimer);
	thejawnVoiceLayoutTimer = null;
	var el = thejawnCompanionEl();
	if (!thejawnVoiceLayoutOwner(el)) { return; }
	var payload = thejawnVoiceLayoutPayload();
	thejawnVoiceLayoutFrontSeen = String(payload.front || '');
	// `at` is the report's own clock, not a fact about the desk. In the key it
	// made every pass read as a change, so a still desk POSTed on every 3-6 s
	// pass instead of the five-second heartbeat (measured on `table`,
	// 2026-12-16). The key compares only what the widget actually draws.
	var compare = {};
	for (var field in payload) {
		if (Object.prototype.hasOwnProperty.call(payload, field) && field !== 'at') {
			compare[field] = payload[field];
		}
	}
	var signature = JSON.stringify(compare);
	/* The consumers still want the whole report: `at` tells the widget and the
	   bridge how old the layout is. Only the change key drops it. */
	var key = JSON.stringify(payload);
	var now = Date.now();
	var changed = signature !== thejawnVoiceLayoutLast;
	if (changed) {
		var changedFields = thejawnVoiceLayoutChangedFields(thejawnVoiceLayoutLastPayload, compare);
		thejawnCompanionLog('layout changed [' + changedFields.join(',') + ']'
			+ ' front=' + String(payload.front || '-')
			+ ' focused=' + !!payload.focused
			+ ' visible=' + !!payload.visible
			+ ' windows=' + ((payload.windows || []).length)
			+ ' controls=' + ((payload.controls || []).length)
			+ ' soft=' + ((payload.soft || []).length)
			+ ' spots=' + ((payload.spots && payload.spots.areas)
				? payload.spots.areas.length : 0));
		thejawnVoiceLayoutLastPayload = compare;
	}
	/* The manager and the floating window share one process on Android. Hand
	   a changed report straight to the native bridge so the face moves on
	   this frame, not on the overlay's next poll. An unchanged desk does not
	   re-push: the heartbeat below reaches the bridge only through a real
	   change, and the POST stays for the desktop widget and any other
	   reader of the saved layout. */
	if (changed && window.JawnOverlay && typeof window.JawnOverlay.layout === 'function') {
		try { window.JawnOverlay.layout(key); } catch (e) { }
	}
	/* The windows only move sometimes; a still desk needs a heartbeat, not a
	   write every second. A change posts at once; the unchanged heartbeat is
	   slow (30s) so a still page neither scans its DOM nor rewrites the file
	   the widget watches. Status, size and character changes arrive through
	   the observer below. */
	if (changed || now - thejawnVoiceLayoutPostedAt >= THEJAWN_VOICE_LAYOUT_BEAT_MS) {
		thejawnVoiceLayoutLast = signature;
		thejawnVoiceLayoutPostedAt = now;
		$.post('/manager/sound/wake/layout', { layout: key }, null, 'json');
	}
	thejawnVoiceLayoutTimer = setTimeout(thejawnVoiceLayoutReport, THEJAWN_VOICE_LAYOUT_BEAT_MS);
}

/* The page closing or reloading is a focus loss the native overlay must not
   wait a whole heartbeat to learn: beacon the same layout with focused:false.
   The manager's beat file is the fallback for a crash or a killed WebView,
   where no page handler runs at all. */
function thejawnVoiceLayoutLeave() {
	var el = thejawnCompanionEl();
	if (!thejawnVoiceLayoutOwner(el)) { return; }
	var payload;
	try {
		payload = thejawnVoiceLayoutPayload();
		payload.focused = false;
		payload.visible = false;
	} catch (e) { return; }
	var body = 'layout=' + encodeURIComponent(JSON.stringify(payload));
	try {
		if (typeof navigator !== 'undefined' && typeof navigator.sendBeacon === 'function'
				&& typeof Blob !== 'undefined') {
			if (navigator.sendBeacon('/manager/sound/wake/layout',
					new Blob([body], { type: 'application/x-www-form-urlencoded' }))) {
				return;
			}
		}
	} catch (e) { /* fall through to a synchronous request */ }
	try {
		var xhr = new XMLHttpRequest();
		xhr.open('POST', '/manager/sound/wake/layout', false);
		xhr.setRequestHeader('Content-Type', 'application/x-www-form-urlencoded');
		xhr.send(body);
	} catch (e) { /* the beat-file fallback still covers it */ }
}
if (typeof window !== 'undefined' && window.addEventListener) {
	window.addEventListener('pagehide', thejawnVoiceLayoutLeave);
	/* A page restored from the back/forward cache is live again: report its
	   focused layout so the overlay hands the glass back. */
	window.addEventListener('pageshow', function (event) {
		if (event && event.persisted
				&& thejawnVoiceLayoutOwner(thejawnCompanionEl())) {
			thejawnVoiceLayoutReport();
		}
	});
}

/* The window-move broadcaster. Every listener that knows a window moved
   (the panel system's jawnos:windows-changed, a drag in flight, a resize,
   a fullscreen change, a DOM move of a panel) calls this, and the report
   goes out on the next frame - requestAnimationFrame coalesces a burst of
   moves into one report without the old 150ms settle delay. The native
   overlays act on that same frame: Android through its bridge, the desktop
   widget through the layout file it already watches. The 30s heartbeat in
   thejawnVoiceLayoutReport stays only as a stale-desk fallback. */
var thejawnVoiceLayoutFrame = null;
var thejawnVoiceLayoutListeners = [];

function thejawnVoiceLayoutSubscribe(fn) {
	if (typeof fn === 'function') { thejawnVoiceLayoutListeners.push(fn); }
}

function thejawnVoiceLayoutBroadcast() {
	var listeners = thejawnVoiceLayoutListeners.slice();
	for (var i = 0; i < listeners.length; i++) {
		try { listeners[i](); } catch (e) { }
	}
	thejawnVoiceLayoutPoke();
}

function thejawnVoiceLayoutPoke() {
	var el = thejawnCompanionEl();
	if (!thejawnVoiceLayoutOwner(el)) { return; }
	if (thejawnVoiceLayoutFrame !== null) { return; }
	var run = function () {
		thejawnVoiceLayoutFrame = null;
		thejawnVoiceLayoutReport();
	};
	if (typeof window !== 'undefined' && window.requestAnimationFrame) {
		thejawnVoiceLayoutFrame = window.requestAnimationFrame(run);
	}
	else {
		thejawnVoiceLayoutFrame = setTimeout(run, 0);
	}
}

/* A panel dragged with the pointer moves continuously, and panels moved by
   script (fit, stack, a class/style change) move without any pointer at
   all. Poke on both: pointermove only while a button is held, so an idle
   pointer costs nothing, and a MutationObserver over the desk for scripted
   moves. The frame coalescing above keeps either source to one report per
   frame, and an unchanged desk posts only the slow heartbeat.

   The clock, the sync dot and the second-by-second duration readouts rewrite
   their text or class while the desk is still; they are not window moves, so
   their records are dropped before the broadcast. Without that, the 1 Hz
   clock woke the full report every second (measured on the laptop,
   2026-12-19). The Music window's transport readouts (elapsed/total clocks,
   seek thumb and progress bar) change every second during playback too, so
   they are quiet as well; real `.wind` moves and companion status changes
   still broadcast. */
var thejawnVoiceLayoutQuietSelector = '#taskbar_clock, #yellow_dot, .dot_info, .sync_ring, .sync_mark, .since, .time, #video_time_display, #elapsed_progress, #total_progress, #cursor, #progress_bar, #video_position, .music_seek';
function thejawnVoiceLayoutQuiet(node) {
	try {
		var el = (node && node.nodeType === 1) ? node : (node && node.parentElement);
		if (!el || !el.closest) { return false; }
		return !!el.closest(thejawnVoiceLayoutQuietSelector);
	} catch (e) { return false; }
}
function thejawnVoiceLayoutRelevant(records) {
	var list = records || [];
	for (var i = 0; i < list.length; i++) {
		if (list[i] && !thejawnVoiceLayoutQuiet(list[i].target)) { return true; }
	}
	return false;
}
if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('pointerdown', thejawnCompanionNoteOrigin, true);
	document.addEventListener('pointermove', thejawnCompanionNoteOrigin, true);
	document.addEventListener('mousemove', thejawnCompanionNoteOrigin, true);
	document.addEventListener('pointermove', function (e) {
		if (e && e.buttons) { thejawnVoiceLayoutBroadcast(); }
	});
}
if (typeof MutationObserver !== 'undefined' && typeof document !== 'undefined'
		&& document.documentElement) {
	new MutationObserver(function (records) {
		if (thejawnVoiceLayoutRelevant(records)) { thejawnVoiceLayoutBroadcast(); }
	})
		.observe(document.documentElement, {
			childList: true, subtree: true,
			attributes: true,
			attributeFilter: ['style', 'class', 'hidden', 'data-status', 'data-size',
				'data-character-choice', 'data-face-choice', 'data-frame-inset',
				'data-character-transition', 'data-relocate-transition',
				'data-companion-on', 'data-voice-surface', 'data-voice-native', 'data-voice-overlay']
		});
}

/* The app in front can change without a drag: a dock click, a hash route, the
   Guide opening over the page. The report already names the front window, so
   watch the moments the page knows it moved and report the new front at once -
   the character follows the app, not the 30s heartbeat. */
var thejawnVoiceLayoutFrontSeen = '';
function thejawnVoiceLayoutFrontWatch() {
	var el = thejawnCompanionEl();
	if (!thejawnVoiceLayoutOwner(el)) { return; }
	var front = (typeof topWindow == 'function') ? String(topWindow() || '') : '';
	if (front === thejawnVoiceLayoutFrontSeen) { return; }
	thejawnVoiceLayoutFrontSeen = front;
	thejawnVoiceLayoutReport();
}

$(document).on('jawnos:windows-changed', thejawnVoiceLayoutFrontWatch);
$(document).on('pointerup', thejawnVoiceLayoutFrontWatch);
$(window).on('hashchange', thejawnVoiceLayoutFrontWatch);

/* Every one of these is a window-move listener feeding the one broadcaster:
   the report leaves on the next frame, not on the heartbeat. */
$(document).on('jawnos:windows-changed', thejawnVoiceLayoutBroadcast);
$(document).on('pointerup pointercancel', thejawnVoiceLayoutBroadcast);
$(window).on('resize', thejawnVoiceLayoutBroadcast);
/* A soft keyboard can shrink the visual viewport without a window resize
   (mobile browsers and some WebViews). Report that band immediately too. */
if (typeof window !== 'undefined' && window.visualViewport
		&& window.visualViewport.addEventListener) {
	window.visualViewport.addEventListener('resize', thejawnVoiceLayoutBroadcast);
	window.visualViewport.addEventListener('scroll', thejawnVoiceLayoutBroadcast);
}
if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('fullscreenchange', thejawnVoiceLayoutBroadcast);
	document.addEventListener('webkitfullscreenchange', thejawnVoiceLayoutBroadcast);
}
/* The Qt shell's own window move/resize (Super+Left/Right) is not a DOM event;
   it calls this from moveEvent/resizeEvent so the layout reports at once. */
window.jawnosShellGeometryChanged = thejawnVoiceLayoutBroadcast;
/* Other page code can subscribe to the same broadcast instead of keeping
   its own timer. */
window.jawnosWindowsMoved = thejawnVoiceLayoutSubscribe;

var thejawnVoiceWidgetStartTimer = null;
var thejawnVoiceWatchSeen = '';

/* The native widget can come back while this page is already open. Take the
   page companion off the glass again and resume the layout report, without a
   reload and without moving the caret. */
var thejawnVoiceAdaptiveBound = false;
var thejawnVoiceAdaptiveWidgetTry = 0;
/* Whether this machine actually has an OS companion to hand the face to.
   On a plain browser with no desktop widget the page keeps drawing instead
   of vanishing on blur. */
var thejawnVoiceAdaptiveNativeUp = false;

/* Adaptive: the page draws while this window is visible and focused; when it
   is hidden or loses focus the native companion takes the glass. The widget
   reads the same fact from the layout report and hides itself while true. */
function thejawnVoiceAdaptivePageFront() {
	if (typeof document.visibilityState !== 'undefined'
			&& document.visibilityState === 'hidden') { return false; }
	if (typeof document.hasFocus === 'function') { return !!document.hasFocus(); }
	return true;
}

/* Whether the native desktop/Android Jawn is on the glass right now: the
   desktop surface with its widget running (data-voice-native), the Android
   overlay (data-voice-overlay), or adaptive with its native companion up. */
function thejawnCompanionNativeActive() {
	var el = thejawnCompanionEl();
	if (!el.length) { return false; }
	if (el.attr('data-voice-native') === '1' || el.attr('data-voice-overlay') === '1') {
		return true;
	}
	return String(el.attr('data-voice-surface') || '') === 'adaptive'
		&& !!thejawnVoiceAdaptiveNativeUp;
}

/* The camera may keep running while the WebUI is hidden only when the page is
   still showing Jawn somewhere the person can see him: the desktop/adaptive
   native Jawn. A plain browser or WebUI-only surface still stops on hidden. */
function thejawnCompanionCameraAllowed() {
	return (typeof document === 'undefined' || !document.hidden
		|| thejawnCompanionNativeActive());
}

/* Surface or native-availability changes can happen while the page is hidden;
   tell eye tracking so it re-checks its camera hold and gaze loop. */
function thejawnCompanionGazeNotice() {
	try {
		if (typeof window.jawnosEyeTrackingApply === 'function') { window.jawnosEyeTrackingApply(); }
	} catch (e) {}
	try {
		if (typeof window.jawnosGazeSync === 'function') { window.jawnosGazeSync(); }
	} catch (e) {}
	try {
		if (typeof window.jawnosGestureWatchSync === 'function') { window.jawnosGestureWatchSync(); }
	} catch (e) {}
}
if (typeof window !== 'undefined') {
	window.jawnosCompanionNativeActive = thejawnCompanionNativeActive;
	window.jawnosCompanionCameraAllowed = thejawnCompanionCameraAllowed;
}

/* The native overlay is the adaptive surface's other half, and the page keeps
   its own spot in the browser. The manager holds the spot the overlay last
   reported; adopting it keeps one position for the one Jawn, whichever half
   is on the glass. The overlay reports screen pixels, the page stores viewport
   pixels, so convert with the same screen/chrome offset the layout uses. */
function thejawnVoiceAdoptWidgetSpot(spot) {
	if (!spot || spot.ok === 0
			|| String(spot.surface || 'adaptive') !== 'adaptive') { return false; }
	var left = Number(spot.left), top = Number(spot.top), at = Number(spot.at) || 0;
	if (!isFinite(left) || !isFinite(top) || !(at > 0)) { return false; }
	var el = thejawnCompanionEl();
	if (!el.length || typeof jawnosPanelSpotGet != 'function'
			|| typeof jawnosPanelSpotSet != 'function') { return false; }
	var data = {};
	try {
		var raw = jawnosPanelSpotGet('thejawn_companion');
		data = raw ? (JSON.parse(raw) || {}) : {};
	} catch (e) { data = {}; }
	/* A page drop made after the overlay's report is the newer position. */
	if (at <= (Number(data.at) || 0)) { return false; }
	var origin = thejawnCompanionViewportOrigin();
	var g = thejawnCompanionGlass(el);
	var gw = g.w, gh = g.h, over = g.over;
	if (el.css('display') === 'none') {
		/* A hidden element measures nothing; clamp with the size he will be
		   drawn at, not the 72px fallback, or the store can sit past the edge. */
		var px = thejawnCompanionSizePx(thejawnCompanionSizeNow(el),
			el.attr('data-compact') === '1');
		gw = px.w;
		gh = px.h;
		over = thejawnCompanionFrameOver(el.attr('data-frame-inset'), gw, gh);
	}
	var placed = thejawnCompanionClampPos(
		thejawnCompanionViewportSpot({ left: left, top: top }, origin),
		gw, gh, g.vw, g.vh, g.limit, g.bar, over);
	/* A widget avoidance step is not the person's pin: only a real manual drop
	   carries that flag, so the page's ranking can bring him home once clear. */
	var manual = !(spot.manual === 0 || spot.manual === false
		|| spot.manual === '0' || spot.manual === 'false');
	var payload = {
		left: placed.left, top: placed.top,
		vw: Math.round(g.vw), vh: Math.round(g.vh),
		areas: Array.isArray(data.areas) ? data.areas : [],
		manual: manual ? { left: placed.left, top: placed.top } : null,
		at: at
	};
	jawnosPanelSpotSet('thejawn_companion', JSON.stringify(payload));
	thejawnCompanionManualSpot = payload.manual;
	/* A hand-back restores from the store before showing him; if he is already
	   on the glass, move him now unless the person is holding him. */
	if (el.css('display') !== 'none' && !thejawnCompanionHeld(el)) {
		thejawnCompanionPlace(el, { left: payload.left, top: payload.top });
	}
	return true;
}

/* Ask the manager for the overlay's spot, then let the caller show the face.
   One small request on a focus; the timeout keeps a slow manager from leaving
   the desk without a Jawn. */
function thejawnVoiceSpotAdopt(done) {
	var finished = false;
	var timer = null;
	var finish = function () {
		if (finished) { return; }
		finished = true;
		if (timer) { clearTimeout(timer); timer = null; }
		if (typeof done === 'function') { done(); }
	};
	$.get('/manager/sound/wake', function (w) {
		thejawnCompanionAdoptSpec(w);
		/* A timed-out read must not pull a face that is already on the glass
		   later, once the person is back at the page. */
		if (!finished && w && w.widget_spot) { thejawnVoiceAdoptWidgetSpot(w.widget_spot); }
		finish();
	}, 'json').fail(finish);
	timer = setTimeout(finish, 800);
}

function thejawnVoiceAdaptiveApply() {
	var el = thejawnCompanionEl();
	if (!el.length || String(el.attr('data-voice-surface') || '') !== 'adaptive') { return; }
	if (el.attr('data-voice-native') === '1' || el.attr('data-voice-overlay') === '1') {
		thejawnVoiceLayoutReport();
		return;
	}
	var front = thejawnVoiceAdaptivePageFront();
	if (!front && thejawnVoiceAdaptiveNativeUp) {
		/* Leaving the window is not turning him off: keep data-on and the
		   setting, and let the native companion take over until focus returns. */
		thejawnCompanionLog('adaptive hide page face front=0 native=1');
		thejawnCompanionSet(false);
	}
	else if (front && el.attr('data-companion-on') === 'on'
			&& el.css('display') === 'none') {
		thejawnCompanionLog('adaptive show page face front=1 native='
			+ (thejawnVoiceAdaptiveNativeUp ? 1 : 0));
		if (thejawnVoiceAdaptiveNativeUp) {
			thejawnVoiceSpotAdopt(function () { thejawnCompanionSet(true); });
		}
		else { thejawnCompanionSet(true); }
	}
	thejawnVoiceLayoutReport();
}

function thejawnVoiceAdaptiveBind() {
	if (thejawnVoiceAdaptiveBound) { return; }
	thejawnVoiceAdaptiveBound = true;
	$(window).on('focus', thejawnVoiceAdaptiveApply);
	$(window).on('blur', thejawnVoiceAdaptiveApply);
	$(document).on('visibilitychange', thejawnVoiceAdaptiveApply);
}

/* The desktop widget is the adaptive surface's other half. If it is not up
   (the desktop app restarted, or adaptive was chosen elsewhere), ask the
   manager to start it; on Android the native overlay already exists. */
function thejawnVoiceAdaptiveEnsureWidget(widgetRunning) {
	if (typeof window !== 'undefined' && window.JawnOverlay) { return; }
	if (widgetRunning) { return; }
	var now = Date.now();
	if (now - thejawnVoiceAdaptiveWidgetTry < 30000) { return; }
	thejawnVoiceAdaptiveWidgetTry = now;
	$.post('/manager/sound/wake/surface', { surface: 'adaptive' }, null, 'json');
}

function thejawnVoiceAdaptiveStart(widgetRunning) {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	var bridge = (typeof window !== 'undefined' && window.JawnOverlay
		&& typeof window.JawnOverlay.surface === 'function');
	thejawnVoiceAdaptiveNativeUp = !!(bridge || widgetRunning);
	el.removeAttr('data-voice-native');
	thejawnVoiceAdaptiveBind();
	thejawnVoiceAdaptiveEnsureWidget(widgetRunning);
	thejawnVoiceAdaptiveApply();
	thejawnCompanionGazeNotice();
}

function thejawnVoiceAdoptNative() {
	clearTimeout(thejawnVoiceWidgetStartTimer);
	thejawnVoiceWidgetStartTimer = null;
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	if (String(el.attr('data-voice-surface') || '') === 'adaptive') {
		thejawnVoiceAdaptiveStart();
		return;
	}
	thejawnCompanionLog('adopt native surface=' + (el.attr('data-voice-surface') || '-')
		+ '; page face hidden');
	el.attr('data-voice-native', '1');
	el.attr('data-on', 'off');
	el.removeClass('thejawn_companion_listening thejawn_companion_hearing thejawn_companion_understood');
	el.removeAttr('data-voice-armed');
	el.find('.thejawn_bubble').removeAttr('data-voice');
	thejawnBubbleHide(true);
	if (typeof thejawnCompanionSet === 'function') { thejawnCompanionSet(false); }
	thejawnVoiceLayoutReport();
	thejawnVoiceNativeWatch();
	thejawnCompanionGazeNotice();
}

/* The Android app's floating Jawn is the same face in its own window. While
   it is up, the page keeps reporting its windows and usual spots but stops
   drawing the face here: one Jawn on the glass, and the page's whole renderer
   gets to stay still. The app injects this after the manager has loaded. */
function jawnosCompanionOverlay(on) {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	clearTimeout(thejawnVoiceWidgetStartTimer);
	thejawnVoiceWidgetStartTimer = null;
	if (on) {
		thejawnCompanionLog('native overlay on; page face hidden');
		el.attr('data-voice-overlay', '1');
		thejawnCompanionSet(false);
		thejawnVoiceLayoutReport();
		thejawnCompanionGazeNotice();
		return;
	}
	el.removeAttr('data-voice-overlay');
	clearTimeout(thejawnVoiceLayoutTimer);
	thejawnVoiceLayoutTimer = null;
	var wasOn = el.attr('data-companion-on') === 'on';
	thejawnCompanionLog('native overlay off; page companion ' + (wasOn ? 'on' : 'off'));
	el.attr('data-on', wasOn ? 'on' : 'off');
	if (wasOn) {
		if (String(el.attr('data-voice-surface') || '') === 'adaptive') {
			thejawnVoiceAdaptiveApply();
		}
		else { thejawnCompanionSet(true); }
	}
	thejawnCompanionGazeNotice();
}
if (typeof window !== 'undefined') { window.jawnosCompanionOverlay = jawnosCompanionOverlay; }

/* Self-heal a stuck native overlay: the app drives jawnosCompanionOverlay
   on focus changes, and one injection can be missed (it lands while the
   page is still loading, or the app stops calling it once the surface is
   webui), leaving data-voice-overlay=1 and the page face hidden for good:
   the start watch stands down while the overlay is up, and adaptive apply
   returns early on it. On a focus return, ask the manager: only a webui
   surface heals here, so a real desktop/adaptive overlay is untouched. */
var thejawnVoiceResyncBusy = false;
function thejawnVoiceSurfaceResync() {
	var el = thejawnCompanionEl();
	if (!el.length || el.attr('data-voice-overlay') !== '1' || thejawnVoiceResyncBusy) { return; }
	thejawnVoiceResyncBusy = true;
	$.get('/manager/sound/wake', function (w) {
		thejawnVoiceResyncBusy = false;
		var now = thejawnCompanionEl();
		if (!now.length || now.attr('data-voice-overlay') !== '1') { return; }
		if (!w || String(w.surface || '') !== 'webui') { return; }
		thejawnCompanionLog('surface resync webui; clearing stuck native overlay');
		now.attr('data-voice-surface', 'webui');
		jawnosCompanionOverlay(false);
		var after = thejawnCompanionEl();
		if (after.length && after.attr('data-companion-on') === 'on') {
			thejawnCompanionSet(true);
		}
	}, 'json').fail(function () { thejawnVoiceResyncBusy = false; });
}
if (typeof window !== 'undefined' && window.addEventListener) {
	window.addEventListener('focus', thejawnVoiceSurfaceResync);
	window.addEventListener('pageshow', function (event) {
		if (event && event.persisted) { thejawnVoiceSurfaceResync(); }
	});
}
if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('visibilitychange', function () {
		if (document.visibilityState === 'visible') { thejawnVoiceSurfaceResync(); }
	});
}

function thejawnVoiceWidgetStartWatch() {
	var el = thejawnCompanionEl();
	if (!el.length || el.attr('data-voice-native') === '1'
			|| el.attr('data-voice-overlay') === '1'
			|| el.attr('data-voice-surface') === 'webui') {
		thejawnVoiceWidgetStartTimer = null;
		return;
	}
	clearTimeout(thejawnVoiceWidgetStartTimer);
	// A hand-over is a rare event; the page must not spend a request every two
	// seconds learning that nothing changed. The same goes for the native
	// window's own watch below.
	thejawnVoiceWidgetStartTimer = setTimeout(function () {
		$.get('/manager/sound/wake', function (w) {
			thejawnCompanionAdoptSpec(w);
			var watch = w ? [String(w.surface || ''), w.widget_running ? 1 : 0,
				w.listening ? 1 : 0].join('|') : '';
			if (watch && watch !== thejawnVoiceWatchSeen) {
				thejawnVoiceWatchSeen = watch;
				thejawnCompanionLog('watch surface=' + String((w && w.surface) || '-')
					+ ' widget_running=' + (w && w.widget_running ? 1 : 0)
					+ ' listening=' + (w && w.listening ? 1 : 0)
					+ ' page_native=' + (thejawnCompanionEl().attr('data-voice-native') || '0')
					+ ' page_overlay=' + (thejawnCompanionEl().attr('data-voice-overlay') || '0'));
			}
			/* The overlay may have moved while the page was behind it; the
			   same reading carries the spot it last reported. */
			if (w && String(w.surface) === 'adaptive' && w.widget_spot) {
				thejawnVoiceAdoptWidgetSpot(w.widget_spot);
			}
			var now = thejawnCompanionEl();
			if (!now.length || now.attr('data-voice-native') === '1') {
				thejawnVoiceWidgetStartTimer = null;
				return;
			}
			if (w && w.surface) {
				now.attr('data-voice-surface', String(w.surface));
			}
			if (w && String(w.surface) === 'webui') {
				/* Adaptive may have hidden the page face on blur; a switch back
				   to WebUI on this machine means the page owns him again. */
				var pageOn = now.attr('data-companion-on') === 'on';
				now.attr('data-on', pageOn ? 'on' : 'off');
				if (pageOn && now.css('display') === 'none') { thejawnCompanionSet(true); }
				thejawnVoiceLayoutLast = '';
			}
			if (w && String(w.surface) === 'adaptive') {
				thejawnVoiceAdaptiveStart(w.widget_running);
				thejawnVoiceWidgetStartWatch();
				return;
			}
			if (w && w.widget_running) { thejawnVoiceAdoptNative(); return; }
			thejawnVoiceWidgetStartWatch();
		}, 'json').fail(function () {
			thejawnVoiceWidgetStartWatch();
		});
	}, 10000);
}

/* The native widget owns the floating Jawn, but it can be quit while this page
   is still open. Watch its pid through the same wake reading; when it goes
   away, take the page companion back over so the desk still has a Jawn (and
   the listening indicator) without a reload. */
function thejawnVoiceNativeWatch() {
	var el = thejawnCompanionEl();
	if (!el.length || el.attr('data-voice-native') !== '1') { return; }
	clearTimeout(thejawnVoiceNativeTimer);
	thejawnVoiceNativeTimer = setTimeout(function () {
		var current = thejawnCompanionEl();
		if (!current.length || current.attr('data-voice-native') !== '1') { return; }
		$.get('/manager/sound/wake', function (w) {
			thejawnCompanionAdoptSpec(w);
			if (w && String(w.surface) === 'adaptive' && w.widget_spot) {
				thejawnVoiceAdoptWidgetSpot(w.widget_spot);
			}
			var now = thejawnCompanionEl();
			if (!now.length || now.attr('data-voice-native') !== '1') { return; }
			if (w && w.surface) {
				now.attr('data-voice-surface', String(w.surface));
			}
			if (w && String(w.surface) === 'adaptive') {
				now.removeAttr('data-voice-native');
				thejawnVoiceAdaptiveStart(w.widget_running);
				thejawnVoiceWidgetStartWatch();
				return;
			}
			if (w && w.widget_running) {
				thejawnVoiceNativeWatch();
				return;
			}
			now.removeAttr('data-voice-native');
			clearTimeout(thejawnVoiceLayoutTimer);
			thejawnVoiceLayoutTimer = null;
			var wasOn = now.attr('data-companion-on') === 'on';
			now.attr('data-on', wasOn ? 'on' : 'off');
			if (w && w.listening) {
				thejawnVoiceState({
					state: 'listening',
					text: 'Listening for "' + (w.mode_label || 'Hey Jawn') + '".'
				});
			}
			else if (wasOn) {
				thejawnCompanionSet(true);
			}
			thejawnCompanionGazeNotice();
			thejawnVoiceWidgetStartWatch();
		}, 'json').fail(function () {
			/* The manager is restarting; try again. */
			thejawnVoiceNativeWatch();
		});
	}, 10000);
}

$(function () {
	var el = thejawnCompanionEl();
	if (el.length) {
		thejawnCompanionLog('boot surface=' + (el.attr('data-voice-surface') || '-')
			+ ' native=' + (el.attr('data-voice-native') || '0')
			+ ' overlay=' + (el.attr('data-voice-overlay') || '0')
			+ ' companion_on=' + (el.attr('data-companion-on') || '-'));
	}
	if (el.attr('data-voice-native') === '1') {
		thejawnVoiceNativeWatch();
		thejawnVoiceLayoutReport();
		return;
	}
	if (String(el.attr('data-voice-surface') || '') === 'adaptive') {
		thejawnVoiceAdaptiveStart();
	}
	thejawnVoiceWidgetStartWatch();
	if (el.attr('data-voice-on') === '1') {
		thejawnVoiceState({
			state: 'listening',
			text: 'Listening for "' + (el.attr('data-voice-label') || 'Hey Jawn') + '".'
		});
		return;
	}
	$.get('/manager/sound/wake', function (w) {
		thejawnCompanionAdoptSpec(w);
		if (w && String(w.surface) === 'adaptive') {
			el.attr('data-voice-surface', 'adaptive');
			/* A reload in adaptive opens at the overlay's last spot, not at
			   the page's older drop. */
			if (w.widget_spot) { thejawnVoiceAdoptWidgetSpot(w.widget_spot); }
			thejawnVoiceAdaptiveStart(w.widget_running);
		}
		else if (w && w.widget_running) {
			thejawnVoiceAdoptNative();
			return;
		}
		if (w && w.listening) {
			thejawnVoiceState({
				state: 'listening',
				text: 'Listening for "' + (w.mode_label || 'Hey Jawn') + '".'
			});
		}
	}, 'json');
});

/* A reload can restore focus to the companion because it carries tabindex=0.
   He is a desk ornament, not the page's first field: if the browser put the
   caret on him (or in his bubble) during load, give it back to the page. */
$(function () {
	setTimeout(function () {
		var el = document.getElementById('thejawn_companion');
		var active = document.activeElement;
		if (!el || !active) { return; }
		if (active === el || (el.contains && el.contains(active))) {
			try { active.blur(); } catch (e) {}
		}
	}, 0);
});

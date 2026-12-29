/* [[js-split]]
   thejawn_companion.js is part 1. The rest live in thejawn_companion/ in name order:
     01_desk_presence.js    - hover/attentive state, presence, drag and circle gestures
     02_speech_bubble.js    - the speech bubble, its side and its panels
     03_menu_events.js      - the right-click menu, wake word and desktop events
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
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
	/* Controls are strict, unlike windows: the bow-depth graze tolerance
	   above may let him stand over a window's foot, but any overlap with a
	   clickable control (past its margin) means he is covering a button. */
	for (i = 0; i < controls.length; i++) {
		if (thejawnCompanionOverlaps(box, controls[i], controlMargin)) { return null; }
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
   choice, and it counts as a usual spot. A window or a hard control covering
   the manual spot takes it while it is there: he steps aside (see
   thejawnCompanionAvoid) and the ranking brings him back once the desk is
   clear again. With no clear manual spot, the ranking takes over: most-used
   clear, then second, then third, then nothing (out of the way). */
function thejawnCompanionHomeTarget(manualSpot, areas, o) {
	o = o || {};
	var manual = (thejawnCompanionSpotValid(manualSpot)
		&& !thejawnCompanionHinted(manualSpot, o.hint, o.now))
		? thejawnCompanionFreeSpot(manualSpot, o) : null;
	if (manual) { return { spot: manual, manual: manual }; }
	var home = thejawnCompanionAreaHome(areas, o);
	if (home) { return { spot: home, manual: null }; }
	return { spot: null, manual: null };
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
   vote for the ranking, but it is still the manual spot until a covering
   window or control pushes him off it. Programmatic steps never reach here. */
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


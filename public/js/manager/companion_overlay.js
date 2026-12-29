/* The phone overlay's face.
 *
 * This page is loaded by JawnCompanionOverlay into a small always-on-top
 * Android WebView. It is deliberately just the rig: persona_face.js owns the
 * face, clothes, character swaps and the active/calm/idle life, and the native
 * window owns the glass, the drag and the screen position. The page is
 * transparent, so the window is nothing but the face and its listening ring.
 *
 * The hidden manager companion reports the in-app windows and the usual spots
 * over its native JawnOverlay bridge, and the app calls
 * window.thejawnOverlayAvoid() with that report on the same frame. This script
 * steps out of a window's way with the same rules as the desktop widget
 * (desktop/jawnos_desktop/placement.py), so "automove when in the way" means
 * the same thing on both desks. A drag is the person's choice: while the
 * native window reports a drag in flight nothing relocates him, and a
 * manual drop holds while clear, steps off a window or clickable control
 * that covers it, and the ranked spots bring him back once it clears.
 */

var thejawnOverlayDrag = null;
var thejawnOverlayLastMove = 0;
/* Where he stood when a window first pushed him off it (page coords), or
   null when he is standing on a spot of his own choosing. While set, every
   report re-checks the ranked spots: the first one to clear is home, and
   he glides back to it instead of staying parked on the grid cell the
   escape chose. */
var thejawnOverlayDisplacedFrom = null;
var thejawnOverlayStateTimer = null;
var thejawnOverlayStateKey = '';
/* The move log: every automatic placement decision is recorded with its cause
   and the obstacles that drove it, so a companion that walks the screen while
   nothing moves can be read from the WebView console (and from logcat when the
   native side forwards console messages). Also kept on window as a bounded
   ring so a live debugging session can read it without a debugger. */
var thejawnOverlayLogLines = [];
var thejawnOverlayLastSkip = '';
var thejawnOverlaySurfaceSeen = '';
var thejawnOverlayHidForSurface = false;

function thejawnOverlayLog(message) {
	var line = '[thejawn overlay] ' + String(message || '');
	thejawnOverlayLogLines.push(line);
	if (thejawnOverlayLogLines.length > 200) { thejawnOverlayLogLines.shift(); }
	if (typeof window !== 'undefined') { window.thejawnOverlayLogLines = thejawnOverlayLogLines; }
	try {
		var bridge = thejawnOverlayBridge();
		if (bridge && typeof bridge.log === 'function') { bridge.log(line); }
	} catch (e) { /* a bridge without a log is fine */ }
	try {
		if (typeof console !== 'undefined' && console.log) { console.log(line); }
	} catch (e) { /* logging must never break the face */ }
}

function thejawnOverlayObstacleSummary(obstacles) {
	var counts = {}, total = 0;
	var list = obstacles || [];
	for (var i = 0; i < list.length; i++) {
		var kind = String((list[i] || {}).kind || 'window').toLowerCase();
		counts[kind] = (counts[kind] || 0) + 1;
		total++;
	}
	var names = Object.keys(counts).sort();
	var parts = [];
	for (var j = 0; j < names.length; j++) {
		parts.push(names[j] + '=' + counts[names[j]]);
	}
	return total + '(' + parts.join(',') + ')';
}

/* Log a held state once per transition, not on every layout report. */
function thejawnOverlayNoteSkip(reason, detail) {
	var key = String(reason || '') + (detail ? ' ' + detail : '');
	if (key === thejawnOverlayLastSkip) { return; }
	thejawnOverlayLastSkip = key;
	thejawnOverlayLog('hold: ' + key);
}

function thejawnOverlayBridge() {
	return (typeof window !== 'undefined' && window.JawnCompanion) ? window.JawnCompanion : null;
}

function thejawnOverlayBody(name) {
	return document.body ? String(document.body.getAttribute(name) || '') : '';
}

function thejawnOverlayNum(value, fallback) {
	var n = Number(value);
	return isFinite(n) ? n : fallback;
}

/* --- placement, the desktop rules in CSS pixels ------------------------- */

function thejawnOverlayBox(left, top, width, height) {
	return {
		left: thejawnOverlayNum(left, 0), top: thejawnOverlayNum(top, 0),
		right: thejawnOverlayNum(left, 0) + thejawnOverlayNum(width, 0),
		bottom: thejawnOverlayNum(top, 0) + thejawnOverlayNum(height, 0)
	};
}

function thejawnOverlayOverlaps(a, b, margin) {
	var m = Math.max(0, thejawnOverlayNum(margin, 0));
	return !(a.right + m <= b.left || a.left - m >= b.right
		|| a.bottom + m <= b.top || a.top - m >= b.bottom);
}

function thejawnOverlayGap(a, b) {
	var dx = Math.max(0, Math.max(a.left, b.left) - Math.min(a.right, b.right));
	var dy = Math.max(0, Math.max(a.top, b.top) - Math.min(a.bottom, b.bottom));
	return Math.sqrt(dx * dx + dy * dy);
}

function thejawnOverlayOverlapArea(a, b) {
	var w = Math.max(0, Math.min(a.right, b.right) - Math.max(a.left, b.left));
	var h = Math.max(0, Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top));
	return w * h;
}

function thejawnOverlayClamp(value, low, high) {
	if (high < low) { high = low; }
	return Math.max(low, Math.min(thejawnOverlayNum(value, low), high));
}

/* The overshoot past each screen edge the window may take, in CSS pixels:
   the rig's transparent padding (the native window reports it in metrics as
   insetLeft/insetTop/insetRight/insetBottom). Clamping by the visible figure
   lets the painted character touch the edge, ring hanging off-screen.
   Missing sides are 0. */
function thejawnOverlayOverPx(over) {
	over = over || {};
	return {
		left: Math.max(0, thejawnOverlayNum(over.left, 0)),
		top: Math.max(0, thejawnOverlayNum(over.top, 0)),
		right: Math.max(0, thejawnOverlayNum(over.right, 0)),
		bottom: Math.max(0, thejawnOverlayNum(over.bottom, 0))
	};
}

function thejawnOverlayDefaultSpots(vw, vh, w, h, over) {
	var o = thejawnOverlayOverPx(over);
	var right = vw - w + o.right;
	var low = vh - h + o.bottom;
	return [
		{ left: right, top: low, count: 3 },
		{ left: -o.left, top: low, count: 2 },
		{ left: right, top: -o.top, count: 1 },
		{ left: -o.left, top: -o.top, count: 0 }
	];
}

function thejawnOverlayPreparedSpots(spots, vw, vh, w, h, over) {
	var o = thejawnOverlayOverPx(over);
	var out = [];
	for (var i = 0; i < (spots || []).length; i++) {
		var spot = spots[i] || {};
		var left = thejawnOverlayNum(spot.left, NaN);
		var top = thejawnOverlayNum(spot.top, NaN);
		if (!isFinite(left) || !isFinite(top)) { continue; }
		out.push({
			left: thejawnOverlayClamp(left, -o.left, Math.max(-o.left, vw - w + o.right)),
			top: thejawnOverlayClamp(top, -o.top, Math.max(-o.top, vh - h + o.bottom)),
			count: thejawnOverlayNum(spot.count, 0),
			last: thejawnOverlayNum(spot.last, 0)
		});
	}
	return out;
}

function thejawnOverlayScore(candidate, obstacles, current) {
	var hit = 0, activeHit = false, softHit = false, clearance = 100000;
	for (var i = 0; i < obstacles.length; i++) {
		var obstacle = obstacles[i] || {};
		/* Soft text/pictures (kind "text") never count as a hit, exactly as
		   in placement.py: they are the tier he may stand on when nothing
		   hard-clear exists. Treating them as hard here made a #1 spot over
		   text read as covered forever, so he never came home to it. */
		var soft = String(obstacle.kind || '').toLowerCase() === 'text';
		if (thejawnOverlayOverlaps(candidate, obstacle, 0)) {
			if (soft) { softHit = true; }
			else {
				hit += thejawnOverlayOverlapArea(candidate, obstacle)
					* Math.max(1, thejawnOverlayNum(obstacle.weight, 1));
				if (obstacle.active) { activeHit = true; }
			}
		}
		if (!soft) { clearance = Math.min(clearance, thejawnOverlayGap(candidate, obstacle)); }
	}
	var dx = candidate.left - current.left, dy = candidate.top - current.top;
	return { hit: hit, active: activeHit, soft: softHit, clearance: clearance, distance: Math.sqrt(dx * dx + dy * dy) };
}

/* The first clear usual spot wins; otherwise the nearest clear cell, then the
   quietest cell, then the least-covered one. Same order as placement.py. */
function thejawnOverlayChooseSpot(current, spots, obstacles, vw, vh, w, h, over) {
	obstacles = obstacles || [];
	var o = thejawnOverlayOverPx(over);
	var minLeft = -o.left, minTop = -o.top;
	var maxLeft = Math.max(minLeft, vw - w + o.right);
	var maxTop = Math.max(minTop, vh - h + o.bottom);
	current = {
		left: thejawnOverlayClamp(current && current.left, minLeft, maxLeft),
		top: thejawnOverlayClamp(current && current.top, minTop, maxTop)
	};
	var usual = thejawnOverlayPreparedSpots(spots, vw, vh, w, h, o);
	/* The first hard-clear ranked spot wins; a ranked spot that only covers
	   text is kept as the soft fallback (still ahead of every grid cell),
	   mirroring choose_spot in placement.py. */
	var softSpot = null;
	for (var i = 0; i < usual.length; i++) {
		var spotBox = thejawnOverlayBox(usual[i].left, usual[i].top, w, h);
		var spotScore = thejawnOverlayScore(spotBox, obstacles, current);
		if (spotScore.hit === 0 && !spotScore.active) {
			var spotEntry = { left: usual[i].left, top: usual[i].top, free: !spotScore.soft, soft: !!spotScore.soft, source: 'spot' };
			if (!spotScore.soft) { return spotEntry; }
			if (!softSpot) { softSpot = spotEntry; }
		}
	}

	var bestFree = null, bestSoft = null, bestQuiet = null, bestAny = null;
	var step = 24;
	for (var left = minLeft; left <= maxLeft + 0.5; left += step) {
		for (var top = minTop; top <= maxTop + 0.5; top += step) {
			var candidate = thejawnOverlayBox(left, top, w, h);
			var score = thejawnOverlayScore(candidate, obstacles, current);
			var entry = {
				left: left, top: top,
				free: score.hit === 0 && !score.active && !score.soft,
				soft: !!score.soft,
				clearance: score.clearance, distance: score.distance
			};
			var hardFree = score.hit === 0 && !score.active;
			if (entry.free && (bestFree === null
					|| entry.distance < bestFree.distance - 0.01
					|| (Math.abs(entry.distance - bestFree.distance) <= 0.01
						&& entry.clearance > bestFree.clearance))) {
				bestFree = entry;
			}
			if (hardFree && (bestSoft === null
					|| entry.distance < bestSoft.distance - 0.01
					|| (Math.abs(entry.distance - bestSoft.distance) <= 0.01
						&& entry.clearance > bestSoft.clearance))) {
				bestSoft = entry;
			}
			var key = [score.hit, -score.clearance, score.distance];
			if (!score.active) {
				if (bestQuiet === null || key[0] < bestQuiet.key[0]
						|| (key[0] === bestQuiet.key[0]
							&& (key[1] < bestQuiet.key[1]
								|| (key[1] === bestQuiet.key[1] && key[2] < bestQuiet.key[2])))) {
					bestQuiet = { key: key, entry: entry };
				}
			}
			if (bestAny === null || key[0] < bestAny.key[0]
					|| (key[0] === bestAny.key[0]
						&& (key[1] < bestAny.key[1]
							|| (key[1] === bestAny.key[1] && key[2] < bestAny.key[2])))) {
				bestAny = { key: key, entry: entry };
			}
		}
	}
	var pick = bestFree || softSpot || bestSoft || (bestQuiet && bestQuiet.entry) || (bestAny && bestAny.entry);
	if (!pick) { return { left: current.left, top: current.top, free: false, source: 'current' }; }
	if (pick !== softSpot) { pick.source = 'grid'; }
	return pick;
}

/* The first hard-clear ranked spot, soft text aside: the return-home
   check. Unlike ChooseSpot (the escape landing, where a fully clear grid
   cell beats a soft-covered spot), coming home takes a soft-covered #1
   over staying on the escape cell - the same read as first_free_spot in
   placement.py and AreaHome in the page companion. */
function thejawnOverlayFirstFreeSpot(spots, obstacles, vw, vh, w, h, over) {
	var o = thejawnOverlayOverPx(over);
	var usual = thejawnOverlayPreparedSpots(spots, vw, vh, w, h, o);
	var fallback = null;
	for (var i = 0; i < usual.length; i++) {
		var spotBox = thejawnOverlayBox(usual[i].left, usual[i].top, w, h);
		var spotScore = thejawnOverlayScore(spotBox, obstacles || [], { left: usual[i].left, top: usual[i].top });
		if (spotScore.hit !== 0 || spotScore.active) { continue; }
		if (!spotScore.soft) { return { left: usual[i].left, top: usual[i].top, source: 'spot' }; }
		if (!fallback) { fallback = { left: usual[i].left, top: usual[i].top, source: 'spot' }; }
	}
	return fallback;
}

/* --- the native window ------------------------------------------------- */

function thejawnOverlayMetrics() {
	var bridge = thejawnOverlayBridge();
	if (!bridge || typeof bridge.metrics !== 'function') { return null; }
	try { return JSON.parse(String(bridge.metrics() || '{}')); }
	catch (e) { return null; }
}

/* The page reports its usual spots as {manual, areas:[...]} (the order the
   person earned them in), while ChooseSpot takes a ranked array. Put the
   manual #1 first (it outranks every earned area), then the areas in
   order; a missing or empty report falls back to the corners. */
/* The native manual spot (a drag-drop or the menu pin on the phone) arrives
   in metrics as manualX/manualY/manualUntilMs/manualAtMs, in screen CSS
   pixels. It is ranked against the page-reported manual spot by recency:
   whichever the person chose most recently is #1, the other is #2. */
function thejawnOverlayLayoutSpots(layout, vw, vh, width, height, over, nativeManual) {
	var raw = layout && layout.spots;
	var spots = [];
	var pageManual = null;
	if (raw && typeof raw === 'object' && !Array.isArray(raw)) {
		if (raw.manual && typeof raw.manual === 'object') {
			pageManual = { left: raw.manual.left, top: raw.manual.top, count: 999 };
			spots.push(pageManual);
		}
		var areas = raw.areas || [];
		for (var i = 0; i < areas.length; i++) {
			var a = areas[i] || {};
			spots.push({ left: a.left, top: a.top,
				count: thejawnOverlayNum(a.count, 0), last: thejawnOverlayNum(a.last, 0) });
		}
	}
	else if (Array.isArray(raw)) {
		spots = raw.slice();
	}
	if (nativeManual && isFinite(thejawnOverlayNum(nativeManual.left, NaN))
			&& isFinite(thejawnOverlayNum(nativeManual.top, NaN))) {
		var nativeSpot = { left: nativeManual.left, top: nativeManual.top, count: 999 };
		var pageAt = raw && thejawnOverlayNum(raw.at, 0) > 0 ? thejawnOverlayNum(raw.at, 0) : 0;
		if (!pageManual || thejawnOverlayNum(nativeManual.at, 0) >= pageAt) {
			spots.unshift(nativeSpot);
		}
		else {
			spots.splice(1, 0, nativeSpot);
		}
	}
	/* The spot he was displaced from is a usual spot too: if it still
	   clears and nothing ranked above it does, it is where he belongs. */
	if (thejawnOverlayDisplacedFrom) {
		spots.push({ left: thejawnOverlayDisplacedFrom.left,
			top: thejawnOverlayDisplacedFrom.top, count: 0 });
	}
	if (!spots.length) {
		spots = thejawnOverlayDefaultSpots(vw, vh, width, height, over);
	}
	return spots;
}

function thejawnOverlayLayoutObstacles(layout) {
	var out = [];
	var windows = layout.windows || [];
	for (var i = 0; i < windows.length; i++) {
		var windowRect = windows[i] || {};
		var left = thejawnOverlayNum(windowRect.left, NaN);
		var top = thejawnOverlayNum(windowRect.top, NaN);
		var right = thejawnOverlayNum(windowRect.right, NaN);
		var bottom = thejawnOverlayNum(windowRect.bottom, NaN);
		if (!isFinite(left) || !isFinite(top) || !isFinite(right) || !isFinite(bottom)) { continue; }
		if (right <= left || bottom <= top) { continue; }
		var app = String(windowRect.app || '');
		out.push({
			left: left, top: top, right: right, bottom: bottom,
			weight: 2,
			active: !!app && app === String(layout.front || '')
		});
	}
	function addBoxes(list, weight, kind) {
		if (!Array.isArray(list)) { return; }
		for (var j = 0; j < list.length; j++) {
			var box = list[j] || {};
			var l = thejawnOverlayNum(box.left, NaN);
			var t = thejawnOverlayNum(box.top, NaN);
			var r = thejawnOverlayNum(box.right, NaN);
			var b = thejawnOverlayNum(box.bottom, NaN);
			if (!isFinite(l) || !isFinite(t) || !isFinite(r) || !isFinite(b)) { continue; }
			if (r - l < 4 || b - t < 4) { continue; }
			out.push({
				left: l, top: t, right: r, bottom: b,
				weight: weight, active: false, kind: kind
			});
		}
	}
	addBoxes(layout.controls, 4, 'control');
	addBoxes(layout.soft, 1, 'text');
	return out;
}

/* The manager page and the overlay share CSS pixels, but the page sits inside
   the system bars while the overlay is placed in screen coordinates. `origin`
   is where the manager WebView starts on screen, so the comparison is made in
   the page's own space and the answer is translated back. */
function thejawnOverlayAvoid(layout) {
	if (!layout || typeof layout !== 'object') { return; }
	var metrics = thejawnOverlayMetrics();
	/* Mid-drag the native window is placing him: never move him out from
	   under the person's finger, whatever window he is covering. */
	if (metrics && metrics.dragging) {
		thejawnOverlayNoteSkip('dragging');
		return;
	}
	if (!metrics || !metrics.width || !metrics.height) {
		thejawnOverlayNoteSkip('no-metrics');
		return;
	}
	/* A drag or the menu's number 1 pin is the person's choice, but a window
	   or a control covering it still moves him off: ChooseSpot ranks the pin
	   first, so the return check brings him back once it clears. */
	var page = layout.screen || {};
	var vw = thejawnOverlayNum(page.w, thejawnOverlayNum(metrics.screenWidth, 0));
	var vh = thejawnOverlayNum(page.h, thejawnOverlayNum(metrics.screenHeight, 0));
	if (!vw || !vh) { return; }
	var ox = thejawnOverlayNum(metrics.originX, 0);
	var oy = thejawnOverlayNum(metrics.originY, 0);
	var width = thejawnOverlayNum(metrics.width, 1);
	var height = thejawnOverlayNum(metrics.height, 1);
	var over = thejawnOverlayOverPx({
		left: metrics.insetLeft, top: metrics.insetTop,
		right: metrics.insetRight, bottom: metrics.insetBottom
	});
	var current = {
		left: thejawnOverlayNum(metrics.x, 0) - ox,
		top: thejawnOverlayNum(metrics.y, 0) - oy
	};
	var obstacles = thejawnOverlayLayoutObstacles(layout);
	var box = thejawnOverlayBox(current.left, current.top, width, height);
	/* The native manual spot, when its hold is live: a drag-drop or menu pin
	   made on the phone itself. Ranked into the spots below by recency
	   against the page manual spot. */
	var nativeManual = null;
	if (thejawnOverlayNum(metrics.manualUntilMs, 0) > Date.now()) {
		var manualX = thejawnOverlayNum(metrics.manualX, NaN);
		var manualY = thejawnOverlayNum(metrics.manualY, NaN);
		if (isFinite(manualX) && isFinite(manualY)) {
			nativeManual = { x: manualX, y: manualY,
				at: thejawnOverlayNum(metrics.manualAtMs, 0), left: manualX - ox, top: manualY - oy };
		}
	}
	var atNativeManual = !!(nativeManual
		&& Math.abs(thejawnOverlayNum(metrics.x, 0) - nativeManual.x) < 4
		&& Math.abs(thejawnOverlayNum(metrics.y, 0) - nativeManual.y) < 4);
	/* Hard cover (a window or a control) forces an escape; soft text or a
	   picture only forces one when ChooseSpot has somewhere better to
	   put him, and standing on his own soft-covered home is not a cover
	   at all. Text used to count as hard here, which fled text forever
	   and never let a soft-covered #1 spot count as home. */
	var blocked = false;
	var softCovered = false;
	for (var i = 0; i < obstacles.length; i++) {
		if (!thejawnOverlayOverlaps(box, obstacles[i], 2)) { continue; }
		if (String(obstacles[i].kind || '').toLowerCase() === 'text') { softCovered = true; }
		else { blocked = true; }
	}
	/* Standing on the native manual spot holds it - even over soft text,
	   exactly as a page manual drop holds in-page. A window or control over
	   it still forces the escape below, and the ranked list (native manual
	   first when it is the newest choice) brings him back when it clears. */
	if (!blocked && atNativeManual) {
		thejawnOverlayDisplacedFrom = null;
		thejawnOverlayNoteSkip('manual-home');
		return;
	}
	var spots = thejawnOverlayLayoutSpots(layout, vw, vh, width, height, over, nativeManual);
	/* Coming home is only for a face an escape displaced. A clear ranked
	   spot is home whichever escape cell he parked on (the ranked list is
	   spots #1-#3), and ChooseSpot already returns the first clear one;
	   anything else (a grid cell, his current cell) means home is still
	   covered and he stays put. This runs with no obstacles at all too:
	   the window that pushed him off may have closed entirely. */
	var atX = Math.round(thejawnOverlayNum(metrics.x, 0));
	var atY = Math.round(thejawnOverlayNum(metrics.y, 0));
	if (!blocked && !softCovered) {
		if (!thejawnOverlayDisplacedFrom) {
			thejawnOverlayNoteSkip('steady');
			return;
		}
		var home = thejawnOverlayFirstFreeSpot(spots, obstacles, vw, vh, width, height, over);
		if (!home) {
			thejawnOverlayNoteSkip('home-covered');
			return;
		}
		var nowHome = Date.now();
		if (nowHome - thejawnOverlayLastMove < 300) {
			thejawnOverlayNoteSkip('throttle');
			return;
		}
		var homeLX = Math.round(home.left + ox);
		var homeLY = Math.round(home.top + oy);
		if (Math.abs(homeLX - atX) < 4 && Math.abs(homeLY - atY) < 4) {
			thejawnOverlayDisplacedFrom = null;
			thejawnOverlayNoteSkip('at-home');
			return;
		}
		var homeBridge = thejawnOverlayBridge();
		if (homeBridge && typeof homeBridge.moveTo === 'function') {
			thejawnOverlayLog('move home from=' + atX + ',' + atY
				+ ' to=' + homeLX + ',' + homeLY
				+ ' source=' + String(home.source || '')
				+ ' obstacles=' + thejawnOverlayObstacleSummary(obstacles)
				+ ' spots=' + spots.length
				+ ' origin=' + Math.round(ox) + ',' + Math.round(oy));
			thejawnOverlayLastSkip = '';
			thejawnOverlayMoveTo(homeBridge, homeLX, homeLY);
			thejawnOverlayLastMove = nowHome;
			thejawnOverlayDisplacedFrom = null;
		}
		return;
	}
	/* A real overlap moves on this report. The throttle only keeps the animation
	   from restarting mid-flight, not a settle delay. */
	var now = Date.now();
	if (now - thejawnOverlayLastMove < 300) {
		thejawnOverlayNoteSkip('throttle');
		return;
	}
	var plan = thejawnOverlayChooseSpot(current, spots, obstacles, vw, vh, width, height, over);
	if (!plan) { return; }
	var targetX = Math.round(plan.left + ox);
	var targetY = Math.round(plan.top + oy);
	if (Math.abs(targetX - atX) < 4 && Math.abs(targetY - atY) < 4) {
		/* Already at the chosen spot: a soft-covered home is home, so the
		   displacement is over and the next soft report stays put instead
		   of shuttling between home and the nearest soft grid cell. */
		if (plan.source === 'spot') { thejawnOverlayDisplacedFrom = null; }
		thejawnOverlayNoteSkip('at-target');
		return;
	}
	var bridge = thejawnOverlayBridge();
	if (bridge && typeof bridge.moveTo === 'function') {
		thejawnOverlayLog('move escape from=' + atX + ',' + atY
			+ ' to=' + targetX + ',' + targetY
			+ ' source=' + String(plan.source || '')
			+ ' obstacles=' + thejawnOverlayObstacleSummary(obstacles)
			+ ' spots=' + spots.length
			+ ' origin=' + Math.round(ox) + ',' + Math.round(oy));
		thejawnOverlayLastSkip = '';
		thejawnOverlayMoveTo(bridge, targetX, targetY);
		thejawnOverlayLastMove = now;
		/* Remember the spot this escape pushed him from, once. The return
		   check above sends him to the first ranked spot that clears, which
		   may be this one or a better-ranked one that freed up meanwhile. */
		if (!thejawnOverlayDisplacedFrom) {
			thejawnOverlayDisplacedFrom = { left: current.left, top: current.top };
		}
	}
}
/* The native window calls this with the manager page's live layout report. */
if (typeof window !== 'undefined') { window.thejawnOverlayAvoid = thejawnOverlayAvoid; }

/* --- the listening ring ------------------------------------------------- */

function thejawnOverlayApplyVoice(reading) {
	var host = document.getElementById('jawn_companion_overlay');
	if (!host) { return; }
	var listening = !!(reading && reading.listening);
	var hearing = !!(reading && reading.hearing);
	var understood = !!(reading && reading.understood);
	var failed = !!(reading && reading.failed);
	host.classList.toggle('jawn_overlay_listening', listening);
	host.classList.toggle('jawn_overlay_hearing', hearing);
	host.classList.toggle('jawn_overlay_understood', understood);
	host.classList.toggle('jawn_overlay_failed', failed);
	/* The page's own ring is clipped by the small transparent window; the
	   native window draws the same dot and ring around the face. */
	var bridge = thejawnOverlayBridge();
	if (bridge && typeof bridge.listening === 'function') {
		try { bridge.listening(listening); } catch (e) { /* the ring is native */ }
	}
	if (bridge && typeof bridge.hearing === 'function') {
		try { bridge.hearing(hearing); } catch (e) { /* the ring is native */ }
	}
	if (bridge && typeof bridge.understood === 'function') {
		try { bridge.understood(understood); } catch (e) { /* the ring is native */ }
	}
	if (bridge && typeof bridge.failed === 'function') {
		try { bridge.failed(failed); } catch (e) { /* the ring is native */ }
	}
}

/* No /manager/sound/wake voice poll here: the phone has no house listener,
   and the native overlay owns the recognizer and its ring. The page's own
   applyVoice stays for any caller that still pushes a reading. */

/* --- the local whisper fallback -----------------------------------------
 *
 * When the phone's own recogniser is missing, offline or out of language,
 * the native window calls this page's JawnRecorder. It records one clip; the
 * page posts it to /manager/dictate, where the Plat transcription role's
 * whisper.cpp fallback reads it. The transcript goes back through the native
 * bubble exactly like a final phrase from the recogniser, so the two paths
 * meet at the same Guide turn.
 */
var thejawnOverlayFallback = null;

function thejawnOverlayFallbackBytes(base64) {
	var raw;
	try { raw = atob(String(base64 || '')); }
	catch (e) { return null; }
	var bytes = new Uint8Array(raw.length);
	for (var i = 0; i < raw.length; i++) { bytes[i] = raw.charCodeAt(i); }
	return bytes;
}

function thejawnOverlayFallbackDone() {
	var bridge = thejawnOverlayBridge();
	thejawnOverlayFallback = null;
	if (bridge && typeof bridge.fallback === 'function') {
		try { bridge.fallback(false); } catch (e) { /* the ring is native */ }
	}
}

function thejawnOverlayFallbackReason(json) {
	var error = (json && json.error) ? String(json.error) : '';
	if (error === 'no-audio') { return 'I did not catch any audio.'; }
	if (error === 'unreadable') { return 'I could not make out any words.'; }
	return 'The local whisper engine could not transcribe that.';
}

function thejawnOverlayFallbackFail(message) {
	var bridge = thejawnOverlayBridge();
	thejawnOverlayFallbackDone();
	if (bridge && typeof bridge.notice === 'function') {
		try { bridge.notice(message || 'The local whisper engine could not transcribe that.'); }
		catch (e) { /* the native bubble is the only voice */ }
	}
}

function thejawnOverlayFallbackStart(detail) {
	if (thejawnOverlayFallback) { return; }
	var bridge = thejawnOverlayBridge();
	var ready = false;
	try {
		ready = !!(window.JawnRecorder
			&& typeof window.JawnRecorder.available === 'function'
			&& window.JawnRecorder.available());
	}
	catch (e) { ready = false; }
	if (!ready) {
		if (bridge && typeof bridge.notice === 'function') {
			try {
				bridge.notice('The phone recogniser is offline, and the local '
					+ 'whisper recorder is not available.');
			} catch (e) { /* no bridge, no voice */ }
		}
		return;
	}
	thejawnOverlayFallback = { detail: String(detail || ''), gotSegment: false };
	try { window.JawnRecorder.start('en-US'); }
	catch (e) {
		thejawnOverlayFallbackFail('The local whisper recorder could not start.');
		return;
	}
	if (bridge && typeof bridge.fallback === 'function') {
		try { bridge.fallback(true); } catch (e) { /* the ring is native */ }
	}
}
if (typeof window !== 'undefined') { window.jawnOverlayFallback = thejawnOverlayFallbackStart; }

window.jawnRecorderState = function (state, detail) {
	if (!thejawnOverlayFallback) { return; }
	if (state === 'error') {
		thejawnOverlayFallbackFail('The local recorder could not hear anything.');
		return;
	}
	if (state === 'stopped' && !thejawnOverlayFallback.gotSegment) {
		/* The segment normally lands before stopped; give a slow bridge one
		   moment before calling the silence a failure. */
		setTimeout(function () {
			if (thejawnOverlayFallback && !thejawnOverlayFallback.gotSegment) {
				thejawnOverlayFallbackFail('I did not catch any audio.');
			}
		}, 900);
	}
};

window.jawnRecorderSegment = function (base64, mime) {
	if (!thejawnOverlayFallback) { return; }
	thejawnOverlayFallback.gotSegment = true;
	var bytes = thejawnOverlayFallbackBytes(base64);
	if (!bytes || !bytes.length) {
		thejawnOverlayFallbackFail('I did not catch any audio.');
		return;
	}
	fetch('/manager/dictate?lang=en&punctuate=1', {
		method: 'POST',
		credentials: 'same-origin',
		cache: 'no-store',
		headers: { 'Content-Type': mime || 'audio/wav' },
		body: bytes
	})
		.then(function (r) { return r.json(); })
		.then(function (json) {
			var text = (json && (json.text || json.raw)) ? String(json.text || json.raw) : '';
			if (!text) {
				thejawnOverlayFallbackFail(thejawnOverlayFallbackReason(json));
				return;
			}
			var bridge = thejawnOverlayBridge();
			thejawnOverlayFallbackDone();
			if (bridge && typeof bridge.heard === 'function') {
				try { bridge.heard(text); } catch (e) { /* the bubble is native */ }
			}
		})
		.catch(function () {
			thejawnOverlayFallbackFail('The local whisper engine could not be reached.');
		});
};

/* --- the manager's reading ---------------------------------------------- */

/* A character change while the overlay is up does not need a page reload:
   fetch the new rig from the same render op the desktop companion uses and
   swap it in with the chosen transition. The transition settings themselves
   are just body attributes, so changing the dropdown reaches the live overlay
   on the next reading. */
var thejawnOverlayStateSeen = null;
var thejawnOverlaySwapSeq = 0;

function thejawnOverlayApplyTransitionSettings(state) {
	if (!document.body || !state) { return; }
	if (state.character_transition) {
		document.body.setAttribute('data-character-transition', String(state.character_transition));
	}
	if (state.relocate_transition !== undefined) {
		document.body.setAttribute('data-relocate-transition', state.relocate_transition ? '1' : '0');
	}
}

function thejawnOverlayAdoptCharacter(choice) {
	var host = document.getElementById('jawn_companion_overlay');
	if (!choice || !host || typeof thejawnFaceSwapAndMount !== 'function') { location.reload(); return; }
	var seq = ++thejawnOverlaySwapSeq;
	fetch('/manager/wellness?render_character=' + encodeURIComponent(choice), { credentials: 'same-origin', cache: 'no-store' })
		.then(function (r) { return r.json(); })
		.then(function (reply) {
			if (seq !== thejawnOverlaySwapSeq || !reply || !reply.ok || !reply.html) { location.reload(); return; }
			var svg = host.querySelector('svg');
			if (!svg) { location.reload(); return; }
			var transition = String(thejawnOverlayBody('data-character-transition') || 'shuffle').toLowerCase();
			var count = (window.__jawnosOverlayCharSwaps || 0) + 1;
			window.__jawnosOverlayCharSwaps = count;
			var effect = (typeof thejawnFaceTransitionForChoice === 'function')
				? thejawnFaceTransitionForChoice(transition, count) : 'poof';
			document.body.setAttribute('data-face-choice', choice);
			document.body.setAttribute('data-character', choice);
			thejawnFaceSwapAndMount(svg, reply.html, effect, {
				mood: thejawnOverlayBody('data-mood') || 'calm',
				daily: true,
				motion: thejawnOverlayBody('data-status') || 'active',
				shuffle: choice === 'shuffle',
				shuffleMinutes: thejawnOverlayNum(thejawnOverlayBody('data-shuffle-minutes'), 720),
				transition: transition
			});
			thejawnOverlayLog('character swapped to ' + choice + ' with ' + effect);
		})
		.catch(function () { location.reload(); });
}

function thejawnOverlayStateTick() {
	clearTimeout(thejawnOverlayStateTimer);
	fetch('/manager/sound/wake/companion?state=1', { credentials: 'same-origin', cache: 'no-store' })
		.then(function (r) { return r.json(); })
		.then(function (state) {
			if (!state || typeof state !== 'object') { return; }
			var bridge = thejawnOverlayBridge();
			if (state.surface && String(state.surface) !== thejawnOverlaySurfaceSeen) {
				thejawnOverlayLog('surface ' + (thejawnOverlaySurfaceSeen || '(none)')
					+ ' -> ' + String(state.surface));
				thejawnOverlaySurfaceSeen = String(state.surface);
			}
			/* WebUI Jawn means the manager page owns the face: take the native
			   window off the glass so the two can never be visible at once. */
			if (String(state.surface || '') === 'webui') {
				if (!thejawnOverlayHidForSurface && bridge
						&& typeof bridge.hide === 'function') {
					thejawnOverlayHidForSurface = true;
					thejawnOverlayLog('surface=webui; hiding the native overlay');
					try { bridge.hide(); }
					catch (e) { thejawnOverlayLog('hide failed: ' + e); }
				}
			}
			else {
				thejawnOverlayHidForSurface = false;
			}
			if (state.outfits && typeof thejawnFaceSetOutfits === 'function') {
				thejawnFaceSetOutfits(state.outfits);
			}
			/* The page has the session the native HTTP client may not have yet:
			   hand the greeting pools to the window so the bubble's first tap
			   uses them. */
			if (state.greetings && bridge && typeof bridge.greetings === 'function') {
				try { bridge.greetings(JSON.stringify(state.greetings)); } catch (e) { /* keep the face */ }
			}
			if (bridge && typeof bridge.status === 'function') {
				try { bridge.status(String(state.status || 'active')); } catch (e) { /* keep the face */ }
			}
			thejawnOverlayApplyTransitionSettings(state);
			var next = {
				version: state.version || '', on: state.on ? 1 : 0,
				character: String(state.character || ''), size: state.size || '',
				status: state.status || '', mood: state.mood || '',
				character_transition: String(state.character_transition || ''),
				relocate_transition: state.relocate_transition ? 1 : 0
			};
			var seen = thejawnOverlayStateSeen;
			if (!seen) { thejawnOverlayStateSeen = next; return; }
			var same = function (keys) {
				for (var i = 0; i < keys.length; i++) {
					if (next[keys[i]] !== seen[keys[i]]) { return false; }
				}
				return true;
			};
			var all = ['version', 'on', 'character', 'size', 'status', 'mood', 'character_transition', 'relocate_transition'];
			if (same(all)) { return; }
			var faceOnly = same(['version', 'on', 'size', 'status', 'mood', 'character_transition', 'relocate_transition']);
			var settingsOnly = same(['version', 'on', 'character', 'size', 'status', 'mood']);
			thejawnOverlayStateSeen = next;
			if (faceOnly && next.character !== seen.character) {
				thejawnOverlayLog('character ' + seen.character + ' -> ' + next.character + '; swapping');
				thejawnOverlayAdoptCharacter(next.character);
				return;
			}
			if (settingsOnly) {
				thejawnOverlayLog('transition settings changed');
				return;
			}
			thejawnOverlayLog('state changed; reloading (' + JSON.stringify(seen)
				+ ' -> ' + JSON.stringify(next) + ')');
			/* A coat, a mood, a size or a jawnos version (the canvas
			   renderer and its script list): the smallest correct answer is one
			   reload of the small transparent page. */
			location.reload();
		})
		.catch(function () { /* keep the face */ })
		.then(function () {
			thejawnOverlayStateTimer = setTimeout(thejawnOverlayStateTick, 30000);
		});
}

/* --- mount -------------------------------------------------------------- */

/* The context menu's "Change outfit" acts on the face already on the glass:
   step through the wardrobe once and hold that coat, as the page companion
   does, without waiting for the day's rotation. */
function thejawnOverlayNextOutfit() {
	var svg = document.querySelector('#jawn_companion_overlay svg');
	if (!svg || typeof thejawnFaceMount !== 'function') { return; }
	var list = (typeof THEJAWN_OUTFITS !== 'undefined' && THEJAWN_OUTFITS.length)
		? THEJAWN_OUTFITS : [];
	if (!list.length) { return; }
	var current = String(svg.getAttribute('data-outfit') || '');
	var index = list.indexOf(current);
	index = (index < 0) ? 0 : ((index + 1) % list.length);
	thejawnFaceMount(svg, {
		mood: thejawnOverlayBody('data-mood') || 'calm',
		outfit: list[index],
		daily: false,
		motion: thejawnOverlayBody('data-status') || 'active'
	});
	thejawnOverlayLog('outfit ' + list[index]);
}
if (typeof window !== 'undefined') { window.jawnosOverlayNextOutfit = thejawnOverlayNextOutfit; }

/* Relocation from one spot to another: glide by default, or play the chosen
   character transition out at the old spot, jump the native window at
   mid-swap, and play the incoming half at the new one when "Play a
   transition when he moves" is on. Needs the window's placeAt bridge; an
   older app without it keeps the glide. */
function thejawnOverlayMoveEffect() {
	var choice = String(thejawnOverlayBody('data-character-transition') || 'shuffle').toLowerCase();
	var count = (window.__jawnosOverlayRelocateSwaps || 0) + 1;
	window.__jawnosOverlayRelocateSwaps = count;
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

function thejawnOverlayMoveTo(bridge, x, y) {
	if (!bridge || typeof bridge.moveTo !== 'function') { return; }
	var svg = document.querySelector('#jawn_companion_overlay svg');
	var on = thejawnOverlayBody('data-relocate-transition') === '1';
	var effect = on ? thejawnOverlayMoveEffect() : 'none';
	if (effect === 'none' || !svg || typeof thejawnFaceRelocate !== 'function'
			|| typeof bridge.placeAt !== 'function') {
		bridge.moveTo(x, y);
		return;
	}
	var transition = String(thejawnOverlayBody('data-character-transition') || 'shuffle').toLowerCase();
	thejawnFaceRelocate(svg, effect, function () { bridge.placeAt(x, y); }, {
		mood: thejawnOverlayBody('data-mood') || 'calm',
		outfit: svg.getAttribute('data-outfit') || undefined,
		daily: true,
		motion: thejawnOverlayBody('data-status') || 'active',
		shuffle: thejawnOverlayBody('data-face-choice') === 'shuffle',
		shuffleMinutes: thejawnOverlayNum(thejawnOverlayBody('data-shuffle-minutes'), 720),
		transition: transition
	});
}

function thejawnOverlayMount() {
	var body = document.body;
	if (!body) { return; }
	var host = document.getElementById('jawn_companion_overlay');
	var svg = host ? host.querySelector('svg') : null;
	if (!svg || typeof thejawnFaceMount !== 'function') { return; }

	var on = thejawnOverlayBody('data-companion-on') === 'on';
	var bridge = thejawnOverlayBridge();
	thejawnOverlayLog('mount companion=' + (on ? 'on' : 'off')
		+ ' surface=' + (bridge ? 'bridge' : 'no-bridge')
		+ ' status=' + (thejawnOverlayBody('data-status') || 'active')
		+ ' size=' + (thejawnOverlayBody('data-size') || '')
		+ ' character=' + (svg.getAttribute('data-character') || thejawnOverlayBody('data-character') || ''));
	/* The reading keeps coming even while he is off, so turning him back on
	   in Health reaches this window without an app restart. */
	thejawnOverlayStateTick();
	if (!on) {
		thejawnOverlayLog('companion off; hiding the native overlay');
		if (bridge && typeof bridge.hide === 'function') { bridge.hide(); }
		return;
	}

	var status = thejawnOverlayBody('data-status') || 'active';
	if (bridge && typeof bridge.status === 'function') {
		try { bridge.status(status); } catch (e) { /* the native ring still has its default */ }
	}
	var mood = thejawnOverlayBody('data-mood') || 'calm';
	var character = String(svg.getAttribute('data-character') || thejawnOverlayBody('data-character') || 'jawn');
	var outfit = (character === 'jawn' && typeof thejawnOutfitForDay === 'function')
		? thejawnOutfitForDay(thejawnFaceDayIndex ? thejawnFaceDayIndex() : 0)
		: ((typeof thejawnFaceOutfitFor === 'function')
			? thejawnFaceOutfitFor(svg)
			: (svg.getAttribute('data-default-outfit') || undefined));
	var shuffle = thejawnOverlayBody('data-face-choice') === 'shuffle';
	var shuffleMinutes = thejawnOverlayNum(thejawnOverlayBody('data-shuffle-minutes'), 720);
	var transition = String(thejawnOverlayBody('data-character-transition') || 'shuffle').toLowerCase();
	thejawnFaceMount(svg, {
		mood: mood,
		outfit: outfit,
		daily: true,
		motion: status,
		shuffle: shuffle,
		shuffleMinutes: shuffleMinutes,
		transition: transition
	});

	/* The rig's transparent padding, as fractions: the native window clamps
	   by the visible figure, so the ring may hang off the screen while the
	   painted character stands at the edge. Reported before ready, whose
	   clamp is the first to use it. */
	if (bridge && typeof bridge.inset === 'function') {
		var insetParts = String(thejawnOverlayBody('data-frame-inset') || '').split(',');
		var insetFrac = function (i) {
			var n = thejawnOverlayNum(insetParts[i], 0);
			return (n >= 0 && n <= 0.5) ? n : 0;
		};
		try { bridge.inset(insetFrac(0), insetFrac(1), insetFrac(2), insetFrac(3)); }
		catch (e) { /* the ring is native; the clamp falls back to the box */ }
	}
	if (bridge && typeof bridge.ready === 'function') {
		bridge.ready(thejawnOverlayNum(thejawnOverlayBody('data-width'), 56),
			thejawnOverlayNum(thejawnOverlayBody('data-height'), 67));
	}
	/* The manager page pushes the current desk through JawnOverlay; the native
	   window replays it here after ready. There is no layout poll to start. */
}

if (document.readyState === 'loading') {
	document.addEventListener('DOMContentLoaded', thejawnOverlayMount);
}
else {
	thejawnOverlayMount();
}

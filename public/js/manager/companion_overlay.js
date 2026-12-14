/* The phone overlay's face.
 *
 * This page is loaded by JawnCompanionOverlay into a small always-on-top
 * Android WebView. It is deliberately just the rig: persona_face.js owns the
 * face, clothes, character swaps and the active/calm/idle life, and the native
 * window owns the glass, the drag and the screen position. The page is
 * transparent, so the window is nothing but the face and its listening ring.
 *
 * The hidden manager companion still reports the in-app windows and the usual
 * spots through /manager/sound/wake/layout. This script reads that report and
 * steps out of a window's way with the same rules as the desktop widget
 * (desktop/jawnos_desktop/placement.py), so "automove when in the way" means
 * the same thing on both desks. A drag is the person's choice: it wins for a
 * while, and the next report leaves it exactly where it was put.
 */

var thejawnOverlayDrag = null;
var thejawnOverlayBlockedSince = 0;
var thejawnOverlayLastMove = 0;
var thejawnOverlayLastLayout = 0;
var thejawnOverlayStateTimer = null;
var thejawnOverlayLayoutTimer = null;
var thejawnOverlayVoiceTimer = null;
var thejawnOverlayManualUntil = 0;
var thejawnOverlayStateKey = '';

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

function thejawnOverlayDefaultSpots(vw, vh, w, h) {
	var right = Math.max(0, vw - w);
	var low = Math.max(0, vh - h);
	return [
		{ left: right, top: low, count: 3 },
		{ left: 0, top: low, count: 2 },
		{ left: right, top: 0, count: 1 },
		{ left: 0, top: 0, count: 0 }
	];
}

function thejawnOverlayPreparedSpots(spots, vw, vh, w, h) {
	var out = [];
	for (var i = 0; i < (spots || []).length; i++) {
		var spot = spots[i] || {};
		var left = thejawnOverlayNum(spot.left, NaN);
		var top = thejawnOverlayNum(spot.top, NaN);
		if (!isFinite(left) || !isFinite(top)) { continue; }
		out.push({
			left: thejawnOverlayClamp(left, 0, Math.max(0, vw - w)),
			top: thejawnOverlayClamp(top, 0, Math.max(0, vh - h)),
			count: thejawnOverlayNum(spot.count, 0),
			last: thejawnOverlayNum(spot.last, 0)
		});
	}
	return out;
}

function thejawnOverlayScore(candidate, obstacles, current) {
	var hit = 0, activeHit = false, clearance = 100000;
	for (var i = 0; i < obstacles.length; i++) {
		var obstacle = obstacles[i] || {};
		if (thejawnOverlayOverlaps(candidate, obstacle, 0)) {
			hit += thejawnOverlayOverlapArea(candidate, obstacle)
				* Math.max(1, thejawnOverlayNum(obstacle.weight, 1));
			if (obstacle.active) { activeHit = true; }
		}
		clearance = Math.min(clearance, thejawnOverlayGap(candidate, obstacle));
	}
	var dx = candidate.left - current.left, dy = candidate.top - current.top;
	return { hit: hit, active: activeHit, clearance: clearance, distance: Math.sqrt(dx * dx + dy * dy) };
}

/* The first clear usual spot wins; otherwise the nearest clear cell, then the
   quietest cell, then the least-covered one. Same order as placement.py. */
function thejawnOverlayChooseSpot(current, spots, obstacles, vw, vh, w, h) {
	obstacles = obstacles || [];
	var maxLeft = Math.max(0, vw - w);
	var maxTop = Math.max(0, vh - h);
	current = {
		left: thejawnOverlayClamp(current && current.left, 0, maxLeft),
		top: thejawnOverlayClamp(current && current.top, 0, maxTop)
	};
	var usual = thejawnOverlayPreparedSpots(spots, vw, vh, w, h);
	for (var i = 0; i < usual.length; i++) {
		var spotBox = thejawnOverlayBox(usual[i].left, usual[i].top, w, h);
		var spotScore = thejawnOverlayScore(spotBox, obstacles, current);
		if (spotScore.hit === 0 && !spotScore.active) {
			return { left: usual[i].left, top: usual[i].top, free: true, source: 'spot' };
		}
	}

	var bestFree = null, bestQuiet = null, bestAny = null;
	var step = 24;
	for (var left = 0; left <= maxLeft + 0.5; left += step) {
		for (var top = 0; top <= maxTop + 0.5; top += step) {
			var candidate = thejawnOverlayBox(left, top, w, h);
			var score = thejawnOverlayScore(candidate, obstacles, current);
			var entry = {
				left: left, top: top,
				free: score.hit === 0 && !score.active,
				clearance: score.clearance, distance: score.distance
			};
			if (entry.free && (bestFree === null
					|| entry.distance < bestFree.distance - 0.01
					|| (Math.abs(entry.distance - bestFree.distance) <= 0.01
						&& entry.clearance > bestFree.clearance))) {
				bestFree = entry;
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
	var pick = bestFree || (bestQuiet && bestQuiet.entry) || (bestAny && bestAny.entry);
	if (!pick) { return { left: current.left, top: current.top, free: false, source: 'current' }; }
	pick.source = 'grid';
	return pick;
}

/* --- the native window ------------------------------------------------- */

function thejawnOverlayMetrics() {
	var bridge = thejawnOverlayBridge();
	if (!bridge || typeof bridge.metrics !== 'function') { return null; }
	try { return JSON.parse(String(bridge.metrics() || '{}')); }
	catch (e) { return null; }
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
	return out;
}

/* The manager page and the overlay share CSS pixels, but the page sits inside
   the system bars while the overlay is placed in screen coordinates. `origin`
   is where the manager WebView starts on screen, so the comparison is made in
   the page's own space and the answer is translated back. */
function thejawnOverlayAvoid(layout) {
	if (!layout || typeof layout !== 'object') { return; }
	if (Date.now() < thejawnOverlayManualUntil) { return; }
	var metrics = thejawnOverlayMetrics();
	if (!metrics || !metrics.width || !metrics.height) { return; }
	/* A drag or the menu's number 1 pin is the person's choice; the auto-move
	   leaves it alone while the native window says it is manual. */
	if (metrics.manual) { thejawnOverlayBlockedSince = 0; return; }
	var page = layout.screen || {};
	var vw = thejawnOverlayNum(page.w, thejawnOverlayNum(metrics.screenWidth, 0));
	var vh = thejawnOverlayNum(page.h, thejawnOverlayNum(metrics.screenHeight, 0));
	if (!vw || !vh) { return; }
	var ox = thejawnOverlayNum(metrics.originX, 0);
	var oy = thejawnOverlayNum(metrics.originY, 0);
	var width = thejawnOverlayNum(metrics.width, 1);
	var height = thejawnOverlayNum(metrics.height, 1);
	var current = {
		left: thejawnOverlayNum(metrics.x, 0) - ox,
		top: thejawnOverlayNum(metrics.y, 0) - oy
	};
	var obstacles = thejawnOverlayLayoutObstacles(layout);
	if (!obstacles.length) { thejawnOverlayBlockedSince = 0; return; }
	var box = thejawnOverlayBox(current.left, current.top, width, height);
	var blocked = false;
	for (var i = 0; i < obstacles.length; i++) {
		if (thejawnOverlayOverlaps(box, obstacles[i], 2)) { blocked = true; break; }
	}
	if (!blocked) { thejawnOverlayBlockedSince = 0; return; }
	var now = Date.now();
	if (!thejawnOverlayBlockedSince) { thejawnOverlayBlockedSince = now; return; }
	if (now - thejawnOverlayBlockedSince < 600 || now - thejawnOverlayLastMove < 1000) { return; }
	var spots = layout.spots || thejawnOverlayDefaultSpots(vw, vh, width, height);
	var plan = thejawnOverlayChooseSpot(current, spots, obstacles, vw, vh, width, height);
	if (!plan) { return; }
	var targetX = Math.round(plan.left + ox);
	var targetY = Math.round(plan.top + oy);
	if (Math.abs(targetX - thejawnOverlayNum(metrics.x, 0)) < 4
			&& Math.abs(targetY - thejawnOverlayNum(metrics.y, 0)) < 4) { return; }
	var bridge = thejawnOverlayBridge();
	if (bridge && typeof bridge.moveTo === 'function') {
		bridge.moveTo(targetX, targetY);
		thejawnOverlayLastMove = now;
		thejawnOverlayBlockedSince = 0;
	}
}

function thejawnOverlayLayoutTick() {
	clearTimeout(thejawnOverlayLayoutTimer);
	if (document.visibilityState === 'hidden') { thejawnOverlayLayoutTimer = setTimeout(thejawnOverlayLayoutTick, 5000); return; }
	var status = thejawnOverlayBody('data-status');
	var delay = status === 'idle' ? 5000 : (status === 'calm' ? 2000 : 1000);
	fetch('/manager/sound/wake/layout', { credentials: 'same-origin', cache: 'no-store' })
		.then(function (r) { return r.json(); })
		.then(function (layout) {
			thejawnOverlayLastLayout = Date.now();
			thejawnOverlayAvoid(layout);
		})
		.catch(function () { /* the manager is restarting; the next beat tries again */ })
		.then(function () {
			thejawnOverlayLayoutTimer = setTimeout(thejawnOverlayLayoutTick, delay);
		});
}

/* --- the listening ring ------------------------------------------------- */

function thejawnOverlayApplyVoice(reading) {
	var host = document.getElementById('jawn_companion_overlay');
	if (!host) { return; }
	var listening = !!(reading && reading.listening);
	host.classList.toggle('jawn_overlay_listening', listening);
	host.classList.toggle('jawn_overlay_hearing', !!(reading && reading.hearing));
	/* The page's own ring is clipped by the small transparent window; the
	   native window draws the same ring and badge around the face. */
	var bridge = thejawnOverlayBridge();
	if (bridge && typeof bridge.listening === 'function') {
		try { bridge.listening(listening); } catch (e) { /* the ring is native */ }
	}
}

function thejawnOverlayVoiceTick() {
	clearTimeout(thejawnOverlayVoiceTimer);
	fetch('/manager/sound/wake', { credentials: 'same-origin', cache: 'no-store' })
		.then(function (r) { return r.json(); })
		.then(function (reading) { thejawnOverlayApplyVoice(reading); })
		.catch(function () { /* keep the last ring */ })
		.then(function () {
			thejawnOverlayVoiceTimer = setTimeout(thejawnOverlayVoiceTick, 2000);
		});
}

/* --- the manager's reading ---------------------------------------------- */

function thejawnOverlayStateTick() {
	clearTimeout(thejawnOverlayStateTimer);
	fetch('/manager/sound/wake/companion?state=1', { credentials: 'same-origin', cache: 'no-store' })
		.then(function (r) { return r.json(); })
		.then(function (state) {
			if (!state || typeof state !== 'object') { return; }
			var key = [state.on ? 1 : 0, state.character, state.size, state.status, state.mood].join('|');
			if (!thejawnOverlayStateKey) { thejawnOverlayStateKey = key; return; }
			if (key === thejawnOverlayStateKey) { return; }
			/* A coat, a character, a mood or a size: the smallest correct
			   answer is one reload of the small transparent page. */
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

function thejawnOverlayMount() {
	var body = document.body;
	if (!body) { return; }
	var host = document.getElementById('jawn_companion_overlay');
	var svg = host ? host.querySelector('svg') : null;
	if (!svg || typeof thejawnFaceMount !== 'function') { return; }

	var on = thejawnOverlayBody('data-companion-on') === 'on';
	var bridge = thejawnOverlayBridge();
	/* The reading keeps coming even while he is off, so turning him back on
	   in Health reaches this window without an app restart. */
	thejawnOverlayStateTick();
	if (!on) {
		if (bridge && typeof bridge.hide === 'function') { bridge.hide(); }
		return;
	}

	var status = thejawnOverlayBody('data-status') || 'active';
	var mood = thejawnOverlayBody('data-mood') || 'calm';
	var character = String(svg.getAttribute('data-character') || thejawnOverlayBody('data-character') || 'jawn');
	var outfit = (character === 'jawn' && typeof thejawnOutfitForDay === 'function')
		? thejawnOutfitForDay(thejawnFaceDayIndex ? thejawnFaceDayIndex() : 0)
		: ((typeof thejawnFaceOutfitFor === 'function')
			? thejawnFaceOutfitFor(svg)
			: (svg.getAttribute('data-default-outfit') || undefined));
	var shuffle = thejawnOverlayBody('data-face-choice') === 'shuffle';
	var shuffleMinutes = thejawnOverlayNum(thejawnOverlayBody('data-shuffle-minutes'), 720);
	thejawnFaceMount(svg, {
		mood: mood,
		outfit: outfit,
		daily: true,
		motion: status,
		shuffle: shuffle,
		shuffleMinutes: shuffleMinutes
	});

	if (bridge && typeof bridge.ready === 'function') {
		bridge.ready(thejawnOverlayNum(thejawnOverlayBody('data-width'), 56),
			thejawnOverlayNum(thejawnOverlayBody('data-height'), 67));
	}
	thejawnOverlayVoiceTick();
	thejawnOverlayLayoutTick();
}

if (document.readyState === 'loading') {
	document.addEventListener('DOMContentLoaded', thejawnOverlayMount);
}
else {
	thejawnOverlayMount();
}

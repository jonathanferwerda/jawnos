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

/* A finite number, or the fallback. Mirrors the face module's clamp. */
function thejawnCompanionNum(value, fallback) {
	var n = Number(value);
	return isFinite(n) ? n : fallback;
}

/* Keep a box of w x h inside a vw x vh glass, never above `limit` (the
   taskbar/clothesline ceiling the panels obey) and never under the taskbar
   box `barHeight`. A box bigger than the glass pins to the near edge. */
function thejawnCompanionClampPos(pos, w, h, vw, vh, limit, barHeight) {
	pos = pos || {};
	var width = Math.max(0, thejawnCompanionNum(w, 0));
	var height = Math.max(0, thejawnCompanionNum(h, 0));
	var glassW = Math.max(width, thejawnCompanionNum(vw, width));
	var glassH = Math.max(height, thejawnCompanionNum(vh, height));
	var topLimit = Math.max(0, thejawnCompanionNum(limit, 0));
	var bottomBar = Math.max(0, thejawnCompanionNum(barHeight, 0));
	var maxLeft = Math.max(0, glassW - width);
	var maxTop = Math.max(topLimit, glassH - height - bottomBar);
	var left = thejawnNumClamp(thejawnCompanionNum(pos.left, maxLeft), 0, maxLeft);
	var top = thejawnNumClamp(thejawnCompanionNum(pos.top, maxTop), topLimit, maxTop);
	return { left: Math.round(left), top: Math.round(top) };
}

function thejawnNumClamp(value, low, high) {
	return value < low ? low : (value > high ? high : value);
}

/* Where he sits the first time: bottom-right, just above the taskbar. */
function thejawnCompanionDefaultPos(w, h, vw, vh, limit, barHeight) {
	var width = Math.max(0, thejawnCompanionNum(w, 72));
	var height = Math.max(0, thejawnCompanionNum(h, 86));
	return thejawnCompanionClampPos(
		{ left: thejawnCompanionNum(vw, 0) - width - 16, top: thejawnCompanionNum(vh, 0) - height - thejawnCompanionNum(barHeight, 0) - 16 },
		width, height, vw, vh, limit, barHeight);
}

/* True when a press travelled past the drag threshold, so the click that
   follows a drag is not mistaken for a tap. Euclidean, in pixels. */
function thejawnCompanionMoved(from, to, threshold) {
	var dx = thejawnCompanionNum(to && to.x, 0) - thejawnCompanionNum(from && from.x, 0);
	var dy = thejawnCompanionNum(to && to.y, 0) - thejawnCompanionNum(from && from.y, 0);
	var limit = thejawnCompanionNum(threshold, thejawnCompanionDragPixels);
	return Math.sqrt(dx * dx + dy * dy) > limit;
}

/* --- reading the room ------------------------------------------------------
   Two desktop behaviours live here, and both are pure enough to drive in a
   node sandbox: the eyes follow the pointer, and when a window covers him he
   steps aside. A spot is free when his box, grown by a small margin, touches
   no visible window. When the desktop has no free spot at all, he takes the
   quietest place: an activity grid counts pointer motion per cell (decayed
   every tick), and the least-counted cell wins, with the clearest spot inside
   it as the tie-break. */

var thejawnCompanionAvoidStep = 24;
var thejawnCompanionAvoidMargin = 8;
var thejawnCompanionActivityCols = 16;
var thejawnCompanionActivityRows = 10;
var thejawnCompanionAnnoySpeed = 1.3;   /* pixels per millisecond */
var thejawnCompanionAnnoyBurst = 8;     /* rapid samples before he snaps */
var thejawnCompanionAnnoyHoldMs = 3200;
var thejawnCompanionGazeScale = 1.4;

function thejawnCompanionBox(left, top, w, h) {
	return { left: left, top: top, right: left + w, bottom: top + h };
}

function thejawnCompanionOverlaps(a, b, margin) {
	if (!a || !b) { return false; }
	var m = Math.max(0, thejawnCompanionNum(margin, 0));
	return a.left < b.right + m && a.right > b.left - m
		&& a.top < b.bottom + m && a.bottom > b.top - m;
}

/* The gap between two boxes: 0 when they touch or overlap. */
function thejawnCompanionGap(a, b) {
	if (!a || !b) { return 0; }
	var dx = Math.max(a.left - b.right, b.left - a.right, 0);
	var dy = Math.max(a.top - b.bottom, b.top - a.bottom, 0);
	return Math.sqrt(dx * dx + dy * dy);
}

/* The activity count under a point (0 when the grid is empty). */
function thejawnCompanionActivityAt(activity, x, y, vw, vh) {
	if (!activity || !activity.values || !activity.values.length) { return 0; }
	var cols = Math.max(1, Math.round(thejawnCompanionNum(activity.cols, 1)));
	var rows = Math.max(1, Math.round(thejawnCompanionNum(activity.rows, 1)));
	var col = Math.min(cols - 1, Math.max(0, Math.floor(thejawnCompanionNum(x, 0) / Math.max(1, thejawnCompanionNum(vw, 1)) * cols)));
	var row = Math.min(rows - 1, Math.max(0, Math.floor(thejawnCompanionNum(y, 0) / Math.max(1, thejawnCompanionNum(vh, 1)) * rows)));
	var value = activity.values[row * cols + col];
	return isFinite(value) ? value : 0;
}

/* Where to stand when a window covers him. Free spots win; among them the one
   the nearest, then the most clearance, so he steps just clear of the window. With no free spot, the least-active cell wins, then clearance,
   then distance. Always inside the same glass the rest of him obeys. */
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
	var windows = o.windows || [];
	var pos = o.pos || {};
	var posLeft = thejawnCompanionNum(pos.left, vw - w);
	var posTop = thejawnCompanionNum(pos.top, vh - h - bar);
	var maxLeft = Math.max(0, vw - w);
	var maxTop = Math.max(limit, vh - h - bar);
	var bestFree = null, freeClear = -1, freeDist = Infinity;
	var bestQuiet = null, quietAct = Infinity, quietClear = -1, quietDist = Infinity;
	for (var left = 0; left <= maxLeft + 0.5; left += step) {
		for (var top = limit; top <= maxTop + 0.5; top += step) {
			var box = thejawnCompanionBox(left, top, w, h);
			var clear = Infinity, hit = false;
			for (var i = 0; i < windows.length; i++) {
				if (thejawnCompanionOverlaps(box, windows[i], margin)) { hit = true; }
				var gap = thejawnCompanionGap(box, windows[i]);
				if (gap < clear) { clear = gap; }
			}
			if (!isFinite(clear)) { clear = 0; }
			var dist = Math.sqrt((left - posLeft) * (left - posLeft) + (top - posTop) * (top - posTop));
			if (!hit && (dist < freeDist - 0.01 || (Math.abs(dist - freeDist) <= 0.01 && clear > freeClear))) {
				freeClear = clear; freeDist = dist;
				bestFree = { left: left, top: top, free: true, clearance: clear, distance: dist };
			}
			var act = thejawnCompanionActivityAt(o.activity, left + w / 2, top + h / 2, vw, vh);
			if (act < quietAct - 0.001
				|| (Math.abs(act - quietAct) <= 0.001 && clear > quietClear + 0.01)
				|| (Math.abs(act - quietAct) <= 0.001 && Math.abs(clear - quietClear) <= 0.01 && dist < quietDist)) {
				quietAct = act; quietClear = clear; quietDist = dist;
				bestQuiet = { left: left, top: top, free: false, clearance: clear, activity: act, distance: dist };
			}
		}
	}
	if (bestFree) { return bestFree; }
	if (bestQuiet) { return bestQuiet; }
	return { left: thejawnNumClamp(posLeft, 0, maxLeft), top: thejawnNumClamp(posTop, limit, maxTop), free: false };
}

/* The gaze vector from his face to a pointer, in the rig's -1..1 range. */
function thejawnCompanionGaze(rect, px, py, vw, vh) {
	rect = rect || {};
	var cx = thejawnCompanionNum(rect.left, 0) + thejawnCompanionNum(rect.width, 0) / 2;
	var cy = thejawnCompanionNum(rect.top, 0) + thejawnCompanionNum(rect.height, 0) / 2;
	var halfW = Math.max(60, thejawnCompanionNum(vw, 0) / 2);
	var halfH = Math.max(60, thejawnCompanionNum(vh, 0) / 2);
	return {
		x: thejawnNumClamp((thejawnCompanionNum(px, cx) - cx) / halfW * thejawnCompanionGazeScale, -1, 1),
		y: thejawnNumClamp((thejawnCompanionNum(py, cy) - cy) / halfH * thejawnCompanionGazeScale, -1, 1)
	};
}

/* A pointer sample fast enough to count as a shake over him. */
function thejawnCompanionIsRapid(dx, dy, dt, threshold) {
	var ms = Math.max(1, thejawnCompanionNum(dt, 1));
	var dist = Math.sqrt(thejawnCompanionNum(dx, 0) * thejawnCompanionNum(dx, 0) + thejawnCompanionNum(dy, 0) * thejawnCompanionNum(dy, 0));
	return dist > 6 && dist / ms > thejawnCompanionNum(threshold, thejawnCompanionAnnoySpeed);
}

/* His greeting, in his own voice: built from the persona record the manager
   shell ships with the panel (name, self description, agenda), the day's
   rotation through that agenda, the hour and the house mood. Deterministic
   for a fixed state — the same morning opens the same way — and the agenda
   line changes day to day, so the first words are his current doings, not a
   stock hello. Pure: a test drives it in a node sandbox. */
function thejawnGreetingLine(state) {
	state = state || {};
	var name = String(state.name || 'Jawn').replace(/^\s+|\s+$/g, '') || 'Jawn';
	var agenda = [];
	if (typeof Array !== 'undefined' && Array.isArray && Array.isArray(state.agenda)) {
		for (var i = 0; i < state.agenda.length; i++) {
			var line = String(state.agenda[i] == null ? '' : state.agenda[i]).replace(/^\s+|\s+$/g, '');
			if (line) { agenda.push(line); }
		}
	}
	var seed = thejawnCompanionNum(state.daySeed, 0);
	var doing = agenda.length ? agenda[Math.abs(Math.floor(seed)) % agenda.length]
		: String(state.selfDescription || '').replace(/^\s+|\s+$/g, '');
	var hour = thejawnCompanionNum(state.hour, 12);
	var mood = String(state.mood || 'calm').toLowerCase();
	var opener;
	if (mood === 'tired' || hour < 5) { opener = name + ' here.'; }
	else if (hour < 12) { opener = 'Morning — ' + name + ' here.'; }
	else if (hour < 18) { opener = name + ' here.'; }
	else { opener = 'Evening — ' + name + ' here.'; }
	var text = opener;
	if (doing) {
		text += ' ' + doing.charAt(0).toUpperCase() + doing.slice(1);
		if (!/[.!?]$/.test(doing)) { text += '.'; }
	}
	text += ' Drag my button onto a picture or a control and I will look at it with you.';
	return text;
}

/* How big he is drawn, chosen in Health's Guide pill (house-wide
   health/thejawn_companion_size). Heights keep the rig's 200:240 shape. */
var THEJAWN_COMPANION_SIZES = {
	small: [56, 67],
	medium: [72, 86],
	large: [96, 115],
	xl: [128, 154]
};

function thejawnCompanionSizePx(size) {
	var key = String(size || 'medium').toLowerCase();
	var dims = THEJAWN_COMPANION_SIZES[key] || THEJAWN_COMPANION_SIZES.medium;
	return { w: dims[0], h: dims[1] };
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

/* Where the bubble hangs so it never leaves the glass: centred on his face
   where it fits, nudged sideways at the edges, and below him when there is
   no headroom above. Pure: face rect and viewport in, relative left and the
   below flag out. `left` is measured from his own left edge. */
function thejawnBubblePlacement(face, vw, vh, bubbleW, bubbleH) {
	face = face || {};
	var faceLeft = thejawnCompanionNum(face.left, 0);
	var faceTop = thejawnCompanionNum(face.top, 0);
	var faceW = Math.max(0, thejawnCompanionNum(face.w, 72));
	var glassW = Math.max(0, thejawnCompanionNum(vw, faceLeft + faceW));
	var glassH = Math.max(0, thejawnCompanionNum(vh, faceTop));
	var bw = Math.max(0, thejawnCompanionNum(bubbleW, 230));
	var bh = Math.max(0, thejawnCompanionNum(bubbleH, 110));
	var margin = 8;
	var maxAbsLeft = Math.max(margin, glassW - bw - margin);
	var absLeft = thejawnNumClamp(faceLeft + faceW / 2 - bw / 2, margin, maxAbsLeft);
	var below = (faceTop - bh - 12) < margin;
	return { left: Math.round(absLeft - faceLeft), below: below };
}

/* The calendar day number the outfit rotation and the agenda rotation share. */
function thejawnDayIndex(date) {
	var d = (date instanceof Date) ? date : new Date();
	return Math.floor(Date.UTC(d.getFullYear(), d.getMonth(), d.getDate()) / 86400000);
}

function thejawnCompanionEl() {
	return $('#thejawn_companion');
}

function thejawnCompanionGlass(el) {
	var bar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
	var limit = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
	return {
		w: el.outerWidth() || 72,
		h: el.outerHeight() || 86,
		vw: $(window).width(),
		vh: $(window).height(),
		limit: limit,
		bar: bar
	};
}

function thejawnCompanionPlace(el, pos) {
	var g = thejawnCompanionGlass(el);
	var clamped = thejawnCompanionClampPos(pos, g.w, g.h, g.vw, g.vh, g.limit, g.bar);
	el.css({ left: clamped.left + 'px', top: clamped.top + 'px', right: 'auto', bottom: 'auto' });
	return clamped;
}

function thejawnCompanionRestore(el) {
	var raw = (typeof jawnosPanelSpotGet == 'function') ? jawnosPanelSpotGet('thejawn_companion') : null;
	var spot = null;
	if (raw) {
		try { spot = JSON.parse(raw); } catch (e) { spot = null; }
	}
	if (spot && typeof spot.left == 'number' && typeof spot.top == 'number') {
		return thejawnCompanionPlace(el, spot);
	}
	var g = thejawnCompanionGlass(el);
	return thejawnCompanionPlace(el, thejawnCompanionDefaultPos(g.w, g.h, g.vw, g.vh, g.limit, g.bar));
}

function thejawnCompanionSave(el) {
	if (typeof jawnosPanelSpotSet != 'function') { return; }
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (!isFinite(left) || !isFinite(top)) { return; }
	jawnosPanelSpotSet('thejawn_companion', JSON.stringify({ left: Math.round(left), top: Math.round(top) }));
}

/* Mount the face rig once. persona_face.js is core now, so this is normally
   present; without it the static SVG still shows, just still. */
function thejawnCompanionMountFace(el) {
	var svg = el.find('svg')[0];
	if (!svg) { return; }
	thejawnCompanionHomeMood = el.attr('data-mood') || svg.getAttribute('data-mood') || 'calm';
	if (typeof thejawnFaceMount != 'function') { return; }
	if (!svg.__thejawnFace) {
		/* A different coat a day, shared with the Guide pill's faces: the
		   calendar day alone decides, so every surface agrees. */
		var outfit = (typeof thejawnOutfitForDay == 'function') ? thejawnOutfitForDay(thejawnDayIndex()) : undefined;
		thejawnFaceMount(svg, { mood: thejawnCompanionHomeMood, outfit: outfit });
	}
}

function thejawnCompanionSetFaceMood(el, mood) {
	var svg = el.find('svg')[0];
	if (svg && typeof thejawnFaceSetMood == 'function') { thejawnFaceSetMood(svg, mood); }
}

/* The double-click opens the associate in conversation mode — the same
   panel the taskbar button and the window ? open, mic live and reopening
   after each answer. No second chat backend, no second voice. */
function thejawnCompanionConverse() {
	if (typeof assistantOpen != 'function') { thejawnCompanionOpen(); return; }
	var panel = assistantOpen();
	if (panel && panel.length && typeof assistantConversationOn == 'function') {
		assistantConversationOn(panel);
		if (typeof assistantConversationListen == 'function') { assistantConversationListen(panel); }
	}
}
function thejawnCompanionOpen() {
	if (typeof assistantOpen == 'function') { assistantOpen(); return; }
	if (typeof appWindowOpener == 'function') { appWindowOpener('help', Date.now(), { visible: 'yes' }); }
}

function thejawnCompanionArmDrag(el) {
	if (el.attr('data-armed') === '1') { return; }
	el.attr('data-armed', '1');
	var press = null;
	el.on('pointerdown', function (e) {
		/* The bubble's own buttons press; they never start a drag. */
		if ($(e.target).closest('.thejawn_bubble').length) { return; }
		if (e.button !== undefined && e.button !== 0) { return; }
		var box = el[0].getBoundingClientRect();
		press = {
			x: e.clientX, y: e.clientY,
			left: box.left, top: box.top,
			moved: false
		};
		thejawnCompanionMovedPx = 0;
		el.removeClass('thejawn_companion_moving');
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
			thejawnCompanionPlace(el, { left: press.left + dx, top: press.top + dy });
		}
	});
	var finish = function (e) {
		if (!press) { return; }
		var wasMoved = press.moved;
		press = null;
		el.removeClass('thejawn_companion_dragging');
		if (wasMoved) {
			thejawnCompanionSave(el);
			/* A bubble left hanging where he was dragged to may now hang
			   off the glass; re-place it at the new edge. */
			if (typeof thejawnBubblePlace == 'function') { thejawnBubblePlace(el); }
			// the click that ends a drag must not open the associate
			setTimeout(function () { thejawnCompanionMovedPx = 0; }, 0);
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
	var px = thejawnCompanionSizePx(size);
	el.attr('data-size', String(size || 'medium').toLowerCase());
	el.css({ width: px.w + 'px', height: px.h + 'px' });
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (isFinite(left) && isFinite(top)) {
		thejawnCompanionPlace(el, { left: left, top: top });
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

function thejawnBubbleEl() {
	return $('#thejawn_companion .thejawn_bubble');
}

function thejawnBubbleHide() {
	var bubble = thejawnBubbleEl();
	if (bubble.length) { bubble.attr('hidden', 'hidden'); }
}

/* Hang the bubble without leaving the glass: centred on his face where it
   fits, nudged at the edges, below him near the top. Called on show, after
   a drag and on resize; a hidden bubble has nothing to place. */
function thejawnBubblePlace(el) {
	var bubble = el.find('.thejawn_bubble');
	if (!bubble.length || bubble.attr('hidden')) { return; }
	var rect = el[0].getBoundingClientRect();
	var placed = thejawnBubblePlacement(
		{ left: rect.left, top: rect.top, w: rect.width, h: rect.height },
		$(window).width(), $(window).height(),
		bubble.outerWidth() || 230, bubble.outerHeight() || 110);
	bubble.css({ left: placed.left + 'px', transform: 'none' });
	bubble.toggleClass('thejawn_bubble_below', placed.below);
}

$(window).on('resize', function () {
	var el = thejawnCompanionEl();
	if (el.length && el.css('display') !== 'none') { thejawnBubblePlace(el); }
});

var thejawnBubbleHiddenId = '';

function thejawnBubbleShow(bubble, focusInput) {
	if (!thejawnBubbleFresh(bubble, Date.now())) { return; }
	var el = thejawnBubbleEl();
	if (!el.length) { return; }
	var id = String(bubble.id || '');
	if (!id) { return; }
	if (thejawnBubbleHiddenId === id) { return; }
	if (thejawnBubbleShownId === id && !el.attr('hidden')) { return; }
	thejawnBubbleShownId = id;
	var kind = String(bubble.kind || 'agenda');
	el.find('.thejawn_bubble_text').text(String(bubble.text || ''));
	el.attr('data-bubble-id', id);
	el.attr('data-kind', kind);
	/* Notices and local words carry no budget verdict to give. */
	var verdicts = (kind === 'rest' || kind === 'agenda');
	el.find('.thejawn_bubble_more, .thejawn_bubble_less').css('display', verdicts ? '' : 'none');
	el.removeAttr('hidden');
	thejawnBubblePlace(thejawnCompanionEl());
	/* Ready for input when he was clicked to it — a poll that merely
	   appears never steals the caret. */
	if (focusInput) { el.find('.thejawn_bubble_input').first().focus(); }
}

/* His own words, locally composed: the greeting line from the persona the
   shell shipped with the associate panel. No server id, so the verdict
   buttons stay hidden and Tell me more simply opens the conversation. */
function thejawnBubbleShowLocal(text, focusInput) {
	var el = thejawnBubbleEl();
	if (!el.length) { return; }
	thejawnBubbleShownId = '';
	thejawnBubbleHiddenId = '';
	el.find('.thejawn_bubble_text').text(String(text || ''));
	el.attr('data-bubble-id', '');
	el.attr('data-kind', 'local');
	el.find('.thejawn_bubble_more, .thejawn_bubble_less').css('display', 'none');
	el.removeAttr('hidden');
	thejawnBubblePlace(thejawnCompanionEl());
	if (focusInput) { el.find('.thejawn_bubble_input').first().focus(); }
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

/* A click toggles the bubble: a fresh server bubble when there is one,
   his greeting bubble otherwise. Hiding by click is remembered for this
   screen, so the next poll does not resurrect it. */
function thejawnBubbleToggle() {
	var el = thejawnBubbleEl();
	if (el.length && !el.attr('hidden')) {
		thejawnBubbleHiddenId = thejawnBubbleShownId;
		if (thejawnPendingNotice && thejawnPendingNotice.id === thejawnBubbleShownId) { thejawnPendingNotice = null; }
		thejawnBubbleHide();
		return;
	}
	$.ajax({
		url: '/manager/thejawn/bubble',
		type: 'GET',
		dataType: 'json',
		success: function (r) {
			if (r && r.bubble) { thejawnBubbleShow(r.bubble, true); }
			else { thejawnBubbleShowLocal(thejawnGreetingLine(thejawnCompanionPersonaState()), true); }
		},
		error: function () {
			thejawnBubbleShowLocal(thejawnGreetingLine(thejawnCompanionPersonaState()), true);
		}
	});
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

function thejawnBubblePoll() {
	$.ajax({
		url: '/manager/thejawn/bubble',
		type: 'GET',
		dataType: 'json',
		success: function (r) {
			if (r && r.bubble) {
				thejawnBubbleMaybeSpeak(r.bubble);
				thejawnBubbleShow(r.bubble);
			}
			else { thejawnBubbleHide(); thejawnBubbleShownId = ''; }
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

function thejawnBubbleStop() {
	if (thejawnBubbleTimer) { clearTimeout(thejawnBubbleTimer); thejawnBubbleTimer = null; }
	if (thejawnPresenceOn) {
		thejawnPresenceOn = false;
		$.ajax({ url: '/manager/thejawn/presence', type: 'POST', dataType: 'json', data: { on: '0' } });
	}
	thejawnBubbleHide();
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
			thejawnBubbleHide();
			thejawnBubbleShownId = '';
		}
	});
	return req;
}

/* Send what was typed in the bubble, the way the opened guide would: the
   associate panel opens and the words go as its next turn. The open icon
   just opens that panel, caret ready, for whatever comes next. */
function thejawnBubbleSend(text) {
	var said = $.trim(String(text || ''));
	if (!said) { return; }
	/* The words are sent; the bubble's own input goes blank with them, so
	   the next bubble does not reopen on what was just said. */
	thejawnBubbleEl().find('.thejawn_bubble_input').val('');
	thejawnBubbleAck('seen');
	thejawnBubbleHide();
	thejawnBubbleShownId = '';
	if (typeof assistantOpen != 'function') { thejawnCompanionOpen(); return; }
	var panel = assistantOpen();
	if (panel && panel.length && typeof assistantAsk == 'function') {
		panel.find('.assistant_question').first().val(said);
		if (typeof assistantGrowInput == 'function') { assistantGrowInput(panel.find('.assistant_question').first()); }
		assistantAsk(panel);
	}
}

function thejawnBubbleOpen() {
	thejawnBubbleAck('seen');
	thejawnBubbleHide();
	thejawnBubbleShownId = '';
	thejawnCompanionOpen();
}

$(document).on('click', '.thejawn_bubble_open', function (e) {
	e.stopPropagation();
	thejawnBubbleOpen();
});

$(document).on('keydown', '.thejawn_bubble_input', function (e) {
	if (e.key === 'Enter' || e.which === 13) {
		e.preventDefault();
		e.stopPropagation();
		thejawnBubbleSend($(this).val());
	}
	else if (e.key === 'Escape' || e.which === 27) {
		e.stopPropagation();
		thejawnBubbleHide();
	}
});
$(document).on('click', '.thejawn_bubble_more', function (e) {
	e.stopPropagation();
	thejawnBubbleAck('accept');
});
$(document).on('click', '.thejawn_bubble_less', function (e) {
	e.stopPropagation();
	thejawnBubbleAck('dismiss');
});
$(document).on('click', '.thejawn_bubble_close', function (e) {
	e.stopPropagation();
	/* A local greeting bubble has no server row to settle. */
	if (!thejawnBubbleShownId) { thejawnBubbleHide(); return; }
	thejawnBubbleAck('seen');
});

/* --- the living desktop ----------------------------------------------------
   The pointer aim, the annoyed burst and the window-avoidance poll. These
   touch the DOM, so the pure helpers above carry the decisions and this block
   only reads boxes, writes the mood and moves him. */

var thejawnCompanionActivity = { cols: thejawnCompanionActivityCols, rows: thejawnCompanionActivityRows, values: [] };
var thejawnCompanionAvoidTimer = null;
var thejawnCompanionPointer = null;
var thejawnCompanionJitter = 0;
var thejawnCompanionAnnoyedUntil = 0;
var thejawnCompanionAnnoyTimer = null;
var thejawnCompanionLastAnnoy = 0;

function thejawnCompanionActivityReset() {
	var n = thejawnCompanionActivityCols * thejawnCompanionActivityRows;
	thejawnCompanionActivity = { cols: thejawnCompanionActivityCols, rows: thejawnCompanionActivityRows, values: [] };
	for (var i = 0; i < n; i++) { thejawnCompanionActivity.values.push(0); }
}

function thejawnCompanionViewport() {
	var w = (typeof window !== 'undefined' && window.innerWidth) ? window.innerWidth : $(window).width();
	var h = (typeof window !== 'undefined' && window.innerHeight) ? window.innerHeight : $(window).height();
	return { w: Math.max(1, w), h: Math.max(1, h) };
}

function thejawnCompanionActivityBump(x, y) {
	var a = thejawnCompanionActivity;
	if (!a.values.length) { thejawnCompanionActivityReset(); a = thejawnCompanionActivity; }
	var v = thejawnCompanionViewport();
	var col = Math.min(a.cols - 1, Math.max(0, Math.floor(x / v.w * a.cols)));
	var row = Math.min(a.rows - 1, Math.max(0, Math.floor(y / v.h * a.rows)));
	var i = row * a.cols + col;
	a.values[i] = Math.min(100, (a.values[i] || 0) + 1);
}

function thejawnCompanionActivityDecay() {
	var values = thejawnCompanionActivity.values;
	for (var i = 0; i < values.length; i++) { if (values[i] > 0) { values[i] *= 0.92; } }
}

/* Visible windows as viewport boxes. `.wind` is the shell's window class. */
function thejawnCompanionWindows() {
	var out = [];
	var v = thejawnCompanionViewport();
	var nodes = (typeof document !== 'undefined' && document.querySelectorAll) ? document.querySelectorAll('.wind') : [];
	for (var i = 0; i < nodes.length; i++) {
		var n = nodes[i];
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

/* If a visible window covers him, step to the best free spot (or the quietest
   when the desktop is full). Returns true when he moved. */
function thejawnCompanionAvoid() {
	var el = thejawnCompanionEl();
	if (!el.length || !el[0] || el[0].style.display === 'none') { return false; }
	if (el.hasClass('thejawn_companion_dragging')) { return false; }
	var rect = el[0].getBoundingClientRect ? el[0].getBoundingClientRect() : null;
	if (!rect || rect.width < 2 || rect.height < 2) { return false; }
	var windows = thejawnCompanionWindows();
	var me = { left: rect.left, top: rect.top, right: rect.right, bottom: rect.bottom };
	var covered = false;
	for (var i = 0; i < windows.length; i++) {
		if (thejawnCompanionOverlaps(me, windows[i], thejawnCompanionAvoidMargin)) { covered = true; break; }
	}
	if (!covered) { return false; }
	var g = thejawnCompanionGlass(el);
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	var spot = thejawnCompanionAvoidSpot({
		pos: { left: isFinite(left) ? left : g.vw - g.w - 16, top: isFinite(top) ? top : g.vh - g.h - g.bar - 16 },
		w: g.w, h: g.h, vw: g.vw, vh: g.vh, limit: g.limit, bar: g.bar,
		windows: windows, activity: thejawnCompanionActivity
	});
	if (!spot) { return false; }
	el.addClass('thejawn_companion_moving');
	thejawnCompanionPlace(el, spot);
	thejawnCompanionSave(el);
	if (typeof thejawnBubblePlace == 'function') { thejawnBubblePlace(el); }
	setTimeout(function () { el.removeClass('thejawn_companion_moving'); }, 340);
	return true;
}

function thejawnCompanionAvoidTick() {
	thejawnCompanionActivityDecay();
	thejawnCompanionAvoid();
}

function thejawnCompanionAvoidStart() {
	thejawnCompanionActivityReset();
	if (thejawnCompanionAvoidTimer) { return; }
	thejawnCompanionAvoidTimer = setInterval(thejawnCompanionAvoidTick, 300);
}

function thejawnCompanionAvoidStop() {
	if (thejawnCompanionAvoidTimer) { clearInterval(thejawnCompanionAvoidTimer); thejawnCompanionAvoidTimer = null; }
}

function thejawnCompanionAnnoy(el) {
	var now = Date.now();
	if (now < thejawnCompanionAnnoyedUntil || now - thejawnCompanionLastAnnoy < 2500) { return; }
	thejawnCompanionLastAnnoy = now;
	thejawnCompanionAnnoyedUntil = now + thejawnCompanionAnnoyHoldMs;
	thejawnCompanionJitter = 0;
	thejawnCompanionSetFaceMood(el, 'annoyed');
	if (typeof thejawnBubbleShowLocal == 'function') {
		var bubble = thejawnBubbleEl();
		if (!bubble.length || bubble.is('[hidden]')) {
			var line = (typeof jawnosT == 'function') ? jawnosT('Hey — easy with the pointer.') : 'Hey — easy with the pointer.';
			thejawnBubbleShowLocal(line);
			setTimeout(function () { if (!thejawnBubbleShownId) { thejawnBubbleHide(); } }, 2200);
		}
	}
	clearTimeout(thejawnCompanionAnnoyTimer);
	thejawnCompanionAnnoyTimer = setTimeout(function () {
		thejawnCompanionAnnoyedUntil = 0;
		thejawnCompanionSetFaceMood(thejawnCompanionEl(), thejawnCompanionHomeMood);
	}, thejawnCompanionAnnoyHoldMs);
}

/* One pointer sample: bump the activity cell, aim the eyes, and count a shake
   over him. */
function thejawnCompanionTrackPointer(e) {
	var el = thejawnCompanionEl();
	if (!el.length || !el[0] || el[0].style.display === 'none') { return; }
	var x = thejawnCompanionNum(e && e.clientX, 0);
	var y = thejawnCompanionNum(e && e.clientY, 0);
	thejawnCompanionActivityBump(x, y);
	var rect = el[0].getBoundingClientRect ? el[0].getBoundingClientRect() : null;
	if (!rect) { return; }
	var svg = el[0].querySelector ? el[0].querySelector('svg') : null;
	var state = svg && svg.__thejawnFace;
	if (state) {
		var v = thejawnCompanionViewport();
		state.opts = state.opts || {};
		state.opts.gaze = thejawnCompanionGaze(rect, x, y, v.w, v.h);
	}
	var now = (e && typeof e.timeStamp === 'number' && e.timeStamp) ? e.timeStamp : Date.now();
	var inside = x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom;
	var last = thejawnCompanionPointer;
	thejawnCompanionPointer = { x: x, y: y, t: now, inside: inside };
	if (!inside || !last || !last.inside) { return; }
	if (thejawnCompanionIsRapid(x - last.x, y - last.y, now - last.t, thejawnCompanionAnnoySpeed)) {
		thejawnCompanionJitter++;
		if (thejawnCompanionJitter >= thejawnCompanionAnnoyBurst) { thejawnCompanionAnnoy(el); }
	} else if (thejawnCompanionJitter > 0) {
		thejawnCompanionJitter--;
	}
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
		thejawnCompanionRestore(el);
		thejawnBubbleStart();
		thejawnCompanionAvoidStart();
		thejawnCompanionAvoid();
	} else {
		thejawnCompanionAvoidStop();
		thejawnBubbleStop();
		var svg = el.find('svg')[0];
		if (svg && svg.__thejawnFace && svg.__thejawnFace.stop) { svg.__thejawnFace.stop(); }
		el.css('display', 'none');
	}
}

$(function () {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	if (el.attr('data-on') === 'on') { thejawnCompanionSet(true); }
});

/* One click is his bubble; a second click inside the beat is the chat.
   The wait mirrors the associate button's own single/double disambiguation
   in manager.js, so a double-click never flashes the bubble first. */
var thejawnCompanionClickTimer = null;

$(document).on('click', '#thejawn_companion', function (e) {
	/* A bubble button already handled its own press. */
	if ($(e.target).closest('.thejawn_bubble').length) { return; }
	if (thejawnCompanionMovedPx > thejawnCompanionDragPixels) { return; }
	clearTimeout(thejawnCompanionClickTimer);
	thejawnCompanionClickTimer = setTimeout(function () {
		thejawnCompanionClickTimer = null;
		thejawnBubbleToggle();
	}, 260);
});

$(document).on('dblclick', '#thejawn_companion', function (e) {
	if ($(e.target).closest('.thejawn_bubble').length) { return; }
	if (thejawnCompanionMovedPx > thejawnCompanionDragPixels) { return; }
	if (thejawnCompanionClickTimer) {
		clearTimeout(thejawnCompanionClickTimer);
		thejawnCompanionClickTimer = null;
	}
	thejawnBubbleHide();
	thejawnCompanionConverse();
});

$(document).on('keydown', '#thejawn_companion', function (e) {
	/* Enter/Space on a bubble button is that button's press, not his. */
	if ($(e.target).closest('.thejawn_bubble').length) { return; }
	if (e.key === 'Enter' || e.key === ' ' || e.which === 13 || e.which === 32) {
		e.preventDefault();
		thejawnBubbleToggle();
	}
});

/* He notices you: a hover lifts him to curious, leaving settles him back to
   whatever mood the house mood named. Reduced motion is the rig's affair. */
$(document).on('mouseenter', '#thejawn_companion', function () {
	if (Date.now() < thejawnCompanionAnnoyedUntil) { return; }
	thejawnCompanionSetFaceMood($(this), 'curious');
});
$(document).on('mouseleave', '#thejawn_companion', function () {
	if (Date.now() < thejawnCompanionAnnoyedUntil) { return; }
	thejawnCompanionSetFaceMood($(this), thejawnCompanionHomeMood);
});

/* The eyes follow the pointer anywhere on the desktop, and a shake over him is
   counted here. One listener, armed once with the module. */
$(document).on('pointermove', function (e) { thejawnCompanionTrackPointer(e); });
$(window).on('resize', function () {
	var el = thejawnCompanionEl();
	if (!el.length) { return; }
	var left = parseFloat(el.css('left')), top = parseFloat(el.css('top'));
	if (isFinite(left) && isFinite(top)) { thejawnCompanionPlace(el, { left: left, top: top }); }
	thejawnCompanionAvoid();
});

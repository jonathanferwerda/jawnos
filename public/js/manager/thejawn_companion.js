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
	} else {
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
	thejawnCompanionSetFaceMood($(this), 'curious');
});
$(document).on('mouseleave', '#thejawn_companion', function () {
	thejawnCompanionSetFaceMood($(this), thejawnCompanionHomeMood);
});

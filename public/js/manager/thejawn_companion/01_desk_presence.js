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


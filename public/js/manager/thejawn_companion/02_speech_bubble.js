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
var thejawnCompanionObstacleSkipSelector = '.wind, .assistant_view, #start_menu, #thejawn_companion, .thejawn_bubble, .thejawn_companion_menu';

/* The windows, the start menu and his own face are covered as whole boxes by
   thejawnCompanionWindows; every node inside them was matched and then thrown
   away. On a page holding the Claims board (thousands of nodes) that scan was
   most of the once-a-second avoidance tick. Collect the DOM roots outside
   those subtrees and query only them. */
function thejawnCompanionObstacleRoots() {
	var out = [];
	if (typeof document === 'undefined' || !document.body || !document.body.children) { return out; }
	var walk = function (parent) {
		var kids = parent.children;
		for (var i = 0; i < kids.length; i++) {
			var kid = kids[i];
			if (!kid || !kid.matches) { continue; }
			if (kid.matches(thejawnCompanionObstacleSkipSelector)) { continue; }
			if (kid.querySelector && kid.querySelector('.wind, .assistant_view')) { walk(kid); continue; }
			out.push(kid);
		}
	};
	walk(document.body);
	return out;
}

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
	if (!force && now - thejawnCompanionObstaclesCache.at < 1500) {
		return thejawnCompanionObstaclesCache;
	}
	var controls = [], soft = [];
	if (typeof document !== 'undefined' && document.querySelectorAll) {
		var v = thejawnCompanionViewport();
		var selector = thejawnCompanionClickSelector + ', ' + thejawnCompanionInputSelector + ', ' + thejawnCompanionSoftSelector;
		var nodes = [];
		var roots = thejawnCompanionObstacleRoots();
		for (var ri = 0; ri < roots.length; ri++) {
			var root = roots[ri];
			if (root.matches && root.matches(selector)) { nodes.push(root); }
			var found = root.querySelectorAll ? root.querySelectorAll(selector) : [];
			for (var ni = 0; ni < found.length; ni++) { nodes.push(found[ni]); }
		}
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
			if (thejawnCompanionOverlaps(me, controls[i], thejawnCompanionControlMargin)) { blocked = true; break; }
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
		   second, then third, then staying out of the way. The pin itself is
		   never deleted here: a covered pin is simply not free yet, and the
		   ranking bringing him back (HomeTarget checks the pin first) is
		   what returns him to #1 once it clears. Only a new drop, a tickle
		   or the keyboard dodge replaces a pin. */
		var plan = thejawnCompanionHomeTarget(thejawnCompanionManualSpot, thejawnCompanionAreas, geometry);
		if (plan.manual) {
			thejawnCompanionManualSpot = { left: plan.manual.left, top: plan.manual.top };
		}
		var target = plan.spot;
		var moveReason = plan.manual ? 'manual-home' : 'home';
		/* The person's own drop holds, even when it covers text or a picture.
		   A ranked home that only covers text is still home: taking it beats
		   staying parked on whatever grid cell an escape chose, so a soft
		   target is never dropped here. The soft-cover branch below only
		   steps him off text when he is standing on it somewhere that is
		   not home itself. */
		var manualHold = !!plan.manual;
		var atTarget = !!(target && isFinite(left) && isFinite(top)
			&& Math.abs(target.left - left) < 2 && Math.abs(target.top - top) < 2);
		if (!manualHold && softCovered && !atTarget && (!target || target.soft)) {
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
	/* A window or a control over his pin pushes him off it for now, but the
	   pin survives as the manual spot (saved with every move): HomeTarget
	   checks it first on every tick, so he comes straight back to #1 the
	   moment the covering window or control is gone, however long that
	   takes. Deleting it here was what left him parked on escape cells. */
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
	if (typeof document !== 'undefined' && document.hidden) { return; }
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


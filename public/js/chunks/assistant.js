/* [[js-split]]
   assistant.js is part 1 of the Guide's associate, now a swappable classic
   chunk. The rest live in assistant/ in name order:
     01_conversation.js - the associate as a conversationalist: converse, ask,
                          end, spawn, initializer
   /js/manager/app.js concatenates the index and these parts. The chunk has no
   top-level side effects: it only declares its functions and state, then
   registers a factory whose mount() binds every handler through the host's
   tracked ctx. A chunks refresh can therefore tear the old instance down and
   run the new script without doubling a handler.
   [[/js-split]] */

// ---- the associate's globals ------------------------------------------------
// These are shared with core code the way they always were: agents.js reads the
// drag flag and the click timer, and owns the restore counter it increments
// around a reload's panel pass.
var jawnos_assistant_dragging = false;
var jawnos_assistant_extra = 0;
var jawnos_assistant_last = null;
// The fallback band for a page without the window order (a bare harness); the
// live desk raises a free associate through top_level_now instead.
var jawnos_assistant_top = 990000;
var jawnos_assistant_click_timer = null;
// The tracked context mount() installs. Timers a turn starts go through it, so
// a swap or a teardown clears them instead of leaving one firing on old DOM.
var jawnos_assistant_ctx = null;

function assistantTimeout(fn, ms) {
	if (jawnos_assistant_ctx && typeof jawnos_assistant_ctx.timeout === 'function') {
		return jawnos_assistant_ctx.timeout(fn, ms);
	}
	return setTimeout(fn, ms);
}

function assistantSpeakWanted() {
	return $('.assistant_speak').length && $('.assistant_speak').first().is(':checked');
}

// Which response type an action's spoken line belongs to. Answers and
// information speak by default; action confirmations (music, windows and
// screen changes, app writes) are silent unless the person ticks Actions in
// the associate's Response types. The server route checks the same setting.
var assistantSpeakReadVerbs = /^(?:say|help|find|lookup|weather|history|person|place|note|task|measure|agenda|recall|travel|records|media|brief|capabilities|translate_languages|data|inventory_query|warehouse_query|budget_query|accounting_query|market_query|email_query|gallery_query|news_query|store_query|office_query|music_query|people_query|travel_query|appointments_query|studio_query|synth_query|phone_query|chat_query|embedded_query|folders_query|network_query|health_query|security_query|sound_query|notifications_query|stage_query|ide_query|power_query|clock_query|workspace_query|screen_context|house_environment|where_when|funnel)$/;
var assistantSpeakActionVerbs = /^(?:done|play_music|open_app|close_app|close_windows|window|video|open_gallery|show_place|translate|translate_page|page|remote|volume|generate|create|remind|update|delete|promote|discard|undo|stop|schedule|program|accessibility_action|request_tool|app_host|alias|unalias|remember_rule|forget_rule|feel)$/;

function assistantSpeechKindForAction(a, result) {
	a = a || {};
	result = result || {};
	if (result.error || result.ok === false) { return 'error'; }
	if (result.staged || result.confirm) { return 'question'; }
	var action = String(a.action || '').toLowerCase();
	if (action === 'ask') { return 'question'; }
	if (action === 'app') {
		return (result.action_kind === 'read') ? 'answer' : 'action';
	}
	if (assistantSpeakReadVerbs.test(action)) { return 'answer'; }
	if (assistantSpeakActionVerbs.test(action)) { return 'action'; }
	return 'answer';
}

function assistantSpeak(text, kind) {
	text = $.trim(text == null ? '' : String(text));
	if (!text || /^\{/.test(text) || !assistantSpeakWanted()) { return null; }
	kind = String(kind || 'answer').toLowerCase();
	if (!/^(?:answer|action|question|error)$/.test(kind)) { kind = 'answer'; }
	// the words go to the house voice in a fork of its own; the request comes
	// back with an estimate of how long they take to say, so a conversation can
	// hold its mic until the voice has stopped
	var spoken = $.post('/manager/assistant/say', { text: text.slice(0, 800), kind: kind });
	// The same estimate drives the Guide's mouth: persona_face.js turns every
	// mounted rig's speaking mouth on for that long (the server's ceiling, so
	// the lips are still moving over the tail rather than stopping early).
	if (spoken && spoken.done) {
		spoken.done(function (r) {
			if (!r || !r.ok) { return; }
			if (typeof thejawnFaceAnnounceSpeaking === 'function') {
				thejawnFaceAnnounceSpeaking(true, parseFloat(r.seconds) || 0, text);
			}
		});
	}
	return spoken;
}

function assistantConfirmRequired() {
	var box = $('.assistant_confirm');
	if (box.length) { return box.is(':checked'); }
	return true;
}
function assistantConfirmDeleteRequired() {
	var box = $('.assistant_confirm_delete');
	if (box.length) { return box.is(':checked'); }
	return true;
}

// ---- the associate's staged list ----------------------------------------------
// The configure menu's Staged entry swaps the chat for what the Guide is holding
// (staged_appointments, status pending). Each row approves (promote) or deletes
// (discard) its proposal. The chat itself is only hidden, never rebuilt: going
// back finds the conversation exactly as it was left.

function assistantStagedRefreshCount(panel) {
	var at = panel.find('.assistant_staged_count');
	if (!at.length) { return; }
	$.get('/manager/help/staged', function (r) {
		var n = (r && r.staged) ? r.staged.length : 0;
		at.text(n ? ' (' + n + ')' : '');
	});
}

function assistantStagedShow(panel) {
	panel.find('.assistant_chat_log, .assistant_input_row').hide();
	panel.find('.assistant_staged_panel').css('display', 'flex');
	assistantStagedLoad(panel);
}

function assistantStagedHide(panel) {
	panel.find('.assistant_staged_panel').hide();
	panel.find('.assistant_chat_log, .assistant_input_row').show();
}

function assistantStagedWhen(row) {
	var ts = parseInt(row.timestamp, 10);
	if (!ts || isNaN(ts)) { return row.staged_time || ''; }
	var d = new Date(ts);
	return d.toLocaleDateString() + ' ' + d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' });
}

// A stored duration is a negative accrual in ms (a start/stop pair writes
// start - stop); show the length it stands for rather than the raw sign.
function assistantStagedDuration(ms) {
	var n = Math.abs(parseInt(ms, 10)) || 0;
	if (!n) { return ''; }
	var mins = Math.round(n / 60000);
	if (mins < 60) { return mins + ' min'; }
	var h = Math.floor(mins / 60), m = mins % 60;
	return h + 'h' + (m ? (' ' + m + 'm') : '');
}

function assistantStagedLoad(panel) {
	var list = panel.find('.assistant_staged_list');
	if (!list.length) { return; }
	list.text('…');
	$.get('/manager/help/staged', function (r) {
		assistantStagedRender(panel, (r && r.staged) || []);
	}).fail(function () { list.text('I could not read the staged list.'); });
}

function assistantStagedRender(panel, rows) {
	var list = panel.find('.assistant_staged_list');
	list.empty();
	panel.find('.assistant_staged_count').text(rows.length ? ' (' + rows.length + ')' : '');
	if (!rows.length) {
		list.append($('<div style="font-size:12px;opacity:.7;padding:6px 2px;"></div>').text('Nothing is staged.'));
		return;
	}
	rows.forEach(function (row) {
		var item = $('<div class="assistant_staged_row" style="display:flex;align-items:center;gap:6px;padding:7px 2px;border-bottom:1px solid var(--line);"></div>')
			.attr('uuid', row.uuid)
			.attr('staged_title', row.title || row.app || '');
		var text = $('<div style="flex:1;min-width:0;overflow-wrap:break-word;"></div>');
		var kind = row.kind || 'create';
		var prefix = kind === 'update' ? 'Change: ' : (kind === 'delete' ? 'Delete: ' : '');
		text.append($('<div></div>').text(prefix + (row.title || '(an appointment)')));
		var meta = (kind === 'update' ? 'change — ' : (kind === 'delete' ? 'delete — ' : '')) + assistantStagedWhen(row) + (row.app ? ' — ' + row.app : '');
		if (kind === 'create' && row.type && row.type !== 'usual') { meta += ' · ' + row.type; }
		var lasted = assistantStagedDuration(row.duration);
		if (lasted) { meta += ' · lasts ' + lasted; }
		text.append($('<div class="chat_meta"></div>').text(meta));
		var trash = $.trim(panel.find('.assistant_trash_icon').text()) || '/icons/trash.png';
		var approve = '<span class="assistant_staged_approve hover" hint="Approve and save this staged appointment" title="Save it" style="cursor:var(--jawnos-cursor-pointer, pointer);font-size:15px;opacity:.75;">👍</span>';
		var del = '<img class="tiny_thumb assistant_staged_delete hover" hint="Delete this staged appointment" title="Delete it" style="cursor:var(--jawnos-cursor-pointer, pointer);padding:2px;" src="' + trash + '">';
		item.append(text).append(approve).append(del);
		list.append(item);
	});
}

// Which panel a bubble, a drop or the taskbar button aims at: the one it was
// asked from, the last one touched, or the first (the taskbar's own). A spawned
// panel is removed when it closes, so a last reference to it is detached: skip
// that and fall back to the panel the layout still owns.
function assistantPanel(el) {
	if (el && $(el).closest('.assistant_view').length) { return $(el).closest('.assistant_view'); }
	if (jawnos_assistant_last && jawnos_assistant_last.length && document.documentElement.contains(jawnos_assistant_last[0])) { return jawnos_assistant_last; }
	return $('.assistant_view').first();
}
function assistantConversation(panel) { return panel.attr('conversation') || 'thejawn_bubble'; }
// The character a shared ambient thread belongs to: the one the bubble handed
// this panel, else the companion on the glass. The server falls back to the
// house choice only when neither is known.
function assistantGuideCharacter(panel) {
	var character = (panel && panel.data) ? String(panel.data('guide_character') || '') : '';
	if (!character && typeof thejawnCompanionCharacterId === 'function') {
		character = String(thejawnCompanionCharacterId() || '');
	}
	return character;
}
// The Back to bubble control belongs to the shared bubble conversation only:
// other associates open their own threads and have nowhere to bubble back to.
function assistantToBubbleSync(panel) {
	panel = (panel && panel.jquery) ? panel : $(panel);
	if (!panel || !panel.length) { return; }
	var btn = panel.find('.assistant_to_bubble').first();
	if (!btn.length) { return; }
	if (String(panel.attr('conversation') || '') === 'thejawn_bubble') { btn.show(); }
	else { btn.hide(); }
}
function assistantThread(panel) {
	if (!panel.data('thread')) { panel.data('thread', []); }
	return panel.data('thread');
}
// The server gets a bounded working window, not the whole thread: the last
// twelve USER exchanges and everything after them, grouped so a user turn is
// never split from the assistant/tool lines that answered it. Older turns stay
// in the server's guide_turn archive and are recalled only when the newest line
// asks for them. The UI keeps (and saves) the full thread.
function assistantTranscriptWindow(panel, n) {
	n = n || 12;
	var thread = assistantThread(panel) || [];
	var out = [];
	var users = 0;
	for (var i = thread.length - 1; i >= 0; i--) {
		var m = thread[i] || {};
		if ((m.role || '') === 'user') {
			users++;
			if (users > n) { break; }
		}
		out.unshift(m);
	}
	return out;
}
function assistantLog(panel) { return panel.find('.assistant_chat_log'); }

// Every turn meant to be remembered goes through here, so the thread is saved
// (debounced) as it grows and the agents list can name, list and re-open it.
function assistantRemember(panel, role, content) {
	assistantThread(panel).push({ role: role, content: content });
	clearTimeout(panel.data('save_timer'));
	panel.data('save_timer', assistantTimeout(function () { assistantThreadSave(panel); }, 900));
}

function assistantThreadSave(panel) {
	// a debounce that outlived its thread sends nothing: an empty save must never
	// wipe what the server remembers (a guard there holds the same line)
	if (!assistantThread(panel).length) { return; }
	$.ajax({
		url: '/manager/agents/save',
		type: 'POST',
		dataType: 'json',
		data: { kind: 'guide', name: assistantConversation(panel), transcript: JSON.stringify(assistantThread(panel)) },
		success: function (r) {
			if (r && r.title) { panel.data('title', r.title); assistantTitleShow(panel); }
		}
	});
}

// A reload can arrive (an update) inside the save debounce: flush whatever is
// still owed as the page goes, or the last turn would be lost from the history.
function assistantThreadFlush() {
	$('.assistant_view').each(function () {
		var panel = $(this);
		clearTimeout(panel.data('save_timer'));
		if (!assistantThread(panel).length) { return; }
		try {
			$.ajax({
				url: '/manager/agents/save',
				type: 'POST',
				async: false,
				dataType: 'json',
				data: { kind: 'guide', name: assistantConversation(panel), transcript: JSON.stringify(assistantThread(panel)) }
			});
		} catch (e) { /* the page is going; a lost save is better than a stuck one */ }
	});
}


function assistantTitleShow(panel) {
	var t = panel.data('title');
	if (t) { panel.find('.assistant_title').text(t); }
}

function assistantChatWho(panel, role) {
	if (role !== 'user' && role !== 'guide') { return ''; }
	var p = (panel && panel.jquery && panel.length) ? panel : $('.assistant_view').first();
	var raw = '';
	if (role === 'user') {
		raw = p.find('.assistant_person_name').first().text()
			|| p.attr('data-speaker-name') || '';
	}
	else {
		raw = p.find('.thejawn_persona_name').first().text()
			|| p.find('.assistant_speaker_name').first().text()
			|| p.attr('data-character-name') || 'Jawn';
	}
	return $.trim(String(raw || ''));
}

function assistantChatNameHtml(who) {
	who = $.trim(String(who || ''));
	if (!who) { return ''; }
	return '<span class="chat_name" style="display:block;font-size:11px;font-weight:600;opacity:.65;margin-bottom:2px;">'
		+ $('<div>').text(who).html() + '</span>';
}

function assistantChatAdd(panel, role, text) {
	var log = assistantLog(panel);
	if (!log.length) { return $(); }
	var safe = $('<div>').text(text == null ? '' : String(text)).html().replace(/\n/g, '<br>');
	if (role === 'step') {
		log.append($('<div style="text-align:center;margin:5px 0;"><span class="chat_step">' + safe + '</span></div>'));
	}
	else {
		var mine = (role === 'user');
		var label = assistantChatNameHtml(assistantChatWho(panel, role));
		var bubble = '<span class="chat_bubble" style="display:inline-block;max-width:84%;overflow-wrap:break-word;border-radius:10px;padding:6px 10px;'
			+ (mine ? 'background:var(--chat-bubble-me);' : 'background:var(--chat-bubble-them);') + '">' + label + safe + '</span>';
		log.append($('<div style="display:flex;margin:4px 0;' + (mine ? 'justify-content:flex-end;' : 'justify-content:flex-start;') + '">' + bubble + '</div>'));
	}
	log.scrollTop(log[0].scrollHeight);
	return log.children().last();
}

// A guide answer in the associate, with the same good/or-not pair the Help
// window keeps under its replies. The bar carries the question, the answer and
// the server's turn uuid, so a thumbs press names the exact guide_turn row; a
// page answer with no server turn still sends the question and answer, which
// the feedback route records as a legacy row.
function assistantGuideAnswer(panel, text, turn, question) {
	assistantChatAdd(panel, 'guide', text);
	var log = assistantLog(panel);
	if (!log.length) { return; }
	var q = (question == null) ? '' : String(question);
	var bar = $('<div class="assistant_thumbs" style="display:flex;gap:8px;justify-content:flex-start;margin:-2px 0 8px 4px;">'
		+ '<span class="assistant_rate" style="opacity:.5;font-size:12px;align-self:center;">' + ((typeof jawnosT === 'function') ? jawnosT('Rate this') : 'Rate this') + '</span>'
		+ '<span class="hover assistant_vote" style="cursor:var(--jawnos-cursor-pointer, pointer);opacity:.55;font-size:13px;" hint="This answer was good">👍</span>'
		+ '<span class="hover assistant_vote" style="cursor:var(--jawnos-cursor-pointer, pointer);opacity:.55;font-size:13px;" hint="This answer was not good">👎</span></div>');
	bar.find('.assistant_vote').first().attr('verdict', 'good');
	bar.find('.assistant_vote').last().attr('verdict', 'bad');
	bar.attr('data-turn', turn || '').attr('data-question', q).attr('data-answer', (text == null) ? '' : String(text));
	log.append(bar);
	log.scrollTop(log[0].scrollHeight);
}


// An assistant bubble whose inner .assistant_content the server streams into.
function assistantAnswerBubble(panel) {
	var log = assistantLog(panel);
	if (!log.length) { return $(); }
	var label = assistantChatNameHtml(assistantChatWho(panel, 'guide'));
	var el = $('<div style="display:flex;margin:4px 0;justify-content:flex-start;">'
		+ '<span class="chat_bubble" style="display:inline-block;max-width:84%;overflow-wrap:break-word;border-radius:10px;padding:6px 10px;background:var(--chat-bubble-them);">'
		+ label + '<span class="assistant_content" style="opacity:.7;">…</span></span></div>');
	log.append(el);
	log.scrollTop(log[0].scrollHeight);
	return el.find('.assistant_content');
}

// The associate's composer is one line until a question needs more: it grows
// as the text wraps, up to five lines, then scrolls. The log above ends where
// the row begins, so a grown composer never covers a reply.
function assistantGrowInput(input) {
	var box = (input && input.jquery) ? input : $(input);
	if (!box.length) { return; }
	var el = box[0];
	var cs = window.getComputedStyle ? window.getComputedStyle(el) : null;
	var line = cs ? parseFloat(cs.lineHeight) : 0;
	if (!line || isNaN(line)) { line = ((cs && parseFloat(cs.fontSize)) || 13) * 1.35; }
	var pad = cs ? (parseFloat(cs.paddingTop) || 0) + (parseFloat(cs.paddingBottom) || 0) : 12;
	var border = cs ? (parseFloat(cs.borderTopWidth) || 0) + (parseFloat(cs.borderBottomWidth) || 0) : 2;
	var min = (cs && parseFloat(cs.minHeight)) || 0;
	var one = Math.max(line + pad + border, min);
	var max = Math.max(one, line * 5 + pad + border);
	el.style.height = 'auto';
	var wanted = (el.scrollHeight || 0) + border;
	el.style.height = Math.min(Math.max(wanted, one), max) + 'px';
	el.style.overflowY = wanted > max + 0.5 ? 'auto' : 'hidden';
	var panel = box.closest('.assistant_view');
	var row = box.closest('.assistant_input_row');
	var log = panel.find('.assistant_chat_log');
	if (row.length && log.length) {
		var rowHeight = row.outerHeight();
		if (rowHeight > 0) { log.css('bottom', rowHeight + 'px'); }
	}
}

// Pressing a panel lifts it over the windows in the desk's own z order, the way
// a press raises a window: the front of the desk is whatever was pressed last,
// and a window can cover a free associate again, or be covered by it.
function assistantRaise(panel) {
	panel = (panel && panel.jquery) ? panel : $(panel);
	if (!panel || !panel.length) { return; }
	// A tiled associate is a member of a pile: raising it raises the pile, and
	// the pile's own z order keeps every member in step.
	if (typeof windowTiledSlot == 'function' && windowTiledSlot(panel) >= 0 && typeof windowTiledStackRaise == 'function') {
		windowTiledStackRaise(windowTiledStackId(panel));
		return;
	}
	// A free associate shares the window band, not a band above every window. The
	// counter is what every window raise already moves, so the next press on a
	// window takes it back over the associate.
	if (typeof top_level_now != 'undefined') {
		top_level_now = (Number(top_level_now) || 100) + 1;
		panel.css('z-index', top_level_now);
		// a press that only raises (no drag or resize after it) still leaves
		// the new layer in the panel's saved place, so a reload keeps it
		if (typeof jawnosPanelPosSave == 'function') { jawnosPanelPosSave('guide:' + (panel.attr('conversation') || 'thejawn_bubble'), panel); }
		return;
	}
	panel.css('z-index', ++jawnos_assistant_top);
	if (typeof jawnosPanelPosSave == 'function') { jawnosPanelPosSave('guide:' + (panel.attr('conversation') || 'thejawn_bubble'), panel); }
}

function assistantOpenPanel(panel) {
	if (!panel || !panel.length) { return $(); }
	// only a place restored by this opening may keep its saved z (below)
	panel.removeData('restored_z');
	if (!panel.data('greeted')) {
		panel.data('greeted', 1);
		// His greeting, in his own voice: composed from the persona the shell
		// shipped with him (thejawn_companion.js thejawnGreetingLine) — a short
		// conversational opener plus today's agenda line, the hour and the house
		// mood. The stock hello is only the fallback for a panel that arrived
		// without it.
		var greeting = "Hello — I'm the Guide's associate. Ask me something, or drag my button: onto a picture and I'll look, onto an icon or a control and I'll explain it.";
		if (typeof thejawnGreetingLine == 'function') {
			var agenda = [];
			try { agenda = JSON.parse(panel.find('.thejawn_persona_agenda').first().text() || '[]') || []; } catch (e) { agenda = []; }
			var now = new Date();
			greeting = thejawnGreetingLine({
				name: panel.find('.thejawn_persona_name').first().text() || 'Jawn',
				selfDescription: panel.find('.thejawn_persona_self').first().text() || '',
				agenda: agenda,
				mood: ($('#thejawn_companion').attr('data-mood') || 'calm'),
				hour: now.getHours(),
				daySeed: (typeof thejawnDayIndex == 'function') ? thejawnDayIndex(now) : Math.floor(now.getTime() / 86400000)
			});
		}
		assistantChatAdd(panel, 'guide', greeting);
	}
	if (!panel.is(':visible')) {
		// measure behind visibility, not display: none - a hidden element has no
		// box to measure, and the panel would land against a zero width
		panel.css({ visibility: 'hidden', display: 'flex' });
		var bar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
		// The header is the panel's only handle and wears its close, so the panel
		// starts under the ceiling a window and a keyboard panel obey (the taskbar
		// when it rides the top edge, and the clothesline) and is capped to the
		// room left below it. A short screen shortens the chat; it never hides the
		// way to move or close the panel.
		var limit = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
		panel.css('max-height', Math.max(180, $(window).height() - limit - bar - 16) + 'px');
		var tiled = (typeof windowTiledSlot == 'function' && windowTiledSlot(panel) >= 0);
		if (!tiled && !jawnosPanelPosRestore('guide:' + (panel.attr('conversation') || 'thejawn_bubble'), panel)) {
			var w = panel.outerWidth(), h = panel.outerHeight();
			var left = Math.max(0, Math.min($(window).width() - w - 16, $(window).width() - w - 16));
			var top = Math.max(limit, Math.min($(window).height() - h - 70, Math.max(limit, $(window).height() - h - bar - 6)));
			panel.css({ left: left + 'px', top: top + 'px', right: '', bottom: '' });
		}
		panel.css('visibility', '');
		// A member of a pile takes its place from the pile, not from its own last
		// free spot: the pile's slot and anchor decide where its bar sits, exactly
		// as they do for a window.
		if (tiled && typeof windowTiledRelayout == 'function') { windowTiledRelayout(windowTiledStackId(panel)); }
		// save the place it opened at: a reload that remembers this conversation
		// open puts it back here, not wherever the opener would choose today
		if (!tiled && typeof jawnosPanelPosSave == 'function') { jawnosPanelPosSave('guide:' + (panel.attr('conversation') || 'thejawn_bubble'), panel); }
	}
	panel.find('.assistant_question').each(function () { assistantGrowInput(this); });
	// A reload opening (jawnos_assistant_restoring) keeps the layer it was
	// left at: raising here would hand it whatever the counter has reached
	// before the saved windows arrive, and the windows then land over it -
	// and a tiled associate's raise would bring its whole pile forward over
	// piles it was left behind. An opening with no saved z (a place saved
	// before z rode with it) still raises, which also saves a z for the
	// next reload.
	var restoring = (typeof jawnos_assistant_restoring != 'undefined' && jawnos_assistant_restoring > 0);
	var keep_saved_layer = restoring && (panel.data('restored_z') || (typeof windowTiledSlot == 'function' && windowTiledSlot(panel) >= 0));
	if (!keep_saved_layer) { assistantRaise(panel); }
	// showing an associate is what the browser remembers: a reload brings this
	// conversation back, wherever it was opened from (the taskbar, a window's
	// question mark, a spawned panel). Closing it forgets it again.
	if (typeof jawnosAgentOpenRemember === 'function') { jawnosAgentOpenRemember('guide:' + (panel.attr('conversation') || 'thejawn_bubble')); }
	// A page agent that was attached when the page was left comes back attached;
	// its app and window are renewed to the window in front, which may be a window
	// opened since the last turn.
	if (typeof pageAgentRemembered == 'function' && pageAgentRemembered(panel) && typeof pageAgentEnable == 'function') {
		pageAgentEnable(panel, '', true);
		if (typeof pageAgentRenew == 'function') { pageAgentRenew(panel); }
	}
	jawnos_assistant_last = panel;
	if (typeof assistantToBubbleSync == 'function') { assistantToBubbleSync(panel); }
	return panel;
}

function assistantOpen() {
	var panel = assistantOpenPanel(assistantPanel());
	if (panel && panel.length && !panel.data('thread_loaded')
			&& panel.attr('thread_loading') === undefined
			&& !assistantThread(panel).length
			&& typeof assistantThreadReplay === 'function') {
		assistantThreadReplay(panel, assistantConversation(panel));
	}
	// The associate is opened to say something to it: put the caret in its
	// composer, so the first thing typed is the question.
	if (panel && panel.length) { panel.find('.assistant_question').first().focus(); }
	return panel;
}

// Open a fresh Guide associate scoped to one app: its conversation is kept under
// the app's own name (app_<name>), so the thread comes back next time the ? is
// pressed in that window, and each turn expires on the app's warranty.
// The app name is encoded in the conversation, so assistantTopicFor can restore
// the topic on a reopen from the agents list.
function assistantAppOpen(app, question) {
	var name = 'app_' + (app || 'window');
	return assistantOpenConversation(name, (app || 'Window'), question);
}

// The app a conversation is scoped to when it was opened for one (app_<name>).
// The topic belongs to the thread, not the focused window: a restored app
// associate picks its topic back up from its own conversation name.
function assistantTopicFor(name) {
	name = String(name || '');
	return /^app_/.test(name) ? name.slice(4) : '';
}

// Open an associate with a question already asked. Used when a schedule needs
// clarifying: the appointment or bill is made, and the Associate is handed the
// token and the question so it can finish the repeats.
function assistantAskFresh(app, question) {
	if (typeof assistantAppOpen !== 'function') { return null; }
	return assistantAppOpen(app, question);
}

// The window this associate is about: the app it was opened for, or the window
// its page mode follows. A page agent renews to the window in front before the
// turn is described, so a window opened since the last turn is the one on screen
// now. A scoped panel without page mode reports its own app, so it does not
// silently become another associate's focused window. The tab's recent window
// history rides along, so the Guide knows what was opened and closed.
function assistantContext(panel) {
	if (typeof pageAgentMode === 'function' && pageAgentMode(panel) && typeof pageAgentRenew === 'function') { pageAgentRenew(panel); }
	var app = panel.data('page_app') || assistantTopicFor(assistantConversation(panel)) || panel.data('topic') || '';
	var ctx;
	if (app && typeof helpSourceFrom === 'function') { ctx = helpSourceFrom(app) || { app: app }; }
	else if (app) { ctx = { app: app }; }
	else { ctx = (typeof helpContextNow === 'function') ? helpContextNow() : {}; }
	/* The thread follows the character the person was talking to, even when the
	   panel's app host wears another one (the bubble handed this panel its
	   character). */
	var guide_character = (typeof assistantGuideCharacter === 'function')
		? assistantGuideCharacter(panel) : panel.data('guide_character');
	if (guide_character) { ctx = $.extend({}, ctx); ctx.character = String(guide_character); }
	// The window in front is the screen the person is on. A scoped panel keeps
	// its own topic, but the Guide is told when another window is in front, so a
	// window opened since the last turn is not invisible to it.
	var top = (typeof topWindow == 'function') ? topWindow() : null;
	if (top && top !== 'help' && typeof helpSourceFrom == 'function') {
		var front = helpSourceFrom(top) || { app: top };
		if (front && front.title && front.title !== ctx.title) {
			ctx = $.extend({}, ctx);
			ctx.front = front;
		}
	}
	if (typeof jawnosWindowHistoryRecent === 'function') {
		var recent = jawnosWindowHistoryRecent(12);
		if (recent.length) { ctx = $.extend({}, ctx); ctx.windows = recent; }
	}
	return ctx;
}

function assistantModel(panel) {
	var m = $.trim(panel.find('.assistant_model').text() || '');
	if (!m && $('#help_model').length) { m = $('#help_model').val() || ''; }
	return m;
}

// Text turns go to the same guide agent the Help app uses.
function assistantAsk(panel) {
	var input = panel.find('.assistant_question');
	var q = $.trim(input.val() || '');
	if (!q) {
		// an empty Ask is the conversation switch: the mic opens and the panel
		// keeps listening between answers until End (or "bye jawn")
		assistantOpenPanel(panel);
		if (assistantTalking(panel)) { assistantConversationEnd(panel); }
		else { assistantConversationOn(panel); assistantConversationListen(panel); }
		return;
	}
	// "bye jawn" ends a conversation; there is no wake phrase to open one - an
	// empty Ask opens the mic and keeps listening between answers.
	if (typeof helpConversationBye === 'function' && helpConversationBye(q)) {
		input.val('');
		assistantButtonLabel(panel);
		assistantGrowInput(input);
		if (assistantTalking(panel)) { assistantConversationEnd(panel); }
		return;
	}
	// "new topic" (or "start over") is a fresh conversation, not a turn: the
	// panel clears and a new conversation name keeps the old memory out of it.
	if (typeof helpConversationNewTopic === 'function' && helpConversationNewTopic(q)) {
		input.val('');
		assistantButtonLabel(panel);
		assistantGrowInput(input);
		assistantOpenPanel(panel);
		assistantConversationStartFresh(panel);
		return;
	}
	var speaker = input.data('jawn_dictate_speaker') || null;
	input.val('').removeData('jawn_dictate_speaker');
	panel.data('turn_speaker', speaker);
	assistantButtonLabel(panel);
	assistantGrowInput(input);
	// an associate scoped to an app keeps that app's topic for every turn; a plain
	// associate drops a topic it picked up from a drop on the next question
	if (!assistantTopicFor(assistantConversation(panel))) { panel.data('topic', ''); }
	assistantOpenPanel(panel);
	assistantChatAdd(panel, 'user', q);
	assistantRemember(panel, 'user', q);
	assistantGuideStep(panel, 0, null);
}

// Does this turn ask what is on the page in front of the person? These are the
// page questions the attached Guide answers from the DOM, without its model.
function assistantAsksThePage(text) {
	var said = String(text == null ? '' : text).toLowerCase().replace(/\u2019/g, "'");
	var phrases = [
		"what's on my screen", "what is on my screen",
		"what's on this page", "what is on this page",
		"what am i looking at", "what can i fill in",
		"read the page"
	];
	for (var i = 0; i < phrases.length; i++) {
		if (said.indexOf(phrases[i]) >= 0) { return true; }
	}
	return false;
}

// The panel's own latest user line, so a page question is read from the turn
// that asked it rather than an older one.
function assistantLastUserLine(panel) {
	var thread = assistantThread(panel);
	for (var i = thread.length - 1; i >= 0; i--) {
		if ((thread[i] || {}).role === 'user') { return String(thread[i].content || ''); }
	}
	return '';
}

// A stable signature of a proposed action: the same action proposed twice in one
// run has the same string, whatever order the model's keys arrived in.
function assistantActionSig(a) {
	// What the action does, not the advice beside it: an "expect" is a read-back
	// to try, and the same write with and without one is the same attempt.
	var effect = {};
	Object.keys(a || {}).forEach(function (k) {
		if (k === 'expect' || k === 'thinking' || k === 'model' || k === 'final' || k === 'raw') { return; }
		effect[k] = a[k];
	});
	try {
		return JSON.stringify(effect, function (k, v) {
			if (v && typeof v === 'object' && !$.isArray(v)) {
				var sorted = {};
				Object.keys(v).sort().forEach(function (key) { sorted[key] = v[key]; });
				return sorted;
			}
			return v;
		});
	} catch (e) { return String((a && a.action) || ''); }
}

// A request can outlive the browser's patience: the house may still be running
// the action when the phone stops listening. Ask the turn ledger for what
// happened before calling it a failure, so a command that ran is not reported
// lost.
function assistantFollowup(panel, data, tries) {
	tries = tries || 0;
	if (tries >= 4) {
		assistantChatAdd(panel, 'step', 'I lost the guide’s answer. If that was a command, it may still have run — ask me to check.');
		return;
	}
	assistantTimeout(function () {
		$.ajax({
			url: '/manager/help/act',
			type: 'POST',
			dataType: 'json',
			data: {
				followup: 1,
				since: data.since,
				question: data.question || '',
				conversation: data.conversation || '',
				topic: data.topic || '',
				context: data.context || '{}'
			},
			success: function (r) {
				var a = (r && r.action) || {};
				if (a.action === 'say' && a.text) {
					assistantRemember(panel, 'assistant', a.text);
					assistantGuideAnswer(panel, a.text, r && r.turn, assistantLastUserLine(panel));
					var spoke = assistantSpeak(a.text);
					if (assistantTalking(panel)) { assistantConversationListen(panel, spoke); }
					return;
				}
				assistantFollowup(panel, data, tries + 1);
			},
			error: function () { assistantFollowup(panel, data, tries + 1); }
		});
	}, tries === 0 ? 1500 : 2500);
}

function assistantGuideStep(panel, n, run) {
	// The speaker measured by the dictation that fed this turn, carried for the
	// whole run and dropped once the first step has read it.
	var speaker = (run && run.speaker) || panel.data('turn_speaker') || null;
	if (n === 0) { panel.removeData('turn_speaker'); }
	// One turn at a time: a fresh question supersedes every step still in
	// flight from the last one. Without the token check a slow first turn
	// (a balance lookup, say) lands its answer — and speaks it — under
	// each follow-up asked while it ran.
	var guide_token = (run && typeof run.token === 'number') ? run.token : null;
	if (n === 0) {
		guide_token = (panel.data('guide_token') || 0) + 1;
		panel.data('guide_token', guide_token);
	}
	else if (guide_token === null || guide_token !== panel.data('guide_token')) { return; }
	var guide_stale = function () { return panel.data('guide_token') !== guide_token; };
	if (n >= 6) {
		// A failed retry must not erase an earlier success: answer with the last
		// successful observation when there is one.
		var won = (run && run.result && run.result.ok && run.result.outcome !== 'unverified' && run.obs)
			? { obs: run.obs, turn: run.turn }
			: (run && run.lastOk);
		if (won && won.obs) {
			assistantRemember(panel, 'assistant', won.obs);
			assistantGuideAnswer(panel, won.obs, won.turn, assistantLastUserLine(panel));
			var done_spoke = assistantSpeak(won.obs);
			if (assistantTalking(panel)) { assistantConversationListen(panel, done_spoke); }
			return;
		}
		assistantChatAdd(panel, 'step', 'Stopping after several steps.');
		assistantChatAdd(panel, 'guide', 'I did not finish that in a few steps — try naming the app, or ask me about it.');
		return;
	}
	var ctx = assistantContext(panel);
	// A person who says "let me show you where that is read" is queuing a
	// demonstration; the next drag is a teach drop, not a help request.
	var guide_user_line = assistantLastUserLine(panel);
	if (typeof assistantOffersToShow === 'function' && assistantOffersToShow(guide_user_line)) {
		panel.data('show_pending', 1);
	}
	else if (guide_user_line && !/^(?:yes|ok|okay|sure|go ahead)\b/i.test(guide_user_line)
		&& !panel.data('teachable')) {
		// a new question that is not an offer moves on from an old demonstration
		panel.removeData('show_pending');
	}
	var data = {
		transcript: JSON.stringify(assistantTranscriptWindow(panel, 12)),
		context: JSON.stringify(ctx),
		topic: panel.data('topic') || '',
		conversation: assistantConversation(panel),
		model: assistantModel(panel),
		question: guide_user_line || '',
		since: String(Date.now()),
		// The Guide's request timer reads this: the associate is its own front
		// door, apart from the Help window's typed and spoken turns.
		source: 'associate'
	};
	// A dictation just measured the voice; the same hint rides the whole run.
	if (speaker) { data.speaker = JSON.stringify(speaker); }
	// A few recent gaze samples, when eye tracking is on, so the Guide knows
	// which window the person was looking at. No sample is stored. Submitting
	// the turn refreshes the bounded camera session to cover the answer too.
	if (typeof window.jawnosFaceTurnSession === 'function') { window.jawnosFaceTurnSession(); }
	if (typeof window.jawnosGazeTurn === 'function') {
		var gaze_turn = window.jawnosGazeTurn();
		if (gaze_turn) { data.gaze = JSON.stringify(gaze_turn); }
	}
	// page mode: hand the guide the visible form it was attached to, so it can
	// read a value and fill the field in one turn
	if (typeof pageAgentMode === 'function' && pageAgentMode(panel)) {
		data.page = JSON.stringify(pageAgentSnapshot(panel));
	} else if (typeof pageAgentControls === 'function') {
		// not in form mode: hand the guide the controls of the app window it is
		// attached to, so it can press one without being handed the whole form
		var controls = pageAgentControls(panel);
		if (controls && controls.controls && controls.controls.length) {
			data.controls = JSON.stringify(controls);
		}
	}
	// "What's on my screen?" is answered from the attached window itself, not
	// the model. A question that is not about the page, or a panel with no page
	// mode, falls through to the Guide below.
	if (typeof pageAgentMode === 'function' && pageAgentMode(panel)
		&& typeof pageAgentScreenSummary === 'function'
		&& assistantAsksThePage(assistantLastUserLine(panel))) {
		var summary = pageAgentScreenSummary(panel);
		if (summary) {
			assistantRemember(panel, 'assistant', summary);
			assistantGuideAnswer(panel, summary, '', assistantLastUserLine(panel));
			var said = assistantSpeak(summary);
			if (assistantTalking(panel)) { assistantConversationListen(panel, said); }
			return;
		}
	}
	$.ajax({
		url: '/manager/help/act',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function (r) {
			if (guide_stale()) { return; }
			if (r && r.error) { assistantChatAdd(panel, 'step', r.error); return; }
			var a = (r && r.action) || {};
			if (a.action === 'say' || a.action === 'ask' || a.action === 'done') {
				// An admission of not knowing arms the next drag as a demonstration;
				// a normal answer clears a stale one.
				if (typeof assistantAdmitsUnknown === 'function') {
					if (assistantAdmitsUnknown(a.text)) { panel.data('teachable', 1); }
					else if (!panel.data('show_pending')) { panel.removeData('teachable'); }
				}
				assistantRemember(panel, 'assistant', a.text || '');
				assistantGuideAnswer(panel, a.text || '', r.turn, assistantLastUserLine(panel));
				var said_kind = (a.action === 'ask') ? 'question' : (a.action === 'done' ? 'action' : 'answer');
				var spoke = assistantSpeak(a.text, said_kind);
				if (assistantTalking(panel)) { assistantConversationListen(panel, spoke); }
				return;
			}
			// Repeat guard: an action this run has already tried is not a new
			// attempt, whether it worked or failed. Every signature seen so far
			// counts, so a model that alternates two spellings of the same write
			// cannot slip past. Answer with the last success, or the previous
			// observation when nothing has worked yet.
			var sig = assistantActionSig(a);
			var seen = (run && run.seen) || {};
			if (seen[sig]) {
				var wonRepeat = run.lastOk
					|| ((run.result && run.result.ok && run.result.outcome !== 'unverified') ? { obs: run.obs, turn: run.turn } : null);
				var prev = wonRepeat ? wonRepeat.obs : (run.obs || 'I already tried that.');
				var prevTurn = wonRepeat ? wonRepeat.turn : run.turn;
				assistantRemember(panel, 'assistant', prev);
				assistantGuideAnswer(panel, prev, prevTurn, assistantLastUserLine(panel));
				var prev_spoke = assistantSpeak(prev);
				if (assistantTalking(panel)) { assistantConversationListen(panel, prev_spoke); }
				return;
			}
			seen[sig] = 1;
			assistantChatAdd(panel, 'step', (typeof helpActionLabel === 'function') ? helpActionLabel(a) : 'Working…');
			assistantRemember(panel, 'assistant', JSON.stringify(a));
			if (typeof helpDoAction !== 'function') { assistantChatAdd(panel, 'step', 'The guide is not available.'); return; }
			helpDoAction(a, function (obs, friendly, result) {
				if (guide_stale()) { return; }
				result = result || { ok: false };
				assistantRemember(panel, 'tool', obs);
				if (friendly) {
					assistantRemember(panel, 'assistant', friendly);
					assistantGuideAnswer(panel, friendly, r.turn, assistantLastUserLine(panel));
					var spoke = assistantSpeak(friendly, assistantSpeechKindForAction(a, result));
					if (assistantTalking(panel)) { assistantConversationListen(panel, spoke); }
					// A read that speaks its observation as its own answer ends here;
					// report it so the ledger turn carries the answer and outcome.
					if ((r && r.turn) && obs === friendly && !(result && result.staged)) {
						$.post('/manager/help/outcome', { turn: r.turn, ok: 1, answer: friendly, outcome: (result && result.outcome) || 'verified' });
					}
					return;
				}
				// Stop on a held write, a read-back that matched, or a page action
				// whose stated expectation came true: the work is done, so show it.
				if (result.staged || result.verified
					|| (a.action === 'page' && a.expect && result.ok && result.changed !== false)) {
					assistantRemember(panel, 'assistant', obs);
					assistantGuideAnswer(panel, obs, r.turn, assistantLastUserLine(panel));
					var stop_kind = result.staged ? 'question' : assistantSpeechKindForAction(a, result);
					var stop_spoke = assistantSpeak(obs, stop_kind);
					if (assistantTalking(panel)) { assistantConversationListen(panel, stop_spoke); }
					return;
				}
				// A terminal read's observation is the answer the person asked for.
				if (result.terminal && result.ok) {
					assistantRemember(panel, 'assistant', obs);
					assistantGuideAnswer(panel, obs, r && r.turn, assistantLastUserLine(panel));
					var term_spoke = assistantSpeak(obs, assistantSpeechKindForAction(a, result));
					if (assistantTalking(panel)) { assistantConversationListen(panel, term_spoke); }
					return;
				}
				var nextOk = (result.ok && result.outcome !== 'unverified' && obs)
					? { obs: obs, turn: r && r.turn } : (run && run.lastOk);
				assistantGuideStep(panel, n + 1, { sig: sig, seen: seen, obs: obs, result: result, turn: r && r.turn, lastOk: nextOk, speaker: speaker, token: guide_token });
			}, r && r.turn, panel);
		},
		error: function () { if (!guide_stale()) { assistantFollowup(panel, data, 0); } }
	});
}

// ---- the chunk's handlers ---------------------------------------------------
// Every handler the associate used to bind at top level lives here as a named
// function. mount() binds each through the host's ctx, so a chunks refresh can
// tear the old instance down without leaving a second copy of any of them.

function assistantHeaderPressGuard(e) {
	e.stopPropagation();
}

function assistantCloseClick() {
	var panel = $(this).closest('.assistant_view');
	panel.find('.assistant_config_menu').hide();
	// Closing a member of a pile is closing a tiled window: its slot closes up
	// and the pile below steps into it before the panel goes.
	if (typeof windowTiledLeave == 'function' && typeof windowTiledSlot == 'function' && windowTiledSlot(panel) >= 0) {
		windowTiledLeave(panel, false);
	}
	// closing detaches a page agent, so the conversation does not come back
	// attached after a reload
	if (typeof pageAgentForget === 'function') { pageAgentForget(panel); }
	// a spawned associate was made on a whim: closing it takes it away, while the
	// one the taskbar button owns stays put to be called back
	if (panel.attr('spawned')) {
		if (jawnos_assistant_last && jawnos_assistant_last[0] === panel[0]) { jawnos_assistant_last = $('.assistant_view').first(); }
		panel.remove();
	}
	else {
		panel.hide();
		// a closed panel is not one a reload should bring back
		if (typeof jawnosAgentOpenForget === 'function') { jawnosAgentOpenForget('guide:' + (panel.attr('conversation') || 'thejawn_bubble')); }
	}
}

// Minimize leaves the glass without ending the conversation: the thread, a pile
// slot and a half side all stay as they were, so the Assistant button or the
// Agents list brings the same panel back. It is not remembered open, so a reload
// does not quietly undo the minimize.
function assistantMinimizeClick(e) {
	e.stopPropagation();
	e.preventDefault();
	var panel = $(this).closest('.assistant_view');
	panel.find('.assistant_config_menu').hide();
	panel.hide();
	if (typeof jawnosAgentOpenForget === 'function') { jawnosAgentOpenForget('guide:' + (panel.attr('conversation') || 'thejawn_bubble')); }
}

// Back to bubble: a panel opened from the speech bubble returns to it with the
// last couple statements from this live thread, saved for the shared archive.
// The companion restores a circle capture instead when that is what the bubble
// was showing; a capture is never a conversation turn.
function assistantToBubbleClick(e) {
	if (e) { e.stopPropagation(); e.preventDefault(); }
	var panel = $(this).closest('.assistant_view');
	if (!panel.length) { return; }
	var thread = (typeof assistantThread == 'function') ? assistantThread(panel).slice() : [];
	if (typeof assistantThreadSave == 'function') { assistantThreadSave(panel); }
	panel.find('.assistant_config_menu').hide();
	panel.hide();
	if (typeof jawnosAgentOpenForget === 'function') {
		jawnosAgentOpenForget('guide:' + (panel.attr('conversation') || 'thejawn_bubble'));
	}
	if (typeof thejawnBubbleFromPanel === 'function') { thejawnBubbleFromPanel(thread); }
}

// The configure button in the panel's navbar opens the small configuration menu
// (today just the Confirmation Requirement); anywhere else closes it.
function assistantConfigClick(e) {
	e.stopPropagation();
	var panel = $(this).closest('.assistant_view');
	$('.assistant_config_menu').hide();
	panel.find('.assistant_config_menu').toggle();
	if (panel.find('.assistant_config_menu').is(':visible')) { assistantStagedRefreshCount(panel); }
}
function assistantConfigDismiss(e) {
	if (!$(e.target).closest('.assistant_config, .assistant_config_menu').length) { $('.assistant_config_menu').hide(); }
}

// The Confirmation Requirement, the tick in the panel's header: with it on the
// Guide stages a proposed appointment and waits for a yes; with it off the
// guide saves what it proposes as it makes it (helpDoAction reads this). It is
// one setting, so every open associate's tick follows the press.
function assistantConfirmChange() {
	var on = $(this).is(':checked');
	$('.assistant_confirm').prop('checked', on);
	settingSetter({ app: '__president', setting: 'guide_confirm', device: 'all', value: on ? 'on' : 'off' });
}

// Its own tick for deletes: deleting is worth asking about even when the person has
// turned the save-confirmation off, so it keeps a separate switch.
function assistantConfirmDeleteChange() {
	var on = $(this).is(':checked');
	$('.assistant_confirm_delete').prop('checked', on);
	settingSetter({ app: '__president', setting: 'guide_confirm_delete', device: 'all', value: on ? 'on' : 'off' });
}

// Speak the replies: one setting for every associate, like the Confirm tick.
// With it on, each written answer also goes to the house voice (Piper first,
// see say_it) on this machine - the route re-checks the setting as it speaks.
// The Response types checkboxes under it choose which reply kinds speak; the
// action confirmations (music, windows, app changes) start silent.
function assistantSpeakChange() {
	var on = $(this).is(':checked');
	$('.assistant_speak').prop('checked', on);
	settingSetter({ app: '__president', setting: 'assistant_speech', device: 'all', value: on ? 'on' : 'off' });
}

function assistantSpeechTypeChange() {
	var box = $(this);
	var kind = String(box.attr('data-speech-kind') || '').toLowerCase();
	if (!/^(?:answer|action|question|error)$/.test(kind)) { return; }
	var on = box.is(':checked');
	$('.assistant_speak_type[data-speech-kind="' + kind + '"]').prop('checked', on);
	settingSetter({ app: '__president', setting: 'assistant_speech_' + kind, device: 'all', value: on ? 'on' : 'off' });
}

// Brief answers: one setting for every associate, like the Confirm tick. On,
// the prompt asks for a sentence or two and the value first; off allows a longer
// explanation. The next turn reads the setting.
function assistantBriefChange() {
	var on = $(this).is(':checked');
	$('.assistant_brief').prop('checked', on);
	settingSetter({ app: '__president', setting: 'guide_brief', device: 'all', value: on ? 'on' : 'off' });
}

// How long the voice card stays up, in whole seconds: one setting for the house,
// read as the card is drawn. Every open associate follows the press, and an
// empty or non-numeric box (or one outside 3..300) is put back to 20.
function assistantCardTimeoutChange() {
	var seconds = parseInt($(this).val(), 10);
	if (isNaN(seconds)) { seconds = 20; }
	if (seconds < 3) { seconds = 3; }
	if (seconds > 300) { seconds = 300; }
	$('.assistant_card_timeout').val(seconds);
	settingSetter({ app: '__president', setting: 'voice_card_timeout', device: 'all', value: String(seconds) });
}

function assistantStagedOpenClick(e) {
	e.stopPropagation();
	var panel = $(this).closest('.assistant_view');
	panel.find('.assistant_config_menu').hide();
	assistantStagedShow(panel);
}

function assistantStagedBackClick() { assistantStagedHide($(this).closest('.assistant_view')); }

function assistantStagedApproveClick() {
	var panel = $(this).closest('.assistant_view');
	var row = $(this).closest('.assistant_staged_row');
	var title = row.attr('staged_title') || 'the appointment';
	$.post('/manager/help/promote', { uuid: row.attr('uuid') }, function (r) {
		if (!r || r.error) { assistantChatAdd(panel, 'step', 'I could not save that one.'); return; }
		if (r.kind === 'update') { assistantChatAdd(panel, 'step', 'Changed: ' + (r.summary || title) + '.'); }
		else if (r.kind === 'delete') { assistantChatAdd(panel, 'step', 'Deleted: ' + (r.summary || title) + '.'); }
		else { assistantChatAdd(panel, 'step', 'Saved the staged “' + title + '”.'); }
		assistantStagedLoad(panel);
	}).fail(function () { assistantChatAdd(panel, 'step', 'I could not save that one.'); });
}

function assistantStagedDeleteClick() {
	// the program's delete idiom: the first press arms the button (red for 2 s),
	// the second press within that window does the delete
	var a = $(this);
	var row = a.closest('.assistant_staged_row');
	if (a.attr('armed') == 'yes') {
		var title = row.attr('staged_title') || 'the appointment';
		$.post('/manager/help/discard', { uuid: row.attr('uuid') }, function () {
			assistantChatAdd(a.closest('.assistant_view'), 'step', 'Deleted the staged “' + title + '”.');
			assistantStagedLoad(a.closest('.assistant_view'));
		});
	}
	else {
		a.attr('armed', 'yes');
		var bgcolor = a.css('background-color');
		a.css({'background-color': 'red' });
		assistantTimeout(function() {
			a.css({'background-color': bgcolor });
			a.attr('armed', 'no');
		},2000);
	}
}

function assistantVerdictClick() {
	var span = $(this);
	var bar = span.parent();
	var good = (span.attr('verdict') === 'good') ? 1 : 0;
	var turn = bar.attr('data-turn') || '';
	var act = (typeof jawnosGestureAction === 'function') ? jawnosGestureAction(turn) : null;
	$.post('/manager/help/feedback', {
		good: good, turn: bar.attr('data-turn') || '', question: bar.attr('data-question') || '', answer: bar.attr('data-answer') || '',
		action: act ? JSON.stringify(act) : '', app: (act && act.app) ? act.app : ''
	}, function (r) {
		// a good turn that pressed a control is offered as a gesture to approve;
		// the bar stays so the person can still change their mind
		if (good && r && r.gesture) {
			bar.append('<span style="font-size:11px;opacity:.45;margin-left:6px;">Noted as a gesture to approve.</span>');
		}
	});
	// the bar stays in view: the person can change their mind, and the answer
	// keeps the verdict they gave rather than vanishing under a thanks line
	bar.attr('data-verdict', span.attr('verdict'));
	span.css('opacity', '1');
	bar.find('span[verdict]').not(span).css('opacity', '.3');
	if (typeof jawnosGestureForget === 'function') { jawnosGestureForget(turn); }
}

function assistantForgetReadingClick() {
	var control = $(this);
	var uuid = control.attr('data-uuid') || '';
	if (!uuid) { return; }
	var panel = control.closest('.assistant_view');
	control.css('opacity', '.35');
	$.post('/manager/agent_tools/disable', { uuid: uuid }, function (r) {
		if (!r || !r.ok) {
			control.css('opacity', '.6');
			assistantChatAdd(panel, 'step', (r && r.error) || 'I could not forget that reading.');
			return;
		}
		var forgotten = (typeof jawnosT === 'function') ? jawnosT('Forgotten — I will not read that again.') : 'Forgotten — I will not read that again.';
		control.siblings('.chat_bubble').text(forgotten);
		control.remove();
	}).fail(function () {
		control.css('opacity', '.6');
		assistantChatAdd(panel, 'step', 'I could not forget that reading.');
	});
}

function assistantForgetReadingKey(e) {
	if (e.key === 'Enter' || e.key === ' ' || e.which === 13 || e.which === 32) {
		e.preventDefault();
		$(this).trigger('click');
	}
}

function assistantSendClick() { assistantAsk($(this).closest('.assistant_view')); }

function assistantQuestionInput() {
	var panel = $(this).closest('.assistant_view');
	assistantButtonLabel(panel);
	assistantGrowInput(this);
}

function assistantQuestionKey(e) {
	if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); assistantAsk($(this).closest('.assistant_view')); }
}

function assistantNewClick() { assistantSpawn($(this).closest('.assistant_view')); }

// A spawned associate is nobody's layout: closing it removes it, and this
// delegated press also drops it from the browser's remembered panels. A close is
// not a delete - the thread stays on the server - so it simply stops coming back
// on the next reload.
function assistantSpawnedCloseClick() {
	var panel = $(this).closest('.assistant_view');
	if (!panel.attr('spawned')) { return; }
	var name = panel.attr('conversation');
	if (!name) { return; }
	if (typeof jawnosAgentOpenForget === 'function') { jawnosAgentOpenForget('guide:' + name); }
}

function assistantPanelPress() {
	var panel = $(this);
	jawnos_assistant_last = panel;
	if (typeof assistantRaise === 'function') { assistantRaise(panel); }
}

// A press on the bar of a tiled associate walks it to the foot of its pile,
// exactly as a window's bar does. The chat itself and the bar's own controls
// keep their own jobs.
function assistantPanelBarClick(e) {
	var panel = $(this);
	if (typeof windowTiledSlot != 'function' || windowTiledSlot(panel) < 0) { return; }
	if (!$(e.target).closest('.assistant_header').length) { return; }
	if ($(e.target).closest('.assistant_anchor, .assistant_new, .assistant_panels, .assistant_close, .assistant_minimize, .assistant_config, .assistant_to_bubble').length) { return; }
	if (typeof windowTiledBump == 'function') { windowTiledBump(panel); }
	if (typeof assistantRaise == 'function') { assistantRaise(panel); }
}

function assistantButtonClick() {
	if (jawnos_assistant_dragging) { return; }
	// wait out a second press: a double-press asks for the agents list, and only
	// a lone press should open the chat panel itself
	clearTimeout(jawnos_assistant_click_timer);
	jawnos_assistant_click_timer = assistantTimeout(function () { assistantOpen(); }, 260);
}

// The taskbar rebuilds its pins whenever the order changes, so re-arm the
// assistant's drag each time it lays them out. The wrapper is marked so a swap
// reuses the one already installed instead of stacking another.
function assistantWatchTaskbarOrder() {
	if (typeof jawnosTaskbarOrderApply != 'function' || jawnosTaskbarOrderApply.jawnos_assistant_wrapped) { return; }
	var base = jawnosTaskbarOrderApply;
	var wrapped = function () {
		var r = base.apply(this, arguments);
		assistantIconInitializer();
		return r;
	};
	wrapped.jawnos_assistant_wrapped = true;
	jawnosTaskbarOrderApply = wrapped;
}

function assistantBindHandlers(ctx) {
	// a press that began a drag on the header would swallow the control's click
	ctx.on(document, 'mousedown pointerdown touchstart', '.assistant_header .assistant_close, .assistant_header .assistant_minimize, .assistant_header .assistant_config, .assistant_header .assistant_new, .assistant_header .assistant_panels, .assistant_header .assistant_anchor, .assistant_header .assistant_to_bubble', assistantHeaderPressGuard);
	ctx.on(document, 'click', '.assistant_close', assistantCloseClick);
	ctx.on(document, 'click', '.assistant_minimize', assistantMinimizeClick);
	ctx.on(document, 'click', '.assistant_to_bubble', assistantToBubbleClick);
	ctx.on(document, 'click', '.assistant_config', assistantConfigClick);
	ctx.on(document, 'click', null, assistantConfigDismiss);
	ctx.on(document, 'change', '.assistant_confirm', assistantConfirmChange);
	ctx.on(document, 'change', '.assistant_confirm_delete', assistantConfirmDeleteChange);
	ctx.on(document, 'change', '.assistant_brief', assistantBriefChange);
	ctx.on(document, 'change', '.assistant_speak', assistantSpeakChange);
	ctx.on(document, 'change', '.assistant_speak_type', assistantSpeechTypeChange);
	ctx.on(document, 'change', '.assistant_card_timeout', assistantCardTimeoutChange);
	ctx.on(document, 'click', '.assistant_staged_open', assistantStagedOpenClick);
	ctx.on(document, 'click', '.assistant_staged_back', assistantStagedBackClick);
	ctx.on(document, 'click', '.assistant_staged_approve', assistantStagedApproveClick);
	ctx.on(document, 'click', '.assistant_staged_delete', assistantStagedDeleteClick);
	ctx.on(document, 'click', '.assistant_chat_log span[verdict]', assistantVerdictClick);
	ctx.on(document, 'click', '.associate_forget_reading', assistantForgetReadingClick);
	ctx.on(document, 'keydown', '.associate_forget_reading', assistantForgetReadingKey);
	ctx.on(document, 'click', '.assistant_send', assistantSendClick);
	ctx.on(document, 'input', '.assistant_question', assistantQuestionInput);
	ctx.on(document, 'keydown', '.assistant_question', assistantQuestionKey);
	ctx.on(document, 'click', '.assistant_new', assistantNewClick);
	ctx.on(document, 'click', '.assistant_close', assistantSpawnedCloseClick);
	ctx.on(document, 'mousedown', '.assistant_view', assistantPanelPress);
	ctx.on(document, 'click', '.assistant_view', assistantPanelBarClick);
	ctx.on(document, 'click', '#assistant', assistantButtonClick);
	ctx.listen(window, 'beforeunload', assistantThreadFlush);
}

// The host mounts a script that has only registered itself. Everything the
// associate binds goes through ctx here; the factory starts the initializer once
// and returns the small state a swap carries forward.
jawnosChunkRegister('assistant', {
	mount: function (root, ctx, props, state) {
		jawnos_assistant_ctx = ctx;
		var destroyed = false;
		if (state && typeof state === 'object') {
			if (typeof state.extra === 'number') { jawnos_assistant_extra = state.extra; }
			if (typeof state.top === 'number') { jawnos_assistant_top = state.top; }
			if (typeof state.epoch === 'number' && typeof jawnos_assistant_conversation_epoch !== 'undefined') { jawnos_assistant_conversation_epoch = state.epoch; }
		}
		assistantBindHandlers(ctx);
		assistantWatchTaskbarOrder();
		$('.assistant_view').each(function () { assistantButtonLabel($(this)); });
		assistantInitializer();
		return {
			getState: function () {
				return { extra: jawnos_assistant_extra, top: jawnos_assistant_top, epoch: jawnos_assistant_conversation_epoch };
			},
			destroy: function () {
				if (destroyed) { return; }
				destroyed = true;
				if (jawnos_assistant_click_timer) { clearTimeout(jawnos_assistant_click_timer); jawnos_assistant_click_timer = null; }
				// A live conversation's recorder (or the phone's recogniser) is not part
				// of ctx: the host disposes the old ctx right after this, so the clip
				// would otherwise outlive the panel it was started for and keep the
				// microphone open. End it here, while this chunk's helpers are still in
				// scope. Only a clip the associate's own panel owns is stopped; a clip
				// another feature started is left to that feature.
				try {
					if (typeof jawn_clip !== 'undefined' && jawn_clip && jawn_clip.owner && typeof $ === 'function') {
						var owner = jawn_clip.owner;
						var mine = false;
						$('.assistant_view').each(function () { if (this === owner) { mine = true; } });
						if (mine && typeof jawnClipStop === 'function') { jawnClipStop(true); }
					}
				} catch (e) { if (typeof console !== 'undefined' && console.warn) { console.warn('assistant destroy: clip stop failed', e); } }
				// The conversation flag, the mic and the spoken OEM turn are per panel.
				// One panel failing to stop must not leave the others running.
				try {
					if (typeof $ === 'function') {
						$('.assistant_view').each(function () {
							var panel = $(this);
							try {
								if (panel.attr('talking') === 'yes' && typeof assistantConversationEnd === 'function') {
									assistantConversationEnd(panel);
								}
							} catch (e) { if (typeof console !== 'undefined' && console.warn) { console.warn('assistant destroy: conversation end failed', e); } }
							try {
								var oem = panel.data('oem_owner');
								if (oem) {
									if (typeof jawnSpeechOemStop === 'function') { jawnSpeechOemStop(oem); }
									panel.removeData('oem_owner');
								}
							} catch (e) { if (typeof console !== 'undefined' && console.warn) { console.warn('assistant destroy: oem stop failed', e); } }
						});
					}
				} catch (e) { if (typeof console !== 'undefined' && console.warn) { console.warn('assistant destroy: panel sweep failed', e); } }
				jawnos_assistant_ctx = null;
			}
		};
	}
});

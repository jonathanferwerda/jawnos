/* [[js-split]]
   manager.js is part 1. The rest live in manager/ in name order:
     01_assistant_conversation.js - the associate as a conversationalist: converse, ask, end, spawn, initializer
     02_web_nfc.js                - Web NFC, the app camera, launch extras and phone facts
     03_box_office.js             - the clipboard, card picker and box-office ticket list
     04_search.js                 - ticket renewal and the search index/builders
     05_start_menu.js             - search results and toggle, the start menu and htop viewer
     06_appointment_distance.js   - the main image selector, appointment distance and detail controls
     07_timeshift.js              - the timeshift viewer, now resetter, notes/time inputs, delorean and calculator
     08_handbook.js               - web delete, graphicalize and the Handbook Today page
     09_app_back.js               - openApps, project accounts, manager reset and the app-back stack
     10_appointment_edit.js       - the appointment edit form and details/measures grabbers
     11_lock_session.js          - lock session, leave, the remote manager windows and the cache
     12_cards.js                 - the Cards app: deck chooser, solitaire, mahjong, tarot picker
     13_remote_access.js         - the appointment Connect group's Remote access code, waiting list and Confirm
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
var nfc = {
	scanning: false,
	writing: false,
	abort: new AbortController(),
	initialized: false,
	lastWrite: 0,
	lastReadKey: '',
	lastReadAt: 0
};
var assistant = {};
if (typeof jawnNfcAvailable === 'function' && jawnNfcAvailable()) {
	nfc['ndef'] = jawnNfcMake();
	nfcInitializer();
}
else { nfc['ndef'] = undefined; }

// The app's own camera (window.JawnCamera): mark the document so the native
// camera/video buttons render (appointment_wrapper keys its CSS off this class).
// Done at load, not on ready: a browser never sets it, and later-inserted
// appointment markup still inherits the rule.
if (typeof jawnCameraAvailable === 'function' && jawnCameraAvailable()) {
	document.documentElement.classList.add('jawn-app');
}

$(document).on('click', '.president_restart_trigger', function() {
	$.ajax({
		url:'/manager/president/restart',
		type: 'POST',
		success: function(response) {
			if (response == 'restarting') {
				if ($(this).attr('restart') == 'yes') {
					setTimeout(function() {

						window.location.reload();
					},3000);
				}
			}
		}
	});
});


if ('serviceWorker' in navigator) {
  window.addEventListener('load', () => {
    navigator.serviceWorker.register('/service_worker.js')
      .catch(err => console.log('Registration failed:', err));
  });
}


$(document).on('change', '#time_machine',function() {
	var ts = $(this).val();
	localStorage.setItem('time_machine',ts);
	// the words under the record controls are anchored on the view, so the open
	// windows must be asked again now that the centre has moved
	if (typeof jawnosTimePreviewRefreshAll == 'function') { jawnosTimePreviewRefreshAll(); }
});


var focused_input;
var startMenuTimeout;
// the menu's html per tab, so reopening a tab does not fetch (and re-stamp) it
// again - see startMenuToggle()
var startMenuHtml = {};
// The appointment window's reverse/forward walkman: by default it moves only
// the app whose record it sits under - the app's details are read at that
// moment while the house's time machine stays where it is. The walkman's
// Configure tick (Appt walkman controls global time) brings back the older
// behaviour of carrying the whole view there.
function jawnosApptWalkmanGlobal() {
	return (typeof jawnos_bar_settings != 'undefined') && jawnos_bar_settings['appt_walkman_global'] === 'checked';
}
$(document).on('click', '.time_jump', function() {
	var j = $(this);
	var appointment = j.closest('.appointment');
	var type = j.attr('type');
	var timestamp = j.attr('timestamp') || timestamp;
	var app = j.attr('app');
	var filter = localStorage.getItem('filter');
	$.ajax({
		url: '/manager/time_jump',
		type: 'GET',
		data: { timestamp: timestamp, filter: filter, type: type, app: app },
		success: function(response) {
			if (response.new_timestamp) {
				j.attr('timestamp',response.new_timestamp);
				j.closest('.walkman_controls').find('.time_jump').attr('timestamp',response.new_timestamp);
				if (jawnosApptWalkmanGlobal()) {
					$('#time_machine').val(response.date);
					localStorage.setItem('time_machine',response.date);
					appointmentDetailsGrabber(j);
				}
				else {
					// the app alone reads its details at that moment; no clock moves
					appointmentDetailsGrabber(j, undefined, response.date);
				}
			}
			else {
				$('.time_jump').attr('timestamp',response.old_timestamp);
			}
		}
	});

});

$(document).ready(function() {
	pseudonymFreeSpaceFinder();
	windowRetriever();
	nfcListener();
	if ($('#search_engines')) {

	}
	focused_input = $('#search');
	initializer();
	calculator();
	boxOfficeMaker();
	assistantInitializer();
});

// Pressing a control in the associate's header must never begin a drag: the
// header is the drag handle, and a press that started one swallowed the click
// (the close button dragged instead of closing).
$(document).on('mousedown pointerdown touchstart', '.assistant_header .assistant_close, .assistant_header .assistant_minimize, .assistant_header .assistant_config, .assistant_header .assistant_new, .assistant_header .assistant_anchor', function (e) {
	e.stopPropagation();
});

$(document).on('click', '.assistant_close', function() {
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
		if (typeof jawnosAgentOpenForget === 'function') { jawnosAgentOpenForget('guide:' + (panel.attr('conversation') || 'assistant')); }
	}
});

// Minimize leaves the glass without ending the conversation: the thread, a pile
// slot and a half side all stay as they were, so the Assistant button or the
// Agents list brings the same panel back. It is not remembered open, so a reload
// does not quietly undo the minimize.
$(document).on('click', '.assistant_minimize', function(e) {
	e.stopPropagation();
	e.preventDefault();
	var panel = $(this).closest('.assistant_view');
	panel.find('.assistant_config_menu').hide();
	panel.hide();
	if (typeof jawnosAgentOpenForget === 'function') { jawnosAgentOpenForget('guide:' + (panel.attr('conversation') || 'assistant')); }
});

// The configure button in the panel's navbar opens the small configuration menu
// (today just the Confirmation Requirement); anywhere else closes it.
$(document).on('click', '.assistant_config', function(e) {
	e.stopPropagation();
	var panel = $(this).closest('.assistant_view');
	$('.assistant_config_menu').hide();
	panel.find('.assistant_config_menu').toggle();
	if (panel.find('.assistant_config_menu').is(':visible')) { assistantStagedRefreshCount(panel); }
});
$(document).on('click', function(e) {
	if (!$(e.target).closest('.assistant_config, .assistant_config_menu').length) { $('.assistant_config_menu').hide(); }
});

// The Confirmation Requirement, the tick in the panel's header: with it on the
// Guide stages a proposed appointment and waits for a yes; with it off the
// guide saves what it proposes as it makes it (helpDoAction reads this). It is
// one setting, so every open associate's tick follows the press.
$(document).on('change', '.assistant_confirm', function() {
	var on = $(this).is(':checked');
	$('.assistant_confirm').prop('checked', on);
	settingSetter({ app: '__president', setting: 'guide_confirm', device: 'all', value: on ? 'on' : 'off' });
});

// Its own tick for deletes: deleting is worth asking about even when the person has
// turned the save-confirmation off, so it keeps a separate switch.
$(document).on('change', '.assistant_confirm_delete', function() {
	var on = $(this).is(':checked');
	$('.assistant_confirm_delete').prop('checked', on);
	settingSetter({ app: '__president', setting: 'guide_confirm_delete', device: 'all', value: on ? 'on' : 'off' });
});

// Speak the replies: one setting for every associate, like the Confirm tick.
// With it on, each written answer also goes to the house voice (Piper first,
// see say_it) on this machine - the route re-checks the setting as it speaks.
$(document).on('change', '.assistant_speak', function() {
	var on = $(this).is(':checked');
	$('.assistant_speak').prop('checked', on);
	settingSetter({ app: '__president', setting: 'assistant_speech', device: 'all', value: on ? 'on' : 'off' });
});

// How long the voice card stays up, in whole seconds: one setting for the house,
// read as the card is drawn. Every open associate follows the press, and an
// empty or non-numeric box (or one outside 3..300) is put back to 20.
$(document).on('change', '.assistant_card_timeout', function() {
	var seconds = parseInt($(this).val(), 10);
	if (isNaN(seconds)) { seconds = 20; }
	if (seconds < 3) { seconds = 3; }
	if (seconds > 300) { seconds = 300; }
	$('.assistant_card_timeout').val(seconds);
	settingSetter({ app: '__president', setting: 'voice_card_timeout', device: 'all', value: String(seconds) });
});

function assistantSpeakWanted() {
	return $('.assistant_speak').length && $('.assistant_speak').first().is(':checked');
}

function assistantSpeak(text) {
	text = $.trim(text == null ? '' : String(text));
	if (!text || /^\{/.test(text) || !assistantSpeakWanted()) { return null; }
	// the words go to the house voice in a fork of its own; the request comes
	// back with an estimate of how long they take to say, so a conversation can
	// hold its mic until the voice has stopped
	return $.post('/manager/assistant/say', { text: text.slice(0, 800) });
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

$(document).on('click', '.assistant_staged_open', function (e) {
	e.stopPropagation();
	var panel = $(this).closest('.assistant_view');
	panel.find('.assistant_config_menu').hide();
	assistantStagedShow(panel);
});

$(document).on('click', '.assistant_staged_back', function () { assistantStagedHide($(this).closest('.assistant_view')); });

$(document).on('click', '.assistant_staged_approve', function () {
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
});

$(document).on('click', '.assistant_staged_delete', function () {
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
		setTimeout(function() {
			a.css({'background-color': bgcolor });
			a.attr('armed', 'no');
		},2000);
	}
});

// ---- the Guide's associate: a compact chat that lives with the taskbar --------
// Clicking the assistant button opens this; dragging it onto a picture drops
// that picture into the chat. It shares the Guide's bubble format and its
// whitelisted actions, but it is its own little window, not the Help app.

var jawnos_assistant_dragging = false;
var jawnos_assistant_extra = 0;
var jawnos_assistant_last = null;
// The fallback band for a page without the window order (a bare harness); the
// live desk raises a free associate through top_level_now instead.
var jawnos_assistant_top = 990000;
var jawnos_assistant_click_timer = null;
// Non-zero while a reload is putting remembered associates back (agents.js):
// an associate opened in that pass keeps the z its place was saved at instead
// of being raised over a desk whose windows have not arrived yet.
var jawnos_assistant_restoring = 0;

// Which panel a bubble, a drop or the taskbar button aims at: the one it was
// asked from, the last one touched, or the first (the taskbar's own). A spawned
// panel is removed when it closes, so a last reference to it is detached: skip
// that and fall back to the panel the layout still owns.
function assistantPanel(el) {
	if (el && $(el).closest('.assistant_view').length) { return $(el).closest('.assistant_view'); }
	if (jawnos_assistant_last && jawnos_assistant_last.length && document.documentElement.contains(jawnos_assistant_last[0])) { return jawnos_assistant_last; }
	return $('.assistant_view').first();
}
function assistantConversation(panel) { return panel.attr('conversation') || 'assistant'; }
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
	panel.data('save_timer', setTimeout(function () { assistantThreadSave(panel); }, 900));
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
window.addEventListener('beforeunload', assistantThreadFlush);

function assistantTitleShow(panel) {
	var t = panel.data('title');
	if (t) { panel.find('.assistant_title').text(t); }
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
		var bubble = '<span class="chat_bubble" style="display:inline-block;max-width:84%;overflow-wrap:break-word;border-radius:10px;padding:6px 10px;'
			+ (mine ? 'background:var(--chat-bubble-me);' : 'background:var(--chat-bubble-them);') + '">' + safe + '</span>';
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
		+ '<span class="hover" style="cursor:var(--jawnos-cursor-pointer, pointer);opacity:.55;font-size:13px;" hint="This answer was good">👍</span>'
		+ '<span class="hover" style="cursor:var(--jawnos-cursor-pointer, pointer);opacity:.55;font-size:13px;" hint="This answer was not good">👎</span></div>');
	bar.find('span').first().attr('verdict', 'good');
	bar.find('span').last().attr('verdict', 'bad');
	bar.attr('data-turn', turn || '').attr('data-question', q).attr('data-answer', (text == null) ? '' : String(text));
	log.append(bar);
	log.scrollTop(log[0].scrollHeight);
}

$(document).on('click', '.assistant_chat_log span[verdict]', function () {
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
});

// An assistant bubble whose inner .assistant_content the server streams into.
function assistantAnswerBubble(panel) {
	var log = assistantLog(panel);
	if (!log.length) { return $(); }
	var el = $('<div style="display:flex;margin:4px 0;justify-content:flex-start;">'
		+ '<span class="chat_bubble" style="display:inline-block;max-width:84%;overflow-wrap:break-word;border-radius:10px;padding:6px 10px;background:var(--chat-bubble-them);">'
		+ '<span class="assistant_content" style="opacity:.7;">…</span></span></div>');
	log.append(el);
	log.scrollTop(log[0].scrollHeight);
	return el.find('.assistant_content');
}

// ---- floating panels remember where they were -------------------------------
// The Guide's associate, the Coding agents and the Agents list float over the
// whole screen and drag by their header. A panel's place is kept in the app's
// window_places store - the one the windows use, so it rides the debrief and
// comes back after a restart, not only a refresh. A panel saves it when dragged
// or resized; the associate also saves the place it opens at, so a remembered
// conversation returns to the same spot even if it was never moved.
function jawnosPanelPosSave(key, panel) {
	if (!key || !panel || !panel.length) { return; }
	var left = parseFloat(panel.css('left')), top = parseFloat(panel.css('top'));
	if (isNaN(left) || isNaN(top)) { return; }
	var spot = { left: Math.round(left), top: Math.round(top) };
	// The size is kept with the place: a panel resized by hand opens at that
	// size next time, on this device. Only an inline size counts - a panel that
	// has merely been dragged keeps its own default, which lets a content-sized
	// list grow and the keyboard keep each page's own height.
	var inline = panel[0].style;
	var width = parseFloat(panel.css('width')), height = parseFloat(panel.css('height'));
	if (inline.width && isFinite(width) && width > 0) { spot.width = Math.round(width); }
	if (inline.height && isFinite(height) && height > 0) { spot.height = Math.round(height); }
	// A half-snapped associate is a place of its own too: the side rides with
	// the spot so a reload puts the half back, and the free box it will grow
	// from on the next drag-out rides with it.
	var view = panel.attr('view');
	if (view === 'left' || view === 'right') { spot.view = view; }
	var free = panel.attr('free_dimensions');
	if (free) { spot.free = free; }
	// The layer rides with the place: a free Guide associate shares the
	// windows' z order, so its z is what puts it over or under the window it
	// overlaps. Without it a reload brought the panel back at its spot but at
	// whatever z the restore happened to hand it, under windows it had been
	// left on top of. Only an inline z counts, the same rule as the size.
	var z = parseInt(panel.css('z-index'), 10);
	if (inline.zIndex && !isNaN(z)) { spot.z = z; }
	jawnosPanelSpotSet(key, JSON.stringify(spot));
}
function jawnosPanelPosRestore(key, panel) {
	if (!key || !panel || !panel.length) { return false; }
	var raw = (typeof jawnosPanelSpotGet === 'function') ? jawnosPanelSpotGet(key) : null;
	if (!raw) { return false; }
	var s = null;
	try { s = JSON.parse(raw); } catch (e) { return false; }
	if (!s || typeof s.left !== 'number' || typeof s.top !== 'number') { return false; }
	// A Guide associate comes back at the z it was left at, over or under the
	// same windows. The counter is pulled up to it so the next raise (a
	// window's or an associate's) lands above it instead of under it. Other
	// panels keep their own bands and do not move the window counter.
	if (typeof key == 'string' && key.indexOf('guide:') === 0 && typeof s.z == 'number' && isFinite(s.z)) {
		panel.css('z-index', s.z);
		panel.data('restored_z', s.z);
		if (typeof top_level_now != 'undefined' && s.z > (Number(top_level_now) || 0)) { top_level_now = s.z; }
	}
	var bar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
	// a panel is held under the same ceiling its drag obeys, so a place saved on a
	// larger screen cannot put its header behind a top taskbar or the clothesline
	var limit = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
	// A half-snapped associate keeps its side: the half box is measured afresh on
	// this screen, so a place saved on a wider desk still lands on the glass.
	if (s.view === 'left' || s.view === 'right') {
		if (typeof s.free === 'string') { panel.attr('free_dimensions', s.free); }
		panel.attr('view', s.view);
		if (typeof windowHalfRect === 'function') {
			var half = windowHalfRect(s.view);
			panel.css({ 'left': half.left + 'px', 'top': half.top + 'px', 'width': half.width + 'px', 'height': half.height + 'px', 'right': 'auto', 'bottom': 'auto', 'max-height': Math.max(180, half.height) + 'px' });
			return true;
		}
	}
	// apply a remembered size before measuring, so the place is clamped against
	// the box the panel will really wear
	var saved_w = 0, saved_h = 0;
	if (typeof s.width === 'number' && s.width > 0) {
		saved_w = Math.min(s.width, Math.max(160, $(window).width() - 8));
		panel.css('width', saved_w + 'px');
	}
	if (typeof s.height === 'number' && s.height > 0) {
		saved_h = Math.min(s.height, Math.max(120, $(window).height() - limit - bar - 8));
		panel.css('height', saved_h + 'px');
	}
	// keep it on screen if the window has since shrunk; a hidden panel has no box
	// to measure, and a zero width simply leaves the stored spot alone
	var w = saved_w || panel.outerWidth() || 0, h = saved_h || panel.outerHeight() || 0;
	var left = Math.max(0, Math.min(s.left, $(window).width() - w));
	var top = Math.max(limit, Math.min(s.top, $(window).height() - h - bar));
	panel.css({ left: left + 'px', top: top + 'px', right: 'auto', bottom: 'auto' });
	return true;
}

// A right/bottom anchored panel gets a left/top before it is resized, so the
// widget can grow it without the two anchors stretching the box.
function jawnosPanelAnchor(panel) {
	if (!panel || !panel.length) { return; }
	if (panel.css('right') == 'auto' && panel.css('bottom') == 'auto') { return; }
	var rect = panel[0].getBoundingClientRect();
	panel.css({ left: rect.left + 'px', top: rect.top + 'px', right: 'auto', bottom: 'auto' });
}

// A chat panel is sized by its edge or corner. The stop clamps it on screen
// (a corner can reach past the desk) and keeps the size beside its place.
function jawnosPanelResizable(panel, keyOf) {
	if (!panel || !panel.length || !$.fn.resizable || panel.hasClass('ui-resizable')) { return; }
	panel.resizable({
		handles: 'e, s, se',
		minWidth: 240,
		minHeight: 180,
		start: function () { jawnosPanelAnchor($(this)); },
		stop: function () {
			var p = $(this);
			var w = p.outerWidth(), h = p.outerHeight();
			var bar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
			var limit = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
			var left = parseFloat(p.css('left')) || 0;
			var top = parseFloat(p.css('top')) || 0;
			left = Math.max(0, Math.min(left, Math.max(0, $(window).width() - w)));
			var highest = Math.max(limit, $(window).height() - h - bar);
			top = Math.max(limit, Math.min(top, highest));
			p.css({ left: left + 'px', top: top + 'px', right: 'auto', bottom: 'auto' });
			// A half associate resized by hand is no longer the half: the new box is
			// the person's own size, and the next drag-out works from it.
			if (p.attr('view') === 'left' || p.attr('view') === 'right') { p.removeAttr('view'); }
			if (typeof assistantGrowInput === 'function') { p.find('.assistant_question').each(function () { assistantGrowInput(this); }); }
			// a tiled panel is placed by its pile, not by a free spot; leave the
			// stored place alone until it is dragged out
			if (typeof windowTiledSlot != 'function' || windowTiledSlot(p) < 0) {
				jawnosPanelPosSave((typeof keyOf == 'function') ? keyOf(p) : keyOf, p);
			}
		}
	});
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
		if (typeof jawnosPanelPosSave == 'function') { jawnosPanelPosSave('guide:' + (panel.attr('conversation') || 'assistant'), panel); }
		return;
	}
	panel.css('z-index', ++jawnos_assistant_top);
	if (typeof jawnosPanelPosSave == 'function') { jawnosPanelPosSave('guide:' + (panel.attr('conversation') || 'assistant'), panel); }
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
		if (!tiled && !jawnosPanelPosRestore('guide:' + (panel.attr('conversation') || 'assistant'), panel)) {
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
		if (!tiled && typeof jawnosPanelPosSave == 'function') { jawnosPanelPosSave('guide:' + (panel.attr('conversation') || 'assistant'), panel); }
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
	if (typeof jawnosAgentOpenRemember === 'function') { jawnosAgentOpenRemember('guide:' + (panel.attr('conversation') || 'assistant')); }
	// A page agent that was attached when the page was left comes back attached;
	// its app and window are renewed to the window in front, which may be a window
	// opened since the last turn.
	if (typeof pageAgentRemembered == 'function' && pageAgentRemembered(panel) && typeof pageAgentEnable == 'function') {
		pageAgentEnable(panel, '', true);
		if (typeof pageAgentRenew == 'function') { pageAgentRenew(panel); }
	}
	jawnos_assistant_last = panel;
	return panel;
}

function assistantOpen() {
	var panel = assistantOpenPanel(assistantPanel());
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
	try {
		return JSON.stringify(a || {}, function (k, v) {
			if (v && typeof v === 'object' && !$.isArray(v)) {
				var sorted = {};
				Object.keys(v).sort().forEach(function (key) { sorted[key] = v[key]; });
				return sorted;
			}
			return v;
		});
	} catch (e) { return String((a && a.action) || ''); }
}

function assistantGuideStep(panel, n, run) {
	// The speaker measured by the dictation that fed this turn, carried for the
	// whole run and dropped once the first step has read it.
	var speaker = (run && run.speaker) || panel.data('turn_speaker') || null;
	if (n === 0) { panel.removeData('turn_speaker'); }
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
		model: assistantModel(panel)
	};
	// A dictation just measured the voice; the same hint rides the whole run.
	if (speaker) { data.speaker = JSON.stringify(speaker); }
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
				var spoke = assistantSpeak(a.text);
				if (assistantTalking(panel)) { assistantConversationListen(panel, spoke); }
				return;
			}
			// Repeat guard: the same action again is not a new attempt, whether it
			// worked or failed. Answer with the last success, or the previous
			// observation when nothing has worked yet.
			var sig = assistantActionSig(a);
			if (run && run.sig === sig) {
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
			assistantChatAdd(panel, 'step', (typeof helpActionLabel === 'function') ? helpActionLabel(a) : 'Working…');
			assistantRemember(panel, 'assistant', JSON.stringify(a));
			if (typeof helpDoAction !== 'function') { assistantChatAdd(panel, 'step', 'The guide is not available.'); return; }
			helpDoAction(a, function (obs, friendly, result) {
				result = result || { ok: false };
				assistantRemember(panel, 'tool', obs);
				if (friendly) {
					assistantRemember(panel, 'assistant', friendly);
					assistantGuideAnswer(panel, friendly, r.turn, assistantLastUserLine(panel));
					var spoke = assistantSpeak(friendly);
					if (assistantTalking(panel)) { assistantConversationListen(panel, spoke); }
					return;
				}
				// Stop on a held write, a read-back that matched, or a page action
				// whose stated expectation came true: the work is done, so show it.
				if (result.staged || result.verified
					|| (a.action === 'page' && a.expect && result.ok && result.changed !== false)) {
					assistantRemember(panel, 'assistant', obs);
					assistantGuideAnswer(panel, obs, r.turn, assistantLastUserLine(panel));
					var stop_spoke = assistantSpeak(obs);
					if (assistantTalking(panel)) { assistantConversationListen(panel, stop_spoke); }
					return;
				}
				var nextOk = (result.ok && result.outcome !== 'unverified' && obs)
					? { obs: obs, turn: r && r.turn } : (run && run.lastOk);
				assistantGuideStep(panel, n + 1, { sig: sig, obs: obs, result: result, turn: r && r.turn, lastOk: nextOk, speaker: speaker });
			}, r && r.turn, panel);
		},
		error: function () { assistantChatAdd(panel, 'step', 'The guide could not be reached.'); }
	});
}


/* [[js-split]]
   help.js is part 1. The rest live in help/ in name order:
     01_music_speech.js - play music, chat ingest, ask and the speech recorder
     02_converse_coding_wiring.js - echo check, conversation mode, coding agent and wiring
     03_pending.js - the held-write card: list, confirm and cancel
     04_lessons.js - what I have learned: accept or dismiss a rule candidate
     05_labels.js - name every control on the front window (Alt+Shift+L)
     06_window_video.js - window layout and the visible video's full screen
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// The Help app. A window that explains JawnOS in plain language, and a Guide
// that can operate the screen for the person:
//
//   - the start menu's Help icon, and appWindowOpener('help'), open it;
//   - F1 opens the topic for the window you are focused on (or for whatever
//     control you are hovering, when it declares a `help="topic"` attribute);
	// the question-mark button in a window's title bar opens the Guide's associate
	// with that window's context (which app, which view), so it can answer about
	// what is on screen and drive the window for the person.
//   - the Guide: ask it a question and it becomes a chat; ask it to DO
//     something and it drives the screen - opening apps, searching, showing
//     photos - one whitelisted action at a time, reporting each step.
//
// The topic registry lives server-side (help.pl); the model turn is a plain
// whole-answer call (subs::evaluation_model_call); the actions are executed
// here, client-side, from a fixed vocabulary. Nothing the model says can reach
// the server as a command - it can only pick a verb we already allow.

var jawnos_help_topic_current = null;
var jawnos_help_source = null;
// The dictation hint for the turn now being asked, set by helpAsk and read by
// the act step; it is consumed at the first step so a later turn cannot inherit it.
var jawnos_help_turn_speaker = null;

// Open the Help window, optionally on a topic.
function helpOpener(topic) {
	var timestamp = Date.now();
	jawnos_help_topic_current = topic || null;
	// A label or a topic link asks for Help while it is already open: that is
	// the window to show the new topic in, not a second Help beside it.
	var existing = $('.wind[app="help"]').first();
	$.ajax({
		url: '/manager/help',
		type: 'GET',
		data: { topic: topic || '', timestamp: timestamp, user_agent: navigator.userAgent },
		success: function (response) {
			windowMaker(response, null, existing.length ? existing : null);
			setTimeout(helpRefreshContext, 300);
			// the held writes the Guide is offering, if the card part is loaded
			if (typeof helpPendingLoad === 'function') { setTimeout(helpPendingLoad, 350); }
		}
	});
}

function helpSourceFrom(app) {
	var ctx = { app: app || null };
	if (app) {
		var w = $('.wind[app="' + app + '"]');
		if (w.length) {
			ctx.title = $.trim(w.find('.name_text').first().text()) || app;
			var view = w.find('.selected, .active').first();
			if (view.length) { ctx.view = $.trim(view.text()); }
			var appt = w.find('.appointment').first();
			if (appt.length) { ctx.appointment = appt.attr('app'); }
			// The app's own media-unlock token, when the page carries one. The Guide
			// forwards it so the server can apply the same padlock the app page uses;
			// a locked page has an empty attribute and sends nothing.
			var unlock = w.find('[unlock]').first().attr('unlock');
			if (typeof unlock === 'string' && unlock.length) { ctx.unlock = unlock; }
		}
	}
	return ctx;
}

function helpContextNow() {
	var src = jawnos_help_source;
	if (!src || !src.title) {
		var top = (typeof topWindow === 'function') ? topWindow() : null;
		if (top && top !== 'help') { src = helpSourceFrom(top); }
	}
	return src || {};
}

function helpRefreshContext(el) {
	var box = helpWindowFor(el).find('#help_context');
	if (!box.length) { return; }
	var src = helpContextNow();
	if (src && src.title) {
		box.text('— looking at ' + src.title + (src.view ? (' · ' + src.view) : ''));
	} else {
		box.text('');
	}
}

// ---- which Help window ----------------------------------------------------
// Every Help window owns a composer of its own. A callback handed no element
// (a transcription, the music push, a timer) works on the window the person is
// in; the first Help window is the fallback when none has been touched.
var helpActiveWindow = null;

function helpWindowFor(el) {
	var win = el ? $(el) : $();
	if (win.length) { win = win.closest('.wind[app="help"]'); }
	if (!win.length && helpActiveWindow && helpActiveWindow.length
		&& $.contains(document.documentElement, helpActiveWindow[0])) {
		win = helpActiveWindow;
	}
	if (!win.length) {
		var focused = $(document.activeElement).closest('.wind[app="help"]');
		win = focused.length ? focused : $('.wind[app="help"]').first();
	}
	return win.first();
}

// Clicking or focusing a Help window makes it the one a no-element callback
// (speech, music) fills.
$(document).on('focusin click', '.wind[app="help"]', function () {
	helpActiveWindow = $(this).closest('.wind[app="help"]');
});

// ---- the browse view ------------------------------------------------------

// Swap the rail list and the topic pane in place, keeping the search box, the
// composer and the scroll position.
function helpBody(topic, search, el) {
	var win = helpWindowFor(el);
	if (!win.length) { return; }
	var rail = win.find('.help_rail_list');
	var body = win.find('.help_body');
	var rail_scroll = rail.length ? rail.scrollTop() : 0;
	var body_scroll = body.length ? body.scrollTop() : 0;
	$.get('/manager/help/body', { topic: topic || '', search: search || '' }, function (r) {
		var $r = $('<div>').html(typeof r === 'string' ? r : r.html);
		var new_rail = $r.find('.help_rail_list');
		var new_body = $r.find('.help_body');
		if (new_rail.length) { rail.html(new_rail.html()); }
		if (new_body.length) { body.html(new_body.html()); }
		rail.scrollTop(search ? 0 : rail_scroll);
		body.scrollTop(search ? 0 : body_scroll);
		jawnos_help_topic_current = topic || null;
		var def = $r.find('#help_question').attr('data-default') || '';
		if (def) { win.find('.help_question').attr('placeholder', 'Ask the guide…').val(def); }
		helpRefreshContext(win);
	});
}

// ---- the chat view --------------------------------------------------------

var jawnos_help_chat = [];
// the appointment the guide last staged (create), so a later promote can save it
var jawnos_help_last_staged = null;
// a reminder's clock alarm, set only when its promote saves the appointment
var jawnos_help_last_alarm = null;

function helpChatLog() {
	// The window last worked in owns its chat lines; a second Help window must
	// not have its turns written into the first one's log.
	var active = helpActiveWindow;
	if (active && active.length && $.contains(document.documentElement, active[0])) {
		var mine = active.find('.help_chat_log');
		if (mine.length) { return mine; }
	}
	return $('.wind[app="help"] .help_chat_log');
}

function helpShowChat(on, el) {
	var win = helpWindowFor(el);
	win.find('.help_shell').toggle(!on);
	win.find('.help_chat_log').toggle(!!on);
	win.find('.help_lessons_panel').hide();
	win.find('#help_topics_back').toggle(!!on);
	win.find('.help_ask').text(on ? 'Send' : 'Guide me');
}

// One chat bubble. role: 'user' (right, green), 'guide' (left, blue) or 'step'
// (a small, centred line reporting an action the guide took).
function helpChatAdd(role, text, ephemeral) {
	var log = helpChatLog();
	if (!log.length) { return; }
	var safe = $('<div>').text(text == null ? '' : String(text)).html().replace(/\n/g, '<br>');
	var wrap;
	if (role === 'step') {
		wrap = $('<div style="text-align:center;margin:6px 0;"><span style="font-size:12px;opacity:.6;font-style:italic;">' + safe + '</span></div>');
	}
	else {
		var mine = (role === 'user');
		var label = '';
		if (role === 'user' || role === 'guide') {
			var who = $.trim(String(log.closest('.help_window').attr(role === 'user' ? 'data-speaker-name' : 'data-character-name') || ''));
			if (who) {
				label = '<span class="help_chat_name" style="display:block;font-size:11px;font-weight:600;opacity:.65;margin-bottom:2px;">'
					+ $('<div>').text(who).html() + '</span>';
			}
		}
		var bubble = '<span style="display:inline-block;max-width:82%;overflow-wrap:break-word;border-radius:10px;padding:7px 11px;'
			+ (mine ? 'background:var(--chat-bubble-me);' : 'background:var(--chat-bubble-them);') + '">' + label + safe + '</span>';
		wrap = $('<div style="display:flex;margin:5px 0;' + (mine ? 'justify-content:flex-end;' : 'justify-content:flex-start;') + '">' + bubble + '</div>');
	}
	// An unlocked-private exchange is marked so the lock returning can
	// purge it from the thread (helpPrivatePurgeEphemeral).
	if (ephemeral) { wrap.addClass('help_ephemeral'); }
	log.append(wrap);
	log.scrollTop(log[0].scrollHeight);
}

// The lock returned: ephemeral bubbles vanish from the visible thread, and
// the in-page chat entries with them, so no later turn re-sends them.
function helpPrivatePurgeEphemeral() {
	$('.wind[app="help"] .help_ephemeral').remove();
	if (typeof jawnos_help_chat !== 'undefined' && jawnos_help_chat && jawnos_help_chat.length) {
		jawnos_help_chat = jawnos_help_chat.filter(function (m) { return !(m && m.ephemeral); });
	}
}

function helpChatEnter() { helpShowChat(true); }

function helpTopicsBack(el) {
	helpShowChat(false, el);
	helpBody(jawnos_help_topic_current, null, el);
}

// ---- the welcome tour ------------------------------------------------------
// The first load of a new install opens Help and walks through the desktop.
// Take the tour replays the same sequence at any time. The walkthrough is
// scripted, not a model turn: each step is a Guide bubble and, where it helps,
// a button that drives the real control through helpDoAction. The install flag
// is server-side (see help::welcome_mark), so the tour is offered once per
// install rather than once per browser.
var jawnos_help_tour_index = 0;

function jawnosHelpTourText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

var jawnos_help_tour_steps = [
	{
		text: 'Welcome to JawnOS. I am the Guide. Everything here opens in a window: drag it by its title bar, pull an edge to resize it, and use the title bar buttons to minimise, maximise or close it. I will walk you through the main parts in a few steps; you can stop whenever you like.'
	},
	{
		text: 'The start menu is the round button at the corner of the desk. It opens on your recent apps, with a category rail and a search box. Its other pages show what is running, upcoming and expiring, and the water-drop tab is System: this machine\'s battery, CPU and memory, every other machine in the house, and the parking lot of saved sessions. A new install starts there.',
		verb: 'Show the System page',
		run: function (done) {
			localStorage.setItem('start_menu_menu', 'view');
			if (typeof startMenuToggle === 'function') {
				$('#start_menu').attr('toggled', 'closed');
				startMenuToggle({ source: 'tour' });
			}
			done('Opened the start menu on the System page.');
		}
	},
	{
		text: 'The dock is the bar along an edge of the desk, and its icons are its pseudonyms: each can be given a name, icon, colour, place and speech. Pin the apps you reach for most so they stay one press away.'
	},
	{
		text: 'Configure is the wrench on the start menu. Under Misc → Appearance holds the theme gallery (paint, icons, cursor, material, font and corner), the colour schemes, the font, the corner and the lock screensaver. Under App, each app has a card for its colour, budgets, goals and notifications. Under Dev are the machines of the house: Scan finds them, and each row carries its privilege, lease, Migrate and Go. The Pseud tab is where the dock pseudonyms are edited.',
		verb: 'Open Configure',
		action: { action: 'open_app', app: 'configure' }
	},
	{
		text: 'I am in the box at the foot of this window. Ask me a question about a topic, or tell me to do something: I can search your records, play media, translate a page, and open or drive the apps. With the Confirmation Requirement on I stage each change first, so nothing is written until you say yes. Press Converse to keep the microphone open, or the question mark in any window\'s title bar to ask about that window.'
	},
	{
		text: 'That is the tour. Open Help again from the start menu, or press F1 while another window is in front. Press Take the tour whenever you want to hear this again.'
	}
];

function helpTourReset() {
	jawnos_help_tour_index = 0;
	var log = helpChatLog();
	if (log.length) { log.empty(); }
	// the tour is scripted; drop any model thread so the two do not mix
	jawnos_help_chat = [];
}

function helpTourShowStep() {
	var log = helpChatLog();
	if (!log.length) { return; }
	log.find('.help_tour_controls').remove();
	var step = jawnos_help_tour_steps[jawnos_help_tour_index];
	if (!step) { return; }
	helpChatAdd('guide', jawnosHelpTourText(step.text));
	var controls = $('<div class="help_tour_controls" style="display:flex;gap:8px;flex-wrap:wrap;justify-content:flex-end;margin:8px 0 6px;"></div>');
	log.append(controls);
	if (step.verb) {
		var act = $('<button class="button hover" style="padding:5px 12px;border-radius:8px;border:2px solid var(--line);cursor:var(--jawnos-cursor-pointer, pointer);font-weight:bold;"></button>')
			.text(jawnosHelpTourText(step.verb));
		act.on('click', function () {
			var done = function (obs) { helpChatAdd('step', jawnosHelpTourText(obs || 'Done.')); };
			if (step.action && typeof helpDoAction === 'function') { helpDoAction(step.action, done); }
			else if (typeof step.run === 'function') { step.run(done); }
		});
		controls.append(act);
	}
	var last = (jawnos_help_tour_index >= jawnos_help_tour_steps.length - 1);
	var next = $('<button class="button hover" style="padding:5px 12px;border-radius:8px;border:2px solid var(--line);cursor:var(--jawnos-cursor-pointer, pointer);font-weight:bold;"></button>')
		.text(last ? jawnosHelpTourText('Finish') : jawnosHelpTourText('Next'));
	next.on('click', function () {
		if (last) {
			log.find('.help_tour_controls').remove();
			helpChatAdd('step', jawnosHelpTourText('The tour is finished. Press Take the tour any time to see it again.'));
			return;
		}
		jawnos_help_tour_index++;
		helpTourShowStep();
	});
	controls.append(next);
	log.scrollTop(log[0].scrollHeight);
}

function helpTourStart() {
	// The button lives in the window, and the first-run check waits for the
	// window it already asked for; this only ever runs on a window that is up.
	if (!$('.wind[app="help"]').length) { return; }
	// The tour is about to be shown, so this install has now met it. Marking
	// before the first bubble would spend the first run on a window that never
	// arrived; marking here means a failed open leaves the tour to try again.
	helpTourMarkSeen();
	jawnos_help_topic_current = 'welcome';
	helpShowChat(true);
	helpTourReset();
	helpTourShowStep();
}

function helpTourMarkSeen() {
	if (window.__jawnosWelcomeMarked) { return; }
	window.__jawnosWelcomeMarked = true;
	$.post('/manager/help/welcome', { seen: 1 });
}

// One question to the server on the manager's first load: has this install met
// the tour? The absence of the row is the first run, and helpTourStart marks it
// once the window is actually on screen.
function helpFirstRunCheck() {
	if (window.__jawnosWelcomeChecked) { return; }
	window.__jawnosWelcomeChecked = true;
	$.get('/manager/help/welcome', function (r) {
		if (!r || !r.first_run) { return; }
		// keep this browser's start menu on the System page the first run chose
		if (!localStorage.getItem('start_menu_menu')) { localStorage.setItem('start_menu_menu', 'view'); }
		if ($('.wind[app="help"]').length) { helpTourStart(); return; }
		helpOpener('welcome');
		// A cold worker can take a moment to render the window. Wait for the one
		// that was asked for rather than opening a second; a window that never
		// arrives leaves the flag unspent, so the next load offers the tour again.
		var tries = 0;
		var wait = function () {
			if ($('.wind[app="help"]').length) { helpTourStart(); return; }
			if (tries++ < 20) { setTimeout(wait, 250); }
		};
		setTimeout(wait, 400);
	});
}

// A guide answer, with a small good/or-not pair under it: the person's verdict
// on the reply is the one bit of feedback we keep. It names the question it is
// answering and the server's turn uuid, so the thumbs attach to the exact turn.
function helpGuideAnswer(text, turn, ephemeral) {
	helpChatAdd('guide', text, ephemeral);
	if (ephemeral) {
		// No verdict bar (no ledger turn to rate) and the question bubble is
		// ephemeral too: mark the newest user bubble so the purge takes it.
		var log0 = helpChatLog();
		var divs = log0.children('div');
		for (var d = divs.length - 2; d >= 0; d--) {
			if ($(divs[d]).find('span').first().css('background') || true) { $(divs[d]).addClass('help_ephemeral'); break; }
		}
		if (typeof jawnos_help_chat !== 'undefined' && jawnos_help_chat) {
			for (var i = jawnos_help_chat.length - 1; i >= 0; i--) {
				if ((jawnos_help_chat[i].role || '') === 'user') { jawnos_help_chat[i].ephemeral = 1; break; }
			}
		}
		return;
	}
	var log = helpChatLog();
	if (!log.length) { return; }
	var q = '';
	for (var i = jawnos_help_chat.length - 1; i >= 0; i--) {
		if (jawnos_help_chat[i].role === 'user') { q = jawnos_help_chat[i].content; break; }
	}
	var bar = $('<div style="display:flex;gap:8px;justify-content:flex-start;margin:-2px 0 8px 4px;">'
		+ '<span class="help_chat_rate" style="opacity:.5;font-size:12px;align-self:center;">' + jawnosHelpTourText('Rate this') + '</span>'
		+ '<span class="hover help_chat_vote" style="cursor:var(--jawnos-cursor-pointer, pointer);opacity:.55;font-size:13px;" hint="This answer was good">👍</span>'
		+ '<span class="hover help_chat_vote" style="cursor:var(--jawnos-cursor-pointer, pointer);opacity:.55;font-size:13px;" hint="This answer was not good">👎</span></div>');
	bar.find('.help_chat_vote').first().attr('verdict', 'good');
	bar.find('.help_chat_vote').last().attr('verdict', 'bad');
	bar.attr('data-q', q).attr('data-a', text).attr('data-turn', turn || '');
	log.append(bar);
	log.scrollTop(log[0].scrollHeight);
	// in a conversation the guide listens again the moment it has answered
	if (jawnos_help_talking) { helpConversationListen(); }
}

$(document).on('click', '.help_chat_log span[verdict]', function () {
	var v = ($(this).attr('verdict') === 'good') ? 1 : 0;
	var bar = $(this).parent();
	var turn = bar.attr('data-turn') || '';
	var act = jawnosGestureAction(turn);
	$.post('/manager/help/feedback', {
		good: v, turn: turn, question: bar.attr('data-q') || '', answer: bar.attr('data-a') || '', topic: jawnos_help_topic_current || '',
		action: act ? JSON.stringify(act) : '', app: (act && act.app) ? act.app : ''
	}, function (r) {
		bar.html(v && r && r.gesture
			? '<span style="font-size:12px;opacity:.6;">Thanks — I noted that control as a gesture to approve.</span>'
			: (r && r.plan
				? '<span style="font-size:12px;opacity:.6;">Thanks — I noted a plan rule for you to review.</span>'
				: '<span style="font-size:12px;opacity:.6;">Thanks — noted.</span>'));
	}).fail(function () {
		bar.html('<span style="font-size:12px;opacity:.6;">Thanks — noted.</span>');
	});
	jawnosGestureForget(turn);
});

// ---- the guide that acts --------------------------------------------------

// The page action a turn ran, keyed by turn uuid, so a thumbs on the answer can
// offer that same control for approval without re-reading the conversation. A
// fill/type action is never a gesture, so only a press/key/select/focus/hover/
// scroll is kept.
var jawnos_gesture_actions = {};
function jawnosGestureRemember(turn, action) {
	if (!turn || !action || action.action !== 'page') { return; }
	var op = String(action.do || action.operation || '').toLowerCase();
	if (!/^(?:press|click|key|select|focus|hover|scroll)$/.test(op)) { return; }
	jawnos_gesture_actions[turn] = action;
}
function jawnosGestureAction(turn) { return turn ? (jawnos_gesture_actions[turn] || null) : null; }
function jawnosGestureForget(turn) { if (turn) { delete jawnos_gesture_actions[turn]; } }

function helpActionLabel(a) {
	if (a.action === 'find') { return 'Searching for “' + (a.query || '') + '”…'; }
	if (a.action === 'lookup') { return 'Looking up “' + (a.query || '') + '” in your records…'; }
	if (a.action === 'open_app') { return 'Opening ' + (a.app || 'the app') + '…'; }
	if (a.action === 'open_url') { return 'Opening ' + (a.url || 'the address') + '…'; }
	if (a.action === 'browser') {
		var b_op = String(a.do || 'read').replace(/_/g, ' ');
		if (b_op === 'read') { return 'Reading the browser page…'; }
		if (b_op === 'click') { return 'Clicking “' + (a.target || 'the control') + '”…'; }
		if (b_op === 'hover') { return 'Hovering “' + (a.target || 'the control') + '”…'; }
		if (b_op === 'fill' || b_op === 'type' || b_op === 'select') { return 'Working the browser form…'; }
		if (b_op === 'key') { return 'Pressing ' + (a.key || 'a key') + '…'; }
		if (b_op === 'search') { return 'Searching the web…'; }
		if (b_op === 'sitemap') { return 'Checking the site\'s sitemap…'; }
		if (b_op === 'open') { return 'Opening ' + (a.url || 'the address') + '…'; }
		return 'Working in the browser…';
	}
	if (a.action === 'screen_context') { return 'Reading the screen…'; }
	if (a.action === 'accessibility_action') {
		var screen_op = String(a.do || 'read').replace(/_/g, ' ');
		if (screen_op === 'click') { return 'Clicking “' + (a.resource_id || 'the screen item') + '”…'; }
		if (screen_op === 'set text') { return 'Typing on the screen…'; }
		if (screen_op === 'scroll forward') { return 'Scrolling down…'; }
		if (screen_op === 'scroll backward') { return 'Scrolling up…'; }
		return 'Working on the screen…';
	}
	if (a.action === 'app_host') { return 'Putting ' + (a.character || 'this character') + ' in charge of ' + (a.app || 'the app') + '…'; }
	if (a.action === 'close_windows') { return 'Closing ' + (a.all ? 'the windows' : (a.app || 'the window')) + '…'; }
	if (a.action === 'window') { return 'Moving ' + (a.app || 'the window') + '…'; }
	if (a.action === 'video') { return 'Changing the video screen…'; }
	if (a.action === 'play_music') { return 'Looking for “' + (a.query || '') + '” to play…'; }
	if (a.action === 'show_place') { return 'Finding ' + (a.place || 'the place') + ' on the map…'; }
	if (a.action === 'where_when') { return 'Looking up where you were…'; }
	if (a.action === 'measure') { return 'Measuring…'; }
	if (a.action === 'money') { return 'Checking your accounts…'; }
	if (a.action === 'weather') { return 'Checking the weather…'; }
	if (a.action === 'history') { return 'Looking up that history…'; }
	if (a.action === 'person') { return 'Looking up ' + (a.query || 'that person') + '…'; }
	if (a.action === 'place') { return 'Looking up that place…'; }
	if (a.action === 'note') { return 'Reading your notes…'; }
	if (a.action === 'task') { return (String(a.mode || '').toLowerCase() === 'due') ? 'Checking what is due…' : 'Reading your tasks…'; }
	if (a.action === 'inventory_query') { return 'Reading ' + (a.app || 'that app') + ' in the inventory…'; }
	if (a.action === 'warehouse_query') { return 'Checking the shelf…'; }
	if (a.action === 'budget_query') { return 'Checking ' + (a.app || 'that app') + ' against its budget…'; }
	if (a.action === 'accounting_query') { return 'Reading the accounts…'; }
	if (a.action === 'market_query') { return 'Checking the shopping list…'; }
	if (a.action === 'email_query') { return 'Reading your mail…'; }
	if (a.action === 'gallery_query') { return 'Looking through your photos…'; }
	if (a.action === 'news_query') { return 'Checking the news…'; }
	if (a.action === 'store_query') { return 'Reading the till…'; }
	if (a.action === 'office_query') { return 'Reading your documents…'; }
	if (a.action === 'email_query') { return 'Reading your mail…'; }
	if (a.action === 'gallery_query') { return 'Looking through your photos…'; }
	if (a.action === 'news_query') { return 'Checking the news…'; }
	if (a.action === 'music_query') { return 'Checking the player…'; }
	if (a.action === 'people_query') { return 'Checking your people…'; }
	if (a.action === 'travel_query') { return 'Checking your travel fixes…'; }
	if (a.action === 'appointments_query') { return 'Reading your appointments…'; }
	if (a.action === 'studio_query') { return 'Checking the studio…'; }
	if (a.action === 'synth_query') { return 'Checking the Synth sounds…'; }
	if (a.action === 'phone_query') { return 'Reading your calls…'; }
	if (a.action === 'folders_query') { return 'Reading your folders…'; }
	if (a.action === 'health_query') { return 'Reading your health record…'; }
	if (a.action === 'chat_query') { return 'Reading your chats…'; }
	if (a.action === 'embedded_query') { return 'Reading your boards…'; }
	if (a.action === 'network_query') { return 'Reading your network…'; }
	if (a.action === 'security_query') { return 'Checking your security…'; }
	if (a.action === 'sound_query') { return 'Reading your sound…'; }
	if (a.action === 'power_query') { return 'Reading your power…'; }
	if (a.action === 'notifications_query') { return 'Reading your notifications…'; }
	if (a.action === 'stage_query') { return 'Reading your Stage scenes…'; }
	if (a.action === 'ide_query') { return 'Reading your IDE…'; }
	if (a.action === 'clock_query') { return 'Reading your clock…'; }
	if (a.action === 'workspace_query') { return 'Reading your workspaces…'; }
	if (a.action === 'agenda') { return (String(a.which || '').toLowerCase() === 'next') ? 'Checking your next appointment…' : 'Reading your calendar…'; }
	if (a.action === 'froggoli_quick') { return 'Finding the next thing…'; }
	if (a.action === 'shrobbes_stores') { return 'Checking the stores…'; }
	if (a.action === 'pillow_rest') { return 'Checking the week for rest…'; }
	if (a.action === 'president_record') { return 'Reading the record for the day…'; }
	if (a.action === 'sun_day') { return 'Reading the morning…'; }
	if (a.action === 'strawbeery_kitchen') { return 'Checking the kitchen…'; }
	if (a.action === 'jawn_house' || a.action === 'alien_outside') { return 'Reading the house brief…'; }
	if (a.action === 'leonard_wander') { return 'Finding the sunny spots…'; }
	if (a.action === 'appetite_wants') { return 'Checking the wish list…'; }
	if (a.action === 'canary_alerts') { return 'Checking what needs attention…'; }
	if (a.action === 'squirrelly_lost') { return 'Looking for the lost thing…'; }
	if (a.action === 'madam_quiet') { return 'Finding the quiet corner…'; }
	if (a.action === 'doctor_check') { return 'Reading the check-up…'; }
	if (a.action === 'scarapy_route') { return 'Working out the route…'; }
	if (a.action === 'lilys_boyfriend_company') { return 'Looking for company…'; }
	if (a.action === 'disoriented_cat_gentle') { return 'Taking it gently…'; }
	if (a.action === 'recall') { return 'Looking back through your records…'; }
	if (a.action === 'data') { return 'Reading your records…'; }
	if (a.action === 'media') {
		if (String(a.mode || '').toLowerCase() === 'drawing') { return 'Finding your last drawing…'; }
		if (String(a.mode || '').toLowerCase() === 'next') { return 'Finding the next episode…'; }
		return 'Counting your photos…';
	}
	if (a.action === 'app') { return 'Working with ' + (a.app || 'the app') + '…'; }
	if (a.action === 'remote') { return 'Telling ' + (a.machine || 'the machine') + '…'; }
	if (a.action === 'update') { return 'Changing “' + (a.app || a.title || 'the appointment') + '”…'; }
	if (a.action === 'schedule') { return 'Working out the schedule…'; }
	if (a.action === 'page') {
		var op = String(a.do || a.operation || 'read').toLowerCase();
		if (op === 'fill') { return 'Filling in the page…'; }
		if (op === 'press' || op === 'click') { return 'Pressing “' + (a.target || a.field || 'the button') + '”…'; }
		if (op === 'key') { return 'Pressing “' + (a.key || 'the key') + '”…'; }
		if (op === 'select') { return 'Choosing …'; }
		if (op === 'focus') { return 'Focusing …'; }
		if (op === 'hover') { return 'Pointing at …'; }
		if (op === 'scroll') { return 'Scrolling to …'; }
		if (op === 'describe' || op === 'list') { return 'Reading the controls on the page…'; }
		return 'Reading the page…';
	}
	if (a.action === 'undo') { return 'Putting the last change back…'; }
	if (a.action === 'stop') { return 'Stopping ' + (a.app || 'the appointment') + '…'; }
	if (a.action === 'delete') { return 'Finding the ' + (a.app || 'appointment') + ' to delete…'; }
	// A binding is a person-approved ability with its own name (volume, ...).
	// An action this switch does not name is that binding, not Gallery: the old
	// Gallery default was a lie for every binding, and it sent the person looking
	// in the wrong app.
	if (a.action === 'volume') { return 'Changing the volume…'; }
	return 'Working…';
}

// Execute one whitelisted action. Only ever calls known client functions; a
// model cannot reach past this switch. Reports back through cb(observation).
// Turn the person's words for a time ("in 3 hours", a date string, a raw ms)
// into a timestamp the stage route can store.
function helpResolveWhen(when) {
	if (when == null || when === '') { return Date.now(); }
	var s = String(when).trim().toLowerCase();
	if (/^\d{10,}$/.test(s)) { return parseInt(s, 10); }
	var m = /^in\s+(\d+)\s*(minute|min|hour|hr|day|week)s?$/.exec(s);
	if (m) {
		var n = parseInt(m[1], 10), u = m[2];
		var mult = (u.indexOf('min') === 0) ? 60000 : ((u.indexOf('hour') === 0 || u === 'hr') ? 3600000 : (u.indexOf('day') === 0 ? 86400000 : 604800000));
		return Date.now() + n * mult;
	}
	if (s === 'now') { return Date.now(); }
	var d = Date.parse(when);
	return isNaN(d) ? Date.now() : d;
}

// The server writes a turn row before the browser runs the action. A write has
// its result reported back here, fire-and-forget, so the row learns whether it
// worked and what it produced. A read needs no report.
function helpTurnOutcome(turn, payload) {
	if (!turn) { return; }
	payload = payload || {};
	$.post('/manager/help/outcome', {
		turn: turn, ok: payload.ok ? 1 : 0, app: payload.app || '',
		result_uuid: payload.result_uuid || '', outcome: payload.outcome || (payload.ok ? 'ran' : 'failed')
	});
}

// The proposal a "yes" will save. It lives with the surface that staged it: an
// associate keeps its own pointer on its panel, while the Help window keeps the
// shared one, so one associate's stage never becomes another's save.
function helpStagedPanel(panel) { return (panel && panel.data) ? panel : null; }
function helpStagedGet(panel) {
	var p = helpStagedPanel(panel);
	return p ? (p.data('staged') || null) : jawnos_help_last_staged;
}
function helpStagedSet(panel, uuid) {
	var p = helpStagedPanel(panel);
	if (p) { p.data('staged', uuid || null); } else { jawnos_help_last_staged = uuid || null; }
}
function helpStagedAlarmGet(panel) {
	var p = helpStagedPanel(panel);
	return p ? (p.data('staged_alarm') || null) : jawnos_help_last_alarm;
}
function helpStagedAlarmSet(panel, alarm) {
	var p = helpStagedPanel(panel);
	if (p) { p.data('staged_alarm', alarm || null); } else { jawnos_help_last_alarm = alarm || null; }
}

// A reminder's standalone Clock alarm carries the moment it is for, so it is set
// for a later day as well. The server makes the house-zone decision when it
// stages the appointment and hands back the dated alarm, which the screen posts
// as it is rather than recomputing anything from the browser clock.
function helpDoAction(a, cb, turn, panel) {
	a = a || {};
	if (a.action === 'open_app') {
		// The start menu is not a window; open it with its own toggle instead of
		// asking appWindowOpener for a window that does not exist.
		if (a.app && /^(?:start[\s_-]*menu|start)$/i.test(a.app) && typeof startMenuToggle === 'function') {
			if ($('#start_menu').attr('toggled') !== 'open') { startMenuToggle({ source: 'guide' }); }
			cb('Opened the start menu.', 'Done — I opened the start menu.', { ok: true });
			return;
		}
		var open = function () {
			if (a.app && typeof appWindowOpener === 'function') { appWindowOpener(a.app, Date.now(), { visible: 'yes' }); }
			cb('Opened the ' + (a.app || '') + ' window.', 'Done — I opened ' + (a.app || 'the app') + '.', { ok: true });
		};
		if (!a.app) { open(); return; }
		// a thing the person hid is not opened here unless its padlock is open at home
		$.get('/manager/help/permitted', { app: a.app }, function (r) {
			if (r && r.permitted === 0) { cb('That app is hidden here, so I left it shut.', 'That one is hidden here — I left it shut.', { ok: false }); return; }
			open();
		}).fail(open);
		return;
	}
	if (a.action === 'app_host') {
		// A character can be put in charge of an app: the Guide takes that face
		// and voice whenever the app is in front. With no character named, "you"
		// is the character on the glass right now. The Guide route owns the
		// assignment; its reply is the same shape the app-follow reads.
		if (!a.app) { cb('I did not catch which app.', '', { ok: false }); return; }
		var speaker = '';
		if (!a.character && typeof thejawnCompanionCharacterId === 'function') {
			speaker = thejawnCompanionCharacterId() || '';
		}
		$.post('/manager/intelligence/guide', { op: 'app_host', app: a.app, value: a.character || speaker || '' }, function (r) {
			if (!r || typeof r !== 'object' || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not put anyone in charge of that app.', '', { ok: false }); return; }
			var name = r.name || a.character || 'the character';
			var app = r.app || a.app;
			if (typeof thejawnCompanionAdoptCharacter === 'function') {
				thejawnCompanionAdoptCharacter(r);
			}
			else if (typeof thejawnCompanionApplyPersona === 'function') {
				thejawnCompanionApplyPersona({
					id: String(r.id || r.character || a.character || ''),
					name: String(r.name || a.character || ''),
					role: String(r.role || ''),
					selfDescription: String(r.self_description == null ? '' : r.self_description),
					agenda: (r.agenda && typeof r.agenda.length === 'number') ? r.agenda : []
				});
			}
			cb('Put ' + name + ' in charge of the ' + app + ' app.', 'Done — ' + name + ' is in charge of the ' + app + ' app.', { ok: true });
		}).fail(function () { cb('I could not put anyone in charge of that app.', '', { ok: false }); });
		return;
	}
	if (a.action === 'close_windows') {
		// The stack helper is jawnAppWindowsCloseAll(app): an empty app
		// closes every window in the tab. (appWindowsCloseAll is the console
		// command's name, not a global; checking it made this verb always
		// decline.) A build without the helper declines rather than
		// pretending a window was shut.
		if (typeof jawnAppWindowsCloseAll === 'function') {
			var target = a.all ? '' : (a.app || '');
			var closed = a.all ? 'the open windows' : (a.app ? ('the ' + a.app + ' window') : 'the window');
			try {
				var presses = jawnAppWindowsCloseAll(target);
				if (!presses) { cb('There is no such window to close.', '', { ok: false }); return; }
				cb('Closed ' + closed + '.', 'Done — I closed ' + closed + '.', { ok: true });
			} catch (e) { cb('I could not close that window.', '', { ok: false }); }
			return;
		}
		cb('I cannot close windows from here yet.', '', { ok: false });
		return;
	}
	if (a.action === 'window') {
		if (typeof jawnosGuideWindowAction !== 'function') { cb('I cannot move windows from here yet.', '', { ok: false }); return; }
		var wr = jawnosGuideWindowAction(a.app || '', a.do || a.action || '');
		if (!wr || !wr.ok) { cb((wr && wr.error) || 'I could not move that window.', '', { ok: false }); return; }
		var wapp = wr.app || a.app || '';
		var wname = wapp ? ((typeof format_name === 'function') ? format_name(wapp) : wapp) : 'the window';
		var wverb = {
			left: 'Moved ' + wname + ' to the left half of the screen',
			right: 'Moved ' + wname + ' to the right half of the screen',
			maximize: 'Maximized ' + wname,
			restore: 'Restored ' + wname,
			minimize: 'Minimized ' + wname,
			fullscreen: 'Put ' + wname + ' in full screen',
			exit_fullscreen: 'Took ' + wname + ' out of full screen',
			activate: 'Brought ' + wname + ' to the front'
		}[wr.do] || ('Moved ' + wname);
		cb(wverb + '.', 'Done — ' + wverb + '.', { ok: true });
		return;
	}
	if (a.action === 'video') {
		if (typeof jawnosGuideVideoFullscreen !== 'function') { cb('I cannot change the video from here yet.', '', { ok: false }); return; }
		var vdo = String(a.do || a.action || 'fullscreen').toLowerCase();
		var von = !/^(?:exit|leave|off|out|unfullscreen)/.test(vdo) && !(a.on === 0 || a.on === false || a.value === 0 || a.value === '0' || a.value === 'off');
		var vr = jawnosGuideVideoFullscreen(von);
		if (!vr || !vr.ok) { cb((vr && vr.error) || 'I could not change the video full screen.', '', { ok: false }); return; }
		if (von) { cb('Put the video in full screen.', 'Done — the video fills the screen.', { ok: true }); }
		else { cb('Left full screen.', 'Done — left full screen.', { ok: true }); }
		return;
	}
	if (a.action === 'mute_toggle') {
		// Flip this machine's output mute: read the live state, then set the
		// opposite (the sound route sets an explicit value, never a toggle).
		$.get('/manager/sound_status', function (st) {
			var out = st && st.output;
			if (!out) { cb('I could not read the sound devices here.', '', { ok: false }); return; }
			var want = out.muted ? 0 : 1;
			$.post('/manager/sound/mute', { kind: 'output', id: out.id || '', mute: want }, function (r) {
				if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not change the mute here.', '', { ok: false }); return; }
				cb(want ? 'Muted.' : 'Unmuted.', want ? 'Done — muted.' : 'Done — unmuted.', { ok: true });
			}, 'json').fail(function () { cb('I could not change the mute here.', '', { ok: false }); });
		}, 'json').fail(function () { cb('I could not read the sound devices here.', '', { ok: false }); });
		return;
	}
	if (a.action === 'open_gallery') {
		var show = function (apps, search_term) {
			var waits = [];
			if (apps && apps.length) {
				// scoping to apps shows their albums; the app name is the reliable key,
				// because a free-text search is literal and would miss e.g. "george
				// michael" against an app actually called george_michael
				waits.push(settingSetter({ app: 'gallery', setting: 'apps', value: JSON.stringify(apps) }));
				waits.push(settingSetter({ app: 'gallery', setting: 'search', value: '' }));
			}
			else if (search_term) {
				waits.push(settingSetter({ app: 'gallery', setting: 'search', value: search_term }));
			}
			$.when.apply($, waits).always(function () {
				if (typeof appWindowOpener === 'function') { appWindowOpener('gallery', Date.now(), { visible: 'yes' }); }
				var what = (apps && apps.length) ? ('the “' + apps.join('” and “') + '” photos') : (search_term ? ('what I found for “' + search_term + '”') : 'the Gallery');
				cb('Opened Gallery to ' + what + '. The person can see them now.', 'Done — here are ' + what + '.', { ok: true });
			});
		};
		// resolve plain names (one or several) to real app names first, so the
		// person's own words find the apps that exist
		var resolve = function (names, done) {
			names = (names || []).map(function (n) {
				// the model sometimes sends {name:...} objects where the schema says
				// plain strings; take the name out, or “friends” becomes the literal
				// “[object Object]” and the gallery opens on nothing
				return (n && typeof n === 'object') ? (n.name || n.app || '') : n;
			}).filter(function (n) { return n && n.length; });
			if (!names.length) { done([]); return; }
			var found = [], pending = names.length;
			names.forEach(function (n) {
				$.get('/manager/help/find', { q: n }, function (r) {
					if (r.apps && r.apps.length) { found.push(r.apps[0].app); }
					if (--pending === 0) { done(found); }
				}).fail(function () { if (--pending === 0) { done(found); } });
			});
		};
		if (a.apps && a.apps.length) { show(a.apps, null); }
		else if (a.app) {
			// an explicit app still has to be permitted here (not hidden, or at home unlocked)
			$.get('/manager/help/permitted', { app: a.app }, function (r) {
				if (r && r.permitted === 0) { cb('That is hidden here, so I left it shut.', 'That one is hidden here — I left it shut.', { ok: false }); return; }
				show([a.app], null);
			}).fail(function () { show([a.app], null); });
		}
		else if (a.names && a.names.length) { resolve(a.names, function (found) { found.length ? show(found, null) : show(null, a.names.join(' ')); }); }
		else if (a.search) { resolve([a.search], function (found) { found.length ? show(found, null) : show(null, a.search); }); }
		else { show(null, null); }
		return;
	}
	if (a.action === 'find') {
		$.get('/manager/help/find', { q: a.query || '' }, function (r) {
			var apps = (r.apps || []).map(function (x) { return x.app + ' (' + x.count + ')'; }).join(', ');
			var files = (r.files || []).slice(0, 8).join(', ');
			cb('Found ' + (r.count || 0) + ' record(s)' + (apps ? (' in apps: ' + apps) : '') + (files ? ('; files: ' + files) : '') + '.', '', { ok: true });
		}).fail(function () { cb('The search failed.', '', { ok: false }); });
		return;
	}
	if (a.action === 'lookup') {
		$.get('/manager/help/lookup', { q: a.query || '' }, function (r) {
			if (!r || r.ok === 0) { cb((r && r.error) || 'I could not look that up.', '', { ok: false }); return; }
			var rows = (r.rows || []).slice(0, 8);
			if (!rows.length) { cb('I found nothing in your records for “' + (a.query || '') + '”.', '', { ok: true }); return; }
			var bits = rows.map(function (x) { return (x.source || 'record') + (x.app ? (' “' + x.app + '”') : '') + ': ' + (x.text || ''); });
			cb('Records: ' + bits.join(' | ') + '.', '', { ok: true });
		}).fail(function () { cb('I could not look that up.', '', { ok: false }); });
		return;
	}
	if (a.action === 'create') {
		// the server reads the time the same way the clock does - dates, relative
		// phrases and the guide's own fallback - so the raw words go across, not a
		// client-side guess
		$.post('/manager/help/stage', { app: a.app || '', app_uuid: a.app_uuid || '', title: a.title || '', notes: a.notes || '', timestamp: a.when || '', type: a.type || '', duration: a.duration || '' }, function (r) {
			if (r && r.ask) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb(r.ask, r.ask, { ok: false }); return; }
			if (!r || !r.staged) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not stage that.', '', { ok: false }); return; }
			helpTurnOutcome(turn, { ok: 1, app: a.app, result_uuid: r.staged, outcome: 'staged' });
			var when_text = r.timestamp ? (' for ' + new Date(parseInt(r.timestamp, 10)).toLocaleString()) : '';
			var who = a.title || a.app || '';
			// The Confirmation Requirement tick: off means the proposal is saved
			// the moment it is made, so promote it here instead of asking
			if (typeof assistantConfirmRequired === 'function' && !assistantConfirmRequired()) {
				$.post('/manager/help/promote', { uuid: r.staged }, function (p) {
					if (p && p.error) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not save that: ' + p.error, '', { ok: false }); return; }
					helpTurnOutcome(turn, { ok: 1, result_uuid: p.uuid, outcome: 'confirmed' });
					cb('Saved a "' + who + '" appointment' + when_text + '.', 'Done - it is saved.', { ok: true, outcome: 'confirmed' });
				}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I staged it but could not save it.', '', { ok: false }); });
				return;
			}
			helpStagedSet(panel, r.staged);
			cb('Staged a "' + who + '" appointment' + when_text + '. It is NOT saved yet.',
				(typeof a.text === 'string' && a.text.length) ? a.text : 'I have staged it - say yes and I will save it.',
				{ ok: true, staged: true, outcome: 'staged' });
		}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not stage that.', '', { ok: false }); });
		return;
	}
	if (a.action === 'remind') {
		// a reminder is a start appointment plus the clock alarm that makes it
		// fire: stage it through create's route, then set the alarm only once the
		// proposal is saved
		var text = a.text || a.title || '';
		if (!text) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I did not catch what to remind you about.', '', { ok: false }); return; }
		$.post('/manager/help/stage', { app: a.app || '', title: text, notes: a.notes || '', timestamp: a.when || '', type: 'start' }, function (r) {
			if (r && r.ask) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb(r.ask, r.ask, { ok: false }); return; }
			if (!r || !r.staged) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not stage that reminder.', '', { ok: false }); return; }
			helpTurnOutcome(turn, { ok: 1, app: a.app, result_uuid: r.staged, outcome: 'staged' });
			var at = new Date(parseInt(r.timestamp, 10));
			// the server already worked out, in the house zone, the alarm's hour,
			// minute, date and exact moment; the screen posts that object as it is
			// rather than read its own clock
			var alarm = (r && r.alarm) || null;
			var set_alarm = function () {
				if (!alarm) {
					cb('Reminder set: ' + text + ' at ' + at.toLocaleString() + '. The appointment will remind you then.',
						'Done - I will remind you then.', { ok: true });
					return;
				}
				$.post('/manager/clock/alarm', alarm, function () {
					cb('Reminder set: ' + text + ' at ' + at.toLocaleString() + '.', 'Done - I will remind you.', { ok: true });
				}).fail(function () {
					cb('Saved the reminder, but the alarm did not set.', 'Done - the reminder is saved.', { ok: true });
				});
			};
			if (typeof assistantConfirmRequired === 'function' && !assistantConfirmRequired()) {
				$.post('/manager/help/promote', { uuid: r.staged }, function (p) {
					if (p && p.error) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not save that: ' + p.error, '', { ok: false }); return; }
					helpTurnOutcome(turn, { ok: 1, result_uuid: (p.uuid || r.staged), outcome: 'confirmed' });
					set_alarm();
				}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I staged it but could not save it.', '', { ok: false }); });
				return;
			}
			helpStagedSet(panel, r.staged);
			helpStagedAlarmSet(panel, alarm);
			cb(alarm
				? ('Staged a reminder to "' + text + '" for ' + at.toLocaleString() + '. It is NOT saved yet.')
				: ('Staged a reminder to "' + text + '" for ' + at.toLocaleString() + '. The appointment will remind you then. It is NOT saved yet.'),
				'I have staged it - say yes and I will save it.', { ok: true, staged: true, outcome: 'staged' });
		}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not stage that reminder.', '', { ok: false }); });
		return;
	}
	if (a.action === 'promote') {
		if (!helpStagedGet(panel)) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('There is nothing staged to save.', '', { ok: false }); return; }
		var id = helpStagedGet(panel);
		var alarm = helpStagedAlarmGet(panel);
		helpStagedAlarmSet(panel, null);
		$.post('/manager/help/promote', { uuid: id }, function (r) {
			helpStagedSet(panel, null);
			if (r && r.error) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not save that: ' + r.error, '', { ok: false }); return; }
			helpTurnOutcome(turn, { ok: 1, app: a.app, result_uuid: (r.uuid || id), outcome: 'confirmed' });
			if (r && r.kind === 'update') {
				cb('Done - ' + (r.summary || 'I made the change') + '. Say "undo that" to put it back.', 'Done - ' + (r.summary || 'I made the change') + '.', { ok: true, outcome: 'confirmed' });
				return;
			}
			if (alarm) { $.post('/manager/clock/alarm', alarm, function () { }); }
			cb('Saved it as a real appointment.', 'Done - it is saved.', { ok: true, outcome: 'confirmed' });
		}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not save that.', '', { ok: false }); });
		return;
	}
	if (a.action === 'discard') {
		if (!helpStagedGet(panel)) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('There is nothing staged to drop.', '', { ok: false }); return; }
		var drop = helpStagedGet(panel);
		$.post('/manager/help/discard', { uuid: drop }, function () {
			helpStagedSet(panel, null);
			helpStagedAlarmSet(panel, null);
			helpTurnOutcome(turn, { ok: 1, result_uuid: drop, outcome: 'discarded' });
			cb('Dropped the staged appointment.', 'Done - I threw it away.', { ok: true });
		}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not drop that.', '', { ok: false }); });
		return;
	}
	if (a.action === 'schedule') {
		// a schedule the Guide could not read on the first pass: the appointment or
		// bill is already made and the token names it, so this only writes repeats
		$.post('/manager/help/schedule', { token: a.token || '', text: a.text || '' }, function (r) {
			if (!r || r.error) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb((r && r.error) || 'I could not apply that schedule.', 'I could not apply that schedule.', { ok: false }); return; }
			if (r.ask) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb(r.ask, r.ask, { ok: false }); return; }
			helpTurnOutcome(turn, { ok: 1, app: a.app, result_uuid: (r.uuid || r.staged || r.promoted) });
			var summary = r.summary || ('scheduled ' + (r.count || 0) + ' more');
			cb(summary + '.', 'Done - ' + summary + '.', { ok: true });
		}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not apply that schedule.', '', { ok: false }); });
		return;
	}
	if (a.action === 'update') {
		// a change to an appointment that already exists: the server resolves the
		// appointment and the fields, and stages the change as a proposal
		$.post('/manager/help/update', { app: a.app || '', app_uuid: a.app_uuid || '', title: a.title || '', delay: a.delay || '', when: a.when || '', duration: a.duration || '', notes: a.notes || '' }, function (r) {
			if (r && r.ask) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb(r.ask, r.ask, { ok: false }); return; }
			if (!r || r.error) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not change that: ' + ((r && r.error) || 'no such appointment') + '.', 'I could not make that change.', { ok: false }); return; }
			helpTurnOutcome(turn, { ok: 1, result_uuid: r.staged, outcome: 'staged' });
			var what = r.summary || ('change ' + (r.app || a.app || 'the appointment'));
			if (typeof assistantConfirmRequired === 'function' && !assistantConfirmRequired()) {
				$.post('/manager/help/promote', { uuid: r.staged }, function (p) {
					if (p && p.error) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not change that: ' + p.error, '', { ok: false }); return; }
					helpTurnOutcome(turn, { ok: 1, result_uuid: (p.uuid || r.staged), outcome: 'confirmed' });
					cb('Done - ' + what + '. Say "undo that" to put it back.', 'Done - ' + what + '.', { ok: true, outcome: 'confirmed' });
				}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I staged the change but could not save it.', '', { ok: false }); });
				return;
			}
			helpStagedSet(panel, r.staged);
			cb('I will ' + what + '. It is NOT changed yet.', 'I have staged it - say yes and I will change it.', { ok: true, staged: true, outcome: 'staged' });
		}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not change that.', '', { ok: false }); });
		return;
	}
	if (a.action === 'undo') {
		$.post('/manager/help/undo', {}, function (r) {
			if (!r || !r.ok) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb((r && r.error) || 'There is nothing to undo.', 'There is nothing to undo.', { ok: false }); return; }
			helpTurnOutcome(turn, { ok: 1, outcome: 'undone' });
			cb('Put it back - ' + (r.summary || 'the last change was undone') + '.', 'Done - I put it back.', { ok: true });
		}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not undo that.', '', { ok: false }); });
		return;
	}
	if (a.action === 'stop') {
		// a stop acts at once (not staged): the server stops what the app has running
		$.post('/manager/help/stop', { app: a.app || '', app_uuid: a.app_uuid || '', when: a.when || '', title: a.title || '' }, function (r) {
			if (r && r.ask) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb(r.ask, r.ask, { ok: false }); return; }
			if (!r || !r.ok) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb((r && r.error) || 'There was nothing running to stop.', 'There is nothing running to stop.', { ok: false }); return; }
			helpTurnOutcome(turn, { ok: 1, app: a.app, result_uuid: (r.uuid || r.staged || r.promoted) });
			cb('Done - ' + (r.summary || 'stopped it') + '. Say "undo that" to put it back.', 'Done - ' + (r.summary || 'stopped it') + '.', { ok: true });
		}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not stop that.', '', { ok: false }); });
		return;
	}
	if (a.action === 'delete') {
		$.post('/manager/help/delete', { app: a.app || '', app_uuid: a.app_uuid || '', title: a.title || '', when: a.when || '', which: a.which || '' }, function (r) {
			if (r && r.ask) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb(r.ask, r.ask, { ok: false }); return; }
			if (!r || r.error) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not find that appointment: ' + ((r && r.error) || 'not found') + '.', 'I could not find that one.', { ok: false }); return; }
			helpTurnOutcome(turn, { ok: 1, result_uuid: r.staged, outcome: 'staged' });
			var what = r.summary || ('delete the ' + (r.app || a.app || '') + ' appointment');
			if (typeof assistantConfirmDeleteRequired === 'function' ? !assistantConfirmDeleteRequired() : (typeof assistantConfirmRequired === 'function' && !assistantConfirmRequired())) {
				$.post('/manager/help/promote', { uuid: r.staged }, function (p) {
					if (p && p.error) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not delete that: ' + p.error, '', { ok: false }); return; }
					helpTurnOutcome(turn, { ok: 1, result_uuid: (p.uuid || r.staged), outcome: 'confirmed' });
					cb('Done - ' + what + '.', 'Done - ' + what + '.', { ok: true, outcome: 'confirmed' });
				}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I staged the delete but could not carry it out.', '', { ok: false }); });
				return;
			}
			helpStagedSet(panel, r.staged);
			cb('I will ' + what + '. It is NOT deleted yet.', 'I have staged it - say yes and I will delete it.', { ok: true, staged: true, outcome: 'staged' });
		}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not do that.', '', { ok: false }); });
		return;
	}
	if (a.action === 'generate') {
		var kind = (a.kind === 'audio' || a.kind === 'video') ? a.kind : 'image';
		$.post('/manager/help/generate', { kind: kind, prompt: a.prompt || '', app: a.app || '' }, function (r) {
			if (!r || !r.ok) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb((r && r.error) || 'I could not make that.', 'I could not make that.', { ok: false }); return; }
			helpTurnOutcome(turn, { ok: 1, app: (r.app || a.app), result_uuid: (r.uuid || r.staged || r.promoted) });
			var where = r.unclaimed ? '; it waits in the Camera pool to be filed' : (' onto “' + (r.app || 'the appointment') + '”');
			cb('Made ' + kind + ' with ' + (r.model || 'the agent') + where + '.', 'Done - I made it.', { ok: true });
		}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not make that.', 'I could not make that.', { ok: false }); });
		return;
	}
	if (a.action === 'show_place') {
		$.get('/manager/help/place', { q: a.place || '' }, function (r) {
			if (!r || r.error || !r.latitude) { cb((r && r.error) || ('I have no place called “' + (a.place || '') + '” measured yet.'), '', { ok: false }); return; }
			var lat = parseFloat(r.latitude), lon = parseFloat(r.longitude);
			if (!$('#travel_campus').length && typeof appWindowOpener === 'function') { appWindowOpener('travel', Date.now(), { visible: 'yes' }); }
			var tries = 0;
			var centre = function () {
				var engine = (typeof travelMapEngine === 'function') ? travelMapEngine() : null;
				// the viewer frames itself once, on its first render; wait for that so our
				// focus is the one that sticks rather than being overwritten a beat later
				var framed = (typeof travelFramed === 'undefined') ? true : travelFramed;
				if (engine && framed) {
					var place_point = function () {
						engine.setPoints([{ lat: lat, lon: lon, label: r.place || a.place || '', colour: '#e23b3b' }]);
						engine.focusOn(lat, lon);
						engine.draw();
					};
					place_point();
					setTimeout(place_point, 900);
					var extra = (r.count > 1) ? (' — the middle of ' + r.count + ' places named for it') : '';
					cb('Centred the map on ' + (r.place || a.place) + extra + '.', 'Here is ' + (r.place || a.place) + ' on the map.', { ok: true });
					return;
				}
				if (++tries < 40) { setTimeout(centre, 250); }
				else { cb('I opened Travel but the map was not ready to centre.', '', { ok: false }); }
			};
			setTimeout(centre, 300);
		}).fail(function () { cb('I could not look that place up.', '', { ok: false }); });
		return;
	}
	if (a.action === 'where_when') {
		$.get('/manager/help/where', { when: a.when || '' }, function (r) {
			if (!r || r.error) { cb((r && r.error) || 'I could not read that time.', '', { ok: false }); return; }
			if (!r.found) { cb('I have no place fix recorded for ' + (a.when || 'that time') + '.', '', { ok: true }); return; }
			var text = 'The nearest fix before then was at ' + r.at + (r.place ? (', by ' + r.place) : '') + ' (' + r.latitude + ', ' + r.longitude + ').';
			cb(text, text, { ok: true });
		}).fail(function () { cb('I could not look that up.', '', { ok: false }); });
		return;
	}
	if (a.action === 'measure') {
		$.get('/manager/help/measure', { measure: a.measure || '', period: a.period || 'month', target: a.target || '', when: a.when || '', reading: a.reading || '' }, function (r) {
			if (!r || r.error) { cb((r && r.error) || 'I could not measure that.', '', { ok: false }); return; }
			cb(r.text || 'I measured nothing.', r.text || '', { ok: true });
		}).fail(function () { cb('I could not measure that.', '', { ok: false }); });
		return;
	}
	if (a.action === 'weather') {
		$.get('/manager/help/weather', { when: a.when || 'now', where: a.where || '', what: a.what || 'now' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the forecast.', '', { ok: false }); return; }
			cb(r.speech || 'I have no forecast.', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the forecast.', '', { ok: false }); });
		return;
	}
	if (a.action === 'history') {
		$.get('/manager/help/history', { query: a.query || '', which: a.which || 'last', kind: a.kind || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not find that.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not look that up.', '', { ok: false }); });
		return;
	}
	if (a.action === 'person') {
		$.get('/manager/help/person', { query: a.query || '', field: a.field || 'who' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not find that person.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not look that person up.', '', { ok: false }); });
		return;
	}
	if (a.action === 'place') {
		$.get('/manager/help/whereabout', { mode: a.mode || 'where', period: a.period || 'today' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not find that place.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not look that place up.', '', { ok: false }); });
		return;
	}
	if (a.action === 'note') {
		$.get('/manager/help/note', { query: a.query || '', period: a.period || '', last: a.last ? 1 : '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not find that note.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not find that note.', '', { ok: false }); });
		return;
	}
	if (a.action === 'task') {
		$.get('/manager/help/task', { mode: a.mode || 'open', app: a.app || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your tasks.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your tasks.', '', { ok: false }); });
		return;
	}
	if (a.action === 'inventory_query') {
		$.get('/manager/help/inventory_query', { app: a.app || '', mode: a.mode || '', display: a.display || '', calc: a.calc || '', length: a.length || '', scope: a.scope || '', movement: a.movement || '', period: a.period || '', count: a.count || '', timestamp: a.timestamp || '', from: a.from || '', to: a.to || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read that inventory.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read that inventory.', '', { ok: false }); });
		return;
	}
	if (a.action === 'warehouse_query') {
		$.get('/manager/help/warehouse_query', { mode: a.mode || '', item: a.item || '', place: a.place || '', search: a.search || '', vendor: a.vendor || '', period: a.period || '', target: a.target || '', count: a.count || '', under: a.under || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the warehouse.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the warehouse.', '', { ok: false }); });
		return;
	}
	if (a.action === 'budget_query') {
		$.get('/manager/help/budget_query', { app: a.app || '', mode: a.mode || '', display: a.display || '', length: a.length || '', scope: a.scope || '', period: a.period || '', count: a.count || '', movement: a.movement || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read that budget.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read that budget.', '', { ok: false }); });
		return;
	}
	if (a.action === 'accounting_query') {
		$.get('/manager/help/accounting_query', { mode: a.mode || '', account: a.account || '', vendor: a.vendor || '', app: a.app || '', project: a.project || '', movement: a.movement || '', group: a.group || '', period: a.period || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the accounts.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the accounts.', '', { ok: false }); });
		return;
	}
	if (a.action === 'market_query') {
		$.get('/manager/help/market_query', { mode: a.mode || '', item: a.item || '', search: a.search || '', vendor: a.vendor || '', list: a.list || '', kind: a.kind || '', code: a.code || '', category: a.category || '', period: a.period || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the shopping list.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the shopping list.', '', { ok: false }); });
		return;
	}
	if (a.action === 'email_query') {
		$.get('/manager/help/email_query', { mode: a.mode || '', folder: a.folder || '', q: a.q || '', search: a.search || '', from: a.from || '', uuid: a.uuid || '', thread: a.thread || '', period: a.period || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your mail.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your mail.', '', { ok: false }); });
		return;
	}
	if (a.action === 'gallery_query') {
		$.get('/manager/help/gallery_query', { mode: a.mode || '', kind: a.kind || '', album: a.album || '', search: a.search || '', period: a.period || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the gallery.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the gallery.', '', { ok: false }); });
		return;
	}
	if (a.action === 'news_query') {
		$.get('/manager/help/news_query', { mode: a.mode || '', category: a.category || '', q: a.q || '', search: a.search || '', uuid: a.uuid || '', period: a.period || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the news.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the news.', '', { ok: false }); });
		return;
	}
	if (a.action === 'office_query') {
		$.get('/manager/help/office_query', { mode: a.mode || '', kind: a.kind || '', status: a.status || '', visibility: a.visibility || '', owner: a.owner || '', q: a.q || '', search: a.search || '', title: a.title || '', uuid: a.uuid || '', version: a.version || '', variable: a.variable || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the documents.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the documents.', '', { ok: false }); });
		return;
	}
	if (a.action === 'email_query') {
		$.get('/manager/help/email_query', { mode: a.mode || '', folder: a.folder || '', q: a.q || '', search: a.search || '', from: a.from || '', uuid: a.uuid || '', thread: a.thread || '', period: a.period || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your mail.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your mail.', '', { ok: false }); });
		return;
	}
	if (a.action === 'gallery_query') {
		$.get('/manager/help/gallery_query', { mode: a.mode || '', kind: a.kind || '', album: a.album || '', search: a.search || '', period: a.period || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the gallery.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the gallery.', '', { ok: false }); });
		return;
	}
	if (a.action === 'news_query') {
		$.get('/manager/help/news_query', { mode: a.mode || '', category: a.category || '', q: a.q || '', search: a.search || '', uuid: a.uuid || '', period: a.period || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the news.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the news.', '', { ok: false }); });
		return;
	}
	if (a.action === 'store_query') {
		$.get('/manager/help/store_query', { mode: a.mode || '', item: a.item || '', search: a.search || '', q: a.q || '', order: a.order || '', customer: a.customer || '', cx: a.cx || '', uuid: a.uuid || '', period: a.period || '', group: a.group || '', type: a.type || '', category: a.category || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the store.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the store.', '', { ok: false }); });
		return;
	}
	if (a.action === 'music_query') {
		$.get('/manager/help/music_query', { mode: a.mode || '', setting: a.setting || '', index: a.index || '', name: a.name || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the player.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the player.', '', { ok: false }); });
		return;
	}
	if (a.action === 'people_query') {
		$.get('/manager/help/people_query', { mode: a.mode || '', name: a.name || '', q: a.q || '', search: a.search || '', group: a.group || '', relationship: a.relationship || '', which: a.which || '', days: a.days || '', period: a.period || '', app: a.app || '', uuid: a.uuid || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the People list.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the People list.', '', { ok: false }); });
		return;
	}
	if (a.action === 'travel_query') {
		$.get('/manager/help/travel_query', { mode: a.mode || '', place: a.place || '', from: a.from || '', q: a.q || '', search: a.search || '', period: a.period || '', when: a.when || '', count: a.count || '', timestamp: a.timestamp || '', app: a.app || '', brand: a.brand || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the travel fixes.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the travel fixes.', '', { ok: false }); });
		return;
	}
	if (a.action === 'appointments_query') {
		$.get('/manager/help/appointments_query', { mode: a.mode || '', period: a.period || '', app: a.app || '', person: a.person || '', place: a.place || '', project: a.project || '', club: a.club || '', q: a.q || '', search: a.search || '', type: a.type || '', status: a.status || '', uuid: a.uuid || '', group: a.group || '', start: a.start || '', end: a.end || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your appointments.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your appointments.', '', { ok: false }); });
		return;
	}
	if (a.action === 'studio_query') {
		$.get('/manager/help/studio_query', { mode: a.mode || '', name: a.name || '', q: a.q || '', search: a.search || '', setting: a.setting || '', index: a.index || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the studio.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the studio.', '', { ok: false }); });
		return;
	}
	if (a.action === 'synth_query') {
		$.get('/manager/help/synth_query', { mode: a.mode || '', family: a.family || '', name: a.name || '', preset: a.preset || '', q: a.q || '', search: a.search || '', control: a.control || '', index: a.index || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read the Synth library.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read the Synth library.', '', { ok: false }); });
		return;
	}
	if (a.action === 'phone_query') {
		$.get('/manager/help/phone_query', { mode: a.mode || '', person: a.person || '', number: a.number || '', q: a.q || '', search: a.search || '', uuid: a.uuid || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your calls.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your calls.', '', { ok: false }); });
		return;
	}
	if (a.action === 'chat_query') {
		$.get('/manager/help/chat_query', { mode: a.mode || '', person: a.person || '', name: a.name || '', phone: a.phone || '', thread: a.thread || '', uuid: a.uuid || '', q: a.q || '', search: a.search || '', kind: a.kind || '', section: a.section || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your chats.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your chats.', '', { ok: false }); });
		return;
	}
	if (a.action === 'embedded_query') {
		$.get('/manager/help/embedded_query', { mode: a.mode || '', name: a.name || '', device: a.device || '', chip_id: a.chip_id || '', edt: a.edt || '', purpose: a.purpose || '', type: a.type || '', q: a.q || '', search: a.search || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your boards.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your boards.', '', { ok: false }); });
		return;
	}
	if (a.action === 'folders_query') {
		$.get('/manager/help/folders_query', { mode: a.mode || '', id: a.id || '', job: a.job || '', uuid: a.uuid || '', path: a.path || '', folder: a.folder || '', dir: a.dir || '', host: a.host || '', machine: a.machine || '', q: a.q || '', search: a.search || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your folders.', '', { ok: false }); return; }
			// GuidePrivate contract: needs_fingerprint interrupts in the step
			// loop; ephemeral answers stay out of the long-term thread.
			cb(r.speech || '', r.speech || '', { ok: true, ephemeral: !!r.ephemeral, needs_fingerprint: !!r.needs_fingerprint });
		}).fail(function () { cb('I could not read your folders.', '', { ok: false }); });
		return;
	}
	if (a.action === 'network_query') {
		$.get('/manager/help/network_query', { mode: a.mode || '', name: a.name || '', q: a.q || '', search: a.search || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your network.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your network.', '', { ok: false }); });
		return;
	}
	if (a.action === 'health_query') {
		$.get('/manager/help/health_query', { mode: a.mode || '', q: a.q || '', search: a.search || '', symptom: a.symptom || '', kind: a.kind || '', zone: a.zone || '', person: a.person || '', period: a.period || '', days: a.days || '', count: a.count || '', timestamp: a.timestamp || '', unlock: a.unlock || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your health record.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true, ephemeral: !!r.ephemeral, needs_fingerprint: !!r.needs_fingerprint });
		}).fail(function () { cb('I could not read your health record.', '', { ok: false }); });
		return;
	}
	if (a.action === 'security_query') {
		$.get('/manager/help/security_query', { mode: a.mode || '', name: a.name || '', q: a.q || '', search: a.search || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your security.', '', { ok: false }); return; }
			// The private-core contract (GuidePrivate.pm): markers pass
			// through so the executor can interrupt on needs_fingerprint
			// and keep an ephemeral answer out of the long-term thread.
			cb(r.speech || '', r.speech || '', { ok: true, ephemeral: !!r.ephemeral, needs_fingerprint: !!r.needs_fingerprint });
		}).fail(function () { cb('I could not read your security.', '', { ok: false }); });
		return;
	}
	if (a.action === 'sound_query') {
		$.get('/manager/help/sound_query', { mode: a.mode || '', name: a.name || '', q: a.q || '', search: a.search || '', device: a.device || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your sound.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your sound.', '', { ok: false }); });
		return;
	}
	if (a.action === 'notifications_query') {
		$.get('/manager/help/notifications_query', { mode: a.mode || '', tag: a.tag || '', app: a.app || '', q: a.q || '', search: a.search || '', uuid: a.uuid || '', period: a.period || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your notifications.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your notifications.', '', { ok: false }); });
		return;
	}
	if (a.action === 'clock_query') {
		$.get('/manager/help/clock_query', { mode: a.mode || '', name: a.name || '', uuid: a.uuid || '', q: a.q || '', search: a.search || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your clock.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your clock.', '', { ok: false }); });
		return;
	}
	if (a.action === 'stage_query') {
		$.get('/manager/help/stage_query', { mode: a.mode || '', name: a.name || '', room: a.room || '', q: a.q || '', search: a.search || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your Stage scenes.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your Stage scenes.', '', { ok: false }); });
		return;
	}
	if (a.action === 'ide_query') {
		$.get('/manager/help/ide_query', { mode: a.mode || '', name: a.name || '', file: a.file || '', q: a.q || '', search: a.search || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your IDE.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your IDE.', '', { ok: false }); });
		return;
	}
	if (a.action === 'power_query') {
		$.get('/manager/help/power_query', { mode: a.mode || '', name: a.name || '', q: a.q || '', search: a.search || '', count: a.count || '', timestamp: a.timestamp || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your power.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your power.', '', { ok: false }); });
		return;
	}
	if (a.action === 'workspace_query') {
		// The desk in front is local to this screen: send the active desk, the
		// desks and this desk's roster with the read. A private window is never
		// sent, so the answer cannot name one even if the server guard missed it.
		var local = '';
		try {
			if (typeof jawnosShellLayout == 'function' && typeof jawnosShellActiveWorkspace == 'function') {
				var layout = jawnosShellLayout();
				var active = jawnosShellActiveWorkspace();
				var desks = $.map(layout.workspaces || [], function (ws) {
					return ws ? { id: ws.id, name: ws.name, kind: ws.kind, host: ws.host, host_name: ws.host_name } : null;
				});
				var windows = (active && typeof jawnosWorkspaceRoster == 'function') ? jawnosWorkspaceRoster(active.id) : [];
				var hidden = {};
				if ($('body').attr('data-private-mode') === 'yes') { windows = []; }
				else {
					$('.wind').each(function () {
						var win = $(this);
						if (win.attr('data-private') !== 'yes' && !win.find('[data-private="yes"]').length) { return; }
						hidden[(win.attr('app') || '') + '|' + (win.attr('data-terminal-id') || win.attr('data-window-id') || '')] = 1;
					});
					windows = $.grep(windows, function (w) { return !hidden[w.key]; });
				}
				// The read only needs the semantic fields; icons and share links would
				// make the GET body needlessly long and are not part of this answer.
				windows = $.map(windows || [], function (w) {
					if (!w || !w.app) { return null; }
					return {
						app: w.app, title: w.title || '', workspace: w.workspace || '',
						workspaces: w.workspaces || '', visible: w.visible || '',
						size: w.size || '', activity: w.activity || ''
					};
				});
				local = JSON.stringify({
					active: active ? { id: active.id, name: active.name } : null,
					desks: $.grep(desks, function (d) { return !!d; }),
					windows: windows
				});
			}
		} catch (e) { local = ''; }
		$.get('/manager/help/workspace_query', { mode: a.mode || '', desk: a.desk || '', machine: a.machine || '', app: a.app || '', q: a.q || '', search: a.search || '', count: a.count || '', timestamp: a.timestamp || '', since: a.since || '', local: local }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your workspaces.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your workspaces.', '', { ok: false }); });
		return;
	}
	if (a.action === 'agenda') {
		$.get('/manager/help/agenda', { period: a.period || '', which: a.which || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read your calendar.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read your calendar.', '', { ok: false }); });
		return;
	}
	if (/^(?:jawn_house|froggoli_quick|shrobbes_stores|pillow_rest|president_record|sun_day|strawbeery_kitchen|leonard_wander|appetite_wants|alien_outside|canary_alerts|squirrelly_lost|madam_quiet|doctor_check|scarapy_route|lilys_boyfriend_company|disoriented_cat_gentle)$/.test(a.action)) {
		$.get('/manager/help/cast', { tool: a.action, query: a.query || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read that.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read that.', '', { ok: false }); });
		return;
	}
	if (a.action === 'recall') {
		$.get('/manager/help/recall', { mode: a.mode || '', when: a.when || '', period: a.period || '', app: a.app || '', person: a.person || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not find that in your records.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not find that in your records.', '', { ok: false }); });
		return;
	}
	if (a.action === 'records') {
		$.get('/manager/help/records', { kind: a.kind || '', app: a.app || '', person: a.person || '', place: a.place || '', from: a.from || '', to: a.to || '', text: a.text || '', aggregate: a.aggregate || '', sort: a.sort || '', limit: a.limit || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read those records.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read those records.', '', { ok: false }); });
		return;
	}
	if (a.action === 'brief') {
		$.get('/manager/help/brief', {}, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not put a briefing together.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not put a briefing together.', '', { ok: false }); });
		return;
	}
	if (a.action === 'travel') {
		// the travel answers share the watch's resolver: a named moment, a drive,
		// the last departure from home, the nearest place, or place-to-place distance
		$.get('/manager/help/travel', { mode: a.mode || '', when: a.when || '', place: a.place || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not work that journey out.', '', { ok: false }); return; }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not work that journey out.', '', { ok: false }); });
		return;
	}
	if (a.action === 'media') {
		$.get('/manager/help/media', { mode: a.mode || 'count', query: a.query || a.album || a.show || '' }, function (r) {
			if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'I could not read that from your media.', '', { ok: false }); return; }
			// When Marker is already loaded, the drawing can be opened as well as named.
			if (r.session_uuid && typeof markerSessionOpen === 'function') { markerSessionOpen(r.session_uuid); }
			// A next-episode answer carries the ordered remainder; start it, then speak.
			if (r.play && r.play.length && typeof musicToggle === 'function') { musicToggle(r.play, 1); }
			cb(r.speech || '', r.speech || '', { ok: true });
		}).fail(function () { cb('I could not read that from your media.', '', { ok: false }); });
		return;
	}
	if (a.action === 'translate') {
		if (!a.text) { cb('I did not catch what to translate.', '', { ok: false }); return; }
		$.post('/manager/translate', { to: a.to || '', from: a.from || '', text: a.text, model: a.model || '' }, function (r) {
			if (!r || !r.ok) { cb((r && r.error) || 'I could not translate that.', '', { ok: false }); return; }
			var t = r.translation || '';
			cb('Translated into ' + (r.to.native || r.to.name) + ': ' + t, t, { ok: true });
		}).fail(function () { cb('I could not translate that.', '', { ok: false }); });
		return;
	}
	if (a.action === 'translate_page') {
		if (typeof jawnosTranslatePage !== 'function') { cb('The translator is not loaded in this window.', '', { ok: false }); return; }
		cb('Translating this window into ' + (a.to || 'the chosen language') + '…', '', { ok: true });
		var root = document.querySelector('.wind[app="help"]') || document.body;
		jawnosTranslatePage(a.to || '', function (r) {
			if (!r || !r.ok) { cb((r && r.error) || 'I could not translate this window.', '', { ok: false }); return; }
			var n = (r.translated || 0) + (r.cached || 0);
			cb('Translated the visible interface into ' + (r.to.native || r.to.name) + ' (' + n + ' strings).', 'Done - this window is in ' + (r.to.native || r.to.name) + '.', { ok: true });
		}, function (r) {
			cb((r && r.error) || 'I could not translate this window.', '', { ok: false });
		}, root, a.model || '');
		return;
	}
	if (a.action === 'translate_languages') {
		$.get('/manager/translate/languages', function (r) {
			if (!r || !r.languages) { cb('I could not read the language list.', '', { ok: false }); return; }
			var names = r.languages.map(function (l) { return l.native + ' (' + l.name + ')'; }).join(', ');
			cb('The translation engine offers ' + r.languages.length + ' languages: ' + names + '.', 'I can translate into ' + r.languages.length + ' languages; ask for one by name.', { ok: true });
		}).fail(function () { cb('I could not read the language list.', '', { ok: false }); });
		return;
	}
	if (a.action === 'play_music') {
		helpPlayMusic(a.query || '', function (obs, friendly, result) {
			// A bare play resumes the loaded track; helpPlayMusic proves it with a
			// read-back, and that success belongs in the turn row.
			if (result && result.verified && turn) { helpTurnOutcome(turn, { ok: 1, outcome: 'verified' }); }
			cb(obs, friendly, result || { ok: !!friendly });
		}, a.shuffle, a.add);
		return;
	}
	if (a.action === 'page') {
		if (typeof pageAgentDo !== 'function') { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('The page agent is not loaded in this window.', '', { ok: false }); return; }
		// A page action often names no app; the window the agent resolved does.
		// Record it so a thumbs-up can propose the control against its app.
		if (!a.app && typeof pageAgentApp === 'function') { a.app = pageAgentApp(panel) || ''; }
		jawnosGestureRemember(turn, a);
		pageAgentDo(a, function (obs, friendly, result) {
			result = result || { ok: false };
			var ok = result.ok ? 1 : 0;
			// A stated expectation that the page met is a verified write, not a
			// blind press that may have done nothing.
			var verified = !!(a.expect && result.ok && result.changed !== false);
			var outcome = verified ? 'verified'
				: (result.ambiguous ? 'ambiguous'
					: ((result.changed === false) ? 'unchanged' : (ok ? 'ran' : 'failed')));
			helpTurnOutcome(turn, { ok: ok, app: a.app, outcome: outcome });
			cb(obs, friendly, result);
		}, panel);
		return;
	}
	if (a.action === 'remote') {
		// the model sometimes labels the instruction "command" rather than "text"
		var machine = a.machine || a.target || '';
		var what = a.text || a.command || '';
		if (!machine || !what) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I need both a machine and what to do there.', '', { ok: false }); return; }
		$.post('/manager/remote_command/send', { machine: machine, text: what }, function (r) {
			// a login page (or any non-JSON body) means the machine answered nothing
			if (!r || typeof r !== 'object' || r.ok === 0 || r.error) { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb((r && r.error) || ('I could not reach ' + machine + '.'), '', { ok: false }); return; }
			helpTurnOutcome(turn, { ok: 1, app: (a.app || machine), outcome: 'ran' });
			cb('On ' + machine + ': ' + (r.observation || 'done') + '.', 'On ' + machine + ' — ' + (r.observation || 'done') + '.', { ok: true });
		}).fail(function () { helpTurnOutcome(turn, { ok: 0, outcome: 'failed' }); cb('I could not reach ' + machine + '.', '', { ok: false }); });
		return;
	}
	// a runtime (learned) verb, or anything the browser has no local effect for:
	// the server runs it through its primitive executor and reports back
	$.post('/manager/help/verb', { action: JSON.stringify(a), turn: turn, app: a.app || (typeof pageAgentApp === 'function' ? pageAgentApp(panel) : '') }, function (r) {
		if (!r || r.ok === 0 || r.error) { cb((r && r.error) || 'That command did not run.', '', { ok: false }); return; }
		// The server reports the outcome a write really had, so the step loop can
		// tell a held write from a proven one instead of asking the model again.
		var result = {
			ok: !!(r && r.ok !== 0),
			outcome: r.outcome,
			verified: r.verified ? true : undefined,
			staged: !!(r.staged || r.outcome === 'staged'),
			terminal: !!r.terminal,
			ephemeral: !!r.ephemeral,
			changed: r.verified ? true : undefined,
			action_kind: r.kind || ''
		};
		// A write - an app action or a binding - is held for the person's yes.
		// Stop the step loop and show the question; the next turn carries the
		// confirmation. Without this the model was asked the same question again
		// and again until the six-step cap.
		if (r.outcome === 'staged' || r.staged || r.confirm) {
			var said = r.observation || 'Waiting for confirmation.';
			helpTurnOutcome(turn, { ok: 1, outcome: 'staged', result_uuid: (r.result_uuid || r.staged) });
			cb(said, said, result);
			return;
		}
		// The server resolved a stored gesture to a ready page action. Run it in
		// the page agent and report the truthful outcome, then stop here so the
		// generic observation branch below does not also run.
		if (r && r.gesture && typeof r.gesture === 'object' && typeof pageAgentDo === 'function') {
			pageAgentDo(r.gesture, function (obs, friendly, page_result) {
				page_result = page_result || { ok: false };
				var ok = page_result.ok ? 1 : 0;
				var outcome = page_result.ambiguous ? 'ambiguous'
					: (page_result.changed === false ? 'unchanged' : (ok ? 'ran' : 'failed'));
				helpTurnOutcome(turn, { ok: ok, app: r.gesture.app || a.app, outcome: outcome });
				cb(obs, friendly, page_result);
			}, panel);
			return;
		}
		cb(r.observation || 'done', '', result);
	}).fail(function () { cb('That command did not run.', '', { ok: false }); });
}

// ---- watch me -------------------------------------------------------------
// Press Watch me beside the composer: the page agent records one pass through
// the task and proposes it as a gesture. The associate passes its own panel; the
// Help window has none, so the agent reads the app in front instead.
$(document).on('click', '.assistant_train, #help_train', function (e) {
	e.preventDefault();
	// Watch me now lives in the associate's configuration menu; close the menu so
	// it does not sit over the app the person is about to demonstrate.
	var menu = $(this).closest('.assistant_config_menu');
	if (menu.length) { menu.hide(); }
	var panel = $(this).closest('.assistant_view');
	if (!panel.length) { panel = null; }
	if (typeof pageAgentTrainStart === 'function') { pageAgentTrainStart(panel); return; }
	var msg = "I'm watching — do the task, then press Done.";
	if (panel && typeof assistantChatAdd === 'function') { assistantChatAdd(panel, 'guide', msg); }
	else if (typeof helpChatAdd === 'function') { helpChatAdd('guide', msg); }
});


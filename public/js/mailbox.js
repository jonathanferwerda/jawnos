var mailScroll = { topLoad: 0 };
var emailComposeTimeout;
$(document).on('click', '#mailbox_toggle', function() {
	mailMaker();
});

// Mail the server accepted rings the start menu's envelope until the mailbox is
// opened. The state lives in localStorage rather than on the element because the
// menu's markup is fetched fresh on every open, so the ring has to be painted
// back after each build (manager.js calls mailDotPaint when the menu lands).
function mailDotSet(message) {
	localStorage.setItem('mail_waiting', message || 'New mail');
	mailDotPaint();
}

function mailDotPaint() {
	var icon = $('#mailbox_toggle');
	if (!icon.length) { return; }
	if (localStorage.getItem('mail_waiting')) { icon.attr('waiting', 'yes'); }
	else { icon.removeAttr('waiting'); }
}

function mailDotClear() {
	localStorage.removeItem('mail_waiting');
	$('#mailbox_toggle').removeAttr('waiting');
}

// the tab socket's announcement: the server accepted a letter, so the envelope
// rings until the mailbox is opened
function mailArrival(data) {
	mailDotSet(data ? data['message'] : '');
}

// ---- one window, one view ---------------------------------------------------
// Mailbox, Email, Chat and Pen are four faces of one renderer, so their view
// state lives here too. Each window's view - the selected conversation, folder,
// search, sort, scroll and open panels - is kept in a slot keyed by the `.wind`
// id (`window_<timestamp>`), the only id unique when two windows are open: the
// inner ids (#mail, #mailbox, #mail_sidebar, ...) repeat in every window, so
// every lookup is made inside the window the caller resolved. The account and
// its socket, a message's server record, the contact/person record and the send
// itself are page-wide and stay shared (see mailPickSet).
var mailWindows = {};
var mailCurrent = '';

function mailNewState() {
	return {
		id: '', app: '',
		section: '', folder: 'inbox',
		contact: '', phone: '', thread: '', picker: '',
		search: '', sortBy: 'date', sortDir: 'desc',
		sidebar: null, readerOpen: false, listScroll: 0, topLoad: 0,
		openPanels: {}, attachments: [], compose: null,
		loadingMore: 0, selection: {}, dragUuids: [], searchTimer: null,
		loraLoaded: false, pinned: true, autoScrollUntil: 0
	};
}

function mailIsApp(app) {
	return app == 'mailbox' || app == 'email' || app == 'chat' || app == 'pen';
}

// The `.wind` a node lives in, or the window an id / timestamp names. Nothing
// here falls back to the document for an inner id: two windows repeat them.
function mailWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' || typeof el === 'number') {
		var key = String(el);
		node = document.getElementById(key) || document.getElementById('window_' + key);
	}
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	var script = document.currentScript;
	if (script && script.closest) {
		var own = script.closest('.wind');
		if (own) { return $(own); }
	}
	return $();
}

// The mail window in front, for an entry point handed no element.
function mailFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="mailbox"], .wind[app="email"], .wind[app="chat"], .wind[app="pen"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="mailbox"], .wind[app="email"], .wind[app="chat"], .wind[app="pen"]').last();
}

function mailWindowFor(el) {
	var w = mailWind(el);
	if (w.length) { return mailIsApp(w.attr('app') || '') ? w : $(); }
	var active = document.activeElement;
	if (active) {
		w = mailWind(active);
		if (w.length && mailIsApp(w.attr('app') || '')) { return w; }
	}
	return mailFrontWindow();
}

// One window's slot. The first read seeds the window's own view from the markup
// it was rendered with, so one window behaves exactly as before; a second window
// reads its own markup, never the other's.
function mailState(win) {
	var w = mailWind(win);
	if (!w.length && win === undefined) { w = mailFrontWindow(); }
	var id = w.length ? (w.attr('id') || '') : '';
	if (!id) { return null; }
	if (!mailWindows[id]) {
		var st = mailNewState();
		st.id = id;
		st.app = w.attr('app') || '';
		var root = $(w[0].querySelector('#mail'));
		st.section = root.find('.mail_subsection.active').first().attr('section') || (st.app == 'email' ? 'email' : st.app == 'pen' ? 'pen' : '');
		st.folder = root.find('.email_folder_button.selected').first().attr('button') || 'inbox';
		st.sortBy = root.find('#email_sort_by').val() || 'date';
		st.sortDir = root.find('#email_sort_dir').attr('dir') || 'desc';
		st.search = root.find('#email_search').val() || '';
		st.contact = localStorage.getItem('mail_contact') || '';
		st.phone = localStorage.getItem('mail_phone') || '';
		st.thread = localStorage.getItem('mail_thread') || '';
		st.picker = localStorage.getItem('mail_picker') || '';
		var sb = localStorage.getItem(mailChoiceKey('mail_sidebar', w));
		st.sidebar = (sb == 'on') ? true : (sb == 'off') ? false : null;
		mailWindows[id] = st;
	}
	mailCurrent = id;
	return mailWindows[id];
}

// A selector inside one window. A leading `#` uses the window element's own
// query, because two windows repeat the inner ids on purpose.
function mailSelect(win, selector) {
	var w = mailWind(win);
	if (!w.length) { return $(); }
	if (selector.charAt(0) === '#') { return $(w[0].querySelectorAll(selector)); }
	return w.find(selector);
}

// The window's own #mail, or the standalone homepage/store form (there is no
// .wind there). Never call $('#mail') directly in the mail family.
function mailRoot(el) {
	var w = mailWind(el);
	if (!w.length && (el === undefined || el === null)) { w = mailFrontWindow(); }
	if (w.length && mailIsApp(w.attr('app') || '')) { return $(w[0].querySelector('#mail')); }
	return $('#mail').first();
}

// A scoped lookup that also serves the standalone homepage/store mailbox.
function mailQuery(el, selector) {
	var w = mailWind(el);
	if (!w.length && (el === undefined || el === null)) { w = mailFrontWindow(); }
	if (w.length && mailIsApp(w.attr('app') || '')) { return mailSelect(w, selector); }
	return $('#mail').first().find(selector);
}

// The window id inside a rendered shell string (window_maker's id is numeric).
function mailWindowIdFromHtml(html) {
	var match = /id=["'](window_\d+)["']/.exec(String(html || ''));
	return match ? match[1] : '';
}

// A remembered view is one page-wide key while a single window of the app is
// open, and one key per window once a second is open, so two views never
// overwrite each other's scroll, search or open panels.
function mailChoiceKey(base, win) {
	var w = mailWind(win);
	var app = w.length ? (w.attr('app') || '') : '';
	return (app && $('.wind[app="' + app + '"]').length > 1) ? (base + '_' + w.attr('id')) : base;
}

// A copy of a view for a window born from another (a section switch or a
// settings change opens a new shell): the shared selection carries over, the
// ephemeral panels, selection and timers do not.
function mailCloneState(st, id) {
	var copy = {};
	for (var k in st) { if (Object.prototype.hasOwnProperty.call(st, k)) { copy[k] = st[k]; } }
	copy.id = id || st.id;
	copy.openPanels = {};
	copy.selection = {};
	copy.dragUuids = [];
	copy.searchTimer = null;
	copy.compose = null;
	copy.readerOpen = false;
	copy.listScroll = 0;
	copy.topLoad = 0;
	return copy;
}

// The selected conversation for the window in hand. The account (mail_email)
// stays shared - it is the mailbox's own address, not a view - and the socket
// and the send read the active window's selection.
function mailPick(field, el) {
	var st = mailState(mailWindowFor(el));
	return st ? (st[field] || '') : (localStorage.getItem('mail_' + field) || '');
}

// Write the selection back to the window AND to the shared keys: one socket and
// one send serve the page, so they follow the window in hand. The messages and
// the people themselves are server records and stay shared.
function mailPickSet(field, value, el) {
	var st = mailState(mailWindowFor(el));
	if (st) { st[field] = (value === undefined || value === null) ? '' : value; }
	if (value === undefined || value === null || value === '') { localStorage.removeItem('mail_' + field); }
	else { localStorage.setItem('mail_' + field, String(value)); }
}

// Which mail app's window is open. A panel it rebuilds has to stay that app's:
// a scoped app carries no section switcher, so losing the scope on a folder
// switch would hand the umbrella back to the wrong window.
function mailAppScope() {
	var apps = ['email', 'messages', 'chat', 'lora', 'pen'];
	for (var i = 0; i < apps.length; i++) {
		if ($('.wind[app="' + apps[i] + '"]').length) { return apps[i]; }
	}
	return '';
}

// Where a letter is read: the Email app owns a pane of its own (#mail_reader,
// opened over the list with a Back button); every other mail window keeps the
// window drawer. One dispatcher so the handlers below stay app-agnostic.
function mailReaderOpen(app, html, el) {
	if (app == 'email' && typeof emailReaderOpen == 'function' && mailQuery(el, '#mail_reader').length) { emailReaderOpen(html, el); return; }
	windowDrawerOpener(app, html);
}
function mailReaderClose(app, el) {
	if (app == 'email' && typeof emailReaderClose == 'function' && mailQuery(el, '#mail_reader').length) { emailReaderClose(el); return; }
	windowDrawerCloser(app);
}

function mailMaker(incomingData, app, el) {
	if (!incomingData) { incomingData = {}; }
	var jData = JSON.stringify(incomingData);
	console.log(jData);
	// The caller passes its app; with none, the umbrella answers. (It cannot be
	// inferred from mailAppScope(): with both an Email and a Mailbox window open
	// that returns "email" whichever one is being refreshed.)
	// A start-menu press names no node: it opens a new window from the shared
	// selection. A command from inside a window names it, so the render keeps
	// that window's conversation and section.
	var win = $();
	if (el !== undefined && el !== null) {
		win = mailWindowFor(el);
		if (win.length) { app = app || (win.attr('app') || ''); }
	}
	else if (app) {
		win = $('.wind[app="' + app + '"]').last();
	}
	app = app || '';
	var url = '/manager/mailbox';
	if (app == 'email' || app == 'chat' || app == 'pen') { url = '/manager/' + app; }
	var timestamp = Date.now();
	var firstMsg = mailQuery(el, '.mailbox_message').first();
	if(incomingData['scroll'] == 1) {
		url = '/manager/mail/scroll';
		timestamp = firstMsg.attr('timestamp');
	}

	var st = mailState(win);
	if (st) {
		// the section and folder this window is switching to are part of its view
		$.each(incomingData['settings'] || [], function(i, s) {
			if (s['setting'] == 'subsection') { st.section = s['value']; }
			if (s['setting'] == 'email_folder_selection') { st.folder = s['value']; }
		});
		if (incomingData['sidebar'] !== undefined) { st.sidebar = incomingData['sidebar'] == 1; }
	}
	var picked = st ? st.picker : (localStorage.getItem('mail_picker') || '');
	var contact_uuid = st ? st.contact : (localStorage.getItem('mail_contact') || '');
	var mail_phone = st ? st.phone : (localStorage.getItem('mail_phone') || '');
	// the account is the house's own address, shared by every mail window
	var mail_email = localStorage.getItem('mail_email') || '';
	// a group MMS is read by the phone's thread id; without it the refresh would
	// reopen the one thread of whoever spoke last
	var mail_thread = st ? st.thread : (localStorage.getItem('mail_thread') || '');
	$.ajax({
		url: url,
		type: 'GET',
		data: { window_maker: 'yes', timestamp: timestamp, email: mail_email, phone: mail_phone, mail_contact: contact_uuid, mail_thread: mail_thread, picker: picked, incoming_data: jData, scope: app },
		success: function(response) {
			if (incomingData['scroll'] != 1) {
				var fresh_id = mailWindowIdFromHtml(response);
				// A command from inside a window (a section switch, a sidebar
				// setting) refreshes that window in place: windowMaker
				// restamps the fresh render onto it instead of appending a
				// second window beside it. A start-menu press (no element)
				// still opens a new window from the shared selection.
				var in_window = (el !== undefined && el !== null && win && win.length) ? win : null;
				// A restore names no element, and its shell paints async
				// (the store read), often after this call was made: a shell
				// still standing marked is this render's window, painted
				// for exactly this restore. Naming it here — at success
				// time, not call time — is what stops the render appending
				// a second window beside the shell. windowMaker unmarks
				// the shell once a live render lands in it, so the next
				// restore's shell is the one found.
				if (!in_window && app) {
					var restored_shell = $('.wind[app="' + app + '"][data-stored-shell="1"]').first();
					if (restored_shell.length) { in_window = restored_shell; }
				}
				if (in_window && in_window.attr('id')) { fresh_id = in_window.attr('id'); }
				windowMaker(response, null, in_window);
				var fresh = fresh_id ? $('#' + fresh_id) : $('.wind[app="' + app + '"]').last();
				// a window born from this one's section switch or settings change
				// inherits its conversation and folder; a start-menu press starts from
				// the shared selection the server rendered
				if (st && fresh.length && fresh_id && fresh_id !== (win && win.length ? win.attr('id') : '')) { mailWindows[fresh_id] = mailCloneState(st, fresh_id); }
				mailState(fresh);
				windowDrawerCloser(app || 'mailbox');
				mailWebSocketStart(fresh);
				mailScrollBottom('load', fresh);
				mailDotClear();
				// Chat's designed surface: the rail, the transport pill and the
				// emoji/SMS counter are rebuilt with the window, so let its own
				// file catch up after the insert.
				if (typeof chatDressMessages === 'function') { chatDressMessages(fresh); }
				if (typeof chatTransportOptions === 'function') { chatTransportOptions(fresh); }
				if (typeof updateChatSmsCount === 'function') { updateChatSmsCount(fresh); }
				// a rendered umbrella conversation asks the store for the words it
				// was left with (Chat's own restore is in chat.js)
				if (typeof mailDraftRestore === 'function') { mailDraftRestore(fresh); }
			}
			else {
				var mb = $(response.contents).find('#mailbox');
				var nm = mb.html();
				mailQuery(el, '#mailbox').prepend(nm);
				if (response.mail.length == 30) {
					var box = mailQuery(el, '#mailbox');
					box.scrollTop(firstMsg.position().top + box.height() - firstMsg.height());
				}
			}
			if (st) { st.topLoad = 0; }
			if (incomingData['scroll'] != 1) {
				var target = fresh_id ? $('#' + fresh_id) : mailWindowFor(el);
				var root = mailRoot(target);
				var tst = mailState(target);
				if (root.hasClass('chat_shell') && typeof chatRailApply === 'function') {
					chatRailApply(target);
				}
				else if (tst && tst.sidebar) {
					root.find('#mail_hamburger').trigger('click');
				}
			}
		}, error: function (response) {
		}
	});
}

$(document).on('click', '#mail_hamburger', function() {
	var el = this;
	var win = mailWindowFor(el);
	var st = mailState(win);
	var root = mailRoot(el);
	var ml = mailQuery(el, '#mail_sidebar');
	var c = mailQuery(el, '#conversation');
	var status = 'on';

	if (root.hasClass('chat_shell')) {
		// On a phone the rail is a drawer, so the press opens it as the menu and
		// puts every list away again. On a wide screen the side rail stays beside
		// the thread: the first press enters menu mode (header pills over the
		// rail), and the next closes it so the conversation's name returns.
		var narrow = (typeof chatRailNarrow === 'function') ? chatRailNarrow(win) : true;
		var visible = ml.is(':visible');
		var menu_on = !!(st && st.chatMenuMode);
		var open = true;
		if (narrow) {
			open = !visible;
			if (st) { st.chatMenuMode = open; }
		}
		else if (visible && menu_on) {
			open = false;
			if (st) { st.chatMenuMode = false; }
		}
		else {
			open = true;
			if (st) { st.chatMenuMode = true; }
		}
		ml.toggle(open);
		c.show();
		if (st) { st.sidebar = open; }
		localStorage.setItem(mailChoiceKey('mail_sidebar', win), open ? 'on' : 'off');
		root.find('#mail_hamburger').attr('aria-expanded', open ? 'true' : 'false');
		if (typeof chatMenuModeApply === 'function') { chatMenuModeApply(win); }
		if (open && typeof chatScrollRestore === 'function') { chatScrollRestore(win); }
		// opening or closing the phone drawer changes whether the open thread is
		// on screen, so the socket reports the new viewing state
		if (typeof mailWebSocketStart === 'function') { mailWebSocketStart(); }
		mailScrollBottom('load', win);
		return;
	}

	if (ml.is(':visible')) {
		ml.hide();
		c.show();
		status = 'off';	
	}
	else {
		ml.show();
		c.hide();
	}
	if (st) { st.sidebar = (status == 'on'); }
	localStorage.setItem(mailChoiceKey('mail_sidebar', win), status);
	mailScrollBottom('load', win);
});



function mail_picker(el) {
	var picker = {};
	var win = mailWindowFor(el);
	var st = mailState(win);
	if (mailQuery(el, '.mail_picker').is(':visible')) {
		mailQuery(el, '.mail_picker').each(function(i,v) {
			picker[$(v).attr('group')] = $(v).val();
		});
		var picked = JSON.stringify(picker);
		if (st) { st.picker = picked; }
		localStorage.setItem('mail_picker', picked);
	}
	else if (mailQuery(el, '.mail_list_picker').is(':visible')) {
		var uuid = mailQuery(el, '.mail_list[chosen="yes"]').attr('uuid');
		mailQuery(el, '.mail_list_selection[uuid="' + uuid + '"]').each(function(i,v) {
			picker[$(v).attr('group')] = $(v).attr('sc');
		});
		var picked = JSON.stringify(picker);
		if (st) { st.picker = picked; }
		localStorage.setItem('mail_picker', picked);
	}
	else {
		picker = JSON.parse(st ? (st.picker || 'null') : localStorage.getItem('mail_picker')) || {};
	}
	return picker;
}

$(document).on('click', '#mail_toggle', function() {
	var el = this;
	var root = mailRoot(el);
	if (!root.is(':visible')) {
		$(this).css({ 'border': 'solid', 'border-radius': '10px', 'border-color':'red' });
		var timestamp = Date.now();
		var picked = JSON.stringify(mail_picker(el));
		var cx_uuid = $(this).attr('cx_uuid');
		$.ajax({
			url: '/mail/homepage_form',
			type: 'GET',
			data: {
				timestamp: timestamp, picker: picked, mail_contact: cx_uuid
			},
			success: function(response) {
				root.html(response).show();
				mailWebSocketStart();
				$('#mail_toggle').css({ 'border': 'none' });
				root.find('.mail_contact_input').each(function(i,v) {
					var setting = $(v).attr('id');
					var value = localStorage.getItem(setting);
					$(this).val(value);
				});
			}
		});
	}
	else {
		root.hide();
	}
});


$(document).on('change', '.mail_contact_input', function() {
	var input = $(this);
	var setting = input.attr('id');
	var value = input.val();
	localStorage.setItem(setting,value);
});

$(document).on('click', '.email_config_toggle', function() {
	var app = $(this).closest('.wind').attr('app');
	$.ajax({
		url: '/manager/mail/email/configure',
		type: 'GET',
		data: {},
		success: function(response) {
			windowDrawerOpener(app, response.html);
		}
	});
});

$(document).on('click', '.email_config_server_add', function() {
	var app = $(this).closest('.wind').attr('app');
	$.ajax({
		url: '/manager/mail/email/server/add',
		type: 'POST',
		success: function(response) {
			windowDrawerOpener(app, response.html);
		}
	});
});

// An oauth2 account: ask for a device code, show it, and poll until the person
// has approved the account at the provider.
$(document).on('click', '.email_oauth_connect', function() {
	var uuid = $(this).attr('uuid');
	var status = mailQuery(this, '.email_oauth_status[uuid="' + uuid + '"]');
	status.text('asking the provider…');
	$.post('/manager/mail/email/oauth/start', { uuid: uuid }, function(r) {
		if (r.result != 'ok') { status.text(r.message || 'could not start'); return; }
		status.html('Go to <b>' + r.verification_uri + '</b> and enter the code <b>' + r.user_code + '</b>');
		var poll = setInterval(function() {
			$.post('/manager/mail/email/oauth/poll', { uuid: uuid }, function(p) {
				if (p.result == 'ok') { clearInterval(poll); status.text('Connected'); }
				else if (p.result != 'pending') { clearInterval(poll); status.text(p.message || 'authorisation failed'); }
			});
		}, (r.interval || 5) * 1000);
	});
});

$(document).on('click', '.email_config_server_delete', function() {
	var a = $(this);
	var uuid = a.attr('uuid');

	var armed = a.attr('armed');
	if (armed == 'yes') {
		$.ajax({
			url: '/manager/mail/email/server/delete',
			type: 'POST',
			data: { uuid: uuid },
			success: function(response) {
				mailQuery(a, '.email_server_config[uuid="' + uuid + '"]').remove();
			}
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

$(document).on('click', '.email_config_template_delete', function() {
	var a = $(this);
	var app = a.closest('.wind').attr('app');
	var uuid = a.attr('uuid');
	if (armed == 'yes') {
		$.ajax({
			url: '/manager/mail/email/template/delete',
			type: 'POST',
			data: { uuid: uuid },
			success: function(response) {
				windowDrawerOpener(app, response.html);
			}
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

$(document).on('click','.email_config_folder_view_toggle', function() {
	var uuid = $(this).attr('uuid');
	var folders = mailQuery(this, '.email_config_folder_view[uuid="' + uuid + '"]');
	if (folders.is(':visible')) {
		folders.hide();
	}
	else {
		folders.show();
	}
});

// Attachment-scanning options. They live under app 'mail', so they sync to the
// machine that receives the mail (where clamd answers) along with everything else.
$(document).on('change', '.email_scan_setting', function() {
	var t = $(this);
	var value = (t.attr('type') === 'checkbox') ? (t.prop('checked') ? 'on' : 'off') : t.val();
	settingSetter({ app: 'mail', setting: t.attr('setting'), value: value });
});

$(document).on('change', '.email_server_setting', function() {
	var set = $(this);
	var setting = set.attr('setting');
	var value = set.val();
	if (set.attr('type') == 'checkbox') {
		if (set.prop('checked') == true) {
			value = 'on';
		}
		else {
			value = 'off';
		}
	}
	var uuid = set.attr('uuid');
	var subsetting = set.attr('subsetting');
	var folder = set.attr('folder');
	$.ajax({
		url: '/manager/mail/email/configure',
		type: 'POST',
		data: { setting: setting, subsetting: subsetting, folder: folder, value: value, uuid: uuid },
		success: function(response) {
			mailQuery(set, '.email_server_setting[uuid="' + uuid + '"], .email_server_settings[uuid="' + uuid + '"]').each(function(i,v) {
				set.attr('uuid', response.uuid);
			});
		}
	});
});

$(document).on('click', '.email_config_screen_toggle', function() {
	var screen = $(this).attr('screen');
	var app = $(this).closest('.wind').attr('app');
	$.ajax({
		url: '/manager/mail/email/configure',
		type: 'GET',
		data: { screen: screen },
		success: function(response) {
			windowDrawerOpener(app, response.html);
		}
	});
});

$(document).on('change', '.email_template_config_select', function() {
	var template = $(this).val();
	var app = $(this).closest('.wind').attr('app');
	$.ajax({
		url: '/manager/mail/email/configure',
		type: 'GET',
		data: { template: template },
		success: function(response) {
			windowDrawerOpener(app, response.html);
		}
	});
});

$(document).on('click', '.email_template_save', function() {
	var app = $(this).closest('.wind').attr('app');
	var etc = $(this).closest('.email_template_configuration');
	var uuid = etc.find('.email_template_config_select').val();
	var name = etc.find('.email_template_field[field="name"]').val();
	var purpose = etc.find('.email_template_field[field="purpose"]').val();
	var body = etc.find('.email_template_field[field="body"]').html();
	var subject = etc.find('.email_template_field[field="subject"]').val();
	var data = {
		uuid: uuid,
		name: name,
		subject: subject,
		body: body,
		purpose: purpose
	};
	$.ajax({
		url: '/manager/mail/email/template/save',
		type: 'POST',
		data: data,
		success: function(response) {
			windowDrawerOpener(app, response.html);
		}
	});
});

$(document).on('change', '.email_template_select', function() {
	var uuid = $(this).val();
	var form = $(this).closest('.email_compose_form');
	$.ajax({
		url: '/manager/mail/email/template',
		type: 'GET',
		data: { uuid: uuid },
		success: function(response) {
			$.each(response, function(i,v) {
				// the template's own identity is not a field on the letter:
				// uuid, name and purpose only describe the template
				if (i === 'uuid' || i === 'name' || i === 'purpose') { return; }
				var input = form.find('.email_compose_' + i );
				input.val(v).trigger('change');
				if (input.hasClass('text_editor')) {
					input.html(v).trigger('change');
				}
			});
			// a template is full of names waiting for a document, and this
			// compose knows one: the words become what it says
			var body = form.find('.email_compose_body.text_editor');
			if (body.length && body.attr('magic_vars')) {
				textEditorMagic(body, true);
			}


		}
	});
});

$(document).on('click', '.email_message', function(e) {
	if (!$(e.target).hasClass('email_deleter') && !$(e.target).hasClass('email_star') && !$(e.target).hasClass('email_check') && !$(e.target).closest('.email_check_cell').length) {
		var el = this;
		var uuid = $(this).attr('uuid');
		var app = $(this).closest('.wind').attr('app');
		$.ajax({
			url: '/manager/mail/email/read',
			type: 'GET',
			data: { uuid: uuid },
			success: function(response) {
				mailReaderOpen(app, response.html, el);
			}
		});
	}
});

$(document).on('click', '#email_receive', function() {
	var b = $(this);
	var button_text = b.text();
	b.text('* ' + button_text);
	$.ajax({
		url: '/manager/mail/email/receive',
		type: 'GET',
		data: {},
		success: function(response) {
			b.text(button_text);
			mailQuery(b, '#email_configure').replaceWith(response.html);
		}
	});
});

$(document).on('click', '#email_compose', function() {

	var app = $(this).closest('.wind').attr('app');
	emailCompose(app, null, this);
});

$(document).on('click', '.email_draft_change', function() {
	var app = $(this).closest('.wind').attr('app');
	var direction = $(this).attr('direction');
	emailCompose(app, null, this);
});

function emailCompose(app, draft_selection, el) {
	// the account is shared; the compose draft is this window's own
	var email = localStorage.getItem('mail_email');
	$.ajax({
		url: '/manager/mail/email/compose',
		type: 'GET',
		data: { email: email, app: app, draft_selection: draft_selection },
		success: function(response) {
			var st = mailState(mailWindowFor(el));
			if (st) {
				st.readerOpen = true;
				st.compose = $('<div></div>').append(response.html).find('.email_compose_form').attr('uuid') || st.compose;
			}
			mailReaderOpen(app, response.html, el);
		}
	});
}

$(document).on('click', '.email_discard', function() {
	var dis = $(this);
	var uuid = dis.closest('.email_compose_form').attr('uuid');
	if (uuid) {
		mailDeleteMessage(uuid);
	}
	var st = mailState(mailWindowFor(this));
	if (st) { st.compose = null; st.readerOpen = false; }
	mailReaderClose($(this).closest('.wind').attr('app'), this);
});

function mailDeleteMessage(uuid) {
	if (uuid) {
		var msg = { uuid: uuid };
		var m = JSON.stringify({ msg: msg, timestamp:timestamp, type: 'delete' });
		mailws.send(m);
	}
}

$(document).on('keyup, change', '.email_compose_input', function() {
	var src = this;
	var input = $(this);
	var app = $(this).closest('.wind').attr('app');
	var form = input.closest('.email_compose_form');
	var st = mailState(mailWindowFor(this));
	if (st) { clearTimeout(st.composeTimer); }
	clearTimeout(emailComposeTimeout);
	var saveDraft = setTimeout(function() {
		var browser_tab_id = sessionStorage.getItem('browser_tab_id') || bti;
		var timestamp = Date.now();
		var uuid = input.closest('.email_compose_form').attr('uuid');
		var message = {
			from: '',
			to: '',
			cc: '',
			bcc: '',
			subject: '',
			body: '',
			timestamp: '',
			sender: '',
			in_reply_to_uuid: ''
		};
		$.each(message, function(i,v) {
			var input = form.find('.email_compose_' + i);
			message[i] = input.val();
			if (input.hasClass('text_editor')) {
				message[i] = input.html()
				input.trigger('change');
			}
			if (input.hasClass('time')) {
				message[i] = input.attr('timestamp');
			}
		});

		var attachments = [];
		form.find('.email_attachment_data').each(function(i,v) {
			var jdata = $(v).text();
			var data = JSON.parse(jdata);
			delete data['html'];
			attachments.push(data);
		});
		message['attachments'] = attachments;
		message['uuid'] = uuid;
		message['app'] = app;
		var m = JSON.stringify({ msg: message, timestamp:timestamp, type: 'compose' });
		$.ajax({
			url: '/manager/mail/email/draft',
			type: 'POST',
			data: { m: m },
			success: function(response) {
			}
		});
	}, 400);
	if (st) { st.composeTimer = saveDraft; } else { emailComposeTimeout = saveDraft; }
});

$(document).on('click', '.delete_email_attachment', function() {
	var b = $(this);
	var uuid = b.attr('uuid');

	var armed = b.attr('armed');
	if (armed == 'yes') {
		b.addClass('superactive');
		mailQuery(this, '.email_attachment[uuid="' + uuid + '"]').remove();
		mailQuery(this, '.email_compose_input').trigger('keyup');
		mailQuery(this, '.email_attachment_embed[uuid="' + uuid + '"]').remove();
	}
	else {
		b.attr('armed', 'yes');
		var bgcolor = b.css('background-color');
		b.css({'background-color': 'red' });
		setTimeout(function() {
			b.css({'background-color': bgcolor });
			b.attr('armed', 'no');			
		},2000);
	}
});


var emailAttachmentAdder = {};
$(document).on('click', '.email_attachment_toggle', function() {
	var et = $(this);
	var form = et.closest('.email_compose_form');
	var d = form.find('.email_attachment_dialog');
	var app = et.closest('.wind').attr('app');
	var win_id = (mailWind(et).attr('id') || app);
	if (!emailAttachmentAdder[win_id]) {
		emailAttachmentAdder[win_id] = {};
	}
	var selected = et.hasClass('selected');

	if (selected) {
		et.removeClass('selected');
		clearInterval(emailAttachmentAdder[win_id]['interval']);
		d.html('').hide();
	} else {
		et.addClass('selected');
//	emailAttachmentAdder[app]['interval'] = setInterval(function() {
		var attachable = [];
		$('[src*="/file_open?"],[src*="/play?"]').each(function(i,v) {
			var tag = $(v).prop('tagName').toLowerCase();
			var app = $(v).attr('app');
			attachable.push({ type: tag, src: $(v).attr('src'), app: app });
		});
		if ($('.wind[app="music"]').length > 0) {
			$.each(tree.all_songs,function(i,v) {
				attachable.push({ type: 'file', src: '/file_open?file=' + v.file });
			});
		}

		$.each(attachable, function(i,v) {
			var html = '';
			if (v['type'] == 'img') {
				html = '<img src="' + v['src'] + '" file="' + v['src'] + '" type="' + v['type'] + '" app="' + v['app'] + '" class="gigantic_thumb email_attachment_potential">';
			}
			else {
				html = '<img src="/images/decipherable/file.png" file="' + v['src'] + '" type="file" app="' + v['app'] + '"class="gigantic_thumb email_attachment_potential">'
			}
			d.append(html);
		});
		d.show();
//	},1000);
	}
});

$(document).on('click', '.email_attachment_potential', function() {
	var b = $(this);
	var form = b.closest('.email_compose_form');
	var src = b.attr('file');
	var app = b.attr('app');
	var type = b.attr('type');
	$.ajax({
		url: '/manager/mail/email/attachment_preparer',
		type: 'GET',
		data: { src: src, app: app, type: type },
		success: function(response) {
			if (form.find('.email_attachment[uuid="' + response.uuid + '"]').length == 0) {
				form.find('.email_attachments').append(response.html);
			}
		}
	});


});

// the first keystroke starts the clock the filed email records: a letter is a
// second or the writing it took, not the app's default warranty
$(document).on('keyup change input', '.email_compose_input', function() {
	var form = $(this).closest('.email_compose_form');
	var started = form.find('.email_compose_started');
	if (started.length && !started.val()) { started.val(String(Date.now())); }
});

$(document).on('click', '.email_send', function() {
	var src = this;
	var form = $(this).closest('.email_compose_form');
	var app = $(this).closest('.wind').attr('app');
	if (form.attr('sending') != 'sending') {
		form.attr('sending', 'sending');
		form.css({
			'pointer-events': 'none',
			'opacity': '0.5',
			'filter': 'grayscale(1)'
		});
		var message = {
			from: '',
			to: '',
			cc: '',
			bcc: '',
			subject: '',
			body: '',
			timestamp: Date.now(),
			started: '',
			sender: '',
			in_reply_to_uuid: ''
		};
		$.each(message, function(i,v) {
			var input = form.find('.email_compose_' + i);
			message[i] = input.val();
			if (input.hasClass('text_editor')) {
				message[i] = input.html();
			}
			if (input.hasClass('time')) {
				message[i] = input.attr('timestamp');
			}
		});


		var attachments = [];
		form.find('.email_attachment_data').each(function(i,v) {
			var jdata = $(v).text();
			var data = JSON.parse(jdata);
			attachments.push(data);
		});
		message['attachments'] = JSON.stringify(attachments);
		message['uuid'] = form.attr('uuid');
		// the send side says any last words: the context this compose was
		// opened with travels with the letter
		message['magic_vars'] = form.find('.email_compose_body').attr('magic_vars') || '';
		$.ajax({
			url: '/manager/mail/email/send',
			type: 'POST',
			data: message,
			success: function(response) {
				form.css({
					'pointer-events': 'auto',
					'opacity': '1',
					'filter': 'grayscale(0)'
				});
				if (response == 'success') {
					var st = mailState(mailWindowFor(src));
					if (st) { st.readerOpen = false; st.compose = null; }
					mailReaderClose(app, src);
				}
			}
		});

		console.log(message);
	}

});

$(document).on('click', '#send_it', function() {
	sendIt(this);
});

$(document).on('keyup', '#message', function(e) {
	if (e.keyCode == 13) {
		// an @mention pick in the Pen room just used this Enter (pen.js)
		if (window.__penMentionPicked && (Date.now() - window.__penMentionPicked) < 80) { return; }
		sendIt(this);
	}
});

// ---- the umbrella composer's unsent draft and its history -------------------
// The words in Mailbox's message box outlive the window the same way Chat's do:
// the shared store (public/js/manager/text_history.js) keeps a draft per key and
// capped versions of it. Chat's key is not reused: the two surfaces share the
// conversation table but not the box, and the email section's one reply box has
// an account where Chat has a person, so the umbrella keeps its own `mail:`
// namespace and neither composer ever offers the other's draft.
// Chat, Pen and Email include the same partial; only the umbrella window (and
// the standalone mailbox form, which has no `.wind`) owns this composer.
var mailDraftSent = '';

function mailUmbrellaComposer(el) {
	var win = mailWindowFor(el);
	if (win.length) { return (win.attr('app') || '') == 'mailbox'; }
	return $('#mail').length > 0;
}

// The key follows what the message files on: a group MMS is the phone's thread,
// the email section is the account's one reply box, a person is their number or
// contact, and a room with none of those falls back to its section.
function mailDraftKey(el) {
	var win = mailWindowFor(el);
	var st = mailState(win);
	return jawnosDraftConversationKey('mail', {
		thread: mailPick('thread', win) || '',
		phone: mailPick('phone', win) || '',
		contact: mailPick('contact', win) || '',
		section: mailQuery(win, '.mail_subsection.active').attr('section') || (st ? st.section : '') || ''
	}, function (section) {
		// The email section is the account's one reply box; with no account it
		// is still that room, never the thread a person happens to open it over.
		if (section != 'email') { return null; }
		var email = localStorage.getItem('mail_email') || '';
		return email ? { kind: 'email', value: email } : 'section';
	});
}

// A draft is offered only to the conversation it was typed into, so the key and
// the box are checked again once the store has answered: the window may have
// switched sections meanwhile, and words already in the box are never replaced.
function mailDraftRestore(el) {
	var win = mailWindowFor(el);
	if (win.length && (win.attr('app') || '') != 'mailbox') { return; }
	var key = mailDraftKey(el);
	var box = mailQuery(el, '#message');
	if (!key || !box.length || typeof jawnosTextDraftGet !== 'function') { return; }
	if (String(box.val() || '') !== '') { return; }
	jawnosTextDraftGet(key, function (rec) {
		if (!rec || !rec.text) { return; }
		if (String(rec.base || '') !== '') { return; }
		if (mailDraftKey(el) !== key) { return; }
		var live = mailQuery(el, '#message');
		if (!live.length || String(live.val() || '') !== '') { return; }
		live.val(rec.text).trigger('input');
	});
}

// The press that sends is read before sendIt empties the box: mousedown for the
// button and keydown for Enter (the umbrella's send itself is on click/keyup,
// below). What was sent stays in History as a version, and the draft goes, so
// coming back does not restore a delivered message. The blur the same press
// causes is not a second snapshot.
function mailDraftSend(el) {
	var key = mailDraftKey(el);
	var text = String(mailQuery(el, '#message').val() || '');
	if (!key || !text) { return; }
	// an ordinary press already took this text on mousedown; the click that
	// follows must not take it twice
	if (mailDraftSent === (key + '\n' + text)) { return; }
	if (typeof jawnosTextSnapshot === 'function') { jawnosTextSnapshot(key, text, true); }
	if (typeof jawnosTextDraftClear === 'function') { jawnosTextDraftClear(key); }
	mailDraftSent = key + '\n' + text;
}

function mailDraftLabel(el) {
	var win = mailWindowFor(el);
	var active = mailQuery(win, '.mail_subsection.active');
	var sectionKey = (active.attr('section') || '') || '';
	var section = $.trim(active.text() || '');
	var phone = mailPick('phone', win) || '';
	var email = localStorage.getItem('mail_email') || '';
	// The section attribute, not its translated words: the label must name the
	// account in every interface language.
	if (sectionKey == 'email' && email) { return (section || 'email') + ' · ' + email; }
	if (phone) { return (section || 'sms') + ' · ' + phone; }
	if (section) { return section; }
	return (typeof jawnosT === 'function') ? jawnosT('Mailbox') : 'Mailbox';
}

$(document).on('mousedown', '#just_hit_send #send_it', function () {
	if (!mailUmbrellaComposer(this)) { return; }
	mailDraftSend(this);
});

// The on-screen keyboard sends by pressing the button for the person - a click
// with no mousedown - so a capture pass reads the words there too, before the
// bubble handler above clears the box. An ordinary press already took them.
document.addEventListener('click', function (e) {
	var target = e.target;
	if (!target || !target.closest || !target.closest('#send_it')) { return; }
	var button = target.closest('#send_it');
	if (!$(button).closest('#just_hit_send').length) { return; }
	if (!mailUmbrellaComposer(button)) { return; }
	mailDraftSend(button);
}, true);

$(document).on('keydown', '#just_hit_send #message', function (e) {
	if (e.keyCode != 13 || !mailUmbrellaComposer(this)) { return; }
	mailDraftSend(this);
});

$(document).on('input', '#just_hit_send #message', function () {
	if (!mailUmbrellaComposer(this)) { return; }
	var key = mailDraftKey(this);
	if (!key) { return; }
	mailDraftSent = '';
	if (typeof jawnosTextNote === 'function') { jawnosTextNote(key, this.value || ''); }
});

// A leave takes a version even if the typing pause never came; the send press
// already took one and its blur must not repeat it (nor must the click that
// follows the press), so the sent text stays marked until the box changes.
$(document).on('blur', '#just_hit_send #message', function () {
	if (!mailUmbrellaComposer(this)) { return; }
	var key = mailDraftKey(this);
	var text = String(this.value || '');
	if (!key || !text) { return; }
	if (mailDraftSent === (key + '\n' + text)) { return; }
	if (typeof jawnosTextSnapshot === 'function') { jawnosTextSnapshot(key, text, true); }
});

// History lists this conversation's versions; a restore goes back through the
// composer's own input event, so anything listening to the box follows the
// words.
$(document).on('click', '#mail_history', function () {
	if (!mailUmbrellaComposer(this)) { return; }
	var key = mailDraftKey(this);
	if (!key || typeof jawnosTextHistoryShow !== 'function') { return; }
	var win = mailWindowFor(this);
	jawnosTextHistoryShow(key, this, {
		label: mailDraftLabel(this),
		base: '',
		current: function () { return mailQuery(win, '#message').val() || ''; },
		apply: function (text) {
			var box = mailQuery(win, '#message');
			if (!box.length) { return; }
			box.val(text);
			box.trigger('input');
		}
	});
});

$(document).on('click', '.mailbox_message', function(e) {
	var b = $(this);
	var armed = b.attr('armed');
	if (e.ctrlKey == true || b.attr('armed')) {
	 mailDeleteMessageArmer(b)
	}
});

$(document).on('click', '.email_deleter', function() {
	var b = $(this);
	// the Email app files a delete to Trash and offers an undo itself
	// (see public/js/manager/email.js); the umbrella and Chat keep the armed delete
	if (b.closest('.wind[app="email"]').length) { return; }
	var armed = b.attr('armed');
	if (armed == 'yes') {
		b.addClass('superactive');
		var uuid = b.attr('uuid');
		mailDeleteMessage(uuid);
	}
	else {
		b.attr('armed', 'yes');

		var bgcolor = b.css('background-color');
		b.attr('obg', bgcolor);
		b.css({'background-color': 'red' }); 

		setTimeout(function() {
			b.css({'background-color': b.attr('obg') });
			b.attr('armed', 'no');			
		},2000);
	}
	
});

$(document).on('dblclick', '.mailbox_message', function(e) {
	var b = $(this);
	mailDeleteMessageArmer(b);
});

function mailDeleteMessageArmer(b) {
	var armed = b.attr('armed');
	if (armed == 'yes') {
		b.addClass('superactive');
		var uuid = b.attr('uuid');
		mailDeleteMessage(uuid);
	}
	else {
		b.attr('armed', 'yes');
		b.find('span').each(function(i,v) { 
			var bgcolor = $(v).css('background-color');
			$(v).attr('obg', bgcolor);
			$(v).css({'background-color': 'red' }); 
		});
		setTimeout(function() {
			b.find('span').each(function(i,v) { $(v).css({'background-color': $(v).attr('obg') }); });
			b.attr('armed', 'no');			
		},2000);
	}
}

function sendIt(el) {
	var timestamp = Date.now();
	var win = mailWindowFor(el);
	var st = mailState(win);
	var msg = mailQuery(el, '#message').val();
	var project = mailQuery(el, '#mail_project_picker').val() || 'general';
	var picked = JSON.stringify(mail_picker(el));
	var section = mailQuery(el, '.mail_subsection.active').attr('section') || '';

	localStorage.getItem('mail_name');
	var mail_contact;
	var phone;
	var email;
	var conversation_uuid;
	var mail_thread = st ? st.thread : (localStorage.getItem('mail_thread') || '');
	if (section == 'pen') {
		mail_contact = 'pen';
		conversation_uuid = (typeof penSelectedUuid === 'function') ? penSelectedUuid(el) : (mailQuery(el, '.chatbot_configure.selected').attr('uuid') || '');
		picked = {};
	}
	else if (section == 'sms') {
		phone = st ? st.phone : localStorage.getItem('mail_phone');
		picked = {};
		mail_contact = undefined;
	}
	else if (section == 'email') {
		// the account is the same address every window sends from
		email = localStorage.getItem('mail_email');
		picked = {};
		mail_contact = undefined;
	}
	else if ( section == 'tickets' ) {
		mail_contact = st ? st.contact : localStorage.getItem('mail_contact');
		picked = {};
		
	}
	// Chat's transport dropdown: one conversation per person, the transport just
	// names the road. A message that travels by sms is still filed on the
	// person's thread; the number only marks which road it took.
	var transport_el = mailQuery(el, '#mail_transport');
	var transport = (transport_el.length && transport_el.is(':visible')) ? transport_el.val() : '';
	if (transport) {
		mail_contact = (st ? st.contact : localStorage.getItem('mail_contact')) || '';
		picked = {};
		if (transport == 'sms') {
			// a person may keep more than one line: the dropdown offers sms once per
			// number, and the chosen option names the number this text goes to
			phone = transport_el.find('option[value="sms"]:selected').attr('data-line') || (st ? st.phone : localStorage.getItem('mail_phone')) || '';
		}
	}
	// A group MMS belongs to the phone's thread, and goes to everyone on it: the
	// sender in mail_phone is a member, not the recipient.
	if (mail_thread) {
		mail_contact = undefined;
		phone = '';
		email = '';
		picked = {};
		if (!transport) { transport = 'sms'; }
	}
	// LoRa is a road of its own: the message is filed on the `lora` contact and
	// the server sends it through the T-Deck's LoRaWAN node, not to a phone.
	if (section == 'lora' || transport == 'lora') {
		transport = 'lora';
		mail_contact = 'lora';
		phone = '';
		email = '';
		picked = {};
	}
	var browser_tab_id = sessionStorage.getItem('browser_tab_id') || bti;
	var attachments = st ? st.attachments : mailAttachments;
	var m = JSON.stringify({
		msg: msg,
		mail_contact: mail_contact,
		phone: phone,
		email: email,
		browser_tab_id: browser_tab_id,
		timestamp:timestamp,
		type: 'message',
		transport: transport,
		mail_thread: mail_thread,
		picker: picked,
		conversation_uuid: conversation_uuid,
		// the paperclip's files ride the message; on the sms road they go as an MMS
		attachments: attachments
	});
	mailws.send(m);
	mailQuery(el, '#message').val('');
	mailQuery(el, '#message').trigger('click');
	if (st) { st.attachments = []; } else { mailAttachments = []; }
	mailQuery(el, '#mail_attachments').empty();

}

var mailws = undefined;
var mailwsWindow = '';
var mailwsInterval;
var mailwsLastAnswer = 0;
var mailwsSignature = '';
// The mail socket's retry state. A failed handshake used to be rebuilt by every
// caller (a window render, a tab event, the visibility handler), which on the
// phone produced about 25 TLS handshakes a second to wss://127.0.0.1 and pulled
// ~1.6 A with the screen off. One attempt at a time, with a growing delay.
var mailwsRetryTimer;
var mailwsFailures = 0;
var mailwsBlockedUntil = 0;

// ---- the app's own messaging (window.JawnSms) ------------------------
// The phone is the device with the radio, so the server asks its page to send:
// the page bridges it natively (SmsManager). A page outside the app's WebView
// posts to /manager/sms/device, where the tree asks the same bridge itself.
function jawnSmsSend(digits, message) {
	if (window.JawnSms && window.JawnSms.send) {
		window.JawnSms.send(digits, message);
		return 'bridge';
	}
	$.post('/manager/sms/device', { digits: digits, message: message });
	return 'bridge';
}

// An attachment on the sms road is one picture message: the words ride the mms
// as its text part (not as a subject beside a separate text). Through the
// bridge when JawnOS is the default sms app, else the OS messaging app is
// handed the first file to send.
function jawnSmsMms(digits, text, parts, jawnUuid) {
	if (!(window.JawnSms && window.JawnSms.mms)) { return 'no bridge'; }
	if (window.JawnSms.isDefaultSms && window.JawnSms.isDefaultSms() === 'yes') {
		window.JawnSms.mms(digits, text, JSON.stringify(parts || []), jawnUuid || '');
	}
	else {
		var p = (parts && parts[0]) || {};
		window.JawnSms.share(digits, text, p.path, p.mime);
	}
	return 'ok';
}

// the bridge's answer (sent, failed, shared), posted to the manager's log
window.__jawnSmsResult = function (result) {
	$.post('/manager/sms/result', result || {});
};

// ---- the paperclip: files that ride the next message -----------------
var mailAttachments = [];
function mailAttachmentChip(att) {
	var img = att.thumb ? ('/file_open?thumb=1&file=' + encodeURIComponent(att.thumb)) : (att.src || '/images/decipherable/file.png');
	return '<span class="mail_attachment_chip" uuid="' + (att.uuid || '') + '">' +
		'<img class="little_thumb" src="' + img + '">' +
		(att.name || 'file') +
		'<img class="tiny_thumb mail_attachment_remove" hint="Remove" src="/images/make believe/cancel_button.png">' +
		'</span>';
}
$(document).on('click', '#mail_paperclip', function() {
	mailQuery(this, '#mail_attachment_input').trigger('click');
});
$(document).on('change', '#mail_attachment_input', function() {
	var src = this;
	var st = mailState(mailWindowFor(src));
	var input = this;
	$.each(input.files, function(i, f) {
		var formData = new FormData();
		formData.append('app', 'mail');
		formData.append('timestamp', Date.now());
		formData.append('type', 'chat');
		formData.append('blob', f, f.name);
		$.ajax({
			url: '/manager/upload_file',
			type: 'POST',
			data: formData,
			cache: false,
			contentType: false,
			processData: false,
			success: function(response) {
				var file = response && response.file ? JSON.parse(response.file) : [];
				$.each(file, function(i, a) {
					a.name = f.name;
					a.mime = f.type;
					if (st) { st.attachments.push(a); } else { mailAttachments.push(a); }
					mailQuery(src, '#mail_attachments').append(mailAttachmentChip(a));
				});
			}
		});
	});
	input.value = '';
});
$(document).on('click', '.mail_attachment_remove', function() {
	var uuid = $(this).closest('.mail_attachment_chip').attr('uuid');
	var st = mailState(mailWindowFor(this));
	var list = st ? st.attachments : mailAttachments;
	list = list.filter(function(a) { return a.uuid !== uuid; });
	if (st) { st.attachments = list; } else { mailAttachments = list; }
	$(this).closest('.mail_attachment_chip').remove();
});
// the echo of each heartbeat is the proof the socket is alive; a dead one
// still reads readyState 1, so three missed beats call it dead
var mailwsStaleAfter = 6000;
var last_mail_message = '';

// What the socket should be registered as: the section decides whether the tab
// watches a phone number, an email address, a contact, the pen or the social
// construct chain. A guest has no sections and the server gives those sockets
// their ticket, so nothing needs to be sent for them.
function mailAddressGrabber(el) {
	var win = mailWindowFor(el);
	var st = mailState(win);
	var section = mailQuery(el, '.mail_subsection.active').attr('section');
	var address = {
		section: section || 'guest',
		picker: JSON.stringify(mail_picker(el)),
		mail_contact: '',
		phone: '',
		// the account is the shared mailbox address, not a window's view
		email: '',
		mail_thread: st ? (st.thread || '') : (localStorage.getItem('mail_thread') || '')
	};
	if (section == 'pen') {
		address.mail_contact = 'pen';
	}
	else if (section == 'sms') {
		address.phone = st ? (st.phone || '') : (localStorage.getItem('mail_phone') || '');
	}
	else if (section == 'email') {
		address.email = localStorage.getItem('mail_email') || '';
	}
	else if (section == 'tickets') {
		address.mail_contact = st ? (st.contact || '') : (localStorage.getItem('mail_contact') || '');
	}
	else if (section == 'lora') {
		// the lora thread is a contact of its own, so the socket hears its
		// messages the same way a ticket thread does
		address.section = 'tickets';
		address.mail_contact = 'lora';
	}
	// Chat's transport dropdown: the socket watches the person's thread whatever
	// the transport, so a reply on any road arrives on the one conversation.
	var transport_el = mailQuery(el, '#mail_transport');
	var transport = (transport_el.length && transport_el.is(':visible')) ? transport_el.val() : '';
	if (transport) {
		address.section = 'tickets';
		address.mail_contact = st ? (st.contact || '') : (localStorage.getItem('mail_contact') || '');
		address.phone = (transport == 'sms') ? (st ? (st.phone || '') : (localStorage.getItem('mail_phone') || '')) : '';
		// the group's socket is the phone's thread, so a member's reply lands
		// in the group and not in their one-to-one thread
		address.mail_thread = st ? (st.thread || '') : (localStorage.getItem('mail_thread') || '');
		if (section == 'lora' || transport == 'lora') {
			address.mail_contact = 'lora';
			address.phone = '';
		}
	}
	// Chat hears every chat message on this socket so its recent list stays
	// live, and names the conversation actually on screen so the server knows
	// whether the message is being read or is unread news.
	var win = mailWindowFor(el);
	var chat_app = win.length && (win.attr('app') || '') === 'chat';
	if (chat_app) {
		var view = (typeof chatViewingIdentity === 'function') ? chatViewingIdentity(win) : null;
		// dial, list and rooms are tuned channels, not conversations, so their
		// construct picker stays the thing this socket watches
		var construct_section = (section == 'dial' || section == 'list' || section == 'rooms');
		address.chat_live = 1;
		address.email = '';
		if (!construct_section) { address.picker = ''; }
		if (view) {
			address.mail_contact = view.contact || '';
			address.phone = view.phone || '';
			address.mail_thread = view.thread || '';
			address.picker = '';
			address.chat_view = 1;
		}
		else {
			address.mail_contact = '';
			address.phone = '';
			address.mail_thread = '';
			delete address.chat_view;
		}
	}
	return address;
}

// A Pen socket carries every conversation on the contact, so a row from a long
// outside-agent run can arrive while the person is reading another room. It
// belongs to the room it was asked in; the row is filed, so leaving it off this
// thread only means it shows when that conversation is opened.
function penMessageForAnotherRoom(contact, conversation_uuid) {
	if (contact !== 'pen' || !conversation_uuid) { return false; }
	if (!mailwsWindow || typeof penSelectedUuid !== 'function') { return false; }
	var shown = penSelectedUuid(mailwsWindow);
	return !!(shown && shown !== conversation_uuid);
}

// One socket serves the page (step 4 of the recipe): it follows the window in
// front, and the messages and people it carries are server records, shared.
function mailWebSocketStart() {
	var timestamp = Date.now();
	var address = mailAddressGrabber();
	// the socket serves the window in front; the extraction harness runs this
	// body with no window layer, so the guard keeps it a pure rule there
	if (typeof mailFrontWindow === 'function') { mailwsWindow = String((mailFrontWindow().attr('id')) || ''); }
	var signature = JSON.stringify(address);
	// A different conversation is a new socket on its own schedule.
	if (signature != mailwsSignature) {
		mailwsFailures = 0;
		mailwsBlockedUntil = 0;
	}
	// Nothing can be seen while the page is hidden, and the WebView keeps
	// running behind a locked phone: opening or rebuilding a socket there only
	// spends the battery. The visibility handler below starts it again.
	if (document.hidden) { return false; }
	// One attempt at a time: a retry is already scheduled, or the backoff has
	// not elapsed, so this caller has nothing to do.
	if (mailwsRetryTimer) { return false; }
	if (Date.now() < mailwsBlockedUntil) { return false; }
	if (typeof mailws == 'object' && mailws) {
		// an open socket watching the same address is already right; one still
		// watching the address of the section that was left is rebuilt
		if ((mailws.readyState == 0 || mailws.readyState == 1) && signature == mailwsSignature) {
			return true;
		}
		// close without starting another: the retry below owns it
		mailWebSocketClose();
	}

	clearInterval(mailwsInterval);
	mailwsSignature = signature;
	var browser_tab_id = sessionStorage.getItem('browser_tab_id') || bti;
	var browser_tab = localStorage.getItem('browser_tab') || bt;
	// A loopback page gets a ws:// URL that already carries its token; the
	// query separator therefore depends on the URL, not on a bare '?'.
	var mailws_sep = (mail_ws_url.indexOf('?') >= 0) ? '&' : '?';
	mailws = new WebSocket(mail_ws_url + mailws_sep + 'timestamp=' + timestamp + '&browser_tab=' + encodeURIComponent(browser_tab) + '&browser_tab_id=' + encodeURIComponent(browser_tab_id) + '&picker=' + encodeURIComponent(address.picker || '') + '&mail_contact=' + encodeURIComponent(address.mail_contact || '') + '&phone=' + encodeURIComponent(address.phone || '') + '&email=' + encodeURIComponent(address.email || '') + '&mail_thread=' + encodeURIComponent(address.mail_thread || '') + '&chat_live=' + encodeURIComponent(address.chat_live || '') + '&chat_view=' + encodeURIComponent(address.chat_view || ''));
	mailwsLastAnswer = Date.now();
	console.log('ws+() mail at ' + mail_ws_url + ' ' + address.mail_contact);
	mailws.onopen = function (event) {
		mailwsLastAnswer = Date.now();
		mailwsFailures = 0;
		mailwsBlockedUntil = 0;
		var sender = JSON.stringify({ type: 'refresher', 'last_message': last_mail_message });
		mailws.send(sender);
		mailwsInterval = setInterval(function() {
			if (typeof mailws != 'object' || !mailws || mailws.readyState != 1 || mailWebSocketStale()) {
				mailWebSocketStop();
			}
			else {

				var decrypteds = [];
				mailQuery(mailwsWindow, '.mailbox_message[decrypted="no"]').each(function(i,v) {
					decrypteds.push($(v).attr('uuid'));
				});

				var sender = JSON.stringify({ 'type': 'heartbeat', 'decrypteds': decrypteds });
				mailws.send(sender);
			}
		},2000);
	};
	mailws.onmessage = function (event) {
		mailwsLastAnswer = Date.now();
		var data = JSON.parse(event.data);
		if (data.type == 'message') {
			var penElsewhere = penMessageForAnotherRoom(data.contact || data.mail_contact || '', data.conversation_uuid);
			var penPinned = penElsewhere ? null : ((typeof penIsPinned === 'function') ? penIsPinned(mailwsWindow) : null);
			// A Chat tab hears every chat message for its list; only the one
			// belonging to the open conversation is drawn into the thread.
			var chatWin = mailQuery(mailwsWindow, '.chat_shell').length > 0;
			var chatMsg = chatWin && (typeof chatMessageIsChat === 'function') && chatMessageIsChat(data);
			var chatMatches = !chatMsg || ((typeof chatMessageMatchesThread === 'function') && chatMessageMatchesThread(mailwsWindow, data));
			if (data.envelope && !penElsewhere && chatMatches) {
				// the pen's reply arrives after its placeholder, so a uuid already
				// on screen is replaced instead of doubled. A delivery that carries
				// no top-level uuid (a depublicizer pass, say) still names the
				// message inside the envelope, so read the uuid from there rather
				// than appending a twin.
				var uuid = data.uuid;
				if (!uuid) {
					uuid = $('<div>').html(data.envelope).find('.mailbox_message').attr('uuid');
				}
				var existing = uuid ? mailQuery(mailwsWindow, '.mailbox_message[uuid="' + uuid + '"]') : $();
				if (existing.length > 0) {
					existing.replaceWith(data.envelope);
				}
				else {
					mailQuery(mailwsWindow, '#mailbox').append(data.envelope);
				}
			}
			if (!penElsewhere && chatMatches) {
				if (typeof chatDressMessages === 'function') { chatDressMessages(mailwsWindow); }
				if (penPinned !== false) { mailScrollBottom(undefined, mailwsWindow); }
				if (typeof chatKeepPinned === 'function') { chatKeepPinned(mailwsWindow); }
				if (typeof penMailArrived === 'function') { penMailArrived(mailwsWindow, penPinned); }
			}
			if (chatMsg && typeof chatRecentRefresh === 'function') { chatRecentRefresh(mailwsWindow); }
			last_mail_message = Date.now();
			if ((data.contact || data.mail_contact || '') === 'pen') {
				try { $(document).trigger('penRoomMessage', [{ conversation_uuid: data.conversation_uuid || '' }]); } catch (e) {}
			}
			appointment_chron();
		}
		else if (data.type == 'refresher') {
			var penPinned = (typeof penIsPinned === 'function') ? penIsPinned(mailwsWindow) : null;
			// messages that arrived while the socket was down, each with its own
			// envelope rendered by the server
			var penAny = false;
			var chatWin = mailQuery(mailwsWindow, '.chat_shell').length > 0;
			var chatAny = false;
			$.each(data.messages, function(i,v) {
				var elsewhere = penMessageForAnotherRoom(v.contact || '', v.conversation_uuid);
				var chatMsg = chatWin && (typeof chatMessageIsChat === 'function') && chatMessageIsChat(v);
				var chatMatches = !chatMsg || ((typeof chatMessageMatchesThread === 'function') && chatMessageMatchesThread(mailwsWindow, v));
				if (chatMsg) { chatAny = true; }
				if (!elsewhere && chatMatches) { penAny = true; }
				if (v.envelope && !elsewhere && chatMatches) {
					mailQuery(mailwsWindow, '#mailbox').append(v.envelope);
				}
				last_mail_message = Date.now();
			});
			if (penAny) {
				if (typeof chatDressMessages === 'function') { chatDressMessages(mailwsWindow); }
				if (penPinned !== false) { mailScrollBottom(undefined, mailwsWindow); }
				if (typeof chatKeepPinned === 'function') { chatKeepPinned(mailwsWindow); }
				if (typeof penMailArrived === 'function' && data.messages && data.messages.length) { penMailArrived(mailwsWindow, penPinned); }
			}
			if (chatAny && typeof chatRecentRefresh === 'function') { chatRecentRefresh(mailwsWindow); }
			appointment_chron();
		}
		else if (data.type == 'writing') {
			console.log(data);
			
			if (data['mail_contact'] == 'assistant') {
				mailQuery(mailwsWindow, '.assistant_content[uuid="' + data.uuid + '"]').html(data.all_text);
			} else {
				var penPinned = (typeof penIsPinned === 'function') ? penIsPinned(mailwsWindow) : null;
				mailQuery(mailwsWindow, '.mailbox_message_contents[uuid="' + data.uuid + '"]').html(data.all_text);
				if (penPinned !== false) { mailScrollBottom(undefined, mailwsWindow); }
				if (typeof chatKeepPinned === 'function') { chatKeepPinned(mailwsWindow); }
				if (typeof penMailArrived === 'function') { penMailArrived(mailwsWindow, penPinned); }
			}
		}
		else if (data.type == 'pen_room_idle') {
			// The Pen round runner says it has spoken its last turn; the window
			// clears its spinner and Stop at the true end of the round.
			try { $(document).trigger('penRoomIdle', [{ conversation_uuid: data.conversation_uuid || '' }]); } catch (e) {}
		}

	};
	mailws.onerror = function () {
		// A refused certificate fails the handshake before onclose ever fires;
		// closing here makes the one retry path below the only one.
		try { this.close(); } catch (e) {}
	};
	mailws.onclose = function (event) {
		clearInterval(mailwsInterval);
		// A deliberate close (mailWebSocketClose) has already dropped the
		// handle; only a socket that is still ours schedules a retry.
		if (this !== mailws) { return; }
		mailws = undefined;
		mailWebSocketRetry();
	};
}

// Close the current socket without asking for a replacement. The onclose handler
// stays, sees mailws no longer naming this socket, and stays quiet.
function mailWebSocketClose() {
	if (mailws) {
		try { mailws.close(); } catch (e) {}
		mailws = undefined;
	}
	clearInterval(mailwsInterval);
}

// A failed socket is retried with a growing delay, never at once: the server may
// be impossible to reach from this engine (the WebView will not take the house's
// self-signed certificate for a WebSocket), and a tight loop costs a handshake
// and a console line every attempt. The cap is the ordinary reconnect pace.
function mailWebSocketRetry() {
	if (mailwsRetryTimer) { return; }
	mailwsFailures = Math.min((mailwsFailures || 0) + 1, 5);
	var delay = Math.min(30000, 2000 * Math.pow(2, mailwsFailures - 1));
	mailwsBlockedUntil = Date.now() + delay;
	if (document.hidden) { return; }
	mailwsRetryTimer = setTimeout(function () {
		mailwsRetryTimer = undefined;
		if (!document.hidden) { mailWebSocketStart(); }
	}, delay);
}

function mailWebSocketStale() {
	return mailwsLastAnswer && (Date.now() - mailwsLastAnswer) > mailwsStaleAfter;
}

// A phone that slept comes back with a socket that reads open and sends into
// the void, so a wake puts it back on duty at once instead of waiting for the
// two second pass to notice.
function mailWebSocketWake() {
	if (document.hidden) { return; }
	// A socket that failed while the page was hidden has no handle left; the
	// wake is what brings it back.
	if (typeof mailws != 'object' || !mailws) {
		mailWebSocketStart();
		return;
	}
	if (mailws.readyState != 1 || mailWebSocketStale()) {
		mailWebSocketStop();
	}
}

document.addEventListener('visibilitychange', function() { if (!document.hidden) { mailWebSocketWake(); } });
window.addEventListener('focus', mailWebSocketWake);
// last resort: the first tap after a wake that slipped past every event
document.addEventListener('pointerdown', mailWebSocketWake, { capture: true, passive: true });

function mailWebSocketStop() {
	mailWebSocketClose();
	mailWebSocketStart();
}

// Closing the mailbox window takes its socket off duty too: the server counts a
// thread watched by a live socket as read, so closing the window is what lets
// the regular notification speak when the next letter lands.
function mailSocketClose() {
	clearInterval(mailwsInterval);
	if (mailws) { mailws.close(); mailws = undefined; delete mailws; }
}


function mailScrollBottom(type, el) {
	var msgs = mailQuery(el, '.mailbox_message');
	var lastMsg = msgs.last();
	var box = mailQuery(el, '#mailbox');
	if (box.is(':visible') && msgs.length > 0) {
		if ((box.height() - lastMsg.position().top) >= -5 || type == 'load') {
			box.scrollTop(lastMsg.position().top + lastMsg.height() + box.scrollTop() + 40000);
		}
	}
}

$(document).on('mousewheel touchmove scroll', '#mailbox', function() {
	var el = this;
	var win = mailWindowFor(el);
	var st = mailState(win);
	var firstMsg = mailQuery(el, '.mailbox_message').first();
	
	if (firstMsg.position().top > -1 && firstMsg.position().top < 0.1 && (!st || st.topLoad == 0)) {
		if (st) { st.topLoad = 1; } else { mailScroll['topLoad'] = 1; }
		mailMaker({ 'scroll': 1, 'firstTime': firstMsg.attr('timestamp') }, null, el);
	}
});

$(document).on('click', '.mail_contact', function() {
	var src = this;
	var timestamp = Date.now();
	var uuid;
	uuid = $(this).attr('uuid');
	if (typeof chatScrollSave === 'function') { chatScrollSave(src); }
	if (typeof chatRailAutoClose === 'function') { chatRailAutoClose(src); }
	mailPickSet('contact', uuid, src);
	mailPickSet('phone', '', src);

	var name = $(this).attr('name');
	var contact_name = $(this).attr('contact_name');

	var picked = JSON.stringify(mail_picker(src));
	$.ajax({
		url: '/manager/mail/contact',
		type: 'GET',
		data: { timestamp: timestamp, mail_contact: uuid, name: name, uuid: uuid, picker: picked },
		success: function(response) {
			var fresh_id = mailWindowIdFromHtml(response.html);
			windowMaker(response.html, null, mailWindowFor(src));
			var fresh = mailWindowFor(src);
			if (!fresh.length) { fresh = fresh_id ? $('#' + fresh_id) : fresh; }
			mailState(fresh);
			mailWebSocketStop();	
			mailQuery(fresh, '.mail_contact[uuid="' + uuid + '"]').addClass('active');
			mailScrollBottom('load', fresh);
			if (typeof chatRailApply === 'function') { chatRailApply(fresh); }
			if (typeof mailDraftRestore === 'function') { mailDraftRestore(fresh); }
		}
	});
});

$(document).on('click', '.mail_phone', function() {
	var src = this;
	var timestamp = Date.now();
	var phone = $(this).attr('phone');
	if (typeof chatScrollSave === 'function') { chatScrollSave(src); }
	if (typeof chatRailAutoClose === 'function') { chatRailAutoClose(src); }
	$.ajax({
		url: '/manager/mail/phone',
		type: 'GET',
		data: { phone: phone, timestamp: timestamp },
		success: function(response) {
			var fresh_id = mailWindowIdFromHtml(response.html);
			windowMaker(response.html, null, mailWindowFor(src));
			var fresh = mailWindowFor(src);
			if (!fresh.length) { fresh = fresh_id ? $('#' + fresh_id) : fresh; }
			mailPickSet('phone', phone, fresh);
			var st = mailState(fresh);
			if (st) { st.topLoad = 0; }
			mailScrollBottom('load', fresh);
			if (typeof chatRailApply === 'function') { chatRailApply(fresh); }
			mailWebSocketStop();
			if (typeof mailDraftRestore === 'function') { mailDraftRestore(fresh); }
		}
	});
});

$(document).on('click', '.mail_email', function() {
	var src = this;
	var timestamp = Date.now();
	var email = $(this).attr('email');
	$.ajax({
		url: '/manager/mail/email',
		type: 'GET',
		data: { email: email, timestamp: timestamp },
		success: function(response) {
			var fresh_id = mailWindowIdFromHtml(response.html);
			windowMaker(response.html, null, mailWindowFor(src));
			var fresh = mailWindowFor(src);
			if (!fresh.length) { fresh = fresh_id ? $('#' + fresh_id) : fresh; }
			mailPickSet('phone', '', fresh);
			// the account itself is shared; the view that follows it is this window's
			localStorage.setItem('mail_email', email);
			var st = mailState(fresh);
			if (st) { st.topLoad = 0; }
			mailScrollBottom('load', fresh);
			mailWebSocketStop();
			if (typeof mailDraftRestore === 'function') { mailDraftRestore(fresh); }
		}
	});
});

// The envelope in an appointment's details opens the mailbox right where that
// message lives: the window comes up if it wasn't already, the conversation
// with the address is loaded, and the message itself is scrolled to and
// flashed so the eye lands on it.
$(document).on('click', '.mail_open', function() {
	mailOpener($(this).attr('mail_uuid'), $(this).attr('email'));
});

function mailSectionOpen(email, timestamp, done) {
	$.ajax({
		url: '/manager/mail/email',
		type: 'GET',
		data: { email: email, timestamp: timestamp },
		success: function(response) {
			var win = $('.wind[app="mailbox"]').last();
			windowMaker(response.html, null, win.length ? win : null);
			var fresh = win.length ? win : $('#window_' + timestamp);
			mailPickSet('phone', '', fresh);
			// the account itself is shared
			localStorage.setItem('mail_email', email);
			var st = mailState(fresh);
			if (st) { st.topLoad = 0; }
			mailScrollBottom('load', fresh);
			mailWebSocketStop();
			if (typeof done == 'function') { done(fresh); }
			if (typeof mailDraftRestore === 'function') { mailDraftRestore(fresh); }
		}
	});
}

function mailOpener(uuid, email) {
	var timestamp = Date.now();
	var reveal = function(fresh) { setTimeout(function() { mailMessageReveal(uuid, fresh); }, 300); };
	if ($('.wind[app="mailbox"]').length > 0) {
		mailSectionOpen(email, timestamp, reveal);
	}
	else {
		$.ajax({
			url: '/manager/mailbox',
			type: 'GET',
			data: { window_maker: 'yes', timestamp: timestamp, email: email, phone: localStorage.getItem('mail_phone'), mail_contact: localStorage.getItem('mail_contact'), picker: localStorage.getItem('mail_picker'), incoming_data: JSON.stringify({}) },
			success: function(response) {
				windowMaker(response);
				windowDrawerCloser('mailbox');
				mailDotClear();
				mailSectionOpen(email, Date.now(), reveal);
			}
		});
	}
}

function mailMessageReveal(uuid, el) {
	if (!uuid) { return; }
	var m = mailQuery(el, '.mailbox_message[uuid="' + uuid + '"]');
	if (m.length == 0) { return; }
	var scroller = mailQuery(el, '#mailbox');
	scroller.scrollTop(scroller.scrollTop() + m.position().top - 80);
	m.stop(true, true).css({ 'background-color': 'yellow' });
	setTimeout(function() { m.css({ 'background-color': '' }); }, 2500);
}

$(document).on('change', '.mail_picker', function() {
	var src = this;
	var picker = $(this);
	var val = picker.val();
	var group = picker.attr('group');
	mailPickSet('contact', '', src);
	mailPickSet('phone', '', src);
	var picked = JSON.stringify(mail_picker(src));
	mailQuery(src, '.mail_contact.active').removeClass('active');
	var timestamp = Date.now();
	var idata = { 'sidebar': 1 };
	var jData = JSON.stringify(idata);
	$.ajax({
		url: '/manager/mail/picker',
		type: 'GET',
		data: { timestamp: timestamp, picker: picked, incoming_data: jData },
		success: function(response) {
			var fresh_id = mailWindowIdFromHtml(response.html);
			windowMaker(response.html, null, mailWindowFor(src));
			var fresh = mailWindowFor(src);
			if (!fresh.length) { fresh = fresh_id ? $('#' + fresh_id) : fresh; }
			mailState(fresh);
			mailWebSocketStop();
			mailScrollBottom('load', fresh);
		}
	});
});

$(document).on('click', '#mail_picker_default', function() {
	var el = this;
	var lastV;
	mailQuery(el, '.mail_picker').each(function(i,v) {
		var value = $(v).find('option[default="yes"]').attr('value');
		$(v).val(value);
		lastV = $(v);
	});
	lastV.trigger('change');
});

// Advertising a dial: the house's permission for guests to tune this exact
// set. The button wears the answer the server gives, not the click, so two
// tabs (or a failed write) can never disagree about what is advertised.
$(document).on('click', '#mail_public_toggle', function() {
	var b = $(this);
	$.ajax({
		url: '/manager/mail/public_channel',
		type: 'POST',
		data: { picker: JSON.stringify(mail_picker(this)), timestamp: Date.now() },
		success: function(response) {
			if (response && response.public) { b.attr('public', 'yes').text('Advertised'); }
			else { b.attr('public', 'no').text('Advertise'); }
		}
	});
});

// Tuning a channel: the picker is remembered first, then the thread is rebuilt
// for the new address. In the manager the window is remade; on the homepage and
// the store the mailbox form is fetched into #mail instead.
function mailDialReload(el) {
	if (typeof windowMaker == 'function' && mailQuery(el, '#mailbox').is(':visible')) {
		mailMaker(null, null, el);
		return;
	}
	$.ajax({
		url: '/mail/homepage_form',
		type: 'GET',
		data: { timestamp: Date.now(), picker: JSON.stringify(mail_picker(el)), mail_contact: '' },
		success: function(response) {
			mailRoot(el).html(response).show();
			mailWebSocketStart();
			if (typeof mailDraftRestore === 'function') { mailDraftRestore(mailRoot(el)); }
		}
	});
}

$(document).on('click', '.mail_public_channel', function() {
	var channel = $(this);
	mailPickSet('picker', channel.attr('picker'), this);
	mailQuery(this, '.mail_public_channel.active').removeClass('active');
	channel.addClass('active');
	mailDialReload(this);
});

$(document).on('dblclick', '#mailbox', function() {
	mailScrollBottom('load', this);
})

$(document).on('click', '.mail_subsection', function() {
	var section = $(this).attr('section');
	if (typeof chatScrollSave === 'function') { chatScrollSave(this); }

	if (section == 'pen') {
		mailPickSet('contact', 'pen', this);
	}
	var sidebar = 0;
	if (section == 'pen') { sidebar = 1; }
	// Chat's sections live in its rail, so a section press keeps the menu open.
	if ($(this).closest('.chat_shell').length) { sidebar = 1; }
	mailMaker({ 'sidebar': sidebar, settings: [{ 'setting': 'subsection', 'value': section }] }, $(this).closest('.wind').attr('app'), this);

});

$(document).on('click', '.mail_list', function(e) {
	if ($(e.target).hasClass('mail_config_toggle')) {
		return;
	}
	var src = this;
	var l = $(this);
	var uuid = l.attr('uuid');
	settingSetter({ 'app': 'mail', 'setting': 'mail_list', 'value': uuid });
	l.attr('chosen', 'yes');
	setTimeout(function() {
		var picked = JSON.stringify(mail_picker(src));
		var timestamp = Date.now();
		mailQuery(src, '.mail_list.active').removeClass('active');
		$.ajax({
			url: '/manager/mail/picker',
			type: 'GET',
			data: { timestamp: timestamp, picker: picked },
			success: function(response) {
				var fresh_id = mailWindowIdFromHtml(response.html);
				windowMaker(response.html, null, mailWindowFor(src));
				var fresh = mailWindowFor(src);
				if (!fresh.length) { fresh = fresh_id ? $('#' + fresh_id) : fresh; }
				mailState(fresh);
				mailQuery(fresh, '.mail_list[uuid="' + uuid + '"]').addClass('active');

				mailWebSocketStop();
				mailScrollBottom('load', fresh);
			}
		});
	},250);
});

$(document).on('click', '.mail_config_toggle', function() {
	var uuid = $(this).attr('uuid');
	var container = mailQuery(this, '.mail_config_container[uuid="' + uuid + '"]');
	if (!container.parent().is(':visible')) {
		$.ajax({
			url: '/manager/mail/config',
			type: 'GET',
			data: { uuid: uuid },
			success: function(response) {
				container.html(response.html)
				container.parent().show();

			}
		});
	}
	else {
		container.parent().hide();
	}
});

$(document).on('change', '.mail_config', function() {
	var src = this;
	var value = $(this).val();
	var setting = $(this).attr('setting');
	var uuid = $(this).closest('.mail_config_container').attr('uuid');

	if ($(this).attr('type') == 'checkbox') {
		value = $(this).prop('checked');
	}



	$.ajax({
		url: '/manager/mail/config',
		type: 'POST',
		data: { setting: setting, value: value, uuid: uuid },
		success: function(response) {
			$.ajax({
				url: '/manager/mail/picker',
				type: 'GET',
				data: { timestamp: timestamp,  },
				success: function(response) {
					var fresh_id = mailWindowIdFromHtml(response.html);
					windowMaker(response.html, null, mailWindowFor(src));
					var fresh = mailWindowFor(src);
					if (!fresh.length) { fresh = fresh_id ? $('#' + fresh_id) : fresh; }
					mailState(fresh);
					mailQuery(fresh, '.mail_list[uuid="' + uuid + '"]').addClass('active');
					var container = mailQuery(fresh, '.mail_config_container[uuid="' + uuid + '"]');
					mailWebSocketStop();
					$.ajax({
						url: '/manager/mail/config',
						type: 'GET',
						data: { uuid: uuid },
						success: function(response) {
							container.html(response.html)
							container.parent().show();

						}
					});
				}
			});
		}
	});
});

$(document).on('click', '.mail_qr_generator', function() {
	var src = this;
	var uuid = $(this).attr('uuid');
	$.ajax({
		url: '/manager/mail/qr_generator',
		type: 'GET',
		data: { uuid: uuid },
		success: function(response) {
			mailQuery(src, '.mail_qr[uuid="' + uuid + '"]').attr('src', response.qr_image).show();
		}
	});
});

$(document).on('click', '#mailbox_audio', function() {
	var a = $(this);
	if (a.attr('armed') == 'yes') {
		jpStop(undefined,'audio');
		a.attr('armed','no');
		var obg = a.attr('obg');
		a.css({'background-color': obg});
	}
	else {
		jpStart(undefined,'audio');
		a.attr('armed','yes');
		var obg = a.css('background-color');
		a.attr('obg', obg);
		a.css({'background-color': 'red'});
	}
});

$(document).on('click', '#mailbox_video', function() {
	var a = $(this);
	if (a.attr('armed') == 'yes') {
		jpStop(undefined,'video');
		a.attr('armed','no');
		var obg = a.attr('obg');
		a.css({'background-color': obg});
	}
	else {
		jpStart(undefined,'video');
		a.attr('armed','yes');
		var obg = a.css('background-color');
		a.attr('obg', obg);
		a.css({'background-color': 'red'});
	}
});

$(document).on('click', '#mailbox_screen', function() {
	var a = $(this);
	if (a.attr('armed') == 'yes') {
		jpStop(undefined,'screen');
		a.attr('armed', 'no');
		var obg = a.attr('obg');
		a.css({'background-color': obg});
	}
	else {
		jpScreen(undefined,'video');
		a.attr('armed','yes');
		var obg = a.css('background-color');
		a.attr('obg', obg);
		a.css({ 'background-color': 'red' });
	}
});


document.addEventListener("visibilitychange", function() {
	// The legacy event property is not the visibility state; a page coming
	// back on screen opens the socket, and one going away leaves it closed.
	if (!document.hidden) { mailWebSocketStart(); }
});

$(document).on('click', '#mailbox_lora_toggle', function() {
	var toggled = $(this).attr('toggle');
	if (toggled == 'on') {
		toggled = 'off';
	}
	else {
		toggled = 'on';
	}
	$(this).attr('toggle', toggled);
	settingSetter({ 'app': 'mail', 'setting': 'lora_toggle', 'value': toggled });
});

$(document).on('click', '.delete_mail_conversation', function() {
	var src = this;
	var uuid = $(this).attr('uuid');
	var a = $(this);
	if (a.attr('armed') == 'yes') {
		$.ajax({
			url: '/manager/mail/delete_conversation',
			type: 'POST',
			data: { uuid: uuid },
			success: function(response) {
				console.log(response);
				mailQuery(src, '.mail_list[uuid="' + uuid + '"]').remove();
				mailQuery(src, '.mail_config_container[uuid="' + uuid + '"]').remove();
			}
		});
	}
	else {
		a.attr('armed','yes');
		var obg = a.css('background-color');
		a.attr('obg', obg);
		a.css({ 'background-color': 'red' });
		setTimeout(function() {
			var bgcolor = a.attr('obg');
			a.css({'background-color': bgcolor });
			a.attr('armed', 'no');			
		},2000);
	}



});

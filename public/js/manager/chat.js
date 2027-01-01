/* [[js-split]]
   chat.js is part 1. The rest live in chat/ in name order:
     01_lorawan.js - LoRaWAN settings, message dressing, auto-scroll pinning, the rail menu
     02_search.js - the header search field: people/phones and message matches
     03_photos.js - the conversation photo viewer: full window, swipe, L/R and keys
     04_assign.js - assign an unassigned number to a person from the chat
     05_live.js - live conversations, unread badges and the Recent rail refresh
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// The Chat app. It is the mailbox's conversation sections as an app of its own -
// sms, the dial, the list, ticket threads and lora - so the panel it opens is the
// shared mailbox render scoped to the chat group (see /manager/chat and
// mail_checker), which is why its sidebar carries only those five. The section
// markup moves out into this app's own template in the commits that follow.
//
// One Chat window, one view: the active section, the pinned/auto-scroll state,
// the rail's open panels and its remembered scroll are that window's. The
// conversation's person and messages are server records, and the one mail socket
// and the send are shared - see mailState/mailPickSet in public/js/mailbox.js.
$(document).on('click', '#chat_toggle', function () {
	$.ajax({
		url: '/manager/chat',
		type: 'GET',
		data: { timestamp: Date.now(), window_maker: 'yes' },
		success: function (response) {
			var fresh_id = mailWindowIdFromHtml(response);
			windowMaker(response);
			var fresh = fresh_id ? $('#' + fresh_id) : mailFrontWindow();
			mailState(fresh);
			chatBackRestore(fresh);
			// The start-menu icon opens the panel directly, so it must also start
			// the mail socket (which decrypts the bodies) and dress the thread the
			// same way the friend picker does.
			if (typeof chatDressMessages === 'function') { chatDressMessages(fresh); }
			if (typeof mailWebSocketStart === 'function') { mailWebSocketStart(); }
			if (typeof chatTransportOptions === 'function') { chatTransportOptions(fresh); }
			if (typeof mailScrollBottom === 'function') { mailScrollBottom('load', fresh); }
		}
	});
});

// The in-window chat (an appointment window that swapped to the chat) keeps the
// person's name on the window, so a fresh chat render inside it shows the back
// button again - the window still owes that appointment.
function chatBackRestore(el) {
	var wind = mailWindowFor(el);
	if (wind.attr('appointment')) { mailQuery(wind, '.chat_back_to_appointment').show(); }
}

// The dropdown rides the person's thread only: the rooms (dial, list, lora)
// are channels of their own, so there is no transport to choose there, and the
// sms option needs the friend's number. A person may keep more than one line, so
// the server renders sms once per number; the first is their primary number and
// is the road until another is picked.
function chatTransportOptions(el) {
	var win = mailWindowFor(el);
	var st = mailState(win);
	var sel = mailQuery(win, '#mail_transport');
	var section = mailQuery(win, '.mail_subsection.active').attr('section') || '';
	var onPerson = section == 'tickets' || section == 'sms';
	var onLora = section == 'lora';
	var hasPhone = (mailPick('phone', win) || '') != '' || sel.find('option[value="sms"]').filter(function () { return (($(this).attr('data-line') || '') != ''); }).length > 0;
	// LoRa is a road only on the LoRa section; a person's thread offers chat and
	// their phone lines, so a text never quietly becomes a radio broadcast.
	sel.find('option[value="lora"]').toggle(onLora);
	sel.toggle(onPerson || onLora);
	if (onLora) {
		sel.val('lora');
	}
	else if (sel.val() == 'lora') {
		sel.val('chat');
	}
	// A person's road is remembered: once sms is picked it is how the thread
	// opens again, until another road is chosen. The thread stays the person's
	// (a ticket-holder keeps their ticket thread) - only the road changes.
	var remembered = onPerson ? chatRememberedMethod(win) : '';
	if (remembered == 'sms' && !hasPhone) { remembered = ''; }
	if (remembered && sel.find('option[value="' + remembered + '"]').length) { sel.val(remembered); }
	if (sel.val() == 'sms') {
		var first = sel.find('option[value="sms"]').first();
		if (first.length) { sel.find('option').prop('selected', false); first.prop('selected', true); }
	}
	sel.find('option[value="sms"]').prop('disabled', !hasPhone);
	if (!hasPhone && sel.val() == 'sms') { sel.val('chat'); }
	if (st) { st.section = section; }
	updateChatSmsCount(win);
	chatMethodLabel(sel, onPerson, win);
	if (onLora) { setTimeout(function () { chatLoraRefresh(win); }, 200); }
	jawnChatSmsRole();
	// the composer's words came back with the window: restore an unsent draft
	// from this conversation (never over words already in the box)
	chatDraftRestore(win);
}

// The messages (SMS) role. Without it Android sends texts through another app,
// and a picture message can only be handed to that app; the Chat header offers
// the system's own role request while the role is not held. One role check
// serves every Chat window on the page.
function jawnChatSmsRole() {
	if (!window.JawnSms || typeof window.JawnSms.smsRole !== 'function') { return; }
	var held = 'yes';
	try { held = window.JawnSms.smsRole(); } catch (e) { }
	var wins = $('.wind[app="chat"]');
	if (wins.length) {
		wins.each(function () { mailQuery(this, '#mail .chat_sms_role').toggle(held !== 'yes'); });
	}
	else {
		mailQuery(undefined, '#mail .chat_sms_role').toggle(held !== 'yes');
	}
}
$(document).on('click', '#mail .chat_sms_role', function () {
	if (window.JawnSms && typeof window.JawnSms.requestSms === 'function') {
		try { window.JawnSms.requestSms(); } catch (e) { }
	}
});
// The role sheet is a system activity, so the page regains focus when it
// closes; re-check then instead of waiting for the next transport change.
$(window).on('focus', jawnChatSmsRole);

// The transport belongs to the person, not the window: a phone number is the
// most stable key across the friend row, the ticket and the phone list, with the
// ticket's uuid as the fallback for someone who keeps no number here. It is a
// person's setting (`chat_method_*`), so it stays shared across windows.
function chatMethodKey(el) {
	var win = mailWindowFor(el);
	var phone = mailPick('phone', win) || '';
	var contact = mailPick('contact', win) || '';
	var thread = mailPick('thread', win) || '';
	if (thread) { return 'thread:' + thread; }
	if (phone) { return 'phone:' + phone; }
	if (contact && contact != 'pen' && contact != 'lora') { return 'contact:' + contact; }
	return '';
}

function chatRememberedMethod(el) {
	var win = mailWindowFor(el);
	var phone = mailPick('phone', win) || '';
	var contact = mailPick('contact', win) || '';
	var thread = mailPick('thread', win) || '';
	if (thread) {
		var by_thread = localStorage.getItem('chat_method_thread:' + thread);
		if (by_thread) { return by_thread; }
	}
	if (phone) {
		var by_phone = localStorage.getItem('chat_method_phone:' + phone);
		if (by_phone) { return by_phone; }
	}
	if (contact && contact != 'pen' && contact != 'lora') {
		return localStorage.getItem('chat_method_contact:' + contact) || '';
	}
	return '';
}

function chatRememberMethod(value, el) {
	if (!value) { return; }
	var win = mailWindowFor(el);
	var phone = mailPick('phone', win) || '';
	var contact = mailPick('contact', win) || '';
	// the chosen sms line can name the person even when the ticket, not a phone
	// row, opened the thread
	var line = mailQuery(win, '#mail_transport option[value="sms"]:selected').attr('data-line') || '';
	var thread = mailPick('thread', win) || '';
	if (thread) { localStorage.setItem('chat_method_thread:' + thread, value); }
	if (phone) { localStorage.setItem('chat_method_phone:' + phone, value); }
	if (line) { localStorage.setItem('chat_method_phone:' + line, value); }
	if (contact && contact != 'pen' && contact != 'lora') { localStorage.setItem('chat_method_contact:' + contact, value); }
}

// The subtitle under the name names the road the next message will take - the
// number when it is sms, rather than the section's own name (it used to say
// "Tickets" even when the next text was going by phone).
function chatMethodLabel(sel, onPerson, el) {
	var label = mailQuery(el, '#chat_method_label');
	if (!label.length) { return; }
	var fallback = label.attr('data-label') || label.text();
	var shell = mailRoot(el);
	if (shell.attr('data-chat-unassigned') == '1') {
		// the title names the number once; the subtitle stays the road's own word
		label.text(fallback);
		return;
	}
	var text = fallback;
	if (onPerson && chatMethodKey(el) && sel && sel.length && sel.is(':visible')) {
		var value = sel.val() || '';
		if (value == 'sms') {
			var line = sel.find('option[value="sms"]:selected').attr('data-line') || mailPick('phone', el) || '';
			text = line || sel.find('option[value="sms"]').first().text() || fallback;
		}
		else {
			text = value == 'webrtc' ? (label.attr('data-webrtc') || 'WebRTC') : (sel.find('option[value="' + value + '"]').text() || fallback);
		}
	}
	label.text(text);
}
$(document).on('click', '.mail_subsection', function () {
	// the old section's place in the rail is saved before the render replaces it
	var el = this;
	if (typeof chatScrollSave === 'function') { chatScrollSave(el); }
	setTimeout(function () { chatTransportOptions(el); }, 50);
});

// A friend - or a recent conversation, which is the same thing with its last
// words under the name - opens their one conversation; the dropdown names how
// the next message travels. The thread is the ticket when they hold one, else
// the phone number - only the road taken is sent to the reader, so a
// ticket-holder's thread is their ticket (and the sms history filed under their
// number re-keys onto it) instead of the phone thread shadowing it. A LoRa row
// opens the LoRa section, which has no phone or ticket of its own.
function chatOpenFriend(src) {
	var uuid = $(src).attr('uuid') || '';
	var phone = $(src).attr('phone') || '';
	// a group MMS row is read by the phone's thread id, not by the person who
	// spoke last, so the row opens the group instead of that person's thread
	var thread = $(src).attr('thread') || '';
	var section = $(src).attr('data-section') || (uuid ? 'tickets' : 'sms');
	var focus_message = $(src).attr('data-message') || '';
	chatScrollSave(src);
	chatRailAutoClose(src);
	mailPickSet('contact', uuid, src);
	mailPickSet('phone', phone, src);
	mailPickSet('thread', thread, src);
	// A non-person SMS row carries phone/thread and no uuid: the request names
	// the number or group, never a contact, so opening it mints no person.
	var data = {
		timestamp: Date.now(),
		window_maker: 'yes',
		incoming_data: JSON.stringify({ settings: [{ setting: 'subsection', value: section }] })
	};
	if (uuid) { data.mail_contact = uuid; }
	else if (thread) { data.mail_thread = thread; }
	else if (phone) { data.phone = phone; }
	$.ajax({
		url: '/manager/chat',
		type: 'GET',
		data: data,
		success: function (response) {
			var fresh_id = mailWindowIdFromHtml(response);
			windowMaker(response, null, mailWindowFor(src));
			var fresh = mailWindowFor(src);
			if (!fresh.length) { fresh = fresh_id ? $('#' + fresh_id) : fresh; }
			var st = mailState(fresh);
			if (st) { st.section = section; }
			if (typeof chatRailApply === 'function') { chatRailApply(fresh); }
			chatDressMessages(fresh);
			if (typeof chatSearchReset === 'function') { chatSearchReset(fresh); }
			// no ticket: the next message must travel by sms, or it would file on
			// a name that has no ticket thread to read it back from
			if (!uuid && section == 'sms') { mailQuery(fresh, '#mail_transport').val('sms'); }
			chatTransportOptions(fresh);
			chatBackRestore(fresh);
			mailWebSocketStart();
			mailScrollBottom('load', fresh);
			if (focus_message) {
				var hit = mailQuery(fresh, '.mailbox_message[uuid="' + focus_message.replace(/"/g, '') + '"]');
				if (hit.length) {
					hit.addClass('chat_message_hit');
					var box = mailQuery(fresh, '#mailbox')[0];
					if (box && hit[0].scrollIntoView) { hit[0].scrollIntoView({ block: 'center' }); }
					var fst = mailState(fresh);
					if (fst) { fst.pinned = false; }
				}
			}
			mailDotClear();
		}
	});
}
$(document).on('click', '.chat_shell .chat_friend', function () {
	chatOpenFriend(this);
});

// The Chat button an appointment wears (in its Connect group): the person the
// appointment belongs to is the conversation, so the window itself becomes the
// chat - its contents swap to the chat render for that person, keyed to their
// ticket when one is open in their name, else their phone. The title bar keeps
// the person's name and colour; the back button beside the menu puts the
// appointment back, and opening the person again also brings it back.
$(document).on('click', '.appointment .chat_launcher', function () {
	var wind = $(this).closest('.wind');
	var person = $(this).closest('.appointment').attr('app');
	var uuid = $(this).attr('uuid') || '';
	var phone = $(this).attr('phone') || '';
	mailPickSet('contact', uuid, wind);
	mailPickSet('phone', phone, wind);
	mailPickSet('thread', '', wind);
	var data = {
		timestamp: Date.now(),
		window_maker: 'yes',
		// the section is set on the way in, so the sidebar's active button and the
		// transport dropdown agree with the thread the window opens on
		incoming_data: JSON.stringify({ settings: [{ setting: 'subsection', value: uuid ? 'tickets' : 'sms' }] })
	};
	if (uuid) { data.mail_contact = uuid; }
	else { data.phone = phone; }
	$.ajax({
		url: '/manager/chat',
		type: 'GET',
		data: data,
		success: function (response) {
			var contents = $(response).filter('.wind').find('.window_contents').html();
			wind.find('.window_contents').html(contents);
			// the window remembers whose appointment it was, so the back button
			// knows where to return it
			wind.attr('appointment', person);
			wind.attr('app', 'chat');
			mailState(wind);
			mailPickSet('contact', uuid, wind);
			mailPickSet('phone', phone, wind);
			mailPickSet('thread', '', wind);
			wind.find('.chat_back_to_appointment').show();
			// no ticket: the next message must travel by sms, or it would file on
			// a name that has no ticket thread to read it back from
			if (!uuid) { mailQuery(wind, '#mail_transport').val('sms'); }
			chatTransportOptions(wind);
			textareaUpgrader();
			mailWebSocketStart();
			mailScrollBottom('load', wind);
			mailDotClear();
		}
	});
});

// The in-window chat's back button: the window owes an appointment, and this
// renders it back into the same window - the chat stays where it was, and the
// window is the person's again.
$(document).on('click', '.chat_back_to_appointment', function () {
	var wind = $(this).closest('.wind');
	var person = wind.attr('appointment') || '';
	if (!person) { return; }
	var wid = wind.attr('id') || '';
	$.ajax({
		url: '/manager/centre_view',
		type: 'GET',
		data: { app: person, source: 'ws', timestamp: Date.now() },
		success: function (response) {
			var contents = $(response).filter('.wind').find('.window_contents').html();
			wind.find('.window_contents').html(contents);
			wind.attr('app', person);
			wind.removeAttr('appointment');
			// the chat view belonged to the chat that just left the window
			if (wid) { delete mailWindows[wid]; }
			textareaUpgrader();
			appointment_chron();
		}
	});
});

// ---- SMS character counter ------------------------------------------------
// SmsManager.divideMessage() already splits a unicode body correctly; the
// counter just tells the person which alphabet it will use. Unicode bodies
// (emoji, CJK, accented text) are 70 UTF-16 units per segment on most networks,
// GSM-7 bodies 160.
function updateChatSmsCount(el) {
	var win = mailWindowFor(el);
	var box = mailQuery(win, '#chat_sms_count');
	if (!box.length) { return; }
	var msg = mailQuery(win, '#message').val() || '';
	var section = mailQuery(win, '.mail_subsection.active').attr('section') || '';
	var transport_el = mailQuery(win, '#mail_transport');
	var transport = (transport_el.length && transport_el.is(':visible')) ? transport_el.val() : '';
	if (transport == 'webrtc' || !msg.length || (transport != 'sms' && section != 'sms')) { box.text(''); return; }
	var unicode = /[^\x00-\x7F]/.test(msg);
	var units = unicode ? msg.length : Array.from(msg).length;
	var per = unicode ? 70 : 160;
	var segments = Math.max(1, Math.ceil(units / per));
	box.text((unicode ? 'Unicode' : 'GSM') + ' · ' + units + '/' + (per * segments) + ' · ' + segments + ' SMS');
}

// ---- the unsent draft and its history -------------------------------------
// The words in the composer outlive the window: a reload, a crash, a desktop
// view reload or a close does not take them. The shared store
// (public/js/manager/text_history.js) keeps a draft per key and capped
// versions of it. The key follows the conversation, not the field id: the same
// person is one conversation however the window was opened, so it names the
// thread the message files on - the pass thread, then the phone number, then
// the person - and falls back to the section for a room that holds no person.
// Chat has no document under its composer, so a draft is saved with no base and
// only comes back into an empty box; words already typed are never replaced.
var chatDraftSent = '';

function chatHistoryKey(el) {
	var win = mailWindowFor(el);
	return jawnosDraftConversationKey('chat', {
		thread: mailPick('thread', win) || '',
		phone: mailPick('phone', win) || '',
		contact: mailPick('contact', win) || '',
		section: mailQuery(win, '.mail_subsection.active').attr('section') || ''
	});
}

// A draft is offered only to the conversation that was typed into, so the two
// reads that matter are checked again once the store answers: the window may
// have moved on, and the box may have been typed into meanwhile.
function chatDraftRestore(el) {
	var win = mailWindowFor(el);
	if (!win.length || (win.attr('app') || '') != 'chat') { return; }
	var key = chatHistoryKey(el);
	var box = mailQuery(el, '#message');
	if (!key || !box.length || typeof jawnosTextDraftGet !== 'function') { return; }
	if (String(box.val() || '') !== '') { return; }
	jawnosTextDraftGet(key, function (rec) {
		if (!rec || !rec.text) { return; }
		if (String(rec.base || '') !== '') { return; }
		if (chatHistoryKey(el) !== key) { return; }
		var live = mailQuery(el, '#message');
		if (!live.length || String(live.val() || '') !== '') { return; }
		live.val(rec.text).trigger('input');
	});
}

// The press that sends is read before mailbox.js empties the box: keydown for
// Enter, mousedown for the button. What was sent stays in History as a version,
// and the draft goes, so coming back does not restore a delivered message.
// The blur that the same press causes is not a second snapshot.
function chatDraftSend(el) {
	var key = chatHistoryKey(el);
	var text = String(mailQuery(el, '#message').val() || '');
	if (!key || !text) { return; }
	if (typeof jawnosTextSnapshot === 'function') { jawnosTextSnapshot(key, text, true); }
	if (typeof jawnosTextDraftClear === 'function') { jawnosTextDraftClear(key); }
	chatDraftSent = key + '\n' + text;
}

$(document).on('mousedown', '.chat_composer .chat_send', function () { chatDraftSend(this); });
$(document).on('keydown', '.chat_composer #message', function (e) {
	/* Enter sends. The press is taken with it so no newline follows the send,
	   and so the soft keyboard's own Enter key sends rather than only
	   breaking the line. */
	if (e.keyCode == 13 || e.key === 'Enter') { e.preventDefault(); chatDraftSend(this); }
});

$(document).on('input', '.chat_composer #message', function () {
	var key = chatHistoryKey(this);
	if (!key) { return; }
	chatDraftSent = '';
	if (typeof jawnosTextNote === 'function') { jawnosTextNote(key, $(this).val() || '', ''); }
});

// A leave takes a version even if the typing pause never came; the send press
// already took one and its blur must not repeat it.
$(document).on('blur', '.chat_composer #message', function () {
	var key = chatHistoryKey(this);
	var text = String($(this).val() || '');
	if (!key || !text) { return; }
	if (chatDraftSent === (key + '\n' + text)) { chatDraftSent = ''; return; }
	if (typeof jawnosTextSnapshot === 'function') { jawnosTextSnapshot(key, text, true); }
});

// History lists the conversation's versions; a restore goes back through the
// composer's own input event, so the counter and the draft follow the words.
$(document).on('click', '.chat_history', function () {
	var key = chatHistoryKey(this);
	if (!key || typeof jawnosTextHistoryShow !== 'function') { return; }
	var win = mailWindowFor(this);
	var label = mailQuery(win, '#chat_method_label').attr('data-label') || '';
	jawnosTextHistoryShow(key, this, {
		label: label,
		base: '',
		current: function () { return mailQuery(win, '#message').val() || ''; },
		apply: function (text) {
			var box = mailQuery(win, '#message');
			if (!box.length) { return; }
			box.val(text);
			box.trigger('input');
			updateChatSmsCount(win);
		}
	});
});

// ---- emoji -----------------------------------------------------------------
function chatInsertEmoji(emoji, el) {
	var win = mailWindowFor(el);
	var ta = mailQuery(win, '#message')[0];
	if (!ta) { return; }
	var start = ta.selectionStart || 0;
	var end = ta.selectionEnd || 0;
	ta.value = ta.value.slice(0, start) + emoji + ta.value.slice(end);
	ta.selectionStart = ta.selectionEnd = start + emoji.length;
	ta.focus();
	$(ta).trigger('input');
	updateChatSmsCount(win);
}

$(document).on('click', '#mail_emoji_toggle', function (e) {
	e.preventDefault();
	var panel = mailQuery(this, '#chat_emoji_panel');
	panel.prop('hidden', !panel.prop('hidden'));
});

$(document).on('click', '.chat_emoji', function (e) {
	e.preventDefault();
	chatInsertEmoji($(this).attr('data-emoji') || '', this);
});

$(document).on('input keyup', '#message', function () { updateChatSmsCount(this); });
$(document).on('change', '#mail_transport', function () {
	var section = mailQuery(this, '.mail_subsection.active').attr('section');
	chatRememberMethod($(this).val(), this);
	updateChatSmsCount(this);
	chatMethodLabel($(this), section == 'tickets' || section == 'sms', this);
});

// ---- live conversations and unread state -----------------------------------
// Chat hears every chat message on the mail socket and updates the Recent rail
// (newest first, preview, unread badge) while the conversation on screen is the
// only one that gets the bubble appended. The conversation the server rendered
// is named on #conversation, so the client knows what it is looking at without
// trusting a remembered selection from another window.

function chatThreadIdentity(el) {
	var win = mailWindowFor(el);
	if (!win.length || (win.attr('app') || '') !== 'chat') { return null; }
	var conv = mailQuery(win, '#conversation');
	if (!conv.length) { return null; }
	var identity = {
		contact: conv.attr('data-chat-contact') || '',
		phone: conv.attr('data-chat-phone') || '',
		thread: conv.attr('data-chat-thread') || ''
	};
	if (!identity.contact && !identity.phone && !identity.thread) { return null; }
	return identity;
}

// On a narrow phone the rail is a drawer over the thread. While it is open the
// person is in the list, so the conversation behind it is not being read.
function chatViewingIdentity(el) {
	var win = mailWindowFor(el);
	var identity = chatThreadIdentity(win);
	if (!identity) { return null; }
	var rail = mailQuery(win, '#mail_sidebar');
	if (rail.length && rail.is(':visible') && typeof chatRailNarrow === 'function' && chatRailNarrow(win)) {
		return null;
	}
	return identity;
}

function chatPhoneDigits(value) {
	var digits = String(value || '').replace(/\D+/g, '');
	return digits.replace(/^1/, '');
}

// A mailbox message that belongs to a chat conversation (not an email).
function chatMessageIsChat(data) {
	if (!data || data.email) { return false; }
	if ((data.contact || data.mail_contact || '') === 'pen') { return false; }
	if (data.phone || data.contact || data.mail_contact) { return true; }
	if (data.thread && /^mms:/.test(data.thread)) { return true; }
	return false;
}

function chatMessageMatchesThread(el, data) {
	var identity = chatThreadIdentity(el);
	if (!identity || !chatMessageIsChat(data)) { return false; }
	var thread = data.thread || '';
	if (thread && /^mms:/.test(thread)) {
		return !!(identity.thread && identity.thread === thread);
	}
	var contact = data.contact || data.mail_contact || '';
	if (contact && identity.contact && identity.contact === contact) { return true; }
	if (data.phone && identity.phone) {
		var a = chatPhoneDigits(data.phone);
		var b = chatPhoneDigits(identity.phone);
		if (a && b && a === b) { return true; }
	}
	return false;
}

// Refresh the Recent rail from the server's own fragment, so grouping, names,
// previews, order and unread counts stay one rule. A burst of messages folds
// into one fetch.
function chatRecentRefresh(el) {
	$('.wind[app="chat"]').each(function () {
		var win = $(this);
		var st = mailState(win);
		if (!st) { return; }
		clearTimeout(st.recentRefreshTimer);
		st.recentRefreshTimer = setTimeout(function () { chatRecentFetch(win); }, 120);
	});
}

function chatRecentFetch(win) {
	if (!win.length || !mailRoot(win).hasClass('chat_shell')) { return; }
	$.ajax({
		url: '/manager/chat',
		type: 'GET',
		data: { fragment: 'recent', timestamp: Date.now() },
		success: function (r) {
			if (!r || !r.ok) { return; }
			var count = r.count || 0;
			var parsed = $('<div>').append($.parseHTML(r.html || ''));
			var group = parsed.find('#chat_recent_group').first();
			var existing = mailQuery(win, '#chat_recent_group');
			if (!count) {
				if (existing.length) { existing.remove(); }
				mailQuery(win, '.chat_menu_pill[data-chat-pill="recent"]').remove();
			}
			else if (group.length) {
				var pill = mailQuery(win, '.chat_menu_pill[data-chat-pill="recent"]');
				if (existing.length) {
					existing.replaceWith(group);
				}
				else {
					var people = mailQuery(win, '.chat_shell [data-chat_group="people"]').closest('.chat_rail_group');
					if (people.length) { people.before(group); }
					else { mailQuery(win, '#mail_sidebar').prepend(group); }
				}
				if (pill.length) {
					var badge = pill.find('.chat_menu_pill_count');
					if (!badge.length) { badge = $('<span class="chat_menu_pill_count"></span>').appendTo(pill); }
					badge.text(count);
				}
				else {
					var label = group.find('.chat_rail_subhead_label').first().text() || 'Recent';
					var freshPill = $('<button type="button" class="chat_menu_pill" data-chat-pill="recent"></button>').text(label);
					freshPill.append($('<span class="chat_menu_pill_count"></span>').text(count));
					var peoplePill = mailQuery(win, '.chat_menu_pill[data-chat-pill="people"]');
					if (peoplePill.length) { peoplePill.before(freshPill); }
					else { mailQuery(win, '#chat_menu_pills').prepend(freshPill); }
				}
			}
			if (typeof chatGroupsApply === 'function') { chatGroupsApply(win); }
			if (typeof chatMenuModeApply === 'function') { chatMenuModeApply(win); }
		}
	});
}

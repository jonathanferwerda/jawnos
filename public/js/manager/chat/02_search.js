// ---- search -----------------------------------------------------------------
// The Chat header's search button expands to a field over the conversation.
// It looks through the rail's phones and people and through the house's chat
// messages; /manager/chat/search decrypts the sealed bodies to match. A result
// carries the same uuid/phone/thread/section selectors as a friend row, so
// chatOpenFriend opens it; a message result also carries data-message so the
// opened thread lands on that bubble.

function chatSearchT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function chatSearchState(win) {
	var st = mailState(win);
	if (st && typeof st.chatSearchSeq !== 'number') { st.chatSearchSeq = 0; }
	return st;
}

function chatSearchShowEmpty(win) {
	mailQuery(win, '.chat_shell').removeClass('chat_searching');
	var results = mailQuery(win, '#chat_search_results');
	results.prop('hidden', true).empty();
}

function chatSearchRestoreRail(win) {
	if (typeof chatRailApply === 'function') { chatRailApply(win); }
	if (typeof chatScrollRestore === 'function') { chatScrollRestore(win); }
}

function chatSearchOpen(el) {
	var win = mailWindowFor(el);
	var box = mailQuery(win, '.chat_search');
	if (!box.length) { return; }
	box.prop('hidden', false);
	mailQuery(win, '.chat_shell').addClass('chat_search_open');
	mailQuery(win, '#chat_search_toggle').attr('aria-expanded', 'true');
	var input = mailQuery(win, '#chat_search_input');
	if (input.length) { setTimeout(function () { input.focus(); }, 0); }
}

function chatSearchClose(el, keepValue) {
	var win = mailWindowFor(el);
	var box = mailQuery(win, '.chat_search');
	var input = mailQuery(win, '#chat_search_input');
	box.prop('hidden', true);
	mailQuery(win, '.chat_shell').removeClass('chat_search_open');
	mailQuery(win, '#chat_search_toggle').attr('aria-expanded', 'false');
	if (input.length && !keepValue) { input.val(''); }
	chatSearchShowEmpty(win);
	chatSearchRestoreRail(win);
}

function chatSearchReset(el) {
	var win = mailWindowFor(el);
	var st = chatSearchState(win);
	if (st) {
		st.chatSearchSeq = (st.chatSearchSeq || 0) + 1;
		clearTimeout(st.chatSearchTimer);
	}
	chatSearchClose(win, false);
}

function chatSearchClearQuery(el) {
	var win = mailWindowFor(el);
	var input = mailQuery(win, '#chat_search_input');
	if (input.length) { input.val('').trigger('input'); input.focus(); }
}

function chatSearchPersonRow(p) {
	var row = $('<div class="chat_search_result chat_search_person">')
		.attr('role', 'button').attr('tabindex', '0')
		.attr('uuid', p.uuid || '')
		.attr('phone', p.phone || '')
		.attr('thread', p.thread || '')
		.attr('data-section', p.section || 'sms');
	var initial = ((p.name || p.phone || '?').replace(/^\s+/, '').charAt(0) || '?').toUpperCase();
	row.append($('<span class="chat_friend_avatar">').text(initial));
	var text = $('<span class="chat_friend_text">');
	text.append($('<span class="chat_friend_name">').text(p.name || p.phone || ''));
	if (p.phone) { text.append($('<span class="chat_friend_meta">').text(p.phone)); }
	row.append(text);
	return row;
}

function chatSearchMessageRow(m) {
	var uuid = (m.section === 'tickets') ? (m.contact || '') : '';
	var row = $('<div class="chat_search_result chat_search_message">')
		.attr('role', 'button').attr('tabindex', '0')
		.attr('uuid', uuid)
		.attr('phone', m.phone || '')
		.attr('thread', m.thread || '')
		.attr('data-section', m.section || 'sms')
		.attr('data-message', m.uuid || '');
	var title = m.name || m.phone || '';
	if (m.timestamp) {
		var d = new Date(parseInt(m.timestamp, 10));
		if (!isNaN(d.getTime())) { title += ' \u00b7 ' + d.toLocaleDateString(); }
	}
	row.append($('<span class="chat_search_message_name">').text(title));
	row.append($('<span class="chat_search_message_preview">').text(m.body || ''));
	return row;
}

function chatSearchShowResults(win, r) {
	var shell = mailQuery(win, '.chat_shell');
	var box = mailQuery(win, '#chat_search_results');
	var people = (r && r.people) || [];
	var messages = (r && r.messages) || [];
	box.empty();
	if (!people.length && !messages.length) {
		box.append($('<div class="chat_rail_empty">').text(chatSearchT('No matches')));
	}
	else {
		if (people.length) {
			box.append($('<div class="chat_search_head">').text(chatSearchT('People')));
			people.forEach(function (p) { box.append(chatSearchPersonRow(p)); });
		}
		if (messages.length) {
			box.append($('<div class="chat_search_head">').text(chatSearchT('Messages')));
			messages.forEach(function (m) { box.append(chatSearchMessageRow(m)); });
		}
	}
	box.prop('hidden', false);
	shell.addClass('chat_searching');
	var rail = mailQuery(win, '#mail_sidebar');
	if (rail.length) { rail.show(); }
	mailQuery(win, '#mail_hamburger').attr('aria-expanded', 'true');
}

function chatSearchRun(q, el, immediate) {
	var win = mailWindowFor(el);
	var st = chatSearchState(win);
	q = $.trim(q || '');
	if (st) { clearTimeout(st.chatSearchTimer); }
	if (q.length < 2) {
		if (st) { st.chatSearchSeq = (st.chatSearchSeq || 0) + 1; }
		chatSearchShowEmpty(win);
		chatSearchRestoreRail(win);
		return;
	}
	var seq = st ? ++st.chatSearchSeq : 0;
	var run = function () {
		$.ajax({
			url: '/manager/chat/search',
			type: 'GET',
			data: { q: q },
			success: function (r) {
				var now = chatSearchState(win);
				if (now && now.chatSearchSeq !== seq) { return; }
				var cur = mailQuery(win, '#chat_search_input').val() || '';
				if ($.trim(cur) !== q) { return; }
				chatSearchShowResults(win, r);
			}
		});
	};
	if (immediate) { run(); }
	else if (st) { st.chatSearchTimer = setTimeout(run, 260); }
	else { setTimeout(run, 260); }
}

$(document).on('click', '#chat_search_toggle', function () {
	var win = mailWindowFor(this);
	var box = mailQuery(win, '.chat_search');
	if (box.prop('hidden')) { chatSearchOpen(this); }
	else { chatSearchClose(this, false); }
});
$(document).on('click', '#chat_search_clear', function () { chatSearchClearQuery(this); });
$(document).on('input', '#chat_search_input', function () { chatSearchRun($(this).val() || '', this); });
$(document).on('keydown', '#chat_search_input', function (e) {
	if (e.key === 'Escape') { e.preventDefault(); chatSearchClose(this, false); }
	else if (e.key === 'Enter') { e.preventDefault(); chatSearchRun($(this).val() || '', this, true); }
});
$(document).on('click', '.chat_shell .chat_search_result', function () { chatOpenFriend(this); });
$(document).on('keydown', '.chat_shell .chat_search_result', function (e) {
	if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); chatOpenFriend(this); }
});

// ---- assign an unassigned number to a person --------------------------------
// A number the house has never named is its own app, so the thread header shows
// the number once with an add button. The button opens a search over the house's
// people (private appointments stay out of it); choosing one gives the number
// and everything filed under it to that person and reloads the conversation as
// theirs. The same control rides each Unknown number row in the rail.

function chatAssignT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function chatAssignPanel(win) {
	return mailQuery(win, '.chat_assign_panel');
}

function chatAssignClose(el) {
	var win = mailWindowFor(el);
	var panel = chatAssignPanel(win);
	if (!panel.length) { return; }
	panel.prop('hidden', true);
	mailQuery(win, '.chat_assign_toggle').attr('aria-expanded', 'false');
}

function chatAssignOpen(phone, el) {
	var win = mailWindowFor(el);
	var panel = chatAssignPanel(win);
	if (!panel.length) { return; }
	phone = String(phone || '');
	panel.attr('data-phone', phone);
	panel.prop('hidden', false);
	var esc = phone.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
	mailQuery(win, '.chat_assign_toggle[data-phone="' + esc + '"]').attr('aria-expanded', 'true');
	panel.find('.chat_assign_results').empty();
	panel.find('.chat_assign_status').text('');
	var input = panel.find('.chat_assign_input');
	if (input.length) {
		input.val('');
		setTimeout(function () { input.focus(); }, 0);
	}
}

function chatAssignPersonRow(p) {
	var row = $('<button type="button" class="chat_assign_result" role="option">')
		.attr('data-app', p.app || '');
	var initial = ((p.name || p.app || '?').replace(/^\s+/, '').charAt(0) || '?').toUpperCase();
	if (p.picture) {
		row.append($('<span class="chat_friend_avatar">').append($('<img>').attr('src', p.picture).attr('alt', '')));
	}
	else {
		row.append($('<span class="chat_friend_avatar">').text(initial));
	}
	row.append($('<span class="chat_friend_name">').text(p.name || p.app || ''));
	return row;
}

function chatAssignResults(win, r) {
	var panel = chatAssignPanel(win);
	var results = panel.find('.chat_assign_results');
	var status = panel.find('.chat_assign_status');
	results.empty();
	var people = (r && r.people) || [];
	if (!people.length) {
		status.text(r && r.ok ? chatAssignT('No matching people') : ((r && r.error) || chatAssignT('No matching people')));
		return;
	}
	status.text('');
	people.forEach(function (p) { results.append(chatAssignPersonRow(p)); });
}

function chatAssignSearch(el) {
	var win = mailWindowFor(el);
	var panel = chatAssignPanel(win);
	var st = mailState(win);
	var q = $.trim(panel.find('.chat_assign_input').val() || '');
	var results = panel.find('.chat_assign_results');
	var status = panel.find('.chat_assign_status');
	if (st) { clearTimeout(st.chatAssignTimer); }
	if (!q.length) {
		if (st) { st.chatAssignSeq = (st.chatAssignSeq || 0) + 1; }
		results.empty();
		status.text('');
		return;
	}
	var seq = 0;
	if (st) { st.chatAssignSeq = (st.chatAssignSeq || 0) + 1; seq = st.chatAssignSeq; }
	var run = function () {
		$.ajax({
			url: '/manager/chat/people',
			type: 'GET',
			data: { q: q },
			success: function (r) {
				var now = mailState(win);
				if (now && now.chatAssignSeq !== seq) { return; }
				var cur = panel.find('.chat_assign_input').val() || '';
				if ($.trim(cur) !== q) { return; }
				chatAssignResults(win, r);
			}
		});
	};
	if (st) { st.chatAssignTimer = setTimeout(run, 180); }
	else { setTimeout(run, 180); }
}

// The phone in the person's hand updates its own address book: a manager on
// the phone has already written it through the device bridge, so this only
// runs when the page itself is in the app and the response did not say so.
function chatAssignSaveContact(r) {
	if (!r || r.contact === 'created' || r.contact === 'updated' || r.contact === 'exists') { return; }
	if (!window.JawnContacts || typeof window.JawnContacts.save !== 'function') { return; }
	var name = r.name || '';
	var phone = r.phone || '';
	if (!name || !phone) { return; }
	try {
		var raw = window.JawnContacts.save(name, phone);
		var res = (typeof raw === 'string') ? JSON.parse(raw) : raw;
		if (res && res.error === 'no-permission' && typeof window.JawnContacts.request === 'function') {
			window.JawnContacts.request();
		}
	}
	catch (e) { }
}

function chatAssignReload(win, r) {
	var uuid = (r && r.ticket_uuid) || '';
	var phone = (r && r.phone) || mailPick('phone', win) || '';
	mailPickSet('contact', uuid, win);
	mailPickSet('phone', phone, win);
	mailPickSet('thread', '', win);
	var section = uuid ? 'tickets' : 'sms';
	var data = {
		timestamp: Date.now(),
		window_maker: 'yes',
		incoming_data: JSON.stringify({ settings: [{ setting: 'subsection', value: section }] })
	};
	if (uuid) { data.mail_contact = uuid; }
	else if (phone) { data.phone = phone; }
	$.ajax({
		url: '/manager/chat',
		type: 'GET',
		data: data,
		success: function (response) {
			windowMaker(response, null, win);
			var fresh = mailWindowFor(win);
			if (!fresh.length) { return; }
			var st = mailState(fresh);
			if (st) { st.section = section; }
			if (typeof chatRailApply === 'function') { chatRailApply(fresh); }
			if (typeof chatDressMessages === 'function') { chatDressMessages(fresh); }
			if (typeof chatTransportOptions === 'function') { chatTransportOptions(fresh); }
			if (typeof mailWebSocketStart === 'function') { mailWebSocketStart(); }
			if (typeof mailScrollBottom === 'function') { mailScrollBottom('load', fresh); }
		}
	});
}

// The console command the server sends after a number is reassigned (from the
// chat or from the phone's address-book sync): redraw every open Chat window in
// place, keeping the conversation it was showing.
function chatReloadWindows() {
	$('.wind[app="chat"]').each(function () { mailMaker({}, 'chat', this); });
}

$(document).on('click', '.chat_shell .chat_assign_toggle', function (e) {
	e.preventDefault();
	e.stopPropagation();
	e.stopImmediatePropagation();
	var win = mailWindowFor(this);
	var phone = String($(this).attr('data-phone') || mailPick('phone', win) || '');
	var panel = chatAssignPanel(win);
	if (panel.length && !panel.prop('hidden') && (panel.attr('data-phone') || '') == phone) {
		chatAssignClose(this);
		return;
	}
	chatAssignOpen(phone, this);
});
$(document).on('input', '.chat_shell .chat_assign_input', function () { chatAssignSearch(this); });
$(document).on('keydown', '.chat_shell .chat_assign_input', function (e) {
	if (e.key === 'Escape') { e.preventDefault(); chatAssignClose(this); }
});
$(document).on('click', '.chat_shell .chat_assign_result', function (e) {
	e.preventDefault();
	var win = mailWindowFor(this);
	var panel = chatAssignPanel(win);
	var phone = String(panel.attr('data-phone') || mailPick('phone', win) || '');
	var app = $(this).attr('data-app') || '';
	if (!phone || !app) { return; }
	panel.find('.chat_assign_result').prop('disabled', true);
	panel.find('.chat_assign_status').text(chatAssignT('Assigning…'));
	$.post('/manager/chat/assign', { phone: phone, app: app }, function (r) {
		if (!r || !r.ok) {
			panel.find('.chat_assign_result').prop('disabled', false);
			var msg = (r && r.error == 'already assigned' && r.name)
				? chatAssignT('Already assigned to') + ' ' + r.name
				: ((r && r.error) || chatAssignT('Could not assign the number'));
			panel.find('.chat_assign_status').text(msg);
			return;
		}
		chatAssignSaveContact(r);
		chatAssignReload(win, r);
	}).fail(function () {
		panel.find('.chat_assign_result').prop('disabled', false);
		panel.find('.chat_assign_status').text(chatAssignT('Could not reach the manager'));
	});
});

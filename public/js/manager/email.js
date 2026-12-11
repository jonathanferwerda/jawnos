/* [[js-split]]
   email.js is part 1. The rest live in email/ in name order:
     01_move_delete_toast.js - move menu, star, trash with undo, attachment download and toast
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// The Email app. It is Mailbox's email section as an app of its own: the panel it
// opens is the shared mailbox render, scoped to this one section (see
// /manager/email and mail_checker), so the folder list, the address picker, the
// conversation view and the socket all come from the one place.
//
// The email window reads and writes in place rather than in the window drawer:
// opening a letter (or Compose) fills #mail_reader over the list, and Back (or
// Cancel, or a completed Send) returns to it. The list loads a page at a time
// (/manager/mail/email/list) in the chosen order - date, sender or subject,
// ascending or descending, remembered as a setting. The rows are always in
// ascending order; a descending list starts at its foot and loads more above it.
// Letters can be ticked (a checkbox each, or Select all) for the bulk bar and
// dragged onto a folder to be filed. Everything here is scoped to
// .wind[app="email"] so the Mailbox umbrella and Chat keep their own behaviour.
//
// One Email window, one view: its folder, search, sort, list scroll, ticks, open
// reader/compose and drag set live in the window's slot (mailState, see
// public/js/mailbox.js). The account and the socket are shared, and a message's
// server record is shared; only the view of them is per window.
$(document).on('click', '#email_toggle', function () {
	$.ajax({
		url: '/manager/email',
		type: 'GET',
		data: { timestamp: Date.now(), window_maker: 'yes' },
		success: function (response) { windowMaker(response); }
	});
});

// Search is debounced per window; a single window keeps the legacy timer.
var emailSearchTimeout;

// The sort of the window in hand, from its own toolbar.
function emailSortOf(el) {
	return {
		by: mailQuery(el, '#email_sort_by').val() || 'date',
		dir: mailQuery(el, '#email_sort_dir').attr('dir') || 'desc'
	};
}

// ---- the list, a page at a time ---------------------------------------------

// The whole window's list pane, used only for the Contacts folder (the address
// picker), which the paged endpoint does not serve.
function emailListFull(done, el) {
	var win = mailWindowFor(el);
	$.ajax({
		url: '/manager/email',
		type: 'GET',
		// the account is shared; each window shows its own folder
		data: { timestamp: Date.now(), window_maker: 'yes', email: localStorage.getItem('mail_email') },
		success: function (response) {
			var fresh = $(response).find('#mail_list').html();
			if (fresh !== undefined && fresh !== null) { mailQuery(win, '#mail_list').html(fresh); }
			var st = mailState(win);
			if (st) { st.loadingMore = 0; }
			mailQuery(win, '#mail_list').attr('searching', 'no').scrollTop(0);
			if (typeof mailDotClear == 'function') { mailDotClear(); }
			if (typeof done == 'function') { done(); }
		}
	});
}

function emailCurrentFolder(el) {
	var st = mailState(mailWindowFor(el));
	if (st && st.folder) { return st.folder; }
	return mailQuery(el, '.email_folder_button.selected').attr('button') || 'inbox';
}

// The first page of the current folder in the current order, at the end the
// direction asks for (a descending list starts at its newest, its foot).
function emailListReset(done, el) {
	var win = mailWindowFor(el);
	var st = mailState(win);
	var folder = emailCurrentFolder(win);
	if (st) { st.folder = folder; }
	if (folder === 'contacts') { emailListFull(done, win); return; }
	var sort = emailSortOf(win);
	$.ajax({
		url: '/manager/mail/email/list',
		type: 'GET',
		data: { folder: folder, sort: sort.by, dir: sort.dir, offset: 0, limit: 50 },
		success: function (r) {
			mailQuery(win, '#email_list_body').html(r.html);
			mailQuery(win, '#email_list_more').attr('data-sort', sort.by).attr('data-dir', sort.dir).attr('data-offset', r.offset).attr('data-more-up', r.more_up).attr('data-more-down', r.more_down);
			if (st) { st.loadingMore = 0; st.sortBy = sort.by; st.sortDir = sort.dir; }
			mailQuery(win, '#mail_list').attr('searching', 'no');
			emailSelectionClear(win);
			emailAnchor(win);
			if (st && st.listScroll) { mailQuery(win, '#mail_list').scrollTop(st.listScroll); }
			if (typeof mailDotClear == 'function') { mailDotClear(); }
			if (typeof done == 'function') { done(); }
		}
	});
}

function emailAnchor(el) {
	var l = mailQuery(el, '#mail_list')[0];
	if (!l) { return; }
	if (mailQuery(el, '#email_list_more').attr('data-dir') === 'desc') { l.scrollTop = l.scrollHeight; }
	else { l.scrollTop = 0; }
}

// The next page: appended below an ascending list, prepended above a descending
// one (and the scroll kept steady while the rows come in above).
function emailLoadMore(el) {
	var win = mailWindowFor(el);
	var st = mailState(win);
	var m = mailQuery(win, '#email_list_more');
	if (st && st.loadingMore) { return; }
	var dir = m.attr('data-dir');
	if (dir === 'desc' ? m.attr('data-more-up') !== '1' : m.attr('data-more-down') !== '1') { return; }
	if (st) { st.loadingMore = 1; }
	var l = mailQuery(win, '#mail_list')[0];
	var before = l.scrollHeight;
	$.ajax({
		url: '/manager/mail/email/list',
		type: 'GET',
		data: { folder: m.attr('data-folder'), sort: m.attr('data-sort'), dir: dir, offset: m.attr('data-offset'), limit: 50 },
		success: function (r) {
			if (dir === 'desc') { mailQuery(win, '#email_list_body').prepend(r.html); }
			else { mailQuery(win, '#email_list_body').append(r.html); }
			m.attr('data-offset', r.offset).attr('data-more-up', r.more_up).attr('data-more-down', r.more_down);
			if (dir === 'desc') { l.scrollTop += (l.scrollHeight - before); }
			if (st) { st.loadingMore = 0; }
		},
		error: function () { if (st) { st.loadingMore = 0; } }
	});
}

// A scroll does not bubble, so this is a capture-phase listener rather than a
// delegated one (the list element is kept and only its insides are swapped).
// A descending list loads more as it is scrolled *up*; an ascending one down.
document.addEventListener('scroll', function (e) {
	var t = e.target;
	if (!t || t.id !== 'mail_list') { return; }
	var win = mailWind(t);
	var st = mailState(win);
	if (st) { st.listScroll = t.scrollTop; }
	var m = mailQuery(t, '#email_list_more')[0];
	if (!m) { return; }
	if (m.getAttribute('data-dir') === 'desc') {
		if (m.getAttribute('data-more-up') === '1' && t.scrollTop < 160) { emailLoadMore(win); }
	}
	else if (m.getAttribute('data-more-down') === '1' && t.scrollTop + t.clientHeight >= t.scrollHeight - 160) {
		emailLoadMore(win);
	}
}, true);

// The list is the resting view; the reader covers it.
function emailShowList(el) {
	var win = mailWindowFor(el);
	mailQuery(win, '#mail_reader').hide();
	mailQuery(win, '#mail_reader_content').empty();
	mailQuery(win, '#mail_list').show();
	var st = mailState(win);
	if (st) { st.readerOpen = false; }
}

// ---- the reading pane -------------------------------------------------------
function emailReaderOpen(html, el) {
	var win = mailWindowFor(el);
	mailQuery(win, '#mail_reader_content').html(html);
	mailQuery(win, '#mail_list').hide();
	mailQuery(win, '#mail_reader').show();
	mailQuery(win, '#mail_reader').scrollTop(0);
	var st = mailState(win);
	if (st) { st.readerOpen = true; }
	// a compose body is a rich editor (textarea[upgradeable]) - the upgrader runs
	// on render, so tell it the pane changed or the quoted letter shows as raw html
	if (typeof textareaUpgrader == 'function') { textareaUpgrader(); }
}
function emailReaderClose(el) {
	// resolve the window before the pane is emptied: a clicked control inside it
	// is detached once the markup goes, and must not fall back to another window
	var win = mailWindowFor(el);
	emailShowList(win);
	// the folder may have moved (a send lands in Sent, a delete leaves), so the
	// list is refetched rather than trusted
	emailListReset(null, win);
}

$(document).on('click', '#mail_reader_back', function () { emailReaderClose(this); });

// A folder: remember it, mark it, reload the list (and leave the reading pane).
function emailFolder(button, el) {
	var st = mailState(mailWindowFor(el));
	if (button === 'contacts') {
		settingSetter({ 'app': 'mail', 'setting': 'email_folder_selection', 'value': button });
		mailQuery(el, '.email_folder_button').removeClass('selected');
		mailQuery(el, '.email_folder_button[button="' + button + '"]').addClass('selected');
		mailQuery(el, '#email_search').val('');
		if (st) { st.folder = button; }
		emailShowList(el);
		emailListFull(null, el);
		return;
	}
	settingSetter({ 'app': 'mail', 'setting': 'email_folder_selection', 'value': button });
	mailQuery(el, '.email_folder_button').removeClass('selected');
	mailQuery(el, '.email_folder_button[button="' + button + '"]').addClass('selected');
	mailQuery(el, '#email_search').val('');
	if (st) { st.folder = button; st.listScroll = 0; }
	emailShowList(el);
	emailListReset(null, el);
}

$(document).on('click', '.wind[app="email"] .email_folder_button', function (e) {
	if ($(e.target).hasClass('email_folder_remove')) { return; }
	emailFolder($(this).attr('button'), this);
});

// An address: remember it (the shared sender and the socket read it), mark it,
// and show its folder.
$(document).on('click', '.wind[app="email"] .email_account_row', function () {
	var email = $(this).attr('email');
	localStorage.setItem('mail_email', email);
	mailPickSet('phone', '', this);
	mailQuery(this, '.email_account_row').removeClass('active');
	$(this).addClass('active');
	mailQuery(this, '#mail_sidebar .email_rail_account').text(email);
	emailShowList(this);
	emailListFull(null, this);
});

// ---- the rail, the search, and the sort -------------------------------------
$(document).on('click', '#email_rail_toggle', function () {
	mailQuery(this, '#mail_sidebar').toggle();
});

// Refetch the rail so a new (or removed) folder, and the counts, show at once.
function emailRailRefresh(done, el) {
	var win = mailWindowFor(el);
	$.ajax({
		url: '/manager/mail/email/rail',
		type: 'GET',
		data: { email: localStorage.getItem('mail_email') || '' },
		success: function (r) {
			mailQuery(win, '#mail_sidebar').html(r.html);
			emailBulkFolders(win);
			if (typeof done == 'function') { done(); }
		}
	});
}

// Keep the bulk bar's folder list in step with the rail.
function emailBulkFolders(el) {
	var win = mailWindowFor(el);
	var sel = mailQuery(win, '#email_bulk_folder');
	var cur = sel.val();
	sel.find('option:not(:first)').remove();
	mailQuery(win, '#email_main_buttons .email_folder_button').each(function () {
		var f = $(this).attr('button');
		if (f === 'contacts' || f === 'starred' || f === 'outbox') { return; }
		sel.append($('<option></option>').attr('value', f).text($(this).find('.email_folder_name').text()));
	});
	sel.val(cur || '');
}

$(document).on('click', '#email_new_folder', function () {
	var el = this;
	jawnosPrompt('New folder name', '', function (name) {
		if (!name) { return; }
		$.post('/manager/mail/email/folder/add', { name: name }, function (r) {
			if (r.result === 'ok') { emailRailRefresh(null, el); emailToast('Folder made', null, null, el); }
			else if (r.result === 'exists') { emailToast('That folder already exists', null, null, el); }
			else { emailToast('That name cannot be used', null, null, el); }
		});
	});
});

$(document).on('click', '.email_folder_remove', function () {
	var el = this;
	var name = $(this).attr('folder');
	$.post('/manager/mail/email/folder/remove', { name: name }, function (r) {
		if (r.result !== 'ok') { return; }
		emailRailRefresh(function () {
			if (emailCurrentFolder(el) === name) {
				settingSetter({ 'app': 'mail', 'setting': 'email_folder_selection', 'value': 'inbox' });
				mailQuery(el, '.email_folder_button').removeClass('selected');
				mailQuery(el, '.email_folder_button[button="inbox"]').addClass('selected');
				var st = mailState(mailWindowFor(el));
				if (st) { st.folder = 'inbox'; }
			}
			emailListReset(null, el);
		}, el);
		emailToast('Folder removed; its mail is back in the Inbox', null, null, el);
	});
});

function emailSortPersist(el) {
	var sort = emailSortOf(el);
	settingSetter({ 'app': 'mail', 'setting': 'email_sort', 'value': JSON.stringify({ by: sort.by, dir: sort.dir }) });
	var st = mailState(mailWindowFor(el));
	if (st) { st.sortBy = sort.by; st.sortDir = sort.dir; st.listScroll = 0; }
	mailQuery(el, '#email_search').val('');
	mailQuery(el, '#mail_list').attr('searching', 'no');
	emailListReset(null, el);
}
$(document).on('change', '#email_sort_by', function () { emailSortPersist(this); });
$(document).on('click', '#email_sort_dir', function () {
	var b = $(this);
	var next = b.attr('dir') === 'asc' ? 'desc' : 'asc';
	b.attr('dir', next).html(next === 'asc' ? '&uarr;' : '&darr;');
	emailSortPersist(this);
});

// Search the words themselves: subject, body, sender and the copies. The server
// decrypts to match, so this is a request rather than a filter of what is
// already on screen.
function emailSearchRun(q, el) {
	var win = mailWindowFor(el);
	var st = mailState(win);
	if (st) { clearTimeout(st.searchTimer); }
	clearTimeout(emailSearchTimeout);
	var run = setTimeout(function () {
		if (q.length < 2) {
			mailQuery(win, '#mail_list').attr('searching', 'no');
			emailListReset(null, win);
			return;
		}
		var sort = emailSortOf(win);
		$.ajax({
			url: '/manager/mail/email/search',
			type: 'GET',
			data: { q: q, folder: emailCurrentFolder(win), sort: sort.by, dir: sort.dir },
			success: function (r) {
				mailQuery(win, '#email_list_body').html(r.html);
				mailQuery(win, '#email_list_more').attr('data-more-up', '0').attr('data-more-down', '0').attr('data-offset', '0').attr('data-dir', r.dir);
				mailQuery(win, '#mail_list').attr('searching', 'yes').scrollTop(0);
				if (st) { st.search = q; st.listScroll = 0; }
				emailSelectionClear(win);
				emailToast(r.count + (r.count == 1 ? ' message' : ' messages') + ' for \u201c' + q + '\u201d', null, null, win);
			}
		});
	}, 300);
	if (st) { st.searchTimer = run; } else { emailSearchTimeout = run; }
}
$(document).on('input', '#email_search', function () { emailSearchRun($(this).val(), this); });

$(document).on('click', '#email_refresh', function () {
	mailQuery(this, '#email_search').val('');
	mailQuery(this, '#mail_list').attr('searching', 'no');
	var st = mailState(mailWindowFor(this));
	if (st) { st.search = ''; st.listScroll = 0; }
	emailListReset(null, this);
	emailRailRefresh(null, this);
});

$(document).on('click', '#email_mark_read', function () {
	var el = this;
	$.post('/manager/mail/email/mark_read', { folder: emailCurrentFolder(el) }, function (r) {
		emailListReset(null, el);
		emailRailRefresh(null, el);
		emailToast((r.count || 0) + ' marked read', null, null, el);
	});
});

$(document).on('click', '#email_empty_trash', function () {
	var el = this;
	$.post('/manager/mail/email/empty_trash', {}, function (r) {
		emailListReset(null, el);
		emailRailRefresh(null, el);
		emailToast((r.count || 0) + ' deleted from Trash', null, null, el);
	});
});

// ---- the selection and the bulk bar -----------------------------------------
function emailSelectionMap(el) {
	var st = mailState(mailWindowFor(el));
	return st ? st.selection : {};
}
function emailSelectionCount(el) { return Object.keys(emailSelectionMap(el)).length; }
function emailSelectionSync(el) {
	var sel = emailSelectionMap(el);
	var n = emailSelectionCount(el);
	mailQuery(el, '#email_bulk_bar').toggle(n > 0);
	mailQuery(el, '#email_bulk_count').text(n + ' selected');
	var all = mailQuery(el, '#email_list_body .email_check').length;
	var checked = mailQuery(el, '#email_list_body .email_check:checked').length;
	mailQuery(el, '#email_select_all').prop('checked', all > 0 && all === checked);
}
function emailSelectionClear(el) {
	var st = mailState(mailWindowFor(el));
	if (st) { st.selection = {}; }
	mailQuery(el, '#email_list_body .email_check').prop('checked', false);
	emailSelectionSync(el);
}

$(document).on('change', '.wind[app="email"] .email_check', function () {
	var sel = emailSelectionMap(this);
	var uuid = $(this).attr('uuid');
	if (this.checked) { sel[uuid] = true; } else { delete sel[uuid]; }
	emailSelectionSync(this);
});
$(document).on('change', '.wind[app="email"] #email_select_all', function () {
	var on = this.checked;
	mailQuery(this, '#email_list_body .email_check').each(function () {
		this.checked = on;
		var uuid = $(this).attr('uuid');
		var sel = emailSelectionMap(this);
		if (on) { sel[uuid] = true; } else { delete sel[uuid]; }
	});
	emailSelectionSync(this);
});

function emailBulk(action, folder, uuids, el) {
	var win = mailWindowFor(el);
	var list = uuids || Object.keys(emailSelectionMap(win));
	if (!list.length) { return; }
	$.post('/manager/mail/email/bulk', { action: action, folder: folder || '', uuids: list.join(',') }, function () {
		emailSelectionClear(win);
		emailListReset(null, win);
		emailRailRefresh(null, win);
		if (action === 'delete') { emailToast('Moved to Trash', null, null, win); }
		else if (action === 'move' && folder) { emailToast('Moved to ' + folder, null, null, win); }
	});
}
$(document).on('change', '#email_bulk_folder', function () {
	var to = $(this).val();
	if (!to) { return; }
	$(this).val('');
	emailBulk('move', to, null, this);
});
$(document).on('click', '#email_bulk_read', function () { emailBulk('read', null, null, this); });
$(document).on('click', '#email_bulk_unread', function () { emailBulk('unread', null, null, this); });
$(document).on('click', '#email_bulk_delete', function () { emailBulk('delete', null, null, this); });
$(document).on('click', '#email_bulk_clear', function () { emailSelectionClear(this); });

// ---- drag and drop onto a folder --------------------------------------------
$(document).on('dragstart', '.wind[app="email"] .email_message', function (e) {
	var uuid = $(this).attr('uuid');
	var st = mailState(mailWindowFor(this));
	var sel = emailSelectionMap(this);
	var uuids = sel[uuid] ? Object.keys(sel) : [uuid];
	if (st) { st.dragUuids = uuids; }
	var dt = e.originalEvent && e.originalEvent.dataTransfer;
	if (dt) { dt.setData('text/plain', uuids.join(',')); dt.effectAllowed = 'move'; }
	$(this).addClass('email_dragging');
});
$(document).on('dragend', '.wind[app="email"] .email_message', function () {
	$(this).removeClass('email_dragging');
	mailQuery(this, '.email_drop_hover').removeClass('email_drop_hover');
});
$(document).on('dragover', '.wind[app="email"] .email_folder_button[data-nodrop!="1"]', function (e) {
	e.preventDefault();
	$(this).addClass('email_drop_hover');
});
$(document).on('dragleave', '.wind[app="email"] .email_folder_button', function () {
	$(this).removeClass('email_drop_hover');
});
$(document).on('drop', '.wind[app="email"] .email_folder_button[data-nodrop!="1"]', function (e) {
	e.preventDefault();
	$(this).removeClass('email_drop_hover');
	var to = $(this).attr('button');
	var st = mailState(mailWindowFor(this));
	var fallback = st ? st.dragUuids.join(',') : '';
	var raw = (e.originalEvent && e.originalEvent.dataTransfer.getData('text/plain')) || fallback;
	var list = raw.split(',').filter(function (x) { return x; });
	if (!list.length) { return; }
	emailBulk(to === 'trash' ? 'delete' : 'move', to === 'trash' ? '' : to, list, this);
});

// Open one message (its whole thread) in the pane.
function emailOpenMessage(uuid, el) {
	$.ajax({
		url: '/manager/mail/email/read',
		type: 'GET',
		data: { uuid: uuid },
		success: function (response) { emailReaderOpen(response.html, el); }
	});
}

// The reading pane's actions: Reply / Reply all / Forward, Edit a draft, Star,
// mark Unread, Restore out of Trash, and Move.
$(document).on('click', '.wind[app="email"] .mail_action', function () {
	var el = this;
	var action = $(this).attr('mail_action');
	var uuid = $(this).attr('uuid');
	var folder = $(this).closest('.mail_reader_message').attr('folder') || '';
	if (action == 'edit') { emailCompose('email', uuid, this); return; }
	if (action == 'reply' || action == 'reply_all' || action == 'forward') {
		$.ajax({
			url: '/manager/mail/email/compose',
			type: 'GET',
			data: { app: 'email', mode: action, in_reply_to: uuid, email: localStorage.getItem('mail_email') },
			success: function (response) { emailReaderOpen(response.html, el); }
		});
		return;
	}
	if (action == 'star') {
		var next = $(this).attr('starred') == 'yes' ? 'no' : 'yes';
		$.post('/manager/mail/email/flag', { uuid: uuid, flag: 'starred', value: next }, function () { emailOpenMessage(uuid, el); });
		return;
	}
	if (action == 'unread') {
		$.post('/manager/mail/email/flag', { uuid: uuid, flag: 'seen', value: 'no' }, function () { emailReaderClose(el); });
		return;
	}
	if (action == 'restore') {
		$.post('/manager/mail/email/restore', { uuid: uuid }, function () {
			emailReaderClose(el);
			emailToast('Restored to Inbox', null, null, el);
		});
		return;
	}
	if (action == 'sender_app') {
		$.post('/manager/mail/email/sender_app', { email: $(this).attr('email'), uuid: uuid }, function (r) {
			emailToast(r.result == 'ok' ? ('Made them an appointment' + (r.moved ? ' (' + r.moved + ' files filed)' : '')) : 'Could not make the appointment', null, null, el);
			emailOpenMessage(uuid, el);
		});
		return;
	}
	if (action == 'move') {
		emailMoveMenu(uuid, $(this), folder, this);
		return;
	}
});

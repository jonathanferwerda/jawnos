// The move-to-folder menu: the folders a letter can be filed into (Trash is the
// soft delete). In Trash it offers the way back and the real delete instead. It
// belongs to the window it was opened from, so two Email windows keep their own.
function emailMoveMenu(uuid, $btn, folder, el) {
	mailQuery(el, '#email_move_menu').remove();
	var folders = [];
	mailQuery(el, '#email_main_buttons .email_folder_button').each(function () {
		var f = $(this).attr('button');
		if (f === 'contacts' || f === 'starred' || f === 'outbox') { return; }
		folders.push([f, $(this).find('.email_folder_name').text()]);
	});
	var items = (folder == 'trash')
		? [ ['restore', 'Restore to Inbox'], ['delete_forever', 'Delete forever'] ]
		: folders.concat([ ['trash', 'Trash'] ]);
	var m = $('<div id="email_move_menu" class="email_move_menu"></div>');
	$.each(items, function (i, it) {
		m.append($('<button class="email_move_item"></button>').attr('uuid', uuid).attr('to', it[0]).text(it[1]));
	});
	var r = $btn[0].getBoundingClientRect();
	m.css({ position: 'fixed', left: Math.round(r.left) + 'px', top: Math.round(r.bottom + 4) + 'px' });
	mailRoot(el).append(m);
}

$(document).on('click', '#email_move_menu .email_move_item', function () {
	var el = this;
	var uuid = $(this).attr('uuid');
	var to = $(this).attr('to');
	mailQuery(el, '#email_move_menu').remove();
	if (to == 'delete_forever') {
		$.post('/manager/mail/email/delete', { uuid: uuid }, function () { emailReaderClose(el); });
		return;
	}
	if (to == 'restore') {
		$.post('/manager/mail/email/restore', { uuid: uuid }, function () { emailReaderClose(el); });
		return;
	}
	$.post('/manager/mail/email/move', { uuid: uuid, to: to }, function () { emailReaderClose(el); });
});

$(document).on('click', function (e) {
	if (!$(e.target).closest('#email_move_menu').length && !$(e.target).closest('.mail_action').length) {
		var win = mailWind(e.target);
		if (win.length) { mailQuery(win, '#email_move_menu').remove(); }
		else { $('#email_move_menu').remove(); }
	}
});

// The star in a list row: flip the flag and reload the list, without opening the
// thread (the shared row handler skips clicks on .email_star).
$(document).on('click', '.wind[app="email"] .email_star', function () {
	var el = this;
	var uuid = $(this).attr('uuid');
	var next = $(this).attr('starred') == 'yes' ? 'no' : 'yes';
	$.post('/manager/mail/email/flag', { uuid: uuid, flag: 'starred', value: next }, function () { emailListReset(null, el); });
});

// ---- deleting: Trash, with an Undo ------------------------------------------
function emailTrash(uuid, closeReader, el) {
	$.post('/manager/mail/email/move', { uuid: uuid, to: 'trash' }, function () {
		if (closeReader) { emailShowList(el); }
		emailListReset(null, el);
		emailRailRefresh(null, el);
		emailToast('Moved to Trash', 'Undo', function () {
			$.post('/manager/mail/email/restore', { uuid: uuid }, function () { emailListReset(null, el); emailRailRefresh(null, el); });
		}, el);
	});
}

$(document).on('click', '.wind[app="email"] .email_deleter', function (e) {
	e.stopPropagation();
	var el = this;
	var uuid = $(this).attr('uuid');
	if (!uuid) { return; }
	var inReader = mailQuery(this, '#mail_reader').length > 0;
	if (inReader && $(this).closest('.mail_reader_message').attr('folder') == 'trash') {
		if ($(this).attr('armed') == 'yes') {
			$(this).attr('armed', 'no');
			$.post('/manager/mail/email/delete', { uuid: uuid }, function () { emailReaderClose(el); });
		}
		else {
			$(this).attr('armed', 'yes');
			emailToast('Press Delete again to remove it for good', null, null, el);
		}
		return;
	}
	emailTrash(uuid, inReader, el);
});

// An attachment from a sender the house does not know is a button, not a link:
// the download only happens when it is pressed.
$(document).on('click', '.wind[app="email"] .mail_att_download', function () {
	var href = $(this).attr('data-href');
	if (!href) { return; }
	var a = document.createElement('a');
	a.href = href;
	a.download = $(this).attr('data-name') || '';
	document.body.appendChild(a);
	a.click();
	a.remove();
});

// ---- the toast --------------------------------------------------------------
function emailToast(text, actionLabel, onAction, el) {
	mailQuery(el, '#email_toast').remove();
	var t = $('<div id="email_toast" class="email_toast"></div>');
	t.append($('<span class="email_toast_text"></span>').text(text));
	if (actionLabel) {
		t.append($('<button class="email_toast_action"></button>').text(actionLabel).on('click', function () {
			mailQuery(el, '#email_toast').remove();
			onAction();
		}));
	}
	mailRoot(el).append(t);
	setTimeout(function () { mailQuery(el, '#email_toast').fadeOut(200, function () { $(this).remove(); }); }, 6000);
}

// keep the bulk bar's folder list current on first open, per Email window
$(function () {
	$('.wind[app="email"]').each(function () { emailBulkFolders(this); });
});

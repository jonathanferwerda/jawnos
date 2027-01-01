// In-program notices: a small card that rises over the desk instead of the
// browser's own Notification, which the desktop showed only when the browser
// felt like it. A notice can be updated in place by its key - the volume card
// does this while a wheel turns - and removes itself after a few seconds, or
// when it is pressed. A notice carrying an app opens that app on a press.
//
// The cards are a stack in the top-right corner, above every window and below
// the soft keyboard. Four at once is the most that may stand; a fifth closes
// the oldest, so a burst of news never covers the desk.
var jawnos_notice_seq = 0;
var jawnos_notice_by_key = {};
var jawnos_notice_order = [];

function jawnosNoticeBox() {
	var box = $('#jawnos_notices');
	if (!box.length) {
		box = $('<div id="jawnos_notices" role="status" aria-live="polite"></div>').appendTo('body');
	}
	return box;
}

function jawnosNoticeClose(key) {
	var card = jawnos_notice_by_key[key];
	if (!card || !card.length) { return; }
	if (card.data('timer')) { clearTimeout(card.data('timer')); }
	delete jawnos_notice_by_key[key];
	jawnos_notice_order = $.grep(jawnos_notice_order, function (k) { return k != key; });
	card.stop(true, true).fadeOut(120, function () { $(this).remove(); });
}

// A zero ttl means "stay until pressed": hovering a card pauses its clock, and
// leaving it starts the clock again from the notice's own ttl.
function jawnosNoticeSchedule(card, key, ttl) {
	if (card.data('timer')) { clearTimeout(card.data('timer')); }
	if (ttl > 0) {
		card.data('timer', setTimeout(function () { jawnosNoticeClose(key); }, ttl));
	}
}

function jawnosNotice(opts) {
	opts = opts || {};
	var box = jawnosNoticeBox();
	var key = opts.key ? String(opts.key) : ('notice_' + (++jawnos_notice_seq));
	var card = jawnos_notice_by_key[key];
	if (!card || !card.length) {
		card = $('<div class="jawnos_notice"></div>').attr('data-notice-key', key);
		var icon = $('<img class="jawnos_notice_icon" alt="">').hide();
		var text = $('<div class="jawnos_notice_text"></div>');
		text.append($('<div class="jawnos_notice_title"></div>'));
		text.append($('<div class="jawnos_notice_body"></div>'));
		var close = $('<button type="button" class="jawnos_notice_close"></button>')
			.attr('aria-label', typeof jawnosT === 'function' ? jawnosT('Close') : 'Close')
			.text('✕');
		card.append(icon).append(text).append(close);
		card.on('mouseenter', function () { jawnosNoticeSchedule(card, key, 0); });
		card.on('mouseleave', function () { jawnosNoticeSchedule(card, key, card.data('ttl') || 6000); });
		card.on('click', '.jawnos_notice_close', function (e) {
			e.stopPropagation();
			jawnosNoticeClose(key);
		});
		card.on('click', function () {
			var app = card.attr('data-notice-app') || '';
			var conv = card.attr('data-notice-conversation') || '';
			jawnosNoticeClose(key);
			if (app && typeof appWindowOpener === 'function') {
				appWindowOpener(app, Date.now(), { visible: 'yes' });
			}
			if (conv) { jawnosNotificationConversationOpen(app, conv); }
		});
		box.prepend(card);
		jawnos_notice_by_key[key] = card;
		jawnos_notice_order.unshift(key);
		while (jawnos_notice_order.length > 4) {
			jawnosNoticeClose(jawnos_notice_order[jawnos_notice_order.length - 1]);
		}
	}
	card.attr('data-notice-level', opts.level ? String(opts.level) : 'info');
	card.attr('data-notice-app', opts.app ? String(opts.app) : '');
	card.attr('data-notice-conversation', opts.conversation ? String(opts.conversation) : '');
	card.find('.jawnos_notice_title').text(opts.title || '');
	card.find('.jawnos_notice_body').text(opts.message || '').toggle(!!opts.message);
	var path = opts.icon ? String(opts.icon) : '';
	var img = card.find('.jawnos_notice_icon');
	if (path) { img.attr('src', path).show(); } else { img.hide().removeAttr('src'); }
	var ttl = (opts.ttl === undefined) ? 6000 : parseInt(opts.ttl, 10);
	if (isNaN(ttl)) { ttl = 6000; }
	card.data('ttl', ttl);
	jawnosNoticeSchedule(card, key, ttl);
	return card;
}

// A notice that is already on screen and only its reading moved is changed in
// place. An unknown key creates nothing: the card belongs to the event that
// first announced it, and an update must never turn into a brand-new one.
function jawnosNoticeUpdate(key, opts) {
	if (key === undefined || key === null) { return false; }
	var card = jawnos_notice_by_key[String(key)];
	if (!card || !card.length) { return false; }
	opts = opts || {};
	if (opts.title !== undefined) { card.find('.jawnos_notice_title').text(opts.title || ''); }
	if (opts.message !== undefined) { card.find('.jawnos_notice_body').text(opts.message || '').toggle(!!opts.message); }
	if (opts.icon !== undefined) {
		var path = opts.icon ? String(opts.icon) : '';
		var img = card.find('.jawnos_notice_icon');
		if (path) { img.attr('src', path).show(); } else { img.hide().removeAttr('src'); }
	}
	if (opts.app !== undefined) { card.attr('data-notice-app', opts.app ? String(opts.app) : ''); }
	if (opts.conversation !== undefined) { card.attr('data-notice-conversation', opts.conversation ? String(opts.conversation) : ''); }
	return true;
}

// ------------------------------------------------------------------ a press
//
// A notice is a door wherever it is drawn. The Notifications app's rows (and a
// notice the desk injected) open the appointment window of the app they name,
// so a notice is never a dead click. A notice that names no app has no window
// of its own, so it opens Notifications instead. Scan is the one app whose
// notice wants its own screen: the paper pool.
function jawnosNotificationOpener(app, timestamp, conversation) {
	app = app ? String(app) : '';
	timestamp = parseInt(timestamp, 10) || Date.now();
	conversation = conversation ? String(conversation) : '';
	if (app == 'scan' && typeof scanOpener === 'function') { scanOpener(); return; }
	// A notice about one conversation opens the app's own window, not the
	// appointment wrapper a plain notice deals (an ide appointment_wrapper
	// window has no IDE in it), then the conversation inside it.
	if (app && conversation && typeof appWindowOpener === 'function') {
		appWindowOpener(app, timestamp, { visible: 'yes' });
	}
	else if (app && typeof appointmentGrabber === 'function') {
		appointmentGrabber(app, timestamp, 'notification');
	}
	else if (typeof appWindowOpener === 'function') {
		appWindowOpener(app || 'notifications', timestamp, { visible: 'yes' });
	}
	if (conversation) { jawnosNotificationConversationOpen(app, conversation); }
}

// A notice that names a conversation (a personal message from an agent) opens
// that conversation once its app's chunk has loaded. The shell stays free of
// app symbols: it offers `jawnos:open_conversation` on the document and the
// IDE chunk answers 1 once it has taken the conversation (a `msg-` name opens
// the Message modal's chat, any other name a coding thread).
function jawnosNotificationConversationOpen(app, conversation) {
	conversation = String(conversation || '');
	if (!conversation) { return; }
	var tries = 0;
	var timer = setInterval(function () {
		tries += 1;
		var took = $(document).triggerHandler('jawnos:open_conversation', [conversation, app || '']);
		if (took) { clearInterval(timer); }
		else if (tries > 120) { clearInterval(timer); }
	}, 100);
}

$(document).on('click', '.notification', function (e) {
	if ($(e.target).closest('.notification_remove').length) { return; }
	jawnosNotificationOpener($(this).attr('app'), $(this).attr('timestamp'), $(this).attr('conversation'));
});

// The rows are divs with a button's role, so Enter and Space press them too.
$(document).on('keydown', '.notification, .taskbar_notifications_row', function (e) {
	if (e.keyCode != 13 && e.keyCode != 32) { return; }
	if ($(e.target).closest('.notification_remove').length) { return; }
	e.preventDefault();
	$(this).trigger('click');
});

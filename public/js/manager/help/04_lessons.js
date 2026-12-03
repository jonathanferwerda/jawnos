// ---- what I have learned ---------------------------------------------------
// The Guide's rule candidates: repeated question shapes that worked or failed,
// read from the turn ledger. Each row carries the words, the good/bad counts,
// the proposed rule in an editable box, and Accept / Dismiss. Accepting writes
// the rule with guide_rule_remember through POST /manager/help/lesson/accept;
// dismissing keeps the signature in the synced setting, so neither comes back
// on the next fetch. Nothing here reloads the window - the row just leaves.

function helpLessonText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function helpLessonsPanel() {
	return $('.wind[app="help"] .help_lessons_panel');
}

function helpLessonsBody() {
	return helpLessonsPanel().find('.help_lessons_body');
}

// The empty state is written in one place, so the first draw and the moment the
// last row leaves say the same thing.
function helpLessonsEmptyHtml() {
	return '<p class="help_lessons_empty" style="line-height:1.5;opacity:.7;">'
		+ $('<div>').text(helpLessonText('Nothing to accept yet — ask me a few things and use 👍/👎.')).html()
		+ '</p>';
}

function helpLessonsShow() {
	var win = $('.wind[app="help"]');
	if (!win.length) { return; }
	win.find('.help_shell').hide();
	win.find('.help_chat_log').hide();
	win.find('#help_topics_back').hide();
	win.find('.help_lessons_panel').show();
	helpLessonsLoad();
}

function helpLessonsHide() {
	var win = $('.wind[app="help"]');
	if (!win.length) { return; }
	win.find('.help_lessons_panel').hide();
	win.find('.help_shell').show();
	helpShowChat(false);
	helpRefreshContext();
}

function helpLessonsLoad() {
	var body = helpLessonsBody();
	if (!body.length) { return; }
	body.html('<p style="opacity:.7;line-height:1.5;">' + helpLessonText('Reading what I have learned…') + '</p>');
	$.get('/manager/help/lessons', function (r) {
		var rows = (r && r.candidates && r.candidates.length) ? r.candidates : [];
		if (!rows.length) {
			body.html(helpLessonsEmptyHtml());
			return;
		}
		body.empty();
		rows.forEach(function (c) { body.append(helpLessonRow(c)); });
	}).fail(function () {
		body.html('<p style="opacity:.7;line-height:1.5;">'
			+ helpLessonText('I could not read what I have learned.') + '</p>');
	});
}

function helpLessonsNote(text) {
	var body = helpLessonsBody();
	body.find('.help_lessons_note').remove();
	var note = $('<p class="help_lessons_note" style="line-height:1.5;margin:0 0 10px;font-weight:bold;"></p>')
		.text(helpLessonText(text));
	body.prepend(note);
	setTimeout(function () { note.fadeOut(300, function () { $(this).remove(); }); }, 4000);
	if (!body.find('.help_lesson_row').length && !body.find('.help_lessons_empty').length) {
		body.append(helpLessonsEmptyHtml());
	}
}

function helpLessonRow(c) {
	var match = (c && c.match) ? c.match : [];
	var sig = (c && c.signature) ? c.signature : '';
	var row = $('<div class="help_lesson_row"></div>')
		.attr('data-match', JSON.stringify(match))
		.attr('data-signature', sig)
		.attr('data-app', (c && c.app) || '')
		.attr('style', 'border:1px solid var(--line);border-radius:8px;padding:10px 12px;margin:0 0 10px;');

	var head = $('<div style="display:flex;gap:12px;align-items:baseline;flex-wrap:wrap;margin-bottom:8px;"></div>');
	head.append($('<span style="font-weight:bold;"></span>').text(match.join(' ')));
	head.append($('<span style="font-size:12px;opacity:.7;"></span>')
		.text('👍 ' + ((c && c.good) || 0) + ' · 👎 ' + ((c && c.bad) || 0)));
	row.append(head);

	var input = $('<input type="text" class="help_lesson_rule">')
		.attr('placeholder', helpLessonText('The rule to follow'))
		.attr('style', 'box-sizing:border-box;width:100%;padding:6px 8px;border-radius:6px;border:1px solid var(--line);background:var(--panel);color:var(--ink);font-size:14px;')
		.val((c && c.rule) || '');
	row.append(input);

	var actions = $('<div style="display:flex;gap:8px;justify-content:flex-end;margin-top:8px;"></div>');
	var accept = $('<button class="button hover help_lesson_accept"></button>')
		.attr('hint', helpLessonText('Accept this rule'))
		.attr('style', 'padding:5px 12px;border-radius:8px;border:2px solid var(--line);cursor:var(--jawnos-cursor-pointer, pointer);font-weight:bold;')
		.text(typeof jawnosT === 'function' ? jawnosT('Accept') : 'Accept');
	var dismiss = $('<button class="button hover help_lesson_dismiss"></button>')
		.attr('hint', helpLessonText('Dismiss this suggestion'))
		.attr('style', 'padding:5px 12px;border-radius:8px;border:2px solid var(--line);cursor:var(--jawnos-cursor-pointer, pointer);')
		.text(typeof jawnosT === 'function' ? jawnosT('Dismiss') : 'Dismiss');
	actions.append(accept).append(dismiss);
	row.append(actions);
	return row;
}

// Accept the edited rule. The candidate's own match goes back as JSON, so the
// rule carries the same trigger words the ledger grouped.
$(document).on('click', '.help_lesson_accept', function () {
	var button = $(this);
	var row = button.closest('.help_lesson_row');
	var match = [];
	try { match = JSON.parse(row.attr('data-match') || '[]'); } catch (e) { match = []; }
	var rule = $.trim(row.find('.help_lesson_rule').val() || '');
	if (!rule) {
		row.find('.help_lesson_rule').css('border-color', 'var(--bad, #c33)').focus();
		return;
	}
	button.prop('disabled', true);
	$.post('/manager/help/lesson/accept', {
		match: JSON.stringify(match),
		rule: rule,
		app: row.attr('data-app') || ''
	}, function (r) {
		if (!r || !r.ok) {
			button.prop('disabled', false);
			helpLessonsNote((r && r.error) || 'I could not note that.');
			return;
		}
		row.remove();
		helpLessonsNote("Noted — I'll follow that.");
	}).fail(function () {
		button.prop('disabled', false);
		helpLessonsNote('I could not note that.');
	});
});

// Dismiss the suggestion by its normalized signature. It stays dismissed on this
// house, so the next fetch does not offer it again.
$(document).on('click', '.help_lesson_dismiss', function () {
	var button = $(this);
	var row = button.closest('.help_lesson_row');
	var sig = row.attr('data-signature') || '';
	button.prop('disabled', true);
	$.post('/manager/help/lesson/dismiss', { signature: sig }, function (r) {
		if (!r || !r.ok) {
			button.prop('disabled', false);
			helpLessonsNote((r && r.error) || 'I could not dismiss that.');
			return;
		}
		row.remove();
		helpLessonsNote("Dismissed — I won't offer that again.");
	}).fail(function () {
		button.prop('disabled', false);
		helpLessonsNote('I could not dismiss that.');
	});
});

$(document).on('click', '#help_lessons_open', function () { helpLessonsShow(); });
$(document).on('click', '#help_lessons_back', function () { helpLessonsHide(); });

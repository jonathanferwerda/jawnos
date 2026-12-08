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

// ---- learned readings ------------------------------------------------------
// The page reads a person learned by dragging the associate, read from
// /manager/help/readings. Each row carries the name, the words, the jawncode
// source behind a disclosure, and a Forget button that calls the same disable
// route the QA panel uses. Nothing here reloads the window - a forgotten row
// just leaves.

function helpReadingsBody() {
	return helpLessonsPanel().find('.help_readings_body');
}

function helpReadingsEmptyHtml() {
	return '<p class="help_readings_empty" style="line-height:1.5;opacity:.7;">'
		+ $('<div>').text(helpLessonText('No readings yet — show me where something is read and I will remember it.')).html()
		+ '</p>';
}

function helpReadingsNote(text) {
	var body = helpReadingsBody();
	if (!body.length) { return; }
	body.find('.help_readings_note').remove();
	var note = $('<p class="help_readings_note" style="line-height:1.5;margin:0 0 10px;font-weight:bold;"></p>')
		.text(helpLessonText(text));
	body.prepend(note);
	setTimeout(function () { note.fadeOut(300, function () { $(this).remove(); }); }, 4000);
	if (!body.find('.help_reading_row').length && !body.find('.help_readings_empty').length) {
		body.append(helpReadingsEmptyHtml());
	}
}

function helpReadingsLoad() {
	var body = helpReadingsBody();
	if (!body.length) { return; }
	body.html('<p style="opacity:.7;line-height:1.5;">' + helpLessonText('Reading what I can read…') + '</p>');
	$.get('/manager/help/readings', function (r) {
		var rows = (r && r.readings && r.readings.length) ? r.readings : [];
		if (!rows.length) {
			body.html(helpReadingsEmptyHtml());
			return;
		}
		body.empty();
		rows.forEach(function (x) { body.append(helpReadingRow(x)); });
	}).fail(function () {
		body.html('<p style="opacity:.7;line-height:1.5;">'
			+ helpLessonText('I could not read my learned readings.') + '</p>');
	});
}

function helpReadingRow(x) {
	var name = String((x && x.name) || '').replace(/_/g, ' ');
	var words = String((x && x.words) || '');
	var source = String((x && x.source) || '');
	var uuid = (x && x.uuid) || '';
	var row = $('<div class="help_reading_row"></div>')
		.attr('data-uuid', uuid)
		.attr('data-name', name)
		.attr('style', 'border:1px solid var(--line);border-radius:8px;padding:10px 12px;margin:0 0 10px;');

	var head = $('<div style="display:flex;gap:12px;align-items:baseline;flex-wrap:wrap;margin-bottom:6px;"></div>');
	head.append($('<span style="font-weight:bold;"></span>').text(name));
	if (words) {
		head.append($('<span style="font-size:12px;opacity:.7;"></span>').text(words));
	}
	row.append(head);

	var details = $('<details class="help_reading_source_details"></details>');
	details.append($('<summary style="cursor:var(--jawnos-cursor-pointer, pointer);font-size:13px;"></summary>')
		.text(helpLessonText('Show its jawncode')));
	details.append($('<pre class="help_reading_source" style="white-space:pre-wrap;overflow-wrap:anywhere;font-size:12px;line-height:1.4;margin:6px 0 0;padding:8px;border-radius:6px;background:var(--panel);border:1px solid var(--line);"></pre>')
		.text(source));
	row.append(details);

	var actions = $('<div style="display:flex;justify-content:flex-end;margin-top:8px;"></div>');
	actions.append($('<button class="button hover help_reading_forget"></button>')
		.attr('hint', helpLessonText('Forget this reading'))
		.attr('data-uuid', uuid)
		.attr('style', 'padding:5px 12px;border-radius:8px;border:2px solid var(--line);cursor:var(--jawnos-cursor-pointer, pointer);')
		.text(typeof jawnosT === 'function' ? jawnosT('Forget') : 'Forget'));
	row.append(actions);
	return row;
}

// ---- learned abilities ----------------------------------------------------
// Every active merged definition and gesture, read from
// /manager/help/abilities. The readings above are the more specific view of a
// definition whose whole body is one page read; this list is the whole shelf.
// Each row carries its kind and name, the words and desc, the jawncode source
// (definitions) or page action (gestures) behind a disclosure, and a Disable
// button that calls the same disable route the QA panel uses. The full review
// surface is Configure -> Plat -> QA; nothing here reloads the window.

function helpAbilitiesBody() {
	return helpLessonsPanel().find('.help_abilities_body');
}

function helpAbilitiesEmptyHtml() {
	return '<p class="help_abilities_empty" style="line-height:1.5;opacity:.7;">'
		+ $('<div>').text(helpLessonText('No learned abilities yet — ask me to do something new and I will write it down.')).html()
		+ '</p>';
}

function helpAbilitiesNote(text) {
	var body = helpAbilitiesBody();
	if (!body.length) { return; }
	body.find('.help_abilities_note').remove();
	var note = $('<p class="help_abilities_note" style="line-height:1.5;margin:0 0 10px;font-weight:bold;"></p>')
		.text(helpLessonText(text));
	body.prepend(note);
	setTimeout(function () { note.fadeOut(300, function () { $(this).remove(); }); }, 4000);
	if (!body.find('.help_ability_row').length && !body.find('.help_abilities_empty').length) {
		body.append(helpAbilitiesEmptyHtml());
	}
}

function helpAbilitiesLoad() {
	var body = helpAbilitiesBody();
	if (!body.length) { return; }
	body.html('<p style="opacity:.7;line-height:1.5;">' + helpLessonText('Reading what I learned to do…') + '</p>');
	$.get('/manager/help/abilities', function (r) {
		var rows = (r && r.abilities && r.abilities.length) ? r.abilities : [];
		if (!rows.length) {
			body.html(helpAbilitiesEmptyHtml());
			return;
		}
		body.empty();
		rows.forEach(function (x) { body.append(helpAbilityRow(x)); });
	}).fail(function () {
		body.html('<p style="opacity:.7;line-height:1.5;">'
			+ helpLessonText('I could not read my learned abilities.') + '</p>');
	});
}

function helpAbilityKindWord(kind) {
	if (kind === 'definition') { return helpLessonText('Definition'); }
	if (kind === 'gesture') { return helpLessonText('Gesture'); }
	return helpLessonText('Ability');
}

function helpAbilityRow(x) {
	var kind = String((x && x.kind) || 'definition');
	var name = String((x && x.name) || '').replace(/_/g, ' ');
	var words = String((x && x.words) || '');
	var desc = String((x && x.desc) || '');
	var source = String((x && x.source) || '');
	var page = String((x && x.page) || '');
	var uuid = (x && x.uuid) || '';
	var row = $('<div class="help_ability_row"></div>')
		.attr('data-uuid', uuid)
		.attr('data-kind', kind)
		.attr('data-name', name)
		.attr('style', 'border:1px solid var(--line);border-radius:8px;padding:10px 12px;margin:0 0 10px;');

	var head = $('<div style="display:flex;gap:12px;align-items:baseline;flex-wrap:wrap;margin-bottom:6px;"></div>');
	head.append($('<span style="font-size:12px;opacity:.7;text-transform:uppercase;letter-spacing:.04em;"></span>')
		.text(helpAbilityKindWord(kind)));
	head.append($('<span style="font-weight:bold;"></span>').text(name));
	if (words) {
		head.append($('<span style="font-size:12px;opacity:.7;"></span>').text(words));
	}
	row.append(head);

	if (desc) {
		row.append($('<div style="font-size:13px;line-height:1.45;opacity:.85;margin:0 0 6px;"></div>').text(desc));
	}

	var details = $('<details class="help_ability_details"></details>');
	var isGesture = (kind === 'gesture');
	details.append($('<summary style="cursor:var(--jawnos-cursor-pointer, pointer);font-size:13px;"></summary>')
		.text(isGesture ? helpLessonText('Show its action') : helpLessonText('Show its jawncode')));
	details.append($('<pre class="' + (isGesture ? 'help_ability_page' : 'help_ability_source') + '" style="white-space:pre-wrap;overflow-wrap:anywhere;font-size:12px;line-height:1.4;margin:6px 0 0;padding:8px;border-radius:6px;background:var(--panel);border:1px solid var(--line);"></pre>')
		.text(isGesture ? page : source));
	row.append(details);

	var actions = $('<div style="display:flex;justify-content:flex-end;margin-top:8px;"></div>');
	actions.append($('<button class="button hover help_ability_disable"></button>')
		.attr('hint', helpLessonText('Disable this ability'))
		.attr('data-uuid', uuid)
		.attr('style', 'padding:5px 12px;border-radius:8px;border:2px solid var(--line);cursor:var(--jawnos-cursor-pointer, pointer);')
		.text(typeof jawnosT === 'function' ? jawnosT('Disable') : 'Disable'));
	row.append(actions);
	return row;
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
	helpReadingsLoad();
	helpAbilitiesLoad();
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

// Forget a reading: it leaves the active list, so the next question reads the
// page instead of the element. The row goes; a failure leaves it and says so.
$(document).on('click', '.help_reading_forget', function () {
	var button = $(this);
	var row = button.closest('.help_reading_row');
	var uuid = button.attr('data-uuid') || row.attr('data-uuid') || '';
	if (!uuid) { return; }
	button.prop('disabled', true);
	$.post('/manager/agent_tools/disable', { uuid: uuid }, function (r) {
		if (!r || !r.ok) {
			button.prop('disabled', false);
			helpReadingsNote((r && r.error) || 'I could not forget that reading.');
			return;
		}
		row.remove();
		helpReadingsNote('Forgotten — I will not read that again.');
	}).fail(function () {
		button.prop('disabled', false);
		helpReadingsNote('I could not forget that reading.');
	});
});

// Disable an ability: it leaves the active list, so the Guide stops using it.
// The row goes; a failure leaves it and says so. Definitions and gestures share
// the one disable route the QA panel already uses.
$(document).on('click', '.help_ability_disable', function () {
	var button = $(this);
	var row = button.closest('.help_ability_row');
	var uuid = button.attr('data-uuid') || row.attr('data-uuid') || '';
	if (!uuid) { return; }
	button.prop('disabled', true);
	$.post('/manager/agent_tools/disable', { uuid: uuid }, function (r) {
		if (!r || !r.ok) {
			button.prop('disabled', false);
			helpAbilitiesNote((r && r.error) || 'I could not disable that ability.');
			return;
		}
		row.remove();
		helpAbilitiesNote('Disabled — I will not use that again.');
	}).fail(function () {
		button.prop('disabled', false);
		helpAbilitiesNote('I could not disable that ability.');
	});
});

$(document).on('click', '#help_lessons_open', function () { helpLessonsShow(); });
$(document).on('click', '#help_lessons_back', function () { helpLessonsHide(); });

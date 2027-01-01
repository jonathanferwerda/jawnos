// The dialog layer. Every .dialog_box is a small themed window - the Alert, a
// Folders question and a job's progress all wear the same shape (see
// templates/folders/dialog_box.html.ep and the #alert_dialog shell in
// manager.html.ep). A dialog rides above the windows; its taskbar tile brings
// it back or minimises it, its title bar drags it, and its own X closes it.

var jawnos_dialog_top = 10000;

function jawnosDialogRefresh() {
	if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
}

// Send a dialog to the top of the dialog stack and make it the one a second
// press on its taskbar tile minimises.
function jawnosDialogRaise(box) {
	box = $(box);
	if (!box.length) { return; }
	jawnos_dialog_top += 1;
	box.css('z-index', jawnos_dialog_top).attr('data-top', 'yes').show();
	$('.dialog_box').not(box).removeAttr('data-top');
	jawnosDialogRefresh();
}

// A dialog's taskbar tile: bring a minimised one back, raise a covered one, or
// minimise the one already on top - the same answer a window's tile gives.
function jawnosDialogToggle(id) {
	var box = $('.dialog_box[data-dialog-id="' + id + '"]');
	if (!box.length) { return; }
	if (!box.is(':visible')) {
		box.removeAttr('hidden').show();
		jawnosDialogRaise(box);
		return;
	}
	if (box.attr('data-top') == 'yes') {
		box.hide().removeAttr('data-top');
		jawnosDialogRefresh();
		return;
	}
	// the topmost visible dialog is the one a press minimises; any other is
	// covered and rises instead, as a window does
	var topz = -1, topbox = null;
	$('.dialog_box:visible').each(function() {
		var z = parseInt($(this).css('z-index'), 10) || 0;
		if (z >= topz) { topz = z; topbox = this; }
	});
	if (topbox === box[0]) {
		box.hide().removeAttr('data-top');
		jawnosDialogRefresh();
	}
	else {
		jawnosDialogRaise(box);
	}
}

// The Alert's #alert div is the dialog's body, so every caller that writes into
// it keeps working; this shell supplies the frame, the title and the close.
function jawnosDialogT(s) {
	return (typeof jawnosT === 'function') ? jawnosT(s) : s;
}

function jawnosAlert(html, options) {
	options = options || {};
	var dialog = $('#alert_dialog');
	var content = $('#alert');
	jawnosConfirmClear();
	if (!dialog.length) {
		// a page without the shell (an older template): the old behaviour
		if (html !== undefined) { content.html(html); }
		content.show();
		return;
	}
	if (html !== undefined) {
		if (options.text) { content.text(html); }
		else { content.html(html); }
		$('#alert_message').text('');
	}
	// Back to the shell's own title if this Alert replaced a question.
	dialog.find('.jawnos_dialog_title').text(
		options.title || dialog.attr('data-dialog-title') || jawnosDialogT('Alert'));
	if (options.uuid) {
		content.attr('uuid', options.uuid);
		dialog.attr('uuid', options.uuid);
	}
	content.removeAttr('hidden');
	dialog.removeAttr('hidden').show();
	jawnosDialogRaise(dialog);
}

// An Alert whose message is text, not markup: the native alert() it replaces
// showed the string as written, and an error may name a file with a '<' in it.
function jawnosAlertText(message, options) {
	options = options || {};
	options.text = true;
	if (!$('#alert_dialog').length) {
		// a page without the shell (an older template): the browser's own box
		if (typeof window.alert === 'function') { window.alert(message); }
		return;
	}
	jawnosAlert(message, options);
}

// A Word, Excel, PowerPoint or PDF file is not text. The IDE and Folders must
// never put it in the editor, so both hand it to this one read-only notice:
// Download asks the house download route for the bytes, and Open with asks the
// platform to open the path the way a file manager would.
function jawnosOfficeSurfaceLabel(surface, type) {
	if (surface == 'writer') { return jawnosDialogT('Writer'); }
	if (surface == 'sheet') { return jawnosDialogT('Spreadsheet'); }
	if (surface == 'slides') { return jawnosDialogT('Presentation'); }
	if (surface == 'pdf' || type == 'pdf') { return jawnosDialogT('PDF'); }
	return jawnosDialogT('Office document');
}

function jawnosOfficeReadOnly(file, type, surface) {
	if (!file) { return; }
	var sealed = /\.enc$/i.test(String(file));
	var message = sealed
		? 'Office editing is not built yet, so this file will not be changed here. It is sealed; unseal it in Folders first.'
		: 'Office editing is not built yet, so this file will not be changed here. Download it, or open it with another app.';
	var actions = sealed
		? ''
		: '<button class="hover office_notice_download">' + jawnosDialogT('Download') + '</button> '
			+ '<button class="hover office_notice_open_with">' + jawnosDialogT('Open with') + '</button>';
	jawnosAlert(
		'<h1 class="office_notice_name"></h1>'
		+ '<h4>' + jawnosDialogT('Read only') + '</h4>'
		+ '<p>' + jawnosDialogT(message) + '</p>'
		+ actions,
		{ title: jawnosOfficeSurfaceLabel(surface, type) }
	);
	var content = $('#alert');
	content.find('.office_notice_name').text(String(file).split('/').pop());
	if (!sealed) {
		content.find('.office_notice_download').attr('data-file', file);
		content.find('.office_notice_open_with').attr('data-file', file).attr('data-type', type || 'office');
	}
}

$(document).on('click', '.office_notice_download', function() {
	var file = $(this).attr('data-file') || '';
	if (!file) { return; }
	window.location = '/manager/download_file?app=office&file=' + encodeURIComponent(file);
});

$(document).on('click', '.office_notice_open_with', function() {
	var file = $(this).attr('data-file') || '';
	if (!file) { return; }
	var type = $(this).attr('data-type') || 'office';
	$.ajax({
		url: '/manager/folders/open_with',
		type: 'POST',
		data: {
			timestamp: Date.now(),
			folders: JSON.stringify({ selected: [{ path: file, type: type }], path: file, type: type })
		},
		success: function() { jawnosAlertClose(); }
	});
});

// A risky upload is still filed, but the person gets the last word: a short
// note on why the file looks risky, with Delete and Save. Delete removes the
// filed copy through the same delete route the appointment details use; Save
// keeps it. The reasons and the file name are text, never markup.
function jawnosUploadRiskReview(risks, context) {
	if (!risks || !risks.length) { return; }
	context = context || {};
	var dialog = $('#alert_dialog');
	if (!dialog.length) {
		// a page without the shell: a browser question is the best we can do
		var lines = [];
		$.each(risks, function(i, r) { lines.push(String(r.name || '') + ': ' + (r.reasons || []).join('; ')); });
		var ask = lines.join('\n') + '\n\n' + 'Delete the file? Cancel keeps it.';
		if (typeof window.confirm === 'function' && window.confirm(ask) && typeof context.on_delete === 'function') { context.on_delete(); }
		return;
	}
	var box = $('<div class="upload_risk_box"></div>');
	box.append($('<h4></h4>').text(jawnosDialogT('This file may be risky')));
	var list = $('<ul class="upload_risk_list"></ul>');
	$.each(risks, function(i, r) {
		var li = $('<li></li>');
		li.append($('<span class="upload_risk_name"></span>').text(String(r.name || '')));
		var why = (r.reasons && r.reasons.length) ? r.reasons.join('; ') : jawnosDialogT('looks risky');
		li.append(document.createTextNode(' - ' + why));
		list.append(li);
	});
	box.append(list);
	box.append($('<button type="button" class="hover upload_risk_delete"></button>').text(jawnosDialogT('Delete')));
	box.append(document.createTextNode(' '));
	box.append($('<button type="button" class="hover upload_risk_save"></button>').text(jawnosDialogT('Save')));
	jawnosAlert(box.html(), { title: jawnosDialogT('Risky file') });
	// the names were escaped when built; the data rides on the content node
	$('#alert').data('upload_risks', risks).data('upload_risk_context', context);
}

$(document).on('click', '.upload_risk_save', function() {
	jawnosAlertClose();
});

$(document).on('click', '.upload_risk_delete', function() {
	var content = $('#alert');
	var risks = content.data('upload_risks') || [];
	var context = content.data('upload_risk_context') || {};
	if (typeof context.on_delete === 'function') {
		context.on_delete(risks);
	}
	else {
		$.each(risks, function(i, r) {
			if (!r.uuid) { return; }
			$.ajax({
				url: '/manager/delete_file',
				type: 'POST',
				data: { app: context.app || '', app_uuid: context.uuid || '', file_uuid: r.uuid }
			});
		});
	}
	jawnosAlertClose();
});

// Every upload that comes back with a risk opens the review, so each caller -
// camera, editor, office, mail, the attribute panels - gets the same dialog
// without repeating it.
$(document).ajaxSuccess(function(event, xhr, settings) {
	var url = settings.url || '';
	var r = xhr.responseJSON || {};
	if (url.indexOf('/manager/configure/attribute_upload') !== -1 && $.isArray(r)) {
		var flagged = $.grep(r, function(f) { return f && f.risk && f.risk !== 'clean'; });
		if (!flagged.length) { return; }
		var first = flagged[0];
		var context = { app: first.app, uuid: first.app_uuid };
		jawnosUploadRiskReview($.map(flagged, function(f) {
			return { uuid: f.uuid, name: f.name || f.f, level: f.risk, reasons: f.risk_reasons || [], scan: f.scan };
		}), context);
		return;
	}
	if (url.indexOf('/manager/upload_file') === -1) { return; }
	if (!r.risks || !r.risks.length) { return; }
	jawnosUploadRiskReview(r.risks, { app: r.app, uuid: r.uuid });
});

// A question with an OK and a Cancel, in the Alert's own shell. The engine's
// confirm() is a Qt, Android or OS box: it looks different on every machine and
// is unreadable where the house forces a black ground. This one is the house
// dialog, so the live image, the phone and the browser all ask the same way.
// The answer is a callback: on_yes runs only on OK, never on Cancel, the X or
// Escape. The message is text, not markup - it may name a record or a network.
var jawnos_confirm_yes = null;
var jawnos_confirm_no = null;
// A usual choice keeps its own answer, never the confirm's: OK must not be able
// to fire a question it did not ask, and Cancel must not answer a second one.
var jawnos_usual_choice_ok = null;
var jawnos_usual_choice_open = false;

function jawnosConfirm(message, on_yes, options) {
	options = options || {};
	var dialog = $('#alert_dialog');
	if (!dialog.length) {
		// a page without the shell (an older template): the browser's question
		if (typeof window.confirm === 'function' && !window.confirm(message)) { return; }
		if (typeof on_yes === 'function') { on_yes(); }
		return;
	}
	jawnos_confirm_yes = (typeof on_yes === 'function') ? on_yes : null;
	jawnos_confirm_no = (typeof options.on_cancel === 'function') ? options.on_cancel : null;
	var content = $('#alert');
	content.text(message === undefined ? '' : message).addClass('jawnos_dialog_text');
	if (options.checkbox) {
		var box = (typeof options.checkbox === 'object') ? options.checkbox : { label: String(options.checkbox) };
		content.css('text-align', 'left');
		var label = $('<label class="usual_remember_label jawnos_confirm_checkbox"></label>');
		var cb = $('<input type="checkbox" id="alert_confirm_checkbox">');
		if (box.checked) { cb.prop('checked', true); }
		label.append(cb).append(document.createTextNode(' ' + jawnosDialogT(box.label || '')));
		content.append(label);
	}
	$('#alert_message').text('');
	$('#alert_input').attr('type', 'text').attr('autocomplete', 'off').hide().val('');
	$('#alert_buttons').html(
		'<button type="button" class="cancel" id="alert_confirm_cancel">' + jawnosDialogT('Cancel') + '</button>' +
		'<button type="button" class="ok" id="alert_confirm_ok">' + jawnosDialogT('OK') + '</button>'
	).removeAttr('hidden').show();
	dialog.find('.jawnos_dialog_title').text(options.title || jawnosDialogT('Confirm'));
	content.removeAttr('hidden');
	dialog.removeAttr('hidden').show();
	jawnosDialogRaise(dialog);
}

// A question that takes one line of text. The input carries the default and
// gets the focus; OK hands the typed value to on_yes. The same shell, so a
// rename or a typed confirmation reads like every other question.
function jawnosPrompt(message, default_value, on_yes, options) {
	options = options || {};
	if (!$('#alert_dialog').length) {
		// a page without the shell (an older template): the browser's own box
		var answer = (typeof window.prompt === 'function')
			? window.prompt(message, default_value == null ? '' : default_value)
			: null;
		if (answer !== null && typeof on_yes === 'function') { on_yes(answer); }
		return;
	}
	jawnosConfirm(message, on_yes, options);
	$('#alert_input')
		.attr('type', options.password ? 'password' : 'text')
		.attr('autocomplete', options.password ? 'new-password' : 'off')
		.val(default_value === undefined || default_value === null ? '' : default_value)
		.show().trigger('focus').select();
}

// A one-line question whose answer is masked: a Wi-Fi passphrase or another
// secret. It is the same shell and the same OK/Cancel as jawnosPrompt, so the
// value is read once and the input is emptied when the dialog closes.
function jawnosPasswordPrompt(message, on_yes, options) {
	options = options || {};
	options.password = true;
	jawnosPrompt(message, '', on_yes, options);
}

// The armed delete (Ferwerda Charm). A delete button does not open a dialog:
// the first press arms it - it turns red and says so in its own label - and a
// second press inside the window is the confirm. Escape, a blur, the timeout
// (2.4 s) or another armed button disarms it, and nothing is deleted until that
// second press. The dialog stays for questions that need an answer; a delete
// is two beats of the same button instead of a box that looks different on
// every machine.
//
//   $(document).on('click', '.thing_delete', function() {
//       jawnosArmDelete(this, do_delete);
//   });
//
// Returns true when this press was the confirm, false when it armed (or when a
// disabled button was pressed). options: label (armed text, translated through
// jawnosDialogT; default 'Press again to delete'), timeout (ms, default 2400),
// on_arm and on_disarm callbacks. The armed state is not colour-only: the
// label changes, aria-pressed is set, and the original aria-label/text is kept
// and put back on disarm.
function jawnosArmDelete(button, on_confirm, options) {
	options = options || {};
	var b = (button && button.jquery) ? button : $(button);
	if (!b.length) {
		if (typeof on_confirm === 'function') { on_confirm(); }
		return true;
	}
	if (b.prop('disabled') || b.is(':disabled')) { return false; }
	if (b.attr('armed') === 'yes' || b.hasClass('jawnos_armed')) {
		jawnosDisarmDelete(b, options);
		if (typeof on_confirm === 'function') { on_confirm(); }
		return true;
	}
	// only one delete is armed at a time: arming another button puts the first back
	$('.jawnos_armed').not(b).each(function() { jawnosDisarmDelete($(this)); });
	var label = jawnosDialogT(options.label || 'Press again to delete');
	var prev = { text: b.text(), aria: b.attr('aria-label'), labeled: 1 };
	prev.timer = setTimeout(function() { jawnosDisarmDelete(b, options); }, options.timeout || 2400);
	b.data('jawnos_arm', prev);
	b.attr('armed', 'yes').attr('aria-pressed', 'true').addClass('jawnos_armed').text(label);
	if (prev.aria !== undefined) { b.attr('aria-label', label); }
	// a div or an anchor without href does not fire a click on Enter/Space the
	// way a button does, so this press pair works for any element
	b.on('keydown.jawnosArm', function(e) {
		if (e.key === 'Escape') { e.preventDefault(); jawnosDisarmDelete(b, options); return; }
		if (e.key === 'Enter' || e.key === ' ' || e.key === 'Spacebar') {
			e.preventDefault();
			b.trigger('click');
		}
	});
	b.on('blur.jawnosArm', function() { jawnosDisarmDelete(b, options); });
	if (typeof options.on_arm === 'function') { options.on_arm(b); }
	return false;
}

// Put an armed delete button back the way it was: unarmed, its own text and
// aria-label, and the timer cleared so a late timer cannot disarm a new arming.
function jawnosDisarmDelete(button, options) {
	var b = (button && button.jquery) ? button : $(button);
	if (!b.length) { return; }
	var prev = b.data('jawnos_arm');
	if (prev && prev.timer) { clearTimeout(prev.timer); }
	b.off('.jawnosArm');
	b.removeAttr('armed').removeAttr('aria-pressed').removeClass('jawnos_armed');
	if (prev) {
		if (prev.text !== undefined) { b.text(prev.text); }
		if (prev.aria !== undefined) { b.attr('aria-label', prev.aria); }
	}
	b.removeData('jawnos_arm');
	if (options && typeof options.on_disarm === 'function') { options.on_disarm(b); }
}

// A usual press can match more than one kind. The server answers with the
// candidates instead of writing; this asks which one, in the Alert's shell, so
// the phone and the desktop ask the same way. The signature is what the
// retried press carries; the candidates' labels are already human words.
// on_ok(signature, remember) runs only on OK; Cancel, the X and Escape call
// on_cancel, and nothing was written either way.
function jawnosUsualChoice(candidates, chosen, on_ok, on_cancel) {
	candidates = candidates || [];
	on_cancel = (typeof on_cancel === 'function') ? on_cancel : null;
	if (!candidates.length) {
		if (on_cancel) { on_cancel(); }
		return;
	}
	var dialog = $('#alert_dialog');
	if (!dialog.length) {
		// a page without the shell (an older template): nothing was written, so a
		// cancel is the honest answer; a browser prompt is not the house dialog
		if (on_cancel) { on_cancel(); }
		return;
	}
	jawnosConfirmClear();
	jawnos_confirm_yes = null;
	jawnos_confirm_no = on_cancel;
	jawnos_usual_choice_ok = (typeof on_ok === 'function') ? on_ok : null;
	jawnos_usual_choice_open = true;
	var content = $('#alert');
	content.removeClass('jawnos_dialog_text').empty();
	content.append($('<p class="usual_choice_lead"></p>').text(jawnosDialogT('Which usual is this?')));
	var list = $('<div class="usual_choice_list" role="radiogroup"></div>');
	$.each(candidates, function(i, candidate) {
		candidate = candidate || {};
		var row = $('<label class="usual_choice"></label>');
		var radio = $('<input type="radio" name="usual_kind">').val(String(candidate.signature || ''));
		if ((chosen && candidate.signature === chosen) || (!chosen && i === 0)) {
			radio.prop('checked', true);
		}
		var words = $('<span class="usual_choice_words"></span>');
		words.append($('<span class="usual_choice_label"></span>').text(candidate.label || candidate.signature || ''));
		if (candidate.summary) {
			words.append($('<span class="usual_choice_summary"></span>').text(candidate.summary));
		}
		row.append(radio).append(words);
		list.append(row);
	});
	content.append(list);
	var remember = $('<label class="usual_remember_label"></label>');
	remember.append($('<input type="checkbox" id="usual_remember">'))
		.append(document.createTextNode(' ' + jawnosDialogT('This is the usual')));
	content.append(remember);
	$('#alert_message').text('');
	$('#alert_input').attr('type', 'text').attr('autocomplete', 'off').hide().val('');
	$('#alert_buttons').html(
		'<button type="button" class="cancel" id="alert_usual_cancel">' + jawnosDialogT('Cancel') + '</button>' +
		'<button type="button" class="ok" id="alert_usual_ok">' + jawnosDialogT('OK') + '</button>'
	).removeAttr('hidden').show();
	dialog.find('.jawnos_dialog_title').text(jawnosDialogT('Which usual?'));
	content.removeAttr('hidden');
	dialog.removeAttr('hidden').show();
	jawnosDialogRaise(dialog);
}

$(document).on('click', '#alert_usual_ok', function() {
	var yes = jawnos_usual_choice_ok;
	var signature = $('#alert').find('input[name="usual_kind"]:checked').val() || '';
	var remember = $('#usual_remember').is(':checked');
	if (!signature) { return; }
	jawnosAlertClose();
	if (typeof yes === 'function') { yes(signature, remember); }
});

$(document).on('click', '#alert_usual_cancel', function() {
	jawnosAlertClose(true);
});

// Escape dismisses the choice as Cancel does; the listener is quiet unless a
// usual choice is the dialog on screen.
$(document).on('keydown', function(e) {
	if (!jawnos_usual_choice_open) { return; }
	if (e.key === 'Escape' || e.keyCode === 27) {
		e.preventDefault();
		jawnosAlertClose(true);
	}
});

// Drop a pending question. `run_cancel` is true only when the person dismissed
// it (Cancel, the X, Escape); an Alert replacing it does not answer it.
function jawnosConfirmClear(run_cancel) {
	var no = jawnos_confirm_no;
	jawnos_confirm_yes = null;
	jawnos_confirm_no = null;
	jawnos_usual_choice_ok = null;
	jawnos_usual_choice_open = false;
	$('#alert_buttons').hide().empty();
	$('#alert_input').attr('type', 'text').attr('autocomplete', 'off').hide().val('');
	$('#alert').removeClass('jawnos_dialog_text').css('text-align', '');
	if (run_cancel && typeof no === 'function') { no(); }
}

function jawnosAlertClose(run_cancel) {
	jawnosConfirmClear(run_cancel === true);
	var dialog = $('#alert_dialog');
	var content = $('#alert');
	$('#alert_message').text('');
	content.html('').attr('hidden', 'hidden').removeData('upload_risks').removeData('upload_risk_context');
	if (dialog.length) {
		dialog.hide().attr('hidden', 'hidden');
	}
	else {
		content.hide();
	}
	jawnosDialogRefresh();
}

$(document).on('click', '#alert_close', function() {
	jawnosAlertClose(true);
});

$(document).on('click', '#alert_confirm_ok', function() {
	var yes = jawnos_confirm_yes;
	// A prompt's answer must be read before the close empties the input.
	var value = $('#alert_input').is(':visible') ? $('#alert_input').val() : null;
	var checked = $('#alert_confirm_checkbox').length ? $('#alert_confirm_checkbox').is(':checked') : false;
	jawnosAlertClose();
	if (typeof yes === 'function') { yes(value, checked); }
});

$(document).on('click', '#alert_confirm_cancel', function() {
	jawnosAlertClose(true);
});

// Drag a dialog by its title bar. A fixed, centred box is converted to left/top
// on the first move, so the drag does not fight its centring transform.
var jawnos_dialog_drag = null;
$(document).on('mousedown touchstart', '.dialog_box .jawnos_dialog_header, .dialog_box .folders_dialog_header', function(e) {
	if ($(e.target).closest('button, input, select, textarea, a').length) { return; }
	var box = $(this).closest('.dialog_box');
	var oe = e.originalEvent;
	var pt = (oe.touches && oe.touches.length) ? oe.touches[0] : oe;
	var off = box.offset();
	box.css({ left: off.left + 'px', top: off.top + 'px', transform: 'none' });
	jawnos_dialog_drag = { box: box, x: pt.clientX, y: pt.clientY, left: off.left, top: off.top };
	jawnosDialogRaise(box);
	e.preventDefault();
});
$(document).on('mousemove touchmove', function(e) {
	if (!jawnos_dialog_drag) { return; }
	var oe = e.originalEvent;
	var pt = (oe.touches && oe.touches.length) ? oe.touches[0] : oe;
	var dx = pt.clientX - jawnos_dialog_drag.x;
	var dy = pt.clientY - jawnos_dialog_drag.y;
	jawnos_dialog_drag.box.css({
		left: Math.max(0, jawnos_dialog_drag.left + dx) + 'px',
		top: Math.max(0, jawnos_dialog_drag.top + dy) + 'px'
	});
	e.preventDefault();
});
$(document).on('mouseup touchend touchcancel', function() { jawnos_dialog_drag = null; });

// A press anywhere in a dialog raises it, as a press on a window would. The
// raised one keeps data-top, so repeated presses inside it do no work.
$(document).on('mousedown touchstart', '.dialog_box', function() {
	if (!$(this).attr('data-top')) { jawnosDialogRaise(this); }
});

// Folders appends and removes its dialog boxes itself; keep the bar's tiles in
// step without asking every caller to remember.
$(function() {
	var holder = document.getElementById('dialog_boxes');
	if (holder && window.MutationObserver) {
		new MutationObserver(function() { jawnosDialogRefresh(); }).observe(holder, { childList: true });
	}
});

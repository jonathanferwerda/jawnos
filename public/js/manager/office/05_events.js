// The ribbon and the file list. A surface tab narrows the file list and —
// when no loose file is being previewed — lands on that surface itself: the
// editor you were in, or a blank page of that kind. New always makes a fresh
// blank on the surface on screen; the Saved picker reopens any house document;
// Save writes whichever editor is open.
$(document).on('click', '.office_tab', function() {
	var win = officeWindowBind(this);
	var kind = $(this).attr('data-surface') || '';
	officeSurfaceFilter = kind;
	officeTabsPaint();
	officeFileFilter();
	if (officeSurfaceKind(kind)) { officeRemember(kind); }
	if (officeSelected && officeSelected.file) { return; }
	if (officeActiveKind() === kind) { return; }
	officeOpenStartFor(kind, win);
});

// The loose-files list lives in the ribbon now: hidden until Files is
// pressed, then shown as a panel over the preview; choosing a file closes it.
$(document).on('click', '#office_files_toggle', function() {
	officeWindowBind(this);
	var root = officeRoot();
	var open = root.toggleClass('files_open').hasClass('files_open');
	$(this).attr('aria-expanded', open ? 'true' : 'false');
});

// How many revisions each document keeps. The store bounds it to 5-500; a bad
// value is refused and the field is put back where it was.
$(document).on('change', '#office_retention', function() {
	var win = officeWindowBind(this);
	var input = $(this);
	var value = String(input.val() || '').trim();
	$.ajax({
		url: '/manager/office_app/retention',
		type: 'POST',
		dataType: 'json',
		data: { value: value },
		success: function(response) {
			var ok = response && response.status === 'ok';
			if (ok && response.value) { input.val(response.value); }
			officeStatus(ok ? jawnosT('Revisions kept updated.')
				: ((response && response.error) || jawnosT('The retention setting could not be saved.')), !ok, win);
		},
		error: function(xhr) {
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The retention setting could not be saved.');
			officeStatus(message, true, win);
		}
	});
});

// Search across house documents by title and model text. Results open the
// document in the current window; a private document is omitted while the
// private grant is closed.
var officeSearchTimer = null;

function officeSearchPaint(response, win) {
	var box = officePick('#office_search_results');
	if (!box.length) { return; }
	box.empty();
	var docs = response && Array.isArray(response.documents) ? response.documents : [];
	if (!docs.length) {
		box.append($('<div>', { 'class': 'office_search_empty', text: jawnosT('No documents match.') }));
		box.removeAttr('hidden');
		officeWindowBind(win);
		return;
	}
	docs.forEach(function(doc) {
		if (!doc || !doc.uuid) { return; }
		var row = $('<button>', {
			type: 'button',
			'class': 'office_search_row hover',
			'data-uuid': doc.uuid,
			'data-kind': doc.kind || ''
		});
		row.append($('<strong>', { text: doc.title || jawnosT('Untitled document') }));
		var meta = String(doc.kind || '');
		if (doc.snippet) { meta += (meta ? ' · ' : '') + String(doc.snippet); }
		if (meta) { row.append($('<span>', { text: meta })); }
		box.append(row);
	});
	box.removeAttr('hidden');
	officeWindowBind(win);
}

function officeSearchRun(win) {
	var input = officePick('#office_search');
	var term = String(input.val() || '').trim();
	var box = officePick('#office_search_results');
	if (!term) {
		box.empty().attr('hidden', 'hidden');
		return;
	}
	$.ajax({
		url: '/manager/office_app/search',
		type: 'GET',
		dataType: 'json',
		data: { q: term },
		success: function(response) {
			if (String(officePick('#office_search').val() || '').trim() === term) {
				officeSearchPaint(response, win);
			}
		},
		error: function(xhr) {
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The search could not run.');
			officeStatus(message, true, win);
		}
	});
}

$(document).on('input', '#office_search', function() {
	var win = officeWindowBind(this);
	if (officeSearchTimer) { clearTimeout(officeSearchTimer); }
	officeSearchTimer = setTimeout(function() { officeSearchRun(win); }, 220);
});

$(document).on('keydown', '#office_search', function(e) {
	if (e.key === 'Escape') {
		officePick('#office_search_results').empty().attr('hidden', 'hidden');
		$(this).val('');
	}
});

$(document).on('click', '.office_search_row', function() {
	var win = officeWindowBind(this);
	var uuid = String($(this).attr('data-uuid') || '');
	var kind = String($(this).attr('data-kind') || '');
	officePick('#office_search_results').empty().attr('hidden', 'hidden');
	officePick('#office_search').val('');
	if (uuid) { officeOpenHouseDocument(uuid, kind, win); }
});

// Phase 3/5: Replace attachment is a confirmed second press; the export
// route first writes the new file as a revision of this document, then this
// route re-reads the appointment and swaps only the named descriptor.
// officeReplaceArmed is per window (office.js accessor): arming Replace in one
// Office window does not arm Private in another.

$(document).on('click', '#office_replace', function() {
	var win = officeWindowBind(this);
	var uuid = officeRoot().attr('data-last-document') || '';
	if (!uuid) {
		officeStatus(jawnosT('Open a document linked to an appointment first.'), true, win);
		return;
	}
	var now = Date.now();
	if (now - officeReplaceArmed > 5000) {
		officeReplaceArmed = now;
		officeStatus(jawnosT('Press Replace again to confirm replacing the appointment attachment.'), true, win);
		return;
	}
	officeReplaceArmed = 0;
	$.ajax({
		url: '/manager/office_app/replace_attachment',
		type: 'POST',
		dataType: 'json',
		data: { uuid: uuid, expected_version: '' },
		success: function(response) {
			officeStatus((response && response.error) || jawnosT('Export a fresh copy before replacing the attachment.'), !(response && response.status === 'ok'), win);
		},
		error: function(xhr) {
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The attachment could not be replaced.');
			officeStatus(message, true, win);
		}
	});
});

$(document).on('click', '#office_privacy', function() {
	var win = officeWindowBind(this);
	var uuid = officeRoot().attr('data-last-document') || '';
	if (!uuid) {
		officeStatus(jawnosT('Open a document first.'), true, win);
		return;
	}
	var now = Date.now();
	if (now - officeReplaceArmed > 5000) {
		officeReplaceArmed = now;
		officeStatus(jawnosT('Press Private again to confirm changing this document’s visibility.'), true, win);
		return;
	}
	officeReplaceArmed = 0;
	$.ajax({
		url: '/manager/office_app/privacy',
		type: 'POST',
		dataType: 'json',
		data: { uuid: uuid, visibility: 'private' },
		success: function(response) {
			officeStatus((response && response.status === 'ok') ? jawnosT('This document is now private. Its exports are sealed.')
				: ((response && response.error) || jawnosT('The privacy setting could not be saved.')), !(response && response.status === 'ok'), win);
		},
		error: function(xhr) {
			officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The privacy setting could not be saved.'), true, win);
		}
	});
});

$(document).on('click', '#office_print', function() {
	officeWindowBind(this);
	if (typeof officePrintActive == 'function') { officePrintActive(); }
});

$(document).on('click', '#office_new', function() {
	officeWindowBind(this);
	officeNewBlank(officeSurfaceFilter || officeActiveKind());
});

$(document).on('change', '#office_saved_open', function() {
	var win = officeWindowBind(this);
	var uuid = $(this).val();
	if (!uuid) { return; }
	var kind = $(this).find('option:selected').attr('data-kind') || '';
	// The picker is an opener, not a state: reset it so choosing the same
	// document again still fires.
	$(this).val('');
	officeFlushActiveEdits();
	officeOpenHouseDocument(uuid, kind, win);
});

$(document).on('click', '#office_save', function() {
	officeWindowBind(this);
	if (typeof officeSlidesEdit !== 'undefined' && officeSlidesEdit && typeof officeSlidesSave == 'function') {
		officeSlidesSave(true);
	}
	else if (typeof officeWriterEdit !== 'undefined' && officeWriterEdit && typeof officeWriterSave == 'function') {
		if (typeof officeWriterCommitActive == 'function') { officeWriterCommitActive(); }
		officeWriterSave(true);
	}
	else if (typeof officeSheetEdit !== 'undefined' && officeSheetEdit && typeof officeGridSave == 'function') {
		if (typeof officeGridCommitActive == 'function') { officeGridCommitActive(); }
		officeGridSave(true);
	}
	else {
		officeStatus(jawnosT('Nothing to save yet. Press New to start a blank document, or choose a file on the side.'), true);
	}
});

$(document).on('click', '.office_file_row', function() {
	var win = officeWindowBind(this);
	var row = $(this);
	officeRoot().removeClass('files_open');
	officePick('#office_files_toggle').attr('aria-expanded', 'false');
	officePreviewLoad(
		row.attr('data-file'),
		row.attr('data-type') || 'office',
		row.attr('data-surface') || '',
		row.attr('data-name') || '',
		row.attr('data-size') || '',
		win
	);
});

$(document).on('click', '#office_download', function() {
	officeWindowBind(this);
	var file = officeRoot().attr('data-file') || '';
	if (!file) { return; }
	window.location = '/manager/download_file?app=office&file=' + encodeURIComponent(file);
});

$(document).on('click', '#office_open_with', function() {
	officeWindowBind(this);
	var file = officeRoot().attr('data-file') || '';
	if (!file) { return; }
	var type = officeRoot().attr('data-type') || 'office';
	$.ajax({
		url: '/manager/folders/open_with',
		type: 'POST',
		data: {
			timestamp: Date.now(),
			folders: JSON.stringify({ selected: [{ path: file, type: type }], path: file, type: type })
		}
	});
});

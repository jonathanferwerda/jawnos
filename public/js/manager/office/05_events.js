// The ribbon and the file list. A surface tab narrows the file list and —
// when no loose file is being previewed — lands on that surface itself: the
// editor you were in, or a blank page of that kind. New always makes a fresh
// blank on the surface on screen; the Saved picker reopens any house document;
// Save writes whichever editor is open.
$(document).on('click', '.office_tab', function() {
	var kind = $(this).attr('data-surface') || '';
	officeSurfaceFilter = kind;
	officeTabsPaint();
	officeFileFilter();
	if (officeSurfaceKind(kind)) { officeRemember(kind); }
	if (officeSelected && officeSelected.file) { return; }
	if (officeActiveKind() === kind) { return; }
	officeOpenStartFor(kind);
});

// The loose-files list lives in the ribbon now: hidden until Files is
// pressed, then shown as a panel over the preview; choosing a file closes it.
$(document).on('click', '#office_files_toggle', function() {
	var root = $('#office');
	var open = root.toggleClass('files_open').hasClass('files_open');
	$(this).attr('aria-expanded', open ? 'true' : 'false');
});

// Phase 3/5: Replace attachment is a confirmed second press; the export
// route first writes the new file as a revision of this document, then this
// route re-reads the appointment and swaps only the named descriptor.
var officeReplaceArmed = 0;

$(document).on('click', '#office_replace', function() {
	var uuid = $('#office').attr('data-last-document') || '';
	if (!uuid) {
		officeStatus(jawnosT('Open a document linked to an appointment first.'), true);
		return;
	}
	var now = Date.now();
	if (now - officeReplaceArmed > 5000) {
		officeReplaceArmed = now;
		officeStatus(jawnosT('Press Replace again to confirm replacing the appointment attachment.'), true);
		return;
	}
	officeReplaceArmed = 0;
	$.ajax({
		url: '/manager/office_app/replace_attachment',
		type: 'POST',
		dataType: 'json',
		data: { uuid: uuid, expected_version: '' },
		success: function(response) {
			officeStatus((response && response.error) || jawnosT('Export a fresh copy before replacing the attachment.'), !(response && response.status === 'ok'));
		},
		error: function(xhr) {
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The attachment could not be replaced.');
			officeStatus(message, true);
		}
	});
});

$(document).on('click', '#office_privacy', function() {
	var uuid = $('#office').attr('data-last-document') || '';
	if (!uuid) {
		officeStatus(jawnosT('Open a document first.'), true);
		return;
	}
	var now = Date.now();
	if (now - officeReplaceArmed > 5000) {
		officeReplaceArmed = now;
		officeStatus(jawnosT('Press Private again to confirm changing this document’s visibility.'), true);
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
				: ((response && response.error) || jawnosT('The privacy setting could not be saved.')), !(response && response.status === 'ok'));
		},
		error: function(xhr) {
			officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The privacy setting could not be saved.'), true);
		}
	});
});

$(document).on('click', '#office_print', function() {
	if (typeof officePrintActive == 'function') { officePrintActive(); }
});

$(document).on('click', '#office_new', function() {
	officeNewBlank(officeSurfaceFilter || officeActiveKind());
});

$(document).on('change', '#office_saved_open', function() {
	var uuid = $(this).val();
	if (!uuid) { return; }
	var kind = $(this).find('option:selected').attr('data-kind') || '';
	// The picker is an opener, not a state: reset it so choosing the same
	// document again still fires.
	$(this).val('');
	officeFlushActiveEdits();
	officeOpenHouseDocument(uuid, kind);
});

$(document).on('click', '#office_save', function() {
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
	var row = $(this);
	$('#office').removeClass('files_open');
	$('#office_files_toggle').attr('aria-expanded', 'false');
	officePreviewLoad(
		row.attr('data-file'),
		row.attr('data-type') || 'office',
		row.attr('data-surface') || '',
		row.attr('data-name') || '',
		row.attr('data-size') || ''
	);
});

$(document).on('click', '#office_download', function() {
	var file = $('#office').attr('data-file') || '';
	if (!file) { return; }
	window.location = '/manager/download_file?app=office&file=' + encodeURIComponent(file);
});

$(document).on('click', '#office_open_with', function() {
	var file = $('#office').attr('data-file') || '';
	if (!file) { return; }
	var type = $('#office').attr('data-type') || 'office';
	$.ajax({
		url: '/manager/folders/open_with',
		type: 'POST',
		data: {
			timestamp: Date.now(),
			folders: JSON.stringify({ selected: [{ path: file, type: type }], path: file, type: type })
		}
	});
});

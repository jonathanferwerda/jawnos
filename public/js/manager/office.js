/* [[js-split]]
   01_pdf.js
   02_previews.js
   03_docx.js
   04_sheet.js
   05_events.js
   06_grid.js
   07_formula.js
   08_writer.js
   09_docx.js
[[/js-split]] */
// The Office app. Phase 1 previews Word and spreadsheet files read-only. A PDF
// is drawn by PDF.js and can be marked up, have its form fields filled, and have
// pages rotated, moved or left out; Save writes a new copy beside the original
// and never changes the original. A presentation shows a placeholder until the
// Presentation surface lands.

var officeVendor = { writer: '', sheet: '', pdf: '', pdflib: '', zip: '' };
var officeVendorWait = { writer: [], sheet: [], pdf: [], pdflib: [], zip: [] };
var officeSelected = null;
var officeSurfaceFilter = '';
var officeAppointmentUuid = '';

$(document).on('click', '#office_toggle, .office_toggle', function() {
	officeOpener();
});

function officeOpener(timestamp) {
	officeAppointmentUuid = '';
	if (!timestamp) { timestamp = Date.now(); }
	$.ajax({
		url: '/manager/office_app',
		type: 'GET',
		dataType: 'json',
		data: {
			window_maker: 'yes',
			timestamp: timestamp,
			user_agent: navigator.userAgent
		},
		success: function(response) {
			if (!response) { return; }
			if (response.error) {
				if (typeof jawnosAlertText == 'function') { jawnosAlertText(jawnosT(response.error)); }
				return;
			}
			windowMaker(response.window || response);
			setTimeout(officeBind, 0);
		}
	});
}

// The lazy entry the IDE and Folders call. An open Office window previews the
// file in place; otherwise the route draws a fresh window with the file picked.
function officeOpenFile(file, type, surface, appointmentUuid) {
	if (!file) { return; }
	officeAppointmentUuid = appointmentUuid || '';
	if ($('#office').length) {
		$('#office').attr('data-appointment_uuid', officeAppointmentUuid);
		var row = $('.office_file_row').filter(function() {
			return $(this).attr('data-file') === file;
		}).first();
		var name = row.length ? row.attr('data-name') : String(file).split('/').pop();
		var size = row.length ? row.attr('data-size') : '';
		officePreviewLoad(file, type || (row.attr('data-type') || 'office'), surface || (row.attr('data-surface') || ''), name, size);
		return;
	}
	$.ajax({
		url: '/manager/office_app',
		type: 'GET',
		dataType: 'json',
		data: {
			file: file,
			window_maker: 'yes',
			timestamp: Date.now(),
			user_agent: navigator.userAgent
		},
		success: function(response) {
			if (!response) { return; }
			if (response.error) {
				if (typeof jawnosAlertText == 'function') { jawnosAlertText(jawnosT(response.error)); }
				return;
			}
			windowMaker(response.window || response);
			setTimeout(officeBind, 0);
		}
	});
}

function officeBind() {
	var root = $('#office');
	if (!root.length) { return; }
	officeSelected = {
		file: root.attr('data-file') || '',
		type: root.attr('data-type') || '',
		surface: root.attr('data-surface') || '',
		name: root.attr('data-name') || '',
		size: root.attr('data-size') || ''
	};
	officeSurfaceFilter = officeSelected.surface || '';
	root.attr('data-appointment_uuid', officeAppointmentUuid || '');
	officeTabsPaint();
	officeFileFilter();
	officeHeaderPaint();
	if (officeSelected.file) {
		officePreviewLoad(officeSelected.file, officeSelected.type, officeSelected.surface, officeSelected.name, officeSelected.size);
	}
	else {
		officeStatus(jawnosT('Choose a document below, or open one from Folders.'));
	}
}

function officeSize(bytes) {
	var n = Number(bytes) || 0;
	if (n >= 1048576) { return (n / 1048576).toFixed(1) + ' MB'; }
	if (n >= 1024) { return Math.round(n / 1024) + ' KB'; }
	return n + ' B';
}

function officeHeaderPaint() {
	var root = $('#office');
	var file = root.attr('data-file') || '';
	var labels = { writer: jawnosT('Word document'), sheet: jawnosT('Spreadsheet'), slides: jawnosT('Presentation'), pdf: jawnosT('PDF') };
	var surface = root.attr('data-surface') || '';
	var name = root.attr('data-name') || jawnosT('No document chosen');
	$('#office_file_name').text(name);
	$('#office_file_meta').text(file
		? (labels[surface] || jawnosT('Office document')) + (root.attr('data-size') ? ' \u00b7 ' + officeSize(root.attr('data-size')) : '')
		: '');
	$('#office_download, #office_open_with').prop('disabled', !file);
}

function officeTabsPaint() {
	$('.office_tab').removeClass('active');
	$('.office_tab').filter(function() {
		return $(this).attr('data-surface') === officeSurfaceFilter;
	}).addClass('active');
}

function officeFileFilter() {
	var visible = 0;
	$('.office_file_row').each(function() {
		var surface = $(this).attr('data-surface') || '';
		var show = !officeSurfaceFilter || surface === officeSurfaceFilter;
		$(this).toggle(show);
		if (show) { visible++; }
	});
	$('#office_filter_empty').remove();
	if (!visible && $('.office_file_row').length) {
		$('<p id="office_filter_empty" class="office_empty"></p>')
			.text(jawnosT('No files of this kind here.'))
			.appendTo('#office_files');
	}
}

function officeStatus(text, is_error) {
	var status = $('#office_preview_status');
	status.text(text || '').toggleClass('office_error', !!is_error);
	status.toggle(!!text);
}

function officePreviewBody() {
	return $('#office_preview_body');
}

function officePreviewLoad(file, type, surface, name, size) {
	officePdfRelease();
	if (typeof officeGridClose == 'function') { officeGridClose(); }
	if (typeof officeWriterClose == 'function') { officeWriterClose(); }
	officeSelected = {
		file: file || '',
		type: type || 'office',
		surface: surface || '',
		name: name || String(file || '').split('/').pop(),
		size: size || ''
	};
	officeSurfaceFilter = officeSelected.surface || officeSurfaceFilter;
	$('#office').attr({
		'data-file': officeSelected.file,
		'data-name': officeSelected.name,
		'data-type': officeSelected.type,
		'data-surface': officeSelected.surface,
		'data-size': officeSelected.size
	});
	officeTabsPaint();
	officeFileFilter();
	officeHeaderPaint();
	officePreviewBody().empty();
	officeStatus(jawnosT('Loading preview...'));
	if (/\.enc$/i.test(officeSelected.file)) {
		officeStatus(jawnosT('This file is sealed; unseal it in Folders first.'), true);
		return;
	}
	var ext = (String(officeSelected.file).match(/\.([A-Za-z0-9]+)$/) || [])[1] || '';
	if (officeSelected.type === 'pdf' || officeSelected.surface === 'pdf' || ext.toLowerCase() === 'pdf') {
		officePdfPreview(officeSelected.file);
		return;
	}
	if (officeSelected.surface === 'sheet') {
		officeSheetPreview(officeSelected.file);
		return;
	}
	if (officeSelected.surface === 'writer') {
		officeDocxPreview(officeSelected.file, ext);
		return;
	}
	if (officeSelected.surface === 'slides') {
		officeUnavailable('Presentation previews arrive with the Presentation surface. Download the file or open it with another app.');
		return;
	}
	officeUnavailable('This format has no preview yet. Download it or open it with another app.');
}


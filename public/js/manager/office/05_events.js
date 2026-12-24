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
	var win = officeWindowBind(this);
	var root = officeRoot();
	var open = root.toggleClass('files_open').hasClass('files_open');
	$(this).attr('aria-expanded', open ? 'true' : 'false');
	if (open) { officeTemplatePopulate(win); }
});

// Templates are house documents with status 'template'. The Files panel lists
// them and creates a fresh document from one; Save as template copies the open
// document's model into a new template.
function officeTemplateCurrentDoc() {
	if (typeof officeSheetEdit !== 'undefined' && officeSheetEdit && officeSheetEdit.uuid) {
		return { uuid: officeSheetEdit.uuid, kind: 'sheet', title: officeSheetEdit.title || '' };
	}
	if (typeof officeWriterEdit !== 'undefined' && officeWriterEdit && officeWriterEdit.uuid) {
		return { uuid: officeWriterEdit.uuid, kind: 'writer', title: officeWriterEdit.title || '' };
	}
	if (typeof officeSlidesEdit !== 'undefined' && officeSlidesEdit && officeSlidesEdit.uuid) {
		return { uuid: officeSlidesEdit.uuid, kind: 'slides', title: officeSlidesEdit.title || '' };
	}
	return null;
}

function officeTemplatePaint(response, win) {
	var box = officePick('#office_template_list');
	if (!box.length) { return; }
	box.empty();
	var templates = response && Array.isArray(response.templates) ? response.templates : [];
	if (!templates.length) {
		box.append($('<div>', { 'class': 'office_templates_head', text: jawnosT('No templates yet.') }));
		officeWindowBind(win);
		return;
	}
	templates.forEach(function(tpl) {
		if (!tpl || !tpl.uuid) { return; }
		var row = $('<button>', {
			type: 'button',
			'class': 'office_template_row hover',
			'data-uuid': tpl.uuid,
			'data-kind': tpl.kind || '',
			'data-title': tpl.title || ''
		});
		row.append($('<strong>', { text: tpl.title || jawnosT('Untitled document') }));
		row.append($('<span>', { text: tpl.kind || '' }));
		box.append(row);
	});
	officeWindowBind(win);
}

function officeTemplatePopulate(win) {
	var w = officeWindowBind(win);
	$.ajax({
		url: '/manager/office_app/templates',
		type: 'GET',
		dataType: 'json',
		success: function(response) {
			officeTemplatePaint(response, w);
		},
		error: function(xhr) {
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The templates could not be read.');
			officeStatus(message, true, w);
		}
	});
}

$(document).on('click', '#office_template_save', function() {
	var win = officeWindowBind(this);
	var doc = officeTemplateCurrentDoc();
	if (!doc) {
		officeStatus(jawnosT('Open a house document first.'), true, win);
		return;
	}
	jawnosPrompt(jawnosT('Template title'), doc.title || '', function(title) {
		$.ajax({
			url: '/manager/office_app/template',
			type: 'POST',
			dataType: 'json',
			data: { uuid: doc.uuid, title: title || '' },
			success: function(response) {
				officeWindowBind(win);
				if (response && response.status === 'ok') {
					officeStatus(jawnosT('Saved as a template.'), false, win);
					officeTemplatePopulate(win);
				}
				else {
					officeStatus((response && response.error) || jawnosT('The template could not be saved.'), true, win);
				}
			},
			error: function(xhr) {
				officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The template could not be saved.'), true, win);
			}
		});
	});
});

$(document).on('click', '.office_template_row', function() {
	var win = officeWindowBind(this);
	var uuid = String($(this).attr('data-uuid') || '');
	var kind = String($(this).attr('data-kind') || '');
	var suggested = String($(this).attr('data-title') || '');
	if (!uuid) { return; }
	jawnosPrompt(jawnosT('New document title'), suggested, function(title) {
		$.ajax({
			url: '/manager/office_app/template_new',
			type: 'POST',
			dataType: 'json',
			data: { uuid: uuid, title: title || '' },
			success: function(response) {
				officeWindowBind(win);
				if (response && response.status === 'ok' && response.uuid) {
					if (typeof officeSavedPopulate == 'function') { officeSavedPopulate(win); }
					officeOpenHouseDocument(response.uuid, response.kind || kind, win);
				}
				else {
					officeStatus((response && response.error) || jawnosT('The document could not be created.'), true, win);
				}
			},
			error: function(xhr) {
				officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The document could not be created.'), true, win);
			}
		});
	});
});

// Document history and conflict review: the open document's stored revisions
// (including conflict copies), with Restore for an older or conflict one.
function officeHistoryCurrentDoc() {
	if (typeof officeTemplateCurrentDoc === 'function') { return officeTemplateCurrentDoc(); }
	return null;
}

function officeHistoryPaint(response, doc, win) {
	var box = officePick('#office_history_panel');
	if (!box.length) { return; }
	box.empty();
	var revisions = response && Array.isArray(response.revisions) ? response.revisions : [];
	var head = response && response.document ? Number(response.document.version) || 0 : 0;
	var kind = (response && response.document && response.document.kind) || (doc && doc.kind) || '';
	var uuid = (response && response.document && response.document.uuid) || (doc && doc.uuid) || '';
	box.append($('<div>', { 'class': 'office_templates_head', text: jawnosT('Document history') }));
	if (!revisions.length) {
		box.append($('<div>', { 'class': 'office_search_empty', text: jawnosT('No revisions yet.') }));
		box.removeAttr('hidden');
		officeWindowBind(win);
		return;
	}
	revisions.forEach(function(rev) {
		if (!rev) { return; }
		var conflict = !!(rev.conflict || /^conflict/i.test(String(rev.summary || '')));
		var version = Number(rev.version) || 0;
		var row = $('<div>', { 'class': 'office_history_row' + (conflict ? ' office_history_conflict' : '') });
		row.append($('<strong>', {
			text: 'v' + version + ' \u00b7 ' + (rev.summary || '')
		}));
		var when = '';
		if (rev.timestamp !== undefined && rev.timestamp !== null && rev.timestamp !== '') {
			try { when = new Date(Number(rev.timestamp)).toLocaleString(); } catch (e) { when = ''; }
		}
		row.append($('<span>', {
			text: (conflict ? jawnosT('Conflict copy') + ' \u00b7 ' : '') + when
		}));
		var restore = $('<button>', {
			type: 'button',
			'class': 'office_history_restore hover',
			'data-uuid': uuid,
			'data-kind': kind,
			'data-revision': String(rev.uuid || ''),
			'data-version': String(version),
			'data-head': String(head),
			text: jawnosT('Restore')
		});
		if (!conflict && version === head) { restore.prop('disabled', true); }
		row.append(restore);
		box.append(row);
	});
	box.removeAttr('hidden');
	officeWindowBind(win);
}

function officeHistoryOpen(win) {
	var w = officeWindowBind(win);
	var box = officePick('#office_history_panel');
	if (box.length && !box.attr('hidden')) {
		box.empty().attr('hidden', 'hidden');
		return;
	}
	var doc = officeHistoryCurrentDoc();
	if (!doc) {
		officeStatus(jawnosT('Open a house document first.'), true, w);
		return;
	}
	$.ajax({
		url: '/manager/office_app/document',
		type: 'GET',
		dataType: 'json',
		data: { uuid: doc.uuid },
		success: function(response) {
			officeWindowBind(w);
			if (!response || (response.status && response.status !== 'ok')) {
				officeStatus((response && response.error) || jawnosT('The document history could not be read.'), true, w);
				return;
			}
			officeHistoryPaint(response, doc, w);
		},
		error: function(xhr) {
			officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The document history could not be read.'), true, w);
		}
	});
}

$(document).on('click', '#office_document_history', function() {
	officeHistoryOpen(this);
});

$(document).on('click', '.office_history_restore', function() {
	var win = officeWindowBind(this);
	var uuid = String($(this).attr('data-uuid') || '');
	var kind = String($(this).attr('data-kind') || '');
	var revision = String($(this).attr('data-revision') || '');
	var version = String($(this).attr('data-version') || '');
	var head = String($(this).attr('data-head') || '');
	if (!uuid || (!revision && !version) || !head) { return; }
	jawnosConfirm(jawnosT('Restore this revision as the current version? The current version stays in history.'), function() {
		var payload = { uuid: uuid, expected_version: head };
		if (revision) { payload.revision = revision; } else { payload.version = version; }
		$.ajax({
			url: '/manager/office_app/restore',
			type: 'POST',
			dataType: 'json',
			data: payload,
			success: function(response) {
				officeWindowBind(win);
				if (response && response.status === 'ok') {
					officePick('#office_history_panel').empty().attr('hidden', 'hidden');
					officeStatus(jawnosT('Restored the revision.'), false, win);
					if (typeof officeSavedPopulate == 'function') { officeSavedPopulate(win); }
					if (typeof officeOpenHouseDocument == 'function') {
						officeOpenHouseDocument(uuid, kind, win);
					}
				}
				else if (response && response.status === 'conflict') {
					officeStatus(response.error || jawnosT('The document changed; reload it before restoring.'), true, win);
				}
				else {
					officeStatus((response && response.error) || jawnosT('The revision could not be restored.'), true, win);
				}
			},
			error: function(xhr) {
				officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The revision could not be restored.'), true, win);
			}
		});
	});
});

// Embedded-image asset GC: the first press is a dry run and says how many
// unused pictures exist; a second press within ten seconds removes them.
var officeAssetGcArmed = 0;

$(document).on('click', '#office_asset_gc', function() {
	var win = officeWindowBind(this);
	var now = Date.now();
	var apply = officeAssetGcArmed && (now - officeAssetGcArmed) < 10000;
	var data = apply ? { apply: 1, confirm: 1 } : {};
	$.ajax({
		url: '/manager/office_app/asset_gc',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function(response) {
			officeWindowBind(win);
			if (!response || response.status !== 'ok') {
				officeStatus((response && response.error) || jawnosT('The unused images could not be checked.'), true, win);
				return;
			}
			var found = Number(response.collected) || 0;
			if (apply) {
				officeAssetGcArmed = 0;
				officeStatus(jawnosT('Removed unused images: ') + (Number(response.files_deleted) || 0) + '.', false, win);
			}
			else if (found > 0) {
				officeAssetGcArmed = now;
				officeStatus(jawnosT('Unused images found: ') + found + ' ' + jawnosT('Press again to remove them.'), false, win);
			}
			else {
				officeAssetGcArmed = 0;
				officeStatus(jawnosT('No unused images to remove.'), false, win);
			}
		},
		error: function(xhr) {
			officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The unused images could not be checked.'), true, win);
		}
	});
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

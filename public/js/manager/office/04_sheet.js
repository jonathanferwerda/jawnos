function officeSheetTable(sheet) {
	var rows = XLSX.utils.sheet_to_json(sheet, { header: 1, raw: false, defval: '', blankrows: false });
	var capRows = 200;
	var capCols = 50;
	var shown = Math.min(rows.length, capRows);
	var width = 0;
	for (var i = 0; i < shown; i++) {
		width = Math.max(width, (rows[i] || []).length);
	}
	var columns = Math.min(width, capCols);
	var table = $('<table class="office_sheet"></table>');
	for (var r = 0; r < shown; r++) {
		var row = rows[r] || [];
		var tr = $('<tr></tr>');
		for (var c = 0; c < columns; c++) {
			var value = row[c] === undefined || row[c] === null ? '' : String(row[c]);
			$('<td></td>').text(value).appendTo(tr);
		}
		table.append(tr);
	}
	var wrap = $('<div></div>').append(table);
	if (rows.length > capRows) {
		wrap.append($('<div class="office_note"></div>').text(jawnosT('Showing the first') + ' ' + capRows + ' ' + jawnosT('rows.')));
	}
	if (width > capCols) {
		wrap.append($('<div class="office_note"></div>').text(jawnosT('Showing the first') + ' ' + capCols + ' ' + jawnosT('columns.')));
	}
	if (!shown) {
		wrap.append($('<p class="office_unavailable"></p>').text(jawnosT('This sheet is empty.')));
	}
	return wrap;
}

// The house document the current CSV/TSV preview was imported as, if any.
// Import makes the copy once (the loose file is never written); Export
// writes that document's first sheet back as a downloadable CSV/TSV.
var officeSheetDocument = '';
var officeSheetMode = 'preview';

function officeSheetCsvFormat(file) {
	var ext = (String(file || '').match(/\.([A-Za-z0-9]+)$/) || [])[1] || '';
	ext = ext.toLowerCase();
	return (ext === 'csv' || ext === 'tsv') ? ext : '';
}

function officeSheetImport(file, format, onDone) {
	$.ajax({
		url: '/manager/office_app/import',
		type: 'POST',
		dataType: 'json',
		data: { file: file, format: format },
		success: function(response) {
			if (!response || response.status !== 'ok') {
				officeStatus((response && response.error) || jawnosT('The file could not be imported.'), true);
				onDone(null);
				return;
			}
			officeSheetDocument = response.uuid || '';
			officeStatus(jawnosT('Imported into Office as a house document.'));
			onDone(response);
		},
		error: function(xhr) {
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The file could not be imported.');
			officeStatus(message, true);
			onDone(null);
		}
	});
}

function officeSheetExport(format) {
	if (!officeSheetDocument) { return; }
	$.ajax({
		url: '/manager/office_app/export',
		type: 'POST',
		dataType: 'json',
		data: { uuid: officeSheetDocument, format: format },
		success: function(response) {
			if (!response || response.status !== 'ok') {
				officeStatus((response && response.error) || jawnosT('The document could not be exported.'), true);
				return;
			}
			var blob = new Blob([response.data || ''], { type: format === 'tsv' ? 'text/tab-separated-values' : 'text/csv' });
			var link = document.createElement('a');
			link.href = URL.createObjectURL(blob);
			link.download = response.filename || ('document.' + format);
			document.body.appendChild(link);
			link.click();
			link.remove();
			setTimeout(function() { URL.revokeObjectURL(link.href); }, 0);
			officeStatus(jawnosT('Exported the document.'));
		},
		error: function(xhr) {
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The document could not be exported.');
			officeStatus(message, true);
		}
	});
}

// Rebuild the Variables panel chips from officeSheetVariables (06_grid.js).
// Each chip inserts its token ('$self->name;') via officeGridInsertVariable.
function officeSheetVariablesPopulate() {
	var panel = $('.office_sheet_variables_panel').first();
	if (!panel.length) { return; }
	panel.empty();
	var list = (typeof officeSheetVariables !== 'undefined' && officeSheetVariables && Array.isArray(officeSheetVariables.list)) ? officeSheetVariables.list : [];
	list.forEach(function(item) {
		var name = '';
		var value = '';
		if (typeof item === 'string') { name = item; }
		else if (item && typeof item === 'object') {
			name = String(item.name || item.token || item.key || '');
			var rawValue = (item.value !== undefined) ? item.value : item.text;
			value = (rawValue === undefined || rawValue === null) ? '' : String(rawValue);
		}
		if (!name) { return; }
		var chip = $('<button type="button" class="office_sheet_variable_chip"></button>')
			.attr('data-name', name)
			.text(name);
		if (value) {
			chip.attr('title', value);
			$('<span class="office_sheet_variable_value"></span>').text(value).appendTo(chip);
		}
		chip.on('mousedown', function(e) { e.preventDefault(); });
		chip.on('click', function() {
			panel.hide();
			if (typeof officeGridInsertVariable == 'function') { officeGridInsertVariable(name); }
		});
		panel.append(chip);
	});
}

function officeSheetPreview(file) {
	officeSheetDocument = '';
	officeSheetMode = 'preview';
	if (typeof officeGridClose == 'function') { officeGridClose(); }
	officeEnsureSheet(function() {
		officeFetch(file, function(buffer) {
			try {
				var workbook = XLSX.read(new Uint8Array(buffer), { type: 'array', cellDates: false });
				var names = workbook.SheetNames || [];
				if (!names.length) {
					officeStatus(jawnosT('This workbook has no sheets.'), true);
					return;
				}
				var tabs = $('<div class="office_sheet_tabs"></div>');
				var scroll = $('<div class="office_sheet_scroll"></div>');
				var holder = $('<div></div>');
				var currentSheet = names[0];
				var show = function(name) {
					tabs.find('button[data-sheet]').removeClass('active');
					tabs.find('button[data-sheet]').filter(function() {
						return $(this).attr('data-sheet') === name;
					}).addClass('active');
					currentSheet = name;
					holder.empty().append(officeSheetTable(workbook.Sheets[name]));
				};
				names.forEach(function(name) {
					$('<button class="hover"></button>')
						.text(name)
						.attr('data-sheet', name)
						.on('click', function() { show(name); })
						.appendTo(tabs);
				});
				// The mode controls live in the tabs bar, built once and carried between
				// the preview and edit renders. Edit is only live once a house
				// document is loaded (by Import or the Saved sheets picker).
				var previewButton = $('<button class="hover office_sheet_mode_preview"></button>')
					.text(jawnosT('Preview'))
					.appendTo(tabs);
				var editButton = $('<button class="hover office_sheet_mode_edit"></button>')
					.text(jawnosT('Edit'))
					.prop('disabled', true)
					.appendTo(tabs);
				var saveButton = $('<button class="hover office_sheet_save"></button>')
					.text(jawnosT('Save'))
					.prop('disabled', true)
					.appendTo(tabs);
				var recalculateButton = $('<button class="hover office_sheet_recalculate"></button>')
					.text(jawnosT('Recalculate'))
					.prop('disabled', true)
					.appendTo(tabs);
				var variablesButton = $('<button class="hover office_sheet_variables"></button>')
					.text(jawnosT('Variables'))
					.prop('disabled', true)
					.appendTo(tabs);
				var reloadButton = $('<button class="hover office_sheet_reload"></button>')
					.text(jawnosT('Reload'))
					.hide()
					.appendTo(tabs);
				var picker = $('<select class="office_sheet_docs"></select>')
					.attr('aria-label', jawnosT('Saved sheets'))
					.append($('<option></option>').val('').text(jawnosT('Saved sheets…')))
					.appendTo(tabs);
				$.ajax({
					url: '/manager/office_app/documents',
					type: 'GET',
					dataType: 'json',
					data: { kind: 'sheet' },
					success: function(response) {
						if (!response || response.status !== 'ok' || !Array.isArray(response.documents)) { return; }
						response.documents.forEach(function(doc) {
							if (!doc || !doc.uuid) { return; }
							var label = doc.title || doc.uuid;
							if (doc.version !== undefined) { label += ' (v' + doc.version + ')'; }
							$('<option></option>').val(doc.uuid).text(label).appendTo(picker);
						});
					},
					error: function() {}
				});
				picker.on('change', function() {
					var uuid = picker.val();
					if (!uuid) { return; }
					if (typeof officeGridLoadDocument != 'function') {
						officeStatus(jawnosT('The saved sheet could not be loaded.'), true);
						return;
					}
					officeGridLoadDocument(uuid, function(ok) {
						if (ok) { editButton.prop('disabled', false); enterEdit(); }
					});
				});
				var variablesPanel = $('<div class="office_sheet_variables_panel"></div>')
					.hide()
					.appendTo(tabs);
				variablesButton.on('mousedown', function(e) { e.preventDefault(); });
				variablesButton.on('click', function() {
					if (!officeSheetEdit) { return; }
					if (variablesPanel.is(':visible')) {
						variablesPanel.hide();
						return;
					}
					officeSheetVariablesPopulate();
					variablesPanel.show();
					var loadedFor = (typeof officeSheetVariablesUuid !== 'undefined') ? officeSheetVariablesUuid : '';
					if (loadedFor !== officeSheetEdit.uuid && typeof officeGridFetchVariables == 'function') {
						officeGridFetchVariables(officeSheetEdit.uuid);
					}
				});
				var renderPreview = function() {
					officeSheetMode = 'preview';
					tabs.removeClass('office_grid_mode');
					previewButton.addClass('active');
					editButton.removeClass('active');
					editButton.prop('disabled', !officeSheetEdit);
					saveButton.prop('disabled', true);
					recalculateButton.prop('disabled', true);
					variablesButton.prop('disabled', true);
					variablesPanel.hide();
					if (officeSheetEdit && officeSheetEdit.conflict) { reloadButton.show(); } else { reloadButton.hide(); }
					officePreviewBody().empty().append(tabs).append(scroll);
					show(currentSheet);
				};
				var renderEdit = function() {
					if (!officeSheetEdit) { return; }
					officeSheetMode = 'edit';
					tabs.addClass('office_grid_mode');
					editButton.addClass('active').prop('disabled', false);
					previewButton.removeClass('active');
					saveButton.prop('disabled', false);
					recalculateButton.prop('disabled', false);
					variablesButton.prop('disabled', false);
					if (officeSheetEdit.conflict) { reloadButton.show(); } else { reloadButton.hide(); }
					var mount = $('<div id="office_grid_mount"></div>');
					officePreviewBody().empty().append(tabs).append(mount);
					if (typeof officeGridRender == 'function') { officeGridRender(); }
					else { officeStatus(jawnosT('The spreadsheet grid could not be drawn.'), true); }
				};
				var enterEdit = function() {
					officeSheetMode = 'edit';
					tabs.addClass('office_grid_mode');
					editButton.addClass('active').prop('disabled', false);
					previewButton.removeClass('active');
					saveButton.prop('disabled', false);
					recalculateButton.prop('disabled', false);
					renderEdit();
				};
				previewButton.on('click', function() {
					if (officeSheetEdit && typeof officeGridCommitActive == 'function') { officeGridCommitActive(); }
					if (officeSheetEdit && typeof officeGridSave == 'function') { officeGridSave(false); }
					officeSheetMode = 'preview';
					renderPreview();
				});
				editButton.on('click', function() {
					if (officeSheetEdit) { officeSheetMode = 'edit'; renderEdit(); }
				});
				saveButton.on('click', function() {
					if (typeof officeGridSave == 'function') { officeGridSave(true); }
				});
				recalculateButton.on('click', function() {
					if (typeof officeGridCommitActive == 'function') { officeGridCommitActive(); }
					if (typeof officeGridRecalculate == 'function') { officeGridRecalculate(); }
				});
				reloadButton.on('click', function() {
					if (typeof officeGridReload == 'function') { officeGridReload(); }
				});
				var format = officeSheetCsvFormat(file);
				if (format) {
					var exportButton = $('<button class="hover office_sheet_export"></button>')
						.text(format === 'tsv' ? jawnosT('Export TSV') : jawnosT('Export CSV'))
						.prop('disabled', true)
						.on('click', function() {
							if (officeSheetEdit && officeSheetEdit.dirty && !officeSheetEdit.conflict && typeof officeGridSave == 'function') {
								officeGridSave(true, function() { officeSheetExport(format); });
							}
							else { officeSheetExport(format); }
						})
						.appendTo(tabs);
					$('<button class="hover office_sheet_import"></button>')
						.text(format === 'tsv' ? jawnosT('Import TSV') : jawnosT('Import CSV'))
						.on('click', function() {
							officeSheetImport(file, format, function(result) {
								if (result) {
									exportButton.prop('disabled', false);
									editButton.prop('disabled', false);
									if (typeof officeGridLoadDocument == 'function' && result.uuid) {
										officeGridLoadDocument(result.uuid, function(ok) {
											if (ok) { exportButton.prop('disabled', false); editButton.prop('disabled', false); enterEdit(); }
										});
									}
								}
							});
						})
						.appendTo(tabs);
				}
				scroll.append(holder);
				renderPreview();
				/* renderPreview() above shows the first sheet. */
				officeStatus('');
			}
			catch (e) {
				officeStatus(jawnosT('The workbook preview could not be drawn; download it instead.'), true);
			}
		}, function() {
			officeStatus(jawnosT('The file could not be read.'), true);
		});
	}, function() {
		officeStatus(jawnosT('The spreadsheet preview library did not load.'), true);
	});
}


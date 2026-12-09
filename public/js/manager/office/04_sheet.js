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

function officeSheetPreview(file) {
	officeSheetDocument = '';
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
				var show = function(name) {
					tabs.find('button').removeClass('active');
					tabs.find('button').filter(function() {
						return $(this).attr('data-sheet') === name;
					}).addClass('active');
					holder.empty().append(officeSheetTable(workbook.Sheets[name]));
				};
				names.forEach(function(name) {
					$('<button class="hover"></button>')
						.text(name)
						.attr('data-sheet', name)
						.on('click', function() { show(name); })
						.appendTo(tabs);
				});
				var format = officeSheetCsvFormat(file);
				if (format) {
					var exportButton = $('<button class="hover office_sheet_export"></button>')
						.text(format === 'tsv' ? jawnosT('Export TSV') : jawnosT('Export CSV'))
						.prop('disabled', true)
						.on('click', function() { officeSheetExport(format); })
						.appendTo(tabs);
					$('<button class="hover office_sheet_import"></button>')
						.text(format === 'tsv' ? jawnosT('Import TSV') : jawnosT('Import CSV'))
						.on('click', function() {
							officeSheetImport(file, format, function(result) {
								if (result) { exportButton.prop('disabled', false); }
							});
						})
						.appendTo(tabs);
				}
				scroll.append(holder);
				officePreviewBody().empty().append(tabs).append(scroll);
				show(names[0]);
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


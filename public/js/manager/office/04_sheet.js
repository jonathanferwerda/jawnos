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

function officeSheetPreview(file) {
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


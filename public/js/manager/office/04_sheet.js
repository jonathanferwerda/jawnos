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

// A cell hyperlink rides on the cell as {link} beside its value, under the same
// scheme rule the Writer uses: http, https, mailto or an in-document #. Any
// other scheme (javascript:, data:, a bare word) is refused on import, save and
// export (docs/office-roadmap.md §4.3, §6.3).
function officeSheetCleanLink(value) {
	if (typeof value !== 'string') { return ''; }
	var link = value.trim();
	if (!link || link.length > 2048) { return ''; }
	if (!/^(https?:|mailto:|#)/i.test(link)) { return ''; }
	return link;
}

// Count the chart and pivot-table parts an XLSX archive carries by scanning its
// ZIP member names (stored uncompressed in the archive). SheetJS keeps the cell
// values and drops charts, and reads a pivot table's cells as plain values, so
// the import report names them rather than losing them silently.
function officeSheetXlsxObjectReport(bytes) {
	var report = { charts: 0, pivots: 0 };
	if (!bytes) { return report; }
	var view = bytes;
	if (typeof view.byteLength === 'number' && typeof view.length !== 'number') {
		try { view = new Uint8Array(view); } catch (e) { return report; }
	}
	if (typeof view.length !== 'number') { return report; }
	var charts = {};
	var pivots = {};
	var carry = '';
	var chunk = 16384;
	var scan = function(text) {
		var m;
		var chartRe = /xl\/charts\/(chart[0-9A-Za-z_\-]+\.xml)/g;
		while ((m = chartRe.exec(text))) { charts[m[1]] = true; }
		var pivotRe = /xl\/pivotTables\/(pivotTable[0-9A-Za-z_\-]+\.xml)/g;
		while ((m = pivotRe.exec(text))) { pivots[m[1]] = true; }
	};
	for (var i = 0; i < view.length; i += chunk) {
		var end = Math.min(view.length, i + chunk);
		var s = '';
		for (var j = i; j < end; j++) {
			var b = view[j];
			s += (b >= 32 && b < 127) ? String.fromCharCode(b) : '\n';
		}
		var combined = carry + s;
		scan(combined);
		carry = combined.slice(-160);
	}
	report.charts = Object.keys(charts).length;
	report.pivots = Object.keys(pivots).length;
	return report;
}

var officeSheetXlsxObjectsStayed = 0;

// The house document the current CSV/TSV preview was imported as, if any.
// Import makes the copy once (the loose file is never written); Export
// writes that document's first sheet back as a downloadable CSV/TSV.
// officeSheetDocument, officeSheetMode and officeSheetXlsxStyledCells are per
// window (office.js accessors), like the editor they describe.

function officeSheetCsvFormat(file) {
	var ext = (String(file || '').match(/\.([A-Za-z0-9]+)$/) || [])[1] || '';
	ext = ext.toLowerCase();
	return (ext === 'csv' || ext === 'tsv') ? ext : '';
}

function officeSheetImport(file, format, onDone) {
	if (typeof officeRemoteReadOnly == 'function' && officeRemoteReadOnly()) { return; }
	var win = officeWindowResolve();
	$.ajax({
		url: '/manager/office_app/import',
		type: 'POST',
		dataType: 'json',
		data: { file: file, format: format },
		success: function(response) {
			officeWindowBind(win);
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
			officeWindowBind(win);
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The file could not be imported.');
			officeStatus(message, true);
			onDone(null);
		}
	});
}

function officeSheetExport(format, onDisk) {
	var win = officeWindowResolve();
	if (!officeSheetDocument) { return; }
	var payload = { uuid: officeSheetDocument, format: format };
	if (onDisk) { payload.on_disk = 1; }
	$.ajax({
		url: '/manager/office_app/export',
		type: 'POST',
		dataType: 'json',
		data: payload,
		success: function(response) {
			officeWindowBind(win);
			if (!response || response.status !== 'ok') {
				officeStatus((response && response.error) || jawnosT('The document could not be exported.'), true);
				return;
			}
			if (onDisk) {
				officeStatus(jawnosT('Saved to Office folder: ') + (response.name || response.filename || ''));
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
			officeWindowBind(win);
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The document could not be exported.');
			officeStatus(message, true);
		}
	});
}

// Build the house sheet model from a parsed XLSX workbook. Oversized
// workbooks are refused (status set, null returned) before anything is
// built. Formulas keep their text and cached typed value; array formulas,
// external links and over-long formulas are demoted to plain values, as
// are object-form formulas. Merges and the mappable cell styles are
// carried into the house model; merges that are invalid or overlapping
// and cells whose style maps to nothing are counted in dropped.
// Returns {model, dropped:{merges, hiddenSheets, demoted, errors, styles, links, charts, pivots, cfRules, dvRanges}}.
function officeSheetXlsxModel(workbook, rawBytes) {
	var dropped = { merges: 0, hiddenSheets: 0, demoted: 0, errors: 0, styles: 0, links: 0, charts: 0, pivots: 0, cfRules: 0, dvRanges: 0 };
	var cleanLink = (typeof officeSheetCleanLink == 'function') ? officeSheetCleanLink : function(value) {
		var link = (typeof value === 'string') ? value.trim() : '';
		return (link && link.length <= 2048 && /^(https?:|mailto:|#)/i.test(link)) ? link : '';
	};
	var attachLink = function(cell, link) {
		if (cell && typeof cell === 'object' && !Array.isArray(cell)) { cell.link = link; return cell; }
		return { v: cell === undefined ? '' : cell, link: link };
	};
	var names = (workbook && Array.isArray(workbook.SheetNames)) ? workbook.SheetNames : [];
	var hasFmt = function(raw) {
		return !!(raw.z && raw.z !== 'General' && /^[\x20-\x7e]{1,64}$/.test(raw.z));
	};
	var typedValue = function(raw) {
		if (raw.t === 'e') { return String(raw.w !== undefined ? raw.w : (raw.v === undefined || raw.v === null ? '' : raw.v)); }
		if (raw.t === 'b') { return !!raw.v; }
		if (raw.t === 'n') { return Number(raw.v); }
		return (raw.v === undefined || raw.v === null) ? '' : String(raw.v);
	};
	var plainValue = function(raw) {
		if (raw.t === 'e') {
			dropped.errors++;
			return typedValue(raw);
		}
		if (raw.t === 'n') {
			var n = Number(raw.v);
			return hasFmt(raw) ? { v: n, fmt: raw.z } : n;
		}
		if (raw.t === 'b') { return !!raw.v; }
		return (raw.v === undefined || raw.v === null) ? '' : String(raw.v);
	};
	var rgbToHexColour = function(rgb) {
		if (typeof rgb !== 'string') { return null; }
		var hex = rgb;
		if (hex.length === 8) { hex = hex.slice(2); }
		if (hex.length !== 6 || !/^[0-9a-fA-F]{6}$/.test(hex)) { return null; }
		return '#' + hex;
	};
	var styleFromRaw = function(raw) {
		if (!raw || !raw.s || typeof raw.s !== 'object' || Array.isArray(raw.s)) { return null; }
		var s = raw.s;
		var style = {};
		var font = (s.font && typeof s.font === 'object') ? s.font : {};
		if (font.bold) { style.b = true; }
		if (font.italic) { style.i = true; }
		if (font.underline) { style.u = true; }
		if (font.strike) { style.strike = true; }
		if (typeof font.sz === 'number' && isFinite(font.sz)) {
			var szPx = Math.round(font.sz * 4 / 3);
			style.sz = Math.max(8, Math.min(20, szPx));
		}
		if (font.color && typeof font.color === 'object') {
			var fontColour = rgbToHexColour(font.color.rgb);
			if (fontColour) { style.color = fontColour; }
		}
		if (s.fill && typeof s.fill === 'object' && s.fill.patternType === 'solid' && s.fill.fgColor && typeof s.fill.fgColor === 'object') {
			var fillColour = rgbToHexColour(s.fill.fgColor.rgb);
			if (fillColour) { style.fill = fillColour; }
		}
		if (s.alignment && typeof s.alignment === 'object') {
			var horizontal = s.alignment.horizontal;
			if (horizontal === 'left' || horizontal === 'center' || horizontal === 'right') { style.align = horizontal; }
		}
		return Object.keys(style).length ? style : null;
	};
	var attachStyle = function(cell, style) {
		if (!style) { return cell; }
		if (cell && typeof cell === 'object' && !Array.isArray(cell)) {
			cell.style = style;
			return cell;
		}
		return { v: cell === undefined ? '' : cell, style: style };
	};
	var totalRows = 0;
	var rectCells = 0;
	var ranges = [];
	for (var s = 0; s < names.length; s++) {
		var preWs = (workbook.Sheets) ? workbook.Sheets[names[s]] : null;
		if (!preWs || !preWs['!ref']) {
			ranges.push(null);
			continue;
		}
		var range = null;
		try { range = XLSX.utils.decode_range(preWs['!ref']); }
		catch (e) { range = null; }
		ranges.push(range);
		if (!range || !range.e) { continue; }
		var preRows = range.e.r + 1;
		var preWidth = range.e.c + 1;
		totalRows += preRows;
		rectCells += preRows * preWidth;
		if (totalRows > 50000 || preWidth > 500 || rectCells > 1000000) {
			officeStatus(jawnosT('That workbook is over the import size limits.'), true);
			return null;
		}
	}
	var model = { schema: 1, sheets: [] };
	if (workbook.Workbook && workbook.Workbook.WBProps && workbook.Workbook.WBProps.date1904 === true) {
		model.date1904 = true;
	}
	// The active sheet and the workbook's named ranges are preserved
	// (docs/office-roadmap.md §4.3, §6.3): names stay a plain map of
	// NAME -> sheet reference, and the grid opens on the sheet the file had.
	var views = (workbook.Workbook && Array.isArray(workbook.Workbook.Views)) ? workbook.Workbook.Views : [];
	var activeTab = views.length && views[0] ? parseInt(views[0].ActiveTab, 10) : NaN;
	if (isFinite(activeTab) && activeTab >= 0 && activeTab < names.length) { model.activeSheet = activeTab; }
	var modelNames = {};
	var namesIn = (workbook.Workbook && Array.isArray(workbook.Workbook.Names)) ? workbook.Workbook.Names : [];
	var nameCount = 0;
	for (var ni = 0; ni < namesIn.length && nameCount < 100; ni++) {
		var def = namesIn[ni];
		if (!def || typeof def !== 'object') { continue; }
		var defName = String(def.Name || '');
		var defRef = String(def.Ref || '');
		if (!/^[A-Za-z_\\][A-Za-z0-9_.]{0,63}$/.test(defName) || !defRef || defRef.length > 1024 || /[\x00-\x1f]/.test(defRef)) { continue; }
		if (Object.prototype.hasOwnProperty.call(modelNames, defName)) { continue; }
		modelNames[defName] = defRef;
		nameCount++;
	}
	if (nameCount) { model.names = modelNames; }
	var metaSheets = (workbook.Workbook && Array.isArray(workbook.Workbook.Sheets)) ? workbook.Workbook.Sheets : [];
	var hasFormula = false;
	names.forEach(function(name, sheetIndex) {
		var info = metaSheets[sheetIndex];
		if (info && Number(info.Hidden) > 0) { dropped.hiddenSheets++; }
		var ws = (workbook.Sheets) ? workbook.Sheets[name] : null;
		var sheetRange = ranges[sheetIndex];
		var rows = [];
		var cleanMerges = [];
		if (ws && sheetRange && sheetRange.e) {
			var height = sheetRange.e.r + 1;
			var width = sheetRange.e.c + 1;
			for (var r = 0; r < height; r++) {
				var blankRow = [];
				for (var c0 = 0; c0 < width; c0++) { blankRow.push(''); }
				rows.push(blankRow);
			}
			for (var r2 = 0; r2 < height; r2++) {
				for (var c2 = 0; c2 < width; c2++) {
					var addr = XLSX.utils.encode_cell({ r: r2, c: c2 });
					var raw = ws[addr];
					if (!raw) { continue; }
					var cell = '';
					if (typeof raw.f === 'string') {
						var f = raw.f;
						var bang = f.indexOf('!');
						var bracket = f.indexOf('[');
						var demote = !!(raw.F && raw.F !== addr)
							|| (bracket !== -1 && bang > bracket)
							|| (f.length + 1 > 2048);
						if (demote) {
							dropped.demoted++;
							cell = plainValue(raw);
						}
						else {
							cell = { f: '=' + f, v: typedValue(raw) };
							if (hasFmt(raw)) { cell.fmt = raw.z; }
							hasFormula = true;
						}
					}
					else if (raw.f !== undefined && raw.f !== null) {
						dropped.demoted++;
						cell = plainValue(raw);
					}
					else {
						cell = plainValue(raw);
					}
					var mappedStyle = styleFromRaw(raw);
					if (mappedStyle) { cell = attachStyle(cell, mappedStyle); }
					else if (raw.s && typeof raw.s === 'object' && !Array.isArray(raw.s) && Object.keys(raw.s).length) { dropped.styles++; }
					if (raw.l && typeof raw.l === 'object' && raw.l.Target !== undefined && raw.l.Target !== null) {
						var linkTarget = cleanLink(String(raw.l.Target));
						if (linkTarget) { cell = attachLink(cell, linkTarget); }
						else { dropped.links++; }
					}
					rows[r2][c2] = cell;
				}
			}
			if (Array.isArray(ws['!merges'])) {
				ws['!merges'].forEach(function(entry) {
					if (cleanMerges.length >= 256) { dropped.merges++; return; }
					if (!entry || typeof entry !== 'object' || !entry.s || !entry.e || typeof entry.s !== 'object' || typeof entry.e !== 'object') {
						dropped.merges++;
						return;
					}
					var mr1 = Math.trunc(Number(entry.s.r));
					var mc1 = Math.trunc(Number(entry.s.c));
					var mr2 = Math.trunc(Number(entry.e.r));
					var mc2 = Math.trunc(Number(entry.e.c));
					if (!isFinite(mr1) || !isFinite(mc1) || !isFinite(mr2) || !isFinite(mc2)) { dropped.merges++; return; }
					if (mr1 > mr2) { var tmr = mr1; mr1 = mr2; mr2 = tmr; }
					if (mc1 > mc2) { var tmc = mc1; mc1 = mc2; mc2 = tmc; }
					if (mr1 < 0 || mc1 < 0 || mr2 > 49999 || mc2 > 499 || mr2 >= height || mc2 >= width) { dropped.merges++; return; }
					if (mr1 === mr2 && mc1 === mc2) { dropped.merges++; return; }
					var candidate = { r1: mr1, c1: mc1, r2: mr2, c2: mc2 };
					for (var mi = 0; mi < cleanMerges.length; mi++) {
						var existingMerge = cleanMerges[mi];
						if (candidate.r1 <= existingMerge.r2 && existingMerge.r1 <= candidate.r2 && candidate.c1 <= existingMerge.c2 && existingMerge.c1 <= candidate.c2) {
							dropped.merges++;
							return;
						}
					}
					cleanMerges.push(candidate);
				});
			}
			cleanMerges.forEach(function(m) {
				for (var smr = m.r1; smr <= m.r2; smr++) {
					for (var smc = m.c1; smc <= m.c2; smc++) {
						if (smr === m.r1 && smc === m.c1) { continue; }
						if (rows[smr]) { rows[smr][smc] = ''; }
					}
				}
			});
			var mergeMaxR2 = -1;
			var mergeRowMaxC2 = {};
			cleanMerges.forEach(function(m) {
				if (m.r2 > mergeMaxR2) { mergeMaxR2 = m.r2; }
				for (var mrr = m.r1; mrr <= m.r2; mrr++) {
					if (mergeRowMaxC2[mrr] === undefined || m.c2 > mergeRowMaxC2[mrr]) { mergeRowMaxC2[mrr] = m.c2; }
				}
			});
			rows.forEach(function(row, rowIndex) {
				var limit = (mergeRowMaxC2[rowIndex] === undefined) ? -1 : mergeRowMaxC2[rowIndex];
				while (row.length && (row.length - 1) > limit && row[row.length - 1] === '') { row.pop(); }
			});
			while (rows.length && (rows.length - 1) > mergeMaxR2) {
				var last = rows[rows.length - 1];
				if (!last.length || last.every(function(value) { return value === ''; })) { rows.pop(); }
				else { break; }
			}
		}
		else if (ws && Array.isArray(ws['!merges'])) {
			ws['!merges'].forEach(function() { dropped.merges++; });
		}
		var sheetOut = { name: String(name), rows: rows };
		if (cleanMerges.length) { sheetOut.merges = cleanMerges; }
		var hiddenRows = [];
		if (ws && Array.isArray(ws['!rows'])) {
			ws['!rows'].forEach(function(rowInfo, index) {
				if (rowInfo && rowInfo.hidden === true) { hiddenRows.push(index); }
			});
		}
		if (hiddenRows.length) { sheetOut.hiddenRows = hiddenRows; }
		var hiddenCols = [];
		if (ws && Array.isArray(ws['!cols'])) {
			ws['!cols'].forEach(function(colInfo, index) {
				if (colInfo && colInfo.hidden === true) { hiddenCols.push(index); }
			});
		}
		if (hiddenCols.length) { sheetOut.hiddenCols = hiddenCols; }
		// Column widths (docs/office-roadmap.md §6.3, Spreadsheet preserved: row/column
		// sizes): SheetJS reports a column's character width as wch (pixels as wpx).
		// The grid stores whole pixels (28..500), so a width maps to px and back.
		var widthsOut = [];
		if (ws && Array.isArray(ws['!cols'])) {
			ws['!cols'].forEach(function(colInfo, index) {
				if (!colInfo || typeof colInfo !== 'object' || colInfo.hidden === true) { return; }
				var wpx = Number(colInfo.wpx);
				var wch = Number(colInfo.wch !== undefined ? colInfo.wch : colInfo.width);
				var px = NaN;
				if (isFinite(wpx) && wpx > 0) { px = Math.round(wpx); }
				else if (isFinite(wch) && wch > 0) { px = Math.round(wch * 7 + 5); }
				if (!isFinite(px) || px < 28 || px > 500) { return; }
				while (widthsOut.length < index) { widthsOut.push(null); }
				widthsOut[index] = px;
			});
		}
		while (widthsOut.length && (widthsOut[widthsOut.length - 1] === null || widthsOut[widthsOut.length - 1] === undefined)) { widthsOut.pop(); }
		if (widthsOut.length) { sheetOut.colWidths = widthsOut; }
			// Conditional formatting and data validation (docs/office-roadmap.md section 16,
			// job 00000343): preserved as bounded sheet metadata (never evaluated or
			// rendered this increment); the counts are named on the status line.
			var boundedText = function(v, max) {
				if (v === undefined || v === null) { return ''; }
				var s = String(v);
				return s.length <= max ? s : s.slice(0, max);
			};
			var cfOut = [];
			var cfIn = (ws && ws['!conditionalFormatting']) ? ws['!conditionalFormatting'] : null;
			if (cfIn && typeof cfIn === 'object') {
				var cfEntries = Array.isArray(cfIn) ? cfIn : Object.keys(cfIn).map(function(k) { return cfIn[k]; });
				for (var cfi = 0; cfi < cfEntries.length && cfOut.length < 64; cfi++) {
					var cfEntry = cfEntries[cfi];
					if (!cfEntry || typeof cfEntry !== 'object') { continue; }
					var cfRef = boundedText(cfEntry.ref || cfEntry.sqf || '', 64);
					if (!cfRef) { continue; }
					var cfRulesIn = Array.isArray(cfEntry.rules) ? cfEntry.rules : [];
					var cfRules = [];
					for (var cri = 0; cri < cfRulesIn.length && cfRules.length < 32; cri++) {
						var cfRule = cfRulesIn[cri];
						if (!cfRule || typeof cfRule !== 'object') { continue; }
						var outRule = { type: boundedText(cfRule.type, 32) };
						if (cfRule.operator) { outRule.operator = boundedText(cfRule.operator, 32); }
						var cfFormulas = Array.isArray(cfRule.formula) ? cfRule.formula : (cfRule.formula ? [cfRule.formula] : []);
						if (cfFormulas.length) { outRule.formula = cfFormulas.slice(0, 2).map(function(f) { return boundedText(f, 128); }); }
						if (cfRule.text !== undefined && cfRule.text !== null && String(cfRule.text) !== '') { outRule.text = boundedText(cfRule.text, 128); }
						if (outRule.type) { cfRules.push(outRule); }
					}
					if (cfRules.length) { cfOut.push({ ref: cfRef, rules: cfRules }); dropped.cfRules += cfRules.length; }
				}
			}
			if (cfOut.length) { sheetOut.conditionalFormatting = cfOut; }
			var dvOut = [];
			var dvIn = (ws && ws['!dataValidations']) ? ws['!dataValidations'] : null;
			if (dvIn && typeof dvIn === 'object') {
				var dvEntries = Array.isArray(dvIn) ? dvIn : Object.keys(dvIn).map(function(k) { var e = dvIn[k]; if (e && typeof e === 'object' && !e.sqref) { var copy = {}; for (var kk in e) { copy[kk] = e[kk]; } copy.sqref = k; e = copy; } return e; });
				for (var dvi = 0; dvi < dvEntries.length && dvOut.length < 64; dvi++) {
					var dv = dvEntries[dvi];
					if (!dv || typeof dv !== 'object') { continue; }
					var dvRef = boundedText(dv.sqref || dv.ref || '', 64);
					if (!dvRef) { continue; }
					var dvOne = { sqref: dvRef, type: boundedText(dv.type, 32) };
					if (dv.operator) { dvOne.operator = boundedText(dv.operator, 32); }
					if (dv.formula1 !== undefined && dv.formula1 !== null && String(dv.formula1) !== '') { dvOne.formula1 = boundedText(dv.formula1, 128); }
					if (dv.formula2 !== undefined && dv.formula2 !== null && String(dv.formula2) !== '') { dvOne.formula2 = boundedText(dv.formula2, 128); }
					dvOut.push(dvOne);
				}
			}
			if (dvOut.length) { sheetOut.dataValidations = dvOut; dropped.dvRanges += dvOut.length; }
		model.sheets.push(sheetOut);
	});
	var objectReport = (typeof officeSheetXlsxObjectReport == 'function') ? officeSheetXlsxObjectReport(rawBytes) : { charts: 0, pivots: 0 };
	var converted = { charts: objectReport.charts, pivots: objectReport.pivots };
	if (dropped.cfRules) { converted.conditionalFormattingRules = dropped.cfRules; }
	if (dropped.dvRanges) { converted.dataValidationRanges = dropped.dvRanges; }
	if (objectReport.charts || objectReport.pivots || dropped.cfRules || dropped.dvRanges) {
		dropped.charts = objectReport.charts;
		dropped.pivots = objectReport.pivots;
		model.importReport = { converted: converted };
	}
	if (hasFormula) { model.schema = 2; }
	return { model: model, dropped: dropped };
}

function officeSheetXlsxLegalName(name, index, used) {
	var out = String(name === null || name === undefined ? '' : name);
	out = out.replace(/[:\\/?*\[\]\x00-\x1f]/g, '-');
	out = out.replace(/^'+|'+$/g, '');
	out = out.slice(0, 31);
	if (!out) { out = 'Sheet ' + (index + 1); }
	var base = out;
	var n = 2;
	while (used[out.toLowerCase()]) {
		var suffix = ' (' + n + ')';
		out = base.slice(0, 31 - suffix.length) + suffix;
		n++;
	}
	used[out.toLowerCase()] = true;
	return out;
}

function officeSheetXlsxFilename(title) {
	var out = String(title || '').replace(/[\x00-\x1f\/\\]/g, '').trim();
	if (!out) { out = 'spreadsheet'; }
	return out + '.xlsx';
}

// Build XLSX bytes from the live edit model and hand them to onDone(buf,
// filename); onDone(null, null) after a status on any failure. Recalculates
// first (with clock and variables) and marks dirty when that changed
// values, so the autosave persists the same values the file carries.
function officeSheetBuildXlsxBytes(onDone) {
	var done = (typeof onDone == 'function') ? onDone : function() {};
	officeEnsureSheet(function() {
		try {
			if (typeof officeGridCommitActive == 'function') { officeGridCommitActive(); }
			var state = (typeof officeSheetEdit !== 'undefined') ? officeSheetEdit : null;
			if (!state || !state.model) {
				officeStatus(jawnosT('The document could not be exported.'), true);
				done(null, null);
				return;
			}
			var changed = 0;
			if (typeof officeFormulaRecalc == 'function') {
				var recalcRes = officeFormulaRecalc(state.model, (typeof officeGridWithClock == 'function')
					? officeGridWithClock({ full: true })
					: { full: true });
				changed = (typeof officeGridRecalcCount == 'function')
					? officeGridRecalcCount(recalcRes && recalcRes.changed)
					: ((recalcRes && typeof recalcRes.changed == 'number') ? recalcRes.changed : 0);
			}
			if (changed > 0 && typeof officeGridMarkDirty == 'function') { officeGridMarkDirty(); }
			var model = state.model;
			var errorSet = (typeof officeFormulaErrorValues !== 'undefined' && officeFormulaErrorValues)
				? officeFormulaErrorValues
				: {
					'#DIV/0!': true, '#VALUE!': true, '#REF!': true, '#NAME?': true,
					'#N/A': true, '#NUM!': true, '#CYCLE!': true
				};
			officeSheetXlsxStyledCells = 0;
			officeSheetXlsxObjectsStayed = 0;
			var reportModel = (model && model.importReport && typeof model.importReport === 'object') ? model.importReport : {};
			var reportConverted = (reportModel.converted && typeof reportModel.converted === 'object') ? reportModel.converted : {};
			officeSheetXlsxObjectsStayed = (Number(reportConverted.charts) || 0) + (Number(reportConverted.pivots) || 0);
			var wb = XLSX.utils.book_new();
			var usedNames = {};
			var sheets = Array.isArray(model.sheets) ? model.sheets : [];
			sheets.forEach(function(sheet, sheetIndex) {
				var ws = {};
				var maxR = -1;
				var maxC = -1;
				var written = false;
				var sheetRows = (sheet && Array.isArray(sheet.rows)) ? sheet.rows : [];
				sheetRows.forEach(function(row, r) {
					if (!Array.isArray(row)) { return; }
					row.forEach(function(raw, c) {
						if (raw && typeof raw === 'object' && !Array.isArray(raw) && raw.style && typeof raw.style === 'object' && !Array.isArray(raw.style) && Object.keys(raw.style).length) {
							officeSheetXlsxStyledCells++;
						}
						if (raw === '' || raw === null || raw === undefined) { return; }
						var entry = null;
						var isFormula = (typeof officeFormulaIsFormula == 'function')
							? officeFormulaIsFormula(raw)
							: !!(raw && typeof raw === 'object' && typeof raw.f === 'string' && raw.f.charAt(0) === '=');
						if (isFormula) {
							var f2 = String(raw.f).slice(1);
							var v = raw.v;
							if (v === '' || v === undefined || v === null) {
								entry = { t: 'n', v: 0, f: f2 };
							}
							else if (typeof v === 'string' && errorSet[v]) {
								entry = { v: v, f: f2 };
							}
							else {
								entry = { f: f2 };
								entry.t = typeof v === 'number' ? 'n' : (typeof v === 'boolean' ? 'b' : 's');
								entry.v = v;
							}
							if (typeof raw.fmt === 'string' && raw.fmt) { entry.z = raw.fmt; }
						}
						else if (typeof raw === 'string') {
							var resolved = (typeof officeGridDisplayText == 'function') ? officeGridDisplayText(raw, r, c) : raw;
							if (resolved === '' || resolved === null || resolved === undefined) { return; }
							entry = { t: 's', v: String(resolved) };
						}
						else if (typeof raw === 'number') {
							entry = { t: 'n', v: raw };
						}
						else if (typeof raw === 'boolean') {
							entry = { t: 'b', v: raw };
						}
						else if (raw && typeof raw === 'object') {
							if (!('v' in raw)) { return; }
							var ov = raw.v;
							if (ov === '' || ov === null || ov === undefined) { return; }
							if (typeof ov === 'string') {
								var resolved2 = (typeof officeGridDisplayText == 'function') ? officeGridDisplayText(raw, r, c) : ov;
								entry = { t: 's', v: String(resolved2) };
							}
							else if (typeof ov === 'number') {
								entry = { t: 'n', v: ov };
							}
							else if (typeof ov === 'boolean') {
								entry = { t: 'b', v: ov };
							}
							else {
								entry = { t: 's', v: String(ov) };
							}
							if (typeof raw.fmt === 'string' && raw.fmt) { entry.z = raw.fmt; }
						}
						else {
							return;
						}
						if (!entry) { return; }
						if (raw && typeof raw === 'object' && !Array.isArray(raw) && typeof raw.link === 'string' && raw.link) {
							var exportLink = (typeof officeSheetCleanLink == 'function') ? officeSheetCleanLink(raw.link) : '';
							if (exportLink) { entry.l = { Target: exportLink }; }
						}
						ws[XLSX.utils.encode_cell({ r: r, c: c })] = entry;
						written = true;
						if (r > maxR) { maxR = r; }
						if (c > maxC) { maxC = c; }
					});
				});
				if (sheet && Array.isArray(sheet.merges) && sheet.merges.length) {
					if (typeof officeGridSanitizeMerges == 'function') { officeGridSanitizeMerges(sheet); }
					var xlsxMerges = [];
					(sheet.merges || []).forEach(function(m) {
						if (!m || typeof m !== 'object') { return; }
						var mr1 = Math.trunc(Number(m.r1));
						var mc1 = Math.trunc(Number(m.c1));
						var mr2 = Math.trunc(Number(m.r2));
						var mc2 = Math.trunc(Number(m.c2));
						if (!isFinite(mr1) || !isFinite(mc1) || !isFinite(mr2) || !isFinite(mc2)) { return; }
						if (mr1 > mr2) { var tmr = mr1; mr1 = mr2; mr2 = tmr; }
						if (mc1 > mc2) { var tmc = mc1; mc1 = mc2; mc2 = tmc; }
						if (mr1 < 0 || mc1 < 0 || mr2 > 49999 || mc2 > 499 || (mr1 === mr2 && mc1 === mc2)) { return; }
						xlsxMerges.push({ s: { r: mr1, c: mc1 }, e: { r: mr2, c: mc2 } });
						written = true;
						if (mr2 > maxR) { maxR = mr2; }
						if (mc2 > maxC) { maxC = mc2; }
					});
					if (xlsxMerges.length) { ws['!merges'] = xlsxMerges; }
				}
				var hiddenRows = (typeof officeGridHiddenRowsOf == 'function') ? officeGridHiddenRowsOf(sheet) : ((sheet && Array.isArray(sheet.hiddenRows)) ? sheet.hiddenRows : []);
				if (hiddenRows.length) {
					var xlsxRows = [];
					hiddenRows.forEach(function(hr) {
						var rn = Math.trunc(Number(hr));
						if (!isFinite(rn) || rn < 0 || rn > 49999) { return; }
						xlsxRows[rn] = { hidden: true };
						written = true;
						if (rn > maxR) { maxR = rn; }
					});
					if (xlsxRows.length) { ws['!rows'] = xlsxRows; }
				}
				var hiddenCols = (typeof officeGridHiddenColsOf == 'function') ? officeGridHiddenColsOf(sheet) : ((sheet && Array.isArray(sheet.hiddenCols)) ? sheet.hiddenCols : []);
				if (hiddenCols.length) {
					var xlsxCols = [];
					hiddenCols.forEach(function(hc) {
						var cn = Math.trunc(Number(hc));
						if (!isFinite(cn) || cn < 0 || cn > 499) { return; }
						xlsxCols[cn] = { hidden: true };
						written = true;
						if (cn > maxC) { maxC = cn; }
					});
					if (xlsxCols.length) { ws['!cols'] = xlsxCols; }
				}
				var modelWidths = (sheet && Array.isArray(sheet.colWidths)) ? sheet.colWidths : null;
				if (modelWidths && modelWidths.length) {
					var widthsXlsx = (ws['!cols'] && ws['!cols'].slice()) || [];
					modelWidths.forEach(function(wpx, index) {
						if (wpx === null || wpx === undefined) { return; }
						var px = Math.trunc(Number(wpx));
						if (!isFinite(px) || px < 28 || px > 500 || index > 499) { return; }
						if (!widthsXlsx[index] || typeof widthsXlsx[index] !== 'object') { widthsXlsx[index] = {}; }
						widthsXlsx[index].wch = Math.max(1, Math.round((px - 5) / 7 * 100) / 100);
						if (index > maxC) { maxC = index; }
					});
					if (widthsXlsx.length) { ws['!cols'] = widthsXlsx; }
				}
				ws['!ref'] = written
					? XLSX.utils.encode_range({ s: { r: 0, c: 0 }, e: { r: maxR, c: maxC } })
					: 'A1';
				XLSX.utils.book_append_sheet(wb, ws, officeSheetXlsxLegalName(sheet && sheet.name, sheetIndex, usedNames));
			});
			var usedNamesCount = Object.keys(usedNames).length;
			if (model.date1904 === true) {
				wb.Workbook = wb.Workbook || {};
				wb.Workbook.WBProps = wb.Workbook.WBProps || {};
				wb.Workbook.WBProps.date1904 = true;
			}
			if (model.activeSheet !== undefined) {
				var activeOut = parseInt(model.activeSheet, 10);
				if (isFinite(activeOut) && activeOut >= 0 && activeOut < usedNamesCount) {
					wb.Workbook = wb.Workbook || {};
					wb.Workbook.Views = [ { ActiveTab: activeOut } ];
				}
			}
			if (model.names && typeof model.names === 'object' && !Array.isArray(model.names)) {
				var defsOut = [];
				Object.keys(model.names).slice(0, 100).forEach(function(defName) {
					if (!/^[A-Za-z_\\][A-Za-z0-9_.]{0,63}$/.test(defName)) { return; }
					var defRef = model.names[defName];
					if (typeof defRef !== 'string' || !defRef || defRef.length > 1024) { return; }
					defsOut.push({ Name: defName, Ref: defRef });
				});
				if (defsOut.length) {
					wb.Workbook = wb.Workbook || {};
					wb.Workbook.Names = defsOut;
				}
			}
			var buf = XLSX.write(wb, { type: 'array', bookType: 'xlsx' });
			done(buf, officeSheetXlsxFilename(state.title || ''));
		}
		catch (e) {
			officeStatus(jawnosT('The document could not be exported.'), true);
			done(null, null);
		}
	}, function() {
		officeStatus(jawnosT('The spreadsheet preview library did not load.'), true);
		done(null, null);
	});
}

// Rebuild the Variables panel chips from officeSheetVariables (06_grid.js).
// Each chip inserts its token ('$self->name;') via officeGridInsertVariable.
function officeSheetVariablesPopulate() {
	var panel = officePick('.office_sheet_variables_panel').first();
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

// A fresh blank workbook: one sheet, one empty cell. New (and a plain open
// that left off on the Spreadsheet) creates it through the document route
// and opens it with officeSheetBlankOpen below.
function officeSheetBlankModel() {
	return { schema: 1, sheets: [ { name: 'Sheet 1', rows: [ [''] ] } ] };
}

// The sheet print document: the used range as a ruled table (merged ranges
// keep their spans), sized from the sheet's column widths.
function officeSheetPrintHtml() {
	var state = officeSheetEdit;
	if (!state || !state.model) { return null; }
	if (state.editing && typeof officeGridCommitActive == 'function') { officeGridCommitActive(); }
	state = officeSheetEdit;
	if (!state || !state.model) { return null; }
	var sheet = (typeof officeGridActiveSheet == 'function')
		? officeGridActiveSheet()
		: (state.model.sheets && state.model.sheets[state.activeSheet || 0]);
	if (!sheet || !Array.isArray(sheet.rows)) { return null; }
	var esc = (typeof officeDocxEscapeXmlText == 'function')
		? officeDocxEscapeXmlText
		: function(t) { return String(t || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;'); };
	var merges = Array.isArray(sheet.merges) ? sheet.merges : [];
	var anchorByKey = {};
	var slaveKeys = {};
	merges.forEach(function(m) {
		if (!m) { return; }
		anchorByKey[m.r1 + ',' + m.c1] = m;
		for (var mr = m.r1; mr <= m.r2; mr++) {
			for (var mc = m.c1; mc <= m.c2; mc++) {
				if (!(mr === m.r1 && mc === m.c1)) { slaveKeys[mr + ',' + mc] = true; }
			}
		}
	});
	var maxR = -1;
	var maxC = -1;
	sheet.rows.forEach(function(row, r) {
		if (!Array.isArray(row)) { return; }
		row.forEach(function(cell, c) {
			var empty = cell === '' || cell === null || cell === undefined ||
				(cell && typeof cell === 'object' && !Array.isArray(cell) && !cell.f && (cell.v === '' || cell.v === null || cell.v === undefined) && !cell.style);
			if (!empty) {
				maxR = Math.max(maxR, r);
				maxC = Math.max(maxC, c);
			}
		});
	});
	merges.forEach(function(m) {
		maxR = Math.max(maxR, m.r2);
		maxC = Math.max(maxC, m.c2);
	});
	var style = '<style>' +
		'@page { margin: 10mm; size: A4 ' + (maxC >= 8 ? 'landscape' : 'portrait') + '; }' +
		'body { font-family: system-ui, sans-serif; font-size: 10pt; margin: 0; }' +
		'table { border-collapse: collapse; }' +
		'td, th { border: 1px solid #999; padding: 2px 5px; vertical-align: top; }' +
		'</style>';
	if (maxR < 0) {
		return '<!DOCTYPE html><html><head><meta charset="utf-8">' + style + '</head><body><p>This sheet is empty.</p></body></html>';
	}
	var cols = '';
	for (var cc0 = 0; cc0 <= maxC; cc0++) {
		var wpx = (Array.isArray(sheet.colWidths) && Number(sheet.colWidths[cc0])) || 112;
		cols += '<col style="width:' + Math.round(wpx * 0.75) + 'pt">';
	}
	var rowsHtml = '';
	for (var r2 = 0; r2 <= maxR; r2++) {
		rowsHtml += '<tr>';
		for (var c2 = 0; c2 <= maxC; c2++) {
			var key = r2 + ',' + c2;
			if (slaveKeys[key]) { continue; }
			var raw = (sheet.rows[r2] && Array.isArray(sheet.rows[r2])) ? sheet.rows[r2][c2] : '';
			var text = (typeof officeGridDisplayText == 'function')
				? officeGridDisplayText(raw, r2, c2)
				: String((raw && typeof raw === 'object') ? (raw.v === undefined ? '' : raw.v) : (raw || ''));
			var mStamp = anchorByKey[key];
			var spanAttrs = '';
			if (mStamp) {
				var rowSpan = mStamp.r2 - mStamp.r1 + 1;
				var colSpan = mStamp.c2 - mStamp.c1 + 1;
				if (rowSpan > 1) { spanAttrs += ' rowspan="' + rowSpan + '"'; }
				if (colSpan > 1) { spanAttrs += ' colspan="' + colSpan + '"'; }
			}
			rowsHtml += '<td' + spanAttrs + '>' + esc(text) + '</td>';
		}
		rowsHtml += '</tr>';
	}
	return '<!DOCTYPE html><html><head><meta charset="utf-8">' + style + '</head><body>' +
		'<table><colgroup>' + cols + '</colgroup>' + rowsHtml + '</table></body></html>';
}

function officeSheetPrint() {
	var html = officeSheetPrintHtml();
	if (!html) {
		officeStatus(jawnosT('There is no sheet to print yet.'), true);
		return;
	}
	if (typeof officePrintHtml == 'function') { officePrintHtml(html); }
}

// Open a house spreadsheet with no loose file behind it: the grid shell the
// file preview builds (tabs bar + mount), minus the file-only Preview mode.
// Save/Recalculate/Variables/Export XLSX/Attach to email work as there.
function officeSheetBlankOpen(uuid, onDone) {
	var w = officeWindowBind();
	var done = (typeof onDone == 'function') ? onDone : function() {};
	if (typeof officeGridClose == 'function') { officeGridClose(); }
	if (typeof officeWriterClose == 'function') { officeWriterClose(); }
	if (typeof officeSlidesClose == 'function') { officeSlidesClose(); }
	officeSheetDocument = '';
	officeSheetMode = 'edit';
	var body = officePreviewBody(w);
	body.empty();
	var tabs = $('<div class="office_sheet_tabs office_grid_mode"></div>');
	var saveButton = $('<button class="hover office_sheet_save"></button>')
		.text(jawnosT('Save'))
		.attr('hint', jawnosT('Save'))
		.prop('disabled', true)
		.on('click', function() { if (typeof officeGridSave == 'function') { officeGridSave(true); } })
		.appendTo(tabs);
	var recalculateButton = $('<button class="hover office_sheet_recalculate"></button>')
		.text(jawnosT('Recalculate'))
		.attr('hint', jawnosT('Recalculate'))
		.prop('disabled', true)
		.on('click', function() {
			if (typeof officeGridCommitActive == 'function') { officeGridCommitActive(); }
			if (typeof officeGridRecalculate == 'function') { officeGridRecalculate(); }
		})
		.appendTo(tabs);
	var variablesButton = $('<button class="hover office_sheet_variables"></button>')
		.text(jawnosT('Variables'))
		.attr('hint', jawnosT('Variables'))
		.prop('disabled', true)
		.appendTo(tabs);
	var commentsButton = $('<button class="hover office_sheet_comments"></button>')
		.text(jawnosT('Comments'))
		.attr('hint', jawnosT('Comments'))
		.prop('disabled', true)
		.appendTo(tabs);
	var reloadButton = $('<button class="hover office_sheet_reload"></button>')
		.text(jawnosT('Reload'))
		.attr('hint', jawnosT('Reload'))
		.hide()
		.on('click', function() { if (typeof officeGridReload == 'function') { officeGridReload(); } })
		.appendTo(tabs);
	var xlsxExportButton = $('<button class="hover office_sheet_export_xlsx"></button>')
		.text(jawnosT('Export XLSX'))
		.attr('hint', jawnosT('Export XLSX'))
		.prop('disabled', true)
		.appendTo(tabs);
	var xlsxAttachButton = $('<button class="hover office_sheet_attach_email"></button>')
		.text(jawnosT('Attach to email'))
		.attr('hint', jawnosT('Attach to email'))
		.prop('disabled', true)
		.appendTo(tabs);
	var printButton = $('<button class="hover office_sheet_print"></button>')
		.text(jawnosT('Print'))
		.attr('hint', jawnosT('Print'))
		.prop('disabled', true)
		.on('click', function() { officeSheetPrint(); })
		.appendTo(tabs);
	var variablesPanel = $('<div class="office_sheet_variables_panel"></div>').hide().appendTo(tabs);
	var commentsPanel = $('<div class="office_sheet_comments_panel office_sheet_variables_panel"></div>').hide().appendTo(tabs);
	variablesButton.on('mousedown', function(e) { e.preventDefault(); });
	variablesButton.on('click', function() {
		if (!officeSheetEdit) { return; }
		if (variablesPanel.is(':visible')) { variablesPanel.hide(); return; }
		officeSheetVariablesPopulate();
		variablesPanel.show();
		var loadedFor = (typeof officeSheetVariablesUuid !== 'undefined') ? officeSheetVariablesUuid : '';
		if (loadedFor !== officeSheetEdit.uuid && typeof officeGridFetchVariables == 'function') {
			officeGridFetchVariables(officeSheetEdit.uuid);
		}
	});
	commentsButton.on('click', function() {
		if (!officeSheetEdit) { return; }
		if (commentsPanel.is(':visible')) { commentsPanel.hide(); return; }
		if (typeof officeGridCommentsPopulate == 'function') { officeGridCommentsPopulate(); }
		commentsPanel.show();
	});
	var setButtons = function(enabled) {
		saveButton.prop('disabled', !enabled);
		recalculateButton.prop('disabled', !enabled);
		variablesButton.prop('disabled', !enabled);
		commentsButton.prop('disabled', !enabled);
		xlsxExportButton.prop('disabled', !enabled);
		xlsxAttachButton.prop('disabled', !enabled);
		printButton.prop('disabled', !enabled);
	};
	xlsxExportButton.on('click', function() {
		if (!officeSheetDocument) { return; }
		setButtons(false);
		officeSheetBuildXlsxBytes(function(buf, filename) {
			setButtons(true);
			if (!buf) { return; }
			var blob = new Blob([buf], { type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' });
			var link = document.createElement('a');
			link.href = URL.createObjectURL(blob);
			link.download = filename || 'spreadsheet.xlsx';
			document.body.appendChild(link);
			link.click();
			link.remove();
			setTimeout(function() { URL.revokeObjectURL(link.href); }, 0);
			var exportText = jawnosT('Exported XLSX.');
			if (officeSheetXlsxStyledCells > 0) { exportText += ' ' + jawnosT('Styles stay in the Office document, not the XLSX file.'); }
			if (officeSheetXlsxObjectsStayed > 0) { exportText += ' ' + jawnosT('Charts and pivot tables stay in the Office document, not the XLSX file.'); }
			officeStatus(exportText);
		});
	});
	xlsxAttachButton.on('click', function() {
		if (!officeSheetDocument) { return; }
		setButtons(false);
		officeSheetBuildXlsxBytes(function(buf, filename) {
			if (!buf) { setButtons(true); return; }
			var blobFile = null;
			try {
				blobFile = new File([buf], filename || 'spreadsheet.xlsx', { type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' });
			}
			catch (e) {
				setButtons(true);
				officeStatus(jawnosT('The workbook could not be attached to an email.'), true);
				return;
			}
			var form = new FormData();
			form.append('blob', blobFile);
			form.append('app', 'office_app');
			form.append('timestamp', String(Date.now()));
			form.append('type', 'sheet');
			$.ajax({
				url: '/manager/upload_file',
				type: 'POST',
				data: form,
				dataType: 'json',
				processData: false,
				contentType: false,
				success: function(response) {
					var fileUuid = '';
					try {
						var entries = (response && response.file) ? JSON.parse(response.file) : [];
						if (Array.isArray(entries) && entries.length && entries[0]) { fileUuid = entries[0].uuid || ''; }
						else if (entries && entries.uuid) { fileUuid = entries.uuid; }
					}
					catch (e) { fileUuid = ''; }
					if (!fileUuid) {
						setButtons(true);
						officeStatus((response && response.error) || jawnosT('The workbook could not be attached to an email.'), true);
						return;
					}
					var email = '';
					try { email = localStorage.getItem('mail_email') || ''; }
					catch (e) { email = ''; }
					$.ajax({
						url: '/manager/office_app/email_compose',
						type: 'GET',
						dataType: 'json',
						data: { appt_uuid: response.uuid, file_uuid: fileUuid, doc_uuid: officeSheetDocument, email: email },
						success: function(composeResponse) {
							setButtons(true);
							if (officeSheetXlsxStyledCells > 0) {
								officeStatus(jawnosT('Styles stay in the Office document, not the XLSX file.'));
							}
							if (typeof windowDrawerOpener == 'function' && composeResponse && composeResponse.html) {
								windowDrawerOpener('office_app', composeResponse.html);
							}
							else {
								officeStatus((composeResponse && composeResponse.error) || jawnosT('The email could not be composed.'), true);
							}
						},
						error: function(xhr) {
							setButtons(true);
							officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The email could not be composed.'), true);
						}
					});
				},
				error: function(xhr) {
					setButtons(true);
					officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The workbook could not be attached to an email.'), true);
				}
			});
		});
	});
	var mount = $('<div id="office_grid_mount"></div>');
	body.append(tabs).append(mount);
	if (typeof officeGridLoadDocument != 'function') {
		officeStatus(jawnosT('The saved sheet could not be loaded.'), true);
		done(false);
		return;
	}
	officeGridLoadDocument(uuid, function(ok) {
		if (!ok) { done(false); return; }
		setButtons(true);
		if (officeSheetEdit && officeSheetEdit.conflict) { reloadButton.show(); }
		if (typeof officeSetHouseSelection == 'function') {
			officeSetHouseSelection('sheet', officeSheetEdit ? officeSheetEdit.title : '');
		}
		if (typeof officeGridRender == 'function') { officeGridRender(); }
		else { officeStatus(jawnosT('The spreadsheet grid could not be drawn.'), true); }
		done(true);
	});
}

function officeSheetPreview(file, win) {
	var w = officeWindowBind(win);
	officeSheetDocument = '';
	officeSheetMode = 'preview';
	if (typeof officeGridClose == 'function') { officeGridClose(); }
	officeEnsureSheet(function() {
		officeFetch(file, function(buffer) {
			officeWindowBind(w);
			try {
				var workbook = XLSX.read(new Uint8Array(buffer), { type: 'array', cellDates: false });
				var names = workbook.SheetNames || [];
				if (!names.length) {
					officeStatus(jawnosT('This workbook has no sheets.'), true, w);
					return;
				}
				var tabs = $('<div class="office_sheet_tabs"></div>');
				var scroll = $('<div class="office_sheet_scroll"></div>');
				var holder = $('<div></div>');
				var currentSheet = names[0];
				var show = function(name) {
					officeWindowBind(w);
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
				var commentsButton = $('<button class="hover office_sheet_comments"></button>')
					.text(jawnosT('Comments'))
					.attr('hint', jawnosT('Comments'))
					.prop('disabled', true)
					.appendTo(tabs);
				var reloadButton = $('<button class="hover office_sheet_reload"></button>')
					.text(jawnosT('Reload'))
					.hide()
					.appendTo(tabs);
				var xlsxExportButton = $('<button class="hover office_sheet_export_xlsx"></button>')
					.text(jawnosT('Export XLSX'))
					.prop('disabled', true)
					.appendTo(tabs);
				var xlsxAttachButton = $('<button class="hover office_sheet_attach_email"></button>')
					.text(jawnosT('Attach to email'))
					.prop('disabled', true)
					.appendTo(tabs);
				var printButton = $('<button class="hover office_sheet_print"></button>')
					.text(jawnosT('Print'))
					.attr('hint', jawnosT('Print'))
					.prop('disabled', true)
					.on('click', function() { officeSheetPrint(); })
					.appendTo(tabs);
				var setXlsxButtonsEnabled = function(enabled) {
					xlsxExportButton.prop('disabled', !enabled);
					xlsxAttachButton.prop('disabled', !enabled);
					printButton.prop('disabled', !enabled);
				};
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
						if (ok) { editButton.prop('disabled', false); setXlsxButtonsEnabled(true); enterEdit(); }
					});
				});
				var variablesPanel = $('<div class="office_sheet_variables_panel"></div>')
					.hide()
					.appendTo(tabs);
				var commentsPanel = $('<div class="office_sheet_comments_panel office_sheet_variables_panel"></div>')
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
				commentsButton.on('click', function() {
					if (!officeSheetEdit) { return; }
					if (commentsPanel.is(':visible')) { commentsPanel.hide(); return; }
					if (typeof officeGridCommentsPopulate == 'function') { officeGridCommentsPopulate(); }
					commentsPanel.show();
				});
				var renderPreview = function() {
					officeWindowBind(w);
					officeSheetMode = 'preview';
					tabs.removeClass('office_grid_mode');
					previewButton.addClass('active');
					editButton.removeClass('active');
					editButton.prop('disabled', !officeSheetEdit);
					saveButton.prop('disabled', true);
					recalculateButton.prop('disabled', true);
					variablesButton.prop('disabled', true);
					commentsButton.prop('disabled', true);
					setXlsxButtonsEnabled(!!officeSheetEdit);
					variablesPanel.hide();
					commentsPanel.hide();
					if (officeSheetEdit && officeSheetEdit.conflict) { reloadButton.show(); } else { reloadButton.hide(); }
					officePreviewBody().empty().append(tabs).append(scroll);
					show(currentSheet);
				};
				var renderEdit = function() {
					officeWindowBind(w);
					if (!officeSheetEdit) { return; }
					officeSheetMode = 'edit';
					tabs.addClass('office_grid_mode');
					editButton.addClass('active').prop('disabled', false);
					previewButton.removeClass('active');
					saveButton.prop('disabled', false);
					recalculateButton.prop('disabled', false);
					variablesButton.prop('disabled', false);
					commentsButton.prop('disabled', false);
					setXlsxButtonsEnabled(true);
					if (officeSheetEdit.conflict) { reloadButton.show(); } else { reloadButton.hide(); }
					var mount = $('<div id="office_grid_mount"></div>');
					officePreviewBody().empty().append(tabs).append(mount);
					if (typeof officeGridRender == 'function') { officeGridRender(); }
					else { officeStatus(jawnosT('The spreadsheet grid could not be drawn.'), true); }
				};
				var enterEdit = function() {
					officeWindowBind(w);
					officeSheetMode = 'edit';
					tabs.addClass('office_grid_mode');
					editButton.addClass('active').prop('disabled', false);
					previewButton.removeClass('active');
					saveButton.prop('disabled', false);
					recalculateButton.prop('disabled', false);
					setXlsxButtonsEnabled(true);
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
				xlsxExportButton.on('click', function() {
					if (!officeSheetDocument) { return; }
					setXlsxButtonsEnabled(false);
					officeSheetBuildXlsxBytes(function(buf, filename) {
						if (!buf) {
							setXlsxButtonsEnabled(true);
							return;
						}
						var blob = new Blob([buf], { type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' });
						var link = document.createElement('a');
						link.href = URL.createObjectURL(blob);
						link.download = filename || 'spreadsheet.xlsx';
						document.body.appendChild(link);
						link.click();
						link.remove();
						setTimeout(function() { URL.revokeObjectURL(link.href); }, 0);
						var exportText = jawnosT('Exported XLSX.');
						if (officeSheetXlsxStyledCells > 0) { exportText += ' ' + jawnosT('Styles stay in the Office document, not the XLSX file.'); }
			if (officeSheetXlsxObjectsStayed > 0) { exportText += ' ' + jawnosT('Charts and pivot tables stay in the Office document, not the XLSX file.'); }
						officeStatus(exportText);
						setXlsxButtonsEnabled(true);
					});
				});
				xlsxAttachButton.on('click', function() {
					if (!officeSheetDocument) { return; }
					setXlsxButtonsEnabled(false);
					officeSheetBuildXlsxBytes(function(buf, filename) {
						if (!buf) {
							setXlsxButtonsEnabled(true);
							return;
						}
						var mime = 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
						var blobFile = null;
						try {
							blobFile = new File([buf], filename || 'spreadsheet.xlsx', { type: mime });
						}
						catch (e) {
							officeStatus(jawnosT('The workbook could not be attached to an email.'), true);
							setXlsxButtonsEnabled(true);
							return;
						}
						var form = new FormData();
						form.append('blob', blobFile);
						form.append('app', 'office_app');
						form.append('timestamp', String(Date.now()));
						form.append('type', 'sheet');
						$.ajax({
							url: '/manager/upload_file',
							type: 'POST',
							data: form,
							dataType: 'json',
							processData: false,
							contentType: false,
							success: function(response) {
								var fileUuid = '';
								try {
									var entries = (response && response.file) ? JSON.parse(response.file) : [];
									if (Array.isArray(entries) && entries.length && entries[0]) { fileUuid = entries[0].uuid || ''; }
									else if (entries && entries.uuid) { fileUuid = entries.uuid; }
								}
								catch (e) { fileUuid = ''; }
								if (!fileUuid) {
									officeStatus((response && response.error) || jawnosT('The workbook could not be attached to an email.'), true);
									setXlsxButtonsEnabled(true);
									return;
								}
								var email = '';
								try { email = localStorage.getItem('mail_email') || ''; }
								catch (e) { email = ''; }
								$.ajax({
									url: '/manager/office_app/email_compose',
									type: 'GET',
									dataType: 'json',
									data: {
										appt_uuid: response.uuid,
										file_uuid: fileUuid,
										doc_uuid: officeSheetDocument,
										email: email
									},
									success: function(composeResponse) {
										setXlsxButtonsEnabled(true);
										if (officeSheetXlsxStyledCells > 0) {
											officeStatus(jawnosT('Styles stay in the Office document, not the XLSX file.'));
										}
										if (typeof windowDrawerOpener == 'function' && composeResponse && composeResponse.html) {
											windowDrawerOpener('office_app', composeResponse.html);
										}
										else {
											officeStatus((composeResponse && composeResponse.error) || jawnosT('The email could not be composed.'), true);
										}
									},
									error: function(xhr) {
										setXlsxButtonsEnabled(true);
										officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The email could not be composed.'), true);
									}
								});
							},
							error: function(xhr) {
								setXlsxButtonsEnabled(true);
								officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The workbook could not be attached to an email.'), true);
							}
						});
					});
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
					var diskButton = $('<button class="hover office_sheet_export_disk"></button>')
						.text(jawnosT('Save to Office folder'))
						.attr('hint', jawnosT('Save to Office folder'))
						.prop('disabled', true)
						.on('click', function() {
							if (officeSheetEdit && officeSheetEdit.dirty && !officeSheetEdit.conflict && typeof officeGridSave == 'function') {
								officeGridSave(true, function() { officeSheetExport(format, true); });
							}
							else { officeSheetExport(format, true); }
						})
						.appendTo(tabs);
					$('<button class="hover office_sheet_import"></button>')
						.text(format === 'tsv' ? jawnosT('Import TSV') : jawnosT('Import CSV'))
						.on('click', function() {
							officeSheetImport(file, format, function(result) {
								if (result) {
									exportButton.prop('disabled', false);
									diskButton.prop('disabled', false);
									setXlsxButtonsEnabled(true);
									editButton.prop('disabled', false);
									if (typeof officeGridLoadDocument == 'function' && result.uuid) {
										officeGridLoadDocument(result.uuid, function(ok) {
											if (ok) { exportButton.prop('disabled', false); diskButton.prop('disabled', false); setXlsxButtonsEnabled(true); editButton.prop('disabled', false); enterEdit(); }
										});
									}
								}
							});
						})
						.appendTo(tabs);
				}
				var xlsxFileExt = ((String(file || '').match(/\.([A-Za-z0-9]+)$/) || [])[1] || '').toLowerCase();
				if (xlsxFileExt === 'xlsx' || xlsxFileExt === 'xls') {
					var importXlsx = function() {
						if (typeof officeRemoteReadOnly == 'function' && officeRemoteReadOnly()) { return; }
						var handleBuilt = function(built) {
						if (!built || !built.model) { return; }
						var modelJson = '';
						try {
							modelJson = JSON.stringify(built.model);
						}
						catch (e) {
							officeStatus(jawnosT('The workbook could not be imported.'), true);
							return;
						}
						if (new Blob([modelJson]).size > 8 * 1024 * 1024) {
							officeStatus(jawnosT('That workbook is over the import size limits.'), true);
							return;
						}
						var base = String(file || '').split(/[\\/]/).pop() || '';
						base = base.replace(/\.[^.]*$/, '');
						if (!base) { base = 'spreadsheet'; }
						$.ajax({
							url: '/manager/office_app/document',
							type: 'POST',
							dataType: 'json',
							data: {
								uuid: '',
								kind: 'sheet',
								title: base,
								model: modelJson,
								summary: 'imported ' + base,
								source: 'import'
							},
						success: function(response) {
							officeWindowBind(w);
							if (!response || response.status !== 'ok') {
									officeStatus((response && response.error) || jawnosT('The workbook could not be imported.'), true);
									return;
								}
								officeSheetDocument = response.uuid || '';
								setXlsxButtonsEnabled(true);
								editButton.prop('disabled', false);
								if (typeof officeGridLoadDocument != 'function' || !officeSheetDocument) {
									officeStatus(jawnosT('The saved sheet could not be loaded.'), true);
									return;
								}
								officeGridLoadDocument(officeSheetDocument, function(ok) {
									if (!ok) { return; }
									if (exportButton) { exportButton.prop('disabled', false); }
									setXlsxButtonsEnabled(true);
									editButton.prop('disabled', false);
									enterEdit();
									var dropped = built.dropped || {};
									var parts = [];
									if (dropped.merges) { parts.push(dropped.merges + ' ' + jawnosT('merged ranges')); }
									if (dropped.hiddenSheets) { parts.push(dropped.hiddenSheets + ' ' + jawnosT('hidden sheets')); }
									if (dropped.demoted) { parts.push(dropped.demoted + ' ' + jawnosT('formulas kept as values')); }
									if (dropped.errors) { parts.push(dropped.errors + ' ' + jawnosT('errors kept as text')); }
									if (dropped.styles) { parts.push(dropped.styles + ' ' + jawnosT('styles')); }
									if (dropped.links) { parts.push(dropped.links + ' ' + jawnosT('links')); }
									if (dropped.charts) { parts.push(dropped.charts + ' ' + jawnosT('charts (placeholders only)')); }
									if (dropped.pivots) { parts.push(dropped.pivots + ' ' + jawnosT('pivot tables kept as values')); }
									var importText = jawnosT('Imported into Office as a house document.');
									if (parts.length) {
										importText += ' ' + jawnosT('Some features were dropped:') + ' ' + parts.join(', ') + '.';
									}
									if (dropped.cfRules) { importText += ' ' + dropped.cfRules + ' ' + jawnosT('conditional formatting rules kept as sheet metadata') + '.'; }
									if (dropped.dvRanges) { importText += ' ' + dropped.dvRanges + ' ' + jawnosT('data validation ranges kept as sheet metadata') + '.'; }
									officeStatus(importText);
								});
							},
						error: function(xhr) {
							officeWindowBind(w);
							officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The workbook could not be imported.'), true);
							}
						});
						};
						var parseInPage = function() {
							var xlsxWorkbook = null;
							try {
								xlsxWorkbook = XLSX.read(new Uint8Array(buffer), { type: 'array', cellDates: false, cellNF: true, cellStyles: true });
							}
							catch (e) {
								officeStatus(jawnosT('The workbook could not be imported.'), true);
								return;
							}
							handleBuilt(officeSheetXlsxModel(xlsxWorkbook, buffer));
						};
						if (typeof officeParseWithWorker == 'function') {
							officeParseWithWorker('xlsx', buffer, {}, function(result) {
								if (result && result.fallback) { parseInPage(); return; }
								if (result && result.error) {
									officeStatus(jawnosT('The workbook could not be imported.'), true);
									return;
								}
								handleBuilt(result);
							});
							return;
						}
						parseInPage();
					};
					$('<button class="hover office_sheet_import_xlsx"></button>')
						.text(jawnosT('Import XLSX'))
						.on('click', function() { importXlsx(); })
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


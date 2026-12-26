// --- the spreadsheet grid: edit a house sheet document in place -------------
// The model is the server's {schema:1, sheets:[{name, rows:[[cell]]}]} with
// the rows kept as the live arrays the document arrived in. Only the cells
// near the scroll position are in the DOM: officeGridWindow picks that slice
// and officeGridRenderPanes draws it (with overscan). Saves are version-
// checked and single-flight: edits mark the state dirty, an autosave follows
// a couple of seconds later, and a 409 keeps the local copy as a conflict
// (nothing is overwritten) until Reload fetches the saved version again.
// officeSheetDocument is owned by 04_sheet.js; this part may assign it.

// officeSheetEdit and the grid's scratch state (frame, pending callbacks,
// clipboard, variables, context menu, drag) are per window accessors from
// office.js: each Office window owns its own grid editor and its save state.
var officeGridRowH = 32;
var officeGridColW = 112;
var officeGridGutterW = 48;
var officeGridHeaderH = 24;

function officeGridClampInt(value, min, max, fallback) {
	var n = Math.round(Number(value));
	if (!isFinite(n)) { return fallback; }
	if (n < min) { return min; }
	if (n > max) { return max; }
	return n;
}

function officeGridColWidthsFloor(sheet) {
	if (!sheet || !Array.isArray(sheet.colWidths)) { return 0; }
	for (var i = sheet.colWidths.length - 1; i >= 0; i--) {
		if (sheet.colWidths[i] !== null && sheet.colWidths[i] !== undefined) { return i + 1; }
	}
	return 0;
}

// Hidden rows/columns (sheet.hiddenRows / sheet.hiddenCols) keep their real
// indexes in the model but collapse to nothing in the layout: a hidden column
// carries a zero width in the prefix and rows count only visible ones before
// them. The server shape-checks the same bounded integer lists.
function officeGridHiddenRowsOf(sheet) {
	if (!sheet || !Array.isArray(sheet.hiddenRows)) { return []; }
	return sheet.hiddenRows;
}

function officeGridHiddenColsOf(sheet) {
	if (!sheet || !Array.isArray(sheet.hiddenCols)) { return []; }
	return sheet.hiddenCols;
}

function officeGridIndexHidden(list, index) {
	if (!list || !list.length) { return false; }
	for (var i = 0; i < list.length; i++) {
		if (list[i] === index) { return true; }
		if (list[i] > index) { return false; }
	}
	return false;
}

function officeGridRowHidden(sheet, r) {
	return officeGridIndexHidden(officeGridHiddenRowsOf(sheet), r);
}

function officeGridColHidden(sheet, c) {
	return officeGridIndexHidden(officeGridHiddenColsOf(sheet), c);
}

function officeGridSanitizeHidden(sheet, key, maxIndex, cap) {
	if (!sheet || typeof sheet !== 'object') { return []; }
	var list = sheet[key];
	if (!Array.isArray(list)) {
		if (key in sheet) { delete sheet[key]; }
		return [];
	}
	var seen = {};
	var clean = [];
	for (var i = 0; i < list.length && clean.length < cap; i++) {
		var n = Math.trunc(Number(list[i]));
		if (!isFinite(n) || n < 0 || n > maxIndex) { continue; }
		if (seen[n]) { continue; }
		seen[n] = true;
		clean.push(n);
	}
	clean.sort(function(a, b) { return a - b; });
	if (clean.length) { sheet[key] = clean; }
	else if (key in sheet) { delete sheet[key]; }
	return clean;
}

function officeGridSanitizeHiddenRows(sheet) {
	return officeGridSanitizeHidden(sheet, 'hiddenRows', 49999, 5000);
}

function officeGridSanitizeHiddenCols(sheet) {
	return officeGridSanitizeHidden(sheet, 'hiddenCols', 499, 500);
}

// How many visible rows come before sheet row r.
function officeGridVisibleRowsBefore(sheet, r) {
	var hidden = officeGridHiddenRowsOf(sheet);
	var count = 0;
	for (var i = 0; i < hidden.length; i++) {
		if (hidden[i] < r) { count++; }
		else { break; }
	}
	return Math.max(0, r - count);
}

function officeGridRowTop(sheet, r) {
	return officeGridVisibleRowsBefore(sheet, r) * officeGridRowH;
}

// The pixel height a range of rows [r1, r2) spans once hidden rows collapse.
function officeGridRowSpan(sheet, r1, r2) {
	if (r2 <= r1) { return 0; }
	return Math.max(0, officeGridVisibleRowsBefore(sheet, r2) - officeGridVisibleRowsBefore(sheet, r1)) * officeGridRowH;
}

function officeGridVisibleRowCount(sheet, rowCount) {
	var count = Math.max(0, Math.floor(Number(rowCount) || 0));
	var hidden = officeGridHiddenRowsOf(sheet);
	var seen = 0;
	for (var i = 0; i < hidden.length; i++) {
		if (hidden[i] >= 0 && hidden[i] < count) { seen++; }
		else if (hidden[i] >= count) { break; }
	}
	return Math.max(0, count - seen);
}

// The sheet row at a visible-row ordinal (0 is the first visible row).
function officeGridRowAtOrdinal(sheet, ordinal, rowCount) {
	var hidden = officeGridHiddenRowsOf(sheet);
	var limit = Math.max(1, Math.floor(Number(rowCount) || 0));
	var target = Math.max(0, Math.floor(Number(ordinal) || 0));
	var seen = 0;
	var hi = 0;
	var lastVisible = 0;
	for (var r = 0; r < limit; r++) {
		while (hi < hidden.length && hidden[hi] < r) { hi++; }
		if (hi < hidden.length && hidden[hi] === r) { continue; }
		lastVisible = r;
		if (seen === target) { return r; }
		seen++;
	}
	return lastVisible;
}

function officeGridColPrefix(sheet, colCount) {
	var count = 0;
	if (colCount === undefined || colCount === null) {
		count = Math.max(1, officeGridSheetWidth(sheet), officeGridColWidthsFloor(sheet));
		if (sheet && Array.isArray(sheet.merges)) {
			sheet.merges.forEach(function(m) {
				if (m && typeof m.c2 === 'number') { count = Math.max(count, Math.floor(m.c2) + 1); }
			});
		}
	}
	else {
		count = Math.max(0, Math.floor(Number(colCount) || 0));
	}
	var widths = [];
	var prefix = [0];
	var hiddenCols = officeGridHiddenColsOf(sheet);
	for (var c = 0; c < count; c++) {
		var w = 0;
		if (!officeGridIndexHidden(hiddenCols, c)) {
			var entry = (sheet && Array.isArray(sheet.colWidths)) ? sheet.colWidths[c] : null;
			w = (entry === null || entry === undefined) ? officeGridColW : officeGridClampInt(entry, 28, 500, officeGridColW);
		}
		widths.push(w);
		prefix.push(prefix[c] + w);
	}
	return { widths: widths, prefix: prefix, total: prefix[count] || 0 };
}

function officeGridResolvePrefix(sheet, colCount, prefixParam) {
	if (prefixParam && typeof prefixParam === 'object' && Array.isArray(prefixParam.prefix)) {
		var count = Math.max(0, Math.floor(Number(colCount) || 0));
		if (!count) { count = Math.max(0, prefixParam.prefix.length - 1); }
		if (Array.isArray(prefixParam.widths) && prefixParam.widths.length >= count) {
			var widths = [];
			var prefix = [0];
			for (var c = 0; c < count; c++) {
				var rawW = Number(prefixParam.widths[c]);
				var w = (isFinite(rawW) && rawW === 0) ? 0 : officeGridClampInt(prefixParam.widths[c], 28, 500, officeGridColW);
				widths.push(w);
				prefix.push(prefix[c] + w);
			}
			return { widths: widths, prefix: prefix, total: prefix[count] };
		}
		var derivedWidths = [];
		var derivedPrefix = [0];
		for (var d = 0; d < count; d++) {
			var from = (typeof prefixParam.prefix[d] === 'number' && isFinite(prefixParam.prefix[d])) ? prefixParam.prefix[d] : derivedPrefix[d];
			var to = (typeof prefixParam.prefix[d + 1] === 'number' && isFinite(prefixParam.prefix[d + 1])) ? prefixParam.prefix[d + 1] : from + officeGridColW;
			var rawD = to - from;
			var dw = (isFinite(rawD) && rawD === 0) ? 0 : officeGridClampInt(rawD, 28, 500, officeGridColW);
			derivedWidths.push(dw);
			derivedPrefix.push(derivedPrefix[d] + dw);
		}
		return { widths: derivedWidths, prefix: derivedPrefix, total: derivedPrefix[count] };
	}
	if (Array.isArray(prefixParam)) {
		return officeGridResolvePrefix(sheet, colCount, { prefix: prefixParam });
	}
	return officeGridColPrefix(sheet, colCount);
}

function officeGridPrefixWidthAt(resolved, c) {
	if (resolved && Array.isArray(resolved.widths) && c >= 0 && c < resolved.widths.length) { return resolved.widths[c]; }
	return officeGridColW;
}

function officeGridPrefixAt(resolved, idx) {
	if (!resolved || !Array.isArray(resolved.prefix) || !resolved.prefix.length) { return idx * officeGridColW; }
	if (idx < resolved.prefix.length) { return resolved.prefix[idx]; }
	var last = resolved.prefix.length - 1;
	return resolved.prefix[last] + (idx - last) * officeGridColW;
}

function officeGridSanitizeColWidths(sheet) {
	if (!sheet || typeof sheet !== 'object') { return null; }
	if (!Array.isArray(sheet.colWidths)) {
		if ('colWidths' in sheet) { delete sheet.colWidths; }
		return null;
	}
	var out = sheet.colWidths.slice(0, 500);
	for (var i = 0; i < out.length; i++) {
		if (out[i] === null || out[i] === undefined) { out[i] = null; }
		else {
			var n = Math.round(Number(out[i]));
			out[i] = isFinite(n) ? Math.max(28, Math.min(500, n)) : null;
		}
	}
	while (out.length && out[out.length - 1] === null) { out.pop(); }
	if (out.length) { sheet.colWidths = out; }
	else { delete sheet.colWidths; }
	return sheet.colWidths || null;
}

function officeGridStyleIsEmpty(style) {
	return !(style && typeof style === 'object' && !Array.isArray(style) && Object.keys(style).length > 0);
}

function officeGridCloneStyle(style) {
	if (!style || typeof style !== 'object' || Array.isArray(style)) { return null; }
	try { return JSON.parse(JSON.stringify(style)); }
	catch (e) {
		var out = {};
		Object.keys(style).forEach(function(key) { out[key] = style[key]; });
		return out;
	}
}

function officeGridSanitizeStyle(style) {
	if (!style || typeof style !== 'object' || Array.isArray(style)) { return null; }
	var out = {};
	if (style.b === true) { out.b = true; }
	if (style.i === true) { out.i = true; }
	if (style.u === true) { out.u = true; }
	if (style.strike === true) { out.strike = true; }
	if (typeof style.fill === 'string' && /^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/.test(style.fill)) { out.fill = style.fill; }
	if (typeof style.color === 'string' && /^#([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$/.test(style.color)) { out.color = style.color; }
	if (style.align === 'left' || style.align === 'center' || style.align === 'right') { out.align = style.align; }
	if (style.sz !== undefined && style.sz !== null && style.sz !== '') {
		var sz = Math.round(Number(style.sz));
		if (isFinite(sz)) { out.sz = Math.max(8, Math.min(20, sz)); }
	}
	return Object.keys(out).length ? out : null;
}

function officeGridFreezeOf(sheet) {
	if (!sheet || !sheet.freeze || typeof sheet.freeze !== 'object' || Array.isArray(sheet.freeze)) { return { rows: 0, cols: 0 }; }
	var rows = Math.round(Number(sheet.freeze.rows));
	var cols = Math.round(Number(sheet.freeze.cols));
	if (!isFinite(rows) || rows < 0) { rows = 0; }
	if (!isFinite(cols) || cols < 0) { cols = 0; }
	return { rows: Math.min(20, rows), cols: Math.min(20, cols) };
}

function officeGridSanitizeFreeze(sheet) {
	if (!sheet || typeof sheet !== 'object') { return { rows: 0, cols: 0 }; }
	var freeze = officeGridFreezeOf(sheet);
	if (freeze.rows || freeze.cols) { sheet.freeze = { rows: freeze.rows, cols: freeze.cols }; }
	else if ('freeze' in sheet) { delete sheet.freeze; }
	return freeze;
}

function officeGridMergesOverlap(a, b) {
	return a.r1 <= b.r2 && b.r1 <= a.r2 && a.c1 <= b.c2 && b.c1 <= a.c2;
}

function officeGridSanitizeMerges(sheet) {
	if (!sheet || typeof sheet !== 'object') { return []; }
	if (!Array.isArray(sheet.merges)) {
		if ('merges' in sheet) { delete sheet.merges; }
		return [];
	}
	var clean = [];
	for (var i = 0; i < sheet.merges.length; i++) {
		if (clean.length >= 256) { break; }
		var entry = sheet.merges[i];
		if (!entry || typeof entry !== 'object' || Array.isArray(entry)) { continue; }
		var r1 = Math.trunc(Number(entry.r1));
		var c1 = Math.trunc(Number(entry.c1));
		var r2 = Math.trunc(Number(entry.r2));
		var c2 = Math.trunc(Number(entry.c2));
		if (!isFinite(r1) || !isFinite(c1) || !isFinite(r2) || !isFinite(c2)) { continue; }
		if (r1 > r2) { var tr = r1; r1 = r2; r2 = tr; }
		if (c1 > c2) { var tc = c1; c1 = c2; c2 = tc; }
		if (r1 < 0 || c1 < 0 || r2 > 49999 || c2 > 499) { continue; }
		if (r1 === r2 && c1 === c2) { continue; }
		var candidate = { r1: r1, c1: c1, r2: r2, c2: c2 };
		var overlaps = false;
		for (var j = 0; j < clean.length; j++) {
			if (officeGridMergesOverlap(candidate, clean[j])) { overlaps = true; break; }
		}
		if (overlaps) { continue; }
		clean.push(candidate);
	}
	if (clean.length) { sheet.merges = clean; }
	else if ('merges' in sheet) { delete sheet.merges; }
	return clean;
}

// Cell comments live on the sheet as a bounded list of {r,c,text}; the grid
// marks the cell and the Comments panel lists them (context menu add/edit/
// remove). The server shape-checks the same fields.
function officeGridSanitizeComments(sheet) {
	if (!sheet || typeof sheet !== 'object') { return []; }
	if (!Array.isArray(sheet.comments)) {
		if ('comments' in sheet) { delete sheet.comments; }
		return [];
	}
	var clean = [];
	var seen = {};
	for (var i = 0; i < sheet.comments.length; i++) {
		if (clean.length >= 1000) { break; }
		var entry = sheet.comments[i];
		if (!entry || typeof entry !== 'object' || Array.isArray(entry)) { continue; }
		var r = Math.trunc(Number(entry.r));
		var c = Math.trunc(Number(entry.c));
		if (!isFinite(r) || !isFinite(c) || r < 0 || c < 0 || r > 49999 || c > 499) { continue; }
		if (typeof entry.text !== 'string' || !entry.text.trim()) { continue; }
		var key = r + ',' + c;
		if (seen[key] !== undefined) { clean[seen[key]] = { r: r, c: c, text: entry.text.slice(0, 2000) }; continue; }
		seen[key] = clean.length;
		clean.push({ r: r, c: c, text: entry.text.slice(0, 2000) });
	}
	if (clean.length) { sheet.comments = clean; }
	else if ('comments' in sheet) { delete sheet.comments; }
	return clean;
}

function officeGridCommentsOf(sheet) {
	if (!sheet || !Array.isArray(sheet.comments)) { return []; }
	return sheet.comments;
}

function officeGridCommentAt(sheet, r, c) {
	var list = officeGridCommentsOf(sheet);
	for (var i = 0; i < list.length; i++) {
		var entry = list[i];
		if (entry && entry.r === r && entry.c === c) { return String(entry.text || ''); }
	}
	return '';
}

function officeGridSanitizeLink(value) {
	var link = (typeof value === 'string') ? value.trim() : '';
	if (!link || link.length > 2048 || !/^(https?:|mailto:|#)/i.test(link)) { return ''; }
	return link;
}

function officeGridCellLinkAt(sheet, r, c) {
	var row = (sheet && Array.isArray(sheet.rows)) ? sheet.rows[r] : null;
	var cell = Array.isArray(row) ? row[c] : null;
	if (!cell || typeof cell !== 'object' || Array.isArray(cell)) { return ''; }
	return (typeof cell.link === 'string') ? officeGridSanitizeLink(cell.link) : '';
}

function officeGridLinkSet(r, c, value) {
	var state = officeSheetEdit;
	if (!state) { return false; }
	if (typeof officeGridCommitActive == 'function') { officeGridCommitActive(); }
	state = officeSheetEdit;
	var sheet = state ? officeGridActiveSheet() : null;
	if (!state || !sheet) { return false; }
	var raw = officeGridRawCell(r, c);
	var clean = officeGridSanitizeLink(value);
	if (!clean && (raw === undefined || raw === null || raw === '')) { return false; }
	var next;
	if (raw && typeof raw === 'object' && !Array.isArray(raw)) {
		next = {};
		Object.keys(raw).forEach(function(key) { next[key] = raw[key]; });
		if (clean) { next.link = clean; }
		else { delete next.link; }
		var nextKeys = Object.keys(next);
		if (nextKeys.length === 1 && nextKeys[0] === 'v') { next = next.v === undefined ? '' : next.v; }
	}
	else {
		if (!clean) { return false; }
		next = { v: (raw === undefined || raw === null) ? '' : raw, link: clean };
	}
	var changed = officeGridSetCell(r, c, next);
	if (changed) { officeGridMarkDirty(); }
	officeGridRenderPanes();
	officeStatus(clean ? jawnosT('Link saved.') : jawnosT('Link removed.'), false);
	return changed;
}

function officeGridLinkPrompt(r, c) {
	var sheet = officeGridActiveSheet();
	if (!sheet) { return; }
	var current = officeGridCellLinkAt(sheet, r, c);
	jawnosPrompt(jawnosT('Link for ') + officeGridCellAddress(r, c), current, function(text) {
		officeGridLinkSet(r, c, text);
	});
}

function officeGridOpenLink(url) {
	var link = officeGridSanitizeLink(url);
	if (!link || link.charAt(0) === '#') { return false; }
	try { window.open(link, '_blank', 'noopener,noreferrer'); } catch (e) {}
	return true;
}

function officeGridCellAddress(r, c) {
	var n = Number(c) + 1;
	var letters = '';
	while (n > 0) {
		var m = (n - 1) % 26;
		letters = String.fromCharCode(65 + m) + letters;
		n = Math.floor((n - 1) / 26);
	}
	return letters + (Number(r) + 1);
}

function officeGridCommentsPopulate() {
	var panel = officePick('.office_sheet_comments_panel').first();
	if (!panel.length) { return; }
	panel.empty();
	var sheet = officeGridActiveSheet();
	var list = officeGridCommentsOf(sheet);
	list.forEach(function(entry) {
		if (!entry) { return; }
		var row = $('<button>', {
			type: 'button',
			'class': 'office_sheet_comment_row office_sheet_variable_chip hover',
			'data-r': String(entry.r),
			'data-c': String(entry.c)
		});
		row.append($('<strong>', { text: officeGridCellAddress(entry.r, entry.c) + ': ' }));
		row.append($('<span>', { text: String(entry.text || '') }));
		panel.append(row);
	});
	if (!list.length) {
		panel.append($('<p>', { 'class': 'office_note', text: jawnosT('No comments in this sheet.') }));
	}
}

function officeGridCommentSet(r, c, text) {
	var state = officeSheetEdit;
	var sheet = officeGridActiveSheet();
	if (!state || !sheet) { return; }
	if (typeof officeGridCommitActive == 'function') { officeGridCommitActive(); }
	state = officeSheetEdit;
	sheet = officeGridActiveSheet();
	if (!state || !sheet) { return; }
	var clean = String(text === undefined || text === null ? '' : text).replace(/^\s+|\s+$/g, '').slice(0, 2000);
	var list = officeGridCommentsOf(sheet).filter(function(entry) {
		return !(entry && entry.r === r && entry.c === c);
	}).map(function(entry) { return { r: entry.r, c: entry.c, text: entry.text }; });
	if (clean) { list.push({ r: r, c: c, text: clean }); }
	if (list.length) { sheet.comments = list; }
	else if ('comments' in sheet) { delete sheet.comments; }
	officeGridMarkDirty();
	officeGridRenderPanes();
	officeGridCommentsPopulate();
	officeStatus(clean ? jawnosT('Comment saved.') : jawnosT('Comment removed.'), false);
}

function officeGridCommentPrompt(r, c) {
	var sheet = officeGridActiveSheet();
	if (!sheet) { return; }
	var current = officeGridCommentAt(sheet, r, c);
	jawnosPrompt(jawnosT('Comment for ') + officeGridCellAddress(r, c), current, function(text) {
		officeGridCommentSet(r, c, text);
	});
}

$(document).on('click', '.office_sheet_comment_row', function() {
	var r = Number($(this).attr('data-r'));
	var c = Number($(this).attr('data-c'));
	if (isFinite(r) && isFinite(c) && typeof officeGridSelect == 'function') {
		officeGridSelect(r, c);
	}
});

function officeGridMergeAt(sheet, r, c) {
	if (!sheet || !Array.isArray(sheet.merges)) { return null; }
	var rr = Number(r);
	var cc = Number(c);
	for (var i = 0; i < sheet.merges.length; i++) {
		var m = sheet.merges[i];
		if (m && rr >= m.r1 && rr <= m.r2 && cc >= m.c1 && cc <= m.c2) { return m; }
	}
	return null;
}

function officeGridSanitizeSheet(sheet) {
	if (!sheet || typeof sheet !== 'object') { return sheet; }
	officeGridSanitizeHiddenRows(sheet);
	officeGridSanitizeHiddenCols(sheet);
	officeGridSanitizeColWidths(sheet);
	officeGridSanitizeFreeze(sheet);
	officeGridSanitizeMerges(sheet);
	officeGridSanitizeComments(sheet);
	if (Array.isArray(sheet.rows)) {
		sheet.rows.forEach(function(row, r) {
			if (!Array.isArray(row)) { return; }
			row.forEach(function(cell, c) {
				if (!cell || typeof cell !== 'object' || Array.isArray(cell)) { return; }
				if ('style' in cell) {
					var cleanStyle = officeGridSanitizeStyle(cell.style);
					if (cleanStyle) { cell.style = cleanStyle; }
					else { delete cell.style; }
				}
				if ('link' in cell) {
					var cleanLink = officeGridSanitizeLink(cell.link);
					if (cleanLink) { cell.link = cleanLink; }
					else { delete cell.link; }
				}
				var keys = Object.keys(cell);
				if (keys.length === 1 && keys[0] === 'v') { row[c] = cell.v === undefined ? '' : cell.v; }
			});
		});
	}
	return sheet;
}

function officeGridClockOpts() {
	var now = new Date();
	return {
		today: { y: now.getFullYear(), m: now.getMonth() + 1, d: now.getDate() },
		nowFrac: (now.getHours() * 3600 + now.getMinutes() * 60 + now.getSeconds() + now.getMilliseconds() / 1000) / 86400
	};
}

function officeGridWithClock(opts) {
	var out = {};
	var src = opts || {};
	Object.keys(src).forEach(function(key) { out[key] = src[key]; });
	var clock = officeGridClockOpts();
	out.today = clock.today;
	out.nowFrac = clock.nowFrac;
	// Variable tokens from the last /variables fetch ($app->setting -> value)
	// ride every recalc as operands; the engine normalizes the map.
	out.variables = (officeSheetVariables && officeSheetVariables.tokens && typeof officeSheetVariables.tokens === 'object')
		? officeSheetVariables.tokens
		: {};
	return out;
}

// True when a formula uses a $variable->token the last fetch did not return.
// Approximate and client-side only: string literals are blanked first, then
// variable-shaped tokens are matched and checked (case-insensitively, and
// without a trailing ';') against the known token keys.
function officeGridFormulaHasUnknownVariable(f) {
	if (typeof f !== 'string' || f.indexOf('->') === -1) { return false; }
	var stripped = f.replace(/"[^"]*"/g, '""');
	var tokens = (officeSheetVariables && officeSheetVariables.tokens && typeof officeSheetVariables.tokens === 'object')
		? officeSheetVariables.tokens
		: {};
	var known = {};
	Object.keys(tokens).forEach(function(key) {
		known[String(key).replace(/;$/, '').toLowerCase()] = true;
	});
	var matches = stripped.match(/\$?\{?[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)*\}?->[A-Za-z0-9_]+/g) || [];
	for (var i = 0; i < matches.length; i++) {
		var normalized = String(matches[i]).replace(/;$/, '').toLowerCase();
		if (!known[normalized]) { return true; }
	}
	return false;
}

function officeGridCellText(cell) {
	if (typeof officeFormulaCellText == 'function') {
		var state = officeSheetEdit;
		return officeFormulaCellText(cell, !!(state && state.model && state.model.date1904 === true));
	}
	if (typeof cell === 'string') { return cell; }
	if (typeof cell === 'boolean') { return cell ? 'TRUE' : 'FALSE'; }
	if (typeof cell === 'number') { return String(cell); }
	if (cell && typeof cell === 'object') {
		if (typeof cell.v === 'boolean') { return cell.v ? 'TRUE' : 'FALSE'; }
		return (typeof cell.v !== 'undefined' && cell.v !== null && cell.v !== '') ? String(cell.v) : '';
	}
	return '';
}

// Display text for a cell on screen: the formatted value, replaced by the
// server-resolved text when the cell holds a whole-cell variable.
function officeGridDisplayText(cell, r, c) {
	var base = officeGridCellText(cell);
	var state = officeSheetEdit;
	if (state && officeSheetVariables && officeSheetVariables.cells) {
		var key = state.activeSheet + ':' + r + ':' + c;
		if (Object.prototype.hasOwnProperty.call(officeSheetVariables.cells, key)) {
			var resolved = officeSheetVariables.cells[key];
			return (resolved === null || resolved === undefined) ? '' : String(resolved);
		}
	}
	return base;
}

function officeGridCellIsBlank(cell) {
	if (cell === null || cell === undefined) { return true; }
	if (typeof cell === 'string') { return cell === ''; }
	if (typeof cell === 'number' || typeof cell === 'boolean') { return false; }
	if (cell && typeof cell === 'object') {
		if (typeof officeFormulaIsFormula == 'function' && officeFormulaIsFormula(cell)) { return false; }
		if (typeof cell.f === 'string' && cell.f.charAt(0) === '=') { return false; }
		if (cell.style && typeof cell.style === 'object' && !Array.isArray(cell.style) && Object.keys(cell.style).length > 0) { return false; }
		return officeGridCellText(cell) === '';
	}
	return officeGridCellText(cell) === '';
}

function officeGridCanonicalCellJson(value) {
	if (value === undefined) { return 'undefined'; }
	if (value === null || typeof value !== 'object') { return JSON.stringify(value); }
	if (Array.isArray(value)) {
		return '[' + value.map(function(item) { return officeGridCanonicalCellJson(item); }).join(',') + ']';
	}
	var keys = Object.keys(value).sort();
	var parts = [];
	keys.forEach(function(key) {
		parts.push(JSON.stringify(key) + ':' + officeGridCanonicalCellJson(value[key]));
	});
	return '{' + parts.join(',') + '}';
}

function officeGridRecalcCount(value) {
	if (typeof value == 'number') { return value; }
	if (Array.isArray(value)) { return value.length; }
	return value ? 1 : 0;
}

function officeGridModelHasFormula(model) {
	if (!model || !Array.isArray(model.sheets)) { return false; }
	for (var s = 0; s < model.sheets.length; s++) {
		var sheet = model.sheets[s];
		if (!sheet || !Array.isArray(sheet.rows)) { continue; }
		for (var r = 0; r < sheet.rows.length; r++) {
			var row = sheet.rows[r];
			if (!Array.isArray(row)) { continue; }
			for (var c = 0; c < row.length; c++) {
				var cell = row[c];
				if (cell && typeof cell === 'object') {
					if (typeof officeFormulaIsFormula == 'function' && officeFormulaIsFormula(cell)) { return true; }
					if (typeof cell.f === 'string' && cell.f.charAt(0) === '=') { return true; }
				}
			}
		}
	}
	return false;
}

function officeGridColumnLabel(col) {
	var n = (Number(col) || 0) + 1;
	var label = '';
	while (n > 0) {
		label = String.fromCharCode(65 + ((n - 1) % 26)) + label;
		n = Math.floor((n - 1) / 26);
	}
	return label || 'A';
}

// Trim trailing empty cells from every row and trailing all-empty rows from
// every sheet, in place (the live model is what goes on the wire).
function officeGridTrimModel(model) {
	if (!model || !Array.isArray(model.sheets)) { return model; }
	model.sheets.forEach(function(sheet) {
		if (!sheet || !Array.isArray(sheet.rows)) { return; }
		officeGridSanitizeSheet(sheet);
		var maxR2 = -1;
		var rowMaxC2 = {};
		if (Array.isArray(sheet.merges)) {
			sheet.merges.forEach(function(m) {
				if (!m) { return; }
				if (m.r2 > maxR2) { maxR2 = m.r2; }
				for (var rr = m.r1; rr <= m.r2; rr++) {
					if (rowMaxC2[rr] === undefined || m.c2 > rowMaxC2[rr]) { rowMaxC2[rr] = m.c2; }
				}
			});
		}
		sheet.rows.forEach(function(row, r) {
			if (!Array.isArray(row)) { return; }
			var limit = (rowMaxC2[r] === undefined) ? -1 : rowMaxC2[r];
			while (row.length && (row.length - 1) > limit && officeGridCellIsBlank(row[row.length - 1])) { row.pop(); }
		});
		while (sheet.rows.length && (sheet.rows.length - 1) > maxR2) {
			var last = sheet.rows[sheet.rows.length - 1];
			if (!Array.isArray(last) || !last.length || last.every(function(cell) { return officeGridCellIsBlank(cell); })) {
				sheet.rows.pop();
			}
			else { break; }
		}
	});
	return model;
}

// The slice of rows/cols to draw for a scroll position. endRow/endCol are
// exclusive (slice-style), startRow/startCol inclusive.
function officeGridWindow(scrollTop, scrollLeft, clientH, clientW, rowCount, colCount, prefixParam) {
	var top = Math.max(0, Number(scrollTop) || 0);
	var left = Math.max(0, Number(scrollLeft) || 0);
	var h = Math.max(0, Number(clientH) || 0);
	var w = Math.max(0, Number(clientW) || 0);
	var rows = Math.max(0, Math.floor(Number(rowCount) || 0));
	var cols = Math.max(0, Math.floor(Number(colCount) || 0));
	if (!rows || !cols) { return { startRow: 0, endRow: 0, startCol: 0, endCol: 0 }; }
	var sheet = null;
	try { sheet = officeGridActiveSheet(); } catch (e) { sheet = null; }
	var resolved = officeGridResolvePrefix(sheet, cols, prefixParam);
	var visibleRows = officeGridVisibleRowCount(sheet, rows);
	if (!visibleRows) { return { startRow: 0, endRow: 0, startCol: 0, endCol: 0 }; }
	var lo = 0;
	var hi = cols;
	// Binary search: firstCol is the column containing pixel `left`.
	while (lo < hi) {
		var mid = Math.floor((lo + hi + 1) / 2);
		if (officeGridPrefixAt(resolved, mid) <= left) { lo = mid; }
		else { hi = mid - 1; }
	}
	var firstCol = lo;
	var target = left + w;
	lo = 0;
	hi = cols;
	while (lo < hi) {
		var mid2 = Math.floor((lo + hi) / 2);
		if (officeGridPrefixAt(resolved, mid2) >= target) { hi = mid2; }
		else { lo = mid2 + 1; }
	}
	var lastCol = (officeGridPrefixAt(resolved, lo) >= target) ? lo : cols;
	if (target <= 0) { lastCol = 0; }
	var startOrd = Math.max(0, Math.floor(top / officeGridRowH) - 6);
	var endOrd = Math.min(visibleRows - 1, Math.ceil((top + h) / officeGridRowH) + 6);
	var startRow = officeGridRowAtOrdinal(sheet, startOrd, rows);
	var startCol = Math.max(0, firstCol - 2);
	if (startRow > rows - 1) { startRow = rows - 1; }
	if (startCol > cols - 1) { startCol = cols - 1; }
	var endRow = Math.min(rows, officeGridRowAtOrdinal(sheet, endOrd, rows) + 1);
	var endCol = Math.min(cols, lastCol + 2);
	if (endRow < startRow) { endRow = startRow; }
	if (endCol < startCol) { endCol = startCol; }
	return { startRow: startRow, endRow: endRow, startCol: startCol, endCol: endCol };
}

function officeGridActiveSheet() {
	var state = officeSheetEdit;
	if (!state || !state.model || !Array.isArray(state.model.sheets) || !state.model.sheets.length) { return null; }
	if (typeof state.activeSheet !== 'number' || state.activeSheet < 0 || state.activeSheet >= state.model.sheets.length) {
		state.activeSheet = 0;
	}
	return state.model.sheets[state.activeSheet];
}

function officeGridRawCell(r, c, sheetIndex) {
	var state = officeSheetEdit;
	if (!state || !state.model || !Array.isArray(state.model.sheets)) { return undefined; }
	var idx = (sheetIndex === undefined || sheetIndex === null) ? state.activeSheet : sheetIndex;
	var sheet = state.model.sheets[idx];
	if (!sheet || !Array.isArray(sheet.rows)) { return undefined; }
	var row = sheet.rows[r];
	return Array.isArray(row) ? row[c] : undefined;
}

function officeGridCloneCell(cell) {
	if (cell === null || cell === undefined || typeof cell !== 'object') { return cell; }
	try { return JSON.parse(JSON.stringify(cell)); }
	catch (e) { return cell; }
}

function officeGridEditorTextFor(cell) {
	if (typeof officeFormulaEditorText == 'function') { return officeFormulaEditorText(cell); }
	if (cell && typeof cell === 'object') { return officeGridCellText(cell); }
	return (cell === null || cell === undefined) ? '' : String(cell);
}

// The one write path for a cell: grows rows, pads the row with '' to the
// column, compares canonically against the old raw cell, writes, and reports
// whether anything changed. It never recalcs and never marks dirty; callers
// collect the dirty cells, recalc once, and mark dirty once.
function officeGridSetCell(r, c, newCell, sheetIndex, force) {
	var state = officeSheetEdit;
	if (!state || !state.model || !Array.isArray(state.model.sheets)) { return false; }
	var idx = (sheetIndex === undefined || sheetIndex === null) ? state.activeSheet : sheetIndex;
	var sheet = state.model.sheets[idx];
	if (!sheet) { return false; }
	var guardR = Math.max(0, Number(r) || 0);
	var guardC = Math.max(0, Number(c) || 0);
	if (!force) {
		var guardMerge = officeGridMergeAt(sheet, guardR, guardC);
		if (guardMerge && !(guardR === guardMerge.r1 && guardC === guardMerge.c1)) { return false; }
	}
	if (!Array.isArray(sheet.rows)) { sheet.rows = []; }
	var rr = guardR;
	var cc = guardC;
	while (sheet.rows.length < rr) { sheet.rows.push([]); }
	if (sheet.rows.length === rr) { sheet.rows.push([]); }
	var row = sheet.rows[rr];
	if (!Array.isArray(row)) {
		row = [];
		sheet.rows[rr] = row;
	}
	while (row.length <= cc) { row.push(''); }
	var oldCell = row[cc];
	var changed = officeGridCanonicalCellJson(oldCell) !== officeGridCanonicalCellJson(newCell);
	row[cc] = newCell;
	return changed;
}

function officeGridRecalcDirty(dirty) {
	var state = officeSheetEdit;
	if (!state || !state.model || !dirty || !dirty.length) { return 0; }
	if (typeof officeFormulaRecalc != 'function') { return 0; }
	var res = officeFormulaRecalc(state.model, officeGridWithClock({ dirty: dirty }));
	return officeGridRecalcCount(res && res.changed);
}

function officeGridSheetWidth(sheet) {
	var width = 0;
	var rows = (sheet && Array.isArray(sheet.rows)) ? sheet.rows : [];
	for (var i = 0; i < rows.length; i++) {
		if (Array.isArray(rows[i])) { width = Math.max(width, rows[i].length); }
	}
	return width;
}

// Dimensions of the sheet on screen, counting the one blank row below the
// data rows (typing there grows the model) and any column the selection has
// already moved into.
function officeGridDims() {
	var sheet = officeGridActiveSheet();
	var rows = (sheet && Array.isArray(sheet.rows)) ? sheet.rows : [];
	var cell = (officeSheetEdit && officeSheetEdit.activeCell) || { r: 0, c: 0 };
	var maxR2 = -1;
	var maxC2 = -1;
	if (sheet && Array.isArray(sheet.merges)) {
		sheet.merges.forEach(function(m) {
			if (!m) { return; }
			if (typeof m.r2 === 'number' && m.r2 > maxR2) { maxR2 = m.r2; }
			if (typeof m.c2 === 'number' && m.c2 > maxC2) { maxC2 = m.c2; }
		});
	}
	// One blank row and column beyond the data, with a floor of clickable
	// empty grid: a trimmed save (trailing empty rows/cols dropped) must not
	// strand mouse users at A1 with nowhere to click. The panes render only
	// the visible window, so the floor costs scroll area, not DOM.
	return {
		sheet: sheet,
		rows: rows,
		width: officeGridSheetWidth(sheet),
		rowCount: Math.max(Math.max(rows.length, maxR2 + 1) + 1, Math.max(Number(cell.r) || 0, 0) + 1, 1000,
			(officeSheetEdit && Number(officeSheetEdit.virtualRows)) || 0),
		colCount: Math.max(Math.max(1, officeGridSheetWidth(sheet), (Number(cell.c) || 0) + 1, officeGridColWidthsFloor(sheet), maxC2 + 1) + 1, 100,
			(officeSheetEdit && Number(officeSheetEdit.virtualCols)) || 0)
	};
}

function officeGridCancelFrame() {
	if (officeGridFrame) {
		try { if (typeof cancelAnimationFrame == 'function') { cancelAnimationFrame(officeGridFrame); } } catch (e) {}
		try { clearTimeout(officeGridFrame); } catch (e) {}
		officeGridFrame = 0;
	}
}

// Drop the grid state without saving. Callers that need the edits kept commit
// and flush (officeGridCommitActive / officeGridSave) before calling this.
function officeGridClose() {
	officeGridContextClose();
	if (officeSheetEdit && officeSheetEdit.saveTimer) {
		clearTimeout(officeSheetEdit.saveTimer);
	}
	// The window is going away with edits unsaved: leave them in this browser
	// so reopening the sheet puts them back (12_documents.js).
	if (officeSheetEdit && officeSheetEdit.dirty && typeof jawnosDocPut == 'function') {
		jawnosDocPut(officeSheetDocKey(officeSheetEdit), officeSheetEdit.model, officeSheetDocBase(officeSheetEdit));
	}
	if (officeSheetEdit && typeof officeLocalCopyNotice == 'function') { officeLocalCopyNotice('', '', null); }
	officeGridCancelFrame();
	officeGridWin = null;
	officeGridPendingSaveCallbacks = [];
	officeGridResetScroll = false;
	officeSheetVariables = { list: [], cells: {}, tokens: {} };
	officeSheetVariablesUuid = '';
	officePick('.office_sheet_variables_panel').hide();
	officeSheetEdit = null;
}

// Fetch the document's variables and their resolved per-cell display text.
// A failure leaves the previous (empty) map in place, so tokens show raw.
function officeGridFetchVariables(uuid) {
	var target = uuid || (officeSheetEdit && officeSheetEdit.uuid) || '';
	var win = officeWindowResolve();
	if (!target) { return; }
	$.ajax({
		url: '/manager/office_app/variables',
		type: 'GET',
		dataType: 'json',
		data: { uuid: target },
		success: function(response) {
			officeWindowBind(win);
			if (!officeSheetEdit || officeSheetEdit.uuid !== target) { return; }
			if (!response || (response.status && response.status !== 'ok')) { return; }
			officeSheetVariables = {
				list: Array.isArray(response.variables) ? response.variables : [],
				cells: (response.cells && typeof response.cells === 'object') ? response.cells : {},
				tokens: (response.tokens && typeof response.tokens === 'object') ? response.tokens : {}
			};
			officeSheetVariablesUuid = target;
			// Tokens are formula operands now: recalculate so formulas using
			// them show real results. Display-only (never marked dirty): the
			// next real save persists these values. The render below redraws
			// the panes with whatever the recalc changed.
			if (typeof officeFormulaRecalc == 'function' && officeSheetEdit && officeSheetEdit.model) {
				officeFormulaRecalc(officeSheetEdit.model, officeGridWithClock({ full: true }));
			}
			officeGridRenderPanes();
			if (typeof officeSheetVariablesPopulate == 'function') { officeSheetVariablesPopulate(); }
		},
		error: function() {}
	});
}

// --- the local copy of the sheet ---------------------------------------------
// The grid writes the live model into the browser's document store as it is
// edited (12_documents.js) and, on open, puts it back over the same saved
// version it was typed on. The base is the document's uuid and saved version:
// a sheet saved again from another window (or device) answers a different base,
// so its newer model stays and the local copy waits rather than covering it.

function officeSheetDocKey(state) {
	state = state || (typeof officeSheetEdit !== 'undefined' ? officeSheetEdit : null);
	return (state && state.uuid) ? ('office-sheet:' + state.uuid) : '';
}

function officeSheetDocBase(state) {
	state = state || (typeof officeSheetEdit !== 'undefined' ? officeSheetEdit : null);
	if (!state || !state.uuid) { return ''; }
	var version = (state.version === undefined || state.version === null) ? '' : String(state.version);
	return state.uuid + ':v' + version;
}

// A model off the wire or out of the browser store gets the same shape as one
// the route sent: every sheet a rows array, a name, and a clean style, merge,
// freeze and width set.
function officeGridSanitizeModel(model) {
	if (!model || !Array.isArray(model.sheets)) { return model; }
	model.sheets.forEach(function(sheet, i) {
		if (!sheet || typeof sheet !== 'object') { return; }
		if (!Array.isArray(sheet.rows)) { sheet.rows = []; }
		sheet.rows.forEach(function(row, r) {
			if (!Array.isArray(row)) { sheet.rows[r] = []; }
		});
		if (typeof sheet.name !== 'string' || !sheet.name) {
			sheet.name = (sheet.name !== undefined && sheet.name !== null && sheet.name !== '') ? String(sheet.name) : ('Sheet ' + (i + 1));
		}
		officeGridSanitizeSheet(sheet);
	});
	return model;
}

// Called once the server's model is in place. A local copy over the same saved
// version replaces it and the sheet is dirty again; a copy from an older version
// is left where it is and the person is told it is kept.
function officeGridDocRestore(state, win, onDone) {
	var done = (typeof onDone == 'function') ? onDone : function () {};
	if (!state || typeof jawnosDocGet !== 'function') { done(false); return; }
	var key = officeSheetDocKey(state);
	if (!key) { done(false); return; }
	var base = officeSheetDocBase(state);
	jawnosDocGet(key, function (rec) {
		if (officeSheetEdit !== state) { done(false); return; }
		officeWindowBind(win);
		if (!rec || !rec.model || !Array.isArray(rec.model.sheets) || !rec.model.sheets.length) { done(false); return; }
		if (String(rec.base || '') !== base) {
			// The saved sheet moved on: its model stands and the copy waits.
			// Discard on the notice drops the copy for good (office.js).
			officeLocalCopyNotice(jawnosT('A local copy of this sheet from an earlier version is kept.'), key, win);
			done(false);
			return;
		}
		if (jawnosDocEqual(rec.model, state.model)) {
			jawnosDocClear(key);
			done(false);
			return;
		}
		state.model = officeGridSanitizeModel(rec.model);
		state.activeSheet = 0;
		state.activeCell = { r: 0, c: 0 };
		officeGridMarkDirty();
		officeStatus(jawnosT('Restored the local copy of this sheet.'), false, win);
		done(true);
	});
}

// A save that wrote the whole live model clears the local copy; a save with
// newer edits waiting behind it keeps a copy of them, over the saved version.
// Either way the kept-copy notice no longer describes what is stored.
function officeGridDocAfterSave(state, keep) {
	var key = officeSheetDocKey(state);
	if (!key) { return; }
	if (typeof officeLocalCopyNotice == 'function') { officeLocalCopyNotice('', '', null); }
	if (keep) {
		if (typeof jawnosDocNote == 'function') { jawnosDocNote(key, state.model, officeSheetDocBase(state)); }
		return;
	}
	if (typeof jawnosDocClear == 'function') { jawnosDocClear(key); }
}

function officeGridLoadDocument(uuid, onDone) {
	var win = officeWindowBind();
	var done = (typeof onDone == 'function') ? onDone : function() {};
	if (!uuid) {
		officeStatus(jawnosT('The saved sheet could not be loaded.'), true, win);
		done(false);
		return;
	}
	$.ajax({
		url: '/manager/office_app/document',
		type: 'GET',
		dataType: 'json',
		data: { uuid: uuid },
		success: function(response) {
			officeWindowBind(win);
			var doc = (response && response.document) || {};
			var model = response && response.model;
			if (!response || (response.status && response.status !== 'ok') || !model || !Array.isArray(model.sheets) || !model.sheets.length) {
				officeStatus((response && response.error) || jawnosT('The saved sheet could not be loaded.'), true, win);
				done(false);
				return;
			}
			officeGridSanitizeModel(model);
			// A fresh document replaces any grid state (and its timers).
			officeGridClose();
			officeSheetEdit = {
				uuid: doc.uuid || uuid,
				version: doc.version !== undefined ? doc.version : (response.version !== undefined ? response.version : ''),
				title: doc.title || '',
				model: model,
				activeSheet: (function() { var t = parseInt(model.activeSheet, 10); return (isFinite(t) && t >= 0 && t < model.sheets.length) ? t : 0; })(),
				dirty: false,
				saving: false,
				queued: false,
				queuedDirty: false,
				conflict: false,
				dirtySince: null,
				saveTimer: null,
				activeCell: { r: 0, c: 0 },
				editing: false
			};
			if (typeof officeSheetDocument !== 'undefined') { officeSheetDocument = officeSheetEdit.uuid; }
			if (typeof officeRemember == 'function') { officeRemember('sheet', officeSheetEdit.uuid); }
			var picker = officePick('.office_sheet_docs');
			if (picker.length) { picker.val(officeSheetEdit.uuid); }
			var loadedState = officeSheetEdit;
			var loadedUuid = loadedState ? loadedState.uuid : uuid;
			// The server's model is in place; a local copy from the same saved
			// version may replace it before the grid is first drawn.
			var finishLoad = function () {
				officeWindowBind(win);
				if (!officeSheetEdit || officeSheetEdit !== loadedState || officeSheetEdit.uuid !== loadedUuid) { return; }
				officeGridFetchVariables(loadedUuid);
				var restoredModel = loadedState ? loadedState.model : null;
				setTimeout(function() {
					officeWindowBind(win);
					if (!officeSheetEdit || officeSheetEdit !== loadedState || officeSheetEdit.uuid !== loadedUuid || !restoredModel) { return; }
					if (typeof officeFormulaRecalc != 'function') { return; }
					var res = officeFormulaRecalc(restoredModel, officeGridWithClock({ full: true }));
					if (res && res.changed > 0) { officeGridRender(); }
					if (officeGridRecalcCount(res && res.errors) > 0 || officeGridRecalcCount(res && res.cycles) > 0) {
						officeStatus(jawnosT('Some formulas do not calculate.'), true);
					}
				}, 0);
				done(true);
			};
			officeGridDocRestore(loadedState, win, finishLoad);
		},
		error: function(xhr) {
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The saved sheet could not be loaded.');
			officeStatus(message, true);
			done(false);
		}
	});
}

function officeGridClearSaveTimer(state) {
	if (state && state.saveTimer) {
		clearTimeout(state.saveTimer);
		state.saveTimer = null;
	}
}

function officeGridScheduleSave() {
	var state = officeSheetEdit;
	var win = officeWindowResolve();
	if (!state || state.conflict || state.saving || !state.dirty) { return; }
	officeGridClearSaveTimer(state);
	if (state.dirtySince && Date.now() - state.dirtySince >= 10000) {
		officeGridSave(false);
		return;
	}
	state.saveTimer = setTimeout(function() {
		officeWindowBind(win);
		if (officeSheetEdit === state) {
			state.saveTimer = null;
			officeGridSave(false);
		}
	}, 2000);
}

function officeGridMarkDirty() {
	var state = officeSheetEdit;
	if (!state) { return; }
	state.dirty = true;
	// Every edit reaches the browser's own copy a beat later, so a reload or a
	// window closed without a save still finds the work.
	if (typeof jawnosDocNote == 'function') {
		jawnosDocNote(officeSheetDocKey(state), state.model, officeSheetDocBase(state));
	}
	if (state.saving) {
		state.queued = true;
		state.queuedDirty = true;
		return;
	}
	if (!state.dirtySince) { state.dirtySince = Date.now(); }
	if (state.conflict) { return; }
	officeGridScheduleSave();
}

function officeGridSaveButton(enabled) {
	var button = officePick('.office_sheet_save');
	if (!button.length) { return; }
	if (enabled && typeof officeSheetMode !== 'undefined' && officeSheetMode && officeSheetMode !== 'edit') {
		button.prop('disabled', true);
		return;
	}
	button.prop('disabled', !enabled);
}

function officeGridCallSaveCallbacks(callbacks, value) {
	(callbacks || []).forEach(function(cb) {
		try { cb(value); } catch (e) {}
	});
}

function officeGridSaveFailed(state, callbacks, message, isConflict) {
	state.saving = false;
	state.queued = false;
	state.queuedDirty = false;
	if (isConflict) {
		state.conflict = true;
		officeGridClearSaveTimer(state);
		officePick('.office_sheet_reload').show();
	}
	officeGridSaveButton(true);
	officeStatus(message, true);
	officeGridCallSaveCallbacks(callbacks, false);
}

// Save the live model as the next version. manual is true for the Save button
// and for a flush before Export; an autosave (manual false) on a clean sheet
// is a no-op that still answers its callback. onDone(ok) always fires, except
// that a caller arriving while a save is in flight is queued behind it (and
// behind the follow-up save its edits ask for) rather than answered early.
function officeGridSave(manual, onDone) {
	if (typeof manual == 'function') { onDone = manual; manual = true; }
	if (manual === undefined) { manual = true; }
	if (typeof officeRemoteReadOnly == 'function' && officeRemoteReadOnly()) {
		if (typeof onDone == 'function') { onDone(false); }
		return;
	}
	var done = (typeof onDone == 'function') ? onDone : function() {};
	var state = officeSheetEdit;
	var win = officeWindowResolve();
	if (!state) { done(false); return; }
	if (state.conflict) { done(false); return; }
	if (state.saving) {
		officeGridPendingSaveCallbacks.push(done);
		if (state.dirty) { state.queued = true; state.queuedDirty = true; }
		return;
	}
	if (!manual && !state.dirty) { done(true); return; }
	officeAdoptSavedHead(state);
	var callbacks = officeGridPendingSaveCallbacks;
	officeGridPendingSaveCallbacks = [];
	callbacks.push(done);
	state.saving = true;
	state.queued = false;
	officeGridSaveButton(false);
	officeGridTrimModel(state.model);
	if (officeGridModelHasFormula(state.model) && !(typeof state.model.schema == 'number' && state.model.schema >= 2)) {
		state.model.schema = 2;
	}
	$.ajax({
		url: '/manager/office_app/document',
		type: 'POST',
		dataType: 'json',
		data: {
			uuid: state.uuid,
			version: state.version,
			kind: 'sheet',
			title: state.title || '',
			model: JSON.stringify(officeGridTrimModel(state.model)),
			summary: 'grid save'
		},
		success: function(response) {
			officeWindowBind(win);
			if (officeSheetEdit !== state) {
				officeGridCallSaveCallbacks(callbacks.concat(officeGridPendingSaveCallbacks), false);
				officeGridPendingSaveCallbacks = [];
				return;
			}
			if (response && response.status === 'conflict') {
				var all = callbacks.concat(officeGridPendingSaveCallbacks);
				officeGridPendingSaveCallbacks = [];
				officeGridSaveFailed(state, all, response.error || jawnosT('This sheet changed elsewhere; reload to fetch the saved version.'), true);
				return;
			}
			if (!response || (response.status && response.status !== 'ok')) {
				var failed = callbacks.concat(officeGridPendingSaveCallbacks);
				officeGridPendingSaveCallbacks = [];
				officeGridSaveFailed(state, failed, (response && response.error) || jawnosT('The sheet could not be saved.'), false);
				return;
			}
			state.version = response.version !== undefined ? response.version : state.version;
			officeNoteSavedHead(state, state.version);
			state.saving = false;
			var queuedDirty = !!state.queuedDirty;
			state.queued = false;
			state.queuedDirty = false;
			var waiting = callbacks.concat(officeGridPendingSaveCallbacks);
			officeGridPendingSaveCallbacks = [];
			officeGridSaveButton(true);
			officeStatus(jawnosT('Saved.'));
			officeGridFetchVariables(state.uuid);
			if (queuedDirty) {
				// Edits landed while this save was in flight: they are dirty
				// again, so schedule the next flight and keep the waiting
				// callers queued behind it.
				state.dirty = true;
				officeGridPendingSaveCallbacks = waiting;
				officeGridDocAfterSave(state, true);
				officeGridScheduleSave();
			}
			else {
				state.dirty = false;
				state.dirtySince = null;
				officeGridDocAfterSave(state, false);
				officeGridCallSaveCallbacks(waiting, true);
			}
		},
		error: function(xhr) {
			officeWindowBind(win);
			if (officeSheetEdit !== state) {
				officeGridCallSaveCallbacks(callbacks.concat(officeGridPendingSaveCallbacks), false);
				officeGridPendingSaveCallbacks = [];
				return;
			}
			var data = xhr && xhr.responseJSON;
			var all = callbacks.concat(officeGridPendingSaveCallbacks);
			officeGridPendingSaveCallbacks = [];
			if ((xhr && xhr.status === 409) || (data && data.status === 'conflict')) {
				officeGridSaveFailed(state, all, (data && data.error) || jawnosT('This sheet changed elsewhere; reload to fetch the saved version.'), true);
			}
			else {
				officeGridSaveFailed(state, all, (data && data.error) || jawnosT('The sheet could not be saved.'), false);
			}
		}
	});
}

function officeGridReload() {
	var state = officeSheetEdit;
	if (!state) { return; }
	officeGridLoadDocument(state.uuid, function(ok) {
		if (!ok) { return; }
		officePick('.office_sheet_reload').hide();
		officeGridSaveButton(typeof officeSheetMode === 'undefined' || !officeSheetMode || officeSheetMode === 'edit');
		officeGridRender();
		officeStatus(jawnosT('Reloaded the saved version.'));
	});
}

function officeGridRecalculate() {
	var state = officeSheetEdit;
	if (!state || !state.model) { return false; }
	if (state.editing) { officeGridCommitActive(); }
	state = officeSheetEdit;
	if (!state || !state.model) { return false; }
	if (typeof officeFormulaRecalc != 'function') { return false; }
	var res = officeFormulaRecalc(state.model, officeGridWithClock({ full: true }));
	var changed = officeGridRecalcCount(res && res.changed);
	var errors = officeGridRecalcCount(res && res.errors);
	var cycles = officeGridRecalcCount(res && res.cycles);
	if (!state.conflict && changed > 0) { officeGridMarkDirty(); }
	officeGridRender();
	if (errors > 0 || cycles > 0) {
		officeStatus(jawnosT('Some formulas do not calculate.') + ' (' + errors + ' ' + jawnosT('errors') + ', ' + cycles + ' ' + jawnosT('cycles') + ')', true);
	}
	else {
		officeStatus(jawnosT('Recalculated.'));
	}
	return true;
}

function officeGridPositionEditor() {
	var state = officeSheetEdit;
	var editor = officePick('#office_grid_mount .office_grid_editor');
	if (!state || !editor.length) { return; }
	var cell = state.activeCell || { r: 0, c: 0 };
	var r = Number(cell.r) || 0;
	var c = Number(cell.c) || 0;
	var sheet = officeGridActiveSheet();
	var freeze = officeGridFreezeOf(sheet);
	var merge = officeGridMergeAt(sheet, r, c);
	var dims = officeGridDims();
	var count = Math.max(dims.colCount, c + 1, merge ? merge.c2 + 1 : 0);
	var resolved = officeGridColPrefix(sheet, count);
	var scroll = officePick('#office_grid_mount .office_grid_scroll');
	var scrollTop = (scroll.length && scroll.scrollTop) ? (scroll.scrollTop() || 0) : 0;
	var scrollLeft = (scroll.length && scroll.scrollLeft) ? (scroll.scrollLeft() || 0) : 0;
	var left = officeGridGutterW + officeGridPrefixAt(resolved, c);
	var rowTop = officeGridRowTop(sheet, r);
	var rowH = officeGridRowSpan(sheet, r, r + 1) || officeGridRowH;
	var top = officeGridHeaderH + rowTop;
	if (r < freeze.rows) { top = scrollTop + officeGridHeaderH + rowTop; }
	if (c < freeze.cols) { left = scrollLeft + officeGridGutterW + officeGridPrefixAt(resolved, c); }
	var width = officeGridPrefixWidthAt(resolved, c);
	if (merge && r === merge.r1 && c === merge.c1) {
		width = officeGridPrefixAt(resolved, merge.c2 + 1) - officeGridPrefixAt(resolved, merge.c1);
	}
	editor.css({
		left: left + 'px',
		top: top + 'px',
		width: width + 'px',
		height: rowH + 'px'
	});
}

function officeGridPositionPanes(win, scrollTop, scrollLeft, prefixParam) {
	var mount = officePick('#office_grid_mount');
	if (!mount.length || !win) { return; }
	var sheet = officeGridActiveSheet();
	var freeze = officeGridFreezeOf(sheet);
	var dims = officeGridDims();
	var count = Math.max(win.endCol || 0, dims.colCount || 0, freeze.cols);
	var resolved = officeGridResolvePrefix(sheet, count, prefixParam);
	var mainStartCol = Math.max(win.startCol || 0, freeze.cols);
	var mainStartRow = Math.max(win.startRow || 0, freeze.rows);
	var mainWidth = Math.max(0, officeGridPrefixAt(resolved, win.endCol || 0) - officeGridPrefixAt(resolved, mainStartCol));
	var mainHeight = Math.max(0, officeGridRowSpan(sheet, mainStartRow, win.endRow || 0));
	var frozenRowsH = officeGridRowTop(sheet, freeze.rows);
	var mainStartTop = officeGridRowTop(sheet, mainStartRow);
	var frozenRowsWidth = Math.max(0, officeGridPrefixAt(resolved, win.endCol || 0) - officeGridPrefixAt(resolved, mainStartCol));
	var frozenColsWidth = officeGridPrefixAt(resolved, freeze.cols);
	mount.find('.office_grid_header_pane').css({
		left: (officeGridGutterW + officeGridPrefixAt(resolved, mainStartCol)) + 'px',
		top: scrollTop + 'px',
		width: mainWidth + 'px',
		height: officeGridHeaderH + 'px'
	});
	mount.find('.office_grid_gutter_pane').css({
		left: scrollLeft + 'px',
		top: (officeGridHeaderH + mainStartTop) + 'px',
		width: officeGridGutterW + 'px',
		height: mainHeight + 'px'
	});
	mount.find('.office_grid_corner').css({
		left: scrollLeft + 'px',
		top: scrollTop + 'px',
		width: officeGridGutterW + 'px',
		height: officeGridHeaderH + 'px'
	});
	mount.find('.office_grid_cells_pane').css({
		left: (officeGridGutterW + officeGridPrefixAt(resolved, mainStartCol)) + 'px',
		top: (officeGridHeaderH + mainStartTop) + 'px',
		width: mainWidth + 'px',
		height: mainHeight + 'px'
	});
	var frozenRows = mount.find('.office_grid_frozen_rows_pane');
	if (freeze.rows > 0) {
		frozenRows.show().css({
			left: (officeGridGutterW + officeGridPrefixAt(resolved, mainStartCol)) + 'px',
			top: (scrollTop + officeGridHeaderH) + 'px',
			width: frozenRowsWidth + 'px',
			height: frozenRowsH + 'px'
		});
	}
	else { frozenRows.hide(); }
	var frozenCols = mount.find('.office_grid_frozen_cols_pane');
	if (freeze.cols > 0) {
		frozenCols.show().css({
			left: (scrollLeft + officeGridGutterW) + 'px',
			top: (officeGridHeaderH + mainStartTop) + 'px',
			width: frozenColsWidth + 'px',
			height: mainHeight + 'px'
		});
	}
	else { frozenCols.hide(); }
	var frozenCorner = mount.find('.office_grid_frozen_corner_pane');
	if (freeze.rows > 0 && freeze.cols > 0) {
		frozenCorner.show().css({
			left: (scrollLeft + officeGridGutterW) + 'px',
			top: (scrollTop + officeGridHeaderH) + 'px',
			width: frozenColsWidth + 'px',
			height: frozenRowsH + 'px'
		});
	}
	else { frozenCorner.hide(); }
	var frozenRowhead = mount.find('.office_grid_frozen_rowhead_pane');
	if (freeze.rows > 0) {
		frozenRowhead.show().css({
			left: scrollLeft + 'px',
			top: (scrollTop + officeGridHeaderH) + 'px',
			width: officeGridGutterW + 'px',
			height: frozenRowsH + 'px'
		});
	}
	else { frozenRowhead.hide(); }
	var frozenColhead = mount.find('.office_grid_frozen_colhead_pane');
	if (freeze.cols > 0) {
		frozenColhead.show().css({
			left: (scrollLeft + officeGridGutterW) + 'px',
			top: scrollTop + 'px',
			width: frozenColsWidth + 'px',
			height: officeGridHeaderH + 'px'
		});
	}
	else { frozenColhead.hide(); }
}

function officeGridResizeCanvas() {
	var canvas = officePick('#office_grid_mount .office_grid_canvas');
	if (!canvas.length) { return; }
	var dims = officeGridDims();
	if (!dims.sheet) { return; }
	var resolved = officeGridColPrefix(dims.sheet, dims.colCount);
	canvas.css({
		width: (officeGridGutterW + resolved.total) + 'px',
		height: (officeGridHeaderH + officeGridVisibleRowCount(dims.sheet, dims.rowCount) * officeGridRowH) + 'px'
	});
}

function officeGridApplyCellStyleCss(cellEl, rawCell) {
	if (!rawCell || typeof rawCell !== 'object' || Array.isArray(rawCell)) { return; }
	var style = rawCell.style;
	if (!style || typeof style !== 'object' || Array.isArray(style) || !Object.keys(style).length) { return; }
	var clean = officeGridSanitizeStyle(style);
	if (!clean) { return; }
	var decorations = [];
	if (clean.u) { decorations.push('underline'); }
	if (clean.strike) { decorations.push('line-through'); }
	cellEl.css({
		fontWeight: clean.b ? 'bold' : '',
		fontStyle: clean.i ? 'italic' : '',
		textDecorationLine: decorations.join(' '),
		color: clean.color || '',
		background: clean.fill || '',
		fontSize: clean.sz ? clean.sz + 'px' : '',
		textAlign: clean.align || ''
	});
}

function officeGridRenderCellsInto(paneEl, r1, r2, c1, c2, prefix) {
	if (!paneEl) { return; }
	var $pane = (paneEl.jquery) ? paneEl : $(paneEl);
	if (!$pane.length) { return; }
	var state = officeSheetEdit;
	var sheet = officeGridActiveSheet();
	var dims = officeGridDims();
	var startR = Math.max(0, Math.floor(Number(r1) || 0));
	var endR = Math.max(startR, Math.floor(Number(r2) || 0));
	var startC = Math.max(0, Math.floor(Number(c1) || 0));
	var endC = Math.max(startC, Math.floor(Number(c2) || 0));
	var count = Math.max(endC, dims.colCount || 0);
	var resolved = officeGridResolvePrefix(sheet, count, prefix);
	var active = (state && state.activeCell) || { r: 0, c: 0 };
	var anchorMap = {};
	var slaveMap = {};
	if (sheet && Array.isArray(sheet.merges)) {
		sheet.merges.forEach(function(m) {
			if (!m) { return; }
			anchorMap[m.r1 + ',' + m.c1] = m;
			for (var mr = Math.max(m.r1, startR); mr <= Math.min(m.r2, endR - 1); mr++) {
				for (var mc = Math.max(m.c1, startC); mc <= Math.min(m.c2, endC - 1); mc++) {
					if (!(mr === m.r1 && mc === m.c1)) { slaveMap[mr + ',' + mc] = m; }
				}
			}
		});
	}
	var renderedPlaceholder = {};
	$pane.empty();
	for (var rr = startR; rr < endR; rr++) {
		if (officeGridRowHidden(sheet, rr)) { continue; }
		var row = dims.rows[rr] || [];
		for (var cc = startC; cc < endC; cc++) {
			if (officeGridColHidden(sheet, cc)) { continue; }
			var key = rr + ',' + cc;
			var slaveMerge = slaveMap[key] || null;
			if (slaveMerge) {
				if (officeGridRowHidden(sheet, slaveMerge.r1) || officeGridColHidden(sheet, slaveMerge.c1)) { continue; }
				var anchorInRange = slaveMerge.r1 >= startR && slaveMerge.r1 < endR && slaveMerge.c1 >= startC && slaveMerge.c1 < endC;
				if (anchorInRange) { continue; }
				var mergeKey = slaveMerge.r1 + ',' + slaveMerge.c1;
				if (renderedPlaceholder[mergeKey]) { continue; }
				// Only the first slave encountered in loop order (this cell,
				// since we mark on render) draws the placeholder, sized to
				// the intersection of the merge with this pane's range.
				if (!(rr === Math.max(slaveMerge.r1, startR) && cc === Math.max(slaveMerge.c1, startC)) && renderedPlaceholder[mergeKey]) { continue; }
				renderedPlaceholder[mergeKey] = true;
				var ir1 = Math.max(slaveMerge.r1, startR);
				var ir2 = Math.min(slaveMerge.r2, endR - 1);
				var ic1 = Math.max(slaveMerge.c1, startC);
				var ic2 = Math.min(slaveMerge.c2, endC - 1);
				if (ir2 < ir1 || ic2 < ic1) { continue; }
				var anchorRow = dims.rows[slaveMerge.r1] || [];
				var anchorRaw = Array.isArray(anchorRow) ? anchorRow[slaveMerge.c1] : undefined;
				var placeholder = $('<div class="office_grid_cell office_grid_merged_placeholder"></div>')
					.text(Array.isArray(anchorRow) ? officeGridDisplayText(anchorRaw, slaveMerge.r1, slaveMerge.c1) : '')
					.attr({ 'data-r': slaveMerge.r1, 'data-c': slaveMerge.c1, tabindex: '-1' })
					.toggleClass('selected', active.r >= slaveMerge.r1 && active.r <= slaveMerge.r2 && active.c >= slaveMerge.c1 && active.c <= slaveMerge.c2)
					.toggleClass('office_grid_cycle', !!(anchorRaw && typeof officeFormulaIsFormula == 'function' && officeFormulaIsFormula(anchorRaw) && anchorRaw.v === '#CYCLE!'))
					.css({
						left: (officeGridPrefixAt(resolved, ic1) - officeGridPrefixAt(resolved, startC)) + 'px',
						top: (officeGridRowTop(sheet, ir1) - officeGridRowTop(sheet, startR)) + 'px',
						width: (officeGridPrefixAt(resolved, ic2 + 1) - officeGridPrefixAt(resolved, ic1)) + 'px',
						height: officeGridRowSpan(sheet, ir1, ir2 + 1) + 'px'
					});
				officeGridApplyCellStyleCss(placeholder, anchorRaw);
				var anchorComment = officeGridCommentAt(sheet, slaveMerge.r1, slaveMerge.c1);
				if (anchorComment) { placeholder.addClass('office_grid_has_comment').attr('title', anchorComment); }
				var anchorLink = (anchorRaw && typeof anchorRaw === 'object' && !Array.isArray(anchorRaw)) ? officeGridSanitizeLink(anchorRaw.link) : '';
				if (anchorLink) { placeholder.addClass('office_grid_has_link').attr('title', anchorLink); }
				$pane.append(placeholder);
				continue;
			}
			var anchorMerge = anchorMap[key] || null;
			var rawCell = Array.isArray(row) ? row[cc] : undefined;
			var cellValue = Array.isArray(row) ? officeGridDisplayText(row[cc], rr, cc) : '';
			var cellWidth = officeGridPrefixWidthAt(resolved, cc);
			var cellHeight = officeGridRowSpan(sheet, rr, rr + 1) || officeGridRowH;
			if (anchorMerge) {
				cellWidth = officeGridPrefixAt(resolved, anchorMerge.c2 + 1) - officeGridPrefixAt(resolved, anchorMerge.c1);
				cellHeight = officeGridRowSpan(sheet, anchorMerge.r1, anchorMerge.r2 + 1) || officeGridRowH;
			}
			var rangeSel = (typeof officeSheetEdit !== 'undefined' && officeSheetEdit) ? officeSheetEdit.selection : null;
			var inRange = !!(rangeSel && rr >= rangeSel.r1 && rr <= rangeSel.r2 && cc >= rangeSel.c1 && cc <= rangeSel.c2);
			var selected = inRange || (anchorMerge
				? (active.r >= anchorMerge.r1 && active.r <= anchorMerge.r2 && active.c >= anchorMerge.c1 && active.c <= anchorMerge.c2)
				: (rr === active.r && cc === active.c));
			var cell = $('<div class="office_grid_cell"></div>')
				.text(cellValue)
				.attr({ 'data-r': rr, 'data-c': cc, tabindex: '-1' })
				.toggleClass('selected', selected)
				.toggleClass('office_grid_cycle', !!(rawCell && typeof officeFormulaIsFormula == 'function' && officeFormulaIsFormula(rawCell) && rawCell.v === '#CYCLE!'))
				.css({
					left: (officeGridPrefixAt(resolved, cc) - officeGridPrefixAt(resolved, startC)) + 'px',
					top: (officeGridRowTop(sheet, rr) - officeGridRowTop(sheet, startR)) + 'px',
					width: cellWidth + 'px',
					height: cellHeight + 'px'
				});
			officeGridApplyCellStyleCss(cell, rawCell);
			var cellComment = officeGridCommentAt(sheet, rr, cc);
			if (cellComment) { cell.addClass('office_grid_has_comment').attr('title', cellComment); }
			var cellLink = (rawCell && typeof rawCell === 'object' && !Array.isArray(rawCell)) ? officeGridSanitizeLink(rawCell.link) : '';
			if (cellLink) { cell.addClass('office_grid_has_link').attr('title', cellLink); }
			$pane.append(cell);
		}
	}
}

function officeGridRenderPanes() {
	var state = officeSheetEdit;
	if (!state) { return; }
	var mount = officePick('#office_grid_mount');
	if (!mount.length) { return; }
	var scroll = mount.find('.office_grid_scroll');
	if (!scroll.length) { return; }
	var dims = officeGridDims();
	if (!dims.sheet) { return; }
	var scrollTop = scroll.scrollTop() || 0;
	var scrollLeft = scroll.scrollLeft() || 0;
	var clientH = (scroll[0] && scroll[0].clientHeight) || 400;
	var clientW = (scroll[0] && scroll[0].clientWidth) || 600;
	var resolved = officeGridColPrefix(dims.sheet, dims.colCount);
	var win = officeGridWindow(scrollTop, scrollLeft, clientH, clientW, dims.rowCount, dims.colCount, resolved);
	officeGridWin = win;
	officeGridResizeCanvas();
	officeGridPositionPanes(win, scrollTop, scrollLeft, resolved);
	var freeze = officeGridFreezeOf(dims.sheet);
	var mainStartCol = Math.max(win.startCol, freeze.cols);
	var mainStartRow = Math.max(win.startRow, freeze.rows);
	var header = mount.find('.office_grid_header_pane').empty();
	for (var c = mainStartCol; c < win.endCol; c++) {
		if (officeGridColHidden(dims.sheet, c)) { continue; }
		var headerCell = $('<div class="office_grid_header_cell"></div>')
			.text(officeGridColumnLabel(c))
			.attr('data-c', c)
			.css({ left: (officeGridPrefixAt(resolved, c) - officeGridPrefixAt(resolved, mainStartCol)) + 'px', top: '0px', width: officeGridPrefixWidthAt(resolved, c) + 'px', height: officeGridHeaderH + 'px' });
		$('<span class="office_grid_col_handle"></span>').attr('data-c', c).appendTo(headerCell);
		headerCell.appendTo(header);
	}
	var frozenColhead = mount.find('.office_grid_frozen_colhead_pane').empty();
	for (var fc = 0; fc < freeze.cols; fc++) {
		if (officeGridColHidden(dims.sheet, fc)) { continue; }
		var frozenHeaderCell = $('<div class="office_grid_header_cell"></div>')
			.text(officeGridColumnLabel(fc))
			.attr('data-c', fc)
			.css({ left: (officeGridPrefixAt(resolved, fc) - officeGridPrefixAt(resolved, 0)) + 'px', top: '0px', width: officeGridPrefixWidthAt(resolved, fc) + 'px', height: officeGridHeaderH + 'px' });
		$('<span class="office_grid_col_handle"></span>').attr('data-c', fc).appendTo(frozenHeaderCell);
		frozenHeaderCell.appendTo(frozenColhead);
	}
	var gutter = mount.find('.office_grid_gutter_pane').empty();
	for (var r = mainStartRow; r < win.endRow; r++) {
		if (officeGridRowHidden(dims.sheet, r)) { continue; }
		$('<div class="office_grid_gutter_cell"></div>')
			.text(String(r + 1))
			.css({ left: '0px', top: (officeGridRowTop(dims.sheet, r) - officeGridRowTop(dims.sheet, mainStartRow)) + 'px', width: officeGridGutterW + 'px', height: officeGridRowH + 'px' })
			.appendTo(gutter);
	}
	var frozenRowhead = mount.find('.office_grid_frozen_rowhead_pane').empty();
	for (var fr = 0; fr < freeze.rows; fr++) {
		if (officeGridRowHidden(dims.sheet, fr)) { continue; }
		$('<div class="office_grid_gutter_cell"></div>')
			.text(String(fr + 1))
			.css({ left: '0px', top: officeGridRowTop(dims.sheet, fr) + 'px', width: officeGridGutterW + 'px', height: officeGridRowH + 'px' })
			.appendTo(frozenRowhead);
	}
	officeGridRenderCellsInto(mount.find('.office_grid_cells_pane'), mainStartRow, win.endRow, mainStartCol, win.endCol, resolved);
	officeGridRenderCellsInto(mount.find('.office_grid_frozen_rows_pane'), 0, freeze.rows, mainStartCol, win.endCol, resolved);
	officeGridRenderCellsInto(mount.find('.office_grid_frozen_cols_pane'), mainStartRow, win.endRow, 0, freeze.cols, resolved);
	officeGridRenderCellsInto(mount.find('.office_grid_frozen_corner_pane'), 0, freeze.rows, 0, freeze.cols, resolved);
	officeGridPositionEditor();
}

function officeGridOnScroll() {
	var state = officeSheetEdit;
	if (!state) { return; }
	var mount = officePick('#office_grid_mount');
	var scroll = mount.find('.office_grid_scroll');
	if (!scroll.length) { return; }
	var scrollTop = scroll.scrollTop() || 0;
	var scrollLeft = scroll.scrollLeft() || 0;
	var dims = officeGridDims();
	var clientH = (scroll[0] && scroll[0].clientHeight) || 400;
	var clientW = (scroll[0] && scroll[0].clientWidth) || 600;
	var resolved = officeGridColPrefix(dims.sheet, dims.colCount);
	var win = officeGridWindow(scrollTop, scrollLeft, clientH, clientW, dims.rowCount, dims.colCount, resolved);
	var prev = officeGridWin;
	if (prev && win.startRow === prev.startRow && win.endRow === prev.endRow && win.startCol === prev.startCol && win.endCol === prev.endCol) {
		// Same slice: the frozen panes still follow the scroll position.
		officeGridPositionPanes(prev, scrollTop, scrollLeft, resolved);
		return;
	}
	// Anchor on the row (and column) at the top of the slice before swapping
	// the panes, then put the scroll position back exactly where it was, so
	// redrawing the window never shifts what is on screen.
	var anchorRow = prev ? prev.startRow : win.startRow;
	var anchorCol = prev ? prev.startCol : win.startCol;
	var anchorOffset = scrollTop - (officeGridHeaderH + officeGridRowTop(dims.sheet, anchorRow));
	var anchorColOffset = scrollLeft - (officeGridGutterW + officeGridPrefixAt(resolved, anchorCol));
	officeGridRenderPanes();
	scroll.scrollTop(officeGridHeaderH + officeGridRowTop(dims.sheet, anchorRow) + anchorOffset);
	scroll.scrollLeft(officeGridGutterW + officeGridPrefixAt(resolved, anchorCol) + anchorColOffset);
}

// The grid is effectively unlimited: scrolling near the bottom/right edge
// grows the virtual extent in chunks (to the server caps), so there is
// always more grid to scroll into. Only the visible window renders.
function officeGridGrowExtentOnScroll() {
	var state = officeSheetEdit;
	if (!state) { return; }
	var scrollEl = officeQuery('#office_grid_mount .office_grid_scroll');
	if (!scrollEl) { return; }
	var grew = false;
	var maxTop = scrollEl.scrollHeight - scrollEl.clientHeight;
	if (maxTop > 0 && scrollEl.scrollTop > maxTop - scrollEl.clientHeight * 1.5) {
		var curRows = Number(state.virtualRows) || 0;
		if (curRows < 50000) {
			state.virtualRows = Math.min(50000, Math.max(curRows, officeGridDims().rowCount) + 500);
			grew = true;
		}
	}
	var maxLeft = scrollEl.scrollWidth - scrollEl.clientWidth;
	if (maxLeft > 0 && scrollEl.scrollLeft > maxLeft - scrollEl.clientWidth * 1.5) {
		var curCols = Number(state.virtualCols) || 0;
		if (curCols < 500) {
			state.virtualCols = Math.min(500, Math.max(curCols, officeGridDims().colCount) + 50);
			grew = true;
		}
	}
	if (grew) { officeGridResizeCanvas(); }
}

function officeGridScheduleRenderPanes() {
	if (officeGridFrame) { return; }
	var win = officeWindowResolve();
	var raf = null;
	if (typeof window !== 'undefined' && window.requestAnimationFrame) {
		raf = function(fn) { return window.requestAnimationFrame(fn); };
	}
	else {
		raf = function(fn) { return setTimeout(fn, 16); };
	}
	officeGridFrame = raf(function() {
		officeWindowBind(win);
		officeGridFrame = 0;
		officeGridOnScroll();
	});
}

function officeGridRender() {
	officeGridContextClose();
	var state = officeSheetEdit;
	if (!state || !state.model || !Array.isArray(state.model.sheets)) { return; }
	var mount = officePick('#office_grid_mount');
	if (!mount.length) { return; }
	if (state.editing) { officeGridCommitActive(); }
	var oldScroll = mount.find('.office_grid_scroll');
	var oldTop = oldScroll.length ? (oldScroll.scrollTop() || 0) : 0;
	var oldLeft = oldScroll.length ? (oldScroll.scrollLeft() || 0) : 0;
	if (officeGridResetScroll) {
		oldTop = 0;
		oldLeft = 0;
		officeGridResetScroll = false;
	}
	officeGridWin = null;
	mount.empty();
	var toolbar = $('<div class="office_grid_toolbar"></div>');
	state.model.sheets.forEach(function(sheet, i) {
		$('<button class="hover office_grid_sheet_tab"></button>')
			.text((sheet && sheet.name) || ('Sheet ' + (i + 1)))
			.attr('data-sheet-index', i)
			.toggleClass('active', i === state.activeSheet)
			.appendTo(toolbar);
	});
	var dims = officeGridDims();
	var resolved = officeGridColPrefix(dims.sheet, dims.colCount);
	var scroll = $('<div class="office_grid_scroll" tabindex="0"></div>');
	var canvas = $('<div class="office_grid_canvas"></div>').css({
		width: (officeGridGutterW + resolved.total) + 'px',
		height: (officeGridHeaderH + officeGridVisibleRowCount(dims.sheet, dims.rowCount) * officeGridRowH) + 'px'
	});
	var corner = $('<div class="office_grid_corner"></div>');
	var header = $('<div class="office_grid_header_pane office_grid_header"></div>');
	var gutter = $('<div class="office_grid_gutter_pane office_grid_gutter"></div>');
	var cells = $('<div class="office_grid_cells_pane office_grid_cells"></div>');
	var frozenRowsPane = $('<div class="office_grid_frozen_rows_pane"></div>');
	var frozenColsPane = $('<div class="office_grid_frozen_cols_pane"></div>');
	var frozenCornerPane = $('<div class="office_grid_frozen_corner_pane"></div>');
	var frozenRowheadPane = $('<div class="office_grid_frozen_rowhead_pane"></div>');
	var frozenColheadPane = $('<div class="office_grid_frozen_colhead_pane"></div>');
	var editor = $('<input type="text" class="office_grid_editor">');
	editor.hide();
	editor.on('keydown', function(e) {
		e.stopPropagation();
		officeGridKeydown(e);
	});
	editor.on('blur', function() {
		if (officeSheetEdit && officeSheetEdit.editing) { officeGridCommitActive(); }
	});
	editor.on('click mousedown', function(e) { e.stopPropagation(); });
	canvas.append(corner).append(header).append(gutter).append(cells).append(frozenRowsPane).append(frozenColsPane).append(frozenCornerPane).append(frozenRowheadPane).append(frozenColheadPane).append(editor);
	scroll.append(canvas);
	scroll.on('scroll.officegrid', function() {
		officeWindowBind(scroll);
		officeGridGrowExtentOnScroll();
		officeGridScheduleRenderPanes();
	});
	mount.append(toolbar).append(scroll);
	if (oldTop || oldLeft) {
		scroll.scrollTop(oldTop);
		scroll.scrollLeft(oldLeft);
	}
	officeGridRenderPanes();
}

function officeGridFocusGrid() {
	var scroll = officePick('#office_grid_mount .office_grid_scroll');
	if (!scroll.length || !scroll[0]) { return; }
	try { scroll[0].focus({ preventScroll: true }); }
	catch (e) { try { scroll[0].focus(); } catch (ignored) {} }
}

function officeGridEnsureVisible(r, c) {
	var scroll = officePick('#office_grid_mount .office_grid_scroll');
	if (!scroll.length || !scroll[0]) { return; }
	var clientH = scroll[0].clientHeight || 400;
	var clientW = scroll[0].clientWidth || 600;
	var sheet = officeGridActiveSheet();
	var freeze = officeGridFreezeOf(sheet);
	var merge = officeGridMergeAt(sheet, r, c);
	var dims = officeGridDims();
	var count = Math.max(dims.colCount || 0, (Number(c) || 0) + 1, merge ? merge.c2 + 1 : 0);
	var resolved = officeGridColPrefix(sheet, count);
	var rectR1 = merge ? merge.r1 : (Number(r) || 0);
	var rectR2 = merge ? merge.r2 : (Number(r) || 0);
	var rectC1 = merge ? merge.c1 : (Number(c) || 0);
	var rectC2 = merge ? merge.c2 : (Number(c) || 0);
	var cellTop = officeGridHeaderH + officeGridRowTop(sheet, rectR1);
	var cellBottom = officeGridHeaderH + officeGridRowTop(sheet, rectR2 + 1);
	var cellLeft = officeGridGutterW + officeGridPrefixAt(resolved, rectC1);
	var cellRight = officeGridGutterW + officeGridPrefixAt(resolved, rectC2 + 1);
	var top = scroll.scrollTop() || 0;
	var left = scroll.scrollLeft() || 0;
	if (!((Number(r) || 0) < freeze.rows)) {
		var frozenH = officeGridRowTop(sheet, freeze.rows);
		var visibleTop = top + officeGridHeaderH + frozenH;
		if (cellTop < visibleTop) { scroll.scrollTop(Math.max(0, cellTop - officeGridHeaderH - frozenH)); }
		else if (cellBottom > top + clientH) { scroll.scrollTop(Math.max(0, cellBottom - clientH)); }
	}
	if (!((Number(c) || 0) < freeze.cols)) {
		var visibleLeft = left + officeGridGutterW + officeGridPrefixAt(resolved, freeze.cols);
		if (cellLeft < visibleLeft) { scroll.scrollLeft(Math.max(0, cellLeft - officeGridGutterW - officeGridPrefixAt(resolved, freeze.cols))); }
		else if (cellRight > left + clientW) { scroll.scrollLeft(Math.max(0, cellRight - clientW)); }
	}
}

function officeGridSelect(r, c) {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (state.editing) { officeGridCommitActive(); }
	var dims = officeGridDims();
	var rr = Math.max(0, Math.min(Number(r) || 0, Math.max(0, dims.rowCount - 1)));
	var cc = Math.max(0, Number(c) || 0);
	state.activeCell = { r: rr, c: cc };
	state.selection = null;
	state.selectionAnchor = null;
	state.selectionCorner = null;
	officeGridResizeCanvas();
	officeGridEnsureVisible(rr, cc);
	officeGridRenderPanes();
}

// A mouse-dragged (or Shift+arrow) range: the anchor stays the active cell,
// selection is the normalised rectangle between anchor and corner. The
// renderer highlights every cell inside it.
function officeGridSelectRange(anchorR, anchorC, r, c) {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (state.editing) { officeGridCommitActive(); }
	var dims = officeGridDims();
	var clampR = function(v) { return Math.max(0, Math.min(Number(v) || 0, Math.max(0, dims.rowCount - 1))); };
	var clampC = function(v) { return Math.max(0, Number(v) || 0); };
	var ar = clampR(anchorR);
	var ac = clampC(anchorC);
	var cr = clampR(r);
	var cc = clampC(c);
	state.activeCell = { r: ar, c: ac };
	state.selectionAnchor = { r: ar, c: ac };
	state.selectionCorner = { r: cr, c: cc };
	state.selection = {
		r1: Math.min(ar, cr), c1: Math.min(ac, cc),
		r2: Math.max(ar, cr), c2: Math.max(ac, cc)
	};
	officeGridEnsureVisible(cr, cc);
	officeGridRenderPanes();
}

function officeGridSelectionHasRange() {
	var state = officeSheetEdit;
	var sel = state && state.selection;
	return !!(sel && (sel.r2 > sel.r1 || sel.c2 > sel.c1));
}

function officeGridMove(dr, dc, extend) {
	var state = officeSheetEdit;
	if (!state) { return; }
	var dims = officeGridDims();
	var cell = state.activeCell || { r: 0, c: 0 };
	if (extend) {
		var anchor = state.selectionAnchor || cell;
		var corner = state.selectionCorner || cell;
		var cornerR = Math.max(0, Math.min((Number(corner.r) || 0) + dr, Math.max(0, dims.rowCount - 1)));
		var cornerC = Math.max(0, (Number(corner.c) || 0) + dc);
		officeGridSelectRange(anchor.r, anchor.c, cornerR, cornerC);
		officeGridFocusGrid();
		return;
	}
	var rr = Math.max(0, Math.min((Number(cell.r) || 0) + dr, Math.max(0, dims.rowCount - 1)));
	var cc = Math.max(0, Math.min((Number(cell.c) || 0) + dc, Math.max(0, dims.colCount - 1)));
	if (dr) {
		var guardR = 0;
		while (guardR++ < 5000 && officeGridRowHidden(dims.sheet, rr)) {
			var nextR = rr + (dr > 0 ? 1 : -1);
			if (nextR < 0 || nextR >= dims.rowCount) { break; }
			rr = nextR;
		}
	}
	if (dc) {
		var guardC = 0;
		while (guardC++ < 500 && officeGridColHidden(dims.sheet, cc)) {
			var nextC = cc + (dc > 0 ? 1 : -1);
			if (nextC < 0 || nextC >= dims.colCount) { break; }
			cc = nextC;
		}
	}
	officeGridSelect(rr, cc);
	officeGridFocusGrid();
}

function officeGridStartEdit(initial) {
	var state = officeSheetEdit;
	if (!state) { return false; }
	var editor = officePick('#office_grid_mount .office_grid_editor');
	if (!editor.length) {
		officeGridRender();
		editor = officePick('#office_grid_mount .office_grid_editor');
		if (!editor.length) { return false; }
	}
	var dims = officeGridDims();
	var cell = state.activeCell || { r: 0, c: 0 };
	var startMerge = officeGridMergeAt(dims.sheet, Number(cell.r) || 0, Number(cell.c) || 0);
	if (startMerge && !((Number(cell.r) || 0) === startMerge.r1 && (Number(cell.c) || 0) === startMerge.c1)) {
		officeStatus(jawnosT('That cell is part of a merged range; edit the top-left cell.'), true);
		return false;
	}
	var row = dims.rows[cell.r] || [];
	var current = Array.isArray(row) ? (typeof officeFormulaEditorText == 'function' ? officeFormulaEditorText(row[cell.c]) : officeGridCellText(row[cell.c])) : '';
	state.editing = true;
	editor.val(initial !== undefined ? String(initial) : current);
	editor.show();
	officeGridPositionEditor();
	try {
		editor[0].focus();
		if (initial !== undefined && editor[0].setSelectionRange) {
			var caret = String(editor.val() || '').length;
			editor[0].setSelectionRange(caret, caret);
		}
		else if (editor[0].select) { editor[0].select(); }
	}
	catch (e) {
		editor.trigger('focus');
	}
	return true;
}

function officeGridFinishEdit(cancel, dr, dc) {
	var state = officeSheetEdit;
	if (!state || !state.editing) { return false; }
	var editor = officePick('#office_grid_mount .office_grid_editor');
	if (!editor.length) {
		state.editing = false;
		return false;
	}
	var value = editor.val();
	var text = String(value === undefined || value === null ? '' : value);
	var r = Number(state.activeCell && state.activeCell.r) || 0;
	var c = Number(state.activeCell && state.activeCell.c) || 0;
	state.editing = false;
	editor.hide();
	if (cancel) {
		officeGridRenderPanes();
		officeGridFocusGrid();
		return true;
	}
	var sheet = officeGridActiveSheet();
	if (!sheet) { return false; }
	var oldCell = officeGridRawCell(r, c);
	var newCell = (typeof officeFormulaCellFromText == 'function') ? officeFormulaCellFromText(text, oldCell) : text;
	var cellChanged = officeGridSetCell(r, c, newCell);
	var recalcChanged = 0;
	if (typeof officeFormulaRecalc == 'function') {
		var recalc = officeFormulaRecalc(state.model, officeGridWithClock({ dirty: [{ sheet: state.activeSheet, r: r, c: c }] }));
		recalcChanged = officeGridRecalcCount(recalc && recalc.changed);
	}
	if (cellChanged) {
		var newFormula = (newCell && typeof newCell === 'object' && typeof newCell.f === 'string') ? newCell.f : '';
		var isNewFormula = (typeof officeFormulaIsFormula == 'function')
			? officeFormulaIsFormula(newCell)
			: (newFormula.charAt(0) === '=');
		if (isNewFormula && newFormula.indexOf('->') !== -1
			&& officeGridFormulaHasUnknownVariable(newFormula)
			&& typeof officeGridFetchVariables == 'function') {
			// A token this fetch has not seen: fetching recalcs on success.
			officeGridFetchVariables();
		}
	}
	if (cellChanged || recalcChanged > 0) { officeGridMarkDirty(); }
	if (dr || dc) {
		officeGridMove(dr, dc);
	}
	else {
		officeGridRenderPanes();
		officeGridFocusGrid();
	}
	return true;
}

function officeGridCommitActive() {
	if (!officeSheetEdit || !officeSheetEdit.editing) { return false; }
	return officeGridFinishEdit(false, 0, 0);
}

function officeGridCancelEdit() {
	if (!officeSheetEdit || !officeSheetEdit.editing) { return false; }
	return officeGridFinishEdit(true, 0, 0);
}

function officeGridKeyName(code) {
	var n = Number(code) || 0;
	switch (n) {
		case 9: return 'Tab';
		case 13: return 'Enter';
		case 27: return 'Escape';
		case 32: return ' ';
		case 37: return 'ArrowLeft';
		case 38: return 'ArrowUp';
		case 39: return 'ArrowRight';
		case 40: return 'ArrowDown';
		case 46: return 'Delete';
		case 113: return 'F2';
		default:
			if (n >= 48 && n <= 90) { return String.fromCharCode(n); }
			return '';
	}
}

function officeGridCellFromText(text, oldCell) {
	if (typeof officeFormulaCellFromText == 'function') { return officeFormulaCellFromText(text, oldCell); }
	return text;
}

function officeGridClipboardHas() {
	return !!(officeGridClipboard && (officeGridClipboard.cell != null || officeGridClipboard.text));
}

// Mirror of the house bo_copy_text pattern: async clipboard, then a hidden
// textarea + execCommand('copy') fallback. Calls done(ok) exactly once.
function officeGridSystemCopy(text, done) {
	var finished = false;
	var finish = function(ok) {
		if (finished) { return; }
		finished = true;
		if (typeof done == 'function') { done(!!ok); }
	};
	var fallback = function() {
		var ta = $('<textarea>').val(text).css({ position: 'fixed', opacity: 0, top: 0, left: 0 });
		$('body').append(ta);
		var ok = false;
		try {
			ta[0].select();
			ok = document.execCommand('copy');
		}
		catch (e) { ok = false; }
		ta.remove();
		finish(ok);
	};
	if (typeof navigator !== 'undefined' && navigator.clipboard && navigator.clipboard.writeText) {
		try {
			var pending = navigator.clipboard.writeText(text);
			if (pending && typeof pending.then == 'function') {
				pending.then(function() { finish(true); }, fallback);
			}
			else { finish(true); }
		}
		catch (e) { fallback(); }
	}
	else { fallback(); }
}

function officeGridCopyAction(cut) {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (state.editing) { officeGridCommitActive(); }
	state = officeSheetEdit;
	if (!state) { return; }
	// A dragged/Shift-selected range copies as a block: TSV for the system
	// clipboard, cloned cells for the internal one (formulas ride along).
	if (officeGridSelectionHasRange()) {
		var sel = state.selection;
		var rangeCells = [];
		var tsvLines = [];
		for (var rr = sel.r1; rr <= sel.r2; rr++) {
			var rowCells = [];
			var rowText = [];
			for (var cc = sel.c1; cc <= sel.c2; cc++) {
				var rawRange = officeGridRawCell(rr, cc);
				rowCells.push((rawRange !== undefined && rawRange !== null && rawRange !== '') ? officeGridCloneCell(rawRange) : '');
				rowText.push(String(officeGridDisplayText(rawRange, rr, cc) || '').replace(/[\t\n\r]/g, ' '));
			}
			rangeCells.push(rowCells);
			tsvLines.push(rowText.join('\t'));
		}
		var anchorRaw = officeGridRawCell(sel.r1, sel.c1);
		officeGridClipboard = {
			cell: (anchorRaw !== undefined && anchorRaw !== null && anchorRaw !== '') ? officeGridCloneCell(anchorRaw) : null,
			text: tsvLines.join('\n'),
			range: { rows: rangeCells, r1: sel.r1, c1: sel.c1 },
			source: { sheet: state.activeSheet, r: sel.r1, c: sel.c1 },
			cut: !!cut
		};
		officeGridSystemCopy(tsvLines.join('\n'), function(ok) {
			officeStatus(ok ? jawnosT('Copied.') : jawnosT('Copied to the Office clipboard.'));
		});
		if (cut) {
			var cutDirty = [];
			for (var cr2 = sel.r1; cr2 <= sel.r2; cr2++) {
				for (var cc2 = sel.c1; cc2 <= sel.c2; cc2++) {
					if (officeGridSetCell(cr2, cc2, '')) { cutDirty.push({ sheet: state.activeSheet, r: cr2, c: cc2 }); }
				}
			}
			var cutRecalc = cutDirty.length ? officeGridRecalcDirty(cutDirty) : 0;
			if (cutDirty.length || cutRecalc > 0) { officeGridMarkDirty(); }
			officeGridRenderPanes();
		}
		return;
	}
	var cellPos = state.activeCell || { r: 0, c: 0 };
	var r = Number(cellPos.r) || 0;
	var c = Number(cellPos.c) || 0;
	var raw = officeGridRawCell(r, c);
	var text = officeGridEditorTextFor(raw);
	var cellClone = null;
	if (raw !== undefined && raw !== null && raw !== '') { cellClone = officeGridCloneCell(raw); }
	officeGridClipboard = {
		cell: cellClone,
		text: text,
		source: { sheet: state.activeSheet, r: r, c: c },
		cut: !!cut
	};
	var display = officeGridDisplayText(raw, r, c);
	officeGridSystemCopy(display, function(ok) {
		officeStatus(ok ? jawnosT('Copied.') : jawnosT('Copied to the Office clipboard.'));
	});
	if (cut) {
		var changed = officeGridSetCell(r, c, '');
		var dirty = changed ? [{ sheet: state.activeSheet, r: r, c: c }] : [];
		var recalcChanged = dirty.length ? officeGridRecalcDirty(dirty) : 0;
		if (changed || recalcChanged > 0) { officeGridMarkDirty(); }
		officeGridRenderPanes();
	}
}

function officeGridDistributeText(text) {
	var state = officeSheetEdit;
	if (!state) { return false; }
	if (!text) {
		officeStatus(jawnosT('Paste is not available here; copy a cell first.'), true);
		return false;
	}
	var cellPos = state.activeCell || { r: 0, c: 0 };
	var anchorR = Number(cellPos.r) || 0;
	var anchorC = Number(cellPos.c) || 0;
	var lines = String(text).split(/\r\n|\r|\n/);
	if (lines.length && lines[lines.length - 1] === '') { lines.pop(); }
	var dirty = [];
	var changedAny = false;
	var truncated = false;
	for (var rowIdx = 0; rowIdx < lines.length; rowIdx++) {
		var targetR = anchorR + rowIdx;
		if (targetR > 50000) { truncated = true; break; }
		var tokens = String(lines[rowIdx]).split('\t');
		for (var colIdx = 0; colIdx < tokens.length; colIdx++) {
			var targetC = anchorC + colIdx;
			if (targetC > 500) { truncated = true; break; }
			var oldRaw = officeGridRawCell(targetR, targetC);
			var newCell = officeGridCellFromText(tokens[colIdx], oldRaw);
			if (officeGridSetCell(targetR, targetC, newCell)) {
				dirty.push({ sheet: state.activeSheet, r: targetR, c: targetC });
				changedAny = true;
			}
		}
		if (truncated) { break; }
	}
	var recalcChanged = dirty.length ? officeGridRecalcDirty(dirty) : 0;
	if (changedAny || recalcChanged > 0) { officeGridMarkDirty(); }
	officeGridRenderPanes();
	if (truncated) { officeStatus(jawnosT('Paste was truncated.'), true); }
	return true;
}

function officeGridPasteAction() {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (state.editing) { officeGridCommitActive(); }
	state = officeSheetEdit;
	if (!state) { return; }
	if (officeGridClipboard && officeGridClipboard.range && Array.isArray(officeGridClipboard.range.rows)) {
		var rangePos = state.activeCell || { r: 0, c: 0 };
		var baseR = Number(rangePos.r) || 0;
		var baseC = Number(rangePos.c) || 0;
		var rangeDirty = [];
		var rangeChanged = false;
		officeGridClipboard.range.rows.forEach(function(rowCells, ri2) {
			(rowCells || []).forEach(function(clone, ci2) {
				var targetR2 = baseR + ri2;
				var targetC2 = baseC + ci2;
				if (targetR2 > 50000 || targetC2 > 500) { return; }
				var pasted = (clone === '') ? '' : officeGridCloneCell(clone);
				if (officeGridSetCell(targetR2, targetC2, pasted)) {
					rangeDirty.push({ sheet: state.activeSheet, r: targetR2, c: targetC2 });
					rangeChanged = true;
				}
			});
		});
		if (officeGridClipboard.cut && officeGridClipboard.source && officeGridClipboard.source.sheet === state.activeSheet &&
				!(officeGridClipboard.source.r === baseR && officeGridClipboard.source.c === baseC)) {
			// Cut source rectangle: recompute from the stored block size.
			var blockH = officeGridClipboard.range.rows.length;
			var blockW = blockH && officeGridClipboard.range.rows[0] ? officeGridClipboard.range.rows[0].length : 0;
			for (var sr2 = officeGridClipboard.source.r; sr2 < officeGridClipboard.source.r + blockH; sr2++) {
				for (var sc2 = officeGridClipboard.source.c; sc2 < officeGridClipboard.source.c + blockW; sc2++) {
					if (sr2 >= baseR && sr2 < baseR + blockH && sc2 >= baseC && sc2 < baseC + blockW) { continue; }
					if (officeGridSetCell(sr2, sc2, '')) {
						rangeDirty.push({ sheet: state.activeSheet, r: sr2, c: sc2 });
						rangeChanged = true;
					}
				}
			}
		}
		officeGridClipboard.cut = false;
		var rangeRecalc = rangeDirty.length ? officeGridRecalcDirty(rangeDirty) : 0;
		if (rangeChanged || rangeRecalc > 0) { officeGridMarkDirty(); }
		officeGridRenderPanes();
		return;
	}
	if (officeGridClipboard && (officeGridClipboard.cell != null || officeGridClipboard.text)) {
		var cellPos = state.activeCell || { r: 0, c: 0 };
		var r = Number(cellPos.r) || 0;
		var c = Number(cellPos.c) || 0;
		var oldRaw = officeGridRawCell(r, c);
		var newCell = (officeGridClipboard.cell != null)
			? officeGridCloneCell(officeGridClipboard.cell)
			: officeGridCellFromText(officeGridClipboard.text, oldRaw);
		var dirty = [];
		var changedAny = false;
		if (officeGridSetCell(r, c, newCell)) {
			dirty.push({ sheet: state.activeSheet, r: r, c: c });
			changedAny = true;
		}
		if (officeGridClipboard.cut && officeGridClipboard.source) {
			var source = officeGridClipboard.source;
			if (!(source.sheet === state.activeSheet && source.r === r && source.c === c)) {
				if (officeGridSetCell(source.r, source.c, '', source.sheet)) {
					dirty.push({ sheet: source.sheet, r: source.r, c: source.c });
					changedAny = true;
				}
			}
		}
		officeGridClipboard.cut = false;
		var recalcChanged = dirty.length ? officeGridRecalcDirty(dirty) : 0;
		if (changedAny || recalcChanged > 0) { officeGridMarkDirty(); }
		officeGridRenderPanes();
		return;
	}
	if (typeof navigator !== 'undefined' && navigator.clipboard && navigator.clipboard.readText) {
		try {
			var pending = navigator.clipboard.readText();
			if (pending && typeof pending.then == 'function') {
				pending.then(function(text) {
					officeGridDistributeText(text);
				}, function() {
					officeStatus(jawnosT('Paste is not available here; copy a cell first.'), true);
				});
			}
			else if (typeof pending == 'string') { officeGridDistributeText(pending); }
			else { officeStatus(jawnosT('Paste is not available here; copy a cell first.'), true); }
		}
		catch (e) {
			officeStatus(jawnosT('Paste is not available here; copy a cell first.'), true);
		}
		return;
	}
	officeStatus(jawnosT('Paste is not available here; copy a cell first.'), true);
}

function officeGridDeleteActive() {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (state.editing) { officeGridCommitActive(); }
	state = officeSheetEdit;
	if (!state) { return; }
	var cellPos = state.activeCell || { r: 0, c: 0 };
	var r = Number(cellPos.r) || 0;
	var c = Number(cellPos.c) || 0;
	if (officeGridSelectionHasRange()) {
		var rangeSel = state.selection;
		var rangeDirty = [];
		for (var dr2 = rangeSel.r1; dr2 <= rangeSel.r2; dr2++) {
			for (var dc2 = rangeSel.c1; dc2 <= rangeSel.c2; dc2++) {
				if (officeGridSetCell(dr2, dc2, '')) { rangeDirty.push({ sheet: state.activeSheet, r: dr2, c: dc2 }); }
			}
		}
		var rangeRecalc = rangeDirty.length ? officeGridRecalcDirty(rangeDirty) : 0;
		if (rangeDirty.length || rangeRecalc > 0) { officeGridMarkDirty(); }
		officeGridRenderPanes();
		return;
	}
	var deleteMerge = officeGridMergeAt(officeGridActiveSheet(), r, c);
	if (deleteMerge && !(r === deleteMerge.r1 && c === deleteMerge.c1)) {
		officeStatus(jawnosT('That cell is part of a merged range; edit the top-left cell.'), true);
		return;
	}
	var changed = officeGridSetCell(r, c, '');
	var dirty = changed ? [{ sheet: state.activeSheet, r: r, c: c }] : [];
	var recalcChanged = dirty.length ? officeGridRecalcDirty(dirty) : 0;
	if (changed || recalcChanged > 0) { officeGridMarkDirty(); }
	officeGridRenderPanes();
}

// Insert/delete whole rows and columns (the context menu's Insert/Delete
// submenus). Merges spanning the cut expand (insert) or shrink/shift
// (delete); freeze counts follow; the active cell and selection shift with
// the data. Formula references are not rewritten (as elsewhere, formulas
// keep their text), then everything recalculates.

function officeGridShiftSelectionRows(at, delta, isDelete) {
	var state = officeSheetEdit;
	if (!state) { return; }
	var shiftOne = function(v) {
		if (isDelete) { return v > at ? v - 1 : v; }
		return v >= at ? v + delta : v;
	};
	if (state.activeCell) { state.activeCell.r = shiftOne(Number(state.activeCell.r) || 0); }
	if (state.selectionAnchor) { state.selectionAnchor.r = shiftOne(Number(state.selectionAnchor.r) || 0); }
	if (state.selectionCorner) { state.selectionCorner.r = shiftOne(Number(state.selectionCorner.r) || 0); }
	if (state.selection) {
		var sel = state.selection;
		if (isDelete) {
			if (sel.r1 > at) { sel.r1--; sel.r2--; }
			else if (sel.r2 >= at) { sel.r2--; if (sel.r2 < sel.r1) { sel.r2 = sel.r1; } }
		}
		else {
			if (sel.r1 >= at) { sel.r1 += delta; sel.r2 += delta; }
			else if (sel.r2 >= at) { sel.r2 += delta; }
		}
	}
}

function officeGridShiftSelectionCols(at, delta, isDelete) {
	var state = officeSheetEdit;
	if (!state) { return; }
	var shiftOne = function(v) {
		if (isDelete) { return v > at ? v - 1 : v; }
		return v >= at ? v + delta : v;
	};
	if (state.activeCell) { state.activeCell.c = shiftOne(Number(state.activeCell.c) || 0); }
	if (state.selectionAnchor) { state.selectionAnchor.c = shiftOne(Number(state.selectionAnchor.c) || 0); }
	if (state.selectionCorner) { state.selectionCorner.c = shiftOne(Number(state.selectionCorner.c) || 0); }
	if (state.selection) {
		var sel = state.selection;
		if (isDelete) {
			if (sel.c1 > at) { sel.c1--; sel.c2--; }
			else if (sel.c2 >= at) { sel.c2--; if (sel.c2 < sel.c1) { sel.c2 = sel.c1; } }
		}
		else {
			if (sel.c1 >= at) { sel.c1 += delta; sel.c2 += delta; }
			else if (sel.c2 >= at) { sel.c2 += delta; }
		}
	}
}

function officeGridAfterStructureChange() {
	officeGridMarkDirty();
	if (typeof officeGridRecalculate == 'function') { officeGridRecalculate(); }
	else { officeGridRender(); }
}

function officeGridInsertRows(at) {
	var state = officeSheetEdit;
	var sheet = state ? officeGridActiveSheet() : null;
	if (!state || !sheet || !Array.isArray(sheet.rows)) { return false; }
	var rowAt = Math.max(0, Math.min(Math.floor(Number(at) || 0), sheet.rows.length));
	if (sheet.rows.length + 1 > 50000) {
		officeStatus(jawnosT('This sheet already has as many rows as it can hold.'), true);
		return false;
	}
	var newRow = [];
	for (var wc = 0; wc < officeGridSheetWidth(sheet); wc++) { newRow.push(''); }
	sheet.rows.splice(rowAt, 0, newRow);
	if (Array.isArray(sheet.merges)) {
		sheet.merges.forEach(function(m) {
			if (m.r1 >= rowAt) { m.r1++; m.r2++; }
			else if (m.r2 >= rowAt) { m.r2++; }
		});
	}
	if (sheet.freeze && typeof sheet.freeze === 'object' && rowAt <= (Number(sheet.freeze.rows) || 0)) {
		sheet.freeze.rows = Math.min(20, (Number(sheet.freeze.rows) || 0) + 1);
	}
	if (Array.isArray(sheet.hiddenRows)) {
		sheet.hiddenRows = sheet.hiddenRows.map(function(hr) { return hr >= rowAt ? hr + 1 : hr; }).filter(function(hr) { return hr <= 49999; });
		if (!sheet.hiddenRows.length) { delete sheet.hiddenRows; }
	}
	officeGridShiftSelectionRows(rowAt, 1, false);
	officeGridAfterStructureChange();
	return true;
}

function officeGridDeleteRows(at) {
	var state = officeSheetEdit;
	var sheet = state ? officeGridActiveSheet() : null;
	if (!state || !sheet || !Array.isArray(sheet.rows)) { return false; }
	var rowAt = Math.floor(Number(at) || 0);
	if (rowAt < 0 || rowAt >= sheet.rows.length) { return false; }
	sheet.rows.splice(rowAt, 1);
	if (Array.isArray(sheet.merges)) {
		var keptMerges = [];
		sheet.merges.forEach(function(m) {
			if (m.r2 < rowAt) { keptMerges.push(m); return; }
			if (m.r1 > rowAt) { m.r1--; m.r2--; keptMerges.push(m); return; }
			// The cut row is inside the merge: shrink it by one row.
			m.r2--;
			if (m.r2 >= m.r1 && !(m.r1 === m.r2 && m.c1 === m.c2)) { keptMerges.push(m); }
		});
		sheet.merges = keptMerges;
	}
	if (sheet.freeze && typeof sheet.freeze === 'object' && rowAt < (Number(sheet.freeze.rows) || 0)) {
		sheet.freeze.rows = Math.max(0, (Number(sheet.freeze.rows) || 0) - 1);
	}
	if (Array.isArray(sheet.hiddenRows)) {
		sheet.hiddenRows = sheet.hiddenRows.filter(function(hr) { return hr !== rowAt; }).map(function(hr) { return hr > rowAt ? hr - 1 : hr; });
		if (!sheet.hiddenRows.length) { delete sheet.hiddenRows; }
	}
	officeGridShiftSelectionRows(rowAt, 1, true);
	officeGridAfterStructureChange();
	return true;
}

function officeGridInsertCols(at) {
	var state = officeSheetEdit;
	var sheet = state ? officeGridActiveSheet() : null;
	if (!state || !sheet || !Array.isArray(sheet.rows)) { return false; }
	var width = officeGridSheetWidth(sheet);
	var colAt = Math.max(0, Math.min(Math.floor(Number(at) || 0), width));
	if (width + 1 > 500) {
		officeStatus(jawnosT('This sheet already has as many columns as it can hold.'), true);
		return false;
	}
	sheet.rows.forEach(function(row) {
		if (!Array.isArray(row)) { return; }
		while (row.length < colAt) { row.push(''); }
		row.splice(colAt, 0, '');
	});
	if (Array.isArray(sheet.merges)) {
		sheet.merges.forEach(function(m) {
			if (m.c1 >= colAt) { m.c1++; m.c2++; }
			else if (m.c2 >= colAt) { m.c2++; }
		});
	}
	if (Array.isArray(sheet.colWidths) && sheet.colWidths.length > colAt) {
		sheet.colWidths.splice(colAt, 0, null);
	}
	if (sheet.freeze && typeof sheet.freeze === 'object' && colAt <= (Number(sheet.freeze.cols) || 0)) {
		sheet.freeze.cols = Math.min(20, (Number(sheet.freeze.cols) || 0) + 1);
	}
	if (Array.isArray(sheet.hiddenCols)) {
		sheet.hiddenCols = sheet.hiddenCols.map(function(hc) { return hc >= colAt ? hc + 1 : hc; }).filter(function(hc) { return hc <= 499; });
		if (!sheet.hiddenCols.length) { delete sheet.hiddenCols; }
	}
	officeGridShiftSelectionCols(colAt, 1, false);
	officeGridAfterStructureChange();
	return true;
}

function officeGridDeleteCols(at) {
	var state = officeSheetEdit;
	var sheet = state ? officeGridActiveSheet() : null;
	if (!state || !sheet || !Array.isArray(sheet.rows)) { return false; }
	var colAt = Math.floor(Number(at) || 0);
	if (colAt < 0 || colAt >= officeGridSheetWidth(sheet)) { return false; }
	sheet.rows.forEach(function(row) {
		if (Array.isArray(row) && colAt < row.length) { row.splice(colAt, 1); }
	});
	if (Array.isArray(sheet.merges)) {
		var keptMerges = [];
		sheet.merges.forEach(function(m) {
			if (m.c2 < colAt) { keptMerges.push(m); return; }
			if (m.c1 > colAt) { m.c1--; m.c2--; keptMerges.push(m); return; }
			m.c2--;
			if (m.c2 >= m.c1 && !(m.r1 === m.r2 && m.c1 === m.c2)) { keptMerges.push(m); }
		});
		sheet.merges = keptMerges;
	}
	if (Array.isArray(sheet.colWidths) && colAt < sheet.colWidths.length) {
		sheet.colWidths.splice(colAt, 1);
	}
	if (sheet.freeze && typeof sheet.freeze === 'object' && colAt < (Number(sheet.freeze.cols) || 0)) {
		sheet.freeze.cols = Math.max(0, (Number(sheet.freeze.cols) || 0) - 1);
	}
	if (Array.isArray(sheet.hiddenCols)) {
		sheet.hiddenCols = sheet.hiddenCols.filter(function(hc) { return hc !== colAt; }).map(function(hc) { return hc > colAt ? hc - 1 : hc; });
		if (!sheet.hiddenCols.length) { delete sheet.hiddenCols; }
	}
	officeGridShiftSelectionCols(colAt, 1, true);
	officeGridAfterStructureChange();
	return true;
}

function officeGridRewrapCell(raw, patch) {
	var p = patch || {};
	var isFormula = !!(raw && typeof raw === 'object' && !Array.isArray(raw) && typeof raw.f === 'string');
	var isObject = !!(raw && typeof raw === 'object' && !Array.isArray(raw));
	var plainV;
	var fmt = isObject ? raw.fmt : undefined;
	var style = null;
	if (isObject && raw.style && typeof raw.style === 'object' && !Array.isArray(raw.style)) {
		style = officeGridCloneStyle(raw.style);
	}
	if (isFormula) {
		plainV = ('v' in raw) ? raw.v : undefined;
	}
	else if (isObject) {
		plainV = ('v' in raw) ? raw.v : '';
	}
	else {
		plainV = (raw === undefined) ? '' : raw;
	}
	if (plainV === undefined && !isFormula) { plainV = ''; }
	if (p.fmt !== undefined) {
		if (p.fmt === '' || p.fmt === null) { fmt = undefined; }
		else if (typeof p.fmt === 'string') { fmt = p.fmt; }
		else { fmt = undefined; }
	}
	if (p.style !== undefined) {
		if (p.style === null || p.style === 'clear') {
			style = null;
		}
		else if (p.style && typeof p.style === 'object' && !Array.isArray(p.style)) {
			var merged = style ? officeGridCloneStyle(style) : {};
			Object.keys(p.style).forEach(function(key) {
				var value = p.style[key];
				if (value === false || value === null) { delete merged[key]; }
				else { merged[key] = value; }
			});
			style = merged;
		}
		else {
			style = null;
		}
	}
	style = officeGridSanitizeStyle(style);
	if (typeof fmt !== 'string' || fmt === '') { fmt = undefined; }
	if (isFormula) {
		var outFormula = { f: raw.f };
		if ('v' in raw) { outFormula.v = raw.v; }
		if (fmt !== undefined) { outFormula.fmt = fmt; }
		if (style) { outFormula.style = style; }
		return outFormula;
	}
	if (fmt === undefined && !style) {
		return plainV === undefined ? '' : plainV;
	}
	var outPlain = { v: plainV === undefined ? '' : plainV };
	if (fmt !== undefined) { outPlain.fmt = fmt; }
	if (style) { outPlain.style = style; }
	return outPlain;
}

function officeGridApplyFormat(fmt) {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (state.editing) { officeGridCommitActive(); }
	state = officeSheetEdit;
	if (!state) { return; }
	var cellPos = state.activeCell || { r: 0, c: 0 };
	var r = Number(cellPos.r) || 0;
	var c = Number(cellPos.c) || 0;
	var raw = officeGridRawCell(r, c);
	var newCell = officeGridRewrapCell(raw, { fmt: (fmt === undefined || fmt === null) ? '' : fmt });
	if (officeGridSetCell(r, c, newCell)) { officeGridMarkDirty(); }
	officeGridRenderPanes();
}

function officeGridApplyStyle(patch) {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (state.editing) { officeGridCommitActive(); }
	state = officeSheetEdit;
	if (!state) { return; }
	var cellPos = state.activeCell || { r: 0, c: 0 };
	var r = Number(cellPos.r) || 0;
	var c = Number(cellPos.c) || 0;
	var raw = officeGridRawCell(r, c);
	var stylePatch;
	if (patch === 'clear' || patch === null) { stylePatch = null; }
	else if (patch && typeof patch === 'object' && !Array.isArray(patch) && 'style' in patch && Object.keys(patch).length === 1) { stylePatch = patch.style; }
	else { stylePatch = patch; }
	var newCell = officeGridRewrapCell(raw, { style: stylePatch });
	if (officeGridSetCell(r, c, newCell)) { officeGridMarkDirty(); }
	officeGridRenderPanes();
}

function officeGridMergeSlaveCellIsBlank(raw) {
	if (raw === null || raw === undefined || raw === '') { return true; }
	if (typeof officeFormulaIsFormula == 'function' && officeFormulaIsFormula(raw)) { return false; }
	if (raw && typeof raw === 'object' && typeof raw.f === 'string' && raw.f.charAt(0) === '=') { return false; }
	return officeGridCellText(raw) === '';
}

function officeGridTryMerge(r1, c1, r2, c2) {
	var state = officeSheetEdit;
	if (!state || !state.model) { return false; }
	var sheet = officeGridActiveSheet();
	if (!sheet) { return false; }
	var nr1 = Math.trunc(Number(r1));
	var nc1 = Math.trunc(Number(c1));
	var nr2 = Math.trunc(Number(r2));
	var nc2 = Math.trunc(Number(c2));
	if (!isFinite(nr1) || !isFinite(nc1) || !isFinite(nr2) || !isFinite(nc2)) { return false; }
	if (nr1 > nr2) { var t1 = nr1; nr1 = nr2; nr2 = t1; }
	if (nc1 > nc2) { var t2 = nc1; nc1 = nc2; nc2 = t2; }
	if (nr1 < 0 || nc1 < 0 || nr2 > 49999 || nc2 > 499) { return false; }
	if (nr1 === nr2 && nc1 === nc2) { return false; }
	officeGridSanitizeMerges(sheet);
	var existing = Array.isArray(sheet.merges) ? sheet.merges : [];
	var candidate = { r1: nr1, c1: nc1, r2: nr2, c2: nc2 };
	for (var i = 0; i < existing.length; i++) {
		if (officeGridMergesOverlap(candidate, existing[i])) { return false; }
	}
	var freeze = officeGridFreezeOf(sheet);
	if (freeze.rows && nr1 < freeze.rows && nr2 >= freeze.rows) { return false; }
	if (freeze.cols && nc1 < freeze.cols && nc2 >= freeze.cols) { return false; }
	for (var rr = nr1; rr <= nr2; rr++) {
		for (var cc = nc1; cc <= nc2; cc++) {
			if (rr === nr1 && cc === nc1) { continue; }
			if (!officeGridMergeSlaveCellIsBlank(officeGridRawCell(rr, cc))) { return false; }
		}
	}
	var dirty = [{ sheet: state.activeSheet, r: nr1, c: nc1 }];
	for (var sr = nr1; sr <= nr2; sr++) {
		for (var sc = nc1; sc <= nc2; sc++) {
			if (sr === nr1 && sc === nc1) { continue; }
			if (officeGridSetCell(sr, sc, '', state.activeSheet, true)) {
				dirty.push({ sheet: state.activeSheet, r: sr, c: sc });
			}
		}
	}
	if (!Array.isArray(sheet.merges)) { sheet.merges = []; }
	sheet.merges.push(candidate);
	officeGridSanitizeMerges(sheet);
	officeGridRecalcDirty(dirty);
	officeGridMarkDirty();
	officeGridRenderPanes();
	return true;
}

function officeGridUnmerge(r, c) {
	var sheet = officeGridActiveSheet();
	if (!sheet) { return false; }
	var merge = officeGridMergeAt(sheet, Number(r) || 0, Number(c) || 0);
	if (!merge) { return false; }
	if (Array.isArray(sheet.merges)) {
		var idx = sheet.merges.indexOf(merge);
		if (idx >= 0) { sheet.merges.splice(idx, 1); }
	}
	officeGridSanitizeMerges(sheet);
	officeGridMarkDirty();
	officeGridRenderPanes();
	return true;
}

function officeGridApplyFreeze() {
	var state = officeSheetEdit;
	if (!state) { return false; }
	if (state.editing) { officeGridCommitActive(); }
	state = officeSheetEdit;
	if (!state) { return false; }
	var sheet = officeGridActiveSheet();
	if (!sheet) { return false; }
	var cellPos = state.activeCell || { r: 0, c: 0 };
	var fr = Math.min(20, Math.max(0, Math.trunc(Number(cellPos.r) || 0)));
	var fc = Math.min(20, Math.max(0, Math.trunc(Number(cellPos.c) || 0)));
	if (Array.isArray(sheet.merges)) {
		for (var i = 0; i < sheet.merges.length; i++) {
			var m = sheet.merges[i];
			if (!m) { continue; }
			if ((fr && m.r1 < fr && m.r2 >= fr) || (fc && m.c1 < fc && m.c2 >= fc)) {
				officeStatus(jawnosT('A merged range crosses the freeze line.'), true);
				return false;
			}
		}
	}
	if (fr || fc) { sheet.freeze = { rows: fr, cols: fc }; }
	else { delete sheet.freeze; }
	officeGridMarkDirty();
	officeGridRenderPanes();
	return true;
}

function officeGridClearFreeze() {
	var sheet = officeGridActiveSheet();
	if (!sheet) { return false; }
	if ('freeze' in sheet) { delete sheet.freeze; }
	officeGridMarkDirty();
	officeGridRenderPanes();
	return true;
}

function officeGridSelectionRect() {
	var state = officeSheetEdit;
	var cell = (state && state.activeCell) || { r: 0, c: 0 };
	var sel = (state && state.selection) || null;
	if (sel && typeof sel.r1 === 'number') {
		return {
			r1: Math.max(0, Number(sel.r1) || 0), c1: Math.max(0, Number(sel.c1) || 0),
			r2: Math.max(0, Number(sel.r2) || 0), c2: Math.max(0, Number(sel.c2) || 0)
		};
	}
	return { r1: Number(cell.r) || 0, c1: Number(cell.c) || 0, r2: Number(cell.r) || 0, c2: Number(cell.c) || 0 };
}

function officeGridNearestVisibleRow(sheet, r) {
	var dims = (typeof officeGridDims == 'function') ? officeGridDims() : null;
	var limit = Math.max(1, (dims && dims.rowCount) || 1);
	var start = Math.max(0, Math.min(Number(r) || 0, limit - 1));
	for (var rr = start; rr < limit; rr++) { if (!officeGridRowHidden(sheet, rr)) { return rr; } }
	for (var back = start - 1; back >= 0; back--) { if (!officeGridRowHidden(sheet, back)) { return back; } }
	return 0;
}

function officeGridNearestVisibleCol(sheet, c) {
	var dims = (typeof officeGridDims == 'function') ? officeGridDims() : null;
	var limit = Math.max(1, (dims && dims.colCount) || 1);
	var start = Math.max(0, Math.min(Number(c) || 0, limit - 1));
	for (var cc = start; cc < limit; cc++) { if (!officeGridColHidden(sheet, cc)) { return cc; } }
	for (var back = start - 1; back >= 0; back--) { if (!officeGridColHidden(sheet, back)) { return back; } }
	return 0;
}

function officeGridHideSelection(axis) {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (typeof officeGridCommitActive == 'function') { officeGridCommitActive(); }
	state = officeSheetEdit;
	var sheet = state ? officeGridActiveSheet() : null;
	if (!state || !sheet) { return; }
	var rect = officeGridSelectionRect();
	var isCol = (axis === 'col');
	var key = isCol ? 'hiddenCols' : 'hiddenRows';
	var maxIndex = isCol ? 499 : 49999;
	var cap = isCol ? 500 : 5000;
	var clean = (isCol ? officeGridSanitizeHiddenCols(sheet) : officeGridSanitizeHiddenRows(sheet)).slice(0, cap);
	var seen = {};
	clean.forEach(function(n) { seen[n] = true; });
	var lo = isCol ? rect.c1 : rect.r1;
	var hi = isCol ? rect.c2 : rect.r2;
	var added = 0;
	for (var n = Math.max(0, lo); n <= Math.min(maxIndex, hi) && clean.length < cap; n++) {
		if (!seen[n]) { seen[n] = true; clean.push(n); added++; }
	}
	clean.sort(function(a, b) { return a - b; });
	if (clean.length) { sheet[key] = clean; }
	else if (key in sheet) { delete sheet[key]; }
	if (added) {
		var cell = state.activeCell || { r: 0, c: 0 };
		if (isCol) { cell.c = officeGridNearestVisibleCol(sheet, cell.c); }
		else { cell.r = officeGridNearestVisibleRow(sheet, cell.r); }
		state.activeCell = cell;
	}
	officeGridMarkDirty();
	officeGridRenderPanes();
	officeStatus(isCol
		? (added ? jawnosT('Hid the selected columns.') : jawnosT('Those columns are already hidden.'))
		: (added ? jawnosT('Hid the selected rows.') : jawnosT('Those rows are already hidden.')), !added);
}

function officeGridShowHidden(axis) {
	var sheet = officeGridActiveSheet();
	if (!sheet) { return false; }
	var isCol = (axis === 'col');
	var key = isCol ? 'hiddenCols' : 'hiddenRows';
	if (!(key in sheet)) { return false; }
	delete sheet[key];
	officeGridMarkDirty();
	officeGridRenderPanes();
	officeStatus(isCol ? jawnosT('Showing the hidden columns.') : jawnosT('Showing the hidden rows.'));
	return true;
}

function officeGridInsertVariable(name) {
	var state = officeSheetEdit;
	if (!state || !name) { return; }
	var token = String(name) + ';';
	if (state.editing) {
		var editor = officePick('#office_grid_mount .office_grid_editor');
		if (editor.length && editor[0]) {
			var el = editor[0];
			var current = String(el.value || '');
			var start = (typeof el.selectionStart == 'number') ? el.selectionStart : current.length;
			var end = (typeof el.selectionEnd == 'number') ? el.selectionEnd : current.length;
			editor.val(current.slice(0, start) + token + current.slice(end));
			try {
				el.focus();
				if (el.setSelectionRange) { el.setSelectionRange(start + token.length, start + token.length); }
			}
			catch (e) {}
			return;
		}
	}
	var cellPos = state.activeCell || { r: 0, c: 0 };
	var r = Number(cellPos.r) || 0;
	var c = Number(cellPos.c) || 0;
	var raw = officeGridRawCell(r, c);
	var newCell = officeGridCellFromText(officeGridEditorTextFor(raw) + token, raw);
	var changed = officeGridSetCell(r, c, newCell);
	var dirty = changed ? [{ sheet: state.activeSheet, r: r, c: c }] : [];
	var recalcChanged = dirty.length ? officeGridRecalcDirty(dirty) : 0;
	if (changed || recalcChanged > 0) { officeGridMarkDirty(); }
	officeGridRenderPanes();
	officeGridStartEdit(officeGridEditorTextFor(officeGridRawCell(r, c)));
}

function officeGridFormatPresetsFallback() {
	if (typeof officeFormulaFormatPresets == 'function') {
		try {
			var presets = officeFormulaFormatPresets();
			if (Array.isArray(presets) && presets.length) { return presets; }
		}
		catch (e) {}
	}
	return [
		{ name: 'General', fmt: '' },
		{ name: 'Number', fmt: '#,##0.00' },
		{ name: 'Percent', fmt: '0.0%' },
		{ name: 'Date', fmt: 'yyyy-mm-dd' }
	];
}

// officeGridContextMenuCloseFn, officeGridMouseDrag,
// officeGridSuppressClickUntil and officeGridLastCellClick are per window
// accessors from office.js.

function officeGridContextClose() {
	if (officeGridContextMenuCloseFn) {
		var genericClose = officeGridContextMenuCloseFn;
		officeGridContextMenuCloseFn = null;
		try { genericClose(); } catch (e) {}
	}
	if (officeGridContextMenuEl) {
		try { officeGridContextMenuEl.remove(); } catch (e) {}
		officeGridContextMenuEl = null;
	}
	if (officeGridContextPointerHandler) {
		try { document.removeEventListener('pointerdown', officeGridContextPointerHandler, true); } catch (e) {}
		officeGridContextPointerHandler = null;
	}
	if (officeGridContextScrollHandler) {
		try { window.removeEventListener('scroll', officeGridContextScrollHandler, true); } catch (e) {}
		officeGridContextScrollHandler = null;
	}
	$(document).off('.office_grid_context');
	$(window).off('.office_grid_context');
}

function officeGridOpenContextMenu(r, c, clientX, clientY) {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (typeof officeSheetMode !== 'undefined' && officeSheetMode && officeSheetMode !== 'edit') { return; }
	if (!officeGridActiveSheet()) { return; }
	officeGridContextClose();
	var cellPos = state.activeCell || { r: 0, c: 0 };
	if (state.editing && (Number(cellPos.r) !== r || Number(cellPos.c) !== c)) {
		officeGridCommitActive();
		state = officeSheetEdit;
		if (!state) { return; }
	}
	officeGridSelect(r, c);
	state = officeSheetEdit;
	if (!state) { return; }
	var raw = officeGridRawCell(r, c);
	var currentFmt = (raw && typeof raw === 'object' && typeof raw.fmt === 'string') ? raw.fmt : '';
	var activeSheetNow = officeGridActiveSheet();
	var activeMerge = officeGridMergeAt(activeSheetNow, r, c);
	var isMergeSlave = !!(activeMerge && !(r === activeMerge.r1 && c === activeMerge.c1));
	var currentComment = officeGridCommentAt(activeSheetNow, r, c);
	var currentLink = officeGridCellLinkAt(activeSheetNow, r, c);
	var currentStyle = (raw && typeof raw === 'object' && raw.style && typeof raw.style === 'object' && !Array.isArray(raw.style)) ? raw.style : {};
	var freezeNow = officeGridFreezeOf(activeSheetNow);
	var hiddenRowsNow = (activeSheetNow && Array.isArray(activeSheetNow.hiddenRows)) ? activeSheetNow.hiddenRows : [];
	var hiddenColsNow = (activeSheetNow && Array.isArray(activeSheetNow.hiddenCols)) ? activeSheetNow.hiddenCols : [];
	var colorInputValue = function(value) {
		if (typeof value === 'string' && /^#[0-9a-fA-F]{6}$/.test(value)) { return value; }
		if (typeof value === 'string' && /^#[0-9a-fA-F]{3}$/.test(value)) {
			return '#' + value.charAt(1) + value.charAt(1) + value.charAt(2) + value.charAt(2) + value.charAt(3) + value.charAt(3);
		}
		return '#FFFFFF';
	};
	var colourItem = function(label, styleKey) {
		return {
			custom: function(rowEl) {
				rowEl.className = 'office_grid_context_color';
				var labelEl = document.createElement('span');
				labelEl.textContent = label;
				rowEl.appendChild(labelEl);
				var input = document.createElement('input');
				input.type = 'color';
				input.value = colorInputValue(currentStyle[styleKey]);
				if (isMergeSlave) { input.disabled = true; }
				input.addEventListener('change', function() {
					var value = input.value;
					officeCloseContextMenus();
					var patch = {};
					patch[styleKey] = value;
					officeGridApplyStyle(patch);
				});
				rowEl.appendChild(input);
			}
		};
	};
	var canReadSystem = (typeof navigator !== 'undefined' && navigator.clipboard && navigator.clipboard.readText);
	var pasteDisabled = (!officeGridClipboardHas() && !canReadSystem) || isMergeSlave;
	var mergeRightDisabled = isMergeSlave || c >= 499 || (activeMerge && activeMerge.c2 >= 499);
	var mergeDownDisabled = isMergeSlave || r >= 49999 || (activeMerge && activeMerge.r2 >= 49999);
	var freezeDisabled = isMergeSlave || r > 20 || c > 20 || (r === 0 && c === 0);
	var styleToggleItem = function(key, label) {
		return {
			label: label,
			active: !!currentStyle[key],
			disabled: isMergeSlave,
			pick: function() {
				var patch = {};
				patch[key] = currentStyle[key] ? null : true;
				officeGridApplyStyle(patch);
			}
		};
	};
	var spec = [
		{ label: jawnosT('Copy'), pick: function() { officeGridCopyAction(false); } },
		{ label: jawnosT('Cut'), disabled: isMergeSlave, pick: function() { officeGridCopyAction(true); } },
		{ label: jawnosT('Paste'), disabled: pasteDisabled, pick: function() { officeGridPasteAction(); } },
		{
			label: jawnosT('Comment'),
			children: [
				{ label: currentComment ? jawnosT('Edit comment') : jawnosT('Add comment'), pick: function() { officeGridCommentPrompt(r, c); } },
				{ label: jawnosT('Remove comment'), disabled: !currentComment, pick: function() { officeGridCommentSet(r, c, ''); } }
			]
		},
		{
			label: jawnosT('Link'),
			children: [
				{ label: currentLink ? jawnosT('Edit link') : jawnosT('Add link'), pick: function() { officeGridLinkPrompt(r, c); } },
				{ label: jawnosT('Open link'), disabled: !currentLink, pick: function() { officeGridOpenLink(currentLink); } },
				{ label: jawnosT('Remove link'), disabled: !currentLink, pick: function() { officeGridLinkSet(r, c, ''); } }
			]
		},
		{ sep: true },
		{
			label: jawnosT('Format'),
			children: [
				{
					label: jawnosT('Number format'),
					children: officeGridFormatPresetsFallback().map(function(preset) {
						var fmt = (preset && typeof preset.fmt === 'string') ? preset.fmt : '';
						return {
							label: (preset && preset.name) ? String(preset.name) : fmt,
							active: currentFmt === fmt,
							disabled: isMergeSlave,
							pick: function() { officeGridApplyFormat(fmt); }
						};
					})
				},
				styleToggleItem('b', jawnosT('Bold')),
				styleToggleItem('i', jawnosT('Italic')),
				styleToggleItem('u', jawnosT('Underline')),
				styleToggleItem('strike', jawnosT('Strikethrough')),
				{
					label: jawnosT('Align'),
					children: [
						{ label: jawnosT('Align left'), active: currentStyle.align === 'left', disabled: isMergeSlave, pick: function() { officeGridApplyStyle({ align: 'left' }); } },
						{ label: jawnosT('Align center'), active: currentStyle.align === 'center', disabled: isMergeSlave, pick: function() { officeGridApplyStyle({ align: 'center' }); } },
						{ label: jawnosT('Align right'), active: currentStyle.align === 'right', disabled: isMergeSlave, pick: function() { officeGridApplyStyle({ align: 'right' }); } }
					]
				},
				colourItem(jawnosT('Fill colour'), 'fill'),
				colourItem(jawnosT('Text colour'), 'color'),
				{ label: jawnosT('Clear style'), disabled: isMergeSlave, pick: function() { officeGridApplyStyle('clear'); } }
			]
		},
		{
			label: jawnosT('Insert'),
			children: [
				{ label: jawnosT('Row above'), pick: function() { officeGridInsertRows(r); } },
				{ label: jawnosT('Row below'), pick: function() { officeGridInsertRows(r + 1); } },
				{ label: jawnosT('Column left'), pick: function() { officeGridInsertCols(c); } },
				{ label: jawnosT('Column right'), pick: function() { officeGridInsertCols(c + 1); } }
			]
		},
		{
			label: jawnosT('Delete'),
			children: [
				{ label: jawnosT('Selection'), disabled: isMergeSlave, pick: function() { officeGridDeleteActive(); } },
				{ label: jawnosT('Row'), pick: function() { officeGridDeleteRows(r); } },
				{ label: jawnosT('Column'), pick: function() { officeGridDeleteCols(c); } }
			]
		},
		{
			label: jawnosT('Merge'),
			children: [
				{
					label: jawnosT('Merge right'),
					disabled: mergeRightDisabled,
					pick: function() {
						var mergedRight;
						if (activeMerge && r === activeMerge.r1 && c === activeMerge.c1) {
							mergedRight = officeGridTryMerge(activeMerge.r1, activeMerge.c1, activeMerge.r2, activeMerge.c2 + 1);
						}
						else { mergedRight = officeGridTryMerge(r, c, r, c + 1); }
						if (!mergedRight) { officeStatus(jawnosT('Those cells cannot be merged.'), true); }
					}
				},
				{
					label: jawnosT('Merge down'),
					disabled: mergeDownDisabled,
					pick: function() {
						var mergedDown;
						if (activeMerge && r === activeMerge.r1 && c === activeMerge.c1) {
							mergedDown = officeGridTryMerge(activeMerge.r1, activeMerge.c1, activeMerge.r2 + 1, activeMerge.c2);
						}
						else { mergedDown = officeGridTryMerge(r, c, r + 1, c); }
						if (!mergedDown) { officeStatus(jawnosT('Those cells cannot be merged.'), true); }
					}
				},
				{ label: jawnosT('Unmerge'), disabled: !activeMerge, pick: function() { officeGridUnmerge(r, c); } }
			]
		},
		{
			label: jawnosT('Freeze'),
			children: [
				{ label: jawnosT('Freeze panes'), disabled: freezeDisabled, pick: function() { officeGridApplyFreeze(); } },
				{ label: jawnosT('Unfreeze'), disabled: isMergeSlave || !(freezeNow.rows || freezeNow.cols), pick: function() { officeGridClearFreeze(); } }
			]
		},
		{
			label: jawnosT('Hide'),
			children: [
				{ label: jawnosT('Rows'), pick: function() { officeGridHideSelection('row'); } },
				{ label: jawnosT('Columns'), pick: function() { officeGridHideSelection('col'); } },
				{ label: jawnosT('Show hidden rows'), disabled: !hiddenRowsNow.length, pick: function() { officeGridShowHidden('row'); } },
				{ label: jawnosT('Show hidden columns'), disabled: !hiddenColsNow.length, pick: function() { officeGridShowHidden('col'); } }
			]
		}
	];
	var handle = officeOpenContextMenu(clientX, clientY, spec);
	officeGridContextMenuEl = $(handle.el);
	officeGridContextMenuCloseFn = handle.close;
}

function officeGridKeydown(e) {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (typeof officeSheetMode !== 'undefined' && officeSheetMode && officeSheetMode !== 'edit') { return; }
	if (!e) { return; }
	var target = e.target;
	var mount = officePick('#office_grid_mount');
	var inMount = false;
	if (mount.length && target && target.nodeType === 1 && $(target).closest) {
		inMount = $(target).closest('#office_grid_mount').length > 0;
	}
	var activeInMount = false;
	if (mount.length && mount[0] && typeof document !== 'undefined' && document.activeElement && mount[0].contains) {
		activeInMount = mount[0].contains(document.activeElement);
	}
	var isEditor = !!(target && target.nodeType === 1 && $(target).hasClass && $(target).hasClass('office_grid_editor'));
	if (target && target.tagName && (target.tagName === 'INPUT' || target.tagName === 'TEXTAREA' || target.tagName === 'SELECT') && !isEditor) { return; }
	if (!state.editing && target && target.tagName && (target.tagName === 'BUTTON' || target.tagName === 'A') && $(target).closest('#office_grid_mount').length) { return; }
	if (!inMount && !activeInMount && target !== document && !(target && target.tagName === 'BODY')) { return; }
	var prevent = function() { if (e.preventDefault) { e.preventDefault(); } };
	if (e.ctrlKey || e.metaKey || e.altKey) {
		if (!state.editing && !e.altKey) {
			var ctrlKey = String(e.key || '').toLowerCase();
			if (!ctrlKey || ctrlKey.length !== 1) {
				ctrlKey = String(officeGridKeyName(e.keyCode || e.which || 0) || '').toLowerCase();
			}
			if (ctrlKey === 'c') { prevent(); officeGridCopyAction(false); }
			else if (ctrlKey === 'x') { prevent(); officeGridCopyAction(true); }
			else if (ctrlKey === 'v') { prevent(); officeGridPasteAction(); }
		}
		return;
	}
	var key = e.key || officeGridKeyName(e.keyCode || e.which);
	if (key === 'Up') { key = 'ArrowUp'; }
	else if (key === 'Down') { key = 'ArrowDown'; }
	else if (key === 'Left') { key = 'ArrowLeft'; }
	else if (key === 'Right') { key = 'ArrowRight'; }
	else if (key === 'Esc') { key = 'Escape'; }
	else if (key === 'Spacebar') { key = ' '; }
	if (state.editing) {
		if (key === 'Enter') { prevent(); officeGridFinishEdit(false, 1, 0); }
		else if (key === 'Tab') { prevent(); officeGridFinishEdit(false, 0, e.shiftKey ? -1 : 1); }
		else if (key === 'Escape') { prevent(); officeGridCancelEdit(); }
		return;
	}
	if (key === 'ArrowUp') { prevent(); officeGridMove(-1, 0, e.shiftKey); }
	else if (key === 'ArrowDown') { prevent(); officeGridMove(1, 0, e.shiftKey); }
	else if (key === 'ArrowLeft') { prevent(); officeGridMove(0, -1, e.shiftKey); }
	else if (key === 'ArrowRight') { prevent(); officeGridMove(0, 1, e.shiftKey); }
	else if (key === 'Enter' || key === 'F2') { prevent(); officeGridStartEdit(); }
	else if (key === 'Delete') { prevent(); officeGridDeleteActive(); }
	else if (key && key.length === 1) { prevent(); officeGridStartEdit(key); }
}

// Mouse/touch on cells: drag from a cell to select the range between it and
// the cell under the pointer; a still touch/pen press (long-press) opens the
// cell menu. Plain clicks still go through the click handler below (select),
// double-click still edits, and the suppress flag keeps the click that ends
// a drag from collapsing the range it just made.
// The drag/suppress/last-click scratch is per window (office.js accessor), so
// a drag in one Office window cannot swallow the click in another.

$(document).on('pointerdown.office_grid_mouse', '.office_grid_cell', function(e) {
	if (!officeSheetEdit) { return; }
	if (typeof officeSheetMode !== 'undefined' && officeSheetMode && officeSheetMode !== 'edit') { return; }
	if (e.button !== undefined && e.button !== 0) { return; }
	if (e.target && $(e.target).hasClass && $(e.target).hasClass('office_grid_col_handle')) { return; }
	var anchorR = parseInt($(this).attr('data-r'), 10) || 0;
	var anchorC = parseInt($(this).attr('data-c'), 10) || 0;
	var drag = {
		anchorR: anchorR, anchorC: anchorC,
		startX: Number(e.clientX) || 0, startY: Number(e.clientY) || 0,
		dragging: false, longFired: false, timer: null,
		onMove: null, onUp: null
	};
	officeGridMouseDrag = drag;
	var dragPointerType = e.pointerType || (e.originalEvent && e.originalEvent.pointerType) || 'mouse';
	if (dragPointerType !== 'mouse') {
		drag.timer = setTimeout(function() {
			if (officeGridMouseDrag !== drag || drag.dragging) { return; }
			drag.longFired = true;
			officeGridSuppressClickUntil = Date.now() + 600;
			officeGridOpenContextMenu(anchorR, anchorC, drag.startX, drag.startY);
		}, 550);
	}
	drag.onMove = function(moveEvent) {
		if (officeGridMouseDrag !== drag) { return; }
		var dx = (Number(moveEvent.clientX) || 0) - drag.startX;
		var dy = (Number(moveEvent.clientY) || 0) - drag.startY;
		if (!drag.dragging && Math.abs(dx) + Math.abs(dy) > 5) {
			drag.dragging = true;
			if (drag.timer) { clearTimeout(drag.timer); drag.timer = null; }
			if (officeSheetEdit && officeSheetEdit.editing) { officeGridCommitActive(); }
			officeGridSelectRange(anchorR, anchorC, anchorR, anchorC);
		}
		else if (!drag.dragging && (Math.abs(dx) > 12 || Math.abs(dy) > 12)) {
			// The touch is scrolling the grid, not pressing: drop the long-press.
			if (drag.timer) { clearTimeout(drag.timer); drag.timer = null; }
			return;
		}
		if (drag.dragging) {
			var el = null;
			try { el = document.elementFromPoint(Number(moveEvent.clientX) || 0, Number(moveEvent.clientY) || 0); }
			catch (err) { el = null; }
			var cellEl = el && el.closest ? el.closest('.office_grid_cell') : null;
			if (cellEl) {
				var rr = parseInt(cellEl.getAttribute('data-r'), 10) || 0;
				var cc = parseInt(cellEl.getAttribute('data-c'), 10) || 0;
				officeGridSelectRange(anchorR, anchorC, rr, cc);
			}
		}
	};
	drag.onUp = function() {
		$(document).off('pointermove.office_grid_mouse', drag.onMove);
		$(document).off('pointerup.office_grid_mouse', drag.onUp);
		$(document).off('pointercancel.office_grid_mouse', drag.onUp);
		if (drag.timer) { clearTimeout(drag.timer); drag.timer = null; }
		if (drag.dragging || drag.longFired) {
			officeGridSuppressClickUntil = Date.now() + 600;
			officeGridLastCellClick = null;
			officeGridFocusGrid();
		}
		else if (officeSheetEdit && !officeSheetEdit.editing) {
			// Manual double-click: some engines (and synthetic input) never
			// deliver a dblclick event, so two quick presses on one cell
			// enter edit here; the native dblclick handler may also fire,
			// which is harmless (StartEdit on an editing cell is a no-reset
			// focus-and-select... guarded by the editing check).
			var now = Date.now();
			var last = officeGridLastCellClick;
			if (last && last.r === anchorR && last.c === anchorC && now - last.time < 600) {
				officeGridLastCellClick = null;
				// The click event for this press fires right after pointerup
				// and would commit/cancel a just-started edit, so suppress
				// it and start editing on the next tick, after it has passed.
				officeGridSuppressClickUntil = Date.now() + 600;
				var dblR = anchorR;
				var dblC = anchorC;
				setTimeout(function() {
					if (!officeSheetEdit || officeSheetEdit.editing) { return; }
					officeGridSelect(dblR, dblC);
					officeGridStartEdit();
				}, 0);
			}
			else {
				officeGridLastCellClick = { r: anchorR, c: anchorC, time: now };
			}
		}
		if (officeGridMouseDrag === drag) { officeGridMouseDrag = null; }
	};
	$(document).on('pointermove.office_grid_mouse', drag.onMove);
	$(document).on('pointerup.office_grid_mouse', drag.onUp);
	$(document).on('pointercancel.office_grid_mouse', drag.onUp);
});

$(document).on('click', '.office_grid_cell', function(e) {
	if (Date.now() < officeGridSuppressClickUntil) {
		officeGridSuppressClickUntil = 0;
		return;
	}
	if (!officeSheetEdit) { return; }
	var lr = parseInt($(this).attr('data-r'), 10) || 0;
	var lc = parseInt($(this).attr('data-c'), 10) || 0;
	if (e && (e.ctrlKey || e.metaKey)) {
		var lsheet = officeGridActiveSheet();
		var link = officeGridCellLinkAt(lsheet, lr, lc);
		if (link && officeGridOpenLink(link)) {
			if (e.preventDefault) { e.preventDefault(); }
			return;
		}
	}
	if (officeSheetEdit.editing) { officeGridCommitActive(); }
	officeGridSelect(lr, lc);
	officeGridFocusGrid();
});

$(document).on('dblclick', '.office_grid_cell', function() {
	if (!officeSheetEdit) { return; }
	var r = parseInt($(this).attr('data-r'), 10) || 0;
	var c = parseInt($(this).attr('data-c'), 10) || 0;
	officeGridSelect(r, c);
	officeGridStartEdit();
});

$(document).on('click', '.office_grid_sheet_tab', function() {
	var state = officeSheetEdit;
	if (!state) { return; }
	var index = parseInt($(this).attr('data-sheet-index'), 10);
	if (isNaN(index) || index < 0 || !state.model || !Array.isArray(state.model.sheets) || index >= state.model.sheets.length) { return; }
	if (state.editing) { officeGridCommitActive(); }
	state.activeSheet = index;
	state.activeCell = { r: 0, c: 0 };
	state.editing = false;
	officeGridResetScroll = true;
	officeGridRender();
});

$(document).on('keydown.officegrid', function(e) {
	officeGridKeydown(e);
});

$(document).on('contextmenu', '.office_grid_cell, .office_grid_editor', function(e) {
	if (typeof officeSheetEdit == 'undefined' || !officeSheetEdit) { return; }
	if (typeof officeSheetMode !== 'undefined' && officeSheetMode && officeSheetMode !== 'edit') { return; }
	if (!officeGridActiveSheet()) { return; }
	if (e.preventDefault) { e.preventDefault(); }
	// The editor overlay covers the cell being edited, so a right-click there
	// targets the editor, not the cell: take the active cell in that case.
	var r;
	var c;
	if ($(this).hasClass('office_grid_editor')) {
		var activeForMenu = officeSheetEdit.activeCell || { r: 0, c: 0 };
		r = Number(activeForMenu.r) || 0;
		c = Number(activeForMenu.c) || 0;
	}
	else {
		r = parseInt($(this).attr('data-r'), 10) || 0;
		c = parseInt($(this).attr('data-c'), 10) || 0;
	}
	officeGridOpenContextMenu(r, c, e.clientX || 0, e.clientY || 0);
});

$(document).on('paste', '.office_grid_scroll', function(e) {
	var state = officeSheetEdit;
	if (!state || state.editing) { return; }
	if (typeof officeSheetMode !== 'undefined' && officeSheetMode && officeSheetMode !== 'edit') { return; }
	if (e.preventDefault) { e.preventDefault(); }
	var clipboardData = e.clipboardData || (e.originalEvent && e.originalEvent.clipboardData);
	var text = '';
	if (clipboardData && clipboardData.getData) {
		try { text = clipboardData.getData('text') || ''; }
		catch (err) { text = ''; }
	}
	if (text) { officeGridDistributeText(text); }
	else { officeGridPasteAction(); }
});

$(document).on('pointerdown.office_grid_resize_handle', '.office_grid_col_handle', function(e) {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (typeof officeSheetMode !== 'undefined' && officeSheetMode && officeSheetMode !== 'edit') { return; }
	var sheet = officeGridActiveSheet();
	if (!sheet) { return; }
	if (state.editing) { officeGridCommitActive(); }
	state = officeSheetEdit;
	if (!state) { return; }
	sheet = officeGridActiveSheet();
	if (!sheet) { return; }
	if (e.preventDefault) { e.preventDefault(); }
	if (e.stopPropagation) { e.stopPropagation(); }
	var c = parseInt($(this).attr('data-c'), 10);
	if (isNaN(c) || c < 0 || c > 499) { return; }
	var dims = officeGridDims();
	var resolved = officeGridColPrefix(sheet, Math.max(dims.colCount || 0, c + 1));
	var startX = Number(e.clientX) || 0;
	var startW = officeGridPrefixWidthAt(resolved, c);
	var onMove = function(moveEvent) {
		var liveSheet = officeGridActiveSheet();
		if (!liveSheet) { return; }
		if (!Array.isArray(liveSheet.colWidths)) { liveSheet.colWidths = []; }
		while (liveSheet.colWidths.length < c) { liveSheet.colWidths.push(null); }
		if (liveSheet.colWidths.length === c) { liveSheet.colWidths.push(null); }
		var dx = (Number(moveEvent.clientX) || 0) - startX;
		liveSheet.colWidths[c] = officeGridClampInt(startW + dx, 28, 500, startW);
		officeGridResizeCanvas();
		officeGridRenderPanes();
	};
	var onUp = function() {
		$(document).off('pointermove.office_grid_resize');
		$(document).off('pointerup.office_grid_resize');
		var liveSheet = officeGridActiveSheet();
		if (!liveSheet) { return; }
		var finalW = (Array.isArray(liveSheet.colWidths) && liveSheet.colWidths[c] !== null && liveSheet.colWidths[c] !== undefined)
			? Number(liveSheet.colWidths[c])
			: officeGridColW;
		officeGridSanitizeColWidths(liveSheet);
		if (finalW !== startW) { officeGridMarkDirty(); }
		officeGridResizeCanvas();
		officeGridRenderPanes();
	};
	$(document).on('pointermove.office_grid_resize', onMove);
	$(document).on('pointerup.office_grid_resize', onUp);
});

$(document).on('dblclick', '.office_grid_header_cell', function(e) {
	if (!officeSheetEdit) { return; }
	if (e && e.target && $(e.target).hasClass && $(e.target).hasClass('office_grid_col_handle')) { return; }
	var sheet = officeGridActiveSheet();
	if (!sheet) { return; }
	if (officeSheetEdit.editing) { officeGridCommitActive(); }
	sheet = officeGridActiveSheet();
	if (!sheet) { return; }
	var c = parseInt($(this).attr('data-c'), 10);
	if (isNaN(c) || c < 0 || c > 499) { return; }
	if (!Array.isArray(sheet.colWidths) || sheet.colWidths[c] === null || sheet.colWidths[c] === undefined) {
		officeGridResizeCanvas();
		officeGridRenderPanes();
		return;
	}
	sheet.colWidths[c] = null;
	officeGridSanitizeColWidths(sheet);
	officeGridMarkDirty();
	officeGridResizeCanvas();
	officeGridRenderPanes();
});

if (typeof jawnosContextMenuOn == 'function') { jawnosContextMenuOn('.office_grid_cell'); }

// --- the spreadsheet grid: edit a house sheet document in place -------------
// The model is the server's {schema:1, sheets:[{name, rows:[[cell]]}]} with
// the rows kept as the live arrays the document arrived in. Only the cells
// near the scroll position are in the DOM: officeGridWindow picks that slice
// and officeGridRenderPanes draws it (with overscan). Saves are version-
// checked and single-flight: edits mark the state dirty, an autosave follows
// a couple of seconds later, and a 409 keeps the local copy as a conflict
// (nothing is overwritten) until Reload fetches the saved version again.
// officeSheetDocument is owned by 04_sheet.js; this part may assign it.

var officeSheetEdit = null; // {uuid, version, title, model, activeSheet, dirty, saving, queued, conflict, dirtySince, saveTimer, activeCell:{r,c}, editing:bool}
var officeGridRowH = 32;
var officeGridColW = 112;
var officeGridGutterW = 48;
var officeGridHeaderH = 24;
var officeGridWin = null;
var officeGridFrame = 0;
var officeGridPendingSaveCallbacks = [];
var officeGridResetScroll = false;
var officeGridClipboard = null; // {cell:<deep clone raw cell>|null, text:<editor text>, source:{sheet,r,c}|null, cut:bool}
var officeSheetVariables = { list: [], cells: {}, tokens: {} };
var officeSheetVariablesUuid = '';
var officeGridContextMenuEl = null;
var officeGridContextPointerHandler = null;
var officeGridContextScrollHandler = null;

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
		sheet.rows.forEach(function(row) {
			if (!Array.isArray(row)) { return; }
			while (row.length && officeGridCellIsBlank(row[row.length - 1])) { row.pop(); }
		});
		while (sheet.rows.length) {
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
function officeGridWindow(scrollTop, scrollLeft, clientH, clientW, rowCount, colCount) {
	var top = Math.max(0, Number(scrollTop) || 0);
	var left = Math.max(0, Number(scrollLeft) || 0);
	var h = Math.max(0, Number(clientH) || 0);
	var w = Math.max(0, Number(clientW) || 0);
	var rows = Math.max(0, Math.floor(Number(rowCount) || 0));
	var cols = Math.max(0, Math.floor(Number(colCount) || 0));
	if (!rows || !cols) { return { startRow: 0, endRow: 0, startCol: 0, endCol: 0 }; }
	var firstRow = Math.floor(top / officeGridRowH);
	var lastRow = Math.ceil((top + h) / officeGridRowH);
	var firstCol = Math.floor(left / officeGridColW);
	var lastCol = Math.ceil((left + w) / officeGridColW);
	var startRow = Math.max(0, firstRow - 6);
	var startCol = Math.max(0, firstCol - 2);
	if (startRow > rows - 1) { startRow = rows - 1; }
	if (startCol > cols - 1) { startCol = cols - 1; }
	var endRow = Math.min(rows, lastRow + 6);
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
function officeGridSetCell(r, c, newCell, sheetIndex) {
	var state = officeSheetEdit;
	if (!state || !state.model || !Array.isArray(state.model.sheets)) { return false; }
	var idx = (sheetIndex === undefined || sheetIndex === null) ? state.activeSheet : sheetIndex;
	var sheet = state.model.sheets[idx];
	if (!sheet) { return false; }
	if (!Array.isArray(sheet.rows)) { sheet.rows = []; }
	var rr = Math.max(0, Number(r) || 0);
	var cc = Math.max(0, Number(c) || 0);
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
	return {
		sheet: sheet,
		rows: rows,
		width: officeGridSheetWidth(sheet),
		rowCount: rows.length + 1,
		colCount: Math.max(1, officeGridSheetWidth(sheet), (Number(cell.c) || 0) + 1)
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
	officeGridCancelFrame();
	officeGridWin = null;
	officeGridPendingSaveCallbacks = [];
	officeGridResetScroll = false;
	officeSheetVariables = { list: [], cells: {}, tokens: {} };
	officeSheetVariablesUuid = '';
	$('.office_sheet_variables_panel').hide();
	officeSheetEdit = null;
}

// Fetch the document's variables and their resolved per-cell display text.
// A failure leaves the previous (empty) map in place, so tokens show raw.
function officeGridFetchVariables(uuid) {
	var target = uuid || (officeSheetEdit && officeSheetEdit.uuid) || '';
	if (!target) { return; }
	$.ajax({
		url: '/manager/office_app/variables',
		type: 'GET',
		dataType: 'json',
		data: { uuid: target },
		success: function(response) {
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

function officeGridLoadDocument(uuid, onDone) {
	var done = (typeof onDone == 'function') ? onDone : function() {};
	if (!uuid) {
		officeStatus(jawnosT('The saved sheet could not be loaded.'), true);
		done(false);
		return;
	}
	$.ajax({
		url: '/manager/office_app/document',
		type: 'GET',
		dataType: 'json',
		data: { uuid: uuid },
		success: function(response) {
			var doc = (response && response.document) || {};
			var model = response && response.model;
			if (!response || (response.status && response.status !== 'ok') || !model || !Array.isArray(model.sheets) || !model.sheets.length) {
				officeStatus((response && response.error) || jawnosT('The saved sheet could not be loaded.'), true);
				done(false);
				return;
			}
			model.sheets.forEach(function(sheet, i) {
				if (!sheet || typeof sheet !== 'object') { return; }
				if (!Array.isArray(sheet.rows)) { sheet.rows = []; }
				sheet.rows.forEach(function(row, r) {
					if (!Array.isArray(row)) { sheet.rows[r] = []; }
				});
				if (typeof sheet.name !== 'string' || !sheet.name) {
					sheet.name = (sheet.name !== undefined && sheet.name !== null && sheet.name !== '') ? String(sheet.name) : ('Sheet ' + (i + 1));
				}
			});
			// A fresh document replaces any grid state (and its timers).
			officeGridClose();
			officeSheetEdit = {
				uuid: doc.uuid || uuid,
				version: doc.version !== undefined ? doc.version : (response.version !== undefined ? response.version : ''),
				title: doc.title || '',
				model: model,
				activeSheet: 0,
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
			var picker = $('.office_sheet_docs');
			if (picker.length) { picker.val(officeSheetEdit.uuid); }
			var loadedState = officeSheetEdit;
			var loadedUuid = loadedState ? loadedState.uuid : uuid;
			var loadedModel = model;
			officeGridFetchVariables(loadedUuid);
			setTimeout(function() {
				if (!officeSheetEdit || officeSheetEdit !== loadedState || officeSheetEdit.uuid !== loadedUuid || !loadedModel) { return; }
				if (typeof officeFormulaRecalc != 'function') { return; }
				var res = officeFormulaRecalc(loadedModel, officeGridWithClock({ full: true }));
				if (res && res.changed > 0) { officeGridRender(); }
				if (officeGridRecalcCount(res && res.errors) > 0 || officeGridRecalcCount(res && res.cycles) > 0) {
					officeStatus(jawnosT('Some formulas do not calculate.'), true);
				}
			}, 0);
			done(true);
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
	if (!state || state.conflict || state.saving || !state.dirty) { return; }
	officeGridClearSaveTimer(state);
	if (state.dirtySince && Date.now() - state.dirtySince >= 10000) {
		officeGridSave(false);
		return;
	}
	state.saveTimer = setTimeout(function() {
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
	var button = $('.office_sheet_save');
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
		$('.office_sheet_reload').show();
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
	var done = (typeof onDone == 'function') ? onDone : function() {};
	var state = officeSheetEdit;
	if (!state) { done(false); return; }
	if (state.conflict) { done(false); return; }
	if (state.saving) {
		officeGridPendingSaveCallbacks.push(done);
		if (state.dirty) { state.queued = true; state.queuedDirty = true; }
		return;
	}
	if (!manual && !state.dirty) { done(true); return; }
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
				officeGridScheduleSave();
			}
			else {
				state.dirty = false;
				state.dirtySince = null;
				officeGridCallSaveCallbacks(waiting, true);
			}
		},
		error: function(xhr) {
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
		$('.office_sheet_reload').hide();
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
	var editor = $('#office_grid_mount .office_grid_editor');
	if (!state || !editor.length) { return; }
	var cell = state.activeCell || { r: 0, c: 0 };
	editor.css({
		left: (officeGridGutterW + (Number(cell.c) || 0) * officeGridColW) + 'px',
		top: (officeGridHeaderH + (Number(cell.r) || 0) * officeGridRowH) + 'px',
		width: officeGridColW + 'px',
		height: officeGridRowH + 'px'
	});
}

function officeGridPositionPanes(win, scrollTop, scrollLeft) {
	var mount = $('#office_grid_mount');
	if (!mount.length || !win) { return; }
	mount.find('.office_grid_header_pane').css({
		left: (officeGridGutterW + win.startCol * officeGridColW) + 'px',
		top: scrollTop + 'px',
		width: ((win.endCol - win.startCol) * officeGridColW) + 'px',
		height: officeGridHeaderH + 'px'
	});
	mount.find('.office_grid_gutter_pane').css({
		left: scrollLeft + 'px',
		top: (officeGridHeaderH + win.startRow * officeGridRowH) + 'px',
		width: officeGridGutterW + 'px',
		height: ((win.endRow - win.startRow) * officeGridRowH) + 'px'
	});
	mount.find('.office_grid_corner').css({
		left: scrollLeft + 'px',
		top: scrollTop + 'px',
		width: officeGridGutterW + 'px',
		height: officeGridHeaderH + 'px'
	});
	mount.find('.office_grid_cells_pane').css({
		left: (officeGridGutterW + win.startCol * officeGridColW) + 'px',
		top: (officeGridHeaderH + win.startRow * officeGridRowH) + 'px',
		width: ((win.endCol - win.startCol) * officeGridColW) + 'px',
		height: ((win.endRow - win.startRow) * officeGridRowH) + 'px'
	});
}

function officeGridResizeCanvas() {
	var canvas = $('#office_grid_mount .office_grid_canvas');
	if (!canvas.length) { return; }
	var dims = officeGridDims();
	if (!dims.sheet) { return; }
	canvas.css({
		width: (officeGridGutterW + dims.colCount * officeGridColW) + 'px',
		height: (officeGridHeaderH + dims.rowCount * officeGridRowH) + 'px'
	});
}

function officeGridRenderPanes() {
	var state = officeSheetEdit;
	if (!state) { return; }
	var mount = $('#office_grid_mount');
	if (!mount.length) { return; }
	var scroll = mount.find('.office_grid_scroll');
	if (!scroll.length) { return; }
	var dims = officeGridDims();
	if (!dims.sheet) { return; }
	var scrollTop = scroll.scrollTop() || 0;
	var scrollLeft = scroll.scrollLeft() || 0;
	var clientH = (scroll[0] && scroll[0].clientHeight) || 400;
	var clientW = (scroll[0] && scroll[0].clientWidth) || 600;
	var win = officeGridWindow(scrollTop, scrollLeft, clientH, clientW, dims.rowCount, dims.colCount);
	officeGridWin = win;
	officeGridResizeCanvas();
	officeGridPositionPanes(win, scrollTop, scrollLeft);
	var header = mount.find('.office_grid_header_pane').empty();
	for (var c = win.startCol; c < win.endCol; c++) {
		$('<div class="office_grid_header_cell"></div>')
			.text(officeGridColumnLabel(c))
			.css({ left: ((c - win.startCol) * officeGridColW) + 'px', top: '0px', width: officeGridColW + 'px', height: officeGridHeaderH + 'px' })
			.appendTo(header);
	}
	var gutter = mount.find('.office_grid_gutter_pane').empty();
	for (var r = win.startRow; r < win.endRow; r++) {
		$('<div class="office_grid_gutter_cell"></div>')
			.text(String(r + 1))
			.css({ left: '0px', top: ((r - win.startRow) * officeGridRowH) + 'px', width: officeGridGutterW + 'px', height: officeGridRowH + 'px' })
			.appendTo(gutter);
	}
	var active = state.activeCell || { r: 0, c: 0 };
	var pane = mount.find('.office_grid_cells_pane').empty();
	for (var rr = win.startRow; rr < win.endRow; rr++) {
		var row = dims.rows[rr] || [];
		for (var cc = win.startCol; cc < win.endCol; cc++) {
			var rawCell = Array.isArray(row) ? row[cc] : undefined;
			var cellValue = Array.isArray(row) ? officeGridDisplayText(row[cc], rr, cc) : '';
			var cell = $('<div class="office_grid_cell"></div>')
				.text(cellValue)
				.attr({ 'data-r': rr, 'data-c': cc, tabindex: '-1' })
				.toggleClass('selected', rr === active.r && cc === active.c)
				.toggleClass('office_grid_cycle', !!(rawCell && typeof officeFormulaIsFormula == 'function' && officeFormulaIsFormula(rawCell) && rawCell.v === '#CYCLE!'))
				.css({
					left: ((cc - win.startCol) * officeGridColW) + 'px',
					top: ((rr - win.startRow) * officeGridRowH) + 'px',
					width: officeGridColW + 'px',
					height: officeGridRowH + 'px'
				});
			pane.append(cell);
		}
	}
	officeGridPositionEditor();
}

function officeGridOnScroll() {
	var state = officeSheetEdit;
	if (!state) { return; }
	var mount = $('#office_grid_mount');
	var scroll = mount.find('.office_grid_scroll');
	if (!scroll.length) { return; }
	var scrollTop = scroll.scrollTop() || 0;
	var scrollLeft = scroll.scrollLeft() || 0;
	var dims = officeGridDims();
	var clientH = (scroll[0] && scroll[0].clientHeight) || 400;
	var clientW = (scroll[0] && scroll[0].clientWidth) || 600;
	var win = officeGridWindow(scrollTop, scrollLeft, clientH, clientW, dims.rowCount, dims.colCount);
	var prev = officeGridWin;
	if (prev && win.startRow === prev.startRow && win.endRow === prev.endRow && win.startCol === prev.startCol && win.endCol === prev.endCol) {
		// Same slice: the frozen panes still follow the scroll position.
		officeGridPositionPanes(prev, scrollTop, scrollLeft);
		return;
	}
	// Anchor on the row (and column) at the top of the slice before swapping
	// the panes, then put the scroll position back exactly where it was, so
	// redrawing the window never shifts what is on screen.
	var anchorRow = prev ? prev.startRow : win.startRow;
	var anchorCol = prev ? prev.startCol : win.startCol;
	var anchorOffset = scrollTop - (officeGridHeaderH + anchorRow * officeGridRowH);
	var anchorColOffset = scrollLeft - (officeGridGutterW + anchorCol * officeGridColW);
	officeGridRenderPanes();
	scroll.scrollTop(officeGridHeaderH + anchorRow * officeGridRowH + anchorOffset);
	scroll.scrollLeft(officeGridGutterW + anchorCol * officeGridColW + anchorColOffset);
}

function officeGridScheduleRenderPanes() {
	if (officeGridFrame) { return; }
	var raf = null;
	if (typeof window !== 'undefined' && window.requestAnimationFrame) {
		raf = function(fn) { return window.requestAnimationFrame(fn); };
	}
	else {
		raf = function(fn) { return setTimeout(fn, 16); };
	}
	officeGridFrame = raf(function() {
		officeGridFrame = 0;
		officeGridOnScroll();
	});
}

function officeGridRender() {
	officeGridContextClose();
	var state = officeSheetEdit;
	if (!state || !state.model || !Array.isArray(state.model.sheets)) { return; }
	var mount = $('#office_grid_mount');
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
	var scroll = $('<div class="office_grid_scroll" tabindex="0"></div>');
	var canvas = $('<div class="office_grid_canvas"></div>').css({
		width: (officeGridGutterW + dims.colCount * officeGridColW) + 'px',
		height: (officeGridHeaderH + dims.rowCount * officeGridRowH) + 'px'
	});
	var corner = $('<div class="office_grid_corner"></div>');
	var header = $('<div class="office_grid_header_pane office_grid_header"></div>');
	var gutter = $('<div class="office_grid_gutter_pane office_grid_gutter"></div>');
	var cells = $('<div class="office_grid_cells_pane office_grid_cells"></div>');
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
	canvas.append(corner).append(header).append(gutter).append(cells).append(editor);
	scroll.append(canvas);
	scroll.on('scroll.officegrid', function() { officeGridScheduleRenderPanes(); });
	mount.append(toolbar).append(scroll);
	if (oldTop || oldLeft) {
		scroll.scrollTop(oldTop);
		scroll.scrollLeft(oldLeft);
	}
	officeGridRenderPanes();
}

function officeGridFocusGrid() {
	var scroll = $('#office_grid_mount .office_grid_scroll');
	if (!scroll.length || !scroll[0]) { return; }
	try { scroll[0].focus({ preventScroll: true }); }
	catch (e) { try { scroll[0].focus(); } catch (ignored) {} }
}

function officeGridEnsureVisible(r, c) {
	var scroll = $('#office_grid_mount .office_grid_scroll');
	if (!scroll.length || !scroll[0]) { return; }
	var clientH = scroll[0].clientHeight || 400;
	var clientW = scroll[0].clientWidth || 600;
	var cellTop = officeGridHeaderH + r * officeGridRowH;
	var cellBottom = cellTop + officeGridRowH;
	var cellLeft = officeGridGutterW + c * officeGridColW;
	var cellRight = cellLeft + officeGridColW;
	var top = scroll.scrollTop() || 0;
	var left = scroll.scrollLeft() || 0;
	if (cellTop < top + officeGridHeaderH) { scroll.scrollTop(Math.max(0, cellTop - officeGridHeaderH)); }
	else if (cellBottom > top + clientH) { scroll.scrollTop(Math.max(0, cellBottom - clientH)); }
	if (cellLeft < left + officeGridGutterW) { scroll.scrollLeft(Math.max(0, cellLeft - officeGridGutterW)); }
	else if (cellRight > left + clientW) { scroll.scrollLeft(Math.max(0, cellRight - clientW)); }
}

function officeGridSelect(r, c) {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (state.editing) { officeGridCommitActive(); }
	var dims = officeGridDims();
	var rr = Math.max(0, Math.min(Number(r) || 0, dims.rows.length));
	var cc = Math.max(0, Number(c) || 0);
	state.activeCell = { r: rr, c: cc };
	officeGridResizeCanvas();
	officeGridEnsureVisible(rr, cc);
	officeGridRenderPanes();
}

function officeGridMove(dr, dc) {
	var state = officeSheetEdit;
	if (!state) { return; }
	var dims = officeGridDims();
	var cell = state.activeCell || { r: 0, c: 0 };
	var rr = Math.max(0, Math.min((Number(cell.r) || 0) + dr, dims.rows.length));
	var cc = Math.max(0, (Number(cell.c) || 0) + dc);
	officeGridSelect(rr, cc);
	officeGridFocusGrid();
}

function officeGridStartEdit(initial) {
	var state = officeSheetEdit;
	if (!state) { return false; }
	var editor = $('#office_grid_mount .office_grid_editor');
	if (!editor.length) {
		officeGridRender();
		editor = $('#office_grid_mount .office_grid_editor');
		if (!editor.length) { return false; }
	}
	var dims = officeGridDims();
	var cell = state.activeCell || { r: 0, c: 0 };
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
	var editor = $('#office_grid_mount .office_grid_editor');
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
	var changed = officeGridSetCell(r, c, '');
	var dirty = changed ? [{ sheet: state.activeSheet, r: r, c: c }] : [];
	var recalcChanged = dirty.length ? officeGridRecalcDirty(dirty) : 0;
	if (changed || recalcChanged > 0) { officeGridMarkDirty(); }
	officeGridRenderPanes();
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
	var isFormula = (typeof officeFormulaIsFormula == 'function')
		? officeFormulaIsFormula(raw)
		: !!(raw && typeof raw === 'object' && typeof raw.f === 'string' && raw.f.charAt(0) === '=');
	var rawValue = (raw && typeof raw === 'object') ? (raw.v === undefined ? '' : raw.v) : raw;
	var newCell;
	if (fmt === '' || fmt === undefined || fmt === null) {
		if (isFormula) {
			newCell = { f: raw.f };
			if ('v' in raw) { newCell.v = raw.v; }
		}
		else { newCell = rawValue; }
	}
	else if (isFormula) {
		newCell = { f: raw.f };
		if ('v' in raw) { newCell.v = raw.v; }
		newCell.fmt = fmt;
	}
	else {
		newCell = { v: rawValue === undefined ? '' : rawValue, fmt: fmt };
	}
	if (officeGridSetCell(r, c, newCell)) { officeGridMarkDirty(); }
	officeGridRenderPanes();
}

function officeGridInsertVariable(name) {
	var state = officeSheetEdit;
	if (!state || !name) { return; }
	var token = String(name) + ';';
	if (state.editing) {
		var editor = $('#office_grid_mount .office_grid_editor');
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

function officeGridContextClose() {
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
	var menu = $('<div class="office_grid_context_menu" role="menu"></div>');
	$('<span class="office_grid_context_head"></span>').text(jawnosT('Number format')).appendTo(menu);
	officeGridFormatPresetsFallback().forEach(function(preset) {
		var fmt = (preset && typeof preset.fmt === 'string') ? preset.fmt : '';
		var label = (preset && preset.name) ? String(preset.name) : fmt;
		var item = $('<button type="button" class="office_grid_context_item"></button>')
			.text(label)
			.attr('data-fmt', fmt)
			.toggleClass('active', currentFmt === fmt);
		item.on('click', function() {
			officeGridContextClose();
			officeGridApplyFormat(fmt);
		});
		menu.append(item);
	});
	menu.append($('<div class="office_grid_context_sep"></div>'));
	var canReadSystem = (typeof navigator !== 'undefined' && navigator.clipboard && navigator.clipboard.readText);
	var pasteDisabled = !officeGridClipboardHas() && !canReadSystem;
	var addAction = function(label, action, disabled) {
		var item = $('<button type="button" class="office_grid_context_item"></button>')
			.text(label)
			.attr('data-action', action);
		if (disabled) {
			item.addClass('disabled').attr('aria-disabled', 'true');
		}
		item.on('click', function() {
			var isDisabled = item.hasClass('disabled');
			officeGridContextClose();
			if (isDisabled) { return; }
			if (action === 'copy') { officeGridCopyAction(false); }
			else if (action === 'cut') { officeGridCopyAction(true); }
			else if (action === 'paste') { officeGridPasteAction(); }
			else if (action === 'delete') { officeGridDeleteActive(); }
		});
		menu.append(item);
	};
	addAction(jawnosT('Copy'), 'copy', false);
	addAction(jawnosT('Cut'), 'cut', false);
	addAction(jawnosT('Paste'), 'paste', pasteDisabled);
	addAction(jawnosT('Delete'), 'delete', false);
	$('body').append(menu);
	officeGridContextMenuEl = menu;
	$(document).on('pointerdown.office_grid_context', function(e) {
		if (!officeGridContextMenuEl) { return; }
		var target = e.target;
		if (target && officeGridContextMenuEl[0] && officeGridContextMenuEl[0].contains(target)) { return; }
		officeGridContextClose();
	});
	$(document).on('keydown.office_grid_context', function(e) {
		if (!officeGridContextMenuEl) { return; }
		if (e.key === 'Escape' || e.keyCode === 27 || e.which === 27) {
			officeGridContextClose();
		}
	});
	$(window).on('scroll.office_grid_context', function() { officeGridContextClose(); });
	$(window).on('resize.office_grid_context', function() { officeGridContextClose(); });
	// True capture-phase dismissal: an inner scroll (the grid's own scroller)
	// does not bubble to window, and an outside pointerdown should close
	// before the click it precedes. Removed by officeGridContextClose.
	officeGridContextPointerHandler = function(e) {
		if (!officeGridContextMenuEl) { return; }
		var target = e.target;
		if (target && officeGridContextMenuEl[0] && officeGridContextMenuEl[0].contains(target)) { return; }
		officeGridContextClose();
	};
	officeGridContextScrollHandler = function() { officeGridContextClose(); };
	try { document.addEventListener('pointerdown', officeGridContextPointerHandler, true); } catch (e) {}
	try { window.addEventListener('scroll', officeGridContextScrollHandler, true); } catch (e) {}
	var menuW = (menu[0] && menu[0].offsetWidth) || 170;
	var menuH = (menu[0] && menu[0].offsetHeight) || 200;
	var vw = (typeof window !== 'undefined' && window.innerWidth) || 0;
	var vh = (typeof window !== 'undefined' && window.innerHeight) || 0;
	var x = Math.min(Math.max(Number(clientX) || 0, 6), Math.max(6, vw - menuW - 6));
	var y = Math.min(Math.max(Number(clientY) || 0, 6), Math.max(6, vh - menuH - 6));
	menu.css({ left: x + 'px', top: y + 'px' });
}

function officeGridKeydown(e) {
	var state = officeSheetEdit;
	if (!state) { return; }
	if (typeof officeSheetMode !== 'undefined' && officeSheetMode && officeSheetMode !== 'edit') { return; }
	if (!e) { return; }
	var target = e.target;
	var mount = $('#office_grid_mount');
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
	if (key === 'ArrowUp') { prevent(); officeGridMove(-1, 0); }
	else if (key === 'ArrowDown') { prevent(); officeGridMove(1, 0); }
	else if (key === 'ArrowLeft') { prevent(); officeGridMove(0, -1); }
	else if (key === 'ArrowRight') { prevent(); officeGridMove(0, 1); }
	else if (key === 'Enter' || key === 'F2') { prevent(); officeGridStartEdit(); }
	else if (key === 'Delete') { prevent(); officeGridDeleteActive(); }
	else if (key && key.length === 1) { prevent(); officeGridStartEdit(key); }
}

$(document).on('click', '.office_grid_cell', function() {
	if (!officeSheetEdit) { return; }
	if (officeSheetEdit.editing) { officeGridCommitActive(); }
	var r = parseInt($(this).attr('data-r'), 10) || 0;
	var c = parseInt($(this).attr('data-c'), 10) || 0;
	officeGridSelect(r, c);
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

$(document).on('contextmenu', '.office_grid_cell', function(e) {
	if (typeof officeSheetEdit == 'undefined' || !officeSheetEdit) { return; }
	if (typeof officeSheetMode !== 'undefined' && officeSheetMode && officeSheetMode !== 'edit') { return; }
	if (!officeGridActiveSheet()) { return; }
	if (e.preventDefault) { e.preventDefault(); }
	var r = parseInt($(this).attr('data-r'), 10) || 0;
	var c = parseInt($(this).attr('data-c'), 10) || 0;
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

if (typeof jawnosContextMenuOn == 'function') { jawnosContextMenuOn('.office_grid_cell'); }

// --- the Writer surface: edit a house writer document on the page ---------
// The model is the server's {schema:1, page:{...}, header:[], footer:[],
// blocks:[...]} (see 09_docx.js for the pure parser/exporter). officeWriter-
// Render draws it with createElement/textContent only (never innerHTML from
// the model); a click makes one block (or list item, or a table cell's first
// block) contenteditable, and blur/Escape commits it back to runs. Saves are
// version-checked and single-flight like the grid: edits mark the state
// dirty, an autosave follows a couple of seconds later (10s max-wait), and a
// 409 latches a conflict until Reload. Export DOCX builds the bytes locally
// (09_docx.js) after flushing a dirty save.

// officeWriterEdit, officeWriterEditing, officeWriterPendingSaveCallbacks,
// officeWriterZoom and officeWriterVariables are per window accessors from
// office.js: each Office window owns its Writer editor and its dirty state.

// Ctrl+wheel / pinch zoom on the page (officeAttachPinchZoom, office.js):
// scales the page width in place, no re-render, so caret and scroll hold.
function officeWriterSetZoom(zoom) {
	var z = Math.max(0.4, Math.min(3, Number(zoom) || 1));
	z = Math.round(z * 1000) / 1000;
	if (z === officeWriterZoom) { return; }
	officeWriterZoom = z;
	var page = officeQuery('#office_writer_mount .office_writer_page');
	if (page) {
		var baseW = Number(page.getAttribute('data-base-w')) || 794;
		page.style.width = (baseW * z) + 'px';
		page.style.minWidth = (280 * z) + 'px';
	}
}

function officeWriterMm(value, fallback, allowZero) {
	var n = Number(value);
	if (!isFinite(n)) { return fallback; }
	if (allowZero ? n < 0 : n <= 0) { return fallback; }
	return n;
}

function officeWriterLinkAllowed(href) {
	var h = String(href === undefined || href === null ? '' : href).trim();
	return /^(https?:|mailto:|#)/i.test(h);
}

function officeWriterClose() {
	if (officeWriterEditing) { officeWriterCommitActive(); }
	officeWriterHistorySnapshot();
	if (officeWriterEdit && officeWriterEdit.saveTimer) {
		clearTimeout(officeWriterEdit.saveTimer);
	}
	officeWriterEditing = null;
	officeWriterPendingSaveCallbacks = [];
	officeWriterEdit = null;
}

// --- the unsent draft and the version history --------------------------------
// The Writer body shares the store the IDE and the text-editor upgrader use
// (text_history.js): a draft as it is typed, a version on a pause, on blur, and
// before a save or close, all in IndexedDB. A saved page is named by its uuid,
// so its draft follows the document to any window and survives a reload.
//
// The store is text. The page's paragraphs, headings, quotes and code are its
// words; a list, table, picture or page break is structure, left in place by a
// restore and not carried in the words. A draft is put back only over the same
// body text the page was opened with: a page changed elsewhere keeps the saved
// text, and the draft waits in History rather than overwriting the change.

function officeWriterHistoryKey(state) {
	state = state || officeWriterEdit;
	return (state && state.uuid) ? ('office:' + state.uuid) : '';
}

function officeWriterRunsText(runs) {
	var out = '';
	(Array.isArray(runs) ? runs : []).forEach(function(run) {
		if (run && run.t !== undefined && run.t !== null) { out += String(run.t); }
	});
	return out;
}

// A block the history can carry: one that is only words. Lists, tables,
// pictures, page breaks and placeholders are structure and answer ''.
function officeWriterTextBlock(block) {
	if (!block || typeof block !== 'object') { return false; }
	var type = String(block.type || 'p');
	return type !== 'list' && type !== 'table' && type !== 'image' && type !== 'break' && type !== 'placeholder';
}

function officeWriterBlockText(block, active) {
	if (!officeWriterTextBlock(block)) { return ''; }
	if (active && String(active.blockId) === String(block.id)) {
		return String(active.text == null ? '' : active.text);
	}
	return officeWriterRunsText(block.runs);
}

// The body's words, one line a block. `active` carries the block being typed in
// (its runs are still in the DOM, not yet committed to the model).
function officeWriterHistoryText(model, active) {
	var blocks = (model && Array.isArray(model.blocks)) ? model.blocks : [];
	return blocks.filter(officeWriterTextBlock).map(function(block) {
		return officeWriterBlockText(block, active);
	}).join('\n');
}

// Put words back into the model. A line keeps the block it came from (and so
// its style and inline runs) when the body's shape did not change; otherwise an
// unchanged line finds its old block by its words, and a new line becomes a
// paragraph. Structural blocks stay where they were, so a restore never drops a
// table or a picture.
function officeWriterHistoryBlocks(model, text) {
	var old = (model && Array.isArray(model.blocks)) ? model.blocks : [];
	var lines = String(text == null ? '' : text).replace(/\r\n?/g, '\n').split('\n');
	var sources = old.filter(officeWriterTextBlock);
	var sameShape = sources.length === lines.length;
	var byText = {};
	sources.forEach(function(block) {
		var key = officeWriterBlockText(block);
		if (!Object.prototype.hasOwnProperty.call(byText, key)) { byText[key] = block; }
	});
	var generated = lines.map(function(line, idx) {
		var source = sameShape ? sources[idx] : byText[line];
		if (!source) { return { type: 'p', runs: line ? [{ t: line }] : [] }; }
		var block = {};
		Object.keys(source).forEach(function(key) { block[key] = source[key]; });
		if (officeWriterBlockText(source) !== line) { block.runs = line ? [{ t: line }] : []; }
		return block;
	});
	var max = 0;
	old.concat(generated).forEach(function(block) {
		var m = /^b(\d+)$/.exec(String((block && block.id) || ''));
		if (m) { max = Math.max(max, parseInt(m[1], 10) || 0); }
	});
	var used = {};
	generated.forEach(function(block) {
		var id = block.id ? String(block.id) : '';
		if (id && !used[id]) { used[id] = true; return; }
		max += 1;
		block.id = 'b' + max;
		used[block.id] = true;
	});
	var out = [];
	var cursor = 0;
	old.forEach(function(block) {
		if (!officeWriterTextBlock(block)) { out.push(block); return; }
		if (cursor < generated.length) { out.push(generated[cursor]); cursor += 1; }
	});
	while (cursor < generated.length) { out.push(generated[cursor]); cursor += 1; }
	return out;
}

function officeWriterHistorySnapshot(state) {
	state = state || officeWriterEdit;
	if (!state || typeof jawnosTextSnapshot !== 'function') { return; }
	var key = officeWriterHistoryKey(state);
	var text = officeWriterHistoryText(state.model);
	if (key && text) { jawnosTextSnapshot(key, text, true); }
}

function officeWriterHistoryApply(text) {
	var state = officeWriterEdit;
	if (!state) { return; }
	officeWriterCommitActive();
	state.model.blocks = officeWriterHistoryBlocks(state.model, text);
	state.activeBlockId = null;
	officeWriterMarkDirty();
	officeWriterRender();
}

// A draft from an earlier visit fills the page only over the same body text it
// was typed on. A page whose words moved keeps the saved text and says where
// the draft went.
function officeWriterDraftRestore(state, win) {
	var key = officeWriterHistoryKey(state);
	if (!key || typeof jawnosTextDraftGet !== 'function') { return; }
	var base = state.historyBase || '';
	jawnosTextDraftGet(key, function(rec) {
		if (officeWriterEdit !== state) { return; }
		officeWindowBind(win);
		if (!rec || !rec.text || String(rec.text) === base) { return; }
		if (String(rec.base || '') !== base) {
			officeLocalCopyNotice(
				jawnosT('Unsaved text from an earlier version is kept in History.'),
				key,
				win,
				function () {
					if (typeof jawnosTextDraftClear === 'function') { jawnosTextDraftClear(key); }
				}
			);
			return;
		}
		state.model.blocks = officeWriterHistoryBlocks(state.model, rec.text);
		state.activeBlockId = null;
		state.dirty = true;
		officeWriterRender();
		officeStatus(jawnosT('Restored unsaved text.'), false, win);
	});
}

function officeWriterLoadDocument(uuid, onDone) {
	var win = officeWindowBind();
	var done = (typeof onDone == 'function') ? onDone : function() {};
	if (!uuid) {
		officeStatus(jawnosT('The saved document could not be loaded.'), true, win);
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
			if (!response || (response.status && response.status !== 'ok') || !model || !Array.isArray(model.blocks)) {
				officeStatus((response && response.error) || jawnosT('The saved document could not be loaded.'), true, win);
				done(false);
				return;
			}
			if (!model.page || typeof model.page != 'object') { model.page = {}; }
			if (!Array.isArray(model.header)) { model.header = []; }
			if (!Array.isArray(model.footer)) { model.footer = []; }
			// A fresh document replaces any writer state (and its timers).
			officeWriterClose();
			officeWriterEdit = {
				uuid: doc.uuid || uuid,
				version: doc.version !== undefined ? doc.version : (response.version !== undefined ? response.version : ''),
				title: doc.title || '',
				model: model,
				dirty: false,
				saving: false,
				queued: false,
				queuedDirty: false,
				conflict: false,
				dirtySince: null,
				saveTimer: null,
				activeBlockId: null,
				exporting: false
			};
			var picker = officePick('.office_writer_docs');
			if (picker.length) { picker.val(officeWriterEdit.uuid); }
			if (typeof officeRemember == 'function') { officeRemember('writer', officeWriterEdit.uuid); }
			officeWriterVariables = { list: [], tokens: {} };
			officeWriterEdit.historyBase = officeWriterHistoryText(officeWriterEdit.model);
			if (typeof officeFetchVariables == 'function') {
				var loadedUuid = officeWriterEdit.uuid;
				officeFetchVariables(loadedUuid, function(vars) {
					officeWindowBind(win);
					if (officeWriterEdit && officeWriterEdit.uuid === loadedUuid) {
						officeWriterVariables = vars;
						officeWriterRender();
					}
				});
			}
			officeWriterDraftRestore(officeWriterEdit, win);
			done(true);
		},
		error: function(xhr) {
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The saved document could not be loaded.');
			officeStatus(message, true, win);
			done(false);
		}
	});
}

// A fresh blank page: A4-ish setup and one empty paragraph to type in. New
// (and a plain open that left off on Writer) creates it through the document
// route and opens it with officeWriterBlankOpen below.
function officeWriterBlankModel() {
	return {
		schema: 1,
		page: { wMm: 210, hMm: 297, marginMm: { t: 20, r: 20, b: 20, l: 20 } },
		header: [],
		footer: [],
		blocks: [ { id: 'b1', type: 'p', runs: [] } ]
	};
}

// Open a house Writer document with no loose file behind it: just the editor
// mount the page renders into.
function officeWriterBlankOpen(uuid, onDone) {
	var w = officeWindowBind();
	var done = (typeof onDone == 'function') ? onDone : function() {};
	if (typeof officeGridClose == 'function') { officeGridClose(); }
	if (typeof officeSlidesClose == 'function') { officeSlidesClose(); }
	var body = officePreviewBody(w);
	body.empty();
	body.append($('<div id="office_writer_mount"></div>'));
	if (typeof officeWriterLoadDocument != 'function') {
		officeStatus(jawnosT('The saved document could not be loaded.'), true, w);
		done(false);
		return;
	}
	officeWriterLoadDocument(uuid, function(ok) {
		officeWindowBind(w);
		if (!ok) { done(false); return; }
		if (typeof officeSetHouseSelection == 'function') {
			officeSetHouseSelection('writer', officeWriterEdit ? officeWriterEdit.title : '');
		}
		if (typeof officeWriterRender == 'function') { officeWriterRender(); }
		done(true);
	});
}

// --- canonical runs ---------------------------------------------------------

function officeWriterCanonicalRun(run) {
	var t = (run && run.t !== undefined && run.t !== null) ? String(run.t) : '';
	var out = { t: t };
	if (run && run.b) { out.b = true; }
	if (run && run.i) { out.i = true; }
	if (run && run.u) { out.u = true; }
	if (run && run.s) { out.s = true; }
	if (run && run.sup) { out.sup = true; }
	if (run && run.sub) { out.sub = true; }
	if (run && typeof run.link == 'string' && run.link) { out.link = run.link; }
	return out;
}

function officeWriterCanonicalRuns(runs) {
	var list = Array.isArray(runs) ? runs : [];
	return JSON.stringify(list.map(officeWriterCanonicalRun));
}

function officeWriterRunsEqual(a, b) {
	return officeWriterCanonicalRuns(a) === officeWriterCanonicalRuns(b);
}

// --- finding blocks ---------------------------------------------------------

function officeWriterSearchBlocks(blocks, id) {
	if (!Array.isArray(blocks)) { return null; }
	for (var i = 0; i < blocks.length; i++) {
		var block = blocks[i];
		if (!block || typeof block != 'object') { continue; }
		if (block.id !== undefined && block.id !== null && String(block.id) === String(id)) { return block; }
		if (block.type === 'table' && Array.isArray(block.rows)) {
			for (var r = 0; r < block.rows.length; r++) {
				var row = block.rows[r];
				if (!Array.isArray(row)) { continue; }
				for (var c = 0; c < row.length; c++) {
					var cell = row[c];
					if (cell && Array.isArray(cell.blocks)) {
						var found = officeWriterSearchBlocks(cell.blocks, id);
						if (found) { return found; }
					}
				}
			}
		}
	}
	return null;
}

function officeWriterFindBlockById(id) {
	var state = officeWriterEdit;
	if (!state || !state.model || id === null || id === undefined || id === '') { return null; }
	var containers = [state.model.blocks, state.model.header, state.model.footer];
	for (var i = 0; i < containers.length; i++) {
		var found = officeWriterSearchBlocks(containers[i], id);
		if (found) { return found; }
	}
	return null;
}

// --- rendering --------------------------------------------------------------

function officeWriterWrapRun(node, tag) {
	var el = document.createElement(tag);
	el.appendChild(node);
	return el;
}

// Display shows $variables resolved; raw=true (the edit surface) shows the
// stored tokens, so committing an edit can never bake a value over a token.
function officeWriterRenderRuns(container, runs, raw) {
	var list = Array.isArray(runs) ? runs : [];
	var hasText = false;
	list.forEach(function(run) {
		var runObj = run || {};
		var text = (runObj.t !== undefined && runObj.t !== null) ? String(runObj.t) : '';
		if (!raw && typeof officeVarResolveText == 'function') {
			text = officeVarResolveText(text, (typeof officeWriterVariables !== 'undefined' && officeWriterVariables) ? officeWriterVariables.tokens : {});
		}
		if (text) { hasText = true; }
		var node = document.createTextNode(text);
		if (runObj.b) { node = officeWriterWrapRun(node, 'strong'); }
		if (runObj.i) { node = officeWriterWrapRun(node, 'em'); }
		if (runObj.u) { node = officeWriterWrapRun(node, 'u'); }
		if (runObj.s) { node = officeWriterWrapRun(node, 's'); }
		if (runObj.sup) { node = officeWriterWrapRun(node, 'sup'); }
		if (runObj.sub) { node = officeWriterWrapRun(node, 'sub'); }
		if (typeof runObj.link == 'string' && runObj.link && officeWriterLinkAllowed(runObj.link)) {
			var anchor = document.createElement('a');
			anchor.setAttribute('href', String(runObj.link).trim());
			anchor.appendChild(node);
			node = anchor;
		}
		else if (typeof runObj.link == 'string' && runObj.link) {
			node = officeWriterWrapRun(node, 'span');
		}
		container.appendChild(node);
	});
	if (!hasText) {
		container.appendChild(document.createElement('br'));
	}
}

function officeWriterClampLevel(level) {
	var n = Math.round(Number(level));
	if (!isFinite(n)) { return 0; }
	if (n < 0) { return 0; }
	if (n > 8) { return 8; }
	return n;
}

function officeWriterRenderListItems(rootEl, block, editable) {
	var items = Array.isArray(block.items) ? block.items : [];
	if (!items.length) {
		var emptyLi = document.createElement('li');
		emptyLi.appendChild(document.createElement('br'));
		rootEl.appendChild(emptyLi);
		return;
	}
	var rootLevel = officeWriterClampLevel(items[0] && items[0].level);
	var stack = [{ el: rootEl, level: rootLevel, lastLi: null }];
	items.forEach(function(item, idx) {
		var entry = (item && typeof item == 'object') ? item : {};
		var lvl = Math.max(rootLevel, officeWriterClampLevel(entry.level));
		while (stack.length > 1 && stack[stack.length - 1].level > lvl) { stack.pop(); }
		while (stack[stack.length - 1].level < lvl) {
			var parentFrame = stack[stack.length - 1];
			var nested = document.createElement(block.ordered ? 'ol' : 'ul');
			nested.className = 'office_writer_list';
			if (parentFrame.lastLi) { parentFrame.lastLi.appendChild(nested); }
			else { parentFrame.el.appendChild(nested); }
			stack.push({ el: nested, level: stack[stack.length - 1].level + 1, lastLi: null });
		}
		var frame = stack[stack.length - 1];
		var li = document.createElement('li');
		var span = document.createElement('span');
		span.className = 'office_writer_item_content';
		if (block.id !== undefined && block.id !== null) { span.setAttribute('data-block-id', String(block.id)); }
		span.setAttribute('data-item-index', String(idx));
		if (editable) { span.setAttribute('data-editable', '1'); }
		officeWriterRenderRuns(span, entry.runs || []);
		li.appendChild(span);
		frame.el.appendChild(li);
		frame.lastLi = li;
	});
}

function officeWriterColMm(entry) {
	if (typeof entry == 'number') { return officeWriterMm(entry, 0); }
	if (entry && typeof entry == 'object') {
		if (entry.wMm !== undefined) { return officeWriterMm(entry.wMm, 0); }
		if (entry.width !== undefined) { return officeWriterMm(entry.width, 0); }
	}
	return 0;
}

function officeWriterRenderTable(block, editable) {
	var table = document.createElement('table');
	table.className = 'office_writer_table';
	if (block.id !== undefined && block.id !== null) { table.setAttribute('data-block-id', String(block.id)); }
	if (Array.isArray(block.cols) && block.cols.length) {
		var group = document.createElement('colgroup');
		block.cols.forEach(function(entry) {
			var col = document.createElement('col');
			var mm = officeWriterColMm(entry);
			if (mm > 0) { col.style.width = (mm * 3.7795) + 'px'; }
			group.appendChild(col);
		});
		table.appendChild(group);
	}
	var rowsSpec = [];
	var sourceRows = Array.isArray(block.rows) ? block.rows : [];
	var header = block.header;
	if (Array.isArray(header) && header.length) {
		if (Array.isArray(header[0])) {
			header.forEach(function(row) { rowsSpec.push({ cells: row, isHeader: true }); });
		}
		else if (header[0] && typeof header[0] == 'object' && Array.isArray(header[0].blocks)) {
			rowsSpec.push({ cells: header, isHeader: true });
		}
	}
	else if (header === true || (typeof header == 'number' && header > 0)) {
		var count = (header === true) ? 1 : Math.min(Math.floor(header), sourceRows.length);
		for (var h = 0; h < count; h++) { rowsSpec.push({ cells: sourceRows[h], isHeader: true }); }
		sourceRows = sourceRows.slice(count);
	}
	sourceRows.forEach(function(row) { rowsSpec.push({ cells: row, isHeader: false }); });
	rowsSpec.forEach(function(spec) {
		var tr = document.createElement('tr');
		var cells = Array.isArray(spec.cells) ? spec.cells : [];
		for (var cellIndex = 0; cellIndex < cells.length; cellIndex++) {
			var cell = cells[cellIndex];
			// A merged cell (docs/office-roadmap.md §6.3): the importer keeps span on
			// the anchor and a vmerge 'continue' on each covered cell below, and
			// pushes the spanned slaves in the row. Skip the slaves and emit
			// colspan/rowspan so the merged cell draws as it did in Word.
			if (cell && typeof cell == 'object' && (cell.vmerge === 'continue' || cell.spanSlave)) { continue; }
			var colspan = 1;
			var rowspan = 1;
			if (cell && typeof cell == 'object') {
				var spanValue = parseInt(cell.span, 10);
				if (isFinite(spanValue) && spanValue > 1) { colspan = spanValue; }
				if (cell.vmerge === 'restart') {
					var col = cellIndex;
					var below = sourceRows.indexOf(spec.cells);
					if (below >= 0) {
						for (var nr = below + 1; nr < sourceRows.length; nr++) {
							var nextRow = sourceRows[nr];
							var belowCell = Array.isArray(nextRow) ? nextRow[col] : null;
							if (belowCell && typeof belowCell == 'object' && belowCell.vmerge === 'continue') { rowspan++; }
							else { break; }
						}
					}
				}
			}
			var td = document.createElement(spec.isHeader ? 'th' : 'td');
			td.className = 'office_writer_cell';
			if (colspan > 1) { td.setAttribute('colspan', String(colspan)); }
			if (rowspan > 1) { td.setAttribute('rowspan', String(rowspan)); }
			if (cell && typeof cell == 'object' && Array.isArray(cell.blocks) && cell.blocks.length) {
				cell.blocks.forEach(function(cellBlock, blockIndex) {
					var firstEditable = editable && blockIndex === 0 && !!cellBlock
						&& (cellBlock.type === 'p' || /^h[1-6]$/.test(String(cellBlock.type || '')));
					td.appendChild(officeWriterRenderBlock(cellBlock, firstEditable));
				});
			}
			else if (cell && typeof cell == 'object' && Array.isArray(cell.runs)) {
				td.appendChild(officeWriterRenderBlock(cell, editable && cellIndex === 0));
			}
			else if (cell !== null && cell !== undefined && typeof cell != 'object') {
				td.appendChild(document.createTextNode(String(cell)));
			}
			else if (cell && cell.text !== undefined) {
				td.appendChild(document.createTextNode(String(cell.text)));
			}
			tr.appendChild(td);
			cellIndex += colspan - 1;
		}
		table.appendChild(tr);
	});
	return table;
}

function officeWriterRenderBlock(block, editable) {
	var entry = (block && typeof block == 'object') ? block : { type: 'p', runs: [] };
	var type = String(entry.type || 'p');
	var el = null;
	if (type === 'p' || /^h[1-6]$/.test(type) || type === 'quote' || type === 'code') {
		var tag = 'div';
		var cls = 'office_writer_p';
		if (/^h[1-6]$/.test(type)) { tag = type; cls = 'office_writer_heading office_writer_' + type; }
		else if (type === 'quote') { tag = 'blockquote'; cls = 'office_writer_quote'; }
		else if (type === 'code') { tag = 'div'; cls = 'office_writer_code'; }
		el = document.createElement(tag);
		el.className = cls;
		if (entry.id !== undefined && entry.id !== null) { el.setAttribute('data-block-id', String(entry.id)); }
		if (editable) { el.setAttribute('data-editable', '1'); }
		if (entry.align === 'left' || entry.align === 'center' || entry.align === 'right' || entry.align === 'justify') {
			el.style.textAlign = entry.align;
		}
		officeWriterRenderRuns(el, entry.runs || []);
		return el;
	}
	if (type === 'list') {
		el = document.createElement(entry.ordered ? 'ol' : 'ul');
		el.className = 'office_writer_list';
		if (entry.id !== undefined && entry.id !== null) { el.setAttribute('data-block-id', String(entry.id)); }
		officeWriterRenderListItems(el, entry, editable);
		return el;
	}
	if (type === 'table') {
		return officeWriterRenderTable(entry, editable);
	}
	if (type === 'image') {
		el = document.createElement('div');
		el.className = 'office_writer_placeholder office_writer_image_placeholder';
		if (entry.id !== undefined && entry.id !== null) { el.setAttribute('data-block-id', String(entry.id)); }
		var imageSrc = (typeof entry.src == 'string' && entry.src)
			? entry.src
			: ((typeof entry.asset == 'string' && entry.asset) ? officeAssetUrl(entry.asset) : '');
		var imageAlign = (entry.align === 'left' || entry.align === 'right' || entry.align === 'center') ? entry.align : '';
		if (imageAlign) {
			el.setAttribute('data-align', imageAlign);
			if (imageAlign === 'left') { el.style.cssFloat = 'left'; el.style.margin = '0 12px 8px 0'; }
			else if (imageAlign === 'right') { el.style.cssFloat = 'right'; el.style.margin = '0 0 8px 12px'; }
			else { el.style.textAlign = 'center'; }
		}
		if (imageSrc) {
			var img = document.createElement('img');
			img.className = 'office_writer_image';
			img.setAttribute('src', imageSrc);
			img.setAttribute('alt', (entry.alt !== undefined && entry.alt !== null) ? String(entry.alt) : '');
			el.appendChild(img);
		}
		else if (entry.dropped || entry.src === '') {
			el.textContent = jawnosT('[Image dropped on import: ') + ((entry.alt !== undefined && entry.alt !== null) ? String(entry.alt) : '') + ']';
		}
		else {
			el.textContent = jawnosT('[Image]');
		}
		return el;
	}
	if (type === 'break') {
		el = document.createElement('div');
		el.className = 'office_writer_break';
		if (entry.id !== undefined && entry.id !== null) { el.setAttribute('data-block-id', String(entry.id)); }
		el.textContent = jawnosT('— page break —');
		return el;
	}
	if (type === 'placeholder') {
		el = document.createElement('div');
		el.className = 'office_writer_placeholder';
		if (entry.id !== undefined && entry.id !== null) { el.setAttribute('data-block-id', String(entry.id)); }
		el.textContent = (entry.text !== undefined && entry.text !== null) ? String(entry.text) : (entry.kind ? String(entry.kind) : '');
		return el;
	}
	// Unknown block with runs: draw it as a paragraph rather than dropping it.
	el = document.createElement('div');
	el.className = 'office_writer_p';
	if (entry.id !== undefined && entry.id !== null) { el.setAttribute('data-block-id', String(entry.id)); }
	if (editable && Array.isArray(entry.runs)) { el.setAttribute('data-editable', '1'); }
	officeWriterRenderRuns(el, entry.runs || []);
	return el;
}

function officeWriterPageOf(model) {
	var page = (model && model.page && typeof model.page == 'object') ? model.page : {};
	var margins = (page.marginMm && typeof page.marginMm == 'object') ? page.marginMm : {};
	return {
		wMm: officeWriterMm(page.wMm, 210),
		hMm: officeWriterMm(page.hMm, 297),
		columns: (function() {
			var cols = parseInt(page.columns, 10);
			return isFinite(cols) && cols > 1 ? Math.min(cols, 6) : 1;
		})(),
		marginMm: {
			t: officeWriterMm(margins.t, 20, true),
			r: officeWriterMm(margins.r, 20, true),
			b: officeWriterMm(margins.b, 20, true),
			l: officeWriterMm(margins.l, 20, true)
		}
	};
}

// label arrives already translated (jawnosT at the call site), so every
// Writer control is a fixed label the Guide inventory can read.
function officeWriterToolbarButton(cls, label) {
	var btn = document.createElement('button');
	btn.type = 'button';
	btn.className = 'hover ' + cls;
	btn.textContent = label;
	btn.setAttribute('hint', label);
	return btn;
}

function officeWriterRenderToolbar() {
	var bar = document.createElement('div');
	bar.className = 'office_writer_toolbar';
	bar.appendChild(officeWriterToolbarButton('office_writer_mode_preview', jawnosT('Preview')));
	var select = document.createElement('select');
	select.className = 'office_writer_style';
	select.setAttribute('aria-label', jawnosT('Style'));
	[['p', jawnosT('Paragraph')], ['h1', jawnosT('Heading 1')], ['h2', jawnosT('Heading 2')], ['h3', jawnosT('Heading 3')], ['quote', jawnosT('Quote')], ['code', jawnosT('Code')], ['list', jawnosT('List')]].forEach(function(pair) {
		var option = document.createElement('option');
		option.value = pair[0];
		option.textContent = pair[1];
		select.appendChild(option);
	});
	select.value = 'p';
	bar.appendChild(select);
	bar.appendChild(officeWriterToolbarButton('office_writer_bold', jawnosT('Bold')));
	bar.appendChild(officeWriterToolbarButton('office_writer_italic', jawnosT('Italic')));
	bar.appendChild(officeWriterToolbarButton('office_writer_underline', jawnosT('Underline')));
	bar.appendChild(officeWriterToolbarButton('office_writer_save', jawnosT('Save')));
	bar.appendChild(officeWriterToolbarButton('office_writer_history', jawnosT('History')));
	var reload = officeWriterToolbarButton('office_writer_reload', jawnosT('Reload'));
	if (!(officeWriterEdit && officeWriterEdit.conflict)) { reload.style.display = 'none'; }
	bar.appendChild(reload);
	bar.appendChild(officeWriterToolbarButton('office_writer_export', jawnosT('Export DOCX')));
	bar.appendChild(officeWriterToolbarButton('office_writer_export_pdf', jawnosT('Export PDF')));
	bar.appendChild(officeWriterToolbarButton('office_writer_attach', jawnosT('Attach to email')));
	bar.appendChild(officeWriterToolbarButton('office_writer_variables', jawnosT('Variables')));
	bar.appendChild(officeWriterToolbarButton('office_writer_notes', jawnosT('Notes')));
	bar.appendChild(officeWriterToolbarButton('office_writer_print', jawnosT('Print')));
	var variablesPanel = document.createElement('div');
	variablesPanel.className = 'office_writer_variables_panel office_sheet_variables_panel';
	variablesPanel.style.display = 'none';
	variablesPanel.style.flex = '1 1 100%';
	bar.appendChild(variablesPanel);
	var notesPanel = document.createElement('div');
	notesPanel.className = 'office_writer_notes_panel office_sheet_variables_panel';
	notesPanel.style.display = 'none';
	notesPanel.style.flex = '1 1 100%';
	notesPanel.style.flexDirection = 'column';
	bar.appendChild(notesPanel);
	return bar;
}

// Imported comments and footnotes are kept as read-only notes on the model.
// Notes shows them with their kind, author and text (nothing is rewritten).
function officeWriterNotesPopulate() {
	var panel = officePick('#office_writer_mount .office_writer_notes_panel').first();
	if (!panel.length) { return; }
	panel.empty();
	var state = officeWriterEdit;
	var notes = (state && state.model && Array.isArray(state.model.notes)) ? state.model.notes : [];
	notes.forEach(function(note) {
		if (!note || typeof note !== 'object') { return; }
		var item = document.createElement('div');
		item.className = 'office_writer_note';
		item.style.cssText = 'border:1px solid var(--line);border-radius:5px;padding:4px 6px;font-size:12px;';
		var head = document.createElement('strong');
		var kind = String(note.kind || '');
		var label = (kind === 'comment') ? jawnosT('Comment')
			: (kind === 'footnote') ? jawnosT('Footnote') : jawnosT('Note');
		if (note.author) { label += ' \u2014 ' + String(note.author); }
		head.textContent = label;
		var text = document.createElement('div');
		text.textContent = String(note.text || '');
		item.appendChild(head);
		item.appendChild(text);
		panel.append(item);
	});
	if (!notes.length) {
		var empty = document.createElement('p');
		empty.className = 'office_note';
		empty.textContent = jawnosT('No notes in this document.');
		panel.append(empty);
	}
}

function officeWriterVariablesPopulate() {
	var panel = officePick('#office_writer_mount .office_writer_variables_panel').first();
	if (!panel.length) { return; }
	panel.empty();
	var list = (officeWriterVariables && Array.isArray(officeWriterVariables.list)) ? officeWriterVariables.list : [];
	list.forEach(function(item) {
		if (!item || typeof item.name !== 'string' || !item.name) { return; }
		var chip = document.createElement('button');
		chip.type = 'button';
		chip.className = 'hover office_sheet_variable_chip';
		chip.setAttribute('data-name', item.name);
		chip.textContent = item.name;
		if (item.value) {
			chip.setAttribute('title', String(item.value));
			var val = document.createElement('span');
			val.className = 'office_sheet_variable_value';
			val.textContent = String(item.value);
			chip.appendChild(val);
		}
		panel.append(chip);
	});
	if (!list.length) {
		var empty = document.createElement('p');
		empty.className = 'office_note';
		empty.textContent = jawnosT('No variables are available for this document.');
		panel.append(empty);
	}
}

function officeWriterInsertVariable(name) {
	if (!officeWriterEditing || !officeWriterEditing.el) {
		officeStatus(jawnosT('Click some text first, then insert the variable.'), true);
		return;
	}
	try { document.execCommand('insertText', false, String(name || '')); }
	catch (e) {}
	officeWriterSyncToolbar();
}

$(document).on('click', '#office_writer_mount .office_writer_print', function() {
	officeWriterPrint();
});

// The print document: the page as rendered (variables resolved), with the
// writer page typography inlined (the print iframe sees no manager CSS).
function officeWriterPrintHtml() {
	officeWriterCommitActive();
	var page = officeQuery('#office_writer_mount .office_writer_page');
	if (!page) { return null; }
	var clone = page.cloneNode(true);
	clone.removeAttribute('style');
	var style = '<style>' +
		'@page { margin: 14mm; }' +
		'body { font-family: system-ui, -apple-system, "Segoe UI", sans-serif; line-height: 1.5; color: #111; margin: 0; }' +
		'.office_writer_page { background: #fff; color: #111; }' +
		'.office_writer_header, .office_writer_footer { color: #555; font-size: .85em; }' +
		'.office_writer_footer { margin-top: 2em; }' +
		'.office_writer_p { margin: 0 0 .5em; }' +
		'h1, h2, h3, h4, h5, h6 { margin: .6em 0 .3em; line-height: 1.25; }' +
		'h1 { font-size: 1.7em; } h2 { font-size: 1.45em; } h3 { font-size: 1.25em; } h4 { font-size: 1.1em; }' +
		'.office_writer_quote { margin: 0 0 .5em; padding-left: 1em; border-left: 3px solid #999; color: #333; font-style: italic; }' +
		'.office_writer_code { margin: 0 0 .5em; padding: 6px 8px; background: #f4f4f4; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; white-space: pre-wrap; }' +
		'.office_writer_list { margin: 0 0 .5em; padding-left: 1.6em; }' +
		'table.office_writer_table { border-collapse: collapse; margin: 0 0 .5em; }' +
		'table.office_writer_table th, table.office_writer_table td { border: 1px solid #bbb; padding: 4px 6px; vertical-align: top; }' +
		'.office_writer_image { max-width: 100%; }' +
		'.office_writer_placeholder { color: #777; font-style: italic; margin: 0 0 .5em; }' +
		'.office_writer_break { text-align: center; color: #888; font-size: .85em; margin: .8em 0; }' +
		'a { color: #1a4f9c; }' +
		'</style>';
	return '<!DOCTYPE html><html><head><meta charset="utf-8">' + style + '</head><body>' + clone.outerHTML + '</body></html>';
}

function officeWriterPrint() {
	var html = officeWriterPrintHtml();
	if (!html) {
		officeStatus(jawnosT('There is no document page to print yet.'), true);
		return;
	}
	if (typeof officePrintHtml == 'function') { officePrintHtml(html); }
}

$(document).on('click', '#office_writer_mount .office_writer_variables', function() {
	var panel = officePick('#office_writer_mount .office_writer_variables_panel').first();
	if (!panel.length) { return; }
	officeWriterVariablesPopulate();
	panel.toggle();
});

$(document).on('click', '#office_writer_mount .office_writer_notes', function() {
	var panel = officePick('#office_writer_mount .office_writer_notes_panel').first();
	if (!panel.length) { return; }
	officeWriterNotesPopulate();
	panel.toggle();
});

$(document).on('click', '#office_writer_mount .office_sheet_variable_chip', function() {
	officeWriterInsertVariable($(this).attr('data-name') || '');
});

function officeWriterSyncToolbar() {
	var state = officeWriterEdit;
	var select = officePick('#office_writer_mount .office_writer_style');
	if (select.length && state && state.activeBlockId) {
		var block = officeWriterFindBlockById(state.activeBlockId);
		if (block) {
			var value = (block.type === 'list') ? 'list' : String(block.type || 'p');
			if (select.find('option').filter(function() { return $(this).val() === value; }).length) {
				select.val(value);
			}
		}
	}
	officePick('#office_writer_mount .office_writer_save').prop('disabled', !state || !!state.saving);
	officePick('#office_writer_mount .office_writer_export, #office_writer_mount .office_writer_attach, #office_writer_mount .office_writer_export_pdf')
		.prop('disabled', !state || !!state.exporting);
	officePick('#office_writer_mount .office_writer_bold, #office_writer_mount .office_writer_italic, #office_writer_mount .office_writer_underline')
		.prop('disabled', !officeWriterEditing);
	officePick('#office_writer_mount .office_writer_reload').toggle(!!(state && state.conflict));
}

function officeWriterRender() {
	var state = officeWriterEdit;
	var mount = officePick('#office_writer_mount');
	if (!mount.length || !state || !state.model) { return; }
	officeWriterEditing = null;
	var body = officePreviewBody();
	var scrollTop = body.length ? (body.scrollTop() || 0) : 0;
	var scrollLeft = body.length ? (body.scrollLeft() || 0) : 0;
	var model = state.model;
	var pageInfo = officeWriterPageOf(model);
	var page = document.createElement('div');
	page.className = 'office_writer_page';
	var basePageW = pageInfo.wMm * 3.7795;
	page.setAttribute('data-base-w', String(basePageW));
	page.style.width = (basePageW * officeWriterZoom) + 'px';
	page.style.minWidth = (280 * officeWriterZoom) + 'px';
	page.style.minHeight = (pageInfo.hMm * 3.7795) + 'px';
	page.style.padding = (pageInfo.marginMm.t * 3.7795) + 'px '
		+ (pageInfo.marginMm.r * 3.7795) + 'px '
		+ (pageInfo.marginMm.b * 3.7795) + 'px '
		+ (pageInfo.marginMm.l * 3.7795) + 'px';
	if (Array.isArray(model.header) && model.header.length) {
		var header = document.createElement('div');
		header.className = 'office_writer_header';
		model.header.forEach(function(block) { header.appendChild(officeWriterRenderBlock(block, false)); });
		page.appendChild(header);
	}
	var bodyEl = document.createElement('div');
	bodyEl.className = 'office_writer_body';
	// A multi-column section (docs/office-roadmap.md §4.2, §6.3) lays the body out
	// in columns in the page view, matching the w:cols the DOCX export writes.
	if (pageInfo.columns > 1) {
		bodyEl.style.columnCount = String(pageInfo.columns);
		bodyEl.style.columnGap = '24px';
	}
	var blocks = Array.isArray(model.blocks) ? model.blocks : [];
	blocks.forEach(function(block) { bodyEl.appendChild(officeWriterRenderBlock(block, true)); });
	if (!blocks.length && !(Array.isArray(model.header) && model.header.length) && !(Array.isArray(model.footer) && model.footer.length)) {
		var empty = document.createElement('div');
		empty.className = 'office_writer_placeholder';
		empty.textContent = jawnosT('This document is empty.');
		bodyEl.appendChild(empty);
	}
	page.appendChild(bodyEl);
	if (Array.isArray(model.footer) && model.footer.length) {
		var footer = document.createElement('div');
		footer.className = 'office_writer_footer';
		model.footer.forEach(function(block) { footer.appendChild(officeWriterRenderBlock(block, false)); });
		page.appendChild(footer);
	}
	mount.empty().append(officeWriterRenderToolbar()).append(page);
	officeWriterNotesPopulate();
	if (typeof officeAttachPinchZoom == 'function' && mount[0] && !mount[0].dataset.zoomWired) {
		mount[0].dataset.zoomWired = '1';
		officeAttachPinchZoom(mount[0], function(factor) {
			officeWindowBind(mount);
			officeWriterSetZoom(officeWriterZoom * factor);
		});
	}
	officeWriterSyncToolbar();
	if (body.length) {
		body.scrollTop(scrollTop);
		body.scrollLeft(scrollLeft);
	}
}

// --- editing ----------------------------------------------------------------

function officeWriterPushRun(out, flags, text) {
	if (!text) { return; }
	var run = { t: text };
	if (flags.b) { run.b = true; }
	if (flags.i) { run.i = true; }
	if (flags.u) { run.u = true; }
	if (flags.s) { run.s = true; }
	if (flags.sup) { run.sup = true; }
	if (flags.sub) { run.sub = true; }
	if (flags.link) { run.link = flags.link; }
	var last = out.length ? out[out.length - 1] : null;
	if (last
		&& !!last.b == !!run.b && !!last.i == !!run.i && !!last.u == !!run.u && !!last.s == !!run.s
		&& !!last.sup == !!run.sup && !!last.sub == !!run.sub
		&& (last.link || '') == (run.link || '')) {
		last.t += run.t;
		return;
	}
	out.push(run);
}

function officeWriterRunsFromElement(el) {
	if (!el) { return []; }
	if (el.childNodes.length === 1 && el.childNodes[0].nodeType === 1 && el.childNodes[0].tagName === 'BR') { return []; }
	var out = [];
	var walk = function(node, flags) {
		if (node.nodeType === 3) {
			officeWriterPushRun(out, flags, node.nodeValue || '');
			return;
		}
		if (node.nodeType !== 1) { return; }
		var f = {};
		Object.keys(flags).forEach(function(key) { f[key] = flags[key]; });
		var tag = node.tagName;
		if (tag === 'STRONG' || tag === 'B') { f.b = true; }
		if (tag === 'EM' || tag === 'I') { f.i = true; }
		if (tag === 'U') { f.u = true; }
		if (tag === 'S' || tag === 'STRIKE' || tag === 'DEL') { f.s = true; }
		if (tag === 'SUP') { f.sup = true; }
		if (tag === 'SUB') { f.sub = true; }
		if (tag === 'A') {
			var href = node.getAttribute('href') || '';
			if (officeWriterLinkAllowed(href)) { f.link = href.trim(); }
			else { delete f.link; }
		}
		if (node.style) {
			var weight = String(node.style.fontWeight || '');
			if (weight === 'bold' || weight === 'bolder' || (isFinite(Number(weight)) && Number(weight) >= 600)) { f.b = true; }
			var styleName = String(node.style.fontStyle || '');
			if (styleName === 'italic' || styleName === 'oblique') { f.i = true; }
			var decoration = String(node.style.textDecorationLine || node.style.textDecoration || '');
			if (decoration.indexOf('line-through') !== -1) { f.s = true; }
			if (decoration.indexOf('underline') !== -1) { f.u = true; }
			if (node.style.verticalAlign === 'super') { f.sup = true; }
			if (node.style.verticalAlign === 'sub') { f.sub = true; }
		}
		if (tag === 'BR') {
			officeWriterPushRun(out, f, '\n');
			return;
		}
		for (var i = 0; i < node.childNodes.length; i++) { walk(node.childNodes[i], f); }
	};
	for (var i = 0; i < el.childNodes.length; i++) { walk(el.childNodes[i], {}); }
	while (out.length) {
		var lastRun = out[out.length - 1];
		var trimmed = String(lastRun.t).replace(/\n+$/, '');
		if (trimmed === String(lastRun.t)) { break; }
		if (trimmed) { lastRun.t = trimmed; break; }
		out.pop();
	}
	return out;
}

function officeWriterMoveCaretToEnd(el) {
	if (!el) { return; }
	try { el.focus(); } catch (e) { return; }
	try {
		var range = document.createRange();
		range.selectNodeContents(el);
		range.collapse(false);
		var selection = window.getSelection();
		if (selection) {
			selection.removeAllRanges();
			selection.addRange(range);
		}
	}
	catch (e) {}
}

function officeWriterCommitActive() {
	if (!officeWriterEditing) { return false; }
	var ed = officeWriterEditing;
	var el = ed.el;
	officeWriterEditing = null;
	if (!el) { return false; }
	var changed = false;
	var block = officeWriterFindBlockById(ed.blockId);
	if (block) {
		var newRuns = officeWriterRunsFromElement(el);
		if (ed.itemIndex >= 0 && block.type === 'list' && Array.isArray(block.items) && block.items[ed.itemIndex]) {
			if (!officeWriterRunsEqual(block.items[ed.itemIndex].runs || [], newRuns)) {
				block.items[ed.itemIndex].runs = newRuns;
				changed = true;
			}
		}
		else if (block.type !== 'list') {
			if (!officeWriterRunsEqual(block.runs || [], newRuns)) {
				block.runs = newRuns;
				changed = true;
			}
		}
	}
	el.setAttribute('contenteditable', 'false');
	if (changed) { officeWriterMarkDirty(); }
	officeWriterSyncToolbar();
	return changed;
}

function officeWriterBeginEdit(el) {
	var state = officeWriterEdit;
	if (!state || !el) { return; }
	officeWriterCommitActive();
	var itemIndexRaw = parseInt(el.getAttribute('data-item-index') || '-1', 10);
	officeWriterEditing = {
		el: el,
		blockId: el.getAttribute('data-block-id') || '',
		itemIndex: isFinite(itemIndexRaw) ? itemIndexRaw : -1
	};
	// Show the stored tokens while editing (the page showed them resolved).
	var editBlock = officeWriterFindBlockById(officeWriterEditing.blockId);
	if (editBlock) {
		el.textContent = '';
		if (officeWriterEditing.itemIndex >= 0 && editBlock.type === 'list' && Array.isArray(editBlock.items) && editBlock.items[officeWriterEditing.itemIndex]) {
			officeWriterRenderRuns(el, editBlock.items[officeWriterEditing.itemIndex].runs || [], true);
		}
		else if (editBlock.type !== 'list') {
			officeWriterRenderRuns(el, editBlock.runs || [], true);
		}
	}
	el.setAttribute('contenteditable', 'true');
	state.activeBlockId = officeWriterEditing.blockId;
	officeWriterMoveCaretToEnd(el);
	officeWriterSyncToolbar();
}

function officeWriterApplyStyle(type) {
	var state = officeWriterEdit;
	if (!state) { return; }
	officeWriterCommitActive();
	var block = state.activeBlockId ? officeWriterFindBlockById(state.activeBlockId) : null;
	if (!block) { officeWriterSyncToolbar(); return; }
	var changed = false;
	if (type === 'list') {
		if (block.type === 'p') {
			block.type = 'list';
			block.items = [{ level: 0, runs: block.runs || [] }];
			delete block.runs;
			changed = true;
		}
	}
	else if (/^(p|h[1-6]|quote|code)$/.test(String(type || ''))) {
		if ((block.type === 'p' || /^h[1-6]$/.test(String(block.type || '')) || block.type === 'quote' || block.type === 'code') && block.type !== type) {
			block.type = type;
			changed = true;
		}
	}
	if (changed) {
		officeWriterMarkDirty();
		officeWriterRender();
	}
	else {
		officeWriterSyncToolbar();
	}
}

$(document).on('click', '#office_writer_mount a', function(e) {
	e.preventDefault();
});

$(document).on('click', '#office_writer_mount [data-editable="1"]', function(e) {
	if (officeWriterEditing && officeWriterEditing.el === this) { return; }
	officeWriterBeginEdit(this);
});

// Typing keeps an unsent draft a beat after the last key. The block being
// typed in lives in the DOM until the blur commits it, so its words ride along.
$(document).on('input', '#office_writer_mount [contenteditable="true"]', function() {
	var state = officeWriterEdit;
	if (!state || typeof jawnosTextNote !== 'function') { return; }
	var key = officeWriterHistoryKey(state);
	if (!key) { return; }
	var active = null;
	if (officeWriterEditing && officeWriterEditing.el === this) {
		active = {
			blockId: officeWriterEditing.blockId,
			itemIndex: officeWriterEditing.itemIndex,
			text: officeWriterRunsText(officeWriterRunsFromElement(this))
		};
	}
	jawnosTextNote(key, officeWriterHistoryText(state.model, active), state.historyBase || '');
});

$(document).on('focusout', '#office_writer_mount [contenteditable="true"]', function() {
	if (officeWriterEditing && officeWriterEditing.el === this) { officeWriterCommitActive(); }
	officeWriterHistorySnapshot();
});

// --- Enter: split the block at the caret ---------------------------------------
// Enter makes a new block (a heading's continuation becomes a paragraph, a
// list item splits in two, an empty item outdents or leaves the list);
// Shift+Enter keeps the browser's in-block line break. The caret lands at
// the start of the new block/item.

function officeWriterLocateBlock(id) {
	var state = officeWriterEdit;
	if (!state || !state.model || id === null || id === undefined || id === '') { return null; }
	var search = function(blocks) {
		if (!Array.isArray(blocks)) { return null; }
		for (var i = 0; i < blocks.length; i++) {
			var block = blocks[i];
			if (!block || typeof block !== 'object') { continue; }
			if (block.id !== undefined && block.id !== null && String(block.id) === String(id)) {
				return { block: block, container: blocks, index: i };
			}
			if (block.type === 'table' && Array.isArray(block.rows)) {
				for (var r = 0; r < block.rows.length; r++) {
					var row = block.rows[r];
					if (!Array.isArray(row)) { continue; }
					for (var c = 0; c < row.length; c++) {
						var cell = row[c];
						if (cell && Array.isArray(cell.blocks)) {
							var found = search(cell.blocks);
							if (found) { return found; }
						}
						else if (Array.isArray(cell)) {
							var foundArr = search(cell);
							if (foundArr) { return foundArr; }
						}
					}
				}
			}
		}
		return null;
	};
	var roots = [state.model.blocks, state.model.header, state.model.footer];
	for (var k = 0; k < roots.length; k++) {
		var hit = search(roots[k]);
		if (hit) { return hit; }
	}
	return null;
}

function officeWriterNextBlockId() {
	var state = officeWriterEdit;
	var max = 0;
	var scan = function(blocks) {
		if (!Array.isArray(blocks)) { return; }
		blocks.forEach(function(block) {
			if (!block || typeof block !== 'object') { return; }
			var m = /^b(\d+)$/.exec(String(block.id || ''));
			if (m) { max = Math.max(max, parseInt(m[1], 10) || 0); }
			if (block.type === 'table' && Array.isArray(block.rows)) {
				block.rows.forEach(function(row) {
					if (!Array.isArray(row)) { return; }
					row.forEach(function(cell) {
						if (cell && Array.isArray(cell.blocks)) { scan(cell.blocks); }
						else if (Array.isArray(cell)) { scan(cell); }
					});
				});
			}
		});
	};
	if (state && state.model) {
		scan(state.model.blocks);
		scan(state.model.header);
		scan(state.model.footer);
	}
	return 'b' + (max + 1);
}

function officeWriterCaretOffset(el) {
	try {
		var sel = window.getSelection();
		if (!sel || !sel.rangeCount) { return null; }
		var range = sel.getRangeAt(0);
		if (!el.contains(range.startContainer)) { return null; }
		var pre = document.createRange();
		pre.setStart(el, 0);
		pre.setEnd(range.startContainer, range.startOffset);
		return pre.toString().length;
	}
	catch (e) { return null; }
}

function officeWriterMoveCaretToStart(el) {
	if (!el) { return; }
	try {
		el.focus();
		var range = document.createRange();
		range.selectNodeContents(el);
		range.collapse(true);
		var selection = window.getSelection();
		if (selection) {
			selection.removeAllRanges();
			selection.addRange(range);
		}
	}
	catch (e) {}
}

function officeWriterEnter() {
	var ed = officeWriterEditing;
	if (!ed || !ed.el) { return; }
	var offset = officeWriterCaretOffset(ed.el);
	var blockId = ed.blockId;
	var itemIndex = ed.itemIndex;
	officeWriterCommitActive();
	var state = officeWriterEdit;
	if (!state || !state.model) { return; }
	var loc = officeWriterLocateBlock(blockId);
	if (!loc) { return; }
	var block = loc.block;
	var beginAt = function(el) {
		if (el) {
			officeWriterBeginEdit(el);
			officeWriterMoveCaretToStart(el);
		}
	};
	var findEditable = function(selector) {
		return officeQuery('#office_writer_mount ' + selector);
	};
	if (block.type === 'list' && itemIndex >= 0 && Array.isArray(block.items) && block.items[itemIndex]) {
		var item = block.items[itemIndex];
		var parts = officeDocxSplitRuns(item.runs || [], offset === null ? 0 : offset);
		var leftEmpty = !parts.left.some(function(r) { return r.t; });
		var rightEmpty = !parts.right.some(function(r) { return r.t; });
		if (leftEmpty && rightEmpty) {
			if ((Number(item.level) || 0) > 0) {
				item.level = (Number(item.level) || 0) - 1;
				officeWriterMarkDirty();
				officeWriterRender();
				beginAt(findEditable('[data-block-id="' + blockId + '"][data-item-index="' + itemIndex + '"]'));
				return;
			}
			block.type = 'p';
			block.runs = [];
			delete block.items;
			delete block.ordered;
			officeWriterMarkDirty();
			officeWriterRender();
			beginAt(findEditable('[data-block-id="' + blockId + '"][data-editable="1"]'));
			return;
		}
		item.runs = parts.left;
		block.items.splice(itemIndex + 1, 0, { level: item.level || 0, runs: parts.right });
		officeWriterMarkDirty();
		officeWriterRender();
		beginAt(findEditable('[data-block-id="' + blockId + '"][data-item-index="' + (itemIndex + 1) + '"]'));
		return;
	}
	if (block.type === 'list' || block.type === 'table' || block.type === 'image' ||
			block.type === 'break' || block.type === 'placeholder') {
		return;
	}
	var splitParts = officeDocxSplitRuns(block.runs || [], offset === null ? 0 : offset);
	block.runs = splitParts.left;
	var newType = /^h[1-6]$/.test(String(block.type || '')) ? 'p' : (block.type || 'p');
	var newBlock = { id: officeWriterNextBlockId(), type: newType, runs: splitParts.right };
	loc.container.splice(loc.index + 1, 0, newBlock);
	officeWriterMarkDirty();
	officeWriterRender();
	beginAt(findEditable('[data-block-id="' + newBlock.id + '"][data-editable="1"]'));
}

// Right-click a block: Style / Insert / Block submenus (the shared menu in
// office.js). The clicked block becomes the active block first.
$(document).on('contextmenu', '#office_writer_mount [data-block-id]', function(e) {
	var state = officeWriterEdit;
	if (!state || typeof officeOpenContextMenu != 'function') { return; }
	if (e.preventDefault) { e.preventDefault(); }
	var blockId = $(this).attr('data-block-id') || '';
	var itemIndex = parseInt($(this).attr('data-item-index') || '-1', 10);
	state.activeBlockId = blockId;
	officeWriterSyncToolbar();
	var insertAfter = function(newBlock) {
		var loc = officeWriterLocateBlock(blockId);
		if (!loc) { return false; }
		loc.container.splice(loc.index + 1, 0, newBlock);
		return true;
	};
	var styleItem = function(label, style) {
		return { label: label, pick: function() { officeWriterApplyStyle(style); } };
	};
	var varItems = (officeWriterVariables && Array.isArray(officeWriterVariables.list)) ? officeWriterVariables.list : [];
	var spec = [
		{
			label: jawnosT('Style'),
			children: [
				styleItem(jawnosT('Paragraph'), 'p'),
				styleItem(jawnosT('Heading 1'), 'h1'),
				styleItem(jawnosT('Heading 2'), 'h2'),
				styleItem(jawnosT('Heading 3'), 'h3'),
				styleItem(jawnosT('Quote'), 'quote'),
				styleItem(jawnosT('Code'), 'code'),
				styleItem(jawnosT('List'), 'list')
			]
		},
		{
			label: jawnosT('Insert'),
			children: [
				{
					label: jawnosT('Variable'),
					children: varItems.map(function(item) {
						var tokenName = String(item.name || '');
						return {
							label: tokenName,
							pick: function() {
								var el = officeQuery('#office_writer_mount [data-block-id="' + blockId + '"][data-editable="1"]');
								if (!el) {
									officeStatus(jawnosT('That block cannot take a variable.'), true);
									return;
								}
								officeWriterBeginEdit(el);
								officeWriterInsertVariable(tokenName);
							}
						};
					})
				},
				{
					label: jawnosT('Page break'),
					pick: function() {
						if (insertAfter({ id: officeWriterNextBlockId(), type: 'break' })) {
							officeWriterMarkDirty();
							officeWriterRender();
						}
					}
				},
				{
					label: jawnosT('Table'),
					pick: function() {
						var idCounter = parseInt(String(officeWriterNextBlockId()).slice(1), 10) || 1;
						var freshId = function() { return 'b' + (idCounter++); };
						var cell = function() { return { blocks: [ { id: freshId(), type: 'p', runs: [] } ] }; };
						var tableBlock = {
							id: freshId(), type: 'table', header: true,
							rows: [ [cell(), cell()], [cell(), cell()] ]
						};
						if (insertAfter(tableBlock)) {
							officeWriterMarkDirty();
							officeWriterRender();
						}
					}
				},
				{
					label: jawnosT('Image'),
					pick: function() {
						var live = officeWriterEdit;
						if (!live || !live.uuid) {
							officeStatus(jawnosT('Save the document first.'), true);
							return;
						}
						var input = document.createElement('input');
						input.type = 'file';
						input.accept = 'image/png,image/jpeg,image/gif,image/webp';
						input.style.display = 'none';
						document.body.appendChild(input);
						input.addEventListener('change', function() {
							var file = input.files && input.files[0];
							input.remove();
							if (!file) { return; }
							officeAssetUpload(file, live.uuid, function(assetId) {
								if (!assetId) { return; }
								var imageBlock = {
									id: officeWriterNextBlockId(), type: 'image',
									asset: assetId, alt: String(file.name || '')
								};
								if (insertAfter(imageBlock)) {
									officeWriterMarkDirty();
									officeWriterRender();
									officeStatus(jawnosT('Image inserted.'));
								}
							});
						});
						input.click();
					}
				}
			]
		},
		{
			label: jawnosT('Block'),
			children: [
				{
					label: jawnosT('Duplicate block'),
					pick: function() {
						var loc = officeWriterLocateBlock(blockId);
						if (!loc) { return; }
						var clone = null;
						try { clone = JSON.parse(JSON.stringify(loc.block)); }
						catch (err) { clone = null; }
						if (!clone) { return; }
						var dupCounter = parseInt(String(officeWriterNextBlockId()).slice(1), 10) || 1;
						var renumber = function(node) {
							if (!node || typeof node !== 'object') { return; }
							if (Array.isArray(node)) {
								node.forEach(renumber);
								return;
							}
							if (typeof node.type === 'string' && node.id !== undefined) {
								node.id = 'b' + (dupCounter++);
							}
							Object.keys(node).forEach(function(key) {
								if (key !== 'id') { renumber(node[key]); }
							});
						};
						renumber(clone);
						loc.container.splice(loc.index + 1, 0, clone);
						officeWriterMarkDirty();
						officeWriterRender();
					}
				},
				{
					label: jawnosT('Delete block'),
					pick: function() {
						if (officeWriterEditing) { officeWriterCommitActive(); }
						var loc = officeWriterLocateBlock(blockId);
						if (!loc) { return; }
						loc.container.splice(loc.index, 1);
						if (!loc.container.length) {
							loc.container.push({ id: officeWriterNextBlockId(), type: 'p', runs: [] });
						}
						officeWriterMarkDirty();
						officeWriterRender();
					}
				}
			]
		}
	];
	officeOpenContextMenu(e.clientX || 0, e.clientY || 0, spec);
});

$(document).on('keydown', '#office_writer_mount [contenteditable="true"]', function(e) {
	if (e.key === 'Escape' || e.keyCode === 27) {
		e.preventDefault();
		officeWriterCommitActive();
		try { this.blur(); } catch (err) {}
		return;
	}
	if (e.key === 'Enter' || e.keyCode === 13) {
		// Shift+Enter keeps the browser's in-block line break; plain Enter
		// splits the block at the caret and starts a new one.
		if (e.shiftKey) { return; }
		e.preventDefault();
		officeWriterEnter();
	}
});

$(document).on('change', '#office_writer_mount .office_writer_style', function() {
	officeWriterApplyStyle($(this).val());
});

$(document).on('mousedown', '#office_writer_mount .office_writer_toolbar .office_writer_bold, #office_writer_mount .office_writer_toolbar .office_writer_italic, #office_writer_mount .office_writer_toolbar .office_writer_underline', function(e) {
	e.preventDefault();
	if (!officeWriterEditing) { return; }
	var command = $(this).hasClass('office_writer_bold') ? 'bold'
		: ($(this).hasClass('office_writer_italic') ? 'italic' : 'underline');
	try { document.execCommand(command, false, null); } catch (err) {}
});

$(document).on('click', '#office_writer_mount .office_writer_save', function() {
	officeWriterCommitActive();
	officeWriterSave(true);
});

// The History button lists this page's versions; Restore goes back through the
// model and re-renders, so the page (and the next save) hold the restored words.
$(document).on('click', '#office_writer_mount .office_writer_history', function() {
	var state = officeWriterEdit;
	if (!state || typeof jawnosTextHistoryShow !== 'function') { return; }
	officeWriterCommitActive();
	var key = officeWriterHistoryKey(state);
	if (!key) { return; }
	jawnosTextHistoryShow(key, this, {
		label: state.title || '',
		base: state.historyBase || '',
		current: function () { return officeWriterHistoryText(state.model); },
		apply: function (text) { officeWriterHistoryApply(text); }
	});
});

$(document).on('click', '#office_writer_mount .office_writer_reload', function() {
	officeWriterCommitActive();
	officeWriterReload();
});

$(document).on('click', '#office_writer_mount .office_writer_export', function() {
	officeWriterExportDocx();
});

$(document).on('click', '#office_writer_mount .office_writer_attach', function() {
	officeWriterAttachEmail();
});

$(document).on('click', '#office_writer_mount .office_writer_mode_preview', function() {
	officeWriterCommitActive();
	var state = officeWriterEdit;
	if (state && state.dirty && !state.conflict) { officeWriterSave(false); }
	var body = officePreviewBody();
	// A document opened blank (New, Saved picker) has no loose-file preview
	// behind it: Preview there is just a save, never a hidden editor.
	if (!body.find('.office_writer_preview_holder').length) { return; }
	body.find('#office_writer_mount').hide();
	body.find('.office_writer_preview_holder').show();
	body.find('.office_writer_toolbar_preview').show();
});

// --- saving (mirrors the grid) ----------------------------------------------

function officeWriterClearSaveTimer(state) {
	if (state && state.saveTimer) {
		clearTimeout(state.saveTimer);
		state.saveTimer = null;
	}
}

function officeWriterScheduleSave() {
	var state = officeWriterEdit;
	var win = officeWindowResolve();
	if (!state || state.conflict || state.saving || !state.dirty) { return; }
	officeWriterClearSaveTimer(state);
	if (state.dirtySince && Date.now() - state.dirtySince >= 10000) {
		officeWriterSave(false);
		return;
	}
	state.saveTimer = setTimeout(function() {
		officeWindowBind(win);
		if (officeWriterEdit === state) {
			state.saveTimer = null;
			officeWriterSave(false);
		}
	}, 2000);
}

function officeWriterMarkDirty() {
	var state = officeWriterEdit;
	if (!state) { return; }
	state.dirty = true;
	if (state.saving) {
		state.queued = true;
		state.queuedDirty = true;
		return;
	}
	if (!state.dirtySince) { state.dirtySince = Date.now(); }
	if (state.conflict) { return; }
	officeWriterScheduleSave();
}

function officeWriterSaveButton(enabled) {
	officePick('#office_writer_mount .office_writer_save').prop('disabled', !enabled);
}

function officeWriterCallSaveCallbacks(callbacks, value) {
	(callbacks || []).forEach(function(cb) {
		try { cb(value); } catch (e) {}
	});
}

function officeWriterSaveFailed(state, callbacks, message, isConflict) {
	state.saving = false;
	state.queued = false;
	state.queuedDirty = false;
	if (isConflict) {
		state.conflict = true;
		officeWriterClearSaveTimer(state);
		officePick('#office_writer_mount .office_writer_reload').show();
	}
	officeWriterSaveButton(true);
	officeStatus(message, true);
	officeWriterCallSaveCallbacks(callbacks, false);
}

// Save the live model as the next version. manual is true for the Save button
// and for a flush before Export; an autosave (manual false) on a clean
// document is a no-op that still answers its callback. A caller arriving
// while a save is in flight is queued behind it (and behind the follow-up
// save its edits ask for) rather than answered early.
function officeWriterSave(manual, onDone) {
	if (typeof manual == 'function') { onDone = manual; manual = true; }
	if (manual === undefined) { manual = true; }
	if (typeof officeRemoteReadOnly == 'function' && officeRemoteReadOnly()) {
		if (typeof onDone == 'function') { onDone(false); }
		return;
	}
	var done = (typeof onDone == 'function') ? onDone : function() {};
	var state = officeWriterEdit;
	var win = officeWindowResolve();
	if (!state) { done(false); return; }
	if (state.conflict) { done(false); return; }
	if (state.saving) {
		officeWriterPendingSaveCallbacks.push(done);
		if (state.dirty) { state.queued = true; state.queuedDirty = true; }
		return;
	}
	if (!manual && !state.dirty) { done(true); return; }
	officeWriterHistorySnapshot(state);
	officeAdoptSavedHead(state);
	var callbacks = officeWriterPendingSaveCallbacks;
	officeWriterPendingSaveCallbacks = [];
	callbacks.push(done);
	var modelJson = '';
	try {
		modelJson = JSON.stringify(state.model);
	}
	catch (e) {
		officeStatus(jawnosT('The document could not be saved.'), true);
		officeWriterCallSaveCallbacks(callbacks, false);
		return;
	}
	if (new Blob([modelJson]).size > 7.5 * 1024 * 1024) {
		officeStatus(jawnosT('The document is too large to save.'), true);
		officeWriterCallSaveCallbacks(callbacks, false);
		return;
	}
	state.saving = true;
	state.queued = false;
	officeWriterSaveButton(false);
	$.ajax({
		url: '/manager/office_app/document',
		type: 'POST',
		dataType: 'json',
		data: {
			uuid: state.uuid,
			version: state.version,
			kind: 'writer',
			title: state.title || '',
			model: modelJson,
			summary: 'writer save'
		},
		success: function(response) {
			officeWindowBind(win);
			if (officeWriterEdit !== state) {
				officeWriterCallSaveCallbacks(callbacks.concat(officeWriterPendingSaveCallbacks), false);
				officeWriterPendingSaveCallbacks = [];
				return;
			}
			if (response && response.status === 'conflict') {
				var all = callbacks.concat(officeWriterPendingSaveCallbacks);
				officeWriterPendingSaveCallbacks = [];
				officeWriterSaveFailed(state, all, response.error || jawnosT('This document changed elsewhere; reload to fetch the saved version.'), true);
				return;
			}
			if (!response || (response.status && response.status !== 'ok')) {
				var failed = callbacks.concat(officeWriterPendingSaveCallbacks);
				officeWriterPendingSaveCallbacks = [];
				officeWriterSaveFailed(state, failed, (response && response.error) || jawnosT('The document could not be saved.'), false);
				return;
			}
			state.version = response.version !== undefined ? response.version : state.version;
			officeNoteSavedHead(state, state.version);
			state.saving = false;
			var queuedDirty = !!state.queuedDirty;
			state.queued = false;
			state.queuedDirty = false;
			var waiting = callbacks.concat(officeWriterPendingSaveCallbacks);
			officeWriterPendingSaveCallbacks = [];
			officeWriterSaveButton(true);
			officeStatus(jawnosT('Saved.'));
			if (queuedDirty) {
				state.dirty = true;
				officeWriterPendingSaveCallbacks = waiting;
				officeWriterScheduleSave();
			}
			else {
				state.dirty = false;
				state.dirtySince = null;
				state.historyBase = officeWriterHistoryText(state.model);
				if (typeof jawnosTextDraftClear == 'function') { jawnosTextDraftClear(officeWriterHistoryKey(state)); }
				if (typeof officeLocalCopyNotice == 'function') { officeLocalCopyNotice('', '', null); }
				officeWriterCallSaveCallbacks(waiting, true);
			}
		},
		error: function(xhr) {
			officeWindowBind(win);
			if (officeWriterEdit !== state) {
				officeWriterCallSaveCallbacks(callbacks.concat(officeWriterPendingSaveCallbacks), false);
				officeWriterPendingSaveCallbacks = [];
				return;
			}
			var data = xhr && xhr.responseJSON;
			var all = callbacks.concat(officeWriterPendingSaveCallbacks);
			officeWriterPendingSaveCallbacks = [];
			if ((xhr && xhr.status === 409) || (data && data.status === 'conflict')) {
				officeWriterSaveFailed(state, all, (data && data.error) || jawnosT('This document changed elsewhere; reload to fetch the saved version.'), true);
			}
			else {
				officeWriterSaveFailed(state, all, (data && data.error) || jawnosT('The document could not be saved.'), false);
			}
		}
	});
}

function officeWriterReload() {
	var state = officeWriterEdit;
	if (!state) { return; }
	officeWriterLoadDocument(state.uuid, function(ok) {
		if (!ok) { return; }
		officePick('#office_writer_mount .office_writer_reload').hide();
		officeWriterRender();
		officeStatus(jawnosT('Reloaded the saved version.'));
	});
}

// --- export / attach ----------------------------------------------------------

function officeWriterDocxFilename(title) {
	var out = String(title || '').replace(/[\x00-\x1f\/\\]/g, '').trim();
	if (!out) { out = 'document'; }
	return out + '.docx';
}

function officeWriterExportNote(report) {
	var parts = [];
	if (report && report.imagesDropped > 0) { parts.push(report.imagesDropped + ' ' + jawnosT('images dropped')); }
	if (report && report.linksFlattened > 0) { parts.push(report.linksFlattened + ' ' + jawnosT('links flattened')); }
	if (!parts.length) { return ''; }
	return ' ' + jawnosT('Some features were dropped:') + ' ' + parts.join(', ') + '.';
}

// Commit, flush a dirty save (unless conflicted, where the local model is
// exported as-is), then build DOCX bytes via 09_docx.js. onDone(bytes, report).
function officeWriterBuildDocxBytes(onDone) {
	var done = (typeof onDone == 'function') ? onDone : function() {};
	var win = officeWindowResolve();
	officeWriterCommitActive();
	var state = officeWriterEdit;
	if (!state || !state.model) {
		officeStatus(jawnosT('The document could not be exported.'), true);
		done(null, null);
		return;
	}
	var proceed = function() {
		officeWindowBind(win);
		var live = officeWriterEdit;
		if (!live || !live.model) {
			officeStatus(jawnosT('The document could not be exported.'), true);
			done(null, null);
			return;
		}
		if (typeof officeDocxBuildBytes != 'function') {
			officeStatus(jawnosT('The document could not be exported.'), true);
			done(null, null);
			return;
		}
		officeAssetResolveForExport(live.model, function(exportModel) {
			officeWindowBind(win);
			officeEnsureZip(function() {
				officeWindowBind(win);
				try {
					officeDocxBuildBytes(exportModel, live.title || '', window.JSZip, function(bytes, report) {
						if (!bytes) {
							officeStatus(jawnosT('The document could not be exported.'), true);
						}
						done(bytes || null, report || null);
					});
				}
				catch (e) {
					officeStatus(jawnosT('The document could not be exported.'), true);
					done(null, null);
				}
			}, function() {
				officeStatus(jawnosT('The ZIP library did not load.'), true);
				done(null, null);
			});
		});
	};
	var current = officeWriterEdit;
	if (current && current.dirty && !current.conflict) {
		officeWriterSave(true, function() { proceed(); });
	}
	else {
		proceed();
	}
}

function officeWriterSetExporting(on) {
	var state = officeWriterEdit;
	if (state) { state.exporting = !!on; }
	officeWriterSyncToolbar();
}

function officeWriterExportDocx() {
	var state = officeWriterEdit;
	var win = officeWindowResolve();
	if (!state || state.exporting) { return; }
	officeWriterSetExporting(true);
	officeWriterBuildDocxBytes(function(bytes, report) {
		officeWindowBind(win);
		officeWriterSetExporting(false);
		if (!bytes) { return; }
		var blob = new Blob([bytes], { type: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document' });
		var link = document.createElement('a');
		link.href = URL.createObjectURL(blob);
		link.download = officeWriterDocxFilename(state.title || '');
		document.body.appendChild(link);
		link.click();
		link.remove();
		setTimeout(function() { URL.revokeObjectURL(link.href); }, 0);
		officeStatus(jawnosT('Exported DOCX.') + officeWriterExportNote(report));
	});
}

function officeWriterAttachEmail() {
	var state = officeWriterEdit;
	var win = officeWindowResolve();
	if (!state || state.exporting) { return; }
	officeWriterSetExporting(true);
	officeWriterBuildDocxBytes(function(bytes, report) {
		officeWindowBind(win);
		if (!bytes) {
			officeWriterSetExporting(false);
			return;
		}
		var mime = 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
		var filename = officeWriterDocxFilename(state.title || '');
		var blobFile = null;
		try {
			blobFile = new File([bytes], filename, { type: mime });
		}
		catch (e) {
			officeStatus(jawnosT('The document could not be attached to an email.'), true);
			officeWriterSetExporting(false);
			return;
		}
		var form = new FormData();
		form.append('blob', blobFile);
		form.append('app', 'office_app');
		form.append('timestamp', String(Date.now()));
		form.append('type', 'writer');
		$.ajax({
			url: '/manager/upload_file',
			type: 'POST',
			data: form,
			dataType: 'json',
			processData: false,
			contentType: false,
			success: function(response) {
				officeWindowBind(win);
				var fileUuid = '';
				try {
					var entries = (response && response.file) ? JSON.parse(response.file) : [];
					if (Array.isArray(entries) && entries.length && entries[0]) { fileUuid = entries[0].uuid || ''; }
					else if (entries && entries.uuid) { fileUuid = entries.uuid; }
				}
				catch (e) { fileUuid = ''; }
				if (!fileUuid) {
					officeStatus((response && response.error) || jawnosT('The document could not be attached to an email.'), true);
					officeWriterSetExporting(false);
					return;
				}
				var email = '';
				try { email = localStorage.getItem('mail_email') || localStorage.mail_email || ''; }
				catch (e) { email = ''; }
				$.ajax({
					url: '/manager/office_app/email_compose',
					type: 'GET',
					dataType: 'json',
					data: {
						appt_uuid: response.uuid,
						file_uuid: fileUuid,
						doc_uuid: state.uuid,
						email: email
					},
					success: function(composeResponse) {
						officeWriterSetExporting(false);
						var note = officeWriterExportNote(report);
						if (note) { officeStatus(jawnosT('Exported DOCX.') + note); }
						if (typeof windowDrawerOpener == 'function' && composeResponse && composeResponse.html) {
							windowDrawerOpener('office_app', composeResponse.html);
						}
						else {
							officeStatus((composeResponse && composeResponse.error) || jawnosT('The email could not be composed.'), true);
						}
					},
					error: function(xhr) {
						officeWriterSetExporting(false);
						officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The email could not be composed.'), true);
					}
				});
			},
			error: function(xhr) {
				officeWindowBind(win);
				officeWriterSetExporting(false);
				officeStatus((xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The document could not be attached to an email.'), true);
			}
		});
	});
}

// --- PDF export ------------------------------------------------------------------
// A fresh PDF from the house model via pdf-lib (the same library the PDF
// surface writes with): text blocks flow and paginate, tables rule, images
// embed. Variables resolve for print, exactly as on screen.

function officeWriterPdfFilename(title) {
	return officeWriterDocxFilename(title).replace(/\.docx$/i, '.pdf');
}

async function officeWriterBuildPdfBytes(onDone) {
	var done = (typeof onDone == 'function') ? onDone : function() {};
	var win = officeWindowResolve();
	officeWriterCommitActive();
	var state = officeWriterEdit;
	if (!state || !state.model) {
		officeStatus(jawnosT('The document could not be exported as PDF.'), true);
		done(null);
		return;
	}
	var proceed = function() {
		officeWindowBind(win);
		var live = officeWriterEdit;
		if (!live || !live.model || typeof officeEnsurePdfLib != 'function') {
			officeStatus(jawnosT('The PDF export library did not load.'), true);
			done(null);
			return;
		}
		officeEnsurePdfLib(async function() {
			officeWindowBind(win);
			try {
				if (typeof PDFLib === 'undefined') { throw new Error('pdf-lib missing'); }
				var model = await new Promise(function(resolve) {
					officeAssetResolveForExport(live.model, function(exportModel) { resolve(exportModel); });
				});
				var pageInfo = officeWriterPageOf(model);
				var mmToPt = 72 / 25.4;
				var pageW = pageInfo.wMm * mmToPt;
				var pageH = pageInfo.hMm * mmToPt;
				var mTop = pageInfo.marginMm.t * mmToPt;
				var mRight = pageInfo.marginMm.r * mmToPt;
				var mBottom = pageInfo.marginMm.b * mmToPt;
				var mLeft = pageInfo.marginMm.l * mmToPt;
				var bodyW = Math.max(72, pageW - mLeft - mRight);
				var pdf = await PDFLib.PDFDocument.create();
				var fonts = {
					regular: await pdf.embedFont(PDFLib.StandardFonts.Helvetica),
					bold: await pdf.embedFont(PDFLib.StandardFonts.HelveticaBold),
					italic: await pdf.embedFont(PDFLib.StandardFonts.HelveticaOblique),
					boldItalic: await pdf.embedFont(PDFLib.StandardFonts.HelveticaBoldOblique),
					code: await pdf.embedFont(PDFLib.StandardFonts.Courier)
				};
				var ink = PDFLib.rgb(0.07, 0.07, 0.07);
				var grey = PDFLib.rgb(0.42, 0.42, 0.42);
				var resolve = function(text) {
					return (typeof officeVarResolveText == 'function')
						? officeVarResolveText(text, (officeWriterVariables && officeWriterVariables.tokens) || {})
						: String(text || '');
				};
				var plainText = function(runs) {
					return resolve((Array.isArray(runs) ? runs : []).map(function(r) { return String((r && r.t) || ''); }).join(''));
				};
				var measureAt = function(size) {
					return function(text, fontKey) {
						var font = fonts[fontKey] || fonts.regular;
						return font.widthOfTextAtSize(String(text || ''), size);
					};
				};
				var page = null;
				var y = 0;
				// A floating picture (align left/right) wraps following text beside it
				// until y drops past its bottom edge; clearWrap puts full-width blocks
				// (a table, another picture, a new page) below it first.
				var wrapBand = null;
				var currentBox = function(indent) {
					indent = indent || 0;
					if (wrapBand) {
						if (y > wrapBand.bottom) {
							var off = wrapBand.size + 12;
							if (wrapBand.side === 'left') {
								return { x: mLeft + off + indent, w: Math.max(24, bodyW - off - indent) };
							}
							return { x: mLeft + indent, w: Math.max(24, bodyW - off - indent) };
						}
						wrapBand = null;
					}
					return { x: mLeft + indent, w: Math.max(24, bodyW - indent) };
				};
				var clearWrap = function() {
					if (wrapBand) {
						if (y > wrapBand.bottom) { y = wrapBand.bottom - 4; }
						wrapBand = null;
					}
				};
				var headerLines = [];
				var collectHeaderFooter = function(blocks) {
					var lines = [];
					(Array.isArray(blocks) ? blocks : []).forEach(function(block) {
						if (block && Array.isArray(block.runs)) {
							lines.push(plainText(block.runs));
						}
					});
					return lines;
				};
				headerLines = collectHeaderFooter(model.header);
				var footerLines = collectHeaderFooter(model.footer);
				var bodyTopY = function() {
					return pageH - mTop - (headerLines.length ? 16 : 0);
				};
				var newPage = function() {
					page = pdf.addPage([pageW, pageH]);
					headerLines.forEach(function(line, idx) {
						page.drawText(line, { x: mLeft, y: pageH - mTop + 4 - idx * 12, size: 9, font: fonts.regular, color: grey });
					});
					footerLines.forEach(function(line, idx) {
						page.drawText(line, { x: mLeft, y: Math.max(14, mBottom - 14 - (footerLines.length - 1 - idx) * 12), size: 9, font: fonts.regular, color: grey });
					});
					wrapBand = null;
					y = bodyTopY();
					return page;
				};
				var ensureSpace = function(h) {
					if (!page) { newPage(); return; }
					if (y - h < mBottom + 14) { newPage(); }
				};
				var drawSegments = function(segments, size, x0, maxW, color, fontOverride) {
					var segs = segments.map(function(seg) {
						return { text: seg.text, font: fontOverride || seg.font };
					});
					var lines = officeDocxPdfWrapLines(segs, maxW, measureAt(size));
					var lineH = size * 1.45;
					lines.forEach(function(line) {
						ensureSpace(lineH);
						var x = x0;
						line.forEach(function(seg) {
							var font = fonts[seg.font] || fonts.regular;
							page.drawText(seg.text, { x: x, y: y - size, size: size, font: font, color: color || ink });
							x += font.widthOfTextAtSize(seg.text, size);
						});
						y -= lineH;
					});
					return lines.length * lineH;
				};
				var drawBlockText = function(block, size, indent, fontOverride) {
					var segs = officeDocxPdfSegments(block.runs || []).map(function(seg) {
						return { text: resolve(seg.text), font: seg.font };
					});
					var box = currentBox(indent);
					var h = drawSegments(segs, size, box.x, box.w, ink, fontOverride);
					y -= size * 0.55;
					return h;
				};
				var sizeFor = function(type) {
					if (type === 'h1') { return 20; }
					if (type === 'h2') { return 17; }
					if (type === 'h3') { return 15; }
					if (type === 'h4') { return 13; }
					return 11;
				};
				var drawList = function(block) {
					var items = Array.isArray(block.items) ? block.items : [];
					var counter = 0;
					items.forEach(function(item) {
						var entry = (item && typeof item === 'object') ? item : {};
						var level = Math.max(0, Math.floor(Number(entry.level) || 0));
						var indent = level * 18;
						counter++;
						var marker = block.ordered ? (counter + '. ') : '• ';
						var markerW = fonts.regular.widthOfTextAtSize(marker, 11);
						var segs = officeDocxPdfSegments(entry.runs || []).map(function(seg) {
							return { text: resolve(seg.text), font: seg.font };
						});
						var listBox = currentBox(indent);
						var lines = officeDocxPdfWrapLines(segs, Math.max(24, listBox.w - markerW), measureAt(11));
						if (!lines.length) { lines = [[]]; }
						ensureSpace(16);
						page.drawText(marker, { x: listBox.x, y: y - 11, size: 11, font: fonts.regular, color: ink });
						lines.forEach(function(line, li) {
							ensureSpace(16);
							var x = listBox.x + markerW;
							line.forEach(function(seg) {
								var font = fonts[seg.font] || fonts.regular;
								page.drawText(seg.text, { x: x, y: y - 11, size: 11, font: font, color: ink });
								x += font.widthOfTextAtSize(seg.text, 11);
							});
							y -= 16;
						});
					});
					y -= 5;
				};
				var embeddedBySrc = {};
				var embedImage = async function(src) {
					if (embeddedBySrc[src]) { return embeddedBySrc[src]; }
					var decoded = (typeof officeDocxDecodeDataUrl == 'function') ? officeDocxDecodeDataUrl(src) : null;
					if (!decoded || !decoded.bytes) { return null; }
					var embedded = null;
					try {
						if (decoded.mime === 'image/png') { embedded = await pdf.embedPng(decoded.bytes); }
						else if (decoded.mime === 'image/jpeg') { embedded = await pdf.embedJpg(decoded.bytes); }
					}
					catch (e) { embedded = null; }
					if (embedded) { embeddedBySrc[src] = embedded; }
					return embedded;
				};
				var cellText = function(cell) {
					if (Array.isArray(cell)) {
						return cell.map(function(b) { return (b && Array.isArray(b.runs)) ? plainText(b.runs) : ''; }).join(' ');
					}
					if (cell && Array.isArray(cell.blocks)) {
						return cell.blocks.map(function(b) { return (b && Array.isArray(b.runs)) ? plainText(b.runs) : ''; }).join(' ');
					}
					if (cell && Array.isArray(cell.runs)) { return plainText(cell.runs); }
					return (cell && typeof cell.text === 'string') ? resolve(cell.text) : '';
				};
				var drawTable = function(block) {
					clearWrap();
					var rowsIn = Array.isArray(block.rows) ? block.rows : [];
					if (!rowsIn.length) { return; }
					var cols = 0;
					rowsIn.forEach(function(r) { if (Array.isArray(r)) { cols = Math.max(cols, r.length); } });
					if (!cols) { return; }
					var widths = [];
					var colSpecs = Array.isArray(block.cols) ? block.cols : [];
					var totalSpec = 0;
					for (var ci0 = 0; ci0 < cols; ci0++) {
						var spec = colSpecs[ci0];
						var mm = (typeof spec === 'number') ? spec : (spec && typeof spec === 'object' ? Number(spec.wMm !== undefined ? spec.wMm : spec.width) : NaN);
						widths.push(isFinite(mm) && mm > 0 ? mm : 0);
						totalSpec += widths[widths.length - 1];
					}
					var colWs = widths.map(function(w) {
						return totalSpec > 0 ? bodyW * (w / totalSpec) : bodyW / cols;
					});
					var isHeader = function(ri) {
						if (block.header === true) { return ri === 0; }
						if (typeof block.header === 'number') { return ri < block.header; }
						if (Array.isArray(block.header)) { return ri === 0; }
						return false;
					};
					var covered = {};
					var drawRow = function(row, ri, repeat) {
						var cells = Array.isArray(row) ? row : [];
						var cellLines = [];
						var cellWidths = [];
						var maxLines = 1;
						for (var ci = 0; ci < cols; ci++) {
							var cellIn = cells[ci];
							if (covered[ri + ':' + ci]) {
								cellLines.push([]); cellWidths.push(0); continue;
							}
							// A covered cell (docs/office-roadmap.md §6.3) draws nothing: the anchor
							// above already fills it (a rowspan from an earlier row is in covered).
							if (cellIn && typeof cellIn === 'object' && (cellIn.vmerge === 'continue' || cellIn.spanSlave)) {
								cellLines.push([]); cellWidths.push(0); continue;
							}
							var cspan = 1;
							if (cellIn && typeof cellIn === 'object') {
								var cs = parseInt(cellIn.span, 10);
								if (isFinite(cs) && cs > 1) { cspan = Math.min(cs, cols - ci); }
								if (cellIn.vmerge === 'restart') {
									for (var nr = ri + 1; nr < rowsIn.length; nr++) {
										var below = Array.isArray(rowsIn[nr]) ? rowsIn[nr][ci] : null;
										if (!(below && typeof below === 'object' && below.vmerge === 'continue')) { break; }
										for (var rc = ci; rc < ci + cspan; rc++) { covered[nr + ':' + rc] = true; }
									}
								}
							}
							var w = 0;
							for (var wj = ci; wj < ci + cspan; wj++) { w += colWs[wj]; }
							var text = cellText(cellIn);
							var lines = officeDocxPdfWrapLines([{ text: text, font: 'regular' }], Math.max(24, w - 10), measureAt(11));
							if (!lines.length) { lines = [[]]; }
							cellLines.push(lines);
							cellWidths.push(w);
							maxLines = Math.max(maxLines, lines.length);
							for (var sc = ci + 1; sc < ci + cspan; sc++) {
								cellLines.push([]); cellWidths.push(0);
							}
							ci = ci + cspan - 1;
						}
						var rowH = maxLines * 16 + 7;
						ensureSpace(rowH);
						var x = mLeft;
						var topY = y;
						for (var ci2 = 0; ci2 < cols; ci2++) {
							var cellW = cellWidths[ci2] || 0;
							if (cellW <= 0) { x += colWs[ci2]; continue; }
							if (isHeader(ri)) {
								page.drawRectangle({ x: x, y: topY - rowH, width: cellW, height: rowH, color: PDFLib.rgb(0.85, 0.89, 0.96) });
							}
							page.drawRectangle({ x: x, y: topY - rowH, width: cellW, height: rowH, borderColor: PDFLib.rgb(0.6, 0.6, 0.6), borderWidth: 0.75 });
							cellLines[ci2].forEach(function(line, li) {
								var lx = x + 5;
								line.forEach(function(seg) {
									var font = (isHeader(ri) ? fonts.bold : fonts.regular);
									page.drawText(seg.text, { x: lx, y: topY - 14 - li * 16, size: 11, font: font, color: ink });
									lx += font.widthOfTextAtSize(seg.text, 11);
								});
							});
							x += cellW;
						}
						y = topY - rowH;
					};
					rowsIn.forEach(function(row, ri) {
						drawRow(row, ri, false);
					});
					y -= 6;
				};
				var drawBlocks = async function(blocks) {
					for (var bi = 0; bi < (blocks || []).length; bi++) {
						var block = blocks[bi];
						if (!block || typeof block !== 'object') { continue; }
						var type = String(block.type || 'p');
						if (type === 'break') {
							newPage();
						}
						else if (type === 'list') {
							drawList(block);
						}
						else if (type === 'table') {
							drawTable(block);
						}
						else if (type === 'image') {
							var embedded = null;
							if (typeof block.src === 'string' && block.src) { embedded = await embedImage(block.src); }
							if (embedded) {
								var iw = Math.min(bodyW, embedded.width);
								var ih = embedded.height * (iw / embedded.width);
								var maxH = bodyTopY() - mBottom - 20;
								if (ih > maxH) {
									ih = maxH;
									iw = embedded.width * (ih / embedded.height);
								}
								var imgAlign = (block.align === 'left' || block.align === 'right') ? block.align : 'center';
								if (imgAlign === 'left' || imgAlign === 'right') {
									clearWrap();
									ensureSpace(ih + 10);
									var floatX = imgAlign === 'left' ? mLeft : (mLeft + bodyW - iw);
									page.drawImage(embedded, { x: floatX, y: y - ih, width: iw, height: ih });
									wrapBand = { side: imgAlign, size: iw, bottom: y - ih };
								}
								else {
									clearWrap();
									ensureSpace(ih + 16);
									var imgX = mLeft + (bodyW - iw) / 2;
									page.drawImage(embedded, { x: imgX, y: y - ih, width: iw, height: ih });
									y -= ih + 4;
									if (block.alt) {
										drawSegments([{ text: resolve(String(block.alt)), font: 'italic' }], 9, mLeft, bodyW, grey);
									}
									y -= 5;
								}
							}
							else {
								drawSegments([{ text: resolve(String(block.alt || '[Image]')), font: 'italic' }], 11, mLeft, bodyW, grey);
								y -= 5;
							}
						}
						else if (type === 'placeholder') {
							var phBox = currentBox(0);
							drawSegments([{ text: resolve(String(block.text || block.kind || '')), font: 'italic' }], 11, phBox.x, phBox.w, grey);
							y -= 5;
						}
						else if (type === 'code') {
							var codeSegs = [{ text: plainText(block.runs || []), font: 'code' }];
							var codeBox = currentBox(0);
							drawSegments(codeSegs, 10, codeBox.x, codeBox.w, ink, 'code');
							y -= 4;
						}
						else if (type === 'quote') {
							drawBlockText(block, 11, 14);
						}
						else {
							// p, h1-h6 and anything with runs.
							var size = sizeFor(type);
							var segs = officeDocxPdfSegments(block.runs || []).map(function(seg) {
								var font = seg.font;
								if (/^h[1-6]$/.test(type)) {
									font = (seg.font === 'italic') ? 'boldItalic' : 'bold';
								}
								return { text: resolve(seg.text), font: font };
							});
							var paraBox = currentBox(0);
							var usedH = drawSegments(segs, size, paraBox.x, paraBox.w, ink);
							y -= size * 0.55;
							void usedH;
						}
					}
				};
				newPage();
				await drawBlocks(model.blocks);
				var bytes = await pdf.save();
				done(bytes);
			}
			catch (e) {
				officeStatus(jawnosT('The document could not be exported as PDF.'), true);
				done(null);
			}
		}, function() {
			officeStatus(jawnosT('The PDF export library did not load.'), true);
			done(null);
		});
	};
	var current = officeWriterEdit;
	if (current && current.dirty && !current.conflict) {
		officeWriterSave(true, function() { proceed(); });
	}
	else {
		proceed();
	}
}

function officeWriterExportPdf() {
	var state = officeWriterEdit;
	var win = officeWindowResolve();
	if (!state || state.exporting) { return; }
	officeWriterSetExporting(true);
	officeWriterBuildPdfBytes(function(bytes) {
		officeWindowBind(win);
		officeWriterSetExporting(false);
		if (!bytes) { return; }
		var blob = new Blob([bytes], { type: 'application/pdf' });
		var link = document.createElement('a');
		link.href = URL.createObjectURL(blob);
		link.download = officeWriterPdfFilename(state.title || '');
		document.body.appendChild(link);
		link.click();
		link.remove();
		setTimeout(function() { URL.revokeObjectURL(link.href); }, 0);
		officeStatus(jawnosT('Exported PDF.'));
	});
}

$(document).on('click', '#office_writer_mount .office_writer_export_pdf', function() {
	officeWriterExportPdf();
});

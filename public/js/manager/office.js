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
   10_slides.js
   11_pptx.js
[[/js-split]] */
// The Office app. Phase 1 previews Word and spreadsheet files read-only. A PDF
// is drawn by PDF.js and can be marked up, have its form fields filled, and have
// pages rotated, moved or left out; Save writes a new copy beside the original
// and never changes the original. House documents edit in place: a blank
// spreadsheet grid, a Writer page, or a Presentation deck (slides with Marker
// images, 10_slides.js). The ribbon's New makes a blank document on the surface
// you choose; a plain open starts on a blank page of the surface you last used
// (the server remembers it, action_99960/99972), reusing the previous blank
// while it is still untouched.

var officeVendor = { writer: '', sheet: '', pdf: '', pdflib: '', zip: '' };
var officeVendorWait = { writer: [], sheet: [], pdf: [], pdflib: [], zip: [] };
var officeSelected = null;
var officeSurfaceFilter = '';
var officeAppointmentUuid = '';

// --- embedded image assets ---------------------------------------------------
// An image inserted into a house document is a file the house keeps, named by
// an office_asset row; the model carries only the id. The same route serves
// the bytes for display and for the export resolvers below.
function officeAssetUrl(uuid) {
	return '/manager/office_app/asset?uuid=' + encodeURIComponent(String(uuid || ''));
}

// Upload one picked image against the open house document. onDone(assetUuid)
// is called with an empty value on failure (and the reason is shown).
function officeAssetUpload(file, documentUuid, onDone) {
	var done = (typeof onDone == 'function') ? onDone : function() {};
	if (!file || !documentUuid) { done(''); return; }
	if (!/^image\/(?:png|jpe?g|gif|webp)$/i.test(String(file.type || ''))) {
		officeStatus(jawnosT('Choose a PNG, JPEG, GIF or WebP image.'), true);
		done('');
		return;
	}
	if (file.size > 2 * 1024 * 1024) {
		officeStatus(jawnosT('That image is over 2 MB.'), true);
		done('');
		return;
	}
	var reader = new FileReader();
	reader.onload = function() {
		var data = (typeof reader.result === 'string') ? reader.result : '';
		if (!/^data:image\//i.test(data)) {
			officeStatus(jawnosT('That image could not be read.'), true);
			done('');
			return;
		}
		$.ajax({
			url: '/manager/office_app/asset',
			type: 'POST',
			dataType: 'json',
			data: { uuid: documentUuid, data: data },
			success: function(response) {
				if (!response || response.status !== 'ok' || !response.uuid) {
					officeStatus((response && response.error) || jawnosT('The image could not be stored.'), true);
					done('');
					return;
				}
				done(response.uuid);
			},
			error: function(xhr) {
				var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('The image could not be stored.');
				officeStatus(message, true);
				done('');
			}
		});
	};
	reader.onerror = function() {
		officeStatus(jawnosT('That image could not be read.'), true);
		done('');
	};
	try { reader.readAsDataURL(file); }
	catch (e) {
		officeStatus(jawnosT('That image could not be read.'), true);
		done('');
	}
}

// Resolve asset-backed images on a model COPY to data URLs for an exporter
// that only embeds `src` (DOCX/PPTX/PDF). onDone(modelCopy); the source model
// is never changed, so the saved document keeps its asset ids.
function officeAssetResolveForExport(model, onDone) {
	var done = (typeof onDone == 'function') ? onDone : function() {};
	var copy = null;
	try { copy = JSON.parse(JSON.stringify(model)); }
	catch (e) { copy = null; }
	if (!copy || typeof copy != 'object') { done(model); return; }
	var targets = [];
	var walk = function(node, depth) {
		if (!node || typeof node != 'object' || depth > 20) { return; }
		if (Array.isArray(node)) {
			node.forEach(function(child) { walk(child, depth + 1); });
			return;
		}
		if (node.type === 'image' && typeof node.asset === 'string' && node.asset && typeof node.src !== 'string') {
			targets.push(node);
		}
		Object.keys(node).forEach(function(key) {
			if (key === 'asset') { return; }
			walk(node[key], depth + 1);
		});
	};
	['blocks', 'header', 'footer', 'slides'].forEach(function(key) {
		if (copy[key]) { walk(copy[key], 0); }
	});
	if (!targets.length) { done(copy); return; }
	var fetchDataUrl = function(uuid, cb) {
		var request = new XMLHttpRequest();
		request.open('GET', officeAssetUrl(uuid), true);
		request.responseType = 'blob';
		request.onload = function() {
			if (request.status !== 200 || !request.response) { cb(null); return; }
			var reader = new FileReader();
			reader.onload = function() {
				cb((typeof reader.result === 'string') ? reader.result : null);
			};
			reader.onerror = function() { cb(null); };
			try { reader.readAsDataURL(request.response); }
			catch (e) { cb(null); }
		};
		request.onerror = function() { cb(null); };
		request.send();
	};
	var step = function(index) {
		if (index >= targets.length) { done(copy); return; }
		var node = targets[index];
		fetchDataUrl(node.asset, function(dataUrl) {
			if (dataUrl && /^data:image\//i.test(dataUrl) && dataUrl.length <= 2 * 1024 * 1024) {
				node.src = dataUrl;
				delete node.asset;
			}
			step(index + 1);
		});
	};
	step(0);
}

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
	officeSurfaceFilter = officeSelected.surface || root.attr('data-start-surface') || '';
	root.attr('data-appointment_uuid', officeAppointmentUuid || '');
	officeTabsPaint();
	officeFileFilter();
	officeHeaderPaint();
	officeSavedPopulate();
	if (officeSelected.file) {
		officePreviewLoad(officeSelected.file, officeSelected.type, officeSelected.surface, officeSelected.name, officeSelected.size);
	}
	else {
		// Where the person left off: a blank page of that surface (a blank
		// spreadsheet, a blank page, or a blank deck), not the file list.
		officeOpenStartFor(officeSurfaceFilter);
	}
}

function officeSurfaceKind(kind) {
	return (kind === 'writer' || kind === 'sheet' || kind === 'slides') ? kind : '';
}

// Fire-and-forget: tell the server the surface (and house document, when one
// is open) to remember for the next open. Failure only costs the memory.
function officeRemember(surface, uuid) {
	var data = {};
	if (officeSurfaceKind(surface)) { data.surface = surface; }
	if (uuid) { data.uuid = uuid; }
	if (!Object.keys(data).length) { return; }
	$.ajax({
		url: '/manager/office_app/remember',
		type: 'POST',
		dataType: 'json',
		data: data,
		error: function() {}
	});
}

function officeActiveKind() {
	if (typeof officeSlidesEdit !== 'undefined' && officeSlidesEdit) { return 'slides'; }
	if (typeof officeWriterEdit !== 'undefined' && officeWriterEdit) { return 'writer'; }
	if (typeof officeSheetEdit !== 'undefined' && officeSheetEdit) { return 'sheet'; }
	return officeSurfaceFilter || '';
}

// Best-effort flush of the open editor's dirty edits before a surface switch
// or a New, so leaving a blank page does not strand its text. The save POST
// already in flight still lands server-side if the editor closes first.
function officeFlushActiveEdits() {
	if (typeof officeSlidesEdit !== 'undefined' && officeSlidesEdit && officeSlidesEdit.dirty && !officeSlidesEdit.conflict && typeof officeSlidesSave == 'function') {
		officeSlidesSave(false);
	}
	else if (typeof officeWriterEdit !== 'undefined' && officeWriterEdit && officeWriterEdit.dirty && !officeWriterEdit.conflict && typeof officeWriterSave == 'function') {
		if (typeof officeWriterCommitActive == 'function') { officeWriterCommitActive(); }
		officeWriterSave(false);
	}
	else if (typeof officeSheetEdit !== 'undefined' && officeSheetEdit && officeSheetEdit.dirty && !officeSheetEdit.conflict && typeof officeGridSave == 'function') {
		if (typeof officeGridCommitActive == 'function') { officeGridCommitActive(); }
		officeGridSave(false);
	}
}

function officeSetHouseSelection(kind, title) {
	officeSelected = {
		file: '',
		type: 'office',
		surface: kind || '',
		name: title || '',
		size: ''
	};
	$('#office').attr({
		'data-file': '',
		'data-name': officeSelected.name,
		'data-type': 'office',
		'data-surface': officeSelected.surface,
		'data-size': ''
	});
	officeSurfaceFilter = officeSelected.surface || officeSurfaceFilter;
	officeTabsPaint();
	officeFileFilter();
	officeHeaderPaint();
	officeStatus('');
}

// Is this house model still the blank it was created as? A plain open reuses
// an untouched blank instead of minting a new empty document every time.
function officeModelIsBlank(kind, model) {
	if (!model || typeof model !== 'object') { return false; }
	if (kind === 'sheet') {
		if (!Array.isArray(model.sheets) || model.sheets.length !== 1) { return false; }
		var sheet = model.sheets[0];
		if (!sheet || !Array.isArray(sheet.rows) || (Array.isArray(sheet.merges) && sheet.merges.length)) { return false; }
		for (var r = 0; r < sheet.rows.length; r++) {
			var row = sheet.rows[r] || [];
			for (var c = 0; c < row.length; c++) {
				var cell = row[c];
				if (cell === '' || cell === null || cell === undefined) { continue; }
				if (cell && typeof cell === 'object' && !cell.f && (cell.v === '' || cell.v === null || cell.v === undefined) && !cell.style) { continue; }
				return false;
			}
		}
		return true;
	}
	if (kind === 'writer') {
		var textLen = 0;
		var walk = function(blocks) {
			if (!Array.isArray(blocks)) { return; }
			blocks.forEach(function(block) {
				if (!block || typeof block !== 'object') { return; }
				if (Array.isArray(block.runs)) {
					block.runs.forEach(function(run) { textLen += String((run && run.t) || '').length; });
				}
				if (Array.isArray(block.items)) {
					block.items.forEach(function(item) {
						if (item && Array.isArray(item.runs)) {
							item.runs.forEach(function(run) { textLen += String((run && run.t) || '').length; });
						}
					});
				}
				if (block.type === 'image' || block.type === 'table') { textLen += 1; }
				if (Array.isArray(block.rows)) {
					block.rows.forEach(function(row) {
						if (Array.isArray(row)) { row.forEach(function(cell) { if (cell && Array.isArray(cell.blocks)) { walk(cell.blocks); } }); }
					});
				}
			});
		};
		walk(model.blocks);
		walk(model.header);
		walk(model.footer);
		return textLen === 0;
	}
	if (kind === 'slides') {
		if (!Array.isArray(model.slides) || model.slides.length !== 1) { return false; }
		var slide = model.slides[0] || {};
		if (String(slide.notes || '').trim()) { return false; }
		var shapes = Array.isArray(slide.shapes) ? slide.shapes : [];
		for (var i = 0; i < shapes.length; i++) {
			var shape = shapes[i] || {};
			if (shape.type === 'image' || shape.marker || shape.src || shape.asset) { return false; }
			if (String(shape.text || '').trim()) { return false; }
		}
		return true;
	}
	return false;
}

function officeBlankModelFor(kind) {
	if (kind === 'sheet' && typeof officeSheetBlankModel == 'function') { return officeSheetBlankModel(); }
	if (kind === 'writer' && typeof officeWriterBlankModel == 'function') { return officeWriterBlankModel(); }
	if (kind === 'slides' && typeof officeSlidesBlankModel == 'function') { return officeSlidesBlankModel(); }
	return null;
}

// Open a house document straight into its editor (no loose file behind it).
function officeOpenHouseDocument(uuid, kind) {
	kind = officeSurfaceKind(kind) || officeActiveKind();
	if (!uuid || !kind) { return; }
	if (typeof officePdfRelease == 'function') { officePdfRelease(); }
	officeSurfaceFilter = kind;
	officeTabsPaint();
	officeFileFilter();
	if (kind === 'sheet' && typeof officeSheetBlankOpen == 'function') {
		officeSheetBlankOpen(uuid);
	}
	else if (kind === 'writer' && typeof officeWriterBlankOpen == 'function') {
		officeWriterBlankOpen(uuid);
	}
	else if (kind === 'slides' && typeof officeSlidesOpen == 'function') {
		officeSlidesOpen(uuid);
	}
	else {
		officeStatus(jawnosT('The saved document could not be loaded.'), true);
	}
}

// New: a blank house document on the surface asked for (default: the surface
// on screen), created through the document route and opened in its editor.
function officeNewBlank(kind) {
	kind = officeSurfaceKind(kind) || officeSurfaceKind(officeActiveKind()) || 'sheet';
	var model = officeBlankModelFor(kind);
	if (!model) {
		officeStatus(jawnosT('A blank document could not be made.'), true);
		return;
	}
	officeFlushActiveEdits();
	var titles = {
		writer: jawnosT('Untitled document'),
		sheet: jawnosT('Untitled spreadsheet'),
		slides: jawnosT('Untitled presentation')
	};
	var modelJson = '';
	try { modelJson = JSON.stringify(model); }
	catch (e) {
		officeStatus(jawnosT('A blank document could not be made.'), true);
		return;
	}
	$.ajax({
		url: '/manager/office_app/document',
		type: 'POST',
		dataType: 'json',
		data: {
			uuid: '',
			kind: kind,
			title: titles[kind],
			model: modelJson,
			summary: jawnosT('new blank document'),
			source: 'new'
		},
		success: function(response) {
			if (!response || response.status !== 'ok' || !response.uuid) {
				officeStatus((response && response.error) || jawnosT('A blank document could not be made.'), true);
				return;
			}
			officeRemember(kind, response.uuid);
			officeSavedPopulate();
			officeOpenHouseDocument(response.uuid, kind);
		},
		error: function(xhr) {
			var message = (xhr && xhr.responseJSON && xhr.responseJSON.error) || jawnosT('A blank document could not be made.');
			officeStatus(message, true);
		}
	});
}

// The plain-open landing: reuse the last document while it is still the
// blank it was created as, otherwise start a fresh blank of this surface.
function officeOpenStartFor(kind) {
	kind = officeSurfaceKind(kind) || 'sheet';
	officeSurfaceFilter = kind;
	officeTabsPaint();
	officeFileFilter();
	officeRemember(kind);
	var root = $('#office');
	var lastUuid = root.attr('data-last-document') || '';
	var lastKind = root.attr('data-last-kind') || '';
	if (lastUuid && lastKind === kind) {
		$.ajax({
			url: '/manager/office_app/document',
			type: 'GET',
			dataType: 'json',
			data: { uuid: lastUuid },
			success: function(response) {
				if (response && response.status === 'ok' && officeModelIsBlank(kind, response.model)) {
					officeOpenHouseDocument(lastUuid, kind);
				}
				else {
					officeNewBlank(kind);
				}
			},
			error: function() { officeNewBlank(kind); }
		});
		return;
	}
	officeNewBlank(kind);
}

function officeSavedPopulate() {
	var picker = $('#office_saved_open');
	if (!picker.length) { return; }
	$.ajax({
		url: '/manager/office_app/documents',
		type: 'GET',
		dataType: 'json',
		success: function(response) {
			if (!response || response.status !== 'ok' || !Array.isArray(response.documents)) { return; }
			var labels = { writer: jawnosT('Word document'), sheet: jawnosT('Spreadsheet'), slides: jawnosT('Presentation') };
			picker.empty();
			picker.append($('<option></option>').val('').text(jawnosT('Saved documents…')));
			response.documents.forEach(function(doc) {
				if (!doc || !doc.uuid) { return; }
				var label = (labels[doc.kind] || jawnosT('Office document')) + ': ' + (doc.title || doc.uuid);
				if (doc.version !== undefined) { label += ' (v' + doc.version + ')'; }
				picker.append($('<option></option>').val(doc.uuid).attr('data-kind', doc.kind || '').text(label));
			});
		},
		error: function() {}
	});
}

// Pinch zoom for a surface element: Ctrl+wheel (a trackpad pinch arrives
// the same way in Chromium) and a two-pointer touch pinch both report a
// multiplicative factor to onFactor, which clamps and applies. Listeners are
// native and non-passive so the page itself does not browser-zoom instead.
// The element needs `touch-action: pan-y` (CSS) so the browser leaves the
// pinch to these pointer events while vertical scrolling still works.
function officeAttachPinchZoom(el, onFactor) {
	if (!el || typeof onFactor !== 'function' || !el.addEventListener) { return; }
	el.addEventListener('wheel', function(e) {
		if (!e.ctrlKey && !e.metaKey) { return; }
		e.preventDefault();
		var factor = Math.exp(-(Number(e.deltaY) || 0) * 0.0015);
		if (factor < 0.8) { factor = 0.8; }
		if (factor > 1.25) { factor = 1.25; }
		onFactor(factor);
	}, { passive: false });
	var pointers = {};
	var pinchDist = 0;
	var distance = function() {
		var ids = Object.keys(pointers);
		if (ids.length < 2) { return 0; }
		var a = pointers[ids[0]];
		var b = pointers[ids[1]];
		var dx = a.x - b.x;
		var dy = a.y - b.y;
		return Math.sqrt(dx * dx + dy * dy);
	};
	el.addEventListener('pointerdown', function(e) {
		pointers[e.pointerId] = { x: e.clientX, y: e.clientY };
		if (Object.keys(pointers).length === 2) { pinchDist = distance(); }
	});
	el.addEventListener('pointermove', function(e) {
		if (!pointers[e.pointerId]) { return; }
		pointers[e.pointerId] = { x: e.clientX, y: e.clientY };
		if (Object.keys(pointers).length >= 2 && pinchDist > 0) {
			var d = distance();
			if (d > 0) {
				var ratio = d / pinchDist;
				if (ratio < 0.8) { ratio = 0.8; }
				if (ratio > 1.25) { ratio = 1.25; }
				onFactor(ratio);
				pinchDist = d;
			}
		}
	});
	var release = function(e) {
		delete pointers[e.pointerId];
		if (Object.keys(pointers).length < 2) { pinchDist = 0; }
	};
	el.addEventListener('pointerup', release);
	el.addEventListener('pointercancel', release);
}

// Variables on every surface: $app->setting; tokens display resolved (the
// stored model always keeps the token, exactly like sheet cells). The
// canonical key mirrors the server's unformat_name app casing so a token
// typed any-case finds the value the variables route resolved.
function officeVarCanonical(rawApp, setting) {
	var app = String(rawApp || '');
	app = app.replace(/^\$\{/, '').replace(/\}$/, '').replace(/^\$/, '');
	app = app.toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '');
	return '$' + app + '->' + String(setting || '');
}

function officeVarResolveText(text, tokens) {
	var value = String(text === null || text === undefined ? '' : text);
	if (!tokens || !value) { return value; }
	return value.replace(/(\$\{[^}&\n]+\}|\$?[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)*)->([A-Za-z0-9_]+);?/g, function(match, rawApp, setting) {
		var key = officeVarCanonical(rawApp, setting);
		return (key in tokens) ? String(tokens[key]) : match;
	});
}

// Fetch one document's variable list + resolved token map (99970).
function officeFetchVariables(uuid, onDone) {
	var done = (typeof onDone == 'function') ? onDone : function() {};
	if (!uuid) { done({ list: [], tokens: {} }); return; }
	$.ajax({
		url: '/manager/office_app/variables',
		type: 'GET',
		dataType: 'json',
		data: { uuid: uuid },
		success: function(response) {
			if (!response || (response.status && response.status !== 'ok')) {
				done({ list: [], tokens: {} });
				return;
			}
			done({
				list: Array.isArray(response.variables) ? response.variables : [],
				tokens: (response.tokens && typeof response.tokens === 'object') ? response.tokens : {}
			});
		},
		error: function() { done({ list: [], tokens: {} }); }
	});
}

// One context-menu implementation for every surface: a flat list where an
// item may carry children (a fly-out submenu, opened on hover or tap) or a
// custom row (built by item.custom(el), e.g. a colour input). A leaf click
// closes the menu, then item.pick() runs. Outside pointerdown, scroll, and
// Escape close it. Spec item: {label, active, disabled, children, custom, sep, pick}.
var officeContextMenuCloseCurrent = null;

function officeCloseContextMenus() {
	if (officeContextMenuCloseCurrent) {
		var close = officeContextMenuCloseCurrent;
		officeContextMenuCloseCurrent = null;
		try { close(); } catch (e) {}
	}
}

function officeOpenContextMenu(clientX, clientY, spec) {
	officeCloseContextMenus();
	var menu = document.createElement('div');
	menu.className = 'office_context_menu';
	menu.setAttribute('role', 'menu');
	var closed = false;
	var close = function() {
		if (closed) { return; }
		closed = true;
		try { menu.remove(); } catch (e) {}
		try { document.removeEventListener('pointerdown', onOutside, true); } catch (e) {}
		try { window.removeEventListener('scroll', onScroll, true); } catch (e) {}
		try { document.removeEventListener('keydown', onKey, true); } catch (e) {}
		if (officeContextMenuCloseCurrent === close) { officeContextMenuCloseCurrent = null; }
	};
	var onOutside = function(e) {
		if (!menu.contains(e.target)) { close(); }
	};
	var onScroll = function() { close(); };
	var onKey = function(e) {
		if (e.key === 'Escape' || e.keyCode === 27) { close(); }
	};
	var hideFlyouts = function(except) {
		Array.prototype.slice.call(menu.querySelectorAll('.office_context_submenu')).forEach(function(fly) {
			if (fly !== except) { fly.style.display = 'none'; }
		});
	};
	var showFlyout = function(btn) {
		var fly = btn._officeFlyout;
		if (!fly) { return; }
		hideFlyouts(fly);
		fly.style.display = 'block';
		var left = btn.offsetLeft + btn.offsetWidth - 2;
		var top = btn.offsetTop - 4;
		if (left + fly.offsetWidth > (window.innerWidth || 0) - 6) {
			left = btn.offsetLeft - fly.offsetWidth + 2;
		}
		if (left < 6) { left = 6; }
		fly.style.left = left + 'px';
		fly.style.top = top + 'px';
	};
	var buildItems = function(container, items) {
		(items || []).forEach(function(item) {
			if (!item) { return; }
			if (item.sep) {
				var sep = document.createElement('div');
				sep.className = 'office_context_sep';
				container.appendChild(sep);
				return;
			}
			if (typeof item.custom == 'function') {
				var customRow = document.createElement('div');
				customRow.className = 'office_context_custom';
				item.custom(customRow);
				container.appendChild(customRow);
				return;
			}
			var btn = document.createElement('button');
			btn.type = 'button';
			btn.className = 'office_context_item' + (item.active ? ' active' : '') + (item.disabled ? ' disabled' : '');
			if (item.disabled) { btn.setAttribute('aria-disabled', 'true'); }
			btn.textContent = String(item.label || '');
			if (Array.isArray(item.children) && item.children.length) {
				var arrow = document.createElement('span');
				arrow.className = 'office_context_arrow';
				arrow.textContent = '▸';
				btn.appendChild(arrow);
				var fly = document.createElement('div');
				fly.className = 'office_context_submenu';
				fly.setAttribute('role', 'menu');
				buildItems(fly, item.children);
				fly.style.display = 'none';
				btn._officeFlyout = fly;
				menu.appendChild(fly);
				btn.addEventListener('mouseenter', function() { showFlyout(btn); });
			}
			btn.addEventListener('click', function(ev) {
				if (item.disabled) { return; }
				if (Array.isArray(item.children) && item.children.length) {
					ev.preventDefault();
					if (btn._officeFlyout && btn._officeFlyout.style.display === 'block') {
						btn._officeFlyout.style.display = 'none';
					}
					else {
						showFlyout(btn);
					}
					return;
				}
				close();
				if (typeof item.pick == 'function') { item.pick(); }
			});
			container.appendChild(btn);
		});
	};
	buildItems(menu, spec);
	document.body.appendChild(menu);
	var menuW = menu.offsetWidth || 180;
	var menuH = menu.offsetHeight || 200;
	var vw = window.innerWidth || 0;
	var vh = window.innerHeight || 0;
	var x = Math.min(Math.max(Number(clientX) || 0, 6), Math.max(6, vw - menuW - 6));
	var y = Math.min(Math.max(Number(clientY) || 0, 6), Math.max(6, vh - menuH - 6));
	menu.style.left = x + 'px';
	menu.style.top = y + 'px';
	try { document.addEventListener('pointerdown', onOutside, true); } catch (e) {}
	try { window.addEventListener('scroll', onScroll, true); } catch (e) {}
	try { document.addEventListener('keydown', onKey, true); } catch (e) {}
	officeContextMenuCloseCurrent = close;
	return { el: menu, close: close };
}

// Print the active surface through a throwaway iframe (the manager desktop
// around the Office window must not print). Each surface builds a complete
// print document: officeWriterPrintHtml / officeSlidesPrint / officeSheetPrint.
function officePrintHtml(html) {
	if (!html) { return false; }
	var iframe = document.createElement('iframe');
	iframe.className = 'office_print_frame';
	iframe.setAttribute('aria-hidden', 'true');
	iframe.style.cssText = 'position:fixed;right:0;bottom:0;width:1px;height:1px;border:0;opacity:0.01;';
	document.body.appendChild(iframe);
	var printed = false;
	var finish = function() {
		if (printed) { return; }
		printed = true;
		try {
			iframe.contentWindow.focus();
			iframe.contentWindow.print();
		}
		catch (e) {}
		setTimeout(function() {
			try { iframe.remove(); } catch (e) {}
		}, 1000);
	};
	try {
		var doc = iframe.contentDocument;
		doc.open();
		doc.write(html);
		doc.close();
	}
	catch (e) {
		try { iframe.remove(); } catch (ignored) {}
		return false;
	}
	if (iframe.contentDocument && iframe.contentDocument.readyState === 'complete') {
		setTimeout(finish, 60);
	}
	else {
		iframe.onload = function() { setTimeout(finish, 60); };
		setTimeout(finish, 800);
	}
	return true;
}

function officePrintActive() {
	var kind = officeActiveKind();
	if (kind === 'writer' && typeof officeWriterPrint == 'function') {
		officeWriterPrint();
	}
	else if (kind === 'slides' && typeof officeSlidesPrint == 'function') {
		officeSlidesPrint();
	}
	else if (kind === 'sheet' && typeof officeSheetPrint == 'function') {
		officeSheetPrint();
	}
	else {
		officeStatus(jawnosT('Open a document first, then print it.'), true);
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
	if (typeof officeSlidesClose == 'function') { officeSlidesClose(); }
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
	if (officeSurfaceKind(officeSelected.surface)) { officeRemember(officeSelected.surface); }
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
		if (typeof officeSlidesPreview == 'function') {
			officeSlidesPreview(officeSelected.file);
		}
		else {
			officeUnavailable('Presentation files open read-only here. Press New for a blank deck you can edit.');
		}
		return;
	}
	officeUnavailable('This format has no preview yet. Download it or open it with another app.');
}


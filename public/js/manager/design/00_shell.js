// The Design shell: boots the page, keeps the Design document in sync with the
// shared project record (load, save), switches the views, draws the raster
// underlay and the sketch grid, registers packs through the kernel <-> pack
// contract, and hands the project back to Marker ("Open as drawing").
// The document v1 shape, and subs::design_load/design_save/design_pack_contract,
// belong to the domain layer (lib/JawnOS/Domain/Design.pm, slice 1b).

function designT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function designStatus(message) {
	var $msg = $('#design_status_message');
	if ($msg.length) { $msg.text(message || ''); }
}

// ---- pack contract: packs are data and register their own JS part ----------
// The kernel <-> pack contract (subs::design_pack_contract) names the global
// registry `jawnosDesignPacks` and the `registerDesignPack(id, def)` entry; a
// pack JS part under public/js/manager/design/packs/<id>.js calls it.
var jawnosDesignPacks = {};

function registerDesignPack(name, def) {
	name = String(name || '').toLowerCase();
	if (!/^[a-z0-9_]{1,40}$/.test(name) || !def || typeof def !== 'object') { return false; }
	def.id = name;
	if (!def.title) { def.title = name; }
	jawnosDesignPacks[name] = def;
	designState.packs[name] = def;
	if (typeof def.init === 'function') {
		try { def.init(designState); } catch (e) { designStatus(String(e)); }
	}
	designStatus(designT('Pack ready: ') + name);
	designRenderPacks();
	return true;
}

function designPackRegister(name, def) {
	return registerDesignPack(name, def);
}

function designPackGet(name) {
	return designState.packs[String(name || '').toLowerCase()] || null;
}

function designRenderPacks() {
	var host = $('#design_packs');
	if (!host.length) { return; }
	host.empty();
	var names = Object.keys(designState.packs);
	if (!names.length) {
		host.append($('<div class="design_hint_line"></div>').text(designT('No pack loaded.')));
		return;
	}
	$.each(names, function (i, name) {
		host.append($('<div class="design_pack_row"></div>').text(designState.packs[name].title || name));
	});
}

// Load a pack's JS part on demand. Packs live in public/js/manager/design/packs/
// and call designPackRegister() when they execute, so a new domain is a pack
// file plus at most one primitive and never an edit to the kernel.
function designPackLoad(name) {
	name = String(name || '').toLowerCase();
	if (!/^[a-z0-9_]{1,40}$/.test(name)) { return; }
	if (designState.packs[name]) { return; }
	if (document.getElementById('design_pack_script_' + name)) { return; }
	var script = document.createElement('script');
	script.id = 'design_pack_script_' + name;
	script.src = '/js/manager/design/packs/' + name + '.js';
	script.onload = function () { designStatus(designT('Pack loaded: ') + name); };
	script.onerror = function () { script.remove(); };
	document.head.appendChild(script);
}

function designPackFetch() {
	$.ajax({
		url: '/manager/design/packs',
		type: 'GET',
		dataType: 'json',
		success: function (response) {
			if (response && response.contract) {
				designState.contract = response.contract;
				designState.contractKeys = Object.keys(response.contract);
			}
		}
	});
}

// ---- the document and the shared project session ---------------------------
function designDoc() {
	if (!designState.doc) { designState.doc = designDefaultDoc(); }
	return designState.doc;
}

function designUnit() {
	var doc = designDoc();
	var units = doc.units;
	if (units && typeof units === 'object') { return units.display || 'cm'; }
	return (typeof units === 'string' && units) ? units : 'cm';
}

function designSetUnit(unit) {
	var doc = designDoc();
	if (doc.units && typeof doc.units === 'object') { doc.units.display = unit; }
	else { doc.units = { display: unit }; }
}

function designSketchLayer() {
	var doc = designDoc();
	var layers = doc.layers || [];
	for (var i = 0; i < layers.length; i++) {
		if (layers[i] && layers[i].kind === 'sketch') { return layers[i]; }
	}
	var sketch = { kind: 'sketch', geometry: [], constraints: [] };
	doc.layers = layers.concat([sketch]);
	return sketch;
}

function designSession() {
	return designState.session || $('#design_session').val() || '';
}

function designSetSession(uuid) {
	designState.session = uuid || '';
	$('#design_session').val(designState.session);
	$('#design_status_session').text(designState.session);
}

function designApplyLoaded(loaded) {
	if (!loaded) { return; }
	if (loaded.document && typeof loaded.document === 'object') {
		designState.doc = loaded.document;
	}
	else if (loaded.design && typeof loaded.design === 'object') {
		designState.doc = loaded.design;
	}
	designState.layers = loaded.layers || [];
	if (loaded.session && typeof loaded.session === 'string') { designSetSession(loaded.session); }
	designSyncBar();
	designRenderLayers();
	designRenderUnderlay();
	designDrawSketch();
	if (typeof designSketchSync === 'function') { designSketchSync(); }
	if (typeof designConsultantRestoreLog === 'function') { designConsultantRestoreLog(); }
}

function designSyncBar() {
	var doc = designDoc();
	$('#design_name').val(doc.name || 'Design');
	$('#design_units').val(designUnit());
	if (doc.pack !== undefined) { $('#design_pack').val(doc.pack || ''); }
	$('#design_status_units').text(designUnit());
	$('#design_status_view').text(designViewLabel(designState.view));
}

function designViewLabel(view) {
	if (view === 'view3d') { return designT('3D view'); }
	if (view === 'sheet') { return designT('Sheet'); }
	if (view === 'graph') { return designT('Graph'); }
	return designT('2D sketch');
}

// Read the shared project record (session = the Marker session uuid) so the
// raster underlay and the Design document come from the same record.
function designLoad(session) {
	if (!session) { return; }
	$.ajax({
		url: '/manager/design/document',
		type: 'GET',
		dataType: 'json',
		data: { session: session },
		success: function (response) {
			if (!response || !response.ok) { return; }
			response.session = response.session || session;
			designApplyLoaded(response);
		},
		error: function () { designStatus(designT('Could not load the project.')); }
	});
}

function designCollectDoc() {
	var doc = designDoc();
	doc.name = ($('#design_name').val() || doc.name || 'Design').trim();
	designSetUnit($('#design_units').val() || designUnit());
	doc.pack = ($('#design_pack').val() || '').toLowerCase();
	doc.version = 1;
	return doc;
}

function designSave() {
	if (designState.busy) { return; }
	designState.busy = true;
	var doc = designCollectDoc();
	designStatus(designT('Saving…'));
	$.ajax({
		url: '/manager/design/save',
		type: 'POST',
		dataType: 'json',
		data: {
			session_uuid: designSession(),
			document: JSON.stringify(doc)
		},
		success: function (response) {
			designState.busy = false;
			if (!response || !response.ok) {
				designStatus((response && response.error) || designT('Could not save.'));
				return;
			}
			if (response.document) { designState.doc = response.document; }
			if (response.session || response.session_uuid) {
				designSetSession(response.session || response.session_uuid);
			}
			if (response.layers) { designState.layers = response.layers; }
			designSyncBar();
			designRenderLayers();
			designRenderUnderlay();
			designStatus(designT('Saved.'));
		},
		error: function () {
			designState.busy = false;
			designStatus(designT('Could not save.'));
		}
	});
}

function designNew() {
	designState.doc = designDefaultDoc();
	designState.layers = [];
	designSetSession('');
	if (typeof designProjectSet === 'function') { designProjectSet(''); }
	designSyncBar();
	designRenderLayers();
	designRenderUnderlay();
	designDrawSketch();
	if (typeof designSketchSync === 'function') { designSketchSync(); }
	if (typeof designConsultantRestoreLog === 'function') { designConsultantRestoreLog(); }
	designStatus(designT('New design.'));
}

// "Open as drawing" hands the shared project back to Marker: the same session
// opens in a Marker window with its raster layers (/manager/marker?session=).
function designOpenAsDrawing() {
	var session = designSession();
	if (!session) {
		designStatus(designT('Save the design first so it has a drawing project.'));
		return;
	}
	var url = '/manager/marker?session=' + encodeURIComponent(session);
	jawnosLoadApp('marker', function () {
		if (typeof markerSessionOpen === 'function') { markerSessionOpen(session); return; }
		$.ajax({
			url: '/manager/marker',
			type: 'GET',
			data: { session: session, window_maker: 'yes', timestamp: Date.now() },
			success: function (response) {
				windowMaker(response);
				if (typeof markerInit === 'function') { markerInit(); }
			}
		});
	});
	void url;
}

// ---- the views -------------------------------------------------------------
function designSetView(view) {
	if (view !== 'view3d' && view !== 'sheet' && view !== 'graph') { view = 'sketch'; }
	designState.view = view;
	$('#design_sketch_view').toggle(view === 'sketch');
	$('#design_view3d').toggle(view === 'view3d');
	$('#design_sheet').toggle(view === 'sheet');
	$('#design_graph').toggle(view === 'graph');
	$('.design_view').removeClass('selected').attr('aria-selected', 'false');
	$('.design_view[view="' + view + '"]').addClass('selected').attr('aria-selected', 'true');
	$('#design_status_view').text(designViewLabel(view));
	if (view === 'view3d') { designView3dOpen(); }
	if (view === 'sheet') { designRenderSheet(); }
	if (view === 'graph') { designRenderGraph(); }
}

// The 3D viewport loads three.js only when the view is first opened.
function designView3dOpen() {
	var panel = document.getElementById('design_view3d');
	if (!panel) { return; }
	if (!document.getElementById('design_three_script')) {
		var script = document.createElement('script');
		script.id = 'design_three_script';
		script.src = '/js/three.min.js';
		script.onload = function () { designView3dRender(); };
		script.onerror = function () { panel.innerHTML = '<div class="design_hint_line">' + designT('The 3D view needs three.js.') + '</div>'; };
		document.head.appendChild(script);
	}
	else {
		designView3dRender();
	}
}

function designView3dRender() {
	if (typeof designView3dShow === 'function') { designView3dShow(); return; }
	var panel = document.getElementById('design_view3d');
	if (!panel) { return; }
	var doc = designDoc();
	if (!panel.getAttribute('data-ready')) {
		panel.setAttribute('data-ready', '1');
		panel.innerHTML = '<div class="design_hint_line">' + designT('3D view') + '</div><div id="design_view3d_info" class="design_hint_line"></div>';
	}
	var info = document.getElementById('design_view3d_info');
	if (info) { info.textContent = designT('Entities') + ': ' + (doc.entities || []).length + ' · ' + designT('Pack') + ': ' + (doc.pack || designT('Generic')); }
}

// The sheet view lists what a maker receives: the design's name, layers,
// entities and parameters (the packet builder lands in a later slice).
function designRenderSheet() {
	var panel = document.getElementById('design_sheet');
	if (!panel) { return; }
	var doc = designDoc();
	var html = '<div class="design_sheet_head">' + designT('Sheet') + '</div>';
	html += '<div class="design_sheet_row">' + designT('Name') + ': ' + designEscape(doc.name || 'Design') + '</div>';
	html += '<div class="design_sheet_row">' + designT('Units') + ': ' + designEscape(designUnit()) + '</div>';
	html += '<div class="design_sheet_row">' + designT('Pack') + ': ' + designEscape(doc.pack || designT('Generic')) + '</div>';
	html += '<div class="design_sheet_row">' + designT('Entities') + ': ' + (doc.entities || []).length + '</div>';
	html += '<div class="design_sheet_row">' + designT('Parameters') + ': ' + Object.keys(doc.params || {}).length + '</div>';
	panel.innerHTML = html;
}

function designRenderGraph() {
	if (typeof designGraphShow === 'function') { designGraphShow(); return; }
	var panel = document.getElementById('design_graph');
	if (!panel) { return; }
	var doc = designDoc();
	panel.innerHTML = '<div class="design_sheet_head">' + designT('Graph') + '</div>'
		+ '<div class="design_hint_line">' + designT('Entities') + ': ' + (doc.entities || []).length + '</div>';
}

function designEscape(value) {
	return String(value == null ? '' : value)
		.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
		.replace(/"/g, '&quot;');
}

// ---- the layers, the underlay and the sketch canvas ------------------------
function designRenderLayers() {
	var doc = designDoc();
	var host = $('#design_layers');
	if (!host.length) { return; }
	host.empty();
	$.each(doc.layers || [], function (i, layer) {
		var name = (layer.kind === 'raster' ? designT('Drawing') : designT('Sketch')) + ' — ' + (layer.ref || layer.id || i);
		host.append($('<div class="design_layer"></div>').attr('kind', layer.kind || '').text(name));
	});
}

// The first raster layer that carries a picture is the underlay: session.layers[0]
// is the Marker raster PNG data URL from the shared record.
function designRenderUnderlay() {
	var canvas = document.getElementById('design_underlay');
	if (!canvas) { return; }
	var ctx = canvas.getContext('2d');
	ctx.clearRect(0, 0, canvas.width, canvas.height);
	var image = null;
	for (var i = 0; i < designState.layers.length; i++) {
		var layer = designState.layers[i];
		if (layer && (layer.image || layer.data_url)) { image = layer.image || layer.data_url; break; }
	}
	if (!image) { return; }
	var img = new Image();
	img.onload = function () {
		canvas.width = img.naturalWidth || canvas.width;
		canvas.height = img.naturalHeight || canvas.height;
		ctx.drawImage(img, 0, 0);
		designDrawSketch();
	};
	img.src = image;
}

// A light grid in the design's display unit; sketch geometry is drawn in the
// same document coordinates.
function designDrawSketch() {
	var canvas = document.getElementById('design_sketch_canvas');
	if (!canvas) { return; }
	var underlay = document.getElementById('design_underlay');
	if (underlay && underlay.width && canvas.width !== underlay.width) { canvas.width = underlay.width; canvas.height = underlay.height; }
	var ctx = canvas.getContext('2d');
	if (!canvas.width) { canvas.width = 816; canvas.height = 600; }
	ctx.clearRect(0, 0, canvas.width, canvas.height);
	ctx.save();
	ctx.strokeStyle = 'rgba(0,0,0,0.12)';
	ctx.lineWidth = 1;
	var step = 20;
	for (var x = 0; x < canvas.width; x += step) {
		ctx.beginPath(); ctx.moveTo(x + 0.5, 0); ctx.lineTo(x + 0.5, canvas.height); ctx.stroke();
	}
	for (var y = 0; y < canvas.height; y += step) {
		ctx.beginPath(); ctx.moveTo(0, y + 0.5); ctx.lineTo(canvas.width, y + 0.5); ctx.stroke();
	}
	var sketch = designSketchLayer();
	if (typeof designSketchDraw === 'function') { designSketchDraw(ctx); }
	else {
		ctx.strokeStyle = '#1b4f9c';
		ctx.lineWidth = 2;
		$.each(sketch.geometry || [], function (i, item) {
			if (!item || item.type !== 'line' || !item.from || !item.to) { return; }
			ctx.beginPath();
			ctx.moveTo(item.from.x, item.from.y);
			ctx.lineTo(item.to.x, item.to.y);
			ctx.stroke();
		});
	}
	ctx.restore();
}

// ---- boot ------------------------------------------------------------------
function designInit() {
	if (!$('#design').length) { return; }
	designState.doc = (typeof designStart === 'object' && designStart) ? designStart : designDefaultDoc();
	var session = $('#design_session').val() || '';
	designSetSession(session);
	designSyncBar();
	designRenderLayers();
	designRenderUnderlay();
	designDrawSketch();
	if (typeof designSketchInit === 'function') { designSketchInit(); }
	designPackFetch();
	designRenderPacks();
	if (designDoc().pack) { designPackLoad(designDoc().pack); }
	if (session) { designLoad(session); }
}

// Open the Design window on a shared project session (Marker's "Design this
// drawing" and the start menu both land here).
function designOpen(session) {
	var url = '/manager/design';
	if (session) { url += '?session=' + encodeURIComponent(session); }
	if ($('#design').length) { designSetSession(session || ''); if (session) { designLoad(session); } return; }
	if (typeof jawnosLoadApp === 'function') {
		jawnosLoadApp('design', function () { designWindowOpen(session); });
		return;
	}
	designWindowOpen(session);
}

function designWindowOpen(session) {
	$.ajax({
		url: '/manager/design',
		type: 'GET',
		data: { session: session || '', window_maker: 'yes', timestamp: Date.now(), browser_tab_id: (typeof bti !== 'undefined' ? bti : '') },
		success: function (response) {
			windowMaker(response);
			if (typeof designInit === 'function') { designInit(); }
		}
	});
}

$(document).on('click', '#design_toggle', function () {
	if ($('#design').length) {
		var wind = $('#design').closest('.wind');
		if (wind.length) { wind.show(); }
		return;
	}
	designWindowOpen('');
});
$(document).on('click', '#design_save, .design_save', function () { designSave(); });
$(document).on('click', '#design_new, .design_new', function () { designNew(); });
$(document).on('click', '#design_open_drawing, .design_open_drawing', function () { designOpenAsDrawing(); });
$(document).on('click', '.design_view', function () { designSetView($(this).attr('view')); });
$(document).on('change', '#design_units', function () {
	designSetUnit($(this).val() || 'cm');
	$('#design_status_units').text(designUnit());
	if (typeof designSketchDimensionsRefresh === 'function') { designSketchDimensionsRefresh(); }
});
$(document).on('change', '#design_pack', function () {
	designDoc().pack = ($(this).val() || '').toLowerCase();
	if (designDoc().pack) { designPackLoad(designDoc().pack); }
});
$(document).on('click', '.design_layer_add', function () {
	var doc = designDoc();
	var n = (doc.layers || []).length + 1;
	doc.layers = (doc.layers || []).concat([{ kind: 'raster', ref: 'layer:' + n }]);
	designRenderLayers();
});
$(document).on('click', '.design_group_head', function () {
	var body = $(this).next('.design_group_body');
	body.toggle();
});

// ---- keyboard shortcuts and tab navigation --------------------------------
function designShortcutAllowed() {
	if (!$('#design').length) { return false; }
	var active = document.activeElement;
	if (active && $(active).closest('#design').length) { return true; }
	var wind = $('#design').closest('.wind');
	if (!wind.length || !wind.is(':visible')) { return false; }
	if (active && active !== document.body) {
		var other = $(active).closest('.wind');
		if (other.length && !other.is(wind)) { return false; }
	}
	return true;
}

function designTypingField(el) {
	if (!el) { return false; }
	var tag = String(el.tagName || '').toLowerCase();
	return tag === 'input' || tag === 'textarea' || tag === 'select' || !!el.isContentEditable;
}

$(document).on('keydown', function (e) {
	if (!designShortcutAllowed()) { return; }
	var key = String(e.key || '').toLowerCase();
	var mod = e.ctrlKey || e.metaKey;
	if (mod && !e.altKey) {
		if (key === 's') {
			e.preventDefault();
			if (e.shiftKey) {
				if (typeof designProjectSave === 'function') { designProjectSave(); }
			}
			else if (typeof designSave === 'function') { designSave(); }
			return;
		}
		if (key === 'o' && !e.shiftKey) {
			e.preventDefault();
			if (typeof designProjectsDialogShow === 'function') { designProjectsDialogShow(); }
			return;
		}
		if (key === 'n' && !e.shiftKey) {
			e.preventDefault();
			designNew();
			return;
		}
	}
	if (e.altKey && !mod && !e.shiftKey && /^[1-4]$/.test(String(e.key || ''))) {
		if (designTypingField(document.activeElement)) { return; }
		e.preventDefault();
		var views = ['sketch', 'view3d', 'sheet', 'graph'];
		designSetView(views[parseInt(e.key, 10) - 1]);
	}
});

$(document).on('keydown', '.design_view_bar', function (e) {
	if (e.key !== 'ArrowLeft' && e.key !== 'ArrowRight') { return; }
	var $tabs = $(this).find('.design_view');
	if (!$tabs.length) { return; }
	var i = $tabs.index(document.activeElement);
	if (i < 0) { i = $tabs.index($tabs.filter('.selected')); }
	if (i < 0) { i = 0; }
	var next = e.key === 'ArrowRight' ? (i + 1) % $tabs.length : (i - 1 + $tabs.length) % $tabs.length;
	e.preventDefault();
	$tabs.eq(next).focus().trigger('click');
});

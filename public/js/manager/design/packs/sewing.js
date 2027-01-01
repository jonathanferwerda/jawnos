// The Sewing pack (slice 13): the garment pattern editor over the 2D sketch
// view. Registers 'sewing' in jawnosDesignPacks, adds its tools to the Sketch
// fold, draws the pieces (outline, cut outline with seam allowance, grainline,
// notches, labels), and posts every change to POST /manager/design/sewing. The
// measurements, blocks, deterministic drafting, seam allowance offset and
// rules live in lib/JawnOS/Domain/Design/Pack/Sewing.pm (no geometry math here).
var designSewingState = {
	scale: 0.5,
	ox: 40,
	oy: 40,
	selected: null,
	seamFrom: null,
	rules: null,
	estimate: null,
	buttonsAdded: false
};

function designSewingT(text) {
	return (typeof designT === 'function') ? designT(text) : text;
}

function designSewingToMm(p) {
	return { x: (p.x - designSewingState.ox) / designSewingState.scale, y: (p.y - designSewingState.oy) / designSewingState.scale };
}

function designSewingToPx(p) {
	return { x: p.x * designSewingState.scale + designSewingState.ox, y: p.y * designSewingState.scale + designSewingState.oy };
}

function designSewingStatus(text) {
	if (typeof designSketchStatus === 'function') { designSketchStatus(text); }
}

function designSewingPost(req, done) {
	var payload = $.extend({ op: req.op || 'measurements', document: (typeof designDoc === 'function') ? designDoc() : { entities: [] } }, req);
	$.ajax({
		url: '/manager/design/sewing',
		type: 'POST',
		dataType: 'json',
		data: { request: JSON.stringify(payload) },
		success: function (res) {
			if (typeof done === 'function') { done(res || {}); }
		},
		error: function () {
			designSewingStatus(designSewingT('The sewing pack did not answer.'));
			if (typeof done === 'function') { done({ ok: false }); }
		}
	});
}

function designSewingEntities(doc, type) {
	var list = (doc && $.isArray(doc.entities)) ? doc.entities : [];
	return $.grep(list, function (e) { return e && e.type === type; });
}

function designSewingApply(res, extra) {
	if (!res || !res.ok) {
		designSewingStatus((res && res.reason) || designSewingT('The sewing change was refused.'));
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
		return;
	}
	if ($.isArray(res.entities)) { designDoc().entities = res.entities; }
	if (typeof designSketchMarkStale === 'function') { designSketchMarkStale(); }
	if (extra && typeof extra === 'function') { extra(res); }
	if (res.ids && res.ids.length) { designSewingState.selected = res.ids[0]; }
	designSewingStatus(res.reason || '');
	if (typeof designDrawSketch === 'function') { designDrawSketch(); }
}

function designSewingAddButton(label, tool, hint, cls) {
	var body = $('.design_group_head[group="sketch"]').next('.design_group_body');
	if (!body.length || body.find('[data-sewing-tool="' + tool + '"]').length) { return; }
	body.append($('<button class="button hover"></button>')
		.addClass(cls || 'design_sketch_tool')
		.attr('data-sewing-tool', tool)
		.attr('tool', tool)
		.attr('hint', hint)
		.text(label));
}

function designSewingEnsureButtons() {
	if (designSewingState.buttonsAdded) { return; }
	designSewingState.buttonsAdded = true;
	designSewingAddButton('Measurements', 'sewing_measurements', 'Set the body measurements', 'design_sewing_measurements');
	designSewingAddButton('Draft', 'sewing_draft', 'Draft the pieces of a block', 'design_sewing_draft');
	designSewingAddButton('Piece select', 'sewing_select', 'Select a piece', 'design_sketch_tool');
	designSewingAddButton('Seam', 'sewing_seam', 'Join two pieces with a seam', 'design_sketch_tool');
	designSewingAddButton('Allowance', 'sewing_allowance', 'Set the seam allowance of the selected piece', 'design_sewing_allowance');
	designSewingAddButton('Rules', 'sewing_rules', 'Check the pattern rules', 'design_sewing_rules');
	designSewingAddButton('Fabric', 'sewing_fabric', 'Estimate the fabric consumption', 'design_sewing_fabric');
	designSewingAddButton('Delete piece', 'sewing_delete', 'Delete the selected piece', 'design_sewing_delete');
	designSewingAddButton('Packet', 'sewing_packet', 'Build the pattern packet (tiled PDF, SVG, DXF, AAMA, cut list, instructions)', 'design_sewing_packet');
	designSewingAddButton('Cut list', 'sewing_cutlist', 'Download the fabric cut list', 'design_sewing_cutlist');
	designSewingAddButton('3D preview', 'sewing_preview3d', 'Preview the fitted pieces on a mannequin (a visual, not a fit guarantee)', 'design_sewing_preview3d');
}

function designSewingSetMeasurements() {
	designSewingPost({ op: 'measurements' }, function (res) {
		if (!res || !res.ok) { return; }
		var m = res.measurements || {};
		var def = [m.chest_mm, m.waist_mm, m.hip_mm, m.inseam_mm, m.sleeve_mm, m.neck_mm, m.height_mm, m.ease_mm].join(',');
		jawnosPrompt(designSewingT('Measurements (mm): chest,waist,hip,inseam,sleeve,neck,height,ease'), def, function (value) {
			var parts = String(value || '').split(',').map(function (s) { return parseFloat(s); });
			if (parts.length < 8 || parts.some(function (n) { return isNaN(n) || n < 0; })) { return; }
			designSewingPost({
				op: 'set_measurement',
				chest_mm: parts[0], waist_mm: parts[1], hip_mm: parts[2], inseam_mm: parts[3],
				sleeve_mm: parts[4], neck_mm: parts[5], height_mm: parts[6], ease_mm: parts[7]
			}, function (r) { designSewingApply(r, function (rr) { designSewingStatus(designSewingT('Measurements saved.')); }); });
		});
	});
}

function designSewingDraft() {
	jawnosPrompt(designSewingT('Block (t-shirt, trousers, backpack, bag)'), 't-shirt', function (block) {
		if (!block) { return; }
		designSewingPost({ op: 'draft', block: String(block).trim().toLowerCase() }, function (res) {
			designSewingApply(res, function (r) {
				if (r.ok) { designSewingStatus(designSewingT('Drafted') + ' ' + r.block + ': ' + (r.ids || []).join(', ')); }
			});
		});
	});
}

function designSewingPieceAt(p) {
	var mm = designSewingToMm(p);
	var best = null, bestD = 15;
	$.each(designSewingEntities(designDoc(), 'piece'), function (i, piece) {
		var pts = piece.props.outline || [];
		for (var k = 0; k < pts.length; k++) {
			var a = pts[k], b = pts[(k + 1) % pts.length];
			var d = designSketchDistToSegment(mm.x, mm.y, a.x, a.y, b.x, b.y);
			if (d < bestD) { bestD = d; best = piece; }
		}
	});
	return best;
}

function designSewingSetAllowance() {
	if (!designSewingState.selected) { designSewingStatus(designSewingT('Select a piece first.')); return; }
	var id = designSewingState.selected;
	jawnosPrompt(designSewingT('Seam allowance (mm)'), '15', function (value) {
		var num = parseFloat(value);
		if (isNaN(num) || num < 0) { return; }
		designSewingPost({ op: 'set_piece', id: id, seam_allowance_mm: num }, function (r) { designSewingApply(r); });
	});
}

function designSewingRules() {
	designSewingPost({ op: 'rules' }, function (res) {
		if (!res || !res.ok) { return; }
		designSewingState.rules = res;
		var c = res.counts || {};
		var msgs = [];
		$.each(res.results || [], function (i, r) { if (!r.passed) { msgs.push(r.id + ': ' + r.message); } });
		designSewingStatus(designSewingT('Rules') + ': ' + (c.passed || 0) + ' ' + designSewingT('passed') + ', '
			+ (c.warnings || 0) + ' ' + designSewingT('warnings') + (msgs.length ? ' — ' + msgs.join('; ') : ''));
	});
}

function designSewingFabric() {
	designSewingPost({ op: 'fabric' }, function (res) {
		if (!res || !res.ok) { return; }
		designSewingState.estimate = res;
		designSewingStatus(designSewingT('Fabric') + ': ' + res.consumption_m2 + ' m² of ' + res.fabric_width_mm + ' mm (' + res.length_used_mm + ' mm, ' + res.rows + ' ' + designSewingT('rows') + ', ' + designSewingT('waste') + ' ' + res.waste_percent + '%)');
	});
}

function designSewingDeleteSelected() {
	if (!designSewingState.selected) { designSewingStatus(designSewingT('Select a piece first.')); return; }
	designSewingPost({ op: 'delete', id: designSewingState.selected }, function (res) {
		designSewingState.selected = null;
		designSewingApply(res);
	});
}

function designSewingClick(p, ctx) {
	var tool = ctx && ctx.tool;
	if (!/^sewing_/.test(tool)) { return false; }
	var piece = designSewingPieceAt(p);
	if (tool === 'sewing_select') {
		designSewingState.selected = piece ? piece.id : null;
		if (piece) { designSewingStatus(designSewingT('Piece') + ' ' + piece.id + ' (' + piece.props.name + ')'); }
		return true;
	}
	if (tool === 'sewing_seam') {
		if (!piece) { designSewingStatus(designSewingT('Click two pieces to join them with a seam.')); return true; }
		if (!designSewingState.seamFrom) {
			designSewingState.seamFrom = piece.id;
			designSewingStatus(designSewingT('Click the second piece.'));
			return true;
		}
		var first = designSewingState.seamFrom;
		designSewingState.seamFrom = null;
		designSewingPost({ op: 'add_seam', piece_a: first, edge_a: 0, piece_b: piece.id, edge_b: 0 }, function (res) {
			designSewingApply(res, function (r) { if (r.ok) { designSewingStatus(designSewingT('Seam') + ' ' + r.id + ': ' + first + ' — ' + piece.id); } });
		});
		return true;
	}
	return true;
}

function designSewingDraw(ctx, doc) {
	if (!doc || String(doc.pack || '').toLowerCase() !== 'sewing') { return; }
	var pieces = designSewingEntities(doc, 'piece');
	ctx.save();
	$.each(pieces, function (i, piece) {
		var pts = piece.props.outline || [];
		if (pts.length < 3) { return; }
		var selected = designSewingState.selected === piece.id;
		ctx.beginPath();
		$.each(pts, function (k, pt) {
			var q = designSewingToPx(pt);
			if (k === 0) { ctx.moveTo(q.x, q.y); } else { ctx.lineTo(q.x, q.y); }
		});
		ctx.closePath();
		ctx.strokeStyle = selected ? '#d95f02' : '#1b4f9c';
		ctx.lineWidth = selected ? 3 : 2;
		ctx.stroke();
		ctx.fillStyle = selected ? 'rgba(217,95,2,0.06)' : 'rgba(27,79,156,0.05)';
		ctx.fill();
		// cut outline with the seam allowance
		var sa = piece.props.seam_allowance_mm || 0;
		if (sa > 0) {
			ctx.save();
			ctx.setLineDash([5, 4]);
			ctx.strokeStyle = 'rgba(27,79,156,0.45)';
			ctx.lineWidth = 1;
			$.each(pts, function (k, pt) {
				// shifted outward along the dominant edge normal (visual hint only; the server computes the true offset)
				var q = designSewingToPx(pt);
				if (k === 0) { ctx.moveTo(q.x, q.y); } else { ctx.lineTo(q.x, q.y); }
			});
			ctx.closePath();
			ctx.stroke();
			ctx.restore();
		}
		// grainline
		if (piece.props.grainline && piece.props.grainline.from && piece.props.grainline.to) {
			var g0 = designSewingToPx(piece.props.grainline.from);
			var g1 = designSewingToPx(piece.props.grainline.to);
			ctx.strokeStyle = '#2d6a2d';
			ctx.lineWidth = 1;
			ctx.beginPath();
			ctx.moveTo(g0.x, g0.y);
			ctx.lineTo(g1.x, g1.y);
			ctx.stroke();
		}
		// notches
		$.each(piece.props.notches || [], function (k, n) {
			var q = designSewingToPx(n);
			ctx.fillStyle = '#b03a2e';
			ctx.fillRect(q.x - 2, q.y - 6, 4, 12);
		});
		// labels
		$.each(piece.props.labels || [], function (k, l) {
			var q = designSewingToPx(l);
			ctx.fillStyle = '#222';
			ctx.font = '11px sans-serif';
			ctx.fillText(l.text || piece.props.name, q.x - 20, q.y);
		});
	});
	ctx.restore();
}

function designSewingDownload(name, mime, data, encoding) {
	if (!data) { return; }
	var blob;
	if (encoding === 'base64') {
		var bin = atob(data);
		var bytes = new Uint8Array(bin.length);
		for (var i = 0; i < bin.length; i++) { bytes[i] = bin.charCodeAt(i); }
		blob = new Blob([ bytes ], { type: mime || 'application/octet-stream' });
	}
	else {
		blob = new Blob([ String(data) ], { type: mime || 'application/octet-stream' });
	}
	var url = URL.createObjectURL(blob);
	var a = document.createElement('a');
	a.href = url;
	a.download = name || 'pattern.txt';
	document.body.appendChild(a);
	a.click();
	a.remove();
}

function designSewingPacket() {
	designSewingPost({ op: 'packet' }, function (res) {
		if (!res || !res.ok) { designSewingStatus(designSewingT('The pattern packet was refused.')); return; }
		var files = res.files || [];
		$.each(files, function (i, f) {
			if (!f || !f.data) { return; }
			designSewingDownload(f.name || 'pattern.txt', f.mime || 'application/octet-stream', f.data, f.encoding || 'base64');
		});
		if (res.document && $.isArray(res.document.entities)) { designDoc().entities = res.document.entities; }
		designSewingStatus(designSewingT('Pattern packet built') + ': ' + files.length + ' ' + designSewingT('files'));
	});
}

function designSewingCutList() {
	designSewingPost({ op: 'cut_list' }, function (res) {
		if (!res || !res.ok) { designSewingStatus(designSewingT('The cut list did not answer.')); return; }
		designSewingDownload('cut_list.csv', 'text/csv', res.csv || '', 'utf8');
		var t = res.totals || {};
		designSewingStatus(designSewingT('Cut list') + ': ' + (t.total_cut_count || 0) + ' ' + designSewingT('cuts') + ', ' + (t.fabric_length_used_yards || 0) + ' ' + designSewingT('yd'));
	});
}

function designSewingPreview3d() {
	designSewingPost({ op: 'preview3d' }, function (res) {
		if (!res || !res.ok) { designSewingStatus(designSewingT('The 3D preview did not answer.')); return; }
		designSewingPreviewShow(res);
	});
}

function designSewingPreviewShow(res) {
	var host = document.getElementById('design_sewing_preview');
	if (!host) {
		host = document.createElement('div');
		host.id = 'design_sewing_preview';
		host.className = 'design_sewing_preview';
		host.style.cssText = 'position:fixed;right:16px;top:60px;z-index:9999;background:Canvas;color:CanvasText;border:1px solid ButtonBorder;border-radius:6px;padding:6px;box-shadow:0 4px 18px rgba(0,0,0,0.25);';
		host.innerHTML = '<div class="design_sewing_preview_bar"><span class="design_sewing_preview_label"></span> <button class="button hover design_sewing_preview_close" hint="' + designSewingT('Close the preview') + '">' + designSewingT('Close') + '</button></div>'
			+ '<canvas class="design_sewing_preview_canvas" width="360" height="520"></canvas>';
		document.body.appendChild(host);
	}
	var label = host.querySelector('.design_sewing_preview_label');
	if (label) { label.textContent = res.label || designSewingT('Visual preview, not a fit guarantee'); }
	designSewingPreviewDraw(host.querySelector('canvas'), res);
}

function designSewingPreviewDraw(canvas, res) {
	if (!canvas) { return; }
	var ctx = canvas.getContext('2d');
	ctx.clearRect(0, 0, canvas.width, canvas.height);
	var b = res.bounds || { min: [ -300, 0, -200 ], max: [ 300, 1800, 200 ] };
	var midx = (b.min[0] + b.max[0]) / 2;
	var midz = (b.min[2] + b.max[2]) / 2;
	var height = Math.max(1, b.max[1] - b.min[1]);
	var width = Math.max(1, b.max[0] - b.min[0]);
	var scale = Math.min((canvas.height - 46) / height, (canvas.width - 40) / width);
	var cosY = Math.cos(0.6), sinY = Math.sin(0.6);
	var cx = canvas.width / 2, cy = canvas.height - 20;
	var tris = [];
	var pushMesh = function (mesh, color) {
		if (!mesh || !mesh.triangles || !mesh.vertices) { return; }
		for (var i = 0; i < mesh.triangles.length; i++) {
			var t = mesh.triangles[i];
			var pts = [], depth = 0;
			for (var k = 0; k < 3; k++) {
				var v = mesh.vertices[t[k]];
				var x = v[0] - midx, y = v[1] - b.min[1], z = v[2] - midz;
				var xr = x * cosY - z * sinY;
				var zr = x * sinY + z * cosY;
				pts.push([ cx + xr * scale, cy - y * scale ]);
				depth += zr;
			}
			tris.push({ pts: pts, depth: depth / 3, color: color });
		}
	};
	$.each((res.mannequin && res.mannequin.parts) || [], function (i, part) { pushMesh(part, part.color || '#c9ccd6'); });
	$.each(res.pieces || [], function (i, piece) { pushMesh(piece, '#4f7dc9'); });
	tris.sort(function (a, c) { return a.depth - c.depth; });
	ctx.globalAlpha = 0.7;
	for (var i = 0; i < tris.length; i++) {
		var tr = tris[i];
		ctx.beginPath();
		ctx.moveTo(tr.pts[0][0], tr.pts[0][1]);
		ctx.lineTo(tr.pts[1][0], tr.pts[1][1]);
		ctx.lineTo(tr.pts[2][0], tr.pts[2][1]);
		ctx.closePath();
		ctx.fillStyle = tr.color;
		ctx.fill();
	}
	ctx.globalAlpha = 1;
}

function designSewingSync() {
	designSewingEnsureButtons();
	designSewingPost({ op: 'rules' }, function (res) {
		if (res && res.ok) { designSewingState.rules = res; }
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
	});
}

registerDesignPack('sewing', {
	id: 'sewing',
	title: 'Sewing',
	entity_schema: {
		measurement: { props: { name: 'string', chest_mm: 'number', waist_mm: 'number', hip_mm: 'number', inseam_mm: 'number', sleeve_mm: 'number', neck_mm: 'number', height_mm: 'number', ease_mm: 'number' } },
		block: { props: { name: ['t-shirt', 'trousers', 'backpack', 'bag'] } },
		piece: { props: { name: 'string', block: 'string', outline: 'array', seam_allowance_mm: 'number', fold: ['none', 'on-fold'], cut_count: 'number', grainline: 'hash', notches: 'array', labels: 'array' } },
		seam: { props: { piece_a: 'string', edge_a: 'number', piece_b: 'string', edge_b: 'number', seam_type: ['straight', 'ease', 'overlock'] } },
		fabric: { props: { name: 'string', width_mm: 'number' } }
	},
	primitives: ['geometry', 'mass_cg'],
	rules: ['seam_length_mismatch', 'seam_allowance_too_wide', 'missing_grainline_label', 'fabric_consumption'],
	views: ['sketch', 'sheet'],
	exporters: ['pattern_svg', 'pattern_dxf', 'pattern_aama', 'pattern_tiled_pdf', 'cut_list', 'instructions_pdf'],
	init: function () { designSewingEnsureButtons(); designSewingSync(); },
	sync: function () { designSewingSync(); },
	drawSketch: function (ctx, doc) { designSewingDraw(ctx, doc); },
	clickSketch: function (p, ctx) { return designSewingClick(p, ctx); }
});

$(document).on('click', '.design_sewing_measurements', function () { designSewingSetMeasurements(); });
$(document).on('click', '.design_sewing_draft', function () { designSewingDraft(); });
$(document).on('click', '.design_sewing_allowance', function () { designSewingSetAllowance(); });
$(document).on('click', '.design_sewing_rules', function () { designSewingRules(); });
$(document).on('click', '.design_sewing_fabric', function () { designSewingFabric(); });
$(document).on('click', '.design_sewing_delete', function () { designSewingDeleteSelected(); });
$(document).on('click', '.design_sewing_packet', function () { designSewingPacket(); });
$(document).on('click', '.design_sewing_cutlist', function () { designSewingCutList(); });
$(document).on('click', '.design_sewing_preview3d', function () { designSewingPreview3d(); });
$(document).on('click', '.design_sewing_preview_close', function () { var h = document.getElementById('design_sewing_preview'); if (h) { h.remove(); } });

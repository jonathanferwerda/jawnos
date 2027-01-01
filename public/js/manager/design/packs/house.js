// The House pack (slice 7): the floorplan layer over the 2D sketch view. The
// pack is data plus this one script: it registers in jawnosDesignPacks as
// 'house' (the kernel <-> pack contract), adds its plan tools to the Sketch
// fold, draws walls/openings/rooms on the sketch canvas and posts every change
// to POST /manager/design/house. The kernel-side model, room detection (closed
// wall faces), areas, snapping and the advisory rules live in
// lib/JawnOS/Domain/Design/Pack/House.pm, so this file holds no geometry math.
var designHouseState = {
	scale: 0.1,
	ox: 40,
	oy: 40,
	rooms: [],
	areas: null,
	rules: null,
	selected: null,
	pending: null,
	showDimensions: false,
	openKind: 'door',
	wallThickness: 100,
	buttonsAdded: false
};

function designHouseT(text) {
	return (typeof designT === 'function') ? designT(text) : text;
}

function designHouseUnit() {
	return (typeof designSketchUnit === 'function') ? designSketchUnit() : 'cm';
}

function designHouseMmPerUnit() {
	return (typeof designSketchMmPerUnit === 'function') ? designSketchMmPerUnit() : 10;
}

function designHouseToMm(p) {
	return { x: (p.x - designHouseState.ox) / designHouseState.scale, y: (p.y - designHouseState.oy) / designHouseState.scale };
}

function designHouseToPx(p) {
	return { x: p.x * designHouseState.scale + designHouseState.ox, y: p.y * designHouseState.scale + designHouseState.oy };
}

function designHouseStatus(text) {
	if (typeof designSketchStatus === 'function') { designSketchStatus(text); }
}

function designHousePost(req, done) {
	var payload = $.extend({
		op: req.op || 'areas',
		document: (typeof designDoc === 'function') ? designDoc() : { entities: [] },
		unit: designHouseUnit()
	}, req);
	$.ajax({
		url: '/manager/design/house',
		type: 'POST',
		dataType: 'json',
		data: { request: JSON.stringify(payload) },
		success: function (res) {
			if (typeof done === 'function') { done(res || {}); }
		},
		error: function () {
			designHouseStatus(designHouseT('The house pack did not answer.'));
			if (typeof done === 'function') { done({ ok: false }); }
		}
	});
}

function designHouseEntities(doc) {
	return (doc && $.isArray(doc.entities)) ? doc.entities : [];
}

function designHouseWalls(doc) {
	return $.grep(designHouseEntities(doc), function (e) { return e && e.type === 'wall'; });
}

function designHouseOpenings(doc) {
	return $.grep(designHouseEntities(doc), function (e) { return e && e.type === 'opening'; });
}

function designHouseApply(res, extra) {
	if (!res || !res.ok) {
		designHouseStatus((res && res.reason) || designHouseT('The house change was refused.'));
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
		return;
	}
	if ($.isArray(res.entities)) { designDoc().entities = res.entities; }
	if (typeof designSketchMarkStale === 'function') { designSketchMarkStale(); }
	if (extra && typeof extra === 'function') { extra(res); }
	designHouseRefresh(res && res.reason ? res.reason : '');
}

function designHouseRefresh(message) {
	designHousePost({ op: 'areas' }, function (res) {
		if (res && res.ok) {
			designHouseState.rooms = res.rooms || [];
			designHouseState.areas = res;
			if (message) { designHouseStatus(message); }
		}
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
		if (typeof designRenderSheet === 'function' && designState && designState.view === 'sheet') { designRenderSheet(); }
	});
}

function designHouseNearestWall(p) {
	var mm = designHouseToMm(p);
	var walls = designHouseWalls(designDoc());
	var best = null;
	var bestD = 200;
	$.each(walls, function (i, w) {
		var a = w.props.from, b = w.props.to;
		var d = designSketchDistToSegment(mm.x, mm.y, a.x, a.y, b.x, b.y);
		if (d < bestD) { bestD = d; best = w; }
	});
	return best ? { wall: best, mm: mm } : null;
}

function designHouseAddButton(group, label, tool, hint, cls) {
	var body = $('.design_group_head[group="' + group + '"]').next('.design_group_body');
	if (!body.length) { return; }
	if (body.find('[data-house-tool="' + tool + '"]').length) { return; }
	var btn = $('<button class="button hover"></button>')
		.addClass(cls || 'design_sketch_tool')
		.attr('data-house-tool', tool)
		.attr('tool', tool)
		.attr('hint', hint)
		.text(label);
	body.append(btn);
}

function designHouseEnsureButtons() {
	if (designHouseState.buttonsAdded) { return; }
	designHouseState.buttonsAdded = true;
	designHouseAddButton('sketch', 'Wall', 'house_wall', 'Draw a wall (Shift locks horizontal or vertical)', 'design_sketch_tool');
	designHouseAddButton('sketch', 'Door', 'house_door', 'Add a door on a wall', 'design_sketch_tool');
	designHouseAddButton('sketch', 'Window', 'house_window', 'Add a window on a wall', 'design_sketch_tool');
	designHouseAddButton('sketch', 'Wall select', 'house_select', 'Select a wall', 'design_sketch_tool');
	designHouseAddButton('sketch', 'Dimensions', 'house_dimension', 'Show the wall lengths and room areas', 'design_house_toggle');
	designHouseAddButton('sketch', 'Rules', 'house_rules', 'Check the plan rules', 'design_house_rules');
	designHouseAddButton('sketch', 'Thickness', 'house_thickness', "Set the selected wall's thickness", 'design_house_thickness');
	designHouseAddButton('sketch', 'Equal spacing', 'house_equal', 'Space the openings on a wall evenly', 'design_house_equal');
	designHouseAddButton('sketch', 'Delete wall', 'house_delete', 'Delete the selected wall or opening', 'design_house_delete');
}

function designHouseAddWall(mm, ev) {
	if (!designHouseState.pending) {
		designHouseState.pending = mm;
		designHouseStatus(designHouseT('Click the wall end.'));
		return;
	}
	var from = designHouseState.pending;
	var to = { x: mm.x, y: mm.y };
	if (ev && ev.shiftKey) {
		if (Math.abs(to.x - from.x) >= Math.abs(to.y - from.y)) { to.y = from.y; }
		else { to.x = from.x; }
	}
	designHouseState.pending = null;
	designHousePost({
		op: 'add_wall',
		from: from, to: to,
		thickness_mm: designHouseState.wallThickness,
		kind: 'interior'
	}, function (res) {
		designHouseApply(res, function (r) {
			if (!r.ids || !r.ids.length) { designHouseState.selected = r.id || null; }
		});
	});
}

function designHouseAddOpening(mm, kind) {
	var hit = designHouseNearestWall({ x: mm.x * designHouseState.scale + designHouseState.ox, y: mm.y * designHouseState.scale + designHouseState.oy });
	if (!hit) { designHouseStatus(designHouseT('Click a wall first.')); return; }
	var w = hit.wall;
	var a = w.props.from, b = w.props.to;
	var dx = b.x - a.x, dy = b.y - a.y;
	var len2 = dx * dx + dy * dy;
	var t = len2 > 0 ? ((mm.x - a.x) * dx + (mm.y - a.y) * dy) / len2 : 0;
	var offset = Math.round(t * Math.sqrt(len2));
	var unit = designHouseUnit();
	var per = designHouseMmPerUnit();
	var defWidth = Math.round((kind === 'window' ? 1200 : 900) / per);
	jawnosPrompt(designHouseT('Opening width') + ' (' + unit + ')', String(defWidth), function (value) {
		var num = parseFloat(value);
		if (isNaN(num) || num <= 0) { return; }
		designHousePost({
			op: 'add_opening',
			wall: w.id, kind: kind,
			width_mm: num * per,
			offset_mm: Math.max(0, offset - (num * per) / 2)
		}, function (res) { designHouseApply(res, function (r) { designHouseState.selected = r.id || w.id; }); });
	});
}

function designHouseClick(p, ctx) {
	var tool = ctx && ctx.tool;
	if (!/^house_/.test(tool)) { return false; }
	var mm = designHouseToMm(p);
	var ev = ctx.ev;
	var doc = ctx.doc;
	if (tool === 'house_wall') {
		designHouseAddWall(mm, ev);
		return true;
	}
	if (tool === 'house_door' || tool === 'house_window') {
		designHouseAddOpening(mm, tool === 'house_window' ? 'window' : 'door');
		return true;
	}
	if (tool === 'house_select') {
		var hit = designHouseNearestWall(p);
		designHouseState.selected = hit ? hit.wall.id : null;
		if (hit) {
			var pr = hit.wall.props;
			designHouseStatus(designHouseT('Wall') + ' ' + hit.wall.id + ': ' + pr.thickness_mm + ' mm ' + designHouseT('thick') + ', ' + pr.height_mm + ' mm ' + designHouseT('high'));
		}
		return true;
	}
	if (tool === 'house_dimension') {
		designHouseState.showDimensions = !designHouseState.showDimensions;
		designHouseStatus(designHouseState.showDimensions ? designHouseT('Showing wall lengths and room areas.') : '');
		return true;
	}
	return true;
}

function designHouseDraw(ctx, doc) {
	if (!doc || String(doc.pack || '').toLowerCase() !== 'house') { return; }
	var walls = designHouseWalls(doc);
	var openings = designHouseOpenings(doc);
	ctx.save();
	ctx.lineCap = 'butt';

	// rooms: polygon outline and the area label at the centroid
	$.each(designHouseState.rooms || [], function (i, room) {
		if (!room.polygon || room.polygon.length < 3) { return; }
		ctx.beginPath();
		$.each(room.polygon, function (j, v) {
			var px = designHouseToPx(v);
			if (j === 0) { ctx.moveTo(px.x, px.y); } else { ctx.lineTo(px.x, px.y); }
		});
		ctx.closePath();
		ctx.strokeStyle = 'rgba(60,120,60,0.35)';
		ctx.lineWidth = 1;
		ctx.stroke();
		if (room.centroid) {
			var c = designHouseToPx(room.centroid);
			ctx.fillStyle = '#2d6a2d';
			ctx.font = '13px sans-serif';
			ctx.fillText(room.name + ' — ' + room.text, c.x - 40, c.y);
		}
	});

	// walls, drawn as thick strokes (thickness_mm at the plan scale)
	$.each(walls, function (i, w) {
		var a = designHouseToPx(w.props.from);
		var b = designHouseToPx(w.props.to);
		var selected = designHouseState.selected === w.id;
		ctx.strokeStyle = selected ? '#d95f02' : (w.props.kind === 'exterior' ? '#333' : '#1b4f9c');
		ctx.lineWidth = Math.max(2, (w.props.thickness_mm || 100) * designHouseState.scale);
		ctx.beginPath();
		ctx.moveTo(a.x, a.y);
		ctx.lineTo(b.x, b.y);
		ctx.stroke();
		ctx.fillStyle = ctx.strokeStyle;
		ctx.fillRect(a.x - 3, a.y - 3, 6, 6);
		ctx.fillRect(b.x - 3, b.y - 3, 6, 6);
		if (designHouseState.showDimensions) {
			var dx = b.x - a.x, dy = b.y - a.y;
			var len = Math.sqrt(dx * dx + dy * dy);
			if (len > 0) {
				ctx.fillStyle = '#333';
				ctx.font = '11px sans-serif';
				// the length text is the server's formatted dimension when known
				var dim = null;
				$.each(designHouseState.dimensions || [], function (k, d) {
					if (d.kind === 'wall' && d.id === w.id) { dim = d; }
				});
				ctx.fillText(dim ? dim.text : designHouseT(String(Math.round(len))) + ' mm', (a.x + b.x) / 2 + 4, (a.y + b.y) / 2 - 6);
			}
		}
	});

	// openings: a small marker across the wall at the offset
	$.each(openings, function (i, o) {
		var w = null;
		$.each(walls, function (k, ww) { if (ww.id === o.props.wall) { w = ww; } });
		if (!w) { return; }
		var ax = w.props.from.x, ay = w.props.from.y, bx = w.props.to.x, by = w.props.to.y;
		var dx = bx - ax, dy = by - ay;
		var len = Math.sqrt(dx * dx + dy * dy) || 1;
		var ux = dx / len, uy = dy / len;
		var nx = -uy, ny = ux;
		var off = o.props.offset_mm || 0;
		var wd = o.props.width_mm || 0;
		var p1 = designHouseToPx({ x: ax + ux * off, y: ay + uy * off });
		var p2 = designHouseToPx({ x: ax + ux * (off + wd), y: ay + uy * (off + wd) });
		var half = Math.max(4, ((w.props.thickness_mm || 100) * designHouseState.scale) / 2 + 3);
		ctx.strokeStyle = o.props.kind === 'window' ? '#0a7' : '#b03a2e';
		ctx.lineWidth = 3;
		ctx.beginPath();
		ctx.moveTo(p1.x - nx * half, p1.y - ny * half);
		ctx.lineTo(p1.x + nx * half, p1.y + ny * half);
		ctx.moveTo(p2.x - nx * half, p2.y - ny * half);
		ctx.lineTo(p2.x + nx * half, p2.y + ny * half);
		ctx.moveTo(p1.x, p1.y);
		ctx.lineTo(p2.x, p2.y);
		ctx.stroke();
	});

	// pending wall preview from its first click to the pointer
	if (designHouseState.pending && designSketchState && designSketchState.hover) {
		var from = designHouseToPx(designHouseState.pending);
		var to = designSketchState.hover;
		ctx.strokeStyle = 'rgba(27,79,156,0.6)';
		ctx.lineWidth = 2;
		ctx.setLineDash([5, 4]);
		ctx.beginPath();
		ctx.moveTo(from.x, from.y);
		ctx.lineTo(to.x, to.y);
		ctx.stroke();
		ctx.setLineDash([]);
	}
	ctx.restore();
}

function designHouseSetThickness() {
	if (!designHouseState.selected) { designHouseStatus(designHouseT('Select a wall first.')); return; }
	var unit = designHouseUnit();
	var per = designHouseMmPerUnit();
	var wall = null;
	$.each(designHouseWalls(designDoc()), function (i, w) { if (w.id === designHouseState.selected) { wall = w; } });
	if (!wall || wall.type !== 'wall') { designHouseStatus(designHouseT('Select a wall first.')); return; }
	jawnosPrompt(designHouseT('Wall thickness') + ' (' + unit + ')', String(wall.props.thickness_mm / per), function (value) {
		var num = parseFloat(value);
		if (isNaN(num) || num < 0) { return; }
		designHousePost({ op: 'set_wall', id: wall.id, thickness_mm: num * per }, function (res) {
			designHouseApply(res, function () { designHouseState.wallThickness = num * per; });
		});
	});
}

function designHouseDeleteSelected() {
	if (!designHouseState.selected) { designHouseStatus(designHouseT('Select a wall or opening first.')); return; }
	designHousePost({ op: 'delete', id: designHouseState.selected }, function (res) {
		designHouseState.selected = null;
		designHouseApply(res);
	});
}

function designHouseEqualSpacing() {
	if (!designHouseState.selected) { designHouseStatus(designHouseT('Select a wall first.')); return; }
	designHousePost({ op: 'equal_spacing', wall: designHouseState.selected }, function (res) {
		designHouseApply(res, function (r) {
			if (r.gap_mm !== undefined) { designHouseState.lastEqualGap = r.gap_mm; }
		});
	});
}

function designHouseRules() {
	designHousePost({ op: 'rules' }, function (res) {
		if (!res || !res.ok) { return; }
		designHouseState.rules = res;
		var c = res.counts || {};
		var msgs = [];
		$.each(res.results || [], function (i, r) {
			if (!r.passed) { msgs.push(r.id + ': ' + r.message); }
		});
		designHouseStatus(designHouseT('Rules') + ': ' + (c.passed || 0) + ' ' + designHouseT('passed') + ', '
			+ (c.errors || 0) + ' ' + designHouseT('errors') + ', ' + (c.warnings || 0) + ' ' + designHouseT('warnings')
			+ (msgs.length ? ' — ' + msgs.join('; ') : ''));
	});
}

function designHouseDimensionsToggle() {
	designHouseState.showDimensions = !designHouseState.showDimensions;
	designHousePost({ op: 'dimensions' }, function (res) {
		if (res && res.dimensions) { designHouseState.dimensions = res.dimensions; }
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
	});
}

function designHouseSync() {
	designHouseEnsureButtons();
	designHousePost({ op: 'dimensions' }, function (res) {
		if (res && res.dimensions) { designHouseState.dimensions = res.dimensions; }
	});
	designHouseRefresh();
}

function designHouseDownloadBase64(name, mime, b64) {
	if (!b64) { return; }
	var bin = atob(b64);
	var bytes = new Uint8Array(bin.length);
	for (var i = 0; i < bin.length; i++) { bytes[i] = bin.charCodeAt(i); }
	var blob = new Blob([ bytes ], { type: mime || 'application/octet-stream' });
	var url = URL.createObjectURL(blob);
	var a = document.createElement('a');
	a.href = url;
	a.download = name || 'house.pdf';
	document.body.appendChild(a);
	a.click();
	a.remove();
	setTimeout(function () { URL.revokeObjectURL(url); }, 4000);
}

function designHouseEnsurePacketButtons() {
	var sheet = document.getElementById('design_sheet');
	if (!sheet || document.getElementById('design_house_packet_btns')) { return; }
	var html = '<div id="design_house_packet_btns" class="design_house_packet_btns">'
		+ '<button class="button design_house_solids hover" hint="' + designHouseT('Build the house walls as 3D solids') + '">' + designHouseT('House 3D') + '</button>'
		+ '<button class="button design_house_analyses hover" hint="' + designHouseT('Read the house analyses') + '">' + designHouseT('House analyses') + '</button>'
		+ '<button class="button design_house_packet hover" hint="' + designHouseT('Build the contractor packet') + '">' + designHouseT('Contractor packet') + '</button>'
		+ '<button class="button design_house_glb hover" hint="' + designHouseT('Download the house as GLB') + '">' + designHouseT('House GLB') + '</button>'
		+ '</div>';
	sheet.insertAdjacentHTML('beforeend', html);
}

function designHouseSolids() {
	designHousePost({ op: 'solids' }, function (res) {
		if (res && res.mesh) {
			designHouseState.solids = res;
			designHouseStatus(designHouseT('House 3D') + ': ' + (res.triangle_count || 0) + ' ' + designHouseT('triangles')
				+ ', ' + designHouseT('openings cut') + ' ' + (res.mesh.openings_cut || 0));
			if (typeof designSetView === 'function') { designSetView('view3d'); }
		}
	});
}

function designHouseAnalyses() {
	designHousePost({ op: 'analyses' }, function (res) {
		if (res && res.analyses) {
			designHouseState.analyses = res.analyses;
			var v = res.analyses.values || {};
			var parts = [];
			Object.keys(v).forEach(function (k) { parts.push(k + ': ' + v[k]); });
			designHouseStatus(parts.join(' \u00b7 '));
		}
	});
}

function designHousePacket() {
	designHousePost({ op: 'packet' }, function (res) {
		if (res && res.files) {
			designHouseState.packet = res.packet;
			(res.files || []).forEach(function (f) {
				designHouseDownloadBase64(f.name || 'house.pdf', 'application/pdf', f.data || '');
			});
			designHouseStatus(designHouseT('Packet built') + ': ' + ((res.packet && res.packet.title) || ''));
		}
	});
}

function designHouseGlb() {
	designHousePost({ op: 'export_solids' }, function (res) {
		if (res && res.data) {
			designHouseDownloadBase64(res.filename || 'house.glb', 'model/gltf-binary', res.data);
			designHouseStatus(designHouseT('Exported') + ' ' + (res.filename || 'house.glb'));
		}
	});
}

registerDesignPack('house', {
	id: 'house',
	title: 'House',
	entity_schema: {
		storey: { props: { name: 'string', elevation_mm: 'number', height_mm: 'number' } },
		wall: { props: { from: 'point', to: 'point', thickness_mm: 'number', height_mm: 'number', kind: ['interior', 'exterior'], storey: 'string' } },
		opening: { props: { kind: ['door', 'window'], width_mm: 'number', height_mm: 'number', sill_mm: 'number', offset_mm: 'number', wall: 'string' } },
		room: { derived: 1 }
	},
	primitives: ['geometry', 'mass_cg', 'beam_deflection', 'lumped_thermal'],
	rules: ['wall_no_thickness', 'opening_wider_than_wall', 'open_room', 'storey_height_range'],
	views: ['sketch', 'view3d', 'sheet'],
	exporters: ['plan_svg', 'plan_pdf'],
	init: function () { designHouseEnsureButtons(); designHouseEnsurePacketButtons(); designHouseRefresh(); },
	sync: function () { designHouseSync(); },
	drawSketch: function (ctx, doc) { designHouseDraw(ctx, doc); },
	clickSketch: function (p, ctx) { return designHouseClick(p, ctx); }
});

$(document).on('click', '.design_house_rules', function () { designHouseRules(); });
$(document).on('click', '.design_house_thickness', function () { designHouseSetThickness(); });
$(document).on('click', '.design_house_equal', function () { designHouseEqualSpacing(); });
$(document).on('click', '.design_house_delete', function () { designHouseDeleteSelected(); });
$(document).on('click', '.design_house_solids', function () { designHouseSolids(); });
$(document).on('click', '.design_house_analyses', function () { designHouseAnalyses(); });
$(document).on('click', '.design_house_packet', function () { designHousePacket(); });
$(document).on('click', '.design_house_glb', function () { designHouseGlb(); });
$(document).on('click', '.design_house_toggle', function () { designHouseDimensionsToggle(); });

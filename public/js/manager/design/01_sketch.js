// The 2D sketch editor (slice 2): tools (line, rectangle, circle, arc,
// polyline, point) with grid/endpoint/mid/intersection snap, constraints
// (horizontal, vertical, coincident, parallel, perpendicular, equal, distance,
// radius, angle), a deterministic solver (the server's Sketch.pm is the one
// source of truth), selection/move/trim/delete, undo/redo history and
// dimensions shown in the design's display unit.
// The sketch is the sketch layer of the Design document: geometry (mm) and
// constraints; every change is posted to POST /manager/design/sketch and the
// solved sketch is written back into the document, marking analyses stale.

var designSketchState = {
	tool: 'select',
	pending: [],
	selected: [],
	snap: null,
	hover: null,
	dimensions: [],
	history: [],
	redo: [],
	historyLimit: 40,
	busy: false,
	drag: null,
	lastClick: null,
	lastSolver: null,
	bound: false
};

function designSketchT(text) {
	return (typeof designT === 'function') ? designT(text) : text;
}

function designSketchStatus(text) {
	var $s = $('#design_sketch_status');
	if ($s.length) { $s.text(text || ''); }
	if (typeof designStatus === 'function') { designStatus(text || ''); }
}

function designSketchUnit() {
	return (typeof designUnit === 'function') ? designUnit() : 'cm';
}

function designSketchMmPerUnit() {
	var u = designSketchUnit();
	if (u === 'mm') { return 1; }
	if (u === 'in') { return 25.4; }
	return 10;
}

function designSketchLayerRef() {
	if (typeof designSketchLayer === 'function') { return designSketchLayer(); }
	var doc = (typeof designDoc === 'function') ? designDoc() : {};
	var layers = doc.layers || [];
	for (var i = 0; i < layers.length; i++) {
		if (layers[i] && layers[i].kind === 'sketch') { return layers[i]; }
	}
	return { kind: 'sketch', geometry: [], constraints: [] };
}

function designSketchReplace(resSketch) {
	if (!resSketch || typeof resSketch !== 'object') { return; }
	var layer = designSketchLayerRef();
	layer.kind = 'sketch';
	layer.geometry = resSketch.geometry || [];
	layer.constraints = resSketch.constraints || [];
	if (resSketch.next_id !== undefined) { layer.next_id = resSketch.next_id; }
}

function designSketchSnapshot() {
	var layer = designSketchLayerRef();
	return JSON.stringify({
		geometry: layer.geometry || [],
		constraints: layer.constraints || [],
		next_id: layer.next_id
	});
}

function designSketchRestore(text) {
	var data = null;
	try { data = JSON.parse(text); } catch (e) { data = null; }
	if (!data) { return; }
	var layer = designSketchLayerRef();
	layer.geometry = data.geometry || [];
	layer.constraints = data.constraints || [];
	if (data.next_id !== undefined) { layer.next_id = data.next_id; }
}

function designSketchPush() {
	designSketchState.history.push(designSketchSnapshot());
	if (designSketchState.history.length > designSketchState.historyLimit) {
		designSketchState.history.shift();
	}
	designSketchState.redo = [];
}

// An edit of the sketch marks every derived analysis stale (slice 5 reads it).
function designSketchMarkStale() {
	var doc = (typeof designDoc === 'function') ? designDoc() : {};
	doc.stale = 1;
	if ($.isArray(doc.analyses)) {
		$.each(doc.analyses, function (i, a) {
			if (a && typeof a === 'object') { a.stale = 1; }
		});
	}
	if ($.isArray(doc.derived)) {
		$.each(doc.derived, function (i, d) {
			if (d && typeof d === 'object') { d.stale = 1; }
		});
	}
}

function designSketchSolverLine(res) {
	var s = (res && res.solver) || {};
	if (res && res.ok) {
		var parts = [];
		parts.push(designSketchT('Solved'));
		if (s.dof !== undefined) { parts.push('dof ' + s.dof); }
		if (s.max_residual !== undefined) { parts.push('residual ' + s.max_residual); }
		return parts.join(', ');
	}
	return (res && res.reason) ? res.reason : designSketchT('The sketch change was refused.');
}

function designSketchRequest(req, done) {
	var payload = $.extend({
		op: req.op || 'solve',
		sketch: designSketchLayerRef(),
		unit: designSketchUnit()
	}, req);
	if (payload.constraint && typeof payload.constraint === 'object') {
		payload.constraint = $.extend({}, payload.constraint);
	}
	designSketchState.busy = true;
	$.ajax({
		url: '/manager/design/sketch',
		type: 'POST',
		dataType: 'json',
		data: { request: JSON.stringify(payload) },
		success: function (res) {
			designSketchState.busy = false;
			if (typeof done === 'function') { done(res || {}); }
		},
		error: function () {
			designSketchState.busy = false;
			designSketchStatus(designSketchT('The sketch solver did not answer.'));
			if (typeof done === 'function') { done({ ok: false, reason: designSketchT('The sketch solver did not answer.') }); }
		}
	});
}

function designSketchTake(res) {
	if (!res) { return; }
	if (res.ok && res.sketch) {
		designSketchReplace(res.sketch);
		designSketchState.dimensions = res.dimensions || [];
		designSketchState.lastSolver = res.solver || {};
		designSketchStatus(designSketchSolverLine(res));
		designSketchMarkStale();
	}
	else {
		designSketchState.dimensions = res.dimensions || designSketchState.dimensions;
		designSketchStatus(designSketchSolverLine(res));
	}
	if (typeof designDrawSketch === 'function') { designDrawSketch(); }
	if (typeof designRenderLayers === 'function') { designRenderLayers(); }
	if (typeof designRenderSheet === 'function' && designState && designState.view === 'sheet') { designRenderSheet(); }
}

function designSketchSolveQuiet() {
	designSketchRequest({ op: 'solve' }, function (res) {
		if (res && res.sketch) {
			designSketchReplace(res.sketch);
			designSketchState.dimensions = res.dimensions || [];
			designSketchState.lastSolver = res.solver || {};
			if (!res.ok) { designSketchStatus(designSketchSolverLine(res)); }
		}
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
	});
}

function designSketchSync() {
	designSketchState.pending = [];
	designSketchState.selected = [];
	designSketchState.drag = null;
	designSketchState.history = [];
	designSketchState.redo = [];
	designSketchSolveQuiet();
	designPackSync();
}

// The active pack (design.pack) may draw and edit its own layer over the 2D
// sketch view; the house pack draws walls, openings and room area labels.
function designActivePack() {
	if (typeof designDoc !== 'function' || typeof designState === 'undefined' || !designState.packs) { return null; }
	var name = String(designDoc().pack || '').toLowerCase();
	if (!name) { return null; }
	return designState.packs[name] || null;
}

function designPackSync() {
	var pk = designActivePack();
	if (pk && typeof pk.sync === 'function') {
		try { pk.sync(designDoc()); } catch (e) {}
	}
}

function designSketchDimensionsRefresh() {
	designSketchRequest({ op: 'dimensions' }, function (res) {
		if (res && res.dimensions) {
			designSketchState.dimensions = res.dimensions;
			if (typeof designDrawSketch === 'function') { designDrawSketch(); }
		}
	});
}

// ---- geometry helpers ------------------------------------------------------
function designSketchFind(id) {
	var layer = designSketchLayerRef();
	var geometry = layer.geometry || [];
	for (var i = 0; i < geometry.length; i++) {
		if (geometry[i] && geometry[i].id === id) { return geometry[i]; }
	}
	return null;
}

function designSketchDistToSegment(px, py, ax, ay, bx, by) {
	var dx = bx - ax, dy = by - ay;
	var len2 = dx * dx + dy * dy;
	var t = len2 > 0 ? ((px - ax) * dx + (py - ay) * dy) / len2 : 0;
	if (t < 0) { t = 0; }
	if (t > 1) { t = 1; }
	var cx = ax + t * dx, cy = ay + t * dy;
	return Math.sqrt((px - cx) * (px - cx) + (py - cy) * (py - cy));
}

function designSketchEntityDistance(e, x, y) {
	if (!e) { return 1e9; }
	if (e.type === 'point') { return Math.sqrt((x - e.x) * (x - e.x) + (y - e.y) * (y - e.y)); }
	if (e.type === 'line') { return designSketchDistToSegment(x, y, e.from.x, e.from.y, e.to.x, e.to.y); }
	if (e.type === 'circle' || e.type === 'arc') {
		var d = Math.sqrt((x - e.centre.x) * (x - e.centre.x) + (y - e.centre.y) * (y - e.centre.y));
		return Math.abs(d - e.radius);
	}
	if (e.type === 'polyline') {
		var best = 1e9;
		for (var i = 0; i + 1 < e.points.length; i++) {
			var da = designSketchDistToSegment(x, y, e.points[i].x, e.points[i].y, e.points[i + 1].x, e.points[i + 1].y);
			if (da < best) { best = da; }
		}
		return best;
	}
	return 1e9;
}

function designSketchNearest(x, y, tolerance) {
	var layer = designSketchLayerRef();
	var geometry = layer.geometry || [];
	var best = null;
	var bestD = tolerance || 8;
	for (var i = 0; i < geometry.length; i++) {
		var e = geometry[i];
		if (!e) { continue; }
		var d = designSketchEntityDistance(e, x, y);
		if (d < bestD) { bestD = d; best = e; }
	}
	return best;
}

function designSketchSelectedEntities() {
	var out = [];
	$.each(designSketchState.selected, function (i, id) {
		var e = designSketchFind(id);
		if (e) { out.push(e); }
	});
	return out;
}

function designSketchIsSelected(id) {
	return designSketchState.selected.indexOf(id) >= 0;
}

// ---- canvas input ----------------------------------------------------------
function designSketchCanvasXY(ev) {
	var canvas = document.getElementById('design_sketch_canvas');
	if (!canvas) { return { x: 0, y: 0 }; }
	var rect = canvas.getBoundingClientRect();
	var sx = rect.width ? canvas.width / rect.width : 1;
	var sy = rect.height ? canvas.height / rect.height : 1;
	return { x: (ev.clientX - rect.left) * sx, y: (ev.clientY - rect.top) * sy };
}

function designSketchSelectAt(p, additive) {
	var hit = designSketchNearest(p.x, p.y, 8);
	if (!hit) {
		if (!additive) { designSketchState.selected = []; }
		return;
	}
	if (additive) {
		var idx = designSketchState.selected.indexOf(hit.id);
		if (idx >= 0) { designSketchState.selected.splice(idx, 1); }
		else { designSketchState.selected.push(hit.id); }
	}
	else if (designSketchState.selected.indexOf(hit.id) < 0) {
		designSketchState.selected = [hit.id];
	}
}

function designSketchAdd(tool, fields) {
	designSketchPush();
	var req = $.extend({ op: 'add', tool: tool }, fields || {});
	designSketchRequest(req, function (res) {
		designSketchTake(res);
		if (res && res.ok && res.ids && res.ids.length) {
			designSketchState.selected = res.ids.slice();
		}
	});
}

function designSketchClickAt(p, ev) {
	var tool = designSketchState.tool;
	var pending = designSketchState.pending;
	var pk = designActivePack();
	if (pk && typeof pk.clickSketch === 'function') {
		var handled = false;
		try { handled = pk.clickSketch(p, { tool: tool, ev: ev, doc: designDoc(), state: designSketchState }); } catch (e) { handled = false; }
		if (handled) {
			if (typeof designDrawSketch === 'function') { designDrawSketch(); }
			return;
		}
	}
	if (tool === 'select') {
		if (ev && ev.shiftKey) { designSketchSelectAt(p, true); }
		else { designSketchSelectAt(p, false); }
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
		return;
	}
	if (tool === 'point') {
		designSketchAdd('point', { x: p.x, y: p.y });
		designSketchState.pending = [];
		return;
	}
	if (tool === 'line') {
		if (!pending.length) { pending.push(p); }
		else {
			var from = pending[0];
			designSketchState.pending = [];
			designSketchAdd('line', { from: from, to: p });
		}
		return;
	}
	if (tool === 'rectangle') {
		if (!pending.length) { pending.push(p); }
		else {
			var rf = pending[0];
			designSketchState.pending = [];
			designSketchAdd('rectangle', { from: rf, to: p });
		}
		return;
	}
	if (tool === 'circle') {
		if (!pending.length) { pending.push(p); }
		else {
			var centre = pending[0];
			designSketchState.pending = [];
			designSketchAdd('circle', { centre: centre, edge: p });
		}
		return;
	}
	if (tool === 'arc') {
		if (pending.length < 3) { pending.push(p); }
		if (pending.length === 3) {
			var c = pending[0], s = pending[1], e = pending[2];
			designSketchState.pending = [];
			var radius = Math.sqrt((s.x - c.x) * (s.x - c.x) + (s.y - c.y) * (s.y - c.y));
			var a0 = Math.atan2(s.y - c.y, s.x - c.x);
			var a1 = Math.atan2(e.y - c.y, e.x - c.x);
			designSketchAdd('arc', { centre: c, radius: radius, start: a0, end: a1 });
		}
		return;
	}
	if (tool === 'polyline') {
		pending.push(p);
		return;
	}
}

function designSketchFinishPolyline() {
	var pending = designSketchState.pending;
	if (pending.length < 2) { designSketchState.pending = []; return; }
	designSketchState.pending = [];
	designSketchAdd('polyline', { points: pending });
}

function designSketchTrimOrExtend() {
	var ents = designSketchSelectedEntities();
	var lines = $.grep(ents, function (e) { return e.type === 'line'; });
	if (lines.length < 2) {
		designSketchStatus(designSketchT('Select two lines to trim or extend.'));
		return;
	}
	var click = designSketchState.lastClick || { x: lines[0].to.x, y: lines[0].to.y };
	designSketchPush();
	designSketchRequest({ op: 'trim', id: lines[0].id, other: lines[1].id, x: click.x, y: click.y }, function (res) {
		designSketchTake(res);
	});
}

function designSketchDeleteSelected() {
	var ids = designSketchState.selected.slice();
	if (!ids.length) { designSketchStatus(designSketchT('Select an item to delete.')); return; }
	designSketchPush();
	var drop = function (id) {
		designSketchRequest({ op: 'delete', id: id }, function (res) {
			designSketchState.selected = [];
			designSketchTake(res);
		});
	};
	drop(ids[0]);
	designSketchState.selected = [];
}

function designSketchUndo() {
	if (!designSketchState.history.length) { return; }
	designSketchState.redo.push(designSketchSnapshot());
	designSketchRestore(designSketchState.history.pop());
	designSketchRequest({ op: 'solve' }, function (res) {
		if (res && res.sketch) { designSketchTake(res); }
	});
}

function designSketchRedo() {
	if (!designSketchState.redo.length) { return; }
	designSketchState.history.push(designSketchSnapshot());
	designSketchRestore(designSketchState.redo.pop());
	designSketchRequest({ op: 'solve' }, function (res) {
		if (res && res.sketch) { designSketchTake(res); }
	});
}

function designSketchSetTool(tool) {
	designSketchState.tool = tool;
	designSketchState.pending = [];
	$('.design_sketch_tool').removeClass('selected');
	$('.design_sketch_tool[tool="' + tool + '"]').addClass('selected');
	designSketchStatus('');
	if (typeof designDrawSketch === 'function') { designDrawSketch(); }
}

// ---- constraints -----------------------------------------------------------
function designSketchConstraint(kind) {
	var ents = designSketchSelectedEntities();
	var lines = $.grep(ents, function (e) { return e.type === 'line'; });
	var circles = $.grep(ents, function (e) { return e.type === 'circle' || e.type === 'arc'; });
	var points = $.grep(ents, function (e) { return e.type === 'point'; });
	var apply = function (constraint) {
		designSketchPush();
		designSketchRequest({ op: 'constrain', constraint: constraint }, function (res) {
			designSketchTake(res);
		});
	};
	if (kind === 'horizontal' || kind === 'vertical') {
		if (!lines.length) { designSketchStatus(designSketchT('Select a line first.')); return; }
		apply({ type: kind, refs: [ lines[0].id ] });
		return;
	}
	if (kind === 'parallel' || kind === 'perpendicular') {
		if (lines.length < 2) { designSketchStatus(designSketchT('Select two lines first.')); return; }
		apply({ type: kind, refs: [ lines[0].id, lines[1].id ] });
		return;
	}
	if (kind === 'equal') {
		if (lines.length >= 2) { apply({ type: 'equal', refs: [ lines[0].id, lines[1].id ] }); return; }
		if (circles.length >= 2) { apply({ type: 'equal', refs: [ circles[0].id, circles[1].id ] }); return; }
		designSketchStatus(designSketchT('Select two lines or two circles first.'));
		return;
	}
	if (kind === 'coincident') {
		if (points.length >= 2) { apply({ type: 'coincident', refs: [ points[0].id, points[1].id ] }); return; }
		if (lines.length >= 2) { apply({ type: 'coincident', refs: [ lines[0].id + '.to', lines[1].id + '.from' ] }); return; }
		if (points.length === 1 && lines.length === 1) { apply({ type: 'coincident', refs: [ points[0].id, lines[0].id + '.from' ] }); return; }
		designSketchStatus(designSketchT('Select two points or two lines first.'));
		return;
	}
	if (kind === 'distance') {
		var refs = null;
		var current = 0;
		if (points.length >= 2) {
			refs = [ points[0].id, points[1].id ];
			current = Math.sqrt(Math.pow(points[0].x - points[1].x, 2) + Math.pow(points[0].y - points[1].y, 2));
		}
		else if (lines.length >= 1) {
			refs = [ lines[0].id ];
			current = Math.sqrt(Math.pow(lines[0].from.x - lines[0].to.x, 2) + Math.pow(lines[0].from.y - lines[0].to.y, 2));
		}
		if (!refs) { designSketchStatus(designSketchT('Select a line or two points first.')); return; }
		var unit = designSketchUnit();
		var show = Math.round((current / designSketchMmPerUnit()) * 1000) / 1000;
		jawnosPrompt(designSketchT('Distance') + ' (' + unit + ')', String(show), function (value) {
			var num = parseFloat(value);
			if (isNaN(num) || num <= 0) { return; }
			apply({ type: 'distance', refs: refs, value: num * designSketchMmPerUnit() });
		});
		return;
	}
	if (kind === 'radius') {
		if (!circles.length) { designSketchStatus(designSketchT('Select a circle or arc first.')); return; }
		var unit = designSketchUnit();
		var show = Math.round((circles[0].radius / designSketchMmPerUnit()) * 1000) / 1000;
		jawnosPrompt(designSketchT('Radius') + ' (' + unit + ')', String(show), function (value) {
			var num = parseFloat(value);
			if (isNaN(num) || num <= 0) { return; }
			apply({ type: 'radius', refs: [ circles[0].id ], value: num * designSketchMmPerUnit() });
		});
		return;
	}
	if (kind === 'angle') {
		if (lines.length < 2) { designSketchStatus(designSketchT('Select two lines first.')); return; }
		jawnosPrompt(designSketchT('Angle') + ' (deg)', '90', function (value) {
			var num = parseFloat(value);
			if (isNaN(num) || num <= 0 || num >= 360) { return; }
			apply({ type: 'angle', refs: [ lines[0].id, lines[1].id ], value: num });
		});
		return;
	}
}

// ---- drawing ---------------------------------------------------------------
function designSketchDraw(ctx) {
	var layer = designSketchLayerRef();
	var geometry = layer.geometry || [];
	ctx.save();
	$.each(geometry, function (i, e) {
		if (!e) { return; }
		var sel = designSketchIsSelected(e.id);
		ctx.strokeStyle = sel ? '#d95f02' : '#1b4f9c';
		ctx.fillStyle = sel ? '#d95f02' : '#1b4f9c';
		ctx.lineWidth = sel ? 3 : 2;
		if (e.type === 'point') {
			ctx.fillRect(e.x - 3, e.y - 3, 6, 6);
		}
		else if (e.type === 'line') {
			ctx.beginPath();
			ctx.moveTo(e.from.x, e.from.y);
			ctx.lineTo(e.to.x, e.to.y);
			ctx.stroke();
			designSketchHandle(ctx, e.from.x, e.from.y, sel);
			designSketchHandle(ctx, e.to.x, e.to.y, sel);
		}
		else if (e.type === 'circle') {
			ctx.beginPath();
			ctx.arc(e.centre.x, e.centre.y, e.radius, 0, Math.PI * 2);
			ctx.stroke();
			designSketchHandle(ctx, e.centre.x, e.centre.y, sel);
		}
		else if (e.type === 'arc') {
			ctx.beginPath();
			ctx.arc(e.centre.x, e.centre.y, e.radius, e.start, e.end);
			ctx.stroke();
			designSketchHandle(ctx, e.centre.x, e.centre.y, sel);
		}
		else if (e.type === 'polyline') {
			ctx.beginPath();
			$.each(e.points, function (j, p) {
				if (j === 0) { ctx.moveTo(p.x, p.y); } else { ctx.lineTo(p.x, p.y); }
			});
			ctx.stroke();
			$.each(e.points, function (j, p) { designSketchHandle(ctx, p.x, p.y, sel); });
		}
	});

	// dimensions in the design's display unit
	ctx.fillStyle = '#333';
	ctx.font = '12px sans-serif';
	ctx.lineWidth = 1;
	$.each(designSketchState.dimensions || [], function (i, d) {
		var at = designSketchDimensionAnchor(d);
		if (!at) { return; }
		ctx.fillText(d.text || '', at.x + 4, at.y - 4);
	});

	// the pending shape preview
	var pending = designSketchState.pending;
	var hover = designSketchState.hover;
	if (pending.length && hover) {
		ctx.strokeStyle = 'rgba(27,79,156,0.55)';
		ctx.setLineDash([4, 3]);
		ctx.beginPath();
		ctx.moveTo(pending[0].x, pending[0].y);
		ctx.lineTo(hover.x, hover.y);
		ctx.stroke();
		ctx.setLineDash([]);
	}

	// the snap marker
	if (designSketchState.snap) {
		var s = designSketchState.snap;
		ctx.strokeStyle = '#0a7';
		ctx.beginPath();
		ctx.rect(s.x - 5, s.y - 5, 10, 10);
		ctx.stroke();
	}
	// the active pack draws its own layer (walls, openings, room areas)
	var pack = designActivePack();
	if (pack && typeof pack.drawSketch === 'function') {
		try { pack.drawSketch(ctx, designDoc()); } catch (e) {}
	}
	ctx.restore();
}

function designSketchHandle(ctx, x, y, sel) {
	ctx.save();
	ctx.lineWidth = 1;
	ctx.strokeStyle = sel ? '#d95f02' : '#1b4f9c';
	ctx.strokeRect(x - 2.5, y - 2.5, 5, 5);
	ctx.restore();
}

function designSketchDimensionAnchor(d) {
	if (!d || !d.refs || !d.refs.length) { return null; }
	var ref0 = d.refs[0];
	if (d.refs.length >= 2) {
		var a = designSketchPointAnchor(ref0), b = designSketchPointAnchor(d.refs[1]);
		if (a && b) { return { x: (a.x + b.x) / 2, y: (a.y + b.y) / 2 }; }
	}
	var e = designSketchFind(ref0);
	if (!e) { return null; }
	if (e.type === 'line') { return { x: (e.from.x + e.to.x) / 2, y: (e.from.y + e.to.y) / 2 }; }
	if (e.type === 'circle' || e.type === 'arc') { return { x: e.centre.x, y: e.centre.y - e.radius }; }
	if (e.type === 'point') { return { x: e.x, y: e.y }; }
	return null;
}

function designSketchPointAnchor(ref) {
	if (!ref) { return null; }
	var parts = String(ref).split('.');
	var e = designSketchFind(parts[0]);
	if (!e) { return null; }
	if (parts.length === 1) { return e.type === 'point' ? { x: e.x, y: e.y } : null; }
	if (parts[1] === 'from' || parts[1] === 'to') { return e[parts[1]]; }
	if (parts[1] === 'centre') { return e.centre; }
	if (e.type === 'polyline' && e.points[parseInt(parts[1], 10)]) { return e.points[parseInt(parts[1], 10)]; }
	return null;
}

// ---- boot and binding ------------------------------------------------------
function designSketchInit() {
	if (!$('#design').length) { return; }
	if (!designSketchState.bound) {
		designSketchState.bound = true;
		var canvas = document.getElementById('design_sketch_canvas');
		if (canvas) {
			canvas.addEventListener('click', function (ev) {
				var pos = designSketchCanvasXY(ev);
				designSketchState.lastClick = pos;
				designSketchRequest({ op: 'snap', x: pos.x, y: pos.y, radius: 12, grid: 10 }, function (res) {
					var p = (res && res.snap) ? { x: res.snap.x, y: res.snap.y } : pos;
					designSketchState.snap = p;
					designSketchClickAt(p, ev);
					if (typeof designDrawSketch === 'function') { designDrawSketch(); }
				});
			});
			canvas.addEventListener('dblclick', function () {
				if (designSketchState.tool === 'polyline') { designSketchFinishPolyline(); }
			});
			canvas.addEventListener('mousemove', function (ev) {
				var pos = designSketchCanvasXY(ev);
				designSketchState.hover = pos;
				if (designSketchState.drag) {
					var d = designSketchState.drag;
					var dx = pos.x - d.last.x, dy = pos.y - d.last.y;
					if (Math.abs(dx) + Math.abs(dy) > 0.5) {
						d.last = pos;
						d.moved = true;
						designSketchRequest({ op: 'move', id: d.id, dx: dx, dy: dy }, function (res) {
							if (res && res.ok) { designSketchTake(res); }
						});
					}
					return;
				}
				if (designSketchState.pending.length && typeof designDrawSketch === 'function') { designDrawSketch(); }
			});
			canvas.addEventListener('mousedown', function (ev) {
				if (designSketchState.tool !== 'select') { return; }
				var pos = designSketchCanvasXY(ev);
				var hit = designSketchNearest(pos.x, pos.y, 8);
				if (!hit) { return; }
				designSketchState.selected = [ hit.id ];
				designSketchPush();
				designSketchState.drag = { id: hit.id, last: pos, moved: false };
			});
			canvas.addEventListener('mouseup', function () {
				designSketchState.drag = null;
			});
			canvas.addEventListener('mouseleave', function () {
				designSketchState.drag = null;
				designSketchState.hover = null;
				if (typeof designDrawSketch === 'function') { designDrawSketch(); }
			});
		}
	}
	designSketchSolveQuiet();
	designPackSync();
}

$(document).on('click', '.design_sketch_tool', function () {
	designSketchSetTool($(this).attr('tool') || 'select');
});
$(document).on('click', '.design_constraint', function () {
	designSketchConstraint($(this).attr('kind') || '');
});
$(document).on('click', '.design_sketch_solve', function () {
	designSketchRequest({ op: 'solve' }, function (res) { designSketchTake(res); });
});
$(document).on('click', '.design_sketch_undo', function () { designSketchUndo(); });
$(document).on('click', '.design_sketch_redo', function () { designSketchRedo(); });
$(document).on('click', '.design_sketch_delete', function () { designSketchDeleteSelected(); });
$(document).on('click', '.design_sketch_trim', function () { designSketchTrimOrExtend(); });

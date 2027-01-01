// The Board pack (slice 10): the PCB editor over the 2D sketch view. Registers
// 'board' in jawnosDesignPacks, adds its tools to the Sketch fold, draws the
// board outline, footprints (pads and reference labels), traces, vias and the
// ratsnest, and posts every change to POST /manager/design/board. The board
// model, the through-hole footprint library, connectivity/ratsnest and DRC live
// in lib/JawnOS/Domain/Design/Pack/Board.pm (no geometry math here).
var designBoardState = {
	scale: 8,
	ox: 30,
	oy: 30,
	partType: 'resistor',
	traceLayer: 'top',
	pendingPoints: [],
	selected: null,
	connectivity: null,
	drc: null,
	buttonsAdded: false
};

function designBoardT(text) {
	return (typeof designT === 'function') ? designT(text) : text;
}

function designBoardToMm(p) {
	return { x: (p.x - designBoardState.ox) / designBoardState.scale, y: (p.y - designBoardState.oy) / designBoardState.scale };
}

function designBoardToPx(p) {
	return { x: p.x * designBoardState.scale + designBoardState.ox, y: p.y * designBoardState.scale + designBoardState.oy };
}

function designBoardStatus(text) {
	if (typeof designSketchStatus === 'function') { designSketchStatus(text); }
}

function designBoardPost(req, done) {
	var payload = $.extend({ op: req.op || 'connectivity', document: (typeof designDoc === 'function') ? designDoc() : { entities: [] } }, req);
	$.ajax({
		url: '/manager/design/board',
		type: 'POST',
		dataType: 'json',
		data: { request: JSON.stringify(payload) },
		success: function (res) {
			if (typeof done === 'function') { done(res || {}); }
		},
		error: function () {
			designBoardStatus(designBoardT('The board pack did not answer.'));
			if (typeof done === 'function') { done({ ok: false }); }
		}
	});
}

function designBoardEntities(doc, type) {
	var list = (doc && $.isArray(doc.entities)) ? doc.entities : [];
	return $.grep(list, function (e) { return e && (!type || e.type === type); });
}

function designBoardApply(res, extra) {
	if (!res || !res.ok) {
		designBoardStatus((res && res.reason) || designBoardT('The board change was refused.'));
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
		return;
	}
	if ($.isArray(res.entities)) { designDoc().entities = res.entities; }
	if (typeof designSketchMarkStale === 'function') { designSketchMarkStale(); }
	if (extra && typeof extra === 'function') { extra(res); }
	designBoardRefresh(res && res.reason ? res.reason : '');
}

function designBoardRefresh(message) {
	designBoardPost({ op: 'connectivity' }, function (res) {
		if (res && res.ok) {
			designBoardState.connectivity = res;
			if (message) { designBoardStatus(message); }
		}
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
	});
}

function designBoardAddButton(label, tool, hint, cls) {
	var body = $('.design_group_head[group="sketch"]').next('.design_group_body');
	if (!body.length || body.find('[data-board-tool="' + tool + '"]').length) { return; }
	body.append($('<button class="button hover"></button>')
		.addClass(cls || 'design_sketch_tool')
		.attr('data-board-tool', tool)
		.attr('tool', tool)
		.attr('hint', hint)
		.text(label));
}

function designBoardEnsureButtons() {
	if (designBoardState.buttonsAdded) { return; }
	designBoardState.buttonsAdded = true;
	designBoardAddButton('Board size', 'board_size', 'Set the board outline size', 'design_board_size');
	designBoardAddButton('Part', 'board_part', 'Place a footprint on the board', 'design_sketch_tool');
	designBoardAddButton('Trace', 'board_trace', 'Draw a copper trace (double-click to finish)', 'design_sketch_tool');
	designBoardAddButton('Via', 'board_via', 'Place a via', 'design_sketch_tool');
	designBoardAddButton('Board select', 'board_select', 'Select a part, trace or via', 'design_sketch_tool');
	designBoardAddButton('DRC', 'board_drc', 'Run the design rule check', 'design_board_drc');
	designBoardAddButton('Outputs', 'board_packet', 'Build the PCB packet (Gerbers, drill, BOM, assembly, enclosure)', 'design_board_packet');
	designBoardAddButton('Enclosure', 'board_enclosure', 'Generate the enclosure around the board', 'design_board_enclosure');
	designBoardAddButton('Delete board item', 'board_delete', 'Delete the selected board item', 'design_board_delete');
}

function designBoardRound(x) {
	return Math.round(x / 2.54) * 2.54;
}

function designBoardSetBoardSize() {
	jawnosPrompt(designBoardT('Board size') + ' (mm, WxH)', '60x40', function (value) {
		var m = /^\s*(\d+(?:\.\d+)?)\s*[x×,\s]\s*(\d+(?:\.\d+)?)\s*$/.exec(value || '');
		if (!m) { return; }
		designBoardPost({ op: 'add_board', width_mm: parseFloat(m[1]), height_mm: parseFloat(m[2]) }, function (res) {
			designBoardApply(res);
		});
	});
}

function designBoardPlacePart(mm) {
	var x = designBoardRound(mm.x), y = designBoardRound(mm.y);
	designBoardPost({ op: 'add_footprint', type: designBoardState.partType, x: x, y: y }, function (res) {
		designBoardApply(res, function (r) {
			designBoardState.selected = r.id || null;
			if (r.ref) { designBoardState.lastRef = r.ref; }
		});
	});
}

function designBoardFinishTrace() {
	var pts = designBoardState.pendingPoints;
	if (pts.length < 2) { designBoardState.pendingPoints = []; return; }
	designBoardState.pendingPoints = [];
	jawnosPrompt(designBoardT('Trace net'), '', function (net) {
		designBoardPost({
			op: 'add_trace',
			layer: designBoardState.traceLayer,
			net: (net || '').trim(),
			width_mm: 0.4,
			points: pts
		}, function (res) { designBoardApply(res); });
	});
}

function designBoardPlaceVia(mm) {
	var x = designBoardRound(mm.x), y = designBoardRound(mm.y);
	designBoardPost({ op: 'add_via', x: x, y: y, drill_mm: 0.6, diameter_mm: 1.0 }, function (res) {
		designBoardApply(res, function (r) { designBoardState.selected = r.id || null; });
	});
}

function designBoardClick(p, ctx) {
	var tool = ctx && ctx.tool;
	if (!/^board_/.test(tool)) { return false; }
	var mm = designBoardToMm(p);
	if (tool === 'board_part') { designBoardPlacePart(mm); return true; }
	if (tool === 'board_via') { designBoardPlaceVia(mm); return true; }
	if (tool === 'board_trace') {
		var pt = { x: designBoardRound(mm.x), y: designBoardRound(mm.y) };
		designBoardState.pendingPoints.push(pt);
		designBoardStatus(designBoardT('Trace points') + ': ' + designBoardState.pendingPoints.length + ' — ' + designBoardT('double-click to finish'));
		return true;
	}
	if (tool === 'board_select') {
		var best = null, bestD = 12;
		$.each(designBoardEntities(designDoc()), function (i, e) {
			if (e.type === 'footprint') {
				var d = Math.sqrt(Math.pow(e.props.x - mm.x, 2) + Math.pow(e.props.y - mm.y, 2));
				if (d < bestD) { bestD = d; best = e; }
			}
			else if (e.type === 'via') {
				var dv = Math.sqrt(Math.pow(e.props.x - mm.x, 2) + Math.pow(e.props.y - mm.y, 2));
				if (dv < bestD) { bestD = dv; best = e; }
			}
		});
		designBoardState.selected = best ? best.id : null;
		if (best) {
			designBoardStatus(best.type === 'footprint'
				? designBoardT('Part') + ' ' + (best.props.ref || best.id) + ' (' + best.props.type + ')'
				: designBoardT('Via') + ' ' + best.id);
		}
		return true;
	}
	return true;
}

function designBoardDraw(ctx, doc) {
	if (!doc || String(doc.pack || '').toLowerCase() !== 'board') { return; }
	var entities = designBoardEntities(doc);
	var board = null;
	$.each(entities, function (i, e) { if (e.type === 'board') { board = e; } });
	ctx.save();
	if (board) {
		var o0 = designBoardToPx({ x: 0, y: 0 });
		var o1 = designBoardToPx({ x: board.props.width_mm, y: board.props.height_mm });
		ctx.fillStyle = 'rgba(30,120,60,0.06)';
		ctx.fillRect(o0.x, o0.y, o1.x - o0.x, o1.y - o0.y);
		ctx.strokeStyle = '#2d6a2d';
		ctx.lineWidth = 2;
		ctx.strokeRect(o0.x, o0.y, o1.x - o0.x, o1.y - o0.y);
		ctx.fillStyle = '#2d6a2d';
		ctx.font = '11px sans-serif';
		ctx.fillText(board.props.width_mm + ' x ' + board.props.height_mm + ' mm', o0.x, o0.y - 6);
	}
	// ratsnest: dashed lines between unconnected pads of the same net
	$.each((designBoardState.connectivity && designBoardState.connectivity.ratsnest) || [], function (i, r) {
		var a = designBoardToPx(r.from), b = designBoardToPx(r.to);
		ctx.strokeStyle = 'rgba(200,120,0,0.55)';
		ctx.lineWidth = 1;
		ctx.setLineDash([4, 4]);
		ctx.beginPath();
		ctx.moveTo(a.x, a.y);
		ctx.lineTo(b.x, b.y);
		ctx.stroke();
		ctx.setLineDash([]);
	});
	// traces
	$.each(entities, function (i, e) {
		if (e.type !== 'trace') { return; }
		var selected = designBoardState.selected === e.id;
		ctx.strokeStyle = selected ? '#d95f02' : (e.props.layer === 'bottom' ? '#1b4f9c' : '#b03a2e');
		ctx.lineWidth = Math.max(2, (e.props.width_mm || 0.4) * designBoardState.scale);
		ctx.beginPath();
		$.each(e.props.points || [], function (j, pt) {
			var q = designBoardToPx(pt);
			if (j === 0) { ctx.moveTo(q.x, q.y); } else { ctx.lineTo(q.x, q.y); }
		});
		ctx.stroke();
	});
	// footprints: pads with drill holes and the reference label
	$.each(entities, function (i, e) {
		if (e.type !== 'footprint') { return; }
		var selected = designBoardState.selected === e.id;
		$.each(e.props.pads || [], function (j, pad) {
			var q = designBoardToPx(pad);
			var r = Math.max(3, (pad.w_mm || 1.6) * designBoardState.scale / 2);
			ctx.beginPath();
			if (pad.shape === 'rect') { ctx.rect(q.x - r, q.y - r, r * 2, r * 2); }
			else { ctx.arc(q.x, q.y, r, 0, Math.PI * 2); }
			ctx.fillStyle = selected ? '#d95f02' : '#c9a227';
			ctx.fill();
			ctx.strokeStyle = '#333';
			ctx.lineWidth = 1;
			ctx.stroke();
			ctx.beginPath();
			ctx.arc(q.x, q.y, Math.max(1.5, (pad.drill_mm || 0.8) * designBoardState.scale / 2), 0, Math.PI * 2);
			ctx.fillStyle = '#fff';
			ctx.fill();
		});
		var c = designBoardToPx({ x: e.props.x, y: e.props.y });
		ctx.fillStyle = '#222';
		ctx.font = '11px sans-serif';
		ctx.fillText(e.props.ref || e.id, c.x - 8, c.y - 12);
	});
	// vias
	$.each(entities, function (i, e) {
		if (e.type !== 'via') { return; }
		var q = designBoardToPx(e.props);
		ctx.beginPath();
		ctx.arc(q.x, q.y, Math.max(3, (e.props.diameter_mm || 1.0) * designBoardState.scale / 2), 0, Math.PI * 2);
		ctx.fillStyle = '#7a5c2e';
		ctx.fill();
		ctx.beginPath();
		ctx.arc(q.x, q.y, Math.max(1.5, (e.props.drill_mm || 0.6) * designBoardState.scale / 2), 0, Math.PI * 2);
		ctx.fillStyle = '#fff';
		ctx.fill();
	});
	// pending trace preview
	if (designBoardState.pendingPoints.length) {
		ctx.strokeStyle = 'rgba(176,58,46,0.6)';
		ctx.lineWidth = 2;
		ctx.setLineDash([4, 3]);
		ctx.beginPath();
		$.each(designBoardState.pendingPoints, function (j, pt) {
			var q = designBoardToPx(pt);
			if (j === 0) { ctx.moveTo(q.x, q.y); } else { ctx.lineTo(q.x, q.y); }
		});
		if (designSketchState && designSketchState.hover) { ctx.lineTo(designSketchState.hover.x, designSketchState.hover.y); }
		ctx.stroke();
		ctx.setLineDash([]);
	}
	ctx.restore();
}

function designBoardRunDrc() {
	designBoardPost({ op: 'drc' }, function (res) {
		if (!res || !res.ok) { return; }
		designBoardState.drc = res;
		var c = res.counts || {};
		var msgs = [];
		$.each(res.results || [], function (i, r) { if (!r.passed) { msgs.push(r.id + ': ' + r.message); } });
		designBoardStatus(designBoardT('DRC') + ': ' + (c.passed || 0) + ' ' + designBoardT('passed') + ', '
			+ (c.errors || 0) + ' ' + designBoardT('errors') + (msgs.length ? ' — ' + msgs.join('; ') : ''));
	});
}

function designBoardPacketOpen() {
	designBoardPost({ op: 'packet' }, function (res) {
		if (!res || !res.ok) { designBoardStatus((res && res.reason) || designBoardT('Could not build the packet.')); return; }
		designBoardState.packet = res;
		var names = $.map(res.files || [], function (f) { return f.name; });
		designBoardStatus(designBoardT('Packet') + ': ' + (res.counts && res.counts.files ? res.counts.files : names.length) + ' ' + designBoardT('files') + ' — ' + names.join(', '));
	});
}

function designBoardEnclosureOpen() {
	designBoardPost({ op: 'enclosure' }, function (res) {
		if (!res || !res.ok) { designBoardStatus((res && res.reason) || designBoardT('No enclosure.')); return; }
		designBoardState.enclosure = res.enclosure;
		var e = res.enclosure;
		designBoardStatus(designBoardT('Enclosure') + ': ' + e.width_mm + ' x ' + e.depth_mm + ' x ' + e.height_mm + ' mm, ' + e.standoffs.length + ' ' + designBoardT('standoffs') + ', ' + e.cutouts.length + ' ' + designBoardT('cutouts'));
	});
}

function designBoardDeleteSelected() {
	if (!designBoardState.selected) { designBoardStatus(designBoardT('Select a board item first.')); return; }
	designBoardPost({ op: 'delete', id: designBoardState.selected }, function (res) {
		designBoardState.selected = null;
		designBoardApply(res);
	});
}

function designBoardSync() {
	designBoardEnsureButtons();
	designBoardRefresh();
}

registerDesignPack('board', {
	id: 'board',
	title: 'Board',
	entity_schema: {
		board: { props: { width_mm: 'number', height_mm: 'number', profile: 'string', min_trace_mm: 'number', min_space_mm: 'number', min_drill_mm: 'number', edge_clearance_mm: 'number' } },
		footprint: { props: { type: 'string', ref: 'string', x: 'number', y: 'number', rotation: [0, 90, 180, 270], side: ['top', 'bottom'], nets: 'hash' } },
		trace: { props: { layer: ['top', 'bottom'], net: 'string', width_mm: 'number', points: 'array' } },
		via: { props: { x: 'number', y: 'number', drill_mm: 'number', diameter_mm: 'number', net: 'string' } }
	},
	primitives: ['geometry', 'dc_power', 'dc_circuit'],
	rules: ['min_trace_width', 'min_space', 'min_drill', 'pad_to_edge', 'unrouted_nets'],
	views: ['sketch', 'view3d', 'sheet'],
	exporters: ['gerber', 'drill', 'bom'],
	init: function () { designBoardEnsureButtons(); designBoardRefresh(); },
	sync: function () { designBoardSync(); },
	drawSketch: function (ctx, doc) { designBoardDraw(ctx, doc); },
	clickSketch: function (p, ctx) { return designBoardClick(p, ctx); }
});

$(document).on('click', '.design_board_size', function () { designBoardSetBoardSize(); });
$(document).on('click', '.design_board_drc', function () { designBoardRunDrc(); });
$(document).on('click', '.design_board_packet', function () { designBoardPacketOpen(); });
$(document).on('click', '.design_board_enclosure', function () { designBoardEnclosureOpen(); });
$(document).on('click', '.design_board_delete', function () { designBoardDeleteSelected(); });
$(document).on('dblclick', '#design_sketch_canvas', function () {
	if (designSketchState && designSketchState.tool === 'board_trace') { designBoardFinishTrace(); }
});

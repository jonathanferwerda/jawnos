// The Vehicle pack (slice 15): tube/beam sweeps, the made/purchased assembly
// tree, envelope clearance and interference, the fastener/drill roll-up, mass
// and centre-of-gravity roll-up and the product-neutral motion, power, wire
// and thermal analyses over the 2D sketch view. Registers 'vehicle' in
// jawnosDesignPacks and posts every change to POST /manager/design/vehicle.
// The sweep, tree, envelope math and analyses live in
// lib/JawnOS/Domain/Design/Pack/Vehicle.pm (no geometry math here).
var designVehicleState = {
	scale: 0.5,
	ox: 40,
	oy: 40,
	selected: null,
	tubeStart: null,
	tubeSpec: null,
	partSpec: null,
	buttonsAdded: false,
	library: [],
	rules: null,
	rollup: null,
	analyses: null
};

function designVehicleT(text) {
	return (typeof designT === 'function') ? designT(text) : text;
}

function designVehicleStatus(text) {
	if (typeof designSketchStatus === 'function') { designSketchStatus(text); }
}

function designVehicleToMm(p) {
	return { x: (p.x - designVehicleState.ox) / designVehicleState.scale, y: (p.y - designVehicleState.oy) / designVehicleState.scale };
}

function designVehicleToPx(p) {
	return { x: p.x * designVehicleState.scale + designVehicleState.ox, y: p.y * designVehicleState.scale + designVehicleState.oy };
}

function designVehiclePost(req, done) {
	var payload = $.extend({ op: req.op || 'schema', document: (typeof designDoc === 'function') ? designDoc() : { entities: [] } }, req);
	$.ajax({
		url: '/manager/design/vehicle',
		type: 'POST',
		dataType: 'json',
		data: { request: JSON.stringify(payload) },
		success: function (res) {
			if (typeof done === 'function') { done(res || {}); }
		},
		error: function () {
			designVehicleStatus(designVehicleT('The vehicle pack did not answer.'));
			if (typeof done === 'function') { done({ ok: false }); }
		}
	});
}

function designVehicleEntities(doc, type) {
	var list = (doc && $.isArray(doc.entities)) ? doc.entities : [];
	return $.grep(list, function (e) { return e && e.type === type; });
}

function designVehicleApply(res, extra) {
	if (!res || !res.ok) {
		designVehicleStatus((res && (res.reason || res.message)) || designVehicleT('The vehicle change was refused.'));
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
		return;
	}
	if ($.isArray(res.entities)) { designDoc().entities = res.entities; }
	if (res.derived && typeof designDoc === 'function') { designDoc().derived = res.derived; }
	if (typeof designSketchMarkStale === 'function') { designSketchMarkStale(); }
	if (extra && typeof extra === 'function') { extra(res); }
	if (res.id) { designVehicleState.selected = res.id; }
	designVehicleStatus(res.reason || '');
	if (typeof designDrawSketch === 'function') { designDrawSketch(); }
}

function designVehicleAddButton(label, tool, hint, cls) {
	var body = $('.design_group_head[group="sketch"]').next('.design_group_body');
	if (!body.length || body.find('[data-vehicle-tool="' + tool + '"]').length) { return; }
	body.append($('<button class="button hover"></button>')
		.addClass(cls || 'design_vehicle_tool')
		.attr('data-vehicle-tool', tool)
		.attr('tool', tool)
		.attr('hint', hint)
		.text(label));
}

function designVehicleEnsureButtons() {
	if (designVehicleState.buttonsAdded) { return; }
	designVehicleState.buttonsAdded = true;
	designVehicleAddButton('Tube', 'tube', 'Sweep a tube profile between two points', 'design_vehicle_tube');
	designVehicleAddButton('Part', 'part', 'Add a made or purchased part', 'design_vehicle_part');
	designVehicleAddButton('Purchased', 'purchased', 'Place a library purchased part', 'design_vehicle_purchased');
	designVehicleAddButton('Assembly', 'assembly', 'Add an assembly group', 'design_vehicle_assembly');
	designVehicleAddButton('Interference', 'interference', 'Check envelope clearance and interference', 'design_vehicle_interference');
	designVehicleAddButton('Fasteners', 'fasteners', 'Add a fastener', 'design_vehicle_fastener');
	designVehicleAddButton('Mass/CG', 'mass', 'Roll up mass and centre of gravity', 'design_vehicle_mass');
	designVehicleAddButton('Analyses', 'analyses', 'Run the Tier-1 motion, power, wire and thermal analyses', 'design_vehicle_analyses');
	designVehicleAddButton('Rules', 'rules', 'Check the vehicle rules', 'design_vehicle_rules');
	designVehicleAddButton('Packet', 'packet', 'Build the assembly sheet PDF', 'design_vehicle_packet');
	designVehicleAddButton('Panel', 'panel', 'Add a flat cut-sheet panel with holes', 'design_vehicle_panel');
	designVehicleAddButton('Cut sheet', 'cut_sheet', 'Build the cut-sheet DXF', 'design_vehicle_cut_sheet');
	designVehicleAddButton('Summary', 'summary', 'Build the engineering summary', 'design_vehicle_summary');
	designVehicleAddButton('Delete', 'delete', 'Delete the selected part or tube', 'design_vehicle_delete');
}

function designVehicleSplit(value, count) {
	var parts = String(value || '').split(',').map(function (s) { return String(s).trim(); });
	while (parts.length < count) { parts.push(''); }
	return parts;
}

function designVehicleTube() {
	jawnosPrompt(designVehicleT('Profile (round, square, rect, flat)'), 'round', function (profile) {
		if (!profile) { return; }
		jawnosPrompt(designVehicleT('Diameter or width in mm'), '25', function (size) {
			var n = parseFloat(size);
			if (isNaN(n) || n <= 0) { return; }
			jawnosPrompt(designVehicleT('Wall thickness in mm (0 = solid)'), '2', function (wall) {
				var w = parseFloat(wall);
				if (isNaN(w) || w < 0) { w = 0; }
				jawnosPrompt(designVehicleT('Material (steel, aluminium, carbon, titanium, plastic, wood, copper)'), 'steel', function (material) {
					designVehicleState.tubeSpec = {
						op: 'add_tube',
						profile: String(profile).trim().toLowerCase(),
						diameter_mm: n,
						width_mm: n,
						height_mm: n,
						wall_mm: w,
						material: String(material || 'steel').trim().toLowerCase()
					};
					designVehicleState.tubeStart = null;
					designVehicleStatus(designVehicleT('Click the tube start, then its end on the sketch.'));
				});
			});
		});
	});
}

function designVehiclePart() {
	jawnosPrompt(designVehicleT('Name, kind (made/purchased), mass kg (0 = derive), assembly'), 'Bracket,made,0,a1', function (value) {
		var p = designVehicleSplit(value, 4);
		if (!p[0]) { return; }
		var mass = parseFloat(p[2]);
		designVehicleState.partSpec = {
			op: 'add_part',
			name: p[0],
			kind: (p[1].toLowerCase() === 'purchased') ? 'purchased' : 'made',
			mass_kg: (isNaN(mass) || mass < 0) ? 0 : mass
		};
		if (p[3]) { designVehicleState.partSpec.assembly = p[3]; }
		designVehicleState.tubeSpec = null;
		designVehicleStatus(designVehicleT('Click the part position on the sketch.'));
	});
}

function designVehiclePurchased() {
	var load = function (lib) {
		var ids = $.map(lib, function (l) { return l.id; });
		jawnosPrompt(designVehicleT('Library part id'), ids[0] || 'hub-motor-500w', function (value) {
			var id = String(value || '').trim();
			if (!id) { return; }
			designVehicleState.partSpec = { op: 'add_part', from_library: id };
			designVehicleState.tubeSpec = null;
			designVehicleStatus(designVehicleT('Click the part position on the sketch.'));
		});
	};
	if (designVehicleState.library.length) { load(designVehicleState.library); return; }
	designVehiclePost({ op: 'library' }, function (res) {
		if (res && res.ok && $.isArray(res.library)) { designVehicleState.library = res.library; load(res.library); }
	});
}

function designVehicleAssembly() {
	jawnosPrompt(designVehicleT('Assembly name, parent id (optional)'), 'frame,', function (value) {
		var p = designVehicleSplit(value, 2);
		if (!p[0]) { return; }
		var req = { op: 'add_assembly', name: p[0] };
		if (p[1]) { req.parent = p[1]; }
		designVehiclePost(req, function (res) { designVehicleApply(res, function (r) { if (r.ok) { designVehicleStatus(designVehicleT('Assembly added: ') + r.id); } }); });
	});
}

function designVehicleFastener() {
	jawnosPrompt(designVehicleT('Kind, size, length mm, qty, part id'), 'bolt,M6,30,4,p1', function (value) {
		var p = designVehicleSplit(value, 5);
		if (!p[0] || !p[1]) { return; }
		designVehiclePost({
			op: 'add_fastener', kind: p[0].toLowerCase(), size: p[1],
			length_mm: parseFloat(p[2]) || 0, qty: parseInt(p[3], 10) || 1, part: p[4] || ''
		}, function (res) { designVehicleApply(res, function (r) { if (r.ok) { designVehicleStatus(designVehicleT('Fastener added.')); } }); });
	});
}

function designVehicleInterference() {
	designVehiclePost({ op: 'interference', clearance_mm: 5 }, function (res) {
		if (!res || !res.ok) { designVehicleStatus(designVehicleT('The interference check did not answer.')); return; }
		var near = $.isArray(res.near) ? res.near.length : 0;
		designVehicleStatus(designVehicleT('Interference: ') + (res.interference_count || 0) + designVehicleT(' overlap(s), ') + near + designVehicleT(' within 5 mm'));
	});
}

function designVehicleMass() {
	designVehiclePost({ op: 'mass' }, function (res) {
		if (!res || !res.ok) { designVehicleStatus(designVehicleT('The mass roll-up did not answer.')); return; }
		designVehicleState.rollup = res;
		var cg = res.cg || { x: 0, y: 0, z: 0 };
		designVehicleStatus(designVehicleT('Mass ') + (res.mass_kg || 0).toFixed(2) + ' kg, CG ' + cg.x.toFixed(1) + ', ' + cg.y.toFixed(1) + ', ' + cg.z.toFixed(1) + ' mm');
	});
}

function designVehicleAnalyses() {
	designVehiclePost({ op: 'analyses', route: '1000, 0; 500, 5', motor_power: 250, efficiency: 80, voltage: 48, current: 15 }, function (res) {
		if (!res || !res.ok) { designVehicleStatus(designVehicleT('The analyses did not answer.')); return; }
		designVehicleState.analyses = res;
		var route = res.outputs && res.outputs.vehicle_route && res.outputs.vehicle_route.outputs;
		var speed = (route && route.avg_speed_kmh) ? route.avg_speed_kmh.value : 0;
		var energy = (route && route.energy_wh) ? route.energy_wh.value : 0;
		designVehicleStatus(designVehicleT('Analyses recorded: avg ') + speed.toFixed(1) + ' km/h, ' + energy.toFixed(1) + ' Wh');
	});
}

function designVehicleRules() {
	designVehiclePost({ op: 'rules' }, function (res) {
		if (!res || !res.ok) { designVehicleStatus(designVehicleT('The vehicle rules did not answer.')); return; }
		designVehicleState.rules = res;
		var counts = res.counts || { passed: 0, failed: 0 };
		designVehicleStatus(designVehicleT('Rules: ') + counts.passed + designVehicleT(' passed, ') + counts.failed + designVehicleT(' failed'));
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
	});
}

function designVehiclePacket() {
	designVehiclePost({ op: 'packet' }, function (res) {
		if (!res || !res.ok) { designVehicleStatus(designVehicleT('The packet did not build.')); return; }
		designVehicleStatus(designVehicleT('Assembly sheet built: ') + (res.pdf_bytes || 0) + designVehicleT(' bytes, ') + (res.pages || 0) + designVehicleT(' page(s)'));
	});
}

function designVehiclePanel() {
	jawnosPrompt(designVehicleT('Panel name, width mm, height mm, thickness mm, material, qty'), 'Tray,200,120,3,aluminium,1', function (value) {
		var p = designVehicleSplit(value, 6);
		if (!p[0]) { return; }
		designVehiclePost({
			op: 'add_panel', name: p[0], width_mm: parseFloat(p[1]) || 0, height_mm: parseFloat(p[2]) || 0,
			thickness_mm: parseFloat(p[3]) || 0, material: p[4] || '', qty: parseInt(p[5], 10) || 1, holes: []
		}, function (res) {
			designVehicleApply(res, function (r) { if (r.ok) { designVehicleStatus(designVehicleT('Panel added: ') + r.id); } });
		});
	});
}

function designVehicleCutSheet() {
	designVehiclePost({ op: 'cut_sheet' }, function (res) {
		if (!res || !res.ok) { designVehicleStatus(designVehicleT('The cut sheet did not build.')); return; }
		designVehicleStatus(designVehicleT('Cut sheet: ') + (res.panel_count || 0) + designVehicleT(' panel(s), ') + (res.hole_count || 0) + designVehicleT(' hole(s), ') + Math.round(res.sheet_width_mm || 0) + ' x ' + Math.round(res.sheet_height_mm || 0) + ' mm');
	});
}

function designVehicleSummary() {
	designVehiclePost({ op: 'summary' }, function (res) {
		if (!res || !res.ok) { designVehicleStatus(designVehicleT('The summary did not build.')); return; }
		designVehicleStatus(designVehicleT('Engineering summary: ') + ((res.lines || []).length) + designVehicleT(' line(s)'));
	});
}

function designVehicleDeleteSelected() {
	if (!designVehicleState.selected) { designVehicleStatus(designVehicleT('Select a part or tube first.')); return; }
	designVehiclePost({ op: 'delete', id: designVehicleState.selected }, function (res) {
		if (res && res.ok) { designVehicleState.selected = null; }
		designVehicleApply(res, function () { designVehicleStatus(designVehicleT('Deleted.')); });
	});
}

function designVehicleDraw(ctx, doc) {
	if (!ctx) { return; }
	var parts = designVehicleEntities(doc, 'part');
	var tubes = designVehicleEntities(doc, 'tube');
	ctx.save();
	for (var t = 0; t < tubes.length; t++) {
		var path = (tubes[t].props && tubes[t].props.path) || [];
		if (path.length < 2) { continue; }
		ctx.beginPath();
		for (var i = 0; i < path.length; i++) {
			var q = designVehicleToPx({ x: path[i].x, y: path[i].y });
			if (i === 0) { ctx.moveTo(q.x, q.y); } else { ctx.lineTo(q.x, q.y); }
		}
		ctx.strokeStyle = tubes[t].id === designVehicleState.selected ? '#1e88e5' : '#c98a3a';
		ctx.lineWidth = 2;
		ctx.stroke();
	}
	if (designVehicleState.tubeStart) {
		var s = designVehicleToPx(designVehicleState.tubeStart);
		ctx.beginPath();
		ctx.arc(s.x, s.y, 4, 0, Math.PI * 2);
		ctx.fillStyle = '#c98a3a';
		ctx.fill();
	}
	for (var p = 0; p < parts.length; p++) {
		var pr = parts[p].props || {};
		var env = pr.envelope;
		if (env) {
			var a = designVehicleToPx({ x: env.x, y: env.y });
			var w = env.w * designVehicleState.scale;
			var h = env.h * designVehicleState.scale;
			ctx.strokeStyle = parts[p].id === designVehicleState.selected ? '#1e88e5' : (pr.kind === 'purchased' ? '#7e57c2' : '#2e7d32');
			ctx.lineWidth = parts[p].id === designVehicleState.selected ? 2.5 : 1.5;
			ctx.strokeRect(a.x, a.y, w, h);
			ctx.fillStyle = ctx.strokeStyle;
			ctx.font = '11px sans-serif';
			ctx.fillText((pr.name || parts[p].id) + (pr.kind === 'purchased' ? ' (purchased)' : ''), a.x + 3, a.y + 12);
		}
		var pos = pr.position || { x: 0, y: 0 };
		var c = designVehicleToPx({ x: pos.x, y: pos.y });
		ctx.beginPath();
		ctx.arc(c.x, c.y, 3, 0, Math.PI * 2);
		ctx.fillStyle = parts[p].id === designVehicleState.selected ? '#1e88e5' : '#555';
		ctx.fill();
	}
	var panels = designVehicleEntities(doc, 'panel');
	var px = 0;
	for (var n = 0; n < panels.length; n++) {
		var pq = panels[n].props || {};
		var pw = (pq.width_mm || 0) * designVehicleState.scale;
		var ph = (pq.height_mm || 0) * designVehicleState.scale;
		var p0 = designVehicleToPx({ x: px, y: 0 });
		ctx.strokeStyle = '#00838f';
		ctx.lineWidth = 1.5;
		ctx.strokeRect(p0.x, p0.y, pw, ph);
		ctx.fillStyle = '#00838f';
		ctx.font = '11px sans-serif';
		ctx.fillText((pq.name || panels[n].id), p0.x + 3, p0.y + 12);
		for (var hI = 0; hI < (pq.holes || []).length; hI++) {
			var hole = pq.holes[hI];
			var hc = designVehicleToPx({ x: px + hole.x, y: hole.y });
			ctx.beginPath();
			ctx.arc(hc.x, hc.y, Math.max(1, (hole.diameter_mm || 0) * designVehicleState.scale / 2), 0, Math.PI * 2);
			ctx.stroke();
		}
		px += (pq.width_mm || 0) + 10;
	}
	ctx.restore();
}

function designVehicleClick(p, ctx) {
	var mm = designVehicleToMm(p);
	if (designVehicleState.tubeSpec && !designVehicleState.tubeStart) {
		designVehicleState.tubeStart = { x: mm.x, y: mm.y, z: 0 };
		designVehicleStatus(designVehicleT('Click the tube end.'));
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
		return true;
	}
	if (designVehicleState.tubeSpec && designVehicleState.tubeStart) {
		var spec = designVehicleState.tubeSpec;
		var start = designVehicleState.tubeStart;
		designVehicleState.tubeSpec = null;
		designVehicleState.tubeStart = null;
		$.extend(spec, { op: 'add_tube', path: [ { x: start.x, y: start.y, z: 0 }, { x: mm.x, y: mm.y, z: 0 } ] });
		designVehiclePost(spec, function (res) {
			designVehicleApply(res, function (r) {
				if (r.ok) { designVehicleStatus(designVehicleT('Tube swept: ') + Math.round((r.sweep && r.sweep.length_mm) || 0) + ' mm'); }
			});
		});
		return true;
	}
	if (designVehicleState.partSpec) {
		var ps = designVehicleState.partSpec;
		designVehicleState.partSpec = null;
		$.extend(ps, { op: 'add_part', position: { x: mm.x, y: mm.y, z: 0 } });
		designVehiclePost(ps, function (res) { designVehicleApply(res); });
		return true;
	}
	var doc = (typeof designDoc === 'function') ? designDoc() : { entities: [] };
	var parts = designVehicleEntities(doc, 'part');
	for (var i = 0; i < parts.length; i++) {
		var env = parts[i].props && parts[i].props.envelope;
		if (!env) { continue; }
		if (mm.x >= env.x && mm.x <= env.x + env.w && mm.y >= env.y && mm.y <= env.y + env.h) {
			designVehicleState.selected = parts[i].id;
			designVehicleStatus(designVehicleT('Selected') + ' ' + parts[i].id);
			if (typeof designDrawSketch === 'function') { designDrawSketch(); }
			return true;
		}
	}
	return false;
}

function designVehicleSync() {
	designVehicleEnsureButtons();
	if (!designVehicleState.library.length) {
		designVehiclePost({ op: 'library' }, function (res) {
			if (res && res.ok && $.isArray(res.library)) { designVehicleState.library = res.library; }
		});
	}
	designVehiclePost({ op: 'rules' }, function (res) {
		if (res && res.ok) { designVehicleState.rules = res; }
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
	});
}

registerDesignPack('vehicle', {
	id: 'vehicle',
	title: 'Vehicle',
	entity_schema: {
		tube: { props: { name: 'string', profile: ['round', 'square', 'rect', 'flat'], diameter_mm: 'number', width_mm: 'number', height_mm: 'number', wall_mm: 'number', hollow: 'boolean', path: 'array', material: 'string', density_kg_m3: 'number' } },
		assembly: { props: { name: 'string', parent: 'string' } },
		part: { props: { name: 'string', kind: ['made', 'purchased'], assembly: 'string', position: 'hash', envelope: 'hash', mass_kg: 'number', material: 'string', density_kg_m3: 'number', volume_mm3: 'number', tube: 'string', library_ref: 'string', electrical: 'hash' } },
		fastener: { props: { name: 'string', kind: 'string', size: 'string', length_mm: 'number', qty: 'number', material: 'string', part: 'string' } },
		drill: { props: { name: 'string', part: 'string', diameter_mm: 'number', depth_mm: 'number', qty: 'number', through: 'boolean' } }
	},
	primitives: ['mass_cg', 'route_motion', 'dc_power', 'dc_circuit', 'lumped_thermal', 'beam_deflection', 'geometry'],
	rules: ['envelope_interference', 'part_mass_missing', 'tube_zero_length', 'battery_voltage_mismatch', 'fuse_missing'],
	views: ['sketch', 'view3d', 'sheet'],
	exporters: ['vehicle_bom', 'vehicle_assembly_packet'],
	init: function () { designVehicleEnsureButtons(); designVehicleSync(); },
	sync: function () { designVehicleSync(); },
	drawSketch: function (ctx, doc) { designVehicleDraw(ctx, doc); },
	clickSketch: function (p, ctx) { return designVehicleClick(p, ctx); }
});

$(document).on('click', '.design_vehicle_tube', function () { designVehicleTube(); });
$(document).on('click', '.design_vehicle_part', function () { designVehiclePart(); });
$(document).on('click', '.design_vehicle_purchased', function () { designVehiclePurchased(); });
$(document).on('click', '.design_vehicle_assembly', function () { designVehicleAssembly(); });
$(document).on('click', '.design_vehicle_interference', function () { designVehicleInterference(); });
$(document).on('click', '.design_vehicle_fastener', function () { designVehicleFastener(); });
$(document).on('click', '.design_vehicle_mass', function () { designVehicleMass(); });
$(document).on('click', '.design_vehicle_analyses', function () { designVehicleAnalyses(); });
$(document).on('click', '.design_vehicle_rules', function () { designVehicleRules(); });
$(document).on('click', '.design_vehicle_packet', function () { designVehiclePacket(); });
$(document).on('click', '.design_vehicle_panel', function () { designVehiclePanel(); });
$(document).on('click', '.design_vehicle_cut_sheet', function () { designVehicleCutSheet(); });
$(document).on('click', '.design_vehicle_summary', function () { designVehicleSummary(); });
$(document).on('click', '.design_vehicle_delete', function () { designVehicleDeleteSelected(); });

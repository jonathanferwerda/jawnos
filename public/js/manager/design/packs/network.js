// The Network pack (slice 12): a site network modelled on the Design
// document's typed entity graph. Registers 'network' in jawnosDesignPacks,
// adds its tools to the Sketch fold, draws devices and links on the sketch
// canvas and the Graph view, and posts every change to POST
// /manager/design/network. The model, advisory rules, IP plan, cabling
// schedule, config templates and packet live in
// lib/JawnOS/Domain/Design/Pack/Network.pm (no network maths here).
var designNetworkState = {
	scale: 0.5,
	ox: 40,
	oy: 40,
	selected: null,
	linkFrom: null,
	rules: null,
	plan: null,
	config: null,
	buttonsAdded: false
};

function designNetworkT(text) {
	return (typeof designT === 'function') ? designT(text) : text;
}

function designNetworkEscape(value) {
	if (typeof designEscape === 'function') { return designEscape(value); }
	return String(value == null ? '' : value)
		.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
		.replace(/"/g, '&quot;');
}

function designNetworkToPx(p) {
	return { x: p.x * designNetworkState.scale + designNetworkState.ox, y: p.y * designNetworkState.scale + designNetworkState.oy };
}

function designNetworkStatus(text) {
	if (typeof designSketchStatus === 'function') { designSketchStatus(text); return; }
	if (typeof designStatus === 'function') { designStatus(text); }
}

function designNetworkPost(req, done) {
	var payload = $.extend({ op: req.op || 'rules', document: (typeof designDoc === 'function') ? designDoc() : { entities: [] } }, req);
	$.ajax({
		url: '/manager/design/network',
		type: 'POST',
		dataType: 'json',
		data: { request: JSON.stringify(payload) },
		success: function (res) {
			if (typeof done === 'function') { done(res || {}); }
		},
		error: function () {
			designNetworkStatus(designNetworkT('The network pack did not answer.'));
			if (typeof done === 'function') { done({ ok: false }); }
		}
	});
}

function designNetworkEntities(doc, type) {
	var list = (doc && $.isArray(doc.entities)) ? doc.entities : [];
	return $.grep(list, function (e) { return e && e.type === type; });
}

function designNetworkDevice(doc, id) {
	var found = null;
	$.each(designNetworkEntities(doc, 'device'), function (i, d) { if (d.id === id) { found = d; return false; } });
	return found;
}

function designNetworkApply(res, extra) {
	if (!res || !res.ok) {
		designNetworkStatus((res && (res.reason || res.error)) || designNetworkT('The network change was refused.'));
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
		if (typeof designRenderGraph === 'function' && typeof designState === 'object' && designState.view === 'graph') { designRenderGraph(); }
		return;
	}
	if ($.isArray(res.entities)) { designDoc().entities = res.entities; }
	if (typeof designSketchMarkStale === 'function') { designSketchMarkStale(); }
	if (extra && typeof extra === 'function') { extra(res); }
	designNetworkStatus(res.reason || '');
	if (typeof designDrawSketch === 'function') { designDrawSketch(); }
	if (typeof designState === 'object' && designState.view === 'graph' && typeof designRenderGraph === 'function') { designRenderGraph(); }
}

function designNetworkAddButton(label, tool, hint, cls) {
	var body = $('.design_group_head[group="sketch"]').next('.design_group_body');
	if (!body.length || body.find('[data-network-tool="' + tool + '"]').length) { return; }
	body.append($('<button class="button hover"></button>')
		.addClass(cls || 'design_sketch_tool')
		.attr('data-network-tool', tool)
		.attr('tool', tool)
		.attr('hint', hint)
		.text(label));
}

function designNetworkEnsureButtons() {
	designNetworkAddButton(designNetworkT('Device'), 'device', 'Add a network device');
	designNetworkAddButton(designNetworkT('Link'), 'link', 'Add a link between two devices');
	designNetworkAddButton(designNetworkT('VLAN'), 'vlan', 'Add a VLAN');
	designNetworkAddButton(designNetworkT('Subnet'), 'subnet', 'Add a subnet');
	designNetworkAddButton(designNetworkT('Address'), 'address', 'Add an IP address');
	designNetworkAddButton(designNetworkT('DHCP range'), 'dhcp', 'Add a DHCP range');
	designNetworkAddButton(designNetworkT('Route'), 'route', 'Add a route');
	designNetworkAddButton(designNetworkT('Rules'), 'rules', 'Run the network rules');
	designNetworkAddButton(designNetworkT('IP plan'), 'ip_plan', 'Build the IP plan');
	designNetworkAddButton(designNetworkT('Cabling'), 'cabling', 'Build the cabling schedule');
	designNetworkAddButton(designNetworkT('Config'), 'config', 'Build a config template for a device');
	designNetworkAddButton(designNetworkT('Packet'), 'packet', 'Build the network packet');
	designNetworkAddButton(designNetworkT('Delete'), 'delete', 'Delete the selected item');
	designNetworkState.buttonsAdded = true;
}

function designNetworkAddDevice() {
	var doc = designDoc();
	var n = designNetworkEntities(doc, 'device').length;
	var x = 60 + (n % 4) * 180;
	var y = 60 + Math.floor(n / 4) * 120;
	jawnosPrompt(designNetworkT('Device: name,kind,vendor,ports'), 'sw' + (n + 1) + ',switch,generic,24', function (value) {
		var parts = String(value || '').split(',').map(function (s) { return s.replace(/^\s+|\s+$/g, ''); });
		if (!parts[0]) { return; }
		var req = { op: 'add_device', name: parts[0], x: x, y: y };
		if (parts[1]) { req.kind = parts[1]; }
		if (parts[2]) { req.vendor = parts[2]; }
		if (parts[3]) { req.ports = parseInt(parts[3], 10) || 0; }
		designNetworkPost(req, function (res) {
			designNetworkApply(res, function (r) { designNetworkState.selected = r.id; });
		});
	});
}

function designNetworkAddLink() {
	jawnosPrompt(designNetworkT('Link: from,to,type,length_m,run_path'), '', function (value) {
		var parts = String(value || '').split(',').map(function (s) { return s.replace(/^\s+|\s+$/g, ''); });
		if (!parts[0] || !parts[1]) { return; }
		var req = { op: 'add_link', from: parts[0], to: parts[1] };
		if (parts[2]) { req.type = parts[2]; }
		if (parts[3]) { req.length_m = parseFloat(parts[3]) || 0; }
		if (parts.slice(4).length) { req.run_path = parts.slice(4).join(','); }
		designNetworkPost(req, function (res) { designNetworkApply(res); });
	});
}

function designNetworkAddVlan() {
	jawnosPrompt(designNetworkT('VLAN: id,name'), '10,staff', function (value) {
		var parts = String(value || '').split(',').map(function (s) { return s.replace(/^\s+|\s+$/g, ''); });
		if (!parts[0]) { return; }
		designNetworkPost({ op: 'add_vlan', vlan_id: parseInt(parts[0], 10) || 0, name: parts[1] || '' }, function (res) { designNetworkApply(res); });
	});
}

function designNetworkAddSubnet() {
	jawnosPrompt(designNetworkT('Subnet: cidr,vlan,gateway,name'), '192.168.10.0/24,10,192.168.10.1,staff', function (value) {
		var parts = String(value || '').split(',').map(function (s) { return s.replace(/^\s+|\s+$/g, ''); });
		if (!parts[0]) { return; }
		var req = { op: 'add_subnet', cidr: parts[0] };
		if (parts[1]) { req.vlan = parseInt(parts[1], 10) || 0; }
		if (parts[2]) { req.gateway = parts[2]; }
		if (parts[3]) { req.name = parts[3]; }
		designNetworkPost(req, function (res) { designNetworkApply(res); });
	});
}

function designNetworkAddAddress() {
	jawnosPrompt(designNetworkT('Address: ip,subnet,host,device'), '', function (value) {
		var parts = String(value || '').split(',').map(function (s) { return s.replace(/^\s+|\s+$/g, ''); });
		if (!parts[0]) { return; }
		var req = { op: 'add_address', ip: parts[0] };
		if (parts[1]) { req.subnet = parts[1]; }
		if (parts[2]) { req.host = parts[2]; }
		if (parts[3]) { req.device = parts[3]; }
		designNetworkPost(req, function (res) { designNetworkApply(res); });
	});
}

function designNetworkAddDhcp() {
	jawnosPrompt(designNetworkT('DHCP range: subnet,start,end'), '', function (value) {
		var parts = String(value || '').split(',').map(function (s) { return s.replace(/^\s+|\s+$/g, ''); });
		if (!parts[1] || !parts[2]) { return; }
		designNetworkPost({ op: 'add_dhcp_range', subnet: parts[0], start: parts[1], end: parts[2] }, function (res) { designNetworkApply(res); });
	});
}

function designNetworkAddRoute() {
	jawnosPrompt(designNetworkT('Route: destination,via,metric'), '0.0.0.0/0,192.168.10.1,10', function (value) {
		var parts = String(value || '').split(',').map(function (s) { return s.replace(/^\s+|\s+$/g, ''); });
		if (!parts[0]) { return; }
		designNetworkPost({ op: 'add_route', destination: parts[0], via: parts[1] || '', metric: parseInt(parts[2], 10) || 10 }, function (res) { designNetworkApply(res); });
	});
}

function designNetworkRules() {
	designNetworkPost({ op: 'rules' }, function (res) {
		if (res && res.ok) {
			designNetworkState.rules = res;
			var c = res.counts || {};
			designNetworkStatus(designNetworkT('Rules') + ': ' + (c.passed || 0) + '/' + (c.total || 0) + ' ' + designNetworkT('passed') + ', ' + (c.warnings || 0) + ' ' + designNetworkT('warnings'));
		}
		else {
			designNetworkStatus(designNetworkT('The network rules did not answer.'));
		}
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
	});
}

function designNetworkIpPlan() {
	designNetworkPost({ op: 'ip_plan' }, function (res) {
		if (!res || !res.ok) { designNetworkStatus(designNetworkT('The IP plan did not answer.')); return; }
		designNetworkState.plan = res;
		designNetworkStatus(designNetworkT('IP plan') + ': ' + (res.count || 0) + ' ' + designNetworkT('subnets'));
		if (res.csv) { designNetworkDownload('ip_plan.csv', 'text/csv', res.csv, 'utf8'); }
	});
}

function designNetworkCabling() {
	designNetworkPost({ op: 'cabling' }, function (res) {
		if (!res || !res.ok) { designNetworkStatus(designNetworkT('The cabling schedule did not answer.')); return; }
		designNetworkStatus(designNetworkT('Cabling') + ': ' + (res.count || 0) + ' ' + designNetworkT('links'));
		if (res.csv) { designNetworkDownload('cabling_schedule.csv', 'text/csv', res.csv, 'utf8'); }
	});
}

function designNetworkDownload(name, mime, data, encoding) {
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
	a.download = name || 'network.txt';
	document.body.appendChild(a);
	a.click();
	a.remove();
}

function designNetworkConfig() {
	var doc = designDoc();
	var devs = designNetworkEntities(doc, 'device');
	if (!devs.length) { designNetworkStatus(designNetworkT('Add a device first.')); return; }
	var def = designNetworkState.selected || devs[0].id;
	jawnosPrompt(designNetworkT('Device id'), def, function (id) {
		if (!id) { return; }
		designNetworkPost({ op: 'config', device: String(id).replace(/^\s+|\s+$/g, '') }, function (res) {
			if (!res || !res.ok) { designNetworkStatus(designNetworkT('No config template for that device.')); return; }
			designNetworkState.config = res.config || '';
			if (typeof jawnosAlert === 'function') {
				jawnosAlert('<pre class="design_network_config" style="white-space:pre-wrap">' + designNetworkEscape(res.config || '') + '</pre>', { title: designNetworkT('Config template') + ' ' + (res.name || res.device || '') });
			}
			else {
				designNetworkStatus(designNetworkT('Config template built for') + ' ' + (res.name || res.device || ''));
			}
		});
	});
}

function designNetworkPacket() {
	designNetworkPost({ op: 'packet' }, function (res) {
		if (!res || !res.ok) { designNetworkStatus(designNetworkT('The network packet was refused.')); return; }
		var files = res.files || [];
		$.each(files, function (i, f) {
			if (!f || !f.data) { return; }
			designNetworkDownload(f.name || 'network.txt', f.mime || 'application/octet-stream', f.data, f.encoding || 'utf8');
		});
		designNetworkStatus(designNetworkT('Network packet built') + ': ' + files.length + ' ' + designNetworkT('files'));
	});
}

function designNetworkDelete() {
	var id = designNetworkState.selected;
	if (!id) { designNetworkStatus(designNetworkT('Select a device or item first.')); return; }
	designNetworkPost({ op: 'delete', id: id }, function (res) {
		designNetworkApply(res, function () { designNetworkState.selected = null; });
	});
}

function designNetworkDraw(ctx, doc) {
	if (!doc || String(doc.pack || '').toLowerCase() !== 'network') { return; }
	var devices = designNetworkEntities(doc, 'device');
	var links = designNetworkEntities(doc, 'link');
	var at = {};
	ctx.save();
	$.each(devices, function (i, d) {
		var p = designNetworkToPx({ x: (d.props && typeof d.props.x === 'number') ? d.props.x : 0, y: (d.props && typeof d.props.y === 'number') ? d.props.y : 0 });
		at[d.id] = { x: p.x + 45, y: p.y + 22 };
	});
	$.each(links, function (i, lk) {
		var a = at[lk.props.from];
		var b = at[lk.props.to];
		if (!a || !b) { return; }
		ctx.strokeStyle = lk.type === 'wifi' ? 'rgba(27,79,156,0.5)' : 'rgba(60,70,90,0.85)';
		ctx.lineWidth = 1.5;
		ctx.beginPath();
		ctx.moveTo(a.x, a.y);
		ctx.lineTo(b.x, b.y);
		ctx.stroke();
	});
	$.each(devices, function (i, d) {
		var p = designNetworkToPx({ x: (d.props && typeof d.props.x === 'number') ? d.props.x : 0, y: (d.props && typeof d.props.y === 'number') ? d.props.y : 0 });
		var selected = designNetworkState.selected === d.id;
		ctx.fillStyle = selected ? 'rgba(217,95,2,0.08)' : 'rgba(27,79,156,0.05)';
		ctx.strokeStyle = selected ? '#d95f02' : '#1b4f9c';
		ctx.lineWidth = selected ? 3 : 2;
		ctx.beginPath();
		ctx.rect(p.x, p.y, 90, 44);
		ctx.fill();
		ctx.stroke();
		ctx.fillStyle = '#10243f';
		ctx.font = '11px sans-serif';
		ctx.fillText(String((d.props && d.props.name) || d.id), p.x + 5, p.y + 17);
		ctx.fillStyle = '#44506a';
		ctx.font = '9px sans-serif';
		ctx.fillText(String((d.props && d.props.kind) || 'device'), p.x + 5, p.y + 32);
	});
	ctx.restore();
}

function designNetworkDeviceAt(doc, p) {
	var found = null;
	$.each(designNetworkEntities(doc, 'device'), function (i, d) {
		var q = designNetworkToPx({ x: (d.props && typeof d.props.x === 'number') ? d.props.x : 0, y: (d.props && typeof d.props.y === 'number') ? d.props.y : 0 });
		if (p.x >= q.x && p.x <= q.x + 90 && p.y >= q.y && p.y <= q.y + 44) { found = d; return false; }
	});
	return found;
}

function designNetworkClick(p, ctx) {
	var doc = designDoc();
	if (String(doc.pack || '').toLowerCase() !== 'network') { return false; }
	var dev = designNetworkDeviceAt(doc, p);
	if (!dev) { designNetworkState.selected = null; designNetworkState.linkFrom = null; return true; }
	if (designNetworkState.linkFrom && designNetworkState.linkFrom !== dev.id) {
		var from = designNetworkState.linkFrom;
		designNetworkState.linkFrom = null;
		designNetworkState.selected = dev.id;
		designNetworkPost({ op: 'add_link', from: from, to: dev.id, type: 'copper' }, function (res) { designNetworkApply(res); });
		return true;
	}
	designNetworkState.selected = dev.id;
	designNetworkState.linkFrom = dev.id;
	designNetworkStatus(designNetworkT('Selected') + ' ' + ((dev.props && dev.props.name) || dev.id));
	if (typeof designDrawSketch === 'function') { designDrawSketch(); }
	return true;
}

function designNetworkSync() {
	designNetworkEnsureButtons();
	designNetworkPost({ op: 'rules' }, function (res) {
		if (res && res.ok) { designNetworkState.rules = res; }
		if (typeof designDrawSketch === 'function') { designDrawSketch(); }
	});
}

registerDesignPack('network', {
	id: 'network',
	title: 'Network',
	entity_schema: {
		device: { props: { name: 'string', kind: ['router', 'switch', 'access_point', 'server', 'workstation', 'camera', 'printer', 'pd', 'ubiquiti', 'generic'], vendor: ['pd', 'ubiquiti', 'generic'], model: 'string', room: 'string', rack: 'string', ports: 'number', x: 'number', y: 'number' } },
		interface: { props: { device: 'string', name: 'string', port: 'number', speed_mbps: 'number', mode: ['access', 'trunk'], vlan: 'number', vlans: 'array' } },
		link: { props: { from: 'string', to: 'string', from_interface: 'string', to_interface: 'string', type: ['copper', 'fibre', 'wifi', 'dac'], length_m: 'number', run_path: 'string', speed_mbps: 'number' } },
		vlan: { props: { vlan_id: 'number', name: 'string', purpose: 'string' } },
		subnet: { props: { cidr: 'string', vlan: 'number', name: 'string', gateway: 'string', dhcp: 'boolean' } },
		address: { props: { ip: 'string', subnet: 'string', host: 'string', device: 'string', dhcp: 'boolean' } },
		dhcp_range: { props: { subnet: 'string', start: 'string', end: 'string' } },
		route: { props: { kind: ['static', 'rule'], destination: 'string', via: 'string', metric: 'number' } },
		room: { props: { name: 'string', x: 'number', y: 'number' } },
		rack: { props: { name: 'string', room: 'string', height_u: 'number' } },
		port: { props: { name: 'string', room: 'string', device: 'string', interface: 'string' } }
	},
	primitives: ['graph_flow', 'geometry'],
	rules: ['subnet_overlap', 'duplicate_address', 'gateway_outside_subnet', 'link_missing_device', 'vlan_consistency', 'loop_spof', 'port_capacity', 'link_vlan_mismatch', 'link_speed_mismatch'],
	views: ['sketch', 'graph', 'sheet'],
	exporters: ['network_ip_plan', 'network_cabling', 'network_config', 'network_diagram'],
	init: function () { designNetworkEnsureButtons(); designNetworkSync(); },
	sync: function () { designNetworkSync(); },
	drawSketch: function (ctx, doc) { designNetworkDraw(ctx, doc); },
	clickSketch: function (p, ctx) { return designNetworkClick(p, ctx); }
});

$(document).on('click', '[data-network-tool="device"]', function () { designNetworkAddDevice(); });
$(document).on('click', '[data-network-tool="link"]', function () { designNetworkAddLink(); });
$(document).on('click', '[data-network-tool="vlan"]', function () { designNetworkAddVlan(); });
$(document).on('click', '[data-network-tool="subnet"]', function () { designNetworkAddSubnet(); });
$(document).on('click', '[data-network-tool="address"]', function () { designNetworkAddAddress(); });
$(document).on('click', '[data-network-tool="dhcp"]', function () { designNetworkAddDhcp(); });
$(document).on('click', '[data-network-tool="route"]', function () { designNetworkAddRoute(); });
$(document).on('click', '[data-network-tool="rules"]', function () { designNetworkRules(); });
$(document).on('click', '[data-network-tool="ip_plan"]', function () { designNetworkIpPlan(); });
$(document).on('click', '[data-network-tool="cabling"]', function () { designNetworkCabling(); });
$(document).on('click', '[data-network-tool="config"]', function () { designNetworkConfig(); });
$(document).on('click', '[data-network-tool="packet"]', function () { designNetworkPacket(); });
$(document).on('click', '[data-network-tool="delete"]', function () { designNetworkDelete(); });

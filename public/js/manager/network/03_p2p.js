// network/03_p2p.js - the P2P pill: this machine, the house devices, and the
// transports the peer mesh carries them over. The server answers the map from
// the chirp neighbour table, the BLE listing and the machine roster; this part
// draws it as a small SVG, blips each new verified ping and lists what arrived.

var network_p2p_last = null;
var network_p2p_selected = '';
var network_p2p_map_sig = '';
var network_p2p_svg = null;
var network_p2p_pos = {};
var network_p2p_layout = {};
var network_p2p_seen = {};
var network_p2p_recent = [];
var network_p2p_busy = false;
var network_p2p_links = [];
var network_p2p_pulses = [];
var network_p2p_pulse_running = false;
var network_p2p_hidden = null;
var network_p2p_hidden_storage = 'network_p2p_hidden';

// The transports the legend has switched off. Remembered in this browser so a
// window opened later keeps the same layer choice; an unreadable or private
// store simply starts with every layer on.
function networkP2PHiddenSet() {
	if (network_p2p_hidden) { return network_p2p_hidden; }
	network_p2p_hidden = {};
	try {
		var raw = localStorage.getItem(network_p2p_hidden_storage) || '';
		var list = raw ? JSON.parse(raw) : [];
		if (list && list.length) {
			for (var i = 0; i < list.length; i++) {
				if (list[i]) { network_p2p_hidden[String(list[i])] = true; }
			}
		}
	}
	catch (error) { network_p2p_hidden = {}; }
	return network_p2p_hidden;
}

function networkP2PTransportShown(id) {
	return !networkP2PHiddenSet()[String(id || '')];
}

function networkP2PToggleTransport(id, win) {
	id = String(id || '');
	if (!id) { return; }
	if (win !== undefined) { networkWindowBind(win); }
	var hidden = networkP2PHiddenSet();
	if (hidden[id]) { delete hidden[id]; }
	else { hidden[id] = true; }
	try { localStorage.setItem(network_p2p_hidden_storage, JSON.stringify(Object.keys(hidden))); }
	catch (error) { /* private mode */ }
	network_p2p_map_sig = '';
	network_p2p_svg = null;
	if (network_p2p_last && network_p2p_last.ok) { networkRenderP2P(network_p2p_last); }
}

function networkP2PTransportLabel(id) {
	if (id === 'ultrasonic') { return networkT('Ultrasonic'); }
	if (id === 'ble') { return networkT('Bluetooth'); }
	if (id === 'espnow') { return networkT('ESP-NOW'); }
	if (id === 'lan') { return networkT('LAN'); }
	if (id === 'vpn') { return networkT('VPN'); }
	return String(id || '');
}

function networkP2PStateLabel(state) {
	if (state === 'on') { return networkT('On'); }
	if (state === 'off') { return networkT('Off'); }
	if (state === 'planned') { return networkT('Planned'); }
	if (state === 'near') { return networkT('Near'); }
	if (state === 'relayed') { return networkT('Relayed'); }
	if (state === 'heard') { return networkT('Heard'); }
	if (state === 'seen') { return networkT('Seen'); }
	if (state === 'sent') { return networkT('Sent'); }
	if (state === 'connected') { return networkT('Connected'); }
	if (state === 'known') { return networkT('Known'); }
	return String(state || '');
}

function networkP2PPlaceLabel(place) {
	if (place === 'private') { return networkT('Private'); }
	if (place === 'dangerous') { return networkT('Dangerous'); }
	if (place === 'public') { return networkT('Public'); }
	return String(place || '');
}

function networkP2PAgo(age_ms) {
	if (!isFinite(age_ms) || age_ms < 0) { age_ms = 0; }
	if (age_ms < 1500) { return networkT('just now'); }
	var sec = Math.round(age_ms / 1000);
	if (sec < 60) { return networkT('{0}s ago', sec); }
	var min = Math.round(sec / 60);
	return networkT('{0}m ago', min);
}

function networkP2PSvgEl(name, attrs) {
	var el = document.createElementNS('http://www.w3.org/2000/svg', name);
	for (var key in attrs) {
		if (Object.prototype.hasOwnProperty.call(attrs, key)) {
			el.setAttribute(key, String(attrs[key]));
		}
	}
	return el;
}

function networkP2PBlipColour(ping) {
	if (ping.state === 'sent') { return '#7c3aed'; }
	if (ping.transport === 'ultrasonic') {
		return (ping.state === 'near' && !ping.relayed) ? '#2f8f6d' : '#c58b00';
	}
	if (ping.transport === 'ble') { return '#3b82f6'; }
	if (ping.transport === 'espnow') { return '#a33'; }
	if (ping.transport === 'lan') { return '#0ea5e9'; }
	if (ping.transport === 'vpn') { return '#8b5cf6'; }
	return '#888';
}

function networkP2PMapSignature(data, devices, links) {
	var self = data.self || {};
	var parts = [ 'self', self.name || '', self.place || '' ];
	for (var i = 0; i < devices.length; i++) {
		var d = devices[i] || {};
		parts.push('d', d.id || '', d.name || '', d.kind || '', d.online ? 1 : 0, d.place || '');
		var ts = d.transports || [];
		for (var j = 0; j < ts.length; j++) {
			var t = ts[j] || {};
			parts.push('t', t.id || '', t.state || '', t.relayed ? 1 : 0, t.ip || '');
		}
	}
	for (var k = 0; k < links.length; k++) {
		var l = links[k] || {};
		parts.push('l', l.from || 'self', l.to || '', l.transport || '', l.state || '', l.relayed ? 1 : 0);
	}
	var zones = data.zones || [];
	for (var z = 0; z < zones.length; z++) {
		var zone = zones[z] || {};
		parts.push('z', zone.id || '', zone.name || '', zone.online ? 1 : 0);
	}
	return parts.join('|');
}

function networkP2PIdHash(id) {
	var s = String(id || '');
	var h = 2166136261;
	for (var i = 0; i < s.length; i++) {
		h ^= s.charCodeAt(i);
		h = Math.imul(h, 16777619);
	}
	return h >>> 0;
}

function networkP2PStablePositions(devices, W, H) {
	var cx = W / 2, cy = H / 2;
	var layout = network_p2p_layout;
	layout['self'] = { x: cx, y: cy };
	var ids = [];
	for (var i = 0; i < devices.length; i++) {
		var id = (devices[i] || {}).id || '';
		if (id && id !== 'self') { ids.push(id); }
	}
	ids.sort();
	for (var k = 0; k < ids.length; k++) {
		var did = ids[k];
		if (layout[did]) { continue; }
		var h = networkP2PIdHash(did);
		var best = null, best_gap = -1;
		for (var attempt = 0; attempt < 64; attempt++) {
			var slot = ((h % 64) + attempt * 17) % 64;
			var angle = -Math.PI / 2 + slot * 2 * Math.PI / 64;
			var x = cx + 230 * Math.cos(angle);
			var y = cy + 125 * Math.sin(angle);
			var gap = 1e9;
			for (var key in layout) {
				if (!Object.prototype.hasOwnProperty.call(layout, key) || key === 'self') { continue; }
				var p = layout[key];
				gap = Math.min(gap, Math.hypot(p.x - x, p.y - y));
			}
			if (gap > 70) { best = { x: x, y: y }; break; }
			if (gap > best_gap) { best_gap = gap; best = { x: x, y: y }; }
		}
		layout[did] = best || { x: cx + 205, y: cy };
	}
	var view = { 'self': layout['self'] };
	for (var j = 0; j < ids.length; j++) {
		if (layout[ids[j]]) { view[ids[j]] = layout[ids[j]]; }
	}
	return view;
}

function networkP2PApplySelection(map) {
	map = (map && map.length) ? map : networkDom('#network_p2p_map');
	if (!map || !map.length) { return; }
	map.find('.network_p2p_node').each(function () {
		var node = $(this);
		var id = node.attr('data-device') || '';
		var on = !!network_p2p_selected && id === network_p2p_selected;
		node.toggleClass('is-selected', on);
		node.attr('aria-pressed', on ? 'true' : 'false');
	});
}

function networkP2PLinkStyle(link) {
	var colour = '#8a8a8a', width = 2, dash = '';
	if (link.transport === 'ultrasonic') {
		if (link.state === 'sent') { colour = '#7c3aed'; dash = '3 3'; }
		else if (link.state === 'near' && !link.relayed) { colour = '#2f8f6d'; width = 3; }
		else { colour = '#c58b00'; dash = '6 4'; }
	}
	else if (link.transport === 'ble') { colour = '#3b82f6'; dash = '2 4'; }
	else if (link.transport === 'espnow') { colour = '#a33'; dash = '8 4'; }
	else if (link.transport === 'lan') { colour = '#0ea5e9'; if (link.state !== 'connected') { dash = '10 4'; } }
	else if (link.transport === 'vpn') { colour = '#8b5cf6'; dash = '10 4'; }
	return { colour: colour, width: width, dash: dash };
}

function networkP2PRenderMap(map, data, devices, links) {
	var sig = networkP2PMapSignature(data, devices, links);
	if (sig === network_p2p_map_sig && network_p2p_svg && map.find('svg').length) {
		networkP2PApplySelection(map);
		return;
	}
	map.empty();
	network_p2p_svg = null;
	network_p2p_links = [];
	network_p2p_pulses = [];
	network_p2p_map_sig = sig;
	if (!devices.length) {
		map.append($('<div>').addClass('network_p2p_map_empty').text(networkT('No house devices found yet.')));
		return;
	}
	var W = 640, H = 360, cx = W / 2, cy = H / 2;
	var svg = networkP2PSvgEl('svg', { viewBox: '0 0 ' + W + ' ' + H, role: 'img', 'aria-label': networkT('P2P network map') });
	var pos = networkP2PStablePositions(devices, W, H);
	var linkGroups = {};
	for (var j = 0; j < links.length; j++) {
		var link = links[j] || {};
		if (!networkP2PTransportShown(link.transport)) { continue; }
		var p = pos[link.to];
		if (!p) { continue; }
		var from_id = link.from || 'self';
		if (!pos[from_id]) { continue; }
		var ga = from_id < link.to ? from_id : link.to;
		var gb = from_id < link.to ? link.to : from_id;
		var gkey = ga + '|' + gb;
		if (!linkGroups[gkey]) { linkGroups[gkey] = []; }
		linkGroups[gkey].push({ link: link, from: from_id, to: link.to });
	}
	var transportRank = { ultrasonic: 0, lan: 1, vpn: 2, ble: 3, espnow: 4 };
	var spacing = 7;
	for (var gkey in linkGroups) {
		if (!Object.prototype.hasOwnProperty.call(linkGroups, gkey)) { continue; }
		var group = linkGroups[gkey];
		group.sort(function (a, b) {
			var ar = transportRank[a.link.transport] !== undefined ? transportRank[a.link.transport] : 9;
			var br = transportRank[b.link.transport] !== undefined ? transportRank[b.link.transport] : 9;
			if (ar !== br) { return ar - br; }
			if (a.from !== b.from) { return a.from < b.from ? -1 : 1; }
			var as = String(a.link.state || ''), bs = String(b.link.state || '');
			return as < bs ? -1 : (as > bs ? 1 : 0);
		});
		var gparts = gkey.split('|');
		var pa = pos[gparts[0]] || pos['self'] || { x: cx, y: cy };
		var pb = pos[gparts[1]] || pos['self'] || { x: cx, y: cy };
		var dx = pb.x - pa.x, dy = pb.y - pa.y;
		var len = Math.hypot(dx, dy) || 1;
		var nx = -dy / len, ny = dx / len;
		for (var gi = 0; gi < group.length; gi++) {
			var item = group[gi];
			var offset = (gi - (group.length - 1) / 2) * spacing;
			var fp = pos[item.from] || pos['self'] || { x: cx, y: cy };
			var tp = pos[item.to] || pos['self'] || { x: cx, y: cy };
			var x1 = fp.x + nx * offset, y1 = fp.y + ny * offset;
			var x2 = tp.x + nx * offset, y2 = tp.y + ny * offset;
			var style = networkP2PLinkStyle(item.link);
			var line = networkP2PSvgEl('line', { x1: x1, y1: y1, x2: x2, y2: y2 });
			line.setAttribute('stroke', style.colour);
			line.setAttribute('stroke-width', String(style.width));
			if (style.dash) { line.setAttribute('stroke-dasharray', style.dash); }
			line.setAttribute('opacity', '0.75');
			line.setAttribute('class', 'network_p2p_link');
			line.setAttribute('data-transport', String(item.link.transport || ''));
			svg.appendChild(line);
			network_p2p_links.push({
				from: item.from, to: item.to,
				transport: item.link.transport || '',
				state: item.link.state || '',
				colour: style.colour,
				x1: x1, y1: y1, x2: x2, y2: y2,
			});
		}
	}
	var self = data.self || {};
	var centre = networkP2PSvgEl('circle', {
		cx: cx, cy: cy, r: 22, fill: '#4b6b8a', stroke: '#ffffff', 'stroke-width': 2,
		'class': 'network_p2p_node', 'data-device': 'self', tabindex: '0', role: 'button',
		'aria-label': self.name || networkT('This machine'),
	});
	var centre_title = networkP2PSvgEl('title', {});
	centre_title.textContent = self.name || networkT('This machine');
	centre.appendChild(centre_title);
	svg.appendChild(centre);
	var centre_label = networkP2PSvgEl('text', { x: cx, y: cy + 38, 'text-anchor': 'middle', 'class': 'network_p2p_node_label' });
	centre_label.textContent = (self.name || networkT('This machine'))
		+ (self.place ? ' \u00b7 ' + networkP2PPlaceLabel(self.place) : '');
	svg.appendChild(centre_label);
	for (var k = 0; k < devices.length; k++) {
		var dev = devices[k] || {};
		var dp = pos[dev.id];
		if (!dp) { continue; }
		var near = false, ble = false;
		for (var t = 0; t < (dev.transports || []).length; t++) {
			var tr = dev.transports[t] || {};
			if (networkP2PTransportShown('ultrasonic') && tr.id === 'ultrasonic' && tr.state === 'near') { near = true; }
			if (networkP2PTransportShown('ble') && tr.id === 'ble') { ble = true; }
		}
		var fill = near ? '#2f8f6d' : (ble ? '#3b82f6' : (dev.online ? '#6b7b8c' : '#4a4a4a'));
		var node = networkP2PSvgEl('circle', {
			cx: dp.x, cy: dp.y, r: 15, fill: fill, stroke: dev.online ? '#ffffff' : '#999999', 'stroke-width': 2,
			'class': 'network_p2p_node', 'data-device': dev.id || '', tabindex: '0', role: 'button',
			'aria-label': dev.name || dev.id || '',
		});
		var title = networkP2PSvgEl('title', {});
		title.textContent = dev.name || dev.id || '';
		node.appendChild(title);
		svg.appendChild(node);
		var label = networkP2PSvgEl('text', { x: dp.x, y: dp.y + 31, 'text-anchor': 'middle', 'class': 'network_p2p_node_label' });
		label.textContent = String(dev.name || dev.id || '').slice(0, 20);
		svg.appendChild(label);
		if (dev.place) {
			var sub = networkP2PSvgEl('text', { x: dp.x, y: dp.y + 43, 'text-anchor': 'middle', 'class': 'network_p2p_node_sub' });
			sub.textContent = networkP2PPlaceLabel(dev.place);
			svg.appendChild(sub);
		}
	}
	var holder = document.createElement('div');
	holder.appendChild(svg);
	map.append(holder);
	network_p2p_pos = pos;
	network_p2p_svg = svg;
	networkP2PApplySelection(map);
}

function networkP2PCallout(svg, pos, ping, W, H) {
	var text = (ping.name || networkT('Device')) + ' \u00b7 '
		+ networkP2PTransportLabel(ping.transport) + ' ' + networkP2PStateLabel(ping.state)
		+ (ping.place ? ' \u00b7 ' + networkP2PPlaceLabel(ping.place) : '')
		+ (Number(ping.distance_m) > 0 ? ' \u00b7 ' + networkT('~{0} m', Number(ping.distance_m).toFixed(1)) : '')
		+ (ping.rssi !== undefined && ping.rssi !== null && ping.rssi !== '' ? ' \u00b7 ' + String(ping.rssi) + ' dBm' : '')
		+ (ping.reporter_name ? ' \u00b7 ' + networkT('via {0}', ping.reporter_name) : '');
	var width = Math.min(260, Math.max(96, Math.round(text.length * 6.2 + 16)));
	var bx = pos.x + 20;
	if (bx + width > W - 8) { bx = pos.x - width - 20; }
	if (bx < 8) { bx = 8; }
	var by = pos.y - 34;
	if (by < 8) { by = pos.y + 20; }
	var group = networkP2PSvgEl('g', { 'class': 'network_p2p_callout', transform: 'translate(' + bx + ',' + by + ')' });
	group.appendChild(networkP2PSvgEl('rect', { x: 0, y: 0, width: width, height: 20, rx: 6, ry: 6, fill: '#111111', 'fill-opacity': '0.82' }));
	var label = networkP2PSvgEl('text', { x: 8, y: 14, fill: '#ffffff', 'font-size': '10', 'font-family': 'sans-serif' });
	label.textContent = text;
	group.appendChild(label);
	svg.appendChild(group);
	setTimeout(function () {
		if (group.parentNode) { group.parentNode.removeChild(group); }
	}, 2700);
}

function networkP2PBlip(ping) {
	var svg = network_p2p_svg;
	var pos = network_p2p_pos[ping.device];
	if (!svg || !pos) { return; }
	var ring = networkP2PSvgEl('circle', {
		cx: pos.x, cy: pos.y, r: 10, fill: 'none',
		stroke: networkP2PBlipColour(ping), 'stroke-width': 3,
		'class': 'network_p2p_blip',
	});
	svg.appendChild(ring);
	setTimeout(function () {
		if (ring.parentNode) { ring.parentNode.removeChild(ring); }
	}, 1400);
	networkP2PCallout(svg, pos, ping, 640, 360);
}

function networkP2PPulseMatches(ping) {
	var transport = ping.transport || '';
	var device = ping.device || '';
	var reporter = ping.reporter || 'self';
	var exact = [], loose = [];
	for (var i = 0; i < network_p2p_links.length; i++) {
		var entry = network_p2p_links[i] || {};
		if ((entry.transport || '') !== transport) { continue; }
		if (device === 'self' && !ping.reporter && transport === 'ultrasonic') {
			if (entry.from === 'self') { exact.push(entry); }
			continue;
		}
		if (entry.from === reporter && entry.to === device) { exact.push(entry); }
		else if (entry.to === device || entry.from === device) { loose.push(entry); }
	}
	if (exact.length) { return exact; }
	return loose.slice(0, 1);
}

function networkP2PPulseTick(ts) {
	var now = (typeof ts === 'number' && ts > 0) ? ts
		: ((window.performance && window.performance.now) ? window.performance.now() : Date.now());
	var keep = [], any = false;
	for (var i = 0; i < network_p2p_pulses.length; i++) {
		var pulse = network_p2p_pulses[i];
		if (!pulse.start) { pulse.start = now; }
		var t = (now - pulse.start) / pulse.duration;
		if (t < 0) { t = 0; }
		if (t >= 1) {
			if (pulse.dot && pulse.dot.parentNode) { pulse.dot.parentNode.removeChild(pulse.dot); }
			continue;
		}
		var ease = 1 - (1 - t) * (1 - t);
		pulse.dot.setAttribute('cx', String(pulse.x1 + (pulse.x2 - pulse.x1) * ease));
		pulse.dot.setAttribute('cy', String(pulse.y1 + (pulse.y2 - pulse.y1) * ease));
		pulse.dot.setAttribute('opacity', String(1 - 0.65 * t));
		keep.push(pulse);
		any = true;
	}
	network_p2p_pulses = keep;
	if (any && window.requestAnimationFrame) {
		window.requestAnimationFrame(networkP2PPulseTick);
	}
	else if (any) {
		setTimeout(function () { networkP2PPulseTick(); }, 16);
	}
	else { network_p2p_pulse_running = false; }
}

function networkP2PStartPulse(x1, y1, x2, y2, colour) {
	if (!network_p2p_svg) { return; }
	var dot = networkP2PSvgEl('circle', {
		cx: x1, cy: y1, r: 4.5, fill: colour || '#f0b429',
		stroke: '#ffffff', 'stroke-width': 1,
		'class': 'network_p2p_pulse',
	});
	network_p2p_svg.appendChild(dot);
	network_p2p_pulses.push({ dot: dot, x1: x1, y1: y1, x2: x2, y2: y2, start: 0, duration: 900 });
	if (!network_p2p_pulse_running) {
		network_p2p_pulse_running = true;
		if (window.requestAnimationFrame) { window.requestAnimationFrame(networkP2PPulseTick); }
		else { networkP2PPulseTick(); }
	}
}

function networkP2PPulse(ping) {
	if (!network_p2p_svg) { return; }
	var entries = networkP2PPulseMatches(ping);
	var forward = ping.state === 'sent';
	for (var i = 0; i < entries.length; i++) {
		var entry = entries[i];
		networkP2PStartPulse(
			forward ? entry.x1 : entry.x2,
			forward ? entry.y1 : entry.y2,
			forward ? entry.x2 : entry.x1,
			forward ? entry.y2 : entry.y1,
			entry.colour
		);
	}
}

function networkP2PProcessPings(data) {
	var pings = data.pings || [];
	var gen = Number(data.generated_at) || Date.now();
	var count = 0;
	for (var i = 0; i < pings.length; i++) {
		var ping = pings[i] || {};
		if (!ping.id || network_p2p_seen[ping.id]) { continue; }
		network_p2p_seen[ping.id] = gen;
		network_p2p_recent.unshift(ping);
		if (network_p2p_recent.length > 12) { network_p2p_recent.length = 12; }
		var age = gen - Number(ping.at || 0);
		if (age >= -2000 && age <= 20000 && networkP2PTransportShown(ping.transport)) {
			networkP2PBlip(ping);
			networkP2PPulse(ping);
		}
		count++;
	}
	if (count && Object.keys(network_p2p_seen).length > 400) {
		for (var id in network_p2p_seen) {
			if (Object.prototype.hasOwnProperty.call(network_p2p_seen, id) && gen - network_p2p_seen[id] > 300000) {
				delete network_p2p_seen[id];
			}
		}
	}
}

function networkP2PRenderPingList(box, data) {
	box.empty();
	var gen = Number(data.generated_at) || 0;
	if (!network_p2p_recent.length) {
		box.append($('<div>').addClass('network_empty').text(
			networkT('No pings yet. Chirps and Bluetooth sightings appear here as they arrive.')));
		return;
	}
	for (var i = 0; i < network_p2p_recent.length; i++) {
		var ping = network_p2p_recent[i] || {};
		var row = $('<div>').addClass('network_p2p_ping');
		row.append($('<span>').addClass('network_p2p_ping_time')
			.text(networkP2PAgo(gen - Number(ping.at || 0))));
		row.append($('<span>').addClass('network_p2p_device_name').text(ping.name || ping.device || networkT('Device')));
		row.append($('<span>').addClass('network_pill').text(
			networkP2PTransportLabel(ping.transport) + ': ' + networkP2PStateLabel(ping.state)));
		if (ping.place) { row.append($('<span>').addClass('network_pill').text(networkP2PPlaceLabel(ping.place))); }
		if (ping.reporter_name) { row.append($('<span>').addClass('network_pill').text(networkT('via {0}', ping.reporter_name))); }
		if (ping.relayed) { row.append($('<span>').addClass('network_pill').text(networkT('Relayed'))); }
		else if (ping.transport === 'ultrasonic' && ping.state !== 'sent') { row.append($('<span>').addClass('network_pill network_up').text(networkT('Direct'))); }
		if (Number(ping.quality) > 0) {
			row.append($('<span>').addClass('network_status').text(networkT('quality {0}', Number(ping.quality).toFixed(1))));
		}
		if (Number(ping.distance_m) > 0) {
			row.append($('<span>').addClass('network_status').text(networkT('~{0} m', Number(ping.distance_m).toFixed(1))));
		}
		if (ping.rssi !== undefined && ping.rssi !== null && ping.rssi !== '') {
			row.append($('<span>').addClass('network_status').text(String(ping.rssi) + ' dBm'));
		}
		var roles = ping.roles || [];
		if (roles.length) { row.append($('<span>').addClass('network_status').text(roles.join(', '))); }
		box.append(row);
	}
}

function networkP2PRenderDevices(list, devices) {
	list.empty();
	if (!devices.length) {
		list.append($('<div>').addClass('network_empty').text(networkT('No house devices found yet.')));
		return;
	}
	for (var i = 0; i < devices.length; i++) {
		var d = devices[i] || {};
		var row = $('<div>').addClass('network_p2p_device');
		if (d.id) {
			row.attr('data-device', d.id).attr('tabindex', '0').attr('role', 'button');
			if (network_p2p_selected === d.id) { row.addClass('is-selected'); }
		}
		row.append($('<span>').addClass('network_p2p_device_name').text(d.name || d.id || ''));
		row.append($('<span>').addClass('network_pill').text(networkT(d.kind || 'device')));
		if (d.place) { row.append($('<span>').addClass('network_pill').text(networkP2PPlaceLabel(d.place))); }
		row.append($('<span>').addClass('network_pill ' + (d.online ? 'network_up' : 'network_down'))
			.text(d.online ? networkT('Online') : networkT('Offline')));
		var roles = [];
		$.each(d.transports || [], function (j, t) {
			t = t || {};
			var label = networkP2PTransportLabel(t.id) + ': ' + networkP2PStateLabel(t.state);
			if (t.from && t.from !== 'self' && t.reporter) { label += ' ' + networkT('via {0}', t.reporter); }
			row.append($('<span>').addClass('network_pill').text(label));
			if (Number(t.distance_m) > 0) {
				row.append($('<span>').addClass('network_status').text(networkT('~{0} m', Number(t.distance_m).toFixed(1))));
			}
			$.each(t.role_names || [], function (k, role) {
				if (role && roles.indexOf(role) < 0) { roles.push(role); }
			});
		});
		if (roles.length) { row.append($('<span>').addClass('network_status').text(roles.join(', '))); }
		list.append(row);
	}
}

function networkP2PDetailEntity(data, id) {
	if (!data) { return null; }
	if (id === 'self') {
		return $.extend({}, data.self || {}, { id: 'self' });
	}
	var devices = data.devices || [];
	for (var i = 0; i < devices.length; i++) {
		var d = devices[i] || {};
		if (d.id === id) { return d; }
	}
	return null;
}

function networkP2PDetailRoles(entity) {
	var roles = [];
	var add = function (role) {
		if (role && roles.indexOf(role) < 0) { roles.push(role); }
	};
	$.each(entity.roles || [], function (i, role) { add(role); });
	$.each(entity.transports || [], function (i, t) {
		$.each((t || {}).role_names || [], function (j, role) { add(role); });
	});
	return roles;
}

function networkP2PDetailLine(panel, label, value) {
	if (value === undefined || value === null || value === '') { return; }
	var row = $('<div>').addClass('network_p2p_detail_row');
	row.append($('<span>').addClass('network_p2p_detail_k').text(label));
	row.append($('<span>').addClass('network_p2p_detail_v').text(String(value)));
	panel.append(row);
}

function networkP2PDetailTransportText(t) {
	var text = networkP2PTransportLabel(t.id) + ': ' + networkP2PStateLabel(t.state);
	if ((t.id === 'lan' || t.id === 'vpn') && t.ip) { text += ' \u00b7 ' + t.ip; }
	if (t.from && t.from !== 'self') { text += ' \u00b7 ' + networkT('via {0}', t.reporter || t.from); }
	if (t.place) { text += ' \u00b7 ' + networkP2PPlaceLabel(t.place); }
	if (t.relayed) { text += ' \u00b7 ' + networkT('Relayed'); }
	else if (t.id === 'ultrasonic' && t.state !== 'sent') { text += ' \u00b7 ' + networkT('Direct'); }
	if (Number(t.quality) > 0) { text += ' \u00b7 ' + networkT('quality {0}', Number(t.quality).toFixed(1)); }
	if (t.seen) { text += ' \u00b7 ' + t.seen; }
	return text;
}

function networkP2PDetailRenderPings(panel, data, id) {
	var pings = data.pings || [];
	var rows = [];
	for (var i = 0; i < pings.length && rows.length < 5; i++) {
		var ping = pings[i] || {};
		if ((ping.device || '') === id) { rows.push(ping); }
	}
	if (!rows.length) {
		for (var j = 0; j < network_p2p_recent.length && rows.length < 5; j++) {
			var recent = network_p2p_recent[j] || {};
			if ((recent.device || '') === id) { rows.push(recent); }
		}
	}
	var heading = $('<div>').addClass('network_p2p_detail_row');
	heading.append($('<span>').addClass('network_p2p_detail_k').text(networkT('Recent pings')));
	if (!rows.length) {
		heading.append($('<span>').addClass('network_status').text(networkT('None yet.')));
		panel.append(heading);
		return;
	}
	panel.append(heading);
	var list = $('<div>').addClass('network_p2p_detail_list');
	var gen = Number(data.generated_at) || 0;
	for (var k = 0; k < rows.length; k++) {
		var ping = rows[k] || {};
		var row = $('<div>').addClass('network_p2p_ping');
		row.append($('<span>').addClass('network_p2p_ping_time')
			.text(networkP2PAgo(gen - Number(ping.at || 0))));
		row.append($('<span>').addClass('network_pill').text(
			networkP2PTransportLabel(ping.transport) + ': ' + networkP2PStateLabel(ping.state)));
		if (ping.place) { row.append($('<span>').addClass('network_pill').text(networkP2PPlaceLabel(ping.place))); }
		if (ping.reporter_name) { row.append($('<span>').addClass('network_pill').text(networkT('via {0}', ping.reporter_name))); }
		if (ping.relayed) { row.append($('<span>').addClass('network_pill').text(networkT('Relayed'))); }
		if (Number(ping.quality) > 0) {
			row.append($('<span>').addClass('network_status').text(networkT('quality {0}', Number(ping.quality).toFixed(1))));
		}
		if (Number(ping.distance_m) > 0) {
			row.append($('<span>').addClass('network_status').text(networkT('~{0} m', Number(ping.distance_m).toFixed(1))));
		}
		if (ping.rssi !== undefined && ping.rssi !== null && ping.rssi !== '') {
			row.append($('<span>').addClass('network_status').text(String(ping.rssi) + ' dBm'));
		}
		list.append(row);
	}
	panel.append(list);
}

function networkP2PRenderDetail(data) {
	var panel = networkDom('#network_p2p_detail');
	if (!panel.length) { return; }
	var id = network_p2p_selected;
	if (!id || !data || !data.ok) {
		panel.prop('hidden', true).empty();
		return;
	}
	var entity = networkP2PDetailEntity(data, id);
	if (!entity) {
		panel.prop('hidden', true).empty();
		return;
	}
	panel.empty().prop('hidden', false);
	var head = $('<div>').addClass('network_p2p_detail_head');
	head.append($('<span>').addClass('network_p2p_detail_name').text(entity.name || entity.id || id));
	head.append($('<button type="button">').addClass('network_button network_p2p_detail_close')
		.attr('aria-label', networkT('Close')).attr('title', networkT('Close')).text(networkT('Close')));
	panel.append(head);

	if (entity.kind) { networkP2PDetailLine(panel, networkT('Kind'), networkT(entity.kind)); }
	var state = $('<div>').addClass('network_p2p_detail_row');
	state.append($('<span>').addClass('network_p2p_detail_k').text(networkT('State')));
	state.append($('<span>').addClass('network_pill ' + (entity.online ? 'network_up' : 'network_down'))
		.text(entity.online ? networkT('Online') : networkT('Offline')));
	panel.append(state);
	if (entity.place) {
		var placeText = networkP2PPlaceLabel(entity.place);
		if (Number(entity.place_rating) > 0) { placeText += ' (' + Number(entity.place_rating) + ')'; }
		networkP2PDetailLine(panel, networkT('Place'), placeText);
	}
	else if (Number(entity.place_rating) > 0) {
		networkP2PDetailLine(panel, networkT('Place'), String(Number(entity.place_rating)));
	}
	var roles = networkP2PDetailRoles(entity);
	if (roles.length) { networkP2PDetailLine(panel, networkT('Roles'), roles.join(', ')); }
	if (entity.signatorial) { networkP2PDetailLine(panel, networkT('Signatorial'), entity.signatorial); }
	if (Number(entity.origin) > 0) {
		networkP2PDetailLine(panel, networkT('Origin'), '0x' + Number(entity.origin).toString(16).toUpperCase());
	}

	var transports = entity.transports || [];
	var tHeading = $('<div>').addClass('network_p2p_detail_row');
	tHeading.append($('<span>').addClass('network_p2p_detail_k').text(networkT('Transports')));
	if (!transports.length) {
		tHeading.append($('<span>').addClass('network_status').text(networkT('None')));
	}
	panel.append(tHeading);
	if (transports.length) {
		var tList = $('<div>').addClass('network_p2p_detail_list');
		for (var i = 0; i < transports.length; i++) {
			var tr = transports[i] || {};
			var trow = $('<div>').addClass('network_p2p_detail_row');
			trow.append($('<span>').addClass('network_pill').text(networkP2PDetailTransportText(tr)));
			if (Number(tr.distance_m) > 0) {
				trow.append($('<span>').addClass('network_status').text(networkT('~{0} m', Number(tr.distance_m).toFixed(1))));
			}
			if (tr.rssi !== undefined && tr.rssi !== null && tr.rssi !== '') {
				trow.append($('<span>').addClass('network_status').text(String(tr.rssi) + ' dBm'));
			}
			tList.append(trow);
		}
		panel.append(tList);
	}

	var zones = data.zones || [];
	var report = [];
	for (var z = 0; z < zones.length; z++) {
		var zone = zones[z] || {};
		var here = (id === 'self' && zone.id === 'self') || (zone.devices || []).indexOf(id) >= 0;
		if (!here) { continue; }
		var zname = zone.name || zone.id || '';
		if (zname && report.indexOf(zname) < 0) { report.push(zname); }
	}
	if (report.length) { networkP2PDetailLine(panel, networkT('Reported by'), report.join(', ')); }

	networkP2PDetailRenderPings(panel, data, id);
}

function networkP2PSelect(id, win) {
	if (win !== undefined) { networkWindowBind(win); }
	network_p2p_selected = String(id || '');
	networkP2PApplySelection();
	networkP2PRenderDetail(network_p2p_last);
}

function networkP2PCloseDetail(win) {
	if (win !== undefined) { networkWindowBind(win); }
	network_p2p_selected = '';
	networkP2PApplySelection();
	networkP2PRenderDetail(network_p2p_last);
}

function networkRenderP2P(data) {
	data = data || {};
	var status = networkDom('#network_p2p_status');
	var legend = networkDom('#network_p2p_legend').empty();
	var map = networkDom('#network_p2p_map');
	var pings = networkDom('#network_p2p_pings');
	var list = networkDom('#network_p2p_devices');
	if (!data.ok) {
		status.text(data.error || networkT('The P2P map could not be read.'));
		map.empty().append($('<div>').addClass('network_p2p_map_empty').text(data.error || networkT('The P2P map could not be read.')));
		pings.empty();
		list.empty();
		networkP2PRenderDetail(data);
		network_p2p_map_sig = '';
		network_p2p_svg = null;
		return;
	}
	network_p2p_last = data;
	networkP2PRenderDetail(data);
	var self = data.self || {};
	var stamp = data.generated_at ? new Date(Number(data.generated_at)).toLocaleTimeString() : '';
	status.text(stamp + (self.place ? ' \u00b7 ' + networkT('This machine') + ': ' + networkP2PPlaceLabel(self.place) : ''));
	if (self.place) {
		legend.append($('<span>').addClass('network_p2p_legend_item')
			.text(networkT('Place') + ': ' + networkP2PPlaceLabel(self.place)));
	}
	var zones = data.zones || [];
	if (zones.length) {
		legend.append($('<span>').addClass('network_p2p_legend_item')
			.attr('data-state', 'on')
			.text(networkT('Zones') + ': ' + zones.length));
	}
	$.each(data.transports || [], function (i, t) {
		t = t || {};
		var shown = networkP2PTransportShown(t.id);
		var item = $('<button type="button">').addClass('network_p2p_legend_item')
			.attr('data-transport', t.id || '')
			.attr('data-state', t.state || '')
			.attr('aria-pressed', shown ? 'true' : 'false')
			.attr('title', networkT('Show or hide these links'))
			.toggleClass('is-off', !shown);
		item.append($('<span>').addClass('network_p2p_swatch')
			.attr('data-transport', t.id || '').attr('data-state', t.state || ''));
		var text = networkP2PTransportLabel(t.id) + ' \u2014 ' + networkP2PStateLabel(t.state);
		if (t.id === 'ultrasonic' || t.id === 'ble' || t.id === 'lan' || t.id === 'vpn') { text += ' (' + (Number(t.peers) || 0) + ')'; }
		item.append(document.createTextNode(text));
		legend.append(item);
	});
	var devices = data.devices || [];
	var links = data.links || [];
	networkP2PRenderMap(map, data, devices, links);
	networkP2PProcessPings(data);
	networkP2PRenderPingList(pings, data);
	networkP2PRenderDevices(list, devices);
}

function networkP2PRefresh() {
	if (!networkDom('#network_panel_p2p').length) { return; }
	if (network_p2p_busy) { return; }
	network_p2p_busy = true;
	networkGet('p2p', {}, function (data) {
		network_p2p_busy = false;
		if (!networkDom('#network_panel_p2p').length) { return; }
		networkRenderP2P(data);
	});
}

function networkP2PMaybeRefresh() {
	if (typeof document !== 'undefined' && document.hidden) { return; }
	if (!networkDom('#network_panel_p2p').length) { return; }
	if (networkDom('#network_panel_p2p').prop('hidden')) { return; }
	networkP2PRefresh();
}

$(document).on('click', '#network_p2p_refresh', function () {
	networkP2PRefresh();
});

$(document).on('click', '.network_p2p_legend_item[data-transport]', function (e) {
	e.preventDefault();
	networkP2PToggleTransport($(this).attr('data-transport') || '', networkWind(this));
});

$(document).on('click', '#network_p2p_map .network_p2p_node', function (e) {
	e.preventDefault();
	var id = $(this).attr('data-device') || '';
	if (id) { networkP2PSelect(id, networkWind(this)); }
});

$(document).on('keydown', '#network_p2p_map .network_p2p_node', function (e) {
	if (e.key === 'Enter' || e.key === ' ' || e.key === 'Spacebar') {
		e.preventDefault();
		var id = $(this).attr('data-device') || '';
		if (id) { networkP2PSelect(id, networkWind(this)); }
	}
});

$(document).on('click', '.network_p2p_device[data-device]', function (e) {
	e.preventDefault();
	var id = $(this).attr('data-device') || '';
	if (id) { networkP2PSelect(id, networkWind(this)); }
});

$(document).on('keydown', '.network_p2p_device[data-device]', function (e) {
	if (e.key === 'Enter' || e.key === ' ' || e.key === 'Spacebar') {
		e.preventDefault();
		var id = $(this).attr('data-device') || '';
		if (id) { networkP2PSelect(id, networkWind(this)); }
	}
});

$(document).on('click', '.network_p2p_detail_close', function (e) {
	e.preventDefault();
	networkP2PCloseDetail(networkWind(this));
});

$(document).on('keydown', function (e) {
	if (!(e.key === 'Escape' || e.key === 'Esc' || e.keyCode === 27)) { return; }
	if (!network_p2p_selected) { return; }
	var win = networkWind(e.target);
	var panel = win.length ? networkPick(win, '#network_p2p_detail') : networkDom('#network_p2p_detail');
	if (panel.length && !panel.prop('hidden')) { networkP2PCloseDetail(win); }
});

$(document).on('click', '#network_refresh', function () {
	networkP2PMaybeRefresh();
});

setInterval(function () {
	networkP2PMaybeRefresh();
}, 2500);

$(document).on('change', '.chirp_setting', function () {
	var input = $(this);
	var setting = input.attr('setting') || '';
	if (!setting) { return; }
	if (typeof settingSetter !== 'function') { return; }
	settingSetter({
		app: input.attr('app') || '__president',
		setting: setting,
		device: input.attr('device') || '',
		value: input.prop('checked') ? 'on' : 'off'
	});
});

if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('visibilitychange', function () {
		if (!document.hidden) { networkP2PMaybeRefresh(); }
	});
}

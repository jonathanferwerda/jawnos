// network/03_p2p.js - the P2P pill: this machine, the house devices, and the
// transports the peer mesh carries them over. The server answers the map from
// the chirp neighbour table, the BLE listing and the machine roster; this part
// draws it as a small SVG and lists each device's links below it.

var network_p2p_last = null;

function networkP2PTransportLabel(id) {
	if (id === 'ultrasonic') { return networkT('Ultrasonic'); }
	if (id === 'ble') { return networkT('Bluetooth'); }
	if (id === 'espnow') { return networkT('ESP-NOW'); }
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
	return String(state || '');
}

function networkP2PPlaceLabel(place) {
	if (place === 'private') { return networkT('Private'); }
	if (place === 'dangerous') { return networkT('Dangerous'); }
	if (place === 'public') { return networkT('Public'); }
	return String(place || '');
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

function networkP2PRenderMap(map, data, devices, links) {
	map.empty();
	if (!devices.length) {
		map.append($('<div>').addClass('network_p2p_map_empty').text(networkT('No house devices found yet.')));
		return;
	}
	var W = 640, H = 360, cx = W / 2, cy = H / 2;
	var svg = networkP2PSvgEl('svg', { viewBox: '0 0 ' + W + ' ' + H, role: 'img', 'aria-label': networkT('P2P network map') });
	var pos = {};
	for (var i = 0; i < devices.length; i++) {
		var d = devices[i] || {};
		var x, y;
		if (devices.length === 1) {
			x = cx + 205;
			y = cy;
		}
		else {
			var angle = -Math.PI / 2 + (i * 2 * Math.PI / devices.length);
			x = cx + 230 * Math.cos(angle);
			y = cy + 125 * Math.sin(angle);
		}
		pos[d.id] = { x: x, y: y };
	}
	for (var j = 0; j < links.length; j++) {
		var link = links[j] || {};
		var p = pos[link.to];
		if (!p) { continue; }
		var line = networkP2PSvgEl('line', { x1: cx, y1: cy, x2: p.x, y2: p.y });
		var colour = '#8a8a8a', width = 2, dash = '';
		if (link.transport === 'ultrasonic') {
			if (link.state === 'near' && !link.relayed) { colour = '#2f8f6d'; width = 3; }
			else { colour = '#c58b00'; dash = '6 4'; }
		}
		else if (link.transport === 'ble') { colour = '#3b82f6'; dash = '2 4'; }
		else if (link.transport === 'espnow') { colour = '#a33'; dash = '8 4'; }
		line.setAttribute('stroke', colour);
		line.setAttribute('stroke-width', String(width));
		if (dash) { line.setAttribute('stroke-dasharray', dash); }
		line.setAttribute('opacity', '0.75');
		svg.appendChild(line);
	}
	var self = data.self || {};
	var centre = networkP2PSvgEl('circle', { cx: cx, cy: cy, r: 22, fill: '#4b6b8a', stroke: '#ffffff', 'stroke-width': 2 });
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
			if (tr.id === 'ultrasonic' && tr.state === 'near') { near = true; }
			if (tr.id === 'ble') { ble = true; }
		}
		var fill = near ? '#2f8f6d' : (ble ? '#3b82f6' : (dev.online ? '#6b7b8c' : '#4a4a4a'));
		var node = networkP2PSvgEl('circle', { cx: dp.x, cy: dp.y, r: 15, fill: fill, stroke: dev.online ? '#ffffff' : '#999999', 'stroke-width': 2 });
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
		row.append($('<span>').addClass('network_p2p_device_name').text(d.name || d.id || ''));
		row.append($('<span>').addClass('network_pill').text(networkT(d.kind || 'device')));
		if (d.place) { row.append($('<span>').addClass('network_pill').text(networkP2PPlaceLabel(d.place))); }
		row.append($('<span>').addClass('network_pill ' + (d.online ? 'network_up' : 'network_down'))
			.text(d.online ? networkT('Online') : networkT('Offline')));
		var roles = [];
		$.each(d.transports || [], function (j, t) {
			t = t || {};
			row.append($('<span>').addClass('network_pill')
				.text(networkP2PTransportLabel(t.id) + ': ' + networkP2PStateLabel(t.state)));
			$.each(t.role_names || [], function (k, role) {
				if (role && roles.indexOf(role) < 0) { roles.push(role); }
			});
		});
		if (roles.length) { row.append($('<span>').addClass('network_status').text(roles.join(', '))); }
		list.append(row);
	}
}

function networkRenderP2P(data) {
	data = data || {};
	var status = networkDom('#network_p2p_status');
	var legend = networkDom('#network_p2p_legend').empty();
	var map = networkDom('#network_p2p_map');
	var list = networkDom('#network_p2p_devices');
	if (!data.ok) {
		status.text(data.error || networkT('The P2P map could not be read.'));
		map.empty().append($('<div>').addClass('network_p2p_map_empty').text(data.error || networkT('The P2P map could not be read.')));
		list.empty();
		return;
	}
	network_p2p_last = data;
	var self = data.self || {};
	var stamp = data.generated_at ? new Date(Number(data.generated_at)).toLocaleTimeString() : '';
	status.text(stamp + (self.place ? ' \u00b7 ' + networkT('This machine') + ': ' + networkP2PPlaceLabel(self.place) : ''));
	if (self.place) {
		legend.append($('<span>').addClass('network_p2p_legend_item')
			.text(networkT('Place') + ': ' + networkP2PPlaceLabel(self.place)));
	}
	$.each(data.transports || [], function (i, t) {
		t = t || {};
		var item = $('<span>').addClass('network_p2p_legend_item').attr('data-state', t.state || '');
		item.append($('<span>').addClass('network_p2p_swatch')
			.attr('data-transport', t.id || '').attr('data-state', t.state || ''));
		var text = networkP2PTransportLabel(t.id) + ' \u2014 ' + networkP2PStateLabel(t.state);
		if (t.id === 'ultrasonic' || t.id === 'ble') { text += ' (' + (Number(t.peers) || 0) + ')'; }
		item.append(document.createTextNode(text));
		legend.append(item);
	});
	var devices = data.devices || [];
	var links = data.links || [];
	networkP2PRenderMap(map, data, devices, links);
	networkP2PRenderDevices(list, devices);
}

function networkP2PRefresh() {
	if (!networkDom('#network_panel_p2p').length) { return; }
	networkGet('p2p', {}, function (data) {
		if (!networkDom('#network_panel_p2p').length) { return; }
		networkRenderP2P(data);
	});
}

function networkP2PMaybeRefresh() {
	if (!networkDom('#network_panel_p2p').length) { return; }
	if (networkDom('#network_panel_p2p').prop('hidden')) { return; }
	networkP2PRefresh();
}

$(document).on('click', '#network_p2p_refresh', function () {
	networkP2PRefresh();
});

setInterval(function () {
	networkP2PMaybeRefresh();
}, 15000);

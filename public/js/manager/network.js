/* [[js-split]]
   network.js is part 1. The rest live in network/ in name order:
     01_wifi_vpn_android.js - Wi-Fi connect and forget, VPN controls, Android actions and the poll
     02_tabs_bluetooth_remote.js - the tabs, their remembered choice, and the Bluetooth lists and actions
     03_p2p.js - the P2P pill: the device map, ultrasonic, BLE and the planned ESP-NOW transport
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// network.js - the Network app: interfaces, Wi-Fi, VPN, the mesh and the phone.
//
// The server does the Linux work through scripts/jawnos_network.pl; this file
// reads its JSON. When the Android app exposes window.JawnNetwork, the Android
// section calls it directly and the Linux paths stay untouched.

// One window per copy. A Network desk may hold several Network windows; each
// owns its view state (the active tab, its scroll place, its polling clock and
// its rendered lists), keyed by the `.wind` id. Shared truth stays shared: the
// status reading, the Wi-Fi scan and its cache (the taskbar keeps one), the
// public relay and the remote roster. Two windows render that truth; they do
// not run two scans or own two connections.
var networkWindows = {};
var networkWindowSeeded = false;
var networkWindowCurrent = '';
var network_poll_timer = null;
// The last reading and scan are shared caches of one machine's network.
var network_last_wifi = null;
var network_last_scan = null;
var network_last_connected = null;

// ---- resolving the `.wind` -------------------------------------------------
function networkWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' && el) {
		var by_id = document.getElementById(el) || document.getElementById('window_' + el);
		if (by_id) { node = by_id; }
	}
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	var script = document.currentScript;
	if (script && script.closest) {
		var own = script.closest('.wind');
		if (own) { return $(own); }
	}
	return $();
}

function networkFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="network"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="network"]').last();
}

function networkResolveWindow(el) {
	var w = networkWind(el);
	if (w.length) { return w; }
	if (el === undefined && networkWindowCurrent) {
		var current = document.getElementById(networkWindowCurrent);
		if (current) { return $(current); }
	}
	return networkFrontWindow();
}

function networkWindowId(el) {
	var w = networkResolveWindow(el);
	return w.length ? String(w.attr('id') || '') : '';
}

function networkWindowSlot(id) {
	id = String(id || '');
	if (!Object.prototype.hasOwnProperty.call(networkWindows, id)) {
		networkWindows[id] = { id: id, pendingScroll: null, scrollKey: '', timer: null, tabTimer: null, controllerTimer: null };
	}
	return networkWindows[id];
}

function networkWindowFor(el) {
	var id = networkWindowId(el);
	return id ? networkWindowSlot(id) : null;
}

// Make `win` the window the scoped helpers read. Every entry point (a press,
// a poll tick, an AJAX success) binds before it renders; the `.wind` id key is
// what keeps two windows' render targets apart.
function networkWindowBind(win) {
	var w = networkResolveWindow(win);
	networkWindowCurrent = w.length ? String(w.attr('id') || '') : '';
	return w;
}

function networkPick(win, selector) {
	var w = (win && win.jquery) ? win : networkWind(win);
	if (!w.length && typeof win === 'string' && win) { w = $('#' + win); }
	if (!w.length) { return $(); }
	var scoped = String(selector || '').replace(/#([A-Za-z0-9_\-]+)/g, '[id="$1"]');
	return w.find(scoped);
}

// A scoped lookup for the current window. An id is rewritten to an attribute
// selector so a second window carrying the same inner id is not confused.
function networkDom(selector) {
	return networkPick(networkWindowCurrent, selector);
}

// The Network window already on this desk; a press there raises it, and a
// press on another desk opens that desk its own copy.
function networkWindowOnActiveDesk() {
	var found = $();
	var desk = (typeof jawnosWorkspaceActiveId === 'function') ? jawnosWorkspaceActiveId() : '';
	$('.wind[app="network"]').each(function() {
		if (found.length) { return; }
		var win = $(this);
		var here = (typeof jawnosWorkspaceWindowOn === 'function') ? jawnosWorkspaceWindowOn(win, desk) : true;
		if (here) { found = win; }
	});
	return found;
}

function networkT(text) {
	var args = Array.prototype.slice.call(arguments);
	if (typeof jawnosT === 'function') { return jawnosT.apply(null, args); }
	var value = text;
	for (var i = 1; i < args.length; i++) {
		value = value.split('{' + (i - 1) + '}').join(args[i]);
	}
	return value;
}

function networkLabel(name, fallback) {
	var value = networkDom('#network_app').attr('data-' + name);
	return (value && value.length) ? value : networkT(fallback);
}

// The public-relay button carries data-state = on|off|''. The label always says
// what the relay is, not what a press would do, so it reads the same whether the
// server drew it or a toggle redrew it. The regions select carries the house's
// choice: "all" is Closest, a comma list pins named regions.
function networkDerpRegionsParse(value) {
	var text = $.trim(String(value || ''));
	if (!text || text === 'all') { return [ 'all' ]; }
	var parts = text.split(',');
	var out = [];
	for (var i = 0; i < parts.length; i++) {
		var id = $.trim(parts[i]);
		if (/^\d+$/.test(id) && out.indexOf(id) < 0) { out.push(id); }
	}
	return out.length ? out : [ 'all' ];
}

function networkDerpSelected(select) {
	var picked = select.val();
	if (picked === null || picked === undefined) { return []; }
	return $.isArray(picked) ? picked : [ picked ];
}

// The catalog arrives with the page (from the cached public map) and again from
// the status route. Add only ids the template did not draw, so a server-drawn
// list and a later answer do not double an option.
function networkDerpRegionsFill(choices) {
	var select = networkDom('#network_derp_regions');
	if (!select.length || !choices || !choices.length) { return; }
	var have = {};
	select.find('option').each(function() { have[String($(this).val())] = 1; });
	for (var i = 0; i < choices.length; i++) {
		var choice = choices[i] || {};
		var id = String(choice.id === undefined ? '' : choice.id);
		if (!/^\d+$/.test(id) || have[id]) { continue; }
		var label = choice.name || choice.code || (networkT('Region') + ' ' + id);
		if (choice.name && choice.code) { label += ' (' + choice.code + ')'; }
		select.append($('<option>').val(id).text(label));
		have[id] = 1;
	}
}

function networkRenderDerpRegions(regions) {
	var select = networkDom('#network_derp_regions');
	if (!select.length) { return; }
	var wanted = networkDerpRegionsParse(regions);
	var all = wanted.length === 1 && wanted[0] === 'all';
	select.find('option').each(function() {
		var value = String($(this).val());
		$(this).prop('selected', all ? value === 'all' : wanted.indexOf(value) >= 0);
	});
	select.attr('data-regions', all ? 'all' : wanted.join(','));
	select.data('picked', networkDerpSelected(select));
}

function networkDerpRegionsValue() {
	var select = networkDom('#network_derp_regions');
	if (!select.length) { return 'all'; }
	var picked = networkDerpSelected(select);
	if (!picked.length || picked.indexOf('all') >= 0) { return 'all'; }
	var ids = [];
	for (var i = 0; i < picked.length; i++) {
		if (/^\d+$/.test(picked[i])) { ids.push(picked[i]); }
	}
	return ids.length ? ids.join(',') : 'all';
}

function networkRenderDerp(state, regions, choices) {
	var button = networkDom('#network_derp_toggle');
	if (!button.length) { return; }
	if (choices) { networkDerpRegionsFill(choices); }
	var known = (state === 'on' || state === 'off');
	button.attr('data-state', known ? state : '')
		.attr('aria-pressed', state === 'on' ? 'true' : 'false')
		.toggleClass('network_off', state === 'off')
		.prop('disabled', false)
		.text(state === 'on' ? networkT('Public relay on')
			: (state === 'off' ? networkT('Public relay off') : networkT('Public relay')));
	if (regions !== undefined && regions !== null) { networkRenderDerpRegions(regions); }
}

function networkBytes(value) {
	var n = Number(value);
	if (!isFinite(n) || n < 0) { return '—'; }
	var units = [ 'B', 'KB', 'MB', 'GB', 'TB' ];
	var i = 0;
	while (n >= 1024 && i < units.length - 1) { n = n / 1024; i++; }
	return (i ? n.toFixed(1) : n.toFixed(0)) + ' ' + units[i];
}

function networkAddressCell(addresses) {
	var cell = $('<td>').addClass('network_mono');
	if (!addresses || !addresses.length) { cell.text('—'); return cell; }
	for (var i = 0; i < addresses.length; i++) {
		var address = addresses[i] || {};
		var text = address.address || '';
		if (address.prefix !== undefined && address.prefix !== '') { text += '/' + address.prefix; }
		cell.append($('<div>').text(text));
	}
	return cell;
}

function networkGet(path, data, done) {
	$.ajax({
		url: '/manager/network/' + path,
		type: 'GET',
		dataType: 'json',
		data: data || {}
	}).done(function(response) {
		done((response && typeof response === 'object') ? response : { ok: 0, error: networkT('The answer was unreadable.') });
	}).fail(function(xhr) {
		done({ ok: 0, error: networkT('The request failed.') + ' (' + xhr.status + ')' });
	});
}

function networkPost(path, data, done) {
	$.ajax({
		url: '/manager/network/' + path,
		type: 'POST',
		dataType: 'json',
		data: data || {}
	}).done(function(response) {
		done((response && typeof response === 'object') ? response : { ok: 0, error: networkT('The answer was unreadable.') });
	}).fail(function(xhr) {
		done({ ok: 0, error: networkT('The request failed.') + ' (' + xhr.status + ')' });
	});
}

// ---------------------------------------------------------------- the scroll
//
// The app window can be repainted (a setting change, the fifteen-second beat)
// or reloaded whole. A repaint moves the person back to the top of whatever is
// long above the section they were reading. Save the visible section and its
// place in the scroller, and put it back after the paint. The same anchor goes
// to sessionStorage before a request, so a full reload can restore it on the
// page that comes back. The place belongs to one window, so the key carries
// the `.wind` id when more than one Network window is open.
var network_scroll_key = 'jawnos_network_scroll';

function networkScrollStorageKey(win) {
	var id = networkWindowId(win);
	return ($('.wind[app="network"]').length > 1 && id) ? (network_scroll_key + '_' + id) : network_scroll_key;
}

function networkScrollBox() {
	var box = networkDom('.network_app');
	if (!box.length) { box = $('.network_app'); }
	return box.first();
}

function networkScrollAnchor(sectionSelector, win) {
	if (win !== undefined) { networkWindowBind(win); }
	var box = networkScrollBox();
	if (!box.length) { return null; }
	var anchor = { scroll: box.scrollTop() || 0, at: Date.now() };
	var target = sectionSelector ? networkDom(sectionSelector) : $();
	if (target.length) {
		anchor.section = target.attr('id') || '';
		anchor.offset = target[0].getBoundingClientRect().top - box[0].getBoundingClientRect().top;
		return anchor;
	}
	var boxTop = box[0].getBoundingClientRect().top;
	box.find('.network_section:visible').each(function() {
		var top = this.getBoundingClientRect().top - boxTop;
		if (top <= 4 && (!anchor.section || top > anchor.offset)) {
			anchor.section = this.id || '';
			anchor.offset = top;
		}
	});
	return anchor;
}

function networkScrollRestore(anchor, win) {
	if (!anchor) { return; }
	if (win !== undefined) { networkWindowBind(win); }
	var box = networkScrollBox();
	if (!box.length) { return; }
	var section = anchor.section ? networkDom('#' + anchor.section) : $();
	if (section.length) {
		var now = section[0].getBoundingClientRect().top - box[0].getBoundingClientRect().top;
		box.scrollTop((box.scrollTop() || 0) + (now - (anchor.offset || 0)));
		return;
	}
	box.scrollTop(anchor.scroll || 0);
}

function networkScrollRestoreSoon(anchor, win) {
	if (!anchor) { return; }
	networkScrollRestore(anchor, win);
	setTimeout(function() { networkScrollRestore(anchor, win); }, 60);
}

function networkScrollRemember(anchor, win) {
	if (!anchor) { return; }
	try { sessionStorage.setItem(networkScrollStorageKey(win), JSON.stringify(anchor)); } catch (e) { }
}

function networkScrollRecall(win) {
	try {
		var key = networkScrollStorageKey(win);
		var raw = sessionStorage.getItem(key);
		if (!raw) { return null; }
		sessionStorage.removeItem(key);
		var anchor = JSON.parse(raw);
		if (!anchor || !anchor.at || Date.now() - anchor.at > 120000) { return null; }
		return anchor;
	} catch (e) { return null; }
}

// Read the house's state and the public map's regions. A cold cache is filled
// by this request, so the page itself never waits on the map.
function networkRefreshDerp(win) {
	var w = networkWindowBind(win);
	if (!networkDom('#network_app').length) { return; }
	networkGet('derp_public', {}, function(response) {
		if (!response || response.ok === 0) { return; }
		networkWindowBind(w);
		var state = response.public === 1 ? 'on' : (response.public === 0 ? 'off' : '');
		var section = networkDom('#network_derp_section');
		var regions = response.regions || section.attr('data-regions') || 'all';
		networkRenderDerp(state, regions, response.choices || null);
	});
}

// ---------------------------------------------------------------- interfaces

function networkRenderInterfaces(list) {
	var body = networkDom('#network_interfaces_body').empty();
	if (!list || !list.length) {
		body.append($('<tr>').append($('<td>').attr('colspan', '7').addClass('network_empty').text(networkT('No interfaces found.'))));
		return;
	}
	for (var i = 0; i < list.length; i++) {
		var iface = list[i] || {};
		var row = $('<tr>');
		var name = $('<td>').addClass('network_mono').text(iface.name || '');
		if (iface.wireless) { name.append($('<span>').addClass('network_pill').css('margin-left', '5px').text(networkT('Wi-Fi'))); }
		row.append(name);
		var state = String(iface.state || 'unknown');
		var state_pill = $('<span>').addClass('network_pill').text(state);
		if (state === 'up') { state_pill.addClass('network_up'); } else { state_pill.addClass('network_down'); }
		var state_cell = $('<td>').append(state_pill);
		if (iface.name) {
			state_cell.append($('<button type="button">').addClass('network_button network_interface_toggle')
				.attr('data-name', iface.name)
				.attr('data-action', state === 'up' ? 'down' : 'up')
				.text(state === 'up' ? networkT('Down') : networkT('Up')));
		}
		row.append(state_cell);
		row.append($('<td>').addClass('network_mono').text(iface.mac || ''));
		row.append(networkAddressCell(iface.ipv4));
		row.append(networkAddressCell(iface.ipv6));
		var method = '—';
		if (iface.method === 'dhcp') { method = networkT('DHCP'); }
		else if (iface.method === 'static') { method = networkT('Static'); }
		row.append($('<td>').text(method));
		row.append($('<td>').addClass('network_mono').text(networkBytes(iface.rx) + ' / ' + networkBytes(iface.tx)));
		body.append(row);
	}
}

// --------------------------------------------------------------------- wi-fi

// The addressing choices that ride with a connect: DHCP by default, or a
// static address with an optional gateway, plus a DNS server either way.
function networkWifiField(label, classes, placeholder) {
	var field = $('<label>').addClass('network_wifi_field');
	field.append($('<span>').text(label));
	field.append($('<input type="text">').addClass(classes)
		.attr('placeholder', placeholder || '')
		.attr('autocomplete', 'off'));
	return field;
}

function networkAddressOptions() {
	var box = $('<div>').addClass('network_wifi_options').attr('hidden', 'hidden');
	var method_row = $('<label>').addClass('network_wifi_field');
	method_row.append($('<span>').text(networkLabel('addressing', 'Addressing')));
	var method = $('<select>').addClass('network_wifi_method');
	method.append($('<option>').attr('value', 'dhcp').text(networkLabel('dhcp', 'DHCP')));
	method.append($('<option>').attr('value', 'static').text(networkLabel('static', 'Static')));
	method_row.append(method);
	box.append(method_row);
	box.append(networkWifiField(networkLabel('ip_address', 'IP address'), 'network_wifi_address', '192.168.1.50')
		.addClass('network_wifi_static').attr('hidden', 'hidden'));
	box.append(networkWifiField(networkLabel('prefix', 'Prefix'), 'network_wifi_prefix', '24')
		.addClass('network_wifi_static').attr('hidden', 'hidden'));
	box.append(networkWifiField(networkLabel('gateway', 'Gateway'), 'network_wifi_gateway', '192.168.1.1')
		.addClass('network_wifi_static').attr('hidden', 'hidden'));
	box.append(networkWifiField(networkLabel('dns', 'DNS server'), 'network_wifi_dns', '1.1.1.1'));
	return box;
}

function networkAddressOptionsData(row) {
	var box = row.find('.network_wifi_options');
	return {
		method: box.find('.network_wifi_method').val() || 'dhcp',
		address: box.find('.network_wifi_address').val() || '',
		prefix: box.find('.network_wifi_prefix').val() || '',
		gateway: box.find('.network_wifi_gateway').val() || '',
		dns: box.find('.network_wifi_dns').val() || ''
	};
}

function networkSignalText(network) {
	var bars = Number(network.bars);
	if (!isFinite(bars)) { bars = Math.round((Number(network.signal) || 0) / 25); }
	bars = Math.max(0, Math.min(4, bars));
	var text = '';
	for (var i = 0; i < bars; i++) { text += '*'; }
	return text || '—';
}

function networkConnectedSsid(wifi) {
	wifi = wifi || network_last_wifi || {};
	var list = wifi.interfaces || [];
	for (var i = 0; i < list.length; i++) {
		var iface = list[i] || {};
		if (String(iface.state || '').toLowerCase() === 'connected' && iface.ssid) { return iface.ssid; }
	}
	return '';
}

// The connected network is the thing the person is most likely to act on, so
// it takes the first row whatever the scan's signal order was.
function networkScanOrder(networks, connected) {
	var ordered = [];
	var first = null;
	for (var i = 0; i < networks.length; i++) {
		var net = networks[i] || {};
		if (!first && connected && net.ssid === connected) { first = net; }
		else { ordered.push(net); }
	}
	if (first) { ordered.unshift(first); }
	return ordered;
}

// The widget is core and the app is the lazy chunk, so the widget owns the
// small shared scan cache. A page without the widget still scans normally.
function networkScanCacheGet(iface) {
	if (typeof jawnosNetworkScanFresh === 'function') { return jawnosNetworkScanFresh(iface, 30000); }
	return null;
}

function networkScanCachePut(iface, networks) {
	if (typeof jawnosNetworkScanRemember === 'function') { jawnosNetworkScanRemember(iface, networks); }
}

function networkRenderWifi(wifi) {
	wifi = wifi || {};
	var interfaces = wifi.interfaces || [];
	var first = interfaces.length ? interfaces[0] : null;
	networkDom('#network_wifi_hint')
		.text(first ? (networkT('Interface') + ': ' + first.name) : networkT('No wireless interface found.'))
		.attr('data-iface', first ? first.name : '');
	var radio = networkDom('#network_radio_toggle');
	if (wifi.can_connect) {
		radio.prop('disabled', false)
			.attr('aria-pressed', wifi.radio_powered ? 'true' : 'false')
			.toggleClass('network_off', !wifi.radio_powered)
			.text(wifi.radio_powered ? networkT('Radio on') : networkT('Radio off'));
	}
	else {
		radio.prop('disabled', true).removeClass('network_off').attr('aria-pressed', 'false').text(networkT('Radio'));
	}
	if (!wifi.can_connect && first) { networkDom('#network_wifi_hint').text(networkT('No Wi-Fi tool is installed (iwctl or nmcli).')); }
	networkDom('#network_wifi_scan').prop('disabled', !first || !wifi.can_connect);
	networkDom('#network_wifi_disconnect').prop('disabled', !first || !wifi.can_connect);
	var wifi_list = networkDom('#network_wifi_list');
	if (!wifi_list.attr('data-ready')) {
		wifi_list.attr('data-ready', '1').empty();
		var opening = networkT('No wireless interface found.');
		if (!wifi.can_connect && first) { opening = networkT('No Wi-Fi tool is installed (iwctl or nmcli).'); }
		else if (wifi.can_connect && first) { opening = networkT('Press Scan to list networks.'); }
		wifi_list.append($('<div>').addClass('network_empty').text(opening));
	}

	// Opening the app should not always wait for a scan: a scan from the widget
	// (or another window) less than thirty seconds old is used as it is. After
	// that, scan once per opening.
	network_last_wifi = wifi;
	var connected = networkConnectedSsid(wifi);
	if (first && !wifi_list.attr('data-autoscan')) {
		wifi_list.attr('data-autoscan', '1');
		var cached = networkScanCacheGet(first.name);
		if (cached) { networkRenderScan(cached.networks || []); }
		else { networkScan(); }
	}
	else if (network_last_scan && connected !== network_last_connected) {
		networkRenderScan(network_last_scan);
	}
	network_last_connected = connected;

	var state_box = networkDom('#network_wifi_state').empty();
	for (var i = 0; i < interfaces.length; i++) {
		var iface = interfaces[i] || {};
		var row = $('<div>').addClass('network_wifi_row');
		row.append($('<span>').addClass('network_wifi_name').text(iface.name || ''));
		row.append($('<span>').addClass('network_pill').text(iface.state || ''));
		row.append($('<span>').text(iface.ssid || ''));
		state_box.append(row);
	}

	var saved_box = networkDom('#network_saved_list');
	var saved = wifi.saved || [];
	// The status poll runs every fifteen seconds. Rebuilding an unchanged list
	// would close an Options panel the person is filling in, so only rebuild
	// when the saved names really changed.
	var saved_signature = saved.join('\u0001');
	if (saved_box.attr('data-saved') !== saved_signature) {
		saved_box.attr('data-saved', saved_signature).empty();
		if (!saved.length) {
			saved_box.append($('<div>').addClass('network_empty').text(networkT('No saved networks.')));
		}
		for (var j = 0; j < saved.length; j++) {
			var saved_row = $('<div>').addClass('network_wifi_row')
			.attr('data-ssid', saved[j])
			.attr('data-saved', '1');
			saved_row.append($('<span>').addClass('network_wifi_name').text(saved[j]));
			saved_row.append($('<button type="button">').addClass('network_button network_wifi_connect').text(networkLabel('connect', 'Connect')));
			saved_row.append($('<button type="button">').addClass('network_button network_wifi_forget')
				.attr('data-ssid', saved[j]).text(networkLabel('forget', 'Forget')));
			saved_row.append($('<button type="button">').addClass('network_button network_wifi_options_toggle')
				.text(networkLabel('options', 'Options')));
			saved_row.append($('<span>').addClass('network_wifi_msg'));
			saved_row.append(networkAddressOptions());
			saved_box.append(saved_row);
		}
	}
}

function networkRenderScan(networks) {
	networks = networks || [];
	network_last_scan = networks;
	var box = networkDom('#network_wifi_list').empty();
	if (!networks.length) {
		box.append($('<div>').addClass('network_empty').text(networkT('No networks found.')));
		return;
	}
	var iface = networkDom('#network_wifi_hint').attr('data-iface') || '';
	var connected = networkConnectedSsid();
	var ordered = networkScanOrder(networks, connected);
	for (var i = 0; i < ordered.length; i++) {
		var net = ordered[i] || {};
		var ssid = net.ssid || '';
		var is_connected = connected && ssid === connected;
		var row = $('<div>').addClass('network_wifi_row')
			.attr('data-ssid', ssid)
			.attr('data-interface', iface)
			.attr('data-secure', net.secure ? '1' : '0');
		row.append($('<span>').addClass('network_wifi_name').text(ssid));
		if (is_connected) {
			row.append($('<span>').addClass('network_pill network_up').text(networkLabel('connected', 'Connected')));
		}
		row.append($('<span>').addClass('network_pill').text(net.secure ? (net.security || networkT('Secured')) : networkT('Open')));
		row.append($('<span>').addClass('network_signal').text(networkSignalText(net)));
		if (is_connected) {
			row.append($('<button type="button">').addClass('network_button network_wifi_row_disconnect')
				.attr('data-interface', iface).text(networkLabel('disconnect', 'Disconnect')));
		}
		else {
			row.append($('<button type="button">').addClass('network_button network_wifi_connect').text(networkLabel('connect', 'Connect')));
			row.append($('<button type="button">').addClass('network_button network_wifi_options_toggle')
				.text(networkLabel('options', 'Options')));
		}
		row.append($('<span>').addClass('network_wifi_msg'));
		if (!is_connected) { row.append(networkAddressOptions()); }
		box.append(row);
	}
}

function networkScan(win) {
	var w = networkWindowBind(win);
	var iface = networkDom('#network_wifi_hint').attr('data-iface') || '';
	var box = networkDom('#network_wifi_list').empty();
	box.append($('<div>').addClass('network_empty').text(networkT('Scanning…')));
	networkPost('wifi_scan', { interface: iface }, function(response) {
		networkWindowBind(w);
		if (response.ok) {
			var networks = response.networks || [];
			networkScanCachePut(iface, networks);
			networkRenderScan(networks);
			return;
		}
		box.empty().append($('<div>').addClass('network_empty').text(response.error || networkT('The scan failed.')));
	});
}

function networkRefreshAll(win) {
	var w = networkWindowBind(win);
	var st = networkWindowFor(w);
	if (!w.length || !st) { return; }
	if (!st.pendingScroll) { st.pendingScroll = networkScrollAnchor(undefined, w); }
	networkGet('status', {}, function(data) {
		networkWindowBind(w);
		if (data.error) { networkDom('#network_status_line').text(data.error); }
		else { networkDom('#network_status_line').text(new Date().toLocaleTimeString()); }
		networkRenderManager(data);
		networkRenderInterfaces(data.interfaces || []);
		networkRenderWifi(data.wifi || {});
		networkRenderVpn(data.vpn || {});
		networkRenderAndroid();
		var anchor = st.pendingScroll;
		st.pendingScroll = null;
		networkScrollRestoreSoon(anchor, w);
	});
}

// The management row: the checkbox, the Apply button and the short note that
// says who is writing the machine's connection. The status answer carries the
// saved config, the manager the helper found, the takeover ledger (an array of
// { unit, enabled } like Power's) and whether a secret can be stored encrypted.
function networkManagerNames(list) {
	var names = [];
	if (!list || !list.length) { return names; }
	for (var i = 0; i < list.length; i++) {
		var item = list[i];
		var name = (typeof item === 'string') ? item : ((item && item.unit) || '');
		if (name && names.indexOf(name) < 0) { names.push(name); }
	}
	return names;
}

function networkRenderManager(data) {
	var config = (data && data.config) || {};
	var manage = !!config.manage;
	networkDom('#network_manage').prop('checked', manage);
	networkDom('#network_apply').prop('disabled', !manage);
	networkRenderProfiles(data);
	var note = networkDom('#network_manager_note').empty();
	if (!manage) {
		note.text(networkT('JawnOS does not manage networking.'));
		return;
	}
	var manager = (data && data.manager) || {};
	var stack = (typeof manager === 'string') ? manager : (manager.stack || manager.name || '');
	note.append($('<div>').text(stack
		? networkT('JawnOS is applying saved addresses through {0}.', stack)
		: networkT('JawnOS is applying saved addresses.')));
	// The stack itself (iwd, systemd-networkd, NetworkManager) is the one JawnOS
	// drives, not a competitor. Only the legacy daemons are worth naming, and
	// the takeover ledger lists the ones JawnOS stopped.
	var competitors = networkManagerNames(manager.competitors);
	if (competitors.length) {
		note.append($('<div>').text(networkT('{0} is also running.', competitors.join(', '))));
	}
	var stopped = networkManagerNames(data && data.takeover);
	if (stopped.length) {
		note.append($('<div>').text(networkT('JawnOS stopped {0}.', stopped.join(', '))));
	}
	var secrets = (data && data.secrets) || {};
	if (secrets.available !== undefined && !secrets.available) {
		note.append($('<div>').text(networkT('Passphrases cannot be stored encrypted on this machine, so each network asks for its passphrase again.')));
	}
}

// ---------------------------------------------------------------- profiles

// One saved profile, described in a line: the method, then the address and DNS
// it carries, so the row says what will be applied without opening the editor.
function networkProfileSummary(profile) {
	if (!profile) { return ''; }
	var method = String(profile.method || 'dhcp');
	var parts = [ method === 'static' ? networkT('Static') : networkT('DHCP') ];
	if (method === 'static' && profile.address) {
		parts.push(profile.address + (profile.prefix ? '/' + profile.prefix : ''));
		if (profile.gateway) { parts.push(networkLabel('gateway', 'Gateway') + ' ' + profile.gateway); }
	}
	var dns = profile.dns || [];
	if (dns.length) { parts.push(networkLabel('dns', 'DNS') + ' ' + dns.join(', ')); }
	return parts.join(' \u00b7 ');
}

function networkAddressFill(box, profile) {
	profile = profile || {};
	var static_method = String(profile.method || 'dhcp') === 'static';
	box.find('.network_wifi_method').val(static_method ? 'static' : 'dhcp');
	box.find('.network_wifi_address').val(profile.address || '');
	box.find('.network_wifi_prefix').val(profile.prefix === 0 || profile.prefix ? profile.prefix : '');
	box.find('.network_wifi_gateway').val(profile.gateway || '');
	box.find('.network_wifi_dns').val((profile.dns || []).join(', '));
	box.find('.network_wifi_static').prop('hidden', !static_method);
	return box;
}

// The same addressing controls the Wi-Fi rows use, prefilled from a saved
// profile. The delegated change handler that hides the static fields works by
// class, so a profile editor needs no handler of its own.
function networkProfileEditor(profile) {
	var box = networkAddressFill(networkAddressOptions(), profile);
	box.addClass('network_profile_options').attr('hidden', 'hidden');
	var actions = $('<span>').addClass('network_profile_actions');
	actions.append($('<button type="button">').addClass('network_button network_profile_save')
		.text(networkLabel('save', 'Save')));
	actions.append($('<button type="button">').addClass('network_button network_profile_cancel')
		.text(networkLabel('cancel', 'Cancel')));
	box.append(actions);
	return box;
}

// A wired interface or the default block. Only a stored interface profile can
// be applied on its own or removed; the default is what everything else falls
// back to, so it is edited in place.
function networkProfileRow(kind, key, interface_name, label, profile, stored) {
	var row = $('<div>').addClass('network_wifi_row network_profile_row');
	row.attr('data-kind', kind).attr('data-key', key).attr('data-interface', interface_name || '');
	row.append($('<span>').addClass('network_wifi_name').text(label));
	row.append($('<span>').addClass('network_pill').text(
		String((profile && profile.method) || 'dhcp') === 'static' ? networkT('Static') : networkT('DHCP')
	));
	row.append($('<span>').addClass('network_profile_summary').text(
		stored ? networkProfileSummary(profile) : networkLabel('using_default', 'Using the default')
	));
	var actions = $('<span>').addClass('network_profile_actions');
	actions.append($('<button type="button">').addClass('network_button network_profile_edit')
		.text(networkLabel('edit', 'Edit')));
	if (stored) {
		actions.append($('<button type="button">').addClass('network_button network_profile_apply')
			.text(networkLabel('apply', 'Apply')));
		actions.append($('<button type="button">').addClass('network_button network_off network_profile_remove')
			.text(networkLabel('remove', 'Remove')));
	}
	row.append(actions);
	row.append(networkProfileEditor(profile || {}));
	return row;
}

// The section lists every wired interface the machine has, plus the default
// block. The status poll runs often, so an open editor (or an unchanged list)
// keeps the current DOM.
function networkRenderProfiles(data) {
	var box = networkDom('#network_profiles_list');
	if (!box.length) { return; }
	var config = (data && data.config) || {};
	var profiles = config.profiles || {};
	var open = box.find('.network_profile_options').filter(function() {
		return !$(this).attr('hidden');
	}).length;
	var interfaces = [];
	var list = (data && data.interfaces) || [];
	for (var i = 0; i < list.length; i++) {
		var iface = list[i] || {};
		if (!iface.name || iface.name === 'lo' || iface.wireless) { continue; }
		interfaces.push(iface.name);
	}
	interfaces.sort();
	var default_profile = {
		method: (config.default && config.default.method) || 'dhcp',
		address: (config.default && config.default.address) || '',
		prefix: (config.default && config.default.prefix) || '',
		gateway: (config.default && config.default.gateway) || '',
		dns: (config.default && config.default.dns) || []
	};
	var signature = JSON.stringify([ interfaces, profiles, default_profile ]);
	if (open || box.attr('data-profiles') === signature) { return; }
	box.attr('data-profiles', signature).empty();
	for (var j = 0; j < interfaces.length; j++) {
		var name = interfaces[j];
		var saved = profiles['ethernet:' + name] || null;
		box.append(networkProfileRow('ethernet', 'ethernet:' + name, name, name, saved || default_profile, !!saved));
	}
	box.append(networkProfileRow('default', '', '', networkLabel('default_profile', 'Default'), default_profile, false));
}

// ----------------------------------------------------------------------- VPN

function networkVpnButton(label, classes, attributes) {
	var button = $('<button type="button">').addClass('network_button ' + (classes || '')).text(label);
	if (attributes) {
		for (var key in attributes) {
			if (Object.prototype.hasOwnProperty.call(attributes, key)) { button.attr(key, attributes[key]); }
		}
	}
	return button;
}

function networkVpnUnitCard(kind, label, entry) {
	entry = entry || {};
	var card = $('<div>').addClass('network_vpn_card');
	var info = $('<div>').css({ 'flex': '1 1 160px', 'min-width': '0' });
	info.append($('<h5>').text(label));
	info.append($('<div>').addClass('network_vpn_line network_mono').text(entry.name || ''));
	info.append($('<div>').addClass('network_vpn_line').text(entry.active ? networkT('Running') : networkT('Stopped')));
	card.append(info);
	card.append(networkVpnButton(
		entry.active ? networkT('Stop') : networkT('Start'),
		'network_vpn_unit',
		{ 'data-kind': kind, 'data-name': entry.name || '', 'data-action': entry.active ? 'stop' : 'start' }
	));
	return card;
}

function networkRenderVpn(vpn) {
	vpn = vpn || {};
	var box = networkDom('#network_vpn_content').empty();
	var any = false;

	var house = vpn.house || {};
	if (house.present) {
		any = true;
		var house_card = $('<div>').addClass('network_vpn_card network_vpn_house');
		var house_info = $('<div>').css({ 'flex': '1 1 160px', 'min-width': '0' });
		house_info.append($('<h5>').text('House VPN'));
		house_info.append($('<div>').addClass('network_vpn_line').text(house.running ? networkT('Connected') : networkT('Not running')));
		if (house.interface) { house_info.append($('<div>').addClass('network_vpn_line network_mono').text(house.interface)); }
		if (house.local_ip) { house_info.append($('<div>').addClass('network_vpn_line network_mono').text(house.local_ip)); }
		if (house.exit_node) {
			house_info.append($('<div>').addClass('network_vpn_line').text(networkT('Exit node') + ': ' + house.exit_node));
		}
		house_card.append(house_info);
		box.append(house_card);
	}

	var tailscale = vpn.tailscale || {};
	if (tailscale.present) {
		any = true;
		var tailscale_card = $('<div>').addClass('network_vpn_card');
		var tailscale_info = $('<div>').css({ 'flex': '1 1 160px', 'min-width': '0' });
		tailscale_info.append($('<h5>').text('Tailscale'));
		tailscale_info.append($('<div>').addClass('network_vpn_line').text(tailscale.running ? networkT('Connected') : networkT('Not running')));
		if (tailscale.ip) { tailscale_info.append($('<div>').addClass('network_vpn_line network_mono').text(tailscale.ip)); }
		if (tailscale.exit_node) {
			tailscale_info.append($('<div>').addClass('network_vpn_line').text(
				networkT('Exit node') + ': ' + (tailscale.exit_node.name || tailscale.exit_node.ip || '')
			));
		}
		tailscale_card.append(tailscale_info);
		tailscale_card.append(networkVpnButton(
			tailscale.running ? networkT('Stop VPN') : networkT('Start VPN'),
			'network_vpn_tailscale',
			{ 'data-state': tailscale.running ? 'down' : 'up' }
		));
		box.append(tailscale_card);
	}

	var wireguard = vpn.wireguard || [];
	for (var i = 0; i < wireguard.length; i++) {
		any = true;
		box.append(networkVpnUnitCard('wg', networkT('WireGuard'), wireguard[i]));
	}
	var openvpn = vpn.openvpn || [];
	for (var j = 0; j < openvpn.length; j++) {
		any = true;
		box.append(networkVpnUnitCard('openvpn', networkT('OpenVPN'), openvpn[j]));
	}
	if (!any) {
		box.append($('<div>').addClass('network_empty').text(networkT('No VPN configured on this machine.')));
	}
}

// ------------------------------------------------------------------- android

function networkAndroidAvailable() {
	return !!(window.JawnNetwork && typeof window.JawnNetwork.status === 'function');
}

function networkAndroidCall(method, args) {
	if (!networkAndroidAvailable() || typeof window.JawnNetwork[method] !== 'function') { return null; }
	try {
		var answer = window.JawnNetwork[method].apply(window.JawnNetwork, args || []);
		if (typeof answer === 'string') { return JSON.parse(answer); }
		return answer || {};
	}
	catch (error) {
		return { error: String(error) };
	}
}

function networkAndroidLine(label, value) {
	var line = $('<div>').addClass('network_vpn_line');
	line.append($('<strong>').text(label + ': '));
	line.append($('<span>').text(value === undefined || value === null || value === '' ? '—' : String(value)));
	return line;
}

function networkRenderAndroid() {
	var section = networkDom('#network_android_section');
	if (!networkAndroidAvailable()) { section.hide(); return; }
	section.show();

	var status = networkAndroidCall('status') || {};
	var vpn = networkAndroidCall('vpn') || {};
	var box = networkDom('#network_android_status').empty();
	if (status.error) {
		box.append($('<div>').addClass('network_empty').text(status.error));
		return;
	}
	var card = $('<div>').addClass('network_android_row');
	var info = $('<div>').css({ 'flex': '1 1 180px', 'min-width': '0' });
	info.append($('<h5>').text('Android'));
	info.append(networkAndroidLine(networkT('State'), status.connected ? networkT('Connected') : networkT('Not connected')));
	if (status.type) { info.append(networkAndroidLine(networkT('Type'), status.type)); }
	if (status.ssid) { info.append(networkAndroidLine('SSID', status.ssid)); }
	if (Array.isArray(status.interfaces) && status.interfaces.length) {
		var names = [];
		for (var i = 0; i < status.interfaces.length; i++) {
			var entry = status.interfaces[i];
			var label = (typeof entry === 'string') ? entry : (entry && (entry.name || entry.interface)) || '';
			if (label) { names.push(label); }
		}
		if (names.length) { info.append(networkAndroidLine(networkT('Interfaces'), names.join(', '))); }
	}
	if (status.signal !== undefined && status.signal !== null) { info.append(networkAndroidLine(networkT('Signal'), status.signal)); }
	if (status.ip) { info.append(networkAndroidLine('IPv4', status.ip)); }
	info.append(networkAndroidLine(networkT('VPN'), vpn.active ? (vpn.name || vpn.type || networkT('Connected')) : networkT('None')));
	card.append(info);
	box.append(card);
}

function networkRenderAndroidNetworks(networks) {
	var box = networkDom('#network_android_networks').empty();
	if (!networks || !networks.length) {
		box.append($('<div>').addClass('network_empty').text(networkT('No networks found.')));
		return;
	}
	for (var i = 0; i < networks.length; i++) {
		var net = networks[i] || {};
		var row = $('<div>').addClass('network_wifi_row')
			.attr('data-ssid', net.ssid || '')
			.attr('data-secure', net.secure ? '1' : '0');
		row.append($('<span>').addClass('network_wifi_name').text(net.ssid || ''));
		row.append($('<span>').addClass('network_pill').text(net.secure ? networkT('Secured') : networkT('Open')));
		row.append($('<span>').addClass('network_signal').text(networkSignalText({ signal: net.signal })));
		row.append($('<button type="button">').addClass('network_button network_android_connect').text(networkLabel('connect', 'Connect')));
		row.append($('<span>').addClass('network_wifi_msg'));
		box.append(row);
	}
}

// ------------------------------------------------------------------ listeners

$(document).on('click', '#network_toggle', function() {
	var open = networkWindowOnActiveDesk();
	if (open.length) {
		if (typeof topLevelNow === 'function') { topLevelNow(open); }
		return;
	}
	var timestamp = Date.now();
	// Name the desk this copy is for, so a press on another desk opens its own.
	if (typeof windowTiledOpenDeskApp !== 'undefined' && typeof jawnosWorkspaceActiveId === 'function') {
		windowTiledOpenDeskApp['network'] = jawnosWorkspaceActiveId();
	}
	$.ajax({
		url: '/manager/network',
		type: 'GET',
		data: {
			window_maker: 'yes',
			timestamp: timestamp,
			browser_tab_id: (typeof bti !== 'undefined' ? bti : '')
		},
		success: function(response) {
			var id = (typeof windowMaker === 'function') ? windowMaker(response) : '';
			var win = id ? $('#' + id) : networkResolveWindow();
			networkWindowBind(win);
			networkRefreshAll(win);
		}
	});
});

$(document).on('click', '#network_refresh', function() {
	networkRefreshAll(networkWind(this));
});

$(document).on('click', '.network_interface_toggle', function() {
	var win = networkWindowBind(networkWind(this));
	var button = $(this);
	var name = button.attr('data-name') || '';
	var action = button.attr('data-action') || '';
	if (!name || !action) { return; }
	button.prop('disabled', true);
	networkPost('interface', { name: name, action: action }, function(response) {
		networkWindowBind(win);
		button.prop('disabled', false);
		if (response.error) { networkDom('#network_status_line').text(response.error); }
		networkRefreshAll(win);
	});
});

$(document).on('click', '#network_wifi_scan, #network_android_scan', function() {
	if (this.id === 'network_android_scan') {
		var answer = networkAndroidCall('scan');
		if (!answer || answer.error) {
			networkDom('#network_android_networks').empty().append($('<div>').addClass('network_empty').text((answer && answer.error) || networkT('The scan failed.')));
			return;
		}
		networkRenderAndroidNetworks(answer.networks || []);
		return;
	}
	networkScan();
});

$(document).on('click', '#network_radio_toggle', function() {
	if ($(this).prop('disabled')) { return; }
	var state = $(this).attr('aria-pressed') === 'true' ? 'off' : 'on';
	var box = $(this);
	box.prop('disabled', true);
	networkPost('radio', { state: state }, function() {
		box.prop('disabled', false);
		networkRefreshAll();
	});
});

// The public relay is a house-wide Headscale setting. The apply may run on a
// peer that can reach Headscale, so the button waits for the answer before it
// settles into the new state. The chosen regions ride with it, and the section's
// place in the scroller is saved across the repaint and any reload.
$(document).on('click', '#network_derp_toggle', function() {
	var button = $(this);
	if (button.prop('disabled')) { return; }
	var current = button.attr('data-state') || '';
	var state = (current === 'on') ? 'off' : 'on';
	var regions = networkDerpRegionsValue();
	var anchor = networkScrollAnchor('#network_derp_section');
	networkScrollRemember(anchor);
	button.prop('disabled', true).text(networkT('Working…'));
	networkDom('#network_status_line').text(networkT('Changing the public relay…'));
	networkPost('derp_public', { state: state, regions: regions }, function(response) {
		if (response && response.ok) {
			var on = !!response.public;
			networkRenderDerp(on ? 'on' : 'off', response.regions || regions);
			networkDom('#network_status_line').text(on ? networkT('The public relay is on.') : networkT('The public relay is off.'));
		}
		else {
			networkRenderDerp(current, regions);
			networkDom('#network_status_line').text((response && response.error) || networkT('The public relay could not be changed.'));
		}
		networkScrollRestoreSoon(anchor);
	});
});

// Closest is exclusive: picking it drops every named region, and picking a named
// region drops it. The choice applies at once when the relay is on, and is
// stored for when it is turned on while off. An empty selection means Closest.
$(document).on('change', '#network_derp_regions', function() {
	var select = $(this);
	if (select.prop('disabled')) { return; }
	var previous = select.data('picked') || [];
	var now = networkDerpSelected(select);
	var added = [];
	for (var i = 0; i < now.length; i++) {
		if (previous.indexOf(now[i]) < 0) { added.push(now[i]); }
	}
	if (added.indexOf('all') >= 0) { now = [ 'all' ]; }
	else if (added.length) { now = now.filter(function(value) { return value !== 'all'; }); }
	if (!now.length) { now = [ 'all' ]; }
	select.val(now);
	select.data('picked', now);
	var before = select.attr('data-regions') || 'all';
	var regions = networkDerpRegionsValue();
	if (regions === before) { return; }
	var state = networkDom('#network_derp_toggle').attr('data-state') || 'off';
	var anchor = networkScrollAnchor('#network_derp_section');
	networkScrollRemember(anchor);
	select.prop('disabled', true);
	networkDom('#network_status_line').text(networkT('Saving the relay regions…'));
	networkPost('derp_public', { state: state, regions: regions }, function(response) {
		select.prop('disabled', false);
		if (response && response.ok) {
			var on = !!response.public;
			networkRenderDerp(on ? 'on' : 'off', response.regions || regions);
			networkDom('#network_status_line').text(state === 'on'
				? (on ? networkT('The public relay is on.') : networkT('The public relay is off.'))
				: networkT('The relay regions are saved.'));
		}
		else {
			networkRenderDerp(state, before);
			networkDom('#network_status_line').text((response && response.error) || networkT('The relay regions could not be saved.'));
		}
		networkScrollRestoreSoon(anchor);
	});
});

// The page may come back from a full reload after a control was pressed. Hand
// the saved anchor to the refresh the part's ready block starts, so its repaint
// lands on the same section instead of the top.
$(document).ready(function() {
	if (!networkDom('#network_app').length) { return; }
	var anchor = networkScrollRecall();
	if (anchor) { network_pending_scroll = anchor; }
	networkRefreshDerp();
});

$(document).on('change', '#network_manage', function() {
	var box = $(this);
	var on = box.prop('checked') ? 1 : 0;
	box.prop('disabled', true);
	networkPost('manage', { manage: on }, function(response) {
		box.prop('disabled', false);
		if (response.error || response.ok === 0) {
			box.prop('checked', !on);
			networkDom('#network_status_line').text(response.error || networkT('The setting could not be saved.'));
			return;
		}
		networkRefreshAll();
	});
});

$(document).on('click', '#network_apply', function() {
	var button = $(this);
	if (button.prop('disabled')) { return; }
	button.prop('disabled', true);
	networkPost('apply', {}, function(response) {
		button.prop('disabled', false);
		if (response.error || response.ok === 0) {
			networkDom('#network_status_line').text(response.error || networkT('The saved network could not be applied.'));
		}
		networkRefreshAll();
	});
});

// A profile editor is one row's addressing block. Save writes the profile (the
// default row writes the default block), Apply pushes a saved interface profile
// on its own, and Remove deletes it. The list's signature is cleared so the
// next status poll rebuilds it with the answer.
$(document).on('click', '.network_profile_edit', function() {
	var row = $(this).closest('.network_profile_row');
	var box = row.find('.network_profile_options');
	var opening = !!box.attr('hidden');
	if (opening) { box.removeAttr('hidden'); } else { box.attr('hidden', 'hidden'); }
	$(this).text(opening ? networkLabel('cancel', 'Cancel') : networkLabel('edit', 'Edit'));
});

$(document).on('click', '.network_profile_cancel', function() {
	var row = $(this).closest('.network_profile_row');
	row.find('.network_profile_options').attr('hidden', 'hidden');
	row.find('.network_profile_edit').text(networkLabel('edit', 'Edit'));
});

$(document).on('click', '.network_profile_save', function() {
	var button = $(this);
	var row = button.closest('.network_profile_row');
	var values = networkAddressOptionsData(row);
	var kind = row.attr('data-kind') || '';
	var payload = {
		kind: kind,
		key: row.attr('data-key') || '',
		interface: kind === 'default' ? '' : (row.attr('data-interface') || ''),
		method: values.method,
		address: values.address,
		prefix: values.prefix,
		gateway: values.gateway,
		dns: values.dns
	};
	button.prop('disabled', true);
	networkPost('profile', payload, function(response) {
		button.prop('disabled', false);
		if (response.error || response.ok === 0) {
			networkDom('#network_status_line').text(response.error || networkT('The profile could not be saved.'));
			return;
		}
		networkDom('#network_profiles_list').removeAttr('data-profiles');
		networkRefreshAll();
	});
});

$(document).on('click', '.network_profile_apply', function() {
	var button = $(this);
	var row = button.closest('.network_profile_row');
	button.prop('disabled', true);
	networkPost('apply', { kind: row.attr('data-kind') || '', key: row.attr('data-key') || '' }, function(response) {
		button.prop('disabled', false);
		if (response.error || response.ok === 0) {
			networkDom('#network_status_line').text(response.error || networkT('The saved network could not be applied.'));
		}
		networkRefreshAll();
	});
});

$(document).on('click', '.network_profile_remove', function() {
	var button = $(this);
	var row = button.closest('.network_profile_row');
	button.prop('disabled', true);
	networkPost('profile/remove', {
		kind: row.attr('data-kind') || '',
		key: row.attr('data-key') || '',
		interface: row.attr('data-interface') || ''
	}, function(response) {
		button.prop('disabled', false);
		if (response.error || response.ok === 0) {
			networkDom('#network_status_line').text(response.error || networkT('The profile could not be removed.'));
			return;
		}
		networkDom('#network_profiles_list').removeAttr('data-profiles');
		networkRefreshAll();
	});
});


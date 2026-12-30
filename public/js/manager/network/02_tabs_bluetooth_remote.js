// network/02_tabs_bluetooth_remote.js - the Network app's tabs and Bluetooth
// tab. The tab choice is remembered per browser and restored when a window's
// markup lands: the lazy app script runs before the server render, so the
// document-ready pass alone never sees a freshly opened window. One page-wide
// key while a single Network is open; one key per window once a second is open,
// so two views do not overwrite each other's pill. The Bluetooth lists are
// filled from /manager/network/bluetooth/status. Remote Machines is rendered by
// the template from the same remote_machine_lister the Controller keyboard uses.

var network_tab_storage = 'network_tab';

function networkTabValid(tab) {
	return tab === 'network' || tab === 'p2p' || tab === 'bluetooth' || tab === 'remote' || tab === 'controller';
}

// One page-wide key while a single Network is open; one key per window once a
// second is open, matching the scroll key and the other per-window apps.
function networkTabStorageKey(win) {
	var id = networkWindowId(win);
	return ($('.wind[app="network"]').length > 1 && id) ? (network_tab_storage + '_' + id) : network_tab_storage;
}

function networkTabStored(win) {
	var w = networkResolveWindow(win);
	var key = networkTabStorageKey(w);
	var tab = '';
	try { tab = localStorage.getItem(key) || ''; } catch (error) { tab = ''; }
	if (!networkTabValid(tab) && key !== network_tab_storage) {
		// A window opened before a second copy (or never clicked while two were
		// open) keeps its own live pill, else the browser's last pill, rather
		// than dropping to the first tab.
		var st = w.length ? networkWindowFor(w) : null;
		if (st && networkTabValid(st.tab)) { tab = st.tab; }
		else { try { tab = localStorage.getItem(network_tab_storage) || ''; } catch (error) { tab = ''; } }
	}
	return networkTabValid(tab) ? tab : 'network';
}

function networkTabShow(tab, remember, win) {
	if (!networkTabValid(tab)) { tab = 'network'; }
	var w = networkResolveWindow(win);
	if (w.length) { networkWindowBind(w); }
	var st = w.length ? networkWindowFor(w) : null;
	if (st) { st.tab = tab; }
	var root = w.length ? w : $(document);
	root.find('.network_tab_panel').each(function() {
		var is_tab = $(this).attr('data-network-panel') === tab;
		$(this).prop('hidden', !is_tab);
	});
	root.find('.network_tab').each(function() {
		var is_tab = $(this).attr('data-network-tab') === tab;
		$(this).toggleClass('is-active', is_tab).attr('aria-selected', is_tab ? 'true' : 'false');
	});
	if (remember) {
		try { localStorage.setItem(networkTabStorageKey(w), tab); } catch (error) { /* private mode */ }
	}
	if (tab === 'p2p') { networkP2PRefresh(); }
	if (tab === 'bluetooth') { networkBluetoothRefresh(); }
	// The Controller's anchor detail is fed by the heartbeat. Paint the saved
	// picture first, then keep it live while the tab is open; the global beat is
	// slower than the Controller's own.
	if (tab === 'controller') {
		networkControllerSnapshotApply();
		networkControllerBeatStart();
		if (typeof stayingAliveNow == 'function') { stayingAliveNow('server'); }
	}
	else { networkControllerBeatStop(); }
}

// The Controller's saved first paint, and the faster beat that keeps it live.
// The server caches the anchors' last full beat, so opening the tab shows the
// windows, roster and track instead of waiting for the next socket beat.
var networkControllerBeatTimer = null;

function networkControllerSnapshotApply() {
	if (typeof stayingAliveOne !== 'function') { return; }
	$.getJSON('/manager/controller/snapshot', { browser_tab_id: sessionStorage.getItem('browser_tab_id') || '' }, function (r) {
		var beats = (r && r.beats) || {};
		Object.keys(beats).forEach(function (app) {
			if (!beats[app]) { return; }
			// A live beat may have painted first; never overwrite it with the cache.
			if ($('.neighbours[app="' + app + '"] .neighbour').length) { return; }
			stayingAliveOne(beats[app]);
		});
	});
}

function networkControllerBeatStart() {
	networkControllerBeatStop();
	networkControllerBeatTimer = setInterval(function () {
		if (document.hidden) { return; }
		if (typeof stayingAliveNow == 'function' && typeof jawnosControllerVisible == 'function' && jawnosControllerVisible()) {
			stayingAliveNow('server');
		}
	}, 5000);
}

function networkControllerBeatStop() {
	if (networkControllerBeatTimer) { clearInterval(networkControllerBeatTimer); networkControllerBeatTimer = null; }
}

function networkBluetoothError(text) {
	networkDom('#network_bluetooth_error').text(text || '');
}

function networkBluetoothButton(action, label, address) {
	return $('<button type="button">')
		.addClass('network_button network_bluetooth_action')
		.attr('data-action', action)
		.attr('data-address', address)
		.text(label);
}

function networkBluetoothRow(device) {
	device = device || {};
	var address = device.address || '';
	var row = $('<div>').addClass('network_wifi_row network_bluetooth_row').attr('data-address', address);
	row.append($('<span>').addClass('network_wifi_name').text(device.name || address || ''));
	row.append($('<span>').addClass('network_bt_addr').text(address));
	if (device.icon) { row.append($('<span>').addClass('network_pill').text(device.icon)); }
	if (device.connected) {
		row.append($('<span>').addClass('network_pill network_up').text(networkT('Connected')));
		row.append(networkBluetoothButton('disconnect', networkLabel('disconnect', 'Disconnect'), address));
	}
	else {
		row.append(networkBluetoothButton('connect', networkLabel('connect', 'Connect'), address));
	}
	if (!device.paired) {
		row.append(networkBluetoothButton('pair', networkLabel('pair', 'Pair'), address));
	}
	if (!device.trusted) {
		row.append(networkBluetoothButton('trust', networkLabel('trust', 'Trust'), address));
	}
	if (device.paired || device.trusted) {
		row.append(networkBluetoothButton('remove', networkLabel('forget', 'Forget'), address));
	}
	return row;
}

function networkBluetoothRenderList(selector, devices, emptyText) {
	var box = $(selector).empty();
	if (!devices || !devices.length) {
		box.append($('<div>').addClass('network_empty').text(emptyText));
		return;
	}
	for (var i = 0; i < devices.length; i++) {
		box.append(networkBluetoothRow(devices[i]));
	}
}

function networkRenderBluetooth(data) {
	data = data || {};
	var power = networkDom('#network_bluetooth_power');
	if (!data.ok) {
		networkBluetoothError(data.error || networkT('The Bluetooth status could not be read.'));
		networkDom('#network_bluetooth_status').text('');
		power.prop('disabled', true).attr('aria-pressed', 'false');
		networkBluetoothRenderList('#network_bluetooth_connected', [], networkT('No Bluetooth device is connected.'));
		networkBluetoothRenderList('#network_bluetooth_paired', [], networkT('No paired Bluetooth devices.'));
		networkBluetoothRenderList('#network_bluetooth_found', [], networkT('Press Scan to list Bluetooth devices.'));
		return;
	}
	networkBluetoothError('');
	var adapter = data.adapter || {};
	var present = !!adapter.present;
	var powered = !!adapter.powered;
	if (!present) {
		networkDom('#network_bluetooth_status').text(networkT('No Bluetooth adapter found.'));
	}
	else {
		var name = adapter.name || adapter.address || '';
		networkDom('#network_bluetooth_status').text(
			networkT('Adapter') + ': ' + name + ' — ' + (powered ? networkT('Powered') : networkT('Off'))
		);
	}
	power.prop('disabled', !present)
		.attr('aria-pressed', powered ? 'true' : 'false')
		.toggleClass('network_off', present && !powered)
		.attr('title', powered ? networkT('Turn the adapter off') : networkT('Turn the adapter on'))
		.text(powered ? networkT('Adapter on') : networkT('Adapter off'));
	networkDom('#network_bluetooth_scan').prop('disabled', !present || !powered);
	networkBluetoothRenderList('#network_bluetooth_connected', data.connected || [],
		networkT('No Bluetooth device is connected.'));
	networkBluetoothRenderList('#network_bluetooth_paired', data.paired || [],
		networkT('No paired Bluetooth devices.'));
	networkBluetoothRenderList('#network_bluetooth_found', data.found || [],
		networkT('Press Scan to list Bluetooth devices.'));
}

function networkBluetoothRefresh() {
	if (!networkDom('#network_app').length || !networkDom('#network_panel_bluetooth').length) { return; }
	networkGet('bluetooth/status', {}, function(data) { networkRenderBluetooth(data); });
}

function networkBluetoothMaybeRefresh() {
	if (typeof document !== 'undefined' && document.hidden) { return; }
	if (!networkDom('#network_app').length || !networkDom('#network_panel_bluetooth').length) { return; }
	if (networkDom('#network_panel_bluetooth').prop('hidden')) { return; }
	networkBluetoothRefresh();
}

// The template draws the first tab. Apply the remembered one once per rendered
// window, including a fresh open and a windowMaker re-render (both give a fresh
// .network_app node, so the in-memory mark comes with it and is never stored in
// a shell).
function networkTabRestore(win) {
	var w = networkResolveWindow(win);
	var app = w.length ? w.find('.network_app').first() : $();
	if (!app.length || app[0].networkTabReady) { return; }
	app[0].networkTabReady = true;
	networkTabShow(networkTabStored(w), false, w);
}

function networkTabSeedNode(node) {
	if (!node || node.nodeType !== 1) { return; }
	var apps = [];
	if (node.matches && node.matches('.network_app')) { apps.push(node); }
	if (node.querySelectorAll) {
		var found = node.querySelectorAll('.network_app');
		for (var i = 0; i < found.length; i++) { apps.push(found[i]); }
	}
	for (var j = 0; j < apps.length; j++) {
		networkTabRestore($(apps[j]).closest('.wind[app="network"]'));
	}
}

function networkTabWatch() {
	networkTabSeedNode(document.body);
	if (network_tab_observer || typeof MutationObserver !== 'function' || !document.body) { return; }
	network_tab_observer = new MutationObserver(function (records) {
		for (var i = 0; i < records.length; i++) {
			var added = records[i].addedNodes || [];
			for (var j = 0; j < added.length; j++) {
				var node = added[j];
				if (!node || node.nodeType !== 1) { continue; }
				if ((node.matches && node.matches('.network_app')) ||
					(node.querySelector && node.querySelector('.network_app'))) {
					networkTabSeedNode(node);
				}
			}
		}
	});
	network_tab_observer.observe(document.body, { childList: true, subtree: true });
}

var network_tab_observer = null;

$(document).on('click', '.network_tab', function() {
	var tab = $(this).attr('data-network-tab') || 'network';
	networkTabShow(tab, true, networkWind(this));
});

$(document).on('click', '#network_bluetooth_power', function() {
	if ($(this).prop('disabled')) { return; }
	var state = $(this).attr('aria-pressed') === 'true' ? 'off' : 'on';
	var button = $(this);
	button.prop('disabled', true);
	networkPost('bluetooth/action', { action: 'power', state: state }, function(response) {
		button.prop('disabled', false);
		if (!response.ok) { networkBluetoothError(response.error || networkT('The adapter could not be changed.')); }
		networkBluetoothRefresh();
	});
});

$(document).on('click', '#network_bluetooth_scan', function() {
	if ($(this).prop('disabled')) { return; }
	var button = $(this);
	button.prop('disabled', true);
	networkPost('bluetooth/scan', { state: 'on' }, function(response) {
		button.prop('disabled', false);
		if (!response.ok) { networkBluetoothError(response.error || networkT('The scan failed.')); }
		networkBluetoothRefresh();
	});
});

$(document).on('click', '.network_bluetooth_action', function() {
	var action = $(this).attr('data-action') || '';
	var address = $(this).attr('data-address') || '';
	if (!action || !address) { return; }
	var button = $(this);
	var send = function() {
		button.prop('disabled', true);
		networkPost('bluetooth/action', { action: action, address: address }, function(response) {
			button.prop('disabled', false);
			if (!response.ok) { networkBluetoothError(response.error || networkT('The Bluetooth action failed.')); }
			else { networkBluetoothError(''); }
			networkBluetoothRefresh();
		});
	};
	if (action === 'remove') {
		jawnosConfirm(networkT('Forget this Bluetooth device?'), send);
		return;
	}
	send();
});

$(document).on('click', '#network_refresh', function() {
	networkBluetoothMaybeRefresh();
});


// ---- the Remote Machines accordion -----------------------------------------
// One shared panel is moved under the machine it belongs to. The row is the
// picker, so the hidden select only feeds the existing command, input and VPN
// scripts; there is no second machine list on screen. A second press closes it.
function networkRemoteControlClose() {
	var panel = $('#remote_control');
	if (!panel.length) { return; }
	// Closing the accordion (or opening another machine's) must not leave the
	// previous machine holding this machine's pointer and keys.
	if (typeof jawnosRemoteInputRelease === 'function') { jawnosRemoteInputRelease(); }
	panel.attr('hidden', true).appendTo('#network_remote_section .network_section_body');
	$('.network_remote_panel_row').attr('hidden', true);
	$('.network_remote_toggle').attr('aria-expanded', 'false');
}

function networkRemoteControlOpen(button) {
	var btn = $(button);
	var uuid = btn.attr('machine') || '';
	var row = btn.closest('tr');
	var slot_row = row.next('.network_remote_panel_row');
	var slot = slot_row.find('.network_remote_panel_slot').first();
	var panel = $('#remote_control');
	if (!uuid || !slot.length || !panel.length) { return; }
	if (btn.attr('aria-expanded') === 'true') { networkRemoteControlClose(); return; }
	networkRemoteControlClose();
	var select = panel.find('#remote_control_machine_select');
	select.val(uuid);
	var opt = select.find('option').filter(function () { return this.value === uuid; }).first();
	var edge = opt.attr('data-edge') || 'right';
	panel.find('#remote_input_controls').attr('remote_uuid', uuid).attr('data-edge', edge);
	panel.find('#remote_input_edge').val(edge);
	panel.find('#remote_control_name').text(opt.text() || uuid);
	panel.removeAttr('hidden');
	slot.append(panel);
	slot_row.removeAttr('hidden');
	btn.attr('aria-expanded', 'true');
	if (typeof settingSetter == 'function') {
		settingSetter({ app: 'me', setting: 'remote_control_machine', value: uuid });
	}
	// tell the remote-input scripts which machine is picked, then let the VPN
	// button decide whether this machine is one of the tailnet's exit nodes
	select.trigger('change');
	if (typeof jawnosRemoteInputInit === 'function') { jawnosRemoteInputInit(); }
	if (typeof jawnosVpnRefresh === 'function') { jawnosVpnRefresh(); }
}

$(document).on('click', '.network_remote_toggle', function (e) {
	e.preventDefault();
	networkRemoteControlOpen(this);
});

// Lost/stolen shun for a Remote Machine (jawnql slice 12, job 00000903): the
// shun targets the machine's house database identity (remote_machines uuid /
// signatorial / mac), never a browser cookie row. Report lost/stolen and Clear
// shun post to the existing Device.pm-backed routes; a need_biometric reply is
// replayed by the global security guard.
$(document).on('click', '.network_remote_shun', function() {
	var b = $(this);
	var uuid = b.attr('uuid') || '';
	var state = b.attr('state') || 'lost';
	if (!uuid) { return; }
	b.prop('disabled', true);
	$.ajax({
		url: '/manager/configure/device_shun',
		type: 'POST',
		data: { uuid: uuid, state: state, timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			b.prop('disabled', false);
			if (response && response.need_biometric) { return; }
			if (!response || !response.ok) {
				b.prop('disabled', false);
				return;
			}
			window.location.reload();
		},
		error: function() {
			b.prop('disabled', false);
		}
	});
});
$(document).on('click', '.network_remote_shun_clear', function() {
	var b = $(this);
	var uuid = b.attr('uuid') || '';
	if (!uuid) { return; }
	b.prop('disabled', true);
	$.ajax({
		url: '/manager/configure/device_shun_clear',
		type: 'POST',
		data: { uuid: uuid, timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			b.prop('disabled', false);
			if (response && response.need_biometric) { return; }
			if (!response || !response.ok) {
				b.prop('disabled', false);
				return;
			}
			window.location.reload();
		},
		error: function() {
			b.prop('disabled', false);
		}
	});
});

$(document).ready(function() {
	networkTabWatch();
});

setInterval(function() {
	networkBluetoothMaybeRefresh();
}, 15000);

if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('visibilitychange', function() {
		if (!document.hidden) { networkBluetoothMaybeRefresh(); }
	});
}

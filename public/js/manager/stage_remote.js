// Stage's Remote pill: a real handset, the online code library and the Pico
// learning bench. The handset sends through the chosen IR blaster (the watch
// when it is configured); the library turns a public Toshiba or Polaroid code
// set into named remotes; a Pico receiver captures a button from an old remote
// and lets the person name it. A blaster's Learn search tries a few common
// Power codes and saves the one the device answered. Every write goes through
// the Stage IR routes, and a failure is a named error, never a pretended send.
//
// The handset is drawn for the right hand: it sits against the right edge of
// the pane with a forearm and a watch behind it, so the wrist that emits the IR
// is the one holding the screen. The face is a television, a stereo or a heat
// pump, chosen by the Stage device the person picks; the keys are disabled until
// their remote name exists on the selected emitter, so an imported or learned
// button is the only one that presses.

// The endpoint list, the code catalogue and the fetched buttons are server
// resources shared by every Stage window. What belongs to one window - the
// emitter it sends through, the device whose face it shows, its search, its
// learning bench and the heat-pump echo - lives in that window's remote slot.
var stageRemoteData = null;
var stageRemoteCatalog = null;
var stageRemoteFetched = {};
// The device registry the pill reads for its face and brand (shared records).
var stageRemoteDevices = [];
// A no-window fallback keeps the helpers usable in a bare test harness.
var stageRemoteFallback = { target: '', deviceId: null, notes: '', search: '', hpEcho: null, learn: null, probe: null, verify: null };

function stageRemoteView(win) {
	if (typeof stageWindowFor === 'function') {
		var st = stageWindowFor(win);
		if (st) { return st.remote; }
	}
	return stageRemoteFallback;
}

function stageRemoteT(text) {
	if (typeof stageT === 'function') { return stageT(text); }
	if (typeof jawnosT === 'function') { return jawnosT(text); }
	return text;
}

function stageRemoteContainer(win) {
	var w = (typeof stageWindowBind === 'function') ? stageWindowBind(win) : $();
	if (w.length) {
		var own = w.find('#stage_remote').first();
		if (own.length) { return own; }
	}
	var global = $('#stage_remote');
	if (global.length) { return global.first(); }
	var scope = (typeof stageScope === 'function') ? stageScope(w) : $('#stage').first();
	return scope.find('#stage_remote').first();
}

function stageRemoteId(endpoint) {
	if (!endpoint || endpoint.id === undefined || endpoint.id === null) { return ''; }
	return String(endpoint.id);
}

function stageRemoteLabel(endpoint, index) {
	if (endpoint && (endpoint.label || endpoint.kind)) {
		return endpoint.label || endpoint.kind;
	}
	return stageRemoteT('Endpoint') + ' ' + (index + 1);
}

function stageRemoteTrim(value) {
	if (value === undefined || value === null) { return ''; }
	return String(value).replace(/^\s+|\s+$/g, '');
}

// A whole number a person typed, or null when the field is blank or not one.
// Zero is a whole number, so the callers compare against null, never truthiness.
function stageRemoteWhole(value) {
	var text = stageRemoteTrim(value);
	if (!/^\d+$/.test(text)) { return null; }
	return parseInt(text, 10);
}

function stageRemoteEndpoints() {
	return (stageRemoteData && Array.isArray(stageRemoteData.endpoints)) ? stageRemoteData.endpoints : [];
}

function stageRemoteBlasters() {
	return stageRemoteEndpoints().filter(function (endpoint) {
		return endpoint && endpoint.kind === 'blaster';
	});
}

function stageRemoteReceivers() {
	return stageRemoteEndpoints().filter(function (endpoint) {
		return endpoint && endpoint.kind === 'receiver' && endpoint.configured;
	});
}

function stageRemoteEndpointById(id) {
	var endpoints = stageRemoteEndpoints();
	for (var i = 0; i < endpoints.length; i++) {
		if (stageRemoteId(endpoints[i]) === id) { return endpoints[i]; }
	}
	return null;
}

// The emitter the handset and the library write to. A configured watch is the
// first choice: that is the wrist that sends the signal. A Pico blaster is the
// fallback when no watch is configured yet.
function stageRemoteTargetEndpoint(win) {
	var view = stageRemoteView(win);
	var chosen = stageRemoteEndpointById(view.target);
	if (chosen && chosen.kind === 'blaster') { return chosen; }
	var blasters = stageRemoteBlasters();
	var i;
	for (i = 0; i < blasters.length; i++) {
		if (blasters[i].configured && blasters[i].source === 'watch') { return blasters[i]; }
	}
	for (i = 0; i < blasters.length; i++) {
		if (blasters[i].configured) { return blasters[i]; }
	}
	return blasters.length ? blasters[0] : null;
}

function stageRemoteStoredNames(endpoint) {
	var names = {};
	if (!endpoint || !Array.isArray(endpoint.remotes)) { return names; }
	endpoint.remotes.forEach(function (remote) {
		if (remote && remote.name) { names[String(remote.name)] = true; }
	});
	return names;
}

// ------------------------------------------------------------------- loading

function stageRemoteInit() {
	var w = stageWindowBind();
	var container = stageRemoteContainer(w);
	if (!container.length) { return; }
	if (container.data('stageRemoteReady')) { return; }
	container.data('stageRemoteReady', true);
	container.addClass('stage_remote');
	container.empty();
	container.append($('<div>', {
		'class': 'stage_remote_note', text: stageRemoteT('Reading the remotes...'),
	}));
	stageRemoteLoadDevices();
	stageRemoteLoad();
}

function stageRemoteLoad(onDone, win) {
	var w = stageWindowBind(win);
	var container = stageRemoteContainer(w);
	if (!container.length) { return; }

	$.ajax({ url: '/manager/stage/ir', type: 'GET', dataType: 'json' })
		.done(function (response) {
			stageWindowBind(w);
			if (!response || !response.ok || !Array.isArray(response.endpoints)) {
				stageRemoteUnavailable((response && response.error) || '');
			}
			else {
				stageRemoteData = response;
				var view = stageRemoteView(w);
				if (!view.target) {
					var target = stageRemoteTargetEndpoint(w);
					if (target) { view.target = stageRemoteId(target); }
				}
				stageRemoteLoadCatalog();
				stageRemoteRender();
			}
			if (typeof onDone === 'function') { onDone(response); }
		})
		.fail(function (xhr) {
			stageWindowBind(w);
			if (xhr && (xhr.status === 404 || xhr.status === 405)) {
				stageRemoteUnavailable('');
			}
			else {
				stageRemoteError(stageRemoteT('I could not read the remotes.'));
			}
			if (typeof onDone === 'function') { onDone(null); }
		});
}

// The catalogue is code on the server, so this only lists the choices; a
// source's buttons are fetched when a person presses Look up codes.
function stageRemoteLoadCatalog() {
	if (stageRemoteCatalog) { return; }
	$.ajax({ url: '/manager/stage/ir/codes', type: 'GET', dataType: 'json', cache: false })
		.done(function (response) {
			if (response && response.ok && Array.isArray(response.sources)) {
				stageRemoteCatalog = response.sources;
				stageRemoteRender();
			}
		});
}

// The device registry is the same store the Devices pill edits. One read is
// enough: a device selects the face and brand, while the emitter still stores
// and sends the codes. A registry this pill cannot read leaves the generic
// television face in place; it is not an error worth a note.
function stageRemoteLoadDevices(onDone, win) {
	var w = stageWindowBind(win);
	$.ajax({ url: '/manager/stage/devices', type: 'GET', dataType: 'json' })
		.done(function (response) {
			stageWindowBind(w);
			if (response && response.ok && Array.isArray(response.devices)) {
				stageRemoteDevices = response.devices;
				stageRemoteRestoreDevice(w);
				if (stageRemoteData) { stageRemoteRender(); }
			}
			if (typeof onDone === 'function') { onDone(response); }
		})
		.fail(function () {
			stageWindowBind(w);
			if (typeof onDone === 'function') { onDone(null); }
		});
}

// Only a device that can own a handset is offered: one that names a skin or a
// brand, or whose kind is a television, a sound system or a heat pump. A lamp,
// a relay or a DMX node is not a remote.
var stageRemoteDeviceKinds = ['tv', 'screen', 'receiver', 'amp', 'speaker', 'heat-pump'];

function stageRemoteCandidateDevices() {
	return stageRemoteDevices.filter(function (device) {
		if (!device || typeof device !== 'object') { return false; }
		if (stageRemoteTrim(device.skin) || stageRemoteTrim(device.brand)) { return true; }
		var kind = stageRemoteTrim(device.kind).toLowerCase();
		return $.inArray(kind, stageRemoteDeviceKinds) >= 0;
	});
}

// The registry keys a device by its name (a save and a delete do the same), so
// the select's value is the name. A uuid is only a fallback for an odd row.
function stageRemoteDeviceKey(device) {
	return stageRemoteTrim(device && device.name) || stageRemoteTrim(device && device.uuid);
}

// The handset's chosen device is remembered the same way the Stage pill is:
// per window, with a house-wide fallback for a new window. The saved key is a
// device name, so a renamed or removed device falls through to the default.
var stageRemoteGenericDevice = '__generic__';

function stageRemoteDeviceStoreKey(win) {
	var id = (typeof stageWindowId === 'function') ? stageWindowId(win) : '';
	return 'stage_remote_device:' + (id || 'main');
}

function stageRemoteDeviceRead(win) {
	var key = '';
	try { key = localStorage.getItem(stageRemoteDeviceStoreKey(win)) || ''; } catch (e) { key = ''; }
	if (!key) {
		try { key = localStorage.getItem('stage_remote_device') || ''; } catch (e) { key = ''; }
	}
	return key;
}

function stageRemoteDeviceWrite(win, key) {
	var saved = String(key || '');
	if (!saved) { saved = stageRemoteGenericDevice; }
	try {
		localStorage.setItem(stageRemoteDeviceStoreKey(win), saved);
		localStorage.setItem('stage_remote_device', saved);
	} catch (e) {}
}

function stageRemoteRestoreDevice(win) {
	var view = stageRemoteView(win);
	if (view.deviceId !== null && view.deviceId !== undefined && view.deviceId !== '') { return; }
	var saved = stageRemoteDeviceRead(win);
	if (!saved) { return; }
	if (saved === stageRemoteGenericDevice) {
		view.deviceId = '';
		return;
	}
	var devices = stageRemoteCandidateDevices();
	for (var i = 0; i < devices.length; i++) {
		if (stageRemoteDeviceKey(devices[i]) === saved) {
			view.deviceId = saved;
			return;
		}
	}
}

function stageRemoteDeviceLabel(device) {
	var name = stageRemoteTrim(device && device.name).replace(/_+/g, ' ');
	if (name) { return name; }
	return stageRemoteTrim(device && device.brand) || stageRemoteT('Device');
}

// Names are stored as the house's keys (lower case, underscores), so compare
// them the same way. A brand and a name are both allowed to match the emitter
// label, which is how a "Living Room TV" emitter finds its device.
function stageRemoteFold(value) {
	return stageRemoteTrim(value).toLowerCase().replace(/_+/g, ' ').replace(/\s+/g, ' ');
}

function stageRemoteDefaultDeviceId(devices) {
	var endpoint = stageRemoteTargetEndpoint();
	var label = endpoint ? stageRemoteFold(stageRemoteLabel(endpoint, 0)) : '';
	if (label) {
		for (var i = 0; i < devices.length; i++) {
			var brand = stageRemoteFold(devices[i].brand);
			var name = stageRemoteFold(devices[i].name);
			if (brand && label.indexOf(brand) >= 0) { return stageRemoteDeviceKey(devices[i]); }
			if (name && (label.indexOf(name) >= 0 || name.indexOf(label) >= 0)) {
				return stageRemoteDeviceKey(devices[i]);
			}
		}
	}
	return devices.length ? stageRemoteDeviceKey(devices[0]) : '';
}

function stageRemoteSelectedDevice() {
	var devices = stageRemoteCandidateDevices();
	if (!devices.length) { return null; }
	var view = stageRemoteView();
	if (view.deviceId === null) { view.deviceId = stageRemoteDefaultDeviceId(devices); }
	if (!view.deviceId) { return null; }
	for (var i = 0; i < devices.length; i++) {
		if (stageRemoteDeviceKey(devices[i]) === view.deviceId) { return devices[i]; }
	}
	return null;
}

// A device's `remotes` map is handset key -> the name the emitter stored. The
// key is normalized the way Devices.pm `_key` does it, so `volume up`,
// `volume_up` and `Volume Up` are one name. With no map, the canonical key is
// the stored name, exactly as before.
function stageRemoteMapKey(name) {
	var key = stageRemoteTrim(name).toLowerCase();
	key = key.replace(/[\x00-\x1f\x7f]+/g, '');
	key = key.replace(/\s+/g, '_').replace(/_+/g, '_');
	return key.replace(/^_+|_+$/g, '');
}

function stageRemoteDeviceRemotes(device) {
	var map = {};
	if (!device || !device.remotes || typeof device.remotes !== 'object'
		|| $.isArray(device.remotes)) { return map; }
	$.each(device.remotes, function (raw, value) {
		var key = stageRemoteMapKey(raw);
		var name = stageRemoteTrim(value);
		if (key && name) { map[key] = name; }
	});
	return map;
}

function stageRemoteMappedName(device, name) {
	var map = stageRemoteDeviceRemotes(device);
	return map[stageRemoteMapKey(name)] || name;
}

function stageRemoteUnavailable(detail) {
	var container = stageRemoteContainer();
	if (!container.length) { return; }
	container.empty();
	container.append($('<div>', {
		'class': 'stage_remote_unavailable',
		text: stageRemoteT('IR routes are not available yet.'),
	}));
	if (detail) {
		container.append($('<div>', { 'class': 'stage_remote_detail', text: detail }));
	}
}

function stageRemoteError(text) {
	var note = stageRemoteContainer().find('.stage_remote_note').first();
	if (note.length) {
		note.addClass('is_error').text(text);
		return;
	}
	var container = stageRemoteContainer();
	container.append($('<div>', { 'class': 'stage_remote_note is_error', text: text }));
}

function stageRemoteNotice(text) {
	var note = stageRemoteContainer().find('.stage_remote_note').first();
	if (note.length) {
		note.removeClass('is_error').text(text);
	}
}

// ------------------------------------------------------------------ writing

// Which road carried a send: the returned `via` names the watch's LAN relay,
// the board's socket, or the Bluetooth bridge. The note says it, so a person
// knows whether the watch was reached over WiFi or over the bridge.
function stageRemoteRoadText(via) {
	if (via === 'relay') { return stageRemoteT('Sent over Bluetooth.'); }
	if (via === 'http') { return stageRemoteT('Sent over the LAN.'); }
	if (via === 'board') { return stageRemoteT('Sent over the board.'); }
	return stageRemoteT('Done.');
}

// A sighting's age in the words a person reads, not a millisecond count.
function stageRemoteAgeText(ms) {
	if (ms === null || ms === undefined) { return stageRemoteT('at an unknown time'); }
	var mins = Math.max(0, Math.round(ms / 60000));
	if (mins < 1) { return stageRemoteT('just now'); }
	if (mins < 60) { return mins + ' ' + stageRemoteT('min ago'); }
	var hours = Math.round(mins / 60);
	if (hours < 48) { return hours + ' ' + stageRemoteT('h ago'); }
	return Math.round(hours / 24) + ' ' + stageRemoteT('d ago');
}

// The read-only preflight the send route returns for a watch: the stored LAN
// address, the last Bluetooth sighting and its age, whether this machine can
// use the bridge, and which machine the watch is paired to. A failure shows it
// beside the named error, so a stale LAN address or an old sighting is visible.
function stageRemotePreflightText(preflight) {
	if (!preflight || preflight.source !== 'watch') { return ''; }
	var parts = [];
	if (preflight.address) {
		parts.push(stageRemoteT('LAN address') + ' ' + preflight.address
			+ (preflight.address_stale ? ' ' + stageRemoteT('(stale)') : ''));
	}
	var sighting = preflight.sighting || null;
	if (sighting && sighting.ip) {
		parts.push(stageRemoteT('Bluetooth sighting') + ' ' + stageRemoteAgeText(sighting.age_ms)
			+ ' ' + stageRemoteT('at') + ' ' + sighting.ip
			+ (preflight.sighting_stale ? ' ' + stageRemoteT('(stale)') : ''));
	}
	else if (sighting) {
		parts.push(stageRemoteT('Bluetooth sighting') + ' ' + stageRemoteAgeText(sighting.age_ms)
			+ (preflight.sighting_stale ? ' ' + stageRemoteT('(stale)') : ''));
	}
	else {
		parts.push(stageRemoteT('no Bluetooth sighting on this machine'));
	}
	parts.push(preflight.bridge_capable
		? stageRemoteT('Bluetooth is available here')
		: stageRemoteT('Bluetooth is not available here'));
	if (preflight.homebase) {
		parts.push(stageRemoteT('paired to') + ' ' + preflight.homebase
			+ (preflight.this_homebase ? ' ' + stageRemoteT('(this machine)') : ''));
	}
	return parts.join(' · ');
}

function stageRemoteFailureText(response) {
	var text = (response && response.error) || stageRemoteT('That did not take.');
	var detail = stageRemotePreflightText(response && response.preflight);
	return detail ? text + ' ' + detail : text;
}

function stageRemotePost(url, data, onOk, onFail) {
	var w = stageWindowBind();
	$.ajax({ url: url, type: 'POST', dataType: 'json', data: data })
		.done(function (response) {
			stageWindowBind(w);
			if (!response || !response.ok || (response.error && response.sent === 0)) {
				stageRemoteError(stageRemoteFailureText(response));
				return;
			}
			if (onOk) { onOk(response); }
			stageRemoteNotice((response && response.speech) || stageRemoteRoadText(response && response.via));
		})
		.fail(function (xhr) {
			stageWindowBind(w);
			var body = (xhr && xhr.responseJSON) || {};
			stageRemoteError(stageRemoteFailureText({
				error: body.error || stageRemoteT('The request failed.'),
				preflight: body.preflight,
			}));
			if (onFail) { onFail(xhr); }
		});
}

function stageRemoteSend(endpointId, name, onSent) {
	stageRemotePost('/manager/stage/ir/send', {
		endpoint: endpointId, name: name,
	}, onSent || null);
}

function stageRemoteDelete(endpointId, name) {
	stageRemotePost('/manager/stage/ir/delete', {
		endpoint: endpointId, name: name,
	}, function () {
		stageRemoteLoad();
	});
}

function stageRemoteFlash(button, ok) {
	if (!button || !button.length) { return; }
	button.removeClass('is_sending is_sent is_missed');
	button.addClass(ok ? 'is_sent' : 'is_missed');
	setTimeout(function () {
		button.removeClass('is_sent is_missed');
	}, 520);
}

// A blaster's Learn search: the page steps a short list of common Power codes
// through /manager/stage/ir/probe. The person stops on the code the device
// answered, and that candidate is saved as the remote. Nothing is stored until
// that save.
function stageRemoteProbeStop(keep) {
	var state = stageRemoteView().probe;
	if (state && state.timer) {
		clearTimeout(state.timer);
		state.timer = null;
	}
	if (!keep) {
		stageRemoteView().probe = null;
		stageRemoteRender();
	}
}

function stageRemoteProbeStart(endpoint) {
	stageRemoteProbeStop(true);
	var state = {
		endpoint: stageRemoteId(endpoint),
		current: 0,
		next: 0,
		total: 0,
		candidate: null,
		timer: null,
		finished: false,
	};
	stageRemoteView().probe = state;
	stageRemoteRender();
	stageRemoteProbeStep(endpoint, state);
}

function stageRemoteProbeStep(endpoint, state) {
	state.timer = null;
	var device = stageRemoteSelectedDevice();
	$.ajax({
		url: '/manager/stage/ir/probe',
		type: 'POST',
		dataType: 'json',
		data: {
			endpoint: stageRemoteId(endpoint),
			brand: device ? (device.brand || '') : '',
			kind: device ? (device.kind || '') : '',
			step: state.next,
		},
	})
		.done(function (response) {
			if (stageRemoteView().probe !== state) { return; }
			if (!response || !response.ok || !response.candidate
				|| (response.error && response.sent === 0)) {
				stageRemoteProbeStop(false);
				stageRemoteError(stageRemoteFailureText(response));
				return;
			}
			state.candidate = response.candidate;
			state.current = response.step;
			state.next = response.next;
			state.total = response.total || (response.step + 1);
			state.finished = !!response.done;
			stageRemoteRender();
			if (!state.finished) {
				state.timer = setTimeout(function () {
					stageRemoteProbeStep(endpoint, state);
				}, 2500);
			}
		})
		.fail(function (xhr) {
			if (stageRemoteView().probe !== state) { return; }
			stageRemoteProbeStop(false);
			var body = (xhr && xhr.responseJSON) || {};
			stageRemoteError(stageRemoteFailureText({
				error: body.error || stageRemoteT('The request failed.'),
				preflight: body.preflight,
			}));
		});
}

function stageRemoteProbeWorked(endpoint) {
	var state = stageRemoteView().probe;
	if (!state || !state.candidate) {
		stageRemoteError(stageRemoteT('No code has been tried yet.'));
		return;
	}
	var candidate = state.candidate;
	var device = stageRemoteSelectedDevice();
	var map = stageRemoteDeviceRemotes(device);
	var fallback = map[stageRemoteMapKey('Power')]
		|| ((device && device.brand ? device.brand + ' ' : '') + 'Power');
	if (typeof jawnosPrompt !== 'function') { return; }
	jawnosPrompt(stageRemoteT('Name this remote'), fallback, function (value) {
		var name = stageRemoteTrim(value);
		if (!name) {
			stageRemoteError(stageRemoteT('A remote needs a name before it can be saved.'));
			return;
		}
		var data = {
			endpoint: stageRemoteId(endpoint),
			name: name,
			seq: candidate.seq,
			pin: (Array.isArray(endpoint.pins) && endpoint.pins.length) ? endpoint.pins[0] : undefined,
		};
		if (candidate.protocol === 'NEC') {
			data.protocol = 'NEC';
			data.address = candidate.address;
			data.command = candidate.command;
			data.bits = candidate.bits;
			data.repeats = candidate.repeats;
		}
		stageRemotePost('/manager/stage/ir/save', data, function () {
			stageRemoteView().probe = null;
			stageRemoteLoad();
		});
	});
}

function stageRemoteProbePanel(endpoint) {
	var id = stageRemoteId(endpoint);
	var state = stageRemoteView().probe;
	var panel = $('<section>', { 'class': 'stage_remote_learn_panel stage_remote_probe' });
	panel.append($('<h4>', { text: stageRemoteT('Learn the remote') }));
	if (state && state.endpoint === id) {
		var progress = state.candidate
			? stageRemoteT('Trying') + ' ' + (state.current + 1) + ' '
				+ stageRemoteT('of') + ' ' + state.total
				+ (state.candidate.label ? ': ' + state.candidate.label : '')
			: stageRemoteT('Starting...');
		panel.append($('<div>', { 'class': 'stage_remote_learn_wait', text: progress }));
		if (state.finished) {
			panel.append($('<p>', {
				'class': 'stage_remote_learn_note',
				text: stageRemoteT('The list ended. Press That worked if the device responded.'),
			}));
		}
		var worked = $('<button>', {
			type: 'button', 'class': 'stage_remote_learn_button stage_remote_probe_worked',
			text: stageRemoteT('That worked'),
		});
		worked.on('click', function () { stageRemoteProbeWorked(endpoint); });
		var stop = $('<button>', {
			type: 'button', 'class': 'stage_remote_learn_button stage_remote_probe_stop',
			text: stageRemoteT('Stop'),
		});
		stop.on('click', function () { stageRemoteProbeStop(false); });
		panel.append(worked);
		panel.append(stop);
		return panel;
	}

	panel.append($('<p>', {
		'class': 'stage_remote_learn_note',
		text: endpoint && endpoint.source === 'watch'
			? stageRemoteT('Point the watch at the device and press Learn. It tries a few common Power codes; press That worked when the device responds.')
			: stageRemoteT('Point the blaster at the device and press Learn. It tries a few common Power codes; press That worked when the device responds.'),
	}));
	var learn = $('<button>', {
		type: 'button', 'class': 'stage_remote_learn_button stage_remote_probe_start',
		text: stageRemoteT('Learn'),
	});
	learn.on('click', function () { stageRemoteProbeStart(endpoint); });
	panel.append(learn);
	return panel;
}

// A Pico receiver can prove the emitter: it listens for the watch's send and
// the captured sequence is compared to the one sent. The existing bench below
// is still the place to learn a device's own remote.
function stageRemoteVerifyStop(keep) {
	var state = stageRemoteView().verify;
	if (state && state.timer) {
		clearTimeout(state.timer);
		state.timer = null;
	}
	if (!keep) {
		stageRemoteView().verify = null;
		stageRemoteRender();
	}
}

function stageRemoteVerifyRemote(blaster, device) {
	var remotes = (blaster && Array.isArray(blaster.remotes)) ? blaster.remotes : [];
	var map = stageRemoteDeviceRemotes(device);
	var want = map[stageRemoteMapKey('Power')];
	var fallback = '';
	for (var i = 0; i < remotes.length; i++) {
		var item = remotes[i];
		if (!item || !item.name || item.pending) { continue; }
		if (item.name === want) { return String(item.name); }
		if (!fallback) { fallback = String(item.name); }
	}
	return fallback;
}

function stageRemoteVerifyStart(blaster, receiver, remote) {
	stageRemoteVerifyStop(true);
	var before = {};
	(receiver.remotes || []).forEach(function (item) {
		if (item && item.name) { before[String(item.name)] = true; }
	});
	var state = {
		blaster: stageRemoteId(blaster),
		receiver: stageRemoteId(receiver),
		remote: remote,
		before: before,
		sent: null,
		result: '',
		timer: null,
		stopAt: 0,
		comparison: null,
	};
	stageRemoteView().verify = state;
	stageRemoteRender();
	stageRemotePost('/manager/stage/ir/verify', {
		phase: 'start',
		blaster: state.blaster,
		receiver: state.receiver,
		name: remote,
	}, function (response) {
		state.sent = response.sent;
		if (response.receiver_started === 0) {
			state.result = 'no_receiver';
			stageRemoteRender();
			return;
		}
		state.stopAt = Date.now() + (Number(response.capture_ms) || 3000) + 3500;
		stageRemoteRender();
		stageRemoteVerifyPoll();
	}, function () {
		if (stageRemoteView().verify === state) {
			stageRemoteView().verify = null;
			stageRemoteRender();
		}
	});
}

function stageRemoteVerifyPoll() {
	var state = stageRemoteView().verify;
	if (!state || state.result) { return; }
	if (Date.now() > state.stopAt) {
		state.result = 'none';
		stageRemoteRender();
		return;
	}
	$.ajax({ url: '/manager/stage/ir', type: 'GET', dataType: 'json', cache: false })
		.done(function (response) {
			if (!response || !response.ok || !Array.isArray(response.endpoints)) { return; }
			stageRemoteData = response;
			var receiver = stageRemoteEndpointById(state.receiver);
			var remotes = (receiver && Array.isArray(receiver.remotes)) ? receiver.remotes : [];
			var capture = null;
			remotes.forEach(function (item) {
				if (capture || !item || !item.pending || !item.name) { return; }
				if (!state.before[String(item.name)]) { capture = item; }
			});
			if (!capture) {
				state.timer = setTimeout(stageRemoteVerifyPoll, 700);
				return;
			}
			$.ajax({
				url: '/manager/stage/ir/verify',
				type: 'POST',
				dataType: 'json',
				data: {
					phase: 'finish',
					blaster: state.blaster,
					receiver: state.receiver,
					name: state.remote,
					sent: state.sent,
					capture_name: capture.name,
				},
			})
				.done(function (answer) {
					if (stageRemoteView().verify !== state) { return; }
					state.comparison = (answer && answer.comparison) || null;
					state.result = (answer && answer.match) ? 'heard' : 'different';
					stageRemoteLoad();
				})
				.fail(function () {
					state.result = 'error';
					stageRemoteRender();
				});
		})
		.fail(function () {
			state.timer = setTimeout(stageRemoteVerifyPoll, 700);
		});
}

function stageRemoteVerifyPanel(receivers) {
	var blasters = stageRemoteBlasters();
	if (!blasters.length || !receivers.length) { return null; }
	var blaster = stageRemoteTargetEndpoint();
	if (!blaster) { return null; }
	var device = stageRemoteSelectedDevice();
	var remote = stageRemoteVerifyRemote(blaster, device);
	var state = stageRemoteView().verify;
	var active = state && state.blaster === stageRemoteId(blaster);
	var panel = $('<section>', { 'class': 'stage_remote_learn_panel stage_remote_verify_panel' });
	panel.append($('<h4>', { text: stageRemoteT('Verify the emitter') }));
	if (active) {
		var status = stageRemoteT('Listening on the Pico and sending') + ' ' + state.remote + '...';
		if (state.result === 'heard') {
			status = stageRemoteT('The Pico heard the watch. The emitter works.');
		}
		else if (state.result === 'different') {
			status = stageRemoteT('The Pico heard a different code. The watch emitted, but not the selected remote.');
		}
		else if (state.result === 'none') {
			status = stageRemoteT('The Pico heard nothing. Check the watch is aimed at the Pico sensor and close enough.');
		}
		else if (state.result === 'no_receiver') {
			status = stageRemoteT('The Pico did not answer. Check its link and try again.');
		}
		else if (state.result === 'error') {
			status = stageRemoteT('The comparison failed. Try again.');
		}
		panel.append($('<div>', { 'class': 'stage_remote_learn_wait', text: status }));
		if (state.result) {
			var again = $('<button>', {
				type: 'button', 'class': 'stage_remote_learn_button stage_remote_verify_again',
				text: stageRemoteT('Verify again'),
			});
			again.on('click', function () {
				var receiver = stageRemoteEndpointById(state.receiver) || receivers[0];
				stageRemoteVerifyStart(blaster, receiver, state.remote);
			});
			panel.append(again);
		}
		var stop = $('<button>', {
			type: 'button', 'class': 'stage_remote_learn_button stage_remote_verify_stop',
			text: stageRemoteT('Stop'),
		});
		stop.on('click', function () { stageRemoteVerifyStop(false); });
		panel.append(stop);
		return panel;
	}

	panel.append($('<p>', {
		'class': 'stage_remote_learn_note',
		text: remote
			? stageRemoteT('Point the watch at the Pico sensor. The Pico listens, the watch sends') + ' ' + remote + ' ' + stageRemoteT('and the capture is compared to what was sent.')
			: stageRemoteT('Store a remote on the blaster first, then verify it here.'),
	}));
	if (!remote) { return panel; }
	var select = $('<select>', { 'class': 'stage_remote_verify_receiver' });
	receivers.forEach(function (endpoint, index) {
		select.append($('<option>', {
			value: stageRemoteId(endpoint),
			text: stageRemoteLabel(endpoint, index),
		}));
	});
	var field = $('<label>', { 'class': 'stage_remote_field' });
	field.append($('<span>', { text: stageRemoteT('Pico receiver') }));
	field.append(select);
	panel.append(field);
	var verify = $('<button>', {
		type: 'button', 'class': 'stage_remote_learn_button stage_remote_verify_start',
		text: stageRemoteT('Verify'),
	});
	verify.on('click', function () {
		var receiver = stageRemoteEndpointById(String(select.val() || '')) || receivers[0];
		stageRemoteVerifyStart(blaster, receiver, remote);
	});
	panel.append(verify);
	panel.append($('<p>', {
		'class': 'stage_remote_learn_note',
		text: stageRemoteT('If the Pico hears the watch but the device still does not respond, learn the device remote in the bench below.'),
	}));
	return panel;
}

// ----------------------------------------------------------------- rendering

function stageRemoteRender() {
	var container = stageRemoteContainer();
	if (!container.length) { return; }
	container.empty();

	var note = $('<div>', { 'class': 'stage_remote_note' });
	container.append(note);

	var endpoints = stageRemoteEndpoints();
	if (!endpoints.length) {
		// No emitter yet: the handset still draws (every key disabled, the
		// screen saying so) with the library under it, so the page reads as
		// the remote it will become instead of a bare sentence.
		note.text(stageRemoteT('No IR endpoints are attached. Add a blaster or the watch in Setup, then import or learn its buttons below.'));
	}
	else {
		note.text(stageRemoteView().notes || stageRemoteT('The handset sends through the chosen emitter; the library and the Pico learn into it.'));
	}

	container.append(stageRemoteHandset());
	container.append(stageRemoteLibraryPanel());
	var learn = stageRemoteLearnPanel();
	if (learn) { container.append(learn); }
	container.append(stageRemoteEndpointSection(endpoints));
}

// ---------------------------------------------------------------- the skin

// The brands a Stage emitter label or device name may carry. A skin is a small
// descriptor the handset draws itself from: the face is the body and the layout
// is data, so a stereo or heat-pump face reuses the same canonical keys and the
// send path never learns about it.
var stageRemoteSkinBrands = ['Toshiba', 'Polaroid', 'Samsung', 'Sony', 'LG'];
var stageRemoteSkinFaces = ['tv', 'stereo', 'heatpump'];
var stageRemoteSkinBodies = {
	tv: 'stage_remote_body_tv',
	stereo: 'stage_remote_body_stereo',
	heatpump: 'stage_remote_body_heatpump'
};

// The canonical brand spelling when a piece of text names one, or '' when it
// does not. Only a device's own `brand` may be an unknown maker; a name or an
// emitter label must match this list to name the plate.
function stageRemoteBrandMatch(value) {
	var text = stageRemoteTrim(value);
	if (!text) { return ''; }
	for (var i = 0; i < stageRemoteSkinBrands.length; i++) {
		var name = stageRemoteSkinBrands[i];
		var pattern = new RegExp('(^|\\W)' + name + '(\\W|$)', 'i');
		if (pattern.test(text)) { return name; }
	}
	return '';
}

function stageRemoteSkinFace(device) {
	var face = stageRemoteTrim(device && device.skin).toLowerCase();
	if (face === 'heat-pump') { face = 'heatpump'; }
	if ($.inArray(face, stageRemoteSkinFaces) >= 0) { return face; }
	var kind = stageRemoteTrim(device && device.kind).toLowerCase();
	if (kind === 'screen' || kind === 'tv') { return 'tv'; }
	if (kind === 'receiver' || kind === 'amp' || kind === 'speaker') { return 'stereo'; }
	if (kind === 'heat-pump') { return 'heatpump'; }
	return 'tv';
}

function stageRemoteSkin(target, device) {
	var face = stageRemoteSkinFace(device);
	var brand = stageRemoteTrim(device && device.brand);
	var known = stageRemoteBrandMatch(brand);
	if (known) { brand = known; }
	if (!brand) { brand = stageRemoteBrandMatch(device && device.name); }
	if (!brand) { brand = stageRemoteBrandMatch(target && target.label); }
	return {
		id: face,
		face: face,
		// The plate names the device, its maker, or the mark the handset has
		// always carried; the order is device.brand, the name, the emitter label.
		brand: brand || (stageRemoteT('JawnOS') + ' \u00b7 ' + stageRemoteT('Remote')),
		device: device || null,
		body: stageRemoteSkinBodies[face] || stageRemoteSkinBodies.tv,
		layout: stageRemoteLayout(face),
	};
}

// Each row is data: a plain row of keys, a rocker pair, the directional pad,
// the number pad, or the heat-pump display strip. The key names are the
// canonical names the library, the emitter and the send route already use.
function stageRemoteLayout(face) {
	if (face === 'stereo') {
		return [
			{ kind: 'row', keys: [
				{ name: 'Power', label: 'Power', cls: 'is_power' },
				{ name: 'Input', label: 'Input' },
				{ name: 'Mute', label: 'Mute' }
			] },
			{ kind: 'rockers', slots: [
				{ rocker: { label: 'Vol', up: 'Volume Up', down: 'Volume Down' } },
				{ key: { name: 'Play', label: 'Play' } },
				{ key: { name: 'Pause', label: 'Pause' } }
			] },
			{ kind: 'row', keys: [
				{ name: 'Previous', label: 'Previous' },
				{ name: 'Next', label: 'Next' }
			] }
		];
	}
	if (face === 'heatpump') {
		return [
			{ kind: 'display' },
			{ kind: 'row', keys: [
				{ name: 'Power', label: 'Power', cls: 'is_power' },
				{ name: 'Mode', label: 'Mode' },
				{ name: 'Fan', label: 'Fan' }
			] },
			{ kind: 'row', keys: [
				{ name: 'Temp Up', label: '\u25b2', cls: 'is_temp' },
				{ name: 'Temp Down', label: '\u25bc', cls: 'is_temp' }
			] },
			{ kind: 'row', keys: [
				{ name: 'Humidity Up', label: 'Humid \u25b2', cls: 'is_temp is_humidity' },
				{ name: 'Humidity Down', label: 'Humid \u25bc', cls: 'is_temp is_humidity' }
			] },
			{ kind: 'row', keys: [
				{ name: 'Swing', label: 'Swing' },
				{ name: 'Timer', label: 'Timer' }
			] },
			{ kind: 'row', cls: 'is_minor', keys: [
				{ name: 'Turbo', label: 'Turbo' },
				{ name: 'Eco', label: 'Eco' },
				{ name: 'Sleep', label: 'Sleep' }
			] }
		];
	}
	return [
		{ kind: 'row', keys: [
			{ name: 'Power', label: 'Power', cls: 'is_power' },
			{ name: 'Input', label: 'Input' },
			{ name: 'Mute', label: 'Mute' }
		] },
		{ kind: 'rockers', slots: [
			{ rocker: { label: 'Vol', up: 'Volume Up', down: 'Volume Down' } },
			{ key: { name: 'OK', label: 'OK', cls: 'is_ok is_wide' } },
			{ rocker: { label: 'Ch', up: 'Channel Up', down: 'Channel Down' } }
		] },
		{ kind: 'dpad', cells: [
			null,
			{ name: 'Up', label: '\u25b2', cls: 'is_slim' },
			null,
			{ name: 'Left', label: '\u25c0', cls: 'is_slim' },
			{ name: 'OK', label: '\u25cf', cls: 'is_ok' },
			{ name: 'Right', label: '\u25b6', cls: 'is_slim' },
			null,
			{ name: 'Down', label: '\u25bc', cls: 'is_slim' },
			null
		] },
		{ kind: 'row', keys: [
			{ name: 'Menu', label: 'Menu' },
			{ name: 'Back', label: 'Back' }
		] },
		{ kind: 'numbers', digits: ['1', '2', '3', '4', '5', '6', '7', '8', '9', null, '0', null] }
	];
}

// The canonical labels every face draws, with the TV, stereo and climate keys
// the backend's setup route understands. A fetched source's probable buttons
// are the ones whose names match this list; the climate keys cover a heat pump,
// an air conditioner and a dehumidifier alike.
var stageRemoteCanonicalLabels = [
	'Power', 'Mode', 'Fan', 'Temp Up', 'Temp Down',
	'Humidity Up', 'Humidity Down', 'Swing', 'Timer', 'Turbo', 'Eco', 'Sleep',
	'Input', 'Mute', 'Volume Up', 'Volume Down', 'Channel Up', 'Channel Down',
	'Up', 'Down', 'Left', 'Right', 'OK', 'Menu', 'Back',
	'Play', 'Pause', 'Previous', 'Next',
	'0', '1', '2', '3', '4', '5', '6', '7', '8', '9'
];

function stageRemoteProbableLabels(buttons) {
	var present = {};
	(buttons || []).forEach(function (button) {
		if (button && button.name) { present[stageRemoteMapKey(button.name)] = true; }
	});
	return stageRemoteCanonicalLabels.filter(function (label) {
		return !!present[stageRemoteMapKey(label)];
	});
}

// A right-hand handset: the forearm and watch sit behind it on the right, so
// the wrist that emits the IR is the one holding the screen. The body and the
// keys come from the skin descriptor, so every face keeps the same arm, crown,
// plate and status screen.
function stageRemoteHandset() {
	var wrap = $('<div>', { 'class': 'stage_remote_handset_wrap' });
	wrap.append(stageRemoteArmSvg());

	var target = stageRemoteTargetEndpoint();
	var device = stageRemoteSelectedDevice();
	var skin = stageRemoteSkin(target, device);

	var handset = $('<div>', { 'class': 'stage_remote_handset ' + skin.body });
	handset.attr('data-skin', skin.face);

	// The crown carries the recessed IR window and the speaker/mic grille.
	var crown = $('<div>', { 'class': 'stage_remote_crown' });
	crown.append($('<span>', { 'class': 'stage_remote_emitter', 'aria-hidden': 'true' }));
	crown.append($('<span>', { 'class': 'stage_remote_mic', 'aria-hidden': 'true' }));
	handset.append(crown);

	// The engraved brand plate names the device, the maker, or the house mark.
	handset.append($('<div>', {
		'class': 'stage_remote_handset_brand stage_remote_brand_plate',
		text: skin.brand,
	}));

	var stored = stageRemoteStoredNames(target);
	var screen = $('<div>', { 'class': 'stage_remote_screen' });
	screen.append($('<div>', {
		'class': 'stage_remote_screen_title',
		text: target ? stageRemoteLabel(target, 0) : stageRemoteT('No emitter'),
	}));
	var subtitle = stageRemoteT('Choose an emitter in Setup.');
	if (target && target.source === 'watch') {
		subtitle = stageRemoteT('Your watch sends the signal.');
	}
	else if (target) {
		subtitle = stageRemoteT('The selected blaster sends the signal.');
	}
	if (target && !target.configured) {
		subtitle = stageRemoteT('This emitter has no address or chip id yet.');
	}
	if (target && target.relay_host) {
		subtitle += ' \u00b7 ' + stageRemoteT('via') + ' ' + target.relay_host;
	}
	screen.append($('<div>', { 'class': 'stage_remote_screen_sub', text: subtitle }));
	handset.append(screen);

	// The device chooses the face and brand; the emitter below chooses where the
	// codes are stored and sent. Generic is the shape with no device behind it.
	var devices = stageRemoteCandidateDevices();
	if (devices.length) {
		var picker = $('<label>', { 'class': 'stage_remote_device_field' });
		picker.append($('<span>', {
			'class': 'stage_remote_device_label', text: stageRemoteT('Remote for'),
		}));
		var choose = $('<select>', { 'class': 'stage_remote_device' });
		choose.append($('<option>', { value: '', text: stageRemoteT('Generic remote') }));
		devices.forEach(function (item) {
			var option = $('<option>', {
				value: stageRemoteDeviceKey(item),
				text: stageRemoteDeviceLabel(item),
			});
			if (device && stageRemoteDeviceKey(device) === stageRemoteDeviceKey(item)) {
				option.prop('selected', true);
			}
			choose.append(option);
		});
		choose.on('change', function () {
			stageWindowBind($(this));
			stageRemoteView().deviceId = String($(this).val() || '');
			stageRemoteDeviceWrite(this, stageRemoteView().deviceId);
			stageRemoteView().hpEcho = null;
			stageRemoteView().probe = null;
			stageRemoteView().verify = null;
			stageRemoteRender();
		});
		picker.append(choose);
		handset.append(picker);
	}

	var blasters = stageRemoteBlasters();
	if (blasters.length > 1) {
		var select = $('<select>', { 'class': 'stage_remote_target' });
		blasters.forEach(function (blaster) {
			var option = $('<option>', {
				value: stageRemoteId(blaster),
				text: stageRemoteLabel(blaster, 0),
			});
			if (stageRemoteId(blaster) === stageRemoteView().target) { option.prop('selected', true); }
			select.append(option);
		});
		select.on('change', function () {
			stageWindowBind($(this));
			stageRemoteView().target = String($(this).val() || '');
			stageRemoteView().hpEcho = null;
			stageRemoteView().probe = null;
			stageRemoteView().verify = null;
			stageRemoteRender();
		});
		handset.append(select);
	}

	handset.append(stageRemoteRenderLayout(skin.layout, stored, target, device));
	handset.append($('<div>', {
		'class': 'stage_remote_handset_watch',
		text: target && target.source === 'watch'
			? stageRemoteT('Emitter: the watch on this wrist')
			: stageRemoteT('Emitter: the chosen blaster'),
	}));
	wrap.append(handset);
	return wrap;
}

// Draw the chosen face's row data. A missing stored remote disables its key;
// nothing here knows which face is on screen.
function stageRemoteRenderLayout(layout, stored, target, device) {
	var keys = $('<div>', { 'class': 'stage_remote_keys' });
	(layout || []).forEach(function (row) {
		if (!row) { return; }
		if (row.kind === 'display') {
			keys.append(stageRemoteDisplay(device));
			return;
		}
		if (row.kind === 'numbers') {
			var numbers = $('<div>', { 'class': 'stage_remote_numbers' });
			(row.digits || []).forEach(function (digit) {
				if (digit === null || digit === undefined) {
					numbers.append($('<span>', { 'class': 'stage_remote_spacer' }));
					return;
				}
				numbers.append(stageRemoteKey(String(digit), String(digit), 'is_number', stored, target, device));
			});
			keys.append(numbers);
			return;
		}
		if (row.kind === 'dpad') {
			var dpad = $('<div>', { 'class': 'stage_remote_dpad' });
			(row.cells || []).forEach(function (cell) {
				if (!cell) {
					dpad.append($('<span>', { 'class': 'stage_remote_spacer' }));
					return;
				}
				dpad.append(stageRemoteSpecKey(cell, stored, target, device));
			});
			keys.append(dpad);
			return;
		}
		if (row.kind === 'rockers') {
			var rockers = $('<div>', { 'class': 'stage_remote_key_row stage_remote_rockers' });
			(row.slots || []).forEach(function (slot) {
				if (!slot) { return; }
				if (slot.rocker) {
					var rocker = $('<div>', { 'class': 'stage_remote_rocker' });
					rocker.append(stageRemoteKey('\u25b2', slot.rocker.up, 'is_slim', stored, target, device));
					rocker.append($('<span>', {
						'class': 'stage_remote_rocker_label',
						text: stageRemoteT(slot.rocker.label),
					}));
					rocker.append(stageRemoteKey('\u25bc', slot.rocker.down, 'is_slim', stored, target, device));
					rockers.append(rocker);
				}
				else if (slot.key) {
					rockers.append(stageRemoteSpecKey(slot.key, stored, target, device));
				}
			});
			keys.append(rockers);
			return;
		}
		var line = $('<div>', {
			'class': 'stage_remote_key_row' + (row.cls ? ' ' + row.cls : ''),
		});
		(row.keys || []).forEach(function (spec) {
			if (spec) { line.append(stageRemoteSpecKey(spec, stored, target, device)); }
		});
		keys.append(line);
	});
	return keys;
}

function stageRemoteSpecKey(spec, stored, target, device) {
	return stageRemoteKey(stageRemoteT(spec.label), spec.name, spec.cls || '', stored, target, device);
}

// The heat-pump face's little LCD. A device that already carries a state shows
// its mode and setpoint; a successful Temp, Mode, Fan or Humidity press then
// echoes on the strip (the window's remote `hpEcho`) until the device reports again.
// With neither, the strip is the idle face, not a reading.
function stageRemoteDisplay(device) {
	var state = (device && device.state && typeof device.state === 'object') ? device.state : {};
	var echo = stageRemoteView().hpEcho || {};
	var mode = stageRemoteTrim(echo.mode || state.mode || state.hvac_mode);
	var temp = echo.temp !== undefined && echo.temp !== null
		? String(echo.temp)
		: stageRemoteTrim(state.temperature);
	if (!temp) { temp = stageRemoteTrim(state.setpoint); }
	if (!temp) { temp = stageRemoteTrim(state.temp); }
	var tempNumber = parseFloat(temp);
	temp = isFinite(tempNumber) ? String(Math.round(tempNumber * 10) / 10) : '';
	if (temp && !/\u00b0/.test(temp)) { temp += '\u00b0'; }
	var humidity = echo.humidity !== undefined && echo.humidity !== null
		? String(echo.humidity)
		: stageRemoteTrim(state.humidity);
	var humidityNumber = parseFloat(humidity);
	humidity = isFinite(humidityNumber) ? (Math.round(humidityNumber) + '%') : '';
	var strip = $('<div>', { 'class': 'stage_remote_hp_display', 'aria-hidden': 'true' });
	strip.append($('<span>', {
		'class': 'stage_remote_hp_display_mode',
		text: mode || stageRemoteT('Auto'),
	}));
	strip.append($('<span>', {
		'class': 'stage_remote_hp_display_temp',
		text: temp || '--\u00b0',
	}));
	if (humidity) {
		strip.append($('<span>', {
			'class': 'stage_remote_hp_display_hum',
			text: humidity,
		}));
	}
	return strip;
}

// After a climate key's send is answered, move the LCD the way the press
// asked: Temp/Fan up and down by a step, Mode around its cycle. Only a press
// the server accepted echoes; a refusal leaves the strip as it was.
function stageRemoteHpPress(name, device) {
	var canonical = stageRemoteMapKey(name);
	if (canonical !== 'temp_up' && canonical !== 'temp_down'
		&& canonical !== 'mode' && canonical !== 'fan'
		&& canonical !== 'humidity_up' && canonical !== 'humidity_down') {
		return;
	}
	var state = (device && device.state && typeof device.state === 'object') ? device.state : {};
	var echo = stageRemoteView().hpEcho || {};
	var modes = ['Auto', 'Cool', 'Dry', 'Fan', 'Heat'];
	function shownTemp() {
		if (echo.temp !== undefined && echo.temp !== null) { return Number(echo.temp); }
		var raw = parseFloat(state.temperature || state.setpoint || state.temp || '');
		return isFinite(raw) ? raw : 24;
	}
	if (canonical === 'temp_up') { echo.temp = shownTemp() + 1; }
	else if (canonical === 'temp_down') { echo.temp = shownTemp() - 1; }
	else if (canonical === 'humidity_up' || canonical === 'humidity_down') {
		var current = echo.humidity !== undefined && echo.humidity !== null
			? Number(echo.humidity) : parseFloat(state.humidity || '');
		if (!isFinite(current)) { current = 50; }
		echo.humidity = Math.max(0, Math.min(100,
			current + (canonical === 'humidity_up' ? 5 : -5)));
	}
	else if (canonical === 'mode') {
		var mode = stageRemoteTrim(echo.mode || state.mode || state.hvac_mode || 'Auto');
		var at = $.inArray(mode, modes);
		echo.mode = modes[at < 0 ? 1 : (at + 1) % modes.length];
	}
	// A Fan press cycles fan speed, which this strip does not show; the key's
	// own flash is its feedback.
	if (echo.temp !== undefined && echo.temp !== null) {
		echo.temp = Math.max(10, Math.min(35, Math.round(echo.temp * 10) / 10));
	}
	stageRemoteView().hpEcho = echo;
	var strip = stageRemoteContainer().find('.stage_remote_hp_display').first();
	if (strip.length && device) {
		strip.replaceWith(stageRemoteDisplay(device));
	}
}

// The keys a held handset repeats, as a thumb held on Volume or Temp does on
// a real remote: the continuous keys only, by their canonical (unmapped) name.
function stageRemoteRepeatable(name) {
	return /^(Volume|Channel|Temp|Humidity) (Up|Down)$/.test(stageRemoteTrim(name));
}

// A handset key sends the name its device's `remotes` map gives it, and is
// disabled until that name is stored on the emitter. No map keeps the
// canonical name, so an emitter with no device behind it behaves as before.
// A press sends once; holding a continuous key keeps sending it, the way a
// thumb held on a real handset does, and releasing the key stops the repeat.
function stageRemoteKey(label, name, extraClass, stored, target, device) {
	var sendName = stageRemoteMappedName(device, name);
	var button = $('<button>', {
		type: 'button',
		'class': 'stage_remote_key ' + (extraClass || ''),
		text: label,
	});
	button.attr('data-remote-name', sendName);
	var has = !!(stored && stored[sendName]);
	if (!has) {
		button.prop('disabled', true);
		button.attr('title', stageRemoteT('Add or learn this button first'));
	}
	var repeatTimers = null;
	var pressedByPointer = false;
	function pressOnce() {
		if (!target) {
			stageRemoteError(stageRemoteT('Choose an emitter in Setup first.'));
			return;
		}
		stageRemoteFlash(button, false);
		stageRemoteSend(stageRemoteId(target), sendName, function () {
			stageRemoteFlash(button, true);
			stageRemoteHpPress(name, device);
		});
	}
	function stopRepeat() {
		if (!repeatTimers) { return; }
		clearTimeout(repeatTimers.delay);
		clearInterval(repeatTimers.every);
		repeatTimers = null;
	}
	if (has && stageRemoteRepeatable(name)) {
		button.on('pointerdown', function (event) {
			if (event.originalEvent && event.originalEvent.button) { return; }
			pressedByPointer = true;
			pressOnce();
			stopRepeat();
			repeatTimers = {
				delay: setTimeout(function () {
					if (!repeatTimers) { return; }
					repeatTimers.every = setInterval(pressOnce, 160);
				}, 420),
				every: null,
			};
			event.preventDefault();
		});
		button.on('pointerup pointerleave pointercancel', function () {
			stopRepeat();
		});
	}
	button.on('click', function () {
		// A pointer press already sent (and repeats while held); the click
		// that follows it must not send a second time. A keyboard press
		// arrives as a click with no pointer press, and sends here.
		if (pressedByPointer) {
			pressedByPointer = false;
			stopRepeat();
			return;
		}
		pressOnce();
	});
	return button;
}

function stageRemoteArmSvg() {
	var svg = $('<svg>', {
		'class': 'stage_remote_arm',
		viewBox: '0 0 420 640',
		'aria-hidden': 'true',
		focusable: 'false',
	});
	svg.append($('<path>', {
		d: 'M238 640 L420 640 L420 286 C388 294 354 318 328 356 C302 394 286 444 280 500 Z',
		fill: 'var(--ink)', opacity: '.12',
	}));
	svg.append($('<ellipse>', {
		cx: '326', cy: '352', rx: '62', ry: '92',
		fill: 'var(--ink)', opacity: '.14',
	}));
	svg.append($('<rect>', {
		x: '292', y: '430', width: '68', height: '56', rx: '14',
		fill: 'var(--panel-2, var(--panel))', stroke: 'var(--line)', 'stroke-width': '2',
	}));
	svg.append($('<rect>', {
		x: '304', y: '440', width: '44', height: '36', rx: '7',
		fill: 'var(--accent, #3b7ddd)', opacity: '.85',
	}));
	return svg;
}

// The library cards. The catalogue is listed without a network call; a source
// is fetched when asked, and its buttons are imported onto the selected
// emitter under the canonical names the handset presses.
function stageRemoteLibraryPanel() {
	var panel = $('<section>', { 'class': 'stage_remote_library' });
	panel.append($('<h4>', { text: stageRemoteT('Online remote codes') }));
	var target = stageRemoteTargetEndpoint();
	var ready = !!(target && target.configured);
	panel.append($('<p>', {
		'class': 'stage_remote_library_note',
		text: ready
			? stageRemoteT('Add a code set to the selected emitter. A button with the same name is replaced.')
			: stageRemoteT('Choose a configured emitter first; the watch needs its address or chip id in Setup.'),
	}));

	var search = $('<div>', { 'class': 'stage_remote_search' });
	var query = $('<input>', {
		type: 'search', 'class': 'stage_remote_search_input',
		placeholder: stageRemoteT('Brand, model or type (Daikin, heatpump, TV)'),
		value: stageRemoteView().search,
	});
	var find = $('<button>', {
		type: 'button', 'class': 'stage_remote_search_button', text: stageRemoteT('Search'),
	});
	var online = $('<button>', {
		type: 'button', 'class': 'stage_remote_refresh_button', text: stageRemoteT('Find brand online'),
	});
	var all = $('<button>', {
		type: 'button', 'class': 'stage_remote_clear_button', text: stageRemoteT('Show all'),
	});
	find.on('click', function () { stageRemoteSearch(stageRemoteTrim(query.val())); });
	query.on('keydown', function (e) {
		if (e.keyCode === 13) {
			e.preventDefault();
			stageRemoteSearch(stageRemoteTrim(query.val()));
		}
	});
	online.on('click', function () {
		stageRemoteRefreshBrand(stageRemoteTrim(query.val()), online);
	});
	all.on('click', function () {
		stageRemoteView().search = '';
		stageRemoteCatalog = null;
		stageRemoteLoadCatalog();
	});
	search.append(query, find, online, all);
	panel.append(search);
	panel.append(stageRemotePastePanel());

	var sources = stageRemoteCatalog || [];
	if (!sources.length) {
		panel.append($('<div>', {
			'class': 'stage_remote_empty',
			text: stageRemoteT('No code source matches. Search another brand, paste a file, or learn the buttons.'),
		}));
		return panel;
	}

	sources.forEach(function (source) {
		var key = source.uuid || source.id || '';
		var card = $('<div>', { 'class': 'stage_remote_library_card' });
		card.append($('<div>', {
			'class': 'stage_remote_library_title',
			text: (source.brand || '') + ' ' + (source.kind || ''),
		}));
		card.append($('<div>', {
			'class': 'stage_remote_library_model',
			text: (source.model || '') + ' \u00b7 ' + (source.source || ''),
		}));
		if (source.note) {
			card.append($('<div>', { 'class': 'stage_remote_library_source', text: source.note }));
		}

		var fetched = stageRemoteFetched[key];
		if (source.loaded && !fetched) {
			card.append(stageRemoteAddAllButton(key, ready));
			card.append(stageRemoteSetupButton(key, ready));
		}
		if (!fetched) {
			var lookup = $('<button>', {
				type: 'button', 'class': 'stage_remote_library_fetch',
				text: stageRemoteT('Look up codes'),
			});
			lookup.on('click', function () { stageRemoteFetchSource(key, lookup); });
			card.append(lookup);
		}
		else if (fetched.error) {
			card.append($('<div>', { 'class': 'stage_remote_error_note', text: fetched.error }));
			var retry = $('<button>', {
				type: 'button', 'class': 'stage_remote_library_fetch',
				text: stageRemoteT('Try again'),
			});
			retry.on('click', function () {
				delete stageRemoteFetched[key];
				stageRemoteFetchSource(key, retry);
			});
			card.append(retry);
		}
		else {
			var buttons = Array.isArray(fetched.buttons) ? fetched.buttons : [];
			var names = [];
			var seen = {};
			buttons.forEach(function (button) {
				if (!button || !button.name || seen[button.name]) { return; }
				seen[button.name] = true;
				names.push(String(button.name));
			});
			card.append($('<div>', {
				'class': 'stage_remote_library_count',
				text: stageRemoteT('Codes:') + ' ' + names.length
					+ (fetched.cached ? ' \u00b7 ' + stageRemoteT('cached') : ''),
			}));
			var probable = stageRemoteProbableLabels(buttons);
			if (probable.length) {
				card.append($('<div>', {
					'class': 'stage_remote_library_probable',
					text: stageRemoteT('Probable buttons:') + ' ' + probable.length
						+ ' \u00b7 ' + probable.slice(0, 6).join(', ')
						+ (probable.length > 6 ? ' \u2026' : ''),
					title: probable.join(', '),
				}));
			}
			card.append(stageRemoteAddAllButton(key, ready));
			card.append(stageRemoteSetupButton(key, ready));

			var list = $('<div>', { 'class': 'stage_remote_library_buttons' });
			names.forEach(function (name) {
				var add = $('<button>', {
					type: 'button', 'class': 'stage_remote_library_button', text: name,
				});
				add.prop('disabled', !ready);
				add.on('click', function () { stageRemoteImport(key, [name], add); });
				list.append(add);
			});
			card.append(list);
		}
		panel.append(card);
	});
	return panel;
}

function stageRemoteAddAllButton(key, ready) {
	var add = $('<button>', {
		type: 'button', 'class': 'stage_remote_library_add',
		text: stageRemoteT('Add all') + (stageRemoteTargetEndpoint()
			? ' \u2192 ' + stageRemoteLabel(stageRemoteTargetEndpoint(), 0) : ''),
	});
	add.prop('disabled', !ready);
	add.on('click', function () { stageRemoteImport(key, [], add); });
	return add;
}

// One press for the whole face: the backend imports the source's probable
// buttons onto the emitter, names the device's brand and skin, and writes its
// remotes map. It needs both a configured emitter and the device the handset is
// for, so it stays disabled and says why until the person chooses a device.
function stageRemoteSetupButton(key, ready) {
	var device = stageRemoteSelectedDevice();
	var hasDevice = !!stageRemoteDeviceKey(device);
	var setup = $('<button>', {
		type: 'button', 'class': 'stage_remote_library_setup',
		text: stageRemoteT('Set up remote'),
	});
	setup.prop('disabled', !ready || !hasDevice);
	if (!hasDevice) {
		setup.attr('title', stageRemoteT('Choose or add a device first'));
	}
	else if (!ready) {
		setup.attr('title', stageRemoteT('Choose a configured emitter first'));
	}
	setup.on('click', function () { stageRemoteSetup(key, setup); });
	return setup;
}

function stageRemoteSearch(query) {
	stageRemoteView().search = query || '';
	$.ajax({
		url: '/manager/stage/ir/codes', type: 'GET', dataType: 'json',
		cache: false, data: { search: stageRemoteView().search },
	})
		.done(function (response) {
			if (response && response.ok && Array.isArray(response.sources)) {
				stageRemoteCatalog = response.sources;
				stageRemoteRender();
			}
		})
		.fail(function () {
			stageRemoteError(stageRemoteT('The search failed.'));
		});
}

function stageRemoteRefreshBrand(brand, button) {
	if (!brand) {
		stageRemoteError(stageRemoteT('Name a brand to look up.'));
		return;
	}
	button.prop('disabled', true).text(stageRemoteT('Looking up...'));
	$.ajax({
		url: '/manager/stage/ir/codes/refresh', type: 'POST', dataType: 'json',
		data: { brand: brand },
	})
		.done(function (response) {
			if (!response || !response.ok) {
				stageRemoteError((response && response.error) || stageRemoteT('The lookup failed.'));
				stageRemoteRender();
				return;
			}
			stageRemoteCatalog = Array.isArray(response.sources) ? response.sources : [];
			stageRemoteNotice(response.added
				? (stageRemoteT('Added') + ' ' + response.added + ' ' + stageRemoteT('sources.'))
				: stageRemoteT('No sources found; paste a file or learn the buttons.'));
			stageRemoteRender();
		})
		.fail(function () {
			stageRemoteError(stageRemoteT('The lookup failed.'));
			stageRemoteRender();
		});
}

function stageRemotePastePanel() {
	var details = $('<details>', { 'class': 'stage_remote_paste' });
	details.append($('<summary>', { text: stageRemoteT('Paste a code file') }));
	details.append($('<p>', {
		'class': 'stage_remote_library_note',
		text: stageRemoteT('LIRC XML or IRDB CSV, for a set the online trees do not carry.'),
	}));
	var brand = $('<input>', { type: 'text', 'class': 'stage_remote_paste_brand', placeholder: stageRemoteT('Brand') });
	var kind = $('<input>', { type: 'text', 'class': 'stage_remote_paste_kind', placeholder: stageRemoteT('Type (heatpump, TV)') });
	var model = $('<input>', { type: 'text', 'class': 'stage_remote_paste_model', placeholder: stageRemoteT('Model') });
	var source = $('<select>', { 'class': 'stage_remote_paste_source' });
	source.append($('<option>', { value: 'LIRC', text: stageRemoteT('LIRC XML') }));
	source.append($('<option>', { value: 'IRDB', text: stageRemoteT('IRDB CSV') }));
	var text = $('<textarea>', {
		'class': 'stage_remote_paste_text', rows: 5,
		placeholder: stageRemoteT('Paste the code file here'),
	});
	var save = $('<button>', {
		type: 'button', 'class': 'stage_remote_paste_button',
		text: stageRemoteT('Add pasted codes'),
	});
	save.on('click', function () {
		stageRemotePaste({
			brand: brand.val(), kind: kind.val(), model: model.val(),
			source: source.val(), text: text.val(),
		}, save);
	});
	var fields = $('<div>', { 'class': 'stage_remote_paste_fields' });
	fields.append(brand, kind, model, source);
	details.append(fields, text, save);
	return details;
}

function stageRemotePaste(data, button) {
	if (!stageRemoteTrim(data.text)) {
		stageRemoteError(stageRemoteT('Paste the code file first.'));
		return;
	}
	button.prop('disabled', true);
	$.ajax({
		url: '/manager/stage/ir/codes/paste', type: 'POST', dataType: 'json', data: data,
	})
		.done(function (response) {
			if (!response || !response.ok) {
				stageRemoteError((response && response.error) || stageRemoteT('That did not take.'));
				button.prop('disabled', false);
				return;
			}
			var count = Array.isArray(response.buttons) ? response.buttons.length : 0;
			stageRemoteNotice(stageRemoteT('Added') + ' ' + count + ' ' + stageRemoteT('codes.'));
			stageRemoteCatalog = null;
			stageRemoteLoadCatalog();
		})
		.fail(function (xhr) {
			var message = '';
			if (xhr && xhr.responseJSON && xhr.responseJSON.error) {
				message = xhr.responseJSON.error;
			}
			stageRemoteError(message || stageRemoteT('The request failed.'));
			button.prop('disabled', false);
		});
}

function stageRemoteFetchSource(id, button) {
	button.prop('disabled', true).text(stageRemoteT('Looking up...'));
	$.ajax({
		url: '/manager/stage/ir/codes', type: 'GET', dataType: 'json',
		cache: false, data: { source: id },
	})
		.done(function (response) {
			stageRemoteFetched[id] = (response && response.buttons)
				? response
				: { error: (response && response.error) || stageRemoteT('The lookup failed.') };
			stageRemoteRender();
		})
		.fail(function () {
			stageRemoteFetched[id] = { error: stageRemoteT('The lookup failed.') };
			stageRemoteRender();
		});
}

function stageRemoteImport(sourceId, names, button) {
	var target = stageRemoteTargetEndpoint();
	if (!target || !target.configured) {
		stageRemoteError(stageRemoteT('Choose a configured emitter first.'));
		return;
	}
	button.prop('disabled', true);
	$.ajax({
		url: '/manager/stage/ir/codes/import', type: 'POST', dataType: 'json',
		data: {
			endpoint: stageRemoteId(target),
			source: sourceId,
			names: names.join(','),
		},
	})
		.done(function (response) {
			if (!response || !response.ok) {
				stageRemoteError((response && response.error) || stageRemoteT('That did not take.'));
				button.prop('disabled', false);
				return;
			}
			var saved = Array.isArray(response.saved) ? response.saved.length : 0;
			var text = stageRemoteT('Added') + ' ' + saved + ' ' + stageRemoteT('codes.');
			if (Array.isArray(response.errors) && response.errors.length) {
				text += ' ' + stageRemoteT('Some codes did not save:') + ' ' + response.errors.join('; ');
			}
			stageRemoteNotice(text);
			stageRemoteLoad();
		})
		.fail(function (xhr) {
			var message = '';
			if (xhr && xhr.responseJSON && xhr.responseJSON.error) {
				message = xhr.responseJSON.error;
			}
			stageRemoteError(message || stageRemoteT('The request failed.'));
			button.prop('disabled', false);
		});
}

// Set up remote: import the source's probable buttons, then refresh both the
// emitter (so the mapped keys light) and the device list (so the chosen device
// carries the response's brand, skin and remotes map). The last of the two
// renders applies what the response named and then reports the count.
function stageRemoteSetup(sourceId, button) {
	var target = stageRemoteTargetEndpoint();
	var device = stageRemoteSelectedDevice();
	if (!target || !target.configured) {
		stageRemoteError(stageRemoteT('Choose a configured emitter first.'));
		return;
	}
	if (!device) {
		stageRemoteError(stageRemoteT('Choose or add a device first.'));
		return;
	}
	var deviceName = stageRemoteDeviceKey(device);
	button.prop('disabled', true).text(stageRemoteT('Setting up...'));
	$.ajax({
		url: '/manager/stage/ir/codes/setup', type: 'POST', dataType: 'json',
		data: {
			endpoint: stageRemoteId(target),
			source: sourceId,
			device: deviceName,
		},
	})
		.done(function (response) {
			if (!response || !response.ok) {
				stageRemoteError((response && response.error) || stageRemoteT('That did not take.'));
				button.prop('disabled', false).text(stageRemoteT('Set up remote'));
				return;
			}
			var added = (typeof response.added === 'number')
				? response.added
				: (Array.isArray(response.saved) ? response.saved.length : 0);
			var label = stageRemoteTrim(response.device) || deviceName;
			var text = stageRemoteT('Added') + ' ' + added + ' '
				+ stageRemoteT('buttons to') + ' ' + label;
			if (Array.isArray(response.errors) && response.errors.length) {
				text += ' ' + stageRemoteT('Some buttons did not save:') + ' '
					+ response.errors.join('; ');
			}
			stageRemoteSetupRefresh(response, deviceName, text);
		})
		.fail(function (xhr) {
			var message = '';
			if (xhr && xhr.responseJSON && xhr.responseJSON.error) {
				message = xhr.responseJSON.error;
			}
			stageRemoteError(message || stageRemoteT('The request failed.'));
			button.prop('disabled', false).text(stageRemoteT('Set up remote'));
		});
}

function stageRemoteSetupRefresh(response, deviceName, text) {
	var pending = 2;
	function settle() {
		pending--;
		if (pending > 0) { return; }
		if (stageRemoteTrim(response && response.device)) {
			stageRemoteView().deviceId = stageRemoteTrim(response.device);
		}
		else if (deviceName) {
			stageRemoteView().deviceId = deviceName;
		}
		var device = stageRemoteSelectedDevice();
		if (device) {
			if (stageRemoteTrim(response && response.brand)) {
				device.brand = stageRemoteTrim(response.brand);
			}
			if (stageRemoteTrim(response && response.skin)) {
				device.skin = stageRemoteTrim(response.skin);
			}
			if (response && response.map && typeof response.map === 'object'
				&& !$.isArray(response.map)) {
				device.remotes = response.map;
			}
		}
		stageRemoteRender();
		stageRemoteNotice(text);
	}
	stageRemoteLoad(settle);
	stageRemoteLoadDevices(settle);
}

// The Pico learning bench. A receiver captures a burst and /watch/ir stores it
// as a pending remote; this waits for the new pending name, then asks for a
// name and saves it through /save with `from`, which keeps the sequence.
function stageRemoteLearnPanel() {
	var receivers = stageRemoteReceivers();
	if (!receivers.length) { return null; }
	var panel = $('<section>', { 'class': 'stage_remote_learn_panel' });
	panel.append($('<h4>', { text: stageRemoteT('Learn with a Pico receiver') }));
	panel.append($('<p>', {
		'class': 'stage_remote_learn_note',
		text: stageRemoteT('Point the old remote at the Pico sensor and press the button. It is captured here, then named and sent by the watch.'),
	}));
	var verify = stageRemoteVerifyPanel(receivers);
	if (verify) { panel.append(verify); }

	receivers.forEach(function (endpoint, index) {
		var id = stageRemoteId(endpoint);
		var card = $('<div>', { 'class': 'stage_remote_learn_card' });
		card.append($('<div>', {
			'class': 'stage_remote_learn_title',
			text: stageRemoteLabel(endpoint, index),
		}));
		var state = stageRemoteView().learn;
		if (state && state.endpoint === id) {
			if (state.capture) {
				card.append(stageRemoteLearnCaptureForm(endpoint, state));
			}
			else {
				card.append($('<div>', {
					'class': 'stage_remote_learn_wait',
					text: stageRemoteT('Listening... press a button on the old remote.'),
				}));
			}
			panel.append(card);
			return;
		}

		var pins = Array.isArray(endpoint.pins) ? endpoint.pins : [];
		var pin = $('<select>', { 'class': 'stage_remote_pin' });
		pins.forEach(function (value) {
			pin.append($('<option>', { value: String(value), text: String(value) }));
		});
		var pinLabel = $('<label>', { 'class': 'stage_remote_field' });
		pinLabel.append($('<span>', { text: stageRemoteT('Sensor pin') }));
		pinLabel.append(pin);
		card.append(pinLabel);

		var ms = $('<input>', {
			type: 'number', 'class': 'stage_remote_ms',
			min: 500, max: 10000, step: 500, value: 3000,
		});
		var msLabel = $('<label>', { 'class': 'stage_remote_field' });
		msLabel.append($('<span>', { text: stageRemoteT('Listen for (ms)') }));
		msLabel.append(ms);
		card.append(msLabel);

		var learn = $('<button>', {
			type: 'button', 'class': 'stage_remote_learn_button',
			text: stageRemoteT('Learn a button'),
		});
		learn.on('click', function () {
			stageRemoteLearnStart(endpoint, pin.val(), ms.val(), learn);
		});
		card.append(learn);
		panel.append(card);
	});
	return panel;
}

function stageRemoteLearnCaptureForm(endpoint, state) {
	var form = $('<div>', { 'class': 'stage_remote_learn_capture' });
	form.append($('<div>', {
		'class': 'stage_remote_learn_heard',
		text: stageRemoteT('Heard a signal. Name it:'),
	}));
	var input = $('<input>', {
		type: 'text', 'class': 'stage_remote_name',
		value: state.capture.name || '', maxlength: 100,
	});
	form.append(input);

	var save = $('<button>', {
		type: 'button', 'class': 'stage_remote_save_button', text: stageRemoteT('Save'),
	});
	save.on('click', function () {
		var value = stageRemoteTrim(input.val());
		if (!value) {
			stageRemoteError(stageRemoteT('A remote needs a name before it can be saved.'));
			return;
		}
		stageRemotePost('/manager/stage/ir/save', {
			endpoint: stageRemoteId(endpoint),
			name: value,
			from: state.capture.name,
			pin: state.capture.pin,
		}, function () {
			stageRemoteView().learn = null;
			stageRemoteLoad();
		});
	});
	form.append(save);

	var discard = $('<button>', {
		type: 'button', 'class': 'stage_remote_delete_button', text: stageRemoteT('Discard'),
	});
	discard.on('click', function () {
		stageRemotePost('/manager/stage/ir/delete', {
			endpoint: stageRemoteId(endpoint),
			name: state.capture.name,
		}, function () {
			stageRemoteView().learn = null;
			stageRemoteLoad();
		});
	});
	form.append(discard);
	return form;
}

function stageRemoteLearnStart(endpoint, pin, ms, button) {
	var before = {};
	(endpoint.remotes || []).forEach(function (remote) {
		if (remote && remote.name) { before[String(remote.name)] = true; }
	});
	button.prop('disabled', true);
	stageRemotePost('/manager/stage/ir/learn', {
		endpoint: stageRemoteId(endpoint), pin: pin, ms: ms,
	}, function () {
		stageRemoteView().learn = {
			endpoint: stageRemoteId(endpoint),
			pin: pin,
			ms: ms,
			before: before,
			capture: null,
			stopAt: Date.now() + (Number(ms) || 3000) + 3500,
			timer: null,
		};
		stageRemoteRender();
		stageRemoteLearnPoll();
	});
}

function stageRemoteLearnPoll() {
	var state = stageRemoteView().learn;
	if (!state || state.capture) { return; }
	if (Date.now() > state.stopAt) {
		stageRemoteView().learn = null;
		stageRemoteError(stageRemoteT('No signal was heard. Try again.'));
		stageRemoteRender();
		return;
	}
	$.ajax({ url: '/manager/stage/ir', type: 'GET', dataType: 'json', cache: false })
		.done(function (response) {
			if (!response || !response.ok || !Array.isArray(response.endpoints)) { return; }
			stageRemoteData = response;
			var endpoint = stageRemoteEndpointById(state.endpoint);
			var remotes = (endpoint && Array.isArray(endpoint.remotes)) ? endpoint.remotes : [];
			var capture = null;
			remotes.forEach(function (remote) {
				if (capture || !remote || !remote.pending || !remote.name) { return; }
				if (!state.before[String(remote.name)]) { capture = remote; }
			});
			if (capture) {
				state.capture = { name: String(capture.name), pin: capture.pin };
				stageRemoteRender();
				return;
			}
			state.timer = setTimeout(stageRemoteLearnPoll, 700);
		})
		.fail(function () {
			state.timer = setTimeout(stageRemoteLearnPoll, 700);
		});
}

// ---------------------------------------------------------------- endpoints

function stageRemoteEndpointSection(endpoints) {
	var section = $('<section>', { 'class': 'stage_remote_endpoints' });
	section.append($('<h4>', { text: stageRemoteT('Endpoints and stored remotes') }));
	endpoints.forEach(function (endpoint, index) {
		section.append(stageRemoteCard(endpoint, index));
	});
	return section;
}

function stageRemoteCard(endpoint, index) {
	var id = stageRemoteId(endpoint);
	var label = stageRemoteLabel(endpoint, index);
	var card = $('<section>', { 'class': 'stage_remote_card' });
	card.attr('data-endpoint', id);
	card.attr('data-kind', (endpoint && endpoint.kind) || '');
	card.append($('<h4>', { 'class': 'stage_remote_label', text: label }));

	var meta = [];
	if (endpoint && endpoint.kind) { meta.push(endpoint.kind); }
	if (endpoint && endpoint.edt) { meta.push(endpoint.edt); }
	if (endpoint && endpoint.chip_id) { meta.push(endpoint.chip_id); }
	if (endpoint && endpoint.relay_host) { meta.push(stageRemoteT('via') + ' ' + endpoint.relay_host); }
	if (meta.length) {
		card.append($('<div>', { 'class': 'stage_remote_meta', text: meta.join(' \u00b7 ') }));
	}

	var error = stageRemoteEndpointError(endpoint, label);
	if (error) {
		card.addClass('stage_remote_error');
		card.append($('<div>', { 'class': 'stage_remote_error_note', text: error }));
	}

	var pins = (endpoint && Array.isArray(endpoint.pins)) ? endpoint.pins : [];
	// A blaster keeps the manual form: a pasted raw sequence or a NEC address
	// and command from a chart. A receiver is learned in the bench above.
	if (endpoint && endpoint.kind === 'blaster' && endpoint.configured && !error) {
		card.append(stageRemoteProbePanel(endpoint));
		card.append(stageRemoteCodeForm(id, pins));
	}

	var remotes = (endpoint && Array.isArray(endpoint.remotes)) ? endpoint.remotes : [];
	card.append(stageRemoteRemotes(id, remotes, !!error));
	return card;
}

function stageRemoteEndpointError(endpoint, label) {
	if (!endpoint) {
		return stageRemoteT('This endpoint was not described.');
	}
	if (endpoint.error) {
		return String(endpoint.error);
	}
	if (!endpoint.configured) {
		return label + ' ' + stageRemoteT('is not configured.');
	}
	if (endpoint.reachable === 0) {
		return label + ' ' + stageRemoteT('is unreachable.');
	}
	return '';
}

// A blaster has no receiver, so it cannot learn a burst. The Learn search above
// tries common Power codes; this form is the manual fallback. A person can name
// a raw sequence (the comma-separated microseconds an alarm clock learns or a
// code list gives) and store it here, or give a NEC address and command from a
// manufacturer's code chart and let the backend build the same frame the watch
// would. Either way a send replays the stored sequence unchanged. The watch
// keeps its one emitter pin, which the backend forces when it saves.
function stageRemoteCodeForm(id, pins) {
	var form = $('<div>', { 'class': 'stage_remote_code' });
	var name = $('<input>', {
		type: 'text', 'class': 'stage_remote_name',
		placeholder: stageRemoteT('Name this remote'), maxlength: 100,
	});
	form.append(name);

	var pin = (pins && pins.length) ? pins[0] : undefined;

	var raw = $('<div>', { 'class': 'stage_remote_code_raw' });
	var code = $('<input>', {
		type: 'text', 'class': 'stage_remote_code_input',
		placeholder: stageRemoteT('Comma-separated microseconds'),
	});
	raw.append(code);
	var save = $('<button>', {
		type: 'button', 'class': 'stage_remote_code_button', text: stageRemoteT('Save code'),
	});
	save.on('click', function () {
		var value = stageRemoteTrim(name.val());
		var seq = stageRemoteTrim(code.val());
		if (!value) {
			stageRemoteError(stageRemoteT('A remote needs a name before it can be saved.'));
			return;
		}
		if (!seq) {
			stageRemoteError(stageRemoteT('Paste the raw sequence to save.'));
			return;
		}
		stageRemotePost('/manager/stage/ir/save', {
			endpoint: id, name: value, seq: seq, pin: pin,
		}, function () {
			stageRemoteLoad();
		});
	});
	raw.append(save);
	form.append(raw);

	var nec = $('<div>', { 'class': 'stage_remote_code_nec' });
	var address = $('<input>', {
		type: 'number', 'class': 'stage_remote_nec_address',
		min: 0, step: 1, placeholder: stageRemoteT('Address'),
	});
	var command = $('<input>', {
		type: 'number', 'class': 'stage_remote_nec_command',
		min: 0, step: 1, placeholder: stageRemoteT('Command'),
	});
	var bits = $('<input>', {
		type: 'number', 'class': 'stage_remote_nec_bits',
		min: 1, max: 32, step: 1, value: 32,
	});
	var repeats = $('<input>', {
		type: 'number', 'class': 'stage_remote_nec_repeats',
		min: 1, max: 10, step: 1, value: 1,
	});
	nec.append(stageRemoteCodeField(stageRemoteT('Address'), address));
	nec.append(stageRemoteCodeField(stageRemoteT('Command'), command));
	nec.append(stageRemoteCodeField(stageRemoteT('Bits'), bits));
	nec.append(stageRemoteCodeField(stageRemoteT('Repeats'), repeats));

	var saveNec = $('<button>', {
		type: 'button', 'class': 'stage_remote_nec_button', text: stageRemoteT('Save NEC code'),
	});
	saveNec.on('click', function () {
		var value = stageRemoteTrim(name.val());
		if (!value) {
			stageRemoteError(stageRemoteT('A remote needs a name before it can be saved.'));
			return;
		}
		var addr = stageRemoteWhole(address.val());
		var cmd = stageRemoteWhole(command.val());
		var bitsValue = stageRemoteWhole(bits.val());
		var repeatsValue = stageRemoteWhole(repeats.val());
		if (addr === null) {
			stageRemoteError(stageRemoteT('An NEC code needs a whole-number address.'));
			return;
		}
		if (cmd === null) {
			stageRemoteError(stageRemoteT('An NEC code needs a whole-number command.'));
			return;
		}
		if (bitsValue === null || bitsValue < 1 || bitsValue > 32) {
			stageRemoteError(stageRemoteT('Bits must be a whole number from 1 to 32.'));
			return;
		}
		if (repeatsValue === null || repeatsValue < 1 || repeatsValue > 10) {
			stageRemoteError(stageRemoteT('Repeats must be a whole number from 1 to 10.'));
			return;
		}
		stageRemotePost('/manager/stage/ir/save', {
			endpoint: id, name: value, protocol: 'NEC',
			address: addr, command: cmd, bits: bitsValue, repeats: repeatsValue, pin: pin,
		}, function () {
			stageRemoteLoad();
		});
	});
	nec.append(saveNec);
	form.append(nec);

	return form;
}

function stageRemoteCodeField(label, input) {
	var field = $('<label>', { 'class': 'stage_remote_field' });
	field.append($('<span>', { text: label }));
	field.append(input);
	return field;
}

function stageRemoteRemotes(id, remotes, disabled) {
	var wrap = $('<div>', { 'class': 'stage_remote_remotes_wrap' });
	if (!remotes.length) {
		wrap.append($('<div>', {
			'class': 'stage_remote_empty',
			text: stageRemoteT('No remotes are stored on this endpoint.'),
		}));
		return wrap;
	}

	var list = $('<ul>', { 'class': 'stage_remote_remotes' });
	remotes.forEach(function (remote) {
		var name = (remote && remote.name) || '';
		var item = $('<li>', { 'class': 'stage_remote_remote' });
		item.attr('data-name', name);
		item.append($('<span>', { 'class': 'stage_remote_remote_name', text: name }));

		var facts = [];
		if (remote && remote.pin !== undefined && remote.pin !== null) {
			facts.push(stageRemoteT('pin') + ' ' + remote.pin);
		}
		if (remote && remote.pending) { facts.push(stageRemoteT('pending')); }
		if (remote && remote.learned_at) { facts.push(String(remote.learned_at)); }
		if (facts.length) {
			item.append($('<span>', {
				'class': 'stage_remote_remote_facts', text: facts.join(' \u00b7 '),
			}));
		}

		var send = $('<button>', {
			type: 'button', 'class': 'stage_remote_send_button', text: stageRemoteT('Send'),
		});
		send.prop('disabled', !!disabled);
		send.on('click', function () { stageRemoteSend(id, name); });
		item.append(send);

		var remove = $('<button>', {
			type: 'button', 'class': 'stage_remote_delete_button', text: stageRemoteT('Delete'),
		});
		remove.on('click', function () { stageRemoteDelete(id, name); });
		item.append(remove);

		list.append(item);
	});
	wrap.append(list);

	return wrap;
}

// ---- Configure -> Accessibility: phone sensor readouts ---------------------
// The phone sensor cards inside the Accessibility panel. The panel itself is
// drawn by the accessibility route; these readings arrive from the sensor
// bridge routes on open and when Refresh sensors is pressed. Nothing polls
// unless Auto-refresh is ticked, and that timer stops when the panel is hidden.

function accessibilityClampNum(value, fallback, min, max) {
	var n = parseInt(value, 10);
	if (isNaN(n)) { n = fallback; }
	if (n < min) { n = min; }
	if (n > max) { n = max; }
	return n;
}

function accessibilityNum(value, digits) {
	if (value === null || value === undefined || value === '' || isNaN(Number(value))) { return ''; }
	return Number(value).toFixed(digits === undefined ? 2 : digits);
}

function accessibilityValues(r) {
	if (!r) { return []; }
	if (Array.isArray(r.values)) { return r.values; }
	if (r.values !== undefined && r.values !== null) { return [r.values]; }
	return [];
}

function accessibilityVec(vals, unit, digits) {
	if (!vals.length) { return ''; }
	var parts = [];
	for (var i = 0; i < vals.length; i++) {
		var s = accessibilityNum(vals[i], digits);
		parts.push(s === '' ? String(vals[i]) : s);
	}
	return parts.join(', ') + (unit ? ' ' + unit : '');
}

function accessibilityBoolWord(v) {
	if (v === null || v === undefined) { return '—'; }
	return v ? accessibilityT('Yes') : accessibilityT('No');
}

function accessibilityOrientationWord(v) {
	if (v === null || v === undefined || v === '') { return '—'; }
	if (String(v) === '-1') { return accessibilityT('Unknown'); }
	if (typeof v === 'number' || /^\d+$/.test(String(v))) {
		var n = Number(v);
		if (n < 0) { return accessibilityT('Unknown'); }
		if (n === 0) { return accessibilityT('Portrait'); }
		if (n === 1) { return accessibilityT('Landscape left'); }
		if (n === 2) { return accessibilityT('Reverse portrait'); }
		if (n === 3) { return accessibilityT('Landscape right'); }
	}
	var key = String(v).toLowerCase().replace(/[\s-]+/g, '_');
	var words = {
		portrait: 'Portrait',
		portrait_up: 'Portrait',
		portrait_down: 'Reverse portrait',
		reverse_portrait: 'Reverse portrait',
		landscape: 'Landscape',
		landscape_left: 'Landscape left',
		landscape_right: 'Landscape right',
		reverse_landscape: 'Landscape right',
		face_up: 'Face up',
		face_down: 'Face down'
	};
	return words[key] ? accessibilityT(words[key]) : String(v);
}

function accessibilityHeadingFromQuat(vals) {
	if (vals.length < 3) { return null; }
	var x = Number(vals[0]), y = Number(vals[1]), z = Number(vals[2]);
	var w = (vals.length >= 4) ? Number(vals[3]) : Math.sqrt(Math.max(0, 1 - x * x - y * y - z * z));
	if (isNaN(x) || isNaN(y) || isNaN(z) || isNaN(w)) { return null; }
	var yaw = Math.atan2(2 * (w * z + x * y), 1 - 2 * (y * y + z * z));
	var deg = (yaw * 180 / Math.PI + 360) % 360;
	return deg;
}

function accessibilityCompassWord(deg) {
	var dirs = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'];
	return accessibilityT(dirs[Math.floor(((deg + 22.5) % 360) / 45)]);
}

function accessibilitySensorPrimary(key, r, sensor) {
	var vals = accessibilityValues(r);
	var v0 = vals.length ? vals[0] : undefined;
	if (key === 'light') {
		return (accessibilityNum(v0, 0) === '') ? '' : accessibilityNum(v0, 0) + ' lx';
	}
	if (key === 'proximity') {
		var n = Number(v0);
		if (isNaN(n)) { return vals.length ? String(v0) : ''; }
		var range = sensor ? Number(sensor.max_range) : NaN;
		if (!isNaN(range) && range > 0 && n >= range) { return accessibilityT('Far'); }
		if (isNaN(range) && n >= 5) { return accessibilityT('Far'); }
		return n <= 0 ? accessibilityT('Near') : accessibilityNum(n, 1) + ' cm';
	}
	if (key === 'pressure') {
		return (accessibilityNum(v0, 1) === '') ? '' : accessibilityNum(v0, 1) + ' hPa';
	}
	if (key === 'accelerometer' || key === 'linear_acceleration' || key === 'gravity') {
		return accessibilityVec(vals, 'm/s²', 2);
	}
	if (key === 'gyroscope') {
		return accessibilityVec(vals, 'rad/s', 2);
	}
	if (key === 'rotation_vector' || key === 'game_rotation_vector') {
		var heading = accessibilityHeadingFromQuat(vals);
		if (heading !== null) {
			return accessibilityT('Heading') + ' ' + accessibilityNum(heading, 0) + '° ' + accessibilityCompassWord(heading);
		}
		return accessibilityVec(vals, '', 3);
	}
	if (key === 'step_counter') {
		return (accessibilityNum(v0, 0) === '') ? '' : accessibilityNum(v0, 0) + ' ' + accessibilityT('steps');
	}
	if (key === 'device_orientation') {
		if (r.posture !== undefined) { return accessibilityOrientationWord(r.posture); }
		if (r.orientation !== undefined) { return accessibilityOrientationWord(r.orientation); }
		if (r.value !== undefined) { return accessibilityOrientationWord(r.value); }
		if (r.values !== undefined) {
			if (vals.length === 1) { return accessibilityOrientationWord(v0); }
			if (vals.length >= 3) {
				return accessibilityT('Azimuth') + ' ' + accessibilityNum(vals[0], 0) + '°, '
					+ accessibilityT('Pitch') + ' ' + accessibilityNum(vals[1], 0) + '°, '
					+ accessibilityT('Roll') + ' ' + accessibilityNum(vals[2], 0) + '°';
			}
		}
		return vals.length ? String(v0) : '';
	}
	if (key === 'tilt_detector') {
		if (r.state !== undefined) { return accessibilityOrientationWord(r.state); }
		if (vals.length === 1) { return accessibilityNum(v0, 1) + '°'; }
		return accessibilityVec(vals, '', 2);
	}
	if (key === 'pick_up_gesture' || key === 'significant_motion') {
		if (r.event !== undefined) { return String(r.event); }
		if (r.value !== undefined) { return String(r.value); }
		if (vals.length) { return accessibilityT('Last event') + ': ' + vals.join(', '); }
		return accessibilityT('Event sensor');
	}
	return accessibilityVec(vals, '', 3);
}

function accessibilityErrorText(r, context) {
	var err = (r && r.error) ? String(r.error) : '';
	if (err === 'permission_denied') {
		var msg = (context === 'sensor')
			? accessibilityT('Needs activity permission')
			: accessibilityT('Permission denied');
		if (r && r.permission) { msg += ' (' + r.permission + ')'; }
		return msg;
	}
	if (err === 'timeout') { return accessibilityT('No reading arrived in time'); }
	if (err === 'sensor_unavailable') { return accessibilityT('Not on this phone'); }
	if (err) { return accessibilityT('Unavailable') + ': ' + err; }
	return accessibilityT('Not on this phone');
}

// The fifteen sensor types this panel draws a featured card for. The rest of
// the phone's inventory is listed in the All sensors table and named from its
// own type_name.
var accessibilityCuratedKeys = ['light', 'proximity', 'pressure', 'accelerometer', 'linear_acceleration', 'gravity',
	'gyroscope', 'rotation_vector', 'game_rotation_vector', 'magnetic_field', 'step_counter',
	'device_orientation', 'tilt_detector', 'pick_up_gesture', 'significant_motion'];

// Android sensor type constants, so an inventory row maps back to its featured
// card even when the vendor words type_name differently.
function accessibilitySensorTypeKey(type) {
	var map = {
		1: 'accelerometer', 2: 'magnetic_field', 4: 'gyroscope', 5: 'light',
		6: 'pressure', 8: 'proximity', 9: 'gravity', 10: 'linear_acceleration',
		11: 'rotation_vector', 15: 'game_rotation_vector', 17: 'significant_motion',
		18: 'step_detector', 19: 'step_counter', 22: 'tilt_detector', 25: 'pick_up_gesture', 27: 'device_orientation'
	};
	return map[Number(type)] || '';
}

function accessibilityCuratedKeyFor(sensor) {
	if (!sensor) { return ''; }
	var byType = accessibilitySensorTypeKey(sensor.type);
	if (byType) { return byType; }
	var name = String(sensor.type_name || sensor.name || '').toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '');
	if (accessibilityCuratedKeys.indexOf(name) >= 0) { return name; }
	var aliases = { ambient_light: 'light', magnetic_field_calibrated: 'magnetic_field', steps: 'step_counter' };
	return aliases[name] || '';
}

// A bridge answer is either the inventory hash or the sensors array already
// pulled out of it; both shapes are accepted so the state and list routes can
// share one renderer.
function accessibilityInventorySensors(inv) {
	if (Array.isArray(inv)) { return inv; }
	if (inv && Array.isArray(inv.sensors)) { return inv.sensors; }
	return [];
}

// A curated type can carry two entries (this phone reports device_orientation
// twice). Prefer the non-wakeup one for the featured card; the full table lists
// both by name so either can be read.
function accessibilityPreferredSensor(key, sensors) {
	var matches = [];
	for (var i = 0; i < sensors.length; i++) {
		var s = sensors[i] || {};
		if (accessibilityCuratedKeyFor(s) === key) { matches.push(s); }
	}
	if (!matches.length) { return null; }
	for (var j = 0; j < matches.length; j++) {
		if (!matches[j].wakeup) { return matches[j]; }
	}
	return matches[0];
}

function accessibilityTriggerSensor(key, sensor, r) {
	var flags = [sensor, r];
	for (var i = 0; i < flags.length; i++) {
		var f = flags[i] || {};
		if (f.trigger === true || f.trigger === 1 || f.is_trigger === true || f.one_shot === true) { return true; }
	}
	return key === 'tilt_detector' || key === 'pick_up_gesture' || key === 'significant_motion'
		|| key === 'wake_gesture' || key === 'glance_gesture' || key === 'stationary_detect' || key === 'motion_detect';
}

// One place for the honest status words: a missing sensor is not an error, a
// trigger sensor that has not moved yet is not a failure, and a permission the
// app has not been granted says what to do about it.
function accessibilitySensorStatus(key, r, sensor) {
	if (!r) { return { text: accessibilityT('No reading'), state: 'empty' }; }
	var err = r.error ? String(r.error) : '';
	if (err === 'permission_denied') {
		return { text: accessibilityErrorText(r, 'sensor'), state: 'warn' };
	}
	if (err === 'sensor_unavailable') {
		return { text: accessibilityT('Not on this phone'), state: 'empty' };
	}
	// trigger_unavailable: the arm failed. waiting: the arm took and the phone
	// has not moved yet. Both are the same word for the person looking at it -
	// the snapshot answers "waiting" for an armed one-shot trigger, and it used
	// to fall through to "Unavailable: waiting".
	if (err === 'trigger_unavailable' || err === 'waiting') {
		return { text: accessibilityT('Waiting for motion'), state: 'warn' };
	}
	if (err === 'timeout') {
		if (key === 'step_detector') {
			return { text: accessibilityT('Waiting for a step'), state: 'warn' };
		}
		if (accessibilityTriggerSensor(key, sensor, r)) {
			return { text: accessibilityT('Waiting for motion'), state: 'warn' };
		}
		return { text: accessibilityT('No reading arrived in time'), state: 'error' };
	}
	if (err || r.ok === false) {
		return { text: accessibilityErrorText(r, 'sensor'), state: 'error' };
	}
	if (r.permission_granted === false) {
		return { text: accessibilityT('Needs activity permission'), state: 'warn' };
	}
	if (r.waiting === true || r.present === true || r.state === 'waiting' || r.state === 'present') {
		return { text: accessibilityT('Present — waiting for a change'), state: 'ok' };
	}
	var primary = accessibilitySensorPrimary(key, r, sensor);
	return { text: primary || accessibilityT('No reading'), state: primary ? 'ok' : 'empty' };
}

function accessibilityReadingRaw(r) {
	var raw = [];
	var vals = accessibilityValues(r);
	if (vals.length) { raw.push('[' + vals.join(', ') + ']'); }
	if (r.accuracy !== undefined && r.accuracy !== null) { raw.push(accessibilityT('accuracy') + ' ' + r.accuracy); }
	if (r.type_name) { raw.push(r.type_name); }
	if (r.name && r.name !== r.type_name) { raw.push(r.name); }
	return raw.join(' · ');
}

function accessibilitySensorCard(key) {
	return $('#accessibility_sensors_section .acc_sensor_card[data-sensor="' + key + '"]');
}

function accessibilityPaintCard(key, primary, raw, state) {
	var card = accessibilitySensorCard(key);
	if (!card.length) { return; }
	card.attr('data-state', state || '');
	card.find('[data-sensor-primary]').text(primary || '—');
	card.find('[data-sensor-raw]').text(raw || '');
}

function accessibilityRenderReading(key, r, sensor) {
	var section = $('#accessibility_sensors_section');
	var readings = section.data('accReadings') || {};
	var status = accessibilitySensorStatus(key, r, sensor);
	accessibilityPaintCard(key, status.text, (r && !r.error && r.ok !== false) ? accessibilityReadingRaw(r) : '', status.state);
	if (r) { readings[key] = r; } else { delete readings[key]; }
	section.data('accReadings', readings);
	if (r && (r.error === 'permission_denied' || r.permission_granted === false)) {
		$('#accessibility_step_permission_note').prop('hidden', false);
	}
	accessibilityUpdateGrantButton();
}

function accessibilityRenderSnapshot(snap) {
	var keys = accessibilityCuratedKeys;
	var readings = (snap && snap.readings && typeof snap.readings === 'object') ? snap.readings : {};
	var missing = (snap && Array.isArray(snap.missing)) ? snap.missing : [];
	var section = $('#accessibility_sensors_section');
	var inventory = section.data('accInventory') || [];
	// A sensor the snapshot did not read is only "not on this phone" when the
	// inventory agrees; a trigger sensor the phone still reports stays present.
	for (var i = 0; i < missing.length; i++) {
		if (!readings[missing[i]] && !accessibilityPreferredSensor(missing[i], inventory)) {
			readings[missing[i]] = { error: 'sensor_unavailable' };
		}
	}
	for (var j = 0; j < keys.length; j++) {
		var key = keys[j];
		if (readings[key] === undefined) { continue; }
		accessibilityRenderReading(key, readings[key], accessibilityPreferredSensor(key, inventory));
	}
	var stored = section.data('accReadings') || {};
	var step = readings['step_counter'] || stored['step_counter'];
	var stepDenied = !!(step && (step.error === 'permission_denied' || step.permission_granted === false));
	$('#accessibility_step_permission_note').prop('hidden', !stepDenied);
	accessibilityUpdateGrantButton();
}

function accessibilityPermissionWord(s) {
	if (s.permission_granted === false || s.permission_denied === true) { return accessibilityT('Needs activity permission'); }
	if (s.permission_granted === true) { return accessibilityT('Granted'); }
	return s.permission || '—';
}

function accessibilityInventoryStatus(s) {
	if (s.permission_granted === false || s.permission_denied === true) {
		return { text: accessibilityT('Needs activity permission'), state: 'warn' };
	}
	if (s.present === false || s.available === false) {
		return { text: accessibilityT('Not on this phone'), state: 'empty' };
	}
	if (accessibilityTriggerSensor(accessibilityCuratedKeyFor(s), s, null)) {
		return { text: accessibilityT('Present — waiting for a change'), state: 'ok' };
	}
	return { text: accessibilityT('Tap Read'), state: '' };
}

function accessibilityInventoryRow(sensor, index) {
	var s = sensor || {};
	var tr = $('<tr></tr>').attr('data-sensor-index', index);
	$('<td></td>').text(s.name || '—').appendTo(tr);
	$('<td></td>').text(s.type_name || (s.type !== undefined && s.type !== null ? '#' + s.type : '—')).appendTo(tr);
	$('<td></td>').text(s.vendor || '—').appendTo(tr);
	$('<td></td>').text(accessibilityPermissionWord(s)).appendTo(tr);
	$('<td></td>').text(accessibilityBoolWord(!!s.wakeup)).appendTo(tr);
	var status = accessibilityInventoryStatus(s);
	$('<td class="acc_sensor_row_status"></td>').attr('data-state', status.state).text(status.text).appendTo(tr);
	$('<td></td>').append(
		$('<button type="button" class="acc_read_sensor"></button>')
			.attr('hint', accessibilityT('Take one reading from this sensor'))
			.text(accessibilityT('Read'))
	).appendTo(tr);
	return tr;
}

// Draw the featured cards' availability and the All sensors table from the
// phone's own inventory. The curated cards keep their human labels; every other
// sensor is named by type_name or its own name.
function accessibilityRenderInventory(inv) {
	var section = $('#accessibility_sensors_section');
	if (!section.length) { return; }
	var sensors = accessibilityInventorySensors(inv);
	var haveInventory = sensors.length > 0;
	section.data('accInventory', sensors);
	for (var i = 0; i < accessibilityCuratedKeys.length; i++) {
		var key = accessibilityCuratedKeys[i];
		var card = accessibilitySensorCard(key);
		if (!card.length) { continue; }
		var preferred = accessibilityPreferredSensor(key, sensors);
		var current = card.find('[data-sensor-primary]').text();
		var placeholder = accessibilityTriggerSensor(key, preferred, null)
			? accessibilityT('Present — waiting for a change')
			: accessibilityT('Present — tap Read');
		if (preferred) {
			card.attr('data-sensor-present', '1');
			if (!current || current === '—' || current === accessibilityT('Not on this phone')) {
				var raw = [];
				if (preferred.type_name) { raw.push(preferred.type_name); }
				if (preferred.vendor) { raw.push(preferred.vendor); }
				accessibilityPaintCard(key, placeholder, raw.join(' · '), 'ok');
			}
		}
		else if (haveInventory) {
			card.attr('data-sensor-present', '0');
			if (!current || current === '—' || current === accessibilityT('Present — tap Read')
				|| current === accessibilityT('Present — waiting for a change')) {
				accessibilityPaintCard(key, accessibilityT('Not on this phone'), '', 'empty');
			}
		}
	}
	var wrap = $('#accessibility_sensor_table');
	var tbody = wrap.find('tbody');
	tbody.empty();
	if (!haveInventory) {
		wrap.prop('hidden', true);
		$('#accessibility_sensor_list_status').text(accessibilityT('No sensors reported.'));
		accessibilityUpdateGrantButton();
		return;
	}
	for (var j = 0; j < sensors.length; j++) {
		tbody.append(accessibilityInventoryRow(sensors[j], j));
	}
	wrap.prop('hidden', false);
	$('#accessibility_sensor_list_status').text(sensors.length + ' ' + accessibilityT('sensors'));
	accessibilityUpdateGrantButton();
}

// The Grant button appears only when the phone says a sensor's permission is
// missing, or a read came back permission_denied.
function accessibilityUpdateGrantButton() {
	var section = $('#accessibility_sensors_section');
	var button = $('#accessibility_open_permissions_button');
	if (!section.length || !button.length) { return; }
	var need = false;
	var sensors = section.data('accInventory') || [];
	for (var i = 0; i < sensors.length && !need; i++) {
		var s = sensors[i] || {};
		if (s.permission_granted === false || s.permission_denied === true) { need = true; }
	}
	var readings = section.data('accReadings') || {};
	for (var key in readings) {
		if (!Object.prototype.hasOwnProperty.call(readings, key)) { continue; }
		var r = readings[key] || {};
		if (r.error === 'permission_denied' || r.permission_granted === false) { need = true; }
	}
	button.prop('hidden', !need);
}

// One POST for one reading. The type alone is enough for the older app; the
// name and exact_name pin the entry when a type appears twice.
function accessibilityReadSensor(sensor, key, done) {
	var s = sensor || {};
	var type = (s.type !== undefined && s.type !== null) ? s.type : (key || '');
	var data = { type: type, timeout_ms: 2000, timestamp: Date.now() };
	if (s.name) { data.name = s.name; data.exact_name = s.name; }
	$.ajax({
		url: '/manager/configure/accessibility_read_sensor',
		type: 'POST',
		dataType: 'json',
		data: data,
		success: function(r) {
			if (!r || !r.ok) {
				done({ error: (r && r.error) ? r.error : 'bridge_unavailable' });
				return;
			}
			done(r.reading || { error: 'sensor_unavailable' });
		},
		error: function() {
			done({ error: 'bridge_unavailable' });
		}
	});
}

function accessibilityEnsureCardReadButtons() {
	$('#accessibility_sensors_section .acc_sensor_card[data-sensor]').each(function() {
		var card = $(this);
		if (card.find('[data-sensor-actions]').length) { return; }
		var actions = $('<div class="acc_sensor_actions" data-sensor-actions></div>');
		$('<button type="button" data-sensor-read></button>')
			.attr('hint', accessibilityT('Take one reading from this sensor'))
			.text(accessibilityT('Read'))
			.appendTo(actions);
		actions.appendTo(card);
	});
}

function accessibilityRenderWifi(w) {
	function put(field, text) {
		$('#accessibility_sensors_section [data-wifi="' + field + '"]').text(text || '—');
	}
	if (!w || w.available === false) {
		put('ssid', w && w.available === false ? accessibilityT('Not connected') : '—');
		put('rssi', '—'); put('link_speed_mbps', '—'); put('frequency_mhz', '—');
		return;
	}
	put('ssid', w.ssid ? String(w.ssid) : '—');
	put('rssi', (w.rssi !== undefined && w.rssi !== null) ? w.rssi + ' dBm' : '—');
	put('link_speed_mbps', (w.link_speed_mbps !== undefined && w.link_speed_mbps !== null) ? w.link_speed_mbps + ' Mbps' : '—');
	put('frequency_mhz', (w.frequency_mhz !== undefined && w.frequency_mhz !== null) ? w.frequency_mhz + ' MHz' : '—');
}

function accessibilityRenderDevice(d) {
	function put(field, text) {
		$('#accessibility_sensors_section [data-device="' + field + '"]').text(text === undefined || text === null || text === '' ? '—' : String(text));
	}
	if (!d) {
		var fields = ['screen_on', 'locked', 'orientation', 'battery_saver', 'thermal_status', 'ringer_mode',
			'audio_route', 'headphones', 'bluetooth_audio', 'usb_audio'];
		for (var i = 0; i < fields.length; i++) { put(fields[i], '—'); }
		return;
	}
	put('screen_on', accessibilityBoolWord(d.screen_on));
	put('locked', accessibilityBoolWord(d.locked));
	put('orientation', accessibilityOrientationWord(d.orientation));
	put('battery_saver', accessibilityBoolWord(d.battery_saver));
	var thermal = d.thermal_status;
	var thermalWords = ['None', 'Light', 'Moderate', 'Severe', 'Critical', 'Emergency', 'Shutdown'];
	if (thermal !== undefined && thermal !== null && /^\d+$/.test(String(thermal)) && thermalWords[Number(thermal)]) {
		thermal = accessibilityT(thermalWords[Number(thermal)]);
	}
	put('thermal_status', thermal);
	var ringer = d.ringer_mode;
	var ringerWords = { 0: 'Silent', 1: 'Vibrate', 2: 'Normal' };
	if (ringer !== undefined && ringer !== null) {
		var rk = String(ringer).toLowerCase();
		if (ringerWords[rk]) { ringer = accessibilityT(ringerWords[rk]); }
	}
	put('ringer_mode', ringer);
	var routes = Array.isArray(d.audio_route) ? d.audio_route : [];
	var routeText = [];
	for (var r = 0; r < routes.length; r++) {
		var rt = routes[r] || {};
		var name = rt.name || rt.type || '';
		if (!name) { continue; }
		routeText.push(String(name) + (rt.type && rt.name && rt.type !== rt.name ? ' (' + rt.type + ')' : '') + (rt.connected ? ' ✓' : ''));
	}
	put('audio_route', routeText.join(', ') || '—');
	put('headphones', accessibilityBoolWord(d.headphones));
	put('bluetooth_audio', accessibilityBoolWord(d.bluetooth_audio));
	put('usb_audio', accessibilityBoolWord(d.usb_audio));
}

function accessibilityBridgeMessage(r) {
	if (r && r.error === 'bridge_unavailable') {
		return accessibilityT('Phone bridge is not connected. Open the JawnOS app on the phone and try again.');
	}
	if (r && r.error === 'invalid_config') {
		return accessibilityT('The accessibility settings were not valid JSON.');
	}
	if (r && r.error) {
		return accessibilityT('Could not complete that request') + ' (' + r.error + ').';
	}
	return accessibilityT('Phone bridge is not connected. Open the JawnOS app on the phone and try again.');
}

function accessibilitySetBridge(ok, text) {
	var badge = $('#accessibility_bridge_badge');
	if (!badge.length) { return; }
	badge.attr('data-state', ok ? 'ok' : 'bad');
	$('#accessibility_bridge_status').text(text);
}

function accessibilityBridgeUnavailable(r) {
	var msg = accessibilityBridgeMessage(r);
	accessibilitySetBridge(false, accessibilityT('not connected'));
	$('#accessibility_sensors_status').text(msg);
	$('#accessibility_step_permission_note').prop('hidden', true);
	$('#accessibility_sensor_list_status').text(accessibilityT('Phone bridge unavailable'));
	$('#accessibility_open_permissions_button').prop('hidden', true);
	// A poll that fails does not erase what the phone already said. The status
	// line and the bridge dot carry the news: a card keeps the reading it has,
	// and only a card with none is marked "No reading". Painting the whole panel
	// "Phone bridge unavailable" over a good snapshot is what made the sensors
	// look dead while the app was answering.
	var section = $('#accessibility_sensors_section');
	var readings = section.data('accReadings') || {};
	for (var i = 0; i < accessibilityCuratedKeys.length; i++) {
		var key = accessibilityCuratedKeys[i];
		if (readings[key] === undefined) {
			accessibilityPaintCard(key, accessibilityT('No reading'), '', 'empty');
		}
	}
	var inventory = section.data('accInventory') || [];
	if (!inventory.length) { $('#accessibility_sensor_table').prop('hidden', true); }
}

var accessibilityAutoRefreshTimer = null;
var accessibilityRefreshInFlight = false;
function accessibilityStopAutoRefresh() {
	if (accessibilityAutoRefreshTimer) {
		clearInterval(accessibilityAutoRefreshTimer);
		accessibilityAutoRefreshTimer = null;
	}
}
function accessibilityStartAutoRefresh() {
	accessibilityStopAutoRefresh();
	accessibilityAutoRefreshTimer = setInterval(function() {
		if (document.hidden || !$('#accessibility_list').is(':visible') || !$('#accessibility_auto_refresh').prop('checked')) {
			accessibilityStopAutoRefresh();
			return;
		}
		accessibilityRefreshSensors(true);
	}, 10000);
}

function accessibilityRenderServiceState(acc) {
	if (!acc || typeof acc !== 'object') { return; }
	var connected = !!acc.service_connected;
	var enabled = !!acc.service_enabled;
	var connected_el = $('#accessibility_service_connected');
	if (connected_el.length) { connected_el.text(connected ? accessibilityT('connected') : accessibilityT('not connected')); }
	var enabled_el = $('#accessibility_service_enabled');
	if (enabled_el.length) { enabled_el.text(enabled ? accessibilityT('enabled') : accessibilityT('not enabled')); }
	var hint = $('#accessibility_service_hint');
	if (hint.length) {
		if (!enabled) { hint.text(accessibilityT('Enable it in Settings > Accessibility, then come back here.')); }
		else if (!connected) { hint.text(accessibilityT('Android has not connected it yet.')); }
		else { hint.text(''); }
	}
}

function accessibilityRefreshSensors(silent) {
	var panel = $('#accessibility_sensors_section');
	if (!panel.length || accessibilityRefreshInFlight) { return; }
	var button = $('#accessibility_refresh_sensors');
	var status = $('#accessibility_sensors_status');
	accessibilityRefreshInFlight = true;
	if (!silent) {
		button.attr('disabled', 'disabled').addClass('acc_busy');
		status.text(accessibilityT('Reading sensors…'));
	}
	$.ajax({
		url: '/manager/configure/accessibility_sensors',
		type: 'GET',
		dataType: 'json',
		cache: false,
		data: { timestamp: Date.now() },
		success: function(r) {
			accessibilityRefreshInFlight = false;
			button.removeAttr('disabled').removeClass('acc_busy');
			if (!r || !r.ok) { accessibilityBridgeUnavailable(r); return; }
			accessibilitySetBridge(true, accessibilityT('connected'));
			$('#accessibility_sensors_status').text(accessibilityT('Updated') + ' ' + new Date().toLocaleTimeString());
			if (r.inventory !== undefined || r.sensors !== undefined) {
				accessibilityRenderInventory(Array.isArray(r.sensors) ? r.sensors : r.inventory);
			}
			accessibilityRenderSnapshot(r.snapshot);
			accessibilityRenderWifi(r.wifi);
			accessibilityRenderDevice(r.device);
		},
		error: function() {
			accessibilityRefreshInFlight = false;
			button.removeAttr('disabled').removeClass('acc_busy');
			accessibilitySetBridge(false, accessibilityT('unreachable'));
			$('#accessibility_sensors_status').text(accessibilityT('Could not reach JawnOS. Try again.'));
		}
	});
}

function accessibilityLoadState() {
	var panel = $('#accessibility_sensors_section');
	if (!panel.length) { return; }
	$.ajax({
		url: '/manager/configure/accessibility_state',
		type: 'GET',
		dataType: 'json',
		cache: false,
		data: { timestamp: Date.now() },
		success: function(r) {
			if (!r || !r.ok) {
				accessibilityBridgeUnavailable(r);
				return;
			}
			accessibilitySetBridge(true, accessibilityT('connected'));
			accessibilityRenderServiceState(r.accessibility);
			if (r.sensors_ok === 0) {
				$('#accessibility_sensors_status').text(accessibilityT('Sensors are unavailable right now.'));
			}
			if (r.inventory !== undefined || r.sensors !== undefined) {
				accessibilityRenderInventory(Array.isArray(r.sensors) ? r.sensors : r.inventory);
			}
			if (r.snapshot !== undefined && r.snapshot !== null) {
				accessibilityRenderSnapshot(r.snapshot);
				$('#accessibility_sensors_status').text(accessibilityT('Updated') + ' ' + new Date().toLocaleTimeString());
			}
			if (r.wifi !== undefined) { accessibilityRenderWifi(r.wifi); }
			if (r.device !== undefined) { accessibilityRenderDevice(r.device); }
		},
		error: function() {
			accessibilitySetBridge(false, accessibilityT('unreachable'));
			$('#accessibility_sensors_status').text(accessibilityT('Could not reach JawnOS. Try again.'));
		}
	});
}

function accessibilitySensorsOnShow() {
	var section = $('#accessibility_sensors_section');
	if (!section.length) { return; }
	accessibilityEnsureCardReadButtons();
	accessibilityStopAutoRefresh();
	if (!section.data('accSensorsLoaded')) {
		section.data('accSensorsLoaded', 1);
		accessibilityLoadState();
	}
	if ($('#accessibility_auto_refresh').prop('checked')) { accessibilityStartAutoRefresh(); }
}

$(document).on('click', '.configure_toggle', function() {
	if (this.id !== 'accessibility_setting') { accessibilityStopAutoRefresh(); }
});

$(document).on('change', '#accessibility_auto_refresh', function() {
	if ($(this).prop('checked') && $('#accessibility_list').is(':visible')) {
		accessibilityStartAutoRefresh();
	}
	else {
		accessibilityStopAutoRefresh();
	}
});

$(document).on('visibilitychange', function() {
	if (document.hidden) {
		accessibilityStopAutoRefresh();
	}
	else if ($('#accessibility_auto_refresh').prop('checked') && $('#accessibility_list').is(':visible')) {
		accessibilityStartAutoRefresh();
	}
});

$(document).on('click', '#accessibility_refresh_sensors', function() {
	accessibilityRefreshSensors(false);
});

$(document).on('click', '#accessibility_wifi_scan_button', function() {
	var status = $('#accessibility_wifi_scan_status');
	var list = $('#accessibility_wifi_list');
	var button = $(this);
	button.attr('disabled', 'disabled');
	status.text(accessibilityT('Scanning Wi-Fi…'));
	list.empty();
	$.ajax({
		url: '/manager/configure/accessibility_wifi_scan',
		type: 'GET',
		dataType: 'json',
		cache: false,
		data: { timestamp: Date.now() },
		success: function(r) {
			button.removeAttr('disabled');
			if (!r || !r.ok) { status.text(accessibilityBridgeMessage(r)); return; }
			var nets = Array.isArray(r.networks) ? r.networks : [];
			status.text(r.error ? accessibilityT('Could not scan') + ': ' + r.error : nets.length + ' ' + accessibilityT('networks'));
			if (!nets.length) {
				$('<span class="acc_empty"></span>').text(accessibilityT('No networks found.')).appendTo(list);
				return;
			}
			for (var i = 0; i < nets.length; i++) {
				var n = nets[i] || {};
				var row = $('<div class="acc_wifi_row"></div>');
				$('<div></div>').text((n.ssid || accessibilityT('(hidden network)')) + ' · ' + (n.rssi !== undefined ? n.rssi + ' dBm' : '—')).appendTo(row);
				var meta = [];
				if (n.bssid) { meta.push(n.bssid); }
				if (n.frequency) { meta.push(n.frequency + ' MHz'); }
				if (n.capabilities) { meta.push(n.capabilities); }
				$('<div class="acc_wifi_meta"></div>').text(meta.join(' · ')).appendTo(row);
				list.append(row);
			}
		},
		error: function() {
			button.removeAttr('disabled');
			status.text(accessibilityT('Could not reach JawnOS. Try again.'));
		}
	});
});

$(document).on('click', '#accessibility_read_location_button', function() {
	var status = $('#accessibility_location_status');
	var button = $(this);
	button.attr('disabled', 'disabled');
	status.text(accessibilityT('Reading location…'));
	$.ajax({
		url: '/manager/configure/accessibility_location',
		type: 'GET',
		dataType: 'json',
		cache: false,
		data: { provider: 'gps', timeout_ms: 5000, timestamp: Date.now() },
		success: function(r) {
			button.removeAttr('disabled');
			if (!r || !r.ok) {
				status.text(accessibilityBridgeMessage(r));
				return;
			}
			var loc = r.location || {};
			if (loc.error) {
				status.text(accessibilityErrorText(loc));
				return;
			}
			function put(field, text) {
				$('#accessibility_sensors_section [data-location="' + field + '"]').text(text === undefined || text === null || text === '' ? '—' : String(text));
			}
			put('latitude', accessibilityNum(loc.latitude, 6));
			put('longitude', accessibilityNum(loc.longitude, 6));
			if (loc.has_altitude && loc.altitude !== undefined && loc.altitude !== null) {
				put('altitude', accessibilityNum(loc.altitude, 1) + ' m');
			}
			else if (loc.altitude !== undefined && loc.altitude !== null) {
				put('altitude', accessibilityNum(loc.altitude, 1) + ' m');
			}
			else { put('altitude', '—'); }
			put('speed', (loc.speed !== undefined && loc.speed !== null) ? accessibilityNum(loc.speed, 2) + ' m/s' : '—');
			put('bearing', (loc.bearing !== undefined && loc.bearing !== null) ? accessibilityNum(loc.bearing, 0) + '°' : '—');
			put('accuracy', (loc.accuracy !== undefined && loc.accuracy !== null) ? accessibilityNum(loc.accuracy, 1) + ' m' : '—');
			put('vertical_accuracy', (loc.vertical_accuracy !== undefined && loc.vertical_accuracy !== null) ? accessibilityNum(loc.vertical_accuracy, 1) + ' m' : '—');
			status.text(accessibilityT('Updated') + ' ' + new Date().toLocaleTimeString());
		},
		error: function() {
			button.removeAttr('disabled');
			status.text(accessibilityT('Could not reach JawnOS. Try again.'));
		}
	});
});

$(document).on('click', '#accessibility_audio_level_button', function() {
	var status = $('#accessibility_audio_level_status');
	var button = $(this);
	button.attr('disabled', 'disabled');
	status.text(accessibilityT('Measuring microphone…'));
	$.ajax({
		url: '/manager/configure/accessibility_audio_level',
		type: 'POST',
		dataType: 'json',
		data: { duration_ms: 1000, timestamp: Date.now() },
		success: function(r) {
			button.removeAttr('disabled');
			if (!r || !r.ok) { status.text(accessibilityBridgeMessage(r)); return; }
			var level = r.level || {};
			if (level.error) {
				status.text(level.error === 'permission_denied'
					? accessibilityT('Microphone permission denied. Grant it to the JawnOS app on the phone and try again.')
					: accessibilityErrorText(level));
				return;
			}
			var rms = (level.rms_dbfs !== undefined && level.rms_dbfs !== null) ? accessibilityNum(level.rms_dbfs, 1) + ' dBFS' : '—';
			var peak = (level.peak_dbfs !== undefined && level.peak_dbfs !== null) ? accessibilityNum(level.peak_dbfs, 1) + ' dBFS' : '—';
			$('#accessibility_sensors_section [data-audio="rms_dbfs"]').text(rms);
			$('#accessibility_sensors_section [data-audio="peak_dbfs"]').text(peak);
			status.text(accessibilityT('Updated') + ' ' + new Date().toLocaleTimeString());
		},
		error: function() {
			button.removeAttr('disabled');
			status.text(accessibilityT('Could not reach JawnOS. Try again.'));
		}
	});
});

$(document).on('click', '#accessibility_sensor_list_button', function() {
	var status = $('#accessibility_sensor_list_status');
	var button = $(this);
	button.attr('disabled', 'disabled');
	status.text(accessibilityT('Loading sensor list…'));
	$.ajax({
		url: '/manager/configure/accessibility_sensor_list',
		type: 'GET',
		dataType: 'json',
		cache: false,
		data: { timestamp: Date.now() },
		success: function(r) {
			button.removeAttr('disabled');
			if (!r || !r.ok) { status.text(accessibilityBridgeMessage(r)); return; }
			accessibilityRenderInventory(r.sensors);
		},
		error: function() {
			button.removeAttr('disabled');
			status.text(accessibilityT('Could not reach JawnOS. Try again.'));
		}
	});
});

// A Read on a featured card takes one reading for its curated type, using the
// non-wakeup entry when the phone reports the type twice.
$(document).on('click', '#accessibility_sensors_section [data-sensor-read]', function() {
	var button = $(this);
	var card = button.closest('.acc_sensor_card');
	var key = card.attr('data-sensor') || '';
	var sensors = $('#accessibility_sensors_section').data('accInventory') || [];
	var sensor = accessibilityPreferredSensor(key, sensors);
	button.attr('disabled', 'disabled');
	accessibilityReadSensor(sensor, key, function(reading) {
		button.removeAttr('disabled');
		accessibilityRenderReading(key, reading, sensor);
	});
});

// A Read on an inventory row names the exact sensor, so the two
// device_orientation entries stay distinct.
$(document).on('click', '#accessibility_sensor_table .acc_read_sensor', function() {
	var button = $(this);
	var row = button.closest('tr');
	var index = Number(row.attr('data-sensor-index'));
	var section = $('#accessibility_sensors_section');
	var sensors = section.data('accInventory') || [];
	var sensor = sensors[index] || null;
	var key = accessibilityCuratedKeyFor(sensor || {});
	var statusCell = row.find('.acc_sensor_row_status');
	button.attr('disabled', 'disabled');
	statusCell.attr('data-state', '').text(accessibilityT('Reading…'));
	accessibilityReadSensor(sensor, key, function(reading) {
		button.removeAttr('disabled');
		var status = accessibilitySensorStatus(key, reading, sensor);
		statusCell.attr('data-state', status.state).text(status.text);
		var readings = section.data('accReadings') || {};
		readings['sensor_' + index] = reading;
		section.data('accReadings', readings);
		if (key && accessibilityPreferredSensor(key, sensors) === sensor) {
			accessibilityRenderReading(key, reading, sensor);
		}
		accessibilityUpdateGrantButton();
	});
});

$(document).on('click', '#accessibility_open_permissions_button', function() {
	var button = $(this);
	var status = $('#accessibility_open_permissions_status');
	button.attr('disabled', 'disabled');
	status.text(accessibilityT('Opening the phone app permission screen…'));
	$.ajax({
		url: '/manager/configure/accessibility_open_permissions',
		type: 'POST',
		dataType: 'json',
		data: { permission: 'ACTIVITY_RECOGNITION', timestamp: Date.now() },
		success: function(r) {
			button.removeAttr('disabled');
			if (!r || !r.ok) {
				$('#accessibility_step_permission_note').prop('hidden', false);
				status.text(accessibilityT('The phone app could not open its permission screen. Grant activity permission in the JawnOS app settings on the phone, then refresh.'));
				return;
			}
			status.text(accessibilityT('Opened the phone app permission screen. Grant activity permission there, then refresh.'));
		},
		error: function() {
			button.removeAttr('disabled');
			status.text(accessibilityT('Could not reach JawnOS. Try again.'));
		}
	});
});


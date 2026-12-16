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
	if (typeof v === 'number' || /^\d+$/.test(String(v))) {
		var n = Number(v);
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

function accessibilitySensorPrimary(key, r) {
	var vals = accessibilityValues(r);
	var v0 = vals.length ? vals[0] : undefined;
	if (key === 'light') {
		return (accessibilityNum(v0, 0) === '') ? '' : accessibilityNum(v0, 0) + ' lx';
	}
	if (key === 'proximity') {
		var n = Number(v0);
		if (isNaN(n)) { return vals.length ? String(v0) : ''; }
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

function accessibilityErrorText(r) {
	var err = (r && r.error) ? String(r.error) : '';
	if (err === 'permission_denied') {
		var msg = accessibilityT('Permission denied');
		if (r && r.permission) { msg += ' (' + r.permission + ')'; }
		return msg;
	}
	if (err === 'timeout') { return accessibilityT('No reading arrived in time'); }
	if (err === 'sensor_unavailable') { return accessibilityT('Not available on this phone'); }
	if (err) { return accessibilityT('Unavailable') + ': ' + err; }
	return accessibilityT('Not available on this phone');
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

function accessibilityRenderReading(key, r) {
	if (!r) {
		accessibilityPaintCard(key, accessibilityT('No reading'), '', 'empty');
		return;
	}
	if (r.error) {
		accessibilityPaintCard(key, accessibilityErrorText(r), '', 'error');
		return;
	}
	if (r.ok === false) {
		accessibilityPaintCard(key, accessibilityErrorText(r), '', 'error');
		return;
	}
	var primary = accessibilitySensorPrimary(key, r);
	if (!primary) { primary = accessibilityT('No reading'); }
	var raw = [];
	var vals = accessibilityValues(r);
	if (vals.length) { raw.push('[' + vals.join(', ') + ']'); }
	if (r.accuracy !== undefined && r.accuracy !== null) { raw.push(accessibilityT('accuracy') + ' ' + r.accuracy); }
	if (r.type_name) { raw.push(r.type_name); }
	accessibilityPaintCard(key, primary, raw.join(' · '), primary ? 'ok' : 'empty');
}

function accessibilityRenderSnapshot(snap) {
	var keys = ['light', 'proximity', 'pressure', 'accelerometer', 'linear_acceleration', 'gravity',
		'gyroscope', 'rotation_vector', 'game_rotation_vector', 'magnetic_field', 'step_counter',
		'device_orientation', 'tilt_detector', 'pick_up_gesture', 'significant_motion'];
	var readings = (snap && snap.readings && typeof snap.readings === 'object') ? snap.readings : {};
	var missing = (snap && Array.isArray(snap.missing)) ? snap.missing : [];
	for (var i = 0; i < missing.length; i++) {
		if (!readings[missing[i]]) { readings[missing[i]] = { error: 'sensor_unavailable' }; }
	}
	for (var j = 0; j < keys.length; j++) {
		accessibilityRenderReading(keys[j], readings[keys[j]]);
	}
	var step = readings['step_counter'];
	var stepDenied = !!(step && step.error === 'permission_denied');
	$('#accessibility_step_permission_note').prop('hidden', !stepDenied);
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
	var keys = ['light', 'proximity', 'pressure', 'accelerometer', 'linear_acceleration', 'gravity',
		'gyroscope', 'rotation_vector', 'game_rotation_vector', 'step_counter',
		'device_orientation', 'tilt_detector', 'pick_up_gesture', 'significant_motion'];
	for (var i = 0; i < keys.length; i++) {
		accessibilityPaintCard(keys[i], accessibilityT('Phone bridge unavailable'), '', 'error');
	}
	accessibilityRenderWifi(null);
	accessibilityRenderDevice(null);
}

var accessibilityAutoRefreshTimer = null;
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

function accessibilityRefreshSensors(silent) {
	var panel = $('#accessibility_sensors_section');
	if (!panel.length) { return; }
	var button = $('#accessibility_refresh_sensors');
	var status = $('#accessibility_sensors_status');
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
			button.removeAttr('disabled').removeClass('acc_busy');
			if (!r || !r.ok) { accessibilityBridgeUnavailable(r); return; }
			accessibilitySetBridge(true, accessibilityT('connected'));
			$('#accessibility_sensors_status').text(accessibilityT('Updated') + ' ' + new Date().toLocaleTimeString());
			accessibilityRenderSnapshot(r.snapshot);
			accessibilityRenderWifi(r.wifi);
			accessibilityRenderDevice(r.device);
		},
		error: function() {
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
	var wrap = $('#accessibility_sensor_table');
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
			var sensors = Array.isArray(r.sensors) ? r.sensors : [];
			var tbody = wrap.find('tbody');
			tbody.empty();
			for (var i = 0; i < sensors.length; i++) {
				var s = sensors[i] || {};
				var tr = $('<tr></tr>');
				$('<td></td>').text(s.name || '—').appendTo(tr);
				$('<td></td>').text(s.type_name || (s.type !== undefined && s.type !== null ? '#' + s.type : '—')).appendTo(tr);
				$('<td></td>').text(s.vendor || '—').appendTo(tr);
				$('<td></td>').text(s.permission || '—').appendTo(tr);
				$('<td></td>').text(accessibilityBoolWord(!!s.wakeup)).appendTo(tr);
				tbody.append(tr);
			}
			wrap.prop('hidden', false);
			status.text(sensors.length + ' ' + accessibilityT('sensors'));
		},
		error: function() {
			button.removeAttr('disabled');
			status.text(accessibilityT('Could not reach JawnOS. Try again.'));
		}
	});
});


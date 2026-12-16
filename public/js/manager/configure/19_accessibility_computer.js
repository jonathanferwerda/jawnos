// ---- Configure -> Accessibility: computer sensor review --------------------
// A Linux computer's real sensors are read by scripts/sensors_linux.pl. This
// card asks the manager for one device's snapshot on demand; a peer is read
// over ssh by the manager, so the browser never talks to the peer directly.
// Nothing polls: the button is the only reader, and the result is rebuilt with
// text nodes so a sensor label cannot become markup.

function accessibilityComputerRow(rows, label, value) {
	if (value === null || value === undefined || value === '') { return; }
	rows.push([label, String(value)]);
}

function accessibilityComputerKv(rows) {
	var dl = $('<dl>');
	for (var i = 0; i < rows.length; i++) {
		dl.append($('<dt>').text(rows[i][0]));
		dl.append($('<dd>').text(rows[i][1]));
	}
	return dl;
}

function accessibilityComputerSection(title, body) {
	var wrap = $('<div>');
	wrap.append($('<h5>').text(title));
	wrap.append(body);
	return wrap;
}

function accessibilityComputerDuration(seconds) {
	var n = Number(seconds);
	if (isNaN(n) || n < 0) { return ''; }
	var days = Math.floor(n / 86400);
	var hours = Math.floor((n % 86400) / 3600);
	if (days > 0) { return days + 'd ' + hours + 'h'; }
	return hours + 'h ' + Math.floor((n % 3600) / 60) + 'm';
}

function accessibilityComputerRender(snapshot, host) {
	var out = $('#accessibility_panel .accessibility_computer_sensors_result').filter(function() {
		return $(this).closest('.accessibility_device_view').is(':visible');
	}).first();
	if (!out.length) { return; }
	out.empty().prop('hidden', false);
	if (!snapshot || typeof snapshot !== 'object') {
		out.append($('<p class="cfg-note">').text(accessibilityT('The sensor reader did not answer.')));
		return;
	}
	if (snapshot.ok === false || snapshot.ok === 0) {
		out.append($('<p class="cfg-note">').text(snapshot.error || accessibilityT('The sensor reader did not answer.')));
		return;
	}
	var readings = snapshot.readings || {};
	var head = [];
	accessibilityComputerRow(head, accessibilityT('Host'), host || snapshot.host || '');
	accessibilityComputerRow(head, accessibilityT('Computer'), snapshot.hostname || '');
	out.append(accessibilityComputerKv(head));

	var battery = readings.battery || {};
	if (battery.ok) {
		var rows = [];
		accessibilityComputerRow(rows, accessibilityT('Charge'), (battery.percent !== undefined ? battery.percent + '%' : ''));
		accessibilityComputerRow(rows, accessibilityT('Status'), battery.status || '');
		accessibilityComputerRow(rows, accessibilityT('Power'), battery.plugged ? accessibilityT('AC connected') : accessibilityT('On battery'));
		if (battery.time_to_empty_min !== undefined) {
			accessibilityComputerRow(rows, accessibilityT('Time left'), battery.time_to_empty_min + ' ' + accessibilityT('min'));
		}
		out.append(accessibilityComputerSection(accessibilityT('Battery'), accessibilityComputerKv(rows)));
	}

	var thermal = readings.thermal || {};
	if (thermal.ok) {
		var trows = [];
		accessibilityComputerRow(trows, accessibilityT('Hottest'), thermal.max_c + ' °C');
		var body = accessibilityComputerKv(trows);
		if (Array.isArray(thermal.sensors) && thermal.sensors.length) {
			var list = $('<ul>');
			for (var i = 0; i < thermal.sensors.length; i++) {
				list.append($('<li>').text((thermal.sensors[i].name || '') + ' — ' + thermal.sensors[i].c + ' °C'));
			}
			body.append(list);
		}
		if (Array.isArray(thermal.fans) && thermal.fans.length) {
			for (var f = 0; f < thermal.fans.length; f++) {
				body.append($('<div class="cfg-note">').text((thermal.fans[f].name || '') + ' — ' + thermal.fans[f].rpm + ' rpm'));
			}
		}
		out.append(accessibilityComputerSection(accessibilityT('Thermal'), body));
	}

	var memory = readings.memory || {};
	if (memory.ok) {
		var mrows = [];
		accessibilityComputerRow(mrows, accessibilityT('Memory'), memory.used_mb + ' / ' + memory.total_mb + ' MB');
		accessibilityComputerRow(mrows, accessibilityT('Used'), (memory.used_percent !== undefined ? memory.used_percent + '%' : ''));
		out.append(accessibilityComputerSection(accessibilityT('Memory'), accessibilityComputerKv(mrows)));
	}

	var load = readings.load || {};
	if (load.ok) {
		var lrows = [];
		accessibilityComputerRow(lrows, accessibilityT('1 minute'), load.one);
		accessibilityComputerRow(lrows, accessibilityT('5 minutes'), load.five);
		accessibilityComputerRow(lrows, accessibilityT('15 minutes'), load.fifteen);
		out.append(accessibilityComputerSection(accessibilityT('Load'), accessibilityComputerKv(lrows)));
	}

	var uptime = readings.uptime || {};
	if (uptime.ok) {
		var urows = [];
		accessibilityComputerRow(urows, accessibilityT('Uptime'), accessibilityComputerDuration(uptime.seconds));
		out.append(accessibilityComputerSection(accessibilityT('Uptime'), accessibilityComputerKv(urows)));
	}

	var backlight = readings.backlight || {};
	if (backlight.ok) {
		var brows = [];
		accessibilityComputerRow(brows, accessibilityT('Brightness'), (backlight.percent !== undefined ? backlight.percent + '%' : ''));
		out.append(accessibilityComputerSection(accessibilityT('Display'), accessibilityComputerKv(brows)));
	}

	var wifi = readings.wifi || {};
	if (wifi.ok) {
		var wrows = [];
		accessibilityComputerRow(wrows, accessibilityT('State'), wifi.available ? accessibilityT('Connected') : accessibilityT('Not connected'));
		accessibilityComputerRow(wrows, accessibilityT('Network'), wifi.ssid || '');
		accessibilityComputerRow(wrows, accessibilityT('Signal'), (wifi.rssi_dbm !== undefined ? wifi.rssi_dbm + ' dBm' : ''));
		accessibilityComputerRow(wrows, accessibilityT('Link speed'), (wifi.link_speed_mbps !== undefined ? wifi.link_speed_mbps + ' Mbps' : ''));
		accessibilityComputerRow(wrows, accessibilityT('Frequency'), (wifi.frequency_mhz !== undefined ? wifi.frequency_mhz + ' MHz' : ''));
		accessibilityComputerRow(wrows, accessibilityT('Address'), wifi.ip || '');
		out.append(accessibilityComputerSection(accessibilityT('Wi-Fi'), accessibilityComputerKv(wrows)));
	}

	var iio = readings.iio || {};
	if (iio.ok) {
		var irows = [];
		if (iio.accelerometer && Array.isArray(iio.accelerometer.values)) {
			accessibilityComputerRow(irows, accessibilityT('Accelerometer'),
				iio.accelerometer.values.map(function(v) { return Number(v).toFixed(3); }).join(', ') + ' m/s²');
		}
		if (iio.light && iio.light.value !== undefined) {
			accessibilityComputerRow(irows, accessibilityT('Ambient light'), iio.light.value + ' lx');
		}
		if (iio.proximity && iio.proximity.value !== undefined) {
			accessibilityComputerRow(irows, accessibilityT('Proximity'), iio.proximity.value);
		}
		if (iio.pressure && iio.pressure.value !== undefined) {
			accessibilityComputerRow(irows, accessibilityT('Pressure'), iio.pressure.value + ' kPa');
		}
		if (iio.temperature && iio.temperature.value !== undefined) {
			accessibilityComputerRow(irows, accessibilityT('Temperature'), iio.temperature.value + ' °C');
		}
		if (irows.length) {
			out.append(accessibilityComputerSection(accessibilityT('Hardware sensors'), accessibilityComputerKv(irows)));
		}
	}

	if (Array.isArray(snapshot.missing) && snapshot.missing.length) {
		out.append($('<p class="cfg-note">').text(accessibilityT('Not present') + ': ' + snapshot.missing.join(', ')));
	}
}

$(document).on('click', '.accessibility_computer_sensors_read', function() {
	var button = $(this);
	var view = button.closest('.accessibility_device_view');
	var device = view.attr('data-accessibility-device') || '';
	var status = view.find('.accessibility_computer_sensors_status');
	var card = button.closest('.accessibility_computer_sensors_card');
	var out = card.find('.accessibility_computer_sensors_result');
	button.prop('disabled', true).addClass('acc_busy');
	status.text(accessibilityT('Reading sensors…'));
	out.empty().prop('hidden', true);
	$.ajax({
		url: '/manager/configure/accessibility/computer_sensors',
		dataType: 'json',
		data: { device: device }
	}).done(function(data) {
		if (data && data.ok) {
			status.text(accessibilityT('Read') + ' · ' + (data.host || ''));
			accessibilityComputerRender(data.snapshot, data.host || '');
		}
		else {
			status.text((data && data.error) ? data.error : accessibilityT('The sensor reader did not answer.'));
			out.empty().prop('hidden', true);
		}
	}).fail(function() {
		status.text(accessibilityT('The sensor reader did not answer.'));
	}).always(function() {
		button.prop('disabled', false).removeClass('acc_busy');
	});
});

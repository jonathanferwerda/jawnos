// Keyboard and mouse controls for a Pico 2 W (jkeyboard).
//
// The board is a USB HID keyboard/mouse only while armed. Every action goes
// through /manager/embedded/hid so the house validates it, sends it over the
// authenticated /device/ws socket and keeps the audit row; the panel only
// displays the returned state and recent command log.
var embeddedHidBusy = false;

function embeddedHidChip() {
	var holder = $('#embedded_keyboard');
	var chip = holder.attr('data-chip') || '';
	if (!chip) { chip = $('#embedded_device_chip_id').val() || ''; }
	return chip;
}

function embeddedHidEdt() {
	var holder = $('#embedded_keyboard');
	var edt = holder.attr('data-edt') || '';
	if (!edt) { edt = $('#embedded_device_picker').val() || 'microcontroller'; }
	return edt;
}

function embeddedHidRender(data) {
	data = data || {};
	var state = data.state || {};
	var armed = state.armed ? 'armed' : 'unarmed';
	var host = state.host ? 'host present' : 'no host';
	var line = $('<div>');
	line.append($('<b>').text(armed.charAt(0).toUpperCase() + armed.slice(1)));
	line.append(document.createTextNode(' - ' + host + (data.online ? ' - house link up' : ' - no house link')));
	if (state.last) { line.append(document.createTextNode(' - last error: ' + state.last)); }
	$('#embedded_hid_state').empty().append(line);
	var rows = data.rows || [];
	var log = $('#embedded_hid_log').empty();
	if (!rows.length) {
		log.append($('<div>').text('No commands yet.'));
		return;
	}
	for (var i = rows.length - 1; i >= 0 && i >= rows.length - 12; i--) {
		var r = rows[i] || {};
		var when = r.at ? new Date(r.at).toLocaleTimeString() : '';
		var text = when + '  ' + (r.op || '?') + ' - ' + (r.result || '');
		if (r.summary && r.summary !== r.op) { text += ' (' + r.summary + ')'; }
		log.append($('<div>').text(text));
	}
}

function embeddedHidLoad() {
	var chip = embeddedHidChip();
	if (!chip) {
		$('#embedded_hid_state').text('Choose a device first.');
		return;
	}
	$.ajax({
		url: '/manager/embedded/hid',
		type: 'GET',
		dataType: 'json',
		data: { chip_id: chip, edt: embeddedHidEdt() }
	}).done(function(data) {
		embeddedHidRender(data);
	}).fail(function() {
		$('#embedded_hid_state').text('The house did not answer.');
	});
}

function embeddedHidSend(op, extra) {
	var chip = embeddedHidChip();
	if (!chip || embeddedHidBusy) { return; }
	embeddedHidBusy = true;
	var payload = { chip_id: chip, edt: embeddedHidEdt(), op: op, timestamp: Date.now() };
	for (var k in (extra || {})) {
		if (Object.prototype.hasOwnProperty.call(extra, k)) { payload[k] = extra[k]; }
	}
	$.ajax({
		url: '/manager/embedded/hid',
		type: 'POST',
		dataType: 'json',
		data: payload
	}).done(function(data) {
		if (data && data.ok === 0 && data.error) {
			$('#embedded_hid_state').text(String(data.error));
			embeddedHidRender({ state: (data.state || {}), rows: (data.rows || []), online: false });
		}
		else {
			embeddedHidRender(data || {});
		}
	}).fail(function() {
		$('#embedded_hid_state').text('The house did not answer.');
	}).always(function() {
		embeddedHidBusy = false;
	});
}

$(document).on('click', '#embedded_hid_arm', function() { embeddedHidSend('arm', {}); });
$(document).on('click', '#embedded_hid_disarm', function() { embeddedHidSend('disarm', {}); });
$(document).on('click', '#embedded_hid_release', function() { embeddedHidSend('release_all', {}); });
$(document).on('click', '#embedded_hid_refresh', function() { embeddedHidLoad(); });

$(document).on('click', '#embedded_hid_send_text', function() {
	var text = $('#embedded_hid_text').val() || '';
	if (!text.length) { return; }
	embeddedHidSend('type', { text: text });
	$('#embedded_hid_text').val('');
});

$(document).on('click', '.embedded_hid_key', function() {
	embeddedHidSend('key', { key: $(this).attr('data-key') || '' });
});

$(document).on('click', '.embedded_hid_combo', function() {
	embeddedHidSend('combo', {
		key: $(this).attr('data-key') || '',
		mods: $(this).attr('data-mods') || ''
	});
});

$(document).on('click', '.embedded_hid_move', function() {
	embeddedHidSend('move', {
		dx: parseInt($(this).attr('data-dx') || '0', 10),
		dy: parseInt($(this).attr('data-dy') || '0', 10)
	});
});

$(document).on('click', '.embedded_hid_click', function() {
	embeddedHidSend('click', { button: $(this).attr('data-button') || 'left' });
});

$(document).on('click', '.embedded_hid_wheel', function() {
	embeddedHidSend('wheel', { dy: parseInt($(this).attr('data-dy') || '0', 10) });
});

$(document).on('click', '#embedded .embedded_pill[data-pill="keyboard"]', function() {
	embeddedHidLoad();
});

$(document).ready(function() { embeddedHidLoad(); });

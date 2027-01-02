// Table condition card (jkeyboard slice 4).
//
// Reads GET /manager/embedded/host_report for the selected Pico's table
// reporter and asks the table for a fresh report with POST report_now (sent
// through the Pico as a JAWNCMD line). The report fields are named data only;
// every value renders as text.
var embeddedHostBusy = false;

function embeddedHostChip() {
	var holder = $('#embedded_keyboard');
	var chip = holder.attr('data-chip') || '';
	if (!chip) { chip = $('#embedded_device_chip_id').val() || ''; }
	return chip;
}

function embeddedHostEdt() {
	var holder = $('#embedded_keyboard');
	var edt = holder.attr('data-edt') || '';
	if (!edt) { edt = $('#embedded_device_picker').val() || 'microcontroller'; }
	return edt;
}

function embeddedHostRender(data) {
	data = data || {};
	var r = data.report || {};
	var state = $('#embedded_host_state').empty();
	if (!r || !r.kind) {
		state.text('No report yet.');
	}
	else {
		var when = r.at ? new Date(r.at).toLocaleString() : '';
		var line = $('<div>');
		line.append($('<b>').text(String(r.kind || 'heartbeat')));
		line.append(document.createTextNode(' - ' + when + (data.online ? ' - house link up' : ' - no house link')));
		state.empty().append(line);
		var rows = [
			['Boot id', r.boot_id],
			['Host', r.host],
			['Uptime (s)', r.uptime_s],
			['Load 1m', r.load1],
			['Memory available / total (MB)', (r.mem_avail_mb !== undefined ? r.mem_avail_mb : '') + ' / ' + (r.mem_total_mb !== undefined ? r.mem_total_mb : '')],
			['Root disk free (MB) / used', (r.root_free_mb !== undefined ? r.root_free_mb : '') + ' / ' + (r.root_use_pct !== undefined ? r.root_use_pct + '%' : '')],
			['OS', r.os],
			['Kernel', r.kernel],
			['Failed units', (r.failed || []).join(', ')],
			['Marker', r.marker],
			['Note', r.note]
		];
		for (var i = 0; i < rows.length; i++) {
			if (rows[i][1] === undefined || rows[i][1] === null || rows[i][1] === '') { continue; }
			var row = $('<div>');
			row.append($('<b>').text(rows[i][0] + ': '));
			row.append(document.createTextNode(String(rows[i][1])));
			state.append(row);
		}
	}
	var hist = data.rows || [];
	var log = $('#embedded_host_log').empty();
	if (!hist.length) { return; }
	for (var j = hist.length - 1; j >= 0 && j >= hist.length - 10; j--) {
		var h = hist[j] || {};
		var whenh = h.at ? new Date(h.at).toLocaleTimeString() : '';
		log.append($('<div>').text(whenh + '  ' + (h.kind || '?') + (h.result ? ' - ' + h.result : '')));
	}
}

function embeddedHostLoad() {
	var chip = embeddedHostChip();
	if (!chip) {
		$('#embedded_host_state').text('Choose a device first.');
		return;
	}
	$.ajax({
		url: '/manager/embedded/host_report',
		type: 'GET',
		dataType: 'json',
		data: { chip_id: chip, edt: embeddedHostEdt() }
	}).done(function(data) {
		embeddedHostRender(data);
	}).fail(function() {
		$('#embedded_host_state').text('The house did not answer.');
	});
}

function embeddedHostRequest() {
	var chip = embeddedHostChip();
	if (!chip || embeddedHostBusy) { return; }
	embeddedHostBusy = true;
	$.ajax({
		url: '/manager/embedded/host_report',
		type: 'POST',
		dataType: 'json',
		data: { chip_id: chip, edt: embeddedHostEdt(), timestamp: Date.now() }
	}).done(function(data) {
		if (data && data.ok === 0) {
			$('#embedded_host_log').prepend($('<div>').text(String(data.error || 'request refused')));
		}
		else {
			$('#embedded_host_log').prepend($('<div>').text('Report requested'));
		}
	}).fail(function() {
		$('#embedded_host_state').text('The house did not answer.');
	}).always(function() {
		embeddedHostBusy = false;
	});
}

$(document).on('click', '#embedded_host_refresh', function() { embeddedHostLoad(); });
$(document).on('click', '#embedded_host_request', function() { embeddedHostRequest(); });
$(document).on('click', '#embedded .embedded_pill[data-pill="keyboard"]', function() { embeddedHostLoad(); });
$(document).ready(function() { embeddedHostLoad(); });

/* Appointments for Health. The server decides what this screen may see: every
   upcoming appointment, with private ones included only while the private grant
   is live. This file lists them, lets the person place one on a body part, and
   draws a dashed ring where an appointment sits. Nothing here asks for a row the
   server did not send. */

var healthAppointments = [];
var healthAppointmentZones = {};
var healthPrivateOpen = false;
var healthAssignUuid = '';

function healthAppointmentsInit() {
	var root = $('#health');
	if (!root.length) { return; }
	healthPrivateOpen = (root.attr('data-private-open') || '0') === '1';
	healthAppointments = healthAppointmentsJson('#health_appointments', []);
	healthAppointmentZones = healthAppointmentsJson('#health_appointment_zones', {});
	if (!$.isArray(healthAppointments)) { healthAppointments = []; }
	if (!healthAppointmentZones || typeof healthAppointmentZones !== 'object' || $.isArray(healthAppointmentZones)) {
		healthAppointmentZones = {};
	}
	healthAssignUuid = '';
	healthAppointmentsMarkers();
	healthRenderAppointments();
}

function healthAppointmentsShow() {
	healthRenderAppointments();
	if (typeof healthDrawFigure === 'function') { healthDrawFigure(); }
}

function healthAppointmentsJson(selector, fallback) {
	var el = $(selector);
	if (!el.length) { return fallback; }
	var raw = el.text();
	if (!raw) { return fallback; }
	try {
		var value = JSON.parse(raw);
		return (value === null || value === undefined) ? fallback : value;
	} catch (e) { return fallback; }
}

function healthAppointmentZone(uuid) {
	if (healthAppointmentZones[uuid]) { return healthAppointmentZones[uuid]; }
	for (var i = 0; i < healthAppointments.length; i++) {
		var a = healthAppointments[i] || {};
		if (a.uuid === uuid && a.zone) { return a.zone; }
	}
	return '';
}

function healthAppointmentsMarkers() {
	var out = [];
	for (var i = 0; i < healthAppointments.length; i++) {
		var a = healthAppointments[i] || {};
		var zone = healthAppointmentZone(a.uuid);
		if (zone) { out.push({ zone: zone, uuid: a.uuid }); }
	}
	healthAppointmentMarkers = out;
}

function healthAppointmentDate(ts) {
	var ms = parseInt(ts, 10);
	if (!isFinite(ms) || ms <= 0) { return ''; }
	var d = new Date(ms);
	return d.toLocaleDateString() + ' ' + d.toLocaleTimeString();
}

function healthAppointmentsTruncate(text, max) {
	text = (text === undefined || text === null) ? '' : String(text);
	if (text.length <= max) { return text; }
	return text.slice(0, max - 1).replace(/\s+$/, '') + '\u2026';
}

function healthRenderAppointments() {
	var list = $('#health_appointments_list');
	if (!list.length) { return; }
	list.empty();
	if (!healthAppointments.length) {
		list.append($('<div class="health_note"></div>').text(healthT(
			'No appointments in the next ninety days.')));
	} else {
		for (var i = 0; i < healthAppointments.length; i++) {
			var row = healthAppointments[i] || {};
			var zone = healthAppointmentZone(row.uuid);
			var line = $('<div class="health_row"></div>');
			if (healthAssignUuid && healthAssignUuid === row.uuid) { line.addClass('health_row_on'); }
			var when = healthAppointmentDate(row.timestamp);
			if (when) { line.append($('<span class="health_time"></span>').text(when)); }
			line.append($('<span class="health_label"></span>').text(row.title || row.app || ''));
			if (row.private) {
				line.append($('<span class="health_zone_tag"></span>').text(healthT('Private')));
			}
			if (zone) {
				line.append($('<span class="health_zone_tag"></span>').text(healthZoneLabel(zone)));
			}
			var place = $('<button type="button" class="health_place"></button>')
				.attr('data-uuid', row.uuid)
				.text(healthT(zone ? 'Move' : 'Place'));
			if (healthAssignUuid === row.uuid) { place.addClass('health_place_on'); }
			line.append(place);
			if (zone) {
				line.append($('<button type="button" class="health_place health_place_on" aria-label="Clear placement"></button>')
					.attr('data-clear', row.uuid).text('\u00d7'));
			}
			list.append(line);
			var note = healthAppointmentsTruncate(row.notes, 140);
			if (note) { list.append($('<div class="health_note"></div>').text(note)); }
		}
	}
	var hint = $('#health_assign_hint');
	if (hint.length) {
		hint.text(healthAssignUuid
			? healthT('Tap a body part to place the appointment.')
			: healthT('Press Place on an appointment, then tap a body part.'));
	}
}

function healthPostAppearance(data) {
	var payload = $.extend({
		unlock: $('#health').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	}, data);
	$.post('/manager/wellness/appearance', payload, function(r) {
		if (!r || !r.ok) { return; }
		if (r.zones) { healthAppointmentZones = r.zones; }
		healthAssignUuid = '';
		healthAppointmentsMarkers();
		healthRenderAppointments();
		if (typeof healthDrawFigure === 'function') { healthDrawFigure(); }
	}, 'json');
}

// Selecting an appointment arms the next body tap; Clear drops its placement.
$(document).on('click', '#health_appointments [data-uuid]', function() {
	var uuid = $(this).attr('data-uuid') || '';
	healthAssignUuid = (healthAssignUuid === uuid) ? '' : uuid;
	healthRenderAppointments();
	if (healthAssignUuid) { $('#health_zone_hint').text(healthT('Tap a body part to place the appointment.')); }
});

$(document).on('click', '#health_appointments [data-clear]', function() {
	healthAssignUuid = '';
	healthPostAppearance({ kind: 'zone', uuid: $(this).attr('data-clear') || '', zone: '' });
});

// The main script's zone handler only acts on Designate, so this one places an
// appointment when the Appointments pill has one armed.
$(document).on('click', '#health .health_hit', function() {
	if (healthPill !== 'appointments' || !healthAssignUuid) { return; }
	var zone = $(this).attr('data-zone') || '';
	if (!zone) { return; }
	healthPostAppearance({ kind: 'zone', uuid: healthAssignUuid, zone: zone });
});

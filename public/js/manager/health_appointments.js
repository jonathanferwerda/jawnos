/* Appointments for Health. The server decides what this screen may see: every
   upcoming appointment, with private ones included only while the private grant
   is live. This file lists them, lets the person place one on a body part, and
   draws a dashed ring where an appointment sits. Nothing here asks for a row the
   server did not send. */

var healthAppointments = [];
var healthAppointmentZones = {};
var healthPrivateOpen = false;

function healthAppointmentsInit(win) {
	var w = healthWind(win);
	var root = healthSelect(w, '#health');
	if (!root.length) { return; }
	healthPrivateOpen = (root.attr('data-private-open') || '0') === '1';
	healthAppointments = healthAppointmentsJson(w, '#health_appointments', []);
	healthAppointmentZones = healthAppointmentsJson(w, '#health_appointment_zones', {});
	if (!$.isArray(healthAppointments)) { healthAppointments = []; }
	if (!healthAppointmentZones || typeof healthAppointmentZones !== 'object' || $.isArray(healthAppointmentZones)) {
		healthAppointmentZones = {};
	}
	var st = healthState(w);
	if (st) { st.healthAssignUuid = ''; }
	healthAppointmentsMarkers();
	healthRenderAppointments(w);
}

function healthAppointmentsShow(win) {
	healthRenderAppointments(win);
	if (typeof healthDrawFigure === 'function') { healthDrawFigure(win); }
}

function healthAppointmentsJson(win, selector, fallback) {
	var el = healthSelect(win, selector);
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
	var seen = {};
	for (var i = 0; i < healthAppointments.length; i++) {
		var a = healthAppointments[i] || {};
		var zone = healthAppointmentZone(a.uuid);
		if (zone && !seen[a.uuid]) { seen[a.uuid] = 1; out.push({ zone: zone, uuid: a.uuid }); }
	}
	// A placement the Up list does not hold (an older appointment found by the
	// Designate search) still belongs on the body.
	$.each(healthAppointmentZones || {}, function(uuid, zone) {
		if (!zone || seen[uuid]) { return; }
		seen[uuid] = 1;
		out.push({ zone: zone, uuid: uuid });
	});
	healthAppointmentMarkers = out;
}

function healthAppointmentDate(ts) {
	var ms = parseInt(ts, 10);
	if (!isFinite(ms) || ms <= 0) { return ''; }
	var d = new Date(ms);
	return d.toLocaleDateString() + ' ' + d.toLocaleTimeString();
}

// The length a record carries, as words a person reads (20 min, 1h 30m).
function healthAppointmentDuration(value) {
	var ms = Math.abs(parseInt(value, 10));
	if (!isFinite(ms) || ms <= 0) { return ''; }
	var mins = Math.round(ms / 60000);
	if (mins < 1) { return '<1m'; }
	if (mins < 60) { return mins + 'm'; }
	var hours = Math.floor(mins / 60);
	var rest = mins % 60;
	return rest ? (hours + 'h ' + rest + 'm') : (hours + 'h');
}

function healthAppointmentsTruncate(text, max) {
	text = (text === undefined || text === null) ? '' : String(text);
	if (text.length <= max) { return text; }
	return text.slice(0, max - 1).replace(/\s+$/, '') + '\u2026';
}

function healthRenderAppointments(win) {
	if (win === undefined || win === null) {
		var all = $('.wind[app="health"]');
		if (all.length > 1) { all.each(function() { healthRenderAppointments(this); }); return; }
		win = healthWindowFor();
	}
	var w = healthWind(win);
	var list = healthSelect(w, '#health_appointments_list');
	if (!list.length) { return; }
	var st = healthState(w) || healthScratchState();
	list.empty();
	if (!healthAppointments.length) {
		list.append($('<div class="health_note"></div>').text(healthT(
			'No appointments in the next ninety days.')));
	} else {
		for (var i = 0; i < healthAppointments.length; i++) {
			var row = healthAppointments[i] || {};
			var zone = healthAppointmentZone(row.uuid);
			var line = $('<div class="health_row"></div>');
			if (st.healthAssignUuid && st.healthAssignUuid === row.uuid) { line.addClass('health_row_on'); }
			var when = healthAppointmentDate(row.timestamp);
			if (when) { line.append($('<span class="health_time"></span>').text(when)); }
			var length = healthAppointmentDuration(row.duration);
			if (length) { line.append($('<span class="health_time"></span>').text(length)); }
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
			if (st.healthAssignUuid === row.uuid) { place.addClass('health_place_on'); }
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
	var hint = healthSelect(w, '#health_assign_hint');
	if (hint.length) {
		hint.text(st.healthAssignUuid
			? healthT('Tap a body part to place the appointment.')
			: healthT('Press Place on an appointment, then tap a body part.'));
	}
}

// Placing or clearing goes through the appointment route so the server saves the
// placement and starts or stops that appointment's session.
function healthAppointmentPost(op, uuid, zone, cb, win) {
	var w = healthWindowFor(win);
	var payload = {
		op: op,
		uuid: uuid,
		zone: zone || '',
		unlock: healthSelect(w, '#health').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	};
	$.post('/manager/wellness/appointments', payload, function(r) {
		if (!r || !r.ok) { return; }
		healthAppointmentApplied(r, uuid, zone, w);
		if (typeof cb === 'function') { cb(r); }
	}, 'json');
}

function healthAppointmentApplied(r, uuid, zone, win) {
	healthAppointmentZones = r.zones || {};
	healthAppointmentSetZone(uuid, zone);
	healthAppointmentsMarkers();
	healthRenderAppointments(win);
	if (typeof healthDrawFigure === 'function') { healthDrawFigure(win); }
}

function healthAppointmentSetZone(uuid, zone) {
	for (var i = 0; i < healthAppointments.length; i++) {
		var row = healthAppointments[i] || {};
		if (row.uuid !== uuid) { continue; }
		if (zone) { row.zone = zone; } else { delete row.zone; }
		return;
	}
}

// Selecting an appointment arms the next body tap; Clear drops its placement.
$(document).on('click', '#health_appointments [data-uuid]', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	var uuid = $(this).attr('data-uuid') || '';
	st.healthAssignUuid = (st.healthAssignUuid === uuid) ? '' : uuid;
	healthRenderAppointments(win);
	if (st.healthAssignUuid) { healthSelect(win, '#health_zone_hint').text(healthT('Tap a body part to place the appointment.')); }
});

$(document).on('click', '#health_appointments [data-clear]', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	st.healthAssignUuid = '';
	healthAppointmentPost('unplace', $(this).attr('data-clear') || '', '', null, win);
});

// The main script's zone handler only acts on Designate, so this one places an
// appointment when the Appointments pill has one armed.
$(document).on('click', '#health .health_hit', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	if (st.healthPill !== 'appointments' || !st.healthAssignUuid) { return; }
	var zone = $(this).attr('data-zone') || '';
	if (!zone) { return; }
	healthAppointmentPost('place', st.healthAssignUuid, zone, function() {
		st.healthAssignUuid = '';
		healthRenderAppointments(win);
	}, win);
});

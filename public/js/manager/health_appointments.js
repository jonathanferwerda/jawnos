/* Private appointments for Health. health.js calls healthAppointmentsInit after
   a render and healthAppointmentsShow when the Appointments pill is pressed;
   this file fills both. The server already decided the grant: when
   data-private-open is 0 the JSON list is empty, and this file only repeats the
   "locked" line so the panel is never blank. Nothing here asks the server for
   private rows on its own. */
var healthPrivateAppointments = [];
var healthPrivateOpen = false;

function healthAppointmentsInit() {
	var root = $('#health');
	if (!root.length) { return; }
	healthPrivateOpen = (root.attr('data-private-open') || '0') === '1';
	var el = $('#health_private_appointments');
	var raw = el.length ? el.text() : '[]';
	healthPrivateAppointments = [];
	if (raw) {
		try { healthPrivateAppointments = JSON.parse(raw) || []; } catch (e) { healthPrivateAppointments = []; }
	}
	if (!$.isArray(healthPrivateAppointments)) { healthPrivateAppointments = []; }
	healthRenderAppointments();
}

function healthAppointmentsShow() {
	healthRenderAppointments();
}

function healthAppointmentsDate(ts) {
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
	if (!healthPrivateOpen) {
		list.append($('<div class="health_note"></div>').text(healthT('Private is locked. Open Security and confirm with your fingerprint to see private appointments.')));
		return;
	}
	if (!healthPrivateAppointments.length) {
		list.append($('<div class="health_note"></div>').text(healthT('No private appointments.')));
		return;
	}
	for (var i = 0; i < healthPrivateAppointments.length; i++) {
		var row = healthPrivateAppointments[i] || {};
		var line = $('<div class="health_row"></div>');
		var when = healthAppointmentsDate(row.timestamp);
		if (when) { line.append($('<span class="health_time"></span>').text(when)); }
		line.append($('<span class="health_label"></span>').text(row.title || row.app || ''));
		if (row.zone) {
			line.append($('<span class="health_zone_tag"></span>').text(String(row.zone).replace(/_/g, ' ')));
		}
		list.append(line);
		var note = healthAppointmentsTruncate(row.notes, 140);
		if (note) { list.append($('<div class="health_note"></div>').text(note)); }
	}
}

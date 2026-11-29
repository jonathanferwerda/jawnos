/* Appointment search for the Self app. The Designate pill's box searches every
   app the house knows; a result chosen here owns the next body tap, which places
   it and starts its session. A miss creates the appointment under Self but does
   not start it. The server decides what may be seen: private rows appear only
   while the private grant is open, and every write goes through the appointment
   route rather than the record itself. */

var healthSearchPick = null;
var healthSearchTimer = null;
var healthSearchResults = [];

function healthSearchInit() {
	var input = $('#health_search');
	if (!input.length) { return; }
	if (!$.trim(String(input.val() || ''))) {
		healthSearchResults = [];
		healthSearchPick = null;
	}
	healthSearchRender();
	input.off('.healthSearch');
	input.on('input.healthSearch', function() {
		healthSearchQueue($(this).val());
	});
	input.on('keydown.healthSearch', function(e) {
		if (e.keyCode !== 13 && e.key !== 'Enter') { return; }
		if (healthSearchPick) { e.preventDefault(); return; }
		var title = $.trim(String($(this).val() || ''));
		if (!title || healthSearchResults.length) { return; }
		e.preventDefault();
		healthSearchCreate(title);
	});
}

function healthSearchPayload(data) {
	return $.extend({
		unlock: $('#health').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	}, data);
}

function healthSearchQueue(value) {
	if (healthSearchTimer) { clearTimeout(healthSearchTimer); }
	healthSearchTimer = setTimeout(function() {
		healthSearchTimer = null;
		healthSearchRun(value);
	}, 250);
}

function healthSearchRun(value) {
	var query = $.trim(String(value || ''));
	if (!query) {
		healthSearchResults = [];
		healthSearchRender();
		return;
	}
	$.ajax({
		url: '/manager/wellness/search',
		type: 'GET',
		data: healthSearchPayload({ q: query }),
		success: function(r) {
			if (!r || !r.ok) { return; }
			if ($.trim(String($('#health_search').val() || '')) !== query) { return; }
			healthSearchResults = $.isArray(r.results) ? r.results : [];
			healthSearchRender();
		}
	});
}

function healthSearchAppLabel(app) {
	var words = String(app || '').replace(/_/g, ' ');
	return words.replace(/\b\w/g, function(ch) { return ch.toUpperCase(); });
}

function healthSearchHint(text) {
	var hint = $('#health_search_hint');
	if (hint.length) { hint.text(text); }
}

function healthSearchRender() {
	var box = $('#health_search_results');
	if (!box.length) { return; }
	box.empty();
	for (var i = 0; i < healthSearchResults.length; i++) {
		var row = healthSearchResults[i] || {};
		var button = $('<button type="button" class="health_search_result"></button>');
		if (healthSearchPick && healthSearchPick.uuid === row.uuid) {
			button.addClass('health_search_on');
		}
		button.append($('<span class="health_search_title"></span>').text(row.title || row.notes || ''));
		var app = healthSearchAppLabel(row.app);
		if (app) { button.append($('<span class="health_search_app"></span>').text(app)); }
		var when = healthAppointmentDate(row.timestamp);
		if (when) { button.append($('<span class="health_search_time"></span>').text(when)); }
		if (row.private) {
			button.append($('<span class="health_zone_tag"></span>').text(healthT('Private')));
		}
		button.data('healthSearchResult', row);
		box.append(button);
	}
}

function healthSearchSelect(row, created) {
	healthSearchPick = row;
	healthSearchRender();
	healthSearchHint(created
		? healthT('Appointment created and ready to place. Tap a body part.')
		: healthT('Tap a body part to place the appointment.'));
}

function healthSearchCreate(title) {
	$.post('/manager/wellness/appointments', healthSearchPayload({
		op: 'create',
		title: title
	}), function(r) {
		if (!r || !r.ok || !r.appointment) { return; }
		healthSearchResults.push(r.appointment);
		healthSearchSelect(r.appointment, true);
	}, 'json');
}

function healthSearchSetZone(uuid, zone, source) {
	if (typeof healthAppointments === 'undefined' || !$.isArray(healthAppointments)) { return; }
	for (var i = 0; i < healthAppointments.length; i++) {
		var row = healthAppointments[i] || {};
		if (row.uuid !== uuid) { continue; }
		if (zone) { row.zone = zone; } else { delete row.zone; }
		return;
	}
	// A past appointment found by the search is not in the Up list; keep the
	// placed row beside it so the dashed ring has something to draw.
	if (zone && source) {
		healthAppointments.push({
			uuid: uuid, title: source.title, app: source.app,
			timestamp: source.timestamp, private: source.private ? 1 : 0, zone: zone
		});
	}
}

function healthSearchRedraw() {
	if (typeof healthAppointmentsMarkers === 'function') { healthAppointmentsMarkers(); }
	if (typeof healthRenderAppointments === 'function') { healthRenderAppointments(); }
	if (typeof healthDrawFigure === 'function') { healthDrawFigure(); }
}

function healthSearchForget() {
	healthSearchPick = null;
	if (healthSearchTimer) { clearTimeout(healthSearchTimer); healthSearchTimer = null; }
	$('#health_search').val('');
	healthSearchResults = [];
	healthSearchRender();
}

$(document).on('click', '#health_search_results .health_search_result', function() {
	var row = $(this).data('healthSearchResult');
	if (!row) { return; }
	healthSearchSelect(row, false);
});

// A picked appointment owns the next body tap; health.js steps aside while it is
// set, so this is the only handler that acts.
$(document).on('click', '#health .health_hit', function() {
	if ($('#health_designate').is(':hidden')) { return; }
	if (!healthSearchPick) { return; }
	var zone = $(this).attr('data-zone') || '';
	if (!zone) { return; }
	var pick = healthSearchPick;
	$.post('/manager/wellness/appointments', healthSearchPayload({
		op: 'place',
		uuid: pick.uuid,
		zone: zone
	}), function(r) {
		if (!r || !r.ok) { return; }
		healthAppointmentZones = r.zones || {};
		healthSearchSetZone(pick.uuid, zone, pick);
		healthSearchRedraw();
		healthSearchForget();
		healthSearchHint(healthT('Search every app. Press Enter on a miss to create the appointment.'));
	}, 'json');
});

// Clear and Unplace are the same server op: take the appointment off the body
// and stop the session. The Appointments pill routes its own Clear, so skip it
// here to avoid a second request.
$(document).on('click', '#health [data-clear], #health [data-unplace]', function() {
	var el = $(this);
	if (el.closest('#health_appointments').length) { return; }
	var uuid = el.attr('data-clear') || el.attr('data-unplace') || '';
	if (!uuid) { return; }
	$.post('/manager/wellness/appointments', healthSearchPayload({
		op: 'unplace',
		uuid: uuid
	}), function(r) {
		if (!r || !r.ok) { return; }
		healthAppointmentZones = r.zones || {};
		healthSearchSetZone(uuid, '');
		healthSearchRedraw();
	}, 'json');
});

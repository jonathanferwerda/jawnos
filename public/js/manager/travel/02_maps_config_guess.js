$(document).on('click', '.delete_travel_map', function() {
	var a = $(this);
	var row = a.closest('.travel_maps_row');
	var uuid = row.attr('uuid');
	var app_uuid = row.attr('app_uuid');
	var app = row.attr('app');
	if (a.attr('armed') == 'yes') {
		var obg = a.attr('obg');
		a.css({'background-color': obg });

		$.ajax({
			url: '/manager/travel/delete_map',
			type: 'POST',
			data: { file_uuid: uuid, app_uuid: app_uuid, app: app },
			success: function(response) {
				travelToggle(a);
			}
		});
	}
	else {
		a.attr('armed', 'yes');
		var bgcolor = a.css('background-color');
		a.attr('obg', bgcolor);
		a.css({'background-color': 'red' });
		setTimeout(function() {
			a.css({'background-color': bgcolor });
			a.attr('armed', 'no');
		},2000);
	}
});

// The provider and its custom URL are person settings, shared by every window;
// the picker and the map it drives belong to the window that was pressed.
$(document).on('change', '.travel_provider', function() {
	var w = travelWind(this);
	var st = travelState(w);
	var value = $(this).val();
	settingSetter({ 'app': 'travel', 'setting': 'map_provider', 'value': value });
	travelProviderFields(w);
	if (st && st.map) { st.map.setProvider(value, travelPick(w, '#travel_custom_url').val(), travelProviderKeys(w)); }
});

$(document).on('change', '#travel_custom_url', function() {
	var w = travelWind(this);
	var st = travelState(w);
	var value = $(this).val();
	settingSetter({ 'app': 'travel', 'setting': 'map_custom_url', 'value': value });
	travelProviderFields(w);
	if (st && st.map) { st.map.setProvider(travelPick(w, '.travel_provider').val() || 'none', value, travelProviderKeys(w)); }
});

$(document).on('click', '#travel_config_toggle', function() {
	var w = travelWind(this);
	var tc = travelPick(w, '#travel_config');
	var status = tc.attr('status');
	if (status == 'visible') {
		status = 'hidden';
		tc.hide();
	} else {
		status = 'visible';
		// the toolbar is a flex row; .show() would restore the default block display
		tc.css('display', 'flex');
	}
	tc.attr('status', status);
	settingSetter({ 'app': 'travel', 'setting': 'config_visible', 'value': status });
});

$(document).on('click', '.travel_now', function() {
	var w = travelWind(this);
	settingDeleter({ 'app': 'travel', 'setting': 'start_time' });
	settingDeleter({ 'app': 'travel', 'setting': 'end_time' });
	// the age beside each field is the field's own setting name with _ago on it
	settingDeleter({ 'app': 'travel', 'setting': 'start_time_ago' });
	settingDeleter({ 'app': 'travel', 'setting': 'end_time_ago' });
	settingDeleter({ 'app': 'travel', 'setting': 'appt' });
	var settings = {
		start_time: null,
		end_time: null,
		start_time_ago: null,
		end_time_ago: null,
		appt: null
	};
	var timestamp = Date.now();
	travelViewer({ timestamp: timestamp, settings: settings }, w);
});

// The hat is a toggle: with it on, the map asks the server to guess the empty
// ground in what you are looking at (the Plat models draw it, and every measured
// map is drawn over it, so it only shows where nothing is known); with it off,
// the blanks stay blank. A pause in the pan does the asking, and the guess lands
// framed where it lies. The busy flag, the last ask and its timer belong to the
// window whose map asked.

// The status line is the guess's handle: it names the newest guess, and tapping
// it arms (turns red, as the trash buttons do) - a second tap drops that guess.
// A guess is a kept picture rather than a map in the picker, so this is the way
// a bad one goes; panning after it leaves the gap blank for a fresh guess.
function travelGuessStatus(text, uuid, win) {
	var w = travelWindowBind(win);
	var status = travelPick(w, '#travel_guess_status');
	status.text(text || '');
	if (uuid) {
		status.attr('guess_uuid', uuid).addClass('hover').attr('hint', 'Last guess — tap twice to delete it');
	}
	else {
		status.removeAttr('guess_uuid').removeClass('hover').removeAttr('hint');
	}
}

$(document).on('click', '#travel_guess_status', function() {
	var w = travelWind(this);
	var t = $(this);
	var uuid = t.attr('guess_uuid');
	if (!uuid) { return; }
	if (t.attr('armed') == 'yes') {
		t.attr('armed', 'no').css('color', '');
		$.ajax({
			url: '/manager/travel/delete_map',
			type: 'POST',
			data: { file_uuid: uuid, app_uuid: '', app: 'travel' },
			success: function() {
				travelGuessStatus('', undefined, w);
				travelViewer({ timestamp: Date.now() }, w);
			}
		});
	}
	else {
		t.attr('armed', 'yes').css('color', '#c62828');
		var was = t.text();
		t.text('tap again to delete this guess');
		setTimeout(function() {
			if (t.attr('armed') == 'yes') { t.attr('armed', 'no').css('color', '').text(was); }
		}, 2000);
	}
});

$(document).on('click', '#travel_guess_gap', function() {
	var w = travelWind(this);
	var t = $(this);
	var status = (t.attr('status') == 'enabled') ? 'disabled' : 'enabled';
	t.attr('status', status);
	t.css(status == 'enabled' ? { 'background-color': '#2e7d32', 'border-radius': '6px' } : { 'background-color': '', 'border-radius': '' });
	settingSetter({ 'app': 'travel', 'setting': 'guess_enabled', 'value': status });
	if (status == 'enabled') { travelGuessCheck('yes', w); }
	else {
		travelGuessStatus('', undefined, w);
		travelViewer({ timestamp: Date.now() }, w);
	}
});

function travelGuessCheck(force, win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (!st || !st.map || !window.jawnosMap) { return; }
	if (travelPick(w, '#travel_guess_gap').attr('status') != 'enabled') { return; }
	if (st.guessBusy) { return; }
	var now = Date.now();
	if (!force && (now - st.guessAt) < 20000) { return; }
	var b = st.map.viewBounds();
	if (!b || !isFinite(b.nw.lat) || !isFinite(b.se.lat)) { return; }
	st.guessBusy = 1;
	st.guessAt = now;
	travelGuessStatus('looking for empty ground…', undefined, w);
	$.ajax({
		url: '/manager/travel/guess_gap',
		type: 'POST',
		data: { minLat: b.se.lat, maxLat: b.nw.lat, minLon: b.nw.lon, maxLon: b.se.lon, timestamp: now },
		success: function(response) {
			st.guessBusy = 0;
			if (response && response['error']) { travelGuessStatus(response['error'], undefined, w); return; }
			if (response && response['covered']) { travelGuessStatus('all of this view is mapped', undefined, w); return; }
			travelGuessStatus('guessed ' + response['name'], response['uuid'], w);
			st.pendingMap = response['uuid'];
			travelViewer({ timestamp: Date.now() }, w);
		},
		error: function() {
			st.guessBusy = 0;
			travelGuessStatus('the guess could not be made - see Configure, Plat', undefined, w);
		}
	});
}

$(document).on('change', '#travel_search', function() {
	var search = $(this).val();
	settingSetter({'app':'travel','setting':'search', 'value': search });
});

$(document).on('click', '.site_type_manual_changer_toggle', function() {
	if ($('.start_menu_main_display').is(':visible') && $('.site_type_manual_changer_options').length > 0) {
		console.log('showing');
		$('.start_menu_main_display').hide();
		$('.site_type_manual_changer_options').show();
	}
	else {
		console.log('hiding');
		$('.start_menu_main_display').show();
		$('.site_type_manual_changer_options').hide();
	}
});

$(document).on('click', '.site_type_manual_changer', function() {
	var site = $(this).attr('site');
	console.log(site);
	$.ajax({
		url: '/manager/configure/site_type/manual_change',
		type: 'POST',
		data: {
			site: site
		},
		success: function(response) {
			console.log(response);
			startMenuToggle({ source: 'updated' });
		}
	});
});

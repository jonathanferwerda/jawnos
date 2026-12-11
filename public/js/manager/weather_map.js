// ---- the location map -------------------------------------------------------
// Add opens the same canvas map Travel uses, with its provider and measured
// maps. A tap drops the flag; Save stores the coordinate on the Weather app's
// location list, and Cancel returns to the view that was open. The map object
// and the dropped flag belong to the window (see the slot in weather.js); the
// saved location records stay shared.

$(document).on('click', '#weather_location_add', function() {
	weatherPickerOpen(this);
});
$(document).on('click', '#weather_map_cancel', function() {
	weatherPickerClose(this);
});
$(document).on('click', '#weather_map_save', function() {
	weatherPickerSave(this);
});

function weatherPickerOpen(el) {
	var $w = weatherWind(el);
	var st = weatherState($w);
	if (!$w.length || !st) { return; }
	if (typeof weatherSourcesClose === 'function') { weatherSourcesClose($w); }
	if (!window.jawnosMap) {
		$w.find('#weather_status').text(jawnosT('The map is unavailable.'));
		return;
	}
	st.weatherPickerPicked = null;
	$w.find('#weather_map_name').val('');
	$w.find('#weather_map_anchor').prop('checked', false);
	$w.find('#weather_map_save').prop('disabled', true);
	$w.find('#weather_map_status').text('');
	$w.find('#weather').addClass('weather_choosing');
	$w.find('#weather_map_view').addClass('open');
	var start = weatherPickerStart($w);
	setTimeout(function() { weatherPickerBuild($w, start); }, 30);
}

function weatherPickerStart($w) {
	var st = weatherState($w) || {};
	var $option = $w.find('#weather_device option:selected');
	var lat = parseFloat($option.attr('data-lat'));
	var lon = parseFloat($option.attr('data-lon'));
	if (isFinite(lat) && isFinite(lon)) { return { lat: lat, lon: lon }; }
	if (st.weatherLastLocation && st.weatherLastLocation.lat !== undefined && st.weatherLastLocation.lon !== undefined) {
		return { lat: Number(st.weatherLastLocation.lat), lon: Number(st.weatherLastLocation.lon) };
	}
	return { lat: 43.0, lon: -81.94 };
}

function weatherPickerBuild($w, start) {
	var st = weatherState($w);
	if (!st) { return; }
	// The template repeats `#weather_map_canvas` in every Weather window; the
	// scoping class keeps the lookup inside this one, and the engine is handed
	// a temporary unique id because it resolves the canvas by its id.
	var $canvas = $w.find('#weather_map_canvas, .weather_map_canvas').first();
	var canvas = $canvas[0];
	if (!canvas) { return; }
	$canvas.addClass('weather_map_canvas');
	if (!st.weatherPickerMap || st.weatherPickerMap.canvas !== canvas) {
		var map_id = 'weather_map_canvas_' + String(st.id || 'win').replace(/[^A-Za-z0-9_]/g, '_');
		var keep_id = canvas.id;
		canvas.id = map_id;
		st.weatherPickerMap = window.jawnosMap.create(map_id, {
			lat: start.lat,
			lon: start.lon,
			z: 12,
			width: function() { return $canvas.parent().width() || 640; },
			height: function() {
				var h = $w.find('#weather_map_view').height() || 0;
				return Math.max(300, Math.round((h || $(window).height() * 0.55) - 90));
			}
		});
		canvas.id = keep_id;
		st.weatherPickerMap.onMapClick(function(lat, lon) {
			st.weatherPickerPicked = { lat: lat, lon: lon };
			$w.find('#weather_map_save').prop('disabled', false);
			st.weatherPickerMap.draw();
		});
		st.weatherPickerMap.onDraw(function() { weatherPickerFlag(st); });
	}
	$.ajax({
		url: '/manager/travel/continent',
		type: 'GET',
		dataType: 'json',
		success: function(response) {
			response = response || {};
			st.weatherPickerMap.setProvider(response.provider || 'none', response.custom_url || '', response.keys || {});
			st.weatherPickerMap.setMaps(response.maps || []);
			st.weatherPickerMap.focusOn(start.lat, start.lon, 0.05);
			st.weatherPickerMap.draw();
		},
		error: function() {
			st.weatherPickerMap.setProvider('none', '', {});
			st.weatherPickerMap.focusOn(start.lat, start.lon, 0.05);
			st.weatherPickerMap.draw();
		}
	});
}

function weatherPickerFlag(st) {
	st = st || weatherState();
	if (!st || !st.weatherPickerPicked || !st.weatherPickerMap || !st.weatherPickerMap.canvas) { return; }
	var map = st.weatherPickerMap;
	var picked = st.weatherPickerPicked;
	var ctx = map.canvas.getContext('2d');
	var s = map.project(picked.lat, picked.lon);
	ctx.save();
	ctx.strokeStyle = '#c0392b';
	ctx.lineWidth = 2;
	ctx.beginPath();
	ctx.moveTo(s[0], s[1]);
	ctx.lineTo(s[0], s[1] - 30);
	ctx.stroke();
	ctx.beginPath();
	ctx.moveTo(s[0], s[1] - 30);
	ctx.lineTo(s[0] + 18, s[1] - 23);
	ctx.lineTo(s[0], s[1] - 16);
	ctx.closePath();
	ctx.fillStyle = '#c0392b';
	ctx.fill();
	ctx.beginPath();
	ctx.arc(s[0], s[1], 3, 0, Math.PI * 2);
	ctx.fill();
	ctx.restore();
}

function weatherPickerClose(el) {
	var $w = weatherWind(el);
	var st = weatherState($w);
	$w.find('#weather').removeClass('weather_choosing');
	$w.find('#weather_map_view').removeClass('open');
	$w.find('#weather_map_status').text('');
	if (st) { st.weatherPickerPicked = null; }
}

function weatherPickerSave(el) {
	var $w = weatherWind(el);
	var st = weatherState($w);
	var button = $w.find('#weather_map_save');
	if (!st || !st.weatherPickerPicked || button.prop('disabled')) { return; }
	button.prop('disabled', true);
	$w.find('#weather_map_status').text(jawnosT('Saving…'));
	$.ajax({
		url: '/manager/weather/location',
		type: 'POST',
		data: {
			name: $.trim($w.find('#weather_map_name').val() || ''),
			lat: st.weatherPickerPicked.lat,
			lon: st.weatherPickerPicked.lon,
			anchor: $w.find('#weather_map_anchor').prop('checked') ? 1 : '',
			timestamp: Date.now()
		},
		dataType: 'json',
		success: function(response) {
			if (!response || response.error) {
				$w.find('#weather_map_status').text((response && response.error) || jawnosT('The location was not saved.'));
				button.prop('disabled', false);
				return;
			}
			weatherLocationOptions($w, response.locations || [], response.labels || {});
			weatherPickerClose($w);
			$w.find('#weather_status').text(jawnosT('Location saved.'));
		},
		error: function() {
			$w.find('#weather_map_status').text(jawnosT('The location was not saved.'));
			button.prop('disabled', false);
		}
	});
}

function weatherLocationOptions($w, locations, labels) {
	labels = labels || {};
	var select = $w.find('#weather_device');
	var current = select.val();
	var home = select.find('option[data-home="1"]').val() || '';
	// The home plate has its own entry above this group; listing it here too
	// would show the same place twice.
	locations = $.grep(locations || [], function(loc) {
		return home === '' || ('loc:' + ((loc || {}).uuid || '')) !== home;
	});
	var group = select.find('optgroup[data-weather-locations="1"]');
	if (!locations.length) {
		group.remove();
		if (current) { select.val(current); }
		return;
	}
	if (!group.length) {
		group = $('<optgroup>').attr('label', jawnosT('Saved locations')).attr('data-weather-locations', '1').appendTo(select);
	}
	group.empty();
	for (var i = 0; i < locations.length; i++) {
		var loc = locations[i] || {};
		group.append($('<option>')
			.val('loc:' + (loc.uuid || ''))
			.attr('data-lat', loc.lat)
			.attr('data-lon', loc.lon)
			.attr('data-anchor', loc.anchor ? 1 : 0)
			.text(labels[loc.uuid] || loc.name || ''));
	}
	if (current) { select.val(current); }
	if (typeof weatherDeleteState === 'function') { weatherDeleteState($w); }
}

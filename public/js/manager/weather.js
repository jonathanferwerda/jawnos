// The Weather app: the page is a shell; this asks the manager for one
// coordinate. The coordinate is the selected house device's latest real GPS
// fix, or the browser's own location when the person asks for it. Nothing here
// writes a location record.

$(document).on('click', '#weather_toggle', function() {
	weatherMaker();
});

// One Weather window, one view slot. Every entry point resolves its `.wind`
// and keeps the window's own view/poll state here, keyed by that window id;
// the first window's slot starts with the defaults the old globals had, so a
// single window behaves exactly as before. The server's readings, the saved
// places and the person's settings stay shared: this keys the view, not a
// second copy of the record.
var weatherWindows = {};
var weatherWindowCurrent = '';

function weatherNewState() {
	return {
		id: '',
		bound: false,
		weatherLastLocation: null,
		weatherHistoryData: null,
		weatherAccuracyData: null,
		weatherHistoryLoaded: false,
		weatherAccuracyLoaded: false,
		weatherLoading: false,
		weatherRenderedKey: '',
		weatherAlertOpen: {},
		weatherSpaceAt: 0,
		weatherHistoryPrecipSeq: 0,
		weatherAutomationLoaded: false,
		weatherAutomationData: null,
		weatherAutomationView: '',
		weatherMeasurementData: null,
		weatherSourcesData: null,
		weatherSourcesKeyCleared: false,
		weatherPickerMap: null,
		weatherPickerPicked: null,
		radar: null
	};
}

// Resolve the `.wind` a call belongs to: the element (or its nearest `.wind`),
// a window id, the window last resolved, else the last Weather window on the
// page. It never falls back to a bare `#weather`, because two windows repeat
// that inner id on purpose.
function weatherWind(el) {
	var $w = $();
	if (el && el.jquery) { $w = el; }
	else if (el && el.nodeType) { $w = $(el); }
	else if (typeof el === 'string' && el) {
		$w = /^\d+$/.test(el) ? $('#window_' + el) : $('#' + el);
	}
	if ($w.length) {
		if ($w.hasClass('wind')) { return $w.first(); }
		var owner = $w.closest('.wind');
		if (owner.length) { return owner.first(); }
	}
	if (weatherWindowCurrent) {
		var $c = $('#' + weatherWindowCurrent);
		if ($c.length) { return $c; }
	}
	return $('.wind[app="weather"]').last();
}

function weatherWindow(el) {
	var $w = weatherWind(el);
	var id = $w.length ? String($w.attr('id') || '') : '';
	if (!id) { return { id: '', win: $w, state: null }; }
	if (!weatherWindows[id]) {
		weatherWindows[id] = weatherNewState();
		weatherWindows[id].id = id;
	}
	weatherWindowCurrent = id;
	return { id: id, win: $w, state: weatherWindows[id] };
}

// The slot for the window an element or argument belongs to.
function weatherState(el) {
	var w = weatherWindow(el);
	return w.state;
}

$(document).on('click', '.weather_tab', function() {
	weatherShowTab($(this).attr('data-tab'), this);
});
$(document).on('change', '#weather_history_source, #weather_history_range', function() {
	weatherHistoryLoad(false, this);
});
$(document).on('click', '#weather_history_backfill', function() {
	weatherHistoryBackfill(this);
});
$(document).on('change', '#weather_accuracy_source, #weather_accuracy_range', function() {
	weatherAccuracyLoad(true, this);
});
$(document).on('change', '#weather_accuracy_lead', function() {
	var st = weatherState(this);
	if (st && st.weatherAccuracyData) { weatherAccuracyDetailRender(st.weatherAccuracyData, this); }
});
// The statement body is an accordion: the title toggles it, and its open
// state survives a refresh of the same alert.
$(document).on('click', '.weather_alert_toggle', function() {
	weatherAlertToggle(this);
});

function weatherMaker(timestamp) {
	if (!timestamp) { timestamp = Date.now(); }
	$.ajax({
		url: '/manager/weather',
		type: 'GET',
		data: { window_maker: 'yes', timestamp: timestamp },
		success: function(response) {
			if (!response) { return; }
			windowMaker(response);
			// window_maker names the window `window_<timestamp>`; resolve that id
			// so a restore renders into the window it was handed, not the last one.
			var $win = $('#window_' + timestamp);
			if (!$win.length) { $win = $('.wind[app="weather"]').last(); }
			weatherBind($win);
			weatherLoad(undefined, $win);
		}
	});
}

function weatherBind(el) {
	if (el === undefined) {
		// A background re-render asks with no element: bind every window that is
		// not bound yet and leave the ready ones alone.
		$('.wind[app="weather"]').each(function() { weatherBind(this); });
		return;
	}
	var w = weatherWindow(el);
	var $w = w.win, st = w.state;
	if (!$w.length || !st || st.bound) { return; }
	st.bound = true;
	weatherDeleteState($w);
	$w.on('change', '#weather_device', function() {
		$w.find('#weather_lat').val('');
		$w.find('#weather_lon').val('');
		$w.find('#weather_source').val('');
		st.weatherAlertOpen = {};
		st.weatherHistoryLoaded = false;
		st.weatherAccuracyLoaded = false;
		weatherDeleteState($w);
		// The Automations tab is scoped to this picker: a new place has its own
		// list, so reload rather than keep the previous place's rules on screen.
		if (typeof weatherAutomationLoad === 'function' && st.weatherAutomationLoaded) { weatherAutomationLoad(undefined, $w); }
		weatherLoad(true, $w);
	});
	$w.on('click', '#weather_location_delete', function() {
		weatherLocationDelete($w.find('#weather_device').val(), this, '#weather_status', $w);
	});
	$w.on('click', '#weather_location_anchor', function() {
		weatherLocationAnchor($w.find('#weather_device').val(), this, '#weather_status', $w);
	});
	$w.on('click', '#weather_refresh', function() { weatherLoad(true, $w); });
	$w.on('click', '#weather_browser', function() { weatherBrowser($w); });
	$w.on('click', '#weather_check_here', function() { weatherCheckHere($w); });
	$w.on('click', '#weather_daily .weather_day_toggle', function() { weatherDayToggle(this); });
	$w.on('keydown', '#weather_daily .weather_day_toggle', function(e) {
		if (e.key === 'Enter' || e.key === ' ' || e.key === 'Spacebar') {
			e.preventDefault();
			weatherDayToggle(this);
		}
	});
}

// Delete a saved place, twice: the first press asks, the second removes it. A
// rule that named it keeps the key, and the Automations tab calls it a deleted
// place rather than quietly widening to anywhere.
function weatherLocationDeleteConfirm(button, action) {
	var $b = $(button);
	if ($b.data('weather_delete_confirm')) {
		clearTimeout($b.data('weather_delete_timer'));
		$b.removeData('weather_delete_confirm').text(jawnosT('Delete'));
		action();
		return;
	}
	$b.data('weather_delete_confirm', 1).text(jawnosT('Delete?'));
	$b.data('weather_delete_timer', setTimeout(function() {
		$b.removeData('weather_delete_confirm').text(jawnosT('Delete'));
	}, 5000));
}

function weatherLocationDelete(uuid, button, statusSelector, el) {
	var $w = weatherWind(el || button);
	uuid = uuid || '';
	statusSelector = statusSelector || '#weather_status';
	if (uuid.indexOf('loc:') !== 0) {
		$w.find(statusSelector).text(jawnosT('Choose a saved place to delete.'));
		return;
	}
	weatherLocationDeleteConfirm(button, function() {
		$.ajax({
			url: '/manager/weather/location/delete',
			type: 'POST',
			data: { uuid: uuid.slice(4) },
			dataType: 'json',
			success: function(response) {
				if (!response || response.error) {
					$w.find(statusSelector).text((response && response.error) || jawnosT('The location was not deleted.'));
					return;
				}
				if (typeof weatherLocationOptions === 'function') {
					weatherLocationOptions($w, response.locations || [], response.labels || {});
				}
				// The home plate's entry sits above the Places group; deleting the
				// place it names must take that entry too, or the picker keeps a
				// value the route can no longer resolve.
				var $home = $w.find('#weather_device option[data-home="1"]');
				if ($home.length && $home.val() === uuid) { $home.remove(); }
				if (typeof weatherAutomationLoad === 'function' && $w.find('#weather_automation_list').length) {
					weatherAutomationLoad(undefined, $w);
				}
				if (!($w.find('#weather_device').val() || '')) {
					$w.find('#weather_device option').first().prop('selected', true);
					weatherLoad(true, $w);
				}
				weatherDeleteState($w);
				var n = response.deleted_readings || 0;
				$w.find(statusSelector).text(n
					? jawnosT('Location and its readings deleted.')
					: jawnosT('Location deleted.'));
			},
			error: function() {
				$w.find(statusSelector).text(jawnosT('The location was not deleted.'));
			}
		});
	});
}

// Anchor keeps the place recording after the phone leaves. It is a fact on the
// place record, so the scheduled pass reads it even when no device is there.
function weatherLocationAnchor(uuid, button, statusSelector, el) {
	var $w = weatherWind(el || button);
	uuid = uuid || '';
	statusSelector = statusSelector || '#weather_status';
	if (uuid.indexOf('loc:') !== 0) {
		$w.find(statusSelector).text(jawnosT('Choose a place to anchor.'));
		return;
	}
	var $opt = $w.find('#weather_device option:selected');
	var anchor = $opt.attr('data-anchor') === '1' ? 0 : 1;
	$.ajax({
		url: '/manager/weather/location/anchor',
		type: 'POST',
		data: { uuid: uuid.slice(4), anchor: anchor },
		dataType: 'json',
		success: function(response) {
			if (!response || response.error) {
				$w.find(statusSelector).text((response && response.error) || jawnosT('The place was not anchored.'));
				return;
			}
			$opt.attr('data-anchor', response.anchor ? 1 : 0);
			weatherDeleteState($w);
			$w.find(statusSelector).text(response.anchor
				? jawnosT('Recording here even when you leave.')
				: jawnosT('Only checked when you ask.'));
		},
		error: function() {
			$w.find(statusSelector).text(jawnosT('The place was not anchored.'));
		}
	});
}

function weatherDeleteState(el) {
	var $w = weatherWind(el);
	var value = $w.find('#weather_device').val() || '';
	$w.find('#weather_location_delete').prop('disabled', value.indexOf('loc:') !== 0);
	$w.find('#weather_location_sources').prop('disabled', !value.length);
	var $opt = $w.find('#weather_device option:selected');
	var home = $opt.attr('data-home') === '1';
	var anchor = $opt.attr('data-anchor') === '1';
	$w.find('#weather_location_anchor')
		.prop('disabled', home || value.indexOf('loc:') !== 0)
		.text(home ? jawnosT('Always checked') : (anchor ? jawnosT('Anchored') : jawnosT('Anchor')));
	$w.find('#weather_automation_location, #weather_measure_location').each(function() {
		var id = $(this).attr('id');
		var chosen = $(this).val() || '';
		$w.find('.weather_location_delete[data-target="' + id + '"]').prop('disabled', chosen.indexOf('loc:') !== 0);
	});
}

function weatherLoad(force, el) {
	if (el === undefined) {
		// No element (a background re-render): refresh every Weather window, each
		// with its own slot and its own request.
		$('.wind[app="weather"]').each(function() { weatherLoad(force, this); });
		return;
	}
	var w = weatherWindow(el);
	var $w = w.win, st = w.state;
	if (!$w.length || !st) { return; }
	// A refresh and the window manager can both ask at once; the second is the
	// same reading, so let the first finish. A stuck request times out.
	if (st.weatherLoading) { return; }
	st.weatherLoading = true;
	var data = {
		device: $w.find('#weather_device').val() || 'me',
		timestamp: Date.now()
	};
	if (force) { data.force = 1; }
	var lat = $w.find('#weather_lat').val();
	var lon = $w.find('#weather_lon').val();
	if (lat && lon) {
		data.lat = lat;
		data.lon = lon;
		data.source = $w.find('#weather_source').val() || 'Browser location';
	}
	// Show the last reading kept for this place first, then ask again for the
	// newest one: a reopened page reads at once instead of sitting on
	// "Loading…" while the provider answers. The peek is the server's cache
	// only (no provider call), is keyed to this very place, and is drawn
	// marked stale with its own updated time; the fresh answer replaces it,
	// and if that fails the stale card stays with the failure in its status.
	var shownStale = false;
	var staleStatus = '';
	var loadKey = (data.device || '') + '|' + (data.lat || '') + '|' + (data.lon || '');
	$w.find('#weather_status').text(jawnosT('Loading…'));
	$w.find('#weather_error').hide();
	function weatherLoadFresh() {
		if (!shownStale) { $w.find('#weather_status').text(jawnosT('Loading…')); }
		$.ajax({
			url: '/manager/weather/data',
			type: 'GET',
			data: data,
			dataType: 'json',
			timeout: 20000,
			success: function(response) {
				st.weatherLoading = false;
				st.weatherRenderedKey = loadKey;
				if (shownStale && response && response.error) {
					$w.find('#weather_status').text(staleStatus + ' · ' + jawnosT('Weather is unavailable right now.'));
					return;
				}
				weatherRender(response, $w);
			},
			error: function() {
				st.weatherLoading = false;
				if (shownStale) {
					$w.find('#weather_status').text(staleStatus + ' · ' + jawnosT('Weather is unavailable right now.'));
				}
				else {
					weatherError(jawnosT('Weather is unavailable right now.'), $w);
				}
			}
		});
	}
	// A window already showing this place's reading needs no peek: its card
	// is the last reading, and the fresh answer replaces it in place. The
	// peek is for a fresh window, or a place-the-picker-just-changed-to.
	if (st.weatherRenderedKey === loadKey) { weatherLoadFresh(); return; }
	var peekData = $.extend({}, data, { cached: 1 });
	delete peekData.force;
	$.ajax({
		url: '/manager/weather/data',
		type: 'GET',
		data: peekData,
		dataType: 'json',
		timeout: 6000,
		success: function(response) {
			if (response && response.stale && response.current) {
				shownStale = true;
				weatherRender(response, $w, true);
				staleStatus = $w.find('#weather_status').text();
				if (staleStatus) {
					$w.find('#weather_status').text(staleStatus + ' · ' + jawnosT('Updating…'));
				}
			}
			weatherLoadFresh();
		},
		error: function() { weatherLoadFresh(); }
	});
}

function weatherBrowser(el) {
	var $w = weatherWind(el);
	if (!navigator.geolocation) {
		weatherError(jawnosT('This browser cannot report a location.'), $w);
		return;
	}
	$w.find('#weather_status').text(jawnosT('Asking this browser…'));
	navigator.geolocation.getCurrentPosition(function(pos) {
		$w.find('#weather_lat').val(pos.coords.latitude);
		$w.find('#weather_lon').val(pos.coords.longitude);
		$w.find('#weather_source').val(jawnosT('Browser location'));
		weatherLoad(true, $w);
	}, function() {
		weatherError(jawnosT('This browser did not share a location.'), $w);
	}, { enableHighAccuracy: true, timeout: 15000, maximumAge: 60000 });
}

// The hourly pass keeps the home plate, not the phone. Away from every saved
// place the page offers one check at the fix instead of quietly saving the
// drive as a place; the reading is kept and the new place joins the picker.
function weatherCheckHere(el) {
	var $w = weatherWind(el);
	if (!$w.length) { return; }
	var value = $w.find('#weather_device').val() || 'me';
	var lat = $w.find('#weather_lat').val();
	var lon = $w.find('#weather_lon').val();
	var browser = !!(lat && lon);
	if (!browser) {
		var $opt = $w.find('#weather_device option:selected');
		lat = $opt.attr('data-lat') || '';
		lon = $opt.attr('data-lon') || '';
	}
	if (!lat || !lon) {
		$w.find('#weather_status').text(jawnosT('No location to check.'));
		return;
	}
	// A browser coordinate is this machine's place even when the picker still
	// shows a saved place; a picked device keeps its own key.
	var location = browser ? '' : (value.indexOf('loc:') === 0 ? value : (value === 'me' ? '' : 'dev:' + value));
	$w.find('#weather_status').text(jawnosT('Checking…'));
	$.ajax({
		url: '/manager/weather/observe',
		type: 'POST',
		data: { lat: lat, lon: lon, location: location },
		dataType: 'json',
		success: function(response) {
			if (!response || response.error) {
				$w.find('#weather_status').text((response && response.error) || jawnosT('The weather could not be checked.'));
				return;
			}
			if (response.locations && typeof weatherLocationOptions === 'function') {
				weatherLocationOptions($w, response.locations, response.labels || {});
				if (response.place_key) { $w.find('#weather_device').val(response.place_key); }
			}
			$w.find('#weather_check_here').hide();
			$w.find('#weather_status').text(jawnosT('Reading kept.'));
			weatherLoad(true, $w);
		},
		error: function() {
			$w.find('#weather_status').text(jawnosT('The weather could not be checked.'));
		}
	});
}

// The provider names the place it read for. Put that name in the picker so the
// house reads places, not devices: a saved place the person named keeps its
// name, while a group shown as "This device" becomes its city once we know it.
function weatherPlaceLabel(data, el) {
	var $w = weatherWind(el);
	if (!data || !data.location_name) { return; }
	var $option = $w.find('#weather_device option:selected');
	if (!$option.length) { return; }
	var value = $option.val() || '';
	if (value.indexOf('loc:') === 0) { return; }
	var seen = $option.attr('data-seen') || '';
	$option.text(data.location_name + (seen ? ' — ' + seen : ''));
}

function weatherPlaceText(data) {
	var source = data.source || '';
	if (data.provider === 'closest' && data.pws) {
		var station = (data.pws.other && data.pws.other.name) || (data.pws.barometer && data.pws.barometer.name) || '';
		if (station) {
			return source && source !== station ? station + ' · ' + source : station;
		}
	}
	var place = data.location_name || '';
	return source ? (place ? (place + ' · ' + source) : source) : place;
}

function weatherRender(data, el, peek) {
	var w = weatherWindow(el);
	var $w = w.win, st = w.state;
	if (!$w.length || !st) { return; }
	if (!data || data.error) {
		weatherError((data && data.error) || jawnosT('Weather is unavailable right now.'), $w);
		return;
	}
	$w.find('#weather_error').hide();
	$w.find('#weather_now').toggleClass('weather_stale', !!data.stale);
	var cur = data.current || {};
	if (data.lat !== undefined && data.lon !== undefined) {
		st.weatherLastLocation = { lat: data.lat, lon: data.lon, city: data.location_name || '', region: data.location_region || data.region || '', location: data.source_location || '' };
		if (typeof weatherRadarRecenter === 'function') { weatherRadarRecenter(data.lat, data.lon, $w); }
		// The History tab is scoped to the place on screen: when it is open, its
		// charts and rainfall follow the new place instead of staying behind.
		if (!peek && typeof weatherHistoryLoad === 'function' && $w.find('#weather_history_panel').is(':visible')) {
			weatherHistoryLoad(undefined, $w);
		}
	}
	$w.find('#weather_place').text(weatherPlaceText(data));
	$w.find('#weather_check_here').toggle(!!data.needs_place);
	weatherPlaceLabel(data, $w);
	$w.find('#weather_temp').text(weatherTemp(cur.temperature));
	$w.find('#weather_cond').text(cur.condition || '');
	$w.find('#weather_glyph').text(cur.glyph || '🌡️');
	var stats = [];
	function add(label, value) {
		if (value === undefined || value === null || value === '') { return; }
		stats.push('<div class="weather_stat"><b>' + weatherEsc(jawnosT(label)) + '</b>' + weatherEsc(value) + '</div>');
	}
	add('Feels like', weatherTemp(cur.feels_like));
	if (cur.high !== undefined && cur.high !== null && cur.low !== undefined && cur.low !== null) {
		add('High / low', weatherTemp(cur.high) + ' / ' + weatherTemp(cur.low));
	}
	if (cur.wind_speed !== undefined && cur.wind_speed !== null) {
		add('Wind', weatherNum(cur.wind_speed) + ' ' + (cur.wind_unit || 'km/h') + (cur.wind_direction ? ' ' + cur.wind_direction : ''));
	}
	if (cur.wind_gust !== undefined && cur.wind_gust !== null) {
		add('Gusts', weatherNum(cur.wind_gust) + ' ' + (cur.wind_unit || 'km/h'));
	}
	if (cur.humidity !== undefined && cur.humidity !== null) {
		add('Humidity', weatherNum(cur.humidity) + '%');
	}
	if (cur.pressure !== undefined && cur.pressure !== null) {
		add('Pressure', weatherNum(cur.pressure) + ' ' + (cur.pressure_unit || ''));
	}
	if (cur.dew_point !== undefined && cur.dew_point !== null) {
		add('Dew point', weatherTemp(cur.dew_point));
	}
	if (cur.visibility !== undefined && cur.visibility !== null) {
		add('Visibility', weatherNum(cur.visibility) + ' km');
	}
	if (cur.uv !== undefined && cur.uv !== null && cur.uv !== '') {
		add('UV', cur.uv);
	}
	add('Observed', weatherObserved(cur));
	$w.find('#weather_stats').html(stats.join(''));
	weatherSourceDetail(data, $w);
	weatherAlerts(data.alerts || [], $w);
	weatherHours(data.hourly || [], $w);
	weatherDays(data.daily || [], data.hourly || [], $w);
	var status = data.provider_label || '';
	if (data.forecast_provider_label) {
		status += ' · ' + jawnosT('Forecast from') + ' ' + data.forecast_provider_label;
		if (data.provider === 'closest' && data.location_name) { status += ' (' + data.location_name + ')'; }
	}
	if (data.location_distance_km) { status += ' · ' + Math.round(data.location_distance_km) + ' km'; }
	if (data.stale) { status += ' · ' + jawnosT('Last reading'); }
	status += ' · ' + jawnosT('Updated') + ' ' + weatherTime(data.fetched_at || Date.now());
	if (data.hourly_provider) { status += ' · ' + jawnosT('Hourly from') + ' ' + (data.hourly_provider_label || data.hourly_provider); }
	if (data.daily_provider) { status += ' · ' + jawnosT('Later days from') + ' ' + (data.daily_provider_label || data.daily_provider); }
	$w.find('#weather_status').text(status);
	weatherMoonRender(data.moon, $w);
	// The peek is a picture of the last answer; its side requests (space
	// weather, a history reload) belong to the fresh answer that follows it.
	if (!peek) { weatherSpaceLoad(false, $w); }
}

// The moon's phase is a shape, not a glyph: the illuminated limb and the
// terminator ellipse are drawn from the percentage the server computed. The
// lit side is the right while waxing, mirrored in the southern hemisphere.
function weatherMoonRender(moon, el) {
	var $m = weatherWind(el).find('#weather_moon');
	if (!$m.length) { return; }
	if (!moon || moon.illumination === undefined) { $m.hide(); return; }
	var illumination = Math.max(0, Math.min(100, Number(moon.illumination) || 0));
	var waxing = moon.waxing ? 1 : 0;
	var southern = moon.southern ? 1 : 0;
	var label = jawnosT(moon.phase_name || '') + ' · ' + illumination + '% ' + jawnosT('illuminated');
	var flipped = (waxing ? 0 : 1) ^ (southern ? 1 : 0);
	var art = weatherMoonSvg(illumination, flipped);
	$m.find('#weather_moon_art').html(art).attr('aria-label', label);
	$m.find('#weather_moon_label').text(label);
	$m.attr('hint', label).css('display', 'flex');
}

function weatherMoonSvg(illumination, flip) {
	var cx = 24, cy = 24, r = 20;
	var k = Math.max(0, Math.min(1, illumination / 100));
	var rx = Math.abs(1 - 2 * k) * r;
	var parts = [];
	parts.push('<circle class="weather_moon_dark" cx="' + cx + '" cy="' + cy + '" r="' + r + '"/>');
	if (k >= 0.995) {
		parts.push('<circle class="weather_moon_lit" cx="' + cx + '" cy="' + cy + '" r="' + r + '"/>');
	}
	else if (k > 0.005) {
		// the lit right half, then the terminator: subtract it for a crescent,
		// add its other half for a gibbous
		parts.push('<path class="weather_moon_lit" d="M ' + cx + ' ' + (cy - r) + ' A ' + r + ' ' + r + ' 0 0 1 ' + cx + ' ' + (cy + r) + ' Z"/>');
		if (k < 0.5) {
			parts.push('<path class="weather_moon_dark" d="M ' + cx + ' ' + (cy - r) + ' A ' + rx + ' ' + r + ' 0 0 1 ' + cx + ' ' + (cy + r) + ' Z"/>');
		}
		else if (k > 0.5) {
			parts.push('<path class="weather_moon_lit" d="M ' + cx + ' ' + (cy - r) + ' A ' + rx + ' ' + r + ' 0 0 0 ' + cx + ' ' + (cy + r) + ' Z"/>');
		}
	}
	parts.push('<circle class="weather_moon_halo" cx="' + cx + '" cy="' + cy + '" r="' + (r + 0.5) + '"/>');
	var inner = parts.join('');
	return flip ? '<g transform="scale(-1,1) translate(-48,0)">' + inner + '</g>' : inner;
}

// Space weather arrives on its own request so a slow NOAA never holds the
// forecast shut. A quiet failure hides the card; the weather still draws.
function weatherSpaceLoad(force, el) {
	var $w = weatherWind(el);
	var st = weatherState($w);
	if (!$w.length || !st) { return; }
	var now = Date.now();
	if (!force && st.weatherSpaceAt && now - st.weatherSpaceAt < 10 * 60 * 1000) { return; }
	st.weatherSpaceAt = now;
	var data = force ? { force: 1 } : {};
	var lat = $w.find('#weather_lat').val();
	var lon = $w.find('#weather_lon').val();
	if (!lat || !lon) {
		var $opt = $w.find('#weather_device option:selected');
		lat = $opt.attr('data-lat') || '';
		lon = $opt.attr('data-lon') || '';
	}
	if (lat && lon) { data.lat = lat; data.lon = lon; }
	$.ajax({
		url: '/manager/weather/space_weather',
		type: 'GET',
		data: data,
		dataType: 'json',
		// The fetch makes several NOAA/USGS requests; the card should wait for it
		// rather than abort halfway through and hide a usable reading.
		timeout: 30000,
		success: function(response) { weatherSpaceRender((response && response.space_weather) || {}, $w); },
		error: function() { $w.find('#weather_space').hide(); }
	});
}

function weatherSpaceRender(space, el) {
	var $w = weatherWind(el);
	var st = weatherState($w) || { weatherAlertOpen: {} };
	var $card = $w.find('#weather_space');
	if (!$card.length) { return; }
	if (!space || (space.error && space.kp === undefined)) { $card.hide(); return; }
	var level = Number(space.level) || 0;
	var cls = level >= 4 ? 'storm' : level >= 2 ? 'active' : 'quiet';
	$w.find('#weather_space_level').removeClass('quiet active storm').addClass(cls).text(jawnosT(space.label || ''));
	var stats = [];
	function stat(label, value) {
		if (value === undefined || value === null || value === '') { return; }
		stats.push('<div class="weather_space_stat"><b>' + weatherEsc(jawnosT(label)) + '</b>' + weatherEsc(value) + '</div>');
	}
	function scale(letter, n) {
		return (n === undefined || n === null || n === '') ? '' : letter + n;
	}
	stat('Kp', space.kp !== undefined && space.kp !== null ? space.kp : '');
	stat('Peak Kp (24 h)', space.kp_max_24h !== undefined && space.kp_max_24h !== null ? space.kp_max_24h : '');
	stat('Dst', space.dst !== undefined && space.dst !== null ? space.dst + ' nT' : '');
	stat('Kp forecast', space.kp_forecast_max !== undefined && space.kp_forecast_max !== null ? space.kp_forecast_max + ' in 3 days' : '');
	stat('Bz', space.bz !== undefined && space.bz !== null ? space.bz + ' nT' : '');
	stat('Solar wind', space.solar_wind_speed !== undefined && space.solar_wind_speed !== null ? space.solar_wind_speed + ' km/s' : '');
	stat('Storms', [ scale('G', space.g_scale), scale('S', space.s_scale), scale('R', space.r_scale) ].filter(Boolean).join(' '));
	stat('F10.7', space.f107 !== undefined && space.f107 !== null ? space.f107 + ' sfu' : '');
	stat('Sunspots', space.sunspot_number !== undefined && space.sunspot_number !== null ? space.sunspot_number : '');
	stat('Aurora here', space.aurora_probability !== undefined && space.aurora_probability !== null ? space.aurora_probability + '%' : '');
	stat('Observed', space.observed_at ? weatherTime(space.observed_at) : '');
	var bar = '';
	if (space.kp !== undefined && space.kp !== null) {
		var pct = Math.max(0, Math.min(100, (Number(space.kp) / 9) * 100));
		bar = '<div class="weather_space_bar" title="Kp ' + weatherEsc(space.kp) + '"><span style="width:' + pct.toFixed(1) + '%"></span></div>';
	}
	var local = '';
	var m = space.magnetometer || {};
	if (m.f !== undefined && m.f !== null) {
		var bits = [ 'F ' + weatherNum(m.f) + ' nT' ];
		if (m.d !== undefined && m.d !== null) { bits.push('D ' + m.d + '°'); }
		if (m.i !== undefined && m.i !== null) { bits.push('I ' + m.i + '°'); }
		if (m.observatory) { bits.push(m.observatory + (m.distance_km !== undefined ? ' · ' + weatherNum(m.distance_km) + ' km' : '')); }
		local = '<div class="weather_space_local"><b>' + jawnosT('Local magnetic field') + '</b> ' + weatherEsc(bits.join(' · ')) + '</div>';
	}
	var alerts = space.alerts || [];
	var alertHtml = '';
	if (alerts.length) {
		alertHtml = '<div class="weather_space_alerts">' + alerts.map(function(a, i) {
			var meta = [];
			if (a.issued_at) { meta.push(jawnosT('Issued') + ' ' + weatherTime(a.issued_at)); }
			if (a.valid_to) { meta.push(jawnosT('Valid until') + ' ' + weatherTime(a.valid_to)); }
			if (a.id) { meta.push(weatherEsc(a.id)); }
			var body = ''
				+ (a.text ? '<div class="weather_alert_text">' + weatherEsc(a.text) + '</div>' : '')
				+ (meta.length ? '<div class="weather_alert_meta">' + meta.join(' · ') + '</div>' : '');
			var id = 'weather_space_alert_body_' + i;
			var open = !!st.weatherAlertOpen['space:' + i];
			return '<div class="weather_alert weather_space_alert">'
				+ '<button type="button" class="weather_alert_toggle" data-alert-index="' + i + '" data-alert-group="space" aria-expanded="' + (open ? 'true' : 'false') + '" aria-controls="' + id + '">'
				+ '<span class="weather_alert_title">' + weatherEsc(a.title || a.id || jawnosT('Space weather alert')) + '</span>'
				+ '<span class="weather_alert_chevron" aria-hidden="true">▸</span>'
				+ '</button>'
				+ '<div class="weather_alert_body' + (open ? ' open' : '') + '" id="' + id + '">' + body + '</div>'
				+ '</div>';
		}).join('') + '</div>';
	}
	$w.find('#weather_space_body').html(stats.join('') + bar + local + alertHtml);
	$card.show();
}

function weatherSourceDetail(data, el) {
	var $w = weatherWind(el);
	var parts = [];
	function line(label, station) {
		if (!station) { return; }
		var bits = [];
		if (station.name) { bits.push(station.name); }
		if (station.id && station.id !== station.name) { bits.push(station.id); }
		if (station.distance_km !== undefined && station.distance_km !== null) {
			bits.push(weatherNum(station.distance_km) + ' km');
		}
		parts.push('<span><b>' + weatherEsc(jawnosT(label)) + ':</b> ' + weatherEsc(bits.join(' · ')) + '</span>');
	}
	if (data.pws) {
		line('Barometer', data.pws.barometer);
		line('Other readings', data.pws.other);
	}
	if (data.source_note) {
		parts.push('<span>' + weatherEsc(data.source_note) + '</span>');
	}
	$w.find('#weather_source_detail').html(parts.join('')).toggle(parts.length > 0);
}

function weatherAlertLabel(a) {
	var title = (a && a.title) || jawnosT('Weather alert');
	var text = String((a && a.text) || '').replace(/\r/g, '').trim();
	if (!text) { return title; }
	var first = text.split('\n')[0].trim();
	var sentence = first.match(/^(.+?[.!?])(?:\s|$)/);
	if (sentence) { first = sentence[1]; }
	first = first.replace(/[.!?]+$/, '').trim();
	if (first.length < 10 || /:$/.test(first)) { return title; }
	if (first.length > 120) {
		first = first.slice(0, 117).replace(/\s+\S*$/, '').trim() + '…';
	}
	return first;
}

function weatherAlerts(alerts, el) {
	var $w = weatherWind(el);
	var st = weatherState($w) || { weatherAlertOpen: {} };
	var html = '';
	for (var i = 0; i < alerts.length; i++) {
		var a = alerts[i] || {};
		var hasReport = !!(a.text || (a.areas && a.areas.length));
		var meta = [];
		if (hasReport && a.title) { meta.push(weatherEsc(a.title)); }
		if (a.region && !(a.areas && a.areas.length)) { meta.push(weatherEsc(a.region)); }
		if (a.issued_at) { meta.push(jawnosT('Issued') + ' ' + weatherTime(a.issued_at)); }
		if (a.expires_at) { meta.push(jawnosT('Ends') + ' ' + weatherTime(a.expires_at)); }
		var body = ''
			+ (a.text ? '<div class="weather_alert_text">' + weatherEsc(a.text) + '</div>' : '')
			+ (a.areas && a.areas.length ? '<div class="weather_alert_areas"><b>' + jawnosT('In effect for') + ':</b> ' + weatherEsc(a.areas.join(', ')) + '</div>' : '')
			+ (meta.length ? '<div class="weather_alert_meta">' + meta.join(' · ') + '</div>' : '')
			+ (a.url ? '<a class="weather_alert_more" href="' + weatherEsc(a.url) + '" target="_blank" rel="noopener">' + jawnosT('See the full report') + '</a>' : '');
		var hasBody = !!(hasReport || meta.length);
		var title = weatherEsc(a.title || jawnosT('Weather alert'));
		var label = weatherEsc(weatherAlertLabel(a));
		if (hasBody) {
			var id = 'weather_alert_body_' + Date.now() + '_' + i;
			var open = !!st.weatherAlertOpen[i];
			html += '<div class="weather_alert">'
				+ '<button type="button" class="weather_alert_toggle" data-alert-index="' + i + '" title="' + title + '" aria-expanded="' + (open ? 'true' : 'false') + '" aria-controls="' + id + '">'
				+ '<span class="weather_alert_title">' + label + '</span>'
				+ '<span class="weather_alert_chevron" aria-hidden="true">▸</span>'
				+ '</button>'
				+ '<div class="weather_alert_body' + (open ? ' open' : '') + '" id="' + id + '">' + body + '</div>'
				+ '</div>';
		}
		else {
			html += '<div class="weather_alert"><b>' + label + '</b>' + body + '</div>';
		}
	}
	$w.find('#weather_alerts').html(html).toggle(!!html);
}

function weatherAlertToggle(button) {
	var $b = $(button);
	var $w = weatherWind($b);
	var st = weatherState($w);
	var open = $b.attr('aria-expanded') !== 'true';
	var id = $b.attr('aria-controls') || '';
	var index = $b.attr('data-alert-index') || '';
	var group = $b.attr('data-alert-group') || '';
	$b.attr('aria-expanded', open ? 'true' : 'false');
	$w.find('#' + id).toggleClass('open', open);
	if (st && index !== '') { st.weatherAlertOpen[group ? group + ':' + index : index] = open; }
}

function weatherHours(hours, el) {
	var $w = weatherWind(el);
	var next = weatherHoursNext(hours || []);
	if (!next.length) {
		$w.find('#weather_hourly').html('<span class="weather_muted">' + weatherEsc(jawnosT('Hourly forecast is unavailable for this location.')) + '</span>');
		return;
	}
	var html = '';
	for (var i = 0; i < next.length; i++) {
		var h = next[i] || {};
		var label = weatherHourLabelAt(h);
		html += '<div class="weather_hour">'
			+ '<div>' + weatherEsc(label) + '</div>'
			+ '<div class="weather_hour_glyph">' + weatherEsc(h.glyph || '•') + '</div>'
			+ '<div class="weather_hour_temp">' + weatherTemp(h.temperature) + '</div>'
			+ (h.precip_prob !== undefined && h.precip_prob !== null ? '<div class="weather_hour_precip">' + weatherNum(h.precip_prob) + '%</div>' : '')
			+ '</div>';
	}
	$w.find('#weather_hourly').html(html);
}

// The strip is a rolling window, not the provider's first day: it begins with
// the hour a person will be in one hour from now and lists the 24 readings
// after it. Providers stamp that hour in different clocks - Environment Canada
// in UTC, Open-Meteo in the place's own - so the window is chosen on the epoch
// and each label is drawn from it in the reader's clock.
function weatherHourStart() {
	var at = new Date(Date.now() + 3600 * 1000);
	at.setMinutes(0, 0, 0);
	return at.getTime();
}

function weatherHourMoment(h) {
	var ms = h && h.time ? Number(h.time) : 0;
	if (ms > 0) {
		var stamped = new Date(ms);
		if (!isNaN(stamped.getTime())) { return stamped; }
	}
	var text = String((h && h.time_text) || '');
	if (!text) { return null; }
	var parsed = new Date(text);
	return isNaN(parsed.getTime()) ? null : parsed;
}

function weatherHourEpoch(h) {
	var d = weatherHourMoment(h);
	return d ? d.getTime() : 0;
}

function weatherHoursNext(hours) {
	var start = weatherHourStart();
	var timed = false;
	for (var i = 0; i < hours.length; i++) {
		if (weatherHourEpoch(hours[i])) { timed = true; break; }
	}
	var out = [];
	for (var j = 0; j < hours.length && out.length < 24; j++) {
		var h = hours[j] || {};
		if (timed) {
			var ms = weatherHourEpoch(h);
			if (!ms || ms < start) { continue; }
		}
		out.push(h);
	}
	return out;
}

function weatherDays(days, hours, el) {
	var $w = weatherWind(el);
	var byDate = weatherHoursByDate(hours || []);
	var html = '';
	for (var i = 0; i < days.length && i < 14; i++) {
		var d = days[i] || {};
		var label = d.date ? weatherDayName(d.date) : (d.label || '');
		var stamp = d.date ? weatherDateStamp(d.date) : '';
		var temps = (d.high !== undefined && d.high !== null ? weatherTemp(d.high) : '—')
			+ (d.low !== undefined && d.low !== null ? ' / ' + weatherTemp(d.low) : '');
		var text = d.condition || d.text || '';
		if (d.precip_prob !== undefined && d.precip_prob !== null) { text += (text ? ' · ' : '') + weatherNum(d.precip_prob) + '%'; }
		var detail = weatherDayDetail(d, (d.date && byDate[d.date]) || []);
		var row = '<div class="weather_day_label"><span>' + weatherEsc(label) + '</span>'
			+ (stamp ? '<span class="weather_day_stamp">' + weatherEsc(stamp) + '</span>' : '') + '</div>'
			+ '<div class="weather_day_glyph">' + weatherEsc(d.glyph || '•') + '</div>'
			+ '<div class="weather_day_temps">' + weatherEsc(temps) + '</div>'
			+ '<div class="weather_day_text">' + weatherEsc(text) + '</div>';
		if (!detail) {
			html += '<div class="weather_day_wrap"><div class="weather_day">' + row + '</div></div>';
			continue;
		}
		var id = 'weather_day_detail_' + i;
		html += '<div class="weather_day_wrap">'
			+ '<div class="weather_day weather_day_toggle" role="button" tabindex="0" aria-expanded="false" aria-controls="' + id + '">' + row + '</div>'
			+ '<div class="weather_day_detail" id="' + id + '">' + detail + '</div>'
			+ '</div>';
	}
	$w.find('#weather_daily').html(html);
}

// A day opens when it has more to say than the row: the hours it was read
// for, or the sunrise, sunset, UV and wind the provider sent with the day.
// Clicking the row again hides it.
function weatherDayDetail(day, hours) {
	var stats = [];
	function stat(label, value) {
		if (value === undefined || value === null || value === '') { return; }
		stats.push('<div class="weather_stat"><b>' + weatherEsc(jawnosT(label)) + '</b>' + weatherEsc(value) + '</div>');
	}
	if (day.precip_prob !== undefined && day.precip_prob !== null) {
		stat('Chance of precipitation', weatherNum(day.precip_prob) + '%');
	}
	if (day.wind_speed !== undefined && day.wind_speed !== null) {
		stat('Wind', weatherNum(day.wind_speed) + ' ' + (day.wind_unit || 'km/h') + (day.wind_direction ? ' ' + day.wind_direction : ''));
	}
	if (day.uv !== undefined && day.uv !== null && day.uv !== '') { stat('UV', day.uv); }
	if (day.sunrise) { stat('Sunrise', weatherHourLabel(day.sunrise)); }
	if (day.sunset) { stat('Sunset', weatherHourLabel(day.sunset)); }
	if (!hours.length && !stats.length) { return ''; }
	var html = '';
	var rain = weatherPrecipWindows(hours);
	var trend = weatherTempTrend(hours);
	if (rain || trend) {
		html += '<div class="weather_day_summary">'
			+ (rain ? '<span>' + weatherEsc(rain) + '</span>' : '')
			+ (trend ? '<span>' + weatherEsc(trend) + '</span>' : '')
			+ '</div>';
	}
	var chart = weatherDayChart(hours);
	if (chart) { html += '<div class="weather_day_chart">' + chart + '</div>'; }
	if (hours.length) {
		html += '<div class="weather_day_hours">';
		for (var i = 0; i < hours.length; i++) {
			var h = hours[i] || {};
			var wet = weatherWet(h);
			var time = weatherHourLabelAt(h);
			html += '<div class="weather_hour' + (wet ? ' weather_hour_wet' : '') + '">'
				+ '<div>' + weatherEsc(time) + '</div>'
				+ '<div class="weather_hour_glyph">' + weatherEsc(h.glyph || '•') + '</div>'
				+ '<div class="weather_hour_temp">' + weatherTemp(h.temperature) + '</div>'
				+ (h.precip_prob !== undefined && h.precip_prob !== null ? '<div class="weather_hour_precip">' + weatherNum(h.precip_prob) + '%</div>' : '')
				+ '</div>';
		}
		html += '</div>';
	}
	if (stats.length) { html += '<div class="weather_day_meta">' + stats.join('') + '</div>'; }
	return html;
}

// The hourly forecast is one list for the whole fortnight; the day a person
// opened only wants its own hours. The provider's time text is the date its
// own daily periods are dated by, so keep its date rather than the browser's.
function weatherHoursByDate(hours) {
	var by = {};
	for (var i = 0; i < hours.length; i++) {
		var h = hours[i] || {};
		var date = weatherHourDate(h);
		if (!date) { continue; }
		(by[date] || (by[date] = [])).push(h);
	}
	return by;
}

function weatherHourDate(h) {
	var m = String((h && h.time_text) || '').match(/^(\d{4}-\d{2}-\d{2})/);
	if (m) { return m[1]; }
	var ms = h && h.time ? Number(h.time) : 0;
	if (!ms) { return ''; }
	var d = new Date(ms);
	if (isNaN(d.getTime())) { return ''; }
	return d.getFullYear() + '-' + ('0' + (d.getMonth() + 1)).slice(-2) + '-' + ('0' + d.getDate()).slice(-2);
}

// Thirty percent is the app's line for "likely": the day summary, the wet
// hour cards and the chart's shading all read it from here.
function weatherWet(h) {
	var p = parseFloat(h && h.precip_prob);
	return !isNaN(p) && p >= 30;
}

// When the rain (or snow) is likely: each run of hours at or above thirty
// percent reads as one window, with the peak chance beside it.
function weatherPrecipWindows(hours) {
	var runs = [];
	var run = null;
	for (var i = 0; i < hours.length; i++) {
		var h = hours[i] || {};
		if (weatherWet(h)) {
			var p = parseFloat(h.precip_prob);
			if (!run) { run = { first: h, last: h, max: p }; runs.push(run); }
			else {
				run.last = h;
				if (p > run.max) { run.max = p; }
			}
		} else {
			run = null;
		}
	}
	if (!runs.length) { return ''; }
	var parts = [];
	for (var j = 0; j < runs.length; j++) {
		parts.push(weatherHourLabelAt(runs[j].first) + '–' + weatherHourEnd(runs[j].last) + ' · ' + weatherNum(runs[j].max) + '%');
	}
	return jawnosT('Precipitation likely') + ' ' + parts.join(', ');
}

// An hour's reading covers the hour that starts with it, so the window ends
// when the next hour begins.
function weatherHourEnd(h) {
	var d = weatherHourMoment(h);
	if (d) { return weatherClock(new Date(d.getTime() + 3600 * 1000)); }
	var m = String((h && h.time_text) || '').match(/T(\d{2}):(\d{2})/);
	if (!m) { return String((h && h.time_text) || ''); }
	var hour = (parseInt(m[1], 10) + 1) % 24;
	var suffix = hour >= 12 ? 'PM' : 'AM';
	var n = hour % 12;
	if (!n) { n = 12; }
	return n + ':' + m[2] + ' ' + suffix;
}

function weatherTempTrend(hours) {
	var low = null;
	var high = null;
	for (var i = 0; i < hours.length; i++) {
		var h = hours[i] || {};
		var t = parseFloat(h.temperature);
		if (isNaN(t)) { continue; }
		if (!low || t < low.t) { low = { t: t, h: h }; }
		if (!high || t > high.t) { high = { t: t, h: h }; }
	}
	if (!low || !high || low.t === high.t) { return ''; }
	return jawnosT('Warmest') + ' ' + weatherHourLabelAt(high.h) + ' ' + weatherTemp(high.t)
		+ ' · ' + jawnosT('Coolest') + ' ' + weatherHourLabelAt(low.h) + ' ' + weatherTemp(low.t);
}

// A compact line for the day: one point an hour, so the rise and fall reads at
// a glance above the hour cards. Two readings are needed to draw a line.
function weatherDayChart(hours) {
	var values = [];
	for (var i = 0; i < hours.length; i++) {
		var v = parseFloat(hours[i] && hours[i].temperature);
		if (!isNaN(v)) { values.push(v); }
	}
	if (values.length < 2 || hours.length < 2) { return ''; }
	var min = Math.min.apply(null, values);
	var max = Math.max.apply(null, values);
	var pad = Math.max(1, (max - min) * 0.15);
	min -= pad;
	max += pad;
	var W = 600, H = 120, L = 34, R = 10, T = 12, B = 22;
	var plotW = W - L - R, plotH = H - T - B;
	function x(i) { return L + plotW * i / (hours.length - 1); }
	function y(v) { return T + (max - v) / (max - min) * plotH; }
	var points = [];
	var dots = '';
	for (var j = 0; j < hours.length; j++) {
		var t = parseFloat(hours[j] && hours[j].temperature);
		if (isNaN(t)) { continue; }
		var sx = x(j), sy = y(t);
		points.push(sx + ',' + sy);
		dots += '<circle cx="' + sx + '" cy="' + sy + '" r="2" fill="#4a90d9"/>';
	}
	if (points.length < 2) { return ''; }
	var spacing = plotW / (hours.length - 1);
	var wet = '';
	for (var k = 0; k < hours.length; k++) {
		if (!weatherWet(hours[k])) { continue; }
		var left = k === 0 ? L : x(k) - spacing / 2;
		var right = k === hours.length - 1 ? (W - R) : x(k) + spacing / 2;
		wet += '<rect class="weather_day_chart_wet" x="' + left + '" y="' + T + '" width="' + (right - left) + '" height="' + plotH + '"/>';
	}
	var first = weatherHourLabelAt(hours[0]);
	var last = weatherHourLabelAt(hours[hours.length - 1]);
	var svg = '<svg viewBox="0 0 ' + W + ' ' + H + '" role="img" aria-label="' + weatherEsc(jawnosT('Hourly temperature for the day, shaded where precipitation is likely')) + '">';
	svg += wet;
	svg += '<line x1="' + L + '" y1="' + T + '" x2="' + L + '" y2="' + (T + plotH) + '" stroke="currentColor" opacity=".22"/>';
	svg += '<line x1="' + L + '" y1="' + (T + plotH) + '" x2="' + (W - R) + '" y2="' + (T + plotH) + '" stroke="currentColor" opacity=".12"/>';
	svg += '<text x="' + (L - 4) + '" y="' + (y(max) + 4) + '" text-anchor="end" font-size="10" fill="currentColor" opacity=".6">' + Math.round(max) + '°</text>';
	svg += '<text x="' + (L - 4) + '" y="' + (y(min) + 4) + '" text-anchor="end" font-size="10" fill="currentColor" opacity=".6">' + Math.round(min) + '°</text>';
	svg += '<polyline fill="none" stroke="#4a90d9" stroke-width="2" points="' + points.join(' ') + '"/>';
	svg += dots;
	svg += '<text x="' + L + '" y="' + (H - 4) + '" font-size="10" fill="currentColor" opacity=".6">' + weatherEsc(first) + '</text>';
	svg += '<text x="' + (W - R) + '" y="' + (H - 4) + '" text-anchor="end" font-size="10" fill="currentColor" opacity=".6">' + weatherEsc(last) + '</text>';
	svg += '</svg>';
	return svg;
}

function weatherDayToggle(row) {
	var $row = $(row);
	var $detail = $row.next('.weather_day_detail');
	if (!$detail.length) { return; }
	var open = !$detail.hasClass('open');
	$detail.toggleClass('open', open);
	$row.attr('aria-expanded', open ? 'true' : 'false');
}

function weatherError(message, el) {
	var $w = weatherWind(el);
	$w.find('#weather_status').text('');
	$w.find('#weather_error').text(message || jawnosT('Weather is unavailable right now.')).show();
}

function weatherTemp(v) {
	if (v === undefined || v === null || v === '') { return '—'; }
	var n = parseFloat(v);
	if (isNaN(n)) { return String(v); }
	return (Math.round(n * 10) / 10) + '°';
}

function weatherNum(v) {
	if (v === undefined || v === null || v === '') { return ''; }
	var n = parseFloat(v);
	if (isNaN(n)) { return String(v); }
	return Math.round(n * 10) / 10;
}

function weatherTime(ms) {
	if (!ms) { return ''; }
	var d = new Date(Number(ms));
	if (isNaN(d.getTime())) { return ''; }
	return d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
}

function weatherObserved(cur) {
	if (cur && cur.observed_at) { return weatherTime(cur.observed_at); }
	if (cur && cur.observed_text) { return String(cur.observed_text).replace('T', ' ').slice(0, 16); }
	return '';
}

function weatherHourLabel(text) {
	var m = String(text).match(/T(\d{2}):(\d{2})/);
	if (!m) { return text; }
	var h = parseInt(m[1], 10);
	var suffix = h >= 12 ? 'PM' : 'AM';
	h = h % 12;
	if (!h) { h = 12; }
	return h + ':' + m[2] + ' ' + suffix;
}

// An hour the provider stamped with an epoch is read on the house clock, the
// same clock the taskbar keeps, whichever clock the provider wrote it in.
function weatherClockZone() {
	var zone = (typeof jawnos_clock_timezone != 'undefined' && jawnos_clock_timezone && jawnos_clock_timezone != 'local') ? jawnos_clock_timezone : '';
	// The house's own clock defaults to Eastern when no zone is chosen, the
	// same fallback the controller bar reads.
	return zone || 'America/New_York';
}

function weatherClock(d) {
	try {
		return new Intl.DateTimeFormat([], { timeZone: weatherClockZone(), hour: 'numeric', minute: '2-digit' }).format(d);
	}
	catch (e) {
		return d.toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' });
	}
}

function weatherHourLabelAt(h) {
	var d = weatherHourMoment(h);
	if (d) { return weatherClock(d); }
	return weatherHourLabel((h && h.time_text) || '');
}

function weatherDayName(date) {
	var d = new Date(String(date) + 'T12:00:00');
	if (isNaN(d.getTime())) { return String(date); }
	var name = d.toLocaleDateString([], { weekday: 'long' });
	var today = new Date();
	today.setHours(12, 0, 0, 0);
	var days = Math.round((d.getTime() - today.getTime()) / 86400000);
	if (days >= 7) { return jawnosT('Next') + ' ' + name; }
	return name;
}

function weatherDateStamp(date) {
	var parts = String(date).match(/^(\d{4})-(\d{2})-(\d{2})$/);
	if (!parts) { return ''; }
	return parts[2] + '/' + parts[3] + '/' + parts[1];
}

function weatherEsc(s) {
	return $('<div>').text(s === undefined || s === null ? '' : String(s)).html();
}

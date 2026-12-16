// The map's height is the window's, not the viewport's. A phone's Travel
// window is shorter than 70vh, so the canvas ran past the visible bottom and
// the zoom and scale controls sat where no finger could scroll to them. The
// scroller is the window's own viewport: measure the map's offset inside it
// and keep the map to the room that is actually left.
function travelMapFitHeight(win) {
	var w = travelWindowBind(win);
	var scroller = travelPick(w, '#travel')[0] || null;
	var wrap = travelPick(w, '#travel_map_wrap')[0] || null;
	if (!scroller || !wrap) { return 0; }
	var scrollerRect = scroller.getBoundingClientRect();
	var wrapRect = wrap.getBoundingClientRect();
	// the offset in the scroller's content, so scrolling does not change the fit
	var top = wrapRect.top - scrollerRect.top + scroller.scrollTop;
	var visible = Math.min(scroller.clientHeight, Math.max(0, window.innerHeight - scrollerRect.top));
	return Math.max(220, Math.round(visible - top - 8));
}

function travelMapFit(win) {
	var w = travelWindowBind(win);
	var wrap = travelPick(w, '#travel_map_wrap')[0] || null;
	var canvas = travelCanvas(w)[0] || null;
	if (!wrap) { return 0; }
	var height = travelMapFitHeight(w);
	if (!(height > 0)) { return 0; }
	if (wrap.getAttribute('data-fit') !== String(height)) {
		wrap.setAttribute('data-fit', String(height));
		wrap.style.height = height + 'px';
	}
	if (canvas) { canvas.style.height = '100%'; }
	return height;
}

// The toolbar can fold and the nearby strip can appear after the map is drawn;
// both move the map's top, and a window resize moves its bottom.
function travelMapFitWatch(win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (!st || st.fitObserver || typeof ResizeObserver != 'function') { return; }
	var targets = [travelPick(w, '#travel')[0], travelPick(w, '#travel_toolbar')[0], travelPick(w, '#travel_near')[0]];
	targets = $.grep(targets, function(el) { return !!el; });
	if (!targets.length) { return; }
	st.fitObserver = new ResizeObserver(function() {
		travelMapFit(w);
		if (st.map && typeof st.map.draw === 'function') { st.map.draw(); }
	});
	$.each(targets, function(i, el) { st.fitObserver.observe(el); });
}

function travelMapRender(response, win) {
	if (!window.jawnosMap) { return; }
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (!st) { return; }
	travelProviderFill(w);
	var engine = travelMapEngine(w);
	if (!engine) { return; }
	travelMapsRestore(w);
	engine.setProvider(travelPick(w, '.travel_provider').val() || 'none', travelPick(w, '#travel_custom_url').val(), travelProviderKeys(w));
	st.allMaps = response['all_maps'] || [];
	var shownMaps = $.grep(st.allMaps, function(m) { return m['guessed'] || st.hiddenMaps.indexOf(m['uuid']) < 0; });
	engine.setMaps(shownMaps);

	// a guessed gap is a kept picture, not a picker entry: the newest one is named
	// on the status line (and that is where it is deleted from)
	var newest;
	$.each(response['all_maps'] || [], function(i, m) { if (m['guessed']) { newest = m; } });
	if (newest && !/\S/.test(travelPick(w, '#travel_guess_status').text())) {
		travelGuessStatus('last guess: ' + (newest['name'] || ''), newest['uuid'], w);
	}

	// the picker's choice brings that measured map into the centre of the view
	if (st.pendingMap) {
		var chosen;
		$.each(response['all_maps'] || [], function(i, m) {
			if (m['uuid'] == st.pendingMap) { chosen = m; }
		});
		st.pendingMap = undefined;
		var bounds = chosen ? window.jawnosMap.mapBounds(chosen) : null;
		if (bounds) { engine.fitBounds(bounds); st.framed = true; if ($('.wind[app="travel"]').length <= 1) { travelFramed = true; } travelViewPersist(w); }
	}

	var points = [];
	var places = [];
	var fixesByApp = {};
	$.each(response['near'] || [], function(i, point) {
		if (!point || !point['latitude'] || !point['longitude']) { return; }
		// only an actual fix or place row; a home-plate record, a viewer's own
		// bookkeeping row and the transient position are not marks on the map
		var kind = point['type'] || '';
		if (kind !== '' && kind !== 'app') { return; }
		var lat = parseFloat(point['latitude']);
		var lon = parseFloat(point['longitude']);
		var colour = (point['settings'] && point['settings']['colour']) || undefined;
		if (point['settings']) {
			// a place the continent knows: tappable, and grouped when several share
			// one spot, so the tap opens the app it means (or unfolds them)
			places.push({ app: point['app'], name: point['name'] || point['settings']['name'] || point['app'], colour: colour, lat: lat, lon: lon });
		}
		else {
			points.push({ lat: lat, lon: lon, label: point['app'] || '', colour: colour });
		}
		// every fix that names an appointment, in time order: a track is a session,
		// not an app's whole history. Two devices can file fixes under the same
		// appointment (one stays home while the other walks), so the house names the
		// device that was actually with the person: the carrier. Its fixes make the
		// track; a device left at home is skipped, so its jitter cannot zigzag it.
		var stamp = parseFloat(point['timestamp']) || 0;
		if (point['app'] && point['appointment_uuid'] && stamp) {
			if (point['carrier'] === 0) { return; }
			var fixKey = point['appointment_uuid'];
			// older data carries no carrier: fall back to one run per device
			if (point['carrier'] !== 1) { fixKey += '|' + (point['signatorial'] || ''); }
			(fixesByApp[fixKey] = fixesByApp[fixKey] || []).push({ lat: lat, lon: lon, t: stamp, colour: colour });
		}
	});
	st.basePoints = points;
	st.placeGroups = jawnosMarkerGroups(places, 50, '#2f6f9f');
	travelPointsDraw(w);

	// a line joins the fixes that share an appointment's uuid, in the order they
	// were taken, so a line is one session. Repeated points are skipped and a run
	// that never leaves one spot is jitter, not a track.
	var lines = [];
	$.each(fixesByApp, function(session, list) {
		list.sort(function(a, b) { return a.t - b.t; });
		var run = [];
		var push = function() {
			if (run.length < 2) { return; }
			var span = 0;
			for (var i = 1; i < run.length; i++) {
				if (typeof jawnosMarkerMetres === 'function') { span = Math.max(span, jawnosMarkerMetres(run[0], run[i])); }
			}
			if (span < 50) { return; }
			lines.push({ colour: run[0].colour || '#a0503f', points: run });
		};
		$.each(list, function(i, fix) {
			var last = run.length ? run[run.length - 1] : null;
			if (last && fix.lat === last.lat && fix.lon === last.lon) { return; }
			run.push({ lat: fix.lat, lon: fix.lon });
		});
		push();
	});
	engine.setLines(lines);

	var pos = response['position'];
	var hasPos = pos && pos['latitude'];
	engine.setPosition(hasPos ? { lat: parseFloat(pos['latitude']), lon: parseFloat(pos['longitude']), label: pos['label'] || 'You are here' } : null);
	// what the house photographed around here: a bar along the top
	if (hasPos) {
		travelNearFetch(parseFloat(pos['latitude']), parseFloat(pos['longitude']), engine.viewBounds(), 'travel_near', null, false, undefined, w);
	}
	else { travelPick(w, '#travel_near').hide(); }

	// frame the current position (with the maps around it) the first time; after
	// that leave the view where the user panned it
	if (!st.framed) {
		if (hasPos) { engine.focusOn(parseFloat(pos['latitude']), parseFloat(pos['longitude'])); }
		else if ((response['all_maps'] || []).length) { engine.fitToMaps(); }
		st.framed = true;
		if ($('.wind[app="travel"]').length <= 1) { travelFramed = true; }
	}
	travelPlatesLoad(w);
	travelMapFit(w);
	travelMapFitWatch(w);
	engine.draw();
}

// the home plates on screen sit above the places, with a house glyph
function travelPointsDraw(win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (!st || !st.map) { return; }
	var plats = $.map(st.plateList || [], function(p) {
		var lat = +p.latitude, lon = +p.longitude;
		if (!isFinite(lat) || !isFinite(lon)) { return null; }
		return { lat: lat, lon: lon, app: p.app, name: p.name || p.app, colour: '#6f4f9f' };
	});
	var plates = jawnosMarkerGroups(plats, 12, '#6f4f9f');
	$.each(plates, function(i, g) { g.home = 1; });
	st.map.setPoints(st.basePoints.concat(st.placeGroups).concat(plates));
}

// A plate may be a circle, box, path or polygon now. Draw its ground under the
// pins; an older row with only a radius gets the same circle the server matches.
function travelPlateAreasDraw(win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (!st || !st.map || typeof jawnosPlateAreaDraw !== 'function') { return; }
	var ctx = st.map.canvas.getContext('2d');
	$.each(st.plateList || [], function(i, p) {
		var areas = p.areas || [];
		if (!areas.length && (+p.radius) > 0 && p.latitude && p.longitude) {
			areas = [{ shape: 'circle', lat: +p.latitude, lon: +p.longitude, radius_m: (+p.radius) * 1000 }];
		}
		$.each(areas, function(j, area) {
			jawnosPlateAreaDraw(ctx, st.map, area, {
				stroke: 'rgba(111,79,159,0.75)',
				fill: 'rgba(111,79,159,0.10)',
				line: 1
			});
		});
	});
}

// The place list under the map: a tap opens that app's appointment window, the
// same as a tap on its dot on the map.
$(document).on('click', '.travel_place', function() {
	var app = $(this).attr('app');
	if (app) { appointmentGrabber(app, Date.now()); }
});

// fetched for the ground on screen, cached by the view, so panning into a place
// only asks for the plates there. The cache and the list are the window's own.
function travelPlatesLoad(win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (!st || !st.map) { return; }
	var b = st.map.viewBounds();
	if (!b || !b.nw || !b.se) { return; }
	var key = [b.nw.lat, b.nw.lon, b.se.lat, b.se.lon].map(function(v) { return (+v).toFixed(3); }).join(',');
	if (st.platesCache[key]) { st.plateList = st.platesCache[key]; travelPointsDraw(w); return; }
	$.ajax({
		url: '/manager/home_plates',
		type: 'GET',
		data: { nw_lat: b.nw.lat, nw_lon: b.nw.lon, se_lat: b.se.lat, se_lon: b.se.lon },
		success: function(r) {
			var list = (r && r.plates) || [];
			if (Object.keys(st.platesCache).length > 40) { st.platesCache = {}; }
			st.platesCache[key] = list;
			st.plateList = list;
			travelPointsDraw(w);
		}
	});
}

function travelViewer(data, win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (!st) { return; }
	w.data('travel_bound', 1);
	if (!data) { data = {}; }
	var ts = Date.now();
	if ($('.now').attr('presence') == 'not') {
		ts = data['timestamp']; 
	}
	var jsettings;
	if (data['settings']) {
		jsettings = JSON.stringify(data['settings']);
		console.log(data['settings']);
		console.log(jsettings);
	}
	var time_scope = localStorage.getItem('scope');
	var map = st.anchorMap || travelPick(w, '#travel_maps_button').attr('anchor') || '';
	var tdata = { map: map, uuid: data['uuid'], time_scope: time_scope, timestamp: ts, settings: jsettings };
	$.ajax({
		url: '/manager/travel/viewer',
		type: 'GET',
		data: tdata,
		success: function(response) {
			if (response && response['error']) { console.log(response['error']); return; }
			console.log(response);
			st.data = response;
			travelCanvas(w).show();
			travelPick(w, '#travel_proxy_view').html(response['html']);
			travelMapRender(response, w);
			if (typeof travelCompassStart === 'function') { travelCompassStart(); }
			travelPick(w, '#travel_start_time').attr('timestamp', response['start_time']);
			travelPick(w, '#travel_end_time').attr('timestamp', response['end_time']);
			travelPick(w, '#travel_appt').val(response['settings']['search']);
			appointment_chron();
		}
	});
}

$(document).on('click', '#travel_update', function() {
	var w = travelWind(this);
	var ts = Date.now();
	if ($('.now').attr('presence') == 'not') {
		ts = timestamp; 
	}
	// The Start and End boxes write their setting as they lose focus, which is
	// exactly what pressing Update does; wait for those writes, or the viewer is
	// answered with the window from before the edit.
	var refresh = function() { travelViewer({ timestamp: ts }, w); };
	if (typeof settingWritesSettled === 'function') {
		settingWritesSettled('travel').then(refresh, refresh);
	}
	else { refresh(); }
});

$(document).on('click', '#travel_home_plate', function() {
	var w = travelWind(this);
	var t = $(this);
	var status = 'enabled';
	if (t.attr('status') == 'enabled') {
		status = 'disabled';
	}
	else {
		status = 'enabled';
	}
	t.attr('status',status);
	settingSetter({ 'app': 'travel', 'setting': 'home_plate_enabled', 'value': t.attr('status') });
	travelViewer({ settings: { 'home_plate_enabled': t.attr('status') } }, w);
});


// The page has one location source: the app's own GPS service. A WebView or
// browser geolocation answer carries no provider, so a Wi-Fi/cell guess looks
// exactly like a fix - which is what put the person in places they had never
// been. Desktops have no GPS; they fall through to the anyway route, which can
// ask a deck or teletype with a real one.
$(document).ready(function () {
	if (window.JawnLocation && typeof window.JawnLocation.start === 'function') {
		// The service is the only place source; start it with the view so a real
		// fix is ready before the first appointment or navigation request. The
		// notification's Stop button turns it off again.
		try { window.JawnLocation.start(); } catch (e) {}
	}
});


$(document).on('click', '.delete_location', function() {
	var a = $(this);
	var uuid = a.attr('uuid');
	var server_time = a.attr('server_time');
	if (a.attr('armed') == 'yes') {
		$.ajax({
			url: '/manager/continent/delete',
			type: 'POST',
			data: { uuid: uuid, server_time: server_time },
			success:function(response) {
				var detail = a.closest('.appointment_detail');
				$('.appointment_distance_container[uuid="' + response.uuid + '"]').remove();
				// the Dist map keeps its own copy of the fixes; drop the deleted one so
				// a map opened afterwards does not draw a point that is gone
				var data = detail.find('.appointment_distance_data');
				if (data.length) {
					var parsed = {};
					try { parsed = JSON.parse(data.text() || '{}') || {}; } catch (e) { parsed = {}; }
					if (parsed.points) {
						parsed.points = $.grep(parsed.points, function(p) { return p.uuid != response.uuid; });
						data.text(JSON.stringify(parsed));
					}
				}
				var panel = detail.find('.appointment_distance_panel');
				if (panel.length && panel.find('.appointment_dist_view').val() != 'fixes') { appointmentDistShow(panel); }
			}
		});
	}
	else {
		a.attr('armed', 'yes');
		var bgcolor = a.css('background-color');
		a.css({'background-color': 'red' });
		setTimeout(function() {
			a.css({'background-color': bgcolor });
			a.attr('armed', 'no');			
		},2000);
	}
});

// The fit observer watches the window it was opened in. The shell's app
// teardown registry lets the chunk let go of it without the shell naming an
// app symbol; a window still on the page keeps its observer.
if (window.jawnosAppTeardown) {
	jawnosAppTeardown.travel = function() {
		$.each(travelWindows, function(id, st) {
			if (!st || !st.fitObserver) { return; }
			if (document.getElementById(id)) { return; }
			try { st.fitObserver.disconnect(); } catch (e) {}
			st.fitObserver = null;
		});
	};
}

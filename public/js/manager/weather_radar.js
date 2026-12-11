// The radar panel in the Weather app's Radar tab. It is the same canvas map
// Travel draws (window.jawnosMap): the Travel provider is the base, and the
// weather layers are painted over it by the engine's onDraw hook. Every layer is
// keyless, so a new house has a radar before it has signed up for anything.
//   precipitation - RainViewer's radar tiles (the newest past frame)
//   clouds, temperature, snow, smoke - NASA GIBS daily layers
//   magnetic - NOAA's OVATION aurora grid, sampled into one alpha pixel a degree
//   winds - Open-Meteo arrows on a small grid over the view
// The provider picker mirrors the Travel one; the house vector basemap is left
// out because this app does not load MapLibre or the PMTiles reader.
//
// The map, the layers on it, the frame timeline and its timers belong to one
// Weather window, so they live on that window's slot (weatherRadarState). The
// fetched frames are server readings, but the working set is for this window's
// place and its own position on the timeline; the routes and records stay shared.

function weatherRadarNewState() {
	return {
		win: null,
		map: null,
		continent: null,
		centered: false,
		layers: { precipitation: true },
		frames: null,
		framesAt: 0,
		aurora: null,
		auroraAt: 0,
		wind: null,
		windAt: 0,
		windKey: '',
		windTimer: null,
		tileCache: {},
		tileCount: 0,
		timeline: [],
		frameIndex: -1,
		playTimer: null,
		framesLoading: false,
		archive: null,
		liveFrames: [],
		archiveAt: 0,
		archiveNote: '',
		radarFrames: [],
		model: null,
		modelFrame: null,
		modelNote: '',
		modelKey: '',
		modelAt: 0,
		modelLoading: false,
		modelSeq: 0
	};
}

// One Radar view per Weather window, kept on that window's state slot.
function weatherRadarState(el) {
	var w = weatherWindow(el);
	if (!w.state) { return null; }
	if (!w.state.radar) { w.state.radar = weatherRadarNewState(); }
	w.state.radar.win = w.win;
	return w.state.radar;
}

function weatherRadarGibs(layer, level) {
	return 'https://gibs.earthdata.nasa.gov/wmts/epsg3857/best/' + layer
		+ '/default/GoogleMapsCompatible_Level' + level + '/{z}/{y}/{x}.png';
}

var WEATHER_RADAR_LAYERS = {
	snow:          { url: weatherRadarGibs('MODIS_Terra_NDSI_Snow_Cover', 8), maxZ: 6, opacity: 0.6 },
	temperature:   { url: weatherRadarGibs('MODIS_Terra_Land_Surface_Temp_Day', 7), maxZ: 7, opacity: 0.55 },
	smoke:         { url: weatherRadarGibs('MODIS_Terra_Aerosol', 6), maxZ: 6, opacity: 0.65 },
	clouds:        { url: weatherRadarGibs('MODIS_Terra_Cloud_Fraction_Day', 6), maxZ: 6, opacity: 0.55 },
	precipitation: { radar: true, maxZ: 7, opacity: 0.85 },
	magnetic:      { aurora: true },
	winds:         { wind: true }
};

function weatherRadarStart(el) {
	var R = weatherRadarState(el);
	if (!R || !R.win.length || !window.jawnosMap) { return; }
	var $w = R.win;
	// The template repeats `#weather_radar_canvas` in every Weather window; the
	// scoping class keeps the lookup inside this one, and the engine is handed a
	// temporary unique id because it resolves the canvas by its id.
	var $canvas = $w.find('#weather_radar_canvas, .weather_radar_canvas').first();
	var canvas = $canvas[0];
	if (!canvas) { return; }
	$canvas.addClass('weather_radar_canvas');
	var st = weatherState($w);
	var loc = st && st.weatherLastLocation;
	if (!R.map || R.map.canvas !== canvas) {
		var map_id = 'weather_radar_canvas_' + String($w.attr('id') || 'win').replace(/[^A-Za-z0-9_]/g, '_');
		var keep_id = canvas.id;
		canvas.id = map_id;
		R.map = window.jawnosMap.create(map_id, {
			lat: (loc && loc.lat !== undefined) ? Number(loc.lat) : 43,
			lon: (loc && loc.lon !== undefined) ? Number(loc.lon) : -81.94,
			z: 8,
			width: function() { return $canvas.parent().width() || 340; },
			height: function() { return 340; }
		});
		canvas.id = keep_id;
		R.map.onDraw(function() { weatherRadarDrawOverlays(R); });
		R.map.onChange(function() { weatherRadarMoved(R); });
		R.centered = false;
		// The map engine registers this canvas's draw with the shared canvas
		// watcher when it is created, so a panel or window resize redraws the
		// radar without a second observer here.
		weatherRadarBasemapLoad(R);
		setTimeout(function() { if (R.map) { R.map.draw(); } }, 250);
	}
	weatherRadarRecenter(loc && loc.lat, loc && loc.lon, $w);
	if (R.layers.precipitation) { weatherRadarTimelineLoad(false, R); }
	if (R.layers.magnetic) { weatherRadarAuroraLoad(false, R); }
	if (R.layers.winds) { weatherRadarWindLoad(false, R); }
	weatherRadarTimelineRefresh(R);
	weatherRadarLegend(R);
}

function weatherRadarRecenter(lat, lon, el) {
	var R = weatherRadarState(el);
	if (!R || !R.map) { return; }
	var la = Number(lat), lo = Number(lon);
	if (!isFinite(la) || !isFinite(lo)) { return; }
	R.map.center(la, lo);
	R.map.setPosition({ lat: la, lon: lo, label: jawnosT('Weather here') });
	if (R.win.find('#weather_radar_panel').is(':visible')) {
		weatherRadarForecastLoad(false, R);
	}
	// The first time the tab opens, frame the place rather than whatever zoom
	// the freshly built engine happened to start with.
	if (!R.centered) {
		R.map.setZoom(8);
		R.centered = true;
	}
	R.map.draw();
}

function weatherRadarDraw(R) {
	if (R && R.map) { R.map.draw(); }
}

function weatherRadarSafeDraw(R) {
	if (R && R.map) { R.map.draw(); }
}

function weatherRadarMoved(R) {
	if (!R || !R.map || !R.layers.winds) { return; }
	if (R.windTimer) { clearTimeout(R.windTimer); }
	R.windTimer = setTimeout(function() { weatherRadarWindLoad(false, R); }, 450);
}

// ---- the map under the layers ------------------------------------------------

function weatherRadarBasemapLoad(R) {
	$.ajax({
		url: '/manager/travel/continent',
		type: 'GET',
		dataType: 'json',
		success: function(response) {
			R.continent = response || {};
			weatherRadarBasemapFill(R, R.continent);
		},
		error: function() {
			R.continent = {};
			weatherRadarBasemapFill(R, {});
		}
	});
}

function weatherRadarBasemapFill(R, data) {
	var $w = R.win;
	var select = $w.find('#weather_radar_basemap');
	if (!select.length || !window.jawnosMap) { return; }
	var fallback = '';
	if (select.attr('filled') !== 'yes') {
		var labels = { free: 'Built in - no key needed', key: 'Needs your key', url: 'Needs a tile URL' };
		var holders = {};
		var engines = window.jawnosMap.providers;
		for (var key in engines) {
			var p = engines[key];
			if (!p || p.group === 'house') { continue; }
			if (p.group === 'none' || !p.group) {
				$('<option></option>').attr('value', key).text(jawnosT(p.name)).appendTo(select);
				continue;
			}
			if (!holders[p.group]) {
				holders[p.group] = $('<optgroup></optgroup>').attr('label', jawnosT(labels[p.group] || p.group)).appendTo(select);
			}
			$('<option></option>').attr('value', key).text(jawnosT(p.name)).appendTo(holders[p.group]);
		}
		select.attr('filled', 'yes');
		var provider = (data && data.provider) || 'none';
		if (provider === 'house') {
			// Travel can draw its own PMTiles archive; this panel does not load
			// MapLibre, so the saved house map falls back to a tile service.
			provider = 'osm';
			fallback = jawnosT('The house street map is not drawn here; showing OpenStreetMap.');
		}
		else if (provider === 'none') {
			// Travel may deliberately show no basemap; a radar panel with no ground
			// is a white box, so fall back to a tile service instead of None.
			provider = 'osm';
			fallback = jawnosT('Travel is set to no map; showing OpenStreetMap here.');
		}
		else if ((provider === 'custom' || provider === 'county') && !(data && data.custom_url)) {
			provider = 'osm';
			fallback = jawnosT('The saved tile URL is empty; showing OpenStreetMap.');
		}
		else if (!engines[provider]) {
			provider = 'osm';
			fallback = jawnosT('The saved map is unavailable; showing OpenStreetMap.');
		}
		select.val(provider);
	}
	weatherRadarApplyProvider(R, data || R.continent || {});
	if (fallback) { $w.find('#weather_radar_status').text(fallback); }
}

function weatherRadarApplyProvider(R, data) {
	if (!R || !R.map) { return; }
	var $w = R.win;
	var key = $w.find('#weather_radar_basemap').val() || 'none';
	data = data || {};
	R.map.setProvider(key, data.custom_url || '', data.keys || {});
	var p = window.jawnosMap.providers[key] || {};
	var needs = p.needs;
	var note = '';
	if (needs === 'key' && !(data.keys && data.keys[key])) {
		note = jawnosT('Set this service\'s key under Configure \u2192 Plat \u2192 Maps.');
	}
	else if (needs === 'url' && !(data.custom_url || '')) {
		note = jawnosT('Paste the service\'s tile URL under Configure \u2192 Plat \u2192 Maps.');
	}
	$w.find('#weather_radar_status').text(note);
}

// ---- tile layers ------------------------------------------------------------

function weatherRadarTileLat(y, n) {
	return Math.atan(Math.sinh(Math.PI * (1 - 2 * y / n))) * 180 / Math.PI;
}

function weatherRadarLatTileY(lat, n) {
	var s = Math.sin(lat * Math.PI / 180);
	return (0.5 - Math.log((1 + s) / (1 - s)) / (4 * Math.PI)) * n;
}

function weatherRadarImage(url, R) {
	if (!url) { return null; }
	var image = R.tileCache[url];
	if (image !== undefined) { return image; }
	if (R.tileCount > 240) {
		R.tileCache = {};
		R.tileCount = 0;
	}
	image = new Image();
	R.tileCache[url] = image;
	R.tileCount++;
	image.onload = function() { weatherRadarSafeDraw(R); };
	image.onerror = function() { R.tileCache[url] = null; };
	image.src = url;
	return image;
}

function weatherRadarRadarUrl(z, x, y, R) {
	if (!R || !R.frames) { return ''; }
	if (R.frames.local) {
		return '/radar/' + R.frames.time + '/' + z + '/' + x + '/' + y + '.png';
	}
	return R.frames.host + R.frames.path + '/256/' + z + '/' + x + '/' + y + '/2/1_1.png';
}

function weatherRadarDrawTileLayer(ctx, map, spec, R) {
	var view = map.view();
	var z = Math.min(Math.round(view.z), spec.maxZ || 12);
	if (spec.radar && R.frames && R.frames.local) {
		z = R.frames.z || spec.maxZ || 7;
	}
	var n = Math.pow(2, z);
	var bounds = map.viewBounds();
	var latNorth = Math.max(-85.0511, Math.min(85.0511, bounds.nw.lat));
	var latSouth = Math.max(-85.0511, Math.min(85.0511, bounds.se.lat));
	var y0 = Math.floor(weatherRadarLatTileY(latNorth, n));
	var y1 = Math.floor(weatherRadarLatTileY(latSouth, n));
	var lonWest = bounds.nw.lon;
	var lonEast = bounds.se.lon;
	if (lonEast < lonWest) { lonEast += 360; }
	var x0 = Math.floor((lonWest + 180) / 360 * n);
	var x1 = Math.floor((lonEast + 180) / 360 * n);
	if ((x1 - x0 + 1) * (y1 - y0 + 1) > 400) { return; }
	for (var ty = y0; ty <= y1; ty++) {
		if (ty < 0 || ty >= n) { continue; }
		for (var tx = x0; tx <= x1; tx++) {
			var wx = ((tx % n) + n) % n;
			var url = spec.radar ? weatherRadarRadarUrl(z, wx, ty, R)
				: spec.url.replace('{z}', z).replace('{x}', wx).replace('{y}', ty);
			var image = weatherRadarImage(url, R);
			if (!image || !image.complete || !image.naturalWidth) { continue; }
			var lonW = tx / n * 360 - 180;
			var lonE = (tx + 1) / n * 360 - 180;
			var north = weatherRadarTileLat(ty, n);
			var south = weatherRadarTileLat(ty + 1, n);
			var topLeft = map.project(north, lonW);
			var bottomRight = map.project(south, lonE);
			ctx.save();
			ctx.globalAlpha = spec.opacity || 0.7;
			try { ctx.drawImage(image, topLeft[0], topLeft[1], bottomRight[0] - topLeft[0], bottomRight[1] - topLeft[1]); } catch (e) {}
			ctx.restore();
		}
	}
}

// The radar timeline is three sources in one list: the recorded frames the
// house server keeps (24 h by default), the live RainViewer frames for the last
// two hours and its short nowcast, and hourly model rain from Open-Meteo for the
// forecast part. Live frames win over a recorded frame at the same time because
// they cover the whole view, not only the recorded window.
function weatherRadarTimelineLoad(force, R) {
	if (!R.layers.precipitation) { return; }
	var now = Date.now();
	if (!force && R.timeline.length && now - R.framesAt < 10 * 60 * 1000) { return; }
	R.framesLoading = true;
	var pending = 2;
	var finished = function() {
		if (--pending > 0) { return; }
		R.framesLoading = false;
		weatherRadarMergeRadarFrames(R);
	};
	$.ajax({
		url: '/manager/weather/radar_frames',
		type: 'GET',
		dataType: 'json',
		timeout: 15000,
		success: function(state) {
			R.archive = state || {};
			R.archiveAt = Date.now();
			if (R.archive.forecast) { weatherRadarForecastLoad(false, R); }
			finished();
		},
		error: function() {
			R.archive = { frames: [], z: 7 };
			weatherRadarForecastLoad(false, R);
			finished();
		}
	});
	$.ajax({
		url: 'https://api.rainviewer.com/public/weather-maps.json',
		type: 'GET',
		dataType: 'json',
		timeout: 15000,
		success: function(response) {
			R.liveFrames = weatherRadarLiveFramesFrom(response);
			finished();
		},
		error: function() {
			R.liveFrames = [];
			finished();
		}
	});
}

function weatherRadarLiveFramesFrom(response) {
	var host = (response && response.host) || 'https://tilecache.rainviewer.com';
	var radar = (response && response.radar) || {};
	var frames = [];
	var seen = {};
	var add = function(list, forecast) {
		(list || []).forEach(function(frame) {
			if (!frame || !frame.path || !frame.time || seen[frame.time]) { return; }
			seen[frame.time] = 1;
			frames.push({ time: Number(frame.time), path: String(frame.path), host: host, forecast: !!forecast, local: false });
		});
	};
	add(radar.past, false);
	add(radar.nowcast, true);
	frames.sort(function(a, b) { return a.time - b.time; });
	return frames;
}

function weatherRadarMergeRadarFrames(R) {
	var frames = [];
	var seen = {};
	(R.liveFrames || []).forEach(function(frame) {
		if (!frame || seen[frame.time]) { return; }
		seen[frame.time] = 1;
		frames.push(frame);
	});
	var archive = (R.archive && R.archive.frames) || [];
	var z = (R.archive && R.archive.z) || 7;
	// The archive is recorded around the home plate. A place far from it would
	// draw the wrong ground for old frames, so it gets its live two hours only.
	R.archiveNote = '';
	var useArchive = true;
	var st = weatherState(R.win);
	var loc = st && st.weatherLastLocation;
	if (archive.length && R.archive.center && loc) {
		var dlat = Math.abs(Number(loc.lat) - Number(R.archive.center.lat));
		var dlon = Math.abs(Number(loc.lon) - Number(R.archive.center.lon));
		if (dlon > 180) { dlon = 360 - dlon; }
		useArchive = dlat <= 6 && dlon <= 6;
	}
	if (!useArchive) {
		archive = [];
		R.archiveNote = jawnosT('The recorded day is around the home plate; this place shows the live two hours.');
	}
	archive.forEach(function(frame) {
		if (!frame || !frame.time || seen[frame.time]) { return; }
		seen[frame.time] = 1;
		frames.push({ time: Number(frame.time), local: true, z: z, forecast: false });
	});
	frames.sort(function(a, b) { return a.time - b.time; });
	R.radarFrames = frames;
	weatherRadarTimelineBuild(R);
}

function weatherRadarTimelineBuild(R) {
	var frames = (R.radarFrames || []).slice();
	var lastRadar = frames.length ? frames[frames.length - 1].time : 0;
	var model = (R.model && R.model.frames) || [];
	model.forEach(function(frame) {
		var time = Date.parse(String(frame.time) + 'Z') / 1000;
		if (!isFinite(time) || time <= lastRadar) { return; }
		frames.push({ time: time, model: true, values: frame.values, forecast: true });
	});
	frames.sort(function(a, b) { return a.time - b.time; });
	var keep = R.modelFrame ? R.modelFrame.time
		: (R.frames ? R.frames.time : null);
	R.timeline = frames;
	R.framesAt = Date.now();
	var index = -1;
	if (keep !== null) {
		for (var i = 0; i < frames.length; i++) {
			if (frames[i].time >= keep) { index = i; break; }
		}
	}
	if (index < 0) {
		var seconds = Date.now() / 1000;
		for (var j = 0; j < frames.length; j++) {
			if (frames[j].time <= seconds) { index = j; }
		}
		if (index < 0) { index = 0; }
	}
	weatherRadarFrameSelect(index, true, R);
	weatherRadarTimelineRefresh(R);
	weatherRadarLegend(R);
	weatherRadarSafeDraw(R);
}

function weatherRadarForecastLoad(force, R) {
	if (!R.layers.precipitation) { return; }
	if (R.archive && R.archive.forecast === 0) { return; }
	var st = weatherState(R.win);
	var loc = st && st.weatherLastLocation;
	if (!loc) { return; }
	var lat = Number(loc.lat);
	var lon = Number(loc.lon);
	if (!isFinite(lat) || !isFinite(lon)) { return; }
	var key = lat.toFixed(3) + ',' + lon.toFixed(3);
	if (R.modelLoading && !force && key === R.modelKey) { return; }
	if (!force && key === R.modelKey && R.model && Date.now() - R.modelAt < 30 * 60 * 1000) { return; }
	R.modelKey = key;
	R.modelLoading = true;
	var seq = ++R.modelSeq;
	$.ajax({
		url: '/manager/weather/radar_forecast',
		type: 'GET',
		data: { lat: lat, lon: lon },
		dataType: 'json',
		timeout: 30000,
		success: function(response) {
			if (seq !== R.modelSeq) { return; }
			R.modelLoading = false;
			R.model = response || null;
			R.modelAt = Date.now();
			R.modelNote = (response && response.note) || '';
			R.modelFrame = null;
			weatherRadarTimelineBuild(R);
		},
		error: function() {
			if (seq !== R.modelSeq) { return; }
			R.modelLoading = false;
			R.model = null;
			R.modelNote = jawnosT('The model rain forecast is unavailable right now.');
			weatherRadarTimelineBuild(R);
		}
	});
}

function weatherRadarFrameSelect(index, quiet, R) {
	if (!R.timeline.length) { return; }
	index = Math.max(0, Math.min(R.timeline.length - 1, parseInt(index, 10) || 0));
	var frame = R.timeline[index];
	R.frameIndex = index;
	if (frame.model) {
		R.frames = null;
		R.modelFrame = frame;
	}
	else {
		R.modelFrame = null;
		R.frames = {
			host: frame.host, path: frame.path, time: frame.time,
			forecast: !!frame.forecast, local: !!frame.local, z: frame.z
		};
	}
	var $w = R.win;
	var label = weatherTime(frame.time * 1000)
		+ (frame.model ? ' · ' + jawnosT('Model forecast') : (frame.forecast ? ' · ' + jawnosT('Forecast') : ''));
	$w.find('#weather_radar_time').val(index).attr('aria-valuetext', label);
	$w.find('#weather_radar_time_label').text(label);
	if (!quiet) {
		weatherRadarLegend(R);
		weatherRadarSafeDraw(R);
	}
}

function weatherRadarTimelineRefresh(R) {
	var $w = R.win;
	var frames = R.timeline || [];
	var n = frames.length;
	$w.find('#weather_radar_time').attr('max', n ? n - 1 : 0).prop('disabled', n < 2);
	$w.find('#weather_radar_play').prop('disabled', n < 2);
	$w.find('#weather_radar_timeline, #weather_radar_range_note')
		.toggleClass('weather_radar_hidden', !R.layers.precipitation);
	if (!n) {
		$w.find('#weather_radar_range_note').text(R.framesLoading
			? jawnosT('Loading radar…')
			: jawnosT('Rain radar is unavailable right now.'));
		return;
	}
	var past = [], forecast = [], model = [];
	for (var i = 0; i < frames.length; i++) {
		if (frames[i].model) { model.push(frames[i]); }
		else if (frames[i].forecast) { forecast.push(frames[i]); }
		else { past.push(frames[i]); }
	}
	var minutes = function(list) {
		if (!list.length) { return 0; }
		return Math.max(0, Math.round((list[list.length - 1].time - list[0].time) / 60));
	};
	var bits = [];
	if (past.length) {
		var pastMinutes = minutes(past);
		bits.push(pastMinutes >= 120
			? jawnosT('Past {0} h', (pastMinutes / 60).toFixed(1))
			: jawnosT('Past {0} min', pastMinutes));
	}
	if (model.length) {
		bits.push(jawnosT('Forecast {0} h (model)', Math.round(minutes(model) / 60)));
	}
	else if (forecast.length) {
		bits.push(jawnosT('Forecast {0} min', minutes(forecast)));
	}
	else if (R.modelNote) {
		bits.push(R.modelNote);
	}
	else {
		bits.push(jawnosT('No forecast frames from this source right now.'));
	}
	if (R.archiveNote) { bits.push(R.archiveNote); }
	$w.find('#weather_radar_range_note').text(bits.join(' · '));
}

function weatherRadarStopPlay(el) {
	var R = weatherRadarState(el);
	if (!R) { return; }
	if (R.playTimer) { clearInterval(R.playTimer); R.playTimer = null; }
	R.win.find('#weather_radar_play').text(jawnosT('Play'));
}

// ---- the aurora grid --------------------------------------------------------

function weatherRadarAuroraLoad(force, R) {
	if (!R.layers.magnetic) { return; }
	if (!force && R.aurora && Date.now() - R.auroraAt < 30 * 60 * 1000) { return; }
	$.ajax({
		url: 'https://services.swpc.noaa.gov/json/ovation_aurora_latest.json',
		type: 'GET',
		dataType: 'json',
		timeout: 20000,
		success: function(response) {
			weatherRadarAuroraBuild(response, R);
			R.auroraAt = Date.now();
			weatherRadarLegend(R);
			weatherRadarSafeDraw(R);
		},
		error: function() {
			weatherRadarLegend(R, jawnosT('The aurora forecast is unavailable right now.'));
		}
	});
}

function weatherRadarAuroraBuild(response, R) {
	var coords = (response && response.coordinates) || [];
	if (!coords.length) { return; }
	var canvas = document.createElement('canvas');
	canvas.width = 360;
	canvas.height = 181;
	var ctx = canvas.getContext('2d');
	var image = ctx.createImageData(360, 181);
	for (var i = 0; i < coords.length; i++) {
		var point = coords[i] || [];
		var lon = Number(point[0]);
		var lat = Number(point[1]);
		var value = Number(point[2]);
		if (!(value > 0) || !isFinite(lon) || !isFinite(lat)) { continue; }
		var px = ((Math.floor(lon) % 360) + 360) % 360;
		var py = 90 - Math.round(lat);
		if (py < 0 || py > 180) { continue; }
		var at = (py * 360 + px) * 4;
		image.data[at] = 70;
		image.data[at + 1] = 235;
		image.data[at + 2] = 140;
		image.data[at + 3] = Math.max(0, Math.min(210, Math.round(value * 3.5)));
	}
	ctx.putImageData(image, 0, 0);
	R.aurora = canvas;
}

function weatherRadarDrawAurora(ctx, map, R) {
	var image = R.aurora;
	if (!image) { return; }
	var height = map.canvas.height;
	var left = map.project(0, -180)[0];
	var right = map.project(0, 180)[0];
	if (!(right > left)) { return; }
	var northLimit = 85.0511;
	for (var i = 0; i < 180; i++) {
		var latA = Math.max(-northLimit, Math.min(northLimit, -90 + i));
		var latB = Math.max(-northLimit, Math.min(northLimit, -89 + i));
		if (latB === latA) { continue; }
		var top = map.project(latB, 0)[1];
		var bottom = map.project(latA, 0)[1];
		if (bottom < 0 || top > height) { continue; }
		ctx.save();
		ctx.globalAlpha = 0.8;
		try { ctx.drawImage(image, 0, 90 - latB, 360, 1, left, top, right - left, bottom - top); } catch (e) {}
		ctx.restore();
	}
}

// ---- wind arrows ------------------------------------------------------------

function weatherRadarWindLoad(force, R) {
	if (!R.layers.winds || !R.map) { return; }
	var bounds = R.map.viewBounds();
	var latNorth = Math.min(80, bounds.nw.lat);
	var latSouth = Math.max(-80, bounds.se.lat);
	var lonWest = bounds.nw.lon;
	var lonEast = bounds.se.lon;
	if (lonEast < lonWest) { lonEast += 360; }
	if (!(latNorth > latSouth)) { return; }
	var columns = 7, rows = 5, points = [];
	for (var r = 0; r < rows; r++) {
		for (var c = 0; c < columns; c++) {
			var lat = latSouth + (latNorth - latSouth) * (r + 0.5) / rows;
			var lon = lonWest + (lonEast - lonWest) * (c + 0.5) / columns;
			lon = ((lon + 180) % 360 + 360) % 360 - 180;
			points.push({ lat: lat, lon: lon });
		}
	}
	var key = points.map(function(p) { return p.lat.toFixed(2) + ',' + p.lon.toFixed(2); }).join(';');
	if (!force && key === R.windKey && Date.now() - R.windAt < 10 * 60 * 1000) { return; }
	R.windKey = key;
	var lats = points.map(function(p) { return p.lat.toFixed(3); }).join(',');
	var lons = points.map(function(p) { return p.lon.toFixed(3); }).join(',');
	$.ajax({
		url: 'https://api.open-meteo.com/v1/forecast?latitude=' + lats + '&longitude=' + lons
			+ '&current=wind_speed_10m,wind_direction_10m',
		type: 'GET',
		dataType: 'json',
		timeout: 15000,
		success: function(response) {
			var list = response instanceof Array ? response : [response];
			var out = [];
			for (var i = 0; i < list.length && i < points.length; i++) {
				var current = list[i] && list[i].current;
				if (!current) { continue; }
				out.push({
					lat: points[i].lat,
					lon: points[i].lon,
					speed: Number(current.wind_speed_10m),
					direction: Number(current.wind_direction_10m)
				});
			}
			R.wind = { points: out, at: Date.now() };
			R.windAt = Date.now();
			weatherRadarLegend(R);
			weatherRadarSafeDraw(R);
		},
		error: function() {
			weatherRadarLegend(R, jawnosT('The wind arrows are unavailable right now.'));
		}
	});
}

function weatherRadarDrawWinds(ctx, map, R) {
	if (!R.wind) { return; }
	var width = map.canvas.width, height = map.canvas.height;
	for (var i = 0; i < R.wind.points.length; i++) {
		var point = R.wind.points[i];
		var screen = map.project(point.lat, point.lon);
		if (screen[0] < -20 || screen[0] > width + 20 || screen[1] < -20 || screen[1] > height + 20) { continue; }
		var speed = isFinite(point.speed) ? point.speed : 0;
		var theta = ((isFinite(point.direction) ? point.direction : 0) + 180) * Math.PI / 180;
		var dx = Math.sin(theta), dy = Math.cos(theta);
		var length = 8 + Math.min(60, speed) * 0.32;
		var x1 = screen[0] - dx * length / 2, y1 = screen[1] - dy * length / 2;
		var x2 = screen[0] + dx * length / 2, y2 = screen[1] + dy * length / 2;
		var hue = 210 - Math.min(80, speed) * 1.6;
		ctx.save();
		ctx.strokeStyle = 'hsla(' + hue + ',85%,38%,0.92)';
		ctx.fillStyle = ctx.strokeStyle;
		ctx.lineWidth = 1.6;
		ctx.beginPath();
		ctx.moveTo(x1, y1);
		ctx.lineTo(x2, y2);
		ctx.stroke();
		ctx.beginPath();
		ctx.moveTo(x2, y2);
		ctx.lineTo(x2 - dx * 5 - dy * 3.2, y2 - dy * 5 + dx * 3.2);
		ctx.lineTo(x2 - dx * 5 + dy * 3.2, y2 - dy * 5 - dx * 3.2);
		ctx.closePath();
		ctx.fill();
		ctx.restore();
	}
}

// ---- the draw hook ----------------------------------------------------------

// The model field is a coarse heat field, not radar tiles: one soft circle for
// each grid point, coloured by millimetres per hour. The grid is 17x17 at a
// quarter degree, so it covers the view around the weather place.
function weatherRadarDrawModel(ctx, map, R) {
	var grid = R.model;
	var frame = R.modelFrame;
	if (!grid || !frame || !grid.center || !frame.values) { return; }
	var max = Number(grid.max) || 0;
	if (!(max > 0)) { return; }
	var cols = Number(grid.cols) || 0;
	var rows = Number(grid.rows) || 0;
	var step = Number(grid.step) || 0;
	if (!(cols > 0 && rows > 0 && step > 0)) { return; }
	var width = map.canvas.width, height = map.canvas.height;
	for (var r = 0; r < rows; r++) {
		for (var c = 0; c < cols; c++) {
			var value = Number(frame.values[r * cols + c]);
			if (!(value > 0.02)) { continue; }
			var lat = grid.center.lat + (r - (rows - 1) / 2) * step;
			var lon = grid.center.lon + (c - (cols - 1) / 2) * step;
			var screen = map.project(lat, lon);
			if (screen[0] < -60 || screen[0] > width + 60 || screen[1] < -60 || screen[1] > height + 60) { continue; }
			var next = map.project(lat, lon + step);
			var radius = Math.max(4, Math.min(44, Math.abs(next[0] - screen[0]) * 0.85));
			var level = Math.min(1, value / max);
			var hue = 220 - 180 * level;
			ctx.save();
			ctx.fillStyle = 'hsla(' + hue + ',85%,55%,0.5)';
			ctx.beginPath();
			ctx.arc(screen[0], screen[1], radius, 0, Math.PI * 2);
			ctx.fill();
			ctx.restore();
		}
	}
}

function weatherRadarDrawOverlays(R) {
	if (!R || !R.map) { return; }
	var map = R.map;
	var ctx = map.canvas.getContext('2d');
	var order = ['snow', 'temperature', 'smoke', 'clouds', 'precipitation'];
	for (var i = 0; i < order.length; i++) {
		var name = order[i];
		if (!R.layers[name]) { continue; }
		var spec = WEATHER_RADAR_LAYERS[name];
		if (spec.radar) {
			if (R.modelFrame) { weatherRadarDrawModel(ctx, map, R); }
			else if (R.frames) { weatherRadarDrawTileLayer(ctx, map, spec, R); }
			continue;
		}
		weatherRadarDrawTileLayer(ctx, map, spec, R);
	}
	if (R.layers.magnetic) { weatherRadarDrawAurora(ctx, map, R); }
	if (R.layers.winds) { weatherRadarDrawWinds(ctx, map, R); }
}

// ---- the switches -----------------------------------------------------------

$(document).on('change', '#weather_radar_layers input', function() {
	var R = weatherRadarState(this);
	if (!R) { return; }
	var name = $(this).attr('data-layer') || '';
	R.layers[name] = this.checked;
	if (this.checked) {
		if (name === 'precipitation') { weatherRadarTimelineLoad(false, R); }
		if (name === 'magnetic') { weatherRadarAuroraLoad(false, R); }
		if (name === 'winds') { weatherRadarWindLoad(false, R); }
	}
	else if (name === 'precipitation') {
		weatherRadarStopPlay(R.win);
	}
	weatherRadarTimelineRefresh(R);
	weatherRadarLegend(R);
	weatherRadarDraw(R);
});

$(document).on('input change', '#weather_radar_time', function() {
	var R = weatherRadarState(this);
	if (!R) { return; }
	weatherRadarStopPlay(R.win);
	weatherRadarFrameSelect(parseInt(this.value, 10), false, R);
});

$(document).on('click', '#weather_radar_play', function() {
	var R = weatherRadarState(this);
	if (!R) { return; }
	if (R.playTimer) { weatherRadarStopPlay(R.win); return; }
	if (R.timeline.length < 2) { return; }
	$(this).text(jawnosT('Pause'));
	R.playTimer = setInterval(function() {
		if (R.timeline.length < 2 || !R.win.find('.weather_radar_canvas').length) { weatherRadarStopPlay(R.win); return; }
		weatherRadarFrameSelect((R.frameIndex + 1) % R.timeline.length, false, R);
	}, 520);
});

$(document).on('change', '#weather_radar_basemap', function() {
	var R = weatherRadarState(this);
	if (!R) { return; }
	weatherRadarApplyProvider(R, R.continent || {});
});

function weatherRadarLegend(R, message) {
	if (!R) { return; }
	var $w = R.win;
	var bits = [];
	if (message) { bits.push(message); }
	else {
		if (R.layers.precipitation) {
			if (R.modelFrame) {
				var modelMax = Number(R.model && R.model.max) || 0;
				bits.push(jawnosT('Model rain {0}', weatherTime(R.modelFrame.time * 1000))
					+ (modelMax > 0 ? ' · ' + jawnosT('up to {0} mm/h', modelMax) : ''));
			}
			else {
				var label = '';
				if (R.frames) {
					label = weatherTime(R.frames.time * 1000) + (R.frames.forecast ? ' · ' + jawnosT('Forecast') : '');
				}
				bits.push(R.frames ? jawnosT('Radar {0}', label) : jawnosT('Loading radar\u2026'));
			}
		}
		if (R.layers.clouds) { bits.push(jawnosT('Cloud fraction')); }
		if (R.layers.temperature) { bits.push(jawnosT('Land surface temperature')); }
		if (R.layers.snow) { bits.push(jawnosT('Snow cover')); }
		if (R.layers.smoke) { bits.push(jawnosT('Aerosol (smoke and haze)')); }
		if (R.layers.magnetic) { bits.push(jawnosT('Aurora probability')); }
		if (R.layers.winds) { bits.push(jawnosT('Wind arrows')); }
	}
	$w.find('#weather_radar_legend').text(bits.join(' \u00b7 '));
}

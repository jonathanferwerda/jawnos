/* [[js-split]]
   travel.js is part 1. The rest live in travel/ in name order:
     01_map_render_points.js - map render, plates, viewer, GPS and navigation
     02_maps_config_guess.js - delete map, providers, config, guess and site type
     03_near3d.js - the long press's three.js model of the maps and places
     04_globe.js - the same ground on Cesium's globe
     05_basemap.js - the same ground on the house's own PMTiles street map
     06_world.js - the same ground as a walkable A-Frame world, with its pictures
     07_libs.js - installing a view's library from the note that names it
     08_compass.js - the compass rose in the map's corner
     09_legend.js - the scale legend in the map's bottom left
     10_ai_panel.js - the Travel AI panel: ask about the ground on screen
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// One window per copy. A Travel desk may hold several Travel windows; each owns
// its map engine, its view, its near strip and its overlay (3D, globe, street
// map, world), keyed by the `.wind` id. Shared truth stays shared: the
// person's settings (the remembered view, the hidden maps, the provider and its
// keys) and the server's map records. Two windows render that truth; they do
// not own two copies of the ground.
var travelWindows = {};
var travelWindowCurrent = '';
// The window layer closes a page-wide `travelMap` name (windows/03_stack.js)
// rather than a window slot. Keep that name pointing at the one window's map,
// so a lone window still lets go of its GL renderer when it closes; with two
// windows it stays null and the page owns both engines.
var travelMap = null;
// The same for the "has this window framed its view yet?" flag the page helper
// reads: a lone window mirrors it, two windows keep it false.
var travelFramed = false;
// The nearby-media answer is keyed by ground and is the same for every window;
// the per-window lists and scopes below are what each window draws from it.
var travelNearCache = {};
// A script (MapLibre, PMTiles, A-Frame) is loaded once for the page.
var travelBasemapRan = {};

function travelNewState() {
	return {
		id: '',
		map: null,
		framed: false,
		pendingMap: undefined,
		allMaps: [],
		hiddenMaps: [],
		anchorMap: '',
		viewSave: null,
		lookTimer: null,
		lookSent: '',
		basePoints: [],
		placeGroups: [],
		plateList: [],
		platesCache: {},
		platesTimer: null,
		guessBusy: 0,
		guessAt: 0,
		guessTimer: null,
		data: {},
		viewMenuAt: null,
		streetPreviewAt: null,
		plateSearch: null,
		nearLists: {},
		nearScopes: {},
		near3d: null,
		near3dLoading: false,
		globe: null,
		globeLoading: false,
		globeCss: false,
		basemap: null,
		basemapLoading: false,
		basemapCss: false,
		basemapProtocol: false,
		basemapProtocolHost: null,
		world: null,
		worldLoading: false
	};
}

// ---- resolving the `.wind` -------------------------------------------------
// An element, a jQuery object, a `window_<stamp>` id or a bare stamp all name
// the same window. The `.wind` id is unique for the page's life, so it is the
// key every per-window slot below uses.
function travelWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' && el) {
		var by_id = document.getElementById(el) || document.getElementById('window_' + el);
		if (by_id) { node = by_id; }
	}
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	var script = document.currentScript;
	if (script && script.closest) {
		var own = script.closest('.wind');
		if (own) { return $(own); }
	}
	return $();
}

function travelFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="travel"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="travel"]').last();
}

// A restore appends the window and then calls the viewer; prefer a Travel
// window that has not been bound yet, then the one in front.
function travelResolveWindow(el) {
	var w = travelWind(el);
	if (w.length) { return w; }
	if (el === undefined) {
		// A restore appends the window and then calls the viewer: an unbound
		// window is the one that call is for, even if another was bound last.
		var unready = $('.wind[app="travel"]').filter(function() {
			return $(this).find('[id="travel"]').length && !$(this).data('travel_bound');
		});
		if (unready.length) { return unready.last(); }
		if (travelWindowCurrent) {
			var current = document.getElementById(travelWindowCurrent);
			if (current) { return $(current); }
		}
	}
	return travelFrontWindow();
}

function travelWindowId(el) {
	var w = travelResolveWindow(el);
	return w.length ? String(w.attr('id') || '') : '';
}

// The slot for one window. A single window behaves exactly as it did; every
// later window starts fresh.
function travelWindowSlot(id) {
	id = String(id || '');
	if (!Object.prototype.hasOwnProperty.call(travelWindows, id)) {
		travelWindows[id] = travelNewState();
		travelWindows[id].id = id;
	}
	return travelWindows[id];
}

// Make `win` the window the scoped helpers read. Every entry point binds before
// it renders; the `.wind` id key is what keeps two windows' targets apart.
function travelWindowBind(win) {
	var w = travelResolveWindow(win);
	travelWindowCurrent = w.length ? String(w.attr('id') || '') : '';
	var slot = travelWindowCurrent ? travelWindows[travelWindowCurrent] : null;
	travelMap = ($('.wind[app="travel"]').length <= 1 && slot && slot.map) ? slot.map : null;
	travelFramed = ($('.wind[app="travel"]').length <= 1 && slot) ? !!slot.framed : false;
	return w;
}

function travelState(win) {
	if (win === undefined) { return travelWindowCurrent ? travelWindowSlot(travelWindowCurrent) : null; }
	var id = travelWindowId(win);
	return id ? travelWindowSlot(id) : null;
}

// A scoped lookup for one window. An id is rewritten to an attribute selector
// so a second window carrying the same inner id is not confused with the first.
function travelPick(win, selector) {
	var w = (win && win.jquery) ? win : travelWind(win);
	if (!w.length && typeof win === 'string' && win) { w = $('#' + win); }
	if (!w.length) { return $(); }
	var scoped = String(selector || '').replace(/#([A-Za-z0-9_\-]+)/g, '[id="$1"]');
	return w.find(scoped);
}

function travelForEachWindow(visit) {
	$('.wind[app="travel"]').each(function() { visit($(this)); });
}

$(document).on('click', '#travel_toggle', function() {
	travelToggle();
});

function travelToggle(el) {
	var win = (el && typeof travelWind === 'function') ? travelWind(el) : $();
	var ts = Date.now();
	if ($('.now').attr('presence') == 'not') {
		ts = timestamp; 
	}
	var url = '/manager/travel';
	$.ajax({
		url: url,
		type: 'GET',
		data: { window_maker: 'yes', timestamp: ts },
		success: function(response) {
			var id = (typeof windowMaker === 'function') ? windowMaker(response, null, win.length ? win : null) : '';
			var w = id ? $('#' + id) : travelResolveWindow();
			travelViewer({ timestamp: ts }, w);
		}, error: function (response) {  }
	});
}


// The travel map is drawn by jawnosMap (public/js/manager/mapengine.js): a pan-able
// viewport that shows every measured map we have, each placed by the georeference it
// carries (its home_plate pixel and scale bar), over an optional tile layer from a
// chosen provider, with the continent points and the machine's current position on
// top. Drag to pan; wheel or pinch to zoom.

// The remembered view is one person's setting, shared by every window: the last
// window to settle writes it. The pan and zoom each window holds now is its own
// until then.
function travelViewPersist(win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (!st || !st.map) { return; }
	var v = st.map.view();
	settingSetter({ 'app': 'travel', 'setting': 'map_view', 'value': JSON.stringify({ lat: v.lat, lon: v.lon, z: v.z }) });
}

// Every piece of ground the map settles on is remembered as a look: one cache
// row per tile cell, kept for a year and refreshed whenever the same ground is
// looked at again. The server names the cell; the client only hands it the
// bounds the view is showing. A pause in the pan is one look, not one per
// frame, and a look already sent for this cell is not sent again until the
// person moves on.
function travelLookSave(win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (!st || !st.map || !w.length) { return; }
	var b = st.map.viewBounds ? st.map.viewBounds() : null;
	if (!b || !b.nw || !b.se) { return; }
	var v = st.map.view();
	var key = [b.nw.lat, b.nw.lon, b.se.lat, b.se.lon, v.z].map(function (n) { return (+n).toFixed(3); }).join(',');
	if (st.lookSent === key) { return; }
	st.lookSent = key;
	$.ajax({
		url: '/manager/travel/look',
		type: 'POST',
		data: {
			nw_lat: b.nw.lat, nw_lon: b.nw.lon,
			se_lat: b.se.lat, se_lon: b.se.lon,
			z: v.z,
			provider: travelPick(w, '.travel_provider').val() || '',
			timestamp: Date.now()
		},
		error: function() { if (st.lookSent === key) { st.lookSent = ''; } }
	});
}

// The canvas is found by its class, not its id: two windows carry the same
// inner ids, and create() takes the id only long enough to find the element.
function travelCanvas(win) {
	var w = typeof win === 'string' ? $('#' + win) : win;
	var canvas = travelPick(w, '.travel_campus');
	if (!canvas.length) { canvas = travelPick(w, '#travel_campus'); }
	return canvas.length ? canvas.first() : $();
}

function travelMapEngine(win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	var canvas_el = travelCanvas(w);
	var canvas = canvas_el.length ? canvas_el[0] : null;
	if (!st || !canvas || !window.jawnosMap) { return null; }
	if (st.map && st.map.canvas === canvas) { return st.map; }
	// where the map was left last time, so opening Travel returns to that ground
	var saved = {};
	try { saved = JSON.parse(canvas.getAttribute('view') || '{}') || {}; } catch (e) { saved = {}; }
	// a fresh canvas (the window was reopened) needs a fresh engine; the old one
	// may still hold a MapLibre backdrop, so let it go before replacing it
	if (st.map && st.map.canvas !== canvas && typeof st.map.destroy === 'function') {
		try { st.map.destroy(); } catch (e) {}
	}
	var base_id = String(canvas.id || 'travel_campus');
	var stamp = String(w.attr('timestamp') || '').replace(/[^A-Za-z0-9_\-]/g, '');
	// create() resolves its element by id, so it gets a per-window id for the
	// moment of the call. The canvas keeps the base id afterwards: a shared
	// helper that asks whether a Travel map is on the page still finds it.
	if (stamp) { canvas.id = 'travel_campus_' + stamp; }
	st.map = window.jawnosMap.create(canvas.id, {
		lat: saved.lat,
		lon: saved.lon,
		z: (typeof saved.z === 'number') ? saved.z : 16,
		width: function() { return travelCanvas(w).parent().width() || 640; },
		height: function() {
			var wrap = travelPick(w, '#travel_map_wrap')[0] || null;
			return Math.max(220, Math.round(wrap ? wrap.clientHeight : ($(window).height() * 0.6)));
		},
		// The house's own vector basemap shares this chunk's loader, style and
		// archive-header reader rather than installing a second copy. The engine
		// owns the view; MapLibre is only the ground underneath it.
		vector: {
			load: function(done) { travelBasemapLoad(done); },
			register: function() { travelBasemapRegister(); },
			maxZoom: function(url, done) { travelBasemapMaxZoom(url, done); },
			style: function(maxzoom) { return travelBasemapStyle(maxzoom); },
			url: '/manager/travel/basemap'
		},
		onStatus: function(text) { travelPick(w, '#travel_map_status').text(text || ''); }
	});
	canvas.id = base_id;
	var map = st.map;
	travelMap = ($('.wind[app="travel"]').length <= 1) ? map : null;
	// a tap on a place opens its appointment window; a numbered one unfolds its list
	map.onMarkerClick(function(pt, sx, sy) { jawnosMarkerTapped(pt, sx, sy, map.canvas); });
	// a single tap asks for the pictures taken on the ground the map is showing
	map.onMapClick(function(lat, lon) { travelNearShow(lat, lon, w); });
	// a still long press asks which view to open: the street-level preview, a 3D
	// model of the measured maps and the places near them, or a globe
	map.onLongPress(function(lat, lon, sx, sy) { travelViewMenu(lat, lon, sx, sy, w); });
	// a right-click on a guessed gap offers to drop it (so the hat may fill that
	// ground afresh); anywhere else the engine leaves the event alone
	map.onMapContext(function(m, sx, sy) {
		if (!m || !m.guess) { return 0; }
		jawnosGuessMenu(m, sx, sy, map.canvas);
		return 1;
	});
	map.onChange(jawnosMarkerListHide);
	// plates are areas now, not only points: draw their ground under the pins
	map.onDraw(function() { travelPlateAreasDraw(w); });
	// the scale legend moves with the same view, in the map's bottom left
	map.onDraw(function() { travelLegendDraw(w); });
	travelLegendDraw(w);
	// remember the pan and zoom (after the move settles) so the next open starts here
	map.onChange(function() {
		clearTimeout(st.viewSave);
		st.viewSave = setTimeout(function() { travelViewPersist(w); }, 700);
	});
	// and remember the ground itself as a look, once the view settles
	map.onChange(function() {
		clearTimeout(st.lookTimer);
		st.lookTimer = setTimeout(function() { travelLookSave(w); }, 1200);
	});
	// home plates are fetched for the ground on screen, after the view settles
	map.onChange(function() {
		clearTimeout(st.platesTimer);
		st.platesTimer = setTimeout(function() { travelPlatesLoad(w); }, 500);
	});
	// with the hat on, a pause in the pan asks for the empty ground on screen to
	// be guessed (the server decides what is empty; a guess only ever shows where
	// nothing is mapped)
	map.onChange(function() {
		if (travelPick(w, '#travel_guess_gap').attr('status') != 'enabled') { return; }
		clearTimeout(st.guessTimer);
		st.guessTimer = setTimeout(function() { travelGuessCheck(undefined, w); }, 2500);
	});
	st.framed = (typeof saved.lat === 'number' && typeof saved.lon === 'number' && typeof saved.z === 'number');
	if ($('.wind[app="travel"]').length <= 1) { travelFramed = st.framed; }
	return map;
}

// ---- zoom controls --------------------------------------------------------
// The wheel and a pinch zoom the map, and so do these two buttons: a touch
// screen has no wheel, and a press is a control the Guide can learn from Watch
// me.
function travelZoom(step, win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	var map = (st && st.map) || travelMapEngine(w);
	if (!map || typeof map.zoom !== 'function') { return; }
	map.zoom(step);
}
$(document).on('click', '#travel_zoom_in', function(e) { e.preventDefault(); travelZoom(1, this); });
$(document).on('click', '#travel_zoom_out', function(e) { e.preventDefault(); travelZoom(-1, this); });

// ---- nearby media: pictures and videos taken while the house was here ----
// `travelNearCache` (defined above) is the shared answer; the list and the
// scope of the set a window is showing live in that window's slot.
var travelNearPreviewMax = 20;   // previews in the strip; Gallery still opens the whole set

function travelNearOpen(container, index, win) {
	var st = travelState(win);
	var items = (st && st.nearLists[container]) || [];
	if (!items.length || typeof imageViewer !== 'function') { return; }
	var scope = (st && st.nearScopes[container]) || {};
	var near = { lat: scope.lat, lon: scope.lon };
	if (scope.bounds && scope.bounds.nw && scope.bounds.se) {
		near.nw_lat = scope.bounds.nw.lat; near.nw_lon = scope.bounds.nw.lon;
		near.se_lat = scope.bounds.se.lat; near.se_lon = scope.bounds.se.lon;
	}
	// the Gallery filters to the same ground server-side and pages through it, so
	// a view holding hundreds of pictures opens without a huge URL
	imageViewer({ near: near, target: items[index] ? items[index].f : undefined });
}

function travelNearRender(container, items, show_empty, win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (st) { st.nearLists[container] = items; }
	var box = travelPick(w, '#' + container);
	var strip = box.find('.travel_near_strip');
	strip.empty();
	var label = box.find('.travel_near_label');
	if (label.length) {
		label.text(items.length ? jawnosT('Nearby: {0}', items.length) : jawnosT('Nearby'));
		label.css({ cursor: items.length ? 'var(--jawnos-cursor-pointer, pointer)' : 'var(--jawnos-cursor-default, default)', textDecoration: items.length ? 'underline' : 'none' })
			.off('click').on('click', function() { if (items.length) { travelNearOpen(container, 0, w); } });
	}
	if (!items.length) {
		if (!show_empty) { box.hide(); return; }
		strip.html('<span style="font-size:11px;opacity:.7;">' + jawnosT('No pictures taken in this view') + '</span>');
		box.show();
		return;
	}
	var shown = items.slice(0, travelNearPreviewMax);
	$.each(shown, function(i, it) {
		$('<img>').addClass('travel_near_thumb').attr('src', it.thumb_url).attr('alt', it.label || '').attr('title', it.label || '')
			.css({ width: '52px', height: '52px', objectFit: 'cover', borderRadius: '5px', marginRight: '3px', cursor: 'var(--jawnos-cursor-pointer, pointer)', verticalAlign: 'middle', background: '#222' })
			.on('click', function() { travelNearOpen(container, i, w); })
			.appendTo(strip);
	});
	if (items.length > shown.length) {
		$('<span></span>').addClass('travel_near_more').text(jawnosT('+{0} more', items.length - shown.length))
			.css({ fontSize: '11px', opacity: '.8', cursor: 'var(--jawnos-cursor-pointer, pointer)', marginLeft: '6px', verticalAlign: 'middle' })
			.on('click', function() { travelNearOpen(container, 0, w); })
			.appendTo(strip);
	}
	box.show();
}

function travelNearGallery(container, items, win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (st) { st.nearLists[container] = items; }
	var grid = travelPick(w, '#' + container);
	grid.empty();
	if (!items.length) { grid.hide(); return; }
	var shown = items.slice(0, travelNearPreviewMax);
	$.each(shown, function(i, it) {
		$('<img>').addClass('travel_near_grid_thumb').attr('src', it.thumb_url).attr('alt', it.label || '').attr('title', it.label || '')
			.css({ width: '100%', height: '96px', objectFit: 'cover', borderRadius: '5px', cursor: 'var(--jawnos-cursor-pointer, pointer)', background: '#222' })
			.on('click', function() { travelNearOpen(container, i, w); })
			.appendTo(grid);
	});
	if (items.length > shown.length) {
		$('<div></div>').addClass('travel_near_grid_more').text(jawnosT('+{0} more', items.length - shown.length))
			.css({ display: 'flex', alignItems: 'center', justifyContent: 'center', height: '96px', borderRadius: '5px', cursor: 'var(--jawnos-cursor-pointer, pointer)', background: '#222', color: '#ddd', fontSize: '12px' })
			.on('click', function() { travelNearOpen(container, 0, w); })
			.appendTo(grid);
	}
	grid.css('display', 'grid');
}

// The search area is the ground the map is showing, not a fixed circle: only the
// pictures taken inside the current view come back. The route returns the whole
// set (the Gallery opens all of them) and the strip previews the first 20.
function travelNearFetch(lat, lon, bounds, strip_id, gallery_id, show_empty, cb, win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	var data = { lat: lat, lon: lon, limit: 1000 };
	var bkey = '';
	if (bounds && bounds.nw && bounds.se) {
		data.nw_lat = bounds.nw.lat; data.nw_lon = bounds.nw.lon;
		data.se_lat = bounds.se.lat; data.se_lon = bounds.se.lon;
		bkey = [bounds.nw.lat, bounds.nw.lon, bounds.se.lat, bounds.se.lon].map(function(v) { return (+v).toFixed(4); }).join(',');
	}
	var key = lat.toFixed(4) + ',' + lon.toFixed(4) + '|' + bkey;
	var finish = function(items) {
		if (st && strip_id) { st.nearScopes[strip_id] = { lat: lat, lon: lon, bounds: bounds }; travelNearRender(strip_id, items, show_empty, w); }
		if (st && gallery_id) { st.nearScopes[gallery_id] = { lat: lat, lon: lon, bounds: bounds }; travelNearGallery(gallery_id, items, w); }
		if (cb) { cb(items); }
	};
	if (travelNearCache[key]) { finish(travelNearCache[key]); return; }
	$.ajax({
		url: '/manager/travel/nearby',
		type: 'GET',
		data: data,
		success: function(r) {
			var items = (r && r.items) || [];
			travelNearCache[key] = items;
			finish(items);
		},
		error: function() { finish([]); }
	});
}

// a single tap asks for the pictures taken on the ground the map is showing
function travelNearShow(lat, lon, win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	travelPick(w, '#travel_street_preview').hide();
	var bounds = (st && st.map) ? st.map.viewBounds() : null;
	travelNearFetch(lat, lon, bounds, 'travel_near', null, true, undefined, w);
}

// ---- the long press's menu: which view of this ground? ----
// The three ways to look at the same place: the street-level photo, a 3D model
// of the measured maps and nearby places, and a globe. It is the guess menu's
// little sibling (same look); any click away folds it. "Photos / street view"
// is also how "Set a plate here" stays reachable: that form lives in the street
// preview card, so choosing street view opens the card and the plate rides on it.
function travelViewMenu(lat, lon, sx, sy, win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	travelViewMenuHide(w);
	var canvas_el = travelCanvas(w);
	var canvas = canvas_el.length ? canvas_el[0] : null;
	if (!canvas) { return; }
	if (st) { st.viewMenuAt = { lat: lat, lon: lon, sx: sx, sy: sy }; }
	var rect = canvas.getBoundingClientRect();
	var menu = $('<div id="travel_view_menu" class="travel_view_menu"></div>')
		.attr('data-window', String(w.attr('id') || ''))
		.data('travelAt', { lat: lat, lon: lon, sx: sx, sy: sy, win: w })
		.css({
		position: 'fixed',
		left: Math.max(4, Math.min(rect.left + sx, $(window).width() - 190)) + 'px',
		top: Math.max(4, Math.min(rect.top + sy, $(window).height() - 110)) + 'px',
		'z-index': 9000,
		'background-color': 'var(--panel)',
		border: '2px solid var(--line)',
		'border-radius': '8px',
		padding: '4px 6px',
		'box-shadow': '0 6px 18px rgba(0,0,0,.35)',
		'font-size': '13px',
		'min-width': '165px'
	});
	$('<b></b>').text(jawnosT('Open this ground as')).css({ display: 'block', 'font-size': '12px', opacity: '.7', padding: '0 4px 2px' }).appendTo(menu);
	$.each([
		{ view: 'street', label: jawnosT('Photos / street view') },
		{ view: '3d', label: jawnosT('3D model') },
		{ view: 'globe', label: jawnosT('Globe') },
		{ view: 'basemap', label: jawnosT('House street map') },
		{ view: 'world', label: jawnosT('Virtual world') },
		{ view: 'ai', label: jawnosT('Ask about this ground') }
	], function(i, row) {
		$('<span class="travel_view_menu_row hover"></span>').attr('view', row.view)
			.css({ display: 'block', padding: '4px', cursor: 'var(--jawnos-cursor-pointer, pointer)', 'border-radius': '5px' })
			.text(row.label).appendTo(menu);
	});
	menu.appendTo('body');
}

// A menu belongs to the window whose map was pressed; with no argument every
// menu goes (a press anywhere outside one folds them all).
function travelViewMenuHide(win) {
	if (win === undefined) {
		$('.travel_view_menu').remove();
		travelForEachWindow(function(w) { var st = travelState(w); if (st) { st.viewMenuAt = null; } });
		return;
	}
	var w = travelWindowBind(win);
	var id = String(w.attr('id') || '');
	$('.travel_view_menu').filter(function() { return $(this).attr('data-window') == id; }).remove();
	var st = travelState(w);
	if (st) { st.viewMenuAt = null; }
}

$(document).on('click', '.travel_view_menu_row', function() {
	var view = $(this).attr('view');
	var at = $(this).closest('.travel_view_menu').data('travelAt') || {};
	var w = at.win || travelResolveWindow();
	travelViewMenuHide(w);
	if (view == 'street') { travelStreetPreview(at.lat, at.lon, at.sx, at.sy, w); return; }
	if (view == '3d' && typeof travelNear3dOpen === 'function') { travelNear3dOpen(at.lat, at.lon, w); return; }
	if (view == 'globe' && typeof travelGlobeOpen === 'function') { travelGlobeOpen(at.lat, at.lon, w); return; }
	if (view == 'basemap' && typeof travelBasemapOpen === 'function') { travelBasemapOpen(at.lat, at.lon, w); }
	if (view == 'world' && typeof travelWorldOpen === 'function') { travelWorldOpen(at.lat, at.lon, w); }
	if (view == 'ai' && typeof travelAiOpen === 'function') { travelAiOpen(w); }
});

$(document).on('mousedown touchstart', function(e) {
	if ($(e.target).closest('#travel_view_menu').length == 0) { travelViewMenuHide(); }
});

// ---- street view: a long press shows a small preview; pressing it opens the view ----
function travelStreetPreviewPlace(card, sx, sy, win) {
	var w = travelWindowBind(win);
	var t = travelPick(w, '#travel');
	var c = travelCanvas(w);
	if (!t.length || !c.length) { return; }
	var tr = t[0].getBoundingClientRect(), cr = c[0].getBoundingClientRect();
	var x = cr.left - tr.left + sx, y = cr.top - tr.top + sy;
	var cw = card.outerWidth() || 210, ch = card.outerHeight() || 150;
	x = Math.max(6, Math.min(t.width() - cw - 6, x - cw / 2));
	y = Math.max(6, Math.min(t.height() - ch - 6, y - ch - 10));
	card.css({ left: x, top: y });
}

function travelStreetPreview(lat, lon, sx, sy, win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (st) { st.streetPreviewAt = { lat: lat, lon: lon }; }
	var card = travelPick(w, '#travel_street_preview');
	travelPick(w, '#travel_street_preview_img').removeAttr('src').hide();
	travelPick(w, '#travel_street_preview_text').text(jawnosT('Street view · loading…'));
	travelStreetPreviewPlace(card, sx || 40, sy || 40, w);
	card.show();
	var mp = (travelPick(w, '#travel_mapillary_token').val() || '').trim();
	var g = (travelPick(w, '#travel_google_token').val() || '').trim();
	travelPick(w, '#travel_plate_form').hide();
	travelPick(w, '#travel_plate_app').val('');
	travelPick(w, '#travel_plate_apps').hide().empty();
	travelPick(w, '#travel_plate_status').text('');
	if (!mp && !g) {
		travelPick(w, '#travel_street_preview_text').text(jawnosT('Set a Mapillary or Google Street View key in Configure → Plat → Maps'));
		return;
	}
	travelStreetLookup(lat, lon, function(photo) {
		var now = travelState(w);
		if (!now || !now.streetPreviewAt || now.streetPreviewAt.lat != lat || now.streetPreviewAt.lon != lon) { return; }
		if (!photo || !(photo.thumb_1024_url || photo.thumb_2048_url)) {
			travelPick(w, '#travel_street_preview_text').text(jawnosT('No street view here'));
			return;
		}
		travelPick(w, '#travel_street_preview_img').attr('src', photo.thumb_1024_url || photo.thumb_2048_url).show();
		travelPick(w, '#travel_street_preview_text').text(jawnosT('Street view · press to open'));
	}, w);
}

$(document).on('click', '#travel_street_preview', function(e) {
	if ($(e.target).hasClass('travel_street_preview_close')) { return; }
	if ($(e.target).closest('#travel_plate_form, #travel_plate_open').length) { return; }
	var w = travelWind(this);
	var st = travelState(w);
	var p = st ? st.streetPreviewAt : null;
	$(this).hide();
	if (p) { travelStreetOpen(p.lat, p.lon, w); }
});

$(document).on('click', '#travel_street_preview_close', function(e) {
	e.stopPropagation();
	var w = travelWind(this);
	var st = travelState(w);
	if (st) { st.streetPreviewAt = null; }
	travelPick(w, '#travel_street_preview').hide();
});

// ---- a plate set from the map: an app search, a radius, and an action ----
$(document).on('click', '#travel_plate_open', function(e) {
	e.stopPropagation();
	var w = travelWind(this);
	travelPick(w, '#travel_plate_form').toggle();
});

$(document).on('click', '#travel_plate_form', function(e) { e.stopPropagation(); });

$(document).on('input', '#travel_plate_app', function() {
	var w = travelWind(this);
	var st = travelState(w);
	var q = $.trim($(this).val());
	if (st && st.plateSearch) { clearTimeout(st.plateSearch); }
	if (!st) { return; }
	st.plateSearch = setTimeout(function() {
		$.getJSON('/manager/apps/search', { q: q }, function(r) {
			var list = (r && r.apps) || [];
			var box = travelPick(w, '#travel_plate_apps').empty();
			if (!list.length) { box.hide(); return; }
			$.each(list, function(i, a) {
				$('<div></div>').text(a.name).attr('data-app', a.app)
					.css({ padding: '3px 6px', cursor: 'var(--jawnos-cursor-pointer, pointer)', fontSize: '11px', color: '#ddd' })
					.on('click', function(e) {
						e.stopPropagation();
						travelPick(w, '#travel_plate_app').val(a.app);
						box.hide();
					})
					.appendTo(box);
			});
			box.show();
		});
	}, 200);
});

$(document).on('click', '#travel_plate_save', function(e) {
	e.stopPropagation();
	var w = travelWind(this);
	var st = travelState(w);
	var p = st ? st.streetPreviewAt : null;
	if (!p) { return; }
	var app = $.trim(travelPick(w, '#travel_plate_app').val());
	var radius = parseFloat(travelPick(w, '#travel_plate_radius').val()) || 200;
	var action = travelPick(w, '#travel_plate_action').val() || 'start';
	var status = travelPick(w, '#travel_plate_status');
	if (!app) { status.text(jawnosT('choose an app')); return; }
	status.text(jawnosT('saving…'));
	$.ajax({
		url: '/manager/travel/plate',
		type: 'POST',
		data: { app: app, latitude: p.lat, longitude: p.lon, radius: radius, action: action },
		success: function(r) {
			if (!r || r.error) { status.text((r && r.error) || jawnosT('could not save')); return; }
			status.text(jawnosT('saved for {0}', r.name || app));
			travelPick(w, '#travel_plate_form').hide();
		},
		error: function() { status.text(jawnosT('could not save')); }
	});
});

// ---- street view: Mapillary's nearest photo, with the house's own photos near it ----
function travelStreetClose(win) {
	var w = travelWindowBind(win);
	travelPick(w, '#travel_street').css('display', 'none');
	travelPick(w, '#travel_street_frame').attr('src', 'about:blank');
	travelPick(w, '#travel_street_photo').removeAttr('src');
}

$(document).on('click', '#travel_street_close', function() { travelStreetClose(this); });
$(document).on('keyup', function(e) {
	if (e.key != 'Escape') { return; }
	travelForEachWindow(function(w) {
		if (travelPick(w, '#travel_street').is(':visible')) { travelStreetClose(w); }
	});
});

// The nearest Mapillary photo, by its radius search: the API picks the best image
// within 50 m (proximity, recency, and 360 preference). It comes back as a plain
// image URL, so it draws without the WebGL panorama.
function travelStreetNearest(lat, lon, token, done) {
	$.ajax({
		url: 'https://graph.mapillary.com/images',
		data: { access_token: token, fields: 'id,thumb_2048_url,thumb_1024_url', lat: lat, lng: lon, radius: 50, limit: 1 },
		dataType: 'json',
		timeout: 8000,
		success: function(r) {
			var first = (r && r.data && r.data[0]) || null;
			done(first || null);
		},
		error: function() { done(null, 'error'); }
	});
}

// Google's Street View Static API: the same idea, a still image, no WebGL. The
// metadata call answers whether Google has a photo of that ground at all.
function travelStreetGoogle(lat, lon, token, done) {
	var loc = (+lat).toFixed(6) + ',' + (+lon).toFixed(6);
	$.ajax({
		url: 'https://maps.googleapis.com/maps/api/streetview/metadata',
		data: { location: loc, key: token },
		dataType: 'json',
		timeout: 8000,
		success: function(r) {
			if (!r || r.status !== 'OK') { done(null); return; }
			var key = encodeURIComponent(token);
			var still = 'https://maps.googleapis.com/maps/api/streetview?size=640x480&location=' + loc + '&key=' + key;
			done({ id: '', google: 1, thumb_1024_url: still, thumb_2048_url: still });
		},
		error: function() { done(null); }
	});
}

// Mapillary first, then Google when its key is saved. The keys are the person's
// settings, shared by every window; the lookup just reads this window's inputs.
function travelStreetLookup(lat, lon, done, win) {
	var w = travelWindowBind(win);
	var mp = (travelPick(w, '#travel_mapillary_token').val() || '').trim();
	var g = (travelPick(w, '#travel_google_token').val() || '').trim();
	var tryGoogle = function() {
		if (!g) { done(null); return; }
		travelStreetGoogle(lat, lon, g, done);
	};
	if (!mp) { tryGoogle(); return; }
	travelStreetNearest(lat, lon, mp, function(photo) {
		if (photo) { done(photo); return; }
		tryGoogle();
	});
}

function travelStreetOpen(lat, lon, win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	var x = (lon + 180) / 360;
	var s = Math.sin(lat * Math.PI / 180);
	var y = 0.5 - Math.log((1 + s) / (1 - s)) / (4 * Math.PI);
	var embed = 'https://www.mapillary.com/embed?map_style=Mapillary%20streets'
		+ '&x=' + x.toFixed(7) + '&y=' + y.toFixed(7) + '&z=18';
	var token = (travelPick(w, '#travel_mapillary_token').val() || '').trim();
	var google = (travelPick(w, '#travel_google_token').val() || '').trim();
	var note = travelPick(w, '#travel_street_note');
	travelPick(w, '#travel_street_preview').hide();
	travelPick(w, '#travel_street_title').text(jawnosT('Street view') + ' · ' + lat.toFixed(5) + ', ' + lon.toFixed(5));
	travelPick(w, '#travel_street_photo').hide().removeAttr('src');
	travelPick(w, '#travel_street_frame').hide().attr('src', 'about:blank');
	travelPick(w, '#travel_street_gallery').hide().empty();
	travelPick(w, '#travel_street_photos').hide();
	travelPick(w, '#travel_street_pano').hide();
	travelPick(w, '#travel_street_credit').text('');
	travelPick(w, '#travel_street').css('display', 'flex');
	note.hide().text('');
	var nearBounds = (st && st.map) ? st.map.viewBounds() : null;
	travelNearFetch(lat, lon, nearBounds, 'travel_street_near', 'travel_street_gallery', false, undefined, w);

	var showGallery = function() {
		travelPick(w, '#travel_street_photo').hide();
		travelPick(w, '#travel_street_frame').hide();
		travelPick(w, '#travel_street_gallery').css('display', 'grid');
		travelPick(w, '#travel_street_photos').hide();
	};
	if (!token && !google) {
		note.text(jawnosT('No street view key — the pictures below were taken by the house near here. A Mapillary or Google Street View key (Configure → Plat → Maps) adds the street-level photo.')).show();
		showGallery();
		return;
	}
	travelStreetLookup(lat, lon, function(photo) {
		if (!photo) {
			note.text(jawnosT(token ? 'No street-level photo near here.' : 'No Google Street View photo near here.')).show();
			if (token) { travelPick(w, '#travel_street_pano').attr('embed', embed).show(); }
			showGallery();
			return;
		}
		var src = photo.thumb_2048_url || photo.thumb_1024_url || '';
		if (!src) { showGallery(); return; }
		travelPick(w, '#travel_street_photo').attr('src', src).show();
		travelPick(w, '#travel_street_gallery').hide();
		travelPick(w, '#travel_street_photos').show();
		travelPick(w, '#travel_street_credit').text(photo.google ? jawnosT('© Google') : jawnosT('© Mapillary contributors, CC BY-SA'));
		if (!photo.google) { travelPick(w, '#travel_street_pano').attr('embed', embed + '&image_key=' + encodeURIComponent(photo.id)).show(); }
	}, w);
}

$(document).on('click', '#travel_street_pano', function() {
	var w = travelWind(this);
	var url = $(this).attr('embed') || '';
	if (!url) { return; }
	travelPick(w, '#travel_street_photo').hide();
	travelPick(w, '#travel_street_gallery').hide();
	travelPick(w, '#travel_street_frame').attr('src', url).show();
	$(this).hide();
	travelPick(w, '#travel_street_photos').show();
});

$(document).on('click', '#travel_street_photos', function() {
	var w = travelWind(this);
	travelPick(w, '#travel_street_photo').hide();
	travelPick(w, '#travel_street_frame').hide();
	travelPick(w, '#travel_street_gallery').css('display', 'grid');
	$(this).hide();
	travelPick(w, '#travel_street_pano').show();
});

// Fill the provider picker from the engine's own table, so the two cannot drift.
// The services are grouped by what they ask for: the free ones need nothing,
// the keyed ones want a key pasted, the rest want a whole tile URL. The chosen
// provider is a person's setting, shared; the picker itself is this window's.
function travelProviderFill(win) {
	var w = travelWindowBind(win);
	var sel = travelPick(w, '.travel_provider');
	if (!sel.length || sel.attr('filled') == 'yes' || !window.jawnosMap) { return; }
	sel.attr('filled', 'yes');
	var engines = window.jawnosMap.providers;
	var labels = { free: 'Built in — no key needed', key: 'Needs your key', url: 'Needs a tile URL', house: 'The house\'s own street map' };
	var holders = {};
	for (var key in engines) {
		var p = engines[key];
		var group = p.group || 'url';
		if (group === 'none') {
			$('<option></option>').attr('value', key).text(jawnosT(p.name)).appendTo(sel);
			continue;
		}
		if (!holders[group]) { holders[group] = $('<optgroup></optgroup>').attr('label', jawnosT(labels[group] || group)).appendTo(sel); }
		$('<option></option>').attr('value', key).text(jawnosT(p.name)).appendTo(holders[group]);
	}
	sel.val(sel.attr('provider') || 'none');
	travelProviderFields(w);
}

// The keys live in one place, Configure -> Plat -> Maps, and ride into the page as
// hidden inputs so the engine can build a keyed service's URL without a round trip.
// They are the person's settings, the same for every window.
function travelProviderKeys(win) {
	var w = travelWindowBind(win);
	var keys = {};
	travelPick(w, '.travel_map_key').each(function() { keys[$(this).attr('provider')] = $(this).val(); });
	return keys;
}

// Show only the box the chosen service actually needs, and say what the map is
// waiting for when it needs something the house does not have yet.
function travelProviderFields(win) {
	var w = travelWindowBind(win);
	var sel = travelPick(w, '.travel_provider');
	var p = (window.jawnosMap && window.jawnosMap.providers) ? window.jawnosMap.providers[sel.val()] : null;
	var needs = p && p.needs;
	travelPick(w, '#travel_map_url_wrap').toggle(needs === 'url');
	var status = travelPick(w, '#travel_map_status');
	if (!status.length) { return; }
	if (needs === 'key' && !travelProviderKeys(w)[sel.val()]) { status.text(jawnosT('set this service\'s key in Configure → Plat → Maps')); }
	else if (needs === 'url' && !$.trim(travelPick(w, '#travel_custom_url').val())) { status.text(jawnosT('paste the service\'s tile URL')); }
	else { status.text(''); }
}

// ---- measured maps: a multi-select of the maps drawn on the canvas ----
function travelMapsRestore(win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	var button = travelPick(w, '#travel_maps_button');
	if (!st || !button.length || button.attr('ready') == 'yes') { return; }
	button.attr('ready', 'yes');
	st.hiddenMaps = [];
	var saved = button.attr('hidden_maps');
	if (saved) { try { st.hiddenMaps = JSON.parse(saved) || []; } catch (e) { st.hiddenMaps = []; } }
	if (!(st.hiddenMaps instanceof Array)) { st.hiddenMaps = []; }
	travelPick(w, '.travel_maps_check').each(function() { $(this).prop('checked', st.hiddenMaps.indexOf($(this).val()) < 0); });
	travelMapsLabel(w);
}

function travelMapsLabel(win) {
	var w = travelWindowBind(win);
	var total = travelPick(w, '.travel_maps_row').length;
	var shown = travelPick(w, '.travel_maps_check:checked').length;
	var text = total && shown === total ? jawnosT('Maps: all') : (shown ? jawnosT('Maps: {0} of {1}', shown, total) : jawnosT('Maps: none'));
	travelPick(w, '#travel_maps_button').text(text);
}

// Redraw from the last atlas answer: switching maps off never asks the server
// again. The hidden map list is a person's setting (shared); the redraw is this
// window's own.
function travelMapsApply(win) {
	var w = travelWindowBind(win);
	var st = travelState(w);
	if (!st) { return; }
	travelMapsLabel(w);
	settingSetter({ 'app': 'travel', 'setting': 'hidden_maps', 'value': JSON.stringify(st.hiddenMaps) });
	if (!st.map || !st.allMaps.length) { return; }
	var shown = $.grep(st.allMaps, function(m) { return m['guessed'] || st.hiddenMaps.indexOf(m['uuid']) < 0; });
	st.map.setMaps(shown);
	st.map.draw();
}

$(document).on('click', '#travel_maps_button', function(e) {
	e.stopPropagation();
	travelPick(travelWind(this), '#travel_maps_menu').toggle();
});

$(document).on('click', '#travel_maps_menu', function(e) { e.stopPropagation(); });
$(document).on('click', function() { travelForEachWindow(function(w) { travelPick(w, '#travel_maps_menu').hide(); }); });

$(document).on('change', '.travel_maps_check', function() {
	var w = travelWind(this);
	var st = travelState(w);
	if (!st) { return; }
	var uuid = $(this).val();
	var i = st.hiddenMaps.indexOf(uuid);
	if ($(this).prop('checked')) { if (i >= 0) { st.hiddenMaps.splice(i, 1); } }
	else if (i < 0) { st.hiddenMaps.push(uuid); }
	travelMapsApply(w);
});

$(document).on('click', '.travel_maps_all', function(e) {
	e.preventDefault();
	var w = travelWind(this);
	var st = travelState(w);
	if (!st) { return; }
	st.hiddenMaps = [];
	travelPick(w, '.travel_maps_check').prop('checked', true);
	travelMapsApply(w);
});

$(document).on('click', '.travel_maps_none', function(e) {
	e.preventDefault();
	var w = travelWind(this);
	var st = travelState(w);
	if (!st) { return; }
	st.hiddenMaps = [];
	travelPick(w, '.travel_maps_row').each(function() { st.hiddenMaps.push($(this).attr('uuid')); });
	travelPick(w, '.travel_maps_check').prop('checked', false);
	travelMapsApply(w);
});

// a map's name brings it into view (and turns it back on if it was off)
$(document).on('click', '.travel_maps_frame', function() {
	var w = travelWind(this);
	var st = travelState(w);
	if (!st) { return; }
	var row = $(this).closest('.travel_maps_row');
	var uuid = row.attr('uuid');
	st.anchorMap = uuid;
	settingSetter({ 'app': 'travel', 'setting': 'current_map', 'value': uuid });
	var i = st.hiddenMaps.indexOf(uuid);
	if (i >= 0) { st.hiddenMaps.splice(i, 1); row.find('.travel_maps_check').prop('checked', true); travelMapsApply(w); }
	st.pendingMap = uuid;
	travelPick(w, '#travel_maps_menu').hide();
	setTimeout(function() { travelViewer({ timestamp: Date.now() }, w); }, 200);
});


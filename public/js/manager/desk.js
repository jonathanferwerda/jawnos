// The desk background: a painted wallpaper on #desk (the canvas the clothesline
// hangs from, because a layout's rail is drawn on the layout's own canvas) and
// #desk_layer over it, holding the same .folders_file items the Folders window
// uses. Folders.js owns selection, keyboard, drag and drop and the context menu;
// this file owns the picture, the loading and the showing/hiding.

var desk_visible = false;
var desk_xhr = undefined;
var desk_paint_key = '';
var desk_poll_timer = undefined;
var desk_clock_timer = undefined;
var desk_rail_timer = undefined;

// A hidden full-screen canvas keeps a backing store only to sit unused. Drop it
// and the printer that next shows that canvas sizes and paints it again.
function deskReleaseCanvas(id) {
	var canvas = document.getElementById(id);
	if (!canvas) { return; }
	if (canvas.width || canvas.height) {
		canvas.width = 0;
		canvas.height = 0;
	}
	if (canvas.style && canvas.style.height) { canvas.style.height = ''; }
}

// Hide the backdrop and forget the picture it held: a hidden canvas must not
// leave the watchdog waking to repaint a picture nobody is looking at.
function deskHideBackdrop() {
	$('#background').hide();
	if (typeof window !== 'undefined') {
		window.backgroundLastPictureAppts = null;
		window.backgroundLastPictureRespons = null;
		window.backgroundLastAppts = null;
		window.backgroundLastRespons = null;
		window.currentBackground = '';
	}
	deskReleaseCanvas('background');
}

function deskRefreshIfVisible() {
	if (!desk_visible) { return; }
	deskLoad();
}

function deskShow() {
	// one background at a time: the other layouts' canvases go away even though
	// the appointment poll that used to do this is skipped for the desk
	$.each(['leaderboard', 'clockface', 'timeline', 'calendar', 'continent', 'narrator'], function (i, v) {
		$('#' + v).hide();
		if (v === 'timeline') { deskReleaseCanvas(v); }
	});
	$('#desk').show();
	if (localStorage.getItem('background_images') == 'on') { $('#background').show(); }
	else { deskHideBackdrop(); }
	$('#desk_layer').addClass('active');
	deskPrinter();
	// the wallpaper is repainted whole on a resize, which takes the rail with it;
	// hang the clothes we already have before waiting on the next minute's read
	if (typeof clotheslineHanger == 'function') { clotheslineHanger(typeof wardrobe == 'undefined' ? [] : wardrobe); }
	// A reload used to hang no clothes until the rail route answered. The last
	// garments that were on the rail are kept in the sealed windows store, so
	// they go up at once; the route's own reply replaces them.
	if (typeof jawnosClotheslineCachePaint == 'function') { jawnosClotheslineCachePaint(); }
	deskPosition();
	if (!desk_visible) {
		desk_visible = true;
		deskLoad();
		deskRailRefresh();
	}
	deskClockStart();
	deskClockTick();
	deskRailStart();
	deskPollStart();
}

// The desk's clock is the taskbar's own face, ticked every second here: there is
// no appointment view behind the desk to draw it. The header span is the face
// when the taskbar is away, exactly as the printers leave it.
function deskClockTick() {
	var now = Date.now();
	if (typeof jawnosClockShow == 'function') { jawnosClockShow(now); }
	if (typeof jawnosClockInTaskbar == 'function' && !jawnosClockInTaskbar() && typeof fixedTimeString == 'function') {
		$('#header').text(fixedTimeString(now));
	}
}
function deskClockStart() {
	if (desk_clock_timer) { return; }
	desk_clock_timer = setInterval(function () {
		if (!desk_visible) { return; }
		deskClockTick();
	}, 1000);
}

// While the desk is the background there is no timeline or leaderboard to keep
// current, so the appointment_viewer poll is skipped and only the clothesline is
// kept fresh - once a minute, and only while the rail is worn.
function deskRailRefresh() {
	if (typeof clotheslineEnabled != 'undefined' && !clotheslineEnabled) { deskPosition(); return; }
	$.ajax({
		url: '/manager/clothesline_rail',
		type: 'GET',
		data: { background_images: localStorage.getItem('background_images') || '' },
		success: function (response) {
			if (!response || typeof response !== 'object') { return; }
			// the server has spoken for the rail: a cached paint arriving now
			// would be older than it
			jawnosClotheslineCacheLive = 1;
			// the same reply carries the day's window flow as numbers; hand it to
			// the rail's painted band so this once-a-minute poll keeps the band
			// current too, not only a clothesline action does
			if (typeof clotheslineFlowSet == 'function') { clotheslineFlowSet(response['flow_spans'], response['flow_day']); }
			if (typeof clotheslineHanger == 'function') { clotheslineHanger(response['clothesline'] || []); }
			// keep the rail for the next load; the timer makes a burst of replies
			// one write
			if (typeof jawnosClotheslineCacheRemember == 'function') { jawnosClotheslineCacheRemember(response); }
			// Indexed Windows on Everything also reaches the appointments that
			// only the desk's rail carries
			if (typeof jawnosWindowsPrefetchStart == 'function') { jawnosWindowsPrefetchStart(); }
			// A picture background lives on #background, under the desk canvas. The
			// Display pick is authoritative even when the legacy toggle is off; keep
			// that toggle in step, and clear the desk paint when it changes so the
			// picture underneath is what shows.
			var was_backdrop = localStorage.getItem('background_images') == 'on';
			var wall = response['wallpaper'];
			if (wall && wall['kind']) {
				localStorage.setItem('background_images', wall['kind'] === 'plain' ? 'off' : 'on');
			}
			var show_backdrop = localStorage.getItem('background_images') == 'on'
				|| (wall && wall['kind'] && wall['kind'] !== 'plain');
			if (show_backdrop && typeof backgroundPrinter == 'function') {
				$('#background').show();
				if (!was_backdrop) { desk_paint_key = ''; deskPrinter(); }
				backgroundPrinter({
					__specs: {
						timestamp: response['timestamp'],
						backgrounds: response['backgrounds'],
						background: response['background'],
						wallpaper: wall
					}
				}, response);
			}
			else if (was_backdrop) {
				deskHideBackdrop();
				desk_paint_key = '';
				deskPrinter();
			}
			deskPosition();
		}
	});
}
function deskRailStart() {
	if (desk_rail_timer) { return; }
	desk_rail_timer = setInterval(function () {
		if (!desk_visible) { return; }
		deskRailRefresh();
	}, 60000);
}

// ---- the rail, kept for the next load --------------------------------------
//
// The main view keeps its whole payload in the sealed windows store (the
// timeline cache, manager/07_timeshift.js), and a reload hangs that rail before
// the first poll. The desk draws no timeline, so its rail comes from
// /manager/clothesline_rail instead and had nothing kept: a reload showed no
// clothes until that route answered. The garments are the appointments the rail
// holds, so they ride the same store, sealed and scope-bound, and are painted at
// once; the fresh reply replaces them on the same tick it would have painted.
var JAWNOS_CLOTHESLINE_CACHE_IDENTITY = 'clothesline_rail';
// The poll answers once a minute; the rail only has to be on disk for the next
// reload, so a burst of replies writes the last one after it settles.
var JAWNOS_CLOTHESLINE_CACHE_SAVE_WAIT = 2000;
var jawnosClotheslineCachePainted = 0;
var jawnosClotheslineCacheLive = 0;
var jawnosClotheslineCacheSaveTimer;

function jawnosClotheslineCachePaint() {
	if (jawnosClotheslineCachePainted || jawnosClotheslineCacheLive) { return false; }
	if (typeof jawnosWindowsGet !== 'function' || typeof jawnosWindowsPublicNow !== 'function') { return false; }
	// The disk rule is the store's own: an open grant reads and writes nothing.
	// A private place is the safest place and keeps its rail.
	if (!jawnosWindowsPublicNow(null, { allow_private_place: true })) { return false; }
	// a rail that is switched off has nothing to hang
	if (typeof clotheslineEnabled != 'undefined' && !clotheslineEnabled) { return false; }
	if (typeof clotheslineHanger !== 'function') { return false; }
	// a layout switch already hung this session's rail; the store is only for a
	// fresh page, which has no garment yet
	if (typeof wardrobe != 'undefined' && wardrobe && wardrobe.length) { return false; }
	jawnosClotheslineCachePainted = 1;
	jawnosWindowsGet(JAWNOS_CLOTHESLINE_CACHE_IDENTITY).then(function (record) {
		// the route may have answered while the store was opening; its reply wins
		if (jawnosClotheslineCacheLive) { return; }
		if (!record || !(record['clothesline'] instanceof Array)) { return; }
		// The day's flow belongs to the day it was read on: paint it only while
		// that day still brackets now, or the rail would wear yesterday's band.
		var flow_day = record['flow_day'];
		var now = Date.now();
		if (flow_day instanceof Array && Number(flow_day[0]) <= now && now <= Number(flow_day[1])
			&& typeof clotheslineFlowSet === 'function') {
			clotheslineFlowSet(record['flow_spans'], flow_day);
		}
		clotheslineHanger(record['clothesline']);
	}).then(null, function () {});
	return true;
}

function jawnosClotheslineCacheRemember(response) {
	if (!response || !(response['clothesline'] instanceof Array)) { return; }
	clearTimeout(jawnosClotheslineCacheSaveTimer);
	jawnosClotheslineCacheSaveTimer = setTimeout(function () {
		jawnosClotheslineCacheSaveTimer = undefined;
		jawnosClotheslineCacheWrite(response);
	}, JAWNOS_CLOTHESLINE_CACHE_SAVE_WAIT);
}

function jawnosClotheslineCacheWrite(response) {
	if (typeof jawnosWindowsSave !== 'function' || typeof jawnosWindowsPublicNow !== 'function') { return; }
	if (!jawnosWindowsPublicNow(null, { allow_private_place: true })) { return; }
	jawnosWindowsSave(JAWNOS_CLOTHESLINE_CACHE_IDENTITY, {
		clothesline: response['clothesline'] || [],
		flow_spans: response['flow_spans'] || [],
		flow_day: response['flow_day'] || [],
		fetched_at: Date.now()
	}).then(function () {
		// one rail, but the store's own budget still decides when a desk's night
		// of shells has to give way
		if (typeof jawnosWindowsPrune === 'function') { jawnosWindowsPrune(); }
	});
}

// The icons start under whatever the desk reserves above them: a top taskbar,
// and the clothesline's own band when the rail is showing.
function deskPosition() {
	var top = (typeof windowTopLimit == 'function') ? windowTopLimit() : 0;
	if (typeof clothesLinePos !== 'undefined' && typeof clothesLineHeight !== 'undefined'
		&& clothesLineHeight > 0 && clothesLinePos['maxHeight']) {
		top = Math.max(top, clothesLinePos['maxHeight'] + (clothesLinePos['bordersize'] || 0));
	}
	$('#desk_layer').css({ 'top': (top + 8) + 'px' });
}

function deskHide() {
	desk_visible = false;
	$('#desk_layer').removeClass('active');
	if (desk_poll_timer) { clearInterval(desk_poll_timer); desk_poll_timer = undefined; }
	if (desk_clock_timer) { clearInterval(desk_clock_timer); desk_clock_timer = undefined; }
	if (desk_rail_timer) { clearInterval(desk_rail_timer); desk_rail_timer = undefined; }
}

// The Recycle Bin badge and the chosen desk folder can change while the desk is
// on screen (a delete in a Folders window, another machine's edit). A quiet read
// compares the two and only redraws when one of them actually moved, so a poll
// never clears a selection the person is making.
function deskPollStart() {
	if (desk_poll_timer) { return; }
	desk_poll_timer = setInterval(function() {
		if (!desk_visible) { return; }
		deskLoad(true);
	}, 10000);
}

function deskLoad(quiet) {
	if (desk_xhr && desk_xhr.readyState && desk_xhr.readyState != 4) { desk_xhr.abort(); }
	desk_xhr = $.ajax({
		url: '/manager/folders/desk',
		type: 'GET',
		data: {
			unlock: $('#folders').attr('unlock') || '',
			show_hidden: ((desk.show_hidden || (typeof foldersShowHidden == 'function' && foldersShowHidden())) ? 1 : 0),
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : ''
		},
		success: function(response) {
			response = response || {};
			var folder = response.folder || '';
			var count = parseInt(response.trash_count, 10) || 0;
			var changed = !quiet || folder != (desk.folder || '') || count != (desk.trash_count || 0);
			desk.folder = folder;
			if (typeof foldersShowHidden == 'function') { desk.show_hidden = foldersShowHidden(); }
			desk.files = response.files || [];
			desk.apps = response.apps || [];
			desk.disk = response.disk || {};
			desk.computer = response.computer || undefined;
			desk.trash = response.trash || undefined;
			desk.trash_folder = response.trash_folder || '';
			desk.trash_count = count;
			if (!quiet) {
				desk.selected = [];
				desk.app = undefined;
				desk.path = undefined;
				desk.type = undefined;
				desk.anchor = undefined;
			}
			if (changed) { deskRender(); }
		}
	});
}

function deskRender() {
	var layer = $('#desk_layer');
	if (!layer.length) { return; }
	layer.empty();
	deskPosition();
	// Computer and the Recycle Bin keep the first two places; after them the
	// pinned apps and the desk's own files sit in one alphabetical run, the way a
	// desktop reads by default.
	var body = [];
	$.each(desk.apps || [], function (i, a) {
		body.push({ kind: 'app', name: (a['name'] || ''), data: a });
	});
	$.each(desk.files || [], function (i, f) {
		body.push({ kind: 'file', name: (f['display'] || f['name'] || ''), data: f });
	});
	body.sort(function (a, b) {
		return String(a.name).toLowerCase().localeCompare(String(b.name).toLowerCase());
	});
	var selected = {};
	$.each(desk.selected || [], function (i, s) { if (s['path']) { selected[s['path']] = 1; } });
	var append = function (item) {
		if (item && item.length) {
			if (selected[item.attr('path')]) { item.addClass('selected'); }
			layer.append(item);
		}
	};
	var computer = desk.computer || { name: jawnosT('Computer'), icon: '/images/decipherable/computer.png', path: '/' };
	append(deskPlaceItem(computer, 'computer'));
	if (desk.trash && desk.trash['path']) { append(deskPlaceItem(desk.trash, 'trash')); }
	$.each(body, function (i, e) {
		append((e.kind == 'app') ? deskAppItem(e.data) : deskFileItem(e.data));
	});
	foldersDraggable();
	foldersSelectionSync('desk');
}

function deskFileItem(f) {
	var name = f['display'] || f['name'] || '';
	var item = $('<div class="folders_file desk_file" tabindex="-1" role="option" aria-selected="false"></div>')
		.attr({ path: f['path'], type: f['type'], 'data-name': name });
	var thumb = $('<span class="folders_thumb"></span>')
		.append($('<img draggable="false" alt="">').attr('src', f['icon'] || ''));
	// The same CloudSync badge the window's listing wears: green check when
	// every device has it, blue turning mark on its way, red cross refused,
	// yellow question mark when a device never answered. A refused or
	// unanswered item carries the reason in its hint.
	if (f['sync_status']) {
		var words = { synced: jawnosT('Synced'), syncing: jawnosT('Syncing'), failed: jawnosT('Sync failed'), unreached: jawnosT('Not reached') };
		var word = words[f['sync_status']] || words.syncing;
		var hint = f['sync_note'] ? word + ': ' + f['sync_note'] : word;
		$('<span></span>')
			.addClass('folders_sync_badge folders_sync_' + f['sync_status'])
			.attr({ role: 'img', 'aria-label': hint, hint: hint })
			.appendTo(thumb);
	}
	thumb.appendTo(item);
	$('<span class="folders_label"></span>').text(name).attr('title', name).appendTo(item);
	return item;
}

// Computer and the Recycle Bin are places, not files: a double-click opens them
// in a Folders window, but they are never dragged, dropped into or deleted.
function deskPlaceItem(p, kind) {
	var item = $('<div class="folders_file desk_file desk_place" tabindex="-1" role="option" aria-selected="false"></div>')
		.attr({ path: p['path'] || '', type: 'folder', 'data-name': p['name'] || '', 'data-place': kind });
	$('<span class="folders_thumb"></span>')
		.append($('<img draggable="false" alt="">').attr('src', p['icon'] || ''))
		.appendTo(item);
	$('<span class="folders_label"></span>').text(p['name'] || '').attr('title', p['name'] || '').appendTo(item);
	if (kind == 'trash' && p['count']) {
		$('<span class="desk_badge" aria-hidden="true"></span>').text(p['count']).appendTo(item);
	}
	return item;
}

function deskAppItem(a) {
	var item = $('<div class="folders_file desk_file desk_app" tabindex="-1" role="option" aria-selected="false"></div>')
		.attr({ app: a['app'], 'data-name': a['name'] });
	$('<span class="folders_thumb"></span>')
		.append($('<img draggable="false" alt="">').attr('src', a['icon'] || ''))
		.appendTo(item);
	$('<span class="folders_label"></span>').text(a['name'] || '').attr('title', a['name'] || '').appendTo(item);
	$('<span class="desk_shortcut_mark" aria-hidden="true">↗</span>').appendTo(item);
	return item;
}

// ---- pinned apps -----------------------------------------------------------
// The window restorer's own opener understands every built-in app, including
// the ones with no button in the document, so a shortcut uses it first.
function deskOpenApp(app) {
	if (!app) { return; }
	// the window restorer expects a saved view; a fresh shortcut is simply
	// visible (without this the generic apps would open and immediately hide)
	if (typeof appWindowOpener == 'function') { appWindowOpener(app, Date.now(), { visible: 'yes' }); }
	else if (typeof jawnosSearchOpen == 'function') { jawnosSearchOpen(app); }
}

function deskAppPicker() {
	$.ajax({
		url: '/manager/folders/desk/apps',
		type: 'GET',
		success: function(response) {
			if (response && response['dialog']) {
				var box = $(response['dialog']).attr('state_surface', 'desk');
				$('#dialog_boxes').append(box);
				if (typeof appointment_chron == 'function') { appointment_chron(); }
			}
		}
	});
}

function deskPinsSaveList(list) {
	$.ajax({
		url: '/manager/folders/desk/apps',
		type: 'POST',
		data: { apps: JSON.stringify(list || []) },
		success: function(response) {
			if (response && response['ok']) { deskLoad(); }
		}
	});
}

function deskUnpinApp(app) {
	var list = [];
	$.each(desk.apps || [], function (i, a) {
		if (a['app'] != app) { list.push(a['app']); }
	});
	deskPinsSaveList(list);
}

// A right-click on a shortcut is its own small menu: open it, or take it off
// the desk. File items keep the full Folders menu.
function deskAppMenuRow(command, label, icon) {
	var row = $('<div class="folders_context_selection hover_showing"></div>').attr('command', command);
	if (icon) { $('<img class="miniscule_thumb" alt="">').attr('src', icon).appendTo(row); }
	$('<span style="vertical-align:top;"></span>').text(label).appendTo(row);
	return row;
}

// Computer and the Recycle Bin: open, or open beside this window. The bin also
// offers its empty command, with the same confirmation the Folders menu uses.
$(document).on('contextmenu', '.desk_place', function(e) {
	e.preventDefault();
	e.stopPropagation();
	e.stopImmediatePropagation();
	var item = $(this);
	var kind = item.attr('data-place');
	desk.app = undefined;
	desk.selected = [];
	desk.path = item.attr('path');
	desk.type = 'folder';
	$('#desk_layer .folders_file').removeClass('selected');
	item.addClass('selected');
	var menu = $('<div class="folders_context" surface="desk"></div>')
		.css({ position: 'fixed', width: 220, background: 'var(--panel-2)' });
	var icon = item.find('img').attr('src');
	menu.append(deskAppMenuRow('open', jawnosT('Open'), icon));
	menu.append(deskAppMenuRow('open_window', jawnosT('Open in new window'), '/images/make believe/renew.png'));
	if (kind == 'trash' && (desk.trash_count || 0) > 0) {
		menu.append(deskAppMenuRow('empty_trash', jawnosT('Empty Recycle Bin'), icon));
	}
	$('body').append(menu);
	var margin = 6;
	var left = Math.min(e.clientX, $(window).width() - menu.outerWidth() - margin);
	var top = Math.min(e.clientY, $(window).height() - menu.outerHeight() - margin);
	menu.css({ left: Math.max(margin, left), top: Math.max(margin, top) });
});

$(document).on('contextmenu', '.desk_app', function(e) {
	e.preventDefault();
	e.stopImmediatePropagation();
	var item = $(this);
	var app = item.attr('app');
	desk.app = app;
	desk.path = undefined;
	desk.type = undefined;
	$('#desk_layer .folders_file').removeClass('selected');
	item.addClass('selected');
	foldersSelectionSync('desk');
	var menu = $('<div class="folders_context" surface="desk"></div>')
		.css({ position: 'fixed', width: 220, background: 'var(--panel-2)' });
	menu.append(deskAppMenuRow('open_app', jawnosT('Open'), item.find('img').attr('src')));
	var open_win = (typeof jawnosWindowSingletonWindow == 'function') ? jawnosWindowSingletonWindow(app) : null;
	if (open_win && typeof jawnosWindowNewWindowAllowed == 'function' && jawnosWindowNewWindowAllowed(app)) {
		menu.append(deskAppMenuRow('new_window', jawnosT('New window'), '/images/make believe/renew.png'));
	}
	menu.append(deskAppMenuRow('unpin_app', jawnosT('Unpin from the desk'), '/images/decipherable/off.png'));
	$('body').append(menu);
	var margin = 6;
	var left = Math.min(e.clientX, $(window).width() - menu.outerWidth() - margin);
	var top = Math.min(e.clientY, $(window).height() - menu.outerHeight() - margin);
	menu.css({ left: Math.max(margin, left), top: Math.max(margin, top) });
});

// ---- the wallpaper ---------------------------------------------------------
// The theme's surfaces live on the body (the layout's inline style and
// jawnosApplyInk both write them there), so the wallpaper reads them from the
// body. The :root values are only the light defaults before a theme exists; a
// dark theme used to paint its wallpaper from those and lose its own shade.
function deskStyleValue(name, fallback) {
	var value = '';
	try { value = getComputedStyle(document.body).getPropertyValue(name) || ''; }
	catch (e) { value = ''; }
	value = String(value).replace(/^\s+|\s+$/g, '');
	return value || fallback;
}

function deskPrinter() {
	var canvas = document.getElementById('desk');
	if (!canvas) { return; }
	$('#desk').show();
	var width = $(window).width();
	var height = $(window).height();
	if (!width || !height) { return; }
	var dark = $('body').hasClass('dark_theme');
	var panel = deskStyleValue('--panel', dark ? '#1e1e1e' : '#ffffff');
	var panel2 = deskStyleValue('--panel-2', dark ? '#262626' : '#f0f0f0');
	var ink = deskStyleValue('--ink', dark ? '#d4d4d4' : '#000000');
	var accent = '';
	try { accent = getComputedStyle(canvas).getPropertyValue('--desk-accent') || ''; }
	catch (e) { accent = ''; }
	accent = String(accent).replace(/^\s+|\s+$/g, '') || (dark ? '#6ea8fe' : '#2f6feb');
	var base = panel;
	try {
		var body_bg = $('body').css('background-color');
		if (body_bg && body_bg != 'rgba(0, 0, 0, 0)' && body_bg != 'transparent') { base = body_bg; }
	}
	catch (e) { /* the theme's panel is enough */ }

	var key = [ width, height, base, panel2, ink, accent, dark ? 'dark' : 'light',
		(localStorage.getItem('background_images') == 'on') ? 'pictures' : 'paint' ].join('|');
	if (key == desk_paint_key) { return; }
	desk_paint_key = key;

	canvas.width = width;
	canvas.height = height;
	var ctx = canvas.getContext('2d');
	ctx.clearRect(0, 0, width, height);
	// with the Background setting on, the picture is painted on #background
	// underneath; leave this canvas clear so that picture is what shows, and
	// let the clothesline draw its rail over it
	if (localStorage.getItem('background_images') == 'on') { return; }

	// the theme's own colour, warmed towards its second panel step at the top
	ctx.fillStyle = base;
	ctx.fillRect(0, 0, width, height);
	var wash = ctx.createLinearGradient(0, 0, width * 0.3, height);
	wash.addColorStop(0, panel2);
	wash.addColorStop(1, base);
	ctx.globalAlpha = 0.55;
	ctx.fillStyle = wash;
	ctx.fillRect(0, 0, width, height);
	ctx.globalAlpha = 1;

	// one broad glow in the accent, up and to the right, and a fainter one low
	// and left: enough colour to read as a wallpaper, never enough to fight an
	// icon's label
	var glow = ctx.createRadialGradient(width * 0.82, height * 0.14, 0, width * 0.82, height * 0.14, Math.max(width, height) * 0.55);
	glow.addColorStop(0, accent);
	glow.addColorStop(1, 'rgba(0,0,0,0)');
	ctx.globalAlpha = dark ? 0.30 : 0.20;
	ctx.fillStyle = glow;
	ctx.fillRect(0, 0, width, height);

	var low = ctx.createRadialGradient(width * 0.10, height * 0.92, 0, width * 0.10, height * 0.92, Math.max(width, height) * 0.45);
	low.addColorStop(0, accent);
	low.addColorStop(1, 'rgba(0,0,0,0)');
	ctx.globalAlpha = dark ? 0.14 : 0.08;
	ctx.fillStyle = low;
	ctx.fillRect(0, 0, width, height);

	// a quiet dot grid keeps the empty desk from reading as a flat sheet
	ctx.globalAlpha = dark ? 0.07 : 0.045;
	ctx.fillStyle = ink;
	var step = 28;
	for (var y = 20; y < height; y += step) {
		for (var x = 20; x < width; x += step) {
			ctx.fillRect(x, y, 1.2, 1.2);
		}
	}
	ctx.globalAlpha = 1;

	// a vignette closes the picture and settles the edges under the bars
	var vignette = ctx.createRadialGradient(width * 0.5, height * 0.45, Math.min(width, height) * 0.28, width * 0.5, height * 0.45, Math.max(width, height) * 0.78);
	vignette.addColorStop(0, 'rgba(0,0,0,0)');
	vignette.addColorStop(1, dark ? 'rgba(0,0,0,0.34)' : 'rgba(0,0,0,0.10)');
	ctx.fillStyle = vignette;
	ctx.fillRect(0, 0, width, height);
}

$(window).on('resize', function() {
	if (desk_visible) {
		deskPrinter();
		if (typeof clotheslineHanger == 'function') { clotheslineHanger(typeof wardrobe == 'undefined' ? [] : wardrobe); }
		deskPosition();
	}
});

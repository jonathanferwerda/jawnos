// Native Sway windows as JawnOS windows.
//
// The desktop bridge lists the native Wayland/XWayland windows Sway owns
// (sway_windows) and acts on them (sway_window_action). They join the in-page
// taskbar and the dock as ordinary window tiles, with the same right-click
// menu: a native app is a JawnOS window, not a second kind of window in a
// separate bar. A plain browser has no bridge and simply stays empty.
//
// The list is polled because the page cannot subscribe to Sway itself; two
// seconds is fast enough for a focus change and cheap: swaymsg answers in a few
// milliseconds, and an unchanged list rebuilds nothing.

var jawnosNativeWindows = [];
var jawnosNativeWindowsSig = null;
var jawnosNativeWindowsInFlight = false;
var jawnosNativeWindowsUnavailable = false;
var jawnosNativeAppsById = null;
var jawnosNativeAppsLoading = false;
var jawnosNativeWindowSeqById = {};
var jawnosNativeWindowSeqLast = 0;
var jawnosNativeWindowsTimer = 0;
var jawnosSwayDeskSent = '';

var JAWNOS_NATIVE_WINDOW_ICON = '/images/decipherable/windows.png';

function jawnosNativeT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function jawnosNativeWindowsSupported() {
	return !jawnosNativeWindowsUnavailable
		&& typeof jawnosDesktopCall === 'function'
		&& !!window.JawnDesktop;
}

function jawnosNativeAppsIndex(apps) {
	var map = {};
	$.each(apps || [], function (i, app) {
		if (!app || !app.id) { return; }
		map[String(app.id).toLowerCase()] = app;
		if (app.name) { map['name:' + String(app.name).toLowerCase()] = app; }
	});
	return map;
}

// The catalogue icons arrive once from the same bridge call the start menu
// uses; reuse startMenuNativeApps when the menu already loaded it.
function jawnosNativeAppsLoad() {
	if (jawnosNativeAppsById || jawnosNativeAppsLoading) { return; }
	if (typeof startMenuNativeApps !== 'undefined' && startMenuNativeApps && startMenuNativeApps.length) {
		jawnosNativeAppsById = jawnosNativeAppsIndex(startMenuNativeApps);
		return;
	}
	if (!jawnosNativeWindowsSupported()) { return; }
	jawnosNativeAppsLoading = true;
	jawnosDesktopCall('native_apps', {}, 10000).then(function (res) {
		jawnosNativeAppsLoading = false;
		jawnosNativeAppsById = jawnosNativeAppsIndex((res && res.apps) || []);
		jawnosNativeWindowsRender();
	}, function () {
		jawnosNativeAppsLoading = false;
	});
}

function jawnosNativeAppIcon(app, name) {
	var map = jawnosNativeAppsById || {};
	var key = String(app || '').toLowerCase();
	var row = map[key] || map[key.replace(/\.desktop$/, '')]
		|| map['name:' + String(name || '').toLowerCase()];
	return (row && row.icon) || JAWNOS_NATIVE_WINDOW_ICON;
}

function jawnosNativeWindowName(win) {
	return String((win && (win.name || win.app)) || jawnosNativeT('Window'));
}

function jawnosNativeWindowSeq(w) {
	var id = String(w && w.id !== undefined ? w.id : '');
	if (!id) { return 0; }
	if (jawnosNativeWindowSeqById[id]) { return jawnosNativeWindowSeqById[id]; }
	jawnosNativeWindowSeqLast = Math.max(Date.now(), jawnosNativeWindowSeqLast + 1);
	jawnosNativeWindowSeqById[id] = jawnosNativeWindowSeqLast;
	return jawnosNativeWindowSeqLast;
}

// A cheap fingerprint for the taskbar's rebuild guard.
function jawnosNativeWindowsStamp() {
	if (!jawnosNativeWindows.length) { return ''; }
	return jawnosNativeWindows.map(function (w) {
		return [w.id, w.app, w.name, w.focused ? 1 : 0].join('\u0001');
	}).join('\u0002');
}

// Tiles for taskbarDisplayer: same shape as the page windows' tiles.
function jawnosNativeTaskbarTiles() {
	var out = [];
	for (var i = 0; i < jawnosNativeWindows.length; i++) {
		var w = jawnosNativeWindows[i];
		if (!w || w.id === undefined || w.id === null) { continue; }
		var app = String(w.app || '');
		var name = jawnosNativeWindowName(w);
		var img = $('<img class="window_toggle_icon little_thumb native_window_icon">')
			.attr('src', jawnosNativeAppIcon(app, name))
			.attr('app', app)
			.attr('formatted_name', name)
			.attr('data-native-con-id', String(w.id))
			.attr('data-native-focused', w.focused ? '1' : '0');
		out.push({
			key: 'native:' + w.id,
			seq: jawnosNativeWindowSeq(w),
			index: 5000 + i,
			html: img.wrap('<span/>').parent().html()
		});
	}
	return out;
}

// Faces for the dock's open-window row, in the same shape as its own tiles.
function jawnosNativeDockFaces() {
	var out = [];
	for (var i = 0; i < jawnosNativeWindows.length; i++) {
		var w = jawnosNativeWindows[i];
		if (!w || w.id === undefined || w.id === null) { continue; }
		var app = String(w.app || '');
		var name = jawnosNativeWindowName(w);
		out.push({
			key: 'native:' + w.id,
			seq: jawnosNativeWindowSeq(w),
			index: 2000 + i,
			app: app,
			hint: name,
			src: jawnosNativeAppIcon(app, name),
			terminal: '',
			window: '',
			dialog: ''
		});
	}
	return out;
}

function jawnosNativeWindowsRender() {
	if (typeof taskbarDisplayer === 'function') { taskbarDisplayer(); }
	if (typeof jawnosDockWindowsRender === 'function') { jawnosDockWindowsRender(); }
}

function jawnosNativeWindowsRefresh() {
	if (jawnosNativeWindowsInFlight || !jawnosNativeWindowsSupported()) { return; }
	if (!jawnosSwayDeskSent && typeof jawnosShellActiveWorkspace === 'function') {
		var active_desk = jawnosShellActiveWorkspace();
		if (active_desk) { jawnosSwayDeskSync(active_desk); }
	}
	jawnosNativeWindowsInFlight = true;
	jawnosDesktopCall('sway_windows', {}, 4000).then(function (res) {
		jawnosNativeWindowsInFlight = false;
		var rows = (res && res.windows && res.windows.length) ? res.windows : [];
		var sig = JSON.stringify(rows.map(function (w) {
			return [w && w.id, w && w.app, w && w.name, !!(w && w.focused)];
		}));
		if (sig === jawnosNativeWindowsSig) { return; }
		jawnosNativeWindowsSig = sig;
		jawnosNativeWindows = rows;
		jawnosNativeWindowsRender();
	}, function (err) {
		jawnosNativeWindowsInFlight = false;
		if (err && err.error === 'unavailable') { jawnosNativeWindowsUnavailable = true; }
	});
}

function jawnosNativeWindowAction(id, action) {
	if (!id || !jawnosNativeWindowsSupported()) { return; }
	jawnosDesktopCall('sway_window_action', { id: id, action: action }, 5000)
		.then(function () {
			setTimeout(jawnosNativeWindowsRefresh, 80);
		}, function () {});
}

function jawnosNativeWindowClick(tile) {
	var con = $(tile).attr('data-native-con-id') || '';
	if (!con) { return; }
	if (typeof jawnosLoadingPulse === 'function') { jawnosLoadingPulse($(tile)); }
	jawnosNativeWindowAction(con, 'focus');
}

function jawnosNativeWindowMenu(tile, x, y) {
	var con = String($(tile).attr('data-native-con-id') || '');
	if (!con) { return; }
	var win = null;
	for (var i = 0; i < jawnosNativeWindows.length; i++) {
		if (String(jawnosNativeWindows[i].id) === con) { win = jawnosNativeWindows[i]; break; }
	}
	if (!win) { win = { id: con, app: $(tile).attr('app') || '', name: $(tile).attr('formatted_name') || '' }; }
	var context = $('<div class="taskbar_context"></div>');
	context.append($('<div class="taskbar_context_label"></div>').text(jawnosNativeWindowName(win)));
	var row = function (action, label) {
		return $('<div class="taskbar_context_selection"></div>')
			.attr('act', 'native_window_action')
			.attr('data-native-con-id', con)
			.attr('data-native-action', action)
			.text(label);
	};
	context.append(row('focus', jawnosNativeT('Focus')));
	if (win.minimized === true) {
		context.append(row('restore', jawnosNativeT('Restore')));
	}
	else if (win.minimized === false) {
		context.append(row('minimize', jawnosNativeT('Minimize')));
	}
	context.append(row('fullscreen', jawnosNativeT('Fullscreen')));
	context.append(row('floating', jawnosNativeT('Float')));
	context.append(row('close', jawnosNativeT('Close')));
	if (typeof jawnosTaskbarContextPlace === 'function') {
		jawnosTaskbarContextClose();
		jawnosTaskbarContextPlace(context, x, y);
	}
	else {
		context.css({ position: 'fixed', left: x + 'px', top: y + 'px', zIndex: 990500 })
			.appendTo('body');
	}
}

$(document).on('click', '.taskbar_context_selection[act="native_window_action"]', function () {
	var con = $(this).attr('data-native-con-id') || '';
	var action = $(this).attr('data-native-action') || '';
	jawnosNativeWindowAction(con, action);
	if (typeof jawnosTaskbarContextClose === 'function') { jawnosTaskbarContextClose(); }
});

// JawnOS desks are the workspaces; Sway keeps one internal workspace per desk
// so the native windows opened on a desk stay there. Switching a desk in the
// page moves the JawnOS page to that desk's workspace and focuses it.
function jawnosSwayDeskSync(desk) {
	if (!jawnosNativeWindowsSupported()) { return; }
	if (desk && typeof desk === 'object' && desk.kind === 'peer') { return; }
	var id = (desk && typeof desk === 'object') ? desk.id : desk;
	if (id === undefined || id === null) { return; }
	id = String(id);
	if (!id || id === jawnosSwayDeskSent) { return; }
	jawnosSwayDeskSent = id;
	jawnosDesktopCall('sway_desk', { id: id }, 5000).then(function (res) {
		if (!res || !res.ok) { jawnosSwayDeskSent = ''; }
		setTimeout(jawnosNativeWindowsRefresh, 150);
	}, function () {
		jawnosSwayDeskSent = '';
	});
}

function jawnosNativeWindowsStart() {
	if (!jawnosNativeWindowsSupported()) { return; }
	jawnosNativeAppsLoad();
	if (typeof jawnosShellActiveWorkspace === 'function') {
		var active = jawnosShellActiveWorkspace();
		if (active) { jawnosSwayDeskSync(active); }
	}
	jawnosNativeWindowsRefresh();
	if (jawnosNativeWindowsTimer) { return; }
	jawnosNativeWindowsTimer = setInterval(function () {
		if (document.hidden) { return; }
		jawnosNativeWindowsRefresh();
	}, 2000);
}

$(function () { jawnosNativeWindowsStart(); });

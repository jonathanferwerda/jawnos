/* [[js-split]]
   windows.js is part 1. The rest live in windows/ in name order:
     00_store.js  - the encrypted IndexedDB store for window shells and previews
     01_storage.js  - windowSaver, retriever, appWindowOpener, windowjOpener
     02_fit.js  - minimise/restore/move, draggable, viewport/fit, phone check
     03_stack.js  - stacker, close, z-order, everythingMoves, dimension setter, background, drawer
     04_act.js  - appActSync, the act panel open/close message the beat no longer carries
     05_effects.js - wobble, stretch, bounce and the pile travel, on the Misc Window Effects switch
     06_emerge.js  - a new window pouring out of the control that opened it
     07_prefetch.js - an idle scan that keeps a picture of an appointment never opened
     08_zoom.js - per-window text zoom (Ctrl+Shift+ +/-), remembered per app
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */

var windows = [];

// A window's identity is its timestamp: window_<timestamp>,
// window_contents_<timestamp>, little_window_<timestamp>. Date.now() alone is
// not enough - a restore opens the whole desk in one pass, so several windows
// would mint the same millisecond and share one id, and closeWindow() (which
// addresses a window by id) could then take the wrong one down with it. This
// hands out a stamp no window on this page has used.
// [[window-timestamp]]
var jawnosLastWindowStamp = 0;
function jawnosWindowTimestamp(requested) {
	var stamp = parseInt(requested, 10);
	if (isNaN(stamp) || stamp <= 0) { stamp = Date.now(); }
	if (stamp <= jawnosLastWindowStamp) { stamp = jawnosLastWindowStamp + 1; }
	while (document.getElementById('window_' + stamp)) { stamp++; }
	jawnosLastWindowStamp = stamp;
	return stamp;
}
// [[/window-timestamp]]

// A window's stable identity: app, session or instance, and desk. A restore and
// a background refresh both need it because the server mints a new stamp on
// every render, so the id cannot carry a window across the two calls.
function jawnosWindowRefreshIdentity(app, terminal, instance, desk) {
	return String(app || '') + '|' + String(terminal || '') + '|' + String(instance || '') + '|' + String(desk || '');
}

// A live update walks the desk and asks each app's own opener to redraw its
// window. The opener (and its route) mints a fresh stamp, so the render can
// only find the window it means here. Entries expire: a refresh that never
// renders must not capture a later press's window.
var jawnosWindowRefreshTargets = {};
function jawnosWindowRefreshTargetSet(win) {
	var el = (win && win.jquery) ? win[0] : (win && win.nodeType === 1 ? win : null);
	if (!el || !el.getAttribute) { return false; }
	var app = el.getAttribute('app') || '';
	if (!app) { return false; }
	var key = jawnosWindowRefreshIdentity(app, el.getAttribute('data-terminal-id') || '', el.getAttribute('data-window-id') || '', el.getAttribute('workspace') || '');
	var list = jawnosWindowRefreshTargets[key] || (jawnosWindowRefreshTargets[key] = []);
	list.push({ el: el, at: Date.now() });
	return true;
}
function jawnosWindowRefreshTargetTake(app, terminal, instance, desk) {
	var now = Date.now();
	var take_key = function (key) {
		var list = jawnosWindowRefreshTargets[key];
		if (!list) { return null; }
		while (list.length) {
			var row = list.shift();
			if (!row || now - row.at > 20000) { continue; }
			if (!row.el || row.el.isConnected === false) { continue; }
			if (!list.length) { delete jawnosWindowRefreshTargets[key]; }
			return row.el;
		}
		delete jawnosWindowRefreshTargets[key];
		return null;
	};
	var found = take_key(jawnosWindowRefreshIdentity(app, terminal, instance, desk));
	if (found) { return found; }
	// A route may mint a stamp that names no desk; take the newest live target
	// for this app and instance instead.
	var prefix = String(app || '') + '|' + String(terminal || '') + '|' + String(instance || '') + '|';
	var best_key = '';
	var best_at = -1;
	for (var key in jawnosWindowRefreshTargets) {
		if (key.indexOf(prefix) !== 0) { continue; }
		var list = jawnosWindowRefreshTargets[key];
		if (!list || !list.length) { continue; }
		var last = list[list.length - 1];
		if (last && last.at > best_at) { best_at = last.at; best_key = key; }
	}
	return best_key ? take_key(best_key) : null;
}

// A restore names the stamp its window will wear before the server render
// arrives. The stored shell paints at that stamp; a route that mints its own
// (mailMaker's Date.now(), a bespoke opener's rightNow()) must adopt it too, or
// it appends a second window beside the shell. Keyed by identity and cleared
// when a render wearing a different stamp lands.
var jawnosWindowRestoreStamp = {};
function jawnosWindowRestoreStampSet(app, stamp, v) {
	if (!app || !stamp) { return false; }
	var terminal = (v && (v.terminal_id || '')) || '';
	var instance = (v && (v.window_id || '')) || '';
	var desk = (v && (v.workspace || '')) || '';
	var key = jawnosWindowRefreshIdentity(app, terminal, instance, desk);
	jawnosWindowRestoreStamp[key] = { stamp: String(stamp), at: Date.now() };
	return true;
}
function jawnosWindowRestoreStampTake(app, terminal, instance, desk, render_stamp) {
	var now = Date.now();
	var key = jawnosWindowRefreshIdentity(app, terminal, instance, desk);
	var row = jawnosWindowRestoreStamp[key];
	if (!row) {
		// the render may not know its desk; the newest match for the app and
		// instance is the restore's own
		var prefix = String(app || '') + '|' + String(terminal || '') + '|' + String(instance || '') + '|';
		for (var k in jawnosWindowRestoreStamp) {
			if (k.indexOf(prefix) !== 0) { continue; }
			if (!row || jawnosWindowRestoreStamp[k].at > row.at) { row = jawnosWindowRestoreStamp[k]; key = k; }
		}
	}
	if (!row) { return ''; }
	if (now - row.at > 30000) { delete jawnosWindowRestoreStamp[key]; return ''; }
	// The shell painting at the restore's own stamp is not the answer the
	// entry waits for: leave it for the server's render.
	if (render_stamp && String(row.stamp) === String(render_stamp)) { return row.stamp; }
	delete jawnosWindowRestoreStamp[key];
	return row.stamp;
}
function jawnosWindowRestoreStampForget(app, stamp, v) {
	var terminal = (v && (v.terminal_id || '')) || '';
	var instance = (v && (v.window_id || '')) || '';
	var desk = (v && (v.workspace || '')) || '';
	var key = jawnosWindowRefreshIdentity(app, terminal, instance, desk);
	var row = jawnosWindowRestoreStamp[key];
	if (row && String(row.stamp) === String(stamp)) { delete jawnosWindowRestoreStamp[key]; }
}
function jawnosWindowRestoreStampClear(app, terminal, instance, desk) {
	delete jawnosWindowRestoreStamp[jawnosWindowRefreshIdentity(app, terminal, instance, desk)];
}

// Apps that may hold more than one window on a desk. Everything else is one
// per workspace: a press raises and refreshes the copy already there.
var JAWNOS_WINDOW_MULTI = {
	terminal: 1, folders: 1, office: 1, office_app: 1, chat: 1, email: 1,
	editor: 1, ide: 1, internet: 1, web: 1, notes: 1, tasks: 1, people: 1
};
function jawnosWindowMulti(app) { return !!JAWNOS_WINDOW_MULTI[String(app || '')]; }
// Apps whose press reuses the open copy, but whose window menu offers a New
// Window row. Their state is already per-window, so a second copy is safe.
var JAWNOS_WINDOW_MULTI_ON_REQUEST = {
	gallery: 1, relational: 1, budget: 1, travel: 1, measures: 1,
	market: 1, store: 1, warehouse: 1
};
function jawnosWindowNewWindowAllowed(app) {
	app = String(app || '');
	return !!(JAWNOS_WINDOW_MULTI[app] || JAWNOS_WINDOW_MULTI_ON_REQUEST[app]);
}

// A per-app queue for the bespoke openers that mint their own stamp and cannot
// carry options.new_window. Only the explicit New Window press sets it, and it
// expires after 15 seconds so a stale press cannot capture a later open.
var windowTiledNewWindowApp = {};
function jawnosWindowNewWindowRequest(app) {
	if (!app) { return; }
	var list = windowTiledNewWindowApp[app] || (windowTiledNewWindowApp[app] = []);
	list.push({ at: Date.now() });
}
function jawnosWindowNewWindowIntent(app) {
	var list = windowTiledNewWindowApp[app];
	if (!list || !list.length) { return false; }
	var now = Date.now();
	while (list.length && now - list[0].at > 15000) { list.shift(); }
	if (!list.length) { delete windowTiledNewWindowApp[app]; return false; }
	return true;
}
function jawnosWindowNewWindowConsume(app) {
	var list = windowTiledNewWindowApp[app];
	if (!list || !list.length) { return; }
	list.shift();
	if (!list.length) { delete windowTiledNewWindowApp[app]; }
}

// The window menu's New Window row. It asks the app's opener for a fresh copy
// with options.new_window, the flag windowMaker reads to skip singleton reuse.
function jawnosWindowNewWindow(app, timestamp) {
	if (!app || typeof appWindowOpener !== 'function') { return false; }
	appWindowOpener(app, jawnosWindowTimestamp(), { visible: 'yes', new_window: true });
	return true;
}

// The live window of a singleton app on this desk, if one is open. A press
// wants that window; a background render with no desk prefers the active desk,
// then any copy. A stored shell is left to the shell adoption above.
function jawnosWindowSingletonWindow(app, terminal, instance, desk) {
	if (!app) { return null; }
	var here = desk || '';
	if (!here && typeof jawnosWorkspaceActiveId == 'function') { here = jawnosWorkspaceActiveId(); }
	var fallback = null;
	var found = null;
	var winds = document.querySelectorAll('.wind[app="' + app + '"]');
	for (var i = 0; i < winds.length; i++) {
		var el = winds[i];
		if (el.getAttribute('data-stored-shell') === '1') { continue; }
		if (terminal && (el.getAttribute('data-terminal-id') || '') !== terminal) { continue; }
		if (instance && (el.getAttribute('data-window-id') || '') !== instance) { continue; }
		var el_desk = el.getAttribute('workspace') || '';
		if (!fallback) { fallback = el; }
		if (here && el_desk === here) { found = el; break; }
	}
	return found || fallback;
}

var appt_containers = {
	're_details': 'det',
	'inventory_details': 'inventory',
	'app_details': 'reset',
	'appointment_display': 'appointment_configuration_grabber',
	're_tasks': 'tasks',
	're_measures': 'measures',
	're_register': 'register'
};

// The app_act row (measures, tasks, reset, configure, inventory, details,
// register) opens one panel at a time: opening any of them closes whichever
// other one was showing, so a second tap never leaves two panels stacked.
function appActExclusive(app, keep) {
	var appointment = $('.appointment[app="' + app + '"]');
	$.each(appt_containers, function(container, opener) {
		if (opener == keep) { return; }
		var panel = appointment.find('.' + container);
		if (panel.is(':visible')) { panel.hide(); }
	});
	if (typeof jawnosApptPanelsHidden == 'function') { jawnosApptPanelsHidden(appointment); }
}

var config_appt_containers = {
	'me_setting_list': 'me_settings',
	'backup_list': 'restore_list',
	'device_list': 'device_lister',
	'system_list': 'system_setting_lister',
	'configure_appointment_list': 'appointment_list_grabber',
	'misc_setting_list': 'misc_setting',
	'plat_setting_list': 'plat_setting',
	'pseudonym_list': 'pseudonym_setting_lister',
	'store_list': 'store_setting_lister',
	'tunnel_list': 'tunnel_lister'
}

// ---------------------------------------------------------------- tuning
//
// The window manager's geometry, offsets, thresholds and z-index bands are
// read from the stylesheet (manager.css :root), not hardcoded in a tuning
// branch here. The number passed as the fallback is the value the code used
// before the value had a name, so a bare page, a test harness and a browser
// with no variable all keep the same behaviour. A tuning change is then a CSS
// edit applied in place, not a script edit that forces a reload.
function jawnosWindowTune(name, fallback) {
	try {
		if (typeof getComputedStyle != 'function') { return fallback; }
		var root = (typeof document != 'undefined' && document) ? document.documentElement : null;
		if (!root) { return fallback; }
		var value = parseFloat(getComputedStyle(root).getPropertyValue(name));
		return isFinite(value) ? value : fallback;
	}
	catch (e) { return fallback; }
}

// A word-valued dial (a behaviour mode, not a measurement), read the same way.
function jawnosWindowTuneText(name, fallback) {
	try {
		if (typeof getComputedStyle != 'function') { return fallback; }
		var root = (typeof document != 'undefined' && document) ? document.documentElement : null;
		if (!root) { return fallback; }
		var text = String(getComputedStyle(root).getPropertyValue(name) || '').replace(/^\s+|\s+$/g, '');
		return text || fallback;
	}
	catch (e) { return fallback; }
}

var top_level_now = jawnosWindowTune('--window_top_level_base', 100);
var winLine = 0;
var fullXCount = 0;
var fullYCount = 0;
var jws = undefined;
var jopen = undefined;


function window_initializer(id) {
	var win = $(document.createElement('div'));
	win.setAttribute('id', id + '_window');
	var wind = $(win);
	var element = $('#' + id);
	var app = element.find('div');
	windows[id] = { formatted_name: app.attr('formatted_name') };
	// The name is a label, not markup: build the bar as DOM so a name with
	// angle brackets in it stays text.
	wind.empty().append($('<div>').attr('id', id + '_window').text(windows[id]['formatted_name'] || ''));
	wind.css({ 'left': '30%', 'bottom': 0, 'background-color': 'red', 'height': '80%', 'width': '70%' }).show();
}

// A window tile's identity, stable enough to keep a dragged order: a dialog's
// own id, a Terminal's session, a Folders window's id, or the app itself for
// the single-window apps. A desk may hold its own copy of a single-window app,
// so the app key carries the desk too.
function jawnosTaskbarWindowKey(v) {
	var el = $(v);
	var dialog_id = el.attr('data-dialog-id') || '';
	if (dialog_id) { return 'dialog:' + dialog_id; }
	var app = el.attr('app') || '';
	var terminal_id = el.attr('data-terminal-id') || '';
	if (terminal_id) { return 'terminal:' + terminal_id; }
	var window_id = el.attr('data-window-id') || '';
	if (window_id) { return 'window:' + window_id; }
	return 'app:' + app + '@' + (el.attr('workspace') || '');
}

// When a window entered the list. The server stamps every window with the
// moment it opened; a dialog is handed a sequence the first time it is seen (it
// is appended in the order it opened), so with no dragged order the tiles read
// left-to-right in the order they came up.
var jawnosTaskbarSeqSeen = 0;
function jawnosTaskbarWindowSeq(v) {
	var el = $(v);
	var timestamp = parseInt(el.attr('timestamp'), 10);
	if (!isNaN(timestamp) && timestamp > 0) { return timestamp; }
	var seen = parseInt(el.attr('data-taskbar-seq'), 10);
	if (!isNaN(seen) && seen > 0) { return seen; }
	jawnosTaskbarSeqSeen = Math.max(Date.now(), jawnosTaskbarSeqSeen + 1);
	el.attr('data-taskbar-seq', jawnosTaskbarSeqSeen);
	return jawnosTaskbarSeqSeen;
}

// The tiles in the order the person left them. Saved keys that no longer name
// an open window are dropped - a closed window has gone, so opening it again is
// a new one and belongs on the right - and tiles with no saved key follow in
// the order they were opened.
function jawnosTaskbarWindowOrderTiles(tiles) {
	var saved = (typeof jawnosBars != 'undefined' && jawnosBars.window_order) ? jawnosBars.window_order.slice() : [];
	// A mirror tile is not a window of this machine; it never enters the order.
	saved = saved.filter(function (k) { return String(k).indexOf('remote:') !== 0; });
	var live = {};
	// Keep the place of a window on any desk, not only the one in front: a saved
	// key names a window that is still open elsewhere.
	$('.wind').each(function () { live[jawnosTaskbarWindowKey(this)] = 1; });
	tiles.forEach(function (t) { live[t.key] = 1; });
	var pruned = saved.filter(function (k) { return live[k]; });
	if (pruned.length != saved.length && typeof jawnosBars != 'undefined') {
		jawnosBars.window_order = pruned;
		if (typeof jawnosTaskbarSave == 'function') { jawnosTaskbarSave('taskbar_window_order', JSON.stringify(pruned)); }
	}
	var pos = {};
	pruned.forEach(function (k, i) { if (pos[k] === undefined) { pos[k] = i; } });
	tiles.sort(function (a, b) {
		var ia = pos[a.key];
		var ib = pos[b.key];
		if (ia === undefined && ib === undefined) { return (a.seq - b.seq) || (a.index - b.index); }
		if (ia === undefined) { return 1; }
		if (ib === undefined) { return -1; }
		return (ia - ib) || (a.index - b.index);
	});
	return tiles;
}

// A cheap fingerprint of what the bar would draw, built from attributes and
// text only: no icon clone, no serialised HTML, no computed style. The view
// poll calls taskbarDisplayer every few seconds and a desk that has not moved
// must not pay for a rebuild it will throw away; on a full desk the old stamp
// was the same work as the paint (a clone and an outerHTML per window), and
// with two dozen open windows that one poll took most of a core.
function jawnosTaskbarCheapStamp() {
	var parts = [];
	parts.push('order:' + ((typeof jawnosBars != 'undefined' && jawnosBars.window_order) ? jawnosBars.window_order.join(',') : ''));
	var has_winds = true, has_dialogs = true;
	if (typeof document !== 'undefined' && typeof document.getElementsByClassName === 'function') {
		has_winds = document.getElementsByClassName('wind').length > 0;
		has_dialogs = document.getElementsByClassName('dialog_box').length > 0;
	}
	if (has_winds) $('.wind').each(function(i,v) {
		if (typeof jawnosWorkspaceWindowHere == 'function' && !jawnosWorkspaceWindowHere(this)) { return; }
		var el = $(v);
		var icon = el.find('.window_icon').first();
		parts.push('w' + [ jawnosTaskbarWindowKey(v), jawnosTaskbarWindowSeq(v),
			el.attr('app') || '', el.attr('timestamp') || '',
			el.attr('data-terminal-id') || '', el.attr('data-window-id') || '',
			el.attr('data-dialog-id') || '', el.find('.name_text').first().text(),
			icon.attr('src') || '', icon.attr('class') || '', icon.attr('style') || '',
			icon.attr('hint') || '', icon.text() || '' ].join('\u0001'));
	});
	if (has_dialogs) $('.dialog_box').each(function(i,v) {
		if ($(v).is('[hidden]')) { return; }
		var el = $(v);
		var title = el.attr('data-dialog-title') || el.find('.jawnos_dialog_title, .folders_dialog_title').first().text() || 'Dialog';
		parts.push('d' + [ el.attr('data-dialog-id') || '', title,
			el.attr('data-dialog-icon') || '/images/decipherable/windows.png',
			jawnosTaskbarWindowSeq(v) ].join('\u0001'));
	});
	// A remote desk's roster is part of the list; a new window on the host must
	// repaint the guest's bar even though no local .wind changed. The host's own
	// identity is part of the stamp too, so the tiles gain their target once the
	// peer roster has loaded.
	if (typeof jawnosNativeWindowsStamp === 'function') { parts.push('native:' + jawnosNativeWindowsStamp()); }
	var remote = (typeof jawnosWorkspaceRemoteRoster == 'function') ? jawnosWorkspaceRemoteRoster() : null;
	if (remote) {
		parts.push('rh:' + (remote.host ? (remote.host.uuid || remote.host.manager || '') : '') + ':'
			+ (remote.host && (remote.host.online == 1 || remote.host.online === true) ? '1' : '0'));
		$.each(remote.windows || [], function(i,w) {
			parts.push('r' + [ (w && w.key) || '', (w && w.app) || '', (w && w.title) || '',
				(w && w.visible) || '', (w && w.share_url) || '' ].join('\u0001'));
		});
	}
	return parts.join('\u0002');
}

// The taskbar's window list: one button per open window, in the order the
// windows were opened - oldest on the left, newest on the right - until the
// person drags a tile somewhere else. A dragged order is kept (the misc setting
// taskbar_window_order holds the window keys), and a window opened after that
// joins at the right-hand end. Raising a window never changes its place: the
// order is not the z-order. Dialog boxes count as windows too - the Alert, a
// folder question and a job's progress each get a tile - so any of them can be
// brought back or minimised from here.
function taskbarDisplayer(destination) {
	if (!destination) {
		destination = '#taskbar_windows';
	}
	if ($(destination).length == 0) { return; }
	var cheap = jawnosTaskbarCheapStamp();
	if ($(destination).attr('data-taskbar-cheap') === cheap) {
		appointment_chron();
		return;
	}
	var tiles = [];
	var timestamp = Date.now();
	$('.wind').each(function(i,v) {
		if (typeof jawnosWorkspaceWindowHere == 'function' && !jawnosWorkspaceWindowHere(this)) { return; }
		var icon = $(v).find('.window_icon');
		var formatted_name = $(v).find('.name_text').text();
		var new_icon = icon.clone();

		new_icon.attr('formatted_name', formatted_name);
		var terminal_id = $(v).attr('data-terminal-id') || '';
		if (terminal_id) { new_icon.attr('data-terminal-id', terminal_id); }
		// a named window instance (Folders, now) gets its own tile too
		var window_id = $(v).attr('data-window-id') || '';
		if (window_id) { new_icon.attr('data-window-id', window_id); }
		if (!new_icon.attr('src')) {
			new_icon.css({ 'font-size': '30px', 'height': '60px' });
		}
		// the icon's own press belongs to the window it was cloned from (it names
		// the title bar's window-menu action); in the bar the button's answer is
		// the only one wanted, or a press on a background window raises it and
		// then toggles it away
		new_icon.removeAttr('onclick data-jw-action data-jw-app data-jw-window');
		new_icon.removeClass('window_icon');
		new_icon.addClass('window_toggle_icon little_thumb');

		tiles.push({ key: jawnosTaskbarWindowKey(v), seq: jawnosTaskbarWindowSeq(v), index: tiles.length, html: new_icon.wrap('<span/>').parent().html() });

		new_icon.show();
	});
	// A dialog is a window for the bar's purposes: a minimised one keeps its
	// tile, while a closed Alert carries hidden="yes" and stays out of the list.
	$('.dialog_box').each(function(i,v) {
		if ($(v).is('[hidden]')) { return; }
		var dialog_id = $(v).attr('data-dialog-id');
		if (!dialog_id) {
			dialog_id = 'dialog_' + Math.random().toString(36).substring(2);
			$(v).attr('data-dialog-id', dialog_id);
		}
		var title = $(v).attr('data-dialog-title') || $(v).find('.jawnos_dialog_title, .folders_dialog_title').first().text() || 'Dialog';
		var icon_src = $(v).attr('data-dialog-icon') || '/images/decipherable/windows.png';
		var icon = $('<img class="window_toggle_icon little_thumb">').attr('src', icon_src)
			.attr('app', 'dialog').attr('formatted_name', title)
			.attr('data-dialog-id', dialog_id);
		tiles.push({ key: jawnosTaskbarWindowKey(v), seq: jawnosTaskbarWindowSeq(v), index: tiles.length, html: icon.wrap('<span/>').parent().html() });
	});
	// Native Sway windows join the bar through the desktop bridge, shaped like
	// the page's own tiles so one taskbar and one window menu cover both.
	if (typeof jawnosNativeTaskbarTiles === 'function') {
		var native_tiles = jawnosNativeTaskbarTiles();
		for (var nt = 0; nt < native_tiles.length; nt++) {
			tiles.push({ key: native_tiles[nt].key, seq: native_tiles[nt].seq,
				index: native_tiles[nt].index, html: native_tiles[nt].html });
		}
	}
	// Remote windows are not tiles on every bar: a desk another machine hosts is
	// a pool in the workspace switcher, so its host's windows appear only when the
	// person opens the switcher. The local windows above are this desk's own.
	// The dragged order when there is one, otherwise the order the windows were
	// opened in (see jawnosTaskbarWindowOrderTiles).
	jawnosTaskbarWindowOrderTiles(tiles);
	var html = '';
	var stamp = '';
	// The stamp deliberately leaves the z-index out: raising a window is not a
	// change to the list, and rebuilding identical tiles on every focus made the
	// buttons blink. The state pass (jawnosTaskbarPinsRefresh) still runs.
	$.each(tiles, function(i,v) { html += v.html; stamp += v.html + '\u0002'; });
	// The view poll calls windowBackgroundAdjuster every few seconds, and that
	// calls this. Rebuilding identical tiles emptied and refilled the bar each
	// time, which made every window button blink. Paint only when the list (its
	// order, names, icons or dialogs) really changed; the state pass below still
	// runs from jawnosTaskbarPinsRefresh on every call.
	if ($(destination).attr('data-taskbar-stamp') === stamp) {
		$(destination).attr('data-taskbar-cheap', cheap);
		appointment_chron();
		return;
	}
	$(destination).attr('data-taskbar-stamp', stamp);
	// A dialog gets its id and sequence in the build above; re-read the cheap
	// fingerprint so the next poll does not see those one-time writes as a change.
	$(destination).attr('data-taskbar-cheap', jawnosTaskbarCheapStamp());
	$(destination).html(html);
	if (typeof jawnosIconRetryScan == 'function') { jawnosIconRetryScan($(destination)[0]); }
	$(destination).find('.window_toggle_name').remove();
	$(destination).find('.window_toggle_icon').each(function(i,v) {
		var app = $(v).attr('app');
		var named = $(v).attr('formatted_name') || format_name(app);
		var terminal_id = $(v).attr('data-terminal-id') || '';
		var window_id = $(v).attr('data-window-id') || '';
		var dialog_id = $(v).attr('data-dialog-id') || '';
		var native_con = $(v).attr('data-native-con-id') || '';
		var rand = Math.random().toString(36).substring(2);
		// The button answers for its window itself (see the .window_toggle click):
		// the name is a plain label, and the shorthand rides beside it for a bar
		// too narrow to spell the name out. The label used to carry its own
		// windowRestorer, so pressing the name restored the window and then fell
		// through to the button's own answer, which is what made a press behave
		// like something other than a window manager's.
		// The app, the names and the ids are attributes, and a window's name is
		// text: build the wrapper as DOM so a name with markup stays a label.
		var wrapper = $('<span class="hover window_toggle" style="text-align:center;"></span>')
			.attr('id', rand).attr('app', app).attr('formatted_name', named)
			// the window's own stamp, so its menu can act on this window alone
			.attr('timestamp', $(v).attr('timestamp') || '');
		if (terminal_id) { wrapper.attr('data-terminal-id', terminal_id); }
		if (window_id) { wrapper.attr('data-window-id', window_id); }
		if (dialog_id) { wrapper.attr('data-dialog-id', dialog_id); }
		if (native_con) {
			wrapper.addClass('native_window_toggle')
				.attr('data-native-con-id', native_con)
				.attr('data-native-focused', $(v).attr('data-native-focused') || '0');
		}
		// A remote tile names the host it opens; the press never answers locally.
		if ($(v).attr('data-remote-host') !== undefined || $(v).attr('data-remote-manager') !== undefined) {
			wrapper.addClass('remote_window_toggle')
				.attr('data-remote-host', $(v).attr('data-remote-host') || '')
				.attr('data-remote-manager', $(v).attr('data-remote-manager') || '')
				.attr('data-remote-hostname', $(v).attr('data-remote-hostname') || '')
				.attr('data-remote-share-url', $(v).attr('data-remote-share-url') || '');
		}
		$(v).wrap(wrapper);
		$('#' + rand).append(' ').append($('<span class="window_toggle_name_text"></span>').text(named));
		$('#' + rand).append(' ').append($('<span class="window_toggle_shorthand"></span>').text(shorthand_name(named, 5)));
	});


	appointment_chron();
}

// The open windows live in the taskbar, and its own displayer is the one that
// knows their look. The app switcher used to borrow this function's table; it
// now builds its own picture cells (appSwitcherBuild in
// keyboard/03_editor_switcher.js), so the old destination branch is gone - it
// added a label to every .window_toggle on the page, not only the ones it drew.
function startMenuDisplayer() {
	return taskbarDisplayer();
}


$(document).on('click', '.window_toggle', function() {
	// a tile that was just dragged into a new place must not also answer as a
	// press (raise or minimise the window it holds)
	if (typeof jawnosTaskbarWindowDragAt != 'undefined' && Date.now() - jawnosTaskbarWindowDragAt < 300) { return; }
	// A native Sway window is a window of this desktop too: its tile asks the
	// desktop bridge to focus it rather than a page window.
	if ($(this).hasClass('native_window_toggle')) {
		if (typeof jawnosNativeWindowClick === 'function') { jawnosNativeWindowClick(this); }
		return;
	}
	// A remote tile is a window on another machine: open it there, where it lives.
	if ($(this).hasClass('remote_window_toggle')) {
		var remote_uuid = $(this).attr('data-remote-host') || '';
		var remote_manager = $(this).attr('data-remote-manager') || '';
		var remote_share = $(this).attr('data-remote-share-url') || '';
		// The host is beaming this window: open the live picture on the host.
		if (remote_share && typeof jawnosRemoteManagerWindow == 'function') {
			jawnosRemoteManagerWindow(remote_share, remote_uuid, $(this).attr('data-remote-hostname') || '', '', remote_manager);
			return;
		}
		if ((remote_uuid || remote_manager) && typeof jawnosRemoteManagerOpen == 'function') {
			jawnosRemoteManagerOpen(remote_uuid, remote_manager);
		}
		return;
	}

	var timestamp = Date.now();
	var dialog_id = $(this).attr('data-dialog-id') || '';
	// a dialog's tile answers for the dialog, not an app window
	if (dialog_id) {
		if (typeof jawnosLoadingPulse == 'function') { jawnosLoadingPulse($(this)); }
		jawnosDialogToggle(dialog_id);
		return;
	}
	var app = $(this).attr('app');
	// the tile beats while the window it answers for comes up
	if (typeof jawnosLoadingPulse == 'function') { jawnosLoadingPulse($(this)); }
	var terminal_id = $(this).attr('data-terminal-id') || '';
	var window_id = $(this).attr('data-window-id') || '';
	if (terminal_id || window_id) {
		// Several Terminal windows share the app name, and so do several Folders
		// windows, so the tile answers for the one window wearing its own id
		// rather than every window of the app.
		var tw = terminal_id
			? $('.wind[data-terminal-id="' + terminal_id + '"]')
			: $('.wind[data-window-id="' + window_id + '"]');
		if (!tw.length) { return; }
		if (!tw.is(':visible') || (typeof jawnosWindowEffectLeaving == 'function' && jawnosWindowEffectLeaving(tw))) {
			tw.show().attr('visible', 'yes');
			if (typeof jawnosWindowRestoreIn == 'function') { jawnosWindowRestoreIn(tw); }
			topLevelNow(tw);
			return;
		}
		var topmost = null, topz = -1;
		$('.wind:visible').each(function () {
			var z = parseInt($(this).css('z-index'), 10) || 0;
			if (z >= topz) { topz = z; topmost = this; }
		});
		if (topmost === tw.get(0)) {
			// the effect owns the hide when it is on
			if (!(typeof jawnosWindowMinimizeOut == 'function' && jawnosWindowMinimizeOut(tw))) { tw.hide(); }
			tw.attr('view', 'minimized');
		}
		else {
			topLevelNow(tw);
		}
		return;
	}
	var win = $('.wind[app="' + app + '"]');
	// a button on the taskbar answers for its window: a minimized one comes
	// back, the top one steps down, and any other rises
	if (!win.is(':visible') || (typeof jawnosWindowEffectLeaving == 'function' && jawnosWindowEffectLeaving(win))) {
		windowRestorer(timestamp,app);
		return;
	}
	var topApp = topWindow();
	if (app == topApp) {
		windowMinimizer(timestamp,app);
	} else {
		topLevelNow(win);
	}

});

// A full taskbar window list scrolls sideways. A trackpad's left/right swipe
// arrives as a horizontal wheel, and a mouse wheel with Shift held as a
// vertical one; either walks the window tiles along the bar. A plain vertical
// wheel is left alone, and a side taskbar (which scrolls vertically) is not
// claimed because its list does not overflow sideways.
function jawnosTaskbarWindowsWheel(e) {
	var node = e.target;
	if (!node || !node.closest) { return; }
	var list = node.closest('.taskbar_windows');
	if (!list || list.scrollWidth <= list.clientWidth) { return; }
	var dx = Number(e.deltaX) || 0;
	var dy = Number(e.deltaY) || 0;
	if (e.deltaMode === 1) { dx *= 16; dy *= 16; }
	else if (e.deltaMode === 2) { dx *= list.clientWidth; dy *= list.clientWidth; }
	var delta = (Math.abs(dx) >= Math.abs(dy) && dx) ? dx : (e.shiftKey ? dy : 0);
	if (!delta) { return; }
	e.preventDefault();
	list.scrollLeft += delta;
}
if ('onwheel' in document) {
	document.addEventListener('wheel', jawnosTaskbarWindowsWheel, { passive: false });
}

// A real tap/click/keypress marks intent. windowMaker brings an existing
// window to the top only when one happened a moment ago, so the background
// re-renders that refresh windows don't steal the top spot from what the
// person is actually looking at. Intentional opens (start menu, centre view,
// swipes) all come from a gesture, so they always qualify.
var lastUserGesture = 0;
// Where that gesture happened. A setting change or navigation inside a window
// names no window at its opener; the gesture is the only record that the
// render belongs to that window (see jawnosLastGestureWindow).
var jawnosLastGestureNode = null;
$(document).on('mousedown touchstart keydown click', function (ev) {
	lastUserGesture = Date.now();
	jawnosLastGestureNode = (ev && ev.target) ? ev.target : null;
});

// The window the last gesture came from, when it is this app's and instance's.
// A render asked for from inside a window is that window's refresh, not a new
// window; a press in the start menu or another app names no such window.
function jawnosLastGestureWindow(app, terminal, instance, desk) {
	if (!jawnosLastGestureNode || !app) { return null; }
	if (Date.now() - lastUserGesture > 60000) { return null; }
	var el = jawnosLastGestureNode.closest ? jawnosLastGestureNode.closest('.wind') : null;
	if (!el || (el.getAttribute('app') || '') !== app) { return null; }
	if (terminal && (el.getAttribute('data-terminal-id') || '') !== terminal) { return null; }
	if (instance && (el.getAttribute('data-window-id') || '') !== instance) { return null; }
	var el_desk = el.getAttribute('workspace') || '';
	if (desk && el_desk && el_desk !== desk) { return null; }
	return el;
}

// A rendered window is parsed once as inert DOM and read from there. jQuery
// used to re-parse the whole response for every attribute it read - ten parses
// of 40 KB on an ordinary app open. A template parse does not run the window's
// script; windowMaker still appends the response string, so the script runs
// exactly when it did before.
function windowResponseFragment(response) {
	var template = document.createElement('template');
	if (template && template.content) {
		template.innerHTML = response;
		return template.content;
	}
	// jawn-web has no <template>.content: a document fragment parses the same
	// inert DOM, so the window still mounts there (job 00000488).
	var fragment = document.createDocumentFragment();
	fragment.innerHTML = response;
	return fragment;
}

// $(response).filter('.wind') only ever matched a top-level element.
function windowResponseRoot(fragment) {
	var children = fragment.children;
	for (var i = 0; i < children.length; i++) {
		if (children[i].classList.contains('wind')) { return children[i]; }
	}
	return null;
}

// The browser's own identity for the window flow. window_id is page-local, so a
// reload used to split one window into two spans; hostname is the server's name,
// the same for every browser on this box. A random id minted once and kept in
// the desk's own localStorage family (jawnosStore) survives a reload and belongs
// to one browser, so its tabs share it and another machine never does. A page
// that cannot keep anything gets an id for this page only, which is no worse
// than the window id alone.
var jawnosWindowEventDeviceId = '';
function windowEventDeviceId() {
	if (jawnosWindowEventDeviceId) { return jawnosWindowEventDeviceId; }
	var id = '';
	if (typeof jawnosStore != 'undefined' && jawnosStore) {
		try { id = jawnosStore.get('window_events', 'device_id', 'window_event_device_id') || ''; } catch (e) { id = ''; }
	}
	if (!id) {
		try { id = (window.crypto && crypto.randomUUID) ? crypto.randomUUID() : ''; } catch (e) { id = ''; }
		if (!id) { id = 'd' + Date.now().toString(36) + Math.random().toString(36).slice(2, 12); }
		if (typeof jawnosStore != 'undefined' && jawnosStore) {
			try { jawnosStore.set('window_events', 'device_id', id, 'window_event_device_id'); } catch (e) {}
		}
	}
	jawnosWindowEventDeviceId = String(id);
	return jawnosWindowEventDeviceId;
}

// A window transition (open, close, minimize, restore) is a row of its own, so
// the clothesline can rebuild the day's window flow instead of reading the one
// layout snapshot the websockets row keeps. The tab socket is the one that
// speaks for the page as a whole, the same socket the act frame uses. An event
// the socket cannot take is dropped, not queued: the layout beat still carries
// what is open, and a stale transition delivered later would be worse than a
// missing one.
function windowEventSend(event, app, window_id) {
	if (typeof ws !== 'object' || !ws) { return; }
	var socket = ws['tab'];
	if (!socket || socket.readyState != 1) { return; }
	try {
		socket.send(JSON.stringify({ type: 'window_event', event: event, app: app, window_id: window_id, device_id: windowEventDeviceId() }));
	} catch (e) {}
}

// ---- the tab's window history -------------------------------------------------
// What has been opened and closed in this tab, newest last, kept in session
// storage so it survives a reload with the panels that came back. It carries a
// title, an app and a window id only - no page data - and the Guide reads it as
// context so a window opened since its last turn is not invisible to it.
var JAWNOS_WINDOW_HISTORY_KEY = 'jawnos_window_history';
var JAWNOS_WINDOW_HISTORY_MAX = 24;

function jawnosWindowHistoryList() {
	var list = [];
	try {
		var parsed = JSON.parse(sessionStorage.getItem(JAWNOS_WINDOW_HISTORY_KEY) || '[]');
		if (Array.isArray(parsed)) { list = parsed; }
	} catch (e) { list = []; }
	return list;
}

function jawnosWindowHistoryRecord(event, app, id, title) {
	if (!event) { return; }
	var list = jawnosWindowHistoryList();
	list.push({
		event: String(event),
		app: String(app || ''),
		id: String(id || ''),
		title: String(title || '').replace(/\s+/g, ' ').slice(0, 80),
		at: Date.now()
	});
	if (list.length > JAWNOS_WINDOW_HISTORY_MAX) { list = list.slice(list.length - JAWNOS_WINDOW_HISTORY_MAX); }
	try { sessionStorage.setItem(JAWNOS_WINDOW_HISTORY_KEY, JSON.stringify(list)); } catch (e) {}
}

function jawnosWindowHistoryRecent(limit) {
	var list = jawnosWindowHistoryList();
	limit = parseInt(limit, 10);
	if (!(limit > 0)) { limit = 12; }
	return list.slice(-limit);
}

function windowMaker(response, fragment, refreshWin, options) {
	if (response == '') { return; }
	// A refresh names its window: a setting change or navigation inside an
	// open window re-renders that window, it does not open another. The
	// server stamps every render with a fresh window_<timestamp> id, which
	// would miss the exact-id match below and append a duplicate window
	// beside the one the person is looking at (the old window never
	// closes). Restamp the render onto the named window so it lands in
	// place, keeping its position, size and state, exactly as a caller
	// that sends the existing window's timestamp already achieves.
	var refreshId = '';
	var rwEl = null;
	// A caller named a window but it resolved to nothing (an empty jQuery,
	// a closed window): remember that, so the adoption below can fall back
	// to the live window of this app and instance instead of appending.
	var refresh_given = !!refreshWin;
	if (refreshWin) {
		try {
			var rw = (typeof refreshWin === 'string')
				? (refreshWin.charAt(0) === '#' ? $(refreshWin) : document.getElementById(refreshWin.replace(/^#/, '')))
				: refreshWin;
			rwEl = (rw && rw.jquery) ? rw[0] : rw;
			if (rwEl && rwEl.getAttribute) { refreshId = rwEl.getAttribute('id') || ''; }
		} catch (e) { refreshId = ''; }
	}
	// No window named: infer the window this render belongs to. In order: the
	// still-marked shell a restore painted, the stamp a restore named before
	// its shell landed, the window a live update is redrawing, and the window
	// the last gesture came from. Without this a render that minted its own
	// stamp (a route answering a restore, an updater re-running an opener)
	// matched nothing below and appended a duplicate window beside the one
	// already on the desk.
	var shell_probe = null;
	var shell_root = null;
	if (!refreshId && typeof response === 'string') {
		try {
			shell_probe = fragment || windowResponseFragment(response);
			shell_root = windowResponseRoot(shell_probe);
		} catch (e) { shell_probe = null; shell_root = null; }
	}
	if (!refreshId && shell_root) {
		var shell_app = String(shell_root.getAttribute('app') || '').replace(/[^A-Za-z0-9_-]/g, '');
		if (shell_app) {
			fragment = shell_probe;
			var shell_terminal = (shell_root.getAttribute('data-terminal-id') || '');
			var shell_instance = (shell_root.getAttribute('data-window-id') || '');
			var shell_stamp = String(shell_root.getAttribute('id') || '').replace(/^window_/, '');
			var shell_desk = '';
			var restore_stamp_used = false;
			if (typeof windowTiledOpenDesk != 'undefined' && windowTiledOpenDesk[shell_stamp] !== undefined) { shell_desk = windowTiledOpenDesk[shell_stamp]; }
			else if (!shell_terminal && !shell_instance && typeof windowTiledOpenDeskApp != 'undefined' && windowTiledOpenDeskApp[shell_app] !== undefined) { shell_desk = windowTiledOpenDeskApp[shell_app]; }
			// A still-marked shell for this app, instance and desk is this
			// restore's window: adopt it and the restamp below lands the render
			// in place. The mark is the guard, so a press with no shell beside
			// it still opens a new window.
			var shells = document.querySelectorAll('.wind[app="' + shell_app + '"][data-stored-shell="1"]');
			for (var si = 0; si < shells.length; si++) {
				var sh = shells[si];
				if (shell_terminal && (sh.getAttribute('data-terminal-id') || '') !== shell_terminal) { continue; }
				if (shell_instance && (sh.getAttribute('data-window-id') || '') !== shell_instance) { continue; }
				var sh_desk = sh.getAttribute('workspace') || '';
				if (shell_desk && sh_desk && sh_desk !== shell_desk) { continue; }
				rwEl = sh;
				refreshId = sh.getAttribute('id') || '';
				refreshWin = sh;
				break;
			}
			// A restore names its stamp before the shell has landed. A route
			// that mints its own adopts the opener's stamp here, so the render
			// and the shell are one window however they race.
			if (!refreshId && typeof jawnosWindowRestoreStampTake == 'function') {
				var restore_stamp = jawnosWindowRestoreStampTake(shell_app, shell_terminal, shell_instance, shell_desk, shell_stamp);
				if (restore_stamp) { refreshId = 'window_' + restore_stamp; rwEl = null; restore_stamp_used = true; }
			}
			// A live update registers each window it redraws; adopt it so the new
			// build replaces that window instead of opening a second one.
			if (!refreshId && typeof jawnosWindowRefreshTargetTake == 'function') {
				var refresh_el = jawnosWindowRefreshTargetTake(shell_app, shell_terminal, shell_instance, shell_desk);
				if (refresh_el) {
					rwEl = refresh_el;
					refreshId = refresh_el.getAttribute('id') || '';
					refreshWin = refresh_el;
				}
			}
			// A setting change or navigation inside an open window names no
			// window at the opener: the gesture that asked for it does. A render
			// asked for from inside this app's own window belongs to that window;
			// a start-menu press or a link in another app still opens a new one.
			if (!refreshId && typeof jawnosLastGestureWindow == 'function') {
				var gesture_win = jawnosLastGestureWindow(shell_app, shell_terminal, shell_instance, shell_desk);
				if (gesture_win) {
					rwEl = gesture_win;
					refreshId = gesture_win.getAttribute('id') || '';
					refreshWin = gesture_win;
				}
			}
			// One copy per workspace: a start-menu press on a singleton app belongs to
			// the copy already on this desk, not a second window beside it. Terminal and
			// Folders carry instance ids and stay multi; the multi map names the apps
			// that may hold a second window. A New Window action suppresses this.
			var new_window_intent = !!((options && options.new_window) || jawnosWindowNewWindowIntent(shell_app));
			if (!refreshId && !jawnosWindowMulti(shell_app) && !new_window_intent) {
				var singleton_win = jawnosWindowSingletonWindow(shell_app, shell_terminal, shell_instance, shell_desk);
				if (singleton_win) {
					rwEl = singleton_win;
					refreshId = singleton_win.getAttribute('id') || '';
					refreshWin = singleton_win;
				}
			}
			if (new_window_intent) { jawnosWindowNewWindowConsume(shell_app); }
			// The named target died between the call and this render —
			// a concurrent refresh replaced the very contents the
			// caller captured its element from (two lockdown refreshes
			// firing foldersOpener in one tick did exactly this). The
			// caller asked for a refresh, not a new window: adopt the
			// live window of this app and instance (its desk if one
			// matches, else the first) instead of appending beside it.
			if (!refreshId && refresh_given) {
				var live_wins = document.querySelectorAll('.wind[app="' + shell_app + '"]');
				var live_fallback = null;
				for (var li = 0; li < live_wins.length; li++) {
					var lw = live_wins[li];
					if (shell_terminal && (lw.getAttribute('data-terminal-id') || '') !== shell_terminal) { continue; }
					if (shell_instance && (lw.getAttribute('data-window-id') || '') !== shell_instance) { continue; }
					if (!live_fallback) { live_fallback = lw; }
					var lw_desk = lw.getAttribute('workspace') || '';
					if (shell_desk && lw_desk && lw_desk !== shell_desk) { continue; }
					rwEl = lw;
					refreshId = lw.getAttribute('id') || '';
					refreshWin = lw;
					live_fallback = null;
					break;
				}
				if (!refreshId && live_fallback) {
					rwEl = live_fallback;
					refreshId = live_fallback.getAttribute('id') || '';
					refreshWin = live_fallback;
				}
			}
			// The render found its window; a restore stamp that named the shell
			// has done its job and must not capture a later press.
			if (refreshId && !restore_stamp_used && typeof jawnosWindowRestoreStampClear == 'function') {
				jawnosWindowRestoreStampClear(shell_app, shell_terminal, shell_instance, shell_desk);
			}
		}
	}
	if (refreshId && typeof response === 'string') {
		var probe = fragment || windowResponseFragment(response);
		var proot = windowResponseRoot(probe);
		var freshId = proot ? proot.getAttribute('id') : undefined;
		if (freshId && freshId !== refreshId) {
			var freshStamp = String(freshId).replace(/^window_/, '');
			if (freshStamp && response.indexOf('window_' + freshStamp) >= 0) {
				response = response.split('window_' + freshStamp).join(refreshId);
				// The render adopts the named window's stamp as well as
				// its id: the freshness guard below compares the render's
				// timestamp attribute against the window's, and a caller
				// whose stamp was minted a millisecond before the
				// window's own (a restore's shell stamp is bumped to stay
				// unique) would lose it and leave the shell's stale
				// contents standing behind a live-looking window.
				var refreshStamp = (rwEl && rwEl.getAttribute) ? (rwEl.getAttribute('timestamp') || '') : '';
				// A stamp with no window element behind it is the restore's own
				// stamp, named before its shell painted: the render must wear it
				// too, so the shell's later arrival is the same id, not a second
				// window.
				if (!refreshStamp) { refreshStamp = String(refreshId).replace(/^window_/, ''); }
				if (refreshStamp && refreshStamp !== freshStamp) {
					response = response.split('timestamp="' + freshStamp + '"').join('timestamp="' + refreshStamp + '"');
				}
				fragment = null;
			}
		}
	}
	fragment = fragment || windowResponseFragment(response);
	var first_element = fragment.firstElementChild;
	var root = windowResponseRoot(fragment);
	var window_id = root ? root.getAttribute('id') : undefined;
	var window_app = root ? root.getAttribute('app') : undefined;
	var window_terminal_id = (root && root.getAttribute('data-terminal-id')) || '';
	var window_instance_id = (root && root.getAttribute('data-window-id')) || '';
	var app = window_app;

	var timestamp = root ? root.getAttribute('timestamp') : undefined;
	// The desk this render is for. A press or a restore names it; a background
	// refresh names none and may touch every copy of the app on the page.
	var open_stamp = String(window_id || '').replace(/^window_/, '');
	var open_desk = '';
	if (windowTiledOpenDesk[open_stamp] !== undefined) { open_desk = windowTiledOpenDesk[open_stamp]; }
	else if (!window_terminal_id && !window_instance_id && windowTiledOpenDeskApp[window_app] !== undefined) { open_desk = windowTiledOpenDeskApp[window_app]; }
	// A render that already names a window on the page belongs to that one node,
	// not to every copy of the app: the stored shell is painted for the same id
	// just before the server's render, and both must land on the same window.
	var exact_window_id = window_id || '';
	// $(response).find('.window_contents').html(), read from the same parse
	var contents_element = fragment.querySelector('.window_contents');
	var contents_html = contents_element ? contents_element.innerHTML : '';
	// The rendered header's own stamp, for the case where the window stamp says
	// the whole render is older but the header it carries is the newer write.
	var incoming_header = fragment.querySelector('.appointment_header_background');
	var json_storage = storage || sessionStorage.getItem('window_storage');
	var storage = JSON.parse(json_storage) ? JSON.parse(json_storage) : {};
	var matches = 0;
	var locked = 'no';
	var carry_on = 0;
	// a stored shell this call landed a live render in; unmarked below,
	// once the drag repair has read the mark
	var landed_shell = null;
	// only a window appended by this call pours out of a control; a re-render
	// or a restore keeps the place and the manners it already had
	var made = 0;
	try {
		// One native pass over the windows instead of a jQuery wrap per node.
		var winds = document.querySelectorAll('.wind');
		for (var wi = 0; wi < winds.length; wi++) {
			var v = winds[wi];
			var app_attr = v.getAttribute('app');
			var app_timestamp = v.getAttribute('timestamp');
			var existing_terminal_id = v.getAttribute('data-terminal-id') || '';
			var existing_instance_id = v.getAttribute('data-window-id') || '';
			if (exact_window_id && v.getAttribute('id') !== exact_window_id) { continue; }
			// Terminals are several windows of one app, and so are Folders windows.
			// Only the same session (or the same named window) may refresh a window;
			// a different one is a new window, not a redraw.
			if (app_attr == window_app && (!window_terminal_id || !existing_terminal_id || existing_terminal_id == window_terminal_id) && (!window_instance_id || !existing_instance_id || existing_instance_id == window_instance_id)
				&& (!open_desk || (v.getAttribute('workspace') || '') == open_desk)) {
				var wind_el = $(v);
				var ow = wind_el.width();
				var oh = wind_el.height();
				var ol = wind_el.css('left');
				var ot = wind_el.css('top');
				matches = 1;
				var id = first_element ? first_element.getAttribute('id') : undefined;
				var response_timestamp = first_element ? first_element.getAttribute('timestamp') : undefined;
				if (response_timestamp >= (numeral(app_timestamp).value())) {
					var window_saver = sessionStorage.getItem('window_storage');


					var view = JSON.parse(window_saver) || {};
					// A Terminal session or Folders window is saved under its own
					// instance, not its app name; the record for this one decides
					// whether its contents were showing.
					var view_record = view[window_app];
					if (!view_record) {
						var view_instance = window_terminal_id || window_instance_id || '';
						var view_desk = v.getAttribute('workspace') || '';
						view_record = view[window_app + '|' + view_instance + '|' + view_desk];
					}
					wind_el.find('script').remove();
					var blci = wind_el.find('.budget_current_information');
					if (app_attr == 'video' || app_attr == 'screen' || app_attr == 'camera') {

					}
					else {
						wind_el.find('.window_contents').html(contents_html);
						// The refresh landed: the window's stamp becomes the
						// render's, so an older refresh still in flight
						// fails the comparison above instead of overwriting
						// this newer one when it arrives out of order. The
						// outer element is never replaced on a refresh, so
						// without this its stamp stayed at the first open
						// and every stale render passed the guard.
						if (response_timestamp) { v.setAttribute('timestamp', response_timestamp); }
						// A stored shell showing a live render is a window
						// now, not a shell: remember to unmark it once the
						// drag repair below has read the mark (it decides
						// the clone's widget rebuild from it), so a later
						// restore's fallback (mailMaker's) finds that
						// restore's own shell instead of reusing this one.
						landed_shell = v;
						$('#' + id).width(ow).height(oh);
						$('#' + id).css({ 'left': ol, 'top': ot });
					}

					locked = v.getAttribute('locked');
					var new_v = $('#' + id);
					if (new_v.attr('pre_dimensioned') != 1) {
					//	new_v.css({ 'top': view[window_app].top, 'left': (view[window_app].left), 'height': view[window_app].height, 'width': view[window_app].width});
					}
					if (view_record && view_record.wc == false) {
						$('#window_contents_' + timestamp).hide();
					}
					// Reopening the app brings it to the top; a background refresh
					// that merely re-renders it does not. This used to target the
					// timestamp of the *response*, which is not the window on the
					// page yet, so it raised nothing at all.
					if (Date.now() - lastUserGesture < 1500) {
						topLevelNow(wind_el);
					}
					var blci2 = $(new_v).attr('current_information');
					if (blci.attr('status') == 'open' || blci2) {
						var circumstance = blci2 || blci.attr('circumstance');
						if (typeof budgetLight === 'function') { budgetLight(app_attr,circumstance,'open'); }
					}
					carry_on = 1;
					// A press made against the prediction waited for this render. A
					// restored shell already gave it an append (and replayed there),
					// but a press made while the shell stood waiting has no second
					// append: this matched render is where it reaches the server's
					// own markup.
					if (typeof jawnosPredictionPressQueue != 'undefined' && jawnosPredictionPressQueue && typeof jawnosPredictionPressQueue.replay == 'function') {
						jawnosPredictionPressQueue.replay(wind_el[0]);
					}
					// the render is the window's newest state: write it back for the
					// next reload once the burst of frames has settled
					if (typeof jawnosWindowsShellCaptureSoon == 'function') { jawnosWindowsShellCaptureSoon(wind_el, 1200); }
				}
				else {
					// The window stamp is the shell's own; a delayed render can be
					// older than it while its header is the newer write. Trust the
					// header's own stamp, and let jawnosHeaderApply refuse an older one.
					if (incoming_header && typeof jawnosHeaderApply == 'function') {
						jawnosHeaderApply(app_attr, incoming_header.outerHTML, incoming_header.getAttribute('last_update') || incoming_header.getAttribute('last_updated') || 0);
					}
					matches = 1;
				}
			}
		}
			
		if (matches == 0 && response != "null") {
			$('#browser').append('' + response + '');
			made = 1;
			// only a window that was really appended is an open: a re-render or a
			// restore of a window already on the desk matched above and is not one
			windowEventSend('open', app, window_id);
			// the Guide's window history: a title and app, so a later turn knows what
			// came on screen even when the panel predates the window
			var made_window = window_id ? document.getElementById(window_id) : null;
			jawnosWindowHistoryRecord('open', app, window_id, made_window ? $(made_window).find('.name_text').first().text() : '');
			if (typeof jawnosIconRetryScan == 'function') { jawnosIconRetryScan(document.getElementById(window_id)); }
			// The desk the window belongs to, and its pile, are set before the
			// reorganizer lays it into a slot.
			if (typeof jawnosWorkspaceWindowNew == 'function') { jawnosWorkspaceWindowNew($('#' + window_id), open_desk); }
			// A window that is new to this page never inherits a media unlock: the
			// token belongs to the window that asked for the print. A restored
			// window (or one opened beside another) draws its locked view.
			if (app == 'gallery' || app == 'music' || app == 'folders' || app == 'health') {
				var media_root = $('#' + window_id).find('#' + app).first();
				if (media_root.length && media_root.attr('unlock')) {
					if (typeof jawnosMediaLockdown === 'function') { jawnosMediaLockdown(app, true); }
					else { media_root.attr('unlock', ''); }
					if (typeof jawnosMediaRefresh === 'function') {
						setTimeout(function () { jawnosMediaRefresh([app]); }, 0);
					}
				}
			}
			websocketStart(app);
			// a window closed with its budget light open comes back with the light
			// open: the server rendered the app's ci setting onto the panel
			if (typeof budgetLightRestore === 'function') { budgetLightRestore(app); }
			carry_on = 1;
			// A window that is standing is worth keeping even when the emerge
			// motion is off (or the desk never closes it): the settle capture is
			// gone in that case, and only the slow idle sweep would reach it.
			if (typeof jawnosWindowsShellCaptureSoon == 'function') { jawnosWindowsShellCaptureSoon($('#' + window_id), 1500); }
			// a pinned window keeps the place it was saved at, rescaled onto this
			// screen; an unpinned one cascades in with the others
			if (typeof windowPlaceRestore === 'function') { windowPlaceRestore($('#' + window_id)); }
			if ($('#' + window_id).attr('pre_dimensioned') != 1) {
				windowReorganizer(window_id);
			}
			else {
				topLevelNow($('#' + window_id));
			}
		}
		jws = undefined;
		if (carry_on == 1) {
			// The render is the header's newest state. Keep the app's stored picture
			// and shell current even when the window was opened rather than pushed:
			// the next prediction then paints what this window is showing.
			if (incoming_header && typeof jawnosEmergePreviewHeaderUpdate == 'function') {
				var rendered_stamp = Number(incoming_header.getAttribute('last_updated') || incoming_header.getAttribute('last_update') || 0) || 0;
				jawnosEmergePreviewHeaderUpdate(app, incoming_header.outerHTML, rendered_stamp);
			}
			// A Weather window re-rendered by a background refresh lost its
			// reading with the old markup; ask for it again. Its own opener does
			// the same on a restore, and weatherLoad drops the duplicate.
			if (app == 'weather' && matches == 1 && typeof weatherLoad === 'function') {
				weatherBind();
				weatherLoad();
			}
			if (!windowPhoneChecker() && !$('#window_id').hasClass('ui-draggable')) {

			}
			else if (windowPhoneChecker() && matches == 0) {
				$('#' + window_id).css( {'width':'100%','height':'71.28%'});
			}
			// A relayed render's dressing script carries the rendering machine's
				// CSP nonce, so this page refuses it and the contents never tuck
				// under the title bar (the app's own top bar hides behind it). Dress
				// the contents here, as the emerge preview does for parsed markup.
				try { var dressed_win = document.getElementById(window_id); if (dressed_win && typeof jawnosEmergePreviewWindowFit == 'function') { jawnosEmergePreviewWindowFit(dressed_win); } } catch (e) {}
				windowFit($('#' + window_id));
			$('#' + window_id).find('.unlock').droppable({
				drop: function(event, ui) {
					var app = $(this).attr('app');
					qrcode_generator(app);
				}
			});
			win = $('#' + window_id);
			windowDraggable(win);
			if (landed_shell) { landed_shell.removeAttribute('data-stored-shell'); }
			// The details form is fetched on demand. Asking for it once the window
			// is drawn keeps the first press of the details control instant without
			// putting the form back on the page: the fetch lands hidden, and the
			// press just shows it. Idle time is used when the browser offers it, so
			// the open itself is never delayed by it.
			if (typeof appSectionGrabber === 'function') {
				var details_here = win.find('.app_section_placeholder[section="details"]');
				if (details_here.length) {
					var prefetch = function() { appSectionGrabber(app, 'details', win); };
					if (window.requestIdleCallback) { requestIdleCallback(prefetch, { timeout: 2500 }); }
					else { setTimeout(prefetch, 600); }
				}
			}
			if (isJson(jopen)) {
				var v = {};
				v.jopen = JSON.parse(jopen);
				jopen = undefined;
				v.scrollTop = win.attr('scrollTop');
				windowjOpener(win,v);

			}

			if (us['in'][app]) {
				us['out'][app] = document.getElementById(app + '_scr');
				us['out'][app].srcObject = us['in'][app].stream;
			}
			if (me['in'][app]) {
				me['out'][app] = document.getElementById(app + '_vid');
				me['out'][app].srcObject = me['in'][app].stream;
			}
			var appointments = win.find('.appointment');
			$.each(appointments, function(n,val) {
				var notes = jawnosAppFieldGet(app, 'notes');
				var ago = jawnosAppFieldGet(app, 'ago');
				var duration = jawnosAppFieldGet(app, 'duration');
				$(val).find('.notes').val(notes);
				$(val).find('.ago').val(ago);
				$(val).find('.duration').val(duration);
			});
			transactionStorageRetriever(app);
			if (typeof jawnosTimePreviewPaintApp === 'function') { jawnosTimePreviewPaintApp(app); }
			// A terminal rendered or re-rendered by the window manager gets its
			// engine bound here; its own opener has already done this on a fresh open.
			if (typeof terminalInit === 'function' && win.find('.terminal_app').length) { terminalInit(); }
			windowSaver();
			openAttributeReopener(app);
			appointment_chron();
			// the bottom line comes back on the reading the person last chose,
			// not on the evaluation a fresh render starts with
			if (typeof appointmentStatsRestore === 'function') { appointmentStatsRestore(win); }
			textareaUpgrader();
			if (!appDetailsScroll[app]) { appDetailsScroll[app] = { reload: 0, position: 1 }; }

			if (win.width() >= numeral($(window).width() * .98).value() ) {
				if (windowPhoneChecker()) {
					if (win.height() >= numeral($(window).height() * .89).value() ) {
						win.find('.restore_button').show();
						win.find('.maximize_button').hide();
					}
				}
				else {
					win.find('.restore_button').show();
					win.find('.maximize_button').hide();
					// a share of the viewport, not its pixel width: the page zoom
					// scales a pixel width past the screen
					win.css('width', '100%');
				}
			}
			if (numeral(win.css('left')).value() >= numeral($(window).width() - 40 ).value() ) {
				win.css({'left':'0px'});
			}
			if (numeral(win.css('top')).value() <= 40 ) {
				win.css({'top':'40px'});
			}
			if (numeral(win.css('top')).value() >= numeral($(window).height() - 40).value() ) {
				win.css({'top':'40px'});
			}
			if (numeral(win.css('right')).value() > numeral($(window).width() + 80).value()) {
				win.css({'left': '0px' });
			}
		}
	} catch (err) { console.log('no win: ', err); }
	// a press that answered with a window already on the desk has no new slot:
	// give the reserved one back
	windowTiledRelease(timestamp);
	windowDimensionSetter($('#' + window_id));
	// The window's contents wear this app's remembered text zoom from its first
	// paint; a background refresh keeps it because the contents wrapper stays.
	if (window_id && typeof jawnosWindowZoomApply === 'function') { jawnosWindowZoomApply($('#' + window_id)); }
	// This render has landed; a later frame is a background refresh again.
	if (open_stamp) { delete windowTiledOpenDesk[open_stamp]; }
	if (windowTiledOpenDeskApp[window_app] !== undefined) { delete windowTiledOpenDeskApp[window_app]; }
	// A preview dismissed while this window was on its way (a click on it, or the
	// same control pressed again) cancels the window too: the press meant "never
	// mind", not a delayed open. Taken back before the emerge motion would show it.
	if (made && typeof jawnosWindowEmergeDismissed === 'function' && jawnosWindowEmergeDismissed($('#' + window_id))) {
		return window_id;
	}
	if (made && typeof jawnosWindowEmerge === 'function') { jawnosWindowEmerge($('#' + window_id)); }
	return window_id;
}

// Where a window's top may sit: under the top bar, and under the clothesline
// too when the desk wears one and this device keeps windows below it - on every
// device, not only phones. headerHeight
// is the measured line jawnosBarsApply writes whenever a bar takes the top
// edge; reservedSpots is only refreshed by a printer, and a desk with a
// background picture never draws one - a stale 0 there put a reload's cascade
// at the very top, under the bar. The rail's band comes from its setting, not
// from clothesLinePos' first paint: clothesLineHeight is seeded at parse, while
// `exists` only turns on once a garment has been drawn - and a reload restores
// its windows before that, which put the default pile over the clothesline.
// Whether windows may cover the clothesline: a per-device Misc setting seeded
// into jawnos_bar_settings. Off (the default) keeps a window's top under the
// rail; on leaves only the top bar as the line.
function jawnosWindowsCoverClotheslines() {
	return (typeof jawnos_bar_settings != 'undefined' && jawnos_bar_settings['windows_cover_clotheslines'] === 'on');
}
function jawnosWindowsCoverClotheslinesApply(value) {
	if (typeof jawnos_bar_settings == 'undefined') { jawnos_bar_settings = {}; }
	jawnos_bar_settings['windows_cover_clotheslines'] = (value === 'on' || value === true) ? 'on' : 'off';
	if (typeof windowTopLineApply == 'function') { windowTopLineApply(); }
	if (typeof jawnosWindowFootApply == 'function') { jawnosWindowFootApply(); }
}
function windowTopLimit() {
	var limit = (typeof headerHeight != 'undefined') ? Math.max(0, headerHeight || 0) : (reservedSpots['header'] || 0);
	if (!jawnosWindowsCoverClotheslines() && typeof clothesLineHeight != 'undefined' && clothesLineHeight > 0) {
		limit = limit + clothesLineHeight + ((typeof clothesLinePos != 'undefined' && clothesLinePos['bordersize']) || 0);
	}
	return limit;
}

// The line can move after the windows are already on the desk: the rail hangs
// its first garments a beat after a reload, its height or its on/off switch
// changes, or a top bar finally takes the edge. A tiled window is placed from
// its pile's anchor, so the pile keeps the old line until it is laid out again.
// clotheslineHanger calls this after a paint, the one place the band moves; the
// guard makes the many repaints that do not move it free.
var windowTopLineLast = null;
function windowTopLineApply() {
	var line = windowTopLimit();
	if (windowTopLineLast !== null && line === windowTopLineLast) { return; }
	windowTopLineLast = line;
	if (typeof windowTiledRelayout == 'function') { windowTiledRelayout(); }
}

// The same ceiling for the panels that float over the desk instead of riding in
// a window - a keyboard, the Guide's associate, a Coding agent - so a drag above
// the clothesline lands them just under it, as a window would.
function panelTopLimit() {
	return (typeof windowTopLimit == 'function') ? Math.max(0, windowTopLimit()) : 0;
}

// The foot of the screen a window in a half or maximized state leaves free: a
// bottom taskbar first, then the strip a bottom dock keeps on screen while it is
// tucked (its search, or the sliver the pointer rests on to call it back). A
// see-through dock that keeps the search elsewhere keeps no strip, so the window
// may run to the foot and sit under its faces.
function windowBottomClearance() {
	var bar = (typeof jawnosTaskbarEdge == 'function') ? jawnosTaskbarEdge('bottom') : 0;
	if (typeof jawnosDockWindowReserve == 'function') { bar += jawnosDockWindowReserve(); }
	return bar;
}

// The tile is one or more ordered stacks. A stack is a cascade of windows that
// share a `stack` id and stand on an anchor: the default stack keeps the desk's
// top-left corner, and a stack made by dropping a window on another stands where
// that window stood, so a desk can hold several piles. Each window in a pile
// wears its slot as `tile`, its pile as `stack`, and the pile's anchor as
// `stack_at` ("left,top"), so a reload rebuilds every pile where it stood. The
// slot, not the order the windows sit on the page, is what the tile acts on: a
// reload restores the windows in whatever order their responses arrive, so the
// page order no longer matches the stack, but the slot travels with the window.
// A pinned window and one dragged out of the stack (a free window) carry no
// slot: they keep their own place and do not step.
// A window and the Guide's associate are both tile members: an associate that
// joins a pile wears the same `tile`, `stack` and `stack_at` attributes and
// steps with it. A free associate still answers a drop as the window under the
// pointer, so it can be the head of a new pile.
function windowTileMembers() {
	return $('.wind, .assistant_view');
}

// The bar a pile steps by: a window's title bar, or the associate's header. A
// pile mixes the two without a gap, because each member measures its own.
function windowTileBar(el) {
	var bar = $(el).find('.top_navbar');
	if (!bar.length) { bar = $(el).find('.assistant_header'); }
	return bar;
}

// DimensionSetter is a window's own save and view classifier; an associate
// keeps its place in the panel store instead.
function windowTileDimensionSetter(el) {
	if (typeof windowDimensionSetter === 'function' && $(el).attr('data-tile-kind') !== 'assistant') { windowDimensionSetter($(el)); }
}

var windowTiledDefaultStack = '0';
// the pile each stack was last touched in, so the pile worked in most recently
// is the front one; a pile not touched since a reload starts from its saved z
var windowTiledStackTouch = {};
var windowTiledStackSeq = 0;

function windowTiledSlot(win) {
	var slot = parseInt($(win).attr('tile'), 10);
	return isNaN(slot) ? -1 : slot;
}

function windowTiledStackId(win) {
	var stack = $(win).attr('stack');
	if (stack !== undefined && stack !== null && stack !== '') { return String(stack); }
	// A workspace without a pile of its own falls back to that desk's default,
	// so hidden windows of another desk never number this one's slots.
	if (typeof jawnosWorkspaceWindowStack == 'function') { return jawnosWorkspaceWindowStack(win); }
	return windowTiledDefaultStack;
}

// Every pile on the desk, in no particular order: the id is read from the
// windows that hold a slot, so a free or pinned window does not name one.
function windowTiledStackIds() {
	var ids = [];
	windowTileMembers().each(function() {
		if (windowTiledSlot(this) < 0) { return; }
		var id = windowTiledStackId(this);
		if (ids.indexOf(id) < 0) { ids.push(id); }
	});
	return ids;
}

// The anchor a pile stands on: where its head (slot 0) sits. The default pile
// rides the desk's top-left corner, under the reserved line, so its anchor
// follows the clothesline and the top bar; any other pile remembers the place
// its head was at.
function windowTiledAnchor(stack) {
	if (stack === undefined || stack === windowTiledDefaultStack) {
		return { left: 0, top: windowTopLimit() };
	}
	var at = null;
	windowTileMembers().each(function() {
		if (windowTiledStackId(this) !== stack) { return; }
		var saved = $(this).attr('stack_at');
		if (!saved) { return; }
		var parts = String(saved).split(',');
		var left = parseFloat(parts[0]);
		var top = parseFloat(parts[1]);
		if (!isNaN(left) && !isNaN(top)) { at = { left: left, top: top }; }
	});
	return at || { left: 0, top: windowTopLimit() };
}

// A pile of its own: an id no window on the page wears. The timestamp keeps ids
// apart across a reload; the counter separates two piles made in one tick.
function windowTiledNewStack() {
	var id;
	do {
		windowTiledStackSeq++;
		id = 's' + Date.now() + '_' + windowTiledStackSeq;
	} while (windowTiledStackIds().indexOf(id) >= 0);
	return id;
}

// The front of a pile's own layer, so the pile under the pointer can be told
// from the ones behind it.
function windowTiledStackTopZ(stack) {
	var z = -Infinity;
	windowTileMembers().each(function() {
		if (windowTiledSlot(this) < 0 || windowTiledStackId(this) !== stack) { return; }
		var zz = parseInt($(this).css('z-index'), 10);
		if (!isNaN(zz) && zz > z) { z = zz; }
	});
	return z;
}

// Work in a pile brings that pile to the front. Laying a pile out (a restore, a
// close) does not: a reload must not reorder the piles by whichever response
// happened to arrive last.
function windowTiledStackRaise(stack) {
	windowTiledStackTouch[stack] = Date.now();
	windowTiledFront();
}

// The pile worked in most recently is the active stack. New windows and a
// restored minimised one join it (unless they own a place of their own). The
// touch is the timestamp a press, join or raise last gave the pile, or its
// saved z on a reload - the same order windowTiledFront paints the piles by.
function windowTiledActiveStack() {
	var ids = windowTiledStackIds();
	if (!ids.length) { return windowTiledDefaultStack; }
	var active = ids[0];
	var best = windowTiledStackTouch[active];
	if (best === undefined) { best = -Infinity; }
	$.each(ids, function(i, id) {
		var t = windowTiledStackTouch[id];
		if (t === undefined) { t = -Infinity; }
		if (t > best) { best = t; active = id; }
	});
	return active;
}

// A window coming back from the taskbar joins the active pile at its foot,
// unless it owns a place of its own: pinned (pre_dimensioned), snapped or
// floated free. Minimizing a tiled window released its old slot, so it has
// none; insert it into the pile worked in most recently and raise that pile.
// A window already in a pile is just raised with it, so a second call is a no-op.
function windowTiledJoinActive(win) {
	if (windowPhoneChecker()) { return; }
	win = $(win);
	if (!win.length) { return; }
	if (windowTiledSlot(win) >= 0) {
		windowTiledStackRaise(windowTiledStackId(win));
		return;
	}
	// anchored to a saved place, or snapped/floated to its own spot: leave it
	if (win.attr('pre_dimensioned') == 1 || win.attr('free') == '1') { return; }
	var stack = windowTiledActiveStack();
	var to = windowNextTileSlot(stack);
	windowTiledInsertAt(win, to, stack);
	windowTiledStackRaise(stack);
	if (typeof windowDimensionSetter === 'function' && win.attr('data-tile-kind') !== 'assistant') { windowDimensionSetter(win); }
	if (typeof windowSaver === 'function') { windowSaver(); }
}

// A window's own identity, so a reload can find it again after the server has
// minted a new timestamp: the app, its instance id when it is one of several
// (a Terminal session, a Folders window), and the desk that holds this copy.
function windowTiledIdentity(el) {
	var node = $(el);
	var associate = node.attr('data-tile-kind') === 'assistant';
	var app = node.attr('app') || (associate ? 'assistant' : '');
	var instance = node.attr('data-terminal-id') || node.attr('data-window-id')
		|| (associate ? (node.attr('conversation') || 'assistant') : '');
	return app + '|' + instance + '|' + (node.attr('workspace') || '');
}

// The key a restore record waits under until its window is laid into a pile.
// It names the app, the instance (if it is one of several), and the desk, so
// two copies of one app on two desks do not take each other's saved place.
function jawnosWindowRestoreKey(app, v) {
	var instance = (v && (v.terminal_id || v.window_id)) || '';
	var desk = (v && v.workspace) || '';
	return String(app) + '|' + String(instance) + '|' + String(desk);
}

// A window that joins a pile takes the size a fresh window opens at. The two
// numbers are Part22.pm's $default_width/$default_height; t/74 keeps them in
// step. A window the person sized for themselves shrinks back to the standard
// when it joins, so a pile reads as one stack instead of a row of odd shapes.
var windowTileDefaultWidth = 480;
var windowTileDefaultHeight = 640;

function windowTiledSizeReset(win) {
	win = $(win);
	// An app may open at its own pair (Studio does); the standard 480x640 is
	// still the fallback, so every other window joins at the same size as before.
	var width = parseFloat(win.attr('default_width')) || windowTileDefaultWidth;
	var height = parseFloat(win.attr('default_height')) || windowTileDefaultHeight;
	win.css({ 'width': width + 'px', 'height': height + 'px' });
	win.removeAttr('free_dimensions').removeAttr('fit_height').removeAttr('fit_shrunk');
	win.attr('view', '');
	win.find('.maximize_button').show();
	win.find('.restore_button').hide();
	// An associate joining a pile takes its window-size box and gives back any
	// half-snap cap, then its composer measures itself in that box.
	if (win.attr('data-tile-kind') === 'assistant') {
		var limit = (typeof panelTopLimit == 'function') ? panelTopLimit() : 0;
		var bar = (typeof jawnosTaskbarHeight == 'function') ? jawnosTaskbarHeight() : 0;
		win.css('max-height', Math.max(180, $(window).height() - limit - bar - 16) + 'px');
		if (typeof assistantGrowInput === 'function') { win.find('.assistant_question').each(function () { assistantGrowInput(this); }); }
	}
}

// The next free slot at the end of one pile: the tiled windows already in it and
// the presses still waiting for their windows (a press always opens into the
// default pile, so only that one counts reservations). A pinned or free window
// has no slot and so does not push it along; a reservation nobody ever answers
// gives its slot back after a while.
function windowNextTileSlot(stack) {
	stack = (stack === undefined) ? windowTiledDefaultStack : stack;
	var next = 0;
	windowTileMembers().each(function() {
		if (windowTiledStackId(this) !== stack) { return; }
		var slot = windowTiledSlot(this);
		if (slot >= next) { next = slot + 1; }
	});
	var now = Date.now();
	var pruned = false;
	for (var stamp in windowTiledPending) {
		var p = windowTiledPending[stamp];
		if (!p) { continue; }
		if ((p.stack || windowTiledDefaultStack) !== stack) { continue; }
		if (now - p.at > 20000) {
			delete windowTiledPending[stamp];
			if (p.app && windowTiledPendingApp[p.app] === stamp) { delete windowTiledPendingApp[p.app]; }
			pruned = true;
			continue;
		}
		if (p.slot >= next) { next = p.slot + 1; }
	}
	// an open that never made a window leaves a hole where it had reserved; tidy
	// the stack once the other opens have landed
	if (pruned && typeof windowTiledSettleSoon === 'function') { windowTiledSettleSoon(); }
	return next;
}

// Hold the next slot for a press before its window exists. A window already on
// the desk answers a press by refreshing, so it takes no new slot - but the
// press is still a press on that window, and on the tile that means walking to
// the foot. The walk happens now, at the press, so it stays in press order even
// while another press's window is still on its way.
function windowTiledReserve(timestamp, app) {
	if (!timestamp || !app || windowTiledPending[timestamp]) { return; }
	var here = (typeof jawnosWorkspaceActiveId == 'function') ? jawnosWorkspaceActiveId() : '';
	var open = null;
	$('.wind').each(function() {
		var el = $(this);
		// a window that is one of several of its app (a terminal session, a second
		// folders window) does not answer the press: a new window is made, so the
		// press reserves a slot instead of walking the one already there. A copy
		// on another desk does not answer this desk's press either.
		if (el.attr('app') === app && !el.attr('data-terminal-id') && !el.attr('data-window-id')
			&& (typeof jawnosWorkspaceWindowOn != 'function' || jawnosWorkspaceWindowOn(this, here))) {
			open = this;
			return false;
		}
	});
	if (open) {
		// the opener was asked for an app already on the desk: the press answers
		// on the existing window with a raise and the desk's jiggle, never a
		// second window
		if (typeof jawnosWindowEffect === 'function') { jawnosWindowEffect(open, 'jiggle'); }
		if (typeof windowTiledPress === 'function') { windowTiledPress(open); }
		return;
	}
	var stack = (typeof jawnosWorkspaceStackDefault == 'function') ? jawnosWorkspaceStackDefault() : windowTiledDefaultStack;
	// the pile and the slot this press will take, asked with the same window and
	// bar step the press preview measures, so the three of them agree
	var reserve_bar = 36;
	var reserve_border = 3;
	if (typeof jawnosBars != 'undefined' && jawnosBars) {
		if (jawnosBars.navbar !== undefined && jawnosBars.navbar !== null) { reserve_bar = parseFloat(jawnosBars.navbar) || reserve_bar; }
		if (jawnosBars.border !== undefined && jawnosBars.border !== null) { reserve_border = parseFloat(jawnosBars.border) || reserve_border; }
	}
	var reserve_geom = {
		width: (typeof windowTileDefaultWidth == 'number' && windowTileDefaultWidth > 0) ? windowTileDefaultWidth : 480,
		height: (typeof windowTileDefaultHeight == 'number' && windowTileDefaultHeight > 0) ? windowTileDefaultHeight : 640,
		step: Math.max(20, reserve_bar - reserve_border)
	};
	var reserve_at = windowTiledCascadePlace(null, reserve_geom);
	windowTiledPending[timestamp] = { slot: reserve_at.slot, at: Date.now(), app: app, stack: reserve_at.stack };
	windowTiledPendingApp[app] = String(timestamp);
}

function windowTiledRelease(timestamp) {
	if (!timestamp) { return; }
	var pending = windowTiledPending[timestamp];
	delete windowTiledPending[timestamp];
	if (pending && pending.app && windowTiledPendingApp[pending.app] === String(timestamp)) {
		delete windowTiledPendingApp[pending.app];
	}
}

// The step a tiled window takes across, per slot. The same 50 windowReorganizer
// cascades with, kept in one place so closing a gap steps back by the step the
// window was placed with.
var windowTileAcrossStep = 50;

// How much of a window a pile must leave showing. A cascade covers one bar more
// of every window it holds, so a pile that would show less than this share of
// the window it is taking is full: the next one starts a pile of its own rather
// than every window in the pile being squeezed shorter to fit the desk.
var windowStackVisible = 0.3;
// Where a new pile stands: half a window across from the one that filled.
var windowStackAcross = 0.5;

// Where a window opening now lands: the right-most pile that still shows a third
// of its window, so a cascade fills one pile before starting the next. When they
// are all full a new pile begins half a window to its right. The press preview
// asks the same question with `geom` (a window's size and bar step) before the
// window exists, so the picture lands where the window will.
function windowTiledCascadePlace(win, geom) {
	win = (win && win.jquery) ? win : $(win);
	var width = (geom && geom.width) || (win.length ? win.width() : 0) || 480;
	var height = (geom && geom.height) || (win.length ? win.outerHeight() : 0) || 640;
	var step = geom && geom.step ? geom.step : 0;
	if (!(step > 0)) {
		var bar = win.find('.top_navbar');
		step = (bar.outerHeight() || 40) - (parseFloat(bar.css('border-top-width')) || 0);
	}
	if (!(step > 0)) { step = 40; }
	var limit = (1 - windowStackVisible) * height;
	var ids = windowTiledStackIds();
	if (!ids.length) { ids = [windowTiledDefaultStack]; }
	// the active pile (worked in most recently) is the one a new window joins;
	// among the rest keep the right-most-first order the cascade always used
	var active_stack = windowTiledActiveStack();
	ids.sort(function (a, b) {
		if (a === active_stack && b !== active_stack) { return -1; }
		if (b === active_stack && a !== active_stack) { return 1; }
		return windowTiledAnchor(b).left - windowTiledAnchor(a).left;
	});
	for (var i = 0; i < ids.length; i++) {
		var slot = windowNextTileSlot(ids[i]);
		if (slot * step <= limit) {
			return { stack: ids[i], slot: slot, anchor: windowTiledAnchor(ids[i]) };
		}
	}
	var at = windowTiledAnchor(ids[0]);
	var view = windowViewport();
	var left = Math.max(0, Math.min(view.width - width, at.left + Math.round(width * windowStackAcross)));
	return { stack: windowTiledNewStack(), slot: 0, anchor: { left: left, top: at.top } };
}

// A window being restored after a reload carries the tile slot (or the fact that
// it had been dragged out of the tile) it held in the last session.
// appWindowOpenerNow hands it over just before the window is rendered, and
// windowReorganizer consumes it.
var windowTiledRestore = {};
// The desk a window being opened belongs to, keyed by the timestamp the opener
// asked for (and, as a fallback for a bespoke opener that mints its own, by
// app). windowMaker uses it to refresh only a copy on that desk, and to append
// a new one when the app is open on another desk instead.
var windowTiledOpenDesk = {};
var windowTiledOpenDeskApp = {};
// A slot held for an app the person has pressed but whose window has not
// rendered yet, keyed by the timestamp the server will use for its id. A later
// press's window can arrive first, so the earlier press's place has to be kept
// for it; windowReorganizer claims the reservation when the window lands.
var windowTiledPending = {};
// the latest press for each app, so a bespoke opener that changes its timestamp
// claims the press it is answering and never an older reservation for the app
var windowTiledPendingApp = {};
var windowTiledDragging = false;
var windowTiledSettleTimer = null;
// a saved pile map waiting to be replayed, once the restore burst has settled
var windowTiledStacksPending = false;
var windowTiledStacksTries = 0;

// Close the slot a window leaves: every tiled window below it in this pile (a
// higher slot) steps up by one bar and one across-step, and its own slot number
// comes down with it. Slots are what the stack acts on, so this lands on the
// right windows even when the page order was scrambled by a reload, and the
// pile's own anchor keeps its other piles where they are.
function windowTiledStepUp(slot, stack) {
	stack = (stack === undefined) ? windowTiledDefaultStack : stack;
	windowTileMembers().each(function() {
		if (windowTiledStackId(this) !== stack) { return; }
		var s = windowTiledSlot(this);
		if (s <= slot) { return; }
		var bar = windowTileBar(this);
		var vAdvance = (bar.outerHeight() || 40) - (parseFloat(bar.css('border-top-width')) || 0);
		$(this).css({
			// a window dragged toward an edge steps back only as far as the desk
			'left': Math.max(0, (parseFloat($(this).css('left')) || 0) - windowTileAcrossStep),
			'top': Math.max(windowTopLimit(), (parseFloat($(this).css('top')) || 0) - vAdvance)
		});
		$(this).attr('tile', String(s - 1));
	});
	windowTiledFront();
}

// Closing a tiled window closes the slot it held in its own pile. A pinned or
// free window has no slot, so closing it leaves the pile alone; a phone re-parks
// its whole pile in windowStacker and takes none of this.
function windowTiledGapClose(win) {
	if (windowPhoneChecker()) { return; }
	var slot = windowTiledSlot(win);
	if (slot < 0) { return; }
	windowTiledStepUp(slot, windowTiledStackId(win));
}

// A close takes the window out of its pile at the press, before the farewell
// plays, so the windows below step into its place at once and a second press
// lands on the next window instead of waiting out the motion. The window keeps
// no slot, so the teardown's windowTiledGapClose finds nothing left to close.
// A phone re-parks its pile after the removal and takes none of this.
function windowTiledCloseSlot(win) {
	if (windowPhoneChecker()) { return; }
	win = $(win);
	var slot = windowTiledSlot(win);
	if (slot < 0) { return; }
	var stack = windowTiledStackId(win);
	// Measure the windows that will close the gap before the step, so they can
	// travel into their new slots while the closing window plays its farewell.
	// The closing window keeps its place for that farewell, so its own delta is
	// zero and the travel leaves it still.
	var before = [];
	windowTileMembers().each(function() {
		if (windowTiledStackId(this) !== stack) { return; }
		before.push({ el: this, box: windowTiledRect(this) });
	});
	win.removeAttr('tile').removeAttr('stack').removeAttr('stack_at');
	windowTiledStepUp(slot, stack);
	if (typeof jawnosWindowPileTravel === 'function') { jawnosWindowPileTravel(before); }
}

// A window dragged out of a stack leaves the tile: it floats where it was put,
// and the windows below it close the slot it held. `float` marks it free (a drag
// does; pinning takes it out of the tile without making it free), so a reload
// knows to leave it where it is instead of stepping it back into line. The pile
// it leaves is named before the attributes go, so the right pile is closed up.
function windowTiledLeave(win, float) {
	if (windowPhoneChecker()) { return; }
	win = $(win);
	var slot = windowTiledSlot(win);
	if (slot < 0) { return; }
	var stack = windowTiledStackId(win);
	// Measure the pile before the window leaves it, so the windows that close the
	// gap travel into their new slots. The leaving window keeps the place it was
	// dropped at, so its own delta is zero and the travel leaves it still.
	var before = [];
	windowTileMembers().each(function() {
		if (windowTiledStackId(this) !== stack) { return; }
		before.push({ el: this, box: windowTiledRect(this) });
	});
	win.removeAttr('tile').removeAttr('stack').removeAttr('stack_at');
	if (float) { win.attr('free', '1'); }
	else { win.removeAttr('free'); }
	windowTiledStepUp(slot, stack);
	if (typeof windowSaver === 'function') { windowSaver(); }
	if (typeof jawnosWindowPileTravel === 'function') { jawnosWindowPileTravel(before); }
}

// A window's box as its own style has it, so the ground the stack covers can be
// measured without laying anything out.
function windowTiledRect(win) {
	var left = parseFloat($(win).css('left')) || 0;
	var top = parseFloat($(win).css('top')) || 0;
	return {
		left: left,
		top: top,
		right: left + (parseFloat($(win).css('width')) || 0),
		bottom: top + (parseFloat($(win).css('height')) || 0)
	};
}

// A block member's box where the drag picked it up: its start left/top with the
// size it has (a drag moves a window, it does not resize one). A group recorded
// without a start box (a caller that never moved it) is measured where it sits.
function windowTiledHomeRect(g) {
	var el = (g && g.el) ? g.el : g;
	if (!g || g.left === undefined) { return windowTiledRect(el); }
	return windowTiledBox(g);
}

// A box with its far edges filled in, whichever pair a caller gave: the drag
// records left/top/width/height, and the stack tests compare right/bottom.
function windowTiledBox(r) {
	if (!r) { return null; }
	return {
		left: r.left,
		top: r.top,
		right: (r.right !== undefined) ? r.right : r.left + (r.width || 0),
		bottom: (r.bottom !== undefined) ? r.bottom : r.top + (r.height || 0)
	};
}

// Is the pointer right over one of this pile's windows? Each window's own box,
// not the pile's bounding box: the empty corner a stagger leaves is the desk, and
// a drop there is not a drop on the stack. A window the drag carries stands on the
// box it was picked up from (home), so carrying a block away leaves its pile
// behind while a drag back over its old place finds it.
function windowTiledOverArea(homeEl, homeRect, stack, group, at) {
	if (!at) { return false; }
	var homes = [];
	if (homeEl) { homes.push({ el: $(homeEl)[0], rect: windowTiledBox(homeRect) }); }
	$.each(group || [], function(i, g) {
		homes.push({ el: (g && g.el) ? g.el : g, rect: windowTiledHomeRect(g) });
	});
	var over = false;
	windowTileMembers().each(function() {
		if (stack !== undefined && windowTiledStackId(this) !== stack) { return; }
		var home = null;
		for (var h = 0; h < homes.length; h++) {
			if (homes[h].el === this) { home = homes[h].rect; break; }
		}
		var r;
		if (home !== null) {
			if (!home) { return; }
			r = home;
		}
		else if (windowTiledSlot(this) >= 0) {
			r = windowTiledRect(this);
		}
		else { return; }
		if (at.x >= r.left && at.x <= r.right && at.y >= r.top && at.y <= r.bottom) { over = true; }
	});
	return over;
}

function windowTiledBarMiddle(win) {
	var bar = windowTileBar(win);
	return (parseFloat($(win).css('top')) || 0) + ((bar.outerHeight() || 40) / 2);
}

// Where the dragged title bar sits among this pile's bars: the number of its
// tiled bars whose middle is above it, counting the pile as if the gap the
// window leaves were already closed. That is the slot it takes; the bar's own
// place, not the finger on it, is what decides, so grabbing high or low on the
// bar does not move the drop a place. A window dragged out of another pile is
// not part of this one, so its old slot is not counted here.
function windowTiledInsertSlot(at, skip, stack) {
	stack = (stack === undefined) ? windowTiledDefaultStack : stack;
	var anchor = windowTiledAnchor(stack);
	var dragged = skip ? $(skip) : null;
	var want = (dragged && dragged.length) ? windowTiledBarMiddle(dragged[0]) : ((at && at.y) || 0);
	var skipSlot = dragged ? windowTiledSlot(dragged) : -1;
	if (skipSlot >= 0 && dragged && windowTiledStackId(dragged[0]) !== stack) { skipSlot = -1; }
	var slot = 0;
	windowTileMembers().each(function() {
		if (dragged && this === dragged[0]) { return; }
		if (windowTiledStackId(this) !== stack) { return; }
		var s = windowTiledSlot(this);
		if (s < 0) { return; }
		if (skipSlot >= 0 && s > skipSlot) { s = s - 1; }
		var bar = windowTileBar(this);
		var step = (bar.outerHeight() || 40) - (parseFloat(bar.css('border-top-width')) || 0);
		var middle = anchor.top + s * step + ((bar.outerHeight() || 40) / 2);
		if (middle < want) { slot++; }
	});
	return slot;
}

// Put a tiled window in the step of its pile's cascade that its slot names,
// measured from the pile's own anchor rather than the desk's corner.
function windowTiledPlace(win, slot, stack) {
	var anchor = windowTiledAnchor(stack);
	var bar = windowTileBar(win);
	var vAdvance = (bar.outerHeight() || 40) - (parseFloat(bar.css('border-top-width')) || 0);
	$(win).css({
		'left': anchor.left + slot * windowTileAcrossStep,
		'top': anchor.top + slot * vAdvance
	});
}

function windowTiledRelayout(stack) {
	windowTileMembers().each(function() {
		var slot = windowTiledSlot(this);
		if (slot < 0) { return; }
		if (stack !== undefined && windowTiledStackId(this) !== stack) { return; }
		windowTiledPlace(this, slot, windowTiledStackId(this));
	});
	windowTiledFront();
}

// Each pile is a layer of its own: the pile worked in most recently is the front
// one, and inside it the window at the foot is the front window. Its depth is
// the slot order, so the bottom step wears the highest z, and a window dragged
// or pressed into the middle is behind the ones below it. A restore leaves the
// order alone; windowTiledStackRaise is the one that names the pile worked in.
// A member with no slot is a layer at its own z between the piles, so laying
// out again never lifts a pile over a free associate that was left above it.
function windowTiledFront() {
	if (windowPhoneChecker()) { return; }
	var stacks = {};
	var free = [];
	var any = false;
	windowTileMembers().each(function() {
		var slot = windowTiledSlot(this);
		var z = parseInt($(this).css('z-index'), 10) || 0;
		if (slot < 0) {
			// a member with no slot (a free associate over a window, a pinned
			// or half window) is a layer of its own at the z it wears: laying
			// the piles out again - a reload's settle above all - must keep it
			// over or under the same piles, not renumber every pile above it
			if ($(this).attr('always_on_top') == 'yes') { return; }
			free.push({ el: this, z: z });
			return;
		}
		var id = windowTiledStackId(this);
		if (!stacks[id]) { stacks[id] = []; }
		stacks[id].push({ el: this, slot: slot, z: z });
		any = true;
	});
	if (!any) { return; }
	var ids = Object.keys(stacks);
	$.each(ids, function(i, id) {
		if (windowTiledStackTouch[id] === undefined) {
			// a pile not touched since the reload starts from its saved z, so the
			// desk comes back with the front pile still in front
			var top = -Infinity;
			$.each(stacks[id], function(k, w) { if (w.z > top) { top = w.z; } });
			windowTiledStackTouch[id] = top;
		}
	});
	ids.sort(function(a, b) {
		var ta = windowTiledStackTouch[a], tb = windowTiledStackTouch[b];
		if (ta !== tb) { return ta - tb; }
		return (a < b) ? -1 : ((a > b) ? 1 : 0);
	});
	// piles and free members in one depth order: a pile's key is its touch
	// (its saved z on a reload, the press that worked in it since), a free
	// member's key is the z it wears, so the fresh numbers keep every layer
	// where it stood relative to the others
	var layers = [];
	$.each(ids, function(i, id) {
		stacks[id].sort(function(a, b) { return a.slot - b.slot; });
		layers.push({ key: windowTiledStackTouch[id], members: stacks[id] });
	});
	$.each(free, function(i, f) { layers.push({ key: f.z, members: [{ el: f.el }] }); });
	layers.sort(function(a, b) { return a.key - b.key; });
	var base = Number(top_level_now) || 100;
	$('.wind, .assistant_view').each(function() {
		if ($(this).attr('always_on_top') == 'yes') { return; }
		var z = parseInt($(this).css('z-index'), 10);
		if (!isNaN(z) && z > base) { base = z; }
	});
	var z = base;
	$.each(layers, function(i, layer) {
		$.each(layer.members, function(k, w) {
			z++;
			var win = $(w.el);
			win.css({ 'z-index': z, '--frame_z': Math.max(2147483000, z + 3) });
			win.find('.window_contents').css({ 'z-index': z });
			win.find('.top_navbar').css({ 'z-index': z + 1 });
			win.attr('last_top', Date.now());
		});
	});
	top_level_now = z;
	if (typeof jawnosWindowAlwaysOnTopApply === 'function') { jawnosWindowAlwaysOnTopApply(); }
	if (typeof jawnosTaskbarPinsRefresh === 'function') { jawnosTaskbarPinsRefresh(); }
	// the front window wears the full-strength title bar, so that cue has to
	// follow the pile as well as the taskbar
	if (typeof jawnosWindowFocusApply === 'function') { jawnosWindowFocusApply(); }
}

// A press on a tiled window's title bar walks it to the foot of its own pile -
// it leaves its slot, the pile closes up, and it joins at the end - so it becomes
// the front. Returns false for a free or pinned window, which keeps its place
// and just rises.
function windowTiledBump(win) {
	if (windowPhoneChecker()) { return false; }
	win = $(win);
	if (win.attr('pre_dimensioned') == 1) { return false; }
	var slot = windowTiledSlot(win);
	if (slot < 0) { return false; }
	var stack = windowTiledStackId(win);
	var last = true;
	windowTileMembers().each(function() {
		if (this === win[0]) { return; }
		if (windowTiledStackId(this) !== stack) { return; }
		if (windowTiledSlot(this) > slot) { last = false; return false; }
	});
	if (last) { windowTiledStackRaise(stack); return true; }
	// The boxes before the walk, so the windows this press moves can slide from
	// where they stood to where the pile puts them. These are the pile's own CSS
	// left/top/width/height, not transformed screen rects, so a motion still
	// playing cannot skew the start.
	var before = [];
	windowTileMembers().each(function() {
		if (windowTiledStackId(this) !== stack) { return; }
		before.push({ el: this, box: windowTiledRect(this) });
	});
	win.removeAttr('tile');
	windowTiledStepUp(slot, stack);
	windowTiledInsertAt(win, windowNextTileSlot(stack), stack);
	windowTiledStackRaise(stack);
	if (typeof windowDimensionSetter === 'function' && win.attr('data-tile-kind') !== 'assistant') { windowDimensionSetter(win); }
	if (typeof windowSaver === 'function') { windowSaver(); }
	// The pile is already in its new slots; the travel is only a transform, so
	// the saved geometry and the drop maths never see it. The slide does not
	// bounce.
	if (typeof jawnosWindowPileTravel === 'function') { jawnosWindowPileTravel(before); }
	return true;
}

function windowTiledPress(win) {
	// A press only raises here; the control's own jiggle is applied by its caller
	// (windowTiledReserve and 06_emerge's jawnosWindowEmergeRaise). A tiled window
	// walks its pile with a slide; a free or pinned one keeps its place. Neither
	// bounces.
	if (typeof windowTiledBump === 'function' && windowTiledBump(win)) { return; }
	topLevelNow($(win));
}

// A restore inserts windows at the slots they saved, which can leave gaps while
// slower responses are still coming in. Once they have settled, number each pile
// straight again: the order is already right, only the numbers have holes.
function windowTiledSettle() {
	if (windowTiledDragging && $('.wind.ui-draggable-dragging, .assistant_view.ui-draggable-dragging').length) { windowTiledSettleSoon(); return; }
	windowTiledDragging = false;
	if (windowTiledStacksPending) { windowTiledStacksPending = false; windowStacksApply(); }
	var now = Date.now();
	for (var stamp in windowTiledPending) {
		var p = windowTiledPending[stamp];
		if (!p || now - p.at > 20000) {
			if (p && p.app && windowTiledPendingApp[p.app] === stamp) { delete windowTiledPendingApp[p.app]; }
			delete windowTiledPending[stamp];
		}
	}
	var ids = windowTiledStackIds();
	$.each(ids, function(k, id) {
		var order = [];
		windowTileMembers().each(function() {
			if (windowTiledStackId(this) !== id) { return; }
			var slot = windowTiledSlot(this);
			if (slot >= 0) { order.push({ el: this, slot: slot }); }
		});
		order.sort(function(a, b) { return a.slot - b.slot; });
		for (var i = 0; i < order.length; i++) { $(order[i].el).attr('tile', String(i)); }
	});
	windowTiledRelayout();
}

function windowTiledSettleSoon() {
	clearTimeout(windowTiledSettleTimer);
	windowTiledSettleTimer = setTimeout(windowTiledSettle, 1200);
}

// The window wearing this identity: one window per app, or the session or
// instance that tells two windows of one app apart.
function windowTiledByKey(key) {
	var found = null;
	windowTileMembers().each(function() {
		if (found) { return; }
		if (windowTiledIdentity(this) === key) { found = this; }
	});
	return found ? $(found) : $();
}

// windowSaver wrote the piles down in depth order, each pile's members in slot
// order. Replaying that map after the open burst puts every window back in its
// own pile at its own slot - even a window whose own restore record was missed -
// and restores the depth order of the piles, which the arrival order alone would
// shuffle. It keeps asking while a member is still on its way, and then leaves
// the desk to the person.
function windowStacksApply() {
	var json_storage = sessionStorage.getItem('window_storage');
	var storage = JSON.parse(json_storage) || {};
	var map = storage['window_stacks'];
	if (!map || !map.piles) { return; }
	var raised = 0;
	var missing = 0;
	$.each(map.piles, function(i, pile) {
		var stack = String(pile.id || windowTiledDefaultStack);
		var found = 0;
		$.each(pile.members || [], function(slot, key) {
			var win = windowTiledByKey(key);
			if (!win.length) { missing++; return; }
			win.attr('tile', String(slot));
			if (stack === windowTiledDefaultStack) { win.removeAttr('stack').removeAttr('stack_at'); }
			else { win.attr('stack', stack).attr('stack_at', pile.at || ''); }
			found++;
		});
		if (!found) { return; }
		// the map runs back to front, so a later pile is the front one. Its
		// depth is seeded from the z the saver wrote for it (else the z its
		// restored members wear, else its place in the map): windowTiledFront
		// sorts piles against free members by that depth, so it must be on
		// the z scale, not a bare 1..n, or a free associate left over a pile
		// would come back under it
		raised++;
		var saved_z = parseInt(pile.z, 10);
		var top_z = windowTiledStackTopZ(stack);
		windowTiledStackTouch[stack] = !isNaN(saved_z) ? saved_z : ((top_z > -Infinity) ? top_z : raised);
	});
	// a slow opener (or a window that was closed after the save) can leave a
	// member out; try again a few times, then let the desk stand
	if (missing && windowTiledStacksTries < 6) {
		windowTiledStacksTries++;
		windowTiledStacksPending = true;
		setTimeout(windowTiledSettle, 800);
	}
}

// Ask for the map once the restore burst is in; windowTiledSettle applies it.
function windowStacksRestoreSoon() {
	windowTiledStacksPending = true;
	windowTiledStacksTries = 0;
	setTimeout(windowTiledSettle, 1500);
}

// A restored window takes the slot it held before the reload, and a window
// already in that slot steps down to make room. That keeps the saved order when
// the responses arrive in another order, and keeps two windows out of one slot
// when a fresh one opened while the restore was still coming in. A slot still
// empty is its own place: filling it moves nobody.
function windowTiledInsertAt(win, to, stack) {
	win = $(win);
	stack = (stack === undefined) ? windowTiledStackId(win) : stack;
	var taken = false;
	windowTileMembers().each(function() {
		if (this === win[0]) { return; }
		if (windowTiledStackId(this) !== stack) { return; }
		if (windowTiledSlot(this) === to) { taken = true; }
	});
	if (taken) {
		windowTileMembers().each(function() {
			if (this === win[0]) { return; }
			if (windowTiledStackId(this) !== stack) { return; }
			var s = windowTiledSlot(this);
			if (s >= to) { $(this).attr('tile', String(s + 1)); }
		});
	}
	win.attr('tile', String(to));
	if (stack !== windowTiledDefaultStack) { win.attr('stack', stack); }
	windowTiledRelayout(stack);
}

// The window under the pointer that is not in a pile - an anchored or a free
// one. A half or maximized window owns its own place and does not become a pile
// head, and a hidden window is not under the pointer at all. The windows the drag
// carries are skipped: they sit under the pointer too, and one of them must never
// be mistaken for the window the pile would start on.
function windowTiledWindowAt(at, skip, group) {
	if (!at) { return null; }
	var skipEl = skip ? $(skip)[0] : null;
	var carried = [];
	$.each(group || [], function(i, g) { carried.push((g && g.el) ? g.el : g); });
	var found = null;
	var found_z = -Infinity;
	windowTileMembers().each(function() {
		if (skipEl && this === skipEl) { return; }
		if (carried.indexOf(this) >= 0) { return; }
		if (windowTiledSlot(this) >= 0) { return; }
		if ($(this).css('display') == 'none') { return; }
		var view = $(this).attr('view');
		if (view == 'max' || view == 'left' || view == 'right') { return; }
		var r = windowTiledRect(this);
		if (at.x < r.left || at.x > r.right || at.y < r.top || at.y > r.bottom) { return; }
		var z = parseInt($(this).css('z-index'), 10);
		if (isNaN(z)) { z = 0; }
		if (z >= found_z) { found_z = z; found = this; }
	});
	return found;
}

// What a drop over `at` would do: join the pile whose ground is under the
// pointer (the front one when two overlap), start a new pile on a window that is
// not in one, or nothing at all. `from` names the pile the window was picked up
// from, whose ground uses `home` - the box it left - so a drag back over its own
// place still finds the pile after the others have stepped up. `group` is carried
// with the held window, so its ground is measured where the block was picked up.
function windowTiledDropTarget(at, skip, home, from, group) {
	if (!at) { return null; }
	var skipEl = skip ? $(skip)[0] : null;
	var best = null;
	var best_z = -Infinity;
	var ids = windowTiledStackIds();
	$.each(ids, function(i, id) {
		// the carried block is measured where it was picked up, and only against the
		// pile it came from: its home boxes belong to no other pile, and lending
		// them to one would make a pile reach across the desk to catch the drag
		var over = (id === from)
			? windowTiledOverArea(skipEl, home, id, group, at)
			: windowTiledOverArea(null, null, id, null, at);
		if (!over) { return; }
		var z = windowTiledStackTopZ(id);
		if (z >= best_z) { best_z = z; best = { stack: id }; }
	});
	if (best) { return best; }
	var under = windowTiledWindowAt(at, skip, group);
	return under ? { window: under } : null;
}

// The block a drag carries: the held window and every window below it in its
// pile (a higher slot). They move together and leave together, so the pile never
// ends up with its tail stranded where the head was.
function windowTiledBlockEls(win, group) {
	var els = [];
	var lead = $(win)[0];
	if (lead) { els.push(lead); }
	$.each(group || [], function(i, g) {
		var el = (g && g.el) ? g.el : g;
		if (el && el !== lead) { els.push(el); }
	});
	return els;
}

// Take the whole block out of the tile: each floats free where the drag has it.
// The windows below the held one that the block does not carry step up into its
// place, so a pile is never left with a hole (a block normally carries them all).
function windowTiledBlockLeave(win, group) {
	var winEl = $(win);
	var slot = windowTiledSlot(winEl);
	var stack = slot >= 0 ? windowTiledStackId(winEl) : null;
	var left = false;
	$.each(windowTiledBlockEls(win, group), function(i, el) {
		var w = $(el);
		if (windowTiledSlot(w) < 0) { return; }
		w.removeAttr('tile').removeAttr('stack').removeAttr('stack_at').attr('free', '1');
		left = true;
	});
	if (!left) { return; }
	if (slot >= 0) { windowTiledStepUp(slot, stack); }
	else { windowTiledFront(); }
	if (typeof windowSaver === 'function') { windowSaver(); }
}

// Carrying a window off its pile is what takes it out, not letting go: the pile
// closes the gap the moment the pointer leaves its ground, and a drag carried
// back over any pile joins it again when the window is dropped. The windows
// below the held one come with it, so the pile is never split.
function windowTiledDragLeave(win, at, home, from, group) {
	win = $(win);
	if (from === undefined) { from = (windowTiledSlot(win) >= 0) ? windowTiledStackId(win) : null; }
	if (!at || windowTiledSlot(win) < 0) { return; }
	if (windowTiledOverArea(win, home, from, group, at)) { return; }
	windowTiledBlockLeave(win, group);
}

// Put a block into a pile at the slot its held title bar is over: the block
// takes that slot and the windows from there down step the block's length, then
// the pile is laid out again. An anchored window that joins is anchored no
// longer - the pile has its place now - and every window that joins takes the
// standard window size, so a pile reads as one stack rather than a row of odd
// shapes.
function windowTiledStackJoin(win, stack, at, group) {
	win = $(win);
	var els = windowTiledBlockEls(win, group);
	var slot = windowTiledSlot(win);
	var from = slot >= 0 ? windowTiledStackId(win) : null;
	var anchor = windowTiledAnchor(stack);
	// a window already in this pile is reordering, not joining: it keeps the size
	// the person gave it, and only the windows arriving from outside are resized
	var joining = [];
	$.each(els, function(i, el) {
		var w = $(el);
		joining.push(!(windowTiledSlot(w) >= 0 && windowTiledStackId(w) === stack));
	});
	// the block leaves the pile it is still in before the slot is read, so the
	// insertion point is measured with its place in the old pile already closed
	$.each(els, function(i, el) { $(el).removeAttr('tile').removeAttr('stack').removeAttr('stack_at'); });
	if (slot >= 0) { windowTiledStepUp(slot, from); }
	var to = windowTiledInsertSlot(at, win, stack);
	windowTileMembers().each(function() {
		if (windowTiledStackId(this) !== stack) { return; }
		var s = windowTiledSlot(this);
		if (s >= to) { $(this).attr('tile', String(s + els.length)); }
	});
	$.each(els, function(i, el) {
		var w = $(el);
		w.removeAttr('free').attr('tile', String(to + i));
		if (stack === windowTiledDefaultStack) { w.removeAttr('stack').removeAttr('stack_at'); }
		else { w.attr('stack', stack).attr('stack_at', anchor.left + ',' + anchor.top); }
		if (typeof windowAnchorRelease === 'function') { windowAnchorRelease(w); }
		if (joining[i]) { windowTiledSizeReset(w); }
	});
	windowTiledRelayout(stack);
	windowTiledStackRaise(stack);
	if (typeof windowDimensionSetter === 'function') { $.each(els, function(i, el) { windowTileDimensionSetter(el); }); }
	if (typeof windowSaver === 'function') { windowSaver(); }
}

// Dropping a window over one that is not in a pile starts a pile there: the
// window under stays its head, where it already stood, and the dropped window
// (and the windows below it that came with it) join at its foot. An anchored
// window under the drop is anchored no longer.
function windowTiledStackStart(win, head, group) {
	win = $(win);
	head = $(head);
	if (!head.length || head[0] === win[0]) { return; }
	var els = windowTiledBlockEls(win, group);
	// the head must be a window of its own: if the pointer is over one of the
	// carried windows, there is no pile to start on, only the block itself
	if (els.indexOf(head[0]) >= 0) { return; }
	var stack = windowTiledNewStack();
	var at = windowTiledRect(head);
	var anchor = at.left + ',' + at.top;
	if (typeof windowAnchorRelease === 'function') {
		windowAnchorRelease(win);
		windowAnchorRelease(head);
	}
	head.removeAttr('free').attr('stack', stack).attr('tile', '0').attr('stack_at', anchor);
	windowTiledSizeReset(head);
	$.each(els, function(i, el) {
		var w = $(el);
		w.removeAttr('free').attr('stack', stack).attr('tile', String(i + 1)).attr('stack_at', anchor);
		if (typeof windowAnchorRelease === 'function') { windowAnchorRelease(w); }
		windowTiledSizeReset(w);
	});
	windowTiledRelayout(stack);
	windowTiledStackRaise(stack);
	if (typeof windowDimensionSetter === 'function') {
		windowTileDimensionSetter(head);
		$.each(els, function(i, el) { windowTileDimensionSetter(el); });
	}
	if (typeof windowSaver === 'function') { windowSaver(); }
}

// A block put down on open desk stays a pile: the held window becomes its head
// where it was dropped, and the windows it carries fall in below it. A moved
// stack is still a stack, and the next grab of its top takes it whole again.
function windowTiledBlockStart(win, group) {
	win = $(win);
	var els = windowTiledBlockEls(win, group);
	var stack = windowTiledNewStack();
	var at = windowTiledRect(win);
	var anchor = at.left + ',' + at.top;
	$.each(els, function(i, el) {
		var w = $(el);
		w.removeAttr('free').removeAttr('tile').attr('stack', stack).attr('tile', String(i)).attr('stack_at', anchor);
		if (typeof windowAnchorRelease === 'function') { windowAnchorRelease(w); }
		windowTiledSizeReset(w);
	});
	windowTiledRelayout(stack);
	windowTiledStackRaise(stack);
	if (typeof windowDimensionSetter === 'function') { $.each(els, function(i, el) { windowTileDimensionSetter(el); }); }
	if (typeof windowSaver === 'function') { windowSaver(); }
}

// A drag ends either in a pile or outside every pile. The pile under the pointer
// is joined at the slot the held title bar is over, so reordering is the same
// gesture; a window that is not in a pile starts one with the window under the
// drop; and off every pile a single window floats free while a block stays a
// pile where it was put. `home` is the box the window was picked up from, `from`
// the pile it came from, and `group` the windows the drag carried with it.
function windowTiledJoinOrLeave(win, at, home, from, group) {
	if (windowPhoneChecker()) { return; }
	win = $(win);
	if (from === undefined) { from = (windowTiledSlot(win) >= 0) ? windowTiledStackId(win) : null; }
	// leaving happened in the hand; the drop only decides where it lands
	windowTiledDragLeave(win, at, home, from, group);
	var target = windowTiledDropTarget(at, win, home, from, group);
	if (!target) {
		if (win.attr('pre_dimensioned') == 1) {
			// an anchored window put down on open desk keeps its anchor
			win.removeAttr('free');
		}
		else if (group && group.length) {
			// a pile move stays a pile: the block stands as its own pile here
			windowTiledBlockStart(win, group);
			return;
		}
		else { windowTiledBlockLeave(win, group); }
		if (typeof windowSaver === 'function') { windowSaver(); }
		return;
	}
	if (target.stack) { windowTiledStackJoin(win, target.stack, at, group); return; }
	windowTiledStackStart(win, target.window, group);
}

// The slot a dragged window would join, drawn while it is still in the hand.
// The same rule as the drop - the pile under the pointer, or the new pile the
// drop would start - so what the outline shows is where the block's head lands.
// At an edge the drop is the half snap, so the same outline becomes the half
// the window will take.
function windowTiledPreview(win, at, home, from, group) {
	var box = $('#window_tile_preview');
	if (!box.length) { box = $('<div id="window_tile_preview"></div>').appendTo('body'); }
	win = $(win);
	if (windowPhoneChecker() || !at) { box.hide(); return; }
	if (from === undefined) { from = (windowTiledSlot(win) >= 0) ? windowTiledStackId(win) : null; }
	// the drag takes the window out of its pile as soon as it is away from it
	windowTiledDragLeave(win, at, home, from, group);
	var edge = (typeof windowHalfEdgeAt == 'function') ? windowHalfEdgeAt(at.x) : '';
	if (edge && !(group && group.length)) {
		// the edge owns the drop: draw the half it will take, which is the box
		// windowHalfski applies on release. A drag carrying its pile keeps the
		// pile, so the edge does not own that drop (the same rule 02_fit.js's
		// drag stop applies).
		if (typeof windowHalfRect == 'function') {
			var half = windowHalfRect(edge);
			box.attr('snap', 'half').css({
				'left': half.left + 'px',
				'top': half.top + 'px',
				'width': half.width + 'px',
				'height': half.height + 'px'
			}).show();
		}
		else { box.hide(); }
		return;
	}
	box.removeAttr('snap');
	var target = windowTiledDropTarget(at, win, home, from, group);
	var to;
	var anchor;
	if (target && target.stack) {
		anchor = windowTiledAnchor(target.stack);
		to = windowTiledInsertSlot(at, win, target.stack);
	}
	else if (target && target.window) {
		anchor = windowTiledRect(target.window);
		to = 1;
	}
	else { box.hide(); return; }
	var bar = windowTileBar(win);
	var vAdvance = (bar.outerHeight() || 40) - (parseFloat(bar.css('border-top-width')) || 0);
	box.css({
		'left': anchor.left + to * windowTileAcrossStep,
		'top': anchor.top + to * vAdvance,
		'width': win.css('width'),
		'height': win.css('height')
	}).show();
}

function windowReorganizer(window_id) {
	var windows = [];
	var startingV = windowTopLimit();
	var vSpace = 40;
	if (!window_id) { 
		$('.wind').each(function(i,v) {
			windows.push($(v).attr('id'));
		});
	}
	else {
		windows.push(window_id);
	}
	$.each(windows, function(i,v) {
		window_id = v;
		var win = $('#' + window_id);
		var window_app = win.attr('app');
		var app = window_app;
		var winCount = 0;
		$('.wind').each(function () {
			if (typeof jawnosWorkspaceWindowHere != 'function' || jawnosWorkspaceWindowHere(this)) { winCount++; }
		});
	//	if (!windowPhoneChecker()) {
			winCount = winCount - 1;
	//	}
		// if this window is being restored, it brings the slot it held before the
		// reload (or the fact that it had been dragged out of the tile); a fresh
		// press brings the slot reserved when it was pressed
		var window_stamp = String(window_id).replace(/^window_/, '');
		var restore_key = (typeof jawnosWindowRestoreKey == 'function')
			? jawnosWindowRestoreKey(window_app, { terminal_id: win.attr('data-terminal-id') || '', window_id: win.attr('data-window-id') || '', workspace: win.attr('workspace') || '' })
			: window_app;
		var restored = windowTiledRestore[restore_key];
		delete windowTiledRestore[restore_key];
		var pending = windowTiledPending[window_stamp];
		if (!pending) {
			// some bespoke openers render with a timestamp of their own, not the one
			// the press carried; the latest press for that app is the one to claim
			var pending_stamp = windowTiledPendingApp[window_app];
			if (pending_stamp) {
				pending = windowTiledPending[pending_stamp];
				delete windowTiledPending[pending_stamp];
				if (pending) { delete windowTiledPendingApp[window_app]; }
			}
		}
		if (pending) {
			delete windowTiledPending[window_stamp];
			if (pending.app && windowTiledPendingApp[pending.app] === window_stamp) {
				delete windowTiledPendingApp[pending.app];
			}
		}
		topLevelNow(win);
		var thisWinTop = Number(numeral(win.css('top')).format());
		// A pinned window has a place of its own, and the saved view is it. An
		// unpinned window belongs to the tile, so the slot decides where it goes:
		// the saved view is only the place some earlier session left it in, and
		// using it here gave the window that fixed place and no slot at all, so it
		// stood outside the pile.
		if (jws != undefined && isJson(jws) && !windowPhoneChecker() && win.attr('pre_dimensioned') == 1) {
			var view = JSON.parse(jws);
			jws = undefined;
			win.css({ 'top': view[window_app].top, 'left': (view[window_app].left), 'height': view[window_app].height, 'width': view[window_app].width});
		}
		else {
			// The title bar is the step a cascade takes - down a phone's stack
			// of bars or across the desk - so each bar rides on the tail of the
			// one before. Measured, not the fixed 40 that outlived the bar's
			// thinning to 36 and left a sliver of the window underneath showing
			// between one bar and the next.
			var vStep = win.find('.top_navbar').outerHeight() || vSpace;
			// The bars cascade flush, so a bar's foot and the frame of the window
			// below would both draw at the seam and read as a double line. Step each
			// window down by the bar less its border, so the two frames land on one
			// another as a single line.
			var vAdvance = vStep - (parseFloat(win.find('.top_navbar').css('border-top-width')) || 0);
			if (!windowPhoneChecker() && restored && restored.free == 1) {
				// it had been dragged out of the stack: it floats where it was left,
				// and the opener puts its saved geometry back on it
				win.attr('free', '1');
				win.show();
			}
			else if (!windowPhoneChecker() && win.attr('pre_dimensioned') != 1) {
				// its saved slot keeps its pile in the same order after a reload,
				// whatever order the windows arrive in; a new window joins the default
				// pile at the end. Inserting at a taken slot moves that window down, so a
				// fresh window opened while a restore is still arriving is never covered.
				// The pile's id and anchor travel with each member, so a pile away from
				// the corner comes back where it stood.
				var tileStack = windowTiledStackId(win);
				if (restored && restored.stack !== undefined && restored.stack !== null && restored.stack !== ''
					&& String(restored.stack) !== windowTiledDefaultStack) {
					tileStack = String(restored.stack);
				}
				if (tileStack !== windowTiledDefaultStack) {
					win.attr('stack', tileStack);
					if (restored && restored.stack_at) { win.attr('stack_at', restored.stack_at); }
					else if (restored && restored.left !== undefined) { win.attr('stack_at', restored.left + ',' + restored.top); }
				}
				var tileCount = windowTiledSlot(win);
				if (tileCount < 0) {
					if (pending) {
						// the slot was held when the app was pressed, so an earlier press
						// that answered later still lands above a later one; a press opens
						// into the default pile
						tileCount = pending.slot;
						tileStack = pending.stack || windowTiledStackId(win);
					}
					else if (restored && restored.tile !== undefined && restored.tile !== null && restored.tile !== '') {
						tileCount = parseInt(restored.tile, 10);
					}
					if (isNaN(tileCount) || tileCount < 0) {
						// the right-most pile with room, or a new one half a window across:
						// the same answer the press preview computed, so the window lands
						// where its picture already grew
						var cascade_at = windowTiledCascadePlace(win);
						tileCount = cascade_at.slot;
						tileStack = cascade_at.stack;
						if (tileStack !== windowTiledDefaultStack) {
							win.attr('stack', tileStack);
							win.attr('stack_at', cascade_at.anchor.left + ',' + cascade_at.anchor.top);
						}
					}
					windowTiledInsertAt(win, tileCount, tileStack);
				}
				else {
					windowTiledRelayout(windowTiledStackId(win));
				}
				win.show();
			}
			else {
				// a phone cascades into decks: the deck in front until it would show less
				// than a third of a window, then a fresh cascade over the top of it. A
				// window that is here again - a re-render - keeps the deck it was in.
				if (typeof windowPhoneCascadePlace == 'function') {
					var deck_app = win.attr('app') || '';
					var deck_keep = parseInt(win.attr('deck'), 10);
					if (isNaN(deck_keep)) { deck_keep = (deck_app && windowDeckByApp[deck_app] !== undefined) ? windowDeckByApp[deck_app] : undefined; }
					var deck_plan = windowPhoneCascadePlace(null, win, deck_keep);
					win.attr('deck', String(deck_plan.deck));
					if (deck_app) { windowDeckByApp[deck_app] = deck_plan.deck; }
					windowDeckTouch[deck_plan.deck] = Date.now();
					win.css({ 'top': deck_plan.top + deck_plan.slot * vAdvance });
				}
				else {
					var temp_placement = ( vAdvance * winCount ) + startingV;
					win.css({'top': temp_placement });

					if (temp_placement > ($(window).height() - 100)) {
						thisWinTop = Number(numeral(win.css('top')).format());
						fullYCount = winCount;
						win.css({ 'top': thisWinTop - (vAdvance * fullYCount) + startingV });
					}
				}
			}
		}
		// a restore can leave a gap until every saved window has arrived
		if (restored) { windowTiledSettleSoon(); }
		// Keep a window on the screen (and phones it is the width of the screen,
		// pinned left), with its contents scrolling rather than spilling.
		windowFit(win);
		var note = jawnosAppFieldGet(app, 'note');
		var ago = jawnosAppFieldGet(app, 'ago');
		var duration = jawnosAppFieldGet(app, 'duration');
		win.find('.notes').val(note);
		win.find('.ago').val(ago);
		win.find('.duration').val(duration);
		if (typeof jawnosTimePreviewPaintApp === 'function') { jawnosTimePreviewPaintApp(app); }
	});
	startMenuDisplayer();
}

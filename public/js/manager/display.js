/* [[js-split]]
   01_device_picker.js
   02_wallpaper.js
   03_screensaver.js
   04_zoom.js
   05_restore.js
   06_accessibility.js
[[/js-split]] */

// The Display app. Three cards gather the per-device display choices that used
// to be spread through Configure -> Misc: the desk wallpaper, the screensaver's
// look and wait, and the global zoom. The page's device tabs are the existing
// Me + device-class selector; the dropdown beside them adds a remote machine,
// whose changes are sent through the remote transport instead of this row.
//
// The server hands the page its per-device settings and both wallpaper
// catalogs as JSON on #display, so a tab change repaints without a request.
//
// One display per window. A desk may hold several Display windows; each owns
// its view (the selected device tab, the chosen remote machine, the scroll and
// the open wallpaper groups) keyed by the `.wind` id. Shared truth stays
// shared: the settings are the server's per-device rows, the catalogs are the
// server's picture list, and the machine list is the reachable machines; a save
// changes one device's row for every window to read back.

$(document).on('click', '#display_toggle, .display_toggle', function() {
	displayOpener();
});

// Shared truth: the server's per-device display settings and both wallpaper
// catalogs are one answer for every Display window, and a save changes the
// device's own row, so each window reads the same copy from here.
var displayState = {};
var displayCatalog = { landscapes: [], house: [] };
var displaySignatorial = '';
var displayMachineClass = '';
// The reachable remote machines are the server's list, shared page-wide.
var displayMachines = {};

// Per-window view state, keyed by the `.wind` id. The old page-wide globals seed
// the first window so a single window behaves exactly as before.
var displayCurrentDevice = '';
var displayRemote = null;
var displayWindows = {};
var displayWindowSeeded = false;

// ---- resolving the `.wind` -------------------------------------------------
// An element, a jQuery object, a `window_<stamp>` id or a bare stamp all name
// the same window. The `.wind` id is unique for the page's life, so it is the
// key every per-window slot below uses.
function displayWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' || typeof el === 'number') {
		var key = String(el);
		node = document.getElementById(key) || document.getElementById('window_' + key);
	}
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	// A template script runs while the server's markup is being appended; the
	// element carrying it is the fastest way back to the window being drawn.
	var script = document.currentScript;
	if (script && script.closest) {
		var own = script.closest('.wind');
		if (own) { return $(own); }
	}
	return $();
}

// The Display window in front, for an entry point handed no element.
function displayFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="display"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="display"]').last();
}

// A restore appends the window and then calls the opener; prefer a Display
// window that has not been bound yet, then the one in front.
function displayWindowFor(el) {
	var w = displayWind(el);
	if (w.length) { return w; }
	var active = document.activeElement;
	if (active) {
		w = displayWind(active);
		if (w.length) { return w; }
	}
	var unready = $('.wind[app="display"]').filter(function() {
		return $(this).find('[id="display"]').length && !$(this).data('display_bound');
	});
	if (unready.length) { return unready.last(); }
	return displayFrontWindow();
}

// The view slot for one window. The first window adopts the old page-wide
// globals; every later window starts fresh.
function displayView(win) {
	var w = displayWind(win);
	var id = w.length ? (w.attr('id') || '') : '';
	if (!id) { return null; }
	if (!displayWindows[id]) {
		var first = !displayWindowSeeded;
		displayWindows[id] = {
			id: id,
			device: first ? (displayCurrentDevice || '') : '',
			remote: first ? displayRemote : null,
			scroll: 0,
			openGroups: null
		};
		displayWindowSeeded = true;
	}
	return displayWindows[id];
}

// A selector inside one window. A leading `#` uses the window element's own
// query, because two windows repeat the inner ids on purpose.
function displaySelect(win, selector) {
	var w = displayWind(win);
	if (!w.length) { return $(); }
	if (selector.charAt(0) === '#') { return $(w[0].querySelectorAll(selector)); }
	return w.find(selector);
}

function displayOpener(timestamp) {
	if (!timestamp) { timestamp = Date.now(); }
	$.ajax({
		url: '/manager/display',
		type: 'GET',
		data: {
			window_maker: 'yes',
			timestamp: timestamp,
			user_agent: navigator.userAgent
		},
		success: function(response) {
			if (!response) { return; }
			var id = (typeof windowMaker === 'function') ? windowMaker(response.window || response) : '';
			var win = id ? $('#' + id) : displayWindowFor();
			// windowMaker may attach the window a tick later; the restore part
			// binds it too, so this is only the fast path.
			setTimeout(function() { displayBind(win); }, 0);
		}
	});
}

function displayBind(el) {
	var w = displayWind(el);
	if (!w.length) { return; }
	var root = displaySelect(w, '#display');
	if (!root.length) { return; }
	// The shared settings and catalog are the server's answer for the page.
	displayState = {};
	displayCatalog = { landscapes: [], house: [] };
	try { displayState = JSON.parse(root.attr('data-state') || '{}') || {}; } catch (e) { displayState = {}; }
	try { displayCatalog = JSON.parse(root.attr('data-catalog') || '{}') || { landscapes: [], house: [] }; } catch (e) { displayCatalog = { landscapes: [], house: [] }; }
	displaySignatorial = root.attr('data-signatorial')
		|| (typeof signatorial !== 'undefined' ? signatorial : '');
	displayMachineClass = root.attr('data-machine-class') || '';
	var st = displayView(w);
	if (!st) { return; }
	// The first paint seeds this window's selected device; a later bind keeps
	// whatever the person chose here.
	if (!st.device) { st.device = root.attr('data-current') || displaySignatorial || ''; }
	// The scroll is this window's own view, not the page's.
	root.off('scroll.display').on('scroll.display', function() { st.scroll = this.scrollTop; });
	if (st.scroll) { root.scrollTop(st.scroll); }
	w.data('display_bound', 1);
	displayPillsInit(w);
	displayDeviceInit(w);
	displayMachinesInit(w);
	displayWallpaperInit(w);
	displayScreensaverInit(w);
	displayZoomInit(w);
	displayAccessibilityInit(w);
}

// The JSON object for one device, or an empty one while the page has not filled it.
function displaySettingsFor(device) {
	return displayState[device] || {};
}

// Remember a saved value in the page's own copy, so a tab change shows it
// without asking the server again.
function displayRemember(device, key, value) {
	if (!device) { return; }
	if (!displayState[device]) { displayState[device] = {}; }
	displayState[device][key] = value;
}

// Does this device's row govern the machine this window is open on? Me always
// does; a class row does only while Me has written nothing of its own.
function displayDeviceIsThisMachine(win, device) {
	var st = displayView(win);
	if (!st || st.remote) { return false; }
	if (!device) { return false; }
	if (device === displaySignatorial) { return true; }
	if (device !== displayMachineClass) { return false; }
	var me = displaySettingsFor(displaySignatorial);
	return !(me.wallpaper && me.wallpaper.length);
}

function displaySave(win, device, settings, done) {
	// A remote machine has its own route; the local row is untouched. The
	// caller still owns the local painting, and it skips it while a remote is
	// named (displayDeviceIsThisMachine answers false), so nothing changes here.
	var st = displayView(win);
	if (st && st.remote) { displayRemoteSave(win, settings, done); return; }
	if (!device || !settings) { return; }
	$.ajax({
		url: '/manager/display/save',
		type: 'POST',
		dataType: 'json',
		data: { device: device, settings: JSON.stringify(settings) },
		success: function(response) {
			if (!response || !response.ok) {
				if (typeof done === 'function') { done(null); }
				return;
			}
			for (var key in settings) {
				if (Object.prototype.hasOwnProperty.call(settings, key)) {
					displayRemember(device, key, settings[key]);
				}
			}
			if (typeof done === 'function') { done(response); }
		},
		error: function() {
			if (typeof done === 'function') { done(null); }
		}
	});
}

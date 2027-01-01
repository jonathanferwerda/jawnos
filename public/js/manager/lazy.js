// Lazy app scripts.
//
// The page used to download every manager script before the desktop appeared.
// Now the core bundle carries only what a window needs before an app is opened;
// an app's own scripts arrive from /js/manager/app.js the first time the app is
// used, and are never requested again on this page.
//
// Three pieces make that safe:
//
//   * jawnosLoadApp queues a request and runs the callback after the chunk has
//     executed. One request is in flight at a time, so two apps that share a
//     script (the synth in Studio, the travel markers) cannot execute it twice.
//   * The start-menu icons/menu rows are drawn by the server, but each app used
//     to register its own click handler inside its script. The click dispatcher
//     below catches the first one, loads the chunk, then replays the click so
//     the app's own handler (or the Handbook's core handler) runs for real.
//   * Some core code calls an app function directly (Handbook's Today cards,
//     People opening Relational). The stubs installed here load the app and then
//     call the real definition, which replaces the stub when the chunk runs.
//
// JavaScript that has run cannot be unloaded from the page; this keeps it out of
// the page until it is needed. Closing an app releases its runtime objects where
// the app does that itself.

var jawnos_loaded_scripts = {};
var jawnos_load_busy = false;
var jawnos_load_queue = [];
var jawnos_toggle_replay = false;
var jawnos_toggle_pending = {};

// jawn-web keeps a top-level `var` in the global environment rather than on
// the window object; read the bare identifier first (the browser resolves the
// same binding) and fall back to the window property for pages that set it only
// there.
function jawnosWindowMap(name) {
	if (typeof window != 'undefined' && window[name]) { return window[name]; }
	return {};
}

function jawnosAppFiles(app) {
	var map = (typeof jawnos_app_scripts != 'undefined' && jawnos_app_scripts) ||
		jawnosWindowMap('jawnos_app_scripts');
	return map[app] || [];
}

function jawnosAppIsLoaded(app) {
	var files = jawnosAppFiles(app);
	if (!files.length) { return true; }
	for (var i = 0; i < files.length; i++) {
		if (!jawnos_loaded_scripts[files[i]]) { return false; }
	}
	return true;
}

// An app whose scripts all live under /js/chunks/ is a swappable classic chunk:
// it registers a factory through jawnosChunkRegister instead of binding at top
// level, so the chunk host owns its lifetime and a later `chunks` revision can
// tear it down and re-run it. An explicit window.jawnos_chunk_apps entry forces
// the path for an app that mixes chunk and manager files; everything else stays
// on the raw <script> path.
function jawnosAppIsChunk(app) {
	var forced = (typeof jawnos_chunk_apps != 'undefined' && jawnos_chunk_apps) ||
		jawnosWindowMap('jawnos_chunk_apps');
	if (forced[app]) { return true; }
	var files = jawnosAppFiles(app);
	if (!files.length) { return false; }
	for (var i = 0; i < files.length; i++) {
		if (files[i].indexOf('/js/chunks/') !== 0) { return false; }
	}
	return true;
}

function jawnosLoadApp(app, callback, onfail) {
	if (jawnosAppIsLoaded(app)) {
		if (typeof callback === 'function') { callback(); }
		return;
	}
	jawnos_load_queue.push({ app: app, callback: callback, onfail: onfail });
	jawnosLoadPump();
}

function jawnosPrefetchApp(app) {
	jawnosLoadApp(app, null);
}

function jawnosLoadPump() {
	if (jawnos_load_busy || !jawnos_load_queue.length) { return; }
	var job = jawnos_load_queue.shift();
	var files = jawnosAppFiles(job.app);
	var need = [];
	for (var i = 0; i < files.length; i++) {
		if (!jawnos_loaded_scripts[files[i]]) { need.push(files[i]); }
	}
	if (!need.length) {
		jawnosCall(job);
		jawnosLoadPump();
		return;
	}
	jawnos_load_busy = true;
	var key = need.join(',');
	var url = '/js/manager/app.js?files=' + encodeURIComponent(key);
	var done = function () {
		for (var i = 0; i < need.length; i++) { jawnos_loaded_scripts[need[i]] = 1; }
		jawnos_load_busy = false;
		jawnosCall(job);
		jawnosLoadPump();
	};
	var failed = function () {
		// Leave the scripts unmarked so the next press retries. The app does not
		// open this time; a failed chunk is a network problem, not a lost click.
		jawnos_load_busy = false;
		delete jawnos_toggle_pending[job.app];
		console.error('jawnos: could not load scripts for ' + job.app + ' (' + key + ')');
		// A caller that chains (the layout chunk behind the paint chunk) needs to
		// know the load failed so it can retry rather than wait forever.
		if (typeof job.onfail === 'function') {
			try { job.onfail(); } catch (error) { console.error('jawnos: lazy app fail handler ' + job.app, error); }
		}
		jawnosLoadPump();
	};
	if (jawnosAppIsChunk(job.app) && typeof jawnosChunkMount === 'function') {
		// A swappable classic chunk: the host fetches and syntax-checks the script
		// before it mounts it under a tracked ctx, so a later chunks refresh can
		// tear it down and re-run it. The version is the page's chunks hash; the
		// host appends it as &v= because this route URL already has a query.
		var version = '';
		try {
			var parts = (typeof jawnos_page_parts != 'undefined' && jawnos_page_parts) ||
				jawnosWindowMap('jawnos_page_parts');
			version = parts.chunks || '';
		} catch (e) { version = ''; }
		var root = document.body || document.documentElement;
		Promise.resolve(jawnosChunkMount(job.app, url, version, root, { app: job.app })).then(done, failed);
		return;
	}
	var script = document.createElement('script');
	// No version token: the chunk route's ETag is a content hash, so an
	// unchanged chunk revalidates to a 304 and a changed one downloads.
	script.src = url;
	script.async = true;
	script.onload = done;
	script.onerror = failed;
	document.head.appendChild(script);
}

function jawnosCall(job) {
	if (typeof job.callback !== 'function') { return; }
	try { job.callback(); }
	catch (e) { console.error('jawnos: lazy app ' + job.app, e); }
}

// ---- the layout chunk ------------------------------------------------------
//
// The canvas printers (timeline, calendar, leaderboard, continent, clockface,
// narrator) are one group the desk never draws, so they are not in the core
// bundle: a canvas layout asks for /js/manager/layout.js once, at boot, and the
// chunk executes after the core has handed the dock and taskbar to the parser.
// The first calculator() draw waits for it (see the gate below), so no view
// draws with a printer missing; the desk skips the request entirely.
//
// The printers call headerPrinter and share headerHeight/appPosition with the
// displaypaint chunk, so that chunk is loaded first: on a desk it is the only
// part asked for, and a canvas layout waits for it before injecting the layout
// script.
var jawnos_layout_loaded = false;
var jawnos_layout_busy = false;
var jawnos_layout_waiting = [];

function jawnosLayoutWanted() {
	var layout = '';
	try { layout = localStorage.getItem('layout') || ''; } catch (e) { layout = ''; }
	// the desk is a wallpaper plus a layer of items, never a canvas view; a fresh
	// page has no layout yet and initializer() gives it the desk
	return layout.length > 0 && layout != 'desk';
}

function jawnosLoadLayout(callback) {
	if (jawnos_layout_loaded) {
		if (typeof callback === 'function') { callback(); }
		return;
	}
	if (typeof callback === 'function') { jawnos_layout_waiting.push(callback); }
	if (jawnos_layout_busy) { return; }
	jawnos_layout_busy = true;
	// The paint chunk first: its header, press and resize watch are what the
	// printers below call. A failed load drops the waiters and lets the next poll
	// (or the calculator gate) try again, exactly like the layout route's own
	// onerror.
	jawnosLoadApp('displaypaint', jawnosLoadLayoutScript, function () {
		jawnos_layout_busy = false;
		jawnos_layout_waiting = [];
		console.error('jawnos: could not load the display paint chunk');
	});
}

function jawnosLoadLayoutScript() {
	var script = document.createElement('script');
	script.src = '/js/manager/layout.js';
	script.async = true;
	script.onload = function () {
		jawnos_layout_loaded = true;
		jawnos_layout_busy = false;
		var waiting = jawnos_layout_waiting;
		jawnos_layout_waiting = [];
		for (var i = 0; i < waiting.length; i++) {
			try { waiting[i](); }
			catch (e) { console.error('jawnos: layout draw', e); }
		}
	};
	script.onerror = function () {
		// leave it unloaded: the next poll asks again, rather than drawing with a
		// printer missing
		jawnos_layout_busy = false;
		jawnos_layout_waiting = [];
		console.error('jawnos: could not load the layout scripts');
	};
	document.head.appendChild(script);
}

// The first calculator() draw may not run before the printers are here. The
// wrapper is installed at ready (the core has defined calculator by then) and
// re-reads the layout on every call, so a page that settles on the desk passes
// straight through and one that switches to a canvas view loads the chunk first.
//
// The same ready pass starts the displaypaint chunk: a canvas layout loads it
// ahead of the layout script (jawnosLoadLayout does), while a desk page has no
// layout chunk and asks for the paint chunk itself. That is deliberately at
// ready, not here - widget_host.js (which owns jawnosChunkMount) is parsed after
// this file, and the chunk must go through the host to stay swappable.
(function () {
	function gate() {
		var real = window.calculator;
		if (typeof real !== 'function' || real.jawnos_layout_gate) { return; }
		var wrapper = function () {
			if (!jawnosLayoutWanted() || jawnos_layout_loaded) { return real.apply(this, arguments); }
			var self = this, args = arguments;
			jawnosLoadLayout(function () { real.apply(self, args); });
		};
		wrapper.jawnos_layout_gate = true;
		window.calculator = wrapper;
	}
	$(function () {
		gate();
		if (jawnosLayoutWanted()) { jawnosLoadLayout(); }
		else { jawnosPrefetchApp('displaypaint'); }
	});
})();

// The first click on a lazy app's icon, before its script is there. Returns the
// app and the id/class token that matched, so the replay can find the icon
// again if the start menu was re-rendered while the chunk was loading.
function jawnosToggleApp(el) {
	var map = (typeof jawnos_toggle_apps != 'undefined' && jawnos_toggle_apps) ||
		jawnosWindowMap('jawnos_toggle_apps');
	var node = el;
	for (var depth = 0; depth < 5 && node && node.nodeType === 1; depth++) {
		var id = node.id || '';
		if (id && map[id]) { return { app: map[id], token: id }; }
		var cls = (node.getAttribute ? node.getAttribute('class') : '') || '';
		cls = cls.split(/\s+/);
		for (var i = 0; i < cls.length; i++) {
			if (cls[i] && map[cls[i]]) { return { app: map[cls[i]], token: cls[i] }; }
		}
		node = node.parentNode;
	}
	return null;
}

function jawnosToggleTarget(el, token) {
	if (el && document.documentElement.contains(el)) { return $(el); }
	if (!token) { return $([]); }
	var again = $('#' + token);
	if (again.length) { return again.first(); }
	return $('.' + token).first();
}

$(document).on('click', function (e) {
	if (jawnos_toggle_replay) { return; }
	var hit = jawnosToggleApp(e.target);
	if (!hit || jawnosAppIsLoaded(hit.app)) { return; }
	e.preventDefault();
	e.stopImmediatePropagation();
	var app = hit.app;
	if (jawnos_toggle_pending[app]) { return; }
	jawnos_toggle_pending[app] = 1;
	var el = e.target;
	if (typeof jawnosLoadingPulse === 'function') {
		jawnosLoadingPulse($(el).closest('.start_menu_item'));
	}
	jawnosLoadApp(app, function () {
		delete jawnos_toggle_pending[app];
		var target = jawnosToggleTarget(el, hit.token);
		jawnos_toggle_replay = true;
		try {
			if (target.length) {
				// the chunk may have taken a while; the pressed icon is still the
				// right source for the window's motion, so stamp it again now
				if (typeof jawnosWindowOriginFromElement == 'function') { jawnosWindowOriginFromElement(target[0], app); }
				target.trigger('click');
			}
			else if (typeof appWindowOpener === 'function') { appWindowOpener(app, Date.now(), { visible: 'yes' }); }
		}
		finally { jawnos_toggle_replay = false; }
	});
});

// A press is a better prefetch than hover: the click is already on its way, so
// the chunk is usually in place by the time the click handler runs.
$(document).on('pointerdown mousedown touchstart', function (e) {
	var hit = jawnosToggleApp(e.target);
	if (hit && !jawnosAppIsLoaded(hit.app)) { jawnosPrefetchApp(hit.app); }
});

// Stubs for the entry points core code may call directly. The app's own
// definition replaces the stub when the chunk executes.
(function () {
	var entries = (typeof jawnos_app_entry != 'undefined' && jawnos_app_entry) ||
		jawnosWindowMap('jawnos_app_entry');
	for (var app in entries) {
		if (!entries.hasOwnProperty(app)) { continue; }
		var names = entries[app] || [];
		for (var i = 0; i < names.length; i++) {
			(function (app, name) {
				if (typeof window[name] === 'function') { return; }
				var stub = function () {
					var args = arguments;
					var self = this;
					jawnosLoadApp(app, function () {
						if (window[name] === stub) {
							console.error('jawnos: ' + app + ' loaded without defining ' + name);
							return;
						}
						window[name].apply(self, args);
					});
				};
				window[name] = stub;
			})(app, names[i]);
		}
	}
})();

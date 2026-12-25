// Page windows reported to the JawnOS compositor.
//
// The page's `.wind` windows are DOM elements, not native Wayland surfaces yet.
// The compositor cannot see them, so the page reports each visible window's
// identity, desk, rectangle, z order and visibility over the desktop bridge.
// The compositor keeps them in wm.c beside the native windows and exposes both
// through its `list` IPC; a per-window content surface binds to a row by
// advertising `jawnos-window:<id>` as its xdg app_id. Only the compositor
// session advertises `JawnDesktop.hostWindows`, so a Sway or plain-browser page
// does no work here.

var jawnosPageWindowsSig = '';
var jawnosPageWindowsInFlight = false;
var jawnosPageWindowsTimer = 0;

function jawnosPageWindowsSupported() {
	if (!(window.JawnDesktop && window.JawnDesktop.hostWindows
		&& typeof jawnosDesktopCall === 'function')) { return false; }
	// The coordinator reports every .wind row; a solo content view reports
	// only its own row when the shell injects the hostSoloView marker.
	if (window.jawnos_solo_view && !window.JawnDesktop.hostSoloView) { return false; }
	return true;
}

// The coordinator keeps a surface-bound window's .wind as its model row but
// stops painting it: the compositor's content surface owns the rect.
function jawnosHostSurfaceSet(id, bound) {
	var el = id ? document.getElementById(String(id)) : null;
	if (!el) { return false; }
	if (bound) { el.classList.add('host_surface_window'); }
	else { el.classList.remove('host_surface_window'); }
	return true;
}
window.jawnosHostSurfaceSet = jawnosHostSurfaceSet;

// The compositor's desk is a positive integer. The page's desks are workspace
// ids, so their order in the shell layout is the number the compositor sees;
// the active desk always maps to 1 in a single-desk layout.
function jawnosPageDeskNumber(id) {
	var layout = (typeof jawnosShellLayout === 'function') ? jawnosShellLayout() : null;
	var list = (layout && layout.workspaces) ? layout.workspaces : [];
	for (var i = 0; i < list.length; i++) {
		if (list[i] && String(list[i].id) === String(id)) { return i + 1; }
	}
	var n = parseInt(id, 10);
	return (n > 0) ? n : 1;
}

function jawnosPageWindowRect(el) {
	var node = $(el);
	var left = parseFloat(node.css('left')) || 0;
	var top = parseFloat(node.css('top')) || 0;
	var width = parseFloat(node.css('width')) || node.outerWidth() || 0;
	var height = parseFloat(node.css('height')) || node.outerHeight() || 0;
	return {
		x: Math.round(left),
		y: Math.round(top),
		w: Math.round(width),
		h: Math.round(height)
	};
}

function jawnosPageWindowsSnapshot() {
	var active_id = (typeof jawnosWorkspaceActiveId === 'function')
		? jawnosWorkspaceActiveId() : 'ws-main';
	var active_desk = jawnosPageDeskNumber(active_id);
	var rows = [];
	var seen = {};
	$('.wind, .assistant_view').each(function () {
		var el = $(this);
		var app = el.attr('app')
			|| (el.attr('data-tile-kind') === 'assistant' ? 'assistant' : '');
		if (!app) { return; }
		var id = el.attr('id') || '';
		if (!id) {
			var stamp = el.attr('timestamp') || '';
			id = stamp ? ('window_' + stamp) : ('page_' + app + '_' + rows.length);
		}
		if (seen[id]) { id = id + '_' + rows.length; }
		seen[id] = 1;
		var here = (typeof jawnosWorkspaceWindowHere === 'function')
			? jawnosWorkspaceWindowHere(el) : true;
		var primary = el.attr('workspace') || active_id;
		var desk = here ? active_desk : jawnosPageDeskNumber(primary);
		var visible = !!(here && el.is(':visible') && el.attr('ws_visible') !== 'no');
		var rect = jawnosPageWindowRect(el);
		var title = $.trim(el.find('.name_text').first().text() || '') || app;
		if (el.attr('data-tile-kind') === 'assistant' && title === app) {
			title = jawnosNativeT('Assistant');
		}
		var z = parseInt(el.css('z-index'), 10);
		if (isNaN(z)) { z = rows.length + 1; }
		rows.push({
			id: String(id),
			app: String(app),
			title: String(title),
			desk: desk,
			x: rect.x,
			y: rect.y,
			w: rect.w,
			h: rect.h,
			z: z,
			visible: visible,
			fullscreen: (el.hasClass('window_full_viewport') || el.hasClass('full_app_window')) ? 1 : 0,
			stamp: String(el.attr('timestamp') || ''),
			terminal_id: String(el.attr('data-terminal-id') || ''),
			window_id: String(el.attr('data-window-id') || '')
		});
	});
	return { active_desk: active_desk, windows: rows };
}

function jawnosPageWindowsSync(force) {
	if (!jawnosPageWindowsSupported()) { return; }
	var snapshot = jawnosPageWindowsSnapshot();
	var sig = JSON.stringify(snapshot);
	if (!force && sig === jawnosPageWindowsSig) { return; }
	if (jawnosPageWindowsInFlight) { return; }
	jawnosPageWindowsSig = sig;
	jawnosPageWindowsInFlight = true;
	jawnosDesktopCall('page_windows', snapshot, 4000).then(function (res) {
		jawnosPageWindowsInFlight = false;
		if (!res || !res.ok) { jawnosPageWindowsSig = ''; }
		var acts = (res && res.actions) || [];
		if (acts.length && typeof jawnosPageWindowAction === 'function') {
			for (var i = 0; i < acts.length; i++) {
				var a = acts[i] || {};
				jawnosPageWindowAction(a.id, a.action);
			}
			setTimeout(function () { jawnosPageWindowsSync(true); }, 0);
		}
	}, function () {
		jawnosPageWindowsInFlight = false;
		jawnosPageWindowsSig = '';
	});
}

function jawnosPageWindowsStart() {
	if (!jawnosPageWindowsSupported()) { return; }
	jawnosPageWindowsSync();
	if (jawnosPageWindowsTimer) { return; }
	jawnosPageWindowsTimer = setInterval(function () {
		if (document.hidden) { return; }
		jawnosPageWindowsSync();
	}, 1000);
}

$(function () { jawnosPageWindowsStart(); });

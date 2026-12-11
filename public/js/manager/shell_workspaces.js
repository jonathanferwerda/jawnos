// The desk side of workspaces: a window belongs to the desk it was opened on,
// the pile it sits in belongs to that desk too, and switching desks hides one
// set and shows the other. shell_layout.js owns the layout and the bars; this
// file owns the windows and the switcher widget.
//
// Each workspace gets its own default pile id, so the hidden windows of one
// desk never number the slots of another. A window the person had minimised
// stays minimised when its desk comes back: `ws_visible` is the state it was
// left in, while the class marks the hide that belongs to the switch itself.

function jawnosWorkspaceActiveId() {
	if (typeof jawnosShellActiveWorkspace == 'function') {
		var ws = jawnosShellActiveWorkspace();
		if (ws && ws.id) { return ws.id; }
	}
	return 'ws-main';
}

function jawnosWorkspaceMainId() {
	if (typeof jawnosShellLayout == 'function') {
		var layout = jawnosShellLayout();
		if (layout.workspaces && layout.workspaces[0] && layout.workspaces[0].id) {
			return layout.workspaces[0].id;
		}
	}
	return 'ws-main';
}

// The default pile a desk opens a window into. The first desk keeps the old
// shared stack so its saved piles still restore; every other desk names its own.
function jawnosWorkspaceStackDefault(id) {
	id = id || jawnosWorkspaceActiveId();
	return (id && id != jawnosWorkspaceMainId()) ? ('ws-' + id) : windowTiledDefaultStack;
}

// The pile a window belongs to, whether it set one when it joined a pile or is
// still falling back to its desk's default.
function jawnosWorkspaceWindowStack(win) {
	var stack = $(win).attr('stack');
	if (stack !== undefined && stack !== null && stack !== '') { return String(stack); }
	return jawnosWorkspaceStackDefault($(win).attr('workspace') || jawnosWorkspaceActiveId());
}

// A window may be shown on more than one desk. The set rides in `workspaces`
// (space-separated ids); `workspace` stays the primary - the desk whose pile it
// joins - so a window with no set is on its one desk only.
function jawnosWorkspaceIdsFrom(raw) {
	if (!raw) { return null; }
	var ids = $.isArray(raw) ? raw.slice() : String(raw).split(/[\s,]+/);
	ids = $.grep(ids, function (id) { return !!id; });
	return ids.length ? ids : null;
}

function jawnosWorkspaceWindowIds(win) {
	win = (win && win.jquery) ? win : $(win);
	return jawnosWorkspaceIdsFrom(win.attr('workspaces'));
}

// A window carries the desk it was opened on. The stored record is the truth
// for a restored window; a fresh one belongs to the desk in front.
function jawnosWorkspaceWindowTag(win, id) {
	win = (win && win.jquery) ? win : $(win);
	if (!win.length) { return ''; }
	id = id || win.attr('workspace') || jawnosWorkspaceActiveId();
	win.attr('workspace', id);
	if (!win.attr('stack')) {
		var stack = jawnosWorkspaceStackDefault(id);
		if (stack != windowTiledDefaultStack) { win.attr('stack', stack); }
	}
	if (!win.attr('ws_visible')) {
		win.attr('ws_visible', win.is(':visible') ? 'yes' : 'no');
	}
	return id;
}

// The saved record for a window being restored. The app, its instance (if it is
// one of several) and the desk together name the record; a record from an older
// build is matched by app and desk.
function jawnosWorkspaceStoredRecord(all, win, desk) {
	var app = win.attr('app') || '';
	var instance = win.attr('data-terminal-id') || win.attr('data-window-id') || '';
	desk = desk || win.attr('workspace') || '';
	var exact = all[app + '|' + instance + '|' + desk];
	if (exact) { return exact; }
	var found = null;
	$.each(all, function (k, v) {
		if (!v || v.type != 'window') { return; }
		if ((v.app || String(k).split('|')[0]) != app) { return; }
		if (desk && (v.workspace || '') && v.workspace != desk) { return; }
		if (instance && (v.terminal_id || v.window_id || '') && (v.terminal_id || v.window_id) != instance) { return; }
		found = v;
	});
	return found || {};
}

// Read the saved record for a window that is being restored. A window opened
// for the first time has none and takes the desk in front; a saved one carries
// its desk and its pile, including a legacy main-desk stack that has to be
// lifted to the desk it is restored into.
function jawnosWorkspaceWindowNew(win, desk) {
	win = (win && win.jquery) ? win : $(win);
	if (!win.length) { return; }
	var stored = {};
	try {
		var all = JSON.parse(sessionStorage.getItem('window_storage') || '{}') || {};
		stored = jawnosWorkspaceStoredRecord(all, win, desk);
	}
	catch (e) { stored = {}; }
	var set = jawnosWorkspaceIdsFrom(stored.workspaces);
	// The desk this render was for is the truth; the record's own desk is the
	// fallback for an older save.
	var id = desk || stored.workspace || jawnosWorkspaceActiveId();
	// A restored set is the truth: the primary is one of its desks.
	if (set && $.inArray(String(id), set) < 0) { id = set[0]; }
	if (stored.stack !== undefined && stored.stack !== null && stored.stack !== ''
		&& String(stored.stack) != windowTiledDefaultStack) {
		win.attr('stack', String(stored.stack));
	}
	else if (id != jawnosWorkspaceMainId()) {
		win.attr('stack', jawnosWorkspaceStackDefault(id));
	}
	jawnosWorkspaceWindowTag(win, id);
	if (set) { win.attr('workspaces', set.join(' ')); }
	if (stored.ws_visible == 'yes' || stored.ws_visible == 'no') {
		win.attr('ws_visible', stored.ws_visible);
	}
	jawnosWorkspaceWindowApplyOne(win);
}

// A window restored through an opener rather than the generic window maker:
// apply the saved desk and the saved visibility once its own opener has shown
// or hidden it.
function jawnosWorkspaceWindowRestore(win, v) {
	win = (win && win.jquery) ? win : $(win);
	if (!win.length) { return; }
	var set = jawnosWorkspaceIdsFrom(v && v.workspaces);
	var id = (v && v.workspace) || win.attr('workspace') || jawnosWorkspaceActiveId();
	if (set && $.inArray(String(id), set) < 0) { id = set[0]; }
	win.attr('workspace', id);
	if (set) { win.attr('workspaces', set.join(' ')); }
	if (v && (v.ws_visible == 'yes' || v.ws_visible == 'no')) {
		win.attr('ws_visible', v.ws_visible);
	}
	else if (!win.attr('ws_visible')) {
		win.attr('ws_visible', win.is(':visible') ? 'yes' : 'no');
	}
	if (v && v.stack !== undefined && v.stack !== null && v.stack !== ''
		&& String(v.stack) != windowTiledDefaultStack) {
		win.attr('stack', String(v.stack));
	}
	else if (!win.attr('stack') && id != jawnosWorkspaceMainId()) {
		win.attr('stack', jawnosWorkspaceStackDefault(id));
	}
	jawnosWorkspaceWindowApplyOne(win);
}

// Is this window shown on that desk? A window with a set is on every desk in
// it; one with a single desk only there. A window with no desk yet belongs to
// the one in front, which is what a restore of an old record means.
function jawnosWorkspaceWindowOn(win, id) {
	win = (win && win.jquery) ? win : $(win);
	if (!id) { return false; }
	var ids = jawnosWorkspaceWindowIds(win);
	if (ids) { return $.inArray(String(id), ids) >= 0; }
	return (win.attr('workspace') || jawnosWorkspaceActiveId()) == id;
}

function jawnosWorkspaceWindowHere(win) {
	win = (win && win.jquery) ? win : $(win);
	return jawnosWorkspaceWindowOn(win, jawnosWorkspaceActiveId());
}

// Put one window in the state its desk and its own minimise say it should be.
// The class marks a hide this switcher made, so a switch never mistakes a
// window the person minimised for one it put away.
function jawnosWorkspaceWindowApplyOne(win) {
	win = (win && win.jquery) ? win : $(win);
	if (!win.length) { return; }
	if (!win.attr('ws_visible')) {
		win.attr('ws_visible', win.is(':visible') ? 'yes' : 'no');
	}
	var here = jawnosWorkspaceWindowHere(win);
	if (!here) {
		if (!win.hasClass('jawnos_ws_away')) {
			// First move away from this desk: the state on screen is the one to
			// remember. Later switches leave it alone.
			win.attr('ws_visible', win.is(':visible') ? 'yes' : 'no');
			win.addClass('jawnos_ws_away');
		}
		win.hide();
		return;
	}
	if (!win.hasClass('jawnos_ws_away')) { return; }
	win.removeClass('jawnos_ws_away');
	if (win.attr('ws_visible') == 'no') { win.hide(); }
	else { win.show(); }
}

// Lay every window back on its own desk after the active desk changes: hide the
// ones that are not here, and give the ones that are their own state back.
function jawnosWorkspaceApplyWindows() {
	$('.wind').each(function () {
		var win = $(this);
		if (!win.attr('workspace')) { jawnosWorkspaceWindowTag(win); }
		jawnosWorkspaceWindowApplyOne(win);
	});
}

// Send a window to another desk. A tiled window joins that desk's own pile; a
// pinned, maximized or free one keeps the place it has. It leaves its old pile
// closed behind it and waits on the target desk in the state it was in.
function jawnosWorkspaceWindowMove(win, target) {
	win = (win && win.jquery) ? win : $(win);
	if (!win.length) { return; }
	var layout = jawnosShellLayout();
	var to = null;
	$.each(layout.workspaces || [], function (i, ws) { if (ws && ws.id == target) { to = ws; } });
	if (!to || to.kind == 'peer' || to.id == jawnosWorkspaceActiveId()) { return; }
	var state = win.hasClass('jawnos_ws_away') ? (win.attr('ws_visible') || 'no') : (win.is(':visible') ? 'yes' : 'no');
	var free = win.attr('free') == '1';
	var keep = free
		|| win.attr('pre_dimensioned') == '1'
		|| win.attr('view') == 'max' || win.attr('view') == 'left' || win.attr('view') == 'right'
		|| (typeof windowPlaceIsLocked == 'function' && windowPlaceIsLocked(win));
	// Close the slot it held on the desk it is leaving.
	if (typeof windowTiledLeave == 'function') { windowTiledLeave(win, free); }
	win.attr('workspace', to.id).removeAttr('workspaces').attr('ws_visible', state);
	win.removeAttr('tile').removeAttr('stack_at');
	if (keep) {
		win.removeAttr('stack');
		if (free) { win.attr('free', '1'); }
	}
	else {
		var stack = jawnosWorkspaceStackDefault(to.id);
		if (stack != windowTiledDefaultStack) { win.attr('stack', stack); }
		else { win.removeAttr('stack'); }
		if (typeof windowTiledInsertAt == 'function' && typeof windowNextTileSlot == 'function') {
			windowTiledInsertAt(win, windowNextTileSlot(stack), stack);
		}
	}
	// It is on the other desk now, and waits there in the state it had.
	win.addClass('jawnos_ws_away').hide();
	if (typeof jawnosWorkspaceApplyWindows == 'function') { jawnosWorkspaceApplyWindows(); }
	if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
	if (typeof jawnosDockWindowsRender == 'function') { jawnosDockWindowsRender(); }
	if (typeof windowSaver == 'function') { windowSaver(); }
	if (typeof jawnosWorkspaceWidgetSync == 'function') { jawnosWorkspaceWidgetSync(); }
}

// Show or hide a window on one desk. A window about to stand on more than one
// desk floats free of any single desk's pile, so it keeps the place the person
// sees; its own minimise still decides whether it shows. A window is never left
// with no desk at all.
function jawnosWorkspaceWindowShow(win, id, on) {
	win = (win && win.jquery) ? win : $(win);
	if (!win.length || !id) { return; }
	id = String(id);
	var ids = jawnosWorkspaceWindowIds(win);
	if (!ids) { ids = [String(win.attr('workspace') || jawnosWorkspaceActiveId())]; }
	if (on) {
		if ($.inArray(id, ids) < 0) { ids.push(id); }
	}
	else {
		ids = $.grep(ids, function (other) { return other != id; });
	}
	if (!ids.length) { return; }
	if ($.inArray(String(win.attr('workspace')), ids) < 0) { win.attr('workspace', ids[0]); }
	if (ids.length > 1) {
		if (win.attr('free') != '1' && typeof windowTiledLeave == 'function') { windowTiledLeave(win, true); }
		win.attr('workspaces', ids.join(' '));
	}
	else {
		win.removeAttr('workspaces');
	}
	jawnosWorkspaceWindowApplyOne(win);
	if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
	if (typeof jawnosDockWindowsRender == 'function') { jawnosDockWindowsRender(); }
	if (typeof windowSaver == 'function') { windowSaver(); }
	if (typeof jawnosWorkspaceWidgetSync == 'function') { jawnosWorkspaceWidgetSync(); }
}

// ---- the desk's host and its window roster -------------------------------
// A desk belongs to one machine at a time. That machine hosts it: it owns the
// live windows, writes the roster of what is open on it, and keeps the hidden
// desks running. Another machine reads the roster and mirrors the desk while
// the host is online; if the host is gone, a machine can take the desk over.
//
// The roster is semantic only. It names the app and its instance, never a
// pixel, so every screen lays the same windows out for itself.

var jawnosWorkspaceRosterTimer = null;
var jawnosWorkspaceRosterSent = {};

function jawnosWorkspaceSignatorial() {
	return (typeof signatorial != 'undefined') ? String(signatorial) : '';
}

function jawnosWorkspaceMachine(host) {
	var list = (typeof jawnosWorkspaceSources != 'undefined' && jawnosWorkspaceSources) ? jawnosWorkspaceSources.machines : null;
	var found = null;
	if (!list) { return null; }
	$.each(list, function (i, m) {
		if (!m) { return; }
		if ((m.signatorial && m.signatorial == host) || (m.uuid && m.uuid == host)) { found = m; }
	});
	return found;
}

// Is that desk's host there to run it? Our own desk always is. A host missing
// from the house roster has left, so the desk may be adopted; while the roster
// has not loaded yet, assume the host is there rather than steal the desk.
function jawnosWorkspaceHostOnline(host) {
	if (!host || host == jawnosWorkspaceSignatorial()) { return true; }
	var list = (typeof jawnosWorkspaceSources != 'undefined' && jawnosWorkspaceSources) ? jawnosWorkspaceSources.machines : null;
	if (!list) { return true; }
	var m = jawnosWorkspaceMachine(host);
	if (!m) { return false; }
	return !!(m.online == 1 || m.online === true);
}

function jawnosWorkspaceDeskRemote(ws) {
	if (!ws || ws.kind == 'peer') { return false; }
	var host = ws.host || '';
	if (!host || host == jawnosWorkspaceSignatorial()) { return false; }
	return jawnosWorkspaceHostOnline(host);
}

function jawnosWorkspaceDeskMine(ws) {
	if (!ws || ws.kind == 'peer') { return false; }
	var host = ws.host || '';
	return !host || host == jawnosWorkspaceSignatorial();
}

function jawnosWorkspaceDeskHostName(ws) {
	if (!ws) { return ''; }
	if (ws.host_name) { return ws.host_name; }
	var m = jawnosWorkspaceMachine(ws.host || '');
	return (m && m.hostname) ? m.hostname : '';
}

// What is open on a desk, as the host can name it without its screen.
function jawnosWorkspaceRoster(deskId) {
	var list = [];
	$('.wind').each(function () {
		var win = $(this);
		// The primary desk is the window's own, even when it is shown on others.
		if ((win.attr('workspace') || '') != deskId) { return; }
		var app = win.attr('app') || '';
		if (!app) { return; }
		var terminal_id = win.attr('data-terminal-id') || '';
		var window_id = win.attr('data-window-id') || '';
		var title = $.trim(win.find('.name_text').first().text() || '');
		// The window's own themed icon, so a remote row is not the hand-drawn
		// fallback every other app would share.
		var icon = win.find('.window_icon').first().attr('src') || '';
		var entry = {
			key: app + '|' + (terminal_id || window_id || ''),
			app: app,
			terminal_id: terminal_id,
			window_id: window_id,
			title: title.slice(0, 80),
			icon: icon,
			visible: win.hasClass('jawnos_ws_away') ? (win.attr('ws_visible') || 'no') : (win.is(':visible') ? 'yes' : 'no'),
			size: (win.attr('view') == 'max' || win.find('.restore_button').is(':visible')) ? 'max' : 'normal'
		};
		// A window this machine is beaming carries its live-view invite, so a
		// guest's remote tile can open the picture instead of this machine's Manager.
		var share = (typeof jawnosWindowShareFor == 'function') ? jawnosWindowShareFor(win.attr('id')) : null;
		if (share) { entry.share = share.share; entry.share_url = share.url; }
		list.push(entry);
	});
	return list;
}

function jawnosWorkspaceDeskPush(ws, remove, expected_host) {
	if (!ws || !ws.id) { return null; }
	var data = {
		desk: JSON.stringify(ws),
		remove: remove ? 1 : 0,
		signatorial: jawnosWorkspaceSignatorial()
	};
	// Taking a desk over is a compare-and-set: the server refuses the claim if
	// another machine has already taken it since this one last read the house.
	if (expected_host !== undefined) { data.expected_host = expected_host; }
	return $.post('/manager/shell/workspace_desk', data).fail(function () {
		// A failed write is retried when the desk next changes.
		try { if (jawnosShell && jawnosShell.desk_sent) { delete jawnosShell.desk_sent[ws.id]; } } catch (e) { }
		delete jawnosWorkspaceRosterSent[ws.id];
	});
}

function jawnosWorkspaceDeskRemove(id) {
	if (!id) { return; }
	$.post('/manager/shell/workspace_desk', {
		desk: JSON.stringify({ id: id }),
		remove: 1,
		signatorial: jawnosWorkspaceSignatorial()
	});
}

// A window opened, closed or moved: the desk's roster is stale. Debounced,
// because a restore opens a whole desk in one burst.
function jawnosWorkspaceRosterSync() {
	if (typeof jawnosShellLayout != 'function') { return; }
	clearTimeout(jawnosWorkspaceRosterTimer);
	jawnosWorkspaceRosterTimer = setTimeout(jawnosWorkspaceRosterPush, 900);
}

// Only the host writes a desk's roster. An unclaimed desk is taken by the first
// machine that has windows on it; an empty unclaimed desk is left for whoever
// opens something there first.
function jawnosWorkspaceRosterPush() {
	var layout = jawnosShellLayout();
	var sig = jawnosWorkspaceSignatorial();
	var name = (typeof jawnosShellLocalHost == 'function') ? jawnosShellLocalHost().name : '';
	$.each(layout.workspaces || [], function (i, ws) {
		if (!ws || !ws.id || ws.kind == 'peer') { return; }
		if (ws.host && ws.host != sig) { return; }
		var roster = jawnosWorkspaceRoster(ws.id);
		if (!ws.host && !roster.length) { return; }
		if (!ws.host) { ws.host = sig; ws.host_name = name; }
		ws.windows = roster;
		ws.order = i;
		var json = JSON.stringify(ws);
		if (jawnosWorkspaceRosterSent[ws.id] === json) { return; }
		jawnosWorkspaceRosterSent[ws.id] = json;
		try { jawnosShell.desk_sent = jawnosShell.desk_sent || {}; jawnosShell.desk_sent[ws.id] = json; } catch (e) { }
		jawnosWorkspaceDeskPush(ws, false);
	});
}

// Does this machine hold saved windows for a desk? The stored record is the
// test, not the painted window: a restore still arriving must not be doubled.
function jawnosWorkspaceDeskStored(id) {
	// A ticket restore is still fetching the tab's saved windows: that is not "no
	// saved windows", and adopting now would open a second copy of each.
	if (typeof jawnosWorkspaceRestorePending != 'undefined' && jawnosWorkspaceRestorePending) { return true; }
	try {
		var all = JSON.parse(sessionStorage.getItem('window_storage') || '{}') || {};
		var found = false;
		$.each(all, function (k, v) {
			if (v && v.type == 'window' && (v.workspace || '') == id) { found = true; }
		});
		return found;
	} catch (e) { return false; }
}

function jawnosWorkspaceDeskHasWindows(id) {
	var found = false;
	$('.wind').each(function () { if (($(this).attr('workspace') || '') == id) { found = true; } });
	return found;
}

// Take a desk over: claim it for this machine and open the roster's windows
// here. Used when the host has left and when this machine lost its own session
// but still owns the desk.
function jawnosWorkspaceDeskAdopt(ws) {
	if (!ws || !ws.id || ws.kind == 'peer') { return; }
	var sig = jawnosWorkspaceSignatorial();
	var name = (typeof jawnosShellLocalHost == 'function') ? jawnosShellLocalHost().name : '';
	var previous_host = ws.host || '';
	var parsed = {};
	var at = Date.now();
	$.each(ws.windows || [], function (i, w) {
		if (!w || !w.app) { return; }
		var key = w.app + '|' + (w.terminal_id || w.window_id || '');
		parsed[key] = {
			type: 'window',
			app: w.app,
			visible: (w.visible == 'no') ? 'no' : 'yes',
			workspace: ws.id,
			ws_visible: (w.visible == 'no') ? 'no' : 'yes',
			terminal_id: w.terminal_id || '',
			window_id: w.window_id || '',
			timestamp: at + i,
			zindex: 100 + i
		};
	});
	// Claim a copy, not the live desk: until the server accepts it, this machine
	// still has no host here, so a failed claim cannot push an empty roster over
	// the desk's real one.
	var claim = $.extend(true, {}, ws, { host: sig, host_name: name });
	var open = function () {
		if (typeof windowRetriever == 'function' && Object.keys(parsed).length) {
			windowRetriever(JSON.stringify(parsed));
		}
	};
	var req = jawnosWorkspaceDeskPush(claim, false, previous_host);
	// Open only after the server accepted the claim. A machine that loses the
	// race mirrors the desk that won instead of running a second copy.
	if (req && req.done) {
		req.done(function (r) {
			if (!r || r.conflict || r.ok === 0 || r.ok === false) {
				ws.host = (r && r.host) ? r.host : previous_host;
				if (typeof jawnosWorkspaceHouseRefresh == 'function') { jawnosWorkspaceHouseRefresh(); }
				return;
			}
			ws.host = sig;
			ws.host_name = name;
			jawnosWorkspaceRosterSent[ws.id] = JSON.stringify(ws);
			open();
		});
	}
	else {
		ws.host = sig;
		ws.host_name = name;
		open();
	}
}

// A desk was switched to. Mirror a remote host; take over a desk whose host
// has gone; leave a desk this machine already runs alone.
function jawnosWorkspaceDeskEnter(ws) {
	if (!ws || !ws.id) { return; }
	if (jawnosWorkspaceDeskRemote(ws)) {
		jawnosWorkspaceHouseRefresh();
		return;
	}
	if (!(ws.windows && ws.windows.length)) { return; }
	if (jawnosWorkspaceDeskStored(ws.id) || jawnosWorkspaceDeskHasWindows(ws.id)) { return; }
	jawnosWorkspaceDeskAdopt(ws);
}

// Recover a desk this machine hosts but has no saved windows for: a new
// browser, a cleared session, or a restore that never completed.
function jawnosWorkspaceHostResume() {
	var layout = jawnosShellLayout();
	var sig = jawnosWorkspaceSignatorial();
	$.each(layout.workspaces || [], function (i, ws) {
		if (!ws || !ws.id || ws.kind == 'peer') { return; }
		if ((ws.host || '') != sig) { return; }
		if (!(ws.windows && ws.windows.length)) { return; }
		if (jawnosWorkspaceDeskStored(ws.id) || jawnosWorkspaceDeskHasWindows(ws.id)) { return; }
		jawnosWorkspaceDeskAdopt(ws);
	});
}

// The house row again, for desks another machine hosts. Our own desks are the
// live ones here and are never overwritten from the row; a desk added elsewhere
// joins the local switcher, and its windows come from its host.
function jawnosWorkspaceHouseRefresh() {
	$.getJSON('/manager/shell/workspace_house', function (r) {
		var house = r && r.house;
		if (!house || !Array.isArray(house.workspaces)) { return; }
		var layout = jawnosShellLayout();
		var sig = jawnosWorkspaceSignatorial();
		var known = {};
		var changed = false;
		// A removed desk is a tombstone in the house. Drop it here too, unless it
		// is the page's own primary pair (which cannot be removed).
		var removed = $.isArray(house.removed) ? house.removed : [];
		if (removed.length) {
			var gone = {};
			$.each(removed, function (i, id) { gone[String(id)] = 1; });
			var kept = [];
			$.each(layout.workspaces || [], function (i, ws) {
				if (!ws || !ws.id) { return; }
				var primary = $.grep(ws.bars || [], function (b) { return b && b.primary; }).length > 0;
				if (gone[String(ws.id)] && !primary) { changed = true; return; }
				kept.push(ws);
			});
			if (kept.length) { layout.workspaces = kept; }
			if (layout.workspaces.length && !$.grep(layout.workspaces, function (ws) { return ws.id == layout.active; }).length) {
				layout.active = layout.workspaces[0].id;
			}
		}
		$.each(layout.workspaces || [], function (i, ws) { if (ws && ws.id) { known[ws.id] = ws; } });
		$.each(house.workspaces, function (i, fresh) {
			if (!fresh || !fresh.id) { return; }
			var have = known[fresh.id];
			if (!have) {
				// A desk another machine added while this page was open.
				layout.workspaces.push(fresh);
				changed = true;
				return;
			}
			if ((have.host || '') && have.host == sig) {
				// The house now names another machine. If that host is back (or took
				// the desk elsewhere), stop running our copies and mirror it, so two
				// machines cannot alternate ownership and both keep live windows.
				if (fresh.host && fresh.host != sig && jawnosWorkspaceHostOnline(fresh.host)) {
					have.host = fresh.host;
					have.host_name = fresh.host_name || '';
					have.windows = fresh.windows || [];
					changed = true;
					$('.wind').each(function () {
						var win = $(this);
						if ((win.attr('workspace') || '') != have.id) { return; }
						var wid = win.attr('id') || '';
						if (wid.indexOf('window_') === 0 && typeof closeWindow == 'function') { closeWindow(wid.slice('window_'.length)); }
					});
				}
				return;
			}
			if (JSON.stringify(have.windows || []) !== JSON.stringify(fresh.windows || [])) {
				have.windows = fresh.windows || [];
				changed = true;
			}
			if ((fresh.host || '') != (have.host || '') || (fresh.host_name || '') != (have.host_name || '')) {
				have.host = fresh.host || '';
				have.host_name = fresh.host_name || '';
				changed = true;
			}
		});
		if (!changed) { return; }
		if (typeof jawnosShellSave == 'function') { jawnosShellSave(); }
		// A dropped desk may have been the one in front: give the new front desk
		// its hidden windows back before the bars are laid out.
		if (typeof jawnosWorkspaceApplyWindows == 'function') { jawnosWorkspaceApplyWindows(); }
		if (typeof jawnosShellApply == 'function') { jawnosShellApply(); }
		if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
		if (typeof jawnosWorkspaceWidgetSync == 'function') { jawnosWorkspaceWidgetSync(); }
	});
}

// The active desk's roster when another machine hosts it. Kept for the desk's
// live share; the taskbar no longer paints these as tiles (see the switcher's
// Remote windows pool).
function jawnosWorkspaceRemoteRoster() {
	var active = (typeof jawnosShellActiveWorkspace == 'function') ? jawnosShellActiveWorkspace() : null;
	if (!active || !jawnosWorkspaceDeskRemote(active)) { return null; }
	return { desk: active, host: jawnosWorkspaceMachine(active.host || ''), windows: active.windows || [] };
}

// Every desk another machine hosts, with its roster, for the switcher's
// "Remote windows" pool. Nothing here is drawn on the bar, so a desk the Table
// claimed on its own never pushes its windows onto every machine.
function jawnosWorkspaceRemotePool() {
	var layout = jawnosShellLayout();
	var sig = jawnosWorkspaceSignatorial();
	var pool = [];
	$.each(layout.workspaces || [], function (i, ws) {
		if (!ws || !ws.id || ws.kind == 'peer') { return; }
		var host = ws.host || '';
		if (!host || host == sig) { return; }
		var machine = jawnosWorkspaceMachine(host);
		if (!(ws.windows && ws.windows.length) && !machine) { return; }
		pool.push({
			desk: ws,
			host: machine,
			host_name: ws.host_name || (machine && machine.hostname) || '',
			online: jawnosWorkspaceHostOnline(host)
		});
	});
	return pool;
}

// ---- the switcher widget ---------------------------------------------------

function jawnosWorkspaceWidgetSync() {
	var widget = $('#taskbar_workspaces');
	if (!widget.length) { return; }
	var layout = jawnosShellLayout();
	var active = jawnosShellActiveWorkspace();
	var at = 0;
	$.each(layout.workspaces, function (i, ws) { if (ws.id == active.id) { at = i; } });
	var glyph = widget.find('.taskbar_workspaces_glyph').empty();
	$.each(layout.workspaces.slice(0, jawnosShellMaxWorkspaces), function (i, ws) {
		var dot = $('<i></i>');
		if (i == at) { dot.addClass('on'); }
		if (ws.kind == 'peer') { dot.addClass('peer'); }
		else if (ws.kind == 'room') { dot.addClass('room'); }
		glyph.append(dot);
	});
	var name = (active && active.name) ? active.name : jawnosT('Workspace');
	widget.attr('state', layout.workspaces.length > 1 ? 'multi' : 'single');
	widget.attr('title', jawnosT('Workspaces') + ' — ' + name + ' (' + (at + 1) + '/' + layout.workspaces.length + ')');
	widget.find('.taskbar_workspaces_text').text(name);
	widget.removeAttr('hidden').show();
}

// ---- saved rooms and peer machines -----------------------------------------
// The console's named rooms and the house's other machines are the two sources a
// desk can be made from. Both are read once per page and cached; a desk is made
// on demand, and a second press on the same source returns to its desk.
var jawnosWorkspaceSources = { rooms: null, machines: null, loading: false, at: 0 };

function jawnosWorkspaceSourcesLoad() {
	if (jawnosWorkspaceSources.loading) { return; }
	jawnosWorkspaceSources.loading = true;
	jawnosWorkspaceSources.at = Date.now();
	var pending = 2;
	var done = function () {
		if (--pending > 0) { return; }
		jawnosWorkspaceSources.loading = false;
		// The panel may have been rebuilt while the reads were out; rebuild the
		// one on the page rather than the detached copy this call started with.
		jawnosWorkspaceWidgetPanelRebuild();
		// The host's identity is now known: repaint so a remote desk's tiles carry
		// the machine they open, and a stale liveness reading is replaced.
		if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
	};
	$.getJSON('/manager/shell/rooms', function (response) {
		jawnosWorkspaceSources.rooms = (response && response.rooms) || [];
	}).fail(function () { jawnosWorkspaceSources.rooms = []; }).always(done);
	$.getJSON('/manager/shell/machines', function (response) {
		jawnosWorkspaceSources.machines = (response && response.machines) || [];
	}).fail(function () {
		// Unknown liveness must not read as "every host is gone": HostOnline
		// treats a null list as "the host is still there", so a failed read
		// cannot make every remote desk adoptable.
		jawnosWorkspaceSources.machines = null;
	}).always(done);
}

// A room becomes a desk once; a press on the same room again returns to it.
function jawnosWorkspaceRoomDesk(room) {
	if (!room || !room.name) { return; }
	var layout = jawnosShellLayout();
	var found = null;
	$.each(layout.workspaces, function (i, ws) {
		if (ws.kind == 'room' && ws.room && ws.room.name == room.name) { found = ws; }
	});
	if (found) { jawnosShellWorkspaceSet(found.id); return; }
	if (layout.workspaces.length >= jawnosShellMaxWorkspaces) { return; }
	var ws = jawnosShellWorkspaceAdd('room', {
		name: room.name,
		room: { name: room.name, timestamp: room.timestamp }
	});
	if (ws) { jawnosWorkspaceRoomEnter(ws); }
}

// The console's own recall call, with the room's window set handed to the
// retriever. The windows are stamped with this desk so they come back here.
function jawnosWorkspaceRoomEnter(ws) {
	if (!ws || !ws.room || !ws.room.timestamp) { return; }
	$.ajax({
		url: '/manager/past_life_recall',
		type: 'GET',
		data: { direction: 'load', timestamp: ws.room.timestamp },
		success: function (response) {
			var json = response && response.json_windows;
			if (!json) { return; }
			var parsed = {};
			try { parsed = JSON.parse(json) || {}; } catch (e) { parsed = {}; }
			$.each(parsed, function (k, v) {
				if (!v || v.type != 'window') { return; }
				v.workspace = ws.id;
				// A legacy main-desk pile is lifted to this desk's own pile.
				if (v.stack === undefined || v.stack === null || v.stack === ''
					|| String(v.stack) == windowTiledDefaultStack) {
					v.stack = jawnosWorkspaceStackDefault(ws.id);
				}
			});
			if (typeof windowRetriever == 'function') { windowRetriever(JSON.stringify(parsed)); }
			if (typeof portfolioMaker == 'function' && response.portfolio) { portfolioMaker(response.portfolio); }
			// The console's room recall also carries the view to the moment the
			// room was saved; this desk keeps that reading too.
			if (typeof quality_inventory == 'function') {
				var zone = quality_inventory(ws.room.timestamp);
				if (zone) {
					sessionStorage.setItem('time_machine', zone);
					if ($('#time_machine').length) { $('#time_machine').val(zone); }
				}
			}
			setTimeout(function () {
				if (typeof jawnosWorkspaceApplyWindows == 'function') { jawnosWorkspaceApplyWindows(); }
			}, 0);
		}
	});
}

// A machine becomes a desk whose live Manager is opened in its own window; the
// local desk stays empty and is the way back.
function jawnosWorkspaceMachineDesk(machine) {
	if (!machine || (!machine.uuid && !machine.manager)) { return; }
	var layout = jawnosShellLayout();
	var found = null;
	$.each(layout.workspaces, function (i, ws) {
		if (ws.kind != 'peer' || !ws.peer) { return; }
		if (machine.uuid && ws.peer.uuid == machine.uuid) { found = ws; }
		else if (!found && machine.manager && ws.peer.manager == machine.manager) { found = ws; }
	});
	if (found) {
		// WorkspaceSet opens the peer's Manager for a peer desk.
		jawnosShellWorkspaceSet(found.id);
		return;
	}
	if (layout.workspaces.length >= jawnosShellMaxWorkspaces) { return; }
	var ws = jawnosShellWorkspaceAdd('peer', {
		name: machine.hostname || machine.device || machine.uuid || machine.manager,
		peer: { uuid: machine.uuid || '', manager: machine.manager || '', hostname: machine.hostname || '' }
	});
	if (!ws) { return; }
	if (typeof jawnosRemoteManagerOpen == 'function') {
		jawnosRemoteManagerOpen(machine.uuid || '', machine.manager || '');
	}
}

function jawnosWorkspaceWidgetPanelBuild(panel) {
	if (!panel || !panel.length) { return; }
	panel.empty();
	var layout = jawnosShellLayout();
	var active = jawnosShellActiveWorkspace();
	var section = $('<div class="taskbar_panel_section"></div>');
	section.append($('<h4></h4>').text(jawnosT('Workspaces')));
	$.each(layout.workspaces, function (i, ws) {
		var row = $('<button type="button" class="taskbar_panel_row taskbar_panel_workspace"></button>')
			.attr('data-workspace', ws.id)
			.attr('aria-pressed', ws.id == active.id ? 'true' : 'false');
		if (ws.id == active.id) { row.addClass('taskbar_panel_active'); }
		row.append($('<span class="taskbar_panel_label"></span>').text(ws.name || jawnosT('Workspace')));
		if (ws.kind == 'peer') { row.append($('<span class="taskbar_panel_badge"></span>').text(jawnosT('Remote'))); }
		else if (ws.kind == 'room') { row.append($('<span class="taskbar_panel_badge"></span>').text(jawnosT('Saved'))); }
		// A desk another machine runs is shown with the machine that hosts it.
		else if (jawnosWorkspaceDeskRemote(ws)) {
			var host_name = jawnosWorkspaceDeskHostName(ws);
			if (host_name) { row.append($('<span class="taskbar_panel_badge"></span>').text(host_name)); }
		}
		section.append(row);
	});
	if (layout.workspaces.length < jawnosShellMaxWorkspaces) {
		section.append($('<button type="button" class="taskbar_panel_open" data-workspace-add="1"></button>').text(jawnosT('Add workspace')));
	}
	else {
		section.append($('<p class="taskbar_panel_note"></p>').text(jawnosT('Seven workspaces is the most')));
	}
	if (layout.workspaces.length > 1 && active.id != layout.workspaces[0].id
		&& (typeof jawnosWorkspaceDeskMine != 'function' || jawnosWorkspaceDeskMine(active))) {
		section.append($('<button type="button" class="taskbar_panel_open" data-workspace-remove="1"></button>').text(jawnosT('Remove this workspace')));
	}
	panel.append(section);

	// Saved rooms from the console.
	var saved = $('<div class="taskbar_panel_section"></div>');
	saved.append($('<h4></h4>').text(jawnosT('Saved')));
	var rooms = jawnosWorkspaceSources.rooms;
	if (rooms === null) {
		saved.append($('<p class="taskbar_panel_empty"></p>').text(jawnosT('Loading…')));
	}
	else if (!rooms.length) {
		saved.append($('<p class="taskbar_panel_empty"></p>').text(jawnosT('No saved rooms')));
	}
	else {
		$.each(rooms, function (i, room) {
			var row = $('<button type="button" class="taskbar_panel_row taskbar_panel_workspace"></button>')
				.attr('data-room-index', i);
			row.append($('<span class="taskbar_panel_label"></span>').text(room.name));
			row.append($('<span class="taskbar_panel_value"></span>').text(room.windows || 0));
			saved.append(row);
		});
	}
	panel.append(saved);

	// The other machines in the house.
	var machines = $('<div class="taskbar_panel_section"></div>');
	machines.append($('<h4></h4>').text(jawnosT('Machines')));
	var peers = jawnosWorkspaceSources.machines;
	if (peers === null) {
		machines.append($('<p class="taskbar_panel_empty"></p>').text(jawnosT('Loading…')));
	}
	else if (!peers.length) {
		machines.append($('<p class="taskbar_panel_empty"></p>').text(jawnosT('No machines')));
	}
	else {
		$.each(peers, function (i, machine) {
			var row = $('<button type="button" class="taskbar_panel_row taskbar_panel_workspace"></button>')
				.attr('data-machine-index', i);
			row.append($('<span class="taskbar_panel_dot"></span>').attr('data-online', machine.online ? '1' : '0'));
			row.append($('<span class="taskbar_panel_label"></span>').text(machine.hostname || machine.device || machine.uuid || machine.manager));
			if (machine.device) {
				row.append($('<span class="taskbar_panel_badge"></span>').text(jawnosT(machine.device)));
			}
			machines.append(row);
		});
	}
	panel.append(machines);

	// Windows another machine has open: a pool the person can call on, not tiles
	// on every local bar. Nothing here interferes with the local desks until a
	// row is pressed.
	var remote_pool = (typeof jawnosWorkspaceRemotePool == 'function') ? jawnosWorkspaceRemotePool() : [];
	if (remote_pool.length) {
		var remote_section = $('<div class="taskbar_panel_section"></div>');
		remote_section.append($('<h4></h4>').text(jawnosT('Remote windows')));
		$.each(remote_pool, function (i, group) {
			var head = $('<div class="taskbar_panel_note"></div>').text(
				(group.host_name || jawnosT('Remote')) + ' - ' + ((group.desk && group.desk.name) || jawnosT('Workspace'))
			);
			if (!group.online) { head.append(' - ' + jawnosT('offline')); }
			remote_section.append(head);
			if (!group.online) { return; }
			$.each((group.desk && group.desk.windows) || [], function (j, w) {
				if (!w || !w.app) { return; }
				var row = $('<button type="button" class="taskbar_panel_row taskbar_panel_workspace"></button>')
					.attr('data-remote-index', i).attr('data-remote-window', j);
				if (w.icon) { row.append($('<img class="taskbar_panel_icon" alt="">').attr('src', w.icon)); }
				else { row.append($('<span class="taskbar_panel_dot"></span>').attr('data-online', '1')); }
				row.append($('<span class="taskbar_panel_label"></span>').text(w.title || w.app));
				row.append($('<span class="taskbar_panel_badge"></span>').text(w.app));
				remote_section.append(row);
			});
			remote_section.append($('<button type="button" class="taskbar_panel_open" data-remote-index="' + i + '" data-remote-open="1"></button>')
				.text(jawnosT('Open') + ' ' + (group.host_name || jawnosT('Remote'))));
		});
		panel.append(remote_section);
	}

	if (jawnosWorkspaceSources.rooms === null || jawnosWorkspaceSources.machines === null
		|| Date.now() - jawnosWorkspaceSources.at > 30000) {
		jawnosWorkspaceSourcesLoad();
	}
}

function jawnosWorkspaceWidgetPanelRebuild() {
	var panel = $('#taskbar_workspaces_panel');
	if (panel.length) { jawnosWorkspaceWidgetPanelBuild(panel); }
}

// Every bar carries a copy of the widget, and a copy has no id: the handler is
// bound by the widget's name so the switcher answers from any desk's bar.
$(document).on('click', '.taskbar_widget[widget="workspaces"]', function () {
	if (typeof jawnosTaskbarEditing == 'function' && jawnosTaskbarEditing()) { return; }
	if (typeof jawnosTaskbarPanelToggle != 'function') { return; }
	jawnosTaskbarPanelToggle('taskbar_workspaces_panel', $(this), jawnosWorkspaceWidgetPanelBuild);
});

$(document).on('click', '#taskbar_workspaces_panel [data-workspace]', function () {
	jawnosShellWorkspaceSet($(this).attr('data-workspace'));
	jawnosWorkspaceWidgetPanelRebuild();
});

$(document).on('click', '#taskbar_workspaces_panel [data-workspace-add]', function () {
	jawnosShellWorkspaceAdd();
	jawnosWorkspaceWidgetPanelRebuild();
});

$(document).on('click', '#taskbar_workspaces_panel [data-workspace-remove]', function () {
	var active = jawnosShellActiveWorkspace();
	if (active) { jawnosShellWorkspaceRemove(active.id); }
	jawnosWorkspaceWidgetPanelRebuild();
});

$(document).on('click', '#taskbar_workspaces_panel [data-room-index]', function () {
	var i = parseInt($(this).attr('data-room-index'), 10);
	var rooms = jawnosWorkspaceSources.rooms || [];
	if (rooms[i]) { jawnosWorkspaceRoomDesk(rooms[i]); }
	jawnosWorkspaceWidgetPanelRebuild();
});

$(document).on('click', '#taskbar_workspaces_panel [data-machine-index]', function () {
	var i = parseInt($(this).attr('data-machine-index'), 10);
	var machines = jawnosWorkspaceSources.machines || [];
	if (machines[i]) { jawnosWorkspaceMachineDesk(machines[i]); }
	jawnosWorkspaceWidgetPanelRebuild();
});

// A remote window row (or its desk's Open row) opens the window on its host.
// The row is drawn only for an online host; an offline one is a label.
$(document).on('click', '#taskbar_workspaces_panel [data-remote-index]', function () {
	var i = parseInt($(this).attr('data-remote-index'), 10);
	var pool = (typeof jawnosWorkspaceRemotePool == 'function') ? jawnosWorkspaceRemotePool() : [];
	var group = pool[i];
	if (!group || !group.online) { return; }
	var uuid = group.host ? (group.host.uuid || '') : '';
	var manager = group.host ? (group.host.manager || '') : '';
	if (!uuid && !manager) { return; }
	if ($(this).attr('data-remote-window') !== undefined) {
		var j = parseInt($(this).attr('data-remote-window'), 10);
		var w = (group.desk && group.desk.windows) ? group.desk.windows[j] : null;
		if (w && w.share_url && typeof jawnosRemoteManagerWindow == 'function') {
			jawnosRemoteManagerWindow(w.share_url, uuid, group.host_name, '', manager);
			return;
		}
	}
	if (typeof jawnosRemoteManagerOpen == 'function') { jawnosRemoteManagerOpen(uuid, manager); }
});

$(function () {
	if (typeof jawnosWorkspaceWidgetSync == 'function') { jawnosWorkspaceWidgetSync(); }
	// The host's liveness is the peer roster; load it even if the switcher panel
	// is never opened, because a desk switch asks it whether to mirror or adopt.
	if (typeof jawnosWorkspaceSourcesLoad == 'function') { jawnosWorkspaceSourcesLoad(); }
	// A host that lost its saved session recovers its desks' windows from the
	// roster once the page's own restore has had its moment.
	setTimeout(function () { if (typeof jawnosWorkspaceHostResume == 'function') { jawnosWorkspaceHostResume(); } }, 2500);
	// A guest keeps its view of the host's desks current, and picks up a desk
	// another machine added while this page was open.
	setInterval(function () {
		if (document.hidden) { return; }
		if (typeof jawnosWorkspaceHouseRefresh == 'function') { jawnosWorkspaceHouseRefresh(); }
	}, 15000);
	// Host liveness goes stale as machines come and go; re-read the peer roster so
	// a desk switch does not mirror a host that has left or adopt one still here.
	setInterval(function () {
		if (document.hidden) { return; }
		if (typeof jawnosWorkspaceSourcesLoad == 'function') { jawnosWorkspaceSourcesLoad(); }
	}, 30000);
});

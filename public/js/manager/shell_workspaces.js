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
	// A guest copy of another machine's window: shown here, but never written
	// into this machine's own roster or saved windows (see jawnosWorkspaceDeskMirror).
	if (stored.guest) { win.attr('data-ws-guest', 'yes'); }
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
	if (v && v.guest) { win.attr('data-ws-guest', 'yes'); }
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
var jawnosWorkspaceRosterSentAt = {};
// A live page re-states an unchanged roster this often, so a machine that is
// still open never ages into a stale roster.
var jawnosWorkspaceRosterRefreshMs = 5 * 60 * 1000;
// How long a cached roster is trusted. Past it the row is shown stale, not
// dropped: a page still shows the last it knew, best effort.
var jawnosWorkspaceRosterTTL = 15 * 60 * 1000;
// A roster not reported within the TTL is stale: its machine may be asleep or
// its page gone, so its windows are not counted as open. The Remote tab still
// shows the row, marked stale.
function jawnosWorkspaceRosterStale(roster) {
	var at = Number(roster && roster.updated) || 0;
	return !!(at > 0 && (Date.now() - at) > jawnosWorkspaceRosterTTL);
}
// When the stale cache last asked for a background house read, so an offline
// machine does not trigger one on every panel build.
var jawnosWorkspaceStaleRefreshAt = 0;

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

// The sub-screen an app window is on, for viewers that only care about one
// view (the claim board listens on Intelligence -> Agents). An app marks its
// current view with data-workspace-section on its root or a descendant, or
// exposes jawnosWindowSection(app, win) when it needs code to decide.
function jawnosWorkspaceWindowSection(win, app) {
	var section = String(win.attr('data-workspace-section') || '');
	if (!section) {
		var marked = win.find('[data-workspace-section]').first();
		if (marked.length) { section = String(marked.attr('data-workspace-section') || ''); }
	}
	if (!section && typeof window.jawnosWindowSection === 'function') {
		try { section = String(window.jawnosWindowSection(app, win) || ''); } catch (e) { section = ''; }
	}
	return section.slice(0, 40);
}

// What is open on a desk, as the host can name it without its screen.
// The roster is house-wide, so a private app is never written into it: the same
// rule the preview store uses, checked here before a title, icon or id is read.
function jawnosWorkspaceRoster(deskId) {
	var list = [];
	var body = (typeof document != 'undefined') ? document.body : null;
	var body_private = !!(body && body.getAttribute
		&& (body.getAttribute('data-private-mode') === 'yes' || body.getAttribute('data-private-place') === 'yes'));
	$('.wind').each(function () {
		var win = $(this);
		// The primary desk is the window's own, even when it is shown on others.
		if ((win.attr('workspace') || '') != deskId) { return; }
		// A private place or mode, the window's own private flag, or a media
		// app's fingerprint unlock (a generic attribute, never an app name): the
		// roster must not leak any of it to another machine.
		if (body_private || win.attr('data-private') === 'yes'
			|| win.attr('data-private-mode') === 'yes') { return; }
		// A guest copy of another machine's window is not this machine's work
		// on the desk: writing it into our roster would claim the host's
		// windows as our own and serve them back to the house as ours.
		if (win.attr('data-ws-guest') === 'yes') { return; }
		var unlocked = false;
		win.find('[unlock]').each(function () {
			if (String($(this).attr('unlock') || '').length) { unlocked = true; return false; }
		});
		if (unlocked) { return; }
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
			size: (win.attr('view') == 'max' || win.find('.restore_button').is(':visible')) ? 'max' : 'normal',
			activity: win.attr('data-activity') || '',
			section: jawnosWorkspaceWindowSection(win, app)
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

// Give a desk a new host - this machine (`host` = its signatorial) or nobody
// (`host` = ''). The windows are the rosters' business, so the desk copy sent
// carries neither the legacy roster nor the per-machine list.
function jawnosWorkspaceDeskRehost(ws, host, name) {
	if (!ws || !ws.id) { return null; }
	ws.host = host || '';
	ws.host_name = name || '';
	var desk = $.extend(true, {}, ws);
	delete desk.windows;
	delete desk.rosters;
	var req = jawnosWorkspaceDeskPush(desk, false);
	try {
		jawnosShell.desk_sent = jawnosShell.desk_sent || {};
		jawnosShell.desk_sent[ws.id] = JSON.stringify(desk);
	} catch (e) { }
	return req;
}

// A window opened, closed or moved: the desk's roster is stale. Debounced,
// because a restore opens a whole desk in one burst.
function jawnosWorkspaceRosterSync() {
	if (typeof jawnosShellLayout != 'function') { return; }
	clearTimeout(jawnosWorkspaceRosterTimer);
	jawnosWorkspaceRosterTimer = setTimeout(jawnosWorkspaceRosterPush, 900);
}

// Every machine writes its own roster for every desk, whether or not it hosts
// that desk. A desk write never carries the roster: the rosters are the
// machines' own rows, and a machine that merely changes a bar layout must not
// erase them.
function jawnosWorkspaceRosterPush() {
	var layout = jawnosShellLayout();
	var sig = jawnosWorkspaceSignatorial();
	var name = (typeof jawnosShellLocalHost == 'function') ? jawnosShellLocalHost().name : '';
	$.each(layout.workspaces || [], function (i, ws) {
		if (!ws || !ws.id || ws.kind == 'peer') { return; }
		var desk_id = ws.id;
		var windows = JSON.stringify(jawnosWorkspaceRoster(desk_id));
		var key = windows + '|' + name;
		var now = Date.now();
		if (jawnosWorkspaceRosterSent[desk_id] === key
			&& jawnosWorkspaceRosterSentAt[desk_id]
			&& (now - jawnosWorkspaceRosterSentAt[desk_id]) < jawnosWorkspaceRosterRefreshMs) { return; }
		jawnosWorkspaceRosterSent[desk_id] = key;
		jawnosWorkspaceRosterSentAt[desk_id] = now;
		$.post('/manager/shell/workspace_roster', {
			desk: desk_id,
			signatorial: sig,
			host_name: name,
			windows: windows
		}).fail(function () {
			// The next roster change retries; a lost write is not a claim.
			delete jawnosWorkspaceRosterSent[desk_id];
			delete jawnosWorkspaceRosterSentAt[desk_id];
		});
	});
}

// Every window in this tab is gone (the bird, a reset): write the empty roster
// for every desk and clear this machine's rosters in memory at once, so the
// switcher and the Guide stop reporting windows the page no longer has. A
// stale roster would otherwise reopen the window on the next desk change or
// house refresh.
function jawnosWorkspaceRosterClear() {
	var layout = (typeof jawnosShellLayout == 'function') ? jawnosShellLayout() : null;
	var sig = (typeof jawnosWorkspaceSignatorial == 'function') ? jawnosWorkspaceSignatorial() : '';
	var name = (typeof jawnosShellLocalHost == 'function') ? jawnosShellLocalHost().name : '';
	if (layout && sig) {
		$.each(layout.workspaces || [], function (i, ws) {
			if (!ws || !ws.id || ws.kind == 'peer') { return; }
			if (typeof jawnosWorkspaceRosterPushReceived == 'function') {
				jawnosWorkspaceRosterPushReceived({ desk: ws.id, signatorial: sig, name: name, windows: [] });
			}
		});
	}
	if (typeof jawnosWorkspaceRosterPush == 'function') { jawnosWorkspaceRosterPush(); }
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

// This machine's own roster for a desk: its entry in the desk's per-machine
// rosters, or the desk's legacy windows when this machine is the host. Every
// machine owns its first desk and keeps its own windows on every desk besides,
// so a reload rebuilds from these rows rather than from whichever machine
// happens to host a desk.
function jawnosWorkspaceOwnRosterWindows(ws) {
	if (!ws || !ws.id) { return []; }
	var sig = jawnosWorkspaceSignatorial();
	var found = null;
	$.each(ws.rosters || [], function (i, r) {
		if (r && sig && String(r.signatorial || '') == sig) {
			found = jawnosWorkspaceRosterStale(r) ? [] : (r.windows || []);
		}
	});
	if (found) { return found; }
	if ((ws.host || '') == sig) { return $.isArray(ws.windows) ? ws.windows : []; }
	return [];
}

// The host's roster for a desk, for mirroring it here while the host runs it.
function jawnosWorkspaceHostRosterWindows(ws) {
	if (!ws || !ws.id) { return []; }
	var host = ws.host || '';
	var found = null;
	$.each(ws.rosters || [], function (i, r) {
		if (r && host && String(r.signatorial || '') == host) {
			found = jawnosWorkspaceRosterStale(r) ? [] : (r.windows || []);
		}
	});
	if (found !== null) { return found; }
	return $.isArray(ws.windows) ? ws.windows : [];
}

// Open a roster's windows on a desk here, as saved records the retriever
// understands. `guest` copies name another machine's windows: they are shown
// on this desk in addition to our own, never saved or rostered as ours.
function jawnosWorkspaceDeskOpenWindows(ws, list, guest) {
	if (!ws || !ws.id || typeof windowRetriever != 'function') { return; }
	var parsed = {};
	var at = Date.now();
	$.each(list || [], function (i, w) {
		if (!w || !w.app) { return; }
		var key = w.app + '|' + (w.terminal_id || w.window_id || '') + '|' + ws.id;
		parsed[key] = {
			type: 'window',
			app: w.app,
			visible: (w.visible == 'no') ? 'no' : 'yes',
			workspace: ws.id,
			ws_visible: (w.visible == 'no') ? 'no' : 'yes',
			terminal_id: w.terminal_id || '',
			window_id: w.window_id || '',
			guest: guest ? 1 : 0,
			timestamp: at + i,
			zindex: 100 + i
		};
	});
	if (Object.keys(parsed).length) {
		windowRetriever(JSON.stringify(parsed));
		// A guest copy is another machine's window shown here, not a player
		// started on this screen: keep its audio and video paused.
		if (guest) {
			setTimeout(function () {
				$('.wind[data-ws-guest="yes"]').filter(function () {
					return String($(this).attr('workspace') || '') == String(ws.id);
				}).find('audio, video').each(function () {
					try { this.autoplay = false; this.pause(); } catch (e) { }
				});
			}, 600);
		}
	}
}

// A saved-window set built from this machine's own rosters on every desk, for
// a reload that lost the tab's saved windows (a new tab, a cleared session, a
// version change). The desk in front when the page loads is the one the person
// was on; the retriever hides the other desks' windows, and parking closes
// them, so only that desk is live.
function jawnosWorkspaceRosterStorage() {
	if (typeof jawnosShellLayout != 'function') { return null; }
	var layout = jawnosShellLayout();
	var parsed = {};
	var at = Date.now();
	var n = 0;
	$.each(layout.workspaces || [], function (i, ws) {
		if (!ws || !ws.id || ws.kind == 'peer') { return; }
		$.each(jawnosWorkspaceOwnRosterWindows(ws), function (j, w) {
			if (!w || !w.app) { return; }
			var key = w.app + '|' + (w.terminal_id || w.window_id || '') + '|' + ws.id;
			parsed[key] = {
				type: 'window',
				app: w.app,
				visible: (w.visible == 'no') ? 'no' : 'yes',
				workspace: ws.id,
				ws_visible: (w.visible == 'no') ? 'no' : 'yes',
				terminal_id: w.terminal_id || '',
				window_id: w.window_id || '',
				timestamp: at + n,
				zindex: 100 + n
			};
			n++;
		});
	});
	return Object.keys(parsed).length ? parsed : null;
}

// Rebuild this machine's windows from its own rosters when the tab has none.
function jawnosWorkspaceOwnRosterRetriever() {
	if (typeof windowRetriever != 'function') { return false; }
	try { if (sessionStorage.getItem('window_storage')) { return false; } } catch (e) { return false; }
	if ($('.wind').length) { return false; }
	var parsed = jawnosWorkspaceRosterStorage();
	if (!parsed) { return false; }
	var json = JSON.stringify(parsed);
	try { sessionStorage.setItem('window_storage', json); } catch (e) { }
	windowRetriever(json);
	return true;
}

// Bring a parked desk back: its saved records are still in storage, marked
// parked while the desk was away. Unmark and reopen just that desk's set.
function jawnosWorkspaceDeskRestoreStored(ws) {
	if (!ws || !ws.id || typeof windowRetriever != 'function') { return false; }
	var parsed = {};
	try {
		var all = JSON.parse(sessionStorage.getItem('window_storage') || '{}') || {};
		$.each(all, function (k, v) {
			if (!v || v.type != 'window' || (v.workspace || '') != ws.id) { return; }
			var copy = $.extend(true, {}, v);
			delete copy.parked;
			parsed[k] = copy;
		});
	} catch (e) { return false; }
	if (!Object.keys(parsed).length) { return false; }
	windowRetriever(JSON.stringify(parsed));
	return true;
}

// Mirror a remote-hosted desk here: open the host's roster windows as guest
// copies on the desk, in addition to our own desks, without claiming the
// desk. Our own windows on other desks stay parked, not destroyed. Only the
// explicit Mirror windows here press calls this: entering a desk or reloading
// a page never opens another machine's windows by itself.
function jawnosWorkspaceDeskMirror(ws) {
	if (!ws || !ws.id || ws.kind == 'peer') { return; }
	if (jawnosWorkspaceDeskHasWindows(ws.id)) { return; }
	jawnosWorkspaceDeskOpenWindows(ws, jawnosWorkspaceHostRosterWindows(ws), true);
}

// Close the guest copies another machine's desk was mirrored as on this one.
function jawnosWorkspaceDeskMirrorClose(ws) {
	if (!ws || !ws.id || typeof closeWindow != 'function') { return 0; }
	var closed = 0;
	$('.wind[data-ws-guest="yes"]').each(function () {
		if (String($(this).attr('workspace') || '') != String(ws.id)) { return; }
		var timestamp = $(this).attr('timestamp');
		if (timestamp) { closeWindow(timestamp); closed++; }
	});
	if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
	return closed;
}

// Park the windows of the desks that are not in front: save them, mark their
// records parked, and close them, so a desk nobody is looking at costs no
// timers, polls or media while it waits. A window playing media keeps
// running (the music desk is the point of a hidden desk), and a private
// window is left to its own lock. Returning to a desk reopens its records
// (jawnosWorkspaceDeskRestoreStored) or its roster.
function jawnosWorkspaceParkAway() {
	if (typeof closeWindow != 'function' || typeof windowSaver != 'function') { return; }
	var away = [];
	$('.wind').each(function () {
		var win = $(this);
		if (!win.hasClass('jawnos_ws_away')) { return; }
		if (win.attr('data-private') === 'yes' || win.attr('data-private-mode') === 'yes') { return; }
		var guest = win.attr('data-ws-guest') === 'yes';
		var playing = false;
		// A guest copy is another machine's window, not this desk's work: it parks
		// even when its player was trying to run.
		if (!guest) {
			win.find('audio, video').each(function () {
				if (!this.paused && !this.ended) { playing = true; }
			});
		}
		if (playing) { return; }
		away.push({
			app: win.attr('app') || '',
			instance: win.attr('data-terminal-id') || win.attr('data-window-id') || '',
			desk: win.attr('workspace') || '',
			timestamp: win.attr('timestamp') || ''
		});
	});
	if (!away.length) { return; }
	if (typeof jawnosWorkspaceRosterPush == 'function') { jawnosWorkspaceRosterPush(); }
	windowSaver();
	try {
		var all = JSON.parse(sessionStorage.getItem('window_storage') || '{}') || {};
		$.each(all, function (k, v) {
			if (!v || v.type != 'window') { return; }
			var instance = v.terminal_id || v.window_id || '';
			$.each(away, function (i, a) {
				if ((v.app || String(k).split('|')[0]) == a.app
					&& (v.workspace || '') == a.desk && instance == a.instance) { v.parked = 1; }
			});
		});
		sessionStorage.setItem('window_storage', JSON.stringify(all));
	} catch (e) { }
	$.each(away, function (i, a) { if (a.timestamp) { closeWindow(a.timestamp); } });
}

// Take a desk over: claim it for this machine and open the roster's windows
// here. Used when the host has left and when this machine lost its own session
// but still owns the desk.
function jawnosWorkspaceDeskAdopt(ws) {
	if (!ws || !ws.id || ws.kind == 'peer') { return; }
	var sig = jawnosWorkspaceSignatorial();
	var name = (typeof jawnosShellLocalHost == 'function') ? jawnosShellLocalHost().name : '';
	var previous_host = ws.host || '';
	// Claim a copy, not the live desk: until the server accepts it, this machine
	// still has no host here, so a failed claim cannot push an empty roster over
	// the desk's real one.
	var claim = $.extend(true, {}, ws, { host: sig, host_name: name });
	var open = function () {
		jawnosWorkspaceDeskOpenWindows(ws, jawnosWorkspaceHostRosterWindows(ws), false);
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

// A desk was switched to. Another machine's hosted desk stays in the Remote
// pool until the person presses Mirror windows here; bring a parked own desk
// back from its saved records; take over a desk whose host has gone; leave a
// desk this machine already runs alone.
function jawnosWorkspaceDeskEnter(ws) {
	if (!ws || !ws.id) { return; }
	if (jawnosWorkspaceDeskRemote(ws)) {
		// Its windows are the host's: do not open them here by ourselves.
		jawnosWorkspaceHouseRefresh();
		return;
	}
	if (jawnosWorkspaceDeskHasWindows(ws.id)) { return; }
	if (jawnosWorkspaceDeskStored(ws.id)) {
		jawnosWorkspaceDeskRestoreStored(ws);
		return;
	}
	// No saved records survived (a desk parked by an older build, whose close
	// deleted them): this machine's own roster for the desk is still its set.
	var own = jawnosWorkspaceOwnRosterWindows(ws);
	if (own.length) {
		jawnosWorkspaceDeskOpenWindows(ws, own, false);
		return;
	}
	if (!(ws.windows && ws.windows.length)) { return; }
	jawnosWorkspaceDeskAdopt(ws);
}

// Recover this machine's own windows on every desk when the page has none: a
// new browser, a cleared session, or a restore that never completed. Our own
// roster rows are the source, whichever machine hosts the desk.
function jawnosWorkspaceHostResume() {
	var layout = jawnosShellLayout();
	$.each(layout.workspaces || [], function (i, ws) {
		if (!ws || !ws.id || ws.kind == 'peer') { return; }
		if (jawnosWorkspaceDeskHasWindows(ws.id)) { return; }
		if (jawnosWorkspaceDeskStored(ws.id)) { return; }
		var own = jawnosWorkspaceOwnRosterWindows(ws);
		if (own.length) { jawnosWorkspaceDeskOpenWindows(ws, own, false); }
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
				// The house now names another machine. Our own windows on the
				// desk are ours: each machine keeps its own roster there, and a
				// remote desk is in addition to our own, so another machine
				// claiming the desk never closes windows on this one. Mirror
				// the new host's roster as guest copies when the desk is entered.
				if (fresh.host && fresh.host != sig && jawnosWorkspaceHostOnline(fresh.host)) {
					have.host = fresh.host;
					have.host_name = fresh.host_name || '';
					have.windows = fresh.windows || [];
					if ($.isArray(fresh.rosters)) { have.rosters = fresh.rosters; }
					changed = true;
				}
				return;
			}
			if (JSON.stringify(have.windows || []) !== JSON.stringify(fresh.windows || [])) {
				have.windows = fresh.windows || [];
				changed = true;
			}
			// The per-machine rosters travel with the desk; keep the pool current
			// after a periodic read without touching the local layout itself.
			if ($.isArray(fresh.rosters) && JSON.stringify(have.rosters || []) !== JSON.stringify(fresh.rosters)) {
				have.rosters = fresh.rosters;
				changed = true;
			}
			if ((fresh.host || '') != (have.host || '') || (fresh.host_name || '') != (have.host_name || '')) {
				have.host = fresh.host || '';
				have.host_name = fresh.host_name || '';
				changed = true;
			}
		});
		jawnosWorkspaceRosterCacheMerge(house.workspaces);
		if (!changed) { return; }
		if (typeof jawnosShellSave == 'function') { jawnosShellSave(); }
		// A dropped desk may have been the one in front: give the new front desk
		// its hidden windows back before the bars are laid out.
		if (typeof jawnosWorkspaceApplyWindows == 'function') { jawnosWorkspaceApplyWindows(); }
		if (typeof jawnosShellApply == 'function') { jawnosShellApply(); }
		if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
		if (typeof jawnosWorkspaceWidgetSync == 'function') { jawnosWorkspaceWidgetSync(); }
		// A fresh read clears a stale cache hint in the panel that is already open.
		if ($('#taskbar_workspaces_panel').length && typeof jawnosWorkspaceWidgetPanelRebuild == 'function') {
			jawnosWorkspaceWidgetPanelRebuild();
		}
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

// ---- the local roster cache ------------------------------------------------
// Another machine's roster is kept in localStorage, keyed by its signatorial,
// so a page load shows what that machine last had open instead of waiting for
// its row to arrive. A fresh roster always wins; a cached one is marked stale
// or cached rather than pretending it is live. The cache is a convenience, so
// every read and write is best effort.
function jawnosWorkspaceRosterCacheRead() {
	try {
		var raw = localStorage.getItem('jawnos_workspace_rosters');
		var parsed = raw ? JSON.parse(raw) : null;
		return (parsed && typeof parsed == 'object') ? parsed : {};
	}
	catch (e) { return {}; }
}

function jawnosWorkspaceRosterCacheWrite(cache) {
	try { localStorage.setItem('jawnos_workspace_rosters', JSON.stringify(cache || {})); } catch (e) { }
}

// Fold the rosters a fresh house read carries into the cache, stamping each
// machine's `at`. The embedded house seeds it at load and every refresh merges.
function jawnosWorkspaceRosterCacheMerge(desks) {
	var cache = jawnosWorkspaceRosterCacheRead();
	var at = Date.now();
	var touched = false;
	$.each(desks || [], function (i, desk) {
		if (!desk || !desk.id || !$.isArray(desk.rosters)) { return; }
		$.each(desk.rosters, function (j, r) {
			if (!r || !r.signatorial) { return; }
			var sig = String(r.signatorial);
			var entry = cache[sig] || { name: '', at: 0, desks: {} };
			entry.name = r.name || entry.name || '';
			entry.at = at;
			entry.desks = entry.desks || {};
			entry.desks[String(desk.id)] = $.isArray(r.windows) ? r.windows : [];
			cache[sig] = entry;
			touched = true;
		});
	});
	if (touched) { jawnosWorkspaceRosterCacheWrite(cache); }
}

// One machine's roster for one desk, as a live push carried it.
function jawnosWorkspaceRosterCacheSet(sig, desk, name, windows) {
	sig = String(sig);
	desk = String(desk);
	var cache = jawnosWorkspaceRosterCacheRead();
	var entry = cache[sig] || { name: '', at: 0, desks: {} };
	entry.name = name || entry.name || '';
	entry.at = Date.now();
	entry.desks = entry.desks || {};
	entry.desks[desk] = $.isArray(windows) ? windows : [];
	cache[sig] = entry;
	jawnosWorkspaceRosterCacheWrite(cache);
}

// A machine dropped its roster for one desk (a tombstone push).
function jawnosWorkspaceRosterCacheDrop(sig, desk) {
	sig = String(sig);
	desk = String(desk);
	var cache = jawnosWorkspaceRosterCacheRead();
	if (!cache[sig]) { return; }
	if (cache[sig].desks) { delete cache[sig].desks[desk]; }
	if (!cache[sig].desks || !Object.keys(cache[sig].desks).length) { delete cache[sig]; }
	jawnosWorkspaceRosterCacheWrite(cache);
}

// Forget a machine entirely: every desk it had cached.
function jawnosWorkspaceRosterCacheForget(sig) {
	sig = String(sig);
	var cache = jawnosWorkspaceRosterCacheRead();
	if (!cache[sig]) { return; }
	delete cache[sig];
	jawnosWorkspaceRosterCacheWrite(cache);
}

// Drop one machine's roster for one desk from the desk in memory too, so the
// panel reflects the change before the next house read (best effort).
function jawnosWorkspaceRosterDeskDrop(sig, desk) {
	if (typeof jawnosShellLayout != 'function') { return; }
	var layout = jawnosShellLayout();
	$.each(layout.workspaces || [], function (i, ws) {
		if (!ws || String(ws.id) != String(desk) || !$.isArray(ws.rosters)) { return; }
		ws.rosters = $.grep(ws.rosters, function (r) {
			return !(r && String(r.signatorial) == String(sig));
		});
	});
}

// A live push from the server: a machine wrote or dropped its roster for a
// desk. Update the cache and the desk already in memory, then rebuild the
// switcher if it is on screen. The roster route's own sender broadcast it.
function jawnosWorkspaceRosterPushReceived(data) {
	if (!data || !data.signatorial || !data.desk) { return; }
	var sig = String(data.signatorial);
	var desk = String(data.desk);
	var windows = data.windows;
	if (typeof windows == 'string') {
		try { windows = JSON.parse(windows); } catch (e) { windows = []; }
	}
	if (!$.isArray(windows)) { windows = []; }
	if (data.removed) {
		jawnosWorkspaceRosterCacheDrop(sig, desk);
		jawnosWorkspaceRosterDeskDrop(sig, desk);
	}
	else {
		jawnosWorkspaceRosterCacheSet(sig, desk, data.name, windows);
		if (typeof jawnosShellLayout == 'function') {
			var layout = jawnosShellLayout();
			$.each(layout.workspaces || [], function (i, ws) {
				if (!ws || String(ws.id) != desk) { return; }
				var list = $.isArray(ws.rosters) ? ws.rosters : (ws.rosters = []);
				var at = -1;
				$.each(list, function (j, r) { if (r && String(r.signatorial) == sig) { at = j; } });
				if (at >= 0) { list[at].name = data.name || list[at].name || ''; list[at].windows = windows; }
				else { list.push({ signatorial: sig, name: data.name || '', windows: windows }); }
			});
		}
	}
	jawnosWorkspaceRosterScheduleRebuild();
}
window.jawnosWorkspaceRosterPushReceived = jawnosWorkspaceRosterPushReceived;

// Bursty roster pushes (desk park/close-all fan-out, several machines
// re-stating, or the sender's own broadcast echo) would each rebuild the whole
// switcher. The cache and in-memory desk are updated synchronously above; defer
// only the DOM render and coalesce a burst into one rebuild. The rebuild itself
// no-ops when the panel is closed and the open path always builds it fresh.
var jawnosWorkspaceRosterRebuildTimer = null;
function jawnosWorkspaceRosterScheduleRebuild() {
	if (typeof jawnosWorkspaceWidgetPanelRebuild != 'function') { return; }
	if (jawnosWorkspaceRosterRebuildTimer) { clearTimeout(jawnosWorkspaceRosterRebuildTimer); }
	jawnosWorkspaceRosterRebuildTimer = setTimeout(function () {
		jawnosWorkspaceRosterRebuildTimer = null;
		jawnosWorkspaceWidgetPanelRebuild();
	}, 60);
}

// Forget a machine's roster for a desk: drop every cached desk for it, remove
// it from the desk in memory, and tombstone the one desk on the server. The
// desk itself and every other machine's roster are left alone.
function jawnosWorkspaceRosterForget(sig, desk, name) {
	if (!sig || !desk) { return; }
	var local = (typeof jawnosShellLocalHost == 'function') ? jawnosShellLocalHost().name : '';
	$.post('/manager/shell/workspace_roster', {
		desk: desk,
		signatorial: sig,
		host_name: name || local,
		windows: '[]',
		remove: 1
	});
	jawnosWorkspaceRosterCacheForget(sig);
	jawnosWorkspaceRosterDeskDrop(sig, desk);
	if (typeof jawnosWorkspaceWidgetPanelRebuild == 'function') { jawnosWorkspaceWidgetPanelRebuild(); }
}

// Every desk another machine touches, split into the machines that have
// windows on it. `desk.rosters` is the server's list of every machine's roster;
// a desk from an older row carries only `windows`, which is its host's roster.
// A machine's liveness comes from the house machine list, never from the desk.
// A desk is pooled when another machine hosts it or another machine has written
// a roster for it, so a locally hosted desk another machine is waiting for can
// still be released here.
function jawnosWorkspaceRemotePool() {
	var layout = jawnosShellLayout();
	var sig = jawnosWorkspaceSignatorial();
	var cache = jawnosWorkspaceRosterCacheRead();
	var now = Date.now();
	var stale = false;
	var pool = [];
	$.each(layout.workspaces || [], function (i, ws) {
		if (!ws || !ws.id || ws.kind == 'peer') { return; }
		var host = ws.host || '';
		var rosters = [];
		var fresh = {};
		if ($.isArray(ws.rosters)) {
			$.each(ws.rosters, function (j, r) {
				if (!r) { return; }
				var rsig = r.signatorial || '';
				if (rsig) { fresh[String(rsig)] = true; }
				var machine = rsig ? jawnosWorkspaceMachine(rsig) : null;
				var row_stale = jawnosWorkspaceRosterStale(r);
				if (row_stale) { stale = true; }
				rosters.push({
					signatorial: rsig,
					name: r.name || (machine && machine.hostname) || '',
					windows: $.isArray(r.windows) ? r.windows : [],
					online: rsig ? jawnosWorkspaceHostOnline(rsig) : false,
					machine: machine,
					cached: false,
					stale: row_stale,
					at: Number(r.updated) || 0
				});
			});
		}
		else if ($.isArray(ws.windows) && ws.windows.length) {
			var hm = host ? jawnosWorkspaceMachine(host) : null;
			if (host) { fresh[String(host)] = true; }
			rosters.push({
				signatorial: host,
				name: ws.host_name || (hm && hm.hostname) || '',
				windows: ws.windows,
				online: host ? jawnosWorkspaceHostOnline(host) : false,
				machine: hm,
				cached: false,
				stale: false,
				at: 0
			});
		}
		// A machine whose fresh roster has not arrived yet is shown from the
		// cache: stale, not missing, and still pressable as a best effort.
		$.each(cache, function (rsig, entry) {
			if (!entry || !entry.desks || fresh[String(rsig)]) { return; }
			if (!entry.desks.hasOwnProperty(String(ws.id))) { return; }
			var machine = jawnosWorkspaceMachine(rsig);
			var cached_windows = entry.desks[String(ws.id)];
			var row_stale = !!(entry.at && (now - entry.at) > jawnosWorkspaceRosterTTL);
			if (row_stale) { stale = true; }
			rosters.push({
				signatorial: rsig,
				name: entry.name || (machine && machine.hostname) || '',
				windows: $.isArray(cached_windows) ? cached_windows : [],
				online: rsig ? jawnosWorkspaceHostOnline(rsig) : false,
				machine: machine,
				cached: true,
				stale: row_stale,
				at: entry.at || 0
			});
		});
		var elsewhere = false;
		$.each(rosters, function (j, r) {
			if (r.signatorial && r.signatorial != sig) { elsewhere = true; }
		});
		// An unhosted desk that still names its last machine (released here or on
		// another machine) stays in the pool so this one can host it again.
		var released = !host && !!(ws.host_name || rosters.length);
		if (!(host && host != sig) && !elsewhere && !released) { return; }
		var machine = host ? jawnosWorkspaceMachine(host) : null;
		pool.push({
			desk: ws,
			host: machine,
			host_name: ws.host_name || (machine && machine.hostname) || '',
			online: host ? jawnosWorkspaceHostOnline(host) : false,
			released: released,
			rosters: rosters
		});
	});
	// A stale cache asks for one background read so a machine that is back is
	// seen live; the cache still renders meanwhile. Not more than once a minute.
	if (stale && (!jawnosWorkspaceStaleRefreshAt || now - jawnosWorkspaceStaleRefreshAt > 60000)) {
		jawnosWorkspaceStaleRefreshAt = now;
		if (typeof jawnosWorkspaceHouseRefresh == 'function') { jawnosWorkspaceHouseRefresh(); }
	}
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
	var open = 0;
	$('.wind').each(function () { if (($(this).attr('workspace') || '') == active.id) { open++; } });
	widget.attr('state', layout.workspaces.length > 1 ? 'multi' : 'single');
	widget.attr('title', jawnosT('Workspaces') + ' — ' + name + ' (' + (at + 1) + '/' + layout.workspaces.length + ')'
		+ (open ? ' · ' + open + ' ' + jawnosT('windows') : ''));
	widget.find('.taskbar_workspaces_text').text(name);
	var count = widget.find('.taskbar_workspaces_count');
	if (!count.length) {
		count = $('<span class="taskbar_workspaces_count"></span>').appendTo(widget);
	}
	count.text(open ? String(open) : '').toggle(open > 0);
	widget.removeAttr('hidden').show();
}

// ---- saved rooms and peer machines -----------------------------------------
// The console's named rooms and the house's other machines are the two sources a
// desk can be made from. Both are read once per page and cached; a desk is made
// on demand, and a second press on the same source returns to its desk.
var jawnosWorkspaceSources = { rooms: null, machines: null, loading: false, at: 0 };

// The status read carries health, the machines read carries the peer's uuid and
// Manager address. Neither may erase the other: merge by signatorial and keep
// the fields each source owns.
function jawnosWorkspaceMachinesMerge(fresh) {
	fresh = $.isArray(fresh) ? fresh : [];
	var old = $.isArray(jawnosWorkspaceSources.machines) ? jawnosWorkspaceSources.machines : [];
	var by = {}, out = [];
	var me = (typeof jawnosWorkspaceSignatorial == 'function') ? jawnosWorkspaceSignatorial() : '';
	var add = function (m) {
		if (!m || typeof m != 'object') { return; }
		// The Machines tab paints this machine's own row from `local`; the peer
		// list is peers only, as it was before the status read joined it.
		if (me && m.signatorial && String(m.signatorial) == String(me)) { return; }
		var key = String(m.signatorial || m.uuid || m.manager || m.hostname || '');
		if (!key) { out.push($.extend({}, m)); return; }
		if (!by[key]) { by[key] = $.extend({}, m); out.push(by[key]); return; }
		$.each(m, function (k, v) {
			if (v !== undefined && v !== null && v !== '') { by[key][k] = v; }
		});
	};
	$.each(old, function (i, m) { add(m); });
	$.each(fresh, function (i, m) { add(m); });
	return out;
}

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
		jawnosWorkspaceSources.machines = jawnosWorkspaceMachinesMerge((response && response.machines) || []);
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

// ---- the panel's information architecture ----------------------------------
// A live roster push or a house refresh rebuilds the panel under the person's
// hand. The tab they chose and the machine groups they opened belong to the
// panel, not to one build, so they live here; the build reads them and a
// rebuild restores them instead of snapping back to the top of the first tab.
var jawnosWorkspaceUiState = {
	tab: 'desks',
	expanded: {},
	status: null,
	status_at: 0,
	status_fallback: false,
	status_loading: false,
	poll: null
};

// The status read carries this machine's own usage and battery beside the peers.
function jawnosWorkspaceLocalStatus() {
	var status = jawnosWorkspaceUiState.status;
	return (status && status.local) ? status.local : null;
}

function jawnosWorkspaceIsLocalHost(host) {
	if (!host || host == jawnosWorkspaceSignatorial()) { return true; }
	var local = jawnosWorkspaceLocalStatus();
	return !!(local && ((local.signatorial && local.signatorial == host) || (local.sig && local.sig == host)));
}

// The machine record behind a desk's host: this machine's own reading while it
// runs the desk, the peer row otherwise. Null when the desk names nobody.
function jawnosWorkspaceMachineStatus(host) {
	if (jawnosWorkspaceIsLocalHost(host)) {
		var local = jawnosWorkspaceLocalStatus();
		if (local) { return local; }
	}
	return jawnosWorkspaceMachine(host || '');
}

function jawnosWorkspacePct(value) {
	if (value === null || value === undefined || value === '') { return null; }
	var n = parseFloat(value);
	return isFinite(n) ? Math.round(n) : null;
}

// The status read may hand back a list or a map keyed by id; both read the
// same to the panel.
function jawnosWorkspaceList(value) {
	if ($.isArray(value)) { return value; }
	if (value && typeof value == 'object') {
		var list = [];
		$.each(value, function (key, item) { if (item && typeof item == 'object') { list.push(item); } });
		return list;
	}
	return null;
}

// A host's health in the order a person reads it: CPU, RAM, battery. Missing
// parts are left out rather than shown as a zero the machine never reported.
function jawnosWorkspaceHealthText(machine) {
	if (!machine) { return ''; }
	var bits = [];
	var usage = machine.usage || {};
	var cpu = jawnosWorkspacePct(usage.cpu);
	var mem = jawnosWorkspacePct(usage.mem);
	if (cpu !== null) {
		/* Android denies /proc/stat to an app, so that reading sums JawnOS's
		   own processes over one core. It is not the machine's CPU: say whose
		   figure it is, as the start menu's Levels card does. */
		var scope = String(usage.cpu_scope || '');
		bits.push(jawnosT('CPU') + ' ' + cpu + '%' + (scope === 'jawnos' ? ' (JawnOS)' : ''));
	}
	if (mem !== null) { bits.push(jawnosT('RAM') + ' ' + mem + '%'); }
	var battery = machine.battery || {};
	var charge = jawnosWorkspacePct(battery.percentage);
	if (charge !== null) { bits.push(jawnosT('battery') + ' ' + charge + '%'); }
	return bits.join(' · ');
}

function jawnosWorkspaceHealthHot(machine) {
	if (!machine) { return false; }
	var usage = machine.usage || {};
	var cpu = jawnosWorkspacePct(usage.cpu);
	var mem = jawnosWorkspacePct(usage.mem);
	var charge = jawnosWorkspacePct((machine.battery || {}).percentage);
	/* A JawnOS-only reading cannot call the machine hot: 100% of one core on
	   a ten-core phone is still idle overall. RAM and battery remain real. */
	var cpu_hot = String(usage.cpu_scope || '') !== 'jawnos';
	return (cpu !== null && cpu >= 85 && cpu_hot) || (mem !== null && mem >= 90)
		|| (charge !== null && charge <= 20);
}

function jawnosWorkspaceHealthChip(machine) {
	var text = jawnosWorkspaceHealthText(machine);
	if (!text) { return null; }
	var chip = $('<span class="taskbar_panel_chip"></span>').text(text);
	if (jawnosWorkspaceHealthHot(machine)) { chip.addClass('hot'); }
	return chip;
}

// How long ago a machine was seen, or a saved room was made. Epoch seconds and
// milliseconds both arrive from the server; anything older than a day is days.
function jawnosWorkspaceAgo(stamp) {
	var n = Number(stamp);
	if (!isFinite(n) || n <= 0) { return ''; }
	if (n < 1e12) { n = n * 1000; }
	var age = Date.now() - n;
	if (age < 0) { age = 0; }
	var mins = Math.floor(age / 60000);
	if (mins < 1) { return jawnosT('just now'); }
	if (mins < 60) { return mins + 'm ' + jawnosT('ago'); }
	var hours = Math.floor(mins / 60);
	if (hours < 24) { return hours + 'h ' + jawnosT('ago'); }
	return Math.floor(hours / 24) + 'd ' + jawnosT('ago');
}

function jawnosWorkspacePrivateMode() {
	var body = document.body;
	if (!body || !body.getAttribute) { return false; }
	return body.getAttribute('data-private-mode') == 'yes' || body.getAttribute('data-private-place') == 'yes';
}

function jawnosWorkspacePrivateWindow(win) {
	win = $(win);
	if (win.attr('data-private') == 'yes' || win.attr('data-private-mode') == 'yes') { return true; }
	var unlocked = false;
	win.find('[unlock]').each(function () {
		if (String($(this).attr('unlock') || '').length) { unlocked = true; return false; }
	});
	return unlocked;
}

// The windows on a desk by name, so the Desks row can be read without opening
// the desk: a minimised or put-away window still shows its title here.
function jawnosWorkspaceDeskWindowList(desk) {
	var out = [];
	if (!desk || !desk.id) { return out; }
	var local = 0;
	$('.wind').each(function () {
		var win = $(this);
		if ((win.attr('workspace') || '') != desk.id) { return; }
		local++;
		if (jawnosWorkspacePrivateWindow(win)) { return; }
		var title = $.trim(win.find('.name_text').first().text() || '') || win.attr('app') || '';
		if (!title) { return; }
		var minimized = (win.attr('ws_visible') || '') == 'no'
			|| (!win.hasClass('jawnos_ws_away') && !win.is(':visible'));
		out.push({ title: title, minimized: minimized });
	});
	if (local) { return out; }
	// Another machine's desk (or none local): its roster is the list.
	var rosters = (desk.rosters || []);
	var list = [];
	if (rosters.length) {
		$.each(rosters, function (i, roster) {
			if (jawnosWorkspaceRosterStale(roster)) { return; }
			$.each((roster && roster.windows) || [], function (j, w) { if (w) { list.push(w); } });
		});
	}
	else { list = desk.windows || []; }
	$.each(list, function (i, w) {
		if (!w) { return; }
		var title = $.trim(String(w.title || '')) || String(w.app || '');
		if (!title) { return; }
		out.push({ title: title, minimized: w.visible == 'no' });
	});
	return out;
}

// A desk's open windows as a count. Local windows are the truth while this
// machine runs the desk; another machine's desk is counted from its rosters.
function jawnosWorkspaceDeskSummary(desk) {
	var summary = { windows: 0, minimized: 0, local: 0, remote: 0 };
	$('.wind').each(function () {
		var win = $(this);
		if ((win.attr('workspace') || '') != (desk && desk.id)) { return; }
		summary.local++;
		summary.windows++;
		if (win.attr('ws_visible') == 'no' || !win.is(':visible') || win.hasClass('jawnos_ws_away')) {
			summary.minimized++;
		}
	});
	if (summary.local) { return summary; }
	// A machine roster is the truth as soon as one exists; the desk's legacy
	// `windows` is only for a house from before rosters. An empty roster set
	// must not fall back to a stale legacy list and keep counting a window
	// nobody has open.
	var rosters = (desk && desk.rosters) || [];
	var list = [];
	if (rosters.length) {
		$.each(rosters, function (i, roster) {
			if (jawnosWorkspaceRosterStale(roster)) { return; }
			$.each((roster && roster.windows) || [], function (j, w) { if (w) { list.push(w); } });
		});
	}
	else { list = (desk && desk.windows) || []; }
	summary.windows = list.length;
	summary.remote = desk && desk.host && !jawnosWorkspaceIsLocalHost(desk.host) ? 1 : 0;
	$.each(list, function (i, w) { if (w && w.visible == 'no') { summary.minimized++; } });
	return summary;
}

// A small semantic picture of what is open on a desk. The local desk uses the
// window rectangles - the person's own screen is the only place they exist -
// while another machine's desk is a grid of its roster entries: no geometry
// crosses the wire, so nothing here pretends a rectangle travelled.
function jawnosWorkspaceMiniMap(desk, opts) {
	opts = opts || {};
	var frame = $('<span class="workspace_minimap"></span>');
	if (!desk || !desk.id) { return frame; }
	// Private mode hides the whole picture rather than leaking a window the
	// server and the screenshot guard both refuse to name.
	if (jawnosWorkspacePrivateMode()) {
		return frame.addClass('is-private').append($('<span class="workspace_minimap_private"></span>').text(jawnosT('Private')));
	}
	var local_count = 0;
	$('.wind').each(function () {
		if (($(this).attr('workspace') || '') == desk.id) { local_count++; }
	});
	var remote = !!opts.remote || desk.kind == 'peer'
		|| (desk.kind != 'room' && !local_count && (((desk.rosters || []).length) || (desk.windows || []).length))
		|| (desk.kind != 'room' && typeof jawnosWorkspaceDeskRemote == 'function' && jawnosWorkspaceDeskRemote(desk));
	if (remote) {
		var entries = [];
		var had_rosters = (desk.rosters || []).length > 0;
		$.each(desk.rosters || [], function (i, roster) {
			if (jawnosWorkspaceRosterStale(roster)) { return; }
			$.each((roster && roster.windows) || [], function (j, w) { if (w && w.app) { entries.push(w); } });
		});
		if (!entries.length && !had_rosters) {
			$.each(desk.windows || [], function (i, w) { if (w && w.app) { entries.push(w); } });
		}
		if (!entries.length && desk.kind == 'peer') {
			entries.push({ app: 'peer', title: desk.name || jawnosT('Remote') });
		}
		var grid = $('<span class="workspace_minimap_grid"></span>');
		$.each(entries.slice(0, 8), function (i, w) {
			var tile = $('<span class="workspace_minimap_tile is-remote"></span>').attr('title', w.title || w.app || '');
			if (w.icon) { tile.append($('<img alt="">').attr('src', w.icon)); }
			else { tile.append('<i></i>'); }
			grid.append(tile);
		});
		if (!entries.length) { grid.append($('<span class="workspace_minimap_empty"></span>').text(jawnosT('Empty'))); }
		frame.append(grid);
		frame.append($('<span class="workspace_minimap_count"></span>').text(entries.length));
		return frame;
	}

	var width = 120;
	var height = 68;
	var vw = window.innerWidth || 1;
	var vh = window.innerHeight || 1;
	var hidden = [];
	var front = -1;
	$('.wind').each(function () {
		var win = $(this);
		if ((win.attr('workspace') || '') != desk.id) { return; }
		if (jawnosWorkspacePrivateWindow(win)) { return; }
		var visible = win.is(':visible') && !win.hasClass('jawnos_ws_away');
		if (!visible) { hidden.push(win); return; }
		var rect = this.getBoundingClientRect();
		if (!rect || !rect.width || !rect.height) { hidden.push(win); return; }
		var z = parseInt(win.css('z-index'), 10);
		if (isFinite(z) && z > front) { front = z; }
	});
	var drew = 0;
	$('.wind').each(function () {
		var win = $(this);
		if ((win.attr('workspace') || '') != desk.id) { return; }
		if (jawnosWorkspacePrivateWindow(win)) { return; }
		if (!win.is(':visible') || win.hasClass('jawnos_ws_away')) { return; }
		var rect = this.getBoundingClientRect();
		if (!rect || !rect.width || !rect.height) { return; }
		var tile = $('<span class="workspace_minimap_tile"></span>').css({
			left: Math.round(Math.max(0, Math.min(vw, rect.left)) / vw * width) + 'px',
			top: Math.round(Math.max(0, Math.min(vh, rect.top)) / vh * height) + 'px',
			width: Math.max(6, Math.round(rect.width / vw * width)) + 'px',
			height: Math.max(5, Math.round(rect.height / vh * height)) + 'px'
		});
		var title = $.trim(win.find('.name_text').first().text() || '') || win.attr('app') || '';
		tile.attr('title', title);
		var icon = win.find('.window_icon').first().attr('src') || '';
		if (icon) { tile.append($('<img alt="">').attr('src', icon)); }
		else { tile.append('<i></i>'); }
		var z = parseInt(win.css('z-index'), 10);
		if (isFinite(z) && z === front) { tile.addClass('is-front'); }
		frame.append(tile);
		drew++;
	});
	if (!drew && !hidden.length) {
		frame.append($('<span class="workspace_minimap_empty"></span>').text(jawnosT('Empty')));
		return frame;
	}
	if (hidden.length) {
		var strip = $('<span class="workspace_minimap_strip"></span>');
		$.each(hidden.slice(0, 8), function (i, win) {
			var dot = $('<span class="workspace_minimap_tile is-hidden"></span>')
				.attr('title', $.trim(win.find('.name_text').first().text() || '') || win.attr('app') || '');
			var icon = win.find('.window_icon').first().attr('src') || '';
			if (icon) { dot.append($('<img alt="">').attr('src', icon)); }
			else { dot.append('<i></i>'); }
			strip.append(dot);
		});
		if (hidden.length > 8) { strip.append($('<span class="workspace_minimap_more"></span>').text('+' + (hidden.length - 8))); }
		frame.append(strip);
	}
	return frame;
}

// ---- the switcher panel ----------------------------------------------------

function jawnosWorkspacePanelTabs() {
	var strip = $('<div class="taskbar_panel_tabs" role="tablist"></div>');
	var tabs = [
		['desks', 'Desks', 'Workspaces'],
		['remote', 'Remote', 'Remote windows'],
		['saved', 'Saved', 'Saved rooms'],
		['machines', 'Machines', 'Machines']
	];
	$.each(tabs, function (i, tab) {
		var button = $('<button type="button" class="taskbar_panel_tab" role="tab"></button>')
			.attr('data-ws-tab', tab[0])
			.attr('aria-selected', jawnosWorkspaceUiState.tab == tab[0] ? 'true' : 'false')
			.attr('title', jawnosT(tab[2]))
			.attr('aria-label', jawnosT(tab[2]))
			.text(jawnosT(tab[1]));
		if (jawnosWorkspaceUiState.tab == tab[0]) { button.addClass('active'); }
		strip.append(button);
	});
	return strip;
}

function jawnosWorkspacePanelHead(active) {
	var head = $('<div class="taskbar_panel_head"></div>');
	head.append($('<h4></h4>').text((active && active.name) || jawnosT('Workspace')));
	var layout = jawnosShellLayout();
	var local = (typeof jawnosShellLocalHost == 'function') ? jawnosShellLocalHost() : { name: '' };
	var bits = [(layout.workspaces || []).length + ' ' + jawnosT('desks')];
	if (local.name) { bits.push(local.name); }
	head.append($('<span class="taskbar_panel_head_note"></span>').text(bits.join(' · ')));
	return head;
}

function jawnosWorkspacePanelDeskRow(desk, active) {
	var row = $('<button type="button" class="taskbar_panel_row taskbar_panel_workspace taskbar_desk_row"></button>')
		.attr('data-workspace', desk.id)
		.attr('aria-pressed', desk.id == active.id ? 'true' : 'false');
	if (desk.id == active.id) { row.addClass('taskbar_panel_active'); }
	row.append($('<span class="taskbar_desk_mini"></span>').append(jawnosWorkspaceMiniMap(desk)));
	var info = $('<span class="taskbar_desk_info"></span>');
	var top = $('<span class="taskbar_desk_top"></span>');
	top.append($('<span class="taskbar_panel_label"></span>').text(desk.name || jawnosT('Workspace')));
	if (desk.id == active.id) {
		top.append($('<span class="taskbar_panel_badge"></span>').text(jawnosT('in front')));
	}
	if (desk.kind == 'peer') {
		top.append($('<span class="taskbar_panel_badge"></span>').text(jawnosT('Remote')));
	}
	else if (desk.kind == 'room') {
		top.append($('<span class="taskbar_panel_badge"></span>').text(jawnosT('Saved')));
	}
	else {
		var host = desk.host || '';
		top.append($('<span class="taskbar_panel_dot"></span>')
			.attr('data-online', jawnosWorkspaceHostOnline(host) ? '1' : '0'));
		var host_name = host ? jawnosWorkspaceDeskHostName(desk) : '';
		if (host_name && !jawnosWorkspaceIsLocalHost(host)) {
			top.append($('<span class="taskbar_panel_badge"></span>').text(host_name));
		}
	}
	info.append(top);
	var summary = jawnosWorkspaceDeskSummary(desk);
	var meta = $('<span class="taskbar_desk_meta"></span>');
	meta.append($('<span class="taskbar_panel_count"></span>').text(
		summary.windows + ' ' + (summary.windows == 1 ? jawnosT('window') : jawnosT('windows'))));
	if (summary.local && summary.minimized) {
		meta.append($('<span class="taskbar_panel_count"></span>').text(summary.minimized + ' ' + jawnosT('minimized')));
	}
	info.append(meta);
	var names = jawnosWorkspaceDeskWindowList(desk);
	if (names.length) {
		var parts = [];
		var max = 5;
		$.each(names.slice(0, max), function (i, w) {
			parts.push(w.title + (w.minimized ? ' (' + jawnosT('minimized') + ')' : ''));
		});
		if (names.length > max) { parts.push('+' + (names.length - max)); }
		var label = parts.join(' · ');
		info.append($('<span class="taskbar_desk_windows"></span>').text(label).attr('title', label));
	}
	var chip = jawnosWorkspaceHealthChip(jawnosWorkspaceMachineStatus(desk.host || ''));
	if (chip) { info.append(chip); }
	row.append(info);
	return row;
}

function jawnosWorkspacePanelDesks(panel, active) {
	var layout = jawnosShellLayout();
	var section = $('<div class="taskbar_panel_section taskbar_panel_desks" data-ws-panel="desks"></div>');
	$.each(layout.workspaces, function (i, desk) {
		section.append(jawnosWorkspacePanelDeskRow(desk, active));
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
}

function jawnosWorkspacePanelSaved(panel) {
	var section = $('<div class="taskbar_panel_section" data-ws-panel="saved"></div>');
	var rooms = jawnosWorkspaceSources.rooms;
	if (rooms === null) {
		section.append($('<p class="taskbar_panel_empty"></p>').text(jawnosT('Loading…')));
		panel.append(section);
		return;
	}
	if (!rooms.length) {
		section.append($('<p class="taskbar_panel_empty"></p>').text(jawnosT('No saved rooms')));
		panel.append(section);
		return;
	}
	$.each(rooms, function (i, room) {
		var row = $('<button type="button" class="taskbar_panel_row taskbar_panel_workspace"></button>')
			.attr('data-room-index', i);
		row.append($('<span class="taskbar_panel_label"></span>').text(room.name));
		var count = Number(room.windows) || 0;
		row.append($('<span class="taskbar_panel_count"></span>').text(
			count + ' ' + (count == 1 ? jawnosT('window') : jawnosT('windows'))));
		var age = jawnosWorkspaceAgo(room.timestamp);
		if (age) { row.append($('<span class="taskbar_panel_count"></span>').text(age)); }
		section.append(row);
	});
	panel.append(section);
}

function jawnosWorkspacePanelMachines(panel) {
	var section = $('<div class="taskbar_panel_section" data-ws-panel="machines"></div>');
	var local = jawnosWorkspaceLocalStatus();
	var mine = (typeof jawnosShellLocalHost == 'function') ? jawnosShellLocalHost() : { name: '' };
	if (local || mine.name) {
		var own = $('<div class="taskbar_panel_row taskbar_machine_row"></div>');
		own.append($('<span class="taskbar_panel_dot"></span>').attr('data-online', '1'));
		own.append($('<span class="taskbar_panel_label"></span>').text(
			(local && (local.hostname || local.name)) || mine.name || jawnosT('this machine')));
		own.append($('<span class="taskbar_panel_badge"></span>').text(jawnosT('this machine')));
		var own_chip = jawnosWorkspaceHealthChip(local);
		if (own_chip) { own.append(own_chip); }
		var own_seen = jawnosWorkspaceAgo(local && local.seen);
		if (own_seen) { own.append($('<span class="taskbar_panel_count"></span>').text(own_seen)); }
		section.append(own);
	}
	var peers = jawnosWorkspaceSources.machines;
	if (peers === null) {
		section.append($('<p class="taskbar_panel_empty"></p>').text(jawnosT('Loading…')));
	}
	else if (!peers.length) {
		section.append($('<p class="taskbar_panel_empty"></p>').text(jawnosT('No machines')));
	}
	else {
		$.each(peers, function (i, machine) {
			var row = $('<button type="button" class="taskbar_panel_row taskbar_panel_workspace taskbar_machine_row"></button>')
				.attr('data-machine-index', i);
			row.append($('<span class="taskbar_panel_dot"></span>').attr('data-online', machine.online ? '1' : '0'));
			row.append($('<span class="taskbar_panel_label"></span>').text(
				machine.hostname || machine.device || machine.uuid || machine.manager));
			if (machine.device) {
				row.append($('<span class="taskbar_panel_badge"></span>').text(jawnosT(machine.device)));
			}
			var chip = jawnosWorkspaceHealthChip(machine);
			if (chip) { row.append(chip); }
			var seen = jawnosWorkspaceAgo(machine.seen);
			if (seen) { row.append($('<span class="taskbar_panel_count"></span>').text(seen)); }
			row.append($('<span class="taskbar_panel_open"></span>').text(jawnosT('Open Manager')));
			section.append(row);
		});
	}
	panel.append(section);
}

// Windows another machine has open: grouped by desk, then by the machine that
// wrote the roster. The machine group is folded until it is opened, and even
// then shows six windows at a time, so a desk with a full day on it does not
// push everything else off the panel.
function jawnosWorkspacePanelRemote(panel) {
	var section = $('<div class="taskbar_panel_section" data-ws-panel="remote"></div>');
	var pool = (typeof jawnosWorkspaceRemotePool == 'function') ? jawnosWorkspaceRemotePool() : [];
	if (!pool.length) {
		section.append($('<p class="taskbar_panel_empty"></p>').text(jawnosT('No remote windows')));
		panel.append(section);
		return;
	}
	$.each(pool, function (i, group) {
		var desk = group.desk || {};
		var desk_group = $('<div class="taskbar_remote_desk"></div>');
		var desk_top = $('<div class="taskbar_remote_desk_top"></div>');
		desk_top.append($('<h4></h4>').text(desk.name || jawnosT('Workspace')));
		desk_top.append($('<span class="taskbar_panel_count"></span>').text(
			(group.rosters || []).length + ' ' + jawnosT('machines')));
		desk_group.append(desk_top);
		desk_group.append($('<p class="taskbar_panel_note"></p>').text(
			desk.host ? (group.online ? jawnosT('online') : jawnosT('offline')) : jawnosT('released')));
		// The desk can be given to this machine, or released so another one can
		// claim it. Both write only the desk; the rosters stay where they are.
		if (!desk.host || desk.host != jawnosWorkspaceSignatorial()) {
			desk_group.append($('<button type="button" class="taskbar_panel_open" data-remote-desk="' + i + '" data-remote-host-here="1"></button>')
				.text(jawnosT('Make this machine the host')));
		}
		if (desk.host) {
			desk_group.append($('<button type="button" class="taskbar_panel_open" data-remote-desk="' + i + '" data-remote-release="1"></button>')
				.text(jawnosT('Release this desk')));
		}
		// Another machine's open windows are shown on this desk only when the
		// person asks for them, and can be put away again.
		var host_sig = String(desk.host || '');
		var host_windows = 0;
		$.each(group.rosters || [], function (j, roster) {
			if (roster && host_sig && String(roster.signatorial || '') == host_sig) {
				host_windows += (roster.windows || []).length;
			}
		});
		var mirrored = $('.wind[data-ws-guest="yes"]').filter(function () {
			return String($(this).attr('workspace') || '') == String(desk.id);
		}).length;
		if (host_sig && host_sig != jawnosWorkspaceSignatorial() && host_windows && !mirrored) {
			desk_group.append($('<button type="button" class="taskbar_panel_open" data-remote-desk="' + i + '" data-remote-mirror="1"></button>')
				.text(jawnosT('Mirror windows here')));
		}
		if (mirrored) {
			desk_group.append($('<button type="button" class="taskbar_panel_open" data-remote-desk="' + i + '" data-remote-unmirror="1"></button>')
				.text(jawnosT('Stop mirroring')));
		}
		$.each(group.rosters || [], function (j, roster) {
			if (!roster) { return; }
			var key = String(desk.id || '') + '|' + String(roster.signatorial || j);
			var open = !!jawnosWorkspaceUiState.expanded[key];
			var head = $('<button type="button" class="taskbar_panel_row taskbar_remote_head"></button>')
				.attr('data-remote-toggle', key)
				.attr('aria-expanded', open ? 'true' : 'false');
			head.append($('<span class="taskbar_panel_caret">\u25b8</span>'));
			head.append($('<span class="taskbar_panel_dot"></span>').attr('data-online', roster.online ? '1' : '0'));
			head.append($('<span class="taskbar_panel_label"></span>').text(roster.name || jawnosT('Remote')));
			var state = roster.online ? jawnosT('online') : jawnosT('offline');
			if (roster.stale) { state += ' · ' + jawnosT('stale'); }
			else if (roster.cached) { state += ' · ' + jawnosT('cached'); }
			head.append($('<span class="taskbar_panel_badge"></span>').text(state));
			head.append($('<span class="taskbar_panel_count"></span>').text(
				(roster.windows || []).length + ' ' + jawnosT('windows')));
			desk_group.append(head);
			var chip = jawnosWorkspaceHealthChip(roster.machine || jawnosWorkspaceMachineStatus(roster.signatorial));
			if (chip) { desk_group.append(chip); }
			var seen = jawnosWorkspaceAgo((roster.machine && roster.machine.seen) || roster.at);
			if (seen) { desk_group.append($('<p class="taskbar_panel_note"></p>').text(seen)); }
			// Forget drops this machine's cached roster (all desks); the desk and
			// every other machine's roster stay.
			if (roster.signatorial && roster.signatorial != jawnosWorkspaceSignatorial()) {
				var actions = $('<div class="taskbar_remote_actions"></div>');
				actions.append($('<button type="button" class="taskbar_panel_open"></button>')
					.attr('data-remote-forget', roster.signatorial)
					.attr('data-remote-forget-desk', desk.id || '')
					.attr('data-remote-forget-name', roster.name || '')
					.text(jawnosT('Forget')));
				desk_group.append(actions);
			}
			var group_body = $('<div class="taskbar_remote_group"></div>').attr('hidden', open ? null : 'hidden');
			var list = roster.windows || [];
			if (!open) { desk_group.append(group_body); return; }
			var show_all = !!jawnosWorkspaceUiState.expanded[key + ':all'];
			var max = show_all ? list.length : Math.min(6, list.length);
			for (var k = 0; k < max; k++) {
				var w = list[k];
				if (!w || !w.app) { continue; }
				var row = $('<button type="button" class="taskbar_panel_row taskbar_panel_workspace"></button>')
					.attr('data-remote-index', i).attr('data-remote-roster', j).attr('data-remote-window', k);
				if (w.icon) { row.append($('<img class="taskbar_panel_icon" alt="">').attr('src', w.icon)); }
				else { row.append($('<span class="taskbar_panel_dot"></span>').attr('data-online', '1')); }
				row.append($('<span class="taskbar_panel_label"></span>').text(w.title || w.app));
				row.append($('<span class="taskbar_panel_badge"></span>').text(w.app));
				group_body.append(row);
			}
			if (!list.length) {
				group_body.append($('<p class="taskbar_panel_empty"></p>').text(jawnosT('No windows')));
			}
			else if (list.length > 6 && !show_all) {
				group_body.append($('<button type="button" class="taskbar_panel_open"></button>')
					.attr('data-remote-showall', key)
					.text(jawnosT('Show all') + ' ' + list.length));
			}
			desk_group.append(group_body);
		});
		section.append(desk_group);
	});
	panel.append(section);
}

function jawnosWorkspaceWidgetPanelBuild(panel) {
	if (!panel || !panel.length) { return; }
	panel.empty();
	/* The switcher can be the whole glass on a phone; a corner close is the
	   way back to the taskbar and dock without leaving the page. */
	/* The close belongs to the sticky head, so it stays on the panel while the
	   body scrolls and goes away with the panel instead of floating on the desk. */
	$('.taskbar_panel_close').remove();
	var active = jawnosShellActiveWorkspace();
	var top = $('<div class="taskbar_panel_top"></div>');
	$('<button type="button" class="taskbar_panel_close" aria-label="Close" title="Close">\u00d7</button>')
		.on('click', function (e) {
			e.preventDefault();
			e.stopPropagation();
			if (typeof jawnosTaskbarPanelClose === 'function') { jawnosTaskbarPanelClose(); }
		})
		.appendTo(top);
	// A sticky head names the desk in front; the tab strip under it says which
	// part of the house is on screen. One sticky wrapper keeps the two together
	// while the body scrolls, with no gap for content to show through.
	top.append(jawnosWorkspacePanelHead(active)).append(jawnosWorkspacePanelTabs());
	panel.append(top);
	var body = $('<div class="taskbar_panel_body"></div>');
	panel.append(body);
	if (jawnosWorkspaceUiState.tab == 'desks') { jawnosWorkspacePanelDesks(body, active); }

	if (jawnosWorkspaceUiState.tab == 'saved') { jawnosWorkspacePanelSaved(body); }
	else if (jawnosWorkspaceUiState.tab == 'machines') { jawnosWorkspacePanelMachines(body); }
	else if (jawnosWorkspaceUiState.tab == 'remote') { jawnosWorkspacePanelRemote(body); }

	// The desk's own file and folder menu is one press from the panel when the
	// panel was opened on the empty desk. Every other open has no such row.
	if (panel.attr('desk_press') == '1') {
		var desk = $('<div class="taskbar_panel_section"></div>');
		desk.append($('<h4></h4>').text(jawnosT('Desk')));
		desk.append($('<button type="button" class="taskbar_panel_open" data-desk-menu="1"></button>')
			.text(jawnosT('Desk menu…')));
		panel.append(desk);
	}

	// The panel is the background's own menu now that the desktop engine's menu
	// is taken away, so it carries the page command that menu had: reload.
	var page = $('<div class="taskbar_panel_section"></div>');
	page.append($('<button type="button" class="taskbar_panel_open" data-page-reload="1"></button>')
		.text(jawnosT('Reload page')));
	panel.append(page);

	if (jawnosWorkspaceSources.rooms === null || jawnosWorkspaceSources.machines === null
		|| Date.now() - jawnosWorkspaceSources.at > 30000) {
		jawnosWorkspaceSourcesLoad();
	}
}

// The status read is the panel's richer view of the house: each desk, the
// machines with their usage and battery, this machine's own reading, and the
// saved rooms. It is additive - a deployment without the route keeps the older
// house, machines and rooms reads - so the panel still works while the server
// side catches up.
function jawnosWorkspaceStatusMerge(status) {
	if (!status || typeof status != 'object') { return; }
	var state = jawnosWorkspaceUiState;
	state.status = status;
	state.status_at = Date.now();
	state.status_fallback = false;
	jawnosWorkspaceSources.at = state.status_at;
	var machines = jawnosWorkspaceList(status.machines);
	if (machines) { jawnosWorkspaceSources.machines = jawnosWorkspaceMachinesMerge(machines); }
	var rooms = jawnosWorkspaceList(status.rooms);
	if (rooms) { jawnosWorkspaceSources.rooms = rooms; }
	var desks = jawnosWorkspaceList(status.desks)
		|| (status.house ? jawnosWorkspaceList(status.house.workspaces) : null);
	if (!desks || typeof jawnosShellLayout != 'function') { return; }
	var layout = jawnosShellLayout();
	var by = {};
	$.each(layout.workspaces || [], function (i, desk) { if (desk && desk.id) { by[String(desk.id)] = desk; } });
	$.each(desks, function (i, fresh) {
		if (!fresh || !fresh.id) { return; }
		var have = by[String(fresh.id)];
		if (!have) { return; }
		if (fresh.name) { have.name = fresh.name; }
		if (fresh.host !== undefined) { have.host = fresh.host; }
		if (fresh.host_name !== undefined) { have.host_name = fresh.host_name; }
		if ($.isArray(fresh.windows)) { have.windows = fresh.windows; }
		if ($.isArray(fresh.rosters)) { have.rosters = fresh.rosters; }
	});
	if (typeof jawnosWorkspaceRosterCacheMerge == 'function') { jawnosWorkspaceRosterCacheMerge(desks); }
}

function jawnosWorkspaceStatusLoad() {
	if (typeof $ == 'undefined' || !$.getJSON) { return; }
	var state = jawnosWorkspaceUiState;
	if (state.status_loading) { return; }
	state.status_loading = true;
	$.getJSON('/manager/shell/workspace_status', function (status) {
		state.status_loading = false;
		jawnosWorkspaceStatusMerge(status || {});
		jawnosWorkspaceWidgetPanelRebuild();
	}).fail(function () {
		// No status route yet (404), or the read failed: keep the older sources.
		// Ask them once and let their own rebuild settle.
		state.status_loading = false;
		state.status_fallback = true;
		if (typeof jawnosWorkspaceSourcesLoad == 'function') { jawnosWorkspaceSourcesLoad(); }
		if (typeof jawnosWorkspaceHouseRefresh == 'function') { jawnosWorkspaceHouseRefresh(); }
	});
}

function jawnosWorkspaceStatusPollStop() {
	if (jawnosWorkspaceUiState.poll) {
		clearInterval(jawnosWorkspaceUiState.poll);
		jawnosWorkspaceUiState.poll = null;
	}
}

// Ten seconds while the panel is open, never while the page is hidden. The
// interval closes itself on the first tick after the panel goes away.
function jawnosWorkspaceStatusPollStart() {
	jawnosWorkspaceStatusLoad();
	if (jawnosWorkspaceUiState.poll) { return; }
	jawnosWorkspaceUiState.poll = setInterval(function () {
		if (typeof jawnosTaskbarPanelIsOpen != 'function'
			|| !jawnosTaskbarPanelIsOpen('taskbar_workspaces_panel')) {
			jawnosWorkspaceStatusPollStop();
			return;
		}
		if (document.hidden) { return; }
		jawnosWorkspaceStatusLoad();
	}, 10000);
}

function jawnosWorkspaceWidgetPanelRebuild() {
	var panel = $('#taskbar_workspaces_panel');
	if (!panel.length) { return; }
	// A roster or window change can ask for a rebuild after the panel has been
	// closed. Building then would append the fixed corner close to the body and
	// leave a stray x on the desk, so only the open panel is rebuilt.
	if (!panel.hasClass('open')) { return; }
	// A rebuild is a roster push or a status tick: the person's place in the
	// list has to survive it.
	var scroll = panel.scrollTop();
	jawnosWorkspaceWidgetPanelBuild(panel);
	panel.scrollTop(scroll);
}

// The switcher panel opens from a widget, from a phone's background long press,
// or from the empty desk on a computer. `from_desk` keeps the panel's own door
// back to the desk's file and folder menu, which that press used to open.
function jawnosWorkspacePanelOpen(anchor, from_desk) {
	if (typeof jawnosTaskbarPanelToggle != 'function' || typeof jawnosWorkspaceWidgetPanelBuild != 'function') { return; }
	var panel = (typeof jawnosTaskbarPanelEnsure == 'function')
		? jawnosTaskbarPanelEnsure('taskbar_workspaces_panel')
		: $('#taskbar_workspaces_panel');
	if (panel.length) { panel.attr('desk_press', from_desk ? '1' : '0'); }
	var was_open = (typeof jawnosTaskbarPanelIsOpen == 'function') && jawnosTaskbarPanelIsOpen('taskbar_workspaces_panel');
	jawnosTaskbarPanelToggle('taskbar_workspaces_panel', anchor, jawnosWorkspaceWidgetPanelBuild);
	if (was_open) { jawnosWorkspaceStatusPollStop(); }
	else { jawnosWorkspaceStatusPollStart(); }
}

// Every bar carries a copy of the widget, and a copy has no id: the handler is
// bound by the widget's name so the switcher answers from any desk's bar.
$(document).on('click', '.taskbar_widget[widget="workspaces"]', function () {
	if (typeof jawnosTaskbarEditing == 'function' && jawnosTaskbarEditing()) { return; }
	jawnosWorkspacePanelOpen($(this), false);
});

// A press on the empty background belongs to the workspace switcher, not to a
// window or an app. The caller has already stopped the engine's own menu.
function jawnosWorkspaceBackgroundPress(e) {
	var target = $(e.target);
	if (!target.is('canvas.background, #background')) { return; }
	if (target.closest('.wind, .jawnos_taskbar, #start_menu, .taskbar_context').length) { return; }
	// While the desk is up its cover hands the empty press to the same panel
	// (see jawnosWorkspaceDeskPanelPress and folders/01_view_and_commands.js).
	if ($('#desk_layer').hasClass('active')) { return; }
	var anchor = $('<span></span>').css({
		position: 'fixed',
		left: (e.clientX || 0) + 'px',
		top: (e.clientY || 0) + 'px',
		width: '1px',
		height: '1px',
		pointerEvents: 'none'
	}).appendTo('body');
	jawnosWorkspacePanelOpen(anchor, false);
	setTimeout(function () { anchor.remove(); }, 0);
}

// The empty desk is a background too. On a computer the desk layer covers the
// printer canvases, so folders/01_view_and_commands.js asks for the panel here
// instead of opening the desk's file menu; the panel's Desk menu row asks for
// that menu back. The press point is kept so that row reopens it where the
// person pressed.
var jawnosWorkspaceDeskPressAt = null;
function jawnosWorkspaceDeskPanelPress(e) {
	if (!e) { return; }
	jawnosWorkspaceDeskPressAt = { x: e.clientX || 0, y: e.clientY || 0 };
	var anchor = $('<span></span>').css({
		position: 'fixed',
		left: jawnosWorkspaceDeskPressAt.x + 'px',
		top: jawnosWorkspaceDeskPressAt.y + 'px',
		width: '1px',
		height: '1px',
		pointerEvents: 'none'
	}).appendTo('body');
	jawnosWorkspacePanelOpen(anchor, true);
	setTimeout(function () { anchor.remove(); }, 0);
}
$(document).on('contextmenu', 'canvas.background, #background', function (e) {
	// The clothesline's menu on the rail runs first (its index loads before this
	// file) and claims a gem; leave that press to it. Every other background
	// press is the switcher's, so take it now - a desktop engine draws its own
	// context menu unless the default is stopped while the event is still here.
	if (e.isDefaultPrevented()) { return; }
	e.preventDefault();
	setTimeout(function () { jawnosWorkspaceBackgroundPress(e); }, 0);
});
if (typeof jawnosContextMenuOn == 'function') { jawnosContextMenuOn('canvas.background, #background'); }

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

// The tab strip keeps its choice in jawnosWorkspaceUiState, so a live roster
// rebuild lands the person back on the same part of the house.
$(document).on('click', '#taskbar_workspaces_panel [data-ws-tab]', function () {
	var tab = $(this).attr('data-ws-tab');
	if (!tab) { return; }
	jawnosWorkspaceUiState.tab = tab;
	jawnosWorkspaceWidgetPanelRebuild();
});

// A machine group is folded by default; the key keeps the choice per desk and
// machine across rebuilds.
$(document).on('click', '#taskbar_workspaces_panel [data-remote-toggle]', function () {
	var key = $(this).attr('data-remote-toggle');
	if (!key) { return; }
	jawnosWorkspaceUiState.expanded[key] = !jawnosWorkspaceUiState.expanded[key];
	jawnosWorkspaceWidgetPanelRebuild();
});

// Six rows first; this opens the rest of that machine's roster.
$(document).on('click', '#taskbar_workspaces_panel [data-remote-showall]', function () {
	var key = $(this).attr('data-remote-showall');
	if (!key) { return; }
	jawnosWorkspaceUiState.expanded[key + ':all'] = true;
	jawnosWorkspaceWidgetPanelRebuild();
});

// The panel's Desk menu row hands the empty desk back to its own file and
// folder menu, at the point the desk was pressed. The synthetic event carries
// the flag so folders/01_view_and_commands.js does not send it back here.
$(document).on('click', '#taskbar_workspaces_panel [data-desk-menu]', function (e) {
	e.preventDefault();
	var at = jawnosWorkspaceDeskPressAt || { x: 24, y: 24 };
	if (typeof jawnosTaskbarPanelClose == 'function') { jawnosTaskbarPanelClose(); }
	setTimeout(function () {
		$('#desk_layer').trigger($.Event('contextmenu', {
			clientX: at.x,
			clientY: at.y,
			jawnos_desk_menu: 1
		}));
	}, 0);
});

$(document).on('click', '#taskbar_workspaces_panel [data-room-index]', function () {
	var i = parseInt($(this).attr('data-room-index'), 10);
	var rooms = jawnosWorkspaceSources.rooms || [];
	if (rooms[i]) { jawnosWorkspaceRoomDesk(rooms[i]); }
	jawnosWorkspaceWidgetPanelRebuild();
});

// The panel stands in for the desktop engine's own menu, so its Reload page row
// is the way back to a fresh manager after a landing or a saved setting.
$(document).on('click', '#taskbar_workspaces_panel [data-page-reload]', function (e) {
	e.preventDefault();
	if (typeof jawnosTaskbarPanelClose == 'function') { jawnosTaskbarPanelClose(); }
	window.location.reload();
});

$(document).on('click', '#taskbar_workspaces_panel [data-machine-index]', function () {
	var i = parseInt($(this).attr('data-machine-index'), 10);
	var machines = jawnosWorkspaceSources.machines || [];
	if (machines[i]) { jawnosWorkspaceMachineDesk(machines[i]); }
	jawnosWorkspaceWidgetPanelRebuild();
});

// A remote window row opens that machine's live share when the entry carries
// one, and its Manager otherwise. An offline machine's rows are shown but do
// not open a dead session.
$(document).on('click', '#taskbar_workspaces_panel [data-remote-index][data-remote-roster]', function () {
	var i = parseInt($(this).attr('data-remote-index'), 10);
	var pool = (typeof jawnosWorkspaceRemotePool == 'function') ? jawnosWorkspaceRemotePool() : [];
	var group = pool[i];
	if (!group) { return; }
	var j = parseInt($(this).attr('data-remote-roster'), 10);
	var roster = (group.rosters || [])[j];
	if (!roster) { return; }
	// A live roster is only opened while its machine is online; a cached one
	// is a best-effort press, since the machine may have just come back.
	if (!roster.online && !roster.cached) { return; }
	var machine = roster.machine || null;
	var uuid = machine ? (machine.uuid || '') : '';
	var manager = machine ? (machine.manager || '') : '';
	var k = parseInt($(this).attr('data-remote-window'), 10);
	var w = (roster.windows || [])[k];
	if (w && w.share_url && typeof jawnosRemoteManagerWindow == 'function') {
		jawnosRemoteManagerWindow(w.share_url, uuid, roster.name || '', '', manager);
		return;
	}
	if (uuid || manager) {
		if (typeof jawnosRemoteManagerOpen == 'function') { jawnosRemoteManagerOpen(uuid, manager); }
	}
});

// Forget a machine's roster for a desk: drop its cache and tombstone its row.
// The desk and every other machine's roster are left alone.
$(document).on('click', '#taskbar_workspaces_panel [data-remote-forget]', function (e) {
	e.stopPropagation();
	jawnosWorkspaceRosterForget($(this).attr('data-remote-forget'),
		$(this).attr('data-remote-forget-desk'), $(this).attr('data-remote-forget-name'));
});

// Make this machine the host of a pooled desk.
$(document).on('click', '#taskbar_workspaces_panel [data-remote-host-here]', function () {
	var i = parseInt($(this).attr('data-remote-desk'), 10);
	var pool = (typeof jawnosWorkspaceRemotePool == 'function') ? jawnosWorkspaceRemotePool() : [];
	var group = pool[i];
	if (!group || !group.desk) { return; }
	var name = (typeof jawnosShellLocalHost == 'function') ? jawnosShellLocalHost().name : '';
	jawnosWorkspaceDeskRehost(group.desk, jawnosWorkspaceSignatorial(), name);
	jawnosWorkspaceWidgetPanelRebuild();
});

// Mirror another machine's hosted desk here, only on this press.
$(document).on('click', '#taskbar_workspaces_panel [data-remote-mirror]', function () {
	var i = parseInt($(this).attr('data-remote-desk'), 10);
	var pool = (typeof jawnosWorkspaceRemotePool == 'function') ? jawnosWorkspaceRemotePool() : [];
	var group = pool[i];
	if (!group || !group.desk) { return; }
	jawnosWorkspaceDeskMirror(group.desk);
	jawnosWorkspaceWidgetPanelRebuild();
});

// Put away the guest copies this machine mirrored for that desk.
$(document).on('click', '#taskbar_workspaces_panel [data-remote-unmirror]', function () {
	var i = parseInt($(this).attr('data-remote-desk'), 10);
	var pool = (typeof jawnosWorkspaceRemotePool == 'function') ? jawnosWorkspaceRemotePool() : [];
	var group = pool[i];
	if (!group || !group.desk) { return; }
	jawnosWorkspaceDeskMirrorClose(group.desk);
	jawnosWorkspaceWidgetPanelRebuild();
});

// Release a desk so another machine can claim it.
$(document).on('click', '#taskbar_workspaces_panel [data-remote-release]', function () {
	var i = parseInt($(this).attr('data-remote-desk'), 10);
	var pool = (typeof jawnosWorkspaceRemotePool == 'function') ? jawnosWorkspaceRemotePool() : [];
	var group = pool[i];
	if (!group || !group.desk) { return; }
	jawnosWorkspaceDeskRehost(group.desk, '', group.desk.host_name || '');
	jawnosWorkspaceWidgetPanelRebuild();
});

$(function () {
	if (typeof jawnosWorkspaceWidgetSync == 'function') { jawnosWorkspaceWidgetSync(); }
	// The status poll belongs to this panel, so it stops the moment the shared
	// frame closes, whichever door was used (the corner close, an outside press
	// or Escape). The interval also checks for itself on every tick.
	if (typeof jawnosTaskbarPanelClose == 'function' && !jawnosTaskbarPanelClose.jawnos_workspaces_wrapped) {
		var close_panel = jawnosTaskbarPanelClose;
		jawnosTaskbarPanelClose = function () {
			var was = (typeof jawnosTaskbarPanelOpenId != 'undefined') ? jawnosTaskbarPanelOpenId : null;
			var result = close_panel.apply(this, arguments);
			if (was == 'taskbar_workspaces_panel') { jawnosWorkspaceStatusPollStop(); }
			return result;
		};
		jawnosTaskbarPanelClose.jawnos_workspaces_wrapped = true;
	}
	// Seed the local roster cache from the house the page embedded, so a reload
	// shows a machine's last windows before its fresh row arrives.
	if (typeof jawnosWorkspaceRosterCacheMerge == 'function') { jawnosWorkspaceRosterCacheMerge(jawnosShellLayout().workspaces); }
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

// The shell layer: more than one workspace, more than one taskbar, more than
// one dock. The first pair of bars are the ones the layout always drew, and they
// keep their ids and their legacy edge settings. Every bar beyond them is a
// descriptor in the shell_layout misc setting: which workspace it belongs to,
// whether it is locked to an edge or floating, and where it stands.
//
// The bars share the desk's content for now. Every taskbar shows the same open
// windows, the same pins and the same live widget readings; every dock shows the
// same faces. What belongs to a bar alone is its place: an edge, or a floating
// box. That is the part this file owns, together with the edit-mode handle that
// drags a bar to an edge (a lock) or away from one (a float).
//
// taskbar.js calls jawnosShellApply() at the end of every jawnosBarsApply(), so
// the legacy edge rules run first and a floating bar is never pulled back.

var jawnosShell = {
	layout: null,
	syncing: false,
	drag: null,
	// a left/right taskbar from the first version is rescued to a floating one
	// once, so the legacy setting stops asking for a vertical bar
	taskbar_rescue_saved: false
};

var jawnosShellEdges = ['bottom', 'top', 'left', 'right'];
var jawnosShellSnapDistance = 48;
// An xfce-style switcher is readable with a handful of desks; seven is the
// most the widget and the menu offer.
var jawnosShellMaxWorkspaces = 7;

function jawnosShellPrimaryId(kind) {
	return kind == 'taskbar' ? 'bar-taskbar-main' : 'bar-dock-main';
}

function jawnosShellNewId(kind) {
	return 'bar-' + kind + '-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 7);
}

function jawnosShellText(text) {
	return (typeof jawnosT == 'function') ? jawnosT(text) : text;
}

// The setting rides as JSON in the layout; accept an object too, because the
// template embeds it parsed while an older or hand-set value may be text.
function jawnosShellParse(raw) {
	if (!raw) { return null; }
	if (typeof raw == 'object') { return raw; }
	if (typeof raw == 'string' && raw.length) {
		try { return JSON.parse(raw); }
		catch (e) { return null; }
	}
	return null;
}

function jawnosShellLegacyEdge(kind) {
	var value = (typeof jawnosBars != 'undefined')
		? (kind == 'taskbar' ? jawnosBars.taskbar : jawnosBars.dock)
		: 'bottom';
	return value || 'bottom';
}

// The starting layout: one workspace holding the two bars the page already has,
// on the edges their legacy settings name.
function jawnosShellSeed() {
	var taskbar_edge = jawnosShellLegacyEdge('taskbar');
	var dock_edge = jawnosShellLegacyEdge('dock');
	var taskbar = {
		id: jawnosShellPrimaryId('taskbar'), kind: 'taskbar', primary: true,
		mode: taskbar_edge == 'floating' ? 'floating' : 'edge',
		edge: taskbar_edge == 'floating' ? 'bottom' : taskbar_edge
	};
	var dock = {
		id: jawnosShellPrimaryId('dock'), kind: 'dock', primary: true,
		mode: dock_edge == 'floating' ? 'floating' : 'edge',
		edge: dock_edge == 'floating' ? 'bottom' : dock_edge
	};
	return {
		version: 1,
		active: 'ws-main',
		workspaces: [
			{ id: 'ws-main', name: 'Main', bars: [taskbar, dock] }
		]
	};
}

// Fill in anything a hand-edited or older layout leaves out. The first pair is
// always present somewhere: without a taskbar there is no menu to add one from.
function jawnosShellNormalize(layout) {
	if (!layout || typeof layout != 'object' || !Array.isArray(layout.workspaces) || !layout.workspaces.length) {
		layout = jawnosShellSeed();
	}
	layout.version = 1;
	layout.workspaces = $.grep(layout.workspaces, function (ws) {
		return ws && typeof ws == 'object';
	});
	if (!layout.workspaces.length) { layout.workspaces = jawnosShellSeed().workspaces; }
	$.each(layout.workspaces, function (i, ws) {
		if (!ws.id) { ws.id = 'ws-' + i + '-' + Date.now().toString(36); }
		if (!ws.name) { ws.name = i ? ('Workspace ' + (i + 1)) : 'Main'; }
		if (!ws.kind) { ws.kind = 'local'; }
		// The machine that hosts the desk. Empty is an unclaimed desk (the first
		// machine to open it takes it); the name is only for the panel and help.
		if (typeof ws.host != 'string') { ws.host = ''; }
		if (typeof ws.host_name != 'string') { ws.host_name = ''; }
		if (ws.room && typeof ws.room != 'object') { delete ws.room; }
		if (ws.peer && typeof ws.peer != 'object') { delete ws.peer; }
		if (!Array.isArray(ws.bars)) { ws.bars = []; }
		ws.bars = $.grep(ws.bars, function (bar) {
			return bar && typeof bar == 'object' && bar.id && (bar.kind == 'taskbar' || bar.kind == 'dock');
		});
		$.each(ws.bars, function (j, bar) {
			if (bar.mode != 'floating') { bar.mode = 'edge'; }
			if (!bar.edge || $.inArray(bar.edge, ['bottom', 'top', 'left', 'right', 'hidden']) < 0) { bar.edge = 'bottom'; }
			if (bar.kind == 'dock') {
				if ($.inArray(bar.align, ['left', 'center', 'right']) < 0) { bar.align = 'center'; }
			}
			else if (bar.mode == 'edge' && (bar.edge == 'left' || bar.edge == 'right')) {
				// a taskbar stays horizontal: an edge it cannot take becomes a float
				var vw = window.innerWidth || 1024;
				var vh = window.innerHeight || 768;
				bar.mode = 'floating';
				bar.edge = 'bottom';
				if (typeof bar.w != 'number') { bar.w = 560; }
				if (typeof bar.h != 'number') { bar.h = 44; }
				if (typeof bar.x != 'number') { bar.x = Math.max(8, Math.round((vw - bar.w) / 2)); }
				if (typeof bar.y != 'number') { bar.y = Math.max(8, Math.round((vh - bar.h) / 2)); }
			}
		});
	});
	var found = { taskbar: null, dock: null };
	$.each(layout.workspaces, function (i, ws) {
		$.each(ws.bars, function (j, bar) {
			if (bar.primary && found[bar.kind]) { bar.primary = false; }
			else if (bar.primary) { found[bar.kind] = ws; }
		});
	});
	$.each(['taskbar', 'dock'], function (i, kind) {
		if (found[kind]) { return; }
		var edge = jawnosShellLegacyEdge(kind);
		layout.workspaces[0].bars.unshift({
			id: jawnosShellPrimaryId(kind), kind: kind, primary: true,
			mode: edge == 'floating' ? 'floating' : 'edge',
			edge: edge == 'floating' ? 'bottom' : edge
		});
	});
	var active = null;
	$.each(layout.workspaces, function (i, ws) { if (ws.id == layout.active) { active = ws; } });
	if (!active) { layout.active = layout.workspaces[0].id; }
	return layout;
}

// This machine's own name in the house record: the signatorial it writes as,
// and the name the person sees for it.
function jawnosShellLocalHost() {
	return {
		sig: (typeof signatorial != 'undefined') ? String(signatorial) : '',
		name: (typeof jawnos_bar_settings != 'undefined' && jawnos_bar_settings && jawnos_bar_settings.machine_hostname)
			? String(jawnos_bar_settings.machine_hostname)
			: ''
	};
}

// The house's copy of the workspaces: the row every machine reads, written
// with device 'all'. Null when the house has never saved one. A copy, so a
// caller normalizing the desks cannot rewrite the setting it was handed.
function jawnosShellHouse() {
	var raw = (typeof jawnos_bar_settings != 'undefined' && jawnos_bar_settings) ? jawnos_bar_settings.house_workspace : null;
	var parsed = jawnosShellParse(raw);
	return parsed ? JSON.parse(JSON.stringify(parsed)) : null;
}

function jawnosShellLayout() {
	if (!jawnosShell.layout) {
		var local = (typeof jawnos_bar_settings != 'undefined' && jawnos_bar_settings) ? jawnos_bar_settings.shell_layout : null;
		var local_layout = jawnosShellParse(local);
		// The desktops and their bars are the house's; which desk is in front is
		// this machine's own and stays in the local copy.
		var house = jawnosShellHouse();
		var source = (house && Array.isArray(house.workspaces) && house.workspaces.length)
			? JSON.parse(JSON.stringify(house)) : null;
		jawnosShell.layout = jawnosShellNormalize(source || local_layout || jawnosShellSeed());
		if (local_layout && local_layout.active) { jawnosShell.layout.active = local_layout.active; }
		if (local_layout && local_layout.active_pick) { jawnosShell.layout.active_pick = 1; }
		jawnosShellNormalize(jawnosShell.layout);
		// Each machine owns its first desk: opening a page without an explicit
		// choice lands on a desk this machine hosts (or an unclaimed one), never
		// on the shared Main another machine is using. A remote desk stays in
		// addition, one switch away, and a desk the person picked stays in front.
		if (!(local_layout && local_layout.active && local_layout.active_pick)) {
			var own_sig = jawnosShellLocalHost().sig;
			var front = null;
			var hosted = null;
			var free = null;
			$.each(jawnosShell.layout.workspaces, function (i, ws) {
				if (ws.id == jawnosShell.layout.active) { front = ws; }
				if (ws.kind != 'peer' && own_sig && String(ws.host || '') == own_sig && !hosted) { hosted = ws; }
				if (ws.kind != 'peer' && !ws.host && !free) { free = ws; }
			});
			if (hosted && (!front || String(front.host || '') != own_sig)) {
				jawnosShell.layout.active = hosted.id;
			}
			else if (front && front.host && own_sig && String(front.host) != own_sig) {
				if (hosted) { jawnosShell.layout.active = hosted.id; }
				else if (free) { jawnosShell.layout.active = free.id; }
			}
		}
		// The primary pair's place is the house's too. Seed the legacy per-machine
		// settings from it, or jawnosShellPrimarySync would compare the house edge
		// with this machine's old taskbar_position and rewrite the shared place on
		// every load.
		if (source && typeof jawnosBars != 'undefined' && jawnosBars) {
			$.each(jawnosShell.layout.workspaces, function (i, ws) {
				$.each(ws.bars, function (j, bar) {
					if (!bar.primary) { return; }
					jawnosBars[bar.kind] = (bar.mode == 'floating') ? 'floating' : (bar.edge || 'bottom');
				});
			});
		}
		// What the house already holds, so a desk switch (which changes only the
		// local active desk) does not post the whole row again, and the first save
		// of a load does not repost every unchanged desk.
		if (source) {
			jawnosShell.house_struct = JSON.stringify({ version: 1, workspaces: jawnosShell.layout.workspaces });
			jawnosShell.desk_sent = {};
			$.each(jawnosShell.layout.workspaces, function (i, ws) {
				if (!ws || !ws.id) { return; }
				ws.order = i;
				jawnosShell.desk_sent[ws.id] = JSON.stringify(ws);
			});
		}
	}
	jawnosShellNormalize(jawnosShell.layout);
	return jawnosShell.layout;
}

// The house copy: identical to the layout except that the desk in front is not
// shared, and every desk carries the machine that hosts it.
function jawnosShellHouseRecord() {
	var layout = jawnosShellLayout();
	var house = JSON.parse(JSON.stringify(layout));
	delete house.active;
	house.version = 1;
	house.updated = Date.now();
	house.signatorial = jawnosShellLocalHost().sig;
	delete house.active_pick;
	return house;
}

function jawnosShellHouseSave() {
	var layout = jawnosShellLayout();
	// Write one desk at a time when the roster layer is present: the server
	// merges that desk into the house row, so two hosts on different desks
	// cannot overwrite each other. A desk hosted by another online machine is
	// skipped: its windows are the host's, and this machine has only the copy it
	// read at load.
	if (typeof jawnosWorkspaceDeskPush == 'function') {
		if (!jawnosShell.desk_sent) { jawnosShell.desk_sent = {}; }
		$.each(layout.workspaces || [], function (i, ws) {
			if (!ws || !ws.id || ws.kind == 'peer') { return; }
			if (typeof jawnosWorkspaceDeskRemote == 'function' && jawnosWorkspaceDeskRemote(ws)) { return; }
			// The layout owns the desk and its bars; the roster route owns the
			// windows. Never send a copy of either roster here: a bar-layout write
			// from another machine must not erase a desk's per-machine rosters.
			var desk = $.extend(true, {}, ws);
			delete desk.windows;
			delete desk.rosters;
			desk.order = i;
			var json = JSON.stringify(desk);
			if (jawnosShell.desk_sent[ws.id] === json) { return; }
			jawnosShell.desk_sent[ws.id] = json;
			jawnosWorkspaceDeskPush(desk, false);
		});
		return;
	}
	// The whole-row fallback for a page that predates the per-desk route. Only a
	// change to the desks or their bars is written; a desk switch is local.
	var struct = JSON.stringify({ version: 1, workspaces: layout.workspaces });
	if (jawnosShell.house_struct === struct) { return; }
	jawnosShell.house_struct = struct;
	var house = jawnosShellHouseRecord();
	var text = JSON.stringify(house);
	if (typeof jawnos_bar_settings != 'undefined' && jawnos_bar_settings) { jawnos_bar_settings.house_workspace = house; }
	if (typeof jawnosTaskbarSave == 'function') { jawnosTaskbarSave('workspace_house', text, 'all'); }
}

function jawnosShellSave() {
	var layout = jawnosShellLayout();
	var text = JSON.stringify(layout);
	if (typeof jawnos_bar_settings != 'undefined' && jawnos_bar_settings) { jawnos_bar_settings.shell_layout = text; }
	if (typeof jawnosTaskbarSave == 'function') { jawnosTaskbarSave('shell_layout', text); }
	jawnosShellHouseSave();
}

function jawnosShellActiveWorkspace() {
	var layout = jawnosShellLayout();
	var active = null;
	$.each(layout.workspaces, function (i, ws) { if (ws.id == layout.active) { active = ws; } });
	return active || layout.workspaces[0];
}

// The workspace and descriptor a bar id names, or null.
function jawnosShellBarFound(id) {
	if (!id) { return null; }
	var layout = jawnosShellLayout();
	var active = jawnosShellActiveWorkspace();
	// A desk may name the page's own primary ids (the phone's local desk does)
	// while the first desk also names them. The desk in front owns the id: the
	// bar it names is the one on the glass, not the copy another desk left.
	if (active) {
		var foundActive = null;
		$.each(active.bars || [], function (j, bar) {
			if (bar.id == id && !foundActive) { foundActive = { workspace: active, bar: bar }; }
		});
		if (foundActive) { return foundActive; }
	}
	var found = null;
	$.each(layout.workspaces, function (i, ws) {
		$.each(ws.bars, function (j, bar) {
			if (bar.id == id && !found) { found = { workspace: ws, bar: bar }; }
		});
	});
	return found;
}

function jawnosShellBarGet(id) {
	var found = jawnosShellBarFound(id);
	return found ? found.bar : null;
}

function jawnosShellBarIsPrimary(id) {
	if (!id) { return false; }
	// The page's own pair always wears the primary ids; every added bar gets a
	// generated id. A house layout may name those ids on more than one desk
	// (the phone's local desk and the first desk both do), and only one of the
	// descriptors can stay flagged primary, so the id is what names the bar
	// actually on the glass.
	if (id == jawnosShellPrimaryId('taskbar') || id == jawnosShellPrimaryId('dock')) { return true; }
	var bar = jawnosShellBarGet(id);
	return !!(bar && bar.primary);
}

function jawnosShellBarEl(id) {
	return $('.jawnos_bar').filter(function () { return $(this).attr('data-bar-id') == id; }).first();
}

// The two bars the template drew keep their ids and their legacy settings; the
// shell only names them so the rest of this file can find them.
function jawnosShellMarkPrimary() {
	var taskbar = $('#taskbar');
	if (taskbar.length) {
		taskbar.addClass('jawnos_bar jawnos_taskbar')
			.attr('data-bar-kind', 'taskbar')
			.attr('data-bar-primary', '1')
			.attr('data-bar-id', jawnosShellPrimaryId('taskbar'));
	}
	var dock = $('#pseudonym_home');
	if (dock.length) {
		dock.addClass('jawnos_bar jawnos_dock')
			.attr('data-bar-kind', 'dock')
			.attr('data-bar-primary', '1')
			.attr('data-bar-id', jawnosShellPrimaryId('dock'));
	}
}

// The drag handle: the bar's own grip, on its left edge, shown only while that
// kind of bar is in edit mode (the CSS reads taskbar_edit / dock_edit).
function jawnosShellHandleEnsure(el) {
	el = $(el);
	if (!el.length || el.children('.jawnos_bar_handle').length) { return; }
	var hint = jawnosShellText('Drag this bar: drop it on an edge to lock it there, or anywhere else to float it');
	var handle = $('<span class="jawnos_bar_handle" role="button" tabindex="0"></span>')
		.attr('hint', hint)
		.attr('aria-label', hint)
		.text('⠿');
	el.prepend(handle);
}

// Build the DOM for a descriptor that has none yet. The first pair is already in
// the page; every other bar is a small, fixed arrangement of the same slots the
// primary bar carries, filled by the sync passes below.
function jawnosShellBarBuild(desc, workspace) {
	if (desc.primary || jawnosShellBarEl(desc.id).length) { return; }
	var el;
	if (desc.kind == 'taskbar') {
		el = $('<div class="jawnos_bar jawnos_taskbar theme_surface_soft" data-bar-kind="taskbar" data-bar-primary="0"></div>');
		el.append('<span class="taskbar_windows" data-role="windows"></span>');
		el.append('<span class="taskbar_widgets" data-role="widgets"></span>');
		el.append('<span class="taskbar_pins" data-role="pins"></span>');
		// The start and lock buttons are the page's own; each added bar gets a
		// copy so a desk is never left without a way to open an app.
		el.append('<span class="taskbar_icons" data-role="icons"></span>');
		el.append('<span class="taskbar_clock" data-role="clock"></span>');
	}
	else {
		el = $('<div class="jawnos_bar jawnos_dock theme_surface" data-bar-kind="dock" data-bar-primary="0"></div>');
		el.append('<span class="pseudonym_bar"></span>');
	}
	el.attr('data-bar-id', desc.id)
		.attr('data-workspace', workspace.id)
		.addClass('jawnos_workspace_off');
	$('body').append(el);
	jawnosShellHandleEnsure(el);
}

// Put a bar where its descriptor says: an edge (the lock) or a floating box.
// The first pair's edge placement stays with the legacy CSS and the dock's own
// free-space maths; only a floating first pair is placed here, and the dock's
// finder is wrapped at the foot of this file to leave it alone.
function jawnosShellPlace(el, desc) {
	var mode = desc.mode == 'floating' ? 'floating' : 'edge';
	var edge = desc.edge || 'bottom';
	var align = desc.kind == 'dock' ? (desc.align || 'center') : '';
	el.attr('data-bar-mode', mode);
	el.attr('data-edge', mode == 'floating' ? 'floating' : edge);
	if (align) { el.attr('align', align); }
	else { el.removeAttr('align'); }
	// the first pair keeps its own placement: the legacy CSS (taskbar) and the
	// dock's free-space maths own their edge, and clearing it here would undo
	// the left the dock's finder just wrote (and the tuck it just took)
	if (jawnosShellBarIsPrimary(desc.id) && mode == 'edge') {
		el.attr('position', edge);
		// a row dock can sit at the left, centre or right of its edge: the finder
		// has just centred it, so only the two off-centre cases need moving
		if (desc.kind == 'dock' && (edge == 'top' || edge == 'bottom')) {
			if (align == 'left') { el.css({ left: '8px', right: 'auto' }); }
			else if (align == 'right') { el.css({ left: 'auto', right: '8px' }); }
			else { el.css({ right: 'auto' }); }
		}
		return;
	}
	el.css({ left: '', right: '', top: '', bottom: '', width: '', height: '', transform: '' });
	if (mode == 'floating') {
		var vw = $(window).width() || 1024;
		var vh = $(window).height() || 768;
		var w = Math.min(parseInt(desc.w, 10) || (desc.kind == 'taskbar' ? 560 : 360), vw);
		var h = Math.min(parseInt(desc.h, 10) || (desc.kind == 'taskbar' ? 44 : 120), vh);
		var x = (typeof desc.x == 'number') ? desc.x : Math.max(8, (vw - w) / 2);
		var y = (typeof desc.y == 'number') ? desc.y : Math.max(8, (vh - h) / 2);
		// A box placed on a larger screen must still fit this one: keep it wholly
		// on screen instead of letting its right or bottom edge run past the glass.
		x = Math.min(Math.max(0, x), Math.max(0, vw - w));
		y = Math.min(Math.max(0, y), Math.max(0, vh - h));
		el.attr('position', 'floating');
		el.css({
			left: x + 'px',
			top: y + 'px',
			right: 'auto',
			bottom: 'auto',
			width: w + 'px',
			height: h + 'px'
		});
		return;
	}
	el.attr('position', edge);
	// the first pair keeps its own placement; the CSS owns both of them
	if (jawnosShellBarIsPrimary(desc.id)) { return; }
}

// The primary descriptors follow the legacy position settings, which the context
// menu, the configure panel and a drag all still write. A change keeps the saved
// layout in step without a settings write on every layout pass.
function jawnosShellPrimarySync() {
	if (typeof jawnosBars == 'undefined') { return; }
	var changed = false;
	$.each([['taskbar', jawnosBars.taskbar], ['dock', jawnosBars.dock]], function (i, pair) {
		var desc = jawnosShellBarGet(jawnosShellPrimaryId(pair[0]));
		if (!desc) { return; }
		var edge = pair[1] || 'bottom';
		// a taskbar is horizontal: a legacy left/right setting becomes a float
		if (pair[0] == 'taskbar' && (edge == 'left' || edge == 'right')) {
			edge = 'floating';
			if (jawnosBars.taskbar != 'floating') {
				jawnosBars.taskbar = 'floating';
				if (!jawnosShell.taskbar_rescue_saved) {
					jawnosShell.taskbar_rescue_saved = true;
					if (typeof jawnosTaskbarSave == 'function') { jawnosTaskbarSave('taskbar_position', 'floating'); }
				}
			}
		}
		if (edge == 'floating') {
			if (desc.mode != 'floating') { desc.mode = 'floating'; changed = true; }
		}
		else if (desc.mode != 'edge' || desc.edge != edge) {
			desc.mode = 'edge';
			desc.edge = edge;
			changed = true;
		}
	});
	if (changed) { jawnosShellSave(); }
}

function jawnosShellApply() {
	var layout = jawnosShellLayout();
	jawnosShellMarkPrimary();
	jawnosShellPrimarySync();
	var active = jawnosShellActiveWorkspace();
	// draw every bar of every workspace once; switching then only toggles them
	$.each(layout.workspaces, function (i, ws) {
		$.each(ws.bars, function (j, desc) {
			jawnosShellBarBuild(desc, ws);
		});
	});
	$('.jawnos_bar').each(function () {
		var el = $(this);
		var found = jawnosShellBarFound(el.attr('data-bar-id'));
		if (!found) {
			// a descriptor that was removed takes its bar with it; the first pair
			// always stays because normalize() puts it back
			if (el.attr('data-bar-primary') != '1') { el.remove(); }
			return;
		}
		el.attr('data-workspace', found.workspace.id);
		el.toggleClass('jawnos_workspace_off', found.workspace.id != active.id);
		jawnosShellHandleEnsure(el);
		if (found.workspace.id == active.id) { jawnosShellPlace(el, found.bar); }
	});
	// The switcher's own reading follows the active desk; the extra bars copy
	// the first one's widgets, so it is painted before they are cloned.
	if (typeof jawnosWorkspaceWidgetSync == 'function') { jawnosWorkspaceWidgetSync(); }
	// JawnOS desks are the workspaces: keep the native Sway workspace and the
	// JawnOS page on the desk in front.
	if (typeof jawnosSwayDeskSync == 'function') { jawnosSwayDeskSync(active); }
	if (!jawnosShell.syncing) {
		jawnosShellTaskbarSync();
		jawnosShellDockSync();
	}
}

// Every extra taskbar reads the desk once. The window tiles are rebuilt by the
// taskbar's own displayer into each bar's list; the widgets, pins and clock are
// copied from the first bar (the pollers keep that one current).
function jawnosShellTaskbarSync() {
	if (jawnosShell.syncing || typeof taskbarDisplayer != 'function') { return; }
	var primary = $('#taskbar');
	if (!primary.length) { return; }
	jawnosShell.syncing = true;
	try {
		$('.jawnos_taskbar').not('#taskbar').each(function () {
			var el = $(this);
			var pins = el.children('[data-role="pins"]');
			pins.empty();
			primary.children('.taskbar_pin').each(function () {
				var copy = $(this).clone(true).removeAttr('id');
				pins.append(copy);
			});
			var widgets = el.children('[data-role="widgets"]');
			widgets.empty();
			primary.children('.taskbar_widget').each(function () {
				var copy = $(this).clone(true).removeAttr('id');
				widgets.append(copy);
			});
			var icons = el.children('[data-role="icons"]');
			icons.empty();
			primary.children('#taskbar_icons').children('img').each(function () {
				var source = $(this);
				var copy = source.clone(true).removeAttr('id');
				// The copies answer through their own classes; the ids stay on the
				// page's own buttons.
				if (this.id == 'start_menu_toggle') { copy.addClass('start_menu_toggle_copy'); }
				if (this.id == 'lock_session') { copy.addClass('lock_session_copy'); }
				copy.css('display', source.css('display'));
				icons.append(copy);
			});
			el.children('[data-role="clock"]').html(primary.children('[data-role="clock"]').html());
			var windows = el.children('[data-role="windows"]');
			taskbarDisplayer(windows);
			// the first bar's state pass only visits the first bar: mark the
			// copies' tiles so the front window still reads as the front one
			var top = (typeof topWindow == 'function') ? topWindow() : null;
			windows.find('.window_toggle').each(function () {
				var tile = $(this);
				var app = tile.attr('app');
				var win = $('.wind[app="' + app + '"]');
				tile.removeAttr('state');
				if (win.length && win.is(':visible')) { tile.attr('state', (app == top) ? 'active' : 'open'); }
			});
		});
	}
	finally { jawnosShell.syncing = false; }
}

// An extra dock shows the first dock's faces. Its listeners are the delegated
// ones (a face press, its menu), so the copy stays live without its own render.
function jawnosShellDockSync() {
	var source = $('#pseudonym_bar');
	if (!source.length) { return; }
	$('.jawnos_dock').not('#pseudonym_home').each(function () {
		var row = $(this).children('.pseudonym_bar');
		if (!row.length) { return; }
		row.html(source.html());
		// the copy must not repeat the first dock's ids, and a side dock's faces
		// carry inline positions that belong to that edge alone
		row.find('[id]').removeAttr('id');
		row.find('.pseudonym').css({ position: '', left: '', top: '', right: '', bottom: '' });
	});
}

// ---- workspaces -----------------------------------------------------------
// Each workspace is a desktop: its own bars, its own windows and its own
// piles. This file owns the layout and the bars; shell_workspaces.js owns the
// windows and the switcher widget.
function jawnosShellWorkspaceRows(context) {
	var layout = jawnosShellLayout();
	var active = jawnosShellActiveWorkspace();
	context.append($('<div class="taskbar_context_label"></div>').text(jawnosShellText('Workspaces')));
	$.each(layout.workspaces, function (i, ws) {
		var name = ws.name;
		if (ws.kind == 'peer') { name += ' — ' + jawnosShellText('Remote'); }
		else if (ws.kind == 'room') { name += ' — ' + jawnosShellText('Saved'); }
		var row = $('<div class="taskbar_context_selection" act="shell_ws"></div>')
			.attr('val', ws.id)
			.append($('<span></span>').text(name))
			.append('<span class="taskbar_context_check">' + (ws.id == active.id ? '✓' : '') + '</span>');
		context.append(row);
	});
	if (layout.workspaces.length < jawnosShellMaxWorkspaces) {
		context.append('<div class="taskbar_context_selection" act="shell_ws_add">' + jawnosShellText('Add workspace') + '</div>');
	}
	else {
		context.append($('<div class="taskbar_context_label"></div>').text(jawnosShellText('Seven workspaces is the most')));
	}
	// The first workspace owns the page's own bars and can never go; any other
	// one can, and its windows move to the first rather than vanish.
	if (layout.workspaces.length > 1 && active && active.id != layout.workspaces[0].id
		&& (typeof jawnosWorkspaceDeskMine != 'function' || jawnosWorkspaceDeskMine(active))) {
		context.append('<div class="taskbar_context_selection" act="shell_ws_remove">' + jawnosShellText('Remove this workspace') + '</div>');
	}
}

// Switching a desk hides the windows of the one being left and shows the ones
// this desk had on screen. jawnosWorkspaceApplyWindows owns that pass; the bar
// layout follows it, and the window list is rebuilt from what is now on screen.
function jawnosShellWorkspaceSet(id) {
	var layout = jawnosShellLayout();
	var found = null;
	$.each(layout.workspaces, function (i, ws) { if (ws.id == id) { found = ws; } });
	if (!found) { return; }
	layout.active = id;
	layout.active_pick = 1;
	jawnosShellSave();
	// A desk that stands for a peer opens that peer's own live Manager; the
	// local desk stays as the way back.
	if (found.kind == 'peer' && found.peer && typeof jawnosRemoteManagerOpen == 'function') {
		jawnosRemoteManagerOpen(found.peer.uuid || '', found.peer.manager || '');
	}
	if (typeof jawnosWorkspaceApplyWindows == 'function') { jawnosWorkspaceApplyWindows(); }
	jawnosShellApply();
	// A desk whose host is another online machine is mirrored; an unclaimed or
	// offline-hosted desk with a roster can be taken over here.
	if (typeof jawnosWorkspaceDeskEnter == 'function') { jawnosWorkspaceDeskEnter(found); }
	// The desk just left is parked: saved and closed, so its hidden windows
	// stop spending the machine while this desk is in front.
	if (typeof jawnosWorkspaceParkAway == 'function') { jawnosWorkspaceParkAway(); }
	if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
	// the first dock has just rebuilt its window faces; the added ones copy it
	if (typeof jawnosShellDockSync == 'function') { jawnosShellDockSync(); }
	if (typeof jawnosWorkspaceWidgetSync == 'function') { jawnosWorkspaceWidgetSync(); }
}

// A new desk inherits the places of the bars on the desk in front: an edge,
// its anchor, or a floating box, and the same size. Only the ids are new and
// the primary flag is left behind, so the page's own pair stays the one every
// other bar is copied from.
function jawnosShellWorkspaceCloneBars(source) {
	var bars = [];
	$.each((source && source.bars) || [], function (i, bar) {
		if (!bar || (bar.kind != 'taskbar' && bar.kind != 'dock')) { return; }
		var copy = {
			id: jawnosShellNewId(bar.kind),
			kind: bar.kind,
			mode: bar.mode == 'floating' ? 'floating' : 'edge',
			edge: bar.edge || 'bottom'
		};
		if (bar.kind == 'dock') { copy.align = bar.align || 'center'; }
		if (copy.mode == 'floating') {
			$.each(['x', 'y', 'w', 'h'], function (k, key) {
				if (typeof bar[key] == 'number') { copy[key] = bar[key]; }
			});
		}
		bars.push(copy);
	});
	return bars;
}

// Add a desk. `kind` names the source a later layer will fill: a local desk, a
// room recalled from the console, or a peer's Manager. `extra` carries its name
// and its room/peer record. The cap is shared by the widget, the menu and this
// function.
function jawnosShellWorkspaceAdd(kind, extra) {
	var layout = jawnosShellLayout();
	if (layout.workspaces.length >= jawnosShellMaxWorkspaces) { return null; }
	var n = layout.workspaces.length + 1;
	var local = jawnosShellLocalHost();
	var ws = {
		id: 'ws-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 6),
		name: 'Workspace ' + n,
		kind: kind || 'local',
		host: local.sig,
		host_name: local.name,
		bars: jawnosShellWorkspaceCloneBars(jawnosShellActiveWorkspace())
	};
	if (extra) {
		if (extra.name) { ws.name = extra.name; }
		if (extra.kind) { ws.kind = extra.kind; }
		if (extra.room) { ws.room = extra.room; }
		if (extra.peer) { ws.peer = extra.peer; }
	}
	// A source desk always carries the page's pair, but a hand-set layout can
	// leave one bare. A new desk still gets the taskbar and dock the person
	// chose in misc settings, not an empty glass or a hard-coded float.
	if (!ws.bars.length) {
		ws.bars = jawnosShellWorkspaceCloneBars(jawnosShellSeed().workspaces[0]);
	}
	layout.workspaces.push(ws);
	layout.active = ws.id;
	jawnosShellSave();
	if (typeof jawnosWorkspaceApplyWindows == 'function') { jawnosWorkspaceApplyWindows(); }
	jawnosShellApply();
	if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
	if (typeof jawnosShellDockSync == 'function') { jawnosShellDockSync(); }
	if (typeof jawnosWorkspaceWidgetSync == 'function') { jawnosWorkspaceWidgetSync(); }
	return ws;
}

function jawnosShellWorkspaceRemove(id) {
	var layout = jawnosShellLayout();
	if (layout.workspaces.length <= 1) { return; }
	var at = -1;
	$.each(layout.workspaces, function (i, ws) { if (ws.id == id) { at = i; } });
	// The first desk owns the page's own bars: removing it would take the menu
	// that adds workspaces with it.
	if (at <= 0) { return; }
	var going = layout.workspaces[at];
	if ($.grep(going.bars || [], function (bar) { return bar && bar.primary; }).length) { return; }
	// A desk hosted by another machine - online or merely away - is not this
	// machine's to remove from the house.
	if (typeof jawnosWorkspaceDeskMine == 'function' && !jawnosWorkspaceDeskMine(going)) { return; }
	var keep = layout.workspaces[0].id;
	$('.wind').each(function () {
		var win = $(this);
		if (win.attr('workspace') == going.id) { win.attr('workspace', keep); }
		// A window shown on several desks drops only this one; one with no desk
		// left falls back to the first. The primary follows the set.
		var ids = (typeof jawnosWorkspaceWindowIds == 'function') ? jawnosWorkspaceWindowIds(win) : null;
		if (ids && $.inArray(going.id, ids) >= 0) {
			ids = $.grep(ids, function (other) { return other != going.id; });
			if (!ids.length) { ids = [keep]; }
			if ($.inArray(win.attr('workspace'), ids) < 0) { win.attr('workspace', ids[0]); }
			if (ids.length > 1) { win.attr('workspaces', ids.join(' ')); }
			else { win.removeAttr('workspaces'); }
		}
	});
	layout.workspaces.splice(at, 1);
	if (layout.active == id) { layout.active = keep; }
	jawnosShellSave();
	// The desk leaves the house row too, so no other machine keeps showing it.
	if (typeof jawnosWorkspaceDeskRemove == 'function') { jawnosWorkspaceDeskRemove(id); }
	if (typeof jawnosWorkspaceApplyWindows == 'function') { jawnosWorkspaceApplyWindows(); }
	jawnosShellApply();
	if (typeof taskbarDisplayer == 'function') { taskbarDisplayer(); }
	// the first dock has just rebuilt its window faces; the added ones copy it
	if (typeof jawnosShellDockSync == 'function') { jawnosShellDockSync(); }
	if (typeof jawnosWorkspaceWidgetSync == 'function') { jawnosWorkspaceWidgetSync(); }
}

// ---- adding, moving and removing a bar ------------------------------------
function jawnosShellFreeEdge(workspace, kind) {
	var used = {};
	// a taskbar only has two edges it can take; a dock can use all four
	var edges = kind == 'taskbar' ? ['bottom', 'top'] : jawnosShellEdges;
	$.each(workspace.bars, function (i, bar) {
		if (bar.kind == kind && bar.mode != 'floating') { used[bar.edge] = 1; }
	});
	for (var i = 0; i < edges.length; i++) {
		if (!used[edges[i]]) { return edges[i]; }
	}
	return null;
}

function jawnosShellBarAdd(kind) {
	kind = kind == 'dock' ? 'dock' : 'taskbar';
	var workspace = jawnosShellActiveWorkspace();
	var desc = { id: jawnosShellNewId(kind), kind: kind, mode: 'edge', edge: jawnosShellFreeEdge(workspace, kind) };
	if (kind == 'dock') { desc.align = 'center'; }
	if (!desc.edge) {
		desc.mode = 'floating';
		desc.edge = 'bottom';
		desc.w = kind == 'taskbar' ? 560 : 360;
		desc.h = kind == 'taskbar' ? 44 : 120;
		desc.x = Math.max(8, ($(window).width() - desc.w) / 2);
		desc.y = Math.max(8, ($(window).height() - desc.h) / 2 + (workspace.bars.length * 24));
	}
	workspace.bars.push(desc);
	jawnosShellSave();
	jawnosShellApply();
}

function jawnosShellBarRemove(id) {
	var found = jawnosShellBarFound(id);
	if (!found || jawnosShellBarIsPrimary(found.bar.id)) { return; }
	var workspace = found.workspace;
	// never leave a workspace with no bar at all: its menu is the only way back
	if (workspace.bars.length <= 1) { return; }
	workspace.bars = $.grep(workspace.bars, function (bar) { return bar.id != id; });
	jawnosShellSave();
	var el = jawnosShellBarEl(id);
	if (el.length) { el.remove(); }
	jawnosShellApply();
}

function jawnosShellBarEdgeSet(id, edge) {
	var found = jawnosShellBarFound(id);
	if (!found) { return; }
	// a taskbar stays horizontal: left and right are not edges it can take
	if (found.bar.kind == 'taskbar' && (edge == 'left' || edge == 'right')) { edge = 'floating'; }
	if (edge == 'floating') {
		found.bar.mode = 'floating';
		found.bar.w = found.bar.w || (found.bar.kind == 'taskbar' ? 560 : 360);
		found.bar.h = found.bar.h || (found.bar.kind == 'taskbar' ? 44 : 120);
		found.bar.x = (typeof found.bar.x == 'number') ? found.bar.x : Math.max(8, ($(window).width() - found.bar.w) / 2);
		found.bar.y = (typeof found.bar.y == 'number') ? found.bar.y : Math.max(8, ($(window).height() - found.bar.h) / 2);
	}
	else {
		found.bar.mode = 'edge';
		found.bar.edge = edge;
		if (found.bar.kind == 'dock') { found.bar.align = found.bar.align || 'center'; }
	}
	if (jawnosShellBarIsPrimary(found.bar.id)) {
		var key = found.bar.kind == 'taskbar' ? 'taskbar' : 'dock';
		jawnosBars[key] = edge;
		jawnosTaskbarSave(key == 'taskbar' ? 'taskbar_position' : 'dock_position', edge);
		jawnosBarsApply();
		return;
	}
	jawnosShellSave();
	jawnosShellApply();
}

// ---- the drag handle ------------------------------------------------------
// A taskbar is horizontal, so only the top and bottom edges can take it: a
// pointer beside the left or right edge must leave it floating, not turn it into
// a vertical bar. A dock can take any edge.
function jawnosShellSnapEdge(x, y, kind, el) {
	var w = $(window).width();
	var h = $(window).height();
	// a taskbar is judged by the pointer's height: its full-width box is always
	// beside the left and right edges, which it must never take
	var near = {
		top: y,
		bottom: h - y
	};
	if (kind != 'taskbar') {
		// a dock is judged by its own box, so a tall row grabbed by its middle
		// still reads as sitting on the bottom edge
		if (el && el.length) {
			var rect = el[0].getBoundingClientRect();
			near.top = rect.top;
			near.bottom = h - rect.bottom;
			near.left = rect.left;
			near.right = w - rect.right;
		}
		else {
			near.left = x;
			near.right = w - x;
		}
	}
	var edge = null;
	var distance = jawnosShellSnapDistance + 1;
	$.each(near, function (name, value) {
		if (value <= jawnosShellSnapDistance && value < distance) { edge = name; distance = value; }
	});
	return edge;
}

// Where a dragged bar would land. A dock already near the bottom or top edge
// also answers how it would sit along that edge: at its left, its centre or its
// right. A dock that is near the edge but at none of those anchors is left free
// to float; that is what makes a dropped box stay where the person put it.
function jawnosShellSnapFor(kind, x, y, el) {
	var edge = jawnosShellSnapEdge(x, y, kind, el);
	var align = '';
	if (kind == 'dock' && (edge == 'top' || edge == 'bottom') && el && el.length) {
		var rect = el[0].getBoundingClientRect();
		var vw = $(window).width();
		var centre = rect.left + (rect.width / 2);
		if (rect.left <= jawnosShellSnapDistance) { align = 'left'; }
		else if (rect.right >= vw - jawnosShellSnapDistance) { align = 'right'; }
		else if (Math.abs(centre - (vw / 2)) <= jawnosShellSnapDistance) { align = 'center'; }
		else { edge = null; }
	}
	return { edge: edge, align: align };
}

function jawnosShellSnapShow(edge, align) {
	var preview = $('#jawnos_snap_preview');
	if (!preview.length) {
		preview = $('<div id="jawnos_snap_preview" class="jawnos_snap_preview"></div>').appendTo('body');
	}
	if (!edge) { preview.removeClass('on').removeAttr('edge').removeAttr('align').css({ left: '', right: '', width: '' }); return; }
	preview.attr('edge', edge).addClass('on').removeAttr('align').css({ left: '', right: '', width: '' });
	// a dock's anchor is drawn as a shorter strip at the part of the edge it
	// would take; a taskbar or a side dock keeps the full edge strip
	if (align == 'left') { preview.attr('align', align).css({ left: '0px', right: 'auto', width: '30%' }); }
	else if (align == 'right') { preview.attr('align', align).css({ left: 'auto', right: '0px', width: '30%' }); }
	else if (align == 'center') { preview.attr('align', align).css({ left: '35%', right: 'auto', width: '30%' }); }
}

function jawnosShellDragStart(x, y, handle) {
	var el = $(handle).closest('.jawnos_bar');
	var desc = jawnosShellBarGet(el.attr('data-bar-id'));
	if (!el.length || !desc) { return; }
	var rect = el[0].getBoundingClientRect();
	jawnosShell.drag = {
		el: el,
		id: desc.id,
		kind: desc.kind,
		x0: x,
		y0: y,
		rect: { left: rect.left, top: rect.top, width: rect.width, height: rect.height },
		moved: false,
		edge: null,
		align: ''
	};
	$('body').addClass('jawnos_bar_dragging');
}

function jawnosShellDragMove(x, y) {
	var drag = jawnosShell.drag;
	if (!drag) { return; }
	if (!drag.moved) {
		if ((Math.abs(x - drag.x0) + Math.abs(y - drag.y0)) < 4) { return; }
		drag.moved = true;
		drag.el.addClass('jawnos_bar_dragging').attr('data-bar-mode', 'floating').attr('position', 'floating');
	}
	var vw = $(window).width();
	var vh = $(window).height();
	var w = Math.min(drag.rect.width, vw);
	var h = Math.min(drag.rect.height, vh);
	var left = Math.max(0, Math.min(drag.rect.left + (x - drag.x0), vw - w));
	var top = Math.max(0, Math.min(drag.rect.top + (y - drag.y0), vh - h));
	drag.el.css({
		left: left + 'px',
		top: top + 'px',
		right: 'auto',
		bottom: 'auto',
		width: w + 'px',
		height: h + 'px',
		transform: ''
	});
	var snap = jawnosShellSnapFor(drag.kind, x, y, drag.el);
	drag.edge = snap.edge;
	drag.align = snap.align;
	jawnosShellSnapShow(drag.edge, drag.align);
}

function jawnosShellDragEnd() {
	var drag = jawnosShell.drag;
	if (!drag) { return; }
	jawnosShell.drag = null;
	$('body').removeClass('jawnos_bar_dragging');
	drag.el.removeClass('jawnos_bar_dragging');
	jawnosShellSnapShow(null);
	if (!drag.moved) { return; }
	var found = jawnosShellBarFound(drag.id);
	if (!found) { return; }
	var desc = found.bar;
	if (drag.edge) {
		// dropped near an edge: the bar locks there, so the edge owns it again
		desc.mode = 'edge';
		desc.edge = drag.edge;
		// a dock on the top or bottom edge keeps the anchor the drop chose; any
		// other lock is centred along the edge's own axis
		if (desc.kind == 'dock') {
			desc.align = (drag.edge == 'top' || drag.edge == 'bottom') ? (drag.align || 'center') : 'center';
		}
		desc.x = desc.y = desc.w = desc.h = undefined;
		// the drag left a floating box inline; an edge bar takes the CSS again
		drag.el.css({ left: '', right: '', top: '', bottom: '', width: '', height: '', transform: '' });
	}
	else {
		// dropped in the open: the bar keeps the box it was dragged into
		desc.mode = 'floating';
		if (desc.kind == 'dock') { desc.align = 'center'; }
		desc.x = parseInt(drag.el.css('left'), 10) || 0;
		desc.y = parseInt(drag.el.css('top'), 10) || 0;
		desc.w = parseInt(drag.el.css('width'), 10) || drag.rect.width;
		desc.h = parseInt(drag.el.css('height'), 10) || drag.rect.height;
	}
	if (jawnosShellBarIsPrimary(desc.id)) {
		var key = desc.kind == 'taskbar' ? 'taskbar' : 'dock';
		jawnosBars[key] = drag.edge || 'floating';
		jawnosTaskbarSave(key == 'taskbar' ? 'taskbar_position' : 'dock_position', jawnosBars[key]);
		jawnosBarsApply();
		return;
	}
	jawnosShellSave();
	jawnosShellApply();
}

function jawnosShellDragBind() {
	if (jawnosShellDragBind.done) { return; }
	jawnosShellDragBind.done = true;
	$(document).on('mousedown', '.jawnos_bar_handle', function (e) {
		if (e.which && e.which != 1) { return; }
		jawnosShellDragStart(e.clientX, e.clientY, this);
		e.preventDefault();
	});
	$(document).on('touchstart', '.jawnos_bar_handle', function (e) {
		var touch = e.originalEvent.touches && e.originalEvent.touches[0];
		if (!touch) { return; }
		jawnosShellDragStart(touch.clientX, touch.clientY, this);
		e.preventDefault();
	});
	$(document).on('mousemove', function (e) { jawnosShellDragMove(e.clientX, e.clientY); });
	$(document).on('mouseup', function () { jawnosShellDragEnd(); });
	$(document).on('touchmove', function (e) {
		if (!jawnosShell.drag) { return; }
		var touch = e.originalEvent.touches && e.originalEvent.touches[0];
		if (!touch) { return; }
		jawnosShellDragMove(touch.clientX, touch.clientY);
		e.preventDefault();
	});
	$(document).on('touchend touchcancel', function () { jawnosShellDragEnd(); });
}

// A floating first dock is placed by this file, so the dock's own free-space
// finder must not compute a row position for it.
function jawnosShellWrapDockFinder() {
	if (typeof pseudonymFreeSpaceFinder != 'function' || pseudonymFreeSpaceFinder.__jawnos_shell_wrapped) { return; }
	var base = pseudonymFreeSpaceFinder;
	pseudonymFreeSpaceFinder = function () {
		var home = $('#pseudonym_home');
		if (home.length && home.attr('position') == 'floating') {
			if (typeof pseudonymDockSearchInlineClear == 'function') { pseudonymDockSearchInlineClear(); }
			if (typeof pseudonymDockSearchCapsuleClear == 'function') { pseudonymDockSearchCapsuleClear(); }
			return;
		}
		return base.apply(this, arguments);
	};
	pseudonymFreeSpaceFinder.__jawnos_shell_wrapped = true;
}

$(document).ready(function () {
	// the widget page seeds bar settings too, but it has no bars of its own: do
	// not write a shell layout for it
	if (!$('#taskbar').length && !$('#pseudonym_home').length) { return; }
	jawnosShellWrapDockFinder();
	jawnosShellDragBind();
	jawnosShellApply();
	// a layout that has never been written is written once, so this desk's next
	// load starts from the same pair of bars
	if (typeof jawnos_bar_settings == 'undefined' || !jawnos_bar_settings.shell_layout) { jawnosShellSave(); }
});

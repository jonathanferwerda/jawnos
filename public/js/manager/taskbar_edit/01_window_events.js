function jawnosWindowMaximized(app, timestamp) {
	var wind = timestamp ? $('#window_' + timestamp) : $('.wind[app="' + app + '"]').first();
	if (!wind.length) { wind = $('.wind[app="' + app + '"]').first(); }
	return wind.find('.restore_button').is(':visible') || wind.attr('view') == 'max';
}

// A window's own menu: the things a window manager offers, plus the pin the bar
// already had. Right-clicking (or holding) a window button raises this instead
// of the bar's menu. `win` names the exact window when the caller has it - a
// Terminal or Folders window shares its app with its siblings, so every row
// carries the window's own stamp.
function jawnosWindowContextBuild(app, timestamp, win) {
	var selected = function (on) { return on ? '✓' : ''; };
	var stamp = timestamp || '';
	win = (win && $(win).length) ? $(win).first() : (stamp ? $('#window_' + stamp) : $('.wind[app="' + app + '"]').first());
	if (!win.length) { win = $('.wind[app="' + app + '"]').first(); }
	var context = $('<div class="taskbar_context"></div>');
	var row = function (act, label) {
		var el = $('<div class="taskbar_context_selection"></div>').attr('act', act).attr('app', app);
		if (stamp) { el.attr('timestamp', stamp); }
		return el.append($('<span></span>').text(label));
	};
	// A window's menu opens with what it is and where it stands, so the rows
	// under it do not have to be read to know which window they act on.
	var title = win.length ? ($.trim(win.find('.name_text').first().text()) || app) : app;
	var desks = [];
	if (app != 'dialog' && typeof jawnosShellLayout == 'function') {
		desks = $.grep(jawnosShellLayout().workspaces || [], function (ws) {
			return ws && ws.kind != 'peer';
		});
	}
	var active = (typeof jawnosShellActiveWorkspace == 'function') ? jawnosShellActiveWorkspace() : null;
	var on_desks = [];
	if (win.length) {
		$.each(desks, function (i, ws) {
			if (typeof jawnosWorkspaceWindowOn == 'function' && jawnosWorkspaceWindowOn(win, ws.id)) {
				on_desks.push(ws.name || jawnosT('Workspace'));
			}
		});
	}
	else if (active) {
		on_desks.push(active.name || jawnosT('Workspace'));
	}
	var summary = $('<div class="taskbar_context_summary"></div>');
	summary.append($('<span class="taskbar_context_summary_title"></span>').text(title));
	if (on_desks.length) {
		summary.append($('<span class="taskbar_context_summary_note"></span>').text(on_desks.join(' · ')));
	}
	var share_now = null;
	if (win.length && typeof jawnosWindowShareFor == 'function') {
		try { share_now = jawnosWindowShareFor(win.attr('id')); } catch (e) { share_now = null; }
	}
	if (share_now) {
		summary.append($('<span class="taskbar_context_live"></span>').text(jawnosT('sharing live')));
	}
	context.append(summary);
	context.append(row('win_close', 'Close'));
	context.append(row('win_max', (win.find('.restore_button').is(':visible') || win.attr('view') == 'max') ? 'Restore' : 'Maximize'));
	context.append(row('win_min', 'Minimize'));
	if (typeof jawnosWindowNewWindowAllowed == 'function' && jawnosWindowNewWindowAllowed(app)) {
		context.append(row('win_new', jawnosT('New window')));
	}
	var moving = (typeof jawnos_move_app != 'undefined' && jawnos_move_app == app);
	context.append(row('win_move', 'Move').append('<span class="taskbar_context_check">' + selected(moving) + '</span>'));
	// One section for the desks. A tick shows the window on that desk; the small
	// move-here row sends it there, so the two full lists the menu used to carry
	// become one. A peer desk runs another Manager and never holds this desk's
	// window, and a dialog belongs to no desk.
	if (app != 'dialog' && win.length && desks.length > 1) {
		var multi = (app == 'terminal' || app == 'folders' || app == 'now');
		context.append($('<div class="taskbar_context_label"></div>').text(jawnosT('Desks')));
		$.each(desks, function (i, ws) {
			var on = (typeof jawnosWorkspaceWindowOn == 'function') ? jawnosWorkspaceWindowOn(win, ws.id) : false;
			var name = ws.name || jawnosT('Workspace');
			if (ws.kind == 'room') { name += ' — ' + jawnosT('Saved'); }
			var can_move = ws.id != (active && active.id);
			// A single-window app cannot live on two desks at once: a desk that
			// already holds it is left out rather than duplicated.
			if (can_move && !multi) {
				$('.wind').each(function () {
					var other = $(this);
					var on_desk = (typeof jawnosWorkspaceWindowOn == 'function')
						? jawnosWorkspaceWindowOn(other, ws.id) : (other.attr('workspace') == ws.id);
					if (other.attr('app') == app && on_desk) { can_move = false; }
				});
			}
			var line = $('<div class="taskbar_context_desk_row"></div>');
			line.append($('<div class="taskbar_context_selection" act="win_ws_show"></div>')
				.attr('app', app).attr('ws', ws.id).attr('timestamp', stamp)
				.append($('<span></span>').text(name))
				.append('<span class="taskbar_context_check">' + selected(on) + '</span>'));
			if (can_move) {
				line.append($('<div class="taskbar_context_selection taskbar_context_move" act="win_ws"></div>')
					.attr('app', app).attr('ws', ws.id).attr('timestamp', stamp)
					.text(jawnosT('move here')));
			}
			context.append(line);
		});
	}
	// Rare rows live behind More: the pin and the live share are not part of the
	// everyday close-and-move work, but they stay one press away.
	context.append($('<div class="taskbar_context_selection" act="win_more"></div>')
		.text(jawnosT('More')).append('<span class="taskbar_context_check">▸</span>'));
	var more = $('<div class="taskbar_context_more" hidden></div>');
	more.append('<div class="taskbar_context_label">Taskbar</div>');
	var pinned = jawnosTaskbarAppPinned(app);
	more.append(row('pin_app', pinned ? 'Unpin from taskbar' : 'Pin to taskbar'));
	// The host can beam this exact window to another machine; the press is the
	// gesture getDisplayMedia needs, so it starts the capture directly.
	if (win.length && !win.hasClass('remote_window_toggle') && typeof jawnosWindowShareHost == 'function') {
		more.append(row('win_share', 'Share live'));
	}
	context.append(more);
	// The row acts on the bar's own pin list; the dock keeps a separate one.
	return context;
}

// The title bar's app icon opens this: the quiet controls that used to live
// behind the icon, then the window's ordinary menu underneath. The quiet rows
// press the buttons the bar still carries (hidden), so the menu and the bar
// cannot disagree about the pin or full-screen state. The toolbar is a menu
// rather than a row because seven buttons left a narrow window's title a
// sliver, and a phone's tap on the icon never survived the title-bar drag.
function jawnosWindowMenuBuild(win) {
	win = $(win).first();
	var app = win.attr('app') || '';
	var timestamp = win.attr('timestamp') || '';
	var selected = function (on) { return on ? '✓' : ''; };
	var context = $('<div class="taskbar_context window_menu"></div>')
		.attr('window_id', win.attr('id') || '').attr('app', app);
	var title = $.trim(win.find('.name_text').first().text()) || app;
	context.append($('<div class="taskbar_context_label window_menu_title"></div>').text(title));
	var icon_of = function (sel) {
		return win.find(sel).first().find('img').attr('src') || '';
	};
	var quiet = function (act, label, sel, on) {
		var el = $('<div class="taskbar_context_selection window_menu_row"></div>').attr('act', act);
		var src = icon_of(sel);
		if (src) { el.append($('<img class="window_menu_icon">').attr('src', src)); }
		el.append($('<span></span>').text(label));
		if (on !== undefined) { el.append('<span class="taskbar_context_check">' + selected(on) + '</span>'); }
		return el;
	};
	context.append(quiet('win_help', win.find('.page_agent_button').length ? jawnosT('Page agent') : jawnosT('Help'), '.page_agent_button, .help_button'));
	var placed = win.find('.place_button').first().attr('status') == 'on';
	context.append(quiet('win_place', placed ? jawnosT('Let this window tile again') : jawnosT('Keep this window here'), '.place_button', placed));
	context.append(quiet('win_fullview', jawnosT('Full screen'), '.fullview_button'));
	var on_top = win.attr('always_on_top') == 'yes';
	context.append(quiet('win_ontop', jawnosT('Always on top'), '.ontop_button', on_top));
	context.append('<div class="taskbar_context_label">' + jawnosT('Window') + '</div>');
	context.append(jawnosWindowContextBuild(app, timestamp, win).children());
	return context;
}

function jawnosWindowMenuAt(win, x, y) {
	if (typeof jawnosTaskbarContextClose !== 'function' || typeof jawnosTaskbarContextPlace !== 'function') { return; }
	jawnosTaskbarContextClose();
	jawnosTaskbarContextPlace(jawnosWindowMenuBuild(win), x, y);
}

// A remote tile names another machine's window. Its menu offers the live
// picture while that machine is beaming it, the machine's Manager, and Forget
// when the tile can be matched to a pooled roster. The tile carries the host
// uuid and manager, not the desk id a roster tombstone needs, so with no match
// the menu says Open Manager alone rather than guessing which roster to drop.
function jawnosRemoteTileRoster(tile) {
	if (typeof jawnosWorkspaceRemotePool != 'function') { return null; }
	var host = tile.attr('data-remote-host') || '';
	var manager = tile.attr('data-remote-manager') || '';
	var pool = jawnosWorkspaceRemotePool();
	for (var i = 0; i < pool.length; i++) {
		var group = pool[i] || {};
		var rosters = group.rosters || [];
		for (var j = 0; j < rosters.length; j++) {
			var roster = rosters[j];
			if (!roster) { continue; }
			var machine = roster.machine || {};
			var match = (host && (machine.uuid == host || roster.signatorial == host))
				|| (manager && machine.manager == manager);
			if (!match) { continue; }
			return {
				signatorial: roster.signatorial || host,
				desk: group.desk ? group.desk.id : '',
				name: roster.name || ''
			};
		}
	}
	return null;
}

function jawnosRemoteTileMenu(tile) {
	var context = $('<div class="taskbar_context"></div>');
	var name = tile.attr('data-remote-hostname') || tile.attr('formatted_name') || '';
	var host = tile.attr('data-remote-host') || '';
	var manager = tile.attr('data-remote-manager') || '';
	var share = tile.attr('data-remote-share-url') || '';
	var row = function (act, label) {
		return $('<div class="taskbar_context_selection"></div>').attr('act', act)
			.append($('<span></span>').text(label));
	};
	if (name) { context.append($('<div class="taskbar_context_label"></div>').text(name)); }
	if (share) {
		context.append(row('remote_live', jawnosT('Open live view'))
			.attr('data-share', share).attr('data-host', host)
			.attr('data-manager', manager).attr('data-name', name));
	}
	if (host || manager) {
		context.append(row('remote_manager', jawnosT('Open Manager'))
			.attr('data-host', host).attr('data-manager', manager));
	}
	var roster = jawnosRemoteTileRoster(tile);
	if (roster) {
		context.append(row('remote_forget', jawnosT('Forget roster'))
			.attr('data-sig', roster.signatorial)
			.attr('data-desk', roster.desk)
			.attr('data-name', roster.name));
	}
	// A tile from an older build may carry no host, manager or share at all.
	// There is nothing honest to press then; the label says so.
	if (!share && !host && !manager && !roster) {
		context.append($('<div class="taskbar_context_label"></div>').text(jawnosT('No machine for this tile')));
	}
	return context;
}

function jawnosTaskbarContextOpen(x, y, app, widget, bar, timestamp) {
	jawnosTaskbarContextClose();
	var context = app ? jawnosWindowContextBuild(app, timestamp)
		: (widget ? jawnosTaskbarWidgetContextBuild(widget, bar) : jawnosTaskbarContextBuild(bar));
	jawnosTaskbarContextPlace(context, x, y);
}

// Put a built menu at the pointer, kept on screen. The bar's own menu, a
// widget's, a window's and a closed pin's all come through here.
var jawnosTaskbarContextOpenedAt = 0;
function jawnosTaskbarContextPlace(context, x, y) {
	$('body').append(context);
	var vw = $(window).width();
	var vh = $(window).height();
	var w = context.outerWidth();
	var h = context.outerHeight();
	// A menu opened near the foot of the screen grows upward, with its bottom
	// edge at the press, instead of being pinned to the screen's bottom edge.
	var left = Math.max(4, Math.min(x, vw - w - 4));
	var top = (y + h > vh - 4) ? (y - h) : y;
	top = Math.max(4, Math.min(top, vh - h - 4));
	context.css({ left: left + 'px', top: top + 'px' });
	jawnosTaskbarContextOpenedAt = Date.now();
}

// A closed app pin is a launcher, not a window: its menu is the bar's own pin
// toggle. It must not ask the dock whether the app is there - the dock keeps a
// separate list, so an app pinned to the bar would read as absent and the row
// would offer to add it again.
function jawnosTaskbarPinBuild(pin) {
	var app = pin.attr('app');
	var pinned = jawnosTaskbarAppPinned(app);
	var context = $('<div class="taskbar_context"></div>');
	context.append($('<div class="taskbar_context_label"></div>').text(pin.attr('hint') || app));
	context.append($('<div class="taskbar_context_selection"></div>')
		.attr('act', 'pin_app').attr('app', app)
		.text(pinned ? 'Unpin from taskbar' : 'Pin to taskbar'));
	return context;
}

$(document).on('contextmenu', '.jawnos_taskbar', function (e) {
	e.preventDefault();
	var bar = $(this);
	// A widget is not a pin or a window: its menu adds the three display modes
	// above the bar's normal furniture.
	var widget = $(e.target).closest('.taskbar_widget');
	if (widget.length) {
		jawnosTaskbarContextOpen(e.clientX, e.clientY, null, widget.attr('widget'), bar);
		return;
	}
	// A window button wins over the pin that may carry it: while a pinned app's
	// window is open its own button is parked inside the pin, so the press opens
	// that window's own menu - the one with Always on top - not the reduced
	// taskbar menu or the pin's lone add/remove row.
	var win = $(e.target).closest('.window_toggle');
	// A native Sway window tile gets its own desktop action menu (focus,
	// fullscreen, float, close) rather than the page-window or bar menu.
	if (win.length && win.hasClass('native_window_toggle')) {
		if (typeof jawnosNativeWindowMenu === 'function') {
			jawnosNativeWindowMenu(win, e.clientX, e.clientY);
		}
		return;
	}
	// A remote tile is a window on another machine; its own menu would offer
	// local Close/Minimize against a window this desk does not hold, so it gets
	// the remote menu instead.
	if (win.length && win.hasClass('remote_window_toggle')) {
		jawnosTaskbarContextPlace(jawnosRemoteTileMenu(win), e.clientX, e.clientY);
		return;
	}
	if (win.length) {
		var stamp = win.attr('timestamp') || '';
		var win_el = stamp ? $('#window_' + stamp) : $('.wind[app="' + win.attr('app') + '"]').first();
		if (win_el.length && typeof jawnosWindowMenuAt == 'function') {
			jawnosWindowMenuAt(win_el, e.clientX, e.clientY);
			return;
		}
		jawnosTaskbarContextOpen(e.clientX, e.clientY, win.attr('app'), null, bar, stamp);
		return;
	}
	// A closed app pin is a launcher: its own menu toggles the bar's pin.
	var pin = $(e.target).closest('.taskbar_app_pin');
	if (pin.length) {
		jawnosTaskbarContextClose();
		jawnosTaskbarContextPlace(jawnosTaskbarPinBuild(pin), e.clientX, e.clientY);
		return;
	}
	jawnosTaskbarContextOpen(e.clientX, e.clientY, null, null, bar, '');
});

// a long press opens the same menu on touch: the shared handler dispatches a
// contextmenu at the finger, which the handler above catches
if (typeof jawnosContextMenuOn == 'function') { jawnosContextMenuOn('.jawnos_taskbar'); }

// The title bar answers a right-click (or a hold) with the window's own menu,
// the same one its app icon opens. The icon's own press arrives through the
// inline jawnosWindowMenuOpen so a phone's tap is not lost to the drag. A hold
// that starts on one of the bar's own controls belongs to that control: Maximize
// (or Restore, Minimize, Close, a quiet control) must not also raise the menu
// over itself.
$(document).on('contextmenu', '.wind > .top_navbar', function (e) {
	e.preventDefault();
	if ($(e.target).closest('.navbar_buttons, .navbar_quiet').length) { return; }
	var win = $(this).closest('.wind');
	if (win.length) { jawnosWindowMenuAt(win, e.clientX, e.clientY); }
});
if (typeof jawnosContextMenuOn == 'function') { jawnosContextMenuOn('.wind > .top_navbar'); }
// The shared long-press timer is set before this delegated handler runs. Clear
// it when the press starts on a control, so the hold that presses Maximize
// cannot turn into the window menu 550ms later either.
$(document).on('touchstart', '.wind > .top_navbar .navbar_buttons, .wind > .top_navbar .navbar_quiet', function () {
	if (typeof jawnos_context_timer !== 'undefined') { clearTimeout(jawnos_context_timer); }
});

// any press elsewhere, or Escape, puts it away. A press inside the menu is
// never an outside press: check the point as well as the target, because a row
// may rebuild the menu and detach the node the click started on. The first
// moment after opening is also ignored, so the press that raised a menu on a
// touch screen cannot be the click that dismisses it.
function jawnosTaskbarContextHasPoint(e) {
	var inside = false;
	$('.taskbar_context').each(function () {
		var r = this.getBoundingClientRect();
		if (e.clientX >= r.left && e.clientX <= r.right && e.clientY >= r.top && e.clientY <= r.bottom) {
			inside = true;
			return false;
		}
	});
	return inside;
}
$(document).on('click', function (e) {
	if ($(e.target).closest('.taskbar_context, .jawnos_taskbar').length) { return; }
	if (jawnosTaskbarContextHasPoint(e)) { return; }
	if (jawnosTaskbarContextOpenedAt && Date.now() - jawnosTaskbarContextOpenedAt < 350) { return; }
	jawnosTaskbarContextClose();
});
$(document).on('keyup', function (e) {
	if (e.keyCode == 27) { jawnosTaskbarContextClose(); }
});

$(document).on('click', '.taskbar_context_selection', function () {
	var act = $(this).attr('act');
	var ctx = $(this).closest('.taskbar_context');
	var bar_id = ctx.attr('bar_id') || '';
	// A title-bar menu names the exact window; a taskbar menu may only know the
	// app. The window id wins where both exist.
	var ctx_id = ctx.attr('window_id') || '';
	var ctx_win = ctx_id ? $('#' + ctx_id) : $();
	if (act == 'edit') {
		jawnosTaskbarEdit(!jawnosTaskbarEditing());
		jawnosTaskbarContextClose();
	}
	else if (act == 'pos') {
		var val = $(this).attr('val');
		if (bar_id && typeof jawnosShellBarIsPrimary == 'function' && !jawnosShellBarIsPrimary(bar_id)) {
			jawnosShellBarEdgeSet(bar_id, val);
		}
		else {
			jawnosBars.taskbar = val;
			jawnosTaskbarSave('taskbar_position', jawnosBars.taskbar);
			jawnosBarsApply();
		}
		jawnosTaskbarContextClose();
	}
	else if (act == 'shell_add_bar') {
		jawnosShellBarAdd($(this).attr('kind') || 'taskbar');
		jawnosTaskbarContextClose();
	}
	else if (act == 'shell_remove_bar') {
		jawnosShellBarRemove(bar_id);
		jawnosTaskbarContextClose();
	}
	else if (act == 'shell_ws') {
		jawnosShellWorkspaceSet($(this).attr('val'));
		jawnosTaskbarContextClose();
	}
	else if (act == 'shell_ws_add') {
		jawnosShellWorkspaceAdd();
		jawnosTaskbarContextClose();
	}
	else if (act == 'shell_ws_remove') {
		var ws = (typeof jawnosShellActiveWorkspace == 'function') ? jawnosShellActiveWorkspace() : null;
		if (ws) { jawnosShellWorkspaceRemove(ws.id); }
		jawnosTaskbarContextClose();
	}
	else if (act == 'autohide') {
		jawnosBars.autohide = (jawnosBars.autohide == 'on') ? 'off' : 'on';
		jawnosTaskbarSave('taskbar_autohide', jawnosBars.autohide);
		jawnosBarsApply();
		jawnosTaskbarContextClose();
	}
	else if (act == 'clock') {
		$('.taskbar_context_sub[sub="clock"]').toggle();
		$('.taskbar_context_sub[sub="add"]').hide();
	}
	else if (act == 'add') {
		$('.taskbar_context_sub[sub="add"]').toggle();
		$('.taskbar_context_sub[sub="clock"]').hide();
	}
	else if (act == 'widget_mode') {
		jawnosTaskbarWidgetSet($(this).attr('w'), $(this).attr('mode'));
		jawnosTaskbarContextClose();
	}
	else if (act == 'pin_app') {
		var app = $(this).attr('app');
		if (jawnosTaskbarAppPinned(app)) { jawnosTaskbarRemoveAppPin(app); }
		else {
			var btn = $('#taskbar .window_toggle[app="' + app + '"]').first();
			var hint = btn.attr('formatted_name') || ((typeof format_name == 'function') ? format_name(app) : app);
			var src = btn.find('.window_toggle_icon').attr('src') || '';
			jawnosTaskbarAddAppPin({ app: app, hint: hint, src: src });
		}
		jawnosTaskbarContextClose();
	}
	else if (act == 'win_help' || act == 'win_place' || act == 'win_fullview' || act == 'win_ontop') {
		// the quiet controls are real buttons in the bar, hidden behind the
		// menu, so pressing a row presses the control and keeps one copy of
		// the state and the glue
		if (ctx_win.length) {
			if (act == 'win_help') { ctx_win.find('.page_agent_button, .help_button').first().trigger('click'); }
			else if (act == 'win_place') { ctx_win.find('.place_button').first().trigger('click'); }
			else if (act == 'win_fullview') { ctx_win.find('.fullview_button').first().trigger('click'); }
			else { ctx_win.find('.ontop_button').first().trigger('click'); }
		}
		jawnosTaskbarContextClose();
	}
	else if (act == 'win_close' || act == 'win_max' || act == 'win_min') {
		// press the window's own button, so its handler does the work
		var wapp = $(this).attr('app');
		var wts = $(this).attr('timestamp') || '';
		var wind = ctx_win.length ? ctx_win : (wts ? $('#window_' + wts) : $('.wind[app="' + wapp + '"]').first());
		if (act == 'win_close') { wind.find('.close_button').trigger('click'); }
		else if (act == 'win_max') {
			// press whichever control the window is showing: a maximized one
			// restores, an ordinary one maximizes
			if (jawnosWindowMaximized(wapp, wts)) { wind.find('.restore_button').trigger('click'); }
			else { wind.find('.maximize_button').trigger('click'); }
		}
		else {
			// a title-bar menu names one window; the timestamp keeps a second
			// Terminal or Folders window out of it
			if (ctx_win.length) { windowMinimizer(ctx_win.attr('timestamp')); }
			else { windowMinimizer(Date.now(), wapp); }
		}
		jawnosTaskbarContextClose();
	}
	else if (act == 'win_new') {
		var napp = $(this).attr('app');
		var nts = $(this).attr('timestamp') || '';
		if (typeof jawnosWindowNewWindow == 'function') { jawnosWindowNewWindow(napp, nts); }
		jawnosTaskbarContextClose();
	}
	else if (act == 'win_move') {
		// the window is dragged from anywhere for one move, or until pressed again
		var mapp = $(this).attr('app');
		if (typeof jawnosWindowMoveMode == 'function') { jawnosWindowMoveMode(mapp); }
		jawnosTaskbarContextClose();
	}
	else if (act == 'win_more') {
		// The rare rows stay in the menu, folded away, rather than lengthening
		// every right-click. The press leaves the menu open.
		var more = ctx.find('.taskbar_context_more');
		more.prop('hidden', !more.prop('hidden'));
		$(this).find('.taskbar_context_check').text(more.prop('hidden') ? '▸' : '▾');
	}
	else if (act == 'win_ws') {
		// The tile carries the window's own stamp, so a second Terminal or
		// Folders window moves instead of the first one of its app.
		var wts = $(this).attr('timestamp') || '';
		var wapp = $(this).attr('app') || '';
		var wind = ctx_win.length ? ctx_win : (wts ? $('#window_' + wts) : $('.wind[app="' + wapp + '"]').first());
		if (wind.length && typeof jawnosWorkspaceWindowMove == 'function') {
			jawnosWorkspaceWindowMove(wind, $(this).attr('ws'));
		}
		jawnosTaskbarContextClose();
	}
	else if (act == 'win_ws_show') {
		// Add or drop one desk from the window's set, and leave the menu open so
		// the person can pick more than one. The tick follows what really stuck:
		// a window is never left with no desk at all.
		var wts = $(this).attr('timestamp') || '';
		var wapp = $(this).attr('app') || '';
		var wind = ctx_win.length ? ctx_win : (wts ? $('#window_' + wts) : $('.wind[app="' + wapp + '"]').first());
		if (wind.length && typeof jawnosWorkspaceWindowShow == 'function') {
			var desk = $(this).attr('ws');
			var on = !(typeof jawnosWorkspaceWindowOn == 'function' && jawnosWorkspaceWindowOn(wind, desk));
			jawnosWorkspaceWindowShow(wind, desk, on);
			var shown = (typeof jawnosWorkspaceWindowOn == 'function') ? jawnosWorkspaceWindowOn(wind, desk) : on;
			$(this).find('.taskbar_context_check').text(shown ? '✓' : '');
		}
	}
	else if (act == 'win_share') {
		// Start a live view of this window: the click is the gesture the browser
		// requires, and the invite it mints goes into the desk's roster so a guest's
		// remote tile opens the picture instead of this machine's Manager.
		var sharets = $(this).attr('timestamp') || '';
		var shareapp = $(this).attr('app') || '';
		var sharewin = ctx_win.length ? ctx_win : (sharets ? $('#window_' + sharets) : $('.wind[app="' + shareapp + '"]').first());
		if (sharewin.length && typeof jawnosWindowShareHost == 'function') {
			try {
				var share = jawnosWindowShareHost(sharewin, null, { title: sharewin.find('.name_text').first().text() });
				if (share && typeof jawnosWindowShareInvite == 'function') {
					jawnosWindowShareInvite(share, { name: 'guest' }).then(function (url) {
						try { if (navigator.clipboard) { navigator.clipboard.writeText(url); } } catch (e) { }
						if (typeof jawnosRemoteHint == 'function') { jawnosRemoteHint('Live share ready (invite copied): ' + url); }
						if (typeof windowSaver == 'function') { windowSaver(); }
						else if (typeof jawnosWorkspaceRosterSync == 'function') { jawnosWorkspaceRosterSync(); }
					}, function () { });
				}
			}
			catch (e) {
				if (typeof jawnosRemoteHint == 'function') { jawnosRemoteHint(String(e && e.message ? e.message : e)); }
			}
		}
		jawnosTaskbarContextClose();
	}
	else if (act == 'remote_live') {
		var live = $(this).attr('data-share') || '';
		if (live && typeof jawnosRemoteManagerWindow == 'function') {
			jawnosRemoteManagerWindow(live, $(this).attr('data-host') || '',
				$(this).attr('data-name') || '', '', $(this).attr('data-manager') || '');
		}
		jawnosTaskbarContextClose();
	}
	else if (act == 'remote_manager') {
		if (typeof jawnosRemoteManagerOpen == 'function') {
			jawnosRemoteManagerOpen($(this).attr('data-host') || '', $(this).attr('data-manager') || '');
		}
		jawnosTaskbarContextClose();
	}
	else if (act == 'remote_forget') {
		if (typeof jawnosWorkspaceRosterForget == 'function') {
			jawnosWorkspaceRosterForget($(this).attr('data-sig'), $(this).attr('data-desk'),
				$(this).attr('data-name'));
		}
		jawnosTaskbarContextClose();
	}
});

// the clock's own face, written where it is changed
$(document).on('change', '.taskbar_clock_format', function () {
	jawnos_clock_format = $(this).val();
	jawnosTaskbarSave('clock_format', jawnos_clock_format);
	jawnosClockShow();
});
$(document).on('change', '.taskbar_clock_zone', function () {
	jawnos_clock_timezone = $(this).val();
	jawnosTaskbarSave('clock_timezone', jawnos_clock_timezone);
	jawnosClockShow();
});
$(document).on('change', '.taskbar_clock_notifications', function () {
	jawnos_clock_notifications = $(this).prop('checked') ? 'on' : 'off';
	jawnosTaskbarSave('clock_notifications', jawnos_clock_notifications);
});

// a press on an app in the add list pins it, or unpins a pinned one; a press on
// a widget row enables or disables that widget
$(document).on('click', '.taskbar_context_app', function () {
	var widget = $(this).attr('pin_widget');
	if (widget) {
		jawnosTaskbarWidgetToggle(widget);
		$(this).find('.taskbar_context_check').text(jawnosTaskbarWidgetOn(widget) ? '✓' : '');
		return;
	}
	var sel = $(this).attr('pin_sel');
	var app = $(this).attr('pin_app') || '';
	var on = app ? jawnosTaskbarAppPinned(app) : jawnosTaskbarPinned(sel);
	if (on) {
		if (app) { jawnosTaskbarRemoveAppPin(app); } else { jawnosTaskbarRemovePin(sel); }
		$(this).find('.taskbar_context_check').text('');
	}
	else {
		jawnosTaskbarAddPin({ sel: sel, app: app || null, hint: $(this).attr('pin_hint'), src: $(this).attr('pin_src') });
		$(this).find('.taskbar_context_check').text('✓');
	}
});

// The bar is laid out afresh on every apply, so it takes the order again. The
// window displayer is wrapped so the pins and the states are refreshed every
// time the window list is rebuilt, whatever rebuilt it.
$(document).ready(function () {
	if (typeof taskbarDisplayer == 'function' && !taskbarDisplayer.__jawnos_wrapped) {
		var base = taskbarDisplayer;
		taskbarDisplayer = function () {
			var result = base.apply(this, arguments);
			if (typeof jawnosTaskbarPinsRefresh == 'function') { jawnosTaskbarPinsRefresh(); }
			if (typeof jawnosDockWindowsRender == 'function') { jawnosDockWindowsRender(); }
			// every extra taskbar reads the same windows; the guard in the shell
			// keeps this from calling itself through the displayer below
			if (!jawnosShell.syncing && typeof jawnosShellTaskbarSync == 'function') { jawnosShellTaskbarSync(); }
			return result;
		};
		taskbarDisplayer.__jawnos_wrapped = true;
	}
	if (typeof jawnosTaskbarOrderApply == 'function') { jawnosTaskbarOrderApply(); }
	if (typeof jawnosTaskbarWindowDragInit == 'function') { jawnosTaskbarWindowDragInit(); }
	if (typeof jawnosTaskbarPinsRefresh == 'function') { jawnosTaskbarPinsRefresh(); }
	if (typeof jawnosDockWindowsRender == 'function') { jawnosDockWindowsRender(); }
});

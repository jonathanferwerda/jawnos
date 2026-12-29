


// A record is live while a window with its identity is still on the page, even
// under a new stamp: a restore hands its window a fresh timestamp, so the
// record's saved stamp is not the id the window wears. Pruning on the stamp
// alone deleted records mid-restore and lost the window on the next reload.
function jawnosWindowRecordLive(v, key) {
	if (!v || v.type != 'window') { return false; }
	if ($('#window_' + v['timestamp']).length) { return true; }
	var app = v.app || String(key || '').split('|')[0] || '';
	if (!app) { return false; }
	var terminal = v.terminal_id || '';
	var instance = v.window_id || '';
	var desk = v.workspace || '';
	var live = false;
	$('.wind').each(function () {
		if ($(this).attr('app') !== app) { return; }
		if (terminal && ($(this).attr('data-terminal-id') || '') !== terminal) { return; }
		if (instance && ($(this).attr('data-window-id') || '') !== instance) { return; }
		var here = $(this).attr('workspace') || '';
		if (desk && here && here !== desk) { return; }
		live = true;
		return false;
	});
	return live;
}

// windowSaver(1) is the heartbeat's copy: the beat tells the server where the
// windows are, and appActSync() tells it, in a frame of its own, which panels
// are open. Leaving jopen out is what keeps a panel toggle from re-sending the
// whole layout.
function windowSaver(skip_act) {

	var json_storage = sessionStorage.getItem('window_storage');
	var storage = JSON.parse(json_storage) ? JSON.parse(json_storage) : {};

	$('.wind').each(function(i,v) {
		// A guest copy of another machine's window is never saved as ours:
		// the server tab record and the next reload must not resurrect the
		// host's windows as local ones after the host has moved on.
		if ($(v).attr('data-ws-guest') === 'yes') { return; }
		var app = $(v).attr('app');
		var data = [];
		if (app == 'marker') {
			data = marker;
		}

		var left = numeral($(v).css('left')).value();
		var top = numeral($(v).css('top')).value();
		var height = numeral($(v).css('height')).value();
		var width = numeral($(v).css('width')).value();
		var zindex = $(v).css('z-index');
		var timestamp = $(v).attr('timestamp');
		var locked = $(v).attr('locked');
		var visible = $(v).attr('visible');
		var headerUpdate = $(v).find('.appointment_header_background').attr('last_updated') || timestamp;
		var scrollTop;
		if (timestamp) {
			// Configure scrolls inside its own #configure panel, not in an element
			// named for the window timestamp, so read the offset from the panel that
			// actually moves (and hand it back through jopen).
			scrollTop = (app == 'configure') ? $('#configure').scrollTop() : $('#' + timestamp).scrollTop();
		}
		var wc = $('#window_contents_' + timestamp).is(':visible');
		var tnh = jawnosWindowSizeGet(timestamp, 'h');
		var tnw = jawnosWindowSizeGet(timestamp, 'w');
		var jopen = skip_act ? undefined : windowjOpenSaver($(v));
		var current_information;
		var blci = $(v).find('.budget_current_information');
		if  (blci.is(':visible')) {
			current_information = blci.attr('circumstance');
		}
		var special_configuration;
		if ($(v).find('.special_configuration_container').is(':visible')) {
			special_configuration = 1;
		}

		// A window is saved under its app, unless it is one of several of that app
		// (a Terminal session, a second Folders window): then its own instance keeps
		// the records apart, so every desk's windows can come back on a reload.
		var instance = $(v).attr('data-terminal-id') || $(v).attr('data-window-id') || '';
		// The desk is part of the key, so each desk's copy of a single-window app
		// has its own record and they cannot overwrite one another.
		var storage_desk = $(v).attr('workspace') || ((typeof jawnosWorkspaceActiveId == 'function') ? jawnosWorkspaceActiveId() : '');
		var storage_key = app + '|' + instance + '|' + storage_desk;
		var shown_on = (typeof jawnosWorkspaceWindowIds == 'function') ? jawnosWorkspaceWindowIds($(v)) : null;
		storage[storage_key] = {
			type: 'window',
			visible: visible,
			// a launcher app that filled the glass: a restore must put it back in
			// that mode, and Home must know to close it
			full: $(v).hasClass('full_app_window') ? 1 : 0,
			app: app,
			top: top,
			left: left,
			height: height,
			headerUpdate: headerUpdate,
			current_information: current_information,
			width: width,
			tnh: tnh,
			tnw: tnw,
			wc: wc,
			scrollTop: scrollTop,
			scc: special_configuration,
			jopen: jopen,
			locked: locked,
			zindex: zindex,
			timestamp: timestamp,
			// the pile this window sits in and its slot there (none for a pinned or
			// dragged-out one), the pile's anchor, and whether it had been dragged out of
			// the stack, so a reload puts every pile back together in the same order,
			// where it stood, and leaves the free ones where they were
			tile: $(v).attr('tile'),
			stack: $(v).attr('stack'),
			stack_at: $(v).attr('stack_at'),
			free: $(v).attr('free'),
			terminal_id: $(v).attr('data-terminal-id') || '',
			window_id: $(v).attr('data-window-id') || '',
			browser_tab_id: bti,
			// the desk the window belongs to, the state its own minimise left it in,
			// and every desk that shows the same window (a set of ids; empty unless
			// the person put it on more than one desk)
			workspace: (typeof jawnosWorkspaceActiveId == 'function') ? ($(v).attr('workspace') || jawnosWorkspaceActiveId()) : ($(v).attr('workspace') || ''),
			workspaces: (shown_on && shown_on.length > 1) ? shown_on.join(' ') : '',
			ws_visible: $(v).hasClass('jawnos_ws_away') ? ($(v).attr('ws_visible') || 'no') : ($(v).is(':visible') ? 'yes' : 'no'),
			// always-on-top is a window's own state, not a place: a reload brings it
			// back above the ordinary windows instead of letting the saved z decide
			ontop: $(v).attr('always_on_top') == 'yes' ? 1 : 0,
			data: data,
		};
		// NOTE: this used to serialise the whole #browser to HTML (and re-parse it)
		// once per window, then throw the result away. That is very expensive and
		// runs on every heartbeat windowSaver() call, so it was removed.
	});
	$.each(storage,function(i,v) {
		if (v.type == 'window') {
			// A record stays while a window with its identity is still
			// on the page, even under a new stamp a restore gave it;
			// a closed or moved window's record is dropped instead of
			// being restored again beside its live self.
			// A parked record belongs to a desk that is not in front: its
			// window is closed to spare the machine, but the record stays
			// until the desk is entered again and restored from it.
			if (!v.parked && !jawnosWindowRecordLive(v, i)) {
				delete storage[i];
			}
		}
	});

	// The piles as the desk has them, in depth order and with their members in
	// slot order. A reload replays this map, so every pile comes back whole - even
	// a window whose own restore record was lost - and in the same depth order.
	var piles = {};
	windowTileMembers().each(function() {
		var slot = windowTiledSlot(this);
		if (slot < 0) { return; }
		var id = windowTiledStackId(this);
		if (!piles[id]) {
			piles[id] = { id: id, at: $(this).attr('stack_at') || '', z: -Infinity, members: [] };
		}
		var z = parseInt($(this).css('z-index'), 10);
		if (!isNaN(z) && z > piles[id].z) { piles[id].z = z; }
		piles[id].members.push({ slot: slot, key: windowTiledIdentity(this) });
	});
	var pile_list = [];
	$.each(Object.keys(piles), function(i, id) {
		piles[id].members.sort(function(a, b) { return a.slot - b.slot; });
		pile_list.push(piles[id]);
	});
	pile_list.sort(function(a, b) { return a.z - b.z; });
	var pile_map = [];
	$.each(pile_list, function(i, p) {
		var keys = [];
		$.each(p.members, function(k, m) { keys.push(m.key); });
		// the pile's own depth rides with it: the restore seeds the pile's
		// touch from it, on the same scale as a free member's z, so the
		// front-to-back order between piles and free panels survives
		pile_map.push({ id: p.id, at: p.at, z: isFinite(p.z) ? p.z : null, members: keys });
	});
	storage['window_stacks'] = { piles: pile_map };

	storage['musicData'] = tree['musicData'];
	var json_storage = JSON.stringify(storage);
	sessionStorage.setItem('window_storage',json_storage);
	// The desk's roster travels to the other machines: the host is the only one
	// that writes it. Debounced, because a restore opens a whole desk at once.
	if (!window.jawnos_solo_view && typeof jawnosWorkspaceRosterSync == 'function') { jawnosWorkspaceRosterSync(); }
	return json_storage;
}

// True while the server is still answering the tab's saved windows. A host's
// recovery must wait for it: an empty storage at that moment is not "no saved
// windows", and adopting the roster early would open every window twice.
var jawnosWorkspaceRestorePending = false;

function ticketWindowRetriever() {
	if (!sessionStorage.getItem('window_storage')) {
		jawnosWorkspaceRestorePending = true;
		$.ajax({
			url: '/manager/window_retriever',
			type: 'GET',
			// The server matches this tab's saved windows by tab id and user
			// agent; sending neither matched nothing, so a reload with a
			// cleared session came back with no windows at all.
			data: {
				browser_tab_id: sessionStorage.getItem('browser_tab_id') || '',
				user_agent: navigator.userAgent
			},
			success:function(response) {
				if (response.tab.windows) {
					var windows = response.tab.windows;
					sessionStorage.setItem('window_storage', windows);
					windowRetriever();
				}
				else if (typeof jawnosWorkspaceOwnRosterRetriever == 'function') {
					// No saved tab set: rebuild this machine's own windows
					// from its workspace rosters, the desk it was on first.
					jawnosWorkspaceOwnRosterRetriever();
				}
			},
			complete: function () {
				jawnosWorkspaceRestorePending = false;
				// Now it is safe to recover a hosted desk with no saved windows.
				if (typeof jawnosWorkspaceHostResume == 'function') { jawnosWorkspaceHostResume(); }
			}
		});



	}
}

// A room recalled from the console hands its own window set here; a reload
// hands none and the page's saved storage is read.
function windowRetriever(saved) {
	if (window.jawnos_solo_view) { return; }
	var json_storage = saved || sessionStorage.getItem('window_storage');
	var storage = {};
	try {
		storage = (typeof json_storage == 'object' && json_storage !== null) ? json_storage : (JSON.parse(json_storage) || {});
	}
	catch (e) { storage = {}; }
	var window_w = $(window).width();
	var window_h = $(window).height();
	// A room's own set is complete; only a plain reload asks the server for the
	// tab's saved windows.
	if (!saved) { ticketWindowRetriever(); }

	// Open the saved windows in the order they held in their piles: a restore
	// inserts each at its saved slot, so arriving in that order leaves no gaps to
	// close while the slower responses are still coming in. Piles are sorted by id
	// first so one pile's windows arrive together, its head before its foot; a
	// window with no slot (pinned, or saved by a build before slots) keeps its
	// stored order.
	var restoring = [];
	// An app saved under instance keys (a Terminal session, a Folders window) may
	// still carry one plain record from a build that saved only the last of them;
	// drop that record rather than restore a duplicate of a window already coming.
	var instance_apps = {};
	var desk_keys = {};
	$.each(storage, function(i,v) {
		if (v.type != 'window') { return; }
		var k = String(i);
		var parts = k.split('|');
		if (parts.length >= 3) { desk_keys[parts[0] + '|' + parts[1]] = true; }
		if (k.indexOf('|') >= 0) { instance_apps[v.app || parts[0]] = true; }
	});
	$.each(storage, function(i,v) {
		if (v.type != 'window') { return; }
		// A parked record waits for its desk to be entered: a reload brings
		// back only the desk in front, not every hidden desk's windows.
		if (v.parked && typeof jawnosWorkspaceActiveId == 'function'
			&& (v.workspace || '') != jawnosWorkspaceActiveId()) { return; }
		var key = String(i);
		var parts = key.split('|');
		// An old app|instance record (two segments) is superseded by the same
		// app|instance|desk record; restoring both would double the window.
		if (parts.length < 3 && desk_keys[parts[0] + '|' + (parts[1] || '')]) { return; }
		if (key.indexOf('|') < 0 && instance_apps[key]) { return; }
		// A record saved under an instance key names its app itself; a plain one
		// is keyed by the app. Either way the app, not the key, opens the window.
		restoring.push({ app: v.app || parts[0], v: v });
	});
	restoring.sort(function(a, b) {
		var sa = String(a.v.stack || '0');
		var sb = String(b.v.stack || '0');
		if (sa !== sb) { return (sa < sb) ? -1 : 1; }
		var ta = parseInt(a.v.tile, 10);
		var tb = parseInt(b.v.tile, 10);
		if (isNaN(ta) && isNaN(tb)) { return 0; }
		if (isNaN(ta)) { return 1; }
		if (isNaN(tb)) { return -1; }
		return ta - tb;
	});
	$.each(restoring, function(k, r) {
		appWindowLoader(r.app, r.v);
	});
	// The per-window records above place the windows that bring one; the pile map
	// is the authority once the burst is in, and repairs the ones whose own record
	// was missed (a bespoke opener, two windows of one app) and the depth order.
	if (!windowPhoneChecker() && typeof windowStacksRestoreSoon === 'function') { windowStacksRestoreSoon(); }

	// A phone shows its windows as a cascade, and a restore renders them all at
	// once - so their z-order and sizes drift as the renders settle. Once, after
	// the burst, put each window back in its saved place and re-cascade the pile.
	if (windowPhoneChecker()) {
		var saved = {};
		$.each(storage, function(i,v) {
			if (v.type == 'window') {
				saved[i] = { app: v.app || String(i).split('|')[0], terminal_id: v.terminal_id || '',
					window_id: v.window_id || '', z: v.zindex, h: v.height, w: v.width };
			}
		});
		setTimeout(function() {
			// A walk, drag or close since the restore is the person taking the deck.
			// The saved z and sizes are the pre-reload picture; putting them back now
			// would flash the stack over the arrangement the person just made.
			if (typeof windowPhoneDeskTaken != 'undefined' && windowPhoneDeskTaken) { return; }
			$.each(saved, function(key, s) {
				var w = s.terminal_id ? $('.wind[data-terminal-id="' + s.terminal_id + '"]')
					: s.window_id ? $('.wind[data-window-id="' + s.window_id + '"]')
					: $('.wind[app="' + s.app + '"]');
				if (!w.length) { return; }
				if (s.z) { w.css('z-index', s.z); }
				if (s.h) { w.css('height', s.h); }
				// keep the width a share of the glass: the stored value is a layout
				// pixel measurement the page zoom would stretch past the screen
				if (s.w) { w.css('width', '100%'); }
			});
			if (typeof windowStacker == 'function') { windowStacker(undefined, undefined, true); }
		}, 1500);
	}
}

function appWindowLoader(i,v) {
	if (v && v.app) { i = v.app; }
	if (!i) {
		return;
	}
	var json_storage = storage || sessionStorage.getItem('window_storage');
	var storage = JSON.parse(json_storage) ? JSON.parse(json_storage) : {};
	if (!v) { v = storage[i] };
	if (!v) { return; }
	appWindowOpener(i, jawnosWindowTimestamp(), v);
}

// Load (or reload) a window the right way for its app: some apps have bespoke
// openers, everything else falls back to the centre view. Shared by
// windowRetriever (restoring saved windows) and the icon-set refresh.
//
// The app's own scripts are a lazy chunk now; wait for them before the window
// opener calls an init function (pianoInit, studioInit, travelViewer, ...).
function appWindowOpener(i,timestamp,v) {
	if (!i) {
		return;
	}
	timestamp = jawnosWindowTimestamp(timestamp);
	// a fresh press holds the slot it will take even if a later press's window
	// renders first; a restore brings its own slot in v, not a new place
	if (!v || v.type != 'window') {
		if (typeof windowTiledReserve === 'function') { windowTiledReserve(timestamp, i); }
	}
	if (typeof jawnosLoadApp === 'function') {
		jawnosLoadApp(i, function () { appWindowOpenerNow(i, timestamp, v); });
		return;
	}
	appWindowOpenerNow(i, timestamp, v);
}

// Open an app's own window, never the appointment record that shares its name.
// The home search falls back to appointmentGrabber; this is the start menu's
// app path, exposed to an agent through the `openApp` console command. A
// window already showing the appointment would just be focused, so drop that
// shell first and let the opener render the app's page.
function jawnosOpenApp(i) {
	i = String(i || '');
	if (!i || typeof appWindowOpener !== 'function') { return false; }
	var existing = $('.wind').filter(function () { return $(this).attr('app') === i; });
	if (existing.length) { existing.remove(); }
	appWindowOpener(i, jawnosWindowTimestamp(), { visible: 'yes' });
	return true;
}

function appWindowOpenerNow(i,timestamp,v) {
	if (!i) {
		return;
	}
	v = v || {};
	timestamp = timestamp || jawnosWindowTimestamp();
	// The desk this window opens on: a restore names its own, a fresh open uses
	// the desk in front. An app already open on another desk is not a reason to
	// switch; the press opens a second copy here.
	var open_desk = (v && v.type == 'window' && v.workspace) ? v.workspace
		: ((typeof jawnosWorkspaceActiveId == 'function') ? jawnosWorkspaceActiveId() : '');
	if (typeof windowTiledOpenDesk != 'undefined') {
		windowTiledOpenDesk[String(timestamp)] = open_desk;
		windowTiledOpenDeskApp[i] = open_desk;
		// A render that never arrives (an error, a bespoke opener that reuses an
		// existing window) must not leave a stale desk behind for a later refresh.
		setTimeout(function () {
			if (windowTiledOpenDesk[String(timestamp)] === open_desk) { delete windowTiledOpenDesk[String(timestamp)]; }
			if (windowTiledOpenDeskApp[i] === open_desk) { delete windowTiledOpenDeskApp[i]; }
		}, 15000);
	}
	// The New Window row is a press, not a restore: queue one render of this app
	// that must append even when a bespoke opener names no target.
	if (v.new_window && typeof jawnosWindowNewWindowRequest == 'function') {
		jawnosWindowNewWindowRequest(i);
	}
	// A restore names the stamp its window will wear, so a route that mints its
	// own still lands on the shell instead of beside it (see windowMaker).
	if (v.type == 'window' && typeof jawnosWindowRestoreStampSet == 'function') {
		jawnosWindowRestoreStampSet(i, timestamp, v);
	}
	// a restore carries the pile and slot (or the fact that it had been dragged
	// out of the tile) it held in the last session; hand it to windowReorganizer,
	// which runs while the rendered window is being appended. A fresh open carries
	// neither and joins the default pile. One of several windows of an app waits
	// under its own instance, so two Terminal sessions do not take each other's.
	var restore_key = (typeof jawnosWindowRestoreKey == 'function') ? jawnosWindowRestoreKey(i, v) : i;
	if (v.tile !== undefined || v.stack !== undefined || v.free == 1) { windowTiledRestore[restore_key] = v; }
	else { delete windowTiledRestore[restore_key]; }
	// Every window the guide opens is one it may want to look over: if the app's
	// name does not match its part of speech, the guide sets the right one. The
	// server marks what it has seen, so this is a no-op after the first time and
	// on a machine with no model.
	if (typeof i === 'string' && i) { $.post('/manager/help/review', { app: i }); }
	// A reload paints the window it last saw before the server answers: the
	// stored shell goes in at once, and the render replaces it when it lands.
	// Only a restore, not a press: the press already has its emerge preview.
	if (typeof jawnosWindowsShellRestore == 'function') { jawnosWindowsShellRestore(i, timestamp, v); }
	var window_w = $(window).width();
	var window_h = $(window).height();
	var app = JSON.stringify({ name: i });
	// Preserve whatever sub-panels the window already has open, so a re-render
	// (e.g. an icon-set swap) reopens the same sections instead of collapsing them.
	// Only when the window is already on screen; a fresh restore is handled by the
	// server-emitted `jopen` script inside windowMaker.
	var refresh_jopen = null;
	if (!v.jopen) {
		var existing_window = $('.wind[app="' + i + '"]');
		if (existing_window.length > 0) {
			try {
				var live_jopen = windowjOpenSaver(existing_window);
				if (live_jopen[i] && live_jopen[i].containers && live_jopen[i].containers.length > 0) {
					refresh_jopen = live_jopen;
				}
			} catch (e) {}
		}
	}
	// the built-in apps come from the server (jawnos_builtin_apps, stamped by the
	// layout from gb::known_appts), so there is one list, not two that drift
	if (jawnos_builtin_apps[i]) {
//				var preload = sessionStorage.getItem('preload_' + i);
		var scope = localStorage.getItem('scope');
		var article_uuid = localStorage.getItem('editor_article');
		var mail_contact = localStorage.getItem('mail_contact');
		var picked = JSON.stringify(mail_picker());
		if (i == 'gallery') {
			// The restore names the stamp it came for, so the render appends on this
			// record's desk instead of reusing a Gallery on another desk.
			imageViewer({ 'view': 'load', 'loadImages': 1, 'window_timestamp': timestamp, 'workspace': open_desk });
		}
		else if (i == 'help') {
			helpOpener();
		}
		else if (i == 'handbook') {
			// the daily page is the only page the window restores to
			handbookTodayGo();
		}
		else if (i == 'embedded') {
			embeddedDevicesOpener();
		}
		// The mail umbrella and the split mail apps restore through their own
		// window (their routes wrap the panel with their own app name);
		// without a branch they fall to the generic else below as a centre view.
		else if (i == 'mailbox' || i == 'email' || i == 'chat' || i == 'pen') {
			// mailMaker mints its own stamp for its render, so a restore
			// names the shell it just painted (at this opener's stamp) as
			// the window the render belongs to; unnamed, the render would
			// append a second window beside the shell. No shell (none
			// stored, or not painted yet) and mailMaker opens as before.
			var restored_shell = $('#window_' + timestamp);
			mailMaker(null, i, restored_shell.length ? restored_shell : null);
		}
		else if (i == 'box_office') {
			// box office runs its own opener: the ticket key and the chosen view
			// come with it, so the pinned icon opens exactly what the start menu's
			// Tickets row does
			boxOffice();
		}
		else if (i == 'store') {
			storeOpener();
		}
		else if (i == 'warehouse') {
			warehouseInitializer();
		}
		else if (i == 'market') {
			marketOpener();
		}
		else if (i == 'measures') {
			measuresOpener(timestamp, null, v.new_window ? 1 : 0);
		}
		else if (i == 'budget') {
			budgetInit(null, null, { fresh: v.new_window ? 1 : 0 });
		}
		// Office's own opener draws the window and binds the editing session;
		// the generic route would leave the editor unbound. A New Window row is
		// another Office window.
		else if (i == 'office_app' || i == 'office') {
			if (typeof officeOpener === 'function') { officeOpener(timestamp); }
		}
		else if (i == 'studio') {
			studioInit();
		}
		else if (i == 'terminal') {
			// the saved id is what rejoins the coding chat and the pty; '' mints a
			// fresh one for a brand-new window
			terminalOpener({ 'window_maker': 'yes', 'terminal_id': (v && v.terminal_id) || '' });
		}
		else if (i == 'folders') {
			// The record's own instance, like Terminal's session id above:
			// bare, every Folders record would open the last instance (or
			// a fresh one), so two Folders windows could neither keep
			// their instances nor their tabs across a reload.
			foldersOpener({ window_id: (v && v.window_id) || '', new_window: v.new_window ? 1 : 0 });
		}
		// Process Monitor is an app, not an appointment: a refresh restores the
		// window through its own route instead of opening a centre view.
		else if (i == 'process_monitor') {
			monitorOpener();
		}
		// Weather is a shell until its opener asks for a reading; a restore that
		// took the generic path left it blank. Its own opener is the one path.
		else if (i == 'weather') {
			if (typeof weatherMaker === 'function') { weatherMaker(timestamp); }
		}
		// Health is a shell until its opener asks for the page behind the padlock;
		// the generic path would fetch /manager/health, the supervisor's probe.
		else if (i == 'health') {
			if (typeof healthMaker === 'function') { healthMaker(timestamp); }
		}
		// Power is a shell until its opener asks for a reading, like Weather.
		else if (i == 'power') {
			if (typeof powerOpener === 'function') { powerOpener(timestamp); }
		}
		// Display is a shell until its own opener asks for the window JSON.
		else if (i == 'display') {
			if (typeof displayOpener === 'function') { displayOpener(timestamp, v); }
		}
		// Sound is a shell until its opener asks for a reading, like Power.
		else if (i == 'sound') {
			if (typeof soundOpener === 'function') { soundOpener(timestamp); }
		}
		// Stage is a shell until its opener asks for the page's window JSON.
		else if (i == 'stage') {
			if (typeof stageOpener === 'function') { stageOpener(timestamp); }
		}
		// Packages is a shell until its opener asks for the manager reading.
		else if (i == 'packages') {
			if (typeof packagesOpener === 'function') { packagesOpener(timestamp); }
		}
		// Controllers draws its roster from its own list route once the window is
		// up, so the generic restore path left it saying "Reading the controllers..."
		// for good. Its opener reads the roster too.
		else if (i == 'controllers') {
			if (typeof controllerOpener === 'function') { controllerOpener(); }
		}
		// Intelligence answers with its window wrapped in a { window: ... } envelope
		// like the other bespoke openers, not with the bare HTML the generic path
		// paints. Its own opener unwraps it and puts back the pill the person left
		// open; without this branch a reload fetched the envelope and drew nothing.
		else if (i == 'intelligence') {
			if (typeof intelligenceOpener === 'function') { intelligenceOpener(timestamp); }
		}
		else {
			$.ajax({
				url: '/manager/' + i,
				type: 'GET',
				data: {
					timestamp: timestamp,
					scope: scope,
					article_uuid: article_uuid,
					window_maker: 'yes',
					picker: picked,
					mail_contact: mail_contact
				},
				success: function(response) {
					// A route may answer with its window's own HTML or wrap it in a
					// { window: ... } envelope (window_maker's JSON form). Unwrap the
					// envelope here so the generic restore paints either shape; without
					// this a built-in app added to a JSON route drew nothing on reload.
					var html = (response && typeof response == 'object') ? (response.window || '') : response;
					if (typeof html === 'string' && html) {
						// Name the shell this restore painted (if it has
						// landed yet) as the render's window: a route that
						// mints its own stamp (Music) would otherwise miss
						// the exact-id match and append a second window
						// beside the shell, every reload.
						var shell_win = $('#window_' + timestamp);
						centreViewWriter(html, shell_win.length ? shell_win : null, v.new_window ? { new_window: true } : null);
					}


					var id = $(html).attr('id');
					var window = $('#' + id);
					if (window.length == 0) { window = $('.wind[app="' + i + '"]'); }

					if (i == 'travel') {
						travelViewer({ timestamp: timestamp });
					}
					if (i == 'music') {
						musicInit();
					}
					else if (i == 'reading') {
						if (typeof readingInit === 'function') { readingInit(); }
					}
					else if (i == 'twirl') {
						twirlGame();
					}
					else if (i == 'cards') {
						if (typeof cardsInit === 'function') { cardsInit(); }
					}
					else if (i == 'marker') {
						markerInit();
					}
					else if (i == 'editor') {
						editorInit();
					}
					else if (i == 'synth') {
						pianoInit();
					}
					else if (i == 'ide') {
						centreViewWriter(response.html);
						ideTabPopulator(response);
					}
					else if (i == 'relational') {
						relationalInit(response);
					}
					else if (i == 'phone') {
						if (typeof jawnPhonePaneRestore === 'function') { jawnPhonePaneRestore(); }
					}
					if (v.full && window && window.length) {
						window.addClass('full_app_window');
						document.body.classList.add('full_app_mode');
						if (typeof windowSaver === 'function') { windowSaver(); }
					}
					if (refresh_jopen) {
						windowjOpener(window, { jopen: refresh_jopen, scrollTop: v.scrollTop });
					}
					if (v.visible != 'yes') {
						window.hide();
					}
					if (typeof jawnosWorkspaceWindowRestore == 'function') { jawnosWorkspaceWindowRestore(window, v); }
					if (v.top >= 0 && v.left < window_w && v.top < window_h && v.left >= 0) {
						// a tiled window's place belongs to its slot: the saved pixels are last
						// session's step, and the bar's height may have moved since. A free or
						// pinned window keeps the place it was left at.
						if (window.attr('pre_dimensioned') == 1 || v.free == 1) {
							window.css({ 'top': v.top, 'left': v.left, 'height': v.height, 'width': v.width, 'z-index': v.zindex });
						}
						else {
							window.css({ 'height': v.height, 'width': v.width, 'z-index': v.zindex });
						}
						if (!v.ontop && numeral(v.zindex).value() > top_level_now) {
							top_level_now = numeral(v.zindex).value();
						}
					}
					windowFit(window);
					if (v.ontop && typeof jawnosWindowAlwaysOnTopSet == 'function') { jawnosWindowAlwaysOnTopSet(window, true); }
					delete windowTiledRestore[restore_key];

				},
				error: function(e) {
					// The press never made a window: give its reserved slot back - unless
					// a stored shell is already standing at this stamp, which keeps its place
					// even when the render fails.
					if ($('#window_' + timestamp).length) { return; }
					if (typeof jawnosWindowRestoreStampForget == 'function') { jawnosWindowRestoreStampForget(i, timestamp, v); }
					if (typeof windowTiledRelease == 'function') {
						windowTiledRelease(timestamp);
						windowTiledSettleSoon();
					}
					console.log(e);
				}
			});
		}
	}
	else {
		$.ajax({ 
			url: '/manager/centre_view',
			type: 'GET',
			data: { app: app, timestamp: timestamp },
			success: function(response) {
				var shell_win = $('#window_' + timestamp);
				centreViewWriter(response, shell_win.length ? shell_win : null, v.new_window ? { new_window: true } : null);
				var id = $(response).attr('id');
				var window = $('#' + id);
				if (window.length == 0) { window = $('.wind[app="' + i + '"]'); }

				if (v.top >= 0 && v.left < window_w && v.top < window_h && v.left >= 0) {
					if (window.attr('pre_dimensioned') == 1 || v.free == 1) {
						window.css({ 'top': v.top, 'left': v.left, 'height': v.height, 'width': v.width, 'z-index': v.zindex });
					}
					else {
						window.css({ 'height': v.height, 'width': v.width, 'z-index': v.zindex });
					}
				}
				windowFit(window);
				if (v.ontop && typeof jawnosWindowAlwaysOnTopSet == 'function') { jawnosWindowAlwaysOnTopSet(window, true); }
				delete windowTiledRestore[restore_key];

				if (refresh_jopen) {
					windowjOpener(window, { jopen: refresh_jopen, scrollTop: v.scrollTop });
				}
				if (v.current_information) {
					if (typeof budgetLight === 'function') { budgetLight(i,v['current_information'],'open'); }
				}
				else if (typeof budgetLightRestore === 'function') {
					budgetLightRestore(i);
				}
				if (v.visible != 'yes') {
					window.hide();
				}
				if (typeof jawnosWorkspaceWindowRestore == 'function') { jawnosWorkspaceWindowRestore(window, v); }
			},
			error: function(e) {
				// a stored shell that is already standing keeps its slot
				if ($('#window_' + timestamp).length) { return; }
				if (typeof jawnosWindowRestoreStampForget == 'function') { jawnosWindowRestoreStampForget(i, timestamp, v); }
				if (typeof windowTiledRelease == 'function') {
					windowTiledRelease(timestamp);
					windowTiledSettleSoon();
				}
				console.log(e);
			}
		});
	}
}

function windowjOpenSaver(window) {
	var jopen = {};
	var app = window.attr('app');
	jopen[app] = { 'containers': [], 're_details': {}, 'lists': [] };
	var re_data = $('.detail_json[app="' + app + '"]');
	if (re_data.length > 0 && re_data.text() != '' ) {
		var data = re_data.text() || '{}';
		jopen[app]['re_details'] = JSON.parse(data);
	}
	jopen[app]['configure'] = [];
	jopen[app]['attribute'] = [];
	$('.app_configure_input[app="' + app + '"]').each(function(i,v) {
		if ($(v).is(':visible')) {
			jopen[app]['configure'].push($(v).attr('setting'));
		}
	});
	$('.attribute_contents[app="' + app + '"]').each(function(i,v) {
		if ($(v).is(':visible')) {
			jopen[app]['attribute'].push($(v).attr('uuid'));
		}
	});
	$.each(appt_containers, function(no,noc) {
		var container = window.find('.' + no);
		if (container.is(':visible')) {
			jopen[app]['containers'].push(no);
		}
	});
	if (window.attr('app') == 'configure') {
		$.each(config_appt_containers, function(no,noc) {
			var container = window.find('#' + no);
			if (container.is(':visible')) {
				jopen[app]['containers'].push(no);
			}
		});
		// The panel is tall and the reader may be deep in it; the offset rides
		// with the open panel so a re-render (a theme's icon set, say) can put
		// them back where they were.
		var configure_scroller = window.find('#configure');
		jopen[app]['scroll'] = configure_scroller.length ? (configure_scroller.scrollTop() || 0) : 0;
	}
	window.find('.appointment_list').each(function(i,v) {
		if ($(v).is(':visible')) {
			var uuid = $(v).closest('.appointment_detail').attr('uuid');
			var list = $(v).attr('list');
			jopen[app]['lists'].push({ 'uuid': uuid, 'list': list });
		}
	});
	return jopen;
}

var windowjOpenerStatus = {};
var windowjOpenerTimers = {};
function windowjOpener(window,v) {
	var app = window.attr('app');
	if (!v || !v.jopen || !v.jopen[app]) { return; }

	if (windowjOpenerTimers[app]) {
		clearInterval(windowjOpenerTimers[app]);
		windowjOpenerTimers[app] = null;
	}
	windowjOpenerStatus[app] = 'running';

	var state = v.jopen[app];
	var containers = state.containers || [];

	if (containers.length > 0) {
		$.each(containers, function(no,noc) {

			if (noc == 're_details' && state.re_details && state.re_details['app']) {
				var jdata = JSON.stringify(state.re_details);
				$('.detail_json[app="' + app + '"]').text(jdata);
				$('.re_details[app="' + app + '"]').show();
				appointmentDetailsUpdater(app);
			}
			else {
				if (app == 'configure') {
					var c = window.find('#' + config_appt_containers[noc]);
					c.attr('original_text', c.text());
					c.trigger('click');

				}
				else {
					window.find('.' + appt_containers[noc]).trigger('click');
				}
			}
		});
	}

	var attempts = 0;
	windowjOpenerTimers[app] = setInterval(function() {
		attempts++;
		var jopenSuccess = 0;
		$.each(containers, function(no,noc) {
			var selector = (app == 'configure' ? '#' : '.') + noc;
			if (window.find(selector).is(':visible')) {
				jopenSuccess++;
			}
		});
		var complete = (jopenSuccess == containers.length);
		// give up after a while so a container that never loads can't leak an interval
		if (complete || attempts >= 20) {
			if (complete) {
				$.each(state.configure || [], function(i, s) {
					$('.app_configure_input[app="' + app + '"][setting="' + s + '"]').show();
				});
				$.each(state.attribute || [], function(i, s) {
					$('.attribute_contents[app="' + app + '"][uuid="' + s + '"]').show();
					if (!openAttributes[app]) { openAttributes[app] = {}; }
					openAttributes[app][s] = 'open';
				});
				$.each(state.lists || [], function(i, s) {
					$('.appointment_detail[uuid="' + s.uuid + '"]').find('.appointment_list[list="' + s.list + '"]').show();
				});
				if (app == 'configure') {
					// the saved offset is the panel's own; restore it once the saved tab
					// has drawn, and keep the bar visible for the jump
					var at = (state.scroll != null) ? state.scroll : v.scrollTop;
					if (typeof jawnosConfigureScrollRestore === 'function') {
						jawnosConfigureScrollRestore(at || 0);
					}
					else {
						window.find('#configure').scrollTop(at || 0);
					}
				}
				else if (window.attr('scrollTop') != undefined) {
					var scrollTop = window.attr('scrollTop');
					$('#' + (window.attr('timestamp') || 'hey')).scrollTop(scrollTop);
				}
				else {
					$('#' + (window.attr('timestamp') || 'hey')).scrollTop(v.scrollTop);
				}
				windowSaver();
				appActSync(window);
			}
			clearInterval(windowjOpenerTimers[app]);
			windowjOpenerTimers[app] = null;
			windowjOpenerStatus[app] = 'done';
		}
	}, 300);
}



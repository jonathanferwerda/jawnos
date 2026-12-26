/* [[js-split]]
	01_results.js 02_scene_editor.js 03_device_editor.js 04_wiring.js
[[/js-split]] */
// Stage's browser side: run a stored scene, edit scenes and devices, and send
// one capability to a device. The stores and the run/save/delete routes are the
// server's; this file only collects a form, posts it and renders the answer.
//
// One window per copy. A Stage desk may hold several Stage windows; each keeps
// its own view - the pill it is on, its scroll place, the editor it has open,
// the mixer's scene/channel scroll, and the Remote's chosen emitter, device and
// search - keyed by the `.wind` id. Shared truth stays shared: the stored scenes
// and devices are the server's records, the sound plan and patch are one
// reading of the house, and the IR catalogue is one server-side library. Two
// windows render that truth; they do not own two copies of it.
var stageWindows = {};
var stageWindowCurrent = '';

function stageNewState() {
	return {
		id: '',
		pill: 'scenes',
		scroll: 0,
		editor: null,
		scene: '',
		lastRun: null,
		mixer: { scene: '', notes: '', sourceMute: {}, shownLevel: {}, scroll: 0, timer: null },
		remote: { target: '', deviceId: null, notes: '', search: '', hpEcho: null, learn: null, probe: null, verify: null }
	};
}

// ---- resolving the `.wind` -------------------------------------------------
function stageWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' && el) {
		var by_id = document.getElementById(el) || document.getElementById('window_' + el);
		if (by_id) { node = by_id; }
	}
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	var script = document.currentScript;
	if (script && script.closest) {
		var own = script.closest('.wind');
		if (own) { return $(own); }
	}
	return $();
}

function stageFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="stage"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="stage"]').last();
}

function stageResolveWindow(el) {
	var w = stageWind(el);
	if (w.length) { return w; }
	if (el === undefined && stageWindowCurrent) {
		var current = document.getElementById(stageWindowCurrent);
		if (current) { return $(current); }
	}
	// A restore appends the window and then calls the opener; prefer a Stage
	// window that has not been bound yet, then the one in front.
	var unready = $('.wind[app="stage"]').filter(function() {
		return $(this).find('[id="stage"]').length && !$(this).data('stage_bound');
	});
	if (unready.length) { return unready.last(); }
	return stageFrontWindow();
}

function stageWindowId(el) {
	var w = stageResolveWindow(el);
	return w.length ? String(w.attr('id') || '') : '';
}

// The pill a window last showed. Scenes is the first landing; after that the
// window returns to the pill the person left it on. The key is per window so
// two Stage windows can sit on different pills; a new window with a new id
// still opens on the last pill used anywhere.
var stagePillNames = ['mixer', 'scenes', 'devices', 'remote'];

function stagePillKey(id) {
	return 'stage_pill:' + (id || 'main');
}

function stagePillValid(value) {
	return stagePillNames.indexOf(String(value || '')) >= 0;
}

function stagePillRead(id) {
	var pill = '';
	try { pill = localStorage.getItem(stagePillKey(id)) || ''; } catch (e) { pill = ''; }
	if (!stagePillValid(pill)) {
		try { pill = localStorage.getItem('stage_pill') || ''; } catch (e) { pill = ''; }
	}
	return stagePillValid(pill) ? pill : 'scenes';
}

function stagePillWrite(id, pill) {
	if (!stagePillValid(pill)) { return; }
	try {
		localStorage.setItem(stagePillKey(id), pill);
		localStorage.setItem('stage_pill', pill);
	} catch (e) {}
}

// The slot for one window. A new window starts from these defaults except the
// pill, which is the one the person last used (Scenes on the first visit), so a
// reload does not send them back to Scenes.
function stageWindowSlot(id) {
	id = String(id || '');
	if (!Object.prototype.hasOwnProperty.call(stageWindows, id)) {
		var st = stageNewState();
		st.id = id;
		st.pill = stagePillRead(id);
		stageWindows[id] = st;
	}
	return stageWindows[id];
}

function stageWindowFor(el) {
	var id = stageWindowId(el);
	return id ? stageWindowSlot(id) : null;
}

// Make `win` the window every scoped helper below reads. Every entry point (a
// press, a poll tick, an AJAX success) binds before it renders; the `.wind` id
// key is what keeps two windows' paint targets and view state apart.
function stageWindowBind(win) {
	var w = stageResolveWindow(win);
	stageWindowCurrent = w.length ? String(w.attr('id') || '') : '';
	return w;
}

// A selector inside one window. An id is rewritten to an attribute selector so
// a second window carrying the same inner id is not confused with the first.
function stagePick(win, selector) {
	var w = stageWind(win);
	if (!w.length && win && win.jquery) { w = win; }
	if (!w.length) { return $(); }
	var scoped = String(selector || '').replace(/#([A-Za-z0-9_\-]+)/g, '[id="$1"]');
	return w.find(scoped);
}

function stageBind(win) {
	var w = stageWindowBind(win);
	if (!w.length || w.data('stage_bound')) { return w; }
	w.data('stage_bound', 1);
	w.on('pointerdown focusin', function() { stageWindowBind(w); });
	var scope = w.find('#stage').first();
	if (scope.length) {
		scope.on('scroll', function() {
			var st = stageWindowFor(w);
			if (st) { st.scroll = this.scrollTop; }
		});
	}
	return w;
}

function stageScope(el) {
	var w = stageWind(el);
	if (!w.length) {
		if (el === undefined && stageWindowCurrent) {
			var current = document.getElementById(stageWindowCurrent);
			if (current) { w = $(current); }
		}
		if (!w.length) { w = stageResolveWindow(el); }
	}
	if (!w.length) { return $('#stage').first(); }
	return w.find('#stage').first();
}

function stageT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function stageText(tag, className, text) {
	var node = document.createElement(tag);
	if (className) { node.className = className; }
	node.textContent = (text === undefined || text === null) ? '' : String(text);
	return $(node);
}

function stageButton(className, label) {
	return $('<button>', { type: 'button', 'class': className, text: stageT(label) });
}

function stageSplitList(value) {
	return String(value || '').split(',').map(function (item) {
		return item.trim();
	}).filter(function (item) {
		return item.length > 0;
	});
}

function stageSetSelect(select, value) {
	value = (value === undefined || value === null) ? '' : String(value);
	var found = select.find('option').filter(function () { return this.value === value; });
	if (!found.length && value) { select.append($('<option>', { value: value, text: value })); }
	select.val(value);
}

function stageFindScene(name, room) {
	for (var i = 0; i < stageScenes.length; i++) {
		var scene = stageScenes[i];
		if ((scene.name || '') !== name) { continue; }
		if (room !== undefined && (scene.room || '') !== room) { continue; }
		return scene;
	}
	return null;
}

function stageFindDevice(name, room) {
	for (var i = 0; i < stageDevices.length; i++) {
		var device = stageDevices[i];
		if ((device.name || '') !== name) { continue; }
		if (room !== undefined && (device.room || '') !== room) { continue; }
		return device;
	}
	return null;
}

function stageNote(text, win) {
	stageWindowBind(win);
	stageScope().find('.stage_note').text(text);
}

// --------------------------------------------------------------------- pills

// The page is four pills over one visible pane. Mixer and Remote are filled by
// their own scripts, so the shell only swaps the pane and asks the matching
// init to run the first time it is needed. The guards let the page work before
// those scripts land.
function stagePillReady(win) {
	var scope = stageScope(win);
	var ready = scope.data('stage-pill-ready');
	if (!ready) { ready = {}; scope.data('stage-pill-ready', ready); }
	return ready;
}

function stagePillInit(name, win) {
	stageWindowBind(win);
	var ready = stagePillReady();
	if (name === 'mixer' && !ready.mixer && typeof stageMixerInit === 'function') {
		ready.mixer = true;
		stageMixerInit();
	}
	else if (name === 'remote' && !ready.remote && typeof stageRemoteInit === 'function') {
		ready.remote = true;
		stageRemoteInit();
	}
}

function stageShowPill(name, win) {
	var w = stageWindowBind(win);
	var scope = stageScope(w);
	if (!scope.length) { return; }
	var pill = scope.find('.stage_pill[data-pill="' + name + '"]');
	if (!pill.length) { return; }
	var st = stageWindowFor(w);
	if (st) { st.pill = name; }
	stagePillWrite(st ? st.id : stageWindowId(w), name);
	scope.find('.stage_pill').removeClass('is-active').attr('aria-selected', 'false');
	pill.addClass('is-active').attr('aria-selected', 'true');
	scope.find('.stage_pane').attr('hidden', 'hidden').removeClass('is-active');
	scope.find('.stage_pane[data-pill="' + name + '"]').removeAttr('hidden').addClass('is-active');
	if (name === 'mixer' || name === 'remote') { stagePillInit(name); }
}

// ------------------------------------------------------------------- loading

function stageLoad(win) {
	var w = stageWindowBind(win);
	var scope = stageScope(w);
	if (!scope.length) { return; }
	var pending = 3;
	function done() {
		pending--;
		if (pending <= 0) { stageEditorRestore(w); }
	}
	$.ajax({ url: '/manager/stage/scenes', type: 'GET', dataType: 'json' })
		.done(function (response) {
			stageWindowBind(w);
			stageScenes = (response && response.scenes) || [];
			stageRenderScenes();
		})
		.fail(function () {
			stageWindowBind(w);
			stageNote(stageT('I could not read the scenes.'));
		})
		.always(done);
	$.ajax({ url: '/manager/stage/devices', type: 'GET', dataType: 'json' })
		.done(function (response) {
			stageWindowBind(w);
			stageDevices = (response && response.devices) || [];
			stageRenderDevices();
		})
		.fail(function () {
			stageWindowBind(w);
			stageNote(stageT('I could not read the devices.'));
		})
		.always(done);
	$.ajax({ url: '/manager/stage/state', type: 'GET', dataType: 'json' })
		.done(function (response) {
			stageWindowBind(w);
			stageState = (response && typeof response === 'object') ? response : {};
			stageRenderRooms();
		})
		.fail(function () {
			stageWindowBind(w);
			stageState = {};
			stageRenderRooms();
		})
		.always(done);
}

// A window restored from a saved record reopens the editor it had open. Both
// lists have landed by the time this runs, so a recorded scene or device can be
// resolved from the shared store.
function stageEditorRestore(win) {
	stageWindowBind(win);
	var st = stageWindowFor(win);
	if (!st || !st.editor) { return; }
	var editor = st.editor;
	if (editor.kind === 'scene') {
		stageOpenSceneEditor(editor.name ? stageFindScene(editor.name, editor.room) : null);
	}
	else if (editor.kind === 'device') {
		stageOpenDeviceEditor(editor.name ? stageFindDevice(editor.name, editor.room) : null);
	}
}

function stageRenderScenes() {
	var list = stageScope().find('.stage_scenes');
	if (!list.length) { return; }
	list.empty();
	stageScenes.forEach(function (scene) {
		var row = $('<li>', {
			'class': 'stage_scene',
			'data-scene': scene.name || '',
			'data-room': scene.room || '',
			'data-version': scene.version === undefined ? '' : scene.version
		});
		row.append(stageText('span', 'stage_scene_name', scene.name || ''));
		row.append(stageText('span', 'stage_scene_room', scene.room || ''));
		row.append(stageText('span', 'stage_scene_mode', scene.mode || ''));
		var actions = stageText('span', 'stage_scene_actions', '');
		actions.append(stageButton('stage_scene_run', 'Run'));
		actions.append(stageButton('stage_scene_edit', 'Edit'));
		actions.append(stageButton('stage_scene_delete', 'Delete'));
		row.append(actions);
		list.append(row);
	});
	// The Mixer pill's scene picker reads the same list; refill it when the
	// list lands after the mixer was drawn.
	if (typeof stageMixerSceneOptions === 'function') { stageMixerSceneOptions(); }
}

function stageRenderDevices() {
	var scope = stageScope();
	var list = scope.find('.stage_devices');
	if (!list.length) {
		list = $('<ul>', { 'class': 'stage_devices' });
		scope.find('.stage_devices_title').after(list);
	}
	list.empty();
	if (!stageDevices.length) {
		list.attr('hidden', 'hidden');
		if (!scope.find('.stage_no_devices').length) {
			scope.find('.stage_devices_title').after($('<p>', { 'class': 'stage_no_devices', text: stageT('No devices yet') }));
		}
		return;
	}
	list.removeAttr('hidden');
	scope.find('.stage_no_devices').remove();
	stageDevices.forEach(function (device) {
		var row = $('<li>', {
			'class': 'stage_device',
			'data-device': device.name || '',
			'data-room': device.room || '',
			'data-version': device.version === undefined ? '' : device.version
		});
		row.append(stageText('span', 'stage_device_name', device.name || ''));
		row.append(stageText('span', 'stage_device_room', device.room || ''));
		row.append(stageText('span', 'stage_device_kind', device.kind || ''));
		row.append(stageText('span', 'stage_device_capabilities', (device.capabilities || []).join(', ')));
		var actions = stageText('span', 'stage_device_actions', '');
		actions.append(stageButton('stage_device_edit', 'Edit'));
		actions.append(stageButton('stage_device_command', 'Command'));
		actions.append(stageButton('stage_device_delete', 'Delete'));
		row.append(actions);
		list.append(row);
	});
}

// One card per stored room, with the house player's now-playing track and the
// room's last scene result. The state route carries rooms, decks and runs.
function stageRenderRooms() {
	var holder = stageScope().find('.stage_room_cards');
	if (!holder.length) { return; }
	holder.empty();
	var state = (typeof stageState === 'object' && stageState) ? stageState : {};
	var rooms = (state.rooms && state.rooms.length) ? state.rooms : [];
	var transport = (state.decks && state.decks.audio && state.decks.audio.transport) || {};
	var now = (transport.playing && (transport.title || transport.artist))
		? [ transport.title || '', transport.artist || '' ].filter(function (part) { return !!part; }).join(' - ')
		: '';
	if (!rooms.length) {
		holder.append($('<p>', { 'class': 'stage_room_empty', text: stageT('No rooms yet') }));
		return;
	}
	rooms.forEach(function (room) {
		var card = $('<div>', { 'class': 'stage_room_card', 'data-room': room.name || '' });
		card.append(stageText('span', 'stage_room_name', room.name || ''));
		if (room.audio_zone) { card.append(stageText('span', 'stage_room_zone', room.audio_zone)); }
		card.append(stageText('span', 'stage_room_now_playing', now || stageT('Nothing playing')));
		if (room.default_scene) { card.append(stageText('span', 'stage_room_scene', room.default_scene)); }
		holder.append(card);
	});
}

function stageAllOff(win) {
	var w = stageWindowBind(win);
	$.ajax({ url: '/manager/stage/run', type: 'POST', dataType: 'json', data: { scene: 'all_off' } })
		.done(function (response) {
			stageWindowBind(w);
			stageShowRun(response || {}, w);
			stageLoad(w);
		})
		.fail(function () {
			stageWindowBind(w);
			stageNote(stageT('The all off scene could not run.'));
		});
}


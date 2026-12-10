/* [[js-split]]
	01_results.js 02_scene_editor.js 03_device_editor.js 04_wiring.js
[[/js-split]] */
// Stage's browser side: run a stored scene, edit scenes and devices, and send
// one capability to a device. The stores and the run/save/delete routes are the
// server's; this file only collects a form, posts it and renders the answer.

var stageScenes = [];
var stageDevices = [];

function stageScope() {
	return $('#stage').first();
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

function stageNote(text) {
	stageScope().find('.stage_note').text(text);
}

// --------------------------------------------------------------------- pills

// The page is four pills over one visible pane. Mixer and Remote are filled by
// their own scripts, so the shell only swaps the pane and asks the matching
// init to run the first time it is needed. The guards let the page work before
// those scripts land.
function stagePillReady() {
	var scope = stageScope();
	var ready = scope.data('stage-pill-ready');
	if (!ready) { ready = {}; scope.data('stage-pill-ready', ready); }
	return ready;
}

function stagePillInit(name) {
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

function stageShowPill(name) {
	var scope = stageScope();
	if (!scope.length) { return; }
	var pill = scope.find('.stage_pill[data-pill="' + name + '"]');
	if (!pill.length) { return; }
	scope.find('.stage_pill').removeClass('is-active').attr('aria-selected', 'false');
	pill.addClass('is-active').attr('aria-selected', 'true');
	scope.find('.stage_pane').attr('hidden', 'hidden').removeClass('is-active');
	scope.find('.stage_pane[data-pill="' + name + '"]').removeAttr('hidden').addClass('is-active');
	if (name === 'mixer' || name === 'remote') { stagePillInit(name); }
}

// ------------------------------------------------------------------- loading

function stageLoad() {
	var scope = stageScope();
	if (!scope.length) { return; }
	$.ajax({ url: '/manager/stage/scenes', type: 'GET', dataType: 'json' })
		.done(function (response) {
			stageScenes = (response && response.scenes) || [];
			stageRenderScenes();
		})
		.fail(function () {
			stageNote(stageT('I could not read the scenes.'));
		});
	$.ajax({ url: '/manager/stage/devices', type: 'GET', dataType: 'json' })
		.done(function (response) {
			stageDevices = (response && response.devices) || [];
			stageRenderDevices();
		})
		.fail(function () {
			stageNote(stageT('I could not read the devices.'));
		});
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


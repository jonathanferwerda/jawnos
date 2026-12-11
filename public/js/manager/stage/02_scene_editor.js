// -------------------------------------------------------------- scene editor

function stageStepTypeChanged(row) {
	var type = row.find('.stage_step_type').val();
	var deviceStep = (type === 'device' || type === 'ir' || type === 'pin');
	row.find('.stage_step_device, .stage_step_capability, .stage_step_value, .stage_step_delay, .stage_step_fade').toggle(deviceStep);
	row.find('.stage_step_query, .stage_step_machine').toggle(type === 'music');
	row.find('.stage_step_ms').toggle(type === 'delay');
	row.find('.stage_step_mixer_target, .stage_step_mixer_name, .stage_step_mixer_param, .stage_step_mixer_value').toggle(type === 'mixer');
}

function stageStepRow(step) {
	step = step || {};
	var row = $('<div>', { 'class': 'stage_step' });
	var originalSet = $.extend({}, step.set || {});
	var originalCapability = Object.keys(originalSet)[0] || 'power';
	var type = step.type || (step.device ? 'device' : 'device');
	if (type === 'volume') { type = 'mode'; }

	var typeSelect = $('<select>', { 'class': 'stage_step_type' });
	['device', 'music', 'delay', 'mode', 'mixer', 'noop', 'ir', 'pin'].forEach(function (value) {
		typeSelect.append($('<option>', { value: value, text: value }));
	});
	typeSelect.val(type);
	row.append(typeSelect);

	var deviceSelect = $('<select>', { 'class': 'stage_step_device' });
	deviceSelect.append($('<option>', { value: '', text: stageT('Choose a device') }));
	stageDevices.forEach(function (device) {
		var label = device.name || '';
		if (device.room) { label += ' (' + device.room + ')'; }
		deviceSelect.append($('<option>', { value: device.name || '', text: label }));
	});
	deviceSelect.val(step.device || '');
	row.append(deviceSelect);

	var capabilitySelect = $('<select>', { 'class': 'stage_step_capability' });
	['power', 'input', 'volume', 'mode', 'play', 'output', 'screen', 'look', 'ir', 'pin', 'fade'].forEach(function (value) {
		capabilitySelect.append($('<option>', { value: value, text: value }));
	});
	capabilitySelect.val(originalCapability);
	row.append(capabilitySelect);

	var valueInput = $('<input>', { type: 'text', 'class': 'stage_step_value', placeholder: stageT('Value') });
	valueInput.val(originalSet[originalCapability] === undefined ? '' : originalSet[originalCapability]);
	row.append(valueInput);

	var delayInput = $('<input>', { type: 'number', 'class': 'stage_step_delay', placeholder: stageT('Delay ms') });
	delayInput.val(step.delay_ms || '');
	row.append(delayInput);

	var fadeInput = $('<input>', { type: 'number', 'class': 'stage_step_fade', placeholder: stageT('Fade ms') });
	fadeInput.val(step.fade_ms || '');
	row.append(fadeInput);

	var queryInput = $('<input>', { type: 'text', 'class': 'stage_step_query', placeholder: stageT('Music query') });
	queryInput.val(step.query || '{music_query}');
	row.append(queryInput);

	var machineInput = $('<input>', { type: 'text', 'class': 'stage_step_machine', placeholder: stageT('Machine') });
	machineInput.val(step.machine || '{machine}');
	row.append(machineInput);

	var msInput = $('<input>', { type: 'number', 'class': 'stage_step_ms', placeholder: stageT('Milliseconds') });
	msInput.val(step.ms || '');
	row.append(msInput);

	// One fader of the house mix: where it lives (a patch route or source by
	// number, a house channel or an app by name), which control, and its
	// value. The runner writes it through the Sound app's own routes.
	var mixerTarget = $('<select>', { 'class': 'stage_step_mixer_target' });
	['patch_route', 'patch_source', 'channel', 'app'].forEach(function (value) {
		mixerTarget.append($('<option>', { value: value, text: value }));
	});
	mixerTarget.val(step.target === 'route' ? 'patch_route' : (step.target || 'patch_route'));
	row.append(mixerTarget);

	var mixerName = $('<input>', {
		type: 'text', 'class': 'stage_step_mixer_name',
		placeholder: stageT('Route, source, channel or app'),
	});
	mixerName.val(step.name !== undefined && step.name !== null ? step.name
		: (step.index !== undefined && step.index !== null ? step.index
			: (step.route !== undefined && step.route !== null ? step.route
				: (step.source !== undefined && step.source !== null ? step.source : ''))));
	row.append(mixerName);

	var mixerParam = $('<select>', { 'class': 'stage_step_mixer_param' });
	['gain', 'pan', 'mute', 'volume', 'level'].forEach(function (value) {
		mixerParam.append($('<option>', { value: value, text: value }));
	});
	mixerParam.val(step.param || 'gain');
	row.append(mixerParam);

	var mixerValue = $('<input>', {
		type: 'text', 'class': 'stage_step_mixer_value', placeholder: stageT('Value'),
	});
	mixerValue.val(step.value === undefined || step.value === null ? '' : step.value);
	row.append(mixerValue);

	row.append(stageButton('stage_step_remove', 'Remove'));
	row.data('step', step);
	row.data('originalCapability', originalCapability);
	row.data('originalSet', originalSet);
	stageStepTypeChanged(row);
	return row;
}

function stageCollectStep(row) {
	var type = row.find('.stage_step_type').val();
	var step = { type: type };
	if (type === 'device' || type === 'ir' || type === 'pin') {
		var device = row.find('.stage_step_device').val();
		if (device) { step.device = device; }
		var capability = row.find('.stage_step_capability').val();
		var value = row.find('.stage_step_value').val();
		var set = $.extend({}, row.data('originalSet') || {});
		var originalCapability = row.data('originalCapability');
		if (originalCapability && originalCapability !== capability) { delete set[originalCapability]; }
		if (capability) { set[capability] = value; }
		step.set = set;
		var delay = row.find('.stage_step_delay').val();
		if (delay !== '' && !isNaN(Number(delay))) { step.delay_ms = Number(delay); }
		var fade = row.find('.stage_step_fade').val();
		if (fade !== '' && !isNaN(Number(fade))) { step.fade_ms = Number(fade); }
	}
	else if (type === 'music') {
		step.query = row.find('.stage_step_query').val() || '{music_query}';
		step.machine = row.find('.stage_step_machine').val() || '{machine}';
	}
	else if (type === 'delay') {
		var ms = Number(row.find('.stage_step_ms').val() || 0);
		step.ms = isNaN(ms) ? 0 : ms;
	}
	else if (type === 'mixer') {
		var target = row.find('.stage_step_mixer_target').val();
		var who = $.trim(row.find('.stage_step_mixer_name').val() || '');
		step.target = target;
		step.param = row.find('.stage_step_mixer_param').val();
		step.value = $.trim(row.find('.stage_step_mixer_value').val() || '');
		if (target === 'patch_route' || target === 'patch_source') {
			step.index = who;
		}
		else if (who) {
			step.name = who;
		}
	}
	return step;
}

function stageEditorError(editor, text) {
	editor.find('.stage_editor_error').text(text || '');
}

function stageOpenSceneEditor(scene, win) {
	var w = stageWindowBind(win);
	var st = stageWindowFor(w);
	if (st) {
		st.editor = scene
			? { kind: 'scene', name: scene.name || '', room: scene.room || '' }
			: { kind: 'scene', name: '', room: '' };
	}
	var scope = stageScope(w);
	var editor = scope.find('.stage_scene_editor');
	scope.find('.stage_device_editor').attr('hidden', 'hidden');
	editor.removeAttr('hidden');
	editor.find('.stage_scene_version').val(scene && scene.version ? scene.version : '');
	editor.find('.stage_scene_name_input').val(scene ? (scene.name || '') : '');
	editor.find('.stage_scene_room_input').val(scene ? (scene.room || '') : '');
	stageSetSelect(editor.find('.stage_scene_kind_input'), scene && scene.kind ? scene.kind : 'home');
	stageSetSelect(editor.find('.stage_scene_mode_input'), scene && scene.mode ? scene.mode : 'movie');
	editor.find('.stage_scene_modes_input').val(scene && $.isArray(scene.modes) ? scene.modes.join(', ') : '');
	editor.find('.stage_scene_params_input').val(scene && $.isArray(scene.params) ? scene.params.join(', ') : '');
	editor.find('.stage_editor_steps').empty();
	(scene && $.isArray(scene.steps) ? scene.steps : []).forEach(function (step) {
		editor.find('.stage_editor_steps').append(stageStepRow(step));
	});
	stageEditorError(editor, '');
	editor.find('.stage_scene_name_input').trigger('focus');
}

function stageSaveScene(win) {
	var w = stageWindowBind(win);
	var scope = stageScope(w);
	var editor = scope.find('.stage_scene_editor');
	var scene = {
		name: $.trim(editor.find('.stage_scene_name_input').val()),
		room: $.trim(editor.find('.stage_scene_room_input').val()),
		kind: editor.find('.stage_scene_kind_input').val(),
		mode: editor.find('.stage_scene_mode_input').val(),
		modes: stageSplitList(editor.find('.stage_scene_modes_input').val()),
		params: stageSplitList(editor.find('.stage_scene_params_input').val()),
		steps: []
	};
	var version = editor.find('.stage_scene_version').val();
	if (version) { scene.version = parseInt(version, 10); }
	editor.find('.stage_step').each(function () {
		scene.steps.push(stageCollectStep($(this)));
	});
	if (!scene.name) {
		stageEditorError(editor, stageT('A scene needs a name.'));
		return;
	}
	$.ajax({
		url: '/manager/stage/scene',
		type: 'POST',
		dataType: 'json',
		data: { scene: JSON.stringify(scene) }
	}).done(function (response) {
		stageWindowBind(w);
		if (!response || !response.ok) {
			stageEditorError(editor, (response && response.error) || stageT('The scene could not be saved.'));
			return;
		}
		editor.attr('hidden', 'hidden');
		var st = stageWindowFor(w);
		if (st) { st.editor = null; }
		stageNote(stageT('Scene saved.'));
		stageLoad(w);
	}).fail(function () {
		stageWindowBind(w);
		stageEditorError(editor, stageT('The scene could not be saved.'));
	});
}


// ------------------------------------------------------------- device editor

function stageDeviceBasicField(key) {
	return $.inArray(key, [
		'name', 'room', 'kind', 'driver', 'brand', 'skin', 'host', 'address', 'relay_host',
		'capabilities', 'state_scope', 'version', 'uuid', 'position', 'updated', 'server_time',
		'ost', 'state'
	]) >= 0;
}

function stageDeviceAdvanced(device) {
	var advanced = {};
	$.each(device || {}, function (key, value) {
		if (stageDeviceBasicField(key)) { return; }
		advanced[key] = value;
	});
	return advanced;
}

function stageOpenDeviceEditor(device, win) {
	var w = stageWindowBind(win);
	var st = stageWindowFor(w);
	if (st) {
		st.editor = device
			? { kind: 'device', name: device.name || '', room: device.room || '' }
			: { kind: 'device', name: '', room: '' };
	}
	var scope = stageScope(w);
	var editor = scope.find('.stage_device_editor');
	scope.find('.stage_scene_editor').attr('hidden', 'hidden');
	editor.removeAttr('hidden');
	editor.find('.stage_device_version').val(device && device.version ? device.version : '');
	editor.find('.stage_device_name_input').val(device ? (device.name || '') : '');
	editor.find('.stage_device_room_input').val(device ? (device.room || '') : '');
	stageSetSelect(editor.find('.stage_device_kind_input'), device && device.kind ? device.kind : 'tv');
	stageSetSelect(editor.find('.stage_device_driver_input'), device && device.driver ? device.driver : 'ir');
	editor.find('.stage_device_brand_input').val(device ? (device.brand || '') : '');
	stageSetSelect(editor.find('.stage_device_skin_input'), device && device.skin ? device.skin : '');
	editor.find('.stage_device_host_input').val(device ? (device.host || '') : '');
	editor.find('.stage_device_address_input').val(device ? (device.address || '') : '');
	editor.find('.stage_device_relay_input').val(device ? (device.relay_host || '') : '');
	editor.find('.stage_device_capabilities_input').val(device && $.isArray(device.capabilities) ? device.capabilities.join(', ') : 'power, input, volume');
	stageSetSelect(editor.find('.stage_device_state_scope_input'), device && device.state_scope ? device.state_scope : 'host');
	editor.find('.stage_device_advanced_input').val(device ? JSON.stringify(stageDeviceAdvanced(device), null, 2) : '');
	stageEditorError(editor, '');
	editor.find('.stage_device_name_input').trigger('focus');
}

function stageSaveDevice(win) {
	var w = stageWindowBind(win);
	var scope = stageScope(w);
	var editor = scope.find('.stage_device_editor');
	var device = {
		name: $.trim(editor.find('.stage_device_name_input').val()),
		room: $.trim(editor.find('.stage_device_room_input').val()),
		kind: editor.find('.stage_device_kind_input').val(),
		driver: editor.find('.stage_device_driver_input').val(),
		brand: $.trim(editor.find('.stage_device_brand_input').val()),
		skin: editor.find('.stage_device_skin_input').val(),
		host: $.trim(editor.find('.stage_device_host_input').val()),
		address: $.trim(editor.find('.stage_device_address_input').val()),
		relay_host: $.trim(editor.find('.stage_device_relay_input').val()),
		capabilities: stageSplitList(editor.find('.stage_device_capabilities_input').val()),
		state_scope: editor.find('.stage_device_state_scope_input').val()
	};
	if (!device.name) {
		stageEditorError(editor, stageT('A device needs a name.'));
		return;
	}
	var advanced = {};
	var advancedText = $.trim(editor.find('.stage_device_advanced_input').val());
	if (advancedText) {
		try { advanced = JSON.parse(advancedText); }
		catch (error) {
			stageEditorError(editor, stageT('The driver fields are not valid JSON.'));
			return;
		}
		if (!advanced || typeof advanced !== 'object' || $.isArray(advanced)) {
			stageEditorError(editor, stageT('The driver fields must be a JSON object.'));
			return;
		}
	}
	var payload = $.extend({}, advanced, device);
	var version = editor.find('.stage_device_version').val();
	if (version) { payload.version = parseInt(version, 10); }
	$.ajax({
		url: '/manager/stage/device',
		type: 'POST',
		dataType: 'json',
		data: { device: JSON.stringify(payload) }
	}).done(function (response) {
		stageWindowBind(w);
		if (!response || !response.ok) {
			stageEditorError(editor, (response && response.error) || stageT('The device could not be saved.'));
			return;
		}
		editor.attr('hidden', 'hidden');
		var st = stageWindowFor(w);
		if (st) { st.editor = null; }
		stageNote(stageT('Device saved.'));
		stageLoad(w);
	}).fail(function () {
		stageWindowBind(w);
		stageEditorError(editor, stageT('The device could not be saved.'));
	});
}

function stageCloseEditors(win) {
	stageWindowBind(win);
	var st = stageWindowFor(win);
	if (st) { st.editor = null; }
	stageScope().find('.stage_scene_editor, .stage_device_editor').attr('hidden', 'hidden');
}


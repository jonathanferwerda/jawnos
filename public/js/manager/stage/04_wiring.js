// ------------------------------------------------------------------- wiring

$(document).on('click', '.stage_pill', function () {
	stageShowPill($(this).attr('data-pill'));
});

$(document).on('click', '.stage_refresh', function () {
	stageLoad();
});

$(document).on('click', '.stage_new_scene', function () {
	stageOpenSceneEditor(null);
});

$(document).on('click', '.stage_new_device', function () {
	stageOpenDeviceEditor(null);
});

$(document).on('click', '.stage_editor_cancel', function () {
	stageCloseEditors();
});

$(document).on('click', '.stage_scene_run', function () {
	var row = $(this).closest('.stage_scene');
	stageRunScene(row.attr('data-scene'), row.attr('data-room'));
});

$(document).on('click', '.stage_scene_edit', function () {
	var row = $(this).closest('.stage_scene');
	stageOpenSceneEditor(stageFindScene(row.attr('data-scene'), row.attr('data-room')));
});

$(document).on('click', '.stage_scene_delete', function () {
	var row = $(this).closest('.stage_scene');
	stageDelete('scene', row.attr('data-scene'), row.attr('data-room'));
});

$(document).on('click', '.stage_device_edit', function () {
	var row = $(this).closest('.stage_device');
	stageOpenDeviceEditor(stageFindDevice(row.attr('data-device'), row.attr('data-room')));
});

$(document).on('click', '.stage_device_command', function () {
	var row = $(this).closest('.stage_device');
	stageCommandDevice(row.attr('data-device'), row.attr('data-room'));
});

$(document).on('click', '.stage_device_delete', function () {
	var row = $(this).closest('.stage_device');
	stageDelete('device', row.attr('data-device'), row.attr('data-room'));
});

$(document).on('change', '.stage_step_type', function () {
	stageStepTypeChanged($(this).closest('.stage_step'));
});

$(document).on('click', '.stage_step_add', function () {
	stageScope().find('.stage_editor_steps').append(stageStepRow({ type: 'device' }));
});

$(document).on('click', '.stage_step_remove', function () {
	$(this).closest('.stage_step').remove();
});

$(document).on('click', '.stage_scene_save', function () {
	stageSaveScene();
});

$(document).on('click', '.stage_device_save', function () {
	stageSaveDevice();
});

function stageInit() {
	if (!stageScope().length) { return; }
	var active = stageScope().find('.stage_pill.is-active').attr('data-pill') || 'scenes';
	stageShowPill(active);
	// Both filled-in pills are asked to start with the page, whether or not the
	// reader opens them first; each is a no-op until its own script lands.
	stagePillInit('mixer');
	stagePillInit('remote');
	stageLoad();
}

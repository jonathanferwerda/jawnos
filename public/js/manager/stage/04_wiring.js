// ------------------------------------------------------------------- wiring

$(document).on('click', '.stage_pill', function () {
	stageWindowBind(this);
	stageShowPill($(this).attr('data-pill'));
});

$(document).on('click', '.stage_refresh', function () {
	stageWindowBind(this);
	stageLoad();
});

$(document).on('click', '.stage_all_off', function () {
	stageWindowBind(this);
	stageAllOff(this);
});

$(document).on('click', '.stage_new_scene', function () {
	stageWindowBind(this);
	stageOpenSceneEditor(null);
});

$(document).on('click', '.stage_new_device', function () {
	stageWindowBind(this);
	stageOpenDeviceEditor(null);
});

$(document).on('click', '.stage_editor_cancel', function () {
	stageWindowBind(this);
	stageCloseEditors();
});

$(document).on('click', '.stage_scene_run', function () {
	stageWindowBind(this);
	var row = $(this).closest('.stage_scene');
	stageRunScene(row.attr('data-scene'), row.attr('data-room'));
});

$(document).on('click', '.stage_scene_edit', function () {
	stageWindowBind(this);
	var row = $(this).closest('.stage_scene');
	stageOpenSceneEditor(stageFindScene(row.attr('data-scene'), row.attr('data-room')));
});

$(document).on('click', '.stage_scene_delete', function () {
	stageWindowBind(this);
	var row = $(this).closest('.stage_scene');
	stageDelete('scene', row.attr('data-scene'), row.attr('data-room'), this);
});

$(document).on('click', '.stage_device_edit', function () {
	stageWindowBind(this);
	var row = $(this).closest('.stage_device');
	stageOpenDeviceEditor(stageFindDevice(row.attr('data-device'), row.attr('data-room')));
});

$(document).on('click', '.stage_device_command', function () {
	stageWindowBind(this);
	var row = $(this).closest('.stage_device');
	stageCommandDevice(row.attr('data-device'), row.attr('data-room'));
});

$(document).on('click', '.stage_device_delete', function () {
	stageWindowBind(this);
	var row = $(this).closest('.stage_device');
	stageDelete('device', row.attr('data-device'), row.attr('data-room'), this);
});

$(document).on('change', '.stage_step_type', function () {
	stageWindowBind(this);
	stageStepTypeChanged($(this).closest('.stage_step'));
});

$(document).on('click', '.stage_step_add', function () {
	stageWindowBind(this);
	stageScope().find('.stage_editor_steps').append(stageStepRow({ type: 'device' }));
});

$(document).on('click', '.stage_step_remove', function () {
	$(this).closest('.stage_step').remove();
});

$(document).on('click', '.stage_scene_save', function () {
	stageWindowBind(this);
	stageSaveScene();
});

$(document).on('click', '.stage_device_save', function () {
	stageWindowBind(this);
	stageSaveDevice();
});

function stageInit(win) {
	var w = stageBind(win || stageResolveWindow());
	if (!w.length) { return; }
	var st = stageWindowFor(w);
	var active = (st && st.pill) || stageScope(w).find('.stage_pill.is-active').attr('data-pill') || 'scenes';
	stageShowPill(active, w);
	// Both filled-in pills are asked to start with the page, whether or not the
	// reader opens them first; each is a no-op until its own script lands.
	stageWindowBind(w);
	stagePillInit('mixer');
	stagePillInit('remote');
	stageLoad(w);
	// The scroll place belongs to this window, not to the page.
	if (st && stageScope(w).length) { stageScope(w).scrollTop(st.scroll || 0); }
}

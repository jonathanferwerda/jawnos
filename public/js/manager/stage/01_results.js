// --------------------------------------------------------------- run result

function stageStepSummary(step) {
	var label = step.type || '';
	if (step.device) { label += ' ' + step.device; }
	if (step.capability) { label += ' ' + step.capability; }
	if (step.assumed) { label += ' (' + stageT('assumed') + ')'; }
	else if (step.skipped) { label += ' (' + stageT('skipped') + ')'; }
	else if (step.ok) { label += ' (' + stageT('ok') + ')'; }
	else { label += ' (' + stageT('failed') + ')'; }
	if (step.error) { label += ': ' + step.error; }
	return label;
}

function stageAppendStep(container, step) {
	container.append($('<div>', {
		'class': 'stage_run_step',
		text: step.speech || stageStepSummary(step)
	}));
}

function stageShowRun(response, win) {
	stageWindowBind(win);
	var scope = stageScope();
	var box = scope.find('.stage_result');
	box.empty().removeAttr('hidden');
	box.append($('<h4>', { text: stageT('Last run') }));
	box.append($('<p>', {
		text: (response && response.scene ? response.scene : '') +
			(response && response.ok ? stageT(' finished.') : stageT(' did not finish.'))
	}));
	if (response && response.mode) {
		box.append($('<p>', {
			text: stageT('Mode') + ': ' + (response.mode.mode || '') +
				(response.mode.volume === undefined || response.mode.volume === null
					? '' : ' \u00b7 ' + stageT('Volume') + ' ' + response.mode.volume)
		}));
	}
	(response && response.steps ? response.steps : []).forEach(function (step) {
		stageAppendStep(box, step);
	});
	if (response && response.error) {
		box.append($('<p>', { 'class': 'stage_error', text: response.error }));
	}
	var st = stageWindowFor(win);
	if (st) { st.lastRun = response || null; }
	var run = response && response.run;
	if (run && run.uuid) {
		box.append($('<button>', {
			type: 'button',
			'class': 'hover stage_run_delete',
			'data-uuid': run.uuid,
			text: (typeof jawnosT === 'function') ? jawnosT('Delete run') : 'Delete run'
		}));
	}
	stageNote(response && response.ok ? stageT('Last run finished.') : stageT('Last run did not finish.'));
}

function stageShowCommand(response, device, win) {
	stageWindowBind(win);
	var box = stageScope().find('.stage_result');
	box.empty().removeAttr('hidden');
	box.append($('<h4>', { text: stageT('Device command') }));
	box.append($('<p>', { text: device || (response && response.device) || '' }));
	stageAppendStep(box, response || {});
}

function stageRunScene(name, room, win) {
	var w = stageWindowBind(win);
	var box = stageScope(w).find('.stage_result');
	box.empty().removeAttr('hidden');
	box.append($('<p>', { text: stageT('Running...') }));
	$.ajax({
		url: '/manager/stage/run',
		type: 'POST',
		dataType: 'json',
		data: { scene: name, room: room || '', timestamp: Date.now() }
	}).done(function (response) {
		stageWindowBind(w);
		stageShowRun(response || {}, w);
		stageLoad(w);
	}).fail(function () {
		stageWindowBind(w);
		box.empty().append($('<p>', { 'class': 'stage_error', text: stageT('The scene could not run.') }));
	});
}

function stageCommandDevice(device, room, win) {
	var w = stageWindowBind(win);
	// The house's own one-line question, not the browser's box: the phone and the
	// desktop ask the same way, and Cancel leaves the device alone.
	jawnosPrompt(stageT('Capability (power, input, volume)'), 'power', function (capability) {
		jawnosPrompt(stageT('Value'), 'on', function (value) {
			$.ajax({
				url: '/manager/stage/device/command',
				type: 'POST',
				dataType: 'json',
				data: { device: device, room: room || '', capability: capability, value: value }
			}).done(function (response) {
				stageWindowBind(w);
				stageShowCommand(response || {}, device, w);
				stageLoad(w);
			}).fail(function () {
				stageWindowBind(w);
				stageScope(w).find('.stage_result').empty().removeAttr('hidden')
					.append($('<p>', { 'class': 'stage_error', text: stageT('The device did not answer.') }));
			});
		});
	});
}

function stageDelete(kind, name, room, win) {
	var w = stageWindowBind(win);
	var question = (kind === 'scene') ? stageT('Delete this scene?') : stageT('Delete this device?');
	// The same house question as the rest of the program: OK deletes, Cancel keeps it.
	jawnosConfirm(question, function () {
		$.ajax({
			url: '/manager/stage/delete',
			type: 'POST',
			dataType: 'json',
			data: { kind: kind, name: name, room: room || '' }
		}).done(function (response) {
			stageWindowBind(w);
			if (response && response.ok) {
				stageNote(stageT('Deleted.'));
				stageLoad(w);
			}
			else {
				stageNote((response && response.error) || stageT('The record could not be deleted.'));
			}
		}).fail(function () {
			stageWindowBind(w);
			stageNote(stageT('The record could not be deleted.'));
		});
	});
}

// Last run's Delete run: one run, tombstoned like a scene or a device.
$(document).on('click', '.stage_run_delete', function() {
	var w = stageWindowBind(this);
	var uuid = String($(this).attr('data-uuid') || '');
	if (!uuid) { return; }
	jawnosConfirm(stageT('Delete this run?'), function() {
		$.ajax({
			url: '/manager/stage/delete',
			type: 'POST',
			dataType: 'json',
			data: { kind: 'run', uuid: uuid, timestamp: Date.now() }
		}).done(function(response) {
			stageWindowBind(w);
			if (response && response.ok) {
				stageScope(w).find('.stage_result').empty().attr('hidden', 'hidden');
				stageNote(stageT('Deleted.'));
				stageLoad(w);
			}
			else {
				stageNote((response && response.error) || stageT('The run could not be deleted.'));
			}
		}).fail(function() {
			stageWindowBind(w);
			stageNote(stageT('The run could not be deleted.'));
		});
	});
});


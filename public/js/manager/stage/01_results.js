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

function stageShowRun(response) {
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
	stageNote(response && response.ok ? stageT('Last run finished.') : stageT('Last run did not finish.'));
}

function stageShowCommand(response, device) {
	var box = stageScope().find('.stage_result');
	box.empty().removeAttr('hidden');
	box.append($('<h4>', { text: stageT('Device command') }));
	box.append($('<p>', { text: device || (response && response.device) || '' }));
	stageAppendStep(box, response || {});
}

function stageRunScene(name, room) {
	var box = stageScope().find('.stage_result');
	box.empty().removeAttr('hidden');
	box.append($('<p>', { text: stageT('Running...') }));
	$.ajax({
		url: '/manager/stage/run',
		type: 'POST',
		dataType: 'json',
		data: { scene: name, room: room || '', timestamp: Date.now() }
	}).done(function (response) {
		stageShowRun(response || {});
		stageLoad();
	}).fail(function () {
		box.empty().append($('<p>', { 'class': 'stage_error', text: stageT('The scene could not run.') }));
	});
}

function stageCommandDevice(device, room) {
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
				stageShowCommand(response || {}, device);
				stageLoad();
			}).fail(function () {
				stageScope().find('.stage_result').empty().removeAttr('hidden')
					.append($('<p>', { 'class': 'stage_error', text: stageT('The device did not answer.') }));
			});
		});
	});
}

function stageDelete(kind, name, room) {
	var question = (kind === 'scene') ? stageT('Delete this scene?') : stageT('Delete this device?');
	// The same house question as the rest of the program: OK deletes, Cancel keeps it.
	jawnosConfirm(question, function () {
		$.ajax({
			url: '/manager/stage/delete',
			type: 'POST',
			dataType: 'json',
			data: { kind: kind, name: name, room: room || '' }
		}).done(function (response) {
			if (response && response.ok) {
				stageNote(stageT('Deleted.'));
				stageLoad();
			}
			else {
				stageNote((response && response.error) || stageT('The record could not be deleted.'));
			}
		}).fail(function () {
			stageNote(stageT('The record could not be deleted.'));
		});
	});
}


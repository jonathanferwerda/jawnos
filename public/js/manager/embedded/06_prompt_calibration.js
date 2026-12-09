// --- a pin's prompt and a pot's calibration ----------------------------------
// A prompt is a sentence in the person's words. The manager compiles it once
// when it is saved and stores the Guide action; a press then runs that stored
// action, so the panel shows what will run before anyone touches the pin. The
// calibration is the pot's raw-to-value range, saved as one object.
function embeddedPromptSourceWord(source) {
	if (source == 'builtin') { return jawnosT('a built-in rule'); }
	if (source == 'rule') { return jawnosT('a rule'); }
	if (source == 'fast') { return jawnosT('a learned answer'); }
	return source || '';
}

function embeddedPromptActionLine(action, source) {
	if (!action || typeof action != 'object') { return ''; }
	var app = action.app || '';
	var verb = action.do || action.action || '';
	if (!app && !verb) { return ''; }
	var line = jawnosT('Will run:');
	if (app) { line += ' ' + app + ' ·'; }
	if (verb) { line += ' ' + verb; }
	var word = embeddedPromptSourceWord(source);
	if (word) { line += ' (' + word + ')'; }
	return line;
}

function embeddedPromptError(error) {
	if (error == 'empty') { return jawnosT('Type what this pin should do, then try again.'); }
	if (error == 'unknown_target') { return jawnosT('I could not find that machine.'); }
	if (error == 'no_model') { return jawnosT('No Guide model is selected. Choose one under Settings, then try again.'); }
	return jawnosT('I did not understand that prompt.');
}

function embeddedCalibrationError(error) {
	if (error == 'empty') { return jawnosT('Fill in the calibration figures, then try again.'); }
	return jawnosT('The calibration was not saved.');
}

$(document).on('change', '.watch_prompt', function() {
	var field = $(this);
	var prompt = field.val();
	var numero = field.attr('numero');
	var component = field.attr('component');
	var edt = field.attr('edt') || localStorage.getItem('embedded_device_type') || 'watch';
	var chip_id = field.attr('chip_id') || ((typeof embeddedChipId === 'function') ? embeddedChipId() : (localStorage.getItem('embedded_chip_id') || ''));
	var container = field.closest('.embedded_container');
	container.find('.watch_prompt_status').text(jawnosT('Compiling...')).show();
	$.ajax({
		url: '/manager/watch/setting',
		type: 'POST',
		data: {
			setting: 'prompt',
			prompt: prompt,
			timestamp: Date.now(),
			component: component,
			numero: numero,
			edt: edt,
			chip_id: chip_id
		},
		success: function(response) {
			if (response && response.html) {
				container.html($(response.html).html());
			}
			// The redraw starts from operator_door; keep the sentence the person
			// just typed even when a fresh form has not seen it yet.
			container.find('.watch_prompt').val(prompt);
			var status = container.find('.watch_prompt_status');
			if (response && response.ok) {
				status.text(embeddedPromptActionLine(response.action, response.source) || jawnosT('Saved. A press will run it.'));
			}
			else {
				status.text(embeddedPromptError(response && response.error));
			}
		},
		error: function() {
			container.find('.watch_prompt_status').text(jawnosT('The prompt did not save.'));
		}
	});
});

$(document).on('change', '.watch_calibration', function() {
	var field = $(this);
	var numero = field.attr('numero');
	var component = field.attr('component') || 'pot';
	var edt = field.attr('edt') || localStorage.getItem('embedded_device_type') || 'watch';
	var chip_id = field.attr('chip_id') || ((typeof embeddedChipId === 'function') ? embeddedChipId() : (localStorage.getItem('embedded_chip_id') || ''));
	var container = field.closest('.embedded_container');
	var calibration = {};
	container.find('.watch_calibration').each(function() {
		var name = $(this).attr('data-field');
		var value = $(this).val();
		if (!name || value === '') { return; }
		if (name == 'unit') {
			calibration[name] = value;
		}
		else {
			var number = parseFloat(value);
			if (isFinite(number)) { calibration[name] = number; }
		}
	});
	container.find('.watch_calibration_status').text(jawnosT('Saving the calibration...')).show();
	$.ajax({
		url: '/manager/watch/setting',
		type: 'POST',
		data: {
			setting: 'calibration',
			calibration: JSON.stringify(calibration),
			timestamp: Date.now(),
			component: component,
			numero: numero,
			edt: edt,
			chip_id: chip_id
		},
		success: function(response) {
			if (response && response.html) {
				container.html($(response.html).html());
			}
			if (response && response.ok) {
				if (response.calibration) {
					container.find('.watch_calibration').each(function() {
						var name = $(this).attr('data-field');
						if (name && response.calibration[name] !== undefined) {
							$(this).val(response.calibration[name]);
						}
					});
				}
				container.find('.watch_calibration_status').text(jawnosT('Calibration saved.'));
			}
			else {
				container.find('.watch_calibration_status').text(embeddedCalibrationError(response && response.error));
			}
		},
		error: function() {
			container.find('.watch_calibration_status').text(jawnosT('The calibration did not save.'));
		}
	});
});

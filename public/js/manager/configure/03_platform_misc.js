$(document).on('click', '#misc_setting', function() {
	var b = $(this);
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/configure/misc_setting_list',
		type:'GET',
		data: { timestamp: timestamp },
		success: function(response){
			$('#misc_setting_list').html(response);
			jawnosUpdateAutoreloadPaint();
			if (jawnosConfigureShow('misc_setting', $('#misc_setting_list'))) {
				b.attr('status', 'active');
			}
		}
	});
});

// The update-follow switch is per device (localStorage), not a house setting:
// off is the default and means pill only.
function jawnosUpdateAutoreloadPaint() {
	var box = $('#update_autoreload');
	if (!box.length) { return; }
	var on = false;
	try { on = localStorage.getItem('jawnos_update_autoreload') === 'on'; } catch (e) { on = false; }
	box.prop('checked', on);
}

$(document).on('change', '#update_autoreload', function() {
	try { localStorage.setItem('jawnos_update_autoreload', this.checked ? 'on' : 'off'); } catch (e) {}
});

$(document).on('click', '#plat_setting', function() {
		var b = $(this);
		var timestamp = Date.now();
		$.ajax({
			url: '/manager/configure/plat_setting_list',
			type:'GET',
			data: { timestamp: timestamp },
			success: function(response){
				$('#plat_setting_list').html(response);
				ollamaCloudLoad();
				if (jawnosConfigureShow('plat_setting', $('#plat_setting_list'))) {
					b.attr('status', 'active');
				}
				// the panel may remember the QA tab; ask the chosen machine once the
				// markup is in place (qaRefresh comes from 07_qa_nightly.js)
				if (typeof qaRefresh === 'function' && $('#plat_qa').is(':visible')) { qaRefresh(); }
			}
		});
	});

// Alibaba's Token Plan Credits come from the official GetSubscriptionStats API,
// which uses an Alibaba Cloud AccessKey rather than the Token Plan key. The
// Intelligence route seals the secret, polls once and captures the balance; a
// blank secret keeps the saved one and clearing both removes the credential.
$(document).on('click', '.alibaba_access_key_save', function() {
	var button = $(this);
	var card = button.closest('.cfg-card');
	var idInput = card.find('.alibaba_access_key_id');
	var secretInput = card.find('.alibaba_access_key_secret');
	var note = card.find('.alibaba_access_key_note');
	button.prop('disabled', true);
	note.text(typeof jawnosT === 'function' ? jawnosT('Saving...') : 'Saving...');
	$.ajax({
		url: '/manager/intelligence/subscription_access_key',
		type: 'POST',
		data: {
			access_key_id: $.trim(idInput.val() || ''),
			access_key_secret: $.trim(secretInput.val() || '')
		},
		dataType: 'json',
		success: function(response) {
			button.prop('disabled', false);
			if (!response || !response.ok) {
				note.text(response && response.error ? response.error : (typeof jawnosT === 'function' ? jawnosT('Could not save.') : 'Could not save.'));
				return;
			}
			if ($('#plat_setting').length) {
				$('#plat_setting').trigger('click');
			}
			else {
				note.text(typeof jawnosT === 'function' ? jawnosT('Saved.') : 'Saved.');
			}
		},
		error: function() {
			button.prop('disabled', false);
			note.text(typeof jawnosT === 'function' ? jawnosT('Could not save.') : 'Could not save.');
		}
	});
});

$(document).on('keydown', '.alibaba_access_key_id, .alibaba_access_key_secret', function(event) {
	if (event.key === 'Enter') {
		event.preventDefault();
		$(this).closest('.cfg-card').find('.alibaba_access_key_save').trigger('click');
	}
});

// Configure -> Plat -> AI: the OpenAI-compatible endpoint list is JSON. Save
// validates and normalises it on the manager, extracting any api_key into the
// encrypted custom_<name>_key setting, then redraws Plat so the new provider
// cards and key fields appear at once.
$(document).on('click', '.ai_custom_endpoints_save', function() {
	var button = $(this);
	var input = $('#ai_custom_endpoints_input');
	var status = $('#ai_custom_endpoints_status');
	button.prop('disabled', true);
	status.text(typeof jawnosT === 'function' ? jawnosT('Saving...') : 'Saving...').css('color', '');
	$.ajax({
		url: '/manager/configure',
		type: 'POST',
		dataType: 'json',
		data: { app: 'mail', setting: 'ai_custom_endpoints', value: input.val(), timestamp: Date.now() },
		success: function(response) {
			button.prop('disabled', false);
			if (!response || !response.ok) {
				status.text((response && response.error) ? response.error : (typeof jawnosT === 'function' ? jawnosT('Could not save.') : 'Could not save.')).css('color', '#e5484d');
				return;
			}
			status.text(typeof jawnosT === 'function' ? jawnosT('Saved.') : 'Saved.').css('color', '');
			if ($('#plat_setting').length) { $('#plat_setting').trigger('click'); }
		},
		error: function() {
			button.prop('disabled', false);
			status.text(typeof jawnosT === 'function' ? jawnosT('Could not save.') : 'Could not save.').css('color', '#e5484d');
		}
	});
});

// the thinking choice rides beside an agent's model and is shown only while the
// chosen model is one that reasons; each option carries what it thinks, so the
// row moves with the pick (the stored level is kept either way). The fallback
// select mirrors the model list minus the primary, so it follows the pick too.
$(document).on('change', '.ai_role_model', function() {
	var role = $(this).closest('.ai_role');
	var thinks = $(this).find('option:selected').data('thinks');
	role.find('.ai_thinking_row').toggle(!!thinks);
	var primary = $(this).val();
	var fb = role.find('.ai_role_fallback');
	fb.find('option').each(function() {
		var o = $(this);
		o.prop('disabled', o.val() !== '' && o.val() === primary);
	});
	if (fb.val() === primary) { fb.val(''); }
	// A model is not trusted until it has been checked: picking one runs the
	// intelligence test. The day's answer is cached on the manager, so a model
	// picked again (or a panel reopened) costs nothing.
	if (role.attr('data-qualify') == '1') {
		if (primary) { aiQualify(role, { force: 0 }); }
		else { role.find('.ai_qualify_badge').text(''); role.find('.ai_model_test_status').hide().text(''); }
	}
});

// The Test button beside a model. For a language agent it runs the intelligence
// test (a fresh run, past the day's cache); generation and vision keep their own
// connection tests. The value is read from the select, so a pick that has not
// finished saving is still the one tested.
$(document).on('click', '.ai_model_test', function() {
	var btn = $(this);
	var role = btn.closest('.ai_role');
	var model = role.find('.ai_role_model').val();
	var status = role.find('.ai_model_test_status');
	if (!model) {
		status.text('Pick a model first.').show();
		return;
	}
	// A Test is a real request: it can spend an API call and, for a generation
	// model, actually make and bill a file. Ask before that happens - in the
	// house's own dialog, not the engine's, so the question reads the same here,
	// in the live image and on the phone.
	var ask = 'This will ask a model for a real response, and may cost money, do you want to continue?';
	ask = (typeof jawnosT === 'function') ? jawnosT(ask) : ask;
	jawnosConfirm(ask, function() {
		var label = btn.text();
		btn.prop('disabled', true).text('Testing…');
		status.hide().text('');
		if (role.attr('data-qualify') == '1') {
			aiQualify(role, { force: 1 });
			btn.prop('disabled', false).text(label);
			return;
		}
		$.ajax({
			url: '/manager/configure/ai_model_test',
			type: 'POST',
			dataType: 'json',
			data: { model: model, setting: role.attr('setting'), timestamp: Date.now() },
			success: function(r) {
				var ok = !!(r && r.ok);
				status.text((ok ? '\u2713 ' : '\u2717 ') + ((r && r.message) || 'no answer')).show()
					.css('color', ok ? 'var(--accent, inherit)' : '#e5484d');
			},
			error: function() {
				status.text('\u2717 the test could not reach the manager').show().css('color', '#e5484d');
			},
			complete: function() { btn.prop('disabled', false).text(label); }
		});
	});
});

// The intelligence test: one short turn that checks format, counting, a date, a
// word in another language and a schedule plan. The badge keeps the score; the
// status line says what was missed.
function aiQualify(role, opts) {
	var model = role.find('.ai_role_model').val();
	var status = role.find('.ai_model_test_status');
	var badge = role.find('.ai_qualify_badge');
	if (!model) { status.text('Pick a model first.').show(); return; }
	status.removeClass('ai_model_test_ok').text(jawnosT('Running the intelligence test…')).show()
		.css('color', '');
	$.ajax({
		url: '/manager/configure/ai_model_test',
		type: 'POST',
		dataType: 'json',
		data: { model: model, setting: role.attr('setting'), qualify: 1, force: (opts && opts.force) ? 1 : 0, timestamp: Date.now() },
		success: function(r) {
			var ok = !!(r && r.ok);
			var message = (r && r.message) || (r && r.error) || 'no answer';
			status.text((ok ? '\u2713 ' : '\u2717 ') + message).show()
				.css('color', ok ? 'var(--accent, inherit)' : '#e5484d');
			if (ok && r.total) { badge.text(r.score + '/' + r.total); }
		},
		error: function() {
			status.text('\u2717 the test could not reach the manager').show().css('color', '#e5484d');
		}
	});
}

// the Speech setting's Preview button: speak a test phrase in the voice chosen
// for that device, rather than waiting for a real say_it to happen
$(document).on('click', '.say_voice_test', function() {
	var voice = $(this).closest('.misc_device_block').find('.misc_setting[setting="say_voice"]').val();
	$.ajax({
		url: '/manager/say_it',
		type: 'GET',
		data: { words: 'This is the voice you have chosen.', voice: voice, timestamp: Date.now() }
	});
});

// The on-demand translation engine, from Configure -> Misc. It translates the
// visible window through the Guide's model and caches the result.
$(document).on('click', '#translate_window', function () {
	var to = $('#translate_target').val();
	var status = $('#translate_status');
	if (typeof jawnosTranslatePage !== 'function') {
		status.text('The translator is not loaded. Refresh and try again.');
		return;
	}
	status.text('Translating…');
	jawnosTranslatePage(to, function (r) {
		status.text('Translated ' + ((r.translated || 0) + (r.cached || 0)) + ' strings into ' + (r.to.native || r.to.name) + '.');
	}, function (r) {
		status.text((r && r.error) || 'Could not translate this window.');
	});
});

$(document).on('click', '#translate_clear', function () {
	try { localStorage.removeItem('jawnos_translation_target'); } catch (e) {}
	location.reload();
});

// The Thinking switches under Configure -> Misc are one setting per device: a
// comma-separated list of the agent roles that may not think here. Each select
// owns one role, so saving rebuilds the whole list from the five of them rather
// than letting the last change replace the others (which is what one shared
// setting would do). A role left on is simply absent from the list.
$(document).on('change', '.misc_setting[setting="thinking_off"]', function() {
	var sel = $(this);
	var device = sel.attr('device');
	var off = [];
	$('.misc_setting[setting="thinking_off"]').filter(function() {
		return $(this).attr('device') === device;
	}).each(function() {
		if ($(this).val() === 'off') { off.push($(this).attr('role')); }
	});
	$.ajax({
		url: '/manager/setting_setter',
		type: 'POST',
		data: { app: 'misc', setting: 'thinking_off', value: off.join(','), device: device, timestamp: Date.now() }
	});
});

$(document).on('change','.misc_setting', function() {
	var timestamp = Date.now();
	var set = $(this);
	var setting = set.attr('setting');
	var object = set.attr('object');
	var dev = set.attr('device');
	var app = set.attr('app') || 'misc';
	var value = set.val();
	if (set.attr('type') == 'checkbox') {
		if (set.prop('checked') == true) {
			value = 'on';
		}
		else {
			value = 'off'
		}
	}
	var anchor = $('.anchor_all_settings[setting_type="misc"]');
	var anchor_check = anchor.is(':checked');
	if (anchor_check == true) {
		anchor.prop('checked', false);
		$('.misc_setting[setting="' + setting + '"]').each(function(i,v) {
			if ($(v).attr('device') != dev) {
				if ($(v).attr('type') == 'checkbox') {
					$(v).prop('checked', set.prop('checked'));
				}
				$(v).val(value)
				$(v).trigger('change');
			}
		});
		setTimeout(function() {
			anchor.prop('checked', true);
		},1000);
	}
	if (app !== 'misc') {
		// a house setting dressed as a Misc row but read from another app's own
		// row (agenda_types lives on __president) writes through the plain setter,
		// so every machine reads the same value rather than a Misc-only copy.
		if (typeof settingSetter === 'function') {
			settingSetter({ app: app, setting: setting, device: dev, value: value });
		}
		return;
	}
	$.ajax({
		url: '/manager/configure/misc_setting',
		type: 'POST',
		data: { timestamp: timestamp, 
			setting: setting, 
			value: value, 
			device: dev,
			timestamp: timestamp
		},
		success: function(response) {
			$.each(response, function(i,v) {
				if (v.setting == 'language') {
					// the whole interface is server-rendered in the chosen
					// language, so the new labels arrive with a fresh page
					location.reload();
					return false;
				}
				if (v.setting == 'manager_background_colour' && dev == v.device) {
					// a running appointment theme owns the desktop until it stops
					if ($('body').attr('data-appt-theme') != 'yes') {
						$('body').css({'background-color':v.value});
						if (typeof jawnosApplyInk == 'function') { jawnosApplyInk(); }
					}
				}
				if (v.setting == 'configure_background_colour' && dev == v.device) {
					$('#configure').css({'background-color': v.value});
				}
				if (v.setting == 'title_font' && dev == v.device) {
					// the shell reads the family off the root, so one property updates
					// every surface and control; the canvas clothesline is repainted by
					// hand because it cannot inherit a CSS face
					document.documentElement.style.setProperty('--jawnos-font', v.value);
					$('.title_font').css({'font-family': v.value});
					if (typeof clotheslineHanger == 'function' && typeof wardrobe != 'undefined' && wardrobe && wardrobe.length) {
						clotheslineHanger(wardrobe);
					}
				}
				if (v.setting == 'indexed_windows' && dev == v.device) {
					// what the browser keeps of a window: a switch must take effect
					// now, not on the next reload
					if (typeof jawnosWindowsIndexModeApply == 'function') { jawnosWindowsIndexModeApply(v.value); }
				}
				if (v.setting == 'windows_cover_clotheslines'
					&& ((typeof signatorial != 'undefined' && String(v.device) === String(signatorial))
						|| (typeof device != 'undefined' && v.device == device))) {
					// the snap line is this machine's desk: a switch takes effect now
					if (typeof jawnosWindowsCoverClotheslinesApply == 'function') { jawnosWindowsCoverClotheslinesApply(v.value); }
				}
				if ($('#' + object)) {
					$('#' + object).css({'background-color': value});
				}
				if ($('.' + object).length > 0) {
					$('.' + object).css({'background-color': value});
				}
				$('.misc_setting[device="' + v.device + '"][setting="' + v.setting + '"]').val(v.value);
			});
		}

	});

});

// The Corner Radius slider's Follow theme button, shown while a theme is in
// charge: it drops the explicit override so the theme's own corner comes back.
$(document).on('click', '#corner_follow_theme', function () {
	var device = $(this).attr('device');
	var corner = parseInt($(this).attr('theme_corner'), 10);
	if (isNaN(corner)) { corner = 12; }
	var slider = $('.misc_setting[setting="corner_override"][device="' + device + '"]');
	slider.val(corner);
	var readout = document.getElementById('corner_override_value_' + device);
	if (readout) { readout.textContent = corner; }
	if (typeof jawnosCornerApply == 'function') { jawnosCornerApply(corner, true); }
	$.ajax({
		url: '/manager/configure/misc_setting',
		type: 'POST',
		data: { setting: 'corner_override', value: '', device: device, timestamp: Date.now() }
	});
});

$(document).on('change','.sys_setting', function() {
	var timestamp = Date.now();
	var set = $(this);
	var setting = set.attr('setting');
	var object = set.attr('object');
	var dev = set.attr('device');
	var value = set.val();
	if (set.attr('type') == 'checkbox') {
		if (set.prop('checked') == true) {
			value = 'on';
		}
		else {
			value = 'off'
		}
	}
	var anchor = $('.anchor_all_settings[setting_type="sys"]');
	var anchor_check = anchor.is(':checked');
	if (anchor_check == true) {
		anchor.prop('checked', false);
		$('.misc_setting[setting="' + setting + '"]').each(function(i,v) {
			if ($(v).attr('device') != dev) {
				if ($(v).attr('type') == 'checkbox') {
					$(v).prop('checked', set.prop('checked'));
				}
				$(v).val(value)
				$(v).trigger('change');
			}
		});
		setTimeout(function() {
			anchor.prop('checked', true);
		},1000);
	}
	$.ajax({
		url: '/manager/configure/sys_setting',
		type: 'POST',
		data: { timestamp: timestamp, 
			setting: setting, 
			value: value, 
			device: dev,
			timestamp: timestamp
		},
		success: function(response) {
			// A worker range is saved as two settings: the server may have moved
			// the other side to keep the minimum at or below the maximum, so read
			// both back instead of trusting the field that was typed in.
			if (response && response.pool && typeof response.min !== 'undefined') {
				var row = $('.worker_setting[pool="' + response.pool + '"]');
				row.filter('[kind="min"]').val(response.min);
				row.filter('[kind="max"]').val(response.max);
				var mode = response.max > response.min ? 'Dynamic' : 'Fixed';
				if (typeof jawnosT === 'function') { mode = jawnosT(mode); }
				$('.worker_mode[pool="' + response.pool + '"]').text(mode);
			}
			// A refused range must not sit on screen looking saved: put the field
			// back to the value the panel drew, which is what the next restart
			// will use.
			if (response && response.ok === 0) {
				set.val(set.attr('value'));
			}
		}
	});
});

$(document).on('change', '.utility_controller', function() {
	var b = $(this);
	var control = b.attr('control');
	var device = b.attr('device');
	var setting = b.attr('setting');
	var value = b.val();

	if (b.attr('type') == 'checkbox') {
		if (b.prop('checked') == true) {
			value = 'on';
		}
		else {
			value = 'off';
		}
	}
	$.ajax({
		url: '/manager/configure/utility_controller/save',
		type: 'POST',
		data: { control: control, device: device, value: value, setting: setting },
		success: function(response) {
			$('#utility_controls_container').html(response.html);
			utilityDeviceApply();
		},
		error: function(e) {
			// a failed save must not leave the switch reading the value we tried to set
			// (the 5s reloader would then look like the toggle unchecked itself) -
			// repaint from the server; the error dot names the failure
			utilityControllerReloader();
		}
	});
});

// The batch pools. Each device's card carries its own editor - one drop zone per
// pool plus a regular bin - and the whole state is saved at once, so a drag, a
// rename, a pace and a removal all take the same route. The editor names the
// machine it belongs to, so this one path edits this machine's row or a peer's;
// for a peer the route hands the change on to that machine straight away.
function utilityPoolEditor(el) {
	var editor = $(el).closest('.utility_pool_editor');
	if (editor.length) { return editor; }
	return $('.utility_pool_editor:visible').first();
}

function utilityPoolState(editor) {
	var grid = editor.find('.utility_pools');
	var pools = [];
	grid.find('.utility_pool').each(function() {
		var card = $(this);
		var id = card.attr('data-pool');
		if (!id) { return; }
		pools.push({
			id: id,
			label: $.trim(card.find('.utility_pool_label').val() || '') || id,
			seconds: $.trim(card.find('.utility_pool_seconds').val() || '')
		});
	});
	var members = {};
	grid.find('.utility_chip').each(function() {
		members[$(this).attr('data-job')] = $(this).closest('.utility_pool_members').attr('data-pool') || '';
	});
	return { pools: pools, members: members };
}

function utilityPoolsSave(editor, pools, members) {
	editor = (editor && editor.length) ? editor : utilityPoolEditor();
	if (!editor.length) { return; }
	var state = utilityPoolState(editor);
	var data = {
		device: editor.attr('data-utility-device') || '',
		pools: JSON.stringify(pools || state.pools),
		members: JSON.stringify(members || state.members)
	};
	$.ajax({
		url: '/manager/configure/utility_pools/save',
		type: 'POST',
		data: data,
		success: function(response) {
			if (response && response.html) {
				$('#utility_controls_container').html(response.html);
				utilityDeviceApply();
				appointment_chron();
			}
			else { utilityControllerReloader(); }
		},
		error: function() { utilityControllerReloader(); }
	});
}

function utilityPoolPlace(chip, poolId) {
	var editor = utilityPoolEditor(chip);
	var zone = editor.find('.utility_pool_members').filter(function() {
		return ($(this).attr('data-pool') || '') === (poolId || '');
	}).first();
	if (!zone.length) { return; }
	zone.find('.utility_pool_empty').remove();
	chip.appendTo(zone);
	utilityPoolsSave(editor);
}

$(document).on('change', '.utility_pool_seconds, .utility_pool_label', function() {
	// A pace that does not parse is put back rather than saved as zero; the
	// server's own check is the second line of defence.
	var input = $(this);
	if (input.hasClass('utility_pool_seconds') && !$.trim(input.val())) {
		utilityControllerReloader();
		return;
	}
	utilityPoolsSave(utilityPoolEditor(input));
});

$(document).on('click', '.utility_pool_add_button', function() {
	var editor = utilityPoolEditor(this);
	var input = editor.find('.utility_pool_new_name').first();
	var label = $.trim(input.val() || '');
	if (!label) { input.focus(); return; }
	var base = label.toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '') || 'pool';
	var id = base, n = 2;
	while (editor.find('.utility_pool[data-pool="' + id + '"]').length) { id = base + '_' + (n++); }
	var state = utilityPoolState(editor);
	state.pools.push({ id: id, label: label, seconds: '15m' });
	utilityPoolsSave(editor, state.pools, state.members);
});

$(document).on('keydown', '.utility_pool_new_name', function(e) {
	if (e.key === 'Enter') {
		e.preventDefault();
		$(this).closest('.utility_pool_editor').find('.utility_pool_add_button').trigger('click');
	}
});

$(document).on('click', '.utility_pool_remove', function() {
	var editor = utilityPoolEditor(this);
	var id = $(this).attr('data-pool');
	var state = utilityPoolState(editor);
	state.pools = $.grep(state.pools, function(pool) { return pool.id !== id; });
	$.each(state.members, function(job, pool) {
		if (pool === id) { state.members[job] = ''; }
	});
	utilityPoolsSave(editor, state.pools, state.members);
});

// Mouse drag and drop. Every card has its own editor, so the chip and the drop
// zone are both looked up inside the editor the drag started in: a job dropped
// on a peer's card moves that machine's job, never this machine's job of the
// same name.
$(document).on('dragstart', '.utility_pool_editor .utility_chip', function(e) {
	var ev = e.originalEvent;
	if (!ev.dataTransfer) { return; }
	ev.dataTransfer.setData('text/plain', $(this).attr('data-job'));
	ev.dataTransfer.effectAllowed = 'move';
	$(this).addClass('utility_chip_dragging');
});

$(document).on('dragend', '.utility_pool_editor .utility_chip', function() {
	$(this).removeClass('utility_chip_dragging');
	utilityPoolEditor(this).find('.utility_pool_members').removeClass('utility_pool_over');
});

$(document).on('dragover', '.utility_pool_editor .utility_pool_members', function(e) {
	e.preventDefault();
	if (e.originalEvent.dataTransfer) { e.originalEvent.dataTransfer.dropEffect = 'move'; }
	utilityPoolEditor(this).find('.utility_pool_members').removeClass('utility_pool_over');
	$(this).addClass('utility_pool_over');
});

$(document).on('dragleave', '.utility_pool_editor .utility_pool_members', function() {
	$(this).removeClass('utility_pool_over');
});

$(document).on('drop', '.utility_pool_editor .utility_pool_members', function(e) {
	e.preventDefault();
	var job = e.originalEvent.dataTransfer ? e.originalEvent.dataTransfer.getData('text/plain') : '';
	var editor = utilityPoolEditor(this);
	var chip = editor.find('.utility_chip').filter(function() { return $(this).attr('data-job') === job; }).first();
	$(this).removeClass('utility_pool_over');
	if (chip.length) { utilityPoolPlace(chip, $(this).attr('data-pool') || ''); }
});

// Touch drag and drop: a finger that moves past a few pixels lifts the chip and
// follows it; a tap that stays still leaves the switch inside the chip to work.
var utilityPoolDrag = null;
$(document).on('pointerdown', '.utility_pool_editor .utility_chip', function(e) {
	if (e.originalEvent.pointerType === 'mouse') { return; }
	if ($(e.target).is('input, img')) { return; }
	utilityPoolDrag = {
		chip: $(this),
		id: e.originalEvent.pointerId,
		x: e.originalEvent.clientX,
		y: e.originalEvent.clientY,
		moving: false
	};
});

$(document).on('pointermove', '.utility_pool_editor .utility_chip', function(e) {
	if (!utilityPoolDrag || utilityPoolDrag.chip[0] !== this || utilityPoolDrag.id !== e.originalEvent.pointerId) { return; }
	var dx = e.originalEvent.clientX - utilityPoolDrag.x;
	var dy = e.originalEvent.clientY - utilityPoolDrag.y;
	if (!utilityPoolDrag.moving && Math.abs(dx) + Math.abs(dy) < 8) { return; }
	utilityPoolDrag.moving = true;
	e.preventDefault();
	utilityPoolDrag.chip.addClass('utility_chip_dragging');
	utilityPoolEditor(this).find('.utility_pool_members').removeClass('utility_pool_over');
	var zone = $(document.elementFromPoint(e.originalEvent.clientX, e.originalEvent.clientY)).closest('.utility_pool_editor .utility_pool_members');
	if (zone.length) { zone.addClass('utility_pool_over'); }
});

$(document).on('pointerup pointercancel', '.utility_pool_editor .utility_chip', function(e) {
	if (!utilityPoolDrag || utilityPoolDrag.chip[0] !== this || utilityPoolDrag.id !== e.originalEvent.pointerId) { return; }
	var drag = utilityPoolDrag;
	utilityPoolDrag = null;
	drag.chip.removeClass('utility_chip_dragging');
	utilityPoolEditor(this).find('.utility_pool_members').removeClass('utility_pool_over');
	if (!drag.moving) { return; }
	e.preventDefault();
	var zone = $(document.elementFromPoint(e.originalEvent.clientX, e.originalEvent.clientY)).closest('.utility_pool_editor .utility_pool_members');
	if (zone.length) { utilityPoolPlace(drag.chip, zone.attr('data-pool') || ''); }
});

function utilityControllerReloader() {
	$.ajax({
		url: '/manager/configure/utility_controller',
		type: 'GET',
		data: {  },
		success: function(response) {
			$('#utility_controls_container').html(response.html);
			utilityDeviceApply();
			appointment_chron();
		}
	});
}

// ---- the house device bar --------------------------------------------------
// The Utility controller shows one device's card at a time, chosen from the bar
// above it: this machine first, then the rest of the house by name. A repaint
// after a save replaces the whole panel, so the choice is kept per browser and
// re-applied after every paint. The first card is this machine, so a browser
// that has never chosen still opens on its own schedules.
function utilityDeviceKey() {
	try { return localStorage.getItem('jawnos_utility_device') || ''; }
	catch (e) { return ''; }
}
function utilityDeviceApply() {
	var root = $('#utility_controls');
	if (!root.length) { return; }
	var views = root.find('.utility_device_view');
	if (!views.length) { return; }
	var key = utilityDeviceKey();
	var picked = views.filter(function () {
		return ($(this).attr('data-utility-device') || '') === key;
	}).first();
	if (!picked.length) { picked = views.first(); }
	key = picked.attr('data-utility-device') || '';
	views.each(function () { $(this).prop('hidden', this !== picked[0]); });
	root.find('.utility_device_chip').each(function () {
		var on = ($(this).attr('data-utility-device') || '') === key;
		$(this).attr('status', on ? 'active' : '');
	});
}
$(document).on('click', '.utility_device_chip', function () {
	var key = $(this).attr('data-utility-device') || '';
	try { localStorage.setItem('jawnos_utility_device', key); } catch (e) {}
	utilityDeviceApply();
});


$(document).on('change', '.device_domain', function() {
	var b = $(this);
	var timestamp = b.attr('timestamp');
	var domain = b.val();
	var device = b.attr('device');
	var address = b.attr('address');
	var uuid = b.attr('uuid');
	$.ajax({
		url: '/manager/configure/device_domain_updater',
		type: 'POST',
		data: { 
			device: device,
			domain: domain,
			timestamp: timestamp, 
			uuid: uuid
		}
	});
});

$(document).on('click','.delete_device', function() {
	var a = $(this);
	var device = a.attr('device');
	var timestamp = a.attr('timestamp');
	var uuid = a.attr('uuid');
	var armed = a.attr('armed');

	if (armed == 'yes') {
		$.ajax({
			url: '/manager/configure/device_deleter',
			type: 'POST',
			data: { device: device, timestamp: timestamp, uuid: uuid },
			success:function(response) {
				$('.device[uuid="' + uuid + '"]').remove();
			}
		});
	}
	else {
		a.attr('armed', 'yes');
		var bgcolor = a.css('background-color');
		a.css({'background-color': 'red' });
		setTimeout(function() {
			a.css({'background-color': bgcolor });
			a.attr('armed', 'no');			
		},2000);
	}
});

$(document).on('click', '.delete_neighbour_device', function() {
	var a = $(this);
	var uuid = a.attr('uuid');
	var rm = a.closest('.remote_machine');
	var rm_uuid = a.attr('rm_uuid');
	var device = a.closest('.device');
	var device_uuid = device.attr('uuid');

	if (a.attr('armed') == 'yes') {
		a.attr('armed','pending');
		$.ajax({ 
			url: '/manager/configure/device/neighbour_delete',
			data: { device_uuid: device_uuid, uuid: uuid, rm_uuid: rm_uuid },
			type: 'POST',
			success: function(response) {
				rm.remove();
				a.css({'background-color': 'lightgreen' });
				setTimeout(function() {
					a.attr('armed', 'no');
					var obg = a.attr('obg');
					a.css({'background-color': obg });
				},2000);
			}
		});
	}
	else if (a.attr('armed') != 'pending') {
		a.attr('armed', 'yes');
		var bgcolor = a.css('background-color');
		a.attr('obg', bgcolor);
		a.css({'background-color': 'orange' });
		setTimeout(function() {
			a.css({'background-color': bgcolor });
			a.attr('armed', 'no');			
		},2000);
	}
});

$(document).on('click','#stop_all', function() {
	var timestamp = Date.now();
	$.ajax({
		url: '/manager/configure/stop_all_appointments',
		type:'POST',
		data: { timestamp: timestamp },
		success:function(response) {

		}
	});
});

$(document).on('click', '#me_settings', function() {
	var timestamp = Date.now();
	var b = $(this);
	var ml = $('#me_setting_list');
	$.ajax({
		url: '/manager/configure/me_settings',
		type: 'GET',
		data: { timestamp: timestamp },
		success: function(response) {
			ml.html(response);
			if (jawnosConfigureShow('me_settings', ml)) {
				b.attr('status', 'active');
			}
		}
	});
});

$(document).on('change', '.me_setting', function() {
	var set = $(this);
	var timestamp = Date.now();
	var setting = set.attr('setting');
	var dev = set.attr('device');
	var value = set.val();
	if (set.attr('type') == 'checkbox') {
		if (set.prop('checked') == true) {
			value = 'on';
		}
		else {
			value = 'off'
		}
	}
	var anchor = $('.anchor_all_settings[setting_type="me"]');
	var anchor_check = anchor.is(':checked');
	if (anchor_check == true) {
		anchor.prop('checked', false);
		$('.me_setting[setting="' + setting + '"]').each(function(i,v) {
			if ($(v).attr('device') != dev) {
				if ($(v).attr('type') == 'checkbox') {
					$(v).prop('checked', set.prop('checked'));
				}
				$(v).val(value)
				$(v).trigger('change');
			}
		});
		setTimeout(function() {
			anchor.prop('checked', true);
		},1000);
	}
	$.ajax({
		url: '/manager/configure/me_setting',
		type: 'POST',
		data: { 
			timestamp: timestamp, 
			setting: setting, 
			value: value, 
			device: dev,
			timestamp: timestamp
		},
		success: function(response) {
			if (response.setting == 'my_name') {
				my_name = response['value'];
			}
		}
	});
});

// Configure -> Me -> Taxes is one house row (me/taxes, device 'all'), not a
// per-device setting: the card collects every row and saves the whole list in
// one write. A rate keeps whatever was typed (13 or 13%); normalization
// happens on the server when the catalog is read, so the card reloads after a
// save to show the tidy values.
function jawnosTaxCatalogList() {
	var list = [];
	$('#me_tax_card .tax_catalog_row').each(function() {
		var row = $(this);
		var trim = function(v) { return (v || '').replace(/^\s+|\s+$/g, ''); };
		var code = trim(row.find('.tax_catalog_code').val());
		var name = trim(row.find('.tax_catalog_name').val());
		var rate = trim(row.find('.tax_catalog_rate').val());
		var country = trim(row.find('.tax_catalog_country').val());
		if (!code.length && !name.length) { return; }
		var entry = { code: code, name: name, rate: rate, country: country, default: row.find('.tax_catalog_default input').is(':checked') ? 1 : 0 };
		list.push(entry);
	});
	return list;
}

function jawnosTaxCatalogStatus(text) {
	var status = $('#me_tax_card .tax_catalog_status');
	if (status.length) { status.text(text || ''); }
}

function jawnosTaxCatalogRow() {
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	var row = $('<div class="tax_catalog_row"></div>');
	$('<input type="text" class="tax_catalog_code" maxlength="40">')
		.attr({ placeholder: t('Code'), 'aria-label': t('Code') }).appendTo(row);
	$('<input type="text" class="tax_catalog_name">')
		.attr({ placeholder: t('Name'), 'aria-label': t('Name') }).appendTo(row);
	$('<input type="text" class="tax_catalog_rate">')
		.attr({ placeholder: '13%', 'aria-label': t('Rate') }).appendTo(row);
	$('<input type="text" class="tax_catalog_country" maxlength="2">')
		.attr({ placeholder: t('Country'), 'aria-label': t('Country') }).appendTo(row);
	var label = $('<label class="tax_catalog_default"></label>');
	label.append('<input type="checkbox">').append($('<span></span>').text(' ' + t('Default')));
	row.append(label);
	row.append($('<button type="button" class="tax_catalog_remove"></button>')
		.attr({ 'aria-label': t('Remove this tax'), hint: t('Remove this tax') })
		.text('\u00d7'));
	return row;
}

$(document).on('input change', '#me_tax_card .tax_catalog_row input, #me_tax_card .tax_catalog_row select', function() {
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	jawnosTaxCatalogStatus(t('Not saved'));
});

$(document).on('click', '#me_tax_card .tax_catalog_add', function() {
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	var row = jawnosTaxCatalogRow();
	$('#me_tax_card .tax_catalog_rows').append(row);
	$('#me_tax_card .tax_catalog_empty').hide();
	jawnosTaxCatalogStatus(t('Not saved'));
	row.find('.tax_catalog_code').focus();
});

$(document).on('click', '#me_tax_card .tax_catalog_remove', function() {
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	$(this).closest('.tax_catalog_row').remove();
	jawnosTaxCatalogStatus(t('Not saved'));
});

$(document).on('click', '#me_tax_card .tax_catalog_save', function() {
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	var list = jawnosTaxCatalogList();
	jawnosTaxCatalogStatus(t('Saving\u2026'));
	$.ajax({
		url: '/manager/setting_setter',
		type: 'POST',
		data: {
			app: 'me',
			setting: 'taxes',
			device: 'all',
			value: JSON.stringify(list),
			timestamp: Date.now()
		},
		success: function() {
			$.get('/manager/configure/me_settings', { timestamp: Date.now() }, function(html) {
				var fresh = $('<div>').html(html).find('#me_tax_card').first();
				if (fresh.length) {
					$('#me_tax_card').replaceWith(fresh);
				}
				jawnosTaxCatalogStatus(t('Saved.'));
			}).fail(function() {
				jawnosTaxCatalogStatus(t('Saved. Reload to see the tidy values.'));
			});
		},
		error: function() {
			jawnosTaxCatalogStatus(t('Could not save. Try again.'));
		}
	});
});

// Configure -> Store -> Taxes: two house rows (sales_tax_enabled and
// sales_tax_codes, both device 'all'). A disabled Store charges nothing on a
// sale; its default taxes are kept and shown, just secondary, so turning it
// back on is one tick.
function jawnosStoreTaxStatus(text) {
	var status = $('#store_tax_card .store_tax_status');
	if (status.length) { status.text(text || ''); }
}

$(document).on('change', '#store_tax_card .store_tax_enabled', function() {
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	var value = $(this).is(':checked') ? 'on' : 'off';
	jawnosStoreTaxStatus(t('Saving\u2026'));
	$.ajax({
		url: '/manager/setting_setter',
		type: 'POST',
		data: { app: 'me', setting: 'sales_tax_enabled', device: 'all', value: value, timestamp: Date.now() },
		success: function() {
			$('#store_tax_card .store_tax_defaults').toggleClass('is_secondary', value !== 'on');
			$('#store_tax_card .store_tax_off_note').toggle(value !== 'on');
			jawnosStoreTaxStatus(t('Saved.'));
		},
		error: function() {
			jawnosStoreTaxStatus(t('Could not save. Try again.'));
		}
	});
});

$(document).on('change', '#store_tax_card .store_tax_codes', function() {
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	var codes = $(this).val() || [];
	jawnosStoreTaxStatus(t('Saving\u2026'));
	$.ajax({
		url: '/manager/setting_setter',
		type: 'POST',
		data: { app: 'me', setting: 'sales_tax_codes', device: 'all', value: JSON.stringify(codes), timestamp: Date.now() },
		success: function() {
			jawnosStoreTaxStatus(t('Saved.'));
		},
		error: function() {
			jawnosStoreTaxStatus(t('Could not save. Try again.'));
		}
	});
});

$(document).on('change', '#store_tax_card .store_cash_rounding', function() {
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	jawnosStoreTaxStatus(t('Saving…'));
	$.ajax({
		url: '/manager/setting_setter',
		type: 'POST',
		data: { app: 'me', setting: 'cash_rounding', device: 'all', value: $(this).val(), timestamp: Date.now() },
		success: function() {
			jawnosStoreTaxStatus(t('Saved.'));
		},
		error: function() {
			jawnosStoreTaxStatus(t('Could not save. Try again.'));
		}
	});
});

// Configure -> Store -> Document numbers: a device keeps a block of invoice
// and quote numbers for when it is offline. The button asks the hub for a
// fresh block; the hub itself mints every number and has none to reserve.
$(document).on('click', '#store_numbering_reserve', function() {
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	var status = $('#store_numbering_status');
	status.text(t('Reserving\u2026'));
	$.ajax({
		url: '/manager/store/number_reserve',
		type: 'POST',
		data: { timestamp: Date.now() },
		success: function(response) {
			var r = {};
			if (typeof response === 'string') {
				try { r = JSON.parse(response); } catch (e) { r = {}; }
			}
			else { r = response || {}; }
			if (!r.ok) { status.text(r.error || t('Could not reserve. Try again.')); return; }
			if (r.invoice) {
				if (r.invoice.next_id) { $('#store_numbering_next_invoice').text(r.invoice.next_id); }
				$('#store_numbering_left_invoice').text(r.invoice.remaining || 0);
			}
			if (r.quote) {
				if (r.quote.next_id) { $('#store_numbering_next_quote').text(r.quote.next_id); }
				$('#store_numbering_left_quote').text(r.quote.remaining || 0);
			}
			status.text(t('Saved.'));
		},
		error: function() { status.text(t('Could not reserve. Try again.')); }
	});
});

// Each device card keeps its own `clock_timezone` row, so a phone and a server
// can read different clocks. The setting is written for that card's device
// only; the server sets the machine's own clock when the card is this machine's
// and leaves another machine's card alone.
$(document).on('change', '.me_timezone', function() {
	var pick = $(this);
	var note = pick.closest('.cfg-row').find('.me_timezone_note');
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	if (note.length) { note.text(''); }
	$.ajax({
		url: '/manager/setting_setter',
		type: 'POST',
		data: {
			app: 'misc',
			setting: 'clock_timezone',
			value: pick.val(),
			device: pick.attr('device'),
			timestamp: Date.now()
		},
		success: function(result) {
			if (!note.length) { return; }
			if (!pick.val()) { note.text(t('Saved.')); return; }
			var current = (typeof device === 'undefined' || pick.attr('device') == device);
			if (!current) {
				var name = pick.attr('device');
				if (typeof format_name === 'function') { name = format_name(name); }
				note.text(t('Saved for') + ' ' + name + '.');
				return;
			}
			var os = result && result['timezone_os'];
			if (os && os['ok'] == 0) {
				note.text(os['error'] || t('The machine clock could not be changed.'));
			}
			else {
				note.text(t('Saved. The machine clock now uses this zone.'));
			}
		},
		error: function() {
			if (note.length) { note.text(t('That did not save.')); }
		}
	});
});

$(document).on('click', '.home_plate_record', function() {
	var device = $(this).attr('device');
	var timestamp = Date.now();
	continent_record({device: device, app:'me', timestamp:timestamp,purpose:'home_plate'});
});

$(document).on('click', '#restore_list', function() {
	var c = $('#backup_list');
	var b = $(this);
	var text = jawnosConfigureLabel(b);
	b.text('* ' + text);
	var president = $('#president').val();
	$.ajax({
		url: '/manager/configure/restore_list',
		type: 'GET',
		data: { 'president': president },
		success:function(response) {
			c.html(response);
			if (jawnosConfigureShow('restore_list', c)) {
				b.text(text);
				b.attr('status', 'active');
			}
		}
	});
});

$(document).on('click', '#system_setting_lister', function() {
	var c = $('#system_list');
	var b = $(this);
	var text = jawnosConfigureLabel(b);
	var local_storage = JSON.stringify(localStorage);
	b.text('* ' + text);
	$.ajax({
		url: '/manager/configure/system_list',
		// POST: localStorage can be large, and in a GET query it would blow the
		// manager's 64k request-line cap and the panel would come back as the Gate
		type: 'POST',
		data: { local_storage: local_storage },
		success: function(response) {
			c.html(response);
			utilityDeviceApply();
			if (jawnosConfigureShow('system_setting_lister', c)) {
				b.text(text);
				b.attr('status', 'active');
			}
		},
		error: function(e) {
			b.text(jawnosConfigureLabel(b));
			c.html('<div class="cfg-note">the Sys panel did not load (' + e.status + '); press Sys to try again</div>').show();
		}
	});
});

// The API balance chart keeps one plot per window: the last hour in two-minute
// bars, the last day in hours, the last week and the last month in days. All of
// them are drawn from the same background samples, so switching is a show/hide
// and never another provider read. The choice is kept per browser so reopening
// the Cost pill returns to the window last used; a window stored by the older
// three-button chart is mapped onto the one that means the same span. The chart
// lives in the Intelligence app now; these handlers stay in the core bundle so
// its window can use them.
function jawnosBalanceWindowPick(scope, win) {
	$(scope).find('.balance_window').removeAttr('status');
	$(scope).find('.balance_window[window="' + win + '"]').attr('status', 'active');
	$(scope).find('.balance_plot').each(function () {
		$(this).css('display', ($(this).attr('window') || '') === win ? '' : 'none');
	});
	$(scope).find('.balance_series').each(function () {
		jawnosBalanceNavSync(this);
	});
}
function jawnosBalanceWindowRestore(root) {
	var win = '1d';
	try { win = localStorage.getItem('jawnos:balance_window') || '1d'; } catch (e) {}
	if (win === '24h') { win = '1d'; }
	if (win === '7d') { win = '1w'; }
	var scope = (root && root.querySelectorAll) ? root : document;
	var charts = scope.querySelectorAll ? scope.querySelectorAll('.balance_chart') : [];
	for (var i = 0; i < charts.length; i++) {
		if (!charts[i].querySelector('.balance_window[window="' + win + '"]')) { win = '1d'; }
		jawnosBalanceWindowPick(charts[i], win);
	}
}
$(document).on('click', '.balance_window', function() {
	var button = $(this);
	var chart = button.closest('.balance_chart');
	var win = button.attr('window') || '1d';
	jawnosBalanceWindowPick(chart, win);
	try { localStorage.setItem('jawnos:balance_window', win); } catch (e) {}
});

// The arrows on the balance line step the chart one period at a time. The
// window that is showing decides what a step is: an hour, a day, a week or a
// month. Left reads further back through the stored samples; right past now is
// the runway projected from the recent burn, so it stops when the balance would
// already be spent. The server draws the period and sends back its plot, label
// and what the arrows may do next.
function jawnosBalanceNavPlot(series) {
	// The window pick sets the inline display; checking that rather than the
	// computed style keeps a hidden provider's own nav in step too.
	return series.find('.balance_plot').filter(function () {
		return this.style.display !== 'none';
	}).first();
}
function jawnosBalanceNavSync(series) {
	series = (series && series.jquery) ? series : $(series);
	var plot = jawnosBalanceNavPlot(series);
	if (!plot.length) { return; }
	series.find('.balance_period_label').text(plot.attr('data-label') || '');
	series.find('.balance_period_prev').prop('disabled', plot.attr('data-can-prev') !== '1');
	series.find('.balance_period_next').prop('disabled', plot.attr('data-can-next') !== '1');
}
// Ask the server for one period of a series and swap that window's plot in. The
// arrows step one period; a live balance push replays the period a person had
// open after it redraws the pill, so both go through here.
function jawnosBalancePeriodLoad(series, win, offset) {
	series = (series && series.jquery) ? series : $(series);
	win = win || '1d';
	offset = parseInt(offset, 10);
	if (!isFinite(offset)) { offset = 0; }
	var plot = series.find('.balance_plot[window="' + win + '"]').first();
	var wasVisible = plot.length ? plot.css('display') !== 'none' : true;
	series.find('.balance_period_nav button').prop('disabled', true);
	$.ajax({
		url: '/manager/intelligence/cost_period',
		type: 'GET',
		data: {
			provider: series.attr('data-provider') || '',
			window: win,
			offset: offset
		},
		success: function(response) {
			if (!response || !response.ok || !response.html) {
				jawnosBalanceNavSync(series);
				return;
			}
			var fresh = $(response.html);
			fresh.attr('data-offset', response.offset);
			fresh.attr('data-label', response.label || '');
			fresh.attr('data-can-prev', response.can_prev ? '1' : '0');
			fresh.attr('data-can-next', response.can_next ? '1' : '0');
			fresh.css('display', wasVisible ? '' : 'none');
			if (plot.length) { plot.replaceWith(fresh); }
			var picker = series.find('.currency_picker')[0];
			if (picker && typeof jawnosCurrencyApply === 'function') { jawnosCurrencyApply(picker); }
			jawnosBalanceNavSync(series);
		},
		error: function() {
			jawnosBalanceNavSync(series);
		}
	});
}
$(document).on('click', '.balance_period_prev, .balance_period_next', function() {
	var button = $(this);
	if (button.prop('disabled')) { return; }
	var series = button.closest('.balance_series');
	var plot = jawnosBalanceNavPlot(series);
	if (!plot.length) { return; }
	var win = plot.attr('window') || '1d';
	var offset = parseInt(plot.attr('data-offset'), 10);
	if (!isFinite(offset)) { offset = 0; }
	offset += button.hasClass('balance_period_next') ? 1 : -1;
	jawnosBalancePeriodLoad(series, win, offset);
});

// Pressing a bar opens that bar's line under the chart - its drop, its share of
// the window, the tokens and calls behind it, and the models that used them -
// and pressing the same bar again closes it. The words come from templates
// rendered onto the drawing, so this only decides which bar is lit and lets the
// currency helper fill in the numbers.
$(document).on('click', '.balance_bars rect.hit', function() {
	var hit = $(this);
	var plot = hit.closest('.balance_plot');
	var series = hit.closest('.balance_series');
	var key = hit.attr('data-bk') || '';
	var lit = plot.find('.balance_bars rect.picked').not('.hit').first();
	var wasOpen = lit.length && (lit.attr('data-bk') || '') === key;
	plot.find('.balance_bars rect.picked').removeClass('picked');
	plot.find('.balance_bucket_detail').hide().text('');
	if (wasOpen) { return; }
	plot.find('.balance_bars rect[data-bk]').not('.hit').filter(function() {
		return ($(this).attr('data-bk') || '') === key;
	}).addClass('picked');
	if (typeof jawnosBalanceBucketRefresh === 'function') { jawnosBalanceBucketRefresh(series[0]); }
});


// --- Ollama cloud models ----------------------------------------------------
// The Ollama card's two lists: every model Ollama publishes in its cloud
// catalogue, and the house's enabled list. The model is called directly at
// ollama.com with the key above, so no device needs a local Ollama.
function ollamaCloudLoad(refresh) {
	var box = $('#ollama_cloud_available');
	if (!box.length) { return; }
	box.html($('<span class="cfg-note"></span>').text(jawnosT('Loading…')));
	$.ajax({
		url: '/manager/configure/ollama_cloud',
		type: 'POST',
		dataType: 'json',
		data: { refresh: refresh ? 1 : 0, timestamp: Date.now() },
		success: function(r) { ollamaCloudRender(r || {}); },
		error: function() {
			$('#ollama_cloud_available').html($('<span class="cfg-note"></span>').text(jawnosT('Could not reach the model list.')));
		}
	});
}

function ollamaCloudRow(name, caps, size, on) {
	var row = $('<div class="cfg-row ollama_cloud_row"></div>').attr('data-model', name);
	row.append($('<label></label>').text(name));
	var meta = (caps || []).join(' · ');
	if (typeof size === 'number' && size > 0) {
		meta += (meta ? ' · ' : '') + (Math.round(size / 100000000) / 10) + ' GB';
	}
	row.append($('<span class="cfg-note" style="margin:0;flex:1 1 auto;overflow-wrap:anywhere;"></span>').text(meta));
	var btn = $('<button type="button" class="button ollama_cloud_toggle"></button>')
		.attr('data-model', name)
		.attr('data-on', on ? 0 : 1)
		.text(on ? jawnosT('Remove') : jawnosT('Add'));
	row.append(btn);
	row.append($('<button type="button" class="button ollama_cloud_install"></button>')
		.attr('data-model', name)
		.attr('hint', jawnosT('Install this cloud model on every machine that has Ollama'))
		.text(jawnosT('Install')));
	return row;
}

function ollamaCloudRender(r) {
	var available = r.available || [];
	var installed = r.installed || [];
	var on = {};
	installed.forEach(function(m) { on[m] = 1; });
	var list = $('#ollama_cloud_available').empty();
	available.forEach(function(m) {
		var name = (m && (m.name || m.model)) || '';
		if (!name) { return; }
		list.append(ollamaCloudRow(name, m.capabilities || [], m.size, !!on[name]));
	});
	var mine = $('#ollama_cloud_installed').empty();
	if (!installed.length) {
		mine.append($('<span class="cfg-note"></span>').text(jawnosT('Nothing installed yet.')));
	}
	installed.forEach(function(name) {
		var row = $('<div class="cfg-row"></div>');
		row.append($('<label></label>').text(name));
		row.append($('<button type="button" class="button ollama_cloud_uninstall"></button>')
			.attr('data-model', name).text(jawnosT('Uninstall')));
		mine.append(row);
	});
	$('#ollama_cloud_installed_n').text(installed.length + ' ' + jawnosT(installed.length === 1 ? 'model' : 'models'));
	$('#ollama_cloud_ready_note').text(r.ready ? '' : jawnosT('Enter the API key above to use these models.'));
	var note = $('#ollama_cloud_install_note');
	var outcome = r.install || r.uninstall;
	if (outcome) {
		var results = outcome.results || [];
		if (!results.length) {
			note.text(jawnosT('No machine here advertises Ollama.'));
		}
		else {
			note.text((r.uninstall ? jawnosT('Removed from ') : jawnosT('Installed on ')) + results.map(function(x) {
				var who = x.hostname || x.signatorial || '';
				return x.ok ? who : (who + ': ' + (x.error || jawnosT('failed')));
			}).join(', '));
		}
	}
	else {
		note.text('');
	}
	ollamaCloudFilter();
}

function ollamaCloudFilter() {
	var q = ($('#ollama_cloud_filter').val() || '').toLowerCase();
	$('#ollama_cloud_available .ollama_cloud_row').each(function() {
		var name = ($(this).attr('data-model') || '').toLowerCase();
		$(this).toggle(!q || name.indexOf(q) >= 0);
	});
}

$(document).on('input', '#ollama_cloud_filter', ollamaCloudFilter);
$(document).on('click', '#ollama_cloud_refresh', function() { ollamaCloudLoad(true); });
$(document).on('click', '.ollama_cloud_toggle', function() {
	var btn = $(this);
	var model = btn.attr('data-model');
	var on = btn.attr('data-on') === '1' || btn.attr('data-on') === 1;
	btn.prop('disabled', true);
	$.ajax({
		url: '/manager/configure/ollama_cloud',
		type: 'POST',
		dataType: 'json',
		data: { model: model, on: on ? 1 : 0, timestamp: Date.now() },
		success: function(r) { ollamaCloudRender(r || {}); },
		error: function() {
			btn.prop('disabled', false);
			$('#ollama_cloud_ready_note').text(jawnosT('Could not save the choice.'));
		}
	});
});
$(document).on('click', '.ollama_cloud_install', function() {
	var btn = $(this);
	var model = btn.attr('data-model');
	btn.prop('disabled', true).text(jawnosT('Installing…'));
	$('#ollama_cloud_install_note').text(jawnosT('Installing on every machine that has Ollama…'));
	$.ajax({
		url: '/manager/configure/ollama_cloud',
		type: 'POST',
		dataType: 'json',
		data: { model: model, install: 1, on: 1, timestamp: Date.now() },
		success: function(r) { ollamaCloudRender(r || {}); },
		error: function() {
			btn.prop('disabled', false).text(jawnosT('Install'));
			$('#ollama_cloud_install_note').text(jawnosT('Could not reach the manager.'));
		}
	});
});
$(document).on('click', '.ollama_cloud_uninstall', function() {
	var btn = $(this);
	var model = btn.attr('data-model');
	btn.prop('disabled', true).text(jawnosT('Removing…'));
	$('#ollama_cloud_install_note').text(jawnosT('Removing from every machine that has Ollama…'));
	$.ajax({
		url: '/manager/configure/ollama_cloud',
		type: 'POST',
		dataType: 'json',
		data: { model: model, uninstall: 1, timestamp: Date.now() },
		success: function(r) { ollamaCloudRender(r || {}); },
		error: function() {
			btn.prop('disabled', false).text(jawnosT('Uninstall'));
			$('#ollama_cloud_install_note').text(jawnosT('Could not reach the manager.'));
		}
	});
});
$(document).on('click', '#ollama_cloud_share', function() {
	var btn = $(this);
	btn.prop('disabled', true);
	$('#ollama_cloud_install_note').text(jawnosT('Adding the cloud models this house already has...'));
	$.ajax({
		url: '/manager/configure/ollama_cloud',
		type: 'POST',
		dataType: 'json',
		data: { share: 1, timestamp: Date.now() },
		success: function(r) {
			btn.prop('disabled', false);
			ollamaCloudRender(r || {});
			$('#ollama_cloud_install_note').text(jawnosT('Added every cloud model this house already has.'));
		},
		error: function() {
			btn.prop('disabled', false);
			$('#ollama_cloud_install_note').text(jawnosT('Could not reach the manager.'));
		}
	});
});
$(function() { if ($('#ollama_cloud_available').length) { ollamaCloudLoad(); } });

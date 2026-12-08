// The Power app: one battery reading, the CPU's current state, and the plan
// saved for each power source. The taskbar widget is core (taskbar_power.js);
// this file is the lazy chunk the window loads. Opening a plan saves it and,
// when that source is the one the machine is on, applies it at once.
var powerTimer = null;
var powerStatusData = null;

$(document).on('click', '#power_toggle, .power_toggle', function() {
	powerOpener();
});

function powerOpener(timestamp) {
	if (!timestamp) { timestamp = Date.now(); }
	$.ajax({
		url: '/manager/power',
		type: 'GET',
		data: { timestamp: timestamp, user_agent: navigator.userAgent },
		success: function(response) {
			if (!response) { return; }
			windowMaker(response.window || response);
			powerBind();
			powerLoad();
		}
	});
}

function powerBind() {
	var window_box = $('.wind[app="power"]');
	if (!window_box.length || window_box.data('power_bound')) { return; }
	window_box.data('power_bound', 1);
	window_box.on('click', '.power_save', function() {
		powerSave($(this).attr('data-source'));
	});
	window_box.on('click', '#power_apply', function() {
		powerApply();
	});
	window_box.on('click', '.power_system_button', function() {
		powerSystem($(this).attr('data-power-action'));
	});
	window_box.on('click', '#power_sleep_save', function() {
		powerSleepSave();
	});
	window_box.on('click', '#power_sleep_now', function() {
		powerSleepNow();
	});
	window_box.on('change', '#power_auto', function() {
		powerAuto($(this).prop('checked'));
	});
	window_box.on('change', '#power_manage', function() {
		powerManage($(this).prop('checked'));
	});
	window_box.on('change', '#power_guard', function() {
		powerGuard($(this).prop('checked'));
	});
	window_box.on('change', '#power_guard_warn, #power_guard_shutdown', function() {
		powerGuardLimits();
	});
	window_box.on('change', '#power_thermal_enabled, #power_thermal_target, #power_thermal_floor', function() {
		powerThermalSave();
	});
	window_box.on('click', '#power_thermal_save', function() {
		powerThermalSave();
	});
	window_box.on('change', '#power_boost_watts', function() {
		powerBoostWattsSave();
	});
	window_box.on('click', '#power_boost_watts_save', function() {
		powerBoostWattsSave();
	});
	window_box.on('change', '#power_charge', function() {
		powerCharge($(this).val());
	});
	window_box.on('input', '#power_charge', function() {
		$('#power_charge_value').text($(this).val() + '%');
	});
	window_box.on('change', '#power_sleep_plan', function() {
		$(this).data('picked', 1);
		powerSleepFill($(this).val());
	});
	// A choice in the sleep card is unsaved until Save. Mark the plan picked so
	// the twenty-second status poll cannot refill the controls over the person's
	// edit, and mark Save so the pending change is visible.
	window_box.on('change', '#power_screen_timeout, #power_sleep_timeout, #power_lid_action, #power_button_action, #power_sleep_type, #power_sleep_depth', function() {
		$('#power_sleep_plan').data('picked', 1);
		$('#power_sleep_save').addClass('power_dirty');
	});
	window_box.on('input', '.power_limit', function() {
		var source = $(this).attr('data-source');
		$('#power_limit_value_' + source).text($(this).val() + '%');
	});
	window_box.on('change', '.power_plan_select', function() {
		powerDirty($(this).attr('data-source'));
	});
	window_box.on('change', '.power_limit', function() {
		powerDirty($(this).attr('data-source'));
	});
	window_box.on('change', '.power_boost', function() {
		powerDirty($(this).attr('data-source'));
	});
	if (powerTimer) { clearInterval(powerTimer); }
	powerTimer = setInterval(function() {
		if (!window_box.length || !window_box.is(':visible')) {
			clearInterval(powerTimer);
			powerTimer = null;
			return;
		}
		powerLoad();
	}, 20000);
}

function powerDirty(source) {
	$('#power_save_' + source).addClass('power_dirty');
}

// The CPU clock is reported in MHz but reads better in GHz to two places.
function powerGHz(mhz) {
	if (mhz === undefined || mhz === null || isNaN(parseFloat(mhz))) { return '—'; }
	return (parseFloat(mhz) / 1000).toFixed(2);
}

function powerDuration(hours) {
	var minutes = Math.round((parseFloat(hours) || 0) * 60);
	if (minutes <= 0) { return ''; }
	var h = Math.floor(minutes / 60);
	var m = minutes % 60;
	if (h <= 0) { return m + 'm'; }
	return h + 'h ' + (m < 10 ? '0' + m : m) + 'm';
}

function powerRender(status) {
	powerStatusData = status;
	if (!status || !status.ok) {
		$('#power_status').text(jawnosT('The power reading is unavailable.'));
		return;
	}
	var battery = status.battery || {};
	var charge = String(battery.status || '').toLowerCase();
	var pct = Math.max(0, Math.min(100, Math.round(parseFloat(battery.percentage) || 0)));
	if (battery.present) {
		$('#power_battery_card').show();
		$('#power_battery_fill').css('width', pct + '%');
		$('#power_battery_card').attr('state', charge == 'charging' ? 'charging' : (pct <= 20 ? 'low' : (charge == 'full' ? 'full' : 'normal')));
		$('#power_battery_pct').text((battery.estimated ? '~' : '') + pct + '%');
		var state = '';
		if (charge == 'charging') { state = jawnosT('Charging'); }
		else if (charge == 'discharging') { state = jawnosT('Discharging'); }
		else if (charge == 'full') { state = jawnosT('Full'); }
		else if (charge == 'not charging') { state = jawnosT('Not charging'); }
		if (battery.estimated) { state = state ? (state + ' · ' + jawnosT('estimated from voltage')) : jawnosT('estimated from voltage'); }
		if (battery.cable) { state = state ? (state + ' · ' + jawnosT('cable connected')) : jawnosT('cable connected'); }
		$('#power_battery_state').text(state);
		var eta = charge == 'charging' ? battery.charge_eta : battery.discharge_eta;
		var eta_text = '';
		if (eta !== undefined && eta !== null && parseFloat(eta) > 0) {
			eta_text = (charge == 'charging' ? jawnosT('Time to full') : jawnosT('Time left')) + ' ' + powerDuration(eta);
		}
		$('#power_battery_eta').text(eta_text);
	}
	else {
		$('#power_battery_card').hide();
	}
	// The charge ceiling is a battery property: a pack without the sysfs
	// attribute hides the row rather than offering a dead control. The saved
	// ceiling is what the person chose, so it wins over a pack that has just
	// been reset to 100 until the power watch puts it back.
	var charge = status.charge || {};
	if (battery.present && charge.supported) {
		var charge_saved = (charge.saved !== undefined && charge.saved !== null && charge.saved >= 50) ? charge.saved : null;
		var charge_end = charge_saved !== null ? charge_saved
			: ((charge.end !== undefined && charge.end !== null) ? charge.end : (charge.max || 100));
		$('#power_charge').val(charge_end);
		$('#power_charge_value').text(charge_end + '%');
		$('#power_charge_row').show();
	}
	else {
		$('#power_charge_row').hide();
	}
	['ac', 'battery'].forEach(function(source) {
		var entry = (status.config && status.config[source]) || {};
		$('#power_plan_' + source).val(entry.plan || 'balanced');
		$('#power_limit_' + source).val(entry.limit || (source == 'battery' ? 70 : 100));
		$('#power_limit_value_' + source).text((entry.limit || (source == 'battery' ? 70 : 100)) + '%');
		$('#power_boost_' + source).prop('checked', !!entry.boost);
		$('#power_source_' + source).attr('active', (status.source || '') == source ? 'yes' : 'no');
		$('#power_save_' + source).removeClass('power_dirty');
	});
	$('#power_auto').prop('checked', status.config && status.config.auto ? true : false);
	var managing = !!(status.config && status.config.manage);
	$('#power_manage').prop('checked', managing);
	var guard = (status.config && status.config.guard) || {};
	$('#power_guard').prop('checked', guard.enabled === undefined ? true : !!guard.enabled);
	$('#power_guard_warn').val(guard.warn || 10);
	$('#power_guard_shutdown').val(guard.shutdown || 5);
	var thermal = (status.config && status.config.thermal) || {};
	$('#power_thermal_enabled').prop('checked', !!thermal.enabled);
	$('#power_thermal_target').val(String(thermal.target_c || 90));
	$('#power_thermal_floor').val(String(thermal.floor_pct || 50));
	$('#power_boost_watts').val(String((status.config && status.config.boost_watts) || 0));
	// With the master switch off a saved plan is only stored, not applied, so
	// the plan controls wait instead of offering a write that would go nowhere.
	$('#power_source_ac, #power_source_battery').find('select, input, button').prop('disabled', !managing);
	$('#power_auto, #power_apply').prop('disabled', !managing);
	var sleepCaps = status.sleep || {};
	// The selector names the profile in effect; its own block, or the shared
	// fallback, fills the four controls. Once the person has picked a profile
	// to edit, a poll must not yank the selector back and discard their edits.
	if (!$('#power_sleep_plan').data('picked')) {
		var sleepPlan = status.sleep_plan || 'balanced';
		$('#power_sleep_plan').val(sleepPlan);
		powerSleepFill(sleepPlan);
	}
	if (sleepCaps.lid) { $('#power_lid_row').show(); } else { $('#power_lid_row').hide(); }
	var sleepTypes = sleepCaps.types || [];
	if (sleepCaps.screen && sleepCaps.screen.supported) {
		$('#power_screen_timeout').prop('disabled', false);
	}
	else {
		$('#power_screen_timeout').prop('disabled', true);
	}
	if (!sleepTypes.length) {
		$('#power_sleep_type').prop('disabled', true);
		$('#power_sleep_now').prop('disabled', true);
		$('#power_sleep_timeout').prop('disabled', true);
		$('#power_sleep_note').text(jawnosT('This machine offers no sleep states.'));
	}
	else {
		$('#power_sleep_type').prop('disabled', false);
		$('#power_sleep_now').prop('disabled', false);
		$('#power_sleep_timeout').prop('disabled', false);
		$('#power_sleep_note').text('');
	}
	var cpu = status.cpu || {};
	if (cpu.supported) {
		$('#power_cpu_note').hide();
		$('#power_cpu_grid').show();
		$('#power_cpu_governor').text(jawnosT('Governor') + ': ' + (cpu.governor || '—'));
		$('#power_cpu_governor_detail').text(cpu.governor || '—');
		$('#power_cpu_epp').text(cpu.epp || '—');
		$('#power_cpu_driver').text(cpu.driver || '—');
		$('#power_cpu_firmware').text(cpu.firmware_profile || '—');
		$('#power_cpu_policies').text(cpu.policies || 0);
		$('#power_cpu_hardware_max').text(powerGHz(cpu.hardware_max_mhz) == '—' ? '—' : powerGHz(cpu.hardware_max_mhz) + ' GHz');
		$('#power_cpu_freq').text(powerGHz(cpu.cur_mhz) + ' / ' + powerGHz(cpu.max_mhz) + ' GHz');
		$('#power_cpu_turbo').text(cpu.turbo === undefined || cpu.turbo === null ? '—' : (cpu.turbo ? jawnosT('On') : jawnosT('Off')));
		$('#power_cpu_temp').text((cpu.temp_c === undefined || cpu.temp_c === null) ? '—' : cpu.temp_c + ' °C');
		$('#power_cpu_fan').text((cpu.fan_rpm === undefined || cpu.fan_rpm === null) ? '—' : cpu.fan_rpm + ' RPM');
		var curves = ['Balanced', 'Performance', 'Quiet'];
		$('#power_cpu_curve').text((cpu.thermal_policy === undefined || cpu.thermal_policy === null) ? '—' : jawnosT(curves[cpu.thermal_policy] || '—'));
		$('#power_cpu_fan_note').text(cpu.fan_pwm ? '' : jawnosT('The firmware owns the fan curve on this machine; the power plan chooses it.'));
		// On an EPP driver the scaling governor stays powersave for every plan;
		// without this note Performance looks like it changed nothing.
		var hwp = (cpu.governor == 'powersave' && cpu.epp);
		$('#power_cpu_hwp_note').toggle(!!hwp).text(hwp ? jawnosT('powersave is the scaling governor here; the energy preference is the speed setting.') : '');
	}
	else {
		$('#power_cpu_grid').hide();
		$('#power_cpu_hwp_note').hide().text('');
		$('#power_cpu_fan_note').hide().text('');
		$('#power_cpu_note').show();
	}
	var applied = status.applied || {};
	var applied_here = applied.source && applied.source == status.source;
	powerManagerNote(status, applied);
	if (!managing) {
		$('#power_status').text('');
	}
	else if (applied.error && applied_here) {
		$('#power_status').text(jawnosT('The plan could not be applied') + ': ' + applied.error);
	}
	else if (applied.supported === 0 && applied_here) {
		$('#power_status').text(jawnosT('Not available on this machine'));
	}
	else if (applied.plan && applied_here) {
		$('#power_status').text(jawnosT('Applied') + ': ' + powerPlanLabel(applied.plan) + (applied.limit ? ' · ' + applied.limit + '%' : ''));
	}
	else {
		$('#power_status').text('');
	}
}

// The plan's own name. These are the four core labels the plan cards use.
function powerPlanLabel(plan) {
	if (plan == 'saver') { return jawnosT('Power saver'); }
	if (plan == 'performance') { return jawnosT('Performance'); }
	if (plan == 'balanced') { return jawnosT('Balanced'); }
	return jawnosT('Auto');
}

// Only the sleep states this machine reports are offered. Rebuilding the list
// each poll also drops a saved state the machine no longer supports.
var powerSleepLabels = {
	suspend: 'Suspend',
	hibernate: 'Hibernate',
	hybrid_sleep: 'Hybrid suspend',
	suspend_then_hibernate: 'Suspend then hibernate'
};

// The block a profile runs with: its own saved one, or the shared fallback.
function powerSleepPlanBlock(plan) {
	var config = (powerStatusData && powerStatusData.config) || {};
	var profiles = config.profiles || {};
	if (plan && profiles[plan]) { return profiles[plan]; }
	return config.sleep || {};
}

function powerSleepFill(plan) {
	var block = powerSleepPlanBlock(plan);
	$('#power_screen_timeout').val(String(block.screen_timeout === undefined || block.screen_timeout === null ? 0 : block.screen_timeout));
	$('#power_sleep_timeout').val(String(block.sleep_timeout === undefined || block.sleep_timeout === null ? 0 : block.sleep_timeout));
	$('#power_lid_action').val(block.lid_action || 'suspend');
	$('#power_button_action').val(block.power_action || 'poweroff');
	$('#power_sleep_depth').val(block.suspend_depth || 'shallow');
	var caps = (powerStatusData && powerStatusData.sleep) || {};
	powerSleepTypes(caps.types || [], block.sleep_type);
}

function powerSleepTypes(types, wanted) {
	var select = $('#power_sleep_type');
	select.empty();
	var chosen = null;
	(types || []).forEach(function(type) {
		var label = powerSleepLabels[type];
		if (!label) { return; }
		select.append($('<option>').attr('value', type).text(jawnosT(label)));
		if (!chosen) { chosen = type; }
		if (type == wanted) { chosen = type; }
	});
	if (chosen) { select.val(chosen); }
}

function powerCharge(end) {
	$('#power_status').text(jawnosT('Saving…'));
	$.post('/manager/power/charge', { end: end }, function(result) {
		if (!result || !result.ok) {
			$('#power_status').text((result && result.error) ? result.error : jawnosT('The charge limit could not be saved.'));
			return;
		}
		powerLoad();
	}, 'json');
}

function powerThermalSave() {
	var data = {
		enabled: $('#power_thermal_enabled').prop('checked') ? 1 : 0,
		target_c: $('#power_thermal_target').val(),
		floor_pct: $('#power_thermal_floor').val()
	};
	$('#power_thermal_status').text(jawnosT('Saving…'));
	$.post('/manager/power/thermal', data, function(result) {
		if (!result || !result.ok) {
			$('#power_thermal_status').text((result && result.error) ? result.error : jawnosT('The thermal guard could not be saved.'));
			return;
		}
		$('#power_thermal_status').text('');
		powerLoad();
	}, 'json');
}

function powerBoostWattsSave() {
	$('#power_boost_watts_status').text(jawnosT('Saving…'));
	$.post('/manager/power/boost_watts', { watts: $('#power_boost_watts').val() }, function(result) {
		if (!result || !result.ok) {
			$('#power_boost_watts_status').text((result && result.error) ? result.error : jawnosT('The ceiling could not be saved.'));
			return;
		}
		$('#power_boost_watts_status').text('');
		powerLoad();
	}, 'json');
}

function powerSleepSave() {
	var sleep = $('#power_sleep_timeout');
	var data = {
		screen_timeout: $('#power_screen_timeout').val()
	};
	// A controller's Power page does not draw the Sleep row, so there is no
	// value to post; the domain keeps what it has and writes 0 to logind.
	if (sleep.length) { data.sleep_timeout = sleep.val(); }
	var plan = $('#power_sleep_plan').val();
	if (plan) { data.plan = plan; }
	var lid = $('#power_lid_action').val();
	if (lid) { data.lid_action = lid; }
	var power = $('#power_button_action').val();
	if (power) { data.power_action = power; }
	var type = $('#power_sleep_type').val();
	if (type) { data.sleep_type = type; }
	var depth = $('#power_sleep_depth').val();
	if (depth) { data.suspend_depth = depth; }
	$('#power_sleep_status').text(jawnosT('Saving…'));
	$.post('/manager/power/sleep', data, function(result) {
		if (!result || !result.ok) {
			var reason = (result && result.error) ? result.error : jawnosT('The sleep settings could not be saved.');
			$('#power_sleep_status').text(reason);
			return;
		}
		powerSleepReport(result);
		$('#power_sleep_save').removeClass('power_dirty');
		powerLoad();
	}, 'json');
}

// Never claim a change the helper could not make: the screen row is best effort.
function powerSleepReport(result) {
	var applied = result.applied || {};
	var screen = applied.screen || {};
	if (applied.dry_run) {
		$('#power_sleep_status').text(jawnosT('The settings were saved. This machine is in a dry run, so nothing was written.'));
	}
	else if (screen.supported === 0) {
		$('#power_sleep_status').text(jawnosT('The settings were saved, but the screen timer is not available on this machine.'));
	}
	else if (screen.ok === 0) {
		$('#power_sleep_status').text(jawnosT('The settings were saved, but the screen timer could not be changed.'));
	}
	else {
		$('#power_sleep_status').text(jawnosT('The sleep and display settings were saved.'));
	}
}

function powerSleepNow() {
	var type = $('#power_sleep_type').val();
	if (!type) {
		$('#power_sleep_status').text(jawnosT('This machine offers no sleep states.'));
		return;
	}
	$('#power_sleep_status').text(jawnosT('Sleeping…'));
	$.post('/manager/power/sleep_now', { type: type }, function(result) {
		if (!result || !result.ok) {
			var reason = (result && result.error) ? result.error : jawnosT('That did not work.');
			$('#power_sleep_status').text(reason);
		}
	}, 'json');
}

// Who is writing the power knobs. A competing daemon that is still running
// wins the race, and Auto leaves it in charge on purpose; once a real plan is
// applied JawnOS has stopped it, and the line names the plan that governs.
function powerManagerNote(status, applied) {
	var manager = status.manager || {};
	var active = manager.units || [];
	var source = status.source || '';
	var entry = (status.config && status.config[source]) || {};
	var plan = entry.plan || 'balanced';
	var managing = !!(status.config && status.config.manage);
	var text = '';
	if (!managing) {
		text = jawnosT('Power is managed by the system');
	}
	else if (active.length) {
		text = jawnosT('Power is managed by') + ' ' + active.join(', ') + '. ';
		text += plan == 'auto'
			? jawnosT('Auto leaves it in charge.')
			: jawnosT('Choosing a plan stops it.');
	}
	else if (applied && applied.ok && applied.source == source && applied.plan) {
		text = jawnosT('Power is managed by JawnOS') + ': ' + powerPlanLabel(applied.plan);
		var took = (status.takeover || []).map(function(record) { return record.unit; }).filter(Boolean);
		if (took.length) { text += ' — ' + jawnosT('took over from') + ' ' + took.join(', '); }
	}
	else {
		text = jawnosT('Power is managed by') + ' ' + jawnosT('the kernel');
	}
	$('#power_manager_note').text(text);
}

function powerLoad() {
	if (!$('.wind[app="power"]').length) { return; }
	$.ajax({
		url: '/manager/power_status',
		type: 'GET',
		cache: false,
		success: function(status) { powerRender(status); }
	});
}

function powerSave(source) {
	var plan = $('#power_plan_' + source).val();
	var limit = $('#power_limit_' + source).val();
	var boost = $('#power_boost_' + source).prop('checked') ? 1 : 0;
	$('#power_status').text(jawnosT('Saving…'));
	$.post('/manager/power/plan', { source: source, plan: plan, limit: limit, boost: boost }, function(result) {
		if (!result || !result.ok) {
			$('#power_status').text(jawnosT('The plan could not be saved.'));
			return;
		}
		powerLoad();
	}, 'json');
}

function powerAuto(on) {
	$.post('/manager/power/auto', { auto: on ? 1 : 0 }, function(result) {
		if (!result || !result.ok) { $('#power_status').text(jawnosT('The setting could not be saved.')); }
		else { powerLoad(); }
	}, 'json');
}

function powerManage(on) {
	$.post('/manager/power/manage', { manage: on ? 1 : 0 }, function(result) {
		if (!result || !result.ok) { $('#power_status').text(jawnosT('The setting could not be saved.')); }
		powerLoad();
	}, 'json');
}

// The low-battery guard is a computer/controller setting. A phone does not draw
// the row, so this route is never reached there.
function powerGuard(on) {
	$.post('/manager/power/guard', { enabled: on ? 1 : 0 }, function(result) {
		if (!result || !result.ok) { $('#power_status').text(jawnosT('The setting could not be saved.')); }
		powerLoad();
	}, 'json');
}

// The two percentages are saved together; the domain keeps the shutdown below
// the warning and reloads the clean pair, so a bad pair corrects itself.
function powerGuardLimits() {
	var warn = parseInt($('#power_guard_warn').val(), 10) || 10;
	var shutdown = parseInt($('#power_guard_shutdown').val(), 10) || 5;
	$.post('/manager/power/guard', { warn: warn, shutdown: shutdown }, function(result) {
		if (!result || !result.ok) { $('#power_status').text(jawnosT('The setting could not be saved.')); }
		powerLoad();
	}, 'json');
}

function powerApply() {
	$('#power_status').text(jawnosT('Applying…'));
	$.post('/manager/power/apply', {}, function(result) {
		if (!result || !result.ok) {
			$('#power_status').text(jawnosT('The plan could not be applied') + (result && result.error ? ': ' + result.error : '.'));
			return;
		}
		powerLoad();
	}, 'json');
}

// Restart, shut down and sleep are the same fixed actions the Leave menu uses.
// The server refuses any word outside power_actions(), so the button carries a
// word, never a command.
function powerSystem(action) {
	var working = action == 'sleep' ? 'Sleeping…' : (action == 'restart' ? 'Restarting…' : 'Shutting down…');
	if (typeof jawnosAlert === 'function') {
		jawnosAlert('<p>' + jawnosT(working) + '</p>', { title: jawnosT('power_leave') });
	}
	$.ajax({
		url: '/manager/power',
		type: 'POST',
		dataType: 'json',
		data: { action: action, timestamp: Date.now() },
		success: function(result) {
			if (result && result.ok) { return; }
			if (typeof jawnosAlert === 'function') { jawnosAlert('<p>' + jawnosT('That did not work.') + '</p>', { title: jawnosT('power_leave') }); }
		},
		error: function() {
			if (typeof jawnosAlert === 'function') { jawnosAlert('<p>' + jawnosT('That did not work.') + '</p>', { title: jawnosT('power_leave') }); }
		}
	});
}

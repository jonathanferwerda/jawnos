// The Power app: one battery reading, the CPU's current state, and the plan
// saved for each power source. The taskbar widget is core (taskbar_power.js);
// this file is the lazy chunk the window loads. Opening a plan saves it and,
// when that source is the one the machine is on, applies it at once.
//
// One window per copy. A Power desk may hold several Power windows; each owns
// its view state (its poll clock and its sleep-card draft) keyed by the `.wind`
// id. Shared truth stays shared: the reading is the machine's own answer, the
// plans and settings are the server's records, and both windows render them.
var powerWindows = {};
var powerWindowSeeded = false;
var powerWindowCurrent = '';
var powerTimer = null;        // the first window adopts the old clock
var powerStatusData = null;   // the machine's last reading, shared

// ---- resolving the `.wind` -------------------------------------------------
// An element, a jQuery object, a `window_<stamp>` id or a bare stamp all name
// the same window. The `.wind` id is unique for the page's life, so it is the
// key every per-window slot below uses.
function powerWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' && el) {
		var by_id = document.getElementById(el) || document.getElementById('window_' + el);
		if (by_id) { node = by_id; }
	}
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	// A template script runs while the server's markup is being appended; the
	// element carrying it is the fastest way back to the window being drawn.
	var script = document.currentScript;
	if (script && script.closest) {
		var own = script.closest('.wind');
		if (own) { return $(own); }
	}
	return $();
}

function powerFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="power"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="power"]').last();
}

// A restore appends the window and then calls the opener; prefer a Power
// window that has not been bound yet, then the one in front.
function powerResolveWindow(el) {
	var w = powerWind(el);
	if (w.length) { return w; }
	// No element: the window the last entry point resolved (a restore or a
	// press that just bound one) is the one to carry the call.
	if (el === undefined && powerWindowCurrent) {
		var current = document.getElementById(powerWindowCurrent);
		if (current) { return $(current); }
	}
	var unready = $('.wind[app="power"]').filter(function() {
		return $(this).find('[id="power"]').length && !$(this).data('power_bound');
	});
	if (unready.length) { return unready.last(); }
	return powerFrontWindow();
}

function powerWindowId(el) {
	var w = powerResolveWindow(el);
	return w.length ? String(w.attr('id') || '') : '';
}
// The slot for one window. The first window adopts the old clock; every later
// window starts fresh.
function powerWindowSlot(id) {
	id = String(id || '');
	if (!Object.prototype.hasOwnProperty.call(powerWindows, id)) {
		var first = !powerWindowSeeded;
		powerWindows[id] = {
			id: id,
			timer: first && typeof powerTimer !== 'undefined' ? powerTimer : null
		};
		powerWindowSeeded = true;
	}
	return powerWindows[id];
}

// Make `win` the window the scoped helpers read. Every entry point (a press, a
// poll tick, an AJAX success) binds before it renders; the `.wind` id key is
// what keeps two windows' render targets apart.
function powerWindowBind(win) {
	var w = powerResolveWindow(win);
	powerWindowCurrent = w.length ? String(w.attr('id') || '') : '';
	return w;
}

// A scoped lookup for one window. An id is rewritten to an attribute selector
// so a second window carrying the same inner id is not confused with the first.
function powerPick(win, selector) {
	var w = (win && win.jquery) ? win : powerWind(win);
	if (!w.length && typeof win === 'string' && win) { w = $('#' + win); }
	if (!w.length) { return $(); }
	var scoped = String(selector || '').replace(/#([A-Za-z0-9_\-]+)/g, '[id="$1"]');
	return w.find(scoped);
}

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
			var id = (typeof windowMaker === 'function') ? windowMaker(response.window || response) : '';
			var win = id ? $('#' + id) : powerResolveWindow();
			powerBind(win);
			powerLoad(win);
		}
	});
}

function powerBind(win) {
	var w = powerWindowBind(win);
	if (!w.length || w.data('power_bound')) { return; }
	w.data('power_bound', 1);
	w.on('click', '.power_save', function() {
		powerSave($(this).attr('data-source'), w);
	});
	w.on('click', '#power_apply', function() {
		powerApply(w);
	});
	w.on('click', '.power_system_button', function() {
		powerSystem($(this).attr('data-power-action'));
	});
	w.on('click', '#power_sleep_save', function() {
		powerSleepSave(w);
	});
	w.on('click', '#power_sleep_now', function() {
		powerSleepNow(w);
	});
	w.on('change', '#power_auto', function() {
		powerAuto($(this).prop('checked'), w);
	});
	w.on('click', '#power_idle_save', function() {
		powerIdleSave(w);
	});
	w.on('change', '#power_manage', function() {
		powerManage($(this).prop('checked'), w);
	});
	w.on('change', '#power_guard', function() {
		powerGuard($(this).prop('checked'), w);
	});
	w.on('change', '#power_guard_warn, #power_guard_shutdown', function() {
		powerGuardLimits(w);
	});
	w.on('change', '#power_thermal_enabled, #power_thermal_target, #power_thermal_floor', function() {
		powerThermalSave(w);
	});
	w.on('click', '#power_thermal_save', function() {
		powerThermalSave(w);
	});
	w.on('change', '#power_boost_watts', function() {
		powerBoostWattsSave(w);
	});
	w.on('click', '#power_boost_watts_save', function() {
		powerBoostWattsSave(w);
	});
	w.on('change', '#power_charge', function() {
		powerCharge($(this).val(), w);
	});
	w.on('input', '#power_charge', function() {
		powerPick(w, '#power_charge_value').text($(this).val() + '%');
	});
	w.on('change', '#power_brightness', function() {
		powerBrightness($(this).val(), w);
	});
	w.on('input', '#power_brightness', function() {
		powerPick(w, '#power_brightness_value').text($(this).val() + '%');
	});
	w.on('change', '#power_sleep_plan', function() {
		$(this).data('picked', 1);
		powerSleepFill($(this).val(), w);
	});
	// A choice in the sleep card is unsaved until Save. Mark the plan picked so
	// the twenty-second status poll cannot refill the controls over the person's
	// edit, and mark Save so the pending change is visible.
	w.on('change', '#power_screen_timeout, #power_sleep_timeout, #power_lid_action, #power_button_action, #power_sleep_type, #power_sleep_depth, #power_adaptive_brightness', function() {
		powerPick(w, '#power_sleep_plan').data('picked', 1);
		powerPick(w, '#power_sleep_save').addClass('power_dirty');
	});
	w.on('input', '.power_limit', function() {
		var source = $(this).attr('data-source');
		powerPick(w, '#power_limit_value_' + source).text($(this).val() + '%');
	});
	w.on('change', '.power_plan_select', function() {
		powerDirty($(this).attr('data-source'), w);
	});
	w.on('change', '.power_limit', function() {
		powerDirty($(this).attr('data-source'), w);
	});
	w.on('change', '.power_boost', function() {
		powerDirty($(this).attr('data-source'), w);
	});
	var st = powerWindowSlot(powerWindowId(w));
	if (st.timer) { clearInterval(st.timer); }
	st.timer = setInterval(function() {
		if (!w.length || !w.is(':visible')) {
			clearInterval(st.timer);
			st.timer = null;
			return;
		}
		powerLoad(w);
	}, 20000);
}

function powerDirty(source, win) {
	var w = powerWindowBind(win);
	powerPick(w, '#power_save_' + source).addClass('power_dirty');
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

function powerRender(status, win) {
	var w = powerWindowBind(win);
	// The reading is the machine's own truth, so the shared copy is refreshed
	// here; only the targets below belong to this window.
	powerStatusData = status;
	if (!status || !status.ok) {
		powerPick(w, '#power_status').text(jawnosT('The power reading is unavailable.'));
		return;
	}
	var battery = status.battery || {};
	var charge = String(battery.status || '').toLowerCase();
	var pct = Math.max(0, Math.min(100, Math.round(parseFloat(battery.percentage) || 0)));
	if (battery.present) {
		powerPick(w, '#power_battery_card').show();
		powerPick(w, '#power_battery_fill').css('width', pct + '%');
		powerPick(w, '#power_battery_card').attr('state', charge == 'charging' ? 'charging' : (pct <= 20 ? 'low' : (charge == 'full' ? 'full' : 'normal')));
		powerPick(w, '#power_battery_pct').text((battery.estimated ? '~' : '') + pct + '%');
		var state = '';
		if (charge == 'charging') { state = jawnosT('Charging'); }
		else if (charge == 'discharging') { state = jawnosT('Discharging'); }
		else if (charge == 'full') { state = jawnosT('Full'); }
		else if (charge == 'not charging') { state = jawnosT('Not charging'); }
		if (battery.estimated) { state = state ? (state + ' · ' + jawnosT('estimated from voltage')) : jawnosT('estimated from voltage'); }
		if (battery.cable) { state = state ? (state + ' · ' + jawnosT('cable connected')) : jawnosT('cable connected'); }
		powerPick(w, '#power_battery_state').text(state);
		var eta = charge == 'charging' ? battery.charge_eta : battery.discharge_eta;
		var eta_text = '';
		if (eta !== undefined && eta !== null && parseFloat(eta) > 0) {
			eta_text = (charge == 'charging' ? jawnosT('Time to full') : jawnosT('Time left')) + ' ' + powerDuration(eta);
		}
		powerPick(w, '#power_battery_eta').text(eta_text);
	}
	else {
		powerPick(w, '#power_battery_card').hide();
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
		powerPick(w, '#power_charge').val(charge_end);
		powerPick(w, '#power_charge_value').text(charge_end + '%');
		powerPick(w, '#power_charge_row').show();
		var $charge_row = powerPick(w, '#power_charge_row');
		var $charge_note = powerPick(w, '#power_charge_note');
		if (!$charge_note.length) {
			$charge_note = $('<div id="power_charge_note" class="power_muted" style="margin-top:4px;"></div>');
			$charge_row.append($charge_note);
		}
		var charge_note = '';
		if (charge.reported_end_mismatch || charge.start_reported_only) {
			var reported_range;
			if (charge.reported_start !== undefined && charge.reported_start !== null
				&& charge.reported_end !== undefined && charge.reported_end !== null) {
				reported_range = charge.reported_start + '–' + charge.reported_end + '%';
			}
			else if (charge.reported_end !== undefined && charge.reported_end !== null) {
				reported_range = charge.reported_end + '%';
			}
			if (reported_range) {
				charge_note = jawnosT('Firmware/UPower reports a charge range of') + ' ' + reported_range + '. ';
			}
			if (charge.reported_end_mismatch && charge.end !== undefined && charge.end !== null) {
				charge_note += jawnosT('The kernel end threshold is') + ' ' + charge.end + '%. ';
			}
			charge_note += jawnosT('JawnOS writes only the slider ceiling; the reported range is read-only here.');
		}
		$charge_note.text(charge_note).toggle(!!charge_note);
	}
	else {
		powerPick(w, '#power_charge_row').hide();
	}
	['ac', 'battery'].forEach(function(source) {
		var entry = (status.config && status.config[source]) || {};
		powerPick(w, '#power_plan_' + source).val(entry.plan || 'balanced');
		powerPick(w, '#power_limit_' + source).val(entry.limit || (source == 'battery' ? 70 : 100));
		powerPick(w, '#power_limit_value_' + source).text((entry.limit || (source == 'battery' ? 70 : 100)) + '%');
		powerPick(w, '#power_boost_' + source).prop('checked', !!entry.boost);
		powerPick(w, '#power_source_' + source).attr('active', (status.source || '') == source ? 'yes' : 'no');
		powerPick(w, '#power_save_' + source).removeClass('power_dirty');
	});
	powerPick(w, '#power_auto').prop('checked', status.config && status.config.auto ? true : false);
	var idle = status.idle || {};
	powerPick(w, '#power_idle_enabled').prop('checked', idle.enabled ? true : false);
	powerPick(w, '#power_idle_minutes').val(String(idle.minutes || 10));
	var idleNote = '';
	if (idle.active) { idleNote = jawnosT('Power saver is on while the screen is off.'); }
	else if (idle.enabled) { idleNote = jawnosT('After the screen has been off for') + ' ' + (idle.minutes || 10) + ' ' + jawnosT('minutes'); }
	powerPick(w, '#power_idle_status').text(idleNote);
	var managing = !!(status.config && status.config.manage);
	powerPick(w, '#power_manage').prop('checked', managing);
	var guard = (status.config && status.config.guard) || {};
	powerPick(w, '#power_guard').prop('checked', guard.enabled === undefined ? true : !!guard.enabled);
	powerPick(w, '#power_guard_warn').val(guard.warn || 10);
	powerPick(w, '#power_guard_shutdown').val(guard.shutdown || 5);
	var thermal = (status.config && status.config.thermal) || {};
	powerPick(w, '#power_thermal_enabled').prop('checked', !!thermal.enabled);
	powerPick(w, '#power_thermal_target').val(String(thermal.target_c || 90));
	powerPick(w, '#power_thermal_floor').val(String(thermal.floor_pct || 50));
	powerPick(w, '#power_boost_watts').val(String((status.config && status.config.boost_watts) || 0));
	// With the master switch off a saved plan is only stored, not applied, so
	// the plan controls wait instead of offering a write that would go nowhere.
	powerPick(w, '#power_source_ac, #power_source_battery').find('select, input, button').prop('disabled', !managing);
	powerPick(w, '#power_auto, #power_apply').prop('disabled', !managing);
	var sleepCaps = status.sleep || {};
	// The selector names the profile in effect; its own block, or the shared
	// fallback, fills the four controls. Once the person has picked a profile
	// to edit, a poll must not yank the selector back and discard their edits.
	if (!powerPick(w, '#power_sleep_plan').data('picked')) {
		var sleepPlan = status.sleep_plan || 'balanced';
		powerPick(w, '#power_sleep_plan').val(sleepPlan);
		powerSleepFill(sleepPlan, w);
	}
	if (sleepCaps.lid) { powerPick(w, '#power_lid_row').show(); } else { powerPick(w, '#power_lid_row').hide(); }
	if (sleepCaps.adaptive_brightness) { powerPick(w, '#power_adaptive_brightness_row').show(); } else { powerPick(w, '#power_adaptive_brightness_row').hide(); }
	var sleepTypes = sleepCaps.types || [];
	if (sleepCaps.screen && sleepCaps.screen.supported) {
		powerPick(w, '#power_screen_timeout').prop('disabled', false);
	}
	else {
		powerPick(w, '#power_screen_timeout').prop('disabled', true);
	}
	if (!sleepTypes.length) {
		powerPick(w, '#power_sleep_type').prop('disabled', true);
		powerPick(w, '#power_sleep_now').prop('disabled', true);
		powerPick(w, '#power_sleep_timeout').prop('disabled', true);
		powerPick(w, '#power_sleep_note').text(jawnosT('This machine offers no sleep states.'));
	}
	else {
		powerPick(w, '#power_sleep_type').prop('disabled', false);
		powerPick(w, '#power_sleep_now').prop('disabled', false);
		powerPick(w, '#power_sleep_timeout').prop('disabled', false);
		powerPick(w, '#power_sleep_note').text('');
	}
	var bright = status.brightness || {};
	if (bright.supported) {
		powerPick(w, '#power_brightness_row').show();
		powerPick(w, '#power_brightness_note').hide();
		if (!powerPick(w, '#power_brightness').is(':focus')) {
			var bpct = (bright.percent === undefined || bright.percent === null) ? 100 : Math.round(parseFloat(bright.percent));
			powerPick(w, '#power_brightness').val(String(bpct));
			powerPick(w, '#power_brightness_value').text(bpct + '%');
		}
	}
	else {
		powerPick(w, '#power_brightness_row').hide();
		powerPick(w, '#power_brightness_note').show();
	}
	var cpu = status.cpu || {};
	if (cpu.supported) {
		powerPick(w, '#power_cpu_note').hide();
		powerPick(w, '#power_cpu_grid').show();
		powerPick(w, '#power_cpu_governor').text(jawnosT('Governor') + ': ' + (cpu.governor || '—'));
		powerPick(w, '#power_cpu_governor_detail').text(cpu.governor || '—');
		powerPick(w, '#power_cpu_epp').text(cpu.epp || '—');
		powerPick(w, '#power_cpu_driver').text(cpu.driver || '—');
		powerPick(w, '#power_cpu_firmware').text(cpu.firmware_profile || '—');
		powerPick(w, '#power_cpu_policies').text(cpu.policies || 0);
		powerPick(w, '#power_cpu_hardware_max').text(powerGHz(cpu.hardware_max_mhz) == '—' ? '—' : powerGHz(cpu.hardware_max_mhz) + ' GHz');
		powerPick(w, '#power_cpu_freq').text(powerGHz(cpu.cur_mhz) + ' / ' + powerGHz(cpu.max_mhz) + ' GHz');
		powerPick(w, '#power_cpu_turbo').text(cpu.turbo === undefined || cpu.turbo === null ? '—' : (cpu.turbo ? jawnosT('On') : jawnosT('Off')));
		powerPick(w, '#power_cpu_temp').text((cpu.temp_c === undefined || cpu.temp_c === null) ? '—' : cpu.temp_c + ' °C');
		powerPick(w, '#power_cpu_fan').text((cpu.fan_rpm === undefined || cpu.fan_rpm === null) ? '—' : cpu.fan_rpm + ' RPM');
		var curves = ['Balanced', 'Performance', 'Quiet'];
		powerPick(w, '#power_cpu_curve').text((cpu.thermal_policy === undefined || cpu.thermal_policy === null) ? '—' : jawnosT(curves[cpu.thermal_policy] || '—'));
		powerPick(w, '#power_cpu_fan_note').text(cpu.fan_pwm ? '' : jawnosT('The firmware owns the fan curve on this machine; the power plan chooses it.'));
		// On an EPP driver the scaling governor stays powersave for every plan;
		// without this note Performance looks like it changed nothing.
		var hwp = (cpu.governor == 'powersave' && cpu.epp);
		powerPick(w, '#power_cpu_hwp_note').toggle(!!hwp).text(hwp ? jawnosT('powersave is the scaling governor here; the energy preference is the speed setting.') : '');
	}
	else {
		powerPick(w, '#power_cpu_grid').hide();
		powerPick(w, '#power_cpu_hwp_note').hide().text('');
		powerPick(w, '#power_cpu_fan_note').hide().text('');
		powerPick(w, '#power_cpu_note').show();
	}
	var applied = status.applied || {};
	var applied_here = applied.source && applied.source == status.source;
	powerManagerNote(status, applied, w);
	if (!managing) {
		powerPick(w, '#power_status').text('');
	}
	else if (applied.error && applied_here) {
		powerPick(w, '#power_status').text(jawnosT('The plan could not be applied') + ': ' + applied.error);
	}
	else if (applied.supported === 0 && applied_here) {
		powerPick(w, '#power_status').text(jawnosT('Not available on this machine'));
	}
	else if (applied.plan && applied_here) {
		powerPick(w, '#power_status').text(jawnosT('Applied') + ': ' + powerPlanLabel(applied.plan) + (applied.limit ? ' · ' + applied.limit + '%' : ''));
	}
	else {
		powerPick(w, '#power_status').text('');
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

function powerSleepFill(plan, win) {
	var w = powerWindowBind(win);
	var block = powerSleepPlanBlock(plan);
	powerPick(w, '#power_screen_timeout').val(String(block.screen_timeout === undefined || block.screen_timeout === null ? 0 : block.screen_timeout));
	powerPick(w, '#power_sleep_timeout').val(String(block.sleep_timeout === undefined || block.sleep_timeout === null ? 0 : block.sleep_timeout));
	powerPick(w, '#power_lid_action').val(block.lid_action || 'suspend');
	powerPick(w, '#power_adaptive_brightness').val(block.adaptive_brightness === 'yes' ? 'yes' : 'no');
	powerPick(w, '#power_button_action').val(block.power_action || 'poweroff');
	powerPick(w, '#power_sleep_depth').val(block.suspend_depth || 'shallow');
	var caps = (powerStatusData && powerStatusData.sleep) || {};
	powerSleepTypes(caps.types || [], block.sleep_type, w);
}

function powerSleepTypes(types, wanted, win) {
	var w = powerWindowBind(win);
	var select = powerPick(w, '#power_sleep_type');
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

function powerCharge(end, win) {
	var w = powerWindowBind(win);
	powerPick(w, '#power_status').text(jawnosT('Saving…'));
	$.post('/manager/power/charge', { end: end }, function(result) {
		if (!result || !result.ok) {
			powerPick(w, '#power_status').text((result && result.error) ? result.error : jawnosT('The charge limit could not be saved.'));
			return;
		}
		powerLoad(w);
	}, 'json');
}

function powerBrightness(percent, win) {
	var w = powerWindowBind(win);
	powerPick(w, '#power_brightness_value').text(percent + '%');
	$.post('/manager/power/brightness', { percent: percent }, function(result) {
		if (!result || !result.ok) {
			powerPick(w, '#power_brightness_note').show().text((result && result.error) ? result.error : jawnosT('The brightness could not be set.'));
			return;
		}
		if (result.supported === 0) {
			powerPick(w, '#power_brightness_row').hide();
			powerPick(w, '#power_brightness_note').show().text(jawnosT('Not available on this machine'));
			return;
		}
		powerPick(w, '#power_brightness_note').hide();
		var b = result.brightness || {};
		if (b.supported && b.percent !== undefined && b.percent !== null) {
			var bpct = Math.round(parseFloat(b.percent));
			powerPick(w, '#power_brightness').val(String(bpct));
			powerPick(w, '#power_brightness_value').text(bpct + '%');
		}
		powerLoad(w);
	}, 'json');
}

function powerThermalSave(win) {
	var w = powerWindowBind(win);
	var data = {
		enabled: powerPick(w, '#power_thermal_enabled').prop('checked') ? 1 : 0,
		target_c: powerPick(w, '#power_thermal_target').val(),
		floor_pct: powerPick(w, '#power_thermal_floor').val()
	};
	powerPick(w, '#power_thermal_status').text(jawnosT('Saving…'));
	$.post('/manager/power/thermal', data, function(result) {
		if (!result || !result.ok) {
			powerPick(w, '#power_thermal_status').text((result && result.error) ? result.error : jawnosT('The thermal guard could not be saved.'));
			return;
		}
		powerPick(w, '#power_thermal_status').text('');
		powerLoad(w);
	}, 'json');
}

function powerBoostWattsSave(win) {
	var w = powerWindowBind(win);
	powerPick(w, '#power_boost_watts_status').text(jawnosT('Saving…'));
	$.post('/manager/power/boost_watts', { watts: powerPick(w, '#power_boost_watts').val() }, function(result) {
		if (!result || !result.ok) {
			powerPick(w, '#power_boost_watts_status').text((result && result.error) ? result.error : jawnosT('The ceiling could not be saved.'));
			return;
		}
		powerPick(w, '#power_boost_watts_status').text('');
		powerLoad(w);
	}, 'json');
}

function powerSleepSave(win) {
	var w = powerWindowBind(win);
	var sleep = powerPick(w, '#power_sleep_timeout');
	var data = {
		screen_timeout: powerPick(w, '#power_screen_timeout').val()
	};
	// A controller's Power page does not draw the Sleep row, so there is no
	// value to post; the domain keeps what it has and writes 0 to logind.
	if (sleep.length) { data.sleep_timeout = sleep.val(); }
	var plan = powerPick(w, '#power_sleep_plan').val();
	if (plan) { data.plan = plan; }
	var lid = powerPick(w, '#power_lid_action').val();
	if (lid) { data.lid_action = lid; }
	var adaptive = powerPick(w, '#power_adaptive_brightness').val();
	if (adaptive) { data.adaptive_brightness = adaptive; }
	var power = powerPick(w, '#power_button_action').val();
	if (power) { data.power_action = power; }
	var type = powerPick(w, '#power_sleep_type').val();
	if (type) { data.sleep_type = type; }
	var depth = powerPick(w, '#power_sleep_depth').val();
	if (depth) { data.suspend_depth = depth; }
	powerPick(w, '#power_sleep_status').text(jawnosT('Saving…'));
	$.post('/manager/power/sleep', data, function(result) {
		if (!result || !result.ok) {
			var reason = (result && result.error) ? result.error : jawnosT('The sleep settings could not be saved.');
			powerPick(w, '#power_sleep_status').text(reason);
			return;
		}
		powerSleepReport(result, w);
		powerPick(w, '#power_sleep_save').removeClass('power_dirty');
		// The poll pin protects unsaved edits. Once the profile in effect is
		// saved, release it so a cable/source change can move the card to the
		// newly active profile; a deliberately chosen other profile stays put.
		var activeSleepPlan = (powerStatusData && powerStatusData.sleep_plan) || '';
		var savedSleepPlan = plan || '';
		if (!savedSleepPlan || !activeSleepPlan || savedSleepPlan === activeSleepPlan) {
			powerPick(w, '#power_sleep_plan').removeData('picked');
		}
		powerLoad(w);
	}, 'json');
}

// Never claim a change the helper could not make: the screen row is best effort.
function powerSleepReport(result, win) {
	var w = powerWindowBind(win);
	var applied = result.applied || {};
	var screen = applied.screen || {};
	if (applied.dry_run) {
		powerPick(w, '#power_sleep_status').text(jawnosT('The settings were saved. This machine is in a dry run, so nothing was written.'));
	}
	else if (screen.supported === 0) {
		powerPick(w, '#power_sleep_status').text(jawnosT('The settings were saved, but the screen timer is not available on this machine.'));
	}
	else if (screen.ok === 0) {
		powerPick(w, '#power_sleep_status').text(jawnosT('The settings were saved, but the screen timer could not be changed.'));
	}
	else {
		powerPick(w, '#power_sleep_status').text(jawnosT('The sleep and display settings were saved.'));
	}
}

function powerSleepNow(win) {
	var w = powerWindowBind(win);
	var type = powerPick(w, '#power_sleep_type').val();
	if (!type) {
		powerPick(w, '#power_sleep_status').text(jawnosT('This machine offers no sleep states.'));
		return;
	}
	powerPick(w, '#power_sleep_status').text(jawnosT('Sleeping…'));
	$.post('/manager/power/sleep_now', { type: type }, function(result) {
		if (!result || !result.ok) {
			var reason = (result && result.error) ? result.error : jawnosT('That did not work.');
			powerPick(w, '#power_sleep_status').text(reason);
		}
	}, 'json');
}

// Who is writing the power knobs. A competing daemon that is still running
// wins the race, and Auto leaves it in charge on purpose; once a real plan is
// applied JawnOS has stopped it, and the line names the plan that governs.
function powerManagerNote(status, applied, win) {
	var w = powerWindowBind(win);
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
	powerPick(w, '#power_manager_note').text(text);
}

function powerLoad(win) {
	var w = powerWindowBind(win);
	if (!w.length) { return; }
	$.ajax({
		url: '/manager/power_status',
		type: 'GET',
		cache: false,
		success: function(status) { powerRender(status, w); }
	});
}

function powerSave(source, win) {
	var w = powerWindowBind(win);
	var plan = powerPick(w, '#power_plan_' + source).val();
	var limit = powerPick(w, '#power_limit_' + source).val();
	var boost = powerPick(w, '#power_boost_' + source).prop('checked') ? 1 : 0;
	powerPick(w, '#power_status').text(jawnosT('Saving…'));
	$.post('/manager/power/plan', { source: source, plan: plan, limit: limit, boost: boost }, function(result) {
		if (!result || !result.ok) {
			powerPick(w, '#power_status').text(jawnosT('The plan could not be saved.'));
			return;
		}
		powerLoad(w);
	}, 'json');
}

function powerAuto(on, win) {
	var w = powerWindowBind(win);
	$.post('/manager/power/auto', { auto: on ? 1 : 0 }, function(result) {
		if (!result || !result.ok) { powerPick(w, '#power_status').text(jawnosT('The setting could not be saved.')); }
		else { powerLoad(w); }
	}, 'json');
}

function powerIdleSave(win) {
	var w = powerWindowBind(win);
	var enabled = powerPick(w, '#power_idle_enabled').prop('checked') ? 1 : 0;
	var minutes = powerPick(w, '#power_idle_minutes').val();
	$.post('/manager/power/idle', { enabled: enabled, minutes: minutes }, function(result) {
		if (!result || !result.ok) { powerPick(w, '#power_status').text(jawnosT('The setting could not be saved.')); }
		else { powerLoad(w); }
	}, 'json');
}

function powerManage(on, win) {
	var w = powerWindowBind(win);
	$.post('/manager/power/manage', { manage: on ? 1 : 0 }, function(result) {
		if (!result || !result.ok) { powerPick(w, '#power_status').text(jawnosT('The setting could not be saved.')); }
		powerLoad(w);
	}, 'json');
}

// The low-battery guard is a computer/controller setting. A phone does not draw
// the row, so this route is never reached there.
function powerGuard(on, win) {
	var w = powerWindowBind(win);
	$.post('/manager/power/guard', { enabled: on ? 1 : 0 }, function(result) {
		if (!result || !result.ok) { powerPick(w, '#power_status').text(jawnosT('The setting could not be saved.')); }
		powerLoad(w);
	}, 'json');
}

// The two percentages are saved together; the domain keeps the shutdown below
// the warning and reloads the clean pair, so a bad pair corrects itself.
function powerGuardLimits(win) {
	var w = powerWindowBind(win);
	var warn = parseInt(powerPick(w, '#power_guard_warn').val(), 10) || 10;
	var shutdown = parseInt(powerPick(w, '#power_guard_shutdown').val(), 10) || 5;
	$.post('/manager/power/guard', { warn: warn, shutdown: shutdown }, function(result) {
		if (!result || !result.ok) { powerPick(w, '#power_status').text(jawnosT('The setting could not be saved.')); }
		powerLoad(w);
	}, 'json');
}

function powerApply(win) {
	var w = powerWindowBind(win);
	powerPick(w, '#power_status').text(jawnosT('Applying…'));
	$.post('/manager/power/apply', {}, function(result) {
		if (!result || !result.ok) {
			powerPick(w, '#power_status').text(jawnosT('The plan could not be applied') + (result && result.error ? ': ' + result.error : '.'));
			return;
		}
		powerLoad(w);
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

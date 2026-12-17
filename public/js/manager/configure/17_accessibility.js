// ---- Accessibility pill (Configure) ----------------------------------------
// Per-machine accessibility settings, kept in the house settings blob and
// pushed to the phone's Android accessibility service through the device
// bridge; on a Linux desktop Probe posts to the same route and the server runs
// scripts/accessibility_linux.pl over the AT-SPI2 bus. One device card is shown
// at a time, chosen from the chip bar; the choice is kept per browser like the
// utility controller's device bar.
function accessibilityT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function accessibilityDeviceKey() {
	try { return localStorage.getItem('jawnos_accessibility_device') || ''; }
	catch (e) { return ''; }
}

// The three section pills (Sensors / Transcribe / Packages) switch every
// machine's panels together. The pick is kept in this browser for the reload
// that follows a save, and written to the server so another browser reopens
// the same section.
function accessibilitySectionKey() {
	try { return localStorage.getItem('jawnos_accessibility_section') || ''; }
	catch (e) { return ''; }
}

function accessibilitySectionCurrent() {
	var stored = accessibilitySectionKey();
	if (stored) { return stored; }
	var active = $('#accessibility_panel .accessibility_section_toggle.active').attr('tab') || '';
	return active || 'accessibility_sensors';
}

function accessibilitySectionShow(tab, save) {
	if (!tab) { tab = 'accessibility_sensors'; }
	var root = $('#accessibility_panel');
	if (!root.length) { return; }
	var section = tab.replace(/^accessibility_/, '');
	root.find('.accessibility_section_toggle').each(function() {
		var on = ($(this).attr('tab') || '') === tab;
		$(this).toggleClass('active', on).attr('aria-selected', on ? 'true' : 'false');
	});
	root.find('.accessibility_section_panel').each(function() {
		var on = ($(this).attr('data-accessibility-section') || '') === section;
		this.style.display = on ? '' : 'none';
	});
	if (tab !== 'accessibility_sensors') {
		if (typeof accessibilityStopAutoRefresh === 'function') { accessibilityStopAutoRefresh(); }
	}
	else if (typeof accessibilitySensorsOnShow === 'function'
		&& accessibilitySelectedView().find('#accessibility_sensors_section').length) {
		accessibilitySensorsOnShow();
	}
	else if (typeof accessibilityStopAutoRefresh === 'function') {
		accessibilityStopAutoRefresh();
	}
	if (save) {
		try { localStorage.setItem('jawnos_accessibility_section', tab); } catch (e) {}
		if (typeof settingSetter === 'function') {
			settingSetter({ app: '__president', setting: 'accessibility_tab', value: tab });
		}
	}
}

function accessibilityDeviceApply() {
	var root = $('#accessibility_panel');
	if (!root.length) { return; }
	var views = root.find('.accessibility_device_view');
	if (!views.length) { return; }
	var key = accessibilityDeviceKey();
	var picked = views.filter(function() {
		return ($(this).attr('data-accessibility-device') || '') === key;
	}).first();
	if (!picked.length) { picked = views.first(); }
	key = picked.attr('data-accessibility-device') || '';
	views.each(function() { $(this).prop('hidden', this !== picked[0]); });
	root.find('.accessibility_device_chip').each(function() {
		var on = ($(this).attr('data-accessibility-device') || '') === key;
		$(this).attr('status', on ? 'active' : '');
	});
	if (typeof accessibilitySectionShow === 'function') {
		accessibilitySectionShow(accessibilitySectionCurrent(), false);
	}
	else if (typeof accessibilitySensorsOnShow === 'function') {
		accessibilitySensorsOnShow();
	}
}

function accessibilitySelectedView() {
	var root = $('#accessibility_panel');
	return root.find('.accessibility_device_view').filter(function() {
		return !this.hidden;
	}).first();
}

$(document).on('click', '#accessibility_setting', function() {
	var b = $(this);
	b.text('* ' + jawnosConfigureLabel(b));
	$.ajax({
		url: '/manager/configure/accessibility',
		type: 'GET',
		data: { timestamp: Date.now() },
		success: function(response) {
			var html = (typeof response === 'string') ? response : ((response && response.html) || '');
			$('#accessibility_list').html(html);
			accessibilityDeviceApply();
			b.text(jawnosConfigureLabel(b));
			if (jawnosConfigureShow('accessibility_setting', $('#accessibility_list'))) {
				b.attr('status', 'active');
			}
		},
		error: function() {
			b.text(jawnosConfigureLabel(b));
		}
	});
});

$(document).on('click', '.accessibility_device_chip', function() {
	var key = $(this).attr('data-accessibility-device') || '';
	try { localStorage.setItem('jawnos_accessibility_device', key); } catch (e) {}
	accessibilityDeviceApply();
});

$(document).on('click', '#accessibility_panel .accessibility_section_toggle', function() {
	accessibilitySectionShow($(this).attr('tab'), true);
});

$(document).on('click', '.accessibility_app_add', function() {
	var view = $(this).closest('.accessibility_device_view');
	var template = view.find('.accessibility_app_row_template').first();
	if (!template.length) { template = $('#accessibility_panel .accessibility_app_row_template').first(); }
	if (!view.length || !template.length) { return; }
	var row = template.clone()
		.removeClass('accessibility_app_row_template')
		.removeAttr('hidden')
		.removeAttr('id');
	row.find('input').val('');
	row.find('select.accessibility_app_mode').val('ledger');
	view.find('.accessibility_apps').append(row);
	row.find('.accessibility_app_package').trigger('focus');
});

// The package is an editable text field with the phone's installed apps as
// suggestions, so a package that is not launchable (or no longer installed)
// can still be tracked. Picking a suggestion fills a blank label.
$(document).on('change input', 'input.accessibility_app_package', function() {
	var input = $(this);
	var row = input.closest('.accessibility_app_row');
	var label = row.find('.accessibility_app_label');
	var pkg = $.trim(input.val() || '');
	if (!pkg || $.trim(label.val() || '')) { return; }
	var list = input.attr('list') || '';
	if (!list) { return; }
	var picked = '';
	$('#' + list + ' option').each(function() {
		if (($(this).attr('value') || '') === pkg) {
			picked = $.trim(String($(this).attr('label') || $(this).text() || ''));
			return false;
		}
	});
	if (picked) { label.val(picked); }
});

$(document).on('click', '.accessibility_app_remove', function() {
	$(this).closest('.accessibility_app_row').remove();
});

$(document).on('click', '.accessibility_blocked_add', function() {
	var view = $(this).closest('.accessibility_device_view');
	var template = view.find('.accessibility_blocked_row_template').first();
	if (!template.length) { template = $('#accessibility_panel .accessibility_blocked_row_template').first(); }
	if (!view.length || !template.length) { return; }
	var row = template.clone()
		.removeClass('accessibility_blocked_row_template')
		.removeAttr('hidden')
		.removeAttr('id');
	row.find('input').val('');
	view.find('.accessibility_blocked_packages').append(row);
	row.find('.accessibility_blocked_package').trigger('focus');
});

$(document).on('click', '.accessibility_blocked_remove', function() {
	$(this).closest('.accessibility_blocked_row').remove();
});

$(document).on('change', '.accessibility_paused', function() {
	var view = $(this).closest('.accessibility_device_view');
	view.find('.accessibility_paused_indicator').prop('hidden', !$(this).prop('checked'));
});

function accessibilityGather(view) {
	var number = function(selector, fallback) {
		var n = Number(view.find(selector).val());
		return isFinite(n) ? n : fallback;
	};
	var config = {
		enabled: view.find('.accessibility_enabled').prop('checked') ? true : false,
		paused: view.find('.accessibility_paused').prop('checked') ? true : false,
		capture_text: view.find('.accessibility_capture_text').prop('checked') ? true : false,
		screenshot_fallback: view.find('.accessibility_screenshot_fallback').prop('checked') ? true : false,
		read_aloud: view.find('.accessibility_read_aloud').prop('checked') ? true : false,
		redact_fields: view.find('.accessibility_redact_fields').prop('checked') ? true : false,
		debounce_ms: number('.accessibility_debounce_ms', 600),
		max_nodes: number('.accessibility_max_nodes', 400),
		keep_snapshots: number('.accessibility_keep_snapshots', 10),
		retention_minutes: number('.accessibility_retention_minutes', 0),
		audit_keep: number('.accessibility_audit_keep', 50),
		blocked_packages: [],
		apps: []
	};
	var seenBlocked = {};
	view.find('.accessibility_blocked_package').each(function() {
		var row = $(this).closest('.accessibility_blocked_row');
		if (row.hasClass('accessibility_blocked_row_template')) { return; }
		var pkg = $.trim($(this).val() || '');
		if (!pkg || seenBlocked[pkg]) { return; }
		seenBlocked[pkg] = true;
		config.blocked_packages.push(pkg);
	});
	view.find('.accessibility_apps .accessibility_app_row').each(function() {
		var row = $(this);
		var pkg = $.trim(row.find('.accessibility_app_package').val() || '');
		if (!pkg) { return; }
		var label = $.trim(row.find('.accessibility_app_label').val() || '');
		var account = $.trim(row.find('.accessibility_app_account').val() || '');
		var mode = row.find('.accessibility_app_mode').val() || 'ledger';
		config.apps.push({ package: pkg, label: label || pkg, mode: mode, account: account });
	});
	return config;
}

function accessibilityAssistGather(view) {
	var text = view.find('.accessibility_assist_text_size').val() || 'normal';
	if (text !== 'large' && text !== 'larger') { text = 'normal'; }
	var contrast = view.find('.accessibility_assist_contrast').val() === 'high' ? 'high' : 'off';
	var motion = view.find('.accessibility_assist_reduced_motion').prop('checked') ? 'on' : 'off';
	return { text_size: text, contrast: contrast, reduced_motion: motion };
}

function accessibilityAssistPaint(assist) {
	if (!document.body) { return; }
	assist = assist || {};
	var text = assist.text_size;
	if (text !== 'large' && text !== 'larger') { text = 'normal'; }
	document.body.setAttribute('data-assist-text', text);
	document.body.setAttribute('data-assist-contrast', assist.contrast === 'high' ? 'high' : 'off');
	document.body.setAttribute('data-assist-motion', assist.reduced_motion === 'on' ? 'on' : 'off');
}

function accessibilityReload(device, statusText) {
	$.ajax({
		url: '/manager/configure/accessibility',
		type: 'GET',
		data: { timestamp: Date.now() },
		success: function(response) {
			var html = (typeof response === 'string') ? response : ((response && response.html) || '');
			$('#accessibility_list').html(html);
			if (device) {
				try { localStorage.setItem('jawnos_accessibility_device', device); } catch (e) {}
			}
			accessibilityDeviceApply();
			if (statusText) {
				var view = $('#accessibility_panel .accessibility_device_view').filter(function() {
					return ($(this).attr('data-accessibility-device') || '') === device;
				}).first();
				if (!view.length) { view = accessibilitySelectedView(); }
				view.find('.accessibility_save_status').text(statusText);
			}
		},
		error: function() {
			if (statusText) { accessibilitySelectedView().find('.accessibility_save_status').text(statusText); }
		}
	});
}

$(document).on('click', '.accessibility_save', function() {
	var button = $(this);
	var view = button.closest('.accessibility_device_view');
	var device = view.attr('data-accessibility-device') || '';
	var status = view.find('.accessibility_save_status');
	var assistSent = accessibilityAssistGather(view);
	button.prop('disabled', true);
	status.text(accessibilityT('Saving…'));
	$.ajax({
		url: '/manager/configure/accessibility/save',
		type: 'POST',
		dataType: 'json',
		data: {
			device: device,
			config: JSON.stringify(accessibilityGather(view)),
			assist: JSON.stringify(assistSent)
		},
		success: function(response) {
			button.prop('disabled', false);
			if (!response || response.ok === 0) {
				status.text((response && response.error) || accessibilityT('Could not save.'));
				return;
			}
			if (device === (typeof signatorial !== 'undefined' ? signatorial : '')) {
				accessibilityAssistPaint(response.assist || assistSent);
			}
			var message = accessibilityT('Saved.');
			if (response.bridge) {
				message = response.bridge.ok
					? accessibilityT('Saved and sent to the Android accessibility service.')
					: accessibilityT('Saved here, but the Android bridge did not answer.');
			}
			accessibilityReload(device, message);
		},
		error: function() {
			button.prop('disabled', false);
			status.text(accessibilityT('Could not save.'));
		}
	});
});

$(document).on('click', '.accessibility_read_aloud_play', function() {
	var button = $(this);
	var view = button.closest('.accessibility_device_view');
	var device = view.attr('data-accessibility-device') || '';
	var text = $.trim(view.find('.accessibility_read_aloud_text').val() || '');
	var status = view.find('.accessibility_read_aloud_status');
	button.prop('disabled', true);
	status.text(accessibilityT('Reading aloud…'));
	$.ajax({
		url: '/manager/configure/accessibility/read_aloud',
		type: 'POST',
		dataType: 'json',
		data: { device: device, text: text },
		success: function(response) {
			button.prop('disabled', false);
			if (!response || response.ok === 0) {
				status.text((response && response.error) || accessibilityT('Could not read aloud.'));
				return;
			}
			var message = response.source === 'screen'
				? accessibilityT('Reading the current screen aloud.')
				: (response.source === 'selection'
					? accessibilityT('Reading the selected text aloud.')
					: accessibilityT('Reading aloud.'));
			status.text(message);
		},
		error: function() {
			button.prop('disabled', false);
			status.text(accessibilityT('Could not read aloud.'));
		}
	});
});

$(document).on('click', '.accessibility_probe', function() {
	var button = $(this);
	var view = button.closest('.accessibility_device_view');
	var device = view.attr('data-accessibility-device') || '';
	var pkg = $.trim(view.find('.accessibility_probe_package').val() || '');
	var screenshot = view.find('.accessibility_probe_screenshot').prop('checked') ? 1 : 0;
	var out = view.find('.accessibility_probe_output');
	out.prop('hidden', false).text(accessibilityT('Probing…'));
	button.prop('disabled', true);
	$.ajax({
		url: '/manager/configure/accessibility/probe',
		type: 'POST',
		dataType: 'json',
		data: { device: device, package: pkg, screenshot: screenshot },
		success: function(response) {
			button.prop('disabled', false);
			var text;
			try { text = JSON.stringify(response, null, 2); }
			catch (e) { text = String(response); }
			if (typeof text !== 'string') { text = String(response); }
			if (text.length > 24000) { text = text.slice(0, 24000) + '\n…'; }
			out.text(text);
		},
		error: function() {
			button.prop('disabled', false);
			out.text(accessibilityT('The probe could not reach that machine.'));
		}
	});
});

$(document).on('click', '.accessibility_ledger_check', function() {
	var button = $(this);
	var view = button.closest('.accessibility_device_view');
	var out = view.find('.accessibility_probe_output');
	out.prop('hidden', false).text(accessibilityT('Checking…'));
	button.prop('disabled', true);
	$.ajax({
		url: '/manager/accessibility/ledger/check',
		type: 'POST',
		dataType: 'json',
		data: {},
		success: function(response) {
			button.prop('disabled', false);
			var text;
			try { text = JSON.stringify(response, null, 2); }
			catch (e) { text = String(response); }
			if (typeof text !== 'string') { text = String(response); }
			if (text.length > 24000) { text = text.slice(0, 24000) + '\n…'; }
			out.text(text);
		},
		error: function() {
			button.prop('disabled', false);
			out.text(accessibilityT('The ledger check could not run.'));
		}
	});
});

$(document).on('click', '.accessibility_open_settings', function() {
	var button = $(this);
	var view = button.closest('.accessibility_device_view');
	var device = view.attr('data-accessibility-device') || '';
	var status = view.find('.accessibility_save_status');
	button.prop('disabled', true);
	$.ajax({
		url: '/manager/configure/accessibility/open_settings',
		type: 'POST',
		dataType: 'json',
		data: { device: device },
		success: function(response) {
			button.prop('disabled', false);
			if (!response || response.ok === 0) {
				status.text((response && response.error) || accessibilityT('Could not open accessibility settings.'));
				return;
			}
			status.text(accessibilityT('Opened accessibility settings.'));
		},
		error: function() {
			button.prop('disabled', false);
			status.text(accessibilityT('Could not open accessibility settings.'));
		}
	});
});

// ---- Accessibility selection and transcript actions ------------------------
// Localized buttons added to the phone's Accessibility card. Each one is a
// deliberate press: selection save/translate/speak reads the latest snapshot
// via the house route, and transcript save uses the same Notes routes as the
// companion's suggested actions.
function accessibilityModesStatus(button, message) {
	var view = button.closest('.accessibility_device_view');
	if (view.length) { view.find('.accessibility_modes_status').text(message || ''); }
}

$(document).on('click', '.accessibility_selection_save, .accessibility_selection_translate, .accessibility_selection_speak', function() {
	var button = $(this);
	var view = button.closest('.accessibility_device_view');
	var app = $.trim(view.find('.accessibility_modes_app').val() || '');
	var op = 'note';
	if (button.hasClass('accessibility_selection_translate')) { op = 'translate'; }
	else if (button.hasClass('accessibility_selection_speak')) { op = 'speak'; }
	button.prop('disabled', true);
	accessibilityModesStatus(button, accessibilityT('Working…'));
	$.ajax({
		url: '/manager/accessibility/selection/act',
		type: 'POST',
		dataType: 'json',
		data: { op: op, app: app },
		success: function(response) {
			button.prop('disabled', false);
			if (!response || response.ok === 0) {
				accessibilityModesStatus(button, (response && response.error) || accessibilityT('That action could not be completed.'));
				return;
			}
			if (op === 'translate') {
				accessibilityModesStatus(button, response.translation ? (accessibilityT('Translation:') + ' ' + response.translation) : accessibilityT('Translated.'));
			}
			else if (op === 'speak') {
				accessibilityModesStatus(button, accessibilityT('Reading aloud.'));
			}
			else {
				accessibilityModesStatus(button, accessibilityT('Saved.'));
			}
		},
		error: function() {
			button.prop('disabled', false);
			accessibilityModesStatus(button, accessibilityT('That action could not be completed.'));
		}
	});
});

$(document).on('click', '.accessibility_transcript_save', function() {
	var button = $(this);
	var view = button.closest('.accessibility_device_view');
	var app = $.trim(view.find('.accessibility_modes_app').val() || '');
	button.prop('disabled', true);
	accessibilityModesStatus(button, accessibilityT('Working…'));
	$.ajax({
		url: '/manager/accessibility/transcript/save',
		type: 'POST',
		dataType: 'json',
		data: { app: app || 'notes' },
		success: function(response) {
			button.prop('disabled', false);
			if (!response || response.ok === 0) {
				accessibilityModesStatus(button, (response && response.error) || accessibilityT('That action could not be completed.'));
				return;
			}
			accessibilityModesStatus(button, accessibilityT('Saved.'));
		},
		error: function() {
			button.prop('disabled', false);
			accessibilityModesStatus(button, accessibilityT('That action could not be completed.'));
		}
	});
});

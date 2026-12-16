// ---- Accessibility pill (Configure) ----------------------------------------
// Per-machine accessibility settings, kept in the house settings blob and
// pushed to the phone's Android accessibility service through the device
// bridge. One device card is shown at a time, chosen from the chip bar; the
// choice is kept per browser like the utility controller's device bar.
function accessibilityT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function accessibilityDeviceKey() {
	try { return localStorage.getItem('jawnos_accessibility_device') || ''; }
	catch (e) { return ''; }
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
	if (typeof accessibilitySensorsOnShow === 'function') { accessibilitySensorsOnShow(); }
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
	row.find('select.accessibility_app_package').prop('selectedIndex', 0);
	row.find('select.accessibility_app_mode').val('ledger');
	view.find('.accessibility_apps').append(row);
	row.find('.accessibility_app_package').trigger('focus');
});

$(document).on('change', 'select.accessibility_app_package', function() {
	var select = $(this);
	var row = select.closest('.accessibility_app_row');
	var label = row.find('.accessibility_app_label');
	var picked = $.trim(String(select.find('option:selected').attr('data-label') || ''));
	if (picked && !$.trim(label.val() || '')) { label.val(picked); }
});

$(document).on('click', '.accessibility_app_remove', function() {
	$(this).closest('.accessibility_app_row').remove();
});

function accessibilityGather(view) {
	var number = function(selector, fallback) {
		var n = Number(view.find(selector).val());
		return isFinite(n) ? n : fallback;
	};
	var blocked = String(view.find('.accessibility_blocked_packages').val() || '');
	var blockedList = blocked.split(/[\s,]+/).map(function(s) { return s.trim(); }).filter(function(s) { return s.length; });
	var config = {
		enabled: view.find('.accessibility_enabled').prop('checked') ? true : false,
		paused: view.find('.accessibility_paused').prop('checked') ? true : false,
		capture_text: view.find('.accessibility_capture_text').prop('checked') ? true : false,
		screenshot_fallback: view.find('.accessibility_screenshot_fallback').prop('checked') ? true : false,
		redact_fields: view.find('.accessibility_redact_fields').prop('checked') ? true : false,
		debounce_ms: number('.accessibility_debounce_ms', 600),
		max_nodes: number('.accessibility_max_nodes', 400),
		keep_snapshots: number('.accessibility_keep_snapshots', 10),
		retention_minutes: number('.accessibility_retention_minutes', 0),
		audit_keep: number('.accessibility_audit_keep', 50),
		blocked_packages: blockedList,
		apps: []
	};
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
	button.prop('disabled', true);
	status.text(accessibilityT('Saving…'));
	$.ajax({
		url: '/manager/configure/accessibility/save',
		type: 'POST',
		dataType: 'json',
		data: {
			device: device,
			config: JSON.stringify(accessibilityGather(view))
		},
		success: function(response) {
			button.prop('disabled', false);
			if (!response || response.ok === 0) {
				status.text((response && response.error) || accessibilityT('Could not save.'));
				return;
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

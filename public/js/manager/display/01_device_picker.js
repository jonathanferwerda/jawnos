// The Display app's device selector. The tabs are this machine (Me) plus one
// per device class. The dropdown beside them adds a remote machine the house
// can reach: choosing one sends every change through
// /manager/display/set_remote instead of this device's own row. The transport
// is another owner's; when it is absent the dropdown keeps only This device and
// says so rather than breaking the local controls.

// key (uuid/signatorial/name) => machine record from /manager/display/machines
var displayMachines = {};

function displayDeviceInit() {
	var root = $('#display');
	if (!root.length) { return; }
	displayCurrentDevice = root.attr('data-current') || displaySignatorial
		|| (typeof signatorial !== 'undefined' ? signatorial : '');
	$(document).off('click', '.display_device_tab').on('click', '.display_device_tab', function() {
		displayDeviceSelect($(this).attr('data-device'));
	});
	displayDeviceApply(displayCurrentDevice);
}

// Populate the remote-machine dropdown. A missing route, an error or an empty
// list all leave This device selected and, when the transport is absent, add a
// disabled row explaining why no remote machine is offered.
function displayMachinesInit() {
	displayRemote = null;
	displayMachines = {};
	var select = $('#display_machine_select');
	if (!select.length) { return; }
	// A rebind (a restored window, or the opener and the restore both firing)
	// must not stack a second set of remote options.
	select.find('option').filter(function () { return this.value !== ''; }).remove();
	select.off('change').on('change', function() {
		var key = $(this).val();
		if (!key) {
			displayRemote = null;
			$('.display_device_bar').removeClass('display_remote');
			displayDeviceApply(displayCurrentDevice);
			return;
		}
		var machine = displayMachines[key];
		if (!machine) { return; }
		displayRemote = machine;
		$('.display_device_bar').addClass('display_remote');
		displayDeviceNote(displayRemoteNote());
	});
	$.ajax({
		url: '/manager/display/machines',
		type: 'GET',
		dataType: 'json',
		success: function(response) {
			if (!response || !response.ok || !(response.machines instanceof Array)) {
				displayMachinesUnavailable(select);
				return;
			}
			for (var i = 0; i < response.machines.length; i++) {
				var machine = response.machines[i];
				if (!machine) { continue; }
				var key = machine.uuid || machine.signatorial || machine.name;
				if (!key) { continue; }
				displayMachines[key] = machine;
				var label = machine.name || machine.signatorial || machine.uuid || key;
				if (machine.reachable === false) {
					label += ' (' + displayT('unreachable') + ')';
				}
				$('<option>').val(key).text(label).appendTo(select);
			}
		},
		error: function(xhr) {
			// A 404 is the transport not landing yet; anything else is a plain
			// unreachable server. Either way the local controls stay usable.
			displayMachinesUnavailable(select);
		}
	});
}

function displayMachinesUnavailable(select) {
	var option = $('<option>').attr('disabled', 'disabled')
		.text(displayT('Remote control is not available yet'));
	option.appendTo(select);
}

// A small translation shim: jawnosT lives in the core bundle, but the app must
// not throw if it has not loaded yet.
function displayT(text, arg) {
	if (typeof jawnosT === 'function') {
		return (arguments.length > 1) ? jawnosT(text, arg) : jawnosT(text);
	}
	if (arguments.length > 1) {
		return String(text).replace('{0}', arg);
	}
	return text;
}

function displayDeviceNote(text) {
	$('#display_device_note').text(text || '');
}

function displayRemoteNote() {
	if (!displayRemote) { return ''; }
	return displayT('Changing {0}; changes apply on its next load.',
		displayRemote.name || displayRemote.signatorial || displayRemote.uuid || '');
}

// Send one page change to the chosen remote machine. Each setting is its own
// request, matching the transport's { machine, setting, value } contract. A
// missing route or ok:0 leaves the local controls untouched and says so.
function displayRemoteSave(settings, done) {
	if (!displayRemote || !settings) { return; }
	var machine = displayRemote.uuid || displayRemote.signatorial || displayRemote.name;
	var keys = [];
	for (var key in settings) {
		if (Object.prototype.hasOwnProperty.call(settings, key)) { keys.push(key); }
	}
	if (!keys.length) {
		if (typeof done === 'function') { done(null); }
		return;
	}
	var remaining = keys.length;
	var failure = null;
	function settle(error) {
		if (error && !failure) { failure = error; }
		remaining--;
		if (remaining > 0) { return; }
		if (failure) {
			displayDeviceNote(displayRemoteError(failure));
			if (typeof done === 'function') { done(null); }
			return;
		}
		displayDeviceNote(displayT('Saved on {0}; it applies on its next load.',
			displayRemote.name || displayRemote.signatorial || displayRemote.uuid || ''));
		if (typeof done === 'function') { done({ ok: 1, remote: true }); }
	}
	for (var i = 0; i < keys.length; i++) {
		(function(key) {
			$.ajax({
				url: '/manager/display/set_remote',
				type: 'POST',
				dataType: 'json',
				data: { machine: machine, setting: key, value: settings[key] },
				success: function(response) {
					if (response && response.ok) { settle(null); }
					else { settle((response && response.error) ? response.error : '__error__'); }
				},
				error: function(xhr) {
					settle((xhr && xhr.status === 404) ? '__missing__' : '__error__');
				}
			});
		})(keys[i]);
	}
}

function displayRemoteError(failure) {
	if (failure === '__missing__') { return displayT('Remote control is not available yet'); }
	if (failure === '__error__') { return displayT('Could not reach that machine.'); }
	return failure;
}

function displayDeviceSelect(device) {
	if (!device) { return; }
	// A tab is this device or its class: leaving any remote behind.
	if (displayRemote) {
		displayRemote = null;
		$('#display_machine_select').val('');
		$('.display_device_bar').removeClass('display_remote');
	}
	displayCurrentDevice = device;
	$('.display_device_tab').each(function() {
		$(this).toggleClass('selected', $(this).attr('data-device') === device);
	});
	displayDeviceApply(device);
}

// Paint one device's saved values into the three cards without saving or
// applying the zoom to this window: the tabs are a view, and moving one must
// not resize the desk.
function displayDeviceApply(device) {
	var state = displaySettingsFor(device);
	// An unset value is Follow theme, the page's default tile.
	var value = state.wallpaper || 'theme';

	$('.display_wallpaper_cell').each(function() {
		$(this).toggleClass('selected', ($(this).attr('data-value') || '') === value);
	});

	var opacity = (state.wallpaper_opacity != null && state.wallpaper_opacity !== '')
		? state.wallpaper_opacity : '';
	$('#display_wallpaper_opacity').val(opacity === '' ? 1 : opacity);
	displayOpacityLabel();

	var timeout = (state.wallpaper_timeout != null && state.wallpaper_timeout !== '')
		? state.wallpaper_timeout : '300';
	$('#display_wallpaper_timeout').val(timeout);

	$('#display_screensaver_style').val(state.screensaver_style || 'cartoon');
	$('#display_screensaver_timeout').val(state.screensaver_timeout || '');

	$('#display_zoom').val(state.ui_zoom || 100);
	$('#display_zoom_value').text(state.ui_zoom || 100);

	var name = $('.display_device_tab[data-device="' + device + '"]').text() || device;
	displayDeviceNote(displayT('Changes save for {0}.', name));
}

// The pills (Wallpaper, Screensaver, Accessibility) are a view of one window:
// the clicked pill paints its own card group and nothing else. The window's
// markup is inserted with .html(), so an inline script would never run; the
// binding lives here, after the window has rendered.
//
// The selected tab and the chosen remote are this window's view; the machine
// list is the server's answer and is shared by every Display window.

function displayPillsInit(win) {
	var w = displayWind(win);
	if (!w.length) { return; }
	var st = displayView(w);
	if (!st) { return; }
	if (!st.pill) { st.pill = 'wallpaper'; }
	w.off('click.display_pills').on('click.display_pills', '.display_pill', function() {
		var self = displayWind(this);
		var s = self.length ? displayView(self) : null;
		if (!s) { return; }
		s.pill = $(this).attr('data-pill') || 'wallpaper';
		displayPillsApply(self);
	});
	displayPillsApply(w);
}

function displayPillsApply(win) {
	var w = displayWind(win);
	if (!w.length) { return; }
	var st = displayView(w);
	if (!st) { return; }
	var pick = st.pill || 'wallpaper';
	displaySelect(w, '.display_pill').each(function() {
		$(this).toggleClass('selected', ($(this).attr('data-pill') || '') === pick);
	});
	displaySelect(w, '.display_card[data-group]').each(function() {
		this.style.display = (($(this).attr('data-group') || '') === pick) ? '' : 'none';
	});
}

function displayDeviceInit(win) {
	var w = displayWind(win);
	if (!w.length) { return; }
	var st = displayView(w);
	if (!st) { return; }
	$(document).off('click.display_device').on('click.display_device', '.display_device_tab', function() {
		var self = displayWind(this);
		if (self.length) { displayDeviceSelect(self, $(this).attr('data-device')); }
	});
	displayDeviceApply(w, st.device);
}

// Populate the remote-machine dropdown. A missing route, an error or an empty
// list all leave This device selected and, when the transport is absent, add a
// disabled row explaining why no remote machine is offered.
function displayMachinesInit(win) {
	var w = displayWind(win);
	if (!w.length) { return; }
	var st = displayView(w);
	if (!st) { return; }
	st.remote = null;
	displayMachines = {};
	var select = displaySelect(w, '#display_machine_select');
	if (!select.length) { return; }
	// A rebind (a restored window, or the opener and the restore both firing)
	// must not stack a second set of remote options. The local rows (Me and the
	// device classes) are the template's; only the marked remote rows go.
	select.find('option[data-remote]').remove();
	select.off('change.display_machines').on('change.display_machines', function() {
		var self = displayWind(this);
		var s = displayView(self);
		if (!s) { return; }
		var key = $(this).val();
		var machine = displayMachines[key];
		if (!machine) {
			// A local device row in the same dropdown (Me, or a device class):
			// leave any remote behind and show that device's own cards.
			s.remote = null;
			displaySelect(self, '.display_device_bar').removeClass('display_remote');
			if (!key) { return; }
			displayDeviceSelect(self, key);
			if (key === displaySignatorial) { displayDeviceNote(self, displayT('Changes save for Me.')); }
			return;
		}
		s.remote = machine;
		displaySelect(self, '.display_device_bar').addClass('display_remote');
		displayDeviceNote(self, displayRemoteNote(s));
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
				$('<option>').val(key).attr('data-remote', '1').text(label).appendTo(select);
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

function displayDeviceNote(win, text) {
	displaySelect(win, '#display_device_note').text(text || '');
}

function displayRemoteNote(st) {
	if (!st || !st.remote) { return ''; }
	return displayT('Changing {0}; changes apply on its next load.',
		st.remote.name || st.remote.signatorial || st.remote.uuid || '');
}

// Send one page change to the chosen remote machine. Each setting is its own
// request, matching the transport's { machine, setting, value } contract. A
// missing route or ok:0 leaves the local controls untouched and says so.
function displayRemoteSave(win, settings, done) {
	var st = displayView(win);
	if (!st || !st.remote || !settings) { return; }
	var machine = st.remote.uuid || st.remote.signatorial || st.remote.name;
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
			displayDeviceNote(win, displayRemoteError(failure));
			if (typeof done === 'function') { done(null); }
			return;
		}
		displayDeviceNote(win, displayT('Saved on {0}; it applies on its next load.',
			st.remote.name || st.remote.signatorial || st.remote.uuid || ''));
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

function displayDeviceSelect(win, device) {
	var w = displayWind(win);
	if (!w.length) { return; }
	var st = displayView(w);
	if (!st || !device) { return; }
	// A tab is this device or its class: leaving any remote behind.
	if (st.remote) {
		st.remote = null;
		displaySelect(w, '#display_machine_select').val('');
		displaySelect(w, '.display_device_bar').removeClass('display_remote');
	}
	st.device = device;
	// The tab list is gone; the device dropdown is the one selector, so it
	// must show the device a tab pick (or the remote fallback) landed on.
	var select = displaySelect(w, '#display_machine_select');
	if (select.length && !select.find('option[value="' + device + '"]').length) {
		var me = displaySignatorial || '';
		var name = (device && device === me) ? displayT('Me') : device;
		$('<option>').val(device).text(name).appendTo(select);
	}
	select.val(device);
	displaySelect(w, '.display_device_tab').each(function() {
		$(this).toggleClass('selected', $(this).attr('data-device') === device);
	});
	displayDeviceApply(w, device);
}

// Paint one device's saved values into the three cards without saving or
// applying the zoom to this window: the tabs are a view, and moving one must
// not resize the desk.
function displayDeviceApply(win, device) {
	var w = displayWind(win);
	if (!w.length) { return; }
	var state = displaySettingsFor(device);
	// An unset value is Follow theme, the page's default tile.
	var value = state.wallpaper || 'theme';

	displaySelect(w, '.display_wallpaper_cell').each(function() {
		$(this).toggleClass('selected', ($(this).attr('data-value') || '') === value);
	});

	var opacity = (state.wallpaper_opacity != null && state.wallpaper_opacity !== '')
		? state.wallpaper_opacity : '';
	displaySelect(w, '#display_wallpaper_opacity').val(opacity === '' ? 1 : opacity);
	displayOpacityLabel(w);

	var timeout = (state.wallpaper_timeout != null && state.wallpaper_timeout !== '')
		? state.wallpaper_timeout : '300';
	displaySelect(w, '#display_wallpaper_timeout').val(timeout);

	displaySelect(w, '#display_screensaver_style').val(state.screensaver_style || 'cartoon');
	displaySelect(w, '#display_screensaver_timeout').val(state.screensaver_timeout || '');

	displaySelect(w, '#display_zoom').val(state.ui_zoom || 100);
	displaySelect(w, '#display_zoom_value').text(state.ui_zoom || 100);

	var name = displaySelect(w, '.display_device_tab[data-device="' + device + '"]').text() || device;
	displayDeviceNote(w, displayT('Changes save for {0}.', name));
}

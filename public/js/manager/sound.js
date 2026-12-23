/* [[js-split]]
   sound.js is part 1. The rest live in sound/ in name order:
     01_patchbay.js  - the house plan: node and route editor, the manage switch, save and load
     02_sections.js  - the section pills: one section at a time, remembered per browser
     03_apps.js      - the Apps pill: house channels, app levels and the live stream mixer
   /js/manager/bundle.js and the app chunk concatenate the index and these parts.
   [[/js-split]] */
// The Sound app: the machine's output and input devices, the default speaker
// and microphone, and the volume and mute of the default output. The server's
// device ids are the controllable devices; the browser's enumerateDevices()
// labels name the speaker and microphone this browser actually uses, which is
// the same source the keyboard's walkboy panel reads its A.V. list from.
//
// The taskbar widget is core (taskbar_sound.js); this file is the lazy chunk
// the window loads. The walkboy panel stays the media picker for now.
//
// One window per copy. A Sound desk may hold several Sound windows; each owns
// its view state (the chosen section, the Apps and Patchbay clocks, the render
// caches and the patchbay draft), keyed by the `.wind` id. The first window
// adopts the old module globals, so a single window behaves exactly as before.
// Shared truth stays shared: one machine reading (`soundStatusData`), one set
// of default devices, one engine selection (`soundAudio`) and the browser's
// device labels. Two windows render that truth; they do not own two outputs.
var soundWindows = {};
var soundWindowSeeded = false;
var soundWindowCurrent = '';
var soundStatusData = null;
var soundStatusWindow = '';
// The browser's device labels are one enumerateDevices() answer for the page.
var soundBrowserLabels = { output: '', input: '' };
// A wheel notch over a volume slider moves it a step, and a two-finger trackpad
// swipe sends the same wheel events. The readout moves at once; one write goes
// out after the scroll settles, through the change handler a drag already uses,
// so the server sees one write per gesture.
var soundWheelDelay = 150;

$(document).on('click', '#sound_toggle, .sound_toggle', function() {
	soundOpener(undefined, this);
});

// ---- resolving the `.wind` -------------------------------------------------
// An element, a jQuery object, a `window_<stamp>` id or a bare stamp all name
// the same window. The `.wind` id is unique for the page's life, so it is the
// key every per-window slot below uses.
function soundWind(el) {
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

function soundFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="sound"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="sound"]').last();
}

// A restore appends the window and then calls the opener; prefer a Sound window
// that has not been bound yet, then the one in front.
function soundResolveWindow(el) {
	var w = soundWind(el);
	if (w.length) { return w; }
	// No element: the window the last entry point resolved (a restore or a
	// press that just bound one) is the one to carry the call.
	if (el === undefined && soundWindowCurrent) {
		var current = document.getElementById(soundWindowCurrent);
		if (current) { return $(current); }
	}
	var unready = $('.wind[app="sound"]').filter(function() {
		return $(this).find('[id="sound"]').length && !$(this).data('sound_bound');
	});
	if (unready.length) { return unready.last(); }
	return soundFrontWindow();
}

function soundWindowId(el) {
	var w = soundResolveWindow(el);
	return w.length ? String(w.attr('id') || '') : '';
}

function soundNewPlan() {
	return { sources: [], buses: [], sinks: [], routes: [], master: [] };
}

// The slot for one window. The first window adopts the old globals (the live
// timer, render cache and draft); every later window starts fresh.
function soundWindowSlot(id) {
	id = String(id || '');
	if (!Object.prototype.hasOwnProperty.call(soundWindows, id)) {
		var first = !soundWindowSeeded;
		soundWindows[id] = {
			id: id,
			profiles: first ? null : null,
			timer: first ? (typeof soundTimer !== 'undefined' ? soundTimer : null) : null,
			appsTimer: first ? (typeof soundAppsTimer !== 'undefined' ? soundAppsTimer : null) : null,
			patchTimer: first ? (typeof soundPatchTimer !== 'undefined' ? soundPatchTimer : null) : null,
			patchShown: first ? (typeof soundPatchShownLevel !== 'undefined' ? soundPatchShownLevel : {}) : {},
			faderTimers: first ? (typeof soundPatchFaderTimers !== 'undefined' ? soundPatchFaderTimers : {}) : {},
			faderErrorShown: first ? (typeof soundPatchFaderErrorShown !== 'undefined' ? soundPatchFaderErrorShown : false) : false,
			plan: first ? (typeof soundPlan !== 'undefined' ? soundPlan : soundNewPlan()) : soundNewPlan()
		};
		soundWindowSeeded = true;
	}
	return soundWindows[id];
}

function soundWindowFor(el) {
	var id = soundWindowId(el);
	return id ? soundWindowSlot(id) : null;
}

// Scope a lookup to the window. The id is rewritten to an attribute selector so
// a second window carrying the same inner id is not confused with the first.
function soundPick(win, selector) {
	var w = (win && win.jquery) ? win : soundWind(win);
	if (!w.length) { return $(); }
	var scoped = String(selector || '').replace(/#([A-Za-z0-9_\-]+)/g, '[id="$1"]');
	return w.find(scoped);
}

function soundOpener(timestamp, el) {
	if (!timestamp) { timestamp = Date.now(); }
	$.ajax({
		url: '/manager/sound',
		type: 'GET',
		data: { timestamp: timestamp, user_agent: navigator.userAgent },
		success: function(response) {
			if (!response) { return; }
			var id = (typeof windowMaker === 'function') ? windowMaker(response.window || response) : '';
			var win = id ? $('#' + id) : soundResolveWindow();
			soundBind(win);
			if (typeof jawnosSoundTaskbarMusicMount === 'function') {
				jawnosSoundTaskbarMusicMount(soundPick(win, '#sound_remote_music'));
			}
			soundSectionRestore();
			if (typeof soundAppsPoll == 'function') { soundAppsPoll(); }
			soundPatchLoad(win);
			soundBrowserRefresh().then(function() { soundLoad(win); });
		}
	});
}

function soundNote(text, win) {
	soundPick(win, '#sound_note').text(text || '');
}

function soundSelected(kind) {
	if (!soundStatusData) { return null; }
	return kind == 'input' ? (soundStatusData.input || null) : (soundStatusData.output || null);
}

function soundRows(list, kind) {
	var box = $('<div class="sound_devices"></div>').attr('id', 'sound_' + kind + '_list');
	if (!list || !list.length) {
		var empty = $('<p class="sound_empty"></p>');
		empty.text(jawnosT(kind == 'input' ? 'sound_not_available' : 'sound_no_devices'));
		box.append(empty);
		return box;
	}
	$.each(list, function(i, device) {
		device = device || {};
		var row = $('<div class="sound_device"></div>');
		row.attr('data-kind', kind).attr('data-id', device.id || '');
		if (device.default) { row.attr('data-default', '1'); }
		row.append($('<span class="sound_device_name"></span>').text(device.name || device.id || ''));
		row.append($('<span class="sound_device_level"></span>').text((parseInt(device.volume, 10) || 0) + '%'));
		if (device.default) {
			row.append($('<span class="sound_badge"></span>').text(jawnosT('sound_default')));
		}
		else {
			var button = $('<button type="button" class="sound_default"></button>');
			button.attr('data-kind', kind).attr('data-id', device.id || '');
			button.text(jawnosT('sound_set_default'));
			row.append(button);
		}
		box.append(row);
	});
	return box;
}

function soundBrowserRefresh() {
	if (!navigator.mediaDevices || !navigator.mediaDevices.enumerateDevices) {
		soundBrowserLabels = { output: '', input: '' };
		return Promise.resolve();
	}
	return navigator.mediaDevices.enumerateDevices().then(function(list) {
		var first = function(kind) {
			for (var i = 0; i < list.length; i++) {
				if (list[i].kind == kind && list[i].label) { return list[i].label; }
			}
			return '';
		};
		soundBrowserLabels = { output: first('audiooutput'), input: first('audioinput') };
	}).catch(function() {
		soundBrowserLabels = { output: '', input: '' };
	});
}

// The browser's own inputs and outputs, the list the old Walkboy panel drew:
// what a recording or a call captures and plays through (jp.js reads these
// picks through jawnosDevicePickGet). A press toggles one device per kind.
function soundMediaRender(win) {
	var w = soundResolveWindow(win);
	var box = soundPick(w, '#sound_media_list');
	if (!box.length) { return; }
	if (!navigator.mediaDevices || !navigator.mediaDevices.enumerateDevices) {
		box.html('<p class="sound_empty">' + jawnosT('sound_not_available') + '</p>');
		return;
	}
	navigator.mediaDevices.enumerateDevices().then(function(list) {
		var icons = { audioinput: 'microphone', videoinput: 'camera back', audiooutput: 'speaker' };
		box.empty();
		var count = 0;
		$.each(list, function(i, device) {
			if (!device || !device.deviceId || device.deviceId == 'default') { return; }
			var kind = device.kind || '';
			if (!icons[kind]) { return; }
			var picked = jawnosDevicePickGet(kind, device.deviceId) == 'on' ? 'on' : 'off';
			var row = $('<div class="sound_device sound_media_row"></div>');
			row.append($('<img class="medium_thumb media_picker">').attr({
				device_id: device.deviceId, kind: kind, type: icons[kind], status: picked,
				src: '/images/decipherable/' + icons[kind] + '.png'
			}));
			row.append($('<span class="sound_device_name"></span>').text(device.label || (kind + ' ' + (i + 1))));
			box.append(row);
			count++;
		});
		if (!count) { box.html('<p class="sound_empty">' + jawnosT('sound_not_available') + '</p>'); }
	}).catch(function() {
		box.html('<p class="sound_empty">' + jawnosT('sound_not_available') + '</p>');
	});
}

function soundRender(status, win) {
	var w = soundResolveWindow(win);
	var st = soundWindowSlot(soundWindowId(w));
	// The reading is one machine's truth; the render target is this window.
	soundStatusData = status;
	soundStatusWindow = st ? st.id : '';
	var output = (status && status.output) || null;
	var input = (status && status.input) || null;
	var input_supported = !!(status && status.input_supported);

	soundPick(w, '#sound_output_list').replaceWith(soundRows((status && status.outputs) || [], 'output'));
	soundPick(w, '#sound_input_list').replaceWith(soundRows((status && status.inputs) || [], 'input'));

	soundPick(w, '#sound_browser_output').text(soundBrowserLabels.output || '—');
	soundPick(w, '#sound_browser_input').text(soundBrowserLabels.input || '—');

	if (!status || !status.ok) {
		soundNote(jawnosT('sound_not_available'), w);
	}
	else if (!output) {
		soundNote(jawnosT('sound_no_devices'), w);
	}
	else {
		soundNote('', w);
	}

	var out_volume = output ? Math.max(0, Math.min(100, parseInt(output.volume, 10) || 0)) : 0;
	var out_slider = soundPick(w, '#sound_output_volume');
	if (!out_slider.is('[data-sound-wheel-pending]')) {
		out_slider.val(out_volume);
		soundPick(w, '#sound_output_volume_value').text(out_volume + '%');
	}
	out_slider.prop('disabled', !output);
	var out_mute = soundPick(w, '#sound_output_mute');
	var can_mute = !!(output && status.output_mute);
	out_mute.prop('disabled', !can_mute);
	out_mute.text(output && output.muted ? jawnosT('sound_muted') : jawnosT('sound_mute'));

	var in_volume = input ? Math.max(0, Math.min(100, parseInt(input.volume, 10) || 0)) : 0;
	var in_ok = !!(input && input_supported);
	var in_slider = soundPick(w, '#sound_input_volume');
	if (!in_slider.is('[data-sound-wheel-pending]')) {
		in_slider.val(in_volume);
		soundPick(w, '#sound_input_volume_value').text(in_volume + '%');
	}
	in_slider.prop('disabled', !in_ok);
	var in_mute = soundPick(w, '#sound_input_mute');
	in_mute.prop('disabled', !in_ok || !(status && status.input_mute));
	in_mute.text(input && input.muted ? jawnosT('sound_muted') : jawnosT('sound_mute'));
	soundPick(w, 'section[data-kind="input"]').attr('data-unsupported', input_supported ? '0' : '1');
	soundLevelRender(status, w);
	var profile_signature = JSON.stringify((status && status.profiles) || []);
	if (st && profile_signature !== st.profiles) {
		st.profiles = profile_signature;
		soundProfilesRender(status, w);
	}
	soundWakeRender(status && status.wake, w);
}

// ---- the wake listener ----------------------------------------------------
// The listener is the desktop process, not this page. The window shows the
// same settings and state the taskbar reads, and the two buttons are the same
// start/stop and four-second mic test the CLI has.
function soundWakeRender(wake, win) {
	var w = soundResolveWindow(win);
	if (!w.length) { return; }
	wake = wake || {};
	var mode = wake.enabled ? (wake.mode || 'hey_jawn') : 'off';
	var mode_select = soundPick(w, '#sound_wake_mode');
	if (mode_select.length && !mode_select.is(':focus')) { mode_select.val(mode); }
	var input_select = soundPick(w, '#sound_wake_input');
	if (input_select.length && !input_select.is(':focus')) {
		input_select.val(wake.input_setting || '');
	}
	var pref_select = soundPick(w, '#sound_wake_preference');
	if (pref_select.length && !pref_select.is(':focus')) {
		pref_select.val(wake.preference || 'auto');
	}
	soundPick(w, '#sound_wake_duck').prop('checked', !!wake.duck);
	soundPick(w, '#sound_wake_filter_machine').prop('checked', wake.filter_machine === undefined ? true : !!wake.filter_machine);
	soundPick(w, '#sound_wake_only_me').prop('checked', !!wake.only_me);
	var toggle = soundPick(w, '#sound_wake_toggle');
	toggle.text(wake.listening ? jawnosT('Stop listening') : jawnosT('Start listening'));
	toggle.prop('disabled', !wake.built && !wake.listening);
	var state = [];
	if (!wake.built) { state.push(jawnosT('The wake-word gate is not built.') + ' jawnosctl voice build'); }
	else if (wake.error) { state.push(wake.error); }
	else if (wake.listening) { state.push(jawnosT('Listening')); }
	else if (wake.enabled) { state.push(jawnosT('Starting…')); }
	else { state.push(jawnosT('Off')); }
	if (wake.input_label) { state.push(jawnosT('Microphone') + ': ' + wake.input_label); }
	if (wake.engine && wake.engine.ok) {
		state.push(jawnosT('Engine') + ': ' + (wake.engine.patching
			? (wake.engine.input || jawnosT('patched'))
			: jawnosT('no patch')));
	}
	soundPick(w, '#sound_wake_state').text(state.join(' · '));
	var last = [];
	if (wake.last_heard) { last.push(jawnosT('Heard') + ': ' + wake.last_heard); }
	if (wake.last_reply) { last.push(jawnosT('Guide') + ': ' + wake.last_reply); }
	soundPick(w, '#sound_wake_last').text(last.join('\n'));
}

function soundWakePost(data, win, done) {
	var w = soundResolveWindow(win);
	$.ajax({
		url: '/manager/sound/wake',
		type: 'POST',
		data: data,
		success: function(answer) {
			answer = answer || {};
			if (answer.wake) {
				if (soundStatusData) { soundStatusData.wake = answer.wake; }
				soundWakeRender(answer.wake, w);
			}
			if (!answer.ok && answer.error) { soundNote(answer.error, w); }
			else if (answer.peak !== undefined && answer.peak !== null) {
				soundNote(jawnosT('Peak') + ': ' + answer.peak + '/255 · ' + jawnosT('Wakes') + ': ' + (answer.wakes || 0), w);
			}
			else if (answer.error) { soundNote(answer.error, w); }
			if (done) { done(answer); }
		},
		error: function() {
			soundNote(jawnosT('The wake listener did not answer.'), w);
			if (done) { done({ ok: 0 }); }
		}
	});
}

function soundWakeApply(win) {
	var w = soundResolveWindow(win);
	soundWakePost({
		action: 'save',
		mode: soundPick(w, '#sound_wake_mode').val() || 'off',
		input: soundPick(w, '#sound_wake_input').val() || '',
		preference: soundPick(w, '#sound_wake_preference').val() || 'auto',
		duck: soundPick(w, '#sound_wake_duck').is(':checked') ? 1 : 0,
		filter_machine: soundPick(w, '#sound_wake_filter_machine').is(':checked') ? 1 : 0,
		only_me: soundPick(w, '#sound_wake_only_me').is(':checked') ? 1 : 0
	}, w);
}

function soundWakeToggle(win) {
	var w = soundResolveWindow(win);
	var wake = (soundStatusData && soundStatusData.wake) || {};
	if (wake.listening || wake.enabled) {
		soundWakePost({ action: 'disable' }, w);
		return;
	}
	var mode = soundPick(w, '#sound_wake_mode').val() || 'off';
	if (mode == 'off') {
		soundNote(jawnosT('Choose a wake word first.'), w);
		return;
	}
	soundWakePost({ action: 'enable', mode: mode, input: soundPick(w, '#sound_wake_input').val() || '', preference: soundPick(w, '#sound_wake_preference').val() || 'auto' }, w);
}

function soundWakeTest(win) {
	var w = soundResolveWindow(win);
	var button = soundPick(w, '#sound_wake_test');
	button.prop('disabled', true).text(jawnosT('Testing…'));
	soundWakePost({ action: 'test' }, w, function() {
		button.prop('disabled', false).text(jawnosT('Test the microphone'));
	});
}

// The house level and the per-app profiles. The labels are the same core
// labels the dropdowns use, so a translated interface names all four.
function jawnosSoundLevelLabel(level) {
	var keys = { passive: 'sound_passive', sound: 'sound', quiet: 'sound_quiet', mute: 'sound_mute', silence: 'sound_silence' };
	return jawnosT(keys[level] || 'sound');
}

// The level control shows where the house actually is, not only the setting it
// would write: an app's profile can hold the house at Silence while the base is
// Sound, and a dropdown reading "Sound" then would hide the reason the machine
// is quiet. The base and the app holding the level are named beside it.
function soundLevelRender(status, win) {
	var w = soundResolveWindow(win);
	var level = (status && status.level) || 'sound';
	var house = (status && status.house_level) || level;
	var override = (status && status.override) || null;
	var select = soundPick(w, '#sound_level');
	if (select.length && !select.is(':focus')) { select.val(house); }
	soundPick(w, '#sound_house_level').text(jawnosSoundLevelLabel(house));
	var by = soundPick(w, '#sound_level_override');
	if (by.length) {
		by.toggle(!!override);
		soundPick(w, '#sound_level_override_app').text(override && override.app ? override.app : '');
	}
	var base = soundPick(w, '#sound_level_base');
	if (base.length) {
		base.toggle(level !== house);
		soundPick(w, '#sound_house_setting').text(jawnosSoundLevelLabel(level));
	}
}

function soundProfilesRender(status, win) {
	var box = soundPick(win, '#sound_profiles_list');
	if (!box.length) { return; }
	box.empty();
	$.each((status && status.profiles) || [], function(i, profile) {
		profile = profile || {};
		var row = $('<div class="sound_profile_row"></div>').attr('data-app', profile.app || '');
		row.append($('<span class="sound_profile_app"></span>').text(profile.app || ''));
		if (profile.running) {
			row.append($('<span class="sound_badge"></span>').text(jawnosT('sound_running')));
		}
		var select = $('<select class="sound_profile_level"></select>');
		$.each(['passive', 'sound', 'quiet', 'mute', 'silence'], function(j, level) {
			select.append($('<option></option>').attr('value', level).text(jawnosSoundLevelLabel(level)));
		});
		select.val(profile.level || 'passive');
		row.append(select);
		box.append(row);
	});
}

function soundLoad(win) {
	var w = soundResolveWindow(win);
	if (!w.length) { return; }
	$.ajax({
		url: '/manager/sound_status',
		type: 'GET',
		cache: false,
		success: function(status) { soundRender(status, w); },
		error: function() { soundNote(jawnosT('sound_not_available'), w); }
	});
}

function soundWheelClamp(value) {
	var level = parseInt(value, 10);
	if (isNaN(level)) { level = 0; }
	return Math.max(0, Math.min(100, level));
}

// Called for a wheel over any volume slider in the window: the gesture moves
// that slider and the section does not scroll under it. A disabled control, a
// held modifier (a trackpad pinch is a wheel with ctrl) or a zero delta keeps
// the event, so everything but a real scroll over a live slider still scrolls.
function soundWheelEvent(e, input) {
	if (!input || !input.length || input.is(':disabled')) { return; }
	var original = e.originalEvent || e;
	if (original.ctrlKey) { return; }
	var delta = (original.deltaY !== undefined) ? original.deltaY : e.deltaY;
	delta = parseFloat(delta) || 0;
	// Firefox reports lines, not pixels: three lines is about one notch.
	if (original.deltaMode === 1) { delta *= 33; }
	else if (original.deltaMode === 2) { delta *= 100; }
	if (!delta) { return; }
	soundWheelAdjust(input, delta);
	if (e.preventDefault) { e.preventDefault(); }
}

// One notch is a slider's own step: a point for a 0..100 volume, one level stop
// for a step-25 slider. The accumulator carries the fractions between events, so
// a mouse wheel moves a point a notch and a trackpad moves smoothly instead of
// jumping a point per pixel.
function soundWheelAdjust(input, delta) {
	var step = parseInt(input.attr('step'), 10) || 1;
	var points = (input.data('sound_wheel_points') || 0) + (-delta / 100) * step;
	var whole = points > 0 ? Math.floor(points) : Math.ceil(points);
	input.data('sound_wheel_points', points - whole);
	if (!whole) { return; }
	var base = input.data('sound_wheel_volume');
	if (base === undefined || base === null) { base = soundWheelClamp(input.val()); }
	var volume = soundWheelClamp(base + whole);
	// At an end of the range the gesture is still the slider's, but there is
	// nothing to write.
	if (volume === base) { return; }
	input.data('sound_wheel_volume', volume);
	// The poll and the renderer leave a slider marked this way alone, so a
	// reading cannot undo the wheel before it is written.
	input.val(volume).attr('data-sound-wheel-pending', '1');
	input.trigger('input');
	if (input.data('sound_wheel_timer')) { clearTimeout(input.data('sound_wheel_timer')); }
	input.data('sound_wheel_timer', setTimeout(function() {
		input.removeData('sound_wheel_timer').removeData('sound_wheel_volume').removeData('sound_wheel_points');
		input.removeAttr('data-sound-wheel-pending');
		input.trigger('change');
	}, soundWheelDelay));
}

function soundSetVolume(kind, volume, win) {
	var w = soundResolveWindow(win);
	var device = soundSelected(kind);
	if (!device) { return; }
	$.ajax({
		url: '/manager/sound/volume',
		type: 'POST',
		data: { kind: kind, id: device.id, volume: volume },
		success: function(status) { soundRender(status, w); }
	});
}

function soundToggleMute(kind, win) {
	var w = soundResolveWindow(win);
	var device = soundSelected(kind);
	if (!device) { return; }
	$.ajax({
		url: '/manager/sound/mute',
		type: 'POST',
		data: { kind: kind, id: device.id, mute: device.muted ? 0 : 1 },
		success: function(status) { soundRender(status, w); }
	});
}

function soundSetDefault(kind, id, win) {
	var w = soundResolveWindow(win);
	$.ajax({
		url: '/manager/sound/default',
		type: 'POST',
		data: { kind: kind, id: id },
		success: function(status) { soundRender(status, w); }
	});
}

function soundSetLevel(level, win) {
	var w = soundResolveWindow(win);
	$.ajax({
		url: '/manager/sound/level',
		type: 'POST',
		data: { level: level },
		success: function(status) { soundRender(status, w); }
	});
}

function soundSetProfile(app, level, win) {
	if (!app) { return; }
	var w = soundResolveWindow(win);
	$.ajax({
		url: '/manager/sound/profile',
		type: 'POST',
		data: { app: app, level: level },
		success: function(status) { soundRender(status, w); }
	});
}

function soundBind(win) {
	var window_box = soundResolveWindow(win);
	if (!window_box.length || window_box.data('sound_bound')) { return; }
	window_box.data('sound_bound', 1);
	soundWindowCurrent = String(window_box.attr('id') || '');
	var slot = soundWindowFor(window_box);
	window_box.on('click', '.sound_section_pill', function() {
		soundSectionShow($(this).attr('data-section'), true, window_box);
	});
	window_box.on('input', '#sound_output_volume', function() {
		soundPick(window_box, '#sound_output_volume_value').text($(this).val() + '%');
	});
	window_box.on('change', '#sound_output_volume', function() {
		soundSetVolume('output', $(this).val(), window_box);
	});
	window_box.on('input', '#sound_input_volume', function() {
		soundPick(window_box, '#sound_input_volume_value').text($(this).val() + '%');
	});
	window_box.on('change', '#sound_input_volume', function() {
		soundSetVolume('input', $(this).val(), window_box);
	});
	// IO's two sliders and every Apps row carry .sound_slider (the builder adds it),
	// so one wheel handler serves them all and row rebuilds keep it. A plain class
	// keeps the delegated match out of Sizzle's attribute-selector path on every
	// wheel notch.
	window_box.on('wheel', '.sound_slider', function(e) {
		soundWheelEvent(e, $(this));
	});
	window_box.on('click', '#sound_output_mute', function() {
		soundToggleMute('output', window_box);
	});
	window_box.on('click', '#sound_input_mute', function() {
		soundToggleMute('input', window_box);
	});
	window_box.on('click', '.sound_default', function() {
		soundSetDefault($(this).attr('data-kind'), $(this).attr('data-id'), window_box);
	});
	window_box.on('change', '#sound_level', function() {
		soundSetLevel($(this).val(), window_box);
	});
	window_box.on('change', '#sound_profiles_list .sound_profile_level', function() {
		var row = $(this).closest('.sound_profile_row');
		soundSetProfile(row.attr('data-app'), $(this).val(), window_box);
	});
	window_box.on('click', '#sound_profile_add', function() {
		var app = (soundPick(window_box, '#sound_profile_app').val() || '').replace(/^\s+|\s+$/g, '');
		if (!app) { return; }
		soundSetProfile(app, soundPick(window_box, '#sound_profile_new_level').val(), window_box);
		soundPick(window_box, '#sound_profile_app').val('');
	});
	window_box.on('change', '#sound_manage', function() {
		soundPatchManage(this.checked, window_box);
	});
	window_box.on('click', '#sound_wake_apply', function() {
		soundWakeApply(window_box);
	});
	window_box.on('change', '#sound_wake_only_me', function() {
		soundWakePost({ action: 'save', only_me: $(this).is(':checked') ? 1 : 0 }, window_box);
	});
	window_box.on('click', '#sound_wake_toggle', function() {
		soundWakeToggle(window_box);
	});
	window_box.on('click', '#sound_wake_test', function() {
		soundWakeTest(window_box);
	});
	window_box.on('click', '#sound_engine_device_apply', function() {
		soundPatchDeviceApply(window_box);
	});
	window_box.on('click', '#sound_patch_save', function() {
		soundPatchSave(window_box);
	});
	window_box.on('click', '#sound_source_add', function() {
		var id = (soundPick(window_box, '#sound_source_id').val() || '').replace(/^\s+|\s+$/g, '');
		var channel = parseInt(soundPick(window_box, '#sound_source_channel').val(), 10);
		var machine = (soundPick(window_box, '#sound_source_machine').val() || '').replace(/^\s+|\s+$/g, '');
		soundPatchAddNode('sources', id, {
			id: id, label: id, kind: soundPick(window_box, '#sound_source_kind').val() || 'input',
			channel: isNaN(channel) || channel < 0 ? 0 : channel,
			machine: machine,
			rate: 48000, channels: 1, latency_ms: 0
		}, window_box);
		soundPick(window_box, '#sound_source_id').val('');
	});
	window_box.on('click', '#sound_sink_add', function() {
		var id = (soundPick(window_box, '#sound_sink_id').val() || '').replace(/^\s+|\s+$/g, '');
		var channel = parseInt(soundPick(window_box, '#sound_sink_channel').val(), 10);
		var machine = (soundPick(window_box, '#sound_sink_machine').val() || '').replace(/^\s+|\s+$/g, '');
		soundPatchAddNode('sinks', id, {
			id: id, label: id, kind: soundPick(window_box, '#sound_sink_kind').val() || 'interface',
			channel: isNaN(channel) || channel < 0 ? 0 : channel,
			machine: machine,
			rate: 48000, channels: 2, latency_ms: 0
		}, window_box);
		soundPick(window_box, '#sound_sink_id').val('');
	});
	window_box.on('click', '#sound_bus_add', function() {
		var id = (soundPick(window_box, '#sound_bus_id').val() || '').replace(/^\s+|\s+$/g, '');
		soundPatchAddNode('buses', id, { id: id, label: id }, window_box);
		soundPick(window_box, '#sound_bus_id').val('');
	});
	window_box.on('click', '#sound_route_add', function() {
		var from = soundPick(window_box, '#sound_route_from').val();
		var to = soundPick(window_box, '#sound_route_to').val();
		soundPatchRouteAdd(from, to, window_box);
	});
	if (slot && slot.timer) { clearInterval(slot.timer); }
	if (slot) {
		slot.timer = setInterval(function() {
			if (!$.contains(document.documentElement, window_box[0]) || !window_box.is(':visible')) {
				clearInterval(slot.timer);
				slot.timer = null;
				return;
			}
			soundLoad(window_box);
		}, 20000);
	}
}

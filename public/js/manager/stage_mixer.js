// Stage's Mixer pill: a rack of channel strips over the house's sound streams
// and the saved patch. The strip is the Studio console's channel: the same
// knob artwork, the same vertical console fader with its scale and LED meter,
// and an M under it. It reads the Sound apps and the audio plan and writes each
// change back through /manager/sound/app or /manager/sound/param. The patch
// strips' LEDs are live: while the pill is open the engine's own per-source
// and per-route peaks (reported in its status `levels`) light them, with the
// fall smoothing HTML meters use. The house-channel, app and stream strips
// have no signal the server reports, so their LEDs keep showing the level the
// fader sets. The toolbar also runs a scene: a scene's mixer steps move these
// very faders, and the rack reloads to show where they landed.

var stageMixerReading = null;
var stageMixerPlan = null;
var stageMixerNotes = '';
var stageMixerSourceMute = {};
var stageMixerKnobDrag = null;
var stageMixerKnobReadout = null;
var stageMixerLevelsTimer = null;
// The fraction each patch strip's meter is showing, so a poll that reports
// silence lets the LEDs fall instead of snapping off between blocks.
var stageMixerShownLevel = {};

// The Studio strip's fader is a percentage of its height; the scale is printed
// beside it. A strip that sets a percentage prints its percentage, a patch gain
// prints the gain, so the numbers are the strip's own, not a guessed dB.
var stageMixerPercentScale = [[0, '100'], [25, '75'], [50, '50'], [75, '25'], [100, '0']];
var stageMixerUnitScale = [[0, '1'], [25, '.75'], [50, '.5'], [75, '.25'], [100, '0']];
var stageMixerGainScale = [[0, '4'], [25, '3'], [50, '2'], [75, '1'], [100, '0']];
var stageMixerLedCount = 10;

function stageMixerT(text) {
	if (typeof stageT === 'function') { return stageT(text); }
	if (typeof jawnosT === 'function') { return jawnosT(text); }
	return text;
}

function stageMixerContainer() {
	var own = $('#stage_mixer');
	if (own.length) { return own.first(); }
	var scope = (typeof stageScope === 'function') ? stageScope() : $('#stage').first();
	return scope.find('#stage_mixer').first();
}

function stageMixerNumber(value, fallback) {
	var number = Number(value);
	return isFinite(number) ? number : fallback;
}

function stageMixerPercent(value, low, high) {
	var number = stageMixerNumber(value, low);
	var span = high - low;
	if (!span) { return 0; }
	return Math.max(0, Math.min(100, ((number - low) / span) * 100));
}

function stageMixerFraction(value, low, high) {
	return stageMixerPercent(value, low, high) / 100;
}

function stageMixerLevelVolume(level) {
	switch (String(level || '')) {
		case 'passive': return 0;
		case 'sound': return 25;
		case 'quiet': return 50;
		case 'mute': return 75;
		case 'silence': return 100;
	}
	return 0;
}

// ------------------------------------------------------------------- loading

function stageMixerInit() {
	var container = stageMixerContainer();
	if (!container.length) { return; }
	if (container.data('stageMixerReady')) { return; }
	container.data('stageMixerReady', true);
	container.addClass('stage_mixer');
	container.empty();
	container.append($('<div>', { 'class': 'stage_mixer_note', text: stageMixerT('Reading the mixer...') }));
	stageMixerLoad();
	stageMixerLevelsStart();
}

// The live levels clock. It belongs to the Mixer pill: the interval is started
// once, at init, and each tick first checks the pill is the one on screen, so
// a hidden mixer costs no requests. A tick only lights LEDs; it never
// re-renders the rack, so a fader under the hand is never stolen.
function stageMixerLevelsStart() {
	if (stageMixerLevelsTimer) { return; }
	stageMixerLevelsTimer = setInterval(function () {
		var container = stageMixerContainer();
		if (!container.length) {
			clearInterval(stageMixerLevelsTimer);
			stageMixerLevelsTimer = null;
			return;
		}
		var pane = container.closest('.stage_pane');
		if (pane.length && !pane.hasClass('is-active')) { return; }
		$.ajax({ url: '/manager/sound/plan', type: 'GET', dataType: 'json', cache: false })
			.done(function (response) {
				var levels = response && response.engine && response.engine.levels;
				if (levels) { stageMixerApplyLevels(levels); }
			});
	}, 800);
}

function stageMixerShowLevel(strip, fraction) {
	var key = (strip.attr('data-kind') || '') + ':' + (strip.attr('data-index') || '');
	var shown = Math.max(0, Math.min(1, stageMixerNumber(fraction, 0)));
	var previous = stageMixerShownLevel[key] || 0;
	shown = Math.max(shown, previous * 0.75);
	stageMixerShownLevel[key] = shown;
	var lit = Math.round(shown * stageMixerLedCount);
	strip.find('.stage_mixer_meter .studio_strip_led').each(function () {
		$(this).toggleClass('lit', Number($(this).attr('data-led')) < lit);
	});
}

// The engine's peaks, by plan order: sources[kind=patch_source][index] and
// routes[kind=route][index]. A strip the plan no longer has decays to silence.
function stageMixerApplyLevels(levels) {
	stageMixerContainer()
		.find('.stage_mixer_strip[data-kind="patch_source"], .stage_mixer_strip[data-kind="route"]')
		.each(function () {
			var strip = $(this);
			var index = Number(strip.attr('data-index'));
			var list = strip.attr('data-kind') === 'patch_source'
				? (levels.sources || []) : (levels.routes || []);
			stageMixerShowLevel(strip,
				(index >= 0 && index < list.length) ? list[index] : 0);
		});
}

function stageMixerLoad() {
	var container = stageMixerContainer();
	if (!container.length) { return; }
	stageMixerNotes = '';
	var pending = 2;
	function finish() {
		pending--;
		if (pending <= 0) { stageMixerRender(); }
	}
	$.ajax({ url: '/manager/sound/apps', type: 'GET', dataType: 'json' })
		.done(function (response) {
			if (!response || !response.ok) {
				stageMixerReading = null;
				stageMixerNotes = (response && response.error)
					|| stageMixerT('The sound streams could not be read.');
			}
			else {
				stageMixerReading = response;
			}
		})
		.fail(function () {
			stageMixerReading = null;
			stageMixerNotes = stageMixerT('The sound streams could not be read.');
		})
		.always(finish);

	$.ajax({ url: '/manager/sound/plan', type: 'GET', dataType: 'json' })
		.done(function (response) {
			stageMixerPlan = response || null;
			if (response && response.ok === 0 && response.error) {
				stageMixerNotes = response.error;
			}
			if (response && response.engine_available === 0) {
				stageMixerNotes = stageMixerT(
					'The audio engine is off on this machine, so the patch faders cannot be changed.');
			}
		})
		.fail(function () {
			stageMixerPlan = null;
			stageMixerNotes = stageMixerT('The house patch could not be read.');
		})
		.always(finish);
}

// ------------------------------------------------------------------ writing

function stageMixerWriteApp(kind, name, id, fields) {
	var data = $.extend({ kind: kind }, fields || {});
	if (name !== null && name !== undefined) { data.name = name; }
	if (id !== null && id !== undefined) { data.id = id; }
	stageMixerPost('/manager/sound/app', data);
}

function stageMixerWriteParam(params) {
	stageMixerPost('/manager/sound/param', params || {});
}

function stageMixerPost(url, data) {
	$.ajax({ url: url, type: 'POST', dataType: 'json', data: data })
		.done(function (response) {
			if (!response || !response.ok) {
				stageMixerNotice((response && response.error)
					|| stageMixerT('That change did not take.'));
				return;
			}
			stageMixerLoad();
		})
		.fail(function (xhr) {
			var message = '';
			if (xhr && xhr.responseJSON && xhr.responseJSON.error) {
				message = xhr.responseJSON.error;
			}
			stageMixerNotice(message || stageMixerT('That change did not take.'));
		});
}

function stageMixerNotice(text) {
	var note = stageMixerContainer().find('.stage_mixer_note').first();
	if (note.length) {
		note.addClass('is_error').text(text);
	}
	else {
		stageMixerNotes = text;
	}
}

// The scene picker's choices, from the page's own scene list. Called with the
// picker while the toolbar is built, and without one when the Scenes pill's
// list lands after the mixer was already drawn.
function stageMixerSceneOptions(picker) {
	var select = picker && picker.length ? picker
		: stageMixerContainer().find('.stage_mixer_scene').first();
	if (!select || !select.length) { return; }
	var chosen = select.val() || '';
	var scenes = (typeof stageScenes !== 'undefined' && stageScenes) || [];
	select.empty();
	if (!scenes.length) {
		select.append($('<option>', { value: '', text: stageMixerT('No scenes yet') }));
		return;
	}
	select.append($('<option>', { value: '', text: stageMixerT('Choose a scene') }));
	scenes.forEach(function (scene) {
		if (!scene || !scene.name) { return; }
		var label = String(scene.name).replace(/_/g, ' ');
		if (scene.room) { label += ' (' + scene.room + ')'; }
		select.append($('<option>', { value: scene.name, text: label }));
	});
	if (chosen) { select.val(chosen); }
	// Keep the Run and Capture buttons' state honest when the list lands.
	var buttons = select.closest('.stage_mixer_toolbar')
		.find('.stage_mixer_run, .stage_mixer_capture');
	if (buttons.length) { buttons.prop('disabled', !select.val()); }
}

// One sentence for a run answered here: what the steps did, with a named
// failure or skip spelled out rather than folded into a count.
function stageMixerRunSpeech(response, name) {
	var label = String(name || '').replace(/_/g, ' ');
	if (!response || response.ok === null || response.ok === undefined) {
		return stageMixerT('That change did not take.');
	}
	if (response.error) { return response.error; }
	var steps = response.steps || [];
	var applied = 0, skipped = 0, failed = 0, detail = '';
	steps.forEach(function (step) {
		if (!step) { return; }
		if (step.ok === false || step.ok === 0) {
			failed++;
			if (!detail && step.error) { detail = step.error; }
		}
		else if (step.skipped) {
			skipped++;
			if (!detail && step.error) { detail = step.error; }
		}
		else if (step.applied) { applied++; }
	});
	var text = stageMixerT('Ran') + ' ' + label + ': '
		+ applied + ' ' + stageMixerT('applied') + ', '
		+ skipped + ' ' + stageMixerT('skipped') + ', '
		+ failed + ' ' + stageMixerT('failed') + '.';
	if (detail) { text += ' ' + detail; }
	return text;
}

// The mixer as it stands, spelled as mixer steps: every patch source's gain
// (and mute, when the engine reports one), every unmuted patch route's gain
// (and pan away from centre), each house channel's volume (and mute), and
// each app's level away from passive. Defaults that carry no information -
// a centred pan, an unmuted strip, a passive app - are left out, so running
// the scene sets exactly what was captured and nothing it did not mention. A
// muted route is skipped whole: its gain/pan cannot be set while it is muted,
// and it passes nothing either way.
function stageMixerCaptureSteps(reading, planStatus) {
	var steps = [];
	function num(value, fallback) {
		var number = Number(value);
		return isFinite(number) ? number : fallback;
	}
	if (planStatus && planStatus.plan) {
		var plan = planStatus.plan || {};
		var effects = (planStatus.engine && planStatus.engine.source_effects) || [];
		(plan.sources || []).forEach(function (source, index) {
			steps.push({
				type: 'mixer', target: 'patch_source', index: index,
				param: 'gain', value: num(source && source.gain, 1),
			});
			var fx = null;
			for (var e = 0; e < effects.length; e++) {
				if (effects[e] && source && effects[e].id === source.id) { fx = effects[e]; break; }
			}
			if (!fx && effects[index]) { fx = effects[index]; }
			if (fx && fx.mute) {
				steps.push({
					type: 'mixer', target: 'patch_source', index: index,
					param: 'mute', value: 1,
				});
			}
		});
		(plan.routes || []).forEach(function (route, index) {
			if (route && route.mute) { return; }
			var pan = num(route && route.pan, 0);
			steps.push({
				type: 'mixer', target: 'patch_route', index: index,
				param: 'gain', value: num(route && route.gain, 1),
			});
			if (pan !== 0) {
				steps.push({
					type: 'mixer', target: 'patch_route', index: index,
					param: 'pan', value: pan,
				});
			}
		});
	}
	if (reading) {
		var channels = reading.channels || {};
		Object.keys(channels).forEach(function (name) {
			var channel = channels[name];
			if (!channel) { return; }
			steps.push({
				type: 'mixer', target: 'channel', name: name,
				param: 'volume', value: num(channel.volume, 0),
			});
			if (channel.muted) {
				steps.push({
					type: 'mixer', target: 'channel', name: name,
					param: 'mute', value: 1,
				});
			}
		});
		(reading.apps || []).forEach(function (app) {
			if (!app || !app.name) { return; }
			var level = String(app.level || 'passive');
			if (level === 'passive') { return; }
			steps.push({
				type: 'mixer', target: 'app', name: app.name,
				param: 'level', value: level,
			});
		});
	}
	return steps;
}

// Capture the rack into the picked scene: its old mixer steps are replaced by
// the snapshot (its other steps keep their places) and the scene is saved
// whole through the scene route, version and all. The scene list reloads so
// the Scenes pill and this picker agree afterwards.
function stageMixerCapture(sceneName) {
	var scene = (typeof stageFindScene === 'function') ? stageFindScene(sceneName) : null;
	if (!scene) {
		stageMixerNotice(stageMixerT('Choose a scene first.'));
		return;
	}
	var captured = stageMixerCaptureSteps(stageMixerReading, stageMixerPlan);
	if (!captured.length) {
		stageMixerNotice(stageMixerT('There is no mixer to capture yet.'));
		return;
	}
	var kept = (scene.steps || []).filter(function (step) {
		return !(step && step.type === 'mixer');
	});
	var payload = {
		name: scene.name,
		room: scene.room || '',
		kind: scene.kind || 'home',
		mode: scene.mode || 'movie',
		modes: scene.modes || [],
		params: scene.params || [],
		steps: kept.concat(captured),
	};
	if (scene.version !== undefined && scene.version !== null) {
		payload.version = scene.version;
	}
	$.ajax({
		url: '/manager/stage/scene', type: 'POST', dataType: 'json',
		data: { scene: JSON.stringify(payload) },
	}).done(function (response) {
		if (!response || !response.ok) {
			stageMixerNotice((response && response.error)
				|| stageMixerT('That change did not take.'));
			return;
		}
		stageMixerNotice(stageMixerT('Mixer captured into')
			+ ' ' + String(sceneName).replace(/_/g, ' ')
			+ ' (' + captured.length + ').');
		if (typeof stageLoad === 'function') { stageLoad(); }
	}).fail(function () {
		stageMixerNotice(stageMixerT('That change did not take.'));
	});
}

// ----------------------------------------------------------------- rendering

function stageMixerRender() {
	var container = stageMixerContainer();
	if (!container.length) { return; }
	container.empty();
	container.addClass('stage_mixer');

	var toolbar = $('<div>', { 'class': 'stage_mixer_toolbar' });
	var refresh = $('<button>', {
		type: 'button', 'class': 'stage_mixer_refresh', text: stageMixerT('Refresh'),
	});
	refresh.on('click', function () { stageMixerLoad(); });
	toolbar.append(refresh);

	// A scene runs from here too: its mixer steps move these faders, and the
	// rack reloads when the run answers so the new positions are the ones on
	// screen. The picker is filled from the same scene list the Scenes pill
	// reads, and refilled when that list lands (stageMixerSceneOptions).
	var picker = $('<select>', {
		'class': 'stage_mixer_scene',
		'aria-label': stageMixerT('Scene'),
	});
	var run = $('<button>', {
		type: 'button', 'class': 'stage_mixer_run', text: stageMixerT('Run scene'),
	});
	var capture = $('<button>', {
		type: 'button', 'class': 'stage_mixer_capture', text: stageMixerT('Capture mixer'),
	});
	stageMixerSceneOptions(picker);
	function syncSceneButtons() {
		var off = !picker.val();
		run.prop('disabled', off);
		capture.prop('disabled', off);
	}
	syncSceneButtons();
	picker.on('change', syncSceneButtons);
	capture.on('click', function () { stageMixerCapture(picker.val()); });
	run.on('click', function () {
		var name = picker.val();
		if (!name) {
			stageMixerNotice(stageMixerT('Choose a scene first.'));
			return;
		}
		var scene = (typeof stageFindScene === 'function') ? stageFindScene(name) : null;
		$.ajax({
			url: '/manager/stage/run', type: 'POST', dataType: 'json',
			data: { scene: name, room: scene ? (scene.room || '') : '' },
		}).done(function (response) {
			stageMixerNotice(stageMixerRunSpeech(response, name));
			stageMixerLoad();
		}).fail(function () {
			stageMixerNotice(stageMixerT('That change did not take.'));
		});
	});
	toolbar.append(picker).append(run).append(capture);
	container.append(toolbar);
	container.append($('<div>', { 'class': 'stage_mixer_note', text: stageMixerNotes || '' }));

	var rack = $('<div>', { 'class': 'stage_mixer_rack' });
	rack.css({
		display: 'flex', gap: '0.6rem', overflowX: 'auto',
		alignItems: 'flex-start', paddingBottom: '0.4rem',
	});

	var engineAvailable = !!(stageMixerPlan && stageMixerPlan.engine_available);
	var counter = { n: 0 };
	var groups = 0;

	if (stageMixerReading) {
		var channels = stageMixerChannelStrips(stageMixerReading, counter);
		if (channels.length) { rack.append(stageMixerGroup('House channels', channels)); groups++; }
		var apps = stageMixerAppStrips(stageMixerReading, counter);
		if (apps.length) { rack.append(stageMixerGroup('Apps', apps)); groups++; }
		var playback = stageMixerStreamStrips(stageMixerReading.playback, 'playback', counter);
		if (playback.length) { rack.append(stageMixerGroup('Playback', playback)); groups++; }
		var recording = stageMixerStreamStrips(stageMixerReading.recording, 'recording', counter);
		if (recording.length) { rack.append(stageMixerGroup('Recording', recording)); groups++; }
	}

	if (stageMixerPlan && stageMixerPlan.plan) {
		var plan = stageMixerPlan.plan || {};
		var sources = stageMixerSourceStrips(plan.sources || [], counter, engineAvailable);
		if (sources.length) { rack.append(stageMixerGroup('Patch sources', sources)); groups++; }
		var routes = stageMixerRouteStrips(plan.routes || [], counter, engineAvailable);
		if (routes.length) { rack.append(stageMixerGroup('Patch routes', routes)); groups++; }
	}

	if (!groups) {
		rack.append($('<div>', {
			'class': 'stage_mixer_empty',
			text: stageMixerT('No sound streams and no patch are running.'),
		}));
	}

	container.append(rack);
}

function stageMixerGroup(title, strips) {
	var group = $('<div>', { 'class': 'stage_mixer_group' });
	group.append($('<div>', { 'class': 'stage_mixer_group_title', text: stageMixerT(title) }));
	var row = $('<div>', { 'class': 'stage_mixer_strips' });
	row.css({ display: 'flex', gap: '0.4rem' });
	strips.forEach(function (strip) { row.append(strip); });
	group.append(row);
	return group;
}

// One strip, drawn as the Studio console's channel: a number and name at the
// head, a column of knobs and the vertical fader with its scale and LEDs in the
// body, and M/S at the foot. Knobs are optional: only a control the route can
// really set is drawn, so the strip never pretends to own a pan it cannot send.
function stageMixerStrip(config) {
	var strip = $('<div>', { 'class': 'stage_mixer_strip channel' });
	strip.attr('data-kind', config.kind || '');
	if (config.name !== undefined) { strip.attr('data-name', config.name); }
	if (config.id !== undefined) { strip.attr('data-id', config.id); }
	if (config.index !== undefined) { strip.attr('data-index', config.index); }

	strip.append($('<div>', { 'class': 'stage_mixer_number', text: String(config.number || '') }));
	strip.append($('<div>', { 'class': 'stage_mixer_name', text: config.label || '' }));
	if (config.subtitle) {
		strip.append($('<div>', { 'class': 'stage_mixer_subtitle', text: config.subtitle }));
	}

	var body = $('<div>', { 'class': 'studio_strip_body' });
	var knobs = stageMixerKnobs(config.knobs || []);
	if (knobs.length) {
		var knobCol = $('<div>', { 'class': 'studio_strip_knobs' });
		knobs.forEach(function (knob) { knobCol.append(knob); });
		body.append(knobCol);
	}
	body.append(stageMixerFaderColumn(config.fader, config.meter, config.meterTitle));
	strip.append(body);

	var buttons = $('<div>', { 'class': 'studio_strip_mute_solo' });
	if (config.mute) {
		var mute = $('<button>', {
			type: 'button', 'class': 'studio_strip_mute stage_mixer_mute', text: 'M',
		});
		mute.attr('aria-label', stageMixerT('Mute'));
		mute.attr('title', stageMixerT('Mute'));
		mute.attr('aria-pressed', config.mute.value ? 'true' : 'false');
		if (config.mute.disabled) { mute.prop('disabled', true); }
		mute.on('click', function () {
			if (config.mute.onToggle) { config.mute.onToggle(!config.mute.value); }
		});
		buttons.append(mute);
	}
	if (config.solo) {
		var solo = $('<button>', {
			type: 'button', 'class': 'studio_strip_solo stage_mixer_solo', text: 'S',
		});
		solo.attr('aria-label', stageMixerT('Solo'));
		solo.attr('title', stageMixerT('Solo'));
		solo.attr('aria-pressed', config.solo.value ? 'true' : 'false');
		if (config.solo.disabled) { solo.prop('disabled', true); }
		solo.on('click', function () {
			if (config.solo.onToggle) { config.solo.onToggle(!config.solo.value); }
		});
		buttons.append(solo);
	}
	if (buttons.children().length) { strip.append(buttons); }

	return strip;
}

// The fader half of a strip: a scale, a vertical range and the LED meter. The
// LEDs light to the level the fader sets until the live-levels clock replaces
// them, for the patch strips, with the peaks the engine reports.
function stageMixerFaderColumn(faderConfig, meterValue, meterTitle) {
	var control = $('<div>', { 'class': 'studio_strip_control' });
	var group = $('<div>', { 'class': 'studio_strip_fader_group' });
	var faderBox = $('<span>', { 'class': 'channel_fader' });

	var meter = $('<span>', {
		'class': 'studio_strip_meter stage_mixer_meter',
		'aria-hidden': 'true',
		title: meterTitle ? stageMixerT(meterTitle) : stageMixerT('Set level'),
	});
	for (var led = 0; led < stageMixerLedCount; led++) {
		meter.append($('<span>', {
			'class': 'studio_strip_led '
				+ (led < 5 ? 'led_green' : (led < 8 ? 'led_yellow' : 'led_red')),
			'data-led': String(led),
		}));
	}

	function light(percent) {
		var lit = Math.round(stageMixerNumber(percent, 0) / (100 / stageMixerLedCount));
		meter.find('.studio_strip_led').each(function () {
			$(this).toggleClass('lit', Number($(this).attr('data-led')) < lit);
		});
	}

	if (faderConfig) {
		var scale = $('<span>', { 'class': 'studio_strip_scale', 'aria-hidden': 'true' });
		var points = faderConfig.scale || stageMixerPercentScale;
		points.forEach(function (point) {
			scale.append($('<span>', { style: 'top:' + point[0] + '%', text: point[1] }));
		});

		var fader = $('<input>', {
			type: 'range',
			'class': 'channel_volume studio_strip_volume stage_mixer_fader',
		});
		fader.attr('min', faderConfig.min)
			.attr('max', faderConfig.max)
			.attr('step', faderConfig.step)
			.attr('aria-label', faderConfig.label || '');
		fader.val(faderConfig.value);
		if (faderConfig.disabled) { fader.prop('disabled', true); }
		fader.on('input', function () {
			light(stageMixerPercent(this.value, faderConfig.min, faderConfig.max));
		});
		fader.on('change', function () {
			light(stageMixerPercent(this.value, faderConfig.min, faderConfig.max));
			if (faderConfig.onCommit) { faderConfig.onCommit(parseFloat(this.value)); }
		});
		faderBox.append(scale).append(fader);
	}

	light(stageMixerNumber(meterValue,
		faderConfig ? stageMixerPercent(faderConfig.value, faderConfig.min, faderConfig.max) : 0));

	group.append(faderBox).append(meter);
	control.append(group);
	return control;
}

function stageMixerKnobs(list) {
	var out = [];
	list.forEach(function (knob) {
		var node = stageMixerKnob(knob);
		if (node) { out.push(node); }
	});
	return out;
}

// One knob, the Studio artwork over a hidden range. The picture turns as the
// value rises; a vertical drag, the wheel, the arrow keys and a double-click
// (back to the middle) all move the same hidden input, which posts on change.
function stageMixerKnob(knobConfig) {
	var wrap = $('<span>', { 'class': 'stage_mixer_knob' });
	var colour = knobConfig.colour || 'cyan';
	var label = knobConfig.label || knobConfig.control || '';
	var input = $('<input>', {
		type: 'range',
		'class': 'stage_mixer_knob_control '
			+ (knobConfig.control === 'pan' ? 'stage_mixer_pan' : ''),
	});
	input.attr('min', knobConfig.min)
		.attr('max', knobConfig.max)
		.attr('step', knobConfig.step)
		.attr('aria-label', label);
	input.val(knobConfig.value);
	if (knobConfig.disabled) { input.prop('disabled', true); }

	var image = $('<img>', {
		'class': 'knob stage_mixer_knob_img'
			+ (knobConfig.disabled ? ' is_disabled' : ''),
		src: '/images/studio/knob_' + colour + '.png',
		alt: label,
		title: label,
	});
	image.attr('role', 'slider');
	image.attr('aria-label', label);
	image.attr('tabindex', knobConfig.disabled ? '-1' : '0');
	if (knobConfig.disabled) { image.prop('disabled', true); }

	function paint() {
		var turn = 0.85 * 360 * stageMixerFraction(input.val(), knobConfig.min, knobConfig.max);
		image.css({ transform: 'rotate(' + (180 + turn) + 'deg)' });
		image.attr('aria-valuenow', String(input.val()));
		image.attr('aria-valuemin', String(knobConfig.min));
		image.attr('aria-valuemax', String(knobConfig.max));
		if (stageMixerKnobReadout) {
			stageMixerKnobReadout.text(String(input.val()));
		}
	}
	function setValue(value, commit) {
		var number = stageMixerNumber(value, knobConfig.value);
		number = Math.max(Number(knobConfig.min), Math.min(Number(knobConfig.max), number));
		input.val(number);
		input.trigger('input');
		paint();
		if (commit) { input.trigger('change'); }
	}
	input.on('input change', paint);
	input.on('change', function () {
		if (knobConfig.onCommit) { knobConfig.onCommit(parseFloat(this.value)); }
	});
	paint();

	if (!knobConfig.disabled) {
		image.on('pointerdown', function (event) {
			if (event.originalEvent && event.originalEvent.button) { return; }
			stageMixerKnobDrag = {
				input: input,
				y: event.originalEvent ? event.originalEvent.clientY : event.clientY,
				value: stageMixerNumber(input.val(), knobConfig.value),
			};
			if (!stageMixerKnobReadout) {
				stageMixerKnobReadout = $('<div class="stage_mixer_knob_readout" aria-hidden="true"></div>')
					.appendTo('body');
			}
			stageMixerKnobReadout.text(String(input.val())).show();
			event.preventDefault();
		});
		if (image[0] && image[0].addEventListener) {
			image[0].addEventListener('wheel', function (event) {
				var delta = event.deltaY;
				if (event.deltaMode === 1) { delta *= 16; }
				else if (event.deltaMode === 2) { delta *= 100; }
				var span = Number(knobConfig.max) - Number(knobConfig.min);
				setValue(stageMixerNumber(input.val(), 0) - (delta / 30 / 100) * span, true);
				event.preventDefault();
			}, { passive: false });
		}
		image.on('keydown', function (event) {
			var span = Number(knobConfig.max) - Number(knobConfig.min);
			var step = Number(knobConfig.step) || (span / 100);
			var key = event.key;
			if (key === 'ArrowUp' || key === 'ArrowRight') { setValue(Number(input.val()) + step, true); }
			else if (key === 'ArrowDown' || key === 'ArrowLeft') { setValue(Number(input.val()) - step, true); }
			else if (key === 'Home') { setValue(knobConfig.min, true); }
			else if (key === 'End') { setValue(knobConfig.max, true); }
			else { return; }
			event.preventDefault();
		});
		image.on('dblclick', function (event) {
			event.preventDefault();
			var fallback = knobConfig.control === 'pan'
				? 0 : (Number(knobConfig.min) + Number(knobConfig.max)) / 2;
			setValue(fallback, true);
		});
	}

	wrap.append(input).append(image);
	return wrap;
}

$(document).on('pointermove', function (event) {
	if (!stageMixerKnobDrag) { return; }
	var y = event.originalEvent ? event.originalEvent.clientY : event.clientY;
	if (y === undefined) { return; }
	var dy = stageMixerKnobDrag.y - y;
	if (!dy) { return; }
	stageMixerKnobDrag.y = y;
	var input = stageMixerKnobDrag.input;
	var span = Number(input.attr('max')) - Number(input.attr('min'));
	stageMixerKnobDrag.value = Math.max(Number(input.attr('min')),
		Math.min(Number(input.attr('max')), stageMixerKnobDrag.value + (dy * 0.7 / 100) * span));
	input.val(stageMixerKnobDrag.value);
	input.trigger('input');
});

$(document).on('pointerup pointercancel', function () {
	if (!stageMixerKnobDrag) { return; }
	stageMixerKnobDrag.input.trigger('change');
	stageMixerKnobDrag = null;
	if (stageMixerKnobReadout) { stageMixerKnobReadout.hide(); }
});

// --------------------------------------------------------------- strip data

function stageMixerChannelStrips(reading, counter) {
	var channels = (reading && reading.channels) || {};
	var names = ['music', 'phone', 'alarm'];
	Object.keys(channels).forEach(function (name) {
		if (names.indexOf(name) < 0) { names.push(name); }
	});
	var strips = [];
	names.forEach(function (name) {
		var channel = channels[name];
		if (!channel) { return; }
		var volume = stageMixerNumber(channel.volume, 0);
		strips.push(stageMixerStrip({
			kind: 'channel',
			name: name,
			label: name,
			number: ++counter.n,
			meter: volume,
			fader: {
				min: 0, max: 100, step: 1, value: volume,
				scale: stageMixerPercentScale, label: name,
				onCommit: function (value) {
					stageMixerWriteApp('channel', name, null, { volume: Math.round(value) });
				},
			},
			mute: {
				value: !!channel.muted,
				onToggle: function (muted) {
					stageMixerWriteApp('channel', name, null, { muted: muted ? 1 : 0 });
				},
			},
		}));
	});
	return strips;
}

function stageMixerAppStrips(reading, counter) {
	var apps = (reading && reading.apps) || [];
	var strips = [];
	apps.forEach(function (app) {
		var name = (app && app.name) || '';
		if (!name) { return; }
		var level = (app && app.level) || 'passive';
		var volume = stageMixerLevelVolume(level);
		strips.push(stageMixerStrip({
			kind: 'app',
			name: name,
			label: name,
			subtitle: level,
			number: ++counter.n,
			meter: volume,
			fader: {
				min: 0, max: 100, step: 25, value: volume,
				scale: stageMixerPercentScale, label: name,
				onCommit: function (value) {
					stageMixerWriteApp('app', name, null, { volume: Math.round(value) });
				},
			},
		}));
	});
	return strips;
}

function stageMixerStreamStrips(streams, kind, counter) {
	var strips = [];
	(streams || []).forEach(function (stream) {
		var id = (stream && stream.id !== undefined && stream.id !== null) ? stream.id : '';
		var label = (stream && (stream.app || stream.media))
			|| (stageMixerT('Stream') + ' ' + id);
		var volume = stageMixerNumber(stream && stream.volume, 0);
		strips.push(stageMixerStrip({
			kind: kind,
			id: id,
			label: label,
			subtitle: (stream && stream.media) || '',
			number: ++counter.n,
			meter: volume,
			fader: {
				min: 0, max: 100, step: 1, value: volume,
				scale: stageMixerPercentScale, label: label,
				onCommit: function (value) {
					stageMixerWriteApp(kind, null, id, { volume: Math.round(value) });
				},
			},
			mute: {
				value: !!(stream && stream.mute),
				onToggle: function (muted) {
					stageMixerWriteApp(kind, null, id, { muted: muted ? 1 : 0 });
				},
			},
		}));
	});
	return strips;
}

function stageMixerSourceStrips(sources, counter, engineAvailable) {
	var strips = [];
	sources.forEach(function (source, index) {
		var label = (source && (source.label || source.id))
			|| (stageMixerT('Source') + ' ' + index);
		var gain = stageMixerNumber(source && source.gain, 1);
		var key = 'patch_source:' + index;
		strips.push(stageMixerStrip({
			kind: 'patch_source',
			index: index,
			label: label,
			subtitle: (source && source.kind) || '',
			number: ++counter.n,
			meter: (gain / 4) * 100,
			meterTitle: stageMixerT('Live level from the audio engine'),
			fader: {
				min: 0, max: 4, step: 0.01, value: gain, disabled: !engineAvailable,
				scale: stageMixerGainScale, label: stageMixerT('Gain'),
				onCommit: function (value) {
					stageMixerWriteParam({
						target: 'patch_source', source: index, name: 'gain', value: value,
					});
				},
			},
			knobs: [{
				control: 'gain', colour: 'cyan', label: stageMixerT('Gain'),
				min: 0, max: 4, step: 0.01, value: gain, disabled: !engineAvailable,
				onCommit: function (value) {
					stageMixerWriteParam({
						target: 'patch_source', source: index, name: 'gain', value: value,
					});
				},
			}],
			mute: {
				value: !!stageMixerSourceMute[key],
				disabled: !engineAvailable,
				onToggle: function (muted) {
					stageMixerSourceMute[key] = !!muted;
					stageMixerWriteParam({
						target: 'patch_source', source: index, name: 'mute',
						value: muted ? 1 : 0,
					});
				},
			},
		}));
	});
	return strips;
}

function stageMixerRouteStrips(routes, counter, engineAvailable) {
	var strips = [];
	routes.forEach(function (route, index) {
		var from = (route && route.from) || '';
		var to = (route && route.to) || '';
		var gain = stageMixerNumber(route && route.gain, 1);
		var panValue = stageMixerNumber(route && route.pan, 0);
		strips.push(stageMixerStrip({
			kind: 'route',
			index: index,
			label: from + ' \u2192 ' + to,
			subtitle: (route && route.mute) ? stageMixerT('muted in the saved plan') : '',
			number: ++counter.n,
			meter: gain * 100,
			meterTitle: stageMixerT('Live level from the audio engine'),
			fader: {
				min: 0, max: 1, step: 0.01, value: gain, disabled: !engineAvailable,
				scale: stageMixerUnitScale, label: stageMixerT('Gain'),
				onCommit: function (value) {
					stageMixerWriteParam({ route: index, name: 'gain', value: value });
				},
			},
			knobs: [
				{
					control: 'gain', colour: 'cyan', label: stageMixerT('Gain'),
					min: 0, max: 1, step: 0.01, value: gain, disabled: !engineAvailable,
					onCommit: function (value) {
						stageMixerWriteParam({ route: index, name: 'gain', value: value });
					},
				},
				{
					control: 'pan', colour: 'blue', label: stageMixerT('Pan'),
					min: -1, max: 1, step: 0.01, value: panValue, disabled: !engineAvailable,
					onCommit: function (value) {
						stageMixerWriteParam({ route: index, name: 'pan', value: value });
					},
				},
			],
		}));
	});
	return strips;
}

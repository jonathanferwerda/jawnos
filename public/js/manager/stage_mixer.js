// Stage's Mixer pill: a first, honest rack of faders over the house's sound
// streams and the saved patch. It reads the Sound apps and the audio plan and
// writes each change back through /manager/sound/app or /manager/sound/param.
// It draws the level the fader sets, never a live meter it does not have.

var stageMixerReading = null;
var stageMixerPlan = null;
var stageMixerNotes = '';
var stageMixerSourceMute = {};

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

function stageMixerStrip(config) {
	var strip = $('<div>', { 'class': 'stage_mixer_strip' });
	strip.attr('data-kind', config.kind || '');
	if (config.name !== undefined) { strip.attr('data-name', config.name); }
	if (config.id !== undefined) { strip.attr('data-id', config.id); }
	if (config.index !== undefined) { strip.attr('data-index', config.index); }

	strip.append($('<div>', { 'class': 'stage_mixer_number', text: String(config.number || '') }));
	strip.append($('<div>', { 'class': 'stage_mixer_name', text: config.label || '' }));
	if (config.subtitle) {
		strip.append($('<div>', { 'class': 'stage_mixer_subtitle', text: config.subtitle }));
	}

	var meter = $('<div>', {
		'class': 'stage_mixer_meter',
		title: stageMixerT('Set level, not a live meter'),
	});
	var fill = $('<div>', { 'class': 'stage_mixer_meter_fill' });
	fill.css('width', stageMixerPercent(config.meter, 0, 100) + '%');
	meter.append(fill);
	strip.append(meter);

	if (config.fader) {
		var fader = $('<input>', { type: 'range', 'class': 'stage_mixer_fader' });
		fader.attr('min', config.fader.min)
			.attr('max', config.fader.max)
			.attr('step', config.fader.step)
			.attr('aria-label', config.label || '');
		fader.val(config.fader.value);
		if (config.fader.disabled) { fader.prop('disabled', true); }
		fader.on('input', function () {
			fill.css('width', stageMixerPercent(this.value, config.fader.min, config.fader.max) + '%');
		});
		fader.on('change', function () {
			if (config.fader.onCommit) { config.fader.onCommit(parseFloat(this.value)); }
		});
		strip.append(fader);
	}

	if (config.pan) {
		var pan = $('<input>', { type: 'range', 'class': 'stage_mixer_pan' });
		pan.attr('min', -1).attr('max', 1).attr('step', 0.01)
			.attr('aria-label', stageMixerT('Pan'));
		pan.val(config.pan.value);
		if (config.pan.disabled) { pan.prop('disabled', true); }
		pan.on('change', function () {
			if (config.pan.onCommit) { config.pan.onCommit(parseFloat(this.value)); }
		});
		strip.append(pan);
	}

	if (config.mute) {
		var mute = $('<button>', {
			type: 'button', 'class': 'stage_mixer_mute', text: stageMixerT('Mute'),
		});
		if (config.mute.value) { mute.addClass('is_muted'); }
		if (config.mute.disabled) { mute.prop('disabled', true); }
		mute.on('click', function () {
			if (config.mute.onToggle) { config.mute.onToggle(!config.mute.value); }
		});
		strip.append(mute);
	}

	return strip;
}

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
			fader: {
				min: 0, max: 4, step: 0.01, value: gain, disabled: !engineAvailable,
				onCommit: function (value) {
					stageMixerWriteParam({
						target: 'patch_source', source: index, name: 'gain', value: value,
					});
				},
			},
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
			fader: {
				min: 0, max: 1, step: 0.01, value: gain, disabled: !engineAvailable,
				onCommit: function (value) {
					stageMixerWriteParam({ route: index, name: 'gain', value: value });
				},
			},
			pan: {
				value: panValue,
				disabled: !engineAvailable,
				onCommit: function (value) {
					stageMixerWriteParam({ route: index, name: 'pan', value: value });
				},
			},
		}));
	});
	return strips;
}

// A part loaded alone by a focused harness has no studio.js window helpers.
// Fall back to the document so one window still works; in the bundle studio.js
// defines the window-scoped versions before any part runs.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

// ===========================================================================
// The drum machine
// ===========================================================================
//
// Eight voices over a chart of `lengthSteps` sixteenth notes. Every voice is
// synthesised: there are no samples and no files. The one-shots are rendered
// once into AudioBuffers with an OfflineAudioContext, so a step allocates only
// a source and its gain — never a buffer, an oscillator or a filter.
//
// A kit is the same eight rows heard through a different set of shapes: the
// acoustic specs are the base and a kit only overrides the voices it changes.
// Changing the kit clears the rendered buffers and builds the new set.
//
// A step is a velocity, not a flag: 0 is off and 1..100 is how hard the beat is
// struck. A plain click places one at 70, Shift-click places a full 100, and a
// right-click on a placed beat opens its velocity menu. The step's opacity
// follows the velocity through the --drums-velocity custom property.
//
// The chart follows the Studio transport: it starts with play or record, takes
// its tempo from mixer.time.bpm, and loops the chart while Loop is on. A bar is
// sixteen steps and a beat is four, so the length controls grow or trim the
// chart by those amounts. Steps are placed on the AudioContext clock with a
// 25ms timer and a 100ms lookahead, so timer jitter never reaches the ear.
//
// `admin.drums` in the song is the whole state: the length, steps, keys, loop,
// the kit, the per-voice mutes and the chosen MIDI input. A cleared chart (a
// row of zeroes, however long) is a valid chart.
//
// Saved patterns live in the `drum_loops` app setting and are published as
// window.jawnos_studio_drum_loops. A saved loop can be put back on the panel,
// or rendered offline onto a loop track from the track's context menu.
//
// Audition: a pad or key records by chart position and returns at once. While
// the engine owns the transport it also sounds the kit, so a hit is a command
// to /manager/studio/drums rather than a local buffer; with the engine stopped
// (or the panel set to Browser) the browser voice plays instead. A refused
// command falls back to the browser for that one hit, so a pad is never silent.
//
// Routing: the drum bus feeds studioAudio.master, which is the input of the
// mastering rack, so the drums are heard through the master chain like every
// channel. A second tap feeds the selected channel's recDest, so the browser's
// MediaRecorder take captures the drums (see studioStartTake). The native engine
// take cannot record them yet, and while the engine sounds the kit the browser
// take does not record it either; only the browser path reaches that take. Say
// so in the panel and the help.

var studioDrums = {
	ctx: null,
	out: null,
	rec: null,
	routedDest: null,
	buffers: {},
	buildState: 'idle',
	buildGen: 0,
	builtKit: '',
	steps: {},
	keys: {},
	muted: {},
	loop: true,
	lengthSteps: 16,
	kit: 'acoustic',
	sound: 'engine',
	player: '',
	style: 'hard',
	loaded: false,
	timer: 0,
	running: false,
	done: false,
	nextTime: 0,
	nextPos: 0,
	schedIndex: 0,
	seg: null,
	step: 0,
	stepDur: 0.125,
	sources: [],
	learn: null,
	focus: false,
	midi: null,
	midiInput: ''
};

function studioDrumsText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function studioDrumsVoices() {
	var table = window.jawnos_studio_drums;
	return (table && table.length) ? table : [];
}

function studioDrumsVoiceNames() {
	return studioDrumsVoices().map(function (v) { return v.name; });
}

// The kit table is data too (perl/gb/05_abilities_and_studio.pl): `name` is the
// wire name saved in the song, `label` is the word people read.
function studioDrumsKits() {
	var table = window.jawnos_studio_drum_kits;
	return (table && table.length) ? table : [];
}

function studioDrumsKitNames() {
	return studioDrumsKits().map(function (k) { return k.name; });
}

// A saved song may name a kit this build does not have; it opens on Acoustic
// rather than on silence.
function studioDrumsKitName(name) {
	name = String(name || '');
	return (studioDrumsKitNames().indexOf(name) >= 0) ? name : 'acoustic';
}

// The player and style tables are data too (perl/gb/05_abilities_and_studio.pl):
// `name` is the wire name saved in the song and sent to the engine, `label` is
// the word people read, and a player's own `style` is what the Style list moves
// to when that player is chosen. An unknown saved name opens on Machine.
function studioDrumsPlayers() {
	var table = window.jawnos_studio_drum_players;
	return (table && table.length) ? table : [];
}

function studioDrumsPlayerEntry(name) {
	name = String(name || '');
	var found = null;
	studioDrumsPlayers().forEach(function (p) { if (p.name === name) { found = p; } });
	return found;
}

function studioDrumsPlayerName(name) {
	return studioDrumsPlayerEntry(name) ? String(name) : '';
}

function studioDrumsStyles() {
	var table = window.jawnos_studio_drum_styles;
	return (table && table.length) ? table : [];
}

function studioDrumsStyleNames() {
	return studioDrumsStyles().map(function (s) { return s.name; });
}

function studioDrumsStyleFrom(name) {
	name = String(name || '');
	return (studioDrumsStyleNames().indexOf(name) >= 0) ? name : '';
}

function studioDrumsStyleName(name) {
	return studioDrumsStyleFrom(name) || 'hard';
}

function studioDrumsStyleLabel(name) {
	name = studioDrumsStyleName(name);
	var label = name;
	studioDrumsStyles().forEach(function (s) { if (s.name === name) { label = studioDrumsText(s.label || name); } });
	return label;
}

function studioDrumsVoiceLabel(name) {
	var label = name;
	studioDrumsVoices().forEach(function (v) {
		if (v.name === name) { label = studioDrumsText(v.label || name); }
	});
	return label;
}

function studioDrumsDefaults() {
	studioDrums.steps = {};
	studioDrums.keys = {};
	studioDrums.muted = {};
	studioDrums.lengthSteps = 16;
	studioDrumsVoices().forEach(function (v) {
		studioDrums.steps[v.name] = studioDrumsZeroRow(studioDrums.lengthSteps);
		studioDrums.keys[v.name] = String(v.key || '');
		studioDrums.muted[v.name] = false;
	});
	studioDrums.loop = true;
	studioDrums.kit = 'acoustic';
	studioDrums.sound = 'engine';
	studioDrums.player = '';
	studioDrums.style = 'hard';
	studioDrums.loaded = true;
}

// The chart length is a sixteenth-note count: one bar is sixteen and one beat
// is four. Four is the shortest loop and eight bars (128) the longest; a value
// that is not a multiple of four is rounded to one.
function studioDrumsNormaliseLength(value, fallback) {
	var n = parseInt(value, 10);
	if (!(n > 0)) { n = fallback || 16; }
	n = Math.round(n / 4) * 4;
	return Math.max(4, Math.min(128, n));
}

function studioDrumsZeroRow(length) {
	var row = [];
	for (var i = 0; i < length; i++) { row.push(0); }
	return row;
}

// Grow or trim every row to the chart length. Added steps are zeroes; a
// shortened chart drops the steps past the new end.
function studioDrumsSetLength(length) {
	length = studioDrumsNormaliseLength(length, studioDrums.lengthSteps);
	if (length === studioDrums.lengthSteps) { return false; }
	studioDrums.lengthSteps = length;
	studioDrumsVoices().forEach(function (v) {
		var row = (studioDrums.steps[v.name] || []).slice(0, length);
		while (row.length < length) { row.push(0); }
		studioDrums.steps[v.name] = row;
	});
	return true;
}

function studioDrumsChangeLength(delta) {
	if (!studioDrumsSetLength(studioDrums.lengthSteps + delta)) { return; }
	studioDrumsRender();
	studioDrumsSaver();
}

function studioDrumsSave() {
	var steps = {}, voices = {}, keys = {};
	studioDrumsVoices().forEach(function (v) {
		steps[v.name] = (studioDrums.steps[v.name] || []).slice(0, studioDrums.lengthSteps);
		voices[v.name] = { mute: studioDrums.muted[v.name] ? 1 : 0 };
		if (studioDrums.keys[v.name]) { keys[v.name] = studioDrums.keys[v.name]; }
	});
	return { steps: steps, keys: keys, loop: studioDrums.loop ? 1 : 0, voices: voices, midi: studioDrums.midiInput || '', kit: studioDrums.kit, sound: studioDrums.sound === 'browser' ? 'browser' : 'engine', length: studioDrums.lengthSteps, player: studioDrums.player || '', style: studioDrumsStyleName(studioDrums.style) };
}

// Every chart edit is saved and, while the engine owns the transport, sent as
// a plan update: the engine is the clock and the player, so a step placed now
// must reach it or it would not sound until the next start.
function studioDrumsSaver() {
	studioSaver();
	if (mixer && mixer['time'] && mixer['time']['engine_transport']
		&& typeof studioEngineClipsChanged === 'function') {
		studioEngineClipsChanged();
	}
}

function studioDrumsRestore(data) {
	studioDrumsDefaults();
	if (data && typeof data === 'object') {
		// A legacy song has no length; it opens as one bar of sixteen.
		studioDrums.lengthSteps = studioDrumsNormaliseLength(data.length);
		var saved = data.steps || {};
		studioDrumsVoices().forEach(function (v) {
			var row = saved[v.name] || [];
			var steps = studioDrumsZeroRow(studioDrums.lengthSteps);
			for (var i = 0; i < studioDrums.lengthSteps && i < row.length; i++) {
				var value = parseInt(row[i], 10);
				// Older songs saved a flag, not a velocity: 1 was a beat and 2 an
				// accent. Read them as 70 and 100; a newer 1..100 is already a
				// percent, and anything else is an empty step.
				if (!(value > 0)) { value = 0; }
				else if (value === 1) { value = 70; }
				else if (value === 2) { value = 100; }
				else { value = Math.min(100, value); }
				steps[i] = value;
			}
			studioDrums.steps[v.name] = steps;
		});
		var savedKeys = data.keys || {};
		Object.keys(savedKeys).forEach(function (voice) {
			var key = String(savedKeys[voice] || '').toLowerCase();
			if (key.length === 1 && studioDrums.steps[voice]) { studioDrums.keys[voice] = key; }
		});
		var muted = data.voices || {};
		Object.keys(muted).forEach(function (voice) {
			if (studioDrums.steps[voice] === undefined) { return; }
			var record = muted[voice];
			studioDrums.muted[voice] = !!(record && (record.mute == 1 || record.mute === true));
		});
		studioDrums.loop = !(data.loop == 0 || data.loop === false || data.loop === '0');
		studioDrums.kit = studioDrumsKitName(data.kit);
		// A song saved before the choice existed has no sound; it opens on the
		// engine, and so does any value this build does not know. A machine with
		// an engine never opens the kit on the browser.
		studioDrums.sound = (data.sound === 'browser') ? 'browser' : 'engine';
		if (studioDrumsEngineAvailable()) { studioDrums.sound = 'engine'; }
		// A song saved before players existed carries neither field: it opens on
		// Machine, playing the chart exactly as written. A named player with no
		// style opens on that player's own setting.
		studioDrums.player = studioDrumsPlayerName(data.player);
		var player = studioDrumsPlayerEntry(studioDrums.player);
		studioDrums.style = studioDrumsStyleFrom(data.style) || (player && player.style) || 'hard';
		if (data.midi) { studioDrums.midiInput = String(data.midi); }
	}
	studioDrums.loaded = true;
	// The buffers are the previous song's kit until they are built again.
	if (studioDrums.ctx && studioDrums.builtKit !== studioDrums.kit) {
		studioDrums.buffers = {};
		studioDrumsBuild(studioDrums.ctx);
	}
	if (studioDom('#studio_drums').length) { studioDrumsRender(); }
}

// ---- the panel ------------------------------------------------------------

function studioDrumsRender() {
	// The engine's own output is the only kit on a machine that has one; the
	// saved choice cannot move it to the browser.
	if (studioDrumsEngineAvailable()) { studioDrums.sound = 'engine'; }
	studioDom('#studio_drums_loop').prop('checked', !!studioDrums.loop);
	studioDom('#studio_drums_kit').val(studioDrums.kit);
	// The Browser option stays in the list for a machine with no engine, but it
	// is unavailable once the engine exists.
	studioDom('#studio_drums_sound option[value="browser"]').prop('disabled', studioDrumsEngineAvailable());
	studioDom('#studio_drums_sound').val(studioDrums.sound === 'browser' ? 'browser' : 'engine');
	studioDrumsRenderPlayer();
	studioDom('#studio_drums .studio_drums_row').each(function () {
		var row = $(this);
		var voice = row.attr('data-voice');
		var key = studioDrums.keys[voice] || '';
		row.find('.studio_drums_key')
			.text(key ? key.toUpperCase() : '\u2014')
			.attr('title', key ? key.toUpperCase() : studioDrumsText('No key'));
		row.find('.studio_drums_lamp')
			.attr('aria-pressed', studioDrums.muted[voice] ? 'false' : 'true')
			.attr('title', studioDrums.muted[voice] ? studioDrumsText('Muted') : studioDrumsText('Audible'));
		studioDrumsRenderSteps(voice);
	});
	studioDrumsRenderLength();
	studioDrumsFocusState();
}

// The player and style only reach the ear through the engine, so the two lists
// are disabled while the browser owns the kit. Style is also disabled on
// Machine, where there is no player to set how hard they play.
function studioDrumsRenderPlayer() {
	var engine = studioDrums.sound !== 'browser';
	studioDom('#studio_drums_player').val(studioDrums.player).prop('disabled', !engine);
	studioDom('#studio_drums_style')
		.val(studioDrumsStyleName(studioDrums.style))
		.prop('disabled', !engine || !studioDrums.player);
	studioDrumsRenderPlayerNote();
}

// The footer says who is playing and how, so the two lists never need a manual
// to explain themselves. It also says why they are disabled on Browser.
function studioDrumsRenderPlayerNote() {
	var note = studioDom('#studio_drums_player_note');
	if (!note.length) { return; }
	if (studioDrums.sound === 'browser') {
		note.text(studioDrumsText('Player and Style shape the Engine kit. Choose Engine to hear them.'));
		return;
	}
	if (!studioDrums.player) {
		note.text(studioDrumsText('Machine plays the chart exactly as written.'));
		return;
	}
	var person = studioDrumsPlayerEntry(studioDrums.player);
	// A player's name is a name, not a word to translate; the feel around it is.
	var label = person
		? (person.plain ? String(person.label || person.name) : studioDrumsText(person.label || person.name))
		: studioDrums.player;
	var hint = person && person.hint ? studioDrumsText(person.hint) : '';
	var style = studioDrumsStyleLabel(studioDrums.style);
	note.text(label + (hint ? ': ' + hint : '') + ' (' + style + ')');
}

// The template carries the full 128-step head and rows once; the chart length
// decides which steps are shown. The head and every row share one inline grid,
// so the columns line up whatever the length is.
function studioDrumsRenderLength() {
	var length = studioDrums.lengthSteps;
	var bars = Math.floor(length / 16);
	var beats = (length % 16) / 4;
	var text = '';
	if (bars) { text = bars + ' ' + (bars === 1 ? 'bar' : 'bars'); }
	if (beats) { text += (text ? ' ' : '') + beats + ' ' + (beats === 1 ? 'beat' : 'beats'); }
	studioDom('#studio_drums_length_readout').text(studioDrumsText(text));
	var columns = '72px 24px 14px repeat(' + length + ', minmax(12px, 1fr))';
	studioDom('#studio_drums .studio_drums_head, #studio_drums .studio_drums_row').css('grid-template-columns', columns);
	studioDom('#studio_drums .studio_drums_step, #studio_drums .studio_drums_count').each(function () {
		var step = parseInt($(this).attr('data-step'), 10) || 0;
		$(this).css('display', step < length ? '' : 'none');
	});
	// A shorter chart can hide the cell the arrows were on; repaint the cursor
	// on the clamped cell so it is never left off the grid.
	if (studioDrums.cursor) { studioDrumsCursorSet(studioDrums.cursor.voice, studioDrums.cursor.step); }
}

function studioDrumsRenderSteps(voice) {
	var row = studioDrums.steps[voice] || [];
	var label = studioDrumsVoiceLabel(voice);
	studioDom('#studio_drums .studio_drums_step[data-voice="' + voice + '"]').each(function () {
		var step = parseInt($(this).attr('data-step'), 10) || 0;
		var value = parseInt(row[step], 10) || 0;
		if (value < 0) { value = 0; }
		var el = $(this);
		el.attr('aria-pressed', value ? 'true' : 'false')
			.attr('data-accent', value >= 100 ? 'yes' : 'no')
			.attr('data-velocity', value ? String(value) : '');
		// A placed beat fades with its velocity and says how hard it is; an empty
		// one carries neither, so the rule's own default applies.
		if (value) {
			el.attr('title', label + ' ' + value + '%');
			this.style.setProperty('--drums-velocity', String(value / 100));
		}
		else {
			el.removeAttr('title');
			this.style.removeProperty('--drums-velocity');
		}
	});
}

function studioDrumsFocusState() {
	var el = studioDom('#studio_drums_key_state');
	if (!el.length) { return; }
	var text;
	if (studioDrums.learn) {
		text = studioDrumsText('Press a key for this drum, Escape cancels');
	}
	else if (studioDrumsTyping()) {
		text = studioDrumsText('Typing: drum keys are paused');
	}
	else if (typeof studioSelectedTake !== 'undefined' && studioSelectedTake) {
		// the take editor owns S (split) while a take is selected, so the drum
		// keys stand down rather than playing and splitting at once
		text = studioDrumsText('A take is selected: drum keys paused');
	}
	else if (!studioDrums.focus) {
		text = studioDrumsText('Click Studio to play the drum keys');
	}
	else {
		text = studioDrumsText('Keys live');
	}
	el.text(text);
}

// Typing in a name or a tempo field must never fire a drum. The key map is
// also paused until the Studio window is the one the person last touched.
function studioDrumsTyping() {
	var el = document.activeElement;
	if (!el) { return false; }
	var tag = String(el.tagName || '').toLowerCase();
	if (tag === 'input' || tag === 'textarea' || tag === 'select') { return true; }
	return !!el.isContentEditable;
}

// The drums are one of the interior panel windows now, so the panel stack and
// its taskbar own their state. This keeps the call sites in the drum code
// honest: a minimized or raised drums window refreshes the taskbar.
function studioDrumsGridState() {
	if (typeof studioPanelTaskbarRefresh === 'function') { studioPanelTaskbarRefresh(); }
}

// ---- the bus --------------------------------------------------------------

function studioDrumsBus() {
	var ctx = studioContext();
	if (!ctx) { return null; }
	if (studioDrums.ctx !== ctx) {
		studioDrums.ctx = ctx;
		studioDrums.out = null;
		studioDrums.direct = null;
		studioDrums.rec = null;
		studioDrums.routedDest = null;
		studioDrums.buffers = {};
	}
	if (!studioDrums.out) {
		// The kit has no output of its own. It is heard only through a channel
		// whose input is the kit and which is being monitored, so the direct
		// path stays muted; it is kept so the bus has one shape whatever the
		// patch is, and studioDrumsPatchDirect states the rule in one place.
		studioDrums.out = ctx.createGain();
		studioDrums.out.gain.value = 0.9;
		studioDrums.direct = ctx.createGain();
		studioDrums.direct.gain.value = 0;
		studioDrums.out.connect(studioDrums.direct);
		studioDrums.direct.connect(studioAudio.master);
		studioDrums.rec = ctx.createGain();
		studioDrums.rec.gain.value = 0.9;
		studioDrumsBuild(ctx);
		if (typeof studioPlayerHookDrums === 'function') { studioPlayerHookDrums(); }
	}
	studioDrumsRouteSelection();
	studioDrumsPatchDirect();
	return ctx;
}

// The recording tap follows the selected track: that is the channel whose take
// the drums print to, and the channel the person arms. Re-evaluated on every
// input change (05_inputs calls it after a plug changes), never duplicated.
//
// A channel whose input plug is the drums already carries them through its own
// input chain into the same recDest, so the direct tap is disconnected then;
// the take would otherwise record the kit twice. Changing the plug away
// reconnects it. routedDest still names the channel the drums serve, which is
// how an empty armed track finds the drums as a recording source.
function studioDrumsRouteSelection() {
	var ctx = studioDrums.ctx;
	if (!ctx || !studioDrums.rec) { return; }
	var ch = parseInt(studioSelectedChannel, 10) || 1;
	var c = studioAudio.channels[ch];
	if (!c && typeof studioChannelEngine === 'function') { c = studioChannelEngine(ch); }
	if (!c || !c.recDest) { return; }
	var info = studioDom('.studio_channel_information[direction="input"][channel="' + ch + '"]').text();
	var plug = isJson(info) ? JSON.parse(info) : {};
	try { studioDrums.rec.disconnect(); } catch (e) {}
	if (plug['app'] !== 'drums') { studioDrums.rec.connect(c.recDest); }
	studioDrums.routedDest = c.recDest;
}

// The kit is an instrument, not a player: it never opens a speaker by itself.
// Its sound is the channel it is patched into, heard only while that channel is
// the one being monitored, so the direct feed to the master stays shut. The
// function keeps every attach and detach on the same answer.
function studioDrumsPatchDirect() {
	if (!studioDrums || !studioDrums.direct) { return; }
	studioDrums.direct.gain.value = 0;
}

function studioDrumsBuild(ctx) {
	var Ctor = window.OfflineAudioContext || window.webkitOfflineAudioContext;
	var voices = studioDrumsVoices();
	if (!Ctor || !voices.length) { studioDrums.buildState = 'unsupported'; return; }
	// Two fast kit changes must not let an older, slower render write over the
	// newer buffers: only the newest build may land.
	var token = ++studioDrums.buildGen;
	var kit = studioDrums.kit;
	studioDrums.buildState = 'building';
	var rate = ctx.sampleRate || 44100;
	var pending = voices.length;
	var finish = function (voice, buffer) {
		if (token !== studioDrums.buildGen) { return; }
		if (buffer) { studioDrums.buffers[voice] = buffer; }
		pending--;
		if (pending <= 0) {
			studioDrums.builtKit = kit;
			studioDrums.buildState = 'ready';
		}
	};
	voices.forEach(function (v) {
		var spec = studioDrumsVoiceSpec(kit, v.name);
		var off;
		try { off = new Ctor(1, Math.ceil(rate * (spec.length || 0.6)), rate); }
		catch (e) { finish(v.name, null); return; }
		studioDrumsRenderVoice(off, kit, v.name);
		var rendering;
		try { rendering = off.startRendering(); }
		catch (e) { finish(v.name, null); return; }
		if (rendering && rendering.then) {
			rendering.then(function (buffer) { finish(v.name, buffer); })
				.catch(function () { finish(v.name, null); });
		}
		else {
			off.oncomplete = function (event) { finish(v.name, event.renderedBuffer); };
		}
	});
}

function studioDrumsNoiseBuffer(off, seconds) {
	var rate = off.sampleRate || 44100;
	var buffer = off.createBuffer(1, Math.ceil(rate * seconds), rate);
	var data = buffer.getChannelData(0);
	for (var i = 0; i < data.length; i++) { data[i] = Math.random() * 2 - 1; }
	return buffer;
}

// A voice is a shape, not a sample: one or two pitched sweeps plus a filtered
// noise wash. Everything below is rendered once, offline. These eight are the
// acoustic base; a kit overrides only the voices it changes.
function studioDrumsBaseSpec(name) {
	switch (name) {
		case 'kick':
			return { length: 0.55,
				tones: [{ type: 'sine', from: 150, to: 45, dur: 0.18, gain: 1.0, env: 0.45 }],
				noise: [{ filter: 'highpass', freq: 3000, dur: 0.012, gain: 0.25 }] };
		case 'snare':
			return { length: 0.35,
				tones: [{ type: 'triangle', from: 190, to: 160, dur: 0.12, gain: 0.45, env: 0.16 }],
				noise: [{ filter: 'bandpass', freq: 1800, q: 0.8, dur: 0.18, gain: 0.9 }] };
		case 'closed_hat':
			return { length: 0.15, noise: [{ filter: 'highpass', freq: 7500, dur: 0.055, gain: 0.6 }] };
		case 'open_hat':
			return { length: 0.45, noise: [{ filter: 'highpass', freq: 6500, dur: 0.32, gain: 0.55 }] };
		case 'clap':
			return studioDrumsClapSpec(1200, 1.2, 0.6, 0.12);
		case 'low_tom':
			return { length: 0.45, tones: [{ type: 'sine', from: 130, to: 75, dur: 0.22, gain: 0.9, env: 0.35 }] };
		case 'high_tom':
			return { length: 0.35, tones: [{ type: 'sine', from: 220, to: 130, dur: 0.18, gain: 0.85, env: 0.28 }] };
		case 'rim':
			return { length: 0.12,
				tones: [{ type: 'square', from: 900, to: 700, dur: 0.02, gain: 0.3, env: 0.05 }],
				noise: [{ filter: 'bandpass', freq: 2500, q: 1.4, dur: 0.02, gain: 0.4 }] };
	}
	return { length: 0.2, noise: [{ filter: 'highpass', freq: 2000, dur: 0.05, gain: 0.4 }] };
}

// A clap is the same four-burst shape in every kit; a kit only names its
// colour (frequency and resonance) and how long the last burst rings.
function studioDrumsClapSpec(freq, q, gain, tail) {
	var burst = function (at, dur, level) {
		return { filter: 'bandpass', freq: freq, q: q, at: at, dur: dur, gain: level };
	};
	return { length: tail + 0.2, noise: [
		burst(0, 0.02, gain),
		burst(0.011, 0.02, gain),
		burst(0.022, 0.02, gain),
		burst(0.03, tail, gain * 0.66)
	] };
}

// Each kit is a set of overrides on the acoustic base: only the voices that give
// it its character are listed, so a kick, snare and hat say most of it and a
// voice left out stays familiar. The names match perl/gb/05_abilities_and_studio.pl.
var studioDrumsKitSpecs = {
	// Tighter and brighter: a short synthetic kick, dry snare, glassy hats.
	electronic: {
		kick: { length: 0.32,
			tones: [{ type: 'sine', from: 180, to: 60, dur: 0.10, gain: 1.0, env: 0.22 }],
			noise: [{ filter: 'highpass', freq: 5000, dur: 0.008, gain: 0.18 }] },
		snare: { length: 0.22,
			tones: [{ type: 'triangle', from: 240, to: 200, dur: 0.07, gain: 0.35, env: 0.09 }],
			noise: [{ filter: 'bandpass', freq: 2600, q: 1.1, dur: 0.10, gain: 0.85 }] },
		closed_hat: { length: 0.10, noise: [{ filter: 'highpass', freq: 9000, dur: 0.035, gain: 0.55 }] },
		open_hat: { length: 0.28, noise: [{ filter: 'highpass', freq: 8500, dur: 0.20, gain: 0.5 }] },
		clap: studioDrumsClapSpec(1800, 1.5, 0.55, 0.07),
		low_tom: { length: 0.28, tones: [{ type: 'sine', from: 180, to: 110, dur: 0.12, gain: 0.8, env: 0.18 }] },
		high_tom: { length: 0.22, tones: [{ type: 'sine', from: 320, to: 200, dur: 0.10, gain: 0.75, env: 0.14 }] },
		rim: { length: 0.08,
			tones: [{ type: 'square', from: 1200, to: 1000, dur: 0.012, gain: 0.28, env: 0.03 }],
			noise: [{ filter: 'bandpass', freq: 3500, q: 1.6, dur: 0.015, gain: 0.35 }] }
	},
	// A hard kick with a click, tight hats and a gritty snare.
	techno: {
		kick: { length: 0.50,
			tones: [{ type: 'sine', from: 170, to: 38, dur: 0.14, gain: 1.15, env: 0.34 }],
			noise: [{ filter: 'highpass', freq: 2200, dur: 0.02, gain: 0.35 }] },
		snare: { length: 0.30,
			tones: [{ type: 'triangle', from: 210, to: 150, dur: 0.10, gain: 0.5, env: 0.13 }],
			noise: [{ filter: 'bandpass', freq: 1500, q: 0.6, dur: 0.14, gain: 0.95 }] },
		closed_hat: { length: 0.09, noise: [{ filter: 'highpass', freq: 8500, dur: 0.025, gain: 0.5 }] },
		open_hat: { length: 0.35, noise: [{ filter: 'highpass', freq: 6000, dur: 0.22, gain: 0.45 }] },
		clap: studioDrumsClapSpec(1000, 1.0, 0.6, 0.10),
		low_tom: { length: 0.40, tones: [{ type: 'sine', from: 120, to: 65, dur: 0.20, gain: 0.95, env: 0.30 }] },
		high_tom: { length: 0.30, tones: [{ type: 'sine', from: 200, to: 120, dur: 0.16, gain: 0.9, env: 0.24 }] },
		rim: { length: 0.10,
			tones: [{ type: 'square', from: 800, to: 600, dur: 0.015, gain: 0.32, env: 0.035 }],
			noise: [{ filter: 'bandpass', freq: 2200, q: 1.2, dur: 0.018, gain: 0.45 }] }
	},
	// Urban: a long sub under the kick, a snappy snare and clap.
	beats: {
		kick: { length: 0.80,
			tones: [{ type: 'sine', from: 110, to: 32, dur: 0.40, gain: 1.2, env: 0.60 }],
			noise: [{ filter: 'highpass', freq: 2500, dur: 0.015, gain: 0.3 }] },
		snare: { length: 0.30,
			tones: [{ type: 'triangle', from: 210, to: 180, dur: 0.08, gain: 0.4, env: 0.12 }],
			noise: [{ filter: 'bandpass', freq: 2200, q: 0.7, dur: 0.12, gain: 1.0 }] },
		closed_hat: { length: 0.12, noise: [{ filter: 'highpass', freq: 8000, dur: 0.04, gain: 0.5 }] },
		open_hat: { length: 0.40, noise: [{ filter: 'highpass', freq: 7000, dur: 0.26, gain: 0.45 }] },
		clap: studioDrumsClapSpec(1500, 1.4, 0.7, 0.08),
		low_tom: { length: 0.60, tones: [{ type: 'sine', from: 100, to: 55, dur: 0.32, gain: 1.0, env: 0.50 }] },
		high_tom: { length: 0.40, tones: [{ type: 'sine', from: 180, to: 110, dur: 0.22, gain: 0.9, env: 0.32 }] },
		rim: { length: 0.10,
			tones: [{ type: 'square', from: 1000, to: 800, dur: 0.015, gain: 0.3, env: 0.035 }],
			noise: [{ filter: 'bandpass', freq: 3000, q: 1.3, dur: 0.018, gain: 0.4 }] }
	},
	// Hand percussion: higher toms and rim, shaker-like hats.
	latin: {
		kick: { length: 0.30,
			tones: [{ type: 'sine', from: 200, to: 90, dur: 0.10, gain: 0.8, env: 0.20 }],
			noise: [{ filter: 'highpass', freq: 3500, dur: 0.008, gain: 0.15 }] },
		snare: { length: 0.18,
			tones: [{ type: 'triangle', from: 300, to: 260, dur: 0.06, gain: 0.25, env: 0.07 }],
			noise: [{ filter: 'bandpass', freq: 3000, q: 1.8, dur: 0.06, gain: 0.55 }] },
		closed_hat: { length: 0.18, noise: [{ filter: 'highpass', freq: 9000, dur: 0.10, gain: 0.28 }] },
		open_hat: { length: 0.50, noise: [{ filter: 'highpass', freq: 8500, dur: 0.40, gain: 0.22 }] },
		clap: studioDrumsClapSpec(2200, 2.2, 0.55, 0.06),
		low_tom: { length: 0.35, tones: [{ type: 'sine', from: 240, to: 150, dur: 0.18, gain: 0.75, env: 0.22 }] },
		high_tom: { length: 0.25, tones: [{ type: 'sine', from: 360, to: 240, dur: 0.12, gain: 0.7, env: 0.16 }] },
		rim: { length: 0.14,
			tones: [{ type: 'square', from: 1400, to: 1100, dur: 0.02, gain: 0.35, env: 0.04 }],
			noise: [{ filter: 'bandpass', freq: 3200, q: 2.0, dur: 0.025, gain: 0.5 }] }
	},
	// Bright and resonant, with a ringing snare.
	pearl: {
		kick: { length: 0.50,
			tones: [{ type: 'sine', from: 160, to: 52, dur: 0.16, gain: 1.0, env: 0.42 }],
			noise: [{ filter: 'highpass', freq: 3800, dur: 0.015, gain: 0.3 }] },
		snare: { length: 0.40,
			tones: [{ type: 'triangle', from: 210, to: 180, dur: 0.14, gain: 0.5, env: 0.20 }],
			noise: [{ filter: 'bandpass', freq: 2400, q: 0.9, dur: 0.22, gain: 1.0 }] },
		closed_hat: { length: 0.16, noise: [{ filter: 'highpass', freq: 8000, dur: 0.06, gain: 0.62 }] },
		open_hat: { length: 0.50, noise: [{ filter: 'highpass', freq: 7500, dur: 0.36, gain: 0.55 }] },
		clap: studioDrumsClapSpec(1400, 1.1, 0.6, 0.12),
		low_tom: { length: 0.50, tones: [{ type: 'sine', from: 150, to: 85, dur: 0.26, gain: 0.9, env: 0.40 }] },
		high_tom: { length: 0.40, tones: [{ type: 'sine', from: 260, to: 150, dur: 0.20, gain: 0.85, env: 0.32 }] },
		rim: { length: 0.13,
			tones: [{ type: 'square', from: 1000, to: 800, dur: 0.022, gain: 0.32, env: 0.045 }],
			noise: [{ filter: 'bandpass', freq: 2800, q: 1.5, dur: 0.022, gain: 0.45 }] }
	},
	// Punchy and deep: a short low kick and a deep snare.
	tama: {
		kick: { length: 0.42,
			tones: [{ type: 'sine', from: 140, to: 40, dur: 0.12, gain: 1.1, env: 0.26 }],
			noise: [{ filter: 'highpass', freq: 2000, dur: 0.018, gain: 0.3 }] },
		snare: { length: 0.30,
			tones: [{ type: 'triangle', from: 175, to: 145, dur: 0.09, gain: 0.5, env: 0.10 }],
			noise: [{ filter: 'bandpass', freq: 1600, q: 0.7, dur: 0.13, gain: 1.0 }] },
		closed_hat: { length: 0.12, noise: [{ filter: 'highpass', freq: 7000, dur: 0.04, gain: 0.55 }] },
		open_hat: { length: 0.40, noise: [{ filter: 'highpass', freq: 6200, dur: 0.26, gain: 0.5 }] },
		clap: studioDrumsClapSpec(1100, 1.0, 0.6, 0.11),
		low_tom: { length: 0.48, tones: [{ type: 'sine', from: 115, to: 62, dur: 0.24, gain: 0.95, env: 0.34 }] },
		high_tom: { length: 0.36, tones: [{ type: 'sine', from: 195, to: 110, dur: 0.18, gain: 0.9, env: 0.26 }] },
		rim: { length: 0.12,
			tones: [{ type: 'square', from: 850, to: 650, dur: 0.02, gain: 0.32, env: 0.04 }],
			noise: [{ filter: 'bandpass', freq: 2300, q: 1.3, dur: 0.02, gain: 0.45 }] }
	},
	// Warm and round: a softer click and darker, longer tails.
	gretsch: {
		kick: { length: 0.60,
			tones: [{ type: 'sine', from: 130, to: 42, dur: 0.22, gain: 0.95, env: 0.50 }],
			noise: [{ filter: 'highpass', freq: 1800, dur: 0.01, gain: 0.18 }] },
		snare: { length: 0.38,
			tones: [{ type: 'triangle', from: 165, to: 145, dur: 0.14, gain: 0.42, env: 0.20 }],
			noise: [{ filter: 'bandpass', freq: 1400, q: 0.6, dur: 0.20, gain: 0.8 }] },
		closed_hat: { length: 0.14, noise: [{ filter: 'highpass', freq: 6200, dur: 0.05, gain: 0.5 }] },
		open_hat: { length: 0.48, noise: [{ filter: 'highpass', freq: 5600, dur: 0.34, gain: 0.48 }] },
		clap: studioDrumsClapSpec(1000, 0.9, 0.55, 0.13),
		low_tom: { length: 0.52, tones: [{ type: 'sine', from: 115, to: 68, dur: 0.28, gain: 0.85, env: 0.42 }] },
		high_tom: { length: 0.42, tones: [{ type: 'sine', from: 200, to: 120, dur: 0.22, gain: 0.8, env: 0.34 }] },
		rim: { length: 0.13,
			tones: [{ type: 'square', from: 780, to: 620, dur: 0.022, gain: 0.28, env: 0.045 }],
			noise: [{ filter: 'bandpass', freq: 2000, q: 1.1, dur: 0.024, gain: 0.36 }] }
	},
	// A long sub kick, a snappy snare and metallic hats.
	'808': {
		kick: { length: 1.20,
			tones: [{ type: 'sine', from: 90, to: 28, dur: 0.70, gain: 1.2, env: 0.90 }],
			noise: [{ filter: 'highpass', freq: 4000, dur: 0.008, gain: 0.12 }] },
		snare: { length: 0.28,
			tones: [{ type: 'triangle', from: 230, to: 200, dur: 0.05, gain: 0.4, env: 0.07 }],
			noise: [{ filter: 'bandpass', freq: 2800, q: 1.2, dur: 0.10, gain: 1.0 }] },
		closed_hat: { length: 0.20, noise: [{ filter: 'highpass', freq: 10000, dur: 0.05, gain: 0.5 }] },
		open_hat: { length: 0.60, noise: [{ filter: 'highpass', freq: 9500, dur: 0.38, gain: 0.45 }] },
		clap: studioDrumsClapSpec(1900, 1.6, 0.55, 0.09),
		low_tom: { length: 0.80, tones: [{ type: 'sine', from: 95, to: 40, dur: 0.45, gain: 0.95, env: 0.60 }] },
		high_tom: { length: 0.50, tones: [{ type: 'sine', from: 180, to: 90, dur: 0.28, gain: 0.85, env: 0.40 }] },
		rim: { length: 0.10,
			tones: [{ type: 'square', from: 1600, to: 1300, dur: 0.015, gain: 0.3, env: 0.035 }],
			noise: [{ filter: 'bandpass', freq: 4000, q: 1.7, dur: 0.015, gain: 0.4 }] }
	},
	// Aggressive: a clicky, fast kick for a double-kick feel, a big snare and
	// cutting hats.
	metal: {
		kick: { length: 0.30,
			tones: [{ type: 'sine', from: 190, to: 55, dur: 0.07, gain: 1.1, env: 0.16 }],
			noise: [{ filter: 'highpass', freq: 5000, dur: 0.02, gain: 0.45 }] },
		snare: { length: 0.45,
			tones: [{ type: 'triangle', from: 260, to: 210, dur: 0.12, gain: 0.55, env: 0.18 }],
			noise: [{ filter: 'bandpass', freq: 3300, q: 0.6, dur: 0.25, gain: 1.05 }] },
		closed_hat: { length: 0.10, noise: [{ filter: 'highpass', freq: 9500, dur: 0.03, gain: 0.55 }] },
		open_hat: { length: 0.30, noise: [{ filter: 'highpass', freq: 9000, dur: 0.18, gain: 0.5 }] },
		clap: studioDrumsClapSpec(2400, 1.6, 0.6, 0.10),
		low_tom: { length: 0.30, tones: [{ type: 'sine', from: 150, to: 80, dur: 0.14, gain: 0.9, env: 0.20 }] },
		high_tom: { length: 0.24, tones: [{ type: 'sine', from: 270, to: 150, dur: 0.10, gain: 0.85, env: 0.14 }] },
		rim: { length: 0.10,
			tones: [{ type: 'square', from: 1400, to: 1100, dur: 0.015, gain: 0.34, env: 0.03 }],
			noise: [{ filter: 'bandpass', freq: 3800, q: 1.8, dur: 0.015, gain: 0.5 }] }
	}
};

// A kit is the acoustic spec with its overrides laid on top. A voice the kit
// leaves alone keeps the base shape; a voice it names takes the kit's tone and
// noise whole.
function studioDrumsVoiceSpec(kit, name) {
	var base = studioDrumsBaseSpec(name);
	var table = studioDrumsKitSpecs[kit];
	var change = table && table[name];
	if (!change) { return base; }
	var spec = { length: change.length || base.length };
	if (change.tones) { spec.tones = change.tones; }
	else if (base.tones) { spec.tones = base.tones; }
	if (change.noise) { spec.noise = change.noise; }
	else if (base.noise) { spec.noise = base.noise; }
	return spec;
}

function studioDrumsEnvelope(off, dur, peak, at) {
	var gain = off.createGain();
	var start = at || 0;
	gain.gain.setValueAtTime(0.0001, start);
	gain.gain.exponentialRampToValueAtTime(Math.max(0.0002, peak), start + 0.003);
	gain.gain.exponentialRampToValueAtTime(0.0001, start + Math.max(0.004, dur));
	return gain;
}

function studioDrumsRenderVoice(off, kit, name) {
	var spec = studioDrumsVoiceSpec(kit, name);
	var noise = (spec.noise && spec.noise.length) ? studioDrumsNoiseBuffer(off, spec.length || 0.6) : null;
	(spec.tones || []).forEach(function (tone) {
		var at = tone.at || 0;
		var osc = off.createOscillator();
		var env = studioDrumsEnvelope(off, tone.env || tone.dur, tone.gain || 0.8, at);
		osc.type = tone.type || 'sine';
		osc.frequency.setValueAtTime(tone.from, at);
		osc.frequency.exponentialRampToValueAtTime(Math.max(20, tone.to), at + tone.dur);
		osc.connect(env);
		env.connect(off.destination);
		osc.start(at);
		osc.stop(at + Math.max(tone.dur, tone.env || 0) + 0.02);
	});
	(spec.noise || []).forEach(function (burst) {
		var at = burst.at || 0;
		var src = off.createBufferSource();
		var filter = off.createBiquadFilter();
		var env = studioDrumsEnvelope(off, burst.dur, burst.gain || 0.5, at);
		src.buffer = noise;
		filter.type = burst.filter || 'highpass';
		filter.frequency.value = burst.freq || 2000;
		if (burst.q) { filter.Q.value = burst.q; }
		src.connect(filter);
		filter.connect(env);
		env.connect(off.destination);
		src.start(at, 0, Math.min(burst.dur + 0.02, (spec.length || 0.6)));
	});
}

// ---- playing --------------------------------------------------------------

function studioDrumsPlay(voice, when, velocity) {
	// With the engine present the kit is never sounded in the browser, so a pad
	// that reaches here in spite of that stays silent rather than double-playing.
	// The P5 player bridge is the exception: while the engine's player source is
	// capturing, the browser kit renders the hit and Studio's tap forwards it.
	if (studioDrumsEngineAvailable() && !(typeof studioPlayerDrumsWanted === 'function' && studioPlayerDrumsWanted())) { return; }
	var ctx = studioDrums.ctx;
	var buffer = studioDrums.buffers[voice];
	if (!ctx || !buffer || !studioDrums.out) { return; }
	var src = ctx.createBufferSource();
	var gain = ctx.createGain();
	src.buffer = buffer;
	gain.gain.value = Math.max(0.1, Math.min(1, velocity || 1));
	src.connect(gain);
	gain.connect(studioDrums.out);
	if (studioDrums.rec) { gain.connect(studioDrums.rec); }
	var at = when || ctx.currentTime;
	src.start(at);
	studioDrums.sources.push(src);
	src.onended = function () {
		var at_index = studioDrums.sources.indexOf(src);
		if (at_index >= 0) { studioDrums.sources.splice(at_index, 1); }
		try { gain.disconnect(); } catch (e) {}
	};
}

function studioDrumsStopSources() {
	studioDrums.sources.slice().forEach(function (src) {
		try { src.stop(); } catch (e) {}
	});
	studioDrums.sources = [];
}

function studioDrumsRecording() {
	if (!mixer || !mixer['time']) { return false; }
	if (mixer['time']['status'] === 'record') { return true; }
	var armed = false;
	$.each(mixer, function (ch, record) {
		if (!/^[0-9]+$/.test(ch) || !record || !record.armed) { return; }
		if (record.armed.state === 'rec') { armed = true; }
	});
	return armed;
}

// The song position the person is hearing now. While the engine owns the
// transport its projected clock is the truth (see studioEngineClockNow);
// otherwise the browser's own segment is. A recorded hit and the lit column
// both use this, so both agree with the sound.
function studioDrumsSongPosition() {
	if (mixer && mixer['time'] && mixer['time']['engine_transport']
		&& typeof studioEngineClockNow === 'function') {
		var engine = studioEngineClockNow();
		if (engine !== null) { return engine; }
	}
	return studioKnobNumber(mixer && mixer['time'] ? mixer['time']['position'] : 0, 0);
}

function studioDrumsCurrentStep() {
	if (!studioDrums.running || !studioDrums.stepDur) { return 0; }
	var steps = studioDrums.lengthSteps || 16;
	// The chart is a pattern on the song's absolute sixteenth grid, the same
	// one the metronome clicks use, so a recorded hit lands on the step that is
	// sounding wherever playback started, seeked or looped.
	var pos = studioDrumsSongPosition();
	var step = Math.floor(pos / studioDrums.stepDur) % steps;
	return ((step % steps) + steps) % steps;
}

// The engine is the kit while it owns the transport: a pad hit is a command,
// not a local buffer. The engine answers {ok:true} or {ok:false,error}; a
// refusal is surfaced on the panel, and the browser voice stands in only when
// the machine has no engine at all.
function studioDrumsEngineHit(voice, percent) {
	$.ajax({
		url: '/manager/studio/drums',
		type: 'POST',
		data: { action: 'hit', voice: voice, velocity: percent },
		dataType: 'json',
		success: function (answer) {
			if (!answer || answer.ok !== true) { studioDrumsEngineRefused(voice, percent, answer && answer.error); }
		},
		error: function (xhr) { studioDrumsEngineRefused(voice, percent, xhr && xhr.responseJSON && xhr.responseJSON.error); }
	});
}

// A refused engine hit is never re-voiced in the browser while an engine exists:
// the panel shows what the engine said. Without an engine the browser is free.
function studioDrumsEngineRefused(voice, percent, message) {
	if (studioDrumsEngineAvailable()) { studioDrumsLiveError(message); return; }
	studioDrumsPlay(voice, null, percent / 100);
}

// The panel's own line for an engine refusal: the player note already speaks
// for the kit, so the error is written where the person is already looking.
function studioDrumsLiveError(message) {
	var note = studioDom('#studio_drums_player_note');
	if (!note.length) { return; }
	note.text(message ? String(message) : studioDrumsText('The engine could not sound this pad.'));
}

// The engine's own output for a kit with no song transport. A pad (or the
// drums Monitor) opens a live session on the engine: the kit renders there, on
// the UM2, and never on the browser's default sink. The session closes when the
// panel goes back to the browser, when the transport takes the device, or after
// a quiet spell, so the card is never held open with no sound.
var studioDrumsLive = { state: 'closed', callbacks: [], timer: 0, failed: false, closePending: false };
// How long an unmonitored kit keeps the engine's output after the last hit.
var studioDrumsLiveIdleMs = 15000;

// Whether the engine, not the browser, should sound the kit while no transport
// plays: the panel chose Engine, the engine answers its socket, and an earlier
// live open was not refused (a refusal hands the kit back to the browser).
function studioDrumsLiveWanted() {
	return !!studioDrums
		&& studioDrums.loaded
		&& studioDrumsEngineChosen()
		&& !studioDrumsLive.failed
		&& typeof studioEngineAvailable !== 'undefined' && !!studioEngineAvailable
		&& !(typeof studioTearingDown !== 'undefined' && studioTearingDown)
		&& !studioDrumsRecording()
		&& !(mixer && mixer['time'] && mixer['time']['engine_transport']);
}

// The route whose channel carries the kit. The live chart keeps the kit off
// every other channel, and off the unpatched unity that made a phantom kit.
function studioDrumsLivePlan() {
	var routing = (typeof studioEngineAppRouting === 'function')
		? studioEngineAppRouting('drums', true) : [];
	if (!routing.length) { return null; }
	return { kit: studioDrums.kit, length: 1, loop: 0, steps: {}, routing: routing };
}

// Monitor is what keeps the engine's output open after a pad: a monitored kit
// is listened to, an unmonitored one is only being auditioned.
function studioDrumsLiveMonitored() {
	if (typeof studioMonitoredChannels !== 'function' || typeof studioChannelInput !== 'function') { return false; }
	var found = false;
	studioMonitoredChannels().forEach(function (ch) {
		var plug = studioChannelInput(ch);
		if (plug && String(plug['app'] || '') === 'drums') { found = true; }
	});
	return found;
}

function studioDrumsLiveCancelIdle() {
	if (studioDrumsLive.timer) { clearTimeout(studioDrumsLive.timer); studioDrumsLive.timer = 0; }
}

// A monitored kit stays open. An unmonitored one keeps the output for the next
// pad, then releases it after a quiet spell.
function studioDrumsLiveArmIdle() {
	studioDrumsLiveCancelIdle();
	if (studioDrumsLiveMonitored()) { return; }
	studioDrumsLive.timer = setTimeout(function () {
		studioDrumsLive.timer = 0;
		studioDrumsLiveClose();
	}, studioDrumsLiveIdleMs);
}

function studioDrumsLiveDone(opened) {
	var callbacks = studioDrumsLive.callbacks || [];
	studioDrumsLive.callbacks = [];
	studioDrumsLive.state = opened ? 'open' : 'closed';
	if (opened) { studioDrumsLive.failed = false; }
	callbacks.forEach(function (cb) { if (typeof cb === 'function') { cb(opened); } });
	if (!opened) { return; }
	if (studioDrumsLive.closePending) { studioDrumsLive.closePending = false; studioDrumsLiveClose(); }
	else { studioDrumsLiveArmIdle(); }
}

function studioDrumsLiveOpen(done) {
	if (studioDrumsLive.state === 'open') { if (typeof done === 'function') { done(true); } return; }
	if (studioDrumsLive.state === 'opening') {
		if (typeof done === 'function') { studioDrumsLive.callbacks.push(done); }
		return;
	}
	var plan = studioDrumsLivePlan();
	if (!plan) { if (typeof done === 'function') { done(false); } return; }
	studioDrumsLive.state = 'opening';
	studioDrumsLive.callbacks = (typeof done === 'function') ? [done] : [];
	studioDrumsLiveCancelIdle();
	// The live kit rides the same rack and output cords the transport uses, so a
	// stopped-transport pad sounds through the channel strips, the sends and the
	// master chain exactly as playback would.
	var fields = { action: 'open', drums_json: JSON.stringify(plan) };
	if (typeof studioEngineMasterList === 'function') {
		var master = studioEngineMasterList();
		if (master.length) { fields.master_json = JSON.stringify(master); }
	}
	if (typeof studioEngineMasterValues === 'function') {
		var values = studioEngineMasterValues();
		if (values.length) { fields.master_values_json = JSON.stringify(values); }
	}
	if (typeof studioEngineSends === 'function') {
		fields.sends_json = JSON.stringify(studioEngineSends());
	}
	$.ajax({
		url: '/manager/studio/drums',
		type: 'POST',
		data: fields,
		dataType: 'json',
		success: function (answer) {
			studioDrumsLiveDone(!!answer && answer.ok === true && answer.live === 'open');
		},
		error: function () { studioDrumsLiveDone(false); }
	});
}

// The engine refused the device, or an open never answered: the kit has no live
// session until the sound choice or a Monitor change tries again. With no engine
// the browser graph stands in; with one, the refusal is surfaced and the kit is
// never sounded in the browser.
function studioDrumsLiveFail() {
	studioDrumsLive.failed = true;
	studioDrumsLive.state = 'closed';
	studioDrumsLive.callbacks = [];
	studioDrumsLiveCancelIdle();
	if (typeof studioApplyMonitor === 'function') { studioApplyMonitor(); }
}

function studioDrumsLiveClose() {
	studioDrumsLiveCancelIdle();
	if (studioDrumsLive.state === 'opening') { studioDrumsLive.closePending = true; return; }
	if (studioDrumsLive.state === 'closed') { return; }
	studioDrumsLive.state = 'closed';
	// Fire and forget: close is idempotent, and an answer nobody reads cannot
	// leave the page waiting on a device that is already being released.
	$.ajax({ url: '/manager/studio/drums', type: 'POST', data: { action: 'close' }, dataType: 'json' });
}

// A pad on a stopped transport is the same `hit` edge the song uses. The first
// one opens the session; a stale session (the engine released it on an idle
// timer of its own) is reopened once, and only then does the browser stand in.
function studioDrumsLiveHit(voice, percent, retried) {
	if (!studioDrumsLiveWanted()) { studioDrumsAuditionFallback(voice, percent); return; }
	// An unpatched kit has no strip to render on: the browser is silent too, so
	// there is no session worth opening.
	if (studioDrumsLive.state !== 'open' && !studioDrumsLivePlan()) {
		studioDrumsAuditionFallback(voice, percent);
		return;
	}
	if (studioDrumsLive.state !== 'open') {
		studioDrumsLiveOpen(function (opened) {
			if (!opened) { studioDrumsLiveFail(); studioDrumsAuditionFallback(voice, percent); return; }
			if (!studioDrumsLiveWanted()) { studioDrumsAuditionFallback(voice, percent); return; }
			studioDrumsLivePost(voice, percent, retried);
		});
		return;
	}
	studioDrumsLivePost(voice, percent, retried);
}

function studioDrumsLivePost(voice, percent, retried) {
	$.ajax({
		url: '/manager/studio/drums',
		type: 'POST',
		data: { action: 'hit', voice: voice, velocity: percent },
		dataType: 'json',
		success: function (answer) {
			if (answer && answer.ok === true) { studioDrumsLiveArmIdle(); return; }
			if (!retried) { studioDrumsLive.state = 'closed'; studioDrumsLiveHit(voice, percent, true); return; }
			studioDrumsLiveFail();
			studioDrumsLiveRefused(voice, percent, answer && answer.error);
		},
		error: function (xhr) {
			if (!retried) { studioDrumsLive.state = 'closed'; studioDrumsLiveHit(voice, percent, true); return; }
			studioDrumsLiveFail();
			studioDrumsLiveRefused(voice, percent, xhr && xhr.responseJSON && xhr.responseJSON.error);
		}
	});
}

// A live refusal is surfaced, never re-voiced in the browser while an engine
// exists. Without an engine the browser voice still stands in for the hit.
function studioDrumsLiveRefused(voice, percent, message) {
	if (studioDrumsEngineAvailable()) { studioDrumsLiveError(message); return; }
	studioDrumsAuditionFallback(voice, percent);
}

// The sound that has nowhere else to go: the transport if it took the clock
// while the device was opening, an audible error if the engine refused and this
// machine has one, otherwise the browser voice for this one hit.
function studioDrumsAuditionFallback(voice, percent, message) {
	if (studioDrumsEngineAvailable()) {
		if (mixer && mixer['time'] && mixer['time']['engine_transport']) { studioDrumsEngineHit(voice, percent); }
		else { studioDrumsLiveError(message); }
		return;
	}
	studioDrumsPlay(voice, null, percent / 100);
}

// Monitor and the sound choice tell the live kit where the kit is heard. A
// person's press retries after a failure; a monitor on the drums keeps the
// engine's output open, and letting go starts the idle release. An audition
// with no monitor keeps the output for the next pad, then releases it.
function studioDrumsLiveSync(from_user) {
	if (from_user) { studioDrumsLive.failed = false; }
	if (!studioDrumsLiveWanted()) { studioDrumsLive.closePending = false; studioDrumsLiveClose(); return; }
	if (studioDrumsLiveMonitored()) {
		studioDrumsLiveCancelIdle();
		studioDrumsLiveOpen();
		return;
	}
	if (studioDrumsLive.state === 'open') { studioDrumsLiveArmIdle(); }
}

// Whether the engine can sound the kit at all: the backend is the engine and
// its socket answered. A saved choice cannot override this.
function studioDrumsEngineAvailable() {
	return (typeof studioAudioBackend === 'function' && studioAudioBackend() === 'engine')
		&& (typeof studioEngineAvailable === 'undefined' || studioEngineAvailable !== false);
}

// The transport module asks this before it sends the chart. When the engine
// exists it always plays the kit; only a machine with no engine leaves the kit
// to the browser.
function studioDrumsEngineChosen() {
	return studioDrumsEngineAvailable();
}

// A mapped key, a MIDI note, the voice's own name button, a step or the velocity
// menu: one entry point, so recording and auditioning cannot disagree. The
// velocity is a percent (1..100); the play path takes the 0..1 fraction.
function studioDrumsTrigger(voice, velocity, record) {
	var ctx = studioDrumsBus();
	if (!ctx || !studioDrums.steps[voice]) { return; }
	var percent = Math.max(1, Math.min(100, Math.round(velocity || 0)));
	var step = studioDrumsCurrentStep();
	// While the engine plays the transport it also plays the kit. With the
	// transport stopped the engine's live kit is the kit's home, so a pad sounds
	// on the UM2 rather than the browser's default sink; the browser buffer
	// stands in only when the panel chose it or no engine is available.
	if (typeof studioPlayerDrumsWanted === 'function' && studioPlayerDrumsWanted()) {
		studioDrumsPlay(voice, null, percent / 100);
	} else if (studioDrums.sound === 'engine' && mixer && mixer['time'] && mixer['time']['engine_transport']) {
		studioDrumsEngineHit(voice, percent);
	} else if (studioDrumsEngineChosen() && studioDrumsLiveWanted()) {
		studioDrumsLiveHit(voice, percent);
	} else if (studioDrumsEngineAvailable()) {
		// The engine exists but the live kit is not open (a refusal or a role
		// that owns the output): say so rather than sound the pad in the browser.
		studioDrumsLiveError('');
	} else {
		studioDrumsPlay(voice, ctx.currentTime + 0.008, percent / 100);
	}
	if (record !== false && studioDrumsRecording()) {
		studioDrums.steps[voice][step] = percent;
		studioDrumsRenderSteps(voice);
		studioDrumsSaver();
	}
	studioDrumsHighlightStep(studioDrums.running ? step : -1);
}

// ---- the scheduler --------------------------------------------------------

// Where the transport is now, in song seconds. The browser clock's own segment
// is the most precise source (it is what the takes and clicks are placed on);
// when a native engine owns the clock, the projected engine clock is, so the
// browser's drums are scheduled on the engine's grid rather than beside it.
function studioDrumsPosition() {
	if (mixer && mixer['time'] && mixer['time']['engine_transport']) {
		return studioDrumsSongPosition();
	}
	var ctx = studioAudio.ctx;
	var seg = studioAudio.playSeg;
	if (ctx && seg) { return seg.pos0 + (ctx.currentTime - seg.ctx0); }
	return studioKnobNumber(mixer && mixer['time'] ? mixer['time']['position'] : 0, 0);
}

// The next step boundary at or after a song position. Step k is the chart's
// pattern on the absolute sixteenth `k*stepDur`: step 0 sits on song frame 0,
// so every bar line is a whole number of steps and the drums stay under the
// metronome's beat, which is four steps wide.
function studioDrumsBoundary(pos, stepDur) {
	if (!(stepDur > 0)) { return { index: 0, pos: 0 }; }
	var index = Math.ceil((pos - 1e-6) / stepDur);
	if (!isFinite(index) || index < 0) { index = 0; }
	return { index: index, pos: index * stepDur };
}

// Point the scheduling cursor at the absolute grid, from a song position.
function studioDrumsAnchorGrid(pos, stepDur) {
	var edge = studioDrumsBoundary(pos, stepDur);
	studioDrums.schedIndex = edge.index;
	studioDrums.nextPos = edge.pos;
	var seg = studioDrums.seg;
	studioDrums.nextTime = seg ? studioTimeAt(edge.pos, seg.pos0, seg.ctx0) : 0;
}

function studioDrumsTransport(on) {
	if (on) {
		var ctx = studioDrumsBus();
		if (!ctx) { return; }
		var bpm = studioKnobNumber(mixer['time']['bpm'], 120) || 120;
		studioDrums.running = true;
		studioDrums.done = false;
		studioDrums.stepDur = 60 / bpm / 4;
		// The chart is scheduled through the same segment the click and the takes
		// use, so a loop wrap is a new piece of the same song grid.
		var pos = studioDrumsPosition();
		studioDrums.seg = studioSegmentFrom(pos, ctx.currentTime);
		studioDrumsAnchorGrid(pos, studioDrums.stepDur);
		if (!studioDrums.timer) { studioDrums.timer = setInterval(studioDrumsSchedule, 25); }
		studioDrumsSchedule();
		return;
	}
	studioDrums.running = false;
	studioDrums.done = false;
	studioDrums.nextTime = 0;
	studioDrums.nextPos = 0;
	studioDrums.schedIndex = 0;
	studioDrums.seg = null;
	studioDrums.step = 0;
	if (studioDrums.timer) { clearInterval(studioDrums.timer); studioDrums.timer = 0; }
	studioDrumsStopSources();
	studioDrumsHighlightStep(-1);
}

function studioDrumsSchedule() {
	if (!studioDrums.running) { return; }
	var status = mixer && mixer['time'] ? mixer['time']['status'] : 'stop';
	if (status !== 'play' && status !== 'record') { studioDrumsTransport(false); return; }
	var ctx = studioDrumsBus();
	if (!ctx) { return; }
	var bpm = studioKnobNumber(mixer['time']['bpm'], 120) || 120;
	var stepDur = 60 / bpm / 4;
	var steps = studioDrums.lengthSteps || 16;
	var posNow = studioDrumsPosition();
	var now = ctx.currentTime;
	// The engine schedules the chart on its own clock while it owns the
	// transport and the panel chose the engine; the browser must not play a
	// second copy. With the browser chosen, this scheduler keeps the beat and
	// the highlight follows it, exactly as it did before the engine existed.
	if (mixer['time']['engine_transport'] && studioDrumsEngineChosen()) {
		studioDrums.stepDur = stepDur;
		studioDrumsHighlightEngineStep(stepDur, steps);
		return;
	}
	var tempoChanged = (studioDrums.stepDur !== stepDur);
	studioDrums.stepDur = stepDur;
	var seg = studioDrums.seg;
	if (!seg) { seg = studioSegmentFrom(posNow, now); studioDrums.seg = seg; }
	// A tempo change, a seek, or the engine handing the clock back re-reads the
	// grid at the playhead. A loop wrap does not: the scheduling cursor has
	// already walked into the next pass, so its steps keep their places.
	var ahead = (now < seg.ctx0 - 1e-9);
	var expected = seg.pos0 + (now - seg.ctx0);
	if (tempoChanged || posNow + 1e-6 < seg.pos0 || posNow >= seg.pos1 - 1e-9
		|| (!ahead && Math.abs(posNow - expected) > 0.2)) {
		seg = studioSegmentFrom(posNow, now);
		studioDrums.seg = seg;
		studioDrumsAnchorGrid(posNow, stepDur);
	}
	// Place every sixteenth whose own time falls inside the lookahead window.
	var horizon = now + 0.1;
	var guard = 0;
	while (guard++ < 256) {
		seg = studioDrums.seg;
		if (!seg) { break; }
		if (studioDrums.nextPos >= seg.pos1) {
			if (seg.nextPos === null) { break; }
			var next_ctx0 = seg.ctx0 + (seg.pos1 - seg.pos0);
			seg = studioSegmentFrom(seg.nextPos, next_ctx0);
			studioDrums.seg = seg;
			studioDrumsAnchorGrid(seg.pos0, stepDur);
			continue;
		}
		var when = studioTimeAt(studioDrums.nextPos, seg.pos0, seg.ctx0);
		if (when >= horizon) { break; }
		var step = ((studioDrums.schedIndex % steps) + steps) % steps;
		// a stalled timer can leave a beat in the past: skip it alone, the grid
		// is absolute so the next one keeps its own place
		if (when >= now - 0.02) {
			studioDrumsPlayRow(step, when);
		}
		studioDrums.schedIndex += 1;
		studioDrums.nextPos += stepDur;
		studioDrums.nextTime = studioTimeAt(studioDrums.nextPos, seg.pos0, seg.ctx0);
		if (!studioDrums.loop && ((studioDrums.schedIndex % steps) + steps) % steps === 0) {
			studioDrums.done = true;
			break;
		}
	}
	if (studioDrums.done) {
		studioDrums.running = false;
		if (studioDrums.timer) { clearInterval(studioDrums.timer); studioDrums.timer = 0; }
		studioDrumsHighlightStep(-1);
		return;
	}
	studioDrums.step = ((Math.floor(posNow / stepDur) % steps) + steps) % steps;
	studioDrumsHighlightStep(studioDrums.step);
}

function studioDrumsPlayRow(step, when) {
	studioDrumsVoices().forEach(function (v) {
		if (studioDrums.muted[v.name]) { return; }
		var value = (studioDrums.steps[v.name] || [])[step] || 0;
		if (!value) { return; }
		studioDrumsPlay(v.name, when, value / 100);
	});
}

function studioDrumsHighlightStep(step) {
	var row = studioDom('#studio_drums .studio_drums_row');
	row.find('.studio_drums_step').removeClass('studio_drums_playing');
	if (step >= 0) {
		row.find('.studio_drums_step[data-step="' + step + '"]').addClass('studio_drums_playing');
	}
}

// The engine plays the chart on the song's absolute sixteenth grid, and the
// projected engine clock is the same clock the sound is on, so the highlight is
// the step being heard, including after a seek or a loop wrap.
function studioDrumsHighlightEngineStep(stepDur, steps) {
	var pos = studioDrumsSongPosition();
	var step = Math.floor(pos / stepDur) % steps;
	studioDrumsHighlightStep(((step % steps) + steps) % steps);
}

// ---- the key map ----------------------------------------------------------

function studioDrumsVoiceForKey(key) {
	key = String(key || '').toLowerCase();
	var found = '';
	studioDrumsVoices().forEach(function (v) {
		if (studioDrums.keys[v.name] === key) { found = v.name; }
	});
	return found;
}

function studioDrumsVoiceForNote(note) {
	var found = '';
	studioDrumsVoices().forEach(function (v) {
		if (parseInt(v.note, 10) === parseInt(note, 10)) { found = v.name; }
	});
	return found;
}

function studioDrumsAssignKey(voice, key) {
	key = String(key || '').toLowerCase();
	if (key.length !== 1) { return; }
	studioDrumsVoices().forEach(function (v) {
		if (studioDrums.keys[v.name] === key) { delete studioDrums.keys[v.name]; }
	});
	studioDrums.keys[voice] = key;
	studioDrumsRender();
}

$(document).on('click', '.studio_drums_key', function (e) {
	e.preventDefault();
	var voice = $(this).attr('data-voice');
	studioDrums.learn = (studioDrums.learn === voice) ? null : voice;
	studioDom('.studio_drums_key').attr('aria-pressed', 'false');
	if (studioDrums.learn) { $(this).attr('aria-pressed', 'true'); }
	studioDrumsFocusState();
});

$(document).on('click', '.studio_drums_voice', function (e) {
	e.preventDefault();
	var voice = $(this).attr('data-voice');
	var cursor = studioDrumsCursor();
	studioDrumsTrigger(voice, 80, false);
	// The row button is the tone's own name; land the cursor on it so the
	// arrows continue through that tone's beats.
	if (cursor) { studioDrumsCursorSet(voice, cursor.step); }
});

$(document).on('click', '.studio_drums_lamp', function (e) {
	e.preventDefault();
	var voice = $(this).attr('data-voice');
	studioDrums.muted[voice] = !studioDrums.muted[voice];
	studioDrumsRender();
	studioDrumsSaver();
});

$(document).on('click', '.studio_drums_step', function (e) {
	e.preventDefault();
	var voice = $(this).attr('data-voice');
	var step = parseInt($(this).attr('data-step'), 10) || 0;
	// A click is also where the arrow keys start from, so the grid and the
	// keyboard agree about the cell the person means.
	studioDrumsCursorSet(voice, step);
	if (!studioDrums.steps[voice]) { return; }
	var current = studioDrums.steps[voice][step] || 0;
	// A plain click places a beat at 70; Shift places a full accent at 100.
	// Either click removes a beat that is already there.
	studioDrums.steps[voice][step] = current ? 0 : (e.shiftKey ? 100 : 70);
	studioDrumsRenderSteps(voice);
	if (studioDrums.steps[voice][step]) { studioDrumsTrigger(voice, studioDrums.steps[voice][step], false); }
	studioDrumsSaver();
});

// ---- a beat's velocity ----------------------------------------------------

function studioDrumsMenuClose() {
	studioDom('#studio_drums_velocity').remove();
}

// The card is placed at the pointer and kept inside the window on every side.
function studioDrumsMenuPlace(menu, x, y) {
	var width = menu.outerWidth() || 148;
	var height = menu.outerHeight() || 60;
	var viewW = window.innerWidth || document.documentElement.clientWidth || 0;
	var viewH = window.innerHeight || document.documentElement.clientHeight || 0;
	var left = Math.max(4, Math.min(x, viewW - width - 4));
	var top = Math.max(4, Math.min(y, viewH - height - 4));
	menu.css({ left: left + 'px', top: top + 'px' });
}

// A placed beat carries a velocity from 10 to 100. The card stays open while
// the person taps it, so a beat can be tuned by ear in one visit.
function studioDrumsVelocityMenu(voice, step, x, y) {
	studioDrumsMenuClose();
	var value = (studioDrums.steps[voice] || [])[step] || 0;
	var menu = $('<div class="studio_menu studio_drums_velocity" id="studio_drums_velocity"></div>')
		.attr('data-voice', voice)
		.attr('data-step', step);
	$('<div class="studio_menu_head"></div>').text(studioDrumsVoiceLabel(voice)).appendTo(menu);
	var row = $('<div class="studio_menu_velocity"></div>').appendTo(menu);
	$('<button type="button" class="hover" data-delta="-10"></button>')
		.attr('aria-label', studioDrumsText('Softer'))
		.attr('title', studioDrumsText('Softer'))
		.text('\u2212')
		.appendTo(row);
	$('<span></span>').attr('data-value', '1').text(String(value)).appendTo(row);
	$('<button type="button" class="hover" data-delta="10"></button>')
		.attr('aria-label', studioDrumsText('Harder'))
		.attr('title', studioDrumsText('Harder'))
		.text('+')
		.appendTo(row);
	$('body').append(menu);
	studioDrumsMenuPlace(menu, x, y);
}

// Right-click opens the menu on a placed beat only; an empty step has no
// velocity, so the browser's own menu stands there.
$(document).on('contextmenu', '.studio_drums_step', function (e) {
	var voice = $(this).attr('data-voice');
	var step = parseInt($(this).attr('data-step'), 10) || 0;
	var value = (studioDrums.steps[voice] || [])[step] || 0;
	if (!value) { return; }
	e.preventDefault();
	studioDrumsVelocityMenu(voice, step, e.clientX, e.clientY);
});

$(document).on('click', '#studio_drums_velocity button', function (e) {
	e.preventDefault();
	var menu = studioDom('#studio_drums_velocity');
	if (!menu.length) { return; }
	var voice = menu.attr('data-voice');
	var step = parseInt(menu.attr('data-step'), 10) || 0;
	var delta = parseInt($(this).attr('data-delta'), 10) || 0;
	if (!studioDrums.steps[voice]) { return; }
	var value = Math.max(10, Math.min(100, (studioDrums.steps[voice][step] || 0) + delta));
	studioDrums.steps[voice][step] = value;
	studioDrumsRenderSteps(voice);
	menu.find('[data-value]').text(String(value));
	studioDrumsTrigger(voice, value, false);
	studioDrumsSaver();
});

// The next press elsewhere, Escape, a scroll or a cleared chart closes it.
$(document).on('pointerdown', function (e) {
	if (!$(e.target).closest('#studio_drums_velocity').length) { studioDrumsMenuClose(); }
});

$(document).on('keydown', function (e) {
	if (e.key === 'Escape') { studioDrumsMenuClose(); }
});

document.addEventListener('scroll', studioDrumsMenuClose, true);

$(document).on('change', '#studio_drums_kit', function () {
	studioDrums.kit = studioDrumsKitName($(this).val());
	// The rendered buffers belong to the old kit; build the new set and let the
	// build token drop anything the old render still has in flight.
	studioDrums.buffers = {};
	studioDrums.buildState = 'idle';
	if (studioDrums.ctx) { studioDrumsBuild(studioDrums.ctx); }
	studioDrumsRender();
	studioDrumsSaver();
	// A live kit already open is the old kit; re-open it on the new one so the
	// next pad is the sound the person just chose.
	if (studioDrumsLive.state === 'open') {
		studioDrumsLive.state = 'closed';
		studioDrumsLiveOpen();
	}
});

// The choice is saved and also sent as a plan update, so a running engine
// learns at once whether it should sound the kit or leave it to the browser.
$(document).on('change', '#studio_drums_sound', function () {
	studioDrums.sound = ($(this).val() === 'browser') ? 'browser' : 'engine';
	if (studioDrumsEngineAvailable()) { studioDrums.sound = 'engine'; }
	studioDrumsRender();
	// A live switch moves the sounding chart. The browser scheduler has been
	// paused behind the engine's (or never started for this choice), so
	// re-anchor it from now when it takes over.
	if (mixer && mixer['time'] && mixer['time']['engine_transport']
		&& (mixer['time']['status'] == 'play' || mixer['time']['status'] == 'record')) {
		studioDrumsTransport(false);
		if (studioDrums.sound === 'browser') { studioDrumsTransport(true); }
	}
	// Browser closes the live kit at once; Engine opens it again when a Monitor
	// is on the drums. Either way the browser graph and the engine never sound
	// the same kit.
	if (typeof studioDrumsLiveSync === 'function') { studioDrumsLiveSync(false); }
	// The Monitor split is what decides whether the browser graph is heard: a
	// switch to Browser must hand the channel's In tap back, and Engine must
	// take it away.
	if (typeof studioApplyMonitor === 'function') { studioApplyMonitor(); }
	studioDrumsSaver();
});

// Choosing a named player moves Style to that player's own setting; a style
// chosen afterwards overrides it. Both are saved and sent as a plan update,
// so a running engine hears the change on the next step.
$(document).on('change', '#studio_drums_player', function () {
	studioDrums.player = studioDrumsPlayerName($(this).val());
	var player = studioDrumsPlayerEntry(studioDrums.player);
	if (player && player.style) { studioDrums.style = studioDrumsStyleName(player.style); }
	studioDrumsRender();
	studioDrumsSaver();
});

$(document).on('change', '#studio_drums_style', function () {
	studioDrums.style = studioDrumsStyleName($(this).val());
	studioDrumsRender();
	studioDrumsSaver();
});

$(document).on('change', '#studio_drums_loop', function () {
	studioDrums.loop = $(this).prop('checked');
	studioDrumsSaver();
});

$(document).on('click', '#studio_drums_clear', function (e) {
	e.preventDefault();
	studioDrumsMenuClose();
	studioDrumsVoices().forEach(function (v) {
		studioDrums.steps[v.name] = studioDrumsZeroRow(studioDrums.lengthSteps);
	});
	studioDrumsRender();
	studioDrumsSaver();
});

// ---- the chart length -----------------------------------------------------

$(document).on('click', '#studio_drums_bar_add', function (e) {
	e.preventDefault();
	studioDrumsChangeLength(16);
});

$(document).on('click', '#studio_drums_bar_remove', function (e) {
	e.preventDefault();
	studioDrumsChangeLength(-16);
});

$(document).on('click', '#studio_drums_beat_add', function (e) {
	e.preventDefault();
	studioDrumsChangeLength(4);
});

$(document).on('click', '#studio_drums_beat_remove', function (e) {
	e.preventDefault();
	studioDrumsChangeLength(-4);
});

// ---- the saved loop library ----------------------------------------------

// The library is a plain array published by the panel and persisted in the
// drum_loops app setting. It is shared by the panel's list and the track menu.
function studioDrumsLoopLibrary() {
	var library = window.jawnos_studio_drum_loops;
	if (!library || typeof library.length !== 'number') {
		library = [];
		window.jawnos_studio_drum_loops = library;
	}
	return library;
}

function studioDrumsLoopPersist() {
	studioSaveSettings([{ setting: 'drum_loops', value: JSON.stringify(studioDrumsLoopLibrary()) }]);
}

function studioDrumsLoopOptions() {
	var select = studioDom('#studio_drums_loops');
	if (!select.length) { return; }
	var chosen = select.val();
	select.empty();
	select.append($('<option></option>').attr('value', '').text(studioDrumsText('No saved loop')));
	studioDrumsLoopLibrary().forEach(function (item, index) {
		if (!item || !item.name) { return; }
		select.append($('<option></option>').attr('value', String(index)).text(item.name));
	});
	if (chosen !== null && chosen !== undefined && select.find('option[value="' + chosen + '"]').length) {
		select.val(chosen);
	}
}

function studioDrumsChosenLoop() {
	var select = studioDom('#studio_drums_loops');
	if (!select.length) { return null; }
	var index = parseInt(select.val(), 10);
	var library = studioDrumsLoopLibrary();
	if (!(index >= 0) || !library[index]) { return null; }
	return library[index];
}

// A saved loop is the pattern alone: the name, the kit, the length and a deep
// copy of every row. Editing the chart afterwards cannot change it.
function studioDrumsSaveLoop() {
	var name = String(studioDom('#studio_drums_save_name').val() || '').trim();
	if (!name) { return false; }
	var steps = {};
	studioDrumsVoices().forEach(function (v) {
		steps[v.name] = (studioDrums.steps[v.name] || []).slice(0, studioDrums.lengthSteps);
	});
	var library = studioDrumsLoopLibrary();
	library.push({ name: name, kit: studioDrums.kit, length: studioDrums.lengthSteps, steps: steps });
	studioDrumsLoopPersist();
	studioDrumsLoopOptions();
	studioDom('#studio_drums_loops').val(String(library.length - 1));
	return true;
}

function studioDrumsLoadLoop() {
	var item = studioDrumsChosenLoop();
	if (!item) { return false; }
	studioDrums.lengthSteps = studioDrumsNormaliseLength(item.length);
	var saved = item.steps || {};
	studioDrumsVoices().forEach(function (v) {
		var row = saved[v.name] || [];
		var steps = studioDrumsZeroRow(studioDrums.lengthSteps);
		for (var i = 0; i < studioDrums.lengthSteps && i < row.length; i++) {
			var value = parseInt(row[i], 10);
			steps[i] = (value > 0) ? Math.min(100, value) : 0;
		}
		studioDrums.steps[v.name] = steps;
	});
	// A loop saved with a kit this build does not have falls back to Acoustic.
	var kit = studioDrumsKitName(item.kit);
	if (kit !== studioDrums.kit) {
		studioDrums.kit = kit;
		studioDrums.buffers = {};
		studioDrums.buildState = 'idle';
		if (studioDrums.ctx) { studioDrumsBuild(studioDrums.ctx); }
	}
	studioDrumsRender();
	studioDrumsSaver();
	return true;
}

function studioDrumsDeleteLoop() {
	var select = studioDom('#studio_drums_loops');
	var index = parseInt(select.val(), 10);
	var library = studioDrumsLoopLibrary();
	if (!(index >= 0) || !library[index]) { return false; }
	library.splice(index, 1);
	studioDrumsLoopPersist();
	studioDrumsLoopOptions();
	return true;
}

$(document).on('click', '#studio_drums_save_loop', function (e) {
	e.preventDefault();
	studioDrumsSaveLoop();
});

$(document).on('click', '#studio_drums_load_loop', function (e) {
	e.preventDefault();
	studioDrumsLoadLoop();
});

$(document).on('click', '#studio_drums_delete_loop', function (e) {
	e.preventDefault();
	studioDrumsDeleteLoop();
});

// ---- a saved loop as a take ----------------------------------------------

// The kit buffers an offline render needs. The live kit is kept as rendered;
// another kit is built into a throwaway set, so the panel's kit never changes.
function studioDrumsOfflineBuffers(kit, rate) {
	return new Promise(function (resolve) {
		var voices = studioDrumsVoices();
		if (!voices.length) { resolve({}); return; }
		if (kit === studioDrums.kit) {
			var live = function () {
				if (studioDrums.buildState !== 'ready' || studioDrums.builtKit !== kit) { return false; }
				resolve(studioDrums.buffers || {});
				return true;
			};
			if (live()) { return; }
			if (studioDrums.buildState === 'idle') {
				var ctx = studioContext();
				if (!ctx) { resolve({}); return; }
				studioDrumsBuild(ctx);
			}
			var tries = 0;
			var timer = setInterval(function () {
				tries++;
				if (live() || studioDrums.buildState === 'unsupported' || tries > 400) {
					clearInterval(timer);
					resolve(studioDrums.buffers || {});
				}
			}, 25);
			return;
		}
		var Ctor = window.OfflineAudioContext || window.webkitOfflineAudioContext;
		if (!Ctor) { resolve({}); return; }
		var out = {};
		var pending = voices.length;
		var done = function (name, buffer) {
			if (buffer) { out[name] = buffer; }
			pending--;
			if (pending <= 0) { resolve(out); }
		};
		voices.forEach(function (v) {
			var spec = studioDrumsVoiceSpec(kit, v.name);
			var off;
			try { off = new Ctor(1, Math.ceil(rate * (spec.length || 0.6)), rate); }
			catch (e) { done(v.name, null); return; }
			studioDrumsRenderVoice(off, kit, v.name);
			var rendering;
			try { rendering = off.startRendering(); }
			catch (e) { done(v.name, null); return; }
			if (rendering && rendering.then) {
				rendering.then(function (buffer) { done(v.name, buffer); })
					.catch(function () { done(v.name, null); });
			}
			else {
				off.oncomplete = function (event) { done(v.name, event.renderedBuffer); };
			}
		});
	});
}

// Render a saved pattern offline at the transport tempo, then place it on a
// loop track as an ordinary looping take carrying its own WAV blob.
function studioDrumsInsertLoop(ch, at, item) {
	ch = String(ch);
	if (!item || !item.name) { return null; }
	var m = mixer[ch];
	if (!m || !m.media) { return null; }
	var length = studioDrumsNormaliseLength(item.length);
	var bpm = studioKnobNumber(mixer['time'] && mixer['time']['bpm'], 120) || 120;
	var stepDur = 60 / bpm / 4;
	var duration = length * stepDur;
	var ctx = studioContext();
	var rate = (ctx && ctx.sampleRate) || 44100;
	var kit = studioDrumsKitName(item.kit);
	var Ctor = window.OfflineAudioContext || window.webkitOfflineAudioContext;
	if (!Ctor) { return null; }
	return studioDrumsOfflineBuffers(kit, rate).then(function (kitBuffers) {
		var off;
		try { off = new Ctor(2, Math.ceil(rate * duration), rate); }
		catch (e) { return null; }
		var steps = item.steps || {};
		studioDrumsVoices().forEach(function (v) {
			var buffer = kitBuffers[v.name];
			if (!buffer) { return; }
			var row = steps[v.name] || [];
			for (var i = 0; i < length && i < row.length; i++) {
				var value = parseInt(row[i], 10) || 0;
				if (value <= 0) { continue; }
				var src = off.createBufferSource();
				var gain = off.createGain();
				src.buffer = buffer;
				gain.gain.value = Math.min(1, value / 100);
				src.connect(gain);
				gain.connect(off.destination);
				src.start(i * stepDur);
			}
		});
		var rendering;
		try { rendering = off.startRendering(); }
		catch (e) { return null; }
		return new Promise(function (resolve) {
			var finish = function (buffer) {
				resolve(buffer ? studioDrumsLoopTake(ch, at, buffer) : null);
			};
			if (rendering && rendering.then) {
				rendering.then(finish).catch(function () { finish(null); });
			}
			else {
				off.oncomplete = function (event) { finish(event.renderedBuffer); };
			}
		});
	}).catch(function () { return null; });
}

// The take is the same shape a recording produces, so the rest of the timeline
// treats it as any other clip: it draws, loops and uploads through studioSave.
function studioDrumsLoopTake(ch, at, buffer) {
	var m = mixer[ch];
	if (!m || !m.media) { return null; }
	if (!m.media.out) { m.media.out = []; }
	var wav = studioBufferToWav(buffer);
	// A 600-bucket waveform from channel 0, so the clip draws immediately.
	var peaks = new Float32Array(600);
	var data = buffer.getChannelData(0);
	var stride = Math.max(1, Math.floor(data.length / 600));
	for (var b = 0; b < 600; b++) {
		var peak = 0;
		for (var i = b * stride; i < (b + 1) * stride && i < data.length; i++) {
			var v = Math.abs(data[i]);
			if (v > peak) { peak = v; }
		}
		peaks[b] = peak;
	}
	var el = document.createElement('video');
	el.className = 'studio_video';
	el.style.display = 'none';
	el.preload = 'auto';
	var take = {
		uuid: null,
		startTime: at,
		offset: 0,
		duration: buffer.duration,
		status: 'stop',
		buffer: buffer,
		loop: true,
		encoding: 'audio/wav',
		data: wav,
		src: URL.createObjectURL(wav)
	};
	el.src = take.src;
	studioDom('#studio_track_container').append(el);
	take.track = el;
	take.waveform = peaks;
	if (take.src) { studioWaveformCache[take.src] = peaks; }
	m.media.out.push(take);
	studioReindexTakes(ch);
	mixer['time']['duration'] = Math.max(mixer['time']['duration'] || 0, take.startTime + take.duration);
	studioDrawChannel(ch);
	studioSaver();
	studioTakesChanged();
	return take;
}

// ---- the step grid's arrow keys -------------------------------------------
// The grid takes the arrow keys while the drums panel is the surface in use:
// Left and Right walk the steps, Up and Down change the voice, and Ctrl with
// Up or Down tunes the beat under the cursor. The cursor is a place on the
// grid, not a selection: it never changes what a take or a clip means.

function studioDrumsGridVoices() {
	return studioDrumsVoices().map(function (v) { return v.name; });
}

// The cursor's own cell, clamped to the chart and the voices that exist now.
function studioDrumsCursor() {
	var voices = studioDrumsGridVoices();
	if (!voices.length) { return null; }
	var length = studioDrums.lengthSteps || 16;
	if (!studioDrums.cursor || typeof studioDrums.cursor !== 'object') {
		studioDrums.cursor = { voice: voices[0], step: 0 };
	}
	var vi = voices.indexOf(studioDrums.cursor.voice);
	if (vi < 0) { vi = 0; }
	var step = parseInt(studioDrums.cursor.step, 10) || 0;
	step = Math.max(0, Math.min(length - 1, step));
	studioDrums.cursor = { voice: voices[vi], step: step };
	return { voice: voices[vi], step: step, voices: voices, length: length, index: vi };
}

// Paint the one cursor cell, and bring it into view in the panel's scroll box.
function studioDrumsCursorSet(voice, step) {
	var voices = studioDrumsGridVoices();
	if (!voices.length) { return null; }
	var length = studioDrums.lengthSteps || 16;
	var vi = Math.max(0, voices.indexOf(voice));
	studioDrums.cursor = {
		voice: voices[vi],
		step: Math.max(0, Math.min(length - 1, parseInt(step, 10) || 0))
	};
	var cell = studioDom('#studio_drums .studio_drums_step[data-voice="' + studioDrums.cursor.voice + '"][data-step="' + studioDrums.cursor.step + '"]');
	studioDom('#studio_drums .studio_drums_step').removeClass('studio_drums_cursor').removeAttr('aria-current');
	if (cell.length) {
		cell.addClass('studio_drums_cursor').attr('aria-current', 'true');
		var el = cell[0];
		if (el.scrollIntoView) { el.scrollIntoView({ block: 'nearest', inline: 'nearest' }); }
	}
	return studioDrums.cursor;
}

function studioDrumsGridMove(key) {
	var c = studioDrumsCursor();
	if (!c) { return false; }
	if (key === 'ArrowLeft') { return !!studioDrumsCursorSet(c.voice, c.step - 1); }
	if (key === 'ArrowRight') { return !!studioDrumsCursorSet(c.voice, c.step + 1); }
	if (key === 'ArrowUp') { return !!studioDrumsCursorSet(c.voices[Math.max(0, c.index - 1)], c.step); }
	if (key === 'ArrowDown') { return !!studioDrumsCursorSet(c.voices[Math.min(c.voices.length - 1, c.index + 1)], c.step); }
	return false;
}

// Ctrl+Up/Down tunes the beat under the cursor by ten, inside the ten-to-one-
// hundred range the velocity menu uses. An empty step is placed at seventy on
// the way up, so a beat can be made and tuned in the same visit; there is
// nothing to soften on the way down.
function studioDrumsGridVelocity(delta) {
	var c = studioDrumsCursor();
	if (!c) { return false; }
	var row = studioDrums.steps[c.voice];
	if (!row) { return false; }
	var value = parseInt(row[c.step], 10) || 0;
	if (!value) {
		if (delta < 0) { return true; }
		value = 70;
	}
	else { value = Math.max(10, Math.min(100, value + delta)); }
	row[c.step] = value;
	studioDrumsRenderSteps(c.voice);
	studioDrumsTrigger(c.voice, value, false);
	studioDrumsSaver();
	return true;
}

// Arrow keys walk the grid while the drums panel is the surface the person is
// using; Ctrl with Up or Down tunes the beat under the cursor. Typing and the
// key-learning mode keep every arrow to themselves.
$(document).on('keydown', function (e) {
	if (!studioDom('#studio').is(':visible') || !studioDom('#studio_drums').length) { return; }
	if (!studioDrums.gridFocus || studioDrums.learn || studioDrumsTyping()) { return; }
	if (e.key !== 'ArrowLeft' && e.key !== 'ArrowRight' && e.key !== 'ArrowUp' && e.key !== 'ArrowDown') { return; }
	if (e.metaKey || e.altKey || e.shiftKey) { return; }
	var handled = false;
	if (e.ctrlKey) {
		handled = (e.key === 'ArrowUp' || e.key === 'ArrowDown')
			? studioDrumsGridVelocity(e.key === 'ArrowUp' ? 10 : -10)
			: false;
	}
	else {
		handled = studioDrumsGridMove(e.key);
	}
	if (handled) { e.preventDefault(); e.stopPropagation(); }
});

// The guard that keeps a track name from playing a kick: a mapped key only
// sounds when no text field has focus and Studio was the last window touched.
$(document).on('keydown', function (e) {
	if (e.metaKey || e.ctrlKey || e.altKey) { return; }
	if (!studioDom('#studio').is(':visible') || !studioDom('#studio_drums').length) { return; }
	if (studioDrums.learn) {
		if (e.key === 'Escape') {
			studioDrums.learn = null;
			studioDom('.studio_drums_key').attr('aria-pressed', 'false');
			studioDrumsFocusState();
			e.preventDefault();
			return;
		}
		if (String(e.key || '').length !== 1) { return; }
		studioDrumsAssignKey(studioDrums.learn, e.key);
		studioDrums.learn = null;
		studioDom('.studio_drums_key').attr('aria-pressed', 'false');
		studioDrumsFocusState();
		studioDrumsSaver();
		e.preventDefault();
		return;
	}
	if (studioDrumsTyping() || !studioDrums.focus || e.repeat) { return; }
	// The synth's computer keys own the press while they are on and the synth
	// panel took the last focus; the drum map hands the key back.
	if (typeof jawnosSynth !== 'undefined' && typeof jawnosSynth.keysOn === 'function' && jawnosSynth.keysOn()
		&& typeof jawnosSynth.keysOwned === 'function' && jawnosSynth.keysOwned(e.target)) { return; }
	if (typeof studioSelectedTake !== 'undefined' && studioSelectedTake) { return; }
	var voice = studioDrumsVoiceForKey(e.key);
	if (!voice) { return; }
	studioDrumsTrigger(voice, e.shiftKey ? 100 : 70, true);
	e.preventDefault();
});

// The last pointer press decides which window owns the keys; the panel bar says
// so in words, so a person is never guessing.
$(document).on('pointerdown', function (e) {
	studioDrums.focus = !!$(e.target).closest('#studio').length;
	// The arrows belong to the drums grid only while the panel is the surface
	// being used; a press on the timeline hands them back to whatever it owns.
	studioDrums.gridFocus = !!$(e.target).closest('#studio_drums').length;
	studioDrumsFocusState();
});

$(document).on('focusin', function (e) {
	if ($(e.target).closest('#studio').length) { studioDrums.focus = true; }
	studioDrumsFocusState();
});

// ---- Web MIDI -------------------------------------------------------------

function studioDrumsMidiProbe() {
	var button = studioDom('#studio_drums_midi');
	var state = studioDom('#studio_drums_midi_state');
	if (!navigator.requestMIDIAccess) {
		button.prop('disabled', true);
		state.text(studioDrumsText('Web MIDI is not available in this browser.'));
		return;
	}
	button.prop('disabled', false);
	if (!state.text()) { state.text(studioDrumsText('MIDI ready')); }
}

function studioDrumsMidiConnect() {
	if (!navigator.requestMIDIAccess) { studioDrumsMidiProbe(); return; }
	var state = studioDom('#studio_drums_midi_state');
	state.text(studioDrumsText('Opening MIDI...'));
	navigator.requestMIDIAccess().then(function (access) {
		studioDrums.midi = access;
		studioDrumsMidiList(access);
		access.onstatechange = function () { studioDrumsMidiList(access); };
	}).catch(function (error) {
		state.text(studioDrumsText('MIDI could not be opened.') + (error && error.message ? ' ' + error.message : ''));
	});
}

function studioDrumsMidiList(access) {
	var select = studioDom('#studio_drums_midi_input');
	var state = studioDom('#studio_drums_midi_state');
	var inputs = [];
	access.inputs.forEach(function (input) { inputs.push(input); });
	select.empty();
	select.append($('<option></option>').attr('value', '').text(studioDrumsText('No MIDI input')));
	inputs.forEach(function (input) {
		select.append($('<option></option>').attr('value', input.id).text(input.name || input.id));
		input.onmidimessage = function (event) { studioDrumsMidiMessage(input, event); };
	});
	if (!studioDrums.midiInput || !inputs.some(function (i) { return i.id === studioDrums.midiInput; })) {
		studioDrums.midiInput = inputs.length ? inputs[0].id : '';
	}
	select.val(studioDrums.midiInput);
	select.prop('disabled', !inputs.length);
	state.text(inputs.length
		? studioDrumsText('MIDI notes play these drums; the accent follows velocity.')
		: studioDrumsText('No MIDI input was found.'));
}

function studioDrumsMidiMessage(input, event) {
	if (input.id !== studioDrums.midiInput) { return; }
	var data = event.data;
	if (!data || data.length < 3) { return; }
	if ((data[0] & 0xf0) !== 0x90 || data[2] === 0) { return; }
	var voice = studioDrumsVoiceForNote(data[1]);
	if (!voice) { return; }
	// A note's velocity is 0..127; a beat is a percent, and 1 is the softest hit.
	studioDrumsTrigger(voice, Math.max(1, Math.round(data[2] / 127 * 100)), true);
}

$(document).on('click', '#studio_drums_midi', function (e) {
	e.preventDefault();
	studioDrumsMidiConnect();
});

$(document).on('change', '#studio_drums_midi_input', function () {
	studioDrums.midiInput = $(this).val() || '';
	studioDrumsSaver();
});

// The drum bus follows the selected track, so arming that track captures the
// drums. The selection handlers live in 03_editing.js and 09_pedals.js; this
// one runs after them and only re-routes the recording tap.
$(document).on('click', '.channel, .studio_track_panel', function () {
	studioDrumsRouteSelection();
});

// ---- init -----------------------------------------------------------------

function studioDrumsInit() {
	if (!studioDrumsVoices().length) { return; }
	if (!studioDrums.loaded) { studioDrumsDefaults(); }
	studioDrumsRender();
	studioDrumsLoopOptions();
	studioDrums.focus = !!studioDom('#studio').is(':visible');
	studioDrumsBus();
	studioDrumsMidiProbe();
	studioDrumsGridState();
	studioDrumsFocusState();
}

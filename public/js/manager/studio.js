/* [[js-split]]
   studio.js is part 1. The rest live in studio/ in name order:
     01_transport.js  - input detach, take node/mime, transport helpers, waveform, audio-clock scheduler
     02_canvas.js  - take sync, video preview, waveform canvas drawing
     03_editing.js  - record offset, loop regions, take editing, pointer/selection handlers
     04_knobs.js  - studioInit, knobs and wheel, song save/retrieve
     05_inputs.js  - jog wheel, record/arm/jack/cord, channel select, input grabber, take start/stop
     06_controls.js  - play/stop/time, loop punch-out, transport tick, save/load/import, name/mark/config
     07_layout.js  - per-track panels, hide toggles, floating panels, add/delete tracks, automation
     08_effects.js  - the insert builders (the browser side of docs/studio-effects.md)
     09_pedals.js  - the per-track rack: palette, order, footswitch, remove
     10_master.js  - the mastering chain after the mix, its UI and its song state
     11_drums.js  - the drum machine: voices, one-bar chart, keys, MIDI, routing
     12_export.js - render each track through its output chain and attach it to the song
     13_strip.js  - the channel strip's mute and solo buttons
     14_audio_file.js - encode an AudioBuffer as a 16-bit WAV blob
     15_house_patch.js - the plan's other sources in the input picker: monitor, mute, inserts, bus take
     16_bounce.js  - print a take or a selection through its pedal chain
     17_tools.js   - cursor/select/cut, the cross-lane selection and its actions
     18_note_chart.js - the invisible chart of a recorded take: notes, chroma, key
     19_notes.js   - the note editor: piano roll, notes in beats, velocity lane
     20_media.js   - the Media sheet: every take in the song, its track and time
     21_video_engine.js - the engine preview: the plan/start/stop socket and JVID frames
     22_video_switcher.js - the Video panel: sources and the Cut/Fade/Wipe switch
     23_video_fx.js - the Video panel's per-source FX controls
     24_video_overlay.js - the Video panel's text and icon overlay
     25_ai.js          - the Studio AI panel: chat dock, tool cards, Configure (auto-apply)
     26_sheet.js   - the Sheet dialog: staff notation, guitar chord charts, MusicXML
     12_tuner.js   - the chromatic tuner on Jtune: listening, pitch, note, arrows
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
var mixer = {};
var studio;

// Every Studio window is its OWN session. Its song (`mixer`), transport, channel
// graphs and take list live in a slot keyed by the `.wind` id (`studioWindows`),
// and opening a second window builds a second song rather than replacing the
// first. Only the audio device is shared: one AudioContext, one output bus, the
// sample/library catalogs. The globals `mixer`, `studioAudio`, `studioSongCache`,
// `studioSelectedChannel` and `studioSelectedTake` are the pointers to the
// window in FRONT - the code deep in the DSP reads them, so pressing a window
// makes the one engine follow that window. A window in the back keeps its song,
// graphs and view untouched; its transport is stopped while it is not in front
// (one engine, serialised) and its playhead is kept, so starting it again picks
// up where it left off. The server record is still one song per save: each window
// has its own in-memory song and uuid and only an explicit Save writes the record
// for that window, so two windows cannot overwrite each other until one
// deliberately saves.
var studioWindows = {};
var studioWindowSeeded = false;
var studioWindowCurrent = '';
var studioActiveWindow = '';

// The device and output bus shared by every Studio window. `studioContext()`
// creates them once; each window's `studioAudio` object points at them and owns
// only its own channel graphs and scheduled sources.
var studioShared = { ctx: null, master: null, masterAnalyser: null, masterChain: null };

function studioNewState() {
	return {
		id: '',
		selectedChannel: 1,
		selectedTake: null,
		display: 'time',
		mediaOpen: false,
		scroll: 0,
		mixer: null,
		audio: null,
		songCache: null,
		songWrite: 0
	};
}

function studioWind(el) {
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
	var script = document.currentScript;
	if (script && script.closest) {
		var own = script.closest('.wind');
		if (own) { return $(own); }
	}
	return $();
}

function studioFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="studio"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="studio"]').last();
}

function studioResolveWindow(el) {
	var w = studioWind(el);
	if (w.length) { return w; }
	if (el === undefined && studioWindowCurrent) {
		var current = document.getElementById(studioWindowCurrent);
		if (current) { return $(current); }
	}
	var unready = $('.wind[app="studio"]').filter(function() {
		return $(this).find('[id="studio"]').length && !$(this).data('studio_bound');
	});
	if (unready.length) { return unready.last(); }
	return studioFrontWindow();
}

function studioWindowId(el) {
	var w = studioResolveWindow(el);
	return w.length ? String(w.attr('id') || '') : '';
}

// The first window adopts the old page-wide selection, so a single Studio
// behaves exactly as it did.
function studioWindowSlot(id) {
	id = String(id || '');
	if (!Object.prototype.hasOwnProperty.call(studioWindows, id)) {
		var st = studioNewState();
		if (!studioWindowSeeded) {
			st.selectedChannel = (typeof studioSelectedChannel !== 'undefined') ? studioSelectedChannel : 1;
			st.selectedTake = (typeof studioSelectedTake !== 'undefined') ? studioSelectedTake : null;
			st.display = (mixer && mixer.time && mixer.time.display) ? mixer.time.display : 'time';
			studioWindowSeeded = true;
		}
		st.id = id;
		studioWindows[id] = st;
	}
	return studioWindows[id];
}

function studioView(el) {
	var w = studioResolveWindow(el);
	if (!w.length) { return studioWindowSlot('page'); }
	return studioWindowSlot(String(w.attr('id') || 'page'));
}

function studioWindowBind(win) {
	var w = studioResolveWindow(win);
	studioWindowCurrent = w.length ? String(w.attr('id') || '') : '';
	return w;
}

// One window's live audio objects: its channel graphs, scheduled sources and
// transport segments. The device (`ctx`) and the output bus (`master`, the
// analyser and the mastering chain after it) are the shared ones, so a window's
// racks feed the same speakers. Call `studioContext()` first if you need them
// created.
function studioAudioNew() {
	return {
		ctx: (typeof studioShared !== 'undefined') ? studioShared.ctx : null,
		master: (typeof studioShared !== 'undefined') ? studioShared.master : null,
		masterAnalyser: (typeof studioShared !== 'undefined') ? studioShared.masterAnalyser : null,
		masterChain: (typeof studioShared !== 'undefined') ? studioShared.masterChain : null,
		channels: {}, sources: [], lookahead: (typeof studioAudio !== 'undefined' && studioAudio.lookahead) ? studioAudio.lookahead : 2.0,
		clickStep: (typeof studioAudio !== 'undefined' && studioAudio.clickStep) ? studioAudio.clickStep : 2.0,
		chunk: 1.0, playSeg: null, schedSeg: null, clickSeg: null, clickKey: null,
		engineLatency: (typeof studioAudio !== 'undefined' && studioAudio.engineLatency) ? studioAudio.engineLatency : 0
	};
}

// Remember the live view (the globals the DSP reads) in a window's slot.
function studioWindowRemember(id) {
	var st = studioWindows[String(id || '')];
	if (!st) { return st; }
	if (typeof studioSelectedChannel !== 'undefined') { st.selectedChannel = studioSelectedChannel; }
	if (typeof studioSelectedTake !== 'undefined') { st.selectedTake = studioSelectedTake; }
	if (mixer && mixer.time && mixer.time.display) { st.display = mixer.time.display; }
	if (typeof studioSongCache !== 'undefined') { st.songCache = studioSongCache; }
	if (typeof studioAudio !== 'undefined' && studioAudio) { st.audio = studioAudio; }
	return st;
}

// Point the globals at a window's own song, graphs and view. The engine follows
// the window in front; nothing is rebuilt here (the graphs already exist).
function studioWindowAdopt(id) {
	var st = studioWindows[String(id || '')];
	if (!st) { return st; }
	studioActiveWindow = String(id || '');
	studioWindowCurrent = String(id || '');
	if (st.mixer) { mixer = st.mixer; }
	if (st.audio) { studioAudio = st.audio; }
	if (typeof studioSelectedChannel !== 'undefined') { studioSelectedChannel = st.selectedChannel; }
	if (typeof studioSelectedTake !== 'undefined') { studioSelectedTake = st.selectedTake; }
	if (typeof studioSongCache !== 'undefined') { studioSongCache = st.songCache; }
	if (mixer && mixer.time) { mixer.time.display = st.display; }
	// The device and output bus are shared, so the front window's master rack and
	// shelf values must be put back on them when it returns.
	if (typeof studioMasterApply === 'function') { studioMasterApply(); }
	if (typeof studioApplyPedals === 'function') { studioApplyPedals(); }
	// The drum machine's model is page-global; its chart belongs to the song, so
	// reload it from this window's cache when the front window changes.
	if (typeof studioDrumsRestore === 'function') {
		var drums = (st.songCache && st.songCache.admin && st.songCache.admin.drums) || (mixer && mixer.admin && mixer.admin.drums);
		studioDrumsRestore(drums);
		if (typeof studioDrumsRender === 'function') { studioDrumsRender(); }
	}
	if (typeof studioApplyMonitor === 'function') { studioApplyMonitor(); }
	if (typeof studioTimeDisplay === 'function') { studioTimeDisplay(); }
	return st;
}

// The window's view follows the pointer: the globals the DSP reads are pointed
// at the window in front, while every window keeps its own song and graphs in
// its slot. Switching windows stops the outgoing transport (one engine) but
// never touches its song.
function studioWindowActivate(win) {
	var w = studioWindowBind(win);
	if (!w.length) { return w; }
	var id = String(w.attr('id') || '');
	// Already the window the engine is following: its live globals are the truth,
	// so a press inside it must not overwrite them from a possibly older slot.
	if (studioActiveWindow === id) {
		studioWindowCurrent = id;
		return w;
	}
	if (studioActiveWindow) {
		studioWindowRemember(studioActiveWindow);
		studioWindowRetire(studioActiveWindow);
	}
	studioWindowAdopt(id);
	return w;
}

// A selector inside one window. An id is rewritten to an attribute selector so
// a second window carrying the same inner id is not confused with the first.
function studioPick(win, selector) {
	var w = studioWind(win);
	if (!w.length && win && win.jquery) { w = win; }
	if (!w.length) { return $(); }
	var scoped = String(selector || '').replace(/#([A-Za-z0-9_\-]+)/g, '[id="$1"]');
	return w.find(scoped);
}

// The current window's lookup, for the view code that runs from an entry point
// that has already bound its window. A page-wide element the window does not own
// (the knob readout pinned to the body, a context menu) still falls back to the
// document, so only the duplicated inner ids are windowed.
function studioDom(selector) {
	var found = studioPick(studioWindowCurrent, selector);
	if (found.length) { return found; }
	return $(selector);
}

// A DOM node from the current window, or null. For getElementById callers.
function studioEl(id) {
	var found = studioDom('#' + String(id || '').replace(/^#/, ''));
	return found.length ? found[0] : null;
}

// A window is about to be (re)built: remember and stop the window the engine
// was following, but keep its song in its slot. When this is a rebuild of the
// same window, its slot is reused; a second window gets a new slot downstream.
function studioWindowRetireActive(next_win) {
	var old = studioActiveWindow;
	if (!old) { return; }
	studioWindowRemember(old);
	studioWindowRetire(old);
	var next_id = (next_win && next_win.length) ? String(next_win.attr('id') || '') : '';
	if (old === next_id) {
		var st = studioWindows[old];
		if (st) {
			if (st.mixer) { mixer = st.mixer; }
			if (st.audio) { studioAudio = st.audio; }
			// The same window is being rebuilt, so its old takes are about to be
			// replaced: let go of their blobs, exactly as the old close did.
			if (typeof studioReleaseTakes === 'function') { studioReleaseTakes(); }
		}
	}
}

function studioBind(win) {
	var w = studioWindowBind(win);
	if (!w.length || w.data('studio_bound')) { return w; }
	w.data('studio_bound', 1);
	w.on('pointerdown focusin', function() { studioWindowActivate(w); });
	var contents = w.find('.window_contents').first();
	if (contents.length) {
		contents.on('scroll', function() {
			var st = studioView(w);
			st.scroll = this.scrollTop;
		});
	}
	return w;
}

// Stop the transport and scheduled sources of one window without losing its
// song or its graphs. Called when another window comes to the front and when a
// window's markup is rebuilt, so two songs never play over one output at once.
// The globals must still point at this window (the caller adopts afterwards).
function studioWindowRetire(id) {
	var st = studioWindows[String(id || '')];
	if (!st || !st.mixer) { return; }
	var prev_mixer = mixer, prev_audio = studioAudio, prev_current = studioWindowCurrent;
	studioWindowCurrent = String(id || '');
	mixer = st.mixer;
	if (st.audio) { studioAudio = st.audio; }
	// The one engine and the live kit follow this window; stop them before the
	// next window's globals take over.
	if (typeof studioEngineTransportStop === 'function') { studioEngineTransportStop(); }
	if (typeof studioDrumsTransport === 'function') { studioDrumsTransport(false); }
	if (typeof studioTunerStop === 'function') { studioTunerStop(); }
	if (mixer && mixer.time) {
		// a recording is closed into a take, a playing transport just stops
		if (typeof studioReleaseTimers === 'function') { studioReleaseTimers(); }
		if (typeof studioFlushSources === 'function') { studioFlushSources(); }
		if (mixer.time.status == 'record') { mixer.time.status = 'play'; }
		mixer.time.status = 'stop';
	}
	// pause any media element still playing for this window
	$.each(mixer || {}, function(ch, m) {
		if (!/^[0-9]+$/.test(ch) || !m || !m.media || !m.media.out) { return; }
		m.media.out.forEach(function(take) {
			if (take && take.track && !take.track.paused) { try { take.track.pause(); } catch (e) {} }
		});
	});
	if (studioAudio) {
		studioAudio.playSeg = null;
		studioAudio.schedSeg = null;
		studioAudio.clickSeg = null;
	}
	mixer = prev_mixer;
	studioAudio = prev_audio;
	studioWindowCurrent = prev_current;
}

// Button artwork follows the selected icon set; the studio window publishes a
// server-resolved map (see studio/studio.html.ep), falling back to the PNG.
function jawnosStudioButtonIcon(state, colour) {
	var map = (window.jawnos_studio_button_icons || {})[state];
	if (map && map[colour]) { return map[colour]; }
	return '/images/studio/button_' + state + '_' + colour + '.png';
}

// ===========================================================================
// Audio engine
// ===========================================================================
// A single AudioContext drives the whole studio. Each channel owns one
// persistent graph that survives record/play cycles:
//
//   live input -> trim -> bass -> mid -> treble -> [inserts] -> recGain -> recDest
//                                                              -> recAnalyser
//   take -> playGain -> playBus -> playPan -> master -> speakers
//
// Audio takes are decoded to AudioBuffers and scheduled on the AudioContext's
// own clock (see the scheduler further down), so they sit exactly under the
// metronome. Only video and undecodable takes still ride a hidden media element.
//
// Takes are captured *after* the inserts, so pedals are printed into the
// recording (a guitar tracks through its pedals). Playback runs through the
// channel volume/pan only, so nothing is processed twice. The live input is
// never routed to the speakers, which keeps monitoring from feeding back.
//
// A take recorded on a channel armed to L is a looping sample: while the
// transport runs it wraps back to its in-point every time its own length
// elapses, until it is snipped on the waveform canvas. Recording locks to the
// Start on setting (bar, beat, or free wheeling), runs for the configured
// number of bars, then punches out and repeats on the spot, and it can be
// preceded by a count-in of the configured number of beats (the signature's
// beats per bar by default), which clicks even when the metronome is off.
//
// The live input can be monitored through the pedals into the speakers when the
// song asks for it (headphones only — an open mic plus speakers will howl).

// `lookahead` is how far ahead of the AudioContext clock both the takes and
// the clicks are placed. It has to outlast a normal main-thread stall (a big
// canvas repaint, a GC, another window rendering): a horizon shorter than the
// stall lets a beat fall into the past before it is scheduled, and the click
// then sounds uneven. `clickStep` is how much of the click track is committed
// per burst; it is the same size so a burst also covers the horizon. A tempo,
// signature, metronome, loop or transport change re-anchors the clicks alone
// (see 01_transport.js), so a long horizon costs no response time.
var studioAudio = { ctx: null, master: null, masterAnalyser: null, masterChain: null, channels: {}, sources: [], lookahead: 2.0, clickStep: 2.0, chunk: 1.0, playSeg: null, schedSeg: null, clickSeg: null, clickKey: null, engineLatency: 0 };
var studioSelectedChannel = 1;

function studioContext() {
	if (!studioShared.ctx) {
		var Ctor = window.AudioContext || window.webkitAudioContext;
		if (!Ctor) { return null; }
		var hint = studioLatencyHint();
		var options = { latencyHint: hint };
		var rate = studioSampleRate();
		if (rate > 0) { options.sampleRate = rate; }
		var ctx;
		try { ctx = new Ctor(options); }
		catch (e) { ctx = new Ctor({ latencyHint: hint }); }
		studioShared.ctx = ctx;
		studioShared.master = ctx.createGain();
		studioShared.masterAnalyser = ctx.createAnalyser();
		studioShared.masterAnalyser.fftSize = 2048;
		// The mastering rack sits on the mixer's bus: after every channel sum,
		// before the analyser that feeds the destination. It is a fixed chain
		// with its own footswitches, so a bypass never rewires the window.
		var rack = null;
		try { rack = studioMasterChain(ctx); } catch (e) { rack = null; }
		studioShared.masterChain = rack;
		if (rack) {
			studioShared.master.connect(rack.input);
			rack.output.connect(studioShared.masterAnalyser);
		}
		else {
			studioShared.master.connect(studioShared.masterAnalyser);
		}
		studioShared.masterAnalyser.connect(ctx.destination);
	}
	// Every window's audio object points at the one device and output bus; its
	// own channels, sources and segments stay on that object.
	studioAudio.ctx = studioShared.ctx;
	studioAudio.master = studioShared.master;
	studioAudio.masterAnalyser = studioShared.masterAnalyser;
	studioAudio.masterChain = studioShared.masterChain;
	if (!studioAudio.sources) { studioAudio.sources = []; }
	if (studioAudio.ctx.state == 'suspended') { studioAudio.ctx.resume(); }
	return studioAudio.ctx;
}

function studioKnobNumber(value, fallback) {
	var n = numeral(value).value();
	return (n === null || n === undefined || isNaN(n)) ? fallback : n;
}

// The channel fader is a real mixer fader: the slider's value is a POSITION
// 0..100, and the gain it selects follows a fader law rather than a straight
// line. 87.5 is unity; below it a power curve puts -6 dB at three quarters and
// -24 dB a little under halfway; the last eighth is the boost, reaching +6 dB
// at the top. A saved song still stores the gain itself (gain * 100).
// fader taper
function studioFaderUnityPosition() { return 87.5; }

var studioFaderK = Math.log(0.5) / Math.log(0.75 / 0.875);

function studioFaderGain(position) {
	var p = Number(position);
	if (!isFinite(p)) { p = studioFaderUnityPosition(); }
	p = Math.max(0, Math.min(100, p));
	var x = p / 100;
	if (x <= 0) { return 0; }
	if (x <= 0.875) { return Math.pow(x / 0.875, studioFaderK); }
	return Math.pow(10, ((x - 0.875) / 0.125) * 6 / 20);
}

// The inverse. New songs store gain * 100 and carry the `mixer2` marker, so a
// stored 1 is 0.01; an older song stored the gain itself, where 1 was unity and
// anything above 1 was a percentage. `hundredths` says the value is the newer
// gain * 100 form.
function studioFaderPosition(gain, hundredths) {
	var g = Number(gain);
	if (!isFinite(g)) { g = 1; }
	if (hundredths) {
		g = g / 100;
	}
	else if (g === 1) {
		// an old song's default/unity
		g = 1;
	}
	else if (g > 1) {
		g = g / 100;
	}
	// 0 <= g < 1 is the old song's gain itself
	if (g < 0) { g = 0; }
	var p = (g <= 1)
		? studioFaderUnityPosition() * Math.pow(g, 1 / studioFaderK)
		: studioFaderUnityPosition() + 12.5 * (20 / 6) * Math.log10(g);
	return Math.max(0, Math.min(100, p));
}
// end fader taper

// Capture/encode preferences (video size, bit rates, sample rate, channels)
// live in the app settings rather than the song, so they apply to whatever is
// recorded next.
function studioSettingNumber(setting, fallback) {
	var raw = mixer['settings'] ? mixer['settings'][setting] : undefined;
	if (raw === undefined || raw === null || String(raw).length == 0) { return fallback; }
	var n = studioKnobNumber(raw, fallback);
	return (n === null || n === undefined || isNaN(n)) ? fallback : n;
}

// 0 means "whatever the device does".
function studioSampleRate() {
	var rate = studioSettingNumber('sample_rate', 0);
	return rate >= 8000 ? Math.round(rate) : 0;
}

// How small an audio buffer to ask the browser for. The named hints map straight
// through; a bare number is a target in seconds, and the browser may quietly give
// a larger one - too small a buffer crackles. Fixed when the AudioContext is
// built, so changing it rebuilds the studio window.
function studioLatencyHint() {
	var raw = mixer['settings'] ? mixer['settings']['latency_hint'] : undefined;
	if (raw === undefined || raw === null || String(raw).length == 0) { return 'interactive'; }
	var s = String(raw);
	if (s == 'interactive' || s == 'balanced' || s == 'playback') { return s; }
	var n = numeral(s).value();
	return (n > 0) ? n : 'interactive';
}

// The buffer hint and the sample rate are fixed when the AudioContext is built,
// so a change to either tears the window down and brings it back up. This is the
// one operation that is page-wide: it closes the shared device, so any other
// Studio window is rebuilt with it rather than left on a dead context.
function studioRebuildWindow(setting, value) {
	studioFlushSources();
	if (studioShared.ctx) { try { studioShared.ctx.close(); } catch (e) {} }
	studioShared = { ctx: null, master: null, masterAnalyser: null, masterChain: null };
	studioAudio = { ctx: null, master: null, masterAnalyser: null, masterChain: null, channels: {}, sources: [], lookahead: 2.0, clickStep: 2.0, chunk: 1.0, playSeg: null, schedSeg: null, clickSeg: null, clickKey: null, engineLatency: 0 };
	setTimeout(function () {
		studioInit({ settings: [{ setting: setting, value: value }] });
	}, 500);
}

// ---- effect factories ------------------------------------------------------
// The builders live in studio/08_effects.js; this is the dispatcher the rest of
// the window calls. Every contract name resolves to a builder there, and an
// unknown name is a plain pass-through so a stale song still loads.
function studioInsert(ctx, name) {
	var build = studioEffectBuilder(name);
	var ins;
	if (build) { ins = build(ctx, name); }
	else {
		var input = ctx.createGain();
		var output = ctx.createGain();
		input.connect(output);
		ins = {
			name: name, input: input, output: output, bypassed: false, values: {},
			set: function (control, value) { this.values[control] = value; },
			setBypass: function (on) { this.bypassed = !!on; }
		};
	}
	// The builder's own starting values are the control's defaults. A double-click
	// on a knob and a master unit's Restore defaults both put an effect back
	// exactly as a fresh insert starts, rather than guessing that 50 is right for
	// every control (a model is an index, a delay time is milliseconds).
	if (ins && ins.values) {
		ins.defaults = {};
		for (var control in ins.values) {
			if (Object.prototype.hasOwnProperty.call(ins.values, control)) {
				ins.defaults[control] = ins.values[control];
			}
		}
	}
	return ins;
}

function studioChannelEngine(ch) {
	var ctx = studioContext();
	if (!ctx) { return null; }
	if (studioAudio.channels[ch]) { return studioAudio.channels[ch]; }
	var c = {
		trim: ctx.createGain(),
		bass: ctx.createBiquadFilter(),
		mid: ctx.createBiquadFilter(),
		treble: ctx.createBiquadFilter(),
		recGain: ctx.createGain(),
		recAnalyser: ctx.createAnalyser(),
		// The lane's live stereo waveform reads the same record path through one
		// splitter: L and R each get their own analyser. A mono input reaches
		// the left analyser only, and the lane mirrors it.
		recSplit: ctx.createChannelSplitter(2),
		recAnalyserL: ctx.createAnalyser(),
		recAnalyserR: ctx.createAnalyser(),
		meterAnalyser: ctx.createAnalyser(),
		recDest: ctx.createMediaStreamDestination(),
		playBus: ctx.createGain(),
		printBus: ctx.createGain(),
		live: ctx.createGain(),
		outIn: ctx.createGain(),
		playPan: ctx.createStereoPanner(),
		// The pan stage after the pedalboard. playPan's intrinsic `pan` stays the
		// channel's static pan; this LFO adds `depth * lfo` on top of it (the
		// AudioParam sums connected signals and the node clamps to -1..1).
		panLfo: ctx.createOscillator(),
		panLfoDepth: ctx.createGain(),
		monGain: ctx.createGain(),
		inserts: [],
		insertByName: {},
		outInserts: [],
		outInsertByName: {},
		rackChain: ((mixer[ch] || {}).fx_chain === 'out') ? 'out' : 'in',
		source: null
	};
	c.bass.type = 'lowshelf'; c.bass.frequency.value = 220;
	c.mid.type = 'peaking'; c.mid.frequency.value = 1000; c.mid.Q.value = 1;
	c.treble.type = 'highshelf'; c.treble.frequency.value = 3500;
	c.recAnalyser.fftSize = 2048;
	c.recData = new Float32Array(c.recAnalyser.fftSize);
	c.recAnalyserL.fftSize = 1024;
	c.recAnalyserR.fftSize = 1024;
	c.recDataL = new Float32Array(c.recAnalyserL.fftSize);
	c.recDataR = new Float32Array(c.recAnalyserR.fftSize);
	c.meterAnalyser.fftSize = 1024;
	c.meterAnalyser.smoothingTimeConstant = 0.6;
	c.meterData = new Float32Array(c.meterAnalyser.fftSize);
	// the recorded stream follows the configured channel count
	try { c.recDest.channelCount = studioSettingNumber('audio_channels', 2) || 2; } catch (e) {}
	c.trim.connect(c.bass).connect(c.mid).connect(c.treble);
	c.recGain.connect(c.recAnalyser);
	c.recGain.connect(c.recSplit);
	c.recSplit.connect(c.recAnalyserL, 0);
	c.recSplit.connect(c.recAnalyserR, 1);
	c.recGain.connect(c.recDest);
	c.recGain.connect(c.meterAnalyser);
	// takes play through the channel fader, then the output chain (the pedals
	// after the take), then the pan into the master bus. A new channel's chain
	// is empty, so the rebuild below is the wire outIn -> playPan and a take
	// plays exactly as it was recorded.
	// A live input (an app bus, a captured stream, or a monitored device)
	// joins the channel at `live`, then the fader (`playBus`), the Out chain
	// and the output cord. The In chain is the recording path.
	c.live.gain.value = 0;
	c.live.connect(c.playBus);
	c.playBus.connect(c.outIn);
	// A printed take already carries its Out pedals in its audio, so it joins the
	// channel after the chain: straight to the pan. It still moves with the
	// channel fader and mute (see studioChannelFader), it just skips the pedals.
	c.printBus.connect(c.playPan);
	// A stereo_panner is a pass-through in the chain and only hands its LFO to
	// this stage, exactly as the engine applies it after the whole chain. The
	// depth gain starts at 0, so with no panner the plain channel pan is heard.
	c.panLfo.type = 'sine';
	c.panLfoDepth.gain.value = 0;
	c.panLfo.connect(c.panLfoDepth).connect(c.playPan.pan);
	try { c.panLfo.start(0); } catch (e) {}
	studioAudio.channels[ch] = c;
	// A new channel's In chain is empty, which is a wire. Wire it now: Monitor
	// on a patched app hangs off recGain, and without this a clean chain had no
	// path from the tone stack to the recorder until the first pedal was added.
	studioRebuildInserts(ch);
	studioRebuildOutputs(ch);
	c.playPan.connect(studioAudio.master);
	c.playPan.connect(c.meterAnalyser);
	// live monitoring taps the same post-pedal signal the recorder gets, so you
	// hear exactly what is being captured; it is muted until the song asks.
	// It joins the pan stage, not the master directly: the channel pan comes
	// after the pedals, so Monitor pans the finished In chain too.
	c.monGain.gain.value = 0;
	// One input on a stereo bus is played in both ears. Without this an input
	// captured as two channels with only one carrying signal (the UM2's mono
	// instrument input, a webcam's mono microphone) reaches one ear alone.
	c.monGain.channelCount = 2;
	c.monGain.channelCountMode = 'explicit';
	c.monGain.channelInterpretation = 'speakers';
	c.recGain.connect(c.monGain);
	c.monGain.connect(c.playPan);
	return c;
}

// The channel fader drives both take buses, so an unprinted take (through the
// Out chain) and a printed one (straight to the pan) stay at the same level,
// mute and solo included. `gain` is an actual linear gain, not a position.
function studioChannelFader(ch, gain) {
	var c = studioAudio.channels[ch];
	if (!c) { return; }
	gain = Math.max(0, Math.min(4, studioKnobNumber(gain, 1)));
	[c.playBus, c.printBus].forEach(function (bus) {
		if (bus && bus.gain) { bus.gain.value = gain; }
	});
}

function studioRebuildInserts(ch) {
	var c = studioAudio.channels[ch];
	if (!c) { return; }
	try { c.trim.disconnect(); } catch (e) {}
	try { c.treble.disconnect(); } catch (e) {}
	// Every insert's output is one edge in the old order. Drop all of them before
	// wiring the new order, or a reorder leaves the old edges in place as well.
	c.inserts.forEach(function (insert) {
		if (insert.output) { try { insert.output.disconnect(); } catch (e) {} }
	});
	c.trim.connect(c.bass);
	var node = c.treble;
	c.inserts.forEach(function (insert) {
		// A bypassed insert leaves the graph, exactly as the engine leaves it out
		// of the chain. Its settings stay on the insert; switching it back on
		// rebuilds this wire and it returns. Relying on the effect's internal dry
		// path made a monitor silent when its only pedal was off.
		if (insert.bypassed) { return; }
		node.connect(insert.input);
		node = insert.output;
	});
	node.connect(c.recGain);
	studioPanLfoAll();
}

// The output chain sits after the take, between the playback bus and the pan:
// playBus -> outIn -> [inserts in order] -> playPan -> master. An empty chain
// is a wire, so a clean take plays exactly as recorded. A bypassed insert is
// skipped in the graph, exactly as the engine skips it. A channel output can
// name another channel instead of the master: the last node then feeds that
// channel's input chain, so Channel 1's output runs through Channel 2's pedals.
function studioChannelOutputInfo(ch) {
	var info = studioDom('.studio_channel_information[direction="output"][channel="' + ch + '"]');
	if (!isJson(info.text())) { return null; }
	var plug;
	try { plug = JSON.parse(info.text()); }
	catch (e) { return null; }
	if (!plug || (!plug['type'] && !plug['app'])) { return null; }
	return plug;
}

function studioChannelOutputTarget(ch) {
	var plug = studioChannelOutputInfo(ch);
	return (plug && plug['type'] === 'channel' && plug['sid']) ? String(plug['sid']) : '';
}

// A channel send is an edge in a directed graph. Follow the saved edges from
// the destination; if they lead back to the source, the new edge would make a
// silent Web Audio loop, so it is refused.
function studioChannelOutputCycle(ch, target) {
	var source = String(ch);
	var at = String(target || '');
	var seen = {};
	while (at) {
		if (at === source) { return true; }
		if (seen[at]) { return true; }
		seen[at] = 1;
		var plug = studioChannelOutputInfo(at);
		at = (plug && plug['type'] === 'channel' && plug['sid']) ? String(plug['sid']) : '';
	}
	return false;
}

function studioRebuildOutputs(ch) {
	var c = studioAudio.channels[ch];
	if (!c || !c.outIn) { return; }
	try { c.outIn.disconnect(); } catch (e) {}
	// A printed take joins here too, so a channel send still reaches the same
	// destination even though the take skipped the pedals.
	if (c.printBus) { try { c.printBus.disconnect(); } catch (e) {} }
	c.outInserts.forEach(function (insert) {
		if (insert.output) { try { insert.output.disconnect(); } catch (e) {} }
	});
	var node = c.outIn;
	c.outInserts.forEach(function (insert) {
		if (insert.bypassed) { return; }
		node.connect(insert.input);
		node = insert.output;
	});
	var target = studioChannelOutputTarget(ch);
	var dest = null;
	if (target && target !== String(ch) && !studioChannelOutputCycle(ch, target)) {
		dest = studioAudio.channels[target] || studioChannelEngine(target);
	}
	var sink = (dest && dest.trim) ? dest.trim : c.playPan;
	node.connect(sink);
	if (c.printBus) { c.printBus.connect(sink); }
	studioPanLfoAll();
}

// The pan stage is after the pedalboard. A `stereo_panner` insert is a
// pass-through that hands its LFO here, exactly as the engine's insert hands
// one to its channel pan (engine/crates/jawn-audio-dsp/src/effect/stereo_panner.rs, `Effect::pan_lfo`).
// Precedence: the Out chain is the one heard at this stage, so its last enabled
// panner wins; a channel with no enabled Out panner falls back to the In chain,
// where the last enabled one wins the same way. A bypassed panner does not
// modulate, and no panner at all leaves the depth at 0 - the plain channel pan.
function studioPanLfoAll() {
	$.each(studioAudio.channels, function (ch, c) {
		if (!c || !c.panLfo || !c.panLfoDepth) { return; }
		var ins = null;
		[c.outInserts, c.inserts].some(function (chain) {
			(chain || []).forEach(function (item) {
				if (item && !item.bypassed && item.panner && studioEffectKind(item.name) === 'stereo_panner') {
					ins = item;
				}
			});
			return !!ins;
		});
		var config = (ins && ins.panner) ? ins.panner : null;
		var shape = config ? config.shape : 0;
		c.panLfo.type = (shape === 1) ? 'triangle' : ((shape === 2) ? 'square' : 'sine');
		c.panLfo.frequency.value = config ? Math.max(0.1, Math.min(20, config.rate)) : 1;
		c.panLfoDepth.gain.value = config ? Math.max(0, Math.min(1, config.depth)) : 0;
	});
}

// The rack shows one chain at a time. Which one is the channel's own view and
// is saved with the song, so a reload shows the rack that was left open.
function studioChannelChain(ch) {
	var c = studioAudio.channels[ch];
	return (c && c.rackChain === 'out') ? 'out' : 'in';
}

function studioSetChannelChain(ch, chain) {
	// A controller shows the peer's chain, so the In/Out switch is a `pedal`
	// command, not a local rack state; the peer's next state poll draws the answer.
	if (typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget && typeof studioRemotePedalChain === 'function') {
		studioRemotePedalChain(ch, chain);
		return;
	}
	var c = studioChannelEngine(ch);
	if (!c) { return; }
	c.rackChain = (chain === 'out') ? 'out' : 'in';
	if (!mixer[ch]) { mixer[ch] = {}; }
	mixer[ch].fx_chain = c.rackChain;
}

function studioApplyPedals() {
	// The shelf's pedals are global: a knob on the artwork pushes its value to
	// every insert of that kind, however it was named when it was added (the
	// shelf says reverb2, the palette says reverb). Both of a channel's chains
	// hear it: In prints into the take, Out is heard on playback.
	studioDom('.knob_control, .studio_pedal_model').not('#studio_pedalboard_tiles *').each(function (i, v) {
		var channel = $(v).attr('channel');
		var control = $(v).attr('control');
		if (!channel || !control || /^[0-9]+$/.test(channel)) { return; }
		var kind = studioEffectKind(channel);
		$.each(studioAudio.channels, function (ch, c) {
			$.each([c.insertByName, c.outInsertByName], function (j, map) {
				$.each(map, function (name, ins) {
					if (studioEffectKind(name) === kind) { ins.set(control, $(v).val()); }
				});
			});
		});
	});
}

function studioSetInsert(ch, name, on, chain) {
	// A controller edits the peer's chain: add and remove are one `pedal`
	// command each, applied by the target's own board functions.
	if (typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget && typeof studioRemotePedalInsert === 'function') {
		if (on) { studioRemotePedalInsert(ch, name, chain); }
		else { studioRemotePedalRemove(ch, name, chain); }
		return;
	}
	var c = studioChannelEngine(ch);
	if (!c) { return; }
	// `chain` is 'in' (before the take, so the recording is wet) unless the
	// caller asks for 'out' (after the take, browser playback only).
	var out = (chain === 'out');
	var list = out ? c.outInserts : c.inserts;
	var byName = out ? c.outInsertByName : c.insertByName;
	var at = -1;
	list.forEach(function (ins, i) { if (ins.name == name) { at = i; } });
	if (on && at == -1) {
		var ins = studioInsert(studioContext(), name);
		// The insert's own channel and chain, so the Loop can address the engine's
		// take or Listen strip without reading the board's current selection.
		ins.loopContext = { ch: ch, chain: out ? 'out' : 'in' };
		list.push(ins);
		byName[name] = ins;
	}
	else if (!on && at != -1) {
		var gone = list.splice(at, 1)[0];
		// A removed insert may still feed the next node or the bus; drop every
		// edge out of it before it leaves the graph.
		if (gone && gone.output) { try { gone.output.disconnect(); } catch (e) {} }
		if (gone && gone.destroy) { try { gone.destroy(); } catch (e) {} }
		delete byName[name];
	}
	studioApplyPedals();
	if (out) { studioRebuildOutputs(ch); } else { studioRebuildInserts(ch); }
	studioUpdateFxBadges();
	// keep every rack view and every pedal lamp in step with the engine
	if (typeof studioRackRender === 'function') { studioRackRender(ch); }
	if (typeof studioUpdatePedalLamps === 'function') { studioUpdatePedalLamps(); }
	// Only the Out chain travels in an engine clip plan; an input-chain insert
	// is baked into the take, so it needs no plan update.
	if (out && typeof studioEnginePlanTouched === 'function' && studioEnginePlanTouched()) { studioTakesChanged(); }
	studioListenRearm(ch, out ? 'out' : 'in');
}

// The engine's Listen reads the insert chain once, when it is armed, and keeps
// it: only a knob turn is a live `param`. So a pedal added, removed, moved or
// stomped on the track being monitored has to re-arm the Listen, or the pedal
// is never heard until Monitor is pressed again. The Out chain is playback and
// not the monitor's, so it is not this. A knob turn does not come through here.
//
// One re-arm after the last change: a song restore rebuilds its inserts one at
// a time, and a burst of stop/start on the engine would be worse than the wait.
//
// A track's Monitor names its own channel; the Configure Listen has no track
// behind it, so its chosen input (`studioListenChannel`) is the one to re-arm.
// Without that fallback a pedal added while listening from Configure was never
// heard until Listen was pressed again.
var studioListenRearmTimer = null;
// Every monitored channel whose chain changed inside the wait. A song restore
// rebuilds several racks in one pass; keeping one channel would let a later
// channel cancel the re-arm for the one the Listen is actually carrying.
var studioListenRearmWanted = {};
function studioListenRearm(ch, chain) {
	if (chain === 'out') { return; }
	if (typeof studioListenActive === 'undefined' || !studioListenActive) { return; }
	if (typeof studioMonitoredChannel !== 'function' || typeof studioListenStop !== 'function') { return; }
	var arming = function () {
		var all = (typeof studioMonitoredChannels === 'function') ? studioMonitoredChannels() : [];
		if (all.length) { return all; }
		var now = (typeof studioListenChannel !== 'undefined') ? studioListenChannel : null;
		return (now === null || typeof now === 'undefined') ? [] : [String(now)];
	};
	var monitored = arming();
	if (!monitored.length) { return; }
	if (monitored.indexOf(String(ch)) < 0) { return; }
	studioListenRearmWanted[String(ch)] = true;
	if (studioListenRearmTimer) { clearTimeout(studioListenRearmTimer); }
	studioListenRearmTimer = setTimeout(function () {
		studioListenRearmTimer = null;
		var wanted = studioListenRearmWanted;
		studioListenRearmWanted = {};
		// The person may have stopped Monitor, or moved it, inside the wait.
		if (typeof studioListenActive === 'undefined' || !studioListenActive) { return; }
		if (typeof studioMonitoredChannel !== 'function') { return; }
		var now = arming();
		if (!now.length) { return; }
		// The Listen's rack: the track it already names when that track is still
		// monitored and changed, else the first changed track that is monitored.
		var track = null;
		if (typeof studioListenTrack !== 'undefined' && studioListenTrack !== null
			&& wanted[String(studioListenTrack)] && now.indexOf(String(studioListenTrack)) >= 0) {
			track = String(studioListenTrack);
		}
		if (track === null) {
			for (var i = 0; i < now.length; i++) {
				if (wanted[now[i]]) { track = now[i]; break; }
			}
		}
		if (track === null) { return; }
		var plug = (typeof studioChannelInput === 'function') ? studioChannelInput(track) : null;
		var input = (plug && typeof studioInputListenChannel === 'function')
			? Number(studioInputListenChannel(plug)) : 0;
		studioListenStop(input, track);
	}, 300);
}

function studioApplyChannel(ch) {
	var c = studioChannelEngine(ch);
	if (!c) { return; }
	var raw = function (control, fallback) {
		return studioKnobNumber(studioDom('.knob_control[channel="' + ch + '"][control="' + control + '"]').val(), fallback);
	};
	c.trim.gain.value = raw('gain', 50) / 50;
	c.bass.gain.value = (raw('bass', 50) - 50) / 50 * 12;
	c.mid.gain.value = (raw('mid', 50) - 50) / 50 * 12;
	c.treble.gain.value = (raw('treble', 50) - 50) / 50 * 12;
	// The channel pan is the last stage, after the pedals: the Out chain and the
	// printed take reach playPan, and so does the live monitor. Set it here too,
	// not only in the playback mix, so a pan move is heard while the transport is
	// stopped and Monitor is open.
	c.playPan.pan.value = (raw('pan', 50) - 50) / 50;
}

// Feed a live MediaStream (mic / camera / screen) into a channel and return its
// processed recording stream. A capture from a real input device is narrowed to
// the interface channel the picker names (Input 1 or Input 2) and played as one
// signal in both ears; a screen share keeps its own stereo pair.
function studioAttachInput(ch, stream) {
	var ctx = studioContext();
	var c = studioChannelEngine(ch);
	if (!ctx || !c) { return null; }
	if (c.source) { try { c.source.disconnect(); } catch (e) {} c.source = null; }
	if (c.inputSource) { try { c.inputSource.disconnect(); } catch (e) {} c.inputSource = null; }
	if (c.inputSplitter) { try { c.inputSplitter.disconnect(); } catch (e) {} c.inputSplitter = null; }
	var source = ctx.createMediaStreamSource(stream);
	c.inputSource = source;
	var plug = (typeof studioChannelInput === 'function') ? studioChannelInput(ch) : null;
	var track = stream.getAudioTracks()[0];
	var channels = 0;
	try { if (track && track.getSettings) { channels = Number(track.getSettings().channelCount) || 0; } } catch (e) {}
	// A camera or an interface is a single source with one signal per input; a
	// screen share is a stereo mix and is left alone.
	if (plug && plug['type'] === 'usermedia' && channels > 1) {
		var pick = (typeof studioInputListenChannel === 'function') ? studioInputListenChannel(plug) : 0;
		var splitter = ctx.createChannelSplitter(2);
		var mono = ctx.createGain();
		mono.channelCount = 1;
		mono.channelCountMode = 'explicit';
		source.connect(splitter);
		splitter.connect(mono, Math.min(1, Math.max(0, pick)), 0);
		c.inputSplitter = splitter;
		c.source = mono;
	}
	else {
		c.source = source;
	}
	c.source.connect(c.trim);
	c.source.connect(c.live);
	// A captured app (Music/Marker) is live through the channel output; a
	// device is heard only when Monitor opens the channel output.
	c.live.gain.value = (typeof studioInputIsApp === 'function' && studioInputIsApp(plug)) ? 1 : 0;
	studioApplyChannel(ch);
	studioRebuildInserts(ch);
	// a device input supersedes the drums on this channel, so their own
	// recorder tap may follow the selection again
	if (typeof studioDrumsRouteSelection === 'function') { studioDrumsRouteSelection(); }
	return c.recDest.stream;
}

// Feed the JawnOS synth engine into a channel the way a live input is fed: the
// In chain records it, and the live path (fader, Out pedals, output cord) is
// what plays. While a channel carries the synth its own direct output is
// detached (studioSynthPatchDirect), so the channel is the single path; detach
// restores it.
var studioSynthDirectOff = false;
var studioSynthDirectCtx = null;

// The synth's own output is detached while any channel carries it, because
// the channel's live path is the synth's sound. With no synth input the direct
// path returns. A new audio context starts a fresh node, so the flag resets.
function studioSynthPatchDirect() {
	if (typeof jawnosSynth === 'undefined' || !jawnosSynth || typeof jawnosSynth.outputNode !== 'function') { return; }
	var node = jawnosSynth.outputNode();
	var ctx = (typeof studioContext === 'function') ? studioContext() : null;
	if (!node || !ctx || !ctx.destination) { return; }
	if (studioSynthDirectCtx !== ctx) { studioSynthDirectCtx = ctx; studioSynthDirectOff = false; }
	var patched = false;
	$.each(studioAudio.channels || {}, function (ch) {
		var plug = (typeof studioChannelInput === 'function') ? studioChannelInput(ch) : null;
		if (plug && String(plug['app'] || '') === 'synth') { patched = true; }
	});
	if (patched) {
		if (!studioSynthDirectOff) {
			try { node.disconnect(ctx.destination); } catch (e) {}
			studioSynthDirectOff = true;
		}
	}
	else if (studioSynthDirectOff) {
		try { node.connect(ctx.destination); } catch (e) {}
		studioSynthDirectOff = false;
	}
}

function studioAttachSynth(ch) {
	var ctx = studioContext();
	var c = studioChannelEngine(ch);
	if (!ctx || !c || !window.jawnosSynth || typeof jawnosSynth.outputNode !== 'function') { return null; }
	if (jawnosSynth.context() !== ctx) { jawnosSynth.attach(ctx, ctx.destination); }
	var node = jawnosSynth.outputNode();
	if (!node) { return null; }
	if (c.source) { try { c.source.disconnect(); } catch (e) {} c.source = null; }
	if (c.synthTap) {
		try { c.synthTap.node.disconnect(c.synthTap.gain); } catch (e) {}
		try { c.synthTap.gain.disconnect(); } catch (e) {}
	}
	var tap = ctx.createGain();
	tap.gain.value = 1;
	node.connect(tap);
	tap.connect(c.trim);
	tap.connect(c.live);
	c.live.gain.value = 1;
	c.synthTap = { node: node, gain: tap };
	if (typeof studioPlayerHookSynth === 'function') { studioPlayerHookSynth(); }
	// The channel is the live path now; the synth's own direct output would
	// double it. Detach restores it (studioSynthPatchDirect).
	studioSynthPatchDirect();
	studioApplyChannel(ch);
	studioRebuildInserts(ch);
	// a drums channel is no longer the one being taken
	if (typeof studioDrumsRouteSelection === 'function') { studioDrumsRouteSelection(); }
	return c.recDest.stream;
}

// Feed the drum machine into a channel the way a live input is fed. While a
// channel carries the kit its own dry feed is muted; the tap feeds the In chain
// (what a take records) and the live path (fader, Out pedals, output cord), so
// Play and the channel's output cord are the kit's sound. Monitor swaps an app
// to the In chain. The tap is a per-channel gain, so detaching restores the dry
// feed.
function studioAttachDrums(ch) {
	var ctx = studioContext();
	var c = studioChannelEngine(ch);
	if (!ctx || !c || typeof studioDrums === 'undefined' || typeof studioDrumsBus !== 'function') { return null; }
	studioDrumsBus();
	if (!studioDrums.out) { return null; }
	if (c.source) { try { c.source.disconnect(); } catch (e) {} c.source = null; }
	if (c.synthTap) {
		try { c.synthTap.node.disconnect(c.synthTap.gain); } catch (e) {}
		try { c.synthTap.gain.disconnect(); } catch (e) {}
		c.synthTap = null;
	}
	if (c.drumTap) {
		try { c.drumTap.node.disconnect(c.drumTap.gain); } catch (e) {}
		try { c.drumTap.gain.disconnect(); } catch (e) {}
		c.drumTap = null;
	}
	var tap = ctx.createGain();
	tap.gain.value = 1;
	studioDrums.out.connect(tap);
	tap.connect(c.trim);
	tap.connect(c.live);
	// The kit reaches the In chain (a take, and the Monitor tap) but not the
	// live output: Monitor is what opens that, for the drums alone.
	c.live.gain.value = 0;
	c.drumTap = { node: studioDrums.out, gain: tap };
	// The kit is live through the channel output now; mute its own dry feed.
	if (typeof studioDrumsPatchDirect === 'function') { studioDrumsPatchDirect(); }
	studioApplyChannel(ch);
	studioRebuildInserts(ch);
	// The drums' own recorder tap follows the selected channel; its owner skips
	// that tap while this channel's input is the drums, so the take is not
	// printed twice.
	if (typeof studioDrumsRouteSelection === 'function') { studioDrumsRouteSelection(); }
	return c.recDest.stream;
}

// Push a capture-quality change (channel count) onto the live channels.
function studioApplyCapture() {
	var chans = studioSettingNumber('audio_channels', 2) || 2;
	$.each(studioAudio.channels, function (ch, c) {
		if (!c.recDest) { return; }
		try { c.recDest.channelCount = chans; } catch (e) {}
	});
}

// Live monitoring: the processed input only reaches the speakers when the song
// asks for it, because an open mic plus speakers howls. `from_user` is the
// person pressing Monitor (or changing its setting), not the page loading a
// song: only then may the engine's Listen be started or stopped.
//
// A live input joins the channel at `live`: the fader, Out pedals and output
// cord are what is heard; the In chain is what a take records. An app is live
// while it is patched, and Monitor swaps it to the In chain; a device is heard
// only while Monitor is on (or by the engine's own Listen when a native engine
// owns the interface). One track is monitored at a time.
//
// The app channel Monitor attached while its track was unarmed, so turning
// Monitor off or moving it can detach that graph again.
var studioMonitorAppChannel = null;
var studioMonitorAppChannels = {};
// The device Monitor opened in the browser when the engine was not the monitor.
var studioMonitorDeviceChannel = null;
// A device Monitor starts the engine's Listen. If that cannot start (the engine
// is not running on this machine), the browser capture is the monitor instead,
// so a guitar is never silent just because the engine is absent.
var studioMonitorEngineFailed = false;
function studioMonitorEngineFallback() {
	if (studioMonitorEngineFailed) { return; }
	// While the engine is the path the browser cannot reach the interface input,
	// so a tap here would be silent or play another device. Keep the engine's
	// own monitor and say what it refused rather than swapping paths.
	if (typeof studioEngineOwnsAudio === 'function' && studioEngineOwnsAudio()) {
		if (typeof studioListenShowError === 'function' && typeof studioListenText === 'function') {
			studioListenShowError(studioListenText('the engine refused the monitor'));
		}
		return;
	}
	studioMonitorEngineFailed = true;
	if (typeof studioListenShowError === 'function' && typeof studioListenText === 'function') {
		studioListenShowError(studioListenText('the engine is not running; monitoring through the browser input'));
	}
	studioApplyMonitor(false, true);
}
function studioApplyMonitor(from_user, force_tap_device, pressed_ch) {
	var actives = (typeof studioMonitoredChannels === 'function') ? studioMonitoredChannels() : [];
	if (!actives.length && typeof studioMonitoredChannel === 'function') {
		var one = studioMonitoredChannel();
		if (one !== null && typeof one !== 'undefined') { actives = [String(one)]; }
	}
	actives = actives.map(function (ch) { return String(ch); });
	// Every monitored channel, split into app tracks (their own graph) and
	// device inputs (the engine's one Listen). A device past the engine's two
	// inputs keeps its browser tap, as before.
	var app_channels = [];
	var listen_channels = [];
	var first_device = null;
	$.each(actives, function (i, ch) {
		var one_input = (typeof studioChannelInput === 'function') ? studioChannelInput(ch) : null;
		if (one_input && typeof studioInputIsApp === 'function' && studioInputIsApp(one_input)) {
			app_channels.push(String(ch));
			return;
		}
		var one_device = !!(one_input && typeof studioInputIsDevice === 'function' && studioInputIsDevice(one_input));
		var one_listen = (one_device && typeof studioInputListenChannel === 'function')
			? Number(studioInputListenChannel(one_input)) : 0;
		if (one_device && one_listen <= 1) {
			if (first_device === null) { first_device = String(ch); }
			if (listen_channels.indexOf(one_listen) < 0) { listen_channels.push(one_listen); }
		}
	});
	var backend = (typeof studioAudioBackend === 'function') ? studioAudioBackend() : 'browser';
	var nativeish = backend !== 'browser';
	var engine_truth = (typeof studioEngineOwnsAudio === 'function') ? studioEngineOwnsAudio() : false;
	// The engine's one Listen carries one track's In chain. Several tracks can
	// share an input, so the rack belongs to the track whose Monitor was pressed
	// last; without this, opening a board on the second track kept the first
	// track's pedals until a saved board re-armed the Listen.
	var rack_channel = first_device;
	if (pressed_ch !== undefined && pressed_ch !== null && String(pressed_ch) !== ''
		&& actives.indexOf(String(pressed_ch)) >= 0) {
		var pressed_input = (typeof studioChannelInput === 'function') ? studioChannelInput(String(pressed_ch)) : null;
		var pressed_listen = (pressed_input && typeof studioInputIsDevice === 'function'
			&& studioInputIsDevice(pressed_input) && typeof studioInputListenChannel === 'function')
			? Number(studioInputListenChannel(pressed_input)) : -1;
		if (pressed_listen >= 0 && listen_channels.indexOf(pressed_listen) >= 0) {
			rack_channel = String(pressed_ch);
		}
	}
	// The engine's Listen names one of its two interface inputs; a device past
	// them has no Listen, so its browser tap stays the only path. The person's
	// own choice (Monitor through) outranks the browser's guess: choosing Direct
	// USB or Oboe must reach Monitor on a machine with no house engine, which is
	// exactly the phone case, or Monitor quietly opens the browser capture and
	// the pedals never arrive. Without a choice, the house engine's availability
	// decides as it always did.
	var picked = (typeof studioMonitorBackend === 'function') ? studioMonitorBackend() : 'engine';
	var picked_native = (picked === 'usb' || picked === 'oboe');
	var engine = !!(first_device !== null
		&& (picked_native || (nativeish && !studioMonitorEngineFailed
			&& (typeof studioEngineAvailable === 'undefined' || studioEngineAvailable !== false))));
	// Oboe is one input with no rack, so it has no track to follow. Every other
	// native path (the house engine's Listen and the direct-USB Listen) builds
	// the pressed track's chain and has to be re-armed when that track changes.
	var track_changed = !!(picked !== 'oboe' && rack_channel !== null
		&& (typeof studioListenTrack === 'undefined' || studioListenTrack === null
			|| String(studioListenTrack) !== String(rack_channel)));
	// Adding or removing a Monitor changes the strip set even when every track
	// shares one input, so the engine has to rebuild the sum.
	var listen_tracks_now = (typeof studioMonitorListenTracks === 'function')
		? studioMonitorListenTracks() : [];
	var tracks_changed = !!(picked !== 'oboe'
		&& typeof studioListenTracksSig !== 'undefined'
		&& String(studioListenTracksSig) !== studioMonitorListenSig(listen_tracks_now));
	// An unarmed app track has no graph yet. Monitor builds one for the track it
	// hears and removes it when it lets go; an armed track's input belongs to
	// the arm button. Only an app is ever attached here: a device is the engine's
	// Listen and never opens the browser capture from Monitor.
	var previous_apps = studioMonitorAppChannels || {};
	var next_apps = {};
	$.each(app_channels, function (i, ch) {
		if (typeof studioMonitorAttachApp === 'function' && studioMonitorAttachApp(ch)) { next_apps[ch] = true; }
	});
	$.each(previous_apps, function (ch) {
		if (!next_apps[ch] && typeof studioMonitorDetachApp === 'function') { studioMonitorDetachApp(ch); }
	});
	studioMonitorAppChannels = next_apps;
	studioMonitorAppChannel = app_channels.length ? app_channels[0] : null;
	// A device heard through the browser needs its capture open. Only a person's
	// press (or the engine's own refusal) opens one; a restored Monitor waits for
	// a gesture rather than asking for the microphone on page load.
	if (from_user || force_tap_device) {
		var previous_device = studioMonitorDeviceChannel;
		studioMonitorDeviceChannel = (!engine_truth && !engine && first_device !== null
			&& typeof studioMonitorAttachDevice === 'function'
			&& studioMonitorAttachDevice(first_device)) ? String(first_device) : null;
		if (previous_device !== null && previous_device !== studioMonitorDeviceChannel
			&& typeof studioMonitorDetachDevice === 'function') {
			studioMonitorDetachDevice(previous_device);
		}
	}
	// The engine owns the monitor, so a browser capture from an earlier press
	// must close now rather than at the next poll: it could play the same input
	// a second time while the engine's Listen plays it too.
	if (engine_truth && studioMonitorDeviceChannel !== null) {
		if (typeof studioMonitorDetachDevice === 'function') { studioMonitorDetachDevice(studioMonitorDeviceChannel); }
		studioMonitorDeviceChannel = null;
	}
	$.each(studioAudio.channels, function (ch, c) {
		if (!c.monGain) { return; }
		var on = actives.indexOf(String(ch)) >= 0;
		var ch_input = (typeof studioChannelInput === 'function') ? studioChannelInput(ch) : null;
		var ch_app = !!(ch_input && typeof studioInputIsApp === 'function' && studioInputIsApp(ch_input));
		// Whether this channel is a device input the engine Listen carries. It is
		// per channel, so a guitar monitored beside an app track still goes to the
		// engine rather than doubling on a browser tap.
		var ch_device = !!(ch_input && typeof studioInputIsDevice === 'function' && studioInputIsDevice(ch_input));
		var ch_listen = (ch_device && typeof studioInputListenChannel === 'function')
			? Number(studioInputListenChannel(ch_input)) : 0;
		var engine_path = !!(ch_device && ch_listen <= 1 && (picked_native || nativeish)
			&& listen_channels.length > 0);
		var listening = engine_path && (studioEngineListening || studioListenActive || from_user);
		// The engine owes this input's monitor from the moment Record is pressed,
		// before the first 750 ms poll confirms the take. Keep the browser tap
		// silent now so the same guitar is never heard twice.
		if (ch_device && engine_truth) { listening = true; }
		// While an engine take records with its live input armed, the take's own
		// monitor is what the device hears. The browser tap must stay off or the
		// same guitar is heard twice. A refused take leaves studioEngineRecording
		// false, so the browser recorder still gets its capture.
		if (ch_device && on && studioEngineRecording && studioEngineMonitorArmed) { listening = true; }
		// An app is live through the channel output while it is patched; Monitor
		// swaps it to the In chain, the signal the take records. A device joins
		// the same output only while Monitor is on and the engine is not listening.
		var ch_drums = !!(ch_app && ch_input && String(ch_input['app'] || '') === 'drums');
		var app_monitor = ch_app && on && !!ch_input;
		// The kit is heard only while its channel is the one being monitored: it
		// is an instrument rather than a player, so patching it in does not open
		// a speaker on its own. Every other app stays live while patched.
		var live = (!ch_drums && ch_app && !app_monitor) || (on && !ch_app && !!ch_input && !listening);
		if (c.live) { c.live.gain.value = live ? 1 : 0; }
		// A monitored kit the engine is available for is heard on the engine's own
		// output, not through the browser's default sink. The engine's live kit is
		// opened by studioDrumsLiveSync below, and its gain is its channel routing.
		var engine_drums = ch_drums && (typeof studioDrumsLiveWanted === 'function') && studioDrumsLiveWanted();
		c.monGain.gain.value = (app_monitor && !engine_drums) ? 1 : 0;
		if (ch_device && engine_truth) { c.monGain.gain.value = 0; }
	});
	if (from_user && !studioEngineRecording && typeof studioListenStart === 'function') {
		if (engine && listen_channels.length) {
			// Stop the browser capture before the engine opens the input, so the
			// two never overlap even for one buffer.
			if (typeof studioInputReleaseForMonitor === 'function') { studioInputReleaseForMonitor(); }
			var wanted = (listen_channels.length > 1) ? listen_channels : listen_channels[0];
			if (!studioListenActive) { studioListenStart(false, listen_channels[0], rack_channel, true, wanted); }
			else if (track_changed || tracks_changed || listen_channels.length > 1
				|| (typeof studioListenChannel !== 'undefined' && studioListenChannel !== null
					&& Number(studioListenChannel) !== listen_channels[0])) {
				// A different input set is the monitor now: the engine allows one
				// Listen, so stop the old set and start the new one.
				studioListenStop(listen_channels[0], rack_channel, wanted);
			}
		}
		else if (studioListenActive) { studioListenStop(); }
	}
	if (typeof studioMonitorButtonRender === 'function') { studioMonitorButtonRender(); }
	// The live kit follows Monitor and the sound choice: a monitor on the drums
	// opens the engine's output, and leaving it releases the UM2 after a quiet
	// spell (or at once when the panel goes back to the browser).
	if (typeof studioDrumsLiveSync === 'function') { studioDrumsLiveSync(!!from_user); }
	// The engine's kit follows the same rule, so a Monitor press re-sends its
	// channel gains as part of the transport plan.
	if (from_user && typeof studioEngineClipsChanged === 'function') { studioEngineClipsChanged(); }
}

// Persist an app-wide preference (capture quality) without rebuilding the
// window: the studio endpoint stores settings and hands back markup we ignore.
// A save that touched the pedalboard library also answers with the house's
// merged list; take it so a board saved on another machine appears here too.
function studioSaveSettings(settings) {
	// Only a library save can change the dropdown's order; a zoom or capture save
	// must not move the board the person is looking at.
	var saved_boards = false;
	var saved_racks = false;
	$.each(settings || [], function (i, entry) {
		if (entry && entry.setting === 'pedalboards') { saved_boards = true; }
		if (entry && entry.setting === 'master_racks') { saved_racks = true; }
	});
	$.ajax({
		url: '/manager/studio',
		type: 'GET',
		data: { timestamp: Date.now(), data: JSON.stringify({ settings: settings }) },
		success: function (reply) {
			if (!reply || !reply.settings) { return; }
			if (saved_boards && reply.settings.pedalboards !== undefined) {
				var library;
				try { library = JSON.parse(reply.settings.pedalboards); } catch (e) { library = null; }
				if (library && typeof library.length === 'number') {
					var select = studioDom('#studio_board_presets');
					var chosen_name = select.find('option:selected').text();
					window.jawnos_studio_pedalboards = library;
					if (typeof studioBoardPresetsRefresh === 'function') { studioBoardPresetsRefresh(); }
					// The merged order may differ; keep the same board selected by name.
					if (chosen_name) {
						select.find('option').each(function () {
							if ($(this).text() === chosen_name) { select.val($(this).val()); return false; }
						});
					}
				}
			}
			if (saved_racks && reply.settings.master_racks !== undefined) {
				var racks;
				try { racks = JSON.parse(reply.settings.master_racks); } catch (e) { racks = null; }
				if (!racks || typeof racks.length !== 'number') { return; }
				var rack_select = studioDom('#studio_master_presets');
				var rack_name = rack_select.find('option:selected').text();
				window.jawnos_studio_master_racks = racks;
				if (typeof studioMasterRackPresetsRefresh === 'function') { studioMasterRackPresetsRefresh(); }
				// The merged order may differ; keep the same rack selected by name.
				if (rack_name) {
					rack_select.find('option').each(function () {
						if ($(this).text() === rack_name) { rack_select.val($(this).val()); return false; }
					});
				}
			}
		}
	});
}

// What the browser reports about the round trip, so the record offset can be
// sanity-checked instead of guessed at.
function studioUpdateLatencyInfo() {
	var el = studioDom('#studio_latency_info');
	if (!el.length) { return; }
	var ctx = studioAudio.ctx;
	if (!ctx) { el.text('engine idle'); return; }
	var ch = studioSelectedChannel;
	var m = mixer[ch] && mixer[ch].media;
	var base = ctx.baseLatency || 0;
	var out = ctx.outputLatency || 0;
	var parts = ['output ' + Math.round((base + out) * 1000) + ' ms (' + studioAudioLabel('base') + ' ' + Math.round(base * 1000) + ' · ' + studioAudioLabel('out') + ' ' + Math.round(out * 1000) + ')'];
	if (ctx.sampleRate) { parts.push(studioAudioLabel('rate') + ' ' + ctx.sampleRate + ' Hz'); }
	if (m && m.latency > 0) { parts.push('input ' + Math.round(m.latency * 1000) + ' ms'); }
	parts.push('offset ' + Math.round(studioRecordOffset(ch) * 1000) + ' ms');
	parts.push('hint ' + studioLatencyHint());
	el.text(parts.join(' · '));
}

// A translated word for the latency readout; translate.js may not be loaded in
// every shell, so fall back to the English text.
function studioAudioLabel(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

// One plain object describing what the browser actually gave this studio, so
// the WebAudio path can be measured before a native engine replaces it. Read
// only: it never builds a context or changes the graph.
function studioAudioReport() {
	var ctx = studioAudio.ctx || null;
	var probe = studioAudio.probe || null;
	var delay = (studioAudio.recorderStartDelayMs === undefined) ? null : studioAudio.recorderStartDelayMs;
	return {
		userAgent: (typeof navigator !== 'undefined') ? navigator.userAgent : null,
		state: ctx ? ctx.state : null,
		sampleRate: ctx ? ctx.sampleRate : null,
		sampleRateAsked: studioSampleRate(),
		latencyHintAsked: studioLatencyHint(),
		baseLatency: (ctx && typeof ctx.baseLatency === 'number') ? ctx.baseLatency : null,
		outputLatency: (ctx && typeof ctx.outputLatency === 'number') ? ctx.outputLatency : null,
		roundTrip: probe ? {
			seconds: probe.seconds,
			ms: probe.ms,
			measured: 'output + air + input',
			echoes: probe.echoes,
			of: probe.of,
			at: probe.at
		} : null,
		recorderStartDelayMs: delay,
		capturedAt: new Date().toISOString()
	};
}
window.studioAudioReport = studioAudioReport;

// ---- round-trip latency meter ----------------------------------------------
// Plays a few clicks out of the speakers and times the echo on the microphone
// on the AudioContext clock. What it reports is the monitoring round trip -
// output + air + input - which is the number that decides whether playing along
// through the app feels late. Speakers, not headphones, and a quiet room.

var studioLatencyProbeSource = [
	"class StudioLatencyProbe extends AudioWorkletProcessor {",
	"  constructor() {",
	"    super();",
	"    this.phase = 'idle'; this.after = 0; this.threshold = 0.05; this.fired = false;",
	"    this.port.onmessage = (e) => {",
	"      const d = e.data || {};",
	"      if (d.phase === 'ambient' || d.phase === 'idle') { this.phase = d.phase; }",
	"      else if (d.phase === 'arm') { this.phase = 'arm'; this.after = d.after || 0; this.threshold = d.threshold || 0.05; this.fired = false; }",
	"    };",
	"  }",
	"  process(inputs) {",
	"    const ch = inputs[0] && inputs[0][0];",
	"    if (ch) {",
	"      let peak = 0, at = 0;",
	"      for (let i = 0; i < ch.length; i++) { const v = ch[i] < 0 ? -ch[i] : ch[i]; if (v > peak) { peak = v; at = i; } }",
	"      if (this.phase === 'ambient') { this.port.postMessage({ level: peak, ambient: 1 }); }",
	"      else if (this.phase === 'arm' && !this.fired && peak > this.threshold && currentTime >= this.after) {",
	"        this.fired = true;",
	"        this.port.postMessage({ hit: currentTime + at / sampleRate });",
	"      }",
	"    }",
	"    return true;",
	"  }",
	"}",
	"registerProcessor('studio-latency-probe', StudioLatencyProbe);"
].join('\n');

var studioLatencyProbeLoaded = false;

function studioSleep(ms) { return new Promise(function (resolve) { setTimeout(resolve, ms); }); }

// A short broadband click (a decaying noise burst) with a sharp onset.
function studioLatencyClick(ctx) {
	var rate = ctx.sampleRate;
	var len = Math.max(1, Math.floor(rate * 0.004));
	var buf = ctx.createBuffer(1, len, rate);
	var d = buf.getChannelData(0);
	for (var i = 0; i < len; i++) { d[i] = (Math.random() * 2 - 1) * Math.pow(1 - (i / len), 2); }
	return buf;
}

async function studioLatencyMeter() {
	var out = studioDom('#studio_latency_result');
	var ctx = studioContext();
	if (!ctx) { return; }
	if (!ctx.audioWorklet) { out.text('this browser cannot measure'); return; }
	out.text('measuring\u2026');

	var stream;
	try {
		stream = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: false, noiseSuppression: false, autoGainControl: false } });
	} catch (e) {
		out.text('microphone refused');
		return;
	}

	try {
		if (!studioLatencyProbeLoaded) {
			var url = URL.createObjectURL(new Blob([studioLatencyProbeSource], { type: 'application/javascript' }));
			await ctx.audioWorklet.addModule(url);
			URL.revokeObjectURL(url);
			studioLatencyProbeLoaded = true;
		}
	} catch (e) {
		out.text('probe failed to load');
		stream.getTracks().forEach(function (t) { t.stop(); });
		return;
	}

	var source = ctx.createMediaStreamSource(stream);
	var node = new AudioWorkletNode(ctx, 'studio-latency-probe');
	var sink = ctx.createGain();
	sink.gain.value = 0;
	source.connect(node);
	node.connect(sink).connect(ctx.destination);

	var ambient = 0;
	var hits = [];
	node.port.onmessage = function (e) {
		var d = e.data || {};
		if (d.ambient && d.level > ambient) { ambient = d.level; }
		if (d.hit !== undefined) { hits.push(d.hit); }
	};

	// learn the room noise, so the echo threshold sits above it
	node.port.postMessage({ phase: 'ambient' });
	await studioSleep(500);
	node.port.postMessage({ phase: 'idle' });

	var threshold = Math.max(0.05, ambient * 4);
	var click = studioLatencyClick(ctx);
	var delays = [];

	for (var n = 0; n < 3; n++) {
		var when = ctx.currentTime + 0.25;
		node.port.postMessage({ phase: 'arm', after: when, threshold: threshold });
		var src = ctx.createBufferSource();
		src.buffer = click;
		var gain = ctx.createGain();
		gain.gain.value = 0.6;
		src.connect(gain).connect(ctx.destination);
		src.start(when);
		var seen = hits.length;
		await studioSleep(500);
		if (hits.length > seen) { delays.push(hits[hits.length - 1] - when); }
	}

	source.disconnect();
	node.disconnect();
	sink.disconnect();
	stream.getTracks().forEach(function (t) { t.stop(); });

	if (!delays.length) {
		out.text('no echo heard \u2014 use speakers, not headphones, and stay quiet');
		return;
	}
	delays.sort(function (a, b) { return a - b; });
	var median = delays[Math.floor(delays.length / 2)];
	studioAudio.probe = {
		seconds: median,
		ms: Math.round(median * 1000),
		echoes: delays.length,
		of: 3,
		at: new Date().toISOString()
	};
	out.text(Math.round(median * 1000) + ' ms (' + delays.length + '/3 echoes)');
	console.log(JSON.stringify(studioAudioReport()));
}


// ---- the backend picker ----------------------------------------------------
// Four names, matching the select beside the meter and the route's own list.
// `javascript` stays in the page, so its number is the browser probe; the native
// names are measured by the engine behind POST /manager/studio/latency.
var studioLatencyBackends = [ 'javascript', 'alsa', 'pipewire', 'jack' ];

function studioLatencyMeasure() {
	var out = studioDom('#studio_latency_result');
	if (!out.length) { return; }
	var backend = studioDom('#studio_latency_backend').val() || 'javascript';
	if (studioLatencyBackends.indexOf(backend) < 0) { backend = 'javascript'; }
	if (backend === 'javascript') { return studioLatencyMeter(); }

	out.text(studioAudioLabel('measuring') + '\u2026');
	$.ajax({
		url: '/manager/studio/latency',
		type: 'POST',
		data: { backend: backend },
		dataType: 'json',
		success: function (data) {
			if (data && data.ok === true && typeof data.ms === 'number') {
				// The patch-cable loopback is the device's whole round trip, output
				// plus capture. It is the one measured number a native take can use
				// in place of the browser's separate guesses (see studioRecordOffset).
				studioAudio.engineLatency = data.ms / 1000;
				out.text(backend + ' ' + data.ms + ' ms' + (data.device ? ' (' + data.device + ')' : ''));
				return;
			}
			studioAudio.engineLatency = 0;
			out.text(backend + ': ' + ((data && data.error) ? data.error : studioAudioLabel('the audio engine did not answer')));
		},
		error: function (xhr) {
			var data = xhr && xhr.responseJSON;
			studioAudio.engineLatency = 0;
			out.text(backend + ': ' + ((data && data.error) ? data.error : studioAudioLabel('the audio engine did not answer')));
		}
	});
}

// ---- the engine take panel -------------------------------------------------
// The panel beside the latency readout speaks to the native engine through
// POST /manager/studio/take; the WebAudio graph above is not involved. A take
// is armed with a length and a track plan, read back with `status` every 750 ms
// while it records, and each strip's gain/pan slider sends one `param`.
// A number the engine did not report is shown as an em dash, never guessed.

var studioEngineTimer = 0;
// True while an engine take is recording. The rack knobs post to the engine
// only while it is the path that is playing; the browser graph stays the path
// when this is false and live listening is off.
var studioEngineRecording = false;
// The engine's configured capture width, from the last status reply. The Input
// pickers offer that many channels; two until the engine answers, which is the
// contract's fallback. Never invent a second key for it.
var studioEngineDeviceChannels = 2;
// The engine's sample rate, from the last status reply. A count-in's punch-in
// position is stamped on the take in the engine's frames, not the browser's.
var studioEngineDeviceRate = 48000;
// The plan the running take armed, so a strip can say which input and width it
// recorded even when the engine's status does not echo them back.
var studioEnginePlanArmed = null;
// The live input the running take last reported. It can become true mid-take
// (the transport's Monitor button arms it with a gain param), so the button
// reads this rather than the saved setting while the take records.
var studioEngineMonitorArmed = false;
// The monitor bus gain the engine last reported, 0 to 4. `monitor_input` stays
// true when the gain is 0, so the pressed state needs both to say silence.
var studioEngineMonitorLevel = 1;
// The take the transport's Record button armed on the engine. It keeps the
// channel each engine track records, the rate its frame counts are in, and the
// song position the first sample belongs to, so the WAV can become a normal
// take when the engine closes it. `imported` makes the status poll and the stop
// answer share one finish path.
var studioEngineTakeArmed = null;
// The engine's last take refusal, so the browser fallback can show the same
// sentence after the take start has already returned.
var studioEngineLastError = '';

// What the transport is actually doing: the engine or this browser. The badge
// beside the controls is the answer for a person, not a diagnostic. It reads
// the same flags the audio path reads, so an engine refusal shows immediately.
function studioAudioPathRender() {
	var el = studioDom('#studio_audio_path');
	if (!el.length) { return; }
	var status = (mixer['time'] && mixer['time']['status']) || 'stop';
	var backend = (typeof studioAudioBackend === 'function') ? studioAudioBackend() : 'browser';
	var recording = (status == 'record');
	var engine_play = !!(mixer['time'] && mixer['time']['engine_transport']);
	var engine_ready = (backend === 'engine')
		&& (typeof studioEngineAvailable === 'undefined' || studioEngineAvailable !== false);
	var side;
	var label;
	if (recording) {
		side = studioEngineRecording ? 'engine' : 'browser';
		label = studioAudioLabel(studioEngineRecording ? 'Engine recording' : 'Browser recording');
	}
	else if (status == 'play') {
		side = engine_play ? 'engine' : 'browser';
		label = studioAudioLabel(engine_play ? 'Engine playback' : 'Browser playback');
	}
	else {
		side = engine_ready ? 'engine' : 'browser';
		label = studioAudioLabel(side === 'engine' ? 'Engine ready' : 'Browser');
	}
	var device = (typeof studioOutputLabel === 'function') ? studioOutputLabel() : '';
	if (side === 'engine' && device) { label += ' \u00b7 ' + device; }
	el.text(label)
		.removeClass('engine browser recording playback')
		.addClass(side)
		.toggleClass('recording', recording);
}

function studioEngineAnswer(data) {
	if (!data || typeof data !== 'object') {
		return { ok: false, error: studioAudioLabel('the audio engine did not answer') };
	}
	return data;
}

function studioEngineShowError(text) {
	var el = studioDom('#studio_engine_error');
	if (el.length) { el.text(text || ''); }
}

// The engine serves one control socket at a time: while a take or another poll
// owns it, a request is refused with this sentence. That is a wait, not a dead
// engine, so callers retry rather than dropping the audio path to the browser.
function studioEngineBusy(answer) {
	return !!(answer && /a client is already connected/i.test(String(answer.error || '')));
}

// One truth for "the engine is the audio path": the page picked it and its
// socket has not been reported dead. A transient busy reply never clears it.
function studioEngineOwnsAudio() {
	return (typeof studioAudioBackend === 'function' && studioAudioBackend() === 'engine')
		&& (typeof studioEngineAvailable === 'undefined' || studioEngineAvailable !== false);
}

// A coalesced retry for a busy status poll, so the 750 ms interval and the
// 200 ms retry do not multiply into a crowd of requests on the one socket.
var studioEngineBusyTimer = 0;
function studioEngineBusyRetry() {
	if (studioEngineBusyTimer) { return; }
	studioEngineBusyTimer = setTimeout(function () {
		studioEngineBusyTimer = 0;
		studioEngineStatus();
	}, 200);
}

function studioEngineFailed(xhr) {
	var data = xhr && xhr.responseJSON;
	// A busy socket refused this request; it did not fail. Ask again shortly.
	if (studioEngineBusy(data)) { studioEngineBusyRetry(); return; }
	studioEnginePollStop();
	studioEngineRecording = false;
	if (mixer['time']) { mixer['time']['engine_take'] = false; }
	studioEngineShowError((data && data.error) ? data.error : studioAudioLabel('the audio engine did not answer'));
	studioEngineStatusFailed = true;
	studioEngineRecheckStart();
	studioAudioPathRender();
}

function studioEnginePollStart() {
	studioEngineRecheckStop();
	if (studioEngineTimer) { return; }
	studioEngineTimer = setInterval(studioEngineStatus, 750);
}

function studioEnginePollStop() {
	if (studioEngineTimer) { clearInterval(studioEngineTimer); studioEngineTimer = 0; }
}

// A failed status request or an engine that is not running yet is a state, not
// a verdict: the engine may still be starting, and the manager worker may have
// been restarting when the page loaded. Keep a slow recheck so Record and Play
// recover to the engine path; one failure must not strand the page on the
// browser, whose capture cannot reach the interface the engine owns and whose
// playback does not leave through it.
var studioEngineRecheckTimer = 0;
// A status answer that said the engine was not there. The next good answer is
// a recovery, and a Monitor that was on during the gap is handed back to the
// engine Listen then; otherwise it would stay on a browser tap that cannot
// reach the interface the engine owns.
var studioEngineStatusFailed = false;
function studioEngineRecheckStart() {
	if (studioEngineRecheckTimer) { return; }
	studioEngineRecheckTimer = setTimeout(function () {
		studioEngineRecheckTimer = 0;
		if (!studioDom('#studio_engine_panel').length) { return; }
		studioEngineStatus();
	}, 4000);
}

function studioEngineRecheckStop() {
	if (studioEngineRecheckTimer) { clearTimeout(studioEngineRecheckTimer); studioEngineRecheckTimer = 0; }
}

// ---- one Input/Source pair per engine track ---------------------------------
// The Tracks count decides how many rows there are; each row picks the
// interface channel the engine track records and whether it reads one channel
// or the stereo pair. The rows keep a hidden #studio_engine_inputs carrying the
// comma list other code still reads, so the old path is never surprised.

function studioEngineInputRow(index, channels) {
	var row = $('<div class="studio_engine_input_row"></div>').attr('data-track', index).attr('channels', channels)
		.css({ margin: '2px 0' });
	var input = $('<select class="studio_engine_input_pick"></select>').attr('data-track', index)
		.attr('hint', studioAudioLabel('Which interface channel this engine track records'));
	for (var n = 1; n <= channels; n++) {
		input.append($('<option></option>').val(n - 1).text(studioAudioLabel('Input') + ' ' + n));
	}
	var source = $('<select class="studio_engine_source_pick"></select>').attr('data-track', index)
		.attr('hint', studioAudioLabel('Mono records one channel; stereo reads the pair at half each'));
	source.append($('<option value="1"></option>').text(studioAudioLabel('Mono')));
	source.append($('<option value="2"></option>').text(studioAudioLabel('Stereo')));
	row.append($('<span></span>').text(studioAudioLabel('Track') + ' ' + (index + 1)).css({ 'margin-right': '6px' }));
	row.append(input);
	row.append($('<label></label>').css({ 'margin-left': '8px' }).append($('<span></span>').text(studioAudioLabel('Source') + ' ')).append(source));
	return row;
}

// A stereo row claims input and input+1, so the last channel cannot be one.
// The engine refuses it too; the UI simply never offers it.
function studioEngineSourceSync(row) {
	if (!row || !row.length) { return; }
	var input = parseInt(row.find('.studio_engine_input_pick').val(), 10);
	var source = row.find('.studio_engine_source_pick');
	var pairs = source.find('option[value="2"]');
	var last = isNaN(input) ? false : (input >= studioEngineDeviceChannels - 1);
	pairs.prop('disabled', last);
	if (last && source.val() === '2') { source.val('1'); }
}

// Keep the hidden comma list in step with the pickers. The plan and any code
// that still reads #studio_engine_inputs see the same number for a track.
function studioEngineInputSync() {
	var inputs = [];
	studioDom('#studio_engine_inputs_rows .studio_engine_input_row').each(function () {
		var value = parseInt($(this).find('.studio_engine_input_pick').val(), 10);
		inputs.push(isNaN(value) ? 0 : value);
	});
	studioDom('#studio_engine_inputs').val(inputs.join(','));
}

function studioEngineInputRows() {
	var box = studioDom('#studio_engine_inputs_rows');
	if (!box.length) { return; }
	var count = parseInt(studioDom('#studio_engine_tracks').val(), 10);
	if (!(count >= 1)) { count = 1; }
	if (count > 8) { count = 8; }
	box.children('.studio_engine_input_row').slice(count).remove();
	for (var i = 0; i < count; i++) {
		var row = box.children('.studio_engine_input_row').eq(i);
		// Rebuild only a row whose channel list changed: a count change or a
		// device_channels refresh keeps every choice the person already made.
		if (!row.length || parseInt(row.attr('channels'), 10) !== studioEngineDeviceChannels) {
			var previous = row.length ? {
				input: row.find('.studio_engine_input_pick').val(),
				source: row.find('.studio_engine_source_pick').val()
			} : null;
			var fresh = studioEngineInputRow(i, studioEngineDeviceChannels);
			if (row.length) { row.replaceWith(fresh); } else { box.append(fresh); }
			row = fresh;
			// A channel that no longer exists falls back to the first input.
			if (previous && previous.input !== null) { row.find('.studio_engine_input_pick').val(previous.input); }
			if (previous && previous.source !== null) { row.find('.studio_engine_source_pick').val(previous.source); }
			if (row.find('.studio_engine_input_pick').val() === null) { row.find('.studio_engine_input_pick').val(0); }
		}
		row.attr('data-track', i);
		studioEngineSourceSync(row);
	}
	studioEngineInputSync();
}

// The engine puts one track's fields at the top level and adds a `tracks` array
// only when a take has more than one, so a one-track take still gets a row.
function studioEngineStrips(data) {
	if (Array.isArray(data.tracks) && data.tracks.length) { return data.tracks; }
	if (typeof data.frames === 'number' || typeof data.dropped === 'number') { return [ data ]; }
	return [];
}

function studioEngineNumber(value) {
	return (typeof value === 'number' && isFinite(value)) ? String(value) : '\u2014';
}

function studioEngineRow(index) {
	var row = $('<div class="studio_engine_strip"></div>').attr('data-track', index).css({ margin: '2px 0' });
	var slider = { width: '80px', 'vertical-align': 'middle' };
	row.append($('<span class="studio_engine_state"></span>').css({ 'margin-right': '8px' }));
	row.append($('<span class="studio_engine_frames"></span>').css({ 'margin-right': '8px' }));
	row.append($('<span class="studio_engine_dropped"></span>').css({ 'margin-right': '8px' }));
	row.append($('<span class="studio_engine_track_input"></span>').css({ 'margin-right': '8px' }));
	row.append($('<label></label>').append($('<span></span>').text(studioAudioLabel('Gain') + ' ')).append(
		$('<input type="range" class="studio_engine_gain" min="0" max="4" step="0.01">')
			.attr('data-track', index).css(slider)
	));
	row.append($('<label></label>').css({ 'margin-left': '8px' }).append($('<span></span>').text(studioAudioLabel('Pan') + ' ')).append(
		$('<input type="range" class="studio_engine_pan" min="-1" max="1" step="0.01">')
			.attr('data-track', index).css(slider)
	));
	return row;
}

// A strip says which input and width it recorded, e.g. `in 1 · mono`. The
// take line reports each track's input, but its `channels` is the take's
// granted capture width, not one track's source; the width is ours to remember
// from the plan this page armed.
function studioEngineTrackSummary(track, index) {
	var armed = (studioEnginePlanArmed && studioEnginePlanArmed[index]) ? studioEnginePlanArmed[index] : null;
	// A channel send has no device input: the engine reports the upstream
	// track instead, so the row names what feeds it rather than an empty input.
	if (typeof track.from === 'number') {
		return studioAudioLabel('from') + ' ' + (track.from + 1);
	}
	var input = (typeof track.input === 'number') ? track.input : (armed ? armed.input : null);
	if (typeof input !== 'number' || isNaN(input)) { return ''; }
	var channels = (armed && armed.channels === 2) ? 2 : 1;
	return studioAudioLabel('in') + ' ' + (input + 1) + ' \u00b7 ' + (channels === 2 ? studioAudioLabel('stereo') : studioAudioLabel('mono'));
}

function studioEngineRender(data) {
	var box = studioDom('#studio_engine_strips');
	if (!box.length) { return; }
	var strips = studioEngineStrips(data);
	var state = (typeof data.state === 'string') ? data.state : '';
	studioEngineMonitorArmed = (data.monitor_input === true);
	if (typeof data.monitor_gain === 'number' && isFinite(data.monitor_gain)) {
		studioEngineMonitorLevel = data.monitor_gain;
	}
	// A take can arm its live input after it started, so the transport's
	// pressed state follows the engine's report, not the saved setting.
	if (typeof studioMonitorButtonRender === 'function') { studioMonitorButtonRender(); }

	// The monitor ring's dropped frames are a measurement, not an error: a
	// small readout beside the strips, never a pedal lamp.
	var monitor = (typeof data.monitor_dropped === 'number' && isFinite(data.monitor_dropped)) ? data.monitor_dropped : null;
	studioDom('#studio_engine_monitor').text(monitor === null ? '' : studioAudioLabel('monitor dropped') + ' ' + monitor);

	box.children('.studio_engine_strip').slice(strips.length).remove();

	for (var i = 0; i < strips.length; i++) {
		var track = strips[i] || {};
		var row = box.children('.studio_engine_strip').eq(i);
		if (!row.length) { row = studioEngineRow(i); box.append(row); }
		row.attr('data-track', i);
		row.find('.studio_engine_state').text(state || '\u2014');
		row.find('.studio_engine_frames').text(studioAudioLabel('frames') + ' ' + studioEngineNumber(track.frames));
		row.find('.studio_engine_dropped').text(studioAudioLabel('dropped') + ' ' + studioEngineNumber(track.dropped));
		row.find('.studio_engine_track_input').text(studioEngineTrackSummary(track, i));
		var gain = row.find('.studio_engine_gain').show();
		var pan = row.find('.studio_engine_pan').show();
		// A slider being dragged keeps its own position until it is let go.
		if (!gain.is(':focus') && typeof track.gain === 'number') { gain.val(track.gain); }
		if (!pan.is(':focus') && typeof track.pan === 'number') { pan.val(track.pan); }
	}

	if (!strips.length) {
		// Idle, or a take that has not reported a track yet: the state alone.
		var only = box.children('.studio_engine_strip').eq(0);
		if (!only.length) { only = studioEngineRow(0); box.append(only); }
		only.find('.studio_engine_state').text(state || '\u2014');
		only.find('.studio_engine_frames').text('');
		only.find('.studio_engine_dropped').text('');
		only.find('.studio_engine_track_input').text('');
		only.find('.studio_engine_gain, .studio_engine_pan').hide();
	}
}

function studioEngineStatus() {
	if (!studioDom('#studio_engine_panel').length) { studioEnginePollStop(); studioEngineRecheckStop(); return; }
	$.ajax({
		url: '/manager/studio/take',
		type: 'POST',
		data: { action: 'status' },
		dataType: 'json',
		success: function (data) {
			data = studioEngineAnswer(data);
			// A take or another poll owns the socket: retry without touching the
			// availability, recording or strip state, and keep polling.
			if (studioEngineBusy(data)) { studioEngineBusyRetry(); return; }
			studioEngineInstalled = (data.installed === 1 || data.ok === true);
			// The socket may be down while the binary is staged; Monitor reads this
			// to choose the engine's Listen or the browser capture.
			studioEngineAvailable = (data.available === 1);
			if (typeof studioAudioBackendReset === 'function') { studioAudioBackendReset(); }
			if (data.ok !== true) {
				studioEnginePollStop();
				studioEngineStatusFailed = true;
				// The engine may still be starting, or the manager worker may have
				// restarted under the page. A slow retry is what moves Record and
				// Play back to the engine instead of leaving them on the browser.
				studioEngineRecheckStart();
				// The socket is gone, so a confirmed Listen cannot still be playing.
				studioEngineListening = false;
				// A take we can no longer read is not recording; the browser
				// metronome is not suppressed by a dead engine.
				if (mixer['time']) { mixer['time']['engine_take'] = false; }
				// The frames we last drew belong to a take we can no longer read.
				jQuery('#studio_engine_strips').empty();
				jQuery('#studio_engine_monitor').text('');
				studioEngineShowError(data.error || studioAudioLabel('the audio engine did not answer'));
				// A dead socket means Monitor must return to the browser tap.
				if (typeof studioApplyMonitor === 'function') { studioApplyMonitor(); }
				return;
			}
			studioEngineRecheckStop();
			var engine_recovered = studioEngineStatusFailed;
			studioEngineStatusFailed = false;
			if (typeof data.device_channels === 'number' && data.device_channels >= 1) {
				studioEngineDeviceChannels = Math.floor(data.device_channels);
			}
			if (typeof data.rate === 'number' && data.rate >= 1) {
				studioEngineDeviceRate = Math.floor(data.rate);
			}
			// The engine's capture width is known only once it answers; build
			// the Input pickers from it, keeping any choice already made.
			studioEngineInputRows();
			if (typeof data.error === 'string' && data.error.length) { studioEngineShowError(data.error); }
			var wasRecording = studioEngineRecording;
			studioEngineRecording = (data.state === 'recording');
			// The engine take owns the click while it records; a completed or
			// failed take hands the browser metronome back.
			if (mixer['time']) { mixer['time']['engine_take'] = studioEngineRecording; }
			studioEngineRender(data);
			// A take that ends on its own (the engine's length bound, or the
			// Configure panel's Stop) is still a take: import the closed WAV.
			if (wasRecording && !studioEngineRecording && studioEngineTakeArmed) { studioEngineTakeFinish(data); }
			if (typeof studioApplyMonitor === 'function') { studioApplyMonitor(); }
			// A Monitor that stayed on through the outage goes back to the engine
			// Listen now that the socket answers; the browser tap from the gap
			// cannot hear an interface the engine holds.
			if (engine_recovered && typeof studioApplyMonitor === 'function'
				&& typeof studioMonitoredChannels === 'function' && studioMonitoredChannels().length) {
				studioApplyMonitor(true, false, (typeof studioMonitoredChannel === 'function') ? studioMonitoredChannel() : undefined);
			}
			studioAudioPathRender();
			if (studioEngineRecording) { studioEnginePollStart(); }
			else { studioEnginePollStop(); }
		},
		error: studioEngineFailed
	});
}

// The engine take arms each track's own rack now, not one global chain:
// channel `ch` is engine track `ch-1`, its input comes from that track's Input
// picker (defaulting to the track's own number), its width from its Source
// picker, and only the enabled (unbypassed) inserts travel. The array is the
// engine's own per-track plan shape.
function studioEngineInputList() {
	var text = String(studioDom('#studio_engine_inputs').val() || '').replace(/^\s+|\s+$/g, '');
	if (!text.length) { return []; }
	return text.split(',').map(function (part) {
		part = part.replace(/^\s+|\s+$/g, '');
		// A valid channel goes as a number; a typo stays a string so the route
		// refuses it instead of silently recording the wrong input.
		return /^\+?\d+$/.test(part) ? parseInt(part, 10) : part;
	});
}

// 1 reads one channel; 2 reads the pair input/input+1, summed at half each
// before the strip. A row that cannot be stereo (the last input) is Mono here.
function studioEngineSourceList() {
	var out = [];
	studioDom('#studio_engine_inputs_rows .studio_engine_input_row').each(function () {
		var value = parseInt($(this).find('.studio_engine_source_pick').val(), 10);
		out.push(value === 2 ? 2 : 1);
	});
	return out;
}

// Every insert the native engine can build, in chain order, whether it is on
// or bypassed. A bypassed insert still travels, marked `bypass`, so pressing
// its footswitch is a live parameter instead of a new plan: the chain's shape
// never changes and the sound never stops. The browser-only Stereo Widener and
// the Loop's own bar length are the page's, so they stay behind; `skip_loop`
// keeps an Out chain's existing rule while a take keeps its own insert set.
function studioEngineChainInserts(list, skip_loop) {
	var out = [];
	(list || []).forEach(function (ins) {
		if (!ins || !ins.name) { return; }
		if (typeof studioEffectBrowserOnly === 'function' ? studioEffectBrowserOnly(ins.name) : studioEffectKind(ins.name) === 'stereowidener') { return; }
		if (skip_loop && typeof studioEffectKind === 'function' && studioEffectKind(ins.name) === 'loop') { return; }
		var kind = studioEffectKind(ins.name);
		out.push(ins.bypassed ? { name: kind, bypass: true } : kind);
	});
	return out;
}

function studioEngineTrackPlan() {
	var count = parseInt(studioDom('#studio_engine_tracks').val(), 10);
	if (!(count >= 1)) { count = 1; }
	studioEngineInputSync();
	var inputs = studioEngineInputList();
	var sources = studioEngineSourceList();
	var plan = [];
	for (var index = 0; index < count; index++) {
		var channel = studioAudio.channels[index + 1];
		var inserts = studioEngineChainInserts(channel && channel.inserts);
		var from = studioEngineTrackSend(index + 1);
		var entry = { inserts: inserts };
		if (from !== null) {
			// A channel send replaces the destination's interface input: the
			// source track's post-pedal block becomes this track's input, and
			// the engine places it in send order. `input`/`channels` would be a
			// second, contradictory answer, so they are left out.
			entry.from = from;
		}
		else {
			entry.input = (index < inputs.length ? inputs[index] : index);
			entry.channels = (index < sources.length ? sources[index] : 1);
		}
		plan.push(entry);
	}
	return plan;
}

// The take's track number is the Studio channel number (channel 1 is track 0).
// A saved channel send on the destination's input jack names its source on the
// same edge, so the take plan can carry `from` instead of an interface input.
// A send that points outside the take's track count is left for the route to
// refuse by name rather than silently recording a different input.
function studioEngineTrackSend(ch) {
	if (typeof studioPlugInfo !== 'function') { return null; }
	var plug = studioPlugInfo(ch, 'input');
	if (!plug || plug['type'] !== 'channel' || plug['sid'] === undefined || plug['sid'] === '') { return null; }
	var source = parseInt(plug['sid'], 10);
	if (!(source >= 1) || source === ch) { return null; }
	return source - 1;
}

// The master rack the engine builds: always the contract's five slots, in the
// order the page lists them. Whether a slot is heard is a bypass in the value
// list (`master_<name>.bypass`), not the insert's absence, so a footswitch moved
// mid-song is heard on the next block instead of at the next start. The Stereo
// Widener is browser-only, so it is the one slot the engine never builds.
function studioEngineMasterList() {
	var order = (typeof studioMasterOrder !== 'undefined')
		? studioMasterOrder
		: ['master_comp', 'master_eq', 'master_reverb', 'master_maximizer', 'master_limiter'];
	return order.filter(function (name) {
		return name !== 'master_stereowidener';
	});
}

// The engine take's own metronome, built only while the transport's metronome
// is on. The signature's numerator is `beats_per_bar`; the metronome volume
// knob is 0..100 and the engine's trim is 0..1 (half when the knob is absent).
function studioEngineClick() {
	if (!mixer['time'] || mixer['time']['metronome'] != 'yes') { return null; }
	var bpm = studioKnobNumber(mixer['time']['bpm'], 120) || 120;
	var beats = studioKnobNumber(String(mixer['time']['sig'] || '4/4').split('/')[0], 4) || 4;
	var volume = studioKnobNumber(studioDom('.knob_control[channel="metronome"][control="volume"]').val(), 50);
	if (!isFinite(volume)) { volume = 50; }
	return {
		bpm: bpm,
		beats_per_bar: beats,
		gain: Math.max(0, Math.min(1, volume / 100))
	};
}

// Start an engine take. With the Count-in box ticked and the engine transport
// stopped, the browser clicks the count-in (even with the metronome off) and
// the take and the transport start together on the punch-in beat. With the
// transport already playing there is no room for a browser count-in: the take
// starts at the playhead, because the engine already owns the clock and click.
function studioEngineStart() {
	studioEngineShowError('');
	var counting = studioDom('#studio_engine_count_in').is(':checked')
		&& !(mixer['time'] && mixer['time']['engine_transport'])
		&& (typeof studioEngineTransportReady === 'function' ? studioEngineTransportReady() : true);
	var count_in = counting ? (studioCountInBeats() * studioBeatSeconds()) : 0;
	if (count_in > 0) {
		var punch = mixer['time']['position'] || 0;
		var unit = studioSnapUnit();
		if (unit > 0) { punch = Math.floor(punch / unit) * unit; }
		studioEngineCountInStart(punch, count_in);
		return;
	}
	studioEngineStartNow();
}

// The raise-to-audible click gain for a count-in, taken from the metronome
// volume even when the metronome is off, exactly as the browser count-in did.
function studioEngineCountInGain() {
	var volume = studioKnobNumber(studioDom('.knob_control[channel="metronome"][control="volume"]').val(), 50);
	if (!isFinite(volume)) { volume = 50; }
	return Math.max(0, Math.min(1, volume / 100));
}

// The engine count-in: the transport starts on the device clock at the first
// beat of the pre-roll, so its own click counts the person in and no browser
// oscillator is ever heard on the wrong speaker. The clip plan is staged during
// the count-in so the punch does not open a silent gap at the song's beat 1.
function studioEngineCountInStart(punch, count_in) {
	if (!mixer['time']) { return; }
	var plan = studioEngineClipPlan();
	var staged = (plan.blocked > 0) ? null : studioEngineClipStageAll(plan);
	// The engine transport can start at a non-negative position. When the punch
	// is closer than a full count-in, start at 0 and count the remaining time.
	var start = Math.max(0, punch - count_in);
	var due = count_in - (punch - start);
	var pending = { punch: punch, staged: staged, start: start, due: due, clips: null };
	if (staged && typeof staged.then === 'function') {
		staged.then(function (clips) { pending.clips = clips; });
	}
	// A play status drives the browser playhead for the UI only; the engine owns
	// the clock and the click, and studioScheduleClicks adds no browser click.
	mixer['time']['status'] = 'play';
	mixer['time']['position'] = start;
	mixer['time']['punch_in'] = null;
	mixer['time']['pending_takes'] = null;
	if (typeof studioFlushClicks === 'function') { studioFlushClicks(); }
	// Start the transport with its click forced audible before the pending
	// marker goes up, so its own count-in guard does not swallow this start.
	// The pre-roll carries no clips: the song joins at the punch from the same
	// staged files, so the person hears the count-in alone, exactly as the old
	// browser pre-roll did. (A Promise carrying an empty plan is what the start
	// path expects; the real clips ride studioEngineCountInPlan at the punch.)
	if (typeof studioEngineTransportStart === 'function') {
		var silence = (window.Promise && window.Promise.resolve) ? window.Promise.resolve([]) : staged;
		studioEngineTransportStart(start, silence, true, null, studioEngineCountInGain());
	}
	pending.dueAt = ((window.performance && window.performance.now) ? window.performance.now() : Date.now()) + (due * 1000);
	mixer['time']['engine_count_in'] = pending;
	studioTime('start', true);
}

// The plan the count-in hands the running transport at the punch: the same
// takes, drums, synth clips and master rack a first start carries.
function studioEngineCountInPlan(pending) {
	if (!pending) { return null; }
	var fields = {};
	var clips = pending.clips || null;
	if (clips) { fields.clips_json = JSON.stringify(clips); }
	if (typeof studioEngineSends === 'function') { fields.sends_json = JSON.stringify(studioEngineSends()); }
	if (typeof studioEngineDrumPlan === 'function') {
		var drums = studioEngineDrumPlan();
		if (drums) { fields.drums_json = JSON.stringify(drums); }
	}
	if (typeof studioEngineSynthClipPlan === 'function') { fields.synth_clips_json = JSON.stringify(studioEngineSynthClipPlan()); }
	if (typeof studioEngineMasterList === 'function') {
		var master = studioEngineMasterList();
		if (master.length) { fields.master_json = JSON.stringify(master); }
	}
	if (typeof studioEngineMasterValues === 'function') {
		var values = studioEngineMasterValues();
		if (values.length) { fields.master_values_json = JSON.stringify(values); }
	}
	if (!fields.clips_json && !fields.sends_json && !fields.drums_json
		&& !fields.synth_clips_json && !fields.master_json && !fields.master_values_json) { return null; }
	return fields;
}

// Called from the transport tick. At `due` the engine transport has counted the
// person in: swap in the real plan, move to the punch and restore the true
// metronome gain on a retune (a start with no clips, so the device never
// closes), then arm the take at the punch-in frame. The transport stays open,
// so there is no gap and no second click.
function studioEngineCountInDue() {
	var pending = (mixer['time'] && mixer['time']['engine_count_in']) || null;
	if (!pending) { return; }
	var now = (window.performance && window.performance.now) ? window.performance.now() : Date.now();
	if (typeof pending.dueAt === 'number' && now < pending.dueAt) { return; }
	mixer['time']['engine_count_in'] = null;
	mixer['time']['status'] = 'play';
	var start_take = function () {
		if (typeof studioEngineStartNow === 'function') { studioEngineStartNow(pending.punch); }
	};
	var retune = function () {
		var fields = studioEngineTransportFields(pending.punch);
		var retry = function (tries) {
			studioEngineTransportPost('start', fields, function (data) {
				if (typeof studioEngineBusy === 'function' && studioEngineBusy(data) && tries > 0) {
					setTimeout(function () { retry(tries - 1); }, 150);
					return;
				}
				start_take();
			});
		};
		retry(2);
	};
	var update = studioEngineCountInPlan(pending);
	if (update && typeof studioEngineTransportPost === 'function') {
		var retry_update = function (tries) {
			studioEngineTransportPost('update', update, function (data) {
				if (typeof studioEngineBusy === 'function' && studioEngineBusy(data) && tries > 0) {
					setTimeout(function () { retry_update(tries - 1); }, 150);
					return;
				}
				retune();
			});
		};
		retry_update(2);
	} else {
		retune();
	}
	studioClockStart(pending.punch, true);
}

function studioEngineStartNow(punch) {
	var plan = studioEngineTrackPlan();
	var master = studioEngineMasterList();
	// A refused start must not hand the click back to the browser while an
	// earlier take is still recording.
	var wasRecording = studioEngineRecording;
	// While the transport runs it owns the click: the take must not bring a
	// click of its own, or a second metronome would play. The transport's click
	// is the metronome, so the take records without one.
	var transportRunning = !!(mixer['time'] && mixer['time']['engine_transport']);
	var click = transportRunning ? null : studioEngineClick();
	// A monitored track sends the live input to the take's monitor, whether or
	// not the transport runs: the engine records beside the transport and
	// monitors its input on the same output. The per-track Monitor button is the
	// only truth; an app-wide Monitor setting left at "yes" must not arm the
	// input on a take whose track is not monitored, or a recording would be
	// heard dry through the outputs with Monitor off.
	var monitored = (typeof studioMonitoredChannels === 'function') ? studioMonitoredChannels() : [];
	var monitor = monitored.length > 0;
	// Which of this take's tracks the live monitor carries. One keeps the old
	// `monitor_track` spelling; several travel as `monitor_tracks`.
	var monitor_tracks = [];
	if (monitor) {
		$.each(monitored, function (i, ch) {
			var index = parseInt(ch, 10) - 1;
			if (index >= 0 && index < plan.length) { monitor_tracks.push(index); }
		});
	}
	var request = {
		action: 'start',
		seconds: studioDom('#studio_engine_seconds').val(),
		// The scalar fields stay for an older route; a route that knows
		// tracks_json ignores them and uses each track's own chain.
		tracks: studioDom('#studio_engine_tracks').val(),
		inputs: studioDom('#studio_engine_inputs').val(),
		inserts: studioDom('#studio_engine_inserts').val(),
		tracks_json: JSON.stringify(plan),
		master_json: JSON.stringify(master),
		// The engine generates the click on its own sample clock, so the take
		// and the click share a device clock. Empty when the metronome is off
		// or the transport already owns the click.
		click_json: click ? JSON.stringify(click) : '',
		monitor_input: monitor ? 'true' : 'false',
		monitor_gain: '1'
	};
	if (monitor_tracks.length === 1) { request.monitor_track = monitor_tracks[0]; }
	else if (monitor_tracks.length > 1) { request.monitor_tracks = JSON.stringify(monitor_tracks); }
	// The page's own record offset is the number the browser path already uses;
	// give the engine the same value as its capture offset so it starts the
	// monitor (and reports where the take's first sample sits) by that many
	// samples instead of the page guessing after the fact.
	var pageOffset = (typeof studioRecordOffset === 'function') ? Number(studioRecordOffset(null)) : 0;
	if (isFinite(pageOffset) && pageOffset > 0) {
		request.align_samples = Math.round(pageOffset * studioEngineDeviceRate);
	}
	// The punch-in stamp is a whole, non-negative sample count on the engine's
	// own timeline, so a count-in take lands at the bar line it counted into.
	if (typeof punch === 'number' && punch > 0) {
		request.start_at = Math.round(punch * studioEngineDeviceRate);
	}
	// A running Listen owns the capture; a take's own live input replaces it.
	// Release it here (the transport's Record already does) so the panel's Start
	// take is not refused with "listen is monitoring".
	studioEngineTakeListenRelease(function () {
	$.ajax({
		url: '/manager/studio/take',
		type: 'POST',
		data: request,
		dataType: 'json',
		success: function (data) {
			data = studioEngineAnswer(data);
			if (data.ok !== true) {
				studioEnginePollStop();
				studioEngineRecording = wasRecording;
				if (mixer['time']) { mixer['time']['engine_take'] = wasRecording; }
				studioEngineShowError(data.error || studioAudioLabel('the audio engine did not answer'));
				if (wasRecording) { studioEnginePollStart(); }
				return;
			}
			if (typeof data.device_channels === 'number' && data.device_channels >= 1) {
				studioEngineDeviceChannels = Math.floor(data.device_channels);
			}
			if (typeof data.rate === 'number' && data.rate >= 1) {
				studioEngineDeviceRate = Math.floor(data.rate);
			}
			// Remember what this take armed so its strips can name the input
			// and width even when the status line does not echo them.
			studioEnginePlanArmed = plan;
			studioEngineRecording = true;
			// The Monitor button reads the take's live-input state; a take armed
			// with monitoring off must say so from its first poll.
			studioEngineMonitorArmed = !!monitor;
			studioEngineMonitorLevel = monitor ? 1 : 0;
			// The engine owns the click for the take; the browser scheduler
			// must not add a second one. Drop the clicks already placed in the
			// two-second lookahead so a take started mid-transport is clean.
			if (mixer['time']) { mixer['time']['engine_take'] = true; }
			if (typeof studioFlushClicks === 'function') { studioFlushClicks(); }
			studioEngineInputRows();
			studioEngineRender(data);
			// The take's own monitor owns the input now; drop the browser tap at
			// once rather than at the next status poll.
			if (typeof studioApplyMonitor === 'function') { studioApplyMonitor(); }
			studioEnginePollStart();
			studioEngineStatus();
		},
		error: studioEngineFailed
	});
	});
}

// ---- Record on the engine ---------------------------------------------------
// The transport's Record button asks the engine for every channel it can take:
// a real interface input, whether the jack names one or the channel has none.
// An app (Synth, Drums, Music, Marker), a screen share and a channel send have
// no interface channel, so they stay on the browser's own MediaRecorder.
function studioEngineTakeChannel(ch) {
	var plug = (typeof studioChannelInput === 'function') ? studioChannelInput(ch) : null;
	if (!plug) { return true; }
	return (typeof studioInputIsDevice === 'function' && studioInputIsDevice(plug));
}

// A channel send has no interface input of its own, but the engine can record it
// when the chain it draws from ends at an engine input. `looped` names the
// channels that stay on the browser recorder, so a send from one of them stays
// there too rather than being recorded from a track the take does not carry.
function studioEngineTakeCanTake(ch, seen, looped) {
	ch = String(ch);
	if (looped && looped[ch]) { return false; }
	if (studioEngineTakeChannel(ch)) { return true; }
	var from = (typeof studioEngineTrackSend === 'function') ? studioEngineTrackSend(ch) : null;
	if (from === null) { return false; }
	seen = seen || {};
	if (seen[ch]) { return false; }
	seen[ch] = true;
	return studioEngineTakeCanTake(String(from + 1), seen, looped);
}

// The inserts the take can carry: every widget the native engine builds,
// bypassed ones included so their footswitch is a live parameter during the
// take. A browser-only insert stays in the browser rather than refusing the
// whole channel.
function studioEngineTakeInserts(ch) {
	var strip = studioAudio.channels[ch];
	return studioEngineChainInserts(strip && strip.inserts);
}

// Which interface input a channel records. A jack that names an input wins; a
// channel with no plug falls back to its own number, bounded to the interface.
function studioEngineTakeInput(ch) {
	var plug = (typeof studioChannelInput === 'function') ? studioChannelInput(ch) : null;
	return plug ? studioInputListenChannel(plug) : Math.min(1, Math.max(0, parseInt(ch, 10) - 1));
}

// A Studio channel's index in the running engine take. The take's plan may skip
// channels (a browser-only track, or a send chain whose source is not in the
// take), so `ch - 1` would address the wrong track. Use the channel list the
// start remembered, falling back to ch-1 when no take is armed.
function studioEngineTrackIndex(ch) {
	if (typeof studioEngineTakeArmed !== 'undefined' && studioEngineTakeArmed
		&& $.isArray(studioEngineTakeArmed.channels)) {
		var at = $.inArray(String(ch), studioEngineTakeArmed.channels);
		if (at >= 0) { return at; }
	}
	return Math.max(0, (parseInt(ch, 10) || 1) - 1);
}

// The engine plan for the channels the Record button can hand over. Track `i`
// is `channels[i]`, so one WAV per track maps back to one Studio channel. A
// channel send travels as `{from: n}` where `n` is the source's index in this
// same plan, not its Studio channel: skipped channels would otherwise shift it.
function studioEngineTakePlan(takes) {
	var wanted = [];
	var source_of = {};
	$.each(takes || [], function (i, take) {
		if (!take || take.loop) { return; }
		var ch = String(take.ch);
		if (!/^[0-9]+$/.test(ch)) { return; }
		var from = (typeof studioEngineTrackSend === 'function') ? studioEngineTrackSend(ch) : null;
		if (from !== null) {
			wanted.push({ ch: ch, from: from });
			source_of[ch] = String(from + 1);
		}
		else if (studioEngineTakeChannel(ch)) {
			wanted.push({ ch: ch, from: null });
		}
	});
	// A send is engine-recordable only when the track it draws from is in this
	// same take. Include device tracks first, then walk send chains inward.
	var included = {};
	$.each(wanted, function (i, w) { if (w.from === null) { included[w.ch] = true; } });
	var changed = true;
	while (changed) {
		changed = false;
		$.each(wanted, function (i, w) {
			if (w.from === null || included[w.ch]) { return; }
			if (included[String(source_of[w.ch])]) { included[w.ch] = true; changed = true; }
		});
	}
	var plan = [], channels = [], index = {};
	$.each(wanted, function (i, w) {
		if (!included[w.ch]) { return; }
		index[w.ch] = plan.length;
		channels.push(w.ch);
		var entry = { inserts: studioEngineTakeInserts(w.ch) };
		if (w.from === null) {
			entry.input = studioEngineTakeInput(w.ch);
			entry.channels = 1;
		}
		else {
			// Filled below, once every included channel has its index.
			entry.from = -1;
		}
		plan.push(entry);
	});
	$.each(wanted, function (i, w) {
		if (w.from === null || !included[w.ch]) { return; }
		var src = String(source_of[w.ch]);
		if (index[src] === undefined) { return; }
		plan[index[w.ch]].from = index[src];
	});
	var complete = true;
	$.each(plan, function (i, entry) { if (entry.from === -1) { complete = false; } });
	return (plan.length && complete) ? { channels: channels, plan: plan } : null;
}

// The engine gives its capture stream to one owner: a Listen and a take cannot
// share it. Record stops a running Listen first, without reopening the browser
// capture, because the take's own live input is the monitor now.
function studioEngineTakeListenRelease(done) {
	if (typeof studioListenActive === 'undefined' || !studioListenActive) { done(); return; }
	$.ajax({
		url: '/manager/studio/take',
		type: 'POST',
		data: { action: 'listen_stop' },
		dataType: 'json',
		success: function () {
			studioListenActive = false;
			studioEngineListening = false;
			if (typeof studioListenPollStop === 'function') { studioListenPollStop(); }
			if (typeof studioListenSetActive === 'function') { studioListenSetActive(false); }
			done();
		},
		// The take's own answer is the useful one; a failed stop still tries.
		error: function () { done(); }
	});
}

// The engine refused the take (a busy device, an input it does not have). When
// the engine is the path there is nothing the browser recorder can do: its
// capture cannot reach the interface input, so a take there would be silent
// and on the wrong device. Show the refusal and end Record cleanly instead.
// Only a machine with no engine falls back to the browser captures.
function studioEngineRecordStopIfAlone() {
	var capturing = false;
	$.each(mixer, function (ch, m) {
		if (!/^[0-9]+$/.test(ch) || !m || !m.media || !m.media.rec) { return; }
		$.each(m.media.rec, function (ir) {
			var take = m.media.rec[ir];
			if (take && take.status == 'recording') { capturing = true; }
		});
	});
	// A loop or app take on the browser recorder keeps the transport going.
	if (capturing) { return; }
	if (mixer['time'] && mixer['time']['status'] == 'record') {
		if (typeof studioStop === 'function') { studioStop(); }
		else { mixer['time']['status'] = 'stop'; }
	}
}

function studioEngineTakeBrowserFallback(takes, punch) {
	if (!takes || !takes.length) { return; }
	if (typeof studioEngineOwnsAudio === 'function' && studioEngineOwnsAudio()) {
		studioEngineShowError(studioEngineLastError
			|| studioAudioLabel('the audio engine did not take the recording'));
		studioEngineRecordStopIfAlone();
		return;
	}
	var wait = [];
	$.each(takes, function (i, take) {
		if (!take || typeof studioInputStreamGrabber !== 'function') { return; }
		wait.push(studioInputStreamGrabber(String(take.ch), take.loop ? 'loop' : 'rec'));
	});
	var start = function () {
		$.each(takes, function (i, take) {
			if (take && typeof studioStartTake === 'function') { studioStartTake(String(take.ch), !!take.loop, punch); }
		});
	};
	if (window.Promise && wait.length) { Promise.all(wait).then(start, start); }
	else { setTimeout(start, 300); }
}

// Start the engine take for the channels `studioEngineTakePlan` accepts. `done`
// tells the caller whether the engine took them; a refusal is handled by the
// same callback so the browser path and a count-in share one decision.
function studioEngineTakeStart(takes, punch, done) {
	var built = studioEngineTakePlan(takes);
	if (!built) { if (done) { done(false); } return false; }
	studioEngineLastError = '';
	var monitored = (typeof studioMonitoredChannels === 'function') ? studioMonitoredChannels()
		: ((typeof studioMonitoredChannel === 'function' && studioMonitoredChannel() !== null)
			? [String(studioMonitoredChannel())] : []);
	var monitor = monitored.length > 0;
	var monitor_tracks = [];
	if (monitor) {
		$.each(built.channels, function (i, ch) {
			if (monitored.indexOf(String(ch)) >= 0) { monitor_tracks.push(i); }
		});
	}
	var transportRunning = !!(mixer['time'] && mixer['time']['engine_transport']);
	// The transport already owns the click; a take beside it must not open one
	// of its own. With the transport stopped the take's click is the metronome.
	var click = transportRunning ? null : studioEngineClick();
	var rate = Number(studioEngineDeviceRate) || 48000;
	var at = (typeof punch === 'number' && punch > 0) ? punch : ((mixer['time'] && mixer['time']['position']) || 0);
	var request = {
		action: 'start',
		// A Record take ends on Stop, not on a guessed length; the route's own
		// ceiling is one hour.
		seconds: 3600,
		tracks_json: JSON.stringify(built.plan),
		master_json: JSON.stringify(studioEngineMasterList()),
		click_json: click ? JSON.stringify(click) : '',
		monitor_input: monitor ? 'true' : 'false',
		monitor_gain: '1'
	};
	// The live monitor carries the channels the person chose, not every recorded
	// track: on a 2-input interface a four-track take would otherwise sum the
	// same guitar four times. One track keeps the old `monitor_track` spelling;
	// several travel as `monitor_tracks`.
	if (monitor_tracks.length === 1) { request.monitor_track = monitor_tracks[0]; }
	else if (monitor_tracks.length > 1) { request.monitor_tracks = JSON.stringify(monitor_tracks); }
	// The page's own record offset is the number the browser path already uses;
	// give the engine the same value as its capture offset so it starts the
	// monitor (and reports where the take's first sample sits) by that many
	// samples instead of the page guessing after the fact.
	var pageOffset = (typeof studioRecordOffset === 'function') ? Number(studioRecordOffset(null)) : 0;
	if (isFinite(pageOffset) && pageOffset > 0) {
		request.align_samples = Math.round(pageOffset * rate);
	}
	if (at > 0) { request.start_at = Math.round(at * rate); }
	var send = function (retried) {
		var sent = (window.performance && window.performance.now) ? window.performance.now() : Date.now();
		$.ajax({
			url: '/manager/studio/take',
			type: 'POST',
			data: request,
			dataType: 'json',
			success: function (data) {
				data = studioEngineAnswer(data);
				if (data.ok !== true) {
					// A busy socket never ran this take: retry the same request once
					// before treating the engine as unable to take it.
					if (!retried && studioEngineBusy(data)) {
						setTimeout(function () { send(true); }, 150);
						return;
					}
					studioEngineLastError = data.error || studioAudioLabel('the audio engine did not answer');
					studioEngineShowError(studioEngineLastError);
					if (done) { done(false); }
					return;
				}
				studioEngineLastError = '';
				var now = (window.performance && window.performance.now) ? window.performance.now() : Date.now();
				// The engine reports where the take's first stored frame actually
				// sits: its stamp less the capture offset it applied. When it names
				// a measured or given offset, place the WAV there instead of
				// guessing from the HTTP round trip. With no offset the engine
				// shifts nothing, so half the round trip remains the only estimate
				// of the gap while the device was opening.
				var delay = Math.max(0, now - sent) / 2000;
				var first = Number(data.first_sample);
				var answeredRate = Number(data.rate) || rate;
				var aligned = (data.align_from === 'measured' || data.align_from === 'given');
				var startTime = (aligned && isFinite(first) && first >= 0)
					? first / answeredRate
					: at + delay;
				studioEngineTakeArmed = {
					channels: built.channels, plan: built.plan, rate: answeredRate,
					punch: at, startTime: startTime, imported: false,
					align_from: data.align_from || 'none',
					align_samples: Number(data.align_samples) || 0
				};
				studioEngineRecording = true;
				if (mixer['time']) { mixer['time']['engine_take'] = true; }
				// The take plan names the inserts but not their knob positions. Now that
				// the engine is the live path (studioEngineRecording above), push each
				// armed channel's board values so the take records what the page shows.
				if (typeof studioEnginePushInsertValues === 'function') {
					$.each(built.channels, function (i, ch) { studioEnginePushInsertValues(ch); });
				}
				if (typeof studioFlushClicks === 'function') { studioFlushClicks(); }
				studioEnginePollStart();
				studioEngineRender(data);
				// The take's own monitor owns the input now; drop the browser tap at
				// once rather than at the next status poll.
				if (typeof studioApplyMonitor === 'function') { studioApplyMonitor(); }
				studioAudioPathRender();
				if (done) { done(true); }
			},
			error: function (xhr) {
				var answer = xhr && xhr.responseJSON;
				if (!retried && studioEngineBusy(answer)) {
					setTimeout(function () { send(true); }, 150);
					return;
				}
				studioEngineLastError = (answer && answer.error) ? answer.error : studioAudioLabel('the audio engine did not answer');
				studioEngineShowError(studioEngineLastError);
				if (done) { done(false); }
			}
		});
	};
	studioEngineTakeListenRelease(function () { send(false); });
	return true;
}

// Read the engine's closed WAV into the take. `data` is what Save uploads into
// the song's folder, so an engine take travels with the song; the decoder reads
// the same bytes for the waveform and playback. The take-file URL stays as the
// element's source and as the fallback. A read that fails leaves the take
// playable here and says why, rather than inventing an upload.
function studioEngineTakeReadFile(take, src) {
	if (!take) { return; }
	if (!take.data && src && typeof fetch === 'function') {
		var read = fetch(src).then(function (response) {
			if (!response.ok) { throw new Error('HTTP ' + response.status); }
			return response.blob();
		}).then(function (blob) {
			if (blob && blob.size) {
				take.data = blob;
				if (!take.encoding) { take.encoding = blob.type || 'audio/wav'; }
			}
			if (typeof studioTakeRequestBuffer === 'function') { studioTakeRequestBuffer(take); }
		}).catch(function (error) {
			console.log('studio: engine take could not be read for saving', error);
			if (typeof studioTakeRequestBuffer === 'function') { studioTakeRequestBuffer(take); }
		});
		// Save waits for this read: a take stopped and saved at once must still
		// upload its WAV, not only its local take-file URL.
		take.file_ready = read;
		read.then(function () { if (take.file_ready === read) { delete take.file_ready; } });
		return;
	}
	if (typeof studioTakeRequestBuffer === 'function') { studioTakeRequestBuffer(take); }
}

// The engine closed the take: its WAV is now a normal Studio take on each of
// the channels that armed it. `tracks` carries one path per track when the take
// recorded more than one; the single-track line keeps its historical fields.
function studioEngineTakeFinish(data) {
	var armed = studioEngineTakeArmed;
	if (!armed || armed.imported) { return false; }
	armed.imported = true;
	studioEngineTakeArmed = null;
	studioEnginePollStop();
	studioEngineRecording = false;
	if (mixer['time']) { mixer['time']['engine_take'] = false; }
	var rate = Number(armed.rate) || Number(studioEngineDeviceRate) || 48000;
	var rows = [];
	if (data && Array.isArray(data.tracks) && data.tracks.length) { rows = data.tracks; }
	else if (data && data.path) { rows = [{ path: data.path, frames: data.frames }]; }
	var imported = 0;
	$.each(armed.channels, function (i, ch) {
		var row = rows[i] || rows[0] || {};
		var path = row.path || (data && data.path);
		var frames = Number(row.frames);
		if (!(frames > 0) && data && Number(data.frames) > 0) { frames = Number(data.frames); }
		if (!path || !(frames > 0)) { return; }
		ch = String(ch);
		if (!mixer[ch]) { mixer[ch] = {}; }
		if (!mixer[ch].media) { mixer[ch].media = {}; }
		if (!mixer[ch].media.out) { mixer[ch].media.out = []; }
		var ir = mixer[ch].media.out.length;
		var el = document.createElement('video');
		el.className = 'studio_video';
		el.id = 'studio_channel_' + ch + '_' + ir;
		el.style.display = 'none';
		el.preload = 'auto';
		studioDom('#studio_track_container').append(el);
		var src = '/manager/studio/take_file?file=' + encodeURIComponent(path);
		el.src = src;
		var take = {
			uuid: null, startTime: Math.max(0, Number(armed.startTime) || armed.punch || 0),
			offset: 0, duration: frames / rate, status: 'stop', track: el,
			loop: false, encoding: 'audio/wav', src: src, engine: true
		};
		mixer[ch].media.out[ir] = take;
		// The engine wrote the WAV locally; the song has to carry it the way a
		// browser take carries its blob. Read the file once here, so Save uploads
		// it into the song's own folder and the take travels to another machine.
		// The same bytes then decode for the waveform and playback.
		studioEngineTakeReadFile(take, src);
		mixer['time']['duration'] = Math.max(mixer['time']['duration'] || 0, take.startTime + take.duration);
		imported++;
	});
	if (imported && typeof studioDrawTracks === 'function') { studioDrawTracks(); }
	studioAudioPathRender();
	// A Monitor that was on before Record was let go so the take owned the
	// capture; hand it back now that the file is closed.
	if (typeof studioMonitoredChannel === 'function' && studioMonitoredChannel() !== null
		&& typeof studioApplyMonitor === 'function') { studioApplyMonitor(true); }
	return imported > 0;
}

function studioEngineStop() {
	// Stop during a count-in cancels the take that never started; nothing is
	// recording yet, so there is no engine take to stop.
	if (mixer['time'] && mixer['time']['engine_count_in']) {
		mixer['time']['engine_count_in'] = null;
		if (typeof studioStop === 'function') { studioStop(); }
		return;
	}
	$.ajax({
		url: '/manager/studio/take',
		type: 'POST',
		data: { action: 'stop' },
		dataType: 'json',
		success: function (data) {
			studioEnginePollStop();
			studioEngineRecording = false;
			if (mixer['time']) { mixer['time']['engine_take'] = false; }
			data = studioEngineAnswer(data);
			if (data.ok !== true) {
				studioEngineShowError(data.error || studioAudioLabel('the audio engine did not answer'));
				return;
			}
			if (typeof data.error === 'string' && data.error.length) { studioEngineShowError(data.error); }
			studioEngineRender(data);
			if (typeof studioEngineTakeFinish === 'function') { studioEngineTakeFinish(data); }
			studioAudioPathRender();
		},
		error: studioEngineFailed
	});
}

function studioEngineParam(track, name, value) {
	$.ajax({
		url: '/manager/studio/take',
		type: 'POST',
		data: { action: 'param', track: track, name: name, value: value },
		dataType: 'json',
		success: function (data) {
			data = studioEngineAnswer(data);
			if (data.ok !== true) {
				studioEngineShowError(data.error || studioAudioLabel('the audio engine did not answer'));
			}
		},
		error: studioEngineFailed
	});
}

// While an engine take records, the transport's Monitor button trims the live
// input on the monitor bus: 1 restores it, 0 silences it. It is a param
// addressed to `input`, not to a track, and the take keeps recording either
// way. With no engine take running the browser path uses the setting alone.
function studioEngineMonitorGain(value) {
	$.ajax({
		url: '/manager/studio/take',
		type: 'POST',
		data: { action: 'param', target: 'input', name: 'gain', value: value },
		dataType: 'json',
		success: function (data) {
			data = studioEngineAnswer(data);
			if (data.ok !== true && data.error) { studioEngineShowError(data.error); }
		},
		error: studioEngineFailed
	});
}

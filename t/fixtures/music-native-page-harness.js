#!/usr/bin/env node
// Run the marked native-picture block of public/js/music.js in a vm with fake
// DOM, media, timers and the shell bridge. The harness prints one JSON object:
//
//   { "cases": [ { "name": "...", "ok": true, "detail": "" }, ... ] }
//
// It is deliberately a fixture: the Perl test owns the TAP plan and the
// source-level checks, while this file proves the state machine without Qt.
'use strict';

var fs = require('fs');
var vm = require('vm');

var musicPath = process.argv[2];
if (!musicPath) {
	process.stdout.write(JSON.stringify({ cases: [{ name: 'music.js path was given', ok: false, detail: 'missing argv[2]' }] }));
	process.exit(1);
}

var source = fs.readFileSync(musicPath, 'utf8');
var started = source.indexOf('// ---- the native picture (desktop shell)');
var ended = source.indexOf('// ---- the native video embed (desktop shell)');
if (started < 0 || ended < 0 || ended <= started) {
	process.stdout.write(JSON.stringify({ cases: [{ name: 'the native picture block is marked', ok: false, detail: 'markers were not found' }] }));
	process.exit(1);
}
var block = source.slice(started, ended);

function makeClassList() {
	var set = new Set();
	return {
		add: function(c) { set.add(c); },
		remove: function(c) { set.delete(c); },
		contains: function(c) { return set.has(c); },
		has: function(c) { return set.has(c); },
		all: function() { return Array.from(set); }
	};
}

function makeTimers() {
	var next = 1;
	var timeouts = new Map();
	var intervals = new Map();
	var raf = new Map();
	return {
		setTimeout: function(fn, ms) {
			var id = next++;
			timeouts.set(id, { fn: fn, ms: ms });
			return { id: id, unref: function() {} };
		},
		clearTimeout: function(handle) {
			if (handle && timeouts.has(handle.id)) { timeouts.delete(handle.id); }
		},
		setInterval: function(fn, ms) {
			var id = next++;
			intervals.set(id, { fn: fn, ms: ms });
			return { id: id, unref: function() {} };
		},
		clearInterval: function(handle) {
			if (handle && intervals.has(handle.id)) { intervals.delete(handle.id); }
		},
		requestAnimationFrame: function(fn) {
			var id = next++;
			raf.set(id, fn);
			return id;
		},
		cancelAnimationFrame: function(id) {
			raf.delete(id);
		},
		runTimeouts: function() {
			var entries = Array.from(timeouts.entries());
			entries.forEach(function(entry) {
				var id = entry[0];
				if (!timeouts.has(id)) { return; }
				var item = timeouts.get(id);
				timeouts.delete(id);
				item.fn();
			});
		},
		runIntervals: function() {
			intervals.forEach(function(item) { item.fn(); });
		},
		timeoutCount: function() { return timeouts.size; },
		intervalCount: function() { return intervals.size; }
	};
}

function makeElements() {
	var wind = { kind: 'wind' };

	function element(rect, extra) {
		var classes = makeClassList();
		var el = {
			classes: classes,
			rect: rect,
			attrs: {},
			getBoundingClientRect: function() {
				return {
					left: rect.left, top: rect.top, right: rect.right,
					bottom: rect.bottom, width: rect.width, height: rect.height
				};
			},
			closest: function(sel) { return sel === '.wind' ? wind : null; }
		};
		Object.keys(extra || {}).forEach(function(k) { el[k] = extra[k]; });
		return el;
	}

	return {
		wind: wind,
		music: element({ left: 100, top: 50, right: 900, bottom: 650, width: 800, height: 600 }),
		top: element({ left: 0, top: 0, right: 1280, bottom: 100, width: 1280, height: 100 }),
		bar: element({ left: 100, top: 600, right: 900, bottom: 650, width: 800, height: 50 }),
		video: element(
			{ left: 120, top: 120, right: 760, bottom: 480, width: 640, height: 360 },
			{ playbackRate: 1, paused: false, currentTime: 0, textTracks: [] }
		)
	};
}

function makeWorld(options) {
	options = options || {};
	var timers = makeTimers();
	var elements = makeElements();
	var posts = [];
	var controls = [];
	var relayCalls = 0;
	var reconnectCalls = 0;
	var mseShowCalls = 0;
	var glyphCalls = [];
	var bodyClasses = makeClassList();
	var state = {
		remote: false,
		captions: 'none',
		pseudoFullscreen: false,
		theatre: false,
		fullscreen: false,
		dropOps: new Set(),
		failOps: new Set()
	};

	var overlay = {
		style: { display: '' },
		paused: 0,
		playbackRate: 1,
		textTracks: [],
		pause: function() { this.paused += 1; }
	};

	var m = {
		active: true,
		primary: false,
		native: true,
		native_port: 0,
		resume: true,
		started: true,
		awaiting: false,
		anchored: false,
		reconnect_timer: null,
		ws: { readyState: 1 },
		original: elements.video,
		overlay: overlay
	};

	function transport(channel, raw) {
		var message;
		try { message = JSON.parse(raw); } catch (e) { return; }
		if (state.dropOps.has(message.op)) { return; }
		if (state.failOps.has(message.op)) { throw new Error('dropped ' + message.op); }
		posts.push(message);
	}

	var win = {
		innerWidth: 1280,
		innerHeight: 720,
		devicePixelRatio: 2,
		addEventListener: function() {},
		removeEventListener: function() {},
		requestAnimationFrame: timers.requestAnimationFrame,
		cancelAnimationFrame: timers.cancelAnimationFrame,
		MutationObserver: function(cb) {
			this.cb = cb;
			this.observed = null;
			this.observe = function(target) { this.observed = target; };
			this.disconnect = function() { this.observed = null; };
		},
		JawnDesktop: { videoHost: { native: true, captions: false } },
		__jawnQtPost: transport,
		__jawnQtBridge: { postMessage: transport }
	};

	var doc = {
		body: { classList: bodyClasses },
		documentElement: { clientWidth: 1280, clientHeight: 720 },
		fullscreenElement: null,
		addEventListener: function() {},
		getElementById: function(id) {
			if (id === 'video') { return elements.video; }
			if (id === 'music_video_mse') { return overlay; }
			return null;
		}
	};

	function pick(sel) {
		var el = null;
		if (sel === '#music') { el = elements.music; }
		else if (sel === '#interface') { el = elements.top; }
		else if (sel === '#music .media_controls.music_player_bar') { el = elements.bar; }
		else if (sel === '#video') { el = elements.video; }
		if (!el) { return { length: 0 }; }
		return {
			length: 1,
			0: el,
			attr: function(name) {
				if (name === 'theatre_mode') { return state.theatre ? 'on' : 'off'; }
				return el.attrs[name];
			},
			addClass: function(c) { el.classes.add(c); },
			removeClass: function(c) { el.classes.remove(c); }
		};
	}

	function musicVideoMseControl(action, data) {
		controls.push({ action: action, data: data || null });
	}

	function musicVideoMseStartRun() { relayCalls += 1; }
	function musicVideoMseReconnect() { reconnectCalls += 1; }
	function musicVideoMseShow() { mseShowCalls += 1; }
	function musicVideoPlayGlyph(on) { glyphCalls.push(on); }
	function musicRemoteTarget() { return state.remote; }
	function musicSubtitleMode() { return state.captions; }
	function musicPseudoFullscreen() { return state.pseudoFullscreen; }
	function musicMediaEl() { return elements.video; }
	function musicScopedEl() { return overlay; }

	var sandbox = {
		window: win,
		document: doc,
		setTimeout: timers.setTimeout,
		clearTimeout: timers.clearTimeout,
		setInterval: timers.setInterval,
		clearInterval: timers.clearInterval,
		music_video_mse: m,
		music_video: { local_audio: 'browser' },
		musicPick: pick,
		musicScopedEl: musicScopedEl,
		musicRemoteTarget: musicRemoteTarget,
		musicSubtitleMode: musicSubtitleMode,
		musicPseudoFullscreen: musicPseudoFullscreen,
		musicMediaEl: musicMediaEl,
		musicVideoMseControl: musicVideoMseControl,
		musicVideoMseStartRun: musicVideoMseStartRun,
		musicVideoMseReconnect: musicVideoMseReconnect,
		musicVideoMseShow: musicVideoMseShow,
		musicVideoPlayGlyph: musicVideoPlayGlyph
	};

	var context = vm.createContext(sandbox);
	vm.runInContext(block, context, { filename: 'music.js:native-picture' });

	var world = {
		context: context,
		win: win,
		doc: doc,
		m: m,
		nv: context.music_native_video,
		elements: elements,
		overlay: overlay,
		posts: posts,
		controls: controls,
		timers: timers,
		state: state,
		bodyClasses: bodyClasses,
		reply: function(id, value) { return win.__jawnAppResult(id, value); },
		lastPost: function(op) {
			for (var i = posts.length - 1; i >= 0; i--) {
				if (posts[i].op === op) { return posts[i]; }
			}
			return null;
		},
		countPosts: function(op) {
			return posts.filter(function(p) { return p.op === op; }).length;
		},
		countRelay: function() { return relayCalls; },
		countReconnect: function() { return reconnectCalls; },
		countMseShow: function() { return mseShowCalls; },
		glyphCalls: glyphCalls
	};
	world.nv = context.music_native_video;
	return world;
}

function assert(condition, message) {
	if (!condition) { throw new Error(message); }
}

var cases = [];
function test(name, fn) {
	try {
		fn();
		cases.push({ name: name, ok: true, detail: '' });
	} catch (e) {
		cases.push({ name: name, ok: false, detail: String(e && e.message ? e.message : e) });
	}
}

function showSucceeds(world) {
	var show = world.lastPost('show');
	assert(show && show.id, 'the show frame was posted');
	world.reply(show.id, { ok: true });
	assert(world.nv.showing === true, 'the show reply set showing');
}

// ---------------------------------------------------------------------------
// 1. Failed, timed-out, missing-port and zero-rect shows deny native once.
// ---------------------------------------------------------------------------
test('a show answered {ok:false,error:"missing port"} denies native and asks for MSE once', function() {
	var w = makeWorld();
	w.nv.port = 4211;
	w.nv.stream = 's1';
	var sent = w.context.musicNativeVideoShow();
	assert(sent === true, 'show was posted');
	var show = w.lastPost('show');
	assert(show && show.port === 4211, 'show carried the sink port');
	w.reply(show.id, { ok: false, error: 'missing port' });
	assert(w.nv.denied === true, 'native was denied');
	assert(w.nv.last_error === 'missing port', 'the reply sentence was kept');
	assert(w.nv.port === 0 && w.nv.stream === '', 'the dead port/stream were dropped');
	assert(w.m.native === false, 'the run returned to the MSE relay');
	assert(w.countRelay() === 1, 'the relay start was requested exactly once');
	w.context.musicNativeVideoFallback();
	assert(w.countRelay() === 1, 'a second fallback did not spend another relay');
});

test('a bare show with no sink port denies native and asks for MSE once', function() {
	var w = makeWorld();
	w.nv.port = 0;
	w.nv.stream = '';
	var sent = w.context.musicNativeVideoShow();
	assert(sent === false, 'show refused a run with no port');
	assert(w.countPosts('show') === 0, 'no show frame was posted');
	assert(w.nv.denied === true, 'native was denied instead of silently doing nothing');
	assert(w.nv.last_error === 'native show has no sink port', 'the no-port sentence was kept');
	assert(w.countRelay() === 1, 'the relay start was requested exactly once');
	w.context.musicNativeVideoShow();
	assert(w.countRelay() === 1, 'a repeated no-port show did not spend a second relay');
});

test('a show answered {ok:false} without a sentence still denies native once', function() {
	var w = makeWorld();
	w.nv.port = 4212;
	w.context.musicNativeVideoShow();
	var show = w.lastPost('show');
	w.reply(show.id, { ok: false });
	assert(w.nv.denied === true, 'native was denied');
	assert(w.nv.last_error === 'native show failed', 'a default sentence was recorded');
	assert(w.countRelay() === 1, 'the relay start was requested exactly once');
});

test('a show that times out denies native and asks for MSE once', function() {
	var w = makeWorld();
	w.nv.port = 4213;
	w.context.musicNativeVideoShow();
	assert(w.timers.timeoutCount() >= 1, 'the show armed a reply timeout');
	w.timers.runTimeouts();
	assert(w.nv.denied === true, 'the timeout denied native');
	assert(w.nv.last_error === 'timeout', 'the timeout sentence was kept');
	assert(w.nv.showing === false && w.nv.pending === false, 'no native picture was left pending');
	assert(w.countRelay() === 1, 'the relay start was requested exactly once');
});

test('a show the bridge cannot post denies native and asks for MSE once', function() {
	var w = makeWorld();
	w.nv.port = 4214;
	w.win.__jawnQtPost = undefined;
	w.win.__jawnQtBridge = undefined;
	var sent = w.context.musicNativeVideoShow();
	assert(sent === false, 'show reported that it could not post');
	assert(w.nv.last_error === 'native show could not be posted', 'the missing-bridge sentence was kept');
	assert(w.nv.denied === true, 'native was denied');
	assert(w.countRelay() === 1, 'the relay start was requested exactly once');
});

test('a zero-area rectangle denies native and asks for MSE once', function() {
	var w = makeWorld();
	w.nv.port = 4215;
	w.elements.video.rect.width = 0;
	w.elements.video.rect.right = w.elements.video.rect.left;
	var sent = w.context.musicNativeVideoShow();
	assert(sent === false, 'show refused the empty rectangle');
	assert(w.countPosts('show') === 0, 'no show frame was posted');
	assert(w.nv.denied === true, 'native was denied');
	assert(w.countRelay() === 1, 'the relay start was requested exactly once');
});

test('a state reply with no live sink port denies native and asks for MSE once', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4216;
	var consumed = w.context.musicNativeVideoStateReply({ type: 'state', native: 1, stream: 's1' });
	assert(consumed === true, 'the state reply was consumed');
	assert(w.nv.denied === true, 'native was denied');
	assert(w.nv.port === 0 && w.nv.stream === '', 'the dead port/stream were dropped');
	assert(w.countRelay() === 1, 'the relay start was requested exactly once');
});

// ---------------------------------------------------------------------------
// 2. The shell failure callback clears both classes and the window state.
// ---------------------------------------------------------------------------
test('musicNativeVideoFailed({ok:false,error}) clears the native window state and relays once', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.pending = false;
	w.nv.port = 4217;
	w.nv.stream = 's2';
	w.nv.audio_engine = true;
	w.nv.clock = { time: 9.5, paused: false, rate: 1 };
	w.context.musicNativeVideoBehind(true);
	w.context.musicNativeVideoLive(true);
	assert(w.bodyClasses.contains('music_native_behind'), 'behind class was set for the case');
	assert(w.bodyClasses.contains('music_native_live'), 'live class was set for the case');

	w.context.musicNativeVideoFailed({ ok: false, error: 'gstreamer stopped' });
	assert(w.nv.last_error === 'gstreamer stopped', 'the object error field was read');
	assert(w.nv.denied === true, 'native was denied');
	assert(w.nv.audio_engine === false && w.nv.clock === null, 'the native master clock was cleared');
	assert(w.nv.showing === false && w.nv.pending === false, 'the window state was cleared');
	assert(w.nv.port === 0 && w.nv.stream === '', 'the port and stream were cleared');
	assert(!w.bodyClasses.contains('music_native_behind'), 'the behind class was removed');
	assert(!w.bodyClasses.contains('music_native_live'), 'the live class was removed');
	assert(!w.elements.music.classes.contains('music_native_behind'), 'the music window class was removed');
	assert(w.countRelay() === 1, 'the relay start was requested exactly once');
	w.context.musicNativeVideoFailed({ ok: false, error: 'again' });
	assert(w.countRelay() === 1, 'a repeated failure did not request a second relay');
});

test('musicNativeVideoFailed("bare string") reads the reason and clears the same state', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4218;
	w.nv.stream = 's3';
	w.nv.audio_engine = true;
	w.nv.clock = { time: 1, paused: false, rate: 1 };
	w.context.musicNativeVideoBehind(true);
	w.context.musicNativeVideoLive(true);
	w.context.musicNativeVideoFailed('a bare GStreamer sentence');
	assert(w.nv.last_error === 'a bare GStreamer sentence', 'the bare string was kept');
	assert(w.nv.denied === true, 'native was denied');
	assert(w.nv.showing === false && w.nv.port === 0 && w.nv.stream === '', 'the window state was cleared');
	assert(!w.bodyClasses.contains('music_native_behind'), 'the behind class was removed');
	assert(!w.bodyClasses.contains('music_native_live'), 'the live class was removed');
	assert(w.countRelay() === 1, 'the relay start was requested exactly once');
});

test('musicNativeVideoStartError denies native and puts the host window away', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4219;
	w.nv.stream = 's4';
	w.m.native = true;
	w.m.native_port = 4219;
	w.m.started = true;
	w.m.awaiting = false;
	w.nv.audio_engine = true;
	w.nv.clock = { time: 8, paused: false, rate: 1, at: 1000 };
	w.context.musicNativeVideoBehind(true);
	var handled = w.context.musicNativeVideoStartError({ type: 'error', native: 1, error: 'start refused' });
	assert(handled === true, 'the native error frame was consumed');
	assert(w.nv.denied === true, 'native was denied for the reconnect');
	assert(w.nv.last_error === 'start refused', 'the error sentence was kept');
	assert(w.nv.showing === false && w.nv.port === 0 && w.nv.stream === '', 'the window state was cleared');
	assert(w.nv.audio_engine === false && w.nv.clock === null, 'the native clock was cleared');
	assert(w.m.native === false && w.m.native_port === 0, 'the run left the native port');
	assert(w.m.started === false && w.m.awaiting === true, 'the run is ready for the relay start');
	assert(!w.bodyClasses.contains('music_native_behind'), 'the behind class was removed');
});

// ---------------------------------------------------------------------------
// 3. A paused restore/seek does not show; resume does.
// ---------------------------------------------------------------------------
test('a paused restore hides instead of showing the native window; resume shows it', function() {
	var w = makeWorld();
	w.nv.port = 4220;
	w.nv.stream = 's5';
	w.m.native = true;
	w.m.resume = false;
	var paused = w.context.musicNativeVideoShow();
	assert(paused === false, 'a paused run refused the native show');
	assert(w.countPosts('show') === 0, 'no native show frame was posted while paused');
	assert(w.nv.showing === false, 'the native window stayed hidden');
	assert(!w.bodyClasses.contains('music_native_live'), 'the live class stayed off');

	w.m.resume = true;
	var resumed = w.context.musicNativeVideoShow();
	assert(resumed === true, 'resume posted the native show');
	assert(w.countPosts('show') === 1, 'exactly one show frame was posted after resume');
	showSucceeds(w);
	assert(w.nv.showing === true, 'the resumed native picture is showing');
	assert(w.bodyClasses.contains('music_native_live'), 'the live class was set after resume');
});

test('a new stream while paused updates the run but does not show until resume', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4221;
	w.nv.stream = 'old';
	w.m.native = true;
	w.m.resume = false;
	var consumed = w.context.musicNativeVideoStateReply({ native: 1, sink_port: 4221, stream: 'new' });
	assert(consumed === true, 'the state reply was consumed');
	assert(w.nv.port === 4221 && w.nv.stream === 'new', 'the new stream identity was stored');
	assert(w.countPosts('show') === 0, 'the paused rebuild did not show the native window');
	assert(w.nv.showing === false, 'the native window stayed hidden');

	w.m.resume = true;
	w.context.musicNativeVideoShow();
	assert(w.countPosts('show') === 1, 'resume showed the new stream');
	showSucceeds(w);
	assert(w.nv.showing === true, 'the resumed native picture is showing');
});

// ---------------------------------------------------------------------------
// 4. State replies are consumed and a changed stream rebuilds the host.
// ---------------------------------------------------------------------------
test('a new stream id on the same sink_port rebuilds the host window', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4222;
	w.nv.stream = 'old';
	w.nv.rect_key = 'thumbnail:120,120,640,360';
	w.m.native = true;
	w.m.native_port = 4222;
	w.m.resume = true;
	w.context.musicNativeVideoBehind(true);
	w.context.musicNativeVideoLive(true);

	var consumed = w.context.musicNativeVideoStateReply({ type: 'state', native: 1, sink_port: 4222, stream: 'new', time: 4, paused: 0 });
	assert(consumed === true, 'the state reply was consumed');
	assert(w.nv.port === 4222, 'the sink port stayed the same');
	assert(w.nv.stream === 'new', 'the new stream id was stored');
	assert(w.m.native_port === 4222 && w.m.anchored === true && w.m.awaiting === false,
		'the run state was updated for the new stream');
	assert(w.countPosts('hide') === 1, 'the old host window was hidden');
	assert(w.countPosts('show') === 1, 'the host window was rebuilt');
	var show = w.lastPost('show');
	assert(show && show.stream === 'new', 'the rebuilt show names the new stream');
	showSucceeds(w);
	assert(w.nv.showing === true, 'the rebuilt native picture is showing');

	var before = w.posts.length;
	var same = w.context.musicNativeVideoStateReply({ type: 'state', native: 1, sink_port: 4222, stream: 'new' });
	assert(same === true, 'a same-port same-stream state was consumed');
	assert(w.posts.length === before, 'a same-port same-stream state did not rebuild the host');
});

test('a changed sink_port also rebuilds the host window', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4223;
	w.nv.stream = 's6';
	w.m.native = true;
	w.m.resume = true;
	var consumed = w.context.musicNativeVideoStateReply({ native: 1, sink_port: 4224, stream: 's6' });
	assert(consumed === true, 'the state reply was consumed');
	assert(w.nv.port === 4224, 'the new sink port was stored');
	assert(w.countPosts('hide') === 1 && w.countPosts('show') === 1, 'the host was rebuilt on the port change');
});

test('a native audio-engine state is consumed on a same-port heartbeat', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4225;
	w.nv.stream = 's7';
	w.m.native = true;
	var consumed = w.context.musicNativeVideoStateReply({
		type: 'state', native: 1, sink_port: 4225, stream: 's7',
		audio_engine: true, time: 12.5, paused: 1, rate: 1
	});
	assert(consumed === true, 'the state reply was consumed');
	assert(w.nv.audio_engine === true, 'the native audio clock was marked');
	assert(w.nv.clock && w.nv.clock.time === 12.5, 'the master second was stored');
	assert(w.nv.clock.paused === true && w.nv.clock.rate === 1, 'the pause/rate were stored');
	assert(w.glyphCalls.length === 1 && w.glyphCalls[0] === false, 'the play glyph followed the pause');
});

test('audio_live:0 on a native audio-engine picture hides it and asks for the muxed relay once', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.pending = false;
	w.nv.port = 4225;
	w.nv.stream = 's7';
	w.nv.audio_engine = true;
	w.nv.clock = { time: 12.5, paused: false, rate: 1 };
	w.m.primary = true;
	w.m.audio_engine = true;
	w.m.audio_master = 'engine';
	w.m.native = true;
	w.m.native_port = 4225;
	w.context.musicNativeVideoBehind(true);
	w.context.musicNativeVideoLive(true);
	assert(w.bodyClasses.contains('music_native_behind'), 'behind class was set for the case');
	assert(w.bodyClasses.contains('music_native_live'), 'live class was set for the case');

	var consumed = w.context.musicNativeVideoStateReply({
		type: 'state', native: 1, sink_port: 4225, stream: 's7',
		audio_engine: true, audio_live: 0, time: 12.5, paused: 0, rate: 1
	});
	assert(consumed === true, 'the state reply was consumed');
	assert(w.nv.showing === false && w.nv.pending === false, 'the native window was hidden');
	assert(w.nv.denied === true, 'native was denied');
	assert(w.nv.port === 0 && w.nv.stream === '', 'the dead port/stream were dropped');
	assert(w.nv.audio_engine === false && w.nv.clock === null, 'the dead master clock was cleared');
	assert(!w.bodyClasses.contains('music_native_behind'), 'the behind class was removed');
	assert(!w.bodyClasses.contains('music_native_live'), 'the live class was removed');
	assert(!w.elements.music.classes.contains('music_native_behind'), 'the Music window class was removed');
	assert(w.m.native === false, 'the run left the native host');
	assert(w.m.native_mux === true, 'the fallback asked for a muxed run');
	assert(w.m.audio_engine === false,
		'the fallback no longer claims the jawn-audio master');
	assert(w.m.audio_master === 'engine', 'the requested path identity is kept, so no unwanted restart');
	assert(w.countRelay() === 1, 'the muxed relay was requested exactly once');

	w.context.musicNativeVideoFallbackMux();
	assert(w.countRelay() === 1, 'a repeated fallback did not spend a second relay');
});

test('an absent audio_live leaves the native audio-engine picture alone', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4225;
	w.nv.stream = 's7';
	w.nv.audio_engine = true;
	w.m.primary = true;
	w.m.audio_engine = true;
	w.m.native = true;
	var consumed = w.context.musicNativeVideoStateReply({
		type: 'state', native: 1, sink_port: 4225, stream: 's7',
		audio_engine: true, time: 4.5, paused: 0, rate: 1
	});
	assert(consumed === true, 'the state reply was consumed');
	assert(w.nv.showing === true && w.nv.denied === false, 'the window stayed up');
	assert(w.countRelay() === 0, 'no relay was requested');
	assert(w.m.native_mux !== true, 'no muxed fallback was armed');
});

test('audio_live:0 does not touch the browser-sound native picture', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4225;
	w.nv.stream = 's7';
	w.m.primary = false;
	w.m.audio_engine = false;
	w.m.native = true;
	var consumed = w.context.musicNativeVideoStateReply({
		type: 'state', native: 1, sink_port: 4225, stream: 's7',
		audio_live: 0, time: 4.5, paused: 0
	});
	assert(consumed === true, 'the state reply was consumed');
	assert(w.nv.showing === true && w.nv.denied === false, 'the browser-sound window stayed up');
	assert(w.countRelay() === 0, 'no relay was requested');
});

test('sink_port:0 on a started running native run keeps the host and polls again', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4225;
	w.nv.stream = 's7';
	w.m.native = true;
	var consumed = w.context.musicNativeVideoStateReply({
		type: 'state', native: 1, sink_port: 0, stream: 's7',
		started: 1, running: 1, owner: 1, stream_sink: 0
	});
	assert(consumed === true, 'the state reply was consumed');
	assert(w.nv.showing === true && w.nv.denied === false, 'the native host stayed up');
	assert(w.nv.port === 4225 && w.nv.stream === 's7', 'the current host identity was kept');
	assert(w.countRelay() === 0, 'no relay was requested for a live rebind');
	assert(w.countPosts('hide') === 0 && w.countPosts('show') === 0, 'the host was not rebuilt without a port');
});

test('sink_port:0 after the run stopped falls back to MSE once', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4225;
	w.nv.stream = 's7';
	w.m.native = true;
	var consumed = w.context.musicNativeVideoStateReply({
		type: 'state', native: 1, sink_port: 0, stream: 's7',
		started: 0, running: 0, owner: 0, stream_sink: 0
	});
	assert(consumed === true, 'the stopped state reply was consumed');
	assert(w.nv.showing === false && w.nv.denied === true, 'the native host was taken down');
	assert(w.nv.port === 0 && w.nv.stream === '', 'the dead port/stream were dropped');
	assert(w.countRelay() === 1, 'the relay was requested exactly once');
});

test('a refused show on an engine-primary run still asks for the MSE relay once', function() {
	var w = makeWorld();
	w.m.primary = true;
	w.m.audio_engine = true;
	w.context.music_video.local_audio = 'engine';
	w.nv.port = 4301;
	w.nv.stream = 'p1';
	w.overlay.style.display = 'none';
	var sent = w.context.musicNativeVideoShow();
	assert(sent === true, 'the primary native show was posted');
	var show = w.lastPost('show');
	w.reply(show.id, { ok: false, error: 'missing port' });
	assert(w.m.primary === true, 'the MSE relay stays the media element');
	assert(w.m.native === false, 'the run left the native host');
	assert(w.m.native_mux === true && w.m.audio_engine === false, 'the relay asked for muxed sound');
	assert(w.countRelay() === 1, 'the relay start was requested exactly once');
	assert(w.overlay.style.display === '', 'the parked MSE picture was shown again');
});

test('a state reply that says native is gone falls back to MSE once', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4226;
	w.nv.stream = 's8';
	w.m.native = true;
	var consumed = w.context.musicNativeVideoStateReply({ type: 'state', native: 0 });
	assert(consumed === true, 'the state reply was consumed');
	assert(w.nv.denied === true, 'native was denied');
	assert(w.nv.port === 0 && w.nv.stream === '', 'the dead port/stream were dropped');
	assert(w.countRelay() === 1, 'the relay start was requested exactly once');
});

test('the native audio clock is extrapolated while playing and frozen while paused', function() {
	var w = makeWorld();
	w.nv.audio_engine = true;
	w.nv.clock = { time: 10, paused: false, rate: 2, at: 1000 };
	assert(Math.abs(w.context.musicNativeVideoClockTime(3000) - 14) < 0.001,
		'a playing snapshot moved by elapsed time times rate');
	w.nv.clock.paused = true;
	assert(Math.abs(w.context.musicNativeVideoClockTime(3000) - 10) < 0.001,
		'a paused snapshot did not move');
	var snap = w.context.musicNativeVideoClock();
	assert(snap && snap.time === 10 && snap.paused === true && snap.rate === 2,
		'the exposed clock carries the frozen pause state');
});

test('the overlay is the rate and caption element when it is primary', function() {
	var w = makeWorld();
	w.m.primary = true;
	w.m.overlay.playbackRate = 2;
	assert(w.context.musicNativeVideoRateOk() === false, 'the overlay rate refused native');
	w.m.overlay.playbackRate = 1;
	w.m.overlay.textTracks = [{ mode: 'showing' }];
	assert(w.context.musicNativeVideoCaptionsOn() === true, 'the overlay text track counted as captions');
	w.m.overlay.textTracks = [];
	assert(w.context.musicNativeVideoCaptionsOn() === false, 'a hidden overlay track did not');
});

test('a subtitle toggle while paused falls a native run back to MSE', function() {
	var w = makeWorld();
	w.m.native = true;
	w.m.primary = true;
	w.m.audio_engine = true;
	w.nv.showing = false;
	w.state.captions = 'existing';
	var handled = w.context.musicNativeVideoCaptionCheck();
	assert(handled === true, 'the paused subtitle toggle was noticed');
	assert(w.nv.denied === true, 'native was denied');
	assert(w.m.native === false, 'the run left the native host');
	assert(w.m.native_mux === true, 'the fallback asked for a muxed relay');
	assert(w.countRelay() === 1, 'the relay was requested exactly once');
});

// ---------------------------------------------------------------------------
// 5. Dropped rect/behind frames are re-sent by the heartbeat.
// ---------------------------------------------------------------------------
test('a dropped rect/behind frame is re-sent by the poll heartbeat', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4227;
	w.nv.stream = 's9';
	w.m.native = true;
	w.m.resume = true;
	w.m.active = true;

	w.state.dropOps.add('behind');
	w.state.dropOps.add('rect');
	w.context.musicNativeVideoSync(true);
	assert(w.posts.length === 0, 'the bridge accepted but dropped both frames');
	assert(w.nv.behind === false, 'the behind state was recorded after the accepted post');
	assert(w.nv.rect_key, 'the rect key was recorded after the accepted post');

	w.state.dropOps.clear();
	w.context.musicNativeVideoPoll();
	assert(w.countPosts('behind') === 1, 'the heartbeat re-sent the behind frame');
	assert(w.countPosts('rect') === 1, 'the heartbeat re-sent the rect frame');
	assert(w.nv.state_seq === 1, 'the heartbeat advanced the state sequence');
	var state = w.controls.filter(function(c) { return c.action === 'state'; });
	assert(state.length === 1, 'the heartbeat asked the route for state once');
	assert(state[0].data.native === 4227, 'the state poll named the live sink port');
});

test('a rect post the bridge refuses falls back instead of keeping a blank page', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4228;
	w.nv.stream = 's10';
	w.m.native = true;
	w.m.resume = true;
	w.state.failOps.add('rect');
	w.context.musicNativeVideoSync(true);
	assert(w.nv.denied === true, 'the failed post denied native');
	assert(w.countRelay() === 1, 'the relay start was requested exactly once');
	assert(!w.bodyClasses.contains('music_native_behind'), 'the behind class was removed');
});

// ---------------------------------------------------------------------------
// 5f. Native captions: the shell paints them only when it advertises support.
// ---------------------------------------------------------------------------
test('captions stay native when the shell advertises the caption op', function() {
	var w = makeWorld();
	w.m.native = true;
	w.state.captions = 'existing';
	w.win.JawnDesktop.videoHost.captions = true;
	assert(w.context.musicNativeVideoCaptionsSupported() === true, 'the shell caption flag was read');
	assert(w.context.musicNativeVideoPathWanted(w.m) === true, 'a caption run may stay native');
});

test('captions keep the MSE fallback on a shell without the caption op', function() {
	var w = makeWorld();
	w.m.native = true;
	w.state.captions = 'existing';
	assert(w.context.musicNativeVideoCaptionsSupported() === false, 'the older shell has no caption flag');
	assert(w.context.musicNativeVideoPathWanted(w.m) === false, 'without the flag captions keep MSE');
});

test('the active text track is stripped, token-pinned and sent with a caption box', function() {
	var w = makeWorld();
	w.win.JawnDesktop.videoHost.captions = true;
	w.m.native = true;
	w.m.primary = false;
	w.nv.showing = true;
	w.nv.token = 'T'.repeat(64);
	w.elements.video.textTracks = [{
		mode: 'showing',
		cues: [{ startTime: 0, endTime: 100, text: 'Hello <i>world</i>\nsecond line' }]
	}];
	var sent = w.context.musicNativeVideoCaptionSync(true);
	assert(sent === true, 'the caption frame was posted');
	var cap = w.lastPost('caption');
	assert(cap && cap.token === w.nv.token, 'the pinned token rode the caption');
	assert(cap.text === 'Hello world\nsecond line', 'the active cue was stripped of tags');
	assert(cap.rect && cap.rect.width > 0 && cap.rect.height > 0, 'a wrap box was named');
	assert(cap.font_px >= 11 && cap.font_px <= 34, 'the font followed the box width');
	assert(w.nv.caption_key && w.nv.caption_rect, 'the sent frame was remembered');
});

test('an empty cue sends a caption hide frame', function() {
	var w = makeWorld();
	w.win.JawnDesktop.videoHost.captions = true;
	w.m.native = true;
	w.nv.showing = true;
	w.nv.token = 'U'.repeat(64);
	w.elements.video.textTracks = [{ mode: 'showing', cues: [] }];
	w.context.musicNativeVideoCaptionSync(true);
	var cap = w.lastPost('caption');
	assert(cap && cap.text === '', 'empty text hid the line');
	assert(cap.token === w.nv.token, 'the hide frame kept the token');
});

test('caption boxes follow thumbnail, theatre and fullscreen', function() {
	var w = makeWorld();
	w.win.JawnDesktop.videoHost.captions = true;
	w.m.native = true;
	var thumb = w.context.musicNativeVideoCaptionBox('thumbnail', 'line');
	assert(thumb && thumb.width > 0 && thumb.height > 0, 'thumbnail has a box');
	assert(thumb.width < w.elements.video.rect.width, 'thumbnail wraps inside the picture');
	w.state.theatre = true;
	var theatre = w.context.musicNativeVideoCaptionBox('theatre', 'line');
	assert(theatre && theatre.y + theatre.height <= w.elements.bar.rect.top + 1,
		'theatre sits above the player bar');
	w.state.theatre = false;
	w.state.pseudoFullscreen = true;
	var full = w.context.musicNativeVideoCaptionBox('fullscreen', 'line');
	assert(full && full.x === 0 && full.width === 1280, 'fullscreen spans the viewport width');
});

test('stopping native clears the shell caption and its timer', function() {
	var w = makeWorld();
	w.win.JawnDesktop.videoHost.captions = true;
	w.m.native = true;
	w.nv.showing = true;
	w.nv.token = 'V'.repeat(64);
	w.elements.video.textTracks = [{ mode: 'showing', cues: [{ startTime: 0, endTime: 100, text: 'line' }] }];
	w.context.musicNativeVideoCaptionStart();
	w.context.musicNativeVideoHide();
	var cap = w.lastPost('caption');
	assert(cap && cap.text === '' && cap.token === w.nv.token, 'hide sent an empty caption');
	assert(w.nv.caption_timer == null && w.nv.caption_key === '', 'the caption timer and key were cleared');
});

test('a refused caption post falls back to MSE once', function() {
	var w = makeWorld();
	w.win.JawnDesktop.videoHost.captions = true;
	w.m.native = true;
	w.nv.showing = true;
	w.nv.token = 'W'.repeat(64);
	w.state.captions = 'existing';
	w.elements.video.textTracks = [{ mode: 'showing', cues: [{ startTime: 0, endTime: 100, text: 'line' }] }];
	w.state.failOps.add('caption');
	w.context.musicNativeVideoCaptionSync(true);
	assert(w.nv.denied === true, 'native was denied');
	assert(w.countRelay() === 1, 'the MSE relay was requested exactly once');
});

test('a paused subtitle toggle stays native with the caption op', function() {
	var w = makeWorld();
	w.win.JawnDesktop.videoHost.captions = true;
	w.m.native = true;
	w.m.primary = true;
	w.nv.showing = false;
	w.nv.suspended = true;
	w.nv.token = 'X'.repeat(64);
	w.state.captions = 'existing';
	w.elements.video.textTracks = [{ mode: 'showing', cues: [{ startTime: 0, endTime: 100, text: 'paused line' }] }];
	var allowed = w.context.musicNativeVideoCaptionCheck();
	assert(allowed === true, 'the caption check kept native');
	assert(w.nv.denied === false, 'native was not denied');
	assert(w.countRelay() === 0, 'no relay was requested');
	assert(w.lastPost('caption') && w.lastPost('caption').text === 'paused line',
		'the paused line was sent');
});

// ---------------------------------------------------------------------------
// 6. The route-owned run token is stored, echoed and cleared.
// ---------------------------------------------------------------------------
test('show/rect/behind/hide echo the run token beside the port and stream', function() {
	var w = makeWorld();
	w.nv.port = 4301;
	w.nv.stream = 's-token';
	w.nv.token = 'A'.repeat(64);
	w.nv.showing = true;
	w.m.native = true;
	w.m.resume = true;
	w.context.musicNativeVideoSync(true);
	assert(w.lastPost('behind').token === w.nv.token, 'behind carried the token');
	assert(w.lastPost('rect').token === w.nv.token, 'rect carried the token');
	w.context.musicNativeVideoHide();
	assert(w.lastPost('hide').token === w.nv.token, 'hide carried the token');
	w.nv.showing = false;
	w.nv.pending = false;
	w.nv.token = 'B'.repeat(32);
	var sent = w.context.musicNativeVideoShow();
	assert(sent === true, 'show was posted');
	var show = w.lastPost('show');
	assert(show.token === w.nv.token, 'show carried the token');
	assert(show.port === 4301 && show.stream === 's-token', 'with the port and stream');
});

test('a tokenless legacy show still posts; the shell refusal clears it and falls back once', function() {
	var w = makeWorld();
	w.nv.port = 4302;
	w.nv.stream = 'legacy';
	w.nv.token = '';
	var sent = w.context.musicNativeVideoShow();
	assert(sent === true, 'the legacy show was still posted');
	var show = w.lastPost('show');
	assert(show && show.token === '', 'it carried an empty token');
	w.reply(show.id, { ok: false, error: 'not authorized' });
	assert(w.nv.denied === true, 'the shell refusal denied native');
	assert(w.nv.last_error === 'not authorized', 'the refusal sentence was kept');
	assert(w.nv.token === '' && w.nv.port === 0 && w.nv.stream === '',
		'the dead capability was dropped');
	assert(w.countRelay() === 1, 'the MSE relay was requested exactly once');
});

test('a state reply stores the run token and rebuilds when it changes', function() {
	var w = makeWorld();
	w.nv.showing = true;
	w.nv.port = 4303;
	w.nv.stream = 'same-stream';
	w.nv.token = 'C'.repeat(64);
	w.m.native = true;
	w.m.resume = true;
	var consumed = w.context.musicNativeVideoStateReply({
		type: 'state', native: 1, sink_port: 4303, stream: 'same-stream',
		native_token: 'D'.repeat(64)
	});
	assert(consumed === true, 'the state reply was consumed');
	assert(w.nv.token === 'D'.repeat(64), 'the fresh token was stored');
	assert(w.countPosts('hide') === 1 && w.countPosts('show') === 1,
		'a token change rebuilt the host');
	assert(w.lastPost('show').token === 'D'.repeat(64), 'the rebuilt show names the new token');
});

test('reset, fallback and a shell failure clear the run token', function() {
	var w = makeWorld();
	w.nv.token = 'E'.repeat(64);
	w.context.musicNativeVideoReset();
	assert(w.nv.token === '', 'reset cleared the token');

	w.nv.token = 'F'.repeat(64);
	w.m.active = true;
	w.context.musicNativeVideoFallback();
	assert(w.nv.token === '', 'fallback cleared the token');

	w.nv.token = 'G'.repeat(64);
	w.context.musicNativeVideoFailed({ ok: false, error: 'gstreamer stopped' });
	assert(w.nv.token === '', 'the failure callback cleared the token');
});

// ---------------------------------------------------------------------------
var failed = cases.filter(function(c) { return !c.ok; }).length;
process.stdout.write(JSON.stringify({ cases: cases }));
process.exit(failed ? 1 : 0);

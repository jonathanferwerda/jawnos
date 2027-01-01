/* ============================================================================
 * MUSIC STATE MAP: what belongs to a WINDOW vs THE SHARED PLAYER SINGLETON
 * ----------------------------------------------------------------------------
 * Today Music is a singleton: `var music`, `tree` and one media element. The
 * goal is one independent player per window, and a hidden workspace keeps its
 * own player running. This map is the contract for that split. Anything under
 * WINDOW must move into a per-window slot (see `musicWindows` below) before two
 * independent players are possible; anything under SHARED stays one per page
 * and must be named on `musicShared`.
 *
 * WINDOW-OWNED (one copy per Music window; key by the window id):
 *   queue / position
 *     tree            songs, past_songs, all_songs, songs_by_key, current_track,
 *                     seek, song_id, signature, manifest_entries, manifest, files
 *     tree.sound      the element this window plays (its own <video>, never
 *                     another window's fixed #video)
 *     musicZero / musicAhead / musicBufferCross / musicGapless
 *                     the per-player decoded clock, read-ahead and gap splice
 *     musicPicture
 *                     the picture clock (the MSE playhead itself is the front
 *                     window's shared engine state)
 *     musicSeekTarget / musicSeekRaf
 *                     the scrub preview and its frame
 *   view / scroll
 *     musicWindowState (offset, total, limit, layout, pitch, columns, seq, busy,
 *                     frame, ro, restoreView, el, scroller) — the mounted slice
 *     musicViewLast   the last list view (token, offset, index, top, scrollTop)
 *     musicShelfAuto / musicShelfWatcher / musicShelfWatchTimer / musicShelfBand
 *                     the shelf band the person dragged
 *     musicSearchTimeout, the search box value and the selected library/album/
 *     artist chips (read from the window's own DOM)
 *   drawer / per-window UI flags
 *     musicFullscreenIntent / musicFullscreenRestorePending /
 *     musicFullscreenExitTimer / musicFullscreenAsking / musicWasFullscreen
 *     musicChromeGestureAt / musicChromeMoveAt
 *     music_transport_window_ready / musicPlayerLoading / music_player_loading
 *     musicDetailOpen / musicDetailCache / musicDetailPending
 *     (musicToolTab, music_remote_local_view, music_video_embed and
 *      musicNativeVideo stay shared with the front window / the one engine)
 *   transport intent (queued only until this window's player is ready)
 *     music_transport_pending / music_transport_timer / music_transport_waits
 *     music_play_track_pending / _queue / _order / _origin
 *
 * SHARED (one per page; stays on the `musicShared` singleton):
 *   server-side crate / order
 *     the manifest cache (musicManifest*), #music_queue_data, and the
 *     /music/window + /music/library routes. The crate and its order are a
 *     server fact shared by every window; a window only chooses a slice.
 *   audio output policy
 *     mao (the output map), music_muted, master_volume, musicChannelGain,
 *     musicSystemWired / musicSystem*, musicOutputOff, musicLocalVolume /
 *     musicRemoteVolume / musicVolumeApply / musicAudioGraph, music_equalizer,
 *     music_audio_fx, music_normalize, music_crossfade, music_gapless_episodes,
 *     music_video (preset/quality/mvo) — the device's one sound policy.
 *   remote / LiveKit session
 *     musicStream / musicStreamTap / musicOpus / music_stream_codec /
 *     musicSyncStats, music_remote_state / music_remote_* / music_remote_sound,
 *     music_video_stream / music_video_receiver / music_video_peers /
 *     music_video_machines, and the single ws['music'] socket.
 *   device settings
 *     the same policy objects above (eq, fx, normalize, crossfade, volume,
 *     sync offset, local delay): saved on the device, shared by every window.
 *
 * CURRENT SPLIT: `musicWindows[id].player` holds this window's tree, media
 * element, decoded clocks and UI flags; `musicWindowBind(id)` swaps the working
 * names (`tree`, `musicZero`, ...) to that slot before any entry point touches
 * the player. `musicPick(selector)` scopes every inner id/class lookup to the
 * window's `.wind`. The element-specific fields of `musicVisual` (el, source,
 * sourceGain, retire nodes) are swapped too, while the AudioContext and its
 * chain stay shared: each window's element is captured into the one graph at its
 * own gain. Interaction is bound in the capture phase, and every media/timer
 * callback rebinds its window, so a hidden desk keeps its own track and position.
 * RESIDUAL (documented, front-window only): the one remote/LiveKit stream, the
 * engine-primary video overlay (MSE), the native child, and the server's single
 * player + content caches follow the window in front. A reload restores that one
 * player cache into each window's shell, so per-window positions are live in the
 * page but not persisted per window. A background video in an engine-only
 * container (AVI/MPG) has no browser picture; a browser-playable track keeps
 * playing natively.
 * ==========================================================================*/
// The shared singleton. One of each of these exists for the page, never per
// window: the stream/remote session, the single audio output graph and the
// device's sound settings. The per-window slice must not copy these; a future
// per-window player has to move them together (see the state map above).
var musicShared = {
	stream: null,    // musicStream / musicStreamTap / musicOpus / ws['music']
	remote: null,    // music_remote_* — the controlling/controlled peer session
	output: null,    // musicVisual — the one AudioContext/chain; per-window sources
	video: null,     // music_video / music_video_mse — the front window's engine
	settings: null   // mao / volume / eq / audio_fx / normalize / crossfade
};
var mao = {};
var misses = {};
var music_muted = false;
// Play/pause glyphs follow the selected icon set; the music window stashes the
// resolved paths on #play_logo (see apps/music/music.html.ep). With neither - a
// page that mounts no player logo - the body's data-icon-set answers. This file
// is also served alone on the store page, where taskbar_sound.js (which owns the
// helper) is absent, so the call is guarded and the jpg is the last word.
function jawnosPlayIcon() {
	var s = musicPick('#play_logo').attr('play_icon');
	if (s) { return s; }
	return typeof jawnosIconSetPath === 'function' ? jawnosIconSetPath('play', '/icons/play.jpg') : '/icons/play.jpg';
}
function jawnosPauseIcon() {
	var s = musicPick('#play_logo').attr('pause_icon');
	if (s) { return s; }
	return typeof jawnosIconSetPath === 'function' ? jawnosIconSetPath('pause', '/icons/pause.jpg') : '/icons/pause.jpg';
}
// Play, and tell the truth if the browser refuses it (an unmuted autoplay with no
// gesture): leave the button on play rather than showing a track that is not
// running. WebKit in particular refuses unmuted autoplay without a gesture.
function musicPlay() {
	if (!tree || !tree.sound) { return null; }
	// The media element the person hears: the engine overlay when it is primary,
	// otherwise #video (or an ordinary audio track's element).
	var el = (typeof musicVideoClockEl == 'function') ? (musicVideoClockEl() || tree.sound) : tree.sound;
	var p = null;
	try { p = el.play(); } catch (e) { return null; }
	if (p && p.catch) {
		p.catch(function () {
			if (tree && tree.sound) { tree.sound.state = 0; }
			musicPick('#play_logo').attr('src', jawnosPlayIcon());
		});
	}
	return p;
}

// The launcher's music channel is a gain on everything this player makes. It
// is cached and refreshed when the page comes back, never read at play time.
var musicChannelGain = 1;
// The local element is this machine's own output: audible whenever the 'me'
// output is on (which is also the default when the setting has no 'me' key at
// all), silent when it is explicitly off. The volume is deliberately dropped
// for the audio-autoplay handshake and for each track change, so every path
// that starts or resumes playback has to restore it through here - the one that
// forgot played the track muted (tapping a paused picture, or re-opening the
// app on a track that was already loaded).
function musicLocalVolume() {
	if (music_muted || mao['me'] == 'off') { return 0; }
	return master_volume * musicChannelGain;
}
// The local output's L/centre/R choice. A stereo splitter and merger make the
// silent side truly silent, which a pan would not: a pan at the hard left still
// feeds the right channel some of the left one.
function musicLocalChannelApply() {
	if (!musicVisual || !musicVisual.localLeft || !musicVisual.localRight) { return; }
	var channel = musicOutputChannel(mao['me']);
	var left = (channel == 'right') ? 0 : 1;
	var right = (channel == 'left') ? 0 : 1;
	try { musicVisual.localLeft.gain.value = left; } catch (e) {}
	try { musicVisual.localRight.gain.value = right; } catch (e) {}
}
// The remote stream follows the sender's own volume and mute, but not the
// 'me' output choice: turning the local speaker off must leave the other room
// playing.
function musicRemoteVolume() {
	if (music_muted) { return 0; }
	// With a system mixer wired the app level lives in musicSystemLevel and the
	// graph stays at full gain; the remote must hear that level too, not 1.
	return (musicSystemWired ? musicSystemLevel : master_volume) * musicChannelGain;
}
// One answer from the volume panel, applied to the running player. The launcher's
// music channel is a live gain on everything this player makes, so a fader moved
// in the Sound window must reach the element (or the engine's transport) without
// waiting for the page to be shown or reloaded. An unchanged value is left
// alone, so the watch below cannot repaint a level the person is dragging.
function musicChannelSet(volume, muted) {
	var level = parseFloat(volume);
	if (isNaN(level)) { level = 100; }
	level = muted ? 0 : Math.max(0, Math.min(1, level / 100));
	if (Math.abs(level - musicChannelGain) < 0.001) { return; }
	musicChannelGain = level;
	musicVolumeApply();
}
// Read the launcher's music channel once at load and again whenever the page is
// shown, so a slider moved in another window follows. The gain stays 1 until the
// answer arrives, which is what keeps the autoplay handshake audible; a muted
// channel becomes 0, everything else volume/100.
function musicChannelRefresh() {
	$.getJSON('/manager/controller/volume', function (data) {
		var row = data && data.channels && data.channels.music;
		if (!row) { return; }
		musicChannelSet(row.volume, row.muted);
	});
}
// The Sound window is another window of this same page, and stacking it in front
// of the player does not fire visibilitychange: a fader moved there used to sit
// unseen until a reload, so the music slider did nothing while the film played.
// Ask while a Music window is open, front or behind; musicChannelSet() ignores an
// unchanged answer, so the cost is one small request every few seconds.
var musicChannelInterval = null;
function musicChannelWatch() {
	clearInterval(musicChannelInterval);
	musicChannelInterval = setInterval(function() {
		if (document.hidden) { return; }
		if (!musicPick('#music').length) { return; }
		musicChannelRefresh();
	}, 5000);
}
$(function () { musicChannelRefresh(); musicChannelWatch(); });
var musicGraphTrying = false;
function musicVolumeApply() {
	if (!tree || !tree.sound) { return; }
	musicLocalChannelApply();
	if (musicWindowIsActive(musicWindowCurrent) && typeof musicVideoEmbedActive == 'function' && musicVideoEmbedActive()) {
		// The native child carries the picture and the sound (see the embed
		// block); it is a separate renderer off this page's Web Audio graph. #video
		// stays loaded because the transport reads its clock, but it must not
		// sound as well. The local gain is zeroed too, for the case where the
		// element is captured: muting the element need not silence its graph
		// source. The child gets the intended level from the transport mirror.
		try { tree.sound.volume = 0; } catch (e) {}
		try { tree.sound.muted = true; } catch (e) {}
		try { if (musicVisual && musicVisual.localGain) { musicVisual.localGain.gain.value = 0; } } catch (e) {}
		if (typeof musicVideoEmbedControl == 'function') {
			try { musicVideoEmbedControl(); } catch (e) {}
		}
		return;
	}
	// Engine-audio primary: the overlay carries the sound, so the level and the
	// mute switch go there while #video stays parked and silent. Routing the
	// overlay into the equalizer/normalization graph is a follow-up; this slice
	// mirrors the volume and the mute only.
	var primaryEl = (typeof musicVideoClockEl == 'function') ? musicVideoClockEl() : null;
	if (primaryEl && primaryEl !== tree.sound) {
		// Once the overlay is captured into the shared graph its level lives in
		// localGain/remoteGain, exactly like #video's; before then it carries its
		// own volume and mute.
		var overlay_captured = !!(typeof musicVisual !== 'undefined' && musicVisual
			&& musicVisual.overlaySource && musicVisual.overlayEl === primaryEl);
		if (overlay_captured) {
			try { primaryEl.volume = 1; } catch (e) {}
			try { primaryEl.muted = false; } catch (e) {}
			try { if (musicVisual.localGain) { musicVisual.localGain.gain.value = musicLocalVolume(); } } catch (e) {}
			try { if (musicVisual.remoteGain) { musicVisual.remoteGain.gain.value = musicRemoteVolume(); } } catch (e) {}
		}
		else {
			try { primaryEl.volume = musicLocalVolume(); } catch (e) {}
			try { primaryEl.muted = music_muted; } catch (e) {}
		}
		try { tree.sound.volume = 0; } catch (e) {}
		try { tree.sound.muted = true; } catch (e) {}
		try { if (typeof musicAhead != 'undefined' && musicAhead.chain) { musicAhead.chain.out.gain.value = musicRemoteVolume(); } } catch (e) {}
		// The audio-engine path plays the sound in jawnos-audio, so its level is
		// the transport's gain; follow the slider there too.
		try { musicVideoMseLevel(); } catch (e) {}
		return;
	}
	// At crossfade 0 a decoded buffer carries the sound and the element is only a
	// silent transport clock. Keep the level on the buffer's path (localGain and
	// remoteGain after the limiter) and never let the clock element sound: when
	// it is captured into the graph, musicAudioGraph gives its source gain 0.
	if (typeof musicZero != 'undefined' && musicZero.clockEl && musicZero.clockEl === tree.sound) {
		if (musicVisual && musicVisual.el === tree.sound) {
			try { tree.sound.volume = 1; tree.sound.muted = false; } catch (e) {}
			// The decoded buffer is the sound. Keep the captured clock source at zero
			// even when it joined the graph before it became the clock: #video is the
			// same element track to track, so the graph does not re-capture it and its
			// source gain would otherwise still be one from the previous track.
			if (musicVisual.sourceGain) {
				try {
					var zero_now = musicVisual.ctx ? musicVisual.ctx.currentTime : 0;
					musicVisual.sourceGain.gain.cancelScheduledValues(zero_now);
					musicVisual.sourceGain.gain.setValueAtTime(0, zero_now);
				}
				catch (e) { try { musicVisual.sourceGain.gain.value = 0; } catch (e2) {} }
			}
			try { if (musicVisual.localGain) { musicVisual.localGain.gain.value = musicLocalVolume(); } } catch (e) {}
			try { if (musicVisual.remoteGain) { musicVisual.remoteGain.gain.value = musicRemoteVolume(); } } catch (e) {}
		}
		else {
			try { tree.sound.muted = true; tree.sound.volume = 0; } catch (e) {}
		}
		try { if (typeof musicAhead != 'undefined' && musicAhead.chain) { musicAhead.chain.out.gain.value = musicRemoteVolume(); } } catch (e) {}
		return;
	}
	// Silence the local output with a gain, not with a 0 volume on the element:
	// WebKit carries the element's volume onto its Pulse stream and remembers it
	// for the role, so a track played with `me` off came back muted (or at 1%)
	// on a later play. Build the graph when it can carry the zero.
	if (musicGraphWanted() && !musicGraphTrying && musicLocalVolume() <= 0
		&& !(musicVisual && musicVisual.localGain && musicVisual.el === tree.sound)) {
		musicGraphTrying = true;
		try { musicAudioGraph(); } catch (e) {}
		musicGraphTrying = false;
	}
	// Once the shared graph actually carries this element, the element is a
	// pass-through and the local gain is the level. That split is what lets the
	// remote tap be taken after its own remote gain (sender volume, not 'me'
	// off), and it keeps WebKit from remembering a muted/low element as the
	// volume for every later track. Before the source is connected (a parked
	// graph, a page with no gesture yet) the element itself has to carry it.
	if (musicVisual && musicVisual.localGain && musicVisual.el === tree.sound) {
		tree.sound.volume = 1;
		tree.sound.muted = false;
		try { musicVisual.localGain.gain.value = musicLocalVolume(); } catch (e) {}
		try { if (musicVisual.remoteGain) { musicVisual.remoteGain.gain.value = musicRemoteVolume(); } } catch (e) {}
	}
	else {
		tree.sound.volume = musicLocalVolume();
		// The element's own mute is the same switch as the mute button. Every resume
		// path runs through here, so this is also where the autoplay handshake's
		// muted element is lifted: a restore starts muted because only a muted
		// element may autoplay, and leaving that on made a resume (the picture, or a
		// blocked autoplay on open) play silently.
		tree.sound.muted = music_muted;
	}
	// the ahead chain carries the remote's level when it is the tap's source
	try { if (typeof musicAhead != 'undefined' && musicAhead.chain) { musicAhead.chain.out.gain.value = musicRemoteVolume(); } } catch (e) {}
}

// ---- the remote audio stream ------------------------------------------------
//
// The remote outputs used to receive a whole file and start `play` at a guessed
// offset. They now get the sound the player is actually making, in 20 ms chunks:
// an AudioWorklet taps the shared graph (or the lead chain, below), the chunks
// ride a websocket to this machine's manager, and the manager forwards them to
// each enabled remote, where `pacat` writes them to PulseAudio. Every remote is
// therefore sample-locked to every other one. A remote hears what it is sent a
// measured moment late, so for a video with a remote output the tap reads an
// audio-only lead element running just ahead of the picture instead of the
// player's own sound (see musicAhead).
var musicStream = {
	ws: null, active: false, paused: false, ready: {}, failed: {}, latency: 0, latencies: {}, measured: {}, starts: {},
	file: '', type: '', reconnect: 0, attached: false, gap: 0, codec: 'pcm', markSeq: 0,
	retry: {}, retryTimers: {}, links: {}, reportTimer: 0, blackTimer: 0, resumeTimer: 0, seekTimer: 0
};
var musicStreamTap = { node: null, sink: null, loading: null, ready: false, source: 'local' };
var musicOpus = { recorder: null, dest: null, chain: Promise.resolve(), active: false, gen: 0, source: '' };
var music_stream_codec = 'pcm';
// Counters for the sync report. They ride the same websocket as the audio, so
// a stream that is failing tells the manager what it dropped and why.
var musicSyncStats = { received: 0, stale: 0, sockdrop: 0, offline: 0, paused: 0, sent: 0, sentBytes: 0 };
var musicVideoStats = { waits: 0, stalled_ms: 0, black_runs: 0, black_ms: 0, black_max_ms: 0,
	in_black: 0, black_at: 0, waitAt: 0, waitCt: 0, canvas: null };

// The Audio drawer's Video section. Each active peer has a TV box, and Me has
// one too; the audio stream follows the picture to the same machines while a
// video plays. One setting, like the equalizer.
var music_video = { preset: 'off', sharpen: 0, quality: '720p', fps: 24, remote_engine: 0, local_engine: 'compat', local_audio: 'browser', me: 1, mvo: {}, quality_state: null, fx: null };
// The audio-engine pedal rack (the Audio drawer): [{ name, bypass, values }].
// The native insert names and the 0..100 sliders are the shared Studio effect
// contract; musicAudioFxState() maps them to the engine's natural units.
var music_audio_fx = [];
// What the person asked for on the current video: 1 playing, 0 paused. In the
// engine-primary path #video never fires `playing` (it has no metadata), so the
// overlay's own resume state comes from this intent, not tree.sound.state.
var music_video_want_play = 0;
var music_video_machines = [];
var music_video_peers = {};
var music_video_save_timer = 0;
var music_video_sub_last = '';
var music_video_stream = {
	ws: null, active: false, paused: false, timer: 0, seq: 0,
	width: 0, height: 0, fps: 24
};
var music_video_receiver = {
	stream: '', ws: null, canvas: null, ctx: null, queue: [], timer: 0,
	lastSeq: -1, delay: 100, engine: 0, arriveAt: 0, drawAt: 0
};

function musicStreamSupported() {
	var Ctor = window.AudioContext || window.webkitAudioContext;
	return !!(Ctor && location.protocol == 'https:' && (window.AudioWorkletNode || window.MediaRecorder));
}

// An output is on for any of its three states. 'on' is the older spelling of
// stereo and is kept so rows written before the L/R controls still play.
function musicOutputOn(value) {
	return value == 'on' || value == 'stereo' || value == 'left' || value == 'right';
}
function musicOutputChannel(value) {
	if (value == 'left' || value == 'right') { return value; }
	if (value == 'on' || value == 'stereo') { return 'stereo'; }
	return '';
}

// The output keys the configuration panel stores (a fqdn or an ip). 'me' and
// 'srv' are local outputs, not peers.
function musicStreamOutputs() {
	var outs = [];
	$.each(mao, function(k, v) {
		// a key with a dot is a peer; the loopback key is this machine's own
		// stale self row, never a speaker to send a copy of the stream to
		if (k && k != '127.0.0.1' && k.indexOf('.') >= 0 && musicOutputOn(v)) { outs.push(k); }
	});
	return outs;
}

// When an output has failed hard enough to be turned off in the saved setting.
// An enabled output whose machine is down used to stay on forever: the stream
// kept reopening a peer that could never answer, so the person was stuck
// broadcasting to a dead room and the L/name/R buttons looked dead too. A
// momentary stall must not trip this, so a generic close takes several tries
// spread over a quarter of a minute, while a definitive refusal from the
// manager (no row, no address, no audio, the receiver's player refusing) takes
// only two. 'me' and 'srv' are this machine's own outputs and are never touched.
var musicOutputOff = { fails: 3, span_ms: 15000, hard: 2 };
function musicOutputAutoOff(key, rec, now) {
	if (!key || key == 'me' || key == 'srv' || key == '127.0.0.1' || key.indexOf('.') < 0) { return false; }
	if (!rec) { return false; }
	var fails = rec.fails || 0;
	if (!fails) { return false; }
	if ((rec.hard || 0) >= musicOutputOff.hard) { return true; }
	var span = (now || 0) - (rec.first || now || 0);
	return fails >= musicOutputOff.fails && span >= musicOutputOff.span_ms;
}

// WebKitGTK (the desktop app's engine) advertises requestVideoFrameCallback but
// its output timestamp is not usable, and capturing the main video element into
// Web Audio makes the engine present the picture about a second behind the
// element clock. A video therefore keeps the engine's own audio path on WebKit,
// even while a remote output is on: the remote is fed from the hidden audio-only
// lead instead (musicAhead), whose own chain carries normalization, equalizer
// and the remote volume. A left/right split or a manual Me delay still needs the
// main element in the graph; those are choices the person made on purpose.
function musicAppleWebKit() {
	var ua = navigator.userAgent || '';
	return !!(navigator.vendor && navigator.vendor.indexOf('Apple') === 0
		&& typeof window.chrome === 'undefined'
		&& ua.indexOf('Chrome') < 0 && ua.indexOf('Chromium') < 0);
}
// Whether taking the main video's sound into Web Audio would break its picture
// timing. WebKitGTK presents the picture about a second behind the element's
// clock once the main element is captured; an engine without a frame callback
// cannot line processed sound up at all.
function musicMainCaptureUnsafe() {
	if (musicAppleWebKit()) { return true; }
	return !(typeof HTMLVideoElement !== 'undefined'
		&& HTMLVideoElement.prototype && HTMLVideoElement.prototype.requestVideoFrameCallback);
}
// One-shot escape hatch for the remote fallback: if the lead element cannot
// load, the main element is captured again so the room is not left silent.
var musicNativeVideo = { capture: false };
function musicNativeVideoWanted() {
	if (musicNativeVideo.capture) { return false; }
	if (!musicMainCaptureUnsafe()) { return false; }
	if (!tree || !tree.songs || !tree.songs[0] || tree.songs[0].type != 'video') { return false; }
	var side = musicOutputChannel(mao['me']);
	if (side == 'left' || side == 'right') { return false; }
	if (music_local_delay > 0) { return false; }
	return true;
}
// Every automatic reason to build the shared graph asks here. The conditions
// are the same ones the call sites used to spell out, except that a native
// video (above) stands them down.
function musicGraphWanted() {
	if (musicNativeVideoWanted()) { return false; }
	var side = musicOutputChannel(mao['me']);
	return !!((music_normalize && music_normalize != 'off') || side == 'left' || side == 'right'
		|| musicEqualizerDirty() || music_local_delay > 0 || musicRackActive());
}

// Whether the engine-primary overlay must be taken into the Web Audio graph.
// Capturing an element's sound decouples it from the element's own A/V sync, so
// the default local picture is left native (perfect sync); the graph is built
// only for something that needs the sound: the equalizer, normalization, a
// one-sided Me output, the Me trim, or a remote output that taps the graph.
// Unlike musicGraphWanted this does not stand down for a WebKit main element:
// the penalty is the main element's, not the engine overlay's.
function musicOverlayCaptureWanted() {
	// The audio-engine path has no sound in the overlay, and jawnos-audio owns
	// the effects; capturing a silent element would only fight it. A remote
	// output still needs the graph tap, so it keeps the muxed, native path.
	var remote = typeof musicStreamOutputs == 'function' && musicStreamOutputs().length;
	if (typeof music_video != 'undefined' && (music_video.local_audio || 'browser') == 'engine' && !remote) {
		return false;
	}
	if (remote) { return true; }
	// A browser-side effect rack needs the overlay's sound in the graph. The
	// default local picture stays native for the measured 32 ms of sync it keeps,
	// but an enabled pedal is a reason to accept that trim.
	if (typeof musicRackActive == 'function' && musicRackActive()) { return true; }
	var side = musicOutputChannel(mao['me']);
	if (side == 'left' || side == 'right') { return true; }
	// The local primary overlay is one muxed element: capturing its sound moves
	// it behind the picture by the graph's output buffer (measured ~32 ms) with
	// no second element to correct it, and the browser path is the "native
	// sync" one. Keep it on the element; the Audio engine path applies the
	// equalizer and normalization with the master clock.
	return false;
}

// Which side each remote output should play. A remote that only receives one
// channel still gets the full stereo stream; its own player silences the side
// it was not given.
function musicStreamChannels() {
	var channels = {};
	$.each(musicStreamOutputs(), function(i, key) {
		channels[key] = musicOutputChannel(mao[key]) || 'stereo';
	});
	return channels;
}

// ---- what the window says about the stream ---------------------------------
//
// The pill under the search box is the window's own account of what it is
// sending, and the Audio drawer's L/name/R pills wear the live link state, so
// an output that is only connecting or has stopped answering is visible rather
// than guessed at. Both are painted from this one place, and both are repainted
// after a search re-render (the badge lives in the template, so it comes back
// hidden and is shown again here).
function musicOutputLabel(key) {
	var center = musicPick('.music_output_group[value="' + String(key).replace(/"/g, '\\"') + '"] .music_output_center');
	var label = center.length ? String(center.text() || '').trim() : '';
	return label || key;
}
function musicBroadcastPaint() {
	var badge = musicPick('#music_broadcast');
	if (!badge.length) { return; }
	var outs = musicStreamOutputs();
	var live = 0, names = [];
	for (var i = 0; i < outs.length; i++) {
		if (musicStream.ready[outs[i]]) { live++; }
		names.push(musicOutputLabel(outs[i]));
	}
	// nothing is sent while paused, stopped, or with no remote output lit
	var on = !!(musicStream.active && !musicStream.paused && outs.length);
	badge.attr('state', on ? (live ? 'live' : 'connecting') : 'off');
	if (!on) { badge.hide(); return; }
	badge.find('.music_broadcast_text').text(' ' + outs.length + ': ' + names.join(', '));
	badge.css('display', 'flex');
}
function musicOutputLinkState(key) {
	var rec = musicStream.links[key];
	if (!musicOutputOn(mao[key])) { return (rec && rec.off) ? 'unreachable' : 'off'; }
	if (musicStream.ready[key]) { return 'live'; }
	if (rec && rec.fails) { return 'unreachable'; }
	if (musicStream.active && !musicStream.paused) { return 'connecting'; }
	return 'on';
}
function musicOutputLinkPaint(key) {
	// only a peer has a live link: Me and Srv are this machine's own outputs
	if (!key || key == 'me' || key == 'srv' || key == '127.0.0.1' || String(key).indexOf('.') < 0) { return; }
	var group = musicPick('.music_output_group[value="' + String(key).replace(/"/g, '\\"') + '"]');
	if (!group.length) { return; }
	var state = musicOutputLinkState(key);
	group.attr('link', state);
	var center = group.find('.music_output_center');
	if (state == 'unreachable') {
		var hint = musicPick('#music').attr('unreachable') || 'Unreachable';
		center.attr('title', hint).attr('aria-label', hint);
	}
	else { center.removeAttr('title').removeAttr('aria-label'); }
}
function musicStreamPaint() {
	musicBroadcastPaint();
	$.each(mao, function(k, v) { musicOutputLinkPaint(k); });
}

function musicStreamSendJson(obj) {
	if (musicStream.ws && musicStream.ws.readyState == 1) {
		try { musicStream.ws.send(JSON.stringify(obj)); return true; } catch (e) {}
	}
	return false;
}

// Once the browser has created the playback stream for this start, ask the
// manager to lift a level PulseAudio's stream-restore may have left on it. The
// stream is a pass-through (the graph or the system mixer is the level), so it
// belongs at 100% and unmuted. A short wait lets the sink input appear first.
function musicStreamHealthPing(again) {
	clearTimeout(musicStream.health);
	// One follow-up ping a few seconds later: the browser can re-assert the
	// element's pre-capture level onto the stream after the first ping has
	// already lifted it, which reads as a late volume drop. The follow-up
	// re-lifts it; `again` keeps it to exactly one extra ping.
	if (!again) {
		clearTimeout(musicStream.health2);
		musicStream.health2 = setTimeout(function() { musicStreamHealthPing(true); }, 2500);
	}
	musicStream.health = setTimeout(function() {
		// Only ask for full scale when the element is not carrying the level
		// itself; otherwise WebKit has mapped the slider onto the stream and
		// raising it here would play louder than the slider says.
		var full = (musicVisual && tree && tree.sound && musicVisual.el === tree.sound)
			|| (musicVisual && musicVisual.overlaySource)
			|| (musicSystemWired && musicLocalVolume() > 0);
		$.ajax({
			url: '/manager/music/stream_health?full=' + (full ? '1' : '0'),
			type: 'GET',
			dataType: 'json',
			success: function(d) {
				// the sink reports the graph's real output buffer; prefer the
				// larger of that and what the context says it has
				var l = d ? parseFloat(d.latency) : NaN;
				if (isFinite(l) && l > 0) { musicVisual.graphLatency = l; }
				// the Me delay allows for this latency; re-apply it with the new value
				musicLocalDelayApply();
				musicAheadRetarget();
			},
			error: function() { /* a machine without pactl keeps the browser level */ }
		});
	}, 300);
}

function musicStreamHello() {
	var song = (tree && tree.songs && tree.songs[0]) ? tree.songs[0] : {};
	return {
		type: 'hello',
		outputs: musicStreamOutputs(),
		channels: musicStreamChannels(),
		file: song.file || musicStream.file || '',
		music_data: song,
		rate: (musicVisual.ctx ? musicVisual.ctx.sampleRate : 48000) || 48000,
		channels: 2,
		seek: (tree && tree.sound ? (tree.sound.currentTime || 0) : 0),
		codec: musicStream.codec,
		timestamp: Date.now()
	};
}

function musicStreamTapActive(on, reset) {
	if (!musicStreamTap.node) { return; }
	try { musicStreamTap.node.port.postMessage({ active: !!on, reset: !!reset }); } catch (e) {}
}

// Build the worklet tap. It hangs off the main limiter, or off the lead chain's
// fade when a video on WebKit is fed from the lead rather than the main element.
function musicStreamTapAttach() {
	if (musicStreamTap.ready) { return Promise.resolve(true); }
	if (musicStreamTap.loading) { return musicStreamTap.loading; }
	musicStreamTap.loading = new Promise(function(resolve) {
		var graph = null;
		try { graph = musicAudioGraph(); } catch (e) {}
		var ctx = musicVisual.ctx;
		if (!graph || !ctx || !ctx.audioWorklet || !ctx.audioWorklet.addModule) {
			musicStreamTap.loading = null;
			resolve(false);
			return;
		}
		ctx.audioWorklet.addModule('/js/music_stream_worklet.js').then(function() {
			try {
				var node = new AudioWorkletNode(ctx, 'music-stream-tap', {
					numberOfInputs: 1, numberOfOutputs: 1, outputChannelCount: [2]
				});
				var sink = ctx.createGain();
				sink.gain.value = 0;
				node.connect(sink);
				sink.connect(ctx.destination);
				musicStreamTap.node = node;
				musicStreamTap.sink = sink;
				musicStreamTapSource('local');
				node.port.onmessage = function(e) {
					if (!musicStream.active) { return; }
					var d = e.data || {};
					var pcm = d.pcm;
					if (!pcm) { return; }
					musicSyncStats.received++;
					// A busy main thread (a high-quality video decoding, or the
					// manager pumping frames) lets the worklet's queue grow; sending it
					// afterwards would put a second of audio into pacat and leave the
					// remote a second behind. A video is allowed a deeper queue (its
					// picture answers the delay), which rides out a short stall without
					// the cut-out a music file's tight buffer forces.
					var deep = (musicStream.type == 'video');
					var age = musicVisual.ctx ? ((musicVisual.ctx.currentTime - (d.t || 0)) * 1000) : 0;
					if (age > (deep ? 400 : 150)) {
						musicSyncStats.stale++;
						if (!musicStream.gap) {
							musicStream.gap = 1;
							if (music_stream_codec == 'pcm') { musicStreamSendJson({ type: 'control', action: 'flush' }); }
						}
						return;
					}
					if (musicStream.gap && age < (deep ? 120 : 60)) { musicStream.gap = 0; }
					if (musicStream.paused) { musicSyncStats.paused++; return; }
					if (musicStream.ws && musicStream.ws.readyState == 1) {
						if (musicStream.ws.bufferedAmount < (deep ? 262144 : 32768)) {
							try { musicStream.ws.send(pcm.buffer); } catch (err) { musicSyncStats.sockdrop++; return; }
							musicSyncStats.sent++;
							musicSyncStats.sentBytes += pcm.byteLength || 0;
						}
						else { musicSyncStats.sockdrop++; }
					}
					else { musicSyncStats.offline++; }
				};
				musicStreamTap.ready = true;
				musicStreamTap.loading = null;
				resolve(true);
			}
			catch (e) { musicStreamTap.loading = null; resolve(false); }
		}).catch(function() { musicStreamTap.loading = null; resolve(false); });
	});
	return musicStreamTap.loading;
}

function musicStreamConnect() {
	if (!musicStream.active) { return; }
	if (musicStream.ws && (musicStream.ws.readyState == 0 || musicStream.ws.readyState == 1)) { return; }
	var scheme = (location.protocol == 'https:') ? 'wss://' : 'ws://';
	var ws;
	try { ws = new WebSocket(scheme + location.host + '/manager/music/stream?browser=1'); }
	catch (e) { return; }
	musicStream.ws = ws;
	ws.onopen = function() {
		musicStream.reconnect = 0;
		// a fresh connection measures a fresh pipeline; do not keep an old max.
		// Opus has its own encoder/decoder buffer, so start near its real range
		// rather than the PCM default while the pings settle.
		musicStream.latency = (musicStream.codec == 'opus') ? 300 : 0;
		musicStream.latencies = {};
		musicStream.measured = {};
		musicStream.starts = {};
		musicStream.ready = {};
		musicStream.failed = {};
		musicStreamRetryClear();
		musicStreamPaint();
		musicStreamSendJson(musicStreamHello());
		musicStreamMark();
		if (musicStream.codec != 'opus') {
			// the lead may have become ready while the socket was connecting, after
			// the start chose the live tap; take it now, before audio flows
			musicStreamTapSource(musicAhead.ready ? 'ahead' : 'local');
			musicStreamTapActive(true, true);
		}
		else {
			// do not wait forever on an unreachable output; start for the ones
			// that answered, and a later one will be marked closed
			setTimeout(function() {
				if (musicStream.ws !== ws || !musicStream.active || musicStream.codec != 'opus' || musicOpus.recorder) { return; }
				for (var k in musicStream.ready) {
					if (musicStream.ready[k]) { musicOpusRecord(); return; }
				}
			}, 2000);
		}
	};
	ws.onmessage = function(e) {
		if (typeof e.data != 'string') { return; }
		var d;
		try { d = JSON.parse(e.data); } catch (err) { return; }
		if (d.type == 'ready') {
			if (d.ok === 0) {
				musicStreamOutputLost(d.key, 'ready:' + (d.error || 'failed'));
			}
			else {
				musicStream.ready[d.key] = 1;
				delete musicStream.failed[d.key];
				musicStreamOutputReady(d.key);
			}
			musicStreamMaybeRecord();
		}
		else if (d.type == 'latency') {
			musicStream.ready[d.key] = 1;
			musicStream.latencies[d.key] = d.ms || 0;
			if (d.ms > musicStream.latency) { musicStream.latency = d.ms; }
			musicVideoDelayUpdate(d.key, d.ms || 0);
			musicStreamOutputReady(d.key);
			musicAheadRetarget();
		}
		else if (d.type == 'mark_now') {
			// a receiver has just started; a beacon now lets it report the fresh
			// pipeline in half a second instead of waiting for the next report
			musicStreamMark();
		}
		else if (d.type == 'sync') {
			if (!d.key) { return; }
			// A receiver that restarted its player (a resume, a seek, a dropped
			// buffer) has a new pipeline. The old measurement belongs to the old
			// player; keeping it is what leaves the room ahead of the picture
			// until the slow average catches up.
			if (d.starts !== undefined) {
				var prior_starts = musicStream.starts[d.key];
				musicStream.starts[d.key] = d.starts;
				if (prior_starts !== undefined && prior_starts != d.starts) {
					delete musicStream.measured[d.key];
					musicAhead.seekAt = 0;
				}
			}
			if (d.flushed) {
				// the receiver threw its stale buffer away to get back near live;
				// the next report measures the fresh player
				delete musicStream.measured[d.key];
				musicRemoteDelayShow();
				musicAheadRetarget();
				return;
			}
			// The receiver's own answer to a beacon: how far behind that mark it is
			// actually playing, its buffered audio plus any shortfall since the
			// mark. A report with no live mark behind it says nothing - and neither
			// does one from a receiver that has not seen a beacon yet, whose zero
			// would otherwise replace the ping estimate.
			if (d.paused || !d.alive) { return; }
			// A mark goes out every two seconds. A much older one means the
			// receiver missed it (a stall), and its shortfall is not a new pipeline
			// size - taking it would throw the lead seconds into the future.
			if (!(d.seq > 0) || !(d.age_ms >= 0) || d.age_ms > 3000) { return; }
			var lag = Math.max(0, (d.lag_ms || 0) + (d.rtt_ms || 0));
			var prev = musicStream.measured[d.key];
			var ms;
			if (!prev) {
				// a new pipeline (or one whose measurement went stale): adopt it
				// at once, and let the lead re-anchor without the usual throttle
				ms = Math.round(lag);
				musicAhead.seekAt = 0;
			}
			else {
				// The pipeline moves slowly and the pipe's own jitter is not worth
				// chasing; a slow average keeps the lead steady. A single stalled
				// report is clamped to a few milliseconds of movement.
				var delta = lag - prev.ms;
				if (delta > 150) { delta = 150; }
				else if (delta < -150) { delta = -150; }
				ms = Math.round(prev.ms + delta * 0.2);
			}
			musicStream.measured[d.key] = { ms: ms, at: Date.now() };
			musicStream.ready[d.key] = 1;
			musicStreamOutputReady(d.key);
			// the receiver's position is what the lead follows; this is the one
			// place a new measurement enters the ahead element. Show the readout
			// after the lead moves, so it reports the net offset, not a transient.
			musicAheadRetarget();
			musicRemoteDelayShow();
		}
		else if (d.type == 'closed' || d.type == 'error' || d.type == 'stopped') {
			// a lost output is reopened; it used to stay silent for the rest of
			// the track because only hello/outputs opens a peer connection.
			// The manager's error names are definitive (no row, no address, no
			// audio, the receiver refused), so they count towards auto-off
			// faster than a plain close.
			musicStreamOutputLost(d.key, d.type == 'error' ? (d.error || 'error') : '');
			musicAheadRetarget();
			musicStreamMaybeRecord();
		}
	};
	ws.onerror = function() {};
	ws.onclose = function() {
		if (musicStream.ws === ws) { musicStream.ws = null; }
		// the next connection gets a fresh recorder and WebM header
		if (musicStream.codec == 'opus') { musicOpusStopRecorder(); }
		if (!musicStream.active || musicStream.paused) { return; }
		if (musicStream.reconnect < 3) {
			musicStream.reconnect++;
			setTimeout(function() { musicStreamConnect(); }, 1000);
		}
		else {
			musicStream.active = false;
			musicStreamTapActive(false, true);
			musicAheadStop();
			musicSyncWatchStop();
			musicStreamPaint();
		}
	};
}

// A remote output that dropped is reopened instead of staying silent for the
// rest of the track. The manager only opens a peer connection on hello/outputs,
// so a fresh outputs message is what asks it to try again. Backoff keeps a
// speaker that is switched off from being hammered.
function musicStreamOutputStillOn(key) {
	return !!key && $.inArray(key, musicStreamOutputs()) >= 0;
}
function musicStreamRetryClear() {
	for (var k in musicStream.retryTimers) { clearTimeout(musicStream.retryTimers[k]); }
	musicStream.retryTimers = {};
	musicStream.retry = {};
}
function musicStreamReopen(key) {
	if (!musicStream.active || musicStream.paused) { return; }
	if (!musicStreamOutputStillOn(key)) { return; }
	musicStreamSendJson({ type: 'outputs', outputs: musicStreamOutputs(), channels: musicStreamChannels() });
}
// The same save the Audio drawer's own buttons make. The setting is per machine
// and the stream reads it back, so writing the database here would be a second
// source of truth.
function musicOutputTurnOff(key, rec, why) {
	var fails = rec ? (rec.fails || 0) : 0;
	var span = (rec && rec.first) ? Math.max(0, Date.now() - rec.first) : 0;
	// Keep the record, marked as a turn-off: the Audio drawer keeps the red edge
	// and the reason on that pill until the person presses it again (which
	// clears the evidence) or playback stops.
	if (rec) { rec.off = 1; musicStream.links[key] = rec; }
	delete musicStream.failed[key];
	delete musicStream.ready[key];
	delete musicStream.latencies[key];
	clearTimeout(musicStream.retryTimers[key]);
	delete musicStream.retryTimers[key];
	delete musicStream.retry[key];
	if (!musicOutputOn(mao[key])) { musicStreamPaint(); return; }
	mao[key] = 'off';
	musicOutputPaint(key, 'off');
	musicStreamPaint();
	$.ajax({
		url: '/music/audio_output_select',
		type: 'POST',
		data: { state: 'off', output: key },
		success: function(response) {
			if (!response) { return; }
			mao = response;
			$.each(mao, function(k, v) { musicOutputPaint(k, v); });
			musicVolumeApply();
			updateMusicMuteIcon();
			musicStreamPaint();
		}
	});
	try { console.warn('music: output ' + key + ' turned off after ' + fails + ' failed attempts'); } catch (e) {}
	// the stream log is the record of why a room went quiet (~/.president/music_sync.jsonl)
	musicStreamSendJson({ type: 'sync_report', event: 'output_off', key: key, fails: fails, span_ms: span, error: why || '' });
	if (musicStream.active) {
		if (!musicStreamOutputs().length) { musicStreamStop(); }
		else { musicStreamSendJson({ type: 'outputs', outputs: musicStreamOutputs(), channels: musicStreamChannels() }); }
	}
}
function musicStreamOutputLost(key, why) {
	if (!key) { return; }
	delete musicStream.ready[key];
	delete musicStream.latencies[key];
	musicStream.failed[key] = 1;
	if (!musicStreamOutputStillOn(key)) { musicStreamPaint(); return; }
	// A paused or stopped stream is not evidence either: the receiver stops its
	// player on purpose then, and resume re-announces every output anyway.
	if (!musicStream.active || musicStream.paused) { musicStreamPaint(); return; }
	// The evidence for turning this output off. A successful start clears it,
	// so a momentary stall does not accumulate into a verdict.
	var now = Date.now();
	var rec = musicStream.links[key] || { fails: 0, first: now, hard: 0 };
	rec.fails = (rec.fails || 0) + 1;
	if (why) { rec.hard = (rec.hard || 0) + 1; }
	rec.last = now;
	rec.error = why || rec.error || '';
	musicStream.links[key] = rec;
	if (musicOutputAutoOff(key, rec, now)) { musicOutputTurnOff(key, rec, why); return; }
	var n = musicStream.retry[key] || 0;
	musicStream.retry[key] = Math.min(8, n + 1);
	// keep trying every 30 s while the stream runs: a machine that reboots or
	// wakes should come back without the listener toggling its output again
	var wait = Math.min(30000, 1000 * Math.pow(2, Math.min(n, 5)));
	clearTimeout(musicStream.retryTimers[key]);
	musicStream.retryTimers[key] = setTimeout(function() {
		delete musicStream.retryTimers[key];
		musicStreamReopen(key);
	}, wait);
	musicStreamPaint();
}
function musicStreamOutputReady(key) {
	delete musicStream.retry[key];
	delete musicStream.links[key];
	delete musicStream.failed[key];
	if (musicStream.retryTimers[key]) { clearTimeout(musicStream.retryTimers[key]); delete musicStream.retryTimers[key]; }
	musicStreamPaint();
}

// ---- the sync watch ---------------------------------------------------------
// The stream reports what it sent, what it had to drop, and what the picture is
// doing. It is diagnostic only: nothing here changes playback.
function musicVideoWatch(el) {
	if (!el || el._syncWatch) { return; }
	el._syncWatch = 1;
	el.addEventListener('waiting', function() {
		if (!musicVideoStats.waitAt) {
			musicVideoStats.waitAt = Date.now();
			musicVideoStats.waitCt = el.currentTime || 0;
		}
		musicVideoStats.waits++;
		// the picture has stopped; letting the audio-only tap run on would put
		// it ahead by the length of every stall
		musicAheadPause();
	});
	var settled = function() {
		if (musicVideoStats.waitAt) {
			musicVideoStats.stalled_ms += Date.now() - musicVideoStats.waitAt;
			musicVideoStats.waitAt = 0;
			musicVideoStats.waitCt = 0;
		}
		// the picture is moving again; realign the ahead tap to it
		musicAheadResume();
		// and re-measure the picture's lag after a seek or a resume
		musicPictureWatch();
	};
	el.addEventListener('playing', settled);
	el.addEventListener('canplay', settled);
	el.addEventListener('seeked', settled);
}
// A `waiting` event marks a stalled picture, but there is no event when the
// stall ends if the picture simply resumes. The mark stops the beacons (the
// clock had stopped while the tap kept sending), so a mark left behind goes
// stale and the lead falls back to a ping that is no longer the pipeline. The
// lead's own 250 ms tick can clear it, but that tick does not run when the lead
// element is not ready or has failed. Every caller that cares asks here.
function musicStallClear() {
	var v = tree && tree.sound;
	if (!musicVideoStats.waitAt) { return false; }
	if (!v || v.paused || v.ended) { return false; }
	if ((v.currentTime || 0) > (musicVideoStats.waitCt || 0) + 0.2) {
		musicVideoStats.stalled_ms += Date.now() - musicVideoStats.waitAt;
		musicVideoStats.waitAt = 0;
		musicVideoStats.waitCt = 0;
		return true;
	}
	return false;
}

// Sample the picture twice a second. A run of near-black while the picture is
// on screen is the blackout being reported; counting it is what lets a trace
// separate a decoder stall from a dark scene.
function musicSyncBlackTick() {
	var v = tree && tree.sound;
	var now = Date.now();
	if (!v || !v.tagName || v.tagName.toLowerCase() != 'video' || v.paused || v.ended
		|| !tree.songs || !tree.songs[0] || tree.songs[0].type != 'video'
		|| v.readyState < 2 || !v.videoWidth || !v.offsetWidth || !v.offsetHeight) {
		musicVideoStats.in_black = 0;
		return;
	}
	var c = musicVideoStats.canvas;
	if (!c) { c = musicVideoStats.canvas = document.createElement('canvas'); c.width = 32; c.height = 18; }
	var g = c.getContext('2d', { willReadFrequently: true });
	var dark = false;
	try {
		g.drawImage(v, 0, 0, c.width, c.height);
		var d = g.getImageData(0, 0, c.width, c.height).data;
		var sum = 0;
		for (var i = 0; i < d.length; i += 4) { sum += d[i] + d[i + 1] + d[i + 2]; }
		dark = (sum / (d.length / 4)) < 2;
	}
	catch (e) { return; }
	if (dark) {
		if (!musicVideoStats.in_black) {
			musicVideoStats.in_black = 1;
			musicVideoStats.black_at = now;
			musicVideoStats.black_runs++;
		}
		return;
	}
	if (musicVideoStats.in_black) {
		var run = now - (musicVideoStats.black_at || now);
		musicVideoStats.black_ms += run;
		if (run > musicVideoStats.black_max_ms) { musicVideoStats.black_max_ms = run; }
		musicVideoStats.in_black = 0;
	}
}
function musicSyncReport() {
	if (!musicStream.active) { return; }
	// a picture that has moved on is not stalled any more; let the beacon go
	if (musicStallClear()) { musicAheadResume(); }
	// a beacon every report; the receiver's answer is what the picture follows
	musicStreamMark();
	var v = tree && tree.sound;
	var q = null;
	try { q = (v && v.getVideoPlaybackQuality) ? v.getVideoPlaybackQuality() : null; } catch (e) {}
	musicStreamSendJson({
		type: 'sync_report',
		t: Date.now(),
		codec: musicStream.codec,
		paused: musicStream.paused ? 1 : 0,
		ws: musicStream.ws ? musicStream.ws.readyState : -1,
		buffered: musicStream.ws ? (musicStream.ws.bufferedAmount || 0) : 0,
		outputs: musicStreamOutputs(),
		ready: musicStream.ready,
		failed: musicStream.failed,
		latencies: musicStream.latencies,
		measured: musicStream.measured,
		retry: musicStream.retry,
		received: musicSyncStats.received,
		stale: musicSyncStats.stale,
		sockdrop: musicSyncStats.sockdrop,
		offline: musicSyncStats.offline,
		paused_frames: musicSyncStats.paused,
		sent: musicSyncStats.sent,
		sent_kb: Math.round(musicSyncStats.sentBytes / 1024),
		audio_state: (musicVisual.ctx ? musicVisual.ctx.state : ''),
		graph_ms: Math.round((musicVisual.graphLatency || 0) * 1000),
		ahead: {
			on: musicAhead.ready ? 1 : 0,
			failed: musicAhead.failed ? 1 : 0,
			lead_ms: Math.round((musicAhead.target || 0) * 1000),
			err_ms: Math.round((musicAhead.err || 0) * 1000),
			rate: musicAhead.rate || 1,
			seeks: musicAhead.seekCount || 0,
			src_ms: musicAhead.el ? Math.round((musicAhead.el.currentTime || 0) * 1000) : 0,
			pic_ms: Math.round((musicPicture.lag || 0) * 1000),
			pic_raw_ms: Math.round((musicPicture.raw || 0) * 1000),
			local_ms: (musicVisual && musicVisual.localDelay) ? Math.round((musicVisual.localDelay.delayTime.value || 0) * 1000) : 0,
			el_ready: musicAhead.el ? musicAhead.el.readyState : -1,
			seeking: (musicAhead.el && musicAhead.el.seeking) ? 1 : 0,
			el_paused: (musicAhead.el && musicAhead.el.paused) ? 1 : 0,
			source: (musicStreamTap.source || 'local'),
			mode: (musicAhead.mode || ''),
			offset_ms: (music_sync_offset || 0)
		},
		video: v ? {
			ct: Math.round((v.currentTime || 0) * 100) / 100,
			paused: v.paused ? 1 : 0,
			seeking: v.seeking ? 1 : 0,
			ready: v.readyState,
			dropped: q ? q.droppedVideoFrames : 0,
			frames: q ? q.totalVideoFrames : 0,
			waits: musicVideoStats.waits,
			stalled_ms: musicVideoStats.stalled_ms,
			black_runs: musicVideoStats.black_runs,
			black_ms: musicVideoStats.black_ms,
			black_max_ms: musicVideoStats.black_max_ms
		} : null
	});
}
function musicSyncWatchStart() {
	if (musicStream.reportTimer) { return; }
	musicStream.reportTimer = setInterval(musicSyncReport, 2000);
	musicStream.blackTimer = setInterval(musicSyncBlackTick, 500);
	musicStream.resumeTimer = setInterval(musicStreamResumeWatch, 500);
	musicVideoWatch(tree && tree.sound);
}
// A resume event can be missed (or overtaken by a late pause), leaving the
// stream paused while the picture runs. That is the state where the remote
// falls behind and only a fresh play/pause brings it back, so put it right on
// a short watch instead of waiting for the next event.
function musicStreamResumeWatch() {
	if (!musicStream.active) { return; }
	// a stall whose end event was missed clears here within half a second
	if (musicStallClear()) { musicAheadResume(); musicStreamMark(); }
	if (!musicStream.paused) { return; }
	var v = tree && tree.sound;
	if (!v || v.paused || v.ended) { return; }
	if (!musicStreamOutputs().length) { return; }
	musicStreamControl('resume');
}
function musicSyncWatchStop() {
	if (musicStream.reportTimer) { clearInterval(musicStream.reportTimer); musicStream.reportTimer = 0; }
	if (musicStream.blackTimer) { clearInterval(musicStream.blackTimer); musicStream.blackTimer = 0; }
	if (musicStream.resumeTimer) { clearInterval(musicStream.resumeTimer); musicStream.resumeTimer = 0; }
	if (musicVideoStats.in_black) {
		var run = Date.now() - (musicVideoStats.black_at || Date.now());
		musicVideoStats.black_ms += run;
		if (run > musicVideoStats.black_max_ms) { musicVideoStats.black_max_ms = run; }
		musicVideoStats.in_black = 0;
	}
}

// Opus is a container stream: the first blob carries the WebM header, so the
// recorder may only start once every enabled output's ffmpeg is up. Otherwise
// the header reaches some remotes and not others, and those decoders fail on
// headerless clusters.
function musicStreamMaybeRecord() {
	if (musicStream.codec != 'opus' || musicOpus.recorder) { return; }
	var outs = musicStreamOutputs();
	for (var i = 0; i < outs.length; i++) {
		if (!musicStream.ready[outs[i]] && !musicStream.failed[outs[i]]) { return; }
	}
	var any = false;
	for (var j = 0; j < outs.length; j++) { if (musicStream.ready[outs[j]]) { any = true; break; } }
	if (any) { musicOpusRecord(); }
}

function musicStreamStart(file, seek) {
	if (!musicStreamSupported()) {
		console.warn('music: this browser cannot tap the player for remote audio');
		return false;
	}
	if (!musicStreamOutputs().length) { return false; }
	// A remote output taps the shared graph, so an engine-primary overlay left
	// native must join it before the tap is built.
	if (typeof musicVideoGraphAttach == 'function') { try { musicVideoGraphAttach(); } catch (e) {} }
	var opus = (music_stream_codec == 'opus');
	if (!opus && !window.AudioWorkletNode) { opus = true; }
	if (opus && !window.MediaRecorder) { opus = false; }
	musicStream.active = true;
	musicStream.paused = false;
	musicStream.attached = false;
	musicStream.gap = 0;
	musicStream.codec = opus ? 'opus' : 'pcm';
	musicStream.latency = opus ? 300 : 0;
	musicStream.latencies = {};
	musicStream.measured = {};
	musicStream.starts = {};
	musicStream.ready = {};
	musicStream.failed = {};
	// a new playback gets a fresh chance at every output: last track's failures
	// are not evidence against this one
	musicStream.links = {};
	// A new stream is a fresh try at the lead. A load cut short by a suspended
	// page or a busy disk used to disable the lead for the rest of the track,
	// which left the room tapping the live picture - a whole picture-lag ahead.
	// The cooldown keeps a genuine failure from restarting Opus in a loop.
	if (musicAhead.failed && Date.now() - (musicAhead.failedAt || 0) > 5000) {
		musicAhead.failed = false;
		musicAhead.failedAt = 0;
	}
	musicStreamRetryClear();
	musicSyncStats = { received: 0, stale: 0, sockdrop: 0, offline: 0, paused: 0, sent: 0, sentBytes: 0 };
	musicVideoStats.waits = 0;
	musicVideoStats.stalled_ms = 0;
	musicVideoStats.black_runs = 0;
	musicVideoStats.black_ms = 0;
	musicVideoStats.black_max_ms = 0;
	musicVideoStats.in_black = 0;
	musicVideoStats.waitAt = 0;
	musicSyncWatchStart();
	musicStreamPaint();
	musicStream.file = file || (tree.songs[0] ? tree.songs[0].file : '');
	musicStream.type = (tree.songs[0] && tree.songs[0].type) || '';
	var attach = opus ? Promise.resolve(musicOpusAttach()) : musicStreamTapAttach();
	attach.then(function(ok) {
		if (!musicStream.active) { return; }
		// the audio context may still be suspended on the first play; onplaying
		// calls back in once it is running
		if (!ok) { return; }
		musicStream.attached = true;
		var want_ahead = !musicAhead.failed
			&& tree && tree.songs && tree.songs[0] && tree.songs[0].type == 'video'
			&& tree.sound && tree.sound.tagName && tree.sound.tagName.toLowerCase() == 'video';
		// Start on whatever source is ready this instant and load the lead in the
		// background. Waiting for it here made a first play open the socket up to
		// two and a half seconds late; the ready handler below switches the live
		// tap to the lead (and flushes the receiver) as soon as it arrives.
		var use_ahead = want_ahead && musicAhead.ready;
		musicStreamTapSource(use_ahead ? 'ahead' : 'local');
		musicOpusSource();
		musicStreamConnect();
		if (!opus) { musicStreamTapActive(true, true); }
		if (use_ahead) { musicAheadResume(); }
		else if (want_ahead) { musicAheadStart(); }
	});
	return true;
}

// ---- Opus ---------------------------------------------------------------
// MediaRecorder produces a live WebM/Opus stream from the same limiter tap.
// It is one recorder per websocket connection: a reconnect gets a fresh
// recorder so the remote's new ffmpeg sees a WebM header first. A pause keeps
// the recorder alive and simply stops sending, so resuming needs no new header.
function musicOpusAttach() {
	if (musicOpus.active) { return true; }
	var graph = null;
	try { graph = musicAudioGraph(); } catch (e) {}
	var ctx = musicVisual.ctx;
	if (!graph || !ctx || !window.MediaRecorder || !musicVisual.limiter) { return false; }
	var dest = ctx.createMediaStreamDestination();
	musicOpus.dest = dest;
	musicOpusSource();
	musicOpus.active = true;
	return true;
}

function musicOpusRecord() {
	if (!musicOpus.dest || musicOpus.recorder) { return; }
	musicOpusStopRecorder();
	musicOpus.gen++;
	var gen = musicOpus.gen;
	var mime = '';
	try {
		if (MediaRecorder.isTypeSupported('audio/webm;codecs=opus')) { mime = 'audio/webm;codecs=opus'; }
		else if (MediaRecorder.isTypeSupported('audio/webm')) { mime = 'audio/webm'; }
	}
	catch (e) {}
	var rec;
	try {
		rec = new MediaRecorder(musicOpus.dest.stream, mime ? { mimeType: mime, audioBitsPerSecond: 128000 } : {});
	}
	catch (e) { return; }
	rec.ondataavailable = function(e) {
		if (!e.data || !e.data.size) { return; }
		if (gen !== musicOpus.gen) { return; }
		// Blob -> ArrayBuffer is async; chain it so WebM clusters stay in order
		musicOpus.chain = musicOpus.chain.then(function() {
			return e.data.arrayBuffer();
		}).then(function(buf) {
			// a stopped recorder's final blob must not land in a new stream
			if (gen !== musicOpus.gen) { return; }
			if (!musicStream.active || musicStream.paused) { return; }
			if (musicStream.ws && musicStream.ws.readyState == 1) {
				// never drop an Opus cluster: a missing one breaks the decoder
				try { musicStream.ws.send(buf); } catch (err) {}
			}
		}).catch(function() {});
	};
	try { rec.start(100); } catch (e) { return; }
	musicOpus.recorder = rec;
}

function musicOpusStopRecorder() {
	musicOpus.gen++;
	if (!musicOpus.recorder) { return; }
	try { musicOpus.recorder.stop(); } catch (e) {}
	musicOpus.recorder = null;
}

function musicOpusStop() {
	musicOpusStopRecorder();
	if (musicOpus.dest) {
		try { musicOpus.dest.disconnect(); } catch (e) {}
		musicOpus.dest = null;
	}
	musicOpus.active = false;
	musicOpus.chain = Promise.resolve();
}

// A codec or output change during Opus needs a new WebM header for every
// decoder, so the whole stream is restarted rather than patched.
function musicStreamRestart() {
	if (!musicStream.active) { return; }
	var playing = (tree.sound.state == 1);
	var file = (tree.songs[0] ? tree.songs[0].file : musicStream.file);
	var seek = tree.sound.currentTime;
	musicStreamStop();
	if (playing) { musicStreamStart(file, seek); }
}

function musicStreamStop() {
	if (musicStream.ws) {
		musicStreamSendJson({ type: 'control', action: 'stop' });
		try { musicStream.ws.close(); } catch (e) {}
		musicStream.ws = null;
	}
	musicStream.active = false;
	musicStream.paused = false;
	musicStream.reconnect = 0;
	musicStream.ready = {};
	musicStream.failed = {};
	musicStream.links = {};
	musicStream.latency = 0;
	musicStream.latencies = {};
	musicStream.measured = {};
	musicRemoteDelayShow();
	musicStream.attached = false;
	musicStream.gap = 0;
	clearTimeout(musicStream.seekTimer);
	musicStream.seekTimer = 0;
	musicStreamTapActive(false, true);
	musicOpusStop();
	musicAheadStop();
	musicSyncWatchStop();
	musicStreamRetryClear();
	musicStreamPaint();
}

function musicStreamControl(action, extra) {
	if (!musicStream.active) { return; }
	var d = extra || {};
	d.type = 'control';
	d.action = action;
	if (d.seek === undefined) { d.seek = tree.sound.currentTime; }
	if (!d.file) { d.file = (tree.songs[0] ? tree.songs[0].file : musicStream.file); }
	if (!d.music_data && tree.songs[0] && (action == 'track' || action == 'seek')) { d.music_data = tree.songs[0]; }
	musicStreamSendJson(d);
	if (action == 'pause') {
		musicStream.paused = true;
		musicAheadPause();
		if (musicStream.codec != 'opus') {
			musicStreamTapActive(false);
			// the receiver stops pacat here and starts a fresh one on resume; a
			// measurement from the old player would lead the new one too far
			musicStream.measured = {};
			musicRemoteDelayShow();
		}
	}
	if (action == 'resume') {
		musicStream.paused = false;
		if (musicStream.codec != 'opus') { musicStreamTapActive(true); }
		musicAheadResume();
		// a retry that fired during the pause gave up; resume is the moment to
		// ask for any output that is no longer connected
		musicStreamSendJson({ type: 'outputs', outputs: musicStreamOutputs(), channels: musicStreamChannels() });
		musicStreamRetryClear();
	}
	// the timeline restarted: a mark now anchors the new position for the receiver
	if (action == 'seek' || action == 'track' || action == 'resume') { musicStreamMark(); }
	musicStreamPaint();
}

// A beacon through the audio socket: the media position at the moment these
// samples were sent. It rides in order with the audio, so the receiver can say
// how far behind the mark it is actually playing; the answer comes back as a
// `sync` message and that measurement is what the lead follows. The mark names
// the source the tap is reading - the ahead element when it is carrying the
// remote - so the answer is the pipeline delay itself.
function musicStreamMark() {
	if (!musicStream.active || musicStream.paused) { return; }
	var v = tree && tree.sound;
	if (!v || v.paused || v.ended) { return; }
	// A stalled picture has a frozen clock while the tap keeps sending silence;
	// a mark then would name audio that is not what is arriving. A clock that
	// has moved on means the stall was over even if its event never came. A lead
	// element in the middle of a correction is the same: its clock has jumped,
	// the samples have not.
	if (musicVideoStats.waitAt && !musicStallClear()) { return; }
	if (musicAhead.ready && musicAhead.el && musicAhead.el.seeking) { return; }
	musicStream.markSeq = (musicStream.markSeq || 0) + 1;
	musicStreamSendJson({ type: 'mark', seq: musicStream.markSeq, media_ms: Math.round(musicTapMedia() * 1000) });
}

// The measured delay of the furthest-behind output, in the Audio drawer. It is
// what is left after the lead: the receiver's pipeline, less the lead given to
// it and the picture's own lag. Zero means the room is in step with the frame
// on screen; a negative number means it is playing ahead of the picture.
function musicRemoteDelayShow() {
	var el = musicPick('#music_remote_delay_value');
	if (!el.length) { return; }
	var now = Date.now(), ms = null;
	var lead = (typeof musicAhead != 'undefined' && musicAhead.ready ? (musicAhead.target || 0) : 0) * 1000;
	var pic = (typeof musicPicture != 'undefined' ? (musicPicture.lag || 0) : 0) * 1000;
	for (var k in musicStream.measured) {
		var m = musicStream.measured[k];
		if (!m || (now - m.at) >= 8000) { continue; }
		var net = m.ms - lead - pic;
		if (ms === null || net > ms) { ms = net; }
	}
	el.text(ms === null ? '\u2014' : (Math.round(ms) + ' ms'));
}

// A pause stops the graph and the receiver both. The receiver's player starts
// again with a fresh buffer, but the pipeline's delay is the same, so the lead
// kept from before the pause is the best starting point; the next beacon trims
// it. A hard re-anchor puts the lead element back at the live moment first.
function musicResumeSync() {
	musicRemoteDelayShow();
	musicAheadResume();
}

function musicStreamOutputsChanged() {
	if (!musicStream.active) { return; }
	var outs = musicStreamOutputs();
	if (!outs.length) { musicStreamStop(); return; }
	musicStreamSendJson({ type: 'outputs', outputs: outs, channels: musicStreamChannels() });
	// a fresh outputs message is also the retry path for a dropped output
	musicStreamRetryClear();
	musicAheadRetarget();
	musicStreamPaint();
}

// ---- the ahead tap ----------------------------------------------------------
// A remote hears what it is sent a measured moment late. Delaying the picture
// needed a second video decoder; sending the sound early needs only an audio
// decoder. A hidden <audio> element reads the same /play source at the player's
// position plus the measured lead, through its own copy of the processing
// chain, so normalization, the equalizer and the remote volume still apply.
// The remote's own buffer spends the lead, so its sound and the picture agree
// while the picture stays live.
//
// The lead is the receiver's own measurement. Each `mark` names the media time
// of the samples around it, and the `sync` answer says how far behind that mark
// the receiver is actually playing. With the ahead element carrying the tap,
// that answer is the pipeline delay itself - the number the lead has to be. A
// trim moves the sound later (positive) or earlier (negative).
var musicAhead = {
	el: null, source: null, chain: null, src: '', ready: false, starting: false,
	failed: false, failedAt: 0, gen: 0, timer: 0, retryTimer: 0, waiters: [], waitTimer: 0,
	target: 0, err: 0, seekAt: 0, seekCount: 0, rate: 1, hold: false, mode: '',
	base: 2.0, maxDelay: 8.0, snap: false, fadeTo: 0, fadeTimer: 0, fading: false
};
// The lead reads the same /play source through its own copy of the chain.
// Music.pl answers `ahead=1` with a fixed whole-file Range, so the element can
// seek freely - including backwards, which a negative lead needs.

// The presented picture lags the element's clock. The browser keeps its own
// sound with the picture, but once the sound goes through Web Audio (any
// normalization, EQ, L/R split or remote output) it leaves that path and runs
// ahead by exactly this lag. requestVideoFrameCallback reports the media time
// of the frame on screen, which is the measurement.
var musicPicture = { lag: 0, raw: 0, at: 0, queued: false, queuedAt: 0, applied: 0, ct: 0, pending: 0 };

// The graph's own output buffer: sound through it lands this much later.
function musicGraphLatency() {
	var ctx = musicVisual && musicVisual.ctx;
	var l = (musicVisual && musicVisual.graphLatency) ? musicVisual.graphLatency : 0;
	if (!ctx) { return l; }
	try { l = Math.max(l, ctx.outputLatency || 0, ctx.baseLatency || 0); } catch (e) {}
	return (isFinite(l) && l > 0) ? l : 0;
}
// The element whose picture is on screen and whose sound is in the graph: the
// engine-primary overlay when it is the media, otherwise #video. Capturing the
// element into Web Audio takes its sound away from the browser's own A/V sync,
// so the Me delay must follow the same element the picture does.
function musicPictureElement() {
	var el = (typeof musicVideoClockEl == 'function') ? musicVideoClockEl() : null;
	return el || ((tree && tree.sound) ? tree.sound : null);
}
function musicGraphCarriesLocal() {
	if (!musicVisual) { return false; }
	var el = musicPictureElement();
	if (!el) { return false; }
	if (musicVisual.source && musicVisual.el === el) { return true; }
	return !!(musicVisual.overlaySource && musicVisual.overlayEl === el);
}

// Measure how far the element's clock is ahead of the picture on screen. The
// callback runs as a frame is presented, so currentTime - mediaTime is the lag.
// A step is only taken when it is confirmed - the clock genuinely jumped, or
// two frames in a row agree - because one frame reading a second off used to
// throw the lead (and the Me delay) a second forward and straight back.
function musicPictureWatch() {
	var v = musicPictureElement();
	if (!v || !v.requestVideoFrameCallback) { return; }
	if (musicPicture.queued) {
		// a callback can be lost when the page is hidden; do not let that stop
		// the measurement for the rest of the session
		if (Date.now() - (musicPicture.queuedAt || 0) < 1000) { return; }
		musicPicture.queued = false;
	}
	if (!tree.songs || !tree.songs[0] || tree.songs[0].type != 'video' || v.paused || v.ended) { return; }
	musicPicture.queued = true;
	musicPicture.queuedAt = Date.now();
	try {
		v.requestVideoFrameCallback(function(now, meta) {
			musicPicture.queued = false;
			if (!tree || musicPictureElement() !== v || v.paused || v.ended) { return; }
			var mt = (meta && typeof meta.mediaTime == 'number') ? meta.mediaTime : NaN;
			if (isFinite(mt) && mt >= 0) {
				var lag = (v.currentTime || 0) - mt;
				if (isFinite(lag) && lag > -1.5 && lag < 5) {
					// A presented frame cannot really lead the element's own clock
					// by a perceptible amount; a negative reading is a quirk.
					if (lag < 0) { lag = 0; }
					var ct = v.currentTime || 0;
					var moved = Math.abs(ct - (musicPicture.ct || 0));
					musicPicture.ct = ct;
					musicPicture.raw = lag;
					var took = true;
					if (!musicPicture.at) {
						musicPicture.lag = lag;
					}
					else {
						var d = lag - musicPicture.lag;
						if (moved > 1.5) {
							// the element jumped (a seek, a fresh decoder): take it now
							musicPicture.lag = lag;
							musicPicture.pending = 0;
							musicAhead.seekAt = 0;
						}
						else if (Math.abs(d) <= 0.25) {
							musicPicture.lag = musicPicture.lag * 0.65 + lag * 0.35;
							musicPicture.pending = 0;
						}
						else if (musicPicture.pending && Math.abs(lag - musicPicture.pending) <= 0.15) {
							// two frames agree, so the lag really did change
							musicPicture.lag = lag;
							musicPicture.pending = 0;
							musicAhead.seekAt = 0;
						}
						else {
							// One frame reading a second off is a decoder hiccup, not
							// a new lag. Snapping to it threw the lead forward a
							// second and then back - the drift and the detune - so
							// wait for the next frame to agree before moving.
							musicPicture.pending = lag;
							took = false;
						}
					}
					if (took) { musicPicture.at = Date.now(); }
				}
			}
			if (Date.now() - musicPicture.applied > 200) {
				musicPicture.applied = Date.now();
				musicPictureApply();
			}
			musicPictureWatch();
		});
	}
	catch (e) { musicPicture.queued = false; }
}
function musicPictureApply() {
	// Me and the remote both target the frame on screen, not the element clock.
	musicLocalDelayApply();
	musicAheadRetarget();
	musicRemoteDelayShow();
}

// The lead to give the remote, relative to the element's own clock: the measured
// pipeline less the picture's lag, so the sound lands with the frame on screen.
// It is negative when the picture is further behind than the pipeline, which
// simply puts the lead element earlier in the file (it can trail the element).
function musicStreamLead() {
	var ms = (musicStreamLatency && musicStreamLatency()) || 0;
	if (!(ms > 0)) { ms = (musicStream.codec == 'opus') ? 300 : 120; }
	var lead = (ms - (musicPicture.lag || 0) * 1000 - (music_sync_offset || 0)) / 1000;
	return Math.max(-8, Math.min(8, lead));
}

// The media position of the samples the tap is actually sending. With the
// ahead element carrying the remote, that is its clock, not the picture's; the
// receiver's answer is therefore the pipeline delay rather than an error.
function musicTapMedia() {
	if (musicStreamTap.source == 'ahead' && musicAhead.ready && tree && tree.sound) {
		// the content the delayed tap is carrying, not the lead element's clock
		return (tree.sound.currentTime || 0) + musicAhead.target;
	}
	return (tree && tree.sound) ? (tree.sound.currentTime || 0) : 0;
}

// The current outputs' measured delays. Holding one number meant a slow output
// that had been switched off kept the lead clamped after it was gone.
function musicStreamLatency() {
	var max = 0;
	var now = Date.now();
	var outs = musicStreamOutputs();
	for (var i = 0; i < outs.length; i++) {
		var k = outs[i];
		if (!musicStream.ready[k]) { continue; }
		// What the receiver measures beats what the ping estimated, because it
		// carries the buffer and any shortfall since the mark. But the ping is a
		// full round trip after the player started, so it is a floor: using only
		// the beacon let a small under-read put the room behind the screen.
		var m = musicStream.measured[k];
		var ping = musicStream.latencies[k] || 0;
		var ms = (m && (now - m.at) < 8000) ? m.ms : ping;
		if (ping > ms) { ms = ping; }
		if (ms > max) { max = ms; }
	}
	return max;
}

// The Me delay holds this machine's sound back to the presented picture: the
// frame lag less the graph's own output buffer, plus the manual trim. It
// applies with a remote output too now, because the graph is what took the
// sound away from the browser's sync in the first place.
function musicLocalDelaySeconds() {
	if (!tree || !tree.songs || !tree.songs[0] || tree.songs[0].type != 'video') { return 0; }
	if (!musicGraphCarriesLocal()) { return 0; }
	var delay = (musicPicture.lag || 0) - musicGraphLatency() + (music_local_delay || 0) / 1000;
	return Math.max(0, Math.min(8, delay));
}

// Whether the ahead element should be loaded. The video may still be paused
// while it loads; it is only played once the picture is moving.
function musicAheadWanted() {
	return !!(musicStream.active && musicStreamOutputs().length
		&& tree && tree.songs && tree.songs[0] && tree.songs[0].type == 'video'
		&& tree.sound);
}
function musicAheadRunning() {
	if (!musicAheadWanted() || !tree || !tree.sound) { return false; }
	return !musicStream.paused && !tree.sound.paused && !tree.sound.ended;
}

// The processing chain for the ahead element. It is the same shape as this
// machine's chain, so normalization, the equalizer, the limiter and the remote
// volume all still apply; only the source is different.
function musicAheadChain() {
	var ctx = musicVisual.ctx;
	if (!ctx) { return null; }
	if (musicAhead.chain) { return musicAhead.chain; }
	var c = {
		compressor: ctx.createDynamicsCompressor(),
		leveler: ctx.createGain(),
		makeup: ctx.createGain(),
		eqFilters: [],
		eqBass: ctx.createBiquadFilter(),
		limiter: ctx.createDynamicsCompressor(),
		out: ctx.createGain(),
		delay: ctx.createDelay(10.0),
		fade: ctx.createGain(),
		sink: ctx.createGain()
	};
	c.sink.gain.value = 0;
	c.out.gain.value = musicRemoteVolume();
	c.delay.delayTime.value = 0;
	c.fade.gain.value = 1;
	var prev = c.makeup;
	for (var i = 0; i < music_eq_freqs.length; i++) {
		var f = ctx.createBiquadFilter();
		f.type = 'peaking';
		f.frequency.value = music_eq_freqs[i];
		f.Q.value = 1.1;
		f.gain.value = 0;
		prev.connect(f);
		prev = f;
		c.eqFilters.push(f);
	}
	c.eqBass.type = 'lowshelf';
	c.eqBass.frequency.value = 90;
	c.eqBass.gain.value = 0;
	prev.connect(c.eqBass);
	c.eqBass.connect(c.limiter);
	c.compressor.connect(c.leveler);
	c.leveler.connect(c.makeup);
	c.limiter.connect(c.out);
	// The tap reads through a delay, not the element itself. The delay trims
	// the lead; the fade after it hides the jump when the delay is re-anchored,
	// so a big correction is a 30 ms dip instead of a click or a long, slow
	// pitch stretch. The zero-gain sink keeps the chain pulled even while no
	// tap is attached.
	c.out.connect(c.delay);
	c.delay.connect(c.fade);
	c.out.connect(c.sink);
	// keep the delayed branch rendering even with no tap attached, so its line
	// already holds the last `base` seconds when the tap switches to it
	c.fade.connect(c.sink);
	c.sink.connect(ctx.destination);
	musicAhead.chain = c;
	musicAheadApply();
	return c;
}
function musicAheadApply() {
	var c = musicAhead.chain;
	if (!c) { return; }
	musicNormalizeParams(c);
	musicEqualizerApply(c);
	musicBaselineApply(c);
	try { c.out.gain.value = musicRemoteVolume(); } catch (e) {}
}

// Which source feeds the remote tap (PCM) or the recorder (Opus). The ahead
// chain replaces this machine's remote gain only while it is actually ready.
function musicStreamTapSource(want) {
	var ahead = (want == 'ahead' && musicAhead.ready && musicAhead.chain);
	musicStreamTap.source = ahead ? 'ahead' : 'local';
	var node = musicStreamTap.node;
	if (!node) { return; }
	try { if (musicVisual.remoteGain) { musicVisual.remoteGain.disconnect(node); } } catch (e) {}
	try { if (musicVisual.limiter) { musicVisual.limiter.disconnect(node); } } catch (e) {}
	try { if (musicAhead.chain) { musicAhead.chain.out.disconnect(node); } } catch (e) {}
	try { if (musicAhead.chain) { musicAhead.chain.delay.disconnect(node); } } catch (e) {}
	try { if (musicAhead.chain) { musicAhead.chain.fade.disconnect(node); } } catch (e) {}
	if (ahead) { musicAhead.chain.fade.connect(node); return; }
	if (musicVisual.remoteGain) { musicVisual.remoteGain.connect(node); }
	else if (musicVisual.limiter) { musicVisual.limiter.connect(node); }
}
function musicOpusSource() {
	musicOpus.source = (musicAhead.ready && musicAhead.chain) ? 'ahead' : 'local';
	var dest = musicOpus.dest;
	if (!dest) { return; }
	try { if (musicVisual.remoteGain) { musicVisual.remoteGain.disconnect(dest); } } catch (e) {}
	try { if (musicVisual.limiter) { musicVisual.limiter.disconnect(dest); } } catch (e) {}
	try { if (musicAhead.chain) { musicAhead.chain.out.disconnect(dest); } } catch (e) {}
	try { if (musicAhead.chain) { musicAhead.chain.delay.disconnect(dest); } } catch (e) {}
	try { if (musicAhead.chain) { musicAhead.chain.fade.disconnect(dest); } } catch (e) {}
	if (musicOpus.source == 'ahead') { musicAhead.chain.fade.connect(dest); return; }
	if (musicVisual.remoteGain) { musicVisual.remoteGain.connect(dest); }
	else if (musicVisual.limiter) { musicVisual.limiter.connect(dest); }
}

// Resolve anything waiting for the ahead element. A source that never answers
// must not leave a fresh stream waiting forever.
function musicAheadWait(cb, ms) {
	if (musicAhead.ready) { cb(true); return; }
	if (musicAhead.failed) { cb(false); return; }
	musicAhead.waiters.push(cb);
	clearTimeout(musicAhead.waitTimer);
	var ahead_win = musicWindowCurrent;
	musicAhead.waitTimer = setTimeout(function() {
		if (ahead_win) { musicWindowBind(ahead_win); }
		musicAheadSettle(false);
	}, ms || 4000);
	if (!musicAhead.starting && !musicAhead.ready) { musicAheadStart(); }
}
function musicAheadSettle(ok) {
	clearTimeout(musicAhead.waitTimer);
	musicAhead.waitTimer = 0;
	var list = musicAhead.waiters;
	musicAhead.waiters = [];
	for (var i = 0; i < list.length; i++) { try { list[i](ok); } catch (e) {} }
}

function musicAheadStop() {
	var was_ahead = (musicStreamTap.source == 'ahead');
	musicAhead.gen++;
	musicAhead.ready = false;
	musicAhead.starting = false;
	musicAhead.hold = false;
	musicAhead.src = '';
	musicAhead.snap = false;
	clearInterval(musicAhead.timer);
	musicAhead.timer = 0;
	clearTimeout(musicAhead.fadeTimer);
	musicAhead.fadeTimer = 0;
	musicAhead.fading = false;
	if (musicAhead.chain && musicAhead.chain.fade) {
		try {
			musicAhead.chain.fade.gain.cancelScheduledValues(musicAhead.chain.fade.context.currentTime);
			musicAhead.chain.fade.gain.value = 1;
		}
		catch (e) {}
	}
	if (musicAhead.el) {
		try { musicAhead.el.pause(); } catch (e) {}
		try { musicAhead.el.removeAttribute('src'); musicAhead.el.load(); } catch (e) {}
	}
	musicAheadSettle(false);
	musicAhead.mode = '';
	musicStreamTapSource('local');
	musicOpusSource();
	// Losing the lead while a stream is live leaves the receiver holding audio
	// from the lead position. PCM can drop it; Opus needs a fresh WebM header,
	// which only a whole-stream restart gives it.
	if (was_ahead && musicStream.active && musicStream.ws && musicStream.ws.readyState == 1) {
		if (musicStream.codec == 'opus') { musicAheadRestart(); }
		else {
			musicStreamTapActive(true, true);
			musicStreamSendJson({ type: 'control', action: 'flush' });
		}
	}
}
function musicAheadForget() {
	clearTimeout(musicAhead.retryTimer);
	musicAhead.retryTimer = 0;
	musicAheadStop();
	if (musicAhead.source) { try { musicAhead.source.disconnect(); } catch (e) {} }
	if (musicAhead.chain) {
		try { musicAhead.chain.out.disconnect(); } catch (e) {}
		try { musicAhead.chain.delay.disconnect(); } catch (e) {}
		try { musicAhead.chain.fade.disconnect(); } catch (e) {}
		try { musicAhead.chain.sink.disconnect(); } catch (e) {}
	}
	if (musicAhead.el && musicAhead.el.parentNode) { musicAhead.el.parentNode.removeChild(musicAhead.el); }
	musicAhead.el = null;
	musicAhead.source = null;
	musicAhead.chain = null;
}

// Keep the remote tap on the player's position plus the lead, without clicking.
// The lead element plays at real time; a delay after its chain does the trim.
// The element is parked `base` seconds ahead of the wanted content, so normal
// drift moves the delay by a few milliseconds and is ramped (a small pitch
// glide), while the stream itself never stops. A seek is used only to re-anchor
// after a real jump (start, track, main seek), or if the element falls so far
// behind that a delay cannot reach it.
function musicAheadLead(hard) {
	var el = musicAhead.el, main = tree && tree.sound;
	if (!el || !main || !musicAhead.ready) { return; }
	var chain = musicAhead.chain;
	if (!chain || !chain.delay) { return; }
	if (el.ended) { try { el.playbackRate = 1; } catch (e) {} return; }
	try { if (el.playbackRate != 1) { el.playbackRate = 1; } } catch (e) {}
	musicAhead.rate = 1;
	var want = (main.currentTime || 0) + musicAhead.target;
	var dur = main.duration || 0;
	if (dur > 0) { want = Math.min(want, Math.max(0, dur - 0.05)); }
	want = Math.max(0, want);
	var base = musicAhead.base;
	var err = want - (el.currentTime || 0);
	var d = hard ? base : -err;          // the delay that puts the tap at `want`
	var seek = hard || d < -0.05 || d > musicAhead.maxDelay;
	if (seek) {
		var now = Date.now();
		if (!hard && el.seeking) { return; }
		if (!hard && now - (musicAhead.seekAt || 0) < 2000) { return; }
		musicAhead.seekAt = now;
		musicAhead.seekCount++;
		clearTimeout(musicAhead.fadeTimer);
		musicAhead.fadeTimer = 0;
		musicAhead.fading = false;
		try { chain.fade.gain.cancelScheduledValues(chain.fade.context.currentTime); chain.fade.gain.value = 1; } catch (e) {}
		try { el.currentTime = want + base; } catch (e) {}
		musicAhead.snap = true;
		err = -base;
		d = base;
		// while the seek runs the old position is still what comes out, so park
		// the delay where the new position will want it; the next tick snaps
		try { chain.delay.delayTime.value = d; } catch (e) {}
		musicAhead.err = err + d;
		return;
	}
	if (el.seeking) { return; }
	if (d < 0) { d = 0; }
	if (d > musicAhead.maxDelay) { d = musicAhead.maxDelay; }
	// what the tap still leads or trails after the delay trims it
	musicAhead.err = err + d;
	var cur = 0;
	try { cur = chain.delay.delayTime.value || 0; } catch (e) {}
	if (musicAhead.snap) {
		// the seek that set this is done; the jump it left is handled below
		// (faded if it is large, glided if it is small)
		musicAhead.snap = false;
	}
	if (musicAhead.fading) { musicAhead.fadeTo = d; return; }
	var jump = d - cur;
	if (Math.abs(jump) < 0.03) { return; }
	if (Math.abs(jump) > 0.05) {
		// A large trim is not a pitch bend. Fade the tap, put the delay where
		// it belongs, and bring it back: about 30 ms of dip instead of a click
		// or a long patch of slightly slow audio while a 2 % glide catches up.
		musicAhead.fadeTo = d;
		musicAhead.fading = true;
		clearTimeout(musicAhead.fadeTimer);
		musicAhead.fadeTimer = setTimeout(function() {
			musicAhead.fadeTimer = 0;
			try { chain.delay.delayTime.value = musicAhead.fadeTo; } catch (e) {}
			try {
				var c2 = chain.fade.context.currentTime;
				chain.fade.gain.cancelScheduledValues(c2);
				chain.fade.gain.setValueAtTime(chain.fade.gain.value, c2);
				chain.fade.gain.linearRampToValueAtTime(1, c2 + 0.025);
			}
			catch (e) { try { chain.fade.gain.value = 1; } catch (e2) {} }
			setTimeout(function() { musicAhead.fading = false; }, 40);
		}, 25);
		try {
			var c1 = chain.fade.context.currentTime;
			chain.fade.gain.cancelScheduledValues(c1);
			chain.fade.gain.setValueAtTime(chain.fade.gain.value, c1);
			chain.fade.gain.linearRampToValueAtTime(0, c1 + 0.015);
		}
		catch (e) {}
		return;
	}
	// The remaining changes are drift, a few tens of milliseconds: a slow
	// glide of at most half a percent, which keeps the pitch steady.
	var tau = Math.abs(jump) / 0.005;
	if (!(tau > 0.4)) { tau = 0.4; }
	if (tau > 6) { tau = 6; }
	try { chain.delay.delayTime.setTargetAtTime(d, chain.delay.context.currentTime, tau); }
	catch (e) { try { chain.delay.delayTime.value = d; } catch (e2) {} }
}

// Follow a new lead. The delay absorbs the change; musicAheadLead only seeks
// when the requested position is out of the delay's reach.
function musicAheadRetune(lead) {
	musicAhead.target = lead;
	musicAheadLead(false);
}

// Resolve a possibly-relative media URL the way the element will; comparing an
// element's .src with the raw string fails as soon as the raw string is relative.
function musicAbsoluteUrl(u) {
	try { return new URL(u, location.href).href; } catch (e) { return u; }
}

// The source the ahead element should be reading. The element's src property is
// already absolute and is set synchronously when a new track is chosen, whereas
// currentSrc may still name the old resource for a moment.
function musicAheadSource() {
	var main = tree && tree.sound;
	if (!main) { return ''; }
	return musicAbsoluteUrl(main.src || main.currentSrc || '');
}

// A new track means a new file for the lead. Stop the old element before it
// keeps feeding the tap with the previous track's sound.
function musicAheadSourceChanged() {
	var src = musicAheadSource();
	if (!src || !musicAhead.src || src === musicAhead.src) { return false; }
	musicAheadStop();
	musicAheadStart();
	return true;
}

function musicAheadStart() {
	if (musicAhead.failed) { return; }
	if (!musicAheadWanted()) {
		if (musicAhead.ready || musicAhead.starting) { musicAheadStop(); }
		return;
	}
	musicAhead.hold = !musicAheadRunning() || !!musicVideoStats.waitAt;
	var src = musicAheadSource();
	if (!src) { return; }
	var lead = musicStreamLead();
	if (musicAhead.el && musicAhead.src == src && musicAhead.ready) {
		musicAheadRetune(lead);
		return;
	}
	// a load for the same track is already in flight; a load for a different
	// track must be abandoned, not waited for
	if (musicAhead.starting && musicAhead.src == src) { return; }
	var ctx = musicVisual.ctx;
	if (!ctx) { return; }
	var chain = musicAheadChain();
	if (!chain) { return; }
	var el = musicAhead.el;
	if (!el) {
		el = musicAhead.el = document.createElement('audio');
		el.preload = 'auto';
		el.autoplay = false;
		// a trim of a few percent must not change the pitch
		try { el.preservesPitch = true; el.mozPreservesPitch = true; el.webkitPreservesPitch = true; } catch (e) {}
		el.setAttribute('aria-hidden', 'true');
		el.style.cssText = 'position:fixed;left:-4px;top:-4px;width:2px;height:2px;opacity:0.01;pointer-events:none;z-index:-1;';
		document.body.appendChild(el);
		try { musicAhead.source = ctx.createMediaElementSource(el); }
		catch (e) { musicAhead.failed = true; musicAheadForget(); musicAheadSettle(false); return; }
		try { musicAhead.source.connect(chain.compressor); }
		catch (e) { musicAhead.failed = true; musicAheadForget(); musicAheadSettle(false); return; }
	}
	var gen = ++musicAhead.gen;
	var changed = (musicAhead.src != src);
	musicAhead.starting = true;
	musicAhead.ready = false;
	musicAhead.failed = false;
	musicAhead.src = src;
	musicAhead.target = lead;
	musicAhead.mode = '';
	if (changed) { try { el.pause(); } catch (e) {} }
	// A whole-file Range response (Music.pl forces one for ahead=1) is fixed and
	// seekable, so the lead reads the file itself. It used to fetch the whole
	// file into a Blob first; on a busy disk that took long enough to miss the
	// start, and a load cut short (a suspended page, a stall) failed for the
	// rest of the track - which left the room on the live tap, a picture-lag
	// ahead of the screen.
	var url = src + (src.indexOf('?') >= 0 ? '&' : '?') + 'ahead=1';
	var attach = function(mediaUrl, mode) {
		if (gen !== musicAhead.gen) { return; }
		var abs = musicAbsoluteUrl(mediaUrl);
		var done = false;
		musicAhead.mode = mode;
		var ready = function() {
			if (done || gen !== musicAhead.gen || el.src !== abs) { return; }
			done = true;
			musicAhead.starting = false;
			musicAhead.ready = true;
			musicAhead.target = musicStreamLead();
			musicAheadLead(true);
			// a fresh stream waiting on this gets the tap switched before it opens
			musicAheadSettle(true);
			// a lead that became ready mid-stream has no waiter; switch the live tap
			if (musicStream.ws && musicStream.ws.readyState == 1 && musicStreamTap.source != 'ahead') {
				if (musicStream.codec == 'opus') { musicAheadRestart(); return; }
				musicStreamTapSource('ahead');
				musicStreamTapActive(true, true);
				musicStreamSendJson({ type: 'control', action: 'flush' });
			}
			if (!musicAheadRunning() || musicAhead.hold) { return; }
			var p = null;
			try { p = el.play(); } catch (e) {}
			if (p && p.catch) { p.catch(function() { if (gen === musicAhead.gen) { musicAheadFailed(); } }); }
		};
		el.onerror = function() { if (gen === musicAhead.gen && el.src === abs) { musicAheadFailed(); } };
		el.onloadedmetadata = ready;
		el.oncanplay = ready;
		var ahead_win = musicWindowCurrent;
		setTimeout(function() { if (ahead_win) { musicWindowBind(ahead_win); } if (gen === musicAhead.gen && !musicAhead.ready) { musicAheadFailed(); } }, 8000);
		el.src = mediaUrl;
	};
	attach(url, 'stream');
	clearInterval(musicAhead.timer);
	var ahead_tick_win = musicWindowCurrent;
	musicAhead.timer = setInterval(function () {
		if (ahead_tick_win) { musicWindowBind(ahead_tick_win); }
		musicAheadTick();
	}, 250);
}

function musicAheadTick() {
	if (!musicAheadWanted() || !musicAhead.ready || !musicAhead.el) { return; }
	if (musicAheadSourceChanged()) { return; }
	if (musicAhead.hold) {
		// A waiting event pauses the lead while the picture is stalled. If the
		// picture's clock has moved since then, the stall is over even if its
		// playing/canplay event was missed; do not stay paused for the rest of
		// the track.
		musicStallClear();
		if (musicVideoStats.waitAt) { return; }
		musicAhead.hold = false;
	}
	if (!musicAheadRunning()) { return; }
	if (musicAhead.el.ended) { return; }
	if (musicAhead.el.paused) {
		musicAheadLead(true);
		var p = null;
		try { p = musicAhead.el.play(); } catch (e) {}
		if (p && p.catch) { p.catch(function() { musicAheadFailed(); }); }
	}
	musicAheadLead(false);
}
function musicAheadRestart() {
	clearTimeout(musicAhead.retryTimer);
	var ahead_retry_win = musicWindowCurrent;
	musicAhead.retryTimer = setTimeout(function() {
		if (ahead_retry_win) { musicWindowBind(ahead_retry_win); }
		musicAhead.retryTimer = 0;
		if (musicStream.active) { musicStreamRestart(); }
	}, 0);
}
function musicAheadFailed() {
	musicAhead.failed = true;
	musicAhead.failedAt = Date.now();
	musicAheadStop();
	musicAheadSettle(false);
	if (!musicStream.active) { return; }
	// The tap falls back to the live picture. On an engine that keeps the main
	// element native there is no live tap yet, so capture it now: a room that is
	// a little out of step is better than one that is silent until the retry.
	if (musicNativeVideoWanted() && !(musicVisual && musicVisual.source)) {
		musicNativeVideo.capture = true;
		try { musicAudioGraph(); } catch (e) {}
		musicNativeVideo.capture = false;
	}
	// The tap falls back to the live picture, which is a whole picture-lag
	// ahead of the room; the retarget below retries the lead after a rest.
	if (musicStream.codec == 'opus') { musicAheadRestart(); return; }
	musicStreamTapActive(true, true);
	musicStreamSendJson({ type: 'control', action: 'flush' });
}
function musicAheadRetarget() {
	if (!musicStream.active) { if (musicAhead.ready) { musicAheadStop(); } return; }
	if (!musicAheadWanted()) { if (musicAhead.ready) { musicAheadStop(); } return; }
	if (!tree || !tree.songs || !tree.songs[0] || tree.songs[0].type != 'video') {
		if (musicAhead.ready) { musicAheadStop(); }
		return;
	}
	if (musicAhead.failed) {
		// A failed load is often transient - a suspended page, a busy disk. Try
		// again after a rest, or the room stays on the live tap for the rest of
		// the track, which is a whole picture-lag ahead of the screen.
		if (Date.now() - (musicAhead.failedAt || 0) > 30000) {
			musicAhead.failed = false;
			musicAhead.failedAt = 0;
			musicAheadStart();
		}
		return;
	}
	if (musicAheadSourceChanged()) { return; }
	if (musicStream.paused || (tree.sound && tree.sound.paused)) {
		musicAheadPause();
		return;
	}
	if (musicAhead.hold) { return; }
	var lead = musicStreamLead();
	if (!musicAhead.ready) {
		// a trim or a new measurement may land while the element is loading;
		// the ready handler reads this target, so keep it current
		musicAhead.target = lead;
		if (!musicAhead.starting) { musicAheadStart(); }
		return;
	}
	musicAheadRetune(lead);
}
function musicAheadPause() {
	musicAhead.hold = true;
	if (musicAhead.el) { try { musicAhead.el.pause(); } catch (e) {} }
}
function musicAheadResume() {
	musicAhead.hold = false;
	if (!musicAheadRunning()) { return; }
	if (musicAheadSourceChanged()) { return; }
	if (musicAhead.ready) {
		// The receiver starts a fresh player on a resume, so the lead it can use
		// is the freshly measured one, not the one from before the pause. The
		// delay absorbs the change; a seek here would click on every resume.
		musicAhead.target = musicStreamLead();
		musicAheadLead(false);
		var p = null;
		try { p = musicAhead.el.play(); } catch (e) {}
		if (p && p.catch) { p.catch(function() {}); }
		// the picture is running again; re-anchor the receiver's measurement
		musicStreamMark();
		return;
	}
	musicAheadStart();
}
function musicAheadSeek() {
	if (!musicAhead.ready) { return; }
	musicAheadLead(true);
}

// ---- the equalizer ----------------------------------------------------------
// Ten peaking bands across the audible range plus a low shelf for the bass
// boost. The filters sit in the shared graph after the leveller and before the
// limiter, so the local sound and the remote stream hear the same curve. The
// state is one `music` setting, so it follows the machine like normalization
// and survives a reload. Flat means no graph is built for it on its own.
var music_eq_freqs = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000];
var music_eq_presets = {
	flat:      [0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
	rock:      [6, 4, 2, -1, -2, -1, 1, 3, 4, 5],
	pop:       [-1, 1, 3, 4, 2, -1, -1, 1, 2, 2],
	jazz:      [4, 3, 1, 2, -1, -1, 0, 1, 2, 3],
	classical: [4, 3, 2, 1, 0, -1, -1, 0, 1, 2],
	vocal:     [-3, -2, 0, 2, 4, 4, 3, 1, 0, -2],
	bass:      [8, 7, 5, 3, 0, 0, 0, 0, 0, 0]
};
var music_equalizer = { bands: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0], bass: 0, preset: 'flat' };
var music_eq_save_timer = 0;
var music_eq_drag = null;
var music_audio_loading = null;
var music_sync_offset = 0;
// The Sync offset slider's range, mirrored in templates/apps/music/audio.html.ep.
// The trim has to cover a remote whose own output buffer is not reported, which
// can be several seconds; a wider trim is why the lead is not capped at 1 s.
var music_sync_offset_min = -5000;
var music_sync_offset_max = 5000;
var music_local_delay = 0;
var music_local_delay_save_timer = 0;
var music_sync_save_timer = 0;
// Seconds one track overlaps the next. 0 is a gapless join: a short overlap
// still runs so the next element's own start cannot leave a silence.
var music_crossfade = 0;
var music_crossfade_save_timer = 0;
var music_crossfade_max = 12;
// Opt-in episode handoff: prepare the next episode during the current one.
var music_gapless_episodes = 0;

function musicEqualizerClampBand(v) {
	v = parseFloat(v);
	if (isNaN(v)) { return 0; }
	v = Math.round(v * 2) / 2;
	return Math.max(-12, Math.min(12, v));
}
function musicEqualizerClampBass(v) {
	v = parseFloat(v);
	if (isNaN(v)) { return 0; }
	return Math.max(0, Math.min(12, Math.round(v * 2) / 2));
}
function musicEqualizerLoad() {
	var el = (typeof musicScopedEl == 'function' ? musicScopedEl('music_equalizer_data') : document.getElementById('music_equalizer_data'));
	if (!el) { return; }
	var bands = (el.getAttribute('bands') || '').split(',');
	for (var i = 0; i < music_eq_freqs.length; i++) {
		music_equalizer.bands[i] = musicEqualizerClampBand(bands[i]);
	}
	music_equalizer.bass = musicEqualizerClampBass(el.getAttribute('bass'));
	music_equalizer.preset = el.getAttribute('preset') || 'flat';
	musicEqualizerPaint();
}
function musicEqualizerDirty() {
	if (music_equalizer.bass > 0) { return true; }
	for (var i = 0; i < music_equalizer.bands.length; i++) {
		if (Math.abs(music_equalizer.bands[i]) > 0.001) { return true; }
	}
	return false;
}
function musicEqualizerSave() {
	clearTimeout(music_eq_save_timer);
	music_eq_save_timer = setTimeout(function() {
		musicSettingSave({
			app: 'music',
			setting: 'equalizer',
			value: JSON.stringify({ bands: music_equalizer.bands, bass: music_equalizer.bass, preset: music_equalizer.preset })
		});
	}, 250);
}
function musicEqualizerApply(chain) {
	// While this window controls another machine the visible curve is that
	// machine's; touching this machine's graph with it would re-tune the local
	// playback the person was told would carry on. The snapshot is applied on
	// the way out, when the target is already gone.
	if (musicRemoteTarget()) {
		if (!chain) { musicEqualizerPaint(); }
		return;
	}
	var g = chain || musicVisual;
	var ctx = musicVisual && musicVisual.ctx;
	var now = ctx ? ctx.currentTime : 0;
	if (g && g.eqFilters) {
		for (var i = 0; i < g.eqFilters.length && i < music_equalizer.bands.length; i++) {
			try { g.eqFilters[i].gain.setTargetAtTime(music_equalizer.bands[i], now, 0.02); }
			catch (e) { try { g.eqFilters[i].gain.value = music_equalizer.bands[i]; } catch (e2) {} }
		}
	}
	if (g && g.eqBass) {
		try { g.eqBass.gain.setTargetAtTime(music_equalizer.bass, now, 0.02); }
		catch (e) { try { g.eqBass.gain.value = music_equalizer.bass; } catch (e2) {} }
	}
	// a boosted band should be peak-guarded even when normalization is off
	if (g && g.limiter) { musicNormalizeParams(chain); }
	if (!chain) {
		musicEqualizerPaint();
	}
}
// Paint every band from its dB value: the knob sits at the value, the fill runs
// from the centre line to it. The value is also the slider's ARIA state.
function musicEqualizerPaint() {
	musicPick('#music_eq_presets .music_eq_preset').each(function() {
		$(this).attr('state', $(this).attr('data-preset') == music_equalizer.preset ? 'on' : 'off');
	});
	musicPick('#music_eq_bands .music_eq_band').each(function() {
		var band = parseInt($(this).attr('data-band'), 10);
		var v = music_equalizer.bands[band] || 0;
		var p = (v + 12) / 24;
		var fill = $(this).find('.music_eq_fill');
		if (v >= 0) {
			fill.css({ bottom: '50%', height: ((p - 0.5) * 100).toFixed(2) + '%' });
		}
		else {
			fill.css({ bottom: (p * 100).toFixed(2) + '%', height: ((0.5 - p) * 100).toFixed(2) + '%' });
		}
		$(this).find('.music_eq_knob').css({ top: ((1 - p) * 100).toFixed(2) + '%' });
		$(this).find('.music_eq_value').text((v > 0 ? '+' : '') + v);
		$(this).attr('aria-valuenow', v);
	});
	musicPick('#music_eq_bass').val(music_equalizer.bass);
	musicPick('#music_eq_bass_value').text(music_equalizer.bass + ' dB');
}
function musicEqualizerChanged(preset) {
	music_equalizer.preset = preset || 'custom';
	if (musicRemoteTarget()) {
		// The curve belongs to the controlled machine now. This machine's own
		// player is left exactly as it was; the snapshot is restored on the way out.
		musicEqualizerPaint();
		musicEqualizerSave();
		return;
	}
	// A non-flat curve needs the shared graph; flat leaves it alone (and does not
	// build one just to multiply the sound by nothing).
	if (musicEqualizerDirty() && musicGraphWanted() && !(musicVisual && musicVisual.limiter)) {
		try { musicAudioGraph(); } catch (e) {}
	}
	musicEqualizerApply();
	musicAheadApply();
	// A video run left native must join the graph now, or the curve would be
	// applied to the parked element instead of the sound that plays.
	if (typeof musicVideoGraphAttach == 'function') { try { musicVideoGraphAttach(); } catch (e) {} }
	try { musicVideoMseAudioFx(); } catch (e) {}
	musicEqualizerSave();
}
function musicEqualizerBand(band, value) {
	band = parseInt(band, 10);
	if (isNaN(band) || band < 0 || band >= music_eq_freqs.length) { return; }
	music_equalizer.bands[band] = musicEqualizerClampBand(value);
	musicEqualizerChanged();
}
function musicEqualizerBandFromEvent(e, track) {
	if (!track || !track.length) { return 0; }
	var r = track[0].getBoundingClientRect();
	if (!r.height) { return 0; }
	var y = (e.clientY - r.top) / r.height;
	y = Math.max(0, Math.min(1, y));
	return (0.5 - y) * 24;
}

// A band takes a drag up/down, a wheel notch, an arrow key or a double click
// (back to 0). The whole band is the target, not only the thin track.
$(document).on('pointerdown', '.music_eq_band', function(e) {
	music_eq_drag = $(this).attr('data-band');
	try { this.focus(); } catch (err) {}
	musicEqualizerBand(music_eq_drag, musicEqualizerBandFromEvent(e, $(this).find('.music_eq_track')));
	e.preventDefault();
});
$(document).on('pointermove', function(e) {
	if (music_eq_drag === null) { return; }
	var t = musicPick('.music_eq_band[data-band="' + music_eq_drag + '"] .music_eq_track');
	musicEqualizerBand(music_eq_drag, musicEqualizerBandFromEvent(e, t));
});
$(document).on('pointerup pointercancel', function() { music_eq_drag = null; });
$(document).on('wheel', '.music_eq_band', function(e) {
	var ev = e.originalEvent || e;
	var d = ev.deltaY || 0;
	if (!d) { return; }
	e.preventDefault();
	e.stopPropagation();
	var band = parseInt($(this).attr('data-band'), 10);
	musicEqualizerBand(band, (music_equalizer.bands[band] || 0) + (d < 0 ? 1 : -1));
});
$(document).on('dblclick', '.music_eq_band', function() {
	musicEqualizerBand($(this).attr('data-band'), 0);
});
$(document).on('keydown', '.music_eq_band', function(e) {
	var band = parseInt($(this).attr('data-band'), 10);
	var v = music_equalizer.bands[band] || 0;
	if (e.key == 'ArrowUp' || e.key == 'ArrowRight') { v += 1; }
	else if (e.key == 'ArrowDown' || e.key == 'ArrowLeft') { v -= 1; }
	else if (e.key == 'Home') { v = 0; }
	else { return; }
	e.preventDefault();
	musicEqualizerBand(band, v);
});
$(document).on('click', '.music_eq_preset', function() {
	var name = $(this).attr('data-preset');
	var preset = music_eq_presets[name];
	if (!preset) { return; }
	music_equalizer.bands = preset.slice();
	if (name == 'flat') { music_equalizer.bass = 0; }
	musicEqualizerChanged(name);
});
$(document).on('input', '#music_eq_bass', function() {
	music_equalizer.bass = musicEqualizerClampBass(this.value);
	musicEqualizerChanged();
});

// The configuration and Audio drawers float over the whole screen and are
// dragged by the bar across their top, the way the Guide's associate is dragged
// by its header. The bar's own controls are left alone, a few pixels of travel
// are needed before a drag begins, and a sheet that has been moved keeps its
// spot in the same window_places store the Guide uses, so it comes back after a
// restart. A sheet never moved opens against the Music window's top-right.
function musicConfigKey(panel) {
	var id = panel.attr('id');
	return 'music:' + (id == 'music_audio_panel' ? 'audio' : (id == 'music_remote_panel' ? 'remote' : 'configuration'));
}
// A sheet never moved opens against the Music window's top-right. When the
// other sheet is already open, put this one beside it rather than over it, so
// both can be read at once; if the screen has no room for two, stagger it a
// little so both bars stay in reach.
function musicConfigPlace(panel) {
	if (!panel.length) { return; }
	var key = musicConfigKey(panel);
	if (typeof jawnosPanelPosRestore == 'function' && jawnosPanelPosRestore(key, panel)) { return; }
	var win = panel.closest('.wind');
	var vw = $(window).width(), vh = $(window).height();
	var w = panel.outerWidth() || 360, h = panel.outerHeight();
	var left = vw - w - 16;
	var top = 90;
	if (win.length) {
		var r = win[0].getBoundingClientRect();
		left = r.right - w - 16;
		top = r.top + 90;
	}
	var other = musicPick('#music_configuration, #music_audio_panel, #music_remote_panel').not(panel).filter(':visible').first();
	if (other.length) {
		var o = other[0].getBoundingClientRect();
		var gap = 12;
		var clear = (left + w + gap <= o.left || left >= o.right + gap || top + h + gap <= o.top || top >= o.bottom + gap);
		if (!clear) {
			// beside it: to its left first, then its right
			var spots = [o.left - w - gap, o.right + gap];
			var beside = null;
			for (var i = 0; i < spots.length; i++) {
				if (spots[i] >= 0 && spots[i] + w <= vw) { beside = spots[i]; break; }
			}
			if (beside !== null) {
				left = beside;
				top = Math.max(0, Math.min(top, vh - h));
			}
			else {
				// no room for both across the screen: stagger, keeping both bars clear
				left = Math.max(0, Math.min(o.left + 42, vw - w));
				top = Math.max(0, Math.min(o.top + 52, vh - h));
			}
		}
	}
	panel.css({
		left: Math.max(0, Math.min(left, vw - w)) + 'px',
		top: Math.max(0, Math.min(top, vh - h)) + 'px',
		right: 'auto',
		bottom: 'auto'
	});
}
function musicConfigFront(panel) {
	musicPick('#music_configuration, #music_audio_panel, #music_remote_panel').not(panel).css('z-index', 900000);
	panel.css('z-index', 900001);
}
// The window paints its own title bar above its contents, so a sheet left in
// the content slides under it. Move the sheet onto the window's frame: it is
// still the window's child (removed and minimised with it) but sits above the
// bar and is free to cross the whole screen.
//
// In fullscreen the window is not the top layer: only the fullscreen element
// and its descendants are, so a sheet parked on the window would vanish
// behind the picture. Inside #music (the element the player fullscreens) the
// sheet is a child of the fullscreen element and its z-index carries it above
// #video.
function musicConfigFloat(panel) {
	var win = panel.closest('.wind');
	if (!win.length) { return; }
	panel.attr('music_window', win.attr('id'));
	var fs = document.fullscreenElement || document.webkitFullscreenElement;
	var music = (typeof musicScopedEl == 'function' ? musicScopedEl('music') : document.getElementById('music'));
	var in_music_fs = !!(fs && music && (fs === music || (fs.contains && fs.contains(music))));
	var host = in_music_fs ? $(music) : win;
	if (panel.parent()[0] !== host[0]) { host.append(panel); }
	// above the title bar (top_level_now + 2) and below the window's frame ring
	panel.css('z-index', 900000);
	if (!in_music_fs && typeof topLevelNow === 'function') { topLevelNow(win); }
}
function musicConfigShow(panel) {
	if (!panel.length || panel.is(':visible')) { return; }
	musicConfigFloat(panel);
	musicConfigFront(panel);
	// measure behind visibility, not display: none - a hidden element has no box
	panel.css({ visibility: 'hidden', display: 'flex' });
	musicConfigPlace(panel);
	panel.css('visibility', '');
}
// The two drawers are moved onto the window's frame (musicConfigFloat marks
// them) and the template carries a hidden shell for each inside
// .window_contents. A fresh render of the window replaces .window_contents and
// brings another shell wearing the same id, while the open sheet survives on
// the frame - so $('#id') (first in document order) is from then on the hidden
// shell, and pressing X hid the wrong sheet while the open one could not be
// closed. The marked sheet is the live one: the one on screen, with its place
// and its contents. Readers ask for it; the fresh shell stays where it is so a
// cached window still carries a drawer to replay.
function musicConfigSheet(id) {
	var sheets = musicPick('#' + id);
	var marked = sheets.filter('[music_window]');
	return marked.length ? marked.first() : sheets.first();
}
// whichever sheet is touched comes to the front of the pair
$(document).on('mousedown touchstart', '.music_cfg_drawer', function () {
	musicConfigFront($(this));
});
function musicConfigDraggable() {
	musicPick('#music_configuration, #music_audio_panel, #music_remote_panel').filter(':not([cfg_drag_armed])').each(function () {
		var panel = $(this);
		panel.attr('cfg_drag_armed', '1');
		panel.draggable({
			handle: '.music_cfg_bar',
			// a tap on the bar must not move the sheet
			distance: 8,
			cancel: 'button, input, select, textarea, label, a',
			start: function () {
				// the sheet rides above every other window while it is being moved
				var win = $(this).closest('.wind');
				if (win.length && typeof topLevelNow == 'function') { topLevelNow(win); }
				musicConfigFront($(this));
			},
			drag: function (e, ui) {
				// keep the whole sheet on the screen, wherever it is dragged
				var w = $(this).outerWidth(), h = $(this).outerHeight();
				ui.position.left = Math.max(0, Math.min(ui.position.left, $(window).width() - w));
				ui.position.top = Math.max(0, Math.min(ui.position.top, $(window).height() - h));
			},
			stop: function () {
				if (typeof jawnosPanelPosSave == 'function') { jawnosPanelPosSave(musicConfigKey($(this)), $(this)); }
			}
		});
	});
}

// Is the window wearing the phone's own draw? The template says so on #music
// (see apps/music/music.html.ep): the shelves are one-line strips and the list
// runs from under them to the player, all of it inline. The desktop's geometry
// must not be laid over that, so the saved shelf sizes and the shelf drag
// handles stand down - and because the mark is the markup's, the two can never
// disagree about which draw is showing.
function musicPhoneLayout() {
	return musicPick('#music').attr('phone_layout') == 'yes';
}
// The shelves and the track list share the library's height: the window less
// the 100px interface above them and the 110px player below. The tracks keep
// 71.28% of that and the shelves the other 28.72%, so the split is measured on
// the window rather than left as the old 125px default. A band the person
// dragged is their own; musicShelfAuto stands down for it. A save from before
// the share carries no marker, so the old shipped 125 is read as the default
// rather than as a chosen size.
var MUSIC_TRACK_SHARE = 0.7128;
var musicShelfAuto = true;
var musicShelfWatcher;
var musicShelfWatchTimer;
// The artist/tracks height itself: the window's own height less the two fixed
// bands the shelves and list sit between.
function musicShelfLibraryHeight() {
	var wind = musicPick('#music').closest('.wind');
	var h = wind.length ? wind.height() : musicPick('#music').height();
	return Math.max(0, (parseFloat(h) || 0) - 210);
}
// The shelves' share of that height, to two decimals so the ratio holds rather
// than being rounded into 1% of drift on a small window. The old shipped band is
// the floor: a window too short to give the tracks their 71.28% keeps its
// shelves where they were instead of making the list even smaller.
function musicShelfAutoBand() {
	var share = Math.round(musicShelfLibraryHeight() * (1 - MUSIC_TRACK_SHARE) * 100) / 100;
	return Math.max(125, share);
}
function musicShelfPlace(band) {
	musicPick('#music_artists, #music_albums').height(band);
	musicPick('#music').css('--music-shelf-height', band + 'px');
	// the list's foot is fixed at 110px, so its top decides its height
	musicPick('#music_files').css({ 'top': (band + 100) + 'px', 'height': 'auto' });
}
function musicShelfAutoPlace() {
	if (!musicShelfAuto || musicPhoneLayout() || !musicPick('#music').length) { return; }
	// a window not laid out yet has no height to take a share of
	if (!(musicShelfLibraryHeight() > 0)) { return; }
	musicShelfPlace(musicShelfAutoBand());
}
// A window can be made taller or shorter after it opened (dragged, maximised,
// fitted to the screen); while the band is the default, it follows the new
// height. A dragged band is left where it was put.
function musicShelfWatch() {
	if (musicPhoneLayout() || typeof ResizeObserver != 'function') { return; }
	var wind = musicPick('#music').closest('.wind')[0];
	if (!wind) { return; }
	if (musicShelfWatcher) { musicShelfWatcher.disconnect(); }
	var shelf_win = musicWindowCurrent;
	musicShelfWatcher = new ResizeObserver(function() {
		if (shelf_win) { musicWindowBind(shelf_win); }
		clearTimeout(musicShelfWatchTimer);
		musicShelfWatchTimer = setTimeout(function () {
			if (shelf_win) { musicWindowBind(shelf_win); }
			musicShelfAutoPlace();
		}, 60);
	});
	musicShelfWatcher.observe(wind);
}
// The shelf band is the height the two shelves share when side by side. A
// narrow window splits that band between them, so the boxes there are shorter
// than the band and must not be what a save or a reopen remembers.
function musicShelfBand() {
	var band = 0;
	var el = musicPick('#music')[0];
	if (el) {
		try { band = parseFloat(getComputedStyle(el).getPropertyValue('--music-shelf-height')); } catch (e) { band = 0; }
	}
	if (!(band > 0)) { band = parseFloat(musicPick('#music_albums').height()) || 125; }
	return band;
}
// A phone's WebView is paused by the app when its activity goes to the
// background (the screen turning off, the app being switched away from), and
// that pause takes the player's timers - and the next track - with it. The
// Android app exposes window.JawnMedia.playing(); saying a track is playing
// keeps the WebView alive. The short delay lets a track change (pause then
// play on the next source) pass without standing the keepalive down between
// tracks; a real stop still releases it a few seconds later.
var musicKeepaliveTimer;
function musicKeepalive(playing) {
	clearTimeout(musicKeepaliveTimer);
	var media = window.JawnMedia;
	if (!media || typeof media.playing != 'function') { return; }
	try {
		if (playing) { media.playing(true); }
		else { musicKeepaliveTimer = setTimeout(function () { try { media.playing(false); } catch (e) {} }, 5000); }
	}
	catch (e) { /* the bridge is a nicety, never a reason to stop the player */ }
}
// Closing the window takes its own <video> element with it. That is the end of
// THIS player only: another Music window on another desk keeps its element, its
// position and (when it is in front) its share of the remote stream. The shared
// AudioContext is released only when the last Music window leaves.
$(document).on('click touchend', '.close_button[app="music"]', function() {
	var $win = $(this).closest('.wind');
	var close_id = $win.length ? String($win.attr('id') || '') : String(musicWindowCurrent || '');
	if (close_id) { musicWindowBind(close_id); }
	var close_active = musicWindowIsActive(close_id);
	// A closed window is not a full screen to reopen: keep the track, drop the
	// choice before the window (and its <video>) leaves the page.
	musicFullscreenIntent = false;
	clearTimeout(musicFullscreenExitTimer);
	try { playerCacheSaver(undefined, true); } catch (e) {}
	// The native child (when the shell offered one) is ours to withdraw; the
	// element it mirrored is about to leave the page.
	if (close_active) {
		try { musicVideoEmbedHide(); } catch (e) {}
		try { musicStreamStop(); } catch (e) {}
	}
	if (musicShelfWatcher) { musicShelfWatcher.disconnect(); musicShelfWatcher = null; }
	musicWindowStopPlayer(close_id);
	// hand the shared graph's element fields back to a window that is still here
	var $other = $('.wind[app="music"]').not($win).last();
	if ($other.length) { musicWindowBind($other.attr('id')); }
	musicKeepalive(musicWindowAnyPlaying());
	if (!musicWindowAnyPlaying() && !$('.wind[app="music"]').not($win).length) {
		// Closing the last window gives the AudioContext (and so its Pulse stream)
		// back to the browser, and ends the viewing: nothing is playing any more.
		musicAudioClose();
		musicPlaySessionBeacon();
	}
	if ($win.length) { $win.find('[data-jawnos-seek-preview]').remove(); }
	else { document.querySelectorAll('[data-jawnos-seek-preview]').forEach(function(n) { n.remove(); }); }
});
$(window).on('pagehide', function(e) {
	// last chance to remember the track and where it was; best effort, since the
	// socket may already be going, but the once-a-second save covers the rest
	try { playerCacheSaver(undefined, true); } catch (err) {}
	// A real unload ends the viewing; a page kept in the back/forward cache
	// (a phone putting the app away) may resume, so its play stays open.
	if (!e.originalEvent || !e.originalEvent.persisted) { musicPlaySessionBeacon(); }
	for (var k in musicWindows) {
		if (Object.prototype.hasOwnProperty.call(musicWindows, k)) { musicWindowStopPlayer(k); }
	}
	musicKeepalive(false);
	// a real unload/reload releases the context and its Pulse stream; a page
	// parked in the back/forward cache (a phone putting the app away) keeps it,
	// so background playback is not cut off
	if (!e.originalEvent || !e.originalEvent.persisted) { musicAudioClose(); }
});
// The rendered window contents are cached server-side and reused on the next
// open; key that cache to the code revision, so a template change (which ships
// with a version bump) is never served stale - the tools toggle went missing
// this way once already.
var lastMusicRawHtml, lastMusicCacheHtml;
// The window is cached server-side and replayed on the next open, so strip the
// player-specific parts before storing it: the playing row, the inline player
// snapshot, the media source and the title. They all come back from the live
// player cache on restore - a frozen copy made the browser load the old source
// first and showed a stale row until the restore caught up. Nothing is sent
// unless the stored shell actually changed.
// A media grant dies with the window, so a stored view could only be replayed
// into a window that may no longer list those tracks: an unlocked window never
// caches anything.
function musicUnlocked() { return !!(musicPick('#music').attr('unlock')); }
function musicContentCache(html) {
	if (musicUnlocked()) { return; }
	// the server's one content cache follows the front window; a background
	// window's own shell is kept by the window layer, not this page-wide slot
	if (typeof musicWindowIsActive == 'function' && !musicWindowIsActive(musicWindowCurrent)) { return; }
	// a save can arrive after the window has closed (pagehide, the once-a-second
	// beat): there is no window content left to store, and storing the undefined
	// it returns would replay an empty window on the next open
	if (typeof html != 'string' || !html.length) { return; }
	if (html == lastMusicRawHtml) { return; }
	lastMusicRawHtml = html;
	// innerHTML never runs scripts; $('<div/>').html(html) would execute the
	// window's inline <script> a second time
	var doc = document.implementation.createHTMLDocument('music_cache');
	doc.body.innerHTML = html;
	var shell = $(doc.body);
	shell.find('.playing').removeClass('playing holla');
	shell.find('.music_remote_playing').removeClass('music_remote_playing');
	// where the theatre's chrome is at this instant is runtime state; the next
	// open decides it again from theatre_mode instead of replaying a hidden bar
	shell.find('#interface, .media_controls.music_player_bar').removeClass('music_chrome_hidden');
	// the chapters belong to the track that was playing; the restored one draws
	// its own, so neither a stale row nor its signature is stored
	shell.find('.music_chapters').removeClass('shown');
	musicChaptersEmpty(shell.find('.music_chapters'), null);
	// The restored full screen is runtime state as well: the next open paints it
	// from the player cache, so a shell must not replay the dress by itself (a
	// fullscreen that ended before the save would otherwise come back).
	shell.find('#music').removeClass('music_fullscreen');
	shell.find('.window_music_full').removeClass('window_music_full');
	// the desktop's corner target is a live handler, not markup
	shell.find('#music_fullscreen_gesture').remove();
	// the bind mark is runtime state: a stored shell with it would make the next
	// open look already initialised and the resolver would skip its window
	shell.find('[id="music"]').removeAttr('data-music-bound');
	shell.find('#music_player_data').empty();
	// The queue is the manifest; the cards are only the slice that happened to
	// be mounted. Store the shell with that slice gone if it was scrolled away,
	// so the next open asks for the first window instead of replaying a view of
	// the middle of the queue at scrollTop 0. Any details panels are live state
	// too and are fetched again on first press.
	shell.find('.track_description').remove();
	// a card whose panel was open keeps the class the pitch reader skips; the
	// panel is gone from this shell, so the class must go too
	shell.find('.music_track').removeClass('music_window_open');
	var window_shell = shell.find('#music_window');
	if (window_shell.length && parseInt(window_shell.attr('data-offset') || '0', 10) > 0) {
		window_shell.empty();
		window_shell.attr('data-offset', '0');
		window_shell.removeAttr('style');
	}
	shell.find('video.media_out').removeAttr('src');
	shell.find('#video_subtitles').removeAttr('src');
	// the visualiser is live state too: the canvas and the video it is played
	// into are rebuilt by music.js, so the shell stores them bare
	shell.find('.media_visualizer, .media_visual_media').removeAttr('style').removeAttr('width').removeAttr('height').removeAttr('src');
	shell.find('[id$="_full_title"]').text('');
	shell.find('#play_logo').each(function() { var el = $(this), p = el.attr('play_icon'); if (p) { el.attr('src', p); } });
	shell = shell.html();
	if (shell == lastMusicCacheHtml) { return; }
	lastMusicCacheHtml = shell;
	cacheSet({ 'app': 'music', 'context': 'content', 'subcontext': (typeof jawnos_version != 'undefined' ? jawnos_version : '') }, { contents: shell });
}
// The mute button carries both glyphs; which one shows follows the same rule as
// the volume itself: muted when the user muted it or the machine's own output is
// switched off in the configuration panel.
function updateMusicMuteIcon() {
	// A window that shows a peer's Music app wears that peer's mute state on the
	// bar, not this machine's: the local player keeps the level it had.
	if (musicRemoteTarget()) { musicRemoteLevelPaint(); return; }
	var button = musicPick('#music_mute');
	if (!button.length) { return; }
	var muted = (music_muted || mao['me'] == 'off');
	button.attr('src', muted ? button.attr('mute_icon') : button.attr('speaker_icon'));
	button.attr('muted', muted ? 'yes' : 'no');
}
$(document).on('ready', function() { 
	// a window restored from storage is already in the DOM, and its inline script
	// may not have run; bind the newest unmarked render before building its tree
	var ready_window = musicWindowResolve();
	if (ready_window) { musicWindowBind(ready_window); }
	treeMaker();
	// a window restored from storage is already in the DOM; measure its slice
	if (typeof musicWindowInit == 'function') { musicWindowInit(); }
});
$(document).on('click', '#music_toggle', function() {
	musicToggle();
});

// Bring this machine's Music window to the front without rebuilding it. A play
// the Guide sends must be seen as well as heard, even when the player was open
// on a hidden desk or behind another window.
function musicWindowRaise() {
	var music_window = musicPick('#music').closest('.wind').attr('id');
	if (!music_window) { return false; }
	$('#' + music_window).show();
	$('.little_window[app="music"]').hide();
	if (typeof topLevelNow === 'function') { topLevelNow($('#' + music_window)); }
	return true;
}

function musicToggle(files, same_order, start_key, remote_uuid) {
	var url = '/manager/music';
	var timestamp = Date.now();
	var jmiss = JSON.stringify(misses);
	// The Guide's play belongs to the desk in front, not to whichever window a
	// timer happened to bind last.
	if (typeof musicWindowFrontId == 'function') {
		var front_window = musicWindowFrontId();
		if (front_window) { musicWindowBind(front_window); }
	}
	if (musicPick('#music').length == 0 || files ) {
		var jfiles;
		if (files) {
			jfiles = JSON.stringify(files);
		}
		$.ajax({
			url: url,
			type: 'GET',
			data: { window_maker: 'yes', timestamp: timestamp, misses: jmiss, files: jfiles, same_order: same_order ? 1 : 0, remote_uuid: remote_uuid || '' },
			success: function(response) {

				// Name the Music window already open (the bound one, else
				// the front one) as this render's window: this render
				// mints a fresh stamp here, so unnamed it would miss the
				// exact-id match and append a second Music window beside
				// the one playing, instead of replacing it as a handed
				// list expects. No window open and it appends as before.
				var refresh_win = null;
				if (typeof musicWindowWind === 'function') { var bound_win = musicWindowWind(); if (bound_win.length) { refresh_win = bound_win; } }
				if (!refresh_win && typeof musicWindowFront === 'function') { var front_win = musicWindowFront(); if (front_win.length) { refresh_win = front_win; } }
				var window_id = windowMaker(response, null, refresh_win);
				// name the window this render belongs to before musicInit resolves
				// one; a re-render of an existing window carries no new id
				musicWindowPending = window_id ? String(window_id) : '';

				// a handed-over list (the guide's play, a folder's play) skips the
				// saved track's restore: musicInit('files') brings the volume, mute
				// and layout back but leaves the player to the list about to start
				musicInit(files ? 'files' : undefined);
				if (files) {
					// a handed list keeps its order; the caller may name the row to start
					if (start_key) { thisTrack(start_key); }
					mediaMaker();
				}
			}, error: function (response) {  }
		});
	}
	else {
		musicWindowRaise();
		musicInit();
	}
}

// ---- remote control --------------------------------------------------------
//
// A Music window may become the face of another machine's Music app. The target
// rides on #music (remote_target); while it is empty this window is its own
// player. The local player is never stopped or muted by this mode: local
// playback carries on while the window shows the peer's library and controls.
//
// The taskbar widget has its own target (music.widget_target) and uses the same
// routes, so a person can control a remote room without changing what the Music
// window is showing.
function musicRemoteTarget() {
	var target = musicPick('#music').attr('remote_target') || '';
	// 'local' is the panel's chip, never a machine: an older save of the chip
	// must not put this window into remote mode either.
	return target === 'local' ? '' : target;
}
function musicRemoteSend(action, extra) {
	var target = musicRemoteTarget();
	if (!target) { return false; }
	var data = $.extend({ target: target, action: action }, extra || {});
	$.ajax({ url: '/music/transport', type: 'POST', dataType: 'json', data: data });
	return true;
}
// A remote setting is written on the controlled machine, never here. The local
// player keeps the settings it was playing with until the window is let go.
function musicSettingSave(setter) {
	if (setter && setter.app == 'music' && musicRemoteTarget()) {
		$.ajax({
			url: '/music/remote_setting',
			type: 'POST',
			dataType: 'json',
			data: { target: musicRemoteTarget(), setting: setter.setting, value: setter.value }
		});
		return;
	}
	return settingSetter(setter);
}

var music_transport_pending = [];
var music_transport_timer = 0;
var music_transport_waits = 0;
var music_transport_window_ready = false;
// The player cache must not be written until the saved track has been restored.
// A save that runs first records tree.songs[0] at 0:00 (the first row of the
// current list), and that is what the next open restores: a reload after an
// update came back right, then a second reload returned to the first track.
// Every save - the tick, pagehide, a window close - is held here until musicInit
// finishes. The watchdog opens the gate anyway so a thrown init cannot block
// persistence forever.
var music_player_loading = false;
var music_player_loading_timer = 0;
function musicTransportReady() {
	return (music_transport_window_ready && typeof tree == 'object' && tree && tree.sound && musicPick('#music').length > 0);
}
function musicTransportFlush() {
	clearTimeout(music_transport_timer);
	if (musicWindowCurrent && musicWindows[musicWindowCurrent] && musicWindows[musicWindowCurrent].player) {
		musicWindows[musicWindowCurrent].player.transport.timer = 0;
	}
	if (!music_transport_pending.length) { return; }
	if (!musicTransportReady()) {
		if (++music_transport_waits > 40) {
			music_transport_pending = [];
			music_transport_waits = 0;
			return;
		}
		var waiting_for = musicWindowCurrent;
		music_transport_timer = setTimeout(function () {
			if (waiting_for && typeof musicWindowBind == 'function') { musicWindowBind(waiting_for); }
			musicTransportFlush();
		}, 250);
		if (musicWindowCurrent && musicWindows[musicWindowCurrent] && musicWindows[musicWindowCurrent].player) {
			musicWindows[musicWindowCurrent].player.transport.timer = music_transport_timer;
		}
		return;
	}
	var queue = music_transport_pending.splice(0, music_transport_pending.length);
	music_transport_waits = 0;
	$.each(queue, function(i, item) { musicTransportRun(item.action, item.opts); });
}
// A transport press from the taskbar or from a peer's controller. A window that
// is not open is opened first; the action waits for the player that open builds.
function musicTransportLocal(action, opts) {
	action = String(action || '').toLowerCase();
	opts = opts || {};
	// A transport from the taskbar, a controller or the Guide belongs to the
	// window in front; an internal caller has already bound its own window.
	if (typeof musicWindowBind == 'function' && typeof musicWindowFrontId == 'function') {
		var front = musicWindowFrontId();
		if (front) { musicWindowBind(front); }
	}
	// The server's transport planner (help.pl's _media_transport_intent and
	// voice_music_extra's %local_known) can name resume and the chapter steps;
	// musicTransportRun below already handles them. Keep this list in step with
	// that handler, or the command dies here before it reaches the player.
	if (!/^(?:play|pause|resume|toggle|next|prev|stop|open|seek_percent|seek_delta|seek_time|chapter_next|chapter_prev|play_files)$/.test(action)) { return false; }
	if (action == 'play_files') { return musicPlayFiles(opts.files, opts.same_order, opts.key, opts.remote_uuid); }
	if (!musicTransportReady()) {
		music_transport_pending.push({ action: action, opts: opts });
		// A window already in the DOM is either initialising or minimised; the
		// end of musicInit flushes the queue, so only a missing window is opened.
		if (!musicPick('#music').length && typeof musicToggle == 'function') { musicToggle(); }
		musicTransportFlush();
		return true;
	}
	return musicTransportRun(action, opts);
}
function musicTransportRun(action, opts) {
	if (!musicTransportReady()) { return false; }
	// The node harness that checks this function in isolation supplies $ but not
	// the window scoper; the local pick keeps the document fallback there.
	var pick = function (sel) { return (typeof musicPick == 'function') ? musicPick(sel) : $(sel); };
	var sound = tree.sound;
	// The element that owns the picture/clock: the engine overlay in primary
	// mode, else #video or the audio element. A parked #video is always paused
	// in the overlay path, so every play/pause decision must read this element.
	var clock = (typeof musicVideoClockEl === 'function') ? (musicVideoClockEl() || sound) : sound;
	// A live MSE overlay reports Infinity, so the engine-primary film's length
	// comes from the probe. Reading clock.duration refused every transport seek
	// (voice, Guide, a peer controller) on the video engine.
	var program = (typeof musicVideoProgramStart == 'function') ? musicVideoProgramStart() : 0;
	var clock_duration = function() {
		var d = (typeof musicVideoDuration == 'function' && musicVideoDuration())
			|| parseFloat(clock && clock.duration);
		return (isFinite(d) && d > 0) ? d : 0;
	};
	// The element write feeds the UI at once; a live MSE stream clamps an
	// unbuffered currentTime, so the engine must also be told the intended film
	// second or it reseeks to the old buffered position.
	var engine_seek = function(target) {
		if (typeof musicVideoPrimary == 'function' && musicVideoPrimary() && typeof musicVideoMseSeek == 'function') {
			musicVideoMseSeek(target);
		}
	};
	if (action == 'next') { nextTrack(); return true; }
	if (action == 'prev') { prevTrack(); return true; }
	if (action == 'chapter_next' || action == 'chapter_prev') {
		var sel = (action == 'chapter_next') ? '.next_chapter' : '.last_chapter';
		var chapter = $(sel + ':visible').first();
		if (!chapter.length) { chapter = $(sel).first(); }
		if (!chapter.length) { return false; }
		chapter.trigger('click');
		return true;
	}
	if (action == 'open') { return true; }
	if (action == 'stop') {
		// A stop is a person's action too: mark it before the clock pauses, so the
		// overlay's pause handler does not mark the run auto-paused and let a wake
		// restart what the person just stopped.
		if (typeof musicVideoUserPauseMark == 'function') { musicVideoUserPauseMark(); }
		try { if (clock) { clock.pause(); } } catch (e) {}
		try { if (sound && sound !== clock) { sound.pause(); } } catch (e) {}
		sound.state = 0;
		if (typeof music_video_want_play !== 'undefined') { music_video_want_play = 0; }
		if (typeof music_video_mse != 'undefined' && music_video_mse) { music_video_mse.auto_paused = false; }
		// A native primary run's overlay is parked and already paused, so
		// pausing it raises no event. Send the route's pause and hide the
		// shell window explicitly; the MSE path keeps its own handler.
		if (typeof musicVideoMseTransport == 'function' && typeof musicVideoPrimary == 'function'
			&& musicVideoPrimary() && music_video_mse.native) {
			musicVideoMseTransport('pause', true);
		}
		if (typeof musicPlaySessionStop == 'function') { musicPlaySessionStop(); }
		pick('#play_logo').attr('src', jawnosPlayIcon());
		remoteTrackToggle({ file: (tree.songs[0] ? tree.songs[0].file : ''), toggle: 'off', seek: (clock ? clock.currentTime : sound.currentTime) });
		playerCacheSaver(undefined, true);
		return true;
	}
	if (action == 'seek_delta') {
		var duration = clock_duration();
		var delta = parseFloat((opts && opts.delta != null) ? opts.delta : (opts ? opts.percent : NaN));
		if (!duration || !isFinite(delta)) { return false; }
		var target = Math.max(0, Math.min(duration, (clock.currentTime || 0) - program + delta));
		clock.currentTime = target + program;
		engine_seek(target);
		remoteTrackToggle({ file: (tree.songs[0] ? tree.songs[0].file : ''), toggle: 'seek', seek: clock.currentTime });
		playerCacheSaver(undefined, true);
		return true;
	}
	if (action == 'seek_time') {
		var duration = clock_duration();
		var time = parseFloat(opts.time);
		if (!isFinite(time)) { return false; }
		// An absolute time is the transport's own clock, not a fraction of a
		// duration measured somewhere else: a manifest duration that differs
		// from sound.duration would otherwise land the seek early. A film whose
		// probe has no length can still be seeked to a named second; only the
		// clamp needs a total.
		var target = (duration > 0) ? Math.max(0, Math.min(duration, time)) : Math.max(0, time);
		clock.currentTime = target + program;
		engine_seek(target);
		remoteTrackToggle({ file: (tree.songs[0] ? tree.songs[0].file : ''), toggle: 'seek', seek: clock.currentTime });
		playerCacheSaver(undefined, true);
		return true;
	}
	if (action == 'seek_percent') {
		var duration = clock_duration();
		var percent = parseFloat(opts.percent);
		if (!duration || !isFinite(percent)) { return false; }
		var target = Math.max(0, Math.min(duration, duration * (percent / 100)));
		clock.currentTime = target + program;
		engine_seek(target);
		remoteTrackToggle({ file: (tree.songs[0] ? tree.songs[0].file : ''), toggle: 'seek', seek: clock.currentTime });
		// the controller reads this cache, and a paused player would otherwise
		// keep the old position until its next five-second save
		playerCacheSaver(undefined, true);
		return true;
	}
	// The UI's own play/pause button is the one path that pauses the engine
	// overlay or #video, clears music_video_want_play, updates the icon and
	// writes the player cache. Use it rather than pausing a parked element.
	var playing = !!(clock && !clock.paused && !clock.ended);
	var want_play = (action == 'play' || action == 'resume') ? true : (action == 'pause' ? false : !playing);
	if (playing === want_play) { return true; }
	musicPlayToggleLocal();
	return true;
}

// Hand a queue to a machine's Music app. musicToggle(files) already means
// "open with this list and start it", and windowMaker replaces the existing
// Music window rather than making a second one.
function musicPlayFiles(files, same_order, key, remote_uuid) {
	if (!files || !files.length) { return false; }
	if (typeof musicToggle == 'function') { musicToggle(files, same_order ? 1 : 0, key, remote_uuid); }
	return true;
}
function musicTransportStateLocal() {
	if (typeof musicWindowBind == 'function' && typeof musicWindowFrontId == 'function') {
		var front = musicWindowFrontId();
		if (front) { musicWindowBind(front); }
	}
	if (!musicTransportReady()) { return { ok: 1, playing: 0, key: '', file: '', title: '', currentTime: 0, duration: 0 }; }
	var sound = tree.sound;
	var clock = (typeof musicVideoClockEl === 'function') ? (musicVideoClockEl() || sound) : sound;
	var file = (typeof playerCacheFile == 'function') ? playerCacheFile() : '';
	var title = String(file || '').split('/').pop();
	title = title.replace(/\.[^.]+$/, '').replace(/_/g, ' ');
	// A live MSE overlay's own duration is Infinity, so the probe's length (or
	// the queue entry's) is what a controller needs to seek by percent. Its
	// clock is the absolute stream second; report film time by taking the
	// gapless handoff offset off.
	var program = (typeof musicVideoProgramStart == 'function') ? musicVideoProgramStart() : 0;
	var duration = (typeof musicVideoDuration == 'function' && musicVideoDuration())
		|| ((clock && isFinite(clock.duration)) ? clock.duration : (sound.duration || 0));
	// An engine-primary native run parks #video and hides the MSE overlay; its
	// jawn-audio master second is the only truthful position and play state.
	var native_clock = (typeof musicNativeVideoClock == 'function') ? musicNativeVideoClock() : null;
	var current = ((native_clock
		? native_clock.time
		: ((clock ? clock.currentTime : 0) || 0))) - program;
	var playing = native_clock
		? !native_clock.paused
		: !!(clock && !clock.paused && !clock.ended);
	return {
		ok: 1,
		playing: playing ? 1 : 0,
		key: tree.current_track || '',
		file: file,
		title: title,
		currentTime: current > 0 ? current : 0,
		duration: (isFinite(duration) && duration > 0) ? duration : 0
	};
}

var music_remote_state = { playing: null, key: '', file: '', title: '', type: '', remote_uuid: '', currentTime: 0, duration: 0, volume: null, muted: 0, fullscreen: 0, at: 0, display: 0, seek_at: 0 };
// The frame the controller advertises while advertise_watching is on: the
// remoted player's own picture at its current second, drawn to a data URL for
// the house's watcher (jp_data). A frame is fetched only when the second moves.
var music_remote_watch = null;
var music_remote_watch_key = '';
var music_remote_watch_at = 0;
// one shared canvas and one in-flight fetch, so a beat does not reallocate and a
// slow peer cannot stack frames behind it
var music_remote_watch_canvas = null;
var music_remote_watch_busy = false;
// the target|library pair whose remoted list this window has already restored
var music_remote_library_applied = '';
var music_remote_poll_timer = 0;
var music_remote_progress_timer = 0;
// Which window owns the one remote session's timers. Two Music windows can both
// ask to control a peer; the last to enter remote mode takes the session (the
// stream itself is page-wide), and a window that is not remote must not clear
// the owner's timers.
var music_remote_poll_win = '';
var music_remote_level_timer = 0;
var music_remote_snapshot = null;
function musicRemoteSnapshotSave() {
	if (music_remote_snapshot) { return; }
	music_remote_snapshot = {
		equalizer: JSON.parse(JSON.stringify(music_equalizer)),
		video: $.extend({}, music_video)
	};
}
function musicRemoteSnapshotRestore() {
	var snap = music_remote_snapshot;
	music_remote_snapshot = null;
	if (!snap) { return; }
	music_equalizer = snap.equalizer;
	musicEqualizerApply();
	musicVideoSet(snap.video);
	musicVideoPaint();
	musicVideoEnhanceApply();
}
function musicRemotePaint(skip_library) {
	var target = musicRemoteTarget();
	var mode = !!target;
	musicPick('#music').toggleClass('music_remote_mode', mode);
	var remote_panel = (typeof musicConfigSheet == 'function') ? musicConfigSheet('music_remote_panel') : musicPick('#music_remote_panel');
	if (!mode) {
		// another window owns the one remote session; leave its state and timers up
		if (music_remote_poll_win && music_remote_poll_win !== musicWindowCurrent) {
			musicPick('#music').removeClass('music_remote_mode');
			return;
		}
		clearInterval(music_remote_poll_timer);
		music_remote_poll_timer = 0;
		clearInterval(music_remote_progress_timer);
		music_remote_progress_timer = 0;
		music_remote_poll_win = '';
		music_remote_state = { playing: null, key: '', file: '', title: '', type: '', remote_uuid: '', currentTime: 0, duration: 0, volume: null, muted: 0, fullscreen: 0, at: 0, display: 0, seek_at: 0 };
		musicPick('#music_remote_now').hide().text('');
		// the borrowed fullscreen control goes back to this machine's own
		musicRemoteFullscreenPaint();
		music_remote_watch = null;
		music_remote_watch_key = '';
		music_remote_watch_at = 0;
		music_remote_library_applied = '';
		// the bar goes back to this machine's own level and mute
		musicPick('#music_volume').val(musicVolumeLevel());
		updateMusicMuteIcon();
		// This machine is the one on screen, so its chip is the lit one again
		remote_panel.find('[data-remote-target]').each(function() {
			this.setAttribute('selected', $(this).attr('data-remote-target') === 'local' ? 'yes' : 'no');
		});
		musicRemoteSoundLoad();
		return;
	}
	musicRemoteSnapshotSave();
	// a second remote window takes the one session from the first
	if (music_remote_poll_win && music_remote_poll_win !== musicWindowCurrent) {
		clearInterval(music_remote_progress_timer);
		music_remote_progress_timer = 0;
		clearInterval(music_remote_poll_timer);
		music_remote_poll_timer = 0;
	}
	music_remote_poll_win = musicWindowCurrent;
	if (musicPick('#video').attr('theatre_mode') == 'on' && typeof theatreModeOff == 'function') { theatreModeOff(); }
	if (musicPick('#music').hasClass('music_fullscreen') && typeof musicFullscreenOff == 'function') { musicFullscreenOff(); }
	musicPick('#music_remote_now').show();
	remote_panel.find('[data-remote-target]').each(function() {
		this.setAttribute('selected', $(this).attr('data-remote-target') == target ? 'yes' : 'no');
	});
	musicRemoteSoundLoad();
	musicRemoteSettingsLoad();
	musicRemoteStateLoad();
	// The host writes its clock to the cache every few seconds, so a four-second
	// poll alone leaves the bar and the time frozen between reads. Tick them here
	// from the last answer and let the poll re-anchor.
	if (!music_remote_progress_timer) {
		var remote_win = musicWindowCurrent;
		music_remote_progress_timer = setInterval(function () {
			if (remote_win) { musicWindowBind(remote_win); }
			musicRemoteProgressPaint();
		}, 1000);
	}
	musicRemoteProgressPaint();
	if (!skip_library) { musicRemoteLibraryRestore(); }
	if (!music_remote_poll_timer) {
		var remote_poll_win = music_remote_poll_win || musicWindowCurrent;
		music_remote_poll_timer = setInterval(function() {
			if (remote_poll_win) { musicWindowBind(remote_poll_win); }
			if (musicRemoteTarget()) { musicRemoteStateLoad(); }
			else { musicRemotePaint(); }
		}, 4000);
	}
}
// Put the remoted library back after a reload: the controller's shell is its
// own (its library setting stays local), so the target and the chosen library
// ride on #music. The pair is applied once per target/library.
function musicRemoteLibraryRestore() {
	var target = musicRemoteTarget();
	if (!target) { return; }
	var library = musicPick('#music').attr('remote_library') || '';
	var key = target + '|' + library;
	if (key === music_remote_library_applied) { return; }
	music_remote_library_applied = key;
	if (library && library !== 'local' && library !== 'none') {
		searchMusic({ library: library, keep_library: 1 });
	}
	else {
		// no remembered choice (a first connect, or This machine's own list): ask
		// the host for its window, whose select then names the value to keep
		searchMusic({ library: target, remote_view: 1, keep_library: 1, select_library: library || undefined });
	}
}
// A controlled machine's remoted library is that machine's, so it is forgotten
// when the window is pointed somewhere else (or back to This machine). This
// machine's own library setting is untouched.
function musicRemoteLibraryClear() {
	if ((musicPick('#music').attr('remote_library') || '') === '') { music_remote_library_applied = ''; return; }
	musicPick('#music').attr('remote_library', '');
	music_remote_library_applied = '';
	settingSetter({ app: 'music', setting: 'remote_library', value: '' });
}
function musicRemoteStateLoad() {
	var target = musicRemoteTarget();
	if (!target) { return; }
	$.ajax({
		url: '/music/transport_state',
		type: 'GET',
		dataType: 'json',
		cache: false,
		data: { target: target },
		success: function(r) {
			if (!r || !r.ok || musicRemoteTarget() !== target) { return; }
			musicRemoteApplyState(r);
		}
	});
}
// The remote row is marked with its own class: `.playing` is the local
// player's, and borrowing it would move the local highlight and, worse, make a
// later player-cache save name the remote track while the local file plays on.
function musicRemoteApplyPlaying(key, file) {
	musicPick('.music_remote_playing').removeClass('music_remote_playing');
	if (!key && !file) { return; }
	musicPick('.music_file').each(function() {
		// a mirrored render mints fresh file_uuids, so the key the host's player
		// cache holds can be absent from the rows; the path is the stable name
		if (musicKey(this) === key || (file && $(this).attr('file') === file)) {
			$(this).addClass('music_remote_playing');
		}
	});
}
function musicRemoteApplyState(r) {
	music_remote_state.playing = !!r.playing;
	music_remote_state.key = r.key || '';
	music_remote_state.file = r.file || '';
	music_remote_state.title = r.title || '';
	music_remote_state.type = r.type || '';
	// a remoted library's file is on that peer; a local file is on the machine
	// whose player we are reading
	music_remote_state.remote_uuid = r.remote_uuid || musicRemoteTarget() || '';
	// The bottom bar names the track the way this machine names it locally: the
	// mirrored queue entry's own labels. The host writes that title beside the
	// file too, for a track the queue on screen does not list.
	var remote_entry = (typeof musicEntryByFile == 'function') ? musicEntryByFile(r.file || '') : null;
	if (!remote_entry && r.key && typeof musicEntryByKey == 'function') { remote_entry = musicEntryByKey(r.key); }
	var label = remote_entry ? (remote_entry.display_track || remote_entry.song || '') : '';
	label = label || r.title || '';
	var incoming = parseFloat(r.currentTime) || 0;
	var shown = parseFloat(music_remote_state.display) || 0;
	// The host saves its clock every few seconds; while it plays, this tick is
	// ahead of that save. Do not step back over it for a small gap - a real seek,
	// backwards by more than a couple of seconds, still lands.
	if (r.playing && shown > incoming && (shown - incoming) <= 3) { incoming = shown; }
	// A seek just sent is the freshest truth until the host's save answers.
	if (music_remote_state.seek_at && (Date.now() - music_remote_state.seek_at) < 2500) {
		incoming = parseFloat(music_remote_state.currentTime) || incoming;
	}
	music_remote_state.currentTime = incoming;
	music_remote_state.duration = parseFloat(r.duration) || 0;
	music_remote_state.at = Date.now();
	musicPick('#play_logo').attr('src', r.playing ? jawnosPauseIcon() : jawnosPlayIcon());
	musicRemoteApplyPlaying(r.key, r.file);
	musicPick('#music_remote_now').text(label || r.file || '');
	musicRemoteProgressPaint();
	musicTitleSet(label);
	if (typeof r.volume != 'undefined' && r.volume !== null) {
		music_remote_state.volume = musicVolumeClamp(r.volume);
	}
	music_remote_state.muted = r.muted ? 1 : 0;
	music_remote_state.fullscreen = r.fullscreen ? 1 : 0;
	musicRemoteFullscreenPaint();
	musicRemoteLevelPaint();
	musicRemoteWatchPaint();
	if ((Date.now() - (music_remote_sound.devices_at || 0)) > 30000) { musicRemoteSoundLoad(); }
	if (typeof musicIntroRefresh === 'function') { musicIntroRefresh(music_remote_state.currentTime); }
}
// Advertise the controlled player's picture on this machine when Me's
// advertise_watching is on. The frame is the remoted file's own frame at the
// current second, fetched from the peer that holds the file. The house's
// watcher wants a data URL, so the image is drawn once and cached until the
// second moves. The encode is a bounded JPEG into one reused canvas: a small
// preview, and a picture that changes every second, do not need a lossless PNG.
function musicRemoteWatchPaint() {
	if (typeof advertise_watching === 'undefined' || advertise_watching != 'on'
		|| !musicRemoteTarget() || !music_remote_state.playing
		|| (music_remote_state.type || '') != 'video' || !music_remote_state.file) {
		music_remote_watch = null;
		music_remote_watch_key = '';
		music_remote_watch_at = 0;
		return;
	}
	var at = Math.max(0, Math.floor(parseFloat(music_remote_state.display) || parseFloat(music_remote_state.currentTime) || 0));
	// A hidden window is not sending a beat, so a fetched frame would be thrown
	// away. Keep the last one and pick up again when the window is shown.
	if (document.hidden) { return; }
	var origin = music_remote_state.remote_uuid || musicRemoteTarget();
	var key = music_remote_state.file + '#' + at + '@' + origin;
	if (key === music_remote_watch_key) { return; }
	// The progress tick runs every second; fetch at most one frame a second, and
	// only when the second itself moved. The remote's ffmpeg makes each frame.
	var now = Date.now();
	if (now - music_remote_watch_at < 900) { return; }
	// A slow peer: keep one frame in flight, so a late answer cannot pile ffmpeg
	// runs behind it.
	if (music_remote_watch_busy) { return; }
	music_remote_watch_at = now;
	music_remote_watch_key = key;
	music_remote_watch_busy = true;
	var url = '/file_open?file=' + encodeURIComponent(music_remote_state.file) +
		'&thumb=ya&position=' + at + '&remote_uuid=' + encodeURIComponent(origin);
	var img = new Image();
	img.onload = function () {
		music_remote_watch_busy = false;
		if (music_remote_watch_key !== key) { return; }
		var canvas = music_remote_watch_canvas || (music_remote_watch_canvas = document.createElement('canvas'));
		var w = img.naturalWidth || img.width || 0;
		var h = img.naturalHeight || img.height || 0;
		if (!w || !h) { return; }
		var cw = Math.min(w, 480);
		var ch = Math.max(1, Math.round(cw * h / w));
		if (canvas.width !== cw || canvas.height !== ch) {
			canvas.width = cw;
			canvas.height = ch;
		}
		canvas.getContext('2d').drawImage(img, 0, 0, cw, ch);
		try {
			music_remote_watch = {
				image: canvas.toDataURL('image/jpeg', 0.7),
				ratio: cw / ch,
				width: cw,
				height: ch
			};
		}
		catch (e) { music_remote_watch = null; }
	};
	img.onerror = function () {
		music_remote_watch_busy = false;
		if (music_remote_watch_key === key) { music_remote_watch = null; }
	};
	img.src = url;
}
// The full-screen control belongs to the machine whose face this window wears:
// a press tells the host to fill its screen and the next one brings it back.
// Both the player bar's own fullscreen button and the green-screen button in
// the top corner are that one control while the window shows a peer.
function musicRemoteFullscreenToggle() {
	if (!musicRemoteTarget()) { return false; }
	var on = music_remote_state.fullscreen ? 0 : 1;
	music_remote_state.fullscreen = on;
	musicRemoteFullscreenPaint();
	musicRemoteSend('fullscreen', { value: on });
	return true;
}
function musicRemoteFullscreenPaint() {
	var remote = !!musicRemoteTarget();
	var on = remote && !!music_remote_state.fullscreen;
	var hint = remote
		? (on ? jawnosT('Leave full screen on the controlled machine') : jawnosT('Full screen on the controlled machine'))
		: 'Fullscreen';
	// The player bar's fullscreen button is the one control; its local hint is
	// kept, because a controller that comes back must read as it did before it
	// was borrowed for the peer.
	var bar = musicPick('#music .media_controls.music_player_bar img[id$="_full_screen"]');
	if (bar.length) {
		if (!bar.attr('data-local-hint')) { bar.attr('data-local-hint', bar.attr('hint') || 'Fullscreen'); }
		bar.attr('state', on ? 'on' : 'off')
			.attr('hint', remote ? hint : (bar.attr('data-local-hint') || 'Fullscreen'));
	}
}
// Paint the peer's clock from the last answer plus the time since it arrived.
// The poll re-anchors it, so a slow host save never freezes the bar.
// Write only when the value really changed. The Music bar repaints its clock
// and the intro/subtitle hints on a one-second tick; rewriting identical text
// or attributes woke every MutationObserver on the page (the companion layout
// report, the soft-keyboard and multiselect sweeps among them) and drove
// continuous layout work and garbage collection while a paused player was
// completely still.
function musicTextIfChanged(node, text) {
	if (!node || !node.length) { return; }
	var want = String(text);
	if (node.text() === want) { return; }
	node.text(want);
}
function musicAttrIfChanged(node, name, value) {
	if (!node || !node.length) { return; }
	var want = String(value);
	if (node.attr(name) === want) { return; }
	node.attr(name, want);
}
function musicRemoteProgressPaint() {
	var state = music_remote_state;
	var duration = parseFloat(state.duration) || 0;
	var now = parseFloat(state.currentTime) || 0;
	if (state.playing && state.at) {
		now += Math.max(0, (Date.now() - state.at) / 1000);
	}
	if (duration > 0) { now = Math.min(duration, now); }
	if (now < 0) { now = 0; }
	state.display = now;
	var bar = musicPick('#video_position');
	var node = bar[0];
	// A hand on the seek bar owns the thumb: a drag in progress, and a focused
	// slider being driven by the keyboard, must not be pulled back to the peer's
	// old position by the poll. The clock may still follow the keyboard.
	var scrubbing = !!(node && node.jawnosScrubbing);
	var busy = scrubbing || (node && node === document.activeElement);
	if (bar.length && duration > 0 && !busy) {
		bar.val(Math.max(0, Math.min(100, now / duration * 100)));
	}
	var clock = function(v) { return (typeof numeral === 'function') ? numeral(v).format('00:00:00') : ''; };
	if (!scrubbing) {
		musicTextIfChanged(musicPick('#elapsed_progress'), clock(now));
		musicTextIfChanged(musicPick('#total_progress'), clock(duration));
		musicTextIfChanged(musicPick('#video_time_display'), clock(now));
	}
	musicRemoteWatchPaint();
}
// A seek in the peer's window moves its thumb now; the host's own save answers
// on the next poll. Until then the position the person chose is the truth.
function musicRemoteSeekPercent(percent) {
	percent = parseFloat(percent);
	if (!isFinite(percent)) { return; }
	var duration = parseFloat(music_remote_state.duration) || 0;
	if (duration > 0) {
		music_remote_state.currentTime = Math.max(0, Math.min(duration, duration * percent / 100));
	}
	music_remote_state.at = Date.now();
	music_remote_state.seek_at = Date.now();
	musicRemoteProgressPaint();
}
// The bar in a window that shows a peer is the peer's bar: its level and mute,
// never this machine's. The poll repaints it, and a press paints it at once so
// the thumb follows the finger while the command crosses.
function musicRemoteLevelPaint() {
	var slider = musicPick('#music_volume');
	var button = musicPick('#music_mute');
	var level = music_remote_state.volume;
	// a slider under the person's finger must not be pulled back by a poll
	if (slider.length && level != null && slider[0] !== document.activeElement) {
		slider.val(musicVolumeClamp(level));
	}
	if (button.length) {
		var muted = !!music_remote_state.muted;
		button.attr('src', muted ? button.attr('mute_icon') : button.attr('speaker_icon'));
		button.attr('muted', muted ? 'yes' : 'no');
	}
}
// A drag is many events; one POST per settle keeps the peer's player from being
// re-tuned on every pixel while still feeling immediate.
function musicRemoteLevelSend(level) {
	level = musicVolumeClamp(level);
	music_remote_state.volume = level;
	if (level > 0) { music_remote_state.muted = 0; }
	musicRemoteLevelPaint();
	clearTimeout(music_remote_level_timer);
	music_remote_level_timer = setTimeout(function() {
		musicRemoteSend('volume', { value: level });
	}, 180);
}
function musicRemoteMuteSend(on) {
	music_remote_state.muted = on ? 1 : 0;
	musicRemoteLevelPaint();
	musicRemoteSend('mute', { value: on ? 1 : 0 });
}
function musicRemoteSettingsLoad() {
	var target = musicRemoteTarget();
	if (!target) { return; }
	$.ajax({
		url: '/music/remote_settings',
		type: 'GET',
		dataType: 'json',
		cache: false,
		data: { target: target },
		success: function(r) {
			if (!r || !r.ok || musicRemoteTarget() !== target) { return; }
			if (r.normalize) { musicPick('#music_normalize_select').val(r.normalize); }
			if (r.video) { musicVideoSet(r.video); musicVideoPaint(); }
			if (r.equalizer) { musicEqualizerFromEqualizer(r.equalizer); musicEqualizerPaint(); }
		}
	});
}
// The Remote panel's two sound pickers: the stream route (this machine, the
// server or a room) and the physical device that route's machine plays through
// (sound card, headphones, Bluetooth). The Output picker owns the machine the
// window is controlling, or this machine when This machine is the chip. The
// Device picker follows the chosen Output, so a room's own hardware is what the
// second list shows. The panel's live copy is the marked one, because a window
// render leaves a hidden shell with the same id behind.
var music_remote_sound = { outputs: null, outputs_target: '', outputs_at: 0, devices: null, devices_for: null, devices_at: 0 };
function musicRemoteSoundSection() {
	var panel = (typeof musicConfigSheet == 'function') ? musicConfigSheet('music_remote_panel') : musicPick('#music_remote_panel');
	return panel.find('#music_remote_sound').first();
}
function musicRemoteOutputEntry(key) {
	var outputs = music_remote_sound.outputs;
	if (!outputs || !outputs.outputs) { return null; }
	for (var i = 0; i < outputs.outputs.length; i++) {
		if (outputs.outputs[i] && outputs.outputs[i].key === key) { return outputs.outputs[i]; }
	}
	return null;
}
// The machine whose hardware the Device picker shows: Me is the machine this
// window is controlling (this machine when no peer is chosen), a room is that
// room, and a controller naming itself is local so the write acts here.
function musicRemoteDeviceTarget() {
	var section = musicRemoteSoundSection();
	var picker = section.find('[data-music-remote-output]');
	var key = picker.length ? (picker.val() || '') : '';
	if (!key && music_remote_sound.outputs) { key = music_remote_sound.outputs.current || ''; }
	var entry = musicRemoteOutputEntry(key);
	if (!entry) { return null; }
	if (entry.key === 'me') { return musicRemoteTarget(); }
	var uuid = entry.uuid || '';
	var own = '';
	try { own = (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : (localStorage.getItem('device_uuid') || ''); } catch (e) { own = ''; }
	if (uuid && own && uuid === own) { return 'local'; }
	return uuid || null;
}
function musicRemoteSoundPaint() {
	var section = musicRemoteSoundSection();
	if (!section.length) { return; }
	var target = musicRemoteTarget();
	section.show();
	var outputs = music_remote_sound.outputs;
	var output_picker = section.find('[data-music-remote-output]');
	if (outputs && music_remote_sound.outputs_target === target && outputs.outputs) {
		var osig = $.map(outputs.outputs, function(o) { return o.key; }).join('\u001f');
		if (output_picker.data('roster') !== osig) {
			output_picker.empty();
			$.each(outputs.outputs, function(i, o) {
				if (!o || !o.key) { return; }
				output_picker.append($('<option></option>').attr('value', o.key).text(o.label || o.key));
			});
			output_picker.data('roster', osig);
		}
		if (output_picker[0] !== document.activeElement) { output_picker.val(outputs.current || ''); }
	}
	else if (!outputs || music_remote_sound.outputs_target !== target) { output_picker.empty(); }
	var chosen = output_picker.val() || (outputs ? (outputs.current || '') : '');
	var entry = musicRemoteOutputEntry(chosen);
	var device_target = musicRemoteDeviceTarget();
	var devices = music_remote_sound.devices;
	var known = device_target !== null && devices && music_remote_sound.devices_for === device_target;
	var device_picker = section.find('[data-music-remote-device]');
	var device_field = device_picker.closest('.music_cfg_field');
	var supported = device_target !== null && (!known || ((devices.backend == 'pactl' || devices.backend == 'wpctl')
		&& devices.outputs && devices.outputs.length));
	device_field.toggle(supported);
	if (supported && known) {
		var dsig = $.map(devices.outputs, function(d) { return d.id; }).join('\u001f');
		if (device_picker.data('roster') !== dsig) {
			device_picker.empty();
			$.each(devices.outputs, function(i, d) {
				if (!d || !d.id) { return; }
				device_picker.append($('<option></option>').attr('value', d.id).text(d.label || d.id));
			});
			device_picker.data('roster', dsig);
		}
		if (device_picker[0] !== document.activeElement) { device_picker.val(devices.current || ''); }
	}
	else { device_picker.empty(); device_picker.data('roster', ''); }
	// Say whose hardware the second list is, and where these choices land.
	var where = section.find('[data-music-remote-device-where]');
	if (where.length) {
		if (entry && entry.key !== 'me' && entry.label) {
			where.text(jawnosT('Device on') + ' ' + entry.label).show();
		}
		else { where.text('').hide(); }
	}
	var note = section.find('[data-music-remote-sound-note]');
	if (note.length) {
		note.text(target ? jawnosT('Written on the machine you are controlling, not on this one.') : jawnosT('Written on this machine.'));
	}
}
function musicRemoteDeviceLoad(force) {
	var device_target = musicRemoteDeviceTarget();
	if (device_target === null) {
		music_remote_sound.devices = null;
		music_remote_sound.devices_for = null;
		music_remote_sound.devices_at = 0;
		musicRemoteSoundPaint();
		return;
	}
	if (!force && music_remote_sound.devices_for === device_target && music_remote_sound.devices
		&& (Date.now() - (music_remote_sound.devices_at || 0)) < 30000) {
		musicRemoteSoundPaint();
		return;
	}
	$.ajax({
		url: '/music/remote_devices',
		type: 'GET',
		dataType: 'json',
		cache: false,
		data: { target: device_target },
		success: function(r) {
			if (musicRemoteDeviceTarget() !== device_target) { return; }
			// A machine that cannot answer has no list to offer; remember that
			// rather than leaving an empty select up for a minute.
			if (!r || !r.ok) { r = { ok: 1, backend: '', outputs: [] }; }
			music_remote_sound.devices = r;
			music_remote_sound.devices_for = device_target;
			music_remote_sound.devices_at = Date.now();
			musicRemoteSoundPaint();
		},
		error: function() {
			if (musicRemoteDeviceTarget() !== device_target) { return; }
			music_remote_sound.devices = { ok: 1, backend: '', outputs: [] };
			music_remote_sound.devices_for = device_target;
			music_remote_sound.devices_at = Date.now();
			musicRemoteSoundPaint();
		}
	});
}
function musicRemoteSoundLoad(force) {
	var target = musicRemoteTarget();
	musicRemoteSoundPaint();
	if (force || music_remote_sound.outputs_target !== target || !music_remote_sound.outputs
		|| (Date.now() - (music_remote_sound.outputs_at || 0)) > 30000) {
		$.ajax({
			url: '/music/remote_outputs',
			type: 'GET',
			dataType: 'json',
			cache: false,
			data: { target: target },
			success: function(r) {
				if (!r || !r.ok || musicRemoteTarget() !== target) { return; }
				music_remote_sound.outputs = r;
				music_remote_sound.outputs_target = target;
				music_remote_sound.outputs_at = Date.now();
				musicRemoteSoundPaint();
				musicRemoteDeviceLoad(force);
			}
		});
	}
	else { musicRemoteDeviceLoad(force); }
}
// The view this machine was showing before it took on a peer's face. It rides
// sessionStorage as well as the page, so a reload while controlling still comes
// back to the person's own library when they choose This machine.
var music_remote_local_view = null;
function musicRemoteLocalViewSave() {
	if (music_remote_local_view) { return; }
	var view = {
		search: musicPick('#music_search').val() || '',
		library: musicPick('#music_library_select').val() || 'local',
		artists: [],
		albums: []
	};
	musicPick('.music_artist[active="yes"]').each(function() {
		view.artists.push({ artist: $(this).attr('artist'), path: $(this).attr('path') });
	});
	musicPick('.music_album[active="yes"]').each(function() {
		view.albums.push({ album: $(this).attr('album'), path: $(this).attr('path') });
	});
	music_remote_local_view = view;
	try { sessionStorage.setItem('music_remote_local_view', JSON.stringify(view)); } catch (e) {}
}
function musicRemoteLocalViewRead() {
	if (music_remote_local_view) { return music_remote_local_view; }
	try {
		var raw = sessionStorage.getItem('music_remote_local_view');
		if (raw) { return JSON.parse(raw); }
	} catch (e) {}
	return null;
}
function musicRemoteLocalViewRestore() {
	var view = musicRemoteLocalViewRead();
	music_remote_local_view = null;
	try { sessionStorage.removeItem('music_remote_local_view'); } catch (e) {}
	if (!view) { searchMusic({ library: 'local' }); return; }
	musicPick('#music_search').val(view.search || '');
	musicPick('.music_artist').attr('active', 'no');
	musicPick('.music_album').attr('active', 'no');
	$.each(view.artists || [], function(i, a) {
		musicPick('.music_artist').filter(function() {
			return $(this).attr('artist') === a.artist && $(this).attr('path') === a.path;
		}).attr('active', 'yes');
	});
	$.each(view.albums || [], function(i, a) {
		musicPick('.music_album').filter(function() {
			return $(this).attr('album') === a.album && $(this).attr('path') === a.path;
		}).attr('active', 'yes');
	});
	searchMusic({ library: view.library || 'local', search: view.search || '' });
}
function musicRemoteChoose(target) {
	target = target || '';
	// The panel's own chip says 'local'; the window has no target. Treating it
	// as a machine name put the local window into remote mode, hiding the video
	// controls and full screen while the local library was on screen.
	if (target === 'local') { target = ''; }
	var current = musicRemoteTarget();
	if (target === current) { return; }
	$.ajax({
		url: '/music/remote_target',
		type: 'POST',
		dataType: 'json',
		data: { target: target, scope: 'window' },
		success: function(r) {
			// A machine that left the roster is refused here, before the window
			// changes its face; the panel stays as it was and says why.
			if (!r || !r.ok) {
				if (typeof jawnosNotice == 'function') {
					jawnosNotice({ title: jawnosT('Remote Music'), message: (r && r.error) || jawnosT('That machine is not reachable.') });
				}
				return;
			}
			// the remoted library belonged to the machine just left, so forget it
			musicRemoteLibraryClear();
			if (!target) {
				musicPick('#music').attr('remote_target', '');
				musicRemoteSnapshotRestore();
				musicRemotePaint();
				musicRemoteLocalViewRestore();
				return;
			}
			// save this machine's own view before the host's lists replace it
			musicRemoteLocalViewSave();
			musicPick('#music').attr('remote_target', target);
			musicRemoteSnapshotSave();
			musicRemotePaint(1);
			// the peer's Music app is the thing being controlled: open it so the
			// first transport press has somewhere to land
			musicRemoteSend('open');
			// ask for the host's own window: its current queue, selected artists
			// and albums, and its search word. searchMusic swaps the lists in
			// place, so local playback is not touched.
			searchMusic({ library: target, remote_view: 1, keep_library: 1 });
		}
	});
}
function musicRemotePlayItem(item) {
	var file = item.attr('file') || '';
	if (!file) { return; }
	// One file, not a list: the host keeps its own queue when it already holds
	// this row. The mirrored queue rides along for the case it does not (a
	// closed window or another list on screen), so the row starts inside the
	// queue rather than alone and still advances at its end.
	var files = [];
	var origin = '';
	var mixed = false;
	if (typeof tree == 'object' && tree && tree.all_songs) {
		for (var i = 0; i < tree.all_songs.length; i++) {
			var entry = tree.all_songs[i];
			if (entry && entry.file) {
				files.push(entry.file);
				if (!entry.remote_uuid) { mixed = true; }
				else if (!origin) { origin = entry.remote_uuid; }
				else if (origin !== entry.remote_uuid) { mixed = true; }
			}
		}
	}
	musicRemoteApplyPlaying(musicKey(item), file);
	var data = { file: file };
	if (files.length) { data.files = JSON.stringify(files); data.same_order = 1; }
	// a remoted library's whole queue shares one origin; name it so the host
	// can open the queue from that peer when its own list is not holding the row
	if (files.length && !mixed && origin) { data.remote_uuid = origin; }
	musicRemoteSend('play_track', data);
}
// A track named from a controller. The host's queue is already on screen (or is
// the remembered queue an open rebuilds), so only the row is named; nothing is
// replaced and the history above it stays. When that queue does not hold the
// row, the controller's mirrored queue rides along and the window opens on it
// at the row, so the list still advances instead of stopping after one track.
var music_play_track_pending = '';
var music_play_track_queue = null;
var music_play_track_order = 0;
var music_play_track_origin = '';
function musicPlayTrack(file, files, same_order, remote_uuid) {
	file = String(file || '');
	if (!file) { return false; }
	if (musicTransportReady() && musicEntryByFile(file)) {
		music_play_track_pending = '';
		music_play_track_queue = null;
		music_play_track_origin = '';
		thisTrack(file);
		mediaMaker();
		musicWindowRaise();
		return true;
	}
	music_play_track_pending = file;
	music_play_track_queue = (files && files.length) ? files : null;
	music_play_track_order = same_order ? 1 : 0;
	music_play_track_origin = String(remote_uuid || '');
	if (!musicPick('#music').length && typeof musicToggle === 'function') { musicToggle(); }
	musicPlayTrackFlush();
	return true;
}
function musicPlayTrackFlush() {
	if (!music_play_track_pending || !musicTransportReady()) { return; }
	var file = music_play_track_pending;
	if (!musicEntryByFile(file)) {
		// the queue on screen no longer holds this row; open on the controller's
		// queue at it rather than doing nothing or starting it alone
		var files = music_play_track_queue;
		var order = music_play_track_order;
		var origin = music_play_track_origin;
		music_play_track_pending = '';
		music_play_track_queue = null;
		music_play_track_origin = '';
		if (files && files.length) { musicToggle(files, order, file, origin); return; }
		musicToggle([file], 1);
		return;
	}
	music_play_track_pending = '';
	music_play_track_queue = null;
	music_play_track_origin = '';
	thisTrack(file);
	mediaMaker();
	musicWindowRaise();
}
// A setting pushed onto this machine by the controller. It runs in this
// machine's own player, exactly as the panel would have done it here.
function musicSettingApply(setting, value) {
	setting = String(setting || '');
	if (setting == 'library') {
		// the host's own window now looks at the chosen library; a remote one
		// relays to that peer, so the host plays the remoted tracks
		searchMusic({ library: String(value || 'local') });
		return;
	}
	if (setting == 'normalize') {
		music_normalize = String(value || 'off');
		musicPick('#music').attr('normalize', music_normalize);
		musicPick('#music_normalize_select').val(music_normalize);
		musicNormalizeApply();
		return;
	}
	if (setting == 'crossfade') {
		var cf = parseFloat(value);
		if (isFinite(cf)) { music_crossfade = Math.max(0, Math.min(music_crossfade_max, cf)); }
		musicPick('#music').attr('crossfade', music_crossfade);
		musicPick('#music_crossfade').val(music_crossfade);
		musicPick('#music_crossfade_value').text((Math.round(music_crossfade * 10) / 10) + ' s');
		try {
			// leaving 0 hands the sound back to the element; 0 and a positive
			// crossfade both arm the decoded successor and the shared graph
			if (music_crossfade > 0 && typeof musicZero != 'undefined' && musicZero.on) { musicZeroStop(); }
			musicGaplessArm();
		} catch (e) {}
		return;
	}
	if (setting == 'gapless_episodes') {
		music_gapless_episodes = (String(value) == '1' || value === true) ? 1 : 0;
		musicGaplessEpisodesPaint();
		return;
	}
	if (setting == 'video') {
		var v = value;
		if (typeof v == 'string') { v = isJson(v) ? JSON.parse(v) : {}; }
		musicVideoSet(v || {});
		musicVideoPaint();
		musicVideoEnhanceApply();
		return;
	}
	if (setting == 'equalizer') {
		var eq = value;
		if (typeof eq == 'string') { eq = isJson(eq) ? JSON.parse(eq) : {}; }
		musicEqualizerFromEqualizer(eq || {});
		musicEqualizerApply();
		musicEqualizerPaint();
		return;
	}
	if (setting == 'audio_fx') {
		// The rack pushed by a controller or the Guide: keep the window's own
		// array, repaint the cards and let the engine-primary path take it now.
		var fx = value;
		if (typeof fx == 'string') { fx = isJson(fx) ? JSON.parse(fx) : []; }
		music_audio_fx = Array.isArray(fx) ? fx.filter(function(x) { return x && typeof x.name == 'string'; }) : [];
		musicAudioFxPaint();
		try { musicVideoMseAudioFx(); } catch (e) {}
		return;
	}
	if (setting == 'subtitles') {
		var subtitle_mode = musicSubtitleModeNormalise(value);
		musicSubtitlePaintSelect(subtitle_mode);
		musicPick('#music').attr('subtitle_mode', subtitle_mode);
		musicSubtitleApplyMode(subtitle_mode);
		return;
	}
}

// The player bar's one-second tick (seek, clock and title) is defined by the
// video include, whose script only runs when the window is first appended. A
// search now swaps the lists in place and a window refresh strips scripts, so
// the tick has to be re-armed from here; a tick that was cleared once stays dead
// and the next track plays with the seek bar at 0 and the previous title.
function musicBarIntervalArm() {
	if (typeof window.jawnosMusicBarInterval == 'function') { window.jawnosMusicBarInterval(); }
}

// The row a restore plays. The player cache names it by key first and file
// second. A rebuilt list can be missing that row - a version-bump reload that
// fell back to the default list, a search or a folder that excluded it - and
// mediaMaker loads tree.songs[0] whatever file it is handed, so the missing row
// used to restore the first episode in the list instead of the one playing.
// Insert the saved row at the head of the queue and describe it from the
// cache's own labels; the list after it is the one on screen.
function musicRestoreEntry(pd) {
	if (!pd || typeof pd != 'object') { return null; }
	var saved = pd.key ? musicEntryByKey(pd.key) : null;
	if (!saved && pd.file) { saved = musicEntryByFile(pd.file); }
	if (saved) { return saved; }
	if (!pd.file) { return null; }
	var stub = {
		key: pd.key || pd.file, file: pd.file, filename: pd.file,
		type: pd.type || 'video', song: pd.title || pd.file,
		display_track: pd.title || '', display_artist: pd.artist || '',
		display_album: pd.album || '', artist: pd.artist || '', album: pd.album || '',
		remote_uuid: pd.remote_uuid || '', duration: pd.duration || 0,
		info: { duration: pd.duration || 0 }, chapters: [], thumbs: [], probed: 0
	};
	if (typeof tree != 'object' || !tree) { return stub; }
	if (!Array.isArray(tree.songs)) { tree.songs = []; }
	if (!Array.isArray(tree.all_songs)) { tree.all_songs = []; }
	if (!tree.songs_by_key || typeof tree.songs_by_key != 'object') { tree.songs_by_key = {}; }
	tree.songs.unshift(stub);
	tree.all_songs.unshift(stub);
	tree.songs_by_key[stub.key] = stub;
	tree.songs_by_key[stub.file] = stub;
	return stub;
}

// Prefer the newer of the server player cache and this browser's last local
// backup. A version-bump restart can reload the page before a pause reaches the
// server; the server then restores an older "playing" state. The local copy is
// written by the same saver and carries `saved_at`, so a newer cache written on
// another machine still wins here.
function musicPlayerCacheChoose(server, local) {
	if (!server || typeof server != 'object') { return (local && typeof local == 'object') ? local : null; }
	if (!local || typeof local != 'object') { return server; }
	var server_at = Number(server.saved_at) || 0;
	var local_at = Number(local.saved_at) || 0;
	return (local_at > server_at) ? local : server;
}

async function musicInit(method) {
	// resolve this window and make its view state and player the working ones.
	// The opener (musicToggle) names the window it just made; a generic opener or
	// a restore leaves the new #music unmarked, which musicWindowResolve finds.
	// A page with no .wind keeps the legacy singleton.
	musicWindowBind(musicWindowPending || musicWindowResolve());
	musicWindowPending = '';
	var init_window = musicWindowCurrent;
	music_transport_window_ready = false;
	// hold every player-cache save until the saved track is restored below; a
	// save that beats the restore would write the first row at 0:00. The
	// watchdog reopens the gate if this init never reaches its end.
	music_player_loading = true;
	clearTimeout(music_player_loading_timer);
	music_player_loading_timer = setTimeout(function () {
		if (init_window) { musicWindowBind(init_window); }
		music_player_loading = false;
		music_player_loading_timer = 0;
		if (init_window) { var init_slot = musicWindowSlot(init_window); if (init_slot.player) { init_slot.player.transport.loadingTimer = 0; } }
	}, 20000);
	if (init_window) { var load_slot = musicWindowSlot(init_window); if (load_slot.player) { load_slot.player.transport.loadingTimer = music_player_loading_timer; } }
	// a re-render leaves the open drawer on the frame and a fresh hidden shell
	// in the contents; ask for the live one from here on (see musicConfigSheet)
	var audio_sheet = musicConfigSheet('music_audio_panel');
	// the saved list view (offset and top row) comes back with the player cache,
	// so the rows the person was looking at are mounted again on the next open
	var saved_view = null;
	// a search keeps the band (and its auto/manual state) that is on screen; a
	// fresh open starts from the default until a save or a drag says otherwise
	if (method != 'search') { musicShelfAuto = true; }
	treeMaker();
	// every open and every search leaves exactly one bar tick running
	musicBarIntervalArm();
	// the broadcast pill and the output pills follow the live stream, and a
	// search has just replaced the window markup they live in
	musicStreamPaint();
	// the drawers ship with their bars, so arm their drag once the window is up
	musicConfigDraggable();
	// the equalizer's saved curve and the panel's sliders
	musicEqualizerLoad();
	// The Audio drawer is fetched from this machine and is also where the saved
	// curve lives; fetch it once per opened window so a saved EQ is applied even
	// if the drawer is never opened.
	if (audio_sheet.length && !audio_sheet.children().length) { try { await musicAudioPanelLoad(false); } catch (e) {} }
	// The video setting decides the next MSE hello's audio path, and the hidden
	// #music_video_data can be older than a saved change (a cached shell, or a
	// page that was already open when another surface saved it). Read the
	// current value before the restored track opens its socket, so the hello
	// carries audio_engine when local_audio is Engine instead of pinning the
	// browser path from the markup.
	try { await musicVideoLoad(); } catch (e) {}
	if (init_window) { musicWindowBind(init_window); }
	if (method != 'search') {
		// a restored window comes back with the setting the server last saved;
		// a search re-render keeps the value already running in this page
		var normalize_attr = musicPick('#music').attr('normalize');
		if (normalize_attr) { music_normalize = normalize_attr; }
		var codec_attr = musicPick('#music').attr('stream_codec');
		if (codec_attr) { music_stream_codec = codec_attr; }
		var cross_attr = parseFloat(musicPick('#music').attr('crossfade'));
		var cross_from_window = isFinite(cross_attr);
		if (cross_from_window) { music_crossfade = Math.max(0, Math.min(music_crossfade_max, cross_attr)); }
		// not a silent start: restore the machine's own output level, or a track
		// that is already loaded plays back at the audio-handshake volume when the
		// app is re-opened
		musicVolumeApply();
		// a one-sided local output is a graph choice; a restored window must wear
		// it as soon as its context can run
		if (musicOutputChannel(mao['me']) == 'left' || musicOutputChannel(mao['me']) == 'right') {
			try { musicAudioGraph(); } catch (e) {}
		}
		// The bar follows the machine's own volume when the system exposes one (the
		// Master mixer on a desk, the music channel on Android). Ask once before the
		// player cache is read, so a saved app level is not laid over it, then keep
		// it in step while the window is up.
		try { await musicSystemVolumePoll(true); } catch (e) {}
		if (init_window) { musicWindowBind(init_window); }
		musicSystemVolumeWatch();
	}
	// The served window leaves #music_player_data empty on purpose (it is runtime
	// state; an older shell can still carry a frozen snapshot, and trusting that
	// restored the first track at 0:00 after a refresh). Fetch the live player
	// cache before restoring; a manager that cannot answer is covered by this
	// browser's own copy below. (The old $().load() here was async, so the read on
	// the next line always saw the frozen copy.)
	var jpd = musicPick('#music_player_data').text();
	if (method != 'search') {
		try {
			var fresh = await $.ajax({ url: '/manager/cache_get?app=music&context=player&json=yes', dataType: 'text' });
			if (init_window) { musicWindowBind(init_window); }
			if (isJson(fresh)) { jpd = fresh; musicPick('#music_player_data').text(jpd); }
		}
		catch (e) { /* keep the inlined copy if the fetch fails */ if (init_window) { musicWindowBind(init_window); } }
	}
	// The live read can fail outright: a version-bump reload often lands while the
	// manager is still coming up, and the served window leaves #music_player_data
	// empty on purpose (musicContentCache strips it), so there is nothing inlined
	// to fall back to. The restore was skipped, the window primed the first row of
	// the rebuilt list at 0:00, and the next save wrote that over the good cache.
	// This browser's own backup is then the only copy of what was playing.
	var pd = (method != 'search' && isJson(jpd) && jpd.trim() != 'null') ? JSON.parse(jpd) : null;
	if (method != 'search') {
		// A pause written while the manager was restarting may exist only in this
		// browser. Take the newer of the server cache and that local copy, so a
		// version-bump reload does not restore the older "playing" state.
		var local_pd = null;
		try { local_pd = JSON.parse(localStorage.getItem('music_play_backup') || 'null'); } catch (e) { local_pd = null; }
		pd = musicPlayerCacheChoose(pd, local_pd);
	}
	if (pd) {
		musicPick('#music_player_data').text(JSON.stringify(pd));
		// the level and mute the player was last left at; a cached near-zero is the
		// old autoplay-handshake value, so it is ignored. With the bar wired to the
		// system mixer the element itself stays at full gain - the system channel is
		// the level - so a saved app volume would otherwise attenuate twice.
		//
		// `app_volume` is this app's own gain. `volume` is the level the player
		// shows, which is the system level while the bar is wired; a cache written
		// while wired therefore carries the system level in `volume`, and restoring
		// that as the app gain attenuated twice - silent at a low system level. An
		// older cache has only `volume`; treat it as unity once rather than trust a
		// value that may be the system level.
		if (!musicSystemWired) {
			master_volume = (typeof pd.app_volume === 'number' && pd.app_volume >= 0.05) ? pd.app_volume : 1;
		}
		if (musicSystemWired) { master_volume = 1; }
		if (!music_normalize && pd.normalize) { music_normalize = pd.normalize; }
		// the player cache is live; the window shell can be a cached copy with an
		// older setting in its crossfade attribute
		var cross_pd = parseFloat(pd.crossfade);
		if (!cross_from_window && isFinite(cross_pd)) { music_crossfade = Math.max(0, Math.min(music_crossfade_max, cross_pd)); }
		music_gapless_episodes = pd.gapless_episodes ? 1 : 0;
		musicGaplessEpisodesPaint();
		music_muted = !!pd.muted;
		musicPick('#music_volume').val(musicVolumeLevel());
		updateMusicMuteIcon();
		musicVolumeApply();
		musicNormalizeApply();
		musicPick('#video').attr('theatre_mode', pd.theatre_mode);
		musicPick('#video').attr('type', pd.type);
		// the drawing the player was left on; musicVisualApply below puts it back
		musicVisual.mode = pd.visualization || 'none';

		// pick the saved track first, so thisTrack slices tree.songs and mediaMaker
		// then loads THAT track - mediaMaker reads tree.songs[0] and ignores the file
		// it is handed, so running it before this loaded the first track instead.
		// A window opened on a handed-over list (the guide's play, a folder's play)
		// must NOT bring the saved track back: the caller is about to start the list,
		// and the restore used to override it - that is how "watch Star Trek" played
		// whatever was last on. Volume, mute, theatre and layout still come back;
		// only the track does not.
		if (method != 'files') {
			musicPick('.music_file').removeClass('playing holla');
			// The saved key names the track that was playing, so it is preferred over
			// the saved file. The file can name a stranger: a cache written while a
			// search re-rendered the list under a player that kept going (before the
			// saver read the element), or one written by an older build. The key was
			// right in both, so this also repairs a cache that would otherwise restore
			// someone else's video at the old position.
			//
			// The queue is the manifest, so the restored track does not need its row
			// to be mounted: a track beyond the first window still resolves here.
			//
			// A rebuild can come back with no rows at all (a stale shelf selection,
			// a folder that is not reachable yet, a search that matched nothing) or
			// with a default list that does not hold the saved row (a version-bump
			// reload). The player cache still names the track that is playing, so
			// musicRestoreEntry puts that one row at the head of the queue instead of
			// restoring the list's first row: mediaMaker reads tree.songs[0].
			var saved_entry = musicRestoreEntry(pd);
			if (saved_entry) {
				tree.current_track = musicSongKey(saved_entry);
				thisTrack(saved_entry);
				musicTitleSet(saved_entry.display_track || saved_entry.song || '');
			}
			else {
				tree.current_track = pd.key || '';
			}
			musicApplyPlaying(tree.current_track);

			// a restored track beyond the first window was described from its path
			// only; fetch that one row before it starts so the bar, the theatre and
			// the appointment carry its real labels and chapters
			if (saved_entry && !saved_entry.probed && !saved_entry.archive) {
				await new Promise(function (resolve) { musicTrackEnrich(tree.current_track, function () { resolve(); }); });
				if (init_window) { musicWindowBind(init_window); }
			}

			var saved_file = saved_entry ? (saved_entry.file || '') : (pd.file || '');
			// A restore never starts on its own when the cache does not say it was
			// playing. A cache written before `state` existed, or one whose pause
			// never reached the server, is restored paused rather than playing.
			var restored_state = (pd.state == null) ? 0 : (Number(pd.state) ? 1 : 0);

			// only a saved track is restored: a first-ever open (no player cache) must
			// not start playing on its own
			if (saved_file) {
				// mediaMaker paints the theatre and then the full-screen dress, so
				// the choice is handed over before it runs; see
				// musicFullscreenRestoreApply.
				musicFullscreenRestorePending = !!pd.fullscreen;
				mediaMaker({ file: saved_file, currentTime: pd.currentTime, method: 'restore', timestamp: Date.now(), state: restored_state, });
				if (method != 'search') {
					tree.sound.currentTime = pd.currentTime;
				}
				tree.sound.state = restored_state;
				// a restored track outside the first window has no cover or chapters
				// yet; ask for the one row rather than trusting the DOM
				musicTrackEnrich(tree.current_track);
			}
		}
		musicPick('#music_player_data').text(JSON.stringify(pd));


		if (musicPick('#video').attr('type') == 'audio') {
			musicPick('#video').hide();
		}
		if (restored_state == 0 && method != 'search' && method != 'files') {
			tree.sound.pause();
		}
		if (pd.resizes && !musicPhoneLayout()) {
			// the saved height is the shelf band, not the box a stacked shelf wears:
			// a narrow window splits that band between the two shelves and the
			// container query owns their boxes, so take the measure from the save
			var saved = pd.resizes.music_albums || {};
			var band = parseFloat(saved.height) || 0;
			// A save from before the share has no marker: the old shipped 125 was the
			// default, so it follows the window like a save with auto=1. Any other
			// height is a band the person dragged, and is kept exactly as saved.
			musicShelfAuto = (saved.auto === undefined) ? (!band || band == 125) : (String(saved.auto) == '1');
			if (!musicShelfAuto && band > 0) { musicShelfPlace(band); }
			var artists_saved = pd.resizes.music_artists || {};
			musicPick('#music_artists').scrollTop(artists_saved.scrollTop || 0);
			musicPick('#music_albums').scrollTop(saved.scrollTop || 0);
		}
		// the view the list was left at; it is applied once the window is up, below
		saved_view = (pd.view && typeof pd.view == 'object') ? pd.view : null;
		// carry it while a hidden list cannot measure one of its own
		musicViewLast = saved_view;
		musicWindowSaveView(saved_view);
		playerCacheSaver();
		musicVisualApply();
	}
	// The shelves' band follows the window until the person drags it; a stacked
	// (narrow) window, which splits the band, still follows it as a whole.
	musicShelfAutoPlace();
	musicShelfWatch();
	// a window with no player cache still wears the setting from its markup
	musicNormalizeApply();

	// the rendered slice is a window over the queue: measure it, pad the rows
	// it hides and arm the scroll/resize watchers
	musicWindowInit(saved_view);
	musicFormatDurations(document);
	musicApplyPlaying(tree.current_track);
	// The include's own reveal is a move now (a mouseenter can be raised by the
	// bars sliding away; see its binding), so ask for that rather than for an
	// event it no longer answers.
	musicPick('#video').trigger('mousemove');
	setTimeout(function() {
		if (musicPick('#video').attr('type') != 'video') {
			musicPick('#video').hide();
		}
	},200);

	if (!musicPhoneLayout()) {
		musicPick('#music_artists, #music_albums').resizable({
			// height only: the shelves are halves of the window's width, and an east
			// drag would pin a pixel width that no longer fits once the window is
			// made slimmer
			handles: 's',
			start: function(p) {
			},
			resize: function(p,j) {
				// a dragged band is the person's own; the window no longer moves it
				musicShelfAuto = false;
				if (p.target.id == 'music_artists') {
					musicPick('#music_albums').height(j.size.height);
				}
				else if (p.target.id == 'music_albums') {
					musicPick('#music_artists').height(j.size.height);
				}
				// the new band width is what a narrow window will split
				musicPick('#music').css('--music-shelf-height', musicPick('#music_albums').height() + 'px');
				var newTop = (musicPick('#music_albums').height() + 100) + 'px';
				// the list's foot is already fixed, so its top is its whole height
				musicPick('#music_files').css({ 'top': newTop, 'height': 'auto' });
			},
			stop: function(p) { 
			}
		});
	}
	var mc = musicConfigSheet('music_configuration');
	if (mc.is(':visible')) { musicConfigFloat(mc); }
	// the video setting was read fresh above; this pass fills the remote list
	// before the Audio drawer is ever opened
	if (init_window) { musicWindowBind(init_window); }
	musicVideoMachinesLoad();
	musicRemotePaint();
	music_transport_window_ready = true;
	// the restore is done: open the gate and write the restored state on purpose,
	// so the next open starts from this track and position rather than whatever an
	// early save would have written. No caller reads the saver's return value.
	music_player_loading = false;
	clearTimeout(music_player_loading_timer);
	music_player_loading_timer = 0;
	if (init_window) { var done_slot = musicWindowSlot(init_window); if (done_slot.player) { done_slot.player.transport.loadingTimer = 0; } }
	// a search or a fresh open can leave a different queue on screen; prepare
	// the row that now follows the one playing
	if (musicWindowIsActive(init_window)) { try { musicGaplessArm(); } catch (e) {} }
	playerCacheSaver();
	musicTransportFlush();
	musicPlayTrackFlush();
}
// The file the player element is actually playing, read back out of its src.
// The cache used to save tree.songs[0] - the first row of the CURRENT list - and
// a search re-renders that list under a track that keeps playing, so after one
// the first row was a stranger while the element still held the old file. The
// next open then restored that stranger at the old track's position (3:12 of a
// song the person never chose). mediaMaker is the only writer of the src, so the
// track it set is the one to write down.
function playerCacheTrackFromSrc(src) {
	var hit = String(src || '').match(/[?&]track=([^&]*)/);
	if (!hit) { return ''; }
	try { return decodeURIComponent(hit[1]); } catch (e) { return hit[1]; }
}
function playerCacheFile() {
	var playing = playerCacheTrackFromSrc(tree.sound ? tree.sound.src : '');
	if (playing) { return playing; }
	// An engine-primary run parks #video blank, so its src names nothing. The run's
	// own file is the truth; falling back to tree.songs[0] wrote the first row of a
	// list that was rebuilt under the playing picture (a search, a version bump),
	// and the next restore then started that first episode.
	if (typeof music_video_mse !== 'undefined' && music_video_mse
		&& music_video_mse.active && music_video_mse.file) {
		return String(music_video_mse.file);
	}
	var entry = (typeof musicCurrentEntry === 'function') ? musicCurrentEntry() : null;
	if (entry && entry.file) { return entry.file; }
	return tree.songs[0] ? tree.songs[0].file : '';
}
// A pause must reach the server cache before a version-bump restart reloads the
// page. The once-a-second beat is too late when the manager is already down, and
// the next restore then played what the older cache said: playing.
function playerCachePauseSave() {
	if (typeof tree != 'object' || !tree) { return; }
	tree.cache_dirty = true;
	try { playerCacheSaver(undefined, true); } catch (e) {}
}
function playerCacheSaver(type, force) {
	// the server's one player cache follows the front window; each window's live
	// position and queue stay in its own slot (and its own window shell). A forced
	// save is a real transport, pause or seek change in the player that just moved,
	// so it still reaches the shared cache when another Music window is in front.
	if (typeof tree != 'object' || !tree) { return; }
	if (!force && typeof musicWindowIsActive == 'function' && !musicWindowIsActive(musicWindowCurrent)) { return; }
	// Nothing is written until musicInit has restored the saved track. An early
	// save (the once-a-second tick, pagehide, a close) would read the first row
	// of the list at 0:00 through playerCacheFile, and that is what the next open
	// restores. The gate opens at the end of musicInit, so this one guard covers
	// every caller; it runs before any computation or write.
	if (music_player_loading) { return; }
	// A window that never restored a player has no track at all: a version-bump
	// reload can restore its markup without running its init, or run the init
	// while the live read is unanswered. The list's first row is not a player
	// state, and saving it is what turned the next open into episode one at 0:00.
	if (!tree.current_track && !(tree.sound && tree.sound.src)
		&& !(typeof music_video_mse != 'undefined' && music_video_mse && music_video_mse.active)) { return; }
	var timestamp = Date.now();
	var jpd;
	// A track change, a pause or a page going away must not wait for the five
	// second throttle: closing the window soon after picking a track used to come
	// back to the previous track, at its beginning, because that was the last
	// thing written.
	if (force || tree.cache_dirty || timestamp - tree.lastCache >= 5000) {
		// An unlocked window is exempt from the cache: its grant dies with the
		// window, so a stored view could only be replayed somewhere it may no
		// longer list those tracks. Settle the throttle so the once-a-second
		// beat does not retry, and write nothing.
		if (musicUnlocked()) {
			tree.lastCache = timestamp;
			tree.cache_dirty = false;
			return;
		}
		var unlocked = 0;
		if (musicPick('#music').attr('unlock')) { unlocked = 1; }
		// The clock that owns the picture: the engine overlay in primary mode,
		// else the element. A parked #video is blank and always reports 0, which
		// is how an engine-primary reload used to forget its place.
		var clock_el = (typeof musicVideoClockEl == 'function') ? (musicVideoClockEl() || tree.sound) : tree.sound;
		var primary = !!(clock_el && clock_el !== tree.sound
			&& typeof music_video_mse != 'undefined' && music_video_mse.primary);
		// An engine-primary native run's parked overlay reports zero; the
		// jawn-audio master second is the position the next open must restore.
		var native_clock = (typeof musicNativeVideoClock == 'function') ? musicNativeVideoClock() : null;
		var at = native_clock ? native_clock.time
			: (clock_el ? clock_el.currentTime : tree.sound.currentTime);
		if (!primary && tree.sound.readyState < 1) {
			if (tree.sound.start_at == null) { tree.sound.start_at = at; }
			at = tree.sound.start_at;
		}
		else if (!primary) { tree.sound.start_at = null; }
		else if (!(at > 0)) {
			// The overlay exists but has not started, or a reset has parked its
			// clock at zero. Keep the last second it actually presented; the
			// requested start is only the fallback, because it can be an older
			// open at zero and would make the next reload restart the film.
			var known = (typeof music_video_mse != 'undefined' && music_video_mse)
				? (music_video_mse.playhead || 0) : 0;
			if (known > 0) { at = known; }
			else if (tree.sound.start_at != null) { at = tree.sound.start_at; }
		}
		// A gapless handoff runs the MSE clock through the next episode; the
		// saved position belongs to the file now playing (the queue already
		// advanced), so take the handoff offset off.
		var program = (typeof musicVideoProgramStart == 'function') ? musicVideoProgramStart() : 0;
		if (primary && program > 0) { at = Math.max(0, at - program); }
		// A live MSE overlay reports Infinity, so an engine-primary film's length
		// comes from the probe; a zero here left every controller and the taskbar
		// thinking the film had no length, and their seek refused.
		var duration = (typeof musicVideoDuration == 'function' && musicVideoDuration())
			|| ((clock_el && isFinite(clock_el.duration)) ? clock_el.duration
				: ((tree.sound.duration && isFinite(tree.sound.duration)) ? tree.sound.duration : 0));
		var state = primary ? (music_video_want_play ? 1 : 0) : tree.sound.state;
		var current_entry = (typeof musicCurrentEntry == 'function') ? musicCurrentEntry() : null;
		var playerData = { 
			key: tree.current_track, 
			saved_at: timestamp,
			'currentTime': at, 
			duration: duration,
			file: playerCacheFile(), 
			// the track's own label, so a controller names it as this window does;
			// a bare file would otherwise show its whole name
			title: current_entry ? (current_entry.display_track || current_entry.song || '') : '',
			// the artist and album the row shows, so a controller can name them too
			artist: current_entry ? (current_entry.display_artist || current_entry.artist || '') : '',
			album: current_entry ? (current_entry.display_album || current_entry.album || '') : '',
			// a track from a remoted library lives on that peer, not on this one
			remote_uuid: current_entry ? (current_entry.remote_uuid || '') : '',
			volume: musicVolumeLevel(),
			// this app's own gain, never the system level `volume` shows while the
			// bar is wired; the restore reads it so a mixer toggle cannot attenuate
			// the app twice
			app_volume: master_volume,
			muted: music_muted, 
			state: state, 
			// temporary diagnostic for the true-gapless splice; read from the
			// player cache by the listening harness
			zero: (typeof musicZero != 'undefined') ? {
				on: musicZero.on ? 1 : 0, armed: musicZero.armed ? 1 : 0,
				at: Math.round((musicZero.spliceAt || 0) * 1000) / 1000,
				st: Math.round((musicZero.start || 0) * 1000) / 1000,
				dur: Math.round((musicZero.duration || 0) * 100) / 100,
				ctx: (typeof musicVisual != 'undefined' && musicVisual && musicVisual.ctx) ? Math.round(musicVisual.ctx.currentTime * 1000) / 1000 : 0,
				ct: Math.round(((tree && tree.sound) ? tree.sound.currentTime : 0) * 1000) / 1000,
				d: Math.round(((tree && tree.sound) ? tree.sound.duration : 0) * 1000) / 1000,
				buf: (typeof musicBufferCross != 'undefined' && musicBufferCross.buffer) ? 1 : 0,
				load: (typeof musicBufferCross != 'undefined' && musicBufferCross.loading) ? 1 : 0
			} : null,
			theatre_mode: musicPick('#video').attr('theatre_mode'),
			// the person's full-screen choice, carried across a reload; see
			// musicFullscreenIntent. The live element is not the answer here: a
			// reload leaves fullscreen on the way out.
			fullscreen: musicFullscreenIntent ? 1 : 0,
			// What is actually on screen right now (browser top layer, the window
			// dress or the whole-glass window view), so a read-back cannot be
			// fooled by an intent written before a failed leave or enter.
			fullscreen_live: (musicPseudoFullscreen() || !!musicFullscreenElement()
				|| musicPick('#music').closest('.wind').hasClass('window_music_full')
				|| musicPick('#music').closest('.wind').hasClass('window_full_viewport')) ? 1 : 0,
			unlocked: unlocked,
			resizes: {
				music_albums: { bottom: musicPick('#music_albums').css('top'), height: musicShelfBand(), auto: musicShelfAuto ? 1 : 0 },
				music_artists: { bottom: musicPick('#music_artists').css('top'), height: musicShelfBand(), auto: musicShelfAuto ? 1 : 0 },
				music_files: { top: musicPick('#music_files').css('top'), height: musicPick('#music_files').height() }
			},
			// the slice and top row the person was looking at; applied on the next
			// open so the same rows come back without mounting the whole queue. A
			// save taken through a hidden list reuses the last honest view, since
			// the hidden rows have no heights and would name the wrong one.
			view: (musicViewOf() || musicViewLast),
			type: musicPick('#video').attr('type'),
			visualization: musicVisual.mode,
			normalize: music_normalize,
			crossfade: music_crossfade,
			gapless_episodes: music_gapless_episodes,
			method: 'playerCache',
			subtitle_mode: musicSubtitleMode()
		};
		jpd = JSON.stringify(playerData);
		// The same save, kept in this browser: a version-bump restart can reload the
		// page before the server write lands, and the server would restore the older
		// state. Written before the network attempt so a failed request still leaves
		// this copy; the restore takes whichever is newer (musicPlayerCacheChoose).
		try { localStorage.setItem('music_play_backup', jpd); } catch (e) {}


		if (type == 'ajax' || ws['music'].readyState != 1) {
			cacheSet({ 'app': 'music', 'context': 'player'}, playerData);
			musicContentCache(musicPick('#music').parent().html());
		}
		else {
			ws['music'].send(jpd);
		}
		musicPick('#music_player_data').text(jpd);
		tree.lastCache = timestamp;
		tree.cache_dirty = false;
	}
	return jpd;
}

// A track is identified by its file_uuid, or by its filename when the server has
// no uuid for it. The ordinal #track_N is a rendering detail: a search re-renders
// the list and renumbers every card, so anything that remembers a number starts
// pointing at whichever track now sits in that spot. Everything that has to
// survive a re-render keys the track instead.
function musicKey(el) {
	var n = $(el);
	return n.attr('file_uuid') || n.attr('file') || '';
}

function musicSongKey(song) {
	if (!song) { return ''; }
	return song.file_uuid || song.file || '';
}

function musicCardByKey(key) {
	var found = $();
	if (!key) { return found; }
	// filtered in JS rather than in a selector: a filename can carry quotes
	musicPick('.music_file').each(function () {
		if (musicKey(this) === key) { found = $(this); return false; }
	});
	return found;
}

// The whole ordered queue, parsed once per list. The server writes it as
// #music_queue_data beside the rendered slice; this is what the player reads,
// so scrolling a slice out of the DOM can never truncate or reorder the queue.
var musicManifestEl = null, musicManifestToken = null, musicManifestCache = null;
function musicManifestRead() {
	var el = musicEl('#music_queue_data') || (typeof musicScopedEl == 'function' ? musicScopedEl('music_queue_data') : document.getElementById('music_queue_data'));
	if (!el) { musicManifestEl = null; musicManifestToken = null; musicManifestCache = null; return null; }
	var token = el.getAttribute('token') || '';
	if (el === musicManifestEl && token === musicManifestToken) { return musicManifestCache; }
	var data = null;
	try { data = JSON.parse(el.textContent || '{}'); } catch (e) { data = null; }
	musicManifestEl = el;
	musicManifestToken = token;
	musicManifestCache = (data && Array.isArray(data.songs)) ? data : null;
	return musicManifestCache;
}

function musicEntryByKey(key) {
	if (!key || typeof tree != 'object' || !tree) { return null; }
	return (tree.songs_by_key && tree.songs_by_key[key]) || null;
}

function musicEntryByFile(file) {
	if (!file || typeof tree != 'object' || !tree || !tree.all_songs) { return null; }
	for (var i = 0; i < tree.all_songs.length; i++) {
		var entry = tree.all_songs[i];
		if (entry && (entry.file === file || entry.filename === file)) { return entry; }
	}
	return null;
}

// The track the player is on, from the manifest. The four things that used to
// read the .playing row (title, theatre cover, appointment, restore) ask this
// instead, so they keep working when the row is not mounted.
function musicCurrentEntry() {
	if (typeof tree != 'object' || !tree) { return null; }
	// a named current track that the queue no longer lists is not silently
	// swapped for the first row: the element is still playing the old file, and
	// naming the new first row would put a stranger's title in the bar
	if (tree.current_track) { return musicEntryByKey(tree.current_track); }
	return (tree.songs && tree.songs[0]) || null;
}

function musicMergeEntry(entry) {
	if (!entry || typeof entry != 'object') { return; }
	if (!entry.key) { entry.key = musicSongKey(entry); }
	if (typeof tree != 'object' || !tree || !tree.songs_by_key) { return; }
	var existing = tree.songs_by_key[entry.key];
	if (existing) { $.extend(existing, entry); }
	else { tree.songs_by_key[entry.key] = entry; }
}

function musicFormatDurations(root) {
	$(root || document).find('.file_duration').each(function(i,v) {
		if ($(v).attr('initialized') != 'yes') {
			$(v).text(numeral($(v).text()).format('00:00:00'));
			$(v).attr('initialized', 'yes');
		}
	});
}

function treeMaker() {
	var manifest = musicManifestRead();
	var entries = manifest ? manifest.songs : null;
	var files = musicPick('#files').find('.file');
	// only a tree this file built is worth carrying over: the manager keeps its
	// own global called tree, and reading it as if it were the player's crashed
	// the whole page before anything rendered
	var prev = (typeof tree == 'object' && tree && Array.isArray(tree.songs) && Array.isArray(tree.past_songs)) ? tree : null;
	// this window's own media element, never the first window's #video
	var sound = musicMediaEl();
	// The manifest cache hands back the same object until the list is re-rendered,
	// so its identity alone says the queue has not changed. Return before the
	// per-call walk of every song, the key copy and the signature join: a very
	// large library paid that linear cost on every treeMaker() call (each open,
	// search, play and restore) even though the queue was the same. A detail
	// panel open or a scroll never reaches this path either.
	if (prev && entries && prev.manifest_entries === entries) {
		prev.files = files;
		prev.sound = sound;
		if (musicWindowCurrent) { musicWindowSlot(musicWindowCurrent).player.tree = prev; }
		return prev;
	}
	var all = [];
	var by_key = {};
	if (entries) {
		// the manifest is the queue; the rendered slice is only a view of it
		$.each(entries, function (i, entry) {
			if (!entry || typeof entry != 'object') { return; }
			if (!entry.key) { entry.key = musicSongKey(entry); }
			if (!entry.file) { entry.file = entry.filename || ''; }
			if (!entry.info) { entry.info = {}; }
			all.push(entry);
			by_key[musicSongKey(entry)] = entry;
		});
	}
	else {
		// a shell from before the manifest (or a bare test page): read the cards
		files.each(function () {
			var card = $(this).closest('.music_file');
			// scoped to the card: the old global [file_uuid=...] query ran once per
			// file, which made building the list quadratic in the tracks on screen
			var json = card.find('.file_json').first().text();
			var info = isJson(json) ? JSON.parse(json) : undefined;
			var song = {
				file_uuid: $(this).attr('file_uuid'),
				encodedFile: encodeURI(this.textContent),
				file: this.textContent,
				type: $(this).attr('type'),
				app: $(this).attr('app'),
				remote_uuid: $(this).attr('remote_uuid'),
				computer_name: $(this).attr('computer_name'),
				colour: $(this).attr('colour'),
				info: info
			};
			all.push(song);
			by_key[musicSongKey(song)] = song;
		});
	}
	var keys = [];
	for (var k = 0; k < all.length; k++) { keys.push(musicSongKey(all[k])); }
	// A hash/join of the QUEUE keys, never of the mounted rows: a scroll swaps
	// the rendered slice without changing the queue, and a signature built from
	// the DOM would rebuild (and truncate) the queue on every scroll.
	var signature = keys.join('\u0001');
	var same_entries = prev && prev.manifest_entries === (entries || null) && prev.signature === signature;
	// The list only changes when it is re-rendered (a search, a crate change). Any
	// other call keeps what it already has: rebuilding threw the queue away on
	// every call, and that is why the position had to be remembered as a number in
	// the list rather than as the track itself.
	if (same_entries) {
		prev.files = files;
		prev.sound = sound;
		if (musicWindowCurrent) { musicWindowSlot(musicWindowCurrent).player.tree = prev; }
		return prev;
	}
	var queue = prev ? prev.songs.map(musicSongKey) : [];
	var past = prev ? prev.past_songs.map(musicSongKey) : [];
	var pick = function (list) {
		var out = [];
		$.each(list, function (i, k) { if (by_key[k]) { out.push(by_key[k]); } });
		return out;
	};
	// a queue whose tracks are still in the list survives the re-render; one whose
	// tracks have all gone (a search that excluded them) starts again from the top
	var songs = pick(queue);
	var past_songs = pick(past);
	if (songs.length == 0) { songs = all.slice(); past_songs = []; }
	tree = {
		files: files,
		songs: songs,
		past_songs: past_songs,
		all_songs: all,
		songs_by_key: by_key,
		signature: signature,
		manifest_entries: entries || null,
		manifest: !!manifest,
		seek: prev ? prev.seek : 0,
		song_id: prev ? prev.song_id : 0,
		current_track: prev ? prev.current_track : '',
		sound: sound,
		lastCache: prev ? prev.lastCache : 0
	};
	if (musicWindowCurrent) { musicWindowSlot(musicWindowCurrent).player.tree = tree; }
	musicFormatDurations(musicWindowWind()[0] || document);
	return tree;
}
treeMaker();

// --- the window over the queue -------------------------------------------------
// The server draws one slice of the ordered queue; this keeps the slice that is
// near the viewport mounted and asks /music/window for another when the person
// scrolls. The pitch is measured from the shortest closed row of the slice (list
// row or grid row) and held for that layout, so a wrapped title or an opened
// details panel cannot move the padding that stands in for the unmounted rest.
// The queue itself is the manifest, so replacing the DOM never changes what
// plays next.
// -----------------------------------------------------------------------------
// The per-window registry. Every Music window owns its player and view/scroll
// state here, keyed by the window id (`<div class="wind" id=...>`). The working
// variables (`tree`, `musicZero`, ...) stay the names the player code already
// uses; `musicWindowBind` swaps them to the slot the caller resolved before any
// entry point touches the player. The first window adopts the legacy singletons,
// so a one-window page behaves exactly as before; a later window gets its own
// copies. What remains shared is the device's audio policy and the one remote /
// LiveKit session (see the state map at the top of the file).
var musicWindows = {};
var musicWindowCurrent = '';
var musicWindowPending = '';
var musicWindowSeeded = false;
var musicWindowSeededPlayer = false;
var musicPlayerDefaults = null;
function musicWindowNewState() {
	return {
		el: null, scroller: null, layout: 'list', offset: 0, total: 0, limit: 60,
		baseTop: 0, baseBottom: 0, pitch: 0, gap: 0, columns: 1, measuredFor: '',
		seq: 0, busy: false, frame: 0, ro: null, restoreView: null
	};
}
function musicWindowSlot(id) {
	id = String(id || '');
	if (!Object.prototype.hasOwnProperty.call(musicWindows, id)) {
		musicWindows[id] = { id: id, state: null, viewLast: null, player: null, wind: null, music: null };
	}
	return musicWindows[id];
}
// A slot field that is assigned directly rather than through the working name.
// Timer ids are the one piece of state that is reassigned (not mutated), and a
// stale id would make the next clearInterval/clearTimeout miss the live timer.
function musicWindowStore(field, value) {
	if (!musicWindowCurrent) { return; }
	var slot = musicWindows[musicWindowCurrent];
	if (slot && slot.player) { slot.player[field] = value; }
}
// The `.wind` a call belongs to. The window id is unique for the page's life, so
// this is one of the few safe id lookups; every other query goes through
// musicPick and is scoped to this element.
function musicWindowWind(id) {
	id = String(id || musicWindowCurrent || '');
	var node = id ? document.getElementById(id) : null;
	if (node && node.nodeType && node.getAttribute && node.getAttribute('app') == 'music') { return $(node); }
	return $();
}
function musicWindowMusicRoot() {
	var $w = musicWindowWind();
	return $w.length ? $w.find('[id="music"]').first() : $();
}
// A lookup scoped to the window. Two windows repeat the same inner ids on
// purpose, so a bare #id is rewritten to an attribute selector and resolved
// inside the window element; jQuery's own #id path would take the first match
// in the document. With no window bound (module load, a bare test page) it
// behaves like the old document-wide $().
function musicPick(selector) {
	var $w = musicWindowWind();
	if (!$w.length) { return (typeof $ == 'function') ? $(selector) : $(); }
	var scoped = String(selector || '').replace(/#([A-Za-z0-9_\-]+)/g, '[id="$1"]');
	return $w.find(scoped);
}
function musicEl(selector) {
	var $e = musicPick(selector);
	return $e.length ? $e[0] : null;
}
// A scoped element by bare id (the form the old document.getElementById calls
// used). With a window bound a miss is a miss - it never falls through to a
// different window's element. With no window bound (module load, a bare test
// page) it keeps the document-wide behaviour.
function musicScopedEl(id) {
	id = String(id || '').replace(/^#/, '');
	var $e = musicPick('#' + id);
	if ($e.length) { return $e[0]; }
	return musicWindowCurrent ? null : document.getElementById(id);
}
// The element this window plays. Each window's template carries its own <video
// class="media_out">; a window without one gets its own element, never another
// window's. Returns the element and records it on this window's tree.
function musicMediaEl() {
	var $w = musicWindowWind();
	var current = (typeof tree == 'object' && tree && tree.sound) ? tree.sound : null;
	if (current && current.nodeType && $w.length && $.contains($w[0], current)) { return current; }
	var el = musicEl('#video') || musicEl('video.media_out');
	if (!el && $w.length) {
		el = document.createElement('video');
		el.className = 'media_out music_window_media';
		el.setAttribute('playsinline', '');
		el.setAttribute('webkit-playsinline', '');
		var host = $w.find('[id="music_theatre"]').first();
		if (!host.length) { host = $w.find('[id="music"]').first(); }
		if (host.length) { host.append(el); }
	}
	if (el && typeof tree == 'object' && tree) { tree.sound = el; }
	return el || null;
}
// Is this window's current #music a render that has not been bound yet? The
// element identity, not an attribute, is the truth: a stored shell can replay a
// stale mark, but a re-render always brings a new node.
function musicWindowIsFresh(id) {
	id = String(id || '');
	if (!id) { return false; }
	var w = document.getElementById(id);
	if (!w) { return false; }
	var el = $(w).find('[id="music"]').first()[0] || null;
	if (!el) { return false; }
	var slot = musicWindows[id];
	return !slot || !slot.music || slot.music[0] !== el;
}
// Resolve the window id from an element (its .wind ancestor), or, with no
// argument, from: the window that just opened, the newest window whose #music
// has not been initialised yet (a generic opener and a restore both land here),
// the window in focus, or the last Music window on the page.
function musicWindowResolve(el) {
	if (el === undefined) {
		if (musicWindowPending) { return String(musicWindowPending); }
		if (typeof $ == 'function') {
			var pick = '';
			$('.wind[app="music"]').each(function () {
				var id = String(this.id || this.getAttribute('data-window-id') || '');
				if (musicWindowIsFresh(id)) { pick = id; return false; }
			});
			if (pick) { return pick; }
		}
		if (musicWindowCurrent && document.getElementById(musicWindowCurrent)) { return String(musicWindowCurrent); }
		if (typeof $ != 'function') { return ''; }
		var $last = $('.wind[app="music"]').last();
		return $last.length ? String($last.attr('id') || $last.attr('data-window-id') || '') : '';
	}
	if (typeof $ != 'function') { return String(musicWindowCurrent || ''); }
	var $el = (el && el.jquery) ? el : $(el);
	if (!$el.length) { return String(musicWindowCurrent || ''); }
	var $w = $el.closest('.wind');
	return String($w.attr('id') || $w.attr('data-window-id') || musicWindowCurrent || '');
}
// Mark a window's current #music as initialised, so a later resolve picks the
// next fresh render rather than this one. A re-render brings a new #music with
// no marker, which is exactly what the resolver needs to land on.
function musicWindowMarkBound(id) {
	id = String(id || musicWindowCurrent || '');
	if (!id) { return; }
	var slot = musicWindowSlot(id);
	var w = document.getElementById(id);
	if (w) {
		slot.wind = w;
		slot.music = $(w).find('[id="music"]').first();
		slot.music.attr('data-music-bound', 'yes');
	}
}
// The Music window in front, for the one shared remote / LiveKit session and
// the engine-primary picture. A hidden desk keeps its element playing but does
// not take the shared remote stream.
function musicWindowFront() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="music"]').each(function () {
		var v = $(this);
		if (typeof jawnosWindowOnScreen == 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="music"]').last();
}
function musicWindowFrontId() {
	var $w = musicWindowFront();
	return $w.length ? String($w.attr('id') || '') : '';
}
function musicWindowIsActive(id) {
	id = String(id || musicWindowCurrent || '');
	var front = musicWindowFrontId();
	return !front || !id || front == id;
}
// Is any Music window still playing? The Android keepalive is page-wide, so a
// background window's pause or end must not stand it down while another one is
// still sounding.
function musicWindowAnyPlaying() {
	for (var k in musicWindows) {
		if (!Object.prototype.hasOwnProperty.call(musicWindows, k)) { continue; }
		var p = musicWindows[k] && musicWindows[k].player;
		var v = p && p.tree && p.tree.sound;
		if (v && !v.paused && !v.ended) { return true; }
	}
	return false;
}
// Stop one window's player without touching another's. The slot holds its own
// element and clocks; the only shared things it detaches are the source nodes it
// added to the page's audio graph. Used when a window closes (the element is
// about to leave the page).
function musicWindowStopPlayer(id) {
	id = String(id || '');
	var slot = musicWindows[id];
	if (!slot) { return; }
	var p = slot.player || null;
	if (p) {
		var sound = p.tree && p.tree.sound;
		if (sound) {
			// the handlers would advance/restart a queue for a window that is leaving
			try { sound.onended = null; sound.onerror = null; sound.onpause = null; sound.onplaying = null; sound.onloadedmetadata = null; } catch (e) {}
			try { sound.pause(); } catch (e) {}
			try { sound.removeAttribute('src'); sound.load(); } catch (e) {}
		}
		if (p.interval) { try { clearInterval(p.interval); } catch (e) {} p.interval = 0; }
		if (p.zero) {
			if (p.zero.timer) { try { clearTimeout(p.zero.timer); } catch (e) {} p.zero.timer = 0; }
			if (p.zero.startTimer) { try { clearTimeout(p.zero.startTimer); } catch (e) {} p.zero.startTimer = 0; }
			try { if (p.zero.source) p.zero.source.disconnect(); } catch (e) {}
			try { if (p.zero.pendingSource) p.zero.pendingSource.disconnect(); } catch (e) {}
			try { if (p.zero.gain) p.zero.gain.disconnect(); } catch (e) {}
			try { if (p.zero.pendingGain) p.zero.pendingGain.disconnect(); } catch (e) {}
			if (p.zero.clockEl && p.zero.clockEl !== (p.tree && p.tree.sound)) { try { p.zero.clockEl.pause(); } catch (e) {} }
		}
		if (p.ahead) {
			if (p.ahead.timer) { try { clearInterval(p.ahead.timer); } catch (e) {} p.ahead.timer = 0; }
			if (p.ahead.waitTimer) { try { clearTimeout(p.ahead.waitTimer); } catch (e) {} p.ahead.waitTimer = 0; }
			if (p.ahead.retryTimer) { try { clearTimeout(p.ahead.retryTimer); } catch (e) {} p.ahead.retryTimer = 0; }
			if (p.ahead.fadeTimer) { try { clearTimeout(p.ahead.fadeTimer); } catch (e) {} p.ahead.fadeTimer = 0; }
			try { if (p.ahead.el && p.ahead.el !== (p.tree && p.tree.sound)) p.ahead.el.pause(); } catch (e) {}
			try { if (p.ahead.chain && p.ahead.chain.gain) p.ahead.chain.gain.disconnect(); } catch (e) {}
		}
		if (p.gapless) {
			if (p.gapless.timer) { try { clearInterval(p.gapless.timer); } catch (e) {} p.gapless.timer = 0; }
			if (p.gapless.fadeTimer) { try { clearInterval(p.gapless.fadeTimer); } catch (e) {} p.gapless.fadeTimer = 0; }
			try { if (p.gapless.el && p.gapless.el !== (p.tree && p.tree.sound)) p.gapless.el.pause(); } catch (e) {}
			try { if (p.gapless.retiring) p.gapless.retiring.pause(); } catch (e) {}
		}
		if (p.bufferCross) {
			if (p.bufferCross.timer) { try { clearTimeout(p.bufferCross.timer); } catch (e) {} p.bufferCross.timer = 0; }
			if (p.bufferCross.promoteTimer) { try { clearTimeout(p.bufferCross.promoteTimer); } catch (e) {} p.bufferCross.promoteTimer = 0; }
			try { if (p.bufferCross.source) p.bufferCross.source.disconnect(); } catch (e) {}
			try { if (p.bufferCross.gain) p.bufferCross.gain.disconnect(); } catch (e) {}
			try { if (p.bufferCross.el && p.bufferCross.el !== (p.tree && p.tree.sound)) p.bufferCross.el.pause(); } catch (e) {}
		}
		if (p.subtitle && p.subtitle.overlayTimer) { try { clearInterval(p.subtitle.overlayTimer); } catch (e) {} p.subtitle.overlayTimer = 0; }
		var cap = p.capture || {};
		try { if (cap.sourceGain) cap.sourceGain.disconnect(); } catch (e) {}
		try { if (cap.source) cap.source.disconnect(); } catch (e) {}
		try { if (cap.retireSource) cap.retireSource.disconnect(); } catch (e) {}
		try { if (cap.retireGain) cap.retireGain.disconnect(); } catch (e) {}
		try { if (cap.overlaySource) cap.overlaySource.disconnect(); } catch (e) {}
		p.capture = { el: null, source: null, sourceGain: null, retireSource: null, retireGain: null, overlaySource: null, overlayEl: null };
	}
	delete musicWindows[id];
	if (music_remote_poll_win === id) {
		try { clearInterval(music_remote_poll_timer); } catch (e) {}
		music_remote_poll_timer = 0;
		try { clearInterval(music_remote_progress_timer); } catch (e) {}
		music_remote_progress_timer = 0;
		music_remote_poll_win = '';
	}
	if (musicWindowCurrent === id) { musicWindowCurrent = ''; }
}
// Interaction is the one signal every handler receives before it runs. Bind the
// window in the capture phase, so a delegated click/input/wheel handler in this
// file always reads its own player and its musicPick lookups are scoped to it.
function musicWindowEventBind(e) {
	var t = e && e.target;
	if (!t || !t.closest) { return; }
	var w = t.closest('.wind[app="music"]');
	if (!w) { return; }
	var id = String(w.id || w.getAttribute('data-window-id') || '');
	if (id && id !== musicWindowCurrent) { musicWindowBind(id); }
}
if (typeof document != 'undefined' && document.addEventListener) {
	['pointerdown', 'mousedown', 'touchstart', 'click', 'input', 'change', 'keydown', 'wheel', 'scroll'].forEach(function (type) {
		document.addEventListener(type, musicWindowEventBind, true);
	});
}
// A player object for a later window: its own queue, clocks, timers and
// element capture. The device's audio policy and the shared graph stay on
// musicVisual / musicShared; only the element-specific fields are per window.
function musicWindowNewPlayer() {
	var d = musicPlayerDefaults || {};
	var clone = function (obj) { return obj ? $.extend(true, {}, obj) : null; };
	return {
		tree: { files: null, songs: [], past_songs: [], all_songs: [], songs_by_key: {}, signature: '', manifest_entries: null, manifest: false, seek: 0, song_id: 0, current_track: '', sound: null, lastCache: 0 },
		zero: clone(d.zero), ahead: clone(d.ahead), gapless: clone(d.gapless), bufferCross: clone(d.bufferCross), picture: clone(d.picture), subtitle: clone(d.subtitle),
		seekTarget: null, seekRaf: 0, interval: 0,
		transport: { pending: [], timer: 0, waits: 0, ready: false, loading: false, loadingTimer: 0, playPending: '', playQueue: null, playOrder: 0, playOrigin: '' },
		fullscreen: { intent: false, restore: false, exitTimer: 0, asking: false, was: false },
		shelf: { auto: true, watcher: null, watchTimer: 0 },
		detail: { open: {}, cache: {}, pending: {} },
		chrome: { gestureAt: 0, moveAt: null },
		capture: { el: null, source: null, sourceGain: null, retireSource: null, retireGain: null, overlaySource: null, overlayEl: null }
	};
}
// The first window keeps the module's live globals (and so every existing
// single-window path and test), captured into a slot on the way in.
function musicWindowLegacyPlayer() {
	var visual = (typeof musicVisual != 'undefined') ? musicVisual : null;
	return {
		tree: (typeof tree != 'undefined') ? tree : null,
		zero: (typeof musicZero != 'undefined') ? musicZero : null,
		ahead: (typeof musicAhead != 'undefined') ? musicAhead : null,
		gapless: (typeof musicGapless != 'undefined') ? musicGapless : null,
		bufferCross: (typeof musicBufferCross != 'undefined') ? musicBufferCross : null,
		picture: (typeof musicPicture != 'undefined') ? musicPicture : null,
		subtitle: (typeof musicSubtitle != 'undefined') ? musicSubtitle : null,
		seekTarget: (typeof musicSeekTarget != 'undefined') ? musicSeekTarget : null,
		seekRaf: (typeof musicSeekRaf != 'undefined') ? musicSeekRaf : 0,
		interval: (typeof interval != 'undefined') ? interval : 0,
		transport: { pending: music_transport_pending, timer: music_transport_timer, waits: music_transport_waits, ready: music_transport_window_ready, loading: music_player_loading, loadingTimer: music_player_loading_timer, playPending: music_play_track_pending, playQueue: music_play_track_queue, playOrder: music_play_track_order, playOrigin: music_play_track_origin },
		fullscreen: { intent: musicFullscreenIntent, restore: musicFullscreenRestorePending, exitTimer: musicFullscreenExitTimer, asking: musicFullscreenAsking, was: musicWasFullscreen },
		shelf: { auto: musicShelfAuto, watcher: musicShelfWatcher, watchTimer: musicShelfWatchTimer },
		detail: { open: musicDetailOpen, cache: musicDetailCache, pending: musicDetailPending },
		chrome: { gestureAt: musicChromeGestureAt, moveAt: musicChromeMoveAt },
		capture: {
			el: visual ? visual.el : null, source: visual ? visual.source : null, sourceGain: visual ? visual.sourceGain : null,
			retireSource: visual ? visual.retireSource : null, retireGain: visual ? visual.retireGain : null,
			overlaySource: visual ? visual.overlaySource : null, overlayEl: visual ? visual.overlayEl : null
		}
	};
}
function musicWindowCapturePlayer(p) {
	if (!p) { return; }
	p.tree = (typeof tree != 'undefined') ? tree : p.tree;
	p.zero = (typeof musicZero != 'undefined') ? musicZero : p.zero;
	p.ahead = (typeof musicAhead != 'undefined') ? musicAhead : p.ahead;
	p.gapless = (typeof musicGapless != 'undefined') ? musicGapless : p.gapless;
	p.bufferCross = (typeof musicBufferCross != 'undefined') ? musicBufferCross : p.bufferCross;
	p.picture = (typeof musicPicture != 'undefined') ? musicPicture : p.picture;
	p.subtitle = (typeof musicSubtitle != 'undefined') ? musicSubtitle : p.subtitle;
	p.seekTarget = (typeof musicSeekTarget != 'undefined') ? musicSeekTarget : p.seekTarget;
	p.seekRaf = (typeof musicSeekRaf != 'undefined') ? musicSeekRaf : p.seekRaf;
	p.interval = (typeof interval != 'undefined') ? interval : p.interval;
	p.transport.pending = music_transport_pending;
	p.transport.timer = music_transport_timer;
	p.transport.waits = music_transport_waits;
	p.transport.ready = music_transport_window_ready;
	p.transport.loading = music_player_loading;
	p.transport.loadingTimer = music_player_loading_timer;
	p.transport.playPending = music_play_track_pending;
	p.transport.playQueue = music_play_track_queue;
	p.transport.playOrder = music_play_track_order;
	p.transport.playOrigin = music_play_track_origin;
	p.fullscreen.intent = musicFullscreenIntent;
	p.fullscreen.restore = musicFullscreenRestorePending;
	p.fullscreen.exitTimer = musicFullscreenExitTimer;
	p.fullscreen.asking = musicFullscreenAsking;
	p.fullscreen.was = musicWasFullscreen;
	p.shelf.auto = musicShelfAuto;
	p.shelf.watcher = musicShelfWatcher;
	p.shelf.watchTimer = musicShelfWatchTimer;
	p.detail.open = musicDetailOpen;
	p.detail.cache = musicDetailCache;
	p.detail.pending = musicDetailPending;
	p.chrome.gestureAt = musicChromeGestureAt;
	p.chrome.moveAt = musicChromeMoveAt;
	if (typeof musicVisual != 'undefined' && musicVisual) {
		p.capture.el = musicVisual.el;
		p.capture.source = musicVisual.source;
		p.capture.sourceGain = musicVisual.sourceGain;
		p.capture.retireSource = musicVisual.retireSource;
		p.capture.retireGain = musicVisual.retireGain;
		p.capture.overlaySource = musicVisual.overlaySource;
		p.capture.overlayEl = musicVisual.overlayEl;
	}
}
function musicWindowApplyPlayer(p) {
	if (!p) { return; }
	tree = (typeof p.tree != 'undefined') ? p.tree : tree;
	if (typeof p.zero != 'undefined' && p.zero) { musicZero = p.zero; }
	if (typeof p.ahead != 'undefined' && p.ahead) { musicAhead = p.ahead; }
	if (typeof p.gapless != 'undefined' && p.gapless) { musicGapless = p.gapless; }
	if (typeof p.bufferCross != 'undefined' && p.bufferCross) { musicBufferCross = p.bufferCross; }
	if (typeof p.picture != 'undefined' && p.picture) { musicPicture = p.picture; }
	if (typeof p.subtitle != 'undefined' && p.subtitle) { musicSubtitle = p.subtitle; }
	musicSeekTarget = p.seekTarget || null;
	musicSeekRaf = p.seekRaf || 0;
	interval = p.interval || 0;
	music_transport_pending = p.transport.pending;
	music_transport_timer = p.transport.timer;
	music_transport_waits = p.transport.waits;
	music_transport_window_ready = p.transport.ready;
	music_player_loading = p.transport.loading;
	music_player_loading_timer = p.transport.loadingTimer;
	music_play_track_pending = p.transport.playPending;
	music_play_track_queue = p.transport.playQueue;
	music_play_track_order = p.transport.playOrder;
	music_play_track_origin = p.transport.playOrigin;
	musicFullscreenIntent = p.fullscreen.intent;
	musicFullscreenRestorePending = p.fullscreen.restore;
	musicFullscreenExitTimer = p.fullscreen.exitTimer;
	musicFullscreenAsking = p.fullscreen.asking;
	musicWasFullscreen = p.fullscreen.was;
	musicShelfAuto = p.shelf.auto;
	musicShelfWatcher = p.shelf.watcher;
	musicShelfWatchTimer = p.shelf.watchTimer;
	musicDetailOpen = p.detail.open;
	musicDetailCache = p.detail.cache;
	musicDetailPending = p.detail.pending;
	musicChromeGestureAt = p.chrome.gestureAt;
	musicChromeMoveAt = p.chrome.moveAt;
	if (typeof musicVisual != 'undefined' && musicVisual) {
		musicVisual.el = p.capture.el;
		musicVisual.source = p.capture.source;
		musicVisual.sourceGain = p.capture.sourceGain;
		musicVisual.retireSource = p.capture.retireSource;
		musicVisual.retireGain = p.capture.retireGain;
		musicVisual.overlaySource = p.capture.overlaySource;
		musicVisual.overlayEl = p.capture.overlayEl;
	}
}
// Point the working state at one window. The first window adopts the legacy
// singletons; a later window gets fresh copies so its queue, position and
// clocks never overwrite the first's.
function musicWindowBind(id) {
	id = String(id || '');
	var prev = musicWindowCurrent;
	// Already this window: the working names point at its slot, and re-applying
	// them would overwrite a timer id or an array that code just reassigned.
	if (id && prev === id) {
		musicWindowMarkBound(id);
		return musicWindows[id] || null;
	}
	if (prev && musicWindows[prev] && musicWindows[prev].player) {
		musicWindowCapturePlayer(musicWindows[prev].player);
	}
	musicWindowCurrent = id;
	if (!id) { return null; }
	var slot = musicWindowSlot(id);
	if (!slot.state) {
		if (!musicWindowSeeded) { slot.state = musicWindowState; musicWindowSeeded = true; }
		else { slot.state = musicWindowNewState(); }
	}
	if (!slot.player) {
		if (!musicWindowSeededPlayer) { slot.player = musicWindowLegacyPlayer(); musicWindowSeededPlayer = true; }
		else { slot.player = musicWindowNewPlayer(); }
	}
	musicWindowState = slot.state;
	musicViewLast = slot.viewLast || null;
	musicWindowApplyPlayer(slot.player);
	musicWindowMarkBound(id);
	return slot;
}
// Record the view against the window it was measured in.
function musicWindowSaveView(view) {
	if (!musicWindowCurrent) { return; }
	musicWindowSlot(musicWindowCurrent).viewLast = view || null;
}
musicShared.stream = musicStream;
musicShared.remote = music_remote_state;
musicShared.video = music_video;
musicShared.settings = music_equalizer;
var musicWindowState = {
	el: null, scroller: null, layout: 'list', offset: 0, total: 0, limit: 60,
	baseTop: 0, baseBottom: 0, pitch: 0, gap: 0, columns: 1, measuredFor: '',
	rows: null, rowGap: 0, rowChrome: 0, place: null,
	seq: 0, busy: false, frame: 0, ro: null, restoreView: null
};
// The last list view measured while the list was really on screen. The theatre
// hides #music_library, and a hidden list has no rows to measure: every rect is
// zero, so the "top row" reads as the last mounted row and a save taken there
// would point the next open at the bottom of a slice. Keep the last honest view
// instead, and never let a hidden save overwrite it.
var musicViewLast = null;
// The player's full screen across a reload. A browser will not re-enter its
// top layer without a press, so the choice is carried in the player cache and
// a restored full screen wears music.css's `music_fullscreen` dress (and its
// window's `window_music_full`) until a press asks for the real thing. The
// intent, not the live element, is what the cache writes: reloading leaves
// fullscreen on the way out, and that leave must not erase the choice.
var musicFullscreenIntent = false;
var musicFullscreenRestorePending = false;
var musicFullscreenExitTimer = 0;
var musicFullscreenAsking = false;
var musicWasFullscreen = false;
// Is there a list on screen to measure? A display:none ancestor (the theatre,
// a minimised window) gives the scroller no height, so its rows cannot be
// measured and a sync would request a slice around a row that is not the one at
// the top. The ResizeObserver fires again when the list is shown.
function musicWindowShown() {
	var s = musicWindowState;
	return !!(s && s.scroller && s.scroller.clientHeight > 0);
}

// --- the window's arithmetic --------------------------------------------------
// [[music-window-math]]
// The pitch sizes the padding over rows that are NOT mounted, so it must be one
// stable number: the shortest row with no details panel open, plus the gap
// between rows. A wrapped title or an opened panel makes its own row taller,
// and neither may move every unmounted row's share of the scroll height. A row
// height of 0 means "not a baseline row" (a panel is open somewhere in it).
// Pure, so a test can hand it plain numbers instead of a layout engine.
function musicWindowPitch(rows, gap) {
	var best = 0;
	for (var i = 0; i < rows.length; i++) {
		var h = rows[i];
		if (!(h > 0)) { continue; }
		if (!(best > 0) || h < best) { best = h; }
	}
	if (!(best > 0)) { return 0; }
	return best + (gap > 0 ? gap : 0);
}

// The slice a saved list view asks for. The offset is clamped to a real row and
// snapped down to a grid row's first column, and the end is clamped to the queue
// and rounded up to a whole row. Pure, so a test can hand it plain numbers.
function musicViewWindow(saved, total, limit, columns) {
	saved = saved || {};
	total = Math.floor(Number(total) || 0);
	if (total < 0) { total = 0; }
	limit = Math.floor(Number(limit) || 0);
	if (!(limit > 0)) { limit = 60; }
	columns = Math.floor(Number(columns) || 0);
	if (!(columns > 1)) { columns = 1; }
	var offset = Math.floor(Number(saved.offset) || 0);
	if (!isFinite(offset) || offset < 0) { offset = 0; }
	var max_offset = Math.max(0, total - 1);
	if (offset > max_offset) { offset = max_offset; }
	if (columns > 1) { offset = Math.floor(offset / columns) * columns; }
	var end = Math.min(total, offset + limit);
	if (columns > 1) { end = Math.min(total, Math.ceil(end / columns) * columns); }
	return { offset: offset, start: offset, end: end };
}

// The mounted row at the top of the viewport: the first card whose bottom is
// below the viewport's top edge. `bottomAt(i)` is that card's bottom in the
// scroller's own coordinates; `guess` is the pitch-based estimate, so a scroll
// only touches the cards around it. Mixed row heights are the normal case, so
// this reads the real edges rather than dividing scrollTop by a pitch.
function musicWindowRowAt(count, bottomAt, topY, guess) {
	if (!count) { return 0; }
	guess = Math.floor(guess || 0);
	if (guess < 0) { guess = 0; }
	if (guess > count - 1) { guess = count - 1; }
	var i = guess;
	while (i > 0 && bottomAt(i - 1) > topY + 1) { i--; }
	while (i < count - 1 && !(bottomAt(i) > topY + 1)) { i++; }
	return i;
}
// [[/music-window-math]]

// ---- the salon icons grid -------------------------------------------------
// Every card's picture keeps its own width/height ratio and each row fills the
// window, with rows aimed at different heights so covers hang at varied sizes
// (a salon/scatter wall instead of uniform blocks). The ratios come from the
// manifest (a probed video's facts, a square cover or montage tile otherwise)
// and the row breaks are worked out for the whole queue once, so the scroll
// padding and the mounted slice agree.
var MUSIC_GRID_TARGET = 160;

function musicEntryRatio(entry) {
	if (!entry) { return 1; }
	if (entry.montage) { return 1; }
	var info = entry.info || {};
	var w = parseFloat(info.width);
	var h = parseFloat(info.height);
	if (w > 0 && h > 0) { return w / h; }
	return (entry.type === 'video') ? (16 / 9) : 1;
}

function musicRowAt(s, index) {
	var rows = s && s.rows;
	if (!rows || !rows.length) { return -1; }
	var lo = 0, hi = rows.length - 1;
	while (lo <= hi) {
		var mid = (lo + hi) >> 1;
		if (index < rows[mid].start) { hi = mid - 1; }
		else if (index >= rows[mid].end) { lo = mid + 1; }
		else { return mid; }
	}
	return Math.max(0, Math.min(rows.length - 1, lo));
}

function musicRowStart(s, index) {
	var r = musicRowAt(s, index);
	return (r >= 0) ? s.rows[r].start : Math.max(0, index);
}

function musicRowEnd(s, index) {
	var rows = s && s.rows;
	if (!rows || !rows.length) { return Math.max(0, index); }
	if (index <= 0) { return 0; }
	var r = musicRowAt(s, index - 1);
	return (r >= 0) ? rows[r].end : index;
}

function musicGridLayout() {
	var s = musicWindowState, el = s.el;
	if (!el || s.layout !== 'grid' || !el.classList.contains('music_grid')) { s.rows = null; return; }
	if (typeof musicPhoneLayout == 'function' && musicPhoneLayout()) { s.rows = null; return; }
	var manifest = (typeof musicManifestRead == 'function') ? musicManifestRead() : null;
	if (!manifest || !Array.isArray(manifest.songs)) { s.rows = null; return; }
	var width = el.clientWidth || 0;
	if (!(width > 0)) { return; }
	var style = getComputedStyle(el);
	var pad = (parseFloat(style.paddingLeft) || 0) + (parseFloat(style.paddingRight) || 0);
	var gap = parseFloat(style.columnGap) || parseFloat(style.gap) || 0;
	var avail = width - pad;
	if (!(avail > 0)) { return; }
	var card = el.querySelector('.music_track');
	var cs = card ? getComputedStyle(card) : null;
	var extra = cs ? ((parseFloat(cs.paddingLeft) || 0) + (parseFloat(cs.paddingRight) || 0) + (parseFloat(cs.borderLeftWidth) || 0) + (parseFloat(cs.borderRightWidth) || 0)) : 18;
	// A Music window opened before the stylesheet changed (or a page that
	// cached the old grid columns) still lays out as rows: the flex dress goes
	// inline on the wall itself.
	el.style.display = 'flex';
	el.style.flexWrap = 'wrap';
	el.style.alignItems = 'flex-start';
	el.style.alignContent = 'flex-start';
	if (gap > 0) { el.style.gap = gap + 'px'; }
	var songs = manifest.songs;
	var ratios = [];
	for (var i = 0; i < songs.length; i++) { ratios.push(musicEntryRatio(songs[i])); }
	var flat = jawnosSalonRows(ratios, avail, MUSIC_GRID_TARGET, gap, extra);
	var rows = [];
	var place = [];
	for (var r = 0; r < flat.length; r++) {
		var row = flat[r];
		var first = row.items.length ? row.items[0].index : 0;
		var last = row.items.length ? row.items[row.items.length - 1].index : first;
		rows.push({ start: first, end: last + 1, height: row.height });
		for (var k = 0; k < row.items.length; k++) {
			place[row.items[k].index] = { width: row.items[k].width, height: row.height };
		}
	}
	s.rows = rows;
	s.rowGap = gap;
	s.rowExtra = extra;
	s.place = place;
	var cards = el.querySelectorAll('.music_track');
	for (var c = 0; c < cards.length; c++) {
		var p = place[s.offset + c];
		if (!p) { continue; }
		cards[c].style.width = p.width + 'px';
		var art = cards[c].querySelector('.music_track_art');
		if (art) { art.style.height = p.height + 'px'; }
	}
}

function musicWindowInit(restore) {
	// A ready handler may reach here before musicInit has resolved a window.
	// Prefer the already-bound window when its #music carries our mark (musicInit
	// binds and marks first); otherwise take the newest unmarked render. Then the
	// list and scroller are looked up inside that window, never another one.
	var win_id = '';
	if (musicWindowCurrent && !musicWindowIsFresh(musicWindowCurrent)) { win_id = musicWindowCurrent; }
	if (!win_id) { win_id = musicWindowResolve(); }
	musicWindowBind(win_id || musicWindowCurrent);
	var el = (typeof musicScopedEl == 'function' ? musicScopedEl('music_window') : document.getElementById('music_window'));
	var s = musicWindowState;
	if (!el) { s.el = null; return; }
	s.el = el;
	s.scroller = (typeof musicScopedEl == 'function' ? musicScopedEl('music_files') : document.getElementById('music_files')) || null;
	// scroll does not bubble, so bind the scroller itself. musicInit runs after
	// every search has replaced #music_files, so this is re-armed on the new one.
	if (s.scroller) {
		var scroll_win = musicWindowCurrent;
		$(s.scroller).off('scroll.musicwindow').on('scroll.musicwindow', function () {
			if (scroll_win) { musicWindowBind(scroll_win); }
			musicWindowSchedule();
		});
	}
	s.layout = el.classList.contains('music_grid') ? 'grid' : 'list';
	s.offset = parseInt(el.getAttribute('data-offset') || '0', 10) || 0;
	s.total = parseInt(el.getAttribute('data-total') || '0', 10) || 0;
	s.limit = parseInt(el.getAttribute('data-limit') || '60', 10) || 60;
	s.busy = false;
	// a fresh init (an open, a search, a ready handler) owns the window now; a
	// view deferred by an earlier init must not be applied to this list
	s.restoreView = null;
	s.seq++;
	// the base padding belongs to the stylesheet; the window adds scroll height
	// to it, so put the stylesheet's own value back before measuring it
	el.style.paddingTop = '';
	el.style.paddingBottom = '';
	s.baseTop = parseFloat(getComputedStyle(el).paddingTop) || 0;
	s.baseBottom = parseFloat(getComputedStyle(el).paddingBottom) || 0;
	musicWindowMeasure();
	musicWindowApply();
	musicApplyRowState();
	// A saved view is clamped through musicViewWindow and dropped when its queue
	// token names a different list, so only this window's own rows come back. It
	// is applied before the empty-slice fallback, which would otherwise ask for
	// the top of the list and lose the place the person left. A restore while the
	// list is hidden (the theatre) cannot measure or align its rows, so the view
	// waits for the sync that runs when the library is shown.
	var restored = false;
	if (restore) {
		var view = musicViewPending(restore);
		if (view) {
			if (s.rows && s.rows.length) {
				view.offset = musicRowStart(s, Math.min(view.offset, Math.max(0, s.total - 1)));
			}
			if (!musicWindowShown()) {
				s.restoreView = view;
			}
			else if (s.offset === view.offset && el.querySelector('.music_track')) {
				musicViewAlign(view);
			}
			else {
				musicWindowFetch(view.offset, Math.min(s.total, view.offset + s.limit), true, function () {
					// a cursor or scroll that superseded the restore owns the view now
					if (musicWindowState.offset === view.offset) {
						musicViewAlign(view);
						playerCacheSaver(undefined, true);
					}
				});
			}
			restored = true;
		}
	}
	// a cached shell can arrive with the manifest but no slice (a save taken
	// while scrolled); ask for the first window it should have carried
	if (!restored && s.total > 0 && !el.querySelector('.music_track')) {
		musicWindowFetch(0, Math.min(s.total, s.limit), true);
	}
	if (s.ro) { s.ro.disconnect(); s.ro = null; }
	if (typeof ResizeObserver == 'function') {
		var measure_win = musicWindowCurrent;
		s.ro = new ResizeObserver(function () {
			if (measure_win) { musicWindowBind(measure_win); }
			musicWindowMeasure();
			musicWindowApply();
			musicWindowSchedule();
		});
		if (s.scroller) { s.ro.observe(s.scroller); }
		var music = (typeof musicScopedEl == 'function' ? musicScopedEl('music') : document.getElementById('music'));
		if (music) { s.ro.observe(music); }
	}
}

function musicWindowMeasure() {
	var s = musicWindowState, el = s.el;
	if (!el) { return; }
	musicGridLayout();
	var cards = el.querySelectorAll('.music_track');
	var style = getComputedStyle(el);
	s.gap = parseFloat(style.rowGap || style.gap) || 0;
	s.columns = 1;
	if (s.layout == 'grid') {
		var cols = (style.gridTemplateColumns || '').split(' ').filter(function (v) { return v && v != 'none'; });
		s.columns = Math.max(1, cols.length);
		// computed columns can be unhelpful while the window is hidden; the
		// first row's distinct left edges are the same answer
		if (s.columns < 2 && cards.length > 1) {
			var left = Math.round(cards[0].getBoundingClientRect().left);
			var n = 1;
			for (var c = 1; c < cards.length; c++) {
				var next = Math.round(cards[c].getBoundingClientRect().left);
				if (next <= left) { break; }
				left = next; n++;
			}
			s.columns = Math.max(1, n);
		}
	}
	// Measure only rows with no details panel open, and take the shortest of
	// them. An open panel (or a wrapped title) stretches the row it is on, and
	// measuring that row is what used to change the pitch: with a slice mounted
	// at offset 500, a few pixels on the first card moved the padding by
	// thousands. In a grid, a row is open if any card in it is, because the
	// whole row stretches with it.
	var rows = [];
	for (var base = 0; base < cards.length; base += s.columns) {
		var row_open = false;
		var row_h = 0;
		for (var c = 0; c < s.columns && base + c < cards.length; c++) {
			var card = cards[base + c];
			if (card.classList.contains('music_window_open')) { row_open = true; break; }
			var h = card.getBoundingClientRect().height;
			if (h > row_h) { row_h = h; }
		}
		rows.push(row_open ? 0 : row_h);
	}
	var candidate = musicWindowPitch(rows, s.gap);
	// A content change (a title rewrapping, a panel opening) reflows the mounted
	// rows, but it does not change the row the stylesheet draws. Keep the pitch
	// already measured until the layout itself moves - the window's width, the
	// number of columns, or the gap - so a resize re-measures and a panel does
	// not. The ResizeObserver fires when a scrollbar appears, which used to be
	// enough to re-measure through an open panel and resize every padding above.
	var width = el.clientWidth || 0;
	// the phone dresses the same card as a tighter row, so its switch is part of
	// the layout the pitch belongs to
	var music = (typeof musicScopedEl == 'function' ? musicScopedEl('music') : document.getElementById('music'));
	var phone = (music && music.getAttribute('phone_layout')) || '';
	var signature = s.layout + '|' + s.columns + '|' + Math.round(s.gap * 100) + '|' + width + '|' + phone;
	if (signature !== s.measuredFor) {
		if (candidate > 0) { s.pitch = candidate; s.measuredFor = signature; }
		else if (!(s.pitch > 0)) { s.pitch = (s.layout == 'grid') ? 190 : 74; s.measuredFor = signature; }
		// a signature change with no closed row keeps the old pitch and leaves
		// measuredFor alone, so the next measurement that sees a closed row wins
	}
	else if (!(s.pitch > 0) && candidate > 0) { s.pitch = candidate; }
	if (!(s.pitch > 0)) { s.pitch = (s.layout == 'grid') ? 190 : 74; }
	if (s.layout == 'grid' && s.rows && s.rows.length) {
		var chrome_sum = 0, chrome_n = 0;
		for (var m = 0; m < cards.length; m++) {
			var m_art = cards[m].querySelector('.music_track_art');
			if (!m_art) { continue; }
			var ch = cards[m].getBoundingClientRect().height - m_art.getBoundingClientRect().height;
			if (ch > 0) { chrome_sum += ch; chrome_n++; }
		}
		if (chrome_n) { s.rowChrome = chrome_sum / chrome_n; }
	}
}

function musicWindowApply() {
	var s = musicWindowState, el = s.el;
	if (!el || !(s.pitch > 0)) { return; }
	var mounted = el.querySelectorAll('.music_track').length;
	var before = Math.max(0, s.offset);
	var after = Math.max(0, s.total - s.offset - mounted);
	if (s.layout == 'grid' && s.rows && s.rows.length) {
		var row_gap = s.rowGap || 0;
		var chrome = s.rowChrome || 0;
		var top_pad = 0, bottom_pad = 0;
		for (var gi = 0; gi < s.rows.length; gi++) {
			var grow = s.rows[gi];
			if (grow.end <= s.offset) { top_pad += grow.height + chrome + row_gap; }
			else if (grow.start >= s.offset + mounted) { bottom_pad += grow.height + chrome + row_gap; }
		}
		el.style.paddingTop = (s.baseTop + top_pad) + 'px';
		el.style.paddingBottom = (s.baseBottom + bottom_pad) + 'px';
		return;
	}
	// The pitch is the one stable row height measured above; sync reads the
	// mounted cards' real edges. They cannot disagree about which row is at the
	// top: this padding sets where the slice starts, and sync reads the cards from
	// there. The padding only stands in for the rows that are not mounted.
	// a grid row holds `columns` cards, so the padding is in rows, not items;
	// a slice is always snapped to a row boundary (see musicWindowFetch)
	var before_rows = Math.floor(before / s.columns);
	var after_rows = Math.ceil(after / s.columns);
	el.style.paddingTop = (s.baseTop + before_rows * s.pitch) + 'px';
	el.style.paddingBottom = (s.baseBottom + after_rows * s.pitch) + 'px';
}

function musicWindowSchedule() {
	var s = musicWindowState;
	if (s.frame) { return; }
	var raf = window.requestAnimationFrame || function (fn) { return setTimeout(fn, 16); };
	var scheduled_in = musicWindowCurrent;
	s.frame = raf(function () {
		if (scheduled_in) { musicWindowBind(scheduled_in); }
		var st = musicWindowState;
		if (st) { st.frame = 0; }
		musicWindowSync();
	});
}

// How many rows the scroller shows at once. The sync and a re-fetch must
// agree on the same lead, so both read this one helper.
function musicWindowVisible() {
	var s = musicWindowState;
	if (!s.scroller || !(s.pitch > 0)) { return 10; }
	return Math.max(1, Math.ceil(s.scroller.clientHeight / s.pitch) + 1);
}

// True when the row the person was reading is mounted by the slice that just
// arrived. A row outside it means they scrolled past the request while it was
// out, so drawing that answer would move the view under them.
function musicWindowAnchorCovered(anchor, start, end) {
	return !!(anchor && typeof anchor === 'object' && isFinite(anchor.index)
		&& start <= anchor.index && anchor.index < end);
}

function musicWindowSync() {
	var s = musicWindowState;
	// a hidden list (the theatre, a minimised window) has no heights to read, so
	// its rows cannot say which one is at the top. A sync there used to name the
	// last mounted row, shrink the slice to a few rows, and then fetch a real
	// window the moment the theatre was left - the slow list the person saw.
	if (!s.el || !s.scroller || !musicWindowShown() || s.busy || s.total <= 0) { return; }
	// A saved view that could not be measured while hidden is applied here, now
	// that the rows have real heights. The mounted slice is already on screen, so
	// the fetch (if one is needed) lands behind it rather than leaving it blank.
	if (s.restoreView) {
		var pending = s.restoreView;
		s.restoreView = null;
		if (s.offset === pending.offset && s.el.querySelector('.music_track')) {
			musicViewAlign(pending);
		}
		else {
			musicWindowFetch(pending.offset, Math.min(s.total, pending.offset + s.limit), true, function () {
				if (musicWindowState.offset === pending.offset) {
					musicViewAlign(pending);
					playerCacheSaver(undefined, true);
				}
			});
		}
		return;
	}
	var cards = s.el.querySelectorAll('.music_track');
	if (!cards.length) {
		musicWindowFetch(0, Math.min(s.total, s.limit), true);
		return;
	}
	var scRect = s.scroller.getBoundingClientRect();
	var firstRect = cards[0].getBoundingClientRect();
	// the first mounted row's content offset inside the scroller
	var firstContentY = (firstRect.top - scRect.top) + s.scroller.scrollTop;
	var guess = Math.floor((s.scroller.scrollTop - firstContentY) / s.pitch);
	if (!isFinite(guess)) { guess = 0; }
	// Read the real card edges: the pitch describes an unmounted row, and a
	// wrapped title or an open panel above makes the mounted slice taller than
	// pitch * rows. Dividing by the pitch then names the wrong row and asks for
	// a slice that repeats what is already mounted. The guess only aims the
	// scan; the measurement is what decides.
	var rowAt = musicWindowRowAt(cards.length, function (i) {
		return cards[i].getBoundingClientRect().bottom;
	}, scRect.top, guess);
	var topIndex = s.offset + rowAt;
	topIndex = Math.max(0, Math.min(s.total - 1, topIndex));
	var visible = musicWindowVisible();
	var mountedEnd = s.offset + cards.length;
	// Fetch when the viewport is within two screens of an edge. Half a screen
	// was not enough lead: the new rows are probed before they are drawn, so the
	// next batch landed only after the last mounted title had already scrolled
	// away. The margin is in items, so a grid gets whole screens of columns
	// either side. The slice is then mounted with two screens behind and four
	// ahead, which gives the next fetch the same lead and stops a rounding
	// difference from asking for the same slice again and again.
	var margin = visible * 2 * s.columns;
	var nearTop = s.offset > 0 && topIndex < s.offset + margin;
	var nearBottom = mountedEnd < s.total && topIndex > mountedEnd - margin;
	if (!nearTop && !nearBottom) { return; }
	var start = Math.max(0, topIndex - visible * 2 * s.columns);
	var end = Math.min(s.total, topIndex + visible * 4 * s.columns);
	if (s.columns > 1) {
		start = Math.floor(start / s.columns) * s.columns;
		end = Math.min(s.total, Math.ceil(end / s.columns) * s.columns);
	}
	if (s.layout == 'grid' && s.rows && s.rows.length) {
		start = musicRowStart(s, start);
		end = (end >= s.total) ? s.total : musicRowEnd(s, end);
	}
	if (start === s.offset && end === mountedEnd) { return; }
	musicWindowFetch(start, end, false);
}

// The card at the top of the viewport and how far down it sits. A slice swap
// replaces rows whose real heights the padding above only approximated, so this
// is captured before the markup changes and put back afterwards; otherwise a
// wrapped title or an opened panel above the viewport lands as a jump.
function musicWindowAnchor() {
	var s = musicWindowState;
	if (!s.el || !s.scroller || !musicWindowShown()) { return null; }
	var cards = s.el.querySelectorAll('.music_track');
	if (!cards.length) { return null; }
	var scRect = s.scroller.getBoundingClientRect();
	var firstRect = cards[0].getBoundingClientRect();
	var firstContentY = (firstRect.top - scRect.top) + s.scroller.scrollTop;
	var guess = Math.floor((s.scroller.scrollTop - firstContentY) / s.pitch);
	if (!isFinite(guess)) { guess = 0; }
	var rowAt = musicWindowRowAt(cards.length, function (i) {
		return cards[i].getBoundingClientRect().bottom;
	}, scRect.top, guess);
	return {
		index: s.offset + rowAt,
		top: cards[rowAt].getBoundingClientRect().top - scRect.top
	};
}

function musicWindowRestoreAnchor(anchor, start) {
	var s = musicWindowState;
	if (!anchor || !s.el || !s.scroller) { return false; }
	var cards = s.el.querySelectorAll('.music_track');
	var at = anchor.index - start;
	if (at < 0 || at >= cards.length) { return false; }
	var scRect = s.scroller.getBoundingClientRect();
	var now = cards[at].getBoundingClientRect().top - scRect.top;
	var dy = now - anchor.top;
	if (dy) { s.scroller.scrollTop += dy; }
	return true;
}

// The view the person is leaving: the mounted slice, the row at the top of the
// scroller and how far it sits, tied to the queue's token. Null when there is no
// list to describe, so a window that never mounted one stores nothing.
function musicViewOf() {
	var s = musicWindowState;
	// a view measured through a hidden list names the wrong row, so it is not a
	// view at all. Null tells the saver to keep the last honest one.
	if (!s.el || !s.scroller || !(s.total > 0) || !musicWindowShown()) { return null; }
	var data = (typeof musicScopedEl == 'function' ? musicScopedEl('music_queue_data') : document.getElementById('music_queue_data'));
	if (!data) { return null; }
	var token = data.getAttribute('token') || '';
	if (!token) { return null; }
	var anchor = musicWindowAnchor();
	var index = (anchor && typeof anchor == 'object') ? anchor.index : s.offset;
	var top = (anchor && typeof anchor == 'object') ? anchor.top : 0;
	var scrollTop = Number(s.scroller.scrollTop);
	if (!isFinite(scrollTop)) { scrollTop = 0; }
	var view = { token: token, total: s.total, offset: s.offset, index: index, top: top, scrollTop: scrollTop };
	musicViewLast = view;
	musicWindowSaveView(view);
	return view;
}

// A saved view is only worth restoring onto the list it was taken from. A view
// from another machine's files, or from before a new queue was built, names rows
// this window does not hold, so it is dropped. The live total wins when known.
function musicViewPending(saved) {
	if (!saved || typeof saved != 'object') { return null; }
	var saved_total = Number(saved.total);
	if (!(saved_total > 0)) { return null; }
	var data = (typeof musicScopedEl == 'function' ? musicScopedEl('music_queue_data') : document.getElementById('music_queue_data'));
	var current_token = data ? (data.getAttribute('token') || '') : '';
	var saved_token = typeof saved.token == 'string' ? saved.token : '';
	if (saved_token && current_token && saved_token != current_token) { return null; }
	var s = musicWindowState;
	var total = (s.total > 0) ? s.total : saved_total;
	var win = musicViewWindow(saved, total, s.limit, s.columns);
	var index = Math.floor(Number(saved.index) || 0);
	if (!isFinite(index) || index < 0) { index = 0; }
	if (index > total - 1) { index = total - 1; }
	var top = Number(saved.top);
	if (!isFinite(top)) { top = 0; }
	var scrollTop = Number(saved.scrollTop);
	if (!isFinite(scrollTop)) { scrollTop = 0; }
	return { total: total, offset: win.offset, index: index, top: top, scrollTop: scrollTop };
}

// Put the saved row back where it was inside the scroller. When the mounted slice
// holds that row this is exact; otherwise the raw scroll offset is the best the
// window can do.
function musicViewAlign(view) {
	var s = musicWindowState;
	if (!view || !s.el || !s.scroller) { return false; }
	var cards = s.el.querySelectorAll('.music_track');
	var at = view.index - s.offset;
	if (at >= 0 && at < cards.length) {
		var scRect = s.scroller.getBoundingClientRect();
		var now = cards[at].getBoundingClientRect().top - scRect.top;
		s.scroller.scrollTop += now - view.top;
		return true;
	}
	s.scroller.scrollTop = view.scrollTop;
	return false;
}

function musicWindowFetch(start, end, force, done) {
	var s = musicWindowState;
	// the restore waiter must never hang: every exit path settles it
	var finish = function () {
		if (typeof done == 'function') { try { done(); } catch (e) {} }
	};
	if (!s.el || s.total <= 0) { finish(); return; }
	start = Math.max(0, Math.min(start, s.total));
	end = Math.max(start, Math.min(end, s.total));
	// the grid draws cards left to right; a slice that starts mid-row would
	// lose its columns' alignment with the padding above it
	if (s.columns > 1) {
		start = Math.floor(start / s.columns) * s.columns;
		end = Math.min(s.total, Math.ceil(end / s.columns) * s.columns);
	}
	if (s.layout == 'grid' && s.rows && s.rows.length) {
		start = musicRowStart(s, start);
		end = (end >= s.total) ? s.total : musicRowEnd(s, end);
	}
	if (end - start <= 0) { finish(); return; }
	if (s.busy && !force) { finish(); return; }
	var manifest = musicManifestRead();
	if (!manifest || !Array.isArray(manifest.songs)) { finish(); return; }
	var rows = manifest.songs.slice(start, end);
	var nowPlaying = musicCurrentEntry();
	var seq = ++s.seq;
	s.busy = true;
	var fetch_win = musicWindowCurrent;
	$.ajax({
		url: '/music/window',
		type: 'POST',
		dataType: 'json',
		data: {
			rows: JSON.stringify(rows),
			now_playing: JSON.stringify(nowPlaying || {}),
			offset: start,
			unlock: musicPick('#music').attr('unlock') || '',
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
			browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
		},
		success: function (r) {
			if (fetch_win) { musicWindowBind(fetch_win); }
			// a later scroll owns the window; drop this answer
			if (seq !== s.seq) { finish(); return; }
			if (!r || typeof r.html != 'string') { s.busy = false; finish(); return; }
			var anchor = musicWindowAnchor();
			// A scroll fetch may have been overtaken by the person scrolling on
			// while it was out. If the mounted row they are reading is not in the
			// slice that came back, drawing it would jump the view; ask for a slice
			// centred on that row instead and keep the current DOM and scroll. A
			// forced fetch is a restore and must land, so it skips this guard.
			if (!force && anchor && !musicWindowAnchorCovered(anchor, start, end)) {
				s.busy = false;
				var visible = musicWindowVisible();
				var again_start = Math.max(0, anchor.index - visible * 2 * s.columns);
				var again_end = Math.min(s.total, anchor.index + visible * 4 * s.columns);
				if (s.columns > 1) {
					again_start = Math.floor(again_start / s.columns) * s.columns;
					again_end = Math.min(s.total, Math.ceil(again_end / s.columns) * s.columns);
				}
				if (s.layout == 'grid' && s.rows && s.rows.length) {
					again_start = musicRowStart(s, again_start);
					again_end = (again_end >= s.total) ? s.total : musicRowEnd(s, again_end);
				}
				if (again_start !== start || again_end !== end) {
					musicWindowFetch(again_start, again_end, true, done);
					return;
				}
			}
			s.offset = start;
			// the cache saver reads this to tell a fresh top-of-list view from one
			// the person had scrolled away before the shell was stored
			s.el.setAttribute('data-offset', String(start));
			s.el.innerHTML = r.html;
			if (Array.isArray(r.rows)) { $.each(r.rows, function (i, entry) { musicMergeEntry(entry); }); }
			s.busy = false;
			musicFormatDurations(s.el);
			musicWindowMeasure();
			musicWindowApply();
			musicApplyRowState();
			// put the row the person was reading back where it was
			musicWindowRestoreAnchor(anchor, start);
			finish();
			// a scroll that arrived while this was out was refused; look again now
			musicWindowSchedule();
		},
		error: function () {
			if (fetch_win) { musicWindowBind(fetch_win); }
			if (seq === s.seq) { s.busy = false; musicWindowSchedule(); }
			finish();
		}
	});
}



var musicSearchTimeout;
$(document).on('keyup', '#music_search', function(e) {
	if (e.keyCode == 13) {
		musicPick('.music_album').attr('active', 'no');
		musicPick('.music_artist').attr('active', 'no');
		searchMusic();
	}
});


// A media element can be captured by Web Audio only once. If an audio track (or
// a shared output) has already captured #video, a video that wants the engine's
// own clock needs a fresh element: the graph keeps its chain and simply loses
// its source, and the next audio track can capture the new element.
function musicNativeVideoElement() {
	var el = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	if (!el) { return null; }
	if (!musicVisual || !musicVisual.source || musicVisual.el !== el) { return el; }
	var fresh = el.cloneNode(false);
	var track = el.querySelector('track');
	if (track) { fresh.appendChild(track.cloneNode(false)); }
	try { el.pause(); } catch (e) {}
	if (musicVisual.sourceGain) { try { musicVisual.sourceGain.disconnect(); } catch (e) {} }
	musicVisual.sourceGain = null;
	if (musicVisual.source) { try { musicVisual.source.disconnect(); } catch (e) {} }
	musicVisual.source = null;
	musicVisual.el = null;
	if (el.parentNode) { el.parentNode.replaceChild(fresh, el); }
	try { el.removeAttribute('src'); el.load(); } catch (e) {}
	return fresh;
}

// The browser paints a text track's active cue itself, at the media element's
// foot. The track element keeps its cues and its mode across a re-render, so a
// film that ended with a line on screen kept that line: a music_search shows
// the stopped picture again in the theatre, and a reload restores it at the
// end position, and either one put the last thing watched back on screen.
// Hiding is a mode switch; a new track also drops the old source so no stale
// cue survives the load of the next film.
function musicSubtitleHide() {
	var track = (typeof musicScopedEl == 'function' ? musicScopedEl('video_subtitles') : document.getElementById('video_subtitles'));
	musicSubtitleStopPoll();
	musicSubtitle.ended = 1;
	if (track && track.track) {
		try { track.track.mode = 'hidden'; } catch (e) {}
	}
}

function musicSubtitleReset() {
	var track = (typeof musicScopedEl == 'function' ? musicScopedEl('video_subtitles') : document.getElementById('video_subtitles'));
	musicSubtitleStopPoll();
	if (typeof musicSubtitleOverlayHide === 'function') { musicSubtitleOverlayHide(); }
	if (!track) { return; }
	musicSubtitleHide();
	track.removeAttribute('src');
}

// The subtitle choice and the season's generation. The dropdown is None,
// Existing or Always: None never loads a track, Existing uses a sidecar or the
// container's own text stream, and Always asks the server to transcribe an
// episode that has neither. The setting is the one the old toggle wrote, so a
// stored 'showing' reads as Existing and a stored 'hidden' as None.
var musicSubtitle = {
	url: '', file: '', key: '', poll: 0,
	season: {}, seasonChecked: {}, scan: {}, pending: {}, generateRetry: {}, cancelled: {},
	deferred: {},
	cues: [], overlayTimer: 0, overlayLoadedFor: '', ended: 0,
	armed: { key: '', el: null, timer: 0 },
	namesArmedAt: 0,
	replaceArmedAt: 0,
	statusTimer: 0
};

function musicSubtitleModeNormalise(mode) {
	mode = (mode === undefined || mode === null) ? '' : String(mode);
	if (mode === 'showing') { return 'existing'; }
	if (mode === 'hidden') { return 'none'; }
	return (mode === 'existing' || mode === 'always') ? mode : 'none';
}

function musicSubtitleSelect() {
	var miss = musicPick('#video').attr('miss') || '';
	return miss ? document.getElementById(miss + '_subtitle_mode') : null;
}

// The dropdown is the truth while the window is open; a re-render hands back a
// fresh one at its default, so the player element's attribute is the fallback.
function musicSubtitleMode() {
	var select = musicSubtitleSelect();
	var mode = select ? select.value : (musicPick('#music').attr('subtitle_mode') || '');
	return musicSubtitleModeNormalise(mode);
}

function musicSubtitlePaintSelect(mode) {
	var select = musicSubtitleSelect();
	if (!select) { return; }
	mode = musicSubtitleModeNormalise(mode);
	if (select.value !== mode) { select.value = mode; }
}

function musicSubtitleScopeSelect() {
	var miss = musicPick('#video').attr('miss') || '';
	return miss ? document.getElementById(miss + '_subtitle_scope') : null;
}

// How far Generate and Replace reach. Whole season is the default and the
// panel's long-standing behaviour; the picker only narrows it to the episode
// on screen, so a window that has never touched it still runs the season.
function musicSubtitleScope() {
	var select = musicSubtitleScopeSelect();
	return (select && select.value === 'episode') ? 'episode' : 'season';
}

function musicSubtitleUrl(url) {
	if (!url) { return ''; }
	return url + (url.indexOf('?') >= 0 ? '&' : '?') + 'subtitle=yes';
}

// ---- engine-only subtitles -------------------------------------------------
// A container the browser cannot open has no text track, so the sidecar is
// fetched and parsed here and drawn in an overlay above the engine picture. The
// same cues feed the remote viewer, which otherwise only sees the browser's
// own track.
function musicSubtitleTime(value) {
	value = String(value || '').trim().replace(',', '.');
	var parts = value.split(':');
	if (parts.length < 2 || parts.length > 3) { return null; }
	var sec = parseFloat(parts[parts.length - 1]);
	var min = parseInt(parts[parts.length - 2], 10);
	var hour = parts.length === 3 ? parseInt(parts[0], 10) : 0;
	if (!isFinite(sec) || !isFinite(min) || !isFinite(hour)) { return null; }
	return hour * 3600 + min * 60 + sec;
}

function musicSubtitleParseVtt(text) {
	var cues = [];
	var blocks = String(text || '').replace(/\r\n?/g, '\n').split(/\n{2,}/);
	for (var b = 0; b < blocks.length; b++) {
		var lines = blocks[b].split('\n');
		var at = -1;
		for (var i = 0; i < lines.length; i++) {
			if (lines[i].indexOf('-->') >= 0) { at = i; break; }
		}
		if (at < 0) { continue; }
		var sides = lines[at].split('-->');
		if (sides.length < 2) { continue; }
		var start_token = sides[0].trim().split(/\s+/).pop();
		var end_token = sides[1].trim().split(/\s+/)[0];
		var start = musicSubtitleTime(start_token);
		var end = musicSubtitleTime(end_token);
		if (start === null || end === null || end <= start) { continue; }
		var body = lines.slice(at + 1).join('\n')
			.replace(/<[^>]*>/g, '')
			.replace(/&nbsp;/g, ' ').replace(/&amp;/g, '&')
			.replace(/&lt;/g, '<').replace(/&gt;/g, '>')
			.replace(/^[ \t]*>+[ \t]*/gm, '').trim();
		if (!body) { continue; }
		if (/^[\[\(（【].*[\]\)）】]$/.test(body) || /^[♪♫\s]+$/.test(body)
			|| /^(?:music|musique|applause|laughter|laughs|sighs|sigh|inaudible|blank_audio|silence|noise|static|wind|door closes|door opens)$/i.test(body)) { continue; }

		cues.push({ start: start, end: end, text: body });
	}
	cues.sort(function (a, b) { return a.start - b.start; });
	return cues;
}

function musicSubtitleCueAt(cues, now) {
	now = parseFloat(now);
	if (!isFinite(now) || !cues || !cues.length) { return ''; }
	for (var i = 0; i < cues.length; i++) {
		if (cues[i].start > now) { break; }
		if (now < cues[i].end) { return cues[i].text; }
	}
	return '';
}

// The element's clock runs ahead of the picture on screen, and the player keeps
// the sound with the picture. The overlay must read the presented moment, or a
// slow engine picture makes every line early; musicPicture.lag is that gap in
// seconds. A browser film measures a frame or so, so its cues barely move.
function musicSubtitleNow(v) {
	var primary = (typeof music_video_mse != 'undefined' && music_video_mse && music_video_mse.primary);
	var program = (typeof musicVideoProgramStart == 'function') ? musicVideoProgramStart() : 0;
	var now = (v && typeof v.currentTime === 'number')
		? (v.currentTime - (primary ? program : 0))
		: ((typeof musicIntroNow === 'function') ? musicIntroNow() : 0);
	// While the engine rebuilds its source (an in-place seek or a reconnect)
	// its overlay is parked at zero; reading that clock paints the episode's
	// opening cue for a moment. The recorded playhead is the second the person
	// is actually at, and the overlay's clock is the program's absolute one.
	if (primary && music_video_mse && (music_video_mse.awaiting || !music_video_mse.anchored)) {
		var at = parseFloat(music_video_mse.playhead);
		if (isFinite(at) && at > 0) { now = at - program; }
	}
	var lag = (typeof musicPicture !== 'undefined' && musicPicture)
		? (parseFloat(musicPicture.lag) || 0) : 0;
	if (lag > 0) { now -= lag; }
	return (isFinite(now) && now > 0) ? now : 0;
}

function musicSubtitleEngineOnly(file) {
	file = file || musicSubtitle.file || '';
	if (typeof musicEngineOnlyFile == 'function' && musicEngineOnlyFile(file)) { return true; }
	if (typeof music_video_mse != 'undefined' && music_video_mse && music_video_mse.primary) { return true; }
	var v = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	return !!(v && !v.getAttribute('src'));
}

function musicSubtitleOverlayEl() {
	var miss = musicPick('#video').attr('miss') || '';
	return miss ? $('#' + miss + '_subtitle_overlay') : $();
}

function musicSubtitleOverlayStop() {
	if (musicSubtitle.overlayTimer) {
		clearInterval(musicSubtitle.overlayTimer);
		musicSubtitle.overlayTimer = 0;
	}
}

// Clear the drawn line as well as stop its timer. A new track, a mode change or
// a film the engine does not draw must remove the last episode's line, not
// leave it on screen with no timer left to repaint it.
function musicSubtitleOverlayHide() {
	if (typeof musicSubtitleOverlayStop === 'function') { musicSubtitleOverlayStop(); }
	if (typeof musicSubtitleOverlayEl !== 'function') { return; }
	var el = musicSubtitleOverlayEl();
	if (!el.length) { return; }
	el.removeClass('shown').find('.music_subtitle_line').text('');
}

// The element whose picture is on screen: the engine's overlay when it is the
// media, otherwise #video.
function musicSubtitlePictureEl() {
	if (typeof musicVideoPrimary === 'function' && musicVideoPrimary()) { return music_video_mse.overlay; }
	return (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
}

// Lay the line inside the picture's own rectangle. The overlay was otherwise a
// window-wide band: in the list it covered the track list and ran past the
// corner thumbnail, and its viewport-sized type grew wider than the film. The
// font follows the picture's width, so a thumbnail gets a small line and the
// theatre gets the large one.
function musicSubtitleOverlayPlace() {
	var el = musicSubtitleOverlayEl();
	if (!el.length) { return; }
	var pic = musicSubtitlePictureEl();
	if (!pic || typeof pic.getBoundingClientRect !== 'function') { return; }
	var rect = pic.getBoundingClientRect();
	if (!rect || rect.width < 1 || rect.height < 1) { return; }
	var parent = el[0].offsetParent;
	var base = (parent && typeof parent.getBoundingClientRect === 'function')
		? parent.getBoundingClientRect() : { left: 0, top: 0 };
	var big = (typeof musicPictureBig === 'function') && musicPictureBig();
	// A window zoom (Ctrl+Shift+plus/minus) or the Display zoom scales every CSS
	// length painted inside it, while getBoundingClientRect() already reports the
	// scaled box. Writing the measured pixels back as CSS lengths scales the box
	// a second time, so it grows past the picture's right and foot and the line
	// runs out of the video window. Divide by the picture's own zoom (its rect
	// over its layout box), the same correction musicVideoMseGeometry makes for
	// the engine picture. A browser that reports unscaled rects gives zoom 1.
	var zoom = (pic.offsetWidth > 0 && rect.width > 0) ? (rect.width / pic.offsetWidth) : 1;
	if (!(zoom > 0) || !isFinite(zoom)) { zoom = 1; }
	var size = Math.max(11, Math.min(34, rect.width * 0.032)) / zoom;
	// The line sits at the picture's foot, where the browser draws a track's own
	// cues. While the player bar is up it clears the bar; once the chrome slides
	// away in the theatre or a fullscreen it sinks to the bottom with the bar
	// gone, so it reads in the same place as a browser-played film's subtitles.
	var bar = el.siblings('.media_controls.music_player_bar');
	var bar_up = !!(bar.length && !bar.hasClass('music_chrome_hidden'));
	var pad = '6%';
	if (big) { pad = bar_up ? '120px' : (Math.max(12, Math.round(rect.height * 0.04)) / zoom) + 'px'; }
	el.css({
		left: ((rect.left - base.left) / zoom) + 'px',
		top: ((rect.top - base.top) / zoom) + 'px',
		width: (rect.width / zoom) + 'px',
		height: (rect.height / zoom) + 'px',
		right: 'auto',
		bottom: 'auto',
		'font-size': size.toFixed(1) + 'px',
		'padding-bottom': pad
	});
	// In the list the corner thumbnail is above the bar; the line has to be
	// above the thumbnail too, or the picture covers it.
	el.toggleClass('music_subtitle_overlay_thumb', !big);
}

function musicSubtitleOverlayPaint() {
	var el = musicSubtitleOverlayEl();
	if (!el.length) { return; }
	var text = '';
	if (!musicSubtitle.ended && musicSubtitle.cues && musicSubtitle.cues.length) {
		text = musicSubtitleCueAt(musicSubtitle.cues, musicSubtitleNow());
	}
	var line = el.find('.music_subtitle_line');
	if (!line.length) {
		el.empty();
		line = $('<span class="music_subtitle_line"></span>').appendTo(el);
	}
	if (line.text() !== text) { line.text(text); }
	el.toggleClass('shown', !!text);
	// Place it once it is visible: a display:none overlay has no offsetParent,
	// and its first frame would otherwise be measured against the viewport.
	if (text) { musicSubtitleOverlayPlace(); }
}

function musicSubtitleOverlayArm() {
	if (musicSubtitleMode() === 'none' || !musicSubtitleEngineOnly()) {
		musicSubtitleOverlayHide();
		return;
	}
	if (musicSubtitle.overlayTimer) { return; }
	var subtitle_win = musicWindowCurrent;
	musicSubtitle.overlayTimer = setInterval(function () {
		if (subtitle_win) { musicWindowBind(subtitle_win); }
		musicSubtitleOverlayPaint();
	}, 250);
	musicSubtitleOverlayPaint();
}

function musicSubtitleLoadText(url) {
	var file = musicSubtitle.file;
	var src = musicSubtitleUrl(url);
	if (!file || !src) { return; }
	musicSubtitle.overlayLoadedFor = file;
	musicSubtitle.cues = [];
	musicSubtitleOverlayPaint();
	$.ajax({
		url: src + '&_=' + Date.now(),
		dataType: 'text',
		cache: false,
		success: function (text) {
			if (musicSubtitle.file !== file) { return; }
			musicSubtitle.cues = musicSubtitleParseVtt(text);
			musicSubtitleOverlayArm();
			musicSubtitleOverlayPaint();
		},
		error: function () {
			if (musicSubtitle.file !== file) { return; }
			musicSubtitle.cues = [];
			musicSubtitleOverlayPaint();
		}
	});
}

function musicSubtitleSetSrc(url) {
	if (musicSubtitleEngineOnly()) { musicSubtitleLoadText(url); return; }
	musicSubtitleOverlayHide();
	var track = (typeof musicScopedEl == 'function' ? musicScopedEl('video_subtitles') : document.getElementById('video_subtitles'));
	var src = musicSubtitleUrl(url);
	if (!track || !src) { return; }
	if (track.getAttribute('src') === src) { return; }
	track.src = src;
	track.onerror = function () { this.removeAttribute('src'); };
}

function musicSubtitleStopPoll() {
	if (musicSubtitle.poll) { clearTimeout(musicSubtitle.poll); musicSubtitle.poll = 0; }
}

function musicSubtitlePost(action, entry, data, done, fail) {
	entry = entry || {};
	return $.post('/music/subtitle', $.extend({
		action: action,
		file: entry.file || musicSubtitle.file || '',
		unlock: musicPick('#music').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid == 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab == 'function') ? jawnosMediaTab() : ''
	}, data || {}), done, 'json').fail(fail || function () {});
}

function musicSubtitleStatus(text, hold) {
	var miss = musicPick('#video').attr('miss') || '';
	var line = miss ? $('#' + miss + '_subtitle_status') : $();
	if (!line.length) { return; }
	clearTimeout(musicSubtitle.statusTimer);
	line.text(text ? ((typeof jawnosT == 'function') ? jawnosT(text) : text) : '');
	if (hold) {
		musicSubtitle.statusTimer = setTimeout(function () { line.text(''); }, hold);
	}
}

// A progress line is stitched from parts that are already translated, so it is
// set directly rather than sent through the exact-match translator.
function musicSubtitleStatusRaw(text) {
	var miss = musicPick('#video').attr('miss') || '';
	var line = miss ? $('#' + miss + '_subtitle_status') : $();
	if (!line.length) { return; }
	clearTimeout(musicSubtitle.statusTimer);
	line.text(text || '');
}

function musicSubtitleProgressEl() {
	var miss = musicPick('#video').attr('miss') || '';
	return miss ? $('#' + miss + '_subtitle_progress') : $();
}

function musicSubtitleProgressHide() {
	musicSubtitleProgressEl().removeClass('shown unknown').find('.bar').css('width', '0%');
}

function musicSubtitleEta(st) {
	var T = function (s) { return (typeof jawnosT == 'function') ? jawnosT(s) : s; };
	var percent = parseFloat(st.percent);
	var elapsed = parseFloat(st.elapsed);
	var done = parseInt(st.done, 10) || 0;
	var total = parseInt(st.total, 10) || parseInt(st.season_total, 10) || 0;
	var remain = null;
	if (isFinite(percent) && percent > 0 && isFinite(elapsed) && elapsed > 0) {
		remain = elapsed * (100 - percent) / percent;
	}
	else if (done > 0 && total > done && isFinite(elapsed) && elapsed > 0) {
		// The episode in flight has not reported its own share yet; the average
		// of the finished episodes is still an honest estimate.
		remain = elapsed / done * (total - done);
	}
	if (remain === null || !isFinite(remain)) {
		return T('Estimating…');
	}
	if (remain < 60) { return T('less than a minute'); }
	return '~' + Math.max(1, Math.round(remain / 60)) + ' ' + T('min left');
}

function musicSubtitleProgressPaint(st) {
	st = st || {};
	var T = function (s) { return (typeof jawnosT == 'function') ? jawnosT(s) : s; };
	var percent = parseFloat(st.percent);
	if (!isFinite(percent) || percent < 0) { percent = 0; }
	if (percent > 100) { percent = 100; }
	var bar = musicSubtitleProgressEl();
	if (bar.length) {
		bar.addClass('shown');
		bar.toggleClass('unknown', percent <= 0);
		bar.find('.bar').css('width', percent + '%');
	}
	if (st.stalled) {
		musicSubtitleStatusRaw(T('This is taking longer than usual…'));
		return;
	}
	var phase = st.phase || '';
	var label = st.label || '';
	var done = parseInt(st.done, 10) || 0;
	// The runner's first row has no episode count yet, so the folder's own
	// total fills in until its first progress line arrives.
	var total = parseInt(st.total, 10) || parseInt(st.season_total, 10) || 0;
	var count = total > 0 ? '(' + done + ' of ' + total + ')' : '';
	var text;
	if (phase === 'probe') {
		text = T('Checking') + ' ' + (label || T('this episode')) + (count ? ' ' + count : '') + '…';
	} else if (phase === 'extract') {
		text = T('Extracting') + ' ' + (label || T('this episode')) + (count ? ' ' + count : '') + '…';
	} else if (phase === 'whisper') {
		text = T('Transcribing') + ' ' + (label || T('this episode')) + (count ? ' ' + count : '') + '…';
	} else if (phase === 'save') {
		text = T('Saving the subtitles…');
	} else if (phase === 'done') {
		text = T('Finishing up…');
	} else {
		// The first seconds of a run have no phase yet; the count still says
		// where the season stands instead of leaving only "Estimating".
		text = T('Generating subtitles…') + (count ? ' ' + count : '');
	}
	if (phase !== 'save' && phase !== 'done') {
		text += ' · ' + musicSubtitleEta(st);
	}
	musicSubtitleStatusRaw(text);
}

// Start a video's subtitle track. The mode decides whether a source is set at
// once, kept out, or prepared in the background first.
function musicSubtitleTrackStart(url, entry) {
	entry = entry || {};
	musicSubtitleStopPoll();
	musicSubtitle.url = url || '';
	musicSubtitle.file = entry.file || '';
	musicSubtitle.key = entry.key || entry.file_uuid || entry.file || '';
	musicSubtitle.cancelled = {};
	musicSubtitle.cues = [];
	musicSubtitle.ended = 0;
	musicSubtitleOverlayHide();
	// A new picture starts with no generation row on screen; a season run for
	// this folder paints its bar again on the next scan tick.
	musicSubtitleProgressHide();
	var mode = musicSubtitleMode();
	musicSubtitlePaintSelect(mode);
	musicSubtitleApplyMode(mode, entry);
}

function musicSubtitleApplyMode(mode, entry) {
	mode = musicSubtitleModeNormalise(mode);
	musicSubtitleStopPoll();
	if (mode === 'none') {
		musicSubtitleReset();
		musicSubtitle.cues = [];
		musicSubtitle.ended = 0;
		musicSubtitleOverlayHide();
		musicSubtitleStatus('');
		return;
	}
	if (!musicSubtitle.file) { return; }
	// An engine-only container has no browser text track; SetSrc fetches the
	// sidecar and the overlay draws it, so it is not skipped here.
	if (mode === 'existing') {
		musicSubtitleSetSrc(musicSubtitle.url);
		musicSubtitleStatus('');
		return;
	}
	entry = entry || musicCurrentEntry() || {};
	if (!entry.file) { entry = { file: musicSubtitle.file, key: musicSubtitle.key }; }
	musicSubtitlePrepare(entry, musicSubtitle.url, 0);
}

// Always mode asks the server about this episode. A sidecar or a text stream in
// the container answers ready at once; otherwise whisper is queued and the
// source is set when the sidecar appears.
function musicSubtitlePrepare(entry, url, retry) {
	entry = entry || {};
	if (!entry.file) { return; }
	if (musicSubtitle.cancelled[musicSubtitleSeasonKey(entry)]) { return; }
	var file = entry.file;
	musicSubtitlePost('prepare', entry, {}, function (r) {
		if (musicSubtitle.file !== file || musicSubtitleMode() !== 'always') { return; }
		r = r || {};
		if (r.ready) {
			musicSubtitleSetSrc(url);
			musicSubtitleStatus('');
			return;
		}
		if (r.queued || r.scanning) {
			musicJobsRegister('subtitle', entry, r);
			musicSubtitleStatus('Generating subtitles…');
			musicSubtitlePoll(entry, url, (retry || 0));
			return;
		}
		if (r.unavailable) {
			musicJobsFinish('subtitle', musicSubtitleSeasonKey(entry));
			musicSubtitleStatus('Subtitles unavailable');
			musicSubtitleHide();
			return;
		}
		if ((retry || 0) < 1) {
			setTimeout(function () {
				if (musicSubtitle.file === file && musicSubtitleMode() === 'always') {
					musicSubtitlePrepare(entry, url, (retry || 0) + 1);
				}
			}, 5000);
		}
		else { musicSubtitleStatus('Subtitles unavailable'); }
	}, function () {
		if (musicSubtitle.file === file) { musicSubtitleStatus('Subtitles unavailable', 5000); }
	});
}

function musicSubtitlePoll(entry, url, tries) {
	if (!entry || !entry.file || musicSubtitle.file !== entry.file) { return; }
	if (musicSubtitle.cancelled[musicSubtitleSeasonKey(entry)]) { musicSubtitleStopPoll(); return; }
	var file = entry.file;
	tries = tries || 0;
	if (tries > 1200) { musicSubtitleStatus('Subtitles did not arrive', 8000); return; }
	musicSubtitle.poll = setTimeout(function () {
		musicSubtitlePost('status', entry, {}, function (r) {
			if (musicSubtitle.file !== file || musicSubtitleMode() !== 'always') { return; }
			r = r || {};
			if (r.file_ready) {
				musicJobsFinish('subtitle', musicSubtitleSeasonKey(entry));
				musicSubtitleProgressHide();
				musicSubtitleSetSrc(url);
				musicSubtitleStatus('Subtitles ready', 4000);
				musicSubtitleStopPoll();
				return;
			}
			if (r.state === 'scanning' || r.phase) {
				// The same row the season button reads carries this episode's phase,
				// count and estimate, so Always shows a moving bar too.
				musicJobsUpdate('subtitle', musicSubtitleSeasonKey(entry), r);
				musicSubtitleProgressPaint(r);
				musicSubtitlePoll(entry, url, tries + 1);
				return;
			}
			if (tries > 0) { musicJobsFinish('subtitle', musicSubtitleSeasonKey(entry)); musicSubtitleProgressHide(); musicSubtitleStatus('Subtitles unavailable', 8000); return; }
			musicSubtitlePrepare(entry, url, 1);
		}, function () {
			if (musicSubtitle.file === file) { musicSubtitlePoll(entry, url, tries + 1); }
		});
	}, 3000);
}

function musicSubtitleSeasonButton() {
	var miss = musicPick('#video').attr('miss') || '';
	return miss ? $('#' + miss + '_learn_subtitles') : $();
}

function musicSubtitleCancelButton() {
	var miss = musicPick('#video').attr('miss') || '';
	return miss ? $('#' + miss + '_cancel_subtitles') : $();
}

function musicSubtitleSeasonKey(entry) {
	entry = entry || musicCurrentEntry() || {};
	return musicIntroEntryKey(entry);
}

function musicSubtitleSeasonFolder(entry) {
	entry = entry || musicCurrentEntry() || {};
	return musicIntroFolder(entry);
}

function musicSubtitleSeasonState(entry) {
	entry = entry || musicCurrentEntry() || {};
	var folder = musicSubtitleSeasonFolder(entry);
	var key = musicSubtitleSeasonKey(entry);
	var st = musicSubtitle.season[folder] || musicSubtitle.season[key] || {};
	var total = parseInt(st.total, 10) || 0;
	var ready = parseInt(st.ready, 10) || 0;
	return {
		folder: folder,
		total: total,
		ready: ready,
		done: total > 0 && ready >= total,
		whisper: st.whisper === undefined ? true : !!st.whisper
	};
}

function musicSubtitleSeasonLabel(button, name, fallback) {
	var fixed = button.attr('data-' + name + '-label');
	return fixed || ((typeof jawnosT == 'function') ? jawnosT(fallback) : fallback);
}

// This episode's own readiness, kept under its per-file key: the folder entry is
// replaced whenever another episode reports, so it cannot answer for this one.
function musicSubtitleEpisodeState(entry) {
	entry = entry || musicCurrentEntry() || {};
	var key = musicSubtitleSeasonKey(entry);
	var st = musicSubtitle.season[key] || {};
	return {
		file_ready: st.file_ready ? 1 : 0,
		whisper: st.whisper === undefined ? true : !!st.whisper
	};
}

function musicSubtitleArmedClear() {
	if (musicSubtitle.armed.timer) { clearTimeout(musicSubtitle.armed.timer); }
	musicSubtitle.armed.key = '';
	musicSubtitle.armed.el = null;
	musicSubtitle.armed.timer = 0;
}

function musicSubtitleArm(entry) {
	musicSubtitleArmedClear();
	var key = musicSubtitleSeasonKey(entry);
	if (!key) { return; }
	musicSubtitle.armed.key = key;
	musicSubtitle.armed.el = musicSubtitleSeasonButton()[0] || null;
	musicSubtitleSeasonPaint(entry);
	musicSubtitle.armed.timer = setTimeout(function () {
		musicSubtitle.armed.key = '';
		musicSubtitle.armed.el = null;
		musicSubtitle.armed.timer = 0;
		musicSubtitleSeasonPaint();
	}, 3000);
}

function musicSubtitleSeasonPaint(entry) {
	var button = musicSubtitleSeasonButton();
	if (!button.length) { return; }
	entry = entry || musicCurrentEntry() || {};
	var T = function (s) { return (typeof jawnosT == 'function') ? jawnosT(s) : s; };
	var key = musicSubtitleSeasonKey(entry);
	var cancel = musicSubtitleCancelButton();
	if (cancel.length) { cancel.toggleClass('shown', !!(musicSubtitle.scan[key] || musicSubtitle.pending[key])); }
	if (musicSubtitle.armed.key && (musicSubtitle.armed.key !== key || musicSubtitle.armed.el !== button[0])) {
		musicSubtitleArmedClear();
	}
	var state = musicSubtitleSeasonState(entry);
	var episode = musicSubtitleEpisodeState(entry);
	var scope = musicSubtitleScope();
	// Replace follows the same scope, so its hint names the run it will start.
	var miss = musicPick('#video').attr('miss') || '';
	var replace = miss ? $('#' + miss + '_regenerate_subtitles') : $();
	if (replace.length) {
		var replaceHint = scope === 'episode'
			? T('Transcribe this episode again, replacing existing subtitles')
			: T('Transcribe this season again, replacing existing subtitles');
		musicAttrIfChanged(replace, 'hint', replaceHint);
		musicAttrIfChanged(replace, 'title', replaceHint);
	}
	if (musicSubtitle.scan[key] || musicSubtitle.pending[key]) {
		button.prop('disabled', true);
		var working = musicSubtitleSeasonLabel(button, 'working', 'Generating…');
		// A queued episode is waiting for the run in front of it, not transcribing
		// yet; the status line still names that run's current episode. Once its
		// sidecar is written the episode button can say so while the season goes on.
		if (scope === 'episode' && musicSubtitle.deferred[key]) { working = T('Queued…'); }
		else if (scope === 'episode' && episode.file_ready) {
			working = musicSubtitleSeasonLabel(button, 'episode', 'Episode Subtitled');
		}
		// The sidecars already on disk are the person's progress; the status
		// line names the episode in flight, this names the season's total. A
		// one-episode run has no season total to show.
		if (scope === 'season' && state.total > 0) { working += ' (' + state.ready + '/' + state.total + ')'; }
		if (button.text() !== working) { button.text(working); }
		return;
	}
	button.prop('disabled', false);
	var text, hint;
	if (musicSubtitle.armed.key) {
		text = musicSubtitleSeasonLabel(button, 'armed', 'Click again to check');
		hint = scope === 'episode'
			? T('Click twice to check this episode again')
			: T('Click twice to check the season again');
	}
	else if (scope === 'episode' ? episode.file_ready : state.done) {
		text = scope === 'episode'
			? musicSubtitleSeasonLabel(button, 'episode', 'Episode Subtitled')
			: musicSubtitleSeasonLabel(button, 'learned', 'Season Subtitled');
		hint = scope === 'episode'
			? T('Click twice to check this episode again')
			: T('Click twice to check the season again');
	}
	else {
		text = musicSubtitleSeasonLabel(button, 'learn', 'Generate subtitles');
		if (scope === 'season' && state.total > 0) { text += ' (' + state.ready + '/' + state.total + ')'; }
		hint = scope === 'episode'
			? T("Generate this episode's subtitles")
			: T("Generate this season's subtitles");
		if (!(scope === 'episode' ? episode.whisper : state.whisper)) {
			hint = T('whisper.cpp is not installed on this machine');
		}
	}
	if (button.text() !== text) { button.text(text); }
	musicAttrIfChanged(button, 'hint', hint);
	musicAttrIfChanged(button, 'title', hint);
}

// One read-only status ask per playing row, repeated after half a minute so a
// run started in another window (or on another machine) shows up here too.
function musicSubtitleSeasonCheck(entry) {
	entry = entry || musicCurrentEntry() || {};
	if (!entry || entry.type != 'video' || !entry.file) { return; }
	var key = musicSubtitleSeasonKey(entry);
	if (!key) { return; }
	if (musicSubtitle.scan[key] || musicSubtitle.pending[key]) { return; }
	var checked = musicSubtitle.seasonChecked[key] || 0;
	if (checked && (Date.now() - checked) < 30000) { return; }
	musicSubtitle.seasonChecked[key] = Date.now();
	musicSubtitlePost('status', entry, {}, function (r) {
		r = r || {};
		if (!r.ok) { return; }
		var folder = r.folder || musicSubtitleSeasonFolder(entry) || key;
		musicSubtitle.season[folder] = {
			total: parseInt(r.season_total, 10) || 0,
			ready: parseInt(r.season_ready, 10) || 0,
			file_ready: r.file_ready ? 1 : 0,
			whisper: r.whisper ? 1 : 0
		};
		musicSubtitle.season[key] = musicSubtitle.season[folder];
		if (r.file_ready) { delete musicSubtitle.deferred[key]; }
		if (r.state === 'scanning' || r.phase) {
			// A run started in another window, or before a reload, is picked up
			// here: start the poll the button would have started.
			musicJobsRegister('subtitle', entry, r);
			musicSubtitleScanBegin(entry, r);
			if (musicSubtitleScanShown(key)) { musicSubtitleProgressPaint(r); }
			musicSubtitleSeasonPaint(entry);
			return;
		}
		musicSubtitleSeasonPaint(entry);
		var st = musicSubtitleSeasonState(entry);
		if (st.done) {
			musicSubtitleStatus('All ' + st.total + ' episodes have subtitles', 0);
		}
	});
}

var musicSubtitleScanMax = 3 * 60 * 60 * 1000;

function musicSubtitleScanStop(key) {
	var state = key ? musicSubtitle.scan[key] : null;
	if (state && state.timer) { clearTimeout(state.timer); }
	if (key) { delete musicSubtitle.scan[key]; musicJobsFinish('subtitle', key); }
}

function musicSubtitleScanShown(key) {
	var current = musicCurrentEntry() || {};
	return !current.key || current.key === key;
}

function musicSubtitleScanTick(entry, key) {
	var state = musicSubtitle.scan[key];
	if (!state) { return; }
	if (Date.now() - state.started > musicSubtitleScanMax) {
		musicSubtitleScanStop(key);
		delete musicSubtitle.deferred[key];
		musicSubtitleProgressHide();
		musicSubtitleStatus('Subtitles did not finish', 8000);
		return;
	}
	musicSubtitlePost('status', entry, {}, function (r) {
		if (!musicSubtitle.scan[key]) { return; }
		r = r || {};
		var folder = r.folder || musicSubtitleSeasonFolder(entry) || key;
		musicSubtitle.season[folder] = {
			total: parseInt(r.season_total, 10) || 0,
			ready: parseInt(r.season_ready, 10) || 0,
			file_ready: r.file_ready ? 1 : 0,
			whisper: r.whisper ? 1 : 0
		};
		musicSubtitle.season[key] = musicSubtitle.season[folder];
		// The queued episode is no longer waiting once its sidecar is here or the
		// run names it as the episode in flight.
		var queued_next = musicSubtitle.deferred[key];
		if (queued_next && (r.file_ready || (r.label && r.label === queued_next))) {
			delete musicSubtitle.deferred[key];
		}
		musicJobsUpdate('subtitle', key, r);
		if (r.state === 'scanning' || r.phase) {
			if (musicSubtitleScanShown(key)) {
				musicSubtitleProgressPaint(r);
				// The button's ready/total follows the sidecars the run has written.
				musicSubtitleSeasonPaint(entry);
			}
			musicSubtitle.scan[key].timer = setTimeout(function () { musicSubtitleScanTick(entry, key); }, 3000);
			return;
		}
		musicSubtitleScanStop(key);
		delete musicSubtitle.deferred[key];
		musicSubtitleProgressHide();
		musicSubtitleSeasonPaint(entry);
		var state = musicSubtitleSeasonState(entry);
		if (state.total > 0 && state.ready >= state.total) { musicSubtitleStatus('Subtitles ready', 5000); }
		else { musicSubtitleStatus('Some subtitles could not be generated', 8000); }
	}, function () {
		if (!musicSubtitle.scan[key]) { return; }
		musicSubtitle.scan[key].timer = setTimeout(function () { musicSubtitleScanTick(entry, key); }, 3000);
	});
}

function musicSubtitleScanBegin(entry, st) {
	if (!entry || !entry.file) { return; }
	var key = musicSubtitleSeasonKey(entry);
	if (!key || musicSubtitle.scan[key]) { return; }
	musicSubtitle.scan[key] = { timer: 0, started: Date.now() };
	delete musicSubtitle.seasonChecked[key];
	// The response that started the poll usually knows the season total; keep
	// it on screen instead of flashing an empty "Estimating" row.
	musicSubtitleProgressPaint(st || { state: 'scanning', phase: '', done: 0, total: 0, percent: 0, elapsed: 0 });
	musicSubtitle.scan[key].timer = setTimeout(function () { musicSubtitleScanTick(entry, key); }, 3000);
}

function musicSubtitleDetect(entry, force) {
	entry = entry || musicCurrentEntry() || {};
	if (!entry || entry.type != 'video' || !entry.file) { return; }
	var key = musicSubtitleSeasonKey(entry);
	if (!key) { return; }
	delete musicSubtitle.cancelled[key];
	musicSubtitleArmedClear();
	musicSubtitle.pending[key] = 1;
	musicSubtitleSeasonPaint(entry);
	musicSubtitleStatus(force ? 'Checking the season…' : 'Generating subtitles…');
	musicSubtitlePost('generate', entry, { force: force ? 1 : 0, scope: musicSubtitleScope() }, function (r) {
		delete musicSubtitle.pending[key];
		delete musicSubtitle.generateRetry[key];
		r = r || {};
		var folder = r.folder || musicSubtitleSeasonFolder(entry) || key;
		musicSubtitle.season[folder] = {
			total: parseInt(r.season_total, 10) || 0,
			ready: parseInt(r.season_ready, 10) || 0,
			file_ready: r.file_ready ? 1 : 0,
			whisper: r.whisper ? 1 : 0
		};
		musicSubtitle.season[key] = musicSubtitle.season[folder];
		if (!r.deferred) { delete musicSubtitle.deferred[key]; }
		if (r.reason) {
			musicSubtitleStatus(r.reason, 6000);
			musicSubtitleSeasonPaint(entry);
			return;
		}
		if (r.done) {
			musicSubtitleStatus('Subtitles ready', 5000);
			musicSubtitleSeasonPaint(entry);
			return;
		}
		if (r.queued || r.scanning) {
			if (r.deferred) { musicSubtitle.deferred[key] = r.next_label || ''; }
			musicJobsRegister('subtitle', entry, r);
			if (r.state === 'scanning' || r.phase) { musicSubtitleProgressPaint(r); }
			else { musicSubtitleStatus('Generating subtitles…'); }
			musicSubtitleScanBegin(entry, r);
			musicSubtitleSeasonPaint(entry);
			return;
		}
		musicSubtitleSeasonPaint(entry);
	}, function () {
		delete musicSubtitle.pending[key];
		// A tree restart can drop the reply after the server has already started
		// the runner. Ask once more; the second answer is either the running job
		// or a real refusal. The 30 s status check also picks up a run that
		// started while the reply was lost.
		if (!force && !(musicSubtitle.generateRetry[key] || 0)) {
			musicSubtitle.generateRetry[key] = 1;
			setTimeout(function () { musicSubtitleDetect(entry, force); }, 3000);
			return;
		}
		delete musicSubtitle.generateRetry[key];
		musicSubtitleSeasonPaint(entry);
		musicSubtitleStatus('Subtitles unavailable', 8000);
	});
}

// ---- the next track, loaded ahead -------------------------------------------
//
// A track change used to be: the element ends, its src is replaced and play is
// called. The new file then has to be opened and decoded, which is the silence
// between two tracks, and a Next press paid the same cost even though the next
// row was already known. While an audio track plays, its successor is fetched
// into a detached element with preload=auto. At the seam the detached element
// takes #video's id and its place in the DOM (the same swap
// musicNativeVideoElement makes), so the next track starts on an element that
// is already buffered.
//
// Only audio-to-audio is handled: a film needs #video for its picture, and the
// queue's rows carry the type. `ahead=1` is the /play spelling that asks for a
// fixed Range and keeps the server-side player (Srv) from starting the next
// file early. The seam is a few frames before the reported end, so the change
// happens before the element goes silent; a file that ends in encoder padding
// loses only that padding.

// ---- buffer-scheduled crossfade --------------------------------------------
//
// The element crossfade below starts the successor element and fades the old
// one with a JS interval, which is neither sample-accurate nor cheap: a seam
// measured ~185 ms of dropout. When a crossfade is wanted and the shared
// AudioContext graph already carries the playing element, the successor's file
// is fetched and decoded into an AudioBuffer and started on the context's own
// clock. A ramp on the buffer's gain against a ramp on the current element's
// source gain makes the overlap sample-scheduled, and after it the element (now
// at the overlap position) takes the sound back over ~50 ms. The element is
// still the transport: it is promoted at the cross start and plays silently in
// parallel, so its handlers, clock, UI, remote and normalization run as usual.
// Anything that cannot be decoded - no graph, an unknown format, a failed or
// slow fetch - falls back to the element crossfade in musicGaplessCrossStart.
//
// The same prefetch and decode also run at crossfade 0, where they feed the
// true-gapless splice in musicZero (below): the successor's whole buffer is
// started at the exact end of the current track instead of overlapping it.
//
// Prefetch state is kept apart from the active source so that re-arming the
// preload (which happens as soon as the successor is promoted) never tears
// down a crossfade that is already sounding.
var musicBufferCross = {
	key: '', url: '', buffer: null, loading: false, failed: false, token: 0,
	active: false, skipRetire: 0, source: null, gain: null,
	el: null, elGain: null, elGainBase: 1, until: 0, timer: 0, handoff: 0.05,
	handoffNow: 0.05, promoteTimer: 0
};

function musicBufferPrefetchDispose() {
	musicBufferCross.token++;
	musicBufferCross.key = '';
	musicBufferCross.url = '';
	musicBufferCross.buffer = null;
	musicBufferCross.loading = false;
	musicBufferCross.failed = false;
}

// decodeAudioData answers through a promise in Chromium and through callbacks
// in older engines; resolve once whichever shape the context uses answers.
function musicBufferDecode(ctx, bytes) {
	return new Promise(function (resolve, reject) {
		var settled = false;
		var ok = function (buffer) { if (!settled) { settled = true; resolve(buffer); } };
		var bad = function () { if (!settled) { settled = true; reject(new Error('decode')); } };
		var p;
		try { p = ctx.decodeAudioData(bytes, ok, bad); }
		catch (e) { bad(); return; }
		if (p && p.then) { p.then(ok, bad); }
	});
}

// Fetch the successor's audio and decode it while the current track plays. The
// `ahead=1` URL is the same fixed-length response the preload element reads, so
// the two share the browser cache and neither starts the server-side player.
// A failure is remembered for this key so a seam does not hammer a dead file.
function musicBufferPrefetch(song) {
	if (!song || song.type != 'audio' || !song.file) { musicBufferPrefetchDispose(); return; }
	var key = musicGaplessKey(song);
	if (!key) { musicBufferPrefetchDispose(); return; }
	if (musicBufferCross.key === key
		&& (musicBufferCross.buffer || musicBufferCross.loading || musicBufferCross.failed)) { return; }
	var ctx = (typeof musicVisual != 'undefined' && musicVisual) ? musicVisual.ctx : null;
	if (!ctx || ctx.state == 'closed' || typeof ctx.decodeAudioData != 'function') {
		musicBufferPrefetchDispose();
		return;
	}
	musicBufferPrefetchDispose();
	var url = musicGaplessUrl(song);
	if (!url || typeof fetch != 'function') { return; }
	musicBufferCross.key = key;
	musicBufferCross.url = url;
	musicBufferCross.loading = true;
	var token = musicBufferCross.token;
	var settle = function (buffer) {
		if (token !== musicBufferCross.token) { return; }
		musicBufferCross.loading = false;
		if (buffer) { musicBufferCross.buffer = buffer; }
		else { musicBufferCross.failed = true; }
	};
	try {
		fetch(url, { credentials: 'same-origin' })
			.then(function (res) {
				if (!res || !res.ok) { throw new Error('prefetch ' + (res ? res.status : 'failed')); }
				return res.arrayBuffer();
			})
			.then(function (bytes) {
				if (token !== musicBufferCross.token) { return null; }
				return musicBufferDecode(ctx, bytes);
			})
			.then(function (buffer) { if (buffer) { settle(buffer); } })
			.catch(function () { settle(null); });
	}
	catch (e) { settle(null); }
}

// The running graph must carry the outgoing element by its own source gain for
// the sample-scheduled fade; without it the element crossfade stays in charge.
function musicBufferCrossWanted() {
	if (typeof musicVisual == 'undefined' || !musicVisual) { return false; }
	var ctx = musicVisual.ctx;
	if (!ctx || ctx.state == 'closed' || ctx.state != 'running') { return false; }
	if (!musicVisual.compressor) { return false; }
	if (!tree || !tree.sound || !tree.songs || !tree.songs.length) { return false; }
	if (!tree.songs[0] || tree.songs[0].type != 'audio') { return false; }
	if (musicVisual.el !== tree.sound || !musicVisual.sourceGain) { return false; }
	return true;
}

// The promoted element is captured at zero and ramped up when the buffer hands
// the sound over. If it joined the graph after the handoff time it goes straight
// to full gain.
function musicBufferCrossElementGain(el, gain) {
	if (!musicBufferCross.active || musicBufferCross.el !== el || !gain) { return; }
	var ctx = (typeof musicVisual != 'undefined' && musicVisual) ? musicVisual.ctx : null;
	if (!ctx) { try { gain.gain.value = 1; } catch (e) {} return; }
	var now = ctx.currentTime;
	var until = musicBufferCross.until;
	var hand = musicBufferCross.handoffNow || musicBufferCross.handoff;
	try {
		gain.gain.cancelScheduledValues(now);
		if (until <= now) {
			gain.gain.setValueAtTime(1, now);
		}
		else {
			gain.gain.setValueAtTime(0, now);
			gain.gain.setValueAtTime(0, until);
			gain.gain.linearRampToValueAtTime(1, until + hand);
		}
	}
	catch (e) { try { gain.gain.value = (until <= now) ? 1 : 0; } catch (e2) {} }
}

function musicBufferCrossPromote(el) {
	if (!musicBufferCross.active || musicBufferCross.el !== el) { return; }
	var gain = (typeof musicVisual != 'undefined' && musicVisual && musicVisual.el === el)
		? musicVisual.sourceGain : null;
	musicBufferCrossElementGain(el, gain);
}

function musicBufferCrossStop() {
	if (musicBufferCross.timer) { clearTimeout(musicBufferCross.timer); musicBufferCross.timer = 0; }
	if (musicBufferCross.promoteTimer) { clearTimeout(musicBufferCross.promoteTimer); musicBufferCross.promoteTimer = 0; }
	var src = musicBufferCross.source;
	var gain = musicBufferCross.gain;
	musicBufferCross.source = null;
	musicBufferCross.gain = null;
	musicBufferCross.elGain = null;
	musicBufferCross.elGainBase = 1;
	musicBufferCross.until = 0;
	musicBufferCross.active = false;
	if (src) {
		try { src.onended = null; } catch (e) {}
		try { src.stop(); } catch (e) {}
		try { src.buffer = null; } catch (e) {}
		try { src.disconnect(); } catch (e) {}
	}
	if (gain) { try { gain.disconnect(); } catch (e) {} }
	musicBufferCross.el = null;
}

// A pause, seek, Next/Prev or a new load cancels the buffer. The promoted
// element (if any) becomes audible again and the outgoing element's fade stops
// where it is, so the ordinary transport takes over cleanly.
function musicBufferCrossAbort() {
	if (!musicBufferCross.active) { return; }
	if (musicBufferCross.timer) { clearTimeout(musicBufferCross.timer); musicBufferCross.timer = 0; }
	var ctx = (typeof musicVisual != 'undefined' && musicVisual) ? musicVisual.ctx : null;
	var now = ctx ? ctx.currentTime : 0;
	var el = musicBufferCross.el;
	if (el && typeof musicVisual != 'undefined' && musicVisual
		&& musicVisual.el === el && musicVisual.sourceGain) {
		try {
			musicVisual.sourceGain.gain.cancelScheduledValues(now);
			musicVisual.sourceGain.gain.setValueAtTime(1, now);
		}
		catch (e) { try { musicVisual.sourceGain.gain.value = 1; } catch (e2) {} }
	}
	var old_gain = musicBufferCross.elGain;
	if (old_gain) {
		try {
			old_gain.gain.cancelScheduledValues(now);
			old_gain.gain.setValueAtTime(musicBufferCross.elGainBase, now);
		}
		catch (e) { try { old_gain.gain.value = musicBufferCross.elGainBase; } catch (e2) {} }
	}
	musicBufferCrossStop();
}

// The buffer has played the overlap; the element is already at that position.
function musicBufferCrossHandoff() {
	if (musicBufferCross.timer) { clearTimeout(musicBufferCross.timer); musicBufferCross.timer = 0; }
	var el = musicBufferCross.el;
	musicBufferCrossStop();
	if (el && typeof musicVisual != 'undefined' && musicVisual
		&& musicVisual.el === el && musicVisual.sourceGain && musicVisual.ctx) {
		try {
			musicVisual.sourceGain.gain.cancelScheduledValues(musicVisual.ctx.currentTime);
			musicVisual.sourceGain.gain.setValueAtTime(1, musicVisual.ctx.currentTime);
		}
		catch (e) {}
	}
	// the old element's tail is over; stop it and drop its graph source
	musicGaplessRetireStop();
}

function musicBufferCrossArmHandoff() {
	if (!musicBufferCross.active) { return; }
	var ctx = (typeof musicVisual != 'undefined' && musicVisual) ? musicVisual.ctx : null;
	if (!ctx) { musicBufferCrossHandoff(); return; }
	var left = musicBufferCross.until + (musicBufferCross.handoffNow || musicBufferCross.handoff) - ctx.currentTime;
	var bc_win = musicWindowCurrent;
	musicBufferCross.timer = setTimeout(function () {
		if (bc_win) { musicWindowBind(bc_win); }
		musicBufferCrossHandoff();
	}, Math.max(0, left * 1000) + 40);
}

// Schedule the seam on the AudioContext clock. Returns false (and leaves the
// element path untouched) when the graph, the decoded buffer or the successor
// is not ready.
function musicBufferCrossStart(seconds) {
	if (musicBufferCross.promoteTimer) { clearTimeout(musicBufferCross.promoteTimer); musicBufferCross.promoteTimer = 0; }
	if (!musicBufferCrossWanted()) { return false; }
	var next = musicGaplessNext();
	if (!next || next.type != 'audio') { return false; }
	var key = musicGaplessKey(next);
	if (!key || musicBufferCross.key !== key || !musicBufferCross.buffer) { return false; }
	// the promoted element must be the same successor and already buffered, or
	// musicGaplessTake would fall back after this cross was scheduled
	if (!musicGapless.el || musicGapless.failed) { return false; }
	if (musicGapless.url !== musicGaplessUrl(next) || !musicGaplessReady()) { return false; }
	var ctx = musicVisual.ctx;
	var old_gain = musicVisual.sourceGain;
	if (!old_gain) { return false; }
	var zero_mode = !(music_crossfade > 0);
	var over = zero_mode ? Math.max(musicZero.declick, seconds || 0)
		: Math.max(musicGapless.overlap, seconds || 0);
	var hand = zero_mode ? 0.25 : musicBufferCross.handoff;
	musicBufferCross.handoffNow = hand;
	// 0 schedules at the outgoing track's last 2 ms; a positive crossfade
	// starts now with a small lead so both ramps can be built.
	var at;
	if (zero_mode) {
		var left = tree.sound.duration - tree.sound.currentTime;
		at = ctx.currentTime + Math.max(0.01, left - over);
	}
	else {
		at = ctx.currentTime + 0.02;
	}
	var until = at + over;
	var src = null;
	var gain = null;
	try {
		src = ctx.createBufferSource();
		gain = ctx.createGain();
		var base = old_gain.gain.value;
		src.buffer = musicBufferCross.buffer;
		// buffer in: 0 -> 1 across the overlap, then 1 -> 0 across the handoff
		gain.gain.setValueAtTime(0, at);
		gain.gain.linearRampToValueAtTime(1, at + over);
		gain.gain.setValueAtTime(1, until);
		gain.gain.linearRampToValueAtTime(0, until + hand);
		src.connect(gain);
		gain.connect(musicVisual.compressor);
		// element out: 1 -> 0 across the same overlap, on the same clock
		try { old_gain.gain.cancelScheduledValues(at); } catch (e) {}
		old_gain.gain.setValueAtTime(base, at);
		old_gain.gain.linearRampToValueAtTime(0, until);
		src.start(at);
		try { src.stop(until + hand + 0.02); } catch (e) {}
		musicBufferCross.source = src;
		musicBufferCross.gain = gain;
		musicBufferCross.elGain = old_gain;
		musicBufferCross.elGainBase = base;
		musicBufferCross.until = until;
		musicBufferCross.active = true;
		// the source node now holds the decoded audio; the cache can let go
		musicBufferCross.buffer = null;
		musicBufferCross.key = '';
		musicBufferCross.url = '';
		musicBufferCross.loading = false;
	}
	catch (e) {
		try { if (src) { src.disconnect(); } } catch (e2) {}
		try { if (gain) { gain.disconnect(); } } catch (e2) {}
		musicBufferCross.active = false;
		musicBufferCross.source = null;
		musicBufferCross.gain = null;
		musicBufferCross.elGain = null;
		musicBufferCross.buffer = null;
		return false;
	}
	musicGapless.crossWant = over;
	// nextTrack's own first line stops a previous tail; that call must not
	// abort this cross, which has only just been scheduled
	var promote_win = musicWindowCurrent;
	var promote = function () {
		if (promote_win) { musicWindowBind(promote_win); }
		musicBufferCross.promoteTimer = 0;
		musicBufferCross.skipRetire = 1;
		try { nextTrack(); }
		finally { musicBufferCross.skipRetire = 0; }
		musicBufferCrossArmHandoff();
	};
	if (zero_mode) {
		// the element and its buffer must start together; a timer promotes the
		// queue at the buffer's scheduled start instead of before it
		musicBufferCross.promoteTimer = setTimeout(promote,
			Math.max(0, (at - ctx.currentTime) * 1000));
	}
	else {
		promote();
	}
	return true;
}

// Build the graph and start the successor's prefetch. Called wherever the
// preload is armed; a crossfade is the one automatic reason to want the graph
// for an audio track, and crossfade 0 needs the same decoded buffer for its
// sample-accurate splice, so the graph and the decode are built for both.
function musicGaplessPrepareBuffer(next) {
	if (typeof musicAudioGraph == 'function') {
		try { musicAudioGraph(); } catch (e) {}
	}
	musicBufferPrefetch(next);
}

var musicGapless = {
	el: null, key: '', url: '', failed: 0, timer: 0, seam: 0.06, poll: 40,
	crossWant: 0, overlap: 0.15, retiring: null, retireVol: 0, fadeTimer: 0,
	fadeGain: null, fadeGainBase: 0
};

// ---- true gapless at crossfade 0 -------------------------------------------
//
// At 0 the join must be a sample-accurate butt joint, not the 150 ms element
// overlap that used to cover the next element's start latency. EVERY track is
// buffer-led, including the first: the element and the AudioContext clocks do
// not agree exactly, so an element->buffer seam dips. The current file is
// fetched from the same ahead URL the element is reading, decoded, and started
// on the AudioContext clock while its element runs as a silent clock. The
// successor's whole file is then scheduled at the exact end of the current
// buffer: the first splice from the buffer's own start plus its duration, every
// later one the same, so a little element-clock drift can never shift the beat.
// The promoted element is a silent transport clock (captured at gain 0, its
// currentTime at 0); the buffer is the sound for the whole track and feeds the
// shared compressor, so normalization, the equalizer, the visualizer and the
// remote tap keep working. A 1.5 ms ramp is the allowed de-click at the seam. A
// fetch or decode failure - or a graph that is not carrying the element - falls
// back to the element overlap.
var musicZero = {
	on: false,            // a decoded buffer owns the sound for tree.sound
	clockEl: null,        // the promoted, silent transport element
	start: 0,             // ctx time where the current buffer position 0 is
	duration: 0,          // the current buffer's duration (authoritative)
	buffer: null,         // the current track's decoded buffer (resume/seek)
	source: null,         // the current AudioBufferSourceNode
	gain: null,           // its de-click gain
	armed: false,         // a successor splice is scheduled
	spliceAt: 0,          // ctx time of the pending splice
	pendingSource: null,  // the scheduled successor source
	pendingGain: null,
	pendingBuffer: null,
	pendingKey: '',
	pendingEl: null,
	timer: 0,             // promotion timer for the pending splice
	promoting: false,     // a splice is handing the queue to the successor
	lead: 0.45,           // schedule this far before the reported end
	declick: 0.0015,      // the allowed de-click ramp, in seconds
	// The current track becomes buffer-led before its element ever sounds, so no
	// seam (including the first) crosses from an element to a buffer.
	startToken: 0,        // bumped on every start/pause/stop; a stale decode is ignored
	startKey: '',         // the file whose buffer this start prepared
	startEl: null,        // the element the start belongs to
	startOffset: 0,       // the position the buffer should start at
	startPaused: false,   // prepare only (a paused restore) vs start now
	startPending: false,  // a fetch/decode for start-current is in flight
	startTimer: 0         // the ~1.5 s fallback to the element
};

function musicGaplessKey(song) {
	return song ? musicSongKey(song) : '';
}

function musicGaplessUrl(song) {
	if (!song || !song.file) { return ''; }
	var url = '/play?track=' + encodeURIComponent(song.file);
	if (song.remote_uuid) { url += '&remote_uuid=' + encodeURIComponent(song.remote_uuid); }
	return url + '&ahead=1';
}

// The row that will follow the one now playing, including Repeat wrapping back
// to the top of the queue. Null when there is no next track to prepare.
function musicGaplessNext() {
	if (!tree || !tree.songs || !tree.songs.length) { return null; }
	if (tree.songs[1]) { return tree.songs[1]; }
	if (musicPick('.music_repeat').attr('enabled') == 'on' && tree.all_songs && tree.all_songs.length) {
		return tree.all_songs[0];
	}
	return null;
}

function musicGaplessDispose() {
	clearInterval(musicGapless.timer);
	musicGapless.timer = 0;
	// a splice scheduled from this preload has lost its successor; drop it so the
	// ordinary end can advance. The current zero buffer keeps playing.
	if (typeof musicZero != 'undefined') { musicZeroCancelPending(); }
	musicBufferPrefetchDispose();
	if (musicGapless.el) {
		try { musicGapless.el.onerror = null; } catch (e) {}
		try { musicGapless.el.removeAttribute('src'); musicGapless.el.load(); } catch (e) {}
		try { if (musicGapless.el.parentNode) { musicGapless.el.parentNode.removeChild(musicGapless.el); } } catch (e) {}
	}
	musicGapless.el = null;
	musicGapless.key = '';
	musicGapless.url = '';
	musicGapless.failed = 0;
	musicGapless.crossWant = 0;
}

// Load the successor into a hidden element. Called after every load, so a
// search or a jump to another row prepares the right next track.
function musicGaplessArm() {
	if (!tree || !tree.sound || !tree.sound.src || !tree.songs || !tree.songs.length) {
		musicGaplessDispose();
		return;
	}
	var current = tree.songs[0];
	var next = musicGaplessNext();
	if (!current || current.type != 'audio' || !next || next.type != 'audio') {
		musicGaplessDispose();
		return;
	}
	// A search can leave a list whose first row is not the file playing. The
	// ordinary end path advances that list; a preload in front of it would skip
	// a row, so only prepare a successor for the track the element really holds.
	var playing = tree.current_track || playerCacheTrackFromSrc(tree.sound.src);
	if (playing && musicGaplessKey(current) !== playing && current.file !== playing) {
		musicGaplessDispose();
		return;
	}
	var key = musicGaplessKey(next);
	if (!key) { musicGaplessDispose(); return; }
	// an unchanged preload keeps loading; a changed successor replaces it
	if (musicGapless.el && musicGapless.key === key && !musicGapless.failed) {
		musicGaplessPrepareBuffer(next);
		musicGaplessWatch();
		return;
	}
	musicGaplessDispose();
	var source = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	var el;
	try { el = source ? source.cloneNode(false) : document.createElement('video'); }
	catch (e) { el = document.createElement('video'); }
	// a hidden preload must not autoplay, inherit the current src or wear the
	// element's mute/level; it only fills its buffer until it is promoted
	el.removeAttribute('id');
	el.removeAttribute('src');
	el.removeAttribute('autoplay');
	el.removeAttribute('muted');
	el.id = 'music_gapless_next';
	el.preload = 'auto';
	el.style.display = 'none';
	try { el.setAttribute('playsinline', ''); el.setAttribute('webkit-playsinline', ''); } catch (e) {}
	musicGapless.el = el;
	musicGapless.key = key;
	musicGapless.url = musicGaplessUrl(next);
	musicGapless.failed = 0;
	el.onerror = function () { musicGapless.failed = 1; };
	// A detached element is not preloaded by every engine; keep it in the window
	// hidden so the bytes and the first frames are really there before the seam.
	var host = (typeof musicScopedEl == 'function' ? musicScopedEl('music_theatre') : document.getElementById('music_theatre')) || document.body;
	if (host && el.parentNode !== host) { try { host.appendChild(el); } catch (e) {} }
	try { el.src = musicGapless.url; el.load(); }
	catch (e) { musicGaplessDispose(); return; }
	musicGaplessPrepareBuffer(next);
	musicGaplessWatch();
}

// The seam poll. A one-second progress tick is too coarse to catch the end, so
// this runs while a preload exists and stops with it.
function musicGaplessWatch() {
	clearInterval(musicGapless.timer);
	var gapless_win = musicWindowCurrent;
	musicGapless.timer = setInterval(function () {
		if (gapless_win) { musicWindowBind(gapless_win); }
		musicGaplessTick();
	}, musicGapless.poll);
}

function musicGaplessReady() {
	var el = musicGapless.el;
	return !!(el && !musicGapless.failed && !el.error && el.readyState >= 3);
}

function musicGaplessTick() {
	if (!musicPick('#music').length) {
		musicGaplessRetireStop();
		if (typeof musicZero != 'undefined') { musicZeroStop(); }
		musicGaplessDispose();
		return;
	}
	if (!musicGapless.el || !tree || !tree.sound || tree.sound.paused || tree.sound.ended) { return; }
	// a crossfade already owns the change until its old tail is stopped
	if (musicGapless.retiring) { return; }
	var duration = tree.sound.duration;
	if (!isFinite(duration) || duration <= 0) { return; }
	var remaining = duration - tree.sound.currentTime;
	if (!musicGaplessReady()) {
		// the file never buffered; fall back to the ordinary end
		if (remaining <= musicGapless.seam) { nextTrack(); }
		return;
	}
	if (!(music_crossfade > 0)) {
		// 0 is a true gapless join: the successor's whole decoded buffer is the
		// sound and is scheduled on the context clock at the exact audible end.
		if (musicZero.armed) { return; }
		var zero_left = remaining;
		if (musicZero.on && musicZero.clockEl === tree.sound
			&& isFinite(musicZero.start) && isFinite(musicZero.duration) && musicZero.duration > 0
			&& musicVisual && musicVisual.ctx) {
			zero_left = (musicZero.start + musicZero.duration) - musicVisual.ctx.currentTime;
		}
		if (musicZeroSchedule(zero_left)) { return; }
		if (zero_left > musicGapless.overlap + 0.03) { return; }
		musicZeroFallback();
		musicGaplessCrossStart(musicGapless.overlap);
		return;
	}
	var over = Math.max(musicGapless.overlap, music_crossfade || 0);
	if (remaining > over + 0.03) { return; }
	musicGaplessCrossStart(Math.max(musicGapless.overlap, Math.min(over, remaining)));
}

// Begin the overlap a little before the current track ends. The next element
// is promoted while the old one is still playing and its handlers are dropped,
// so the old element can only be faded and stopped; `nextTrack` advances the
// queue and `musicGaplessTake` reads the overlap length from crossWant.
function musicGaplessCrossStart(seconds) {
	if (musicGapless.retiring) { return; }
	// a decoded successor is scheduled on the AudioContext clock; without one
	// the ordinary element overlap below stays in charge
	if (music_crossfade > 0 && musicBufferCrossStart(Math.max(musicGapless.overlap, seconds || 0))) { return; }
	musicGapless.crossWant = Math.max(musicGapless.overlap, seconds || 0);
	nextTrack();
}

function musicGaplessRetireStop() {
	clearInterval(musicGapless.fadeTimer);
	musicGapless.fadeTimer = 0;
	// the first retire of a buffer cross is nextTrack's own, which must leave
	// the cross it is about to start alone; any later one cancels it
	if (musicBufferCross.skipRetire > 0) { musicBufferCross.skipRetire--; }
	else if (musicBufferCross.active) { musicBufferCrossAbort(); }
	var old = musicGapless.retiring;
	musicGapless.retiring = null;
	musicGapless.fadeGain = null;
	musicGapless.fadeGainBase = 0;
	if (old) {
		try { old.volume = 0; } catch (e) {}
		try { old.pause(); } catch (e) {}
		try { if (old.parentNode) { old.parentNode.removeChild(old); } } catch (e) {}
	}
	// the graph may still hold the old element's source; the new one is now the
	// active source and the old can leave the chain
	if (typeof musicVisual != 'undefined' && musicVisual) {
		if (musicVisual.retireSource) { try { musicVisual.retireSource.disconnect(); } catch (e) {} }
		if (musicVisual.retireGain) { try { musicVisual.retireGain.disconnect(); } catch (e) {} }
		musicVisual.retireSource = null;
		musicVisual.retireGain = null;
	}
	// the retired element is gone; cache the window without it
	try { if (musicPick('#music').length) { musicContentCache(musicPick('#music').parent().html()); } } catch (e) {}
}

// Fade the old element out under the already-playing next one. The new track
// starts at the player's own level, so a graph capture in its onplaying cannot
// find it at zero and leave the room silent. A graph that already carries the
// old element fades that source's own gain, so volume normalization and the
// equalizer keep working through a crossfade.
function musicGaplessFade(old, seconds) {
	if (musicGapless.retiring && musicGapless.retiring !== old) { musicGaplessRetireStop(); }
	musicGapless.retiring = old;
	musicGapless.retireVol = (typeof old.volume == 'number' && old.volume > 0) ? old.volume : musicLocalVolume();
	musicGapless.fadeGain = (typeof musicVisual != 'undefined' && musicVisual && musicVisual.el === old && musicVisual.sourceGain)
		? musicVisual.sourceGain
		: ((typeof musicVisual != 'undefined' && musicVisual && musicVisual.retireGain) ? musicVisual.retireGain : null);
	musicGapless.fadeGainBase = musicGapless.fadeGain ? musicGapless.fadeGain.gain.value : 0;
	var len = Math.max(musicGapless.overlap, seconds || 0);
	var start = Date.now();
	var fade_win = musicWindowCurrent;
	musicGapless.fadeTimer = setInterval(function () {
		if (fade_win) { musicWindowBind(fade_win); }
		if (musicGapless.retiring !== old) { return; }
		var p = Math.min(1, (Date.now() - start) / (len * 1000));
		if (musicGapless.fadeGain) {
			try { musicGapless.fadeGain.gain.value = musicGapless.fadeGainBase * (1 - p); } catch (e) {}
		}
		else {
			try { old.volume = musicGapless.retireVol * (1 - p); } catch (e) {}
		}
		if (p >= 1) { musicGaplessRetireStop(); }
	}, 25);
}

// Stop a source and its gain without touching the transport.
function musicZeroStopNode(src, gain) {
	if (src) {
		try { src.onended = null; } catch (e) {}
		try { src.stop(); } catch (e) {}
		try { src.disconnect(); } catch (e) {}
	}
	if (gain) { try { gain.disconnect(); } catch (e) {} }
}

// Drop the scheduled successor splice. The prefetched buffer stays in
// musicBufferCross so the tick can schedule it again after a pause or a seek.
function musicZeroCancelPending() {
	if (musicZero.timer) { clearTimeout(musicZero.timer); musicZero.timer = 0; }
	var src = musicZero.pendingSource, gain = musicZero.pendingGain;
	musicZero.pendingSource = null;
	musicZero.pendingGain = null;
	musicZero.pendingBuffer = null;
	musicZero.pendingKey = '';
	musicZero.pendingEl = null;
	musicZero.armed = false;
	musicZeroStopNode(src, gain);
}

// The zero splice is only available when the running graph carries the playing
// element (so the buffer feeds the same compressor and the clock element can be
// captured silent) and the current row is an audio track.
function musicZeroWanted() {
	if (music_crossfade > 0) { return false; }
	if (typeof musicVisual == 'undefined' || !musicVisual) { return false; }
	var ctx = musicVisual.ctx;
	if (!ctx || ctx.state == 'closed' || ctx.state != 'running') { return false; }
	if (!musicVisual.compressor) { return false; }
	if (!tree || !tree.sound || !tree.songs || !tree.songs.length) { return false; }
	if (!tree.songs[0] || tree.songs[0].type != 'audio') { return false; }
	if (musicVisual.el !== tree.sound) { return false; }
	return true;
}

// Schedule the decoded successor on the context clock at the exact end of the
// current track. The first join reads the element clock; every later one reads
// the buffer chain's own start + duration. Returns false when there is no
// decoded successor yet (so the caller may wait or fall back).
function musicZeroSchedule(remaining) {
	if (musicZero.armed) { return true; }
	if (!(remaining <= musicZero.lead)) { return false; }
	if (!musicZeroWanted()) { return false; }
	var next = musicGaplessNext();
	if (!next || next.type != 'audio') { return false; }
	var key = musicGaplessKey(next);
	if (!key || musicBufferCross.key !== key || !musicBufferCross.buffer) { return false; }
	var ctx = musicVisual.ctx;
	var buffer = musicBufferCross.buffer;
	if (!buffer || !isFinite(buffer.duration) || buffer.duration <= 0) { return false; }
	// The element's currentTime is the position being heard; a buffer started at
	// ctx time T is heard at T + outputLatency. Subtract that latency from the
	// first element->buffer join so the successor's first sample lands on the
	// outgoing element's last one instead of a sink-buffer behind it. A later
	// buffer->buffer join is already in context time and needs no offset.
	var latency = 0;
	try {
		latency = (isFinite(ctx.outputLatency) && ctx.outputLatency > 0)
			? ctx.outputLatency : (isFinite(ctx.baseLatency) ? ctx.baseLatency : 0);
	}
	catch (e) { latency = 0; }
	if (!(latency >= 0 && latency < 0.25)) { latency = 0; }
	var at;
	if (musicZero.on && musicZero.clockEl === tree.sound
		&& isFinite(musicZero.start) && isFinite(musicZero.duration) && musicZero.duration > 0) {
		at = musicZero.start + musicZero.duration;
	}
	else {
		var dur = tree.sound.duration;
		if (!isFinite(dur) || dur <= 0) { return false; }
		at = ctx.currentTime + Math.max(0, (dur - tree.sound.currentTime) - latency);
	}
	if (!isFinite(at) || at < ctx.currentTime + 0.005) { return false; }
	var src = null, gain = null;
	try {
		src = ctx.createBufferSource();
		gain = ctx.createGain();
		src.buffer = buffer;
		// the de-click: a 1.5 ms ramp into the successor's first sample
		gain.gain.setValueAtTime(0, at);
		gain.gain.linearRampToValueAtTime(1, at + musicZero.declick);
		src.connect(gain);
		gain.connect(musicVisual.compressor);
		src.start(at);
	}
	catch (e) {
		musicZeroStopNode(src, gain);
		return false;
	}
	musicZero.pendingSource = src;
	musicZero.pendingGain = gain;
	musicZero.pendingBuffer = buffer;
	musicZero.pendingKey = key;
	musicZero.pendingEl = musicGapless.el;
	musicZero.spliceAt = at;
	musicZero.armed = true;
	try { playerCacheSaver(undefined, true); } catch (e) {}
	// promote the successor exactly when the buffer sounds; a few ms after the
	// seam so the outgoing element's own final samples are never cut short
	// promote at the splice's audible moment, not its context schedule time
	var delay = Math.max(0, (at + latency - ctx.currentTime) * 1000 + 8);
	var zero_win = musicWindowCurrent;
	musicZero.timer = setTimeout(function () {
		if (zero_win) { musicWindowBind(zero_win); }
		musicZeroPromote();
	}, delay);
	return true;
}

// At the splice the buffer is already sounding. Promote the successor element
// as a silent clock, advance the queue, and stop the outgoing source. The
// element never makes a sound: it is captured at gain 0 (musicAudioGraph).
function musicZeroPromote() {
	musicZero.timer = 0;
	if (!musicZero.armed) { return; }
	var el = musicZero.pendingEl;
	var old = tree ? tree.sound : null;
	// the successor is still the row Next will promote (tree.songs[1], or the
	// repeat wrap); a search that moved the queue must not splice the wrong file
	var next = musicGaplessNext();
	if (!el || !old || !next || musicGaplessKey(next) !== musicZero.pendingKey
		|| musicGapless.el !== el || musicGapless.key !== musicZero.pendingKey) {
		// the queue moved under the splice: stop it and leave the element path
		musicZeroCancelPending();
		return;
	}
	var prevsrc = musicZero.source, prevgain = musicZero.gain;
	var src = musicZero.pendingSource, gain = musicZero.pendingGain;
	var buffer = musicZero.pendingBuffer;
	var promotedKey = musicZero.pendingKey;
	musicZero.armed = false;
	musicZero.pendingSource = null;
	musicZero.pendingGain = null;
	musicZero.pendingBuffer = null;
	musicZero.pendingKey = '';
	musicZero.pendingEl = null;
	musicZero.on = true;
	musicZero.clockEl = el;
	musicZero.source = src;
	musicZero.gain = gain;
	musicZero.buffer = buffer;
	musicZero.start = musicZero.spliceAt;
	musicZero.duration = (buffer && isFinite(buffer.duration) && buffer.duration > 0) ? buffer.duration : 0;
	// the promoted file is now the current one, so a later pause/resume restarts
	// this buffer instead of re-fetching it through start-current
	musicZero.startKey = promotedKey;
	try { playerCacheSaver(undefined, true); } catch (e) {}
	musicZeroStopNode(prevsrc, prevgain);
	// advance the queue through the ordinary next track; the take promotes the
	// preload with crossWant 0 (no overlap) and mediaMaker plays the muted clock
	musicGapless.crossWant = 0;
	musicZero.promoting = true;
	try { nextTrack(); }
	catch (e) {}
	finally { musicZero.promoting = false; }
	// The outgoing element was left hidden and unpaused by the take; remove it
	// once its own media has ended, so its final samples are never cut.
	if (old && old !== tree.sound) {
		var drop = function () {
			try { if (old.parentNode) { old.parentNode.removeChild(old); } } catch (e) {}
		};
		try { old.onended = drop; } catch (e) {}
		try { if (old.ended) { drop(); } } catch (e) {}
		setTimeout(drop, 1500);
	}
	if ((!tree || tree.sound !== el) && musicZero.clockEl === el) {
		// the preload was not ready and no newer load took the buffer over: stop
		// the buffer and let the ordinary load carry the track rather than
		// doubling it with a silent element
		musicZeroStop();
	}
}

// Start the current track's buffer at `offset` seconds, with its position 0
// anchored so the next splice is scheduled from the buffer itself.
function musicZeroPlayFrom(offset) {
	var ctx = (typeof musicVisual != 'undefined' && musicVisual) ? musicVisual.ctx : null;
	var buffer = musicZero.buffer;
	if (!ctx || !buffer || !isFinite(buffer.duration) || buffer.duration <= 0) { return false; }
	offset = Math.max(0, Math.min(offset || 0, buffer.duration));
	if (offset >= buffer.duration - 0.001) { return false; }
	musicZeroStopNode(musicZero.source, musicZero.gain);
	musicZero.source = null;
	musicZero.gain = null;
	var now = ctx.currentTime;
	var src = null, gain = null;
	try {
		src = ctx.createBufferSource();
		gain = ctx.createGain();
		src.buffer = buffer;
		// resuming mid-sample: a 1.5 ms ramp in, the same allowed de-click
		gain.gain.setValueAtTime(0, now);
		gain.gain.linearRampToValueAtTime(1, now + musicZero.declick);
		src.connect(gain);
		gain.connect(musicVisual.compressor);
		src.start(now, offset);
	}
	catch (e) { musicZeroStopNode(src, gain); return false; }
	musicZero.source = src;
	musicZero.gain = gain;
	musicZero.start = now - offset;
	musicZero.duration = buffer.duration;
	return true;
}

// A pause stops the buffer; the element freeze is the position to resume from.
function musicZeroPause() {
	// a splice may already be scheduled before the first buffer has played
	musicZeroCancelPending();
	if (!musicZero.on) { return; }
	musicZeroStopNode(musicZero.source, musicZero.gain);
	musicZero.source = null;
	musicZero.gain = null;
}

// A resume restarts the buffer at the element's frozen currentTime.
function musicZeroResume() {
	if (!musicZero.on || musicZero.clockEl !== tree.sound) { return false; }
	if (musicZero.source) { return false; }
	return musicZeroPlayFrom(tree.sound.currentTime);
}

// A seek stops the old buffer and re-anchors a fresh one at the new position.
function musicZeroSeek() {
	if (!musicZero.on || musicZero.clockEl !== tree.sound) {
		// a seek in the first-transition window still cancels a scheduled splice;
		// the tick will schedule a fresh one at the new position
		if (musicZero.armed) { musicZeroCancelPending(); }
		return;
	}
	musicZeroCancelPending();
	musicZeroStopNode(musicZero.source, musicZero.gain);
	musicZero.source = null;
	musicZero.gain = null;
	// remember where the person moved to, so a play before the element applies
	// the seek still starts the buffer at the new position
	if (isFinite(tree.sound.currentTime)) { musicZero.startOffset = Math.max(0, tree.sound.currentTime); }
	if (!tree.sound.paused && tree.sound.state != 0) { musicZeroPlayFrom(tree.sound.currentTime); }
}

// Stop the zero chain entirely (Next, Previous, a new load, or leaving 0). The
// clock element may still be the live one; hand its own sound back if so.
function musicZeroStop() {
	musicZeroCancelPending();
	// a start-current fetch/decode still in flight must not apply after the stop
	musicZero.startToken++;
	if (musicZero.startTimer) { clearTimeout(musicZero.startTimer); musicZero.startTimer = 0; }
	musicZero.startPending = false;
	musicZero.startPaused = false;
	musicZero.startKey = '';
	musicZero.startEl = null;
	var src = musicZero.source, gain = musicZero.gain;
	musicZero.source = null;
	musicZero.gain = null;
	musicZeroStopNode(src, gain);
	var clock = musicZero.clockEl;
	musicZero.on = false;
	musicZero.clockEl = null;
	musicZero.buffer = null;
	musicZero.start = 0;
	musicZero.duration = 0;
	if (clock && typeof musicVisual != 'undefined' && musicVisual && tree && tree.sound === clock) {
		if (musicVisual.el === clock && musicVisual.sourceGain) {
			try {
				var now = musicVisual.ctx ? musicVisual.ctx.currentTime : 0;
				musicVisual.sourceGain.gain.cancelScheduledValues(now);
				musicVisual.sourceGain.gain.setValueAtTime(1, now);
			}
			catch (e) { try { musicVisual.sourceGain.gain.value = 1; } catch (e2) {} }
		}
		try { if (typeof musicVolumeApply == 'function') { musicVolumeApply(); } } catch (e) {}
	}
}

// The successor could not be decoded in time: hand the current track's tail
// back to its element and let the short element overlap own the change.
function musicZeroFallback() {
	var was = musicZero.on && musicZero.clockEl === tree.sound;
	var el = musicZero.clockEl;
	musicZeroCancelPending();
	musicZero.startKey = '';
	if (!was) { return; }
	musicZeroStopNode(musicZero.source, musicZero.gain);
	musicZero.source = null;
	musicZero.gain = null;
	musicZero.on = false;
	musicZero.clockEl = null;
	musicZero.buffer = null;
	musicZero.start = 0;
	musicZero.duration = 0;
	if (el && typeof musicVisual != 'undefined' && musicVisual
		&& musicVisual.el === el && musicVisual.sourceGain) {
		try {
			var now = musicVisual.ctx ? musicVisual.ctx.currentTime : 0;
			musicVisual.sourceGain.gain.cancelScheduledValues(now);
			musicVisual.sourceGain.gain.setValueAtTime(1, now);
		}
		catch (e) { try { musicVisual.sourceGain.gain.value = 1; } catch (e2) {} }
	}
	try { if (typeof musicVolumeApply == 'function') { musicVolumeApply(); } } catch (e) {}
}

// The element's onended must not advance while the buffer chain owns the change.
// At the very end of the queue (no successor), it must, so the player can stop.
function musicZeroSuppressEnd(el) {
	if (!musicZero) { return false; }
	if (musicZero.armed) { return true; }
	if (musicZero.clockEl === el && musicGapless.el && isFinite(el.duration) && el.duration > 0 && musicGaplessNext()) { return true; }
	return false;
}

// ---- the current track, buffer-led from its first sample -------------------
//
// The element and the AudioContext clocks do not agree exactly, so an
// element->buffer seam dips (about 90 ms on the table). At crossfade 0 the first
// track is therefore decoded exactly like its successor: the element is started
// as the silent transport clock and the whole file is heard from the buffer, so
// every seam, including the first, is buffer->buffer. The element may not sound
// before the buffer is ready; a failed or slow decode falls back to the
// ordinary element play, so a remote or undecodable file still plays.

// A captured clock element must not sound. Capturing is what normally zeroes it,
// but #video is reused track to track, so an already-captured source keeps its
// old gain; force it to zero whenever the element becomes the clock.
function musicZeroStartSilence(el) {
	if (typeof musicVisual == 'undefined' || !musicVisual) { return; }
	if (musicVisual.el !== el || !musicVisual.sourceGain || !musicVisual.ctx) { return; }
	try {
		var now = musicVisual.ctx.currentTime;
		musicVisual.sourceGain.gain.cancelScheduledValues(now);
		musicVisual.sourceGain.gain.setValueAtTime(0, now);
	}
	catch (e) { try { musicVisual.sourceGain.gain.value = 0; } catch (e2) {} }
}

// Start the element (once) as a silent clock and the decoded buffer at `offset`.
function musicZeroStartElAndBuffer(el, offset) {
	if (!musicZero.on || musicZero.clockEl !== el || !musicZero.buffer) { return false; }
	// capture the graph while the clock is defined, so the element joins at gain
	// 0, then make sure an already-captured source is silenced too
	if (typeof musicAudioGraph == 'function') { try { musicAudioGraph(); } catch (e) {} }
	musicZeroStartSilence(el);
	try { musicVolumeApply(); } catch (e) {}
	if (el.paused) { musicPlay(); }
	if (!musicZeroPlayFrom(offset)) { return false; }
	return true;
}

// The current track could not be decoded (or took too long): release any
// prepared zero state and let the ordinary element play own the sound.
function musicZeroStartFallback(token, el) {
	if (token !== musicZero.startToken) { return; }
	// a paused prepare that timed out must not start a track nobody asked to play
	var was_paused = musicZero.startPaused;
	musicZero.startToken++;
	if (musicZero.startTimer) { clearTimeout(musicZero.startTimer); musicZero.startTimer = 0; }
	musicZero.startPending = false;
	musicZero.startPaused = false;
	musicZero.startKey = '';
	musicZero.startEl = null;
	if (musicZero.on && musicZero.clockEl === el) { musicZeroStop(); }
	try { musicVolumeApply(); } catch (e) {}
	if (!was_paused) { musicPlay(); }
}

// The current file finished decoding. If the row moved under us the token/key
// guard rejects it; otherwise the buffer owns the sound and the element becomes
// the silent clock from the element's own offset.
function musicZeroStartResolve(token, buffer, offset) {
	if (token !== musicZero.startToken) { return; }
	var el = tree ? tree.sound : null;
	var song = (tree && tree.songs) ? tree.songs[0] : null;
	if (!el || el !== musicZero.startEl || !song || song.type != 'audio'
		|| musicGaplessKey(song) !== musicZero.startKey) { return; }
	if (musicZero.startTimer) { clearTimeout(musicZero.startTimer); musicZero.startTimer = 0; }
	musicZero.startPending = false;
	var only = musicZero.startPaused;
	musicZero.startPaused = false;
	if (!buffer || !isFinite(buffer.duration) || buffer.duration <= 0) {
		musicZeroStartFallback(token, el);
		return;
	}
	var ctx = (typeof musicVisual != 'undefined' && musicVisual) ? musicVisual.ctx : null;
	if (!ctx || ctx.state != 'running' || !musicVisual.compressor) {
		musicZeroStartFallback(token, el);
		return;
	}
	// a restore passes its saved currentTime because the element may not answer
	// for its position before metadata; a new track starts at 0
	var at = Math.max(0, offset || 0);
	musicZero.on = true;
	musicZero.clockEl = el;
	musicZero.buffer = buffer;
	musicZero.duration = buffer.duration;
	musicZero.start = 0;
	if (typeof musicAudioGraph == 'function') { try { musicAudioGraph(); } catch (e) {} }
	musicZeroStartSilence(el);
	try { musicVolumeApply(); } catch (e) {}
	// a paused restore only prepares the buffer; the next play starts both
	if (only) { return; }
	if (!musicZeroStartElAndBuffer(el, at)) {
		musicZeroStartFallback(musicZero.startToken, el);
	}
}

// Fetch and decode the CURRENT row at the same ahead URL the element reads, then
// start the element and the buffer together. `offset` is 0 for a new track and
// the restored/saved currentTime for a restore; `paused` prepares without
// starting. Returns true while a start is in flight or the buffer owns the
// sound, false when the ordinary element play must own it.
function musicZeroStartCurrent(offset, paused) {
	if (music_crossfade > 0) { return false; }
	// the splice's own promotion already started this track's buffer; mediaMaker
	// must start only the silent clock, not restart the buffer from zero
	if (musicZero.promoting) { return false; }
	if (!tree || !tree.sound || !tree.songs || !tree.songs.length) { return false; }
	var song = tree.songs[0];
	if (!song || song.type != 'audio' || !song.file) { return false; }
	var key = musicGaplessKey(song);
	if (!key) { return false; }
	var el = tree.sound;
	offset = Math.max(0, offset || 0);
	paused = !!paused;
	// a prepared buffer for this same row starts without another decode
	if (musicZero.on && musicZero.clockEl === el && musicZero.buffer
		&& musicZero.startKey === key) {
		if (paused) { musicZero.startPaused = true; return true; }
		musicZero.startPaused = false;
		// a restore may ask to play before the element can answer for its saved
		// position; the offset the buffer was prepared at is then the right one
		var from = offset;
		if (!(from > 0) && musicZero.startOffset > 0) { from = musicZero.startOffset; }
		return musicZeroStartElAndBuffer(el, from);
	}
	// a start already in flight for this row: a later play just asks it to begin
	if (musicZero.startPending && musicZero.startEl === el && musicZero.startKey === key) {
		if (!paused) { musicZero.startPaused = false; }
		return true;
	}
	// make sure the context exists and is running (a click is a gesture), so the
	// buffer can start and the element can be captured as the silent clock
	if (typeof musicAudioGraph == 'function') { try { musicAudioGraph(); } catch (e) {} }
	var ctx = (typeof musicVisual != 'undefined' && musicVisual) ? musicVisual.ctx : null;
	if (!ctx || ctx.state != 'running' || typeof ctx.decodeAudioData != 'function') { return false; }
	var url = musicGaplessUrl(song);
	if (!url || typeof fetch != 'function') { return false; }
	var token = ++musicZero.startToken;
	musicZero.startKey = key;
	musicZero.startEl = el;
	musicZero.startOffset = offset;
	musicZero.startPaused = paused;
	musicZero.startPending = true;
	if (musicZero.startTimer) { clearTimeout(musicZero.startTimer); }
	// the element must not stay silent forever: after ~1.5 s the ordinary play
	// takes over, so a remote or undecodable file still sounds
	var zero_start_win = musicWindowCurrent;
	musicZero.startTimer = setTimeout(function () {
		if (zero_start_win) { musicWindowBind(zero_start_win); }
		musicZeroStartFallback(token, el);
	}, 1500);
	fetch(url, { credentials: 'same-origin' })
		.then(function (res) {
			if (!res || !res.ok) { throw new Error('start ' + (res ? res.status : 'failed')); }
			return res.arrayBuffer();
		})
		.then(function (bytes) {
			if (token !== musicZero.startToken) { return null; }
			return musicBufferDecode(ctx, bytes);
		})
		.then(function (buffer) {
			if (zero_start_win) { musicWindowBind(zero_start_win); }
			if (!buffer || token !== musicZero.startToken) { return; }
			musicZeroStartResolve(token, buffer, offset);
		})
		.catch(function () {
			if (zero_start_win) { musicWindowBind(zero_start_win); }
			if (token === musicZero.startToken) { musicZeroStartFallback(token, el); }
		});
	return true;
}

// Take the preloaded element as #video. `head` is the row that was playing
// before the queue advanced; when the list had already moved on under the
// element (a search that excluded the current track), the ordinary path owns
// the change. Returns false when the row it holds is not the one now at the
// head of the queue or it is not buffered enough to start; the caller then
// falls back to the ordinary load.
function musicGaplessTake(head) {
	var over = musicGapless.crossWant || 0;
	musicGapless.crossWant = 0;
	var playing = tree && (tree.current_track || playerCacheTrackFromSrc(tree.sound ? tree.sound.src : ''));
	if (head && playing && musicGaplessKey(head) !== playing && head.file !== playing) { return false; }
	var song = tree && tree.songs ? tree.songs[0] : null;
	if (!song || !musicGapless.el || musicGapless.failed) { return false; }
	if (!musicGapless.url || musicGapless.url !== musicGaplessUrl(song)) { return false; }
	if (!musicGaplessReady()) { return false; }
	var old = tree.sound;
	var el = musicGapless.el;
	clearInterval(musicGapless.timer);
	musicGapless.timer = 0;
	// the old element is about to lose #video; drop the handlers that would
	// advance the queue or stop the stream a second time
	try {
		old.onended = null; old.onpause = null; old.onplaying = null;
		old.onerror = null; old.onloadedmetadata = null;
	} catch (e) {}
	// A crossfade keeps the old element playing under the new one; the ordinary
	// path stops it here, because the next begins at the seam.
	var zero_promote = !!(typeof musicZero != 'undefined' && musicZero.promoting);
	if (!over && !zero_promote) { try { old.pause(); } catch (e) {} }
	var take_active = musicWindowIsActive(musicWindowCurrent);
	if (take_active && musicStream.active) { musicStreamStop(); }
	if (take_active && !over && !zero_promote) { musicKeepalive(false); }
	// the promoted element inherits the window's own attributes (miss, type,
	// theatre_mode and the inline styles); only its identity and source differ
	try {
		for (var i = 0; i < old.attributes.length; i++) {
			var a = old.attributes[i];
			if (a.name == 'id' || a.name == 'src') { continue; }
			el.setAttribute(a.name, a.value);
		}
	} catch (e) {}
	el.removeAttribute('autoplay');
	// the subtitle track is a child of the element it belongs to; move it rather
	// than cloning it, so its id is never in the document twice and a later film
	// still finds its cues
	var track = old.querySelector ? old.querySelector('track') : null;
	if (track && el.appendChild) { try { el.appendChild(track); } catch (e) {} }
	old.id = '';
	el.id = 'video';
	try {
		if (over || zero_promote) {
			// Removing a playing element from the document pauses it, so the old one
			// stays where it is, hidden, until the fade ends; the new element goes in
			// front of it and takes the player's id.
			if (old.parentNode) { old.parentNode.insertBefore(el, old); }
			else if (musicPick('#music_theatre').length) { musicPick('#music_theatre').append(el); }
			try { old.style.display = 'none'; } catch (e) {}
		}
		else if (old.parentNode) { old.parentNode.replaceChild(el, old); }
		else {
			// a re-render can leave the playing element detached; put the promoted
			// element where the window's own #video is rather than growing a second one
			var live = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
			if (live && live !== el && live.parentNode) { live.parentNode.replaceChild(el, live); }
			else if (musicPick('#music_theatre').length) { musicPick('#music_theatre').append(el); }
		}
	}
	catch (e) {}
	tree.sound = el;
	musicGapless.el = null;
	musicGapless.key = '';
	musicGapless.url = '';
	// the new element is loaded and at 0: mediaMaker adopts it without touching
	// its src or its buffered range. Its level is set before the graph can
	// capture it, so a crossfade never starts from silence.
	// The old is marked as retiring before the new plays, so its onplaying can
	// put the new source beside the old one in the graph instead of replacing it.
	if (over) { musicGapless.retiring = old; }
	// A buffer cross holds the promoted element silent until the buffer hands
	// the sound over, so the element must join the graph before it can make a
	// native sound. A failed capture falls back to the element fade.
	var buffer_cross = false;
	if (over && musicBufferCross.active) {
		musicBufferCross.el = el;
		if (typeof musicAudioGraph == 'function') { try { musicAudioGraph(); } catch (e) {} }
		buffer_cross = !!(typeof musicVisual != 'undefined' && musicVisual
			&& musicVisual.el === el && musicVisual.sourceGain);
		if (!buffer_cross) { musicBufferCrossAbort(); }
	}
	// Without a buffer, capture the promoted element into the shared graph while
	// it is still paused. Taking an element that is already playing into the graph
	// moves its audio mid-stream and leaves a gap; capturing it here connects the
	// new source before it makes a sound, and the old source stays connected
	// (moved to retireSource/retireGain) so the element fade has something to
	// fade. The onplaying capture then finds the source already in place.
	if (!buffer_cross && over && typeof musicAudioGraph == 'function' && musicGraphWanted()
		&& typeof musicVisual != 'undefined' && musicVisual
		&& musicVisual.el === old && musicVisual.source) {
		try { musicAudioGraph(); } catch (e) {}
	}
	musicVolumeApply();
	mediaMaker({ method: 'gapless' });
	if (buffer_cross) { musicBufferCrossPromote(el); }
	else if (over) { musicGaplessFade(old, over); }
	return true;
}

var interval;

function mediaMaker(data) {
	if (typeof data != 'object') { data = {}; }
	var time = data['time'];
	var timestamp = data['timestamp'] || Date.now();
	var method = data['method'];
	// Every handler this load installs belongs to THIS window. An element event
	// can fire long after another window has become the working one, so each
	// callback rebinds its window before it reads tree/plays/seeks.
	var win_id = musicWindowCurrent;
	// A paused track does not need the full display tick every second: the clock is
	// not moving and the same bar value is repainted. Run the heavy DOM walk once
	// every few seconds while paused (the first tick after a pause still runs, and
	// resuming resets the cadence), which is where the Music-open CPU burn was.
	var MUSIC_DISPLAY_PAUSED_MS = 4000;
	function musicDisplayPausedTickSkip(state, paused, now) {
		if (!paused) { state.paused_at = 0; return false; }
		if (state.paused_at && (now - state.paused_at) < MUSIC_DISPLAY_PAUSED_MS) { return true; }
		state.paused_at = now;
		return false;
	}
	var display_tick_state = { paused_at: 0 };
	var in_window = function (fn) {
		return function () {
			if (win_id && typeof musicWindowBind == 'function') { musicWindowBind(win_id); }
			return fn.apply(this, arguments);
		};
	};
	// a new load owns the player; a crossfade's old tail and any crossfade-0
	// buffer splice must stop with it. A benign re-render leaves the playing
	// media untouched, so the buffer-led chain must survive it.
	if (method != 'gapless') {
		if (method != 'benign' && typeof musicZero != 'undefined') { musicZeroStop(); }
		musicGaplessRetireStop();
	}
	var file = data['file'] || (tree.songs[0] ? tree.songs[0].file : undefined);
	// a restore hands its position over as `currentTime` (a chapter seek hands
	// it over as `time`); the element is told where to start either way, so it
	// never plays the first second of the track before the seek lands
	if (time === undefined) { time = data['currentTime']; }
	var uri_track = encodeURIComponent(file);
	if (mao['srv'] == 'on') {
		$.ajax({
			url: '/play?track=' + uri_track,
			success: function(response) {}
		});
	}
	if (1 == 1) {
		var id = 'video';
		var vid = $('#' + id);
		var window_id;

		if (file) {
			var url = '/play?track=' + uri_track;

			tree.sound = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
			if (data['state'] != 0) {
				musicPick('#play_logo').attr('src', jawnosPauseIcon());
			}
			// 'benign' leaves the media untouched (a search re-render must not restart
			// the track). 'restore' is the page-load path: it loads the saved track and
			// resumes when the player was left playing, overriding any stale src the
			// served window carried, but does not re-announce it remotely.
			if (method != 'benign') {

				// a video that keeps the engine's own sound must not be loaded into an
				// element an earlier track has already handed to Web Audio
				if (musicNativeVideoWanted()) {
					var native_element = musicNativeVideoElement();
					if (native_element) { tree.sound = native_element; }
				}

				var playing_row = tree.songs[0] || {};
				if (playing_row.type == 'audio') {
					musicPick('#music_library').show();
					musicPick('#video').hide();
					musicPick('#video').attr('type', 'audio');
					musicPick('#album_cover').show();
				}
				else {
					musicPick('#video').attr('type', 'video').show();

					musicPick('#album_cover').hide();
				}
				musicScreenApply();

				tree.current_track = musicSongKey(tree.songs[0]);

				if (data['state'] != 0) {
					tree.sound.state = 1;
				}
				else {
					tree.sound.state = 0;
				}
				tree.sound.saved_volume = master_volume;
				// Set the final level once. WebKit maps the element's volume and
				// muted flag onto its Pulse stream and does not reliably take a later
				// change back: a transient mute or near-zero volume for the autoplay
				// handshake left streams at 1% or muted with the button off. When the
				// shared graph carries the element, this keeps the element at full
				// gain and puts the real level in the graph, where WebKit cannot see
				// (or remember) it. If the browser refuses an unmuted autoplay the
				// track simply waits for a press, which is better than playing
				// silently.
				musicVolumeApply();
				// a new file gets a fresh try at the ahead tap even if the last one failed
				musicAhead.failed = false;
				musicAhead.failedAt = 0;
				// a new file has its own presentation lag; the last track's measurement
				// must not hold Me back or lead the room until this one is measured
				musicPicture.lag = 0;
				musicPicture.raw = 0;
				musicPicture.at = 0;
				musicPicture.ct = 0;
				musicPicture.pending = 0;

				if (playing_row.remote_uuid) {
					url += '&remote_uuid=' + playing_row.remote_uuid;
				}

				// #video gets no src in the engine-primary path, so the seek preview has
				// no stream to ask for a frame. Keep the /play URL (which also answers
				// &thumb=ya&position=) for the hover preview and the engine frame.
				tree.sound.preview_src = url;

				// An engine-only container (AVI/MPG) in Compatibility or Engine has
				// the engine overlay as its media. #video must not try to open the
				// file: its load error fired onerror, which tore the overlay down.
				// A blank element still answers canPlayType for the probe.
				var engine_primary_load = !!(playing_row && playing_row.type == 'video'
					&& musicEngineOnlyFile(file)
					&& (music_video.local_engine || 'compat') != 'browser');
				if (engine_primary_load) {
					try { tree.sound.removeAttribute('src'); } catch (e) {}
					try { tree.sound.load(); } catch (e) {}
				}
				else if (method != 'gapless') {
					tree.sound.src = url
				}
				if (musicWindowIsActive(win_id)) { musicVideoStop(); }
				if (method != 'benign' && musicWindowIsActive(win_id)) { musicBaselineReset(); musicBaselineStart(); }
				// The previous film's track still holds its cues and its showing mode,
				// and the browser keeps drawing the last one over whatever is put on
				// screen next - the theatre a search re-shows, or a reload that
				// restores the stopped picture, put the last line of the last thing
				// watched back. A new film starts from a bare track; only a film is
				// asked for subtitles, so a song never leaves one pending or painted.
				// A container only the engine can open has no browser-parsable text
				// track; TrackStart fetches its sidecar and draws the cues in the
				// overlay instead (chapters still come from the probe).
				musicSubtitleReset();
				if (tree.songs[0] && tree.songs[0].type == 'video') {
					musicSubtitleTrackStart(url, tree.songs[0]);
				}
				tree.sound.video = true;
				tree.sound.html5 = true;
				tree.sound.playbackRate = 1;
				// a gapless adoption is already at the head of a buffered file; a seek
				// back to 0 would only make the browser re-arm the pipeline
				if (method != 'gapless') { tree.sound.currentTime = time || 0; }
				tree.sound.start_at = (time || 0);
				tree.sound.queued = 0;
				// a new track, so the saved position must be rewritten at once rather
				// than up to five seconds later
				tree.cache_dirty = true;
				tree.sound.sync_cursor = null;
				tree.sound.sync_wall = 0;
				musicVideoEnhanceApply();
				if (tree.songs[0] && tree.songs[0].type == 'video') {
					if (musicWindowIsActive(win_id)) {
						music_video_want_play = (data['state'] != 0) ? 1 : 0;
						musicVideoStart();
					}
				}
				else if (musicWindowIsActive(win_id)) { musicVideoStop(); }
				// The native child (when the shell offers it) is a mirror of this
				// browser <video>, never of the engine MSE overlay. Sync decides.
				if (musicWindowIsActive(win_id)) { try { musicVideoEmbedSync(); } catch (e) {} }
				// the seek bar is only redrawn by the playing interval, which does not run
				// while paused, so a paused restore would otherwise leave it sitting at 0
				// even though the track is at its saved position
				tree.sound.onloadedmetadata = in_window(function() {
					var m = musicPick('#video').attr('miss');
					var bar = m ? (typeof musicScopedEl == 'function' ? musicScopedEl(m + '_position') : document.getElementById(m + '_position')) : null;
					if (bar && tree.sound.duration) {
						$(bar).val(tree.sound.currentTime / tree.sound.duration * 100);
					}
					// the element can answer for its position now, so a paused restore
					// is written for real instead of the zero saved while loading
					if (tree.sound.state == 0) { playerCacheSaver(undefined, true); }
					// a restore can land at the end of a film; the final cue is still
					// "active" there, and the browser would paint it again
					if (tree.sound.ended) { musicSubtitleHide(); }
				});
				// A seek empties the element's buffered sound; the Me delay line still
				// holds the pre-seek moment and would replay it. Drop it and measure the
				// picture again at the new position.
				if (!tree.sound._lead_seek) {
					tree.sound._lead_seek = 1;
					tree.sound.addEventListener('seeked', in_window(function() {
						musicGaplessRetireStop();
						if (typeof musicZero != 'undefined') { musicZeroSeek(); }
						if (musicVisual && musicVisual.localDelay) { try { musicVisual.localDelay.delayTime.value = 0; } catch (e) {} }
						musicPictureWatch();
						musicLocalDelayApply();
					}));
				}
				if (data['state'] != 0) {
					// At crossfade 0 the current track must be buffer-led before its
					// element makes a sound: start-current decodes the same file the
					// element already holds, then starts the element as a silent clock
					// and the buffer together. A failed or slow decode falls back to the
					// ordinary element play. A gapless promotion is already buffer-led,
					// so start-current declines while musicZero.promoting is set.
					var zero_led = false;
					if (musicWindowIsActive(win_id)) { try { zero_led = musicZeroStartCurrent(time || 0, false); } catch (e) { zero_led = false; } }
					if (!zero_led) {
						// no mute/volume trick here: WebKit would carry it onto the stream
						musicPlay();
					}
				}
				else {
					// a paused restore prepares the buffer (without starting it) so
					// the next play is buffer-led instead of sounding from the element
					if (musicWindowIsActive(win_id)) { try { musicZeroStartCurrent(time || 0, true); } catch (e) {} }
				}
				if (method != 'restore' && musicWindowIsActive(win_id)) {
					remoteTrackToggle({
						file: file,
						toggle: 'on',
						seek: tree.sound.currentTime
					});
				}
			}
			if (musicPick('#video').attr('theatre_mode') == 'on') {
				theatreModeOn();
			}
			else {
				theatreModeOff();
			}
			// a restored full screen goes back on after the theatre decides the
			// player's ordinary dress; the pending flag is only set by the reload's
			// own restore, so a track change never puts it on
			musicFullscreenRestoreApply();
			tree.sound.onplaying = in_window(function() {
				tree.sound.state = 1;
				var active = musicWindowIsActive(win_id);
				if (active && tree.songs && tree.songs[0] && tree.songs[0].type == 'video') { music_video_want_play = 1; }
				musicVideoResume();
				// The context may have been parked while the player was idle; wake it
				// before the element's sound is expected, and mark the graph busy.
				musicAudioIdleReset();
				musicAudioResume();
				// the picture's own lag drives the Me delay and the remote lead
				if (active) { musicPictureWatch(); }
				// a resume starts with the delay line dropped, so the pre-pause tail
				// cannot play over the new picture; it ramps back to the measured lag
				if (musicVisual && musicVisual.localDelay) { try { musicVisual.localDelay.delayTime.value = 0; } catch (e) {} }
				musicLocalDelayApply();
				tree.sound.sync_cursor = null;
				tree.sound.sync_wall = 0;
				musicKeepalive(true);
				musicVolumeApply();
				// At crossfade 0 the buffer is the sound and the element a silent clock;
				// make sure the clock is captured (at gain 0) even when no other feature
				// wanted the graph.
				if (typeof musicZero != 'undefined' && musicZero.clockEl === tree.sound
					&& typeof musicAudioGraph == 'function') { try { musicAudioGraph(); } catch (e) {} }
				// A resume in zero mode restarts the decoded buffer at the element's
				// frozen position; a fresh promotion already has its source playing.
				// If an idle-parked context is still resuming, wait for it so the
				// buffer starts at the frozen second rather than being refused.
				if (typeof musicZero != 'undefined') {
					var zero_resume_fn = function () { if (typeof musicZero != 'undefined') { musicZeroResume(); } };
					if (musicVisual && musicVisual.ctx && (musicVisual.ctx.state == 'suspended' || musicVisual.ctx.state == 'interrupted')
						&& musicVisual.resumePending && musicVisual.resumePending.then) {
						var zero_resume_win = win_id;
						musicVisual.resumePending.then(function () {
							if (zero_resume_win && typeof musicWindowBind == 'function') { musicWindowBind(zero_resume_win); }
							if (musicVisual && musicVisual.ctx && musicVisual.ctx.state == 'running') { zero_resume_fn(); }
						}).catch(function () {});
					}
					else { zero_resume_fn(); }
				}
				// a stream left at a remembered low/muted level by Pulse is put right
				// once the browser has actually created this start's sink input
				if (active) { musicStreamHealthPing(); }
				// a stream started before the audio context was running retries
				// here, and a paused stream resumes
				if (active) {
				if (musicStream.active && !musicStreamOutputs().length) {
					// Me is the only output: the remote path is not merely idle, it is
					// not wanted. A stream left over from an output that has since been
					// turned off is stopped here, so nothing of it stays attached to this
					// machine's own sound.
					musicStreamStop();
				}
				if (musicStream.active) {
					if (!musicStream.attached) { musicStreamStart(file, tree.sound.currentTime); }
					else if (musicStream.paused) {
						// a pause left the graph's delay line holding pre-pause sound
						// while the receiver starts a fresh buffer; re-anchor both to
						// the live moment before either one plays
						musicResumeSync();
						// Opus keeps its decoder and pacat buffer across a pause;
						// restarting gives every receiver a clean one instead of
						// stale audio, and reopens an output that died while paused
						if (musicStream.codec == 'opus') { musicStreamRestart(); }
						else { musicStreamControl('resume'); }
					}
					else { musicAheadResume(); }
				}
				else if (musicStreamOutputs().length && tree.sound.state == 1) {
					// a stream that died while it was paused has no retry left;
					// a resume is the moment to bring the outputs back
					musicStreamStart(file, tree.sound.currentTime);
				}
				}
				// A pause/play used to leave the element's sound ahead of the picture
				// when both clocked through the audio graph. The resume re-anchors the
				// delayed pair (musicResumeSync) and the stream's own measure; the old
				// small seek here was not enough.
				if (musicGraphWanted()) { musicAudioGraph(); }
				if (active) { musicBaselineStart(); }
				var total = ((active && typeof musicVideoDuration == 'function' && musicVideoDuration()) || ((tree.sound && isFinite(tree.sound.duration)) ? tree.sound.duration : 0)) || 0;
				musicPick('#progress_bar').attr('max', total);
					musicPick('#total').text(total);


					
					var app = tree.songs[0].app;
					
					if (method != 'benign' && method != 'restore') {
						if (active) { playing_now(); }
					}
					else {
						// the queue, not the mounted row, says which track this is
						var current_track = tree.current_track;
						treeMaker();
						thisTrack(current_track);
						tree.current_track = current_track || musicSongKey(tree.songs[0]);
						if (active) { playing_now('update'); }
						// A restore is the page coming back to what it was watching. The
						// play is running but no row is open, so the start is written
						// here rather than left to onplaying, which a blocked autoplay or
						// an engine-driven picture may never fire.
						if (active) { musicAppointmentWriter('start'); }
					}
					vidControls['video'] = [];
					// chapters and persistent marks live in the queue entry; the playing
					// row may not be mounted, so read the manifest and fill it in on demand
					var chapter_song = musicCurrentEntry() || {};
					var chapter_list = musicChapterList(chapter_song);
					$.each(chapter_list, function(i,v) {
						vidControls['video'].push(v.start_time);
					});
					if (!chapter_list.length) { musicTrackEnrich(musicSongKey(chapter_song)); }

					// A restore writes its own start (above), so a play that already has
					// a session open must not be written twice from here.
					tree['music_data'] = active ? (tree._play_session ? tree['music_data'] : musicAppointmentWriter('start')) : null;
					if (musicPick('#video').attr('theatre_mode') == 'on') {
						theatreModeOn();
					}
					else {
						theatreModeOff();
					}
					clearInterval(interval);
					interval = setInterval(in_window(function(){
						if (musicDisplayPausedTickSkip(display_tick_state, !musicWindowAnyPlaying(), Date.now())) { return; }
						// The native child is positioned in widget coordinates; a layout
						// change the window listeners did not see still gets corrected here.
						if (musicWindowIsActive(win_id)) { try { musicVideoEmbedRectSync(); } catch (e) {} }
						// The subtitle choice is a preference, so it lives in the More
						// tools panel and is always there - hiding it until a track
						// happened to parse made it impossible to find. Only the
						// overlay follows what is really there. TextTrack.readyState
						// is undefined in this engine, so the cues themselves are the
						// readiness signal: a showing track with no cue of its own
						// yet keeps drawing the previous film's last line, and a film
						// that has ended has no line to show at all.
						var subtitle_text = tree.sound.textTracks && tree.sound.textTracks[0];
						var subtitle_cues = subtitle_text && subtitle_text.cues;
						var subtitle_parsed = !!(subtitle_cues && subtitle_cues.length);
						if (subtitle_text) {
							var subtitle_showing = musicSubtitleMode() !== 'none';
							subtitle_text.mode = (subtitle_parsed && !tree.sound.ended && subtitle_showing) ? 'showing' : 'hidden';
						}
						if (typeof musicSubtitleEngineOnly === 'function' && musicSubtitleEngineOnly()) {
							musicSubtitleOverlayArm();
							var subtitle_duration = musicWindowIsActive(win_id) && (typeof musicVideoDuration == 'function') ? musicVideoDuration() : (tree.sound.duration || 0);
							if (musicSubtitle.ended && subtitle_duration > 0 && musicIntroNow() < subtitle_duration - 0.5) { musicSubtitle.ended = 0; }
							musicSubtitleOverlayPaint();
							if (!musicSubtitle.cues.length && musicSubtitleMode() !== 'none' && musicSubtitle.url && musicSubtitle.overlayLoadedFor !== musicSubtitle.file) {
								musicSubtitleLoadText(musicSubtitle.url);
							}
						}
						else {
							musicSubtitleOverlayHide();
						}
						// A seek is where the media clock and the wall clock disagree: the
						// interval can be late without the track having jumped, and the
						// hidden <progress> value is not a reliable previous position. Compare
						// how far the track moved with how long it actually took.
						// The person's media element: the engine overlay in primary, else
						// #video. Its clock is what the bar and the time read.
						var clock = musicWindowIsActive(win_id) ? (musicVideoClockEl() || tree.sound) : tree.sound;
						var cursor = clock.currentTime;
						var file_cursor = cursor - (musicWindowIsActive(win_id) ? musicVideoProgramStart() : 0);
						if (tree && tree._play_session && isFinite(file_cursor)) {
							var session_entry = ((typeof musicCurrentEntry == 'function') ? musicCurrentEntry() : null) || (tree.songs && tree.songs[0]) || {};
							var session_file = session_entry.file || session_entry.filename || '';
							if (tree._play_session.file && tree._play_session.file == session_file) {
								tree._play_session.pos = Math.max(tree._play_session.pos || 0, file_cursor);
								// Watched time is not position: a resume or seek near the
								// end must not pass the play floor. Credit only a forward
								// move the wall clock can account for, and re-baseline on
								// every tick so a seek earns nothing.
								var sess_now = Date.now();
								if (isFinite(tree._play_session.last_pos) && isFinite(tree._play_session.last_wall)
									&& musicPlaybackAlive()) {
									var advanced = file_cursor - tree._play_session.last_pos;
									var elapsed_s = (sess_now - tree._play_session.last_wall) / 1000;
									if (advanced > 0 && advanced <= elapsed_s + 2) {
										tree._play_session.watched = (tree._play_session.watched || 0) + advanced;
									}
								}
								tree._play_session.last_pos = file_cursor;
								tree._play_session.last_wall = sess_now;
								// A play whose start never reached the server - a reload, or a
								// version bump restarting the web UI under it - has no row
								// behind it. Write it again after a wait long enough for the
								// first reply to land, a few times only, so the appointment
								// follows the file without hammering the server.
								var sess = tree._play_session;
								if (!sess.uuid) {
									if (!sess.retry_at) { sess.retry_at = Date.now() + 5000; }
									else if ((sess.retried || 0) < 5 && Date.now() >= sess.retry_at) {
										sess.retried = (sess.retried || 0) + 1;
										musicAppointmentWriter('start');
									}
								}
								// The play counts from the moment it passes the floor, not
								// from a stop a short skip never sends.
								musicPlaySessionFlagged();
							}
						}
						// The engine may own the sound and picture without the
						// browser element ever firing its own events.
						if (typeof musicSessionReconcile == 'function') { musicSessionReconcile(active); }
						var now_ms = Date.now();
						var last_cursor = clock.sync_cursor;
						var last_wall = clock.sync_wall;
						clock.sync_cursor = cursor;
						clock.sync_wall = now_ms;
						if (tree.songs[0] && last_cursor != null && last_wall) {
							var moved = cursor - last_cursor;
							var elapsed = (now_ms - last_wall) / 1000;
							// A seek jumps the clock. A stalled decoder - or an interval the
							// page was too busy to run - leaves it where it was, and used to
							// be reported as a seek, restarting the stream at every stall.
							if (musicWindowIsActive(win_id) && !musicVideoStats.waitAt && Math.abs(moved) > 0.25 && Math.abs(moved - elapsed) > 2) {
								remoteTrackToggle({
									file: tree.songs[0].file,
									toggle: 'seek',
									seek: cursor
								});
								musicVideoControl('seek', { time: cursor });
							}
						}
						musicAttrIfChanged(musicPick('#progress_bar'), 'value', file_cursor);
						// A live MSE stream's own duration is Infinity until it ends, so the
						// engine-primary overlay must use the probe's length, not clock.duration;
						// formatting Infinity produced the "Infinity:NaN:NaN" readout.
						var display_duration = musicWindowIsActive(win_id) && (typeof musicVideoDuration == 'function') ? musicVideoDuration() : 0;
						if (!display_duration) { display_duration = (tree.sound && isFinite(tree.sound.duration) && tree.sound.duration) ? tree.sound.duration : 0; }
						if (display_duration > 0) { musicAttrIfChanged(musicPick('#progress_bar'), 'max', display_duration); }
						musicTextIfChanged(musicPick('#cursor'), file_cursor);
						// The same paint the bar's own tick runs, so a paused restore or a
						// second between intervals never leaves the chrome's clock blank.
						musicProgressReadoutPaint(clock, display_duration);
						playerCacheSaver();
						// Re-read the intro/credits windows and any running season scan
						// every tick, so a reload or a tree restart reattaches the Skip
						// Intro/Credits pills and the progress bar without a seek.
						try { if (typeof musicIntroRefresh === 'function') { musicIntroRefresh(); } } catch (e) {}

					}), 1000);
					if (typeof musicWindowStore == 'function') { musicWindowStore('interval', interval); }
					
					musicPick('#play_logo').attr('src', jawnosPauseIcon());
					
				});
				tree.sound.onpause = in_window(function() {
					var active = musicWindowIsActive(win_id);
					// a crossfade's old tail is no longer wanted once the new track pauses
					musicGaplessRetireStop();
					// a zero-mode pause stops the buffer; the element holds the position
					if (typeof musicZero != 'undefined') { musicZeroPause(); }
					// The display interval is deliberately left running across a pause. It
					// is only ever started again when a track is loaded, so clearing it
					// here meant that resuming the same track played on with the title
					// and the seek bar frozen at the moment of the pause. A paused track
					// simply holds its place: currentTime does not move, so the bar redraws
					// the same value.
					tree.sound.state = 0;
					// In the engine-primary path #video is parked (paused) by us, not by
					// the person; the overlay owns the transport and the remote stream is
					// unchanged, so leave both alone.
					if (active && musicVideoPrimary()) { return; }
					// A pause stops the appointment; the next play starts it again
					// (the server merges a resume inside its window back onto the
					// same row). Leaving it open across a pause ran the appointment
					// while nothing played and stopped it again on the resume.
					if (active) { musicPlaySessionStop(); }
					if (active && tree.songs && tree.songs[0] && tree.songs[0].type == 'video') { music_video_want_play = 0; }
					// the position the person stopped at is the one to come back to
					tree.cache_dirty = true;
					if (active) { playerCachePauseSave(); }
					if (active) { musicVideoPause(); }
					musicKeepalive(musicWindowAnyPlaying());
					if (active) { musicStreamControl('pause'); }
					// The delay line still holds the picture-lag's worth of sound; without
					// this the Me output keeps playing for a moment after the picture has
					// stopped. The next play restores the level through musicVolumeApply().
					if (active && musicVisual && musicVisual.localGain) {
						try { musicVisual.localGain.gain.setTargetAtTime(0, musicVisual.ctx.currentTime, 0.02); }
						catch (e) { try { musicVisual.localGain.gain.value = 0; } catch (e2) {} }
					}
					// The context is left running through a short pause so a pause and
					// resume behave identically; a window left paused for a while parks
					// it in musicContextRecover(), which stops the audio worker burning a
					// core while nothing is playing.
					musicAudioIdleReset();
					musicPick('#play_logo').attr('src', jawnosPlayIcon());

				});
				tree.sound.onerror = in_window(function() {
					var active = musicWindowIsActive(win_id);
					// The engine-primary parked element is not the media; its error must
					// not stop the overlay that is playing picture and sound.
					if (active && music_video_mse && music_video_mse.active && music_video_mse.primary) { return; }
					musicKeepalive(musicWindowAnyPlaying());
					if (active) { musicVideoStop(); musicStreamStop(); }
					nextTrack();
				});
				tree.sound.onended = in_window(function() {
					var active = musicWindowIsActive(win_id);
					// The buffer chain owns automatic changes at crossfade 0; the element
					// would otherwise advance the queue a second time (or hang at the end
					// of the queue with its buffer still sounding).
					if (typeof musicZero != 'undefined') {
						if (musicZeroSuppressEnd(tree.sound)) { return; }
						if (musicZero.clockEl === tree.sound) { musicZeroStop(); }
					}
					clearInterval(interval);
					if (typeof musicWindowStore == 'function') { musicWindowStore('interval', 0); }
					if (active) { musicVideoStop(); }
					musicSubtitleHide();
					if (active) { musicStreamStop(); }
					musicPick('#progress_bar').attr('value', 0).attr('max', 0);
					musicPick('#total_progress').text(0);
					musicPick('#elapsed_progress').text(0);
					musicPick('#video').hide();
		
					var ended_head = tree.songs[0] || null;
					tree.past_songs.push(tree.songs.shift());
					if (tree.songs.length == 0 ) {
						if (musicPick('.music_repeat').attr('enabled') == 'on') {
							for (var n = 0; n < tree.all_songs.length; n++ ) {
								tree.songs.push(tree.all_songs[n]);
							}
							tree.past_songs = [];
						}
						else {
							tree.sound.pause();
							musicPick('.playing').removeClass('playing');
							if (active) { musicPlaySessionStop(); }
							musicKeepalive(musicWindowAnyPlaying());
							musicGaplessDispose();
							return;
						}
					}
					if (!musicGaplessTake(ended_head)) { musicGaplessDispose(); mediaMaker(); }
				});
		}
	}
	// Only the front window runs the decoded gapless preload; a background
	// window keeps its own native element and position (see the state map).
	if (musicWindowIsActive(win_id)) { musicGaplessArm(); }
	playerCacheSaver();
	// A crossfade still has the retired element in the window; caching now would
	// freeze it into the shell, and a restored window would carry it. RetireStop
	// caches the window once the fade has removed it.
	if (!musicGapless.retiring) {
		var html = musicPick('#music').parent().html();
		musicContentCache(html);
	}
}

// The remote outputs follow the live stream now. `toggle` keeps its old shape
// so the call sites did not all have to move: on starts (or re-anchors) the
// stream, seek sends a position, off stops when no output is left lit.
function remoteTrackToggle(data) {
	var toggle = data['toggle'];
	var file = data['file'] || (tree.songs[0] ? tree.songs[0].file : '');
	var seek = (data['seek'] === undefined) ? tree.sound.currentTime : data['seek'];
	if (!musicStreamOutputs().length) {
		musicStreamStop();
		return;
	}
	if (toggle == 'off') {
		musicStreamStop();
		return;
	}
	if (toggle == 'seek') {
		if (musicStream.active) {
			// The receiver starts a fresh player at the new position; the measurement
			// from the player it just left would lead the new one too far.
			musicStream.measured = {};
			musicRemoteDelayShow();
			// a user seek is a good moment to give a failed lead another try
			if (musicAhead.failed && Date.now() - (musicAhead.failedAt || 0) > 2000) {
				musicAhead.failed = false;
				musicAhead.failedAt = 0;
			}
			musicAhead.target = musicStreamLead();
			musicAheadSeek();
			musicStreamTapActive(true, true);
			musicStreamControl('seek', { seek: seek, file: file, music_data: data['music_data'] || tree.songs[0] });
			// A seek is the one place the receiver's buffer is simply stale, but the
			// seek control already stops its pacat and starts a fresh one, so PCM is
			// flushed there. Only Opus needs a new stream: it is one continuous WebM
			// and nothing in it can reset the decoder at a seek. A whole restart for
			// PCM cost a second of silence and reopened every output - the very thing
			// that left the room out of step after a seek.
			clearTimeout(musicStream.seekTimer);
			musicStream.seekTimer = 0;
			if (musicStream.codec == 'opus') {
				musicStream.seekTimer = setTimeout(function() {
					musicStream.seekTimer = 0;
					if (musicStream.active) { musicStreamRestart(); }
				}, 400);
			}
			// the interval must not report this same jump again as it ticks
			tree.sound.sync_cursor = seek;
			tree.sound.sync_wall = Date.now();
		}
		return;
	}
	if (toggle == 'on' || toggle == 'track') {
		if (!musicStream.active) {
			musicStreamStart(file, seek);
		}
		else {
			// a track change pauses the old element first; the new one is a
			// continuation of the same stream, so lift the pause and re-anchor
			musicStream.paused = false;
			musicStreamControl('track', { seek: seek, file: file, music_data: data['music_data'] || tree.songs[0] });
			musicStreamControl('resume');
			musicStreamTapActive(true, true);
			musicAheadRetarget();
		}
	}
}

// A queue entry that was never drawn (the track after the saved one, or a
// restored track outside the first window) has no duration, cover or chapters
// yet. Ask for that one row, once, and merge it back into the queue.
var musicEnrichPending = {};
function musicTrackEnrich(key, onDone, force) {
	if (!key) { var current = musicCurrentEntry(); key = current ? musicSongKey(current) : ''; }
	var entry = musicEntryByKey(key);
	if (!entry || (!force && entry.probed) || entry.archive) { if (onDone) { onDone(entry || null); } return; }
	if (musicEnrichPending[key]) { if (onDone) { musicEnrichPending[key].push(onDone); } return; }
	musicEnrichPending[key] = onDone ? [ onDone ] : [];
	var enrich_win = musicWindowCurrent;
	var settle = function (found) {
		if (enrich_win) { musicWindowBind(enrich_win); }
		var waiters = musicEnrichPending[key] || [];
		delete musicEnrichPending[key];
		for (var i = 0; i < waiters.length; i++) { try { waiters[i](found); } catch (e) {} }
	};
	$.ajax({
		url: '/music/details',
		type: 'POST',
		dataType: 'json',
		data: {
			row: JSON.stringify(entry),
			unlock: musicPick('#music').attr('unlock') || '',
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
			browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
		},
		success: function (r) {
			if (r && r.row) { musicMergeEntry(r.row); }
			settle(r && r.row ? musicEntryByKey(key) : null);
			musicRepaintCurrent();
		},
		error: function () { settle(null); },
		complete: function () { if (musicEnrichPending[key]) { settle(null); } }
	});
}

// Re-draw the parts of the player that read the queue rather than the DOM.
function musicRepaintCurrent() {
	var remote = musicRemoteTarget();
	if (remote) { musicTitleSet(music_remote_state.title || ''); }
	var entry = musicCurrentEntry();
	if (!entry) { return; }
	if (!remote) { musicTitleSet(entry.display_track || entry.song || ''); }
	if (typeof vidControls != 'undefined') {
		vidControls['video'] = [];
		$.each(musicChapterList(entry), function (i, ch) { vidControls['video'].push(ch.start_time); });
	}
	if (musicPick('#video').attr('theatre_mode') == 'on' && musicPick('#video').attr('type') == 'audio' && entry.thumb) {
		musicPick('#music_album_cover').attr('src', entry.thumb).show();
	}
	// an enrichment that filled in this track's chapters draws them now, if the
	// theatre or a fullscreen is waiting for them
	musicChaptersRefresh();
	musicIntroRefresh();
	// A show with no known introduction or credits asks the library to learn
	// them, unless the person chose None or turned Auto-detect off; the answer
	// is polled back into this entry, then the button appears. A video whose
	// windows are already learned still asks for its chapter pass when it has
	// none, so a season scanned before chapters existed fills in on first play.
	if (musicIntroMode() !== 'none' && musicAutoDetect() && entry.type == 'video'
		&& ((!musicIntroFor(entry) && !musicCreditsFor(entry))
			|| (musicChapterDetect() && !musicChaptersSeen(entry)))) { musicIntroDetect(entry); }
}

// The player bar's title takes the row's slack. When it is too long for the
// space the fullscreen button leaves, shrink it instead of wrapping it into the
// button or clipping it. The CSS size is the ceiling, so a new track or a
// resize starts from the default again.
var musicTitleFitFrame = 0;
function musicTitleFit() {
	if (musicTitleFitFrame) { cancelAnimationFrame(musicTitleFitFrame); }
	musicTitleFitFrame = requestAnimationFrame(function() {
		musicTitleFitFrame = 0;
		musicPick('#music .media_controls.music_player_bar [id$="_full_title"]').each(function() {
			var node = this;
			node.style.fontSize = '';
			var size = parseFloat(window.getComputedStyle(node).fontSize) || 15;
			var min = 9;
			var guard = 0;
			while (size > min && node.scrollWidth > node.clientWidth + 1 && guard++ < 60) {
				size = Math.max(min, size - 0.5);
				node.style.fontSize = size + 'px';
			}
		});
	});
}
function musicTitleSet(text) {
	var el = musicPick('#video_full_title');
	if (!el.length) { return; }
	var value = text || '';
	if (el.text() === value) { return; }
	el.text(value);
	musicTitleFit();
}
$(window).on('resize.music_title', musicTitleFit);

function musicTitleMaker(object) {
	// the labels live in the queue, so the title still reads correctly while
	// the playing row has scrolled out of the mounted slice
	var entry = musicCurrentEntry() || {};
	var album = entry.display_album || entry.album || '';
	var artist = entry.display_artist || entry.artist || '';
	var song = entry.display_track || entry.song || '';
	var video = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	var canvas = document.createElement('canvas');
	var image;


	if (object == 'object') {
		var playing;
		if (musicPick('#video').is(':visible') && advertise_watching == 'on') {
			var ratio = video.videoWidth / video.videoHeight;
			canvas.width = 640 || 0;
			canvas.height = ratio * video.videoHeight || 0;
			canvas.getContext('2d').drawImage(video, 0, 0, canvas.width, canvas.height);
			image = canvas.toDataURL('image/png');
			var row = musicCardByKey(musicSongKey(entry));
			playing = row.length ? row.html() : undefined;
		}
		else {

		}
		return {
			artist: artist,
			album: album,
			song: song,
			image: image,
			width: canvas.width,
			height: canvas.height,
			ratio: ratio,
			playing: playing
		};
	}
	else {
		// Cleaned join of artist - album - song: omit empty parts, drop
		// the album when the song is an episode code (it already carries
		// the season), and drop a part that repeats the previous kept
		// part (a movie folder named for its title).
		var dropAlbum = /^S\d{1,3}[EXM]\d{1,3}$/i.test(song || '');
		var parts = [artist, album, song];
		var kept = [];
		for (var pi = 0; pi < parts.length; pi++) {
			var part = parts[pi];
			if (part == undefined || part == '') { continue; }
			if (pi == 1 && dropAlbum) { continue; }
			if (kept.length && String(part).toLowerCase() === String(kept[kept.length - 1]).toLowerCase()) { continue; }
			kept.push(part);
		}
		var cleaned = kept.join(' - ');
		if (cleaned == '') {
			var base = String(entry.file || '').split(/[\\/]/).pop() || '';
			cleaned = base.replace(/\.[^.]*$/, '');
		}
		return cleaned;
	}
}

$(document).on('click', '#music_list_view', function() {
	if (musicPick('#video').attr('theatre_mode') == 'on') {
		theatreModeOff();
	}
	else {
		theatreModeOn();
	}
});

// The Guide's way into the theatre. theatreModeOn/Off keep the button's own
// behaviour; this wrapper answers whether the dress changed, and refuses while
// this window is the face of another machine (its player has no theatre here).
function musicTheatreSet(on) {
	if (typeof musicRemoteTarget === 'function' && musicRemoteTarget()) { return false; }
	var want;
	if (on === true || on === 1 || on === '1' || on === 'on' || on === 'true') { want = true; }
	else if (on === false || on === 0 || on === '0' || on === 'off' || on === 'false') { want = false; }
	else { return false; }
	if (want) { theatreModeOn(); } else { theatreModeOff(); }
	return true;
}

// The player's full screen, in either dress. The browser's own fullscreen puts
// #music in the top layer; a restored one wears the class instead (the same
// picture, without the top layer) until a press asks for the real thing. Ask
// these, not document.fullscreenElement, wherever the player's bigness is
// decided. A Video window has no #music, so its own fullscreen is not ours.
function musicFullscreenElement() {
	if (!musicPick('#music').length) { return null; }
	var v = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	var fs = document.fullscreenElement || document.webkitFullscreenElement;
	return (fs && v && (fs == v || fs.contains(v))) ? fs : null;
}
function musicPseudoFullscreen() {
	return musicPick('#music').length > 0 && musicPick('#music').hasClass('music_fullscreen');
}

// Does the player's picture take the bigger of its two styles? The theatre is
// the obvious yes; a full screen is one too - a player that fills the screen
// should not leave its picture in the corner.
function musicPictureBig() {
	if (musicPick('#video').attr('theatre_mode') == 'on') { return true; }
	return !!(musicFullscreenElement() || musicPseudoFullscreen());
}

// Put the player's picture in the size its current dress asks for.
function musicPicturePlace() {
	var v = musicPick('#video');
	if (v.length && v.attr('type') == 'video' && v.attr('theatre_mode') != 'on') {
		v.attr('style', v.attr(musicPictureBig() ? 'big_style' : 'thumb_style'));
		// the dress replaces the whole style attribute, which is also where the
		// enhancement keeps its CSS variables; put them back after the move
		musicVideoEnhanceApply();
		musicVideoMseLayout();
	}
}

// ---- the film's chapters in the theatre and in fullscreen -------------------
// A video with chapters gets a strip of their thumbnails just above the player
// bar, each the size of a seek preview (200x120), on a translucent band that
// scrolls sideways when they do not all fit. It is theatre/fullscreen chrome,
// so it shows only while musicPictureBig() is true; it lives inside the bar, so
// it slides away with the chrome. The queue entry is the source, not the DOM,
// so a restored or unmounted track still draws its chapters.
function musicChapterStrip() {
	var miss = musicPick('#video').attr('miss');
	if (!miss) { return $(); }
	return $('#' + miss + '_chapters');
}

// Emptying the strip throws its cards away, so a preview playing in one must be
// paused first rather than left decoding behind a detached element. The next
// rebuild makes fresh videos.
function musicChaptersEmpty(strip, sig) {
	strip.find('video').each(function () {
		try { this.pause(); } catch (e) {}
	});
	strip.empty();
	if (sig === null) { strip.removeAttr('data-sig'); }
	else { strip.attr('data-sig', sig); }
}

// A chapter row is the probe's chapters plus one synthetic chapter per
// persistent mark. Marks are a point, so each spans five seconds for its card
// and its hover clip; the mark's own start_time is what a tile seeks to. The
// probe's own array is copied, never mutated.
function musicChapterList(entry) {
	entry = entry || musicCurrentEntry() || {};
	var probe = entry.chapters || (entry.info && entry.info.chapters) || [];
	var list = [];
	$.each(probe, function (i, ch) { if (ch) { list.push(ch); } });
	var marks = entry.marks || (entry.info && entry.info.marks) || [];
	$.each(marks, function (i, mark) {
		var at = Number(mark);
		if (!isFinite(at)) { return; }
		list.push({
			start_time: at,
			end_time: at + 5,
			mark: 1,
			id: 'mark_' + Math.round(at * 100),
			tags: { title: (typeof jawnosT === 'function' ? jawnosT('Mark') : 'Mark') + ' ' + (i + 1) }
		});
	});
	list.sort(function (a, b) {
		return (parseFloat(a.start_time) || 0) - (parseFloat(b.start_time) || 0);
	});
	return list;
}

// Drop a mark is a small write to the per-file window key. Clicking within a
// second of an existing mark removes it; anywhere else adds one. The answer is
// the file's whole mark list, which also keeps another machine's adds in view.
function musicMarkToggle(seconds) {
	seconds = parseFloat(seconds);
	if (!isFinite(seconds) || seconds < 0) { return; }
	var entry = musicCurrentEntry() || {};
	if (!entry.file) { return; }
	var marks = entry.marks || (entry.info && entry.info.marks) || [];
	var found = false;
	$.each(marks, function (i, mark) {
		if (Math.abs(Number(mark) - seconds) <= 1) { found = true; return false; }
	});
	$.post('/music/intro', {
		action: 'mark', mark_action: found ? 'remove' : 'add', time: seconds,
		file: entry.file,
		location: entry.location || '', relative: entry.relative || '',
		digest: entry.digest || '',
		unlock: musicPick('#music').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : ''
	}, function (r) {
		if (!r || !r.ok) { return; }
		entry.marks = r.marks || [];
		if (entry.info) { entry.info.marks = entry.marks; }
		vidControls['video'] = [];
		$.each(musicChapterList(entry), function (i, ch) { vidControls['video'].push(ch.start_time); });
		musicChaptersRefresh();
		musicRepaintCurrent();
	}, 'json');
}

// The strip sits on the bar's top edge; an open pop-out (More tools or Running
// jobs) takes that place, so the chapters move above it once it has a height to
// measure.
function musicChaptersPlace() {
	var strip = musicChapterStrip();
	// nothing is on screen to place outside the theatre or a fullscreen, and a
	// job's progress tick must not force a layout read for a hidden strip
	if (!strip.length || !strip.hasClass('shown')) { return; }
	var controls = strip.closest('.media_controls');
	if (!controls.length) { return; }
	// the bar's own height is the floor; while the window is hidden it may not
	// measure, so the bar's 110px fallback keeps the strip in the right place
	var bottom = (controls.outerHeight() || 110) + 2;
	// an open pop-out takes the strip's place. Only one of the tools panel and
	// the jobs panel is shown at a time (each closes the other), but the max
	// keeps the strip clear if both are ever open together.
	var panel = controls.find('.media_tools_panel');
	if (panel.hasClass('shown')) { bottom += panel.outerHeight() + 8; }
	var tools_h = panel.hasClass('shown') ? panel.outerHeight() + 8 : 0;
	var jobs = controls.find('.music_jobs_panel');
	var jobs_h = jobs.hasClass('shown') ? jobs.outerHeight() + 8 : 0;
	if (jobs_h > tools_h) { bottom += jobs_h - tools_h; }
	strip.css('bottom', bottom + 'px');
}

function musicChaptersRefresh() {
	var strip = musicChapterStrip();
	if (!strip.length) { return; }
	var entry = musicCurrentEntry() || {};
	var chapters = musicChapterList(entry);
	var wanted = musicPictureBig() && musicPick('#video').attr('type') == 'video' && chapters.length > 0;
	if (!wanted) {
		strip.removeClass('shown');
		musicChaptersEmpty(strip, '');
		return;
	}
	// A new track or an enrichment that filled in its chapters rebuilds the row;
	// otherwise a repaint keeps the images it already has, so it does not ask the
	// thumbnail endpoint for every chapter again. A new mark changes the count.
	var marks = entry.marks || (entry.info && entry.info.marks) || [];
	var signature = musicSongKey(entry) + '|' + chapters.length + '|' + marks.length;
	if (strip.attr('data-sig') !== signature) {
		musicChaptersEmpty(strip, signature);
		var file = entry.file || entry.filename || '';
		var duration = entry.duration || (entry.info && entry.info.duration) || '';
		var remote = entry.remote_uuid ? '&remote_uuid=' + encodeURIComponent(entry.remote_uuid) : '';
		$.each(chapters, function (i, ch) {
			var start = parseFloat(ch.start_time);
			if (!isFinite(start)) { start = 0; }
			var title = (ch.tags && ch.tags.title) || ch.id || '';
			// A mark has no probe chapter behind it: its poster is the frame at the
			// mark's position, not a chapter range, so the URL names a position and
			// leaves the chapter range out. The hover clip still loops the mark's
			// five seconds through the start_time/end_time attributes below.
			var is_mark = !!ch.mark;
			var base = '/file_open?file=' + encodeURIComponent(file) +
				'&thumb=ya&duration=' + encodeURIComponent(duration);
			var url;
			if (is_mark) {
				url = base +
					'&position=' + encodeURIComponent(start) +
					'&id=' + encodeURIComponent(title) + remote;
			}
			else {
				url = base +
					'&start_time=' + encodeURIComponent(ch.start_time || 0) +
					'&end_time=' + encodeURIComponent(ch.end_time || '') +
					'&id=' + encodeURIComponent(title) +
					'&chapter=ya' + remote;
			}
			// the full file, for the clip the card plays on hover; the preview
			// handler seeks it to this chapter and loops inside the chapter
			var preview = '/file_open?file=' + encodeURIComponent(file) + remote;
			var brother = 'chapter_' + i + '_' + Math.random().toString(36).slice(2);
			var tile = $('<div class="music_chapter_tile hover"></div>')
				.attr('start_time', start)
				.attr('hint', title || '')
				.attr('aria-label', title || '');
			// the same transparent placeholder as the library's chapter thumbs; the
			// artwork collector fills it and batches the loads. The hidden video is
			// the card's clip, paired with the picture by `brother`; the preview
			// handler in images.js plays it while the pointer is on the card.
			$('<img loading="lazy" decoding="async" isa="img">')
				.addClass('video_preview_thumb')
				.attr('src', 'data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7')
				.attr('data-artwork', url)
				.attr('type', 'video')
				.attr('file_uuid', entry.file_uuid || '')
				.attr('start_time', ch.start_time || 0)
				.attr('end_time', ch.end_time || '')
				.attr('brother', brother)
				.appendTo(tile);
			$('<video muted playsinline preload="none" isa="video">')
				.addClass('video_preview_thumb music_chapter_video')
				.attr('potential_src', preview)
				.attr('duration', duration)
				.attr('type', 'video')
				.attr('file_uuid', entry.file_uuid || '')
				.attr('start_time', ch.start_time || 0)
				.attr('end_time', ch.end_time || '')
				.attr('brother', brother)
				.appendTo(tile);
			var caption = $('<div class="music_chapter_caption"></div>');
			$('<span class="music_chapter_title"></span>').text(title).appendTo(caption);
			$('<span class="music_chapter_time"></span>').text(numeral(start).format('00:00:00')).appendTo(caption);
			caption.appendTo(tile);
			tile.appendTo(strip);
		});
	}
	strip.addClass('shown');
	musicChaptersPlace();
}

// ---- running jobs: the intro and subtitle scans -----------------------------
// A scan started by the Learn button, by Auto-detect or by another window is a
// job the person can watch and cancel. The pill in the player bar counts them
// and opens the pop-out panel; the rows are built here from the registry, so a
// scan for a show that is not on screen still reports its progress. The keys
// are kind + '|' + the queue entry's key, so an intro and a subtitle run for the
// same file are two rows.
var musicJobs = {};

function musicJobsEl() {
	var miss = musicPick('#video').attr('miss') || '';
	return miss ? $('#' + miss + '_jobs_pill') : $();
}

function musicJobsPanelEl() {
	var miss = musicPick('#video').attr('miss') || '';
	var panel = miss ? $('#' + miss + '_jobs_panel') : $();
	if (panel.length) { return panel; }
	return musicJobsEl().closest('.media_controls').find('.music_jobs_panel');
}

function musicJobsRegister(kind, entry, st) {
	if (!kind || !entry) { return; }
	var key = musicIntroEntryKey(entry);
	if (!key) { return; }
	var id = kind + '|' + key;
	var name = entry.display_album || entry.album || entry.display_artist
		|| entry.artist || entry.file || '';
	var job = musicJobs[id];
	if (job) {
		if (name) { job.name = name; }
		job.file = entry.file || job.file;
		job.folder = musicIntroFolder(entry) || job.folder;
		job.entry = entry;
		if (st) { job.status = st; }
	}
	else {
		musicJobs[id] = {
			kind: kind,
			key: key,
			file: entry.file || '',
			folder: musicIntroFolder(entry),
			name: name,
			status: st || {},
			entry: entry,
			started: Date.now()
		};
	}
	musicJobsPaint();
}

function musicJobsUpdate(kind, key, st) {
	var job = musicJobs[kind + '|' + key];
	if (!job) { return; }
	if (st) { job.status = st; }
	musicJobsPaint();
}

function musicJobsFinish(kind, key) {
	var id = kind + '|' + key;
	if (!(id in musicJobs)) { return; }
	delete musicJobs[id];
	musicJobsPaint();
}

// A short phase line for one row. The words are the ones the bottom status line
// uses, so the panel and the player never name the same work differently.
function musicJobStatusText(kind, st) {
	st = st || {};
	var T = function (s) { return (typeof jawnosT == 'function') ? jawnosT(s) : s; };
	if (st.stalled) { return T('This is taking longer than usual…'); }
	var phase = st.phase || '';
	var label = st.label || '';
	var done = parseInt(st.done, 10) || 0;
	var total = parseInt(st.total, 10) || parseInt(st.season_total, 10) || 0;
	var count = total > 0 ? '(' + done + ' of ' + total + ')' : '';
	var text;
	if (kind === 'subtitle') {
		if (phase === 'probe') { text = T('Checking') + ' ' + (label || T('this episode')); }
		else if (phase === 'extract') { text = T('Extracting') + ' ' + (label || T('this episode')); }
		else if (phase === 'whisper') { text = T('Transcribing') + ' ' + (label || T('this episode')); }
		else if (phase === 'save') { text = T('Saving the subtitles…'); }
		else if (phase === 'done') { text = T('Finishing up…'); }
		else { text = T('Generating subtitles…'); }
	}
	else if (phase === 'fingerprint') { text = T('Reading') + ' ' + (label || T('this episode')); }
	else if (phase === 'match') { text = label || T('Comparing episodes'); }
	else if (phase === 'reference') { text = T('Matching the season reference') + ' ' + (label || T('this episode')); }
	else if (phase === 'credits') { text = T('Reading the end credits') + ' ' + (label || T('this file')); }
	else if (phase === 'save') { text = T('Saving the intro windows…'); }
	else if (phase === 'done') { text = T('Finishing up…'); }
	else { text = T('Scanning this season…'); }
	return count ? text + ' ' + count : text;
}

function musicJobsCount() {
	var count = 0;
	$.each(musicJobs, function (id, job) { if (job) { count++; } });
	return count;
}

function musicJobsPaint() {
	var T = function (s) { return (typeof jawnosT == 'function') ? jawnosT(s) : s; };
	// Every paint can move a pop-out that shares the strip's band - opening the
	// panel, closing it, or the pill appearing as a job starts or ends - so each
	// path repositions the strip, not only the open one.
	var place = function () {
		if (typeof musicChaptersPlace == 'function') { musicChaptersPlace(); }
	};
	var pill = musicJobsEl();
	var panel = musicJobsPanelEl();
	var count = musicJobsCount();
	var open = panel.length > 0 && panel.hasClass('shown');
	// The pill belongs to the player bar and follows the job count, not the track:
	// a scan for the show played a minute ago still counts while another plays.
	if (pill.length) {
		// The markup hides the pill with an inline display:none, so the class
		// alone cannot reveal it: clear the inline display to let the CSS style
		// it, and set it again to hide. The text label is the markup's own
		// translated word; only the count changes.
		pill.toggleClass('shown', count > 0);
		pill.css('display', count > 0 ? '' : 'none');
		pill.attr('aria-expanded', open ? 'true' : 'false');
		pill.find('.music_jobs_count').text(String(count));
	}
	if (!panel.length) { place(); return; }
	if (!count) {
		// Nothing to list: an open panel is closed and emptied rather than left
		// as a blank card over the chapter strip.
		panel.removeClass('shown').empty();
		place();
		return;
	}
	// Closed with jobs still running: the strip must drop back to the bar even
	// though there are no rows to redraw.
	if (!panel.hasClass('shown')) { place(); return; }
	panel.empty();
	$.each(musicJobs, function (id, job) {
		if (!job) { return; }
		var row = $('<div class="music_job_row"></div>').attr('data-job', id);
		$('<span class="music_job_kind"></span>')
			.text(job.kind === 'subtitle' ? T('Subtitles') : T('Intros'))
			.appendTo(row);
		$('<span class="music_job_text"></span>')
			.text((job.name || '') + (job.name ? ' · ' : '') + musicJobStatusText(job.kind, job.status))
			.appendTo(row);
		var percent = parseFloat(job.status && job.status.percent);
		if (!isFinite(percent) || percent < 0) { percent = 0; }
		if (percent > 100) { percent = 100; }
		$('<span class="music_job_bar"></span>')
			.append($('<span class="bar"></span>').css('width', percent + '%'))
			.appendTo(row);
		$('<button type="button" class="music_job_jump hover"></button>')
			.attr('data-kind', job.kind)
			.attr('data-key', job.key)
			.text((typeof jawnosT == 'function') ? jawnosT('Jump to show') : 'Jump to show')
			.appendTo(row);
		$('<button type="button" class="music_job_cancel hover"></button>')
			.attr('data-kind', job.kind)
			.attr('data-key', job.key)
			.text(T('Cancel'))
			.appendTo(row);
		row.appendTo(panel);
	});
	place();
}

// The pill opens the pop-out. The panel is the one beside this pill's player
// bar, so a taskbar widget and a Music window each open their own.
$(document).on('click', '.music_jobs_pill', function (e) {
	e.preventDefault();
	var pill = $(this);
	var controls = pill.closest('.media_controls');
	var panel = controls.find('.music_jobs_panel');
	var show = !panel.hasClass('shown');
	if (show) {
		// the More tools panel occupies the same band above the bar; open one at
		// a time so neither covers the other's controls
		controls.find('.media_tools_panel').removeClass('shown');
		controls.find('.media_tools_toggle').removeClass('active');
	}
	panel.toggleClass('shown', show);
	pill.attr('aria-expanded', show ? 'true' : 'false');
	musicJobsPaint();
});

// Cancel one row. The server stops the row; the poll for it is stopped here so
// no later tick paints it again, and the asked gate is cleared so a fresh Learn
// press can start the season once more.
$(document).on('click', '.music_job_cancel', function (e) {
	e.preventDefault();
	var kind = $(this).attr('data-kind') || '';
	var key = $(this).attr('data-key') || '';
	var job = musicJobs[kind + '|' + key];
	if (!job) { return; }
	var url = (kind === 'subtitle') ? '/music/subtitle' : '/music/intro';
	$.post(url, {
		action: 'cancel',
		file: job.file,
		unlock: musicPick('#music').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	}, function () {
		musicJobsFinish(kind, key);
		delete musicIntroAsked[key];
		if (kind === 'subtitle') {
			musicSubtitleScanStop(key);
			musicSubtitleStopPoll();
			delete musicSubtitle.pending[key];
			delete musicSubtitle.generateRetry[key];
			delete musicSubtitle.seasonChecked[key];
			musicSubtitleProgressHide();
		}
		else {
			musicIntroScanStop(key);
			delete musicIntroPending[key];
			delete musicIntroSeasonChecked[key];
			musicIntroArmedClear();
			musicIntroProgressHide();
		}
	}, 'json').fail(function () {
		// A dropped cancel is not a verdict: leave the row for a retry.
	});
});

// Bring the library to the job's show: select its artist and album shelves the
// way a press on them would, run the shelves' own search, and start the job's
// episode unless it is already the one playing. The job keeps running; jumping
// only changes what the library and player are showing.
function musicJobsJump(kind, key) {
	var job = musicJobs[kind + '|' + key];
	if (!job) { return; }
	var entry = job.entry || {};
	var panel = musicJobsPanelEl();
	if (panel.length) { panel.removeClass('shown'); }
	var pill = musicJobsEl();
	if (pill.length) { pill.attr('aria-expanded', 'false'); }
	var have_artist = false, have_album = false;
	if (entry.artist) {
		musicPick('.music_artist').each(function () {
			var match = ($(this).attr('artist') === entry.artist)
				&& (!entry.artist_folder || $(this).attr('path') === entry.artist_folder);
			$(this).attr('active', match ? 'yes' : 'no');
			if (match) { have_artist = true; }
		});
	}
	if (entry.album) {
		musicPick('.music_album').each(function () {
			var match = ($(this).attr('album') === entry.album)
				&& (!entry.album_folder || $(this).attr('path') === entry.album_folder);
			$(this).attr('active', match ? 'yes' : 'no');
			if (match) { have_album = true; }
		});
	}
	// A stale search word would hide the show the job belongs to, so the jump
	// clears it once it has a shelf to select. The shelves' own search rebuilds
	// the list, and the episode is started unless it is already the one playing.
	var current = musicCurrentEntry() || {};
	if (have_artist || have_album) {
		musicPick('#music_search').val('');
		searchMusic({ source: 'job', search: '' });
	}
	if (job.file && current.file !== job.file) {
		musicPlayTrack(job.file, null, 0, entry.remote_uuid || '');
	}
	musicJobsPaint();
}

$(document).on('click', '.music_job_jump', function (e) {
	e.preventDefault();
	musicJobsJump($(this).attr('data-kind') || '', $(this).attr('data-key') || '');
});

// ---- the show's introduction in the theatre and in fullscreen ---------------
// The queue entry may carry an intro window: a chapter that names it, what the
// person taught for this file, or the season's shared audio the detector
// learned. The button appears three seconds before the window starts and is
// gone when the intro ends, so it never covers the episode's own
// opening. The window is the queue entry's, like the chapters, so a restored
// track still draws it.
// The queue entry may carry either window: an introduction or the end credits.
// Both are stored as { start, end, source }; the property and the entry.info
// fallback are the only difference.
function musicWindowFor(entry, kind) {
	entry = entry || musicCurrentEntry() || {};
	var prop = (kind === 'credits') ? 'credits' : 'intro';
	var win = entry[prop] || (entry.info && entry.info[prop]) || null;
	if (!win || typeof win !== 'object') { return null; }
	var start = parseFloat(win.start != null ? win.start : win.start_time);
	var end = parseFloat(win.end != null ? win.end : win.end_time);
	if (!isFinite(start) || !isFinite(end) || end <= start) { return null; }
	return { start: start, end: end, source: win.source || '' };
}

function musicIntroFor(entry) { return musicWindowFor(entry, 'intro'); }
function musicCreditsFor(entry) { return musicWindowFor(entry, 'credits'); }

function musicIntroButton() {
	var miss = musicPick('#video').attr('miss');
	return miss ? $('#' + miss + '_skip_intro') : $();
}

function musicCreditsButton() {
	var miss = musicPick('#video').attr('miss');
	return miss ? $('#' + miss + '_skip_credits') : $();
}

function musicIntroLearnButton() {
	var miss = musicPick('#video').attr('miss');
	return miss ? $('#' + miss + '_learn_intro') : $();
}

function musicIntroCancelButton() {
	var miss = musicPick('#video').attr('miss');
	return miss ? $('#' + miss + '_cancel_intro') : $();
}

// The Intros choice, read live from the tools panel. A re-render hands back a
// fresh dropdown at its default, so the player element's attribute is the
// fallback; a missing one is Prompt Skip, the same default as the markup.
function musicIntroMode() {
	var miss = musicPick('#video').attr('miss');
	var select = miss ? document.getElementById(miss + '_intro_mode') : null;
	var mode = select ? select.value : (musicPick('#music').attr('intro_mode') || '');
	if (mode !== 'none' && mode !== 'auto' && mode !== 'prompt') { mode = 'prompt'; }
	return mode;
}

// Auto-detect is the switch that decides whether a show with no learned
// introduction is scanned at all. The tools panel's checkbox is the truth while
// it is mounted; the player element's attribute is the fallback, and a missing
// value is on, the same default as the markup.
function musicAutoDetect() {
	var box = (typeof musicScopedEl == 'function' ? musicScopedEl('music_auto_detect') : document.getElementById('music_auto_detect'));
	if (box) { return !!box.checked; }
	var value = musicPick('#music').attr('auto_detect');
	return !(value === 'off');
}

// Chapter detection rides the same scan, and its own switch decides whether a
// video with no chapters asks for one. The #music attribute is the server's
// saved setting; a missing value is on, the same default as the markup.
function musicChapterDetect() {
	var value = musicPick('#music').attr('chapter_detect');
	return !(value === 'off');
}

// The chapters the entry already carries (its own probe chapters or a detected
// list). A file whose pass already ran carries `chapters_scanned` even when the
// answer was none, so it is not asked again.
function musicChaptersFor(entry) {
	entry = entry || musicCurrentEntry() || {};
	var list = entry.chapters || (entry.info && entry.info.chapters) || [];
	return list.length ? list : null;
}

function musicChaptersSeen(entry) {
	entry = entry || musicCurrentEntry() || {};
	if (musicChaptersFor(entry)) { return true; }
	return !!(entry.chapters_scanned || (entry.info && entry.info.chapters_scanned));
}

function musicIntroNow() {
	if (typeof musicVideoClockEl == 'function' && musicVideoClockEl()) {
		return (parseFloat(musicVideoClockEl().currentTime) || 0) - musicVideoProgramStart();
	}
	var v = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	return ((v && parseFloat(v.currentTime)) || 0) - musicVideoProgramStart();
}

// AutoSkip remembers the track it has already skipped, so a clock that lands
// on a wrong end (or a seek the browser refuses) cannot seek again in a loop.
var musicIntroAuto = { key: '', armed: true };
function musicIntroAutoSkip(intro, now) {
	if (!intro || musicIntroMode() !== 'auto' || (intro.end - intro.start) <= 6) {
		musicIntroAuto.key = '';
		musicIntroAuto.armed = true;
		return;
	}
	var entry = musicCurrentEntry() || {};
	var key = entry.key || entry.file_uuid || entry.file || '';
	if (key !== musicIntroAuto.key) {
		musicIntroAuto.key = key;
		musicIntroAuto.armed = true;
	}
	// The person seeked back before the window: arm it again. A track change
	// has already armed it above.
	if (now < intro.start - 3) { musicIntroAuto.armed = true; }
	if (musicIntroAuto.armed && now >= intro.start && now < intro.end - 3) {
		musicIntroAuto.armed = false;
		musicIntroSeekTo(intro.end);
	}
}

// The credits get their own armed state: a track with both windows must skip
// each once, and one skip must not disarm the other.
var musicCreditsAuto = { key: '', armed: true };
function musicCreditsAutoSkip(credits, now) {
	if (!credits || musicIntroMode() !== 'auto' || (credits.end - credits.start) <= 6) {
		musicCreditsAuto.key = '';
		musicCreditsAuto.armed = true;
		return;
	}
	var entry = musicCurrentEntry() || {};
	var key = entry.key || entry.file_uuid || entry.file || '';
	if (key !== musicCreditsAuto.key) {
		musicCreditsAuto.key = key;
		musicCreditsAuto.armed = true;
	}
	if (now < credits.start - 3) { musicCreditsAuto.armed = true; }
	if (musicCreditsAuto.armed && now >= credits.start && now < credits.end - 3) {
		musicCreditsAuto.armed = false;
		musicIntroSeekTo(credits.end);
	}
}

var musicIntroClockBound = null;
// A seek on the engine's picture element is a seek too; #video's own
// `seeked` does not fire when the engine overlay owns the clock.
function musicIntroBindClock() {
	var clock = (typeof musicVideoClockEl == 'function') ? musicVideoClockEl() : null;
	if (!clock || clock === musicIntroClockBound) { return; }
	$(clock).off('seeked.jawnos_intro').on('seeked.jawnos_intro', function () {
		musicIntroRefresh(this.currentTime);
	});
	musicIntroClockBound = clock;
}

function musicIntroRefresh(now) {
	musicIntroBindClock();
	var intro = musicIntroFor();
	if (typeof now !== 'number' || !isFinite(now)) { now = musicIntroNow(); }
	var mode = musicIntroMode();
	if (mode === 'auto') { musicIntroAutoSkip(intro, now); }
	var credits = musicCreditsFor();
	if (mode === 'auto') { musicCreditsAutoSkip(credits, now); }
	var big = typeof musicPictureBig == 'function' && musicPictureBig() && musicPick('#video').attr('type') == 'video';
	// Prompt Skip keeps each button from three seconds before its window to
	// three seconds before its end; None and AutoSkip never draw either.
	var wanted = false;
	var button = musicIntroButton();
	if (button.length) {
		wanted = !!(mode === 'prompt' && big && intro && (intro.end - intro.start) > 6 &&
			now >= intro.start - 3 && now < intro.end);
		if (wanted) { musicAttrIfChanged(button, 'data-end', intro.end); }
		if (button.hasClass('shown') !== wanted) { button.toggleClass('shown', wanted); }
		musicAttrIfChanged(button, 'aria-hidden', wanted ? 'false' : 'true');
	}
	var credits_wanted = false;
	var credits_button = musicCreditsButton();
	if (credits_button.length) {
		credits_wanted = !!(mode === 'prompt' && big && credits && (credits.end - credits.start) > 6 &&
			now >= credits.start - 3 && now < credits.end);
		if (credits_wanted) { musicAttrIfChanged(credits_button, 'data-end', credits.end); }
		if (credits_button.hasClass('shown') !== credits_wanted) { credits_button.toggleClass('shown', credits_wanted); }
		musicAttrIfChanged(credits_button, 'aria-hidden', credits_wanted ? 'false' : 'true');
	}
	// Either pill needs the strip's corner, not just the introduction's.
	if (typeof musicChapterStrip == 'function') {
		musicChapterStrip().toggleClass('intro_shown', wanted || credits_wanted);
	}
	// The forget controls belong to the tools panel and follow the window, not
	// the button: they are how a taught window is removed.
	var miss = musicPick('#video').attr('miss') || '';
	var forget = miss ? $('#' + miss + '_forget_intro') : $();
	if (forget.length) { forget.toggleClass('shown', !!intro); }
	var forget_credits = miss ? $('#' + miss + '_forget_credits') : $();
	if (forget_credits.length) { forget_credits.toggleClass('shown', !!credits); }
	// The Learn button's own label follows the season cache, and each entry is
	// asked once even in None mode, where no window is drawn at all.
	musicIntroSeasonCheck();
	musicIntroSeasonPaint();
	musicSubtitleSeasonCheck();
	musicSubtitleSeasonPaint();
	// The first second of playback outside the theatre should start the same
	// automatic learn the bigger picture does. The asked/scan/pending guards
	// keep a tick from posting twice: detect sets asked before it returns.
	var auto_entry = musicCurrentEntry() || {};
	var auto_key = musicIntroEntryKey(auto_entry);
	if (musicIntroMode() !== 'none' && musicAutoDetect() && auto_entry.type == 'video' && auto_key
		&& !musicIntroFor(auto_entry) && !musicCreditsFor(auto_entry)
		&& !musicIntroAsked[auto_key] && !musicIntroScan[auto_key] && !musicIntroPending[auto_key]) {
		musicIntroDetect(auto_entry);
	}
}

// Up is Next chapter. In Prompt Skip it lands at the end of the intro while
// the intro plays, or the end of the credits while they play, even when the
// file names no chapter after them; every other mode and moment returns false
// so the ordinary action runs.
function musicIntroNextChapter() {
	if (musicIntroMode() !== 'prompt') { return false; }
	var now = musicIntroNow();
	var intro = musicIntroFor();
	if (intro && now >= intro.start && now < intro.end) {
		musicIntroSeekTo(intro.end);
		return true;
	}
	var credits = musicCreditsFor();
	if (credits && now >= credits.start && now < credits.end) {
		musicIntroSeekTo(credits.end);
		return true;
	}
	return false;
}

// The one seek the buttons, AutoSkip and the Up override share. A local seek
// is an absolute time in the transport's own clock: a percent built from
// musicVideoDuration() lands early when that duration differs from
// sound.duration. The controlled machine still takes a percent of the duration
// it advertises.
function musicIntroSeekTo(end) {
	end = parseFloat(end);
	if (!isFinite(end)) { return; }
	if (musicRemoteTarget()) {
		var remote_duration = parseFloat(music_remote_state.duration) || 0;
		if (remote_duration > 0) { musicRemoteSend('seek_percent', { percent: end / remote_duration * 100 }); }
		return;
	}
	// The engine owns the clock when its live stream is primary. Its element
	// reports Infinity (or clamps an unbuffered currentTime), so the transport's
	// duration check fails and a bare read-back names the old buffered second.
	// Hand the engine the intended second explicitly, as the seek bar does.
	var engine = (typeof musicVideoPrimary == 'function' && musicVideoPrimary()
		&& typeof musicVideoMseSeek == 'function');
	if (typeof musicTransportLocal == 'function') {
		if (musicTransportLocal('seek_time', { time: end })) {
			if (engine) { musicVideoMseSeek(end); }
			return;
		}
	}
	var clock = (typeof musicVideoClockEl == 'function' && musicVideoClockEl()) || (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	if (clock) { clock.currentTime = end; }
	if (engine) { musicVideoMseSeek(end); }
}

function musicIntroSeek() {
	var button = musicIntroButton();
	musicIntroSeekTo(parseFloat(button.attr('data-end')));
}

function musicCreditsSeek() {
	var button = musicCreditsButton();
	musicIntroSeekTo(parseFloat(button.attr('data-end')));
}

// Ask the server to find this show's intro once. The detector runs on the
// machine that holds the library and writes its answer to the cache; the
// details endpoint reads it on the next poll. A manual press reads the same
// route with force so a stale hour marker does not turn it away.
var musicIntroAsked = {};
var musicIntroPolling = {};
var musicIntroStatusTimer = 0;
var musicIntroScan = {};              // key -> { timer, started } for the 2s status poll
var musicIntroScanMax = 20 * 60 * 1000;   // a scan that never clears stops here
var musicIntroLearned = {};           // folder -> 1 once the season's cache is known
var musicIntroSeasonChecked = {};     // entry key -> last status read (ms)
var musicIntroRefetched = {};         // entry key -> 1 after a stale-entry pull
var musicIntroPending = {};           // entry key -> 1 while a detect request is in flight
var musicIntroArmed = { key: '', el: null, timer: 0 };   // the two-click relearn

function musicIntroEntryKey(entry) {
	entry = entry || musicCurrentEntry() || {};
	return entry.key || entry.file_uuid || entry.file || '';
}

function musicIntroFolder(entry) {
	entry = entry || musicCurrentEntry() || {};
	if (entry.album_folder) { return entry.album_folder; }
	if (entry.artist_folder) { return entry.artist_folder; }
	var file = entry.file || entry.filename || '';
	return file ? file.replace(/\/[^\/]*$/, '') : '';
}

// The season is learned when the folder's cache has any windows, or when this
// file's own window is already known (a taught or chapter window counts too).
function musicIntroSeasonState(entry) {
	entry = entry || musicCurrentEntry() || {};
	var folder = musicIntroFolder(entry);
	return {
		learned: !!musicIntroFor(entry) || !!musicCreditsFor(entry) || !!(folder && musicIntroLearned[folder]),
		folder: folder,
		key: musicIntroEntryKey(entry)
	};
}

function musicIntroArmedClear() {
	if (musicIntroArmed.timer) { clearTimeout(musicIntroArmed.timer); }
	musicIntroArmed.key = '';
	musicIntroArmed.el = null;
	musicIntroArmed.timer = 0;
}

// The label the server already translated, or the English fallback translated
// here for a page whose markup predates the data labels.
function musicIntroSeasonLabel(button, name, fallback) {
	var fixed = button.attr('data-' + name + '-label');
	return fixed || ((typeof jawnosT === 'function') ? jawnosT(fallback) : fallback);
}

function musicIntroSeasonPaint(entry) {
	var button = musicIntroLearnButton();
	if (!button.length) { return; }
	entry = entry || musicCurrentEntry() || {};
	var T = function (s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	var key = musicIntroEntryKey(entry);
	var cancel = musicIntroCancelButton();
	if (cancel.length) { cancel.toggleClass('shown', !!(musicIntroScan[key] || musicIntroPending[key])); }
	// An armed click belongs to the button it armed: a re-render (a new node) or
	// a track change drops it.
	if (musicIntroArmed.key && (musicIntroArmed.key !== key || musicIntroArmed.el !== button[0])) {
		musicIntroArmedClear();
	}
	if (musicIntroScan[key] || musicIntroPending[key]) {
		button.prop('disabled', true);
		if (button.text() !== T('Learning…')) { button.text(T('Learning…')); }
		return;
	}
	var state = musicIntroSeasonState(entry);
	var text, hint;
	if (musicIntroArmed.key) {
		text = musicIntroSeasonLabel(button, 'armed', 'Click again to relearn');
		hint = T('Click twice to learn this season again');
	}
	else if (state.learned) {
		text = musicIntroSeasonLabel(button, 'learned', 'Season Learned');
		hint = T('Click twice to learn this season again');
	}
	else {
		text = musicIntroSeasonLabel(button, 'learn', 'Learn this season');
		hint = T("Learn this season's introductions and end credits");
	}
	if (button.text() !== text) { button.text(text); }
	musicAttrIfChanged(button, 'hint', hint);
	musicAttrIfChanged(button, 'title', hint);
}

// One read-only status ask per entry, unless a scan changes what it can answer.
function musicIntroSeasonCheck(entry) {
	entry = entry || musicCurrentEntry() || {};
	if (!entry || entry.type != 'video' || !entry.file) { return; }
	var key = musicIntroEntryKey(entry);
	if (!key) { return; }
	if (musicIntroScan[key] || musicIntroPending[key]) { return; }
	var folder = musicIntroFolder(entry);
	if (folder && (musicIntroFor(entry) || musicCreditsFor(entry))) { musicIntroLearned[folder] = 1; }
	// A season learned elsewhere (another machine, or the cache seeded while
	// this window was open) must be picked up without a reload. The status
	// ask is cheap, so it is repeated after half a minute.
	var checked = musicIntroSeasonChecked[key] || 0;
	if (checked && (Date.now() - checked) < 30000) { return; }
	musicIntroSeasonChecked[key] = Date.now();
	$.post('/music/intro', {
		action: 'status',
		file: entry.file,
		unlock: musicPick('#music').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	}, function (r) {
		r = r || {};
		if (!r.ok) { return; }
		musicIntroApplyStatusWindows(key, r);
		if (r.state === 'scanning' || r.phase) {
			// A scan started before this page loaded (or before a tree restart)
			// is adopted here: the same poll and bar the Learn button starts.
			musicJobsRegister('intro', entry, r);
			musicIntroScanBegin(entry);
			if (musicIntroScanShown(key)) { musicIntroProgressPaint(r); }
			musicIntroSeasonPaint(entry);
			return;
		}
		// The job is gone but its last phase may still be painted (the 2s tick
		// was never armed for this entry). Finish it here with the result.
		if (musicIntroScanShown(key) && musicIntroProgressEl().hasClass('shown')) {
			musicIntroScanFinish(entry, key);
			return;
		}
		// Set the flag both ways: a cache cleared or forgotten elsewhere must not
		// leave this window still saying Season Learned.
		var learned = r.season_learned ? 1 : 0;
		if (r.folder) { musicIntroLearned[r.folder] = learned; }
		if (folder) { musicIntroLearned[folder] = learned; }
		// The queue entry may have been probed before the window existed; a
		// learned season with no window in this row is re-read once so the
		// pill can use it now. The scan/Forget paths clear this flag.
		if (learned && !musicIntroFor(entry) && !musicIntroRefetched[key]) {
			musicIntroRefetched[key] = 1;
			musicTrackEnrich(key, function () { musicRepaintCurrent(); }, true);
		}
		if (musicIntroScanShown(key)) { musicIntroSeasonPaint(entry); }
	}, 'json');
}

function musicIntroArm(entry) {
	musicIntroArmedClear();
	var key = musicIntroEntryKey(entry);
	if (!key) { return; }
	musicIntroArmed.key = key;
	musicIntroArmed.el = musicIntroLearnButton()[0] || null;
	musicIntroSeasonPaint(entry);
	musicIntroArmed.timer = setTimeout(function () {
		musicIntroArmed.key = '';
		musicIntroArmed.el = null;
		musicIntroArmed.timer = 0;
		musicIntroSeasonPaint();
	}, 3000);
}

function musicIntroStatus(text, hold) {
	var miss = musicPick('#video').attr('miss') || '';
	var line = miss ? $('#' + miss + '_intro_status') : $();
	if (!line.length) { return; }
	clearTimeout(musicIntroStatusTimer);
	line.text(text ? ((typeof jawnosT === 'function') ? jawnosT(text) : text) : '');
	if (hold) { musicIntroStatusTimer = setTimeout(function() { line.text(''); }, hold); }
}

// The progress line is built from parts that are already translated (the phase
// words by jawnosT, the episode label as content), so it is set directly rather
// than sending the whole stitched sentence through the exact-match translator.
function musicIntroStatusRaw(text) {
	var miss = musicPick('#video').attr('miss') || '';
	var line = miss ? $('#' + miss + '_intro_status') : $();
	if (!line.length) { return; }
	clearTimeout(musicIntroStatusTimer);
	line.text(text || '');
}

function musicIntroProgressEl() {
	var miss = musicPick('#video').attr('miss') || '';
	return miss ? $('#' + miss + '_intro_progress') : $();
}

function musicIntroProgressHide() {
	musicIntroProgressEl().removeClass('shown unknown').find('.bar').css('width', '0%');
}

// The estimate reads the server's elapsed time and the share already done, so a
// slow phone or a tab that slept does not skew it.
function musicIntroEta(st) {
	var T = function (s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	var percent = parseFloat(st.percent);
	var elapsed = parseFloat(st.elapsed);
	if (!isFinite(percent) || percent <= 0 || !isFinite(elapsed) || elapsed <= 0) {
		return T('Estimating…');
	}
	var remain = elapsed * (100 - percent) / percent;
	if (remain < 60) { return T('less than a minute'); }
	return '~' + Math.max(1, Math.round(remain / 60)) + ' ' + T('min left');
}

// Paint one progress answer: the bar's share, and the phase with its estimate.
// A stalled row says so instead of pretending to know how far it is.
function musicIntroProgressPaint(st) {
	st = st || {};
	var T = function (s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	var percent = parseFloat(st.percent);
	if (!isFinite(percent) || percent < 0) { percent = 0; }
	if (percent > 100) { percent = 100; }
	var bar = musicIntroProgressEl();
	if (bar.length) {
		bar.addClass('shown');
		bar.toggleClass('unknown', percent <= 0);
		bar.find('.bar').css('width', percent + '%');
	}
	if (st.stalled) {
		musicIntroStatusRaw(T('This is taking longer than usual…'));
		return;
	}
	var phase = st.phase || '';
	var label = st.label || '';
	var done = parseInt(st.done, 10) || 0;
	var total = parseInt(st.total, 10) || 0;
	var text;
	if (phase === 'fingerprint') {
		text = T('Reading') + ' ' + (label || T('this episode')) + ' (' + done + ' of ' + total + ')…';
	} else if (phase === 'match') {
		text = (label || T('Comparing episodes')) + ' (' + done + ' of ' + total + ')…';
	} else if (phase === 'reference') {
		text = T('Matching the season reference') + ' ' + (label || T('this episode')) + ' (' + done + ' of ' + total + ')…';
	} else if (phase === 'credits') {
		text = T('Reading the end credits') + ' ' + (label || T('this file')) + ' (' + done + ' of ' + total + ')…';
	} else if (phase === 'chapters') {
		text = T('Reading chapters') + ' ' + (label || T('this file')) + ' (' + done + ' of ' + total + ')…';
	} else if (phase === 'save') {
		text = T('Saving the intro windows…');
	} else if (phase === 'done') {
		text = T('Finishing up…');
	} else {
		text = T('Scanning this season…');
	}
	if (phase !== 'save' && phase !== 'done') {
		text += ' · ' + musicIntroEta(st);
	}
	musicIntroStatusRaw(text);
}

function musicIntroScanStop(key) {
	var state = key ? musicIntroScan[key] : null;
	if (state && state.timer) { clearTimeout(state.timer); }
	if (key) { delete musicIntroScan[key]; musicJobsFinish('intro', key); }
}

// The status line and the bar belong to whatever is on screen, so a scan for a
// show the person has already left does not paint another show's line.
function musicIntroScanShown(key) {
	var current = musicCurrentEntry() || {};
	return !current.key || current.key === key;
}

// The status route carries the file's own windows. The priority pass files the
// playing file's window while the season scan is still running, so this merges
// it into the queue entry the player reads and redraws the pills at once,
// instead of waiting for the 15-second details poll or the scan's end.
function musicIntroApplyStatusWindows(key, r) {
	if (!key || !r) { return false; }
	var entry = musicEntryByKey(key);
	if (!entry) { return false; }
	var changed = false;
	$.each(['intro', 'credits'], function (i, kind) {
		var win = r[kind];
		if (!win || typeof win !== 'object') { return; }
		var start = parseFloat(win.start != null ? win.start : win.start_time);
		var end = parseFloat(win.end != null ? win.end : win.end_time);
		if (!isFinite(start) || !isFinite(end) || end <= start) { return; }
		var have = entry[kind] || (entry.info && entry.info[kind]) || null;
		if (have && parseFloat(have.start) === start && parseFloat(have.end) === end) { return; }
		var value = { start: start, end: end, source: win.source || 'audio' };
		entry[kind] = value;
		if (entry.info) { entry.info[kind] = value; }
		changed = true;
	});
	if (!changed) { return false; }
	var current = musicCurrentEntry();
	if (current && musicIntroEntryKey(current) === key) { musicIntroRefresh(); }
	else if (musicIntroScanShown(key)) { musicRepaintCurrent(); }
	return true;
}

// The chapter pass files a file's chapters while the scan is still running.
// The status poll carries them so the strip can fill in without a reload. A
// file with its own probe chapters (or marks already in place) is never
// replaced; the detected list only fills a row that has none.
function musicIntroApplyStatusChapters(key, r) {
	if (!key || !r || !r.chapters || !r.chapters.length) { return false; }
	var entry = musicEntryByKey(key);
	if (!entry) { return false; }
	var have = entry.chapters || (entry.info && entry.info.chapters) || [];
	if (have.length) { return false; }
	entry.chapters = r.chapters;
	if (entry.info) { entry.info.chapters = r.chapters; }
	var current = musicCurrentEntry();
	if (current && musicIntroEntryKey(current) === key) { musicChaptersRefresh(); }
	return true;
}

// The idle answer means the job is gone. The 2s tick owns this, but a scan
// adopted by the 30s season check (or a tick that was never armed) must not
// leave the last phase and its bar on screen: finish it the same way.
function musicIntroScanFinish(entry, key) {
	if (!key) { return; }
	// What the entry carried when the scan began tells a chapters-only pass from
	// an intro one: the windows were already there and only chapters were new.
	var state = musicIntroScan[key] || {};
	musicJobsFinish('intro', key);
	musicIntroScanStop(key);
	musicTrackEnrich(key, function () {
		if (!musicIntroScanShown(key)) { return; }
		var found = musicEntryByKey(key);
		var has_chapters = !!musicChaptersFor(found);
		var new_chapters = has_chapters && !state.had_chapters;
		if (state.had_window && new_chapters) { musicRepaintCurrent(); musicIntroChaptersFound(); }
		else if (musicIntroFor(found)) { musicRepaintCurrent(); musicIntroFound(); }
		else if (musicCreditsFor(found)) { musicRepaintCurrent(); musicIntroCreditsFound(); }
		else if (new_chapters) { musicRepaintCurrent(); musicIntroChaptersFound(); }
		else { musicIntroProgressHide(); musicIntroNoIntro(); }
	}, true);
}

// Poll the read-only status route every two seconds while a scan runs, so the
// bar and the estimate move between the 15s details polls. The hard cap stops a
// job row that never clears from polling forever.
function musicIntroScanTick(entry, key) {
	var state = musicIntroScan[key];
	if (!state) { return; }
	if (Date.now() - state.started > musicIntroScanMax) {
		musicIntroScanStop(key);
		if (musicIntroScanShown(key)) { musicIntroProgressHide(); musicIntroNoIntro(); }
		return;
	}
	$.post('/music/intro', {
		action: 'status',
		file: entry.file,
		unlock: musicPick('#music').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	}, function (r) {
		if (!musicIntroScan[key]) { return; }
		r = r || {};
		musicJobsUpdate('intro', key, r);
		musicIntroApplyStatusWindows(key, r);
		musicIntroApplyStatusChapters(key, r);
		if (r.state === 'scanning' || r.phase) {
			if (musicIntroScanShown(key)) { musicIntroProgressPaint(r); }
			musicIntroScan[key].timer = setTimeout(function () { musicIntroScanTick(entry, key); }, 2000);
			return;
		}
		// Idle: the job finished. One details read fetches the window it wrote.
		musicIntroScanFinish(entry, key);
	}, 'json').fail(function () {
		if (!musicIntroScan[key]) { return; }
		// A dropped poll (a sleeping machine, a network blip) is simply retried.
		musicIntroScan[key].timer = setTimeout(function () { musicIntroScanTick(entry, key); }, 2000);
	});
}

function musicIntroScanBegin(entry) {
	entry = entry || musicCurrentEntry() || {};
	if (!entry || !entry.file) { return; }
	var key = musicIntroEntryKey(entry);
	if (!key) { return; }
	if (musicIntroScan[key]) { return; }
	musicIntroScan[key] = {
		timer: 0,
		started: Date.now(),
		had_window: !!(musicIntroFor(entry) || musicCreditsFor(entry)),
		had_chapters: !!musicChaptersFor(entry)
	};
	musicIntroProgressPaint({ state: 'scanning', phase: '', done: 0, total: 0, percent: 0, elapsed: 0 });
	musicIntroScan[key].timer = setTimeout(function () { musicIntroScanTick(entry, key); }, 2000);
}

function musicIntroLearnEnable() {
	musicIntroLearnButton().prop('disabled', false);
}

function musicIntroFound() {
	var entry = musicCurrentEntry() || {};
	var folder = musicIntroFolder(entry);
	musicJobsFinish('intro', musicIntroEntryKey(entry));
	if (folder) { musicIntroLearned[folder] = 1; }
	delete musicIntroSeasonChecked[musicIntroEntryKey(entry)];
	delete musicIntroRefetched[musicIntroEntryKey(entry)];
	musicIntroLearnEnable();
	musicIntroProgressHide();
	musicIntroStatus('Intro found', 4000);
	musicIntroSeasonPaint(entry);
	musicIntroRefresh();
}

function musicIntroCreditsFound() {
	var entry = musicCurrentEntry() || {};
	var folder = musicIntroFolder(entry);
	musicJobsFinish('intro', musicIntroEntryKey(entry));
	if (folder) { musicIntroLearned[folder] = 1; }
	delete musicIntroSeasonChecked[musicIntroEntryKey(entry)];
	delete musicIntroRefetched[musicIntroEntryKey(entry)];
	musicIntroLearnEnable();
	musicIntroProgressHide();
	musicIntroStatus('Credits found', 4000);
	musicIntroSeasonPaint(entry);
	musicIntroRefresh();
}

// A chapters-only pass has no window to announce; the strip is the result.
function musicIntroChaptersFound() {
	var entry = musicCurrentEntry() || {};
	musicJobsFinish('intro', musicIntroEntryKey(entry));
	musicIntroLearnEnable();
	musicIntroProgressHide();
	musicIntroStatus('Chapters found', 4000);
	musicIntroSeasonPaint(entry);
	musicChaptersRefresh();
}

function musicIntroNoIntro() {
	// The old windows are kept by the server when a re-scan finds nothing, so
	// the season flag is re-read rather than cleared here.
	var entry = musicCurrentEntry() || {};
	musicJobsFinish('intro', musicIntroEntryKey(entry));
	delete musicIntroSeasonChecked[musicIntroEntryKey(entry)];
	delete musicIntroRefetched[musicIntroEntryKey(entry)];
	musicIntroLearnEnable();
	musicIntroProgressHide();
	musicIntroStatus('No intro found');
	musicIntroSeasonPaint(entry);
}

function musicIntroDetect(entry, manual, force) {
	entry = entry || musicCurrentEntry() || {};
	if (!entry || entry.type != 'video' || !entry.file) { return; }
	if (!force && (musicIntroFor(entry) || musicCreditsFor(entry)) && !(musicChapterDetect() && !musicChaptersSeen(entry))) {
		if (manual) { musicIntroFor(entry) ? musicIntroFound() : musicIntroCreditsFound(); }
		return;
	}
	var key = musicIntroEntryKey(entry);
	if (!key) { return; }
	if (!manual && musicIntroAsked[key]) { return; }
	if (!manual) { musicIntroAsked[key] = 1; }
	musicIntroArmedClear();
	delete musicIntroSeasonChecked[musicIntroEntryKey(entry)];
	delete musicIntroRefetched[musicIntroEntryKey(entry)];
	musicIntroPending[key] = 1;
	var button = musicIntroLearnButton();
	if (button.length) {
		button.prop('disabled', true).text((typeof jawnosT === 'function') ? jawnosT('Learning…') : 'Learning…');
	}
	musicIntroStatus(manual ? 'Scanning this season…' : 'Learning this season…');
	$.post('/music/intro', {
		action: 'detect',
		file: entry.file,
		force: manual ? 1 : 0,
		chapters: (musicChapterDetect() && !musicChaptersSeen(entry)) ? 1 : 0,
		unlock: musicPick('#music').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	}, function (r) {
		delete musicIntroPending[key];
		r = r || {};
		if (r.reason) { musicIntroStatus(r.reason); musicIntroLearnEnable(); musicIntroSeasonPaint(entry); return; }
		if (r.cached) {
			if (entry.key && typeof musicTrackEnrich === 'function') {
				musicTrackEnrich(entry.key, function () { musicRepaintCurrent(); }, true);
			}
			musicIntroFound();
			return;
		}
		if (r.credits_cached) {
			if (entry.key && typeof musicTrackEnrich === 'function') {
				musicTrackEnrich(entry.key, function () { musicRepaintCurrent(); }, true);
			}
			musicIntroCreditsFound();
			return;
		}
		if (r.queued || r.scanning) {
			musicJobsRegister('intro', entry, r);
			if (r.state === 'scanning' || r.phase) { musicIntroProgressPaint(r); }
			else { musicIntroStatus(manual ? 'Scanning this season…' : 'Learning this season…'); }
			musicIntroPoll(entry, 0);
			musicIntroScanBegin(entry);
			return;
		}
		musicIntroNoIntro();
	}, 'json').fail(function () {
		// A dropped request must not leave the button disabled forever.
		delete musicIntroPending[key];
		musicIntroLearnEnable();
		musicIntroSeasonPaint(entry);
	});
}

function musicIntroPoll(entry, tries) {
	tries = tries || 0;
	entry = entry || musicCurrentEntry() || {};
	var key = musicIntroEntryKey(entry);
	if (!key) { return; }
	if (tries >= 8) {
		delete musicIntroPolling[key];
		// The 2s status poll owns the scan while it runs: only a scan that has
		// finished and left no window is a no-intro.
		if (!musicIntroScan[key]) { musicIntroNoIntro(); }
		return;
	}
	// One poll per track: a manual press while the automatic poll is already
	// running changes the status line, not the number of timers.
	if (tries === 0 && musicIntroPolling[key]) { return; }
	musicIntroPolling[key] = 1;
	setTimeout(function () {
		musicTrackEnrich(key, function () {
			var found = musicEntryByKey(key);
			if (musicIntroFor(found)) {
				delete musicIntroPolling[key];
				musicIntroScanStop(key);
				musicIntroProgressHide();
				musicRepaintCurrent();
				musicIntroFound();
			}
			else if (musicCreditsFor(found)) {
				delete musicIntroPolling[key];
				musicIntroScanStop(key);
				musicIntroProgressHide();
				musicRepaintCurrent();
				musicIntroCreditsFound();
			}
			else { musicIntroPoll(found || entry, tries + 1); }
		}, true);
	}, 15000);
}

$(document).on('click', '.music_skip_intro', function(e) {
	e.preventDefault();
	musicIntroSeek();
});

$(document).on('click', '.music_skip_credits', function(e) {
	e.preventDefault();
	musicCreditsSeek();
});

$(document).on('click', '.music_learn_intro', function(e) {
	e.preventDefault();
	if ($(this).prop('disabled')) { return; }
	var entry = musicCurrentEntry() || {};
	var state = musicIntroSeasonState(entry);
	var key = musicIntroEntryKey(entry);
	if (!state.learned) {
		// One click starts the scan the first time.
		musicIntroArmedClear();
		musicIntroDetect(entry, true);
		return;
	}
	// Season Learned: the first click only arms, so a single click never rescans
	// a season the person is happy with. The second click inside the window is
	// the forced re-learn.
	if (musicIntroArmed.key && musicIntroArmed.key === key) {
		musicIntroArmedClear();
		musicIntroDetect(entry, true, true);
		return;
	}
	musicIntroArm(entry);
});

// ---- the tools panel's pill selector ----------------------------------------
// The panel shows one group at a time; the row of pills chooses it, and the
// choice is remembered on this machine (localStorage, like the other local view
// choices), so opening the window again returns to that pill. The first group
// is active in the markup, so a window without the script still opens on
// something.
var musicToolTab = (function () {
	var saved = '';
	try { saved = localStorage.getItem('music_tools_tab') || ''; } catch (e) { saved = ''; }
	return (saved === 'intros' || saved === 'subtitles' || saved === 'visualizer' || saved === 'tools')
		? saved : 'intros';
})();

function musicToolsPanel() {
	var miss = musicPick('#video').attr('miss') || '';
	var panel = miss ? document.getElementById(miss + '_tools_panel') : null;
	return panel ? $(panel) : musicPick('.media_controls .media_tools_panel').first();
}

function musicToolTabApply() {
	var panel = musicToolsPanel();
	if (!panel.length) { return; }
	var wanted = musicToolTab || 'intros';
	var found = false;
	panel.find('.media_tool_tab').each(function () {
		var on = ($(this).attr('data-group-target') || '') === wanted;
		$(this).toggleClass('active', on).attr('aria-selected', on ? 'true' : 'false');
		if (on) { found = true; }
	});
	if (!found) {
		wanted = 'intros';
		panel.find('.media_tool_tab').first().addClass('active').attr('aria-selected', 'true');
	}
	panel.find('.media_tool_group').each(function () {
		$(this).toggleClass('active', ($(this).attr('data-group') || '') === wanted);
	});
	if (typeof musicChaptersPlace == 'function') { musicChaptersPlace(); }
}

$(document).on('click', '.media_tool_tab', function (e) {
	e.preventDefault();
	musicToolTab = $(this).attr('data-group-target') || 'intros';
	try { localStorage.setItem('music_tools_tab', musicToolTab); } catch (error) {}
	musicToolTabApply();
	// Opening a group is the natural moment to re-read its season, so a scan
	// started elsewhere is reflected when its pill comes into view.
	setTimeout(function () { musicIntroSeasonCheck(); musicIntroSeasonPaint(); musicSubtitleSeasonCheck(); musicSubtitleSeasonPaint(); }, 0);
});

$(document).on('click', '.media_tools_toggle', function () {
	// The Learn button lives in this panel; opening it is the natural moment
	// to re-read the season, so a seed or a scan elsewhere is reflected.
	setTimeout(function () { musicToolTabApply(); musicIntroSeasonCheck(); musicIntroSeasonPaint(); musicSubtitleSeasonCheck(); musicSubtitleSeasonPaint(); }, 0);
});

// Apply the remembered pill as soon as the panel exists; the markup's active
// class is only the fallback before this runs.
$(function () { musicToolTabApply(); });

$(document).on('change', '.music_intro_mode', function() {
	var mode = this.value;
	if (mode !== 'none' && mode !== 'auto' && mode !== 'prompt') { mode = 'prompt'; }
	this.value = mode;
	musicPick('#music').attr('intro_mode', mode);
	settingSetter({ app: 'music', setting: 'intro_mode', value: mode });
	musicIntroRefresh();
});

// The Auto-detect switch. It is a music setting, so the controlled machine when
// this window is remote writes its own copy, exactly as the transport does.
$(document).on('change', '#music_auto_detect', function() {
	var value = this.checked ? 'on' : 'off';
	musicPick('#music').attr('auto_detect', value);
	musicSettingSave({ app: 'music', setting: 'auto_detect', value: value });
});

// The chapter switch. Detection is folded into the intro/credits scan, so the
// library machine reads this setting when it runs that pass; existing chapters
// are left in place.
$(document).on('change', '#music_chapter_detect', function() {
	var value = this.checked ? 'on' : 'off';
	musicSettingSave({ app: 'music', setting: 'chapter_detect', value: value });
});

// The loop markers are already the person's way of saying "this part"; the
// two buttons turn those points into the intro for this file, or forget it.
$(document).on('click', '.music_use_intro', function(e) {
	e.preventDefault();
	var entry = musicCurrentEntry() || {};
	var start = parseFloat(musicPick('#video').attr('loop_start'));
	var end = parseFloat(musicPick('#video').attr('loop_end'));
	if (!entry.file || !isFinite(start) || !isFinite(end) || end <= start + 5) { return; }
	$.post('/music/intro', {
		action: 'set', file: entry.file, start: start, end: end,
		location: entry.location || '', relative: entry.relative || '',
		digest: entry.digest || '',
		unlock: musicPick('#music').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : ''
	}, function (r) {
		if (!r || !r.ok || !r.intro) { return; }
		entry.intro = r.intro;
		if (entry.info) { entry.info.intro = r.intro; }
		musicIntroAsked[entry.file_uuid || entry.file] = 1;
		musicIntroRefresh();
	}, 'json');
});

$(document).on('click', '.music_forget_intro', function(e) {
	e.preventDefault();
	var entry = musicCurrentEntry() || {};
	if (!entry.file) { return; }
	$.post('/music/intro', {
		action: 'clear', file: entry.file,
		location: entry.location || '', relative: entry.relative || '',
		digest: entry.digest || '',
		unlock: musicPick('#music').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : ''
	}, function (r) {
		if (!r || !r.ok) { return; }
		delete entry.intro;
		if (entry.info) { delete entry.info.intro; }
		// The folder cache may have lost its last window, so read the season
		// flag again rather than trusting the label it was showing.
		delete musicIntroSeasonChecked[musicIntroEntryKey(entry)];
	delete musicIntroRefetched[musicIntroEntryKey(entry)];
		musicIntroRefresh();
	}, 'json');
});

// The end credits use the same two controls and the same route, with kind set
// to credits. The archive row's portable identity travels with the window so a
// peer holding the same bytes can find it.
$(document).on('click', '.music_use_credits', function(e) {
	e.preventDefault();
	var entry = musicCurrentEntry() || {};
	var start = parseFloat(musicPick('#video').attr('loop_start'));
	var end = parseFloat(musicPick('#video').attr('loop_end'));
	if (!entry.file || !isFinite(start) || !isFinite(end) || end <= start + 5) { return; }
	$.post('/music/intro', {
		action: 'set', kind: 'credits', file: entry.file, start: start, end: end,
		location: entry.location || '', relative: entry.relative || '',
		digest: entry.digest || '',
		unlock: musicPick('#music').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : ''
	}, function (r) {
		if (!r || !r.ok || !r.credits) { return; }
		entry.credits = r.credits;
		if (entry.info) { entry.info.credits = r.credits; }
		musicIntroRefresh();
	}, 'json');
});

$(document).on('click', '.music_forget_credits', function(e) {
	e.preventDefault();
	var entry = musicCurrentEntry() || {};
	if (!entry.file) { return; }
	$.post('/music/intro', {
		action: 'clear', kind: 'credits', file: entry.file,
		location: entry.location || '', relative: entry.relative || '',
		digest: entry.digest || '',
		unlock: musicPick('#music').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : ''
	}, function (r) {
		if (!r || !r.ok) { return; }
		delete entry.credits;
		if (entry.info) { delete entry.info.credits; }
		musicIntroRefresh();
	}, 'json');
});

$(document).on('timeupdate.jawnos_intro seeked.jawnos_intro', '#video', function() {
	musicIntroRefresh(this.currentTime);
});

$(document).on('click', '.music_chapter_tile', function() {
	var v = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	var start = parseFloat($(this).attr('start_time'));
	if (!v || !isFinite(start)) { return; }
	v.currentTime = start;
	// the playing interval sees the jump and carries it to the remote outputs,
	// the same way the previous/next chapter buttons' seeks are carried
});

$(window).on('resize.music_chapters', function() {
	if (musicChapterStrip().hasClass('shown')) { musicChaptersPlace(); }
});

// In and out of fullscreen the player's own picture is put back where it
// belongs; the visualiser's picture is placed by its own frame loop. The two
// floating sheets move into the fullscreen element too, so they stay visible
// over the picture, and return to the window frame when the player leaves it.
$(document).on('fullscreenchange webkitfullscreenchange', function() {
	musicPick('#music_configuration, #music_audio_panel').filter(':visible').each(function() {
		musicConfigFloat($(this));
	});
	if (musicFullscreenElement()) {
		// the top layer is the real thing, so the restored dress steps aside
		musicPick('#music').removeClass('music_fullscreen');
		musicFullscreenWindow(false);
		musicFullscreenGestureRemove();
		musicFullscreenIntent = true;
		musicWasFullscreen = true;
		musicFullscreenAsking = false;
		clearTimeout(musicFullscreenExitTimer);
		musicFullscreenRestoreDisarm();
		// a fullscreen starts with the controls in reach; the idle timer takes
		// them away again when the pointer rests
		musicChromeShow(musicPick('#interface'));
		musicChromeShow(musicPick('#music .media_controls.music_player_bar'));
		try { playerCacheSaver(undefined, true); } catch (e) {}
	}
	else if (musicWasFullscreen) {
		musicWasFullscreen = false;
		// A reload leaves fullscreen on the way out. Clearing the choice here
		// would erase it before pagehide's save; the delayed clear keeps the
		// next open fullscreen, while a real exit is still remembered. A page
		// put away in the background keeps the choice for its return.
		if (!document.hidden) {
			clearTimeout(musicFullscreenExitTimer);
			musicFullscreenExitTimer = setTimeout(function() {
				if (musicFullscreenElement() || musicPseudoFullscreen()) { return; }
				musicFullscreenIntent = false;
				try { playerCacheSaver(undefined, true); } catch (e) {}
			}, 1200);
		}
		musicFullscreenAsking = false;
		// a real leave puts the bars back too, in case the idle timer had
		// slid them off the edges
		musicChromeShow(musicPick('#interface'));
		musicChromeShow(musicPick('#music .media_controls.music_player_bar'));
	}
	musicPicturePlace();
	musicVisualSelectSize();
	// a fullscreen is the other time the picture is big enough for chapters
	musicChaptersRefresh();
	musicTitleFit();
	musicChromeArm();
});

// The theatre's two bars slide instead of fading. The class is the state,
// because a bar moved off the edge is still :visible to jQuery; the mousemove
// handler in the video include and the theatre's own enter/leave ask these
// rather than a display test. music.css owns the distance and the timing.
function musicChromeShow(el) {
	el = $(el);
	if (!el.length) { return; }
	if (!el.is(':visible')) {
		// a first reveal: start off the edge, then let removing the class animate
		el.addClass('music_chrome_hidden').show();
		void el[0].offsetHeight;
	}
	el.removeClass('music_chrome_hidden');
}
function musicChromeHide(el) {
	el = $(el);
	if (el.length && el.is(':visible')) { el.addClass('music_chrome_hidden'); }
}
// A reload restores the theatre or a fullscreen with no pointer movement to arm
// the include's auto-hide, so the bars would stay over the picture for ever.
// The include owns the pointer and touch cadence; music.js only asks it to
// start counting again after entering the big picture.
function musicChromeArm() {
	if (typeof window.jawnosMusicChromeArm == 'function') { window.jawnosMusicChromeArm(); }
}
// The picture's own mousemove handler lives in the video include. Keep a
// window-level one as well: a window restored from a shell without that script,
// or a second video include with the same element id, can leave the player bar
// hidden over the album artwork with no way back. A tap has no mousemove at
// all, so the same handler answers touchstart. Showing is idempotent; the
// include's timer still owns the hide. A genuine move or tap only: a
// mouseenter can be the engine's own reaction to the bars sliding away (the
// hover target changes), and answering it put the bars back for ever instead
// of letting them leave the picture.
var musicChromeGestureAt = 0;
var musicChromeMoveAt = null;
$(document).on('mousemove touchstart pointerdown', '#music', function(e) {
	if (!musicPictureBig()) { return; }
	// Only a real move or tap reveals. The engine can raise a mousemove of its
	// own when the sliding bars change what is under a resting pointer; it
	// repeats the last point (a zero movement is only a hint), so ignore an
	// unchanged coordinate. touchstart and pointerdown stay unguarded.
	if (e.type == 'mousemove') {
		var move_ev = e.originalEvent || e;
		if (musicChromeMoveAt && musicChromeMoveAt.x === move_ev.clientX
			&& musicChromeMoveAt.y === move_ev.clientY) { return; }
		musicChromeMoveAt = { x: move_ev.clientX, y: move_ev.clientY };
	}
	var now = Date.now();
	if (now - musicChromeGestureAt < 250) { return; }
	musicChromeGestureAt = now;
	musicChromeShow(musicPick('#interface'));
	musicChromeShow(musicPick('#music .media_controls.music_player_bar'));
	musicChromeArm();
});

function theatreModeOn() {
	if (musicRemoteTarget()) { return; }
	musicPick('#music_library').hide();
	musicPick('#video').show();
	var bs = musicPick('#video').attr('big_style');
	musicPick('#video').attr('style', bs);
	// the theatre's dress is the whole style attribute: the enhancement's CSS
	// variables live there too, so re-apply them or the saved preset shows on
	// the next Audio drawer open instead of here
	musicVideoEnhanceApply();
	musicVideoMseLayout();
	musicPick('#music').css({'background-color':'black'});
	musicPick('#video').attr('theatre_mode', 'on');
	if (musicPick('#video').attr('type') == 'audio') {
		musicPick('#video').hide();
		// the cover comes from the queue's thumb, not from whichever row is
		// mounted; an unmounted playing track now still fills the theatre
		var entry = musicCurrentEntry() || {};
		if (entry.thumb) {
			musicPick('#music_album_cover').attr('src', entry.thumb).show();
		}
		else {
			musicPick('#music_album_cover').hide();
			musicTrackEnrich(entry.key || musicSongKey(entry));
		}
	}
	else if (musicPick('#video').attr('src')) {
		musicPick('#video').show();
		// the interface slides with the theatre controls (see the video include),
		// so the gear only has to stop being hidden here
		musicChromeHide(musicPick('#interface'));
		musicPick('#music_padlock_toggle').hide();
		musicPick('#music_album_cover').hide()
	}
	musicChaptersRefresh();
	musicVisualSelectSize();
	// the restored theatre arms the include's idle timer, so the bars can leave
	// the picture without waiting for the pointer to move
	musicChromeArm();
	// the native picture's rectangle changed dress; follow it at once
	if (typeof musicNativeVideoSoon == 'function') { try { musicNativeVideoSoon(); } catch (e) {} }
}

function theatreModeOff() {
	musicPick('#music_library').show();
	musicPick('#music').css({'background-color': musicPick('#music').attr('background_colour')});
	if (musicPick('#video').attr('type') == 'video') {
		// the picture goes back to its corner - unless the player itself is
		// filling the screen, where a corner thumbnail is not what is wanted.
		// Clear theatre_mode first: musicPictureBig reads it, and while it was
		// still 'on' the check called the theatre itself big and re-applied
		// big_style, so leaving the theatre never shrank the picture back
		musicPick('#video').attr('theatre_mode', 'off');
		var style = musicPick('#video').attr(musicPictureBig() ? 'big_style' : 'thumb_style');
		musicPick('#video').attr('style', style);
		// leaving the theatre rewrites the style too; keep the enhancement's
		// variables on the new dress
		musicVideoEnhanceApply();
		musicVideoMseLayout();
	}
	else {
		musicPick('#video').hide();
	}
	// Both paths are out of the theatre now (the audio path still carried the
	// attribute from the theatre). Only an ordinary window takes the bars back;
	// a leave into fullscreen is still a big picture, where the pointer's own
	// idle timer owns them.
	musicPick('#video').attr('theatre_mode', 'off');
	if (!musicPictureBig()) {
		musicChromeShow(musicPick('#interface'));
		// a leave from the theatre puts the player bar back too, even if the idle
		// timer had left it off the edge
		musicChromeShow(musicPick('#music .media_controls.music_player_bar'));
	}
	musicPick('#music_padlock_toggle').show();
	musicPick('#music_configuration_toggle').show();
	musicPick('#music_album_cover').hide();
	// the native picture's rectangle changed dress; follow it at once
	if (typeof musicNativeVideoSoon == 'function') { try { musicNativeVideoSoon(); } catch (e) {} }
	// a stay in fullscreen keeps the chapters; a real leave from the big
	// picture takes them with the rest of the theatre chrome
	musicVisualSelectSize();
	musicChaptersRefresh();
	// The auto-skip seek replays the overlay, whose onplaying calls this; without
	// an arm the bars it just showed would never have an idle timer to hide them.
	musicChromeArm();
}

$(document).on('change', '.music_subtitle_mode', function () {
	var mode = musicSubtitleModeNormalise(this.value);
	this.value = mode;
	musicSubtitle.cancelled = {};
	musicPick('#music').attr('subtitle_mode', mode);
	musicSettingSave({ app: 'music', setting: 'subtitles', value: mode });
	musicSubtitleApplyMode(mode, musicCurrentEntry() || {});
	// A paused native run does not tick musicVideoMseSync, so a subtitle
	// toggle must move it to MSE here; otherwise the native host keeps the
	// picture and the browser text track stays hidden.
	if (typeof musicNativeVideoCaptionCheck == 'function') {
		try { musicNativeVideoCaptionCheck(); } catch (e) {}
	}
});

// The engine's two pickers. They are music settings, so the next run - here
// or in another window on this machine - uses the same model and language.
// A model that is not installed is offered for download instead of silently
// falling back to a smaller one; the download runs on the server and the
// select stays disabled until the model is ready or the download fails.
var musicSubtitleModelTimer = 0;
function musicSubtitleModelLabel(select, value) {
	var label = value;
	select.find('option').each(function () { if (this.value === value) { label = $(this).text(); } });
	return label;
}
function musicSubtitleModelPoll(select, value, previous, label) {
	clearTimeout(musicSubtitleModelTimer);
	var T = function (s) { return (typeof jawnosT == 'function') ? jawnosT(s) : s; };
	musicSubtitlePost('model_status', musicCurrentEntry() || {}, { model: value }, function (r) {
		r = r || {};
		if (r.installed) {
			select.attr('data-current', value).prop('disabled', false);
			musicSettingSave({ app: 'music', setting: 'subtitles_model', value: value });
			musicSubtitleStatus(T('Model installed'), 5000);
			return;
		}
		if (r.state === 'failed') {
			select.val(previous).prop('disabled', false);
			musicSubtitleStatus(r.error || T('The model download failed'), 8000);
			return;
		}
		var got = parseInt(r.got, 10) || 0;
		musicSubtitleStatusRaw(T('Downloading') + ' ' + label + (got > 0 ? ' (' + Math.round(got / 1048576) + ' MB)' : '') + '…');
		musicSubtitleModelTimer = setTimeout(function () { musicSubtitleModelPoll(select, value, previous, label); }, 3000);
	}, function () {
		musicSubtitleModelTimer = setTimeout(function () { musicSubtitleModelPoll(select, value, previous, label); }, 5000);
	});
}
$(document).on('change', '.music_subtitle_model', function () {
	var select = $(this);
	var value = this.value || 'base';
	var previous = select.attr('data-current') || 'base';
	var label = musicSubtitleModelLabel(select, value);
	var T = function (s) { return (typeof jawnosT == 'function') ? jawnosT(s) : s; };
	var entry = musicCurrentEntry() || {};
	var post = function (action, done, fail) {
		return musicSubtitlePost(action, entry, { model: value }, done, fail);
	};
	var revert = function (message, hold) {
		select.val(previous).prop('disabled', false);
		if (message) { musicSubtitleStatus(message, hold || 5000); }
	};
	select.prop('disabled', true);
	post('model', function (r) {
		r = r || {};
		if (r.ok === 0 || r.error) {
			revert(r.error || T('That model is not available'), 6000);
			return;
		}
		if (r.installed) {
			select.attr('data-current', value).prop('disabled', false);
			musicSettingSave({ app: 'music', setting: 'subtitles_model', value: value });
			musicSubtitleStatus(T('Model selected'), 4000);
			return;
		}
		var mb = parseInt(r.bytes, 10) > 0 ? Math.round(r.bytes / 1048576) : 0;
		var message = T('The selected model is not installed')
			+ (mb ? ' (' + T('about') + ' ' + mb + ' MB)' : '') + '. ' + T('Download it now?');
		var ask = function (yes, no) {
			if (typeof jawnosConfirm === 'function') {
				jawnosConfirm(message, yes, { title: T('Download model'), on_cancel: no });
			}
			else if (typeof window.confirm === 'function' && window.confirm(message)) { yes(); }
			else if (no) { no(); }
		};
		ask(function () {
			select.prop('disabled', true);
			post('model_install', function (ir) {
				ir = ir || {};
				if (ir.installed) {
					select.attr('data-current', value).prop('disabled', false);
					musicSettingSave({ app: 'music', setting: 'subtitles_model', value: value });
					musicSubtitleStatus(T('Model installed'), 5000);
					return;
				}
				if (ir.ok === 0 || ir.error) {
					revert(ir.error || T('Could not start the download'), 8000);
					return;
				}
				musicSubtitleStatusRaw(T('Downloading') + ' ' + label + '…');
				musicSubtitleModelPoll(select, value, previous, label);
			}, function () {
				revert(T('Could not start the download'), 8000);
			});
		}, function () {
			revert(T('Model not installed'), 5000);
		});
	}, function () {
		revert(T('Could not check the model'), 6000);
	});
});

$(document).on('change', '.music_subtitle_language', function () {
	var value = this.value || 'auto';
	musicSettingSave({ app: 'music', setting: 'subtitles_language', value: value });
});

// A change of reach repaints the button at once and reads this episode's own
// readiness, which the season check may not have asked for yet.
$(document).on('change', '.music_subtitle_scope', function () {
	var entry = musicCurrentEntry() || {};
	musicSubtitleArmedClear();
	delete musicSubtitle.seasonChecked[musicSubtitleSeasonKey(entry)];
	musicSubtitleSeasonCheck(entry);
	musicSubtitleSeasonPaint(entry);
});

// The season button. A season with missing episodes starts at once. A season
// that already has every sidecar says so on the first click and only arms a
// recheck, so a look at the panel cannot start a run by accident. With the
// scope on This episode it reads the episode on screen instead of the season.
$(document).on('click', '.music_learn_subtitles', function (e) {
	e.preventDefault();
	if ($(this).prop('disabled')) { return; }
	var entry = musicCurrentEntry() || {};
	var state = musicSubtitleSeasonState(entry);
	var key = musicSubtitleSeasonKey(entry);
	var scope = musicSubtitleScope();
	var done = (scope === 'episode') ? musicSubtitleEpisodeState(entry).file_ready : state.done;
	if (!done) {
		musicSubtitleArmedClear();
		musicSubtitleDetect(entry, false);
		return;
	}
	if (musicSubtitle.armed.key && musicSubtitle.armed.key === key) {
		musicSubtitleArmedClear();
		musicSubtitleDetect(entry, true);
		return;
	}
	musicSubtitleStatus(scope === 'episode' ? 'This episode already has subtitles' : 'This season already has subtitles', 4000);
	musicSubtitleArm(entry);
});

// Ask the configured model for the show's canonical names. The first press
// learns them; a second press inside the short arm window asks again with
// force, replacing the glossary already written.
$(document).on('click', '.music_learn_subtitles_names', function (e) {
	e.preventDefault();
	var button = $(this);
	if (button.prop('disabled')) { return; }
	var entry = musicCurrentEntry() || {};
	if (!entry.file) { return; }
	var T = function (s) { return (typeof jawnosT == 'function') ? jawnosT(s) : s; };
	var base = button.attr('data-learn-label') || 'Learn names';
	var now = Date.now();
	var force = (musicSubtitle.namesArmedAt && (now - musicSubtitle.namesArmedAt) < 6000) ? 1 : 0;
	musicSubtitle.namesArmedAt = force ? 0 : now;
	if (!force) {
		setTimeout(function () {
			if (musicSubtitle.namesArmedAt === now) { musicSubtitle.namesArmedAt = 0; }
		}, 6000);
	}
	button.prop('disabled', true);
	button.text(force ? T('Relearning names…') : T('Learning names…'));
	musicSubtitleStatus(force ? 'Relearning names…' : 'Learning names…');
	musicSubtitlePost('glossary', entry, { force: force }, function (r) {
		r = r || {};
		button.prop('disabled', false);
		button.text(base);
		if (r.ok === false || r.ok === 0 || r.ok === undefined) {
			musicSubtitleStatus(r.error || 'Could not learn the names', 8000);
			return;
		}
		var message = r.message ? T(r.message) : T('Names learned');
		if (r.path) { message += ' · ' + r.path; }
		musicSubtitleStatusRaw(message);
	}, function () {
		button.prop('disabled', false);
		button.text(base);
		musicSubtitleStatus('Could not learn the names', 8000);
	});
});

// Replace subtitles re-transcribes the run's files even where sidecars exist, so
// a better model or a learned glossary can replace them. It follows the same
// Generate for scope as Generate: the whole season, or the episode on screen. A
// stray click must not cost a season's work: the first press arms it, and a
// second press in the same few seconds starts the forced run.
$(document).on('click', '.music_regenerate_subtitles', function (e) {
	e.preventDefault();
	var button = $(this);
	if (button.prop('disabled')) { return; }
	var entry = musicCurrentEntry() || {};
	if (!entry || entry.type != 'video' || !entry.file) { return; }
	var T = function (s) { return (typeof jawnosT == 'function') ? jawnosT(s) : s; };
	var base = button.attr('data-base-label') || 'Replace subtitles';
	// A deliberate confirmation can be slower than a reflexive one. Fifteen
	// seconds leaves room to read the armed label, while a stray click still
	// cannot start a season's work on its own.
	var arm = 15000;
	var now = Date.now();
	if (musicSubtitle.replaceArmedAt && (now - musicSubtitle.replaceArmedAt) < arm) {
		musicSubtitle.replaceArmedAt = 0;
		button.text(base);
		musicSubtitleDetect(entry, true);
		musicSubtitleStatus('Replacing subtitles…');
		return;
	}
	musicSubtitle.replaceArmedAt = now;
	var armed = button.attr('data-armed-label') || T('Click again to replace');
	button.text(armed);
	musicSubtitleStatus(armed, arm);
	setTimeout(function () {
		if (musicSubtitle.replaceArmedAt === now) {
			musicSubtitle.replaceArmedAt = 0;
			button.text(base);
		}
	}, arm);
});

// Cancel a running intro/credits season scan. The windows already saved stay;
// the run stops and the status line says so.
$(document).on('click', '.music_cancel_intro', function (e) {
	e.preventDefault();
	var entry = musicCurrentEntry() || {};
	if (!entry.file) { return; }
	var key = musicIntroEntryKey(entry);
	$.post('/music/intro', {
		action: 'cancel', file: entry.file,
		unlock: musicPick('#music').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	}, function (r) {
		musicIntroScanStop(key);
		delete musicIntroPending[key];
		musicIntroArmedClear();
		musicIntroProgressHide();
		musicIntroStatus((r && r.cancelled) ? 'Cancelled' : 'Nothing to cancel', 5000);
		delete musicIntroSeasonChecked[key];
		musicIntroSeasonPaint(entry);
		musicIntroSeasonCheck(entry);
	}, 'json').fail(function () { musicIntroStatus('Could not cancel', 6000); });
});

// Cancel a running subtitle generation. An episode scope takes a queued
// episode back off the queue without stopping the season it is waiting behind;
// with no queued request it cancels the run in the folder. Sidecars already
// written stay; Always mode is suppressed for this episode until the track, the
// mode or Generate starts it again.
$(document).on('click', '.music_cancel_subtitles', function (e) {
	e.preventDefault();
	var entry = musicCurrentEntry() || {};
	if (!entry.file) { return; }
	var key = musicSubtitleSeasonKey(entry);
	musicSubtitle.cancelled[key] = 1;
	$.post('/music/subtitle', {
		action: 'cancel', file: entry.file, scope: musicSubtitleScope(),
		unlock: musicPick('#music').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	}, function (r) {
		musicSubtitleScanStop(key);
		musicSubtitleStopPoll();
		delete musicSubtitle.pending[key];
		delete musicSubtitle.scan[key];
		delete musicSubtitle.deferred[key];
		musicSubtitleProgressHide();
		musicSubtitleStatus((r && r.cancelled) ? 'Cancelled'
			: ((r && r.dropped) ? 'Removed from the queue' : 'Nothing to cancel'), 5000);
		delete musicSubtitle.seasonChecked[key];
		musicSubtitleSeasonPaint(entry);
		musicSubtitleSeasonCheck(entry);
	}, 'json').fail(function () { musicSubtitleStatus('Could not cancel', 6000); });
});


// Whether anything is really playing, whichever path owns it: the browser
// element, the engine's overlay (video primary), or the audio stream the
// engine drives. The appointment follows this, not the element that happens
// to be parked while the engine plays.
function musicPlaybackAlive() {
	if (typeof music_video_mse != 'undefined' && music_video_mse.active && music_video_mse.overlay) {
		if (music_video_mse.primary) {
			return !!music_video_want_play && !music_video_mse.overlay.paused && !music_video_mse.overlay.ended;
		}
		var original = music_video_mse.original;
		if (original && !original.paused && !original.ended) { return true; }
	}
	if (typeof musicStream != 'undefined' && musicStream.active && !musicStream.paused) { return true; }
	return !!(tree && tree.sound && !tree.sound.paused && !tree.sound.ended);
}

// Keep one play row in step with what is really happening: a play the engine
// began without the browser element firing (video or audio engine) opens the
// row, a hand-over to another file closes the old one first, and an engine
// that reached its end closes it. A pause stops the row in its own handler;
// this only (re)opens one while playback is actually alive.
function musicSessionReconcile(active) {
	if (!tree || !active) { return; }
	var entry = (typeof musicCurrentEntry == 'function' ? musicCurrentEntry() : null)
		|| (tree.songs && tree.songs[0]) || {};
	var file = entry.file || entry.filename || '';
	var ended = false;
	if (typeof music_video_mse != 'undefined' && music_video_mse.active && music_video_mse.primary && music_video_mse.overlay) {
		ended = !!music_video_mse.overlay.ended;
	}
	else if (tree.sound) { ended = !!tree.sound.ended; }
	if (ended && tree._play_session) { musicPlaySessionStop(); return; }
	if (!file || !musicPlaybackAlive()) { return; }
	if (!tree._play_session) { musicAppointmentWriter('start'); return; }
	if (tree._play_session.file && tree._play_session.file != file) {
		musicPlaySessionStop();
		musicAppointmentWriter('start');
	}
}

// The same close as musicPlaySessionStop, sent with a beacon: closing the
// window (or unloading the page) ends the viewing, and an ordinary request can
// be cut off by the very unload that should carry it.
function musicPlaySessionBeacon() {
	if (!tree || !tree._play_session) { return; }
	var session = tree._play_session;
	tree._play_session = null;
	var fields = {
		app: session.name,
		type: 'stop',
		account: 'gallery',
		source: 'music',
		file: session.file || '',
		uuid: session.uuid || '',
		pos_s: isFinite(session.pos) ? session.pos : 0,
		watched_s: isFinite(session.watched) ? session.watched : 0,
		dur_s: isFinite(session.dur) ? session.dur : '',
		media_key: session.media_key || '',
		timestamp: Date.now()
	};
	if (navigator.sendBeacon) {
		try {
			var body = new URLSearchParams();
			$.each(fields, function (k, v) { body.append(k, v); });
			if (navigator.sendBeacon('/manager/reset', body)) { return; }
		} catch (e) {}
	}
	$.post('/manager/reset', fields).fail(function () {});
}

// How much of a file must actually be watched before it counts as a play:
// ten seconds or ten percent of its length, whichever is lower. This is
// watched time, never the file position a resume or seek landed on. The
// server judges the same floor again from the readings this post carries, so
// the client's word is a hint and the row is the record.
function musicPlayNeedSeconds(dur) {
	var need = (isFinite(dur) && dur > 0) ? dur * 0.10 : 10;
	if (need > 10) { need = 10; }
	return need;
}

// A play that passed the floor says so while it is still running, so the
// appointment counts from that moment instead of waiting for a stop. Once per
// session: a seek back and forth must not post twice.
function musicPlaySessionFlagged() {
	if (!tree || !tree._play_session) { return; }
	var session = tree._play_session;
	if (session.played) { return; }
	if (!(isFinite(session.watched) && isFinite(session.dur) && session.dur > 0)) { return; }
	if (session.watched < musicPlayNeedSeconds(session.dur)) { return; }
	session.played = 1;
	$.ajax({
		url: '/manager/reset',
		type: 'POST',
		data: {
			app: session.name,
			type: 'played',
			account: 'gallery',
			source: 'music',
			file: session.file || '',
			uuid: session.uuid || '',
			pos_s: session.pos,
			watched_s: isFinite(session.watched) ? session.watched : 0,
			dur_s: session.dur,
			timestamp: Date.now()
		}
	});
}

// Close the open play, unless the caller names the file that is still playing:
// the element fires play again on a resume, and the engine's parked <video>
// does so on every re-anchor. Those are the same viewing and must not end it.
function musicPlaySessionStop(keep_file, keep_key) {
	if (!tree || !tree._play_session) { return; }
	var session = tree._play_session;
	if (keep_file && session.file && session.file == keep_file) { return; }
	if (keep_key && session.media_key && session.media_key == keep_key) { return; }
	// A pause stops this segment and the next play starts a new one (the
	// server merges a resume inside its window back onto this row), so the
	// watched total carries over for the same file: the floor judges the
	// viewing, not its last segment alone.
	tree._play_carry = { file: session.file || '', media_key: session.media_key || '',
		watched: isFinite(session.watched) ? session.watched : 0, played: session.played || 0 };
	// Clear before the post so a second caller (nextTrack then playing_now,
	// onended then a gapless hand-over) cannot stop the same session twice.
	tree._play_session = null;
	$.ajax({
		url: '/manager/reset',
		type: 'POST',
		data: {
			app: session.name,
			type: 'stop',
			account: 'gallery',
			source: 'music',
			file: session.file,
			uuid: session.uuid || '',
			pos_s: session.pos,
			watched_s: isFinite(session.watched) ? session.watched : 0,
			dur_s: session.dur,
			media_key: session.media_key || '',
			timestamp: Date.now()
		}
	});
}

function musicAppointmentWriter(type,mute) {
	// the appointment names the queue's track, mounted or not
	var entry = musicCurrentEntry() || {};
	// The engine-primary path parks #video, whose duration is NaN. A length
	// that is not a number must not be written: the house reads "NaN" as a
	// one-millisecond schedule, which closes the appointment as it opens.
	// Ask the engine for the real length, and send none when neither knows it.
	var duration = tree.sound.duration;
	if (!(typeof duration == 'number' && isFinite(duration))) {
		duration = (typeof musicVideoDuration == 'function') ? musicVideoDuration() : NaN;
	}
	var duration_known = isFinite(duration);
	var song = entry.display_track || entry.song || '';
	// the appointment's words are the same cleaned name the title carries
	var words = musicTitleMaker();
	var filename = entry.file || entry.filename || '';
	var timestamp = Date.now();
	var musicData = { 
		app: musicTitleMaker(),
		timestamp: timestamp,
		type: type, 
		account: 'gallery',
		source: 'music',
		unit: duration_known ? duration + 's' : '',
		file: filename,
		media_key: entry.file_uuid || '',
		notes: musicTitleMaker(),
		mute: mute,
		words: words,
		duration: duration_known ? '-' + duration + 's' : '',
		source: 'music',
		currentTime: tree.sound.currentTime,
		total_time: duration_known ? duration : '',
		title: musicTitleMaker('object'),
		interface: musicPick('#interface').html(),

	};
	// No entry, no appointment: a start with no file filed an empty-app row
	// and overwrote the open session, orphaning the track that was playing
	// (its stop then named the empty row, so the old show stayed open).
	if (!filename) { return musicData; }
	// A start for the file that is already open (a pause resumed, or the
	// engine re-anchoring its element) continues the same play: posting a
	// second start is what wrote an appointment per glitch. A placeholder the
	// server never named has no row behind it - a version bump restarted the
	// web UI mid-write - so only a named session counts as open.
	var same_open = type == 'start' && tree._play_session && tree._play_session.uuid
		&& tree._play_session.file && tree._play_session.file == filename;
	if (!same_open && song != undefined && type != 'data_entry') {
		// The session exists from the press, not from the reply: a skip
		// before the start lands must still stop this play, and the tick
		// may already have moved pos. The reply only fills in the uuid.
		if (type == 'start') {
			// A post written again for the same file keeps the position the tick
			// already raised and the retry it has already spent, so a lost reply
			// neither resets the play nor starts the retries over.
			var carried = (tree._play_session && tree._play_session.file == filename) ? tree._play_session : {};
			if (!carried.watched && tree._play_carry && tree._play_carry.file == filename) { carried = tree._play_carry; }
			tree._play_session = {
				uuid: null,
				file: filename,
				name: musicData.app,
				dur: duration,
				pos: carried.pos || 0,
				watched: carried.watched || 0,
				played: carried.played || 0,
				last_pos: carried.last_pos,
				last_wall: carried.last_wall,
				retry_at: carried.retry_at || 0,
				retried: carried.retried || 0,
				media_key: entry.file_uuid || ''
			};
		}
		$.ajax({
			url: '/manager/reset',
			type: 'POST',
			data: musicData,
			success:function(response) {
				if (type == 'start' && tree._play_session && tree._play_session.file == filename && response && response.uuid) {
					tree._play_session.uuid = response.uuid;
				}
				continent_record(musicTitleMaker(),timestamp);
			},
			error:function() {
				// The request never landed. Let the tick write the play again
				// instead of believing a row exists behind the placeholder.
				if (type == 'start' && tree._play_session && tree._play_session.file == filename && !tree._play_session.uuid) {
					tree._play_session.retry_at = 0;
				}
			}
		});
	}
	return musicData;
}

$(document).on('click', '.music_file_fetch_home', function () {
	var b = $(this);
	$.ajax({
		url: '/manager/folders/archive/fetch',
		type: 'POST',
		data: { path: b.attr('file'), remote_uuid: b.attr('remote_uuid') },
		success: function (response) {
			// dimmed once it is on the queue; the folders app's panel shows it
			if (response && response.status == 'ok') { b.css({ 'opacity': 0.4 }); }
		}
	});
});

// True when this row's picture belongs to the engine but no run is up. A
// socket close while paused releases the overlay; the parked #video has no
// source, so a play must start the engine again instead of playing nothing.
function musicVideoEngineResumeNeeded() {
	if (typeof music_video_mse == 'undefined' || !tree || !tree.songs
		|| !tree.songs[0] || tree.songs[0].type != 'video') { return false; }
	if (music_video_mse.active) { return false; }
	var mode = music_video.local_engine || 'compat';
	if (mode == 'browser') { return false; }
	if (musicEngineOnlyFile(tree.songs[0].file)) { return true; }
	if (mode == 'engine') { return true; }
	return (typeof musicVideoPedalActive == 'function') && musicVideoPedalActive();
}

function musicPlayToggleLocal() {
	if (!tree || !tree.sound) { return; }
	var active = musicWindowIsActive(musicWindowCurrent);
	// In the engine-primary path #video is parked with no source on purpose; an
	// empty src is not a reason to reload the track into it.
	var engine_primary = !!(tree.songs && tree.songs[0] && tree.songs[0].type == 'video'
		&& musicEngineOnlyFile(tree.songs[0].file)
		&& (music_video.local_engine || 'compat') != 'browser');
	if (tree.sound.src == '' && !engine_primary) {
		if (tree.songs && tree.songs[0]) { mediaMaker({ file: tree.songs[0].file }); }
		return;
	}
	// In primary the parked #video is always paused; the person's play state is
	// the overlay's.
	var el = musicVideoClockEl() || tree.sound;
	if (el.paused) {
		// The second the person left, read before a play changes the clock. A
		// released primary run has its clock parked at zero and a blank #video;
		// the pause or reconnect recorded its second in start_at. The browser
		// path's own element still answers for itself.
		var pause_clock = musicVideoClockEl() || tree.sound;
		// A native primary run has no live element clock: its master second is
		// the second the person left and the one a rebuild must resume at.
		var native_clock = (typeof musicNativeVideoClock == 'function') ? musicNativeVideoClock() : null;
		var at = native_clock
			? native_clock.time
			: ((pause_clock && isFinite(pause_clock.currentTime) && pause_clock.currentTime > 0)
				? pause_clock.currentTime
				: ((tree.sound.start_at > 0) ? tree.sound.start_at : 0));
		tree.sound.state = 1;
		if (active) { music_video_want_play = 1; }
		if (typeof music_video_mse != 'undefined' && music_video_mse) { music_video_mse.auto_paused = false; }
		// A real play cancels a user-pause mark still inside its window, so a
		// pause-then-play before a sleep cannot make the sleep's own pause look
		// like the person stopping.
		if (typeof musicVideoUserPauseClear == 'function') { musicVideoUserPauseClear(); }
		// A paused engine picture must ask its route whether the run is still
		// there before it resumes. A suspended machine or a recycled worker
		// leaves an element that looks playable but has no engine behind it;
		// the check rebuilds at `at` when the answer is no (or never comes).
		var engine_resume = !!(active && musicVideoEngineResumeNeeded());
		var engine_checked = !!(active && typeof musicVideoMsePlayCheck == 'function'
			&& musicVideoMsePlayCheck(at));
		if (!engine_checked && !engine_resume) {
			// At crossfade 0 the current track is buffer-led: a resume starts the
			// element as a silent clock and the decoded buffer together, so it never
			// sounds from the element before the buffer. A failed or absent buffer
			// falls back to the ordinary element play.
			var zero_started = false;
			if (active && !(music_crossfade > 0) && tree.songs && tree.songs[0] && tree.songs[0].type == 'audio') {
				try { zero_started = musicZeroStartCurrent(el.currentTime, false); } catch (e) { zero_started = false; }
			}
			if (!zero_started) {
				musicVolumeApply();
				musicPlay();
			}
		}
		if (engine_resume) {
			if (at > 0) { tree.sound.start_at = at; }
			musicVideoMseStart();
			musicVideoMseMaybeStart();
		}
		musicPick('#play_logo').attr('src', jawnosPauseIcon());
		if (active) {
			remoteTrackToggle({
				file: (tree.songs[0] ? tree.songs[0].file : ''),
				toggle: 'on',
				seek: (at > 0 ? at : pause_clock.currentTime)
			});
		}
	}
	else {
		// A real person's pause is marked before the element pauses, so the
		// overlay's own pause handler does not mistake it for a sleep or an
		// external pause and keep the play intent for the wake to resume.
		if (typeof musicVideoUserPauseMark == 'function') { musicVideoUserPauseMark(); }
		try { el.pause(); } catch (e) {}
		tree.sound.state = 0;
		if (active) { music_video_want_play = 0; }
		if (typeof music_video_mse != 'undefined' && music_video_mse) { music_video_mse.auto_paused = false; }
		// A native primary overlay is parked and already paused, so el.pause()
		// raises no pause event. Send the route's pause and hide the native
		// window here instead of waiting for a handler that cannot fire.
		if (typeof musicVideoMseTransport == 'function' && typeof musicVideoPrimary == 'function'
			&& musicVideoPrimary() && music_video_mse.native) {
			musicVideoMseTransport('pause', true);
			// No pause event fires on this path either, so the appointment
			// stops here; the next play starts it again.
			if (active) { musicPlaySessionStop(); }
			if (active) { playerCachePauseSave(); }
		}
		// A play's liveness ask must not resume a picture the person has
		// already paused again.
		if (typeof musicVideoMseStateCancel == 'function') { musicVideoMseStateCancel(); }
		musicPick('#play_logo').attr('src', jawnosPlayIcon());
		if (active) {
			remoteTrackToggle({
				file: (tree.songs[0] ? tree.songs[0].file : ''),
				toggle: 'off',
				seek: (musicVideoClockEl() || tree.sound).currentTime
			});
		}
	}
	playerCacheSaver(undefined, true);
	var html = musicPick('#music').parent().html();
	musicContentCache(html);
}

$(document).on('click', '#play', function() {
	if (musicRemoteTarget()) {
		var action = (music_remote_state.playing === null) ? 'toggle' : (music_remote_state.playing ? 'pause' : 'play');
		musicRemoteSend(action);
		return;
	}
	musicPlayToggleLocal();
});

$(document).on('click', '#prev', function() {
	if (musicRemoteTarget()) { musicRemoteSend('prev'); return; }
	prevTrack();
});

function prevTrack() {
	musicPlaySessionStop();
	// a manual Previous leaves any crossfade-0 buffer chain to the ordinary load
	if (typeof musicZero != 'undefined') { musicZeroStop(); }
	musicGaplessRetireStop();
	if (tree.past_songs.length > 0) {
		tree.songs.unshift(tree.past_songs.pop());
	}
	mediaMaker()
}

function nextTrack() {
	musicPlaySessionStop();
	// The zero splice calls nextTrack itself to hand the queue over; only a
	// person's Next stops the buffer first. `musicZero.promoting` tells it apart.
	if (typeof musicZero != 'undefined' && !musicZero.promoting) { musicZeroStop(); }
	musicGaplessRetireStop();
	var head = tree.songs[0] || null;
	if (tree.songs.length > 0) {
		tree.past_songs.push(tree.songs.shift());
	}
	// Repeat also refills after the last row is shifted: the buffer splice and a
	// person's Next call here while that row is still at the head, unlike onended
	// which has already moved it off before deciding to wrap.
	if (tree.songs.length == 0 && musicPick('.music_repeat').attr('enabled') == 'on') {
		for (var n = 0; n < tree.all_songs.length; n++ ) {
			tree.songs.push(tree.all_songs[n]);
		}
		tree.past_songs = [];
	}
	if (tree.songs.length == 0) {
		tree.sound.pause();
		musicPick('.playing').removeClass('playing');
		musicKeepalive(musicWindowAnyPlaying());
		musicGapless.crossWant = 0;
		musicGaplessDispose();
		return;
	}
	if (!musicGaplessTake(head)) { musicGaplessDispose(); mediaMaker(); }
}

$(document).on('click', '#next', function() {
	if (musicRemoteTarget()) { musicRemoteSend('next'); return; }
	nextTrack();
});

$(document).on('click', '.track_item', function(e) {
	var item = $(this);
	if (musicRemoteTarget() && !$(e.target).hasClass('music_information_toggle')) {
		musicRemotePlayItem(item);
		return;
	}
	if ($(e.target).hasClass('music_information_toggle')) {
		musicInformation(musicKey(item));
	}
	else if ($(e.target).closest('.chapter_thumb').length) {
		var ch = $(e.target).closest('.chapter_thumb');
		thisTrack(item);
		mediaMaker({ time: ch.attr('start_time') });
	}
	else {
		thisTrack(item);
		mediaMaker();
	}
});

// Clicking a track sets the queue from that track, exactly as before. The key
// is the manifest key now, so a row that is not mounted (a restored track) can
// still be picked
function thisTrack(item) {
	var key = '';
	if (item && item.jquery) { key = item.length ? musicKey(item[0]) : ''; }
	else if (typeof item == 'string') { key = item; }
	else if (item && typeof item == 'object') { key = musicSongKey(item); }
	if (!key) { return; }
	if (key != tree.current_track) { musicPlaySessionStop(); }
	treeMaker();
	for (var n = 0; n < tree.all_songs.length; n++) {
		if (tree.all_songs[n] && (musicSongKey(tree.all_songs[n]) === key
			|| tree.all_songs[n].file === key || tree.all_songs[n].filename === key)) {
			tree.past_songs = tree.all_songs.slice(0, n);
			tree.songs = tree.all_songs.slice(n);
			tree.current_track = key;
			return;
		}
	}
	// nothing in the queue matches: leave it as it was rather than emptying it
	// (a restored track the current search no longer shows)
}

// Mark the playing row, if it happens to be mounted. The state belongs to the
// queue (tree.current_track); a scroll may mount the row later, and
// musicApplyRowState marks it then.
function musicApplyPlaying(key) {
	musicPick('.music_file').removeClass('playing holla');
	if (!key) { return; }
	musicPick('.music_file').each(function () {
		if (musicKey(this) === key) { $(this).addClass('playing holla'); }
	});
}

// The details panel is fetched the first time Details is pressed and cached by
// key. Five thousand inlined panels were most of the page's weight; one panel
// is now one small request, drawn from the same server partial as before.
var musicDetailCache = {};
var musicDetailOpen = {};
var musicDetailPending = {};

function musicDetailsShow(card, key) {
	var html = musicDetailCache[key];
	if (!html) { return false; }
	var node = $(html);
	var pending = card.find('.music_detail_pending');
	var td = card.find('.track_description').first();
	if (pending.length) { pending.replaceWith(node); }
	else if (td.length) { td.replaceWith(node); }
	else { card.append(node); }
	node.show();
	card.addClass('music_window_open');
	return true;
}

function musicDetailsHide(card) {
	card.find('.track_description').hide();
	card.removeClass('music_window_open');
}

function musicDetailsFetch(key, card) {
	if (musicDetailPending[key]) { return; }
	var entry = musicEntryByKey(key);
	if (!entry) { card.find('.music_detail_pending').remove(); return; }
	musicDetailPending[key] = 1;
	var detail_win = musicWindowCurrent;
	$.ajax({
		url: '/music/details',
		type: 'POST',
		dataType: 'json',
		data: {
			row: JSON.stringify(entry),
			unlock: musicPick('#music').attr('unlock') || '',
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
			browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
		},
		success: function (r) {
			if (detail_win) { musicWindowBind(detail_win); }
			delete musicDetailPending[key];
			if (!r || typeof r.html != 'string' || !r.html.length) {
				// the queue cannot draw this panel (the track is no longer visible);
				// stop the row from asking again on every remount
				musicDetailOpen[key] = false;
				return;
			}
			musicDetailCache[key] = r.html;
			if (r.row) { musicMergeEntry(r.row); }
			var fresh = musicCardByKey(key);
			if (!fresh.length || !musicDetailOpen[key]) { return; }
			var pending = fresh.find('.music_detail_pending');
			var node = $(r.html);
			if (pending.length) { pending.replaceWith(node); }
			else if (!fresh.find('.track_description').length) { fresh.append(node); }
			node.show();
			fresh.addClass('music_window_open');
			musicWindowMeasure();
			musicWindowApply();
		},
		error: function () { if (detail_win) { musicWindowBind(detail_win); } delete musicDetailPending[key]; },
		complete: function () {
			if (detail_win) { musicWindowBind(detail_win); }
			delete musicDetailPending[key];
			var fresh = musicCardByKey(key);
			if (fresh.length && !musicDetailCache[key]) { fresh.find('.music_detail_pending').remove(); }
		}
	});
}

function musicInformation(key) {
	var card = musicCardByKey(key);
	if (!card.length) { return; }
	var td = card.find('.track_description').first();
	if (td.length) {
		if (td.is(':visible')) { musicDetailOpen[key] = false; musicDetailsHide(card); }
		else {
			musicDetailOpen[key] = true;
			card.addClass('music_window_open');
			// a panel fetched while the row was closed is in the cache; a panel
			// still waiting for its reply is shown and the request is kept going
			if (!musicDetailsShow(card, key)) {
				td.show();
				if (!musicDetailPending[key]) { musicDetailsFetch(key, card); }
			}
		}
		musicWindowMeasure();
		musicWindowApply();
		return;
	}
	musicDetailOpen[key] = true;
	card.addClass('music_window_open');
	if (musicDetailsShow(card, key)) { musicWindowMeasure(); musicWindowApply(); return; }
	var waiting = (typeof jawnosT == 'function') ? jawnosT('Loading details…') : 'Loading details…';
	card.append($('<div class="track_description music_detail_pending"></div>').text(waiting));
	musicDetailsFetch(key, card);
}

// Put the player's state back on whatever rows the window just mounted: the
// playing mark, and any details panel the person had opened for that track.
function musicApplyRowState() {
	var key = (typeof tree == 'object' && tree) ? (tree.current_track || '') : '';
	musicPick('#music_window .music_file').each(function () {
		var el = $(this), k = musicKey(this);
		if (key && k === key) { el.addClass('playing holla'); }
		else { el.removeClass('playing holla'); }
		if (k && musicDetailOpen[k]) {
			if (!musicDetailsShow(el, k)) {
				if (!el.find('.music_detail_pending').length) {
					el.append($('<div class="track_description music_detail_pending"></div>').text((typeof jawnosT == 'function') ? jawnosT('Loading details…') : 'Loading details…'));
				}
				musicDetailsFetch(k, el);
			}
		}
	});
}

function musicWindowResizes() {
	var band = musicShelfBand();
	var resizes = {
		music_albums: { bottom: musicPick('#music_albums').css('top'), height: band, auto: musicShelfAuto ? 1 : 0, scrollTop: musicPick('#music_albums').scrollTop() },
		music_artists: { bottom: musicPick('#music_artists').css('top'), height: band, auto: musicShelfAuto ? 1 : 0, scrollTop: musicPick('#music_artists').scrollTop() },
		music_files: { top: musicPick('#music_files').css('top'), height: musicPick('#music_files').height() },
	};
	return resizes;
}

$(document).on('click change', '#progress_bar', function(e) {
  var el = musicVideoClockEl() || tree.sound;
  var total_width = musicPick('#progress_bar').width();
  var current_location = e.offsetX;
  // A live MSE stream's own duration is Infinity, so the seek needs the probe's
  // duration through musicVideoDuration, not el.duration.
  var dur = (typeof musicVideoDuration == 'function' && musicVideoDuration())
    || (el && isFinite(el.duration) ? el.duration : 0);
  var seek_to = (current_location / total_width) * dur;
  // a touch that reports no offset (or a track whose duration is not known yet)
  // used to set currentTime to NaN, which aborts the whole handler
  if (!total_width || !isFinite(seek_to) || !tree.songs[0] || !el) { return; }
  el.currentTime = seek_to + ((typeof musicVideoProgramStart == 'function') ? musicVideoProgramStart() : 0);
  // The engine owns the clock in primary; hand it the intended second directly,
  // since writing an unbuffered target clamps el.currentTime and reading it back
  // would seek to the old buffered position.
  if (typeof musicVideoPrimary == 'function' && musicVideoPrimary() && typeof musicVideoMseSeek == 'function') {
    musicVideoMseSeek(seek_to);
  }
	remoteTrackToggle({
		file: tree.songs[0].file,
		toggle: 'seek',
		seek: seek_to
	});
 });

var master_volume = 1;
// Volume normalisation: off, slight, mild or aggressive. The setting is saved
// as the music app's `normalize` setting; the choice builds the shared Web Audio
// graph in musicAudioGraph().
var music_normalize = '';

// The bar and the machine's own mixer. When the system exposes a music/Master
// channel the slider is that channel, and the element stays at full gain so the
// two do not attenuate one another. When no mixer can be read the slider is the
// player's own level, as it was before.
var musicSystemWired = false;
var musicSystemStream = '';
var musicSystemMax = 100;
var musicSystemLevel = 1;
var musicSystemTouchedAt = 0;
var musicSystemSendTimer = null;
var musicSystemInterval = null;

function musicVolumeClamp(level) {
	level = parseFloat(level);
	if (isNaN(level)) { return 0; }
	return Math.max(0, Math.min(1, level));
}
// What the wheel, a finger drag and the slider all read as the current level.
function musicVolumeLevel() {
	return musicSystemWired ? musicSystemLevel : master_volume;
}
// What a wheel nudge starts from: the bar's level, which is the controlled
// machine's while the window shows its face.
function musicVolumeBase() {
	if (musicRemoteTarget() && music_remote_state.volume != null) { return musicVolumeClamp(music_remote_state.volume); }
	return musicVolumeLevel();
}
// Where a finger on the player starts: the same bar, and a muted one starts at
// zero so a drag upward comes in quietly instead of jumping to the old level.
function musicBarLevel() {
	var remote = musicRemoteTarget();
	if (remote ? !!music_remote_state.muted : music_muted) { return 0; }
	return musicVolumeBase();
}
function musicSystemVolumePaint(level, user) {
	musicSystemLevel = musicVolumeClamp(level);
	// the mixer read is still this machine's; while the window shows a peer the
	// bar carries that peer's level, and its own poll paints it
	if (!musicRemoteTarget()) { musicPick('#music_volume').val(musicSystemLevel); }
	if (user && musicSystemLevel > 0) { music_muted = false; }
	updateMusicMuteIcon();
	musicVolumeApply();
}
function musicSystemVolumeSend(level) {
	if (!musicSystemWired || !musicSystemStream) { return; }
	clearTimeout(musicSystemSendTimer);
	// dragging the slider sends a stream of input events; the last one wins
	musicSystemSendTimer = setTimeout(function() {
		var raw = Math.round(musicVolumeClamp(level) * musicSystemMax);
		$.ajax({
			url: '/manager/volume_control',
			type: 'GET',
			dataType: 'json',
			data: { stream: musicSystemStream, volume: raw, max: musicSystemMax, device: 'local' },
			error: function() { /* a machine without a mixer keeps its own level */ }
		});
	}, 140);
}
// A person (or the remote media control) moved the bar. In a window that is
// showing a peer's Music app the bar is that peer's, so the level crosses and
// this machine's player is left alone; musicVolumeSetLocal() is the one that
// acts here, and the phone remote and a peer's console instruction use it too.
function musicVolumeSet(level) {
	level = musicVolumeClamp(level);
	if (musicRemoteTarget()) { musicRemoteLevelSend(level); return; }
	musicVolumeSetLocal(level);
}
function musicVolumeSetLocal(level) {
	level = musicVolumeClamp(level);
	musicSystemTouchedAt = Date.now();
	if (musicSystemWired) {
		musicSystemVolumePaint(level, true);
		musicSystemVolumeSend(level);
		return;
	}
	master_volume = level;
	if (master_volume > 0) { music_muted = false; }
	musicPick('#music_volume').val(master_volume);
	musicVolumeApply();
	updateMusicMuteIcon();
}
// Mute is a switch of its own, not a level of zero: the level is kept for the
// next play.
function musicMuteSet(on) {
	music_muted = !!on;
	musicVolumeApply();
	updateMusicMuteIcon();
}
// Read the machine's own mixer. The music channel is preferred (Android's
// music stream); a desk's Master is the fallback. Returns the request so the
// first read can be waited on before a saved player level is restored.
function musicSystemVolumePoll(adopt) {
	if (document.hidden) { return null; }
	if (!(typeof musicScopedEl == 'function' ? musicScopedEl('music_volume') : document.getElementById('music_volume'))) { return null; }
	// do not undo a level the person has just set while its write is in flight
	if (!adopt && Date.now() - musicSystemTouchedAt < 2000) { return null; }
	return $.ajax({
		url: '/manager/volume_control',
		type: 'GET',
		dataType: 'json',
		success: function(response) {
			var volumes = (response && response.volumes) || [];
			var pick = null, master = null;
			$.each(volumes, function(i, v) {
				var stream = String(v.stream || '').toLowerCase();
				if (stream == 'music') { pick = v; }
				else if (stream == 'master') { master = v; }
			});
			if (!pick) { pick = master; }
			var max = pick ? parseFloat(pick.max_volume) : 0;
			var raw = pick ? parseFloat(pick.volume) : NaN;
			if (!pick || !max || isNaN(raw)) {
				musicSystemWired = false;
				musicSystemStream = '';
				return;
			}
			var was_wired = musicSystemWired;
			musicSystemWired = true;
			musicSystemStream = pick.stream;
			musicSystemMax = max;
			var level = raw / max;
			// Only touch the player when the level actually moved: an OS mixer read
			// every few seconds must not repaint the bar, the icon and the media
			// element for a level that has not changed.
			if (!adopt && was_wired && Math.abs(level - musicSystemLevel) < 0.001) { return; }
			// the element is only a pass-through while the mixer is the level
			if (adopt || !was_wired) { master_volume = 1; }
			musicSystemVolumePaint(level, false);
		},
		error: function() { /* leave the player level in place */ }
	});
}
function musicSystemVolumeWatch() {
	clearInterval(musicSystemInterval);
	musicSystemInterval = setInterval(function() {
		// no point reading a hidden or background window's mixer; the next open
		// reads it again. On the desk, a window that is not at the front is being
		// read behind whatever the person is using, so leave it alone too.
		if (document.hidden || !musicPick('#music_volume').is(':visible')) { return; }
		if (typeof windowPhoneChecker == 'function' && !windowPhoneChecker()
			&& typeof windowIsFront == 'function' && !windowIsFront(musicPick('#music').closest('.wind'))) { return; }
		musicSystemVolumePoll(false);
	}, 5000);
}
// The volume slider sets the level to play back at; mute silences without losing
// it. Both go through musicVolumeApply() so the element and the icon agree.
$(document).on('input', '#music_volume', function() {
	musicVolumeSet(this.value);
});
// A wheel or a two-finger trackpad scroll over either bar moves it: up/forward
// for volume and the seek, down/back the other way. A wheel notch is about
// 100px; a trackpad sends a stream of smaller deltas, so the same arithmetic
// gives a fine nudge there and a whole step on a mouse wheel. The seek bar also
// takes a sideways two-finger swipe, which reads as forward and back.
function musicWheelAmount(e, sideways) {
	var ev = e.originalEvent || e;
	var dx = ev.deltaX || 0;
	var dy = ev.deltaY || 0;
	var amount;
	if (sideways && Math.abs(dx) > Math.abs(dy)) {
		amount = dx;
	}
	else if (ev.deltaY != undefined) {
		amount = -dy;
	}
	else if (ev.wheelDelta != undefined) {
		amount = ev.wheelDelta;
	}
	else { return 0; }
	if (ev.deltaMode == 1) { amount = amount * 16; }
	else if (ev.deltaMode == 2) { amount = amount * 400; }
	return amount / 100;
}
// A trackpad sends a stream of small pixel deltas, while a wheel sends one
// notch (about 100 px). The same per-pixel arithmetic made a two-finger flick
// race through the track (or the volume); fine mode is a fraction of a notch
// per event.
function musicWheelFine(e) {
	var ev = e.originalEvent || e;
	return ev.deltaMode == 0 && Math.abs(ev.deltaY || 0) < 60 && Math.abs(ev.deltaX || 0) < 60;
}
var musicSeekTarget = null;
var musicSeekRaf = 0;
function musicSeekBy(seconds) {
	var pick = function (sel) { return (typeof musicPick == 'function') ? musicPick(sel) : $(sel); };
	var el = musicVideoClockEl() || (tree && tree.sound);
	// A live MSE stream's own duration is Infinity; musicVideoDuration gives the
	// probe's length for the engine-primary path.
	var dur = (typeof musicVideoDuration == 'function' && musicVideoDuration())
		|| (el && isFinite(el.duration) ? el.duration : 0);
	if (!el || !dur) { return; }
	// The engine's MSE clock is the absolute stream second; a scrub works in
	// film time, so take the handoff offset off before and add it back after.
	var program = (typeof musicVideoProgramStart == 'function') ? musicVideoProgramStart() : 0;
	// a trackpad sends a stream of small deltas: accumulate them and seek once a
	// frame, or a long scroll decodes a frame per event and the picture stutters
	var native_clock = (typeof musicNativeVideoClock == 'function') ? musicNativeVideoClock() : null;
	var base_at = native_clock ? native_clock.time : (el.currentTime || 0);
	var base = (musicSeekTarget == null) ? (base_at - program) : musicSeekTarget;
	musicSeekTarget = Math.max(0, Math.min(dur, base + seconds));
	var to = musicSeekTarget;
	// move the visible bar at once; the playing interval tells a remote output
	// about the jump in its usual drift check
	var m = pick('#video').attr('miss');
	if (m) { $('#' + m + '_position').val(to / dur * 100); }
	pick('#elapsed_progress').text(numeral(to).format('00:00:00'));
	if (musicSeekRaf) { return; }
	var seek_win = (typeof musicWindowCurrent != 'undefined') ? musicWindowCurrent : '';
	musicSeekRaf = requestAnimationFrame(function() {
		if (seek_win && typeof musicWindowBind == 'function') { musicWindowBind(seek_win); }
		musicSeekRaf = 0;
		if (typeof musicWindowStore == 'function') { musicWindowStore('seekRaf', 0); }
		var target = musicSeekTarget;
		musicSeekTarget = null;
		if (target == null) { return; }
		el.currentTime = target + program;
		// A live MSE overlay clamps an unbuffered currentTime; hand the engine
		// the intended film second directly, as the seek bar does.
		if (typeof musicVideoPrimary == 'function' && musicVideoPrimary() && typeof musicVideoMseSeek == 'function') {
			musicVideoMseSeek(target);
		}
	});
	if (typeof musicWindowStore == 'function') { musicWindowStore('seekRaf', musicSeekRaf); }
}
$(document).on('wheel', '#music_volume', function(e) {
	var amount = musicWheelAmount(e, false);
	if (!amount) { return; }
	e.preventDefault();
	e.stopPropagation();
	var scale = musicWheelFine(e) ? 0.35 : 1;
	// a nudge starts from the bar's own level, which is a peer's while the
	// window shows that peer
	var base = musicVolumeBase();
	musicVolumeSet(base + amount * 0.04 * scale);
});
$(document).on('wheel', '.music_seek', function(e) {
	var amount = musicWheelAmount(e, true);
	var el = musicVideoClockEl() || (tree && tree.sound);
	// The engine overlay's own duration is Infinity (a live MSE stream), so the
	// probe's length is what makes a film scrollable. Reading el.duration here
	// refused every wheel scrub over an engine-primary picture.
	var dur = (typeof musicVideoDuration == 'function' && musicVideoDuration())
		|| (el && isFinite(el.duration) ? el.duration : 0);
	if (!amount || !el || !(dur > 0)) { return; }
	e.preventDefault();
	e.stopPropagation();
	// one notch is one percent of the track, kept between half a second and
	// fifteen seconds so a song and a long film both feel right
	var step = Math.max(0.5, Math.min(15, dur * 0.01));
	var scale = musicWheelFine(e) ? 0.08 : 1;
	musicSeekBy(amount * step * scale);
});
// A wheel or trackpad over the chapter row scrolls the row, never the film:
// the player's own wheel gesture would scrub, and the row is the one part of
// the picture that scrolls. A two-finger sideways swipe is the browser's own
// horizontal scroll; a wheel mouse has only the vertical axis, so it moves the
// row the same way. The video include leaves this row out of its gesture, so
// nothing here can seek.
var musicChapterWheel = ('onwheel' in document) ? 'wheel' : 'mousewheel';
$(document).on(musicChapterWheel, '.music_chapters', function(e) {
	var ev = e.originalEvent || e;
	var dx = ev.deltaX || 0;
	var dy = (ev.deltaY != undefined) ? ev.deltaY : -(ev.wheelDelta || 0);
	// the sideways swipe scrolls natively; leave it alone
	if (Math.abs(dx) >= Math.abs(dy)) { return; }
	// a wheel notch is in pixels (deltaMode 0), lines (1) or pages (2)
	var step = (ev.deltaMode == 1) ? 16 : ((ev.deltaMode == 2) ? this.clientWidth : 1);
	if (e.preventDefault) { e.preventDefault(); }
	this.scrollLeft += dy * step;
});
$(document).on('change', '#music_normalize_select', function() {
	var normalize = $(this).val() || 'off';
	if (musicRemoteTarget()) {
		// the controlled machine's player is the one this choice is about; this
		// machine keeps the setting its own playback already had
		musicSettingSave({ app: 'music', setting: 'normalize', value: normalize });
		return;
	}
	music_normalize = normalize;
	musicPick('#music').attr('normalize', music_normalize);
	musicNormalizeApply();
	// the graph is captured on this gesture; put the element's level and mute
	// state back in step in case a track change left them at the handshake value
	musicVolumeApply();
	settingSetter({ 'app': 'music', 'setting': 'normalize', 'value': music_normalize });
});
$(document).on('change', '#music_stream_codec', function() {
	music_stream_codec = $(this).val() || 'pcm';
	musicPick('#music').attr('stream_codec', music_stream_codec);
	settingSetter({ 'app': 'music', 'setting': 'stream_codec', 'value': music_stream_codec });
	if (!musicStream.active) { return; }
	musicStreamRestart();
});
$(document).on('click', '#music_mute', function() {
	if (musicRemoteTarget()) { musicRemoteMuteSend(!music_remote_state.muted); return; }
	musicMuteSet(!music_muted);
});

$(document).on('click', '.music_artist', function(e) {
	if (e.originalEvent.ctrlKey == true) {
		if ($(this).attr('active') == 'yes') {
			$(this).attr('active', 'no');
		}
		else {
			$(this).attr('active', 'yes');
		}
	}
	else {
		if ($(this).attr('active') == 'yes') {
			musicPick('.music_artist').attr('active', 'no');
		}
		else {
			musicPick('.music_artist').attr('active', 'no');
			$(this).attr('active', 'yes');
		}
	}
	searchMusic({ source: 'artist' });
});

$(document).on('click', '.music_album', function(e) {
	if (e.originalEvent.ctrlKey == true) {
		if ($(this).attr('active') == 'yes') {
			$(this).attr('active', 'no');
		}
		else {
			$(this).attr('active', 'yes');
		}
	}
	else {
		if ($(this).attr('active') == 'yes') {
			musicPick('.music_album').attr('active', 'no');
		}
		else {
			musicPick('.music_album').attr('active', 'no');
			$(this).attr('active', 'yes');
		}
	}
	searchMusic({ source: 'album' });
});

function searchMusic(data) {
	if (typeof data != 'object') { data = {}; }
	// A relayed remote library renders the peer's own window; the controller's
	// target belongs to this window, so carry it across the render.
	var remoteTargetAtSearch = musicRemoteTarget();
	var searching = data['search'];
	var list = data['list'] || [];
	var same_order = data['same_order'];
	var new_settings = data['new_settings'];
	var source = data['source'];
	var library = data['library'];
	// a controller showing a peer's library keeps its own shell: the library is
	// not written onto this machine, and the select can name the chosen value
	var keep_library = data['keep_library'] ? 1 : 0;
	var select_library = data['select_library'];
	// A remote view asks the host for its own window: its saved search, artists,
	// albums and queue come back, and this machine's now-playing is not sent.
	var remote_view = data['remote_view'] ? 1 : 0;
	if (new_settings) {
		new_settings = JSON.stringify(new_settings);
	}
	var artist = [];
	musicPick('.music_artist').each(function(i,v) {
		if ($(v).attr('active') == 'yes') {
			artist.push({ 'artist': $(v).attr('artist'), 'path': $(v).attr('path') });
		}
	});
	var album = [];
	musicPick('.music_album').each(function(i,v) {
		if ($(v).attr('active') == 'yes') {
			album.push({ 'album': $(v).attr('album'), 'path': $(v).attr('path') });
		}
	});
	artist = JSON.stringify(artist);
	album = JSON.stringify(album);

	// the shelves are vertical lists on the desktop but sideways-scrolling
	// strips on a phone, so the position to hold across the re-render is on both
	// axes - a selection used to jump the strips back to the start
	var artistScroll = { top: musicPick('#music_artists').scrollTop(), left: musicPick('#music_artists').scrollLeft() };
	var albumScroll = { top: musicPick('#music_albums').scrollTop(), left: musicPick('#music_albums').scrollLeft() };


	var search = searching || musicPick('#music_search').val();
	var unlock = musicPick('#music').attr('unlock');
	$('body').css({ 'cursor': 'var(--jawnos-cursor-progress, progress)' });
	// a search swaps the track list; dim it (and drop the pointer) until the reply
	// lands, so the stale rows cannot be clicked in the meantime
	musicPick('#music_files').addClass('music_loading');
	var folders = musicFolderChecker();
	var nowPlaying = {};
	if (tree.sound) {
		if (tree.sound.state == 1) {
			nowPlaying = tree.songs[0];
		}
	}
	var jnowPlaying = remote_view ? '{}' : JSON.stringify(nowPlaying);
	var jlist = JSON.stringify(list);
	var resizes = musicWindowResizes();
	var jresizes = JSON.stringify(resizes);
	var jmiss = JSON.stringify(misses);
	var theatreMode =	musicPick('#video').attr('theatre_mode');
	var search_win = musicWindowCurrent;
	$.ajax({
		url: '/music/search',
		type: 'POST',
		data: { 
			search: search, 
			window_maker: 'yes', 
			library: library,
			keep_library: keep_library,
			folders: folders, 
			artist: artist, 
			album: album, 
			unlock: unlock, 
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
			browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : '',
			now_playing: jnowPlaying, 
			list: jlist, 
			same_order: same_order, 
			new_settings: new_settings,
			resizes: jresizes,
			misses: jmiss,
			// the controller's own window shape: a laptop showing a phone's
			// library keeps the side-by-side shelves it asked for
			mirror_phone: (musicPick('#music').attr('phone_layout') == 'yes') ? 1 : 0,
			// a search from the Remote Music window is that machine's search;
			// the older "play a remote library here" view only borrows the list
			remote_control: remoteTargetAtSearch ? 1 : 0,
			remote_view: remote_view ? 1 : 0
		},
		success: function(response) {
			if (search_win) { musicWindowBind(search_win); }
			// the bar's tick is deliberately left running: this search swaps the
			// lists in place, so the player and the tick that draws it are untouched.
			// Clearing it here is what froze the seek bar and the title until the
			// window was reopened; musicInit re-arms it below.

			var v = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
			var timestamp = Date.now();
			var state = v.state;
			// A search only ever changes the library lists (and, on a library
			// switch, the configuration panel). Swapping just those keeps the
			// player and the rest of the window untouched: no flash, and the
			// <video> element is never destroyed, so playback is not interrupted.
			var fragment = $('<div></div>').html(response.html);
			// The host's own library choice rides in its configuration panel; read
			// it before the panel is replaced, so the controller can show and
			// remember which library the controlled machine is on.
			var host_library;
			if (remote_view && remoteTargetAtSearch) {
				host_library = fragment.find('#music_library_select').val();
			}
			var in_place = fragment.find('#music_files').length > 0 && musicPick('#music_files').length > 0;
			// a full render would tear the <video> down; park a loaded one first
			var keep_video = !!v.src;
			var parking = $('#temporary_workspace');
			if (!parking.length) {
				parking = $('<div style="display:none;"></div>').appendTo('body');
			}

			treeMaker();
			if (remoteTargetAtSearch) { musicPick('#music').attr('remote_target', remoteTargetAtSearch); }

			var configOpen = musicConfigSheet('music_configuration').is(':visible');
			if (in_place) {
				// the list elements come back fresh, so musicInit rebuilds their
				// jQuery UI resizable state below
				musicPick('#music_artists').replaceWith(fragment.find('#music_artists'));
				musicPick('#music_albums').replaceWith(fragment.find('#music_albums'));
				musicPick('#music_files').replaceWith(fragment.find('#music_files'));
				var new_music = fragment.find('#music');
				var new_unlock = new_music.attr('unlock');
				if (new_unlock !== undefined) {
					musicPick('#music').attr('unlock', new_unlock);
				}
				// the configuration panel carries the library's own controls and
				// its remote_uuid, so it moves with a library switch
				if (fragment.find('#music_configuration').length) {
					musicConfigSheet('music_configuration').replaceWith(fragment.find('#music_configuration'));
				}
				// the search word and the library label sit in #interface, outside
				// the lists this swap replaces; a remote view brings the host's own
				var fresh_search = fragment.find('#music_search');
				if (fresh_search.length) { musicPick('#music_search').val(fresh_search.val()); }
				var fresh_library = fragment.find('#music_library_name');
				if (fresh_library.length) { musicPick('#music_library_name').text(fresh_library.text()); }
			}
			else {
				if (keep_video) {
					// out of the window before the render...
					parking.append(v);
				}
				windowMaker(response.html, null, search_win && search_win.length ? search_win : null);
				// the render may have replaced this window's contents; musicInit('search')
				// must land on THIS window, not the next unmarked render.
				musicWindowPending = musicWindowCurrent;
				if (keep_video) {
					// ...and back into the fresh .media_window, replacing the empty
					// <video> the render produced
					var fresh = musicPick('#music').find('#video');
					if (fresh.length) {
						fresh[0].replaceWith(v);
					}
					else {
						musicPick('#music').find('.media_window').append(v);
					}
				}
			}
			// a full render replaces the window contents, so the controller's target
			// is put back after either branch, not only before them
			if (remoteTargetAtSearch) { musicPick('#music').attr('remote_target', remoteTargetAtSearch); }
			// a remote render brings the host's configuration panel; keep the
			// controller's own library choice in its select
			var shown_library = (select_library !== undefined) ? select_library : host_library;
			if (shown_library !== undefined && musicPick('#music_library_select').length) {
				musicPick('#music_library_select').val(shown_library || 'local');
				if (remote_view && remoteTargetAtSearch) {
					settingSetter({ app: 'music', setting: 'remote_library', value: shown_library || 'local' });
					musicPick('#music').attr('remote_library', shown_library || 'local');
					music_remote_library_applied = remoteTargetAtSearch + '|' + (shown_library || 'local');
				}
			}
			else if (library !== undefined && musicPick('#music_library_select').length) {
				musicPick('#music_library_select').val(library || 'local');
			}
			// A remoted library's list comes from that peer, not from the host's
			// own server: follow the host's choice with a direct search.
			if (remote_view && remoteTargetAtSearch && shown_library
				&& shown_library !== 'local' && shown_library !== 'none') {
				searchMusic({ library: shown_library, keep_library: 1 });
			}
			musicTitleFit();
			$.each(response.artist, function(i,v) {
				musicPick('.music_artist[artist="' + v.artist + '"][path="' + v.path + '"]').attr('active', 'yes');
			});
			$.each(response.album, function(i,v) {
				musicPick('.music_album[album="' + v.album + '"][path="' + v.path + '"]').attr('active', 'yes');
			});
			
			// a new list always starts at its first row; the <video> is untouched
			musicPick('#music_files').scrollTop(0);
			// engine-only rows are hidden while the selector is Browser
			musicEngineRowsApply();
			var playing_key = nowPlaying ? musicSongKey(nowPlaying) : '';
			if (state == 1) {
				var v = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
				v.state = 1;
				// the media element is the one that has been playing all along, so
				// its src, position and style need no restore; the queue is the new
				// manifest, so the current key is carried by key rather than by row
				tree.current_track = playing_key || musicSongKey(tree.songs[0]);
				musicPick('#video').attr('type', nowPlaying['type']);
				if (nowPlaying['type'] == 'audio') {
					musicPick('#video').hide();
				}
				else {
					musicPick('#video').show();
				}
				musicVolumeApply();
				thisTrack(tree.current_track);
				musicApplyPlaying(tree.current_track);
				mediaMaker({ src: v.src, currentTime: v.currentTime, method: 'benign', timestamp: timestamp });
				var html = musicPick('#music').parent().html();
				musicContentCache(html);
			}
			else {
				musicPick('#video').hide();
			}
			playing_now('update');

			musicPick('#music_albums').scrollTop(albumScroll.top).scrollLeft(albumScroll.left);
			musicPick('#music_artists').scrollTop(artistScroll.top).scrollLeft(artistScroll.left);
			musicInit('search');
			// the search just sent the shelf band; the replaced shelves cannot be
			// trusted for it while a narrow window has them stacked - musicInit has
			// already put the band (auto or dragged) back in the custom property
			musicPick('#music').css('--music-shelf-height', musicShelfBand() + 'px');

			if (configOpen == true) {
				musicConfigShow(musicConfigSheet('music_configuration'));
			}
			if (theatreMode == 'on') {
				theatreModeOn();
			}
			musicRemotePaint();
		},
		complete: function() {
			if (search_win) { musicWindowBind(search_win); }
			// however the search ended (even a dropped connection), put the cursor
			// and the track list back. The desk's own arrow, not the system one.
			$('body').css({ 'cursor': 'var(--jawnos-cursor-default, auto)' });
			musicPick('#music_files').removeClass('music_loading');
		}
	});
}

function playing_now(movement) {
	if (movement != 'update') {
		var playing_entry = musicCurrentEntry() || {};
		musicPlaySessionStop(playing_entry.file || playing_entry.filename || '', playing_entry.file_uuid || '');
	}
	// Marked by key, never by #track_<number>: after a search re-render the numbers
	// have moved on, so a number marked whichever track now sat there - or nothing
	// at all - and the bar kept the previous track's title. A row that is not
	// mounted is marked when the window mounts it (musicApplyRowState).
	var key = tree.current_track || musicSongKey(tree.songs[0]);
	musicApplyPlaying(key);

	return tree.current_track;

}

function musicFolderChecker() {
	var folders = [];
	musicPick('.music_folder_toggle[status="on"]').each(function(i,v) {
		folders.push($(v).attr('location'));
	});
	return folders;
}

$(document).on('click', '.music_folder_toggle', function() {
	var b = $(this);
	var status = b.attr('status');
	var location = b.attr('location');
	var timestamp = Date.now();
	if (status == 'on') {
		status = 'off';
	}
	else {
		status = 'on';
	}
	$.ajax({
		url: '/music/folder_toggle',
		type: 'POST',
		data: { timestamp: timestamp, location: location, status: status },
		success: function(response) {
			b.attr('status', response);
			if (response == 'on') {
				b.css({'background-color': 'lightblue'});
			}
			else {
				b.css({'background-color': ''});
			}
			searchMusic();
		}
	});
});

$(document).on('click', '.music_archive_toggle', function() {
	var b = $(this);
	var status = b.attr('status');
	if (status == 'on') {
		status = 'off';
	}
	else {
		status = 'on';
	}
	$.ajax({
		url: '/music/archive_toggle',
		type: 'POST',
		data: { timestamp: Date.now(), status: status },
		success: function (response) {
			b.attr('status', response);
			if (response == 'on') {
				b.css({'background-color': 'lightblue'});
			}
			else {
				b.css({'background-color': ''});
			}
			searchMusic();
		}
	});
});

$(document).on('click', '.music_lock', function() {
	if (musicPick('#music').attr('unlock')) {
		musicPick('#music').attr('unlock', undefined);
		tree.sound = undefined;
		musicPick('#music_search').val('');
		musicPick('.music_artist').attr('active', 'no');
		musicPick('.music_album').attr('active', 'no');
		var wt = $('.wind[app="video"]').attr('timestamp');
		closeWindow(wt);
		if (typeof jawnosMediaLockApp === 'function') {
			jawnosMediaLockApp('music', function () { searchMusic(); });
		}
		else { searchMusic(); }
	}
	else if (musicPick('#music').is(':visible')) {
		musicPick('#music').hide();
		musicPick('#music_padlock').show();
		if (typeof padlockAskPhone === 'function') { padlockAskPhone('music'); }
	}
	else {
		musicPick('#music').show();
		musicPick('#music_padlock').hide();
	}
});

$(document).on('click', '#music_cancel_padlock', function() {
	musicPick('#music').show();
	musicPick('#music_padlock').hide();
});

$(document).on('click', '.music_shuffle', function() {
	var shuffle = $(this).attr('enabled');
	if (shuffle == 'on') {
		shuffle = 'off';
	}
	else {
		shuffle = 'on';
	}
	$(this).attr('enabled', shuffle);

	// the whole queue, not the mounted slice: passing tree.files here would
	// shuffle only the rows that happen to be in the DOM
	var list = [];
	$.each(tree.all_songs, function(i,v) {
		if (v && v.file) { list.push(v.file); }
	});
	searchMusic({ list: list, same_order: 0, new_settings: { 'shuffle': shuffle } });

});

$(document).on('click', '#music_layout_select', function() {
	var layout = $(this).val();
	// the whole queue, not the mounted slice
	var list = [];
	$.each(tree.all_songs, function(i,v) {
		if (v && v.file) { list.push(v.file); }
	});
	searchMusic({ list: list, same_order: 1, new_settings: { 'layout': layout } });

});


$(document).on('change', '#music_library_select', function() {
	var library = $(this).val() || '';
	// clear the artist/album picks: they were folds of the old library, and
	// their stored paths would be scanned (and found empty) at the new one
	musicPick('.music_album').attr('active', 'no');
	musicPick('.music_artist').attr('active', 'no');
	// The face of a peer's Music app changes that machine's library, not this
	// window's: the controlled player looks at the remoted library and plays
	// its tracks. This window keeps its own shell and remote target, and it
	// remembers the choice so a reload puts the same remoted list back.
	var target = musicRemoteTarget();
	if (target) {
		settingSetter({ app: 'music', setting: 'remote_library', value: library });
		musicPick('#music').attr('remote_library', library);
		music_remote_library_applied = target + '|' + library;
		$.post('/music/remote_setting', { target: target, setting: 'library', value: library }).always(function() {
			if (library && library !== 'local' && library !== 'none') {
				searchMusic({ library: library, keep_library: 1 });
			}
			else {
				// ask the controlled machine for its own window (its local or none list)
				searchMusic({ library: target, remote_view: 1, keep_library: 1, select_library: library });
			}
		});
		return;
	}
	if (library === 'local') { musicRemoteLocalViewRestore(); return; }
	searchMusic({ library: library });
});

$(document).on('click', '.music_repeat', function() {
	var repeat = $(this).attr('enabled');
	if (repeat == 'on') {
		repeat = 'off';
	}
	else {
		repeat = 'on';
	}
	settingSetter({ app: 'music', setting: 'repeat', value: repeat });
	$(this).attr('enabled', repeat);
});


$(document).on('click', '.music_audio_output_select', function() {
	var output = $(this).val();
	var side = $(this).attr('channel')
		|| ($(this).hasClass('music_output_left') ? 'left'
			: ($(this).hasClass('music_output_right') ? 'right' : 'center'));
	var current = mao[output];
	var state;
	// The centre is stereo. The two sides are one speaker each. Pressing the
	// state that is already on turns that output off; pressing the other side
	// moves it there; pressing centre while a side is on makes it stereo.
	if (side == 'center') {
		state = (musicOutputChannel(current) == 'stereo') ? 'off' : 'on';
	}
	else {
		state = (musicOutputChannel(current) == side) ? 'off' : side;
	}
	var file = (tree && tree.songs && tree.songs[0]) ? tree.songs[0].file : '';
	var seek = (tree && tree.sound) ? tree.sound.currentTime : 0;
	var remote = (output != 'me' && output != 'srv');
	musicOutputPaint(output, state);
	// the server player is a single on/off chip, not a group of three
	if (!$(this).closest('.music_output_group').length) { $(this).attr('state', state == 'on' ? 'on' : 'off'); }
	// the setting is written first, so the stream sees the new output list
	// when it starts or re-announces
	mao[output] = state;
	// a person's own choice replaces any run of failures: a fresh on is tried
	// with a clean slate instead of being turned off by stale evidence
	if (remote) { delete musicStream.links[output]; }
	musicStreamPaint();
	if (remote) {
		if (musicStream.active) {
			if (musicStream.codec == 'opus') {
				// every decoder needs the new output set's header
				setTimeout(musicStreamRestart, 0);
			}
			else {
				musicStreamOutputsChanged();
			}
		}
		else if (musicOutputOn(state) && tree.sound.state == 1) {
			remoteTrackToggle({ file: file, toggle: 'on', seek: seek });
		}
		else if (!musicStreamOutputs().length) {
			musicStreamStop();
		}
	}
	else {
		// a one-sided local output needs the shared graph even when nothing else
		// (normalisation, a visualiser, a remote tap) has asked for it yet
		if (musicOutputChannel(mao['me']) == 'left' || musicOutputChannel(mao['me']) == 'right') {
			try { musicAudioGraph(); } catch (e) {}
		}
		musicVolumeApply();
		updateMusicMuteIcon();
	}
	$.ajax({
		url: '/music/audio_output_select',
		type: 'POST',
		data: { state: state, output: output },
		success: function(response) {
			mao = response;
			$.each(mao, function(k, v) { musicOutputPaint(k, v); });
			musicVolumeApply();
			updateMusicMuteIcon();
			musicStreamPaint();
		}
	});
});

// Repaint one output group's three buttons from the state it now wears.
function musicOutputPaint(output, state) {
	var group = musicPick('.music_output_group[value="' + output.replace(/"/g, '\\"') + '"]');
	var channel = musicOutputChannel(state);
	group.find('.music_output_left').attr('state', channel == 'left' ? 'left' : 'off');
	group.find('.music_output_center').attr('state', channel == 'stereo' ? 'on' : 'off');
	group.find('.music_output_right').attr('state', channel == 'right' ? 'right' : 'off');
	group.attr('state', channel || 'off');
}

// A controller picked the output this machine plays through. The setting is
// already written on this machine by the route; this is the live player
// noticing without a reload - the same work the Audio drawer's own press does
// after its write answers.
function musicOutputApply(value) {
	var next = value;
	if (typeof next == 'string') {
		try { next = JSON.parse(next); } catch (e) { return; }
	}
	if (!next || typeof next !== 'object') { return; }
	mao = next;
	$.each(mao, function(key, state) { musicOutputPaint(key, state); });
	musicVolumeApply();
	updateMusicMuteIcon();
	musicStreamPaint();
	if (musicStream.active) {
		if (musicStream.codec == 'opus') { setTimeout(musicStreamRestart, 0); }
		else { musicStreamOutputsChanged(); }
	}
	else if (musicStreamOutputs().length && tree && tree.sound && tree.sound.state == 1) {
		var file = (tree.songs && tree.songs[0]) ? tree.songs[0].file : '';
		remoteTrackToggle({ file: file, toggle: 'on', seek: tree.sound.currentTime || 0 });
	}
}

$(document).on('click', '#music_configuration_close', function(e) {
	e.preventDefault();
	// close the sheet the X belongs to, never whichever '#id' comes first
	$(this).closest('.music_cfg_drawer').hide();
});

$(document).on('click', '#music_remote_close', function(e) {
	e.preventDefault();
	$(this).closest('.music_cfg_drawer').hide();
});

$(document).on('change', '#music_remote_panel [data-music-remote-output]', function() {
	var target = musicRemoteTarget();
	var output = $(this).val() || '';
	if (!output) { return; }
	$.ajax({
		url: '/music/remote_output',
		type: 'POST',
		dataType: 'json',
		data: { target: target, output: output },
		success: function(r) {
			if (!r || !r.ok) {
				if (typeof jawnosNotice == 'function') {
					jawnosNotice({ title: jawnosT('Remote Music'), message: (r && r.error) || jawnosT('Could not control that machine.') });
				}
				musicRemoteSoundLoad(1);
				return;
			}
			if (music_remote_sound.outputs) { music_remote_sound.outputs.current = output; }
			// the Device list belongs to whichever machine the new Output names
			music_remote_sound.devices = null;
			music_remote_sound.devices_for = null;
			music_remote_sound.devices_at = 0;
			musicRemoteSoundPaint();
			setTimeout(function() { musicRemoteSoundLoad(1); }, 600);
		},
		error: function() {
			if (typeof jawnosNotice == 'function') {
				jawnosNotice({ title: jawnosT('Remote Music'), message: jawnosT('Could not control that machine.') });
			}
			musicRemoteSoundLoad(1);
		}
	});
});

$(document).on('change', '#music_remote_panel [data-music-remote-device]', function() {
	var device_target = musicRemoteDeviceTarget();
	var id = $(this).val() || '';
	if (device_target === null || !id) { return; }
	$.ajax({
		url: '/music/remote_device',
		type: 'POST',
		dataType: 'json',
		data: { target: device_target, id: id },
		success: function(r) {
			if (!r || !r.ok) {
				if (typeof jawnosNotice == 'function') {
					jawnosNotice({ title: jawnosT('Remote Music'), message: (r && r.error) || jawnosT('Could not control that machine.') });
				}
				musicRemoteSoundLoad(1);
				return;
			}
			if (music_remote_sound.devices) { music_remote_sound.devices.current = id; }
			musicRemoteSoundPaint();
			setTimeout(function() { musicRemoteSoundLoad(1); }, 900);
		},
		error: function() {
			if (typeof jawnosNotice == 'function') {
				jawnosNotice({ title: jawnosT('Remote Music'), message: jawnosT('Could not control that machine.') });
			}
			musicRemoteSoundLoad(1);
		}
	});
});

$(document).on('click', '#music_remote_toggle', function() {
	var panel = musicConfigSheet('music_remote_panel');
	if (panel.is(':visible')) { panel.hide(); return; }
	musicRemotePaint();
	musicConfigShow(panel);
	musicConfigDraggable();
	musicRemoteSoundLoad(1);
});

$(document).on('click', '#music_remote_panel [data-remote-target]', function() {
	musicRemoteChoose($(this).attr('data-remote-target'));
});

function musicEqualizerFromEqualizer(eq) {
	if (!eq) { return false; }
	var bands = eq.bands || [];
	// A controller may send only the preset's name; expand it to the same curve
	// the Audio drawer's preset button uses.
	if (!bands.length && eq.preset && music_eq_presets[eq.preset]) {
		bands = music_eq_presets[eq.preset];
	}
	for (var i = 0; i < music_eq_freqs.length; i++) {
		music_equalizer.bands[i] = musicEqualizerClampBand(bands[i]);
	}
	music_equalizer.bass = musicEqualizerClampBass(eq.bass);
	music_equalizer.preset = eq.preset || 'flat';
	musicEqualizerPaint();
	return true;
}
// The drawer is fetched from this machine, not the library host: its outputs,
// format, sync trim, normalization and equalizer are local settings. The first
// open also gives the equalizer to a page that has not shown the drawer yet, so
// a saved curve is in place before playback starts.
function musicSyncOffsetRead() {
	var el = musicPick('#music_sync_offset');
	if (el.length) {
		var v = parseFloat(el.val());
		if (isFinite(v)) { music_sync_offset = Math.max(music_sync_offset_min, Math.min(music_sync_offset_max, v)); }
		el.val(music_sync_offset);
	}
	musicPick('#music_sync_offset_value').text(music_sync_offset + ' ms');
}
function musicSyncOffsetSave() {
	clearTimeout(music_sync_save_timer);
	music_sync_save_timer = setTimeout(function() {
		settingSetter({ app: 'music', setting: 'sync_offset', value: music_sync_offset });
		// A big trim is beyond what the rate-only correction closes; once the
		// drag settles, put the lead element at its new place.
		if (musicAhead.ready) { musicAheadSeek(); }
	}, 250);
}
$(document).on('input', '#music_sync_offset', function() {
	var v = parseFloat(this.value);
	if (isFinite(v)) { music_sync_offset = Math.max(music_sync_offset_min, Math.min(music_sync_offset_max, v)); }
	musicSyncOffsetRead();
	musicAheadRetarget();
	musicSyncOffsetSave();
});

// The local picture can be presented a little after the sound (a decode/vsync
// lag the browser does not compensate); this waits this machine's own sound by
// a few milliseconds so it lands with the picture. It is before the remote tap,
// so remote outputs are not delayed by it.
function musicLocalDelayRead() {
	var el = musicPick('#music_local_delay');
	if (el.length) {
		var v = parseFloat(el.val());
		if (isFinite(v)) { music_local_delay = Math.max(0, Math.min(400, v)); }
		el.val(music_local_delay);
	}
	musicPick('#music_local_delay_value').text(music_local_delay + ' ms');
	musicLocalDelayApply();
}
function musicLocalDelaySave() {
	clearTimeout(music_local_delay_save_timer);
	music_local_delay_save_timer = setTimeout(function() {
		settingSetter({ app: 'music', setting: 'local_delay', value: music_local_delay });
	}, 250);
}
function musicLocalDelayApply() {
	// the delay lives in the shared graph; a setting on its own is what asks for it
	if (music_local_delay > 0 && !(musicVisual && musicVisual.limiter)) {
		try { musicAudioGraph(); } catch (e) {}
	}
	if (musicVisual && musicVisual.localDelay) {
		var want = musicLocalDelaySeconds();
		var cur = 0;
		try { cur = musicVisual.localDelay.delayTime.value || 0; } catch (e) {}
		// A delay line whose length is nudged every frame wobbles the pitch - the
		// detuned sound a few milliseconds of measurement jitter made. Ignore a
		// change too small to hear; one above it is ramped once and left alone.
		if (Math.abs(want - cur) > 0.02) {
			try { musicVisual.localDelay.delayTime.setTargetAtTime(want, musicVisual.ctx.currentTime, 0.25); }
			catch (e) { try { musicVisual.localDelay.delayTime.value = want; } catch (e2) {} }
		}
	}
	// A Me trim is one of the reasons to capture the engine overlay; joining the
	// graph here is what makes a trim set mid-track take effect.
	if (musicOverlayCaptureWanted() && typeof musicVideoGraphAttach == 'function') {
		try { musicVideoGraphAttach(); } catch (e) {}
	}
}
$(document).on('input', '#music_local_delay', function() {
	var v = parseFloat(this.value);
	if (isFinite(v)) { music_local_delay = Math.max(0, Math.min(400, v)); }
	musicLocalDelayRead();
	musicLocalDelaySave();
});

function musicCrossfadeRead() {
	var el = musicPick('#music_crossfade');
	if (el.length) {
		var v = parseFloat(el.val());
		if (isFinite(v)) { music_crossfade = Math.max(0, Math.min(music_crossfade_max, v)); }
		el.val(music_crossfade);
	}
	musicPick('#music_crossfade_value').text((Math.round(music_crossfade * 10) / 10) + ' s');
	// the window attribute is what a reload and the cached shell read
	musicPick('#music').attr('crossfade', music_crossfade);
}
function musicCrossfadeSave() {
	clearTimeout(music_crossfade_save_timer);
	music_crossfade_save_timer = setTimeout(function() {
		settingSetter({ app: 'music', setting: 'crossfade', value: music_crossfade });
	}, 250);
}
$(document).on('input', '#music_crossfade', function() {
	var v = parseFloat(this.value);
	if (isFinite(v)) { music_crossfade = Math.max(0, Math.min(music_crossfade_max, v)); }
	musicCrossfadeRead();
	musicCrossfadeSave();
	// choosing a crossfade arms the decoded successor and the shared graph now;
	// leaving 0 hands the sound from the buffer back to the element
	try {
		if (music_crossfade > 0 && typeof musicZero != 'undefined' && musicZero.on) { musicZeroStop(); }
		musicGaplessArm();
	} catch (e) {}
});

// The opt-in episode handoff lives beside Crossfade. The window attribute is
// what a reload and the cached shell read; the live player reads the player
// cache. The handoff itself is the video engine's queued program plus the audio
// engine's placed clip, wired where the next episode is known.
function musicGaplessEpisodesPaint() {
	musicPick('#music').attr('gapless_episodes', music_gapless_episodes ? 1 : 0);
	musicPick('#music_gapless_episodes').prop('checked', !!music_gapless_episodes);
}
function musicGaplessEpisodesSave() {
	settingSetter({ app: 'music', setting: 'gapless_episodes', value: music_gapless_episodes ? 1 : 0 });
}
$(document).on('change', '#music_gapless_episodes', function() {
	music_gapless_episodes = this.checked ? 1 : 0;
	musicGaplessEpisodesPaint();
	musicGaplessEpisodesSave();
});

// ---- video enhancement and the remote picture ------------------------------
//
// The Audio drawer's Video section does two jobs. Locally it adds an unsharp
// mask (an SVG feConvolveMatrix, built on demand) plus a little contrast and
// saturation to #video, the way a television's "HD" upscaler reads: it cannot
// invent detail, but edges and local contrast are what make an SD picture feel
// sharper. Remotely it draws the same element into a canvas and sends JPEG
// (WebP when the engine can encode it) frames to the manager, which forwards
// them to every active peer except the server. The peer's own browser opens a
// full-screen receiver and applies the sender's enhancement to the canvas.

function musicVideoSet(v) {
	if (!v) { return; }
	var p = v.preset || 'off';
	music_video.preset = (p == 'clean' || p == 'hd' || p == 'cinema' || p == 'custom') ? p : 'off';
	var s = parseFloat(v.sharpen);
	music_video.sharpen = isFinite(s) ? Math.max(0, Math.min(100, s)) : 0;
	music_video.quality = (v.quality == '1080p' || v.quality == '2160p' || v.quality == '4320p')
		? v.quality : '720p';
	if (v.me !== undefined) { music_video.me = (v.me === 0 || v.me === 'off' || v.me === false) ? 0 : 1; }
	var f = parseInt(v.fps, 10);
	music_video.fps = (f == 15 || f == 24 || f == 30) ? f : 24;
	var re = v.remote_engine;
	music_video.remote_engine = (re === 1 || re === '1' || re === 'on' || re === true) ? 1 : 0;
	// This machine's own picture: Browser never starts the engine, Compatibility
	// is the slice 1 gate (default), Engine always draws through the engine.
	var le = v.local_engine;
	music_video.local_engine = (le == 'browser' || le == 'engine') ? le : 'compat';
	// This machine's own sound: Browser keeps the element's native A/V sync;
	// Engine sends the track through jawnos-audio, which is also the master
	// clock, so audio effects and perfect sync can coexist.
	var la = v.local_audio;
	music_video.local_audio = (la == 'engine') ? 'engine' : 'browser';
	// The Studio-style video pedalboard applied to this machine's own picture.
	if (v.fx !== undefined) {
		var fx = v.fx;
		if (typeof fx == 'string') { fx = (fx && typeof isJson == 'function' && isJson(fx)) ? JSON.parse(fx) : {}; }
		music_video.fx = musicVideoFxClamp(fx || {});
	}
}

// ---- the video FX rack (the Music video pedalboard) -----------------------
//
// The engine takes a plan of geometry ops and pixel inserts. Music keeps a
// focused set that works on a single live source: Crop, Scale and Rotate on the
// frame, then colour pedals (Green screen, Cartoonify, Brightness, Contrast).
// The Studio's timeline ops (freeze/crossfade/wipe) are deliberately absent:
// they need two pictures or a live trigger this single-source stream does not
// have. The values live in the `video` setting's `fx` object and ride the MSE
// hello, start and replan, so the engine re-plans. Both stages are always
// named, so an empty rack clears the previous one.
var music_video_fx_defaults = {
	crop: { x: 0, y: 0, width: 640, height: 360 },
	scale: { width: 1280, height: 720, mode: 'fit' },
	rotate: { turns: 0 },
	greenscreen: { key: 'green', tolerance: 30, fill: '#000000', spill: 0 },
	cartoon: { levels: 6, edge: 40, threshold: 60 },
	brightness: { level: 0 },
	contrast: { amount: 0 },
	blackwhite: {},
	sepia: { mix: 100 },
	colourize: { strength: 70 },
	lift_gamma_gain: { lift: 0, gamma: 0, gain: 0, temperature: 0, tint: 0 },
	duotone: { shadow: '#203060', highlight: '#f0b070', mix: 100 },
	lut: { preset: 1, amount: 100, file: '' },
	bloom: { threshold: 200, radius: 24, amount: 60, tint: 30 },
	lens_distortion: { amount: 20 },
	chromatic_aberration: { amount: 30 },
	gaussian_blur: { radius: 8 },
	kawase_blur: { radius: 16 },
	motion_blur: { angle: 0, distance: 16 },
	zoom_blur: { amount: 40, cx: 50, cy: 50 },
	unsharp: { amount: 50, radius: 2 },
	film_grain: { amount: 30, size: 2 },
	glitch: { amount: 40, block: 16 },
	crt: { curvature: 30, scanlines: 40, mask: 30, jitter: 10 },
	pixelate: { size: 8 },
	halftone: { size: 6, mix: 100 },
	transform: { x: 0, y: 0, zoom: 100, rotate: 0, anchor_x: 50, anchor_y: 50 },
	perspective: { tl_x: 0, tl_y: 0, tr_x: 0, tr_y: 0, bl_x: 0, bl_y: 0, br_x: 0, br_y: 0 },
	shape_mask: { shape: 1, x: 10, y: 10, width: 80, height: 80, feather: 20, invert: 0 },
	trails: { count: 4, decay: 60, mix: 50 }
};
var music_video_fx_names = ['crop', 'scale', 'rotate', 'greenscreen', 'cartoon', 'brightness', 'contrast', 'blackwhite', 'sepia', 'colourize',
	'lift_gamma_gain', 'duotone', 'lut', 'bloom', 'lens_distortion', 'chromatic_aberration',
	'gaussian_blur', 'kawase_blur', 'motion_blur', 'zoom_blur', 'unsharp', 'film_grain',
	'glitch', 'crt', 'pixelate', 'halftone', 'transform', 'perspective', 'shape_mask', 'trails'];
// The natural range of each numeric control, so a typed value clamps to what
// the engine accepts instead of being reduced or rejected. `turns` is quarter
// turns: 1 = 90 degrees, never a degree value (typing 90 used to become 2).
var music_video_fx_ranges = {
	x: [0, 16384], y: [0, 16384], width: [1, 16384], height: [1, 16384],
	turns: [0, 3], tolerance: [0, 100], levels: [2, 64], edge: [0, 100],
	threshold: [0, 255], level: [-255, 255], amount: [-100, 100],
	mix: [0, 100], strength: [0, 100],
	// The newer pedals share a few control names with different units, so a
	// `name.key` entry overrides the plain one for that pedal only.
	lift: [-100, 100], gamma: [-100, 100], gain: [-100, 100],
	temperature: [-100, 100], tint: [-100, 100], preset: [0, 4],
	radius: [0, 64], distance: [1, 64], angle: [0, 359],
	cx: [0, 100], cy: [0, 100], count: [1, 16], decay: [0, 100],
	size: [1, 128], block: [1, 64], curvature: [0, 100], scanlines: [0, 100],
	mask: [0, 100], jitter: [0, 100], zoom: [0, 400], rotate: [-180, 180],
	shape: [0, 1], invert: [0, 1], feather: [0, 100], spill: [0, 100],
	'transform.x': [-100, 100], 'transform.y': [-100, 100],
	'transform.anchor_x': [0, 100], 'transform.anchor_y': [0, 100],
	tl_x: [-100, 100], tl_y: [-100, 100], tr_x: [-100, 100], tr_y: [-100, 100],
	bl_x: [-100, 100], bl_y: [-100, 100], br_x: [-100, 100], br_y: [-100, 100],
	'transform.zoom': [0, 400], 'transform.rotate': [-180, 180],
	'shape_mask.x': [0, 100], 'shape_mask.y': [0, 100],
	'shape_mask.width': [1, 100], 'shape_mask.height': [1, 100],
	'shape_mask.feather': [0, 100], 'shape_mask.shape': [0, 1],
	'shape_mask.invert': [0, 1],
	'trails.count': [1, 16], 'trails.decay': [0, 100], 'trails.mix': [0, 100],
	'halftone.size': [1, 64], 'halftone.mix': [0, 100],
	'pixelate.size': [1, 128], 'film_grain.size': [1, 8],
	'film_grain.amount': [0, 100], 'unsharp.radius': [1, 16],
	'unsharp.amount': [0, 100], 'motion_blur.distance': [1, 64],
	'motion_blur.angle': [0, 359], 'bloom.radius': [0, 64],
	'bloom.threshold': [0, 255], 'bloom.amount': [0, 100], 'bloom.tint': [0, 100],
	'gaussian_blur.radius': [0, 64], 'kawase_blur.radius': [0, 64],
	'zoom_blur.amount': [0, 100], 'zoom_blur.cx': [0, 100], 'zoom_blur.cy': [0, 100],
	'lut.preset': [0, 4], 'lut.amount': [0, 100],
	'duotone.mix': [0, 100],
	'crt.curvature': [0, 100], 'crt.scanlines': [0, 100],
	'crt.mask': [0, 100], 'crt.jitter': [0, 100],
	'glitch.amount': [0, 100], 'glitch.block': [1, 64],
	'lens_distortion.amount': [-100, 100], 'chromatic_aberration.amount': [0, 100],
	'greenscreen.spill': [0, 100]
};

// The pedalboard's default top-to-bottom order: the same sequence the plan
// emits, so a saved rack from before ordering existed still looks the same.
// Dragging or using a card's arrows rewrites this list in `fx.order`.
var music_video_fx_order = ['crop', 'scale', 'rotate', 'greenscreen', 'lift_gamma_gain', 'duotone', 'lut', 'bloom',
	'lens_distortion', 'chromatic_aberration', 'gaussian_blur', 'kawase_blur', 'motion_blur',
	'zoom_blur', 'unsharp', 'film_grain', 'glitch', 'crt', 'pixelate', 'halftone',
	'transform', 'perspective', 'shape_mask', 'trails', 'cartoon', 'brightness',
	'contrast', 'blackwhite', 'sepia', 'colourize'];

// Keep every known pedal exactly once: the saved relative order wins, unknown
// names are dropped and anything new is appended in the default order.
function musicVideoFxOrder(saved) {
	var out = [];
	var seen = {};
	if (saved && saved.length) {
		for (var i = 0; i < saved.length; i++) {
			var n = saved[i];
			if (typeof n == 'string' && !seen[n] && Object.prototype.hasOwnProperty.call(music_video_fx_defaults, n)) {
				out.push(n);
				seen[n] = true;
			}
		}
	}
	for (var j = 0; j < music_video_fx_order.length; j++) {
		if (!seen[music_video_fx_order[j]]) { out.push(music_video_fx_order[j]); }
	}
	return out;
}

function musicVideoFxInt(value, fallback, min, max) {
	var n = parseInt(value, 10);
	if (!isFinite(n)) { n = fallback; }
	if (n < min) { n = min; }
	if (n > max) { n = max; }
	return n;
}

// Coerce whatever the setting held (or a fresh {}) into the rack's shape. A
// missing value falls back to the Studio default, so an enabled op always emits
// a positive size the engine will accept.
function musicVideoFxClamp(fx) {
	var out = { values: {}, enabled: {} };
	var values = (fx && fx.values && typeof fx.values == 'object') ? fx.values : {};
	var enabled = (fx && fx.enabled && typeof fx.enabled == 'object') ? fx.enabled : {};
	for (var i = 0; i < music_video_fx_names.length; i++) {
		var name = music_video_fx_names[i];
		var def = music_video_fx_defaults[name];
		var src = (values[name] && typeof values[name] == 'object') ? values[name] : {};
		var v = {};
		for (var k in def) {
			if (!Object.prototype.hasOwnProperty.call(def, k)) { continue; }
			if (k == 'mode') { v[k] = /^(fit|fill|stretch)$/.test(src[k]) ? src[k] : def[k]; }
			else if (k == 'key') { v[k] = /^(green|blue)$/.test(src[k]) ? src[k] : def[k]; }
			else if (k == 'fill' || k == 'shadow' || k == 'highlight') { v[k] = /^#[0-9a-fA-F]{6}$/.test(src[k]) ? String(src[k]).toLowerCase() : def[k]; }
			else if (k == 'file') { v[k] = (typeof src[k] == 'string') ? src[k] : def[k]; }
			else {
				var range = music_video_fx_ranges[name + '.' + k] || music_video_fx_ranges[k] || [0, 16384];
				v[k] = musicVideoFxInt(src[k], def[k], range[0], range[1]);
			}
		}
		out.values[name] = v;
		out.enabled[name] = !!enabled[name];
	}
	out.order = musicVideoFxOrder(fx && fx.order);
	return out;
}

// A CSS-style `#rrggbb` fill into the engine's 0..255 channels.
function musicVideoFxHex(hex, fallback) {
	var m = String(hex || '').match(/^#([0-9a-fA-F]{2})([0-9a-fA-F]{2})([0-9a-fA-F]{2})$/);
	if (!m) { return fallback; }
	return [parseInt(m[1], 16), parseInt(m[2], 16), parseInt(m[3], 16)];
}

// The newer pedals have no static markup in the drawer, so they are built
// here. `type` is a DOM input type (number, color, select); a select carries
// its options. The order is the drawing order used by musicVideoFxPlan.
function musicVideoFxText(label) {
	return (typeof jawnosT === 'function') ? jawnosT(label) : label;
}

function musicVideoFxNewSpec() {
	return [
		{ name: 'lift_gamma_gain', label: 'Lift, gamma & gain', stage: 'grade', controls: [
			{ key: 'lift', label: 'Lift', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'gamma', label: 'Gamma', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'gain', label: 'Gain', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'temperature', label: 'Temperature', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'tint', label: 'Tint', type: 'number', min: -100, max: 100, step: 1 }
		] },
		{ name: 'duotone', label: 'Duotone', stage: 'colour', controls: [
			{ key: 'shadow', label: 'Shadow', type: 'color' },
			{ key: 'highlight', label: 'Highlight', type: 'color' },
			{ key: 'mix', label: 'Mix', type: 'number', min: 0, max: 100, step: 1 }
		] },
		{ name: 'lut', label: 'Film look', stage: 'look', controls: [
			{ key: 'preset', label: 'Preset', type: 'select', options: [
				{ value: 0, label: 'None' }, { value: 1, label: 'Teal & orange' },
				{ value: 2, label: 'Bleach bypass' }, { value: 3, label: 'Warm film' },
				{ value: 4, label: 'Cool film' }
			] },
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'file', label: 'LUT file', type: 'text' }
		] },
		{ name: 'bloom', label: 'Bloom', stage: 'light', controls: [
			{ key: 'threshold', label: 'Threshold', type: 'number', min: 0, max: 255, step: 1 },
			{ key: 'radius', label: 'Radius', type: 'number', min: 0, max: 64, step: 1 },
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'tint', label: 'Tint', type: 'number', min: 0, max: 100, step: 1 }
		] },
		{ name: 'lens_distortion', label: 'Lens distortion', stage: 'lens', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: -100, max: 100, step: 1 }
		] },
		{ name: 'chromatic_aberration', label: 'Chromatic aberration', stage: 'lens', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100, step: 1 }
		] },
		{ name: 'gaussian_blur', label: 'Gaussian blur', stage: 'blur', controls: [
			{ key: 'radius', label: 'Radius', type: 'number', min: 0, max: 64, step: 1 }
		] },
		{ name: 'kawase_blur', label: 'Kawase blur', stage: 'blur', controls: [
			{ key: 'radius', label: 'Radius', type: 'number', min: 0, max: 64, step: 1 }
		] },
		{ name: 'motion_blur', label: 'Motion blur', stage: 'blur', controls: [
			{ key: 'angle', label: 'Angle', type: 'number', min: 0, max: 359, step: 1 },
			{ key: 'distance', label: 'Distance', type: 'number', min: 1, max: 64, step: 1 }
		] },
		{ name: 'zoom_blur', label: 'Zoom blur', stage: 'blur', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'cx', label: 'Centre X', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'cy', label: 'Centre Y', type: 'number', min: 0, max: 100, step: 1 }
		] },
		{ name: 'unsharp', label: 'Unsharp mask', stage: 'detail', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'radius', label: 'Radius', type: 'number', min: 1, max: 16, step: 1 }
		] },
		{ name: 'film_grain', label: 'Film grain', stage: 'texture', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'size', label: 'Size', type: 'number', min: 1, max: 8, step: 1 }
		] },
		{ name: 'glitch', label: 'Glitch', stage: 'texture', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'block', label: 'Block', type: 'number', min: 1, max: 64, step: 1 }
		] },
		{ name: 'crt', label: 'CRT', stage: 'texture', controls: [
			{ key: 'curvature', label: 'Curvature', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'scanlines', label: 'Scanlines', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'mask', label: 'Mask', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'jitter', label: 'Jitter', type: 'number', min: 0, max: 100, step: 1 }
		] },
		{ name: 'pixelate', label: 'Pixelate', stage: 'stylize', controls: [
			{ key: 'size', label: 'Size', type: 'number', min: 1, max: 128, step: 1 }
		] },
		{ name: 'halftone', label: 'Halftone', stage: 'stylize', controls: [
			{ key: 'size', label: 'Size', type: 'number', min: 1, max: 64, step: 1 },
			{ key: 'mix', label: 'Mix', type: 'number', min: 0, max: 100, step: 1 }
		] },
		{ name: 'transform', label: 'Transform', stage: 'geometry', controls: [
			{ key: 'x', label: 'X', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'y', label: 'Y', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'zoom', label: 'Zoom', type: 'number', min: 0, max: 400, step: 1 },
			{ key: 'rotate', label: 'Rotate', type: 'number', min: -180, max: 180, step: 1 },
			{ key: 'anchor_x', label: 'Anchor X', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'anchor_y', label: 'Anchor Y', type: 'number', min: 0, max: 100, step: 1 }
		] },
		{ name: 'perspective', label: 'Perspective', stage: 'geometry', controls: [
			{ key: 'tl_x', label: 'TL X', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'tl_y', label: 'TL Y', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'tr_x', label: 'TR X', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'tr_y', label: 'TR Y', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'bl_x', label: 'BL X', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'bl_y', label: 'BL Y', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'br_x', label: 'BR X', type: 'number', min: -100, max: 100, step: 1 },
			{ key: 'br_y', label: 'BR Y', type: 'number', min: -100, max: 100, step: 1 }
		] },
		{ name: 'shape_mask', label: 'Shape mask', stage: 'mask', controls: [
			{ key: 'shape', label: 'Shape', type: 'select', options: [
				{ value: 0, label: 'Rectangle' }, { value: 1, label: 'Ellipse' }
			] },
			{ key: 'x', label: 'X', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'y', label: 'Y', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'width', label: 'Width', type: 'number', min: 1, max: 100, step: 1 },
			{ key: 'height', label: 'Height', type: 'number', min: 1, max: 100, step: 1 },
			{ key: 'feather', label: 'Feather', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'invert', label: 'Invert', type: 'select', options: [
				{ value: 0, label: 'Off' }, { value: 1, label: 'On' }
			] }
		] },
		{ name: 'trails', label: 'Trails', stage: 'motion', controls: [
			{ key: 'count', label: 'Count', type: 'number', min: 1, max: 16, step: 1 },
			{ key: 'decay', label: 'Decay', type: 'number', min: 0, max: 100, step: 1 },
			{ key: 'mix', label: 'Mix', type: 'number', min: 0, max: 100, step: 1 }
		] }
	];
}

function musicVideoFxBuildControl(name, c) {
	var input;
	if (c.type == 'select') {
		input = document.createElement('select');
		for (var i = 0; i < c.options.length; i++) {
			var opt = document.createElement('option');
			opt.value = String(c.options[i].value);
			opt.appendChild(document.createTextNode(musicVideoFxText(c.options[i].label)));
			input.appendChild(opt);
		}
	} else {
		input = document.createElement('input');
		input.type = c.type;
		if (c.type == 'number') {
			if (c.min !== undefined) { input.min = String(c.min); }
			if (c.max !== undefined) { input.max = String(c.max); }
			input.step = String(c.step || 1);
		}
	}
	input.id = 'music_video_fx_' + name + '_' + c.key;
	input.setAttribute('data-fx-op', name);
	input.setAttribute('hint', musicVideoFxText(c.label));
	return input;
}

// One pedal card, matching the static markup's classes and ids so the read and
// paint loops handle it unchanged.
function musicVideoFxBuildCard(name, label, stage, controls) {
	var card = document.createElement('div');
	card.className = 'video_fx_pedal';
	card.setAttribute('data-fx-pedal', name);
	if (stage) { card.setAttribute('data-fx-stage', stage); }
	var head = document.createElement('div');
	head.className = 'video_fx_pedal_head';
	var led = document.createElement('span');
	led.className = 'video_fx_pedal_led';
	led.setAttribute('aria-hidden', 'true');
	var title = document.createElement('label');
	title.className = 'video_fx_pedal_title';
	title.setAttribute('for', 'music_video_fx_' + name + '_enabled');
	title.setAttribute('hint', musicVideoFxText(label));
	var box = document.createElement('input');
	box.type = 'checkbox';
	box.id = 'music_video_fx_' + name + '_enabled';
	box.setAttribute('data-fx-op', name);
	title.appendChild(box);
	title.appendChild(document.createTextNode(' ' + musicVideoFxText(label)));
	head.appendChild(led);
	head.appendChild(title);
	card.appendChild(head);
	var fields = document.createElement('div');
	fields.className = 'video_fx_pedal_fields';
	for (var i = 0; i < controls.length; i++) { fields.appendChild(musicVideoFxBuildControl(name, controls[i])); }
	card.appendChild(fields);
	var foot = document.createElement('button');
	foot.type = 'button';
	foot.className = 'video_fx_pedal_foot video_fx_pedal_stomp';
	foot.setAttribute('aria-label', musicVideoFxText('Turn this pedal on or off'));
	foot.setAttribute('hint', musicVideoFxText('Turn this pedal on or off'));
	for (var j = 0; j < 4; j++) { foot.appendChild(document.createElement('span')); }
	card.appendChild(foot);
	return card;
}

// Green screen's card is static, but its new `spill` control is not: append it
// to that card's existing fields row, idempotently.
function musicVideoFxBuildSpill() {
	var box = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_fx_greenscreen_enabled') : document.getElementById('music_video_fx_greenscreen_enabled'));
	if (!box || (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_fx_greenscreen_spill') : document.getElementById('music_video_fx_greenscreen_spill'))) { return; }
	var node = box;
	while (node && node.nodeType === 1 && (' ' + node.className + ' ').indexOf(' video_fx_pedal ') < 0) { node = node.parentNode; }
	if (!node || node.nodeType !== 1) { return; }
	var fields = node.querySelector ? node.querySelector('.video_fx_pedal_fields') : null;
	if (!fields) {
		fields = document.createElement('div');
		fields.className = 'video_fx_pedal_fields';
		var foot = node.querySelector ? node.querySelector('.video_fx_pedal_foot') : null;
		if (foot) { node.insertBefore(fields, foot); } else { node.appendChild(fields); }
	}
	fields.appendChild(musicVideoFxBuildControl('greenscreen', { key: 'spill', label: 'Spill', type: 'number', min: 0, max: 100, step: 1 }));
}

// Idempotent: the drawer HTML can arrive after the first paint, so this runs on
// every paint and adds only the cards (and the spill control) not yet present.
function musicVideoFxBuildNew() {
	var rack = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_fx') : document.getElementById('music_video_fx'));
	if (!rack) { return; }
	var spec = musicVideoFxNewSpec();
	var apply = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_fx_apply') : document.getElementById('music_video_fx_apply'));
	for (var i = 0; i < spec.length; i++) {
		var s = spec[i];
		if (document.getElementById('music_video_fx_' + s.name + '_enabled')) { continue; }
		var card = musicVideoFxBuildCard(s.name, s.label, s.stage, s.controls || []);
		if (apply && apply.parentNode === rack) { rack.insertBefore(card, apply); }
		else { rack.appendChild(card); }
	}
	musicVideoFxBuildSpill();
}

// Give every card the same controls the static markup does not author: the drag
// grip, the up/down arrows, and a stomp foot that is a real button. Idempotent,
// so a re-paint never doubles a control.
function musicVideoFxDecorate() {
	var cards = document.querySelectorAll('#music_video_fx .video_fx_pedal[data-fx-pedal]');
	for (var i = 0; i < cards.length; i++) {
		var card = cards[i];
		var head = card.querySelector('.video_fx_pedal_head');
		if (head && !head.querySelector('.video_fx_pedal_grip')) {
			var grip = document.createElement('span');
			grip.className = 'video_fx_pedal_grip';
			grip.setAttribute('aria-hidden', 'true');
			grip.setAttribute('hint', musicVideoFxText('Drag to reorder'));
			head.insertBefore(grip, head.firstChild);
		}
		if (head && !head.querySelector('.video_fx_pedal_move')) {
			var move = document.createElement('span');
			move.className = 'video_fx_pedal_move';
			move.appendChild(musicVideoFxMoveButton('up', 'Move this pedal up'));
			move.appendChild(musicVideoFxMoveButton('down', 'Move this pedal down'));
			head.appendChild(move);
		}
		var foot = card.querySelector('.video_fx_pedal_foot');
		if (foot && foot.tagName != 'BUTTON') {
			var btn = document.createElement('button');
			btn.type = 'button';
			btn.className = 'video_fx_pedal_foot video_fx_pedal_stomp';
			while (foot.firstChild) { btn.appendChild(foot.firstChild); }
			if (!btn.firstChild) { for (var g = 0; g < 4; g++) { btn.appendChild(document.createElement('span')); } }
			foot.parentNode.replaceChild(btn, foot);
			foot = btn;
		}
		if (foot) {
			foot.removeAttribute('aria-hidden');
			foot.setAttribute('aria-label', musicVideoFxText('Turn this pedal on or off'));
			foot.setAttribute('hint', musicVideoFxText('Turn this pedal on or off'));
		}
	}
}

function musicVideoFxMoveButton(dir, label) {
	var btn = document.createElement('button');
	btn.type = 'button';
	btn.setAttribute('data-fx-move', dir);
	btn.setAttribute('aria-label', musicVideoFxText(label));
	btn.setAttribute('hint', musicVideoFxText(label));
	btn.appendChild(document.createTextNode(dir == 'up' ? '\u25b2' : '\u25bc'));
	return btn;
}

// Put the cards in `fx.order` and keep Apply last. appendChild moves an
// existing node, so this is a stable reorder, not a rebuild.
function musicVideoFxOrderDom() {
	var rack = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_fx') : document.getElementById('music_video_fx'));
	if (!rack) { return; }
	var fx = music_video.fx || musicVideoFxClamp({});
	var order = fx.order || musicVideoFxOrder([]);
	var apply = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_fx_apply') : document.getElementById('music_video_fx_apply'));
	for (var i = 0; i < order.length; i++) {
		var card = rack.querySelector('.video_fx_pedal[data-fx-pedal="' + order[i] + '"]');
		if (card) { rack.appendChild(card); }
	}
	if (apply && apply.parentNode === rack) { rack.appendChild(apply); }
}

// Up is dead on the first card and Down on the last.
function musicVideoFxMoveState() {
	var cards = document.querySelectorAll('#music_video_fx .video_fx_pedal[data-fx-pedal]');
	for (var i = 0; i < cards.length; i++) {
		var up = cards[i].querySelector('[data-fx-move="up"]');
		var down = cards[i].querySelector('[data-fx-move="down"]');
		if (up) { up.disabled = (i === 0); }
		if (down) { down.disabled = (i === cards.length - 1); }
	}
}

// Drag-to-reorder on the grip. jQuery UI is on the Music page; the guard keeps
// a re-paint from wrapping the rack a second time.
function musicVideoFxSortable() {
	var rack = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_fx') : document.getElementById('music_video_fx'));
	if (!rack || typeof $ == 'undefined' || !$.fn || !$.fn.sortable) { return; }
	var $rack = $(rack);
	if ($rack.hasClass('ui-sortable')) { return; }
	$rack.sortable({
		items: '> .video_fx_pedal',
		handle: '.video_fx_pedal_grip',
		cancel: 'input, select, textarea, button, input[type="checkbox"], .video_fx_pedal_foot',
		axis: 'y',
		update: musicVideoFxSorted,
		stop: musicVideoFxSorted
	});
}

// A drag changed the DOM order: read it back, normalise Apply to the end, and
// save/re-plan on the same path a control change uses.
function musicVideoFxSorted() {
	musicVideoFxRead();
	musicVideoFxOrderDom();
	musicVideoFxMoveState();
	musicVideoSave();
	musicVideoEngineReplan();
}

// The enhancement preset's remaster chain, in the engine's natural units and
// applied in order: color_balance shapes the shadows/mids/highlights, contrast
// and saturation deepen and enrich, sharpen adds detail, then grain and a
// vignette give a filmic finish. It cannot invent resolution, but this is a real
// tonal remaster rather than a single filter. The Sharpness slider scales the
// unsharp amount; each preset has its own weight so Cinema stays softer than HD.
function musicVideoEnhanceInserts() {
	var p = music_video.preset || 'off';
	var slider = Math.max(0, Math.min(100, music_video.sharpen || 0));
	var factor = (p === 'cinema') ? 0.4 : (p === 'hd' ? 0.7 : 0.6);
	var sharpen = Math.round(slider * factor);
	var ins = [];
	function cb(low, mid, high) { if (low || mid || high) { ins.push({ name: 'color_balance', bypass: 0, controls: { low: low, mid: mid, high: high } }); } }
	function contrast(amount) { if (amount) { ins.push({ name: 'contrast', bypass: 0, controls: { amount: amount, pivot: 128 } }); } }
	function sat(amount) { if (amount) { ins.push({ name: 'saturation', bypass: 0, controls: { amount: amount } }); } }
	function sharp(amount) { if (amount) { ins.push({ name: 'sharpen', bypass: 0, controls: { amount: amount } }); } }
	function grain(amount) { if (amount) { ins.push({ name: 'grain', bypass: 0, controls: { amount: amount } }); } }
	function vig(amount, radius) { if (amount) { ins.push({ name: 'vignette', bypass: 0, controls: { amount: amount, radius: radius } }); } }
	if (p === 'clean') { cb(-4, 2, 6); contrast(6); sat(4); sharp(sharpen || 18); }
	else if (p === 'hd') { cb(-8, 3, 10); contrast(10); sat(8); sharp(sharpen || 32); grain(2); }
	else if (p === 'cinema') { cb(-12, 4, 14); contrast(14); sat(10); sharp(sharpen || 24); grain(5); vig(12, 60); }
	else if (p === 'custom') { cb(-4, 2, 6); contrast(5); sat(3); sharp(sharpen); }
	else if (sharpen) { sharp(sharpen); }
	return ins;
}

// True when any video pedal, or the enhancement preset, is on.
//
// Compatibility leaves the engine off for a file the browser plays whole, so a
// pedal would look like it did nothing there. A file with effects on is sent
// through the engine's muted picture while #video keeps the sound; with every
// pedal off the browser path is untouched.
function musicVideoFxActive() {
	if (music_video.preset && music_video.preset != 'off') { return true; }
	if ((music_video.sharpen || 0) > 0) { return true; }
	return musicVideoPedalActive();
}

// True when a video pedal is on. The enhancement preset and Sharpness are not
// here: the browser applies its own CSS/SVG chain for those, so a playable file
// keeps the browser picture. Only a pedal (which the browser cannot apply) or
// an engine-only container starts the engine.
function musicVideoPedalActive() {
	var fx = music_video.fx;
	if (!fx || !fx.enabled) { return false; }
	for (var name in fx.enabled) {
		if (!Object.prototype.hasOwnProperty.call(fx.enabled, name)) { continue; }
		if (fx.enabled[name]) { return true; }
	}
	return false;
}

// The plan extras the route merges into the engine plan. Each pedal has its own
// emitter, and the emitters run in `fx.order`, so moving a card changes the
// order the engine applies the chain. Only an enabled op is emitted, and both
// stages are always named so an empty rack clears the old chain on a live
// replan. The preset's remaster chain keeps the grade/look pedals' spot (right
// after lut), so a rack with no custom order emits exactly as it did before.
function musicVideoFxPlan() {
	var fx = music_video.fx || musicVideoFxClamp({});
	var v = fx.values || {};
	var e = fx.enabled || {};
	var inserts = [];
	var emitters = {
		greenscreen: function() {
			var fill = musicVideoFxHex(v.greenscreen.fill, [0, 0, 0]);
			inserts.push({ name: 'chroma_key', bypass: 0, controls: {
				hue: (v.greenscreen.key === 'blue') ? 240 : 120,
				tolerance: v.greenscreen.tolerance,
				softness: 10, min_sat: 20, spill: v.greenscreen.spill || 0,
				fill_r: fill[0], fill_g: fill[1], fill_b: fill[2]
			} });
		},
		lift_gamma_gain: function() { inserts.push({ name: 'lift_gamma_gain', bypass: 0, controls: {
			lift: v.lift_gamma_gain.lift, gamma: v.lift_gamma_gain.gamma, gain: v.lift_gamma_gain.gain,
			temperature: v.lift_gamma_gain.temperature, tint: v.lift_gamma_gain.tint
		} }); },
		duotone: function() {
			var ds = musicVideoFxHex(v.duotone.shadow, [32, 48, 96]);
			var dh = musicVideoFxHex(v.duotone.highlight, [240, 176, 112]);
			inserts.push({ name: 'duotone', bypass: 0, controls: {
				shadow_r: ds[0], shadow_g: ds[1], shadow_b: ds[2],
				highlight_r: dh[0], highlight_g: dh[1], highlight_b: dh[2],
				mix: v.duotone.mix
			} });
		},
		lut: function() {
			var lut = { name: 'lut', bypass: 0, controls: { preset: v.lut.preset, amount: v.lut.amount } };
			if (v.lut.file) { lut.file = v.lut.file; }
			inserts.push(lut);
		},
		bloom: function() { inserts.push({ name: 'bloom', bypass: 0, controls: {
			threshold: v.bloom.threshold, radius: v.bloom.radius, amount: v.bloom.amount, tint: v.bloom.tint
		} }); },
		lens_distortion: function() { inserts.push({ name: 'lens_distortion', bypass: 0, controls: { amount: v.lens_distortion.amount } }); },
		chromatic_aberration: function() { inserts.push({ name: 'chromatic_aberration', bypass: 0, controls: { amount: v.chromatic_aberration.amount } }); },
		gaussian_blur: function() { inserts.push({ name: 'gaussian_blur', bypass: 0, controls: { radius: v.gaussian_blur.radius } }); },
		kawase_blur: function() { inserts.push({ name: 'kawase_blur', bypass: 0, controls: { radius: v.kawase_blur.radius } }); },
		motion_blur: function() { inserts.push({ name: 'motion_blur', bypass: 0, controls: { angle: v.motion_blur.angle, distance: v.motion_blur.distance } }); },
		zoom_blur: function() { inserts.push({ name: 'zoom_blur', bypass: 0, controls: { amount: v.zoom_blur.amount, cx: v.zoom_blur.cx, cy: v.zoom_blur.cy } }); },
		unsharp: function() { inserts.push({ name: 'unsharp', bypass: 0, controls: { amount: v.unsharp.amount, radius: v.unsharp.radius } }); },
		film_grain: function() { inserts.push({ name: 'film_grain', bypass: 0, controls: { amount: v.film_grain.amount, size: v.film_grain.size } }); },
		glitch: function() { inserts.push({ name: 'glitch', bypass: 0, controls: { amount: v.glitch.amount, block: v.glitch.block } }); },
		crt: function() { inserts.push({ name: 'crt', bypass: 0, controls: {
			curvature: v.crt.curvature, scanlines: v.crt.scanlines, mask: v.crt.mask, jitter: v.crt.jitter
		} }); },
		pixelate: function() { inserts.push({ name: 'pixelate', bypass: 0, controls: { size: v.pixelate.size } }); },
		halftone: function() { inserts.push({ name: 'halftone', bypass: 0, controls: { size: v.halftone.size, mix: v.halftone.mix } }); },
		transform: function() { inserts.push({ name: 'transform', bypass: 0, controls: {
			x: v.transform.x, y: v.transform.y, zoom: v.transform.zoom, rotate: v.transform.rotate,
			anchor_x: v.transform.anchor_x, anchor_y: v.transform.anchor_y
		} }); },
		perspective: function() { inserts.push({ name: 'perspective', bypass: 0, controls: {
			tl_x: v.perspective.tl_x, tl_y: v.perspective.tl_y, tr_x: v.perspective.tr_x, tr_y: v.perspective.tr_y,
			bl_x: v.perspective.bl_x, bl_y: v.perspective.bl_y, br_x: v.perspective.br_x, br_y: v.perspective.br_y
		} }); },
		shape_mask: function() { inserts.push({ name: 'shape_mask', bypass: 0, controls: {
			shape: v.shape_mask.shape, x: v.shape_mask.x, y: v.shape_mask.y,
			width: v.shape_mask.width, height: v.shape_mask.height,
			feather: v.shape_mask.feather, invert: v.shape_mask.invert
		} }); },
		trails: function() { inserts.push({ name: 'trails', bypass: 0, controls: {
			count: v.trails.count, decay: v.trails.decay, mix: v.trails.mix
		} }); },
		cartoon: function() { inserts.push({ name: 'cartoon', bypass: 0, controls: { levels: v.cartoon.levels, edge: v.cartoon.edge, threshold: v.cartoon.threshold } }); },
		brightness: function() { inserts.push({ name: 'brightness', bypass: 0, controls: { level: v.brightness.level } }); },
		contrast: function() { if (e.contrast) { inserts.push({ name: 'contrast', bypass: 0, controls: { amount: v.contrast.amount, pivot: 128 } }); } },
		// Black-and-white first, so a sepia or colourize stage can tint the grey
		// picture rather than the other way round.
		blackwhite: function() { if (e.blackwhite) { inserts.push({ name: 'grayscale', bypass: 0, controls: {} }); } },
		sepia: function() { if (e.sepia) { inserts.push({ name: 'sepia', bypass: 0, controls: { mix: v.sepia.mix } }); } },
		colourize: function() { if (e.colourize) { inserts.push({ name: 'colourize', bypass: 0, controls: { strength: v.colourize.strength } }); } }
	};
	var geometry = [];
	emitters.crop = function() { if (e.crop) { geometry.push({ name: 'crop', controls: { x: v.crop.x, y: v.crop.y, width: v.crop.width || 1, height: v.crop.height || 1 } }); } };
	emitters.scale = function() { if (e.scale) { geometry.push({ name: 'scale', controls: { width: v.scale.width || 1, height: v.scale.height || 1, mode: v.scale.mode } }); } };
	emitters.rotate = function() { if (e.rotate) { geometry.push({ name: 'rotate', controls: { turns: v.rotate.turns } }); } };
	var order = fx.order || musicVideoFxOrder([]);
	for (var i = 0; i < order.length; i++) {
		var name = order[i];
		if (e[name] && typeof emitters[name] == 'function') { emitters[name](); }
		if (name == 'lut') {
			var enh = (typeof musicVideoEnhanceInserts == 'function') ? musicVideoEnhanceInserts() : [];
			for (var j = 0; j < enh.length; j++) { inserts.push(enh[j]); }
		}
	}
	// Always name both stages, even when empty: a live replan merges key by key,
	// so an empty array is how turning every pedal (or the whole geometry rack)
	// off clears the previous chain instead of leaving it on the picture.
	return { inserts: inserts, geometry: { ops: geometry } };
}

// Read the rack's inputs back into the setting's shape. The controls carry the
// defaults, so an unparsed value is clamped to a usable one.
function musicVideoFxRead() {
	var fx = music_video.fx || (music_video.fx = musicVideoFxClamp({}));
	// A drag or an arrow click changes the cards' DOM order; read it back so the
	// saved setting and the plan follow the same sequence the person sees.
	var cards = document.querySelectorAll('#music_video_fx .video_fx_pedal[data-fx-pedal]');
	if (cards.length) {
		var order = [];
		for (var c = 0; c < cards.length; c++) {
			var dn = cards[c].getAttribute('data-fx-pedal');
			if (dn) { order.push(dn); }
		}
		if (order.length) { fx.order = order; }
	}
	for (var i = 0; i < music_video_fx_names.length; i++) {
		var name = music_video_fx_names[i];
		var box = document.getElementById('music_video_fx_' + name + '_enabled');
		if (box) { fx.enabled[name] = !!box.checked; }
		var def = music_video_fx_defaults[name];
		for (var k in def) {
			if (!Object.prototype.hasOwnProperty.call(def, k)) { continue; }
			var input = document.getElementById('music_video_fx_' + name + '_' + k);
			if (!input) { continue; }
			fx.values[name][k] = input.value;
		}
	}
	music_video.fx = musicVideoFxClamp(fx);
}

function musicVideoFxPaint() {
	var fx = music_video.fx || musicVideoFxClamp({});
	// The drawer's newer pedals are markup built on first paint; an existing
	// card makes this a no-op, and it never calls back into paint.
	musicVideoFxBuildNew();
	for (var i = 0; i < music_video_fx_names.length; i++) {
		var name = music_video_fx_names[i];
		var box = document.getElementById('music_video_fx_' + name + '_enabled');
		if (box) { box.checked = !!fx.enabled[name]; }
		var def = music_video_fx_defaults[name];
		for (var k in def) {
			if (!Object.prototype.hasOwnProperty.call(def, k)) { continue; }
			var input = document.getElementById('music_video_fx_' + name + '_' + k);
			if (input) { input.value = fx.values[name][k]; }
		}
	}
	// The built cards, the drag grip and the arrows arrive here; reorder the DOM
	// to the saved/read order and keep Apply last.
	musicVideoFxDecorate();
	musicVideoFxOrderDom();
	musicVideoFxMoveState();
	musicVideoFxSortable();
}

// Carry a changed plan (the FX rack, the enhancement preset or Sharpness) onto
// the running engine picture without a gap. When the run is live and its socket
// is open, the route rebuilds the filter chain on the same decoder/encoder and
// SourceBuffer, so the picture keeps playing and answers `replanned`. Only when
// there is no live run to update in place does the old full restart happen, and
// then to the same second (start_at). Only this machine's picture replans; a
// remote program is unchanged. Nothing happens on the browser path.
function musicVideoEngineReplan() {
	if (typeof music_video_mse == 'undefined'
		|| !tree || !tree.songs || !tree.songs[0] || tree.songs[0].type != 'video') { return; }
	var m = music_video_mse;
	// A pedal switched on while the browser still owns the picture has no run to
	// re-plan: start the engine here, at the same second, so the pedal is real.
	if (!m.active && (typeof musicVideoPedalActive == 'function') && musicVideoPedalActive()) {
		var at = 0;
		try { at = (musicVideoClockEl() || {}).currentTime || 0; } catch (e) {}
		if (at) { tree.sound.start_at = at; }
		musicVideoMseStart();
		return;
	}
	if (!m.active) { return; }
	var ws = m.ws;
	// A started run on an open socket can take the change in place. The route
	// needs the live playhead too: if it must rebind the output size, it resumes
	// at this second instead of rewinding to the run's start.
	if (m.started && ws && ws.readyState == 1) {
		var plan = (typeof musicVideoFxPlan == 'function') ? musicVideoFxPlan() : null;
		if (!plan) { plan = {}; }
		var at = 0;
		try { at = (musicVideoClockEl() || {}).currentTime || 0; } catch (e) {}
		plan.time = at;
		musicVideoMseControl('replan', plan);
		return;
	}
	// No live run to update: the old fallback still restarts the picture, so a
	// changed plan lands even while the socket is reconnecting.
	var at = 0;
	try { at = (musicVideoClockEl() || {}).currentTime || 0; } catch (e) {}
	if (at) { tree.sound.start_at = at; }
	musicVideoMseStop();
	musicVideoMseStart();
}

// Apply the rack: save it, then re-plan the running engine.
function musicVideoFxApply() {
	musicVideoFxRead();
	musicVideoSave();
	musicVideoEngineReplan();
}

// The containers the browser cannot demux at all: AVI, MPEG, MPEG-TS, FLV, ASF/
// WMV, Ogg video, MPEG-2 elementary/program streams and VOB. Matroska is not
// here because the browser plays some MKV files whole (H.264/AAC), so the probe
// decides those; 3GP/3G2 and QuickTime are the MP4 family and may play, so the
// probe decides them too. These engine-only rows are blanked off #video before
// the probe (so its load error cannot tear down the overlay) and hidden under
// the Browser selector.
function musicEngineOnlyFile(name) {
	return /\.(?:avi|mpg|mpeg|ts|m2ts|mts|flv|asf|wmv|ogv|m2v|vob)$/i.test(String(name || ''));
}

// With the Local Video Engine selector on Browser those containers cannot play
// here, so their rows are hidden from the list until another mode is chosen.
// Matroska stays: a browser that plays it whole keeps it, and a browser that
// cannot will simply not start the engine in Browser mode (the probe stops).
function musicEngineRowsApply() {
	var hide = (music_video.local_engine || 'compat') == 'browser';
	musicPick('#music_files .music_file').each(function() {
		if (!musicEngineOnlyFile($(this).attr('file'))) { return; }
		if (hide) { $(this).attr('engine_only', 'hidden').hide(); }
		else { $(this).removeAttr('engine_only').show(); }
	});
}

async function musicVideoLoad() {
	var el = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_data') : document.getElementById('music_video_data'));
	// The hidden attributes are the shell's copy of the setting; a shell can be
	// older than a saved change, so ask the route for the current value first.
	// The attributes stay the fallback for a relayed render or an older server.
	var v = null;
	try {
		var fresh = await $.ajax({ url: '/music/video/outputs', type: 'GET', dataType: 'json', cache: false });
		if (fresh && fresh.settings && typeof fresh.settings === 'object') {
			v = fresh.settings;
			if (fresh.mvo) { music_video.mvo = fresh.mvo; }
			if (fresh.me !== undefined) { music_video.me = (fresh.me === 0 || fresh.me === 'off' || fresh.me === false) ? 0 : 1; }
		}
	}
	catch (e) { v = null; }
	if (!v) {
		if (!el) { return; }
		v = {
			preset: el.getAttribute('preset'),
			sharpen: el.getAttribute('sharpen'),
			quality: el.getAttribute('quality'),
			fps: el.getAttribute('fps'),
			remote_engine: el.getAttribute('remote_engine'),
			local_engine: el.getAttribute('local_engine'),
			local_audio: el.getAttribute('local_audio'),
			me: el.getAttribute('me'),
			fx: el.getAttribute('fx')
		};
	}
	musicVideoSet(v);
	musicVideoPaint();
	musicVideoEnhanceApply();
	musicAudioFxLoad();
}

function musicVideoPaint() {
	musicPick('#music_video_presets .music_video_preset').each(function() {
		$(this).attr('state', $(this).attr('data-preset') == music_video.preset ? 'on' : 'off');
	});
	musicPick('#music_video_sharpen').val(music_video.sharpen);
	musicPick('#music_video_sharpen_value').text(Math.round(music_video.sharpen) + '%');
	musicPick('#music_video_quality').val(music_video.quality);
	musicPick('#music_video_fps').val(String(music_video.fps));
	musicPick('#music_video_remote_engine').val(music_video.remote_engine ? 'engine' : 'pump');
	musicPick('#music_video_local_engine').val(music_video.local_engine || 'compat');
	musicPick('#music_video_local_audio').val(music_video.local_audio || 'browser');
	// the TV boxes: Me's own screen and every peer's
	musicPick('#music_audio_output .music_output_box').each(function() {
		var key = $(this).attr('value');
		if (key == 'me') {
			$(this).find('.music_video_output_select').attr('state', music_video.me ? 'on' : 'off');
			return;
		}
		var m = musicVideoMachineByKey(key);
		if (m) {
			var on = m.enabled ? 'on' : 'off';
			$(this).find('.music_video_output_select').attr('state', on);
			// The cap is a preference, not a picture: it stays on screen for
			// every peer, greyed by state="off" when that peer's video is off.
			var sel = $(this).find('.music_video_quality_select');
			sel.val(musicVideoCapFor(m)).attr('state', on);
			var qstate = $(this).find('.music_video_quality_state');
			qstate.text(musicVideoQualityStateText(m)).attr('state', on);
		}
	});
	musicVideoStatusPaint();
	musicEngineRowsApply();
	musicVideoFxPaint();
}

function musicVideoMachineByKey(key) {
	var found = null;
	$.each(music_video_machines, function(i, m) { if (m && m.key === key) { found = m; return false; } });
	return found;
}

function musicVideoCapFor(m) {
	var cap = (m && m.cap) || 'auto';
	return /^(auto|high|medium|low|lowest)$/.test(cap) ? cap : 'auto';
}

// An mvo entry keeps the legacy 'on'/'off' string while the cap is Auto, so an
// older reader still understands this peer; a real cap needs the object.
function musicVideoOutputEntry(on, cap) {
	cap = /^(auto|high|medium|low|lowest)$/.test(cap || '') ? cap : 'auto';
	return cap === 'auto' ? (on ? 'on' : 'off') : { on: on ? 1 : 0, cap: cap };
}

function musicVideoQualityLabel(name) {
	return { high: 'High', medium: 'Medium', low: 'Low', lowest: 'Lowest' }[name] || name || '';
}

// "Auto -> Medium" for this machine; the forcing peer is named in the status.
function musicVideoQualityStateText(m) {
	var qs = music_video.quality_state;
	if (!qs || !qs.tier) { return ''; }
	var t = function(s) {
		var v = (typeof jawnosT === 'function') ? jawnosT(s) : s;
		return (v === undefined || v === null || v === '') ? s : v;
	};
	var cap = musicVideoCapFor(m);
	var from = (cap === 'auto') ? t('Auto') : t(musicVideoQualityLabel(cap));
	var text = from + ' \u2192 ' + t(musicVideoQualityLabel(qs.tier));
	if (qs.forced_by) { text += ' (' + qs.forced_by + ' ' + t('is behind') + ')'; }
	return text;
}

function musicVideoEnabledMachines() {
	var out = [];
	$.each(music_video_machines, function(i, m) {
		if (m && m.key && m.enabled !== 0 && m.enabled !== false && m.enabled !== 'off') { out.push(m); }
	});
	return out;
}

function musicVideoEnabledKeys() {
	return $.map(musicVideoEnabledMachines(), function(m) { return m.key; });
}

function musicVideoSendRaw(obj) {
	var s = music_video_stream;
	if (!s.ws || s.ws.readyState != 1) { return; }
	try { s.ws.send(JSON.stringify(obj)); } catch (e) {}
}

function musicVideoOutputsSave() {
	// Merge, never replace: a machine that is offline while this save runs must
	// keep the choice it had, or it comes back on when it reconnects. The uuid is
	// written beside the stream key so a machine whose fqdn changes keeps its off.
	var mvo = $.extend({}, music_video.mvo || {});
	mvo.me = music_video.me ? 'on' : 'off';
	$.each(music_video_machines, function(i, m) {
		if (!m || !m.key) { return; }
		var on = m.enabled ? 1 : 0;
		var cap = musicVideoCapFor(m);
		mvo[m.key] = musicVideoOutputEntry(on, cap);
		if (m.uuid) { mvo[m.uuid] = musicVideoOutputEntry(on, cap); }
	});
	music_video.mvo = mvo;
	settingSetter({ app: 'music', setting: 'mvo', value: JSON.stringify(mvo) });
}

function musicVideoOutputsUpdate() {
	if (!music_video_stream.active) { return; }
	var keys = musicVideoEnabledKeys();
	if (!keys.length) { musicVideoRemoteStop(); return; }
	var caps = {};
	$.each(musicVideoEnabledMachines(), function(i, m) { caps[m.key] = musicVideoCapFor(m); });
	musicVideoSendRaw({ type: 'outputs', outputs: keys, caps: caps });
}

function musicVideoStatusPaint() {
	var el = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_status') : document.getElementById('music_video_status'));
	if (!el) { return; }
	var t = function(s) {
		var v = (typeof jawnosT === 'function') ? jawnosT(s) : s;
		return (v === undefined || v === null || v === '') ? s : v;
	};
	var machines = musicVideoEnabledMachines();
	if (!machines.length) { el.textContent = ''; return; }
	var parts = [];
	$.each(machines, function(i, m) {
		var state = music_video_peers[m.key] || 'connect';
		var word = state == 'ready' ? t('ready') : (state == 'error' ? t('failed') : (state == 'closed' ? t('closed') : t('waiting')));
		parts.push((m.label || m.key) + ' ' + word);
	});
	var line = t('Sending to') + ': ' + parts.join(', ');
	var qs = music_video.quality_state;
	if (qs && qs.tier) {
		var q = t(musicVideoQualityLabel(qs.tier));
		if (qs.forced_by) { q += ' (' + qs.forced_by + ' ' + t('is behind') + ')'; }
		line += ' \u2014 ' + t('Quality') + ': ' + q;
	}
	el.textContent = line;
}

function musicVideoSave() {
	clearTimeout(music_video_save_timer);
	music_video_save_timer = setTimeout(function() {
		musicSettingSave({
			app: 'music',
			setting: 'video',
			value: JSON.stringify({
				preset: music_video.preset,
				sharpen: music_video.sharpen,
				quality: music_video.quality,
				fps: music_video.fps,
				remote_engine: music_video.remote_engine ? 1 : 0,
				local_engine: music_video.local_engine || 'compat',
				local_audio: music_video.local_audio || 'browser',
				fx: music_video.fx || musicVideoFxClamp({})
			})
		});
	}, 250);
}

// ---- the audio-effects rack (the Audio drawer) ----------------------------
//
// Every pedal in the Studio audio contract is offered here, and the rack is
// sent to the route with the transport. The sliders are the contract's 0..100
// values (a dropdown's value is a whole index); musicAudioFxValue maps each to
// the natural unit the engine's param command takes.
var musicAudioFxIndices = {
	'reverb.model': 4,
	'amp.cabinet': 3,
	'autotune.key': 11,
	'autotune.scale': 3,
	'tremolo.shape': 2,
	'stereo_panner.shape': 2,
	'harmonizer.key': 11,
	'harmonizer.scale': 3,
	'harmonizer.degree': 6
};

function musicAudioFxValue(kind, control, value) {
	var key = String(kind || '') + '.' + String(control || '');
	var n = parseFloat(value);
	if (!isFinite(n)) { n = 0; }
	if (musicAudioFxIndices[key] !== undefined) {
		return Math.round(Math.max(0, Math.min(musicAudioFxIndices[key], n)));
	}
	var a = Math.max(0, Math.min(100, n)) / 100;
	switch (key) {
		case 'equalizer.low': case 'equalizer.mid': case 'equalizer.high':
		case 'amp.bass': case 'amp.mid': case 'amp.treble':
		case 'tone.bass': case 'tone.mid': case 'tone.treble':
			return -12 + a * 24;
		case 'limiter.ceiling': case 'maximizer.ceiling':
			return -24 + a * 24;
		case 'limiter.release': return 10 + a * 490;
		case 'compressor.thresh': return -60 + a * 60;
		case 'compressor.attack': return 1 + a * 199;
		case 'compressor.ratio': return 1 + a * 19;
		case 'compressor.release': return 50 + a * 950;
		case 'compressor.knee': return a * 24;
		case 'flanger.rate': case 'phaser.rate': return 0.05 + a * 4.95;
		case 'tremolo.rate': case 'stereo_panner.rate': return 0.1 + a * 19.9;
		case 'flanger.feedback': case 'phaser.feedback': case 'delay.feedback': return a * 0.9;
		case 'delay.time': return a * 1.5;
		case 'tone.gain': return a * 2;
		case 'de_esser.thresh': case 'gate.thresh': return -60 + a * 60;
		case 'gate.range': return -80 + a * 80;
		case 'de_esser.freq': return 4000 + a * 8000;
		case 'modulator.rate': case 'slider.rate': case 'wah.rate': case 'vibrato.rate':
			return 0.1 + a * 19.9;
		case 'chorus.rate': return 0.05 + a * 4.95;
		case 'pitch_shift.semitones': return Math.round(-24 + a * 48);
		case 'gate.attack': return 0.1 + a * 49.9;
		case 'gate.hold': return a * 500;
		case 'gate.release': return 20 + a * 980;
		case 'slider.duty': return 0.05 + a * 0.9;
		default: return a;
	}
}

// The rack in the engine's units, one entry per insert. The browser-only Stereo
// Widener is dropped (the engine's mono chain has no L/R pair).
function musicAudioFxState() {
	if (typeof music_audio_fx == 'undefined' || !Array.isArray(music_audio_fx)) { return []; }
	var out = [];
	for (var i = 0; i < music_audio_fx.length && out.length < 16; i++) {
		var insert = music_audio_fx[i];
		if (!insert || typeof insert.name != 'string' || insert.name == 'stereowidener') { continue; }
		var controls = {};
		var values = insert.values || {};
		for (var c in values) {
			if (!Object.prototype.hasOwnProperty.call(values, c)) { continue; }
			controls[c] = musicAudioFxValue(insert.name, c, values[c]);
		}
		out.push({ name: insert.name, bypass: insert.bypass ? 1 : 0, controls: controls });
	}
	return out;
}

var music_audio_fx_save_timer = 0;
function musicAudioFxSave() {
	clearTimeout(music_audio_fx_save_timer);
	music_audio_fx_save_timer = setTimeout(function() {
		musicSettingSave({ app: 'music', setting: 'audio_fx', value: JSON.stringify(music_audio_fx) });
	}, 250);
}

function musicAudioFxLoad() {
	var el = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_data') : document.getElementById('music_video_data'));
	var raw = el ? el.getAttribute('audio_fx') : '';
	var list = [];
	if (raw) { try { list = JSON.parse(raw); } catch (e) { list = []; } }
	music_audio_fx = Array.isArray(list) ? list.filter(function(x) { return x && typeof x.name == 'string'; }) : [];
	musicAudioFxPaint();
	musicRackApply();
}

// ---- the browser side of the same rack -------------------------------------
//
// Browser mode used to store the Audio drawer's rack and discard it: only the
// Audio engine path applied it. The Studio's insert builders (08_effects.js)
// are the browser side of the same contract, so the Music graph builds one
// insert per rack entry between the equalizer and the limiter. That file is a
// lazy script chunk, loaded the first time the rack has an effect on.
var music_rack_loading = false;

function musicRackActive() {
	if (typeof music_video !== 'undefined' && (music_video.local_audio || 'browser') == 'engine') { return false; }
	if (typeof music_audio_fx == 'undefined' || !Array.isArray(music_audio_fx)) { return false; }
	for (var i = 0; i < music_audio_fx.length; i++) {
		var insert = music_audio_fx[i];
		if (insert && typeof insert.name == 'string' && !insert.bypass) { return true; }
	}
	return false;
}

function musicRackShape() {
	if (typeof music_audio_fx == 'undefined' || !Array.isArray(music_audio_fx)) { return ''; }
	var names = [];
	for (var i = 0; i < music_audio_fx.length; i++) {
		var insert = music_audio_fx[i];
		if (insert && typeof insert.name == 'string') { names.push(insert.name); }
	}
	return names.join('|');
}

function musicRackEnsureLoaded(callback) {
	if (typeof studioEffectBuilder == 'function') { callback(); return; }
	if (typeof jawnosLoadApp != 'function' || music_rack_loading) { return; }
	music_rack_loading = true;
	jawnosLoadApp('music', function () {
		music_rack_loading = false;
		callback();
	});
}

function musicRackDispose(list) {
	for (var i = 0; i < list.length; i++) {
		var ins = list[i] && list[i].ins;
		if (!ins) { continue; }
		if (typeof ins.destroy == 'function') { try { ins.destroy(); } catch (e) {} }
		try { ins.input.disconnect(); } catch (e) {}
		try { ins.output.disconnect(); } catch (e) {}
	}
}

function musicRackApply(graphOnly) {
	var g = musicVisual;
	if (!g || !g.ctx || !g.rackIn || !g.rackOut) {
		if (!graphOnly && musicRackActive() && typeof musicAudioGraph == 'function') {
			try { musicAudioGraph(); } catch (e) {}
		}
		return;
	}
	if (!musicRackActive()) {
		if (g.rackShape !== '') {
			try { g.rackIn.disconnect(); } catch (e) {}
			musicRackDispose(g.rackInserts || []);
			g.rackInserts = [];
			g.rackShape = '';
			try { g.rackIn.connect(g.rackOut); } catch (e) {}
		}
		return;
	}
	if (typeof studioEffectBuilder != 'function') {
		// Pass the sound through until the shared builders arrive, then apply.
		if (g.rackShape !== 'pass') {
			try { g.rackIn.disconnect(); } catch (e) {}
			musicRackDispose(g.rackInserts || []);
			g.rackInserts = [];
			g.rackShape = 'pass';
			try { g.rackIn.connect(g.rackOut); } catch (e) {}
		}
		musicRackEnsureLoaded(function () { musicRackApply(true); });
		return;
	}
	var shape = musicRackShape();
	if (shape === g.rackShape && g.rackInserts) {
		// Same pedals in the same order: move the knobs and footswitches in
		// place. A slider drag must not rebuild the graph on every pixel.
		for (var i = 0; i < g.rackInserts.length; i++) {
			var dst = g.rackInserts[i];
			var src = (dst && dst.index !== undefined) ? music_audio_fx[dst.index] : null;
			if (!src || !dst || !dst.ins) { continue; }
			if (typeof dst.ins.setBypass == 'function') { dst.ins.setBypass(!!src.bypass); }
			var values = src.values || {};
			for (var control in values) {
				if (Object.prototype.hasOwnProperty.call(values, control) && typeof dst.ins.set == 'function') {
					dst.ins.set(control, values[control]);
				}
			}
		}
		return;
	}
	// The rack's shape changed: rebuild the chain between the two anchors.
	try { g.rackIn.disconnect(); } catch (e) {}
	musicRackDispose(g.rackInserts || []);
	var built = [];
	var prev = g.rackIn;
	for (var j = 0; j < music_audio_fx.length; j++) {
		var item = music_audio_fx[j];
		if (!item || typeof item.name != 'string') { continue; }
		var build = studioEffectBuilder(item.name);
		if (!build) { continue; }
		var ins = null;
		try { ins = build(g.ctx, item.name); } catch (e) { ins = null; }
		if (!ins || !ins.input || !ins.output) { continue; }
		prev.connect(ins.input);
		prev = ins.output;
		if (typeof ins.setBypass == 'function') { ins.setBypass(!!item.bypass); }
		var vals = item.values || {};
		for (var c in vals) {
			if (Object.prototype.hasOwnProperty.call(vals, c) && typeof ins.set == 'function') { ins.set(c, vals[c]); }
		}
		built.push({ name: item.name, ins: ins, index: j });
	}
	prev.connect(g.rackOut);
	g.rackInserts = built;
	g.rackShape = shape;
}

function musicAudioFxPaint() {
	var rack = musicPick('#music_audio_fx_rack');
	if (!rack.length) { return; }
	var cat = window.jawnos_music_audio_effects || {};
	var add = musicPick('#music_audio_fx_add');
	if (add.length && !add.attr('data-filled')) {
		var palette = window.jawnos_music_audio_palette || Object.keys(cat);
		$.each(palette, function(i, name) {
			if (name == 'stereowidener') { return; }
			var def = cat[name] || {};
			add.append($('<option></option>').attr('value', name).text(def.label || name));
		});
		add.attr('data-filled', 1);
	}
	rack.empty();
	$.each(music_audio_fx, function(i, insert) {
		var def = cat[insert.name] || {};
		var card = $('<div class="music_audio_fx_card"></div>').attr('data-fx-index', i);
		var head = $('<div class="music_audio_fx_head"></div>');
		var on = $('<label></label>');
		on.append($('<input type="checkbox">').attr('data-fx-bypass', i).attr('hint', jawnosT('Play or bypass this effect')).prop('checked', !insert.bypass));
		on.append(' ' + (def.label || insert.name));
		head.append(on);
		head.append($('<button type="button" class="music_audio_fx_remove" data-fx-remove="' + i + '" hint="' + jawnosT('Remove this effect from the rack') + '">&times;</button>'));
		card.append(head);
		var values = insert.values || {};
		$.each(def.controls || [], function(j, control) {
			var name = control.control;
			var value = values[name];
			if (value === undefined || value === null) { value = control.options ? 0 : 50; }
			var row = $('<div class="music_audio_fx_control"></div>');
			row.append($('<span></span>').attr('hint', jawnosT('Set this effect control')).text(control.label || name));
			if (control.options) {
				var sel = $('<select></select>').attr('data-fx-control', name).attr('data-fx-index', i);
				$.each(control.options, function(k, opt) {
					sel.append($('<option></option>').attr('value', k).text(opt));
				});
				sel.val(String(value));
				row.append(sel);
			}
			else {
				row.append($('<input type="range" min="0" max="100" step="1">')
					.attr('data-fx-control', name).attr('data-fx-index', i).val(value));
			}
			card.append(row);
		});
		rack.append(card);
	});
}

$(document).on('click', '#music_audio_fx_add_go', function() {
	var name = musicPick('#music_audio_fx_add').val();
	if (!name) { return; }
	music_audio_fx.push({ name: name, bypass: 0, values: {} });
	musicAudioFxSave();
	musicAudioFxPaint();
	try { musicRackApply(); } catch (e) {}
	try { if (typeof musicVideoGraphAttach == 'function') { musicVideoGraphAttach(); } } catch (e) {}
	try { musicVideoMseAudioFx(); } catch (e) {}
});

$(document).on('change', '#music_audio_fx_rack input[data-fx-bypass]', function() {
	var i = parseInt($(this).attr('data-fx-bypass'), 10);
	if (music_audio_fx[i]) { music_audio_fx[i].bypass = this.checked ? 0 : 1; }
	musicAudioFxSave();
	try { musicRackApply(); } catch (e) {}
	try { if (typeof musicVideoGraphAttach == 'function') { musicVideoGraphAttach(); } } catch (e) {}
	try { musicVideoMseAudioFx(); } catch (e) {}
});

$(document).on('input change', '#music_audio_fx_rack input[data-fx-control], #music_audio_fx_rack select[data-fx-control]', function() {
	var i = parseInt($(this).attr('data-fx-index'), 10);
	var control = $(this).attr('data-fx-control');
	var insert = music_audio_fx[i];
	if (!insert || !control) { return; }
	insert.values = insert.values || {};
	insert.values[control] = parseFloat(this.value);
	musicAudioFxSave();
	try { musicRackApply(); } catch (e) {}
	try { if (typeof musicVideoGraphAttach == 'function') { musicVideoGraphAttach(); } } catch (e) {}
	try { musicVideoMseAudioFx(); } catch (e) {}
});

$(document).on('click', '.music_audio_fx_remove', function() {
	var i = parseInt($(this).attr('data-fx-remove'), 10);
	if (isNaN(i)) { return; }
	music_audio_fx.splice(i, 1);
	musicAudioFxSave();
	musicAudioFxPaint();
	try { musicRackApply(); } catch (e) {}
	try { if (typeof musicVideoGraphAttach == 'function') { musicVideoGraphAttach(); } } catch (e) {}
	try { musicVideoMseAudioFx(); } catch (e) {}
});

function musicVideoFilterEnsure() {
	if ((typeof musicScopedEl == 'function' ? musicScopedEl('music_video_filter_svg') : document.getElementById('music_video_filter_svg'))) { return; }
	var ns = 'http://www.w3.org/2000/svg';
	var svg = document.createElementNS(ns, 'svg');
	svg.id = 'music_video_filter_svg';
	svg.setAttribute('width', '0');
	svg.setAttribute('height', '0');
	svg.setAttribute('aria-hidden', 'true');
	svg.style.position = 'absolute';
	svg.style.width = '0';
	svg.style.height = '0';
	svg.style.pointerEvents = 'none';
	var filter = document.createElementNS(ns, 'filter');
	filter.id = 'music_video_sharpen';
	filter.setAttribute('color-interpolation-filters', 'sRGB');
	filter.setAttribute('x', '0');
	filter.setAttribute('y', '0');
	filter.setAttribute('width', '100%');
	filter.setAttribute('height', '100%');
	var conv = document.createElementNS(ns, 'feConvolveMatrix');
	conv.id = 'music_video_sharpen_matrix';
	conv.setAttribute('order', '3');
	conv.setAttribute('preserveAlpha', 'true');
	conv.setAttribute('edgeMode', 'duplicate');
	conv.setAttribute('kernelMatrix', '0 0 0 0 1 0 0 0 0');
	filter.appendChild(conv);
	svg.appendChild(filter);
	(document.body || document.documentElement).appendChild(svg);
}

function musicVideoEnhanceValues() {
	var c = 1, s = 1, b = 1;
	if (music_video.preset == 'clean') { c = 1.04; s = 1.06; }
	else if (music_video.preset == 'hd') { c = 1.08; s = 1.14; b = 1.02; }
	else if (music_video.preset == 'cinema') { c = 1.12; s = 1.20; b = 1.02; }
	var k = Math.max(0, Math.min(0.45, (music_video.sharpen / 100) * 0.45));
	if (music_video.preset == 'off' && music_video.sharpen <= 0) { k = 0; }
	return { contrast: c, saturate: s, brightness: b, k: k };
}

function musicVideoEnhanceApplyValues(el, e) {
	if (!el) { return; }
	musicVideoFilterEnsure();
	var k = Math.max(0, Math.min(0.45, parseFloat(e && e.k) || 0));
	var m = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_sharpen_matrix') : document.getElementById('music_video_sharpen_matrix'));
	if (m) { m.setAttribute('kernelMatrix', [0, -k, 0, -k, 1 + 4 * k, -k, 0, -k, 0].join(' ')); }
	var c = parseFloat(e && e.contrast);
	var s = parseFloat(e && e.saturate);
	var b = parseFloat(e && e.brightness);
	el.style.setProperty('--music_video_contrast', isFinite(c) ? c : 1);
	el.style.setProperty('--music_video_saturate', isFinite(s) ? s : 1);
	el.style.setProperty('--music_video_brightness', isFinite(b) ? b : 1);
	if (k > 0 || (isFinite(c) && c != 1) || (isFinite(s) && s != 1) || (isFinite(b) && b != 1)) {
		el.classList.add('music_video_enhanced');
	} else {
		el.classList.remove('music_video_enhanced');
	}
	if (k > 0) { el.classList.add('music_video_sharp'); }
	else { el.classList.remove('music_video_sharp'); }
}

function musicVideoEnhanceApply(el) {
	el = el || (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	if (!el) { return; }
	if (el.id == 'video') {
		if (!(tree && tree.songs && tree.songs[0] && tree.songs[0].type == 'video')) {
			el.classList.remove('music_video_enhanced');
			return;
		}
	}
	musicVideoEnhanceApplyValues(el, musicVideoEnhanceValues());
	// a remote viewer follows a change to the preset or the slider live
	if (el.id == 'video' && music_video_stream.active) {
		musicVideoControl('enhance', { enhance: musicVideoEnhanceValues() });
	}
}

function musicVideoMachinesLoad(cb) {
	$.ajax({
		url: '/music/video/outputs',
		type: 'GET',
		dataType: 'json',
		cache: false,
		success: function(r) {
			music_video_machines = (r && r.machines) ? r.machines : [];
			if (r && r.mvo) { music_video.mvo = r.mvo; }
			if (r && r.me !== undefined) { music_video.me = (r.me === 0 || r.me === 'off' || r.me === false) ? 0 : 1; }
			// a start() call must not put an old saved setting back over a
			// change the person just made; only the init pass reads settings
			if (r && r.settings && !cb) { musicVideoSet(r.settings); musicVideoEnhanceApply(); }
			musicVideoPaint();
			if (cb) { cb(); }
		},
		error: function() { if (cb) { cb(); } }
	});
}

// ---- the native picture (desktop shell) -----------------------------------
// The shell can stack a native GStreamer window behind this page (a picture
// hole in a fullscreen) or above it (thumbnail and theatre). Local playback
// asks the engine for it on the browser-sound path: when the browser keeps the
// sound and the engine would only supply the muted picture, a native start
// names a sink port instead of relaying MSE bytes. This page then places the
// shell's window and follows the Music window as it moves, resizes or changes
// dress. A browser, a remote view, an engine-primary run, or a shell that
// refuses `show` keeps the MSE overlay below. `musicNativeVideoTest` remains
// the manual entry point that measures the modes without the handshake.
var MUSIC_NATIVE_REPLY_MS = 2000;
var MUSIC_NATIVE_TICK_MS = 250;
var MUSIC_NATIVE_STATE_MS = 3000;
var MUSIC_NATIVE_CAPTION_MS = 250;

var music_native_video = {
	showing: false, pending: false, suspended: false, denied: false,
	port: 0, stream: '', token: '', mode: '', behind: false, rect_key: '', raf: 0, timer: null,
	last_at: 0, armed: false, wind: null, wind_el: null,
	replies: {}, result_prev: null, result_hooked: false, seq: 0, show_token: 0,
	state_seq: 0, state_timer: null, last_error: '', failed_mse: false,
	audio_engine: false, clock: null,
	caption_timer: null, caption_key: '', caption_rect: null
};

function musicNativeVideoAvailable() {
	return !!(window.JawnDesktop && window.JawnDesktop.videoHost
		&& window.JawnDesktop.videoHost.native);
}

// A remote Music window is another machine's room: its picture stays where
// that room renders it, never in this shell's native child.
function musicNativeVideoLocal() {
	return !(typeof musicRemoteTarget == 'function' && musicRemoteTarget());
}

// The shell can draw a caption line over its native picture (the video_native
// `caption` op). When it says so, this page may keep the native picture while
// subtitles are on; an older shell without the flag keeps the MSE fallback so
// the browser's own text track stays visible.
function musicNativeVideoCaptionsSupported() {
	return !!(window.JawnDesktop && window.JawnDesktop.videoHost
		&& window.JawnDesktop.videoHost.captions);
}

// The native child draws the picture, so the page's own caption layer is the
// only one that can stay above it unless the shell paints it. Browser text
// tracks are painted on #video, which the native path hides; without the shell
// caption op the safe answer is still to keep this run on MSE.
function musicNativeVideoCaptionsOn() {
	if (typeof musicSubtitleMode == 'function' && musicSubtitleMode() !== 'none') { return true; }
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	var els = [];
	var v = (typeof musicMediaEl == 'function') ? musicMediaEl() : document.getElementById('video');
	if (v) { els.push(v); }
	// The engine-primary overlay is the element that would carry a text track.
	if (m && m.primary && m.overlay && m.overlay !== v) { els.push(m.overlay); }
	for (var e = 0; e < els.length; e++) {
		var tracks = els[e] && els[e].textTracks;
		if (!tracks) { continue; }
		for (var i = 0; i < tracks.length; i++) {
			if (tracks[i] && tracks[i].mode === 'showing') { return true; }
		}
	}
	return false;
}

// A paused native run has no timeupdate and no musicVideoMseSync to notice a
// subtitle toggle, so the change handler calls this directly. The native host
// cannot paint the browser text track; leave it for the MSE relay.
function musicNativeVideoCaptionCheck() {
	var nv = music_native_video;
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	if (!m || !m.active || !m.native) { return false; }
	if (!musicNativeVideoCaptionsOn()) {
		// Subtitles were turned off: clear the shell's line, but stay native.
		if (nv.caption_timer || nv.caption_key) { musicNativeVideoCaptionSync(true); }
		return false;
	}
	if (!musicNativeVideoCaptionsSupported()) {
		// Older shell: no caption op, so the browser track must come back.
		musicNativeVideoFallback();
		return true;
	}
	if (nv.showing) { musicNativeVideoCaptionStart(); }
	musicNativeVideoCaptionSync(true);
	return true;
}

// The line the shell should paint: the active cue of a showing browser text
// track, else the parsed sidecar the engine-only path already draws. The native
// master clock is the presented second when it exists; the parked #video is
// never the clock for a native picture.
function musicNativeVideoCaptionText() {
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	var at = (typeof musicNativeVideoClockTime == 'function')
		? musicNativeVideoClockTime() : 0;
	if (typeof musicSubtitleNow == 'function') {
		at = musicSubtitleNow({ currentTime: at });
	}
	var text = '';
	var els = [];
	var v = (typeof musicMediaEl == 'function') ? musicMediaEl() : document.getElementById('video');
	if (v) { els.push(v); }
	if (m && m.overlay && m.overlay !== v) { els.push(m.overlay); }
	for (var e = 0; e < els.length && !text; e++) {
		var tracks = els[e] && els[e].textTracks;
		if (!tracks) { continue; }
		for (var t = 0; t < tracks.length && !text; t++) {
			var track = tracks[t];
			if (!track || track.mode !== 'showing') { continue; }
			var cues = track.cues || [];
			for (var i = 0; i < cues.length; i++) {
				if (cues[i].startTime <= at && cues[i].endTime >= at) {
					text = cues[i].text || '';
					break;
				}
			}
		}
	}
	if (!text && typeof musicSubtitle != 'undefined' && musicSubtitle
		&& musicSubtitle.cues && musicSubtitle.cues.length
		&& typeof musicSubtitleCueAt == 'function') {
		text = musicSubtitleCueAt(musicSubtitle.cues, at) || '';
	}
	return String(text || '')
		.replace(/<[^>]*>/g, '')
		.replace(/&nbsp;/g, ' ')
		.replace(/\r\n?/g, '\n')
		.replace(/[ \t]+$/gm, '')
		.trim();
}

// The shell owns the glyphs, so this is its wrap box, not a DOM caption. The
// thumbnail sits at the foot of #video; the theatre and fullscreen sit above
// the player bar, and fullscreen spans the whole width. The font follows the
// box width, as the page's own overlay does.
function musicNativeVideoCaptionBox(mode, text) {
	var picture = musicNativeVideoRect(mode);
	if (!musicNativeVideoRectUsable(picture)) { return null; }
	var lines = String(text || '').split('\n').length || 1;
	var px = Math.max(11, Math.min(34, Math.round(picture.width * 0.032)));
	var width, x, margin;
	if (mode === 'fullscreen') {
		width = picture.width;
		x = picture.x;
		margin = Math.round(px * 0.7);
	}
	else {
		width = Math.max(1, Math.round(picture.width * 0.90));
		x = picture.x + Math.round((picture.width - width) / 2);
		margin = Math.round(Math.max(8, Math.min(24, picture.height * 0.03)));
	}
	var height = Math.max(Math.round(px * 1.6),
		Math.min(Math.round(picture.height * 0.5),
			Math.round(lines * px * 1.35 + px * 0.6)));
	var bottom = picture.y + picture.height;
	if (mode !== 'thumbnail' && typeof musicPick == 'function') {
		var bar = musicPick('#music .media_controls.music_player_bar')[0];
		if (bar && typeof bar.getBoundingClientRect == 'function') {
			var br = bar.getBoundingClientRect();
			if (br.top > picture.y && br.top < bottom) { bottom = br.top; }
		}
	}
	var y = Math.round(bottom - height - margin);
	if (y < picture.y) { y = picture.y; }
	return { x: Math.round(x), y: y, width: Math.round(width), height: height, font_px: px };
}

// One caption frame per change. The pinned token keeps the line with the run
// the shell is drawing; empty text is the hide frame.
function musicNativeVideoCaptionSync(force) {
	var nv = music_native_video;
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	if (!m || !m.native || (!nv.showing && !nv.suspended)) { return false; }
	if (!nv.token) { return false; }
	var captions_on = musicNativeVideoCaptionsOn();
	var supported = musicNativeVideoCaptionsSupported();
	if (captions_on && !supported) {
		musicNativeVideoFallback();
		return false;
	}
	if (!captions_on && !supported) {
		// The older shell has no caption op; an off caption needs no frame.
		nv.caption_key = '';
		nv.caption_rect = null;
		return false;
	}
	var text = captions_on ? musicNativeVideoCaptionText() : '';
	var mode = musicNativeVideoMode();
	var box = musicNativeVideoCaptionBox(mode, text);
	if (!box) { return false; }
	var key = [nv.token, mode, text, box.x, box.y, box.width, box.height, box.font_px].join('|');
	if (!force && key === nv.caption_key) { return true; }
	if (!musicNativeVideoPost({
		action: 'video_native', op: 'caption', token: nv.token,
		text: text, rect: { x: box.x, y: box.y, width: box.width, height: box.height },
		font_px: box.font_px
	})) {
		// The shell advertises captions but will not take the op (or the
		// bridge disappeared). The browser track is the only visible path.
		musicNativeVideoFallback();
		return false;
	}
	nv.caption_key = key;
	nv.caption_rect = { x: box.x, y: box.y, width: box.width, height: box.height };
	return true;
}

function musicNativeVideoCaptionStart() {
	var nv = music_native_video;
	if (nv.caption_timer) { return; }
	if (!nv.showing) { return; }
	nv.caption_key = '';
	nv.caption_timer = setInterval(function() { musicNativeVideoCaptionSync(false); }, MUSIC_NATIVE_CAPTION_MS);
	if (nv.caption_timer && nv.caption_timer.unref) { try { nv.caption_timer.unref(); } catch (e) {} }
	musicNativeVideoCaptionSync(true);
}

function musicNativeVideoCaptionStop(hide) {
	var nv = music_native_video;
	if (nv.caption_timer) { try { clearInterval(nv.caption_timer); } catch (e) {} }
	nv.caption_timer = null;
	if (hide && nv.token && musicNativeVideoCaptionsSupported()) {
		var box = nv.caption_rect || { x: 0, y: 0, width: 0, height: 0 };
		musicNativeVideoPost({
			action: 'video_native', op: 'caption', token: nv.token,
			text: '', rect: box, font_px: (box.font_px || 0)
		});
	}
	nv.caption_key = '';
	nv.caption_rect = null;
}

// A native GStreamer picture has no playbackRate: it always plays at 1x. A
// rate control that moved #video would leave the picture at normal speed and
// the sound/time display lying. Keep the native path for 1x only; any other
// rate is served by the MSE relay, which applies the element's own rule. In
// primary the overlay, not the parked #video, is the element a rate control
// moves.
function musicNativeVideoRateOk() {
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	var els = [];
	if (m && m.primary && m.overlay) { els.push(m.overlay); }
	var v = (typeof musicMediaEl == 'function') ? musicMediaEl() : document.getElementById('video');
	if (v && v !== (m && m.overlay)) { els.push(v); }
	for (var i = 0; i < els.length; i++) {
		var rate = (els[i] && els[i].playbackRate) ? Number(els[i].playbackRate) : 1;
		if (isFinite(rate) && Math.abs(rate - 1) >= 0.001) { return false; }
	}
	return true;
}

// The shell's failure callback is a JSON object ({"ok":false,"error":...});
// older callers may pass the bare sentence. Accept both without turning the
// object into "[object Object]" in the log or the denial reason.
function musicNativeVideoFailureReason(reason) {
	if (reason && typeof reason == 'object') {
		if (reason.error != null) { return String(reason.error); }
		if (reason.reason != null) { return String(reason.reason); }
		return '';
	}
	return (reason == null) ? '' : String(reason);
}

// v0.1.5877 names the jawn-audio master clock on a native audio-engine run:
// `time` is seconds, `paused` is 0/1, and `rate` is 1 (the transport has no
// rate control). `rate` is the marker the Manager sends only for that path;
// accept an explicit audio_engine too, and treat a missing rate as 1.
function musicNativeVideoClockFromState(d, now) {
	if (!d || !(d.audio_engine || d.rate != null)) { return null; }
	// A missing time means the Manager's clock read failed (or it did not
	// send one): do not invent a position from the parked element.
	if (d.time === undefined || d.time === null) { return null; }
	var at = Number(d.time);
	if (!isFinite(at) || at < 0) { return null; }
	var rate = (d.rate == null) ? 1 : Number(d.rate);
	if (!isFinite(rate) || rate <= 0) { rate = 1; }
	return {
		time: at, paused: !!d.paused, rate: rate,
		at: (now == null) ? Date.now() : Number(now)
	};
}

// The exposed native clock. `null` means the browser element is still the
// clock (the current browser-sound path); engine-primary native runs will read
// the master second instead of the parked #video. The state reply is a frozen
// snapshot, so a playing clock is extrapolated from its arrival time.
function musicNativeVideoClock() {
	var nv = music_native_video;
	if (!nv.audio_engine || !nv.clock) { return null; }
	return {
		time: musicNativeVideoClockTime(),
		paused: !!nv.clock.paused,
		rate: nv.clock.rate
	};
}

function musicNativeVideoClockTime(now) {
	var nv = music_native_video;
	if (nv.audio_engine && nv.clock) {
		var c = nv.clock;
		var t = c.time;
		if (!c.paused) {
			var then = (c.at == null) ? (now == null ? Date.now() : Number(now)) : c.at;
			var at = (now == null) ? Date.now() : Number(now);
			if (isFinite(at) && isFinite(then) && at > then) {
				t += ((at - then) / 1000) * c.rate;
			}
		}
		return t;
	}
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	// An engine-primary native run parks #video and hides the MSE overlay, so
	// neither element can answer. Until the first state poll arrives, the run's
	// own start/playhead is the only second there is; a zero there is still the
	// truth, never the parked element's stale position.
	if (m && m.native && m.primary) {
		return (m.playhead > 0) ? m.playhead : (m.start || 0);
	}
	return (m && m.original && m.original.currentTime) || 0;
}

function musicNativeVideoClockPaused() {
	var nv = music_native_video;
	if (nv.audio_engine && nv.clock) { return !!nv.clock.paused; }
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	// The engine-primary native picture follows jawn-audio, whose play intent
	// the transport owns. #video is parked paused by us and says nothing.
	if (m && m.native && m.primary) {
		return !music_video_want_play;
	}
	return !!(m && m.original && m.original.paused);
}

function musicNativeVideoClockRate() {
	var nv = music_native_video;
	if (nv.audio_engine && nv.clock) { return nv.clock.rate; }
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	if (m && m.native && m.primary) { return 1; }
	return (m && m.original && m.original.playbackRate) || 1;
}

// Only a local run may hand its rectangle to the shell. The native sink is
// video-only, so the browser either keeps the sound (the muted-picture path)
// or jawn-audio does (the engine-primary path). An engine-primary run is
// therefore native only when the page asked for `local_audio = engine` and the
// probe confirmed the Manager took it: the muxed stream still has sound the
// native host would drop. Everything else stays on the overlay.
function musicNativeVideoPathWanted(m) {
	m = m || (typeof music_video_mse != 'undefined' ? music_video_mse : null);
	if (!m || !m.active) { return false; }
	if (!musicNativeVideoAvailable() || !musicNativeVideoLocal()) { return false; }
	if (music_native_video.denied) { return false; }
	// Non-1x playback is an MSE feature. A caption is not, when the shell can
	// paint the `caption` op; an older shell has no way to show the browser
	// text track over its native child, so captions keep that run on MSE.
	if ((!musicNativeVideoCaptionsSupported() && musicNativeVideoCaptionsOn())
		|| !musicNativeVideoRateOk()) { return false; }
	if (m.primary) {
		// Engine-primary: jawn-audio is the master and the engine stream is
		// video-only. The probe's audio_engine is the Manager's confirmation
		// that the transport is really this run's; without it the stream
		// carries muxed sound that a video-only host would silently drop.
		return !!m.audio_engine
			&& (typeof music_video != 'undefined' && (music_video.local_audio || 'browser') == 'engine');
	}
	// The muted-picture path: the browser keeps the sound and #video its
	// clock. An audio-engine run hands that job to jawnos-audio instead.
	if (typeof music_video != 'undefined' && (music_video.local_audio || 'browser') == 'engine') {
		return false;
	}
	return true;
}

// Bridge replies come back through window.__jawnAppResult(id, reply). Keep our
// own table and chain any handler already installed. The app-login gate writes
// this slot itself (and nulls it when its own call settles), so replacing it
// once is not enough: install a small accessor that always keeps the reply
// dispatcher in the slot and remembers whichever handler someone else wants.
// A reply we do not know is passed through to that handler.
function musicNativeVideoReply(rid, reply) {
	var pending = music_native_video.replies[rid];
	if (pending) {
		delete music_native_video.replies[rid];
		if (pending.timer) { try { clearTimeout(pending.timer); } catch (e) {} }
		try { pending.cb(reply || null); } catch (e) {}
		return;
	}
	if (music_native_video.result_prev) {
		try { music_native_video.result_prev(rid, reply); } catch (e) {}
	}
}

function musicNativeVideoResultArm() {
	var nv = music_native_video;
	if (window.__jawnAppResult === musicNativeVideoReply) { nv.result_hooked = true; return; }
	nv.result_hooked = true;
	if (typeof window.__jawnAppResult == 'function' && window.__jawnAppResult !== musicNativeVideoReply) {
		nv.result_prev = window.__jawnAppResult;
	}
	try {
		Object.defineProperty(window, '__jawnAppResult', {
			configurable: true,
			get: function() { return musicNativeVideoReply; },
			set: function(fn) {
				music_native_video.result_prev =
					(typeof fn == 'function' && fn !== musicNativeVideoReply) ? fn : null;
			}
		});
	} catch (e) {
		// An old engine may not expose the slot to defineProperty; the plain
		// chain still works until the login handler replaces it.
		window.__jawnAppResult = musicNativeVideoReply;
	}
}

// The shell installs __jawnQtPost, which queues messages until QWebChannel is
// ready and retries them itself. Prefer it; fall back to the raw bridge for a
// shell that only exposes that. A missing transport is a real failure (the
// caller falls back to MSE), not a silent drop.
function musicNativeVideoPost(message, cb) {
	var id = '';
	var nv = music_native_video;
	try {
		var transport = (typeof window.__jawnQtPost == 'function')
			? function(raw) { window.__jawnQtPost('jawnos', raw); }
			: null;
		if (!transport) {
			var bridge = window.__jawnQtBridge;
			if (bridge && typeof bridge.postMessage == 'function') {
				transport = function(raw) { bridge.postMessage('jawnos', raw); };
			}
		}
		if (!transport) { return false; }
		if (cb) {
			musicNativeVideoResultArm();
			id = 'musicnative' + (++nv.seq) + Date.now();
			message.id = id;
			var entry = { cb: cb, timer: null };
			entry.timer = setTimeout(function() {
				if (!nv.replies[id]) { return; }
				delete nv.replies[id];
				try { cb({ ok: false, error: 'timeout' }); } catch (e) {}
			}, MUSIC_NATIVE_REPLY_MS);
			if (entry.timer && entry.timer.unref) { try { entry.timer.unref(); } catch (e) {} }
			nv.replies[id] = entry;
		}
		transport(JSON.stringify(message));
		return true;
	} catch (e) {
		if (id) { delete nv.replies[id]; }
		return false;
	}
}

function musicNativeVideoViewport() {
	var w = window.innerWidth
		|| (document.documentElement && document.documentElement.clientWidth) || 0;
	var h = window.innerHeight
		|| (document.documentElement && document.documentElement.clientHeight) || 0;
	return { width: Math.round(w), height: Math.round(h) };
}

function musicNativeVideoMode() {
	var fs = null;
	try { fs = document.fullscreenElement || document.webkitFullscreenElement; } catch (e) {}
	if (fs || (typeof musicPseudoFullscreen == 'function' && musicPseudoFullscreen())) {
		return 'fullscreen';
	}
	var v = musicPick('#video');
	if (v.length && v.attr('theatre_mode') == 'on') { return 'theatre'; }
	return 'thumbnail';
}

function musicNativeVideoRect(mode) {
	var m = musicPick('#music');
	if (!m.length) { return null; }
	var win = m[0].getBoundingClientRect();
	if (mode === 'fullscreen') {
		var vp = musicNativeVideoViewport();
		return { x: 0, y: 0, width: vp.width, height: vp.height };
	}
	if (mode === 'theatre') {
		var top = musicPick('#interface')[0];
		var bar = musicPick('#music .media_controls.music_player_bar')[0];
		var top_y = top ? top.getBoundingClientRect().bottom : win.top;
		var bar_y = bar ? bar.getBoundingClientRect().top : win.bottom;
		return {
			x: Math.round(win.left),
			y: Math.round(top_y),
			width: Math.round(win.width),
			height: Math.max(1, Math.round(bar_y - top_y))
		};
	}
	var v = musicPick('#video')[0];
	if (!v) { return null; }
	var r = v.getBoundingClientRect();
	return { x: Math.round(r.left), y: Math.round(r.top), width: Math.round(r.width), height: Math.round(r.height) };
}

function musicNativeVideoBehind(on) {
	if (document.body) {
		if (on) { document.body.classList.add('music_native_behind'); }
		else { document.body.classList.remove('music_native_behind'); }
	}
	var music = musicPick('#music');
	if (on) { music.addClass('music_native_behind'); }
	else { music.removeClass('music_native_behind'); }
}

function musicNativeVideoLive(on) {
	if (!document.body) { return; }
	if (on) { document.body.classList.add('music_native_live'); }
	else { document.body.classList.remove('music_native_live'); }
}

// The MSE overlay is not used on the native path; hide the parked element so
// no stale frame (or its black cover) peeks around the native window.
function musicNativeVideoMseHide() {
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	var o = m && m.overlay;
	if (!o) {
		o = (typeof musicScopedEl == 'function')
			? musicScopedEl('music_video_mse') : document.getElementById('music_video_mse');
	}
	if (!o) { return; }
	try { o.style.display = 'none'; } catch (e) {}
	try { o.pause(); } catch (e) {}
}

function musicNativeVideoMseShow() {
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	var o = m && m.overlay;
	if (!o) { return; }
	try { o.style.display = ''; } catch (e) {}
}

function musicNativeVideoUnwatchWind() {
	var nv = music_native_video;
	if (nv.wind) { try { nv.wind.disconnect(); } catch (e) {} }
	nv.wind = null;
	nv.wind_el = null;
}

// The same anchor the MSE overlay watches: the window frame writes its inline
// left/top on a drag, width/height on a resize, and swaps a class for the
// fullscreen dress. One observer per window, torn down with the native show.
function musicNativeVideoWatchWind(v) {
	var nv = music_native_video;
	if (!v || typeof v.closest != 'function' || !window.MutationObserver) { return; }
	var wind = v.closest('.wind');
	if (!wind || nv.wind_el === wind) { return; }
	musicNativeVideoUnwatchWind();
	try {
		nv.wind = new window.MutationObserver(function() { musicNativeVideoSoon(); });
		nv.wind.observe(wind, { attributes: true, attributeFilter: ['style', 'class'] });
		nv.wind_el = wind;
	} catch (e) { nv.wind = null; nv.wind_el = null; }
}

function musicNativeVideoArm() {
	var nv = music_native_video;
	if (nv.armed) { return; }
	nv.armed = true;
	var kick = function() { musicNativeVideoSoon(); };
	window.addEventListener('resize', kick);
	document.addEventListener('scroll', kick, true);
	document.addEventListener('fullscreenchange', kick);
	document.addEventListener('webkitfullscreenchange', kick);
	window.addEventListener('pagehide', function() { musicNativeVideoHide(); });
	window.addEventListener('beforeunload', function() { musicNativeVideoHide(); });
}

function musicNativeVideoRectUsable(rect) {
	return !!(rect && rect.width > 0 && rect.height > 0);
}

// One rect, sent only when it changes. The reader runs on the next frame and
// is throttled to MUSIC_NATIVE_TICK_MS, so a drag follows the window at four
// updates a second instead of waiting for a slow poll. State is recorded only
// after the bridge accepted the frame; a dropped message therefore leaves the
// key unset and the next heartbeats resend it. A rectangle with no area is not
// a picture, and a failed post leaves neither path on screen: fall back to the
// MSE relay rather than keeping the page hidden.
function musicNativeVideoSync(force) {
	var nv = music_native_video;
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	if (!nv.showing) { return; }
	// A live native run must remain a path the native child can actually honour.
	// A rate change, a subtitle switch, a lost host or a remote view all move
	// this run back to MSE, with the page's own classes removed as it goes.
	if (!musicNativeVideoPathWanted(m)) { musicNativeVideoFallback(); return; }
	var mode = musicNativeVideoMode();
	nv.mode = mode;
	var behind = (mode === 'fullscreen');
	if (force || behind !== nv.behind) {
		if (!musicNativeVideoPost({
			action: 'video_native', op: 'behind', behind: behind, token: nv.token
		})) {
			musicNativeVideoFallback();
			return;
		}
		nv.behind = behind;
		musicNativeVideoBehind(behind);
	}
	var rect = musicNativeVideoRect(mode);
	if (!musicNativeVideoRectUsable(rect)) {
		musicNativeVideoFallback();
		return;
	}
	var key = mode + ':' + rect.x + ',' + rect.y + ',' + rect.width + ',' + rect.height;
	if (!force && key === nv.rect_key) { return; }
	if (!musicNativeVideoPost({
		action: 'video_native', op: 'rect', rect: rect,
		token: nv.token, dpr: window.devicePixelRatio || 1
	})) {
		musicNativeVideoFallback();
		return;
	}
	nv.rect_key = key;
	nv.last_at = Date.now();
}

function musicNativeVideoSoon() {
	var nv = music_native_video;
	if (!nv.showing || nv.raf) { return; }
	var run = function() {
		nv.raf = 0;
		if (!nv.showing) { return; }
		var wait = MUSIC_NATIVE_TICK_MS - (Date.now() - (nv.last_at || 0));
		if (wait > 0) {
			if (!nv.timer) {
				nv.timer = setTimeout(function() {
					nv.timer = null;
					musicNativeVideoSoon();
				}, wait);
				if (nv.timer && nv.timer.unref) { try { nv.timer.unref(); } catch (e) {} }
			}
			return;
		}
		musicNativeVideoSync(false);
	};
	if (window.requestAnimationFrame) { nv.raf = window.requestAnimationFrame(run); }
	else { nv.raf = setTimeout(run, 16); }
}

function musicNativeVideoShow() {
	var nv = music_native_video;
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	// A show with no sink port cannot place a picture. Treat it like a refused
	// show: deny native for this run and ask for the MSE relay once. A caller
	// with a dead/absent port must not fall through into a silent no-op.
	if (!nv.port) {
		nv.last_error = 'native show has no sink port';
		musicNativeVideoFallback();
		return false;
	}
	if (!musicNativeVideoPathWanted(m)) {
		// A rate or subtitle change since the stream named the sink makes the
		// native path unsafe; request the relay rather than show a picture the
		// page cannot keep in step.
		if (m && m.active && m.native) { musicNativeVideoFallback(); }
		return false;
	}
	// A paused restore or seek must not put a fresh native picture on screen.
	// The stream handler sets m.resume from the element's own play state and
	// the transport flips it on the resume, so this gate is the same truth.
	if (m && m.native && !m.resume) {
		musicNativeVideoHide();
		return false;
	}
	if (nv.showing || nv.pending) { return true; }
	var mode = musicNativeVideoMode();
	var rect = musicNativeVideoRect(mode);
	if (!musicNativeVideoRectUsable(rect)) {
		musicNativeVideoFallback();
		return false;
	}
	nv.pending = true;
	nv.mode = mode;
	nv.suspended = false;
	var token = ++nv.show_token;
	musicNativeVideoArm();
	musicNativeVideoWatchWind(m && m.original);
	var sent = musicNativeVideoPost({
		action: 'video_native', op: 'show', port: nv.port, stream: nv.stream,
		token: nv.token,
		rect: rect, dpr: window.devicePixelRatio || 1, behind: (mode === 'fullscreen')
	}, function(reply) {
		if (token !== nv.show_token) { return; }
		nv.pending = false;
		if (reply && reply.ok) {
			nv.showing = true;
			nv.behind = (mode === 'fullscreen');
			nv.rect_key = '';
			nv.last_at = 0;
			musicNativeVideoBehind(nv.behind);
			musicNativeVideoLive(true);
			musicNativeVideoPollStart();
			musicNativeVideoCaptionStart();
			musicNativeVideoSync(true);
			return;
		}
		// v0.1.5875 waits up to two seconds for actual PLAYING and answers a
		// real failure (for example "missing port") with ok:false. That is a
		// native denial, not a reason to retry native; fallback asks for the
		// relay once on this same socket.
		nv.last_error = musicNativeVideoFailureReason(reply) || 'native show failed';
		musicNativeVideoFallback();
	});
	if (!sent) {
		nv.pending = false;
		nv.last_error = 'native show could not be posted';
		// No bridge could take the show. Do not leave the page believing a
		// native picture may still arrive: ask for the relay now.
		musicNativeVideoFallback();
	}
	return sent;
}

// Hold the native picture still for a pause: the shell pauses its pipeline
// in place (op 'pause') and the window stays mapped over #video, so the last
// frame is the still. False when nothing is showing or the post cannot be
// made; the caller then falls back to the old hide (an older shell has no
// hold op and simply refuses it). The token stays pinned either way.
function musicNativeVideoHold(paused) {
	var nv = music_native_video;
	if (!nv.showing || !nv.token) { return false; }
	return musicNativeVideoPost({
		action: 'video_native', op: paused ? 'pause' : 'resume', token: nv.token
	});
}

function musicNativeVideoHide(keep_captions) {
	var nv = music_native_video;
	var was = nv.showing || nv.pending;
	nv.show_token = (nv.show_token || 0) + 1;
	nv.showing = false;
	nv.pending = false;
	musicNativeVideoPollStop();
	if (nv.raf && window.cancelAnimationFrame) {
		try { window.cancelAnimationFrame(nv.raf); } catch (e) {}
	}
	nv.raf = 0;
	if (nv.timer) { try { clearTimeout(nv.timer); } catch (e) {} }
	nv.timer = null;
	nv.rect_key = '';
	nv.mode = '';
	nv.behind = false;
	musicNativeVideoUnwatchWind();
	musicNativeVideoBehind(false);
	musicNativeVideoLive(false);
	// A pause keeps the line if a cue is still active; stop/track change/
	// fallback takes it away with the native window.
	if (!keep_captions) { musicNativeVideoCaptionStop(true); }
	if (was) { musicNativeVideoPost({ action: 'video_native', op: 'hide', token: nv.token }); }
}

// A stop, a track change or an engine teardown: drop the port as well, so a
// later run never shows the previous sink and a fallback can ask again.
function musicNativeVideoReset() {
	var nv = music_native_video;
	musicNativeVideoHide();
	nv.port = 0;
	nv.stream = '';
	nv.token = '';
	nv.suspended = false;
	nv.denied = false;
	nv.failed_mse = false;
	nv.last_error = '';
	nv.state_seq = 0;
	nv.audio_engine = false;
	nv.clock = null;
}

// While the native picture is live, ask the route for the run's state every
// few seconds. This is how a rebound sink or a fresh stream id reaches the
// page; it is also the heartbeat that resends a rect or behind frame whose
// first post was dropped. It stops with the show, the stop and the teardown.
function musicNativeVideoPollStop() {
	var nv = music_native_video;
	if (nv.state_timer) { try { clearInterval(nv.state_timer); } catch (e) {} }
	nv.state_timer = null;
}

function musicNativeVideoPollStart() {
	var nv = music_native_video;
	if (nv.state_timer) { return; }
	nv.state_timer = setInterval(function() { musicNativeVideoPoll(); }, MUSIC_NATIVE_STATE_MS);
	if (nv.state_timer && nv.state_timer.unref) { try { nv.state_timer.unref(); } catch (e) {} }
}

// A paused native run still needs the state heartbeat (a rebound sink or a
// stopped audio master must reach the page), but forcing the geometry posts
// every beat costs a layout walk for a picture that is not moving: the window
// observer already follows a move or resize, and a geometry the bridge has not
// acknowledged yet is still resent here until it lands.
function musicNativeVideoPaused() {
	var nv = music_native_video;
	if (nv.clock) { return !!nv.clock.paused; }
	if (typeof musicWindowAnyPlaying == 'function') { return !musicWindowAnyPlaying(); }
	return false;
}

function musicNativeVideoPoll() {
	var nv = music_native_video;
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	if (!nv.showing || !m || !m.active || !m.native) { musicNativeVideoPollStop(); return; }
	// Resend the current geometry even when it has not changed: a rect or
	// behind frame dropped before the bridge was ready otherwise never lands.
	if (!(musicNativeVideoPaused() && nv.rect_key)) { musicNativeVideoSync(true); }
	nv.state_seq = (nv.state_seq || 0) + 1;
	musicVideoMseControl('state', { seq: nv.state_seq, native: nv.port });
}

// The route's answer names the live sink port and stream id. A changed port or
// stream means the old host window points at a run that no longer exists, so
// rebuild it (hide then show) instead of leaving a stale picture. A reply that
// says the run is no longer native falls back to the relay.
function musicNativeVideoStateReply(d) {
	var nv = music_native_video;
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	if (!nv.showing && !nv.pending) { return false; }
	if (d.seq != null && (!nv.state_seq || String(d.seq) !== String(nv.state_seq))) { return false; }
	if (!d.native) { musicNativeVideoFallback(); return true; }
	// A native audio-engine run is a video-only picture; jawn-audio carries the
	// sound. If the state poll says that transport died mid-run, the picture
	// must go and the muxed relay must take over. Absent `audio_live` is an
	// older Manager and says nothing; the browser-sound native path is not
	// primary and keeps #video as its sound.
	if (d.audio_live !== undefined && d.audio_live !== null
		&& nv.showing && m && m.native && m.primary
		&& (m.audio_engine || nv.audio_engine)
		&& Number(d.audio_live) === 0) {
		nv.last_error = 'the native audio engine stopped';
		musicNativeVideoFallbackMux();
		return true;
	}
	// v0.1.5877: a native audio-engine run's state carries the jawn-audio
	// master clock (time/paused, plus rate:1). Store it before any port check,
	// so a same-port heartbeat still moves the clock, and paint the glyph from
	// the transport's pause rather than the parked #video.
	var clock = musicNativeVideoClockFromState(d);
	var was_paused = nv.clock ? !!nv.clock.paused : null;
	if (clock) {
		nv.audio_engine = true;
		nv.clock = clock;
		// Keep the run's remembered second on the master clock, so a fallback,
		// reconnect or cache save has the position even while the overlay and
		// #video are parked.
		if (clock.time > 0 && m) { m.playhead = clock.time; }
		if (was_paused !== clock.paused && typeof musicVideoPlayGlyph == 'function') {
			musicVideoPlayGlyph(!clock.paused);
		}
	} else {
		nv.audio_engine = false;
		nv.clock = null;
	}
	var port = parseInt(d.sink_port, 10) || 0;
	var stream = d.stream ? String(d.stream) : '';
	var token = d.native_token ? String(d.native_token) : '';
	if (!port) {
		// A rebind can name no port while its sink is still binding, and a
		// status read can fail for a moment. If the run is still started and
		// running, the current host is still the picture: keep it and poll
		// again. Only a stopped run (or a host we no longer own) falls back.
		if (d.started && d.running && m && m.native) { return true; }
		musicNativeVideoFallback();
		return true;
	}
	if (port === nv.port && (!stream || stream === nv.stream)
		&& (!token || token === nv.token)) { return true; }
	nv.port = port;
	nv.stream = stream;
	if (token) { nv.token = token; }
	if (m) {
		m.native = true;
		m.native_port = port;
		m.awaiting = false;
		m.anchored = true;
	}
	musicNativeVideoHide();
	if (m && m.active) {
		nv.suspended = false;
		musicNativeVideoShow();
	}
	return true;
}

// Since v0.1.5871 the Manager lets a non-native `start` replace a native run
// on the same socket: it stops the native engine and announces the ordinary
// relay shape (no native/sink_port). Use that in place, so a refused show,
// zero-size rectangle or dropped post never spends the reconnect budget. A
// socket that is already gone still takes the full reconnect.
function musicNativeVideoRelayOnce(mux) {
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	if (!m || !m.active) { return; }
	m.native = false;
	m.native_port = 0;
	m.started = false;
	m.awaiting = true;
	// A native audio-engine run is video-only: its sound lives in jawn-audio.
	// If that master is gone, the fallback must ask for a muxed, non-audio-
	// engine run instead, or the relay would be a silent picture. The hello
	// and start both carry the flag so a same-socket or fresh-socket fallback
	// makes the same request.
	if (mux) {
		m.native_mux = true;
		m.audio_engine = false;
	}
	// An engine-primary fallback keeps `primary`: the muxed relay is the media
	// element again and the overlay takes the sound. The browser-sound path was
	// never primary, so this only changes the engine-primary case.
	// Show the parked MSE picture again; the native helper owns the element.
	if (typeof musicNativeVideoMseShow == 'function') { musicNativeVideoMseShow(); }
	var ws = m.ws;
	if (ws && ws.readyState == 1) {
		musicVideoMseStartRun(true);
		return;
	}
	if (!m.reconnect_timer) { musicVideoMseReconnect(); }
}

// The shell reports an unrecoverable GStreamer failure through this entry
// point. Hide the native window, clear its classes, and ask the MSE relay once;
// a later run may try native again (reset clears the flag).
function musicNativeVideoFailed(reason) {
	var nv = music_native_video;
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	// An engine-primary failure must not fall back to a silent video-only run:
	// the native picture was drawing while jawn-audio owned the sound.
	var mux = !!(m && m.primary && (m.audio_engine || nv.audio_engine));
	// The shell passes {"ok":false,"error":"..."} since v0.1.5875; a bare
	// string is still accepted for an older caller.
	nv.last_error = musicNativeVideoFailureReason(reason);
	nv.denied = true;
	nv.audio_engine = false;
	nv.clock = null;
	nv.suspended = false;
	musicNativeVideoHide();
	nv.port = 0;
	nv.stream = '';
	nv.token = '';
	if (!m || !m.active || nv.failed_mse) { return true; }
	nv.failed_mse = true;
	musicNativeVideoRelayOnce(mux);
	return true;
}

// The shell refused (or never answered) the show, the rectangle had no area,
// a bridge post failed, or the native audio master stopped. The native start
// carried no MSE relay, so ask once for the ordinary one: clear `denied` only
// when a new run starts, or a broken shell would loop. An engine-primary run
// asks for the muxed (non-audio-engine) relay, because the master that carried
// its sound is what just went away.
function musicNativeVideoFallback() {
	return musicNativeVideoFallbackWithMux(false);
}

// The native audio master died (or an engine-primary shell failure landed):
// the relay must carry the sound, so ask for a muxed, non-audio-engine run.
function musicNativeVideoFallbackMux() {
	return musicNativeVideoFallbackWithMux(true);
}

function musicNativeVideoFallbackWithMux(force_mux) {
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	var nv = music_native_video;
	var mux = !!force_mux
		|| !!(m && m.primary && (m.audio_engine || nv.audio_engine));
	musicNativeVideoHide();
	nv.port = 0;
	nv.stream = '';
	nv.token = '';
	// The native master clock belonged to the picture that is going away; the
	// MSE relay's own overlay clock is what the page must read again.
	nv.audio_engine = false;
	nv.clock = null;
	if (!m || !m.active || nv.denied) { return; }
	nv.denied = true;
	nv.failed_mse = true;
	m.started = false;
	musicNativeVideoRelayOnce(mux);
}

// A native failure before any stream frame arrives as an error frame with
// `native:1`. Deny native for this run and put the window away; the caller then
// reconnects, and its start asks for the ordinary relay because the flag holds.
function musicNativeVideoStartError(d) {
	if (!(d && (d.native
		|| (typeof music_native_video != 'undefined' && music_native_video.showing)))) { return false; }
	var nv = music_native_video;
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	nv.denied = true;
	nv.last_error = String((d && d.error) || 'native start failed');
	musicNativeVideoHide();
	nv.port = 0;
	nv.stream = '';
	nv.token = '';
	nv.audio_engine = false;
	nv.clock = null;
	if (m) {
		m.native = false;
		m.native_port = 0;
		m.started = false;
		m.awaiting = true;
	}
	return true;
}

function musicNativeVideoTest(mode) {
	mode = String(mode || 'thumbnail');
	if (!musicNativeVideoAvailable()) { return false; }
	var rect = musicNativeVideoRect(mode);
	if (!rect) { return false; }
	music_native_video.mode = mode;
	musicNativeVideoBehind(mode === 'fullscreen');
	musicNativeVideoLive(true);
	musicNativeVideoArm();
	return musicNativeVideoPost({
		action: 'video_native',
		op: 'show',
		rect: rect,
		dpr: window.devicePixelRatio || 1,
		behind: mode === 'fullscreen',
		test: true
	});
}

function musicNativeVideoExit() {
	// The manual test never sets a port (the shell starts its own pattern), so
	// hide unconditionally instead of relying on the showing flag.
	musicNativeVideoReset();
	musicNativeVideoPost({ action: 'video_native', op: 'hide' });
	return true;
}

window.musicNativeVideoTest = musicNativeVideoTest;
window.musicNativeVideoExit = musicNativeVideoExit;
window.musicNativeVideoFailed = musicNativeVideoFailed;
window.musicNativeVideoClock = musicNativeVideoClock;

// ---- the native video embed (desktop shell) --------------------------------
// Some builds of the desktop shell can place a native child QWebEngineView
// over #video (window.JawnDesktop.videoHost.canEmbed). When it can, Music asks
// the shell to show that child over the picture and mirrors the transport into
// it. This is OPT-IN, off unless the operator started the shell with
// JAWN_VIDEO_EMBED=1: a second Chromium view is not a proven cheaper decoder
// (decode and the GPU process are process-global), it is a seam to measure.
//
// Only the browser <video> path is embedded. The engine MSE overlay's bytes
// live in this page and cannot be handed to another view, so an active overlay
// always wins and the embed stays off.
//
// The tradeoff, stated plainly: the child is a separate renderer and does not
// join this page's Web Audio graph, so the equalizer and normalization do not
// apply while it carries the sound. Any bridge error leaves the in-page <video>
// playing; there is no dialog and no reload.

function musicVideoEmbedWanted(host, primary, overlay, tag, type, src) {
	if (!host || !host.canEmbed) { return false; }
	if (primary || overlay) { return false; }
	if (String(tag || '').toLowerCase() != 'video') { return false; }
	if (type != 'video') { return false; }
	return /^\/play(?:\?|$)/.test(String(src || ''));
}

var music_video_embed = {
	active: false,
	src: '',
	el: null,
	last_rect: '',
	raf: 0,
	armed: false
};

function musicVideoEmbedHost() {
	try {
		var host = window.JawnDesktop && window.JawnDesktop.videoHost;
		return (host && host.canEmbed) ? host : null;
	} catch (e) { return null; }
}

function musicVideoEmbedActive() {
	return !!(typeof music_video_embed != 'undefined' && music_video_embed
		&& music_video_embed.active);
}

function musicVideoEmbedEligible() {
	var v = (tree && tree.sound) || null;
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	var overlay = !!(m && m.active && m.overlay);
	var primary = (typeof musicVideoPrimary == 'function') && musicVideoPrimary();
	var type = (tree && tree.songs && tree.songs[0]) ? tree.songs[0].type : '';
	var src = '';
	if (v) {
		try { src = v.getAttribute ? (v.getAttribute('src') || '') : (v.src || ''); }
		catch (e) { src = ''; }
		if (!src && v.currentSrc) { src = v.currentSrc; }
	}
	if (typeof musicRemoteTarget == 'function' && musicRemoteTarget()) { return false; }
	return musicVideoEmbedWanted(musicVideoEmbedHost(), primary, overlay,
		v && v.tagName, type, src);
}

function musicVideoEmbedPost(message) {
	try {
		var bridge = window.__jawnQtBridge;
		if (!bridge || typeof bridge.postMessage != 'function') { return false; }
		bridge.postMessage('jawnos', JSON.stringify(message));
		return true;
	} catch (e) { return false; }
}

function musicVideoEmbedRect() {
	var v = tree && tree.sound;
	if (!v || !v.getBoundingClientRect) { return null; }
	var r = null;
	try { r = v.getBoundingClientRect(); } catch (e) { return null; }
	if (!r || !(r.width > 0) || !(r.height > 0)) { return null; }
	return {
		x: r.left,
		y: r.top,
		width: r.width,
		height: r.height,
		dpr: window.devicePixelRatio || 1
	};
}

function musicVideoEmbedPayload(rect) {
	return { x: rect.x, y: rect.y, width: rect.width, height: rect.height };
}

// Mirror the transport into the child. The page's own #video remains the clock
// (the seek bar reads it), so the child is driven from here rather than
// reporting back; two decoders can drift by a frame, which the flag is meant
// to measure rather than hide.
function musicVideoEmbedControl() {
	if (!musicVideoEmbedActive()) { return; }
	var v = tree && tree.sound;
	if (!v) { return; }
	var muted = (typeof music_muted != 'undefined') ? !!music_muted : false;
	var level = muted ? 0 : ((typeof musicLocalVolume == 'function')
		? musicLocalVolume() : (isFinite(v.volume) ? v.volume : 1));
	musicVideoEmbedPost({
		action: 'video_embed',
		op: 'control',
		play: !v.paused && !v.ended,
		muted: muted,
		volume: Math.max(0, Math.min(1, level)),
		currentTime: v.currentTime || 0
	});
}

// One namespaced set of listeners per element, so an element swap (a track
// that needed a fresh native video) does not stack handlers.
function musicVideoEmbedListen(v) {
	if (!v || music_video_embed.el === v) { return; }
	music_video_embed.el = v;
	try {
		$(v).off('.music_video_embed');
		$(v).on('play.music_video_embed pause.music_video_embed ' +
			'ended.music_video_embed seeking.music_video_embed ' +
			'seeked.music_video_embed volumechange.music_video_embed ' +
			'ratechange.music_video_embed',
			function () { musicVideoEmbedControl(); });
	} catch (e) {}
}

function musicVideoEmbedRectSync() {
	if (!musicVideoEmbedActive()) { return; }
	var rect = musicVideoEmbedRect();
	if (!rect) { return; }
	var key = [Math.round(rect.x), Math.round(rect.y),
		Math.round(rect.width), Math.round(rect.height)].join(',');
	if (key === music_video_embed.last_rect) { return; }
	music_video_embed.last_rect = key;
	musicVideoEmbedPost({
		action: 'video_embed',
		op: 'rect',
		rect: musicVideoEmbedPayload(rect),
		dpr: rect.dpr
	});
}

function musicVideoEmbedSoon() {
	if (music_video_embed.raf) { return; }
	var run = function () {
		music_video_embed.raf = 0;
		musicVideoEmbedRectSync();
	};
	if (window.requestAnimationFrame) { music_video_embed.raf = window.requestAnimationFrame(run); }
	else { music_video_embed.raf = setTimeout(run, 16); }
}

function musicVideoEmbedArm() {
	if (music_video_embed.armed) { return; }
	music_video_embed.armed = true;
	window.addEventListener('resize', musicVideoEmbedSoon);
	document.addEventListener('scroll', musicVideoEmbedSoon, true);
	document.addEventListener('fullscreenchange', musicVideoEmbedSoon);
	document.addEventListener('webkitfullscreenchange', musicVideoEmbedSoon);
	window.addEventListener('pagehide', function () { musicVideoEmbedHide(); });
	window.addEventListener('beforeunload', function () { musicVideoEmbedHide(); });
}

function musicVideoEmbedHide() {
	if (!musicVideoEmbedActive()) { return; }
	music_video_embed.active = false;
	music_video_embed.src = '';
	music_video_embed.last_rect = '';
	musicVideoEmbedPost({ action: 'video_embed', op: 'hide' });
	// #video was muted while the child carried the sound; put the page's own
	// level back now that the child is gone.
	try { if (typeof musicVolumeApply == 'function') { musicVolumeApply(); } } catch (e) {}
}

// The one decision point: show (or re-position) the child when the current
// picture qualifies, hide it otherwise. Safe to call from any transport event.
function musicVideoEmbedSync() {
	if (!musicVideoEmbedEligible()) { musicVideoEmbedHide(); return; }
	var v = tree.sound;
	var src = '';
	try { src = v.getAttribute('src') || v.currentSrc || ''; } catch (e) { src = ''; }
	var rect = musicVideoEmbedRect();
	if (!rect) { return; }
	if (musicVideoEmbedActive() && music_video_embed.src == src) {
		musicVideoEmbedRectSync();
		return;
	}
	musicVideoEmbedArm();
	musicVideoEmbedListen(v);
	// Only trust the child after the request actually left the page. A bridge
	// that is absent or throws leaves the in-page <video> untouched.
	var sent = musicVideoEmbedPost({
		action: 'video_embed',
		op: 'show',
		src: src,
		rect: musicVideoEmbedPayload(rect),
		dpr: rect.dpr
	});
	if (!sent) { music_video_embed.active = false; return; }
	music_video_embed.active = true;
	music_video_embed.src = src;
	music_video_embed.last_rect = '';
	musicVideoEmbedRectSync();
	musicVideoEmbedControl();
	// The child now carries the sound, so silence #video's own output without
	// stopping its clock (musicVolumeApply owns that rule).
	try { if (typeof musicVolumeApply == 'function') { musicVolumeApply(); } } catch (e) {}
}

// ---- the Music picture over MSE (Phase 2) ---------------------------------
// The engine decodes the film and sends fragmented MP4 over its own socket; a
// muted <video> laid exactly over the playing element shows that program while
// the original element keeps the sound and the clock. When anything here is not
// supported - an audio song, no MediaSource, no engine - nothing is drawn and
// the original plays as it always has. A server error or a closed socket takes
// the overlay away for the same fallback.
var MUSIC_MSE_CODEC = 'avc1.42C01F';

// Attributes the overlay must share with #video for the stylesheet to treat it
// as the same picture. `theatre_mode` is the one the theatre toggles; copying
// its absence too keeps a stale 'on' from outliving the theatre.
var MUSIC_MSE_LAYOUT_ATTRS = ['theatre_mode'];

// A person's seek starts at `seeking`, so the engine is asked then and its
// round trip runs under the original element's own seek. `seeked` only
// confirms. Any target inside this window (a confirmation, a Qt-delivered
// duplicate, or the anchor's own park) is not a new engine seek.
var MUSIC_MSE_SEEK_EPSILON = 0.1;

// A stream that never delivers a fragment must not keep the sound held for
// ever: if the engine's hold is not released in this long, the overlay gives up
// and the ordinary player resumes the sound. A healthy stream anchors well
// inside a second; this is only the safety net.
var MUSIC_MSE_HOLD_LIMIT_MS = 5000;

// A probe whose file never reports metadata must not hang the picture: after
// this long the overlay gives up and #video keeps the ordinary browser path. A
// 1.18 GB file loadedmetadata took 2729 ms on the laptop, so 2 s would drop the
// overlay on exactly the large files this path targets; 5 s matches the hold
// watchdog and still bounds the wait.
var MUSIC_MSE_START_LIMIT_MS = 5000;

// A play can land on a socket this machine no longer answers (a suspended
// laptop, a recycled worker): the socket looks open here while the engine's
// run is gone. Ask the route for its state before resuming, and if the answer
// does not come back inside this window, rebuild the run instead of waiting on
// a dead socket. A healthy answer arrives in one local round trip.
var MUSIC_MSE_STATE_LIMIT_MS = 900;

// A live engine stream never ends, so its SourceBuffer would keep every byte
// since the start and eventually exhaust the browser's media quota (a black
// stall, then a freeze). Keep this many seconds of played picture and prune
// the rest; a frozen picture this long is reconnected to the sound. Twenty
// seconds still covers the overlay's poster and a short back-seek; the old
// sixty held minutes of picture at a high bitrate for no viewing benefit.
var MUSIC_MSE_KEEP = 20;
var MUSIC_MSE_STALL_MS = 4000;
// The primary path has no independent clock to fire timeupdate, so it is
// sampled on a wall clock instead.
var MUSIC_MSE_STALL_POLL_MS = 1000;

// A machine sleep or a frozen tab stops the timers without any media event; the
// clock jumps by far more than one poll when it resumes. A gap this large is a
// wake, and the engine is re-checked once at the second it left.
var MUSIC_MSE_WAKE_GAP_MS = 4000;
// One wake re-check per window keeps a reconnect that is already rebuilding
// from being asked again by every later trigger.
var MUSIC_MSE_WAKE_COOLDOWN_MS = 3000;

// A real person's pause and a browser/OS pause (a machine sleep, a media
// suspend, an external pause) look alike on the element. The transport marks
// the user's intent just before it pauses; the overlay's pause handler consumes
// the mark. A pause with no mark keeps the play intent so a wake can resume.
var MUSIC_VIDEO_USER_PAUSE_MS = 2000;

// A slow append pipeline must not grow the queue without bound: the engine
// streams in real time, so a queue this deep means the picture has fallen far
// behind. Drop the run and let it reconnect at the sound instead of letting the
// tab's memory climb until the renderer is killed (a black window). The byte
// cap is the one that matters at a high bitrate: ninety large fragments could
// still be minutes of encoded picture, while 48 MB covers the stream's lead
// with room for a slow append. The fragment cap is sized for WebKitGTK's
// append throughput, which runs marginally below realtime after a restore --
// at 30 the queue tripped the drop during healthy playback (laptop,
// 2026-12-12).
var MUSIC_MSE_QUEUE_MAX = 90;
var MUSIC_MSE_QUEUE_BYTES = 48 * 1024 * 1024;

// The prune is the normal bound, but it must not be the only one: a seek or a
// reconnect can replace the source while a remove is in flight, and a stalled
// append can skip the idle edge the prune runs on. Past this much buffered
// picture a live run is simply wrong, so reconnect at the picture's second
// rather than let the renderer grow until Chromium traps (a black window).
// Sixty seconds is ample for the stream's five-second lead and keeps a 4K
// buffer to a bounded slice instead of three minutes of picture.
var MUSIC_MSE_BUFFER_MAX = 60;

// The bounds log (see musicVideoMseLog) is written at most this often, so a
// night's replay is a readable trace rather than a per-append flood.
var MUSIC_MSE_LOG_MS = 10000;

// The engine's `end` can race the source: it may arrive before `sourceopen` has
// made the SourceBuffer, or while that buffer is `updating` (where endOfStream()
// throws InvalidStateError). Once the source is really ended the element should
// fire `ended` on its own and advance the queue; if that event never comes (a
// tail that stalls) this fallback advances it anyway so the player never sits on
// a black frame at the end of a file.
var MUSIC_MSE_END_FALLBACK_MS = 3000;

// addSourceBuffer wants a full MIME type, not the bare codec the route names.
// A bare avc1.42C01F is refused as unsupported even though the MIME probe says
// the browser can decode it. When the engine stream carries sound, its audio
// codec is declared in the same `codecs` list (mp4a.40.2 in fMP4, opus in WebM);
// a silent stream keeps the video-only type.
function musicVideoMseMime(codec, audio, container) {
	var type = container || 'video/mp4';
	var list = codec || MUSIC_MSE_CODEC;
	if (audio) { list += ', ' + audio; }
	return type + '; codecs="' + list + '"';
}

// The codec a probe MIME names (`video/mp4; codecs="avc1..."` -> `avc1...`).
// The full-play answer needs the two probe codecs joined into one MIME.
function musicVideoMseCodecOf(mime) {
	var m = String(mime || '').match(/codecs="([^"]+)"/i);
	return m ? m[1] : '';
}

// The container a wire format names; the engine streams fMP4 or WebM.
function musicVideoMseContainer(format) {
	return (format == 'webm') ? 'video/webm' : 'video/mp4';
}

// The overlay is the media element when the browser cannot play the container
// or its audio; the engine then carries the sound into the unmuted overlay.
function musicVideoProgramStart() {
	// Only the engine-primary overlay runs the continuous handoff clock; the
	// muted browser picture keeps its own file clock.
	if (!(typeof musicVideoPrimary == 'function' && musicVideoPrimary())) { return 0; }
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	var s = (m && isFinite(m.program_start)) ? m.program_start : 0;
	return s > 0 ? s : 0;
}

// The next episode to hand over to, when the person opted in and the audio
// engine is the master (the only path whose sound can switch without a gap).
function musicVideoGaplessNext() {
	if (typeof music_gapless_episodes == 'undefined' || !music_gapless_episodes) { return ''; }
	if ((music_video.local_audio || 'browser') != 'engine') { return ''; }
	// The handoff is the engine-primary path: a container the browser cannot
	// play, whose sound is the engine's audio stream.
	if (typeof musicEngineOnlyFile != 'function' || !tree || !tree.songs
		|| !tree.songs[0] || !musicEngineOnlyFile(tree.songs[0].file)) { return ''; }
	if (!tree.songs[1]) { return ''; }
	var next = tree.songs[1];
	if (!next || next.type != 'video') { return ''; }
	return String(next.file || '');
}

function musicVideoPrimary() {
	return !!(typeof music_video_mse != 'undefined' && music_video_mse
		&& music_video_mse.primary && music_video_mse.overlay);
}

// The element the player's transport reads and drives: the overlay when it is
// primary, otherwise #video (the browser path and the picture-only HEVC case).
function musicVideoClockEl() {
	// The engine-primary overlay is the shared front window's picture. A
	// background window reads its own element, so its transport and seek bar do
	// not report the front window's film.
	if (musicVideoPrimary() && (typeof musicWindowIsActive != 'function' || musicWindowIsActive(musicWindowCurrent))) { return music_video_mse.overlay; }
	return (tree && tree.sound) ? tree.sound : null;
}

// The media's length for the seek bar. A live MSE stream reports Infinity until
// it ends (the engine never closes it), so the probe's own duration is the truth
// for the engine-primary path; a browser element's finite duration wins, and the
// queue entry is the last fallback. Returns 0 when nothing knows.
function musicVideoDuration() {
	var el = musicVideoClockEl();
	if (el && isFinite(el.duration) && el.duration > 0) { return el.duration; }
	var m = (typeof music_video_mse != 'undefined') ? music_video_mse : null;
	if (m && m.probe && isFinite(m.probe.duration) && m.probe.duration > 0) { return m.probe.duration; }
	var entry = (typeof musicCurrentEntry == 'function') ? musicCurrentEntry() : null;
	var d = parseFloat(entry && (entry.duration || (entry.info && entry.info.duration)));
	return (isFinite(d) && d > 0) ? d : 0;
}

// Paint the top bar's elapsed/total readout from the element that owns the
// picture. The playing interval and the player bar's own always-on tick both
// call this. A paused restore used to leave the two spans empty: only a
// `playing` event armed the interval, while the seek bar (drawn by the bar's
// tick) already showed the saved position.
function musicProgressReadoutPaint(clock, duration) {
	var mse_pick = function (sel) { return (typeof musicPick == 'function') ? musicPick(sel) : $(sel); };
	if (!mse_pick('#progress_readout').length) { return; }
	// A controller reading a peer's player is painted by its own poll.
	if (typeof musicRemoteTarget == 'function' && musicRemoteTarget()) { return; }
	clock = clock || ((typeof musicVideoClockEl == 'function' && musicVideoClockEl())
		|| (typeof tree != 'undefined' && tree && tree.sound) || null);
	if (!clock) { return; }
	// The engine's clock is the stream's absolute second; a gapless handoff
	// moves it forward, so the film time is the clock less its program start.
	// A native audio-engine run has no browser clock: its jawn-audio master
	// second from the state poll is the readout's truth.
	var native_clock = (typeof musicNativeVideoClock == 'function') ? musicNativeVideoClock() : null;
	if (native_clock) {
		var cursor = native_clock.time;
	}
	else {
		var cursor = (isFinite(clock.currentTime) ? clock.currentTime : 0);
	}
	cursor = cursor
		- ((typeof musicVideoProgramStart == 'function') ? musicVideoProgramStart() : 0);
	if (!(cursor > 0)) { cursor = 0; }
	var total = parseFloat(duration);
	if (!(total > 0) && typeof musicVideoDuration == 'function') { total = musicVideoDuration(); }
	if (!(total > 0) && isFinite(clock.duration) && clock.duration > 0) { total = clock.duration; }
	if (!(total > 0)) { total = 0; }
	var node = (typeof musicScopedEl == 'function' ? musicScopedEl('video_position') : document.getElementById('video_position'));
	if (!(node && node.jawnosScrubbing)) {
		musicTextIfChanged(mse_pick('#elapsed_progress'), numeral(cursor).format('00:00:00'));
	}
	musicTextIfChanged(mse_pick('#total_progress'), numeral(total).format('00:00:00'));
}

var music_video_mse = {
	ws: null, ms: null, sb: null, url: '', overlay: null, original: null,
	active: false, stream: '', codec: MUSIC_MSE_CODEC, queue: [], handlers: null,
	start: 0, file: '',
	// The absolute stream second where the current episode begins. The MSE
	// clock runs through an episode handoff, so the file time a control reads
	// is the clock minus this. Zero until the engine cuts to the next episode.
	program_start: 0,
	// A restart (an audio-path change, a lost socket, a deep queue) carries
	// the playhead it was watching into the fresh hello, so it resumes instead
	// of restarting at zero. Consumed by the hello and then cleared.
	resume_at: null,
	// The last second the picture actually presented. A reset (reconnect, seek
	// rebuild, a lost socket while paused) parks the overlay clock at zero, so
	// the player cache must remember this instead of that zero or the next
	// reload starts the film from the beginning.
	playhead: 0,
	// `mode` is the local engine choice this run was started under; a change
	// restarts the picture even though the element and file are unchanged.
	mode: '',
	// The audio path this run started under (`browser` or `engine`); a change
	// restarts the stream so the hello can ask for video-only and the audio
	// engine can be started.
	audio_master: '',
	// The stream's own shape: `audio` is the audio codec the engine muxed in
	// (empty when silent), `container` and `mime` are what addSourceBuffer needs.
	// `primary` is true when the overlay (not #video) is the media element.
	audio: '', container: 'video/mp4', mime: '', primary: false,
	// The probe's confirmation that the Manager took the audio-engine hello:
	// the engine-primary native gate needs the sound in jawn-audio, because the
	// shell's native host is video-only.
	audio_engine: false,
	// A fallback from a native audio-engine run asks the route for a muxed,
	// non-audio-engine run, because the jawn-audio master is gone. It rides the
	// next hello and start until the run ends.
	native_mux: false,
	// A native picture run: the engine named a sink port (no MSE relay) and the
	// shell draws the picture over the page. `native_port` is that port.
	native: false, native_port: 0,
	// Listeners attached to the overlay itself when it is the media element.
	overlay_handlers: null,
	// The capability probe decides the run: `probe` holds the server's frame,
	// `started` records the one `start` control this run has sent. `start_pending`
	// holds a chosen start until #video has metadata; `start_timer` gives up on it.
	probe: null, started: false, start_pending: false, start_timer: null,
	// `revealed` gates the black dress and `reveal_requested` holds the one
	// queued animation frame; `observer` follows every rewrite of #video's
	// dress so the two rectangles never drift apart. `wind_observer` follows
	// the window frame itself: a drag moves #video under its absolutely
	// positioned overlay, so the pinned rectangle has to be re-measured too.
	revealed: false, reveal_requested: false, observer: null,
	wind_observer: null, wind_observer_el: null,
	// A source reset that is not a teardown (a reconnect, a seek, a rebind)
	// captures the last presented frame here as a poster, so the picture stays
	// on screen until the fresh stream decodes instead of the brief black of
	// the parked blank #video. Cleared when a real frame is revealed again.
	freeze: '',
	// The most recent frame this run captured successfully, kept across resets.
	// A seek's own capture can come back empty (a transient below current data,
	// a canvas refusal), so the curtain falls back to this last good frame
	// instead of hiding the overlay and exposing the parked #video. Refreshed on
	// every reveal and cleared with the run on a teardown.
	last_frame: '',
	// The pause still: a captured frame shown over #video while the engine
	// idles, replacing the stream until a resume (or the next reveal)
	// puts the live picture back. `still_key` names the file/song it
	// belongs to, so a teardown for a new track cannot inherit it.
	still_el: null, still_key: '', still_timer: null, still_tries: 0,
	// Anchoring state: the picture and the sound are held at `start` until the
	// first fragment is decoded, then released together. `awaiting` drops the
	// previous run's bytes while a seek rebuilds the source.
	anchored: false, awaiting: true, resume: false, held: false, anchoring: false,
	// `replan_sync` asks the first fragment after an in-place effect rebuild to
	// rebase the muted picture onto the sound, exactly as the `replanned` reply
	// already did, so a live pedal change cannot leave the pair apart.
	replan_sync: false,
	// `seek_target` is the time of the seek the engine is working on (or the
	// time the picture is anchored at); a repeat inside MUSIC_MSE_SEEK_EPSILON
	// is the same seek, never a second one.
	anchor_time: 0, seek_target: null,
	// The one-shot hold watchdog: armed when a stream reply holds the sound,
	// cleared on the anchor, a stop, or a fresh source.
	hold_timer: null,
	// The start-once grace for a live stream that never reaches HAVE_FUTURE_DATA.
	anchor_grace: null,
	// The wall-clock stall poll, for the engine-primary path where the overlay
	// itself is the only clock and a frozen element fires no timeupdate. The last
	// tick and the last wake re-check let a sleep's clock jump be seen once and a
	// rebuild be asked only once. `auto_paused` records a pause the person did
	// not ask for (a sleep or a media suspend), whose play intent the wake keeps.
	stall_timer: null, last_tick: 0, wake_at: 0, auto_paused: false,
	// A play's liveness ask: the route answers whether its engine run is still
	// up and still this stream. `state_seq` keeps a late answer from a previous
	// ask from being mistaken for the current one.
	state_check: null, state_seq: 0,
	// A start held briefly for a cold track's whole-track normalization gain.
	start_wait: null,
	// The engine's `end` cannot be a one-shot: it races `sourceopen` (the source
	// may still be closed) and a busy SourceBuffer (`updating`, where
	// endOfStream() throws). Keep the request pending and retry it from each
	// updateend, then arm one fallback to advance the queue if `ended` never
	// fires. `end_advanced` is the one-shot guard both paths share.
	end_pending: false, end_advanced: false, end_timer: null, end_last: 0,
	// The bounds audit: the queued bytes beside the fragment count, the track
	// identity a reset must change, and the counters/clock the log line carries.
	// `song` is the same key the Music queue uses (musicSongKey), so a new row
	// for the same file still resets the source.
	queue_bytes: 0, song: '', resets: 0, drops: 0, log_at: 0,
	// The renderer's per-frame census (requestVideoFrameCallback): a repeated
	// mediaTime is a frame presented twice, a backward one a reorder, and a
	// jump wider than a frame a skip. `rvfc_last` is the previous mediaTime,
	// cleared on a reset so a new run does not read its jump as a fault.
	rvfc: 0, rvfc_n: 0, rvfc_dup: 0, rvfc_back: 0, rvfc_gap: 0,
	rvfc_maxgap_ms: 0, rvfc_last: null
};

// The MSE bounds audit and the track identity. The line goes through
// console.info under a prefix the Qt shell routes to
// ~/.local/state/jawnos/mse.log, so a night that ends in a black window leaves
// the last buffered span and queue on disk.
function musicVideoMseLog(text) {
	try { console.info('jawnos-mse: ' + text); } catch (e) {}
	// WebKitGTK >= 2.52 removed the console-message signal the shells
	// routed this to mse.log with, so beacon the same line to the Manager
	// (throttled: the tick already writes at most every 10 s, resets can
	// burst). Best-effort; a missing route must never break playback.
	try {
		var now = Date.now();
		if (musicVideoMseLog._beaconAt && now - musicVideoMseLog._beaconAt < 1000) { return; }
		musicVideoMseLog._beaconAt = now;
		fetch('/manager/music/mse_log', {
			method: 'POST', keepalive: true,
			headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
			body: 'text=' + encodeURIComponent('jawnos-mse: ' + text)
		}).catch(function () {});
	} catch (e) { }
}

function musicVideoMseSongKey(song) {
	if (!song) { return ''; }
	return String(song.file_uuid || song.file || '');
}

// The renderer's own frame census. requestVideoFrameCallback fires once for
// each frame the compositor presents, so its mediaTime is the one number the
// dropped-frame counter cannot give: the same mediaTime twice is a frame
// presented twice, a backward one is a reorder, and a jump wider than a frame
// is a skip. The counts are cumulative; the tick line carries them.
function musicVideoMsePresentFrame(meta, now) {
	var m = music_video_mse;
	if (!m || !meta || typeof meta.mediaTime !== 'number') { return; }
	var t = meta.mediaTime;
	var fps = (m.probe && m.probe.fps > 0) ? m.probe.fps : 25;
	var step = 1 / fps;
	if (m.rvfc_last != null) {
		var d = t - m.rvfc_last;
		if (Math.abs(d) < 0.0005) { m.rvfc_dup = (m.rvfc_dup || 0) + 1; }
		else if (d < -0.0005) { m.rvfc_back = (m.rvfc_back || 0) + 1; }
		else if (d > step * 1.5) {
			m.rvfc_gap = (m.rvfc_gap || 0) + 1;
			var ms = Math.round(d * 1000);
			if (ms > (m.rvfc_maxgap_ms || 0)) { m.rvfc_maxgap_ms = ms; }
		}
	}
	m.rvfc_last = t;
	m.rvfc_n = (m.rvfc_n || 0) + 1;
}

// Register the census once per overlay element, when the browser has the API.
function musicVideoMsePresentWatch() {
	var m = music_video_mse;
	var o = m.overlay;
	if (!o || m.rvfc || typeof o.requestVideoFrameCallback !== 'function') { return; }
	m.rvfc = 1;
	var tick = function(now, meta) {
		if (!m.overlay || m.overlay !== o) { return; }
		musicVideoMsePresentFrame(meta, now);
		try { o.requestVideoFrameCallback(tick); } catch (e) { m.rvfc = 0; }
	};
	try { o.requestVideoFrameCallback(tick); } catch (e) { m.rvfc = 0; }
}

function musicVideoMseLogTick() {
	var m = music_video_mse;
	if (!m.active) { return; }
	var now = Date.now();
	if (m.log_at && now - m.log_at < MUSIC_MSE_LOG_MS) { return; }
	m.log_at = now;
	var t = 0;
	try { t = (m.overlay && m.overlay.currentTime) || 0; } catch (e) {}
	var ov = m.overlay;
	var rs = 0, pz = '?', rate = 0;
	try { if (ov) { rs = ov.readyState || 0; pz = ov.paused ? 1 : 0; rate = ov.playbackRate || 0; } } catch (e) { }
	// The renderer's own counters, when it has them: a stream can be clean and
	// the picture still wrong, and these say which side dropped a frame.
	var dv = -1, tv = -1, wk = -1;
	try {
		if (ov && typeof ov.getVideoPlaybackQuality === 'function') {
			var vq = ov.getVideoPlaybackQuality();
			dv = vq.droppedVideoFrames; tv = vq.totalVideoFrames;
		}
	} catch (e) { }
	try { if (ov && typeof ov.webkitDecodedFrameCount === 'number') { wk = ov.webkitDecodedFrameCount; } } catch (e) { }
	musicVideoMseLog('tick file=' + m.file + ' song=' + m.song + ' stream=' + m.stream
		+ ' span=' + musicVideoMseBufferedSpan().toFixed(1)
		+ ' queue=' + m.queue.length + ' bytes=' + m.queue_bytes
		+ ' t=' + t.toFixed(1) + ' rs=' + rs + ' pz=' + pz + ' rate=' + rate
		+ ' anch=' + (m.anchored ? 1 : 0) + ' held=' + (m.held ? 1 : 0) + ' prim=' + (m.primary ? 1 : 0)
		+ ' resets=' + (m.resets || 0) + ' drops=' + (m.drops || 0)
		+ ' dv=' + dv + ' tv=' + tv + ' wk=' + wk
		+ ' rvfc=' + (m.rvfc_n || 0) + ' rdup=' + (m.rvfc_dup || 0)
		+ ' rback=' + (m.rvfc_back || 0) + ' rgap=' + (m.rvfc_gap || 0)
		+ ' rgapmax=' + (m.rvfc_maxgap_ms || 0));
}

function musicVideoMseSupported(codec, audio, container) {
	try {
		return !!(window.MediaSource && window.MediaSource.isTypeSupported
			&& window.MediaSource.isTypeSupported(musicVideoMseMime(codec, audio, container)));
	} catch (e) { return false; }
}

function musicVideoMseOriginal() {
	var v = (tree && tree.sound) ? tree.sound : null;
	if (v && v.tagName && v.tagName.toLowerCase() == 'video') { return v; }
	return (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
}

function musicVideoMseUrl() {
	var scheme = (location.protocol == 'https:') ? 'wss://' : 'ws://';
	return scheme + location.host + '/manager/music/video/mse';
}

// The overlay wears the original's class and inline style so it lands on the
// same rectangle in the corner, the theatre and a fullscreen. The enhancement
// classes are stripped on purpose: the engine's own picture is not re-filtered.
function musicVideoMseClass(v) {
	var out = [];
	var parts = String((v && v.className) || '').split(/\s+/);
	for (var i = 0; i < parts.length; i++) {
		var c = parts[i];
		if (!c || c == 'music_video_enhanced' || c == 'music_video_sharp') { continue; }
		out.push(c);
	}
	return out.join(' ');
}

function musicVideoMseLayout() {
	var m = music_video_mse;
	var v = m.original;
	if (!m.overlay || !v) { return; }
	// The native picture owns the rectangle; the parked MSE element stays
	// hidden and un-dressed until a fallback stream asks for it again.
	if (typeof music_native_video != 'undefined' && music_native_video.showing) { return; }
	m.overlay.setAttribute('class', musicVideoMseClass(v));
	for (var i = 0; i < MUSIC_MSE_LAYOUT_ATTRS.length; i++) {
		var name = MUSIC_MSE_LAYOUT_ATTRS[i];
		var value = v.getAttribute ? v.getAttribute(name) : null;
		if (value === null) { m.overlay.removeAttribute(name); }
		else { m.overlay.setAttribute(name, value); }
	}
	var style = v.getAttribute ? (v.getAttribute('style') || '') : (v.style ? v.style.cssText : '');
	if (style && style.charAt(style.length - 1) != ';') { style += ';'; }
	// The black dress is the overlay's own cover, so it cannot be painted before
	// the overlay has a frame to show; the original #video stays visible until
	// then. `musicVideoMseReveal` lifts both once a frame is presented.
	style += 'pointer-events:none;';
	// A held frame is reason enough to stay on screen: the overlay is showing
	// its poster while the fresh source decodes, and hiding it would reveal the
	// blank parked #video behind it (the brief black flash of a long watch).
	if (m.revealed || m.freeze) { style += 'background:#000;'; }
	else { style += 'opacity:0;visibility:hidden;background:transparent;'; }
	m.overlay.setAttribute('style', style);
	musicVideoMseGeometry(style);
	if (m.still_el && m.overlay) { musicVideoMseStillDress(); }
}

// The copied inline style usually lands the overlay on #video exactly, but a
// dress that only a stylesheet applies (or a stale one) can leave it on another
// rectangle. When the measured boxes disagree, pin the overlay to the original's
// box in its offset parent's coordinates.
function musicVideoMseGeometry(style) {
	var m = music_video_mse;
	var v = m.original;
	var o = m.overlay;
	if (!v || !o || !v.getBoundingClientRect || !o.getBoundingClientRect) { return; }
	var vr = null, or = null;
	try { vr = v.getBoundingClientRect(); or = o.getBoundingClientRect(); } catch (e) { return; }
	if (!vr || !or || !(vr.width > 0 && vr.height > 0)) { return; }
	if (Math.abs(or.left - vr.left) <= 1 && Math.abs(or.top - vr.top) <= 1
		&& Math.abs(or.width - vr.width) <= 1 && Math.abs(or.height - vr.height) <= 1) {
		var tune = musicVideoMseObjectDress(v, o);
		if (tune) { o.setAttribute('style', style + tune); }
		return;
	}
	var parent = o.offsetParent || o.parentNode;
	if (!parent || !parent.getBoundingClientRect) { return; }
	var pr = null;
	try { pr = parent.getBoundingClientRect(); } catch (e) { return; }
	if (!pr) { return; }
	// The rects are viewport pixels, but the lengths set here are in the
	// overlay's own (possibly zoomed-window) lengths: inside a zoomed
	// window's contents a CSS pixel renders at the window zoom, so pinning
	// the raw rect difference undershoots toward the containing block's
	// origin at a zoom under 100% - in the corner thumbnail, where the
	// original sits right and low in its window, the engine picture then
	// stood up and left of the original as a second thumbnail. Divide by
	// each box's own zoom (its rect over its layout box; the parent's
	// border, counted unzoomed in clientLeft, is scaled back the same way).
	var zoom_o = (o.offsetWidth > 0 && or.width > 0) ? (or.width / o.offsetWidth) : 1;
	if (!(zoom_o > 0) || !isFinite(zoom_o)) { zoom_o = 1; }
	var zoom_p = (parent.offsetWidth > 0 && pr.width > 0) ? (pr.width / parent.offsetWidth) : 1;
	if (!(zoom_p > 0) || !isFinite(zoom_p)) { zoom_p = 1; }
	var fill = 'position:absolute;'
		+ 'left:' + ((vr.left - pr.left - (parent.clientLeft || 0) * zoom_p) / zoom_o) + 'px;'
		+ 'top:' + ((vr.top - pr.top - (parent.clientTop || 0) * zoom_p) / zoom_o) + 'px;'
		+ 'width:' + (vr.width / zoom_o) + 'px;height:' + (vr.height / zoom_o) + 'px;'
		// the measured box includes the copied border, so the width must too
		+ 'box-sizing:border-box;'
		+ 'max-width:none;max-height:none;right:auto;bottom:auto;margin:0;';
	if (typeof window.getComputedStyle == 'function') {
		var cs = null;
		try { cs = window.getComputedStyle(v); } catch (e) {}
		if (cs) {
			var fit = cs.objectFit || cs.getPropertyValue('object-fit');
			var position = cs.objectPosition || cs.getPropertyValue('object-position');
			if (fit) { fill += 'object-fit:' + fit + ';'; }
			if (position) { fill += 'object-position:' + position + ';'; }
		}
	}
	o.setAttribute('style', style + fill);
}

// The overlay's own stylesheet says object-fit:contain; the original may be
// drawn with another fit, so copy the original's computed pair when they differ.
function musicVideoMseObjectDress(v, o) {
	if (typeof window.getComputedStyle != 'function') { return ''; }
	var cs = null, os = null;
	try { cs = window.getComputedStyle(v); } catch (e) { return ''; }
	try { os = window.getComputedStyle(o); } catch (e) {}
	if (!cs) { return ''; }
	var out = '';
	var fit = cs.objectFit || cs.getPropertyValue('object-fit');
	var ofit = os ? (os.objectFit || os.getPropertyValue('object-fit')) : '';
	if (fit && fit != ofit) { out += 'object-fit:' + fit + ';'; }
	var pos = cs.objectPosition || cs.getPropertyValue('object-position');
	var opos = os ? (os.objectPosition || os.getPropertyValue('object-position')) : '';
	if (pos && pos != opos) { out += 'object-position:' + pos + ';'; }
	return out;
}

// Show the overlay only after one of its own frames has been painted. The
// anchor has already parked it on the buffered start; the next animation frame
// is the first the compositor can show, so the original stays visible until
// then instead of a black cover over it.
function musicVideoMseReveal() {
	var m = music_video_mse;
	if (!m.overlay || m.revealed || m.reveal_requested) { return; }
	m.reveal_requested = true;
	var raf = (window && typeof window.requestAnimationFrame == 'function')
		? function(fn) { window.requestAnimationFrame(fn); }
		: function(fn) { setTimeout(fn, 16); };
	raf(function() {
		m.reveal_requested = false;
		if (!m.active || !m.overlay || m.revealed) { return; }
		if (m.overlay.readyState < 2) {
			// The anchor's own park can drop readyState while that seek decodes,
			// so a one-shot frame would be lost and the overlay would stay hidden
			// for the whole run. Try the next frame instead.
			musicVideoMseReveal();
			return;
		}
		m.revealed = true;
		m.freeze = '';
		// A real frame is on screen again: the pause still's job is done --
		// unless this reveal is a paused restore, where the element may
		// never paint its paused frame (WebKitGTK) and the still is the
		// only picture. Then (re)show it from the frame just presented.
		if (typeof music_video_want_play != 'undefined' && !music_video_want_play && !m.resume
			&& typeof musicVideoMsePauseStillShow == 'function') {
			musicVideoMsePauseStillShow();
		}
		else if (typeof musicVideoMsePauseStillClear == 'function') { musicVideoMsePauseStillClear(); }
		try { m.overlay.removeAttribute('poster'); } catch (e) {}
		// This is now the freshest frame on screen: remember it so the next seek
		// still has a curtain to fall back to if its own capture comes back empty.
		musicVideoMseRememberFrame();
		musicVideoMseLayout();
	});
}

// Keep the freshest frame this run has presented. A seek's own capture is the
// accurate one (the frame on screen at that instant); this refresh on a reveal
// gives the next seek a fallback if its capture comes back empty.
function musicVideoMseRememberFrame() {
	var m = music_video_mse;
	if (!m.overlay || (m.overlay.readyState || 0) < 2) { return; }
	var frame = musicVideoMseCaptureFrame();
	if (frame) { m.last_frame = frame; }
}

// The engine cut to the next episode. The stream and the picture continue, so
// only the queue and the file-relative readouts change.
function musicVideoMseProgram(d) {
	var m = music_video_mse;
	if (!m.active) { return; }
	var start = (typeof d.start === 'number' && isFinite(d.start)) ? d.start : 0;
	m.program_start = start > 0 ? start : 0;
	if (d.video_codec || d.duration) { m.probe = d; }
	if (tree && tree.songs && tree.songs.length > 1) {
		tree.past_songs = tree.past_songs || [];
		tree.past_songs.push(tree.songs.shift());
	}
	if (tree) {
		var row = (tree.songs && tree.songs[0]) ? tree.songs[0] : null;
		tree.current_track = row
			? ((typeof musicSongKey == 'function') ? musicSongKey(row) : String(row.file || ''))
			: '';
	}
	try { if (typeof playing_now == 'function') { playing_now('update'); } } catch (e) {}
	try {
		if (typeof musicTrackEnrich === 'function' && typeof musicSongKey === 'function' && tree && tree.songs && tree.songs[0]) {
			musicTrackEnrich(musicSongKey(tree.songs[0]));
		}
	} catch (e) {}
	try { if (typeof musicIntroRefresh === 'function') { musicIntroRefresh(); } } catch (e) {}
}

// Grab the frame the overlay is showing, so a reset that is not a teardown
// can keep it on screen: a fresh MSE has no frame yet, and revealing the
// parked blank #video is the brief black flash a long watch used to show.
// The canvas is same-origin (the MSE blob), so it is not tainted; a browser
// that refuses the draw simply shows the reset as before.
function musicVideoMseCaptureFrame() {
	var m = music_video_mse;
	var o = m.overlay;
	if (!o || typeof document == 'undefined' || typeof document.createElement != 'function') { return ''; }
	try {
		var w = o.videoWidth || 0, h = o.videoHeight || 0;
		if (!w || !h) { return ''; }
		var c = document.createElement('canvas');
		var ctx = (c && typeof c.getContext == 'function') ? c.getContext('2d') : null;
		if (!c || !ctx || typeof ctx.drawImage != 'function') { return ''; }
		// A poster only has to cover the element, so bound the memory a 4K frame
		// would hold: scale the longest side down to 1280 before the JPEG.
		var scale = Math.min(1, 1280 / Math.max(w, h));
		var cw = Math.max(1, Math.round(w * scale));
		var ch = Math.max(1, Math.round(h * scale));
		c.width = cw;
		c.height = ch;
		ctx.drawImage(o, 0, 0, cw, ch);
		// A frame the compositor has not presented yet draws as pure black
		// (WebKitGTK paused MSE after a reload). That grab is no still at
		// all, so refuse it and let the caller retry or fall back; a canvas
		// that cannot be sampled simply skips the check.
		try {
			if (typeof ctx.getImageData == 'function') {
				var px = ctx.getImageData(0, 0, cw, ch).data;
				var brightest = 0;
				for (var pi = 0; pi < px.length; pi += 16) {
					var lum = (px[pi] || 0) + (px[pi + 1] || 0) + (px[pi + 2] || 0);
					if (lum > brightest) { brightest = lum; }
					if (brightest >= 24) { break; }
				}
				if (brightest < 24) { return ''; }
			}
		} catch (e) {}
		return (typeof c.toDataURL == 'function') ? c.toDataURL('image/jpeg', 0.7) : '';
	} catch (e) { return ''; }
}

// The pause still wears the overlay's dress (class and pinned style), so it
// lands on exactly the rectangle the live picture used, in the corner, the
// theatre and fullscreen alike.
function musicVideoMseStillDress() {
	var m = music_video_mse;
	var el = m.still_el;
	if (!el || !m.overlay || !m.original) { return; }
	try {
		el.setAttribute('class', musicVideoMseClass(m.original));
		var style = m.overlay.getAttribute('style') || '';
		// The overlay's black background is its own cover; the still is the
		// picture itself, so transparent is honest if layout ever hides it.
		el.setAttribute('style', style);
		try {
			el.style.opacity = '1';
			el.style.visibility = 'visible';
			if (el.style.display == 'none') { el.style.display = ''; }
		} catch (e2) {}
	} catch (e) {}
}

// Put the captured still over #video for the duration of a pause. The engine
// idles on a pause (no new fragments), and a long pause can lose the element's
// frame to a reset or a released run; the still is the same-origin canvas
// frame the freeze curtain already captures, shown as an <img> so it survives
// the overlay's own teardown. A native run has no DOM frame to capture (the
// shell holds its pipeline still instead), so this is a no-op there.
function musicVideoMsePauseStillShow(frame_override) {
	var m = music_video_mse;
	if (!m || !m.active || !m.overlay || !m.original) { return false; }
	if (!frame_override && typeof music_native_video != 'undefined' && music_native_video.showing) { return false; }
	var frame = frame_override || ((m.overlay.readyState || 0) >= 2 ? musicVideoMseCaptureFrame() : '');
	if (!frame) { frame = m.last_frame || ''; }
	if (!frame) {
		// No drawable frame yet: a paused restore anchors before the first
		// frame presents (and in WebKitGTK that grab is black). Retry while
		// the pause lasts instead of giving up black, and fall back to the
		// server's frame at this second when the budget runs out.
		musicVideoMsePauseStillRetry();
		return false;
	}
	musicVideoMsePauseStillCancel();
	var el = m.still_el;
	if (!el) {
		el = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_still') : document.getElementById('music_video_still'));
	}
	if (!el) {
		try { el = document.createElement('img'); } catch (e) { return false; }
		el.id = 'music_video_still';
		el.setAttribute('alt', '');
		el.setAttribute('aria-hidden', 'true');
	}
	try {
		el._music_still_key = String(m.file || '') + '|' + String(m.song || '');
		m.still_key = el._music_still_key;
		if (el.getAttribute('src') !== frame) { el.setAttribute('src', frame); }
		var parent = m.overlay.parentNode || m.original.parentNode;
		if (parent && el.parentNode !== parent) { parent.insertBefore(el, (m.overlay.nextSibling || null)); }
		else if (parent && m.overlay.nextSibling && el !== m.overlay.nextSibling && el.previousSibling !== m.overlay) {
			parent.insertBefore(el, m.overlay.nextSibling);
		}
	} catch (e) { return false; }
	m.still_el = el;
	if (frame && frame.indexOf('data:') == 0) { m.last_frame = frame; }
	musicVideoMseStillDress();
	return true;
}

// Retry the still capture while a pause lasts and no still is up yet. Bounded
// (30 x 300 ms); each try re-reads the element, so a frame that presents late
// is caught. A resume, a clear or a teardown cancels through the clear path.
function musicVideoMsePauseStillRetry() {
	var m = music_video_mse;
	if (!m || !m.active || m.still_el || m.still_timer) { return; }
	if (typeof music_video_want_play != 'undefined' && music_video_want_play) { return; }
	if ((m.still_tries || 0) >= 30) {
		m.still_tries = 0;
		musicVideoMsePauseStillThumb();
		return;
	}
	m.still_timer = setTimeout(function() {
		m.still_timer = null;
		if (!m.active || m.still_el) { return; }
		if (typeof music_video_want_play != 'undefined' && music_video_want_play) { return; }
		m.still_tries = (m.still_tries || 0) + 1;
		musicVideoMsePauseStillShow();
	}, 300);
	if (m.still_timer && m.still_timer.unref) { try { m.still_timer.unref(); } catch (e) {} }
}

function musicVideoMsePauseStillCancel() {
	var m = music_video_mse;
	if (!m) { return; }
	if (m.still_timer) { try { clearTimeout(m.still_timer); } catch (e) {} m.still_timer = null; }
	m.still_tries = 0;
}

// The server's own frame at the paused second, for a run whose picture cannot
// be captured from the page at all (a native paused restore: the shell window
// is hidden and the parked #video has no frame). Same element and dress as
// the captured still; the thumb decode is one ffmpeg frame, cached by the
// route. Cleared by the ordinary resume paths.
function musicVideoMsePauseStillThumb() {
	var m = music_video_mse;
	if (!m || !m.active || !m.file) { return false; }
	var at = (m.playhead > 0) ? m.playhead : (m.start || 0);
	if (tree && tree.sound && tree.sound.start_at > at) { at = tree.sound.start_at; }
	if (!(at >= 0) || !isFinite(at)) { at = 0; }
	var url = '/file_open?file=' + encodeURIComponent(m.file)
		+ '&thumb=ya&position=' + encodeURIComponent(at.toFixed(3));
	return musicVideoMsePauseStillShow(url);
}

function musicVideoMsePauseStillClear() {
	var m = music_video_mse;
	if (!m) { return; }
	musicVideoMsePauseStillCancel();
	var el = m.still_el;
	m.still_el = null;
	m.still_key = '';
	if (!el) {
		el = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_still') : null)
			|| (typeof document != 'undefined' ? document.getElementById('music_video_still') : null);
	}
	if (el && el.parentNode) { try { el.parentNode.removeChild(el); } catch (e) {} }
}

// The overlay is pinned to #video's box in pixels (musicVideoMseGeometry), so
// moving the window frame leaves it behind even though both are children of the
// same window. #video's own style observer covers a dress change; this one
// covers the frame's own geometry: a drag writes the window's inline left/top,
// a resize writes width/height, and a class change swaps the fullscreen dress.
// One observer per overlay, torn down with it.
function musicVideoMseWatchWind(v) {
	var m = music_video_mse;
	if (!v || typeof v.closest != 'function' || !window.MutationObserver) { return; }
	var wind = v.closest('.wind');
	if (!wind || m.wind_observer_el === wind) { return; }
	if (m.wind_observer) { try { m.wind_observer.disconnect(); } catch (e) {} }
	m.wind_observer = null;
	m.wind_observer_el = null;
	try {
		m.wind_observer = new window.MutationObserver(function() { musicVideoMseLayout(); });
		m.wind_observer.observe(wind, { attributes: true, attributeFilter: ['style', 'class'] });
		m.wind_observer_el = wind;
	} catch (e) { m.wind_observer = null; }
}

function musicVideoMseEnsureOverlay(v) {
	var m = music_video_mse;
	m.original = v;
	if (!m.overlay) {
		var o = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_mse') : document.getElementById('music_video_mse'));
		if (!o) {
			o = document.createElement('video');
			o.id = 'music_video_mse';
		}
		o.muted = true;
		o.defaultMuted = true;
		o.setAttribute('muted', '');
		o.setAttribute('playsinline', '');
		o.setAttribute('webkit-playsinline', '');
		// A fresh element defaults to volume 1.0. Until a later volume apply
		// pins the slider, the anchor can play it at full scale and the
		// level then steps down mid-track — the heard volume dip. Pin the
		// slider level now; the muted-picture path ignores it.
		try { o.volume = (typeof musicLocalVolume == 'function') ? musicLocalVolume() : 1; } catch (e) {}
		// Autoplay is not set here: a page reload that restores a paused video
		// must stay paused. The `stream` handler arms it only when the run's own
		// resume state says the person left it playing; the anchor plays explicitly.
		if (!o._music_mse_meta) {
			o._music_mse_meta = 1;
			o.addEventListener('loadedmetadata', function() { musicVideoMseSync(true); });
			// Setting currentTime onto the buffered range is what makes a source
			// with a non-zero timestampOffset produce a frame; re-check readiness
			// when the element reports decoded data.
			o.addEventListener('loadeddata', function() { musicVideoMseAnchorIfReady(); });
			o.addEventListener('canplay', function() { musicVideoMseAnchorIfReady(); });
		}
		if (v.parentNode && o.previousSibling !== v) { v.parentNode.insertBefore(o, v.nextSibling); }
		m.overlay = o;
		// A fresh element starts a new census; its old callback died with it.
		m.rvfc = 0;
		m.rvfc_last = null;
	}
	musicVideoMsePresentWatch();
	musicVideoMseWatchWind(v);
	musicVideoMseLayout();
	return m.overlay;
}

// The engine-primary overlay is the media element, so its play/pause is the
// person's transport. Mirror it on the play button: #video is parked and fires
// neither event, so without this the button stayed on "play" while the overlay
// already played (it took two presses to catch up).
function musicVideoPlayGlyph(playing) {
	if (typeof jawnosPauseIcon != 'function' || typeof jawnosPlayIcon != 'function') { return; }
	if (typeof $ != 'function') { return; }
	var mse_pick = function (sel) { return (typeof musicPick == 'function') ? musicPick(sel) : $(sel); };
	try { mse_pick('#play_logo').attr('src', playing ? jawnosPauseIcon() : jawnosPlayIcon()); } catch (e) {}
}

// The person's pause is marked just before the transport pauses the element,
// so the overlay's own pause handler can tell it apart from a browser or OS
// pause. The mark is short-lived: a pause event that never reaches this path
// cannot leak into a later automatic pause.
var music_video_user_pause_at = 0;
function musicVideoUserPauseMark() {
	music_video_user_pause_at = musicVideoWakeNow();
}
function musicVideoUserPauseClear() {
	music_video_user_pause_at = 0;
}
function musicVideoUserPauseTake() {
	var at = music_video_user_pause_at;
	music_video_user_pause_at = 0;
	if (!at) { return false; }
	var now = musicVideoWakeNow();
	return (now >= at && now - at < MUSIC_VIDEO_USER_PAUSE_MS);
}

function musicVideoMseListen() {
	var m = music_video_mse;
	var v = m.original;
	if (!v || m.handlers) { return; }
	var h = {};
	// The user's seek begins at `seeking`; ask the engine now so its ~300 ms
	// round trip overlaps the original element's own seek. The anchor parks the
	// sound at the engine's start on purpose, so its own seeking is not a seek.
	h.seeking = function() {
		// In primary #video is parked and never seeks; the overlay is the media.
		if (m.primary) { return; }
		if (m.anchoring && Math.abs((v.currentTime || 0) - (m.anchor_time || 0)) <= MUSIC_MSE_SEEK_EPSILON) {
			m.anchoring = false;
			return;
		}
		m.anchoring = false;
		musicVideoMseSeek();
	};
	// `seeked` is a confirmation of the seek already sent at `seeking`. It still
	// asks when it arrives alone (a dropped `seeking`): the target dedup in
	// musicVideoMseSeek keeps one engine seek per person's seek either way.
	h.seeked = function() {
		if (m.primary) { return; }
		if (m.anchoring && Math.abs((v.currentTime || 0) - (m.anchor_time || 0)) <= MUSIC_MSE_SEEK_EPSILON) {
			m.anchoring = false;
			return;
		}
		m.anchoring = false;
		musicVideoMseSeek();
	};
	h.loadedmetadata = function() { musicVideoMseSync(true); };
	h.play = function() {
		if (!m.primary) { musicVideoMseTransport('resume'); }
		musicVideoMseSync(true);
	};
	h.playing = function() { musicVideoMseSync(true); };
	h.pause = function() {
		if (m.primary) { return; }
		var user_pause = musicVideoUserPauseTake();
		musicVideoMseTransport('pause', user_pause);
		musicVideoMsePause();
	};
	h.ratechange = function() {
		// A native GStreamer picture ignores playbackRate. Leaving it up while
		// the sound and clock run at 2x would be a lie, so move this run back
		// to the MSE relay, which applies the element's own rate.
		if (m.native && typeof musicNativeVideoRateOk == 'function' && !musicNativeVideoRateOk()) {
			musicNativeVideoFallback(); return;
		}
		if (m.native && typeof musicNativeVideoCaptionCheck == 'function') {
			musicNativeVideoCaptionCheck();
		}
		musicVideoMseRate();
	};
	h.timeupdate = function() { musicVideoMseSync(false); musicVideoMseStallCheck(); };
	h.ended = function() { if (m.primary) { return; } musicVideoMseEndStream(); musicVideoMseStop(); };
	for (var k in h) { v.addEventListener(k, h[k]); }
	m.handlers = h;
	// When the overlay is the media element the person seeks it, not #video.
	// The initial park onto the buffered start (before the first anchor) is the
	// engine's own placement, not a seek, so it is ignored.
	if (m.overlay && m.overlay !== v && !m.overlay_handlers) {
		var oh = {};
		oh.seeking = function() {
			if (!musicVideoPrimary() || !m.anchored) { return; }
			// The anchor parks the element onto its buffered start; that prime is
			// the engine's own placement, not the person seeking, so it must not
			// send another engine seek.
			if (m.anchoring) { return; }
			musicVideoMseSeek();
		};
		oh.seeked = oh.seeking;
		oh.play = function() {
			if (!musicVideoPrimary()) { return; }
			music_video_want_play = 1;
			m.auto_paused = false;
			// A real play cancels any pause mark still inside its window, so a
			// pause-then-play before a sleep cannot make the sleep's own pause look
			// like the person stopping.
			musicVideoUserPauseClear();
			if (tree && tree.sound) { tree.sound.state = 1; }
			// A run can be up but have nothing on screen: a long pause can let its
			// relay die while the client keeps the element, and a reset can leave it
			// unanchored. The element's clock then runs over a black cover while the
			// subtitles advance. Rebuild the run at the paused second instead.
			var stale = (typeof musicVideoMsePictureStale == 'function' && musicVideoMsePictureStale());
			// This play may be the anchor's own prime; it is settled now, so a later
			// play is a real person action and must take the stale test again.
			m.anchoring = false;
			if (stale) { musicVideoMseReconnect(); }
			else { musicVideoMseTransport('resume'); }
			musicVideoPlayGlyph(true);
			if (typeof musicVideoGraphAttach == 'function') { try { musicVideoGraphAttach(); } catch (e) {} }
			// #video is parked with no source in this path, so it never fires the
			// 'playing' event its handler owns. That handler is where the track's
			// title, its seek readout interval and its chapters are set; without
			// it the previous track's title and clock stayed on screen when an
			// engine-only file (AVI/MPG) took over. Run it from the element that
			// actually plays.
			if (tree && tree.sound && typeof tree.sound.onplaying == 'function') {
				try { tree.sound.onplaying(); } catch (e) {}
			}
		};
		oh.pause = function() {
			if (!musicVideoPrimary()) { return; }
			musicVideoMseStateCancel();
			// Take the person's mark first: a reset can raise a pause of its own in
			// the same window, and the mark belongs to the person's pause, not to the
			// next one.
			var user_pause = musicVideoUserPauseTake();
			// A reset parks the element while it rebuilds the source, and that can
			// raise a pause of its own. It is not the person stopping, unless the
			// mark says it is: then the engine must idle too, or it keeps streaming
			// while the buffer grows to its 60 s reconnect.
			if (m.awaiting || m.reconnect_timer) {
				if (user_pause) {
					m.auto_paused = false;
					music_video_want_play = 0;
					if (tree && tree.sound) { tree.sound.state = 0; }
					musicVideoPlayGlyph(false);
					if (typeof musicPlaySessionStop == 'function') { musicPlaySessionStop(); }
					musicVideoMseTransport('pause', true);
					if (typeof playerCachePauseSave == 'function') { playerCachePauseSave(); }
				}
				return;
			}
			// A socket close while paused releases the run; the paused second is
			// what a later play must restart from. While the overlay is anchored
			// its clock is the truth; a reset has parked it at zero, so the last
			// presented second stands in.
			var at = m.anchored ? (m.overlay.currentTime || 0) : (m.playhead || 0);
			if (at > 0) {
				m.playhead = at;
				if (tree && tree.sound) { tree.sound.start_at = at; }
			}
			musicVideoMseTransport('pause', user_pause);
			// A pause the person asked for clears the intent and stays paused. A
			// pause with no user mark is the browser or the OS (a machine sleep, a
			// media suspend, an external pause): keep the intent and mark the run
			// auto-paused so the wake check resumes it at `at`.
			if (user_pause) {
				m.auto_paused = false;
				music_video_want_play = 0;
				if (tree && tree.sound) { tree.sound.state = 0; }
				musicVideoPlayGlyph(false);
				// The person's pause stops the appointment (the parked #video
				// handler above never runs in this path); an auto-pause leaves
				// it open for the wake to resume.
				if (typeof musicPlaySessionStop == 'function') { musicPlaySessionStop(); }
			} else {
				m.auto_paused = !!music_video_want_play;
			}
			// The pause is the last state before a version bump can reload the page;
			// write it now instead of waiting for the five-second beat.
			if (typeof playerCachePauseSave == 'function') { playerCachePauseSave(); }
		};
		oh.timeupdate = function() {
			if (!musicVideoPrimary() || !m.overlay) { return; }
			var at = m.overlay.currentTime || 0;
			if (at > 0) { m.playhead = at; }
		};
		oh.ended = function() {
			if (!musicVideoPrimary()) { return; }
			// The one-shot guard also disarms the fallback timer, so the real end
			// and the fallback cannot advance the queue twice.
			musicVideoMseFinished();
		};
		oh.canplay = function() { musicVideoMseAnchorIfReady(); };
		for (var k2 in oh) { m.overlay.addEventListener(k2, oh[k2]); }
		m.overlay_handlers = oh;
	}
	// The theatre rewrites #video's whole style attribute, and other paths do
	// the same; follow the element rather than each caller so the overlay keeps
	// the same rectangle after any dress change.
	if (window.MutationObserver) {
		try {
			m.observer = new window.MutationObserver(function() { musicVideoMseLayout(); });
			m.observer.observe(v, {
				attributes: true,
				attributeFilter: ['style', 'class', 'theatre_mode']
			});
		} catch (e) { m.observer = null; }
	}
	try { window.addEventListener('resize', musicVideoMseLayout); } catch (e) {}
	try { document.addEventListener('scroll', musicVideoMseLayout, true); } catch (e) {}
	try { document.addEventListener('fullscreenchange', musicVideoMseLayout); } catch (e) {}
	try { document.addEventListener('webkitfullscreenchange', musicVideoMseLayout); } catch (e) {}
}

function musicVideoMseUnlisten() {
	var m = music_video_mse;
	var v = m.original;
	if (v && m.handlers) {
		for (var k in m.handlers) {
			try { v.removeEventListener(k, m.handlers[k]); } catch (e) {}
		}
	}
	m.handlers = null;
	if (m.overlay && m.overlay_handlers) {
		for (var ko in m.overlay_handlers) {
			try { m.overlay.removeEventListener(ko, m.overlay_handlers[ko]); } catch (e) {}
		}
		m.overlay_handlers = null;
	}
	if (m.observer) {
		try { m.observer.disconnect(); } catch (e) {}
		m.observer = null;
	}
	if (m.wind_observer) {
		try { m.wind_observer.disconnect(); } catch (e) {}
		m.wind_observer = null;
	}
	m.wind_observer_el = null;
	try { window.removeEventListener('resize', musicVideoMseLayout); } catch (e) {}
	try { document.removeEventListener('scroll', musicVideoMseLayout, true); } catch (e) {}
	try { document.removeEventListener('fullscreenchange', musicVideoMseLayout); } catch (e) {}
	try { document.removeEventListener('webkitfullscreenchange', musicVideoMseLayout); } catch (e) {}
}

// The engine's timestamps are offset to the song time, so once the picture is
// anchored the two elements share a clock. `force` is a known reset (play, a
// new stream); otherwise the periodic 4 Hz correction only closes jitter. It
// adjusts the muted overlay's rate - never the audio's - so the picture catches
// up without a pitch shift or a jump, and it never has to close a constant lead
// because the stream start already removed that.
function musicVideoMseSync(force) {
	var m = music_video_mse;
	// A native picture has no MSE element to correct; the browser element is
	// the run's clock and the shell's window is placed by the rect reader.
	if (m.native) { return; }
	// Primary: one muxed element is both clocks, so there is no second element
	// to correct. Keep it playing while the person has it playing.
	if (m.primary) {
		if (m.anchored && m.overlay && m.overlay.paused
			&& music_video_want_play) {
			try { m.overlay.play(); } catch (e) {}
		}
		return;
	}
	var v = m.original;
	if (!m.active || !m.overlay || !v || !m.anchored) { return; }
	var base = v.playbackRate || 1;
	var t = v.currentTime;
	if (isFinite(t)) {
		var cur = 0;
		try { cur = m.overlay.currentTime || 0; } catch (e) {}
		var diff = cur - t;
		if (force || Math.abs(diff) > 0.5) {
			// A known reset, or a real desync rather than jitter, is rebased
			// directly; the overlay's bytes are already there to seek into.
			try { m.overlay.currentTime = t; } catch (e) {}
			try { m.overlay.playbackRate = base; } catch (e) {}
		} else if (Math.abs(diff) > 0.04) {
			// Jitter inside the gate: nudge the picture 5% toward the sound.
			try { m.overlay.playbackRate = base * (diff < 0 ? 1.05 : 0.95); } catch (e) {}
		} else {
			try { m.overlay.playbackRate = base; } catch (e) {}
		}
	} else {
		try { m.overlay.playbackRate = base; } catch (e) {}
	}
	if (!v.paused && !v.ended) { try { m.overlay.play(); } catch (e) {} }
}

// The song time of the picture's first decoded frame. The engine's timeline is
// shifted onto the song clock by `timestampOffset`, so the first buffered range
// begins at (or a few milliseconds after) the requested start; anchoring to the
// buffer's own start keeps the sound and the picture on the same frame even when
// the engine's first frame lands slightly after the request.
function musicVideoMseStartTime() {
	var m = music_video_mse;
	try {
		var b = m.overlay && m.overlay.buffered;
		if (b && b.length > 0) { return b.start(0); }
	} catch (e) {}
	return m.start || 0;
}

// Park the overlay on the first decoded frame. A fresh SourceBuffer has its
// timestampOffset at the song start, so media time zero has no data and the
// element would sit at readyState 1 forever; this moves currentTime onto the
// buffered range so the decoder produces a frame.
function musicVideoMseSeekToBuffered() {
	var m = music_video_mse;
	if (!m.overlay) { return; }
	var at = musicVideoMseStartTime();
	try {
		if (Math.abs((m.overlay.currentTime || 0) - at) > 0.001) { m.overlay.currentTime = at; }
	} catch (e) {}
}

// Release the pair only once the picture has a decodable frame at the start.
function musicVideoMseAnchorIfReady() {
	var m = music_video_mse;
	if (!m.active || !m.overlay || m.anchored) { return; }
	musicVideoMseSeekToBuffered();
	// Wait for HAVE_FUTURE_DATA, not merely current data: an audio-only first
	// fragment reaches 2 while the first video frame is still decoding, and
	// starting there left the picture behind the sound until a seek.
	if (m.overlay.readyState >= 3) {
		musicVideoMseAnchor();
		musicVideoMseReveal();
		return;
	}
	// A live stream that never reports HAVE_FUTURE_DATA must still show a
	// picture: after a short grace, start on current data rather than stall.
	if (m.overlay.readyState >= 2 && !m.anchor_grace && !m.anchored) {
		m.anchor_grace = setTimeout(function() {
			m.anchor_grace = null;
			if (m.active && !m.anchored && m.overlay && m.overlay.readyState >= 2) {
				musicVideoMseAnchor();
				musicVideoMseReveal();
			}
		}, 1000);
	}
}

// Arm the one-shot hold watchdog. A stream reply that holds the sound starts
// it; the anchor, a stop or a fresh source clears it. If it fires while the
// picture is still held and not anchored, the overlay gives up so the original
// element resumes the sound. This is only the safety net; the route's clock
// clear is what releases a healthy stream inside a second.
function musicVideoMseHoldWatch() {
	var m = music_video_mse;
	musicVideoMseHoldCancel();
	if (!m.active || !m.held || m.anchored) { return; }
	m.hold_timer = setTimeout(function() {
		m.hold_timer = null;
		if (m.active && m.held && !m.anchored) { musicVideoMseStop(); }
	}, MUSIC_MSE_HOLD_LIMIT_MS);
}
function musicVideoMseHoldCancel() {
	var m = music_video_mse;
	if (m.hold_timer == null) { return; }
	try { clearTimeout(m.hold_timer); } catch (e) {}
	m.hold_timer = null;
}

// Release the held sound and the decoded picture together at the stream start.
// This runs once per stream, after the first fragment has decoded; the engine
// owns the clock at that instant, so the constant encoder/fragment lead is
// removed instead of being chased by the periodic correction.
function musicVideoMseAnchor() {
	var m = music_video_mse;
	// Primary: the overlay (picture and sound) is the one clock to place.
	var clock = m.primary ? m.overlay : m.original;
	if (!m.active || !m.overlay || !clock || m.anchored) { return; }
	m.anchored = true;
	// An anchored run is a healthy run: refill the reconnect budget here, not
	// on the stream announcement (see the stream handler).
	m.reconnect_attempts = 0;
	m.held = false;
	musicVideoMseHoldCancel();
	var t = musicVideoMseStartTime();
	// The muted picture follows the browser's sound. If that sound is already
	// inside the freshly buffered range (a seek, or a track change), anchor the
	// picture at the sound's own second instead of the engine's buffered start,
	// so it neither lands a frame or two behind nor rewinds the sound.
	if (!m.primary && m.original) {
		var snd = m.original.currentTime || 0;
		var buf = null;
		try { buf = m.overlay && m.overlay.buffered; } catch (e) {}
		var inside = false;
		if (buf) {
			for (var bi = 0; bi < buf.length; bi++) {
				if (snd >= buf.start(bi) && snd <= buf.end(bi)) { inside = true; break; }
			}
		}
		if (inside) { t = snd; }
	}
	// A fresh engine stream can present a frame or two before its sound decoder
	// starts; a small forward seek (the manual seek that used to cure it) flushes
	// both tracks so they start together. Clamp it inside the buffered range.
	if (m.primary) {
		var end = 0;
		try { var b = m.overlay.buffered; if (b && b.length) { end = b.end(b.length - 1); } } catch (e) {}
		var prime = t + 0.1;
		if (end > t + 0.02) { prime = Math.min(prime, end - 0.02); }
		if (prime > t) { t = prime; }
	}
	m.anchor_time = t;
	if (t > 0) { m.playhead = t; }
	// The engine's run now sits at the buffered start; a delayed `seeked` from
	// the person's seek arrives at this time and must not trigger another one.
	m.seek_target = t;
	var before = clock.currentTime;
	m.anchoring = true;
	try { clock.currentTime = t; } catch (e) {}
	// Setting the same value fires no seeked, so do not leave the guard set.
	if (Math.abs((before || 0) - t) < 0.001) { m.anchoring = false; }
	if (!m.primary) {
		try { m.overlay.currentTime = t; } catch (e) {}
		try { m.overlay.playbackRate = m.original.playbackRate || 1; } catch (e) {}
	}
	// Pin the level before any play below: a recreated overlay still carries
	// the element default (1.0), so the anchor would start loud and the next
	// volume apply would step it down to the slider a few seconds in.
	if (typeof musicVolumeApply == 'function') { try { musicVolumeApply(); } catch (e) {} }
	if (m.resume) {
		try { m.overlay.play(); } catch (e) {}
		if (!m.primary) { try { m.original.play(); } catch (e) {} }
	}
	else {
		// A paused restore must hold its frame, even if an earlier autoplay
		// attribute or a pending play slipped through.
		try { m.overlay.pause(); } catch (e) {}
		// The engine has no pause of its own until we say so: a paused restore
		// must idle too, not decode frames the browser will never show.
		musicVideoMseTransport('pause');
	}
	// Primary: the parked #video has no source, so its paused state says nothing.
	// The person's play intent releases the overlay; a paused restore leaves it
	// paused.
	if (m.primary && music_video_want_play) {
		try { m.overlay.play(); } catch (e) {}
	}
	if (typeof musicVideoGraphAttach == 'function') { try { musicVideoGraphAttach(); } catch (e) {} }
}

function musicVideoMsePause() {
	var m = music_video_mse;
	if (!m.active || !m.overlay) { return; }
	try { m.overlay.pause(); } catch (e) {}
}

function musicVideoMseRate() {
	var m = music_video_mse;
	var v = m.original;
	if (!m.active || !m.overlay || !v) { return; }
	try { m.overlay.playbackRate = v.playbackRate || 1; } catch (e) {}
}

function musicVideoMseCloseSocket(sendStop) {
	var m = music_video_mse;
	var ws = m.ws;
	if (!ws) { return; }
	if (sendStop && ws.readyState == 1) { musicVideoMseControl('stop'); }
	m.ws = null;
	try { ws.close(); } catch (e) {}
}

function musicVideoMseControl(action, extra) {
	var m = music_video_mse;
	var ws = m.ws;
	if (!ws || ws.readyState != 1) { return; }
	var d = { type: 'control', action: action };
	if (extra) { for (var k in extra) { d[k] = extra[k]; } }
	try { ws.send(JSON.stringify(d)); } catch (e) {}
}

// The audio-engine path plays the sound in jawnos-audio, so its level is the
// transport's gain, not the overlay's volume. A slider drag sends one change
// per 250 ms; the route restarts the transport at its current position with the
// new gain. The level is read through a guard so the MSE block can also run
// alone (the node harness extracts it; the store page serves the same file).
function musicVideoAudioLevel() {
	return (typeof musicLocalVolume == 'function') ? musicLocalVolume() : 1;
}

// The muxed stream carries its own normalization as an ffmpeg filter, so the
// whole-track boost the browser graph would apply has to travel with it. The
// value is the baseline gain times the in-track leveller's makeup; the route
// puts it after the compressor and before a -1 dB limiter. Without it the
// engine path played much quieter than the same file on the browser element.
function musicVideoNormGain() {
	if (typeof music_normalize == 'undefined' || !music_normalize || music_normalize == 'off') { return 1; }
	if (typeof musicBaseline == 'undefined' || !musicBaseline || musicBaseline.mean == null) { return 1; }
	var makeup = (typeof musicLevellerMakeupDb == 'function')
		? Math.pow(10, musicLevellerMakeupDb(musicBaseline.mean) / 20) : 1;
	var gain = (musicBaseline.gain || 1) * makeup;
	if (!isFinite(gain) || gain < 1) { return 1; }
	return Math.min(64, gain);
}

// A cold track has no whole-track measurement yet, and the stream's gain is
// fixed when its encoder spawns. The start waits a short moment for it; a
// cached or prefetched next episode answers at once.
function musicVideoNormReady() {
	if (typeof music_normalize == 'undefined' || !music_normalize || music_normalize == 'off') { return true; }
	return !!(typeof musicBaseline != 'undefined' && musicBaseline && musicBaseline.mean != null);
}

// When the overlay's sound is taken into the Web Audio graph (a one-sided Me
// output, a manual Me delay, or a remote tap), that graph applies the equalizer,
// normalization and gain itself. The muxed stream must then stay raw or the
// effects are applied twice.
function musicVideoClientAudioFx() {
	return (typeof musicOverlayCaptureWanted == 'function' && musicOverlayCaptureWanted()) ? 1 : 0;
}

// The Music equalizer and normalization travel to the audio engine as its
// master rack when Engine mode plays the sound; the bands are the same dB the
// browser graph uses.
function musicAudioEqState() {
	var eq = (typeof music_equalizer != 'undefined' && music_equalizer) ? music_equalizer : {};
	var bands = Array.isArray(eq.bands) ? eq.bands.slice(0, 10) : [];
	return { bands: bands, bass: (typeof eq.bass == 'number') ? eq.bass : 0 };
}

// The audio-effects rack from the Audio drawer. The full rack (with the
// natural-unit mapping) lives outside the MSE block; the harness that extracts
// the block has no rack, so this guard returns none there.
function musicVideoAudioFxState() {
	return (typeof musicAudioFxState == 'function') ? musicAudioFxState() : [];
}

// A change to the equalizer, normalization or the audio rack goes to the route,
// which moves the engine's master rack and pedal inserts in place. Debounced:
// a slider drag sends one change per 300 ms.
var music_video_audio_fx_timer = null;
function musicVideoMseAudioFx(now) {
	// The engine-primary overlay is the media element in both audio paths. The
	// muxed (browser-audio) path needs the updated equalizer/normalization gain
	// stored for its next plan, and the Audio engine path applies it live.
	if (!musicVideoPrimary()) { return; }
	if (now) {
		musicVideoMseControl('audio_fx', {
			eq: musicAudioEqState(),
			normalize: (typeof music_normalize != 'undefined') ? music_normalize : 'off',
			norm_gain: musicVideoNormGain(),
			client_audio_fx: musicVideoClientAudioFx(),
			fx: musicVideoAudioFxState()
		});
		return;
	}
	if (music_video_audio_fx_timer) { clearTimeout(music_video_audio_fx_timer); }
	music_video_audio_fx_timer = setTimeout(function() {
		music_video_audio_fx_timer = null;
		musicVideoMseAudioFx(true);
	}, 300);
}
var music_video_level_timer = null;
function musicVideoMseLevel(now) {
	if (!musicVideoPrimary() || (music_video.local_audio || 'browser') != 'engine') { return; }
	if (now) { musicVideoMseControl('level', { value: musicVideoAudioLevel() }); return; }
	if (music_video_level_timer) { clearTimeout(music_video_level_timer); }
	music_video_level_timer = setTimeout(function() {
		music_video_level_timer = null;
		musicVideoMseLevel(true);
	}, 250);
}

// Idle the engine on a pause without tearing the run down: the stream, the
// MediaSource and the last frame all stay, so the paused picture keeps showing
// while the engine rests. Only a live, settled run takes a pause; the anchor's
// own initial #video pause must never reach the engine. A resume must reach a
// run that has not drawn a frame yet - a paused restore, or a reconnect parked
// at the playhead - or the engine would stay idle and the picture black while
// the element's clock ran on.
function musicVideoMseTransport(action, forced) {
	var m = music_video_mse;
	if (!m.active || !m.started) { return; }
	// The still attempt comes before the guard below: a paused restore's own
	// anchor pause arrives while the run is still awaiting its first frame,
	// which is exactly when the still must be armed (it retries until the
	// frame presents). The engine pause itself stays guarded.
	if (action == 'pause' && !m.native && typeof musicVideoMsePauseStillShow == 'function') {
		musicVideoMsePauseStillShow();
	}
	// A person's pause (forced) reaches a run that is rebuilding or has not drawn
	// a frame; the anchor's own pause and the browser's do not, or the engine
	// would idle before it can show the picture. A resume always reaches one.
	if (action == 'pause' && !forced && (m.awaiting || !m.anchored)) { return; }
	// The node harness extracts this function without the native block.
	var native = (typeof music_native_video != 'undefined') ? music_native_video : null;
	if (m.native) {
		// A browser-sound native run reads #video's clock. A native
		// audio-engine run has no browser clock: the state poll's jawn-audio
		// master second is the only truthful position, so use it when present.
		var at = (typeof musicNativeVideoClockTime == 'function')
			? musicNativeVideoClockTime()
			: (((m.original && m.original.currentTime) || 0));
		musicVideoMseControl(action, { time: at });
		if (action == 'pause') {
			m.resume = false;
			if (native) {
				native.suspended = true;
				if (native.audio_engine && native.clock) {
					native.clock.time = at;
					native.clock.paused = true;
					native.clock.at = Date.now();
				}
			}
			// Keep the picture as a held still: pause the shell pipeline in
			// place instead of hiding its window over the blank #video. Only
			// a run that is showing can hold; anything else hides as before.
			if (typeof musicNativeVideoHold == 'function' && native && native.showing && musicNativeVideoHold(true)) {
				native.suspended = true;
			}
			else if (typeof musicNativeVideoHide == 'function') { musicNativeVideoHide(true); }
		}
		else if (action == 'resume') {
			m.resume = true;
			// Read the held state before it is cleared below: a showing,
			// suspended run resumes its paused pipeline in place.
			var held = !!(native && native.showing && native.suspended);
			if (native) {
				native.suspended = false;
				if (native.audio_engine && native.clock) {
					native.clock.time = (typeof musicNativeVideoClockTime == 'function')
						? musicNativeVideoClockTime() : at;
					native.clock.paused = false;
					native.clock.at = Date.now();
				}
			}
			// A thumb still from a paused restore yields to the live picture
			// on a resume that is not rebuilding.
			if (!m.awaiting && !m.reconnect_timer && typeof musicVideoMsePauseStillClear == 'function') {
				musicVideoMsePauseStillClear();
			}
			// A held still resumes in place (pipeline PLAYING); a hidden or
			// never-shown run goes through the ordinary show.
			if (held && typeof musicNativeVideoHold == 'function' && musicNativeVideoHold(false)) {
				native.suspended = false;
			}
			else if (typeof musicNativeVideoShow == 'function') { musicNativeVideoShow(); }
		}
		return;
	}
	// A resume that is not rebuilding yields the still to the live stream; a
	// rebuilding run keeps it until its reveal, exactly as the freeze poster
	// does. (The pause still itself is attempted above, before the guard.)
	if (action == 'resume' && !m.awaiting && !m.reconnect_timer && typeof musicVideoMsePauseStillClear == 'function') { musicVideoMsePauseStillClear(); }
	musicVideoMseControl(action, {
		time: m.anchored ? ((m.overlay && m.overlay.currentTime) || 0) : (m.playhead || m.start || 0)
	});
}

// Forget a pending liveness ask without calling its callback: a stop or a new
// run owns the answer now.
function musicVideoMseStateCancel() {
	var m = music_video_mse;
	if (!m || !m.state_check) { return; }
	if (m.state_check.timer) { try { clearTimeout(m.state_check.timer); } catch (e) {} }
	m.state_check = null;
}

// Ask the route whether the run this picture belongs to is still up. `cb` gets
// true only when the engine is running, this route still owns it, its stream
// sink is the one this route dialled, and the stream id is the one the browser
// has on screen. A socket that looks open here but is dead on the machine (a
// suspended laptop, a recycled worker) never answers; the timer reports that
// as not alive so a play rebuilds instead of resuming nothing.
function musicVideoMseState(cb) {
	var m = music_video_mse;
	var ws = m && m.ws;
	if (!m || !m.active || !ws || ws.readyState != 1) {
		if (cb) { try { cb(false, null); } catch (e) {} }
		return false;
	}
	musicVideoMseStateCancel();
	var seq = (m.state_seq || 0) + 1;
	m.state_seq = seq;
	var check = { seq: seq, timer: null, done: false, finish: null };
	check.finish = function (alive, d) {
		if (check.done) { return; }
		check.done = true;
		if (check.timer) { try { clearTimeout(check.timer); } catch (e) {} }
		if (m.state_check === check) { m.state_check = null; }
		if (cb) { try { cb(!!alive, d || null); } catch (e) {} }
	};
	check.timer = setTimeout(function () {
		if (m.state_check === check) { m.state_check = null; }
		check.done = true;
		if (cb) { try { cb(false, null); } catch (e) {} }
	}, MUSIC_MSE_STATE_LIMIT_MS);
	// Node's test harness must not stay alive for a browser timer.
	if (check.timer && check.timer.unref) { try { check.timer.unref(); } catch (e) {} }
	m.state_check = check;
	musicVideoMseControl('state', { seq: seq });
	return true;
}

// A play on an engine-primary picture must not trust an element that still
// holds a paused MSE. Ask the route first: a live run only needs a resume, but
// a run the engine no longer has (or one stuck with no frame) is rebuilt at
// the second the person left. Returning false leaves the ordinary browser play
// path to the caller.
function musicVideoMsePlayCheck(at) {
	var m = music_video_mse;
	if (!m || !m.active || !musicVideoPrimary()) { return false; }
	if (at > 0) {
		m.playhead = at;
		if (tree && tree.sound) { tree.sound.start_at = at; }
	}
	// A run already rebuilding, or one still waiting for its first fragment,
	// will use the play intent when it anchors; a second ask would race it.
	if (m.awaiting || m.reconnect_timer || (m.started && !m.anchored)) { return true; }
	// No start is flying yet: an initial probe or a pending start will answer,
	// but a run with nothing behind it must be rebuilt rather than waited on.
	if (!m.started && !m.start_pending && !m.probe && m.start_timer == null) {
		music_video_want_play = 1;
		musicVideoMseReconnect();
		return true;
	}
	musicVideoMseState(function (alive) {
		if (!m.active || !musicVideoPrimary()) { return; }
		if (alive && !musicVideoMsePictureStale()) {
			musicVideoMseTransport('resume');
			if (m.overlay) { try { m.overlay.play(); } catch (e) {} }
			return;
		}
		music_video_want_play = 1;
		musicVideoMseReconnect();
	});
	return true;
}

// The probe has chosen a path, so ask the engine to plan and run. It fires once:
// a probe that repeats on a re-entry must not add a second start.
function musicVideoMseStartRun(force) {
	var m = music_video_mse;
	if (m.started) { return; }
	var ws = m.ws;
	// A socket that is not open yet keeps the chosen start pending; `onopen`
	// retries it after the hello, rather than dropping it silently.
	if (!ws || ws.readyState != 1) { m.start_pending = true; return; }
	// The muxed stream's normalization gain is fixed when its encoder spawns.
	// Wait a short moment for a cold track's whole-track measurement, so its
	// first play is not ~12 dB quiet; a cached or prefetched track answers at
	// once. The Audio engine path owns its own normalization, so it never waits.
	var audio_engine = (music_video.local_audio || 'browser') == 'engine' && !m.native_mux;
	var mux_sound = !audio_engine && m.primary && !!(m.probe && m.probe.audio_codec);
	if (!force && mux_sound && !musicVideoNormReady()) {
		if (!m.start_wait) {
			if (typeof musicBaselineStart == 'function') { musicBaselineStart(); }
			m.start_wait = setTimeout(function() {
				m.start_wait = null;
				musicVideoMseStartRun(true);
			}, 1500);
		}
		m.start_pending = true;
		return;
	}
	if (m.start_wait) { clearTimeout(m.start_wait); m.start_wait = null; }
	var fx = (typeof musicVideoFxPlan == 'function') ? musicVideoFxPlan() : null;
	var start = {
		level: musicVideoAudioLevel(),
		eq: musicAudioEqState(),
		normalize: (typeof music_normalize != 'undefined') ? music_normalize : 'off',
		norm_gain: musicVideoNormGain(),
		client_audio_fx: musicVideoClientAudioFx(),
		fx: musicVideoAudioFxState()
	};
	if (fx) { for (var fk in fx) { if (Object.prototype.hasOwnProperty.call(fx, fk)) { start[fk] = fx[fk]; } } }
	// A fallback from a native audio-engine run asks the route for a muxed,
	// non-audio-engine run explicitly. Without it the video-only plan would
	// keep the sound with the master that just died.
	if (m.native_mux) { start.audio_engine = 0; }
	// The browser-sound picture can be drawn by the shell instead of a relayed
	// MSE run. The engine still starts; the `stream` reply names a sink port
	// and carries no bytes. Any other path asks for the ordinary relay.
	if (typeof musicNativeVideoPathWanted == 'function' && musicNativeVideoPathWanted(m)) { start.native = true; }
	musicVideoMseControl('start', start);
	m.started = true;
}

// A probe has chosen a path, but the engine start waits for #video's metadata so
// the sound is loaded and the overlay anchors onto a live element.
function musicVideoMseRequestStart() {
	var m = music_video_mse;
	if (m.started) { return; }
	m.start_pending = true;
	musicVideoMseMaybeStart();
}

// Start the engine once the original reports metadata (a readyState past 0 or a
// real duration); until then arm the one short timer that gives up and leaves
// the browser path. Repeated metadata re-entries start only once.
function musicVideoMseMaybeStart() {
	var m = music_video_mse;
	if (!m.start_pending || m.started) { return; }
	var song = tree && tree.songs && tree.songs[0];
	// An engine-only row parks a blank #video with no source, so it will never
	// report metadata; the blank parked element is itself the ready signal.
	var engine_only = !!(song && typeof musicEngineOnlyFile == 'function'
		&& musicEngineOnlyFile(song.file) && (music_video.local_engine || 'compat') != 'browser');
	var v = m.original;
	var blank = !!(v && v.getAttribute && !v.getAttribute('src'));
	// A primary run needs no #video metadata: the engine owns picture and sound and
	// the source was probed server-side. That also covers a container the browser
	// cannot demux but which is not on the blanked engine-only list (3GP, MKV).
	// Only the muted-picture rows wait for the browser element that carries sound.
	var ready = !!m.primary || (engine_only && blank)
		|| !!(v && ((v.readyState || 0) >= 1 || (isFinite(v.duration) && v.duration > 0)));
	if (ready) {
		m.start_pending = false;
		musicVideoMseStartTimerCancel();
		musicVideoMseStartRun();
		return;
	}
	if (m.start_timer != null) { return; }
	m.start_timer = setTimeout(function() {
		m.start_timer = null;
		if (m.active && m.start_pending && !m.started) { musicVideoMseStop(); }
	}, MUSIC_MSE_START_LIMIT_MS);
}

function musicVideoMseStartTimerCancel() {
	var m = music_video_mse;
	if (m.start_timer == null) { return; }
	try { clearTimeout(m.start_timer); } catch (e) {}
	m.start_timer = null;
}

function musicVideoMseResetSource() {
	var m = music_video_mse;
	// Capture the run being dropped before the queue/source below are cleared:
	// the log line is the record a night's black window is read from.
	var span = musicVideoMseBufferedSpan();
	var queued = (m.queue && m.queue.length) || 0;
	var queued_bytes = m.queue_bytes || 0;
	// A reset that is not a teardown keeps the picture: the frame on screen now
	// becomes the overlay's poster until the fresh stream decodes.
	if (!m.freeze && m.revealed && m.overlay && (m.overlay.readyState || 0) >= 2) {
		m.freeze = musicVideoMseCaptureFrame();
		// A successful capture is the newest good frame; keep it for a later seek
		// whose own capture may fail at that instant.
		if (m.freeze) { m.last_frame = m.freeze; }
	}
	musicVideoMseHoldCancel();
	if (m.start_wait) { try { clearTimeout(m.start_wait); } catch (e) {} m.start_wait = null; }
	if (m.anchor_grace) { try { clearTimeout(m.anchor_grace); } catch (e) {} m.anchor_grace = null; }
	m.queue = [];
	// A prune's remove is in flight on the SourceBuffer that is about to be
	// dropped, and its updateend will never run: clear the flag with the source,
	// or pruning would stay disabled for the rest of the session.
	m.pruning = false;
	// A fresh source has no end yet: drop any pending end and its fallback.
	m.end_pending = false;
	m.end_advanced = false;
	m.end_last = 0;
	if (m.end_timer != null) { try { clearTimeout(m.end_timer); } catch (e) {} m.end_timer = null; }
	m.stall_at = 0;
	m.last_ov = null;
	m.rvfc_last = null;
	musicVideoMseLog('reset file=' + m.file + ' song=' + m.song + ' stream=' + m.stream
		+ ' span=' + span.toFixed(1) + ' queue=' + queued + ' bytes=' + queued_bytes
		+ ' resets=' + ((m.resets || 0) + 1));
	m.resets = (m.resets || 0) + 1;
	m.queue_bytes = 0;
	m.stream = '';
	// The new source has no frame yet. When the reset kept (or fell back to) a
	// presented frame it is the poster; otherwise stay hidden until the next
	// fragment decodes.
	m.revealed = false;
	m.reveal_requested = false;
	if (m.overlay) {
		// The seek curtain: this reset could not always grab the frame on screen
		// (a transient below current data, a refused canvas), so fall back to the
		// last frame the run held. Either way the overlay stays painted while the
		// fresh source decodes; hiding it would expose the parked blank #video.
		if (!m.freeze && m.last_frame) { m.freeze = m.last_frame; }
		if (m.freeze) { try { m.overlay.setAttribute('poster', m.freeze); } catch (e) {} }
		else { try { m.overlay.removeAttribute('poster'); } catch (e) {} }
		musicVideoMseLayout();
	}
	if (m.sb) {
		try { m.sb.removeEventListener('updateend', musicVideoMseAppended); } catch (e) {}
		m.sb = null;
	}
	m.ms = null;
	if (m.overlay) {
		try { m.overlay.removeAttribute('src'); } catch (e) {}
		try { m.overlay.load(); } catch (e) {}
	}
	if (m.url) { try { URL.revokeObjectURL(m.url); } catch (e) {} m.url = ''; }
}

function musicVideoMseEndStream() {
	var m = music_video_mse;
	// The `end` frame is not a one-shot: it can arrive before `sourceopen` has
	// created the SourceBuffer, or while the buffer is `updating` and
	// endOfStream() throws. Remember it and retry from those two edges instead
	// of dropping it (a dropped end stalled the tail and never advanced).
	m.end_pending = true;
	musicVideoMseMaybeEnd();
}

// End the source only when it is ready for it. An end before `sourceopen` waits
// for `m.ms`; an end while a fragment is queued flushes first; an end while the
// SourceBuffer is `updating` waits for the next updateend (which calls this
// again). A throw leaves the request pending rather than losing it.
function musicVideoMseMaybeEnd() {
	var m = music_video_mse;
	if (!m.active || !m.end_pending) { return; }
	// The source is made on the `stream` reply; an end that beat it just waits.
	if (!m.ms) { return; }
	if (m.ms.readyState == 'ended') { m.end_pending = false; return; }
	if (m.ms.readyState != 'open') { return; }
	if (m.queue.length) { musicVideoMseFlush(); return; }
	// endOfStream() throws InvalidStateError while an append or remove is in
	// flight; the updateend that follows retries this same call.
	if (m.sb && m.sb.updating) { return; }
	try {
		m.ms.endOfStream();
		m.end_pending = false;
		musicVideoMseEndArm();
	} catch (e) {
		// sourceopen or an updateend is still ahead; leave it pending for them.
	}
}

// The source is ended, so the element plays its buffered tail and should raise
// `ended`. Arm one fallback for the case that event never arrives (a tail that
// stalls at the very end). The read-ahead can leave a tail longer than this
// grace, so the timer only advances a clock that has actually stopped: while
// the overlay is still moving it re-arms, and a person who paused at the end is
// left where they are instead of being pushed into the next episode.
function musicVideoMseEndArm() {
	var m = music_video_mse;
	if (m.end_timer != null) { try { clearTimeout(m.end_timer); } catch (e) {} m.end_timer = null; }
	if (m.end_advanced) { return; }
	// Anchor the tail test at the second the element is showing when the end is
	// armed, so the first beat measures movement since now, not since zero.
	if (m.overlay) { try { m.end_last = m.overlay.currentTime || 0; } catch (e) {} }
	m.end_timer = setTimeout(function() {
		m.end_timer = null;
		// Only the primary overlay's end advances the queue. In the muted-picture
		// path the browser element owns the sound and its own `ended` advances at
		// the real end, so a fallback there would cut the read-ahead tail short.
		if (!m.active || !m.primary || m.end_advanced) { return; }
		if (!music_video_want_play) { return; }
		var now = 0, ended = false;
		try { now = m.overlay.currentTime || 0; ended = !!m.overlay.ended; } catch (e) {}
		// A run that started at the head of the file and never presented a frame is
		// a failed start, not the end of the episode. Rebuild it instead of spending
		// the next queue row; a start at a nonzero seek may legitimately be a short
		// tail and keeps the ordinary advance.
		if (!ended && !m.anchored && !(m.start > 0.5)) { musicVideoMseReconnect(); return; }
		// Still playing the tail: let it finish and check again.
		if (!ended && now > (m.end_last || 0) + 0.05) {
			m.end_last = now;
			musicVideoMseEndArm();
			return;
		}
		m.end_last = now;
		musicVideoMseFinished();
	}, MUSIC_MSE_END_FALLBACK_MS);
	// Node's test harness must not stay alive for a browser timer.
	if (m.end_timer && m.end_timer.unref) { try { m.end_timer.unref(); } catch (e) {} }
}

// The one place the queue is advanced from the media's end. Both the overlay's
// `ended` event and the fallback timer call it, so a late event after the
// fallback (or the reverse) cannot advance twice or leave the player stopped.
function musicVideoMseFinished() {
	var m = music_video_mse;
	if (m.end_advanced) { return; }
	m.end_advanced = true;
	if (m.end_timer != null) { try { clearTimeout(m.end_timer); } catch (e) {} m.end_timer = null; }
	m.end_pending = false;
	if (tree && tree.sound && typeof tree.sound.onended == 'function') { tree.sound.onended(); }
	else { musicVideoMseStop(); }
}

function musicVideoMseOpenSource(codec, audio, container, mime) {
	var m = music_video_mse;
	if (!m.overlay || m.ms) { return; }
	m.codec = codec || MUSIC_MSE_CODEC;
	m.audio = audio || '';
	m.container = container || 'video/mp4';
	// Prefer the route's own full type; otherwise build it from the parts. A
	// browser that cannot take the audio declaration still gets the picture.
	m.mime = mime || musicVideoMseMime(m.codec, m.audio, m.container);
	if (!musicVideoMseSupported(m.codec, m.audio, m.container)) {
		if (m.audio) {
			m.audio = '';
			m.mime = musicVideoMseMime(m.codec);
		}
	}
	if (!musicVideoMseSupported(m.codec, m.audio, m.container)) {
		m.codec = MUSIC_MSE_CODEC;
		m.audio = '';
		m.container = 'video/mp4';
		m.mime = musicVideoMseMime();
	}
	try { m.ms = new window.MediaSource(); } catch (e) { musicVideoMseStop(); return; }
	try {
		m.url = URL.createObjectURL(m.ms);
		m.overlay.src = m.url;
	} catch (e) { musicVideoMseStop(); return; }
	var ms = m.ms;
	ms.addEventListener('sourceopen', function() {
		if (m.ms !== ms) { return; }
		try {
			m.sb = ms.addSourceBuffer(m.mime);
			// 'segments' is the default mode; an engine whose SourceBuffer
			// rejects the assignment (WebKitGTK builds vary) must not lose
			// the whole stream to it.
			try { m.sb.mode = 'segments'; } catch (e) { }
			// The engine's fMP4 timeline starts at zero; the route's `start` is
			// the song position, so shift the appended data onto that clock.
			try { m.sb.timestampOffset = m.start || 0; } catch (e) { }
			// Reassigning the element's src to a fresh MediaSource makes
			// WebKitGTK's GStreamer backend drop the element volume back to
			// its 1.0 default; re-pin the slider level for the new source.
			if (typeof musicVolumeApply == 'function') { try { musicVolumeApply(); } catch (e) { } }
			// A fresh buffer's media time starts at zero, but the picture's data
			// begins at the song start; park the element there so the first
			// fragment decodes instead of leaving currentTime at 0.
			// Park on the first landed fragment, not now: parking before any
			// data is a no-op seek in WebKitGTK (element stays at 0, before
			// the buffered range, black picture with live captions).
			if (m.start) {
				// Retry the park on each updateend until it lands (and stop
				// once anchored): a park issued before any media is buffered
				// is a no-op seek in WebKitGTK - the element stays at 0 in
				// front of the buffered range and never presents a frame,
				// however long the stream runs (laptop, 2026-12-12).
				var parkUntilLanded = function () {
					if (m.anchored || !m.sb) { return; }
					try {
						if (m.sb.buffered && m.sb.buffered.length
							&& Math.abs((m.overlay.currentTime || 0) - m.start) > 0.5) {
							m.overlay.currentTime = m.start;
						}
					} catch (e) { }
				};
				m.sb.addEventListener('updateend', parkUntilLanded);
			}
			m.sb.addEventListener('updateend', musicVideoMseAppended);
		} catch (e) { musicVideoMseStop(); return; }
		musicVideoMseFlush();
		// An `end` that arrived before this source existed is played now.
		musicVideoMseMaybeEnd();
	});
}

function musicVideoMseFlush() {
	var m = music_video_mse;
	if (!m.active || !m.sb || m.sb.updating) { return; }
	// The idle edge is the safest moment to prune: an updateend that starts the
	// next append would make the prune bail on `updating`, and a stream whose
	// queue never quite empties would otherwise never prune at all.
	if (!m.queue.length) { musicVideoMsePrune(); return; }
	var chunk = m.queue.shift();
	m.queue_bytes = Math.max(0, (m.queue_bytes || 0) - ((chunk && chunk.byteLength) || 0));
	try {
		m.sb.appendBuffer(chunk);
	} catch (e) {
		if (e && (e.name == 'QuotaExceededError' || e.code == 22)) {
			// drop what has already played, then try this chunk once more; a
			// prune left in flight must not disable the next one
			m.pruning = false;
			try {
				var t = (m.overlay && m.overlay.currentTime) || 0;
				var keepFrom = Math.max(1, t - 1);
				if (keepFrom <= 1) { musicVideoMseReconnect(); return; }
				m.sb.remove(Math.max(0, t - 30), keepFrom);
				m.queue.unshift(chunk);
				m.queue_bytes += (chunk && chunk.byteLength) || 0;
			} catch (e2) { musicVideoMseReconnect(); }
			return;
		}
		// A fragment the browser refuses is a broken run, not the end of the
		// picture: reconnect and re-anchor instead of showing a black #video.
		musicVideoMseReconnect();
	}
}

function musicVideoMsePrune() {
	var m = music_video_mse;
	if (!m.active || !m.sb || m.sb.updating || m.pruning || m.awaiting || !m.overlay) { return; }
	var start, t;
	try {
		var b = m.overlay.buffered;
		if (!b || b.length == 0) { return; }
		start = b.start(0);
		t = m.overlay.currentTime || 0;
	} catch (e) { return; }
	var keepFrom = t - MUSIC_MSE_KEEP;
	if (keepFrom <= start + 1) { return; }
	m.pruning = true;
	try { m.sb.remove(start, keepFrom); } catch (e) { m.pruning = false; }
}

// The buffered span of the live picture. A working prune keeps this near
// MUSIC_MSE_KEEP; anything much larger means the prune did not run.
function musicVideoMseBufferedSpan() {
	var m = music_video_mse;
	try {
		var b = m.overlay && m.overlay.buffered;
		if (!b || !b.length) { return 0; }
		return b.end(b.length - 1) - b.start(0);
	} catch (e) { return 0; }
}

// A hard ceiling independent of the prune: a live stream that holds minutes of
// encoded picture is the black-window path, so reconnect at the picture's own
// second instead of waiting for the browser's media quota (or a CHECK) to fire.
function musicVideoMseBoundCheck() {
	var m = music_video_mse;
	if (!m.active || m.awaiting || !m.overlay) { return; }
	var span = musicVideoMseBufferedSpan();
	if (span > MUSIC_MSE_BUFFER_MAX) {
		m.drops = (m.drops || 0) + 1;
		musicVideoMseLog('bound span=' + span.toFixed(1) + ' max=' + MUSIC_MSE_BUFFER_MAX
			+ ' queue=' + m.queue.length + ' bytes=' + m.queue_bytes
			+ ' drops=' + m.drops);
		musicVideoMseReconnect();
	}
}

// A frozen picture must not stay frozen: if the overlay's own clock has not
// moved while the browser's sound plays, reconnect the engine run at the
// sound's second (the hello carries it). A live stream can wedge - a lost
// fragment, a dropped relay write - and a silent freeze is the worst outcome.
function musicVideoMseStallCheck(now) {
	var m = music_video_mse;
	if (!m.active || m.awaiting || !m.overlay) { return; }
	// The native picture has no MSE clock to stall; the browser element is the
	// run's clock and the shell owns the picture.
	if (m.native) { m.stall_at = 0; m.last_ov = null; return; }
	var playing;
	if (m.primary) {
		// The overlay is picture and sound: its own clock and play intent decide.
		playing = !!music_video_want_play && !m.overlay.paused && !m.overlay.ended && !m.overlay.seeking;
	} else {
		var v = m.original;
		playing = !!(v && !v.paused && !v.ended);
	}
	if (!playing || !m.anchored) { m.stall_at = 0; m.last_ov = null; return; }
	// The engine has already ended the file and the source is playing its tail
	// out. A stalled tail is what the end fallback owns; reconnecting here would
	// race it and restart a run at the tail's last second.
	if (m.end_pending || m.end_advanced || m.end_timer != null) { m.stall_at = 0; m.last_ov = null; return; }
	var ovt = 0;
	try { ovt = m.overlay.currentTime || 0; } catch (e) {}
	now = now || Date.now();
	if (m.last_ov == null || Math.abs(ovt - m.last_ov) > 0.05) {
		if (m.primary && ovt > 0) { m.playhead = ovt; }
		m.last_ov = ovt;
		m.stall_at = now;
		return;
	}
	if (m.stall_at && now - m.stall_at > MUSIC_MSE_STALL_MS) {
		m.stall_at = now + 2000;
		// Primary has no independent sound clock to hold; reconnect the whole
		// run at the last presented second. The muted-picture path re-anchors
		// the picture on the browser sound, which is still running.
		if (m.primary) { musicVideoMseReconnect(); }
		else { musicVideoMseStop(); musicVideoMseStart(ovt); }
	}
}

// The wall clock as the wake detector reads it. Date.now() jumps forward when
// the machine sleeps or the tab is frozen, which no timer or media event
// reports.
function musicVideoWakeNow() {
	return (typeof Date !== 'undefined' && Date.now) ? Date.now() : 0;
}

// The second the picture was at: the live clock when it has one, else the last
// presented second a reset recorded, else the requested start.
function musicVideoWakePlayhead() {
	var m = music_video_mse;
	var clock = musicVideoClockEl() || (tree && tree.sound) || null;
	var at = 0;
	try { at = (clock && isFinite(clock.currentTime)) ? clock.currentTime : 0; } catch (e) { at = 0; }
	if (at <= 0.5 && m.playhead > 0.5) { at = m.playhead; }
	if (at <= 0.5 && tree && tree.sound && tree.sound.start_at > 0.5) { at = tree.sound.start_at; }
	return (at > 0.5) ? at : 0;
}

// After a sleep or a frozen tab, re-check the engine - but only for a person
// who was playing. A picture paused before the sleep stays paused at its
// second with the glyph on Play. A live run is resumed, a dead or replaced one
// is rebuilt at the playhead, and a run fully released while asleep is started
// again; all through the same path a play uses, never a second control.
function musicVideoWakeCheck(trigger) {
	var m = music_video_mse;
	if (!m || (!music_video_want_play && !m.auto_paused)) { return false; }
	var song = tree && tree.songs && tree.songs[0];
	if (!song || song.type != 'video') { return false; }
	if ((music_video.local_engine || 'compat') == 'browser') { return false; }
	if (typeof document != 'undefined' && document.hidden) { return false; }
	var now = musicVideoWakeNow();
	if (m.wake_at && now - m.wake_at < MUSIC_MSE_WAKE_COOLDOWN_MS) { return false; }
	m.wake_at = now;
	// The clock that stood still across the sleep is not a stall; the wake owns
	// the re-check, so start the watchdog's baseline afresh.
	m.stall_at = 0;
	m.last_ov = null;
	var at = musicVideoWakePlayhead();
	// A run still up: ask the route whether it survived the sleep. PlayCheck
	// resumes a live run, and rebuilds a dead or replaced one at `at`.
	if (m.active) {
		// The muted engine picture follows the browser sound, whose own element
		// resumes it; the wake only drives the engine-primary media element.
		if (!m.primary) { return false; }
		// The wake is itself the play intent: an automatic pause kept it set, and
		// a cleared intent with the auto mark still means "was playing".
		music_video_want_play = 1;
		m.auto_paused = false;
		if (at > 0) { m.playhead = at; }
		if (typeof musicVideoMsePlayCheck == 'function') { musicVideoMsePlayCheck(at); }
		return true;
	}
	// The run was released while asleep: start the engine again at the second
	// the person left, only for a row the engine owns.
	if (typeof musicVideoEngineResumeNeeded == 'function' && musicVideoEngineResumeNeeded()) {
		music_video_want_play = 1;
		m.auto_paused = false;
		if (at > 0) {
			m.playhead = at;
			if (tree && tree.sound) { tree.sound.start_at = at; }
		}
		musicVideoMseStart();
		musicVideoMseMaybeStart();
		return true;
	}
	return false;
}

// The secondary wake triggers. A page that really left and came back (hidden ->
// visible, or a restored page) is a wake even on a sleep too short for the
// poll's own gap. Focus or online while the page stayed visible is not: it only
// re-checks when the wall clock jumped. All of them stay silent for a paused
// player.
function musicVideoWakeEvent(kind) {
	var m = music_video_mse;
	if (!m || (!music_video_want_play && !m.auto_paused)) { return; }
	if (typeof document != 'undefined' && document.hidden) { return; }
	if (kind != 'visibility' && kind != 'pageshow') {
		var now = musicVideoWakeNow();
		if (!(m.last_tick && now - m.last_tick >= MUSIC_MSE_WAKE_GAP_MS)) { return; }
	}
	musicVideoWakeCheck(kind);
}

// Arm the wake triggers once. The listeners outlive any one run: a released
// engine row still needs a restart after the machine wakes.
var music_video_wake_armed = false;
function musicVideoWakeWatch() {
	if (music_video_wake_armed) { return; }
	music_video_wake_armed = true;
	try {
		if (typeof document != 'undefined' && document.addEventListener) {
			document.addEventListener('visibilitychange', function() {
				if (!document.hidden) { musicVideoWakeEvent('visibility'); }
			});
		}
	} catch (e) {}
	try {
		if (typeof window != 'undefined' && window.addEventListener) {
			window.addEventListener('pageshow', function() { musicVideoWakeEvent('pageshow'); });
			window.addEventListener('focus', function() { musicVideoWakeEvent('focus'); });
			window.addEventListener('online', function() { musicVideoWakeEvent('online'); });
		}
	} catch (e) {}
}

// The primary run needs its own watchdog: the overlay is the only clock, so a
// frozen element stops firing timeupdate. A wall-clock poll notices the quiet
// clock and reconnects; the chain stops with the run.
function musicVideoMseStallWatch() {
	var m = music_video_mse;
	if (!m || !m.active) { return; }
	m.stall_timer = setTimeout(function() {
		m.stall_timer = null;
		if (!m.active) { return; }
		var now = Date.now();
		// A jump far past the poll interval is the machine waking or the tab
		// thawing, not a slow frame. Re-check the engine once and skip the stall
		// test this tick, so the wake and the watchdog do not both rebuild.
		if (m.last_tick && now - m.last_tick >= MUSIC_MSE_WAKE_GAP_MS) {
			m.last_tick = now;
			musicVideoWakeCheck('clock');
			musicVideoMseStallWatch();
			return;
		}
		m.last_tick = now;
		musicVideoMseStallCheck(now);
		musicVideoMseStallWatch();
	}, MUSIC_MSE_STALL_POLL_MS);
	// Node's test harness must not stay alive for a browser timer.
	if (m.stall_timer && m.stall_timer.unref) { try { m.stall_timer.unref(); } catch (e) {} }
}

function musicVideoMseAppended() {
	var m = music_video_mse;
	// An updateend follows an append or a prune's remove; either way it is now
	// safe to touch the buffer again.
	m.pruning = false;
	// WebKitGTK resets the overlay volume to 1.0 when its MediaSource is
	// replaced, after the anchor has already pinned the slider (laptop diag
	// 2026-12-12: 0.33 at anchor, 1.0 half a second later, for the rest of
	// the run -- heard as loud, then a drop at the next apply). Re-pin here,
	// on every landed fragment, whenever the element carries the level.
	try {
		if (m.primary && m.overlay && !(typeof musicVisual !== 'undefined' && musicVisual && musicVisual.overlaySource)) {
			var want_vol = musicLocalVolume();
			if (Math.abs((m.overlay.volume || 0) - want_vol) > 0.001) { m.overlay.volume = want_vol; }
		}
	} catch (e) { }
	musicVideoMseFlush();
	// A queued end could not call endOfStream() while the buffer was updating;
	// this idle edge is where it can finally run.
	musicVideoMseMaybeEnd();
	if (!m.anchored) { musicVideoMseAnchorIfReady(); }
	// The first fragment after an in-place effect rebuild rebases the picture
	// onto the sound, not just the `replanned` reply that preceded it. Clearing
	// `anchored` here would rewind the sound to the buffered start in the
	// muted-picture path, so only the flag moves.
	if (m.replan_sync) { m.replan_sync = false; musicVideoMseSync(true); }
	else { musicVideoMseSync(false); }
	// Keep the buffer bounded; a live stream never ends on its own.
	musicVideoMsePrune();
	musicVideoMseBoundCheck();
	musicVideoMseLogTick();
}

function musicVideoMseBinary(data) {
	var m = music_video_mse;
	// Bytes from the run a seek just replaced cannot be appended to the fresh
	// source buffer, so they are dropped until the new `stream` reply arrives.
	if (!m.active || !data || m.awaiting) { return; }
	m.queue.push(data);
	m.queue_bytes = (m.queue_bytes || 0) + ((data && data.byteLength) || 0);
	// The engine streams in real time; if appends fall this far behind, the
	// memory would keep climbing until the renderer is killed (a black window).
	// Drop the run and reconnect at the live second, holding the presented frame.
	// The fragment count only counts once appends are live (m.sb exists):
	// before source-open the queue cannot drain by construction, and the
	// startup burst alone crosses the old cap -- every reconnected run was
	// dropped before its source buffer existed (laptop diag 2026-12-12,
	// drops at attempts 2-7 until one source-open won the race). The byte
	// cap always applies and bounds that startup queue.
	var queued = m.queue.length;
	var queued_bytes = m.queue_bytes;
	if ((m.sb && queued > MUSIC_MSE_QUEUE_MAX) || queued_bytes > MUSIC_MSE_QUEUE_BYTES) {
		// Drop the run, not the picture: a reconnect holds the presented frame
		// as the poster while it re-anchors at the live second.
		m.drops = (m.drops || 0) + 1;
		musicVideoMseLog('drop queue=' + queued + ' bytes=' + queued_bytes
			+ ' limit=' + MUSIC_MSE_QUEUE_MAX + '/' + MUSIC_MSE_QUEUE_BYTES
			+ ' drops=' + m.drops);
		m.queue = [];
		m.queue_bytes = 0;
		musicVideoMseReconnect();
		return;
	}
	musicVideoMseFlush();
}

// Put the media on the right element. Primary: the overlay is the media and is
// unmuted (when the stream carries sound), while #video is parked muted and
// paused out of the way. Otherwise the overlay is the muted engine picture and
// #video keeps the sound, exactly as slice 1 left it.
function musicVideoMsePrimaryApply() {
	var m = music_video_mse;
	var o = m.overlay, v = m.original;
	var primary = musicVideoPrimary();
	if (o) {
		if (primary && m.audio) {
			try { o.muted = false; o.defaultMuted = false; o.removeAttribute('muted'); } catch (e) {}
		} else {
			try { o.muted = true; o.defaultMuted = true; o.setAttribute('muted', ''); } catch (e) {}
		}
	}
	if (v) {
		if (primary) { try { v.muted = true; } catch (e) {} try { v.pause(); } catch (e) {} }
		else { try { v.muted = (typeof music_muted != 'undefined') ? music_muted : false; } catch (e) {} }
	}
	if (typeof musicVolumeApply == 'function') { try { musicVolumeApply(); } catch (e) {} }
	// Route the overlay's sound through the Web Audio chain (equalizer,
	// normalization, Me level) once it is the media element.
	if (typeof musicVideoGraphAttach == 'function') { try { musicVideoGraphAttach(); } catch (e) {} }
	// An active overlay (primary or the muted browser_av picture) is never the
	// native child's to copy; sync hides the embed and shows it again only when
	// the browser <video> is the whole picture.
	try { musicVideoEmbedSync(); } catch (e) {}
}

function musicVideoMseMessage(raw) {
	var m = music_video_mse;
	var d = null;
	try { d = JSON.parse(raw); } catch (e) { return; }
	if (!d) { return; }
	if (d.type == 'state') {
		// The native poll's answer carries the current sink port, stream id and
		// (engine-primary) the jawn-audio master clock. A native reply can also
		// answer a play's liveness ask, so it is processed here and then falls
		// through to the seq check instead of swallowing that callback.
		if (d.native && typeof musicNativeVideoStateReply == 'function') {
			try { musicNativeVideoStateReply(d); } catch (e) {}
		}
		var check = m.state_check;
		if (!check) { return; }
		if (d.seq != null && check.seq != null && String(d.seq) !== String(check.seq)) { return; }
		var alive = !!(d.running && d.started && d.owner && d.stream_sink
			&& d.stream && m.stream && String(d.stream) === String(m.stream));
		// A native picture is owned by the shell host, not by a relay sink.
		// While that host is ours and the run is started/running, a rebind's
		// missing port or stream sink is not a dead run: the native state
		// handler has already rebuilt or kept the host. Finish the play check
		// as alive instead of reconnecting a healthy engine-primary run.
		if (d.native && m.native && d.started && d.running && d.owner) { alive = true; }
		check.finish(alive, d);
		return;
	}
	if (d.type == 'probe') {
		m.probe = d;
		// The Manager confirms whether its hello really took the audio engine
		// (available and not owned by a Studio transport). The engine-primary
		// native gate reads this confirmation, not the page's request alone.
		m.audio_engine = !!d.audio_engine;
		// `#video` already plays an audio-only file; there is no picture to run.
		if (!d.video_codec) { musicVideoMseStop(); return; }
		var v = musicVideoMseOriginal();
		var mode = music_video.local_engine || 'compat';
		// Browser never opens this socket; a stale probe must not start it either.
		if (mode == 'browser') { musicVideoMseStop(); return; }
		var has_audio = !!d.audio_codec;
		// The browser can play the file whole only when it accepts the combined
		// video+audio MIME. A container-only answer was too permissive: the live
		// MKV claimed `video/x-matroska` (so the old gate chose the muted engine
		// picture) while MSE refused its HEVC picture and the browser's own sound
		// was the only thing that worked. `full_play` decides the browser path.
		var vcodec = musicVideoMseCodecOf(d.video_mime);
		var acodec = has_audio ? musicVideoMseCodecOf(d.audio_mime) : '';
		var full_mime = (d.container_mime && vcodec)
			? (d.container_mime + '; codecs="' + vcodec + (acodec ? ', ' + acodec : '') + '"')
			: '';
		var demuxable = /^(?:mp4|webm|mov)$/i.test(String(d.container || ''));
		// full_play also requires a demuxable container: WebKitGTK's GStreamer
		// answers "probably" for AVI mimes it then cannot actually decode in
		// the web process (plays a second, then errors and skips the track),
		// while Chromium answers "" and takes the engine path. AVI/MPEG/MKV
		// therefore go engine-primary even when canPlayType claims them.
		// In the WebKitGTK shell neither answer can be trusted: its GStreamer
		// claims every container "probably" (AVI included) and then fails to
		// decode files in the web process, so compat's browser picture and
		// the browser-sound clock both stall. There the engine always
		// carries picture and sound (the caps record names the engine).
		var webkit_gtk = !!(window.JawnDesktop && window.JawnDesktop.engine
			&& window.JawnDesktop.engine.kind === 'webkitgtk');
		var full_play = !webkit_gtk && !!(demuxable && v && v.canPlayType && full_mime && v.canPlayType(full_mime) !== '');
		// Only a container the browser demuxes, with audio it can decode, may take
		// the muted engine picture while #video keeps the sound. AVI/MPEG and an
		// unplayable Matroska do not: they take the primary engine path, where the
		// muxed stream carries both picture and sound.
		var audio_ok = !!(v && v.canPlayType && d.audio_mime && v.canPlayType(d.audio_mime) !== '');
		var browser_av = !webkit_gtk && !full_play && demuxable && audio_ok;
		// A pedalboard that is on forces the engine even in Compatibility: a
		// playable file would otherwise keep the browser picture and the pedals
		// would appear to do nothing. The container still decides `primary`: a
		// file with browser sound keeps it, while an engine-only row stays primary.
		var fx_on = (typeof musicVideoPedalActive == 'function') && musicVideoPedalActive();
		// The picture path follows the container, never the pedalboard. Only a file
		// the browser can play whole, or demux with playable audio, keeps the
		// browser's picture; everything else (AVI/MPG included) is engine-primary.
		// A pedal must not demote an engine-only row to a muted overlay over the
		// blank #video it parked.
		var primary = !(full_play || browser_av);
		if (mode == 'engine') {
			// Engine always draws the picture; when the browser can play the file
			// whole or demux it and play its audio, the overlay stays muted and
			// #video keeps the sound. An engine-only container has no browser sound,
			// so its muxed stream is the media element.
			m.primary = primary;
			musicVideoMseRequestStart();
			return;
		}
		// Compatibility (the default): the browser keeps a file it plays whole; the
		// engine supplies a muted picture beside the browser's sound, or the whole
		// media (engine sound and picture) for anything else.
		if (full_play && !fx_on) { musicVideoMseStop(); return; }
		m.primary = primary;
		musicVideoMseRequestStart();
		return;
	}
	if (d.type == 'stream') {
		// A stream naming a new run resets the source buffer even when a previous
		// run is still up: a route-side rebind (the output size changed) rebuilds
		// the stream while the client kept playing, and the fresh bytes cannot
		// share the old buffer. On an in-place seek the client already reset the
		// source before asking, so m.ms is null there and this is a no-op.
		if (m.ms && d.stream && d.stream != m.stream) {
			musicVideoMseLog('stream old=' + m.stream + ' new=' + d.stream);
			musicVideoMseResetSource();
		}
		m.stream = d.stream || '';
		m.start = d.start || 0;
		m.audio = d.audio_codec || '';
		m.container = musicVideoMseContainer(d.format);
		m.mime = d.mime || musicVideoMseMime(d.codec || MUSIC_MSE_CODEC, m.audio, m.container);
		// A fallback from a native audio-engine run needs the muxed relay to
		// carry the sound. If the probe proves the source has audio but this
		// stream announced none, the muxed request did not take. Surface it on
		// the ordinary error/reconnect path instead of playing a silent picture.
		if (m.native_mux && m.primary && !m.audio
			&& m.probe && m.probe.audio_codec) {
			musicVideoMseLog('error the native audio fallback has no muxed audio');
			musicVideoMseReconnect();
			return;
		}
		// The first run has no person's seek behind it; seed the target so the
		// anchor's own park cannot be mistaken for one.
		if (m.seek_target === null) { m.seek_target = m.start; }
		// A native start answers with a sink port and no relay. The shell draws
		// the picture; the browser keeps the sound and the clock, so none of the
		// anchor/hold machinery below runs and the parked MSE element hides.
		if (d.native || d.sink_port) {
			var native_port = parseInt(d.sink_port, 10) || 0;
			// The node harness extracts this block without the native helpers.
			var can_native = (typeof musicNativeVideoPathWanted == 'function'
				&& typeof music_native_video != 'undefined'
				&& typeof musicNativeVideoShow == 'function'
				&& musicNativeVideoPathWanted(m));
			// The native host is video-only. An engine-primary run is safe only
			// while the Manager really left the sound to jawn-audio: a stream
			// that still carries audio means the audio transport did not start
			// (or the engine ignored `mux_audio`), so a native picture would be
			// silent. Take the ordinary muxed relay instead.
			if (m.primary && d.audio_codec) { can_native = false; }
			if (native_port > 0 && can_native) {
				var native_stream = d.stream ? String(d.stream) : '';
				var native_token = d.native_token ? String(d.native_token) : '';
				var nv = music_native_video;
				// A fresh sink port, stream id or run token is a different run.
				// Rebuild the host window; reusing it would leave the old
				// pipeline's last frame on screen and keep the old capability.
				if (nv.showing
					&& (nv.port !== native_port
						|| (native_stream && nv.stream && native_stream !== nv.stream)
						|| (native_token && native_token !== nv.token))) {
					musicNativeVideoHide();
				}
				m.native = true;
				m.native_port = native_port;
				m.awaiting = false;
				m.anchored = true;
				m.held = false;
				// Engine-primary follows the play intent (the overlay is parked);
				// the browser-sound path reads #video, which owns its own play.
				m.resume = m.primary
					? !!music_video_want_play
					: !!(m.original && !m.original.paused && !m.original.ended);
				m.seek_pending = false;
				nv.denied = false;
				nv.failed_mse = false;
				nv.port = native_port;
				nv.stream = native_stream;
				nv.token = native_token;
				nv.suspended = !m.resume;
				// Seed the master clock from the stream's own second so a seek
				// or readout before the first state poll never falls back to
				// the parked #video. The poll replaces it with jawn-audio's
				// live position, pause state and explicit rate.
				if (m.primary && m.audio_engine) {
					nv.audio_engine = true;
					nv.clock = {
						time: (d.start || 0),
						paused: !m.resume,
						rate: 1
					};
					if (d.start > 0) { m.playhead = d.start; }
				}
				else {
					nv.audio_engine = false;
					nv.clock = null;
				}
				if (m.resume) {
					musicNativeVideoMseHide();
					musicNativeVideoShow();
				}
				else {
					// A paused restore or a seek made while paused: no native
					// picture belongs on screen until the person resumes, but
					// the page must not go black either -- show the server's
					// frame at this second as a still until the resume.
					musicNativeVideoHide();
					if (typeof musicVideoMsePauseStillThumb == 'function') { musicVideoMsePauseStillThumb(); }
				}
				return;
			}
			// Asked for native but could not place it: ask once for the relay.
			if (typeof musicNativeVideoFallback == 'function') { musicNativeVideoFallback(); }
			return;
		}
		if (m.native || (typeof music_native_video != 'undefined' && music_native_video.port)) {
			// The route fell back to (or never had) the native sink.
			m.native = false;
			m.native_port = 0;
			if (typeof musicNativeVideoReset == 'function') { musicNativeVideoReset(); }
			if (typeof musicNativeVideoMseShow == 'function') { musicNativeVideoMseShow(); }
		}
		// A seek's reply must not pause #video until the picture anchors: the
		// engine is restarting at the new second, and holding the sound there
		// hangs the seek (and a slow anchor lets the hold watchdog tear the
		// overlay down). The picture re-anchors to the sound's own second.
		// A flush replan is a seek in place: the route reset the source and
		// re-encoded from the live second, so do not hold the browser's sound.
		var was_seek = !!m.seek_pending || !!d.flush;
		m.seek_pending = false;
		// Not a health reset: a run that announces a stream and dies a second
		// later must spend the reconnect budget, or it loops forever (the
		// 2026-12-12 storm: resets every ~1.3 s, span stuck at 0, audio stack
		// churning). Only the anchor proves a run lives; it resets there.
		m.awaiting = false;
		m.anchored = false;
		var v = m.original;
		// Resume state follows the person, not a parked element: in primary the
		// overlay is the sound, so #video is paused and cannot tell us.
		m.resume = m.primary
			? !!music_video_want_play
			: !!(v && !v.paused && !v.ended);
		// Never autoplay: the anchor starts the element once the first video
		// frame is decoded, so the sound cannot run ahead of the picture at the
		// start (a seek used to be the only cure).
		if (m.overlay) {
			try { m.overlay.removeAttribute('autoplay'); } catch (e) {}
			try { m.overlay.pause(); } catch (e) {}
		}
		// Only the muted-picture path holds #video's sound until the anchor; the
		// primary overlay's own first fragment anchors the picture and it plays.
		m.held = m.resume && !m.primary && !was_seek;
		if (m.held && v) { try { v.pause(); } catch (e) {} }
		if (m.held) { musicVideoMseHoldWatch(); }
		musicVideoMsePrimaryApply();
		musicVideoMseOpenSource(d.codec || MUSIC_MSE_CODEC, m.audio, m.container, m.mime);
		return;
	}
	if (d.type == 'replanned') {
		// The route rebuilt the effect chain on the same decoder, encoder and
		// SourceBuffer; the stream, the buffer and the playhead all stay, so the
		// picture never blanks. The replay can still drift the muted picture, so
		// rebase now and again on the first rebuilt fragment. A change the route
		// could not apply in place comes back as a fresh `stream`, which the branch
		// above resets on.
		// A flush replan reset the source instead; its fresh stream already
		// rebased the run, so a second sync here would fight the anchor.
		if (d.flush) { return; }
		m.replan_sync = true;
		musicVideoMseSync(true);
		return;
	}
	if (d.type == 'program') {
		// The engine cut to the next episode on the same stream. Advance the
		// queue and follow the new file; the MSE and the picture never reset.
		musicVideoMseProgram(d);
		return;
	}
	if (d.type == 'end') {
		// The engine produced the whole file (the read-ahead finishes it a few
		// seconds early); the overlay buffer still holds the tail. End the source
		// so the tail plays out and the ordinary end advances the queue, never a
		// reconnect at the end of an episode.
		musicVideoMseEndStream();
		return;
	}
	if (d.type == 'error') {
		// Name the relay's sentence in mse.log: it is the only record of why
		// a run died (the Manager log never shows the websocket worker's
		// relay lines on the laptop, 2026-12-12).
		musicVideoMseLog('error ' + (d.error || ''));
		musicVideoMseReconnect();
		if (typeof musicNativeVideoStartError == 'function') { musicNativeVideoStartError(d); }
	}
}

// True when a run the route started has no picture to show. A long pause can
// let the relay die while the client keeps the element, and a reset can leave
// it unanchored; in both the overlay's clock may run on over a black cover
// while the subtitles advance. A run still anchoring, or a reconnect already
// in flight, is not stale: it is being rebuilt.
	function musicVideoMsePictureStale() {
	var m = music_video_mse;
	if (!m || !m.active || !m.overlay || !m.started) { return false; }
	// A native run's picture is the shell's window; the page's MSE element is
	// hidden and legitimately has no readyState or buffered range.
	if (m.native) { return false; }
	if (m.awaiting || m.reconnect_timer || !m.anchored) { return false; }
	// The anchor's own prime parks the element and can drop readyState below
	// HAVE_CURRENT_DATA for a moment. That is the run placing its first frame,
	// not a dead picture; reconnecting here rebuilt the run at every anchor
	// (a one-frame flash, then black, forever).
	if (m.anchoring || m.overlay.seeking) { return false; }
	if ((m.overlay.readyState || 0) < 2) { return true; }
	var buffered = null;
	try { buffered = m.overlay.buffered; } catch (e) { return true; }
	return !buffered || buffered.length === 0;
}

// A Hypnotoad worker recycle (the manager restarts its workers every few
// minutes) or an engine restart closes this socket mid-play. Stopping would
// drop the picture; reconnect instead and re-anchor at the browser sound's
// present second, which the fresh hello carries. Bounded, so an ended or
// paused player still releases the overlay.
function musicVideoMseReconnect() {
	var m = music_video_mse;
	var song = tree && tree.songs && tree.songs[0];
	var v = m.original;
	if (!m.active || !song || song.type != 'video' || !v || v.ended
		|| (music_video.local_engine || 'compat') == 'browser') { musicVideoMseStop(); return; }
	if (v.paused && !music_video_want_play) { musicVideoMseStop(); return; }
	// A reconnect for a row the queue no longer holds is a track change the MSE
	// never saw torn down: the window was not front when the episode ended, so the
	// advance skipped its own Stop/Start and the overlay still shows the old file.
	// Carrying that overlay's last second into the new file starts it at its own
	// end (one 0.1 s fragment) and the queue advances again, skipping the episode.
	// Tear the old run down and start the new row the ordinary way, at its own
	// requested second.
	var song_file = String(song.file || '');
	if (m.file && m.file !== song_file) {
		var active_window = (typeof musicWindowIsActive == 'function')
			? !!musicWindowIsActive(musicWindowCurrent) : true;
		musicVideoMseStop();
		if (active_window && typeof musicVideoStart == 'function') { musicVideoStart(); }
		return;
	}
	m.reconnect_attempts = (m.reconnect_attempts || 0) + 1;
	if (m.reconnect_attempts > 12) { musicVideoMseStop(); return; }
	if (m.reconnect_timer) { return; }
	// Capture the playhead before the reset: in primary the overlay itself is
	// the clock, and ResetSource's load() takes it back to zero. The fresh
	// hello must resume at the second the picture was showing.
	var clock = (typeof musicVideoClockEl == 'function') ? musicVideoClockEl() : null;
	var at = 0;
	if (typeof musicNativeVideoClockTime == 'function' && musicNativeVideoClock()) {
		at = musicNativeVideoClockTime();
	}
	else { try { at = (clock && isFinite(clock.currentTime)) ? clock.currentTime : 0; } catch (e) {} }
	// A second close can arrive after ResetSource parked the overlay at zero;
	// the last presented second is still the position to resume.
	if (at <= 0.5 && m.playhead > 0.5) { at = m.playhead; }
	if (at > 0.5) {
		m.resume_at = at;
		m.playhead = at;
		if (tree && tree.sound) { tree.sound.start_at = at; }
	}
	// The fresh hello must name the sound's present second, not a stale seek.
	m.seek_target = null;
	m.seek_pending = false;
	m.stall_at = 0;
	m.last_ov = null;
	m.awaiting = true;
	// A dead socket can still look open here; close our side so its late
	// frames cannot arrive under the fresh run.
	musicVideoMseCloseSocket(false);
	musicVideoMseResetSource();
	m.reconnect_timer = setTimeout(function() {
		m.reconnect_timer = null;
		if (!m.active) { return; }
		musicVideoMseConnect();
	}, Math.min(3000, 300 * m.reconnect_attempts));
}

function musicVideoMseConnect() {
	var m = music_video_mse;
	var v = m.original;
	if (!m.active || !v) { return; }
	// A liveness ask belongs to the socket it was sent on.
	musicVideoMseStateCancel();
	var ws;
	try { ws = new WebSocket(musicVideoMseUrl()); }
	catch (e) { musicVideoMseStop(); return; }
	ws.binaryType = 'arraybuffer';
	m.ws = ws;
	// Nothing from before the first `stream` reply belongs in the source buffer.
	m.awaiting = true;
	// A fresh socket gets a fresh hello and probe, so the new probe must be able
	// to send its own start (a reconnect after a missing-socket seek).
	m.probe = null;
	m.started = false;
	m.start_pending = false;
	// A fresh socket gets a fresh hello and probe; never gate native on the
	// previous probe's audio-engine confirmation.
	m.audio_engine = false;
	musicVideoMseStartTimerCancel();
	ws.onopen = function() {
		if (m.ws !== ws) { return; }
		var song = (tree && tree.songs && tree.songs[0]) ? tree.songs[0] : {};
		// The reconnect hello carries the media's own playhead: in primary that
		// is the overlay, whose clock survives a lost socket, not the parked
		// #video (which has no metadata for AVI/MKV/MPG). After a seek that has
		// no live socket, ResetSource has reset the element, so the recorded
		// target is the true start; the route's begin() seeks the engine there
		// and the sink restarts its audio at the same second (2B's discontinuity).
		var clock = musicVideoClockEl() || v;
		// A blank parked #video has no currentTime to read; the requested start
		// rides tree.sound.start_at set when the row was opened. Only an
		// engine-only primary load clears the source, so a normal video keeps
		// its own clock.
		var blank = !!(v && v.getAttribute && !v.getAttribute('src')
			&& (typeof musicEngineOnlyFile == 'function' ? musicEngineOnlyFile(song.file) : false)
			&& (music_video.local_engine || 'compat') != 'browser');
		var at = clock.currentTime || 0;
		// A native audio-engine run's master second is the only clock; the
		// parked #video would report zero or its last browser position.
		if (typeof musicNativeVideoClock == 'function' && musicNativeVideoClock()) {
			at = musicNativeVideoClockTime();
		}
		var requested = (tree && tree.sound && tree.sound.start_at != null) ? tree.sound.start_at : null;
		// Before metadata the element reports 0 even when it was asked to restore
		// at 12:00; use the requested start until it can answer for itself.
		if (at <= 0.5 && requested != null && requested > 0.5) { at = requested; }
		var reconnect_at = (m.seek_target != null) ? m.seek_target
			: (m.resume_at != null ? m.resume_at : at);
		var playing;
		if (blank) {
			playing = music_video_want_play ? 1 : 0;
		}
		else if ((clock.readyState || 0) < 1) {
			// Before metadata the element may not have started; a restore sets the
			// play intent, but an element already playing still answers for itself.
			playing = (!clock.paused && !clock.ended) ? 1 : (music_video_want_play ? 1 : 0);
		}
		else { playing = (clock.paused || clock.ended) ? 0 : 1; }
		try {
			var hello = {
				type: 'hello',
				file: String(song.file || ''),
				next: musicVideoGaplessNext(),
				time: reconnect_at,
				playing: playing,
				rate: (clock.playbackRate || 1),
				width: v.videoWidth || 0,
				height: v.videoHeight || 0,
				fps: music_video.fps,
				quality: music_video.quality,
				audio_engine: ((music_video.local_audio || 'browser') == 'engine'
					&& !m.native_mux
					&& !(typeof musicStreamOutputs == 'function' && musicStreamOutputs().length)) ? 1 : 0,
				level: musicVideoAudioLevel(),
				eq: musicAudioEqState(),
				normalize: (typeof music_normalize != 'undefined') ? music_normalize : 'off',
				norm_gain: musicVideoNormGain(),
				client_audio_fx: musicVideoClientAudioFx(),
				fx: musicVideoAudioFxState(),
				enhance: musicVideoEnhanceValues()
			};
			// The video pedalboard rides the hello too, so a reconnect re-applies the
			// same geometry and timeline the start will name.
			if (typeof musicVideoFxPlan == 'function') {
				var hello_fx = musicVideoFxPlan();
				for (var fk in hello_fx) { if (Object.prototype.hasOwnProperty.call(hello_fx, fk)) { hello[fk] = hello_fx[fk]; } }
			}
			ws.send(JSON.stringify(hello));
		} catch (e) {}
		// The restart's playhead is this hello's; a later reconnect must read the
		// live clock, not the old start.
		m.resume_at = null;
		// A start chosen before the socket opened (a pending probe or a closed
		// socket on the first call) retries now that the hello is out.
		musicVideoMseMaybeStart();
	};
	ws.onmessage = function(e) {
		if (m.ws !== ws) { return; }
		if (typeof e.data === 'string') { musicVideoMseMessage(e.data); }
		else { musicVideoMseBinary(e.data); }
	};
	ws.onerror = function() { if (m.ws === ws) { m.ws = null; musicVideoMseReconnect(); } };
	ws.onclose = function() { if (m.ws === ws) { m.ws = null; musicVideoMseReconnect(); } };
}

// A seek asks the route to reseek the running engine in place: the socket, the
// decoder and the encoder path stay up. The engine drops only its encoder and
// keeps the relay's loopback client, so the route sends a fresh `stream`/`start`
// on the same socket and the browser rebases a new source buffer on that start.
// Bytes from the replaced run are dropped while `awaiting`. A missing socket
// still takes the full reconnect path.
function musicVideoMseSeek(target) {
	var m = music_video_mse;
	if (!m.active) { return; }
	// In primary the overlay is the clock; otherwise #video is.
	var v = musicVideoClockEl() || m.original;
	// An explicit target is the second a caller already knows (the seek bar or a
	// picture gesture). Writing an unbuffered target onto a live MSE overlay
	// clamps its currentTime, so reading it back here would name the old buffered
	// position and dedup against the old target - the seek would be lost or land
	// in the wrong place. Use the intended second as-is; the event-driven callers
	// (seeking/seeked) pass none and read the clock as before.
	if (typeof target === 'number' && isFinite(target)) {
		// A control's target is file time; the stream clock is absolute.
		target = Math.max(0, target) + musicVideoProgramStart();
	}
	else {
		// A native audio-engine run seeks from the jawn-audio master second,
		// never from the parked #video element.
		var native_clock = (typeof musicNativeVideoClock == 'function') ? musicNativeVideoClock() : null;
		if (native_clock) { target = native_clock.time; }
		else {
			target = (v && v.currentTime) || 0;
		}
	}
	// One engine seek per person's seek: the `seeked` that confirms the
	// `seeking` already sent, a Qt-delivered repeat, and the anchor's own park
	// all name a target inside this window and are ignored.
	if (m.seek_target !== null && Math.abs(target - m.seek_target) <= MUSIC_MSE_SEEK_EPSILON) {
		return;
	}
	m.seek_target = target;
	// A reset during the seek must remember the second being sought, not the
	// old position the parked clock would report.
	m.playhead = target;
	// The native master clock is a snapshot; a seek resets its base to the
	// second being sought instead of letting the old snapshot extrapolate.
	if (typeof music_native_video != 'undefined' && music_native_video.clock) {
		music_native_video.clock.time = target;
		music_native_video.clock.at = Date.now();
	}
	m.anchored = false;
	// A seek's reply must not hold the sound; see the `stream` handler.
	m.seek_pending = true;
	m.stall_at = 0;
	m.last_ov = null;
	m.resume = m.primary
		? !!music_video_want_play
		: !!(v && !v.paused && !v.ended);
	var ws = m.ws;
	if (ws && ws.readyState == 1) {
		m.awaiting = true;
		musicVideoMseResetSource();
		musicVideoMseControl('seek', { time: target });
		return;
	}
	m.awaiting = true;
	musicVideoMseResetSource();
	m.ws = null;
	if (ws) { try { ws.close(); } catch (e) {} }
	musicVideoMseConnect();
}

function musicVideoMseStart(resume_at) {
	var m = music_video_mse;
	var mode = music_video.local_engine || 'compat';
	// Browser never opens the engine socket: #video keeps picture and sound.
	if (mode == 'browser') { musicVideoMseStop(); return; }
	if (!tree || !tree.songs || !tree.songs[0] || tree.songs[0].type != 'video') { return; }
	if (!musicVideoMseSupported()) { return; }
	var v = musicVideoMseOriginal();
	if (!v || !v.tagName || v.tagName.toLowerCase() != 'video') { return; }
	var file = String(tree.songs[0].file || '');
	var song_key = musicVideoMseSongKey(tree.songs[0]);
	var audio_master = ((music_video.local_audio || 'browser') == 'engine') ? 'engine' : 'browser';
	// A local-engine change restarts the picture even for the same element and
	// file; an unchanged mode only refreshes the layout. The audio path is part
	// of that identity: switching it changes what the stream carries. The song
	// key is part of it too: a new queue row resets the source even when it
	// happens to name the same file.
	if (m.active && m.original === v && m.file === file && m.song === song_key && m.mode === mode && m.audio_master === audio_master) { musicVideoMseLayout(); return; }
	// The run this Start is replacing, before Stop clears it. A new queue row must
	// never inherit the old row's clock: at the end of an episode that clock is
	// the old file's duration, and a hello that carried it into the next episode
	// started that episode at its own end, produced one 0.1 s fragment, and made
	// the player skip it.
	var prior_file = String(m.file || '');
	// A restart keeps the playhead the person was watching. Capture it before
	// Stop tears the overlay down; an engine-only row parks #video blank, so the
	// requested start is the fallback.
	if (resume_at == null || !(resume_at > 0.5)) {
		resume_at = null;
		// An engine-primary native run has no browser clock: its jawn-audio
		// master second is the playhead to carry into the fresh run.
		if (typeof musicNativeVideoClock == 'function' && musicNativeVideoClock()
			&& typeof musicNativeVideoClockTime == 'function') {
			resume_at = musicNativeVideoClockTime();
		}
		if (resume_at == null) {
			var live = (typeof musicVideoClockEl == 'function') ? musicVideoClockEl() : null;
			// Only the same run's clock belongs to this file. A queue advance can
			// leave the old episode's overlay up (a window that was not front when
			// it ended), and its last second is the new episode's own end.
			if (prior_file && prior_file === file && live && isFinite(live.currentTime) && live.currentTime > 0.5) { resume_at = live.currentTime; }
		}
		if (resume_at == null && tree && tree.sound && tree.sound.start_at != null && tree.sound.start_at > 0.5) {
			resume_at = tree.sound.start_at;
		}
	}
	// A pause still that survived a released run (a socket lost while paused)
	// belongs to this file only if its key still matches; a new track must
	// never inherit the last film's picture.
	if (m.still_el && m.still_key && m.still_key !== String(file || '') + '|' + String(song_key || '')) {
		musicVideoMsePauseStillClear();
	}
	musicVideoMseStop();
	m.active = true;
	m.reconnect_attempts = 0;
	m.last_tick = musicVideoWakeNow();
	m.wake_at = 0;
	m.file = file;
	m.song = song_key;
	m.mode = mode;
	m.audio_master = audio_master;
	// A fresh run may take the native audio-engine path again; only a fallback
	// from that path sets the muxed-relay request.
	m.native_mux = false;
	m.original = v;
	m.revealed = false;
	m.reveal_requested = false;
	m.freeze = '';
	m.last_frame = '';
	m.probe = null;
	// The probe that follows decides whether the Manager took the audio
	// engine; a new run must not inherit the previous confirmation.
	m.audio_engine = false;
	m.started = false;
	m.start_pending = false;
	m.resume_at = resume_at;
	m.playhead = (resume_at != null && resume_at > 0) ? resume_at : 0;
	musicVideoMseStartTimerCancel();
	musicVideoMseEnsureOverlay(v);
	musicVideoMseListen();
	musicVideoMseConnect();
	musicVideoMseStallWatch();
	musicVideoWakeWatch();
}

function musicVideoMseStop() {
	var m = music_video_mse;
	if (!m) { return; }
	m.active = false;
	// The native child is placed by this page; a teardown or a track change
	// must take it (and its rectangle) down with the overlay. The node harness
	// extracts this block without the native helpers.
	if (typeof musicNativeVideoReset == 'function') { musicNativeVideoReset(); }
	musicVideoMseHoldCancel();
	if (typeof musicVideoMsePauseStillCancel == 'function') { musicVideoMsePauseStillCancel(); }
	if (m.start_wait) { try { clearTimeout(m.start_wait); } catch (e) {} m.start_wait = null; }
	if (m.anchor_grace) { try { clearTimeout(m.anchor_grace); } catch (e) {} m.anchor_grace = null; }
	musicVideoMseStartTimerCancel();
	musicVideoMseStateCancel();
	m.start_pending = false;
	// A teardown forgets the engine's end: no pending retry, no fallback advance.
	m.end_pending = false;
	m.end_advanced = false;
	m.end_last = 0;
	if (m.end_timer != null) { try { clearTimeout(m.end_timer); } catch (e) {} m.end_timer = null; }
	m.revealed = false;
	m.reveal_requested = false;
	m.freeze = '';
	// A teardown forgets the held frame too, so a later run never inherits this
	// one's picture as its seek curtain.
	m.last_frame = '';
	// A stream that failed while the sound was held must not leave it paused.
	if (m.held && m.original && m.original.paused) {
		try { m.original.play(); } catch (e) {}
	}
	m.held = false;
	m.anchored = false;
	m.replan_sync = false;
	m.awaiting = true;
	m.resume = false;
	m.anchoring = false;
	m.anchor_time = 0;
	m.seek_target = null;
	m.seek_pending = false;
	if (m.reconnect_timer) { try { clearTimeout(m.reconnect_timer); } catch (e) {} m.reconnect_timer = null; }
	if (m.stall_timer != null) { try { clearTimeout(m.stall_timer); } catch (e) {} m.stall_timer = null; }
	m.last_tick = 0;
	m.wake_at = 0;
	m.auto_paused = false;
	music_video_user_pause_at = 0;
	m.pruning = false;
	m.stall_at = 0;
	m.last_ov = null;
	// Leave the engine-audio primary state before the overlay leaves the DOM, so
	// the transport and musicVolumeApply return to #video. Release the overlay's
	// Web Audio source first: the element is about to be removed.
	if (typeof musicVideoGraphDetach == 'function') { try { musicVideoGraphDetach(); } catch (e) {} }
	m.program_start = 0;
	m.primary = false;
	m.native = false;
	m.native_port = 0;
	m.audio = '';
	m.container = 'video/mp4';
	m.mime = '';
	if (m.original) { try { m.original.muted = (typeof music_muted != 'undefined') ? music_muted : false; } catch (e) {} }
	musicVideoMseCloseSocket(true);
	musicVideoMseUnlisten();
	musicVideoMseResetSource();
	if (m.overlay && m.overlay.parentNode) { m.overlay.parentNode.removeChild(m.overlay); }
	m.overlay = null;
	m.original = null;
	m.file = '';
	m.song = '';
	m.mode = '';
	m.audio_master = '';
	m.native_mux = false;
	if (typeof musicVolumeApply == 'function') { try { musicVolumeApply(); } catch (e) {} }
	m.codec = MUSIC_MSE_CODEC;
	m.start = 0;
	m.resume_at = null;
	m.probe = null;
	m.audio_engine = false;
	m.started = false;
	m.start_pending = false;
	// The overlay is gone; if #video holds the browser picture again, the opt-in
	// child may come back. Sync decides from the current element and src.
	try { musicVideoEmbedSync(); } catch (e) {}
}

function musicVideoStart(local_only) {
	var v = tree && tree.sound;
	var file = (tree && tree.songs && tree.songs[0] && tree.songs[0].type == 'video')
		? String(tree.songs[0].file || '') : '';
	var song_key = musicVideoMseSongKey(tree && tree.songs && tree.songs[0]);
	// A metadata re-entry for the same video must not tear down the probe it is
	// waiting on; only a different song or element stops the current run.
	if (!(music_video_mse.active && music_video_mse.original === v
		&& music_video_mse.file === file && music_video_mse.song === song_key)) {
		musicVideoStop();
	}
	if (!tree || !tree.songs || !tree.songs[0] || tree.songs[0].type != 'video') { return; }
	if (!v || !v.tagName || v.tagName.toLowerCase() != 'video') { return; }
	// The probe decides the path, so the MSE socket starts for every video before
	// the dimensions are known; an engine-only file has none here yet.
	musicVideoMseStart();
	// A metadata re-entry releases a start the probe deferred until the sound
	// was loaded; a first call has no pending start and does nothing here.
	musicVideoMseMaybeStart();
	// A local-engine change restarts only this machine's picture; the remote
	// program and its screens keep running.
	if (local_only) { return; }
	if (!v.videoWidth || !v.videoHeight) {
		if (!v._musicVideoMeta) {
			v._musicVideoMeta = 1;
			v.addEventListener('loadedmetadata', function() {
				v._musicVideoMeta = 0;
				musicVideoStart();
			});
		}
		return;
	}
	musicVideoMachinesLoad(function() {
		if (!tree || tree.sound !== v || !tree.songs || !tree.songs[0] || tree.songs[0].type != 'video') { return; }
		var enabled = musicVideoEnabledMachines();
		// the MSE overlay runs without a remote output; only the remote program
		// is torn down here
		if (!enabled.length) { musicVideoRemoteStop(); musicVideoStatusPaint(); return; }
		musicVideoOpen(v, enabled);
	});
}

function musicVideoOpen(v, machines) {
	machines = machines || musicVideoEnabledMachines();
	if (!machines.length) { return; }
	var targetH = (music_video.quality == '1080p') ? 1080
		: (music_video.quality == '2160p') ? 2160
		: (music_video.quality == '4320p') ? 4320 : 720;
	// The compatible MJPEG pump stays at 1080; the engine picture carries 4K/8K.
	if (targetH > 1080) { targetH = 1080; }
	var aspect = v.videoWidth / v.videoHeight;
	if (!isFinite(aspect) || aspect <= 0) { return; }
	var h = targetH;
	var w = Math.round(h * aspect);
	if (w > 1920) { w = 1920; h = Math.round(w / aspect); }
	music_video_stream.width = w;
	music_video_stream.height = h;
	music_video_stream.fps = music_video.fps;
	music_video_stream.seq = 0;
	music_video_stream.encoding = false;
	music_video_stream.paused = false;
	music_video_stream.active = true;
	music_video_peers = {};
	$.each(machines, function(i, m) { if (m && m.key) { music_video_peers[m.key] = 'connect'; } });
	musicVideoStatusPaint();
	var scheme = (location.protocol == 'https:') ? 'wss://' : 'ws://';
	var ws;
	try { ws = new WebSocket(scheme + location.host + '/manager/music/video?browser=1'); }
	catch (e) { music_video_stream.active = false; return; }
	ws.binaryType = 'arraybuffer';
	music_video_stream.ws = ws;
	ws.onopen = function() {
		if (!music_video_stream.active || music_video_stream.ws !== ws) { return; }
		var delays = {};
		$.each(machines, function(i, m) {
			var ms = (musicStream.latencies && m && m.key) ? musicStream.latencies[m.key] : 0;
			if (ms) { delays[m.key] = Math.max(0, Math.min(1500, ms)); }
		});
		var caps = {};
		$.each(machines, function(i, m) { caps[m.key] = musicVideoCapFor(m); });
		try {
			ws.send(JSON.stringify({
				type: 'hello',
				outputs: $.map(machines, function(m) { return m.key; }),
				caps: caps,
				file: (tree && tree.songs && tree.songs[0]) ? String(tree.songs[0].file || '') : '',
				title: (tree && tree.songs && tree.songs[0]) ? String(tree.songs[0].file || '').split('/').pop() : '',
				width: w,
				height: h,
				fps: music_video.fps,
				quality: music_video.quality,
				time: (v.currentTime || 0),
				playing: (v.paused || v.ended) ? 0 : 1,
				rate: (v.playbackRate || 1),
				enhance: musicVideoEnhanceValues(),
				delays: delays
			}));
		} catch (e) {}
		musicVideoLoop();
	};
	ws.onmessage = function(e) {
		var d = null;
		try { d = JSON.parse(e.data); } catch (err) { return; }
		if (!d) { return; }
		if (d.type == 'stream') { music_video_stream.stream = d.stream || ''; return; }
		if (d.type == 'quality') { music_video.quality_state = d; musicVideoStatusPaint(); return; }
		if (d.type == 'peer' || d.type == 'error') {
			if (d.key) { music_video_peers[d.key] = d.state || (d.type == 'error' ? 'error' : 'open'); }
			musicVideoStatusPaint();
		}
	};
	ws.onerror = function() {};
	ws.onclose = function() {
		if (music_video_stream.ws === ws) {
			music_video_stream.active = false;
			musicVideoStatusPaint();
		}
	};
}

function musicVideoStop() {
	musicVideoRemoteStop();
	if (typeof musicVideoMsePauseStillClear == 'function') { musicVideoMsePauseStillClear(); }
	musicVideoMseStop();
	// A stop is a track change, a teardown or the engine taking over: forget
	// the native child unless sync still finds a browser <video> picture.
	try { musicVideoEmbedSync(); } catch (e) {}
}

// The remote signed-WSS program only. The MSE overlay is independent, so a
// start with no enabled outputs tears this down and leaves the picture alone.
function musicVideoRemoteStop() {
	var s = music_video_stream;
	var was = s.active;
	if (s.timer) { clearInterval(s.timer); s.timer = 0; }
	music_video_sub_last = '';
	if (s.ws && s.ws.readyState == 1) {
		try { s.ws.send(JSON.stringify({ type: 'control', action: 'stop' })); } catch (e) {}
	}
	if (s.ws) { try { s.ws.close(); } catch (e) {} }
	s.ws = null;
	s.active = false;
	s.paused = false;
	s.stream = '';
	music_video_peers = {};
	music_video.quality_state = null;
	musicVideoStatusPaint();
	if (was && typeof musicScreenApply == 'function') { musicScreenApply(); }
}

function musicVideoControl(action, extra) {
	var s = music_video_stream;
	if (!s.ws || s.ws.readyState != 1) { return; }
	var d = { type: 'control', action: action };
	if (extra) { $.extend(d, extra); }
	try { s.ws.send(JSON.stringify(d)); } catch (e) {}
}

// The audio receiver has measured how late this peer's sound runs; the picture
// waits the same amount. Sent per key, because each peer has its own pipeline.
function musicVideoDelayUpdate(key, ms) {
	if (!key || !music_video_stream.active) { return; }
	musicVideoControl('delay', { key: key, ms: Math.max(0, Math.min(1500, ms || 0)) });
}

function musicVideoPause() {
	if (!music_video_stream.active) { return; }
	music_video_stream.paused = true;
	musicVideoControl('pause');
}

function musicVideoResume() {
	if (!music_video_stream.active) {
		// MSE keeps the picture on its own clock; only reopen the whole program
		// when a remote output is waiting for it
		if (musicVideoEnabledMachines().length) { musicVideoStart(); }
		return;
	}
	music_video_stream.paused = false;
	musicVideoControl('resume', { time: (tree && tree.sound) ? tree.sound.currentTime : 0 });
}

function musicVideoLoop() {
	var s = music_video_stream;
	if (s.timer) { clearInterval(s.timer); }
	// the manager renders the frames; the browser only says where the player is
	s.timer = setInterval(musicVideoFrame, 500);
}

function musicVideoFrame() {
	var s = music_video_stream;
	if (!s.active) { return; }
	var v = tree && tree.sound;
	if (!v) { return; }
	// The source manager draws the picture with ffmpeg: WebKitGTK cannot read a
	// playing video back into a canvas. This heartbeat is the seek/drift signal.
	musicVideoSendRaw({
		type: 'control',
		action: 'state',
		time: (v.currentTime || 0),
		playing: (v.paused || v.ended) ? 0 : 1,
		rate: (v.playbackRate || 1)
	});
	if (!v.paused && !v.ended) { musicVideoSubtitles(v); }
}

function musicVideoSubtitles(v) {
	var text = '';
	// The engine overlay carries the picture when it is the media; the parked
	// #video's clock is not the film's.
	var clock = (typeof musicVideoClockEl === 'function' && musicVideoClockEl()) || v;
	var at = musicSubtitleNow(clock);
	try {
		var tracks = v.textTracks || [];
		for (var i = 0; i < tracks.length; i++) {
			var cues = tracks[i].cues || [];
			for (var j = 0; j < cues.length; j++) {
				if (cues[j].startTime <= at && cues[j].endTime >= at) { text = cues[j].text || ''; break; }
			}
			if (text) { break; }
		}
	} catch (e) {}
	// An engine-only film has no browser text track; the parsed sidecar cues are
	// the same line the local overlay draws.
	if (!text && musicSubtitle.cues && musicSubtitle.cues.length) {
		text = musicSubtitleCueAt(musicSubtitle.cues, at);
	}
	// a WebVTT cue may carry inline markup; the native overlay draws it, the
	// receiver's line is plain text
	text = String(text || '').replace(/<[^>]*>/g, '');
	if (text != music_video_sub_last) {
		music_video_sub_last = text;
		musicVideoControl('subtitle', { text: text });
	}
}

// ---- the receiver ----------------------------------------------------------
// This half runs on the machine being watched. It never needs the Music window:
// the manager pushes musicVideoReceiverOpen() on the always-open server channel,
// and the overlay connects its own socket to this machine's single ws worker.

function musicVideoReceiverUrl(stream, info) {
	info = info || {};
	// The peer source and this receiver must share one ws worker so the relay
	// stays in-process. ws_url names the browser's push socket, which is a
	// different worker; the manager names the receiver's own ws_port in the
	// open command instead.
	var port = parseInt(info.ws_port, 10);
	if (isFinite(port) && port > 0 && port < 65536) {
		var scheme = (location.protocol === 'https:') ? 'wss://' : 'ws://';
		return scheme + location.hostname + ':' + port + '/manager/music/video?local=1&stream=' + encodeURIComponent(stream);
	}
	var base = (typeof ws_url != 'undefined' && ws_url) ? ws_url : ('wss://' + location.host + '/manager/ws');
	try {
		var u = new URL(base, location.href);
		u.pathname = '/manager/music/video';
		u.search = '?local=1&stream=' + encodeURIComponent(stream);
		u.hash = '';
		return u.toString();
	} catch (e) {
		return base.replace('/manager/ws', '/manager/music/video') + '?local=1&stream=' + encodeURIComponent(stream);
	}
}

// Is the receiver picture actually on screen? The overlay is fixed to the
// viewport, so its canvas has a box unless an ancestor hides it, the window is
// collapsed, or it is parked off the viewport. The desktop shell keeps
// document.hidden false while a window is behind another, so measure the
// element, not the document. This is the receiver's answer to the same question
// the visualiser asks: no box, no drawing.
function musicVideoReceiverShown(r) {
	r = r || music_video_receiver;
	if (typeof document != 'undefined' && document.hidden) { return false; }
	var canvas = r && r.canvas;
	if (!canvas || !canvas.getBoundingClientRect) { return false; }
	var box = null;
	try { box = canvas.getBoundingClientRect(); } catch (e) { box = null; }
	if (!box || !(box.width > 0) || !(box.height > 0)) { return false; }
	try {
		var cs = (typeof window != 'undefined' && window.getComputedStyle) ? window.getComputedStyle(canvas) : null;
		if (cs && (cs.display == 'none' || cs.visibility == 'hidden')) { return false; }
	}
	catch (e0) {}
	var vw = window.innerWidth || 0, vh = window.innerHeight || 0;
	if (vw && vh && (box.right <= 0 || box.bottom <= 0 || box.left >= vw || box.top >= vh)) { return false; }
	return true;
}

// The overlay exists for a machine with no picture of its own. When this machine
// is already showing the same film in its own player - the source made one of
// its own outputs - that native <video> (or the engine's own MSE overlay) is the
// picture. Drawing the same frames into a second canvas would decode them twice
// and cover a picture that is already right.
function musicVideoReceiverNative(info) {
	if (!tree || !tree.songs || !tree.songs[0] || tree.songs[0].type != 'video') { return false; }
	var name = String((info && info.title) || '').split('/').pop();
	var file = String(tree.songs[0].file || '').split('/').pop();
	if (!name || !file || name != file) { return false; }
	// the picture may be the engine's overlay rather than the parked #video
	var shown = (typeof musicVideoClockEl == 'function' && musicVideoClockEl()) || tree.sound;
	if (!shown) { return false; }
	try { if (shown.paused || shown.ended) { return false; } } catch (e) { return false; }
	var box = null;
	try { box = shown.getBoundingClientRect ? shown.getBoundingClientRect() : null; } catch (e) { return false; }
	return !!(box && box.width > 0 && box.height > 0);
}

function musicVideoReceiverOpen(stream, info) {
	info = info || {};
	// a new stream replaces any overlay already on this screen
	musicVideoReceiverClose();
	// a native picture on this same machine is the display; do not build a second
	if (musicVideoReceiverNative(info)) { return; }
	var r = music_video_receiver;
	r.stream = stream || '';
	r.delay = Math.max(0, Math.min(1500, parseFloat(info.delay_ms) || 100));
	r.format = String(info.format || 'mjpeg');
	r.lastSeq = -1;
	r.queue = [];
	var wrap = document.createElement('div');
	wrap.id = 'music_video_receiver';
	wrap.setAttribute('stream', r.stream);
	wrap.innerHTML = '<canvas></canvas><div class="music_video_receiver_subs"></div>'
		+ '<div class="music_video_receiver_wait"></div>'
		+ '<div class="music_video_receiver_bar"><span class="music_video_receiver_label"></span>'
		+ '<button type="button" class="music_video_receiver_close" aria-label="Close">&times;</button></div>';
	(document.body || document.documentElement).appendChild(wrap);
	var wait = (typeof jawnosT === 'function') ? jawnosT('Waiting for picture…') : '';
	musicVideoReceiverWait(wait || 'Waiting for picture…');
	var label = wrap.querySelector('.music_video_receiver_label');
	if (label) { label.textContent = info.title || info.source || ''; }
	var canvas = wrap.querySelector('canvas');
	r.canvas = canvas;
	r.ctx = canvas.getContext('2d');
	// The engine program bakes the colour enhancement into its frames; the
	// compatible pump's frames are raw and are filtered here. `engine` says
	// which, so the enhanced engine frames are not filtered a second time.
	r.engine = info.engine ? 1 : 0;
	if (!r.engine) { musicVideoEnhanceApplyValues(canvas, info.enhance || {}); }
	wrap.querySelector('.music_video_receiver_close').addEventListener('click', function() { musicVideoReceiverClose(); });
	var ws;
	try { ws = new WebSocket(musicVideoReceiverUrl(r.stream, info)); }
	catch (e) { return; }
	ws.binaryType = 'arraybuffer';
	r.ws = ws;
	ws.onmessage = function(e) {
		if (typeof e.data == 'string') {
			var d = null;
			try { d = JSON.parse(e.data); } catch (err) {}
			if (d && d.action == 'subtitle') { musicVideoReceiverSubs(d.text || ''); }
			if (d && (d.action == 'seek' || d.action == 'resume')) { music_video_receiver.queue = []; }
			if (d && d.action == 'delay') { music_video_receiver.delay = Math.max(0, Math.min(1500, parseFloat(d.ms) || 0)); }
			if (d && d.action == 'enhance' && d.enhance && !r.engine) { musicVideoEnhanceApplyValues(r.canvas, d.enhance); }
			if (d && d.action == 'stop') { musicVideoReceiverClose(); }
			return;
		}
		musicVideoReceiverFrame(e.data);
	};
	ws.onclose = function() {
		if (music_video_receiver.ws === ws) {
			music_video_receiver.ws = null;
			if ((typeof musicScopedEl == 'function' ? musicScopedEl('music_video_receiver') : document.getElementById('music_video_receiver'))) {
				var wait = (typeof jawnosT === 'function') ? jawnosT('The picture stopped') : '';
				musicVideoReceiverWait(wait || 'The picture stopped');
			}
		}
	};
	if (r.timer) { clearInterval(r.timer); }
	// thirty a second is the most anyone can see and the pump's own ceiling;
	// musicVideoReceiverDraw draws nothing while the canvas has no box
	r.timer = setInterval(musicVideoReceiverDraw, 1000 / 30);
}

function musicVideoReceiverWait(text) {
	var el = document.querySelector('#music_video_receiver .music_video_receiver_wait');
	if (!el) { return; }
	el.textContent = text || '';
	el.style.display = text ? 'block' : 'none';
}

function musicVideoReceiverFrame(buf) {
	if (!buf || buf.byteLength < 4) { return; }
	var r = music_video_receiver;
	// no box, no drawing: frames are dropped rather than decoded into a canvas
	// nobody can see. The draw interval's own check resumes the picture when the
	// overlay comes back, and the next frame paints it.
	if (!musicVideoReceiverShown(r)) { return; }
	var magic = new Uint8Array(buf, 0, 4);
	if (magic[0] === 0x4A && magic[1] === 0x56 && magic[2] === 0x49 && magic[3] === 0x44) {
		// JVID: the engine's live program, a 32-byte big-endian header then
		// tightly strided RGBA. It is drawn as it arrives and never enters the
		// lip-sync queue, which belongs to the Music player's picture.
		if (buf.byteLength < 32 || !r.ctx) { return; }
		// the engine may broadcast faster than the eye; keep the picture at most
		// one draw per 30th of a second, without touching its resolution
		var now = Date.now();
		if (r.drawAt && (now - r.drawAt) < 1000 / 30 - 2) { return; }
		r.drawAt = now;
		var jv = new DataView(buf);
		if (jv.getUint16(4, false) != 1) { return; }
		var w = jv.getUint32(8, false);
		var h = jv.getUint32(12, false);
		var stride = jv.getUint32(16, false);
		if (!w || !h || stride < w * 4) { return; }
		if (buf.byteLength < 32 + stride * h) { return; }
		var pixels = new Uint8Array(buf, 32);
		if (r.canvas.width != w || r.canvas.height != h) { r.canvas.width = w; r.canvas.height = h; }
		var image;
		try { image = r.ctx.createImageData(w, h); } catch (e) { return; }
		for (var y = 0; y < h; y++) {
			var row = y * stride;
			image.data.set(pixels.subarray(row, row + w * 4), y * w * 4);
		}
		try { r.ctx.putImageData(image, 0, 0); } catch (e) { return; }
		musicVideoReceiverWait('');
		return;
	}
	if (buf.byteLength < 17) { return; }
	var dv = new DataView(buf);
	if (dv.getUint32(0, true) != 0x4D564944) { return; }
	var seq = dv.getUint32(12, true);
	if (seq <= r.lastSeq) { return; }
	r.lastSeq = seq;
	// the pump may run faster than the eye; enqueue at most ~30 a second so the
	// decode matches the display, and never lower the frames' own quality
	var arrived = Date.now();
	if (r.arriveAt && (arrived - r.arriveAt) < 1000 / 30 - 2) { return; }
	r.arriveAt = arrived;
	var blob = new Blob([new Uint8Array(buf, 16)], { type: 'image/jpeg' });
	var item = { seq: seq, media: dv.getFloat64(4, true), due: Date.now() + r.delay, bitmap: null, img: null };
	r.queue.push(item);
	// a slow link or a busy decoder must not grow a second of pictures in memory.
	// The cap follows the lip-sync delay: at 24 fps a 500 ms delay needs its own
	// 12 frames before the newest ones, and trimming below that would throw away
	// pictures that are not due yet.
	var cap = Math.max(8, Math.ceil((r.delay || 0) / 33) + 8);
	if (r.queue.length > cap) { r.queue.splice(0, r.queue.length - cap); }
	if (window.createImageBitmap) {
		createImageBitmap(blob).then(function(bm) { item.bitmap = bm; }).catch(function() {});
	} else {
		var img = new Image();
		item.img = img;
		img.onload = function() {};
		try { img.src = URL.createObjectURL(blob); } catch (e) {}
	}
}

function musicVideoReceiverDraw() {
	var r = music_video_receiver;
	if (!r.ctx || !r.queue.length) { return; }
	// the overlay may be hidden, collapsed or behind another window; draw only
	// when its canvas has a box on screen
	if (!musicVideoReceiverShown(r)) { return; }
	var now = Date.now();
	var pick = null, idx = -1;
	for (var i = 0; i < r.queue.length; i++) {
		var it = r.queue[i];
		if (it.due > now) { break; }
		if (it.bitmap || (it.img && it.img.complete && it.img.naturalWidth)) { pick = it; idx = i; }
	}
	if (!pick) { return; }
	r.queue.splice(0, idx + 1);
	var w = 0, h = 0;
	if (pick.bitmap) { w = pick.bitmap.width; h = pick.bitmap.height; }
	else if (pick.img) { w = pick.img.naturalWidth; h = pick.img.naturalHeight; }
	if (!w || !h) { return; }
	if (r.canvas.width != w || r.canvas.height != h) { r.canvas.width = w; r.canvas.height = h; }
	try {
		if (pick.bitmap) { r.ctx.drawImage(pick.bitmap, 0, 0); pick.bitmap.close(); }
		else { r.ctx.drawImage(pick.img, 0, 0); try { URL.revokeObjectURL(pick.img.src); } catch (e) {} }
	} catch (e) {}
	r.drawAt = Date.now();
	musicVideoReceiverWait('');
}

function musicVideoReceiverSubs(text) {
	var el = document.querySelector('#music_video_receiver .music_video_receiver_subs');
	if (el) { el.textContent = text || ''; }
}

function musicVideoReceiverClose(stream) {
	var r = music_video_receiver;
	if (stream && r.stream && stream != r.stream) { return; }
	if (r.timer) { clearInterval(r.timer); r.timer = 0; }
	if (r.ws) { try { r.ws.close(); } catch (e) {} }
	r.ws = null;
	r.stream = '';
	r.queue = [];
	r.lastSeq = -1;
	r.canvas = null;
	r.ctx = null;
	var el = (typeof musicScopedEl == 'function' ? musicScopedEl('music_video_receiver') : document.getElementById('music_video_receiver'));
	if (el && el.parentNode) { el.parentNode.removeChild(el); }
}

$(document).on('click', '#music_video_presets .music_video_preset', function(e) {
	e.preventDefault();
	music_video.preset = $(this).attr('data-preset') || 'off';
	if (music_video.preset == 'clean' || music_video.preset == 'hd' || music_video.preset == 'cinema') {
		music_video.sharpen = { clean: 30, hd: 45, cinema: 60 }[music_video.preset];
	}
	else if (music_video.preset == 'off') { music_video.sharpen = 0; }
	musicVideoPaint();
	musicVideoEnhanceApply();
	musicVideoSave();
	// The engine bakes the enhancement into its plan, so a preset change re-plans
	// the picture; the browser path is already re-dressed by CSS above.
	musicVideoEngineReplan();
});

$(document).on('input', '#music_video_sharpen', function() {
	var v = parseFloat(this.value);
	if (!isFinite(v)) { return; }
	music_video.sharpen = Math.max(0, Math.min(100, v));
	music_video.preset = 'custom';
	musicPick('#music_video_presets .music_video_preset').attr('state', 'off');
	musicPick('#music_video_sharpen_value').text(Math.round(music_video.sharpen) + '%');
	// the CSS re-dress is live; the engine re-plans once the slider settles
	musicVideoEnhanceApply();
	musicVideoSave();
});
$(document).on('change', '#music_video_sharpen', function() { musicVideoEngineReplan(); });

// The picture on this machine is a screen of its own. With it off the video is
// hidden and the player falls back to the way it shows a music file, while the
// sound (and any other screen's picture) carries on.
function musicScreenApply() {
	var video = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	if (!video) { return; }
	var is_video = !!(tree && tree.songs && tree.songs[0] && tree.songs[0].type == 'video');
	if (!is_video) { return; }
	if (music_video.me) {
		video.style.visibility = '';
		video.style.display = '';
		musicPick('#video').attr('type', 'video').show();
		musicPick('#album_cover').hide();
	}
	else {
		// display:none keeps the element decoding and playing sound
		musicPick('#music_library').show();
		musicPick('#video').hide();
		musicPick('#video').attr('type', 'audio');
		musicPick('#album_cover').show();
	}
}

$(document).on('click', '#music_audio_output .music_video_output_select', function(e) {
	e.preventDefault();
	var key = $(this).attr('value');
	if (key == 'me') {
		music_video.me = music_video.me ? 0 : 1;
		musicVideoPaint();
		musicVideoOutputsSave();
		musicVideoSave();
		musicScreenApply();
		return;
	}
	var m = musicVideoMachineByKey(key);
	if (!m) { return; }
	m.enabled = m.enabled ? 0 : 1;
	musicVideoPaint();
	musicVideoOutputsSave();
	if (tree && tree.sound && tree.sound.state == 1 && tree.songs && tree.songs[0] && tree.songs[0].type == 'video') {
		if (!music_video_stream.active && musicVideoEnabledMachines().length) { musicVideoStart(); }
		else { musicVideoOutputsUpdate(); }
	}
});

$(document).on('change', '.music_video_quality_select', function() {
	var key = $(this).attr('data-key');
	var cap = $(this).val();
	var m = musicVideoMachineByKey(key);
	if (!m) { return; }
	m.cap = /^(auto|high|medium|low|lowest)$/.test(cap) ? cap : 'auto';
	musicVideoPaint();
	musicVideoOutputsSave();
	if (music_video_stream.active) { musicVideoOutputsUpdate(); }
});

$(document).on('change', '#music_video_quality, #music_video_fps', function() {
	var q = musicPick('#music_video_quality').val();
	music_video.quality = /^(720p|1080p|2160p|4320p)$/.test(q) ? q : '720p';
	var f = parseInt(musicPick('#music_video_fps').val(), 10);
	music_video.fps = (f == 15 || f == 24 || f == 30) ? f : 24;
	musicVideoSave();
	if (tree && tree.sound && tree.sound.state == 1) { musicVideoStart(); }
});

$(document).on('change', '#music_video_remote_engine', function() {
	music_video.remote_engine = ($(this).val() == 'engine') ? 1 : 0;
	musicVideoSave();
	if (tree && tree.sound && tree.sound.state == 1) { musicVideoStart(); }
});

// The local picture choice is this machine's own: a change restarts the engine
// run for the current video (musicVideoMseStart sees the new mode), while the
// remote picture program and its screens are left alone.
$(document).on('change', '#music_video_local_engine', function() {
	var v = $(this).val();
	music_video.local_engine = (v == 'browser' || v == 'engine') ? v : 'compat';
	musicVideoPaint();
	musicVideoSave();
	if (tree && tree.sound && tree.sound.state == 1 && tree.songs && tree.songs[0] && tree.songs[0].type == 'video') {
		musicVideoStart(true);
	}
});

// The audio path is this machine's own: Browser keeps the element's native
// A/V sync; Engine plays the sound in jawnos-audio, which is also the master
// clock, so audio effects and perfect sync can coexist. A change restarts the
// local picture run (the audio path is part of its identity).
$(document).on('change', '#music_video_local_audio', function() {
	music_video.local_audio = ($(this).val() == 'engine') ? 'engine' : 'browser';
	musicVideoPaint();
	musicVideoSave();
	// Engine mode owns the rack; Browser mode hands it to the Web Audio graph.
	try { musicRackApply(); } catch (e) {}
	if (tree && tree.sound && tree.sound.state == 1 && tree.songs && tree.songs[0] && tree.songs[0].type == 'video') {
		musicVideoStart(true);
	}
});

// The video pedalboard's controls live in the Audio drawer. A control's
// `change` (a toggle, a selection, or a number left) applies the rack at once;
// a keystroke only records the value, so a number is not replanned per digit.
// Apply re-sends the whole rack. The MSE hello/start carry the ops.
$(document).on('change', '#music_video_fx [data-fx-op]', function() {
	musicVideoFxRead();
	musicVideoSave();
	musicVideoEngineReplan();
});
$(document).on('input', '#music_video_fx [data-fx-op]', function() {
	musicVideoFxRead();
	musicVideoSave();
});
// A card's arrows swap it with its neighbour in fx.order, repaint the order and
// re-plan. Reading first keeps values and the current order in step.
$(document).on('click', '#music_video_fx .video_fx_pedal_move button[data-fx-move]', function(e) {
	if (e && e.preventDefault) { e.preventDefault(); }
	var dir = $(this).attr('data-fx-move');
	var name = $(this).closest('.video_fx_pedal[data-fx-pedal]').attr('data-fx-pedal');
	if (!name || (dir != 'up' && dir != 'down')) { return; }
	musicVideoFxRead();
	var fx = music_video.fx;
	var order = fx.order.slice();
	var i = order.indexOf(name);
	var j = (dir == 'up') ? i - 1 : i + 1;
	if (i < 0 || j < 0 || j >= order.length) { return; }
	var tmp = order[i];
	order[i] = order[j];
	order[j] = tmp;
	fx.order = order;
	music_video.fx = musicVideoFxClamp(fx);
	musicVideoFxPaint();
	musicVideoSave();
	musicVideoEngineReplan();
});
// The foot plate is a real button: it toggles the pedal's checkbox and rides
// the same read/save/replan path as a change, without firing a second change.
$(document).on('click', '#music_video_fx .video_fx_pedal_stomp', function(e) {
	if (e && e.preventDefault) { e.preventDefault(); }
	var box = $(this).closest('.video_fx_pedal[data-fx-pedal]').find('input[type="checkbox"][data-fx-op]').first();
	if (!box.length) { return; }
	box.prop('checked', !box.prop('checked'));
	musicVideoFxRead();
	musicVideoSave();
	musicVideoEngineReplan();
});
$(document).on('click', '#music_video_fx_apply', function(e) {
	if (e && e.preventDefault) { e.preventDefault(); }
	musicVideoFxApply();
});

function musicAudioPanelLoad(show) {
	// the sheet moved onto the frame, not the fresh shell a render may have left
	var panel = musicConfigSheet('music_audio_panel');
	if (!panel.length) { return Promise.resolve(); }
	// the drawer floats over the theatre picture like the configuration sheet
	if (show) { musicConfigShow(panel); }
	if (music_audio_loading) { return music_audio_loading; }
	var request = $.ajax({
		url: '/music/audio',
		type: 'GET',
		dataType: 'json',
		cache: false,
		success: function(r) {
			if (!r || !r.html) { return; }
			// the drawer belongs to this machine, including the output list
			if (r.mao) { mao = r.mao; }
			if (r.mvo) { music_video.mvo = r.mvo; }
			if (r.video_machines) { music_video_machines = r.video_machines; }
			if (r.video_me !== undefined) { music_video.me = (r.video_me === 0 || r.video_me === 'off' || r.video_me === false) ? 0 : 1; }
			panel.html(r.html);
			if (!musicEqualizerFromEqualizer(r.equalizer)) { musicEqualizerLoad(); }
			musicSyncOffsetRead();
			musicLocalDelayRead();
			musicCrossfadeRead();
			musicRemoteDelayShow();
			if (r.video) { musicVideoSet(r.video); }
			musicVideoPaint();
			musicVideoEnhanceApply();
			musicAudioFxPaint();
			if (musicEqualizerDirty() && musicGraphWanted() && !(musicVisual && musicVisual.limiter)) {
				try { musicAudioGraph(); } catch (e) {}
			}
			musicEqualizerApply();
			$.each(mao, function(k, v) { musicOutputPaint(k, v); });
			musicStreamPaint();
			musicScreenApply();
			if (musicRemoteTarget()) { musicRemoteSettingsLoad(); }
		},
		error: function() { /* keep whatever the drawer already holds */ },
		complete: function() { music_audio_loading = null; }
	});
	music_audio_loading = request;
	return request;
}

$(document).on('click', '#music_audio_toggle', function() {
	var panel = musicConfigSheet('music_audio_panel');
	if (panel.is(':visible')) { panel.hide(); return; }
	// the configuration sheet is left alone: both can be open at once
	musicAudioPanelLoad(true);
});

// The player bar's equalizer and gear toggles were removed: the top interface
// carries both and rides into fullscreen with the player, so the bar has one
// set of doors only.

$(document).on('click', '#music_audio_close', function(e) {
	e.preventDefault();
	// close the sheet the X belongs to, never whichever '#id' comes first
	$(this).closest('.music_cfg_drawer').hide();
});

$(document).on('click', '#music_configuration_toggle', function() {
	var mc = musicConfigSheet('music_configuration');
	var remote_uuid = mc.attr('remote_uuid');
	if (mc.is(':visible')) {
		mc.hide();
	}
	else {
		// the Audio sheet is left alone: both can be open at once
		musicConfigShow(mc);
		$.ajax({
			url: '/music/configuration',
			type: 'GET',
			// The drawer is rebuilt from the server on every open. Do not let the
			// browser answer from its cache: after a code sync it kept showing an
			// output list that no longer existed.
			cache: false,
			// name the loaded remote library so the panel can show it as the
			// current selection instead of losing it
			data: { remote_uuid: remote_uuid },
			success: function(response) {
				mc.html(response.html);
				volumeChecker();
			}
		});
	}
});

$(document).on('click', '.all_music', function() {
	var library = $(this).attr('library');
	var enabled = $(this).attr('enabled');
	if (enabled == 'yes') {
		enabled = 'no';
	}
	else {
		enabled = 'yes';
	}
	$(this).attr('enabled', enabled);
	var setting = 'all_' + library;
	var new_settings = {};
	new_settings[setting] = enabled;
	searchMusic({ 'new_settings': new_settings });
});

// ---- the visualiser ---------------------------------------------------------
//
// An audio file has no picture, so the player draws the sound instead - on a
// canvas that is never itself seen: the drawing is handed to a muted video as
// its stream (canvas.captureStream), and that video wears the player's own
// picture styles. The sound's picture therefore reaches the player the way a
// video track's does: the corner thumbnail while the library is up, the whole
// player in the theatre or in fullscreen. The four drawings are the dropdown in
// the tools panel (None leaves the player to its album cover); the choice rides
// in the player cache like theatre_mode.
//
// The sound is tapped with the Web Audio API. An element can only be captured
// once, so the graph is made lazily and then kept for the page: source ->
// normaliser -> makeup gain -> limiter -> analyser -> destination. The element
// still behaves as it normally would, so volume, mute, seeking and src changes
// all still do what they did - what you hear is what is drawn. The normaliser
// and the visualiser share this one graph: a second createMediaElementSource on
// the same element throws, and whichever of the two asked first would take the
// sound with it.

var musicVisual = {
	mode: 'none',
	ctx: null,
	el: null,
	source: null,
	analyser: null,
	compressor: null,
	makeup: null,
	limiter: null,
	leveler: null,
	localGain: null,
	remoteGain: null,
	localDelay: null,
	localSplit: null,
	localLeft: null,
	localRight: null,
	localMerge: null,
	// The engine-primary overlay's own capture into the shared chain, kept
	// apart from #video's so a later audio track still has its capture.
	overlaySource: null,
	overlayEl: null,
	graphLatency: 0,
	eqFilters: null,
	eqBass: null,
	freq: null,
	raf: 0,
	last: 0,
	lastDraw: 0,
	waitTimer: 0,
	io: null,
	ioCanvas: null,
	track: null,
	resumeAt: 0,
	canvas: null,
	feedCanvas: null,
	stream: null,
	painted: null,
	peaks: [],
	dots: [],
	dotW: 0,
	dotH: 0,
	art: null,
	st: null
};
musicShared.output = musicVisual;

function musicVisualState() {
	if (!musicVisual.st) {
		musicVisual.st = { t: 0, bass: 0.05, mid: 0.05, treble: 0.05, level: 0.05, centroid: 0.1, avg: 0.05, beat: false, lastBeat: -1, hue: 0 };
	}
	return musicVisual.st;
}

// ---- the full screen a reload puts back -------------------------------------
//
// Chromium grants requestFullscreen only to a press: a page that has just
// loaded is refused, however sure it is the person wants the picture big. So a
// reload restores the player's full-screen view as a dress of its own - the
// `music_fullscreen` class on #music (music.css) and `window_music_full` on its
// window, which lifts it over the desk and puts its title bar away - and the
// next press asks the browser for the top layer. F, the fullscreen button, the
// first click in the player, and Escape all work the way they do in the real
// thing; the dress only differs in that the browser's own chrome is still there
// until that press lands.
// The desktop shell can synthesize a trusted click, which is what the browser
// wants and a page cannot give itself. A tiny corner target turns that click
// into the request: the shell clicks its own bottom-left, the target catches
// it, and musicPlayerFullscreen runs inside the click's activation. The target
// only exists while the restored dress is up and is gone within a second.
function musicFullscreenGestureRemove() {
	musicPick('#music_fullscreen_gesture').remove();
}
function musicFullscreenGestureAsk() {
	musicFullscreenGestureRemove();
	// The marker and the shim are both installed by the desktop shell's own
	// script; the Manager app's jawnosDesktopCall helper is a lazy part and may
	// not be loaded in a page that only holds the player.
	if (!window.JawnDesktop || !window.webkit || !window.webkit.messageHandlers
		|| !window.webkit.messageHandlers.jawnos) { return; }
	var target = $('<div id="music_fullscreen_gesture"></div>')
		.attr('aria-hidden', 'true')
		.css({
			position: 'fixed', left: '0px', bottom: '0px',
			width: '16px', height: '16px', opacity: '0',
			'z-index': 2147483647
		})
		.on('click', function (e) {
			e.preventDefault();
			e.stopPropagation();
			musicFullscreenGestureRemove();
			// The press is real: a request left pending by the restore's own
			// attempt must not swallow it.
			musicFullscreenAsking = false;
			if (musicPseudoFullscreen() && !musicFullscreenElement()) { musicPlayerFullscreen(1); }
		});
	musicPick('#music').append(target);
	// Send the target's own middle: a window with a scrollbar or a chrome bar
	// moves the page's bottom-left away from the widget's, and the shell should
	// click the target, not the box around it.
	var rect = target[0].getBoundingClientRect();
	try {
		window.webkit.messageHandlers.jawnos.postMessage(JSON.stringify({
			action: 'resume_fullscreen',
			args: { x: Math.round(rect.left + rect.width / 2), y: Math.round(rect.top + rect.height / 2) }
		}));
	}
	catch (e) {}
	// The shell clicks the target at once; this is only the cleanup for a
	// desktop that does not know the action, or a window that is not the shell's.
	setTimeout(musicFullscreenGestureRemove, 1200);
}

function musicFullscreenOn(force) {
	if (musicRemoteTarget() && !force) { return; }
	var m = musicPick('#music');
	if (!m.length) { return; }
	m.addClass('music_fullscreen');
	musicFullscreenWindow(true);
	musicFullscreenIntent = true;
	clearTimeout(musicFullscreenExitTimer);
	musicPicturePlace();
	musicVisualSelectSize();
	musicChaptersRefresh();
	musicTitleFit();
	musicChromeShow(musicPick('#interface'));
	musicChromeShow(musicPick('#music .media_controls.music_player_bar'));
	musicChromeArm();
	// the native picture fills the viewport (behind the page) from here
	if (typeof musicNativeVideoSoon == 'function') { try { musicNativeVideoSoon(); } catch (e) {} }
}
function musicFullscreenOff() {
	var m = musicPick('#music');
	if (!m.length) { return; }
	m.removeClass('music_fullscreen');
	musicFullscreenWindow(false);
	musicFullscreenRestoreDisarm();
	musicFullscreenGestureRemove();
	// the full-screen picture is over: windowed mode has no reason to keep
	// the bars off the edges, so give both back
	musicChromeShow(musicPick('#interface'));
	musicChromeShow(musicPick('#music .media_controls.music_player_bar'));
	musicTitleFit();
	musicPicturePlace();
	musicVisualSelectSize();
	musicChaptersRefresh();
	// back above the page: the native picture returns to the window's box
	if (typeof musicNativeVideoSoon == 'function') { try { musicNativeVideoSoon(); } catch (e) {} }
}
// The window around the player: raised over the taskbar and dock, title bar
// away. The window's own full-view mode keeps its own class, so a person who
// had given the Music window the whole glass before the reload keeps it.
function musicFullscreenWindow(on) {
	var wind = musicPick('#music').closest('.wind');
	if (!wind.length) { return; }
	if (on) { wind.addClass('window_music_full'); }
	else { wind.removeClass('window_music_full'); }
}
function musicFullscreenRestoreDisarm() {
	musicPick('#music').off('pointerdown.music_fs_restore');
}
// The first press after a restore is the gesture the browser wants. It is only
// armed while the dress is showing, and a press on Escape is left to the
// keyboard handler, which leaves the dress instead of asking for the screen.
function musicFullscreenRestoreArm() {
	musicPick('#music').off('pointerdown.music_fs_restore').one('pointerdown.music_fs_restore', function() {
		if (musicPseudoFullscreen() && !musicFullscreenElement()) { musicFullscreenAsking = false; musicPlayerFullscreen(); }
	});
}
function musicFullscreenRestoreApply() {
	if (!musicFullscreenRestorePending) { return; }
	musicFullscreenRestorePending = false;
	musicFullscreenOn();
	musicFullscreenRestoreArm();
	// Ask anyway: an engine that grants fullscreen without a press lands the
	// top-layer picture here, and one that refuses keeps the dress above.
	musicPlayerFullscreen();
	// In the desktop app the shell can supply the press instead; the browser
	// keeps the dress and the next real press.
	musicFullscreenGestureAsk();
}
// Escape (and any explicit leave) takes the dress off for good; the intent is
// written false at once, so a later reload does not put the player back big.
function musicFullscreenLeave() {
	if (!musicPseudoFullscreen()) { return false; }
	musicFullscreenOff();
	musicFullscreenIntent = false;
	clearTimeout(musicFullscreenExitTimer);
	try { playerCacheSaver(undefined, true); } catch (e) {}
	return true;
}

// A controller's full-screen press. The command arrives with no press behind
// it, so the host puts up the same full-screen dress a reload restores and asks
// its desktop shell for the trusted click that turns it into the real top
// layer; a browser keeps the dress until the next real press. Leaving takes the
// dress off and steps out of the top layer too. The intent is written at once,
// so the controller's next poll sees the state it just asked for.
function musicFullscreenSet(on) {
	on = (on === true || on == 1 || on == '1' || on == 'on' || on == 'true');
	if (on) {
		musicFullscreenIntent = true;
		clearTimeout(musicFullscreenExitTimer);
		musicFullscreenOn(1);
		// The controller's press is the same as this machine's own fullscreen
		// button: ask for the real top layer too, and leave the first press after
		// this to promote a browser that refuses without one.
		musicFullscreenRestoreArm();
		if (!musicFullscreenElement()) { musicPlayerFullscreen(1); }
		try { playerCacheSaver(undefined, true); } catch (e) {}
		musicFullscreenGestureAsk();
		return;
	}
	musicFullscreenLeave();
	musicFullscreenWindow(false);
	var m = musicPick('#music');
	m.removeClass('music_fullscreen');
	var wind = m.closest('.wind');
	if (wind.length && typeof windowFullViewportLeave === 'function') {
		try { windowFullViewportLeave(wind); } catch (e) {}
	}
	// Leave any top-layer fullscreen too, not only one whose element still
	// looks like the player's: a window or whole-page fullscreen has to go the
	// same way, or "leave fullscreen" would claim the window while the glass
	// stays full.
	var fs = document.fullscreenElement || document.webkitFullscreenElement;
	if (fs) {
		try {
			var out = document.exitFullscreen ? document.exitFullscreen()
				: (document.webkitExitFullscreen ? document.webkitExitFullscreen() : null);
			if (out && out.catch) { out.catch(function () {}); }
		} catch (e) {}
	}
	musicFullscreenIntent = false;
	clearTimeout(musicFullscreenExitTimer);
	try { playerCacheSaver(undefined, true); } catch (e) {}
}

// Fullscreen for the player, the way the picture needs it: the whole player
// goes fullscreen, not the <video> element. A fullscreened <video> is the
// browser's own media element, so moving the mouse over it brings the browser's
// controls and never the player's: those are siblings of the element and so
// outside the fullscreen element. Taking the player instead puts #interface and
// the transport (with the dropdown that chooses the visualisation) inside it,
// and the video include's own mousemove handler brings them in and out as it
// does in the theatre. The sound's picture, the visualiser's video, rides along
// the same way.
function musicPlayerFullscreen(force) {
	if (musicRemoteTarget() && !force) { musicRemoteFullscreenToggle(); return; }
	var v = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	if (!v) { return; }
	// the button (and F) is a toggle: a second press leaves fullscreen
	var fs = document.fullscreenElement || document.webkitFullscreenElement;
	if (fs) {
		musicFullscreenIntent = false;
		clearTimeout(musicFullscreenExitTimer);
		musicFullscreenWindow(false);
		var out = document.exitFullscreen ? document.exitFullscreen()
			: (document.webkitExitFullscreen ? document.webkitExitFullscreen() : null);
		if (out && out.catch) { out.catch(function () {}); }
		try { playerCacheSaver(undefined, true); } catch (e) {}
		return;
	}
	// A press while the restored dress is up asks for the real thing; a restore
	// with no press behind it is refused and leaves the dress in place.
	if (musicFullscreenAsking) { return; }
	musicFullscreenAsking = true;
	setTimeout(function () { musicFullscreenAsking = false; }, 1500);
	if (v.getAttribute('type') == 'video') {
		$(v).show();
	}
	else {
		$(v).hide();
	}
	var target = (typeof musicScopedEl == 'function' ? musicScopedEl('music') : document.getElementById('music')) || v;
	// a restore asks outside a click, where an engine can refuse synchronously
	var p = null;
	try {
		p = target.requestFullscreen ? target.requestFullscreen()
			: (target.webkitRequestFullscreen ? target.webkitRequestFullscreen() : null);
	}
	catch (e) { p = null; }
	if (p && p.then) {
		p.then(function () { musicFullscreenAsking = false; },
			function () { musicFullscreenAsking = false; });
	}
	else { musicFullscreenAsking = false; }
}

// The stream tap is a per-context worklet node. It is dropped when the window
// parks, and the next stream builds a fresh one in the same context.
function musicStreamTapForget() {
	if (musicStreamTap.node) {
		try { musicStreamTap.node.disconnect(); } catch (e) {}
		musicStreamTap.node = null;
	}
	if (musicStreamTap.sink) {
		try { musicStreamTap.sink.disconnect(); } catch (e) {}
		musicStreamTap.sink = null;
	}
	musicStreamTap.ready = false;
	musicStreamTap.loading = null;
	musicStreamTap.source = 'local';
	if (typeof musicVisual != 'undefined' && musicVisual) { musicVisual.remoteTapNode = null; }
}
// Take the element (and the tap) out of the graph entirely, for a close or a
// real unload.
function musicAudioDetach() {
	if (typeof musicVisual == 'undefined' || !musicVisual) { return; }
	if (typeof musicZero != 'undefined') { musicZeroStop(); }
	if (typeof musicBufferCross != 'undefined' && musicBufferCross) {
		musicBufferCrossStop();
		musicBufferPrefetchDispose();
	}
	if (musicVisual.sourceGain) {
		try { musicVisual.sourceGain.disconnect(); } catch (e) {}
		musicVisual.sourceGain = null;
	}
	if (musicVisual.retireSource) {
		try { musicVisual.retireSource.disconnect(); } catch (e) {}
		musicVisual.retireSource = null;
	}
	if (musicVisual.retireGain) {
		try { musicVisual.retireGain.disconnect(); } catch (e) {}
		musicVisual.retireGain = null;
	}
	if (musicVisual.source) {
		try { musicVisual.source.disconnect(); } catch (e) {}
		musicVisual.source = null;
	}
	musicVisual.el = null;
	musicStreamTapForget();
}
// Closing the window or leaving the page closes the AudioContext, which is what
// releases its Pulse stream. (The streams that accumulated were the unused
// contexts treeMaker used to make on every re-render; see treeMaker.)
// A context left running with its only element paused still renders its whole
// graph: this engine's FakeAudioWorker fires a callback every ~10 ms, a steady
// few percent of a core for a window that is doing nothing. Park it once
// nothing has played for a while, and wake it on the next play. A short pause
// keeps the context running, so an ordinary pause/resume behaves as before.
var musicAudioIdleMs = 15000;
var musicAudioIdleAt = 0;
function musicAudioBusy() {
	if (typeof musicPlaybackAlive == 'function' && musicPlaybackAlive()) { return true; }
	if (typeof musicWindowAnyPlaying == 'function' && musicWindowAnyPlaying()) { return true; }
	if (typeof musicStream != 'undefined' && musicStream && musicStream.active) { return true; }
	if (typeof musicStreamTap != 'undefined' && musicStreamTap && musicStreamTap.node) { return true; }
	if (typeof musicAhead != 'undefined' && musicAhead && musicAhead.el
		&& !musicAhead.el.paused && !musicAhead.el.ended) { return true; }
	if (typeof musicGapless != 'undefined' && musicGapless
		&& ((musicGapless.el && !musicGapless.el.paused && !musicGapless.el.ended)
			|| (musicGapless.retiring && !musicGapless.retiring.paused))) { return true; }
	if (typeof musicBufferCross != 'undefined' && musicBufferCross && musicBufferCross.el
		&& !musicBufferCross.el.paused && !musicBufferCross.el.ended) { return true; }
	if (typeof musicZero != 'undefined' && musicZero
		&& (musicZero.source || musicZero.pendingSource || musicZero.armed)) { return true; }
	if (typeof music_video_mse != 'undefined' && music_video_mse && music_video_mse.overlay
		&& !music_video_mse.overlay.paused && !music_video_mse.overlay.ended) { return true; }
	return false;
}
function musicAudioIdleSuspend() {
	var ctx = musicVisual && musicVisual.ctx;
	if (!ctx || ctx.state != 'running' || musicAudioBusy()) { return; }
	try {
		var p = ctx.suspend();
		if (p && p.catch) { p.catch(function () {}); }
	} catch (e) {}
}
function musicAudioIdleTick() {
	var ctx = musicVisual && musicVisual.ctx;
	if (!ctx || ctx.state != 'running') { musicAudioIdleAt = 0; return; }
	if (musicAudioBusy()) { musicAudioIdleAt = 0; return; }
	var now = Date.now();
	if (!musicAudioIdleAt) { musicAudioIdleAt = now; return; }
	if (now - musicAudioIdleAt >= musicAudioIdleMs) { musicAudioIdleSuspend(); }
}
function musicAudioIdleReset() {
	musicAudioIdleAt = 0;
}
function musicAudioClose() {
	if (typeof musicVisual == 'undefined' || !musicVisual || !musicVisual.ctx) { return; }
	musicAudioIdleReset();
	musicStreamStop();
	musicAudioDetach();
	musicAheadForget();
	var ctx = musicVisual.ctx;
	try { ctx.close(); } catch (e) {}
	musicVisual.ctx = null;
	musicVisual.analyser = null;
	musicVisual.compressor = null;
	musicVisual.leveler = null;
	musicVisual.makeup = null;
	musicVisual.limiter = null;
	musicVisual.localGain = null;
	musicVisual.remoteGain = null;
	musicVisual.localDelay = null;
	musicVisual.localSplit = null;
	musicVisual.localLeft = null;
	musicVisual.localRight = null;
	musicVisual.localMerge = null;
	musicVisual.graphLatency = 0;
	musicVisual.eqFilters = null;
	musicVisual.eqBass = null;
}
// Resume the audio context and, once it is running, finish a graph that was
// deferred while it was stopped. Returns the context state after the attempt.
function musicAudioResume() {
	var ctx = musicVisual.ctx;
	if (!ctx) { return null; }
	if (ctx.state == 'suspended' || ctx.state == 'interrupted') {
		var now = Date.now();
		if (now - musicVisual.resumeAt > 300) {
			musicVisual.resumeAt = now;
			var p = null;
			try { p = ctx.resume(); } catch (e) { return ctx.state; }
			// the capture waits for a running context; finish it once resume lands
			if (p && p.then) {
				musicVisual.resumePending = p;
				p.then(function () {
					if (musicVisual.resumePending === p) { musicVisual.resumePending = null; }
					if (musicVisual.ctx && musicVisual.ctx.state == 'running') {
						musicAudioGraph();
						musicBaselineApply();
						// the first play can build the context before it is running; the
						// stream's tap attach then failed and needs another look
						if (musicStream.active && !musicStream.attached) {
							musicStreamStart(tree.songs[0] ? tree.songs[0].file : '', tree.sound ? tree.sound.currentTime : 0);
						}
					}
				}).catch(function () {});
			}
		}
	}
	return ctx.state;
}
// The player's audio graph: made on first use and kept for the page. An element
// can only be captured once, and the graph has to stay in place or the sound
// goes with it. A re-opened window hands back a fresh element, so only the
// element's source is replaced; the rest of the chain (and the context, and so
// its single Pulse stream) stays.
function musicAudioGraph() {
	var el = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	if (!el) { return null; }
	if (!musicVisual.ctx || musicVisual.ctx.state == 'closed') {
		var Ctor = window.AudioContext || window.webkitAudioContext;
		if (!Ctor) { return null; }
		// 44.1 kHz: the Termux phones and tablets use an OpenSL sink at 44100, and
		// handing them 48000 made PulseAudio resample and buffer (a high-quality
		// video's 48 kHz audio arrived about a second late). A 48 kHz desk sink
		// resamples the other way, with a far smaller buffer.
		try { musicVisual.ctx = new Ctor({ sampleRate: 44100, latencyHint: 'interactive' }); }
		catch (e) { try { musicVisual.ctx = new Ctor(); } catch (e2) { return null; } }
		musicVisual.graphLatency = 0;
		musicVisual.eqFilters = null;
		musicVisual.eqBass = null;
		musicVisual.source = null;
		musicVisual.sourceGain = null;
		musicVisual.retireSource = null;
		musicVisual.retireGain = null;
		musicVisual.el = null;
		musicVisual.analyser = null;
		musicVisual.compressor = null;
		musicVisual.leveler = null;
		musicVisual.makeup = null;
		musicVisual.limiter = null;
		musicVisual.localGain = null;
		musicVisual.remoteGain = null;
		musicVisual.localDelay = null;
		musicVisual.localSplit = null;
		musicVisual.localLeft = null;
		musicVisual.localRight = null;
		musicVisual.localMerge = null;
		musicVisual.rackIn = null;
		musicVisual.rackOut = null;
		musicVisual.rackInserts = null;
		musicVisual.rackShape = '';
		musicVisual.remoteTapNode = null;
	}
	// A MediaElementSource takes the element's sound away from the page and into
	// the graph. Capturing while the context is stopped is silence with no direct
	// path back, so the capture waits until the context is actually running; the
	// resume above re-enters here once it is.
	var state = musicAudioResume();
	if (!musicVisual.source && state != 'running') { return null; }
	// Build the chain once per context. A closed window leaves it in place; the
	// next element only needs a new source in front of it.
	if (!musicVisual.limiter) {
		try {
			musicVisual.compressor = musicVisual.ctx.createDynamicsCompressor();
			musicVisual.leveler = musicVisual.ctx.createGain();
			musicVisual.makeup = musicVisual.ctx.createGain();
			musicVisual.limiter = musicVisual.ctx.createDynamicsCompressor();
			musicVisual.analyser = musicVisual.ctx.createAnalyser();
			musicVisual.analyser.fftSize = 2048;
			musicVisual.analyser.smoothingTimeConstant = 0.82;
			// The local output has its own gain and delay. The gain keeps the
			// element at full level, so the remote tap (taken at the limiter) still
			// hears the track while this machine is muted or `me` is off; the delay
			// is the Me trim for a picture presented a little after the sound.
			musicVisual.localGain = musicVisual.ctx.createGain();
			musicVisual.remoteGain = musicVisual.ctx.createGain();
			musicVisual.remoteGain.gain.value = musicRemoteVolume();
			musicVisual.localDelay = musicVisual.ctx.createDelay(10.0);
			musicVisual.localSplit = musicVisual.ctx.createChannelSplitter(2);
			musicVisual.localLeft = musicVisual.ctx.createGain();
			musicVisual.localRight = musicVisual.ctx.createGain();
			musicVisual.localMerge = musicVisual.ctx.createChannelMerger(2);
			musicVisual.localDelay.delayTime.value = musicLocalDelaySeconds();
			// The equalizer sits after the leveller and before the limiter, so the
			// peak guard still catches a boosted band and the remote tap hears the
			// same curve as this machine. A flat curve is 0 dB on every filter.
			musicVisual.eqFilters = [];
			var eq_prev = musicVisual.makeup;
			for (var eq_i = 0; eq_i < music_eq_freqs.length; eq_i++) {
				var eq_f = musicVisual.ctx.createBiquadFilter();
				eq_f.type = 'peaking';
				eq_f.frequency.value = music_eq_freqs[eq_i];
				eq_f.Q.value = 1.1;
				eq_f.gain.value = 0;
				eq_prev.connect(eq_f);
				eq_prev = eq_f;
				musicVisual.eqFilters.push(eq_f);
			}
			musicVisual.eqBass = musicVisual.ctx.createBiquadFilter();
			musicVisual.eqBass.type = 'lowshelf';
			musicVisual.eqBass.frequency.value = 90;
			musicVisual.eqBass.gain.value = 0;
			eq_prev.connect(musicVisual.eqBass);
			// The Audio drawer's effect rack sits between the equalizer and the
			// limiter, so a boosted pedal is still peak-guarded. An empty (or
			// bypassed) rack is a pass-through.
			musicVisual.rackIn = musicVisual.ctx.createGain();
			musicVisual.rackOut = musicVisual.ctx.createGain();
			musicVisual.eqBass.connect(musicVisual.rackIn);
			musicVisual.rackIn.connect(musicVisual.rackOut);
			musicVisual.rackOut.connect(musicVisual.limiter);
			musicVisual.compressor.connect(musicVisual.leveler);
			musicVisual.leveler.connect(musicVisual.makeup);
			musicVisual.limiter.connect(musicVisual.localGain);
			musicVisual.limiter.connect(musicVisual.remoteGain);
			musicVisual.localGain.connect(musicVisual.analyser);
			musicVisual.analyser.connect(musicVisual.localDelay);
			musicVisual.localDelay.connect(musicVisual.localSplit);
			musicVisual.localSplit.connect(musicVisual.localLeft, 0);
			musicVisual.localSplit.connect(musicVisual.localRight, 1);
			musicVisual.localLeft.connect(musicVisual.localMerge, 0, 0);
			musicVisual.localRight.connect(musicVisual.localMerge, 0, 1);
			musicVisual.localMerge.connect(musicVisual.ctx.destination);
			musicEqualizerApply();
			musicRackApply(true);
		}
		catch (e) {
			musicVisual.limiter = null;
			return null;
		}
	}
	// A video on WebKit keeps the element native even while a remote output is
	// playing: the context and chain are built for the lead's tap, but the main
	// element is not captured. Capturing it made the picture itself lag a second.
	if (!musicNativeVideoWanted() && (musicVisual.el !== el || !musicVisual.source)) {
		if (state != 'running') { return null; }
		// A crossfade needs the old element's source to keep playing while the new
		// one joins the same chain, so each source has its own gain. When the old
		// element is the one carrying the graph, move it to retireSource/retireGain
		// and let this new source be the active one.
		var cross = !!(typeof musicGapless != 'undefined' && musicGapless.retiring
			&& musicVisual.el === musicGapless.retiring && musicVisual.source && musicVisual.el !== el);
		if (cross) {
			musicVisual.retireSource = musicVisual.source;
			musicVisual.retireGain = musicVisual.sourceGain || null;
		}
		else {
			if (musicVisual.retireSource) { try { musicVisual.retireSource.disconnect(); } catch (e) {} }
			if (musicVisual.retireGain) { try { musicVisual.retireGain.disconnect(); } catch (e) {} }
			musicVisual.retireSource = null;
			musicVisual.retireGain = null;
			if (musicVisual.source) { try { musicVisual.source.disconnect(); } catch (e) {} }
			if (musicVisual.sourceGain) { try { musicVisual.sourceGain.disconnect(); } catch (e) {} }
		}
		musicVisual.source = null;
		musicVisual.sourceGain = null;
		try {
			var node = musicVisual.ctx.createMediaElementSource(el);
			var gain = musicVisual.ctx.createGain();
			// A buffer cross keeps the promoted element silent until the decoded
			// buffer hands the sound over; its gain is ramped up at the handoff.
			var hold_for_buffer = !!(typeof musicBufferCross != 'undefined'
				&& musicBufferCross.active && musicBufferCross.el === el);
			// A true-gapless clock element stays silent for the whole track: the
			// decoded buffer is the sound (crossfade 0, musicZero).
			var zero_clock = !!(typeof musicZero != 'undefined' && musicZero.clockEl === el);
			gain.gain.value = (hold_for_buffer || zero_clock) ? 0 : 1;
			node.connect(gain);
			gain.connect(musicVisual.compressor);
			musicVisual.source = node;
			musicVisual.sourceGain = gain;
			if (hold_for_buffer) { musicBufferCrossElementGain(el, gain); }
		}
		catch (e) {
			musicVisual.source = null;
			musicVisual.sourceGain = null;
			return null;
		}
		musicVisual.el = el;
		musicNormalizeParams();
		musicBaselineApply();
		musicVolumeApply();
		// The element carried the slider level onto its Pulse stream before
		// this capture; now the graph carries it, so the stream belongs back
		// at full scale (the health ping, debounced) or the two multiply.
		try { musicStreamHealthPing(); } catch (e) {}
		if (musicStreamTap.node && musicVisual.remoteTapNode !== musicStreamTap.node) {
			musicVisual.remoteTapNode = musicStreamTap.node;
			musicVisual.remoteGain.connect(musicStreamTap.node);
		}
	}
	if (musicWindowIsActive(musicWindowCurrent)) { musicAheadRetarget(); }
	musicLocalDelayApply();
	return musicVisual;
}

// ---- the engine-primary overlay through the same Web Audio chain -----------
//
// A media element can be captured once. The overlay is a separate element from
// #video, so its own MediaElementSource joins the one compressor as a second
// input; #video's capture (if it has one) is left intact for a later audio
// track. The equalizer, normalization and Me level are then the same nodes the
// browser element uses, so the overlay sounds like every other track. The
// source is released when the run stops and the element leaves the DOM.
function musicVideoGraphAttach() {
	if (typeof musicVideoPrimary != 'function' || !musicVideoPrimary()) { return; }
	var o = (typeof music_video_mse != 'undefined' && music_video_mse) ? music_video_mse.overlay : null;
	if (!o) { return; }
	if (musicVisual.overlayEl === o && musicVisual.overlaySource) { return; }
	// Nothing needs the graph: leave the element's sound native, so its picture
	// and sound keep the A/V sync the muxed stream gave them.
	if (!musicOverlayCaptureWanted()) { return; }
	if (musicVideoAttaching) { return; }
	if (typeof musicAudioGraph != 'function') { return; }
	musicVideoAttaching = true;
	var g = null;
	try { g = musicAudioGraph(); } catch (e) { g = null; }
	musicVideoAttaching = false;
	if (!g || !g.ctx || !g.compressor) { return; }
	musicVideoGraphDetach();
	try {
		musicVisual.overlaySource = g.ctx.createMediaElementSource(o);
		musicVisual.overlaySource.connect(g.compressor);
		musicVisual.overlayEl = o;
	} catch (e) {
		musicVisual.overlaySource = null;
		musicVisual.overlayEl = null;
		return;
	}
	// Captured: the element is a pass-through and the graph carries the level.
	try { o.muted = false; o.volume = 1; } catch (e) {}
	try { musicVolumeApply(); } catch (e) {}
	// Before the capture the overlay carried the slider level itself, and
	// Chromium leaves that level on the Pulse stream (a captured element's
	// volume=1 does not re-push it), so the graph level would multiply the
	// stream's and the sound dips a moment after the anchor. Re-ping the
	// stream health now that the graph carries the level.
	try { musicStreamHealthPing(); } catch (e) {}
}

// Guards the attach against re-entering through musicAudioGraph's own
// normalize/equalizer apply, which ask for the overlay too.
var musicVideoAttaching = false;

function musicVideoGraphDetach() {
	if (typeof musicVisual === 'undefined' || !musicVisual) { return; }
	if (musicVisual.overlaySource) { try { musicVisual.overlaySource.disconnect(); } catch (e) {} }
	musicVisual.overlaySource = null;
	musicVisual.overlayEl = null;
}

// ---- whole-track measurement ------------------------------------------------
// The house reference is about -15 dB. The loud material sits at or above it
// (LrgMeal -7.5, Lucerin Blue -13.2) and the shows sit far below (Scrubs -25.8,
// Doctor Who -35.0). A loud track is never turned down; a quiet one is raised.
// Inside the track a slow leveller lifts the quiet passages rather than following
// every line of dialogue, so the gap between dialogue and action closes without
// the pumping a per-second AGC produced.
var musicBaseline = { src: '', mean: null, max: null, gain: 1, failed: false, token: 0 };
var musicBaselineCache = {};
var musicBaselinePending = {};
var musicBaselineSettings = {
	slight:     { target: -15, factor: 0.5,  max: 8 },
	mild:       { target: -15, factor: 0.75, max: 14 },
	aggressive: { target: -15, factor: 1,    max: 18 }
};
// The in-track leveller. `window` is the top slice of the track's range that is
// compressed and `ratio` turns it into a reduction. The makeup equals the
// reduction at the peak, so the action keeps its own level and only the quieter
// dialogue comes up. A very quiet film gets a wider window (see
// musicLevellerWindow): its average is mostly room tone and dialogue, so the
// top slice has to reach further down for the makeup to make it audible.
var musicLevellerSettings = {
	slight:     { window: 6,  ratio: 2.0 },
	mild:       { window: 10, ratio: 2.5 },
	aggressive: { window: 14, ratio: 3.5 }
};
function musicBaselineConf() {
	return musicBaselineSettings[music_normalize] || musicBaselineSettings.mild;
}
function musicLevellerConf() {
	return musicLevellerSettings[music_normalize] || null;
}
function musicLevellerWindow(conf, mean) {
	var base = conf.window;
	if (mean == null) { return base; }
	// 0 at -32 dB, 1 at -38 dB: music and ordinary shows keep the base window,
	// while a film far below the house level widens up to 80% more.
	var quiet = Math.max(0, Math.min(1, (-32 - mean) / 6));
	return base + (base * 0.8) * quiet;
}
function musicLevellerMakeupDb(mean) {
	var conf = musicLevellerConf();
	if (!conf) { return 0; }
	var window = musicLevellerWindow(conf, mean);
	return window * (1 - 1 / conf.ratio);
}
// What the track's average becomes once the leveller has run: the makeup lifts
// every passage while the compressed top slice is pulled back. The track gain is
// chosen from that figure, so the in-track lift is not counted twice.
function musicLevelledMean(mean, max) {
	var conf = musicLevellerConf();
	if (!conf || mean == null) { return mean; }
	var window = musicLevellerWindow(conf, mean);
	if (max == null) { max = mean + window; }
	var crest = Math.max(0.5, max - mean);
	var above = Math.min(1, window / crest);
	var reduction = above * (window / 2) * (1 - 1 / conf.ratio);
	return Math.min(max, mean + musicLevellerMakeupDb(mean) - reduction);
}
function musicBaselineGain(mean, max) {
	var conf = musicBaselineConf();
	var reference = musicLevelledMean(mean, max);
	var db = (conf.target - reference) * conf.factor;
	// boost only: a loud track is never turned down, and a quiet one is raised.
	// A boost that drives a 0 dBFS peak into the limiter is still wanted; the
	// limiter is what keeps it from clipping.
	db = Math.max(0, Math.min(conf.max, db));
	return Math.pow(10, db / 20);
}
function musicBaselineApply(chain) {
	var g = chain || musicVisual;
	if (!g) { return; }
	var ctx = musicVisual && musicVisual.ctx;
	if (ctx && g.makeup) {
		var gain = 1;
		if (music_normalize && music_normalize != 'off' && musicBaseline.mean != null) { gain = musicBaseline.gain; }
		try { g.makeup.gain.setTargetAtTime(gain, ctx.currentTime, 1.2); }
		catch (e) { g.makeup.gain.value = gain; }
	}
	musicLevellerApply(chain);
	// a whole-track measurement feeds the ahead chain too
	if (!chain) { musicAheadApply(); }
	// A start held for this measurement may go now; and a later measurement
	// updates the route's stored gain for the next plan or seek.
	if (typeof music_video_mse != 'undefined' && music_video_mse && music_video_mse.start_wait) {
		clearTimeout(music_video_mse.start_wait);
		music_video_mse.start_wait = null;
		if (typeof musicVideoMseStartRun == 'function') { try { musicVideoMseStartRun(true); } catch (e) {} }
	}
	if (!chain && typeof musicVideoMseAudioFx == 'function') { try { musicVideoMseAudioFx(); } catch (e) {} }
}
// The slow compressor that closes the dialogue/action gap. It is transparent
// until the track has been measured, and when the setting is off.
function musicLevellerApply(chain) {
	var g = chain || musicVisual;
	var ctx = musicVisual && musicVisual.ctx;
	if (!g || !ctx || !g.compressor || !g.leveler) { return; }
	var conf = musicLevellerConf();
	var on = !!(conf && music_normalize && music_normalize != 'off' && musicBaseline.max != null);
	var now = ctx.currentTime;
	var ratio = 1, threshold = 0, knee = 0, attack = 0.003, release = 0.25, makeup = 1;
	if (on) {
		ratio = conf.ratio;
		var window = musicLevellerWindow(conf, musicBaseline.mean);
		// the top slice of this track's own range, so the threshold follows the
		// recording rather than a fixed level
		threshold = Math.max(-60, musicBaseline.max - window);
		knee = Math.min(12, window);
		// slow next to a syllable: the gain does not ride the dialogue
		attack = 0.08;
		release = 0.45;
		makeup = Math.pow(10, musicLevellerMakeupDb(musicBaseline.mean) / 20);
	}
	// Ramp the compressor in on the makeup gain's own time constant: the
	// squash landing in 50 ms while its makeup takes seconds reads as a
	// sudden volume drop a few seconds into a cold track (the measurement
	// landing is what engages this), even though the settled levels match.
	try {
		g.compressor.threshold.setTargetAtTime(threshold, now, 1.2);
		g.compressor.knee.setTargetAtTime(knee, now, 1.2);
		g.compressor.attack.setTargetAtTime(attack, now, 1.2);
		g.compressor.release.setTargetAtTime(release, now, 1.2);
		g.compressor.ratio.setTargetAtTime(ratio, now, 1.2);
		g.leveler.gain.setTargetAtTime(makeup, now, 1.2);
	}
	catch (e) {
		g.compressor.threshold.value = threshold;
		g.compressor.knee.value = knee;
		g.compressor.attack.value = attack;
		g.compressor.release.value = release;
		g.compressor.ratio.value = ratio;
		g.leveler.gain.value = makeup;
	}
}
function musicBaselineReset() {
	musicBaseline.src = '';
	musicBaseline.mean = null;
	musicBaseline.max = null;
	musicBaseline.gain = 1;
	musicBaseline.failed = false;
	musicBaseline.token++;
	musicBaselineApply();
}
// One measurement request per file. A prefetch for the next track and a
// playback that has just reached it share the same request: the second caller
// waits for the answer instead of asking again.
function musicBaselineRequest(song, onDone) {
	if (!song || !song.file) { if (onDone) { onDone(null); } return; }
	var key = song.file;
	if (musicBaselineCache[key]) { if (onDone) { onDone(musicBaselineCache[key]); } return; }
	if (musicBaselinePending[key]) { if (onDone) { musicBaselinePending[key].push(onDone); } return; }
	musicBaselinePending[key] = onDone ? [ onDone ] : [];
	var settle = function(measured) {
		var waiters = musicBaselinePending[key] || [];
		delete musicBaselinePending[key];
		for (var i = 0; i < waiters.length; i++) {
			try { waiters[i](measured); } catch (e) {}
		}
	};
	var url = '/file_open?track=' + encodeURIComponent(song.file) + '&loudness=yes';
	if (song.remote_uuid) { url += '&remote_uuid=' + encodeURIComponent(song.remote_uuid); }
	$.ajax({
		url: url,
		type: 'GET',
		dataType: 'json',
		// a peer that predates the measurement answers with the file itself; the
		// remote case is given a short rope rather than three minutes of tunnel
		timeout: song.remote_uuid ? 30000 : 180000,
		success: function(r) {
			if (r && r.ok && typeof r.mean_volume != 'undefined') {
				var mean = parseFloat(r.mean_volume);
				var max = (r.max_volume == null) ? null : parseFloat(r.max_volume);
				if (!isNaN(mean)) {
					var measured = { mean: mean, max: max };
					musicBaselineCache[key] = measured;
					settle(measured);
					return;
				}
			}
			settle(null);
		},
		error: function() { settle(null); },
		complete: function() { if (musicBaselinePending[key]) { settle(null); } }
	});
}
// Measure the track after this one while this one plays, so the next gain is
// already in hand when the queue reaches it.
function musicBaselinePrefetch() {
	if (!music_normalize || music_normalize == 'off' || !tree || !tree.songs) { return; }
	var next = tree.songs[1];
	if (!next || !next.file) { return; }
	musicBaselineRequest(next, null);
}
function musicBaselineStart() {
	if (!music_normalize || music_normalize == 'off' || !tree || !tree.sound) { return; }
	var song = (tree.songs && tree.songs[0]) ? tree.songs[0] : null;
	if (!song || !song.file) { return; }
	var key = song.file;
	if (musicBaseline.src === key) {
		if (musicBaseline.mean != null) { musicBaseline.gain = musicBaselineGain(musicBaseline.mean, musicBaseline.max); }
		musicBaselineApply();
		musicBaselinePrefetch();
		return;
	}
	musicBaseline.src = key;
	musicBaseline.mean = null;
	musicBaseline.max = null;
	musicBaseline.gain = 1;
	musicBaseline.failed = false;
	musicBaselineApply();
	var token = ++musicBaseline.token;
	musicBaselineRequest(song, function(measured) {
		if (token !== musicBaseline.token) { return; }
		if (!measured) { musicBaseline.failed = true; return; }
		musicBaseline.mean = measured.mean;
		musicBaseline.max = measured.max;
		musicBaseline.gain = musicBaselineGain(measured.mean, measured.max);
		musicBaselineApply();
		musicBaselinePrefetch();
	});
}
function musicNormalizeParams(chain) {
	var g = chain || musicVisual;
	var ctx = musicVisual && musicVisual.ctx;
	if (!ctx || !g.makeup || !g.limiter) { return; }
	var now = ctx.currentTime;
	// The compressor is the in-track leveller and musicLevellerApply() owns it.
	// Here only the peak guard is set: when the normaliser is on, a boost cannot
	// clip; when it is off the limiter is transparent too.
	var limiting = (music_normalize && music_normalize != 'off') || musicEqualizerDirty();
	try {
		g.limiter.threshold.setTargetAtTime(limiting ? -1 : 0, now, 0.02);
		g.limiter.knee.setTargetAtTime(0, now, 0.02);
		g.limiter.attack.setTargetAtTime(0.003, now, 0.02);
		g.limiter.release.setTargetAtTime(limiting ? 0.10 : 0.25, now, 0.02);
	}
	catch (e) {
		g.limiter.threshold.value = limiting ? -1 : 0;
		g.limiter.knee.value = 0;
		g.limiter.attack.value = 0.003;
		g.limiter.release.value = limiting ? 0.10 : 0.25;
	}
	g.limiter.ratio.value = limiting ? 20 : 1;
}
// The normaliser is only put in the signal path when it is asked for. Turning it
// on builds the shared graph; turning it off leaves the graph transparent so a
// playing track is not interrupted.
function musicNormalizeApply() {
	var setting = music_normalize || 'off';
	if (setting != 'off') {
		if (musicGraphWanted()) { musicAudioGraph(); }
		musicNormalizeParams();
		musicBaselineStart();
		musicBaselineApply();
	}
	else {
		musicBaselineReset();
		musicNormalizeParams();
	}
	musicAheadApply();
	// Normalization builds the graph; an engine-primary run that was left native
	// joins it here so the leveller hears the overlay.
	if (typeof musicVideoGraphAttach == 'function') { try { musicVideoGraphAttach(); } catch (e) {} }
	try { musicVideoMseAudioFx(); } catch (e) {}
}
// A page restored with normalisation on has no user gesture yet, and a browser
// only starts an AudioContext inside (or after) one. The first touch or key that
// reaches the window puts the graph in place and resumes it, so a restored track
// is not left silent by a context that could not start on its own.
$(document).on('pointerdown touchstart keydown', function() {
	if (musicGraphWanted() && musicPlaybackAlive()) { musicAudioGraph(); }
	// a stream left muted by an older build or a failed autoplay is put right
	// on the first gesture, when WebKit accepts the change
	if (musicPick('#music').length && tree && tree.sound) { musicVolumeApply(); }
});
// A phone pauses the graph when the app is put away; coming back resumes it.
$(document).on('visibilitychange', function() {
	if (!document.hidden) {
		// the launcher's channel may have moved in another window
		musicChannelRefresh();
		if (musicGraphWanted() && musicPick('#music').length) {
			if (musicPlaybackAlive()) { musicAudioGraph(); }
			musicVolumeApply();
		}
	}
	// a hidden page presents no frames, so the picture-lag callback can be lost
	if (!document.hidden) { musicPicture.queued = false; musicPictureWatch(); }
});

// A desktop shell runs for days. Chromium can interrupt the audio context
// without a visibility change; once the element is captured by the graph, that
// is silence with no sink input at all. While the track is playing, put the
// context back - no reload, no restart, and never a resume for a pause the
// person made. Coming back to the window does the same at once.
function musicContextRecover() {
	if (!tree || !tree.sound || tree.sound.paused) { musicAudioIdleTick(); return; }
	var ctx = musicVisual.ctx;
	if (!ctx || (ctx.state != 'suspended' && ctx.state != 'interrupted')) { return; }
	musicAudioResume();
}
$(window).on('focus pageshow', function() {
	if (!musicVisual || !musicVisual.ctx) { return; }
	if (musicAudioBusy()) { musicAudioResume(); }
	musicVolumeApply();
});
setInterval(musicContextRecover, 5000);

// The visualiser's tap. It shares the normaliser's graph so the drawing follows
// the sound after normalisation, and so neither can capture the element twice.
function musicVisualAnalyser() {
	// A parked context holds no new sound; reading its analyser would only wake
	// the graph again. The drawing falls back to its idle breath instead.
	if (musicVisual && musicVisual.ctx && musicVisual.ctx.state != 'running') { return null; }
	var g = musicAudioGraph();
	return g ? g.analyser : null;
}

// One moment of the sound: the band levels (0..1), where its weight sits (the
// centroid), a beat, and the smoothed versions the drawings are made from. With
// nothing to hear the levels idle along a slow breath, so a paused player is
// calm rather than dead.
function musicVisualSample(analyser, dt) {
	var st = musicVisualState();
	var bass = 0, mid = 0, treble = 0, level = 0, centroid = st.centroid;
	if (analyser) {
		var f = musicVisual.freq;
		if (!f || f.length != analyser.frequencyBinCount) {
			f = musicVisual.freq = new Uint8Array(analyser.frequencyBinCount);
		}
		analyser.getByteFrequencyData(f);
		var n = f.length;
		var bEnd = Math.max(1, Math.round(n * 0.06));
		var mEnd = Math.max(bEnd + 1, Math.round(n * 0.35));
		var tEnd = Math.max(mEnd + 1, Math.round(n * 0.85));
		var sum = 0, weighted = 0;
		for (var i = 0; i < n; i++) {
			sum += f[i];
			weighted += f[i] * i;
			if (i < bEnd) { bass += f[i]; }
			else if (i < mEnd) { mid += f[i]; }
			else if (i < tEnd) { treble += f[i]; }
		}
		bass = bass / (bEnd * 255);
		mid = mid / ((mEnd - bEnd) * 255);
		treble = treble / ((tEnd - mEnd) * 255);
		level = (bass * 1.35 + mid + treble * 0.75) / 3.1;
		centroid = sum > 0 ? (weighted / sum) / n : 0;
	}
	// the idle breath: a few percent of the scale, so nothing is ever still
	var idle = 0.05 + 0.028 * Math.sin(st.t * 0.8);
	if (level < 0.02) {
		level = idle;
		bass = idle;
		mid = idle * 0.8;
		treble = idle * 0.55;
	}
	var k = Math.min(1, dt * 7);
	st.bass += (bass - st.bass) * k;
	st.mid += (mid - st.mid) * k;
	st.treble += (treble - st.treble) * k;
	st.level += (level - st.level) * k;
	st.centroid += (centroid - st.centroid) * Math.min(1, dt * 2.5);
	// a beat is the bass standing over its own slow average
	st.avg = st.avg * 0.96 + st.bass * 0.04;
	st.beat = !!(st.bass > 0.12 && st.bass > st.avg * 1.3 && (st.t - st.lastBeat) > 0.22);
	if (st.beat) { st.lastBeat = st.t; }
	return st;
}

// The house fit: in the big picture the bitmap follows the canvas' css box, at
// most 2x for a retina screen and 1280 on the long edge - the picture is soft
// shapes, so a 4K screen should not cost 8M pixels a frame, and every frame of
// this canvas is also encoded and decoded by the feed video. The corner is a
// picture of its own shape, a small 16:9 band, so the thumbnail never inherits
// the shape of the whole player.
function musicVisualFit(canvas, big) {
	var w, h;
	if (big) {
		var cw = canvas.clientWidth || 0;
		var ch = canvas.clientHeight || 0;
		if (cw < 4 || ch < 4) { return false; }
		var scale = Math.min(window.devicePixelRatio || 1, 2);
		var long = Math.max(cw, ch);
		if (long * scale > 1280) { scale = 1280 / long; }
		w = Math.max(4, Math.round(cw * scale));
		h = Math.max(4, Math.round(ch * scale));
	}
	else {
		w = 480;
		h = 270;
	}
	if (canvas.width != w || canvas.height != h) {
		canvas.width = w;
		canvas.height = h;
		musicVisual.dots = [];
		musicVisual.peaks = [];
	}
	return true;
}

// The three pieces the drawing lives between: the player element (its miss names
// the other two), the canvas the drawing goes on, and the video it is played
// into.
function musicVisualElements() {
	var el = (typeof musicMediaEl == 'function' ? musicMediaEl() : document.getElementById('video'));
	var miss = el ? (el.getAttribute('miss') || '') : '';
	return {
		el: el,
		miss: miss,
		canvas: (miss && document.getElementById(miss + '_visualizer')) || null,
		feed: (miss && document.getElementById(miss + '_visual_media')) || null
	};
}

// In a big picture the browser's own <select> popup can be refused or painted
// behind the top layer (the Qt view does this), which leaves the visualization
// unreachable while every ordinary button still works. The same control becomes
// an inline list there, so its options are ordinary clicks; the windowed player
// keeps the compact dropdown.
function musicVisualSelectSize() {
	var parts = musicVisualElements();
	var sel = parts.miss ? document.getElementById(parts.miss + '_visualization') : null;
	if (!sel) { return; }
	var want = musicPictureBig() ? sel.options.length : 1;
	if (sel.size == want) { return; }
	sel.size = want;
	// the stylesheet's 30px is the dropdown's; a list must show its rows
	$(sel).toggleClass('media_visualization_list', want > 1);
	// the open tools panel grows or shrinks with the list; keep the chapter row
	// above it rather than under it
	if (sel.offsetParent && typeof musicChaptersPlace == 'function') { musicChaptersPlace(); }
}

// The canvas as a picture: its stream, made once per canvas (a re-render hands
// back a fresh one, and a spent stream with it), given to the muted feed video.
//
// The stream is made with a zero frame rate and pushed one frame at a time, when
// a frame has actually been drawn. Asking for 30 a second made WebKit encode and
// decode the whole player-sized canvas whether or not anything had changed: with
// the drawing paused it was still a video pipeline running flat out, which is
// where most of a core went. requestFrame() is the same picture for the cost of
// the frames the drawing really makes.
function musicVisualFeed(parts) {
	if (!parts.canvas.captureStream) { return; }
	if (musicVisual.feedCanvas !== parts.canvas || !musicVisual.stream) {
		// a re-render hands back a fresh canvas: the stream that fed the old one
		// has nothing left to capture, so it is closed rather than left running
		try {
			if (musicVisual.stream) {
				musicVisual.stream.getTracks().forEach(function(t) { t.stop(); });
			}
		}
		catch (e0) {}
		musicVisual.feedCanvas = parts.canvas;
		try { musicVisual.stream = parts.canvas.captureStream(0); }
		catch (e) { musicVisual.stream = null; }
		var track = musicVisual.stream ? musicVisual.stream.getVideoTracks()[0] : null;
		if (!track || typeof track.requestFrame != 'function') {
			// an engine without on-demand frames keeps the old behaviour rather than
			// losing the picture
			try { musicVisual.stream = parts.canvas.captureStream(30); } catch (e2) { musicVisual.stream = null; }
			track = musicVisual.stream ? musicVisual.stream.getVideoTracks()[0] : null;
		}
		musicVisual.track = track || null;
	}
	if (!musicVisual.stream) { return; }
	if (parts.feed.srcObject !== musicVisual.stream) {
		parts.feed.srcObject = musicVisual.stream;
		parts.feed.muted = true;
	}
	if (parts.feed.paused) {
		var p = parts.feed.play();
		if (p && p.catch) { p.catch(function () {}); }
	}
}

// Hand the frame that was just drawn to the feed. A track without requestFrame
// is already sending its own, so there is nothing to do.
function musicVisualPush() {
	var track = musicVisual.track;
	if (!track || typeof track.requestFrame != 'function') { return; }
	try { track.requestFrame(); } catch (e) {}
}

// The picture's dress and place, taken from the player's own two: the corner
// thumbnail while the library is up, the whole player in the theatre - or
// whenever the player itself fills the screen. The canvas wears the same style,
// so its bitmap matches what is on screen.
function musicVisualPlace(parts, big) {
	var style = parts.el.getAttribute(big ? 'big_style' : 'thumb_style') || '';
	var shown = style + 'display:block;';
	if (parts.feed.getAttribute('style') != shown) { parts.feed.setAttribute('style', shown); }
	if (parts.canvas.getAttribute('style') != style) { parts.canvas.setAttribute('style', style); }
}

function musicVisualStop() {
	if (musicVisual.raf) { cancelAnimationFrame(musicVisual.raf); musicVisual.raf = 0; }
	if (musicVisual.waitTimer) { clearTimeout(musicVisual.waitTimer); musicVisual.waitTimer = 0; }
	var feed = musicVisualElements().feed;
	if (feed && feed.style.display != 'none') { feed.style.display = 'none'; }
	musicVisual.canvas = null;
	musicVisual.painted = null;
	musicVisual.last = 0;
	musicVisual.lastDraw = 0;
}

// Parked: the drawing is not running and nothing is scheduled. The last frame
// stays on the canvas, and the feed keeps showing it, so a paused player shows
// the picture it stopped on rather than an empty box.
function musicVisualPark() {
	if (musicVisual.raf) { cancelAnimationFrame(musicVisual.raf); musicVisual.raf = 0; }
	if (musicVisual.waitTimer) { clearTimeout(musicVisual.waitTimer); musicVisual.waitTimer = 0; }
	musicVisual.last = 0;
}

// Look again shortly, without spinning: a video track may become audio, a
// collapsed window may be given a box, a hidden page may come back.
function musicVisualWait(ms) {
	musicVisualPark();
	musicVisual.waitTimer = setTimeout(function() {
		musicVisual.waitTimer = 0;
		musicVisualApply();
	}, ms || 500);
}

// Is the player making sound? Its own element answers, so a track that is
// buffering or ended counts as still.
function musicVisualPlaying(parts) {
	try { return !!(parts.el && !parts.el.paused && !parts.el.ended); } catch (e) { return false; }
}

// Is there a place on screen for the drawing? The drawing surface is the canvas;
// it is always transparent (the feed video shows its stream), so opacity says
// nothing. What matters is whether it has a layout box at all: a display:none
// subtree, a collapsed window or a zero-size player reports no box, and an
// element scrolled or parked off the viewport is equally unseeable. The desktop
// shell keeps document.hidden false while the window is merely behind another,
// so the element's own geometry is the only honest signal.
function musicVisualShown(parts) {
	parts = parts || musicVisualElements();
	if (!parts.el || !parts.canvas || !parts.feed) { return false; }
	if (musicVisual.mode == 'none') { return false; }
	if (typeof document != 'undefined' && document.hidden) { return false; }
	var canvas = parts.canvas;
	var box = null;
	try { box = canvas.getBoundingClientRect ? canvas.getBoundingClientRect() : null; } catch (e) { box = null; }
	if (!box || !(box.width > 0) || !(box.height > 0)) { return false; }
	// display:none on an ancestor leaves a zero rect; visibility:hidden inherits and
	// does not, so ask the computed style as well. opacity:0 is the canvas' own
	// dress and must not count as hidden.
	try {
		var cs = (typeof window != 'undefined' && window.getComputedStyle) ? window.getComputedStyle(canvas) : null;
		if (cs && (cs.display == 'none' || cs.visibility == 'hidden')) { return false; }
	}
	catch (e0) {}
	var vw = window.innerWidth || 0, vh = window.innerHeight || 0;
	if (vw && vh && (box.right <= 0 || box.bottom <= 0 || box.left >= vw || box.top >= vh)) { return false; }
	return true;
}

function musicVisualUnobserve() {
	if (musicVisual.io) { try { musicVisual.io.disconnect(); } catch (e) {} }
	musicVisual.io = null;
	musicVisual.ioCanvas = null;
}

// The window may be collapsed, minimized or brought back without a resize or a
// visibilitychange; an observer on the drawing surface notices the box leaving
// and returning and parks or resumes the loop. One observer per canvas: a
// re-render hands back a fresh one.
function musicVisualObserve(parts) {
	if (typeof IntersectionObserver != 'function') { return; }
	if (musicVisual.io && musicVisual.ioCanvas === parts.canvas) { return; }
	musicVisualUnobserve();
	musicVisual.ioCanvas = parts.canvas;
	try {
		musicVisual.io = new IntersectionObserver(function(entries) {
			var on = false;
			for (var i = 0; i < entries.length; i++) { if (entries[i].isIntersecting) { on = true; } }
			if (on) { musicVisual.lastDraw = 0; musicVisualApply(); }
			else { musicVisualPark(); }
		}, { threshold: 0 });
		musicVisual.io.observe(parts.canvas);
	}
	catch (e) { musicVisual.io = null; musicVisual.ioCanvas = null; }
}

// Put the chosen drawing on the player: there is nothing to open and nothing to
// place here - the loop's first frame feeds the video and dresses it.
function musicVisualApply() {
	var parts = musicVisualElements();
	if (!parts.el || !parts.canvas || !parts.feed || musicVisual.mode == 'none') { musicVisualUnobserve(); musicVisualStop(); return; }
	musicVisualObserve(parts);
	// not on screen: park rather than ask for frames no one can see. The
	// observer above, visibilitychange and focus bring the loop back.
	if (!musicVisualShown(parts)) { musicVisualPark(); return; }
	if (document.hidden) { musicVisualPark(); return; }
	if (!musicVisual.raf && !musicVisual.waitTimer) { musicVisual.raf = requestAnimationFrame(musicVisualFrame); }
}

function musicVisualChoose(mode) {
	musicVisual.mode = mode || 'none';
	musicVisual.painted = null;
	musicVisualApply();
}

$(document).on('change', '.media_visualization', function() {
	musicVisualChoose(this.value);
	// the choice is part of the player cache, so it comes back with the track
	if (typeof tree != 'undefined' && tree && tree.songs && tree.songs.length) {
		tree.lastCache = 0;
		playerCacheSaver();
	}
});

function musicVisualFrame(ts) {
	musicVisual.raf = 0;
	var parts = musicVisualElements();
	if (!parts.el || !parts.canvas || !parts.feed || musicVisual.mode == 'none') {
		musicVisualStop();
		return;
	}
	// a hidden page has no one to draw for; coming back resumes the loop
	if (document.hidden) { musicVisualPark(); return; }
	// a player that is display:none, collapsed or off the viewport is no
	// different: the drawing is parked until it has a box again
	if (!musicVisualShown(parts)) { musicVisualPark(); return; }
	if (parts.el.getAttribute('type') != 'audio') {
		// a video track brings its own picture: the drawing is put away and the
		// loop looks again shortly, so it comes straight back on its own
		musicVisualStop();
		musicVisualWait(1000);
		return;
	}
	// a re-render hands back a fresh dropdown at its default; the drawing is the
	// truth, so the control is put back in step
	var select = document.getElementById(parts.miss + '_visualization');
	if (select && select.value != musicVisual.mode) { select.value = musicVisual.mode; }
	var big = musicPictureBig();
	musicVisualSelectSize();
	musicVisualFeed(parts);
	musicVisualPlace(parts, big);
	if (!musicVisualFit(parts.canvas, big)) {
		// the player has no box to paint into (mid-resize, collapsed window). The
		// loop used to keep asking for frames it could not draw, a hundred times
		// what the drawing itself costs; look again shortly instead
		musicVisualWait(400);
		return;
	}
	// A frame budget: thirty a second while sound is playing, eight while it is
	// still (the idle breath does not need sixty, and the fast one used to run
	// with the player paused, drawing a full canvas for nothing).
	var playing = musicVisualPlaying(parts);
	var budget = playing ? 1000 / 30 : 1000 / 8;
	if (musicVisual.lastDraw && (ts - musicVisual.lastDraw) < budget - 2) {
		musicVisual.raf = requestAnimationFrame(musicVisualFrame);
		return;
	}
	musicVisual.lastDraw = ts;
	musicVisual.canvas = parts.canvas;
	var g = parts.canvas.getContext('2d');
	if (!g) { musicVisualStop(); return; }
	if (musicVisual.painted != musicVisual.mode) {
		musicVisual.painted = musicVisual.mode;
		musicVisual.dots = [];
		musicVisual.peaks = [];
		musicVisual.art = null;
		g.clearRect(0, 0, parts.canvas.width, parts.canvas.height);
	}
	var now = ts / 1000;
	var dt = now - (musicVisual.last || now);
	musicVisual.last = now;
	if (dt <= 0) { dt = 0.001; }
	if (dt > 0.1) { dt = 0.1; }
	var st = musicVisualState();
	st.t += dt;
	musicVisualSample(musicVisualAnalyser(), dt);
	st.hue = (st.hue + dt * (14 + st.level * 160)) % 360;
	var draw = musicVisualDraw[musicVisual.mode];
	if (draw) { draw(g, parts.canvas.width, parts.canvas.height, st, dt); }
	musicVisualPush();
	musicVisual.raf = requestAnimationFrame(musicVisualFrame);
}

// The loop is brought back when there is something to draw again: a page that
// was hidden, a player that started or stopped, a window that was restored.
// musicVisualApply is cheap to call and does nothing when the loop is running.
$(document).on('play pause playing waiting ended seeked', 'video, audio', function() {
	if (!musicVisual.mode || musicVisual.mode == 'none') { return; }
	musicVisual.lastDraw = 0;
	musicVisualApply();
});

$(document).on('visibilitychange', function() {
	if (!musicVisual.mode || musicVisual.mode == 'none') { return; }
	musicVisual.lastDraw = 0;
	musicVisualApply();
});

// A window brought forward again is the same "there is someone to draw for" as
// a page that comes back; the observer catches a collapsed box, this catches a
// shell that re-focuses without a resize.
$(window).on('focus pageshow', function() {
	if (!musicVisual.mode || musicVisual.mode == 'none') { return; }
	musicVisual.lastDraw = 0;
	musicVisualApply();
});

$(window).on('resize', function() {
	if (!musicVisual.mode || musicVisual.mode == 'none') { return; }
	musicVisualApply();
});

var musicVisualDraw = {

	// The spectrum: one bar per band, the hue walking with the pitch and a cap
	// that falls back so a hit is read twice.
	equalizer: function(g, w, h, st, dt) {
		var f = musicVisual.freq;
		var bars = Math.max(16, Math.min(110, Math.round(w / 16)));
		var gap = Math.max(1, Math.round(w * 0.003));
		var bw = (w - gap * (bars + 1)) / bars;
		g.fillStyle = '#000';
		g.fillRect(0, 0, w, h);
		if (musicVisual.peaks.length != bars) { musicVisual.peaks = new Array(bars).fill(0); }
		var have = f && f.length > 8;
		var step = have ? (f.length * 0.72) / bars : 0;
		var fall = h * dt;
		for (var i = 0; i < bars; i++) {
			var v = 0;
			if (have) {
				var a = Math.floor(i * step);
				var b = Math.max(a + 1, Math.floor((i + 1) * step));
				for (var k = a; k < b && k < f.length; k++) { if (f[k] > v) { v = f[k]; } }
			}
			v = v / 255;
			// the quiet bands keep a small life of their own
			var mag = Math.pow(Math.max(v, 0.015 + 0.012 * Math.sin(st.t * 1.4 + i * 0.6)), 1.2);
			var bh = Math.max(2, mag * (h - 6) * 0.96);
			var x = gap + i * (bw + gap);
			var hue = (st.hue + (i / bars) * 312) % 360;
			g.fillStyle = 'hsl(' + Math.round(hue) + ',92%,' + (40 + Math.round(mag * 26)) + '%)';
			g.fillRect(x, h - bh, bw, bh);
			musicVisual.peaks[i] = Math.max(musicVisual.peaks[i] - fall * (0.35 + v), bh);
			g.fillStyle = 'hsl(' + Math.round(hue) + ',96%,78%)';
			g.fillRect(x, h - musicVisual.peaks[i] - 3, bw, 3);
		}
	},

	// The dancers: a band of dots carried by the music, each its own colour,
	// with a low-alpha black in place of a clear so they carry tails. Now and
	// then one grows a face and legs - the music is lively; so are they.
	dots: function(g, w, h, st, dt) {
		var size = Math.min(w, h);
		if (musicVisual.dots.length == 0 || musicVisual.dotW != w || musicVisual.dotH != h) {
			musicVisual.dotW = w;
			musicVisual.dotH = h;
			musicVisual.dots = [];
			var count = Math.max(16, Math.min(64, Math.round(w * h / 46000)));
			for (var n = 0; n < count; n++) {
				musicVisual.dots.push({
					x: Math.random() * w,
					y: Math.random() * h,
					a: Math.random() * Math.PI * 2,
					wander: (Math.random() - 0.5) * 2.2,
					v: 0.05 + Math.random() * 0.13,
					r: size * (0.008 + Math.random() * 0.012),
					hue: Math.random() * 360,
					pulse: 0,
					face: false,
					life: 0
				});
			}
		}
		g.fillStyle = 'rgba(0,0,0,0.3)';
		g.fillRect(0, 0, w, h);
		var faces = 0;
		for (var c = 0; c < musicVisual.dots.length; c++) { if (musicVisual.dots[c].face) { faces++; } }
		for (var i = 0; i < musicVisual.dots.length; i++) {
			var d = musicVisual.dots[i];
			d.a += d.wander * dt * (0.5 + st.mid * 2.5);
			var sp = d.v * size * (0.35 + st.level * 2.6) * (1 + st.bass * 1.2);
			d.x += Math.cos(d.a) * sp * dt;
			d.y += Math.sin(d.a) * sp * dt;
			if (d.x < -d.r * 2) { d.x = w + d.r * 2; }
			if (d.x > w + d.r * 2) { d.x = -d.r * 2; }
			if (d.y < -d.r * 2) { d.y = h + d.r * 2; }
			if (d.y > h + d.r * 2) { d.y = -d.r * 2; }
			if (st.beat && d.pulse <= 0 && Math.random() < 0.35) {
				d.pulse = 0.9;
				d.a += (Math.random() - 0.5) * 0.6;
				if (!d.face && faces < 3 && Math.random() < 0.22) {
					d.face = true;
					d.life = 6 + Math.random() * 8;
					faces++;
				}
			}
			if (d.pulse > 0) { d.pulse = Math.max(0, d.pulse - dt * 1.4); }
			if (d.face) {
				d.life -= dt;
				if (d.life <= 0) { d.face = false; }
			}
			var r = d.r * (1 + st.bass * 1.9 + d.pulse * 0.8);
			var hue = (st.hue + d.hue) % 360;
			g.fillStyle = 'hsla(' + Math.round(hue) + ',95%,60%,0.16)';
			g.beginPath();
			g.arc(d.x, d.y, r * 2.6, 0, 6.2832);
			g.fill();
			g.fillStyle = 'hsla(' + Math.round(hue) + ',92%,62%,0.95)';
			g.beginPath();
			g.arc(d.x, d.y, r, 0, 6.2832);
			g.fill();
			if (d.face) { musicVisualDotFace(g, d, r, st); }
		}
	},

	// The tie-dye: soft rings and spiral arms over a slow fade, so the colour
	// builds like ink in water. The bass drives the swirl, the treble the
	// wobble, and the beat makes the whole thing breathe.
	psychedelic: function(g, w, h, st, dt) {
		// the fade is what makes it move: every frame leaves a ghost of itself
		g.globalCompositeOperation = 'source-over';
		g.fillStyle = 'rgba(0,0,0,0.06)';
		g.fillRect(0, 0, w, h);
		g.globalCompositeOperation = 'lighter';
		var cx = w / 2 + Math.sin(st.t * 0.17) * w * 0.13;
		var cy = h / 2 + Math.cos(st.t * 0.12) * h * 0.12;
		var size = Math.max(w, h);
		var spin = st.t * (0.2 + st.level * 1.5);
		var wobble = 0.08 + st.treble * 0.55;
		var arms = 6;
		g.lineCap = 'round';
		for (var arm = 0; arm < arms; arm++) {
			var base = spin + (arm / arms) * Math.PI * 2;
			var first = true;
			g.beginPath();
			for (var a = 0; a <= Math.PI * 3.2; a += 0.16) {
				var f = a / (Math.PI * 3.2);
				var rad = (0.06 + f * 0.54) * size;
				var wave = Math.sin(a * 2.3 + st.t * (0.8 + st.bass * 2.4) + arm) * wobble * rad * 0.35;
				var th = base + a + Math.sin(a * 1.7 + st.t * 0.4) * 0.3;
				var x = cx + Math.cos(th) * (rad + wave);
				var y = cy + Math.sin(th) * (rad + wave) * 0.94;
				if (first) { g.moveTo(x, y); first = false; }
				else { g.lineTo(x, y); }
			}
			var hue = (st.hue + arm * (360 / arms)) % 360;
			g.strokeStyle = 'hsla(' + Math.round(hue) + ',95%,55%,0.3)';
			g.lineWidth = size * (0.035 + st.bass * 0.045);
			g.stroke();
		}
		// rings on the beat, so the whole thing breathes
		var rings = 3;
		for (var r2 = 0; r2 < rings; r2++) {
			var rr = ((st.t * (0.06 + st.level * 0.25) + r2 / rings) % 1) * size * 0.7;
			g.strokeStyle = 'hsla(' + Math.round((st.hue + r2 * 70) % 360) + ',90%,60%,0.22)';
			g.lineWidth = size * 0.012 * (1 + st.bass * 2);
			g.beginPath();
			g.arc(cx, cy, rr, 0, 6.2832);
			g.stroke();
		}
		g.globalCompositeOperation = 'source-over';
	},

	// Modern Art: a stroke for the moment - the colour is where the sound sits
	// (weight low is warm, weight high is cool), the width is the bass, the
	// length the level - and every stroke is answered across the middle, so the
	// picture keeps a composition. The fade is a whisper, so the painting grows
	// rather than flickers.
	modern_art: function(g, w, h, st, dt) {
		var size = Math.max(w, h);
		g.globalCompositeOperation = 'source-over';
		g.fillStyle = 'rgba(0,0,0,0.012)';
		g.fillRect(0, 0, w, h);
		if (!musicVisual.art) {
			musicVisual.art = { x: Math.random() * w, y: Math.random() * h, a: Math.random() * Math.PI * 2, wait: 0 };
		}
		var art = musicVisual.art;
		art.wait -= dt;
		if (art.wait > 0) { return; }
		// a stroke every half second in quiet, ten a second at full tilt
		art.wait = (0.45 - Math.min(0.4, st.level * 0.5)) * (0.5 + Math.random());
		var hue = (st.centroid * 780 + st.hue * 0.2) % 360;
		var lum = 34 + Math.round(Math.min(1, st.level) * 38);
		var width = Math.max(2, size * (0.004 + st.bass * 0.04));
		var len = size * (0.02 + st.level * 0.14);
		art.a += (Math.random() - 0.5) * (0.4 + st.treble * 3);
		var nx = art.x + Math.cos(art.a) * len;
		var ny = art.y + Math.sin(art.a) * len;
		// the brush bends mid-stroke, the way a wrist does
		var mx = (art.x + nx) / 2 + (Math.random() - 0.5) * width * 2.5;
		var my = (art.y + ny) / 2 + (Math.random() - 0.5) * width * 2.5;
		g.strokeStyle = 'hsla(' + Math.round(hue) + ',85%,' + lum + '%,0.8)';
		g.lineWidth = width;
		g.lineCap = 'round';
		g.beginPath();
		g.moveTo(art.x, art.y);
		g.quadraticCurveTo(mx, my, nx, ny);
		g.stroke();
		g.beginPath();
		g.moveTo(w - art.x, art.y);
		g.quadraticCurveTo(w - mx, my, w - nx, ny);
		g.stroke();
		if (st.beat && Math.random() < 0.4) {
			// a bold gesture, the way a wrist makes one
			var bw = size * (0.02 + st.mid * 0.18);
			var bh = size * (0.015 + st.bass * 0.16);
			var bx = Math.random() * (w - bw);
			var by = Math.random() * (h - bh);
			g.fillStyle = 'hsla(' + Math.round((hue + 170) % 360) + ',80%,58%,0.16)';
			g.fillRect(bx, by, bw, bh);
			g.fillRect(w - bx - bw, by, bw, bh);
		}
		art.x = nx;
		art.y = ny;
		// the wrist does not leave the page
		if (art.x < 0 || art.x > w) { art.a = Math.PI - art.a; art.x = Math.max(0, Math.min(w, art.x)); }
		if (art.y < 0 || art.y > h) { art.a = -art.a; art.y = Math.max(0, Math.min(h, art.y)); }
	}
};

// A dot with a face: eyes that look where it is going, a smile that opens with
// the bass, and legs swinging as it goes.
function musicVisualDotFace(g, d, r, st) {
	var dx = Math.cos(d.a);
	var dy = Math.sin(d.a);
	var ex = -dy * r * 0.42;
	var ey = dx * r * 0.42;
	var er = Math.max(1.4, r * 0.24);
	var look = Math.min(1, 0.4 + st.level * 1.6) * r * 0.16;
	g.fillStyle = 'rgba(20,10,30,0.92)';
	g.beginPath(); g.arc(d.x + ex, d.y + ey, er, 0, 6.2832); g.fill();
	g.beginPath(); g.arc(d.x - ex, d.y - ey, er, 0, 6.2832); g.fill();
	g.fillStyle = '#fff';
	g.beginPath(); g.arc(d.x + ex + dx * look, d.y + ey + dy * look, er * 0.42, 0, 6.2832); g.fill();
	g.beginPath(); g.arc(d.x - ex + dx * look, d.y - ey + dy * look, er * 0.42, 0, 6.2832); g.fill();
	var mouth = r * (0.35 + st.bass * 0.45);
	g.strokeStyle = 'rgba(20,10,30,0.92)';
	g.lineWidth = Math.max(1.2, r * 0.14);
	g.beginPath();
	g.arc(d.x + dx * r * 0.15, d.y + dy * r * 0.15, mouth, Math.PI * 0.15, Math.PI * 0.85);
	g.stroke();
	var swing = Math.sin(st.t * 7 + d.hue) * r * 0.5;
	var lx = -dy * r * 0.5;
	var ly = dx * r * 0.5;
	g.beginPath();
	g.moveTo(d.x + lx, d.y + ly);
	g.lineTo(d.x + lx + swing, d.y + ly + r * 0.9);
	g.moveTo(d.x - lx, d.y - ly);
	g.lineTo(d.x - lx - swing, d.y - ly + r * 0.9);
	g.stroke();
	g.lineWidth = 1;
}

// ---- a season's montage -----------------------------------------------------
// A folder of videos draws one tile per row from a single cached sheet. The
// server gives a ready row its URL and tile coordinates; a row whose sheet is
// still being built arrives pending, and this asks the folder's JSON until the
// background job has finished, then paints the tile in place. No IndexedDB and
// no per-row /file_open: one image per folder, one small poll while it is made.
(function () {
	if (window.jawnosMusicMontage) { return; }
	var DELAY = 3000;
	var MAX_TRIES = 400;
	var polls = {};

	function paint(folder, data) {
		if (!data || !data.ready || !data.url || !data.files) { return; }
		var tiles = document.querySelectorAll('[data-montage-folder]');
		for (var i = 0; i < tiles.length; i++) {
			var tile = tiles[i];
			if (tile.getAttribute('data-montage-folder') !== folder) { continue; }
			var pos = data.files[tile.getAttribute('data-montage-file')];
			if (!pos) { continue; }
			tile.style.setProperty('--montage-url', 'url("' + data.url + '")');
			tile.style.setProperty('--montage-x', pos.x);
			tile.style.setProperty('--montage-y', pos.y);
			tile.style.setProperty('--montage-cols', data.cols);
			tile.style.setProperty('--montage-rows', data.rows);
			tile.removeAttribute('data-montage-pending');
			tile.classList.remove('music_montage_tile_pending');
		}
	}

	function again(folder) {
		var state = polls[folder];
		if (!state) { return; }
		state.tries++;
		if (state.tries >= MAX_TRIES) { delete polls[folder]; return; }
		state.timer = setTimeout(function () { ask(folder); }, DELAY);
	}

	function ask(folder) {
		if (!polls[folder]) { return; }
		// A hidden window does not need the poll while the build finishes; look
		// again on the next tick instead of spending a request now.
		if (document.hidden) { again(folder); return; }
		$.ajax({
			url: '/manager/music/montage',
			type: 'GET',
			dataType: 'json',
			data: { folder: folder },
			cache: false,
			timeout: 30000,
			success: function (data) {
				if (data && data.error) { delete polls[folder]; return; }
				if (!data || !data.ready) { again(folder); return; }
				paint(folder, data);
				delete polls[folder];
				scan();
			},
			error: function () { again(folder); }
		});
	}

	function start(folder) {
		if (polls[folder]) { return; }
		polls[folder] = { tries: 0, timer: 0 };
		ask(folder);
	}

	function scan() {
		var pending = document.querySelectorAll('[data-montage-pending]');
		var seen = {};
		for (var i = 0; i < pending.length; i++) {
			var folder = pending[i].getAttribute('data-montage-folder');
			if (!folder || seen[folder]) { continue; }
			seen[folder] = 1;
			start(folder);
		}
	}

	var scanTimer = 0;
	function queueScan() {
		if (scanTimer) { return; }
		scanTimer = setTimeout(function () { scanTimer = 0; scan(); }, 120);
	}

	window.jawnosMusicMontage = { scan: scan };

	$(document).ready(function () {
		scan();
		if (window.MutationObserver) {
			new MutationObserver(queueScan).observe(document.body, { childList: true, subtree: true });
		}
	});
})();

// The pristine per-player state a later Music window starts from. Captured once,
// after every player object is defined; the first window keeps the live globals.
musicPlayerDefaults = {
	zero: (typeof musicZero != 'undefined') ? $.extend(true, {}, musicZero) : null,
	ahead: (typeof musicAhead != 'undefined') ? $.extend(true, {}, musicAhead) : null,
	gapless: (typeof musicGapless != 'undefined') ? $.extend(true, {}, musicGapless) : null,
	bufferCross: (typeof musicBufferCross != 'undefined') ? $.extend(true, {}, musicBufferCross) : null,
	picture: (typeof musicPicture != 'undefined') ? $.extend(true, {}, musicPicture) : null,
	subtitle: (typeof musicSubtitle != 'undefined') ? $.extend(true, {}, musicSubtitle) : null
};

// Every close path ends here (the shell's own close button runs its handler too).
// A slot whose .wind has left the document is a closed player: stop its element,
// clocks and source nodes, and leave every other Music window alone.
function musicWindowTeardown() {
	var ids = [];
	for (var k in musicWindows) {
		if (Object.prototype.hasOwnProperty.call(musicWindows, k)) { ids.push(k); }
	}
	for (var i = 0; i < ids.length; i++) {
		var slot = musicWindows[ids[i]];
		var wind = slot && slot.wind;
		if (!wind || !document.documentElement.contains(wind)) { musicWindowStopPlayer(ids[i]); }
	}
	var $left = $('.wind[app="music"]').last();
	if ($left.length) { musicWindowBind($left.attr('id')); }
	musicKeepalive(musicWindowAnyPlaying());
	if (!$('.wind[app="music"]').length) {
		try { musicAudioClose(); } catch (e) {}
	}
}
if (window.jawnosAppTeardown) { window.jawnosAppTeardown['music'] = musicWindowTeardown; }











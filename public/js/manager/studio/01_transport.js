// A part loaded alone by a focused harness has no studio.js window helpers.
// Fall back to the document so one window still works; in the bundle studio.js
// defines the window-scoped versions before any part runs.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

$(document).on('click', '#studio_latency_measure', function () { studioLatencyMeter(); });

function studioDetachInput(ch) {
	var c = studioAudio.channels[ch];
	if (!c) { return; }
	if (c.source) { try { c.source.disconnect(); } catch (e) {} c.source = null; }
	if (c.inputSource) { try { c.inputSource.disconnect(); } catch (e) {} c.inputSource = null; }
	if (c.inputSplitter) { try { c.inputSplitter.disconnect(); } catch (e) {} c.inputSplitter = null; }
	if (c.live) { c.live.gain.value = 0; }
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
	// Music is the player's own element; restore its mute if this channel
	// silenced it while capturing the stream.
	var media = mixer[ch] && mixer[ch].media;
	if (media && media.music_muted) {
		var player = document.getElementById('video');
		if (player) { player.muted = (media.music_muted === 'yes'); }
		media.music_muted = null;
	}
	// The drums' own recorder tap follows the selected channel; tell it that this
	// channel no longer takes them. The kit's and synth's direct feeds return
	// when no channel uses them.
	if (typeof studioDrumsRouteSelection === 'function') { studioDrumsRouteSelection(); }
	if (typeof studioDrumsPatchDirect === 'function') { studioDrumsPatchDirect(); }
	if (typeof studioSynthPatchDirect === 'function') { studioSynthPatchDirect(); }
}

// Route a take's media element through the channel's playback bus. A media
// element can only be captured once, so the node is cached on the take.
function studioTakeNode(ch, take) {
	var ctx = studioContext();
	var c = studioChannelEngine(ch);
	if (!ctx || !c || !take || !take.track) { return null; }
	if (!take.node) {
		try {
			take.node = ctx.createMediaElementSource(take.track);
			take.playGain = ctx.createGain();
			take.node.connect(take.playGain).connect(c.playBus);
		} catch (e) {
			console.log('studio: could not route take', e);
			return null;
		}
	}
	return take.node;
}

function studioPickMime(hasVideo) {
	if (!window.MediaRecorder) { return ''; }
	var options = hasVideo
		? ['video/webm;codecs=vp9,opus', 'video/webm;codecs=vp8,opus', 'video/webm']
		: ['audio/webm;codecs=opus', 'audio/webm'];
	for (var i = 0; i < options.length; i++) {
		if (MediaRecorder.isTypeSupported(options[i])) { return options[i]; }
	}
	return '';
}

// ---- transport helpers -----------------------------------------------------

// Crossfade length in seconds (configurable; 50ms declick by default).
function studioCrossfade() {
	var raw = mixer['time']['crossfade'];
	var v = (raw !== undefined && raw !== null && String(raw).length > 0) ? numeral(raw).value() : NaN;
	if (v === null || v === undefined || isNaN(v)) { v = 0.05; }
	return Math.max(0, v);
}

function studioChannelTakes(ch, includeRecording) {
	var media = mixer[ch] && mixer[ch].media;
	return ((media && media.out) || [])
		.filter(function (t) { return t && (includeRecording || t.status != 'recording'); })
		.slice()
		.sort(function (a, b) { return a.startTime - b.startTime; });
}

// Waveform peaks per source URL, shared by both halves of a split.
var studioWaveformCache = {};
var studioWaveformLoading = {};

// A clip's waveform is two channel views: the lane paints L in its upper half
// and R in its lower half. A mono buffer feeds both, so a mono take still reads
// as a stereo track rather than a single mirrored line. The overview is fine
// enough to stay honest at a normal zoom; the canvas reads the buffer directly
// for the deepest zoom, where even this would be coarser than a pixel.
function studioWaveformPeaks(audio, buckets) {
	buckets = buckets || 9600;
	var left = audio.getChannelData(0);
	var right = (audio.numberOfChannels > 1) ? audio.getChannelData(1) : left;
	var peaksL = new Float32Array(buckets);
	var peaksR = new Float32Array(buckets);
	var step = Math.max(1, Math.floor(left.length / buckets));
	for (var b = 0; b < buckets; b++) {
		var ml = 0, mr = 0;
		for (var i = b * step; i < (b + 1) * step && i < left.length; i++) {
			var l = Math.abs(left[i]);
			if (l > ml) { ml = l; }
			var r = Math.abs(right[i]);
			if (r > mr) { mr = r; }
		}
		peaksL[b] = ml;
		peaksR[b] = mr;
	}
	return { L: peaksL, R: peaksR };
}

function studioApplyWaveform(take, peaks) {
	if (!take || !peaks) { return; }
	take.waveformL = peaks.L;
	take.waveformR = peaks.R;
	take.livePeaks = false;
	// `waveform` stays the left view: a drum loop and older code still write
	// and read that one name, and the lane falls back to it when a clip has no
	// two-channel pair.
	take.waveform = peaks.L;
}

// The pair the lane draws, accepting a legacy single-array waveform too.
function studioTakeWaveform(take) {
	if (!take) { return null; }
	if (take.waveformL && take.waveformL.length) {
		return { L: take.waveformL, R: (take.waveformR && take.waveformR.length) ? take.waveformR : take.waveformL };
	}
	if (take.waveform && take.waveform.length) {
		return { L: take.waveform, R: take.waveform };
	}
	return null;
}

// Read the channel's two record-path analysers once per transport tick and
// append a peak to the take being recorded. A mono input reaches only the left
// analyser, so the right is mirrored; the decoded take replaces these peaks
// when the recorder stops.
function studioCaptureLivePeaks(ch, take) {
	if (!take || take.status != 'recording') { return; }
	var co = (studioAudio && studioAudio.channels) ? studioAudio.channels[ch] : null;
	if (!co || !co.recAnalyserL || !co.recAnalyserR) { return; }
	var pos = (mixer['time'] && mixer['time']['position']) || 0;
	var last = (take.liveAt === undefined) ? take.startTime : take.liveAt;
	if (!(pos > last)) { return; }
	co.recAnalyserL.getFloatTimeDomainData(co.recDataL);
	co.recAnalyserR.getFloatTimeDomainData(co.recDataR);
	var peak = function (data) {
		var m = 0;
		for (var i = 0; i < data.length; i++) {
			var v = Math.abs(data[i]);
			if (v > m) { m = v; }
		}
		return m;
	};
	var left = peak(co.recDataL);
	var right = peak(co.recDataR);
	if (!(left > 0) && right > 0) { left = right; }
	else if (right < left * 0.01) { right = left; }
	take.liveAt = pos;
	if (!take.waveformL) { take.waveformL = []; take.waveformR = []; }
	take.livePeaks = true;
	take.waveformL.push(left);
	take.waveformR.push(right);
	take.waveform = take.waveformL;
}

function studioEnsureWaveform(ch, take) {
	if (!take) { return; }
	// A legacy mono array is a drawable view, and live peaks stay until the
	// decoded take can replace them.
	if (!take.livePeaks) {
		if (take.waveformL && take.waveformL.length) { return; }
		if (take.waveform && take.waveform.length) { return; }
	}
	if (take.src && studioWaveformCache[take.src] === 'failed') { return; }
	if (take.src && studioWaveformCache[take.src]) { studioApplyWaveform(take, studioWaveformCache[take.src]); return; }
	// The playback scheduler has already decoded this take: reuse that buffer
	// instead of fetching and decoding the same bytes a second time. A printed
	// take has no URL, so its buffer is the only source it will ever have.
	if (take.buffer) {
		var fromBuffer = studioWaveformPeaks(take.buffer);
		studioApplyWaveform(take, fromBuffer);
		if (take.src) { studioWaveformCache[take.src] = fromBuffer; }
		return;
	}
	if (!take.src) { return; }
	if (studioWaveformLoading[take.src]) { return; }
	var ctx = studioContext();
	if (!ctx) { return; }
	studioWaveformLoading[take.src] = true;
	fetch(take.src).then(function (r) { return r.arrayBuffer(); }).then(function (buf) {
		return ctx.decodeAudioData(buf);
	}).then(function (audio) {
		var peaks = studioWaveformPeaks(audio);
		studioWaveformCache[take.src] = peaks;
		delete studioWaveformLoading[take.src];
		studioApplyWaveform(take, peaks);
		studioDrawChannel(ch);
	}).catch(function (e) {
		studioWaveformCache[take.src] = 'failed';
		delete studioWaveformLoading[take.src];
	});
}

// Only browsers that expose loop points can repeat a trimmed span; without
// them el.loop would repeat the whole media file rather than the take.
function studioSetTakeLoop(el, start, end) {
	if (!('loopStart' in el) || !('loopEnd' in el)) { return; }
	if (end > start) {
		if (el.loopStart != start) { try { el.loopStart = start; } catch (e) {} }
		if (el.loopEnd != end) { try { el.loopEnd = end; } catch (e) {} }
		if (!el.loop) { el.loop = true; }
	}
	else if (el.loop) { el.loop = false; }
}

// Elements start rolling a little after play() is called, so a take can sit a
// fixed distance behind the transport. Small errors are trimmed back with a
// tiny playback-rate bend (no click, no gap); only a clearly adrift take is
// hard-seeked, and not again until the previous seek has had time to land.
function studioSyncTakeClock(take, el, target, period) {
	var delta = el.currentTime - target;
	if (period > 0) {
		// compare on the loop cycle, so a wrap never reads as an error
		delta = ((delta % period) + period) % period;
		if (delta > period / 2) { delta -= period; }
	}
	var mag = Math.abs(delta);
	var now = Date.now();
	if (mag > 0.25 || (mag > 0.08 && (!take.seekedAt || (now - take.seekedAt) > 400))) {
		take.seekedAt = now;
		el.playbackRate = 1;
		try { el.currentTime = target; } catch (e) {}
		return;
	}
	if (mag > 0.02) {
		el.playbackRate = Math.max(0.95, Math.min(1.05, 1 - (delta * 0.5)));
	}
	else if (el.playbackRate != 1) {
		el.playbackRate = 1;
	}
}

// ---- audio-clock transport + lookahead scheduler ---------------------------
//
// The transport runs on the AudioContext's own clock. Takes are decoded to
// AudioBuffers once and scheduled ahead with AudioBufferSourceNodes, so the
// metronome click and every take are placed on the very same sample clock.
// Playing takes through an HTMLMediaElement instead leaves them sitting a fixed
// buffer behind the click (the element's own pipeline latency, chased by a 25 ms
// timer), which is exactly what made the backing track sound late.
//
// The transport is a chain of pieces. Each piece maps a span of transport time
// [pos0, pos1) onto a span of AudioContext time beginning at ctx0 and names the
// position the next piece starts at (nextPos). A loop is simply a piece whose
// nextPos is its own start, so AudioContext time stays continuous across a wrap
// while the transport position jumps.

function studioSegmentFrom(pos, ctx0) {
	var end = mixer['time']['duration'] || 0;
	var mode = mixer['time']['loop'] || 'off';
	// while recording the transport never wraps; it runs on to the punch-out
	if (mixer['time']['status'] == 'record') {
		return { pos0: pos, pos1: Infinity, ctx0: ctx0, nextPos: null };
	}
	if (mode == 'ongoing') {
		var region = studioLoopRegion();
		if (region && region.end > region.start && pos < region.end) {
			return { pos0: pos, pos1: region.end, ctx0: ctx0, nextPos: region.start };
		}
		if (end > pos) {
			return { pos0: pos, pos1: end, ctx0: ctx0, nextPos: 0 };
		}
	}
	else if (mode == 'on' && end > pos) {
		return { pos0: pos, pos1: end, ctx0: ctx0, nextPos: null };
	}
	return { pos0: pos, pos1: Infinity, ctx0: ctx0, nextPos: null };
}

function studioSegmentNext(seg) {
	if (!seg || seg.nextPos === null || seg.pos1 === Infinity) { return null; }
	return studioSegmentFrom(seg.nextPos, seg.ctx0 + (seg.pos1 - seg.pos0));
}

function studioSegmentCopy(seg) {
	return seg ? { pos0: seg.pos0, pos1: seg.pos1, ctx0: seg.ctx0, nextPos: seg.nextPos } : null;
}

// Transport position -> AudioContext time within one piece.
function studioTimeAt(pos, p0, ctx0) {
	return ctx0 + (pos - p0);
}

function studioFlushSources() {
	var list = studioAudio.sources || [];
	list.forEach(function (entry) {
		try { entry.src.stop(0); } catch (e) {}
		try { entry.src.disconnect(); } catch (e) {}
		if (entry.gain) { try { entry.gain.disconnect(); } catch (e) {} }
	});
	studioAudio.sources = [];
}

// A retime must not cut the takes. Clicks are tagged where every scheduled
// source is parked, so this drops only them while studioFlushSources keeps its
// whole-list meaning for stop, seek and a take edit.
function studioFlushClicks() {
	var list = studioAudio.sources || [];
	var keep = [];
	list.forEach(function (entry) {
		if (!entry || entry.kind !== 'click') { keep.push(entry); return; }
		try { entry.src.stop(0); } catch (e) {}
		try { entry.src.disconnect(); } catch (e) {}
		if (entry.gain) { try { entry.gain.disconnect(); } catch (e) {} }
	});
	studioAudio.sources = keep;
}

// A seek is allowed only while the transport is stopped or playing. While a
// take records, moving the playhead would re-anchor the clock under the
// recording, so every seek entry point asks this first.
function studioCanSeek() {
	var status = mixer && mixer['time'] ? mixer['time']['status'] : 'stop';
	return status == 'stop' || status == 'play';
}

// A take was added, moved, trimmed or removed while the transport runs: drop
// what was queued for the rest of this pass and re-anchor scheduling at the
// playhead, so the edit is heard on the next tick instead of at the next wrap.
// While the engine owns the transport the browser schedules no take audio, so
// the edit is heard by sending the engine a replacement plan instead; the
// browser clock and its segment are left alone.
function studioTakesChanged() {
	if (mixer['time']['status'] != 'play' && mixer['time']['status'] != 'record') { return; }
	if (mixer['time']['engine_transport']) { studioEngineClipsChanged(); return; }
	var ctx = studioAudio.ctx;
	var seg = studioAudio.playSeg;
	if (!ctx || !seg) { return; }
	var pos = seg.pos0 + (ctx.currentTime - seg.ctx0);
	studioFlushSources();
	seg = studioSegmentFrom(pos, ctx.currentTime);
	studioAudio.playSeg = seg;
	studioAudio.schedSeg = studioSegmentCopy(seg);
	studioAudio.clickSeg = studioSegmentCopy(seg);
	studioAudio.clickKey = studioClickKey();
	studioScheduleTick();
}

// ---- engine plan updates ----------------------------------------------------
//
// The engine renders every take while it owns the transport, so an edit cannot
// be heard by re-anchoring the browser: it schedules nothing under the engine.
// Instead the whole plan is rebuilt and posted after a short debounce, which
// collapses a drag or a fader move into one update. A staging failure keeps the
// engine on the plan it already has; it never falls back to the browser mid-song.

function studioEngineClipsCancel() {
	if (studioEngineClipsTimer) { clearTimeout(studioEngineClipsTimer); studioEngineClipsTimer = 0; }
	if (typeof studioEngineMasterTimer !== 'undefined' && studioEngineMasterTimer) {
		clearTimeout(studioEngineMasterTimer);
		studioEngineMasterTimer = 0;
	}
	// Invalidate any staging that is already in flight, so an answer for the old
	// transport can never post a plan to a new one.
	studioEngineClipsSeq++;
	studioEngineClipsPending = false;
}

// True while the engine owns the takes. A channel fader, pan or Out insert
// change is part of the clip plan then, so the control handlers ask this before
// touching the plan; with the browser playing, they keep their old behaviour.
function studioEnginePlanTouched() {
	return !!(mixer['time'] && mixer['time']['engine_transport']
		&& typeof studioTakesChanged === 'function');
}

function studioEngineClipsChanged() {
	if (!mixer['time'] || !mixer['time']['engine_transport']) { return; }
	// The first plan is still staging, and its own `start` will carry the plan.
	// Remember the edit and send it after the start answers instead of racing it.
	if (studioEngineTransportStarting) { studioEngineClipsPending = true; return; }
	if (studioEngineClipsTimer) { clearTimeout(studioEngineClipsTimer); }
	var seq = ++studioEngineClipsSeq;
	studioEngineClipsTimer = setTimeout(function () {
		studioEngineClipsTimer = 0;
		studioEngineClipsPost(seq);
	}, 120);
}

function studioEngineClipsPost(seq) {
	if (!mixer['time'] || !mixer['time']['engine_transport']) { return; }
	if (studioEngineTransportStarting) { studioEngineClipsPending = true; return; }
	var plan = studioEngineClipPlan();
	if (plan.blocked > 0) {
		// A take the engine cannot render makes the whole plan unsafe. Keep the
		// engine on the plan it has rather than play a partial mix.
		console.log('studio: engine clip update blocked by a take it cannot render, keeping the current plan');
		return;
	}
	studioEngineClipStageAll(plan).then(function (clips) {
		if (seq != studioEngineClipsSeq) { return; }
		if (!mixer['time'] || !mixer['time']['engine_transport']) { return; }
		var fields = { clips_json: JSON.stringify(clips) };
		fields.sends_json = JSON.stringify(studioEngineSends());
		var master = studioEngineMasterList();
		fields.master_json = JSON.stringify(master);
		// A chart edit is part of the same plan, so the engine hears it without
		// a stop or a re-upload of the takes.
		var drums = studioEngineDrumPlan();
		if (drums) { fields.drums_json = JSON.stringify(drums); }
		// Note clips are notes, not staged audio files: they ride their own plan
		// beside the audio clips, so an edit reaches the engine's voices too.
		fields.synth_clips_json = JSON.stringify(studioEngineSynthClipPlan());
		var values = studioEngineMasterValues();
		if (values.length) { fields.master_values_json = JSON.stringify(values); }
		studioEngineTransportPost('update', fields, function (data) {
			if (!data || data.ok !== true) {
				// A refusal leaves the engine on its previous plan; the transport
				// keeps playing rather than dropping to the browser mid-song.
				console.log('studio: engine clip update refused, keeping the current plan', (data && data.error) || '');
			}
		});
		// The Synth app's voices play outside the take plan, so its channel strip
		// rides its own command beside every plan update.
		studioEngineSynthRoutingPost();
	}).catch(function (error) {
		console.log('studio: engine clip staging failed, keeping the current plan', error);
	});
}

// Park a scheduled source so it can be flushed on a stop, seek or wrap. A
// click is tagged so a settings change can retime the metronome without
// touching the take sources.
function studioTrackSource(src, gain, kind) {
	var entry = { src: src, gain: gain, kind: kind || 'take' };
	src.onended = function () {
		var list = studioAudio.sources;
		var at = list.indexOf(entry);
		if (at != -1) { list.splice(at, 1); }
		try { src.disconnect(); } catch (e) {}
		if (gain) { try { gain.disconnect(); } catch (e) {} }
	};
	studioAudio.sources.push(entry);
}

// ---- engine transport -------------------------------------------------------
//
// When the house engine is live, it owns the transport clock and the
// metronome: one absolute bar phase for the browser playhead and the browser
// takes. The page still schedules take audio on its own AudioContext, but it
// re-anchors that segment from the engine's position, so both read one clock
// and one click. An engine take owns the output for itself, so the transport
// waits for it; a dead or refusing engine falls back to the browser clock and
// click, and no second click is ever scheduled.

var studioEngineTransportTimer = 0;
var studioEngineTransportDrift = 0.05;
// The engine's transport sampled by the status poll and projected on the
// browser's audio clock between polls. `pos` is the engine's song position at
// `ctx` (the render time, corrected for the socket round trip), `rate` is the
// measured ratio of the two clocks and stays 1.0 when both streams share one
// device, and `latency` is the browser's output latency minus the engine's, so
// a browser voice is placed where it is heard beside the engine's own click.
var studioEngineClock = { pos: 0, ctx: 0, rate: 1, latency: 0, valid: false, loop_start: 0, loop_end: 0 };
// True while the takes are being staged for a first start. A second Play while
// that upload runs must not start a second staging or a second transport.
var studioEngineTransportStarting = false;
// The fields of the start whose answer is pending. A busy answer means the
// start never ran, so the same fields are posted again before the transport is
// given up to the browser.
var studioEngineTransportBusyFields = null;
var studioEngineTransportBusyTries = 0;
// The pending replacement-plan post. A drag or a fader move produces several
// edits; the timer collapses them into one update. `seq` makes an in-flight
// staging answer stale when a newer edit has already been queued.
var studioEngineClipsTimer = 0;
var studioEngineClipsSeq = 0;
var studioEngineClipsPending = false;

function studioEngineTransportReady() {
	if (typeof studioEngineAvailable === 'undefined' || !studioEngineAvailable) { return false; }
	// A browser take records its own capture, so the transport is normally left to
	// the browser while `status` is record. A Record count-in on the engine is the
	// exception: `engine_record_count_in` names a pre-roll the engine itself must
	// click, because the browser can only click on the wrong speaker. The take
	// still records only the capture stream, and it is told not to bring a click
	// of its own (see studioEngineStartNow).
	if (mixer['time'] && mixer['time']['status'] == 'record'
		&& !mixer['time']['engine_count_in'] && !mixer['time']['engine_record_count_in']) { return false; }
	return true;
}

// The engine always runs its click-only output; the gain is zero while the
// metronome is off, so the transport still has a clock but no sound.
function studioEngineTransportFields(pos, gain_override) {
	var bpm = studioKnobNumber(mixer['time']['bpm'], 120) || 120;
	var beats = studioKnobNumber(String(mixer['time']['sig'] || '4/4').split('/')[0], 4) || 4;
	var volume = studioKnobNumber(studioDom('.knob_control[channel="metronome"][control="volume"]').val(), 50);
	if (!isFinite(volume)) { volume = 50; }
	// A count-in forces the transport's click audible even with the metronome
	// off; every other caller uses the metronome's own gain.
	var gain = (typeof gain_override === 'number' && isFinite(gain_override))
		? gain_override
		: ((mixer['time']['metronome'] == 'yes') ? (volume / 100) : 0);
	var loop = studioEngineTransportLoop();
	return {
		position: Math.max(0, pos || 0),
		bpm: bpm,
		beats_per_bar: beats,
		gain: Math.max(0, Math.min(1, gain)),
		loop_start: loop.start,
		loop_end: loop.end
	};
}

// A committed loop follows the same region the browser segment uses. The
// engine wraps its position at loop_end and re-reads the absolute bar grid
// from loop_start. `record` never wraps, and `loop on` plays the song once.
function studioEngineTransportLoop() {
	if (mixer['time']['status'] == 'record' || mixer['time']['loop'] != 'ongoing') {
		return { start: 0, end: 0 };
	}
	var region = studioLoopRegion();
	if (region && region.end > region.start) { return { start: region.start, end: region.end }; }
	var duration = mixer['time']['duration'] || 0;
	if (duration > 0) { return { start: 0, end: duration }; }
	return { start: 0, end: 0 };
}

// The whole transport song a `start` would send, in the engine's own field
// shapes (decoded clips, sends, drums, synth_clips, master and
// master_values, not the *_json strings the transport route posts). The
// fields come from the same builders studioEngineTransportStart assembles
// -- studioEngineTransportFields plus the clip, drum, synth-clip, send and
// master plans -- so an offline bounce prints the monitored mix, not a
// second serializer. Every clip file is staged first, exactly as a start
// stages them. A blocked plan (a take the engine cannot render) throws, so
// a caller can fall back whole rather than print a partial mix.
async function studioEngineTransportSongFields(pos, gain_override) {
	var plan = studioEngineClipPlan();
	if (plan.blocked > 0) { throw new Error('the audio engine cannot render every take'); }
	var fields = studioEngineTransportFields(pos, gain_override);
	fields.clips = await studioEngineClipStageAll(plan);
	fields.sends = studioEngineSends();
	var drums = studioEngineDrumPlan();
	if (drums) { fields.drums = drums; }
	fields.synth_clips = studioEngineSynthClipPlan();
	var master = studioEngineMasterList();
	if (master.length) { fields.master = master; }
	var values = studioEngineMasterValues();
	if (values.length) { fields.master_values = values; }
	return fields;
}

// Build the engine's clip plan from the armed takes. Each clip carries the
// same timeline start, in-point, length and crossfade the browser scheduler
// would use, plus the channel fader and pan folded into its strip, and the
// channel's enabled Out pedals so the engine hears the same playback chain the
// browser would. A take the engine cannot take (a video, or one with no length)
// is counted as `blocked`: the caller then keeps the whole mix in the browser
// rather than losing it.
function studioEngineClipPlan() {
	// Resolve every tempo-synced insert against the song's BPM before the plan is
	// built. The engine is sent the resolved time or rate, never the division
	// string, and this is the one place a take starts from the current tempo.
	if (typeof studioTempoSyncAll === 'function') { studioTempoSyncAll(); }
	var clips = [];
	var blocked = 0;
	var anySolo = studioAnySolo();
	$.each(mixer, function (ch, m) {
		if (!/^[0-9]+$/.test(ch) || !m.media || !m.media.out) { return; }
		var armed = m.armed && (m.armed.state == 'rec' || m.armed.state == 'play' || m.armed.state == 'loop');
		if (!armed) { return; }
		var ordered = studioChannelTakes(ch);
		var silent = m.mute || (anySolo && !m.solo);
		var gain = studioFaderGain(studioDom('.channel_volume[channel="' + ch + '"]').val()) * (silent ? 0 : 1);
		var pan = (studioKnobNumber(studioDom('.knob_control[channel="' + ch + '"][control="pan"]').val(), 50) - 50) / 50;
		// Takes play through the channel's Out chain, so the engine arms the
		// pedals the browser would hear on playback. Every insert travels with
		// its state, so a bypass is a live parameter rather than a new plan; the
		// Stereo Widener and the Loop are the page's own and stay behind.
		var strip = studioAudio.channels[ch];
		var inserts = studioEngineChainInserts(strip && strip.outInserts, true);
		ordered.forEach(function (take, i) {
			if (!take || take.status == 'recording') { return; }
			// A note clip is a note plan, not an audio file: the engine renders it
			// with its own voices from studioEngineSynthClipPlan.
			if (take.note_clip) { return; }
			if (take.encoding && take.encoding.indexOf('video') !== -1) { blocked++; return; }
			var dom = take.duration || (take.buffer && take.buffer.duration) || 0;
			if (!(dom > 0)) { blocked++; return; }
			var prev = ordered[i - 1];
			var next = ordered[i + 1];
			var xf = studioCrossfade();
			var fIn = 0, fOut = 0;
			if (prev) {
				var fi = Math.min(xf, prev.duration || 0, dom) / 2;
				if (fi > 0 && prev.src !== take.src && Math.abs(take.startTime - (prev.startTime + (prev.duration || 0))) <= fi * 2) { fIn = fi; }
			}
			if (next && !take.loop) {
				var fo = Math.min(xf, dom, next.duration || 0) / 2;
				if (fo > 0 && next.src !== take.src && Math.abs(next.startTime - (take.startTime + dom)) <= fo * 2) { fOut = fo; }
			}
			clips.push({
				take: take,
				channel: Number(ch),
				start: take.startTime,
				offset: take.offset || 0,
				duration: dom,
				gain: gain,
				pan: pan,
				loop: !!take.loop,
				// Arrangement regions (job 00000579): finite passes + mute spans
				// in seconds from the clip start; null keeps legacy looping.
				repeat_passes: take.repeat_passes ? Number(take.repeat_passes) : null,
				mute_windows: Array.isArray(take.mute_windows) ? take.mute_windows : null,
				fade_in: fIn,
				fade_out: fOut,
				inserts: take.printed ? [] : inserts
			});
		});
	});
	return { clips: clips, blocked: blocked };
}

// The engine's native app voices (drums, synth) are instruments rather than
// takes, but their channel strip is the same one the clip plan folds into every
// take: fader, pan and the enabled Out pedals, with mute and solo gating the
// gain. A channel with no media or output has no strip to send, and a channel
// patched to another app is left to that app. An empty list means the app is
// unpatched, so the engine plays it at unity, centre and dry. `audition` is the
// live kit's route while no transport plays: a pad the person pressed is heard
// even when its channel's Monitor is off, because the kit is only sounding a hit
// and never a pattern in the background.
function studioEngineAppRouting(app, audition) {
	var routing = [];
	var anySolo = studioAnySolo();
	// The kit is an instrument that sounds only through the channel being
	// monitored; routing it at unity without that was the phantom kit the
	// browser used to play. The synth keeps its live-while-patched rule.
	var drums_monitors = (app === 'drums' && typeof studioMonitoredChannels === 'function')
		? studioMonitoredChannels() : [];
	$.each(mixer, function (ch, m) {
		if (!/^[0-9]+$/.test(ch) || !m.media || !m.media.out) { return; }
		var plug = studioChannelInput(ch);
		if (!plug || plug.app !== app) { return; }
		var silent = m.mute || (anySolo && !m.solo);
		var gain = studioFaderGain(studioDom('.channel_volume[channel="' + ch + '"]').val()) * (silent ? 0 : 1);
		if (app === 'drums' && !audition && drums_monitors.indexOf(String(ch)) < 0) { gain = 0; }
		var pan = (studioKnobNumber(studioDom('.knob_control[channel="' + ch + '"][control="pan"]').val(), 50) - 50) / 50;
		// Every insert travels with its state; the Stereo Widener and the Loop
		// are browser-only, so they are left out rather than refusing the app's
		// voices.
		var strip = studioAudio.channels[ch];
		var inserts = studioEngineChainInserts(strip && strip.outInserts, true);
		routing.push({ channel: Number(ch), gain: gain, pan: pan, inserts: inserts });
	});
	return routing;
}

// The channel send graph in the engine's wire shape. A send is one directed
// edge, already refused for a self-loop or a cycle when it is picked, so the
// engine can apply it without re-checking. A jack that names a device, an app
// or another copy of its own channel is not a send and is left out.
function studioEngineSends() {
	var sends = [];
	$.each(mixer, function (ch, m) {
		if (!/^[0-9]+$/.test(ch)) { return; }
		var target = studioChannelOutputTarget(ch);
		if (!target || !/^[0-9]+$/.test(target)) { return; }
		if (Number(target) === Number(ch)) { return; }
		sends.push({ from: Number(ch), to: Number(target) });
	});
	return sends;
}

// A take's audio as an AudioBuffer, decoded once and kept. The engine needs a
// file, and this is the one decode the browser already knows how to do.
function studioEngineClipBuffer(take) {
	if (take.buffer) { return Promise.resolve(take.buffer); }
	var ctx = studioAudio.ctx || studioContext();
	if (!ctx) { return Promise.reject(new Error('no audio context')); }
	return studioTakeArrayBuffer(take).then(function (ab) {
		return new Promise(function (resolve, reject) { ctx.decodeAudioData(ab, resolve, reject); });
	}).then(function (audio) {
		take.buffer = audio;
		if (!(take.duration > 0)) { take.duration = audio.duration || 0; }
		return audio;
	});
}

// Stage one take as a WAV the engine can read, once. The absolute path is kept
// on the take, so a later play sends the same file rather than uploading it
// again. A failed stage is remembered so the caller can fall back cleanly.
function studioEngineClipStage(take) {
	if (take.engine_file) { return Promise.resolve(take.engine_file); }
	if (take.engine_staging) { return take.engine_staging; }
	if (!take.engine_key) {
		// A saved take keeps one file across reloads; an unsaved one gets a
		// fresh name so a re-recording never reuses stale audio.
		take.engine_key = take.uuid ? String(take.uuid) : ('clip_' + Date.now() + '_' + Math.floor(Math.random() * 1e9).toString(36));
	}
	var key = take.engine_key;
	take.engine_staging = studioEngineClipBuffer(take).then(function (buffer) {
		var wav = studioBufferToWav(buffer);
		var data = new FormData();
		data.append('key', key);
		data.append('clip', wav, key + '.wav');
		return new Promise(function (resolve, reject) {
			$.ajax({
				url: '/manager/studio/clip',
				type: 'POST',
				data: data,
				processData: false,
				contentType: false,
				dataType: 'json',
				success: function (answer) {
					if (answer && answer.ok === true && answer.file) {
						take.engine_file = answer.file;
						resolve(answer.file);
					}
					else { reject(new Error((answer && answer.error) || 'the take was refused')); }
				},
				error: function (xhr) {
					var answer = xhr && xhr.responseJSON;
					reject(new Error((answer && answer.error) || 'the take could not be staged'));
				}
			});
		});
	}).catch(function (error) {
		delete take.engine_staging;
		take.engine_failed = true;
		throw error;
	}).then(function (file) {
		delete take.engine_staging;
		return file;
	});
	return take.engine_staging;
}

// Stage every clip's file. A failure rejects the whole set: the caller then
// keeps the browser's audio rather than playing a partial mix.
function studioEngineClipStageAll(plan) {
	var jobs = plan.clips.map(function (clip) {
		return studioEngineClipStage(clip.take).then(function (file) {
			clip.file = file;
			return clip;
		});
	});
	return Promise.all(jobs).then(function (staged) {
		return staged.map(function (clip) {
			return {
				file: clip.file,
				channel: clip.channel,
				start: clip.start,
				offset: clip.offset,
				duration: clip.duration,
				gain: clip.gain,
				pan: clip.pan,
				loop: clip.loop,
				fade_in: clip.fade_in,
				fade_out: clip.fade_out,
				inserts: clip.inserts
			};
		});
	});
}

// The note clips the engine renders with its own voices, in the contract's wire
// shape. Every armed channel's note clips carry their own patch, and the channel
// strip folds in the fader, pan and enabled Out pedals exactly as the app
// routing does. studioEngineClipPlan skips these takes: they are notes, not
// audio files for the engine to stage.
function studioEngineSynthClipPlan() {
	var clips = [];
	var anySolo = studioAnySolo();
	$.each(mixer, function (ch, m) {
		if (!/^[0-9]+$/.test(ch) || !m.media || !m.media.out) { return; }
		var armed = m.armed && (m.armed.state == 'rec' || m.armed.state == 'play' || m.armed.state == 'loop');
		if (!armed) { return; }
		var silent = m.mute || (anySolo && !m.solo);
		var gain = studioFaderGain(studioDom('.channel_volume[channel="' + ch + '"]').val()) * (silent ? 0 : 1);
		var pan = (studioKnobNumber(studioDom('.knob_control[channel="' + ch + '"][control="pan"]').val(), 50) - 50) / 50;
		// Every insert travels with its state; the Stereo Widener and the Loop
		// are browser-only, so they are left out rather than refusing the note
		// clips.
		var strip = studioAudio.channels[ch];
		var inserts = studioEngineChainInserts(strip && strip.outInserts, true);
		m.media.out.forEach(function (take) {
			if (!take || !take.note_clip) { return; }
			var beats = studioNoteClipBeats(take);
			if (!(beats > 0) || !Array.isArray(take.notes) || !take.notes.length) { return; }
			clips.push({
				patch: take.patch || {},
				notes: take.notes,
				start: Math.max(0, take.startTime || 0),
				beats: beats,
				loop: take.loop ? 1 : 0,
				// Arrangement regions (job 00000579): finite passes + mute spans
				// in beats from the clip start; null keeps legacy looping.
				repeat_passes: take.repeat_passes ? Number(take.repeat_passes) : null,
				mute_windows: Array.isArray(take.mute_windows) ? take.mute_windows : null,
				channel: Number(ch),
				gain: gain,
				pan: pan,
				inserts: inserts
			});
		});
	});
	return { clips: clips };
}

function studioEngineDrumPlan() {
	if (typeof studioDrums === 'undefined' || !studioDrums || !studioDrums.loaded) { return null; }
	// The panel can hand the kit to the browser. A silent one-step chart turns
	// the engine's chart off, so switching mid-song never leaves two kits
	// playing; the length change also restarts the engine's cursor, so switching
	// back begins on a downbeat.
	if (typeof studioDrumsEngineChosen === 'function' && !studioDrumsEngineChosen()) {
		return { kit: studioDrums.kit, length: 1, loop: 0, steps: {}, routing: studioEngineAppRouting('drums') };
	}
	var routing = studioEngineAppRouting('drums');
	// An empty routing means "unpatched" to the engine, which plays the app at
	// unity, centre and dry. With no channel carrying the kit there is nothing
	// to hear, so hand it a silent chart instead of a phantom kit.
	if (!routing.length) {
		return { kit: studioDrums.kit, length: 1, loop: 0, steps: {}, routing: routing };
	}
	var length = studioDrums.lengthSteps || 16;
	var steps = {};
	studioDrumsVoices().forEach(function (v) {
		if (studioDrums.muted[v.name]) { return; }
		steps[v.name] = (studioDrums.steps[v.name] || []).slice(0, length);
	});
	var plan = {
		kit: studioDrums.kit,
		length: length,
		loop: studioDrums.loop ? 1 : 0,
		steps: steps,
		routing: routing
	};
	// A named player is the expression layer. Machine leaves both fields off,
	// so the engine plays the grid exactly as written; a chart without them is
	// also how every song made before players existed sounds.
	if (studioDrums.player) {
		plan.player = studioDrums.player;
		plan.style = studioDrumsStyleName(studioDrums.style);
	}
	return plan;
}

// The Synth app's voices are rendered by the engine directly, so their channel
// strip rides its own command rather than the take plan. A browser-chosen synth
// keeps its audio in the page, so there is nothing to route. The choice is read
// the same way the Synth app stores it. A refusal is never fatal: the engine
// keeps the strip it has, and the warning is logged once per failing streak
// (`warned` lives on this function, not a new global) until a post succeeds.
function studioEngineSynthRoutingPost() {
	if (!mixer['time'] || !mixer['time']['engine_transport']) { return; }
	var sound = null;
	try { sound = localStorage.getItem('jawnos_synth_sound'); } catch (e) { sound = null; }
	if (sound === 'browser') { return; }
	$.ajax({
		url: '/manager/studio/synth',
		type: 'POST',
		data: { action: 'routing', routing_json: JSON.stringify(studioEngineAppRouting('synth')) },
		dataType: 'json',
		success: function (answer) {
			if (answer && answer.ok === true) { studioEngineSynthRoutingPost.warned = false; return; }
			if (studioEngineSynthRoutingPost.warned) { return; }
			studioEngineSynthRoutingPost.warned = true;
			console.log('studio: engine synth routing refused, keeping the current strip', (answer && answer.error) || '');
		},
		error: function (xhr) {
			if (studioEngineSynthRoutingPost.warned) { return; }
			studioEngineSynthRoutingPost.warned = true;
			var answer = xhr && xhr.responseJSON;
			console.log('studio: engine synth routing refused, keeping the current strip', (answer && answer.error) || '');
		}
	});
}

function studioEngineTransportPost(action, fields, done) {
	var data = $.extend({ action: action }, fields || {});
	var sent = (window.performance && window.performance.now) ? window.performance.now() : Date.now();
	var elapsed = function () {
		return ((window.performance && window.performance.now) ? window.performance.now() : Date.now()) - sent;
	};
	$.ajax({
		url: '/manager/studio/transport',
		type: 'POST',
		data: data,
		dataType: 'json',
		success: function (answer) {
			if (done) { done(studioEngineAnswer(answer), elapsed()); }
		},
		error: function (xhr) {
			var answer = xhr && xhr.responseJSON;
			if (done) { done({ ok: false, error: (answer && answer.error) ? answer.error : studioAudioLabel('the audio engine did not answer') }, elapsed()); }
		}
	});
}

// A standalone Listen owns the output the engine transport needs. Starting
// playback stops it and re-arms it once the transport answers: a Listen may
// ride a running transport, so the person keeps hearing the monitored input
// through the interface the song now plays through. The page's Monitor state
// stays up throughout; only the engine's owner of the output changes. A monitor
// on another backend (the app's USB path) is not the house engine's, so it is
// left alone.
var studioEngineTransportListenOwed = false;

// The device inputs a standalone Listen is carrying, in the shape
// studioListenStart wants. A Configure Listen with no track Monitor falls back
// to the input it names.
function studioEngineTransportListenTarget() {
	var actives = (typeof studioMonitoredChannels === 'function') ? studioMonitoredChannels() : [];
	var channels = [];
	var first_device = null;
	$.each(actives, function (i, ch) {
		var one_input = (typeof studioChannelInput === 'function') ? studioChannelInput(ch) : null;
		var one_device = !!(one_input && typeof studioInputIsDevice === 'function' && studioInputIsDevice(one_input));
		var one_listen = (one_device && typeof studioInputListenChannel === 'function')
			? Number(studioInputListenChannel(one_input)) : 0;
		if (one_device && one_listen <= 1) {
			if (first_device === null) { first_device = String(ch); }
			if (channels.indexOf(one_listen) < 0) { channels.push(one_listen); }
		}
	});
	if (channels.length) { return { channels: channels, first_device: first_device, monitor: true }; }
	if (typeof studioListenChannel !== 'undefined' && studioListenChannel !== null) {
		return { channels: [Number(studioListenChannel)], first_device: null, monitor: false };
	}
	return { channels: [], first_device: null, monitor: false };
}

// Stop the standalone Listen before the engine opens its output. The flags stay
// up: the person still has Monitor on, and studioEngineTransportListenRestart
// brings the same Listen back when the start has answered.
function studioEngineTransportListenRelease(done) {
	var backend = (typeof studioMonitorBackend === 'function') ? studioMonitorBackend() : 'engine';
	if (backend !== 'engine' || typeof studioListenActive === 'undefined' || !studioListenActive) {
		done();
		return;
	}
	studioEngineTransportListenOwed = true;
	// The Listen poll would read the engine's idle status during the handover and
	// clear the Monitor; studioListenStart restarts it with the re-armed Listen.
	if (typeof studioListenPollStop === 'function') { studioListenPollStop(); }
	$.ajax({
		url: '/manager/studio/take',
		type: 'POST',
		data: { action: 'listen_stop' },
		dataType: 'json',
		// The handover's own answer is the useful one; a failed stop still tries
		// the transport, and the route stops a stale Listen on its side too.
		success: function () { done(); },
		error: function () { done(); }
	});
}

// Re-arm the Listen the start took over, now that the transport owns the output
// (or after a refusal, back on its own output). A Monitor turned off during the
// handover stays off.
function studioEngineTransportListenRestart() {
	if (!studioEngineTransportListenOwed) { return; }
	studioEngineTransportListenOwed = false;
	if (typeof studioListenActive === 'undefined' || !studioListenActive
		|| typeof studioListenStart !== 'function') { return; }
	var target = studioEngineTransportListenTarget();
	if (!target.channels.length) { return; }
	if (typeof studioInputReleaseForMonitor === 'function') { studioInputReleaseForMonitor(); }
	var wanted = (target.channels.length > 1) ? target.channels : target.channels[0];
	studioListenStart(false, target.channels[0], target.first_device, target.monitor, wanted);
}

// Record one engine sample and estimate the clock ratio from the last one. A
// loop wrap is measured on the loop cycle, so it is never read as a rate jump.
function studioEngineClockSet(pos, ctxSample, loopStart, loopEnd, latency) {
	var clock = studioEngineClock;
	var dt = ctxSample - clock.ctx;
	if (clock.valid && dt > 0.05 && dt < 2.0) {
		var dp = pos - clock.pos;
		var period = (loopEnd > loopStart) ? (loopEnd - loopStart) : 0;
		if (period > 0) {
			dp = ((dp % period) + period) % period;
			if (dp > period / 2) { dp -= period; }
		}
		var rate = dp / dt;
		// A seek or a stalled poll can produce a nonsense ratio; ignore it and
		// let the next sample settle the clock.
		if (isFinite(rate) && rate > 0.95 && rate < 1.05) {
			clock.rate += (rate - clock.rate) * 0.25;
		}
	}
	clock.pos = pos;
	clock.ctx = ctxSample;
	clock.latency = latency || 0;
	clock.loop_start = loopStart || 0;
	clock.loop_end = loopEnd || 0;
	clock.valid = true;
}

// The engine's song position on the browser's audio clock, advanced between
// polls and corrected by the two outputs' latency difference. Null when no
// engine sample is valid; the caller then falls back to the polled playhead.
function studioEngineClockNow() {
	var ctx = studioAudio.ctx;
	var clock = studioEngineClock;
	if (!ctx || !clock.valid) { return null; }
	var pos = clock.pos + (ctx.currentTime - clock.ctx) * clock.rate + clock.latency;
	if (clock.loop_end > clock.loop_start) {
		var length = clock.loop_end - clock.loop_start;
		pos = clock.loop_start + ((pos - clock.loop_start) % length);
		if (pos < clock.loop_start) { pos += length; }
	}
	return Math.max(0, pos);
}

// Start the engine clock at a position, or seek the one already running.
// Suppressing the browser click starts before the request answers; a refusal
// clears the flag and re-anchors the browser click immediately. `follow` runs
// once the start is on its way: a take that must record beside the transport
// starts only after it, so the engine sees the transport first.
function studioEngineTransportStart(pos, ready, exact, follow, gain_override) {
	var call_follow = function () { if (typeof follow === 'function') { follow(); } };
	if (!studioEngineTransportReady()) {
		// A browser recording takes the clock back. If the engine was already
		// playing, it must let go: clearing the flag alone would leave it
		// rendering the takes while the browser starts its own copy and click.
		if (mixer['time']['engine_transport']) { studioEngineTransportStop(); }
		else { mixer['time']['engine_transport'] = false; }
		if (typeof studioAudioPathRender === 'function') { studioAudioPathRender(); }
		call_follow();
		return;
	}
	if (mixer['time'] && mixer['time']['engine_count_in']) { call_follow(); return; }
	if (studioEngineTransportStarting) { call_follow(); return; }
	var fields = studioEngineTransportFields(pos, gain_override);
	// A running engine only needs the new position; tempo and loop ride a
	// retune `start` from studioEngineTransportSync. A take edit reaches it
	// through `update`, so this path never re-sends the clips.
	if (mixer['time']['engine_transport']) {
		// A seek moves the engine's chart with it; the page's highlight reads the
		// same polled position, so it needs no anchor of its own.
		studioEngineTransportPost('seek', { position: fields.position }, studioEngineTransportAnswer);
		call_follow();
		return;
	}
	var plan = ready ? null : studioEngineClipPlan();
	if (plan && plan.blocked > 0) {
		// A video take (or one with no length yet) cannot be rendered by the
		// engine. Keep the whole mix in the browser rather than muting it.
		mixer['time']['engine_transport'] = false;
		call_follow();
		return;
	}
	// The engine owns the takes only after every file is staged. The flag goes
	// up first so the browser scheduler does not start a second copy, and a
	// staging refusal drops it again for a clean fallback.
	studioEngineTransportStarting = true;
	mixer['time']['engine_transport'] = true;
	if (typeof studioAudioPathRender === 'function') { studioAudioPathRender(); }
	(ready || studioEngineClipStageAll(plan)).then(function (clips) {
		studioEngineTransportStarting = false;
		if (!mixer['time']['engine_transport']) { return; }
		// The upload took time, so start from where the playhead is now rather
		// than where it was when Play was pressed. A count-in fixes the start on
		// the punch-in beat, so `exact` keeps that position instead.
		var ctx = studioAudio.ctx;
		var seg = studioAudio.playSeg;
		var now = exact ? pos : ((ctx && seg) ? (seg.pos0 + (ctx.currentTime - seg.ctx0)) : (mixer['time']['position'] || 0));
		var fields = studioEngineTransportFields(now, gain_override);
		// The chart's step 0 is the song's own frame 0, not the engine's start
		// position, so a start part-way through the song joins the beat instead
		// of restarting off-grid.
		// The plan rides as one JSON string: jQuery's own array encoding is not
		// the shape the route reads.
		fields.clips_json = JSON.stringify(clips);
		fields.sends_json = JSON.stringify(studioEngineSends());
		var drums = studioEngineDrumPlan();
		if (drums) { fields.drums_json = JSON.stringify(drums); }
		// Note clips are the engine's own voices rather than staged files, and the
		// same plan rides the first start beside them.
		fields.synth_clips_json = JSON.stringify(studioEngineSynthClipPlan());
		// The master rack is the same for every take. It rides this first `start`
		// and every later plan update, where an unchanged rack is a no-op. Its
		// knob values ride beside it, so the engine starts with the mix the page
		// shows rather than the inserts' defaults.
		var master = studioEngineMasterList();
		if (master.length) { fields.master_json = JSON.stringify(master); }
		var values = studioEngineMasterValues();
		if (values.length) { fields.master_values_json = JSON.stringify(values); }
		// A standalone Listen owns the output the transport is about to open.
		// Hand it over first; the answer re-arms it on the running transport.
		studioEngineTransportListenRelease(function () {
			if (!mixer['time']['engine_transport']) {
				// The Play was cancelled while the Listen was being handed over.
				studioEngineTransportListenRestart();
				return;
			}
			studioEngineTransportBusyFields = fields;
			studioEngineTransportBusyTries = 0;
			studioEngineTransportPost('start', fields, studioEngineTransportAnswer);
			if (typeof follow === 'function') {
				// The take that follows owns the live input; do not re-arm a Listen
				// on the transport it is about to record beside.
				studioEngineTransportListenOwed = false;
				follow();
			}
		});
	}).catch(function (error) {
		studioEngineTransportStarting = false;
		console.log('studio: engine clip staging failed, keeping browser audio', error);
		studioEngineTransportDrop();
		call_follow();
	});
}

function studioEngineTransportAnswer(data, rttMs) {
	if (studioEngineBusy(data)) {
		// A busy socket never ran this start. Post the same fields once or twice
		// more before giving up, so a start merely queued behind another client
		// is not handed back to the browser.
		if (studioEngineTransportBusyFields && studioEngineTransportBusyTries < 2) {
			studioEngineTransportBusyTries++;
			var fields = studioEngineTransportBusyFields;
			setTimeout(function () {
				if (!mixer['time'] || !mixer['time']['engine_transport']) { return; }
				studioEngineTransportPost('start', fields, studioEngineTransportAnswer);
			}, 150);
			return;
		}
		if (studioEngineTransportBusyFields) {
			// Every retry answered busy, so the start never ran: drop the path.
			studioEngineTransportBusyFields = null;
			studioEngineTransportBusyTries = 0;
			studioEngineTransportListenRestart();
			studioEngineTransportDrop();
			return;
		}
		// A seek/retune answer that cannot be replayed: the next poll retries.
		return;
	}
	studioEngineTransportBusyFields = null;
	studioEngineTransportBusyTries = 0;
	if (!data || data.ok !== true) {
		console.log('studio: engine transport refused, using the browser clock', (data && data.error) || '');
		// The Listen the start took over goes back on its own output; a refused
		// transport must not leave the monitor silent.
		studioEngineTransportListenRestart();
		studioEngineTransportDrop();
		return;
	}
	// The engine now owns the take audio: drop anything the browser had queued
	// for this pass so the two never sound together.
	studioFlushSources();
	studioEngineTransportPollStart();
	if (data.transport) { studioEngineTransportApply(data.transport, rttMs); }
	// The transport owns the output now, so the Listen rides it.
	studioEngineTransportListenRestart();
	// The Synth app's voices are the engine's own, so hand their channel strip
	// over once the transport is playing.
	studioEngineSynthRoutingPost();
	// An edit that arrived while the first plan was still staging could not be
	// sent then; send it now that the engine is playing.
	if (studioEngineClipsPending) {
		studioEngineClipsPending = false;
		studioEngineClipsChanged();
	}
}

// The engine path refused or went away: hand the clock and click back to the
// browser. A fire-and-forget stop is safe even when no transport was started;
// it never touches a take, and it prevents an engine clock we can no longer
// read from playing a second click beside the browser's.
function studioEngineTransportDrop() {
	studioEngineTransportStarting = false;
	studioEngineClipsCancel();
	mixer['time']['engine_transport'] = false;
	// The transport no longer owns the kit: a monitored drums channel opens the
	// live kit again, so pads go back to the engine's output rather than the
	// browser's default sink.
	if (typeof studioDrumsLiveSync === 'function') { studioDrumsLiveSync(false); }
	if (typeof studioAudioPathRender === 'function') { studioAudioPathRender(); }
	studioEngineClock.valid = false;
	studioEngineTransportPollStop();
	// The engine no longer plays the chart: hand it back to the browser
	// scheduler from the playhead, so a mid-song fallback keeps the beat.
	if (typeof studioDrumsTransport === 'function'
		&& (mixer['time']['status'] == 'play' || mixer['time']['status'] == 'record')) {
		studioDrumsTransport(true);
	}
	// Hand both clocks and the take audio back: re-anchor the scheduler at the
	// playhead so a take already in progress starts mid-clip rather than
	// staying silent until the next pass.
	if (typeof studioTakesChanged === 'function') { studioTakesChanged(); }
	if (typeof studioClickReanchor === 'function') { studioClickReanchor(); }
	studioEngineTransportPost('stop', {}, function () {});
}

function studioEngineTransportSync() {
	if (!mixer['time']['engine_transport']) { return; }
	// A count-in's click is forced audible on this same transport; a retune now
	// would replace it with the metronome's true (possibly silent) gain.
	if (mixer['time']['engine_count_in']) { return; }
	// A first start is still staging its clips; its own `start` will carry the
	// current tempo and loop, so a retune now would race the initial `start`.
	if (studioEngineTransportStarting) { return; }
	var ctx = studioAudio.ctx;
	var seg = studioAudio.playSeg;
	var pos = (ctx && seg) ? (seg.pos0 + (ctx.currentTime - seg.ctx0)) : (mixer['time']['position'] || 0);
	var fields = studioEngineTransportFields(pos);
	// A start on a running transport retunes, re-loops and seeks in place: the
	// engine never closes the device, so a knob does not make a gap.
	studioEngineTransportPost('start', fields, function (data) {
		if (studioEngineBusy(data)) { return; }
		if (!data || data.ok !== true) {
			studioEngineTransportDrop();
		}
	});
}

function studioEngineTransportStop() {
	// The transport stop freezes the video preview on its last frame; the
	// preview itself keeps running for the next play.
	studioVideoTransportPause();
	studioEngineTransportPollStop();
	studioEngineClipsCancel();
	studioEngineClock.valid = false;
	// studioTeardown runs before the first mixer exists: studioInit replaces it
	// after tearing the previous window down. A first open has no transport to
	// stop, and must not throw out of the rest of studioInit.
	var was = !!(mixer['time'] && mixer['time']['engine_transport']);
	if (mixer['time']) { mixer['time']['engine_transport'] = false; }
	// The engine's transport is gone, so a monitored kit returns to the live
	// kit on the engine's own output.
	if (typeof studioDrumsLiveSync === 'function') { studioDrumsLiveSync(false); }
	if (typeof studioAudioPathRender === 'function') { studioAudioPathRender(); }
	if (!was) { return; }
	studioEngineTransportPost('stop', {}, function () {});
}

function studioEngineTransportPollStart() {
	if (studioEngineTransportTimer) { return; }
	studioEngineTransportTimer = setInterval(studioEngineTransportPoll, 250);
}

function studioEngineTransportPollStop() {
	if (studioEngineTransportTimer) { clearInterval(studioEngineTransportTimer); studioEngineTransportTimer = 0; }
}

function studioEngineTransportPoll() {
	if (!mixer['time']['engine_transport']) { studioEngineTransportPollStop(); return; }
	studioEngineTransportPost('status', {}, function (data, rttMs) {
		if (studioEngineBusy(data)) { return; }
		if (!data || data.ok !== true || !data.transport) {
			studioEngineTransportDrop();
			return;
		}
		studioEngineTransportApply(data.transport, rttMs);
	});
}

// The engine is the clock: update the playhead from it and re-anchor the
// browser segment when the two have drifted past a small threshold. A loop
// wrap is compared on the loop cycle, so a wrap is never read as a drift.
function studioEngineTransportApply(transport, rttMs) {
	if (!transport || typeof transport.position !== 'number' || !isFinite(transport.position)) { return; }
	if (transport.state && transport.state !== 'playing') {
		studioEngineTransportDrop();
		return;
	}
	var pos = Math.max(0, transport.position);
	var ctx = studioAudio.ctx;
	var seg = studioAudio.playSeg;
	var drift = 0;
	if (ctx && seg) {
		drift = (seg.pos0 + (ctx.currentTime - seg.ctx0)) - pos;
	}
	var loopStart = Number(transport.loop_start) || 0;
	var loopEnd = Number(transport.loop_end) || 0;
	var period = (loopEnd > loopStart) ? (loopEnd - loopStart) : 0;
	if (period > 0) {
		drift = ((drift % period) + period) % period;
		if (drift > period / 2) { drift -= period; }
	}
	mixer['time']['position'] = pos;
	if (ctx) {
		// The engine sampled this position about half the round trip before the
		// reply reached the page. Map it onto the browser's audio clock, then
		// correct for the two output buffers: a sample rendered into a buffer is
		// heard after that buffer's length, and the browser's is its own latency.
		var rtt = (isFinite(rttMs) && rttMs > 0) ? (rttMs / 1000) : 0;
		var browserLatency = (isFinite(ctx.outputLatency) && ctx.outputLatency > 0)
			? ctx.outputLatency
			: ((isFinite(ctx.baseLatency) && ctx.baseLatency > 0) ? ctx.baseLatency : 0);
		var rate = Number(transport.rate) || ctx.sampleRate || 0;
		var engineLatency = (Number(transport.buffer) > 0 && rate > 0)
			? (Number(transport.buffer) / rate) : 0;
		// When either output latency is unknown, assume the two streams share one
		// graph and need no shift; inventing one would be worse than none.
		var latency = (browserLatency > 0 && engineLatency > 0) ? (browserLatency - engineLatency) : 0;
		studioEngineClockSet(pos, ctx.currentTime - (rtt / 2), loopStart, loopEnd, latency);
	}
	if (Math.abs(drift) > studioEngineTransportDrift && typeof studioClockStart === 'function') {
		// Re-anchor the segment (and the takes that have not sounded yet) to
		// the engine position. This never commands the engine again.
		studioClockStart(pos, true);
	}
}

// ---- video preview on the transport ----------------------------------------
// The running video preview follows this transport, never the other way: a
// play or resume seeks the picture to the transport position and then resumes
// it (the order a bounce uses), a seek moves it, and a stop freezes it on its
// last frame without stopping the preview. A bounce's silent recording owns
// the engine, so nothing here drives it while that flag is set.

function studioVideoTransportPosition(pos) {
	var at = (pos === undefined || pos === null)
		? ((mixer && mixer['time']) ? Number(mixer['time']['position']) : NaN)
		: Number(pos);
	return (isFinite(at) && at >= 0) ? at : null;
}

function studioVideoTransportDrives() {
	return (typeof studioVideoEngineRunning !== 'undefined' && studioVideoEngineRunning)
		&& (typeof studioVideoEngineSilentRecording === 'undefined' || !studioVideoEngineSilentRecording)
		&& typeof studioVideoEngineSeek === 'function'
		&& typeof studioVideoEnginePause === 'function';
}

function studioVideoTransportSeek(pos) {
	if (!studioVideoTransportDrives()) { return false; }
	var at = studioVideoTransportPosition(pos);
	if (at === null) { return false; }
	return studioVideoEngineSeek(at);
}

function studioVideoTransportPlay(pos) {
	if (!studioVideoTransportDrives()) { return false; }
	var at = studioVideoTransportPosition(pos);
	if (at !== null) { studioVideoEngineSeek(at); }
	return studioVideoEnginePause(false);
}

function studioVideoTransportPause() {
	if (!studioVideoTransportDrives()) { return false; }
	return studioVideoEnginePause(true);
}

// Begin (or restart) the transport at a transport position, anchored to now.
function studioClockStart(pos, fromEngine) {
	var ctx = studioContext();
	if (!ctx) { return; }
	// resuming past a committed loop lands back on its in-point, so the section
	// repeats instead of running on past its end
	var region = studioLoopRegion();
	if ((mixer['time']['loop'] == 'ongoing') && region && pos >= region.end) { pos = region.start; }
	studioFlushSources();
	var seg = studioSegmentFrom(pos, ctx.currentTime);
	studioAudio.playSeg = seg;
	studioAudio.schedSeg = studioSegmentCopy(seg);
	studioAudio.clickSeg = studioSegmentCopy(seg);
	studioAudio.clickKey = studioClickKey();
	mixer['time']['position'] = pos;
	// A play, a resume and a seek while playing all re-anchor the clock here;
	// an engine-drift re-anchor (fromEngine) never commands anything again.
	if (!fromEngine) { studioVideoTransportPlay(pos); }
	if (!fromEngine && typeof studioEngineTransportStart === 'function') { studioEngineTransportStart(pos); }
	studioScheduleTick();
}

// Move the playhead along the clock, wrapping or finishing at a piece boundary.
function studioClockAdvance() {
	var ctx = studioAudio.ctx;
	var seg = studioAudio.playSeg;
	if (!ctx || !seg) { return; }
	var now = ctx.currentTime;
	var pos = seg.pos0 + (now - seg.ctx0);
	if (seg.pos1 !== Infinity && pos >= seg.pos1 - 1e-9) {
		var next = studioSegmentNext(seg);
		if (next) {
			studioAudio.playSeg = next;
			seg = next;
			pos = seg.pos0 + (now - seg.ctx0);
		}
		else {
			mixer['time']['position'] = seg.pos1;
			studioStop();
			mixer['time']['status'] = 'stop';
			return;
		}
	}
	mixer['time']['position'] = pos;
}

// What a click's timing depends on. The volume knob is deliberately absent:
// turning it down does not retime the beats already in flight.
function studioClickKey() {
	return [
		mixer['time']['bpm'],
		mixer['time']['sig'],
		mixer['time']['metronome'],
		mixer['time']['loop'],
		mixer['time']['status'],
		mixer['time']['punch_in']
	].join('|');
}

// What the engine transport's click gain depends on. The browser's click timing
// key leaves volume out on purpose, but the engine reads a new trim at the top
// of the next block, so an on/off or volume change must reach it without
// retiming the browser's beats. Separate key, same retune call.
function studioEngineTransportGainKey() {
	var volume = studioKnobNumber(studioDom('.knob_control[channel="metronome"][control="volume"]').val(), 50);
	if (!isFinite(volume)) { volume = 50; }
	return [ (mixer['time']['metronome'] == 'yes') ? 'on' : 'off', volume ].join('|');
}

// Retime the clicks from the playhead and leave every take source alone. The
// grid stays absolute (k * beat mapped through the segment's p0/ctx0), so a
// beat already behind the clock is skipped by studioScheduleClicks and the
// following beats keep their own places; nothing is moved later to catch up.
function studioClickReanchor() {
	var ctx = studioAudio.ctx;
	var seg = studioAudio.playSeg;
	if (!ctx || !seg) { return; }
	var now = ctx.currentTime;
	var pos = seg.pos0 + (now - seg.ctx0);
	studioFlushClicks();
	studioAudio.clickSeg = studioSegmentCopy(studioSegmentFrom(pos, now));
}

// Place everything that will be heard in the next `lookahead` seconds.
function studioScheduleTick() {
	var ctx = studioAudio.ctx;
	if (!ctx || !studioAudio.schedSeg) { return; }
	// A tempo, signature, metronome, loop or transport change retimes the click
	// from the playhead. Only the click sources are dropped; the takes keep
	// playing, and the burst below can stay long enough to survive a stall.
	var key = studioClickKey();
	var engineGain = studioEngineTransportGainKey();
	var retimed = (studioAudio.clickKey !== key);
	if (retimed) {
		studioAudio.clickKey = key;
		studioClickReanchor();
	}
	// A tempo, signature or loop change retimes the engine too, in place. So
	// does a metronome on/off or volume change, even when the browser click's
	// own timing key did not move.
	if (retimed || studioAudio.engineGainKey !== engineGain) {
		studioAudio.engineGainKey = engineGain;
		if (typeof studioEngineTransportSync === 'function') { studioEngineTransportSync(); }
	}
	var horizon = ctx.currentTime + (studioAudio.lookahead || 2.0);
	var guard = 0;

	// Takes: a bounded piece (one loop pass, or the run to the song's end) is
	// committed whole, so a looping take is a single grid-locked block per pass
	// with no seams. An open-ended run (recording) is committed in chunks.
	while (studioAudio.schedSeg && guard++ < 256) {
		var seg = studioAudio.schedSeg;
		if (seg.ctx0 > horizon) { break; }
		if (seg.pos1 === Infinity) {
			var to = seg.pos0 + (studioAudio.chunk || 1.0);
			studioScheduleTakes(seg.pos0, to, seg.ctx0);
			seg.ctx0 += (to - seg.pos0);
			seg.pos0 = to;
		}
		else {
			studioScheduleTakes(seg.pos0, seg.pos1, seg.ctx0);
			studioAudio.schedSeg = studioSegmentNext(seg);
		}
	}

	// Clicks: committed in bursts as large as the horizon, on the same segment
	// grid as the transport. A normal main-thread stall therefore cannot leave
	// the queue empty, and the settings check above re-anchors only the clicks
	// when the grid itself changes.
	var cguard = 0;
	while (studioAudio.clickSeg && cguard++ < 256) {
		var c = studioAudio.clickSeg;
		if (c.ctx0 > horizon) { break; }
		var span = (c.pos1 === Infinity) ? Infinity : (c.pos1 - c.pos0);
		var step = studioAudio.clickStep || 2.0;
		var to2 = (span === Infinity) ? (c.pos0 + step) : Math.min(c.pos1, c.pos0 + step);
		studioScheduleClicks(c.pos0, to2, c.ctx0);
		if (span !== Infinity && to2 >= c.pos1 - 1e-9) {
			studioAudio.clickSeg = studioSegmentNext(c);
		}
		else {
			c.ctx0 += (to2 - c.pos0);
			c.pos0 = to2;
		}
	}
}

// Is any channel soloed? Solo is exclusive-ish: while at least one is, the
// channels that are not are silent.
function studioAnySolo() {
	var solo = false;
	$.each(mixer, function (ch, m) {
		if (!/^[0-9]+$/.test(String(ch)) || !m) { return; }
		if (m.solo) { solo = true; }
	});
	return solo;
}

// The channel fader / pan feed the take bus, so set them once per pass rather
// than per take. Mute and solo gate the same gain: a muted channel is silent,
// and while any channel is soloed every other one is.
function studioApplyPlaybackMix() {
	var anySolo = studioAnySolo();
	$.each(studioAudio.channels, function (ch, c) {
		if (!c) { return; }
		var m = mixer[ch] || {};
		var silent = m.mute || (anySolo && !m.solo);
		c.playBus.gain.value = studioFaderGain(studioDom('.channel_volume[channel="' + ch + '"]').val()) * (silent ? 0 : 1);
		// a printed take rides its own bus at the same level, mute and solo included
		studioChannelFader(ch, c.playBus.gain.value);
		c.playPan.pan.value = (studioKnobNumber(studioDom('.knob_control[channel="' + ch + '"][control="pan"]').val(), 50) - 50) / 50;
	});
}

// Mute and solo are the mix, not the recording: the playback bus is gated, while
// the captured input and the monitor tap stay exactly as they were. The track
// rows and the strips dim when another channel's solo silences them.
function studioApplyMuteSolo() {
	var anySolo = studioAnySolo();
	$.each(mixer, function (ch) {
		if (!/^[0-9]+$/.test(String(ch))) { return; }
		var m = mixer[ch] || {};
		var dimmed = anySolo && !m.solo;
		studioDom('#studio_track_row_' + ch).toggleClass('studio_solo_muted', !!dimmed);
		$('.channel_' + ch).toggleClass('studio_solo_muted', !!dimmed);
	});
	studioApplyPlaybackMix();
}

// The clip-edge gain, matching the media-element path's ramps: fade in over the
// first 2*fIn of the window, fade out over the last 2*fOut.
function studioTakeGain(winStart, fadeIn, winEnd, fadeOut, pos) {
	var g = 1;
	if (fadeIn > 0) { g *= Math.max(0, Math.min(1, (pos - winStart) / fadeIn)); }
	if (fadeOut > 0 && isFinite(winEnd)) { g *= Math.max(0, Math.min(1, (winEnd - pos) / fadeOut)); }
	return g;
}

function studioScheduleTakes(p0, p1, ctx0) {
	if (!(p1 > p0)) { return; }
	// The engine renders the takes while it owns the transport, so the browser
	// must not schedule a second copy under the same clock and click. A count-in
	// before the engine starts is the one click-only stretch: it must not reach
	// into the browser's take audio either.
	if (mixer['time'] && mixer['time']['engine_transport']) { return; }
	if (mixer['time'] && mixer['time']['engine_count_in']) { return; }
	studioApplyPlaybackMix();
	$.each(mixer, function (ch, m) {
		if (!/^[0-9]+$/.test(ch) || !m.media || !m.media.out) { return; }
		var armed = m.armed && (m.armed.state == 'rec' || m.armed.state == 'play' || m.armed.state == 'loop');
		if (!armed) { return; }
		var ordered = studioChannelTakes(ch);
		ordered.forEach(function (take, i) {
			if (!take || take.status == 'recording') { return; }
			// A video take's decoded buffer is for the lane only; its element plays.
			if (take.encoding && take.encoding.indexOf('video') !== -1) { return; }
			if (!take.buffer) { studioTakeRequestBuffer(take); return; }
			studioScheduleTake(ch, take, ordered, i, p0, p1, ctx0);
		});
	});
}

function studioScheduleTake(ch, take, ordered, i, p0, p1, ctx0) {
	var c = studioAudio.channels[ch];
	if (!c || !c.playBus) { return; }
	var buf = take.buffer;
	if (!buf) { return; }
	var off = take.offset || 0;
	var ts = take.startTime;
	var dom = take.duration || 0;
	if (!(dom > 0)) { dom = buf.duration || 0; }
	if (!(dom > 0)) { return; }
	var looping = !!take.loop;
	var end = ts + dom;

	var xf = studioCrossfade();
	var prev = ordered[i - 1];
	var next = ordered[i + 1];
	var fIn = 0, fOut = 0;
	if (prev) {
		var fi = Math.min(xf, prev.duration || 0, dom) / 2;
		if (fi > 0 && prev.src !== take.src && Math.abs(ts - (prev.startTime + (prev.duration || 0))) <= fi * 2) { fIn = fi; }
	}
	if (next && !looping) {
		var fo = Math.min(xf, dom, next.duration || 0) / 2;
		if (fo > 0 && next.src !== take.src && Math.abs(next.startTime - end) <= fo * 2) { fOut = fo; }
	}
	var winStart = ts - fIn;
	var winEnd = looping ? Infinity : end + fOut;
	var timeAt = function (p) { return studioTimeAt(p, p0, ctx0); };

	var scheduleOne = function (a, b, bufferOffset) {
		if (!(b > a)) { return; }
		var when = timeAt(a);
		var dur = b - a;
		var now = studioAudio.ctx.currentTime;
		// scheduling fell behind (a throttled timer): start late instead of in
		// the past, trimming the buffer offset by however much was skipped
		if (when < now) {
			var trim = now - when;
			if (trim >= dur) { return; }
			when = now; bufferOffset += trim; dur -= trim;
		}
		if (bufferOffset < 0) { bufferOffset = 0; }
		if (isFinite(buf.duration) && bufferOffset >= buf.duration - 1e-4) { return; }
		var src = studioAudio.ctx.createBufferSource();
		src.buffer = buf;
		var g = studioAudio.ctx.createGain();
		// A printed take already ran through the Out pedals when it was bounced,
		// so it joins the channel after the chain; an unprinted one still needs
		// them on the way out.
		var bus = (take.printed && c.printBus) ? c.printBus : c.playBus;
		src.connect(g).connect(bus);
		g.gain.setValueAtTime(studioTakeGain(winStart, 2 * fIn, winEnd, 2 * fOut, a), when);
		var fiEnd = winStart + (2 * fIn);
		if (fIn > 0 && fiEnd > a && fiEnd <= b) { g.gain.linearRampToValueAtTime(1, timeAt(fiEnd)); }
		if (fOut > 0 && isFinite(winEnd)) {
			var foStart = winEnd - (2 * fOut);
			if (foStart > a && foStart < b) { g.gain.setValueAtTime(1, timeAt(foStart)); }
			g.gain.linearRampToValueAtTime(0, timeAt(winEnd));
		}
		src.start(when, bufferOffset, dur);
		studioTrackSource(src, g);
	};

	if (looping) {
		// a looping sample repeats every `dom` seconds from its in-point
		var k = Math.floor((p0 - ts) / dom);
		if (!isFinite(k) || k < 0) { k = 0; }
		var cs = ts + (k * dom);
		var guard = 0;
		while (cs < p1 && guard++ < 4096) {
			var a = Math.max(p0, cs);
			var b = Math.min(p1, cs + dom);
			scheduleOne(a, b, off + (a - cs));
			cs += dom;
		}
	}
	else {
		var a2 = Math.max(p0, ts);
		var b2 = Math.min(p1, end);
		scheduleOne(a2, b2, off + (a2 - ts));
	}
}

function studioScheduleClicks(p0, p1, ctx0) {
	// The engine owns the clock and the click whenever it is the audio path, so
	// the browser never adds a click on the wrong speaker.
	if (typeof studioEngineOwnsAudio === 'function' && studioEngineOwnsAudio()) { return; }
	// An engine take generates its own click on the device clock, and the
	// engine transport owns the transport's one click; the browser must not
	// add a second one while either is active.
	if (mixer['time'] && (mixer['time']['engine_take'] || mixer['time']['engine_transport'])) { return; }
	var ctx = studioAudio.ctx;
	if (!ctx || !mixer['time']['bpm']) { return; }
	var beat = studioBeatSeconds();
	if (!(beat > 0)) { return; }
	var on = mixer['time']['metronome'] == 'yes';
	var punch = mixer['time']['punch_in'];
	var counting = mixer['time']['status'] == 'record' && punch !== undefined && punch !== null;
	// An engine take's count-in is browser-clicked before the engine starts,
	// and it clicks even with the metronome off. It stops at the punch-in beat,
	// where the engine transport takes the clock over.
	var engineCountIn = (mixer['time'] && mixer['time']['engine_count_in']) || null;
	if (!on && !counting && !engineCountIn) { return; }
	var beatsPerBar = studioKnobNumber(String(mixer['time']['sig'] || '4/4').split('/')[0], 4) || 4;
	var volume = studioKnobNumber(studioDom('.knob_control[channel="metronome"][control="volume"]').val(), 50) / 100;
	var k0 = Math.ceil((p0 / beat) - 1e-6);
	var k1 = Math.floor(((p1 - 1e-6) / beat));
	var guard = 0;
	for (var k = k0; k <= k1 && guard++ < 1024; k++) {
		var pos = k * beat;
		// a count-in clicks even with the metronome off, but only up to the punch
		if (engineCountIn && pos >= engineCountIn.punch) { continue; }
		if (counting && !on && pos >= punch) { continue; }
		var when = studioTimeAt(pos, p0, ctx0);
		// A stalled timer can leave this beat behind the clock. Skip that beat
		// alone: the grid is absolute, so the next beat keeps its own place and
		// is never dragged later to catch up.
		if (when < ctx.currentTime) { continue; }
		var accent = (Math.abs(k) % beatsPerBar) ? 0 : 1;
		var osc = ctx.createOscillator();
		var gain = ctx.createGain();
		osc.frequency.value = accent ? 1100 : 900;
		osc.type = 'triangle';
		gain.gain.value = volume;
		osc.connect(gain).connect(ctx.destination);
		osc.start(when);
		osc.stop(when + 0.02);
		studioTrackSource(osc, gain, 'click');
	}
}

// Decode a take's blob (or file) into an AudioBuffer so it can be scheduled.
function studioTakeArrayBuffer(take) {
	if (take.data && take.data.arrayBuffer) { return take.data.arrayBuffer(); }
	if (take.src) { return fetch(take.src).then(function (r) { return r.arrayBuffer(); }); }
	return Promise.reject(new Error('no source'));
}

// A video take takes the same route on purpose: Chromium can often pull the
// audio track out of a WebM/MP4, and those peaks are what the lane draws. The
// buffer never schedules a video take (see studioTakeUsesBuffer), and a
// container that will not decode just marks bufferFailed and keeps whatever
// peaks the take already has.
function studioTakeRequestBuffer(take) {
	if (!take || take.buffer || take.bufferFailed || take.bufferLoading) { return; }
	if (!take.data && !take.src) { return; }
	var ctx = studioAudio.ctx || studioContext();
	if (!ctx) { return; }
	take.bufferLoading = true;
	studioTakeArrayBuffer(take).then(function (ab) {
		return new Promise(function (resolve, reject) { ctx.decodeAudioData(ab, resolve, reject); });
	}).then(function (audio) {
		take.buffer = audio;
		delete take.bufferLoading;
		// The invisible note chart reads a freshly recorded take once its audio
		// decodes; nothing is drawn and a saved take (a uuid) is left to the song.
		if (typeof studioNoteChartTake === 'function') { studioNoteChartTake(take); }
		// The element owns a video's length: its audio track can stop before the
		// last frame, so only an audio take takes the decoded duration.
		var video = !!(take.encoding && String(take.encoding).indexOf('video') !== -1);
		if (!(take.duration > 0) && !video) { take.duration = audio.duration || 0; }
		// if the transport is already past this take for the current pass, re-anchor
		// so the freshly decoded audio joins now rather than at the next wrap
		studioTakesChanged();
		// The transport is usually stopped when the take lands, so nothing else
		// would repaint the lane and the new waveform would stay invisible.
		if (typeof studioDrawTracks === 'function') { studioDrawTracks(); }
	}).catch(function (e) {
		take.bufferFailed = true;
		delete take.bufferLoading;
		console.log('studio: could not decode take, falling back to its element', e);
	});
}

// Audio takes ride the audio clock; a video take is always element playback +
// best-effort decoded waveform + still thumbnail, so it keeps its media element
// even when the decode succeeded. The video check therefore sits before the
// buffer check: take.buffer is a drawing aid there, never scheduled audio.
// Undecodable takes keep their element too.
function studioTakeUsesBuffer(take) {
	if (!take) { return false; }
	if (take.encoding && take.encoding.indexOf('video') !== -1) { return false; }
	if (take.buffer) { return true; }
	if (take.bufferFailed) { return false; }
	return true;
}

// ---- note clips -------------------------------------------------------------
//
// A note clip's notes are the source of truth: `notes` in beats from the clip
// start, one `patch` and a length in beats. The rendered WAV is only the
// browser's playback cache, so an edit, a tempo change or a page load rebuilds
// it instead of keeping it.

// The clip's musical length in beats, or 0 when it has none.
function studioNoteClipBeats(take) {
	var beats = studioKnobNumber(take && take.beats, 0) || 0;
	return beats > 0 ? beats : 0;
}

// The clip's length in seconds at the song's current tempo.
function studioNoteClipSeconds(take) {
	var beats = studioNoteClipBeats(take);
	if (!(beats > 0)) { return 0; }
	var bpm = studioKnobNumber(mixer['time'] && mixer['time']['bpm'], 120) || 120;
	return beats * 60 / bpm;
}

// A stable name for one clip's engine staging, made once when the clip is born.
function studioNoteClipId() {
	return 'synth_' + Date.now() + '_' + Math.floor(Math.random() * 1e9).toString(36);
}

// Render a note clip's notes with the browser synth. The notes are in beats, so
// the same take restretches at a new tempo without any note change.
function studioNoteClipRender(take) {
	var synth = window.jawnosSynth;
	if (!take || !synth || typeof synth.render !== 'function') {
		return Promise.reject(new Error('the browser synth cannot render note clips here'));
	}
	var bpm = studioKnobNumber(mixer['time'] && mixer['time']['bpm'], 120) || 120;
	var rate = studioSampleRate() || (studioAudio.ctx && studioAudio.ctx.sampleRate) || 44100;
	return synth.render({
		notes: Array.isArray(take.notes) ? take.notes : [],
		patch: take.patch || null,
		bpm: bpm,
		beats: studioNoteClipBeats(take),
		rate: rate
	});
}

// 600 peak buckets from channel 0, the shape the recordings and drum loops use.
function studioNoteClipPeaks(buffer) {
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
	return peaks;
}

// Put a rendered buffer on the take as its playback cache. The notes stay the
// source of truth, so the take keeps no server uuid: the blob is never uploaded.
function studioNoteClipApply(take, buffer) {
	if (!take || !buffer) { return take; }
	// A real-audio take captured notes from the punch, while its audio start was
	// pulled earlier to cancel input latency. The first note edit makes the
	// notes the source, so the clip moves to the punch it was played on.
	if (take.punchTime !== undefined && take.punchTime !== null) { take.startTime = take.punchTime; }
	if (take.src) {
		if (studioWaveformCache[take.src]) { delete studioWaveformCache[take.src]; }
		try { URL.revokeObjectURL(take.src); } catch (e) {}
	}
	take.buffer = buffer;
	take.data = studioBufferToWav(buffer);
	take.src = URL.createObjectURL(take.data);
	take.encoding = 'audio/wav';
	// The musical length, not the buffer's rounded frame count, so a loop repeats
	// exactly every `beats`.
	take.duration = studioNoteClipSeconds(take) || buffer.duration;
	take.waveform = studioNoteClipPeaks(buffer);
	studioWaveformCache[take.src] = take.waveform;
	take.note_clip = 1;
	take.uuid = null;
	if (!take.clip_id) { take.clip_id = studioNoteClipId(); }
	delete take.engine_file;
	delete take.engine_key;
	delete take.engine_staging;
	delete take.engine_failed;
	if (take.track) { take.track.src = take.src; }
	studioTakesChanged();
	return take;
}

// Re-render one clip after an edit. The timer collapses a drag's commits into
// one render, and the generation makes a slow render land only if the clip did
// not change again while it ran.
function studioNoteClipRerender(ch, take) {
	if (!take) { return Promise.resolve(take); }
	var gen = (take.note_render_gen = (take.note_render_gen || 0) + 1);
	if (take.note_render_timer) { clearTimeout(take.note_render_timer); }
	return new Promise(function (resolve) {
		take.note_render_timer = setTimeout(function () {
			take.note_render_timer = 0;
			studioNoteClipRender(take).then(function (buffer) {
				if (take.note_render_gen !== gen) { resolve(take); return; }
				studioNoteClipApply(take, buffer);
				mixer['time']['duration'] = Math.max(mixer['time']['duration'] || 0, take.startTime + (take.duration || 0));
				studioSaver();
				if (ch !== undefined && ch !== null && typeof studioDrawChannel === 'function') { studioDrawChannel(ch); }
				resolve(take);
			}).catch(function (error) {
				console.log('studio: could not render the note clip', error);
				resolve(take);
			});
		}, 140);
	});
}

// A note clip read back from a song has no cache yet: render it at the current
// tempo. The load path makes the hidden element; this only makes one when a
// caller has none.
function studioNoteClipLoad(take) {
	if (!take) { return Promise.resolve(null); }
	if (!take.track) {
		var el = document.createElement('video');
		el.className = 'studio_video';
		el.style.display = 'none';
		el.preload = 'auto';
		studioDom('#studio_track_container').append(el);
		take.track = el;
	}
	take.duration = studioNoteClipSeconds(take) || take.duration || 0;
	return studioNoteClipRender(take).then(function (buffer) {
		studioNoteClipApply(take, buffer);
		return take;
	}).catch(function (error) {
		console.log('studio: could not render the loaded note clip', error);
		return take;
	});
}

window.studioNoteClipRerender = studioNoteClipRerender;

// Keep every take aligned to the transport. A take maps timeline position to
// its own source time as  source = (position - startTime) + offset, where
// `offset` is the in-point after any left trim or split. Where a clip meets a
// neighbour (butted or overlapping) each side ramps over half the crossfade
// length into the other's territory, so the two gains sum to about one.
// Looping takes never ramp out; they wrap to their in-point instead.

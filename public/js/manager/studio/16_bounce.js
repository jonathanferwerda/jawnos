// A part loaded alone by a focused harness has no studio.js window helpers.
// Fall back to the document so one window still works; in the bundle studio.js
// defines the window-scoped versions before any part runs.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

// ===========================================================================
// Bounce: print a take, or a selected span, through the channel's Out pedals
// ===========================================================================
// The per-take and per-selection bounce live here. A bounced take is marked
// `printed` and plays through the channel fader without its Out chain a second
// time, so the printed audio is what the person hears and the pedals stop
// costing CPU on that take.
//
// Rendering is an OfflineAudioContext, the same graph the export builds: the
// channel's takes feed the channel's Out chain and the chain's tail goes to the
// destination. The selection bounce tries the audio engine first (see
// studioBounceEngineRender) and falls back to that render on any refusal.
// Nothing on the live transport changes; the take that is replaced keeps its
// slot on the timeline, it just carries wet audio now.

function studioBounceNumber(value, fallback) {
	var n = parseFloat(value);
	return isFinite(n) ? n : fallback;
}

function studioBounceText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

// The selection bar is the timeline's own status line; the mix exporter has the
// other live one. Write the first that is on the page.
function studioBounceStatus(text) {
	var el = studioDom('#studio_selection_label');
	if (!el.length) { el = studioDom('#studio_export_state'); }
	if (el.length) { el.text(text || ''); }
}

// A long bounce paints its phase in the Video panel (and the selection bar).
// The bar's value is a percentage; the text names the step, including run N of
// M when a mixed range has several runs.
function studioVideoBounceEtaText(seconds) {
	var value = Math.max(0, Math.round(seconds));
	if (value < 60) { return value + 's'; }
	return Math.floor(value / 60) + ':' + ('0' + (value % 60)).slice(-2);
}
function studioVideoBounceStatusText() {
	var text = studioVideoBouncePhase || '';
	if (studioVideoBounceRemaining !== null && studioVideoBounceRemaining > 0.5) {
		text += ' \u00b7 ' + studioBounceText('about') + ' ' + studioVideoBounceEtaText(studioVideoBounceRemaining) + ' ' + studioBounceText('left');
	}
	return text;
}
function studioVideoBounceRenderStatus() {
	var text = studioVideoBounceStatusText();
	var status = studioEl('studio_video_bounce_status');
	if (status) { status.textContent = text; }
	studioBounceStatus(text);
}
function studioVideoBounceProgress(percent, text, remaining) {
	var value = Math.max(0, Math.min(100, Math.round(percent)));
	var bar = studioEl('studio_video_bounce_progress');
	if (bar) { bar.hidden = false; bar.value = value; }
	studioVideoBouncePhase = text || '';
	studioVideoBounceRemaining = (remaining === undefined || remaining === null) ? null : Math.max(0, remaining);
	studioVideoBounceRenderStatus();
}
// A cancel can land after the mux has already made the final take. Remove that
// take before reporting the cancellation, so nothing is left behind.
async function studioVideoBounceAfterMux(result) {
	if (!studioVideoBounceCancel) { return; }
	if (result && result.src) { await studioVideoBounceCleanup(result.src); }
	studioVideoBounceCheckCancel();
}

function studioVideoBounceProgressDone(text) {
	studioVideoBounceProgress(100, text, null);
	setTimeout(function () {
		var bar = studioEl('studio_video_bounce_progress');
		if (bar) { bar.hidden = true; bar.value = 0; }
	}, 1500);
}
function studioVideoBounceProgressFail(text) {
	var bar = studioEl('studio_video_bounce_progress');
	if (bar) { bar.value = 0; bar.hidden = true; }
	if (typeof $ === 'function') { studioDom('#studio_video_bounce_cancel').hide().prop('disabled', false); }
	if (text) {
		var status = studioEl('studio_video_bounce_status');
		if (status) { status.textContent = text; }
		studioBounceStatus(text);
	}
}
function studioVideoBounceBusyRender(on) {
	studioVideoBounceActive = !!on;
	if (on) { studioVideoBounceCancel = false; }
	if (typeof $ !== 'function') { return; }
	var button = studioDom('#studio_video_bounce');
	if (button.length) { button.prop('disabled', !!on).attr('aria-busy', on ? 'true' : 'false'); }
	var cancel = studioDom('#studio_video_bounce_cancel, #studio_selection_bounce_cancel');
	if (cancel.length) {
		cancel.prop('disabled', false);
		if (on) { cancel.show(); } else { cancel.hide(); }
	}
}
function studioVideoBounceCancelRequest() {
	// An engine bounce polling in studioBounceEngineRender is cancellable
	// through the same button: flag it (its poll loop aborts the job and
	// throws cancelled) and abort now, best-effort. A video bounce cannot
	// be running at the same time, so this never steals its cancel.
	if (typeof studioBounceEnginePending !== 'undefined' && studioBounceEnginePending) {
		studioBounceEngineCancel = true;
		studioBounceStatus(studioBounceText('Cancelling the bounce\u2026'));
		if (typeof studioBounceEngineAbort === 'function') {
			studioBounceEngineAbort(studioBounceEnginePending.job, studioBounceEnginePending.path);
		}
	}
	if (!studioVideoBounceActive || studioVideoBounceCancel) { return; }
	studioVideoBounceCancel = true;
	studioVideoBouncePhase = studioBounceText('Cancelling the bounce\u2026');
	studioVideoBounceRemaining = null;
	studioVideoBounceRenderStatus();
	if (typeof $ === 'function') { studioDom('#studio_video_bounce_cancel').prop('disabled', true); }
}
function studioVideoBounceCheckCancel() {
	if (!studioVideoBounceCancel) { return; }
	var error = new Error(studioBounceText('The bounce was cancelled.'));
	error.cancelled = true;
	throw error;
}

function studioBounceRate() {
	var rate = 44100;
	try {
		var live = studioAudio.ctx || studioContext();
		if (live && live.sampleRate > 0) { rate = live.sampleRate; }
	}
	catch (e) {}
	return rate;
}

// The channel's output pedals on the offline context, exactly as the live
// channel built them: same names, same control values, same footswitches. An
// empty chain is the plain wire input -> output.
function studioBounceChain(off, c) {
	var input = off.createGain();
	var node = input;
	((c && c.outInserts) || []).forEach(function (ins) {
		if (!ins || !ins.name) { return; }
		var built = studioInsert(off, ins.name);
		if (!built || !built.input || !built.output) { return; }
		var values = ins.values || {};
		Object.keys(values).forEach(function (control) {
			if (built.set) { built.set(control, values[control]); }
		});
		if (built.setBypass) { built.setBypass(!!ins.bypassed); }
		node.connect(built.input);
		node = built.output;
	});
	return { input: input, output: node };
}

// A take's audio as an AudioBuffer. The export's decoder is the one place that
// already knows how to turn a take's blob or URL into samples, so reuse it and
// fall back to a plain fetch + decodeAudioData when the export part is absent.
async function studioBounceDecode(take) {
	if (!take) { return null; }
	if (take.buffer) { return take.buffer; }
	if (typeof studioExportTakeBuffer === 'function') {
		try {
			var decoder = new OfflineAudioContext(2, 1, studioBounceRate());
			return await studioExportTakeBuffer(decoder, take);
		}
		catch (e) { return null; }
	}
	if (!take.src) { return null; }
	try {
		var response = await fetch(take.src);
		var bytes = await response.arrayBuffer();
		var ctx = new OfflineAudioContext(2, 1, studioBounceRate());
		return await ctx.decodeAudioData(bytes);
	}
	catch (e) { return null; }
}

// Lay one take into the render, clipped to [start, end] and placed relative to
// start. A looping take repeats from its in-point on the take's own cycle, the
// same wrap the transport makes. A printed take is already wet, so it goes to
// `destination` directly instead of back through the chain.
function studioBounceSchedule(off, destination, take, buffer, start, end) {
	if (!buffer) { return; }
	var offset = Math.max(0, studioBounceNumber(take.offset, 0));
	var span = studioBounceNumber(take.duration, 0);
	if (!(span > 0)) { span = Math.max(0, (buffer.duration || 0) - offset); }
	if (!(span > 0)) { return; }
	var ts = Math.max(0, studioBounceNumber(take.startTime, 0));
	var at = ts;
	// Start at the cycle that contains the selection, not at the take's first
	// play, so a sample armed long before the range does not cost a loop per
	// second of empty timeline.
	if (take.loop && at < start) {
		var skip = Math.floor((start - ts) / span);
		if (skip > 0) { at = ts + (skip * span); }
	}
	for (var n = 0; n < 4096 && at < end; n++) {
		var a = Math.max(at, start);
		var b = Math.min(at + span, end);
		if (b > a) {
			var bufferOffset = offset + (a - at);
			if (bufferOffset < (buffer.duration || 0)) {
				var src = off.createBufferSource();
				src.buffer = buffer;
				src.connect(destination);
				src.start(a - start, bufferOffset, b - a);
			}
		}
		if (!take.loop) { break; }
		at += span;
	}
}

function studioBounceTakeOverlaps(take, start, end) {
	if (!take) { return false; }
	var ts = Math.max(0, studioBounceNumber(take.startTime, 0));
	var span = studioBounceNumber(take.duration, 0);
	if (!(span > 0)) {
		span = (take.buffer && take.buffer.duration)
			? Math.max(0, take.buffer.duration - Math.max(0, studioBounceNumber(take.offset, 0)))
			: 0;
	}
	// An unknown length is left in: the decoder will settle it, and skipping
	// the channel on a guess would silently lose audio.
	if (!(span > 0)) { return true; }
	if (take.loop) { return ts < end; }
	return ts < end && (ts + span) > start;
}

// Render [start, end] of one channel's takes through its Out chain. A printed
// take is mixed in dry, because its buffer already has the chain on it.
async function studioBounceSpan(c, takes, start, end) {
	var rate = studioBounceRate();
	var frames = Math.max(1, Math.ceil((end - start) * rate));
	var off = new OfflineAudioContext(2, frames, rate);
	var chain = studioBounceChain(off, c);
	chain.output.connect(off.destination);
	for (var i = 0; i < takes.length; i++) {
		var take = takes[i];
		if (!take || take.status == 'recording') { continue; }
		if (take.encoding && String(take.encoding).indexOf('video') !== -1) { continue; }
		var buffer = await studioBounceDecode(take);
		if (!buffer) { continue; }
		var target = take.printed ? off.destination : chain.input;
		studioBounceSchedule(off, target, take, buffer, start, end);
	}
	return await off.startRendering();
}

// Render a span through the audio engine instead of an OfflineAudioContext:
// the transport song a `start` would send (studioEngineTransportSongFields),
// posted to the manager, which reserves a take WAV and starts an engine
// bounce job. `builder`, when given, reshapes that song before it is sent
// (see studioBounceEngineChannelSong); with no builder the song is the full
// transport mix. Position is the bounce start and the loop is off --
// loop_start/loop_end 0/0 is how a transport start encodes no loop, and a
// looped song never ends for the engine to stop at. The start is NOT also
// sent as its own field: the engine adds `start` on top of the song's
// position, so sending both would render from twice the start. Gain and
// click ride whatever the builder emits; `status_text`, when given, is the
// already-translated status shown while the job renders (the export doors
// pass their own rendering sentence).
//
// The start answers with the job at once; this polls bounce_status once a
// second until the job leaves `running`. Returns the manager's done answer
// ({path,src,frames,rate,duration,start}) on success, or null on any
// refusal, job error, unavailable engine or overall deadline (the job is
// aborted first), so the caller falls back to the browser render unchanged.
// The one throw is a user cancel: the bounce Cancel button flags the
// pending job, the poll loop aborts it and throws a `cancelled` error, so
// a selection bounce can stop instead of falling back into a second render.
var studioBounceEnginePending = null;
var studioBounceEngineCancel = false;

async function studioBounceEnginePost(action, fields) {
	var body = new URLSearchParams();
	body.append('action', action);
	Object.keys(fields || {}).forEach(function (key) {
		if (fields[key] !== undefined && fields[key] !== null) { body.append(key, String(fields[key])); }
	});
	var response = await fetch('/manager/studio/take', {
		method: 'POST',
		headers: { 'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8' },
		body: body.toString()
	});
	try { return await response.json(); }
	catch (e) { return null; }
}

// Abort one engine bounce job and remove its reserved file, best-effort:
// the manager answers ok whether or not the job was still running.
async function studioBounceEngineAbort(job, path) {
	if (job === undefined || job === null) { return; }
	try {
		await studioBounceEnginePost('bounce_abort', { job: job, path: path || '' });
	}
	catch (e) {}
}

function studioBounceEngineCancelRender(on) {
	if (typeof $ !== 'function') { return; }
	var button = studioDom('#studio_selection_bounce_cancel');
	if (!button.length) { return; }
	button.prop('disabled', false);
	if (on) { button.show(); } else { button.hide(); }
}

async function studioBounceEngineRender(start, duration, builder, status_text) {
	if (typeof studioEngineTransportSongFields !== 'function') { return null; }
	var from = Math.max(0, studioBounceNumber(start, 0));
	var span = studioBounceNumber(duration, NaN);
	try {
		studioBounceStatus(status_text || studioBounceText('Printing the pedal chain\u2026'));
		var song = await studioEngineTransportSongFields(from);
		if (typeof builder === 'function') { song = (await builder(song)) || song; }
		if (!song || typeof song !== 'object') { return null; }
		// A song the builder narrowed to nothing would bounce as silence;
		// that is a refusal here, so the browser render prints the span.
		var has_clips = Array.isArray(song.clips) && song.clips.length > 0;
		var has_synth = !!(song.synth_clips && Array.isArray(song.synth_clips.clips)
			&& song.synth_clips.clips.length > 0);
		if (!has_clips && !has_synth) { return null; }
		song.position = from;
		song.loop_start = 0;
		song.loop_end = 0;
		delete song.cmd;
		delete song.path;
		delete song.song;
		delete song.start;
		var start_fields = { song_json: JSON.stringify(song) };
		if (isFinite(span) && span > 0) { start_fields.duration = span; }
		var ack = await studioBounceEnginePost('bounce_engine', start_fields);
		if (!ack || ack.ok !== 1 || ack.fallback) { return null; }
		if (ack.job === undefined || ack.job === null || !ack.path) { return null; }
		var job = ack.job;
		var path = ack.path;
		studioBounceEngineCancel = false;
		studioBounceEnginePending = { job: job, path: path };
		studioBounceEngineCancelRender(true);
		try {
			// Overall deadline: at least five minutes, and six times the
			// span plus five minutes when the span is known -- the engine
			// renders offline far faster than realtime, so this is slack
			// for a heavy graph, not a progress estimate.
			var budget_ms = 300 * 1000;
			if (isFinite(span) && span > 0) {
				budget_ms = Math.max(budget_ms, (span * 6 + 300) * 1000);
			}
			var deadline = Date.now() + budget_ms;
			while (true) {
				if (studioBounceEngineCancel || studioVideoBounceCancel) {
					await studioBounceEngineAbort(job, path);
					var cancelled = new Error(studioBounceText('Bounce cancelled.'));
					cancelled.cancelled = true;
					throw cancelled;
				}
				if (Date.now() > deadline) {
					await studioBounceEngineAbort(job, path);
					return null;
				}
				var status = await studioBounceEnginePost('bounce_status', { job: job, path: path });
				if (!status || status.ok !== 1 || status.fallback) { return null; }
				if (status.state === 'done') {
					if (!status.src) { return null; }
					return status;
				}
				if (status.state !== 'running') { return null; }
				await studioVideoBounceWait(1000);
			}
		}
		finally {
			studioBounceEnginePending = null;
			studioBounceEngineCancelRender(false);
		}
	}
	catch (e) {
		if (e && e.cancelled) { throw e; }
		return null;
	}
}

// Narrow a transport song to a set of channels: only clips (and synth
// clips) whose optional `channel` is in the set ride; a clip with no
// channel is summed straight to the master in the engine, so it is not
// on any selected channel and drops here. `normalize` is the bounce's
// alone: a bounced take replays through the channel fader, so its clip
// gain/pan reset to unity/centre instead of being baked in twice. An
// export is final audio, so its caller passes false and the plan's
// gain/pan/inserts ride exactly as the browser graph applies them.
function studioBounceEngineFilterSong(song, channels, normalize) {
	var keep = {};
	(channels || []).forEach(function (ch) {
		var n = Number(ch);
		if (isFinite(n)) { keep[n] = true; }
	});
	song.clips = (song.clips || []).filter(function (clip) {
		return clip && !!keep[Number(clip.channel)];
	});
	if (normalize) {
		song.clips.forEach(function (clip) { clip.gain = 1; clip.pan = 0; });
	}
	if (song.synth_clips && Array.isArray(song.synth_clips.clips)) {
		song.synth_clips.clips = song.synth_clips.clips.filter(function (clip) {
			return clip && !!keep[Number(clip.channel)];
		});
		if (normalize) {
			song.synth_clips.clips.forEach(function (clip) { clip.gain = 1; });
		}
	}
	return song;
}

// The song builder for one channel of a selection bounce: only that
// channel's clips (and its synth clips) ride, through the same Out inserts
// the clip plan arms, with no drums, sends or master rack -- the browser
// span prints one channel through its own chain onto the destination. A
// printed take plays back through the print bus at the channel fader and
// pan, so those stay at unity/centre here instead of being baked in twice,
// and the click stays out of a printed channel take. With no builder the
// engine render is the full monitored mix, for a whole-song bounce.
function studioBounceEngineChannelSong(ch) {
	return function (song) {
		studioBounceEngineFilterSong(song, [ch], true);
		song.gain = 0;
		delete song.drums;
		delete song.sends;
		delete song.master;
		delete song.master_values;
		return song;
	};
}

// The song builder for a selection export: only the selected channels'
// clips ride, at the plan's gain/pan/inserts (no bounce normalisation --
// the file is final). The browser selection graph has no sends, drums
// kit, synth voices or click, so those all drop here; a stream clip (a
// live-decoded take the engine bounce refuses wholesale) drops too,
// matching the browser export's skip of video takes. The mastering rack
// rides exactly when the export's master box is on, the same choice the
// browser graph makes; the server's `master` field only records it.
function studioBounceEngineSelectionSong(channels, includeMaster) {
	return function (song) {
		studioBounceEngineFilterSong(song, channels, false);
		song.clips = song.clips.filter(function (clip) { return clip && !clip.stream; });
		delete song.synth_clips;
		delete song.drums;
		delete song.sends;
		song.gain = 0;
		if (!includeMaster) {
			delete song.master;
			delete song.master_values;
		}
		return song;
	};
}

// Print one take through its channel's Out chain. The take stays where it is;
// its source is replaced by the rendered WAV and it is marked printed so the
// dry playback path stops applying the pedals to it. This single-take bounce
// stays in the browser: it prints only this take, in place, keeping its slot
// and in-point, which is not a transport song -- the engine bounce renders a
// span of the song, so it serves the selection bounce below instead.
async function studioBounceTake(ch, take) {
	if (!take || take.status == 'recording') { return false; }
	if (take.encoding && String(take.encoding).indexOf('video') !== -1) {
		studioBounceStatus(studioBounceText('A video take has no pedal chain to print.'));
		return false;
	}
	if (take.printed) {
		studioBounceStatus(studioBounceText('This take is already printed through its pedals.'));
		return false;
	}
	var c = studioChannelEngine(ch);
	if (!c || !c.outInserts || !c.outInserts.length) {
		studioBounceStatus(studioBounceText('There is no pedal chain to print on this track.'));
		return false;
	}
	studioBounceStatus(studioBounceText('Printing the pedal chain\u2026'));
	try {
		var buffer = await studioBounceDecode(take);
		if (!buffer) { throw new Error('the take has no audio'); }
		var offset = Math.max(0, studioBounceNumber(take.offset, 0));
		var span = studioBounceNumber(take.duration, 0);
		if (!(span > 0)) { span = Math.max(0, (buffer.duration || 0) - offset); }
		if (!(span > 0)) { throw new Error('the take has no length'); }
		if (!(offset < (buffer.duration || 0))) { throw new Error('the take has no audio'); }

		var rate = studioBounceRate();
		var frames = Math.max(1, Math.ceil(span * rate));
		var off = new OfflineAudioContext(2, frames, rate);
		var chain = studioBounceChain(off, c);
		chain.output.connect(off.destination);
		var src = off.createBufferSource();
		src.buffer = buffer;
		src.connect(chain.input);
		src.start(0, offset, span);
		var rendered = await off.startRendering();
		var data = studioBufferToWav(rendered);

		// Replace in place: the slot, its length and its loop flag stay; the
		// audio is now the printed WAV, so it gets no server uuid and no URL.
		take.offset = 0;
		take.buffer = rendered;
		take.data = data;
		take.src = null;
		take.uuid = null;
		take.encoding = 'audio/wav';
		take.printed = true;
		// The engine and the canvas cache the old audio by file and by waveform;
		// the printed take is a different file, so none of those may survive.
		delete take.engine_file;
		delete take.engine_key;
		delete take.engine_failed;
		delete take.engine_staging;
		take.waveform = null;
		take.waveformL = null;
		take.waveformR = null;
		// The hidden element may still hold the old URL; the scheduler uses the
		// decoded buffer, so dropping the attribute is enough to let it go.
		if (take.track) { try { take.track.removeAttribute('src'); } catch (e) {} }

		studioReindexTakes(ch);
		studioSaver();
		studioTakesChanged();
		studioDrawChannel(ch);
		studioBounceStatus(studioBounceText('Printed the pedal chain into the take.'));
		return true;
	}
	catch (error) {
		studioBounceStatus(studioBounceText('The bounce failed.') + ' ' + ((error && error.message) ? error.message : ''));
		return false;
	}
}

// ---- video bounce ----------------------------------------------------------
// A video take has no audio pedal chain to print, so its bounce is two halves:
// the browser prints the take's own audio through its track's Out pedals, and
// the engine draws the take through its track's video board while it records the
// span. The manager muxes the two into one take. The engine recording is an
// intermediate file: it is kept out of the source list and never becomes a take
// on its own.

var studioVideoBounceBusy = false;
var studioVideoBounceCancel = false;
var studioVideoBounceActive = false;
var studioVideoBouncePhase = '';
var studioVideoBounceRemaining = null;

function studioVideoBounceIsVideo(take) {
	return !!(take && take.encoding && String(take.encoding).indexOf('video') !== -1);
}

function studioVideoBounceRestoreStatus(previous) {
	studioBounceStatus(previous || '');
}

// The take's file as the manager can read it. A browser-only blob cannot be
// extracted, so it is refused before anything is started.
function studioVideoBounceSrc(take) {
	var src = String((take && take.src) || '');
	if (!src || /^blob:/i.test(src) || /^data:/i.test(src)) { return ''; }
	return src;
}

function studioVideoBounceWait(ms) {
	if (typeof studioSleep === 'function') { return studioSleep(ms); }
	return new Promise(function (resolve) { setTimeout(resolve, ms); });
}

// The engine is up when the manager accepted the plan, the start was sent and
// a frame has actually been painted. A file source probes and opens before its
// first frame, so waiting on the socket alone would seek into a worker that has
// not applied the plan yet.
async function studioVideoBounceEngineReady(ms) {
	var deadline = Date.now() + (ms || 10000);
	while (Date.now() < deadline) {
		if (studioVideoEngineRunning && !studioVideoEnginePlanPending
			&& studioVideoEngineFrames > 0
			&& studioVideoEngineSocket && studioVideoEngineSocket.readyState === 1) { return true; }
		if (!studioVideoEngineRunning && !studioVideoEngineSocket) { return false; }
		await studioVideoBounceWait(100);
	}
	return false;
}

// Wait for the engine to paint a frame after the seek. A seek to the current
// position paints none, so a timeout is a pass, not a failure: the frame on
// screen is already where the record must start.
async function studioVideoBounceFrames(before, ms) {
	var deadline = Date.now() + (ms || 3000);
	while (Date.now() < deadline) {
		if (studioVideoEngineFrames > before) { return true; }
		await studioVideoBounceWait(30);
	}
	return false;
}

function studioVideoBounceRecord(on) {
	return new Promise(function (resolve, reject) {
		var done = false;
		var finish = function (fn, value) {
			if (done) { return; }
			done = true;
			clearTimeout(timer);
			fn(value);
		};
		// A socket that closes mid-request clears the FIFO without answering;
		// this timer is what keeps the bounce from waiting forever.
		var timer = setTimeout(function () {
			finish(reject, new Error('the video engine did not answer the record request'));
		}, 10000);
		var queued = studioVideoEngineRecord(on, {
			ok: function (reply) { finish(resolve, reply || {}); },
			fail: function (why) { finish(reject, new Error(why || 'the video engine refused to record')); }
		});
		if (!queued) { finish(reject, new Error('the video engine is not ready to record')); }
	});
}

// Pull one video file's audio as a decoded buffer. Optional start/duration are
// source seconds, so a montage segment extracts only the clip it needs.
async function studioVideoBounceExtract(src, ch, start, duration) {
	var body = new URLSearchParams();
	body.append('action', 'extract');
	body.append('src', src);
	body.append('channel', String(ch));
	var from = studioBounceNumber(start, NaN);
	var span = studioBounceNumber(duration, NaN);
	if (isFinite(from) && from > 0) { body.append('start', String(from)); }
	if (isFinite(span) && span > 0) { body.append('duration', String(span)); }
	var response = await fetch('/manager/studio/take', {
		method: 'POST',
		headers: { 'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8' },
		body: body.toString()
	});
	var type = String(response.headers.get('content-type') || '');
	if (!response.ok || /json/i.test(type)) {
		var answer = null;
		try { answer = await response.json(); } catch (e) { answer = null; }
		throw new Error((answer && answer.error) || ('the server answered ' + (response.status || '?')));
	}
	var bytes = await response.arrayBuffer();
	var rate = studioBounceRate();
	var decoder = new OfflineAudioContext(2, 1, rate);
	return await decoder.decodeAudioData(bytes);
}

// Send one silent video and the printed WAV to the manager, which muxes them
// into a new take. `videoTemp` deletes the input after the mux (an engine
// recording or a montage temp).
async function studioVideoBounceMux(ch, videoSrc, wav, sourceStart, span, videoTemp) {
	var form = new FormData();
	form.append('action', 'bounce_video');
	form.append('channel', String(ch));
	form.append('video', videoSrc);
	if (videoTemp) { form.append('video_temp', '1'); }
	form.append('audio', wav, 'bounce.wav');
	form.append('start', String(sourceStart));
	form.append('duration', String(span));
	var mux = await fetch('/manager/studio/take', { method: 'POST', body: form });
	var result = null;
	try { result = await mux.json(); } catch (e) { result = null; }
	if (!mux.ok || !result || result.ok !== 1) {
		throw new Error((result && result.error) || ('the server answered ' + (mux.status || '?')));
	}
	return result;
}

// Montage already-normalized take files (and black gaps) into one temp video.
// The manager trims, scales and joins them; the caller owns the temp.
async function studioVideoBounceMontage(ch, segments) {
	var form = new FormData();
	form.append('action', 'montage');
	form.append('channel', String(ch));
	form.append('segments', JSON.stringify(segments));
	var response = await fetch('/manager/studio/take', { method: 'POST', body: form });
	var montage = null;
	try { montage = await response.json(); } catch (e) { montage = null; }
	if (!response.ok || !montage || montage.ok !== 1 || !montage.src) {
		throw new Error((montage && montage.error) || ('the server answered ' + (response.status || '?')));
	}
	return String(montage.src);
}

// Join normalized run videos without re-encoding; the manager copies the
// picture stream and the caller owns the returned temp.
async function studioVideoBounceConcat(clips) {
	var form = new FormData();
	form.append('action', 'concat');
	form.append('clips', JSON.stringify(clips));
	var response = await fetch('/manager/studio/take', { method: 'POST', body: form });
	var joined = null;
	try { joined = await response.json(); } catch (e) { joined = null; }
	if (!response.ok || !joined || joined.ok !== 1 || !joined.src) {
		throw new Error((joined && joined.error) || ('the server answered ' + (response.status || '?')));
	}
	return String(joined.src);
}

// Draw `span` seconds from `sourceStart` of `src` through the video board and
// record it silently. Returns the recorded take's file; the caller owns (and
// deletes) that temp. The channel picks the board the raw picture is graded by.
async function studioVideoBounceRecordVideo(src, sourceStart, span, ch, etaAfter) {
	if (studioVideoEngineRunning) { studioVideoEngineStop(); }
	if (!studioVideoEngineStart({ kind: 'take', src: src, ch: Number(ch) }, {})) {
		throw new Error('the video engine is not available here');
	}
	if (!(await studioVideoBounceEngineReady(10000))) {
		throw new Error('the video engine did not start');
	}
	studioVideoBounceCheckCancel();
	var framesBefore = studioVideoEngineFrames;
	if (!studioVideoEngineSeek(sourceStart)) {
		throw new Error('the video engine could not seek to the clip');
	}
	await studioVideoBounceFrames(framesBefore, 5000);
	studioVideoBounceCheckCancel();
	// Freeze on the seeked frame, arm the record, then resume. The first
	// recorded frame is the paused one, so the picture starts at the same
	// point as the printed audio instead of a frame or two later.
	var paused = studioVideoEnginePause(true);
	if (paused) { await studioVideoBounceWait(120); }
	studioVideoEngineClockClear();
	studioVideoEngineSilentRecording = true;
	var started = await studioVideoBounceRecord(true);
	if (paused && !studioVideoEnginePause(false)) {
		throw new Error('the video engine could not resume');
	}
	var recordedSrc = String(started.src || studioVideoEngineRecordingSrc || '');
	if (!recordedSrc) { throw new Error('the video engine recorded no file'); }
	// The record itself is real time: show an ETA that includes the raw runs
	// still to come, and stop early when Cancel was pressed.
	var until = Date.now() + Math.max(0, span) * 1000 + 500;
	while (Date.now() < until && !studioVideoBounceCancel) {
		studioVideoBounceRemaining = ((until - Date.now()) / 1000) + (etaAfter || 0);
		studioVideoBounceRenderStatus();
		await studioVideoBounceWait(200);
	}
	var cancelled = studioVideoBounceCancel;
	var stopped = await studioVideoBounceRecord(false);
	recordedSrc = String(stopped.src || recordedSrc);
	// The manager closes the file just after the stop reply.
	await studioVideoBounceWait(500);
	if (cancelled) {
		studioVideoEngineStop();
		studioVideoEngineSilentRecording = false;
		await studioVideoBounceCleanup(recordedSrc);
		studioVideoBounceCheckCancel();
	}
	studioVideoEngineStop();
	studioVideoEngineSilentRecording = false;
	return recordedSrc;
}

// Record the take through the board, then mux the printed WAV onto it.
async function studioVideoBounceRender(ch, src, sourceStart, span, wav, etaAfter) {
	var recordedSrc = await studioVideoBounceRecordVideo(src, sourceStart, span, ch, etaAfter);
	return await studioVideoBounceMux(ch, recordedSrc, wav, sourceStart, span, true);
}

// Replace the takes in [clipStart, clipStart + span] with the one muxed take.
// A range bounce includes the track's audio takes, so it clears them too; a
// single clip bounce does not, so it leaves them untouched.
function studioVideoBounceStore(ch, clipStart, span, result, clearAll) {
	var m = mixer[ch];
	if (!m) { throw new Error('the track is gone'); }
	studioBounceClearSpan(ch, clipStart, clipStart + span, !clearAll, !!clearAll);
	if (!m.media) { m.media = {}; }
	if (!m.media.out) { m.media.out = []; }
	var el = document.createElement('video');
	el.className = 'studio_video';
	el.style.display = 'none';
	el.preload = 'auto';
	studioDom('#studio_track_container').append(el);
	m.media.out.push({
		uuid: null,
		startTime: clipStart,
		offset: 0,
		duration: span,
		status: 'stop',
		loop: false,
		encoding: 'video/webm',
		src: result.src,
		video_printed: true,
		name: studioBounceText('Bounced video'),
		track: el
	});
	mixer['time']['duration'] = Math.max(mixer['time']['duration'] || 0, clipStart + (result.duration || span));
	studioReindexTakes(ch);
	studioSaver();
	studioTakesChanged();
	studioDrawChannel(ch);
	studioDrawTracks();
	studioBounceStatus(studioBounceText('Bounced the video section.'));
}

// Remove a montage temp file. A stale temp is harmless, so a failure is not
// allowed to fail the bounce that already succeeded.
async function studioVideoBounceCleanup(src) {
	if (!src) { return; }
	try {
		var body = new URLSearchParams();
		body.append('action', 'cleanup');
		body.append('src', src);
		await fetch('/manager/studio/take', {
			method: 'POST',
			headers: { 'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8' },
			body: body.toString()
		});
	}
	catch (e) {}
}

// Print [start, end] of one video take: the audio through the Out chain, the
// picture through the video board, then muxed by the manager into one take.
async function studioVideoBounceTake(ch, take, start, end) {
	var label = studioDom('#studio_selection_label');
	if (!label.length) { label = studioDom('#studio_export_state'); }
	var prior = label.length ? label.text() : '';
	if (studioVideoBounceBusy) {
		studioBounceStatus(studioBounceText('A video bounce is already running.'));
		return false;
	}
	if (!take || take.status == 'recording') { return false; }
	if (!studioVideoBounceIsVideo(take)) {
		studioBounceStatus(studioBounceText('That take is not a video take.'));
		return false;
	}
	if (take.video_printed) {
		studioBounceStatus(studioBounceText('This video take is already printed through its board.'));
		return false;
	}
	var src = studioVideoBounceSrc(take);
	if (!src) {
		studioBounceStatus(studioBounceText('This video take is only in this browser; save or import it as a server file first.'));
		return false;
	}
	// The range must be a real, finite span; the clip keeps it inside the take.
	var takeStart = Math.max(0, studioBounceNumber(take.startTime, 0));
	var takeSpan = studioBounceNumber(take.duration, 0);
	var from = studioBounceNumber(start, NaN);
	var to = studioBounceNumber(end, NaN);
	if (!(takeSpan > 0) || !isFinite(from) || !isFinite(to) || !(to > from)) {
		studioBounceStatus(studioBounceText('Pick a range inside the video take.'));
		return false;
	}
	var clipStart = Math.max(from, takeStart);
	var clipEnd = Math.min(to, takeStart + takeSpan);
	if (!(clipEnd > clipStart)) {
		studioBounceStatus(studioBounceText('The range is outside the video take.'));
		return false;
	}
	var span = clipEnd - clipStart;
	// Where the clipped span starts inside the take's own file.
	var sourceStart = studioBounceNumber(take.offset, 0) + (clipStart - takeStart);

	studioVideoBounceBusy = true;
	studioVideoBounceBusyRender(true);
	studioVideoBounceProgress(5, studioBounceText('Bouncing the video section\u2026'), span);
	try {
		var decoded = await studioVideoBounceExtract(src, ch);

		// Print the same span through this track's Out chain. The synthetic
		// take places the decoded take at its own timeline slot and in-point.
		var rate = studioBounceRate();
		var off = new OfflineAudioContext(2, Math.max(1, Math.ceil(span * rate)), rate);
		var chain = studioBounceChain(off, studioChannelEngine(ch));
		chain.output.connect(off.destination);
		var synthetic = {
			buffer: decoded,
			startTime: takeStart,
			offset: Math.max(0, studioBounceNumber(take.offset, 0)),
			duration: takeSpan
		};
		studioBounceSchedule(off, chain.input, synthetic, decoded, clipStart, clipEnd);
		var rendered = await off.startRendering();
		var wav = studioBufferToWav(rendered);
		studioVideoBounceCheckCancel();

		studioVideoBounceProgress(50, studioBounceText('Recording the picture\u2026'), span);
		var result = await studioVideoBounceRender(ch, src, sourceStart, span, wav, 0);
		await studioVideoBounceAfterMux(result);
		studioVideoBounceProgress(90, studioBounceText('Finishing the take\u2026'), 0);
		studioVideoBounceStore(ch, clipStart, span, result, false);
		studioVideoBounceProgressDone(studioBounceText('Bounced the video section.'));
		return true;
	}
	catch (error) {
		if (studioVideoEngineRunning) { studioVideoEngineStop(); }
		studioVideoEngineSilentRecording = false;
		// Put back whatever the bar said before this attempt; a failure must not
		// leave "Bouncing..." on screen forever.
		studioVideoBounceRestoreStatus(prior);
		if (error && error.cancelled) {
			var cancelText = studioBounceText('Bounce cancelled.');
			studioBounceStatus(cancelText);
			studioVideoBounceProgressFail(cancelText);
			return false;
		}
		var why = (error && error.message) ? error.message : '';
		var failText = studioBounceText('The video bounce failed.') + (why ? ' ' + why : '');
		studioBounceStatus(failText);
		studioVideoBounceProgressFail(failText);
		return false;
	}
	finally {
		studioVideoBounceBusyRender(false);
		studioVideoBounceBusy = false;
	}
}

// Print [start, end] across every video take on the channel. The manager
// trims, scales and concatenates the takes into temp videos (with black gaps
// where no take covers the range); the browser prints the matching audio and
// records each raw run, then joins printed and recorded runs without a second
// encode.
async function studioVideoBounceRange(ch, start, end) {
	var label = studioDom('#studio_selection_label');
	if (!label.length) { label = studioDom('#studio_export_state'); }
	var prior = label.length ? label.text() : '';
	if (studioVideoBounceBusy) {
		studioBounceStatus(studioBounceText('A video bounce is already running.'));
		return false;
	}
	var from = Math.max(0, studioBounceNumber(start, 0));
	var to = studioBounceNumber(end, from);
	if (!(to > from)) {
		studioBounceStatus(studioBounceText('Pick a range inside the video takes.'));
		return false;
	}
	var takes = studioChannelTakes(ch).filter(function (take) {
		return take && take.status != 'recording' && studioVideoBounceIsVideo(take)
			&& studioBounceTakeOverlaps(take, from, to);
	});
	if (!takes.length) {
		studioBounceStatus(studioBounceText('There is no video take on this track in the range.'));
		return false;
	}
	takes.sort(function (a, b) {
		return studioBounceNumber(a && a.startTime, 0) - studioBounceNumber(b && b.startTime, 0);
	});
	for (var t = 0; t < takes.length; t++) {
		if (!studioVideoBounceSrc(takes[t])) {
			studioBounceStatus(studioBounceText('This video take is only in this browser; save or import it as a server file first.'));
			return false;
		}
	}
	var printedCount = 0;
	takes.forEach(function (take) { if (take.video_printed) { printedCount++; } });
	var allPrinted = printedCount === takes.length && takes.length > 0;
	var mixed = printedCount > 0 && printedCount < takes.length;
	// The track's audio takes in the range are part of the bounce too: they are
	// mixed into the new take's sound, so the picture is black where only audio
	// plays. A printed audio take is already wet; a raw one takes the Out chain.
	var audioTakes = studioChannelTakes(ch).filter(function (take) {
		return take && take.status != 'recording' && !take.note_clip && !studioVideoBounceIsVideo(take)
			&& studioBounceTakeOverlaps(take, from, to);
	});

	// Walk the range in take order. A cursor marks the end of what a montage
	// segment already covers, so overlapping takes are never repeated and every
	// uncovered second becomes a black gap.
	var segments = [];
	var pieces = [];
	var cursor = from;
	takes.forEach(function (take) {
		var ts = Math.max(0, studioBounceNumber(take.startTime, 0));
		var takeSpan = studioBounceNumber(take.duration, 0);
		if (!(takeSpan > 0)) {
			takeSpan = (take.buffer && take.buffer.duration)
				? Math.max(0, take.buffer.duration - Math.max(0, studioBounceNumber(take.offset, 0)))
				: 0;
		}
		if (!(takeSpan > 0)) { return; }
		var clipStart = Math.max(cursor, ts, from);
		var clipEnd = Math.min(ts + takeSpan, to);
		if (!(clipEnd > clipStart)) { return; }
		if (clipStart > cursor + 1e-6) { segments.push({ gap: clipStart - cursor }); }
		var src = studioVideoBounceSrc(take);
		var segStart = Math.max(0, studioBounceNumber(take.offset, 0) + (clipStart - ts));
		var segSpan = clipEnd - clipStart;
		segments.push({ src: src, start: segStart, duration: segSpan, printed: !!take.video_printed });
		pieces.push({ src: src, start: segStart, duration: segSpan, at: clipStart, printed: !!take.video_printed });
		cursor = clipEnd;
	});
	if (cursor < to - 1e-6) { segments.push({ gap: to - cursor }); }
	if (!segments.length) {
		studioBounceStatus(studioBounceText('There is no video take on this track in the range.'));
		return false;
	}

	var span = to - from;
	studioVideoBounceBusy = true;
	studioVideoBounceBusyRender(true);
	studioVideoBounceProgress(2, studioBounceText('Bouncing the video section\u2026'), allPrinted ? 2 : span + 2);
	var montageSrc = '';
	var runVideos = [];
	var temps = [];
	var concatSrc = '';
	var cleaned = false;
	try {
		// Each take's audio, clipped to the part the montage uses. A take with
		// no audio leaves its video in place and contributes silence.
		var rate = studioBounceRate();
		var off = new OfflineAudioContext(2, Math.max(1, Math.ceil(span * rate)), rate);
		// Printed audio is already final and goes straight out; raw audio is
		// rendered through the Out chain. One chain serves the whole range, so
		// each synthetic take chooses its own destination below.
		var audioRaw = audioTakes.some(function (take) { return !take.printed; });
		var anyRaw = pieces.some(function (piece) { return !piece.printed; }) || audioRaw;
		var chain = null;
		if (anyRaw) {
			chain = studioBounceChain(off, studioChannelEngine(ch));
			chain.output.connect(off.destination);
		}
		for (var i = 0; i < pieces.length; i++) {
			var decoded = null;
			try {
				decoded = await studioVideoBounceExtract(pieces[i].src, ch, pieces[i].start, pieces[i].duration);
			}
			catch (e) { decoded = null; }
			if (!decoded) { continue; }
			var synthetic = {
				buffer: decoded,
				startTime: pieces[i].at,
				offset: 0,
				duration: pieces[i].duration
			};
			studioBounceSchedule(off, pieces[i].printed ? off.destination : chain.input, synthetic, decoded, from, to);
		}
		// The audio takes that share the range are mixed into the same render.
		for (var a = 0; a < audioTakes.length; a++) {
			var audioBuffer = null;
			try { audioBuffer = await studioBounceDecode(audioTakes[a]); }
			catch (e) { audioBuffer = null; }
			if (!audioBuffer) { continue; }
			studioBounceSchedule(off, audioTakes[a].printed ? off.destination : chain.input, audioTakes[a], audioBuffer, from, to);
		}
		var rendered = await off.startRendering();
		var wav = studioBufferToWav(rendered);
		studioVideoBounceCheckCancel();
		studioVideoBounceProgress(20, studioBounceText('Rendered the audio; building the picture\u2026'), allPrinted ? 2 : span);

		// A printed range is concatenated and muxed as it is; the board and the
		// Out chain must not run a second time.
		if (allPrinted) {
			studioVideoBounceProgress(35, studioBounceText('Joining the printed picture\u2026'), 2);
			montageSrc = await studioVideoBounceMontage(ch, segments);
			temps.push(montageSrc);
			studioVideoBounceCheckCancel();
			studioVideoBounceProgress(80, studioBounceText('Muxing the printed audio\u2026'), 1);
			var printedResult = await studioVideoBounceMux(ch, montageSrc, wav, 0, span, true);
			await studioVideoBounceAfterMux(printedResult);
			cleaned = true;
			studioVideoBounceStore(ch, from, span, printedResult, true);
			studioVideoBounceProgressDone(studioBounceText('Bounced the video section.'));
			return true;
		}
		// An all-raw range is recorded from zero through the track's board, then
		// muxed with the rendered audio.
		if (!mixed) {
			studioVideoBounceProgress(35, studioBounceText('Building the picture\u2026'), span);
			montageSrc = await studioVideoBounceMontage(ch, segments);
			temps.push(montageSrc);
			studioVideoBounceCheckCancel();
			studioVideoBounceProgress(50, studioBounceText('Recording the picture\u2026'), span);
			var result = await studioVideoBounceRender(ch, montageSrc, 0, span, wav, 0);
			await studioVideoBounceAfterMux(result);
			await studioVideoBounceCleanup(montageSrc);
			cleaned = true;
			studioVideoBounceProgress(90, studioBounceText('Finishing the take\u2026'), 0);
			studioVideoBounceStore(ch, from, span, result, true);
			studioVideoBounceProgressDone(studioBounceText('Bounced the video section.'));
			return true;
		}

		// A mixed range is printed in runs of the same state. Each run becomes
		// its own video (a raw run is recorded through the board), then the run
		// videos are concatenated without a second encode. A gap stays with the
		// run it touches: leading gaps join the first run, trailing gaps the
		// last.
		var runs = [];
		var leading = [];
		var current = null;
		segments.forEach(function (segment) {
			if (segment.gap != null) {
				if (!current) { leading.push(segment); return; }
				current.segments.push(segment);
				current.span += segment.gap;
				return;
			}
			var printed = !!segment.printed;
			if (!current) {
				current = { printed: printed, segments: leading.slice(), span: 0 };
				leading.forEach(function (gap) { current.span += gap.gap; });
				leading = [];
				runs.push(current);
			}
			else if (current.printed !== printed) {
				current = { printed: printed, segments: [], span: 0 };
				runs.push(current);
			}
			current.segments.push(segment);
			current.span += segment.duration;
		});
		for (var r = 0; r < runs.length; r++) {
			var run = runs[r];
			var rawAfter = 0;
			for (var q = r + 1; q < runs.length; q++) { if (!runs[q].printed) { rawAfter += runs[q].span; } }
			var runText = (run.printed ? studioBounceText('Joining printed run') : studioBounceText('Recording raw run'))
				+ ' ' + (r + 1) + ' / ' + runs.length;
			studioVideoBounceProgress(20 + (45 * (r + 1) / runs.length), runText, run.printed ? rawAfter : run.span + rawAfter);
			var runSrc = await studioVideoBounceMontage(ch, run.segments);
			temps.push(runSrc);
			studioVideoBounceCheckCancel();
			// A raw run is graded through the board and recorded; a printed run
			// already carries its own chain in the pixels.
			var runVideo = runSrc;
			if (!run.printed) {
				runVideo = await studioVideoBounceRecordVideo(runSrc, 0, run.span, ch, rawAfter);
				await studioVideoBounceCleanup(runSrc);
			}
			runVideos.push(runVideo);
		}
		studioVideoBounceProgress(72, studioBounceText('Joining the runs\u2026'), 1);
		concatSrc = await studioVideoBounceConcat(runVideos);
		studioVideoBounceCheckCancel();
		studioVideoBounceProgress(88, studioBounceText('Muxing the printed audio\u2026'), 1);
		var mixedResult = await studioVideoBounceMux(ch, concatSrc, wav, 0, span, true);
		await studioVideoBounceAfterMux(mixedResult);
		concatSrc = '';
		// The run videos and montage temps are no longer needed now that the
		// concat is muxed; a stale temp must not fail a finished bounce.
		for (var c = 0; c < runVideos.length; c++) { await studioVideoBounceCleanup(runVideos[c]); }
		for (var m = 0; m < temps.length; m++) { await studioVideoBounceCleanup(temps[m]); }
		cleaned = true;
		studioVideoBounceStore(ch, from, span, mixedResult, true);
		studioVideoBounceProgressDone(studioBounceText('Bounced the video section.'));
		return true;
	}
	catch (error) {
		if (studioVideoEngineRunning) { studioVideoEngineStop(); }
		studioVideoEngineSilentRecording = false;
		studioVideoBounceRestoreStatus(prior);
		if (error && error.cancelled) {
			var cancelText = studioBounceText('Bounce cancelled.');
			studioBounceStatus(cancelText);
			studioVideoBounceProgressFail(cancelText);
			return false;
		}
		var why = (error && error.message) ? error.message : '';
		var failText = studioBounceText('The video bounce failed.') + (why ? ' ' + why : '');
		studioBounceStatus(failText);
		studioVideoBounceProgressFail(failText);
		return false;
	}
	finally {
		studioVideoBounceBusyRender(false);
		if (!cleaned) {
			if (concatSrc) { await studioVideoBounceCleanup(concatSrc); }
			for (var c2 = 0; c2 < runVideos.length; c2++) { await studioVideoBounceCleanup(runVideos[c2]); }
			for (var m2 = 0; m2 < temps.length; m2++) { await studioVideoBounceCleanup(temps[m2]); }
		}
		studioVideoBounceBusy = false;
	}
}


// Bounce only the video takes in a selection, one track at a time. The mixed
// printed/raw policy lives in studioVideoBounceRange; this is the video-only
// door, so a selection that also has audio tracks does not bounce their audio.
async function studioVideoBounceSelection(sel) {
	if (!sel || !sel.channels || !(sel.end - sel.start > 0.01)) {
		studioBounceStatus(studioBounceText('Pick a range with a video take first.'));
		return false;
	}
	var jobs = Object.keys(sel.channels).filter(function (ch) {
		if (!/^[0-9]+$/.test(String(ch)) || !sel.channels[ch]) { return false; }
		return studioChannelTakes(ch).some(function (take) {
			return take && take.status != 'recording' && studioVideoBounceIsVideo(take)
				&& studioBounceTakeOverlaps(take, sel.start, sel.end);
		});
	});
	if (!jobs.length) {
		studioBounceStatus(studioBounceText('There is no video take in the selected range.'));
		return false;
	}
	var bounced = 0;
	for (var i = 0; i < jobs.length; i++) {
		if (studioVideoBounceCancel) { break; }
		if (await studioVideoBounceRange(jobs[i], sel.start, sel.end)) { bounced++; }
	}
	return bounced > 0;
}

// Cut every take that straddles the range boundary, then drop the takes that
// are wholly inside it, so one new printed take can stand in their place.
function studioBounceClearSpan(ch, start, end, videoOnly, mediaOnly) {
	var guard = 0;
	while (guard++ < 64) {
		var hit = null;
		var list = studioChannelTakes(ch);
		for (var i = 0; i < list.length; i++) {
			var take = list[i];
			if (!take || take.status == 'recording') { continue; }
			if (mediaOnly && take.note_clip) { continue; }
			if (videoOnly && !studioVideoBounceIsVideo(take)) { continue; }
			var a = studioBounceNumber(take.startTime, 0);
			var b = a + studioBounceNumber(take.duration, 0);
			if (a < start - 1e-6 && b > start + 1e-6) { hit = { take: take, at: start }; break; }
			if (a < end - 1e-6 && b > end + 1e-6) { hit = { take: take, at: end }; break; }
		}
		if (!hit) { break; }
		if (!studioSplitTake(ch, hit.take, hit.at)) { break; }
	}
	studioChannelTakes(ch).forEach(function (take) {
		if (!take || take.status == 'recording') { return; }
		if (mediaOnly && take.note_clip) { return; }
		if (videoOnly && !studioVideoBounceIsVideo(take)) { return; }
		var a = studioBounceNumber(take.startTime, 0);
		var b = a + studioBounceNumber(take.duration, 0);
		if (a >= start - 1e-6 && b <= end + 1e-6) { studioRemoveTake(ch, take); }
	});
}

// Print a selected span on every named channel ({ ch: true }), replacing the
// takes it covers with one printed take per channel. The render happens before
// any editing: the render reads the takes as they were, and the edit then
// swaps in its result. Returns how many channels were bounced.
async function studioBounceSelection(start, end, channels) {
	var from = Math.max(0, studioBounceNumber(start, 0));
	var to = studioBounceNumber(end, from);
	if (!(to > from)) { return 0; }
	var map = channels || {};
	var keys = Object.keys(map).filter(function (ch) {
		return /^[0-9]+$/.test(String(ch)) && map[ch];
	});

	// Render first, while every take is still on the timeline.
	var renders = [];
	var videoJobs = [];
	var engine_cancelled = false;
	for (var i = 0; i < keys.length; i++) {
		var ch = keys[i];
		var c = studioChannelEngine(ch);
		var takes = studioChannelTakes(ch).filter(function (take) {
			return take && take.status != 'recording';
		});
		// One or more video takes are printed through the video board as a
		// montage; the rest of the channel's audio is left to a separate bounce.
		var videos = takes.filter(function (take) {
			return studioVideoBounceIsVideo(take) && studioBounceTakeOverlaps(take, from, to);
		});
		if (videos.length) { videoJobs.push({ ch: ch }); continue; }
		if (!c || !c.outInserts || !c.outInserts.length) { continue; }
		if (!takes.some(function (take) { return studioBounceTakeOverlaps(take, from, to); })) { continue; }
		try {
			// The engine renders this channel's span offline first; any
			// refusal, timeout or unavailable engine falls back to the
			// browser span render below, unchanged.
			var engine = await studioBounceEngineRender(from, to - from, studioBounceEngineChannelSong(ch));
			if (engine && engine.src) {
				renders.push({
					ch: ch, src: engine.src, path: engine.path || null,
					duration: engine.duration || (to - from), start: engine.start,
					buffer: null, data: null
				});
			}
			else {
				var rendered = await studioBounceSpan(c, takes, from, to);
				if (rendered) {
					renders.push({ ch: ch, buffer: rendered, data: studioBufferToWav(rendered) });
				}
			}
		}
		catch (e) {
			// A cancelled engine job stops the whole bounce: no browser
			// fallback render, and the renders gathered so far are dropped
			// below before anything is placed on the timeline.
			if (e && e.cancelled) { engine_cancelled = true; break; }
			continue;
		}
	}

	if (engine_cancelled) {
		studioBounceStatus(studioBounceText('Bounce cancelled.'));
		return 0;
	}
	if (!renders.length && !videoJobs.length) {
		studioBounceStatus(studioBounceText('There is no pedal chain to print on this track.'));
		return 0;
	}

	var bounced = 0;
	renders.forEach(function (render) {
		var ch = render.ch;
		var m = mixer[ch];
		if (!m) { return; }
		if (!m.media) { m.media = {}; }
		if (!m.media.out) { m.media.out = []; }

		studioBounceClearSpan(ch, from, to);

		var el = document.createElement('video');
		el.className = 'studio_video';
		el.style.display = 'none';
		el.preload = 'auto';
		studioDom('#studio_track_container').append(el);

		var printed = {
			uuid: null,
			startTime: from,
			offset: 0,
			duration: to - from,
			status: 'stop',
			src: render.src || null,
			encoding: 'audio/wav',
			loop: false,
			buffer: render.buffer || null,
			data: render.data || null,
			printed: true,
			track: el
		};
		if (render.path) { printed.serverPath = render.path; }
		m.media.out.push(printed);
		// An engine render is a server file with no decoded buffer yet; fetch
		// and decode it like a loaded take, so it plays and draws at once.
		if (render.src && typeof studioTakeRequestBuffer === 'function') {
			studioTakeRequestBuffer(printed);
		}
		mixer['time']['duration'] = Math.max(mixer['time']['duration'] || 0, printed.startTime + printed.duration);
		studioReindexTakes(ch);
		studioDrawChannel(ch);
		bounced++;
	});

	studioSaver();
	studioTakesChanged();
	studioDrawTracks();
	if (renders.length) { studioBounceStatus(studioBounceText('Printed the selection through the pedal chains.')); }
	// The video bounces edit their own span, so they run once the audio renders
	// have already read the takes as they were.
	for (var j = 0; j < videoJobs.length; j++) {
		if (await studioVideoBounceRange(videoJobs[j].ch, from, to)) { bounced++; }
	}
	return bounced;
}

// A part loaded alone by a focused harness has no studio.js window helpers.
// Fall back to the document so one window still works; in the bundle studio.js
// defines the window-scoped versions before any part runs.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

$(document).on('change', '#studio_latency_backend', function () { studioLatencyMeasure(); });

// The engine take panel beside the latency readout: two buttons and one knob
// per strip. The functions live in studio.js; these bind them to the markup.
$(document).on('click', '#studio_engine_start', function () { studioEngineStart(); });
$(document).on('click', '#studio_engine_stop', function () { studioEngineStop(); });
$(document).on('change', '#studio_engine_tracks', function () { studioEngineInputRows(); });
$(document).on('change', '.studio_engine_input_pick, .studio_engine_source_pick', function () {
	studioEngineInputSync();
	studioEngineSourceSync($(this).closest('.studio_engine_input_row'));
});
$(document).on('change', '.studio_engine_gain, .studio_engine_pan', function () {
	var name = $(this).hasClass('studio_engine_gain') ? 'gain' : 'pan';
	studioEngineParam($(this).attr('data-track'), name, $(this).val());
});

// The Listen control in the same panel: live monitoring, not a recording. The
// engine allows one capture at a time, so listening and a take exclude each
// other; its gain is a `param` addressed to `listen`.
$(document).on('click', '#studio_listen_toggle', function () { studioListenToggle(); });
$(document).on('change', '#studio_listen_input', function () {
	if (studioListenActive) { studioListenStart(); }
});
$(document).on('change', '#studio_listen_gain', function () { studioListenParam($(this).val()); });

// ---- the engine's output ---------------------------------------------------
// Sound owns the device choice and the supervisor restarts the engine on it.
// Studio shows the same choice here so the transport can say what the take is
// playing through without opening another window. `GET /manager/sound/plan`
// answers the device list, the saved choice and what the running engine has;
// `POST /manager/sound/device` is the same write Sound's picker makes.
function studioOutputValue(choice) {
	var value = (choice && choice.backend ? choice.backend : '') + '|'
		+ (choice && choice.device ? choice.device : '');
	if (choice && choice.backend === 'pipewire' && choice.card && choice.profile) {
		value += '|' + choice.card + '|' + choice.profile;
	}
	return (value === '|') ? '' : value;
}

// The device's name as the badge reads it. A picker entry is often
// `ALSA — Long card name`; the badge wants the card, not the backend prefix.
function studioOutputLabel() {
	var select = studioDom('#studio_output_device');
	if (!select.length) { return ''; }
	return String(select.find('option:selected').text() || '').replace(/^\s*(?:ALSA|PipeWire)\s*[\u2014-]\s*/, '');
}

function studioOutputLoad() {
	var select = studioDom('#studio_output_device');
	if (!select.length) { return; }
	$.ajax({
		url: '/manager/sound/plan',
		type: 'GET',
		dataType: 'json',
		cache: false,
		success: function (audio) {
			audio = audio || {};
			var devices = audio.devices || [];
			var saved = audio.engine_device || {};
			var running = audio.engine || {};
			select.empty();
			$.each(devices, function (i, device) {
				var value = device.id || ((device.backend || '') + '|' + (device.device || ''));
				if (!value || value === '|') { return; }
				select.append($('<option></option>').attr('value', value)
					.text(device.name || device.device || value));
			});
			// The saved choice is what Apply will use; a running engine that has a
			// different device is said so below. A device this machine no longer
			// offers still reads back rather than becoming the first row.
			var chosen = studioOutputValue(saved) || studioOutputValue(running);
			if (chosen) {
				select.val(chosen);
				if (select.val() !== chosen) {
					select.append($('<option></option>').attr('value', chosen).text(chosen));
					select.val(chosen);
				}
			}
			var note = '';
			if (saved.backend && running.backend
				&& (saved.backend !== running.backend || saved.device !== running.device)) {
				note = studioAudioLabel('The engine is on') + ' ' + (running.device || running.backend)
					+ '; ' + studioAudioLabel('apply to switch');
			}
			studioDom('#studio_output_note').text(note);
			studioAudioPathRender();
		},
		error: function () { studioDom('#studio_output_note').text(studioAudioLabel('the engine output could not be read')); }
	});
}

function studioOutputApply() {
	var parts = String(studioDom('#studio_output_device').val() || '').split('|');
	if (parts.length < 2 || !parts[0] || !parts[1]) { return; }
	var data = { backend: parts[0], device: parts[1] };
	if (parts.length >= 4 && parts[2] && parts[3]) { data.card = parts[2]; data.profile = parts[3]; }
	$.ajax({
		url: '/manager/sound/device',
		type: 'POST',
		data: data,
		dataType: 'json',
		success: function (result) {
			result = result || {};
			if (!result.ok) {
				studioDom('#studio_output_note').text(result.error || studioAudioLabel('the engine output could not be saved'));
				return;
			}
			studioDom('#studio_output_note').text(studioAudioLabel('Output saved; the engine is restarting'));
			setTimeout(studioOutputLoad, 1500);
		},
		error: function () { studioDom('#studio_output_note').text(studioAudioLabel('the engine output could not be saved')); }
	});
}

$(document).on('change', '#studio_output_device', function () { studioAudioPathRender(); });
$(document).on('click', '#studio_output_apply', function () { studioOutputApply(); });

async function studioStop() {
	// The engine owns the transport clock and click while it is on; stopping
	// the browser transport stops the engine's output too.
	if (typeof studioEngineTransportStop === 'function') { studioEngineTransportStop(); }
	var wasRecording = (mixer['time']['status'] == 'record');
	// a stop during the count-in cancels the take that never started
	mixer['time']['punch_in'] = null;
	mixer['time']['pending_takes'] = null;
	mixer['time']['engine_pending'] = null;
	mixer['time']['engine_count_in'] = null;
	mixer['time']['engine_record_count_in'] = null;
	// The Record button's engine take closes its WAV on this stop; the answer
	// imports it as a normal take on each channel that armed it.
	if (typeof studioEngineTakeArmed !== 'undefined' && studioEngineTakeArmed
		&& typeof studioEngineStop === 'function') { studioEngineStop(); }
	studioFlushSources();
	studioAudio.playSeg = null;
	studioAudio.schedSeg = null;
	studioAudio.clickSeg = null;

	$.each(mixer, function(i,v) {
		if (!/^[0-9]+$/.test(i) || !mixer[i].media) { return; }
		if (wasRecording && mixer[i].media.rec) {
			$.each(mixer[i].media.rec, function(ir) { studioStopTake(i, ir); });
		}
		if (mixer[i].media.out) {
			mixer[i].media.out.forEach(function(take) {
				if (take && take.track && !take.track.paused) { take.track.pause(); }
			});
		}
	});

	if (mixer['time']['status'] == 'stop') { mixer['time']['position'] = 0; }
	studioTime('stop');
	mixer['time']['status'] = 'stop';
	// A take stopped by this call has just been given its final duration; paint
	// the lane so its clip and waveform do not wait for the next transport run.
	studioDrawTracks();
}

function studioTime(command, fromEngine) {
	var svm = studioEl('studio_video_monitor');
	if (svm) { $(svm).show(); }

	if (command == 'start') {
		mixer['time']['lastMetronome'] = null;
		mixer['time']['startTime'] = Date.now() - (mixer['time']['position'] * 1000);
		// the transport runs on the AudioContext clock; takes and clicks are
		// placed a little ahead of now so timer jitter never reaches the ear.
		// A count-in asks for the browser segment only; the engine transport
		// starts at the punch-in beat, not at the top of the pre-roll.
		studioClockStart(mixer['time']['position'], fromEngine);
		clearInterval(mixer['time']['interval']);
		mixer['time']['interval'] = setInterval(studioTransportTick, 25);
		studioTransportTick();
		// the drum chart follows the transport; its own lookahead scheduler
		// starts from the same gesture, not from a note per transport tick
		if (typeof studioDrumsTransport === 'function') { studioDrumsTransport(true); }
	}
	else if (command == 'stop') {
		clearInterval(mixer['time']['interval']);
		mixer['time']['interval'] = 0;
		if (typeof studioDrumsTransport === 'function') { studioDrumsTransport(false); }
		studioTimeDisplay();
	}
	else {
		studioTimeDisplay();
		studioDrawTracks();
	}

	if (!mixer['time']['status']) { mixer['time']['status'] = 'stop'; }
	if (typeof studioAudioPathRender === 'function') { studioAudioPathRender(); }
	var button = studioDom('#studio_' + mixer['time']['status'] );

	$.each(mixer['buttons'], function(i,v) {
		clearInterval(v['interval']);
		studioDom('#studio_' + i).css({'background-color': v.obg });
	});
	mixer['buttons'][mixer['time']['status']]['interval'] = setInterval(function() {
		button.css({'background-color': mixer['buttons'][mixer['time']['status']]['bg'] });
		var obg = mixer['buttons'][mixer['time']['status']]['obg'];

		setTimeout(function() {
			button.css({'background-color': obg });

		},500);
	},1000);
}

// The transport tick and the button blink both live in mixer, which studioInit
// replaces wholesale. Clear them before that (and on close) or the old ids are
// unreachable and keep a detached button subtree alive at 1 Hz.
function studioReleaseTimers() {
	if (typeof studioEngineRecheckStop === 'function') { studioEngineRecheckStop(); }
	if (mixer && mixer['time']) { clearInterval(mixer['time']['interval']); mixer['time']['interval'] = 0; }
	if (mixer && mixer['buttons']) {
		$.each(mixer['buttons'], function(i, v) { if (v) { clearInterval(v['interval']); v['interval'] = 0; } });
	}
}

// A take holds a Blob and its object URL; the window's hidden <video> is the
// only other owner. The transport is already stopped when this runs, so an
// element still marked playing is paused first: nothing should outlive the
// close, and revoking under a live element is the one case that would.
function studioReleaseTakes() {
	$.each(mixer, function(ch, m) {
		if (!/^[0-9]+$/.test(ch) || !m || !m.media || !m.media.out) { return; }
		m.media.out.forEach(function(take) {
			if (!take) { return; }
			// A window closed mid-take leaves its note capture open; close it so a
			// later recording does not feed a dead take.
			if (take.synthCapture) {
				if (typeof take.synthCapture.off === 'function') { try { take.synthCapture.off(); } catch (e) {} }
				delete take.synthCapture;
				if (window.jawnosSynth && typeof window.jawnosSynth.capture === 'function') {
					try { window.jawnosSynth.capture(false); } catch (e) {}
				}
			}
			if (take.track) {
				try { if (!take.track.paused) { take.track.pause(); } } catch (e) {}
				if (take.track.parentNode) { take.track.parentNode.removeChild(take.track); }
			}
			if (take.src) { try { URL.revokeObjectURL(take.src); } catch (e) {} take.src = ''; }
			// studioImport never copies the URL onto take.src; there it lives only on
			// the element, so both owners have to let go.
			if (take.track && take.track.src) { try { URL.revokeObjectURL(take.track.src); } catch (e) {} take.track.src = ''; }
			take.data = null;
		});
		m.media.out = [];
	});
}

// Closing a Studio window (or rebuilding one) ends only THAT window's transport
// and takes; another Studio window's song and graphs are left alone. The shell
// removes a closed window's DOM before calling us, so a slot with no window left
// on the page is the one to release. The shared AudioContext is deliberately
// left alone while any Studio window remains. A window being torn down must not
// open the engine's output on its way out.
var studioTearingDown = false;
function studioTeardown() {
	studioTearingDown = true;
	var live = {};
	$('.wind[app="studio"]').each(function () { live[String(this.id || '')] = 1; });
	var active_closed = !!studioActiveWindow && !live[studioActiveWindow];
	if (active_closed && typeof studioEngineTransportStop === 'function') { studioEngineTransportStop(); }
	$.each(Object.keys(studioWindows), function (_, id) {
		if (live[id]) { return; }
		var st = studioWindows[id];
		if (st && st.mixer) {
			var prev_mixer = mixer, prev_audio = studioAudio;
			mixer = st.mixer;
			if (st.audio) { studioAudio = st.audio; }
			studioReleaseTimers();
			studioReleaseTakes();
			mixer = prev_mixer;
			studioAudio = prev_audio;
		}
		delete studioWindows[id];
	});
	if (active_closed) {
		studioActiveWindow = '';
		studioWindowCurrent = '';
		if (mixer && mixer['time']) { mixer['time']['punch_in'] = null; mixer['time']['pending_takes'] = null; mixer['time']['engine_count_in'] = null; mixer['time']['engine_record_count_in'] = null; mixer['time']['engine_take'] = false; mixer['time']['engine_transport'] = false; }
		studioSelectedTake = null;
		studioTakeDrag = null;
		// Another Studio window is still open: hand the engine to it.
		var next = $('.wind[app="studio"]').last();
		if (next.length) { studioWindowAdopt(String(next.attr('id') || '')); }
	}
	// Only the last Studio window takes the shared pieces with it.
	if (!$('.wind[app="studio"]').length) {
		if (typeof studioDrumsLiveClose === 'function') { studioDrumsLiveClose(); }
		if (typeof studioFlushSources === 'function') { studioFlushSources(); }
		studioAudio.playSeg = null;
		studioAudio.schedSeg = null;
		studioAudio.clickSeg = null;
		studioSelectedTake = null;
		studioTakeDrag = null;
		studioReleaseTakes();
		// A new window's takes get fresh blob URLs, so peaks cached by the old
		// URLs would never be reached again and would only cost memory.
		studioWaveformCache = {};
		studioWaveformLoading = {};
	}
	studioTearingDown = false;
}

if (window.jawnosAppTeardown) { jawnosAppTeardown['studio'] = studioTeardown; }

// Loop takes finish themselves at the end of their region — a hair late, so
// the phrase's tail (which the player heard and answered late) is still
// captured — then start repeating on the spot. When nothing else is still
// recording, the transport drops out of record and keeps playing the loop.
function studioLoopPunchOut() {
	var pos = mixer['time']['position'];
	var stopped = false;
	var pending = false;
	$.each(mixer, function (ch, m) {
		if (!/^[0-9]+$/.test(ch) || !m.media || !m.media.out) { return; }
		m.media.out.forEach(function (take, ir) {
			if (!take || take.status != 'recording') { return; }
			if (!take.region || !(take.region.end > 0) || pos < take.region.end + (take.latency || 0)) {
				pending = true;
				return;
			}
			studioStopTake(ch, ir);
			stopped = true;
		});
	});
	if (!stopped || pending || mixer['time']['status'] != 'record') { return; }
	mixer['time']['status'] = 'play';
	// the record transport ran straight through; re-anchor it on the play
	// timeline so the committed region now repeats
	studioClockStart(mixer['time']['position']);
	studioTime('play');
}

function studioTransportTick() {
	// A count-in for an engine take ends on the punch-in beat: start the engine
	// transport and the take there, then keep ticking as a play from that point.
	if (typeof studioEngineCountInDue === 'function') { studioEngineCountInDue(); }
	var status = mixer['time']['status'];

	if (status == 'play' || status == 'record') {
		studioClockAdvance();
		if (typeof studioMeasuresFollow === 'function') { studioMeasuresFollow(false); }
		if (mixer['time']['status'] == 'stop') {
			studioTimeDisplay();
			studioDrawTracks();
			return;
		}
		// everything that will be heard in the next lookahead window is placed
		// on the audio clock here, so the click and the takes share one clock
		studioScheduleTick();
	}

	var end = mixer['time']['duration'] || 0;
	if (mixer['time']['status'] == 'record') {
		if (mixer['time']['position'] > end) {
			mixer['time']['duration'] = mixer['time']['position'];
			studioDom('#studio_time_duration').html(studioClockLabel(mixer['time']['duration']));
		}
		// A take grows under the playhead while it records, so its clip is drawn
		// on the lane as it is made instead of only appearing on stop.
		$.each(mixer, function (ch, m) {
			if (!/^[0-9]+$/.test(String(ch)) || !m.media || !m.media.out) { return; }
			m.media.out.forEach(function (take) {
				if (!take || take.status != 'recording') { return; }
				take.duration = Math.max(0, mixer['time']['position'] - take.startTime);
			});
		});
		studioLoopPunchOut();
		studioStartPendingTakes();
	}

	// Keep a locked view on the playhead before the lanes are painted.
	if (typeof studioFollowView === 'function') { studioFollowView(); }
	studioTimeDisplay();
	studioSyncTakes();
	studioDrawTracks();
}

// The transport's clock: minutes, seconds and ten-thousandths, so a position
// reads the same in the transport and in the duration beside it.
function studioClockLabel(seconds) {
	var value = Number(seconds);
	if (!isFinite(value) || value < 0) { value = 0; }
	var minutes = Math.floor(value / 60);
	var rest = value - (minutes * 60);
	var whole = Math.floor(rest);
	var fraction = Math.round((rest - whole) * 10000);
	if (fraction >= 10000) { fraction = 0; whole += 1; }
	if (whole >= 60) { whole -= 60; minutes += 1; }
	return minutes + ':' + (whole < 10 ? '0' : '') + whole + '.' + ('0000' + fraction).slice(-4);
}

function studioTimeDisplay() {
	var time = mixer['time']['position'] || 0;
	if (!mixer['time']['sig']) {
		mixer['time']['sig'] = studioDom('#studio_signature').val() || '4/4';
	}
	var pos = (typeof studioMeasurePosition === 'function') ? studioMeasurePosition(time) : null;
	if (!pos) {
		var bpm = studioKnobNumber(mixer['time']['bpm'], 120) || 120;
		var tick = time * (bpm / 60);
		var tsig = String(mixer['time']['sig'] || '4/4').split('/');
		var beats = studioKnobNumber(tsig[0], 4) || 4;
		var bar = Math.floor(tick / beats);
		pos = { beat: Math.floor(tick), bar: bar, inBar: tick - (bar * beats), sig: mixer['time']['sig'] };
	}
	mixer['time']['beat'] = pos.beat;
	mixer['time']['bar'] = pos.bar;
	// The beats line is the bar and the beat, with a hundredth of a beat after
	// it: 0:0.00 at the song's start. The clock above says the same moment in
	// minutes and seconds, so neither one has to switch to the other.
	var inBar = pos.inBar;
	if (inBar < 0) { inBar = 0; }
	var beatFraction = (Math.floor((inBar * 100) + 1e-6) / 100).toFixed(2);

	studioDom('#studio_time_display').html(studioClockLabel(time));
	studioDom('#studio_time_beats').html(mixer['time']['bar'] + ':' + beatFraction);
	return {
		beat: mixer['time']['beat'],
		bar: mixer['time']['bar'],
		signature: tsig
	};
}

$(document).on('click', '#studio_time_display', function() {
	var w = studioWindowActivate(this);
	var view = studioView(w);
	view.display = (view.display == 'beats') ? 'time' : 'beats';
	mixer['time']['display'] = view.display;
});

$(document).on('click', '#studio_metronome', function() {
	var met = $(this);
	if (met.attr('armed') == 'yes') {
		met.attr('armed','no');
		met.css({'background-color': 'rgb(211, 211, 211)' });
	}
	else {
		met.attr('armed', 'yes');
		met.attr('obg', met.css('background-color'));
		met.css({'background-color': 'red'});
	}
	mixer['time']['metronome'] = met.attr('armed');
});

$(document).on('change', '#studio_bpm', function() {
	var bpm = $(this).val();
	if (bpm > 240) {
		bpm = 240;
		$(this).val(bpm);
	} else if (bpm < 30) {
		bpm = 30;
		$(this).val(bpm);
	}
	if (typeof studioMeasuresSet === 'function') {
		// The field edits the measure under the playhead, so a tempo typed at a
		// bar becomes a change there and typing at the start sets the song's base.
		studioMeasuresSet(studioBarIndexAtTime(mixer['time']['position'] || 0), bpm, mixer['time']['sig'] || '4/4');
		return;
	}
	mixer['time']['bpm'] = bpm;
	// Every tempo-synced time control resolves against the new BPM; the engine
	// is sent the resolved seconds or hertz, never the division string.
	if (typeof studioTempoSyncAll === 'function') { studioTempoSyncAll(); }
	// Notes and clip lengths are stored in beats, so a tempo change restretches
	// every note clip (the seconds change, the notes do not).
	studioNoteClipsRestretch();
	studioEngineTempoChanged();
	studioSaver();
});

// The song end from its takes, longer or shorter as the note clips restretch.
function studioTakesDuration() {
	var end = 0;
	$.each(mixer, function (ch, m) {
		if (!/^[0-9]+$/.test(ch) || !m.media || !m.media.out) { return; }
		m.media.out.forEach(function (take) {
			if (!take) { return; }
			end = Math.max(end, (take.startTime || 0) + (take.duration || 0));
		});
	});
	return end;
}

// A tempo change restretches every note clip: its length in seconds is its
// length in beats at the new tempo, and its browser cache is re-rendered. The
// notes themselves never change, and the editor is told to redraw.
function studioNoteClipsRestretch() {
	var found = false;
	$.each(mixer, function (ch, m) {
		if (!/^[0-9]+$/.test(ch) || !m.media || !m.media.out) { return; }
		m.media.out.forEach(function (take) {
			if (!take || !take.note_clip) { return; }
			found = true;
			take.duration = studioNoteClipSeconds(take);
			studioNoteClipRerender(ch, take);
		});
	});
	if (found) { mixer['time']['duration'] = studioTakesDuration(); }
	if (typeof window.studioNotesRefresh === 'function') { window.studioNotesRefresh(); }
}

// While the engine owns the transport, an audio clip replacement is refused
// mid-song, but a `start` may carry the note plan: the tempo fields retune the
// transport and the synth clips rebuild against the new BPM with no clips array.
function studioEngineTempoChanged() {
	if (!mixer['time'] || !mixer['time']['engine_transport']) { return; }
	if (studioEngineTransportStarting) { return; }
	// The browser cache is the same notes at the new tempo, engine or not.
	studioNoteClipsRestretch();
	var ctx = studioAudio.ctx;
	var seg = studioAudio.playSeg;
	var pos = (ctx && seg) ? (seg.pos0 + (ctx.currentTime - seg.ctx0)) : (mixer['time']['position'] || 0);
	var fields = studioEngineTransportFields(pos);
	fields.synth_clips_json = JSON.stringify(studioEngineSynthClipPlan());
	studioEngineTransportPost('start', fields, function (data) {
		if (!data || data.ok !== true) { studioEngineTransportDrop(); }
	});
}

$(document).on('click', '#studio_bpm', function() {
	var timestamp = Date.now();
	var lastClick = numeral($(this).attr('last_click')).value();
	var diff = numeral(timestamp - lastClick).value() / 1000;
	var bpm = 60 / diff;
	bpm = bpm.toFixed(2);
	$(this).attr('last_click', timestamp);

	if (bpm > 30 && bpm < 240) {

		studioDom('#studio_bpm').val(bpm).trigger('change');
	}
});

// A typed pedal control (the tempo sync field) forwards its change/input to the
// same rack path a knob or a select uses. It is not a .knob_control, so the
// shelf macro in studioApplyPedals leaves it alone; its row names the insert.
// While typing, only a complete division or manual value is applied: `1/` is not
// a division yet and must not jump the effect to a whole note.
$(document).on('input change', '.studio_pedal_text', function (event) {
	var input = $(this);
	// Opening the field empties it so the datalist lists every division. A
	// change event fired by that empty value is not a person turning sync off;
	// the blur handler settles the real value. A real pick commits while the
	// field keeps focus, so close it: otherwise its open flag survives, the next
	// click would not clear the value, and the list would filter down to it.
	if (event.type === 'change') {
		input.removeAttr('data-sync-dirty');
		if (input.attr('data-sync-open') === '1') {
			if (String(input.val() || '').trim() !== '') { input.blur(); }
			return;
		}
	}
	var row = input.closest('.studio_rack_tile');
	if (!row.length || typeof studioInsertControl !== 'function') { return; }
	if (event.type === 'input') {
		var value = String(input.val() || '').trim();
		var complete = value === '' || value.toLowerCase() === 'off'
			|| (typeof studioTempoDivision === 'function' && studioTempoDivision(value) !== null)
			|| (typeof studioTempoManualMs === 'function' && studioTempoManualMs(value) !== null);
		if (!complete) { return; }
	}
	studioInsertControl(row.attr('channel'), row.attr('insert'), input.attr('control'), input.val(), row.attr('chain'));
});

// A datalist filters its choices by the field's current value, so a Sync field
// already reading 1/8t offered only that one division and a longer span could
// not be picked. Empty the field while it is open (no input event, so the value
// is not committed) to list every division again; if the person types nothing
// valid, put the old value back on the way out. Only a keyboard edit is taken
// as narrowing the list on purpose: a pick from the list or a second click is
// not, so it clears again.
$(document).on('keydown', '.studio_pedal_text', function (event) {
	// Only a key that edits the text narrows the list; Tab, Escape, the arrows
	// and the modifiers move focus or walk the list without changing it.
	var key = event.key || '';
	if (/^(Tab|Escape|Enter|ArrowUp|ArrowDown|ArrowLeft|ArrowRight|Shift|Control|Alt|Meta)$/.test(key)) { return; }
	$(this).attr('data-sync-dirty', '1');
});

$(document).on('pointerdown focus', '.studio_pedal_text', function () {
	var input = $(this);
	if (input.attr('data-sync-dirty') === '1') { return; }
	input.attr('data-sync-open', '1').attr('data-sync-value', String(input.val() || ''));
	input.val('');
});

$(document).on('blur', '.studio_pedal_text', function () {
	var input = $(this);
	if (input.attr('data-sync-open') !== '1') { input.removeAttr('data-sync-dirty'); return; }
	var previous = String(input.attr('data-sync-value') || '');
	input.removeAttr('data-sync-open').removeAttr('data-sync-value').removeAttr('data-sync-dirty');
	var now = String(input.val() || '').trim();
	var valid = now === '' || now.toLowerCase() === 'off'
		|| (typeof studioTempoDivision === 'function' && studioTempoDivision(now) !== null)
		|| (typeof studioTempoManualMs === 'function' && studioTempoManualMs(now) !== null);
	if (!valid) { input.val(previous); return; }
	// A choice made in the datalist may have had its change event suppressed
	// above; settle it here, once, from the value the field was left showing.
	var row = input.closest('.studio_rack_tile');
	if (row.length && typeof studioInsertControl === 'function' && now !== previous) {
		studioInsertControl(row.attr('channel'), row.attr('insert'), input.attr('control'), input.val(), row.attr('chain'));
	}
});

// A rack knob that names a synced time control is applied through the shelf
// macro in studioApplyPedals. Resolve the tempo again after that handler, so a
// manual turn while sync is on cannot leave the synced value behind. The
// handler runs after 04_knobs' own (parts load in number order).
$(document).on('change input', '.knob_control', function () {
	var input = $(this);
	var control = input.attr('control');
	var kind = (typeof studioEffectKind === 'function') ? studioEffectKind(input.attr('channel')) : '';
	if (control === 'sync' || (typeof studioTempoControls !== 'undefined' && studioTempoControls[kind] === control)) {
		if (typeof studioTempoSyncAll === 'function') { studioTempoSyncAll(); }
	}
});

$(document).on('change', '#studio_signature', function() {
	var sig = $(this).val();
	if (!sig || sig == "") {
		sig = '4/4';
	}
	var tsig = sig.split('/');
	if (!tsig[1]) {
		sig = tsig[0] + '/4';
	}

	$(this).val(sig);
	if (typeof studioMeasuresSet === 'function' && !(typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget)) {
		studioMeasuresSet(studioBarIndexAtTime(mixer['time']['position'] || 0), mixer['time']['bpm'] || 120, sig);
		return;
	}
	mixer['time']['sig'] = sig;
});

$(document).on('click', '#studio_save', function() {
	studioSave();
});

// The Open sheet: one row per saved studio song. The rows are rebuilt from the
// hidden song select every time the sheet opens, so the select the save
// response replaced is already the current list; the server still owns it.
function studioOpenDialogText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function studioOpenDialogTime(timestamp) {
	var ts = Number(timestamp);
	if (!ts || !isFinite(ts)) { return ''; }
	// A saved timestamp is milliseconds; tolerate a seconds value so an old
	// record still reads as a date.
	if (ts < 1000000000000) { ts = ts * 1000; }
	if (typeof fixedTimeString === 'function') { return fixedTimeString(ts); }
	return new Date(ts).toLocaleString();
}

function studioOpenDialogRows() {
	var list = studioDom('#studio_open_dialog .studio_dialog_list');
	if (!list.length) { return 0; }
	list.empty();
	var rows = 0;
	studioDom('#studio_song_select').find('option').each(function() {
		var option = $(this);
		var uuid = option.val();
		if (!uuid || uuid == 'none') { return; }
		var stamp = option.attr('data-timestamp') || '';
		var row = $('<button type="button"></button>')
			.addClass('studio_open_row hover')
			.attr('data-uuid', uuid);
		$('<span></span>').addClass('studio_open_name')
			.text(option.attr('data-app') || '').appendTo(row);
		$('<span></span>').addClass('studio_open_time')
			.attr('timestamp', stamp).text(studioOpenDialogTime(stamp)).appendTo(row);
		row.appendTo(list);
		rows++;
	});
	if (!rows) {
		$('<p></p>').addClass('studio_dialog_empty')
			.text(studioOpenDialogText('There are no saved studio songs yet.')).appendTo(list);
	}
	return rows;
}

function studioOpenDialogHide() {
	var dialog = studioDom('#studio_open_dialog');
	if (!dialog.length || !dialog.is(':visible')) { return; }
	dialog.hide();
	studioDom('#studio_open').attr('aria-expanded', 'false');
}

function studioOpenDialogShow() {
	var dialog = studioDom('#studio_open_dialog');
	if (!dialog.length) { return; }
	studioOpenDialogRows();
	dialog.show();
	studioDom('#studio_open').attr('aria-expanded', 'true');
	var first = dialog.find('.studio_open_row').first();
	if (first.length) { first.focus(); }
	else { studioDom('#studio_open_close').focus(); }
}

$(document).on('click', '#studio_open', function(e) {
	e.preventDefault();
	studioOpenDialogShow();
});

$(document).on('click', '#studio_open_close', function() {
	studioOpenDialogHide();
});

$(document).on('click', '#studio_open_dialog .studio_open_row', function() {
	var uuid = $(this).attr('data-uuid');
	studioOpenDialogHide();
	if (uuid) { studioLoad(uuid); }
});

$(document).on('keydown', function(e) {
	if (e.key == 'Escape' || e.keyCode == 27) { studioOpenDialogHide(); }
});

// A press anywhere but the sheet itself (or the Open button that opened it)
// dismisses the list; pointerdown fires before the opening click can arrive.
$(document).on('pointerdown', function(e) {
	var dialog = studioDom('#studio_open_dialog');
	if (!dialog.length || !dialog.is(':visible')) { return; }
	if ($(e.target).closest('#studio_open_dialog, #studio_open').length) { return; }
	studioOpenDialogHide();
});




async function studioSave() {
	var app = 'studio';
	var now = Date.now();
	var name = studioDom('#studio').attr('name');
	var uuid = studioDom('#studio').attr('uuid');
	// A new song is not filed under any app until it is named. Ask here, the
	// same way the Save button and Ctrl+S both reach this save, instead of
	// leaving the shortcut with nothing to write.
	if (!name) {
		jawnosPrompt(jawnosT('Song name'), '', function (typed) {
			if (!typed) { return; }
			studioDom('#studio').attr('name', typed);
			studioSave();
		});
		return;
	}

	// An engine take reads its WAV from the local take-file route; a Save pressed
	// in that moment waits for the read so the blob goes with the song instead
	// of a path that exists only on this machine.
	var reads = [];
	$.each(mixer, function(i, v) {
		if (!/^[0-9]+$/.test(i) || !v.media || !v.media.out) { return; }
		v.media.out.forEach(function (take) {
			if (take && take.file_ready && take.file_ready.then) { reads.push(take.file_ready); }
		});
	});
	if (reads.length) {
		await Promise.all(reads.map(function (read) {
			return read.catch(function () { return null; });
		}));
	}

	var song = studioSaver();
	var formData = new FormData();
	formData.append('app', name);
	formData.append('name', name);
	formData.append('duration', mixer['time']['duration']);
	formData.append('timestamp', now);
	formData.append('type', 'studio');
	formData.append('uuid', uuid);

	// Only freshly recorded takes (those without a server uuid yet) are
	// uploaded, so re-saving a loaded song never duplicates its files.
	var uploads = 0;
	$.each(mixer, function(i,v) {
		if (!/^[0-9]+$/.test(i) || !mixer[i].media || !mixer[i].media.out) { return; }
		mixer[i].media.out.forEach(function(take, ir) {
			// A note clip's audio is a browser cache rebuilt on load, so it is
			// never uploaded; only a real recorded or rendered take goes.
			if (take && take.data && take.data.size && !take.uuid && !take.note_clip) {
				// A rendered WAV (an exported drum loop, for instance) keeps its
				// extension; the browser recorder's blobs are webm.
				var ext = (take.data.type && take.data.type.indexOf('wav') !== -1) ? '.wav' : '.webm';
				formData.append('blob', take.data, app + '_' + now + '_' + i + '_' + ir + ext);
				uploads++;
			}
		});
	});
	console.log('studio: saving ' + uploads + ' take(s)');

	// Imported files already live in the recording folder. The server adopts
	// each one into the song's file list (and seals it) from this list, so a
	// re-render of the same take does not upload its bytes through the browser.
	var imports = [];
	$.each(mixer, function(i, v) {
		if (!/^[0-9]+$/.test(i) || !v.media || !v.media.out) { return; }
		$.each(v.media.out, function(ir, take) {
			if (!take || !take.import || !take.import.f || !take.uuid) { return; }
			var kind = take.import.type;
			if (!kind) { kind = (String(take.encoding || '').toLowerCase().indexOf('video') !== -1) ? 'video' : 'audio'; }
			imports.push({ uuid: take.uuid, f: take.import.f, type: kind });
		});
	});
	if (imports.length) { formData.append('imports_json', JSON.stringify(imports)); }

	formData.append('studio', JSON.stringify(song));
	$.ajax({
		url: '/manager/studio/save',
		type: 'POST',
		data: formData,
		success: function (response) {
			studioDom('#studio').attr('uuid', response.uuid);
			studioDom('#studio').attr('name', response.app);
			// adopt the uuids the server assigned to the takes we just uploaded
			$.each(response.studio || {}, function(i, v) {
				if (!/^[0-9]+$/.test(i) || !v.mixer || !v.mixer.out) { return; }
				if (!mixer[i] || !mixer[i].media || !mixer[i].media.out) { return; }
				v.mixer.out.forEach(function(take, ir) {
					if (take && take.uuid && mixer[i].media.out[ir]) {
						mixer[i].media.out[ir].uuid = take.uuid;
						// An adopted engine take now lives in the song's own folder;
						// keep the portable URL in memory too, so a later Save does
						// not write this machine's temporary path back to the row.
						if (take.src && mixer[i].media.out[ir].engine) {
							mixer[i].media.out[ir].src = take.src;
							if (mixer[i].media.out[ir].track) { mixer[i].media.out[ir].track.src = take.src; }
						}
					}
				});
			});
			// An imported take now has a row in the song's file list. Point it at
			// the appointment pair, which survives encryption and can be fetched
			// on demand from a peer, and clear the import so a re-save leaves the
			// file where it is.
			$.each(mixer, function(i, v) {
				if (!/^[0-9]+$/.test(i) || !v.media || !v.media.out) { return; }
				$.each(v.media.out, function(ir, take) {
					if (!take || !take.import || !take.uuid) { return; }
					var url = '/file_open?appt_uuid=' + encodeURIComponent(response.uuid)
						+ '&file_uuid=' + encodeURIComponent(take.uuid)
						+ '&app=' + encodeURIComponent(response.app);
					take.src = url;
					if (take.track) { take.track.src = url; }
					take.import = null;
				});
			});
			studioSongSet(response.studio);
			continent_record({'uuid':response['uuid'], 'app':response['app'],'timestamp':response['timestamp']});
			studioDom('#studio_song_select').replaceWith(response.song_select);
			appointment_chron();
		},
		cache: false,
		contentType: false,
		processData: false
	});
}

$(document).on('click', '#studio_delete', function() {
	var a = $(this);
	var uuid = mixer['admin']['uuid'];
	var app = mixer['admin']['name'];
	var armed = a.attr('armed');
	console.log(uuid);
	if (armed == 'yes') {
		console.log(app + ' ' + uuid);
		$.ajax({
			url: '/manager/studio/delete',
			type: 'POST',
			data: { uuid: uuid, app: app },
			success: function(response) {
				studioInit(null, a);
			}
		});
	}
	else {
		a.attr('armed', 'yes');
		var bgcolor = a.css('background-color');
		a.css({'background-color': 'red' });
		setTimeout(function() {
			a.css({'background-color': bgcolor });
			a.attr('armed', 'no');			
		},2000);
	}
});

$(document).on('change', '#studio_song_select', function() {
	var uuid = $(this).val();
	if (uuid != 'none') {
		studioLoad(uuid);
	}
});
function studioLoad(uuid) {
	studioOpenDialogHide();
	var buttons = mixer['buttons'];
	studioStop();
	// A song load replaces every take; peaks cached by the old blob URLs cannot
	// be reused, so drop them before the new takes are built.
	studioWaveformCache = {};
	studioWaveformLoading = {};
	$.ajax({ 
		url: '/manager/studio/load',
		type: 'GET',
		data: { uuid: uuid },
		success: function(response) {
			var admin = response.studio['admin'] || {};
			studioDom('#studio_song_select').val(response['uuid']);
			mixer['time'] = admin['time'] || mixer['time'];
			mixer['time']['metronome'] = admin['metronome'] || 'no';
			mixer['time']['bpm'] = admin['bpm'] || 120;
			mixer['time']['sig'] = admin['sig'] || '4/4';
			mixer['time']['key'] = admin['key'] || mixer['time']['key'] || 'C major';
			mixer['time']['status'] = 'stop';
			studioDom('#studio_signature').val(mixer['time']['sig']);
			studioDom('#studio_bpm').val(mixer['time']['bpm']);
			if (typeof studioMeasuresFollow === 'function') { studioMeasuresFollow(false); }
			if (typeof studioMeasureConfigKeySync === 'function') { studioMeasureConfigKeySync(); }
			mixer['admin'] = mixer['admin'] || {};
			mixer['admin']['video_toggle'] = admin['video_toggle'];
			studioDom('#studio_video_toggle').attr('toggled', admin['video_toggle']);
			studioDom('.studio_config[setting="record_offset"]').val(mixer['time']['record_offset'] || '');
			studioDom('.studio_config[setting="crossfade"]').val(mixer['time']['crossfade'] || '');
			studioDom('.studio_config[setting="loop_bars"]').val(mixer['time']['loop_bars'] === undefined ? 4 : mixer['time']['loop_bars']);
			studioDom('.studio_config[setting="count_in"]').val(mixer['time']['count_in'] || '');
			studioDom('.studio_config[setting="snap"]').val(mixer['time']['snap'] || 'bar');
			studioDom('.studio_config[setting="monitor"]').val(studioMonitorOn(studioSelectedChannel) ? 'yes' : 'no');
			studioApplyMonitor();
			studioUpdateLatencyInfo();
			if (mixer['time']['loop'] == 'on') {
				studioDom('#studio_loop').attr('enabled','on').attr('obg', 'rgb(211, 211, 211)').css({'background-color':'red'});
			}
			else if (mixer['time']['loop'] == 'ongoing') {
				studioDom('#studio_loop').attr('enabled','ongoing').attr('obg', 'rgb(211, 211, 211)').css({'background-color':'yellow'});
			}
			else {
				studioDom('#studio_loop').attr('enabled', 'off').css({'background-color':'rgb(211, 211, 211)'});
			}
			studioDom('#studio').attr('name', response['app']);
			studioDom('#studio').attr('uuid', response['uuid']);

			mixer['time']['duration'] = Math.max(STUDIO_NEW_SONG_SECONDS, studioKnobNumber(response.song && response.song.duration, 0) || 0);
			// a different song opens on its whole timeline, not the old song's zoom
			studioTimelineReset();

			// a loaded song owns its track list; build any rows it needs and drop
			// the ones the previous song left behind
			studioSyncTrackList(response.studio);

			// Rebuild each channel's takes from the saved metadata so they play
			// back and can be re-saved.
			$.each(response.studio, function(i,v) {
				if (!/^[0-9]+$/.test(i) || !v['mixer'] || !v['mixer']['out']) { return; }
				if (!mixer[i]) { mixer[i] = {}; }
				if (!mixer[i].media) { mixer[i].media = {}; }
				mixer[i].media.out = [];
				mixer[i].media.rec = [];
				$.each(v['mixer']['out'], function(ir, vr) {
					if (!vr) { return; }
					var id = 'studio_channel_' + i + '_' + ir;
					$('#' + id).remove();
					var el = document.createElement('video');
					el.className = 'studio_video';
					el.id = id;
					el.style.display = 'none';
					el.preload = 'auto';
					if (vr['src']) { el.src = vr['src']; }
					studioDom('#studio_track_container').append(el);
					var startTime = studioKnobNumber(vr['startTime'], 0);
					var duration = studioKnobNumber(vr['duration'], 0);
					var loaded = {
						uuid: vr['uuid'], startTime: startTime, offset: studioKnobNumber(vr['offset'], 0),
						duration: duration, encoding: vr['encoding'], src: vr['src'], status: 'stop', track: el,
						loop: vr['loop'] ? true : false,
						repeat_passes: vr['repeat_passes'] ? Number(vr['repeat_passes']) : null,
						mute_windows: Array.isArray(vr['mute_windows']) ? vr['mute_windows'] : null,
						printed: vr['printed'] ? true : false,
						video_printed: vr['video_printed'] ? true : false,
						note_clip: vr['note_clip'] ? 1 : 0,
						notes: Array.isArray(vr['notes']) ? vr['notes'] : null,
						patch: vr['patch'] || null,
						beats: studioKnobNumber(vr['beats'], 0) || 0,
						clip_id: vr['clip_id'] || null
					};
					mixer[i].media.out[ir] = loaded;
					if (loaded.note_clip) {
						// The notes are the source of truth: keep the stored beats and
						// render at the current tempo instead of fetching the old blob.
						loaded.duration = studioNoteClipSeconds(loaded) || duration;
						studioNoteClipLoad(loaded);
						duration = loaded.duration;
					}
					else {
						studioTakeRequestBuffer(loaded);
					}
					mixer['time']['duration'] = Math.max(mixer['time']['duration'], startTime + duration);
				});
			});

			studioSongSet(response.studio);
			studioRetriever();
			mixer['buttons'] = buttons;
			studioTimeDisplay();
			studioDrawTracks();
		}
	});
}

function studioImport(files) {
	// Bring audio/video files in as takes on the selected channel.
	var ch = studioSelectedChannel;
	if (!mixer[ch]) { mixer[ch] = {}; }
	if (!mixer[ch].media) { mixer[ch].media = {}; }
	if (!mixer[ch].media.out) { mixer[ch].media.out = []; }
	$.each(files, function(i, file) {
		var ir = mixer[ch].media.out.length;
		var id = 'studio_channel_' + ch + '_' + ir;
		var el = document.createElement('video');
		el.className = 'studio_video';
		el.id = id;
		el.style.display = 'none';
		el.preload = 'auto';
		el.src = URL.createObjectURL(file);
		studioDom('#studio_track_container').append(el);
		var take = { uuid: null, startTime: mixer['time']['position'] || 0, offset: 0, duration: 0, status: 'stop', track: el, data: file, encoding: file.type };
		el.addEventListener('loadedmetadata', function() {
			take.duration = el.duration || 0;
			mixer['time']['duration'] = Math.max(mixer['time']['duration'] || 0, take.startTime + take.duration);
			studioDrawTracks();
		});
		mixer[ch].media.out[ir] = take;
		studioTakeRequestBuffer(take);
	});
	studioDrawTracks();
	studioTakesChanged();
}

$(document).on('change', '#studio_name', function() {
	studioDom('#studio').attr('name', $(this).val());
	studioDom('#studio_name').hide();
});

$(document).on('blur', '#studio_name', function() {
	studioDom('#studio_name').hide();
});

$(document).on('click', '#studio_mark', function() {
	var seen = undefined;
	for (n = 0; n <= mixer['time']['marks'].length; n++) {
		if (mixer['time']['position'] == mixer['time']['marks'][n]) {
			seen = n;
		}
	}
	if (seen == undefined) {
		mixer['time']['marks'].push(mixer['time']['position']);
		mixer['time']['marks'] = mixer['time']['marks'].sort(function(a,b) {
			return a - b;
		});
	}
	else {
		mixer['time']['marks'].splice(seen,1);
	}
});

$(document).on('click', '#studio_prev, #studio_next', function() {
	// a recording owns the playhead: marks and the song end are not seekable
	if (!studioCanSeek()) { return; }
	var potentialPosition = 0;
	if ($(this).hasClass('prev')) {
		for (var n = 0; n <= mixer['time']['marks'].length; n++) {
			if (mixer['time']['position'] > mixer['time']['marks'][n]) {
				potentialPosition = mixer['time']['marks'][n];
			}
		}
	}
	else {
		potentialPosition = mixer['time']['duration'];
		for (var n = mixer['time']['marks'].length; n >= 0; n--) {
			if (mixer['time']['position'] < mixer['time']['marks'][n]) {
				potentialPosition = mixer['time']['marks'][n];
			}
		}
	}
	mixer['time']['position'] = potentialPosition;
	studioTimeDisplay()
});

// Configure is a whole-window sheet. Its gear, and the layout bar's Configure,
// put it away entirely; its Minimize button tucks it to a small dot in the
// corner of Studio so the desk stays usable on a phone, and pressing that dot
// brings the sheet back.
function studioConfigShow() {
	studioDom('#studio').addClass('studio_config_open');
	studioDom('#studio_config').show();
	studioDom('#studio_config_dot').hide();
	// Configure covers the whole window, so the docked pedalboard would sit
	// over its settings; put the board away as it opens.
	if (typeof studioPedalboardOpen === 'function') { studioPedalboardOpen(false); }
	studioUpdateLatencyInfo();
	studioEngineStatus();
	studioOutputLoad();
	// The interface may have been plugged in since the page loaded, so the
	// monitor picker is re-read now and every couple of seconds while the
	// sheet stays open.
	studioMonitorBackendRender();
	studioMonitorProbeStart();
}

function studioConfigHide(toDot) {
	studioDom('#studio_config').hide();
	studioMonitorProbeStop();
	// Removing the class brings the grid back exactly as its own hide
	// toggles left it; nothing here shows a panel the user hid.
	studioDom('#studio').removeClass('studio_config_open');
	// Close puts the sheet away entirely; Minimize leaves the restore dot.
	if (toDot) { studioDom('#studio_config_dot').show(); }
	else { studioDom('#studio_config_dot').hide(); }
}

$(document).on('click', '#studio_config_toggle, .studio_config_toggle_close', function() {
	if (studioDom('#studio_config').is(':visible')) {
		studioConfigHide(false);
	} else {
		studioConfigShow();
	}
});

$(document).on('click', '#studio_config_min', function() {
	studioConfigHide(true);
});

$(document).on('click', '#studio_config_dot', function() {
	studioConfigShow();
});

$(window).on('focus', function () { studioMonitorBackendRender(); });
$(document).on('visibilitychange', function () {
	if (!document.hidden) { studioMonitorBackendRender(); }
});

// The Monitor control is per track: each strip hears its own live input. Only
// one track is monitored at a time, because the engine (Oboe or the house
// engine) opens one input stream; pressing another track's Monitor moves it.
function studioMonitorOn(ch) {
	ch = String(ch);
	if (!mixer || !mixer.monitor) { return false; }
	// While a take records, the engine's one live input is armed or muted as a
	// whole; a monitored button shows that arm, not a stale page setting.
	if (studioEngineRecording && mixer.monitor[ch]
		&& studioEngineMonitorArmed === false) { return false; }
	return mixer.monitor[ch] ? true : false;
}

// Every track whose Monitor is on. Several may be on at once: a device input is
// heard through the engine's one Listen, an app track through its own graph.
function studioMonitoredChannels() {
	if (!mixer || !mixer.monitor) { return []; }
	var found = [];
	$.each(mixer.monitor, function (ch, on) {
		if (on) { found.push(String(ch)); }
	});
	return found;
}

// The first monitored track, for callers that need one (re-arm, a take's
// single-track fallback).
function studioMonitoredChannel() {
	var all = studioMonitoredChannels();
	return all.length ? all[0] : null;
}

function studioSetMonitor(ch, on, from_user) {
	ch = String(ch);
	// Pressing Monitor tries the engine again after an earlier refusal, so the
	// browser fallback is only for this attempt, not the rest of the session.
	studioMonitorEngineFailed = false;
	if (!mixer.monitor) { mixer.monitor = {}; }
	// Each Monitor is its own switch: pressing one never silences another.
	mixer.monitor[ch] = on ? 1 : 0;
	// The app-wide Monitor setting is only the load-time seed. Keep it in step
	// with the tracks so a stale "yes" can never arm a recording's live input
	// after every Monitor was turned off.
	if (mixer['time']) { mixer['time']['monitor'] = (studioMonitoredChannels().length) ? 'yes' : 'no'; }
	// While an engine take records the same control arms the live input from
	// this moment (1) or silences it (0); the recording so far is unaffected
	// and the take keeps running either way.
	if (studioEngineRecording) {
		studioEngineMonitorArmed = !!on;
		studioEngineMonitorLevel = on ? 1 : 0;
		studioEngineMonitorGain(on ? 1 : 0);
	}
	if (typeof studioApplyMonitor === 'function') { studioApplyMonitor(!!from_user, false, ch); }
	studioMonitorButtonRender();
	studioSaver();
}

function studioMonitorButtonRender() {
	studioDom('.studio_track_monitor').each(function () {
		var ch = String($(this).attr('channel'));
		var on = studioMonitorOn(ch);
		$(this).attr('aria-pressed', on ? 'true' : 'false')
			.text(on ? studioListenText('Monitor on') : studioListenText('Monitor'));
	});
	studioDom('.studio_config[setting="monitor"]').val(studioMonitorOn(studioSelectedChannel) ? 'yes' : 'no');
}

$(document).on('click', '.studio_track_monitor', function () {
	var ch = String($(this).attr('channel'));
	studioSetMonitor(ch, !studioMonitorOn(ch), true);
});

$(document).on('change', '.studio_config', function() {
	var src = $(this);
	var setting = $(this).attr('setting');
	var value = $(this).val();
	var restart = $(this).attr('restart');
	if (setting == 'record_offset') {
		mixer['time']['record_offset'] = value;
		studioSaver();
		studioUpdateLatencyInfo();
		return;
	}
	if (setting == 'crossfade') {
		mixer['time']['crossfade'] = value;
		studioSaver();
		studioDrawTracks();
		studioTakesChanged();
		return;
	}
	if (setting == 'loop_bars') {
		mixer['time']['loop_bars'] = value;
		// no reserved bars: loop takes still snap their length to whole bars
		if (!(studioKnobNumber(value, 0) > 0)) { mixer['time']['loop_region'] = null; }
		studioSaver();
		studioDrawTracks();
		return;
	}
	if (setting == 'count_in') {
		mixer['time']['count_in'] = value;
		studioSaver();
		return;
	}
	if (setting == 'snap') {
		mixer['time']['snap'] = value;
		studioSaver();
		studioDrawTracks();
		return;
	}
	if (setting == 'key_signature') {
		var key = (typeof studioMeasureKeyClean === 'function') ? studioMeasureKeyClean(value) : 'C major';
		var base = (typeof studioMeasureBase === 'function') ? studioMeasureBase() : null;
		if (base && typeof studioMeasuresSet === 'function') {
			studioMeasuresSet(0, base.bpm, base.sig, key);
		}
		else {
			if (!mixer['time']) { mixer['time'] = {}; }
			mixer['time']['key'] = key;
			studioSaver();
		}
		return;
	}
	if (setting == 'sample_rate') {
		// the audio context is built with one fixed rate, so it has to be rebuilt
		mixer['settings'] = mixer['settings'] || {};
		mixer['settings'][setting] = value;
		studioRebuildWindow(setting, value);
		return;
	}
	if (setting == 'latency_hint') {
		// the buffer hint is fixed when the AudioContext is built, so rebuild
		mixer['settings'] = mixer['settings'] || {};
		mixer['settings'][setting] = value;
		if (String(value).length > 0) { studioSaveSettings([{ 'setting': setting, 'value': value }]); }
		studioRebuildWindow(setting, value);
		return;
	}
	if (setting == 'video_height' || setting == 'video_fps' || setting == 'video_mbps' ||
		setting == 'audio_kbps' || setting == 'audio_channels') {
		mixer['settings'] = mixer['settings'] || {};
		mixer['settings'][setting] = value;
		if (String(value).length > 0) { studioSaveSettings([{ 'setting': setting, 'value': value }]); }
		studioApplyCapture();
		return;
	}
	if (setting == 'monitor') {
		mixer['time']['monitor'] = value;
		studioSetMonitor(studioSelectedChannel, value == 'yes', true);
		return;
	}
	if (restart == 'yes') {
		setTimeout(function() {
			studioInit({ 'settings': [{ 'setting': setting, 'value': value }] }, src);
		},500);
	} else {
		mixer['settings'][setting] = value;
		studioRetriever();
	}
});

// A junderground room can broadcast the studio: the master mix as one stream,
// and every live channel's recorded signal as its own, so a listener can hear
// the parts separately (the same signal the recorder gets, post-pedal).
window.jawnosMediaSources = window.jawnosMediaSources || {};

window.jawnosMediaSources.studio = function () {
	var ctx = studioContext();
	if (!ctx) { return null; }
	if (!studioAudio.broadcastDest) {
		studioAudio.broadcastDest = ctx.createMediaStreamDestination();
		studioAudio.master.connect(studioAudio.broadcastDest);
	}
	return studioAudio.broadcastDest.stream;
};

window.jawnosMediaSources.studioChannels = function () {
	var out = [];
	Object.keys(studioAudio.channels).sort(function (a, b) { return Number(a) - Number(b); }).forEach(function (ch) {
		var c = studioAudio.channels[ch];
		if (!c || !c.recDest || !c.recDest.stream) { return; }
		out.push({ id: 'studio_' + ch, label: 'Studio ' + ch, kind: 'audio', stream: c.recDest.stream });
	});
	return out;
};

// ---- live listening --------------------------------------------------------
// The Listen toggle starts the engine's monitoring mode and Stop listen ends it.
// A listen is not a take: it carries an input number (0 microphone, 1
// instrument), a gain, and the Inserts box's chain. While it runs, status is
// polled so the row keeps showing the engine's state, input and frame count.

// Which capture path this page has. The app's Oboe stream wins, then the house
// engine's staged binary; the browser microphone is only for a machine with
// neither. A native path never falls back to getUserMedia: a failure is shown,
// not quietly replaced by the browser.
var studioAudioBackendMemo;
var studioEngineInstalled = false;
// Whether the engine's socket is live right now. The browser monitor reads it: a
// device with no engine falls back to the browser capture rather than silence.
var studioEngineAvailable = false;
// A Listen that was confirmed started and not confirmed stopped. The browser tap
// stays muted while this is true even if a status poll fails, so the same input
// is never played twice with a short delay between the copies.
var studioEngineListening = false;

function studioAudioBackend() {
	if (studioAudioBackendMemo !== undefined) { return studioAudioBackendMemo; }
	if (typeof studioNativeAudio === 'function' && studioNativeAudio()) {
		studioAudioBackendMemo = 'oboe';
	}
	else if (studioEngineInstalled) {
		studioAudioBackendMemo = 'engine';
	}
	else {
		studioAudioBackendMemo = 'browser';
	}
	return studioAudioBackendMemo;
}

function studioAudioBackendReset() {
	studioAudioBackendMemo = undefined;
}

// The Android app registers window.JawnAudioOboe: a native duplex stream that
// is the phone's own monitor. When it is there the Listen toggle and the
// transport's Monitor button drive it instead of the house engine's listen;
// the physical volume keys move STREAM_MUSIC and the stream follows it.
var studioNativeBridge;
var studioNativeListening = false;

$(document).on('change', '#studio_monitor_backend', function () {
	// The choice is a device setting, not a song one: a reload (or the app being
	// updated) must not quietly drop the monitor back to Auto, which on a phone
	// is Oboe and carries no pedals.
	var value = String($(this).val() || 'auto');
	try { window.localStorage.setItem('jawnos.studio.monitor_backend', value); } catch (e) {}
	studioMonitorBackendRender();
});
$(document).on('change', '#studio_monitor_buffer', function () {
	var value = String($(this).val() || '');
	try { window.localStorage.setItem('jawnos.studio.monitor_buffer', value); } catch (e) {}
	// Choosing Auto is a request to sweep again: forget the value the last sweep
	// settled on, so the shortest buffer is tried once more.
	if (value === 'auto') {
		studioUsbAuto = null;
		try { window.localStorage.removeItem('jawnos.studio.monitor_settled'); } catch (e) {}
	}
	// A running take keeps the depth it started with, so the change is only
	// heard at the next start: re-arm it (the same short dropout a pedal makes).
	if (studioListenActive) {
		var next = (typeof studioListenChannel !== 'undefined' && studioListenChannel !== null)
			? studioListenChannel : undefined;
		studioListenStop(next, next);
	}
});
$(function () {
	studioMonitorBackendRender();
	// The last buffer this device used, so a reload keeps the setting ('auto' is
	// a value too).
	try {
		var saved = String(window.localStorage.getItem('jawnos.studio.monitor_buffer') || '');
		if (saved === 'auto' || studioMonitorDepths[saved]) { studioDom('#studio_monitor_buffer').val(saved); }
	} catch (e) {}
});

function studioNativeAudio() {
	if (studioNativeBridge !== undefined) { return studioNativeBridge; }
	studioNativeBridge = null;
	try {
		if (window.JawnAudioOboe && typeof window.JawnAudioOboe.load === 'function') {
			var info = JSON.parse(window.JawnAudioOboe.load());
			if (info && info.ok === 1) { studioNativeBridge = window.JawnAudioOboe; }
		}
	} catch (e) { studioNativeBridge = null; }
	return studioNativeBridge;
}

function studioNativeStatus() {
	var bridge = studioNativeAudio();
	if (!bridge) {
		studioNativeListening = false;
		studioEngineListening = false;
		studioListenPollStop();
		studioListenSetActive(false);
		return;
	}
	var data = {};
	try { data = JSON.parse(bridge.stats()); } catch (e) { data = {}; }
	if (!data || data.ok !== 1) {
		studioNativeListening = false;
		studioEngineListening = false;
		studioListenPollStop();
		studioListenSetActive(false);
		studioListenShowError((data && data.error) || studioListenText('the native audio bridge did not answer'));
		return;
	}
	var on = !!(data.running || data.waiting);
	studioListenSetActive(on);
	if (on && data.running && typeof studioInputReleaseForMonitor === 'function') {
		studioInputReleaseForMonitor();
	}
	if (!on) {
		studioNativeListening = false;
		studioEngineListening = false;
		studioListenPollStop();
		if (typeof studioInputResumeAfterMonitor === 'function') { studioInputResumeAfterMonitor(); }
		if (data.error) { studioListenShowError(data.error); }
		else if (data.microphone === false) { studioListenShowError(studioListenText('the microphone permission is not granted')); }
	}
	studioListenRender({ state: data.state, channel: 0, frames: data.frames, native: data });
}

function studioNativeStart(quiet) {
	var bridge = studioNativeAudio();
	if (!bridge) { return; }
	var rate = (typeof studioSampleRate === 'function') ? studioSampleRate() : 48000;
	if (!(rate > 0)) { rate = 48000; }
	var gain = studioDom('#studio_listen_gain').val() || '0.8';
	var answer = {};
	try {
		answer = JSON.parse(bridge.start(String(rate), '192', String(gain)));
	} catch (e) {
		answer = { ok: 0, error: studioListenText('the native audio bridge did not answer') };
	}
	if (answer && answer.ok !== 1 && answer.waiting) {
		studioNativeListening = true;
		studioListenSetActive(true);
		studioListenRender({ state: 'waiting', channel: 0, frames: 0, native: answer });
		studioListenPollStart();
		return;
	}
	if (!answer || answer.ok !== 1) {
		studioNativeListening = false;
		studioListenSetActive(false);
		if (!(quiet && studioListenNotRunning(answer && answer.error))) {
			studioListenShowError((answer && answer.error) || studioListenText('the native audio bridge did not answer'));
		}
		return;
	}
	studioNativeListening = true;
	studioEngineListening = true;
	studioListenSetActive(true);
	studioListenTrack = null;
	if (typeof studioInputReleaseForMonitor === 'function') { studioInputReleaseForMonitor(); }
	studioListenRender({ state: answer.state, channel: 0, frames: answer.frames, native: answer });
	studioListenPollStart();
}

var studioListenTimer = 0;
var studioListenActive = false;

// --- where the live monitor runs ------------------------------------------
// A phone can carry the monitor two ways: Oboe (the HAL's duplex stream, one
// input, no rack) and Direct USB (the interface's own isochronous endpoints,
// the plan's channel, its pedals and the song's master rack). A desktop keeps
// the house engine's ALSA/PipeWire listen. Only paths this device really has
// are offered; `Auto` keeps the old choice (Oboe when the app registers it,
// else the house engine).
var studioUsbListening = false;
var studioUsbListenChannel = 0;
/// The picker's probe while Configure is open: a cable plugged in after the page
/// loaded must appear without a reload.
var studioMonitorProbeTimer = 0;

// The monitor buffer, in ms, as the engine's four depth numbers: capture URBs
// and packets, then output URBs and packets. The capture side stays at 2 ms
// batches (8 URBs x 2 packets), which is what stops the first audio being
// queued behind a long block; the buffer the person chooses is the output
// runway (`out_urbs x out_packets`). The packets per URB keep the refill cadence
// at 4-5 ms rather than 2: this thread is not real-time, and a 2 ms cadence was
// the shape that trimmed on a busy moment. A shorter runway is quicker and
// needs the thread to refill that often.
var studioMonitorDepths = {
	'16': ['8', '2', '4', '4'],
	'12': ['8', '2', '3', '4'],
	'10': ['8', '2', '2', '5'],
	'8': ['8', '2', '2', '4'],
	'4': ['8', '2', '2', '2'],
	'2': ['8', '2', '2', '1']
};

// The control's own value: `auto` or a fixed millisecond setting, remembered
// per device. A page without the select (a test, an older page) falls back to
// the stored value, then to Auto.
function studioMonitorSetting() {
	var select = studioDom('#studio_monitor_buffer');
	var value = select.length ? String(select.val() || '') : '';
	if (value === 'auto' || studioMonitorDepths[value]) { return value; }
	try { value = String(window.localStorage.getItem('jawnos.studio.monitor_buffer') || ''); }
	catch (e) { value = ''; }
	if (value === 'auto' || studioMonitorDepths[value]) { return value; }
	return 'auto';
}

// What Auto settled on here, once it has swept. Empty means it has not run yet.
function studioMonitorAutoSettled() {
	try {
		var value = String(window.localStorage.getItem('jawnos.studio.monitor_settled') || '');
		return studioMonitorDepths[value] ? value : '';
	} catch (e) { return ''; }
}

// The buffer the next start will ask for: the running candidate while Auto is
// sweeping, else what Auto settled on, else the fixed setting.
function studioMonitorBuffer() {
	var setting = studioMonitorSetting();
	if (setting !== 'auto') { return setting; }
	if (studioUsbAuto) { return studioUsbAuto.queue[studioUsbAuto.index]; }
	return studioMonitorAutoSettled() || '8';
}

function studioMonitorDepth() {
	return studioMonitorDepths[studioMonitorBuffer()];
}

// --- Auto, at start ---------------------------------------------------------
// A running take keeps the depth it started with (the kernel owns its URBs), so
// the only way to find the shortest buffer that holds is to start at the
// shortest and step up when the counters say it did not hold. The sweep runs
// once per device: the value it settles on is remembered, and every later start
// goes straight there. Picking Auto again forgets it and sweeps once more.
//
// The decision uses the counters the engine already reports, once per 750 ms
// status poll: `dropped_out` (fifo trims) and `underruns_out` (zero-filled
// packets). Two polls after a baseline is about 1.5 s of running, enough to see
// a steady fault without making the person wait through every step.
var studioUsbAuto = null;
var studioMonitorAutoQueue = ['4', '8', '10', '12', '16'];

function studioAutoBufferBegin() {
	if (studioMonitorSetting() !== 'auto') { return; }
	if (studioUsbAuto || studioMonitorAutoSettled()) { return; }
	studioUsbAuto = { queue: studioMonitorAutoQueue.slice(), index: 0, base: null, ticks: 0 };
}

function studioAutoBufferTick(data) {
	if (!studioUsbAuto) { return; }
	if (!(Number(data.frames_in || 0) > 0)) { return; }
	// A clean window needs evidence the monitor actually played: a take that is
	// still opening, or one whose monitor never started, reports zero packets
	// and zero faults, which must not be read as "this buffer is clean".
	if (!(Number(data.out_packets || 0) > 0)) { return; }
	if (data.monitor_off) { return; }
	var dropped = Number(data.dropped_out || 0);
	var underruns = Number(data.underruns_out || 0);
	// A submit the kernel refused is a fault too: the packet was filled but the
	// endpoint got it late, which is exactly the grit the sweep is looking for.
	var refused = Number(data.out_submit_errors || 0);
	if (!studioUsbAuto.base) {
		studioUsbAuto.base = { dropped: dropped, underruns: underruns, refused: refused };
		studioUsbAuto.ticks = 0;
		return;
	}
	studioUsbAuto.ticks += 1;
	if (studioUsbAuto.ticks < 2) { return; }
	var bad = (dropped - studioUsbAuto.base.dropped) > 0
		|| (underruns - studioUsbAuto.base.underruns) > 0
		|| (refused - studioUsbAuto.base.refused) > 0;
	var candidate = studioUsbAuto.queue[studioUsbAuto.index];
	if (!bad) {
		studioAutoBufferSettle(candidate);
		return;
	}
	if (studioUsbAuto.index + 1 < studioUsbAuto.queue.length) {
		studioUsbAuto.index += 1;
		studioAutoBufferRestart();
		return;
	}
	// Even the longest setting dropped: keep it and say so, rather than sweeping
	// forever on a machine that cannot hold any of them.
	console.log('studio: auto buffer still dropped at ' + candidate + ' ms');
	studioAutoBufferSettle(candidate);
}

function studioAutoBufferSettle(ms) {
	try { window.localStorage.setItem('jawnos.studio.monitor_settled', ms); } catch (e) {}
	console.log('studio: auto buffer settled at ' + ms + ' ms');
	studioUsbAuto = null;
}

function studioAutoBufferRestart() {
	var bridge = studioUsbAudioBridge();
	studioUsbAuto.base = null;
	studioUsbAuto.ticks = 0;
	try { if (bridge) { bridge.usbTakeStop(); } } catch (e) {}
	studioUsbListening = false;
	console.log('studio: auto buffer trying ' + studioUsbAuto.queue[studioUsbAuto.index] + ' ms');
	studioUsbListenStart(false, studioUsbListenChannel, studioSelectedChannel, false);
}

function studioUsbAudioBridge() {
	return (window.JawnAudioEngine && typeof window.JawnAudioEngine.usbTake === 'function')
		? window.JawnAudioEngine : null;
}

function studioUsbAudioDevice() {
	var bridge = studioUsbAudioBridge();
	if (!bridge || typeof bridge.usbAudioDevice !== 'function') { return null; }
	try {
		var data = JSON.parse(bridge.usbAudioDevice());
		return (data && data.ok === true) ? data : null;
	} catch (e) { return null; }
}

function studioMonitorOptions() {
	var options = [{ id: 'auto', label: 'Auto' }];
	if (studioNativeAudio()) { options.push({ id: 'oboe', label: 'Oboe' }); }
	if (studioUsbAudioDevice()) { options.push({ id: 'usb', label: 'Direct USB' }); }
	return options;
}

function studioMonitorBackend() {
	var select = studioDom('#studio_monitor_backend');
	var value = select.length ? String(select.val() || 'auto') : 'auto';
	if (value === 'auto') {
		if (studioNativeAudio()) { return 'oboe'; }
		return 'engine';
	}
	if (value === 'oboe' && !studioNativeAudio()) { return 'engine'; }
	if (value === 'usb' && !studioUsbAudioDevice()) { return 'engine'; }
	return value;
}

// Rebuild the picker from what this device has. A path that disappears (the
// interface unplugged, the app build without the bridge) leaves the old choice
// in place only when it is still offered. An unchanged list is left alone: this
// runs on a short probe while Configure is open, and rebuilding would close the
// select under the person's finger.
function studioMonitorBackendRender() {
	var select = studioDom('#studio_monitor_backend');
	if (!select.length || typeof select.empty !== 'function') { return; }
	var options = studioMonitorOptions();
	var ids = options.map(function (option) { return option.id; }).join(',');
	var note = studioDom('#studio_monitor_backend_note');
	if (note.length) { note.text(studioMonitorBackendNote()); }
	if (select.attr('data-options') === ids) { return; }
	var first = (select.attr('data-options') === undefined);
	select.attr('data-options', ids);
	var current = String(select.val() || 'auto');
	if (first) {
		// The saved choice wins the first build, so the monitor keeps the path the
		// person picked before a reload.
		try {
			var saved = window.localStorage.getItem('jawnos.studio.monitor_backend');
			if (saved) { current = String(saved); }
		} catch (e) {}
	}
	select.empty();
	options.forEach(function (option) {
		select.append($('<option>').attr('value', option.id).text(studioListenText(option.label)));
	});
	var keep = options.some(function (option) { return option.id === current; });
	select.val(keep ? current : 'auto');
}

function studioMonitorProbeStart() {
	if (studioMonitorProbeTimer) { return; }
	studioMonitorProbeTimer = setInterval(studioMonitorBackendRender, 2000);
}

function studioMonitorProbeStop() {
	if (studioMonitorProbeTimer) { clearInterval(studioMonitorProbeTimer); studioMonitorProbeTimer = 0; }
}

// Why a path is or is not in the list. A phone whose interface is still plugged
// into the laptop shows only Auto, which otherwise reads as a missing feature;
// the row says what it is waiting for instead.
function studioMonitorBackendNote() {
	var device = studioUsbAudioDevice();
	var label = device ? studioUsbDeviceLabel(device.device)
		: (studioUsbAudioBridge() ? studioListenText('no USB audio interface is attached') : '');
	// The buffer Auto settled on is the number a person looks for after a sweep,
	// so it belongs beside the picker, not only in the Listen row.
	if (studioMonitorSetting() === 'auto') {
		var settled = studioMonitorAutoSettled();
		var auto = settled
			? ('Auto \u2192 ' + settled + ' ms')
			: ('Auto \u00b7 ' + studioMonitorBuffer() + ' ms');
		return label ? (label + ' \u00b7 ' + auto) : auto;
	}
	return label;
}

// The one line that names the interface the direct path would claim, e.g.
// `USB 08bb:2902` for the UM2. The id is the device's own, so the row cannot
// guess wrong about which card is about to be taken.
function studioUsbDeviceLabel(row) {
	if (!row || row.vendorId === undefined || row.productId === undefined) { return ''; }
	var hex = function (value) {
		var text = (Number(value) >>> 0).toString(16);
		while (text.length < 4) { text = '0' + text; }
		return text;
	};
	return 'USB ' + hex(row.vendorId) + ':' + hex(row.productId);
}

// The plan a direct-USB listen runs: one input, the selected track's rack, and
// the song's master rack. It is the same plan a take records through, so the
// monitor hears the trim, the pedals and the mastering pass the take belongs
// to. Values are the engine's own units (studioEffectNatural). A switched-off
// pedal is omitted, exactly as the take plan omits it: a track insert has no
// footswitch in the plan (only the master rack carries `bypass`), and sending
// one made the whole plan invalid.
function studioUsbListenPlan(listen_channel, ch) {
	var plan = { channel: Number(listen_channel) === 1 ? 1 : 0 };
	var gain = parseFloat(studioDom('#studio_listen_gain').val());
	if (isFinite(gain)) { plan.gain = Math.max(0, Math.min(4, gain)); }
	var strip = studioAudio.channels[(ch === undefined || ch === null) ? studioSelectedChannel : ch];
	if (strip && strip.inserts) {
		strip.inserts.forEach(function (ins) {
			if (!ins || !ins.name || ins.bypassed) { return; }
			if (typeof studioEffectBrowserOnly === 'function' ? studioEffectBrowserOnly(ins.name) : studioEffectKind(ins.name) === 'stereowidener') { return; }
			if (typeof studioEffectKind === 'function' && studioEffectKind(ins.name) === 'loop') { return; }
			var kind = studioEffectKind(ins.name);
			var knobs = {};
			$.each(ins.values || {}, function (control, value) {
				if (control === 'sync' || typeof studioEffectNatural !== 'function') { return; }
				var natural = studioEffectNatural(kind, control, value);
				if (typeof natural === 'number' && isFinite(natural)) { knobs[control] = natural; }
			});
			plan[kind] = knobs;
		});
	}
	var master = (typeof studioEngineMasterList === 'function') ? studioEngineMasterList() : [];
	if (master.length) {
		plan.master = master;
		if (typeof studioEngineMasterValues === 'function') {
			studioEngineMasterValues().forEach(function (entry) {
				if (master.indexOf(entry.name) < 0) { return; }
				if (!plan[entry.name]) { plan[entry.name] = {}; }
				plan[entry.name][entry.control] = entry.value;
			});
		}
	}
	return plan;
}

function studioUsbListenStart(quiet, channel, ch, fallback) {
	var bridge = studioUsbAudioBridge();
	var listen_channel = (channel === undefined || channel === null)
		? studioDom('#studio_listen_input').val() : String(channel);
	if (!bridge) {
		studioListenSetActive(false);
		if (fallback && typeof studioMonitorEngineFallback === 'function') { studioMonitorEngineFallback(); }
		if (!quiet) { studioListenShowError(studioListenText('the app build has no direct USB audio')); }
		return;
	}
	// Build the plan before touching the running take. A pedal added to the
	// track re-arms the Listen, and if the new plan cannot be built the old
	// monitor must keep playing rather than stop and leave nothing.
	var plan;
	try { plan = JSON.stringify(studioUsbListenPlan(listen_channel, ch)); }
	catch (e) {
		studioListenShowError(studioListenText('the monitor plan could not be built') + ': ' + e);
		if (fallback && typeof studioMonitorEngineFallback === 'function') { studioMonitorEngineFallback(); }
		return;
	}
	console.log('studio: usb listen plan', plan);
	// One USB take owns the interface: a re-arm starts a new plan, so the old
	// take is stopped only once the new plan is in hand, and a take this page
	// no longer knows about is cleared too.
	if (studioUsbListening) {
		try { bridge.usbTakeStop(); } catch (e) {}
		studioUsbListening = false;
	}
	// The depth the buffer selector asks for: 2 ms capture batches in every
	// setting, and the chosen output runway. Auto sweeps from the shortest, so
	// this is also where the sweep begins. The engine clamps and answers what it
	// applied, so the row's log is the depth the take really runs.
	studioAutoBufferBegin();
	if (typeof bridge.usbDepth === 'function') {
		var depth = studioMonitorDepth();
		try {
			console.log('studio: usb depth', studioMonitorBuffer() + ' ms',
				bridge.usbDepth(depth[0], depth[1], depth[2], depth[3]));
		} catch (e) {}
	}
	var answer = studioUsbTake(bridge, plan);
	if (answer && answer.ok !== true && /already running/i.test(String(answer.error || ''))) {
		// A take from before a reload (or one the page gave up on) still holds
		// the interface: clear it once and retry the same plan.
		try { bridge.usbTakeStop(); } catch (e) {}
		answer = studioUsbTake(bridge, plan);
	}
	console.log('studio: usb listen answer', answer);
	if (!answer || answer.ok !== true) {
		studioUsbListening = false;
		studioListenPollStop();
		studioListenSetActive(false);
		if (fallback && typeof studioMonitorEngineFallback === 'function') { studioMonitorEngineFallback(); }
		if (!(quiet && studioListenNotRunning(answer && answer.error))) {
			studioListenShowError((answer && answer.error) || studioListenText('the USB monitor did not start'));
		}
		return;
	}
	studioUsbListening = true;
	studioUsbListenChannel = Number(listen_channel) === 1 ? 1 : 0;
	studioEngineListening = true;
	studioListenSetActive(true);
	studioListenChannel = studioUsbListenChannel;
	studioListenTrack = (ch === undefined || ch === null || ch === '') ? null : String(ch);
	if (typeof studioInputReleaseForMonitor === 'function') { studioInputReleaseForMonitor(); }
	studioListenRender({
		state: (answer.state || 'detecting'),
		channel: studioUsbListenChannel,
		frames: 0,
		buffer: studioMonitorBuffer(),
		auto: studioMonitorSetting() === 'auto',
		usb: answer
	});
	studioListenPollStart();
}

// One start call, with the bridge's own failures turned into the answer shape
// the callers already read.
function studioUsbTake(bridge, plan) {
	try { return JSON.parse(bridge.usbTake('0', plan)); }
	catch (e) { return { ok: false, error: studioListenText('the native audio bridge did not answer') }; }
}

function studioUsbStatus() {
	var bridge = studioUsbAudioBridge();
	var data = {};
	if (bridge) { try { data = JSON.parse(bridge.usbTakeStatus()); } catch (e) { data = {}; } }
	if (!data || data.ok !== true) {
		studioUsbListening = false;
		studioEngineListening = false;
		studioListenPollStop();
		studioListenSetActive(false);
		if (typeof studioInputResumeAfterMonitor === 'function') { studioInputResumeAfterMonitor(); }
		studioListenShowError((data && data.error) || studioListenText('the USB monitor did not answer'));
		return;
	}
	studioListenSetActive(true);
	studioAutoBufferTick(data);
	studioListenRender({
		state: (data.state || 'listening'),
		channel: studioUsbListenChannel,
		frames: data.frames_in,
		buffer: studioMonitorBuffer(),
		auto: studioMonitorSetting() === 'auto',
		usb: data
	});
}
// The engine input the running Listen names, so Monitor can tell when another
// track (or another input) has become the one to hear.
var studioListenChannel = null;
// The track whose In chain the running Listen carries. A single-track Listen
// has one rack; a multi-track Listen carries one strip per entry below. Null is
// a Configure Listen, which has no track behind it.
var studioListenTrack = null;
// The strips a multi-track Listen armed, in the order the engine received them:
// `{ track, channel, index }`. A knob for one track addresses its own strip.
var studioListenStrips = [];
// The monitored device tracks that Listen was armed for, as a stable signature.
// Pressing Monitor adds or removes a track and must re-arm the set, even when
// every track shares one interface input.
var studioListenTracksSig = '';

function studioListenText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function studioListenInputText(channel) {
	return (Number(channel) === 1) ? studioListenText('Instrument') : studioListenText('Microphone');
}

function studioListenSetActive(active) {
	studioListenActive = !!active;
	if (!studioListenActive) {
		studioListenChannel = null;
		studioListenTrack = null;
		studioListenStrips = [];
		studioListenTracksSig = '';
	}
	var button = studioDom('#studio_listen_toggle');
	if (button.length) {
		button.attr('aria-pressed', studioListenActive ? 'true' : 'false');
		button.text(studioListenActive ? studioListenText('Listening') : studioListenText('Listen'));
	}
	// The transport's Monitor button is the same live path; when Listen starts
	// or stops, the button says so too.
	if (typeof studioMonitorButtonRender === 'function') { studioMonitorButtonRender(); }
}

function studioListenRender(data) {
	data = data || {};
	var state = (typeof data.state == 'string' && data.state.length) ? data.state : '\u2014';
	studioDom('#studio_listen_state').text(studioListenText('State') + ' ' + state);
	var channel = (typeof data.channel == 'number') ? data.channel : studioDom('#studio_listen_input').val();
	studioDom('#studio_listen_input_text').text(studioListenText('Input') + ' ' + studioListenInputText(channel));
	var frames = (typeof data.frames == 'number' && isFinite(data.frames))
		? String(data.frames) : '\u2014';
	if (data.usb) {
		var usb = data.usb;
		var usbFacts = [studioListenInputText(data.channel)];
		if (usb.monitor_master) { usbFacts.push(studioListenText('Rack') + ' ' + usb.monitor_master); }
		if (data.buffer) {
			usbFacts.push((data.auto ? 'Auto \u2192 ' : '') + data.buffer + ' ms');
		}
		if (usb.out_rate && usb.out_rate.hz) { usbFacts.push(usb.out_rate.hz + ' Hz'); }
		if (typeof usb.dropped_out === 'number') { usbFacts.push(studioListenText('drop') + ' ' + usb.dropped_out); }
		if (typeof usb.underruns_out === 'number') { usbFacts.push('xrun ' + usb.underruns_out); }
		// A refused OUT submit is a hole the counters above cannot see: the URB was
		// filled, so no drop is counted, but the device was fed late.
		if (typeof usb.out_submit_errors === 'number' && usb.out_submit_errors > 0) {
			usbFacts.push('submit ' + usb.out_submit_errors + ' (' + usb.out_submit_errno + ')');
		}
		studioDom('#studio_listen_frames').text(usbFacts.join(' \u00b7 '));
		return;
	}
	if (data.native) {
		var native = data.native;
		var facts = [];
		if (native.sharingMode) { facts.push('share ' + native.sharingMode); }
		if (native.performanceMode) { facts.push('perf ' + native.performanceMode); }
		if (native.sampleRate) { facts.push(native.sampleRate + ' Hz'); }
		if (native.framesPerBurst) { facts.push(native.framesPerBurst + ' fr'); }
		if (typeof native.xRunCount == 'number') { facts.push('xrun ' + native.xRunCount); }
		if (typeof native.systemVolume == 'number') {
			facts.push('vol ' + Math.round(native.systemVolume * 100) + '%'
				+ (native.systemVolumeApplied ? ' engine' : ' mixer'));
		}
		facts.push(studioListenText('Frames') + ' ' + frames);
		studioDom('#studio_listen_frames').text(facts.join(' \u00b7 '));
		return;
	}
	studioDom('#studio_listen_frames').text(studioListenText('Frames') + ' ' + frames);
}

function studioListenPollStart() {
	if (studioListenTimer) { return; }
	studioListenTimer = setInterval(studioListenStatus, 750);
}

function studioListenPollStop() {
	if (studioListenTimer) { clearInterval(studioListenTimer); studioListenTimer = 0; }
}

function studioListenStatus() {
	if (studioUsbListening) { studioUsbStatus(); return; }
	if (studioNativeListening) { studioNativeStatus(); return; }
	if (!studioDom('#studio_listen_toggle').length) { studioListenPollStop(); return; }
	$.ajax({
		url: '/manager/studio/take',
		type: 'POST',
		data: { action: 'status' },
		dataType: 'json',
		success: function (data) {
			data = studioEngineAnswer(data);
			if (data.ok !== true) {
				studioListenPollStop();
				studioListenSetActive(false);
				studioListenShowError(data.error || studioListenText('the audio engine did not answer'));
				return;
			}
			if (data.state === 'listening') {
				studioListenSetActive(true);
				studioListenRender(data);
				studioListenPollStart();
			} else {
				studioListenPollStop();
				studioListenSetActive(false);
				studioListenRender(data);
			}
		},
		error: studioListenFailed
	});
}

function studioListenShowError(text) {
	text = text || '';
	var el = studioDom('#studio_engine_error');
	if (el.length) { el.text(text); }
	// The Monitor button is in the transport, where the error must be visible
	// even when Configure is closed.
	studioDom('#studio_monitor_note').text(text);
}

// `the audio engine is not running on this machine` is not an error when the
// person merely pressed Monitor: the browser path is the fallback, so a quiet
// start leaves the engine's panel alone.
function studioListenNotRunning(error) {
	return /not running/i.test(String(error || ''));
}

function studioListenFailed(xhr, quiet) {
	var data = xhr && xhr.responseJSON;
	studioListenPollStop();
	studioListenSetActive(false);
	if (typeof studioInputResumeAfterMonitor === 'function') { studioInputResumeAfterMonitor(); }
	var error = (data && data.error) ? data.error : studioListenText('the audio engine did not answer');
	if (!(quiet && studioListenNotRunning(error))) { studioListenShowError(error); }
}

// Live listening is one input, not a take: its pedals are the selected
// track's rack, in order and enabled only. A browser input picker cannot show
// an interface the engine owns (WirePlumber hands it over), so this is the
// path a guitar plugged into the UM2 is heard through.
function studioListenInserts(ch) {
	ch = (ch === undefined || ch === null) ? studioSelectedChannel : ch;
	var c = studioAudio.channels[ch];
	if (!c || !c.inserts) { return ''; }
	return c.inserts.filter(function (ins) {
		// the native engine has no stereo widener or stereo panner: an insert
		// list it cannot build must omit the name rather than refuse the whole take
		return ins && !ins.bypassed && studioEffectBuilder(ins.name)
			&& !(typeof studioEffectBrowserOnly === 'function' ? studioEffectBrowserOnly(ins.name) : studioEffectKind(ins.name) === 'stereowidener');
	}).map(function (ins) { return studioEffectKind(ins.name); }).join(',');
}

// The same chain as names, for the per-strip `strips` plan.
function studioListenInsertNames(ch) {
	var list = studioListenInserts(ch);
	return list ? list.split(',') : [];
}

// A stable `track:input` signature for the monitored set. A track moving to
// another input changes the strips even when the set of tracks and the set of
// distinct inputs do not.
function studioMonitorListenSig(tracks) {
	return (tracks || []).map(function (ch) {
		var plug = (typeof studioChannelInput === 'function') ? studioChannelInput(ch) : null;
		var input = (plug && typeof studioInputListenChannel === 'function')
			? Number(studioInputListenChannel(plug)) : 0;
		return String(ch) + ':' + input;
	}).join(',');
}

// Every monitored track whose input is one of the engine's interface inputs,
// in track order so a strip's index is stable. Two tracks may name the same
// input; they are two strips, not one input heard twice.
function studioMonitorListenTracks() {
	var all = (typeof studioMonitoredChannels === 'function') ? studioMonitoredChannels() : [];
	var out = [];
	all.forEach(function (ch) {
		var plug = (typeof studioChannelInput === 'function') ? studioChannelInput(ch) : null;
		if (!plug || typeof studioInputIsDevice !== 'function' || !studioInputIsDevice(plug)) { return; }
		var input = (typeof studioInputListenChannel === 'function') ? Number(studioInputListenChannel(plug)) : 0;
		if (!(input <= 1)) { return; }
		out.push(String(ch));
	});
	out.sort(function (a, b) { return Number(a) - Number(b); });
	return out;
}

// Which strip a track's knob belongs to, or null for the historical single
// listen (whose one strip takes a broadcast param).
function studioListenStripIndex(ch) {
	if (!studioListenStrips || !studioListenStrips.length) { return null; }
	var found = null;
	studioListenStrips.forEach(function (strip) {
		if (String(strip.track) === String(ch)) { found = strip.index; }
	});
	return found;
}

// `channel` and `ch` let Monitor name the input and rack the track's own; the
// Configure Listen control leaves both unset and uses its own pickers. `fallback`
// is Monitor's: when the engine cannot start, the browser capture takes over
// instead of a silent monitor.
function studioListenStart(quiet, channel, ch, fallback, channels) {
	var retried = arguments[5];
	studioListenShowError('');
	var backend = studioMonitorBackend();
	if (backend === 'usb') { studioUsbListenStart(quiet, channel, ch, fallback); return; }
	if (backend === 'oboe' && studioNativeAudio()) { studioNativeStart(quiet); return; }
	var listen_channel = (channel === undefined || channel === null)
		? studioDom('#studio_listen_input').val() : String(channel);
	var listen_gain = studioDom('#studio_listen_gain').val();
	// One strip per monitored track. Two tracks on one input each keep their
	// own chain; several inputs are summed on the engine's output.
	var tracks = (ch === undefined || ch === null || ch === '')
		? [] : studioMonitorListenTracks();
	var strips = [];
	var strip_tracks = [];
	tracks.forEach(function (track) {
		var plug = (typeof studioChannelInput === 'function') ? studioChannelInput(track) : null;
		if (!plug || typeof studioInputIsDevice !== 'function' || !studioInputIsDevice(plug)) { return; }
		var input = (typeof studioInputListenChannel === 'function') ? Number(studioInputListenChannel(plug)) : 0;
		if (!(input <= 1)) { return; }
		strips.push({
			channel: input,
			gain: listen_gain,
			pan: 0,
			inserts: studioListenInsertNames(track)
		});
		strip_tracks.push(String(track));
	});
	var request = {
		action: 'listen_start',
		gain: listen_gain,
		inserts: studioListenInserts(ch)
	};
	// The song's rack, in the same shape the transport sends. The engine runs it
	// after one strip's pan, or once after a multi-strip sum; either way each
	// footswitch is a bypass, so the monitor sounds like the playback.
	var master = (typeof studioEngineMasterList === 'function') ? studioEngineMasterList() : [];
	if (master.length) { request.master_json = JSON.stringify(master); }
	var values = (typeof studioEngineMasterValues === 'function') ? studioEngineMasterValues() : [];
	if (values.length) { request.master_values_json = JSON.stringify(values); }
	if (strips.length > 1) {
		// A per-track Listen: one strip each, so duplicate inputs and different
		// chains are both expressible. The rack rides the plan and runs after
		// the sum.
		request.strips_json = JSON.stringify(strips);
		delete request.inserts;
	}
	else {
		request.channel = listen_channel;
	}
	// Monitor wants its input alone; the standalone Listen keeps the house mix.
	if (fallback) { request.system = 0; }
	$.ajax({
		url: '/manager/studio/take',
		type: 'POST',
		data: request,
		dataType: 'json',
		success: function (data) {
			data = studioEngineAnswer(data);
			if (data.ok !== true) {
				// A busy socket is a wait, not an absent engine: retry the same
				// Listen once before the browser path is blamed.
				if (!retried && typeof studioEngineBusy === 'function' && studioEngineBusy(data)) {
					setTimeout(function () { studioListenStart(quiet, channel, ch, fallback, channels, true); }, 150);
					return;
				}
				studioListenSetActive(false);
				if (fallback && typeof studioMonitorEngineFallback === 'function') { studioMonitorEngineFallback(); }
				if (!(quiet && studioListenNotRunning(data.error))) {
					studioListenShowError(data.error || studioListenText('the audio engine did not answer'));
				}
				studioListenRender(data);
				return;
			}
			studioEngineListening = true;
			studioListenSetActive(true);
			studioListenChannel = (typeof data.channel === 'number') ? data.channel : Number(listen_channel);
			studioListenTrack = (ch === undefined || ch === null || ch === '') ? null : String(ch);
			studioListenStrips = (strips.length > 1)
				? strip_tracks.map(function (track, index) {
					return { track: track, channel: strips[index].channel, index: index };
				})
				: [];
			studioListenTracksSig = studioMonitorListenSig(strip_tracks);
			// The engine armed the insert names, not their knob positions. Push the
			// values the board already shows now that the Listen is the live path, so
			// the monitor starts with this track's settings rather than the builders'
			// defaults. A re-arm (a pedal added, moved or stomped) starts here too.
			if (typeof studioEnginePushInsertValues === 'function') {
				if (studioListenStrips.length) {
					studioListenStrips.forEach(function (strip) { studioEnginePushInsertValues(strip.track); });
				}
				else {
					studioEnginePushInsertValues((ch === undefined || ch === null || ch === '') ? studioSelectedChannel : ch);
				}
			}
			if (typeof studioInputReleaseForMonitor === 'function') { studioInputReleaseForMonitor(); }
			studioListenRender(data);
			studioListenPollStart();
		},
		error: function (xhr) {
			var answer = xhr && xhr.responseJSON;
			if (!retried && typeof studioEngineBusy === 'function' && studioEngineBusy(answer)) {
				setTimeout(function () { studioListenStart(quiet, channel, ch, fallback, channels, true); }, 150);
				return;
			}
			studioListenFailed(xhr, quiet);
			if (fallback && typeof studioMonitorEngineFallback === 'function') { studioMonitorEngineFallback(); }
		}
	});
}

// `next_channel`/`ch` let Monitor move the Listen to another track's input
// after the engine has stopped the old one; `next_channels` carries the whole
// monitored set when several device inputs are heard at once.
function studioListenStop(next_channel, ch, next_channels) {
	// The direct-USB take is stopped whenever that is the chosen path, not only
	// when this page believes it is running: a take that outlived a reload (or a
	// half-finished re-arm) would otherwise keep the interface and every new
	// Listen would be refused with "already running". Stopping an idle holder is
	// a no-op, so this is safe on a path with no take.
	if (studioUsbListening || studioMonitorBackend() === 'usb') {
		var usb = studioUsbAudioBridge();
		studioUsbListening = false;
		studioEngineListening = false;
		studioUsbListenChannel = 0;
		studioListenPollStop();
		studioListenSetActive(false);
		if (typeof studioInputResumeAfterMonitor === 'function') { studioInputResumeAfterMonitor(); }
		if (usb) { try { usb.usbTakeStop(); } catch (e) {} }
		if (next_channel !== undefined) { studioListenStart(false, next_channel, ch, true, next_channels); }
		return;
	}
	if (studioNativeListening) {
		var bridge = studioNativeAudio();
		studioNativeListening = false;
		studioEngineListening = false;
		studioListenPollStop();
		studioListenSetActive(false);
		if (typeof studioInputResumeAfterMonitor === 'function') { studioInputResumeAfterMonitor(); }
		if (bridge) { try { bridge.stop(); } catch (e) {} }
		if (next_channel !== undefined) { studioListenStart(false, next_channel, ch, true, next_channels); }
		return;
	}
	$.ajax({
		url: '/manager/studio/take',
		type: 'POST',
		data: { action: 'listen_stop' },
		dataType: 'json',
		success: function (data) {
			studioListenPollStop();
			studioListenSetActive(false);
			if (typeof studioInputResumeAfterMonitor === 'function') { studioInputResumeAfterMonitor(); }
			data = studioEngineAnswer(data);
			if (data.ok !== true) {
				studioListenShowError(data.error || studioListenText('the audio engine did not answer'));
				return;
			}
			studioEngineListening = false;
			studioListenRender(data);
			if (next_channel !== undefined) { studioListenStart(false, next_channel, ch, true, next_channels); }
		},
		error: studioListenFailed
	});
}

function studioListenToggle() {
	if (studioListenActive) { studioListenStop(); }
	else { studioListenStart(); }
}

function studioListenParam(value) {
	if (!studioListenActive) { return; }
	if (studioNativeListening) {
		var bridge = studioNativeAudio();
		if (bridge) { try { bridge.setGain(value); } catch (e) {} }
		return;
	}
	$.ajax({
		url: '/manager/studio/take',
		type: 'POST',
		data: { action: 'param', target: 'listen', name: 'gain', value: value },
		dataType: 'json',
		success: function (data) {
			data = studioEngineAnswer(data);
			if (data.ok !== true) {
				studioListenShowError(data.error || studioListenText('the audio engine did not answer'));
				return;
			}
			studioListenRender(data);
		},
		error: studioListenFailed
	});
}

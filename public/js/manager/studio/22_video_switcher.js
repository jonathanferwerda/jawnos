// ---- video switcher ---------------------------------------------------------
// The Video panel's program picture is the engine's preview. This part lists
// every video take in the song, then Test pattern and Music, and takes the
// chosen source to the program.
//
// While a preview runs, choosing a source asks the engine to switch in place:
// the socket, the canvas and the plan's effects stay put, and Cut/Fade/Wipe run
// in the engine's mixer. When the engine cannot take the switch (or is not
// running), the older path stops the preview, plans the source and starts
// again, drawing the fade or wipe here over the new frame.

var studioVideoSwitchMode = 'cut';
var studioVideoTransition = null;
// The manager's sentence for a take that only exists as a browser blob. Saying
// it here keeps the socket closed on a source the server cannot read.
var studioVideoSwitcherBlobText = 'The take is still a browser blob; save or import it as a server file first';

function studioVideoSwitcherText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function studioVideoSwitcherStatus(text) {
	var status = $('#studio_video_status');
	if (status.length) { status.text(text || ''); }
}

function studioVideoSwitcherNow() {
	if (typeof performance !== 'undefined' && performance.now) { return performance.now(); }
	return Date.now();
}

// A take is server-backed when the manager can resolve it: a recorded take URL,
// an imported file link, or the serverSrc an upload sets. Anything else (a blob
// in particular) stays in this browser and cannot feed the engine.
function studioVideoSwitcherServerSrc(take) {
	if (!take) { return ''; }
	// An upload's own serverSrc is already the server's URL.
	var server = String(take.serverSrc || '');
	if (server && !/^blob:/i.test(server)) { return server; }
	var src = String(take.src || '');
	if (!src) { return ''; }
	if (/^blob:/i.test(src)) { return ''; }
	if (/^\/manager\/studio\/take_file(?:\?|$)/i.test(src)) { return src; }
	if (/^\/file_open(?:\?|$)/i.test(src)) { return src; }
	return '';
}

// Every video take in the song, in track and then timeline order. A recording
// still in progress is not a source: its file is not finished yet.
function studioVideoSwitcherVideoTakes() {
	var rows = [];
	var channels = [];
	$.each(mixer, function (ch) {
		if (/^[0-9]+$/.test(String(ch))) { channels.push(String(ch)); }
	});
	channels.sort(function (a, b) { return Number(a) - Number(b); });
	$.each(channels, function (_, ch) {
		var media = mixer[ch] && mixer[ch].media;
		if (!media || !media.out) { return; }
		var track = 'Track ' + ch;
		var input = $('.studio_track_name[channel="' + ch + '"]');
		if (input.length) {
			var named = $.trim(String(input.val() || ''));
			if (named) { track = named; }
		}
		$.each(media.out, function (ir, take) {
			if (!take) { return; }
			var encoding = String(take.encoding || '');
			if (!/video/i.test(encoding) || /recording/i.test(encoding)) { return; }
			if (String(take.status || '') === 'recording') { return; }
			rows.push({
				ch: Number(ch),
				index: Number(ir),
				take: take,
				track: track,
				name: (typeof studioMediaTakeName === 'function')
					? studioMediaTakeName(ch, take, ir)
					: ('Take ' + (Number(ir) + 1)),
				src: studioVideoSwitcherServerSrc(take)
			});
		});
	});
	rows.sort(function (a, b) { return (a.ch - b.ch) || (a.index - b.index); });
	// A take the engine recorded during a preview is not in the song yet, but it
	// is a server file the engine can play now, so it joins the list last as a
	// Recording row. One still being written is not a source.
	if (typeof studioVideoEngineRecordings !== 'undefined' && studioVideoEngineRecordings) {
		$.each(studioVideoEngineRecordings, function (_, recording) {
			if (!recording) { return; }
			if (String(recording.status || '') === 'recording') { return; }
			var recordingSrc = studioVideoSwitcherServerSrc(recording);
			if (!recordingSrc) { return; }
			rows.push({
				ch: 0,
				index: 0,
				take: recording,
				track: 'Recording',
				name: String(recording.name || 'Video take'),
				src: recordingSrc
			});
		});
	}
	return rows;
}

// Rebuild the take half of the source list. Test pattern and Music are stable
// markup; only the song's takes are replaced.
function studioVideoSwitcherRender() {
	var list = $('#studio_video_take_sources');
	if (!list.length) { return; }
	list.empty();
	var rows = studioVideoSwitcherVideoTakes();
	if (!rows.length) {
		$('<span class="studio_video_sources_empty"></span>')
			.text(studioVideoSwitcherText('No video takes in this song.'))
			.appendTo(list);
		return;
	}
	$.each(rows, function (_, row) {
		var button = $('<button type="button" class="studio_video_source studio_video_source_take hover"></button>');
		button.attr({
			'data-video-kind': 'take',
			'data-video-src': row.src || String((row.take && (row.take.src || row.take.serverSrc)) || ''),
			'data-video-label': row.track + ' · ' + row.name,
			'data-video-selectable': row.src ? '1' : '0',
			'aria-pressed': 'false'
		});
		if (!row.src) { button.addClass('studio_video_source_off'); }
		$('<span class="studio_video_source_track"></span>').text(row.track).appendTo(button);
		$('<span class="studio_video_source_name"></span>').text(row.name).appendTo(button);
		list.append(button);
	});
}

function studioVideoSwitcherCapture() {
	if (typeof studioVideoEngineRunning === 'undefined' || !studioVideoEngineRunning) { return null; }
	var canvas = document.getElementById('studio_video_engine');
	if (!canvas || !canvas.width || !canvas.height) { return null; }
	var copy = document.createElement('canvas');
	copy.width = canvas.width;
	copy.height = canvas.height;
	var ctx = copy.getContext('2d');
	if (!ctx) { return null; }
	try { ctx.drawImage(canvas, 0, 0); } catch (e) { return null; }
	return copy;
}

// Put the last good frame back when the new source never starts. The failure
// sentence is already in the status line, put there by the engine part.
function studioVideoSwitcherRestore(hold) {
	studioVideoTransition = null;
	if (!hold) { return; }
	var canvas = document.getElementById('studio_video_engine');
	if (!canvas) { return; }
	var ctx = canvas.getContext('2d');
	if (!ctx) { return; }
	try { ctx.drawImage(hold, 0, 0, canvas.width, canvas.height); } catch (e) {}
	$(canvas).css('display', '');
}

function studioVideoSwitcherDuration() {
	var value = parseFloat($('#studio_video_switch_duration').val());
	if (!isFinite(value) || value <= 0) { value = 0.5; }
	return Math.max(0.1, Math.min(5, value));
}

// The wipe's edge comes from the switcher's own controls when the panel offers
// them, and from the FX rack's wipe controls the FX part already builds
// otherwise. A page with neither still gets the engine's own defaults.
function studioVideoSwitcherWipe(kind, fallback) {
	var own = $('#studio_video_switch_' + kind).val();
	if (own !== undefined && own !== null && String(own).length) { return String(own); }
	var fx = $('#studio_video_fx_wipe_' + kind).val();
	if (fx !== undefined && fx !== null && String(fx).length) { return String(fx); }
	return fallback;
}

// The transition the engine should run, built from the Cut/Fade/Wipe and
// Duration controls. The engine keeps the plan's effects and timeline across
// it, so only the program source changes.
function studioVideoSwitcherTransition() {
	var mode = (studioVideoSwitchMode === 'fade' || studioVideoSwitchMode === 'wipe' || studioVideoSwitchMode === 'blend')
		? studioVideoSwitchMode : 'cut';
	var duration = studioVideoSwitcherDuration();
	var transition = {
		kind: mode,
		duration_ms: Math.round(duration * 1000)
	};
	if (mode === 'wipe') {
		transition.direction = studioVideoSwitcherWipe('direction', 'left');
		transition.feather = parseInt(studioVideoSwitcherWipe('feather', '0'), 10) || 0;
	}
	if (mode === 'blend') {
		transition.mode = String($('#studio_video_blend_mode').val() || 'multiply');
	}
	return transition;
}

// The older path: drop the preview, plan the chosen source, start it, and draw
// the transition here in this window. Used for a first start and whenever the
// engine cannot take a switch.
function studioVideoSwitcherFallback(source, transition, hold, label) {
	// The old preview goes first, so the engine never holds two sockets.
	if (typeof studioVideoEngineStop === 'function') { studioVideoEngineStop(); }
	var started = studioVideoEngineStart(source, {
		fail: function () { studioVideoSwitcherRestore(hold); }
	});
	if (!started) {
		studioVideoSwitcherRestore(hold);
		return false;
	}
	// A fade, wipe or blend with no previous frame is just a cut.
	var mode = transition && transition.kind;
	if ((mode === 'fade' || mode === 'wipe' || mode === 'blend') && hold) {
		studioVideoTransition = {
			mode: mode,
			blend: transition && transition.mode,
			old: hold,
			duration: studioVideoSwitcherDuration(),
			start: studioVideoSwitcherNow()
		};
	}
	else { studioVideoTransition = null; }
	studioVideoSwitcherStatus(label || '');
	return true;
}

function studioVideoSwitcherSwitch(source, label) {
	if (typeof studioVideoEngineStart !== 'function') { return false; }
	var transition = studioVideoSwitcherTransition();
	var hold = studioVideoSwitcherCapture();
	// A running preview takes the new source through the engine's mixer: the
	// socket, canvas and plan FX stay put, and the transition runs on the
	// server. A refused switch (or no engine) hands the work to the fallback.
	if (typeof studioVideoEngineRunning !== 'undefined' && studioVideoEngineRunning
		&& typeof studioVideoEngineSwitch === 'function') {
		var queued = studioVideoEngineSwitch(source, transition, {
			ok: function () {
				studioVideoTransition = null;
				studioVideoSwitcherStatus(label || '');
			},
			fail: function () {
				studioVideoSwitcherFallback(source, transition, hold, label);
			}
		});
		if (queued) { return true; }
	}
	return studioVideoSwitcherFallback(source, transition, hold, label);
}

function studioVideoSwitcherChoose(button) {
	var kind = String(button.attr('data-video-kind') || '');
	var label = String(button.attr('data-video-label') || $.trim(button.text()) || '');
	$('#studio_video_sources .studio_video_source')
		.removeClass('studio_video_source_selected')
		.attr('aria-pressed', 'false');
	button.addClass('studio_video_source_selected').attr('aria-pressed', 'true');
	if (kind === 'take' && button.attr('data-video-selectable') !== '1') {
		studioVideoSwitcherStatus(studioVideoSwitcherText(studioVideoSwitcherBlobText));
		return false;
	}
	var source = null;
	if (kind === 'test') { source = { kind: 'test' }; }
	else if (kind === 'music') { source = { kind: 'music' }; }
	else if (kind === 'take') {
		var src = String(button.attr('data-video-src') || '');
		if (!src) {
			studioVideoSwitcherStatus(studioVideoSwitcherText(studioVideoSwitcherBlobText));
			return false;
		}
		source = { kind: 'take', src: src };
	}
	else { return false; }
	return studioVideoSwitcherSwitch(source, label);
}

// The engine part calls this after each new JVID frame. The outgoing frame is
// painted over the new one, fading out (Fade) or uncovering it left to right
// (Wipe), until the Duration has passed.
function studioVideoEngineTransitionFrame(ctx, width, height) {
	var transition = studioVideoTransition;
	if (!transition || !transition.old || !width || !height) { return; }
	var elapsed = studioVideoSwitcherNow() - transition.start;
	var progress = transition.duration > 0 ? elapsed / transition.duration : 1;
	if (!(progress < 1)) { studioVideoTransition = null; return; }
	if (progress < 0) { progress = 0; }
	ctx.save();
	if (transition.mode === 'fade') {
		ctx.globalAlpha = 1 - progress;
		ctx.drawImage(transition.old, 0, 0, width, height);
	}
	else if (transition.mode === 'wipe') {
		ctx.beginPath();
		ctx.rect(0, 0, Math.max(0, width * (1 - progress)), height);
		ctx.clip();
		ctx.drawImage(transition.old, 0, 0, width, height);
	}
	else if (transition.mode === 'blend') {
		// The browser fallback uses the canvas compositor; the engine uses its
		// own integer blend, so the two paths agree on the visible modes.
		var ops = {
			multiply: 'multiply',
			screen: 'screen',
			overlay: 'overlay',
			add: 'lighter',
			difference: 'difference'
		};
		ctx.globalCompositeOperation = ops[transition.blend] || 'multiply';
		ctx.globalAlpha = 1 - progress;
		ctx.drawImage(transition.old, 0, 0, width, height);
		ctx.globalCompositeOperation = 'source-over';
	}
	ctx.restore();
}

// The engine part clears the transition whenever a preview stops or a start
// fails, so a stopped switch can never paint over the next one.
function studioVideoEngineTransitionReset() {
	studioVideoTransition = null;
}

$(document).on('click', '#studio_video_switcher .studio_video_switch', function (e) {
	e.preventDefault();
	var mode = String($(this).attr('data-video-switch') || 'cut');
	studioVideoSwitchMode = (mode === 'fade' || mode === 'wipe' || mode === 'blend') ? mode : 'cut';
	$('#studio_video_switcher .studio_video_switch').each(function () {
		$(this).attr('aria-pressed',
			$(this).attr('data-video-switch') === studioVideoSwitchMode ? 'true' : 'false');
	});
});

$(document).on('click', '#studio_video_sources .studio_video_source', function (e) {
	e.preventDefault();
	studioVideoSwitcherChoose($(this));
});

// The take list changes when media is imported or a take is recorded, so refresh
// it when the panel is opened and when the Media sheet is rebuilt.
$(document).on('click', '.studio_panel_task[data-panel="video"]', function () {
	setTimeout(studioVideoSwitcherRender, 0);
});
$(document).on('click', '#studio_media_refresh, #studio_media_close', function () {
	setTimeout(studioVideoSwitcherRender, 0);
});

$(function () { studioVideoSwitcherRender(); });

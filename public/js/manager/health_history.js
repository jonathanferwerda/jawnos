/* History animation for Health. health.js calls healthPillChanged on every pill
   change and reads the window's glow provider when it draws the body; this file
   fills both.

   The History pill gets a play/pause button, a scrub slider and a time label.
   While its playhead runs, the provider returns only the experiences the
   playhead has reached, so the glows accumulate across the selected span.
   Every piece of that playback - the timer, the playhead, the last visible
   signature - belongs to one window and lives in its healthState() under the
   `.wind` id. The experiences themselves are the server's record and stay
   page-wide.

   The whole template is re-rendered on an unlock, so the controls are rebuilt
   from healthPillChanged whenever they are missing; every handler is delegated
   from the document so a rebuild never leaves a stale one behind. */

// A full span takes about eight seconds, whatever the span is.
var healthAnimDurationMs = 8000;
var healthAnimTickMs = 60;

function healthAnimState(win) {
	return healthState(healthWindowFor(win)) || healthScratchState();
}

function healthAnimEnabled(win) {
	var w = healthWind(win);
	return w.length > 0 && healthSelect(w, '#health').length > 0;
}

// The page's "now" is fixed by the server on data-now; fall back to the clock
// only if it is missing.
function healthAnimNow(win) {
	var root = healthSelect(win, '#health');
	if (!root.length) { return 0; }
	return parseInt(root.attr('data-now') || '0', 10) || Date.now();
}

function healthAnimRange(win) {
	var now = healthAnimNow(win);
	var st = healthAnimState(win);
	var span = healthSpanMs[st.healthSpan] || healthSpanMs.day;
	return { start: now - span, end: now };
}

function healthAnimStopTimer(win) {
	var st = healthState(healthWind(win));
	if (st && st.healthAnimTimer) {
		clearInterval(st.healthAnimTimer);
		st.healthAnimTimer = null;
	}
}

// The experiences inside the selected span that the playhead has reached. The
// lower bound keeps an old record from showing up before the span begins; the
// upper bound is the playhead itself.
function healthAnimVisible(win) {
	var st = healthAnimState(win);
	var ph = st.healthAnimPlayhead;
	if (ph === null || ph === undefined) { return healthExperiences.slice(); }
	var r = healthAnimRange(win);
	var out = [];
	$.each(healthExperiences, function(i, e) {
		var ts = parseFloat(e.ts) || 0;
		if (ts >= r.start && ts <= ph) { out.push(e); }
	});
	return out;
}

// healthDrawFigure calls this instead of reading healthExperiences directly.
function healthAnimProvider(win) {
	if (!healthAnimEnabled(win)) { return []; }
	return healthAnimVisible(win);
}

function healthAnimSignature(list) {
	var parts = [];
	$.each(list, function(i, e) {
		parts.push(String(e.ts) + ':' + String(e.kind) + ':' + String(e.zone));
	});
	return parts.join('|');
}

// Redraw only when crossing an experience changes the visible set, not on every
// animation frame.
function healthAnimRedrawIfChanged(win) {
	if (!healthAnimEnabled(win)) { return; }
	var st = healthAnimState(win);
	var sig = healthAnimSignature(healthAnimVisible(win));
	if (sig === st.healthAnimLastSig) { return; }
	st.healthAnimLastSig = sig;
	healthDrawFigure(win);
}

function healthAnimSyncUi(win) {
	if (!healthAnimEnabled(win)) { return; }
	var st = healthAnimState(win);
	if (st.healthAnimPlayhead !== null && st.healthAnimPlayhead !== undefined) {
		var r = healthAnimRange(win);
		var range = healthSelect(win, '#health_playhead');
		if (range.length && r.end > r.start) {
			var frac = (st.healthAnimPlayhead - r.start) / (r.end - r.start);
			range.val(Math.round(healthClamp(frac, 0, 1) * 1000));
		}
		var time = healthSelect(win, '#health_anim_time');
		if (time.length) {
			var when = '';
			try { when = new Date(parseInt(st.healthAnimPlayhead, 10)).toLocaleString(); } catch (e) {}
			time.text(when);
		}
	}
	var play = healthSelect(win, '#health_play');
	if (play.length) { play.text(st.healthAnimPlaying ? healthT('Pause') : healthT('Play')); }
}

// Build the controls if a re-render (or the first visit) left them missing.
function healthAnimEnsureControls(win) {
	var panel = healthSelect(win, '#health_history');
	if (!panel.length) { return false; }
	if (healthSelect(win, '#health_anim').length) { return true; }
	var bar = $('<div class="health_actions" id="health_anim"></div>');
	bar.attr('style', 'align-items:center;flex-wrap:nowrap');
	var play = $('<button type="button" class="health_action" id="health_play"></button>');
	play.text(healthT('Play'));
	var range = $('<input type="range" id="health_playhead" min="0" max="1000" step="1">');
	range.attr('style', 'flex:1 1 auto;min-width:80px;margin:0 8px');
	range.attr('aria-label', healthT('Time playhead'));
	var time = $('<span class="health_time" id="health_anim_time"></span>');
	bar.append(play).append(range).append(time);
	var list = healthSelect(win, '#health_history_list');
	if (list.length) { bar.insertBefore(list); }
	else { panel.append(bar); }
	return true;
}

function healthAnimStart(win) {
	var w = healthWind(win);
	if (!healthAnimEnabled(w)) { healthAnimStopTimer(w); return; }
	var st = healthAnimState(w);
	var r = healthAnimRange(w);
	// Starting from the end (the default) replays the span from its beginning;
	// starting mid-span resumes from the playhead.
	if (st.healthAnimPlayhead === null || st.healthAnimPlayhead === undefined
		|| st.healthAnimPlayhead >= r.end) {
		st.healthAnimPlayhead = r.start;
	}
	st.healthAnimFrom = st.healthAnimPlayhead;
	st.healthAnimTo = r.end;
	st.healthAnimStartedAt = Date.now();
	st.healthAnimPlaying = true;
	st.healthAnimLastSig = null;
	healthAnimSyncUi(w);
	healthAnimRedrawIfChanged(w);
	healthAnimStopTimer(w);
	st.healthAnimTimer = setInterval(function() { healthAnimTick(w); }, healthAnimTickMs);
}

function healthAnimPause(win) {
	var w = healthWind(win);
	var st = healthAnimState(w);
	healthAnimStopTimer(w);
	st.healthAnimPlaying = false;
	healthAnimSyncUi(w);
}

function healthAnimTick(win) {
	var w = healthWind(win);
	// The window may have closed while the timer ran.
	if (!healthAnimEnabled(w)) { healthAnimPause(w); return; }
	var st = healthAnimState(w);
	var r = healthAnimRange(w);
	var span = r.end - r.start;
	if (span <= 0) { healthAnimPause(w); return; }
	var rate = span / healthAnimDurationMs;
	var ph = st.healthAnimFrom + (Date.now() - st.healthAnimStartedAt) * rate;
	if (ph > st.healthAnimTo) { ph = st.healthAnimTo; }
	st.healthAnimPlayhead = ph;
	healthAnimSyncUi(w);
	healthAnimRedrawIfChanged(w);
	if (ph >= st.healthAnimTo) { healthAnimPause(w); }
}

// health.js calls this on every pill change. History installs the animation and
// defaults the playhead to the end of the span (the body shows the whole span);
// any other pill tears it down and restores the current glows.
//
// Nothing here starts playback on its own: prefers-reduced-motion users are
// never auto-played, and the slider works for them (and everyone) regardless.
function healthPillChanged(pill, win) {
	var w = healthWindowFor(win);
	if (!w.length) { return; }
	var st = healthState(w);
	if (!st) { return; }
	if (pill === 'history') {
		if (!healthAnimEnabled(w)) { healthAnimStopTimer(w); return; }
		if (!healthAnimEnsureControls(w)) { healthAnimStopTimer(w); return; }
		var r = healthAnimRange(w);
		if (!st.healthAnimPlaying) { st.healthAnimPlayhead = r.end; }
		st.healthGlowProvider = healthAnimProvider;
		st.healthAnimLastSig = null;
		healthAnimSyncUi(w);
		healthDrawFigure(w);
		return;
	}
	healthAnimStopTimer(w);
	st.healthAnimPlaying = false;
	st.healthGlowProvider = null;
	if (healthAnimEnabled(w)) { healthDrawFigure(w); }
}

// Play / pause.
$(document).on('click', '#health_play', function() {
	var win = healthWindowFor(this);
	var st = healthAnimState(win);
	if (st.healthAnimPlaying) { healthAnimPause(win); }
	else { healthAnimStart(win); }
});

// Scrubbing stops playback and draws the body at the chosen moment.
$(document).on('input change', '#health_playhead', function() {
	var win = healthWindowFor(this);
	if (!healthAnimEnabled(win)) { healthAnimStopTimer(win); return; }
	var st = healthAnimState(win);
	healthAnimStopTimer(win);
	st.healthAnimPlaying = false;
	var r = healthAnimRange(win);
	var frac = (parseFloat($(this).val()) || 0) / 1000;
	st.healthAnimPlayhead = r.start + healthClamp(frac, 0, 1) * (r.end - r.start);
	st.healthAnimLastSig = null;
	healthAnimSyncUi(win);
	healthDrawFigure(win);
});

// A span chip restarts the animation from the span's beginning. health.js also
// listens for this click and updates the window's span; read the chip rather
// than the state so order does not matter, then redraw at that span's start.
$(document).on('click', '#health_history [data-span]', function() {
	var win = healthWindowFor(this);
	if (!healthAnimEnabled(win)) { healthAnimStopTimer(win); return; }
	var st = healthAnimState(win);
	var span = $(this).attr('data-span') || 'day';
	var spanMs = healthSpanMs[span] || healthSpanMs.day;
	healthAnimStopTimer(win);
	st.healthAnimPlaying = false;
	st.healthAnimPlayhead = healthAnimNow(win) - spanMs;
	st.healthAnimLastSig = null;
	healthAnimSyncUi(win);
	healthDrawFigure(win);
});

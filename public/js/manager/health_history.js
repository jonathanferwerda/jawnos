/* History animation for Health. health.js calls healthPillChanged on every pill
   change and reads healthGlowProvider when it draws the body; this file fills
   both.

   The History pill gets a play/pause button, a scrub slider and a time label.
   While its playhead runs, healthGlowProvider returns only the experiences the
   playhead has reached, so the glows accumulate across the selected span.

   The whole template is re-rendered on an unlock, so the controls are rebuilt
   from healthPillChanged whenever they are missing; every handler is delegated
   from the document so a rebuild never leaves a stale one behind. */

// The playhead is an absolute timestamp (ms). A null playhead means "show every
// experience", which is what a non-History pill wants.
var healthAnimTimer = null;
var healthAnimPlaying = false;
var healthAnimPlayhead = null;
var healthAnimFrom = 0;
var healthAnimTo = 0;
var healthAnimStartedAt = 0;
var healthAnimLastSig = null;
// A full span takes about eight seconds, whatever the span is.
var healthAnimDurationMs = 8000;
var healthAnimTickMs = 60;

function healthAnimEnabled() {
	return $('#health').length > 0;
}

// The page's "now" is fixed by the server on data-now; fall back to the clock
// only if it is missing.
function healthAnimNow() {
	var root = $('#health');
	if (!root.length) { return 0; }
	return parseInt(root.attr('data-now') || '0', 10) || Date.now();
}

function healthAnimRange() {
	var now = healthAnimNow();
	var span = healthSpanMs[healthSpan] || healthSpanMs.day;
	return { start: now - span, end: now };
}

function healthAnimStopTimer() {
	if (healthAnimTimer) { clearInterval(healthAnimTimer); healthAnimTimer = null; }
}

// The experiences inside the selected span that the playhead has reached. The
// lower bound keeps an old record from showing up before the span begins; the
// upper bound is the playhead itself.
function healthAnimVisible() {
	var ph = healthAnimPlayhead;
	if (ph === null || ph === undefined) { return healthExperiences.slice(); }
	var r = healthAnimRange();
	var out = [];
	$.each(healthExperiences, function(i, e) {
		var ts = parseFloat(e.ts) || 0;
		if (ts >= r.start && ts <= ph) { out.push(e); }
	});
	return out;
}

// healthDrawFigure calls this instead of reading healthExperiences directly.
function healthAnimProvider() {
	if (!healthAnimEnabled()) { return []; }
	return healthAnimVisible();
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
function healthAnimRedrawIfChanged() {
	if (!healthAnimEnabled()) { return; }
	var sig = healthAnimSignature(healthAnimVisible());
	if (sig === healthAnimLastSig) { return; }
	healthAnimLastSig = sig;
	healthDrawFigure();
}

function healthAnimSyncUi() {
	if (!healthAnimEnabled()) { return; }
	if (healthAnimPlayhead !== null && healthAnimPlayhead !== undefined) {
		var r = healthAnimRange();
		var range = $('#health_playhead');
		if (range.length && r.end > r.start) {
			var frac = (healthAnimPlayhead - r.start) / (r.end - r.start);
			range.val(Math.round(healthClamp(frac, 0, 1) * 1000));
		}
		var time = $('#health_anim_time');
		if (time.length) {
			var when = '';
			try { when = new Date(parseInt(healthAnimPlayhead, 10)).toLocaleString(); } catch (e) {}
			time.text(when);
		}
	}
	var play = $('#health_play');
	if (play.length) { play.text(healthAnimPlaying ? healthT('Pause') : healthT('Play')); }
}

// Build the controls if a re-render (or the first visit) left them missing.
function healthAnimEnsureControls() {
	var panel = $('#health_history');
	if (!panel.length) { return false; }
	if ($('#health_anim').length) { return true; }
	var bar = $('<div class="health_actions" id="health_anim"></div>');
	bar.attr('style', 'align-items:center;flex-wrap:nowrap');
	var play = $('<button type="button" class="health_action" id="health_play"></button>');
	play.text(healthT('Play'));
	var range = $('<input type="range" id="health_playhead" min="0" max="1000" step="1">');
	range.attr('style', 'flex:1 1 auto;min-width:80px;margin:0 8px');
	range.attr('aria-label', healthT('Time playhead'));
	var time = $('<span class="health_time" id="health_anim_time"></span>');
	bar.append(play).append(range).append(time);
	var list = panel.find('#health_history_list');
	if (list.length) { bar.insertBefore(list); }
	else { panel.append(bar); }
	return true;
}

function healthAnimStart() {
	if (!healthAnimEnabled()) { healthAnimStopTimer(); return; }
	var r = healthAnimRange();
	// Starting from the end (the default) replays the span from its beginning;
	// starting mid-span resumes from the playhead.
	if (healthAnimPlayhead === null || healthAnimPlayhead === undefined
		|| healthAnimPlayhead >= r.end) {
		healthAnimPlayhead = r.start;
	}
	healthAnimFrom = healthAnimPlayhead;
	healthAnimTo = r.end;
	healthAnimStartedAt = Date.now();
	healthAnimPlaying = true;
	healthAnimLastSig = null;
	healthAnimSyncUi();
	healthAnimRedrawIfChanged();
	healthAnimStopTimer();
	healthAnimTimer = setInterval(healthAnimTick, healthAnimTickMs);
}

function healthAnimPause() {
	healthAnimStopTimer();
	healthAnimPlaying = false;
	healthAnimSyncUi();
}

function healthAnimTick() {
	// The window may have closed while the timer ran.
	if (!healthAnimEnabled()) { healthAnimPause(); return; }
	var r = healthAnimRange();
	var span = r.end - r.start;
	if (span <= 0) { healthAnimPause(); return; }
	var rate = span / healthAnimDurationMs;
	var ph = healthAnimFrom + (Date.now() - healthAnimStartedAt) * rate;
	if (ph > healthAnimTo) { ph = healthAnimTo; }
	healthAnimPlayhead = ph;
	healthAnimSyncUi();
	healthAnimRedrawIfChanged();
	if (ph >= healthAnimTo) { healthAnimPause(); }
}

// health.js calls this on every pill change. History installs the animation and
// defaults the playhead to the end of the span (the body shows the whole span);
// any other pill tears it down and restores the current glows.
//
// Nothing here starts playback on its own: prefers-reduced-motion users are
// never auto-played, and the slider works for them (and everyone) regardless.
function healthPillChanged(pill) {
	if (pill === 'history') {
		if (!healthAnimEnabled()) { healthAnimStopTimer(); return; }
		if (!healthAnimEnsureControls()) { healthAnimStopTimer(); return; }
		var r = healthAnimRange();
		if (!healthAnimPlaying) { healthAnimPlayhead = r.end; }
		healthGlowProvider = healthAnimProvider;
		healthAnimLastSig = null;
		healthAnimSyncUi();
		healthDrawFigure();
		return;
	}
	healthAnimStopTimer();
	healthAnimPlaying = false;
	healthGlowProvider = null;
	if (healthAnimEnabled()) { healthDrawFigure(); }
}

// Play / pause.
$(document).on('click', '#health_play', function() {
	if (healthAnimPlaying) { healthAnimPause(); }
	else { healthAnimStart(); }
});

// Scrubbing stops playback and draws the body at the chosen moment.
$(document).on('input change', '#health_playhead', function() {
	if (!healthAnimEnabled()) { healthAnimStopTimer(); return; }
	healthAnimStopTimer();
	healthAnimPlaying = false;
	var r = healthAnimRange();
	var frac = (parseFloat($(this).val()) || 0) / 1000;
	healthAnimPlayhead = r.start + healthClamp(frac, 0, 1) * (r.end - r.start);
	healthAnimLastSig = null;
	healthAnimSyncUi();
	healthDrawFigure();
});

// A span chip restarts the animation from the span's beginning. health.js also
// listens for this click and updates healthSpan; read the chip rather than the
// global so order does not matter, then redraw at that span's start.
$(document).on('click', '#health_history [data-span]', function() {
	if (!healthAnimEnabled()) { healthAnimStopTimer(); return; }
	var span = $(this).attr('data-span') || 'day';
	var spanMs = healthSpanMs[span] || healthSpanMs.day;
	healthAnimStopTimer();
	healthAnimPlaying = false;
	healthAnimPlayhead = healthAnimNow() - spanMs;
	healthAnimLastSig = null;
	healthAnimSyncUi();
	healthDrawFigure();
});

/* The Health app. The server hands the page and the padlock; this draws the
   parametric body, glows each experience on its zone, and runs the three pills.

   The figure is the map, so Now, History and Designate share it exactly: the
   same height/weight/age/sex compute the same anchors, and an experience on a
   zone lands on the same pixel in every pill. The body is drawn in parts - a
   head with a face, arms with hands and fingers, legs with feet and toes - so
   the outline is anatomy, not a stick. A Front/Back switch moves the torso
   zones between the chest and the back; the head and limbs are shared. Mood is
   the scene behind the figure, not a second drawing. */

$(document).on('click', '#health_toggle', function() {
	healthMaker();
});

// The records themselves are the server's own truth and stay page-wide: two
// Health windows read the same experiences, appointments, wardrobe and mood
// logs. What belongs to one window - the pill, the body side, the span, the
// draft kind, the History playhead, the armed appointment and the scroll - is
// kept in healthWindows under that window's `.wind` id.
var healthExperiences = [];
var healthClothing = [];
var healthWardrobe = { articles: [], worn: [] };
var healthAppointmentMarkers = [];
var healthProsody = [];
var healthProsodySummary = {};
var healthFeelWeek = [];
var healthFeelCoding = [];

// The old page-wide view globals. The first window adopts them, so a single
// window behaves exactly as it did; every later window starts from defaults.
var healthDraftKind = 'pain';
var healthSpan = 'day';
var healthView = 'front';
var healthPill = 'now';
// The History animation points this at the experiences up to its playhead; a
// null provider means the body shows every current experience.
var healthGlowProvider = null;
// The earlier words of a feeling the window asked a follow-up about, so the
// answer is read together with what the person first said.
var healthFeelContext = '';

var healthWindows = {};
var healthWindowsSeeded = false;

var healthKind = {
	pain:        { label: 'Pain',        color: '#e23b3b' },
	headache:    { label: 'Headache',    color: '#d7263d' },
	sore_throat: { label: 'Sore throat', color: '#e08a1e' },
	cold:        { label: 'Cold',        color: '#3b8fe2' },
	flu:         { label: 'Flu',         color: '#2f9e8f' },
	fever:       { label: 'Fever',       color: '#c8102e' },
	swelling:    { label: 'Swelling',    color: '#f4a261' },
	numbness:    { label: 'Numbness',    color: '#6c7a89' },
	stiffness:   { label: 'Stiffness',   color: '#8d6e63' },
	fatigue:     { label: 'Fatigue',     color: '#7e6bb5' },
	anxiety:     { label: 'Anxiety',     color: '#8a5bd6' },
	low_mood:    { label: 'Low mood',    color: '#4a5f9e' },
	joy:         { label: 'Joy',         color: '#e0b81e' }
};
var healthKindOrder = [
	'pain', 'headache', 'sore_throat', 'cold', 'flu', 'fever',
	'swelling', 'numbness', 'stiffness', 'fatigue', 'anxiety', 'low_mood', 'joy'
];

// The zones the body exposes, in the order their hit areas are drawn: the big
// regions first, the small ones (eyes, fingers, toes) last so they still take
// the press. The server's %health_zone_names must list exactly these.
var healthZoneOrder = [
	'chest', 'upper_back', 'stomach', 'lower_back', 'abdomen', 'buttocks',
	'thigh_left', 'thigh_right', 'shin_left', 'shin_right',
	'upper_arm_left', 'upper_arm_right', 'forearm_left', 'forearm_right',
	'pelvis', 'hip_left', 'hip_right', 'shoulder_left', 'shoulder_right',
	'head', 'neck', 'knee_left', 'knee_right', 'elbow_left', 'elbow_right',
	'wrist_left', 'wrist_right', 'ankle_left', 'ankle_right',
	'hand_left', 'hand_right', 'face', 'jaw', 'throat', 'ear_left', 'ear_right',
	'foot_left', 'foot_right', 'eye_left', 'eye_right',
	'finger_left', 'finger_right', 'toe_left', 'toe_right', 'mind'
];

var healthSpanMs = {
	day: 24 * 60 * 60 * 1000,
	week: 7 * 24 * 60 * 60 * 1000,
	month: 30 * 24 * 60 * 60 * 1000,
	year: 365 * 24 * 60 * 60 * 1000
};

/* The pill and body side this device was left on, remembered in the
   browser's own storage so reopening Health (or reloading the page)
   resumes where the person left it. Guarded: storage can be refused. */
function healthRememberedChoice(key, allowed, fallback) {
	try {
		var store = (typeof window !== 'undefined' && window.localStorage) ? window.localStorage : null;
		var v = store ? store.getItem(key) : null;
		return (v && allowed.indexOf(v) >= 0) ? v : fallback;
	} catch (e) { return fallback; }
}

function healthRememberChoice(key, value) {
	try {
		if (typeof window !== 'undefined' && window.localStorage) { window.localStorage.setItem(key, value); }
	} catch (e) { /* storage refused: the choice just does not persist */ }
}

function healthNewState() {
	return {
		id: '',
		healthDraftKind: 'pain',
		healthSpan: 'day',
		healthView: healthRememberedChoice('jawnos_health_view', ['front', 'back'], 'front'),
		healthPill: healthRememberedChoice('jawnos_health_pill', ['now', 'history', 'designate', 'wardrobe', 'appointments', 'mood', 'guide'], 'now'),
		healthGlowProvider: null,
		healthFeelContext: '',
		healthAnimTimer: null,
		healthAnimPlaying: false,
		healthAnimPlayhead: null,
		healthAnimFrom: 0,
		healthAnimTo: 0,
		healthAnimStartedAt: 0,
		healthAnimLastSig: null,
		healthGuidePlaceId: '',
		healthGuidePlaceIndex: -1,
		scroll: {}
	};
}

// Resolve the `.wind` a node lives in, or the window a timestamp / window id
// names. A bare `#health` is ambiguous once two windows are open, so no helper
// here ever falls back to the document for it.
function healthWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' || typeof el === 'number') {
		var key = String(el);
		node = document.getElementById(key) || document.getElementById('window_' + key);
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

// The window in front among the Health windows, for entry points handed no
// element at all (a keyboard shortcut, an unlock refresh).
function healthFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="health"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="health"]').last();
}

function healthWindowFor(el) {
	var w = healthWind(el);
	if (w.length) { return w; }
	var active = document.activeElement;
	if (active) {
		w = healthWind(active);
		if (w.length) { return w; }
	}
	return healthFrontWindow();
}

function healthState(win) {
	var w = healthWind(win);
	var id = w.length ? (w.attr('id') || '') : '';
	if (!id) { return null; }
	if (!healthWindows[id]) {
		var st = healthNewState();
		if (!healthWindowsSeeded) {
			st.healthDraftKind = healthDraftKind;
			st.healthSpan = healthSpan;
			// healthView/healthPill are not seeded from the page globals:
			// healthNewState already resumed this device's remembered
			// pill and body side.
			st.healthGlowProvider = healthGlowProvider;
			st.healthFeelContext = healthFeelContext;
			healthWindowsSeeded = true;
		}
		st.id = id;
		healthWindows[id] = st;
	}
	return healthWindows[id];
}

var healthScratch = null;
function healthScratchState() {
	if (!healthScratch) { healthScratch = healthNewState(); }
	return healthScratch;
}

// A selector inside the window. A leading `#` is resolved with the element's
// own querySelectorAll, because a bare id selector would otherwise reach the
// first copy on the page (two windows repeat the inner ids on purpose).
function healthSelect(win, selector) {
	var w = healthWind(win);
	if (!w.length) { return $(); }
	if (selector.charAt(0) === '#') {
		return $(w[0].querySelectorAll(selector));
	}
	return w.find(selector);
}

// The window a server response was rendered into: its `.wind` id is unique, so
// this is the one lookup that may safely use the id.
function healthResponseWindow(response) {
	var html = (response && typeof response === 'object' && response.html) ? response.html : response;
	var id = '';
	try {
		var template = document.createElement('template');
		template.innerHTML = String(html || '');
		var kids = template.content.children;
		for (var i = 0; i < kids.length; i++) {
			if (kids[i].classList && kids[i].classList.contains('wind')) {
				id = kids[i].getAttribute('id') || '';
				break;
			}
		}
	}
	catch (e) { id = ''; }
	var found = id ? document.getElementById(id) : null;
	return found ? $(found) : $();
}

function healthScrollSave(win) {
	var st = healthState(win);
	if (!st) { return; }
	healthSelect(win, '.health_bar').each(function() { st.scroll['bar'] = this.scrollLeft; });
	healthSelect(win, '.health_panel').each(function() {
		var id = this.id || '';
		if (id) { st.scroll[id] = this.scrollTop; }
	});
}

function healthScrollRestore(win) {
	var st = healthState(win);
	if (!st) { return; }
	healthSelect(win, '.health_bar').each(function() {
		if (st.scroll['bar'] !== undefined) { this.scrollLeft = st.scroll['bar']; }
	});
	healthSelect(win, '.health_panel').each(function() {
		var id = this.id || '';
		if (id && st.scroll[id] !== undefined) { this.scrollTop = st.scroll[id]; }
	});
}

function healthT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function healthEsc(text) {
	return $('<div>').text(text === undefined || text === null ? '' : String(text)).html();
}

function healthClamp(n, lo, hi) {
	return Math.max(lo, Math.min(hi, n));
}

function healthMaker(timestamp) {
	if (!timestamp) { timestamp = Date.now(); }
	$.ajax({
		url: '/manager/wellness',
		type: 'GET',
		data: {
			window_maker: 'yes',
			timestamp: timestamp,
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
			browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
		},
		success: function(response) {
			if (!response) { return; }
			windowMaker(response);
			healthBind(healthResponseWindow(response) || ('window_' + timestamp));
		}
	});
}

// Re-draw in place after an unlock, a lock or another tab's change. It is the
// only path the media padlock needs: the token is on #health, so the same
// request carries it and the server answers with the window's own view. With
// no window named, every Health window is refreshed (an unlock is app-wide).
function healthFetch(win) {
	var w = healthWind(win);
	if (!w.length) {
		var all = $('.wind[app="health"]');
		if (all.length) { all.each(function() { healthFetch(this); }); return; }
		healthMaker();
		return;
	}
	var unlock = healthSelect(w, '#health').attr('unlock') || '';
	$.ajax({
		url: '/manager/wellness',
		type: 'GET',
		data: {
			window_maker: 'yes',
			timestamp: w.attr('timestamp'),
			unlock: unlock,
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
			browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
		},
		success: function(response) {
			if (!response) { return; }
			healthScrollSave(w);
			var doc = $('<div>').html(response);
			var fresh = doc.find('#health');
			var root = healthSelect(w, '#health');
			if (fresh.length && root.length) { root.replaceWith(fresh); }
			else { windowMaker(response); }
			var target = healthResponseWindow(response) || w;
			healthBind(target);
			healthScrollRestore(target);
		}
	});
}

function healthBind(win) {
	var w = healthWindowFor(win);
	var root = healthSelect(w, '#health');
	if (!root.length) { return; }
	healthLoadExperiences(w);
	healthLoadProsody(w);
	healthLoadFeelWeek(w);
	healthLoadFeelCoding(w);
	healthSourcesInit(w);
	healthSubjectInit(w);
	if (typeof healthWearInit === 'function') { healthWearInit(); }
	if (typeof healthWardrobeInit === 'function') { healthWardrobeInit(); }
	if (typeof healthAppointmentsInit === 'function') { healthAppointmentsInit(w); }
	if (typeof healthSearchInit === 'function') { healthSearchInit(); }
	healthSyncViewChips(w);
	healthDrawFigure(w);
	healthRenderNow(w);
	healthRenderHistory(w);
	healthRenderDesignate(w);
	healthRenderMood(w);
	var st0 = healthState(w) || healthScratchState();
	var on = st0.healthPill || healthSelect(w, '#health .health_pill_on').attr('data-pill') || 'now';
	healthShowPill(on, w);
	healthScrollRestore(w);
}

function healthLoadExperiences(win) {
	var el = healthSelect(win, '#health_experiences');
	var raw = el.length ? el.text() : '[]';
	healthExperiences = [];
	if (!raw) { return; }
	try { healthExperiences = JSON.parse(raw) || []; } catch (e) { healthExperiences = []; }
	if (!$.isArray(healthExperiences)) { healthExperiences = []; }
}

function healthLoadProsody(win) {
	var el = healthSelect(win, '#health_prosody');
	healthProsody = [];
	if (el.length && el.text()) {
		try { healthProsody = JSON.parse(el.text()) || []; } catch (e) { healthProsody = []; }
	}
	if (!$.isArray(healthProsody)) { healthProsody = []; }
	var sum = healthSelect(win, '#health_prosody_summary');
	healthProsodySummary = {};
	if (sum.length && sum.text()) {
		try { healthProsodySummary = JSON.parse(sum.text()) || {}; } catch (e) { healthProsodySummary = {}; }
	}
}

function healthLoadFeelWeek(win) {
	var el = healthSelect(win, '#health_feel_week');
	healthFeelWeek = [];
	if (el.length && el.text()) {
		try { healthFeelWeek = JSON.parse(el.text()) || []; } catch (e) { healthFeelWeek = []; }
	}
	if (!$.isArray(healthFeelWeek)) { healthFeelWeek = []; }
}

// The Work lane: the polarity of each source=coding feeling, as [ts, polarity].
// It is a separate series so the chart can be read as work and life together or
// apart; the self-reported words remain their own line.
function healthLoadFeelCoding(win) {
	var el = healthSelect(win, '#health_feel_coding');
	healthFeelCoding = [];
	if (el.length && el.text()) {
		try { healthFeelCoding = JSON.parse(el.text()) || []; } catch (e) { healthFeelCoding = []; }
	}
	if (!$.isArray(healthFeelCoding)) { healthFeelCoding = []; }
}

// The Mood panel's source selector. The stored value is the actual keys; an
// empty list draws None and every key draws Always. The option list in the page
// is the source of truth for the actual keys, so this never keeps a second copy.
var healthProsodySources = [];

function healthActualSourceKeys(win) {
	var keys = [];
	healthSelect(win, '#health_prosody_sources option').each(function() {
		var v = $(this).val();
		if (v && v !== 'none' && v !== 'always') { keys.push(v); }
	});
	return keys;
}

function healthSelectSources(list, win) {
	var sel = healthSelect(win, '#health_prosody_sources');
	if (!sel.length) { return; }
	list = $.isArray(list) ? list : [];
	var actual = healthActualSourceKeys(win);
	var wanted = {}, keys = [];
	for (var i = 0; i < list.length; i++) {
		var k = String(list[i]);
		if ($.inArray(k, actual) >= 0 && !wanted[k]) { wanted[k] = 1; keys.push(k); }
	}
	sel.find('option').prop('selected', false);
	if (!keys.length) {
		sel.find('option[value="none"]').prop('selected', true);
	} else if (keys.length === actual.length) {
		sel.find('option[value="always"]').prop('selected', true);
	} else {
		for (var j = 0; j < keys.length; j++) {
			sel.find('option[value="' + keys[j] + '"]').prop('selected', true);
		}
	}
}

function healthSourcesInit(win) {
	var el = healthSelect(win, '#health_prosody_sources_json');
	var list = [];
	if (el.length && el.text()) {
		try { list = JSON.parse(el.text()) || []; } catch (e) { list = []; }
	}
	if (!$.isArray(list)) { list = []; }
	healthProsodySources = list;
	healthSelectSources(healthProsodySources, win);
}

// A calendar day key and its M/D label, in the reader's own zone. The server's
// derivation uses UTC days; the chart labels the day the person lived, so the
// axis and the daily means agree with each other here.
function healthMoodDayKey(ts) {
	var d = new Date(ts);
	return d.getFullYear() + '-' + (d.getMonth() + 1) + '-' + d.getDate();
}

function healthMoodDayLabel(ts) {
	var d = new Date(ts);
	return (d.getMonth() + 1) + '/' + d.getDate();
}

// Group (ts, value) pairs by day. `t` is the mean timestamp, so a day's average
// sits beneath the turns it summarizes; `avg` is the day's mean value.
function healthMoodDaily(ts, values) {
	var order = [], by = {};
	for (var i = 0; i < ts.length; i++) {
		var key = healthMoodDayKey(ts[i]);
		if (!by[key]) { by[key] = { n: 0, sum: 0, t: 0 }; order.push(key); }
		by[key].n++;
		by[key].sum += values[i];
		by[key].t += ts[i];
	}
	var out = [];
	for (var j = 0; j < order.length; j++) {
		var g = by[order[j]];
		out.push({ n: g.n, avg: g.sum / g.n, t: g.t / g.n });
	}
	out.sort(function(a, b) { return a.t - b.t; });
	return out;
}

function healthRenderMood(win) {
	var box = healthSelect(win, '#health_mood_chart');
	if (!box.length) { return; }
	var note = healthSelect(win, '#health_mood_summary');
	var voiceRows = healthProsody || [];
	var feelRows = [];
	for (var fi = 0; fi < (healthFeelWeek || []).length; fi++) {
		var fact = healthFeelWeek[fi];
		if ($.isArray(fact) && fact[0] === 'feel') { feelRows.push(fact); }
	}
	var vts = [], vrms = [];
	for (var i = 0; i < voiceRows.length; i++) {
		var voiceTs = parseFloat(voiceRows[i].ts) || 0;
		if (voiceTs <= 0) { continue; }
		vts.push(voiceTs);
		vrms.push(parseFloat(voiceRows[i].rms) || 0);
	}
	var fts = [], fval = [];
	for (var f = 0; f < feelRows.length; f++) {
		var feelTs = parseFloat(feelRows[f][6]) || 0;
		var polarity = parseFloat(feelRows[f][5]);
		if (feelTs <= 0 || isNaN(polarity)) { continue; }
		fts.push(feelTs);
		// Valence is the person's own polarity, normalised to -1..1. The voice
		// fields (rms, zcr, peak) are never read here: energy is not valence.
		fval.push(healthClamp((polarity - 50) / 50, -1, 1));
	}
	var cts = [], cval = [];
	for (var cfi = 0; cfi < (healthFeelCoding || []).length; cfi++) {
		var codingRow = healthFeelCoding[cfi];
		if (!$.isArray(codingRow)) { continue; }
		var codingTs = parseFloat(codingRow[0]) || 0;
		var codingPolarity = parseFloat(codingRow[1]);
		if (codingTs <= 0 || isNaN(codingPolarity)) { continue; }
		cts.push(codingTs);
		cval.push(healthClamp((codingPolarity - 50) / 50, -1, 1));
	}
	var hasVoice = vts.length > 0;
	var hasWords = fts.length > 0;
	var hasCoding = cts.length > 0;
	var hasValence = hasWords || hasCoding;
	if (!hasVoice && !hasValence) {
		box.html('<div class="health_note">' + healthT('No voice readings yet. Talk to the house and they will appear here.') + '</div>');
		if (note.length) { note.text(''); }
		return;
	}
	var axisTs = vts.concat(fts, cts);
	var t0 = Math.min.apply(null, axisTs);
	var t1 = Math.max.apply(null, axisTs);
	var span = Math.max(t1 - t0, 1);
	var W = 320, H = 190, pad = 14;
	var axisY = H - 26;
	var x = function(t) { return pad + (t - t0) / span * (W - pad * 2); };

	var voiceTop, voiceBottom, valTop, valBottom;
	if (hasVoice && hasValence) {
		voiceTop = 8; voiceBottom = 86;
		valTop = 96; valBottom = 146;
	} else if (hasVoice) {
		voiceTop = 10; voiceBottom = axisY - 8;
	} else {
		valTop = 16; valBottom = axisY - 10;
	}
	var maxR = hasVoice ? Math.max.apply(null, vrms) : 0;
	maxR = Math.max(maxR, 0.4);
	var yVoice = function(v) { return voiceBottom - healthClamp(v / maxR, 0, 1) * (voiceBottom - voiceTop); };
	var valMid = (valTop + valBottom) / 2;
	var yValence = function(v) { return valMid - healthClamp(v, -1, 1) * (valBottom - valTop) / 2; };

	var svg = '<svg viewBox="0 0 ' + W + ' ' + H + '" preserveAspectRatio="none" role="img" aria-label="' + healthEsc(healthT('Mood chart')) + '">';

	// The dated axis: one tick and one M/D label per local calendar day.
	var days = [], cursor = new Date(t0), guard = 0;
	cursor.setHours(0, 0, 0, 0);
	while (cursor.getTime() <= t1 && guard < 40) {
		var start = cursor.getTime();
		var next = new Date(start);
		next.setDate(next.getDate() + 1);
		var lo = Math.max(start, t0), hi = Math.min(next.getTime(), t1 + 1);
		days.push({ start: start, at: x((lo + hi) / 2) });
		cursor = next;
		guard++;
	}
	if (!days.length) { days.push({ start: t0, at: x(t0) }); }
	for (var di = 0; di < days.length; di++) {
		svg += '<line class="health_mood_day_tick" x1="' + days[di].at.toFixed(1) + '" y1="8" x2="' + days[di].at.toFixed(1) + '" y2="' + axisY + '"/>';
	}
	svg += '<line class="health_mood_axis" x1="' + pad + '" y1="' + axisY + '" x2="' + (W - pad) + '" y2="' + axisY + '"/>';
	for (var dj = 0; dj < days.length; dj++) {
		svg += '<text class="health_mood_day_label" x="' + days[dj].at.toFixed(1) + '" y="' + (axisY + 13) + '">' + healthEsc(healthMoodDayLabel(days[dj].start)) + '</text>';
	}

	// The voice: each turn's RMS, plus the day's mean as a heavier line and dot.
	if (hasVoice) {
		var voicePts = [];
		for (var v = 0; v < vts.length; v++) { voicePts.push(x(vts[v]).toFixed(1) + ',' + yVoice(vrms[v]).toFixed(1)); }
		if (voicePts.length > 1) { svg += '<polyline class="health_mood_line" points="' + voicePts.join(' ') + '"/>'; }
		var low = (healthProsodySummary && healthProsodySummary.low) ? ' health_mood_dot_low' : '';
		for (var k = 0; k < voicePts.length; k++) {
			var p = voicePts[k].split(',');
			svg += '<circle class="health_mood_dot' + low + '" cx="' + p[0] + '" cy="' + p[1] + '" r="2.5"/>';
		}
		var vDaily = healthMoodDaily(vts, vrms);
		if (vDaily.length > 1) {
			var avgPts = [];
			for (var vd = 0; vd < vDaily.length; vd++) { avgPts.push(x(vDaily[vd].t).toFixed(1) + ',' + yVoice(vDaily[vd].avg).toFixed(1)); }
			svg += '<polyline class="health_mood_day_line" points="' + avgPts.join(' ') + '"/>';
		}
		for (var vg = 0; vg < vDaily.length; vg++) {
			svg += '<circle class="health_mood_day_dot" cx="' + x(vDaily[vg].t).toFixed(1) + '" cy="' + yVoice(vDaily[vg].avg).toFixed(1) + '" r="4.5"/>';
		}
	}

	// The words and the work share the valence lane: polarity normalised to
	// -1..1, with words drawn as a solid violet line and the coding agent's
	// reading as a dashed amber one. This lane never reads an acoustic field.
	if (hasValence) {
		var zeroY = yValence(0);
		svg += '<line class="health_mood_valence_zero" x1="' + pad + '" y1="' + zeroY.toFixed(1) + '" x2="' + (W - pad) + '" y2="' + zeroY.toFixed(1) + '"/>';
		if (hasWords) {
			var feelPts = [];
			for (var fp = 0; fp < fts.length; fp++) { feelPts.push(x(fts[fp]).toFixed(1) + ',' + yValence(fval[fp]).toFixed(1)); }
			if (feelPts.length > 1) { svg += '<polyline class="health_mood_valence_line" points="' + feelPts.join(' ') + '"/>'; }
			for (var fd = 0; fd < feelPts.length; fd++) {
				var q = feelPts[fd].split(',');
				svg += '<circle class="health_mood_valence_dot" cx="' + q[0] + '" cy="' + q[1] + '" r="2.5"/>';
			}
			var fDaily = healthMoodDaily(fts, fval);
			for (var fg = 0; fg < fDaily.length; fg++) {
				var cx = x(fDaily[fg].t), vy = yValence(fDaily[fg].avg);
				var barY = Math.min(vy, zeroY), barH = Math.abs(vy - zeroY);
				svg += '<rect class="health_mood_valence_bar" x="' + (cx - 6).toFixed(1) + '" y="' + barY.toFixed(1) + '" width="12" height="' + Math.max(barH, 1).toFixed(1) + '"/>';
			}
		}
		if (hasCoding) {
			var codingPts = [];
			for (var cp = 0; cp < cts.length; cp++) { codingPts.push(x(cts[cp]).toFixed(1) + ',' + yValence(cval[cp]).toFixed(1)); }
			if (codingPts.length > 1) { svg += '<polyline class="health_mood_coding_line" points="' + codingPts.join(' ') + '"/>'; }
			for (var cd = 0; cd < codingPts.length; cd++) {
				var cq = codingPts[cd].split(',');
				svg += '<circle class="health_mood_coding_dot" cx="' + cq[0] + '" cy="' + cq[1] + '" r="2.5"/>';
			}
		}
	}
	svg += '</svg>';

	var legend = '<div class="health_mood_legend">';
	if (hasVoice) {
		legend += '<span class="health_mood_key"><span class="health_mood_swatch health_mood_swatch_voice"></span>' + healthEsc(healthT('Voice energy')) + '</span>';
		legend += '<span class="health_mood_key"><span class="health_mood_swatch health_mood_swatch_avg"></span>' + healthEsc(healthT('Daily energy average')) + '</span>';
	}
	if (hasWords) {
		legend += '<span class="health_mood_key"><span class="health_mood_swatch health_mood_swatch_valence"></span>' + healthEsc(healthT("Words' valence")) + '</span>';
	}
	if (hasCoding) {
		legend += '<span class="health_mood_key"><span class="health_mood_swatch health_mood_swatch_coding"></span>' + healthEsc(healthT('Work (coding)')) + '</span>';
	}
	legend += '</div>';
	box.html(svg + legend);

	if (note.length) {
		var said = [];
		if (hasVoice) {
			var sum = healthProsodySummary || {};
			said.push((sum.n || vts.length) + ' ' + healthT('voice readings') + ', '
				+ healthT('mean energy') + ' ' + Math.round((sum.mean_rms || 0) * 100) + '%');
			if (sum.low) { said.push(healthT('Lower energy lately.')); }
		} else {
			said.push(healthT('No voice readings this week.'));
		}
		if (hasValence) {
			said.push(hasVoice
				? healthT("The words say what you felt; the voice says only how loud and how quick.")
				: healthT('The words say what you felt. The voice adds how loud and how quick when there are readings.'));
		}
		note.text(said.join(' '));
	}
}

function healthProfile(win) {
	var raw = healthSelect(win, '#health').attr('data-profile') || '{}';
	try { return JSON.parse(raw) || {}; } catch (e) { return {}; }
}

// The geometry is computed once and used twice: to draw the body and to place
// the hit zones and glows. That is what keeps a zone and its glow together when
// the profile changes.
function healthGeom(p) {
	p = p || {};
	var h = +p.height_cm || 175;
	var w = +p.weight_kg || 75;
	var age = +p.age || 40;
	var sex = p.sex || 'neutral';
	var bmi = w / Math.pow(h / 100, 2);
	var build = healthClamp(bmi / 22, 0.8, 1.5);
	var cx = 110;
	// Height keeps the whole drawing inside the frame, so it speaks in
	// proportions: a taller person carries a little more of their height
	// in their legs and a relatively smaller head, while a shorter
	// person's head is a little larger. Age adds a gentle stoop.
	var propH = healthClamp(h / 175, 0.8, 1.18);
	var headScale = healthClamp(1 + (1 - propH) * 0.45, 0.93, 1.1);
	var stoop = age >= 68 ? 3 : (age >= 60 ? 1.5 : 0);
	var headRy = (24 + (age > 60 ? 1 : 0)) * headScale;
	var headRx = (19 + (age > 60 ? 1 : 0)) * headScale;
	var headCy = 44 + stoop;
	var chinY = headCy + headRy + 2;
	var neckTop = chinY - 4;
	var shoulderY = chinY + 14 + stoop * 0.6;
	var chestY = shoulderY + 42;
	var waistY = shoulderY + 106;
	var hipY = shoulderY + 142;
	var pelvisY = hipY - 8;
	// The drawing is ~402 units tall for the person's height, so a measurement
	// in centimetres becomes the same number of units the outline already uses.
	var scale = 402 / h;
	// A shoulder or hip measurement over 70 cm is a circumference, not a width;
	// divide it back to a width so a tailor's hip measurement does not draw a
	// cartoon. Below that it is already the width across.
	var shoulderWidth = +p.shoulders_cm || 0;
	if (shoulderWidth > 70) { shoulderWidth = shoulderWidth / Math.PI; }
	var hipWidth = +p.hips_cm || 0;
	if (hipWidth > 70) { hipWidth = hipWidth / Math.PI; }
	var pantLength = +p.pant_length_cm || 0;
	var legLength = pantLength ? healthClamp(pantLength * scale, 150, 220)
		: healthClamp(402 * (0.485 + 0.09 * (propH - 1)), 165, 208);
	var shoulderHalf = shoulderWidth
		? healthClamp((shoulderWidth / 2) * scale, 20, 46)
		: 27 + (build - 1) * 10 + (sex === 'male' ? 4 : (sex === 'female' ? -2 : 0));
	var chestHalf = shoulderHalf * 0.9;
	var waistHalf = (16 + (build - 1) * 8) * (sex === 'female' ? 0.9 : 1);
	// The curve of the belly the waist rides on, and the hair colour age
	// has reached: both are the profile speaking in the drawing itself.
	var belly = healthClamp((build - 1) * 10, -2, 11);
	var hairColor = age >= 62 ? '#b9b9b4' : (age >= 52 ? '#8d7a66' : '#7a4a28');
	var hipHalf = hipWidth
		? healthClamp((hipWidth / 2) * scale, 18, 42)
		: 21 + (build - 1) * 10 + (sex === 'female' ? 4 : 0);
	var upperArmW = 7.5 + (build - 1) * 3;
	var foreArmW = 6 + (build - 1) * 2.4;
	var thighW = 11 + (build - 1) * 4;
	var shinW = 8 + (build - 1) * 3;
	var elbowY = shoulderY + 68;
	var wristY = elbowY + 66;
	var handY = wristY + 13;
	var elbowDx = shoulderHalf + 11;
	var wristDx = shoulderHalf + 14;
	var handDx = shoulderHalf + 16;
	var kneeY = hipY + legLength * 0.58;
	var ankleY = hipY + legLength;
	var footY = ankleY + 8;
	var hipDx = hipHalf * 0.62;
	var kneeDx = hipDx + 1;
	var ankleDx = hipDx + 0.5;
	return {
		cx: cx, headRx: headRx, headRy: headRy, headCy: headCy, chinY: chinY,
		neckTop: neckTop, shoulderY: shoulderY, chestY: chestY, waistY: waistY,
		hipY: hipY, pelvisY: pelvisY, shoulderHalf: shoulderHalf, chestHalf: chestHalf,
		waistHalf: waistHalf, hipHalf: hipHalf, belly: belly, hairColor: hairColor, sex: sex,
		upperArmW: upperArmW, foreArmW: foreArmW,
		thighW: thighW, shinW: shinW, elbowY: elbowY, wristY: wristY, handY: handY,
		elbowDx: elbowDx, wristDx: wristDx, handDx: handDx, kneeY: kneeY,
		ankleY: ankleY, footY: footY, hipDx: hipDx, kneeDx: kneeDx, ankleDx: ankleDx
	};
}

function healthZoneAnchors(g, view) {
	var c = g.cx;
	var a = {};
	var pair = function(zone, lx, cy, rx, ry) {
		a[zone + '_left'] = { cx: lx, cy: cy, rx: rx, ry: ry };
		a[zone + '_right'] = { cx: 2 * c - lx, cy: cy, rx: rx, ry: ry };
	};
	a.head = { cx: c, cy: g.headCy, rx: g.headRx + 7, ry: g.headRy + 6 };
	a.mind = { cx: c, cy: g.headCy - g.headRy - 12, rx: g.headRx + 13, ry: 9 };
	pair('ear', c - g.headRx - 1, g.headCy + 3, 7, 8);
	a.neck = { cx: c, cy: (g.chinY + g.shoulderY) / 2, rx: 9, ry: 11 };
	if (view === 'back') {
		a.upper_back = { cx: c, cy: g.chestY, rx: g.chestHalf * 0.9, ry: 24 };
		a.lower_back = { cx: c, cy: g.waistY - 14, rx: g.waistHalf * 1.05, ry: 20 };
		a.buttocks = { cx: c, cy: g.hipY - 2, rx: g.hipHalf * 0.85, ry: 16 };
	} else {
		a.face = { cx: c, cy: g.headCy + 5, rx: g.headRx - 3, ry: g.headRy - 5 };
		pair('eye', c - 6, g.headCy - 2, 6, 5);
		a.jaw = { cx: c, cy: g.chinY - 2, rx: g.headRx - 4, ry: 6 };
		a.throat = { cx: c, cy: g.chinY + 7, rx: 8, ry: 7 };
		a.chest = { cx: c, cy: g.chestY, rx: g.chestHalf * 0.86, ry: 24 };
		a.stomach = { cx: c, cy: g.waistY - 16, rx: g.waistHalf * 1.02, ry: 18 };
		a.abdomen = { cx: c, cy: g.waistY + 10, rx: g.waistHalf * 1.12, ry: 16 };
	}
	pair('shoulder', c - g.shoulderHalf, g.shoulderY + 4, 13, 11);
	pair('upper_arm', c - (g.shoulderHalf + g.elbowDx) / 2, (g.shoulderY + g.elbowY) / 2, 9, 34);
	pair('elbow', c - g.elbowDx, g.elbowY, 9, 9);
	pair('forearm', c - (g.elbowDx + g.wristDx) / 2, (g.elbowY + g.wristY) / 2, 8, 31);
	pair('wrist', c - g.wristDx, g.wristY, 8, 8);
	pair('hand', c - g.handDx, g.handY, 9, 11);
	pair('finger', c - g.handDx, g.handY + 13, 8, 7);
	a.pelvis = { cx: c, cy: g.pelvisY, rx: g.hipHalf * 0.82, ry: 12 };
	pair('hip', c - g.hipHalf * 0.7, g.hipY - 2, 11, 11);
	pair('thigh', c - (g.hipDx + g.kneeDx) / 2, (g.hipY + g.kneeY) / 2, 10, 50);
	pair('knee', c - g.kneeDx, g.kneeY, 10, 10);
	pair('shin', c - (g.kneeDx + g.ankleDx) / 2, (g.kneeY + g.ankleY) / 2, 9, 36);
	pair('ankle', c - g.ankleDx, g.ankleY, 8, 8);
	pair('foot', c - g.ankleDx, g.footY, 11, 7);
	pair('toe', c - g.ankleDx, g.footY + 5, 10, 5);
	return a;
}

function torsoPath(g) {
	var c = g.cx, sy = g.shoulderY, wy = g.waistY, hy = g.hipY;
	var belly = g.belly || 0;
	// One smooth cartoon side: shoulder into chest, out over the belly the
	// build carries, in at the waist, then a rounded flare to the hip and a
	// curved pelvis line instead of the old straight skirt corners.
	return 'M ' + (c - g.shoulderHalf) + ' ' + sy
		+ ' C ' + (c - g.shoulderHalf - 2) + ' ' + (sy + 30) + ' ' + (c - g.chestHalf - 2) + ' ' + (sy + 52) + ' ' + (c - g.waistHalf - belly * 0.55) + ' ' + (wy - 34)
		+ ' C ' + (c - g.waistHalf - belly) + ' ' + (wy - 14) + ' ' + (c - g.waistHalf - belly * 0.4) + ' ' + (wy - 4) + ' ' + (c - g.waistHalf) + ' ' + wy
		+ ' C ' + (c - g.hipHalf - 1) + ' ' + (wy + 16) + ' ' + (c - g.hipHalf) + ' ' + (hy - 10) + ' ' + (c - g.hipHalf + 3) + ' ' + (hy - 2)
		+ ' Q ' + c + ' ' + (hy + 5) + ' ' + (c + g.hipHalf - 3) + ' ' + (hy - 2)
		+ ' C ' + (c + g.hipHalf) + ' ' + (hy - 10) + ' ' + (c + g.hipHalf + 1) + ' ' + (wy + 16) + ' ' + (c + g.waistHalf) + ' ' + wy
		+ ' C ' + (c + g.waistHalf + belly * 0.4) + ' ' + (wy - 4) + ' ' + (c + g.waistHalf + belly) + ' ' + (wy - 14) + ' ' + (c + g.waistHalf + belly * 0.55) + ' ' + (wy - 34)
		+ ' C ' + (c + g.chestHalf + 2) + ' ' + (sy + 52) + ' ' + (c + g.shoulderHalf + 2) + ' ' + (sy + 30) + ' ' + (c + g.shoulderHalf) + ' ' + sy
		+ ' Z';
}

// A limb is two strokes: the figure ink underneath, a skin stroke over it,
// so the limb reads as a filled cartoon capsule. Both widths are written
// inline as well as in the attribute: the .health_figure class sets a
// stroke-width (and stroke colour) of its own, and CSS beats the
// presentation attribute, which is why the arms used to draw as sticks.
function healthLimb(x1, y1, x2, y2, w) {
	var pts = 'x1="' + x1 + '" y1="' + y1 + '" x2="' + x2 + '" y2="' + y2 + '" stroke-linecap="round"';
	return '<line class="health_figure" ' + pts + ' stroke-width="' + (w + 3.5) + '" style="stroke-width:' + (w + 3.5) + '"></line>'
		+ '<line class="health_limb_skin" ' + pts + ' stroke-width="' + w + '" style="stroke:#ffe3c2;stroke-width:' + w + '"></line>';
}

function healthHand(x, y, side) {
	var thumbX = x + (side < 0 ? 6 : -6);
	var s = '';
	s += '<ellipse class="health_figure" data-part="hand" cx="' + x + '" cy="' + y + '" rx="6.5" ry="8.5"></ellipse>';
	s += '<circle class="health_figure" data-part="thumb" cx="' + thumbX + '" cy="' + (y + 1) + '" r="2.8"></circle>';
	for (var i = -1; i <= 1; i += 2) {
		s += '<line class="health_feature_line" data-part="finger" x1="' + (x + i * 2.6) + '" y1="' + (y + 4) + '" x2="' + (x + i * 2.8) + '" y2="' + (y + 7.5) + '" stroke-width="1.4"></line>';
	}
	return s;
}

function healthFoot(x, y) {
	var s = '';
	s += '<ellipse class="health_figure" data-part="foot" cx="' + x + '" cy="' + y + '" rx="10.5" ry="5.5"></ellipse>';
	for (var i = -1; i <= 1; i++) {
		s += '<circle class="health_feature" data-part="toe" cx="' + (x + i * 4.2) + '" cy="' + (y + 2.6) + '" r="1.2"></circle>';
	}
	return s;
}

function healthWearLine(x1, y1, x2, y2, w) {
	return '<line class="health_wear" x1="' + x1 + '" y1="' + y1 + '" x2="' + x2 + '" y2="' + y2 + '" stroke-width="' + w + '" style="stroke-width:' + w + '" stroke-linecap="round"></line>';
}

function shirtPath(g, inset) {
	var c = g.cx, sy = g.shoulderY, wy = g.waistY;
	var sh = Math.max(6, g.shoulderHalf - inset);
	var wa = Math.max(6, g.waistHalf - inset + 2);
	var belly = (g.belly || 0) * 0.8;
	return 'M ' + (c - sh) + ' ' + (sy + 4)
		+ ' C ' + (c - sh - 1) + ' ' + (sy + 36) + ' ' + (c - wa - belly * 0.6) + ' ' + (wy - 28) + ' ' + (c - wa) + ' ' + wy
		+ ' Q ' + c + ' ' + (wy + 4) + ' ' + (c + wa) + ' ' + wy
		+ ' C ' + (c + wa + belly * 0.6) + ' ' + (wy - 28) + ' ' + (c + sh + 1) + ' ' + (sy + 36) + ' ' + (c + sh) + ' ' + (sy + 4)
		+ ' Z';
}

function healthGarments(g, clothing, view) {
	if (!clothing || !clothing.length) { return ''; }
	var c = g.cx;
	var has = {};
	$.each(clothing, function(i, id) { if (id) { has[id] = 1; } });
	var s = '';
	// Trousers and shorts cover the pelvis as well as the legs, following
	// the torso's own curve from the waist round the hip line.
	var pelvisCover = '<path class="health_wear" d="M ' + (c - g.waistHalf - 2) + ' ' + (g.waistY + 6)
		+ ' C ' + (c - g.hipHalf - 1) + ' ' + (g.waistY + 18) + ' ' + (c - g.hipHalf) + ' ' + (g.hipY - 12) + ' ' + (c - g.hipHalf + 3) + ' ' + (g.hipY - 2)
		+ ' Q ' + c + ' ' + (g.hipY + 5) + ' ' + (c + g.hipHalf - 3) + ' ' + (g.hipY - 2)
		+ ' C ' + (c + g.hipHalf) + ' ' + (g.hipY - 12) + ' ' + (c + g.hipHalf + 1) + ' ' + (g.waistY + 18) + ' ' + (c + g.waistHalf + 2) + ' ' + (g.waistY + 6)
		+ ' Q ' + c + ' ' + (g.waistY + 14) + ' ' + (c - g.waistHalf - 2) + ' ' + (g.waistY + 6) + ' Z"></path>';
	if (has.trousers || has.jeans) {
		s += pelvisCover;
		s += healthWearLine(c - g.hipDx, g.hipY + 2, c - g.kneeDx, g.kneeY, g.thighW * 2 + 3);
		s += healthWearLine(c + g.hipDx, g.hipY + 2, c + g.kneeDx, g.kneeY, g.thighW * 2 + 3);
		s += healthWearLine(c - g.kneeDx, g.kneeY, c - g.ankleDx, g.ankleY - 4, g.shinW * 2 + 3);
		s += healthWearLine(c + g.kneeDx, g.kneeY, c + g.ankleDx, g.ankleY - 4, g.shinW * 2 + 3);
	}
	if (has.shorts) {
		s += pelvisCover;
		s += healthWearLine(c - g.hipDx, g.hipY + 2, c - g.kneeDx, g.kneeY, g.thighW * 2 + 3);
		s += healthWearLine(c + g.hipDx, g.hipY + 2, c + g.kneeDx, g.kneeY, g.thighW * 2 + 3);
	}
	if (has.socks) {
		s += healthWearLine(c - g.kneeDx, g.kneeY + (g.ankleY - g.kneeY) * 0.55, c - g.ankleDx, g.ankleY - 2, g.shinW * 2 + 2);
		s += healthWearLine(c + g.kneeDx, g.kneeY + (g.ankleY - g.kneeY) * 0.55, c + g.ankleDx, g.ankleY - 2, g.shinW * 2 + 2);
	}
	if (has.boots) {
		s += healthWearLine(c - g.kneeDx, g.kneeY + (g.ankleY - g.kneeY) * 0.62, c - g.ankleDx, g.ankleY, g.shinW * 2 + 3);
		s += healthWearLine(c + g.kneeDx, g.kneeY + (g.ankleY - g.kneeY) * 0.62, c + g.ankleDx, g.ankleY, g.shinW * 2 + 3);
	}
	if (has.shoes || has.boots) {
		s += '<ellipse class="health_wear" cx="' + (c - g.ankleDx) + '" cy="' + g.footY + '" rx="10" ry="6"></ellipse>';
		s += '<ellipse class="health_wear" cx="' + (c + g.ankleDx) + '" cy="' + g.footY + '" rx="10" ry="6"></ellipse>';
	}
	if (has.shirt) {
		s += '<path class="health_wear" d="' + shirtPath(g, 4) + '"></path>';
		s += healthWearLine(c - g.shoulderHalf, g.shoulderY + 6, c - (g.shoulderHalf + g.elbowDx) / 2, (g.shoulderY + g.elbowY) / 2, g.upperArmW * 2 + 1);
		s += healthWearLine(c + g.shoulderHalf, g.shoulderY + 6, c + (g.shoulderHalf + g.elbowDx) / 2, (g.shoulderY + g.elbowY) / 2, g.upperArmW * 2 + 1);
	}
	if (has.sweater) {
		s += '<path class="health_wear" d="' + shirtPath(g, 3) + '"></path>';
		s += healthWearLine(c - g.shoulderHalf, g.shoulderY + 6, c - g.wristDx, g.wristY, g.upperArmW * 2 + 3);
		s += healthWearLine(c + g.shoulderHalf, g.shoulderY + 6, c + g.wristDx, g.wristY, g.upperArmW * 2 + 3);
	}
	if (has.jacket) {
		s += '<path class="health_wear" d="' + shirtPath(g, 2) + '"></path>';
		s += healthWearLine(c - (g.elbowDx + g.wristDx) / 2, (g.elbowY + g.wristY) / 2, c - g.wristDx, g.wristY, g.foreArmW * 2 + 2);
		s += healthWearLine(c + (g.elbowDx + g.wristDx) / 2, (g.elbowY + g.wristY) / 2, c + g.wristDx, g.wristY, g.foreArmW * 2 + 2);
	}
	if (has.scarf) {
		var ny = (g.chinY + g.shoulderY) / 2 + 2;
		s += '<rect class="health_wear" x="' + (c - 11) + '" y="' + ny + '" width="22" height="9" rx="4"></rect>';
		s += healthWearLine(c + 7, ny + 7, c + 12, g.chestY - 6, 4);
	}
	if (has.gloves) {
		s += '<ellipse class="health_wear" cx="' + (c - g.handDx) + '" cy="' + g.handY + '" rx="6" ry="9"></ellipse>';
		s += '<ellipse class="health_wear" cx="' + (c + g.handDx) + '" cy="' + g.handY + '" rx="6" ry="9"></ellipse>';
	}
	if (has.hat) {
		var top = g.headCy - g.headRy;
		s += '<path class="health_wear" d="M ' + (c - g.headRx - 4) + ' ' + (top + 3) + ' L ' + (c + g.headRx + 4) + ' ' + (top + 3) + ' L ' + (c + g.headRx + 1) + ' ' + (top + 7) + ' L ' + (c - g.headRx - 1) + ' ' + (top + 7) + ' Z"></path>';
		s += '<path class="health_wear" d="M ' + (c - g.headRx + 3) + ' ' + (top + 3) + ' L ' + (c - g.headRx + 2) + ' ' + (top - 9) + ' L ' + (c + g.headRx - 2) + ' ' + (top - 9) + ' L ' + (c + g.headRx - 3) + ' ' + (top + 3) + ' Z"></path>';
	}
	if (has.glasses && view !== 'back') {
		var ey = g.headCy - 2;
		s += '<circle class="health_wear" cx="' + (c - 6) + '" cy="' + ey + '" r="4.2"></circle>';
		s += '<circle class="health_wear" cx="' + (c + 6) + '" cy="' + ey + '" r="4.2"></circle>';
		s += healthWearLine(c - 2, ey, c + 2, ey, 1.4);
	}
	return s;
}

// The hair the profile wears: long with a scalloped fringe for a female
// profile, a short cap for a male one, curls for a neutral one, greyed by
// age in healthGeom. `back` falls behind the head and shoulders, `front`
// sits on the head itself (and, from behind, covers its back).
function healthHair(g, view) {
	var c = g.cx, top = g.headCy - g.headRy, chin = g.chinY;
	var hair = 'fill="' + (g.hairColor || '#7a4a28') + '"';
	var out = { back: '', front: '' };
	if (g.sex === 'female') {
		out.back = '<path class="health_hair" ' + hair + ' d="M ' + c + ' ' + (top - 4)
			+ ' C ' + (c - g.headRx - 7) + ' ' + (top + 4) + ' ' + (c - g.headRx - 8) + ' ' + (g.headCy + 16) + ' ' + (c - g.headRx - 5) + ' ' + (chin + 10)
			+ ' C ' + (c - g.headRx - 3) + ' ' + (g.shoulderY - 6) + ' ' + (c - g.headRx + 2) + ' ' + (g.shoulderY - 2) + ' ' + (c - g.headRx + 4) + ' ' + (g.shoulderY - 14)
			+ ' L ' + (c + g.headRx - 4) + ' ' + (g.shoulderY - 14)
			+ ' C ' + (c + g.headRx - 2) + ' ' + (g.shoulderY - 2) + ' ' + (c + g.headRx + 3) + ' ' + (g.shoulderY - 6) + ' ' + (c + g.headRx + 5) + ' ' + (chin + 10)
			+ ' C ' + (c + g.headRx + 8) + ' ' + (g.headCy + 16) + ' ' + (c + g.headRx + 7) + ' ' + (top + 4) + ' ' + c + ' ' + (top - 4) + ' Z"></path>';
		if (view !== 'back') {
			out.front = '<path class="health_hair" ' + hair + ' d="M ' + (c - g.headRx - 1) + ' ' + (g.headCy - 2)
				+ ' C ' + (c - g.headRx + 2) + ' ' + (top - 3) + ' ' + c + ' ' + (top - 5) + ' ' + (c + g.headRx + 1) + ' ' + (g.headCy - 2)
				+ ' C ' + (c + g.headRx - 4) + ' ' + (g.headCy - 5) + ' ' + (c + 5) + ' ' + (g.headCy - 2) + ' ' + (c + 1) + ' ' + (g.headCy - 6)
				+ ' C ' + (c - 4) + ' ' + (g.headCy - 1) + ' ' + (c - g.headRx + 4) + ' ' + (g.headCy - 5) + ' ' + (c - g.headRx - 1) + ' ' + (g.headCy - 2) + ' Z"></path>';
		} else {
			out.front = '<ellipse class="health_hair" ' + hair + ' cx="' + c + '" cy="' + (g.headCy + 3) + '" rx="' + (g.headRx + 1) + '" ry="' + (g.headRy + 2) + '"></ellipse>';
		}
	} else if (g.sex === 'male') {
		out.front = '<path class="health_hair" ' + hair + ' d="M ' + (c - g.headRx - 2) + ' ' + (g.headCy - 3)
			+ ' A ' + (g.headRx + 2) + ' ' + (g.headRy + 2) + ' 0 0 1 ' + (c + g.headRx + 2) + ' ' + (g.headCy - 3)
			+ ' C ' + (c + g.headRx - 3) + ' ' + (g.headCy - 11) + ' ' + (c + 6) + ' ' + (g.headCy - 9) + ' ' + c + ' ' + (g.headCy - 13)
			+ ' C ' + (c - 6) + ' ' + (g.headCy - 9) + ' ' + (c - g.headRx + 3) + ' ' + (g.headCy - 11) + ' ' + (c - g.headRx - 2) + ' ' + (g.headCy - 3) + ' Z"></path>';
	} else {
		var curls = [[c - 10, top + 5, 5.2], [c, top + 1, 6], [c + 10, top + 5, 5.2],
			[c - g.headRx + 3, g.headCy - 9, 4.4], [c + g.headRx - 3, g.headCy - 9, 4.4]];
		for (var i = 0; i < curls.length; i++) {
			out.front += '<circle class="health_hair" ' + hair + ' cx="' + curls[i][0] + '" cy="' + curls[i][1] + '" r="' + curls[i][2] + '"></circle>';
		}
	}
	return out;
}

function healthFigure(p, view, clothing) {
	view = (view === 'back') ? 'back' : 'front';
	var g = healthGeom(p);
	var c = g.cx;
	var s = '';
	s += '<defs><filter id="health_blur" x="-60%" y="-60%" width="220%" height="220%">'
		+ '<feGaussianBlur stdDeviation="7"></feGaussianBlur></filter></defs>';
	// limbs first, so the torso covers their roots
	s += healthLimb(c - g.shoulderHalf, g.shoulderY + 4, c - g.elbowDx, g.elbowY, g.upperArmW * 2);
	s += healthLimb(c + g.shoulderHalf, g.shoulderY + 4, c + g.elbowDx, g.elbowY, g.upperArmW * 2);
	s += healthLimb(c - g.elbowDx, g.elbowY, c - g.wristDx, g.wristY, g.foreArmW * 2);
	s += healthLimb(c + g.elbowDx, g.elbowY, c + g.wristDx, g.wristY, g.foreArmW * 2);
	s += healthLimb(c - g.hipDx, g.hipY + 2, c - g.kneeDx, g.kneeY, g.thighW * 2);
	s += healthLimb(c + g.hipDx, g.hipY + 2, c + g.kneeDx, g.kneeY, g.thighW * 2);
	s += healthLimb(c - g.kneeDx, g.kneeY, c - g.ankleDx, g.footY - 3, g.shinW * 2);
	s += healthLimb(c + g.kneeDx, g.kneeY, c + g.ankleDx, g.footY - 3, g.shinW * 2);
	// long hair behind the shoulders (the limbs' round caps make the bends)
	var hair = healthHair(g, view);
	s += hair.back;
	// torso and neck
	s += '<path class="health_figure" data-part="torso" d="' + torsoPath(g) + '"></path>';
	s += '<rect class="health_figure" data-part="neck" x="' + (c - 7) + '" y="' + g.neckTop + '" width="14" height="' + (g.shoulderY - g.neckTop + 4) + '" rx="5"></rect>';
	// head and ears
	s += '<ellipse class="health_figure" data-part="head" cx="' + c + '" cy="' + g.headCy + '" rx="' + g.headRx + '" ry="' + g.headRy + '"></ellipse>';
	s += '<ellipse class="health_figure" data-part="ear_left" cx="' + (c - g.headRx) + '" cy="' + (g.headCy + 4) + '" rx="3.5" ry="5.5"></ellipse>';
	s += '<ellipse class="health_figure" data-part="ear_right" cx="' + (c + g.headRx) + '" cy="' + (g.headCy + 4) + '" rx="3.5" ry="5.5"></ellipse>';
	s += hair.front;
	if (view === 'front') {
		s += '<circle class="health_feature" cx="' + (c - 6) + '" cy="' + (g.headCy - 2) + '" r="2.2"></circle>';
		s += '<circle class="health_feature" cx="' + (c + 6) + '" cy="' + (g.headCy - 2) + '" r="2.2"></circle>';
		s += '<circle class="health_eye_glint" cx="' + (c - 6.8) + '" cy="' + (g.headCy - 2.8) + '" r="0.7"></circle>';
		s += '<circle class="health_eye_glint" cx="' + (c + 5.2) + '" cy="' + (g.headCy - 2.8) + '" r="0.7"></circle>';
		s += '<path class="health_feature_line" d="M ' + (c - 10) + ' ' + (g.headCy - 5.5) + ' Q ' + (c - 6) + ' ' + (g.headCy - 8) + ' ' + (c - 2) + ' ' + (g.headCy - 5.5) + '"></path>';
		s += '<path class="health_feature_line" d="M ' + (c + 2) + ' ' + (g.headCy - 5.5) + ' Q ' + (c + 6) + ' ' + (g.headCy - 8) + ' ' + (c + 10) + ' ' + (g.headCy - 5.5) + '"></path>';
		s += '<path class="health_feature_line" d="M ' + (c - 1) + ' ' + (g.headCy + 1) + ' C ' + (c + 2) + ' ' + (g.headCy + 4) + ' ' + (c + 2) + ' ' + (g.headCy + 7) + ' ' + (c - 1) + ' ' + (g.headCy + 8) + '"></path>';
		s += '<ellipse class="health_cheek" cx="' + (c - 12) + '" cy="' + (g.headCy + 7) + '" rx="4.2" ry="2.6"></ellipse>';
		s += '<ellipse class="health_cheek" cx="' + (c + 12) + '" cy="' + (g.headCy + 7) + '" rx="4.2" ry="2.6"></ellipse>';
		s += '<path class="health_feature_line" d="M ' + (c - 6) + ' ' + (g.headCy + 10) + ' Q ' + c + ' ' + (g.headCy + 14) + ' ' + (c + 6) + ' ' + (g.headCy + 10) + '"></path>';
	} else {
		s += '<path class="health_feature_line" d="M ' + c + ' ' + (g.shoulderY + 2) + ' L ' + c + ' ' + (g.hipY - 4) + '"></path>';
	}
	// hands and feet
	s += healthHand(c - g.handDx, g.handY, -1);
	s += healthHand(c + g.handDx, g.handY, 1);
	s += healthFoot(c - g.ankleDx, g.footY);
	s += healthFoot(c + g.ankleDx, g.footY);
	s += healthGarments(g, clothing, view);
	// hit zones, big first and small last
	var anchors = healthZoneAnchors(g, view);
	for (var i = 0; i < healthZoneOrder.length; i++) {
		var z = healthZoneOrder[i];
		var a = anchors[z];
		if (!a) { continue; }
		s += '<ellipse class="health_hit" data-zone="' + z + '" cx="' + a.cx + '" cy="' + a.cy + '" rx="' + a.rx + '" ry="' + a.ry + '"></ellipse>';
	}
	return s;
}

function healthMood(list) {
	var has = {};
	$.each(list, function(i, e) { if (e && e.kind) { has[e.kind] = (has[e.kind] || 0) + 1; } });
	if (has.joy) { return 'joy'; }
	if (has.low_mood || has.fatigue) { return 'low'; }
	if (has.anxiety) { return 'anxious'; }
	if (has.pain || has.headache || has.sore_throat || has.cold || has.flu || has.fever
		|| has.swelling || has.numbness || has.stiffness) { return 'unwell'; }
	return 'calm';
}

function healthDrawFigure(win) {
	if (win === undefined || win === null) {
		var all = $('.wind[app="health"]');
		if (all.length > 1) { all.each(function() { healthDrawFigure(this); }); return; }
		win = healthWindowFor();
	}
	var w = healthWind(win);
	var root = healthSelect(w, '#health');
	var svg = healthSelect(w, '#health_body');
	if (!root.length || !svg.length) { return; }
	var st = healthState(w) || healthScratchState();
	var profile = healthProfile(w);
	var g = healthGeom(profile);
	var anchors = healthZoneAnchors(g, st.healthView);
	svg.html(healthFigure(profile, st.healthView, healthClothing));
	var glow = (typeof st.healthGlowProvider === 'function') ? st.healthGlowProvider(w) : healthExperiences;
	$.each(glow, function(i, e) {
		var a = anchors[e.zone];
		var k = healthKind[e.kind];
		if (!a || !k) { return; }
		var sev = parseFloat(e.severity) || 0.6;
		var base = Math.min(a.rx, a.ry);
		var r = Math.max(7, base * 1.2 + sev * 10);
		svg.append('<circle class="health_glow" data-kind="' + e.kind + '" data-zone="' + e.zone
			+ '" cx="' + a.cx + '" cy="' + a.cy + '" r="' + r + '" fill="' + k.color
			+ '" filter="url(#health_blur)"></circle>');
	});
	// Appointments sit on the body as a dashed ring; several on one zone show a
	// count. They are a record, not a current feeling, so they do not animate.
	var markerZones = {};
	$.each(healthAppointmentMarkers, function(i, m) {
		if (!m || !m.zone) { return; }
		markerZones[m.zone] = (markerZones[m.zone] || 0) + 1;
	});
	$.each(markerZones, function(zone, n) {
		var ma = anchors[zone];
		if (!ma) { return; }
		var mr = Math.max(9, Math.min(ma.rx, ma.ry) * 1.25);
		svg.append('<circle class="health_marker" cx="' + ma.cx + '" cy="' + ma.cy + '" r="' + mr + '"></circle>');
		if (n > 1) { svg.append('<text class="health_marker_count" x="' + ma.cx + '" y="' + (ma.cy + 3) + '">' + n + '</text>'); }
	});
	root.find('.health_scene').attr('data-mood', healthMood(healthExperiences));
}

function healthZoneLabel(zone) {
	var words = String(zone || '').replace(/_/g, ' ');
	words = words.replace(/\b\w/g, function(ch) { return ch.toUpperCase(); });
	return healthT(words);
}

function healthRow(e, index) {
	var k = healthKind[e.kind] || { label: e.kind, color: '#888' };
	return '<div class="health_row"><span class="health_dot" style="background-color:' + k.color + '"></span>'
		+ '<span>' + healthT(k.label) + '</span>'
		+ '<span class="health_time">' + healthZoneLabel(e.zone) + '</span>'
		+ '<button type="button" class="health_remove" data-remove="' + index + '" aria-label="' + healthT('Remove') + '">\u00d7</button></div>';
}

function healthWornRow(a) {
	var kind = (typeof healthWearLabel === 'function') ? healthWearLabel(a.kind) : healthT(a.kind || '');
	return '<div class="health_row"><span>' + healthEsc(a.name || a.kind) + '</span>'
		+ '<span class="health_time">' + kind + '</span>'
		+ '<button type="button" class="health_remove" data-unwear="' + a.id + '" aria-label="' + healthT('Remove') + '">\u00d7</button></div>';
}

function healthRenderNow(win) {
	if (win === undefined || win === null) {
		var all = $('.wind[app="health"]');
		if (all.length > 1) { all.each(function() { healthRenderNow(this); }); return; }
		win = healthWindowFor();
	}
	var w = healthWind(win);
	var list = healthSelect(w, '#health_now_list');
	if (!list.length) { return; }
	if (!healthExperiences.length) {
		list.html('<div class="health_note">' + healthT('Nothing recorded. Use Designate to add what you feel.') + '</div>');
	} else {
		var html = '';
		$.each(healthExperiences, function(i, e) { html += healthRow(e, i); });
		list.html(html);
	}
	var worn = healthSelect(w, '#health_now_worn');
	if (worn.length) {
		var acts = [];
		$.each((healthWardrobe && healthWardrobe.articles) || [], function(i, a) {
			if (a && a.active) { acts.push(a); }
		});
		if (!acts.length) {
			worn.html('<div class="health_note">' + healthT('Nothing worn. Use Wardrobe to put a garment on the outline.') + '</div>');
		} else {
			var whtml = '';
			$.each(acts, function(i, a) { whtml += healthWornRow(a); });
			worn.html(whtml);
		}
	}
}

function healthRenderHistory(win) {
	if (win === undefined || win === null) {
		var all = $('.wind[app="health"]');
		if (all.length > 1) { all.each(function() { healthRenderHistory(this); }); return; }
		win = healthWindowFor();
	}
	var w = healthWind(win);
	var list = healthSelect(w, '#health_history_list');
	if (!list.length) { return; }
	var st = healthState(w) || healthScratchState();
	var now = parseInt(healthSelect(w, '#health').attr('data-now') || '0', 10) || Date.now();
	var since = now - (healthSpanMs[st.healthSpan] || healthSpanMs.day);
	var rows = $.grep(healthExperiences, function(e) {
		return (parseFloat(e.ts) || 0) >= since;
	});
	rows.sort(function(a, b) { return (parseFloat(b.ts) || 0) - (parseFloat(a.ts) || 0); });
	if (!rows.length) {
		list.html('<div class="health_note">' + healthT('Nothing in this span.') + '</div>');
		return;
	}
	var html = '';
	$.each(rows, function(i, e) {
		var k = healthKind[e.kind] || { label: e.kind, color: '#888' };
		var when = '';
		try { when = new Date(parseInt(e.ts, 10)).toLocaleString(); } catch (err) {}
		html += '<div class="health_row"><span class="health_dot" style="background-color:' + k.color + '"></span>'
			+ '<span>' + healthT(k.label) + '</span>'
			+ '<span class="health_time">' + healthZoneLabel(e.zone) + '</span>'
			+ '<span class="health_time">' + when + '</span></div>';
	});
	list.html(html);
}

function healthRenderDesignate(win) {
	if (win === undefined || win === null) {
		var all = $('.wind[app="health"]');
		if (all.length > 1) { all.each(function() { healthRenderDesignate(this); }); return; }
		win = healthWindowFor();
	}
	var w = healthWind(win);
	var box = healthSelect(w, '#health_kinds');
	if (!box.length) { return; }
	var st = healthState(w) || healthScratchState();
	if (box.data('health_built')) {
		box.find('.health_chip').removeClass('health_chip_on')
			.filter('[data-kind="' + st.healthDraftKind + '"]').addClass('health_chip_on');
		return;
	}
	var html = '';
	$.each(healthKindOrder, function(i, key) {
		html += '<button type="button" class="health_chip' + (key === st.healthDraftKind ? ' health_chip_on' : '')
			+ '" data-kind="' + key + '">' + healthT(healthKind[key].label) + '</button>';
	});
	box.html(html).data('health_built', 1);
}

function healthSyncViewChips(win) {
	var w = healthWind(win);
	var st = healthState(w) || healthScratchState();
	healthSelect(w, '#health [data-view]').removeClass('health_chip_on')
		.filter('[data-view="' + st.healthView + '"]').addClass('health_chip_on');
}

// Dress the Guide pill's stage as the drawn character's place: one of its
// three environments (public/js/character_environments.js, the same data
// the cartoon screensaver walks through), picked by calendar day like the
// outfits until Next place steps through them by hand. The palette becomes
// the room's CSS variables, its first props stand at the edges, and the
// window and lamp only belong to a house or a cave. Without the
// environments file the stage keeps Jawn's room. The remembered place is
// per window and per character: a character change (Shuffle's noon and
// midnight turns included) starts again at that day's place.
function healthGuideStageEnvironment(win, advance) {
	var w = healthWind(win);
	var room = healthSelect(w, '#health_guide_room');
	if (!room.length || !room[0]) { return; }
	var envFor = (typeof window !== 'undefined' && typeof window.JawnCharacterEnvironmentFor === 'function')
		? window.JawnCharacterEnvironmentFor
		: ((typeof JawnCharacterEnvironmentFor === 'function') ? JawnCharacterEnvironmentFor : null);
	if (!envFor) { return; }
	var id = healthSelect(w, '#health_guide_room_face svg').attr('data-character')
		|| healthSelect(w, '#health_guide_character').val() || 'jawn';
	if (id === 'shuffle') { id = 'jawn'; }
	var day = (typeof thejawnFaceDayIndex === 'function')
		? thejawnFaceDayIndex()
		: Math.floor(Date.UTC(new Date().getFullYear(), new Date().getMonth(), new Date().getDate()) / 86400000);
	var cast = (typeof window !== 'undefined' && window.JawnCharacterEnvironments)
		? (window.JawnCharacterEnvironments[id] || window.JawnCharacterEnvironments.jawn) : null;
	var count = (cast && cast.environments && cast.environments.length) ? cast.environments.length : 3;
	var st = healthState(w) || healthScratchState();
	var index = (st.healthGuidePlaceId === id && st.healthGuidePlaceIndex >= 0)
		? st.healthGuidePlaceIndex % count
		: Math.abs(Math.floor(day)) % count;
	if (advance) { index = (index + 1) % count; }
	var env = envFor(id, index);
	if (!env) { return; }
	st.healthGuidePlaceId = id;
	st.healthGuidePlaceIndex = index;
	var vars = {
		'--env-sky': env.sky, '--env-sky2': env.sky2 || env.sky,
		'--env-ground': env.ground, '--env-grounddeep': env.ground2 || env.ground,
		'--env-accent': env.accent
	};
	for (var name in vars) {
		var value = vars[name];
		if (value && /^#[0-9a-f]{6}$/i.test(value)) { room[0].style.setProperty(name, value); }
	}
	var kind = env.kind || 'house';
	room.attr('data-kind', kind);
	if (env.name) { room.attr('title', env.name); }
	var winEl = healthSelect(w, '#health_guide_room .health_guide_window');
	var lampEl = healthSelect(w, '#health_guide_room .health_guide_lamp');
	if (kind === 'house') { winEl.removeAttr('hidden'); } else { winEl.attr('hidden', 'hidden'); }
	if (kind === 'house' || kind === 'cave') { lampEl.removeAttr('hidden'); } else { lampEl.attr('hidden', 'hidden'); }
	if (typeof JawnCharacterEnvironmentPropUrl === 'function' && env.props && env.props.length) {
		var left = JawnCharacterEnvironmentPropUrl(env.props[0]);
		if (left) { healthSelect(w, '#health_guide_room .health_guide_prop_left').attr('src', left); }
		var rightProp = env.props[1] || env.props[0];
		var right = JawnCharacterEnvironmentPropUrl(rightProp);
		if (right) { healthSelect(w, '#health_guide_room .health_guide_prop_right').attr('src', right); }
	}
}

// Next place on the stage: step the drawn character through its other
// places now, instead of waiting for the day to turn.
$(document).on('click', '#health_guide_place_next', function() {
	healthGuideStageEnvironment(healthWindowFor(this), true);
});

function healthShowPill(pill, win) {
	var w = healthWind(win);
	if (!w.length) { return; }
	var st = healthState(w);
	if (!st) { return; }
	var allowed = { now: 1, history: 1, designate: 1, wardrobe: 1, appointments: 1, mood: 1, guide: 1 };
	if (!allowed[pill]) { pill = 'now'; }
	healthScrollSave(w);
	st.healthPill = pill;
	healthRememberChoice('jawnos_health_pill', pill);
	healthSelect(w, '#health .health_pill').removeClass('health_pill_on')
		.filter('[data-pill="' + pill + '"]').addClass('health_pill_on');
	healthSelect(w, '#health_now, #health_history, #health_designate, #health_wardrobe, #health_appointments, #health_mood, #health_guide').attr('hidden', 'hidden');
	healthSelect(w, '#health_' + pill).removeAttr('hidden');
	// The Guide pill's stage is the character's place for the day, not the
	// body outline: the figure rests (hidden, not un-drawn, so its geometry
	// survives) and the large face stands in its environment instead.
	var guideStage = (pill === 'guide');
	healthSelect(w, '#health_body, #health .health_scene, #health .health_view_chips, #health_zone_hint').css('visibility', guideStage ? 'hidden' : '');
	if (guideStage) { healthSelect(w, '#health_guide_room').removeAttr('hidden'); healthGuideStageEnvironment(w); }
	else { healthSelect(w, '#health_guide_room').attr('hidden', 'hidden'); }
	if (typeof healthPillChanged === 'function') { healthPillChanged(pill, w); }
	if (pill === 'history') { healthRenderHistory(w); }
	if (pill === 'designate') { healthRenderDesignate(w); }
	if (pill === 'wardrobe' && typeof healthWardrobeShow === 'function') { healthWardrobeShow(w); }
	if (pill === 'appointments' && typeof healthAppointmentsShow === 'function') { healthAppointmentsShow(w); }
	if (pill === 'mood') { healthRenderMood(w); }
	if (pill === 'guide' && typeof personaEditorInit === 'function') { personaEditorInit(); }
	healthScrollRestore(w);
}

function healthSave(options, win) {
	options = options || {};
	var w = healthWindowFor(win);
	var payload = {
		experiences: JSON.stringify(healthExperiences),
		unlock: healthSelect(w, '#health').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	};
	if (options.start_uuid) { payload.start_uuid = options.start_uuid; }
	$.post('/manager/wellness/experiences', payload, function(r) {
		if (r && r.ok) {
			healthExperiences = r.experiences || [];
			healthDrawFigure();
			healthRenderNow();
			healthRenderHistory();
		}
	}, 'json');
}

// The person picker and the "how are you feeling" prompt share the wellness
// write route: a change of person remembers the choice, and a recorded feeling
// becomes a pos=feel appointment for that person's window.
function healthSubjectInit(win) {
	var sel = healthSelect(win, '#health_subject');
	if (sel.length && !sel.val()) { sel.val(sel.find('option').first().val() || ''); }
}

function healthWellnessPost(data, done, win) {
	var w = healthWindowFor(win);
	$.extend(data, {
		unlock: healthSelect(w, '#health').attr('unlock') || '',
		device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
		browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
	});
	$.post('/manager/wellness/appointments', data, function(r) {
		if (typeof done === 'function') { done(r || {}); }
	}, 'json');
}

$(document).on('change', '#health_subject', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	st.healthFeelContext = '';
	healthSelect(win, '#health_feel_note').text('');
	healthWellnessPost({ op: 'subject', person: $(this).val() || '' }, function() {
		// The machine choice belongs to the person, so redraw the window with
		// the new subject's saved choice selected.
		healthFetch(win);
	}, win);
});

// The Mood panel's two switches share the wellness write route. Save is one
// call; the selector is redrawn from the normalised list the server returns.
$(document).on('change', '#health_prosody_sources', function() {
	var win = healthWindowFor(this);
	var selected = $(this).val();
	if (!$.isArray(selected)) { selected = selected ? [selected] : []; }
	healthWellnessPost({ op: 'prosody_sources', sources: JSON.stringify(selected) }, function(r) {
		if (r && r.ok) {
			healthProsodySources = $.isArray(r.sources) ? r.sources : [];
			healthSelectSources(healthProsodySources, win);
		}
	}, win);
});

$(document).on('change', '#health_initiative_voice', function() {
	healthWellnessPost({ op: 'initiative_voice', value: $(this).is(':checked') ? 'on' : 'off' }, null, healthWindowFor(this));
});

// The coding agent's reading is opt-in; the server stores it house-wide and the
// worker checks it before it writes a feeling.
$(document).on('change', '#health_coding_feel', function() {
	healthWellnessPost({ op: 'coding_feel', value: $(this).is(':checked') ? 'on' : 'off' }, null, healthWindowFor(this));
});

$(document).on('change', '#health_guide_feel', function() {
	healthWellnessPost({ op: 'guide_feel', value: $(this).is(':checked') ? 'on' : 'off' }, null, healthWindowFor(this));
});

// The Guide pill's companion switch. The setting is house-wide, so every
// screen shows him; this tab also moves him at once, without a reload.
$(document).on('change', '#health_thejawn_companion', function() {
	var on = $(this).is(':checked');
	healthWellnessPost({ op: 'thejawn_companion', value: on ? 'on' : 'off' }, function(r) {
		if (r && r.ok && typeof thejawnCompanionSet === 'function') { thejawnCompanionSet(on); }
	}, healthWindowFor(this));
});

// How big he is drawn on the desktop. House-wide like the switch; this tab
// resizes him at once when the server accepts the size.
$(document).on('change', '#health_thejawn_size', function() {
	var size = $(this).val() || 'medium';
	healthWellnessPost({ op: 'thejawn_companion_size', value: size }, function(r) {
		if (r && r.ok && typeof thejawnCompanionSize === 'function') { thejawnCompanionSize(r.value || size); }
	}, healthWindowFor(this));
});

// The Guide's avatar. The choice is house-wide, so this tab swaps the two
// Guide faces and the desktop companion at once; the server returns the
// rendered rig, so the swap needs no reload. Shared by the character
// picker and the Shuffle cadence picker: a reply whose resolved character
// is the one already showing only re-arms the slot watcher at the new
// cadence instead of replaying a transition to the same face.
function healthGuideCharacterApply(win, r) {
	if (!r || !r.ok || !r.html) { return; }
	var companion = $('#thejawn_companion');
	var swapCount = (window.__jawnosHealthFaceSwaps || 0) + 1;
	window.__jawnosHealthFaceSwaps = swapCount;
	var fx = (typeof THEJAWN_FACE_TRANSITIONS !== 'undefined' && THEJAWN_FACE_TRANSITIONS.length)
		? THEJAWN_FACE_TRANSITIONS[swapCount % THEJAWN_FACE_TRANSITIONS.length] : 'poof';
	var moodNow = healthSelect(win, '#health_guide_face svg').attr('data-mood') || 'calm';
	var minutesNow = parseFloat(healthSelect(win, '#health_guide_shuffle_minutes').val()) || r.minutes || 720;
	var swapOpts = { mood: moodNow, daily: true, shuffle: (r.value || '') === 'shuffle', shuffleMinutes: minutesNow };
	var faceSvgs = [];
	healthSelect(win, '#health_guide_face svg, #health_guide_room_face svg').each(function() { faceSvgs.push(this); });
	var compSvg = companion.length ? companion.find('svg').first()[0] : null;
	if (companion.length) {
		companion.attr('data-character-choice', r.value || '');
		companion.attr('data-shuffle-minutes', minutesNow);
	}
	healthSelect(win, '#health_guide_face, #health_guide_room_face').attr('data-shuffle-minutes', minutesNow);
	if (typeof thejawnFaceSwapAndMount === 'function') {
		faceSvgs.concat(compSvg ? [compSvg] : []).forEach(function(svg) {
			var current = svg.getAttribute('data-character') || '';
			if (r.id && current === r.id && svg.__thejawnFace && svg.__thejawnFace.opts) {
				svg.__thejawnFace.opts.shuffleMinutes = minutesNow;
				if (typeof thejawnFaceShuffleSlot === 'function') {
					svg.__thejawnFace.shuffleSlot = thejawnFaceShuffleSlot(Date.now(), minutesNow);
				}
			} else {
				thejawnFaceSwapAndMount(svg, r.html, fx, swapOpts);
			}
		});
	} else {
		healthSelect(win, '#health_guide_face').html(r.html);
		healthSelect(win, '#health_guide_room_face').html(r.html);
		if (companion.length) {
			var oldSvg = companion.find('svg').first();
			if (oldSvg.length) { oldSvg.replaceWith(r.html); }
			else { companion.prepend(r.html); }
			if (typeof thejawnCompanionMountFace === 'function') { thejawnCompanionMountFace(companion); }
		}
	}
	if (typeof healthGuideStageEnvironment === 'function') { healthGuideStageEnvironment(win); }
	if (companion.length && r.name) {
		companion.attr('aria-label', r.name);
		companion.find('.thejawn_persona_name').text(r.name);
		companion.find('.thejawn_bubble_input').attr('placeholder', healthT('Ask') + ' ' + r.name + '\u2026');
	}
	if (r.name) {
		healthSelect(win, '#health_guide_name').text(r.name);
		healthSelect(win, '#health_guide_speaking_name').text(r.name);
	}
	var role = healthSelect(win, '#health_guide_role');
	if (role.length) {
		if (r.role) { role.text(healthT('Helps with') + ': ' + r.role).removeAttr('hidden'); }
		else { role.text('').attr('hidden', 'hidden'); }
	}
	if (r.value === 'jawn') { healthSelect(win, '#health_guide_persona_hint').attr('hidden', 'hidden'); }
	else { healthSelect(win, '#health_guide_persona_hint').removeAttr('hidden'); }
	healthSelect(win, '#health_guide_shuffle_row').toggle(r.value === 'shuffle');
	if (typeof personaEditorFace === 'function') { personaEditorFace(moodNow); }
}

$(document).on('change', '#health_guide_character', function() {
	var win = healthWindowFor(this);
	healthWellnessPost({ op: 'guide_character', value: $(this).val() || 'jawn' }, function(r) {
		healthGuideCharacterApply(win, r);
	}, win);
});

// How often Shuffle changes character (5 minutes to 24 hours, house-wide).
// The reply re-renders the slot's character at the new cadence, so this
// tab swaps faces only if the cadence change already moved the slot.
$(document).on('change', '#health_guide_shuffle_minutes', function() {
	var win = healthWindowFor(this);
	healthWellnessPost({ op: 'guide_character_shuffle_minutes', value: $(this).val() || '720' }, function(r) {
		healthGuideCharacterApply(win, r);
	}, win);
});

// The person's machine choice for the once-a-day hint. The server normalises the
// person and the machine name, saves the house-wide map and returns it.
$(document).on('change', '#health_initiative_machine', function() {
	var win = healthWindowFor(this);
	healthWellnessPost({
		op: 'initiative_voice_machine',
		person: healthSelect(win, '#health_subject').val() || '',
		machine: $(this).val() || ''
	}, null, win);
});

// The learned budget for the unprompted line. The server returns the new daily
// cap, which the number beside the buttons shows; a dismissal can reach zero.
$(document).on('click', '#health_initiative_more', function() {
	var win = healthWindowFor(this);
	healthWellnessPost({ op: 'initiative_ack', value: 'accept' }, function(r) {
		if (r && r.ok) { healthSelect(win, '#health_initiative_budget').text(r.daily); }
	}, win);
});

$(document).on('click', '#health_initiative_less', function() {
	var win = healthWindowFor(this);
	healthWellnessPost({ op: 'initiative_ack', value: 'dismiss' }, function(r) {
		if (r && r.ok) { healthSelect(win, '#health_initiative_budget').text(r.daily); }
	}, win);
});

// The soft keyboard's microphone choice. The server normalises it and stores it
// house-wide; the keyboard page reads it on its next render, so only the
// returned value is echoed back here.
$(document).on('change', '#health_dictate_mic', function() {
	var el = this;
	healthWellnessPost({ op: 'dictate_mic', value: $(this).val() || 'auto' }, function(r) {
		if (r && r.ok) { $(el).val(r.value || 'auto'); }
	}, healthWindowFor(this));
});

$(document).on('click', '#health_feel_save', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	var box = healthSelect(win, '#health_feel_text');
	var note = healthSelect(win, '#health_feel_note');
	var text = (box.val() || '').replace(/^\s+|\s+$/g, '');
	if (!text) { return; }
	var data = {
		op: 'feel', feeling: text, notes: text, source: 'self',
		person: healthSelect(win, '#health_subject').val() || ''
	};
	if (st.healthFeelContext) { data.context = st.healthFeelContext; }
	healthWellnessPost(data, function(r) {
		if (r && r.ask) {
			// The words were too vague to name a feeling: keep them, remember
			// what was said, and show the one question. The next Record posts
			// the answer with these earlier words as its context.
			st.healthFeelContext = r.context || st.healthFeelContext || text;
			note.text(r.ask);
			box.focus().select();
			return;
		}
		if (r && r.ok) {
			st.healthFeelContext = '';
			note.text('');
			box.val('');
			healthFetch(win);
		}
	}, win);
});

// A pill press, a kind press, a span press, a view press and a zone press are
// all delegated from the document, so a re-render never leaves a stale handler.
$(document).on('click', '#health .health_pill', function() {
	healthShowPill($(this).attr('data-pill'), healthWindowFor(this));
});

$(document).on('click', '#health_history [data-span]', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	st.healthSpan = $(this).attr('data-span') || 'day';
	healthSelect(win, '#health_history [data-span]').removeClass('health_chip_on')
		.filter('[data-span="' + st.healthSpan + '"]').addClass('health_chip_on');
	healthRenderHistory(win);
});

$(document).on('click', '#health [data-view]', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	var v = $(this).attr('data-view');
	st.healthView = (v === 'back') ? 'back' : 'front';
	healthRememberChoice('jawnos_health_view', st.healthView);
	healthSyncViewChips(win);
	healthDrawFigure(win);
	healthRenderNow(win);
});

$(document).on('click', '#health [data-kind]', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	var kind = $(this).attr('data-kind');
	if (!healthKind[kind]) { return; }
	st.healthDraftKind = kind;
	healthSelect(win, '#health [data-kind]').removeClass('health_chip_on')
		.filter('[data-kind="' + kind + '"]').addClass('health_chip_on');
});

$(document).on('mouseover', '#health .health_hit', function() {
	var win = healthWindowFor(this);
	var hint = healthSelect(win, '#health_zone_hint');
	if (hint.length) { hint.text(healthZoneLabel($(this).attr('data-zone'))); }
});

$(document).on('mouseout', '#health .health_hit', function() {
	var win = healthWindowFor(this);
	var hint = healthSelect(win, '#health_zone_hint');
	if (hint.length) { hint.text(''); }
});

$(document).on('click', '#health .health_hit', function() {
	var win = healthWindowFor(this);
	if (healthSelect(win, '#health_designate').is(':hidden')) { return; }
	// A picked appointment owns the next body tap; health_search.js places it.
	if (typeof healthSearchPick !== 'undefined' && healthSearchPick) { return; }
	var st = healthState(win) || healthScratchState();
	var zone = $(this).attr('data-zone');
	if (!zone || !healthKind[st.healthDraftKind]) { return; }
	var uuid = 'e' + Date.now() + Math.floor(Math.random() * 1000000);
	healthExperiences.push({ uuid: uuid, zone: zone, kind: st.healthDraftKind, severity: 0.6, ts: Date.now() });
	healthDrawFigure();
	healthRenderNow();
	healthSave({ start_uuid: uuid }, win);
});

$(document).on('click', '#health_now [data-remove]', function(e) {
	e.stopPropagation();
	var at = parseInt($(this).attr('data-remove'), 10);
	if (!isFinite(at) || at < 0 || at >= healthExperiences.length) { return; }
	healthExperiences.splice(at, 1);
	healthDrawFigure();
	healthRenderNow();
	healthSave(undefined, healthWindowFor(this));
});

$(document).on('click', '#health_now [data-unwear]', function(e) {
	e.stopPropagation();
	var id = $(this).attr('data-unwear') || '';
	if (id && typeof healthWardrobeUnwear === 'function') { healthWardrobeUnwear(id); }
});

$(document).on('click', '#health_record', function() {
	healthSave(undefined, healthWindowFor(this));
});

$(document).on('click', '#health_clear', function() {
	healthExperiences = [];
	healthDrawFigure();
	healthRenderNow();
	healthRenderHistory();
	healthSave(undefined, healthWindowFor(this));
});

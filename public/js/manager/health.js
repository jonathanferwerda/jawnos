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
var healthFeelingActions = {};
// The qualified symptom shelf the server builds from Domain::HealthVocabulary:
// { zones: { zone: [row] }, parts: { part: [row] } }. The client merges the
// tapped part's rows with its zone's, the same way a close-up carries its zone.
var healthZoneSymptoms = { zones: {}, parts: {} };
// The check-in questions the server grounds in the record and the derivation.
var healthCheckin = [];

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
	joy:         { label: 'Joy',         color: '#e0b81e' },
	// The qualified descriptors the per-part shelf adds. They keep their own
	// colour on the glow and in the record; the broad chips stay the 13 above.
	itch:        { label: 'Itch',        color: '#d98c1f' },
	rash:        { label: 'Rash',        color: '#d95f59' },
	lesion:      { label: 'Lesion',      color: '#8a5a2b' },
	weakness:    { label: 'Weakness',    color: '#7a8a99' },
	sensory:     { label: 'Sensory',     color: '#2f9e8f' },
	sick:        { label: 'Sick',        color: '#6a9e3b' },
	breath:      { label: 'Breath',      color: '#2b7fb8' },
	heart:       { label: 'Heart',       color: '#c0447a' }
};
var healthKindOrder = [
	'pain', 'headache', 'sore_throat', 'cold', 'flu', 'fever',
	'swelling', 'numbness', 'stiffness', 'fatigue', 'anxiety', 'low_mood', 'joy',
	'itch', 'rash', 'lesion', 'weakness', 'sensory', 'sick', 'breath', 'heart'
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
		healthLayer: healthRememberedChoice('jawnos_health_layer', ['skin', 'skeleton'], 'skin'),
		healthPill: healthRememberedChoice('jawnos_health_pill', ['now', 'history', 'designate', 'wardrobe', 'appointments', 'mood', 'guide'], 'now'),
		healthGlowProvider: null,
		healthZoom: '',
		healthFeelContext: '',
		// The body part whose symptom shelf is open, and the qualifiers chosen
		// before a descriptor is picked.
		healthSymptomZone: '',
		healthSymptomPart: '',
		healthSymptomEvidence: 'unknown',
		healthSymptomPattern: '',
		healthSymptomOnset: 'now',
		healthSymptomCare: '',
		// A descriptor outside the closed shelf: the person's own words and the
		// broad family it should glow as.
		healthSymptomCustom: '',
		healthSymptomCustomKind: 'pain',
		healthSymptomOpen: false,
		// The "how are you feeling" conversation: its turns live with the window,
		// so a re-render keeps them and a second Health window keeps its own.
		healthFeelTurns: [],
		healthFeelTurn: 0,
		healthFeelAsked: {},
		healthFeelHidden: false,
		healthFeelPrivacy: false,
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
	healthLoadVocabulary(w);
	healthLoadSymptoms(w);
	healthLoadCheckin(w);
	healthLoadFeelingActions(w);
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
	healthSyncLayerChips(w);
	healthZoomPickerInit(w);
	healthZoomSync(w);
	healthDrawFigure(w);
	healthRenderNow(w);
	healthRenderNowFeelings(w);
	healthRenderFeelThread(w);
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
	try { healthExperiences = JSON.parse(raw) || []; } catch (e) { healthExperiences = []; }
	if (!$.isArray(healthExperiences)) { healthExperiences = []; }
}

// The words the server knows for a feeling, a body part and a kind. Every
// pos=feel app the house holds is in this list, so a manually added feeling
// seeds the stage's weather without a code edit. health_environments.js
// reads it before its static fallback.
function healthLoadVocabulary(win) {
	var el = healthSelect(win, '#health_vocabulary');
	var list = [];
	if (el.length) { try { list = JSON.parse(el.text()) || []; } catch (e) { list = []; } }
	if (!$.isArray(list)) { list = []; }
	if (typeof window !== 'undefined') { window.JAWN_HEALTH_VOCABULARY = list; }
}

// The feeling -> linked action map the Relational board keeps. The Health page
// reads it once; Now names the actions beside a recent feeling.
// The symptom shelf, and the check-in questions grounded in the record. Both
// are server-built and read once per render, like the vocabulary above.
function healthLoadSymptoms(win) {
	var el = healthSelect(win, '#health_zone_symptoms');
	var data = {};
	if (el.length && el.text()) { try { data = JSON.parse(el.text()) || {}; } catch (e) { data = {}; } }
	healthZoneSymptoms = {
		zones: (data && typeof data.zones === 'object' && data.zones) ? data.zones : {},
		parts: (data && typeof data.parts === 'object' && data.parts) ? data.parts : {}
	};
}

function healthLoadCheckin(win) {
	var el = healthSelect(win, '#health_checkin');
	healthCheckin = [];
	if (el.length && el.text()) {
		try { healthCheckin = JSON.parse(el.text()) || []; } catch (e) { healthCheckin = []; }
	}
	if (!$.isArray(healthCheckin)) { healthCheckin = []; }
}

function healthLoadFeelingActions(win) {
	var el = healthSelect(win, '#health_feeling_actions');
	var map = {};
	if (el.length) { try { map = JSON.parse(el.text()) || {}; } catch (e) { map = {}; } }
	healthFeelingActions = (map && typeof map === 'object' && !$.isArray(map)) ? map : {};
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
	// Cartoon proportions: a rounder head sitting on the same chin line, so
	// the shoulders, limbs and zone anchors stay where they were. It is only
	// slightly wider than tall, and the shoulder floor below keeps the head
	// from outgrowing the body on a short, narrow-shouldered profile.
	var headRy = (21 + (age > 60 ? 1 : 0)) * headScale;
	var headRx = (22.5 + (age > 60 ? 1 : 0)) * headScale;
	var headCy = 47 + stoop;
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
	// Keep the cartoon head narrower than the shoulders even for a short,
	// slight or narrowly measured profile.
	shoulderHalf = Math.max(shoulderHalf, headRx * 1.05);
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
		pair('eye', c - 9, g.headCy - 1, 7, 7);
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
	// The pelvis zone reaches down over the groin so the reproductive anatomy
	// and the pelvic organs are tappable on the whole-body figure.
	a.pelvis = { cx: c, cy: g.pelvisY + 4, rx: g.hipHalf * 0.82, ry: 16 };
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

// A limb is two strokes: the figure ink underneath, a thicker skin stroke
// over it, so the limb reads as a filled cartoon capsule with a bold outline. Both widths are written
// inline as well as in the attribute: the .health_figure class sets a
// stroke-width (and stroke colour) of its own, and CSS beats the
// presentation attribute, which is why the arms used to draw as sticks.
function healthLimb(x1, y1, x2, y2, w) {
	var pts = 'x1="' + x1 + '" y1="' + y1 + '" x2="' + x2 + '" y2="' + y2 + '" stroke-linecap="round"';
	return '<line class="health_figure" ' + pts + ' stroke-width="' + (w + 4.2) + '" style="stroke-width:' + (w + 4.2) + '"></line>'
		+ '<line class="health_limb_skin" ' + pts + ' stroke-width="' + w + '" style="stroke:#ffe3c2;stroke-width:' + w + '"></line>';
}

function healthHand(x, y, side) {
	var thumbX = x + (side < 0 ? 7 : -7);
	var s = '';
	s += '<ellipse class="health_figure" data-part="hand" cx="' + x + '" cy="' + y + '" rx="7.5" ry="9.5"></ellipse>';
	s += '<circle class="health_figure" data-part="thumb" cx="' + thumbX + '" cy="' + (y + 1) + '" r="3.2"></circle>';
	for (var i = -1; i <= 1; i += 2) {
		s += '<path class="health_feature_line" data-part="finger" d="M ' + (x + i * 2.2) + ' ' + (y + 3.4) + ' Q ' + (x + i * 3.1) + ' ' + (y + 5.6) + ' ' + (x + i * 2.4) + ' ' + (y + 7.8) + '"></path>';
	}
	return s;
}

function healthFoot(x, y) {
	var s = '';
	s += '<ellipse class="health_figure" data-part="foot" cx="' + x + '" cy="' + y + '" rx="11.5" ry="6.2"></ellipse>';
	for (var i = -1; i <= 1; i++) {
		s += '<circle class="health_feature" data-part="toe" cx="' + (x + i * 4.6) + '" cy="' + (y + 2.7) + '" r="1.3"></circle>';
	}
	return s;
}

/* External reproductive anatomy in the body map's clinical cartoon style.
   Coordinates are local: x centred on 0, y=0 at the top of the pubic mound,
   so one drawing scales for the whole-body figure and the pelvis close-up.
   Female draws the vulva, male the penis and scrotum, and neutral a simple
   unspecified mound. Clothes are painted over it. */
function healthGenitalArt(sex, cx, cy, s, prefix) {
	var X = function (v) { return Math.round((cx + v * s) * 100) / 100; };
	var Y = function (v) { return Math.round((cy + v * s) * 100) / 100; };
	var Z = function (v) { return Math.round(v * s * 100) / 100; };
	var p = prefix || '';
	// The whole-body figure is drawn at half scale, where the finest inner
	// lines would turn into a smudge; the close-ups keep every detail.
	var fine = s >= 0.9;
	var s0 = '';
	if (sex === 'female') {
		s0 += '<path class="health_anatomy" data-part="' + p + 'vulva" d="M ' + X(-13) + ' ' + Y(-4)
			+ ' Q ' + X(-16) + ' ' + Y(12) + ' ' + X(-7) + ' ' + Y(22)
			+ ' Q ' + X(0) + ' ' + Y(28) + ' ' + X(7) + ' ' + Y(22)
			+ ' Q ' + X(16) + ' ' + Y(12) + ' ' + X(13) + ' ' + Y(-4)
			+ ' Q ' + X(0) + ' ' + Y(-10) + ' ' + X(-13) + ' ' + Y(-4) + ' Z"></path>';
		s0 += '<path class="health_anatomy_line" data-part="' + p + 'labia" d="M ' + X(0) + ' ' + Y(2)
			+ ' Q ' + X(-6) + ' ' + Y(10) + ' ' + X(-1) + ' ' + Y(20) + '"></path>';
		if (fine) {
			s0 += '<path class="health_anatomy_line" d="M ' + X(-5) + ' ' + Y(2)
				+ ' Q ' + X(-9) + ' ' + Y(11) + ' ' + X(-4) + ' ' + Y(19) + '"></path>';
			s0 += '<path class="health_anatomy_line" d="M ' + X(5) + ' ' + Y(2)
				+ ' Q ' + X(9) + ' ' + Y(11) + ' ' + X(4) + ' ' + Y(19) + '"></path>';
			s0 += '<ellipse class="health_anatomy_line" data-part="' + p + 'vaginal_opening" cx="' + X(0) + '" cy="' + Y(18) + '" rx="' + Z(3.2) + '" ry="' + Z(4.2) + '"></ellipse>';
			s0 += '<path class="health_anatomy_line" data-part="' + p + 'clitoris" d="M ' + X(-4) + ' ' + Y(1)
				+ ' Q ' + X(0) + ' ' + Y(-3) + ' ' + X(4) + ' ' + Y(1) + '"></path>';
		}
	} else if (sex === 'male') {
		s0 += '<ellipse class="health_anatomy" data-part="' + p + 'scrotum" cx="' + X(0) + '" cy="' + Y(10)
			+ '" rx="' + Z(16) + '" ry="' + Z(10) + '"></ellipse>';
		if (fine) {
			s0 += '<ellipse class="health_anatomy_line" data-part="' + p + 'testis_left" cx="' + X(-9) + '" cy="' + Y(11)
				+ '" rx="' + Z(5) + '" ry="' + Z(6) + '"></ellipse>';
			s0 += '<ellipse class="health_anatomy_line" data-part="' + p + 'testis_right" cx="' + X(9) + '" cy="' + Y(11)
				+ '" rx="' + Z(5) + '" ry="' + Z(6) + '"></ellipse>';
		}
		s0 += '<path class="health_anatomy" data-part="' + p + 'penis" d="M ' + X(-5.5) + ' ' + Y(-10)
			+ ' Q ' + X(-5.5) + ' ' + Y(-14) + ' ' + X(0) + ' ' + Y(-14)
			+ ' Q ' + X(5.5) + ' ' + Y(-14) + ' ' + X(5.5) + ' ' + Y(-10)
			+ ' L ' + X(5.5) + ' ' + Y(6) + ' Q ' + X(5.5) + ' ' + Y(11) + ' ' + X(0) + ' ' + Y(11)
			+ ' Q ' + X(-5.5) + ' ' + Y(11) + ' ' + X(-5.5) + ' ' + Y(6) + ' Z"></path>';
		s0 += '<ellipse class="health_anatomy" data-part="' + p + 'glans" cx="' + X(0) + '" cy="' + Y(10)
			+ '" rx="' + Z(7) + '" ry="' + Z(6.2) + '"></ellipse>';
		if (fine) {
			s0 += '<path class="health_anatomy_line" d="M ' + X(-4.5) + ' ' + Y(7)
				+ ' Q ' + X(0) + ' ' + Y(4) + ' ' + X(4.5) + ' ' + Y(7) + '"></path>';
		}
	} else {
		s0 += '<path class="health_anatomy" data-part="' + p + 'genitals" d="M ' + X(-12) + ' ' + Y(-4)
			+ ' Q ' + X(0) + ' ' + Y(-9) + ' ' + X(12) + ' ' + Y(-4)
			+ ' Q ' + X(12) + ' ' + Y(14) + ' ' + X(0) + ' ' + Y(23)
			+ ' Q ' + X(-12) + ' ' + Y(14) + ' ' + X(-12) + ' ' + Y(-4) + ' Z"></path>';
		s0 += '<path class="health_anatomy_line" d="M ' + X(0) + ' ' + Y(3) + ' L ' + X(0) + ' ' + Y(17) + '"></path>';
	}
	return s0;
}

/* The chest and external reproductive anatomy on the whole-body figure, drawn
   after the torso and before the clothes. The back view has none. */
function healthBodyAnatomy(g, view) {
	if (view === 'back') { return ''; }
	var c = g.cx;
	var sex = g.sex || 'neutral';
	var half = g.chestHalf;
	var cy = g.chestY + 4;
	var s = '';
	var arc = function (sign, k, lift, close) {
		var x0 = c + sign * half * 0.9 * k;
		var x1 = c + sign * half * 1.02 * k;
		var x2 = c + sign * half * 0.36 * k;
		var x3 = c + sign * half * 0.08 * k;
		var x4 = c + sign * 1.5;
		var d = 'M ' + x0 + ' ' + (cy + lift)
			+ ' Q ' + x1 + ' ' + (cy + lift + 18 * k) + ' ' + x2 + ' ' + (cy + lift + 20 * k)
			+ ' Q ' + x3 + ' ' + (cy + lift + 16 * k) + ' ' + x4 + ' ' + (cy + lift + 3);
		if (close) { d += ' L ' + x0 + ' ' + (cy + lift) + ' Z'; }
		return d;
	};
	if (sex === 'female' || sex === 'neutral') {
		var k = sex === 'female' ? 1 : 0.78;
		var lift = sex === 'female' ? -2 : 0;
		for (var i = -1; i <= 1; i += 2) {
			var side = i < 0 ? 'left' : 'right';
			s += '<path class="health_anatomy_soft" d="' + arc(i, k, lift, true) + '"></path>';
			s += '<path class="health_anatomy_line" data-part="body_breast_' + side + '" d="' + arc(i, k, lift, false) + '"></path>';
			s += '<circle class="health_feature" data-part="body_nipple_' + side + '" cx="' + (c + i * half * 0.45 * k) + '" cy="' + (cy + lift + 12 * k) + '" r="' + (sex === 'female' ? 1.5 : 1.2) + '"></circle>';
		}
	} else {
		for (var j = -1; j <= 1; j += 2) {
			var sideM = j < 0 ? 'left' : 'right';
			s += '<path class="health_anatomy_line" data-part="body_pec_' + sideM + '" d="M ' + (c + j * half * 0.86) + ' ' + (cy + 4)
				+ ' Q ' + (c + j * half * 0.5) + ' ' + (cy + 16) + ' ' + (c + j * 2) + ' ' + (cy + 8) + '"></path>';
			s += '<circle class="health_feature" data-part="body_nipple_' + sideM + '" cx="' + (c + j * half * 0.48) + '" cy="' + (cy + 12) + '" r="1.2"></circle>';
		}
	}
	s += healthGenitalArt(sex, c, g.hipY + 5, 0.5, 'body_');
	return s;
}

/* A gaze dot: the iris, pupil or glint of a cartoon eye. It carries
   data-gaze / data-base-cx / data-base-cy and its travel range so the pointer
   gaze (healthCanvasApplyGaze) can slide it inside the white without
   redrawing the figure; health_cairo computes the same cx/cy up front. */
function healthGazeDot(cls, name, bx, by, r, gx, gy, tx, ty) {
	var x = Math.round((bx + gx * tx) * 1000) / 1000;
	var y = Math.round((by + gy * ty) * 1000) / 1000;
	return '<circle class="' + cls + '" data-gaze="' + name
		+ '" data-base-cx="' + bx + '" data-base-cy="' + by
		+ '" data-gaze-range-x="' + tx + '" data-gaze-range-y="' + ty
		+ '" cx="' + x + '" cy="' + y + '" r="' + r + '"></circle>';
}

/* One cartoon eye: a big white of the eye with a blue-grey iris, dark pupil
   and two glints. */
function healthEye(g, side, cx, gaze) {
	var ex = cx + side * 9;
	var ey = g.headCy - 1;
	var gx = healthClamp(+((gaze && gaze.x) || 0), -1, 1);
	var gy = healthClamp(+((gaze && gaze.y) || 0), -1, 1);
	var tx = 1.7, ty = 2.0;
	var name = side < 0 ? 'left' : 'right';
	var dot = function(cls, bx, by, r) {
		return healthGazeDot(cls, name, bx, by, r, gx, gy, tx, ty);
	};
	var s = '';
	s += '<ellipse class="health_eye_white" cx="' + ex + '" cy="' + ey + '" rx="5.6" ry="6.2"></ellipse>';
	s += dot('health_eye_iris', ex, ey, 2.9);
	s += dot('health_eye_pupil', ex, ey, 1.45);
	s += dot('health_eye_glint', ex - 1.0, ey - 1.2, 0.95);
	s += dot('health_eye_glint health_eye_glint_small', ex + 1.0, ey + 1.0, 0.45);
	s += '<path class="health_brow" d="M ' + (ex - 4.6) + ' ' + (ey - 10.6) + ' Q ' + ex + ' ' + (ey - 13.2) + ' ' + (ex + 4.6) + ' ' + (ey - 10.6) + '"></path>';
	return s;
}

/* ---------------------------------------------------------------------------
   Close-ups: the whole-body figure is the map; a close-up is the same idea one
   level in. A detail region redraws one part larger and lists its finer parts -
   a hand its palm, thumb pad, fingers, knuckles and fingernails; a foot its
   heel, arch, ball, toes and toenails - so every hit zone opens a region and no
   part is a dead end. The Front/Back chips choose the surface (palm or back of
   the hand, top of the foot or sole, face or nape) and swap the torso's two
   sides. A finer part carries the body zone it belongs to, so a tap still
   records a real experience; `part` keeps the finer name beside the zone.
   --------------------------------------------------------------------------- */
function healthDetailPart(id, label, zone, views, cx, cy, rx, ry, deeper, sexes) {
	return { id: id, label: label, zone: zone, views: views, cx: +cx, cy: +cy, rx: +rx, ry: +ry, deeper: deeper || '', sexes: sexes || null };
}

function healthDetailVisible(part, view, profile) {
	if (part.views && $.inArray(view, part.views) < 0) { return false; }
	// Some anatomy exists only in one sex's drawing (the vulva, the penis and
	// scrotum, and the sex-specific organs inside the pelvis). A neutral
	// profile shows the shared or combined view, so its parts carry 'neutral'.
	if (part.sexes && part.sexes.length) {
		var sex = (profile && profile.sex) || 'neutral';
		if ($.inArray(sex, part.sexes) < 0) { return false; }
	}
	return true;
}

// The parts of a region that belong to the current surface, in the order their
// hit areas are drawn: the big regions first, the small ones (nails, knuckles)
// last so they still take the press.
function healthDetailParts(region, view, profile) {
	var out = [];
	var parts = (region && region.parts) || [];
	for (var i = 0; i < parts.length; i++) {
		if (healthDetailVisible(parts[i], view, profile)) { out.push(parts[i]); }
	}
	return out;
}

function healthDetailHits(region, view, profile) {
	var parts = healthDetailParts(region, view, profile);
	var s = '';
	for (var i = 0; i < parts.length; i++) {
		var p = parts[i];
		s += '<ellipse class="health_hit health_hit_detail" data-zone="' + p.zone
			+ '" data-subzone="' + p.id + '" data-label="' + healthEsc(healthT(p.label))
			+ '" cx="' + p.cx + '" cy="' + p.cy + '" rx="' + p.rx + '" ry="' + p.ry + '"></ellipse>';
	}
	return s;
}

// The name of the region a part opens when the person asks to go closer (an
// eye inside the head, the mouth inside the face). Empty means there is no
// deeper drawing.
function healthDetailDeeper(region, sub) {
	var parts = (region && region.parts) || [];
	for (var i = 0; i < parts.length; i++) {
		if (parts[i].id === sub && parts[i].deeper) { return parts[i].deeper; }
	}
	return '';
}

// Where an experience sits inside a close-up: its finer name first, then its
// body zone. An experience recorded on the whole body has no finer name, so it
// lands on the first part of its zone.
function healthDetailPartFor(region, view, zone, part, profile) {
	var parts = healthDetailParts(region, view, profile);
	var i;
	if (part) {
		for (i = 0; i < parts.length; i++) { if (parts[i].id === part) { return parts[i]; } }
	}
	for (i = 0; i < parts.length; i++) { if (parts[i].zone === zone) { return parts[i]; } }
	var all = (region && region.parts) || [];
	if (part) {
		for (i = 0; i < all.length; i++) { if (all[i].id === part) { return all[i]; } }
	}
	for (i = 0; i < all.length; i++) { if (all[i].zone === zone) { return all[i]; } }
	return null;
}

function healthDetailHeadArt(view, profile, gaze) {
	var hair = (healthGeom(profile || {}).hairColor) || '#7a4a28';
	var gx = healthClamp(+((gaze && gaze.x) || 0), -1, 1);
	var gy = healthClamp(+((gaze && gaze.y) || 0), -1, 1);
	var s = '';
	s += '<path class="health_figure" d="M 84 196 Q 82 236 60 252 Q 110 268 160 252 Q 138 236 136 196 Z"></path>';
	s += '<ellipse class="health_figure" cx="46" cy="106" rx="11" ry="20"></ellipse>';
	s += '<ellipse class="health_figure" cx="174" cy="106" rx="11" ry="20"></ellipse>';
	s += '<ellipse class="health_figure" cx="110" cy="98" rx="62" ry="78"></ellipse>';
	if (view === 'back') {
		s += '<path class="health_hair" fill="' + hair + '" d="M 50 88 Q 54 26 110 22 Q 166 26 170 88 Q 174 148 148 178 Q 110 196 72 178 Q 46 148 50 88 Z"></path>';
		s += '<path class="health_feature_line" d="M 110 46 L 110 172"></path>';
	} else {
		s += '<path class="health_hair" fill="' + hair + '" d="M 50 86 Q 56 30 110 28 Q 164 30 170 86 Q 150 62 130 60 Q 110 72 90 60 Q 70 62 50 86 Z"></path>';
		s += '<ellipse class="health_eye_white" cx="84" cy="100" rx="14" ry="13"></ellipse>';
		s += '<ellipse class="health_eye_white" cx="136" cy="100" rx="14" ry="13"></ellipse>';
		s += healthGazeDot('health_eye_iris', 'left', 84, 100, 7, gx, gy, 5, 4.5);
		s += healthGazeDot('health_eye_iris', 'right', 136, 100, 7, gx, gy, 5, 4.5);
		s += healthGazeDot('health_eye_pupil', 'left', 84, 100, 3.4, gx, gy, 5, 4.5);
		s += healthGazeDot('health_eye_pupil', 'right', 136, 100, 3.4, gx, gy, 5, 4.5);
		s += healthGazeDot('health_eye_glint', 'left', 86.4, 97.2, 1.9, gx, gy, 5, 4.5);
		s += healthGazeDot('health_eye_glint', 'right', 138.4, 97.2, 1.9, gx, gy, 5, 4.5);
		s += '<path class="health_feature_line" d="M 66 84 Q 84 74 102 84"></path>';
		s += '<path class="health_feature_line" d="M 118 84 Q 136 74 154 84"></path>';
		s += '<path class="health_feature_line" d="M 110 102 C 118 114 118 122 110 126 C 105 127 102 124 101 121"></path>';
		s += '<ellipse class="health_cheek" cx="72" cy="130" rx="13" ry="7"></ellipse>';
		s += '<ellipse class="health_cheek" cx="148" cy="130" rx="13" ry="7"></ellipse>';
		s += '<path style="fill:#d9737f;stroke:#a94f5b;stroke-width:0.8" d="M 92 143 Q 110 136 128 143 Q 110 150 92 143 Z"></path>';
		s += '<path style="fill:#d9737f;stroke:#a94f5b;stroke-width:0.8" d="M 92 148 Q 110 158 128 148 Q 110 154 92 148 Z"></path>';
		s += '<path class="health_feature_line" d="M 58 130 Q 74 172 110 178 Q 146 172 162 130"></path>';
		s += '<ellipse class="health_feature_line" cx="110" cy="206" rx="7" ry="10"></ellipse>';
		// The thyroid gland wraps the trachea at the lower neck, with two lobes
		// joined by the isthmus.
		s += '<path style="fill:none;stroke:#d8b79a;stroke-width:5;stroke-linecap:round" d="M 110 214 L 110 244"></path>';
		s += '<path style="fill:#e9a7b4;stroke:#a94f5b;stroke-width:1.6" data-part="thyroid_left" d="M 98 214 C 90 214 86 224 88 234 C 90 242 100 244 104 236 C 106 228 104 220 98 214 Z"></path>';
		s += '<path style="fill:#e9a7b4;stroke:#a94f5b;stroke-width:1.6" data-part="thyroid_right" d="M 122 214 C 130 214 134 224 132 234 C 130 242 120 244 116 236 C 114 228 116 220 122 214 Z"></path>';
		s += '<path style="fill:#e9a7b4;stroke:#a94f5b;stroke-width:1.6" data-part="thyroid_isthmus" d="M 104 228 Q 110 224 116 228 L 116 236 Q 110 240 104 236 Z"></path>';
	}
	// The cervical lymph nodes run in two short chains down the sides of the
	// neck, a few small beans joined by a faint vessel line.
	var nodeStyle = 'fill:#f4d7c2;opacity:0.95';
	s += '<path class="health_anatomy_line" style="opacity:0.45" d="M 92 200 Q 87 212 84 232"></path>';
	s += '<path class="health_anatomy_line" style="opacity:0.45" d="M 128 200 Q 133 212 136 232"></path>';
	s += '<ellipse class="health_anatomy_line" data-part="cervical_node_left" cx="87" cy="210" rx="4" ry="6" style="' + nodeStyle + '"></ellipse>';
	s += '<ellipse class="health_anatomy_line" data-part="cervical_node_left" cx="83" cy="223" rx="3.6" ry="5.5" style="' + nodeStyle + '"></ellipse>';
	s += '<ellipse class="health_anatomy_line" data-part="cervical_node_right" cx="133" cy="210" rx="4" ry="6" style="' + nodeStyle + '"></ellipse>';
	s += '<ellipse class="health_anatomy_line" data-part="cervical_node_right" cx="137" cy="223" rx="3.6" ry="5.5" style="' + nodeStyle + '"></ellipse>';
	return s;
}

var healthDetailHead = {
	id: 'head',
	label: 'Head and face',
	viewBox: '0 0 220 270',
	art: function(view, profile, gaze) { return healthDetailHeadArt(view, profile, gaze); },
	parts: [
		healthDetailPart('scalp', 'Scalp', 'head', null, 110, 58, 56, 34, 'brain'),
		healthDetailPart('face', 'Face', 'face', ['front'], 110, 120, 52, 44),
		healthDetailPart('neck', 'Neck', 'neck', null, 110, 218, 30, 28),
		healthDetailPart('nape', 'Nape', 'neck', ['back'], 110, 184, 38, 24),
		healthDetailPart('forehead', 'Forehead', 'head', ['front'], 110, 54, 44, 20, 'brain'),
		healthDetailPart('temple_left', 'Left temple', 'head', ['front'], 62, 90, 14, 22),
		healthDetailPart('temple_right', 'Right temple', 'head', ['front'], 158, 90, 14, 22),
		healthDetailPart('hair', 'Hair', 'head', null, 110, 30, 52, 16),
		healthDetailPart('jaw', 'Jaw', 'jaw', ['front'], 110, 168, 34, 16),
		healthDetailPart('chin', 'Chin', 'jaw', ['front'], 110, 184, 18, 10),
		healthDetailPart('mouth', 'Mouth', 'jaw', ['front'], 110, 148, 24, 14, 'mouth'),
		healthDetailPart('upper_lip', 'Upper lip', 'face', ['front'], 110, 142, 20, 6, 'mouth'),
		healthDetailPart('lower_lip', 'Lower lip', 'face', ['front'], 110, 154, 20, 7, 'mouth'),
		healthDetailPart('ear_left', 'Left ear', 'ear_left', null, 46, 106, 13, 22, 'ear_left'),
		healthDetailPart('ear_right', 'Right ear', 'ear_right', null, 174, 106, 13, 22, 'ear_right'),
		healthDetailPart('eyebrow_left', 'Left eyebrow', 'face', ['front'], 84, 86, 18, 6, 'eye_left'),
		healthDetailPart('eyebrow_right', 'Right eyebrow', 'face', ['front'], 136, 86, 18, 6, 'eye_right'),
		healthDetailPart('eyelid_left', 'Left eyelid', 'eye_left', ['front'], 84, 100, 18, 13, 'eye_left'),
		healthDetailPart('eyelid_right', 'Right eyelid', 'eye_right', ['front'], 136, 100, 18, 13, 'eye_right'),
		healthDetailPart('eye_left', 'Left eye', 'eye_left', ['front'], 84, 100, 16, 12, 'eye_left'),
		healthDetailPart('eye_right', 'Right eye', 'eye_right', ['front'], 136, 100, 16, 12, 'eye_right'),
		healthDetailPart('eyelashes_left', 'Left eyelashes', 'eye_left', ['front'], 84, 92, 18, 5, 'eye_left'),
		healthDetailPart('eyelashes_right', 'Right eyelashes', 'eye_right', ['front'], 136, 92, 18, 5, 'eye_right'),
		healthDetailPart('nose', 'Nose', 'face', ['front'], 110, 118, 12, 18, 'nose'),
		healthDetailPart('cheek_left', 'Left cheek', 'face', ['front'], 72, 130, 14, 9),
		healthDetailPart('cheek_right', 'Right cheek', 'face', ['front'], 148, 130, 14, 9),
		healthDetailPart('throat', 'Throat', 'throat', ['front'], 110, 212, 20, 20),
		healthDetailPart('adam_apple', "Adam's apple", 'throat', ['front'], 110, 206, 9, 11),
		healthDetailPart('cervical_node_left', 'Left cervical lymph nodes', 'neck', null, 82, 217, 12, 18),
		healthDetailPart('cervical_node_right', 'Right cervical lymph nodes', 'neck', null, 138, 217, 12, 18),
		healthDetailPart('thyroid_left', 'Left thyroid lobe', 'neck', ['front'], 97, 228, 11, 13),
		healthDetailPart('thyroid_right', 'Right thyroid lobe', 'neck', ['front'], 123, 228, 11, 13),
		healthDetailPart('thyroid_isthmus', 'Thyroid isthmus', 'neck', ['front'], 110, 232, 9, 7),
		healthDetailPart('mind', 'Mind', 'mind', null, 110, 20, 42, 10, 'brain')
	]
};

function healthTorsoFrontArt(profile) {
	var sex = (profile && profile.sex) || 'neutral';
	var s = '<path class="health_figure" d="M 48 40 Q 110 18 172 40 L 182 118 Q 172 168 166 210 Q 152 266 110 286 Q 68 266 54 210 Q 48 168 38 118 Z"></path>';
	s += '<path class="health_feature_line" d="M 62 58 Q 86 76 110 70 Q 134 76 158 58"></path>';
	if (sex === 'female' || sex === 'neutral') {
		var k = sex === 'female' ? 1 : 0.82;
		for (var i = -1; i <= 1; i += 2) {
			var side = i < 0 ? 'left' : 'right';
			var xo = 110 + i * 42 * k;
			var xi = 110 + i * 4;
			var cx0 = (xo + xi) / 2;
			s += '<path class="health_anatomy_soft" d="M ' + xo + ' 96 Q ' + (xo + i * 4 * k) + ' 132 ' + cx0 + ' 134 Q ' + (xi - i * 2) + ' 132 ' + xi + ' 100 Z"></path>';
			s += '<path class="health_anatomy_line" data-part="breast_' + side + '" d="M ' + xo + ' 96 Q ' + (xo + i * 4 * k) + ' 132 ' + cx0 + ' 134 Q ' + (xi - i * 2) + ' 132 ' + xi + ' 100"></path>';
			s += '<circle class="health_feature" data-part="nipple_' + side + '" cx="' + (cx0 + i * 2) + '" cy="116" r="2.2"></circle>';
		}
	} else {
		for (var j = -1; j <= 1; j += 2) {
			var sideM = j < 0 ? 'left' : 'right';
			s += '<path class="health_anatomy_line" data-part="pec_' + sideM + '" d="M ' + (110 + j * 42) + ' 100 Q ' + (110 + j * 26) + ' 124 ' + (110 + j * 4) + ' 112"></path>';
			s += '<circle class="health_feature" data-part="nipple_' + sideM + '" cx="' + (110 + j * 27) + '" cy="114" r="2.2"></circle>';
		}
	}
	s += '<path class="health_feature_line" d="M 68 172 Q 84 186 110 184 Q 136 186 152 172"></path>';
	s += '<path class="health_feature_line" d="M 84 210 Q 96 220 110 220 Q 124 220 136 210"></path>';
	s += '<circle class="health_feature_line" cx="110" cy="232" r="4"></circle>';
	// The axillary lymph nodes sit in each armpit, a small chain just outside
	// the chest contour.
	var axStyle = 'fill:#f4d7c2;opacity:0.95';
	s += '<path class="health_anatomy_line" style="opacity:0.45" d="M 50 70 Q 58 82 54 100"></path>';
	s += '<path class="health_anatomy_line" style="opacity:0.45" d="M 170 70 Q 162 82 166 100"></path>';
	s += '<ellipse class="health_anatomy_line" data-part="axillary_node_left" cx="53" cy="79" rx="4" ry="6" style="' + axStyle + '"></ellipse>';
	s += '<ellipse class="health_anatomy_line" data-part="axillary_node_left" cx="56" cy="92" rx="3.6" ry="5.5" style="' + axStyle + '"></ellipse>';
	s += '<ellipse class="health_anatomy_line" data-part="axillary_node_right" cx="167" cy="79" rx="4" ry="6" style="' + axStyle + '"></ellipse>';
	s += '<ellipse class="health_anatomy_line" data-part="axillary_node_right" cx="164" cy="92" rx="3.6" ry="5.5" style="' + axStyle + '"></ellipse>';
	return s;
}

var healthDetailTorsoFront = {
	id: 'torso_front',
	label: 'Front of torso',
	viewBox: '0 0 220 300',
	art: function(view, profile) { return healthTorsoFrontArt(profile); },
	parts: [
		healthDetailPart('chest', 'Chest', 'chest', null, 110, 96, 62, 48, 'inside_chest'),
		healthDetailPart('stomach', 'Stomach', 'stomach', null, 110, 174, 54, 38, 'inside_belly'),
		healthDetailPart('abdomen', 'Abdomen', 'abdomen', null, 110, 244, 44, 34, 'inside_belly'),
		healthDetailPart('breast_left', 'Left breast', 'chest', ['front'], 87, 112, 26, 23),
		healthDetailPart('breast_right', 'Right breast', 'chest', ['front'], 133, 112, 26, 23),
		healthDetailPart('collarbone_left', 'Left collarbone', 'chest', null, 78, 60, 28, 8),
		healthDetailPart('collarbone_right', 'Right collarbone', 'chest', null, 142, 60, 28, 8),
		healthDetailPart('rib_left', 'Left ribs', 'chest', null, 78, 106, 16, 38, 'inside_chest'),
		healthDetailPart('rib_right', 'Right ribs', 'chest', null, 142, 106, 16, 38, 'inside_chest'),
		healthDetailPart('sternum', 'Sternum', 'chest', null, 110, 88, 11, 38),
		healthDetailPart('waist_left', 'Left side of waist', 'abdomen', null, 62, 206, 14, 24),
		healthDetailPart('waist_right', 'Right side of waist', 'abdomen', null, 158, 206, 14, 24),
		healthDetailPart('navel', 'Navel', 'abdomen', null, 110, 232, 7, 7),
		healthDetailPart('nipple_left', 'Left nipple', 'chest', ['front'], 95, 116, 9, 9),
		healthDetailPart('nipple_right', 'Right nipple', 'chest', ['front'], 125, 116, 9, 9),
		healthDetailPart('axillary_node_left', 'Left axillary lymph nodes', 'chest', ['front'], 56, 86, 12, 17),
		healthDetailPart('axillary_node_right', 'Right axillary lymph nodes', 'chest', ['front'], 164, 86, 12, 17)
	]
};

var healthDetailTorsoBack = {
	id: 'torso_back',
	label: 'Back of torso',
	viewBox: '0 0 220 300',
	art: function() {
		return '<path class="health_figure" d="M 48 40 Q 110 18 172 40 L 182 118 Q 172 168 166 210 Q 152 266 110 286 Q 68 266 54 210 Q 48 168 38 118 Z"></path>'
			+ '<path class="health_feature_line" d="M 110 52 L 110 270" stroke-dasharray="5 5"></path>'
			+ '<path class="health_feature_line" d="M 68 96 Q 90 120 110 112 Q 130 120 152 96"></path>'
			+ '<path class="health_feature_line" d="M 64 64 Q 80 80 88 110"></path>'
			+ '<path class="health_feature_line" d="M 156 64 Q 140 80 132 110"></path>';
	},
	parts: [
		healthDetailPart('upper_back', 'Upper back', 'upper_back', null, 110, 104, 64, 52, 'inside_chest'),
		healthDetailPart('lower_back', 'Lower back', 'lower_back', null, 110, 210, 52, 46, 'inside_belly'),
		healthDetailPart('shoulder_blade_left', 'Left shoulder blade', 'upper_back', null, 78, 92, 22, 30),
		healthDetailPart('shoulder_blade_right', 'Right shoulder blade', 'upper_back', null, 142, 92, 22, 30),
		healthDetailPart('spine', 'Spine', 'lower_back', null, 110, 160, 7, 86)
	]
};

function healthPelvisArt(view, profile) {
	var sex = (profile && profile.sex) || 'neutral';
	var s = '<path class="health_figure" d="M 42 34 Q 110 14 178 34 L 176 118 Q 168 186 110 212 Q 52 186 44 118 Z"></path>';
	if (view === 'back') {
		s += '<path class="health_feature_line" d="M 110 56 L 110 184"></path>';
		s += '<path class="health_feature_line" d="M 66 150 Q 110 178 154 150"></path>';
		s += '<path class="health_feature_line" d="M 110 176 L 110 196"></path>';
	} else {
		s += '<path class="health_feature_line" d="M 74 120 Q 110 136 146 120"></path>';
		// The inguinal lymph nodes follow the groin crease on each side.
		var groinStyle = 'fill:#f4d7c2;opacity:0.95';
		s += '<path class="health_anatomy_line" style="opacity:0.45" d="M 64 126 Q 76 136 88 144"></path>';
		s += '<path class="health_anatomy_line" style="opacity:0.45" d="M 156 126 Q 144 136 132 144"></path>';
		s += '<ellipse class="health_anatomy_line" data-part="inguinal_node_left" cx="72" cy="134" rx="4" ry="6" style="' + groinStyle + '"></ellipse>';
		s += '<ellipse class="health_anatomy_line" data-part="inguinal_node_left" cx="84" cy="142" rx="3.6" ry="5.5" style="' + groinStyle + '"></ellipse>';
		s += '<ellipse class="health_anatomy_line" data-part="inguinal_node_right" cx="148" cy="134" rx="4" ry="6" style="' + groinStyle + '"></ellipse>';
		s += '<ellipse class="health_anatomy_line" data-part="inguinal_node_right" cx="136" cy="142" rx="3.6" ry="5.5" style="' + groinStyle + '"></ellipse>';
		var cy = sex === 'female' ? 158 : (sex === 'male' ? 166 : 162);
		s += healthGenitalArt(sex, 110, cy, 1.9, '');
	}
	return s;
}

var healthDetailPelvis = {
	id: 'pelvis',
	label: 'Pelvis and hips',
	viewBox: '0 0 220 250',
	art: function(view, profile) { return healthPelvisArt(view, profile); },
	parts: [
		healthDetailPart('pelvis', 'Pelvis', 'pelvis', ['front'], 110, 78, 52, 40, 'inside_pelvis'),
		healthDetailPart('sacrum', 'Sacrum', 'pelvis', ['back'], 110, 82, 34, 38, 'inside_pelvis'),
		healthDetailPart('hip_left', 'Left hip', 'hip_left', null, 56, 116, 26, 32),
		healthDetailPart('hip_right', 'Right hip', 'hip_right', null, 164, 116, 26, 32),
		healthDetailPart('pubic_area', 'Pubic area', 'pelvis', ['front'], 110, 153, 32, 17),
		healthDetailPart('vulva', 'Vulva', 'pelvis', ['front'], 110, 183, 30, 27, '', ['female']),
		healthDetailPart('labia', 'Labia', 'pelvis', ['front'], 110, 184, 22, 23, '', ['female']),
		healthDetailPart('penis', 'Penis', 'pelvis', ['front'], 110, 162, 16, 25, '', ['male']),
		healthDetailPart('glans', 'Glans', 'pelvis', ['front'], 110, 184, 15, 12, '', ['male']),
		healthDetailPart('scrotum', 'Scrotum', 'pelvis', ['front'], 110, 185, 31, 20, '', ['male']),
		healthDetailPart('genitals', 'Genitals', 'pelvis', ['front'], 110, 179, 27, 27, '', ['neutral']),
		healthDetailPart('buttock_left', 'Left buttock', 'buttocks', ['back'], 82, 132, 32, 40),
		healthDetailPart('buttock_right', 'Right buttock', 'buttocks', ['back'], 138, 132, 32, 40),
		healthDetailPart('clitoris', 'Clitoris', 'pelvis', ['front'], 110, 161, 9, 8, '', ['female']),
		healthDetailPart('vaginal_opening', 'Vaginal opening', 'pelvis', ['front'], 110, 192, 8, 9, '', ['female']),
		healthDetailPart('testis_left', 'Left testicle', 'pelvis', ['front'], 93, 187, 11, 12, '', ['male']),
		healthDetailPart('testis_right', 'Right testicle', 'pelvis', ['front'], 127, 187, 11, 12, '', ['male']),
		healthDetailPart('perineum', 'Perineum', 'pelvis', ['front'], 110, 204, 16, 6),
		healthDetailPart('tailbone', 'Tailbone', 'pelvis', ['back'], 110, 180, 12, 14),
		healthDetailPart('inguinal_node_left', 'Left inguinal lymph nodes', 'pelvis', ['front'], 78, 138, 13, 13),
		healthDetailPart('inguinal_node_right', 'Right inguinal lymph nodes', 'pelvis', ['front'], 142, 138, 13, 13)
	]
};

function healthDetailArm(side) {
	var z = side < 0 ? '_left' : '_right';
	var word = side < 0 ? 'Left' : 'Right';
	return {
		id: 'arm' + z,
		label: word + ' arm',
		viewBox: '0 0 200 340',
		art: function(view) {
			var s = '<path class="health_figure" d="M 100 18 Q 132 28 134 68 L 128 160 Q 124 198 118 250 L 116 306 L 84 306 L 82 250 Q 76 198 72 160 L 66 68 Q 68 28 100 18 Z"></path>'
				+ '<path class="health_feature_line" d="M 84 92 Q 100 104 116 92"></path>'
				+ '<path class="health_feature_line" d="M 96 296 L 104 296"></path>';
			if (view === 'back') {
				s += '<path class="health_feature_line" d="M 86 100 Q 100 114 114 100"></path>';
				s += '<path class="health_feature_line" d="M 88 172 Q 100 164 112 172"></path>';
			} else {
				s += '<path class="health_feature_line" d="M 86 94 Q 100 82 114 94"></path>';
				s += '<path class="health_feature_line" d="M 88 172 Q 100 182 112 172"></path>';
			}
			return s;
		},
		parts: [
			healthDetailPart('shoulder', 'Shoulder', 'shoulder' + z, null, 100, 46, 38, 30),
			healthDetailPart('upper_arm', 'Upper arm', 'upper_arm' + z, null, 100, 110, 28, 56),
			healthDetailPart('forearm', 'Forearm', 'forearm' + z, null, 100, 240, 25, 54),
			healthDetailPart('elbow', 'Elbow', 'elbow' + z, null, 100, 178, 25, 22),
			healthDetailPart('wrist', 'Wrist', 'wrist' + z, null, 100, 300, 22, 16),
			healthDetailPart('deltoid', 'Deltoid', 'shoulder' + z, null, 100, 56, 30, 24),
			healthDetailPart('biceps', 'Biceps', 'upper_arm' + z, ['front'], 100, 110, 18, 34),
			healthDetailPart('triceps', 'Triceps', 'upper_arm' + z, ['back'], 100, 110, 18, 34),
			healthDetailPart('olecranon', 'Point of the elbow', 'elbow' + z, ['back'], 100, 184, 16, 14)
		]
	};
}

function healthDetailHand(side) {
	var z = side < 0 ? '_left' : '_right';
	var handZone = 'hand' + z;
	var fingerZone = 'finger' + z;
	var wristZone = 'wrist' + z;
	function part(id, label, zone, views, cx, cy, rx, ry) {
		return healthDetailPart(id, label, zone, views, cx, cy, rx, ry);
	}
	return {
		id: 'hand' + z,
		label: (side < 0 ? 'Left hand' : 'Right hand'),
		viewBox: '0 0 240 320',
		art: function(view) {
			var s = '';
			s += '<ellipse class="health_figure" cx="120" cy="284" rx="36" ry="20"></ellipse>';
			s += '<rect class="health_figure" x="62" y="112" width="116" height="146" rx="34"></rect>';
			s += healthLimb(76, 190, 44, 140, 28);
			s += healthLimb(88, 118, 80, 44, 24);
			s += healthLimb(112, 116, 112, 30, 25);
			s += healthLimb(136, 118, 146, 42, 24);
			s += healthLimb(158, 124, 176, 72, 21);
			if (view === 'back') {
				var knuckles = [[70, 182, 8], [84, 116, 9], [112, 114, 9], [140, 116, 9], [166, 126, 8],
					[62, 160, 7], [84, 86, 7], [112, 80, 7], [140, 86, 7], [166, 104, 7]];
				for (var k = 0; k < knuckles.length; k++) {
					s += '<circle class="health_figure" cx="' + knuckles[k][0] + '" cy="' + knuckles[k][1] + '" r="' + knuckles[k][2] + '"></circle>';
				}
				s += '<ellipse class="health_nail" cx="54" cy="138" rx="7" ry="9"></ellipse>';
				s += '<ellipse class="health_nail" cx="80" cy="48" rx="7" ry="9"></ellipse>';
				s += '<ellipse class="health_nail" cx="112" cy="34" rx="7" ry="10"></ellipse>';
				s += '<ellipse class="health_nail" cx="146" cy="46" rx="7" ry="9"></ellipse>';
				s += '<ellipse class="health_nail" cx="176" cy="76" rx="6" ry="8"></ellipse>';
				s += '<path class="health_feature_line" d="M 72 86 Q 80 92 88 86"></path>';
				s += '<path class="health_feature_line" d="M 104 70 Q 112 76 120 70"></path>';
				s += '<path class="health_feature_line" d="M 138 80 Q 146 86 154 80"></path>';
				s += '<path class="health_feature_line" d="M 164 104 Q 170 110 176 104"></path>';
			} else {
				s += '<path class="health_feature_line" d="M 74 188 Q 104 206 128 200"></path>';
				s += '<path class="health_feature_line" d="M 92 206 Q 100 226 88 244"></path>';
				s += '<path class="health_feature_line" d="M 104 214 Q 130 232 154 214"></path>';
				s += '<path class="health_feature_line" d="M 82 122 Q 86 110 90 120"></path>';
				s += '<path class="health_feature_line" d="M 110 120 Q 116 106 120 118"></path>';
				s += '<path class="health_feature_line" d="M 140 122 Q 146 108 150 120"></path>';
				s += '<path class="health_feature_line" d="M 164 128 Q 170 118 174 126"></path>';
			}
			return s;
		},
		parts: [
			part('palm', 'Palm', handZone, ['front'], 120, 190, 56, 72),
			part('back_of_hand', 'Back of hand', handZone, ['back'], 120, 190, 56, 72),
			part('thenar', 'Thumb pad', handZone, ['front'], 88, 208, 22, 30),
			part('hypothenar', 'Little-finger pad', handZone, ['front'], 154, 220, 18, 28),
			part('thumb', 'Thumb', fingerZone, null, 58, 160, 17, 27),
			part('index', 'Index finger', fingerZone, null, 84, 80, 14, 38),
			part('middle', 'Middle finger', fingerZone, null, 112, 73, 14, 44),
			part('ring', 'Ring finger', fingerZone, null, 140, 80, 14, 38),
			part('little', 'Little finger', fingerZone, null, 167, 98, 12, 30),
			part('wrist', 'Wrist', wristZone, null, 120, 284, 34, 20),
			part('knuckle_thumb', 'Thumb knuckle', fingerZone, ['back'], 70, 182, 9, 9),
			part('knuckle_index', 'Index knuckle', fingerZone, ['back'], 84, 116, 10, 9),
			part('knuckle_middle', 'Middle knuckle', fingerZone, ['back'], 112, 114, 10, 9),
			part('knuckle_ring', 'Ring knuckle', fingerZone, ['back'], 140, 116, 10, 9),
			part('knuckle_little', 'Little knuckle', fingerZone, ['back'], 166, 126, 9, 8),
			part('nail_thumb', 'Thumbnail', fingerZone, ['back'], 54, 138, 8, 10),
			part('nail_index', 'Index fingernail', fingerZone, ['back'], 80, 48, 8, 10),
			part('nail_middle', 'Middle fingernail', fingerZone, ['back'], 112, 34, 8, 11),
			part('nail_ring', 'Ring fingernail', fingerZone, ['back'], 146, 46, 8, 10),
			part('nail_little', 'Little fingernail', fingerZone, ['back'], 176, 76, 7, 9),
			part('fingertip_thumb', 'Thumb tip', fingerZone, ['front'], 52, 140, 10, 10),
			part('fingertip_index', 'Index fingertip', fingerZone, ['front'], 80, 46, 10, 10),
			part('fingertip_middle', 'Middle fingertip', fingerZone, ['front'], 112, 32, 10, 10),
			part('fingertip_ring', 'Ring fingertip', fingerZone, ['front'], 146, 44, 10, 10),
			part('fingertip_little', 'Little fingertip', fingerZone, ['front'], 176, 74, 8, 8),
			part('knuckle_mid_thumb', 'Thumb middle knuckle', fingerZone, ['back'], 62, 160, 8, 8),
			part('knuckle_mid_index', 'Index middle knuckle', fingerZone, ['back'], 84, 86, 9, 8),
			part('knuckle_mid_middle', 'Middle middle knuckle', fingerZone, ['back'], 112, 80, 9, 8),
			part('knuckle_mid_ring', 'Ring middle knuckle', fingerZone, ['back'], 140, 86, 9, 8),
			part('knuckle_mid_little', 'Little middle knuckle', fingerZone, ['back'], 166, 104, 8, 7)
		]
	};
}

function healthDetailLeg(side) {
	var z = side < 0 ? '_left' : '_right';
	return {
		id: 'leg' + z,
		label: (side < 0 ? 'Left leg' : 'Right leg'),
		viewBox: '0 0 200 380',
		art: function(view) {
			var s = '<path class="health_figure" d="M 58 18 Q 100 8 142 18 L 152 118 Q 148 178 138 218 L 130 330 Q 100 352 70 330 L 62 218 Q 52 178 48 118 Z"></path>'
				+ '<path class="health_feature_line" d="M 72 188 Q 100 204 128 188"></path>'
				+ '<path class="health_feature_line" d="M 100 220 Q 94 268 100 318"></path>';
			if (view === 'front') {
				s += '<ellipse class="health_feature_line" cx="100" cy="200" rx="16" ry="14"></ellipse>';
				s += '<path class="health_feature_line" d="M 100 230 L 100 320"></path>';
			} else {
				s += '<path class="health_feature_line" d="M 86 96 Q 100 84 114 96"></path>';
			}
			return s;
		},
		parts: [
			healthDetailPart('thigh', 'Thigh', 'thigh' + z, null, 100, 108, 40, 76),
			healthDetailPart('shin', 'Shin', 'shin' + z, null, 100, 292, 26, 58),
			healthDetailPart('knee', 'Knee', 'knee' + z, null, 100, 204, 32, 26),
			healthDetailPart('calf', 'Calf', 'shin' + z, null, 104, 272, 26, 38),
			healthDetailPart('quadriceps', 'Quadriceps', 'thigh' + z, ['front'], 100, 110, 24, 48),
			healthDetailPart('hamstring', 'Hamstring', 'thigh' + z, ['back'], 100, 110, 24, 48),
			healthDetailPart('kneecap', 'Kneecap', 'knee' + z, ['front'], 100, 200, 18, 16),
			healthDetailPart('shin_bone', 'Shin bone', 'shin' + z, ['front'], 100, 300, 6, 44)
		]
	};
}

function healthDetailFoot(side) {
	var z = side < 0 ? '_left' : '_right';
	return {
		id: 'foot' + z,
		label: (side < 0 ? 'Left foot' : 'Right foot'),
		viewBox: '0 0 240 270',
		art: function(view) {
			var s = '';
			s += '<ellipse class="health_figure" cx="120" cy="38" rx="28" ry="22"></ellipse>';
			s += '<path class="health_figure" d="M 84 56 Q 120 40 156 56 Q 184 120 186 196 Q 160 232 120 232 Q 80 232 54 196 Q 56 120 84 56 Z"></path>';
			s += '<ellipse class="health_figure" cx="80" cy="228" rx="18" ry="20"></ellipse>';
			s += '<ellipse class="health_figure" cx="108" cy="232" rx="13" ry="19"></ellipse>';
			s += '<ellipse class="health_figure" cx="134" cy="234" rx="12" ry="18"></ellipse>';
			s += '<ellipse class="health_figure" cx="158" cy="232" rx="11" ry="16"></ellipse>';
			s += '<ellipse class="health_figure" cx="180" cy="228" rx="10" ry="13"></ellipse>';
			if (view === 'back') {
				s += '<path class="health_feature_line" d="M 72 96 Q 120 122 168 96"></path>';
				s += '<path class="health_feature_line" d="M 68 176 Q 120 198 172 176"></path>';
				s += '<path class="health_feature_line" d="M 70 210 Q 120 222 170 210"></path>';
				s += '<path class="health_feature_line" d="M 120 40 L 120 92"></path>';
			} else {
				s += '<ellipse class="health_nail" cx="80" cy="238" rx="9" ry="8"></ellipse>';
				s += '<ellipse class="health_nail" cx="108" cy="242" rx="7" ry="7"></ellipse>';
				s += '<ellipse class="health_nail" cx="134" cy="244" rx="6" ry="6"></ellipse>';
				s += '<ellipse class="health_nail" cx="158" cy="242" rx="5" ry="6"></ellipse>';
				s += '<ellipse class="health_nail" cx="180" cy="238" rx="5" ry="5"></ellipse>';
				s += '<path class="health_feature_line" d="M 92 92 Q 120 108 148 92"></path>';
				s += '<path class="health_feature_line" d="M 96 110 Q 120 126 144 110"></path>';
				s += '<ellipse class="health_feature_line" cx="100" cy="44" rx="8" ry="11"></ellipse>';
				s += '<ellipse class="health_feature_line" cx="140" cy="44" rx="8" ry="11"></ellipse>';
			}
			return s;
		},
		parts: [
			healthDetailPart('top_of_foot', 'Top of foot', 'foot' + z, ['front'], 120, 140, 48, 66),
			healthDetailPart('sole', 'Sole', 'foot' + z, ['back'], 120, 140, 52, 72),
			healthDetailPart('heel', 'Heel', 'foot' + z, null, 120, 84, 42, 30),
			healthDetailPart('ball', 'Ball of foot', 'foot' + z, null, 120, 190, 54, 30),
			healthDetailPart('arch', 'Arch', 'foot' + z, null, 104, 142, 30, 38),
			healthDetailPart('ankle', 'Ankle', 'ankle' + z, null, 120, 38, 28, 22),
			healthDetailPart('instep', 'Instep', 'foot' + z, ['front'], 120, 110, 26, 40),
			healthDetailPart('malleolus_left', 'Left ankle bone', 'ankle' + z, ['front'], 100, 44, 10, 14),
			healthDetailPart('malleolus_right', 'Right ankle bone', 'ankle' + z, ['front'], 140, 44, 10, 14),
			healthDetailPart('achilles', 'Achilles tendon', 'foot' + z, ['back'], 120, 62, 14, 26),
			healthDetailPart('toe_big', 'Big toe', 'toe' + z, null, 80, 228, 18, 20),
			healthDetailPart('toe_index', 'Second toe', 'toe' + z, null, 108, 232, 13, 19),
			healthDetailPart('toe_middle', 'Middle toe', 'toe' + z, null, 134, 234, 12, 18),
			healthDetailPart('toe_fourth', 'Fourth toe', 'toe' + z, null, 158, 232, 11, 16),
			healthDetailPart('toe_little', 'Little toe', 'toe' + z, null, 180, 228, 10, 13),
			healthDetailPart('toenail_big', 'Big toenail', 'toe' + z, ['front'], 80, 238, 9, 8),
			healthDetailPart('toenail_second', 'Second toenail', 'toe' + z, ['front'], 108, 242, 7, 7),
			healthDetailPart('toenail_middle', 'Middle toenail', 'toe' + z, ['front'], 134, 244, 6, 6),
			healthDetailPart('toenail_fourth', 'Fourth toenail', 'toe' + z, ['front'], 158, 242, 5, 6),
			healthDetailPart('toenail_little', 'Little toenail', 'toe' + z, ['front'], 180, 238, 5, 5)
		]
	};
}

// ---- deeper close-ups ------------------------------------------------------
// The head's close-up can go one step further: an eye with the parts a person
// can name, the mouth with each tooth, an ear and a nose. They are reached from
// the picker or by double-clicking the part inside the head close-up, and
// Zoom out returns to the head.

function healthDetailEye(side) {
	var z = side < 0 ? '_left' : '_right';
	var word = side < 0 ? 'Left' : 'Right';
	var zone = 'eye' + z;
	function part(id, label, cx, cy, rx, ry) {
		return healthDetailPart(id, label, zone, null, cx, cy, rx, ry);
	}
	var lashes = '';
	for (var i = 0; i < 7; i++) {
		var lx = 58 + i * 18;
		lashes += '<path style="fill:none;stroke:#2a3a33;stroke-width:2;stroke-linecap:round" d="M ' + lx + ' 76 L ' + (lx - 3) + ' 64"></path>';
	}
	return {
		id: 'eye' + z,
		label: word + ' eye',
		parent: 'head',
		viewBox: '0 0 240 200',
		art: function(view, profile, gaze) {
			var gx = healthClamp(+((gaze && gaze.x) || 0), -1, 1);
			var gy = healthClamp(+((gaze && gaze.y) || 0), -1, 1);
			return '<path style="fill:none;stroke:#5a3d2b;stroke-width:8;stroke-linecap:round" d="M 54 40 Q 120 12 186 40"></path>'
				+ '<path class="health_figure" style="fill:#fff" d="M 34 108 Q 120 40 206 108 Q 120 172 34 108 Z"></path>'
				+ healthGazeDot('health_eye_iris', 'close', 120, 108, 37, gx, gy, 22, 5)
				+ healthGazeDot('health_eye_pupil', 'close', 120, 108, 15, gx, gy, 22, 5)
				+ healthGazeDot('health_eye_glint', 'close', 131, 97, 7, gx, gy, 22, 5)
				+ healthGazeDot('health_eye_glint health_eye_glint_small', 'close', 109, 120, 2.5, gx, gy, 22, 5)
				+ '<path style="fill:none;stroke:#2a3a33;stroke-width:4;stroke-linecap:round" d="M 34 108 Q 120 40 206 108"></path>'
				+ '<path style="fill:none;stroke:#2a3a33;stroke-width:2.4;stroke-linecap:round" d="M 46 116 Q 120 158 194 116"></path>'
				+ lashes
				+ '<path style="fill:#e08f9b" d="M 36 104 Q 26 112 40 120 Z"></path>';
		},
		parts: [
			part('eyebrow', 'Eyebrow', 120, 40, 70, 13),
			part('upper_eyelid', 'Upper eyelid', 120, 76, 66, 18),
			part('lower_eyelid', 'Lower eyelid', 120, 144, 62, 15),
			part('sclera', 'Sclera (white)', 120, 108, 66, 32),
			part('iris', 'Iris', 120, 108, 37, 37),
			part('pupil', 'Pupil', 120, 108, 15, 15),
			part('cornea', 'Cornea', 132, 97, 12, 12),
			part('eyelashes', 'Eyelashes', 120, 78, 66, 9),
			part('tear_duct', 'Tear duct', 42, 112, 10, 8),
			part('inner_corner', 'Inner corner', 40, 108, 8, 10),
			part('outer_corner', 'Outer corner', 200, 108, 8, 10)
		]
	};
}

function healthDetailMouth() {
	var xs = [58, 74, 90, 106, 122, 138, 154, 170, 186, 202];
	var kinds = [
		['molar', 'Molar'], ['premolar', 'Premolar'], ['canine', 'Canine'],
		['lateral', 'Lateral incisor'], ['central', 'Central incisor']
	];
	var parts = [
		healthDetailPart('upper_lip', 'Upper lip', 'face', null, 130, 44, 84, 18),
		healthDetailPart('lower_lip', 'Lower lip', 'face', null, 130, 194, 82, 20),
		healthDetailPart('palate', 'Palate', 'jaw', null, 130, 66, 70, 14),
		healthDetailPart('upper_gums', 'Upper gums', 'jaw', null, 130, 86, 78, 12),
		healthDetailPart('lower_gums', 'Lower gums', 'jaw', null, 130, 156, 78, 12),
		healthDetailPart('tongue', 'Tongue', 'jaw', null, 130, 174, 52, 22),
		healthDetailPart('throat', 'Throat', 'throat', null, 130, 58, 20, 14),
		healthDetailPart('uvula', 'Uvula', 'throat', null, 130, 78, 8, 12),
		healthDetailPart('adenoid', 'Adenoids', 'throat', null, 130, 58, 18, 11),
		healthDetailPart('tonsil_left', 'Left tonsil', 'throat', null, 104, 120, 11, 14),
		healthDetailPart('tonsil_right', 'Right tonsil', 'throat', null, 156, 120, 11, 14)
	];
	var teethArt = '';
	for (var i = 0; i < xs.length; i++) {
		var kind = kinds[i < 5 ? i : (xs.length - 1 - i)];
		var sideWord = i < 5 ? 'left' : 'right';
		var x = xs[i];
		parts.push(healthDetailPart('tooth_upper_' + sideWord + '_' + kind[0],
			'Upper ' + sideWord + ' ' + kind[1].toLowerCase(), 'jaw', null, x, 104, 7, 11));
		parts.push(healthDetailPart('tooth_lower_' + sideWord + '_' + kind[0],
			'Lower ' + sideWord + ' ' + kind[1].toLowerCase(), 'jaw', null, x, 138, 7, 11));
		teethArt += '<rect x="' + (x - 7) + '" y="93" width="14" height="22" rx="4" style="fill:#fff;stroke:#c9b8a8;stroke-width:1"></rect>'
			+ '<rect x="' + (x - 7) + '" y="127" width="14" height="22" rx="4" style="fill:#fff;stroke:#c9b8a8;stroke-width:1"></rect>';
	}
	return {
		id: 'mouth',
		label: 'Mouth and teeth',
		parent: 'head',
		viewBox: '0 0 260 220',
		art: function() {
			return '<ellipse cx="130" cy="120" rx="98" ry="78" style="fill:#7c2f3a"></ellipse>'
				+ '<path style="fill:#d9737f;stroke:#a94f5b;stroke-width:2" d="M 34 40 Q 130 4 226 40 Q 130 72 34 40 Z"></path>'
				+ '<path style="fill:#d9737f;stroke:#a94f5b;stroke-width:2" d="M 34 196 Q 130 236 226 196 Q 130 224 34 196 Z"></path>'
				+ '<ellipse cx="130" cy="70" rx="70" ry="16" style="fill:#b05a66"></ellipse>'
				+ '<path class="health_anatomy_line" data-part="adenoid" style="fill:#e79aa8;opacity:1" d="M 114 54 Q 130 46 146 54 Q 152 60 146 64 Q 130 58 114 64 Q 108 60 114 54 Z"></path>'
				+ '<rect x="48" y="80" width="164" height="15" rx="7" style="fill:#e58f9a"></rect>'
				+ '<rect x="48" y="149" width="164" height="15" rx="7" style="fill:#e58f9a"></rect>'
				+ '<ellipse cx="130" cy="174" rx="52" ry="22" style="fill:#e88f9c;stroke:#c46f7c;stroke-width:1.5"></ellipse>'
				+ teethArt
				+ '<ellipse class="health_anatomy_line" data-part="tonsil_left" cx="104" cy="120" rx="9" ry="13" style="fill:#e79aa8;opacity:1"></ellipse>'
				+ '<ellipse class="health_anatomy_line" data-part="tonsil_right" cx="156" cy="120" rx="9" ry="13" style="fill:#e79aa8;opacity:1"></ellipse>'
				+ '<circle cx="102" cy="116" r="1.3" style="fill:#b05a66"></circle>'
				+ '<circle cx="106" cy="124" r="1.2" style="fill:#b05a66"></circle>'
				+ '<circle cx="158" cy="116" r="1.3" style="fill:#b05a66"></circle>'
				+ '<circle cx="154" cy="124" r="1.2" style="fill:#b05a66"></circle>'
				+ '<path style="fill:#c46f7c" d="M 130 80 Q 124 92 130 100 Q 136 92 130 80 Z"></path>';
		},
		parts: parts
	};
}

function healthDetailEar(side) {
	var z = side < 0 ? '_left' : '_right';
	var word = side < 0 ? 'Left' : 'Right';
	var zone = 'ear' + z;
	function part(id, label, cx, cy, rx, ry) {
		return healthDetailPart(id, label, zone, null, cx, cy, rx, ry);
	}
	return {
		id: 'ear' + z,
		label: word + ' ear',
		parent: 'head',
		viewBox: '0 0 200 260',
		art: function() {
			return '<path class="health_figure" d="M 100 24 Q 44 30 42 110 Q 40 176 72 214 Q 88 236 112 230 Q 134 224 132 204 Q 130 188 116 176 Q 104 166 106 150 Q 108 132 122 124 Q 140 112 136 88 Q 132 60 108 54 Q 88 50 80 66 Q 74 82 84 90 Q 94 98 100 88"></path>'
				+ '<path style="fill:none;stroke:#2a3a33;stroke-width:1.6;stroke-linecap:round" d="M 88 44 Q 54 56 54 112 Q 54 164 82 198"></path>'
				+ '<ellipse class="health_figure" cx="98" cy="142" rx="22" ry="30"></ellipse>'
				+ '<ellipse class="health_figure" cx="66" cy="138" rx="11" ry="15"></ellipse>'
				+ '<ellipse style="fill:#3a2a26" cx="88" cy="150" rx="6" ry="8"></ellipse>'
				+ '<ellipse class="health_figure" cx="100" cy="218" rx="26" ry="18"></ellipse>'
				// The cut-away inner ear sits medial to the canal: eardrum, middle
				// ear cavity with ossicles, eustachian tube, cochlea and canals.
				+ '<path class="health_anatomy_line" d="M 94 150 L 110 150"></path>'
				+ '<path class="health_anatomy_cavity" d="M 114 136 Q 121 150 114 164 Q 108 150 114 136 Z"></path>'
				+ '<ellipse class="health_anatomy_cavity" cx="139" cy="152" rx="17" ry="14"></ellipse>'
				+ '<path class="health_anatomy_line" style="stroke-width:2.2" d="M 126 146 L 133 142 M 133 142 L 138 148 M 138 148 L 146 152 M 133 142 L 134 155"></path>'
				+ '<circle class="health_feature" cx="126" cy="146" r="1.8"></circle>'
				+ '<circle class="health_feature" cx="133" cy="142" r="1.8"></circle>'
				+ '<circle class="health_feature" cx="138" cy="148" r="1.8"></circle>'
				+ '<circle class="health_feature" cx="146" cy="152" r="1.8"></circle>'
				+ '<path class="health_anatomy_cavity" d="M 128 165 Q 132 194 148 228 L 160 224 Q 145 191 142 163 Z"></path>'
				+ '<path class="health_anatomy_line" style="stroke-width:2.4" d="M 156 152 L 159 150"></path>'
				+ '<circle class="health_anatomy_soft" cx="168" cy="100" r="25"></circle>'
				+ '<path class="health_anatomy_line" style="stroke-width:2.4" d="M 160 118 C 148 108 148 88 160 82 C 172 76 182 88 178 102"></path>'
				+ '<path class="health_anatomy_line" style="stroke-width:2.4" d="M 162 118 C 160 102 166 86 178 86 C 190 86 192 102 182 112"></path>'
				+ '<path class="health_anatomy_line" style="stroke-width:2.4" d="M 164 118 C 172 110 184 110 186 120 C 188 128 178 132 170 126"></path>'
				+ '<path class="health_anatomy_line" style="stroke-width:2.4" d="M 169 132 L 168 120"></path>'
				+ '<circle class="health_anatomy_cavity" cx="172" cy="148" r="16"></circle>'
				+ '<path class="health_anatomy_line" style="stroke-width:2" d="M 173 148 C 178 144 182 150 178 155 C 172 161 162 158 161 149 C 160 138 170 131 180 136 C 190 142 190 156 181 162"></path>';
		},
		parts: [
			part('helix', 'Helix (outer rim)', 76, 110, 40, 82),
			part('antihelix', 'Antihelix', 92, 110, 26, 60),
			part('concha', 'Concha (bowl)', 98, 142, 24, 32),
			part('lobe', 'Ear lobe', 100, 218, 28, 20),
			part('tragus', 'Tragus', 66, 138, 13, 17),
			part('ear_canal', 'Ear canal', 88, 150, 8, 10),
			part('eardrum', 'Eardrum (tympanic membrane)', 113, 150, 9, 17),
			part('middle_ear', 'Middle ear', 139, 152, 20, 16),
			part('ossicles', 'Ossicles', 135, 149, 12, 9),
			part('eustachian_tube', 'Eustachian tube', 145, 198, 18, 35),
			part('cochlea', 'Cochlea', 172, 148, 18, 19),
			part('semicircular_canals', 'Semicircular canals', 168, 101, 25, 25)
		]
	};
}

function healthDetailNose() {
	var zone = 'face';
	function part(id, label, cx, cy, rx, ry) {
		return healthDetailPart(id, label, zone, null, cx, cy, rx, ry);
	}
	return {
		id: 'nose',
		label: 'Nose',
		parent: 'head',
		viewBox: '0 0 200 240',
		art: function() {
			return '<path class="health_figure" d="M 100 40 Q 88 90 80 140 Q 68 166 86 178 Q 100 186 114 178 Q 132 166 120 140 Q 112 90 100 40 Z"></path>'
				+ '<ellipse style="fill:#3a2a26" cx="84" cy="166" rx="8" ry="5"></ellipse>'
				+ '<ellipse style="fill:#3a2a26" cx="116" cy="166" rx="8" ry="5"></ellipse>'
				+ '<path style="fill:none;stroke:#2a3a33;stroke-width:1.4;opacity:0.7" d="M 100 100 L 100 156"></path>'
				// The paranasal sinuses in translucent cut-away around the nose:
				// maxillary in the cheeks, frontal above, ethmoid either side of
				// the bridge and the sphenoid deeper behind them.
				+ '<path class="health_anatomy_cavity" d="M 50 106 Q 31 110 32 131 Q 35 151 53 150 Q 71 146 71 127 Q 69 110 50 106 Z"></path>'
				+ '<path class="health_anatomy_cavity" d="M 150 106 Q 169 110 168 131 Q 165 151 147 150 Q 129 146 129 127 Q 131 110 150 106 Z"></path>'
				+ '<path class="health_anatomy_cavity" d="M 76 56 Q 72 34 92 32 Q 100 38 100 50 Q 100 38 108 32 Q 128 34 124 56 Q 114 68 100 62 Q 86 68 76 56 Z"></path>'
				+ '<path class="health_anatomy_line" style="stroke-width:1.3" d="M 100 38 L 100 60"></path>'
				+ '<path class="health_anatomy_cavity" d="M 88 82 Q 88 69 100 69 Q 112 69 112 82 Q 112 95 100 95 Q 88 95 88 82 Z"></path>'
				+ '<path class="health_anatomy_cavity" d="M 79 86 Q 88 88 88 104 Q 88 121 80 128 Q 69 121 69 106 Q 69 90 79 86 Z"></path>'
				+ '<path class="health_anatomy_cavity" d="M 121 86 Q 112 88 112 104 Q 112 121 120 128 Q 131 121 131 106 Q 131 90 121 86 Z"></path>'
				+ '<path class="health_anatomy_line" style="stroke-width:1.1" d="M 71 101 Q 79 99 86 102 M 71 111 Q 79 113 86 110 M 114 102 Q 121 99 129 101 M 114 110 Q 121 113 129 111"></path>';
		},
		parts: [
			part('bridge', 'Bridge', 100, 86, 18, 54),
			part('tip', 'Tip', 100, 160, 28, 24),
			part('side_left', 'Left side of nose', 68, 156, 12, 16),
			part('side_right', 'Right side of nose', 132, 156, 12, 16),
			part('nostril_left', 'Left nostril', 84, 170, 12, 8),
			part('nostril_right', 'Right nostril', 116, 170, 12, 8),
			part('septum', 'Septum', 100, 170, 6, 10),
			part('frontal_sinus', 'Frontal sinus', 100, 48, 26, 16),
			part('sphenoid_sinus', 'Sphenoid sinus', 100, 82, 14, 13),
			part('ethmoid_left', 'Left ethmoid sinus', 79, 107, 11, 22),
			part('ethmoid_right', 'Right ethmoid sinus', 121, 107, 11, 22),
			part('maxillary_sinus_left', 'Left maxillary sinus', 51, 126, 22, 23),
			part('maxillary_sinus_right', 'Right maxillary sinus', 149, 126, 22, 23)
		]
	};
}

// ---- inside the body -------------------------------------------------------
// The organs a person can name, in four cut-away views. They are not points on
// the outline, so they are reached from the picker or by opening the part they
// sit in (the scalp, the chest, the belly, the pelvis).

function healthDetailBrain() {
	return {
		id: 'brain',
		label: 'Brain',
		parent: 'head',
		viewBox: '0 0 280 280',
		art: function() {
			return '<path class="health_figure" d="M 206 26 C 244 44 254 88 244 122 L 236 138 L 244 150 C 248 164 240 176 226 178 L 214 180 L 208 204 L 96 204 C 62 180 48 128 62 88 C 82 40 158 10 206 26 Z"></path>'
				+ '<path style="fill:#f4ead2;stroke:#b9a98a;stroke-width:2" d="M 206 40 C 236 56 244 92 234 120 L 224 136 L 210 142 L 96 142 C 72 122 66 88 78 68 C 96 38 158 26 206 40 Z"></path>'
				+ '<circle cx="218" cy="108" r="5" style="fill:#2a3a33"></circle>'
				+ '<path style="fill:none;stroke:#2a3a33;stroke-width:2;stroke-linecap:round" d="M 242 136 L 250 146 L 238 150"></path>'
				+ '<path style="fill:none;stroke:#2a3a33;stroke-width:2;stroke-linecap:round" d="M 218 164 Q 228 168 236 162"></path>'
				+ '<path style="fill:#e8a3ad;stroke:#a94f5b;stroke-width:2" d="M 200 48 C 226 64 230 96 218 118 C 206 138 176 144 148 144 C 118 144 96 136 90 118 C 82 96 92 72 114 58 C 140 42 176 38 200 48 Z"></path>'
				+ '<path style="fill:#d98f9b;stroke:#a94f5b;stroke-width:2" d="M 94 124 C 112 120 126 130 128 146 C 130 164 116 176 98 174 C 80 172 72 158 76 144 C 78 132 84 126 94 124 Z"></path>'
				+ '<path style="fill:#d98f9b;stroke:#a94f5b;stroke-width:2" d="M 150 144 C 156 166 154 188 148 208 L 132 208 C 138 186 140 166 136 144 Z"></path>'
				+ '<path style="fill:none;stroke:#a94f5b;stroke-width:1.4;opacity:0.8" d="M 120 66 Q 140 78 132 96"></path>'
				+ '<path style="fill:none;stroke:#a94f5b;stroke-width:1.4;opacity:0.8" d="M 150 54 Q 168 68 160 88"></path>'
				+ '<path style="fill:none;stroke:#a94f5b;stroke-width:1.4;opacity:0.8" d="M 180 60 Q 196 76 188 96"></path>'
				+ '<path style="fill:none;stroke:#a94f5b;stroke-width:1.4;opacity:0.8" d="M 110 96 Q 130 108 122 126"></path>'
				+ '<path style="fill:none;stroke:#a94f5b;stroke-width:1.4;opacity:0.8" d="M 156 100 Q 174 112 166 130"></path>'
				+ '<path style="fill:none;stroke:#a94f5b;stroke-width:1.4;opacity:0.8" d="M 196 96 Q 210 112 202 128"></path>'
				+ '<path style="fill:none;stroke:#2a3a33;stroke-width:1.6;opacity:0.5" d="M 160 50 Q 156 80 166 104"></path>'
				+ '<path style="fill:none;stroke:#2a3a33;stroke-width:1.6;opacity:0.5" d="M 110 110 Q 150 124 196 116"></path>'
				+ '<path style="fill:none;stroke:#2a3a33;stroke-width:1.6;opacity:0.5" d="M 112 66 Q 104 90 110 116"></path>'
				// The endocrine seats inside the brain: the hypothalamus below the
				// thalamus, above the pituitary, and the small pineal body behind it.
				+ '<ellipse style="fill:#f2b36b;stroke:#b06d2e;stroke-width:1.6" data-part="hypothalamus" cx="146" cy="130" rx="11" ry="7"></ellipse>'
				+ '<ellipse style="fill:#f0d98a;stroke:#b89a45;stroke-width:1.6" data-part="pineal" cx="122" cy="114" rx="7" ry="9"></ellipse>'
				+ '<circle style="fill:#e9a7b4;stroke:#a94f5b;stroke-width:1.4" data-part="pituitary" cx="150" cy="146" r="5"></circle>'
				+ '<path style="fill:none;stroke:#2a3a33;stroke-width:4;stroke-linecap:round" d="M 140 208 L 140 240"></path>';
		},
		parts: [
			healthDetailPart('skull', 'Skull', 'head', null, 160, 100, 84, 80),
			healthDetailPart('cerebrum', 'Cerebrum', 'head', null, 160, 96, 70, 54),
			healthDetailPart('frontal_lobe', 'Frontal lobe', 'head', null, 196, 76, 32, 26),
			healthDetailPart('parietal_lobe', 'Parietal lobe', 'head', null, 146, 66, 32, 24),
			healthDetailPart('temporal_lobe', 'Temporal lobe', 'head', null, 176, 124, 32, 18),
			healthDetailPart('occipital_lobe', 'Occipital lobe', 'head', null, 108, 96, 26, 30),
			healthDetailPart('cerebellum', 'Cerebellum', 'head', null, 100, 150, 28, 24),
			healthDetailPart('brainstem', 'Brainstem', 'head', null, 142, 180, 12, 30),
			healthDetailPart('pituitary', 'Pituitary gland', 'head', null, 150, 146, 7, 7),
			healthDetailPart('hypothalamus', 'Hypothalamus', 'head', null, 146, 130, 11, 8),
			healthDetailPart('pineal', 'Pineal gland', 'head', null, 122, 114, 8, 9),
			healthDetailPart('spinal_cord', 'Spinal cord', 'neck', null, 140, 224, 8, 20)
		]
	};
}

function healthDetailInsideChest() {
	return {
		id: 'inside_chest',
		label: 'Heart and lungs',
		parent: 'torso_front',
		viewBox: '0 0 300 300',
		art: function() {
			return '<path class="health_figure" d="M 150 16 C 220 16 264 60 264 132 C 264 204 232 262 150 284 C 68 262 36 204 36 132 C 36 60 80 16 150 16 Z"></path>'
				+ '<path style="fill:none;stroke:#c9b8a0;stroke-width:5;stroke-linecap:round" d="M 66 78 Q 80 150 74 220"></path>'
				+ '<path style="fill:none;stroke:#c9b8a0;stroke-width:5;stroke-linecap:round" d="M 234 78 Q 220 150 226 220"></path>'
				+ '<path style="fill:none;stroke:#d8c8b0;stroke-width:3" d="M 58 100 Q 100 116 140 108"></path>'
				+ '<path style="fill:none;stroke:#d8c8b0;stroke-width:3" d="M 242 100 Q 200 116 160 108"></path>'
				+ '<path style="fill:none;stroke:#d8c8b0;stroke-width:3" d="M 52 138 Q 96 154 140 146"></path>'
				+ '<path style="fill:none;stroke:#d8c8b0;stroke-width:3" d="M 248 138 Q 204 154 160 146"></path>'
				+ '<path style="fill:none;stroke:#d8c8b0;stroke-width:3" d="M 56 176 Q 98 192 140 184"></path>'
				+ '<path style="fill:none;stroke:#d8c8b0;stroke-width:3" d="M 244 176 Q 202 192 160 184"></path>'
				+ '<path style="fill:#e9a7b4;stroke:#a94f5b;stroke-width:2" d="M 86 78 C 62 88 56 132 66 184 C 72 212 94 220 106 212 C 118 204 120 176 118 138 C 116 100 106 82 86 78 Z"></path>'
				+ '<path style="fill:#e9a7b4;stroke:#a94f5b;stroke-width:2" d="M 214 78 C 238 88 244 132 234 184 C 228 212 206 220 194 212 C 182 204 180 176 182 138 C 184 100 194 82 214 78 Z"></path>'
				// The pericardium sac sits behind the heart and great vessels.
				+ '<path style="fill:#e6f0f5;fill-opacity:0.75;stroke:#7f9fae;stroke-width:2" d="M 146 142 C 112 142 102 158 106 180 C 110 202 130 216 148 220 C 168 218 190 204 194 182 C 198 158 182 142 150 142 Z"></path>'
				// Vena cava, pulmonary arteries and the pulmonary veins.
				+ '<path style="fill:none;stroke:#6f93a8;stroke-width:9;stroke-linecap:round" d="M 180 108 Q 178 130 172 152"></path>'
				+ '<path style="fill:none;stroke:#6f93a8;stroke-width:10;stroke-linecap:round" d="M 170 194 Q 172 212 166 232"></path>'
				+ '<path style="fill:none;stroke:#7d9fbf;stroke-width:7;stroke-linecap:round" d="M 150 158 Q 148 136 148 122"></path>'
				+ '<path style="fill:none;stroke:#7d9fbf;stroke-width:5;stroke-linecap:round" d="M 148 122 Q 130 126 112 140"></path>'
				+ '<path style="fill:none;stroke:#7d9fbf;stroke-width:5;stroke-linecap:round" d="M 148 122 Q 166 124 188 138"></path>'
				+ '<path style="fill:none;stroke:#d9737f;stroke-width:5;stroke-linecap:round" d="M 108 146 Q 122 150 134 158"></path>'
				+ '<path style="fill:none;stroke:#d9737f;stroke-width:5;stroke-linecap:round" d="M 110 164 Q 122 164 132 168"></path>'
				+ '<path style="fill:none;stroke:#d9737f;stroke-width:5;stroke-linecap:round" d="M 192 146 Q 178 150 166 158"></path>'
				+ '<path style="fill:none;stroke:#d9737f;stroke-width:5;stroke-linecap:round" d="M 190 164 Q 178 164 168 168"></path>'
				+ '<path style="fill:none;stroke:#e6c9b5;stroke-width:14;stroke-linecap:round" d="M 150 36 L 150 100"></path>'
				+ '<path style="fill:none;stroke:#e6c9b5;stroke-width:9;stroke-linecap:round" d="M 150 100 L 108 128"></path>'
				+ '<path style="fill:none;stroke:#e6c9b5;stroke-width:9;stroke-linecap:round" d="M 150 100 L 192 128"></path>'
				+ '<path style="fill:none;stroke:#d8b79a;stroke-width:7;stroke-linecap:round" d="M 166 44 L 166 120"></path>'
				+ '<path class="health_anatomy" data-part="thymus" style="fill:#f0d2b8;stroke:#b07a5a;stroke-width:2" d="M 148 56 C 136 52 124 62 124 78 C 124 92 134 100 146 94 C 152 88 152 72 148 56 Z"></path>'
				+ '<path class="health_anatomy" data-part="thymus" style="fill:#f0d2b8;stroke:#b07a5a;stroke-width:2" d="M 152 56 C 164 52 176 62 176 78 C 176 92 166 100 154 94 C 148 88 148 72 152 56 Z"></path>'
				+ '<path style="fill:none;stroke:#c94f5a;stroke-width:8;stroke-linecap:round" d="M 128 196 Q 112 160 128 132 Q 144 112 172 120"></path>'
				+ '<path style="fill:#c94f5a;stroke:#8f2f39;stroke-width:2" d="M 146 164 C 140 150 120 150 116 166 C 112 184 136 200 148 208 C 160 200 184 184 180 166 C 176 150 156 150 150 164 Z"></path>'
				// The coronary arteries trace over the heart surface.
				+ '<path style="fill:none;stroke:#8f2f39;stroke-width:3.2;stroke-linecap:round" d="M 141 160 Q 127 168 125 182 Q 126 194 144 204"></path>'
				+ '<path style="fill:none;stroke:#8f2f39;stroke-width:2.4;stroke-linecap:round" d="M 126 176 Q 119 178 120 184"></path>'
				+ '<path style="fill:none;stroke:#8f2f39;stroke-width:3.2;stroke-linecap:round" d="M 154 160 Q 172 166 175 180 Q 173 194 156 203"></path>'
				+ '<path style="fill:none;stroke:#8f2f39;stroke-width:2.4;stroke-linecap:round" d="M 172 172 Q 178 174 177 179"></path>'
				// The four heart valves: pale cusps with a dark leaflet line.
				+ '<ellipse cx="143" cy="166" rx="6" ry="4.5" style="fill:#f7e3cc;stroke:#8f2f39;stroke-width:1.4"></ellipse>'
				+ '<path style="fill:none;stroke:#8f2f39;stroke-width:1.1;stroke-linecap:round" d="M 138 166 Q 143 162 148 166"></path>'
				+ '<ellipse cx="159" cy="162" rx="6" ry="4.5" style="fill:#f7e3cc;stroke:#8f2f39;stroke-width:1.4"></ellipse>'
				+ '<path style="fill:none;stroke:#8f2f39;stroke-width:1.1;stroke-linecap:round" d="M 154 162 Q 159 158 164 162"></path>'
				+ '<ellipse cx="136" cy="179" rx="7" ry="5.5" style="fill:#f7e3cc;stroke:#8f2f39;stroke-width:1.4"></ellipse>'
				+ '<path style="fill:none;stroke:#8f2f39;stroke-width:1.1;stroke-linecap:round" d="M 130 179 Q 136 174 142 179"></path>'
				+ '<ellipse cx="163" cy="178" rx="7.5" ry="5.5" style="fill:#f7e3cc;stroke:#8f2f39;stroke-width:1.4"></ellipse>'
				+ '<path style="fill:none;stroke:#8f2f39;stroke-width:1.1;stroke-linecap:round" d="M 156 178 Q 163 173 170 178"></path>'
				+ '<path style="fill:#e0a98c;stroke:#a94f5b;stroke-width:2" d="M 62 226 Q 150 200 238 226 Q 150 250 62 226 Z"></path>';
		},
		parts: [
			healthDetailPart('chest_cavity', 'Chest cavity', 'chest', null, 150, 150, 108, 120),
			healthDetailPart('left_lung', 'Left lung', 'chest', null, 92, 146, 34, 68),
			healthDetailPart('right_lung', 'Right lung', 'chest', null, 208, 146, 34, 68),
			healthDetailPart('diaphragm', 'Diaphragm', 'chest', null, 150, 230, 78, 16),
			healthDetailPart('rib_left', 'Left ribs', 'chest', null, 66, 150, 14, 72),
			healthDetailPart('rib_right', 'Right ribs', 'chest', null, 234, 150, 14, 72),
			healthDetailPart('trachea', 'Trachea (windpipe)', 'chest', null, 150, 70, 12, 40),
			healthDetailPart('bronchi', 'Bronchi', 'chest', null, 150, 112, 28, 12),
			healthDetailPart('pericardium', 'Pericardium', 'chest', null, 148, 180, 42, 42),
			healthDetailPart('heart', 'Heart', 'chest', null, 148, 178, 34, 34),
			healthDetailPart('superior_vena_cava', 'Superior vena cava', 'chest', null, 176, 132, 9, 22),
			healthDetailPart('inferior_vena_cava', 'Inferior vena cava', 'chest', null, 170, 209, 9, 14),
			healthDetailPart('pulmonary_artery', 'Pulmonary artery', 'chest', null, 146, 136, 10, 18),
			healthDetailPart('pulmonary_veins', 'Pulmonary veins', 'chest', null, 150, 160, 40, 9),
			healthDetailPart('aorta', 'Aorta', 'chest', null, 126, 160, 12, 34),
			healthDetailPart('left_coronary', 'Left coronary artery (LAD)', 'chest', null, 127, 184, 7, 21),
			healthDetailPart('right_coronary', 'Right coronary artery', 'chest', null, 172, 184, 7, 20),
			healthDetailPart('aortic_valve', 'Aortic valve', 'chest', null, 143, 166, 7, 5),
			healthDetailPart('pulmonary_valve', 'Pulmonary valve', 'chest', null, 159, 162, 7, 5),
			healthDetailPart('mitral_valve', 'Mitral valve', 'chest', null, 136, 179, 8, 7),
			healthDetailPart('tricuspid_valve', 'Tricuspid valve', 'chest', null, 163, 178, 8, 7),
			healthDetailPart('esophagus', 'Esophagus', 'chest', null, 166, 86, 8, 38),
			healthDetailPart('thymus', 'Thymus', 'chest', null, 150, 78, 30, 24)
		]
	};
}

function healthDetailInsideBelly() {
	return {
		id: 'inside_belly',
		label: 'Stomach and gut',
		parent: 'torso_front',
		viewBox: '0 0 320 340',
		art: function() {
			return '<path class="health_figure" d="M 160 14 C 240 14 288 60 288 150 C 288 242 246 312 160 332 C 74 312 32 242 32 150 C 32 60 80 14 160 14 Z"></path>'
				+ '<path style="fill:none;stroke:#c98a6a;stroke-width:18;stroke-linecap:round;stroke-linejoin:round" d="M 96 92 L 224 92 Q 248 110 240 160 L 240 220 Q 232 258 184 268 L 136 268 Q 88 258 80 220 L 80 160 Q 72 110 96 92 Z"></path>'
				+ '<path style="fill:none;stroke:#e8a3ad;stroke-width:12;stroke-linecap:round" d="M 120 130 Q 160 110 196 132 Q 220 150 196 170 Q 160 190 124 170 Q 100 150 120 130"></path>'
				+ '<path style="fill:none;stroke:#e8a3ad;stroke-width:12;stroke-linecap:round" d="M 124 196 Q 160 176 196 198 Q 220 216 196 236 Q 160 256 124 236 Q 100 216 124 196"></path>'
				+ '<path style="fill:#8a4b3a;stroke:#5d3026;stroke-width:2" d="M 96 70 C 140 60 176 72 184 100 C 190 122 172 140 140 142 C 110 144 84 132 78 108 C 74 90 82 74 96 70 Z"></path>'
				+ '<ellipse style="fill:#7aa86a;stroke:#4f7a44;stroke-width:1.5" cx="122" cy="146" rx="9" ry="13"></ellipse>'
				+ '<path style="fill:#e79aa8;stroke:#a94f5b;stroke-width:2" d="M 210 80 C 236 84 246 110 238 136 C 230 160 206 170 190 160 C 176 150 180 132 190 118 C 198 106 200 92 210 80 Z"></path>'
				+ '<ellipse class="health_anatomy" data-part="spleen" style="fill:#9b7bb5;stroke:#6c4f8a;stroke-width:2" cx="248" cy="108" rx="15" ry="24"></ellipse>'
				+ '<path style="fill:#e6c97a;stroke:#b89a45;stroke-width:1.5" d="M 170 128 Q 206 138 240 130 Q 244 142 238 148 Q 204 156 170 146 Z"></path>'
				+ '<path style="fill:#b56b6b;stroke:#7d4141;stroke-width:2" d="M 92 170 C 78 178 76 204 88 218 C 96 226 110 222 112 208 C 114 194 108 174 92 170 Z"></path>'
				+ '<path style="fill:#b56b6b;stroke:#7d4141;stroke-width:2" d="M 228 170 C 242 178 244 204 232 218 C 224 226 210 222 208 208 C 206 194 212 174 228 170 Z"></path>'
				// The adrenal glands cap the tops of the kidneys.
				+ '<path style="fill:#e6c97a;stroke:#b89a45;stroke-width:1.8" data-part="adrenal_left" d="M 82 165 Q 92 152 103 160 Q 99 168 90 172 Z"></path>'
				+ '<path style="fill:#e6c97a;stroke:#b89a45;stroke-width:1.8" data-part="adrenal_right" d="M 238 165 Q 228 152 217 160 Q 221 168 230 172 Z"></path>'
				+ '<path style="fill:none;stroke:#c98a6a;stroke-width:8;stroke-linecap:round" d="M 104 250 L 112 278"></path>';
		},
		parts: [
			healthDetailPart('abdominal_cavity', 'Abdominal cavity', 'abdomen', null, 160, 170, 122, 148),
			healthDetailPart('large_intestine', 'Large intestine', 'abdomen', null, 160, 178, 86, 96),
			healthDetailPart('small_intestine', 'Small intestine', 'abdomen', null, 160, 186, 46, 58),
			healthDetailPart('stomach', 'Stomach', 'stomach', null, 216, 116, 28, 32),
			healthDetailPart('liver', 'Liver', 'abdomen', null, 126, 102, 52, 36),
			healthDetailPart('spleen', 'Spleen', 'abdomen', null, 248, 108, 16, 26),
			healthDetailPart('pancreas', 'Pancreas', 'abdomen', null, 204, 138, 36, 12),
			healthDetailPart('kidney_left', 'Left kidney', 'lower_back', null, 92, 194, 18, 28),
			healthDetailPart('kidney_right', 'Right kidney', 'lower_back', null, 228, 194, 18, 28),
			healthDetailPart('adrenal_left', 'Left adrenal gland', 'lower_back', null, 92, 162, 13, 10),
			healthDetailPart('adrenal_right', 'Right adrenal gland', 'lower_back', null, 228, 162, 13, 10),
			healthDetailPart('gallbladder', 'Gallbladder', 'abdomen', null, 122, 148, 10, 14),
			healthDetailPart('appendix', 'Appendix', 'abdomen', null, 108, 264, 6, 16)
		]
	};
}

function healthPelvisInteriorArt(profile) {
	var sex = (profile && profile.sex) || 'neutral';
	var female = (sex === 'female' || sex === 'neutral');
	var male = (sex === 'male' || sex === 'neutral');
	var s = '<path style="fill:#f4ead2;stroke:#b9a98a;stroke-width:2" d="M 40 40 Q 130 18 220 40 L 214 120 Q 200 190 130 212 Q 60 190 46 120 Z"></path>';
	s += '<path style="fill:#e6d6b8;stroke:#b9a98a;stroke-width:1.5" d="M 108 44 Q 130 36 152 44 L 150 78 Q 130 86 110 78 Z"></path>';
	s += '<path style="fill:none;stroke:#b57a5a;stroke-width:16;stroke-linecap:round" d="M 130 64 L 130 118"></path>';
	s += '<path style="fill:none;stroke:#e0b46a;stroke-width:6;stroke-linecap:round" d="M 92 62 Q 98 100 108 126"></path>';
	s += '<path style="fill:none;stroke:#e0b46a;stroke-width:6;stroke-linecap:round" d="M 168 62 Q 162 100 152 126"></path>';
	if (male) {
		// The vas deferens and testes sit low, behind the bladder.
		s += '<path style="fill:none;stroke:#c98a5a;stroke-width:4;stroke-linecap:round" d="M 108 132 Q 84 148 84 186"></path>';
		s += '<path style="fill:none;stroke:#c98a5a;stroke-width:4;stroke-linecap:round" d="M 152 132 Q 176 148 176 186"></path>';
		s += '<ellipse style="fill:#e9c39a;stroke:#a97a4a;stroke-width:2" cx="84" cy="196" rx="15" ry="12"></ellipse>';
		s += '<ellipse style="fill:#e9c39a;stroke:#a97a4a;stroke-width:2" cx="176" cy="196" rx="15" ry="12"></ellipse>';
		s += '<ellipse style="fill:#e9c39a;stroke:#a97a4a;stroke-width:2" cx="108" cy="132" rx="10" ry="7"></ellipse>';
		s += '<ellipse style="fill:#e9c39a;stroke:#a97a4a;stroke-width:2" cx="152" cy="132" rx="10" ry="7"></ellipse>';
	}
	if (female) {
		// The vagina runs behind the bladder; the uterus, tubes and ovaries sit
		// above it.
		s += '<path style="fill:none;stroke:#b56a7a;stroke-width:13;stroke-linecap:round" d="M 130 136 L 130 186"></path>';
		s += '<path style="fill:none;stroke:#eaa7b6;stroke-width:9;stroke-linecap:round" d="M 130 136 L 130 186"></path>';
		s += '<ellipse style="fill:#f0d98a;stroke:#b89a45;stroke-width:2" cx="78" cy="96" rx="14" ry="10"></ellipse>';
		s += '<ellipse style="fill:#f0d98a;stroke:#b89a45;stroke-width:2" cx="182" cy="96" rx="14" ry="10"></ellipse>';
		s += '<path style="fill:none;stroke:#c97a8a;stroke-width:5;stroke-linecap:round" d="M 112 94 Q 96 78 82 90"></path>';
		s += '<path style="fill:none;stroke:#c97a8a;stroke-width:5;stroke-linecap:round" d="M 148 94 Q 164 78 178 90"></path>';
		s += '<path style="fill:#eaa7b6;stroke:#b56a7a;stroke-width:2.5" d="M 108 96 Q 130 82 152 96 Q 148 114 139 122 L 139 130 L 121 130 L 121 122 Q 112 114 108 96 Z"></path>';
		s += '<ellipse style="fill:#e39aa9;stroke:#b56a7a;stroke-width:2" cx="130" cy="130" rx="9" ry="6"></ellipse>';
	}
	// The bladder sits in front of the reproductive tract.
	s += '<ellipse style="fill:#f0d98a;stroke:#b89a45;stroke-width:2" cx="130" cy="' + (male && !female ? 140 : 146) + '" rx="24" ry="19"></ellipse>';
	if (male) {
		s += '<ellipse style="fill:#e9c39a;stroke:#a97a4a;stroke-width:2" cx="130" cy="174" rx="17" ry="13"></ellipse>';
		s += '<path style="fill:none;stroke:#f0d98a;stroke-width:4;stroke-linecap:round" d="M 130 158 L 130 198"></path>';
	}
	s += '<path style="fill:none;stroke:#b9a98a;stroke-width:8;stroke-linecap:round" d="M 98 200 Q 130 214 162 200"></path>';
	return s;
}

function healthDetailInsidePelvis() {
	var both = ['female', 'neutral'];
	var males = ['male', 'neutral'];
	return {
		id: 'inside_pelvis',
		label: 'Pelvic organs and reproductive system',
		parent: 'pelvis',
		viewBox: '0 0 260 240',
		art: function(view, profile) { return healthPelvisInteriorArt(profile); },
		parts: [
			healthDetailPart('pelvic_cavity', 'Pelvic cavity', 'pelvis', null, 130, 112, 100, 92),
			healthDetailPart('sacrum', 'Sacrum', 'pelvis', null, 130, 60, 26, 20),
			healthDetailPart('rectum', 'Rectum', 'pelvis', null, 130, 92, 14, 32),
			healthDetailPart('uterus', 'Uterus', 'pelvis', null, 130, 101, 23, 19, '', both),
			healthDetailPart('prostate', 'Prostate', 'pelvis', null, 130, 174, 18, 13, '', males),
			healthDetailPart('ovary_left', 'Left ovary', 'pelvis', null, 78, 96, 15, 12, '', both),
			healthDetailPart('ovary_right', 'Right ovary', 'pelvis', null, 182, 96, 15, 12, '', both),
			healthDetailPart('testis_left', 'Left testicle', 'pelvis', null, 84, 196, 16, 13, '', males),
			healthDetailPart('testis_right', 'Right testicle', 'pelvis', null, 176, 196, 16, 13, '', males),
			healthDetailPart('fallopian_tube_left', 'Left fallopian tube', 'pelvis', null, 94, 84, 16, 9, '', both),
			healthDetailPart('fallopian_tube_right', 'Right fallopian tube', 'pelvis', null, 166, 84, 16, 9, '', both),
			healthDetailPart('seminal_vesicle_left', 'Left seminal vesicle', 'pelvis', null, 108, 132, 11, 8, '', males),
			healthDetailPart('seminal_vesicle_right', 'Right seminal vesicle', 'pelvis', null, 152, 132, 11, 8, '', males),
			healthDetailPart('vas_deferens_left', 'Left vas deferens', 'pelvis', null, 90, 164, 11, 26, '', males),
			healthDetailPart('vas_deferens_right', 'Right vas deferens', 'pelvis', null, 170, 164, 11, 26, '', males),
			healthDetailPart('cervix', 'Cervix', 'pelvis', null, 130, 130, 10, 8, '', both),
			healthDetailPart('vagina', 'Vagina', 'pelvis', null, 130, 164, 10, 28, '', both),
			healthDetailPart('ureter_left', 'Left ureter', 'pelvis', null, 102, 96, 8, 34),
			healthDetailPart('ureter_right', 'Right ureter', 'pelvis', null, 158, 96, 8, 34),
			healthDetailPart('bladder', 'Bladder', 'pelvis', null, 130, 146, 25, 20),
			healthDetailPart('urethra', 'Urethra', 'pelvis', null, 130, 196, 7, 14),
			healthDetailPart('pubic_bone', 'Pubic bone', 'pelvis', null, 130, 203, 34, 10)
		]
	};
}

var healthDetailRegions = {
	head: healthDetailHead,
	torso_front: healthDetailTorsoFront,
	torso_back: healthDetailTorsoBack,
	pelvis: healthDetailPelvis,
	arm_left: healthDetailArm(-1),
	arm_right: healthDetailArm(1),
	hand_left: healthDetailHand(-1),
	hand_right: healthDetailHand(1),
	leg_left: healthDetailLeg(-1),
	leg_right: healthDetailLeg(1),
	foot_left: healthDetailFoot(-1),
	foot_right: healthDetailFoot(1),
	eye_left: healthDetailEye(-1),
	eye_right: healthDetailEye(1),
	mouth: healthDetailMouth(),
	ear_left: healthDetailEar(-1),
	ear_right: healthDetailEar(1),
	nose: healthDetailNose(),
	skin: healthDetailSkin(),
	brain: healthDetailBrain(),
	inside_chest: healthDetailInsideChest(),
	inside_belly: healthDetailInsideBelly(),
	inside_pelvis: healthDetailInsidePelvis()
};

var healthDetailOrder = [
	'head', 'torso_front', 'torso_back', 'pelvis',
	'arm_left', 'arm_right', 'hand_left', 'hand_right',
	'leg_left', 'leg_right', 'foot_left', 'foot_right'
];

// The head's close-up opens further into these; the picker lists them too,
// along with the skin cross-section.
var healthDetailDeepOrder = [
	'eye_left', 'eye_right', 'mouth', 'ear_left', 'ear_right', 'nose', 'skin'
];

// The skin cross-section is generic anatomy, not a point on the outline, so the
// picker lists it beside the deeper close-ups. Its parts carry the face zone
// (an existing server zone) so a tap still records a real place.
function healthDetailSkin() {
	return {
		id: 'skin',
		label: 'Skin',
		viewBox: '0 0 280 280',
		art: function() {
			var s = '';
			// The three layers of a clinical skin cross-section.
			s += '<path class="health_skin_subcutis" d="M 14 178 Q 58 190 110 180 T 162 180 T 214 180 Q 240 190 266 178 L 266 252 Q 220 264 170 254 T 70 254 Q 42 262 14 250 Z"></path>';
			s += '<ellipse class="health_skin_fat" cx="40" cy="212" rx="16" ry="12"></ellipse>';
			s += '<ellipse class="health_skin_fat" cx="74" cy="226" rx="17" ry="12"></ellipse>';
			s += '<ellipse class="health_skin_fat" cx="108" cy="208" rx="15" ry="11"></ellipse>';
			s += '<ellipse class="health_skin_fat" cx="142" cy="228" rx="18" ry="12"></ellipse>';
			s += '<ellipse class="health_skin_fat" cx="176" cy="210" rx="15" ry="11"></ellipse>';
			s += '<ellipse class="health_skin_fat" cx="210" cy="230" rx="17" ry="12"></ellipse>';
			s += '<ellipse class="health_skin_fat" cx="238" cy="208" rx="13" ry="10"></ellipse>';
			s += '<path class="health_skin_dermis" d="M 14 92 Q 40 100 66 94 T 106 94 T 146 94 T 186 94 T 226 94 Q 246 102 266 94 L 266 178 Q 240 190 214 180 T 162 180 T 110 180 T 58 180 L 14 178 Z"></path>';
			s += '<path class="health_anatomy_line" d="M 28 116 Q 54 128 80 120 Q 104 114 126 122"></path>';
			s += '<path class="health_anatomy_line" d="M 154 122 Q 182 112 214 126 Q 236 134 258 124"></path>';
			s += '<path class="health_skin_epidermis" d="M 14 48 Q 32 36 52 48 T 92 48 T 132 48 T 172 48 T 212 48 T 252 48 Q 260 48 266 52 L 266 94 Q 246 102 226 94 T 186 94 T 146 94 T 106 94 T 66 94 Q 40 94 14 92 Z"></path>';
			s += '<path class="health_anatomy_line" d="M 18 66 Q 42 58 66 66 T 106 66 T 146 66 T 186 66 T 226 66 Q 246 70 262 64"></path>';
			// Hair follicle and shaft, sebaceous gland, sweat gland, nerve and nail.
			s += '<path class="health_skin_follicle" data-part="hair_follicle" d="M 76 26 Q 82 20 88 26 Q 92 58 96 92 Q 100 124 106 148 Q 116 154 114 166 Q 108 176 96 172 Q 84 168 82 154 Q 80 140 82 126 Q 76 96 74 62 Q 72 42 76 26 Z"></path>';
			s += '<ellipse class="health_skin_follicle" cx="98" cy="160" rx="10" ry="9"></ellipse>';
			s += '<path class="health_skin_hair" d="M 82 16 Q 86 54 90 92 Q 94 126 99 154"></path>';
			s += '<circle class="health_skin_gland" cx="120" cy="108" r="11"></circle>';
			s += '<circle class="health_skin_gland" cx="130" cy="118" r="8"></circle>';
			s += '<circle class="health_skin_gland" cx="114" cy="120" r="7"></circle>';
			s += '<path class="health_skin_gland_line" d="M 34 46 Q 42 70 34 92 Q 28 114 44 126"></path>';
			s += '<path class="health_skin_gland_line" d="M 44 126 Q 62 138 48 150 Q 34 162 52 170 Q 68 176 60 156 Q 54 140 44 126"></path>';
			s += '<path class="health_skin_nerve" d="M 206 170 Q 202 146 208 124 L 204 100 M 208 124 L 220 108 M 208 124 L 194 110 M 204 100 L 200 86 M 204 100 L 210 88"></path>';
			s += '<circle class="health_skin_nerve" cx="220" cy="108" r="2.2"></circle>';
			s += '<circle class="health_skin_nerve" cx="194" cy="110" r="2.2"></circle>';
			s += '<path class="health_skin_nail" data-part="nail" d="M 224 46 Q 234 26 258 30 Q 266 32 266 48 L 266 64 Q 248 70 230 64 Q 220 58 224 46 Z"></path>';
			return s;
		},
		parts: [
			healthDetailPart('epidermis', 'Epidermis', 'face', null, 140, 68, 124, 25),
			healthDetailPart('dermis', 'Dermis', 'face', null, 140, 136, 124, 42),
			healthDetailPart('subcutis', 'Subcutaneous tissue (subcutis)', 'face', null, 140, 216, 122, 38),
			healthDetailPart('hair_follicle', 'Hair follicle', 'face', null, 90, 128, 16, 50),
			healthDetailPart('sweat_gland', 'Sweat gland', 'face', null, 46, 146, 22, 28),
			healthDetailPart('sebaceous_gland', 'Sebaceous gland', 'face', null, 122, 113, 18, 15),
			healthDetailPart('nerve_ending', 'Nerve ending', 'face', null, 208, 124, 16, 34),
			healthDetailPart('nail', 'Nail', 'face', null, 244, 48, 22, 18)
		]
	};
}

// The organs under the skin. They are not points on the outline, so the picker
// lists them; the part they sit in also opens them.
var healthDetailInsideOrder = [
	'brain', 'inside_chest', 'inside_belly', 'inside_pelvis'
];

// Every zone the whole body exposes opens a close-up. The server's zone list
// stays the same: a finer part carries its zone, so the record is unchanged.
var healthZoneRegion = {
	chest: 'torso_front', stomach: 'torso_front', abdomen: 'torso_front',
	upper_back: 'torso_back', lower_back: 'torso_back',
	pelvis: 'pelvis', hip_left: 'pelvis', hip_right: 'pelvis', buttocks: 'pelvis',
	shoulder_left: 'arm_left', upper_arm_left: 'arm_left', elbow_left: 'arm_left', forearm_left: 'arm_left',
	shoulder_right: 'arm_right', upper_arm_right: 'arm_right', elbow_right: 'arm_right', forearm_right: 'arm_right',
	wrist_left: 'hand_left', hand_left: 'hand_left', finger_left: 'hand_left',
	wrist_right: 'hand_right', hand_right: 'hand_right', finger_right: 'hand_right',
	thigh_left: 'leg_left', knee_left: 'leg_left', shin_left: 'leg_left',
	thigh_right: 'leg_right', knee_right: 'leg_right', shin_right: 'leg_right',
	ankle_left: 'foot_left', foot_left: 'foot_left', toe_left: 'foot_left',
	ankle_right: 'foot_right', foot_right: 'foot_right', toe_right: 'foot_right',
	head: 'head', face: 'head', jaw: 'head', throat: 'head', neck: 'head',
	ear_left: 'head', ear_right: 'head', eye_left: 'head', eye_right: 'head', mind: 'head'
};

function healthWearLine(cls, x1, y1, x2, y2, w) {
	return '<line class="' + cls + '" x1="' + x1 + '" y1="' + y1 + '" x2="' + x2 + '" y2="' + y2
		+ '" stroke-width="' + w + '" style="stroke-width:' + w + '" stroke-linecap="round"></line>';
}

/* A garment limb: the figure ink underneath and the fabric stroke over it, so
   a sleeve or trouser leg is a filled capsule with an outline, the same
   construction as the body's own limbs. */
function healthWearCapsule(x1, y1, x2, y2, w, fabric) {
	var pts = 'x1="' + x1 + '" y1="' + y1 + '" x2="' + x2 + '" y2="' + y2 + '"';
	return '<line class="health_wear_outline" ' + pts + ' stroke-width="' + (w + 4.2) + '" style="stroke-width:' + (w + 4.2) + '"></line>'
		+ '<line class="health_wear_fabric ' + (fabric || '') + '" ' + pts + ' stroke-width="' + w + '" style="stroke-width:' + w + '"></line>';
}

/* A tapered garment tube (sleeve, trouser leg): one continuous filled path
   through the joint points, with rounded ends, so the elbow and knee read as
   fabric rather than as two stacked capsules. */
function healthWearTube(pts, cls) {
	var d = '';
	var i, p;
	p = pts[0];
	d = 'M ' + (p[0] - p[2] / 2) + ' ' + p[1];
	for (i = 1; i < pts.length; i++) {
		p = pts[i];
		d += ' L ' + (p[0] - p[2] / 2) + ' ' + p[1];
	}
	p = pts[pts.length - 1];
	var w = p[2] / 2;
	d += ' Q ' + (p[0] - w) + ' ' + (p[1] + w) + ' ' + p[0] + ' ' + (p[1] + w);
	d += ' Q ' + (p[0] + w) + ' ' + (p[1] + w) + ' ' + (p[0] + w) + ' ' + p[1];
	for (i = pts.length - 2; i >= 0; i--) {
		p = pts[i];
		d += ' L ' + (p[0] + p[2] / 2) + ' ' + p[1];
	}
	p = pts[0];
	w = p[2] / 2;
	d += ' Q ' + (p[0] + w) + ' ' + (p[1] - w) + ' ' + p[0] + ' ' + (p[1] - w);
	d += ' Q ' + (p[0] - w) + ' ' + (p[1] - w) + ' ' + (p[0] - w) + ' ' + p[1] + ' Z';
	return '<path class="' + cls + '" d="' + d + '"></path>';
}

function healthWearBand(cls, x, y, w, h) {
	var r = Math.min(h / 2, w / 2);
	return '<rect class="' + cls + '" x="' + (x - w / 2) + '" y="' + (y - h / 2) + '" width="' + w + '" height="' + h + '" rx="' + r + '"></rect>';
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

// The full set of garments the body can wear, drawn as vector clothes: each
// kind has its own silhouette and trim, and everything follows the same
// geometry as the body. Underwear and bra sit under the outer layers.
function healthGarments(g, clothing, view) {
	if (!clothing || !clothing.length) { return ''; }
	var c = g.cx;
	var sex = g.sex || 'neutral';
	var sy = g.shoulderY, wy = g.waistY, hy = g.hipY, ky = g.kneeY, ay = g.ankleY, fy = g.footY;
	var sh = g.shoulderHalf, ch = g.chestHalf, wh = g.waistHalf, hh = g.hipHalf;
	var tW = g.thighW * 2, sW = g.shinW * 2, uW = g.upperArmW * 2, fW = g.foreArmW * 2;
	var has = {};
	$.each(clothing, function(i, id) { if (id) { has[id] = 1; } });
	var s = '';

	// The hips and pelvis a lower garment wraps, following the torso's curve.
	var pelvisCover = function (cls, topInset, bottomDrop) {
		var top = wy + topInset;
		var bot = hy + bottomDrop;
		return '<path class="' + cls + '" d="M ' + (c - wh - 1) + ' ' + top
			+ ' C ' + (c - hh - 1) + ' ' + (top + 12) + ' ' + (c - hh) + ' ' + (hy - 12) + ' ' + (c - hh + 3) + ' ' + (bot - 2)
			+ ' Q ' + c + ' ' + (bot + 5) + ' ' + (c + hh - 3) + ' ' + (bot - 2)
			+ ' C ' + (c + hh) + ' ' + (hy - 12) + ' ' + (c + hh + 1) + ' ' + (top + 12) + ' ' + (c + wh + 1) + ' ' + top
			+ ' Q ' + c + ' ' + (top + 8) + ' ' + (c - wh - 1) + ' ' + top + ' Z"></path>';
	};
	var waistband = function (cls, y) {
		return '<path class="' + cls + '" d="M ' + (c - wh - 2) + ' ' + (y - 4)
			+ ' Q ' + c + ' ' + (y + 4) + ' ' + (c + wh + 2) + ' ' + (y - 4)
			+ ' L ' + (c + wh + 2) + ' ' + (y + 2)
			+ ' Q ' + c + ' ' + (y + 10) + ' ' + (c - wh - 2) + ' ' + (y + 2) + ' Z"></path>';
	};

	if (has.underwear) {
		s += pelvisCover('health_wear_alt', 15, -2);
		if (sex === 'male') {
			var ub = hy + (ky - hy) * 0.26;
			s += healthWearTube([[c - g.hipDx, hy + 2, tW + 2], [c - g.kneeDx, ub, tW + 2]], 'health_wear_alt');
			s += healthWearTube([[c + g.hipDx, hy + 2, tW + 2], [c + g.kneeDx, ub, tW + 2]], 'health_wear_alt');
			s += healthWearBand('health_wear_trim', c - g.kneeDx, ub + 1, tW + 3, 5);
			s += healthWearBand('health_wear_trim', c + g.kneeDx, ub + 1, tW + 3, 5);
		} else {
			s += '<path class="health_wear_detail" d="M ' + (c - hh + 4) + ' ' + (hy - 6)
				+ ' Q ' + (c - hh * 0.5) + ' ' + (hy + 2) + ' ' + c + ' ' + (hy + 7)
				+ ' Q ' + (c + hh * 0.5) + ' ' + (hy + 2) + ' ' + (c + hh - 4) + ' ' + (hy - 6) + '"></path>';
		}
		s += waistband('health_wear_trim', wy + 24);
	}

	if (has.bra) {
		var by = g.chestY + 16;
		var bandW = ch + 2;
		s += '<path class="health_wear_alt" d="M ' + (c - bandW) + ' ' + (by - 3)
			+ ' Q ' + c + ' ' + (by + 2) + ' ' + (c + bandW) + ' ' + (by - 3)
			+ ' L ' + (c + bandW) + ' ' + (by + 4)
			+ ' Q ' + c + ' ' + (by + 9) + ' ' + (c - bandW) + ' ' + (by + 4) + ' Z"></path>';
		for (var bi = -1; bi <= 1; bi += 2) {
			var bo = c + bi * (bandW - 1);
			var bcup = c + bi * 3;
			var bmid = (bo + bcup) / 2;
			s += '<path class="health_wear_alt" d="M ' + bo + ' ' + (by - 2) + ' L ' + (bo - bi) + ' ' + (by - 14)
				+ ' Q ' + bmid + ' ' + (by - 20) + ' ' + (bcup + bi * 2) + ' ' + (by - 10)
				+ ' L ' + bcup + ' ' + (by - 1) + ' Z"></path>';
			s += healthWearLine('health_wear_fabric_alt', c + bi * sh * 0.5, sy + 3, bmid, by - 15, 3.2);
			s += '<path class="health_wear_detail" d="M ' + bcup + ' ' + (by - 2) + ' Q ' + bmid + ' ' + (by - 12)
				+ ' ' + (bo - bi) + ' ' + (by - 3) + '"></path>';
		}
	}

	if (has.socks) {
		for (var si = -1; si <= 1; si += 2) {
			var sx1 = c + si * g.kneeDx, sx2 = c + si * g.ankleDx;
			var sy1 = ky + (ay - ky) * 0.55;
			s += healthWearTube([[sx1, sy1, sW + 2], [sx2, ay - 2, sW + 2]], 'health_wear_alt');
			s += healthWearBand('health_wear_trim', sx1, sy1 + 1, sW + 3, 5);
		}
	}

	// Trousers, jeans and shorts share one cut; denim adds stitching and rivets.
	if (has.trousers || has.jeans || has.shorts) {
		var denim = has.jeans && !has.trousers;
		var fillCls = denim ? 'health_wear_denim' : 'health_wear_chino';
		s += pelvisCover(fillCls, 6, 0);
		if (has.shorts) {
			var bottom = hy + (ky - hy) * 0.42;
			s += healthWearTube([[c - g.hipDx, hy + 2, tW + 4], [c - g.kneeDx, bottom, tW + 4]], fillCls);
			s += healthWearTube([[c + g.hipDx, hy + 2, tW + 4], [c + g.kneeDx, bottom, tW + 4]], fillCls);
			s += healthWearBand('health_wear_trim', c - g.kneeDx, bottom + 1, tW + 4, 5);
			s += healthWearBand('health_wear_trim', c + g.kneeDx, bottom + 1, tW + 4, 5);
		} else {
			s += healthWearTube([[c - g.hipDx, hy + 2, tW + 4], [c - g.kneeDx, ky, (tW + sW) / 2 + 4], [c - g.ankleDx, ay - 4, sW + 4]], fillCls);
			s += healthWearTube([[c + g.hipDx, hy + 2, tW + 4], [c + g.kneeDx, ky, (tW + sW) / 2 + 4], [c + g.ankleDx, ay - 4, sW + 4]], fillCls);
			s += healthWearBand('health_wear_trim', c - g.ankleDx, ay - 3, sW + 4, 5);
			s += healthWearBand('health_wear_trim', c + g.ankleDx, ay - 3, sW + 4, 5);
		}
		s += waistband('health_wear_trim', wy + 10);
		s += '<path class="health_wear_detail" d="M ' + c + ' ' + (wy + 18) + ' L ' + c + ' ' + (hy - 10) + '"></path>';
		for (var pi = -1; pi <= 1; pi += 2) {
			var px1 = c + pi * (hh - 3);
			var px2 = c + pi * (hh - 12);
			s += '<path class="health_wear_detail" d="M ' + px1 + ' ' + (wy + 18) + ' Q ' + (c + pi * (hh - 2))
				+ ' ' + (wy + 32) + ' ' + px2 + ' ' + (wy + 30) + '"></path>';
			if (denim) {
				s += '<circle class="health_wear_button" cx="' + px2 + '" cy="' + (wy + 28) + '" r="1.4"></circle>';
			}
		}
	}

	if (has.boots) {
		for (var bt = -1; bt <= 1; bt += 2) {
			var bx1 = c + bt * g.kneeDx, bx2 = c + bt * g.ankleDx;
			var bTop = ky + (ay - ky) * 0.62;
			s += healthWearTube([[bx1, bTop, sW + 5], [bx2, ay, sW + 5]], 'health_wear_leather');
			s += healthWearBand('health_wear_trim', bx1, bTop + 2, sW + 4, 5);
			s += '<ellipse class="health_wear_sole" cx="' + (c + bt * g.ankleDx) + '" cy="' + (fy + 2.6) + '" rx="12.5" ry="4.2"></ellipse>';
			s += '<ellipse class="health_wear_leather" cx="' + (c + bt * g.ankleDx) + '" cy="' + (fy - 0.5) + '" rx="12" ry="6.6"></ellipse>';
		}
	} else if (has.shoes) {
		for (var f2 = -1; f2 <= 1; f2 += 2) {
			var fx = c + f2 * g.ankleDx;
			s += '<ellipse class="health_wear_sole" cx="' + fx + '" cy="' + (fy + 3.2) + '" rx="12.5" ry="3.8"></ellipse>';
			s += '<ellipse class="health_wear_leather" cx="' + fx + '" cy="' + (fy - 0.2) + '" rx="11.5" ry="6.2"></ellipse>';
			s += '<path class="health_wear_detail" d="M ' + (fx - 5) + ' ' + (fy - 3) + ' L ' + (fx + 3) + ' ' + (fy - 3)
				+ ' M ' + (fx - 4) + ' ' + (fy - 0.5) + ' L ' + (fx + 4) + ' ' + (fy - 0.5) + '"></path>';
		}
	}

	if (has.shirt) {
		s += '<path class="health_wear" d="' + shirtPath(g, 4) + '"></path>';
		for (var sl = -1; sl <= 1; sl += 2) {
			var slx = c + sl * (sh - 3), sly = sy + 8;
			var slx2 = c + sl * (sh + 10), sly2 = sy + 34;
			s += healthWearTube([[slx, sly, uW + 3], [slx2, sly2, uW + 3]], 'health_wear');
			s += healthWearBand('health_wear_trim', slx2, sly2 + 1, uW + 3, 5);
			s += '<path class="health_wear" d="M ' + (c + sl * 7) + ' ' + (sy + 6)
				+ ' L ' + (c + sl * 16) + ' ' + (sy + 13) + ' L ' + (c + sl * 5) + ' ' + (sy + 19) + ' Z"></path>';
		}
		s += '<path class="health_wear_detail" d="M ' + (c - 8) + ' ' + (sy + 13) + ' Q ' + c + ' ' + (sy + 24)
			+ ' ' + (c + 8) + ' ' + (sy + 13) + '"></path>';
		s += '<path class="health_wear_detail" d="M ' + c + ' ' + (sy + 16) + ' L ' + c + ' ' + (wy - 3) + '"></path>';
		for (var bt2 = 0; bt2 < 3; bt2++) {
			s += '<circle class="health_wear_button" cx="' + c + '" cy="' + (sy + (wy - sy) * (0.32 + bt2 * 0.2)) + '" r="1.9"></circle>';
		}
		var pockX = c + ch * 0.36, pockY = sy + 34;
		s += '<path class="health_wear_detail" d="M ' + pockX + ' ' + pockY + ' L ' + (pockX + 11) + ' ' + pockY
			+ ' L ' + (pockX + 11) + ' ' + (pockY + 11) + ' Q ' + (pockX + 5.5) + ' ' + (pockY + 14) + ' ' + pockX + ' ' + (pockY + 11) + ' Z"></path>';
	}

	if (has.sweater) {
		var swH = Math.max(4, wh - 1);
		s += '<path class="health_wear" d="' + shirtPath(g, 2) + '"></path>';
		s += '<path class="health_wear_trim" d="M ' + (c - swH) + ' ' + (wy - 9)
			+ ' Q ' + c + ' ' + (wy - 2) + ' ' + (c + swH) + ' ' + (wy - 9)
			+ ' L ' + (c + swH + 1) + ' ' + (wy + 1)
			+ ' Q ' + c + ' ' + (wy + 8) + ' ' + (c - swH - 1) + ' ' + (wy + 1) + ' Z"></path>';
		s += '<rect class="health_wear_trim" x="' + (c - 11) + '" y="' + (sy - 1) + '" width="22" height="9" rx="4.5"></rect>';
		for (var rib = -2; rib <= 2; rib++) {
			s += healthWearLine('health_wear_detail', c + rib * (swH * 0.4), wy - 7 + Math.abs(rib) * 0.6, c + rib * (swH * 0.4), wy + 1, 1.2);
		}
		for (var sw = -1; sw <= 1; sw += 2) {
			s += healthWearTube([[c + sw * (sh - 2), sy + 8, uW + 4], [c + sw * g.elbowDx, g.elbowY, (uW + fW) / 2 + 4], [c + sw * g.wristDx, g.wristY, fW + 4]], 'health_wear');
			s += healthWearBand('health_wear_trim', c + sw * g.wristDx, g.wristY - 1, fW + 4, 5.5);
		}
	}

	if (has.jacket) {
		var jsh = Math.max(6, sh - 2), jwa = Math.max(6, wh + 1), jbelly = (g.belly || 0) * 0.8;
		for (var jk = -1; jk <= 1; jk += 2) {
			var jd = 'M ' + (c + jk * jsh) + ' ' + (sy + 4)
				+ ' C ' + (c + jk * (jsh + 1)) + ' ' + (sy + 36) + ' ' + (c + jk * (jwa + jbelly * 0.6)) + ' ' + (wy - 28) + ' ' + (c + jk * jwa) + ' ' + wy
				+ ' L ' + (c + jk * 4) + ' ' + wy
				+ ' L ' + (c + jk * 4) + ' ' + (sy + 24)
				+ ' L ' + (c + jk * jsh * 0.5) + ' ' + (sy + 4) + ' Z';
			s += '<path class="health_wear_alt" d="' + jd + '"></path>';
			s += '<path class="health_wear_trim" d="M ' + (c + jk * jsh * 0.5) + ' ' + (sy + 4)
				+ ' L ' + (c + jk * (jsh * 0.22)) + ' ' + (sy + 18) + ' L ' + (c + jk * 4) + ' ' + (sy + 24)
				+ ' L ' + (c + jk * 8) + ' ' + (sy + 10) + ' Z"></path>';
			s += healthWearLine('health_wear_detail', c + jk * 12, wy - 18, c + jk * (jwa - 2), wy - 14, 1.2);
			s += healthWearTube([[c + jk * (sh - 2), sy + 8, uW + 5], [c + jk * g.elbowDx, g.elbowY, (uW + fW) / 2 + 5], [c + jk * g.wristDx, g.wristY, fW + 5]], 'health_wear_alt');
			s += healthWearBand('health_wear_trim', c + jk * g.wristDx, g.wristY - 1, fW + 5, 5.5);
		}
	}

	if (has.scarf) {
		var ny = (g.chinY + sy) / 2;
		s += healthWearCapsule(c + 8, ny + 8, c + 13, g.chestY - 12, 8, 'health_wear_fabric_alt');
		s += healthWearBand('health_wear_trim', c + 13, g.chestY - 11, 9, 4);
		s += '<rect class="health_wear_alt" x="' + (c - 16) + '" y="' + (ny - 2) + '" width="32" height="12" rx="6"></rect>';
		s += '<path class="health_wear_detail" d="M ' + (c - 11) + ' ' + (ny + 4) + ' Q ' + c + ' ' + (ny + 8)
			+ ' ' + (c + 11) + ' ' + (ny + 4) + '"></path>';
	}

	if (has.gloves) {
		for (var gl = -1; gl <= 1; gl += 2) {
			s += '<ellipse class="health_wear_alt" cx="' + (c + gl * g.handDx) + '" cy="' + (g.handY + 1) + '" rx="8.6" ry="10.4"></ellipse>';
			s += healthWearBand('health_wear_trim', c + gl * g.handDx, g.handY - 9.5, 15, 5);
		}
	}

	if (has.hat) {
		var top = g.headCy - g.headRy;
		s += '<path class="health_wear" d="M ' + (c - g.headRx - 1) + ' ' + (top + 2)
			+ ' Q ' + (c - g.headRx) + ' ' + (top - 16) + ' ' + c + ' ' + (top - 17)
			+ ' Q ' + (c + g.headRx) + ' ' + (top - 16) + ' ' + (c + g.headRx + 1) + ' ' + (top + 2) + ' Z"></path>';
		s += '<rect class="health_wear_trim" x="' + (c - g.headRx - 2) + '" y="' + (top - 1) + '" width="' + (g.headRx * 2 + 4) + '" height="8" rx="4"></rect>';
		s += '<circle class="health_wear_trim" cx="' + c + '" cy="' + (top - 19) + '" r="4.2"></circle>';
	}

	if (has.glasses && view !== 'back') {
		var ey = g.headCy - 1;
		s += '<circle class="health_glasses_lens" cx="' + (c - 9) + '" cy="' + ey + '" r="6.4"></circle>';
		s += '<circle class="health_glasses_lens" cx="' + (c + 9) + '" cy="' + ey + '" r="6.4"></circle>';
		s += '<path class="health_glasses_frame" d="M ' + (c - 2.6) + ' ' + ey + ' L ' + (c + 2.6) + ' ' + ey + '"></path>';
		s += '<path class="health_glasses_frame" d="M ' + (c - 15.4) + ' ' + (ey - 1) + ' L ' + (c - g.headRx) + ' ' + (ey - 2) + '"></path>';
		s += '<path class="health_glasses_frame" d="M ' + (c + 15.4) + ' ' + (ey - 1) + ' L ' + (c + g.headRx) + ' ' + (ey - 2) + '"></path>';
	}
	return s;
}

// The hair the profile wears: long with a rounded fringe for a female
// profile, a short tousled cap for a male one, curls for a neutral one,
// greyed by age in healthGeom. `back` falls behind the head and shoulders,
// `front` sits on the head itself (and, from behind, covers its back).
function healthHair(g, view) {
	var c = g.cx, top = g.headCy - g.headRy, chin = g.chinY;
	var hair = 'fill="' + (g.hairColor || '#7a4a28') + '"';
	var out = { back: '', front: '' };
	if (g.sex === 'female') {
		out.back = '<path class="health_hair" ' + hair + ' d="M ' + c + ' ' + (top - 4)
			+ ' C ' + (c - g.headRx - 8) + ' ' + (top + 3) + ' ' + (c - g.headRx - 9) + ' ' + (g.headCy + 17) + ' ' + (c - g.headRx - 5) + ' ' + (chin + 10)
			+ ' C ' + (c - g.headRx - 3) + ' ' + (g.shoulderY - 6) + ' ' + (c - g.headRx + 2) + ' ' + (g.shoulderY - 2) + ' ' + (c - g.headRx + 5) + ' ' + (g.shoulderY - 14)
			+ ' Q ' + c + ' ' + (g.shoulderY - 8) + ' ' + (c + g.headRx - 5) + ' ' + (g.shoulderY - 14)
			+ ' C ' + (c + g.headRx - 2) + ' ' + (g.shoulderY - 2) + ' ' + (c + g.headRx + 3) + ' ' + (g.shoulderY - 6) + ' ' + (c + g.headRx + 5) + ' ' + (chin + 10)
			+ ' C ' + (c + g.headRx + 9) + ' ' + (g.headCy + 17) + ' ' + (c + g.headRx + 8) + ' ' + (top + 3) + ' ' + c + ' ' + (top - 4) + ' Z"></path>';
		if (view !== 'back') {
			out.front = '<path class="health_hair" ' + hair + ' d="M ' + (c - g.headRx - 1) + ' ' + (g.headCy - 2)
				+ ' C ' + (c - g.headRx) + ' ' + (top - 3) + ' ' + c + ' ' + (top - 5) + ' ' + (c + g.headRx + 1) + ' ' + (g.headCy - 2)
				+ ' C ' + (c + g.headRx - 4) + ' ' + (g.headCy - 7) + ' ' + (c + 9) + ' ' + (g.headCy - 4) + ' ' + (c + 3) + ' ' + (g.headCy - 7)
				+ ' C ' + (c - 1) + ' ' + (g.headCy - 3) + ' ' + (c - 7) + ' ' + (g.headCy - 4) + ' ' + (c - g.headRx + 4) + ' ' + (g.headCy - 7)
				+ ' C ' + (c - g.headRx + 1) + ' ' + (g.headCy - 4) + ' ' + (c - g.headRx) + ' ' + (g.headCy - 3) + ' ' + (c - g.headRx - 1) + ' ' + (g.headCy - 2) + ' Z"></path>';
			out.front += '<ellipse class="health_hair" ' + hair + ' cx="' + (c - g.headRx - 1) + '" cy="' + (g.headCy + 6) + '" rx="3.6" ry="9"></ellipse>';
			out.front += '<ellipse class="health_hair" ' + hair + ' cx="' + (c + g.headRx + 1) + '" cy="' + (g.headCy + 6) + '" rx="3.6" ry="9"></ellipse>';
			out.front += '<path class="health_hair_glint" d="M ' + (c - g.headRx * 0.5) + ' ' + (top + 3.5) + ' Q ' + (c - 3) + ' ' + (top + 0.5) + ' ' + (c + g.headRx * 0.35) + ' ' + (top + 3) + '"></path>';
		} else {
			out.front = '<ellipse class="health_hair" ' + hair + ' cx="' + c + '" cy="' + (g.headCy + 3) + '" rx="' + (g.headRx + 1) + '" ry="' + (g.headRy + 2) + '"></ellipse>';
		}
	} else if (g.sex === 'male') {
		out.front = '<path class="health_hair" ' + hair + ' d="M ' + (c - g.headRx - 1.5) + ' ' + (g.headCy - 1)
			+ ' C ' + (c - g.headRx - 1) + ' ' + (top - 2) + ' ' + (c - g.headRx * 0.5) + ' ' + (top - 5) + ' ' + c + ' ' + (top - 5)
			+ ' C ' + (c + g.headRx * 0.5) + ' ' + (top - 5) + ' ' + (c + g.headRx + 1) + ' ' + (top - 2) + ' ' + (c + g.headRx + 1.5) + ' ' + (g.headCy - 1)
			+ ' C ' + (c + g.headRx - 2) + ' ' + (g.headCy - 8) + ' ' + (c + g.headRx * 0.5) + ' ' + (g.headCy - 9) + ' ' + (c + 3) + ' ' + (g.headCy - 6.5)
			+ ' C ' + (c - 2) + ' ' + (g.headCy - 10) + ' ' + (c - g.headRx * 0.5) + ' ' + (g.headCy - 9) + ' ' + (c - g.headRx + 2) + ' ' + (g.headCy - 8)
			+ ' C ' + (c - g.headRx + 1) + ' ' + (g.headCy - 5) + ' ' + (c - g.headRx - 0.5) + ' ' + (g.headCy - 3) + ' ' + (c - g.headRx - 1.5) + ' ' + (g.headCy - 1) + ' Z"></path>';
		out.front += '<path class="health_hair_glint" d="M ' + (c - g.headRx * 0.45) + ' ' + (top + 1) + ' Q ' + (c - 2) + ' ' + (top - 2.5) + ' ' + (c + g.headRx * 0.3) + ' ' + (top + 0.5) + '"></path>';
	} else {
		var curls = [[c, top + 0.5, 7], [c - 10.5, top + 4, 5.8], [c + 10.5, top + 4, 5.8],
			[c - g.headRx + 2, g.headCy - 9, 4.8], [c + g.headRx - 2, g.headCy - 9, 4.8],
			[c - 8, top + 9, 4.2], [c + 8, top + 9, 4.2]];
		for (var i = 0; i < curls.length; i++) {
			out.front += '<circle class="health_hair" ' + hair + ' cx="' + curls[i][0] + '" cy="' + curls[i][1] + '" r="' + curls[i][2] + '"></circle>';
		}
		out.front += '<path class="health_hair_glint" d="M ' + (c - 4) + ' ' + (top + 0.5) + ' Q ' + (c + 1) + ' ' + (top - 1.5) + ' ' + (c + 5) + ' ' + (top + 1) + '"></path>';
	}
	return out;
}

function healthFigureLayer(layer) {
	return (layer === 'skeleton' || layer === 'bones') ? 'skeleton' : 'skin';
}

// One limb bone: an ink underlay and a bone-coloured shaft, the same capsule
// construction as the body's limbs so the skeleton reads at whole-body scale.
function healthBoneSegment(x1, y1, x2, y2, w) {
	var pts = 'x1="' + x1 + '" y1="' + y1 + '" x2="' + x2 + '" y2="' + y2 + '" stroke-linecap="round"';
	return '<line class="health_bone_outline" ' + pts + ' stroke-width="' + (w + 3.2) + '" style="stroke-width:' + (w + 3.2) + '"></line>'
		+ '<line class="health_bone_shaft" ' + pts + ' stroke-width="' + w + '" style="stroke-width:' + w + '"></line>';
}

// The whole-body skeleton layer: skull, spine, ribcage, pelvis and the limb
// bones built from the same geometry as the skin figure, so every zone anchor
// still lands on the right bone. The front keeps the cartoon eyes, so gaze
// still works; the back is the bare skull and shoulder blades.
function healthSkeletonArt(g, view, gaze) {
	var c = g.cx;
	var headRx = g.headRx, headRy = g.headRy, headCy = g.headCy, chinY = g.chinY;
	var sy = g.shoulderY, hy = g.hipY;
	var s = '';
	s += '<ellipse class="health_bone" data-part="skull" cx="' + c + '" cy="' + headCy
		+ '" rx="' + (headRx * 0.92).toFixed(2) + '" ry="' + (headRy * 0.92).toFixed(2) + '"></ellipse>';
	var jawTop = headCy + headRy * 0.18;
	var jawMid = headCy + headRy * 0.42;
	s += '<path class="health_bone" data-part="jaw" d="M ' + (c - headRx * 0.62) + ' ' + jawTop
		+ ' Q ' + (c - headRx * 0.58) + ' ' + (chinY + 1) + ' ' + c + ' ' + (chinY + 2)
		+ ' Q ' + (c + headRx * 0.58) + ' ' + (chinY + 1) + ' ' + (c + headRx * 0.62) + ' ' + jawTop
		+ ' L ' + (c + headRx * 0.38) + ' ' + jawMid
		+ ' Q ' + c + ' ' + (chinY - 4) + ' ' + (c - headRx * 0.38) + ' ' + jawMid + ' Z"></path>';
	if (view === 'front') {
		s += '<ellipse class="health_bone_soft" cx="' + (c - 9) + '" cy="' + (headCy - 1) + '" rx="8" ry="7"></ellipse>';
		s += '<ellipse class="health_bone_soft" cx="' + (c + 9) + '" cy="' + (headCy - 1) + '" rx="8" ry="7"></ellipse>';
		s += healthEye(g, -1, c, gaze);
		s += healthEye(g, 1, c, gaze);
		s += '<path class="health_feature" data-part="nose" d="M ' + c + ' ' + (headCy + 3.4)
			+ ' L ' + (c - 2.2) + ' ' + (headCy + 7.2) + ' L ' + (c + 2.2) + ' ' + (headCy + 7.2) + ' Z"></path>';
		s += '<path class="health_bone_line" d="M ' + (c - 6.5) + ' ' + (headCy + 12)
			+ ' L ' + (c + 6.5) + ' ' + (headCy + 12) + '"></path>';
		for (var t = -1; t <= 1; t++) {
			s += '<path class="health_bone_line" d="M ' + (c + t * 3) + ' ' + (headCy + 10)
				+ ' L ' + (c + t * 3) + ' ' + (headCy + 14.4) + '"></path>';
		}
	} else {
		s += '<path class="health_bone_line" d="M ' + c + ' ' + (headCy - headRy * 0.72)
			+ ' Q ' + (c - 2) + ' ' + headCy + ' ' + c + ' ' + (headCy + headRy * 0.6) + '"></path>';
		s += '<path class="health_bone_line" d="M ' + (c - headRx * 0.62) + ' ' + (headCy + 2)
			+ ' Q ' + c + ' ' + (headCy + 6) + ' ' + (c + headRx * 0.62) + ' ' + (headCy + 2) + '"></path>';
	}
	for (var i = 0; i < 3; i++) {
		var vy = chinY + 4 + i * 4.2;
		s += '<rect class="health_bone" x="' + (c - 4) + '" y="' + vy + '" width="8" height="3.6" rx="1.8"></rect>';
	}
	var spineTop = sy + 12, spineBot = hy - 8;
	for (var sp = 0; sp < 10; sp++) {
		var spy = spineTop + (spineBot - spineTop) * sp / 9;
		s += '<rect class="health_bone" data-part="spine" x="' + (c - 3.6) + '" y="' + spy
			+ '" width="7.2" height="6" rx="2.4"></rect>';
	}
	var ph = g.hipHalf;
	for (var side = -1; side <= 1; side += 2) {
		var wing = 'M ' + (c + side * 4) + ' ' + (hy - 14)
			+ ' Q ' + (c + side * ph * 0.85) + ' ' + (hy - 17) + ' ' + (c + side * ph * 1.02) + ' ' + (hy - 5)
			+ ' Q ' + (c + side * ph * 1.04) + ' ' + (hy + 3) + ' ' + (c + side * ph * 0.56) + ' ' + (hy + 8)
			+ ' L ' + (c + side * ph * 0.30) + ' ' + (hy + 1)
			+ ' Q ' + (c + side * ph * 0.20) + ' ' + (hy - 6) + ' ' + (c + side * 4) + ' ' + (hy - 3) + ' Z';
		s += '<path class="health_bone" data-part="pelvis" d="' + wing + '"></path>';
		s += '<ellipse class="health_bone_line" cx="' + (c + side * ph * 0.58) + '" cy="' + (hy + 2) + '" rx="4" ry="5"></ellipse>';
	}
	s += '<path class="health_bone_soft" data-part="sacrum" d="M ' + (c - 5) + ' ' + (hy - 12)
		+ ' Q ' + c + ' ' + (hy - 16) + ' ' + (c + 5) + ' ' + (hy - 12)
		+ ' L ' + (c + 3) + ' ' + (hy + 6) + ' Q ' + c + ' ' + (hy + 10) + ' ' + (c - 3) + ' ' + (hy + 6) + ' Z"></path>';
	for (var r = 0; r < 4; r++) {
		var ryy = sy + 28 + r * 9.5;
		var half = g.chestHalf * (1.0 - r * 0.07);
		for (var rs = -1; rs <= 1; rs += 2) {
			var rib = 'M ' + (c + rs * 3.5) + ' ' + ryy
				+ ' Q ' + (c + rs * (half + 4)) + ' ' + (ryy + 1) + ' ' + (c + rs * half * 0.78) + ' ' + (ryy + 11)
				+ ' Q ' + (c + rs * half * 0.4) + ' ' + (ryy + 15) + ' ' + (c + rs * 3.5) + ' ' + (ryy + 14);
			s += '<path class="health_bone_outline" d="' + rib + '" stroke-width="5.4" style="stroke-width:5.4"></path>';
			s += '<path class="health_bone_rib" d="' + rib + '"></path>';
		}
	}
	if (view === 'front') {
		s += '<rect class="health_bone" data-part="sternum" x="' + (c - 3.5) + '" y="' + (sy + 26)
			+ '" width="7" height="44" rx="3.2"></rect>';
	} else {
		for (var sc = -1; sc <= 1; sc += 2) {
			var scap = 'M ' + (c + sc * 10) + ' ' + (sy + 24)
				+ ' L ' + (c + sc * (g.chestHalf * 0.78)) + ' ' + (sy + 30)
				+ ' Q ' + (c + sc * (g.chestHalf * 0.82)) + ' ' + (sy + 52) + ' ' + (c + sc * 14) + ' ' + (sy + 66)
				+ ' Z';
			s += '<path class="health_bone" data-part="shoulder_blade_' + (sc < 0 ? 'left' : 'right') + '" d="' + scap + '"></path>';
		}
	}
	for (var a = -1; a <= 1; a += 2) {
		var shX = c + a * (g.shoulderHalf - 2), shY = sy + 10;
		var elX = c + a * g.elbowDx, elY = g.elbowY;
		var wrX = c + a * g.wristDx, wrY = g.wristY;
		var haX = c + a * g.handDx, haY = g.handY;
		s += healthBoneSegment(shX, shY, elX, elY, Math.max(4.2, g.upperArmW * 0.6));
		s += healthBoneSegment(elX, elY, wrX, wrY, Math.max(3.8, g.foreArmW * 0.6));
		s += '<circle class="health_bone" cx="' + shX + '" cy="' + shY + '" r="4.2"></circle>';
		s += '<circle class="health_bone" cx="' + elX + '" cy="' + elY + '" r="3.4"></circle>';
		s += '<circle class="health_bone" cx="' + wrX + '" cy="' + wrY + '" r="2.8"></circle>';
		s += '<ellipse class="health_bone" data-part="hand" cx="' + haX + '" cy="' + haY + '" rx="4.8" ry="6"></ellipse>';
		for (var f = -1; f <= 1; f++) {
			s += '<line class="health_bone_shaft" x1="' + (haX + f * 2.2) + '" y1="' + (haY + 4)
				+ '" x2="' + (haX + f * 2.6) + '" y2="' + (haY + 9.4)
				+ '" stroke-width="2.2" style="stroke-width:2.2" stroke-linecap="round"></line>';
		}
	}
	for (var l = -1; l <= 1; l += 2) {
		var hpX = c + l * g.hipDx, hpY = hy + 2;
		var knX = c + l * g.kneeDx, knY = g.kneeY;
		var anX = c + l * g.ankleDx, anY = g.ankleY;
		s += healthBoneSegment(hpX, hpY, knX, knY, Math.max(5.2, g.thighW * 0.58));
		s += healthBoneSegment(knX, knY, anX, anY, Math.max(4.4, g.shinW * 0.58));
		s += '<circle class="health_bone" cx="' + hpX + '" cy="' + hpY + '" r="4.2"></circle>';
		s += '<circle class="health_bone_soft" cx="' + knX + '" cy="' + knY + '" r="4.4"></circle>';
		s += '<circle class="health_bone" cx="' + anX + '" cy="' + anY + '" r="3.2"></circle>';
		s += '<ellipse class="health_bone" data-part="foot" cx="' + anX + '" cy="' + g.footY + '" rx="8.6" ry="4.8"></ellipse>';
		for (var t2 = -1; t2 <= 1; t2++) {
			s += '<circle class="health_bone" data-part="toe" cx="' + (anX + t2 * 4.2) + '" cy="' + (g.footY + 3.2) + '" r="1.4"></circle>';
		}
	}
	return s;
}

function healthFigure(p, view, clothing, gaze, layer) {
	view = (view === 'back') ? 'back' : 'front';
	layer = healthFigureLayer(layer);
	var g = healthGeom(p);
	var c = g.cx;
	var s = '';
	s += '<defs><filter id="health_blur" x="-60%" y="-60%" width="220%" height="220%">'
		+ '<feGaussianBlur stdDeviation="7"></feGaussianBlur></filter></defs>';
	// A soft shadow under the feet anchors the cartoon body to the stage.
	s += '<ellipse class="health_shadow" cx="' + c + '" cy="' + (g.footY + 8.5) + '" rx="' + Math.min(46, g.ankleDx + 18) + '" ry="5"></ellipse>';
	if (layer === 'skeleton') {
		s += healthSkeletonArt(g, view, gaze);
	} else {
	// limbs first, so the torso covers their roots
	s += healthLimb(c - g.shoulderHalf + 1.5, g.shoulderY + 8, c - g.elbowDx, g.elbowY, g.upperArmW * 2);
	s += healthLimb(c + g.shoulderHalf - 1.5, g.shoulderY + 8, c + g.elbowDx, g.elbowY, g.upperArmW * 2);
	s += healthLimb(c - g.elbowDx, g.elbowY, c - g.wristDx, g.wristY, g.foreArmW * 2);
	s += healthLimb(c + g.elbowDx, g.elbowY, c + g.wristDx, g.wristY, g.foreArmW * 2);
	s += healthLimb(c - g.hipDx, g.hipY + 4, c - g.kneeDx, g.kneeY, g.thighW * 2);
	s += healthLimb(c + g.hipDx, g.hipY + 4, c + g.kneeDx, g.kneeY, g.thighW * 2);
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
	s += '<ellipse class="health_figure" data-part="ear_left" cx="' + (c - g.headRx) + '" cy="' + (g.headCy + 3) + '" rx="4.5" ry="6"></ellipse>';
	s += '<ellipse class="health_figure" data-part="ear_right" cx="' + (c + g.headRx) + '" cy="' + (g.headCy + 3) + '" rx="4.5" ry="6"></ellipse>';
	s += '<path class="health_feature_line" d="M ' + (c - g.headRx + 0.5) + ' ' + (g.headCy + 1.5) + ' Q ' + (c - g.headRx - 2) + ' ' + (g.headCy + 3) + ' ' + (c - g.headRx + 0.5) + ' ' + (g.headCy + 5) + '"></path>';
	s += '<path class="health_feature_line" d="M ' + (c + g.headRx - 0.5) + ' ' + (g.headCy + 1.5) + ' Q ' + (c + g.headRx + 2) + ' ' + (g.headCy + 3) + ' ' + (c + g.headRx - 0.5) + ' ' + (g.headCy + 5) + '"></path>';
	s += hair.front;
	if (view === 'front') {
		s += healthEye(g, -1, c, gaze);
		s += healthEye(g, 1, c, gaze);
		// button nose: a small curve, not a stroke down the middle
		s += '<path class="health_feature_line" d="M ' + (c - 1.5) + ' ' + (g.headCy + 4.5) + ' Q ' + (c - 2.5) + ' ' + (g.headCy + 7.5) + ' ' + c + ' ' + (g.headCy + 7.5) + '"></path>';
		s += '<ellipse class="health_cheek" cx="' + (c - 13.5) + '" cy="' + (g.headCy + 5.5) + '" rx="5" ry="3.2"></ellipse>';
		s += '<ellipse class="health_cheek" cx="' + (c + 13.5) + '" cy="' + (g.headCy + 5.5) + '" rx="5" ry="3.2"></ellipse>';
		// a wide friendly smile
		s += '<path class="health_mouth" d="M ' + (c - 7) + ' ' + (g.headCy + 11) + ' Q ' + c + ' ' + (g.headCy + 16.5) + ' ' + (c + 7) + ' ' + (g.headCy + 11) + '"></path>';
	} else {
		s += '<path class="health_feature_line" d="M ' + c + ' ' + (g.shoulderY + 2) + ' L ' + c + ' ' + (g.hipY - 4) + '"></path>';
	}
	// chest and reproductive anatomy (front only), under the clothes
	s += healthBodyAnatomy(g, view);
	// hands and feet
	s += healthHand(c - g.handDx, g.handY, -1);
	s += healthHand(c + g.handDx, g.handY, 1);
	s += healthFoot(c - g.ankleDx, g.footY);
	s += healthFoot(c + g.ankleDx, g.footY);
	s += healthGarments(g, clothing, view);
	}
	// hit zones, big first and small last. The art is one group and the hit
	// ellipses another: a canvas backend paints the art group and leaves the
	// transparent SVG hits on top for hover, clicks and double-clicks.
	var hits = '';
	var anchors = healthZoneAnchors(g, view);
	for (var i = 0; i < healthZoneOrder.length; i++) {
		var z = healthZoneOrder[i];
		var a = anchors[z];
		if (!a) { continue; }
		hits += '<ellipse class="health_hit" data-zone="' + z + '" cx="' + a.cx + '" cy="' + a.cy + '" rx="' + a.rx + '" ry="' + a.ry + '"></ellipse>';
	}
	return '<g class="health_art">' + s + '</g><g class="health_hits">' + hits + '</g>';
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
	var view = (st.healthView === 'back') ? 'back' : 'front';
	var glow = (typeof st.healthGlowProvider === 'function')
		? st.healthGlowProvider(w)
		: $.grep(healthExperiences, function(e) { return !(e && e.historical); });
	var region = st.healthZoom ? healthDetailRegions[st.healthZoom] : null;
	st.healthOffView = 0;
	st.healthOffViewSide = '';
	if (region && region.art) {
		// A close-up: the same part, larger, with its finer parts. Glows and
		// appointment rings land on the finer part when they name one, and on
		// the first part of their body zone when they were recorded whole.
		svg.attr('viewBox', region.viewBox || '0 0 220 460');
		var look = svg[0] && svg[0].__healthBodyGaze;
		svg.html('<g class="health_art"><defs><filter id="health_blur" x="-60%" y="-60%" width="220%" height="220%">'
			+ '<feGaussianBlur stdDeviation="7"></feGaussianBlur></filter></defs>'
			+ region.art(view, profile, look) + '</g><g class="health_hits">'
			+ healthDetailHits(region, view, profile) + '</g>');
		var art = svg.find('.health_art');
		$.each(glow, function(i, e) {
			if (!e || !e.zone) { return; }
			var p = healthDetailPartFor(region, view, e.zone, e.part, profile);
			var k = healthKind[e.kind];
			if (!p || !k) { return; }
			var sev = parseFloat(e.severity) || 0.6;
			var base = Math.min(p.rx, p.ry);
			var r = Math.max(6, base * 1.2 + sev * 8);
			art.append('<circle class="health_glow" data-kind="' + e.kind + '" data-zone="' + e.zone
				+ '" cx="' + p.cx + '" cy="' + p.cy + '" r="' + r + '" fill="' + k.color
				+ '" filter="url(#health_blur)"></circle>');
		});
		var detailMarkers = {};
		$.each(healthAppointmentMarkers, function(i, m) {
			if (!m || !m.zone || !healthDetailPartFor(region, view, m.zone, '', profile)) { return; }
			detailMarkers[m.zone] = (detailMarkers[m.zone] || 0) + 1;
		});
		$.each(detailMarkers, function(zone, n) {
			var mp = healthDetailPartFor(region, view, zone, '', profile);
			if (!mp) { return; }
			var mr = Math.max(8, Math.min(mp.rx, mp.ry) * 1.25);
			art.append('<circle class="health_marker" cx="' + mp.cx + '" cy="' + mp.cy + '" r="' + mr + '"></circle>');
			if (n > 1) { art.append('<text class="health_marker_count" x="' + mp.cx + '" y="' + (mp.cy + 3) + '">' + n + '</text>'); }
		});
	} else {
		var g = healthGeom(profile);
		var anchors = healthZoneAnchors(g, st.healthView);
		svg.attr('viewBox', '0 0 220 460');
		svg.html(healthFigure(profile, st.healthView, healthClothing, undefined, st.healthLayer));
		var art = svg.find('.health_art');
		$.each(glow, function(i, e) {
			var a = anchors[e.zone];
			var k = healthKind[e.kind];
			if (!a || !k) { return; }
			var sev = parseFloat(e.severity) || 0.6;
			var base = Math.min(a.rx, a.ry);
			var r = Math.max(7, base * 1.2 + sev * 10);
			art.append('<circle class="health_glow" data-kind="' + e.kind + '" data-zone="' + e.zone
				+ '" cx="' + a.cx + '" cy="' + a.cy + '" r="' + r + '" fill="' + k.color
				+ '" filter="url(#health_blur)"></circle>');
		});
		// Some zones are drawn on one side only. Count the glows the other side
		// would show, so the hint can say why this figure is quiet.
		var offView = 0;
		var offSide = st.healthView === 'back' ? 'front' : 'back';
		var otherAnchors = healthZoneAnchors(g, offSide);
		$.each(glow, function(i, e) {
			if (!e || !e.zone || anchors[e.zone] || !healthKind[e.kind]) { return; }
			if (otherAnchors[e.zone]) { offView++; }
		});
		st.healthOffView = offView;
		st.healthOffViewSide = offSide;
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
			art.append('<circle class="health_marker" cx="' + ma.cx + '" cy="' + ma.cy + '" r="' + mr + '"></circle>');
			if (n > 1) { art.append('<text class="health_marker_count" x="' + ma.cx + '" y="' + (ma.cy + 3) + '">' + n + '</text>'); }
		});
	}
	if (typeof healthCanvasPaint === 'function') { healthCanvasPaint(svg[0]); }
	healthSceneApply(w);
	healthZoneHintRestore(w);
}

// The body's weather: the newest feeling (or body-map entry) picks one of the
// environments in health_environments.js. The stage's palette becomes CSS
// variables, the place's first pictures stand at its edges, and a house or a
// cave shows its window and lamp. With no feeling in the last two days the
// scene goes back to the plain stage Health already had (blank).
function healthSceneApply(win) {
	var w = healthWind(win);
	var el = healthSelect(w, '#health .health_scene');
	if (!el.length || !el[0]) { return; }
	var node = el[0];
	var now = parseInt(healthSelect(w, '#health').attr('data-now') || '0', 10) || Date.now();
	var sceneList = $.grep(healthExperiences || [], function(e) { return !(e && e.historical); });
	var scene = (typeof jawnHealthSceneFor === 'function')
		? jawnHealthSceneFor(healthFeelWeek, sceneList, now)
		: { fresh: false, mood: 'blank', environment: null };
	var env = scene && scene.fresh ? scene.environment : null;
	var vars = ['--env-sky', '--env-sky2', '--env-ground', '--env-ground2', '--env-accent'];
	if (!env) {
		el.attr('data-mood', 'calm').removeAttr('data-kind').removeAttr('data-particles').removeAttr('title').removeAttr('data-art');
		for (var v = 0; v < vars.length; v++) { node.style.removeProperty(vars[v]); }
		healthSelect(w, '#health .health_scene_art').attr('hidden', 'hidden').removeAttr('src');
		healthSelect(w, '#health .health_scene_orb, #health .health_scene_window, #health .health_scene_lamp, #health .health_scene_rug, #health .health_scene_prop').attr('hidden', 'hidden');
		return;
	}
	el.attr('data-mood', scene.mood || 'calm');
	el.attr('data-kind', env.kind || 'outdoors');
	el.attr('data-particles', env.particles || 'none');
	/* The person's own painted place: one 512x768 backdrop per feeling
	   under public/images/rooms/user/<mood>.webp. It replaces the synthetic
	   window, lamp, orb, rug and stand-in props when present; the gradient
	   stays as the fallback. The body outline always stands in front. */
	var sceneArt = healthSelect(w, '#health .health_scene_art');
	if (env.art) {
		sceneArt.attr('src', env.art).removeAttr('hidden');
		el.attr('data-art', '1');
	} else {
		sceneArt.attr('hidden', 'hidden').removeAttr('src');
		el.removeAttr('data-art');
	}
	var palette = {
		'--env-sky': env.sky, '--env-sky2': env.sky2 || env.sky,
		'--env-ground': env.ground, '--env-ground2': env.ground2 || env.ground,
		'--env-accent': env.accent
	};
	for (var name in palette) {
		if (/^#[0-9a-f]{6}$/i.test(palette[name] || '')) { node.style.setProperty(name, palette[name]); }
	}
	if (env.name) { el.attr('title', env.name); } else { el.removeAttr('title'); }
	var orb = healthSelect(w, '#health .health_scene_orb');
	if (env.kind === 'outdoors' && env.orb && env.orb !== 'none') { orb.removeAttr('hidden'); } else { orb.attr('hidden', 'hidden'); }
	var windowEl = healthSelect(w, '#health .health_scene_window');
	var lampEl = healthSelect(w, '#health .health_scene_lamp');
	if (env.kind === 'house') { windowEl.removeAttr('hidden'); } else { windowEl.attr('hidden', 'hidden'); }
	if (env.kind === 'house' || env.kind === 'cave') { lampEl.removeAttr('hidden'); } else { lampEl.attr('hidden', 'hidden'); }
	healthSelect(w, '#health .health_scene_rug').removeAttr('hidden');
	var left = healthSelect(w, '#health .health_scene_prop_left');
	var right = healthSelect(w, '#health .health_scene_prop_right');
	if (typeof jawnHealthEnvironmentPropUrl === 'function' && env.props && env.props.length) {
		left.attr('src', jawnHealthEnvironmentPropUrl(env.props[0])).removeAttr('hidden');
		right.attr('src', jawnHealthEnvironmentPropUrl(env.props[1] || env.props[0])).removeAttr('hidden');
	} else { left.attr('hidden', 'hidden'); right.attr('hidden', 'hidden'); }
}

// The words a feeling slug came from, in reading order, for the Now list.
function healthFeelingLabel(slug) {
	var words = String(slug || '').replace(/_/g, ' ').replace(/\s+/g, ' ').replace(/^\s+|\s+$/g, '');
	words = words.replace(/\b\w/g, function(ch) { return ch.toUpperCase(); });
	return healthT(words);
}

// The newest feelings in the same two-day window the stage's weather uses:
// one row per feeling, newest first. The body map keeps the physical ones;
// this list is what makes an emotional feeling visible in Now too.
function healthRecentFeelings(now) {
	var cutoff = (parseInt(now, 10) || Date.now()) - (2 * 24 * 60 * 60 * 1000);
	var seen = {};
	var out = [];
	for (var i = (healthFeelWeek || []).length - 1; i >= 0; i--) {
		var row = healthFeelWeek[i];
		if (!row || row[0] !== 'feel') { continue; }
		var ts = parseFloat(row[6]) || 0;
		if (!ts || ts < cutoff) { continue; }
		var kind = String(row[2] || '');
		if (!kind || seen[kind]) { continue; }
		seen[kind] = 1;
		out.push({
			kind: kind, zone: String(row[3] || ''),
			intensity: parseFloat(row[4]) || 0, polarity: parseFloat(row[5]) || 50, ts: ts
		});
		if (out.length >= 5) { break; }
	}
	return out;
}

function healthRenderNowFeelings(win) {
	var w = healthWind(win);
	var box = healthSelect(w, '#health_now_feelings');
	if (!box.length) { return; }
	var now = parseInt(healthSelect(w, '#health').attr('data-now') || '0', 10) || Date.now();
	var rows = healthRecentFeelings(now);
	if (!rows.length) {
		box.html('<div class="health_note">' + healthT('Nothing in the last two days.') + '</div>');
		return;
	}
	var html = '';
	for (var i = 0; i < rows.length; i++) {
		var r = rows[i];
		var when = '';
		try { when = new Date(r.ts).toLocaleString(); } catch (err) {}
		var where = (r.zone && r.zone !== 'none') ? healthZoneLabel(r.zone) : '';
		var tone = r.polarity >= 60 ? ' health_feel_positive' : (r.polarity <= 40 ? ' health_feel_negative' : '');
		var linked = healthFeelingActions[r.kind] || [];
		var linkedNames = [];
		for (var li = 0; li < linked.length; li++) {
			if (linked[li] && linked[li].name) { linkedNames.push(linked[li].name); }
		}
		html += '<div class="health_row"><span class="health_dot' + tone + '"></span>'
			+ '<span>' + healthEsc(healthFeelingLabel(r.kind)) + '</span>'
			+ (where ? '<span class="health_time">' + healthEsc(where) + '</span>' : '')
			+ (linkedNames.length ? '<span class="health_time">' + healthT('Linked') + ': ' + healthEsc(linkedNames.join(', ')) + '</span>' : '')
			+ '<span class="health_time">' + healthEsc(when) + '</span></div>';
	}
	box.html(html);
}

function healthZoneLabel(zone) {
	var words = String(zone || '').replace(/_/g, ' ');
	words = words.replace(/\b\w/g, function(ch) { return ch.toUpperCase(); });
	return healthT(words);
}

// The finer part names, gathered from every region once, so a stored experience
// can be read back as "Index finger" rather than only "Finger left".
var healthPartLabelMap = null;
function healthPartLabel(id) {
	if (!id) { return ''; }
	if (!healthPartLabelMap) {
		healthPartLabelMap = {};
		for (var rid in healthDetailRegions) {
			var parts = (healthDetailRegions[rid] && healthDetailRegions[rid].parts) || [];
			for (var i = 0; i < parts.length; i++) {
				if (parts[i] && parts[i].id && !healthPartLabelMap[parts[i].id]) {
					healthPartLabelMap[parts[i].id] = parts[i].label;
				}
			}
		}
	}
	return healthPartLabelMap[id] ? healthT(healthPartLabelMap[id]) : '';
}

// What a row calls the place: the finer part when one was tapped, otherwise
// the body zone. The side is written only when the part name does not carry it.
function healthExperienceWhere(e) {
	var part = healthPartLabel(e && e.part);
	if (!part) { return healthZoneLabel(e && e.zone); }
	var side = /_left$/.test(e.zone || '') ? healthT('left')
		: (/_right$/.test(e.zone || '') ? healthT('right') : '');
	return side ? part + ' (' + side + ')' : part;
}

// The descriptor a shelf row carries, looked up across every part and zone.
function healthSymptomLabel(id) {
	if (!id) { return ''; }
	var maps = [healthZoneSymptoms.zones, healthZoneSymptoms.parts];
	for (var m = 0; m < maps.length; m++) {
		var map = maps[m] || {};
		for (var key in map) {
			var rows = map[key];
			if (!$.isArray(rows)) { continue; }
			for (var i = 0; i < rows.length; i++) {
				if (rows[i] && rows[i].id === id) { return healthT(rows[i].label); }
			}
		}
	}
	return healthT(String(id).replace(/_/g, ' '));
}

// "seen", "felt" and "worried" are the neutral words for how a person knows.
function healthEvidenceLabel(value) {
	if (value === 'sign') { return healthT('seen'); }
	if (value === 'sensation') { return healthT('felt'); }
	if (value === 'worry') { return healthT('worried'); }
	return '';
}

function healthRow(e, index) {
	var k = healthKind[e.kind] || { label: e.kind, color: '#888' };
	var label = e.custom ? healthEsc(e.custom) : (e.symptom ? healthSymptomLabel(e.symptom) : healthT(k.label));
	var how = healthEvidenceLabel(e.evidence);
	return '<div class="health_row"><span class="health_dot" style="background-color:' + k.color + '"></span>'
		+ '<span>' + label + '</span>'
		+ (how ? '<span class="health_zone_tag">' + how + '</span>' : '')
		+ '<span class="health_time">' + healthExperienceWhere(e) + '</span>'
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
	var nowRows = $.grep(healthExperiences || [], function(e) { return !(e && e.historical); });
	if (!nowRows.length) {
		list.html('<div class="health_note">' + healthT('Nothing recorded. Use Designate to add what you feel.') + '</div>');
	} else {
		var html = '';
		$.each(healthExperiences, function(i, e) {
			if (e && e.historical) { return; }
			html += healthRow(e, i);
		});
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

// ---- the symptom shelf -----------------------------------------------------
// The descriptors one part offers: the close-up's own rows first, then its
// zone's. The server already puts the general shelf in both lists, so a plain
// merge with a seen set is enough.
function healthSymptomCandidates(zone, part) {
	var out = [], seen = {};
	var add = function(list) {
		if (!$.isArray(list)) { return; }
		for (var i = 0; i < list.length; i++) {
			var row = list[i];
			if (!row || !row.id || seen[row.id] || !healthKind[row.kind]) { continue; }
			seen[row.id] = 1;
			out.push(row);
		}
	};
	if (part) { add(healthZoneSymptoms.parts[part]); }
	if (zone) { add(healthZoneSymptoms.zones[zone]); }
	return out;
}

function healthSymptomOpen(win, zone, part, label) {
	var w = healthWind(win);
	var st = healthState(w) || healthScratchState();
	st.healthSymptomZone = zone || '';
	st.healthSymptomPart = part || '';
	st.healthSymptomEvidence = 'unknown';
	st.healthSymptomPattern = '';
	st.healthSymptomOnset = 'now';
	st.healthSymptomCare = '';
	st.healthSymptomCustom = '';
	st.healthSymptomCustomKind = healthKind[st.healthDraftKind] ? st.healthDraftKind : 'pain';
	st.healthSymptomOpen = true;
	healthSymptomRender(w);
	var box = healthSelect(w, '#health_symptom_picker');
	if (box.length) { box.attr('data-label', label || ''); }
}

function healthSymptomClose(win) {
	var w = healthWind(win);
	var st = healthState(w) || healthScratchState();
	st.healthSymptomOpen = false;
	healthSymptomRender(w);
}

function healthSymptomChip(label, attr, value, on) {
	return '<button type="button" class="health_chip' + (on ? ' health_chip_on' : '') + '" '
		+ attr + '="' + value + '">' + healthT(label) + '</button>';
}

function healthSymptomRender(win) {
	var w = healthWind(win);
	var box = healthSelect(w, '#health_symptom_picker');
	if (!w.length || !box.length) { return; }
	var st = healthState(w) || healthScratchState();
	if (!st.healthSymptomOpen) { box.attr('hidden', 'hidden').empty(); return; }
	var zone = st.healthSymptomZone || '';
	var part = st.healthSymptomPart || '';
	var title = part ? healthPartLabel(part) : healthZoneLabel(zone);
	if (!title) { title = box.attr('data-label') || ''; }
	var rows = healthSymptomCandidates(zone, part);
	var html = '<div class="health_symptom_title">' + jawnosT('What is it like?') + (title ? ' \u2014 ' + title : '') + '</div>';
	if (rows.length) {
		html += '<div class="health_symptom_rows">';
		for (var i = 0; i < rows.length; i++) {
			var promoted = rows[i].promoted
				? ' data-promoted="1" title="' + jawnosT('From your own words') + '"' : '';
			html += '<button type="button" class="health_symptom_row" data-symptom="' + rows[i].id
				+ '" data-symptom-kind="' + rows[i].kind + '"' + promoted + '>'
				+ (rows[i].promoted ? '\u2726 ' : '') + healthT(rows[i].label) + '</button>';
		}
		html += '</div>';
	} else {
		// A zone with no map is never a dead end: the custom row below still writes.
		html += '<div class="health_note">' + healthT('No list for this part. Use something else below.') + '</div>';
	}
	html += '<div class="health_symptom_custom">'
		+ '<label class="health_symptom_label" for="health_symptom_custom">' + jawnosT('Something else') + '</label>'
		+ '<div class="health_symptom_custom_row">'
		+ '<input id="health_symptom_custom" class="health_symptom_custom_input" type="text" maxlength="80" '
		+ 'placeholder="' + jawnosT('in your own words') + '" value="' + healthEsc(st.healthSymptomCustom || '') + '">'
		+ '<select id="health_symptom_custom_kind" class="health_symptom_custom_kind" aria-label="' + jawnosT('Kind') + '">';
	for (var k = 0; k < healthKindOrder.length; k++) {
		var kk = healthKindOrder[k];
		if (!healthKind[kk]) { continue; }
		html += '<option value="' + kk + '"' + (kk === st.healthSymptomCustomKind ? ' selected' : '') + '>'
			+ healthT(healthKind[kk].label) + '</option>';
	}
	html += '</select>'
		+ '<button type="button" class="health_action" data-symptom-add="1">' + jawnosT('Add') + '</button>'
		+ '</div></div>';
	html += '<div class="health_symptom_more">';
	html += '<div class="health_symptom_label">' + jawnosT('How do you know?') + '</div>';
	html += healthSymptomChip(jawnosT('I can see it'), 'data-symptom-evidence', 'sign', st.healthSymptomEvidence === 'sign');
	html += healthSymptomChip(jawnosT('I feel it'), 'data-symptom-evidence', 'sensation', st.healthSymptomEvidence === 'sensation');
	html += healthSymptomChip(jawnosT('I am worried'), 'data-symptom-evidence', 'worry', st.healthSymptomEvidence === 'worry');
	html += '<div class="health_symptom_label">' + jawnosT('How often?') + '</div>';
	html += healthSymptomChip(jawnosT('All the time'), 'data-symptom-pattern', 'constant', st.healthSymptomPattern === 'constant');
	html += healthSymptomChip(jawnosT('Comes and goes'), 'data-symptom-pattern', 'intermittent', st.healthSymptomPattern === 'intermittent');
	html += healthSymptomChip(jawnosT('Once'), 'data-symptom-pattern', 'once', st.healthSymptomPattern === 'once');
	html += '<div class="health_symptom_label">' + jawnosT('When did it start?') + '</div>';
	html += healthSymptomChip(jawnosT('Just now'), 'data-symptom-onset', 'now', st.healthSymptomOnset === 'now');
	html += healthSymptomChip(jawnosT('Today'), 'data-symptom-onset', 'today', st.healthSymptomOnset === 'today');
	html += healthSymptomChip(jawnosT('A few days'), 'data-symptom-onset', 'days', st.healthSymptomOnset === 'days');
	html += healthSymptomChip(jawnosT('Weeks'), 'data-symptom-onset', 'weeks', st.healthSymptomOnset === 'weeks');
	html += '<div class="health_symptom_label">' + jawnosT('Care') + '</div>';
	html += healthSymptomChip(jawnosT('Get this checked'), 'data-symptom-care', 'check', st.healthSymptomCare === 'check');
	html += '</div>';
	html += '<div class="health_actions"><button type="button" class="health_action health_clear" data-symptom-close="1">'
		+ jawnosT('Cancel') + '</button></div>';
	box.html(html).removeAttr('hidden');
}

// Push one chosen descriptor with the qualifiers the person already set. The
// custom row uses the same path, so a descriptor outside the shelf keeps its
// words and still glows as the family the person picked.
function healthSymptomPush(win, symptom, kind, custom) {
	var w = healthWind(win);
	var st = healthState(w) || healthScratchState();
	var zone = st.healthSymptomZone || '';
	var part = st.healthSymptomPart || '';
	if (!zone || !healthKind[kind] || (!symptom && !custom)) { return; }
	var uuid = 'e' + Date.now() + Math.floor(Math.random() * 1000000);
	var entry = { uuid: uuid, zone: zone, kind: kind, severity: 0.6, ts: Date.now() };
	if (symptom) { entry.symptom = symptom; }
	if (custom) { entry.custom = custom; }
	if (part) { entry.part = part; }
	entry.evidence = st.healthSymptomEvidence || 'unknown';
	if (st.healthSymptomPattern) { entry.pattern = st.healthSymptomPattern; }
	if (st.healthSymptomOnset) { entry.onset = st.healthSymptomOnset; }
	if (st.healthSymptomCare) { entry.care = st.healthSymptomCare; }
	healthExperiences.push(entry);
	st.healthSymptomOpen = false;
	st.healthSymptomCustom = '';
	healthSymptomRender(w);
	healthDrawFigure(w);
	healthRenderNow(w);
	healthSave({ start_uuid: uuid }, w);
}

function healthSymptomRecord(win, symptom, kind) {
	healthSymptomPush(win, symptom, kind, '');
}

function healthSymptomRecordCustom(win) {
	var w = healthWind(win);
	var st = healthState(w) || healthScratchState();
	var input = healthSelect(w, '#health_symptom_custom');
	var pick = healthSelect(w, '#health_symptom_custom_kind');
	var words = (input.length ? input.val() : st.healthSymptomCustom) || '';
	words = String(words).replace(/^\s+|\s+$/g, '').slice(0, 80);
	if (!words) { if (input.length) { input.focus(); } return; }
	st.healthSymptomCustom = words;
	st.healthSymptomCustomKind = (pick.length ? pick.val() : st.healthSymptomCustomKind) || 'pain';
	healthSymptomPush(w, '', st.healthSymptomCustomKind, words);
}

// ---- the check-in conversation --------------------------------------------
// One question at a time, built by the server from what is still on the record
// and what has recurred. A skip only advances; an answer posts the question's
// own everyday phrase back through the same wellness route.
function healthCheckinCurrent(st) {
	if (!st || !$.isArray(healthCheckin)) { return null; }
	var at = parseInt(st.healthFeelTurn, 10) || 0;
	while (at < healthCheckin.length) {
		var q = healthCheckin[at];
		if (q && q.id && !(st.healthFeelAsked && st.healthFeelAsked[q.id])) { return q; }
		at++;
	}
	st.healthFeelTurn = at;
	return null;
}

function healthRenderFeelThread(win) {
	var w = healthWind(win);
	if (!w.length) { return; }
	var box = healthSelect(w, '#health_feel_thread');
	if (!box.length) { return; }
	var st = healthState(w) || healthScratchState();
	var turns = $.isArray(st.healthFeelTurns) ? st.healthFeelTurns : [];
	// The check-in belongs to Now. A follow-up the person asked elsewhere still
	// shows, because the input now sits below the thread.
	var onNow = st.healthPill === 'now';
	var q = (!st.healthFeelPrivacy && (onNow || turns.length)) ? healthCheckinCurrent(st) : null;
	var tools = healthSelect(w, '#health_feel_tools');
	var has = turns.length > 0 || !!q || !!st.healthFeelPrivacy;
	if (tools.length) {
		if (has) { tools.removeAttr('hidden'); } else { tools.attr('hidden', 'hidden'); }
	}
	var toggle = healthSelect(w, '#health_feel_hide');
	if (toggle.length) {
		toggle.text(st.healthFeelHidden ? healthT('Show conversation') : healthT('Hide conversation'));
	}
	if (!onNow && !turns.length) {
		box.attr('hidden', 'hidden').empty();
		return;
	}
	if (st.healthFeelHidden) {
		box.attr('hidden', 'hidden').empty();
		return;
	}
	var html = '';
	for (var i = 0; i < turns.length; i++) {
		var t = turns[i] || {};
		html += '<div class="health_feel_turn' + (t.role === 'person' ? ' health_feel_person' : '') + '">'
			+ healthEsc(t.text || '') + '</div>';
	}
	if (q) {
		html += '<div class="health_feel_turn">' + healthEsc(q.question || '') + '</div>';
		html += '<div class="health_feel_answers">';
		var opts = $.isArray(q.options) ? q.options : [];
		for (var o = 0; o < opts.length; o++) {
			html += '<button type="button" class="health_chip" data-checkin-answer="'
				+ opts[o].answer + '">' + healthEsc(opts[o].label || opts[o].answer) + '</button>';
		}
		html += '<button type="button" class="health_chip" data-checkin-answer="skip">'
			+ jawnosT('Not now') + '</button>';
		html += '</div>';
	}
	if (st.healthFeelPrivacy) {
		html += '<div class="health_feel_answers">'
			+ '<button type="button" class="health_chip" data-privacy-answer="private">'
			+ jawnosT('Keep private') + '</button>'
			+ '<button type="button" class="health_chip" data-privacy-answer="public">'
			+ jawnosT('Visible as usual') + '</button></div>';
	}
	if (html) { box.html(html).removeAttr('hidden'); }
	else { box.attr('hidden', 'hidden').empty(); }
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
			+ '<span>' + (e.custom ? healthEsc(e.custom) : (e.symptom ? healthSymptomLabel(e.symptom) : healthT(k.label))) + '</span>'
			+ '<span class="health_time">' + healthExperienceWhere(e) + '</span>'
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

function healthSyncLayerChips(win) {
	var w = healthWind(win);
	var st = healthState(w) || healthScratchState();
	var layer = healthFigureLayer(st.healthLayer);
	healthSelect(w, '#health [data-layer]').removeClass('health_chip_on')
		.filter('[data-layer="' + layer + '"]').addClass('health_chip_on');
}

// A few torso and face zones are drawn on one side only: the belly is on the
// front, the back muscles on the back. When a newly recorded feeling lands on
// the other side, follow it, so the body shows the spot instead of a figure
// with nothing lit.
function healthZoneViewSide(zone) {
	zone = String(zone || '');
	if (zone === 'upper_back' || zone === 'lower_back' || zone === 'buttocks') { return 'back'; }
	if (zone === 'stomach' || zone === 'abdomen' || zone === 'face' || zone === 'jaw' || zone === 'throat' || zone === 'chest') { return 'front'; }
	return '';
}

function healthEnsureViewForZone(win, zone) {
	var w = healthWind(win);
	if (!w.length) { return false; }
	var st = healthState(w) || healthScratchState();
	var side = healthZoneViewSide(zone);
	if (!side || st.healthView === side) { return false; }
	st.healthView = side;
	healthRememberChoice('jawnos_health_view', side);
	healthSyncViewChips(w);
	if (st.healthZoom) {
		var region = healthDetailRegions[st.healthZoom];
		var profile = healthProfile(w);
		if (!region || !healthDetailPartFor(region, side, zone, '', profile)) { st.healthZoom = ''; }
		else { st.healthZoom = healthZoomRegionForView(st.healthZoom, side); }
		healthZoomSync(w);
	}
	healthDrawFigure(w);
	healthRenderNow(w);
	return true;
}

// The two torso halves are separate close-ups; the Front/Back chips switch
// between them, while every other part is one drawing whose surface changes.
function healthZoomRegionForView(regionId, view) {
	if (regionId === 'torso_front' && view === 'back') { return 'torso_back'; }
	if (regionId === 'torso_back' && view !== 'back') { return 'torso_front'; }
	return regionId;
}

function healthZoomPickerInit(win) {
	var sel = healthSelect(win, '#health_zoom_pick');
	if (!sel.length || sel.data('health_built')) { return; }
	var group = function(label, order) {
		var out = '<optgroup label="' + healthT(label) + '">';
		for (var i = 0; i < order.length; i++) {
			var r = healthDetailRegions[order[i]];
			if (r) { out += '<option value="' + order[i] + '">' + healthT(r.label) + '</option>'; }
		}
		return out + '</optgroup>';
	};
	var html = '<option value="">' + healthT('Whole body') + '</option>';
	html += group('Close-ups', healthDetailOrder);
	html += group('Deeper close-ups', healthDetailDeepOrder);
	html += group('Inside the body', healthDetailInsideOrder);
	sel.html(html).data('health_built', 1);
}

// Put the stage hint back to what the current zoom means. A hover replaces it
// with the part under the pointer; leaving the part restores this.
function healthZoneHintRestore(win) {
	var w = healthWind(win);
	var st = healthState(w) || healthScratchState();
	var hint = healthSelect(w, '#health_zone_hint');
	if (!hint.length) { return; }
	if (st.healthZoom && healthDetailRegions[st.healthZoom]) {
		hint.text(healthT(healthDetailRegions[st.healthZoom].label));
	} else if (st.healthOffView > 0) {
		hint.text(healthT(st.healthOffViewSide === 'back'
			? 'Feelings on the back - press Back'
			: 'Feelings on the front - press Front'));
	} else {
		hint.text(healthT('Pick a part to zoom in'));
	}
}

function healthZoomSync(win) {
	var w = healthWind(win);
	var st = healthState(w) || healthScratchState();
	if (st.healthZoom && !healthDetailRegions[st.healthZoom]) { st.healthZoom = ''; }
	var sel = healthSelect(w, '#health_zoom_pick');
	if (sel.length) { sel.val(st.healthZoom || ''); }
	var back = healthSelect(w, '#health_zoom_back');
	if (back.length) {
		if (st.healthZoom) { back.removeAttr('hidden'); }
		else { back.attr('hidden', 'hidden'); }
	}
	healthZoneHintRestore(w);
}

function healthZoomTo(regionId, win) {
	var w = healthWind(win);
	if (!w.length) { return; }
	var st = healthState(w) || healthScratchState();
	if (!regionId || !healthDetailRegions[regionId]) { regionId = ''; }
	st.healthZoom = regionId;
	st.healthSymptomOpen = false;
	healthSymptomRender(w);
	if (regionId === 'torso_front') { st.healthView = 'front'; }
	if (regionId === 'torso_back') { st.healthView = 'back'; }
	healthZoomPickerInit(w);
	healthSyncViewChips(w);
	healthZoomSync(w);
	healthDrawFigure(w);
}

// One step out: a deep close-up returns to its parent (the head), and a main
// close-up returns to the whole body. The picker's Whole body goes all the way
// out in one move.
function healthZoomUp(win) {
	var w = healthWind(win);
	var st = healthState(w) || healthScratchState();
	var r = st.healthZoom ? healthDetailRegions[st.healthZoom] : null;
	healthZoomTo(r && r.parent ? r.parent : '', w);
}

// The pad that belongs in a character's first place. It is drawn here rather
// than shipped as a picture so it can take the place's own palette, and it is
// sized against the drawn character: the stage sets a hard ceiling of twice
// his width and height, and each kind stays comfortably inside it.
function healthGuidePadColor(env, key, fallback) {
	var value = env && env[key];
	return (typeof value === 'string' && /^#[0-9a-f]{6}$/i.test(value)) ? value : fallback;
}

function healthGuidePadSvg(kind, env) {
	var accent = healthGuidePadColor(env, 'accent', '#ffe9a6');
	var wood = healthGuidePadColor(env, 'ground2', '#6d4728');
	var light = healthGuidePadColor(env, 'ground', '#9c6d3f');
	var sky = healthGuidePadColor(env, 'sky', '#35558a');
	var sky2 = healthGuidePadColor(env, 'sky2', '#122245');
	var ink = '#2a2118';
	if (kind === 'chair') {
		return '<svg viewBox="0 0 200 180" role="presentation" xmlns="http://www.w3.org/2000/svg">'
			+ '<rect x="42" y="24" width="116" height="78" rx="12" fill="' + wood + '" stroke="' + ink + '" stroke-width="3"/>'
			+ '<rect x="48" y="34" width="104" height="52" rx="8" fill="' + light + '" opacity="0.55"/>'
			+ '<rect x="46" y="86" width="108" height="26" rx="9" fill="' + accent + '" stroke="' + ink + '" stroke-width="3"/>'
			+ '<rect x="34" y="108" width="132" height="18" rx="7" fill="' + light + '" stroke="' + ink + '" stroke-width="3"/>'
			+ '<rect x="44" y="124" width="12" height="44" rx="4" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<rect x="144" y="124" width="12" height="44" rx="4" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<path d="M 34 110 Q 26 118 32 128 L 44 126" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<path d="M 166 110 Q 174 118 168 128 L 156 126" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '</svg>';
	}
	if (kind === 'table') {
		return '<svg viewBox="0 0 220 150" role="presentation" xmlns="http://www.w3.org/2000/svg">'
			+ '<rect x="18" y="48" width="184" height="18" rx="8" fill="' + light + '" stroke="' + ink + '" stroke-width="3"/>'
			+ '<rect x="18" y="64" width="184" height="9" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<rect x="34" y="72" width="12" height="64" rx="4" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<rect x="174" y="72" width="12" height="64" rx="4" fill="' + wood + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<rect x="46" y="86" width="128" height="8" rx="3" fill="' + wood + '" opacity="0.7"/>'
			+ '<rect x="132" y="26" width="28" height="22" rx="4" fill="' + accent + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<path d="M 160 32 Q 172 34 168 44 Q 164 50 158 46" fill="none" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '<path d="M 56 42 Q 62 24 72 42 M 68 42 Q 74 28 82 42" fill="none" stroke="#5aa832" stroke-width="2.4" stroke-linecap="round"/>'
			+ '<rect x="52" y="40" width="36" height="10" rx="3" fill="' + wood + '" stroke="' + ink + '" stroke-width="2"/>'
			+ '</svg>';
	}
	if (kind === 'window') {
		return '<svg viewBox="0 0 180 200" role="presentation" xmlns="http://www.w3.org/2000/svg">'
			+ '<rect x="26" y="16" width="128" height="148" rx="9" fill="' + wood + '" stroke="' + ink + '" stroke-width="3"/>'
			+ '<rect x="38" y="28" width="104" height="124" fill="' + sky2 + '"/>'
			+ '<rect x="38" y="28" width="104" height="124" fill="url(#health_pad_sky)"/>'
			+ '<defs><linearGradient id="health_pad_sky" x1="0" y1="0" x2="0" y2="1">'
			+ '<stop offset="0" stop-color="' + sky2 + '"/><stop offset="1" stop-color="' + sky + '"/>'
			+ '</linearGradient></defs>'
			+ '<circle cx="120" cy="54" r="12" fill="' + accent + '"/>'
			+ '<path d="M 38 130 Q 66 112 90 128 Q 114 142 142 122 L 142 152 L 38 152 Z" fill="' + light + '" opacity="0.55"/>'
			+ '<rect x="87" y="28" width="6" height="124" fill="' + wood + '" stroke="' + ink + '" stroke-width="1.6"/>'
			+ '<rect x="38" y="86" width="104" height="6" fill="' + wood + '" stroke="' + ink + '" stroke-width="1.6"/>'
			+ '<rect x="16" y="158" width="148" height="12" rx="5" fill="' + light + '" stroke="' + ink + '" stroke-width="2.4"/>'
			+ '</svg>';
	}
	return '';
}

function healthGuidePadApply(w, env, index) {
	var room = healthSelect(w, '#health_guide_room');
	var pad = healthSelect(w, '#health_guide_pad');
	if (!room.length || !room[0] || !pad.length) { return; }
	var on = room.attr('data-guide-pad') === '1';
	var roomHeight = room.height() || 0;
	var charH = roomHeight * 0.88;
	var charW = charH * (200 / 240);
	/* The ceiling is the character's own box, doubled. The stage keeps it as
	   CSS variables so the rule is visible in the stylesheet too. */
	room[0].style.setProperty('--guide-pad-max-w', Math.round(charW * 2) + 'px');
	room[0].style.setProperty('--guide-pad-max-h', Math.round(charH * 2) + 'px');
	if (!on || index !== 0 || !env || !env.pad || charH < 24) {
		pad.attr('hidden', 'hidden').empty();
		return;
	}
	var dims = { chair: [0.86, 0.92], table: [1.35, 0.62], window: [1.12, 1.0] }[env.pad];
	if (!dims) { pad.attr('hidden', 'hidden').empty(); return; }
	var width = Math.min(charW * dims[0], charW * 2);
	var height = Math.min(charH * dims[1], charH * 2);
	pad.removeAttr('hidden');
	pad.toggleClass('is_window', env.pad === 'window');
	pad.css({ width: Math.round(width) + 'px', height: Math.round(height) + 'px' });
	pad.html(healthGuidePadSvg(env.pad, env));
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
	var id = healthSelect(w, '#health_guide_room_face').attr('data-character')
		|| healthSelect(w, '#health_guide_room_face svg').attr('data-character')
		|| healthSelect(w, '#health_guide_character').val() || 'jawn';
	if (id === 'shuffle') { id = 'jawn'; }
	var day = (typeof thejawnFaceDayIndex === 'function')
		? thejawnFaceDayIndex()
		: Math.floor(Date.UTC(new Date().getFullYear(), new Date().getMonth(), new Date().getDate()) / 86400000);
	var cast = (typeof window !== 'undefined' && window.JawnCharacterEnvironments)
		? (window.JawnCharacterEnvironments[id] || window.JawnCharacterEnvironments.jawn) : null;
	var count = (cast && cast.environments && cast.environments.length) ? cast.environments.length : 3;
	var st = healthState(w) || healthScratchState();
	var padOn = room.attr('data-guide-pad') === '1';
	var index = (st.healthGuidePlaceId === id && st.healthGuidePlaceIndex >= 0)
		? st.healthGuidePlaceIndex % count
		: Math.abs(Math.floor(day)) % count;
	/* The pad belongs to the first place, so switching it on puts the stage
	   there unless the person is stepping with Next place. */
	if (padOn && !advance) { index = 0; }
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
	/* The painted place: one 512x768 backdrop per environment under
	   public/images/rooms/guide/<character>/<id>.webp. When it is present
	   it replaces the synthetic window, lamp, rug and stand-in props; the
	   CSS palette below stays as the fallback while it loads or if it is
	   missing. The pad and the character still sit on top. */
	var artEl = healthSelect(w, '#health_guide_room .health_guide_room_art');
	if (env.art) {
		artEl.attr('src', env.art).removeAttr('hidden');
		room.attr('data-art', '1');
	} else {
		artEl.attr('hidden', 'hidden').removeAttr('src');
		room.removeAttr('data-art');
	}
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
	healthGuidePadApply(w, env, index);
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
	st.healthSymptomOpen = false;
	healthSymptomRender(w);
	healthRenderFeelThread(w);
	healthRememberChoice('jawnos_health_pill', pill);
	healthSelect(w, '#health .health_pill').removeClass('health_pill_on')
		.filter('[data-pill="' + pill + '"]').addClass('health_pill_on');
	healthSelect(w, '#health_now, #health_history, #health_designate, #health_wardrobe, #health_appointments, #health_mood, #health_guide').attr('hidden', 'hidden');
	healthSelect(w, '#health_' + pill).removeAttr('hidden');
	// The Guide pill's stage is the character's place for the day, not the
	// body outline: the figure rests (hidden, not un-drawn, so its geometry
	// survives) and the large face stands in its environment instead.
	var guideStage = (pill === 'guide');
	healthSelect(w, '#health_body, #health_body_canvas, #health .health_scene, #health .health_view_chips, #health_zone_hint, #health_zoom_back').css('visibility', guideStage ? 'hidden' : '');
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
			// A third use promotes the phrase into the shelf; refetch so the
			// picker and the rest of the page carry its new id.
			if (r.promoted) { healthFetch(w); return; }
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

// The three automatic reads are one Sources group. A tick writes the whole
// saved list in one call, so turning one source off never touches another; the
// reply is the normalised list, and the group is redrawn from it. The explicit
// "record that I feel ..." command is still a direct write either way.
$(document).on('change', '#health_guide_feel, #health_voice_feel, #health_coding_feel', function() {
	var win = healthWindowFor(this);
	var picked = [];
	healthSelect(win, '.health_feel_source').each(function() {
		if ($(this).is(':checked')) { picked.push($(this).val()); }
	});
	healthWellnessPost({ op: 'feel_sources', sources: JSON.stringify(picked) }, function(r) {
		if (!r || !r.ok || !$.isArray(r.sources)) { return; }
		var saved = {};
		for (var i = 0; i < r.sources.length; i++) { saved[r.sources[i]] = 1; }
		healthSelect(win, '.health_feel_source').each(function() {
			$(this).prop('checked', !!saved[$(this).val()]);
		});
	}, win);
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

// The Guide's clothes can follow the weather. House-wide; this tab updates
// the shell's switch and asks persona_face.js for the new garment at once.
$(document).on('change', '#health_guide_weather_clothes', function() {
	var on = $(this).is(':checked');
	healthWellnessPost({ op: 'guide_weather_clothes', value: on ? 'on' : 'off' }, function(r) {
		var value = (r && r.value === 'on') || (on && (!r || r.ok));
		window.jawnos_guide_weather = value ? 1 : 0;
		if (typeof thejawnWeatherLoad === 'function') { thejawnWeatherLoad(true); }
	}, healthWindowFor(this));
});

// A pad in each character's first place. House-wide; this tab resets the
// stage to that place so the pad is visible as soon as the switch is on.
$(document).on('change', '#health_guide_env_pad', function() {
	var on = $(this).is(':checked');
	var win = healthWindowFor(this);
	healthWellnessPost({ op: 'guide_env_pad', value: on ? 'on' : 'off' }, function(r) {
		var value = (r && r.value === 'on') || (on && (!r || r.ok));
		var w = healthWind(win);
		healthSelect(w, '#health_guide_room').attr('data-guide-pad', value ? '1' : '0');
		var st = healthState(w);
		if (st) { st.healthGuidePlaceId = ''; st.healthGuidePlaceIndex = -1; }
		healthGuideStageEnvironment(win);
	}, win);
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
	var followApp = (typeof thejawnCompanionFollowApp === 'function');
	var compSvg = companion.length ? companion.find('svg').first()[0] : null;
	/* The character style (Cartoon or Semi-realistic) is part of what is on
	   the glass: changing it re-renders the same character, so the same-id
	   shortcut below must not skip the swap. */
	var styleNow = (r.style && typeof r.style === 'string') ? r.style : '';
	var prevStyle = healthSelect(win, '#health_guide_face, #health_guide_room_face').first().attr('data-character-style') || 'cartoon';
	var styleChanged = !!(styleNow && styleNow !== prevStyle);
	var compStyle = companion.attr('data-character-style') || 'cartoon';
	var compStyleChanged = !!(styleNow && styleNow !== compStyle);
	if (companion.length) {
		companion.attr('data-character-choice', r.value || '');
		companion.attr('data-shuffle-minutes', minutesNow);
		if (styleNow) { companion.attr('data-character-style', styleNow); }
	}
	healthSelect(win, '#health_guide_face, #health_guide_room_face').attr('data-shuffle-minutes', minutesNow);
	if (styleNow) { healthSelect(win, '#health_guide_face, #health_guide_room_face').attr('data-character-style', styleNow); }
	var styleNote = healthSelect(win, '#health_guide_style_note');
	if (styleNow === 'semi-realistic') { styleNote.removeAttr('hidden'); }
	else if (styleNow) { styleNote.attr('hidden', 'hidden'); }
	if (r.id) { healthSelect(win, '#health_guide_room_face').attr('data-character', r.id); }
	if (typeof thejawnFaceSwapAndMount === 'function') {
		faceSvgs.concat((compSvg && !followApp) ? [compSvg] : []).forEach(function(svg) {
			var current = svg.getAttribute('data-character') || '';
			var sameStyle = (svg === compSvg) ? !compStyleChanged : !styleChanged;
			if (r.id && current === r.id && sameStyle && svg.__thejawnFace && svg.__thejawnFace.opts) {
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
			/* The canvas backend wraps the rig in .thejawn-face-canvas-host;
			   replace the whole host so no stale canvas survives the swap. */
			var oldWrap = companion.find('.thejawn-face-canvas-host').first();
			if (oldWrap.length) { oldWrap.replaceWith(r.html); }
			else {
				var oldSvg = companion.find('svg').first();
				if (oldSvg.length) { oldSvg.replaceWith(r.html); }
				else { companion.prepend(r.html); }
			}
			if (typeof thejawnCompanionMountFace === 'function') { thejawnCompanionMountFace(companion); }
			else if (typeof thejawnFaceMount === 'function') {
				var freshComp = companion.find('svg').first()[0];
				if (freshComp) {
					thejawnFaceMount(freshComp, {
						mood: moodNow, daily: true,
						shuffle: (r.value || '') === 'shuffle',
						shuffleMinutes: minutesNow
					});
				}
			}
		}
		/* The fresh HTML carries a bare rig again; mount both Guide faces so
		   the canvas backend re-attaches even if the editor does not run. */
		if (typeof thejawnFaceMount === 'function') {
			healthSelect(win, '#health_guide_face svg, #health_guide_room_face svg').each(function() {
				thejawnFaceMount(this, {
					mood: moodNow, daily: true,
					shuffle: (r.value || '') === 'shuffle',
					shuffleMinutes: minutesNow
				});
			});
		}
	}
	if (typeof healthGuideStageEnvironment === 'function') { healthGuideStageEnvironment(win); }
	if (!followApp && r.name && typeof thejawnCompanionApplyPersona === 'function') {
		thejawnCompanionApplyPersona({
			id: r.id || '', name: r.name, role: r.role || '',
			selfDescription: r.self_description || '',
			agenda: $.isArray(r.agenda) ? r.agenda : []
		});
	}
	else if (!followApp && companion.length && r.name) {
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
	if (followApp) { thejawnCompanionFollowApp(true); }
}

/* Shuffle's slot turns on its own: persona_face.js swaps the faces and
   announces the new speaking persona. The pill's name and part follow at
   once, and the stage moves to the new character's own place, exactly as the
   picker's reply does when a person chooses one by hand. */
if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('jawnos:character-changed', function (e) {
		var data = e && e.detail;
		if (!data || !data.name) { return; }
		$('.wind[app="health"]').each(function () {
			var win = $(this);
			if (!healthSelect(win, '#health_guide_face').length) { return; }
			healthSelect(win, '#health_guide_name').text(data.name);
			healthSelect(win, '#health_guide_speaking_name').text(data.name);
			var role = healthSelect(win, '#health_guide_role');
			if (role.length) {
				if (data.role) { role.text(healthT('Helps with') + ': ' + data.role).removeAttr('hidden'); }
				else { role.text('').attr('hidden', 'hidden'); }
			}
			if (data.id) { healthSelect(win, '#health_guide_room_face').attr('data-character', data.id); }
			if (typeof healthGuideStageEnvironment === 'function') { healthGuideStageEnvironment(win); }
		});
	});
}

/* The Guide faces in Health follow the pointer with their eyes, like the
   desktop companion: the nearest aim wins, and a pointer still for 2.5s lets
   the eyes glide back to centre. The 300ms poll only runs while an aim is
   fresh, so a remount or a character swap during that window lands on the
   current aim too. Idle and reduced motion keep the mood's rest gaze. */
var healthGuideGazeX = 0;
var healthGuideGazeY = 0;
var healthGuideGazeAt = 0;
var healthGuideGazeTimer = null;
var healthGuideGazeIdleMs = 2500;

function healthGuideGazeApply() {
	if (typeof document === 'undefined' || !document.querySelectorAll) { return 0; }
	var fresh = healthGuideGazeAt > 0 && (Date.now() - healthGuideGazeAt) < healthGuideGazeIdleMs;
	var faces = document.querySelectorAll('#health_guide_face svg, #health_guide_room_face svg');
	var vw = (typeof window !== 'undefined' && window.innerWidth) || 0;
	var vh = (typeof window !== 'undefined' && window.innerHeight) || 0;
	var touched = 0;
	for (var i = 0; i < faces.length; i++) {
		if (fresh) {
			if (typeof thejawnFaceAimGaze === 'function'
				&& thejawnFaceAimGaze(faces[i], healthGuideGazeX, healthGuideGazeY, vw, vh)) { touched++; }
		}
		else if (typeof thejawnFaceRelaxGaze === 'function' && thejawnFaceRelaxGaze(faces[i])) {
			touched++;
		}
	}
	if (!fresh && healthGuideGazeTimer) {
		clearInterval(healthGuideGazeTimer);
		healthGuideGazeTimer = null;
	}
	return touched;
}

/* The body figure's cartoon eyes follow the same pointer: the aim is worked
   out per figure from its box, throttled to one frame, and rests at centre
   when the pointer leaves the page or the window loses focus. Reduced motion
   keeps the eyes centred. */
var healthBodyGazeRaf = 0;
var healthBodyGazePx = 0;
var healthBodyGazePy = 0;

function healthBodyGazePaint() {
	healthBodyGazeRaf = 0;
	if (typeof document === 'undefined' || !document.querySelectorAll) { return; }
	if (typeof healthCanvasPrefersReducedMotion === 'function' && healthCanvasPrefersReducedMotion()) { return; }
	if (typeof healthCanvasAim !== 'function') { return; }
	var bodies = document.querySelectorAll('#health_body');
	for (var i = 0; i < bodies.length; i++) { healthCanvasAim(bodies[i], healthBodyGazePx, healthBodyGazePy); }
}

function healthBodyGazeAim(px, py) {
	healthBodyGazePx = px;
	healthBodyGazePy = py;
	if (healthBodyGazeRaf) { return; }
	var raf = (typeof requestAnimationFrame === 'function')
		? requestAnimationFrame : function (fn) { return setTimeout(fn, 16); };
	healthBodyGazeRaf = raf(healthBodyGazePaint);
}

function healthBodyGazeRest() {
	healthBodyGazeRaf = 0;
	if (typeof document === 'undefined' || !document.querySelectorAll) { return; }
	if (typeof healthCanvasGazeReset !== 'function') { return; }
	var bodies = document.querySelectorAll('#health_body');
	for (var i = 0; i < bodies.length; i++) { healthCanvasGazeReset(bodies[i]); }
}

$(document).on('pointermove', function (e) {
	healthGuideGazeX = e.clientX;
	healthGuideGazeY = e.clientY;
	healthGuideGazeAt = Date.now();
	if (healthGuideGazeApply() > 0 && !healthGuideGazeTimer) {
		healthGuideGazeTimer = setInterval(healthGuideGazeApply, 300);
	}
	if (e.pointerType !== 'touch') { healthBodyGazeAim(e.clientX, e.clientY); }
});

$(document).on('mouseleave', function () { healthBodyGazeRest(); });
if (typeof window !== 'undefined') { $(window).on('blur', function () { healthBodyGazeRest(); }); }

$(document).on('change', '#health_guide_character', function() {
	var win = healthWindowFor(this);
	healthWellnessPost({ op: 'guide_character', value: $(this).val() || 'jawn' }, function(r) {
		healthGuideCharacterApply(win, r);
	}, win);
});

// The Guide's painted look: Cartoon (the storybook paintings) or
// Semi-realistic. House-wide like the character choice; the reply re-renders
// the same character in the chosen style (a character whose semi-realistic
// painting is not ready yet keeps its cartoon art) and the faces swap with
// the usual transition.
$(document).on('change', '#health_guide_character_style', function() {
	var win = healthWindowFor(this);
	var style = $(this).val() || 'cartoon';
	healthWellnessPost({ op: 'guide_character_style', value: style }, function(r) {
		if (r && r.ok) { healthGuideCharacterApply(win, r); }
	}, win);
});

// The switch that lets the front app choose the Guide's face and voice. On by
// default; turning it off hands the desktop back to the house choice at once.
$(document).on('change', '#health_guide_app_hosts', function() {
	var win = healthWindowFor(this);
	var on = $(this).is(':checked');
	healthWellnessPost({ op: 'app_hosts', value: on ? 'on' : 'off' }, function(r) {
		if (r && r.ok && typeof thejawnCompanionFollowApp === 'function') {
			thejawnCompanionFollowApp(true);
		}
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
	// While the window waits for the privacy answer, the box accepts a typed
	// yes/no as well as the two chips; anything else leaves the question up.
	if (st.healthFeelPrivacy) {
		var say = /^(?:yes|y|private|keep private|hide|hidden)$/i.test(text) ? 'private'
			: (/^(?:no|n|public|visible|show)$/i.test(text) ? 'public' : '');
		if (!say) { note.text(jawnosT('Should this stay private?')); return; }
		box.val('');
		healthFeelPrivacySend(win, say);
		return;
	}
	var data = {
		op: 'feel', feeling: text, notes: text, source: 'self',
		person: healthSelect(win, '#health_subject').val() || ''
	};
	if (st.healthFeelContext) { data.context = st.healthFeelContext; }
	healthWellnessPost(data, function(r) {
		if (r && r.ask) {
			// Something in the words was not clear enough to place: keep what
			// was said, remember it, and show the one question. The next Record
			// posts the answer with these earlier words as its context. When
			// some observations were already written, the turn also says so.
			st.healthFeelContext = r.context || st.healthFeelContext || text;
			st.healthFeelTurns.push({ role: 'person', text: text });
			st.healthFeelTurns.push({ role: 'assistant', text: r.ask });
			st.healthFeelHidden = false;
			st.healthFeelPrivacy = r.privacy ? true : false;
			note.text(r.ask);
			healthRenderFeelThread(win);
			box.val('').focus();
			if (r.ok) { healthFeelFollowZones(win, r); healthFetch(win); }
			return;
		}
		if (r && r.ok) {
			st.healthFeelContext = '';
			st.healthFeelTurns.push({ role: 'person', text: text });
			st.healthFeelHidden = false;
			st.healthFeelPrivacy = false;
			note.text('');
			box.val('');
			healthRenderFeelThread(win);
			healthFeelFollowZones(win, r);
			healthFetch(win);
		}
	}, win);
});

// Enter records the line without reaching for the button. The same handler
// also answers a typed privacy yes/no while that question is up.
$(document).on('keydown', '#health_feel_text', function(e) {
	if (e.key !== 'Enter' && e.which !== 13) { return; }
	e.preventDefault();
	e.stopPropagation();
	healthSelect(healthWindowFor(this), '#health_feel_save').trigger('click');
});

// A new feeling may land on a zone the current side of the body does not draw
// (the belly is on the front, the back muscles on the back). Follow it, so the
// body shows the spot rather than a quiet figure.
function healthFeelFollowZones(win, r) {
	if (!r || !r.ok) { return; }
	var zones = [];
	if (r.appointment && r.appointment.zone) { zones.push(r.appointment.zone); }
	if ($.isArray(r.feelings)) {
		for (var i = 0; i < r.feelings.length; i++) {
			var z = r.feelings[i] && r.feelings[i].zone;
			if (z) { zones.push(z); }
		}
	}
	for (var j = 0; j < zones.length; j++) {
		if (healthEnsureViewForZone(win, zones[j])) { break; }
	}
}

// Answer the privacy question for a new condition: the pending description is
// sent again with the choice, so the same parse writes it and the app's
// visibility is set once.
function healthFeelPrivacySend(win, answer) {
	if (answer !== 'private' && answer !== 'public') { return; }
	var w = healthWindowFor(win);
	var st = healthState(w) || healthScratchState();
	var pending = st.healthFeelContext || '';
	if (!pending) { return; }
	st.healthFeelPrivacy = false;
	st.healthFeelTurns.push({ role: 'person', text: answer === 'private' ? jawnosT('Keep private') : jawnosT('Visible as usual') });
	healthRenderFeelThread(w);
	healthWellnessPost({
		op: 'feel', feeling: pending, context: pending, privacy: answer,
		person: healthSelect(w, '#health_subject').val() || ''
	}, function(r) {
		if (r && r.ask) {
			st.healthFeelContext = r.context || pending;
			st.healthFeelTurns.push({ role: 'assistant', text: r.ask });
			st.healthFeelHidden = false;
			st.healthFeelPrivacy = r.privacy ? true : false;
			healthSelect(w, '#health_feel_note').text(r.ask);
			healthRenderFeelThread(w);
			return;
		}
		if (r && r.ok) {
			st.healthFeelContext = '';
			st.healthFeelPrivacy = false;
			healthSelect(w, '#health_feel_note').text('');
			healthRenderFeelThread(w);
			healthFeelFollowZones(w, r);
			healthFetch(w);
		}
	}, w);
}

$(document).on('click', '#health_feel_thread [data-privacy-answer]', function() {
	healthFeelPrivacySend(healthWindowFor(this), $(this).attr('data-privacy-answer') || '');
});

// Hide keeps the thread; Clear empties it and its context, so the next topic
// starts clean. Both are window state, never a record.
$(document).on('click', '#health_feel_hide', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	st.healthFeelHidden = !st.healthFeelHidden;
	healthRenderFeelThread(win);
});

$(document).on('click', '#health_feel_clear', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	st.healthFeelTurns = [];
	st.healthFeelContext = '';
	st.healthFeelAsked = {};
	st.healthFeelTurn = 0;
	st.healthFeelHidden = true;
	st.healthFeelPrivacy = false;
	healthSelect(win, '#health_feel_text').val('');
	healthSelect(win, '#health_feel_note').text('');
	healthRenderFeelThread(win);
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
	// A close-up follows the side it is on: the torso's two halves swap, and a
	// hand or foot redraws its palm or its back.
	if (st.healthZoom) {
		st.healthZoom = healthZoomRegionForView(st.healthZoom, st.healthView);
		healthZoomSync(win);
	}
	healthSyncViewChips(win);
	healthDrawFigure(win);
	healthRenderNow(win);
});

$(document).on('click', '#health [data-layer]', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	st.healthLayer = healthFigureLayer($(this).attr('data-layer'));
	healthRememberChoice('jawnos_health_layer', st.healthLayer);
	healthSyncLayerChips(win);
	healthDrawFigure(win);
});

// Choosing a part from the picker opens it close up; the same picker with
// Whole body returns to the outline. Zoom out backs up one level.
$(document).on('change', '#health_zoom_pick', function() {
	healthZoomTo($(this).val() || '', healthWindowFor(this));
});

$(document).on('click', '#health_zoom_back', function() {
	healthZoomUp(healthWindowFor(this));
});

// Double-click opens a part close up; inside a close-up it goes one step
// deeper (an eye, the mouth). A single click keeps its meaning, so in Designate
// and Appointments - where a click writes - the picker is the way in, rather
// than a gesture whose two clicks would both record.
$(document).on('dblclick', '#health .health_hit', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	if (st.healthPill === 'designate' || st.healthPill === 'appointments') { return; }
	var sub = $(this).attr('data-subzone') || '';
	if (st.healthZoom) {
		// Inside a close-up only a part with a deeper drawing moves; every other
		// part stays where it is.
		var deeper = healthDetailDeeper(healthDetailRegions[st.healthZoom], sub);
		if (deeper) { healthZoomTo(deeper, win); }
		return;
	}
	var regionId = healthZoneRegion[$(this).attr('data-zone')] || '';
	if (!regionId) { return; }
	healthZoomTo(regionId, win);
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
	if (!hint.length) { return; }
	var sub = $(this).attr('data-label') || '';
	hint.text(sub || healthZoneLabel($(this).attr('data-zone')));
});

$(document).on('mouseout', '#health .health_hit', function() {
	healthZoneHintRestore(healthWindowFor(this));
});

$(document).on('click', '#health .health_hit', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	// A part records from Designate and from Now. The other pills keep the tap
	// for reading and the double-click for the close-up.
	if (st.healthPill !== 'designate' && st.healthPill !== 'now') { return; }
	// A picked appointment owns the next body tap; health_search.js places it.
	if (typeof healthSearchPick !== 'undefined' && healthSearchPick) { return; }
	var zone = $(this).attr('data-zone');
	var part = $(this).attr('data-subzone') || '';
	var label = $(this).attr('data-label') || '';
	if (!zone) { return; }
	// The tap asks what it is like. Only a part with no shelf at all falls back
	// to the old draft-kind write, so the body is never a dead end.
	if (healthSymptomCandidates(zone, part).length) {
		healthSymptomOpen(win, zone, part, label);
		return;
	}
	if (!healthKind[st.healthDraftKind]) { return; }
	var uuid = 'e' + Date.now() + Math.floor(Math.random() * 1000000);
	var entry = { uuid: uuid, zone: zone, kind: st.healthDraftKind, severity: 0.6, ts: Date.now() };
	if (part) { entry.part = part; }
	healthExperiences.push(entry);
	healthDrawFigure();
	healthRenderNow();
	healthSave({ start_uuid: uuid }, win);
});

// The shelf's own controls. They carry their own attributes, so the draft-kind
// chip handler above never mistakes them for an ailment.
$(document).on('click', '#health_symptom_picker [data-symptom]', function() {
	var win = healthWindowFor(this);
	healthSymptomRecord(win, $(this).attr('data-symptom') || '', $(this).attr('data-symptom-kind') || '');
});

$(document).on('input', '#health_symptom_custom', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	st.healthSymptomCustom = $(this).val() || '';
});

$(document).on('change', '#health_symptom_custom_kind', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	st.healthSymptomCustomKind = $(this).val() || 'pain';
});

$(document).on('click', '#health_symptom_picker [data-symptom-add]', function() {
	healthSymptomRecordCustom(healthWindowFor(this));
});

$(document).on('keydown', '#health_symptom_custom', function(e) {
	if (e.key === 'Enter' || e.keyCode === 13) {
		e.preventDefault();
		healthSymptomRecordCustom(healthWindowFor(this));
	}
});

$(document).on('click', '#health_symptom_picker [data-symptom-close]', function() {
	healthSymptomClose(healthWindowFor(this));
});

$(document).on('click', '#health_symptom_picker [data-symptom-evidence]', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	var value = $(this).attr('data-symptom-evidence') || '';
	st.healthSymptomEvidence = (st.healthSymptomEvidence === value) ? 'unknown' : value;
	healthSymptomRender(win);
});

$(document).on('click', '#health_symptom_picker [data-symptom-pattern]', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	var value = $(this).attr('data-symptom-pattern') || '';
	st.healthSymptomPattern = (st.healthSymptomPattern === value) ? '' : value;
	healthSymptomRender(win);
});

$(document).on('click', '#health_symptom_picker [data-symptom-onset]', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	st.healthSymptomOnset = $(this).attr('data-symptom-onset') || 'now';
	healthSymptomRender(win);
});

$(document).on('click', '#health_symptom_picker [data-symptom-care]', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	st.healthSymptomCare = st.healthSymptomCare === 'check' ? '' : 'check';
	healthSymptomRender(win);
});

// A check-in answer. The server refreshes or clears the row it asks about, so a
// "still there" never leaves a second glow; a skip only advances the thread.
$(document).on('click', '#health_feel_thread [data-checkin-answer]', function() {
	var win = healthWindowFor(this);
	var st = healthState(win) || healthScratchState();
	var q = healthCheckinCurrent(st);
	if (!q) { return; }
	var answer = $(this).attr('data-checkin-answer') || '';
	if (answer === 'skip') {
		st.healthFeelAsked[q.id] = 1;
		st.healthFeelTurn = (parseInt(st.healthFeelTurn, 10) || 0) + 1;
		healthRenderFeelThread(win);
		return;
	}
	var said = (q.say && q.say[answer]) ? q.say[answer] : answer;
	st.healthFeelTurns.push({ role: 'person', text: said });
	healthWellnessPost({
		op: 'checkin', id: q.id, answer: answer,
		person: healthSelect(win, '#health_subject').val() || '',
		source: 'self'
	}, function(r) {
		if (r && r.ok) {
			st.healthFeelAsked[q.id] = 1;
			st.healthFeelTurn = (parseInt(st.healthFeelTurn, 10) || 0) + 1;
			healthFetch(win);
		} else {
			healthSelect(win, '#health_feel_note').text((r && r.error) ? r.error : healthT('That answer could not be saved.'));
		}
	}, win);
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

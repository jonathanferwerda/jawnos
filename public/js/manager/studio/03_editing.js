// A part loaded alone by a focused harness has no studio.js window helpers.
// Fall back to the document so one window still works; in the bundle studio.js
// defines the window-scoped versions before any part runs.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

function studioRecordOffset(ch) {
	var raw = mixer['time']['record_offset'];
	if (raw !== undefined && raw !== null && String(raw).length > 0) {
		var n = numeral(raw).value();
		if (n !== null && n !== undefined && !isNaN(n)) { return n / 1000; }
	}
	// A native engine's patch-cable loopback measures the device's whole round
	// trip, output plus capture. When it owns the interface that one number is
	// the take's offset; adding the browser's separate guesses on top would
	// count the output twice. With no measurement, fall back to the context and
	// the input track's own report.
	var backend = (typeof studioAudioBackend === 'function') ? studioAudioBackend() : 'browser';
	if (backend !== 'browser' && studioAudio.engineLatency > 0) { return studioAudio.engineLatency; }
	var ctx = studioAudio.ctx;
	if (!ctx) { return 0; }
	var offset = (ctx.baseLatency || 0) + (ctx.outputLatency || 0);
	var m = (ch !== undefined && ch !== null) ? (mixer[ch] && mixer[ch].media) : null;
	if (m && m.latency > 0) { offset += m.latency; }
	return offset;
}

// ---- the measure map -------------------------------------------------------
//
// Tempo, time signature and key signature can change at a bar line.
// `mixer.time.measures` is the song's list of those changes as
// { bar, bpm, sig, key }, sorted by bar, bar 0 always first. Between two
// entries the values stay constant, so each span has its own bar length and a
// time or a bar maps through the spans in turn. A song with no list has one
// span at the transport's own values, so every old song reads exactly as
// before.

function studioMeasureKeyOptions() {
	var tonics = ['C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B'];
	var out = [];
	['major', 'minor'].forEach(function (mode) {
		tonics.forEach(function (tonic) { out.push(tonic + ' ' + mode); });
	});
	return out;
}

function studioMeasureKeyClean(key) {
	var list = studioMeasureKeyOptions();
	var raw = String(key === undefined || key === null ? '' : key).trim();
	if (list.indexOf(raw) !== -1) { return raw; }
	// Accept short forms such as C, Am, F# minor or Bb major.
	var m = raw.match(/^([A-Ga-g])([#b]?)\s*(m|min|minor|maj|major)?$/i);
	if (m) {
		var tonic = m[1].toUpperCase();
		if (m[2] === '#') { tonic += '#'; }
		else if (m[2] === 'b') {
			var flats = { 'Db': 'C#', 'Eb': 'D#', 'Gb': 'F#', 'Ab': 'G#', 'Bb': 'A#' };
			if (flats[tonic + 'b']) { tonic = flats[tonic + 'b']; }
		}
		var mode = /^(m|min|minor)$/i.test(m[3] || '') ? 'minor' : 'major';
		var pick = tonic + ' ' + mode;
		if (list.indexOf(pick) !== -1) { return pick; }
	}
	return 'C major';
}

function studioMeasureNumber(value, fallback) {
	var n = (typeof studioKnobNumber === 'function') ? studioKnobNumber(value, fallback) : parseFloat(value);
	if (n === null || n === undefined || isNaN(n) || !isFinite(n)) { n = fallback; }
	return n;
}

function studioMeasureSigBeats(sig) {
	var n = parseInt(String(sig || '4/4').split('/')[0], 10);
	return (n >= 1 && n <= 32) ? n : 4;
}

function studioMeasureSigClean(sig) {
	var parts = String(sig === undefined || sig === null ? '' : sig).trim().split('/');
	var num = parseInt(parts[0], 10);
	var den = parseInt(parts[1] === undefined ? '4' : parts[1], 10);
	if (!(num >= 1 && num <= 32)) { num = 4; }
	if ([1, 2, 4, 8, 16, 32].indexOf(den) === -1) { den = 4; }
	return num + '/' + den;
}

function studioMeasureBarSeconds(bpm, sig) {
	var beats = studioMeasureSigBeats(sig);
	return Math.max(0.05, (60 / bpm) * beats);
}

// The measure spans in time order, one per entry in the map.
function studioMeasureSegments() {
	var map = studioMeasureMap();
	var segs = [];
	for (var i = 0; i < map.length; i++) {
		var ev = map[i];
		var prev = segs.length ? segs[segs.length - 1] : null;
		var start = prev ? (prev.start + (ev.bar - prev.barStart) * prev.barSeconds) : 0;
		var barSeconds = studioMeasureBarSeconds(ev.bpm, ev.sig);
		if (prev) { prev.end = start; }
		segs.push({
			barStart: ev.bar, start: start, end: Infinity,
			bpm: ev.bpm, sig: ev.sig, key: ev.key,
			beats: studioMeasureSigBeats(ev.sig), barSeconds: barSeconds
		});
	}
	if (segs.length) { segs[0].start = 0; }
	return segs;
}

// The stored list, or one implicit bar-0 entry from the transport's values. A
// stored entry at bar 0 is the song's base tempo and signature.
function studioMeasureMap() {
	var raw = mixer['time'] && mixer['time']['measures'];
	var out = [];
	if (Object.prototype.toString.call(raw) === '[object Array]') {
		raw.forEach(function (m) {
			if (!m || typeof m !== 'object') { return; }
			var bar = Math.max(0, Math.floor(studioMeasureNumber(m.bar, 0)));
			var bpm = studioMeasureNumber(m.bpm, 0);
			if (!(bpm > 0)) { return; }
			bpm = Math.max(30, Math.min(240, bpm));
			out.push({
				bar: bar, bpm: bpm, sig: studioMeasureSigClean(m.sig),
				key: (m.key === undefined || m.key === null || String(m.key).trim() === '') ? '' : studioMeasureKeyClean(m.key)
			});
		});
	}
	out.sort(function (a, b) {
		if (a.bar !== b.bar) { return a.bar - b.bar; }
		return 0;
	});
	var uniq = [];
	out.forEach(function (m) {
		if (uniq.length && uniq[uniq.length - 1].bar === m.bar) { uniq[uniq.length - 1] = m; }
		else { uniq.push(m); }
	});
	if (!uniq.length || uniq[0].bar > 0) {
		var baseBpm = studioMeasureNumber(mixer['time'] && mixer['time']['bpm'], 120);
		if (!(baseBpm > 0)) { baseBpm = 120; }
		uniq.unshift({
			bar: 0, bpm: Math.max(30, Math.min(240, baseBpm)),
			sig: studioMeasureSigClean(mixer['time'] && mixer['time']['sig']),
			key: studioMeasureKeyClean(mixer['time'] && mixer['time']['key'])
		});
	}
	// An older entry saved before key signatures existed inherits the key before it.
	var lastKey = studioMeasureKeyClean(mixer['time'] && mixer['time']['key']);
	uniq.forEach(function (m) {
		if (!m.key) { m.key = lastKey; }
		else { lastKey = m.key; }
	});
	return uniq;
}

function studioMeasureBase() {
	return studioMeasureMap()[0];
}

// Configure's key signature selector shows the song's base key (bar 0).
function studioMeasureConfigKeySync() {
	if (typeof studioDom !== 'function') { return; }
	var el = studioDom('.studio_config[setting="key_signature"]');
	if (el.length) { el.val(studioMeasureBase().key); }
}

function studioMeasureSegmentAtTime(t) {
	var segs = studioMeasureSegments();
	var found = segs[0];
	for (var i = 0; i < segs.length; i++) {
		if (t >= segs[i].start - 1e-9) { found = segs[i]; }
		else { break; }
	}
	return found;
}

function studioMeasureSegmentAtBar(bar) {
	var segs = studioMeasureSegments();
	var found = segs[0];
	for (var i = 0; i < segs.length; i++) {
		if (bar >= segs[i].barStart) { found = segs[i]; }
		else { break; }
	}
	return found;
}

function studioBarIndexAtTime(t) {
	var seg = studioMeasureSegmentAtTime(Math.max(0, Number(t) || 0));
	return seg.barStart + Math.floor(Math.max(0, t - seg.start) / seg.barSeconds + 1e-9);
}

function studioBarTime(bar) {
	var seg = studioMeasureSegmentAtBar(Math.max(0, Math.floor(Number(bar) || 0)));
	return seg.start + (Math.max(0, Math.floor(Number(bar) || 0)) - seg.barStart) * seg.barSeconds;
}

function studioMeasuresAtTime(t) {
	t = Math.max(0, Number(t) || 0);
	var seg = studioMeasureSegmentAtTime(t);
	return { bpm: seg.bpm, sig: seg.sig, key: seg.key, beats: seg.beats, bar: studioBarIndexAtTime(t) };
}

function studioMeasurePosition(t) {
	t = Math.max(0, Number(t) || 0);
	var segs = studioMeasureSegments();
	var seg = segs[0];
	for (var si = 0; si < segs.length; si++) {
		if (t >= segs[si].start - 1e-9) { seg = segs[si]; }
		else { break; }
	}
	var beat = 60 / seg.bpm;
	var barOffset = Math.floor((t - seg.start) / seg.barSeconds + 1e-9);
	var bar = seg.barStart + barOffset;
	var inBar = (t - (seg.start + barOffset * seg.barSeconds)) / beat;
	if (inBar < 0) { inBar = 0; }
	var total = 0;
	for (var i = 0; i < segs.length; i++) {
		if (segs[i] === seg) { break; }
		total += (segs[i].end - segs[i].start) / (60 / segs[i].bpm);
	}
	total += (t - seg.start) / beat;
	return { bar: bar, inBar: inBar, beat: Math.floor(total + 1e-9), bpm: seg.bpm, sig: seg.sig, key: seg.key };
}

// The transport follows the measure under the playhead as it runs. A crossing
// changes the live tempo, signature and key, which retimes the click and the
// engine in place on the next tick.
function studioMeasuresFollow(force) {
	if (!mixer['time']) { return false; }
	if (typeof studioRemoteTarget !== 'undefined' && studioRemoteTarget) { return false; }
	var at = studioMeasuresAtTime(mixer['time']['position'] || 0);
	var changedTempo = String(mixer['time']['bpm']) !== String(at.bpm) || String(mixer['time']['sig']) !== String(at.sig);
	var changedKey = String(mixer['time']['key'] || '') !== String(at.key);
	if (!changedTempo && !changedKey && !force) { return false; }
	mixer['time']['bpm'] = at.bpm;
	mixer['time']['sig'] = at.sig;
	mixer['time']['key'] = at.key;
	if (typeof studioDom === 'function') {
		if (studioDom('#studio_bpm').length) { studioDom('#studio_bpm').val(at.bpm); }
		if (studioDom('#studio_signature').length) { studioDom('#studio_signature').val(at.sig); }
	}
	if (changedTempo && typeof studioTempoSyncAll === 'function') { studioTempoSyncAll(); }
	if (changedKey && typeof window !== 'undefined' && typeof window.studioNotesRefresh === 'function') { window.studioNotesRefresh(); }
	return changedTempo || changedKey;
}

// Set the measure at `bar`, creating an override there when it differs from the
// measure before it. Bar 0 is the song's base tempo, signature and key.
function studioMeasuresSet(bar, bpm, sig, key) {
	if (!mixer['time']) { mixer['time'] = {}; }
	bar = Math.max(0, Math.floor(studioMeasureNumber(bar, 0)));
	bpm = studioMeasureNumber(bpm, studioMeasureNumber(mixer['time']['bpm'], 120));
	if (!(bpm >= 30 && bpm <= 240)) { bpm = Math.max(30, Math.min(240, bpm || 120)); }
	bpm = Math.round(bpm * 100) / 100;
	sig = studioMeasureSigClean((sig === undefined || sig === null || String(sig).trim() === '') ? (mixer['time']['sig'] || '4/4') : sig);
	if (key === undefined || key === null || String(key).trim() === '') {
		key = studioMeasureSegmentAtBar(bar).key;
	}
	key = studioMeasureKeyClean(key);
	var map = studioMeasureMap().map(function (m) { return { bar: m.bar, bpm: m.bpm, sig: m.sig, key: m.key }; });
	var found = false;
	for (var i = 0; i < map.length; i++) {
		if (map[i].bar === bar) { map[i].bpm = bpm; map[i].sig = sig; map[i].key = key; found = true; break; }
	}
	if (!found) { map.push({ bar: bar, bpm: bpm, sig: sig, key: key }); }
	map.sort(function (a, b) { return a.bar - b.bar; });
	var kept = [];
	map.forEach(function (m) {
		if (!kept.length) { m.bar = 0; kept.push(m); return; }
		var prev = kept[kept.length - 1];
		if (prev.bpm === m.bpm && prev.sig === m.sig && prev.key === m.key) { return; }
		kept.push(m);
	});
	mixer['time']['measures'] = kept.map(function (m) { return { bar: m.bar, bpm: m.bpm, sig: m.sig, key: m.key }; });
	studioMeasureConfigKeySync();
	studioMeasuresFollow(true);
	if (typeof studioTempoSyncAll === 'function') { studioTempoSyncAll(); }
	if (typeof studioNoteClipsRestretch === 'function') { studioNoteClipsRestretch(); }
	if (typeof studioEngineTempoChanged === 'function') { studioEngineTempoChanged(); }
	if (typeof studioTimeDisplay === 'function') { studioTimeDisplay(); }
	if (typeof studioDrawTracks === 'function') { studioDrawTracks(); }
	if (typeof studioSaver === 'function') { studioSaver(); }
	if (typeof window !== 'undefined' && typeof window.studioNotesRefresh === 'function') { window.studioNotesRefresh(); }
	return kept;
}

function studioMeasuresRemove(bar) {
	bar = Math.floor(studioMeasureNumber(bar, 0));
	if (bar <= 0 || !mixer['time']) { return; }
	var map = studioMeasureMap().filter(function (m) { return m.bar !== bar; });
	var kept = [];
	map.forEach(function (m) {
		if (!kept.length) { m.bar = 0; kept.push(m); return; }
		var prev = kept[kept.length - 1];
		if (prev.bpm === m.bpm && prev.sig === m.sig && prev.key === m.key) { return; }
		kept.push(m);
	});
	mixer['time']['measures'] = kept.map(function (m) { return { bar: m.bar, bpm: m.bpm, sig: m.sig, key: m.key }; });
	studioMeasureConfigKeySync();
	studioMeasuresFollow(true);
	if (typeof studioTempoSyncAll === 'function') { studioTempoSyncAll(); }
	if (typeof studioNoteClipsRestretch === 'function') { studioNoteClipsRestretch(); }
	if (typeof studioEngineTempoChanged === 'function') { studioEngineTempoChanged(); }
	if (typeof studioTimeDisplay === 'function') { studioTimeDisplay(); }
	if (typeof studioDrawTracks === 'function') { studioDrawTracks(); }
	if (typeof studioSaver === 'function') { studioSaver(); }
	if (typeof window !== 'undefined' && typeof window.studioNotesRefresh === 'function') { window.studioNotesRefresh(); }
}

// ---- the ruler's measure menu and dialog -----------------------------------

function studioMeasureMenu(bar, px, py) {
	studioDom('.studio_menu').remove();
	var menu = $('<div class="studio_menu studio_measure_menu"></div>');
	$('<div class="studio_menu_head"></div>')
		.text(studioLayoutText('Measure') + ' ' + bar)
		.appendTo(menu);
	$('<button type="button" class="studio_menu_row"></button>')
		.attr('data-measure-bar', bar)
		.text(studioLayoutText('Set Measures'))
		.appendTo(menu);
	$('body').append(menu);
	var margin = 6;
	var left = Math.min(px, $(window).width() - menu.outerWidth() - margin);
	var top = Math.min(py, $(window).height() - menu.outerHeight() - margin);
	menu.css({ left: Math.max(margin, left), top: Math.max(margin, top) });
}

function studioMeasureKeyFill(selected) {
	var select = studioDom('#studio_measure_key');
	if (!select.length) { return; }
	if (!select.find('option').length) {
		studioMeasureKeyOptions().forEach(function (key) {
			$('<option></option>').attr('value', key).text(key).appendTo(select);
		});
	}
	select.val(studioMeasureKeyClean(selected));
}

function studioMeasureDialogOpen(bar) {
	bar = Math.max(0, Math.floor(studioMeasureNumber(bar, 0)));
	studioMeasureTargetBar = bar;
	var seg = studioMeasureSegmentAtBar(bar);
	var map = studioMeasureMap();
	var override = false;
	for (var i = 1; i < map.length; i++) {
		if (map[i].bar === bar) { override = true; break; }
	}
	studioDom('#studio_measure_title').text(studioLayoutText('Set Measures'));
	studioDom('#studio_measure_bpm').val(seg.bpm);
	studioDom('#studio_measure_sig').val(seg.sig);
	studioMeasureKeyFill(seg.key);
	var at = studioBarTime(bar);
	var label = studioLayoutText('Measure') + ' ' + bar;
	if (typeof studioClockLabel === 'function') { label += '  \u00b7  ' + studioClockLabel(at); }
	studioDom('#studio_measure_at').text(label);
	studioDom('#studio_measure_remove').toggle(override);
	studioDom('#studio_measure_dialog').show();
	studioDom('#studio_measure_bpm').trigger('focus').trigger('select');
}

function studioMeasureDialogApply() {
	var bar = studioMeasureTargetBar;
	var bpm = studioMeasureNumber(studioDom('#studio_measure_bpm').val(), 120);
	var sig = studioMeasureSigClean(studioDom('#studio_measure_sig').val());
	var key = studioMeasureKeyClean(studioDom('#studio_measure_key').val());
	studioDom('#studio_measure_dialog').hide();
	studioMeasuresSet(bar, bpm, sig, key);
}

var studioMeasureTargetBar = 0;

$(document).on('contextmenu', '#studio_ruler_canvas', function (e) {
	if (!this) { return; }
	e.preventDefault();
	var t = studioTimelineTimeAt(this, e.clientX);
	var bar = studioBarIndexAtTime(t);
	studioMeasureMenu(bar, e.clientX, e.clientY);
});

$(document).on('click', '.studio_measure_menu .studio_menu_row', function (e) {
	e.preventDefault();
	var bar = parseInt($(this).attr('data-measure-bar'), 10);
	studioDom('.studio_menu').remove();
	if (!(bar >= 0)) { return; }
	studioMeasureDialogOpen(bar);
});

$(document).on('click', '#studio_measure_close', function () {
	studioDom('#studio_measure_dialog').hide();
});

$(document).on('click', '#studio_measure_apply', function () {
	studioMeasureDialogApply();
});

$(document).on('click', '#studio_measure_remove', function () {
	var bar = studioMeasureTargetBar;
	studioDom('#studio_measure_dialog').hide();
	studioMeasuresRemove(bar);
});

$(document).on('keydown', '#studio_measure_bpm, #studio_measure_sig, #studio_measure_key', function (e) {
	if (e.key == 'Enter') { e.preventDefault(); studioMeasureDialogApply(); }
});

$(document).on('keydown', function (e) {
	if (e.key == 'Escape' && studioDom('#studio_measure_dialog').is(':visible')) {
		studioDom('#studio_measure_dialog').hide();
	}
});

// ---- loop regions ----------------------------------------------------------

// One bar of the current tempo + signature, in seconds.
function studioBarSeconds() {
	var seg = studioMeasureSegmentAtTime(mixer['time'] && mixer['time']['position'] || 0);
	return seg.barSeconds;
}

// How many bars a loop take covers. Blank or 0 means "follow the playing": no
// region is reserved, and only the take's length is snapped to whole bars.
function studioLoopBars() {
	var raw = mixer['time']['loop_bars'];
	if (raw === undefined || raw === null) { return 4; }
	var n = studioKnobNumber(raw, 0);
	return n > 0 ? Math.floor(n) : 0;
}

function studioBeatSeconds() {
	var seg = studioMeasureSegmentAtTime(mixer['time'] && mixer['time']['position'] || 0);
	return 60 / seg.bpm;
}

// Where a recording locks: the bar line (default), the nearest beat, or
// nothing at all — free wheeling from wherever the playhead happens to be.
function studioSnapUnit() {
	var mode = String((mixer['time'] && mixer['time']['snap']) || 'bar');
	if (mode == 'off' || mode == 'free' || mode == 'none') { return 0; }
	if (mode == 'beat') { return studioBeatSeconds(); }
	return studioBarSeconds();
}

// Beats of count-in before a recording starts. Blank follows the signature (4
// in 4/4, 3 in 3/4); 0 turns the count-in off.
function studioCountInBeats() {
	var raw = mixer['time']['count_in'];
	if (raw === undefined || raw === null || String(raw).length == 0) {
		var sig = String(mixer['time']['sig'] || '4/4').split('/');
		return studioKnobNumber(sig[0], 4) || 4;
	}
	var n = studioKnobNumber(raw, 0);
	return n > 0 ? Math.floor(n) : 0;
}

// The committed region: where the last loop take was recorded, which is also
// the section the transport repeats while "ongoing". Stored as a bar, so a
// tempo change keeps it musical. A region set by the Select tool carries an
// explicit end in seconds instead, because a dragged span need not land on a
// bar line; that end wins over the bar arithmetic.
function studioLoopRegion() {
	var r = mixer['time'] && mixer['time']['loop_region'];
	if (!r) { return null; }
	var start = studioKnobNumber(r.start, 0);
	var end = studioKnobNumber(r.end, 0);
	if (end > start) { return { start: r.start, bars: r.bars, end: r.end }; }
	if (!(r.bars > 0)) { return null; }
	var bar = studioBarSeconds();
	return { start: r.start, bars: r.bars, end: r.start + (r.bars * bar) };
}

// Commit an explicit span (seconds) as the repeated region. The bar count is
// kept as a hint for the take-length snap, but the end is what the transport
// and the canvas honour. Selecting a range is a transport edit, so the loop
// button lights as ongoing and the song remembers both.
function studioSetLoopRange(start, end) {
	var from = studioKnobNumber(start, 0);
	var to = studioKnobNumber(end, 0);
	from = Math.max(0, from);
	if (!(to > from)) { return false; }
	mixer['time']['loop_region'] = {
		start: from,
		end: to,
		bars: Math.max(1, Math.round((to - from) / studioBarSeconds()))
	};
	mixer['time']['loop'] = 'ongoing';
	studioDom('#studio_loop').attr('enabled', 'ongoing').attr('obg', 'rgb(211, 211, 211)').css({ 'background-color': 'red' });
	studioSaver();
	studioDrawTracks();
	return true;
}

// What recording now would commit: the snapped position the playhead is at (or
// in), for the configured number of bars. Drawn while a channel waits on L, so
// the bars can be lined up before a note is played.
function studioProspectiveRegion() {
	var status = mixer['time']['status'];
	if (status != 'stop' && status != 'scroll') { return null; }
	if (!studioAnyChannelArmed('loop')) { return null; }
	var bars = studioLoopBars();
	if (bars <= 0) { return null; }
	var start = mixer['time']['position'];
	var unit = studioSnapUnit();
	if (unit > 0) { start = Math.floor(start / unit) * unit; }
	return { start: start, bars: bars, end: start + (bars * studioBarSeconds()), tentative: true };
}

function studioVisibleRegion() {
	var status = mixer['time']['status'];
	if (status == 'stop' || status == 'scroll') {
		var prospective = studioProspectiveRegion();
		if (prospective) { return prospective; }
	}
	return studioLoopRegion();
}

// "2:1" style, the same numbering the time display uses.
function studioBarLabel(seconds) {
	return Math.round(seconds / studioBarSeconds()) + ':1';
}

function studioAnyChannelArmed(state) {
	var found = false;
	$.each(mixer, function (ch, m) {
		if (!/^[0-9]+$/.test(ch) || !m.armed) { return; }
		if (m.armed.state == state) { found = true; }
	});
	return found;
}

// How long a take that repeats should be: the committed region when its end was
// reached, otherwise the played span snapped to the grid the recording started
// on (whole bars, whole beats, or untouched when free wheeling).
function studioLoopTakeDuration(take) {
	var region = take.region;
	var bar = studioBarSeconds();
	if (region && region.bars > 0 && mixer['time']['position'] >= region.end) { return region.bars * bar; }
	var span = mixer['time']['position'] - take.startTime - (take.latency || 0);
	var unit = studioSnapUnit();
	if (unit > 0) { span = Math.max(unit, Math.round(span / unit) * unit); }
	else { span = Math.max(0.05, span); }
	if (region && region.bars > 0) { span = Math.min(span, region.bars * bar); }
	return span;
}

var studioTakeDrag = null;
var studioSelectedTake = null;
// The clip menu's clipboard is a snapshot of a take's source, not the take
// itself, so a cut can take the original away and a paste can still rebuild it.
var studioClipboard = null;
var studioClipMenuTarget = null;

function studioCanvasChannel(canvas) {
	var m = (canvas && canvas.id || '').match(/^track_view_(\d+)$/);
	return m ? m[1] : null;
}

// Everything a clip edge can snap to: the playhead, the ends of the song, and
// every other clip's edges across all channels.
function studioSnapTargets(ch, exclude) {
	var targets = [0, mixer['time']['position']];
	if (mixer['time']['duration']) { targets.push(mixer['time']['duration']); }
	$.each(mixer, function (c, m) {
		if (!/^[0-9]+$/.test(c) || !m.media || !m.media.out) { return; }
		m.media.out.forEach(function (take) {
			if (!take || take === exclude) { return; }
			targets.push(take.startTime);
			targets.push(take.startTime + (take.duration || 0));
		});
	});
	return targets;
}

function studioSnap(value, targets, threshold) {
	var best = value;
	var bestd = threshold;
	targets.forEach(function (t) {
		var d = Math.abs(t - value);
		if (d < bestd) { bestd = d; best = t; }
	});
	return best;
}

function studioCanvasHit(canvas, clientX) {
	var ch = studioCanvasChannel(canvas);
	if (!ch) { return null; }
	var rect = canvas.getBoundingClientRect();
	if (!rect.width) { return null; }
	var view = studioTimelineView();
	var x = clientX - rect.left;
	// the take's time and its pixels come from the same visible window, so a
	// zoomed lane still selects, moves and trims the clip under the pointer
	var t = studioTimelineTimeAt(canvas, clientX);
	var tpp = view.span / rect.width;
	var takes = (mixer[ch] && mixer[ch].media && mixer[ch].media.out) || [];
	for (var i = takes.length - 1; i >= 0; i--) {
		var take = takes[i];
		if (!take || take.status == 'recording') { continue; }
		var end = take.startTime + (take.duration || 0);
		if (t >= take.startTime - (6 * tpp) && t <= end + (6 * tpp)) {
			var mode = 'move';
			if (take.duration) {
				if (Math.abs(x - studioTimelineXAt(canvas, take.startTime)) < 8) { mode = 'trim-start'; }
				else if (Math.abs(x - studioTimelineXAt(canvas, end)) < 8) { mode = 'trim-end'; }
			}
			return { ch: ch, take: take, mode: mode, tpp: tpp, x: clientX, t: t,
				startTime: take.startTime, startDur: take.duration || 0, startOffset: take.offset || 0 };
		}
	}
	return null;
}

// A press on empty lane space has no take to measure against, so a loop track
// turns the pointer into a timeline position: the window rect carries the view,
// so the same song-scale multiplication reads the visible window.
function studioCanvasTime(canvas, clientX) {
	var rect = studioTimelineWindowRect(canvas);
	if (!rect.width) { return 0; }
	var duration = studioTimelineDuration();
	var t = ((clientX - rect.left) / rect.width) * duration;
	return Math.max(0, Math.min(duration, t));
}

function studioRemoveTake(ch, take) {
	var media = mixer[ch] && mixer[ch].media;
	if (!media || !media.out) { return; }
	if (take.track) {
		if (!take.track.paused) { try { take.track.pause(); } catch (e) {} }
		if (take.track.parentNode) { take.track.parentNode.removeChild(take.track); }
	}
	media.out = media.out.filter(function (t) { return t !== take; });
	studioReindexTakes(ch);
	if (studioSelectedTake && studioSelectedTake.take === take) { studioSelectedTake = null; }
	studioDrawChannel(ch);
	studioSaver();
	studioTakesChanged();
}

function studioReindexTakes(ch) {
	var media = mixer[ch] && mixer[ch].media;
	if (!media || !media.out) { return; }
	// element ids must match the array positions the server stores files by
	media.out.forEach(function (t, i) { if (t && t.track) { t.track.id = 'studio_channel_' + ch + '_' + i; } });
}

// Cut a note list at a beat. A note that spans the cut becomes two: the left
// keeps its attack and stops on the cut, the right starts on the cut with what
// duration was left.
function studioNoteSplit(notes, at) {
	var left = [], right = [];
	(notes || []).forEach(function (note) {
		if (!note) { return; }
		var t = Number(note.t) || 0;
		var d = Math.max(0, Number(note.d) || 0);
		var copy = function (t2, d2) { return { n: note.n, t: t2, d: Math.max(0.015625, d2), v: note.v }; };
		if (t >= at - 1e-9) { right.push(copy(t - at, d)); }
		else if (t + d > at + 1e-9) {
			left.push(copy(t, at - t));
			right.push(copy(0, t + d - at));
		}
		else { left.push(copy(t, d)); }
	});
	return { left: left, right: right };
}

// Razor: cut a clip in two at timeline position t. Both halves share the source;
// the right half is a new in-point into it. A note clip instead cuts its notes
// at the split beat, and each half is rendered from its own notes.
function studioSplitTake(ch, take, t) {
	var media = mixer[ch] && mixer[ch].media;
	if (!media || !media.out) { return null; }
	var index = media.out.indexOf(take);
	if (index == -1) { return null; }
	var end = take.startTime + (take.duration || 0);
	if (t <= take.startTime + 0.02 || t >= end - 0.02) { return null; }

	var noteSplit = !!take.note_clip;
	var bpm = studioKnobNumber(mixer['time'] && mixer['time']['bpm'], 120) || 120;
	var beat = 60 / bpm;
	var splitBeat = noteSplit ? Math.max(0, (t - take.startTime) / beat) : 0;
	var halves = noteSplit ? studioNoteSplit(take.notes || [], splitBeat) : null;

	var right = {
		uuid: take.uuid || null,
		startTime: t,
		offset: (take.offset || 0) + (t - take.startTime),
		duration: end - t,
		status: 'stop',
		src: take.src,
		encoding: take.encoding
	};
	// A printed take already carries its Out pedals in its audio, and both
	// halves index the same printed buffer, so the right half must not run the
	// chain a second time on playback.
	if (!noteSplit && take.printed) { right.printed = true; }
	if (!noteSplit && take.video_printed) { right.video_printed = true; }
	if (!noteSplit && take.buffer) { right.buffer = take.buffer; }
	// A razor cut ends the looper behaviour: both halves become ordinary clips.
	take.loop = false;
	right.loop = false;
	// A saved clip already has a server file, so both halves reference it. An
	// unsaved clip has to carry its blob so both halves get uploaded.
	if (!noteSplit && !take.uuid) { right.data = take.data; }
	// Both note halves get their own length and a fresh engine id; their notes
	// are cut at the split beat and re-rendered below.
	if (noteSplit) {
		right.uuid = null;
		right.src = null;
		delete right.data;
		right.encoding = 'audio/wav';
		right.note_clip = 1;
		right.notes = halves.right;
		right.patch = take.patch || null;
		right.beats = Math.max(0, studioNoteClipBeats(take) - splitBeat);
		right.duration = right.beats * beat;
		right.clip_id = studioNoteClipId();
	}

	var el = document.createElement('video');
	el.className = 'studio_video';
	el.style.display = 'none';
	el.preload = 'auto';
	if (take.src) { el.src = take.src; }
	studioDom('#studio_track_container').append(el);
	right.track = el;

	if (noteSplit) {
		take.notes = halves.left;
		take.beats = splitBeat;
		take.duration = splitBeat * beat;
		take.clip_id = studioNoteClipId();
		take.note_clip = 1;
	}
	else {
		take.duration = t - take.startTime;
	}
	media.out.splice(index + 1, 0, right);
	studioReindexTakes(ch);
	if (noteSplit) {
		studioNoteClipRerender(ch, take);
		studioNoteClipRerender(ch, right);
	}
	studioTakesChanged();
	return right;
}

// ---- the clip menu ----------------------------------------------------------

function studioClipMenuRow(menu, command, label, disabled) {
	$('<button type="button" class="studio_menu_row"></button>')
		.attr('data-command', command)
		.text(label)
		.prop('disabled', !!disabled)
		.appendTo(menu);
}

// The drum loop section of a track menu: one row per saved loop, or a single
// disabled row that says the library is empty. The row's index is looked up in
// the published library when it is clicked.
function studioLoopMenuRows(menu) {
	$('<div class="studio_menu_head"></div>').text(studioLayoutText('Add drum loop')).appendTo(menu);
	var library = (typeof studioDrumsLoopLibrary === 'function') ? studioDrumsLoopLibrary() : [];
	if (!library.length) {
		$('<button type="button" class="studio_menu_row" disabled></button>')
			.text(studioLayoutText('No saved loops'))
			.appendTo(menu);
		return;
	}
	library.forEach(function (item, index) {
		if (!item || !item.name) { return; }
		$('<button type="button" class="studio_menu_row studio_drums_loop_row"></button>')
			.attr('data-loop', index)
			.text(item.name)
			.appendTo(menu);
	});
}

// ---- the saved synth loop library ------------------------------------------
//
// A synth loop is the sequencer grid plus the patch it played. The panel
// publishes the saved list and the song setting keeps it, exactly as the drum
// loops do; the track menu can then place one as an editable note clip.

function studioSynthLoopLibrary() {
	var library = window.jawnos_studio_synth_loops;
	if (!library || typeof library.length !== 'number') {
		library = [];
		window.jawnos_studio_synth_loops = library;
	}
	return library;
}

function studioSynthLoopPersist() {
	studioSaveSettings([{ setting: 'synth_loops', value: JSON.stringify(studioSynthLoopLibrary()) }]);
}

function studioSynthLoopOptions() {
	var select = studioDom('#studio_synth_loops');
	if (!select.length) { return; }
	var chosen = select.val();
	select.empty();
	select.append($('<option></option>').attr('value', '').text(studioLayoutText('No saved loop')));
	studioSynthLoopLibrary().forEach(function (item, index) {
		if (!item || !item.name) { return; }
		select.append($('<option></option>').attr('value', String(index)).text(item.name));
	});
	if (chosen !== null && chosen !== undefined && select.find('option[value="' + chosen + '"]').length) {
		select.val(chosen);
	}
}

function studioSynthChosenLoop() {
	var select = studioDom('#studio_synth_loops');
	if (!select.length) { return null; }
	var index = parseInt(select.val(), 10);
	var library = studioSynthLoopLibrary();
	if (!(index >= 0) || !library[index]) { return null; }
	return library[index];
}

// The sequencer grid in beats: step n is n/rate seconds from the loop start,
// each lit cell is its row above the root, and the grid's own steps/rate give
// the clip length. The gate is the sequencer's own 0.6 of a step.
function studioSynthSeqNotes(seq, bpm) {
	var beat = 60 / (studioKnobNumber(bpm, 120) || 120);
	var rate = Math.max(0.5, studioKnobNumber(seq.rate, 8) || 8);
	var steps = Math.max(1, Math.round(studioKnobNumber(seq.steps, 16) || 16));
	var rows = Math.max(1, Math.round(studioKnobNumber(seq.rows, 13) || 13));
	var root = Math.round(studioKnobNumber(seq.root, 60) || 60);
	var cells = seq.cells || {};
	var stepSeconds = 1 / rate;
	var gateSeconds = 0.6 / rate;
	var notes = [];
	for (var row = 0; row < rows; row++) {
		for (var step = 0; step < steps; step++) {
			if (!cells[row + ':' + step]) { continue; }
			notes.push({
				n: root + row,
				t: (step * stepSeconds) / beat,
				d: gateSeconds / beat,
				v: 0.85
			});
		}
	}
	notes.sort(function (a, b) { return (a.t - b.t) || (a.n - b.n); });
	return { notes: notes, beats: (steps * stepSeconds) / beat };
}

// Save the current grid and patch under a name; editing the sequencer afterwards
// cannot change the saved loop.
function studioSynthSaveLoop() {
	var synth = window.jawnosSynth;
	if (!synth || !synth.seq || typeof synth.seq.get !== 'function') { return false; }
	var name = String(studioDom('#studio_synth_save_name').val() || '').trim();
	if (!name) { return false; }
	var seq = synth.seq.get();
	var bpm = studioKnobNumber(mixer['time'] && mixer['time']['bpm'], 120) || 120;
	var grid = studioSynthSeqNotes(seq, bpm);
	var library = studioSynthLoopLibrary();
	library.push({
		name: name,
		patch: (typeof synth.getPatch === 'function') ? synth.getPatch() : null,
		notes: grid.notes,
		beats: grid.beats,
		seq: seq
	});
	studioSynthLoopPersist();
	studioSynthLoopOptions();
	studioDom('#studio_synth_loops').val(String(library.length - 1));
	return true;
}

// Load a saved grid back into the sequencer and its rate/steps selects, then
// ask the panel to rebuild the cells.
function studioSynthLoadLoop() {
	var item = studioSynthChosenLoop();
	var synth = window.jawnosSynth;
	if (!item || !synth || !synth.seq) { return false; }
	var seq = item.seq || {};
	if (typeof synth.seq.set === 'function') {
		synth.seq.set({ rate: seq.rate, steps: seq.steps, root: seq.root });
	}
	if (typeof synth.seq.setCells === 'function') { synth.seq.setCells(seq.cells || {}); }
	var grid = (typeof synth.seq.get === 'function') ? synth.seq.get() : {};
	$('.synth_seq_rate').val(String(grid.rate));
	$('.synth_seq_steps').val(String(grid.steps));
	$(document).trigger('jawnos_synth_panel');
	return true;
}

function studioSynthDeleteLoop() {
	var select = studioDom('#studio_synth_loops');
	var index = parseInt(select.val(), 10);
	var library = studioSynthLoopLibrary();
	if (!(index >= 0) || !library[index]) { return false; }
	library.splice(index, 1);
	studioSynthLoopPersist();
	studioSynthLoopOptions();
	return true;
}

$(document).on('click', '#studio_synth_save_loop', function (e) {
	e.preventDefault();
	studioSynthSaveLoop();
});

$(document).on('click', '#studio_synth_load_loop', function (e) {
	e.preventDefault();
	studioSynthLoadLoop();
});

$(document).on('click', '#studio_synth_delete_loop', function (e) {
	e.preventDefault();
	studioSynthDeleteLoop();
});

// The panel may be inserted after this file runs, so the list is filled on the
// same event that rebuilds its sequencer grid.
$(document).on('jawnos_synth_panel', function () { studioSynthLoopOptions(); });
$(function () { studioSynthLoopOptions(); });

// A saved synth loop becomes an editable note clip at the clicked time: the
// notes and patch are the source of truth, and the rendered WAV is its cache.
function studioSynthInsertLoop(ch, at, item) {
	ch = String(ch);
	if (!item || !item.name) { return null; }
	var m = mixer[ch];
	if (!m) { return null; }
	if (!m.media) { m.media = {}; }
	if (!m.media.out) { m.media.out = []; }
	var el = document.createElement('video');
	el.className = 'studio_video';
	el.style.display = 'none';
	el.preload = 'auto';
	studioDom('#studio_track_container').append(el);
	var patch = item.patch ? JSON.parse(JSON.stringify(item.patch)) : null;
	if (!patch && window.jawnosSynth && typeof window.jawnosSynth.getPatch === 'function') {
		patch = window.jawnosSynth.getPatch();
	}
	var take = {
		uuid: null,
		startTime: Math.max(0, at || 0),
		offset: 0,
		duration: 0,
		status: 'stop',
		note_clip: 1,
		notes: JSON.parse(JSON.stringify(item.notes || [])),
		patch: patch,
		beats: Number(item.beats) || 0,
		clip_id: studioNoteClipId(),
		loop: true,
		encoding: 'audio/wav',
		track: el
	};
	take.duration = studioNoteClipSeconds(take);
	m.media.out.push(take);
	studioReindexTakes(ch);
	mixer['time']['duration'] = Math.max(mixer['time']['duration'] || 0, take.startTime + take.duration);
	studioNoteClipLoad(take).then(function () { studioDrawChannel(ch); });
	studioSelectedTake = { ch: ch, take: take };
	studioSaver();
	studioDrawChannel(ch);
	studioTakesChanged();
	return take;
}

// The synth loop section of a loop track's menu, beside the drum loops.
function studioSynthLoopMenuRows(menu) {
	$('<div class="studio_menu_head"></div>').text(studioLayoutText('Add synth loop')).appendTo(menu);
	var library = studioSynthLoopLibrary();
	if (!library.length) {
		$('<button type="button" class="studio_menu_row" disabled></button>')
			.text(studioLayoutText('No saved loops'))
			.appendTo(menu);
		return;
	}
	library.forEach(function (item, index) {
		if (!item || !item.name) { return; }
		$('<button type="button" class="studio_menu_row studio_synth_loop_row"></button>')
			.attr('data-synth-loop', index)
			.text(item.name)
			.appendTo(menu);
	});
}

// What a copy keeps: everything needed to place the clip again on any track.
// A saved clip points at its file by uuid; an unsaved one carries its blob. A
// note clip's notes travel instead of its rendered cache.
function studioClipSnapshot(take) {
	if (!take) { return null; }
	return {
		src: take.src,
		uuid: take.uuid || null,
		data: take.data,
		buffer: take.buffer,
		offset: take.offset || 0,
		duration: take.duration || 0,
		encoding: take.encoding,
		loop: !!take.loop,
		printed: !!take.printed,
		video_printed: !!take.video_printed,
		note_clip: take.note_clip ? 1 : 0,
		notes: take.notes ? JSON.parse(JSON.stringify(take.notes)) : null,
		patch: take.patch ? JSON.parse(JSON.stringify(take.patch)) : null,
		beats: take.beats || 0
	};
}

function studioClipMenu(hit, px, py) {
	studioDom('.studio_menu').remove();
	studioClipMenuTarget = { ch: hit.ch, take: hit.take, t: hit.t };
	var menu = $('<div class="studio_menu studio_clip_menu"></div>').attr('data-channel', hit.ch);
	$('<div class="studio_menu_head"></div>').text(studioLayoutText('Clip')).appendTo(menu);
	studioClipMenuRow(menu, 'split', studioLayoutText('Split'), false);
	studioClipMenuRow(menu, 'cut', studioLayoutText('Cut'), false);
	studioClipMenuRow(menu, 'copy', studioLayoutText('Copy'), false);
	// Paste needs a snapshot, so it reads disabled until something is copied
	studioClipMenuRow(menu, 'paste', studioLayoutText('Paste'), !studioClipboard);
	// A note-backed clip opens its notes in the sixth panel; an ordinary audio
	// take has none, so there is no row to offer.
	if (hit.take.note_clip || hit.take.notes) {
		studioClipMenuRow(menu, 'notes', studioLayoutText('Notes'), false);
	}
	$('<div class="studio_menu_head"></div>').text(studioLayoutText('Take')).appendTo(menu);
	studioClipMenuRow(menu, 'delete', studioLayoutText('Delete'), false);
	studioClipMenuRow(menu, 'bounce', studioLayoutText('Bounce'), false);
	// Only a loop track takes a drum or synth loop; another track keeps the clip
	// menu.
	var loopTrack = mixer[hit.ch] && mixer[hit.ch].armed && mixer[hit.ch].armed.state == 'loop';
	if (loopTrack) {
		studioLoopMenuRows(menu);
		studioSynthLoopMenuRows(menu);
	}
	$('body').append(menu);
	var margin = 6;
	var left = Math.min(px, $(window).width() - menu.outerWidth() - margin);
	var top = Math.min(py, $(window).height() - menu.outerHeight() - margin);
	menu.css({ left: Math.max(margin, left), top: Math.max(margin, top) });
}

// A loop track with no take under the pointer still gets a menu: it offers the
// saved drum and synth loops and nothing else.
function studioLoopMenu(ch, at, px, py) {
	studioDom('.studio_menu').remove();
	studioClipMenuTarget = { ch: ch, take: null, t: at };
	var menu = $('<div class="studio_menu studio_clip_menu studio_drum_loop_menu"></div>').attr('data-channel', ch);
	studioLoopMenuRows(menu);
	studioSynthLoopMenuRows(menu);
	$('body').append(menu);
	var margin = 6;
	var left = Math.min(px, $(window).width() - menu.outerWidth() - margin);
	var top = Math.min(py, $(window).height() - menu.outerHeight() - margin);
	menu.css({ left: Math.max(margin, left), top: Math.max(margin, top) });
}

// Build the take beside the split's right half: a hidden media element in the
// track container, then the object in the channel's list. A looping snapshot
// pastes as an ordinary clip.
function studioPasteTake(ch, t) {
	if (!studioClipboard) { return null; }
	var m = mixer[ch];
	if (!m) { return null; }
	if (!m.media) { m.media = {}; }
	if (!m.media.out) { m.media.out = []; }
	var clip = studioClipboard;
	var pasted = {
		uuid: clip.note_clip ? null : (clip.uuid || null),
		startTime: Math.max(0, t),
		offset: clip.offset || 0,
		duration: clip.duration || 0,
		status: 'stop',
		src: clip.note_clip ? null : clip.src,
		encoding: clip.encoding,
		loop: false
	};
	// A copied note clip carries its notes and patch, gets a fresh engine id and
	// is rendered from them; its rendered blob is never copied.
	if (clip.note_clip) {
		pasted.note_clip = 1;
		pasted.notes = clip.notes ? JSON.parse(JSON.stringify(clip.notes)) : [];
		pasted.patch = clip.patch ? JSON.parse(JSON.stringify(clip.patch)) : null;
		pasted.beats = clip.beats || 0;
		pasted.clip_id = studioNoteClipId();
		pasted.duration = studioNoteClipSeconds(pasted) || pasted.duration;
	}
	// A copied printed take is already wet, so it keeps that flag and its
	// rendered buffer; otherwise the copy would run the Out chain again.
	if (!clip.note_clip && clip.printed) { pasted.printed = true; }
	if (!clip.note_clip && clip.video_printed) { pasted.video_printed = true; }
	if (!clip.note_clip && clip.buffer) { pasted.buffer = clip.buffer; }
	// A saved clip already has a server file; an unsaved one must carry its blob
	// so the pasted copy gets uploaded too. A note clip carries neither.
	if (!clip.note_clip) {
		if (!clip.uuid) { pasted.data = clip.data; }
	}

	var el = document.createElement('video');
	el.className = 'studio_video';
	el.style.display = 'none';
	el.preload = 'auto';
	if (clip.src) { el.src = clip.src; }
	studioDom('#studio_track_container').append(el);
	pasted.track = el;

	m.media.out.push(pasted);
	studioReindexTakes(ch);
	if (pasted.note_clip) { studioNoteClipRerender(ch, pasted); }
	mixer['time']['duration'] = Math.max(mixer['time']['duration'] || 0, pasted.startTime + (pasted.duration || 0));
	studioSelectedTake = { ch: ch, take: pasted };
	studioDrawChannel(ch);
	studioSaver();
	studioTakesChanged();
	return pasted;
}

$(document).on('contextmenu', '.track', function (e) {
	var hit = studioCanvasHit(this, e.clientX);
	if (!hit) { return; }
	e.preventDefault();
	studioSelectedTake = { ch: hit.ch, take: hit.take };
	studioDrawChannel(hit.ch);
	studioClipMenu(hit, e.clientX, e.clientY);
});

// A loop track that has no take under the pointer is the other place a saved
// drum loop can land. The first handler above has already declined the press
// (no take), so this one owns the menu and its click time.
$(document).on('contextmenu', '.track', function (e) {
	if (studioCanvasHit(this, e.clientX)) { return; }
	var ch = studioCanvasChannel(this);
	var loopTrack = mixer[ch] && mixer[ch].armed && mixer[ch].armed.state == 'loop';
	if (!loopTrack) { return; }
	e.preventDefault();
	studioLoopMenu(ch, studioCanvasTime(this, e.clientX), e.clientX, e.clientY);
});

$(document).on('click', '.studio_clip_menu .studio_menu_row', function (e) {
	e.preventDefault();
	var row = $(this);
	if (row.prop('disabled')) { return; }
	var loop = row.attr('data-loop');
	var synthLoop = row.attr('data-synth-loop');
	var hit = studioClipMenuTarget;
	if (loop !== undefined) {
		studioDom('.studio_menu').remove();
		studioClipMenuTarget = null;
		if (!hit || typeof studioDrumsInsertLoop !== 'function') { return; }
		var item = studioDrumsLoopLibrary()[parseInt(loop, 10)];
		if (item) { studioDrumsInsertLoop(hit.ch, hit.t, item); }
		return;
	}
	if (synthLoop !== undefined) {
		studioDom('.studio_menu').remove();
		studioClipMenuTarget = null;
		if (!hit) { return; }
		var synthItem = studioSynthLoopLibrary()[parseInt(synthLoop, 10)];
		if (synthItem) { studioSynthInsertLoop(hit.ch, hit.t, synthItem); }
		return;
	}
	var command = row.attr('data-command');
	studioDom('.studio_menu').remove();
	studioClipMenuTarget = null;
	if (!hit || !hit.take) { return; }
	if (command == 'split') {
		studioSplitTake(hit.ch, hit.take, hit.t);
		studioDrawChannel(hit.ch);
		studioSaver();
	}
	else if (command == 'copy') {
		studioClipboard = studioClipSnapshot(hit.take);
	}
	else if (command == 'cut') {
		studioClipboard = studioClipSnapshot(hit.take);
		studioRemoveTake(hit.ch, hit.take);
	}
	else if (command == 'paste') {
		studioPasteTake(hit.ch, hit.t);
	}
	else if (command == 'notes') {
		if (typeof window.studioNotesOpen === 'function') { window.studioNotesOpen(hit.ch, hit.take); }
	}
	else if (command == 'delete') {
		studioRemoveTake(hit.ch, hit.take);
	}
	else if (command == 'bounce') {
		// A video take has no audio pedal chain to print; its bounce is the
		// video board, rendered by the engine and muxed with the printed audio.
		var videoTake = !!(hit.take.encoding && String(hit.take.encoding).indexOf('video') !== -1);
		var bounced = videoTake
			? studioVideoBounceTake(hit.ch, hit.take, hit.take.startTime, hit.take.startTime + (hit.take.duration || 0))
			: studioBounceTake(hit.ch, hit.take);
		if (bounced && typeof bounced.then === 'function') {
			bounced.then(function (ok) {
				if (!ok || videoTake) { return; }
				delete hit.take.note_clip;
				delete hit.take.notes;
				studioSaver();
			});
		}
	}
});

// One menu on screen at a time: the next press elsewhere, Escape, or any scroll
// puts it away (the Clothesline menu's rules).
$(document).on('pointerdown', function (e) {
	if ($(e.target).closest('.studio_menu').length) { return; }
	studioDom('.studio_menu').remove();
	studioClipMenuTarget = null;
});

$(document).on('keydown', function (e) {
	if (e.key == 'Escape' && studioDom('.studio_menu').length) {
		studioDom('.studio_menu').remove();
		studioClipMenuTarget = null;
	}
});

window.addEventListener('scroll', function () {
	studioDom('.studio_menu').remove();
	studioClipMenuTarget = null;
}, true);

// Carry a take to another lane: the take object moves, it is never copied.
// Both channels are reindexed because the media element ids follow the array
// positions the server stores files by.
function studioMoveTake(take, from, to) {
	if (!take || !from || !to || from == to) { return false; }
	if (take.status == 'recording') { return false; }
	var media = mixer[from] && mixer[from].media;
	var target = mixer[to] && mixer[to].media;
	if (!media || !media.out || !target) { return false; }
	var index = media.out.indexOf(take);
	if (index == -1) { return false; }
	if (!target.out) { target.out = []; }
	media.out.splice(index, 1);
	target.out.push(take);
	studioReindexTakes(from);
	studioReindexTakes(to);
	if (studioSelectedTake && studioSelectedTake.take === take) { studioSelectedTake = { ch: to, take: take }; }
	return true;
}

$(document).on('pointerdown', '.track', function (e) {
	// only the primary button starts a drag or changes the selection; the
	// right button belongs to the clip menu
	if (e.button !== 0) { return; }
	var hit = studioCanvasHit(this, e.originalEvent.clientX);
	if (!hit) {
		studioSelectedTake = null;
		studioDrawChannel(studioCanvasChannel(this));
		return;
	}
	studioSelectedTake = { ch: hit.ch, take: hit.take };
	studioTakeDrag = hit;
	studioDrawChannel(hit.ch);
});

$(document).on('pointermove', function (e) {
	if (!studioTakeDrag) { return; }
	var d = studioTakeDrag;
	var take = d.take;
	var dt = (e.originalEvent.clientX - d.x) * d.tpp;
	var targets = studioSnapTargets(d.ch, take);
	var threshold = d.tpp * 7;

	if (d.mode == 'move') {
		take.startTime = Math.max(0, studioSnap(d.startTime + dt, targets, threshold));
		// which lane is under the pointer? a drop there carries the take over
		var under = document.elementFromPoint ? document.elementFromPoint(e.originalEvent.clientX, e.originalEvent.clientY) : null;
		var lane = (under && under.closest) ? under.closest('.track') : null;
		var over = lane ? studioCanvasChannel(lane) : null;
		if (over && !mixer[over]) { over = null; }
		if (over != d.over) {
			var was = d.over;
			d.over = over;
			if (was && was != d.ch) { studioDrawChannel(was); }
			if (over && over != d.ch) { studioDrawChannel(over); }
		}
	}
	else if (d.mode == 'trim-end') {
		var srcDur = Infinity;
		if (take.buffer && isFinite(take.buffer.duration)) { srcDur = take.buffer.duration; }
		else if (take.track && isFinite(take.track.duration)) { srcDur = take.track.duration; }
		var maxDur = isFinite(srcDur) ? (srcDur - (take.offset || 0)) : Infinity;
		var end = studioSnap(d.startTime + d.startDur + dt, targets, threshold);
		take.duration = Math.max(0.05, Math.min(maxDur, end - take.startTime));
	}
	else if (d.mode == 'trim-start') {
		var newStart = Math.min(d.startTime + d.startDur - 0.05, d.startTime + dt);
		newStart = Math.max(0, studioSnap(newStart, targets, threshold));
		var delta = newStart - d.startTime;
		if (d.startOffset + delta < 0) { newStart = d.startTime - d.startOffset; delta = newStart - d.startTime; }
		take.startTime = newStart;
		take.offset = d.startOffset + delta;
		take.duration = Math.max(0.05, d.startDur - delta);
	}
	mixer['time']['duration'] = Math.max(mixer['time']['duration'] || 0, take.startTime + (take.duration || 0));
	studioDrawChannel(d.ch);
	e.preventDefault();
});

$(document).on('pointerup', function () {
	if (!studioTakeDrag) { return; }
	var d = studioTakeDrag;
	studioTakeDrag = null;
	var from = d.ch;
	var to = d.over;
	// a drop on another lane moves the one take; a recording take stays put
	if (d.mode == 'move' && to && to != from) { studioMoveTake(d.take, from, to); }
	studioDrawChannel(from);
	if (to && to != from) { studioDrawChannel(to); }
	studioSaver();
	studioTakesChanged();
});

// double-click = razor cut at the clicked point
$(document).on('dblclick', '.track', function (e) {
	var hit = studioCanvasHit(this, e.originalEvent.clientX);
	if (!hit) { return; }
	studioSelectedTake = { ch: hit.ch, take: hit.take };
	studioSplitTake(hit.ch, hit.take, hit.t);
	studioDrawChannel(hit.ch);
	studioSaver();
});

$(document).on('keydown', function (e) {
	if (!studioSelectedTake) { return; }
	var tag = (e.target.tagName || '').toLowerCase();
	if (tag == 'input' || tag == 'textarea') { return; }
	// Ctrl+S is Save; only the bare key splits the selected take.
	if (e.ctrlKey || e.metaKey) { return; }
	if (e.key == 'Delete' || e.key == 'Backspace') {
		studioRemoveTake(studioSelectedTake.ch, studioSelectedTake.take);
		e.preventDefault();
	}
	else if (e.key == 's' || e.key == 'S') {
		var ch = studioSelectedTake.ch;
		studioSplitTake(ch, studioSelectedTake.take, mixer['time']['position']);
		studioDrawChannel(ch);
		studioSaver();
		e.preventDefault();
	}
});

// ---- pedal / channel selection ---------------------------------------------

$(document).on('click', '.channel, .studio_track_panel', function (e) {
	if ($(e.target).is('input, button, img, canvas, video, .armed')) { return; }
	var w = studioWindowActivate(this);
	studioPick(w, '.channel, .studio_track_panel').removeClass('selected_channel');
	$(this).addClass('selected_channel');
	var ch = ($(this).attr('class') || '').match(/channel_(\d+)/);
	var pick = ch ? ch[1] : $(this).attr('channel');
	if (pick) {
		studioSelectedChannel = pick;
		studioView(w).selectedChannel = pick;
	}
});

$(document).on('click', '.channel_fx_pedal, .channel_fx_text', function () {
	var w = studioWindowActivate(this);
	var holder = $(this).closest('.channel_fx');
	if (holder.attr('channel')) {
		studioSelectedChannel = holder.attr('channel');
		studioView(w).selectedChannel = holder.attr('channel');
	}
	var name = $(this).attr('hint');
	if (name) { studioRevealPedal(name); }
});

// Bring an inserted pedal's row into view: open the pedalboard on the chain that
// holds it, scroll the rack to it and flag it, so a channel badge leads you to
// its controls. A palette effect can be the same kind under another name
// (reverb vs reverb2), so a miss falls back to the row of that kind.
function studioRevealPedal(name) {
	var ch = studioPaletteChannel();
	var c = studioAudio.channels[ch];
	if (c) {
		var chain = c.insertByName[name] ? 'in' : (c.outInsertByName[name] ? 'out' : studioChannelChain(ch));
		studioSetChannelChain(ch, chain);
	}
	studioPedalboardOpen(true);
	var row = studioDom('#studio_pedalboard_rack .studio_rack_tile[insert="' + name + '"]');
	if (!row.length) {
		row = studioDom('#studio_pedalboard_rack .studio_rack_tile').filter(function () {
			return studioEffectKind($(this).attr('insert')) === studioEffectKind(name);
		}).first();
	}
	if (!row.length) { return; }
	var rack = studioDom('#studio_pedalboard_rack');
	var top = row.position().top + rack.scrollTop() - 8;
	rack.stop().animate({ scrollTop: Math.max(0, top) }, 200);
	row.addClass('pedal_revealed');
	clearTimeout(studioRevealPedal.timer);
	studioRevealPedal.timer = setTimeout(function () { row.removeClass('pedal_revealed'); }, 1600);
}

$(document).on('click', '#studio_new', function() {
	// A new song starts from nothing: forget the previous song's local copy
	// before the window is rebuilt, or studioRetriever() restores its tracks,
	// master rack, drums and tempo into the blank song.
	if (typeof studioSongDiscard === 'function') { studioSongDiscard(); }
	// The song's selection is part of its state too, not the window's.
	studioSelectedChannel = 1;
	studioDom('#studio').attr('uuid','').attr('name','');
	studioInit({ uuid: 'new', settings: [ { 'setting': 'last_song', 'value': 'new' }, { 'setting': 'channel_count', 'value': '1' } ] }, this);
	studioDom('#studio_song_select').val('none');
});

// The board is a row of the Tracks panel, not a sheet over it: it is drawn
// right under the track whose chain it holds. The row element is the one the
// selection and the FX button name, so a channel with no row left (a delete)
// has nothing to sit under.
function studioPedalboardTrackRow() {
	var ch = parseInt(studioSelectedChannel, 10);
	if (!(ch > 0)) { return $(); }
	return studioDom('#studio_track_row_' + ch).first();
}

function studioPedalboardPlace() {
	var row = studioPedalboardTrackRow();
	if (!row.length) { return false; }
	studioDom('#pedalboard')
		.addClass('studio_board_inline')
		.attr('data-channel', parseInt(studioSelectedChannel, 10))
		.insertAfter(row);
	return true;
}

// The board follows the selection while it is open: a click on another track,
// FX, a remote select or a delete all end here. If the track it was under is
// gone, it closes rather than hanging under a row that no longer exists.
function studioPedalboardFollow() {
	var board = studioDom('#pedalboard');
	if (!board.is(':visible')) { return false; }
	if (!studioPedalboardPlace()) { studioPedalboardOpen(false); return false; }
	return true;
}

// One path for the FX button and a channel badge: the board carries the selected
// track's chain, so it is drawn as it opens, and it is placed under that track's
// row in the Tracks panel.
function studioPedalboardOpen(show) {
	var board = studioDom('#pedalboard');
	if (show === undefined) { show = !board.is(':visible'); }
	show = !!show;
	if (show) {
		board.show();
		studioPedalboardPlace();
		// The board opens on the mode it is set to (Audio after every close); the
		// video rack moves into its slot from the Video panel's home.
		if (typeof studioBoardModeApply === 'function') {
			studioBoardModeApply((typeof studioBoardMode !== 'undefined') ? studioBoardMode : 'audio');
		}
	}
	else {
		board.hide();
		// Closing returns the video rack to the Video panel and the board to Audio,
		// so the next open never starts half in Video mode.
		if (typeof studioBoardModeApply === 'function') { studioBoardModeApply('audio'); }
	}
	if (show && typeof studioRackRender === 'function') { studioRackRender(studioPaletteChannel()); }
	return show;
}

$(document).on('click', '#studio_toggle', function() {
	studioInit();
});


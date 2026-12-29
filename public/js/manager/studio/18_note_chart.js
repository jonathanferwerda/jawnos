// ===========================================================================
// The invisible note chart (job 00000588)
// ===========================================================================
// Every recorded take is read once, when its audio finishes decoding, and an
// invisible chart of the notes played is kept beside the song. Nothing is
// drawn: the Studio AI reads the chart's key (`chart.key`) and writes music in
// that key (see GET /manager/studio/companion). The server has the same maths
// in lib/JawnOS/Domain/StudioNotes.pm for a saved take's WAV, so the page and
// the house agree; this file is the browser's copy and posts a finished chart
// to POST /manager/studio/chart for a song that already has a uuid.
//
// The maths are kept free of the DOM so a test can run them under node:
//   studioNoteChartAnalyzeSamples(samples, rate, opts) -> chart (sync)
//   studioNoteChartAnalyzeBuffer(take, buffer, done, opts) -> chunked, async
// Chart shape: { version, duration, rate, start, segments[{t,d,notes,names,conf}],
//                chroma[12], key{tonic,mode,name,label,confidence,relative},
//                notes_heard[{midi,name,weight}] }
//
// Analysis grid: 4 kHz mono, 1024-sample Hann frames (256 ms), no overlap. A
// 1024-point radix-2 FFT (3.9 Hz bins) gives the magnitude spectrum; each
// candidate note is scored by the sum of its first four harmonics at their
// interpolated bins, so a guitar chord yields its notes and a single voice
// yields its pitch class. Key comes from the Krumhansl-Kessler major/minor
// profiles over the take's chroma.

var studioNoteChartNames = [ 'C', 'C#', 'D', 'D#', 'E', 'F', 'F#', 'G', 'G#', 'A', 'A#', 'B' ];
var studioNoteChartMajor = [ 6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88 ];
var studioNoteChartMinor = [ 6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17 ];
var studioNoteChartScaleMajor = [ 0, 2, 4, 5, 7, 9, 11 ];
var studioNoteChartScaleMinor = [ 0, 2, 3, 5, 7, 8, 10 ];
var studioNoteChartRate = 4000;
var studioNoteChartFrame = 2048;
var studioNoteChartHop = 1024;
var studioNoteChartMinMidi = 36;
var studioNoteChartMaxMidi = 84;
var studioNoteChartGate = 0.008;
var studioNoteChartMaxSeconds = 180;
var studioNoteChartMaxSegments = 2048;

function studioNoteChartNoteName(n) {
	n = Math.round(Number(n));
	if (!isFinite(n)) { return ''; }
	return studioNoteChartNames[((n % 12) + 12) % 12] + (Math.floor(n / 12) - 1);
}

function studioNoteChartMidiHz(n) {
	return 440 * Math.pow(2, (n - 69) / 12);
}

function studioNoteChartRound(v, places) {
	places = (places === undefined) ? 3 : places;
	var f = Math.pow(10, places);
	return Math.round(v * f) / f;
}

// ---- key detection ---------------------------------------------------------

function studioNoteChartKeyScore(chroma, profile, tonic) {
	var n = 12, sx = 0, sy = 0, sxx = 0, syy = 0, sxy = 0;
	for (var i = 0; i < 12; i++) {
		var x = chroma[i] || 0;
		var y = profile[((i - tonic) % 12 + 12) % 12];
		sx += x; sy += y; sxx += x * x; syy += y * y; sxy += x * y;
	}
	var den = Math.sqrt((n * sxx - sx * sx) * (n * syy - sy * sy));
	if (!(den > 1e-12)) { return 0; }
	return (n * sxy - sx * sy) / den;
}

function studioNoteChartKey(chroma) {
	if (!chroma || chroma.length < 12) { return null; }
	var total = 0;
	for (var i = 0; i < 12; i++) { total += chroma[i] || 0; }
	if (!(total > 1e-9)) { return null; }
	var bestT = 0, bestM = 'major', bestScore = -2, second = -2;
	for (var m = 0; m < 2; m++) {
		var mode = m ? 'minor' : 'major';
		var profile = m ? studioNoteChartMinor : studioNoteChartMajor;
		for (var t = 0; t < 12; t++) {
			var score = studioNoteChartKeyScore(chroma, profile, t);
			if (score > bestScore) {
				second = bestScore;
				bestScore = score;
				bestT = t;
				bestM = mode;
			}
			else if (score > second) { second = score; }
		}
	}
	var relT = bestM === 'major' ? (bestT + 9) % 12 : (bestT + 3) % 12;
	var relM = bestM === 'major' ? 'minor' : 'major';
	var conf = bestScore < 0 ? 0 : bestScore;
	if (conf > 1) { conf = 1; }
	var margin = bestScore - second;
	if (margin < 0) { margin = 0; }
	return {
		tonic: bestT, mode: bestM,
		name: studioNoteChartNames[bestT],
		label: studioNoteChartNames[bestT] + ' ' + bestM,
		confidence: studioNoteChartRound(conf, 2),
		margin: studioNoteChartRound(margin, 2),
		relative: {
			tonic: relT, mode: relM,
			name: studioNoteChartNames[relT],
			label: studioNoteChartNames[relT] + ' ' + relM
		}
	};
}

// ---- FFT -------------------------------------------------------------------

var studioNoteChartPlans = {};

function studioNoteChartPlan(n) {
	if (studioNoteChartPlans[n]) { return studioNoteChartPlans[n]; }
	var bits = 0, x = n;
	while (x > 1) { x >>= 1; bits++; }
	if ((1 << bits) !== n) { throw new Error('studioNoteChartPlan needs a power of two'); }
	var rev = new Uint16Array(n);
	var cos = new Float64Array(n / 2), sin = new Float64Array(n / 2);
	for (var i = 0; i < n; i++) {
		var r = 0, v = i;
		for (var b = 0; b < bits; b++) { r = (r << 1) | (v & 1); v >>= 1; }
		rev[i] = r;
	}
	for (var k = 0; k < n / 2; k++) {
		var a = -2 * Math.PI * k / n;
		cos[k] = Math.cos(a);
		sin[k] = Math.sin(a);
	}
	var plan = { rev: rev, cos: cos, sin: sin, bits: bits };
	studioNoteChartPlans[n] = plan;
	return plan;
}

function studioNoteChartFft(plan, re, im, n) {
	var rev = plan.rev, cos = plan.cos, sin = plan.sin;
	for (var i = 0; i < n; i++) {
		var j = rev[i];
		if (j > i) {
			var tr = re[i], ti = im[i];
			re[i] = re[j]; im[i] = im[j];
			re[j] = tr; im[j] = ti;
		}
	}
	var size = 2;
	while (size <= n) {
		var half = size / 2, step = n / size;
		for (var start = 0; start < n; start += size) {
			for (var k = 0; k < half; k++) {
				var t = k * step;
				var wr = cos[t], wi = sin[t];
				var a = start + k, b = a + half;
				var xr = re[b] * wr - im[b] * wi;
				var xi = re[b] * wi + im[b] * wr;
				re[b] = re[a] - xr; im[b] = im[a] - xi;
				re[a] += xr; im[a] += xi;
			}
		}
		size *= 2;
	}
}

// ---- the analyser state machine --------------------------------------------

function studioNoteChartState(samples, rate, opts) {
	opts = opts || {};
	var target = studioNoteChartRate;
	var step = Math.max(1, Math.floor((rate || target) / target));
	var outRate = (rate || target) / step;
	var frame = studioNoteChartFrame, hop = studioNoteChartHop;
	var maxSeconds = (opts.max_seconds === undefined) ? studioNoteChartMaxSeconds : Number(opts.max_seconds);
	if (!(maxSeconds > 0)) { maxSeconds = studioNoteChartMaxSeconds; }
	if (maxSeconds > studioNoteChartMaxSeconds) { maxSeconds = studioNoteChartMaxSeconds; }
	var totalOut = Math.floor(samples.length / step) + (samples.length % step ? 1 : 0);
	var frames = totalOut <= frame ? (totalOut > 0 ? 1 : 0) : Math.ceil((totalOut - frame) / hop) + 1;
	if (frames < 1) { frames = 0; }
	var maxFrames = Math.ceil(maxSeconds * outRate / hop);
	if (frames > maxFrames) { frames = maxFrames; }
	var plan = studioNoteChartPlan(frame);
	var hann = new Float64Array(frame);
	for (var i = 0; i < frame; i++) {
		hann[i] = 0.5 - 0.5 * Math.cos(2 * Math.PI * i / (frame - 1));
	}
	var binHz = outRate / frame;
	var notes = [];
	for (var midi = studioNoteChartMinMidi; midi <= studioNoteChartMaxMidi; midi++) {
		var f0 = studioNoteChartMidiHz(midi);
		var bins = [];
		for (var h = 1; h <= 4; h++) {
			var f = f0 * h;
			if (f >= (outRate / 2 - binHz)) { break; }
			bins.push([ f / binHz, 1 / Math.pow(h, 1.3), h ]);
		}
		notes.push({ midi: midi, pc: ((midi % 12) + 12) % 12, bins: bins, f0_pos: f0 / binHz });
	}
	return {
		samples: samples, step: step, rate: outRate, originalRate: rate || target,
		frame: frame, hop: hop, binHz: binHz, plan: plan, hann: hann, notes: notes,
		frameCount: frames, nextFrame: 0, framesDone: 0,
		start: Number(opts.start) || 0,
		gate: (opts.gate === undefined) ? studioNoteChartGate : Number(opts.gate),
		block: new Float64Array(frame), windowed: new Float64Array(frame),
		re: new Float64Array(frame), im: new Float64Array(frame),
		mag: new Float64Array(frame / 2),
		scores: new Float64Array(128), fund: new Float64Array(128),
		chroma: new Float64Array(12), segments: [], cur: null,
		actualDuration: samples.length / (rate || target)
	};
}

function studioNoteChartClose(state) {
	var cur = state.cur;
	if (!cur) { return; }
	if ((cur.d || 0) >= 0.05) {
		state.segments.push({
			t: studioNoteChartRound(cur.t, 3),
			d: studioNoteChartRound(cur.d, 3),
			notes: cur.notes.slice(),
			names: cur.notes.map(function (n) { return studioNoteChartNoteName(n); }),
			bass: cur.bass,
			conf: studioNoteChartRound(cur.conf, 2)
		});
		if (state.segments.length > studioNoteChartMaxSegments) { state.segments.shift(); }
	}
	state.cur = null;
}

function studioNoteChartReadFrame(state) {
	var frame = state.frame, step = state.step, samples = state.samples;
	var base = state.nextFrame * state.hop * step;
	var block = state.block;
	if (base >= samples.length) { return false; }
	if (step === 1) {
		var n = Math.min(frame, samples.length - base);
		for (var i = 0; i < n; i++) { block[i] = samples[base + i]; }
		for (var p = n; p < frame; p++) { block[p] = 0; }
		return true;
	}
	for (var o = 0; o < frame; o++) {
		var start = base + o * step;
		if (start >= samples.length) { block[o] = 0; continue; }
		var sum = 0, cnt = 0;
		for (var s = 0; s < step; s++) {
			var at = start + s;
			if (at >= samples.length) { break; }
			sum += samples[at]; cnt++;
		}
		block[o] = cnt ? sum / cnt : 0;
	}
	return true;
}

// Process up to `limit` frames; returns true when the whole take is analysed.
function studioNoteChartStep(state, limit) {
	limit = limit || 64;
	var frame = state.frame;
	var hopDur = state.hop / state.rate;
	var half = frame / 2;
	for (var count = 0; count < limit && state.nextFrame < state.frameCount; count++) {
		if (!studioNoteChartReadFrame(state)) { state.nextFrame = state.frameCount; break; }
		var fi = state.nextFrame++;
		state.framesDone++;
		var block = state.block;
		var sum = 0, sum2 = 0, i;
		for (i = 0; i < frame; i++) { var v = block[i]; sum += v; sum2 += v * v; }
		var mean = sum / frame;
		var energy = sum2 / frame - mean * mean;
		var rms = energy > 0 ? Math.sqrt(energy) : 0;
		if (rms < state.gate) { studioNoteChartClose(state); continue; }
		var hann = state.hann, re = state.re, im = state.im;
		for (i = 0; i < frame; i++) {
			re[i] = (block[i] - mean) * hann[i];
			im[i] = 0;
		}
		studioNoteChartFft(state.plan, re, im, frame);
		var mag = state.mag, peak = 0;
		mag[0] = 0;
		for (var k = 1; k < half; k++) {
			var m = Math.sqrt(re[k] * re[k] + im[k] * im[k]);
			mag[k] = m;
			if (m > peak) { peak = m; }
		}
		if (peak <= 1e-9) { continue; }
		var scores = state.scores, fund = state.fund;
		for (i = 0; i < scores.length; i++) { scores[i] = 0; fund[i] = 0; }
		var topScore = 0;
		var list = state.notes;
		for (var ni = 0; ni < list.length; ni++) {
			var note = list[ni], score = 0, h1 = 0;
			var f0i = Math.floor(note.f0_pos);
			var peakOk = false;
			if (f0i >= 1 && f0i + 1 < half) {
				var pa = mag[f0i], pb = mag[f0i + 1];
				peakOk = (pa >= mag[f0i - 1] && pa >= pb) || (pb >= pa && pb >= mag[f0i + 2]);
			}
			if (peakOk) {
				for (var b = 0; b < note.bins.length; b++) {
					var bin = note.bins[b];
					var i0 = Math.floor(bin[0]);
					if (i0 < 1 || i0 >= half - 1) { continue; }
					var frac = bin[0] - i0;
					var mv = mag[i0] * (1 - frac) + mag[i0 + 1] * frac;
					if (bin[2] === 1) { h1 = mv; }
					score += mv * bin[1];
				}
			}
			scores[note.midi] = score;
			fund[note.midi] = h1;
			if (score > topScore) { topScore = score; }
		}
		var thr = topScore * 0.30;
		var bestPc = {};
		var lowMidi = null;
		for (ni = 0; ni < list.length; ni++) {
			note = list[ni];
			var midi = note.midi;
			if (!(scores[midi] >= thr)) { continue; }
			if (!(fund[midi] >= peak * 0.10)) { continue; }
			if (lowMidi === null || midi < lowMidi) { lowMidi = midi; }
			var pc = note.pc;
			if (bestPc[pc] === undefined || scores[midi] > scores[bestPc[pc]]) { bestPc[pc] = midi; }
		}
		var top = [];
		for (var pcKey in bestPc) {
			if (Object.prototype.hasOwnProperty.call(bestPc, pcKey)) { top.push(bestPc[pcKey]); }
		}
		top.sort(function (a, b) { return scores[b] - scores[a]; });
		if (top.length > 6) { top = top.slice(0, 6); }
		if (!top.length) { studioNoteChartClose(state); continue; }
		for (i = 0; i < top.length; i++) { state.chroma[top[i] % 12] += scores[top[i]]; }
		var notesOut = top.slice().sort(function (a, b) { return a - b; });
		var bassMidi = lowMidi !== null ? lowMidi : notesOut[0];
		var phone = top[0];
		var pcTop = phone % 12;
		var conf = topScore > 0 ? 1 - Math.exp(-topScore / ((peak * 3) || 1)) : 0;
		var merge = false;
		var cur = state.cur;
		if (cur && cur.pc === pcTop) {
			var have = {};
			for (i = 0; i < cur.notes.length; i++) { have[cur.notes[i]] = true; }
			var ov = 0;
			for (i = 0; i < notesOut.length; i++) { if (have[notesOut[i]]) { ov++; } }
			var maxlen = Math.max(notesOut.length, cur.notes.length);
			merge = maxlen > 0 && ov * 5 >= maxlen * 3;
		}
		if (merge) {
			cur.d += hopDur;
			if (conf > cur.conf) { cur.conf = conf; }
		}
		else {
			studioNoteChartClose(state);
			state.cur = { t: fi * hopDur, d: hopDur, notes: notesOut, bass: bassMidi, conf: conf, pc: pcTop };
		}
	}
	return state.nextFrame >= state.frameCount;
}

function studioNoteChartHeard(segments) {
	var count = {};
	for (var i = 0; i < segments.length; i++) {
		var seg = segments[i];
		if (!seg || !seg.notes) { continue; }
		var w = (seg.d > 0) ? seg.d : 1;
		for (var j = 0; j < seg.notes.length; j++) {
			var m = seg.notes[j];
			count[m] = (count[m] || 0) + w;
		}
	}
	var list = [];
	for (var key in count) {
		if (Object.prototype.hasOwnProperty.call(count, key)) { list.push([Number(key), count[key]]); }
	}
	list.sort(function (a, b) { return b[1] - a[1]; });
	if (list.length > 8) { list = list.slice(0, 8); }
	return list.map(function (x) {
		return { midi: x[0], name: studioNoteChartNoteName(x[0]), weight: studioNoteChartRound(x[1], 2) };
	});
}

// ---- chord recognition -----------------------------------------------------
// Same template library and scoring as Domain::StudioNotes: the observed pitch
// classes are matched against every root and quality; chord tones count for it,
// missing tones count against it, and the bass note decides inversions and
// lookalikes (C6 vs Am7).
var studioNoteChartChordTemplates = [
	['', [0, 4, 7]], ['m', [0, 3, 7]], ['5', [0, 7]], ['sus2', [0, 2, 7]], ['sus4', [0, 5, 7]],
	['dim', [0, 3, 6]], ['aug', [0, 4, 8]], ['6', [0, 4, 7, 9]], ['m6', [0, 3, 7, 9]],
	['7', [0, 4, 7, 10]], ['maj7', [0, 4, 7, 11]], ['m7', [0, 3, 7, 10]], ['m7b5', [0, 3, 6, 10]],
	['dim7', [0, 3, 6, 9]], ['mMaj7', [0, 3, 7, 11]], ['7sus4', [0, 5, 7, 10]],
	['add9', [0, 2, 4, 7]], ['madd9', [0, 2, 3, 7]], ['6/9', [0, 2, 4, 7, 9]], ['m6/9', [0, 2, 3, 7, 9]],
	['9', [0, 2, 4, 7, 10]], ['maj9', [0, 2, 4, 7, 11]], ['m9', [0, 2, 3, 7, 10]],
	['7b5', [0, 4, 6, 10]], ['7#5', [0, 4, 8, 10]], ['7b9', [0, 1, 4, 7, 10]], ['7#9', [0, 3, 4, 7, 10]],
	['9sus4', [0, 2, 5, 7, 10]], ['7sus2', [0, 2, 7, 10]], ['m7#5', [0, 3, 8, 10]],
	['11', [0, 2, 4, 5, 7, 10]], ['m11', [0, 2, 3, 5, 7, 10]], ['maj7#11', [0, 4, 6, 7, 11]],
	['13', [0, 2, 4, 7, 9, 10]], ['maj13', [0, 2, 4, 7, 9, 11]], ['m13', [0, 2, 3, 7, 9, 10]],
	['add11', [0, 4, 5, 7]], ['maj7#5', [0, 4, 8, 11]]
];
var studioNoteChartChordNames = ['C', 'C#', 'D', 'Eb', 'E', 'F', 'F#', 'G', 'Ab', 'A', 'Bb', 'B'];

function studioNoteChartChordPcName(pc) {
	pc = Math.floor(Number(pc));
	if (!isFinite(pc)) { return ''; }
	return studioNoteChartChordNames[((pc % 12) + 12) % 12];
}

function studioNoteChartChordDetect(source, opts) {
	opts = opts || {};
	var notes = [], chroma = [], bassMidi = opts.bass;
	if (Object.prototype.toString.call(source) === '[object Array]') { notes = source; }
	else if (source && typeof source === 'object') {
		notes = source.notes || [];
		chroma = source.chroma || [];
		if (source.bass !== undefined && source.bass !== null) { bassMidi = source.bass; }
	}
	else { return null; }
	var weights = [0,0,0,0,0,0,0,0,0,0,0,0];
	var i, j;
	if (!notes.length && chroma.length >= 12) {
		for (i = 0; i < 12; i++) {
			var v = Number(chroma[i]);
			weights[i] = (isFinite(v) && v > 0) ? v : 0;
		}
	}
	else {
		for (i = 0; i < notes.length; i++) {
			var n = Number(notes[i]);
			if (isFinite(n)) { weights[((Math.round(n) % 12) + 12) % 12] += 1; }
		}
	}
	var total = 0;
	for (i = 0; i < 12; i++) { total += weights[i]; }
	if (!(total > 0)) { return null; }
	var seen = 0;
	for (i = 0; i < 12; i++) { if (weights[i] > total * 0.015) { seen++; } }
	if (seen < 2) { return null; }
	var bassPc = (bassMidi !== undefined && bassMidi !== null && isFinite(Number(bassMidi)))
		? ((Math.round(Number(bassMidi)) % 12) + 12) % 12 : null;
	var bestRoot = null, bestSuffix = null, bestIntervals = null, bestScore = null, bestCov = 0;
	for (j = 0; j < studioNoteChartChordTemplates.length; j++) {
		var tpl = studioNoteChartChordTemplates[j];
		var suffix = tpl[0], ivs = tpl[1];
		for (var root = 0; root < 12; root++) {
			var inChord = {}, nc = 0, present = 0, inside = 0;
			for (var k = 0; k < ivs.length; k++) {
				var pc = (root + ivs[k]) % 12;
				if (inChord[pc]) { continue; }
				inChord[pc] = true; nc++;
				var w = weights[pc];
				inside += w;
				if (w > total * 0.015) { present++; }
			}
			var cov = inside / total;
			var presence = nc ? present / nc : 0;
			var score = 0.70 * cov + 0.30 * presence;
			score += 0.04 * (weights[root] / total);
			if (bassPc !== null) {
				if (bassPc === root) { score += 0.12; }
				if (inChord[bassPc]) { score += 0.03; }
			}
			if (!(weights[root] > total * 0.015)) { score -= 0.18; }
			score -= 0.0005 * ivs.length;
			if (bestScore === null || score > bestScore + 1e-9) {
				bestRoot = root; bestSuffix = suffix; bestIntervals = ivs; bestScore = score; bestCov = cov;
			}
		}
	}
	if (bestRoot === null) { return null; }
	var base = studioNoteChartChordPcName(bestRoot) + bestSuffix;
	var symbol = base;
	if (bassPc !== null && bassPc !== bestRoot) { symbol += '/' + studioNoteChartChordPcName(bassPc); }
	var conf = bestScore;
	if (conf < 0) { conf = 0; }
	if (conf > 1) { conf = 1; }
	return {
		root: bestRoot, quality: bestSuffix, suffix: bestSuffix, symbol: symbol,
		bass: bassPc, bass_name: bassPc !== null ? studioNoteChartChordPcName(bassPc) : null,
		intervals: bestIntervals.slice(), confidence: studioNoteChartRound(conf, 2),
		score: studioNoteChartRound(bestScore, 3), coverage: studioNoteChartRound(bestCov, 3)
	};
}

function studioNoteChartChords(chart) {
	if (!chart || typeof chart !== 'object') { return chart; }
	var segments = chart.segments || [];
	var chords = [], cur = null, i;
	for (i = 0; i < segments.length; i++) {
		var seg = segments[i];
		if (!seg) { continue; }
		if ((Number(seg.d) || 0) < 0.35) { delete seg.chord; continue; }
		var chord = studioNoteChartChordDetect(seg, { key: chart.key, bass: seg.bass });
		if (chord) { seg.chord = chord; } else { delete seg.chord; }
		if (!chord) { continue; }
		var t = Number(seg.t) || 0, d = Number(seg.d) || 0;
		var same = cur && cur.root === chord.root && cur.quality === chord.quality
			&& ((cur.bass === undefined || cur.bass === null ? -1 : cur.bass) === (chord.bass === undefined || chord.bass === null ? -1 : chord.bass))
			&& t <= cur.t + cur.d + 0.12;
		if (same) {
			var end = t + d;
			if (end > cur.t + cur.d) { cur.d = studioNoteChartRound(end - cur.t, 3); }
			if (chord.confidence > cur.confidence) { cur.confidence = chord.confidence; }
		}
		else {
			cur = {
				t: studioNoteChartRound(t, 3), d: studioNoteChartRound(d, 3), symbol: chord.symbol,
				root: chord.root, quality: chord.quality, bass: chord.bass, bass_name: chord.bass_name,
				intervals: chord.intervals.slice(), confidence: chord.confidence
			};
			chords.push(cur);
		}
	}
	chart.chords = chords;
	chart.progression = chords.map(function (c) { return c.symbol; });
	return chart;
}

function studioNoteChartAllChords(chart) {
	if (!chart || typeof chart !== 'object') { return []; }
	if (chart.chords && chart.chords.length) {
		var off = Number(chart.start) || 0;
		return chart.chords.map(function (c) {
			var copy = {};
			for (var k in c) { if (Object.prototype.hasOwnProperty.call(c, k)) { copy[k] = c[k]; } }
			copy.t = studioNoteChartRound((Number(c.t) || 0) + off, 3);
			return copy;
		});
	}
	var out = [];
	if (chart.takes && typeof chart.takes === 'object') {
		var keys = Object.keys(chart.takes).sort(function (a, b) {
			return (Number(chart.takes[a].start) || 0) - (Number(chart.takes[b].start) || 0);
		});
		keys.forEach(function (k) {
			var one = chart.takes[k];
			if (!one) { return; }
			var list = one.chords || [];
			if (!list.length && one.segments && one.segments.length) {
				var tmp = studioNoteChartChords({ segments: one.segments, key: chart.key });
				list = tmp.chords || [];
			}
			if (!list.length) { return; }
			var offset = Number(one.start) || 0;
			list.forEach(function (c) {
				var copy = {};
				for (var p in c) { if (Object.prototype.hasOwnProperty.call(c, p)) { copy[p] = c[p]; } }
				copy.t = studioNoteChartRound((Number(c.t) || 0) + offset, 3);
				out.push(copy);
			});
		});
	}
	else if (chart.segments && chart.segments.length) {
		var tmp = studioNoteChartChords({ segments: chart.segments, key: chart.key, start: chart.start });
		out = tmp.chords || [];
	}
	out.sort(function (a, b) { return a.t - b.t; });
	var merged = [];
	out.forEach(function (c) {
		var last = merged.length ? merged[merged.length - 1] : null;
		var same = last && last.root === c.root && last.quality === c.quality
			&& ((last.bass === undefined || last.bass === null ? -1 : last.bass) === (c.bass === undefined || c.bass === null ? -1 : c.bass))
			&& c.t <= last.t + last.d + 0.12;
		if (same) {
			var end = c.t + (c.d || 0);
			if (end > last.t + last.d) { last.d = studioNoteChartRound(end - last.t, 3); }
		}
		else {
			var copy = {};
			for (var p in c) { if (Object.prototype.hasOwnProperty.call(c, p)) { copy[p] = c[p]; } }
			merged.push(copy);
		}
	});
	return merged;
}

function studioNoteChartFinish(state) {
	studioNoteChartClose(state);
	var chromaMax = 0, i;
	for (i = 0; i < 12; i++) { if (state.chroma[i] > chromaMax) { chromaMax = state.chroma[i]; } }
	var chroma = [];
	for (i = 0; i < 12; i++) {
		chroma.push(chromaMax > 0 ? studioNoteChartRound(state.chroma[i] / chromaMax, 4) : 0);
	}
	var duration = state.framesDone * state.hop / state.rate;
	if (duration > state.actualDuration) { duration = state.actualDuration; }
	var key = studioNoteChartKey(chroma);
	var chart = {
		version: 1,
		duration: studioNoteChartRound(duration, 3),
		rate: state.rate,
		start: studioNoteChartRound(state.start, 3),
		segments: state.segments,
		chroma: chroma,
		key: key,
		notes_heard: studioNoteChartHeard(state.segments)
	};
	studioNoteChartChords(chart);
	return chart;
}

// The synchronous detector, used by tests and short snippets.
function studioNoteChartAnalyzeSamples(samples, rate, opts) {
	var state = studioNoteChartState(samples, rate, opts);
	while (!studioNoteChartStep(state, 4096)) {}
	return studioNoteChartFinish(state);
}

// Chunked analysis of a decoded AudioBuffer (channel 0), yielding between
// slices so recording/playback stays responsive.
function studioNoteChartAnalyzeBuffer(take, buffer, done, opts) {
	if (!buffer) { if (done) { done(null); } return; }
	var samples = buffer.getChannelData ? buffer.getChannelData(0) : buffer;
	var rate = buffer.sampleRate || studioNoteChartRate;
	var state = studioNoteChartState(samples, rate, opts);
	function tick() {
		var finished = false;
		try { finished = studioNoteChartStep(state, 90); }
		catch (e) { console.log('studio: note chart failed', e); if (done) { done(null); } return; }
		if (!finished) { setTimeout(tick, 0); return; }
		var chart = null;
		try { chart = studioNoteChartFinish(state); }
		catch (e) { console.log('studio: note chart finish failed', e); }
		if (done) { done(chart); }
	}
	tick();
}

// ---- the invisible chart beside the song -----------------------------------

function studioNoteChartMerge(song, chart, meta) {
	meta = meta || {};
	if (!chart) { return song || null; }
	var summary = (song && typeof song === 'object') ? song : {};
	summary.version = 1;
	summary.takes = (summary.takes && typeof summary.takes === 'object') ? summary.takes : {};
	var key = String(meta.take_key || meta.key || meta.uuid || 'take').slice(0, 80);
	var copy = {
		version: 1,
		duration: chart.duration || 0,
		start: Number(meta.start !== undefined ? meta.start : (chart.start || 0)) || 0,
		segments: chart.segments || [],
		chroma: chart.chroma || [0,0,0,0,0,0,0,0,0,0,0,0],
		key: chart.key || null,
		chords: chart.chords || [],
		progression: chart.progression || [],
		notes_heard: chart.notes_heard || [],
		source: meta.source || 'audio'
	};
	if (meta.channel !== undefined && meta.channel !== null && /^\d+$/.test(String(meta.channel))) { copy.channel = Number(meta.channel); }
	if (meta.take !== undefined && meta.take !== null && /^\d+$/.test(String(meta.take))) { copy.take = Number(meta.take); }
	if (meta.uuid) { copy.uuid = meta.uuid; }
	summary.takes[key] = copy;
	var keys = Object.keys(summary.takes);
	if (keys.length > 64) {
		keys.sort(function (a, b) { return (summary.takes[a].t || 0) - (summary.takes[b].t || 0); });
		for (var d = 0; d < keys.length - 64; d++) { delete summary.takes[keys[d]]; }
	}
	var sum = [0,0,0,0,0,0,0,0,0,0,0,0], max = 0;
	keys = Object.keys(summary.takes);
	for (var k = 0; k < keys.length; k++) {
		var one = summary.takes[keys[k]];
		var w = one && one.duration > 0 ? one.duration : 1;
		var ch = (one && one.chroma) || [];
		for (var i = 0; i < 12; i++) { sum[i] += (ch[i] || 0) * w; }
	}
	for (var s = 0; s < 12; s++) { if (sum[s] > max) { max = sum[s]; } }
	summary.chroma = sum.map(function (v) { return max > 0 ? studioNoteChartRound(v / max, 4) : 0; });
	summary.key = studioNoteChartKey(summary.chroma);
	var all_chords = studioNoteChartAllChords({ takes: summary.takes });
	summary.chords = all_chords;
	summary.progression = all_chords.map(function (c) { return c.symbol; });
	var seen_chord = {}, unique_chords = [];
	all_chords.forEach(function (c) {
		if (seen_chord[c.symbol]) { return; }
		seen_chord[c.symbol] = true;
		unique_chords.push({ symbol: c.symbol, root: c.root, quality: c.quality, bass: c.bass, bass_name: c.bass_name, intervals: c.intervals });
	});
	summary.chord_chart = unique_chords;
	summary.updated = Date.now ? Date.now() : (new Date()).getTime();
	return summary;
}

// Post a finished take chart to the saved song row. A new song has no uuid
// yet; its chart stays on the take and the server charts the saved WAV files
// when Save runs (see studio_notes_song_attach).
function studioNoteChartPost(ch, ir, take) {
	if (!take || !take.chart || take.chart_posted) { return; }
	var uuid = (typeof studioDom === 'function') ? (studioDom('#studio').attr('uuid') || '') : '';
	if (!uuid || uuid === 'undefined' || typeof $ === 'undefined') { return; }
	take.chart_posted = true;
	try {
		$.ajax({
			url: '/manager/studio/chart',
			type: 'POST',
			dataType: 'json',
			data: {
				uuid: uuid,
				channel: String(ch),
				take: String(ir),
				take_uuid: take.uuid || '',
				start: take.startTime || 0,
				source: take.encoding || 'audio',
				chart_json: JSON.stringify(take.chart)
			},
			success: function (answer) {
				answer = answer || {};
				if (answer.ok !== true) { take.chart_posted = false; return; }
				if (typeof mixer !== 'undefined' && mixer && answer.chart) {
					if (!mixer['admin']) { mixer['admin'] = {}; }
					mixer['admin']['note_chart'] = answer.chart;
				}
			},
			error: function () { take.chart_posted = false; }
		});
	}
	catch (e) { take.chart_posted = false; }
}

function studioNoteChartLocate(take) {
	if (!take) { return null; }
	if (take.channel !== undefined && take.take_index !== undefined) {
		return { ch: take.channel, ir: take.take_index };
	}
	if (typeof mixer === 'undefined' || !mixer) { return null; }
	for (var ch in mixer) {
		if (!Object.prototype.hasOwnProperty.call(mixer, ch) || !/^\d+$/.test(ch)) { continue; }
		var m = mixer[ch];
		if (!m || !m.media || !m.media.out) { continue; }
		for (var ir = 0; ir < m.media.out.length; ir++) {
			if (m.media.out[ir] === take) { return { ch: ch, ir: ir }; }
		}
	}
	return null;
}

// Called by studioTakeRequestBuffer once a freshly recorded take has decoded.
// A loaded song's take already has a uuid (its chart is on the server), and a
// synth note clip already carries its own notes, so both are left alone.
function studioNoteChartTake(take, ch, ir) {
	if (!take || take.chart || take.chartAnalyzing || take.note_clip) { return false; }
	if (take.uuid) { return false; }
	if (typeof take.buffer !== 'object' || !take.buffer) { return false; }
	var where = studioNoteChartLocate(take);
	if (where) {
		if (ch === undefined || ch === null) { ch = where.ch; }
		if (ir === undefined || ir === null) { ir = where.ir; }
		if (take.channel === undefined) { take.channel = ch; }
		if (take.take_index === undefined) { take.take_index = ir; }
	}
	if (ch === undefined || ch === null) { ch = 0; }
	if (ir === undefined || ir === null) { ir = 0; }
	take.chartAnalyzing = true;
	studioNoteChartAnalyzeBuffer(take, take.buffer, function (chart) {
		delete take.chartAnalyzing;
		if (!chart || !chart.key) { return; }
		take.chart = chart;
		take.chart_key = chart.key;
		// Keep the song's local invisible chart in step for the Studio AI panel
		// even before the song has a saved row.
		if (typeof mixer !== 'undefined' && mixer) {
			var song = (mixer['admin'] && mixer['admin']['note_chart']) || null;
			if (!mixer['admin']) { mixer['admin'] = {}; }
			mixer['admin']['note_chart'] = studioNoteChartMerge(song, chart, {
				take_key: String(ch) + ':' + String(ir),
				channel: ch, take: ir, start: take.startTime || 0,
				uuid: take.uuid || '', source: take.encoding || 'audio'
			});
		}
		studioNoteChartPost(ch, ir, take);
	}, { max_seconds: studioNoteChartMaxSeconds, start: take.startTime || 0 });
	return true;
}

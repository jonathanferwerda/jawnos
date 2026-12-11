/* Jawn's parametric face. The rig is the inline SVG in
   templates/persona/face.html.ep; this file turns a mood and a time into a
   complete parameter set and applies that set to the rig.

   No dependencies and no top-level DOM access: a browser defines the globals,
   a test can evaluate the file in a sandbox, and node --check parses it.
   Everything is deterministic for a fixed (mood, t, opts): the idle life is
   built from sines and a hash of the mood, never Math.random or Date.now. */

/* The eight moods the persona speaks in. Each is a complete parameter set;
   thejawnFacePreset merges it over the defaults so a preset can never leave a
   field undefined. */
var THEJAWN_FACE_DEFAULTS = {
	valence: 0,
	arousal: 0.2,
	openness: 0.5,
	attention: 0.5,
	posture: 0,
	tilt: 0,
	blink: 0,
	breath: 0,
	bob: 0,
	mouthAperture: 0.18,
	mouthCurve: 0.25,
	gaze: { x: 0, y: 0 },
	pupil: 1,
	colorTemperature: 0,
	browRaise: 0.1,
	lidDroop: 0.1,
	arms: 0,
	sway: 0,
	armWave: 0,
	mouthClose: 0,
	wink: 0,
	browFurrow: 0,
	eyeNarrow: 0,
	act: '',
	actPhase: 0,
	outfit: 'doctor',
	accessories: []
};

var THEJAWN_FACE_PRESETS = {
	calm: {
		valence: 0.35, arousal: 0.20, openness: 0.55, attention: 0.50,
		posture: 0.1, tilt: 0, mouthAperture: 0.18, mouthCurve: 0.30,
		gaze: { x: 0.05, y: 0.0 }, pupil: 1.00, colorTemperature: 0.05,
		browRaise: 0.10, lidDroop: 0.10
	},
	curious: {
		valence: 0.55, arousal: 0.45, openness: 0.85, attention: 0.85,
		posture: 0.4, tilt: 6, mouthAperture: 0.32, mouthCurve: 0.15,
		gaze: { x: 0.45, y: -0.35 }, pupil: 1.15, colorTemperature: 0.10,
		browRaise: 0.55, lidDroop: 0.00, arms: 0.90
	},
	pleased: {
		valence: 0.90, arousal: 0.45, openness: 0.70, attention: 0.60,
		posture: 0.2, tilt: 3, mouthAperture: 0.40, mouthCurve: 0.85,
		gaze: { x: 0.10, y: -0.05 }, pupil: 1.05, colorTemperature: 0.30,
		browRaise: 0.30, lidDroop: 0.00, arms: 0.50
	},
	tired: {
		valence: -0.15, arousal: 0.05, openness: 0.30, attention: 0.20,
		posture: -0.8, tilt: -4, mouthAperture: 0.10, mouthCurve: -0.15,
		gaze: { x: 0.0, y: 0.45 }, pupil: 0.85, colorTemperature: -0.30,
		browRaise: 0.00, lidDroop: 0.55
	},
	concerned: {
		valence: -0.55, arousal: 0.35, openness: 0.40, attention: 0.80,
		posture: -0.2, tilt: -6, mouthAperture: 0.12, mouthCurve: -0.55,
		gaze: { x: -0.10, y: 0.15 }, pupil: 0.90, colorTemperature: -0.20,
		browRaise: 0.35, lidDroop: 0.05
	},
	focused: {
		valence: 0.20, arousal: 0.55, openness: 0.25, attention: 0.95,
		posture: 0.1, tilt: 1, mouthAperture: 0.05, mouthCurve: -0.05,
		gaze: { x: 0.0, y: 0.0 }, pupil: 0.70, colorTemperature: 0.00,
		browRaise: 0.00, lidDroop: 0.00
	},
	playful: {
		valence: 0.85, arousal: 0.75, openness: 0.90, attention: 0.70,
		posture: 0.5, tilt: 9, mouthAperture: 0.50, mouthCurve: 0.95,
		gaze: { x: 0.55, y: -0.20 }, pupil: 1.20, colorTemperature: 0.35,
		browRaise: 0.45, lidDroop: 0.00, arms: 0.80
	},
	guarded: {
		valence: -0.35, arousal: 0.50, openness: 0.15, attention: 0.75,
		posture: -0.3, tilt: -8, mouthAperture: 0.04, mouthCurve: -0.35,
		gaze: { x: -0.55, y: 0.20 }, pupil: 0.65, colorTemperature: -0.35,
		browRaise: 0.00, lidDroop: 0.15
	},
	annoyed: {
		valence: -0.70, arousal: 0.70, openness: 0.15, attention: 0.95,
		posture: -0.05, tilt: -3, mouthAperture: 0.16, mouthCurve: -1.00,
		gaze: { x: 0.0, y: 0.0 }, pupil: 0.80, colorTemperature: -0.25,
		browRaise: 0.90, lidDroop: 0.00, browFurrow: 0.90, eyeNarrow: 0.40
	},
	perturbed: {
		valence: -0.25, arousal: 0.35, openness: 0.45, attention: 0.65,
		posture: 0.0, tilt: -1, mouthAperture: 0.16, mouthCurve: -0.35,
		gaze: { x: 0.0, y: 0.0 }, pupil: 0.95, colorTemperature: -0.10,
		browRaise: 0.25, lidDroop: 0.10, browFurrow: 0.30, eyeNarrow: 0.12
	},
	raging: {
		valence: -0.95, arousal: 0.95, openness: 0.05, attention: 1.00,
		posture: -0.10, tilt: -6, mouthAperture: 0.55, mouthCurve: -1.00,
		gaze: { x: 0.0, y: 0.0 }, pupil: 0.90, colorTemperature: -0.35,
		browRaise: 0.95, lidDroop: 0.00, browFurrow: 1.00, eyeNarrow: 0.55,
		arms: 0.95
	},
	dizzy: {
		valence: 0.05, arousal: 0.40, openness: 0.40, attention: 0.35,
		posture: 0.0, tilt: 0, mouthAperture: 0.24, mouthCurve: 0.10,
		gaze: { x: 0.0, y: 0.0 }, pupil: 0.65, colorTemperature: -0.15,
		browRaise: 0.20, lidDroop: 0.45, arms: 0.30
	}
};

/* The wardrobe he rotates through: one outfit a day, chosen by the calendar
   day number alone, so every surface showing him on the same day agrees and
   tomorrow is a different coat without any state being stored. The doctor
   is in the pool but no longer the everyday default — Health's Now portrait
   still asks for him by name, because there he is with the patient. Hats are
   drawn on top of the J, while suits, jeans and jackets dress the body
   beneath. */
var THEJAWN_OUTFITS = ['plain', 'sweater', 'doctor', 'cap', 'scarf', 'suit', 'jeans', 'leather_jacket', 'top_hat', 'ballcap', 'toque', 'cowboy_hat'];

/* Accessories that belong to one outfit rather than every day. The apply step
   shows these until a caller passes an accessory list of its own. */
var THEJAWN_OUTFIT_ACCESSORIES = {
	suit: ['tie']
};

function thejawnOutfitForDay(dayIndex) {
	var n = Number(dayIndex);
	if (!isFinite(n)) { return 'plain'; }
	var i = Math.floor(n) % THEJAWN_OUTFITS.length;
	if (i < 0) { i += THEJAWN_OUTFITS.length; }
	return THEJAWN_OUTFITS[i];
}

/* Today's outfit, from the reader's own calendar day. */
function thejawnOutfitToday() {
	var now = new Date();
	var day = Math.floor(Date.UTC(now.getFullYear(), now.getMonth(), now.getDate()) / 86400000);
	return thejawnOutfitForDay(day);
}

/* The outfit a rig should wear. Jawn rotates a coat a day; every other
   character carries its own list in data-outfits (the keys of its clothes
   object), so a character drawn with two outfits changes like Jawn does. */
function thejawnFaceDayIndex() {
	var now = new Date();
	return Math.floor(Date.UTC(now.getFullYear(), now.getMonth(), now.getDate()) / 86400000);
}

function thejawnFaceOutfitFor(svg) {
	var character = (svg && svg.getAttribute) ? (svg.getAttribute('data-character') || '') : '';
	if (!character || character === 'jawn') {
		return (typeof thejawnOutfitToday === 'function') ? thejawnOutfitToday() : 'plain';
	}
	var raw = (svg && svg.getAttribute) ? (svg.getAttribute('data-outfits') || '') : '';
	var parts = raw.split(',');
	var outfits = [];
	for (var i = 0; i < parts.length; i++) {
		var name = String(parts[i]).replace(/^\s+|\s+$/g, '');
		if (name) { outfits.push(name); }
	}
	var fallback = (svg && svg.getAttribute) ? (svg.getAttribute('data-default-outfit') || '') : '';
	if (!outfits.length) { return fallback || 'plain'; }
	return outfits[Math.abs(thejawnFaceDayIndex()) % outfits.length];
}

/* A short periodic gesture envelope: 0 at rest, 1 at the peak of the pulse.
   `period` and `length` are seconds and `phase` shifts the pulse inside the
   period. Deterministic for a fixed t, so a test can find the peak. */
function thejawnFaceMotionPulse(t, period, length, phase) {
	var p = Number(period);
	if (!isFinite(p) || p <= 0) { p = 7; }
	var len = Number(length);
	if (!isFinite(len) || len <= 0) { len = 0.8; }
	if (len > p) { len = p; }
	var ph = Number(phase);
	if (!isFinite(ph)) { ph = 0; }
	var tm = Number(t);
	if (!isFinite(tm)) { tm = 0; }
	var local = ((tm + ph * p) % p + p) % p;
	if (local >= len) { return 0; }
	return Math.sin(Math.PI * (local / len));
}

/* The base sway of a secondary part. A tail or a lock of hair swings on a slow
   sine; `energy` doubles it during a dance, quiets it in a doze, and keeps it
   symmetric around the authored pose. */
function thejawnFaceMotionAngle(t, swing, speed, phase, energy) {
	var s = Number(swing); if (!isFinite(s)) { s = 6; }
	var v = Number(speed); if (!isFinite(v) || v <= 0) { v = 1; }
	var ph = Number(phase); if (!isFinite(ph)) { ph = 0; }
	var e = Number(energy); if (!isFinite(e)) { e = 1; }
	var tm = Number(t); if (!isFinite(tm)) { tm = 0; }
	return s * e * Math.sin(2 * Math.PI * v * tm + ph * 2 * Math.PI);
}

function thejawnFaceClamp(value, low, high) {
	var n = Number(value);
	if (!isFinite(n)) { return low; }
	return n < low ? low : (n > high ? high : n);
}

function thejawnFaceHash(text) {
	var h = 2166136261;
	var s = String(text == null ? '' : text);
	for (var i = 0; i < s.length; i++) {
		h ^= s.charCodeAt(i);
		h = Math.imul(h, 16777619);
	}
	return h >>> 0;
}

/* A 32-bit integer hash in [0, 1), seeded only by its input. */
function thejawnFaceRand(seed) {
	var n = seed >>> 0;
	n ^= n >>> 16; n = Math.imul(n, 2146121005);
	n ^= n >>> 15; n = Math.imul(n, 2221713035);
	n ^= n >>> 16;
	return (n >>> 0) / 4294967296;
}

function thejawnFaceMoodName(mood) {
	var key = String(mood == null ? 'calm' : mood).toLowerCase();
	return THEJAWN_FACE_PRESETS[key] ? key : 'calm';
}

function thejawnFaceClone(value) {
	if (value === null || typeof value !== 'object') { return value; }
	if (Object.prototype.toString.call(value) === '[object Array]') { return value.slice(); }
	var out = {};
	for (var k in value) { if (Object.prototype.hasOwnProperty.call(value, k)) { out[k] = value[k]; } }
	return out;
}

/* A fresh, complete parameter object for one mood. */
function thejawnFacePreset(mood) {
	var name = thejawnFaceMoodName(mood);
	var src = THEJAWN_FACE_PRESETS[name] || {};
	var out = {};
	for (var key in THEJAWN_FACE_DEFAULTS) {
		if (!Object.prototype.hasOwnProperty.call(THEJAWN_FACE_DEFAULTS, key)) { continue; }
		out[key] = thejawnFaceClone(THEJAWN_FACE_DEFAULTS[key]);
	}
	for (key in src) {
		if (!Object.prototype.hasOwnProperty.call(src, key)) { continue; }
		out[key] = thejawnFaceClone(src[key]);
	}
	out.mood = name;
	return out;
}

/* The blink schedule: a 3-7 second jitter, seeded by the mood and a 60 second
   block so a given t always gives the same blink. 24 intervals always cover a
   block (24 * 3 = 72 seconds). */
function thejawnFaceBlink(t, mood) {
	var local = t - Math.floor(t / 60) * 60;
	var block = Math.floor(t / 60);
	var seed = (thejawnFaceHash(mood) ^ Math.imul(block, 2654435761)) >>> 0;
	var start = 0;
	for (var i = 0; i < 24; i++) {
		var interval = 3 + 4 * thejawnFaceRand(seed + i);
		if (local < start + interval) {
			var into = local - start;
			if (into >= 0 && into < 0.17) {
				return Math.sin(Math.PI * (into / 0.17));
			}
			return 0;
		}
		start += interval;
	}
	return 0;
}

/* The idle repertoire. He is not a looping animation: every so often he does
   something to himself — looks around, stretches, yawns, winks, dances, closes
   his eyes for a while — and then goes back to breathing. The schedule is
   deterministic: each 20-second slot plays one act for 3.5 seconds, and the slot
   number walks the list. No Math.random, so a test can find every act at a known
   t. */
var THEJAWN_FACE_ACTS = ['look', 'stretch', 'yawn', 'wink', 'dance', 'doze'];
var THEJAWN_FACE_ACT_SLOT = 20;
var THEJAWN_FACE_ACT_START = 7;
var THEJAWN_FACE_ACT_LENGTH = 3.5;

/* A host that wants the repertoire to wait for real idleness passes
   opts.idleBase, the t at which the screen last saw input. Nothing acts until
   this many seconds have passed with no input, and the act clock then starts at
   zero so the first act begins on a quiet beat, not mid-yawn. */
var THEJAWN_FACE_IDLE_ACT_DELAY = 30;

function thejawnFaceActAt(t, mood) {
	var seconds = Number(t);
	if (!isFinite(seconds) || seconds < 0) { return null; }
	var slot = Math.floor(seconds / THEJAWN_FACE_ACT_SLOT);
	var into = seconds - slot * THEJAWN_FACE_ACT_SLOT;
	if (into < THEJAWN_FACE_ACT_START) { return null; }
	var offset = thejawnFaceHash(thejawnFaceMoodName(mood)) % THEJAWN_FACE_ACTS.length;
	var name = THEJAWN_FACE_ACTS[(slot + offset) % THEJAWN_FACE_ACTS.length];
	/* A doze lasts longer than a glance or a stretch. */
	var length = (name === 'doze') ? 6 : THEJAWN_FACE_ACT_LENGTH;
	var phase = (into - THEJAWN_FACE_ACT_START) / length;
	if (phase > 1) { return null; }
	return { name: name, phase: phase, dir: (slot % 2) ? 1 : -1 };
}

/* Between acts the mouth rests closed for a couple of seconds, on its own slow
   cycle so he is not stuck grinning at nothing. The phase is shifted by a hash
   of the mood, so two moods do not close their mouths in lockstep. */
var THEJAWN_FACE_MOUTH_REST_CYCLE = 17;
var THEJAWN_FACE_MOUTH_REST_START = 7;
var THEJAWN_FACE_MOUTH_REST_LENGTH = 2.4;

function thejawnFaceMouthRest(t, mood) {
	var seconds = Number(t);
	if (!isFinite(seconds)) { return 0; }
	var shift = (thejawnFaceHash(thejawnFaceMoodName(mood)) % 1000) / 1000 * THEJAWN_FACE_MOUTH_REST_CYCLE;
	var local = ((seconds + shift) % THEJAWN_FACE_MOUTH_REST_CYCLE
		+ THEJAWN_FACE_MOUTH_REST_CYCLE) % THEJAWN_FACE_MOUTH_REST_CYCLE;
	if (local < THEJAWN_FACE_MOUTH_REST_START) { return 0; }
	var into = local - THEJAWN_FACE_MOUTH_REST_START;
	if (into > THEJAWN_FACE_MOUTH_REST_LENGTH) { return 0; }
	return Math.sin(Math.PI * into / THEJAWN_FACE_MOUTH_REST_LENGTH);
}

/* Pure: mood + seconds + opts -> every parameter the rig reads.
   opts.reducedMotion keeps the mood but removes the bob, blink and gaze drift,
   so the same call at any t returns the same still face. opts.attentive stops the
   idle acts (he is being used); opts.idleBase waits for the screen to be idle
   before any act; opts.idlePaused keeps them still while the window is not in
   front; and opts.act/actPhase force one for a caller. */
function thejawnFaceState(mood, t, opts) {
	opts = opts || {};
	var seconds = (typeof t === 'number' && isFinite(t)) ? t : 0;
	var reduced = !!opts.reducedMotion;
	var params = thejawnFacePreset(mood);
	var seed = thejawnFaceHash(params.mood);

	/* The idle clock: either the mount clock, or the time since the screen has
	   been still for the delay the host asked for. */
	var idleBase = (typeof opts.idleBase === 'number' && isFinite(opts.idleBase)) ? opts.idleBase : null;
	var actClock = seconds;
	var idleReady = opts.idlePaused === true ? false : true;
	if (idleBase !== null) {
		actClock = seconds - idleBase - THEJAWN_FACE_IDLE_ACT_DELAY;
		idleReady = idleReady && actClock >= 0;
		if (actClock < 0) { actClock = 0; }
	}

	var breath = reduced ? 0 : Math.sin(2 * Math.PI * 0.25 * seconds);
	var blink = reduced ? 0 : thejawnFaceBlink(seconds, params.mood);
	var driftX = reduced ? 0 : 0.10 * Math.sin(2 * Math.PI * 0.07 * seconds + (seed % 628) / 100);
	var driftY = reduced ? 0 : 0.06 * Math.sin(2 * Math.PI * 0.05 * seconds + ((seed >>> 8) % 628) / 100);

	params.breath = breath;
	params.blink = blink;
	params.bob = params.posture + (reduced ? 0 : breath * 1.2);
	/* A host's own gaze target (the pointer) replaces the preset's, but the idle
	   drift and any act's glance still ride on top of it. */
	var baseGaze = opts.gazeBase || opts.gaze || params.gaze;
	params.gaze = {
		x: thejawnFaceClamp(baseGaze.x + driftX, -1, 1),
		y: thejawnFaceClamp(baseGaze.y + driftY, -1, 1)
	};

	var act = null;
	if (!reduced) {
		if (typeof opts.act === 'string' && opts.act) {
			/* A host-forced act (a drag reaction, a rage) plays even while the
			   face is attentive; attentiveness only stills the idle repertoire. */
			var forcedPhase = thejawnFaceClamp(opts.actPhase, 0, 1);
			if (opts.actLoop) {
				var forcedSpeed = Number(opts.actSpeed);
				if (!isFinite(forcedSpeed) || forcedSpeed <= 0) { forcedSpeed = 1; }
				forcedPhase = (seconds * forcedSpeed) % 1;
			}
			act = { name: opts.act, phase: forcedPhase, dir: 1 };
		} else if (!opts.attentive && opts.act !== false && idleReady) {
			act = thejawnFaceActAt(actClock, params.mood);
		}
	}
	if (act) {
		var phase = thejawnFaceClamp(act.phase, 0, 1);
		var arc = Math.sin(Math.PI * phase);
		var dir = act.dir < 0 ? -1 : 1;
		if (act.name === 'look') {
			/* A slow sweep right then left, with a small lift, so he is looking at
			   things around the room rather than snapping to one side. */
			var sweep = Math.sin(2 * Math.PI * phase);
			params.gaze.x = thejawnFaceClamp(params.gaze.x + dir * 0.65 * sweep * arc, -1, 1);
			params.gaze.y = thejawnFaceClamp(params.gaze.y - 0.18 * Math.abs(sweep) * arc, -1, 1);
		} else if (act.name === 'stretch') {
			params.arms = Math.max(params.arms, arc);
			params.bob -= 5.5 * arc;
			params.tilt += dir * 2 * arc;
			params.mouthAperture = Math.max(params.mouthAperture, 0.10 + 0.12 * arc);
		} else if (act.name === 'yawn') {
			params.mouthAperture = Math.max(params.mouthAperture, 0.22 + 0.62 * arc);
			params.lidDroop = Math.max(params.lidDroop, 0.28 + 0.50 * arc);
			params.tilt -= 4 * arc;
			params.gaze.y = thejawnFaceClamp(params.gaze.y - 0.28 * arc, -1, 1);
			params.arms = Math.max(params.arms, 0.70 * arc);
		} else if (act.name === 'wink') {
			params.wink = arc > 0.25 ? (dir > 0 ? 2 : 1) : 0;
			params.mouthCurve = Math.max(params.mouthCurve, 0.55 + 0.30 * arc);
			params.tilt += dir * 3 * arc;
			params.arms = Math.max(params.arms, 0.35 * arc);
		} else if (act.name === 'dance') {
			var beat = Math.sin(2 * Math.PI * 3 * phase);
			params.sway = 8 * beat * arc;
			params.bob += 2.5 * Math.abs(beat) * arc;
			params.tilt += 2.5 * beat * arc;
			params.mouthCurve = Math.max(params.mouthCurve, 0.70);
			params.mouthAperture = Math.max(params.mouthAperture, 0.25);
			params.arms = Math.max(params.arms, 0.55 * arc);
		} else if (act.name === 'rage') {
			/* Arms up and wailing, the body shaking with them. */
			var rageBeat = Math.sin(2 * Math.PI * 3 * phase);
			params.arms = 1;
			params.armWave = Math.sin(2 * Math.PI * 4 * phase);
			params.sway = 10 * rageBeat;
			params.tilt += 5 * rageBeat;
			params.bob += 2 * Math.abs(rageBeat);
			params.mouthAperture = Math.max(params.mouthAperture, 0.50);
			params.mouthCurve = Math.min(params.mouthCurve, -0.95);
			params.browFurrow = 1;
			params.browRaise = 0.95;
			params.eyeNarrow = Math.max(params.eyeNarrow, 0.50);
		} else if (act.name === 'dizzy') {
			/* A wobble, a tilt and drooping lids: the room will not stay still. */
			var dizzyX = Math.sin(2 * Math.PI * phase);
			var dizzyY = Math.cos(2 * Math.PI * phase);
			params.sway = 10 * dizzyX;
			params.tilt += 6 * dizzyY;
			params.bob += 1.5 * Math.abs(dizzyX);
			params.pupil = 0.65;
			params.mouthAperture = Math.max(params.mouthAperture, 0.22);
			params.mouthCurve = 0.12;
			params.lidDroop = Math.max(params.lidDroop, 0.38);
			params.arms = Math.max(params.arms, 0.30);
		} else if (act.name === 'puke') {
			/* A heave, the mouth wide, the colour draining out of him. */
			var heave = Math.sin(2 * Math.PI * 2 * phase);
			params.bob += 6 * Math.max(0, heave);
			params.tilt += 5 * heave;
			params.mouthAperture = 0.95;
			params.mouthCurve = -0.70;
			params.browRaise = 0.90;
			params.browFurrow = 0.40;
			params.lidDroop = Math.max(params.lidDroop, 0.25);
			params.arms = Math.max(params.arms, 0.45);
			params.colorTemperature = -0.45;
		} else if (act.name === 'doze') {
			/* A few seconds with the eyes shut, breathing slowly. */
			params.blink = Math.max(params.blink, thejawnFaceClamp(arc * 1.8, 0, 1));
			params.bob += 1.2 * arc;
			params.arms = Math.max(params.arms, 0.30 * arc);
		}
	}

	/* The mouth rests shut in the quiet gaps, and while he dozes. An act that
	   opens the mouth (a yawn, a dance) keeps it open. */
	var mouthRest = (!reduced && !act && !opts.attentive && idleReady)
		? thejawnFaceMouthRest(actClock, params.mood) : 0;
	if (act && act.name === 'doze') { mouthRest = Math.max(mouthRest, arc); }
	params.mouthClose = thejawnFaceClamp(mouthRest, 0, 1);

	params.mouthAperture = thejawnFaceClamp(params.mouthAperture, 0, 1);
	params.mouthCurve = thejawnFaceClamp(params.mouthCurve, -1, 1);
	params.lidDroop = thejawnFaceClamp(params.lidDroop, 0, 1);
	params.browRaise = thejawnFaceClamp(params.browRaise, 0, 1);
	params.arms = thejawnFaceClamp(params.arms, 0, 1);
	params.sway = thejawnFaceClamp(params.sway, -20, 20);
	params.wink = params.wink === 1 || params.wink === 2 ? params.wink : 0;
	params.browFurrow = thejawnFaceClamp(params.browFurrow, 0, 1);
	params.eyeNarrow = thejawnFaceClamp(params.eyeNarrow, 0, 1);
	params.act = act ? act.name : '';
	params.actPhase = act ? thejawnFaceClamp(act.phase, 0, 1) : 0;
	params.reducedMotion = reduced;
	/* Secondary motion: the clock and a scale for tails, hair, rays and the
	   tongue. Numeric, so a mood blend carries them, and deterministic for a
	   fixed t. A dance speeds and doubles them; a doze quiets them. */
	params.seconds = reduced ? 0 : seconds;
	params.motionEnergy = thejawnFaceClamp(0.55 + (Number(params.arousal) || 0) * 0.55
		+ (act && act.name === 'dance' ? 0.9 : 0)
		+ (act && (act.name === 'stretch' || act.name === 'yawn') ? 0.25 : 0)
		- (act && act.name === 'doze' ? 0.55 : 0)
		- (String(params.mood) === 'tired' ? 0.25 : 0), 0.15, 2.2);
	params.motionSpeed = (act && act.name === 'dance') ? 2.1 : ((act && act.name === 'doze') ? 0.45 : 1);
	return params;
}

/* A smooth 0..1 ease, so a mood change settles instead of snapping. */
function thejawnFaceSmooth(k) {
	k = thejawnFaceClamp(k, 0, 1);
	return k * k * (3 - 2 * k);
}

/* Gaze easing, one frame at a time. Following the pointer is brisk; the return
   to centre when the pointer has been still is deliberately slow, so the eyes
   can be seen to come back to the person rather than jump. */
var THEJAWN_FACE_GAZE_FOLLOW = 0.20;
var THEJAWN_FACE_GAZE_RETURN = 0.055;

function thejawnFaceGazeStep(from, to, returning) {
	var a = Number(from), b = Number(to);
	if (!isFinite(a)) { a = 0; }
	if (!isFinite(b)) { b = a; }
	var k = returning ? THEJAWN_FACE_GAZE_RETURN : THEJAWN_FACE_GAZE_FOLLOW;
	return a + (b - a) * k;
}

/* Blend two complete parameter sets. Numbers interpolate, the gaze pairs
   interpolate component-wise, and everything categorical (mood, outfit,
   accessories, act) comes from `to` so the destination always wins. */
function thejawnFaceBlend(from, to, k) {
	if (!from || !to) { return to; }
	var t = thejawnFaceClamp(k, 0, 1);
	var out = {};
	for (var key in to) {
		if (!Object.prototype.hasOwnProperty.call(to, key)) { continue; }
		var a = from[key], b = to[key];
		if (typeof a === 'number' && typeof b === 'number') {
			out[key] = a + (b - a) * t;
		} else if (key === 'gaze' && a && b && typeof a.x === 'number' && typeof b.x === 'number') {
			out[key] = { x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t };
		} else {
			out[key] = b;
		}
	}
	return out;
}

/* The counter: a lens whose size comes from the aperture and whose whole shape
   bends with the curve. Positive curve lifts the corners and bows the middle
   down (a smile); negative does the reverse (a frown). `close` (0..1) collapses
   the lens between its corners, so a resting mouth is a single inked line and a
   doze shuts it completely. A previous bend moved the lens without tilting it,
   so an angry preset read almost like a calm one. */
function thejawnFaceMouthPath(cx, cy, aperture, curve, close) {
	var a = thejawnFaceClamp(aperture, 0, 1);
	var c = thejawnFaceClamp(curve, -1, 1);
	var shut = thejawnFaceClamp(close == null ? 0 : close, 0, 1);
	var halfW = 18 + 12 * a;
	var halfH = (8 + 24 * a) * (1 - shut);
	var bend = c * (5 + 7 * a);
	var cornerY = cy - bend * 0.55;
	return 'M ' + (cx - halfW).toFixed(2) + ' ' + cornerY.toFixed(2)
		+ ' Q ' + cx.toFixed(2) + ' ' + (cy - halfH + bend).toFixed(2) + ' ' + (cx + halfW).toFixed(2) + ' ' + cornerY.toFixed(2)
		+ ' Q ' + cx.toFixed(2) + ' ' + (cy + halfH + bend).toFixed(2) + ' ' + (cx - halfW).toFixed(2) + ' ' + cornerY.toFixed(2)
		+ ' Z';
}

function thejawnFaceById(svg, id) {
	return svg && svg.querySelector ? svg.querySelector('#' + id) : null;
}

/* Apply a parameter set to the rig. opts.outfit and opts.accessories override
   the set, so a caller can dress the same face without touching the mood. */
function thejawnFaceApply(svg, params, opts) {
	if (!svg || !params) { return null; }
	opts = opts || {};

	var rig = thejawnFaceById(svg, 'thejawn-rig');
	var tilt = Number(params.tilt) || 0;
	var bob = Number(params.bob) || 0;
	var sway = Number(params.sway) || 0;
	var scale = 1 + (Number(params.breath) || 0) * 0.012;
	var lookDown = params.gaze ? thejawnFaceClamp(Number(params.gaze.y) || 0, 0, 1) : 0;
	if (rig) {
		/* sway is the dance beat; everything turns about the same centre so the
		   ground shadow stays put and the face never leaves the viewBox. A gaze
		   below him also dips the whole face a little, so looking down reads. */
		rig.setAttribute('transform',
			'translate(0 ' + (bob + lookDown * 1.6).toFixed(2) + ') '
			+ 'translate(100 140) rotate(' + (tilt + sway).toFixed(2) + ') scale(' + scale.toFixed(4) + ') translate(-100 -140)');
	}

	var mouth = thejawnFaceById(svg, 'thejawn-mouth');
	var rim = thejawnFaceById(svg, 'thejawn-mouth-rim');
	var cx = mouth ? Number(mouth.getAttribute('data-cx')) : 96;
	var cy = mouth ? Number(mouth.getAttribute('data-cy')) : 172;
	if (!isFinite(cx)) { cx = 96; }
	if (!isFinite(cy)) { cy = 172; }
	var mouthPath = thejawnFaceMouthPath(cx, cy, params.mouthAperture, params.mouthCurve, params.mouthClose);
	if (mouth) { mouth.setAttribute('d', mouthPath); }
	if (rim) { rim.setAttribute('d', mouthPath); }
	/* Data characters fill the counter (Jawn, the logo, keeps the hole):
	   the interior and the teeth clip follow the same lens. */
	var mouthFill = thejawnFaceById(svg, 'thejawn-mouth-fill');
	if (mouthFill) { mouthFill.setAttribute('d', mouthPath); }
	var mouthFillClip = thejawnFaceById(svg, 'thejawn-mouth-fill-clip');
	if (mouthFillClip) { mouthFillClip.setAttribute('d', mouthPath); }

	var gazeX = params.gaze ? params.gaze.x : 0;
	var gazeY = params.gaze ? params.gaze.y : 0;
	if (opts.gaze) {
		var gx = Number(opts.gaze.x), gy = Number(opts.gaze.y);
		if (isFinite(gx)) { gazeX = thejawnFaceClamp(gx, -1, 1); }
		if (isFinite(gy)) { gazeY = thejawnFaceClamp(gy, -1, 1); }
	}
	var pupilR = 4.5 * (Number(params.pupil) || 1);
	var lidY = -34 + (Number(params.lidDroop) || 0) * 14 + (Number(params.blink) || 0) * 34;
	var narrow = thejawnFaceClamp(Number(params.eyeNarrow) || 0, 0, 1);
	var scleraRy = 11 * (1 - 0.42 * narrow);
	var wink = Number(params.wink) || 0;
	var furrow = thejawnFaceClamp(Number(params.browFurrow) || 0, 0, 1);
	var sides = ['left', 'right'];
	for (var i = 0; i < sides.length; i++) {
		var side = sides[i];
		var sclera = thejawnFaceById(svg, 'thejawn-sclera-' + side);
		if (sclera) { sclera.setAttribute('ry', scleraRy.toFixed(2)); }
		var scleraOutline = thejawnFaceById(svg, 'thejawn-sclera-outline-' + side);
		if (scleraOutline) { scleraOutline.setAttribute('ry', scleraRy.toFixed(2)); }
		var pupil = thejawnFaceById(svg, 'thejawn-pupil-' + side);
		if (pupil) {
			pupil.setAttribute('transform',
				'translate(' + (gazeX * 5).toFixed(2) + ' ' + (gazeY * 5).toFixed(2) + ')');
		}
		var dot = thejawnFaceById(svg, 'thejawn-pupil-dot-' + side);
		if (dot) { dot.setAttribute('r', pupilR.toFixed(2)); }
		var lid = thejawnFaceById(svg, 'thejawn-lid-' + side);
		if (lid) {
			var eyeLidY = ((wink === 1 && side === 'left') || (wink === 2 && side === 'right')) ? 0 : lidY;
			if (gazeY > 0) { eyeLidY += gazeY * 18; }
			lid.setAttribute('transform', 'translate(0 ' + eyeLidY.toFixed(2) + ')');
		}
		var brow = thejawnFaceById(svg, 'thejawn-brow-' + side);
		if (brow) {
			var bx = side === 'left' ? 86 : 104;
			var angle = (side === 'left' ? 1 : -1)
				* ((Number(params.valence) || 0) * 5 + furrow * 14);
			var lift = -(Number(params.browRaise) || 0) * 5 + furrow * 3;
			brow.setAttribute('transform',
				'translate(0 ' + lift.toFixed(2) + ') rotate(' + angle.toFixed(2) + ' ' + bx + ' 88)');
			brow.setAttribute('opacity', (0.5 + 0.5 * (Number(params.browRaise) || 0)).toFixed(2));
		}
	}

	/* The arms open from their resting sling to a small hug as `arms` rises.
	   Each character supplies its own pivot and open angle, so a head-only
	   character raises arms from its shoulders rather than its neck. */
	var arms = thejawnFaceClamp(Number(params.arms) || 0, 0, 1);
	var armsGroup = thejawnFaceById(svg, 'thejawn-arms');
	if (armsGroup) {
		armsGroup.setAttribute('opacity', arms.toFixed(3));
		armsGroup.setAttribute('transform', 'translate(0 ' + (-5 * arms).toFixed(2) + ')');
		var armSides = [ [ 'left', 1 ], [ 'right', -1 ] ];
		for (var as = 0; as < armSides.length; as++) {
			var armSide = armSides[as][0];
			var armDir = armSides[as][1];
			var armEl = thejawnFaceById(svg, 'thejawn-arm-' + armSide);
			if (!armEl) { continue; }
			var armPivot = (armEl.getAttribute('data-arm-pivot') || (armSide === 'left' ? '58 166' : '142 166')).replace(/^\s+|\s+$/g, '').split(/\s+/);
			var armPx = Number(armPivot[0]);
			var armPy = Number(armPivot[1]);
			if (!isFinite(armPx)) { armPx = armSide === 'left' ? 58 : 142; }
			if (!isFinite(armPy)) { armPy = 166; }
			var armOpen = Number(armEl.getAttribute('data-arm-open'));
			if (!isFinite(armOpen) || armOpen <= 0) { armOpen = 145; }
			var armWave = Number(params.armWave) || 0;
			armEl.setAttribute('transform',
				'rotate(' + (armDir * armOpen * arms + armDir * armWave * 22).toFixed(2) + ' ' + armPx + ' ' + armPy + ')');
		}
	}

	var outfit = opts.outfit || params.outfit || 'doctor';
	svg.setAttribute('data-outfit', outfit);
	var outfits = svg.querySelectorAll ? svg.querySelectorAll('g[data-outfit]') : [];
	for (var o = 0; o < outfits.length; o++) {
		outfits[o].style.display =
			(outfits[o].getAttribute('data-outfit') === outfit) ? '' : 'none';
	}

	var accessories = opts.accessories || params.accessories || [];
	if (!accessories.length && THEJAWN_OUTFIT_ACCESSORIES[outfit]) {
		accessories = THEJAWN_OUTFIT_ACCESSORIES[outfit];
	}
	var props = svg.querySelectorAll ? svg.querySelectorAll('[data-accessory]') : [];
	for (var a = 0; a < props.length; a++) {
		var name = props[a].getAttribute('data-accessory');
		props[a].style.display = (accessories.indexOf(name) >= 0) ? '' : 'none';
	}

	/* Secondary motion. Every [data-motion] group is a tail, a lock of hair, a
	   tongue, a set of rays or a tie; the attributes choose the motion and the
	   role name is only a label. Reduced motion holds each part at its authored
	   pose and hides a tongue. */
	var motionGroups = svg.__thejawnFaceMotion;
	if (!motionGroups) {
		motionGroups = svg.querySelectorAll ? svg.querySelectorAll('[data-motion]') : [];
		if (svg.__thejawnFace) { svg.__thejawnFaceMotion = motionGroups; }
	}
	var motionSeconds = Number(params.seconds);
	if (!isFinite(motionSeconds)) { motionSeconds = 0; }
	var motionEnergy = Number(params.motionEnergy);
	if (!isFinite(motionEnergy)) { motionEnergy = 1; }
	var motionSpeed = Number(params.motionSpeed);
	if (!isFinite(motionSpeed) || motionSpeed <= 0) { motionSpeed = 1; }
	for (var m = 0; m < motionGroups.length; m++) {
		var part = motionGroups[m];
		var base = part.getAttribute('data-motion-base');
		if (base === null) {
			base = part.getAttribute('transform') || '';
			part.setAttribute('data-motion-base', base);
		}
		var gesture = part.getAttribute('data-gesture') || '';
		if (params.reducedMotion) {
			if (base) { part.setAttribute('transform', base); }
			else { part.removeAttribute('transform'); }
			if (gesture === 'tongue') { part.setAttribute('opacity', '0'); }
			continue;
		}
		var pivot = (part.getAttribute('data-pivot') || '100 120').replace(/^\s+|\s+$/g, '').split(/\s+/);
		var px = Number(pivot[0]);
		var py = Number(pivot[1]);
		if (!isFinite(px)) { px = 100; }
		if (!isFinite(py)) { py = 120; }
		var swing = Number(part.getAttribute('data-swing'));
		if (!isFinite(swing)) { swing = 6; }
		var speed = Number(part.getAttribute('data-speed'));
		if (!isFinite(speed) || speed <= 0) { speed = 1; }
		var phase = Number(part.getAttribute('data-phase'));
		if (!isFinite(phase)) { phase = 0; }
		var angle = thejawnFaceMotionAngle(motionSeconds, swing, speed * motionSpeed, phase, motionEnergy);
		var transform = 'rotate(' + angle.toFixed(2) + ' ' + px + ' ' + py + ')';
		if (gesture === 'spin') {
			var spin = Number(part.getAttribute('data-spin'));
			if (!isFinite(spin)) { spin = 3; }
			transform = 'rotate(' + ((motionSeconds * spin) % 360).toFixed(2) + ' ' + px + ' ' + py + ')';
		} else if (gesture === 'pulse') {
			var pulse = 1 + 0.045 * Math.sin(2 * Math.PI * 0.5 * motionSeconds + phase * 2 * Math.PI);
			transform = 'translate(' + px + ' ' + py + ') scale(' + pulse.toFixed(3) + ') translate(' + (-px) + ' ' + (-py) + ') ' + transform;
		} else if (gesture === 'tongue') {
			var period = Number(part.getAttribute('data-period'));
			if (!isFinite(period) || period <= 0) { period = 7; }
			var length = Number(part.getAttribute('data-length'));
			if (!isFinite(length) || length <= 0) { length = 0.8; }
			var envelope = thejawnFaceMotionPulse(motionSeconds, period, length, phase);
			var reach = Number(part.getAttribute('data-reach'));
			if (!isFinite(reach)) { reach = 24; }
			var tongueAngle = Number(part.getAttribute('data-angle'));
			if (!isFinite(tongueAngle)) { tongueAngle = 0; }
			var radians = tongueAngle * Math.PI / 180;
			var dx = reach * envelope * Math.cos(radians);
			var dy = reach * envelope * Math.sin(radians);
			transform = 'translate(' + dx.toFixed(2) + ' ' + dy.toFixed(2) + ') ' + transform;
			part.setAttribute('opacity', envelope > 0.02 ? '1' : '0');
		} else if (gesture === 'twitch') {
			var tPeriod = Number(part.getAttribute('data-period'));
			if (!isFinite(tPeriod) || tPeriod <= 0) { tPeriod = 6; }
			var tLength = Number(part.getAttribute('data-length'));
			if (!isFinite(tLength) || tLength <= 0) { tLength = 0.35; }
			var twitch = thejawnFaceMotionPulse(motionSeconds, tPeriod, tLength, phase);
			transform = 'rotate(' + (angle + swing * 0.8 * twitch).toFixed(2) + ' ' + px + ' ' + py + ')';
		}
		part.setAttribute('transform', base ? base + ' ' + transform : transform);
	}

	var temp = Number(params.colorTemperature) || 0;
	var warm = thejawnFaceById(svg, 'thejawn-warm');
	var cool = thejawnFaceById(svg, 'thejawn-cool');
	if (warm) { warm.setAttribute('opacity', (temp > 0 ? temp * 0.16 : 0).toFixed(3)); }
	if (cool) { cool.setAttribute('opacity', (temp < 0 ? -temp * 0.16 : 0).toFixed(3)); }

	/* The same numbers as custom properties, for a host that wants to style
	   around the face without reading the parameter object. */
	if (svg.style && svg.style.setProperty) {
		svg.style.setProperty('--thejawn-valence', (Number(params.valence) || 0).toFixed(3));
		svg.style.setProperty('--thejawn-arousal', (Number(params.arousal) || 0).toFixed(3));
		svg.style.setProperty('--thejawn-openness', (Number(params.openness) || 0).toFixed(3));
		svg.style.setProperty('--thejawn-attention', (Number(params.attention) || 0).toFixed(3));
		svg.style.setProperty('--thejawn-temperature', temp.toFixed(3));
		svg.style.setProperty('--thejawn-blink', (Number(params.blink) || 0).toFixed(3));
	}

	if (params.mood) { svg.setAttribute('data-mood', params.mood); }
	return params;
}

/* Start the idle loop. Honors prefers-reduced-motion: a still mood is applied
   once and no frame is requested. Returns the controller stored on the SVG. */
function thejawnFaceMount(svg, opts) {
	if (!svg) { return null; }
	opts = opts || {};
	/* Every caller wants a dressed face, and a character with data-outfits
	   changes clothes by the day even when the caller forgets to ask. An
	   outfit picked here, or one a caller passes with `daily: true`, keeps
	   rotating at day rollover (see draw below); an outfit passed without
	   `daily` is a deliberate lock (the demo's doctor) and stays. */
	var outfitGiven = !!opts.outfit;
	if (!opts.outfit) { opts.outfit = thejawnFaceOutfitFor(svg); }
	var reduced;
	if (typeof opts.reducedMotion === 'boolean') {
		reduced = opts.reducedMotion;
	} else {
		reduced = !!(typeof window !== 'undefined' && window.matchMedia
			&& window.matchMedia('(prefers-reduced-motion: reduce)').matches);
	}
	var existing = svg.__thejawnFace;
	if (existing && existing.raf) { cancelAnimationFrame(existing.raf); }
	var state = existing || (svg.__thejawnFace = {});
	state.mood = thejawnFaceMoodName(opts.mood || svg.getAttribute('data-mood'));
	state.moodFrom = null;
	state.moodAt = null;
	state.lastSeconds = 0;
	state.gaze = null;
	state.opts = opts;
	state.dailyOutfit = !!opts.daily || !outfitGiven;
	state.outfitDay = thejawnFaceDayIndex();
	state.reduced = reduced;
	state.start = (typeof opts.time === 'number') ? opts.time
		: ((typeof performance !== 'undefined' && performance.now) ? performance.now() / 1000 : Date.now() / 1000);
	/* A mood change eases over this long instead of snapping: a hover opens him up
	   (and raises his arms) over about half a second. */
	state.transition = (typeof opts.moodTransitionMs === 'number' && isFinite(opts.moodTransitionMs))
		? Math.max(0, opts.moodTransitionMs) : 420;

	/* One draw's options: the mount options, plus the gaze eased toward whatever
	   target the host last set, so aiming and returning to centre both glide. */
	function drawOptions() {
		var out = {};
		for (var key in state.opts) {
			if (Object.prototype.hasOwnProperty.call(state.opts, key)) { out[key] = state.opts[key]; }
		}
		out.reducedMotion = state.reduced;
		if (state.opts.gaze) {
			var gx = Number(state.opts.gaze.x), gy = Number(state.opts.gaze.y);
			if (!state.gaze) {
				state.gaze = { x: isFinite(gx) ? gx : 0, y: isFinite(gy) ? gy : 0 };
			} else {
				var returning = Math.abs(gx) < 0.0001 && Math.abs(gy) < 0.0001;
				if (isFinite(gx)) { state.gaze.x = thejawnFaceGazeStep(state.gaze.x, gx, returning); }
				if (isFinite(gy)) { state.gaze.y = thejawnFaceGazeStep(state.gaze.y, gy, returning); }
			}
			/* gazeBase, not gaze: the act's look-around and yawn still add on top. */
			out.gazeBase = { x: state.gaze.x, y: state.gaze.y };
		} else {
			state.gaze = null;
		}
		return out;
	}

	function draw(seconds) {
		state.lastSeconds = seconds;
		/* Day rollover: a face mounted yesterday wears yesterday's coat
		   forever unless the loop re-picks. Daily outfits re-pick here;
		   a locked outfit (opts.daily unset, outfit given) never moves. */
		if (state.dailyOutfit) {
			var today = thejawnFaceDayIndex();
			if (today !== state.outfitDay) {
				state.outfitDay = today;
				state.opts.outfit = thejawnFaceOutfitFor(svg);
			}
		}
		var drawOpts = drawOptions();
		var params = thejawnFaceState(state.mood, seconds, drawOpts);
		if (state.moodFrom && state.moodAt !== null) {
			var elapsed = seconds - state.moodAt;
			var span = state.transition / 1000;
			if (span > 0 && elapsed >= 0 && elapsed < span) {
				var k = thejawnFaceSmooth(elapsed / span);
				params = thejawnFaceBlend(
					thejawnFaceState(state.moodFrom, seconds, drawOpts), params, k);
			} else {
				state.moodFrom = null;
				state.moodAt = null;
			}
		}
		thejawnFaceApply(svg, params, drawOpts);
	}

	state.setMood = function (mood) {
		var next = thejawnFaceMoodName(mood);
		if (next === state.mood) { return; }
		state.moodFrom = state.mood;
		state.moodAt = (typeof state.lastSeconds === 'number') ? state.lastSeconds : 0;
		state.mood = next;
		svg.setAttribute('data-mood', state.mood);
		if (state.reduced) {
			state.moodFrom = null;
			state.moodAt = null;
			draw(0);
		}
	};

	state.stop = function () {
		if (state.raf) { cancelAnimationFrame(state.raf); }
		state.raf = null;
		svg.setAttribute('data-animated', 'false');
	};

	svg.setAttribute('data-reduced-motion', reduced ? 'true' : 'false');

	if (reduced) {
		draw(0);
		svg.setAttribute('data-animated', 'false');
	} else {
		var frame = function (now) {
			/* A re-render replaces the window's SVG; the detached node's loop
			   has no reason to keep running. */
			if (svg.isConnected === false) { state.stop(); return; }
			draw(now / 1000 - state.start);
			if (state === svg.__thejawnFace) { state.raf = requestAnimationFrame(frame); }
		};
		state.raf = requestAnimationFrame(frame);
		svg.setAttribute('data-animated', 'true');
	}
	return state;
}

/* Change the mood of a mounted face, or apply a still frame to an unmounted
   one. Returns the normalized mood name. */
function thejawnFaceSetMood(svg, mood) {
	if (!svg) { return null; }
	var state = svg.__thejawnFace;
	if (state && state.setMood) {
		state.setMood(mood);
		return state.mood;
	}
	var name = thejawnFaceMoodName(mood);
	svg.setAttribute('data-mood', name);
	thejawnFaceApply(svg, thejawnFaceState(name, 0, { reducedMotion: true }), {});
	return name;
}

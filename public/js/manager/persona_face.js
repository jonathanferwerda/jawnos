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
		browRaise: 0.55, lidDroop: 0.00
	},
	pleased: {
		valence: 0.90, arousal: 0.45, openness: 0.70, attention: 0.60,
		posture: 0.2, tilt: 3, mouthAperture: 0.40, mouthCurve: 0.85,
		gaze: { x: 0.10, y: -0.05 }, pupil: 1.05, colorTemperature: 0.30,
		browRaise: 0.30, lidDroop: 0.00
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
		browRaise: 0.45, lidDroop: 0.00
	},
	guarded: {
		valence: -0.35, arousal: 0.50, openness: 0.15, attention: 0.75,
		posture: -0.3, tilt: -8, mouthAperture: 0.04, mouthCurve: -0.35,
		gaze: { x: -0.55, y: 0.20 }, pupil: 0.65, colorTemperature: -0.35,
		browRaise: 0.00, lidDroop: 0.15
	},
	annoyed: {
		valence: -0.55, arousal: 0.65, openness: 0.20, attention: 0.95,
		posture: -0.1, tilt: -4, mouthAperture: 0.10, mouthCurve: -0.75,
		gaze: { x: 0.0, y: 0.0 }, pupil: 0.75, colorTemperature: -0.20,
		browRaise: 0.00, lidDroop: 0.00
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

/* Pure: mood + seconds + opts -> every parameter the rig reads.
   opts.reducedMotion keeps the mood but removes the bob, blink and gaze drift,
   so the same call at any t returns the same still face. */
function thejawnFaceState(mood, t, opts) {
	opts = opts || {};
	var seconds = (typeof t === 'number' && isFinite(t)) ? t : 0;
	var reduced = !!opts.reducedMotion;
	var params = thejawnFacePreset(mood);
	var seed = thejawnFaceHash(params.mood);

	var breath = reduced ? 0 : Math.sin(2 * Math.PI * 0.25 * seconds);
	var blink = reduced ? 0 : thejawnFaceBlink(seconds, params.mood);
	var driftX = reduced ? 0 : 0.10 * Math.sin(2 * Math.PI * 0.07 * seconds + (seed % 628) / 100);
	var driftY = reduced ? 0 : 0.06 * Math.sin(2 * Math.PI * 0.05 * seconds + ((seed >>> 8) % 628) / 100);

	params.breath = breath;
	params.blink = blink;
	params.bob = params.posture + (reduced ? 0 : breath * 1.2);
	params.gaze = {
		x: thejawnFaceClamp(params.gaze.x + driftX, -1, 1),
		y: thejawnFaceClamp(params.gaze.y + driftY, -1, 1)
	};
	params.mouthAperture = thejawnFaceClamp(params.mouthAperture, 0, 1);
	params.mouthCurve = thejawnFaceClamp(params.mouthCurve, -1, 1);
	params.lidDroop = thejawnFaceClamp(params.lidDroop, 0, 1);
	params.browRaise = thejawnFaceClamp(params.browRaise, 0, 1);
	params.reducedMotion = reduced;
	return params;
}

/* The counter: a lens whose width and height come from the aperture and whose
   centre line bows with the curve. Positive curve is a smile (the opening bows
   down between the corners), negative a frown. */
function thejawnFaceMouthPath(cx, cy, aperture, curve) {
	var a = thejawnFaceClamp(aperture, 0, 1);
	var c = thejawnFaceClamp(curve, -1, 1);
	var halfW = 18 + 12 * a;
	var halfH = 9 + 26 * a;
	var bend = c * 7;
	return 'M ' + (cx - halfW).toFixed(2) + ' ' + cy.toFixed(2)
		+ ' Q ' + cx.toFixed(2) + ' ' + (cy - halfH + bend).toFixed(2) + ' ' + (cx + halfW).toFixed(2) + ' ' + cy.toFixed(2)
		+ ' Q ' + cx.toFixed(2) + ' ' + (cy + halfH + bend).toFixed(2) + ' ' + (cx - halfW).toFixed(2) + ' ' + cy.toFixed(2)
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
	if (rig) {
		var tilt = Number(params.tilt) || 0;
		var bob = Number(params.bob) || 0;
		var scale = 1 + (Number(params.breath) || 0) * 0.012;
		rig.setAttribute('transform',
			'translate(0 ' + bob.toFixed(2) + ') '
			+ 'translate(100 140) rotate(' + tilt.toFixed(2) + ') scale(' + scale.toFixed(4) + ') translate(-100 -140)');
	}

	var mouth = thejawnFaceById(svg, 'thejawn-mouth');
	var rim = thejawnFaceById(svg, 'thejawn-mouth-rim');
	var cx = mouth ? Number(mouth.getAttribute('data-cx')) : 96;
	var cy = mouth ? Number(mouth.getAttribute('data-cy')) : 172;
	if (!isFinite(cx)) { cx = 96; }
	if (!isFinite(cy)) { cy = 172; }
	var mouthPath = thejawnFaceMouthPath(cx, cy, params.mouthAperture, params.mouthCurve);
	if (mouth) { mouth.setAttribute('d', mouthPath); }
	if (rim) { rim.setAttribute('d', mouthPath); }

	var gazeX = params.gaze ? params.gaze.x : 0;
	var gazeY = params.gaze ? params.gaze.y : 0;
	if (opts.gaze) {
		var gx = Number(opts.gaze.x), gy = Number(opts.gaze.y);
		if (isFinite(gx)) { gazeX = thejawnFaceClamp(gx, -1, 1); }
		if (isFinite(gy)) { gazeY = thejawnFaceClamp(gy, -1, 1); }
	}
	var pupilR = 4.5 * (Number(params.pupil) || 1);
	var lidY = -34 + (Number(params.lidDroop) || 0) * 14 + (Number(params.blink) || 0) * 34;
	var sides = ['left', 'right'];
	for (var i = 0; i < sides.length; i++) {
		var side = sides[i];
		var pupil = thejawnFaceById(svg, 'thejawn-pupil-' + side);
		if (pupil) {
			pupil.setAttribute('transform',
				'translate(' + (gazeX * 5).toFixed(2) + ' ' + (gazeY * 4).toFixed(2) + ')');
		}
		var dot = thejawnFaceById(svg, 'thejawn-pupil-dot-' + side);
		if (dot) { dot.setAttribute('r', pupilR.toFixed(2)); }
		var lid = thejawnFaceById(svg, 'thejawn-lid-' + side);
		if (lid) { lid.setAttribute('transform', 'translate(0 ' + lidY.toFixed(2) + ')'); }
		var brow = thejawnFaceById(svg, 'thejawn-brow-' + side);
		if (brow) {
			var bx = side === 'left' ? 86 : 104;
			var angle = (side === 'left' ? 1 : -1) * (Number(params.valence) || 0) * 5;
			var lift = -(Number(params.browRaise) || 0) * 5;
			brow.setAttribute('transform',
				'translate(0 ' + lift.toFixed(2) + ') rotate(' + angle.toFixed(2) + ' ' + bx + ' 88)');
			brow.setAttribute('opacity', (0.35 + 0.65 * (Number(params.browRaise) || 0)).toFixed(2));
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
	state.opts = opts;
	state.reduced = reduced;
	state.start = (typeof opts.time === 'number') ? opts.time
		: ((typeof performance !== 'undefined' && performance.now) ? performance.now() / 1000 : Date.now() / 1000);

	function draw(seconds) {
		var params = thejawnFaceState(state.mood, seconds, { reducedMotion: state.reduced });
		thejawnFaceApply(svg, params, state.opts);
	}

	state.setMood = function (mood) {
		state.mood = thejawnFaceMoodName(mood);
		svg.setAttribute('data-mood', state.mood);
		if (state.reduced) { draw(0); }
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

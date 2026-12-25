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
	speaking: 0,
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
var THEJAWN_OUTFITS = ['plain', 'sweater', 'doctor', 'cap', 'scarf', 'suit', 'jeans', 'leather_jacket', 'top_hat', 'ballcap', 'toque', 'cowboy_hat', 'hoodie'];

/* Adopt the server's wardrobe order (`Voice.pm` voice_companion_outfits), so
   a change lands without editing this file. The list above is the pre-fetch
   fallback; t/1631 fails if the two drift apart. */
function thejawnFaceSetOutfits(list) {
	if (!list || typeof list.length !== 'number' || !list.length) { return false; }
	var clean = [];
	for (var i = 0; i < list.length; i++) {
		var name = String(list[i]).replace(/^\s+|\s+$/g, '');
		if (name) { clean.push(name); }
	}
	if (!clean.length) { return false; }
	if (clean.join('|') === THEJAWN_OUTFITS.join('|')) { return false; }
	THEJAWN_OUTFITS = clean;
	return true;
}

/* Accessories that belong to one outfit rather than every day. The apply step
   shows these until a caller passes an accessory list of its own. */
var THEJAWN_OUTFIT_ACCESSORIES = {
	suit: ['tie']
};

/* Jawn's own accessories, one a day on the days no outfit claims one (the
   suit's tie still wins on suit days). A data character rotates its own list
   from data-accessories instead; see thejawnFaceAccessoriesFor. */
var THEJAWN_DAILY_ACCESSORIES = ['bowtie', 'medal'];

/* The weather wardrobe. One shared layer dresses every character for the
   house's weather when Health's Guide pill has the switch on (the setting is
   house-wide): a raincoat with an umbrella, a parka for snow or cold, or a sun
   hat and shades for a hot day. The server's /manager/weather/guide answers
   the kind; this file only paints it, so no character data needs a weather
   outfit and a new cast member inherits the wardrobe. */
var THEJAWN_WEATHER_KINDS = { rain: 1, snow: 1, cold: 1, hot: 1 };
var thejawnWeatherState = { enabled: 0, kind: '', at: 0, loading: 0 };

function thejawnWeatherSettingOn() {
	if (typeof window === 'undefined') { return false; }
	return window.jawnos_guide_weather === 1 || window.jawnos_guide_weather === true
		|| window.JAWNOS_GUIDE_WEATHER_ENABLED === 1 || window.JAWNOS_GUIDE_WEATHER_ENABLED === true;
}

function thejawnWeatherKind() {
	return (thejawnWeatherState.enabled && THEJAWN_WEATHER_KINDS[thejawnWeatherState.kind])
		? thejawnWeatherState.kind : '';
}

function thejawnWeatherColor(svg, name, fallback) {
	var value = '';
	try {
		if (typeof getComputedStyle === 'function') {
			value = getComputedStyle(svg).getPropertyValue(name) || '';
		}
	} catch (e) { value = ''; }
	if (!value && svg && svg.style && svg.style.getPropertyValue) {
		value = svg.style.getPropertyValue(name) || '';
	}
	value = String(value).replace(/^\s+|\s+$/g, '');
	return /^#[0-9a-fA-F]{3,8}$/.test(value) ? value : fallback;
}

/* The weather fit for one rig, read from the anchors the rig already
   declares: the eye clips (centre and size of each painted opening), the
   mouth centre, and data-frame-inset (the transparent padding fractions the
   templates emit, so the coat can size itself to the painted figure rather
   than to the whole 200x240 box). Defaults are the shared vector rig
   (eyes 86/104,103, mouth 93,170, figure filling the box). A raster or
   semi-realistic figure whose face sits high and small in the box - eyes
   at y58, say - gets a hat scaled to sit on its head instead of the shared
   hat at y24-92 centred x100, which covered its eyes outright. */
function thejawnWeatherFit(svg) {
	var fit = { eyeMidX: 95, eyeMidY: 103, eyeTop: 92, eyeSpan: 18,
		eyeL: { x: 86, y: 103, rx: 8, ry: 11 }, eyeR: { x: 104, y: 103, rx: 8, ry: 11 },
		mouthCx: 93, mouthCy: 170, figL: 0, figT: 0, figW: 200, figH: 240 };
	if (!svg || !svg.querySelector) { return fit; }
	var eyeOf = function (side, dx, dy) {
		var el = null;
		var clip = thejawnFaceById(svg, 'thejawn-eye-clip-' + side);
		if (clip && clip.querySelectorAll) {
			var found = clip.querySelectorAll('ellipse');
			if (found && found.length) { el = found[0]; }
		}
		if (!el && clip && clip.getAttribute) { el = clip; }
		if (el && el.getAttribute) {
			var cx = Number(el.getAttribute('cx')), cy = Number(el.getAttribute('cy'));
			var rx = Number(el.getAttribute('rx')), ry = Number(el.getAttribute('ry'));
			if (isFinite(cx) && isFinite(cy)) {
				return { x: cx, y: cy,
					rx: isFinite(rx) && rx > 0 ? rx : 8,
					ry: isFinite(ry) && ry > 0 ? ry : 11 };
			}
		}
		return { x: dx, y: dy, rx: 8, ry: 11 };
	};
	var left = eyeOf('left', 86, 103), right = eyeOf('right', 104, 103);
	fit.eyeL = left; fit.eyeR = right;
	fit.eyeMidX = (left.x + right.x) / 2;
	fit.eyeMidY = (left.y + right.y) / 2;
	fit.eyeTop = Math.min(left.y - left.ry, right.y - right.ry);
	fit.eyeSpan = Math.abs(right.x - left.x) || 18;
	var mouth = thejawnFaceById(svg, 'thejawn-mouth');
	if (mouth && mouth.getAttribute) {
		var mcx = Number(mouth.getAttribute('data-cx')), mcy = Number(mouth.getAttribute('data-cy'));
		if (isFinite(mcx)) { fit.mouthCx = mcx; }
		if (isFinite(mcy)) { fit.mouthCy = mcy; }
	}
	var inset = svg.getAttribute ? String(svg.getAttribute('data-frame-inset') || '') : '';
	var parts = inset.split(',');
	if (parts.length === 4) {
		var frac = parts.map(function (v) { var n = Number(v); return isFinite(n) ? n : 0; });
		fit.figL = frac[0] * 200; fit.figT = frac[1] * 240;
		fit.figW = 200 * (1 - frac[0] - frac[2]);
		fit.figH = 240 * (1 - frac[1] - frac[3]);
		if (!(fit.figW > 20)) { fit.figW = 200; }
		if (!(fit.figH > 20)) { fit.figH = 240; }
	}
	return fit;
}

/* One shared markup function: the three weather coats sit over the torso with
   a V opening that keeps the mouth clear, and every extra (umbrella, beanie,
   shades) is drawn above or beside the face rather than over it. A rig can
   ask for its coat to sit left or right of the drawn centre (Jawn's J does,
   through data-weather-coat-nudge); the nudge moves the coat alone, never the
   hat, umbrella or flakes. When the paint step passes a fit (shades.fit,
   from thejawnWeatherFit) the shared art is scaled and placed on this rig:
   the hats sit on the head between the figure top and the eyes, the shades
   sit on the eyes, the umbrella stands beside the head, and the coat is
   centred under the face at the figure's own width instead of the shared
   140-wide coat centred x100 - which hung to the right of Jawn's narrow
   neck and swamped the smaller semi-realistic figures. A rig's own
   data-weather-shades-* placement still wins over the fitted shades. */
function thejawnWeatherMarkup(kind, accent, ink, white, nudge, shades) {
	var dx = Number(nudge) || 0;
	shades = shades || {};
	var shadeTx = Number(shades.tx) || 0;
	var shadeTy = Number(shades.ty) || 0;
	var shadeSx = Number(shades.sx);
	if (!isFinite(shadeSx) || shadeSx <= 0) { shadeSx = 1; }
	var fit = shades.fit || null;
	var clampN = function (v, lo, hi) { return v < lo ? lo : (v > hi ? hi : v); };
	var num = function (v, d) { var n = Number(v); return isFinite(n) ? n : d; };
	var wrapFit = function (markup, tx, ty, sx, sy) {
		if (!fit) { return markup; }
		return '<g transform="translate(' + tx.toFixed(2) + ' ' + ty.toFixed(2)
			+ ') scale(' + sx.toFixed(3) + ' ' + sy.toFixed(3) + ')">' + markup + '</g>';
	};
	/* Hat scale: no larger than the eye span allows, and small enough that
	   the dome still fits between the top of the box and the eyes. A rig
	   whose eyes bulge at the very top of its head gets a small hat
	   perched there - the only size whose dome is visible at all. */
	var hatS = 1, shadeS = 1, umbrellaS = 1;
	var coatCx = 100 + dx, coatTop = 152, coatSx = 1, coatSy = 1;
	var hatBrim = null;
	if (fit) {
		var eyeMidX = num(fit.eyeMidX, 95), eyeMidY = num(fit.eyeMidY, 103);
		var eyeTop = num(fit.eyeTop, 92), eyeSpan = num(fit.eyeSpan, 18);
		hatS = clampN(Math.min(eyeSpan / 18, eyeTop / 80), 0.45, 1.2);
		/* The brim ends just above the eyes - unless the painted head top
		   sits below the eye tops (protruding eyes, Froggoli), where an
		   eye-anchored brim floats in the air above the head; there it
		   ends just below the silhouette top instead, over the eye tops. */
		hatBrim = Math.max(eyeTop - 3, num(fit.figT, 0) + 4);
		shadeS = clampN(eyeSpan / 18, 0.5, 1.2);
		umbrellaS = clampN(hatS, 0.5, 1.1);
		/* The coat hangs under the face: centred between the eyes and the
		   mouth (Jawn's looped J torso sits under his mouth at x69.5, not
		   at the box centre), at the painted figure's width, its top at
		   the figure's shoulders rather than the vector rig's y152. */
		coatCx = (eyeMidX + num(fit.mouthCx, 93)) / 2 + dx;
		var figW = num(fit.figW, 200), figH = num(fit.figH, 240);
		var coatW = clampN(figW * 0.78, 56, 150);
		coatSx = coatW / 140;
		coatSy = (coatW * 82 / 140) / 82;
		coatTop = num(fit.figT, 0) + figH * 0.62;
	}
	/* A rig with its own face layout (Jawn's looped J has smaller, closer
	   eyes than the shared 86/104,103) places the hot-weather shades over its
	   own eyes with one affine transform; every other rig keeps them as drawn
	   unless a fit places them. */
	var shadeOpen = (shadeTx || shadeTy || shadeSx !== 1)
		? '<g transform="translate(' + shadeTx + ' ' + shadeTy + ') scale(' + shadeSx + ' 1)">' : '';
	var shadeClose = shadeOpen ? '</g>' : '';
	var wideSpan = !!(fit && fit.eyeL && fit.eyeR
		&& Math.abs(num(fit.eyeR.x, 104) - num(fit.eyeL.x, 86)) > 36);
	if (fit && !shadeOpen && !wideSpan) {
		shadeOpen = '<g transform="translate(' + (num(fit.eyeMidX, 95) - 100 * shadeS).toFixed(2)
			+ ' ' + ((num(fit.eyeMidY, 103) + 3) - 107 * shadeS).toFixed(2)
			+ ') scale(' + shadeS.toFixed(3) + ' ' + shadeS.toFixed(3) + ')">';
		shadeClose = '</g>';
	}
	/* Very wide-set eyes (span over twice the shared rig's, Froggoli at 68)
	   cannot take one uniform shade transform: the lenses would land
	   between the eyes. Those get a lens per eye, scaled to that eye's
	   own opening and centred on it, joined by a bridge. */
	var perEyeShades = null;
	if (fit && !shadeOpen && fit.eyeL && fit.eyeR
		&& Math.abs(num(fit.eyeR.x, 104) - num(fit.eyeL.x, 86)) > 36) {
		var lensFor = function (eye, path, pathCx) {
			var s = clampN(num(eye.rx, 8) / 8, 0.6, 2.5);
			return { s: s, markup: '<g transform="translate('
				+ (num(eye.x, 95) - pathCx * s).toFixed(2) + ' '
				+ (num(eye.y, 103) - 107 * s).toFixed(2) + ') scale(' + s.toFixed(3)
				+ ' ' + s.toFixed(3) + ')"><path d="' + path + '"/></g>' };
		};
		var lensL = lensFor(fit.eyeL, 'M 75 99 L 95 99 L 93 110 Q 85 115 79 110 Z', 85);
		var lensReye = lensFor(fit.eyeR, 'M 105 99 L 125 99 L 121 110 Q 115 115 107 110 Z', 115);
		var bridgeX1 = num(fit.eyeL.x, 86) + 10 * lensL.s;
		var bridgeX2 = num(fit.eyeR.x, 104) - 10 * lensReye.s;
		var bridgeY = (num(fit.eyeL.y, 103) + num(fit.eyeR.y, 103)) / 2 - 4;
		perEyeShades = '<g fill="' + ink + '" opacity="0.86">' + lensL.markup + lensReye.markup + '</g>'
			+ (bridgeX2 > bridgeX1
				? '<path d="M ' + bridgeX1.toFixed(2) + ' ' + bridgeY.toFixed(2)
					+ ' L ' + bridgeX2.toFixed(2) + ' ' + bridgeY.toFixed(2)
					+ '" stroke="' + ink + '" stroke-width="3" stroke-linecap="round"/>'
				: '');
	}
	var coat = function (markup) {
		if (fit) {
			return '<g transform="translate(' + (coatCx - 100 * coatSx).toFixed(2) + ' '
				+ (coatTop - 152 * coatSy).toFixed(2) + ') scale(' + coatSx.toFixed(3)
				+ ' ' + coatSy.toFixed(3) + ')">' + markup + '</g>';
		}
		return dx ? '<g transform="translate(' + dx + ' 0)">' + markup + '</g>' : markup;
	};
	var raincoat = '<path d="M 30 156 L 62 152 L 78 190 L 100 200 L 122 190 L 138 152 L 170 156 '
		+ 'C 180 188 176 220 158 234 L 42 234 C 24 220 20 188 30 156 Z" '
		+ 'fill="#f2c230" stroke="' + ink + '" stroke-width="2.4" stroke-linejoin="round"/>'
		+ '<path d="M 62 152 Q 66 164 70 176 M 138 152 Q 134 164 130 176" fill="none" '
		+ 'stroke="' + ink + '" stroke-width="1.8" stroke-linecap="round" opacity="0.7"/>'
		+ '<path d="M 36 204 Q 52 198 68 204 M 132 204 Q 148 198 164 204" fill="none" '
		+ 'stroke="#d9a91f" stroke-width="3" stroke-linecap="round"/>'
		+ '<circle cx="44" cy="194" r="2.6" fill="' + accent + '" stroke="' + ink + '" stroke-width="1.2"/>'
		+ '<circle cx="156" cy="194" r="2.6" fill="' + accent + '" stroke="' + ink + '" stroke-width="1.2"/>';
	var umbrella = '<path d="M 184 44 L 184 202 Q 184 216 172 216 Q 164 216 164 206" '
		+ 'fill="none" stroke="' + ink + '" stroke-width="3.4" stroke-linecap="round"/>'
		+ '<path d="M 150 48 Q 184 4 198 48 Q 190 42 182 48 Q 174 40 166 48 Q 158 40 150 48 Z" '
		+ 'fill="' + accent + '" stroke="' + ink + '" stroke-width="2.4" stroke-linejoin="round"/>'
		+ '<path d="M 184 8 L 184 48" fill="none" stroke="' + ink + '" stroke-width="2.2"/>'
		+ '<g stroke="' + accent + '" stroke-width="2" stroke-linecap="round" opacity="0.8">'
		+ '<path d="M 28 76 L 24 92 M 44 66 L 40 82 M 20 108 L 16 124"/>'
		+ '</g>';
	if (fit) {
		/* The canopy stands beside the head, its top inside the box even
		   when the face sits high (small figures): centre it right of the
		   eyes and no higher than the box top. */
		var uTop = Math.max(2, num(fit.eyeTop, 92) - 70);
		umbrella = wrapFit(umbrella,
			(num(fit.eyeMidX, 95) + 79) - 174 * umbrellaS, uTop - 4 * umbrellaS,
			umbrellaS, umbrellaS);
	}
	if (kind === 'rain') {
		return '<g data-weather-piece="rain">' + umbrella + coat(raincoat) + '</g>';
	}
	var hat = '<path d="M 58 72 C 56 40 76 24 100 24 C 124 24 144 40 142 72 Z" '
		+ 'fill="' + accent + '" stroke="' + ink + '" stroke-width="2.4" stroke-linejoin="round"/>'
		+ '<path d="M 56 68 Q 100 82 144 68 L 144 78 Q 100 92 56 78 Z" '
		+ 'fill="' + white + '" stroke="' + ink + '" stroke-width="2.2" stroke-linejoin="round"/>'
		+ '<circle cx="100" cy="18" r="6" fill="' + white + '" stroke="' + ink + '" stroke-width="2"/>';
	var parka = '<path d="M 30 156 L 62 152 L 78 190 L 100 200 L 122 190 L 138 152 L 170 156 '
		+ 'C 180 188 176 220 158 234 L 42 234 C 24 220 20 188 30 156 Z" '
		+ 'fill="' + accent + '" stroke="' + ink + '" stroke-width="2.6" stroke-linejoin="round"/>'
		+ '<path d="M 28 158 Q 42 148 62 152 L 68 168 Q 48 172 32 166 Z" '
		+ 'fill="' + white + '" stroke="' + ink + '" stroke-width="2.2" stroke-linejoin="round"/>'
		+ '<path d="M 172 158 Q 158 148 138 152 L 132 168 Q 152 172 168 166 Z" '
		+ 'fill="' + white + '" stroke="' + ink + '" stroke-width="2.2" stroke-linejoin="round"/>'
		+ '<path d="M 34 210 Q 100 200 166 210 L 166 220 Q 100 210 34 220 Z" '
		+ 'fill="' + ink + '" opacity="0.72"/>'
		+ '<path d="M 140 182 L 158 184 L 160 224 L 144 220 Z" '
		+ 'fill="#c94f3d" stroke="' + ink + '" stroke-width="2" stroke-linejoin="round"/>';
	var flakes = (kind === 'snow')
		? '<g stroke="' + white + '" stroke-width="2.2" stroke-linecap="round" opacity="0.95">'
			+ '<path d="M 22 64 L 22 82 M 14 73 L 30 73 M 16 67 L 28 79 M 28 67 L 16 79"/>'
			+ '<path d="M 176 70 L 176 88 M 168 79 L 184 79 M 170 73 L 182 85 M 182 73 L 170 85"/>'
			+ '<path d="M 48 104 L 48 116 M 42 110 L 54 110"/>'
			+ '</g>'
		: '';
	if (fit) {
		/* The beanie's brim ends just above the eyes, centred on them, at
		   hatS - never down over the face as the shared y68-92 brim did on
		   a high-eyed rig. */
		hat = wrapFit(hat, num(fit.eyeMidX, 95) - 100 * hatS,
			hatBrim - 92 * hatS, hatS, hatS);
	}
	if (kind === 'snow' || kind === 'cold') {
		return '<g data-weather-piece="' + kind + '">' + hat + coat(parka) + flakes + '</g>';
	}
	if (kind === 'hot') {
		var sunhat = '<path d="M 40 70 Q 70 56 100 56 Q 130 56 160 70 Q 170 78 158 84 Q 140 74 130 72 '
			+ 'Q 116 66 100 66 Q 84 66 70 72 Q 60 74 42 84 Q 30 78 40 70 Z" '
			+ 'fill="#e6c46a" stroke="' + ink + '" stroke-width="2.4" stroke-linejoin="round"/>'
			+ '<path d="M 78 66 C 78 40 86 26 100 22 C 114 26 122 40 122 66 Z" '
			+ 'fill="#e6c46a" stroke="' + ink + '" stroke-width="2.4" stroke-linejoin="round"/>'
			+ '<path d="M 78 58 Q 100 54 122 58 L 122 66 Q 100 62 78 66 Z" '
			+ 'fill="' + accent + '" stroke="' + ink + '" stroke-width="1.6"/>';
		if (fit) {
			sunhat = wrapFit(sunhat, num(fit.eyeMidX, 95) - 100 * hatS,
				(hatBrim - 1) - 84 * hatS, hatS, hatS);
		}
		return '<g data-weather-piece="hot">'
			+ sunhat
			+ (perEyeShades || (shadeOpen
				+ '<g fill="' + ink + '" opacity="0.86">'
				+ '<path d="M 75 99 L 95 99 L 93 110 Q 85 115 79 110 Z"/>'
				+ '<path d="M 105 99 L 125 99 L 121 110 Q 115 115 107 110 Z"/>'
				+ '<path d="M 95 101 L 105 101 L 105 105 L 95 105 Z"/>'
				+ '</g>'
				+ '<path d="M 72 100 L 68 98 M 128 100 L 132 98" stroke="' + ink + '" stroke-width="2" stroke-linecap="round"/>'
				+ shadeClose))
			+ '</g>';
	}
	return '';
}

function thejawnWeatherPaint(svg, kind) {
	var layer = thejawnFaceById(svg, 'thejawn-weather');
	if (!layer) { return; }
	if (!kind) {
		thejawnFaceShow(layer, false);
		if (svg.getAttribute('data-weather') !== null) { svg.removeAttribute('data-weather'); }
		return;
	}
	/* The palette is fixed for the life of this SVG (a character swap brings
	   a new one), so one build per kind is enough; the frame loop only flips
	   the visibility. */
	if (layer.getAttribute('data-weather') === kind && layer.getAttribute('data-weather-key')) {
		thejawnFaceShow(layer, true);
		thejawnFaceSet(svg, 'data-weather', kind);
		return;
	}
	var accent = thejawnWeatherColor(svg, '--accent', '#2a7fa0');
	var ink = thejawnWeatherColor(svg, '--thejawn-ink', '#141414');
	var white = thejawnWeatherColor(svg, '--thejawn-white', '#ffffff');
	var nudge = Number(layer.getAttribute('data-weather-coat-nudge')) || 0;
	var shadeTx = Number(layer.getAttribute('data-weather-shades-tx')) || 0;
	var shadeTy = Number(layer.getAttribute('data-weather-shades-ty')) || 0;
	var shadeSx = Number(layer.getAttribute('data-weather-shades-sx')) || 1;
	var fit = thejawnWeatherFit(svg);
	var fitKey = [fit.eyeMidX, fit.eyeMidY, fit.eyeTop, fit.eyeSpan, fit.mouthCx,
		fit.figL, fit.figT, fit.figW, fit.figH].map(function (v) {
			return Math.round(Number(v) * 100) / 100;
		}).join(',');
	var key = kind + '|' + accent + '|' + ink + '|' + white + '|' + nudge + '|' + shadeTx + '|' + shadeTy + '|' + shadeSx + '|' + fitKey;
	layer.innerHTML = thejawnWeatherMarkup(kind, accent, ink, white, nudge,
		{ tx: shadeTx, ty: shadeTy, sx: shadeSx, fit: fit });
	thejawnFaceSet(layer, 'data-weather', kind);
	thejawnFaceSet(layer, 'data-weather-key', key);
	thejawnFaceShow(layer, true);
	thejawnFaceSet(svg, 'data-weather', kind);
}

function thejawnWeatherRefresh() {
	if (typeof document === 'undefined' || !document.querySelectorAll) { return; }
	var kind = thejawnWeatherKind();
	var faces = document.querySelectorAll('svg.thejawn-face');
	for (var i = 0; i < faces.length; i++) {
		var face = faces[i];
		thejawnWeatherPaint(face, kind);
		var state = face.__thejawnFace;
		if (state && typeof state.wake === 'function') { state.wake(); }
	}
}

function thejawnWeatherLoad(force) {
	if (typeof window === 'undefined' || typeof fetch !== 'function') { return; }
	if (!thejawnWeatherSettingOn()) {
		thejawnWeatherState = { enabled: 0, kind: '', at: Date.now(), loading: 0 };
		thejawnWeatherRefresh();
		return;
	}
	if (thejawnWeatherState.loading) { return; }
	if (!force && thejawnWeatherState.enabled && Date.now() - thejawnWeatherState.at < 600000) { return; }
	thejawnWeatherState.loading = 1;
	fetch('/manager/weather/guide', { credentials: 'same-origin', headers: { Accept: 'application/json' } })
		.then(function (reply) { return reply && reply.ok ? reply.json() : null; })
		.then(function (data) {
			thejawnWeatherState = {
				enabled: data && data.enabled ? 1 : 0,
				kind: (data && THEJAWN_WEATHER_KINDS[data.kind]) ? data.kind : '',
				at: Date.now(),
				loading: 0
			};
			thejawnWeatherRefresh();
		})
		.catch(function () { thejawnWeatherState.loading = 0; });
}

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

/* The accessories a rig should wear today, on the same calendar day as the
   outfit. A data character carries its own list in data-accessories (the keys
   of its accessories object) and wears one a day, so the prop changes with
   the outfit. Jawn keeps the accessories an outfit claims (the suit's tie)
   and otherwise wears one from THEJAWN_DAILY_ACCESSORIES. An explicit
   opts.accessories still wins in the apply step. */
function thejawnFaceAccessoriesFor(svg, outfit) {
	var character = (svg && svg.getAttribute) ? (svg.getAttribute('data-character') || '') : '';
	var day = Math.abs(thejawnFaceDayIndex());
	if (!character || character === 'jawn') {
		var bound = THEJAWN_OUTFIT_ACCESSORIES[outfit];
		if (bound && bound.length) { return bound.slice(); }
		if (!THEJAWN_DAILY_ACCESSORIES.length) { return []; }
		return [THEJAWN_DAILY_ACCESSORIES[day % THEJAWN_DAILY_ACCESSORIES.length]];
	}
	var raw = (svg && svg.getAttribute) ? (svg.getAttribute('data-accessories') || '') : '';
	var parts = raw.split(',');
	var names = [];
	for (var i = 0; i < parts.length; i++) {
		var name = String(parts[i]).replace(/^\s+|\s+$/g, '');
		if (name) { names.push(name); }
	}
	if (!names.length) { return []; }
	return [names[day % names.length]];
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

/* The calm blink: the one bit of life a settled face keeps. It is a short,
   quiet flutter every 8-16 seconds - the old, longer blink read as uncanny, so
   it stays brief. Seeded by the mood and a 60 second block like the lively
   blink, so a fixed t always gives the same blink. */
var THEJAWN_FACE_CALM_BLINK_MIN = 8;
var THEJAWN_FACE_CALM_BLINK_SPAN = 8;
var THEJAWN_FACE_CALM_BLINK_LENGTH = 0.4;

/* The calm blink at t, plus how many seconds until the next one starts (0 while
   one is open), so the calm loop can wake exactly for its one movement. A blink
   sits at the end of its interval, so turning him to Calm does not blink at
   once, and one that would cross the minute boundary is skipped rather than
   snap when the next block reseeds. */
function thejawnFaceCalmBlinkInfo(t, mood) {
	var seconds = Number(t);
	if (!isFinite(seconds) || seconds < 0) {
		return { value: 0, wait: THEJAWN_FACE_CALM_BLINK_MIN };
	}
	var block = Math.floor(seconds / 60);
	var local = seconds - block * 60;
	var seed = (thejawnFaceHash(mood) ^ Math.imul(block + 1, 2654435761)) >>> 0;
	var start = 0;
	/* 16 intervals * 8 seconds always cover a minute, so the loop finds a slot. */
	for (var i = 0; i < 16; i++) {
		var interval = THEJAWN_FACE_CALM_BLINK_MIN + THEJAWN_FACE_CALM_BLINK_SPAN * thejawnFaceRand(seed + i);
		var end = start + interval;
		if (local < end) {
			if (end > 60) { return { value: 0, wait: 60 - local }; }
			var at = end - THEJAWN_FACE_CALM_BLINK_LENGTH;
			if (local >= at) {
				return { value: Math.sin(Math.PI * ((local - at) / THEJAWN_FACE_CALM_BLINK_LENGTH)), wait: 0 };
			}
			return { value: 0, wait: at - local };
		}
		start = end;
	}
	return { value: 0, wait: 60 - local };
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

/* The calm status: no breath, gaze drift or secondary motion, and one quiet act
   every couple of minutes. A short blink is the one idle life left, so he
   still reads as awake, and a pointer gaze and a hover reaction still reach
   him. Dance is left out on purpose - it would defeat the point of asking him
   to settle. */
var THEJAWN_FACE_CALM_ACT_SLOT = 120;
var THEJAWN_FACE_CALM_ACT_START = 60;
var THEJAWN_FACE_CALM_ACTS = ['look', 'stretch', 'yawn', 'wink', 'doze'];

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

/* The calm schedule: the same shape as the idle repertoire, but a two-minute
   slot and the quieter acts only. Nothing starts until a minute into the slot,
   so switching him to Calm does not immediately play something. */
function thejawnFaceCalmActAt(t, mood) {
	var seconds = Number(t);
	if (!isFinite(seconds) || seconds < 0) { return null; }
	var slot = Math.floor(seconds / THEJAWN_FACE_CALM_ACT_SLOT);
	var into = seconds - slot * THEJAWN_FACE_CALM_ACT_SLOT;
	if (into < THEJAWN_FACE_CALM_ACT_START) { return null; }
	var offset = thejawnFaceHash(thejawnFaceMoodName(mood)) % THEJAWN_FACE_CALM_ACTS.length;
	var name = THEJAWN_FACE_CALM_ACTS[(slot + offset) % THEJAWN_FACE_CALM_ACTS.length];
	var length = (name === 'doze') ? 6 : THEJAWN_FACE_ACT_LENGTH;
	var phase = (into - THEJAWN_FACE_CALM_ACT_START) / length;
	if (phase > 1) { return null; }
	return { name: name, phase: phase, dir: (slot % 2) ? 1 : -1 };
}

/* The three desktop statuses. Anything else is Active, so a missing or hand-made
   value can never leave him in a state nobody can name. */
function thejawnFaceMotionName(mode) {
	var name = String(mode || '').toLowerCase();
	return (name === 'calm' || name === 'idle') ? name : 'active';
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

/* The speaking mouth: a deterministic syllable flap. A fast 4.6 Hz carrier
   rides a slower 1.7 Hz phrase swell with a 6.9 Hz ripple, so the lens opens
   and closes several times a second without repeating on a short cycle. The
   same formula lives in desktop/jawnos_desktop/face_cairo.py (speak_mouth) so
   the canvas, the SVG fallback and the GTK widget flap in step. */
function thejawnFaceSpeakMouth(t) {
	var s = (typeof t === 'number' && isFinite(t)) ? t : 0;
	var fast = 0.5 + 0.5 * Math.sin(2 * Math.PI * 4.6 * s);
	var slow = 0.5 + 0.5 * Math.sin(2 * Math.PI * 1.7 * s + 0.9);
	var ripple = 0.5 + 0.5 * Math.sin(2 * Math.PI * 6.9 * s + 1.3);
	var flap = fast * 0.72 + ripple * 0.28;
	return thejawnFaceClamp(0.10 + 0.62 * flap * (0.65 + 0.35 * slow), 0, 0.85);
}

/* Pure: mood + seconds + opts -> every parameter the rig reads.
   opts.motion is the desktop status: active (the full life), calm (no breath,
   gaze drift or secondary motion, a short blink now and then, a pointer gaze,
   and one quiet act every couple of minutes) or idle (still).
   opts.reducedMotion keeps the mood but removes the bob, blink and gaze drift,
   so the same call at any t returns the same still face; it wins over motion.
   opts.attentive stops the idle acts
   (he is being used); opts.idleBase waits for the screen to be idle before any
   act; opts.idlePaused keeps them still while the window is not in front; and
   opts.act/actPhase force one for a caller (active only). */
function thejawnFaceState(mood, t, opts) {
	opts = opts || {};
	var seconds = (typeof t === 'number' && isFinite(t)) ? t : 0;
	var reduced = !!opts.reducedMotion;
	var motion = thejawnFaceMotionName(opts.motion);
	if (reduced) { motion = 'idle'; }
	var still = motion === 'idle';
	var calm = motion === 'calm';
	var lively = !still && !calm;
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

	var breath = lively ? Math.sin(2 * Math.PI * 0.25 * seconds) : 0;
	/* A settled face keeps one quiet blink; idle stays completely still. */
	var blink = lively ? thejawnFaceBlink(seconds, params.mood)
		: (calm ? thejawnFaceCalmBlinkInfo(seconds, params.mood).value : 0);
	var driftX = lively ? 0.10 * Math.sin(2 * Math.PI * 0.07 * seconds + (seed % 628) / 100) : 0;
	var driftY = lively ? 0.06 * Math.sin(2 * Math.PI * 0.05 * seconds + ((seed >>> 8) % 628) / 100) : 0;

	params.breath = breath;
	params.blink = blink;
	params.bob = params.posture + (lively ? breath * 1.2 : 0);
	/* A host's own gaze target (the pointer) replaces the preset's, but the idle
	   drift and any act's glance still ride on top of it. Calm follows the
	   pointer without the drift; idle keeps the preset's forward look, because
	   it is the completely still status. */
	var baseGaze = still ? params.gaze : (opts.gazeBase || opts.gaze || params.gaze);
	params.gaze = {
		x: thejawnFaceClamp(baseGaze.x + driftX, -1, 1),
		y: thejawnFaceClamp(baseGaze.y + driftY, -1, 1)
	};

	var act = null;
	if (calm) {
		/* Calm has one schedule and no reactions: a forced act from a host must
		   not turn a still screen back into a performance. */
		if (!opts.attentive && opts.act !== false && idleReady) {
			act = thejawnFaceCalmActAt(actClock, params.mood);
		}
	} else if (lively) {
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
	var mouthRest = (lively && !act && !opts.attentive && idleReady)
		? thejawnFaceMouthRest(actClock, params.mood) : 0;
	if (act && act.name === 'doze') { mouthRest = Math.max(mouthRest, arc); }
	params.mouthClose = thejawnFaceClamp(mouthRest, 0, 1);

	/* Speaking drives the mouth: the aperture flaps around the speaking shape,
	   the curve settles to a soft neutral, and the resting close is released.
	   opts.speaking may be true or a 0..1 amount; idle/reduced motion holds one
	   half-open pose instead of flapping (still uses a fixed clock). */
	var speakRaw = opts.speaking;
	var speaking = (typeof speakRaw === 'number')
		? thejawnFaceClamp(speakRaw, 0, 1)
		: (speakRaw ? 1 : 0);
	if (speaking > 0) {
		var spokeOpen = thejawnFaceSpeakMouth(still ? 0 : seconds);
		params.mouthAperture = params.mouthAperture * (1 - speaking) + spokeOpen * speaking;
		params.mouthCurve = params.mouthCurve * (1 - 0.30 * speaking) + 0.18 * 0.30 * speaking;
		params.mouthClose = params.mouthClose * (1 - speaking);
	}
	params.speaking = speaking;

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
	params.motion = motion;
	/* Secondary motion is held for both calm and idle: a hat, tail or lock of
	   hair must not keep swaying while the person asked him to be still. */
	params.reducedMotion = still || calm;
	/* Secondary motion: the clock and a scale for tails, hair, rays and the
	   tongue. Numeric, so a mood blend carries them, and deterministic for a
	   fixed t. A dance speeds and doubles them; a doze quiets them. */
	params.seconds = (still || calm) ? 0 : seconds;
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
function thejawnFaceMouthPath(cx, cy, aperture, curve, close, sx, sy) {
	var a = thejawnFaceClamp(aperture, 0, 1);
	var c = thejawnFaceClamp(curve, -1, 1);
	var shut = thejawnFaceClamp(close == null ? 0 : close, 0, 1);
	/* Raster characters can size the lens to their painted mouth: sx scales
	   its half-width, sy its half-height and bow, both about (cx, cy). The
	   vector rig passes neither and keeps the original 18..30 x 8..32 lens. */
	var scaleX = Number(sx), scaleY = Number(sy);
	if (!isFinite(scaleX) || scaleX <= 0) { scaleX = 1; }
	if (!isFinite(scaleY) || scaleY <= 0) { scaleY = 1; }
	var halfW = (18 + 12 * a) * scaleX;
	var halfH = (8 + 24 * a) * (1 - shut) * scaleY;
	var bend = c * (5 + 7 * a) * scaleY;
	var cornerY = cy - bend * 0.55;
	return 'M ' + (cx - halfW).toFixed(2) + ' ' + cornerY.toFixed(2)
		+ ' Q ' + cx.toFixed(2) + ' ' + (cy - halfH + bend).toFixed(2) + ' ' + (cx + halfW).toFixed(2) + ' ' + cornerY.toFixed(2)
		+ ' Q ' + cx.toFixed(2) + ' ' + (cy + halfH + bend).toFixed(2) + ' ' + (cx - halfW).toFixed(2) + ' ' + cornerY.toFixed(2)
		+ ' Z';
}

/* More than one full rig can share a page: the desktop companion, the Health
   Guide's stage portrait and its editor portrait are separate <svg> elements.
   Every rig declares the same id set (thejawn-body-path, the mouth mask, the
   eye clips, the gradients), and <use href="#..."> plus clip-path/mask/fill
   url(#...) resolve across the whole document, not inside their own <svg>. So
   the first rig's body path and eye clip would dress every other rig: a Jawn
   body wearing a neighbour's green silhouette, or - when the first rig sits
   in a hidden panel - a clip that cannot paint, leaving the eyelid as a square
   over the eyes. Give each mounted rig its own id suffix and point every
   reference at the suffixed id, so each rig is self-contained.

   The template markup keeps its readable ids; the suffix is added here at
   mount time (and again after a live swap installs fresh markup). */
var thejawnFaceScopeSeq = 0;

function thejawnFaceScope(svg) {
	if (!svg || !svg.querySelectorAll || !svg.setAttribute) { return; }
	var token = svg.__thejawnScope;
	if (!token) { token = 's' + (++thejawnFaceScopeSeq); svg.__thejawnScope = token; }
	var suffix = '-' + token;
	var strip = function (id) {
		if (!id || typeof id !== 'string') { return ''; }
		return (id.length > suffix.length && id.slice(-suffix.length) === suffix)
			? id.slice(0, -suffix.length) : id;
	};
	var nodes = svg.querySelectorAll('[id]');
	var map = {};
	var i, el, id, logical;
	for (i = 0; i < nodes.length; i++) {
		el = nodes[i];
		id = el.getAttribute ? (el.getAttribute('id') || '') : '';
		if (!id) { continue; }
		logical = strip(id);
		map[logical] = logical + suffix;
		thejawnFaceSet(el, 'id', map[logical]);
	}
	svg.__thejawnIds = map;
	var resolve = function (name) {
		var base = strip(name);
		return map[base] || name;
	};
	var rewrite = function (value) {
		if (!value || typeof value !== 'string' || value.indexOf('#') < 0) { return value; }
		var out = value.replace(/url\(\s*#([^)\s]+)\s*\)/g, function (m, name) {
			return 'url(#' + resolve(name) + ')';
		});
		return out.replace(/(^|[\s,])#([A-Za-z_][-A-Za-z0-9_.:]*)/g, function (m, lead, name) {
			return lead + '#' + resolve(name);
		});
	};
	var refAttrs = ['href', 'clip-path', 'mask', 'fill', 'stroke', 'filter',
		'marker-start', 'marker-mid', 'marker-end', 'style'];
	var all = svg.querySelectorAll('*');
	for (i = 0; i < all.length; i++) {
		el = all[i];
		if (!el.getAttribute || !el.setAttribute) { continue; }
		for (var a = 0; a < refAttrs.length; a++) {
			var attr = refAttrs[a];
			var val = el.getAttribute(attr);
			if (val === null) { continue; }
			var next = rewrite(val);
			if (next !== val) { el.setAttribute(attr, next); }
		}
		if (el.getAttributeNS) {
			var xlink = el.getAttributeNS('http://www.w3.org/1999/xlink', 'href');
			if (xlink) {
				var xnext = rewrite(xlink);
				if (xnext !== xlink) {
					el.setAttributeNS('http://www.w3.org/1999/xlink', 'xlink:href', xnext);
				}
			}
		}
	}
}

/* The id a rig element carries before scoping, so the staged feature swap can
   compare an old (suffixed) node with the new (plain) markup. */
function thejawnFaceLogicalId(svg, el) {
	if (!el || !el.getAttribute) { return ''; }
	var id = el.getAttribute('id') || '';
	var token = svg && svg.__thejawnScope ? svg.__thejawnScope : '';
	var suffix = token ? '-' + token : '';
	if (suffix && id.length > suffix.length && id.slice(-suffix.length) === suffix) {
		return id.slice(0, -suffix.length);
	}
	return id;
}

/* A scoped lookup: the suffixed id when this rig was scoped, else the plain
   id (a detached copy parsed from new markup is not scoped yet). */
function thejawnFaceById(svg, id) {
	if (!svg || !svg.querySelector) { return null; }
	var map = svg.__thejawnIds;
	if (map && map[id]) {
		var scoped = svg.querySelector('#' + map[id]);
		if (scoped) { return scoped; }
	}
	return svg.querySelector('#' + id);
}

/* Apply a parameter set to the rig. opts.outfit and opts.accessories override
   the set, so a caller can dress the same face without touching the mood. */
// An SVG attribute write is a style/layout invalidation even when the value is
// the one already there. The face loop runs at 20 fps and most of its parts do
// not move between frames, so write only a value that changed. This is the
// difference between a resting face laying itself out 20 times a second and
// only when a blink, gaze or breath actually moves.
function thejawnFaceSet(el, name, value) {
	if (!el) { return; }
	if (el.getAttribute(name) === value) { return; }
	el.setAttribute(name, value);
}

// A hidden/visible group is a style write too; skip the one it already has.
function thejawnFaceShow(el, show) {
	if (!el) { return; }
	var want = show ? '' : 'none';
	if (el.style.display !== want) { el.style.display = want; }
}

/* --- Canvas backend -----------------------------------------------------
   The rig markup stays the source of truth and the layout anchor: every host
   looks up `svg`, reads its data attributes and keeps its CSS sizing. When a
   2D canvas is available the rig is compiled once into Path2D draw data
   (persona_canvas.js) and painted on a sibling <canvas>; the SVG itself is
   hidden and never restyled per frame. Anything that cannot build a canvas
   model keeps the live SVG path untouched. */

function thejawnFaceCanvasMirror(svg) {
	var box = svg && svg.__thejawnCanvas;
	if (!box || !box.canvas) { return; }
	var st = svg.style || {};
	box.canvas.style.transform = st.transform || '';
	box.canvas.style.opacity = st.opacity || '';
	box.canvas.style.transformOrigin = st.transformOrigin || '';
}

function thejawnFaceCanvasFit(box) {
	var cw = box.width, ch = box.height;
	if (!cw || !ch) { return null; }
	var scale = Math.min(cw / 200, ch / 240);
	return { sx: scale, sy: scale, ox: (cw - 200 * scale) / 2, oy: (ch - 240 * scale) / 2 };
}

function thejawnFaceCanvasPaintFrame(svg, params, opts) {
	var box = svg && svg.__thejawnCanvas;
	if (!box || !box.model || !box.ctx || typeof thejawnCanvasPaint !== 'function') { return false; }
	if (params) { box.params = params; box.opts = opts || {}; }
	if (!box.params) { return false; }
	var canvas = box.canvas;
	/* Measure every paint: a host without ResizeObserver (jawn-web) lays the
	   rig out after mount, so the first real box can arrive on a later frame. */
	var rect = box.wrap && box.wrap.getBoundingClientRect ? box.wrap.getBoundingClientRect() : null;
	var measuredWidth = Math.round((rect && rect.width) || box.wrap.clientWidth || 0);
	var measuredHeight = Math.round((rect && rect.height) || box.wrap.clientHeight || 0);
	if (measuredWidth && measuredHeight
			&& (measuredWidth !== box.width || measuredHeight !== box.height)) {
		box.width = measuredWidth;
		box.height = measuredHeight;
	}
	if (!box.width || !box.height) { return true; }
	var fit = thejawnFaceCanvasFit(box);
	if (!fit) { return true; }
	var dpr = (typeof window !== 'undefined' && window.devicePixelRatio) || 1;
	var ratio = Math.min(Math.max(1, dpr), box.ratioCap || 2);
	var bw = Math.max(1, Math.round(box.width * ratio));
	var bh = Math.max(1, Math.round(box.height * ratio));
	if (canvas.width !== bw || canvas.height !== bh) {
		canvas.width = bw;
		canvas.height = bh;
	}
	var ctx = box.ctx;
	ctx.setTransform(1, 0, 0, 1, 0, 0);
	ctx.clearRect(0, 0, canvas.width, canvas.height);
	ctx.setTransform(fit.sx * ratio, 0, 0, fit.sy * ratio, fit.ox * ratio, fit.oy * ratio);
	thejawnCanvasPaint(ctx, box.model, box.params, box.opts);
	box.paints++;
	return true;
}

function thejawnFaceCanvasMeasure(svg) {
	var box = svg && svg.__thejawnCanvas;
	if (!box || !box.wrap) { return; }
	var rect = box.wrap.getBoundingClientRect ? box.wrap.getBoundingClientRect() : null;
	var w = Math.round((rect && rect.width) || box.wrap.clientWidth || 0);
	var h = Math.round((rect && rect.height) || box.wrap.clientHeight || 0);
	if (!w || !h || (w === box.width && h === box.height)) { return; }
	box.width = w;
	box.height = h;
	if (box.params) { thejawnFaceCanvasPaintFrame(svg, null, null); }
}

function thejawnFaceCanvasRebuild(svg) {
	var box = svg && svg.__thejawnCanvas;
	if (!box) { return; }
	try {
		box.model = typeof thejawnCanvasBuild === 'function' ? (thejawnCanvasBuild(svg) || null) : null;
	} catch (e) {
		box.model = null;
	}
	box.params = null;
	box.opts = null;
	/* Raster layers decode after the model is built; repaint when a bitmap
	   finishes (the frame loop would wait for its next tick otherwise). */
	if (box.model) {
		box.model.onImageReady = function () {
			if (box.params && !box.suspended) { thejawnFaceCanvasPaintFrame(svg, null, null); }
		};
	}
}

/* Swap transitions draw their theatre (a door, bubbles, sparks, puffs, the
   staged feature swap) inside the rig SVG, which the canvas backend hides.
   For the length of the transition show the SVG again - first painting its
   DOM to the canvas's current pose so the first frame does not jump - and hand
   the finished rig back to the canvas when the swap reports done. */
function thejawnFaceCanvasSuspend(svg) {
	var box = svg && svg.__thejawnCanvas;
	if (!box || !box.model || box.suspended) { return false; }
	box.suspended = true;
	if (box.canvas) { box.canvas.style.visibility = 'hidden'; }
	/* Inline 'visible' rather than clearing it: a page that hid the rig before
	   its first canvas frame (html.thejawn_canvas_ready) must show the SVG for
	   the transition, and an empty inline value would fall back to that rule. */
	if (svg.style) { svg.style.visibility = 'visible'; }
	if (box.params) { thejawnFaceApply(svg, box.params, box.opts); }
	return true;
}

function thejawnFaceCanvasResume(svg) {
	var box = svg && svg.__thejawnCanvas;
	if (!box || !box.suspended) { return; }
	box.suspended = false;
	var params = box.params;
	var opts = box.opts;
	thejawnFaceCanvasRebuild(svg);
	if (svg.style) { svg.style.visibility = 'hidden'; }
	if (box.canvas) { box.canvas.style.visibility = ''; }
	thejawnFaceCanvasMirror(svg);
	if (params) { thejawnFaceCanvasPaintFrame(svg, params, opts); }
}

function thejawnFaceCanvasAttach(svg) {
	if (!svg || typeof thejawnCanvasAvailable !== 'function' || !thejawnCanvasAvailable()) { return null; }
	if (!svg.parentNode || !svg.ownerDocument || typeof svg.ownerDocument.createElement !== 'function') { return null; }
	if (svg.__thejawnCanvas) { return svg.__thejawnCanvas; }
	var model = null;
	try { model = thejawnCanvasBuild(svg) || null; } catch (e) { model = null; }
	if (!model) { return null; }
	var doc = svg.ownerDocument;
	var wrap = doc.createElement('span');
	wrap.className = 'thejawn-face-canvas-host';
	wrap.style.position = 'relative';
	wrap.style.display = 'block';
	wrap.style.width = '100%';
	wrap.style.height = '100%';
	var canvas = doc.createElement('canvas');
	canvas.className = 'thejawn-face-canvas';
	canvas.setAttribute('aria-hidden', 'true');
	canvas.style.position = 'absolute';
	canvas.style.left = '0';
	canvas.style.top = '0';
	canvas.style.width = '100%';
	canvas.style.height = '100%';
	canvas.style.display = 'block';
	canvas.style.pointerEvents = 'none';
	var ctx = null;
	try { ctx = canvas.getContext ? canvas.getContext('2d') : null; } catch (e) { ctx = null; }
	if (!ctx) { return null; }
	var parent = svg.parentNode;
	parent.insertBefore(wrap, svg);
	wrap.appendChild(svg);
	wrap.appendChild(canvas);
	/* The companion wears its drop-shadow on the svg rule; the hidden svg
	   cannot show it, so the canvas inherits the same filter once. */
	if (doc.defaultView && doc.defaultView.getComputedStyle) {
		try {
			var cs = doc.defaultView.getComputedStyle(svg);
			if (cs && cs.filter && cs.filter !== 'none') { canvas.style.filter = cs.filter; }
		} catch (e) { /* computed style is optional */ }
	}
	if (svg.style) { svg.style.visibility = 'hidden'; }
	var box = {
		svg: svg, wrap: wrap, canvas: canvas, model: model, ctx: ctx,
		width: 0, height: 0, ratioCap: 2, paints: 0,
		params: null, opts: null, resizer: null, mutations: null, intersection: null
	};
	svg.__thejawnCanvas = box;
	model.onImageReady = function () {
		if (box.params && !box.suspended) { thejawnFaceCanvasPaintFrame(svg, null, null); }
	};
	if (typeof ResizeObserver === 'function') {
		try {
			box.resizer = new ResizeObserver(function () { thejawnFaceCanvasMeasure(svg); });
			box.resizer.observe(wrap);
		} catch (e) { box.resizer = null; }
	}
	if (typeof MutationObserver === 'function') {
		try {
			box.mutations = new MutationObserver(function () { thejawnFaceCanvasMirror(svg); });
			box.mutations.observe(svg, { attributes: true, attributeFilter: ['style'] });
		} catch (e) { box.mutations = null; }
	}
	if (typeof IntersectionObserver === 'function') {
		try {
			box.intersection = new IntersectionObserver(function (entries) {
				var e = entries && entries[0];
				svg.__thejawnFaceOffscreen = !!(e && !e.isIntersecting);
			});
			box.intersection.observe(wrap);
		} catch (e) { box.intersection = null; }
	}
	return box;
}

function thejawnFaceApply(svg, params, opts) {
	if (!svg || !params) { return null; }
	opts = opts || {};

	/* Canvas backend: the compiled rig is painted directly, with no per-frame
	   SVG attribute writes. Root attributes and custom properties still move,
	   because hosts and the styles around the face read them. */
	var canvasBox = svg.__thejawnCanvas || null;
	if (canvasBox && canvasBox.model && !canvasBox.suspended) {
		var canvasOutfit = opts.outfit || params.outfit || 'doctor';
		var canvasWeather = thejawnWeatherKind();
		if (!canvasBox.model.hasWeather) { canvasWeather = ''; }
		thejawnFaceSet(svg, 'data-outfit', canvasOutfit);
		thejawnWeatherPaint(svg, canvasWeather);
		thejawnFaceCanvasPaintFrame(svg, params, opts);
		if (svg.style && svg.style.setProperty) {
			var canvasSetVar = function (name, value) {
				if (svg.style.getPropertyValue(name) !== value) { svg.style.setProperty(name, value); }
			};
			canvasSetVar('--thejawn-valence', (Number(params.valence) || 0).toFixed(3));
			canvasSetVar('--thejawn-arousal', (Number(params.arousal) || 0).toFixed(3));
			canvasSetVar('--thejawn-openness', (Number(params.openness) || 0).toFixed(3));
			canvasSetVar('--thejawn-attention', (Number(params.attention) || 0).toFixed(3));
			canvasSetVar('--thejawn-temperature', (Number(params.colorTemperature) || 0).toFixed(3));
			canvasSetVar('--thejawn-blink', (Number(params.blink) || 0).toFixed(3));
		}
		if (params.mood) { thejawnFaceSet(svg, 'data-mood', params.mood); }
		return params;
	}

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
		thejawnFaceSet(rig, 'transform',
			'translate(0 ' + (bob + lookDown * 1.6).toFixed(2) + ') '
			+ 'translate(100 140) rotate(' + (tilt + sway).toFixed(2) + ') scale(' + scale.toFixed(4) + ') translate(-100 -140)');
	}

	var mouth = thejawnFaceById(svg, 'thejawn-mouth');
	var rim = thejawnFaceById(svg, 'thejawn-mouth-rim');
	var cx = mouth ? Number(mouth.getAttribute('data-cx')) : 96;
	var cy = mouth ? Number(mouth.getAttribute('data-cy')) : 172;
	if (!isFinite(cx)) { cx = 96; }
	if (!isFinite(cy)) { cy = 172; }
	var mouthSx = mouth ? Number(mouth.getAttribute('data-mouth-sx')) : 1;
	var mouthSy = mouth ? Number(mouth.getAttribute('data-mouth-sy')) : 1;
	if (!(mouthSx > 0)) { mouthSx = 1; }
	if (!(mouthSy > 0)) { mouthSy = 1; }
	var mouthPath = thejawnFaceMouthPath(cx, cy, params.mouthAperture, params.mouthCurve, params.mouthClose, mouthSx, mouthSy);
	thejawnFaceSet(mouth, 'd', mouthPath);
	thejawnFaceSet(rim, 'd', mouthPath);
	/* Data characters fill the counter (Jawn, the logo, keeps the hole):
	   the interior and the teeth clip follow the same lens. */
	var mouthFill = thejawnFaceById(svg, 'thejawn-mouth-fill');
	thejawnFaceSet(mouthFill, 'd', mouthPath);
	var mouthFillClip = thejawnFaceById(svg, 'thejawn-mouth-fill-clip');
	thejawnFaceSet(mouthFillClip, 'd', mouthPath);

	var gazeX = params.gaze ? params.gaze.x : 0;
	var gazeY = params.gaze ? params.gaze.y : 0;
	if (opts.gaze) {
		var gx = Number(opts.gaze.x), gy = Number(opts.gaze.y);
		if (isFinite(gx)) { gazeX = thejawnFaceClamp(gx, -1, 1); }
		if (isFinite(gy)) { gazeY = thejawnFaceClamp(gy, -1, 1); }
	}
	var pupilR = 4.5 * (Number(params.pupil) || 1);
	var narrow = thejawnFaceClamp(Number(params.eyeNarrow) || 0, 0, 1);
	var scleraRy = 11 * (1 - 0.42 * narrow);
	var wink = Number(params.wink) || 0;
	var furrow = thejawnFaceClamp(Number(params.browFurrow) || 0, 0, 1);
	var sides = ['left', 'right'];
	for (var i = 0; i < sides.length; i++) {
		var side = sides[i];
		thejawnFaceSet(thejawnFaceById(svg, 'thejawn-sclera-' + side), 'ry', scleraRy.toFixed(2));
		thejawnFaceSet(thejawnFaceById(svg, 'thejawn-sclera-outline-' + side), 'ry', scleraRy.toFixed(2));
		/* A raster eye carries its own gaze range on the pupil group
		   (data-gaze-range, in viewBox units); the vector rig's pupil
		   keeps the original +-5 units. */
		var pupil = thejawnFaceById(svg, 'thejawn-pupil-' + side);
		var gazeRangeX = 5, gazeRangeY = 5;
		if (pupil && pupil.getAttribute && pupil.getAttribute('data-gaze-range') !== null) {
			var gazeRaw = String(pupil.getAttribute('data-gaze-range') || '').replace(/^\s+|\s+$/g, '').split(/\s+/);
			var grx = Number(gazeRaw[0]), gry = Number(gazeRaw[1]);
			if (isFinite(grx) && isFinite(gry)) { gazeRangeX = grx; gazeRangeY = gry; }
		}
		thejawnFaceSet(pupil, 'transform',
			'translate(' + (gazeX * gazeRangeX).toFixed(2) + ' ' + (gazeY * gazeRangeY).toFixed(2) + ')');
		thejawnFaceSet(thejawnFaceById(svg, 'thejawn-pupil-dot-' + side), 'r', pupilR.toFixed(2));
		var lid = thejawnFaceById(svg, 'thejawn-lid-' + side);
		if (lid) {
			/* Raster lids carry data-lid-travel (how far the lid layer slides
			   to close); the vector lid keeps the shared 34-unit travel. */
			var lidTravel = 34, rasterLid = false;
			if (lid.getAttribute && lid.getAttribute('data-lid-travel') !== null) {
				var lidRaw = Number(lid.getAttribute('data-lid-travel'));
				if (isFinite(lidRaw) && lidRaw > 0) { lidTravel = lidRaw; rasterLid = true; }
			}
			var eyeLidY = rasterLid
				? (-lidTravel + ((Number(params.lidDroop) || 0) * 0.4 + (Number(params.blink) || 0)) * lidTravel)
				: (-34 + (Number(params.lidDroop) || 0) * 14 + (Number(params.blink) || 0) * 34);
			if (wink === 1 && side === 'left') { eyeLidY = 0; }
			else if (wink === 2 && side === 'right') { eyeLidY = 0; }
			if (gazeY > 0) { eyeLidY += gazeY * (rasterLid ? lidTravel * 0.5 : 18); }
			thejawnFaceSet(lid, 'transform', 'translate(0 ' + eyeLidY.toFixed(2) + ')');
		}
		var brow = thejawnFaceById(svg, 'thejawn-brow-' + side);
		if (brow) {
			var bx = side === 'left' ? 86 : 104;
			var angle = (side === 'left' ? 1 : -1)
				* ((Number(params.valence) || 0) * 5 + furrow * 14);
			var lift = -(Number(params.browRaise) || 0) * 5 + furrow * 3;
			thejawnFaceSet(brow, 'transform',
				'translate(0 ' + lift.toFixed(2) + ') rotate(' + angle.toFixed(2) + ' ' + bx + ' 88)');
			thejawnFaceSet(brow, 'opacity', (0.5 + 0.5 * (Number(params.browRaise) || 0)).toFixed(2));
		}
	}

	/* The arms open from their resting sling to a small hug as `arms` rises.
	   Each character supplies its own pivot and open angle, so a head-only
	   character raises arms from its shoulders rather than its neck. */
	var arms = thejawnFaceClamp(Number(params.arms) || 0, 0, 1);
	var armsGroup = thejawnFaceById(svg, 'thejawn-arms');
	if (armsGroup) {
		/* Painted arm layers are part of the standing character, so they stay
		   visible at rest; vector arms only appear as `arms` rises. Both raise
		   and sway with the same pivot/open/armWave transform below. */
		var rasterArms = armsGroup.getAttribute && armsGroup.getAttribute('data-arm-mode') === 'raster';
		thejawnFaceSet(armsGroup, 'opacity', rasterArms ? '1' : arms.toFixed(3));
		thejawnFaceSet(armsGroup, 'transform', 'translate(0 ' + (-5 * arms).toFixed(2) + ')');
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
			thejawnFaceSet(armEl, 'transform',
				'rotate(' + (armDir * armOpen * arms + armDir * armWave * 22).toFixed(2) + ' ' + armPx + ' ' + armPy + ')');
		}
	}

	var outfit = opts.outfit || params.outfit || 'doctor';
	var weather = thejawnWeatherKind();
	/* An older cached face may not carry the layer; keep its own outfit rather
	   than hiding everything behind a layer that is not there. */
	if (!thejawnFaceById(svg, 'thejawn-weather')) { weather = ''; }
	thejawnWeatherPaint(svg, weather);
	thejawnFaceSet(svg, 'data-outfit', outfit);
	/* A weather day replaces the calendar outfit in the same slot: the layer
	   already carries the coat, so the daily panels and hat are hidden rather
	   than layered under it. */
	var visibleOutfit = weather ? '' : outfit;
	var outfits = svg.querySelectorAll ? svg.querySelectorAll('g[data-outfit]') : [];
	for (var o = 0; o < outfits.length; o++) {
		thejawnFaceShow(outfits[o], outfits[o].getAttribute('data-outfit') === visibleOutfit);
	}

	var accessories = weather ? [] : (opts.accessories || params.accessories || []);
	if (!weather && !accessories.length) {
		accessories = thejawnFaceAccessoriesFor(svg, outfit);
	}
	var props = svg.querySelectorAll ? svg.querySelectorAll('[data-accessory]') : [];
	for (var a = 0; a < props.length; a++) {
		var name = props[a].getAttribute('data-accessory');
		thejawnFaceShow(props[a], accessories.indexOf(name) >= 0);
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
			thejawnFaceSet(part, 'data-motion-base', base);
		}
		var gesture = part.getAttribute('data-gesture') || '';
		if (params.reducedMotion) {
			if (base) { thejawnFaceSet(part, 'transform', base); }
			else if (part.getAttribute('transform') !== null) { part.removeAttribute('transform'); }
			if (gesture === 'tongue') { thejawnFaceSet(part, 'opacity', '0'); }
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
			thejawnFaceSet(part, 'opacity', envelope > 0.02 ? '1' : '0');
		} else if (gesture === 'twitch') {
			var tPeriod = Number(part.getAttribute('data-period'));
			if (!isFinite(tPeriod) || tPeriod <= 0) { tPeriod = 6; }
			var tLength = Number(part.getAttribute('data-length'));
			if (!isFinite(tLength) || tLength <= 0) { tLength = 0.35; }
			var twitch = thejawnFaceMotionPulse(motionSeconds, tPeriod, tLength, phase);
			transform = 'rotate(' + (angle + swing * 0.8 * twitch).toFixed(2) + ' ' + px + ' ' + py + ')';
		}
		thejawnFaceSet(part, 'transform', base ? base + ' ' + transform : transform);
	}

	var temp = Number(params.colorTemperature) || 0;
	thejawnFaceSet(thejawnFaceById(svg, 'thejawn-warm'), 'opacity', (temp > 0 ? temp * 0.16 : 0).toFixed(3));
	thejawnFaceSet(thejawnFaceById(svg, 'thejawn-cool'), 'opacity', (temp < 0 ? -temp * 0.16 : 0).toFixed(3));

	/* The same numbers as custom properties, for a host that wants to style
	   around the face without reading the parameter object. */
	if (svg.style && svg.style.setProperty) {
		var setVar = function (name, value) {
			if (svg.style.getPropertyValue(name) !== value) { svg.style.setProperty(name, value); }
		};
		setVar('--thejawn-valence', (Number(params.valence) || 0).toFixed(3));
		setVar('--thejawn-arousal', (Number(params.arousal) || 0).toFixed(3));
		setVar('--thejawn-openness', (Number(params.openness) || 0).toFixed(3));
		setVar('--thejawn-attention', (Number(params.attention) || 0).toFixed(3));
		setVar('--thejawn-temperature', temp.toFixed(3));
		setVar('--thejawn-blink', (Number(params.blink) || 0).toFixed(3));
	}

	if (params.mood) { thejawnFaceSet(svg, 'data-mood', params.mood); }
	return params;
}

/* The idle life is breathing, blinking and a slow gaze drift: 20 fps reads the
   same and costs a third of the paint. Idle frames wait on a timer, so the
   renderer wakes at 20 Hz instead of the display rate. A mood transition, an
   idle act, a hovered/attentive face, or a gaze still returning to centre puts
   the loop back on the display's own rate. */
var THEJAWN_FACE_IDLE_FPS = 20;
var THEJAWN_FACE_IDLE_FRAME_MS = 1000 / THEJAWN_FACE_IDLE_FPS;
var THEJAWN_FACE_GAZE_EPSILON = 0.02;

function thejawnFaceFrameDue(now, last, busy) {
	if (busy) { return true; }
	var n = Number(now), l = Number(last);
	if (!isFinite(n) || !isFinite(l)) { return true; }
	return (n - l) >= THEJAWN_FACE_IDLE_FRAME_MS;
}

function thejawnFaceBusy(state) {
	if (!state) { return true; }
	var opts = state.opts || {};
	var motion = state.motion || 'active';
	/* An attentive face runs at the display rate so the pointer's gaze glides;
	   calm follows the pointer at the idle frame rate through its rest
	   interval, and idle stays on the slow timer. */
	if (opts.attentive && motion === 'active') { return true; }
	if (state.speaking) { return true; }
	if (state.moodFrom && state.moodAt !== null) { return true; }
	if (state.lastAct) { return true; }
	var gaze = state.gaze;
	if (motion === 'active' && gaze && (Math.abs(gaze.x) > THEJAWN_FACE_GAZE_EPSILON
		|| Math.abs(gaze.y) > THEJAWN_FACE_GAZE_EPSILON)) { return true; }
	return false;
}

/* A calm resting face does not need 20 fps to do nothing; one poll a second is
   enough to catch the sparse act, and the act itself returns to the display
   rate through thejawnFaceBusy while it plays. It keeps two movements: the
   calm blink, and the pointer gaze. The poll wakes sooner when either is due,
   and follows the gaze at the idle frame rate while it eases. */
var THEJAWN_FACE_CALM_BLINK_FRAME_MS = 120;

function thejawnFaceRestInterval(state) {
	if (state && state.speaking) { return 60; }
	if (!state || state.motion !== 'calm') { return THEJAWN_FACE_IDLE_FRAME_MS; }
	var gaze = state.gaze;
	if (gaze && (Math.abs(Number(gaze.x) || 0) > THEJAWN_FACE_GAZE_EPSILON
		|| Math.abs(Number(gaze.y) || 0) > THEJAWN_FACE_GAZE_EPSILON)) {
		return THEJAWN_FACE_IDLE_FRAME_MS;
	}
	var info = thejawnFaceCalmBlinkInfo(state.lastSeconds || 0, state.mood);
	if (info.wait <= 0) { return THEJAWN_FACE_CALM_BLINK_FRAME_MS; }
	return Math.max(THEJAWN_FACE_IDLE_FRAME_MS, Math.min(1000, info.wait * 1000));
}

/* Start the idle loop. Honors prefers-reduced-motion: a still mood is applied
   once and no frame is requested. Returns the controller stored on the SVG. */
function thejawnFaceMount(svg, opts) {
	if (!svg) { return null; }
	/* Scope this rig's ids before the first lookup, so a page holding several
	   rigs never lends one rig's body path, mouth mask or eye clip to another. */
	thejawnFaceScope(svg);
	/* Canvas backend when available: attach once, rebuild after a swap. A rig
	   in a host without a parent/canvas (the node sandbox, a detached parse)
	   keeps the SVG path. */
	try {
		if (svg.__thejawnCanvas) { thejawnFaceCanvasRebuild(svg); }
		else { thejawnFaceCanvasAttach(svg); }
	} catch (e) { /* the live SVG keeps the face */ }
	/* A page whose head hid the rig while it waited for the canvas
	   (html.thejawn_canvas_ready) needs the live SVG shown again when the
	   canvas backend is unavailable or its build failed. Inline visibility
	   wins over that stylesheet rule; the canvas path leaves it hidden. */
	if (!svg.__thejawnCanvas && svg.style) { svg.style.visibility = 'visible'; }
	opts = opts || {};
	/* Every caller wants a dressed face, and a character with data-outfits
	   changes clothes by the day even when the caller forgets to ask. An
	   outfit picked here, or one a caller passes with `daily: true`, keeps
	   rotating at day rollover (see draw below); an outfit passed without
	   `daily` is a deliberate lock (the demo's doctor) and stays. */
	var outfitGiven = !!opts.outfit;
	if (!opts.outfit) { opts.outfit = thejawnFaceOutfitFor(svg); }
	var reduced;
	var motion = thejawnFaceMotionName(opts.motion);
	if (motion === 'idle') {
		/* Idle is the hard still: no loop at all, the same path as the OS's
		   reduced-motion preference. */
		reduced = true;
	} else if (typeof opts.reducedMotion === 'boolean') {
		reduced = opts.reducedMotion;
	} else {
		reduced = !!(typeof window !== 'undefined' && window.matchMedia
			&& window.matchMedia('(prefers-reduced-motion: reduce)').matches);
	}
	if (reduced) { motion = 'idle'; }
	var existing = svg.__thejawnFace;
	if (existing && existing.raf) { cancelAnimationFrame(existing.raf); }
	if (existing && existing.timer != null) { clearTimeout(existing.timer); }
	var speakingBefore = existing ? !!existing.speaking : false;
	var state = existing || (svg.__thejawnFace = {});
	state.raf = null;
	state.timer = null;
	/* Speaking survives a remount/swap unless the caller overrides it, so a
	   character swap mid-sentence keeps the mouth moving. */
	state.speaking = (opts.speaking !== undefined) ? !!opts.speaking : speakingBefore;
	state.speakTimer = null;
	if (state.speakUntil === undefined) { state.speakUntil = 0; }
	if (typeof opts.speakUntil === 'number') { state.speakUntil = opts.speakUntil; }
	if (state.speaking && state.speakUntil > 0) {
		var speakRemaining = state.speakUntil - Date.now();
		if (speakRemaining <= 0) {
			state.speaking = false;
			state.speakUntil = 0;
		} else {
			state.speakTimer = setTimeout(function () {
				state.speakTimer = null;
				state.speakUntil = 0;
				if (svg.__thejawnFace === state) { thejawnFaceSetSpeaking(svg, false); }
			}, speakRemaining);
		}
	}
	/* A host that changes the gaze or the mood outside a frame asks for one. */
	state.wake = null;
	state.mood = thejawnFaceMoodName(opts.mood || svg.getAttribute('data-mood'));
	state.moodFrom = null;
	state.moodAt = null;
	state.lastSeconds = 0;
	state.lastAct = '';
	state.gaze = null;
	state.opts = opts;
	state.dailyOutfit = !!opts.daily || !outfitGiven;
	state.outfitDay = thejawnFaceDayIndex();
	state.shuffleSlot = thejawnFaceShuffleSlot(Date.now(), opts.shuffleMinutes);
	state.shuffleBusy = false;
	state.reduced = reduced;
	state.motion = motion;
	state.start = (typeof opts.time === 'number') ? opts.time
		: ((typeof performance !== 'undefined' && performance.now) ? performance.now() / 1000 : Date.now() / 1000);
	/* A mood change eases over this long instead of snapping: a hover opens him up
	   (and raises his arms) over about half a second. Calm and idle snap, so a
	   mood change is never a little animation of its own. */
	state.transition = (reduced || motion === 'calm') ? 0
		: ((typeof opts.moodTransitionMs === 'number' && isFinite(opts.moodTransitionMs))
			? Math.max(0, opts.moodTransitionMs) : 420);

	/* One draw's options: the mount options, plus the gaze eased toward whatever
	   target the host last set, so aiming and returning to centre both glide. */
	function drawOptions() {
		var out = {};
		for (var key in state.opts) {
			if (Object.prototype.hasOwnProperty.call(state.opts, key)) { out[key] = state.opts[key]; }
		}
		out.reducedMotion = state.reduced;
		out.speaking = state.speaking ? 1 : 0;
		if (state.opts.gaze && state.motion !== 'idle') {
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
		/* Shuffle rollover: at the half-day boundary a shuffle face swaps
		   character live (the watcher fetches the new slot's rig and swaps
		   it in with a transition, no reload). */
		if (state.opts.shuffle) { thejawnFaceWatchShuffle(svg); }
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
		state.lastAct = params.act || '';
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
		} else if (typeof state.wake === 'function') {
			/* A hover reaction must read at once, not on the next calm poll. */
			state.wake();
		}
	};

	state.stop = function () {
		if (state.raf) { cancelAnimationFrame(state.raf); }
		if (state.timer != null) { clearTimeout(state.timer); }
		if (state.speakTimer != null) { clearTimeout(state.speakTimer); }
		state.raf = null;
		state.timer = null;
		state.speaking = false;
		state.speakUntil = 0;
		svg.setAttribute('data-animated', 'false');
	};

	svg.setAttribute('data-reduced-motion', reduced ? 'true' : 'false');
	svg.setAttribute('data-motion', state.motion);

	if (reduced) {
		draw(0);
		svg.setAttribute('data-animated', 'false');
		/* A still face has no frame loop, but a host event (the weather
		   switch or forecast refresh) still needs to repaint it - the canvas
		   backend paints a still frame too. */
		state.wake = function () {
			if (state !== svg.__thejawnFace || svg.isConnected === false) { return; }
			if (svg.__thejawnCanvas && svg.__thejawnCanvas.model) { draw(0); }
		};
		/* The speaking switch repaints a still face whether it is on the canvas
		   or the live SVG fallback (the wake path above only wakes the canvas). */
		state.redraw = function () {
			if (state !== svg.__thejawnFace || svg.isConnected === false) { return; }
			draw(0);
		};
		/* A still face still changes clothes at midnight. One slow timer a day
		   re-picks the outfit and the accessory; draw() only moves when the
		   calendar day really changed, so a long-lived reduced-motion surface
		   never stays in yesterday's coat. */
		if (state.dailyOutfit) {
			var dailyTick = function () {
				state.timer = null;
				if (state !== svg.__thejawnFace || svg.isConnected === false) { return; }
				draw(0);
				state.timer = setTimeout(dailyTick, 86400000);
			};
			var midnight = new Date();
			midnight = new Date(midnight.getFullYear(), midnight.getMonth(), midnight.getDate() + 1, 0, 0, 1);
			state.timer = setTimeout(dailyTick, Math.max(1000, midnight.getTime() - Date.now()));
		}
	} else {
		var lastDrawAt = -Infinity;
		var nowMs = function () {
			return (typeof performance !== 'undefined' && performance.now)
				? performance.now() : Date.now();
		};
		var isHidden = function () {
			return (typeof document !== 'undefined' && document.hidden)
				|| svg.__thejawnFaceOffscreen === true;
		};
		var frame, tick, schedule;
		schedule = function () {
			if (state !== svg.__thejawnFace || svg.isConnected === false) { return; }
			if (thejawnFaceBusy(state)) {
				state.raf = requestAnimationFrame(frame);
				return;
			}
			if (isHidden()) {
				state.timer = setTimeout(schedule, 1000);
				return;
			}
			var wait = thejawnFaceRestInterval(state) - (nowMs() - lastDrawAt);
			if (!isFinite(wait) || wait < 0) { wait = 0; }
			state.timer = setTimeout(tick, wait);
		};
		tick = function () {
			state.timer = null;
			if (state !== svg.__thejawnFace || svg.isConnected === false) { state.stop(); return; }
			if (thejawnFaceBusy(state)) {
				state.raf = requestAnimationFrame(frame);
				return;
			}
			if (isHidden()) { schedule(); return; }
			var now = nowMs();
			if (thejawnFaceFrameDue(now, lastDrawAt, false)) {
				draw(now / 1000 - state.start);
				lastDrawAt = now;
			}
			schedule();
		};
		frame = function (now) {
			state.raf = null;
			if (state !== svg.__thejawnFace || svg.isConnected === false) { state.stop(); return; }
			if (thejawnFaceBusy(state)) {
				draw(now / 1000 - state.start);
				lastDrawAt = now;
				state.raf = requestAnimationFrame(frame);
				return;
			}
			if (thejawnFaceFrameDue(now, lastDrawAt, false)) {
				draw(now / 1000 - state.start);
				lastDrawAt = now;
			}
			schedule();
		};
		/* A host's gaze change outside the loop wakes it at once: draw the new
		   target, then let the normal schedule decide the rate. A frame already
		   at the display rate just reads state.opts on its next pass. */
		state.wake = function () {
			if (state !== svg.__thejawnFace || svg.isConnected === false) { return; }
			if (state.timer == null && state.raf) { return; }
			if (state.timer != null) { clearTimeout(state.timer); state.timer = null; }
			if (state.raf) { cancelAnimationFrame(state.raf); state.raf = null; }
			var at = nowMs();
			draw(at / 1000 - state.start);
			lastDrawAt = at;
			schedule();
		};
		/* First frame in the same task that hid the SVG: the host never
		   presents an empty canvas (or waits a frame for the loop to start),
		   and the rest cadence counts from this paint. */
		draw(0);
		lastDrawAt = nowMs();
		state.raf = requestAnimationFrame(frame);
		svg.setAttribute('data-animated', 'true');
	}
	return state;
}

/* --- character transitions ---------------------------------------------
   Changing who the face is (Shuffle's slot turning, or a new pick in
   Health) swaps the rig live, with a little theatre and no reload: the
   new markup arrives from guide_character_render and is installed under
   the running face. Six effects rotate deterministically by slot (or by
   swap count for a manual pick), so every surface performs the same one
   in the same slot. Reduced motion swaps instantly. */
var THEJAWN_FACE_TRANSITIONS = ['poof', 'door', 'shrink', 'features', 'twirl', 'bubbles', 'transporter'];

function thejawnFaceShuffleSlot(now, minutes) {
	var t = (typeof now === 'number' && isFinite(now)) ? now : Date.now();
	var mins = Number(minutes);
	if (!isFinite(mins) || mins < 1) { mins = 720; }
	return Math.floor(t / (mins * 60000));
}

function thejawnFaceTransitionForSlot(slot) {
	var i = Math.floor(Number(slot) || 0) % THEJAWN_FACE_TRANSITIONS.length;
	if (i < 0) { i += THEJAWN_FACE_TRANSITIONS.length; }
	return THEJAWN_FACE_TRANSITIONS[i];
}

/* The chosen character-change transition lives on the face's host element as
   data-character-transition: Shuffle rotates the effects by slot, None swaps
   with no theatre, and any other name is that one effect every time. */
function thejawnFaceTransitionRead(node) {
	if (!node || !node.getAttribute) { return ''; }
	var host = null;
	try { host = node.closest ? node.closest('[data-character-transition]') : null; }
	catch (e) { host = null; }
	var value = host ? host.getAttribute('data-character-transition')
		: (node.getAttribute ? node.getAttribute('data-character-transition') : null);
	return String(value == null ? '' : value).toLowerCase();
}

function thejawnFaceTransitionForChoice(choice, slot) {
	var c = String(choice == null ? '' : choice).toLowerCase();
	if (!c || c === 'shuffle') { return thejawnFaceTransitionForSlot(slot); }
	if (c === 'none') { return 'none'; }
	return THEJAWN_FACE_TRANSITIONS.indexOf(c) >= 0 ? c : thejawnFaceTransitionForSlot(slot);
}

function thejawnFaceTween(ms, onFrame, onDone) {
	var usePerf = (typeof performance !== 'undefined' && performance.now);
	var start = usePerf ? performance.now() : Date.now();
	var stopped = false;
	function frame(now) {
		if (stopped) { return; }
		var t = usePerf ? (typeof now === 'number' ? now : performance.now()) : Date.now();
		var k = ms > 0 ? Math.min(1, Math.max(0, (t - start) / ms)) : 1;
		onFrame(k);
		if (k < 1) { requestAnimationFrame(frame); }
		else { stopped = true; if (onDone) { onDone(); } }
	}
	if (typeof requestAnimationFrame === 'function') { requestAnimationFrame(frame); }
	else { onFrame(1); if (onDone) { onDone(); } }
	return function () { stopped = true; };
}

function thejawnFaceEaseInOut(k) { return k < 0.5 ? 2 * k * k : 1 - Math.pow(-2 * k + 2, 2) / 2; }
function thejawnFaceEaseOutBack(k) {
	var c = 1.70158;
	var u = k - 1;
	return 1 + (c + 1) * u * u * u + c * u * u;
}

function thejawnFaceParseMarkup(markup) {
	if (typeof document === 'undefined' || !document.createElement) { return null; }
	var host = document.createElement('div');
	host.innerHTML = markup || '';
	return host.querySelector ? host.querySelector('svg') : null;
}

/* The palette lives in the root <svg style> as CSS custom properties. A swap
   replaces the inner markup but not the root, so without this a Jawn arriving
   from a data character kept that character's green --thejawn-yellow and was
   drawn green. Copy the known palette properties only: the whole style
   attribute also carries the transition's live transform and opacity. */
var THEJAWN_PALETTE_VARS = ['--thejawn-yellow', '--thejawn-body', '--thejawn-skin',
	'--thejawn-ink', '--thejawn-white', '--accent'];

function thejawnFaceCopyPalette(svg, from) {
	if (!svg || !svg.style) { return; }
	var style = from && from.getAttribute ? (from.getAttribute('style') || '') : '';
	var found = {};
	var re = /(--[A-Za-z0-9_-]+)\s*:\s*([^;]+)/g;
	var m;
	while ((m = re.exec(style))) { found[m[1]] = m[2].replace(/^\s+|\s+$/g, ''); }
	for (var i = 0; i < THEJAWN_PALETTE_VARS.length; i++) {
		var name = THEJAWN_PALETTE_VARS[i];
		if (found[name] != null) {
			if (svg.style.setProperty) { svg.style.setProperty(name, found[name]); }
		}
		else if (svg.style.removeProperty) {
			svg.style.removeProperty(name);
		}
	}
}

function thejawnFaceCopySvgAttrs(svg, from) {
	['data-character', 'data-outfit', 'data-default-outfit', 'data-outfits', 'data-accessories', 'data-mood'].forEach(function (key) {
		var v = from.getAttribute ? from.getAttribute(key) : null;
		if (v !== null) { svg.setAttribute(key, v); }
	});
	thejawnFaceCopyPalette(svg, from);
}

function thejawnFaceInstallMarkup(svg, newSvg) {
	thejawnFaceCopySvgAttrs(svg, newSvg);
	svg.innerHTML = newSvg.innerHTML;
	delete svg.__thejawnFaceMotion;
	/* The fresh markup carries the readable template ids again; re-suffix them
	   so the installed rig stays self-contained. */
	thejawnFaceScope(svg);
	if (svg.__thejawnCanvas) { thejawnFaceCanvasRebuild(svg); }
}

function thejawnFaceFxGroup(svg) {
	var g = document.createElementNS(svg.namespaceURI || 'http://www.w3.org/2000/svg', 'g');
	g.setAttribute('class', 'thejawn_face_fx');
	g.setAttribute('pointer-events', 'none');
	svg.appendChild(g);
	return g;
}

function thejawnFaceFxCircle(g, cx, cy, r, fill, opacity) {
	var c = document.createElementNS(g.namespaceURI, 'circle');
	c.setAttribute('cx', cx);
	c.setAttribute('cy', cy);
	c.setAttribute('r', r);
	c.setAttribute('fill', fill);
	c.setAttribute('opacity', opacity);
	g.appendChild(c);
	return c;
}

function thejawnFaceSwap(svg, markup, effect, done, onMid) {
	var canvasSwitched = false;
	var finish = function (ok) {
		if (canvasSwitched) {
			canvasSwitched = false;
			thejawnFaceCanvasResume(svg);
		}
		if (typeof done === 'function') { done(ok); }
	};
	if (!svg || !markup) { finish(false); return; }
	var newSvg = thejawnFaceParseMarkup(markup);
	if (!newSvg) { finish(false); return; }
	var reduced = !!(svg.__thejawnFace && svg.__thejawnFace.reduced)
		|| (typeof window !== 'undefined' && window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches);
	var mid = function () {
		if (typeof onMid === 'function') { onMid(); }
		thejawnFaceInstallMarkup(svg, newSvg);
	};
	var named = String(effect == null ? '' : effect).toLowerCase();
	if (reduced || named === 'none' || typeof requestAnimationFrame !== 'function') {
		mid(); finish(true); return;
	}
	effect = effect || 'poof';
	/* An animated swap runs on the SVG (the FX layer lives there); the canvas
	   comes back when finish() reports the swap done. */
	canvasSwitched = thejawnFaceCanvasSuspend(svg);
	if (effect === 'features') { thejawnFaceSwapFeatures(svg, newSvg, finish); return; }
	var saved = { transform: svg.style.transform || '', opacity: svg.style.opacity || '', origin: svg.style.transformOrigin || '' };
	svg.style.transformOrigin = '50% 55%';
	var overlay = thejawnFaceFxGroup(svg);
	var cleaned = false;
	var cleanup = function () {
		if (cleaned) { return; }
		cleaned = true;
		svg.style.transform = saved.transform;
		svg.style.opacity = saved.opacity;
		svg.style.transformOrigin = saved.origin;
		if (overlay && overlay.parentNode) { overlay.parentNode.removeChild(overlay); }
	};
	if (effect === 'door') {
		var door = document.createElementNS(svg.namespaceURI, 'g');
		door.setAttribute('transform', 'translate(-210 0)');
		var panel = document.createElementNS(svg.namespaceURI, 'rect');
		panel.setAttribute('x', 4); panel.setAttribute('y', 6);
		panel.setAttribute('width', 192); panel.setAttribute('height', 228);
		panel.setAttribute('rx', 12); panel.setAttribute('fill', '#8a5a34');
		panel.setAttribute('stroke', '#141414'); panel.setAttribute('stroke-width', '3');
		var inner = document.createElementNS(svg.namespaceURI, 'rect');
		inner.setAttribute('x', 24); inner.setAttribute('y', 28);
		inner.setAttribute('width', 152); inner.setAttribute('height', 184);
		inner.setAttribute('rx', 8); inner.setAttribute('fill', '#a06a3a');
		inner.setAttribute('stroke', '#5a3a1c'); inner.setAttribute('stroke-width', '2');
		door.appendChild(panel);
		door.appendChild(inner);
		door.appendChild(thejawnFaceFxCircle(door, 168, 122, 5, '#ffd21e', '1'));
		overlay.appendChild(door);
		thejawnFaceTween(420, function (k) {
			door.setAttribute('transform', 'translate(' + (-210 + 210 * thejawnFaceEaseInOut(k)).toFixed(1) + ' 0)');
		}, function () {
			mid();
			thejawnFaceTween(420, function (k) {
				door.setAttribute('transform', 'translate(' + (210 * thejawnFaceEaseInOut(k)).toFixed(1) + ' 0)');
			}, function () { cleanup(); finish(true); });
		});
	} else if (effect === 'shrink') {
		svg.style.transformOrigin = '50% 100%';
		thejawnFaceTween(320, function (k) {
			var e = thejawnFaceEaseInOut(k);
			svg.style.transform = 'scale(' + (1 - 0.3 * e).toFixed(3) + ' ' + (1 - 0.94 * e).toFixed(3) + ')';
		}, function () {
			mid();
			thejawnFaceTween(460, function (k) {
				var e = thejawnFaceEaseOutBack(k);
				svg.style.transform = 'scale(' + (0.7 + 0.3 * Math.min(1, e)).toFixed(3) + ' ' + (0.06 + 0.94 * e).toFixed(3) + ')';
			}, function () { cleanup(); finish(true); });
		});
	} else if (effect === 'twirl') {
		thejawnFaceTween(300, function (k) {
			svg.style.transform = 'perspective(700px) rotateY(' + (90 * thejawnFaceEaseInOut(k)).toFixed(1) + 'deg)';
			svg.style.opacity = String(1 - 0.4 * k);
		}, function () {
			mid();
			thejawnFaceTween(320, function (k) {
				svg.style.transform = 'perspective(700px) rotateY(' + (90 * (1 - thejawnFaceEaseInOut(k))).toFixed(1) + 'deg)';
				svg.style.opacity = String(0.6 + 0.4 * k);
			}, function () { cleanup(); finish(true); });
		});
	} else if (effect === 'bubbles') {
		var bubbles = [];
		for (var i = 0; i < 9; i++) {
			bubbles.push(thejawnFaceFxCircle(overlay, 30 + ((i * 53) % 140), 238, 3 + (i % 3) * 2, '#bfe8f7', '0'));
		}
		thejawnFaceTween(950, function (k) {
			for (var j = 0; j < bubbles.length; j++) {
				var p = (k * 1.3 + j * 0.13) % 1;
				bubbles[j].setAttribute('cy', (238 - 200 * p).toFixed(1));
				bubbles[j].setAttribute('opacity', (0.75 * Math.sin(Math.PI * p)).toFixed(2));
			}
		}, null);
		thejawnFaceTween(320, function (k) {
			svg.style.transform = 'translateY(' + (26 * k).toFixed(1) + 'px)';
			svg.style.opacity = String(1 - k);
		}, function () {
			mid();
			thejawnFaceTween(380, function (k) {
				svg.style.transform = 'translateY(' + (26 * (1 - k)).toFixed(1) + 'px)';
				svg.style.opacity = String(k);
			}, function () { cleanup(); finish(true); });
		});
	} else if (effect === 'transporter') {
		var sparks = [];
		var beam = document.createElementNS(svg.namespaceURI, 'rect');
		beam.setAttribute('x', 58); beam.setAttribute('y', 12);
		beam.setAttribute('width', 84); beam.setAttribute('height', 220);
		beam.setAttribute('fill', '#bfe8ff'); beam.setAttribute('opacity', '0');
		overlay.appendChild(beam);
		for (var i = 0; i < 26; i++) {
			var sp = thejawnFaceFxCircle(overlay, 62 + ((i * 37) % 76), 235, 1.5 + (i % 3), '#bfe8ff', '0');
			sp.setAttribute('stroke', '#7ec8e8');
			sp.setAttribute('stroke-width', '0.7');
			sparks.push({ el: sp, off: (i % 7) / 7 });
		}
		var sparkFrame = function (k, materialise) {
			for (var j = 0; j < sparks.length; j++) {
				var p = (k + sparks[j].off) % 1;
				var y = materialise ? (14 + 218 * p) : (232 - 218 * p);
				sparks[j].el.setAttribute('cy', y.toFixed(1));
				sparks[j].el.setAttribute('opacity', (0.95 * Math.sin(Math.PI * p)).toFixed(2));
			}
		};
		thejawnFaceTween(650, function (k) {
			sparkFrame(k, false);
			beam.setAttribute('opacity', (0.28 * Math.sin(Math.PI * k)).toFixed(2));
			svg.style.opacity = String(1 - 0.92 * k);
			svg.style.transform = 'scale(' + (1 - 0.06 * k).toFixed(3) + ')';
		}, function () {
			mid();
			thejawnFaceTween(750, function (k) {
				sparkFrame(k, true);
				beam.setAttribute('opacity', (0.28 * (1 - k)).toFixed(2));
				svg.style.opacity = String(0.08 + 0.92 * k);
				svg.style.transform = 'scale(' + (0.94 + 0.06 * k).toFixed(3) + ')';
			}, function () { cleanup(); finish(true); });
		});
	} else {
		var puffs = [];
		for (var i2 = 0; i2 < 10; i2++) {
			var ang = i2 * Math.PI / 5;
			puffs.push({ el: thejawnFaceFxCircle(overlay, 100, 125, 6, '#f7ead2', '0.9'), dx: Math.cos(ang), dy: Math.sin(ang) });
		}
		var puffFrame = function (range, fade) {
			return function (k) {
				for (var j = 0; j < puffs.length; j++) {
					var d = range[0] + (range[1] - range[0]) * k;
					puffs[j].el.setAttribute('cx', (100 + puffs[j].dx * d).toFixed(1));
					puffs[j].el.setAttribute('cy', (125 + puffs[j].dy * d * 0.75).toFixed(1));
					puffs[j].el.setAttribute('r', (6 + 13 * k).toFixed(1));
					puffs[j].el.setAttribute('opacity', (0.9 * (1 - fade * k)).toFixed(2));
				}
			};
		};
		thejawnFaceTween(340, function (k) {
			var e = thejawnFaceEaseInOut(k);
			var s = 1 - 0.85 * e;
			svg.style.transform = 'scale(' + s.toFixed(3) + ')';
			svg.style.opacity = String(1 - k);
			puffFrame([18, 70], 0.3)(k);
		}, function () {
			mid();
			thejawnFaceTween(420, function (k) {
				var s2 = 0.15 + 0.85 * thejawnFaceEaseOutBack(k);
				svg.style.transform = 'scale(' + s2.toFixed(3) + ')';
				svg.style.opacity = String(Math.min(1, k * 1.6));
				puffFrame([70, 110], 1)(k);
			}, function () { cleanup(); finish(true); });
		});
	}
}

function thejawnFaceFadeSwap(el, swap, next) {
	if (!el || !el.style) { swap(); if (next) { next(); } return; }
	el.style.transition = 'opacity 160ms ease';
	el.style.opacity = '0';
	setTimeout(function () {
		swap();
		el.style.opacity = '1';
		setTimeout(function () { el.style.transition = ''; if (next) { next(); } }, 175);
	}, 175);
}

/* The staged change: clothes first (the new outfit on the old face), then
   the shape (body path and decor layers), then the features (eyes, mouth
   dressing, accessories, arms). The rig geometry is shared, so each stage
   lands cleanly on the last - he is re-dressed, then reshaped, then his
   face arrives. */
function thejawnFaceSwapFeatures(svg, newSvg, done) {
	thejawnFaceCopySvgAttrs(svg, newSvg);
	var rig = thejawnFaceById(svg, 'thejawn-rig');
	var newRig = thejawnFaceById(newSvg, 'thejawn-rig');
	if (!rig || !newRig) { thejawnFaceInstallMarkup(svg, newSvg); done(true); return; }
	var steps = [
		function (next) {
			var oldG = thejawnFaceById(svg, 'thejawn-outfit');
			var newG = thejawnFaceById(newSvg, 'thejawn-outfit');
			if (!oldG || !newG || !oldG.parentNode) { next(); return; }
			thejawnFaceFadeSwap(oldG, function () {
				oldG.parentNode.replaceChild(newG.cloneNode(true), oldG);
			}, next);
		},
		function (next) {
			thejawnFaceFadeSwap(rig, function () {
				var oldPath = thejawnFaceById(svg, 'thejawn-body-path');
				var newPath = thejawnFaceById(newSvg, 'thejawn-body-path');
				if (oldPath && newPath) { oldPath.setAttribute('d', newPath.getAttribute('d') || ''); }
				['thejawn-body', 'thejawn-warm', 'thejawn-cool', 'thejawn-shade', 'thejawn-sheen'].forEach(function (id) {
					var o = thejawnFaceById(svg, id);
					var n = thejawnFaceById(newSvg, id);
					if (o && n) {
						['fill', 'stroke', 'stroke-width', 'opacity'].forEach(function (a) {
							var v = n.getAttribute(a);
							if (v !== null) { o.setAttribute(a, v); } else { o.removeAttribute(a); }
						});
					}
				});
				var oldDefs = svg.querySelector ? svg.querySelector('defs') : null;
				var newDefs = newSvg.querySelector ? newSvg.querySelector('defs') : null;
				if (oldDefs && newDefs) {
					var keepDefs = { 'thejawn-body-path': 1, 'thejawn-mouth': 1, 'thejawn-eye-clip-left': 1, 'thejawn-eye-clip-right': 1 };
					var drop = [];
					for (var i = 0; i < oldDefs.childNodes.length; i++) {
						var oc = oldDefs.childNodes[i];
						/* old defs carry this rig's id suffix; compare the base name. */
						if (oc.nodeType === 1 && oc.id && !keepDefs[thejawnFaceLogicalId(svg, oc)]) { drop.push(oc); }
					}
					drop.forEach(function (n) { if (n.parentNode) { n.parentNode.removeChild(n); } });
					for (var j = 0; j < newDefs.childNodes.length; j++) {
						var nc = newDefs.childNodes[j];
						if (nc.nodeType === 1 && !keepDefs[thejawnFaceLogicalId(newSvg, nc)]) { oldDefs.appendChild(nc.cloneNode(true)); }
					}
				}
				var keepRig = { 'thejawn-body': 1, 'thejawn-warm': 1, 'thejawn-cool': 1, 'thejawn-shade': 1, 'thejawn-sheen': 1, 'thejawn-mouth-rim': 1, 'thejawn-mouth-fill': 1, 'thejawn-mouth-teeth': 1, 'thejawn-eyes': 1, 'thejawn-outfit': 1, 'thejawn-accessories': 1, 'thejawn-arms': 1, 'thejawn-face-detail': 1 };
				var decor = [];
				for (var i2 = 0; i2 < rig.childNodes.length; i2++) {
					var ch = rig.childNodes[i2];
					if (ch.nodeType === 1 && !keepRig[thejawnFaceLogicalId(svg, ch)] && ch.tagName !== 'defs') { decor.push(ch); }
				}
				decor.forEach(function (n) { if (n.parentNode) { n.parentNode.removeChild(n); } });
				var rim = thejawnFaceById(svg, 'thejawn-mouth-rim');
				for (var j2 = 0; j2 < newRig.childNodes.length; j2++) {
					var nc2 = newRig.childNodes[j2];
					if (nc2.nodeType === 1 && !keepRig[thejawnFaceLogicalId(newSvg, nc2)] && nc2.tagName !== 'defs') {
						var clone = nc2.cloneNode(true);
						if (rim && rim.parentNode === rig) { rig.insertBefore(clone, rim); } else { rig.appendChild(clone); }
					}
				}
			}, next);
		},
		function (next) {
			var eyes = thejawnFaceById(svg, 'thejawn-eyes');
			thejawnFaceFadeSwap(eyes || rig, function () {
				['thejawn-eyes', 'thejawn-accessories', 'thejawn-arms'].forEach(function (id) {
					var o = thejawnFaceById(svg, id);
					var n = thejawnFaceById(newSvg, id);
					if (o && n && o.parentNode) { o.parentNode.replaceChild(n.cloneNode(true), o); }
					else if (!o && n) { thejawnFaceById(svg, 'thejawn-rig').appendChild(n.cloneNode(true)); }
					else if (o && !n && o.parentNode) { o.parentNode.removeChild(o); }
				});
				var oRim = thejawnFaceById(svg, 'thejawn-mouth-rim');
				var nRim = thejawnFaceById(newSvg, 'thejawn-mouth-rim');
				if (oRim && nRim) {
					['stroke', 'stroke-width'].forEach(function (a) {
						var v = nRim.getAttribute(a);
						if (v !== null) { oRim.setAttribute(a, v); }
					});
				}
				var oFill = thejawnFaceById(svg, 'thejawn-mouth-fill');
				var nFill = thejawnFaceById(newSvg, 'thejawn-mouth-fill');
				if (oFill && nFill) { oFill.setAttribute('fill', nFill.getAttribute('fill') || ''); }
				else if (oFill && !nFill && oFill.parentNode) { oFill.parentNode.removeChild(oFill); }
				else if (!oFill && nFill) {
					var bodyEl = thejawnFaceById(svg, 'thejawn-body');
					if (bodyEl && bodyEl.parentNode) { bodyEl.parentNode.insertBefore(nFill.cloneNode(true), bodyEl.nextSibling); }
				}
				var oTeeth = thejawnFaceById(svg, 'thejawn-mouth-teeth');
				var nTeeth = thejawnFaceById(newSvg, 'thejawn-mouth-teeth');
				if (oTeeth && nTeeth) { oTeeth.parentNode.replaceChild(nTeeth.cloneNode(true), oTeeth); }
				else if (oTeeth && !nTeeth && oTeeth.parentNode) { oTeeth.parentNode.removeChild(oTeeth); }
				else if (!oTeeth && nTeeth && oRim && oRim.parentNode) { oRim.parentNode.insertBefore(nTeeth.cloneNode(true), oRim.nextSibling); }
				var oFd = thejawnFaceById(svg, 'thejawn-face-detail');
				var nFd = thejawnFaceById(newSvg, 'thejawn-face-detail');
				if (oFd && nFd) { oFd.parentNode.replaceChild(nFd.cloneNode(true), oFd); }
				else if (oFd && !nFd && oFd.parentNode) { oFd.parentNode.removeChild(oFd); }
				else if (!oFd && nFd) {
					var og = thejawnFaceById(svg, 'thejawn-outfit');
					if (og && og.parentNode) { og.parentNode.insertBefore(nFd.cloneNode(true), og); }
				}
				var oClip = thejawnFaceById(svg, 'thejawn-mouth-fill-clip');
				var nClip = thejawnFaceById(newSvg, 'thejawn-mouth-fill-clip');
				if (oClip && nClip) { oClip.setAttribute('d', nClip.getAttribute('d') || ''); }
				else if (!oClip && nClip && nClip.parentNode) {
					var defs = svg.querySelector ? svg.querySelector('defs') : null;
					if (defs) { defs.appendChild(nClip.parentNode.cloneNode(true)); }
				}
			}, next);
		}
	];
	var idx = 0;
	(function step() {
		if (idx >= steps.length) { delete svg.__thejawnFaceMotion; done(true); return; }
		var fn = steps[idx++];
		fn(step);
	})();
}

/* Swap the rig in with a transition, then mount the new face fresh (the
   old loop stops first, so no stale motion cache survives the swap). */
function thejawnFaceSwapAndMount(svg, markup, effect, opts) {
	if (!svg || !markup) { return false; }
	var old = svg.__thejawnFace || null;
	var wasSpeaking = !!(old && old.speaking);
	var wasSpeakUntil = (old && old.speakUntil) || 0;
	thejawnFaceSwap(svg, markup, effect, function (ok) {
		if (!ok) { return; }
		var mood = (opts && opts.mood) || (old && old.mood) || svg.getAttribute('data-mood') || 'calm';
		if (old && old.stop) { old.stop(); }
		if (svg.__thejawnFace === old) { delete svg.__thejawnFace; }
		delete svg.__thejawnFaceMotion;
		var next = {};
		if (opts) {
			for (var k in opts) {
				if (Object.prototype.hasOwnProperty.call(opts, k)) { next[k] = opts[k]; }
			}
		}
		next.mood = mood;
		if (next.speaking === undefined) {
			next.speaking = wasSpeaking;
			next.speakUntil = wasSpeakUntil;
		}
		thejawnFaceMount(svg, next);
	}, opts && opts.onMid);
	return true;
}

/* Move the floating Guide with a character transition: play the outgoing
   half at the old spot, run move() while the face is mid-swap, then play the
   incoming half at the new one. None (or no effect) just moves; features is a
   character change stage, so a move uses the poof instead. */
function thejawnFaceRelocate(svg, effect, move, opts) {
	var fx = String(effect == null ? '' : effect).toLowerCase();
	if (!svg || !fx || fx === 'none') { if (typeof move === 'function') { move(); } return false; }
	if (fx === 'features') { fx = 'poof'; }
	var moved = false;
	var moveOnce = function () {
		if (moved) { return; }
		moved = true;
		if (typeof move === 'function') { move(); }
	};
	var merged = {};
	if (opts) {
		for (var k in opts) {
			if (Object.prototype.hasOwnProperty.call(opts, k)) { merged[k] = opts[k]; }
		}
	}
	merged.onMid = moveOnce;
	var markup = svg.outerHTML || '';
	if (!markup) { moveOnce(); return false; }
	var started = thejawnFaceSwapAndMount(svg, markup, fx, merged);
	if (!started) { moveOnce(); }
	return started;
}

/* Shuffle's half-day watcher. The slot's rig is fetched once per slot
   (every face on the page shares the cached promise) from the read-only
   render op, then swapped in with that slot's transition. Called from
   the draw loop and from host ticks, so reduced-motion faces (drawn
   once) are covered too. */
var thejawnFaceShuffleCache = { slot: -1, promise: null, data: null };

function thejawnFaceFetchShuffle(slot) {
	if (thejawnFaceShuffleCache.slot === slot && thejawnFaceShuffleCache.promise) {
		return thejawnFaceShuffleCache.promise;
	}
	thejawnFaceShuffleCache.slot = slot;
	thejawnFaceShuffleCache.data = null;
	thejawnFaceShuffleCache.promise = fetch('/manager/wellness?render_character=shuffle', { credentials: 'same-origin' })
		.then(function (r) { return r.json(); })
		.then(function (data) { thejawnFaceShuffleCache.data = data; return data; })
		.catch(function () { thejawnFaceShuffleCache.promise = null; return null; });
	return thejawnFaceShuffleCache.promise;
}

/* Tell the host surfaces who the new slot put on the glass. The face swap is
   only half a character change: the desktop bubble's "Ask ..." and the
   associate's greeting ride on the shell's hidden persona spans, which were
   written when the page loaded. The event carries the resolved speaking
   persona so thejawn_companion.js and Health can rewrite that text at once,
   without a reload. */
function thejawnFaceAnnounceCharacter(data) {
	if (!data || typeof document === 'undefined' || !document.dispatchEvent) { return false; }
	var agenda = [];
	if (Object.prototype.toString.call(data.agenda) === '[object Array]') {
		for (var i = 0; i < data.agenda.length; i++) {
			var line = String(data.agenda[i] == null ? '' : data.agenda[i]);
			if (line.replace(/^\s+|\s+$/g, '')) { agenda.push(line); }
		}
	}
	var detail = {
		id: String(data.id || ''),
		value: String(data.value || ''),
		name: String(data.name || ''),
		role: String(data.role || ''),
		selfDescription: String(data.self_description || ''),
		hasSemi: data.has_semi !== undefined ? !!data.has_semi : undefined,
		hasRealistic: data.has_realistic !== undefined ? !!data.has_realistic : undefined,
		agenda: agenda
	};
	try {
		document.dispatchEvent(new CustomEvent('jawnos:character-changed', { detail: detail }));
	}
	catch (e) {
		/* A browser without CustomEvent still gets the face; the words wait
		   for the next page render. */
	}
	return true;
}

function thejawnFaceWatchShuffle(svg) {
	if (!svg || typeof fetch !== 'function') { return false; }
	var state = svg.__thejawnFace;
	if (!state || !state.opts || !state.opts.shuffle) { return false; }
	var slot = thejawnFaceShuffleSlot(Date.now(), state.opts.shuffleMinutes);
	if (state.shuffleSlot === undefined) { state.shuffleSlot = slot; return false; }
	if (slot === state.shuffleSlot || state.shuffleBusy) { return false; }
	state.shuffleSlot = slot;
	state.shuffleBusy = true;
	thejawnFaceFetchShuffle(slot).then(function (data) {
		if (!data || !data.html) { state.shuffleBusy = false; return; }
		var choice = String((state.opts && state.opts.transition) || thejawnFaceTransitionRead(svg) || 'shuffle').toLowerCase();
		thejawnFaceSwapAndMount(svg, data.html, thejawnFaceTransitionForChoice(choice, slot), { mood: state.mood, daily: true, shuffle: true, shuffleMinutes: state.opts.shuffleMinutes,
			transition: choice, speaking: state.speaking, speakUntil: state.speakUntil || 0 });
		thejawnFaceAnnounceCharacter(data);
	});
	return true;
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

/* The gaze vector from a face's box to a pointer, in the rig's -1..1 range.
   Normalised against a local span, not half the window: a pointer just beside
   the face already turns the eyes. A host that tracks its own pointer (the
   desktop companion, Health's Guide faces) feeds the result to
   thejawnFaceAimGaze. */
function thejawnFacePointerGaze(rect, px, py, vw, vh) {
	rect = rect || {};
	var cx = (Number(rect.left) || 0) + (Number(rect.width) || 0) / 2;
	var cy = (Number(rect.top) || 0) + (Number(rect.height) || 0) / 2;
	var spanX = Math.max(140, Math.min((Number(vw) || 0) * 0.22, 380));
	var spanY = Math.max(90, Math.min((Number(vh) || 0) * 0.14, 240));
	var gx = isFinite(Number(px)) ? Number(px) : cx;
	var gy = isFinite(Number(py)) ? Number(py) : cy;
	return {
		x: thejawnFaceClamp((gx - cx) / spanX * 1.4, -1, 1),
		y: thejawnFaceClamp((gy - cy) / spanY * 1.4, -1, 1)
	};
}

/* Aim a mounted face's eyes at a pointer. Calm follows it too; Idle (and
   prefers-reduced-motion, which mounts as Idle) keeps the mood's own rest
   gaze, and a hidden face has no box to aim from. Returns true when the aim
   was stored. The first aim after a rest wakes the loop at once. */
function thejawnFaceAimGaze(svg, px, py, vw, vh) {
	if (!svg || !svg.__thejawnFace) { return false; }
	var state = svg.__thejawnFace;
	if (state.motion === 'idle') { return false; }
	var rect = svg.getBoundingClientRect ? svg.getBoundingClientRect() : null;
	if (!rect || !(Number(rect.width) > 0) || !(Number(rect.height) > 0)) { return false; }
	var had = !!(state.opts && state.opts.gaze
		&& (state.opts.gaze.x !== 0 || state.opts.gaze.y !== 0));
	state.opts = state.opts || {};
	state.opts.gaze = thejawnFacePointerGaze(rect, px, py, vw, vh);
	if (!had && typeof state.wake === 'function') { state.wake(); }
	return true;
}

/* A resting pointer: ease the eyes back to centre, the companion's habit. */
function thejawnFaceRelaxGaze(svg) {
	if (!svg || !svg.__thejawnFace) { return false; }
	var state = svg.__thejawnFace;
	if (!state.opts || !state.opts.gaze) { return false; }
	if (state.opts.gaze.x === 0 && state.opts.gaze.y === 0) { return false; }
	state.opts.gaze = { x: 0, y: 0 };
	if (state.motion !== 'idle' && typeof state.wake === 'function') { state.wake(); }
	return true;
}

/* Turn the speaking mouth on or off for one mounted face. opts.seconds
   schedules an automatic stop (the server's speech estimate); an explicit
   call with on=false clears it. Works for a still/reduced face too: the draw
   is synchronous so the fallback SVG and the canvas both update at once. */
function thejawnFaceSetSpeaking(svg, on, opts) {
	if (!svg || !svg.__thejawnFace) { return false; }
	var state = svg.__thejawnFace;
	opts = opts || {};
	var speakOn = (typeof on === 'number') ? (on > 0) : !!on;
	var seconds = Number(opts.seconds);
	if (state.speakTimer != null) { clearTimeout(state.speakTimer); state.speakTimer = null; }
	state.speaking = speakOn;
	if (svg.setAttribute) { svg.setAttribute('data-speaking', speakOn ? 'true' : 'false'); }
	if (speakOn && isFinite(seconds) && seconds > 0) {
		state.speakUntil = Date.now() + Math.max(120, seconds * 1000);
		state.speakTimer = setTimeout(function () {
			state.speakTimer = null;
			state.speakUntil = 0;
			if (svg.__thejawnFace === state) { thejawnFaceSetSpeaking(svg, false); }
		}, Math.max(120, seconds * 1000));
	} else if (!speakOn) {
		state.speakUntil = 0;
	}
	if (typeof state.redraw === 'function') { state.redraw(); }
	else if (typeof state.wake === 'function') { state.wake(); }
	return true;
}

/* The page-level speech signal. A TTS reply or the voice listener calls this
   with the estimated duration; the matching jawnos:speaking event turns every
   mounted rig's mouth on, and the timer turns them off when the estimate ends.
   A longer overlap keeps the latest stop instead of cutting a later sentence
   short; an explicit on=false stops them all at once. */
var thejawnFaceSpeakTimer = null;
var thejawnFaceSpeakUntil = 0;

function thejawnFaceAnnounceSpeaking(on, seconds, text) {
	if (typeof document === 'undefined' || !document.dispatchEvent) { return false; }
	var ms = Math.max(0, Math.round((Number(seconds) || 0) * 1000));
	if (on) {
		var until = Date.now() + ms;
		if (ms > 0 && until < thejawnFaceSpeakUntil) { return true; }
		if (thejawnFaceSpeakTimer) { clearTimeout(thejawnFaceSpeakTimer); thejawnFaceSpeakTimer = null; }
		thejawnFaceSpeakUntil = ms > 0 ? until : 0;
		try {
			document.dispatchEvent(new CustomEvent('jawnos:speaking', {
				detail: { on: true, seconds: ms / 1000, text: String(text || '') }
			}));
		} catch (e) { /* a browser without CustomEvent just keeps the still face */ }
		if (ms > 0) {
			thejawnFaceSpeakTimer = setTimeout(function () {
				thejawnFaceSpeakTimer = null;
				thejawnFaceSpeakUntil = 0;
				thejawnFaceAnnounceSpeaking(false, 0, '');
			}, ms);
		}
		return true;
	}
	if (thejawnFaceSpeakTimer) { clearTimeout(thejawnFaceSpeakTimer); thejawnFaceSpeakTimer = null; }
	thejawnFaceSpeakUntil = 0;
	try {
		document.dispatchEvent(new CustomEvent('jawnos:speaking', {
			detail: { on: false, seconds: 0, text: '' }
		}));
	} catch (e) { /* ignore */ }
	return true;
}

function thejawnFaceBroadcastSpeaking(detail) {
	if (typeof document === 'undefined' || !document.querySelectorAll) { return 0; }
	var d = detail || {};
	var on = (d.on !== undefined) ? !!d.on
		: ((typeof d.speaking === 'number') ? d.speaking > 0 : !!d.speaking);
	var seconds = Number(d.seconds);
	var svgs = document.querySelectorAll('svg.thejawn-face');
	var n = 0;
	for (var i = 0; i < svgs.length; i++) {
		if (thejawnFaceSetSpeaking(svgs[i], on, { seconds: seconds })) { n++; }
	}
	return n;
}

if (typeof document !== 'undefined' && document.addEventListener) {
	document.addEventListener('jawnos:speaking', function (e) {
		thejawnFaceBroadcastSpeaking((e && e.detail) || {});
	});
	document.addEventListener('jawnos:speech_stop', function () {
		thejawnFaceAnnounceSpeaking(false, 0, '');
	});
}

/* The weather switch is read from the manager shell's head (or set live by
   Health's checkbox). Ask once on load, then on a ten-minute tick so a change
   in the forecast reaches an open desktop; a still surface is painted even
   when no animation loop is running. */
if (typeof window !== 'undefined' && typeof document !== 'undefined') {
	if (document.readyState === 'loading') {
		document.addEventListener('DOMContentLoaded', function () { thejawnWeatherLoad(false); });
	}
	else {
		thejawnWeatherLoad(false);
	}
	if (typeof window.setInterval === 'function') {
		window.setInterval(function () { thejawnWeatherLoad(false); }, 600000);
	}
}

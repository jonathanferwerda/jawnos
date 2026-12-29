// A part loaded alone by a focused harness has no studio.js window helpers.
// Fall back to the document so one window still works; in the bundle studio.js
// defines the window-scoped versions before any part runs.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

// ---- video FX ---------------------------------------------------------------
// The Video panel's geometry, colour and enhancement rack. The controls are built here, into
// the empty #studio_video_fx container, so the panel markup stays structure-only.
// studioVideoEnginePlanExtras() is the hook the engine part merges into the plan:
// it reads the live controls and writes only the stages that have an enabled op.
//
// Wire shape (engine/crates/jawn-video-core/src/plan.rs):
//   inserts: [ chroma_key {hue,tolerance,softness,min_sat,spill,fill_r,g,b} |
//              lift_gamma_gain {lift,gamma,gain,temperature,tint} |
//              duotone {shadow_r,g,b,highlight_r,g,b,mix} |
//              lut {preset,amount} | color_balance | contrast | saturation |
//              sharpen | grain | vignette | bloom {threshold,radius,amount,tint} |
//              lens_distortion {amount} | chromatic_aberration {amount} |
//              gaussian_blur {radius} | kawase_blur {radius} |
//              motion_blur {angle,distance} | zoom_blur {amount,cx,cy} |
//              unsharp {amount,radius} | film_grain {amount,size} |
//              glitch {amount,block} | crt {curvature,scanlines,mask,jitter} |
//              pixelate {size} | halftone {size,mix} |
//              transform {x,y,zoom,rotate} |
//              shape_mask {shape,x,y,width,height,feather,invert} |
//              trails {count,decay,mix} | cartoon {levels,edge,threshold} |
//              brightness {level} | contrast {amount,pivot} |
//              grayscale {} | sepia {mix} | colourize {strength} ]
//   geometry: { ops: [ crop {x,y,width,height} | scale {width,height,mode} |
//                      rotate {turns} ] }
// Inserts run green screen first, then the grade (lift/gamma/gain, duotone,
// LUT), the enhancement preset's remaster, the optics and stylize pedals, then
// transform, shape mask and trails, and finally cartoon, brightness, contrast,
// and black-and-white, sepia and colourize. The wipe-edge inputs feed the
// switcher's client-side transition, so no timeline op is emitted here. An
// empty stage is omitted, and the default (nothing enabled) is the identity.

var STUDIO_VIDEO_FX_MAX_DIMENSION = 16384; // engine::geometry::MAX_DIMENSION
var STUDIO_VIDEO_FX_MAX_FEATHER = 1024;
var STUDIO_VIDEO_FX_MODES = ['fit', 'fill', 'stretch'];
var STUDIO_VIDEO_FX_DIRECTIONS = ['left', 'right', 'up', 'down'];
var STUDIO_VIDEO_FX_BROWSER_STATUS = 'The browser is showing a colour and geometry approximation; the video engine draws the full effect';

// The default chain is also the order the plan has always emitted: the key and
// grade first, the enhancement remaster just after the grade (the LUT emitter
// fires it), then the optics, stylize, spatial and time pedals, and finally the
// geometry ops. Dragging a card reorders the same list; the plan follows it.
var STUDIO_VIDEO_FX_ORDER = [
	'crop', 'scale', 'rotate',
	'greenscreen', 'lift_gamma_gain', 'duotone', 'lut', 'bloom',
	'lens_distortion', 'chromatic_aberration', 'gaussian_blur', 'kawase_blur',
	'motion_blur', 'zoom_blur', 'unsharp', 'film_grain', 'glitch', 'crt',
	'pixelate', 'halftone', 'transform', 'perspective', 'shape_mask', 'trails',
	'cartoon', 'brightness', 'contrast', 'blackwhite', 'sepia', 'colourize'
];

// Keep every known name exactly once. An order from another build, or one that
// is missing a pedal, still yields a complete chain: unknown names are dropped
// and the missing pedals join at the end, so nothing silently leaves the plan.
function studioVideoFxNormalizeOrder(order) {
	var out = [];
	var seen = {};
	var list = (order && order.length) ? order : [];
	for (var i = 0; i < list.length; i++) {
		var name = String(list[i] || '');
		if (STUDIO_VIDEO_FX_ORDER.indexOf(name) >= 0 && !seen[name]) {
			seen[name] = true;
			out.push(name);
		}
	}
	for (var j = 0; j < STUDIO_VIDEO_FX_ORDER.length; j++) {
		if (!seen[STUDIO_VIDEO_FX_ORDER[j]]) { out.push(STUDIO_VIDEO_FX_ORDER[j]); }
	}
	return out;
}

var studioVideoFxBuilt = false;
var studioVideoFxLastStatus = '';
// The track whose board the visible rack edits. Every track owns its own
// `mixer[ch].videoFx`, saved with the song, so selecting a track swaps the
// board and the program reads the source's track rather than one global rack.
var studioVideoFxChannel = null;
var studioVideoFxLoaded = false;
var studioVideoFxState = {
	values: studioVideoFxDefaultValues(),
	enabled: {
		crop: false, scale: false, rotate: false,
		greenscreen: false, cartoon: false, brightness: false, contrast: false,
		blackwhite: false, sepia: false, colourize: false,
		lift_gamma_gain: false, duotone: false, lut: false, bloom: false,
		lens_distortion: false, chromatic_aberration: false, gaussian_blur: false,
		kawase_blur: false, motion_blur: false, zoom_blur: false, unsharp: false,
		film_grain: false, glitch: false, crt: false, pixelate: false, halftone: false,
		transform: false, shape_mask: false, trails: false,
		perspective: false, speed: false
	},
	order: studioVideoFxNormalizeOrder()
};

function studioVideoFxText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function studioVideoFxDefaultValues() {
	return {
		crop: { x: 0, y: 0, width: 640, height: 360 },
		scale: { width: 1280, height: 720, mode: 'fit' },
		rotate: { turns: 0 },
		greenscreen: { key: 'green', tolerance: 30, spill: 0, fill: '#000000' },
		cartoon: { levels: 6, edge: 40, threshold: 60 },
		brightness: { level: 0 },
		contrast: { amount: 0 },
		blackwhite: {},
		sepia: { mix: 100 },
		colourize: { strength: 70 },
		lift_gamma_gain: { lift: 0, gamma: 0, gain: 0, temperature: 0, tint: 0 },
		duotone: { shadow: '#203060', highlight: '#f0b070', mix: 100 },
		lut: { preset: 1, amount: 100, file: '' },
		bloom: { threshold: 200, radius: 24, amount: 60, tint: 30 },
		lens_distortion: { amount: 20 },
		chromatic_aberration: { amount: 30 },
		gaussian_blur: { radius: 8 },
		kawase_blur: { radius: 16 },
		motion_blur: { angle: 0, distance: 16 },
		zoom_blur: { amount: 40, cx: 50, cy: 50 },
		unsharp: { amount: 50, radius: 2 },
		film_grain: { amount: 30, size: 2 },
		glitch: { amount: 40, block: 16 },
		crt: { curvature: 30, scanlines: 40, mask: 30, jitter: 10 },
		pixelate: { size: 8 },
		halftone: { size: 6, mix: 100 },
		transform: { x: 0, y: 0, zoom: 100, rotate: 0, anchor_x: 50, anchor_y: 50 },
		shape_mask: { shape: 1, x: 10, y: 10, width: 80, height: 80, feather: 20, invert: 0 },
		trails: { count: 4, decay: 60, mix: 50 },
		perspective: { tl_x: 0, tl_y: 0, tr_x: 0, tr_y: 0, bl_x: 0, bl_y: 0, br_x: 0, br_y: 0 },
		speed: { speed: 100, mode: 'nearest' },
		wipe: { direction: 'left', feather: 4 },
		enhance: { preset: 'off', sharpen: 0 }
	};
}

// A saved board is a partial record; fill it from the defaults and keep the
// numeric controls numeric, so a song written by an older build still builds a
// valid plan. `enabled` is a plain boolean map and `order` is normalised.
function studioVideoFxNormalize(state) {
	var defaults = studioVideoFxDefaultValues();
	var values = (state && state.values && typeof state.values === 'object') ? state.values : {};
	var enabled = (state && state.enabled && typeof state.enabled === 'object') ? state.enabled : {};
	var out = { values: {}, enabled: {}, order: studioVideoFxNormalizeOrder(state && state.order) };
	for (var name in defaults) {
		if (!Object.prototype.hasOwnProperty.call(defaults, name)) { continue; }
		var def = defaults[name];
		var src = (values[name] && typeof values[name] === 'object') ? values[name] : {};
		var row = {};
		for (var key in def) {
			if (!Object.prototype.hasOwnProperty.call(def, key)) { continue; }
			var fallback = def[key];
			var value = Object.prototype.hasOwnProperty.call(src, key) ? src[key] : fallback;
			if (typeof fallback === 'number') {
				var number = Number(value);
				value = isFinite(number) ? number : fallback;
			}
			else if (typeof fallback === 'string') {
				value = String(value);
			}
			row[key] = value;
		}
		out.values[name] = row;
		out.enabled[name] = !!enabled[name];
	}
	return out;
}

// The board a track owns. A track with no saved board is the identity rack.
function studioVideoFxStateFor(ch) {
	var key = String(ch == null ? '' : ch);
	if (!/^[0-9]+$/.test(key)) { return studioVideoFxNormalize(null); }
	var m = (typeof mixer !== 'undefined' && mixer) ? mixer[key] : null;
	return studioVideoFxNormalize(m && m.videoFx);
}

// Store the visible rack (or an explicit state) on a track. The song writer
// reads this map, so the caller saves the song afterwards; this function never
// recurses into studioSaver.
function studioVideoFxSave(ch, state) {
	var key = String(ch == null ? '' : ch);
	if (!/^[0-9]+$/.test(key)) { return false; }
	if (typeof mixer === 'undefined' || !mixer) { return false; }
	if (!mixer[key]) { mixer[key] = {}; }
	var next = state;
	if (!next) {
		next = (String(studioVideoFxChannel) === key) ? studioVideoFxReadState() : studioVideoFxStateFor(key);
	}
	mixer[key].videoFx = studioVideoFxNormalize(next);
	if (String(studioVideoFxChannel) === key) { studioVideoFxState = mixer[key].videoFx; }
	return true;
}

// Paint the visible rack from a track's board. The build runs once; this swaps
// the values, the switches and the card order without rebuilding the controls.
function studioVideoFxLoad(ch) {
	var key = String(ch == null ? '' : ch);
	if (!/^[0-9]+$/.test(key)) { return false; }
	studioVideoFxChannel = key;
	studioVideoFxLoaded = true;
	studioVideoFxState = studioVideoFxStateFor(key);
	if (!studioVideoFxBuilt || typeof $ !== 'function') { return true; }
	var state = studioVideoFxState;
	var chain = studioDom('#studio_video_fx_chain');
	$.each(state.order, function (_, name) {
		var card = chain.children('[data-fx-pedal="' + name + '"]');
		if (card.length) { chain.append(card); }
	});
	var spec = studioVideoFxSpec();
	$.each(spec, function (_, item) {
		var name = item.name;
		var enabled = !!state.enabled[name];
		var toggle = studioDom('#studio_video_fx_' + name + '_enabled');
		if (toggle.length) { toggle.prop('checked', enabled); }
		$.each(item.controls || [], function (_, control) {
			var input = studioDom('#studio_video_fx_' + name + '_' + control.key);
			if (input.length) { input.val(state.values[name][control.key]); }
		});
		// An always-on pedal (Enhance, Wipe edge) has no switch, so its fields
		// stay usable; a gated pedal's fields follow its checkbox.
		if (toggle.length) {
			var card = toggle.closest('.video_fx_pedal');
			card.find('.video_fx_pedal_fields input, .video_fx_pedal_fields select').prop('disabled', !enabled);
			var foot = card.find('.video_fx_pedal_stomp');
			if (foot.length) { foot.attr('aria-pressed', enabled ? 'true' : 'false'); }
		}
	});
	studioVideoFxBrowserApplyAll(studioVideoFxState);
	return true;
}

// The board follows the selected track: persist the one it leaves, then show
// the one it arrives on. Called from studioRackRender, so every selection path
// (panel, strip, media, remote) lands here without each handler knowing.
function studioVideoFxFollow() {
	var ch = String((typeof studioPaletteChannel === 'function')
		? studioPaletteChannel()
		: ((typeof studioSelectedChannel !== 'undefined') ? studioSelectedChannel : '1'));
	if (!/^[0-9]+$/.test(ch)) { return; }
	if (studioVideoFxChannel && String(studioVideoFxChannel) !== ch) { studioVideoFxSave(studioVideoFxChannel); }
	if (String(studioVideoFxChannel) !== ch || !studioVideoFxLoaded) { studioVideoFxLoad(ch); }
}

// The channel a source belongs to: a camera/take carries it; otherwise the
// selected track is the program's track.
function studioVideoFxSourceChannel(source) {
	if (source && (source.ch || source.channel)) { return String(source.ch || source.channel); }
	if (typeof studioSelectedTake !== 'undefined' && studioSelectedTake && studioSelectedTake.ch) {
		return String(studioSelectedTake.ch);
	}
	if (typeof studioSelectedChannel !== 'undefined' && /^[0-9]+$/.test(String(studioSelectedChannel))) {
		return String(studioSelectedChannel);
	}
	return '1';
}

// --- validation --------------------------------------------------------------

// An integer in [min, max]; anything unparseable falls back to the default. The
// engine validates again, but a bad control should never reach it.
function studioVideoFxNumber(value, fallback, min, max) {
	var number = parseInt(value, 10);
	if (!isFinite(number)) { number = fallback; }
	if (number < min) { number = min; }
	if (number > max) { number = max; }
	return number;
}

// Quarter turns wrap, matching the engine's rem_euclid(4): -1 is 3, 9 is 1.
function studioVideoFxTurns(value, fallback) {
	var number = parseInt(value, 10);
	if (!isFinite(number)) { number = fallback; }
	return ((number % 4) + 4) % 4;
}

function studioVideoFxChoice(value, allowed, fallback) {
	var text = String(value === undefined || value === null ? '' : value).toLowerCase();
	for (var i = 0; i < allowed.length; i++) {
		if (allowed[i] === text) { return text; }
	}
	return fallback;
}

// A CSS-style `#rrggbb` fill; anything else falls back to the default so the
// engine always receives three valid channels.
function studioVideoFxFill(value, fallback) {
	var text = String(value === undefined || value === null ? '' : value).toLowerCase();
	return /^#[0-9a-fA-F]{6}$/.test(text) ? text : fallback;
}

// A CSS-style `#rrggbb` fill into the engine's 0..255 channels.
function studioVideoFxHex(hex, fallback) {
	var m = String(hex || '').match(/^#([0-9a-fA-F]{2})([0-9a-fA-F]{2})([0-9a-fA-F]{2})$/);
	if (!m) { return fallback; }
	return [parseInt(m[1], 16), parseInt(m[2], 16), parseInt(m[3], 16)];
}

// --- reading the controls ----------------------------------------------------

function studioVideoFxElement(id) {
	if (typeof document === 'undefined' || !document.getElementById) { return null; }
	return document.getElementById(id);
}

function studioVideoFxReadEnabled(name) {
	var toggle = studioVideoFxElement('studio_video_fx_' + name + '_enabled');
	if (toggle) { return !!toggle.checked; }
	return !!(studioVideoFxState.enabled && studioVideoFxState.enabled[name]);
}

function studioVideoFxReadValue(name, control) {
	var input = studioVideoFxElement('studio_video_fx_' + name + '_' + control);
	if (input) { return input.value; }
	var row = (studioVideoFxState.values && studioVideoFxState.values[name]) || {};
	return row[control];
}

// The chain's on-screen order is the order the person dragged; the plan uses
// it. Without a built chain (a sandbox, or before the first build) the stored
// order stands, so the default rack keeps the documented plan order.
function studioVideoFxReadOrder() {
	var chain = studioVideoFxElement('studio_video_fx_chain');
	var names = [];
	if (chain && chain.children) {
		for (var i = 0; i < chain.children.length; i++) {
			var node = chain.children[i];
			if (!node) { continue; }
			var name = null;
			if (node.getAttribute) { name = node.getAttribute('data-fx-pedal'); }
			else if (node.attributes) { name = node.attributes['data-fx-pedal']; }
			if (name) { names.push(String(name)); }
		}
	}
	return studioVideoFxNormalizeOrder(names.length ? names : studioVideoFxState.order);
}

function studioVideoFxReadState() {
	var state = { values: {}, enabled: {} };
	state.enabled.crop = studioVideoFxReadEnabled('crop');
	state.enabled.scale = studioVideoFxReadEnabled('scale');
	state.enabled.rotate = studioVideoFxReadEnabled('rotate');
	state.enabled.greenscreen = studioVideoFxReadEnabled('greenscreen');
	state.enabled.cartoon = studioVideoFxReadEnabled('cartoon');
	state.enabled.brightness = studioVideoFxReadEnabled('brightness');
	state.enabled.contrast = studioVideoFxReadEnabled('contrast');
	state.enabled.blackwhite = studioVideoFxReadEnabled('blackwhite');
	state.enabled.sepia = studioVideoFxReadEnabled('sepia');
	state.enabled.colourize = studioVideoFxReadEnabled('colourize');
	state.enabled.lift_gamma_gain = studioVideoFxReadEnabled('lift_gamma_gain');
	state.enabled.duotone = studioVideoFxReadEnabled('duotone');
	state.enabled.lut = studioVideoFxReadEnabled('lut');
	state.enabled.bloom = studioVideoFxReadEnabled('bloom');
	state.enabled.lens_distortion = studioVideoFxReadEnabled('lens_distortion');
	state.enabled.chromatic_aberration = studioVideoFxReadEnabled('chromatic_aberration');
	state.enabled.gaussian_blur = studioVideoFxReadEnabled('gaussian_blur');
	state.enabled.kawase_blur = studioVideoFxReadEnabled('kawase_blur');
	state.enabled.motion_blur = studioVideoFxReadEnabled('motion_blur');
	state.enabled.zoom_blur = studioVideoFxReadEnabled('zoom_blur');
	state.enabled.unsharp = studioVideoFxReadEnabled('unsharp');
	state.enabled.film_grain = studioVideoFxReadEnabled('film_grain');
	state.enabled.glitch = studioVideoFxReadEnabled('glitch');
	state.enabled.crt = studioVideoFxReadEnabled('crt');
	state.enabled.pixelate = studioVideoFxReadEnabled('pixelate');
	state.enabled.halftone = studioVideoFxReadEnabled('halftone');
	state.enabled.transform = studioVideoFxReadEnabled('transform');
	state.enabled.shape_mask = studioVideoFxReadEnabled('shape_mask');
	state.enabled.trails = studioVideoFxReadEnabled('trails');
	state.enabled.perspective = studioVideoFxReadEnabled('perspective');
	state.enabled.speed = studioVideoFxReadEnabled('speed');

	state.values.crop = {
		x: studioVideoFxNumber(studioVideoFxReadValue('crop', 'x'), 0, 0, STUDIO_VIDEO_FX_MAX_DIMENSION),
		y: studioVideoFxNumber(studioVideoFxReadValue('crop', 'y'), 0, 0, STUDIO_VIDEO_FX_MAX_DIMENSION),
		width: studioVideoFxNumber(studioVideoFxReadValue('crop', 'width'), 640, 1, STUDIO_VIDEO_FX_MAX_DIMENSION),
		height: studioVideoFxNumber(studioVideoFxReadValue('crop', 'height'), 360, 1, STUDIO_VIDEO_FX_MAX_DIMENSION)
	};
	state.values.scale = {
		width: studioVideoFxNumber(studioVideoFxReadValue('scale', 'width'), 1280, 1, STUDIO_VIDEO_FX_MAX_DIMENSION),
		height: studioVideoFxNumber(studioVideoFxReadValue('scale', 'height'), 720, 1, STUDIO_VIDEO_FX_MAX_DIMENSION),
		mode: studioVideoFxChoice(studioVideoFxReadValue('scale', 'mode'), STUDIO_VIDEO_FX_MODES, 'fit')
	};
	state.values.rotate = {
		turns: studioVideoFxTurns(studioVideoFxReadValue('rotate', 'turns'), 0)
	};
	state.values.greenscreen = {
		key: studioVideoFxChoice(studioVideoFxReadValue('greenscreen', 'key'), ['green', 'blue'], 'green'),
		tolerance: studioVideoFxNumber(studioVideoFxReadValue('greenscreen', 'tolerance'), 30, 0, 100),
		spill: studioVideoFxNumber(studioVideoFxReadValue('greenscreen', 'spill'), 0, 0, 100),
		fill: studioVideoFxFill(studioVideoFxReadValue('greenscreen', 'fill'), '#000000')
	};
	state.values.lift_gamma_gain = {
		lift: studioVideoFxNumber(studioVideoFxReadValue('lift_gamma_gain', 'lift'), 0, -100, 100),
		gamma: studioVideoFxNumber(studioVideoFxReadValue('lift_gamma_gain', 'gamma'), 0, -100, 100),
		gain: studioVideoFxNumber(studioVideoFxReadValue('lift_gamma_gain', 'gain'), 0, -100, 100),
		temperature: studioVideoFxNumber(studioVideoFxReadValue('lift_gamma_gain', 'temperature'), 0, -100, 100),
		tint: studioVideoFxNumber(studioVideoFxReadValue('lift_gamma_gain', 'tint'), 0, -100, 100)
	};
	state.values.duotone = {
		shadow: studioVideoFxFill(studioVideoFxReadValue('duotone', 'shadow'), '#203060'),
		highlight: studioVideoFxFill(studioVideoFxReadValue('duotone', 'highlight'), '#f0b070'),
		mix: studioVideoFxNumber(studioVideoFxReadValue('duotone', 'mix'), 100, 0, 100)
	};
	state.values.lut = {
		preset: studioVideoFxNumber(studioVideoFxReadValue('lut', 'preset'), 1, 0, 4),
		amount: studioVideoFxNumber(studioVideoFxReadValue('lut', 'amount'), 100, 0, 100),
		file: String(studioVideoFxReadValue('lut', 'file') || '')
	};
	state.values.bloom = {
		threshold: studioVideoFxNumber(studioVideoFxReadValue('bloom', 'threshold'), 200, 0, 255),
		radius: studioVideoFxNumber(studioVideoFxReadValue('bloom', 'radius'), 24, 0, 64),
		amount: studioVideoFxNumber(studioVideoFxReadValue('bloom', 'amount'), 60, 0, 100),
		tint: studioVideoFxNumber(studioVideoFxReadValue('bloom', 'tint'), 30, 0, 100)
	};
	state.values.lens_distortion = {
		amount: studioVideoFxNumber(studioVideoFxReadValue('lens_distortion', 'amount'), 20, -100, 100)
	};
	state.values.chromatic_aberration = {
		amount: studioVideoFxNumber(studioVideoFxReadValue('chromatic_aberration', 'amount'), 30, 0, 100)
	};
	state.values.gaussian_blur = {
		radius: studioVideoFxNumber(studioVideoFxReadValue('gaussian_blur', 'radius'), 8, 0, 64)
	};
	state.values.kawase_blur = {
		radius: studioVideoFxNumber(studioVideoFxReadValue('kawase_blur', 'radius'), 16, 0, 64)
	};
	state.values.motion_blur = {
		angle: studioVideoFxNumber(studioVideoFxReadValue('motion_blur', 'angle'), 0, 0, 359),
		distance: studioVideoFxNumber(studioVideoFxReadValue('motion_blur', 'distance'), 16, 1, 64)
	};
	state.values.zoom_blur = {
		amount: studioVideoFxNumber(studioVideoFxReadValue('zoom_blur', 'amount'), 40, 0, 100),
		cx: studioVideoFxNumber(studioVideoFxReadValue('zoom_blur', 'cx'), 50, 0, 100),
		cy: studioVideoFxNumber(studioVideoFxReadValue('zoom_blur', 'cy'), 50, 0, 100)
	};
	state.values.unsharp = {
		amount: studioVideoFxNumber(studioVideoFxReadValue('unsharp', 'amount'), 50, 0, 100),
		radius: studioVideoFxNumber(studioVideoFxReadValue('unsharp', 'radius'), 2, 1, 16)
	};
	state.values.film_grain = {
		amount: studioVideoFxNumber(studioVideoFxReadValue('film_grain', 'amount'), 30, 0, 100),
		size: studioVideoFxNumber(studioVideoFxReadValue('film_grain', 'size'), 2, 1, 8)
	};
	state.values.glitch = {
		amount: studioVideoFxNumber(studioVideoFxReadValue('glitch', 'amount'), 40, 0, 100),
		block: studioVideoFxNumber(studioVideoFxReadValue('glitch', 'block'), 16, 1, 64)
	};
	state.values.crt = {
		curvature: studioVideoFxNumber(studioVideoFxReadValue('crt', 'curvature'), 30, 0, 100),
		scanlines: studioVideoFxNumber(studioVideoFxReadValue('crt', 'scanlines'), 40, 0, 100),
		mask: studioVideoFxNumber(studioVideoFxReadValue('crt', 'mask'), 30, 0, 100),
		jitter: studioVideoFxNumber(studioVideoFxReadValue('crt', 'jitter'), 10, 0, 100)
	};
	state.values.pixelate = {
		size: studioVideoFxNumber(studioVideoFxReadValue('pixelate', 'size'), 8, 1, 128)
	};
	state.values.halftone = {
		size: studioVideoFxNumber(studioVideoFxReadValue('halftone', 'size'), 6, 1, 64),
		mix: studioVideoFxNumber(studioVideoFxReadValue('halftone', 'mix'), 100, 0, 100)
	};
	state.values.transform = {
		x: studioVideoFxNumber(studioVideoFxReadValue('transform', 'x'), 0, -100, 100),
		y: studioVideoFxNumber(studioVideoFxReadValue('transform', 'y'), 0, -100, 100),
		zoom: studioVideoFxNumber(studioVideoFxReadValue('transform', 'zoom'), 100, 0, 400),
		rotate: studioVideoFxNumber(studioVideoFxReadValue('transform', 'rotate'), 0, -180, 180),
		anchor_x: studioVideoFxNumber(studioVideoFxReadValue('transform', 'anchor_x'), 50, 0, 100),
		anchor_y: studioVideoFxNumber(studioVideoFxReadValue('transform', 'anchor_y'), 50, 0, 100)
	};
	state.values.perspective = {
		tl_x: studioVideoFxNumber(studioVideoFxReadValue('perspective', 'tl_x'), 0, -100, 100),
		tl_y: studioVideoFxNumber(studioVideoFxReadValue('perspective', 'tl_y'), 0, -100, 100),
		tr_x: studioVideoFxNumber(studioVideoFxReadValue('perspective', 'tr_x'), 0, -100, 100),
		tr_y: studioVideoFxNumber(studioVideoFxReadValue('perspective', 'tr_y'), 0, -100, 100),
		bl_x: studioVideoFxNumber(studioVideoFxReadValue('perspective', 'bl_x'), 0, -100, 100),
		bl_y: studioVideoFxNumber(studioVideoFxReadValue('perspective', 'bl_y'), 0, -100, 100),
		br_x: studioVideoFxNumber(studioVideoFxReadValue('perspective', 'br_x'), 0, -100, 100),
		br_y: studioVideoFxNumber(studioVideoFxReadValue('perspective', 'br_y'), 0, -100, 100)
	};
	state.values.speed = {
		speed: studioVideoFxNumber(studioVideoFxReadValue('speed', 'speed'), 100, 10, 400),
		mode: studioVideoFxChoice(studioVideoFxReadValue('speed', 'mode'), ['nearest', 'blend'], 'nearest')
	};
	state.values.shape_mask = {
		shape: studioVideoFxNumber(studioVideoFxReadValue('shape_mask', 'shape'), 1, 0, 1),
		x: studioVideoFxNumber(studioVideoFxReadValue('shape_mask', 'x'), 10, 0, 100),
		y: studioVideoFxNumber(studioVideoFxReadValue('shape_mask', 'y'), 10, 0, 100),
		width: studioVideoFxNumber(studioVideoFxReadValue('shape_mask', 'width'), 80, 1, 100),
		height: studioVideoFxNumber(studioVideoFxReadValue('shape_mask', 'height'), 80, 1, 100),
		feather: studioVideoFxNumber(studioVideoFxReadValue('shape_mask', 'feather'), 20, 0, 100),
		invert: studioVideoFxNumber(studioVideoFxReadValue('shape_mask', 'invert'), 0, 0, 1)
	};
	state.values.trails = {
		count: studioVideoFxNumber(studioVideoFxReadValue('trails', 'count'), 4, 1, 16),
		decay: studioVideoFxNumber(studioVideoFxReadValue('trails', 'decay'), 60, 0, 100),
		mix: studioVideoFxNumber(studioVideoFxReadValue('trails', 'mix'), 50, 0, 100)
	};
	state.values.cartoon = {
		levels: studioVideoFxNumber(studioVideoFxReadValue('cartoon', 'levels'), 6, 2, 64),
		edge: studioVideoFxNumber(studioVideoFxReadValue('cartoon', 'edge'), 40, 0, 100),
		threshold: studioVideoFxNumber(studioVideoFxReadValue('cartoon', 'threshold'), 60, 0, 255)
	};
	state.values.brightness = {
		level: studioVideoFxNumber(studioVideoFxReadValue('brightness', 'level'), 0, -255, 255)
	};
	state.values.contrast = {
		amount: studioVideoFxNumber(studioVideoFxReadValue('contrast', 'amount'), 0, -100, 100)
	};
	state.values.blackwhite = {};
	state.values.sepia = {
		mix: studioVideoFxNumber(studioVideoFxReadValue('sepia', 'mix'), 100, 0, 100)
	};
	state.values.colourize = {
		strength: studioVideoFxNumber(studioVideoFxReadValue('colourize', 'strength'), 70, 0, 100)
	};
	state.values.wipe = {
		direction: studioVideoFxChoice(studioVideoFxReadValue('wipe', 'direction'), STUDIO_VIDEO_FX_DIRECTIONS, 'left'),
		feather: studioVideoFxNumber(studioVideoFxReadValue('wipe', 'feather'), 4, 0, STUDIO_VIDEO_FX_MAX_FEATHER)
	};
	state.values.enhance = {
		preset: studioVideoFxChoice(studioVideoFxReadValue('enhance', 'preset'), ['off', 'clean', 'hd', 'cinema'], 'off'),
		sharpen: studioVideoFxNumber(studioVideoFxReadValue('enhance', 'sharpen'), 0, 0, 100)
	};
	state.order = studioVideoFxReadOrder();
	return state;
}

// --- the plan ----------------------------------------------------------------

// The enhancement preset's remaster chain, in the engine's natural units and
// applied in order: color_balance shapes the shadows/mids/highlights, contrast
// and saturation deepen and enrich, sharpen adds detail, then grain and a
// vignette give a filmic finish. The Sharpness slider scales the unsharp
// amount; each preset has its own weight so Cinema stays softer than HD.
function studioVideoEnhanceInserts(enhance) {
	var p = (enhance && enhance.preset) || 'off';
	var slider = Math.max(0, Math.min(100, (enhance && enhance.sharpen) || 0));
	var factor = (p === 'cinema') ? 0.4 : (p === 'hd' ? 0.7 : 0.6);
	var sharpen = Math.round(slider * factor);
	var ins = [];
	function cb(low, mid, high) { if (low || mid || high) { ins.push({ name: 'color_balance', bypass: 0, controls: { low: low, mid: mid, high: high } }); } }
	function contrast(amount) { if (amount) { ins.push({ name: 'contrast', bypass: 0, controls: { amount: amount, pivot: 128 } }); } }
	function sat(amount) { if (amount) { ins.push({ name: 'saturation', bypass: 0, controls: { amount: amount } }); } }
	function sharp(amount) { if (amount) { ins.push({ name: 'sharpen', bypass: 0, controls: { amount: amount } }); } }
	function grain(amount) { if (amount) { ins.push({ name: 'grain', bypass: 0, controls: { amount: amount } }); } }
	function vig(amount, radius) { if (amount) { ins.push({ name: 'vignette', bypass: 0, controls: { amount: amount, radius: radius } }); } }
	if (p === 'clean') { cb(-4, 2, 6); contrast(6); sat(4); sharp(sharpen || 18); }
	else if (p === 'hd') { cb(-8, 3, 10); contrast(10); sat(8); sharp(sharpen || 32); grain(2); }
	else if (p === 'cinema') { cb(-12, 4, 14); contrast(14); sat(10); sharp(sharpen || 24); grain(5); vig(12, 60); }
	else if (p === 'custom') { cb(-4, 2, 6); contrast(5); sat(3); sharp(sharpen); }
	else if (sharpen) { sharp(sharpen); }
	return ins;
}

// Only the pedals with an enabled op; an empty stage is omitted entirely, so
// the default controls keep the plan's identity. The chain's order is the
// person's: the emitters are keyed by name and walked in state.order, so a
// dragged card moves its wire op. Green screen stays wherever it is dropped,
// and the enhancement remaster rides with the LUT (the grade boundary).
function studioVideoFxBuildPlan(state) {
	var source = state || studioVideoFxReadState();
	var values = source.values || {};
	var enabled = source.enabled || {};
	var order = studioVideoFxNormalizeOrder(source.order || (studioVideoFxState && studioVideoFxState.order));

	var inserts = [];
	var geometry = [];

	function emitEnhance() {
		var enh = studioVideoEnhanceInserts(values.enhance);
		for (var e = 0; e < enh.length; e++) { inserts.push(enh[e]); }
	}

	var emitters = {
		greenscreen: function () {
			if (!enabled.greenscreen) { return; }
			var fill = studioVideoFxHex(values.greenscreen.fill, [0, 0, 0]);
			inserts.push({ name: 'chroma_key', bypass: 0, controls: {
				hue: (values.greenscreen.key === 'blue') ? 240 : 120,
				tolerance: values.greenscreen.tolerance,
				softness: 10, min_sat: 20,
				spill: values.greenscreen.spill || 0,
				fill_r: fill[0], fill_g: fill[1], fill_b: fill[2]
			} });
		},
		lift_gamma_gain: function () {
			if (!enabled.lift_gamma_gain) { return; }
			inserts.push({ name: 'lift_gamma_gain', bypass: 0, controls: {
				lift: values.lift_gamma_gain.lift, gamma: values.lift_gamma_gain.gamma,
				gain: values.lift_gamma_gain.gain,
				temperature: values.lift_gamma_gain.temperature,
				tint: values.lift_gamma_gain.tint
			} });
		},
		duotone: function () {
			if (!enabled.duotone) { return; }
			var shadow = studioVideoFxHex(values.duotone.shadow, [32, 48, 96]);
			var highlight = studioVideoFxHex(values.duotone.highlight, [240, 176, 112]);
			inserts.push({ name: 'duotone', bypass: 0, controls: {
				shadow_r: shadow[0], shadow_g: shadow[1], shadow_b: shadow[2],
				highlight_r: highlight[0], highlight_g: highlight[1], highlight_b: highlight[2],
				mix: values.duotone.mix
			} });
		},
		lut: function () {
			if (enabled.lut) {
				var lut = { name: 'lut', bypass: 0, controls: { preset: values.lut.preset, amount: values.lut.amount } };
				// A `.cube`/`.3dl` path is optional: when the person names a file the
				// engine reads it once and prefers it to the preset; a missing file
				// falls back to the preset instead of failing the plan.
				if (values.lut.file) { lut.file = values.lut.file; }
				inserts.push(lut);
			}
			// The preset remaster sits with the grade, right after the LUT, as it
			// always has; a reordered LUT carries it along rather than splitting the
			// grade chain.
			emitEnhance();
		},
		bloom: function () { if (enabled.bloom) { inserts.push({ name: 'bloom', bypass: 0, controls: { threshold: values.bloom.threshold, radius: values.bloom.radius, amount: values.bloom.amount, tint: values.bloom.tint } }); } },
		lens_distortion: function () { if (enabled.lens_distortion) { inserts.push({ name: 'lens_distortion', bypass: 0, controls: { amount: values.lens_distortion.amount } }); } },
		chromatic_aberration: function () { if (enabled.chromatic_aberration) { inserts.push({ name: 'chromatic_aberration', bypass: 0, controls: { amount: values.chromatic_aberration.amount } }); } },
		gaussian_blur: function () { if (enabled.gaussian_blur) { inserts.push({ name: 'gaussian_blur', bypass: 0, controls: { radius: values.gaussian_blur.radius } }); } },
		kawase_blur: function () { if (enabled.kawase_blur) { inserts.push({ name: 'kawase_blur', bypass: 0, controls: { radius: values.kawase_blur.radius } }); } },
		motion_blur: function () { if (enabled.motion_blur) { inserts.push({ name: 'motion_blur', bypass: 0, controls: { angle: values.motion_blur.angle, distance: values.motion_blur.distance } }); } },
		zoom_blur: function () { if (enabled.zoom_blur) { inserts.push({ name: 'zoom_blur', bypass: 0, controls: { amount: values.zoom_blur.amount, cx: values.zoom_blur.cx, cy: values.zoom_blur.cy } }); } },
		unsharp: function () { if (enabled.unsharp) { inserts.push({ name: 'unsharp', bypass: 0, controls: { amount: values.unsharp.amount, radius: values.unsharp.radius } }); } },
		film_grain: function () { if (enabled.film_grain) { inserts.push({ name: 'film_grain', bypass: 0, controls: { amount: values.film_grain.amount, size: values.film_grain.size } }); } },
		glitch: function () { if (enabled.glitch) { inserts.push({ name: 'glitch', bypass: 0, controls: { amount: values.glitch.amount, block: values.glitch.block } }); } },
		crt: function () { if (enabled.crt) { inserts.push({ name: 'crt', bypass: 0, controls: { curvature: values.crt.curvature, scanlines: values.crt.scanlines, mask: values.crt.mask, jitter: values.crt.jitter } }); } },
		pixelate: function () { if (enabled.pixelate) { inserts.push({ name: 'pixelate', bypass: 0, controls: { size: values.pixelate.size } }); } },
		halftone: function () { if (enabled.halftone) { inserts.push({ name: 'halftone', bypass: 0, controls: { size: values.halftone.size, mix: values.halftone.mix } }); } },
		transform: function () { if (enabled.transform) { inserts.push({ name: 'transform', bypass: 0, controls: { x: values.transform.x, y: values.transform.y, zoom: values.transform.zoom, rotate: values.transform.rotate, anchor_x: values.transform.anchor_x, anchor_y: values.transform.anchor_y } }); } },
		perspective: function () { if (enabled.perspective) { inserts.push({ name: 'perspective', bypass: 0, controls: { tl_x: values.perspective.tl_x, tl_y: values.perspective.tl_y, tr_x: values.perspective.tr_x, tr_y: values.perspective.tr_y, bl_x: values.perspective.bl_x, bl_y: values.perspective.bl_y, br_x: values.perspective.br_x, br_y: values.perspective.br_y } }); } },
		shape_mask: function () { if (enabled.shape_mask) { inserts.push({ name: 'shape_mask', bypass: 0, controls: { shape: values.shape_mask.shape, x: values.shape_mask.x, y: values.shape_mask.y, width: values.shape_mask.width, height: values.shape_mask.height, feather: values.shape_mask.feather, invert: values.shape_mask.invert } }); } },
		trails: function () { if (enabled.trails) { inserts.push({ name: 'trails', bypass: 0, controls: { count: values.trails.count, decay: values.trails.decay, mix: values.trails.mix } }); } },
		cartoon: function () { if (enabled.cartoon) { inserts.push({ name: 'cartoon', bypass: 0, controls: { levels: values.cartoon.levels, edge: values.cartoon.edge, threshold: values.cartoon.threshold } }); } },
		brightness: function () { if (enabled.brightness) { inserts.push({ name: 'brightness', bypass: 0, controls: { level: values.brightness.level } }); } },
		contrast: function () { if (enabled.contrast) { inserts.push({ name: 'contrast', bypass: 0, controls: { amount: values.contrast.amount, pivot: 128 } }); } },
		blackwhite: function () { if (enabled.blackwhite) { inserts.push({ name: 'grayscale', bypass: 0, controls: {} }); } },
		sepia: function () { if (enabled.sepia) { inserts.push({ name: 'sepia', bypass: 0, controls: { mix: values.sepia.mix } }); } },
		colourize: function () { if (enabled.colourize) { inserts.push({ name: 'colourize', bypass: 0, controls: { strength: values.colourize.strength } }); } },
		crop: function () { if (enabled.crop) { geometry.push({ name: 'crop', controls: { x: values.crop.x, y: values.crop.y, width: values.crop.width, height: values.crop.height } }); } },
		scale: function () { if (enabled.scale) { geometry.push({ name: 'scale', controls: { width: values.scale.width, height: values.scale.height, mode: values.scale.mode } }); } },
		rotate: function () { if (enabled.rotate) { geometry.push({ name: 'rotate', controls: { turns: values.rotate.turns } }); } }
	};

	for (var i = 0; i < order.length; i++) {
		var emit = emitters[order[i]];
		if (emit) { emit(); }
	}

	var plan = {};
	if (inserts.length) { plan.inserts = inserts; }
	if (geometry.length) { plan.geometry = { ops: geometry }; }
	// Speed is a source-level stage, not an insert: it changes how fast the
	// silent source is read, so the engine rebuilds the source wrapper. Only
	// send it when it differs from real time, so an untouched pedal is the
	// identity plan.
	if (enabled.speed && values.speed.speed !== 100) {
		plan.time = { speed: values.speed.speed, mode: values.speed.mode };
	}
	return plan;
}

// The engine part calls this while it builds the plan. The resolved source is
// accepted for that call shape, but the FX are per preview, not per source.
function studioVideoEnginePlanExtras(source) {
	// A bounced video take already has its track's board cooked into its
	// pixels. Sending the board again would grade it twice, so the plan is the
	// plain source with no inserts and no geometry.
	if (source && source.video_printed) { return {}; }
	// The program reads the board of the track the source belongs to. The
	// visible board is authoritative when it is that track (it may hold edits
	// not applied yet); otherwise the stored board is used. The board is never
	// moved here: the person may be editing a preview camera's track while the
	// program is another.
	var ch = studioVideoFxSourceChannel(source);
	var state = (!studioVideoFxChannel || String(studioVideoFxChannel) === String(ch))
		? studioVideoFxReadState()
		: studioVideoFxStateFor(ch);
	// Multi-camera: a camera source carries its own board in `sources`, so the
	// top-level chain stays empty and the frame is not processed twice. A file,
	// test or Music source still uses the selected track's chain at the top.
	var cameras = (typeof studioVideoCameraPlanSources === 'function') ? studioVideoCameraPlanSources() : null;
	var perSource = !!(source && source.kind === 'publish' && cameras && cameras.sources
		&& Object.keys(cameras.sources).length);
	var plan = perSource ? {} : studioVideoFxBuildPlan(state);
	if (cameras && cameras.sources) { plan.sources = cameras.sources; }
	if (cameras && cameras.displayed) { plan.displayed = cameras.displayed; }
	return plan;
}

// --- the browser fallback ----------------------------------------------------
// When the engine is unavailable the browser approximates the colour and
// geometry rows with CSS. The wipe edge feeds the switcher's client-side
// transition, so it is not a rack op here.
//
// The helper is pure: it accepts a rack state ({ values, enabled }) or a plan
// ({ geometry, inserts }) and returns a map of CSS properties.
//
// The controls are the engine's natural units (engine/crates/jawn-video/src/
// plan.rs): grayscale mix 0..100, brightness level -255..255, contrast and
// saturation amount -100..100, hue degrees -180..180, blur radius 0..64.
// sharpen, vignette, grain and color_balance have no faithful CSS equivalent,
// so they are omitted rather than replaced by a filter that looks different.
function studioVideoFxBrowserRounded(value) {
	var fixed = value.toFixed(3);
	if (fixed.indexOf('.') >= 0) {
		fixed = fixed.replace(/0+$/, '').replace(/\.$/, '');
	}
	return fixed;
}

// Crop is a rectangle in the source's pixels; clip-path wants percentages of
// the element. The frame is the video's intrinsic size when it is known; with
// no frame the crop is measured against its own far edge, so an origin-anchored
// crop clips nothing and no frame size is guessed.
function studioVideoFxBrowserCrop(controls, frame) {
	var max = STUDIO_VIDEO_FX_MAX_DIMENSION;
	var x = studioVideoFxNumber(controls.x, 0, 0, max);
	var y = studioVideoFxNumber(controls.y, 0, 0, max);
	var width = studioVideoFxNumber(controls.width, 640, 1, max);
	var height = studioVideoFxNumber(controls.height, 360, 1, max);
	var frameWidth = (frame && parseInt(frame.width, 10) > 0) ? parseInt(frame.width, 10) : (x + width);
	var frameHeight = (frame && parseInt(frame.height, 10) > 0) ? parseInt(frame.height, 10) : (y + height);
	if (frameWidth > max) { frameWidth = max; }
	if (frameHeight > max) { frameHeight = max; }
	if (x > frameWidth) { x = frameWidth; }
	if (y > frameHeight) { y = frameHeight; }
	if (width > frameWidth - x) { width = frameWidth - x; }
	if (height > frameHeight - y) { height = frameHeight - y; }
	var top = (y / frameHeight) * 100;
	var right = ((frameWidth - x - width) / frameWidth) * 100;
	var bottom = ((frameHeight - y - height) / frameHeight) * 100;
	var left = (x / frameWidth) * 100;
	if (top < 0) { top = 0; }
	if (right < 0) { right = 0; }
	if (bottom < 0) { bottom = 0; }
	if (left < 0) { left = 0; }
	return 'inset(' + studioVideoFxBrowserRounded(top) + '% '
		+ studioVideoFxBrowserRounded(right) + '% '
		+ studioVideoFxBrowserRounded(bottom) + '% '
		+ studioVideoFxBrowserRounded(left) + '%)';
}

function studioVideoFxBrowserStyle(stateOrPlan, frame) {
	var plan = (stateOrPlan && (stateOrPlan.values || stateOrPlan.enabled))
		? studioVideoFxBuildPlan(stateOrPlan)
		: (stateOrPlan || {});
	var style = { filter: '', clipPath: '', objectFit: '', transform: '' };
	var filters = [];
	var geometryTransforms = [];
	var colourTransforms = [];

	var geometry = (plan.geometry && plan.geometry.ops) || [];
	for (var i = 0; i < geometry.length; i++) {
		var op = geometry[i] || {};
		var controls = op.controls || {};
		if (op.name === 'crop') {
			style.clipPath = studioVideoFxBrowserCrop(controls, frame);
		}
		else if (op.name === 'scale') {
			var mode = studioVideoFxChoice(controls.mode, STUDIO_VIDEO_FX_MODES, 'fit');
			style.objectFit = (mode === 'fit') ? 'contain' : ((mode === 'fill') ? 'cover' : 'fill');
		}
		else if (op.name === 'rotate') {
			var turns = studioVideoFxTurns(controls.turns, 0);
			if (turns) { geometryTransforms.push('rotate(' + (turns * 90) + 'deg)'); }
		}
	}

	var inserts = plan.inserts || [];
	for (var j = 0; j < inserts.length; j++) {
		var insert = inserts[j] || {};
		if (insert.bypass) { continue; }
		var knobs = insert.controls || {};
		if (insert.name === 'grayscale') {
			filters.push('grayscale(' + studioVideoFxNumber(knobs.mix, 100, 0, 100) + '%)');
		}
		else if (insert.name === 'brightness') {
			var factor = 1 + (studioVideoFxNumber(knobs.level, 0, -255, 255) / 255);
			if (factor < 0) { factor = 0; }
			filters.push('brightness(' + studioVideoFxBrowserRounded(factor * 100) + '%)');
		}
		else if (insert.name === 'contrast') {
			filters.push('contrast(' + (100 + studioVideoFxNumber(knobs.amount, 0, -100, 100)) + '%)');
		}
		else if (insert.name === 'saturation') {
			filters.push('saturate(' + (100 + studioVideoFxNumber(knobs.amount, 0, -100, 100)) + '%)');
		}
		else if (insert.name === 'hue') {
			filters.push('hue-rotate(' + studioVideoFxNumber(knobs.degrees, 0, -180, 180) + 'deg)');
		}
		else if (insert.name === 'blur') {
			filters.push('blur(' + studioVideoFxNumber(knobs.radius, 0, 0, 64) + 'px)');
		}
		else if (insert.name === 'gaussian_blur' || insert.name === 'kawase_blur') {
			// CSS blur is a gaussian-ish approximation of either engine blur; cap it
			// so a wide radius cannot make the browser preview unusable.
			filters.push('blur(' + studioVideoFxNumber(knobs.radius, 0, 0, 40) + 'px)');
		}
		else if (insert.name === 'mirror') {
			colourTransforms.push('scaleX(-1)');
		}
		// sharpen, vignette, grain, color_balance, the grade/LUT/bloom pedals, the
		// lens and aberration warps, the stylize and spatial inserts and trails:
		// omitted, never faked.
	}

	style.filter = filters.join(' ');
	// The engine applies geometry before its inserts, so the mirror (an insert)
	// is the leftmost CSS function and the rotate runs first.
	style.transform = colourTransforms.concat(geometryTransforms).join(' ');
	return style;
}

// The monitor videos are the camera and take previews; the engine hides them
// while its canvas paints. Applying the style to all of them means a camera
// that appears later already carries the approximation.
function studioVideoFxBrowserMonitors() {
	var monitors = [];
	if (typeof document === 'undefined') { return monitors; }
	if (document.querySelectorAll) {
		var list = document.querySelectorAll('#studio_video_monitor, [id^="studio_video_monitor_"]');
		for (var i = 0; i < list.length; i++) { monitors.push(list[i]); }
		return monitors;
	}
	if (!document.getElementById) { return monitors; }
	var plain = studioEl('studio_video_monitor');
	if (plain) { monitors.push(plain); }
	for (var ch = 1; ch <= 32; ch++) {
		var node = studioEl('studio_video_monitor_' + ch);
		if (node) { monitors.push(node); }
	}
	return monitors;
}

function studioVideoFxBrowserApply(state, only) {
	var monitors = only ? [only] : studioVideoFxBrowserMonitors();
	for (var i = 0; i < monitors.length; i++) {
		var node = monitors[i];
		if (!node || !node.style) { continue; }
		var style = studioVideoFxBrowserStyle(state, {
			width: node.videoWidth, height: node.videoHeight
		});
		node.style.filter = style.filter;
		node.style.clipPath = style.clipPath;
		node.style.objectFit = style.objectFit;
		node.style.transform = style.transform;
	}
}

// Each monitor wears its own track's board. The plain monitor (the timeline
// take preview) uses the state just applied. The engine clears these styles
// when it paints the program, so this is the browser fallback only.
function studioVideoFxBrowserApplyAll(plainState) {
	var monitors = studioVideoFxBrowserMonitors();
	for (var i = 0; i < monitors.length; i++) {
		var node = monitors[i];
		if (!node || !node.id) { continue; }
		var match = String(node.id).match(/^studio_video_monitor_([0-9]+)$/);
		var state = match ? studioVideoFxStateFor(match[1]) : (plainState || studioVideoFxStateFor(studioVideoFxChannel));
		studioVideoFxBrowserApply(state, node);
	}
}

// The engine paints the program itself, so a preview that starts must not keep
// the browser's approximation underneath it.
function studioVideoFxBrowserClear() {
	var monitors = studioVideoFxBrowserMonitors();
	for (var i = 0; i < monitors.length; i++) {
		var node = monitors[i];
		if (!node || !node.style) { continue; }
		node.style.filter = '';
		node.style.clipPath = '';
		node.style.objectFit = '';
		node.style.transform = '';
	}
}

// --- the controls ------------------------------------------------------------

function studioVideoFxNode(tag, className) {
	var node = document.createElement(tag);
	if (className) { node.className = className; }
	return node;
}

function studioVideoFxCaption(text) {
	var span = studioVideoFxNode('span', 'studio_video_fx_caption');
	span.textContent = studioVideoFxText(text);
	return span;
}

function studioVideoFxField(control, input) {
	var label = studioVideoFxNode('label', 'studio_video_fx_field');
	label.style.display = 'inline-flex';
	label.style.alignItems = 'center';
	label.style.gap = '2px';
	label.appendChild(studioVideoFxCaption(control.label));
	label.appendChild(input);
	return label;
}

function studioVideoFxNumberInput(id, control, value) {
	var input = studioVideoFxNode('input', 'studio_video_fx_number');
	input.type = control.type || 'number';
	input.id = id;
	input.name = id;
	if (control.min !== undefined) { input.min = String(control.min); }
	if (control.max !== undefined) { input.max = String(control.max); }
	if (control.type !== 'text') { input.step = String(control.step || 1); }
	input.value = String(value);
	input.style.width = (control.type === 'color') ? '42px' : ((control.type === 'text') ? '150px' : '58px');
	return input;
}

function studioVideoFxSelectInput(id, control, value) {
	var select = studioVideoFxNode('select', 'studio_video_fx_select');
	select.id = id;
	select.name = id;
	for (var i = 0; i < control.options.length; i++) {
		var option = studioVideoFxNode('option');
		option.value = control.options[i].value;
		option.textContent = studioVideoFxText(control.options[i].label);
		if (control.options[i].value === value) { option.selected = true; }
		select.appendChild(option);
	}
	select.value = value;
	return select;
}

function studioVideoFxSpec() {
	var dimension = STUDIO_VIDEO_FX_MAX_DIMENSION;
	return [
		{ stage: 'geometry', name: 'crop', label: 'Crop', controls: [
			{ key: 'x', label: 'X', type: 'number', min: 0, max: dimension },
			{ key: 'y', label: 'Y', type: 'number', min: 0, max: dimension },
			{ key: 'width', label: 'Width', type: 'number', min: 1, max: dimension },
			{ key: 'height', label: 'Height', type: 'number', min: 1, max: dimension }
		] },
		{ stage: 'geometry', name: 'scale', label: 'Scale', controls: [
			{ key: 'width', label: 'Width', type: 'number', min: 1, max: dimension },
			{ key: 'height', label: 'Height', type: 'number', min: 1, max: dimension },
			{ key: 'mode', label: 'Mode', type: 'select', options: [
				{ value: 'fit', label: 'Fit' },
				{ value: 'fill', label: 'Fill' },
				{ value: 'stretch', label: 'Stretch' }
			] }
		] },
		{ stage: 'geometry', name: 'rotate', label: 'Rotate', controls: [
			{ key: 'turns', label: 'Turns', type: 'number', min: 0, max: 3 }
		] },
		{ stage: 'colour', name: 'greenscreen', label: 'Green screen', controls: [
			{ key: 'key', label: 'Key', type: 'select', options: [
				{ value: 'green', label: 'Green' },
				{ value: 'blue', label: 'Blue' }
			] },
			{ key: 'tolerance', label: 'Tolerance', type: 'number', min: 0, max: 100 },
			{ key: 'spill', label: 'Spill', type: 'number', min: 0, max: 100 },
			{ key: 'fill', label: 'Fill', type: 'color' }
		] },
		{ stage: 'colour', name: 'lift_gamma_gain', label: 'Lift / gamma / gain', controls: [
			{ key: 'lift', label: 'Lift', type: 'number', min: -100, max: 100 },
			{ key: 'gamma', label: 'Gamma', type: 'number', min: -100, max: 100 },
			{ key: 'gain', label: 'Gain', type: 'number', min: -100, max: 100 },
			{ key: 'temperature', label: 'Temperature', type: 'number', min: -100, max: 100 },
			{ key: 'tint', label: 'Tint', type: 'number', min: -100, max: 100 }
		] },
		{ stage: 'colour', name: 'duotone', label: 'Duotone', controls: [
			{ key: 'shadow', label: 'Shadow', type: 'color' },
			{ key: 'highlight', label: 'Highlight', type: 'color' },
			{ key: 'mix', label: 'Mix', type: 'number', min: 0, max: 100 }
		] },
		{ stage: 'colour', name: 'lut', label: 'LUT', controls: [
			{ key: 'preset', label: 'Preset', type: 'select', options: [
				{ value: '0', label: 'None' },
				{ value: '1', label: 'Teal & orange' },
				{ value: '2', label: 'Bleach bypass' },
				{ value: '3', label: 'Warm film' },
				{ value: '4', label: 'Cool film' }
			] },
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100 },
			{ key: 'file', label: 'LUT file', type: 'text' }
		] },
		{ stage: 'colour', name: 'bloom', label: 'Bloom', controls: [
			{ key: 'threshold', label: 'Threshold', type: 'number', min: 0, max: 255 },
			{ key: 'radius', label: 'Radius', type: 'number', min: 0, max: 64 },
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100 },
			{ key: 'tint', label: 'Tint', type: 'number', min: 0, max: 100 }
		] },
		{ stage: 'colour', name: 'cartoon', label: 'Cartoonify', controls: [
			{ key: 'levels', label: 'Levels', type: 'number', min: 2, max: 64 },
			{ key: 'edge', label: 'Edge', type: 'number', min: 0, max: 100 },
			{ key: 'threshold', label: 'Threshold', type: 'number', min: 0, max: 255 }
		] },
		{ stage: 'colour', name: 'brightness', label: 'Brightness', controls: [
			{ key: 'level', label: 'Level', type: 'number', min: -255, max: 255 }
		] },
		{ stage: 'colour', name: 'contrast', label: 'Contrast', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: -100, max: 100 }
		] },
		{ stage: 'colour', name: 'blackwhite', label: 'Black & white', controls: [] },
		{ stage: 'colour', name: 'sepia', label: 'Sepia', controls: [
			{ key: 'mix', label: 'Mix', type: 'number', min: 0, max: 100 }
		] },
		{ stage: 'colour', name: 'colourize', label: 'Colourize', controls: [
			{ key: 'strength', label: 'Strength', type: 'number', min: 0, max: 100 }
		] },
		{ stage: 'optics', name: 'lens_distortion', label: 'Lens distortion', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: -100, max: 100 }
		] },
		{ stage: 'optics', name: 'chromatic_aberration', label: 'Chromatic aberration', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100 }
		] },
		{ stage: 'optics', name: 'gaussian_blur', label: 'Gaussian blur', controls: [
			{ key: 'radius', label: 'Radius', type: 'number', min: 0, max: 64 }
		] },
		{ stage: 'optics', name: 'kawase_blur', label: 'Kawase blur', controls: [
			{ key: 'radius', label: 'Radius', type: 'number', min: 0, max: 64 }
		] },
		{ stage: 'optics', name: 'motion_blur', label: 'Motion blur', controls: [
			{ key: 'angle', label: 'Angle', type: 'number', min: 0, max: 359 },
			{ key: 'distance', label: 'Distance', type: 'number', min: 1, max: 64 }
		] },
		{ stage: 'optics', name: 'zoom_blur', label: 'Zoom blur', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100 },
			{ key: 'cx', label: 'Centre X', type: 'number', min: 0, max: 100 },
			{ key: 'cy', label: 'Centre Y', type: 'number', min: 0, max: 100 }
		] },
		{ stage: 'optics', name: 'unsharp', label: 'Unsharp mask', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100 },
			{ key: 'radius', label: 'Radius', type: 'number', min: 1, max: 16 }
		] },
		{ stage: 'style', name: 'film_grain', label: 'Film grain', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100 },
			{ key: 'size', label: 'Size', type: 'number', min: 1, max: 8 }
		] },
		{ stage: 'style', name: 'glitch', label: 'Glitch', controls: [
			{ key: 'amount', label: 'Amount', type: 'number', min: 0, max: 100 },
			{ key: 'block', label: 'Block', type: 'number', min: 1, max: 64 }
		] },
		{ stage: 'style', name: 'crt', label: 'CRT', controls: [
			{ key: 'curvature', label: 'Curvature', type: 'number', min: 0, max: 100 },
			{ key: 'scanlines', label: 'Scanlines', type: 'number', min: 0, max: 100 },
			{ key: 'mask', label: 'Mask', type: 'number', min: 0, max: 100 },
			{ key: 'jitter', label: 'Jitter', type: 'number', min: 0, max: 100 }
		] },
		{ stage: 'style', name: 'pixelate', label: 'Pixelate', controls: [
			{ key: 'size', label: 'Size', type: 'number', min: 1, max: 128 }
		] },
		{ stage: 'style', name: 'halftone', label: 'Halftone', controls: [
			{ key: 'size', label: 'Size', type: 'number', min: 1, max: 64 },
			{ key: 'mix', label: 'Mix', type: 'number', min: 0, max: 100 }
		] },
		{ stage: 'spatial', name: 'transform', label: 'Transform', controls: [
			{ key: 'x', label: 'X', type: 'number', min: -100, max: 100 },
			{ key: 'y', label: 'Y', type: 'number', min: -100, max: 100 },
			{ key: 'zoom', label: 'Zoom', type: 'number', min: 0, max: 400 },
			{ key: 'rotate', label: 'Rotate', type: 'number', min: -180, max: 180 },
			{ key: 'anchor_x', label: 'Anchor X', type: 'number', min: 0, max: 100 },
			{ key: 'anchor_y', label: 'Anchor Y', type: 'number', min: 0, max: 100 }
		] },
		{ stage: 'spatial', name: 'perspective', label: 'Perspective', controls: [
			{ key: 'tl_x', label: 'TL X', type: 'number', min: -100, max: 100 },
			{ key: 'tl_y', label: 'TL Y', type: 'number', min: -100, max: 100 },
			{ key: 'tr_x', label: 'TR X', type: 'number', min: -100, max: 100 },
			{ key: 'tr_y', label: 'TR Y', type: 'number', min: -100, max: 100 },
			{ key: 'bl_x', label: 'BL X', type: 'number', min: -100, max: 100 },
			{ key: 'bl_y', label: 'BL Y', type: 'number', min: -100, max: 100 },
			{ key: 'br_x', label: 'BR X', type: 'number', min: -100, max: 100 },
			{ key: 'br_y', label: 'BR Y', type: 'number', min: -100, max: 100 }
		] },
		{ stage: 'spatial', name: 'shape_mask', label: 'Shape mask', controls: [
			{ key: 'shape', label: 'Shape', type: 'select', options: [
				{ value: '0', label: 'Rectangle' },
				{ value: '1', label: 'Ellipse' }
			] },
			{ key: 'x', label: 'X', type: 'number', min: 0, max: 100 },
			{ key: 'y', label: 'Y', type: 'number', min: 0, max: 100 },
			{ key: 'width', label: 'Width', type: 'number', min: 1, max: 100 },
			{ key: 'height', label: 'Height', type: 'number', min: 1, max: 100 },
			{ key: 'feather', label: 'Feather', type: 'number', min: 0, max: 100 },
			{ key: 'invert', label: 'Invert', type: 'select', options: [
				{ value: '0', label: 'Off' },
				{ value: '1', label: 'On' }
			] }
		] },
		{ stage: 'time', name: 'trails', label: 'Trails', controls: [
			{ key: 'count', label: 'Count', type: 'number', min: 1, max: 16 },
			{ key: 'decay', label: 'Decay', type: 'number', min: 0, max: 100 },
			{ key: 'mix', label: 'Mix', type: 'number', min: 0, max: 100 }
		] },
		{ stage: 'time', name: 'speed', label: 'Speed', controls: [
			{ key: 'speed', label: 'Speed %', type: 'number', min: 10, max: 400 },
			{ key: 'mode', label: 'Mode', type: 'select', options: [
				{ value: 'nearest', label: 'Nearest' },
				{ value: 'blend', label: 'Frame blend' }
			] }
		] },
		{ stage: 'enhance', name: 'enhance', label: 'Enhance', toggle: false, controls: [
			{ key: 'preset', label: 'Preset', type: 'select', options: [
				{ value: 'off', label: 'Off' },
				{ value: 'clean', label: 'Clean' },
				{ value: 'hd', label: 'HD' },
				{ value: 'cinema', label: 'Cinema' }
			] },
			{ key: 'sharpen', label: 'Sharpness', type: 'range', min: 0, max: 100 }
		] },
		{ stage: 'switch', name: 'wipe', label: 'Wipe edge', toggle: false, controls: [
			{ key: 'direction', label: 'Direction', type: 'select', options: [
				{ value: 'left', label: 'Left' },
				{ value: 'right', label: 'Right' },
				{ value: 'up', label: 'Up' },
				{ value: 'down', label: 'Down' }
			] },
			{ key: 'feather', label: 'Feather', type: 'number', min: 0, max: STUDIO_VIDEO_FX_MAX_FEATHER }
		] }
	];
}

function studioVideoFxBuildOp(section, item, reorderable) {
	var gated = (item.toggle !== false);
	var block = studioVideoFxNode('div', 'studio_video_fx_op video_fx_pedal' + (gated ? '' : ' video_fx_pedal_always'));
	if (block.setAttribute) {
		block.setAttribute('data-fx-pedal', item.name);
		if (!gated) { block.setAttribute('data-always', '1'); }
	}
	var head = studioVideoFxNode('div', 'video_fx_pedal_head');
	var led = studioVideoFxNode('span', 'video_fx_pedal_led');
	if (led.setAttribute) { led.setAttribute('aria-hidden', 'true'); }
	head.appendChild(led);

	var toggle = null;
	if (gated) {
		var toggleLabel = studioVideoFxNode('label', 'video_fx_pedal_title');
		toggle = studioVideoFxNode('input', 'studio_video_fx_toggle');
		toggle.type = 'checkbox';
		toggle.id = 'studio_video_fx_' + item.name + '_enabled';
		toggle.checked = !!studioVideoFxState.enabled[item.name];
		toggleLabel.appendChild(toggle);
		toggleLabel.appendChild(studioVideoFxCaption(item.label));
		head.appendChild(toggleLabel);
	}
	else {
		var title = studioVideoFxNode('b', 'video_fx_pedal_title');
		title.textContent = studioVideoFxText(item.label);
		head.appendChild(title);
	}
	// The grip is the drag handle: the card's own face is built from controls,
	// so the sortable needs one place that is always safe to grab.
	if (reorderable) {
		var grip = studioVideoFxNode('span', 'video_fx_pedal_grip');
		grip.textContent = '⠿';
		if (grip.setAttribute) {
			grip.setAttribute('aria-hidden', 'true');
			grip.setAttribute('hint', studioVideoFxText('Drag to reorder this pedal'));
		}
		head.appendChild(grip);
	}
	block.appendChild(head);

	var inputs = [];
	if (item.controls && item.controls.length) {
		var fields = studioVideoFxNode('div', 'video_fx_pedal_fields');
		for (var i = 0; i < item.controls.length; i++) {
			var control = item.controls[i];
			var id = 'studio_video_fx_' + item.name + '_' + control.key;
			var value = studioVideoFxState.values[item.name][control.key];
			var input = (control.type === 'select')
				? studioVideoFxSelectInput(id, control, value)
				: studioVideoFxNumberInput(id, control, value);
			input.disabled = gated ? !toggle.checked : false;
			inputs.push(input);
			fields.appendChild(studioVideoFxField(control, input));
		}
		block.appendChild(fields);
	}

	// A gated pedal's foot is the stomp switch: one button means the whole plate
	// is the target and its on/off state cannot move it. An always-on pedal keeps
	// an inert drawn plate.
	var foot;
	if (gated) {
		foot = studioVideoFxNode('button', 'video_fx_pedal_foot video_fx_pedal_stomp');
		foot.type = 'button';
		if (foot.setAttribute) {
			foot.setAttribute('aria-pressed', toggle.checked ? 'true' : 'false');
			foot.setAttribute('hint', studioVideoFxText('Turn this video effect on or off'));
		}
	}
	else {
		foot = studioVideoFxNode('span', 'video_fx_pedal_foot');
		if (foot.setAttribute) { foot.setAttribute('aria-hidden', 'true'); }
	}
	for (var s = 0; s < 4; s++) { foot.appendChild(studioVideoFxNode('span')); }
	block.appendChild(foot);

	if (gated) {
		var setEnabled = function (on) {
			toggle.checked = !!on;
			studioVideoFxState.enabled[item.name] = !!on;
			for (var j = 0; j < inputs.length; j++) { inputs[j].disabled = !on; }
			if (foot.setAttribute) { foot.setAttribute('aria-pressed', on ? 'true' : 'false'); }
		};
		// The checkbox updates the state only; the foot is the stomp that also
		// tells the engine, so a press never applies twice.
		toggle.addEventListener('change', function () { setEnabled(toggle.checked); });
		foot.addEventListener('click', function (event) {
			if (event && event.preventDefault) { event.preventDefault(); }
			setEnabled(!toggle.checked);
			if (typeof studioVideoFxApply === 'function') { studioVideoFxApply(); }
		});
	}

	section.appendChild(block);
}

// Dragging a card writes the chain's new order to the state and re-applies the
// rack, exactly as the Apply button does. The grip is the only handle, so the
// knobs, selects, LED and stomp stay clickable.
function studioVideoFxInitSortable() {
	if (typeof $ !== 'function') { return; }
	var chain = studioDom('#studio_video_fx_chain');
	if (!chain.length || typeof chain.sortable !== 'function' || chain.hasClass('ui-sortable')) { return; }
	var dropped = false;
	var settle = function () {
		// Let sortable finish its own stop before applying, so the DOM order is
		// final when it is read.
		setTimeout(function () {
			studioVideoFxState.order = studioVideoFxReadOrder();
			studioVideoFxApply();
		}, 0);
	};
	chain.sortable({
		items: '> .video_fx_pedal',
		handle: '.video_fx_pedal_grip',
		tolerance: 'pointer',
		placeholder: 'studio_rack_placeholder',
		forcePlaceholderSize: true,
		helper: 'clone',
		appendTo: 'body',
		zIndex: 90000,
		cancel: 'input, select, button, .video_fx_pedal_foot, .video_fx_pedal_led',
		cursor: 'var(--jawnos-cursor-grabbing, grabbing)',
		update: function () { dropped = true; settle(); },
		stop: function () { if (!dropped) { settle(); } dropped = false; }
	});
}

// Build the rack once. The panel's container is empty markup; the values live in
// the inputs, so they survive a source switch and no rerender is needed. The
// reorderable pedals share one chain; the always-on/non-insert pedals sit below
// it in their own container.
function studioVideoFxBuild() {
	if (studioVideoFxBuilt) { return true; }
	if (typeof document === 'undefined' || !document.getElementById) { return false; }
	var host = studioEl('studio_video_fx');
	if (!host) { return false; }
	studioVideoFxBuilt = true;
	if (host.setAttribute) { host.setAttribute('aria-hidden', 'false'); }

	var chain = studioVideoFxNode('div', 'studio_video_fx_chain');
	chain.id = 'studio_video_fx_chain';
	host.appendChild(chain);

	var extras = studioVideoFxNode('div', 'studio_video_fx_extras');
	extras.id = 'studio_video_fx_extras';
	var extrasHeading = studioVideoFxNode('div', 'studio_video_fx_heading');
	extrasHeading.textContent = studioVideoFxText('Extras');
	extrasHeading.style.fontWeight = 'bold';
	extrasHeading.style.opacity = '.85';
	extras.appendChild(extrasHeading);

	var spec = studioVideoFxSpec();
	var byName = {};
	for (var i = 0; i < spec.length; i++) { byName[spec[i].name] = spec[i]; }

	var order = studioVideoFxNormalizeOrder(studioVideoFxState.order);
	for (var o = 0; o < order.length; o++) {
		if (byName[order[o]]) { studioVideoFxBuildOp(chain, byName[order[o]], true); }
	}

	var extraNames = ['enhance', 'wipe', 'speed'];
	for (var e = 0; e < extraNames.length; e++) {
		if (byName[extraNames[e]]) { studioVideoFxBuildOp(extras, byName[extraNames[e]], false); }
	}
	host.appendChild(extras);

	var apply = studioVideoFxNode('button', 'studio_video_fx_apply hover');
	apply.type = 'button';
	apply.id = 'studio_video_fx_apply';
	apply.textContent = studioVideoFxText('Apply');
	apply.style.alignSelf = 'flex-start';
	apply.addEventListener('click', function (event) {
		if (event && event.preventDefault) { event.preventDefault(); }
		studioVideoFxApply();
	});
	host.appendChild(apply);

	studioVideoFxInitSortable();
	return true;
}

// --- applying ----------------------------------------------------------------

function studioVideoFxStatus(text) {
	studioVideoFxLastStatus = text || '';
	if (typeof $ === 'function') {
		var status = studioDom('#studio_video_status');
		if (status.length) { status.text(studioVideoFxLastStatus); }
	}
}

function studioVideoFxSelectedSource() {
	if (typeof $ !== 'function') { return null; }
	var button = studioDom('#studio_video_sources .studio_video_source_selected');
	if (!button.length) { return null; }
	var kind = String(button.attr('data-video-kind') || '');
	if (kind === 'test' || kind === 'music') { return { kind: kind }; }
	if (kind === 'take') {
		// A selected blob take is not a source the server can read; let the
		// engine's own selector decide instead.
		if (String(button.attr('data-video-selectable') || '1') === '0') { return null; }
		var src = String(button.attr('data-video-src') || '');
		if (src) { return { kind: 'take', src: src }; }
	}
	return null;
}

function studioVideoFxCurrentSource() {
	var selected = studioVideoFxSelectedSource();
	if (selected) { return selected; }
	if (typeof studioVideoEngineSource === 'function') { return studioVideoEngineSource(); }
	return null;
}

// The full restart a replan refusal falls back to: stop the preview, plan and
// start the current source again. The restart rebuilds the engine's broadcast
// sink, and the stop hook closes the viewer, so whether this window was
// watching is remembered first and the same viewer reopens once the new plan
// is on air.
function studioVideoFxRestart(current, state) {
	var watching = ((typeof studioVideoBroadcastRunning !== 'undefined') && studioVideoBroadcastRunning)
		|| ((typeof studioVideoBroadcastSocket !== 'undefined') && !!studioVideoBroadcastSocket);
	if (typeof studioVideoEngineStop === 'function') { studioVideoEngineStop(); }
	var started = studioVideoEngineStart(current, null);
	if (!started) {
		studioVideoFxBrowserApplyAll(state);
		studioVideoFxStatus(studioVideoFxText(STUDIO_VIDEO_FX_BROWSER_STATUS));
		return false;
	}
	// The engine is painting now; drop the fallback so it cannot show through.
	studioVideoFxBrowserClear();
	// Give the engine a moment to bind its new broadcast sink, then reopen only
	// a viewer the person already had. A plain preview stop never reaches here,
	// and a preview already stopped again leaves the viewer closed.
	var broadcastSeq = (typeof studioVideoBroadcastSeq !== 'undefined') ? studioVideoBroadcastSeq : 0;
	if (watching && typeof studioVideoBroadcastStart === 'function') {
		setTimeout(function () {
			if (typeof studioVideoEngineRunning === 'undefined' || !studioVideoEngineRunning) { return; }
			// A Close or Stop in the wait bumps the sequence; the person changed
			// their mind, so leave the viewer closed.
			if (typeof studioVideoBroadcastSeq !== 'undefined' && studioVideoBroadcastSeq !== broadcastSeq) { return; }
			studioVideoBroadcastStart();
		}, 250);
	}
	studioVideoFxStatus(studioVideoFxText('FX applied'));
	return true;
}

// Read and store the rack, then apply it to the running preview. A live replan
// keeps the position and the viewer; only a rebind or a refusal pays for the
// restart above. With no preview running the values wait for the next start.
function studioVideoFxApply(source) {
	// Apply edits the board the person is looking at, not the program's track:
	// a preview camera and the program may be different tracks. The restart's
	// plan reads every displayed camera's stored board, so this save is enough.
	var ch = studioVideoFxChannel || studioVideoFxSourceChannel(source || studioVideoFxCurrentSource());
	var state = studioVideoFxReadState();
	studioVideoFxState = state;
	studioVideoFxSave(ch, state);
	if (typeof studioSaver === 'function') { studioSaver(); }

	var current = source || studioVideoFxCurrentSource();
	var running = (typeof studioVideoEngineRunning !== 'undefined') && studioVideoEngineRunning;
	if (!running || !current || typeof studioVideoEngineStart !== 'function') {
		// No engine applies the plan, so each camera preview shows its own track's
		// colour and geometry approximation and the values wait for the next start.
		studioVideoFxBrowserApplyAll(state);
		studioVideoFxStatus(studioVideoFxText(STUDIO_VIDEO_FX_BROWSER_STATUS));
		return false;
	}
	// A bounce recording silently owns the engine (its seek, pause and resume),
	// so Apply never replans under it; the restart below is the old behaviour.
	var silent = (typeof studioVideoEngineSilentRecording !== 'undefined') && studioVideoEngineSilentRecording;
	if (!silent && typeof studioVideoEngineReplan === 'function'
		&& typeof studioVideoEnginePlanExtras === 'function') {
		var sent = studioVideoEngineReplan(studioVideoEnginePlanExtras(current), {
			ok: function (reply) {
				if (reply && reply.ok && !reply.rebind) {
					// Applied live: the position and the viewer never moved, so
					// only the browser fallback is cleared, as a restart clears it.
					studioVideoFxBrowserClear();
					studioVideoFxStatus(studioVideoFxText('FX applied'));
				}
				else {
					studioVideoFxRestart(current, state);
				}
			},
			fail: function () { studioVideoFxRestart(current, state); }
		});
		if (sent) { return true; }
	}
	return studioVideoFxRestart(current, state);
}

// --- wiring ------------------------------------------------------------------

// A control change updates the visible track's board and saves it. It does not
// restart the engine; Apply is the press that replans, so typing a number does
// not restart the preview per keystroke.
if (typeof $ === 'function') {
	$(document).on('change', '#studio_video_fx [id^="studio_video_fx_"]', function () {
		if (!studioVideoFxChannel) { return; }
		studioVideoFxState = studioVideoFxReadState();
		studioVideoFxSave(studioVideoFxChannel, studioVideoFxState);
		if (typeof studioSaver === 'function') { studioSaver(); }
	});
}

if (typeof $ === 'function') {
	$(function () { studioVideoFxBuild(); });
}
if (typeof document !== 'undefined' && document.addEventListener) {
	if (document.readyState === 'loading') {
		document.addEventListener('DOMContentLoaded', function () { studioVideoFxBuild(); });
	}
	else if (!studioVideoFxBuilt) {
		studioVideoFxBuild();
	}
}

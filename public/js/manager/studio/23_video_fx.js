// ---- video FX ---------------------------------------------------------------
// The Video panel's geometry, colour and enhancement rack. The controls are built here, into
// the empty #studio_video_fx container, so the panel markup stays structure-only.
// studioVideoEnginePlanExtras() is the hook the engine part merges into the plan:
// it reads the live controls and writes only the stages that have an enabled op.
//
// Wire shape (engine/crates/jawn-video/src/plan.rs):
//   inserts: [ chroma_key {hue,tolerance,softness,min_sat,fill_r,g,b} |
//              color_balance | contrast | saturation | sharpen | grain |
//              vignette | cartoon {levels,edge,threshold} |
//              brightness {level} | contrast {amount,pivot} |
//              grayscale {} | sepia {mix} | colourize {strength} ]
//   geometry: { ops: [ crop {x,y,width,height} | scale {width,height,mode} |
//                      rotate {turns} ] }
// Inserts run green screen first, then the enhancement preset's remaster,
// then cartoon, brightness, contrast, and finally black-and-white, sepia and
// colourize. The wipe-edge inputs feed the switcher's client-side transition,
// so no timeline op is emitted here. An
// empty stage is omitted, and the default (nothing enabled) is the identity.

var STUDIO_VIDEO_FX_MAX_DIMENSION = 16384; // engine::geometry::MAX_DIMENSION
var STUDIO_VIDEO_FX_MAX_FEATHER = 1024;
var STUDIO_VIDEO_FX_MODES = ['fit', 'fill', 'stretch'];
var STUDIO_VIDEO_FX_DIRECTIONS = ['left', 'right', 'up', 'down'];
var STUDIO_VIDEO_FX_BROWSER_STATUS = 'The browser is showing a colour and geometry approximation; the video engine draws the full effect';

var studioVideoFxBuilt = false;
var studioVideoFxLastStatus = '';
var studioVideoFxState = {
	values: studioVideoFxDefaultValues(),
	enabled: {
		crop: false, scale: false, rotate: false,
		greenscreen: false, cartoon: false, brightness: false, contrast: false,
		blackwhite: false, sepia: false, colourize: false
	}
};

function studioVideoFxText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function studioVideoFxDefaultValues() {
	return {
		crop: { x: 0, y: 0, width: 640, height: 360 },
		scale: { width: 1280, height: 720, mode: 'fit' },
		rotate: { turns: 0 },
		greenscreen: { key: 'green', tolerance: 30, fill: '#000000' },
		cartoon: { levels: 6, edge: 40, threshold: 60 },
		brightness: { level: 0 },
		contrast: { amount: 0 },
		blackwhite: {},
		sepia: { mix: 100 },
		colourize: { strength: 70 },
		wipe: { direction: 'left', feather: 4 },
		enhance: { preset: 'off', sharpen: 0 }
	};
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
		fill: studioVideoFxFill(studioVideoFxReadValue('greenscreen', 'fill'), '#000000')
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

// Only the stages with an enabled op; an empty stage is omitted entirely, so
// the default controls keep the plan's identity. Inserts run green screen
// first (key on the raw green before grading shifts it), then the preset's
// remaster, then cartoon, brightness and contrast. Geometry follows.
function studioVideoFxBuildPlan(state) {
	var source = state || studioVideoFxReadState();
	var values = source.values || {};
	var enabled = source.enabled || {};

	var inserts = [];
	if (enabled.greenscreen) {
		var fill = studioVideoFxHex(values.greenscreen.fill, [0, 0, 0]);
		inserts.push({ name: 'chroma_key', bypass: 0, controls: {
			hue: (values.greenscreen.key === 'blue') ? 240 : 120,
			tolerance: values.greenscreen.tolerance,
			softness: 10, min_sat: 20,
			fill_r: fill[0], fill_g: fill[1], fill_b: fill[2]
		} });
	}
	var enh = studioVideoEnhanceInserts(values.enhance);
	for (var i = 0; i < enh.length; i++) { inserts.push(enh[i]); }
	if (enabled.cartoon) { inserts.push({ name: 'cartoon', bypass: 0, controls: { levels: values.cartoon.levels, edge: values.cartoon.edge, threshold: values.cartoon.threshold } }); }
	if (enabled.brightness) { inserts.push({ name: 'brightness', bypass: 0, controls: { level: values.brightness.level } }); }
	if (enabled.contrast) { inserts.push({ name: 'contrast', bypass: 0, controls: { amount: values.contrast.amount, pivot: 128 } }); }
	if (enabled.blackwhite) { inserts.push({ name: 'grayscale', bypass: 0, controls: {} }); }
	if (enabled.sepia) { inserts.push({ name: 'sepia', bypass: 0, controls: { mix: values.sepia.mix } }); }
	if (enabled.colourize) { inserts.push({ name: 'colourize', bypass: 0, controls: { strength: values.colourize.strength } }); }

	var geometry = [];
	if (enabled.crop) {
		geometry.push({ name: 'crop', controls: {
			x: values.crop.x, y: values.crop.y,
			width: values.crop.width, height: values.crop.height
		} });
	}
	if (enabled.scale) {
		geometry.push({ name: 'scale', controls: {
			width: values.scale.width, height: values.scale.height, mode: values.scale.mode
		} });
	}
	if (enabled.rotate) {
		geometry.push({ name: 'rotate', controls: { turns: values.rotate.turns } });
	}

	var plan = {};
	if (inserts.length) { plan.inserts = inserts; }
	if (geometry.length) { plan.geometry = { ops: geometry }; }
	return plan;
}

// The engine part calls this while it builds the plan. The resolved source is
// accepted for that call shape, but the FX are per preview, not per source.
function studioVideoEnginePlanExtras(source) {
	return studioVideoFxBuildPlan(studioVideoFxReadState());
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
		else if (insert.name === 'mirror') {
			colourTransforms.push('scaleX(-1)');
		}
		// sharpen, vignette, grain and color_balance: omitted, never faked.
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
	var plain = document.getElementById('studio_video_monitor');
	if (plain) { monitors.push(plain); }
	for (var ch = 1; ch <= 32; ch++) {
		var node = document.getElementById('studio_video_monitor_' + ch);
		if (node) { monitors.push(node); }
	}
	return monitors;
}

function studioVideoFxBrowserApply(state) {
	var monitors = studioVideoFxBrowserMonitors();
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
	input.step = String(control.step || 1);
	input.value = String(value);
	input.style.width = (control.type === 'color') ? '42px' : '58px';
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
			{ key: 'fill', label: 'Fill', type: 'color' }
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

function studioVideoFxBuildOp(section, item) {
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

	var foot = studioVideoFxNode('span', 'video_fx_pedal_foot');
	if (foot.setAttribute) { foot.setAttribute('aria-hidden', 'true'); }
	for (var s = 0; s < 4; s++) { foot.appendChild(studioVideoFxNode('span')); }
	block.appendChild(foot);

	if (gated) {
		toggle.addEventListener('change', function () {
			studioVideoFxState.enabled[item.name] = !!toggle.checked;
			for (var j = 0; j < inputs.length; j++) { inputs[j].disabled = !toggle.checked; }
		});
	}

	section.appendChild(block);
}

// Build the rack once. The panel's container is empty markup; the values live in
// the inputs, so they survive a source switch and no rerender is needed.
function studioVideoFxBuild() {
	if (studioVideoFxBuilt) { return true; }
	if (typeof document === 'undefined' || !document.getElementById) { return false; }
	var host = document.getElementById('studio_video_fx');
	if (!host) { return false; }
	studioVideoFxBuilt = true;
	if (host.setAttribute) { host.setAttribute('aria-hidden', 'false'); }

	var sections = {};
	var spec = studioVideoFxSpec();
	for (var i = 0; i < spec.length; i++) {
		var item = spec[i];
		if (!sections[item.stage]) {
			var section = studioVideoFxNode('div', 'studio_video_fx_section');
			section.id = 'studio_video_fx_' + item.stage;
			section.style.display = 'flex';
			section.style.flexDirection = 'column';
			section.style.gap = '2px';
			var heading = studioVideoFxNode('div', 'studio_video_fx_heading');
			var headings = { geometry: 'Geometry', colour: 'Colour', enhance: 'Enhance', switch: 'Switch' };
			heading.textContent = studioVideoFxText(headings[item.stage] || item.stage);
			heading.style.fontWeight = 'bold';
			heading.style.opacity = '.85';
			section.appendChild(heading);
			host.appendChild(section);
			sections[item.stage] = section;
		}
		studioVideoFxBuildOp(sections[item.stage], item);
	}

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
	return true;
}

// --- applying ----------------------------------------------------------------

function studioVideoFxStatus(text) {
	studioVideoFxLastStatus = text || '';
	if (typeof $ === 'function') {
		var status = $('#studio_video_status');
		if (status.length) { status.text(studioVideoFxLastStatus); }
	}
}

function studioVideoFxSelectedSource() {
	if (typeof $ !== 'function') { return null; }
	var button = $('#studio_video_sources .studio_video_source_selected');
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

// Read and store the rack, then restart the current preview so the engine takes
// the new plan without a source switch. With no preview running the values wait
// for the next start.
function studioVideoFxApply(source) {
	var state = studioVideoFxReadState();
	studioVideoFxState = state;

	var running = (typeof studioVideoEngineRunning !== 'undefined') && studioVideoEngineRunning;
	var current = source || studioVideoFxCurrentSource();
	if (!running || !current || typeof studioVideoEngineStart !== 'function') {
		// No engine applies the plan, so the camera preview shows the colour and
		// geometry approximation and the values still wait for the next start.
		studioVideoFxBrowserApply(state);
		studioVideoFxStatus(studioVideoFxText(STUDIO_VIDEO_FX_BROWSER_STATUS));
		return false;
	}
	// The restart rebuilds the engine's broadcast sink, and the stop hook below
	// closes the viewer. Remember whether this window was watching so Apply can
	// reopen the same viewer once the new plan is on air.
	var watching = ((typeof studioVideoBroadcastRunning !== 'undefined') && studioVideoBroadcastRunning)
		|| ((typeof studioVideoBroadcastSocket !== 'undefined') && !!studioVideoBroadcastSocket);
	if (typeof studioVideoEngineStop === 'function') { studioVideoEngineStop(); }
	var started = studioVideoEngineStart(current, null);
	if (!started) {
		studioVideoFxBrowserApply(state);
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

// --- wiring ------------------------------------------------------------------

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

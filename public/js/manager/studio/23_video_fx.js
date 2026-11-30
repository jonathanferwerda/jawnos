// ---- video FX ---------------------------------------------------------------
// The Video panel's geometry and timeline rack. The controls are built here, into
// the empty #studio_video_fx container, so the panel markup stays structure-only.
// studioVideoEnginePlanExtras() is the hook the engine part merges into the plan:
// it reads the live controls and writes only the stages that have an enabled op.
//
// Wire shape (engine/crates/jawn-video/src/serve.rs):
//   geometry: { op: crop {x,y,width,height} | scale {width,height,mode} |
//                   rotate {turns} }
//   timeline: { op: freeze {frames} | crossfade {duration} |
//                   wipe {direction,feather,duration} }
// An empty stage is omitted, and the default (nothing enabled) is the identity.

var STUDIO_VIDEO_FX_MAX_DIMENSION = 16384; // engine::geometry::MAX_DIMENSION
var STUDIO_VIDEO_FX_MAX_COUNT = 3600;
var STUDIO_VIDEO_FX_MAX_FEATHER = 1024;
var STUDIO_VIDEO_FX_MODES = ['fit', 'fill', 'stretch'];
var STUDIO_VIDEO_FX_DIRECTIONS = ['left', 'right', 'up', 'down'];
var STUDIO_VIDEO_FX_BROWSER_STATUS = 'The browser is showing the colour and geometry approximation; timeline effects need the video engine';

var studioVideoFxBuilt = false;
var studioVideoFxLastStatus = '';
var studioVideoFxState = {
	values: studioVideoFxDefaultValues(),
	enabled: {
		crop: false, scale: false, rotate: false,
		freeze: false, crossfade: false, wipe: false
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
		freeze: { frames: 3 },
		crossfade: { duration: 12 },
		wipe: { direction: 'left', feather: 4, duration: 12 }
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
	state.enabled.freeze = studioVideoFxReadEnabled('freeze');
	state.enabled.crossfade = studioVideoFxReadEnabled('crossfade');
	state.enabled.wipe = studioVideoFxReadEnabled('wipe');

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
	state.values.freeze = {
		frames: studioVideoFxNumber(studioVideoFxReadValue('freeze', 'frames'), 3, 0, STUDIO_VIDEO_FX_MAX_COUNT)
	};
	state.values.crossfade = {
		duration: studioVideoFxNumber(studioVideoFxReadValue('crossfade', 'duration'), 12, 0, STUDIO_VIDEO_FX_MAX_COUNT)
	};
	state.values.wipe = {
		direction: studioVideoFxChoice(studioVideoFxReadValue('wipe', 'direction'), STUDIO_VIDEO_FX_DIRECTIONS, 'left'),
		feather: studioVideoFxNumber(studioVideoFxReadValue('wipe', 'feather'), 4, 0, STUDIO_VIDEO_FX_MAX_FEATHER),
		duration: studioVideoFxNumber(studioVideoFxReadValue('wipe', 'duration'), 12, 0, STUDIO_VIDEO_FX_MAX_COUNT)
	};
	return state;
}

// --- the plan ----------------------------------------------------------------

// Only the stages with an enabled op; an empty stage is omitted entirely, so
// the default controls keep the plan's identity.
function studioVideoFxBuildPlan(state) {
	var source = state || studioVideoFxReadState();
	var values = source.values || {};
	var enabled = source.enabled || {};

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

	var timeline = [];
	if (enabled.freeze) {
		timeline.push({ name: 'freeze', controls: { frames: values.freeze.frames } });
	}
	if (enabled.crossfade) {
		timeline.push({ name: 'crossfade', controls: { duration: values.crossfade.duration } });
	}
	if (enabled.wipe) {
		timeline.push({ name: 'wipe', controls: {
			direction: values.wipe.direction,
			feather: values.wipe.feather,
			duration: values.wipe.duration
		} });
	}

	var plan = {};
	if (geometry.length) { plan.geometry = { ops: geometry }; }
	if (timeline.length) { plan.timeline = { ops: timeline }; }
	return plan;
}

// The engine part calls this while it builds the plan. The resolved source is
// accepted for that call shape, but the FX are per preview, not per source.
function studioVideoEnginePlanExtras(source) {
	return studioVideoFxBuildPlan(studioVideoFxReadState());
}

// --- the browser fallback ----------------------------------------------------
// When the engine is unavailable the browser approximates the colour and
// geometry rows with CSS. The timeline rows (freeze, crossfade and wipe) need
// two frames or the previous one, so they are omitted and left to the engine.
//
// The helper is pure: it accepts a rack state ({ values, enabled }) or a plan
// ({ geometry, inserts, timeline }) and returns a map of CSS properties. A
// synthetic plan is how a colour insert reaches it, because the rack still has
// no colour controls of its own.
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
	input.type = 'number';
	input.id = id;
	input.name = id;
	input.min = String(control.min);
	input.max = String(control.max);
	input.step = String(control.step || 1);
	input.value = String(value);
	input.style.width = '58px';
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
		{ stage: 'timeline', name: 'freeze', label: 'Freeze', controls: [
			{ key: 'frames', label: 'Frames', type: 'number', min: 0, max: STUDIO_VIDEO_FX_MAX_COUNT }
		] },
		{ stage: 'timeline', name: 'crossfade', label: 'Crossfade', controls: [
			{ key: 'duration', label: 'Duration', type: 'number', min: 0, max: STUDIO_VIDEO_FX_MAX_COUNT }
		] },
		{ stage: 'timeline', name: 'wipe', label: 'Wipe', controls: [
			{ key: 'direction', label: 'Direction', type: 'select', options: [
				{ value: 'left', label: 'Left' },
				{ value: 'right', label: 'Right' },
				{ value: 'up', label: 'Up' },
				{ value: 'down', label: 'Down' }
			] },
			{ key: 'feather', label: 'Feather', type: 'number', min: 0, max: STUDIO_VIDEO_FX_MAX_FEATHER },
			{ key: 'duration', label: 'Duration', type: 'number', min: 0, max: STUDIO_VIDEO_FX_MAX_COUNT }
		] }
	];
}

function studioVideoFxBuildOp(section, item) {
	var block = studioVideoFxNode('div', 'studio_video_fx_op');
	block.style.display = 'flex';
	block.style.flexWrap = 'wrap';
	block.style.alignItems = 'center';
	block.style.gap = '4px';
	block.style.padding = '2px 0';

	var toggle = studioVideoFxNode('input', 'studio_video_fx_toggle');
	toggle.type = 'checkbox';
	toggle.id = 'studio_video_fx_' + item.name + '_enabled';
	toggle.checked = !!studioVideoFxState.enabled[item.name];
	var toggleLabel = studioVideoFxNode('label', 'studio_video_fx_op_label');
	toggleLabel.style.display = 'inline-flex';
	toggleLabel.style.alignItems = 'center';
	toggleLabel.style.gap = '4px';
	toggleLabel.style.minWidth = '82px';
	toggleLabel.appendChild(toggle);
	toggleLabel.appendChild(studioVideoFxCaption(item.label));
	block.appendChild(toggleLabel);

	var fields = studioVideoFxNode('span', 'studio_video_fx_fields');
	fields.style.display = 'inline-flex';
	fields.style.flexWrap = 'wrap';
	fields.style.alignItems = 'center';
	fields.style.gap = '6px';
	var inputs = [];
	for (var i = 0; i < item.controls.length; i++) {
		var control = item.controls[i];
		var id = 'studio_video_fx_' + item.name + '_' + control.key;
		var value = studioVideoFxState.values[item.name][control.key];
		var input = (control.type === 'select')
			? studioVideoFxSelectInput(id, control, value)
			: studioVideoFxNumberInput(id, control, value);
		input.disabled = !toggle.checked;
		inputs.push(input);
		fields.appendChild(studioVideoFxField(control, input));
	}
	block.appendChild(fields);

	toggle.addEventListener('change', function () {
		studioVideoFxState.enabled[item.name] = !!toggle.checked;
		for (var j = 0; j < inputs.length; j++) { inputs[j].disabled = !toggle.checked; }
	});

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
			heading.textContent = studioVideoFxText(item.stage === 'geometry' ? 'Geometry' : 'Timeline');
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

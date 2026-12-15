/* Canvas2D renderer for the persona face rig.

   The rig is authored as the inline SVG in templates/persona/face.html.ep or
   templates/persona/character.html.ep and animated by persona_face.js through
   per-frame attribute writes. This file compiles the same mounted SVG into a
   drawable model once, then paints a complete frame on a 2D canvas in the
   rig's viewBox coordinates (0 0 200 240). The caller owns the canvas size,
   DPR and the transform that maps 200x240 into the canvas.

   It is a plain browser script in the same style as persona_face.js: ES5
   compatible declarations, no imports and no dependencies. persona_face.js is
   expected to have been loaded first for the shared helpers (mouth path,
   motion curves, weather markup and wardrobe selection); local copies keep
   the renderer usable if a helper is absent.

   Public API:
     thejawnCanvasAvailable()            -> boolean
     thejawnCanvasBuild(svg)             -> model or null
     thejawnCanvasPaint(ctx, model, params, opts) -> void
     thejawnCanvasInvalidate(model)      -> void
*/

var THEJAWN_CANVAS_VAR_DEFAULTS = {
	'--thejawn-yellow': '#fbea00',
	'--thejawn-ink': '#141414',
	'--thejawn-white': '#ffffff',
	'--thejawn-body': '#fbea00',
	'--thejawn-skin': '#fbea00',
	'--accent': '#2a7fa0',
	'--line': '#3a3f47'
};

/* Logical SVG id -> dynamic role. */
var THEJAWN_CANVAS_ROLES = {
	'thejawn-rig': 'rig',
	'thejawn-mouth-fill': 'mouthFill',
	'thejawn-mouth-rim': 'mouthRim',
	'thejawn-sclera-left': 'scleraLeft',
	'thejawn-sclera-right': 'scleraRight',
	'thejawn-sclera-outline-left': 'scleraOutlineLeft',
	'thejawn-sclera-outline-right': 'scleraOutlineRight',
	'thejawn-pupil-left': 'pupilLeft',
	'thejawn-pupil-right': 'pupilRight',
	'thejawn-pupil-dot-left': 'pupilDotLeft',
	'thejawn-pupil-dot-right': 'pupilDotRight',
	'thejawn-lid-left': 'lidLeft',
	'thejawn-lid-right': 'lidRight',
	'thejawn-brow-left': 'browLeft',
	'thejawn-brow-right': 'browRight',
	'thejawn-arms': 'arms',
	'thejawn-arm-left': 'armLeft',
	'thejawn-arm-right': 'armRight',
	'thejawn-warm': 'warm',
	'thejawn-cool': 'cool',
	'thejawn-weather': 'weather'
};

var THEJAWN_CANVAS_PART_KEYS = {
	'thejawn-rig': 'rig',
	'thejawn-mouth': 'mouth',
	'thejawn-mouth-fill': 'mouthFill',
	'thejawn-mouth-rim': 'mouthRim',
	'thejawn-mouth-fill-clip': 'mouthFillClip',
	'thejawn-mouth-teeth': 'mouthTeeth',
	'thejawn-sclera-left': 'scleraLeft',
	'thejawn-sclera-right': 'scleraRight',
	'thejawn-sclera-outline-left': 'scleraOutlineLeft',
	'thejawn-sclera-outline-right': 'scleraOutlineRight',
	'thejawn-pupil-left': 'pupilLeft',
	'thejawn-pupil-right': 'pupilRight',
	'thejawn-pupil-dot-left': 'pupilDotLeft',
	'thejawn-pupil-dot-right': 'pupilDotRight',
	'thejawn-lid-left': 'lidLeft',
	'thejawn-lid-right': 'lidRight',
	'thejawn-brow-left': 'browLeft',
	'thejawn-brow-right': 'browRight',
	'thejawn-arms': 'arms',
	'thejawn-arm-left': 'armLeft',
	'thejawn-arm-right': 'armRight',
	'thejawn-warm': 'warm',
	'thejawn-cool': 'cool',
	'thejawn-weather': 'weather',
	'thejawn-body': 'body',
	'thejawn-shade': 'shade',
	'thejawn-sheen': 'sheen',
	'thejawn-ground': 'ground'
};

/* ------------------------------------------------------------------ */
/* Small utilities                                                     */
/* ------------------------------------------------------------------ */

function thejawnCanvasAvailable() {
	if (typeof document === 'undefined' || !document.createElement) { return false; }
	try {
		var canvas = document.createElement('canvas');
		return !!(canvas && canvas.getContext && canvas.getContext('2d'));
	} catch (e) {
		return false;
	}
}

function thejawnCanvasClamp(value, low, high) {
	var n = Number(value);
	if (!isFinite(n)) { return low; }
	return n < low ? low : (n > high ? high : n);
}

function thejawnCanvasMap() {
	if (typeof Map === 'function') { return new Map(); }
	return {
		_keys: [],
		_vals: [],
		get: function (key) {
			for (var i = 0; i < this._keys.length; i++) {
				if (this._keys[i] === key) { return this._vals[i]; }
			}
			return undefined;
		},
		set: function (key, value) {
			for (var i = 0; i < this._keys.length; i++) {
				if (this._keys[i] === key) { this._vals[i] = value; return; }
			}
			this._keys.push(key);
			this._vals.push(value);
		}
	};
}

function thejawnCanvasTrim(s) {
	return String(s == null ? '' : s).replace(/^\s+|\s+$/g, '');
}

function thejawnCanvasTag(el) {
	if (!el) { return ''; }
	var name = el.localName || el.nodeName || '';
	name = String(name);
	var colon = name.indexOf(':');
	if (colon >= 0) { name = name.slice(colon + 1); }
	return name.toLowerCase();
}

/* ------------------------------------------------------------------ */
/* Local fallbacks for helpers normally provided by persona_face.js    */
/* ------------------------------------------------------------------ */

function thejawnCanvasMouthPath(cx, cy, aperture, curve, close, sx, sy) {
	var a = thejawnCanvasClamp(aperture, 0, 1);
	var c = thejawnCanvasClamp(curve, -1, 1);
	var shut = thejawnCanvasClamp(close == null ? 0 : close, 0, 1);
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

function thejawnCanvasMotionAngle(t, swing, speed, phase, energy) {
	var s = Number(swing); if (!isFinite(s)) { s = 6; }
	var v = Number(speed); if (!isFinite(v) || v <= 0) { v = 1; }
	var ph = Number(phase); if (!isFinite(ph)) { ph = 0; }
	var e = Number(energy); if (!isFinite(e)) { e = 1; }
	var tm = Number(t); if (!isFinite(tm)) { tm = 0; }
	return s * e * Math.sin(2 * Math.PI * v * tm + ph * 2 * Math.PI);
}

function thejawnCanvasMotionPulse(t, period, length, phase) {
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

function thejawnCanvasWeatherKind() {
	if (typeof thejawnWeatherKind === 'function') {
		return thejawnWeatherKind() || '';
	}
	if (typeof thejawnWeatherState !== 'undefined' && thejawnWeatherState
		&& thejawnWeatherState.enabled
		&& typeof THEJAWN_WEATHER_KINDS !== 'undefined'
		&& THEJAWN_WEATHER_KINDS[thejawnWeatherState.kind]) {
		return thejawnWeatherState.kind;
	}
	return '';
}

function thejawnCanvasAccessoriesFor(svg, outfit) {
	if (typeof thejawnFaceAccessoriesFor === 'function') {
		return thejawnFaceAccessoriesFor(svg, outfit) || [];
	}
	var character = (svg && svg.getAttribute) ? (svg.getAttribute('data-character') || '') : '';
	var dayIndex = 0;
	if (typeof thejawnFaceDayIndex === 'function') {
		dayIndex = thejawnFaceDayIndex();
	} else {
		var now = new Date();
		dayIndex = Math.floor(Date.UTC(now.getFullYear(), now.getMonth(), now.getDate()) / 86400000);
	}
	var day = Math.abs(Number(dayIndex) || 0);
	if (!character || character === 'jawn') {
		var bound = (typeof THEJAWN_OUTFIT_ACCESSORIES !== 'undefined') ? THEJAWN_OUTFIT_ACCESSORIES[outfit] : null;
		if (bound && bound.length) { return bound.slice(); }
		var daily = (typeof THEJAWN_DAILY_ACCESSORIES !== 'undefined') ? THEJAWN_DAILY_ACCESSORIES : [];
		if (!daily.length) { return []; }
		return [daily[day % daily.length]];
	}
	var raw = (svg && svg.getAttribute) ? (svg.getAttribute('data-accessories') || '') : '';
	var parts = raw.split(',');
	var names = [];
	for (var i = 0; i < parts.length; i++) {
		var name = thejawnCanvasTrim(parts[i]);
		if (name) { names.push(name); }
	}
	if (!names.length) { return []; }
	return [names[day % names.length]];
}

/* ------------------------------------------------------------------ */
/* Matrix helpers: [a, b, c, d, e, f]                                  */
/* ------------------------------------------------------------------ */

function thejawnCanvasIdentity() {
	return [1, 0, 0, 1, 0, 0];
}

function thejawnCanvasIsIdentity(m) {
	return !m || (m[0] === 1 && m[1] === 0 && m[2] === 0 && m[3] === 1 && m[4] === 0 && m[5] === 0);
}

function thejawnCanvasMatMul(a, b) {
	return [
		a[0] * b[0] + a[2] * b[1],
		a[1] * b[0] + a[3] * b[1],
		a[0] * b[2] + a[2] * b[3],
		a[1] * b[2] + a[3] * b[3],
		a[0] * b[4] + a[2] * b[5] + a[4],
		a[1] * b[4] + a[3] * b[5] + a[5]
	];
}

function thejawnCanvasTranslate(x, y) {
	return [1, 0, 0, 1, x, y];
}

function thejawnCanvasScale(x, y) {
	return [x, 0, 0, y, 0, 0];
}

function thejawnCanvasRotate(deg) {
	var rad = deg * Math.PI / 180;
	var c = Math.cos(rad), s = Math.sin(rad);
	return [c, s, -s, c, 0, 0];
}

function thejawnCanvasRotateAt(deg, cx, cy) {
	var rad = deg * Math.PI / 180;
	var c = Math.cos(rad), s = Math.sin(rad);
	return [
		c, s, -s, c,
		cx - c * cx + s * cy,
		cy - s * cx - c * cy
	];
}

function thejawnCanvasApplyMatrix(ctx, m) {
	if (thejawnCanvasIsIdentity(m)) { return; }
	ctx.transform(m[0], m[1], m[2], m[3], m[4], m[5]);
}

function thejawnCanvasParseTransform(text) {
	if (!text) { return null; }
	var re = /(matrix|translate|scale|rotate|skewX|skewY)\s*\(([^)]*)\)/g;
	var total = null;
	var match;
	while ((match = re.exec(text))) {
		var name = match[1];
		var raw = thejawnCanvasTrim(match[2]);
		if (!raw) { continue; }
		var pieces = raw.split(/[\s,]+/);
		var nums = [];
		for (var i = 0; i < pieces.length; i++) {
			if (!pieces[i]) { continue; }
			var n = Number(pieces[i]);
			if (isFinite(n)) { nums.push(n); }
		}
		var m = null;
		if (name === 'matrix' && nums.length >= 6) {
			m = [nums[0], nums[1], nums[2], nums[3], nums[4], nums[5]];
		} else if (name === 'translate' && nums.length >= 1) {
			m = thejawnCanvasTranslate(nums[0], nums.length >= 2 ? nums[1] : 0);
		} else if (name === 'scale' && nums.length >= 1) {
			m = thejawnCanvasScale(nums[0], nums.length >= 2 ? nums[1] : nums[0]);
		} else if (name === 'rotate' && nums.length >= 1) {
			if (nums.length >= 3) {
				m = thejawnCanvasRotateAt(nums[0], nums[1], nums[2]);
			} else {
				m = thejawnCanvasRotate(nums[0]);
			}
		} else if (name === 'skewX' && nums.length >= 1) {
			m = [1, 0, Math.tan(nums[0] * Math.PI / 180), 1, 0, 0];
		} else if (name === 'skewY' && nums.length >= 1) {
			m = [1, Math.tan(nums[0] * Math.PI / 180), 0, 1, 0, 0];
		}
		if (m) { total = total ? thejawnCanvasMatMul(total, m) : m; }
	}
	if (!total || thejawnCanvasIsIdentity(total)) { return null; }
	return total;
}

/* ------------------------------------------------------------------ */
/* Colour and paint resolution                                         */
/* ------------------------------------------------------------------ */

function thejawnCanvasResolveColor(model, raw) {
	if (raw == null) { return null; }
	var s = thejawnCanvasTrim(raw);
	if (!s) { return null; }
	var guard = 0;
	while (s.indexOf('var(') >= 0 && guard < 8) {
		s = s.replace(/var\(\s*(--[A-Za-z0-9_-]+)\s*(?:,\s*([^()]*))?\)/g, function (m, name, fallback) {
			var v = model.vars && model.vars[name];
			if (v) { return v; }
			if (fallback !== undefined && fallback !== null && thejawnCanvasTrim(fallback) !== '') {
				return thejawnCanvasTrim(fallback);
			}
			var d = THEJAWN_CANVAS_VAR_DEFAULTS[name];
			return d || '';
		});
		guard++;
	}
	s = thejawnCanvasTrim(s);
	if (!s || s === 'none') { return null; }
	return s;
}

function thejawnCanvasParsePaint(model, raw) {
	if (raw == null) { return null; }
	var s = thejawnCanvasTrim(raw);
	if (!s || s === 'none') { return null; }
	if (s === 'inherit') { return undefined; }
	var m = /^url\(\s*['"]?#([^)'"\s]+)['"]?\s*\)/.exec(s);
	if (m) {
		var target = thejawnCanvasResolveId(model, m[1]);
		if (!target) { return null; }
		var tag = thejawnCanvasTag(target); /* lowercased by helper */
		if (tag === 'lineargradient' || tag === 'radialgradient') {
			var grad = thejawnCanvasCompileGradient(model, target);
			return grad ? { gradient: grad } : null;
		}
		return null;
	}
	if (s.indexOf('var(') >= 0) {
		s = thejawnCanvasResolveColor(model, s);
		if (!s) { return null; }
	}
	if (s === 'none') { return null; }
	return s;
}

function thejawnCanvasColorWithOpacity(color, opacity) {
	if (!color) { return color; }
	var o = Number(opacity);
	if (!isFinite(o) || o >= 1) { return color; }
	if (o < 0) { o = 0; }
	if (color.charAt(0) === '#') {
		var hex = color.slice(1);
		var r, g, b, a = 1;
		if (hex.length === 3) {
			r = parseInt(hex.charAt(0) + hex.charAt(0), 16);
			g = parseInt(hex.charAt(1) + hex.charAt(1), 16);
			b = parseInt(hex.charAt(2) + hex.charAt(2), 16);
		} else if (hex.length === 6) {
			r = parseInt(hex.slice(0, 2), 16);
			g = parseInt(hex.slice(2, 4), 16);
			b = parseInt(hex.slice(4, 6), 16);
		} else if (hex.length === 8) {
			r = parseInt(hex.slice(0, 2), 16);
			g = parseInt(hex.slice(2, 4), 16);
			b = parseInt(hex.slice(4, 6), 16);
			a = parseInt(hex.slice(6, 8), 16) / 255;
		} else {
			return color;
		}
		if (!isFinite(r) || !isFinite(g) || !isFinite(b)) { return color; }
		return 'rgba(' + r + ',' + g + ',' + b + ',' + (o * a).toFixed(4) + ')';
	}
	var rgba = /^rgba?\(\s*([^,]+),\s*([^,]+),\s*([^,)]+)(?:,\s*([^)]+))?\s*\)$/.exec(color);
	if (rgba) {
		var baseA = rgba[4] !== undefined ? Number(rgba[4]) : 1;
		if (!isFinite(baseA)) { baseA = 1; }
		return 'rgba(' + thejawnCanvasTrim(rgba[1]) + ',' + thejawnCanvasTrim(rgba[2]) + ','
			+ thejawnCanvasTrim(rgba[3]) + ',' + (o * baseA).toFixed(4) + ')';
	}
	return color;
}

/* ------------------------------------------------------------------ */
/* Shape helpers                                                       */
/* ------------------------------------------------------------------ */

function thejawnCanvasRoundedRectPath(x, y, w, h, rx, ry) {
	var p = new Path2D();
	var rX = Number(rx) || 0;
	var rY = Number(ry) || 0;
	if (!(rX > 0) && rY > 0) { rX = rY; }
	if (!(rY > 0) && rX > 0) { rY = rX; }
	if (!(rX > 0) || !(rY > 0)) {
		p.rect(x, y, w, h);
		return p;
	}
	if (rX > w / 2) { rX = w / 2; }
	if (rY > h / 2) { rY = h / 2; }
	p.moveTo(x + rX, y);
	p.lineTo(x + w - rX, y);
	p.quadraticCurveTo(x + w, y, x + w, y + rY);
	p.lineTo(x + w, y + h - rY);
	p.quadraticCurveTo(x + w, y + h, x + w - rX, y + h);
	p.lineTo(x + rX, y + h);
	p.quadraticCurveTo(x, y + h, x, y + h - rY);
	p.lineTo(x, y + rY);
	p.quadraticCurveTo(x, y, x + rX, y);
	p.closePath();
	return p;
}

function thejawnCanvasEllipsePath(cx, cy, rx, ry) {
	var p = new Path2D();
	if (typeof p.ellipse === 'function') {
		p.ellipse(cx, cy, rx, ry, 0, 0, Math.PI * 2);
	} else {
		var k = 0.5522847498307936;
		var ox = rx * k, oy = ry * k;
		p.moveTo(cx + rx, cy);
		p.bezierCurveTo(cx + rx, cy + oy, cx + ox, cy + ry, cx, cy + ry);
		p.bezierCurveTo(cx - ox, cy + ry, cx - rx, cy + oy, cx - rx, cy);
		p.bezierCurveTo(cx - rx, cy - oy, cx - ox, cy - ry, cx, cy - ry);
		p.bezierCurveTo(cx + ox, cy - ry, cx + rx, cy - oy, cx + rx, cy);
		p.closePath();
	}
	return p;
}

function thejawnCanvasCirclePath(cx, cy, r) {
	return thejawnCanvasEllipsePath(cx, cy, r, r);
}

function thejawnCanvasBBoxFromD(d) {
	var re = /[-+]?(?:\d*\.\d+|\d+\.?)(?:[eE][-+]?\d+)?/g;
	var minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
	var count = 0;
	var num;
	while ((num = re.exec(d))) {
		var a = Number(num[0]);
		if (!isFinite(a)) { continue; }
		if (count % 2 === 0) {
			if (a < minX) { minX = a; }
			if (a > maxX) { maxX = a; }
		} else {
			if (a < minY) { minY = a; }
			if (a > maxY) { maxY = a; }
		}
		count++;
	}
	if (!isFinite(minX) || !isFinite(minY) || count < 2) {
		return { x: 0, y: 0, w: 1, h: 1 };
	}
	return {
		x: minX,
		y: minY,
		w: (maxX - minX) || 1,
		h: (maxY - minY) || 1
	};
}

/* ------------------------------------------------------------------ */
/* Model build: styles, defs, traversal                                */
/* ------------------------------------------------------------------ */

function thejawnCanvasParseStyleAttr(el) {
	var out = {};
	if (!el || !el.getAttribute) { return out; }
	var raw = el.getAttribute('style');
	if (!raw) { return out; }
	var parts = String(raw).split(';');
	for (var i = 0; i < parts.length; i++) {
		var part = parts[i];
		var colon = part.indexOf(':');
		if (colon < 0) { continue; }
		var key = thejawnCanvasTrim(part.slice(0, colon)).toLowerCase();
		var value = thejawnCanvasTrim(part.slice(colon + 1));
		if (!key) { continue; }
		out[key] = value;
	}
	return out;
}

function thejawnCanvasStyleMap(model, el) {
	if (!el) { return {}; }
	var cached = model.cache.styles.get(el);
	if (cached) { return cached; }
	var map = thejawnCanvasParseStyleAttr(el);
	model.cache.styles.set(el, map);
	return map;
}

function thejawnCanvasOwn(el, styleMap, name) {
	if (styleMap && styleMap[name] !== undefined && styleMap[name] !== '') {
		return styleMap[name];
	}
	if (el && el.style && el.style.getPropertyValue) {
		var sv = '';
		try { sv = el.style.getPropertyValue(name); } catch (e) { sv = ''; }
		if (sv) { return sv; }
	}
	if (el && el.getAttribute) {
		var attr = el.getAttribute(name);
		if (attr !== null && attr !== '') { return attr; }
	}
	return null;
}

function thejawnCanvasDefaultStyle() {
	return {
		fill: '#000000',
		stroke: null,
		strokeWidth: 1,
		lineCap: 'butt',
		lineJoin: 'miter',
		miterLimit: 4,
		dash: null,
		dashOffset: 0,
		fillOpacity: 1,
		strokeOpacity: 1,
		fillRule: 'nonzero',
		clipRule: 'nonzero'
	};
}

function thejawnCanvasCopyStyle(style) {
	var out = {};
	for (var k in style) {
		if (Object.prototype.hasOwnProperty.call(style, k)) { out[k] = style[k]; }
	}
	return out;
}

function thejawnCanvasApplyPresentation(model, inherited, el, styleMap) {
	var next = thejawnCanvasCopyStyle(inherited);
	if (!el) { return next; }
	if (!styleMap) { styleMap = thejawnCanvasStyleMap(model, el); }
	var v;
	v = thejawnCanvasOwn(el, styleMap, 'fill');
	if (v !== null && v !== undefined && v !== 'inherit') {
		var fill = thejawnCanvasParsePaint(model, v);
		if (fill !== undefined) { next.fill = fill; }
	}
	v = thejawnCanvasOwn(el, styleMap, 'stroke');
	if (v !== null && v !== undefined && v !== 'inherit') {
		var stroke = thejawnCanvasParsePaint(model, v);
		if (stroke !== undefined) { next.stroke = stroke; }
	}
	v = thejawnCanvasOwn(el, styleMap, 'stroke-width');
	if (v !== null && v !== undefined && v !== 'inherit') {
		var sw = parseFloat(v);
		if (isFinite(sw) && sw >= 0) { next.strokeWidth = sw; }
	}
	v = thejawnCanvasOwn(el, styleMap, 'stroke-linecap');
	if (v !== null && v !== undefined && v !== 'inherit') {
		var cap = thejawnCanvasTrim(v).toLowerCase();
		if (cap === 'butt' || cap === 'round' || cap === 'square') { next.lineCap = cap; }
	}
	v = thejawnCanvasOwn(el, styleMap, 'stroke-linejoin');
	if (v !== null && v !== undefined && v !== 'inherit') {
		var join = thejawnCanvasTrim(v).toLowerCase();
		if (join === 'miter' || join === 'round' || join === 'bevel') { next.lineJoin = join; }
	}
	v = thejawnCanvasOwn(el, styleMap, 'stroke-miterlimit');
	if (v !== null && v !== undefined && v !== 'inherit') {
		var ml = Number(v);
		if (isFinite(ml) && ml > 0) { next.miterLimit = ml; }
	}
	v = thejawnCanvasOwn(el, styleMap, 'stroke-dasharray');
	if (v !== null && v !== undefined && v !== 'inherit') {
		var ds = thejawnCanvasTrim(v).toLowerCase();
		if (ds === 'none') {
			next.dash = null;
		} else {
			var pieces = ds.split(/[\s,]+/);
			var arr = [];
			for (var i = 0; i < pieces.length; i++) {
				if (!pieces[i]) { continue; }
				var dv = Number(pieces[i]);
				if (isFinite(dv) && dv >= 0) { arr.push(dv); }
			}
			next.dash = arr.length ? arr : null;
		}
	}
	v = thejawnCanvasOwn(el, styleMap, 'stroke-dashoffset');
	if (v !== null && v !== undefined && v !== 'inherit') {
		var off = Number(v);
		if (isFinite(off)) { next.dashOffset = off; }
	}
	v = thejawnCanvasOwn(el, styleMap, 'fill-opacity');
	if (v !== null && v !== undefined && v !== 'inherit') {
		var fo = Number(v);
		if (isFinite(fo)) { next.fillOpacity = thejawnCanvasClamp(fo, 0, 1); }
	}
	v = thejawnCanvasOwn(el, styleMap, 'stroke-opacity');
	if (v !== null && v !== undefined && v !== 'inherit') {
		var so = Number(v);
		if (isFinite(so)) { next.strokeOpacity = thejawnCanvasClamp(so, 0, 1); }
	}
	v = thejawnCanvasOwn(el, styleMap, 'fill-rule');
	if (v !== null && v !== undefined && v !== 'inherit') {
		next.fillRule = (thejawnCanvasTrim(v).toLowerCase() === 'evenodd') ? 'evenodd' : 'nonzero';
	}
	v = thejawnCanvasOwn(el, styleMap, 'clip-rule');
	if (v !== null && v !== undefined && v !== 'inherit') {
		next.clipRule = (thejawnCanvasTrim(v).toLowerCase() === 'evenodd') ? 'evenodd' : 'nonzero';
	}
	return next;
}

function thejawnCanvasLogicalId(model, el) {
	if (!el || !el.getAttribute) { return ''; }
	var id = el.getAttribute('id') || '';
	if (!id) { return ''; }
	var rev = model._reverseIds;
	if (rev && rev[id]) { return rev[id]; }
	var suffix = model._scopeSuffix;
	if (suffix && id.length > suffix.length && id.slice(-suffix.length) === suffix) {
		return id.slice(0, -suffix.length);
	}
	return id;
}

function thejawnCanvasResolveId(model, refId) {
	if (!refId) { return null; }
	var id = String(refId);
	var hash = id.indexOf('#');
	if (hash >= 0) { id = id.slice(hash + 1); }
	if (model._idMap[id]) { return model._idMap[id]; }
	if (model._logicalMap[id]) { return model._logicalMap[id]; }
	var suffix = model._scopeSuffix;
	if (suffix && model._idMap[id + suffix]) { return model._idMap[id + suffix]; }
	if (model._reverseIds && model._reverseIds[id] && model._idMap[model._reverseIds[id]]) {
		return model._idMap[model._reverseIds[id]];
	}
	return null;
}

function thejawnCanvasParseUrlId(raw) {
	if (!raw) { return ''; }
	var m = /url\(\s*['"]?#([^)'"\s]+)['"]?\s*\)/.exec(String(raw));
	return m ? m[1] : '';
}

function thejawnCanvasParseHref(raw) {
	if (!raw) { return ''; }
	var s = thejawnCanvasTrim(raw);
	if (!s) { return ''; }
	var m = /url\(\s*['"]?#([^)'"\s]+)['"]?\s*\)/.exec(s);
	if (m) { return m[1]; }
	if (s.charAt(0) === '#') { return s.slice(1); }
	return s;
}

function thejawnCanvasShapeFor(model, el) {
	if (!el) { return null; }
	var cached = model.cache.shapes.get(el);
	if (cached) { return cached; }
	var tag = thejawnCanvasTag(el);
	var shape = null;
	if (tag === 'path') {
		var d = el.getAttribute('d') || '';
		shape = {
			tag: 'path',
			path: new Path2D(d),
			bbox: thejawnCanvasBBoxFromD(d),
			geom: null
		};
	} else if (tag === 'ellipse') {
		var cx = Number(el.getAttribute('cx'));
		var cy = Number(el.getAttribute('cy'));
		var rx = Number(el.getAttribute('rx'));
		var ry = Number(el.getAttribute('ry'));
		if (!isFinite(cx)) { cx = 0; }
		if (!isFinite(cy)) { cy = 0; }
		if (!isFinite(rx)) { rx = 0; }
		if (!isFinite(ry)) { ry = rx; }
		shape = {
			tag: 'ellipse',
			path: thejawnCanvasEllipsePath(cx, cy, rx, ry),
			bbox: { x: cx - rx, y: cy - ry, w: rx * 2 || 1, h: ry * 2 || 1 },
			geom: { cx: cx, cy: cy, rx: rx, ry: ry }
		};
	} else if (tag === 'circle') {
		var ccx = Number(el.getAttribute('cx'));
		var ccy = Number(el.getAttribute('cy'));
		var cr = Number(el.getAttribute('r'));
		if (!isFinite(ccx)) { ccx = 0; }
		if (!isFinite(ccy)) { ccy = 0; }
		if (!isFinite(cr)) { cr = 0; }
		shape = {
			tag: 'circle',
			path: thejawnCanvasCirclePath(ccx, ccy, cr),
			bbox: { x: ccx - cr, y: ccy - cr, w: cr * 2 || 1, h: cr * 2 || 1 },
			geom: { cx: ccx, cy: ccy, r: cr }
		};
	} else if (tag === 'rect') {
		var x = Number(el.getAttribute('x'));
		var y = Number(el.getAttribute('y'));
		var w = Number(el.getAttribute('width'));
		var h = Number(el.getAttribute('height'));
		var rrx = Number(el.getAttribute('rx'));
		var rry = Number(el.getAttribute('ry'));
		if (!isFinite(x)) { x = 0; }
		if (!isFinite(y)) { y = 0; }
		if (!isFinite(w)) { w = 0; }
		if (!isFinite(h)) { h = 0; }
		if (!isFinite(rrx)) { rrx = 0; }
		if (!isFinite(rry)) { rry = 0; }
		shape = {
			tag: 'rect',
			path: thejawnCanvasRoundedRectPath(x, y, w, h, rrx, rry),
			bbox: { x: x, y: y, w: w || 1, h: h || 1 },
			geom: { x: x, y: y, width: w, height: h, rx: rrx, ry: rry }
		};
	}
	if (shape) { model.cache.shapes.set(el, shape); }
	return shape;
}

function thejawnCanvasCompileGradient(model, el) {
	if (!el) { return null; }
	var cached = model.cache.gradients.get(el);
	if (cached !== undefined) { return cached; }
	var tag = thejawnCanvasTag(el);
	var type = (tag === 'radialgradient') ? 'radial' : 'linear';
	var units = el.getAttribute('gradientUnits') || 'objectBoundingBox';
	var readCoord = function (name, def) {
		var raw = el.getAttribute(name);
		if (raw === null || raw === '') { return def; }
		raw = thejawnCanvasTrim(raw);
		var n;
		if (raw.slice(-1) === '%') {
			n = Number(raw.slice(0, -1)) / 100;
		} else {
			n = Number(raw);
		}
		return isFinite(n) ? n : def;
	};
	var grad = {
		type: type,
		userSpace: units === 'userSpaceOnUse',
		x1: 0, y1: 0, x2: 1, y2: 0,
		cx: 0.5, cy: 0.5, r: 0.5, fx: 0.5, fy: 0.5,
		stops: []
	};
	if (type === 'linear') {
		grad.x1 = readCoord('x1', 0);
		grad.y1 = readCoord('y1', 0);
		grad.x2 = readCoord('x2', 1);
		grad.y2 = readCoord('y2', 0);
	} else {
		grad.cx = readCoord('cx', 0.5);
		grad.cy = readCoord('cy', 0.5);
		grad.r = readCoord('r', 0.5);
		var hasFx = el.getAttribute('fx') !== null && el.getAttribute('fx') !== '';
		var hasFy = el.getAttribute('fy') !== null && el.getAttribute('fy') !== '';
		grad.fx = hasFx ? readCoord('fx', grad.cx) : grad.cx;
		grad.fy = hasFy ? readCoord('fy', grad.cy) : grad.cy;
	}
	var kids = el.children || el.childNodes;
	if (kids) {
		for (var i = 0; i < kids.length; i++) {
			var kid = kids[i];
			if (!kid || kid.nodeType !== 1) { continue; }
			if (thejawnCanvasTag(kid) !== 'stop') { continue; }
			var sm = thejawnCanvasStyleMap(model, kid);
			var rawOffset = thejawnCanvasOwn(kid, sm, 'offset');
			var offset = 0;
			if (rawOffset !== null && rawOffset !== undefined) {
				rawOffset = thejawnCanvasTrim(rawOffset);
				if (rawOffset.slice(-1) === '%') {
					offset = Number(rawOffset.slice(0, -1)) / 100;
				} else {
					offset = Number(rawOffset);
				}
			}
			if (!isFinite(offset)) { offset = 0; }
			offset = thejawnCanvasClamp(offset, 0, 1);
			var rawColor = thejawnCanvasOwn(kid, sm, 'stop-color');
			var color = thejawnCanvasResolveColor(model, rawColor == null ? '#000000' : rawColor) || '#000000';
			var rawOpacity = thejawnCanvasOwn(kid, sm, 'stop-opacity');
			var stopOpacity = 1;
			if (rawOpacity !== null && rawOpacity !== undefined) {
				stopOpacity = Number(rawOpacity);
				if (!isFinite(stopOpacity)) { stopOpacity = 1; }
				stopOpacity = thejawnCanvasClamp(stopOpacity, 0, 1);
			}
			grad.stops.push({ offset: offset, color: color, opacity: stopOpacity });
		}
	}
	model.cache.gradients.set(el, grad);
	return grad;
}

/* A copy of a shape path in its objectBoundingBox unit square (0..1). Used to
   fill objectBoundingBox gradients directly under a bbox transform instead of
   clipping and filling a full-bbox rectangle every frame. */
function thejawnCanvasUnitPath(shape) {
	if (!shape) { return null; }
	if (shape.unitPath) { return shape.unitPath; }
	if (typeof DOMMatrix !== 'function' || !shape.path || !shape.bbox) { return null; }
	var b = shape.bbox;
	if (!(b.w > 0) || !(b.h > 0)) { return null; }
	try {
		var p = new Path2D();
		var dm = new DOMMatrix();
		dm.a = 1 / b.w;
		dm.b = 0;
		dm.c = 0;
		dm.d = 1 / b.h;
		dm.e = -b.x / b.w;
		dm.f = -b.y / b.h;
		p.addPath(shape.path, dm);
		shape.unitPath = p;
		return p;
	} catch (e) {
		return null;
	}
}

function thejawnCanvasAddPath(combined, path, matrix) {
	if (!path) { return; }
	if (thejawnCanvasIsIdentity(matrix)) {
		combined.addPath(path);
		return;
	}
	if (typeof DOMMatrix === 'function') {
		try {
			var dm = new DOMMatrix();
			dm.a = matrix[0];
			dm.b = matrix[1];
			dm.c = matrix[2];
			dm.d = matrix[3];
			dm.e = matrix[4];
			dm.f = matrix[5];
			combined.addPath(path, dm);
			return;
		} catch (e) { /* fall through */ }
	}
	combined.addPath(path);
}

function thejawnCanvasCompileClip(model, clipEl) {
	if (!clipEl) { return null; }
	var cached = model.cache.clips.get(clipEl);
	if (cached !== undefined) { return cached; }
	var combined = new Path2D();
	var staticCount = 0;
	var mouthDynamic = false;
	var rule = 'nonzero';
	if (thejawnCanvasTrim(String(clipEl.getAttribute('clip-rule') || '')).toLowerCase() === 'evenodd') {
		rule = 'evenodd';
	}
	var baseMatrix = thejawnCanvasParseTransform(clipEl.getAttribute('transform')) || thejawnCanvasIdentity();
	var collect = function (parent, inheritedMatrix) {
		var kids = parent.children || parent.childNodes;
		if (!kids) { return; }
		for (var i = 0; i < kids.length; i++) {
			var kid = kids[i];
			if (!kid || kid.nodeType !== 1) { continue; }
			var tag = thejawnCanvasTag(kid);
			if (tag === 'defs' || tag === 'title' || tag === 'desc') { continue; }
			if (tag === 'g') {
				var gm = thejawnCanvasParseTransform(kid.getAttribute('transform'));
				collect(kid, gm ? thejawnCanvasMatMul(inheritedMatrix, gm) : inheritedMatrix);
				continue;
			}
			var kidRule = thejawnCanvasTrim(String(kid.getAttribute('clip-rule') || '')).toLowerCase();
			if (kidRule === 'evenodd') { rule = 'evenodd'; }
			var logical = thejawnCanvasLogicalId(model, kid);
			if (logical === 'thejawn-mouth-fill-clip' || (tag === 'path' && logical === 'thejawn-mouth')) {
				mouthDynamic = true;
				continue;
			}
			var target = kid;
			var localMatrix = thejawnCanvasParseTransform(kid.getAttribute('transform'));
			if (tag === 'use') {
				var href = kid.getAttribute('href');
				if (!href && kid.getAttributeNS) {
					href = kid.getAttributeNS('http://www.w3.org/1999/xlink', 'href');
				}
				if (!href) { href = kid.getAttribute('xlink:href'); }
				var targetId = thejawnCanvasParseHref(href || '');
				target = thejawnCanvasResolveId(model, targetId);
				var ux = Number(kid.getAttribute('x'));
				var uy = Number(kid.getAttribute('y'));
				if (isFinite(ux) || isFinite(uy)) {
					var um = thejawnCanvasTranslate(isFinite(ux) ? ux : 0, isFinite(uy) ? uy : 0);
					localMatrix = localMatrix ? thejawnCanvasMatMul(localMatrix, um) : um;
				}
			}
			if (!target) { continue; }
			var shape = thejawnCanvasShapeFor(model, target);
			if (!shape) { continue; }
			var m = inheritedMatrix;
			if (localMatrix) { m = thejawnCanvasMatMul(m, localMatrix); }
			thejawnCanvasAddPath(combined, shape.path, m);
			staticCount++;
		}
	};
	collect(clipEl, baseMatrix);
	var result = {
		path: staticCount ? combined : null,
		hasStatic: staticCount > 0,
		mouthDynamic: mouthDynamic,
		rule: rule
	};
	model.cache.clips.set(clipEl, result);
	return result;
}

function thejawnCanvasCompileMask(model, maskEl) {
	if (!maskEl) { return null; }
	var cached = model.cache.masks.get(maskEl);
	if (cached !== undefined) { return cached; }
	var kids = [];
	var collect = function (el) {
		var list = el.children || el.childNodes;
		if (!list) { return; }
		for (var i = 0; i < list.length; i++) {
			var kid = list[i];
			if (!kid || kid.nodeType !== 1) { continue; }
			var tag = thejawnCanvasTag(kid);
			if (tag === 'g') { collect(kid); continue; }
			if (tag === 'title' || tag === 'desc' || tag === 'defs') { continue; }
			kids.push(kid);
		}
	};
	collect(maskEl);
	var rectEl = null;
	var whiteEl = null;
	var darkEl = null;
	var mouthEl = null;
	for (var i = 0; i < kids.length; i++) {
		var kid = kids[i];
		var tag = thejawnCanvasTag(kid);
		var logical = thejawnCanvasLogicalId(model, kid);
		if (logical === 'thejawn-mouth') { mouthEl = kid; }
		var sm = thejawnCanvasStyleMap(model, kid);
		var rawFill = thejawnCanvasOwn(kid, sm, 'fill');
		var fill = thejawnCanvasTrim(String(rawFill || '')).toLowerCase();
		if (tag === 'rect') {
			if (!rectEl && (fill === '#fff' || fill === '#ffffff' || fill === 'white' || fill === '')) {
				rectEl = kid;
			}
		}
		if (fill === '#fff' || fill === '#ffffff' || fill === 'white' || fill === '#000' || fill === '#000000' || fill === 'black') {
			if (fill === '#000' || fill === '#000000' || fill === 'black') {
				if (!darkEl) { darkEl = kid; }
			} else if (!whiteEl) {
				whiteEl = kid;
			}
		}
	}
	var result = null;
	if (mouthEl || (rectEl && darkEl)) {
		var rectPath = null;
		if (rectEl) {
			var rs = thejawnCanvasShapeFor(model, rectEl);
			rectPath = rs ? rs.path : null;
		}
		if (!rectPath) {
			var mx = Number(maskEl.getAttribute('x'));
			var my = Number(maskEl.getAttribute('y'));
			var mw = Number(maskEl.getAttribute('width'));
			var mh = Number(maskEl.getAttribute('height'));
			if (!isFinite(mx)) { mx = 0; }
			if (!isFinite(my)) { my = 0; }
			if (!isFinite(mw) || mw <= 0) { mw = 200; }
			if (!isFinite(mh) || mh <= 0) { mh = 240; }
			rectPath = thejawnCanvasRoundedRectPath(mx, my, mw, mh, 0, 0);
		}
		if (mouthEl) {
			result = { cutout: true, mouthDynamic: true, rectPath: rectPath };
		} else {
			var darkShape = thejawnCanvasShapeFor(model, darkEl);
			var combined = new Path2D();
			combined.addPath(rectPath);
			if (darkShape) { combined.addPath(darkShape.path); }
			result = { cutout: true, mouthDynamic: false, cutPath: combined };
		}
	} else {
		/* Unknown mask: use its light shapes as a clip. */
		var clip = new Path2D();
		var any = false;
		for (var w = 0; w < kids.length; w++) {
			var wk = kids[w];
			if (wk === darkEl) { continue; }
			var ws = thejawnCanvasShapeFor(model, wk);
			if (ws) {
				thejawnCanvasAddPath(clip, ws.path, thejawnCanvasParseTransform(wk.getAttribute('transform')));
				any = true;
			}
		}
		result = { cutout: false, clipPath: any ? clip : null };
	}
	model.cache.masks.set(maskEl, result);
	return result;
}

function thejawnCanvasReadMotion(el) {
	var data = {};
	if (el && el.attributes) {
		for (var i = 0; i < el.attributes.length; i++) {
			var attr = el.attributes[i];
			if (attr && attr.name && attr.name.indexOf('data-') === 0) {
				data[attr.name] = attr.value;
			}
		}
	}
	var base = el.getAttribute('data-motion-base');
	if (base === null) { base = el.getAttribute('transform') || ''; }
	var baseMatrix = thejawnCanvasParseTransform(base);
	var gesture = data['data-gesture'] || '';
	var pivotRaw = String(data['data-pivot'] || '100 120').replace(/^\s+|\s+$/g, '').split(/\s+/);
	var px = Number(pivotRaw[0]);
	var py = Number(pivotRaw[1]);
	if (!isFinite(px)) { px = 100; }
	if (!isFinite(py)) { py = 120; }
	var swing = Number(data['data-swing']);
	if (!isFinite(swing)) { swing = 6; }
	var speed = Number(data['data-speed']);
	if (!isFinite(speed) || speed <= 0) { speed = 1; }
	var phase = Number(data['data-phase']);
	if (!isFinite(phase)) { phase = 0; }
	var spin = Number(data['data-spin']);
	if (!isFinite(spin)) { spin = 3; }
	var defPeriod = (gesture === 'twitch') ? 6 : 7;
	var defLength = (gesture === 'twitch') ? 0.35 : 0.8;
	var period = Number(data['data-period']);
	if (!isFinite(period) || period <= 0) { period = defPeriod; }
	var length = Number(data['data-length']);
	if (!isFinite(length) || length <= 0) { length = defLength; }
	var reach = Number(data['data-reach']);
	if (!isFinite(reach)) { reach = 24; }
	var angle = Number(data['data-angle']);
	if (!isFinite(angle)) { angle = 0; }
	return {
		data: data,
		base: base,
		baseMatrix: baseMatrix || thejawnCanvasIdentity(),
		gesture: gesture,
		px: px,
		py: py,
		swing: swing,
		speed: speed,
		phase: phase,
		spin: spin,
		period: period,
		length: length,
		reach: reach,
		angle: angle
	};
}

/* --- image layers -------------------------------------------------------
   A raster character (style "raster") draws its art as SVG <image> layers.
   They compile to image nodes beside the path shapes, so every existing rule
   still applies: groups, outfit/accessory/weather visibility, data-motion,
   transforms, clips, masks and opacity. The paint step blits the bitmap into
   the layer's x/y/width/height box (the SVG default stretch for an image with
   both dimensions given). Bitmaps load asynchronously and are cached by src
   across models; a load that finishes after the first frame asks each model
   that uses it to repaint through model.onImageReady. */
function thejawnCanvasImageSrc(href) {
	var src = (href == null ? '' : String(href)).replace(/^\s+|\s+$/g, '');
	if (!src) { return ''; }
	if (/^(?:data:|blob:|https?:|file:|\/)/i.test(src)) { return src; }
	try {
		if (typeof document !== 'undefined' && document.baseURI && typeof URL === 'function') {
			return new URL(src, document.baseURI).href;
		}
	} catch (e) { /* keep the authored src */ }
	return src;
}

function thejawnCanvasImageEntry(src) {
	if (!src) { return null; }
	var cache = null;
	try {
		if (typeof window !== 'undefined') {
			cache = window.__thejawnCanvasImages || (window.__thejawnCanvasImages = {});
		}
	} catch (e) { cache = null; }
	if (!cache) { return { src: src, img: null, state: 'error' }; }
	if (cache[src]) { return cache[src]; }
	var entry = cache[src] = { src: src, img: null, state: 'idle' };
	try {
		if (typeof Image === 'function') {
			var img = new Image();
			img.onload = function () { entry.state = 'ready'; thejawnCanvasImageReady(entry); };
			img.onerror = function () { entry.state = 'error'; };
			img.src = src;
			entry.img = img;
			entry.state = 'loading';
		} else { entry.state = 'error'; }
	} catch (e) { entry.state = 'error'; }
	return entry;
}

function thejawnCanvasImageWatch(model, src) {
	if (!model || !src) { return; }
	if (!model._images) { model._images = {}; }
	if (model._images[src]) { return; }
	model._images[src] = true;
	if (typeof window === 'undefined') { return; }
	try {
		var models = window.__thejawnCanvasImageModels || (window.__thejawnCanvasImageModels = []);
		if (models.indexOf(model) < 0) { models.push(model); }
	} catch (e) { /* a host without a global registry just paints on the next frame */ }
}

function thejawnCanvasImageReady(entry) {
	if (!entry || typeof window === 'undefined') { return; }
	var models = window.__thejawnCanvasImageModels || [];
	for (var i = models.length - 1; i >= 0; i--) {
		var m = models[i];
		if (!m || (m.svg && m.svg.isConnected === false)) { models.splice(i, 1); continue; }
		if (m._images && m._images[entry.src] && typeof m.onImageReady === 'function') {
			try { m.onImageReady(entry.src, entry.state); } catch (e) { /* repaint is best-effort */ }
		}
	}
}

function thejawnCanvasCompileElement(model, el, inherited) {
	var tag = thejawnCanvasTag(el);
	if (!tag) { return null; }
	var styleMap = thejawnCanvasStyleMap(model, el);
	var logical = thejawnCanvasLogicalId(model, el);
	var isGroup = (tag === 'g' || tag === 'svg' || tag === 'a' || tag === 'switch');
	var isShape = (tag === 'path' || tag === 'ellipse' || tag === 'circle' || tag === 'rect' || tag === 'use' || tag === 'image');

	if (!isGroup && !isShape) {
		/* Unknown container: traverse as a group if it has element children. */
		if (el.children && el.children.length) { isGroup = true; } else { return null; }
	}

	var node = {
		el: el,
		tag: tag,
		id: logical,
		type: isGroup ? 'g' : 'shape',
		display: true,
		opacity: 1,
		transform: null,
		clip: null,
		maskDef: null,
		cutout: null,
		cutoutPath: null,
		maskClip: null,
		role: THEJAWN_CANVAS_ROLES[logical] || '',
		outfitName: null,
		accessoryName: null,
		motion: null,
		shape: null,
		path: null,
		bbox: null,
		geom: null,
		style: null,
		childInherited: null,
		children: null,
		arm: null,
		browSide: null,
		inherited: inherited
	};

	var display = thejawnCanvasOwn(el, styleMap, 'display');
	if (display !== null && thejawnCanvasTrim(String(display)).toLowerCase() === 'none') {
		node.display = false;
	}
	var opRaw = thejawnCanvasOwn(el, styleMap, 'opacity');
	if (opRaw !== null && opRaw !== undefined) {
		var op = Number(opRaw);
		if (isFinite(op)) { node.opacity = thejawnCanvasClamp(op, 0, 1); }
	}
	if (tag === 'g' && el.getAttribute('data-outfit') !== null) {
		node.outfitName = el.getAttribute('data-outfit');
	}
	if (el.getAttribute('data-accessory') !== null) {
		node.accessoryName = el.getAttribute('data-accessory');
	}
	if (el.getAttribute('data-motion') !== null) {
		node.motion = thejawnCanvasReadMotion(el);
	}
	/* Raster eye layers carry their own anchors: the iris travel at gaze +-1
	   and how far the lid layer slides to close. */
	if (el.getAttribute('data-gaze-range') !== null) {
		var gazeRaw = (el.getAttribute('data-gaze-range') || '').replace(/^\s+|\s+$/g, '').split(/\s+/);
		var grx = Number(gazeRaw[0]);
		var gry = Number(gazeRaw[1]);
		if (isFinite(grx) && isFinite(gry)) { node.gazeRange = [grx, gry]; }
	}
	if (el.getAttribute('data-lid-travel') !== null) {
		var lidTravelRaw = Number(el.getAttribute('data-lid-travel'));
		if (isFinite(lidTravelRaw) && lidTravelRaw > 0) { node.lidTravel = lidTravelRaw; }
	}

	var transformRaw = thejawnCanvasOwn(el, styleMap, 'transform');
	node.transform = thejawnCanvasParseTransform(transformRaw);

	var clipRaw = thejawnCanvasOwn(el, styleMap, 'clip-path');
	if (clipRaw) {
		var clipId = thejawnCanvasParseUrlId(clipRaw);
		if (clipId) {
			var clipEl = thejawnCanvasResolveId(model, clipId);
			if (clipEl) { node.clip = thejawnCanvasCompileClip(model, clipEl); }
		}
	}
	var maskRaw = thejawnCanvasOwn(el, styleMap, 'mask');
	if (maskRaw) {
		var maskId = thejawnCanvasParseUrlId(maskRaw);
		if (maskId) {
			var maskEl = thejawnCanvasResolveId(model, maskId);
			if (maskEl) {
				var maskDef = thejawnCanvasCompileMask(model, maskEl);
				node.maskDef = maskDef;
				if (maskDef) {
					if (maskDef.cutout) {
						if (maskDef.mouthDynamic) { node.cutout = maskDef; }
						else { node.cutoutPath = maskDef.cutPath; }
					} else if (maskDef.clipPath) {
						node.maskClip = maskDef.clipPath;
					}
				}
			}
		}
	}

	if (isShape) {
		var eff = thejawnCanvasApplyPresentation(model, inherited, el, styleMap);
		if (tag === 'image') {
			var ihref = el.getAttribute('href');
			if (!ihref && el.getAttributeNS) {
				ihref = el.getAttributeNS('http://www.w3.org/1999/xlink', 'href');
			}
			if (!ihref) { ihref = el.getAttribute('xlink:href'); }
			var isrc = thejawnCanvasImageSrc(ihref || '');
			var ix = Number(el.getAttribute('x'));
			var iy = Number(el.getAttribute('y'));
			var iw = Number(el.getAttribute('width'));
			var ih = Number(el.getAttribute('height'));
			if (!isFinite(ix)) { ix = 0; }
			if (!isFinite(iy)) { iy = 0; }
			if (!isFinite(iw)) { iw = 0; }
			if (!isFinite(ih)) { ih = 0; }
			node.type = 'image';
			node.image = {
				src: isrc,
				entry: thejawnCanvasImageEntry(isrc),
				x: ix, y: iy, w: iw, h: ih
			};
			node.style = eff;
			node.childInherited = eff;
			thejawnCanvasImageWatch(model, isrc);
			model._nodeByEl.set(el, node);
			return node;
		}
		if (tag === 'use') {
			var href = el.getAttribute('href');
			if (!href && el.getAttributeNS) {
				href = el.getAttributeNS('http://www.w3.org/1999/xlink', 'href');
			}
			if (!href) { href = el.getAttribute('xlink:href'); }
			var targetId = thejawnCanvasParseHref(href || '');
			var target = thejawnCanvasResolveId(model, targetId);
			if (!target) { return null; }
			var refStyleMap = thejawnCanvasStyleMap(model, target);
			eff = thejawnCanvasApplyPresentation(model, eff, target, refStyleMap);
			var shape = thejawnCanvasShapeFor(model, target);
			if (!shape) { return null; }
			node.shape = shape;
			node.path = shape.path;
			node.bbox = shape.bbox;
			node.geom = shape.geom;
			var ux = Number(el.getAttribute('x'));
			var uy = Number(el.getAttribute('y'));
			if (isFinite(ux) || isFinite(uy)) {
				var um = thejawnCanvasTranslate(isFinite(ux) ? ux : 0, isFinite(uy) ? uy : 0);
				node.transform = node.transform ? thejawnCanvasMatMul(node.transform, um) : um;
			}
		} else {
			var ownShape = thejawnCanvasShapeFor(model, el);
			if (!ownShape) { return null; }
			node.shape = ownShape;
			node.path = ownShape.path;
			node.bbox = ownShape.bbox;
			node.geom = ownShape.geom;
		}
		node.style = eff;
		node.childInherited = eff;
		if (logical === 'thejawn-brow-left' || logical === 'thejawn-brow-right') {
			node.browSide = (logical === 'thejawn-brow-left') ? 'left' : 'right';
		}
	} else {
		var groupStyle = thejawnCanvasApplyPresentation(model, inherited, el, styleMap);
		node.style = groupStyle;
		node.childInherited = groupStyle;
		if (node.role === 'weather') {
			/* Weather children are injected and swapped at runtime; compile lazily. */
			node.children = [];
		} else {
			node.children = thejawnCanvasCompileChildren(model, el, groupStyle);
		}
	}

	if (logical === 'thejawn-arms' && el.getAttribute('data-arm-mode') === 'raster') {
		node.armRaster = true;
	}
	if (logical === 'thejawn-arm-left' || logical === 'thejawn-arm-right') {
		var side = (logical === 'thejawn-arm-left') ? 'left' : 'right';
		var pivotRaw = (el.getAttribute('data-arm-pivot') || (side === 'left' ? '58 166' : '142 166'))
			.replace(/^\s+|\s+$/g, '').split(/\s+/);
		var apx = Number(pivotRaw[0]);
		var apy = Number(pivotRaw[1]);
		if (!isFinite(apx)) { apx = side === 'left' ? 58 : 142; }
		if (!isFinite(apy)) { apy = 166; }
		var aopen = Number(el.getAttribute('data-arm-open'));
		if (!isFinite(aopen) || aopen <= 0) { aopen = 145; }
		node.arm = {
			side: side,
			dir: side === 'left' ? 1 : -1,
			px: apx,
			py: apy,
			open: aopen
		};
	}

	if (node.role === 'rig') {
		/* The rig's authored transform is overwritten per frame. */
		if (node.motion) { /* unusual; keep motion */ }
	}
	if (node.role === 'arms' || node.role === 'warm' || node.role === 'cool' ||
		node.role === 'browLeft' || node.role === 'browRight' ||
		node.role === 'lidLeft' || node.role === 'lidRight' ||
		node.role === 'pupilLeft' || node.role === 'pupilRight') {
		node.transform = null;
	}
	if (node.role === 'lidLeft' || node.role === 'lidRight') {
		/* The template authors translate(0 -34); the paint overrides it. */
		node.transform = null;
	}

	model._nodeByEl.set(el, node);
	return node;
}

function thejawnCanvasCompileChildren(model, parent, inherited) {
	var out = [];
	if (!parent) { return out; }
	var kids = parent.childNodes;
	if (!kids) { return out; }
	for (var i = 0; i < kids.length; i++) {
		var kid = kids[i];
		if (!kid || kid.nodeType !== 1) { continue; }
		var tag = thejawnCanvasTag(kid);
		if (tag === 'defs' || tag === 'clippath' || tag === 'mask' ||
			tag === 'lineargradient' || tag === 'radialgradient' ||
			tag === 'pattern' || tag === 'symbol' || tag === 'filter' ||
			tag === 'title' || tag === 'desc' || tag === 'metadata' || tag === 'stop') {
			continue;
		}
		var node = thejawnCanvasCompileElement(model, kid, inherited);
		if (node) { out.push(node); }
	}
	return out;
}

function thejawnCanvasCollectVars(svg) {
	var vars = {};
	if (!svg) { return vars; }
	var styleAttr = (svg.getAttribute && svg.getAttribute('style')) || '';
	if (styleAttr) {
		var parts = String(styleAttr).split(';');
		for (var i = 0; i < parts.length; i++) {
			var piece = parts[i];
			var colon = piece.indexOf(':');
			if (colon < 0) { continue; }
			var key = thejawnCanvasTrim(piece.slice(0, colon));
			if (key.indexOf('--') !== 0) { continue; }
			vars[key] = thejawnCanvasTrim(piece.slice(colon + 1));
		}
	}
	var names = ['--thejawn-yellow', '--thejawn-ink', '--thejawn-white',
		'--thejawn-body', '--thejawn-skin', '--accent', '--line'];
	for (var n = 0; n < names.length; n++) {
		var name = names[n];
		var value = '';
		try {
			if (typeof getComputedStyle === 'function') {
				value = getComputedStyle(svg).getPropertyValue(name) || '';
			}
		} catch (e) { value = ''; }
		if (!value && svg.style && svg.style.getPropertyValue) {
			value = svg.style.getPropertyValue(name) || '';
		}
		value = thejawnCanvasTrim(value);
		if (value) { vars[name] = value; }
	}
	return vars;
}

function thejawnCanvasCollectParts(model) {
	var parts = { byId: {} };
	for (var id in THEJAWN_CANVAS_PART_KEYS) {
		if (!Object.prototype.hasOwnProperty.call(THEJAWN_CANVAS_PART_KEYS, id)) { continue; }
		var key = THEJAWN_CANVAS_PART_KEYS[id];
		var el = model._logicalMap[id];
		if (!el) { continue; }
		var node = model._nodeByEl.get(el);
		var part = node || { el: el, id: id };
		parts[key] = part;
		parts.byId[id] = part;
	}
	if (parts.mouth && parts.mouth.el) {
		parts.mouth.cx = model.mouthCx;
		parts.mouth.cy = model.mouthCy;
	}
	return parts;
}

function thejawnCanvasBuild(svg) {
	if (!svg || !svg.getAttribute || !svg.childNodes) { return null; }
	if (typeof Path2D !== 'function') { return null; }

	var model = {
		svg: svg,
		vars: thejawnCanvasCollectVars(svg),
		parts: null,
		hasWeather: false,
		mouthCx: 96,
		mouthCy: 172,
		roots: null,
		weatherCache: null,
		_mouthD: null,
		_mouthPath: null,
		_idMap: {},
		_logicalMap: {},
		_reverseIds: {},
		_scopeSuffix: svg.__thejawnScope ? ('-' + svg.__thejawnScope) : '',
		_nodeByEl: thejawnCanvasMap(),
		cache: {
			styles: thejawnCanvasMap(),
			shapes: thejawnCanvasMap(),
			gradients: thejawnCanvasMap(),
			clips: thejawnCanvasMap(),
			masks: thejawnCanvasMap()
		}
	};
	if (svg.__thejawnIds) {
		for (var logical in svg.__thejawnIds) {
			if (Object.prototype.hasOwnProperty.call(svg.__thejawnIds, logical)) {
				model._reverseIds[svg.__thejawnIds[logical]] = logical;
			}
		}
	}

	/* Index every element id in the SVG (including defs). */
	var all = svg.querySelectorAll ? svg.querySelectorAll('*') : [];
	for (var i = 0; i < all.length; i++) {
		var el = all[i];
		var id = el.getAttribute ? (el.getAttribute('id') || '') : '';
		if (!id) { continue; }
		if (!model._idMap[id]) { model._idMap[id] = el; }
		var logicalId = thejawnCanvasLogicalId(model, el);
		if (logicalId && !model._logicalMap[logicalId]) { model._logicalMap[logicalId] = el; }
	}

	var mouthEl = model._logicalMap['thejawn-mouth'] || null;
	var cx = 96, cy = 172;
	if (mouthEl) {
		cx = Number(mouthEl.getAttribute('data-cx'));
		cy = Number(mouthEl.getAttribute('data-cy'));
	}
	if (!isFinite(cx)) { cx = 96; }
	if (!isFinite(cy)) { cy = 172; }
	model.mouthCx = cx;
	model.mouthCy = cy;
	/* A raster mouth may scale the lens to its painted mouth (data-mouth-sx /
	   data-mouth-sy on #thejawn-mouth); the vector rig keeps 1 x 1. */
	model.mouthSx = mouthEl ? Number(mouthEl.getAttribute('data-mouth-sx')) : 1;
	model.mouthSy = mouthEl ? Number(mouthEl.getAttribute('data-mouth-sy')) : 1;
	if (!(model.mouthSx > 0)) { model.mouthSx = 1; }
	if (!(model.mouthSy > 0)) { model.mouthSy = 1; }

	model.fnMouth = (typeof thejawnFaceMouthPath === 'function') ? thejawnFaceMouthPath : thejawnCanvasMouthPath;
	model.fnAngle = (typeof thejawnFaceMotionAngle === 'function') ? thejawnFaceMotionAngle : thejawnCanvasMotionAngle;
	model.fnPulse = (typeof thejawnFaceMotionPulse === 'function') ? thejawnFaceMotionPulse : thejawnCanvasMotionPulse;

	var rootStyle = thejawnCanvasApplyPresentation(model, thejawnCanvasDefaultStyle(), svg, thejawnCanvasStyleMap(model, svg));
	model.roots = thejawnCanvasCompileChildren(model, svg, rootStyle);
	model.parts = thejawnCanvasCollectParts(model);
	model.hasWeather = !!(model.parts.weather && model.parts.weather.el);
	return model;
}

function thejawnCanvasInvalidate(model) {
	if (!model) { return; }
	/* If the rig markup was swapped out from under the model, rebuild the
	   compiled model in place against the same <svg>; otherwise just drop the
	   runtime caches. */
	var rig = model.parts && model.parts.rig;
	if (rig && rig.el && model.svg && model.svg.contains && !model.svg.contains(rig.el)) {
		var fresh = thejawnCanvasBuild(model.svg);
		if (fresh) {
			for (var key in fresh) {
				if (Object.prototype.hasOwnProperty.call(fresh, key)) { model[key] = fresh[key]; }
			}
			return;
		}
	}
	model.weatherCache = null;
	model._mouthD = null;
	model._mouthPath = null;
}

/* ------------------------------------------------------------------ */
/* Weather sync (lazy, only when the weather kind changes or markup is new) */
/* ------------------------------------------------------------------ */

function thejawnCanvasSyncWeather(model, kind) {
	var wnode = model.parts && model.parts.weather;
	if (!wnode || !kind) { return []; }
	var layer = wnode.el;
	if (!layer) { return []; }
	var attr = layer.getAttribute('data-weather') || layer.getAttribute('data-weather-kind') || '';
	var hasChild = !!(layer.firstElementChild || layer.firstChild);
	if (typeof thejawnWeatherPaint === 'function') {
		if (attr !== kind || !hasChild) {
			if (!hasChild && layer.removeAttribute) {
				try {
					layer.removeAttribute('data-weather');
					layer.removeAttribute('data-weather-key');
				} catch (e) { /* ignore */ }
			}
			try { thejawnWeatherPaint(model.svg, kind); } catch (e) { /* keep going with existing markup */ }
		}
	} else if (typeof thejawnWeatherMarkup === 'function' && (attr !== kind || !hasChild)) {
		try {
			var accent = (typeof thejawnWeatherColor === 'function')
				? thejawnWeatherColor(model.svg, '--accent', model.vars['--accent'] || '#2a7fa0')
				: (model.vars['--accent'] || '#2a7fa0');
			var ink = (typeof thejawnWeatherColor === 'function')
				? thejawnWeatherColor(model.svg, '--thejawn-ink', model.vars['--thejawn-ink'] || '#141414')
				: (model.vars['--thejawn-ink'] || '#141414');
			var white = (typeof thejawnWeatherColor === 'function')
				? thejawnWeatherColor(model.svg, '--thejawn-white', model.vars['--thejawn-white'] || '#ffffff')
				: (model.vars['--thejawn-white'] || '#ffffff');
			var nudge = Number(layer.getAttribute('data-weather-coat-nudge')) || 0;
			layer.innerHTML = thejawnWeatherMarkup(kind, accent, ink, white, nudge);
			layer.setAttribute('data-weather', kind);
		} catch (e) { /* ignore */ }
	}
	attr = layer.getAttribute('data-weather') || layer.getAttribute('data-weather-kind') || '';
	var first = layer.firstElementChild || layer.firstChild || null;
	var count = layer.childNodes ? layer.childNodes.length : 0;
	var wkey = kind + '|' + attr + '|' + (layer.getAttribute('data-weather-key') || '');
	var cache = model.weatherCache;
	if (cache && cache.kind === kind && cache.first === first && cache.count === count && cache.wkey === wkey) {
		return cache.children;
	}
	var inherited = wnode.childInherited || thejawnCanvasDefaultStyle();
	var children = thejawnCanvasCompileChildren(model, layer, inherited);
	model.weatherCache = {
		kind: kind,
		first: first,
		count: count,
		wkey: wkey,
		children: children
	};
	return children;
}

/* ------------------------------------------------------------------ */
/* Painting                                                            */
/* ------------------------------------------------------------------ */

function thejawnCanvasMakeGradient(ctx, grad) {
	if (!grad || !grad.stops || !grad.stops.length) { return null; }
	var g;
	if (grad.type === 'radial') {
		var r = grad.r;
		if (!(r > 0)) { return null; }
		g = ctx.createRadialGradient(grad.fx, grad.fy, 0, grad.cx, grad.cy, r);
	} else {
		g = ctx.createLinearGradient(grad.x1, grad.y1, grad.x2, grad.y2);
	}
	for (var i = 0; i < grad.stops.length; i++) {
		var stop = grad.stops[i];
		var color = thejawnCanvasColorWithOpacity(stop.color, stop.opacity);
		try { g.addColorStop(stop.offset, color); } catch (e) { /* ignore invalid stop */ }
	}
	return g;
}

function thejawnCanvasDrawFillStroke(ctx, node, path, bbox, useGradientBBox) {
	var style = node.style;
	if (!style) { return; }
	var rule = style.fillRule || 'nonzero';
	var fill = style.fill;
	if (fill) {
		var fo = (style.fillOpacity == null) ? 1 : style.fillOpacity;
		if (typeof fill === 'string') {
			if (fo !== 1) {
				ctx.save();
				ctx.globalAlpha *= fo;
				ctx.fillStyle = fill;
				if (path) { ctx.fill(path, rule); } else { ctx.fill(rule); }
				ctx.restore();
			} else {
				ctx.fillStyle = fill;
				if (path) { ctx.fill(path, rule); } else { ctx.fill(rule); }
			}
		} else if (fill.gradient) {
			var grad = fill.gradient;
			if (grad.userSpace) {
				var ug = thejawnCanvasMakeGradient(ctx, grad);
				if (ug) {
					if (fo !== 1) {
						ctx.save();
						ctx.globalAlpha *= fo;
						ctx.fillStyle = ug;
						if (path) { ctx.fill(path, rule); } else { ctx.fill(rule); }
						ctx.restore();
					} else {
						ctx.fillStyle = ug;
						if (path) { ctx.fill(path, rule); } else { ctx.fill(rule); }
					}
				}
			} else if (bbox && bbox.w > 0 && bbox.h > 0) {
				var unitPath = node.shape ? thejawnCanvasUnitPath(node.shape) : null;
				ctx.save();
				if (fo !== 1) { ctx.globalAlpha *= fo; }
				if (unitPath) {
					ctx.transform(bbox.w, 0, 0, bbox.h, bbox.x, bbox.y);
					var ugrad = thejawnCanvasMakeGradient(ctx, grad);
					if (ugrad) {
						ctx.fillStyle = ugrad;
						ctx.fill(unitPath, rule);
					}
				} else if (path) {
					ctx.clip(path, rule);
					ctx.transform(bbox.w, 0, 0, bbox.h, bbox.x, bbox.y);
					var g = thejawnCanvasMakeGradient(ctx, grad);
					if (g) {
						ctx.fillStyle = g;
						ctx.fillRect(0, 0, 1, 1);
					}
				} else {
					ctx.clip(rule);
					ctx.transform(bbox.w, 0, 0, bbox.h, bbox.x, bbox.y);
					var cg2 = thejawnCanvasMakeGradient(ctx, grad);
					if (cg2) {
						ctx.fillStyle = cg2;
						ctx.fillRect(0, 0, 1, 1);
					}
				}
				ctx.restore();
			}
		}
	}
	var stroke = style.stroke;
	if (stroke && style.strokeWidth > 0) {
		var strokeStyle = stroke;
		if (typeof strokeStyle !== 'string') {
			if (strokeStyle && strokeStyle.gradient && strokeStyle.gradient.stops && strokeStyle.gradient.stops.length) {
				var s0 = strokeStyle.gradient.stops[0];
				strokeStyle = thejawnCanvasColorWithOpacity(s0.color, s0.opacity);
			} else {
				strokeStyle = '#000000';
			}
		}
		var so = (style.strokeOpacity == null) ? 1 : style.strokeOpacity;
		var needRestore = false;
		if (so !== 1) {
			ctx.save();
			ctx.globalAlpha *= so;
			needRestore = true;
		}
		ctx.strokeStyle = strokeStyle;
		ctx.lineWidth = style.strokeWidth;
		ctx.lineCap = style.lineCap || 'butt';
		ctx.lineJoin = style.lineJoin || 'miter';
		ctx.miterLimit = style.miterLimit || 4;
		var hasDash = !!(style.dash && style.dash.length);
		if (hasDash) {
			ctx.setLineDash(style.dash);
			ctx.lineDashOffset = style.dashOffset || 0;
		}
		if (path) { ctx.stroke(path); } else { ctx.stroke(); }
		if (hasDash) {
			ctx.setLineDash([]);
			ctx.lineDashOffset = 0;
		}
		if (needRestore) { ctx.restore(); }
	}
}

function thejawnCanvasDrawNodes(ctx, nodes, model, state) {
	if (!nodes) { return; }
	for (var i = 0; i < nodes.length; i++) {
		thejawnCanvasDrawNode(ctx, nodes[i], model, state);
	}
}

function thejawnCanvasMotionMatrix(motion, model, state) {
	/* Returns { matrix, opacity } where opacity is null to keep the node's own. */
	var base = motion.baseMatrix;
	if (state.reduced) {
		if (motion.gesture === 'tongue') {
			return { matrix: base, opacity: 0 };
		}
		return { matrix: base, opacity: null };
	}
	var angle = model.fnAngle(state.seconds, motion.swing, motion.speed * state.speed, motion.phase, state.energy);
	var gesture = motion.gesture;
	var dyn;
	var opacity = null;
	if (gesture === 'spin') {
		dyn = thejawnCanvasRotateAt((state.seconds * motion.spin) % 360, motion.px, motion.py);
	} else if (gesture === 'pulse') {
		var pulse = 1 + 0.045 * Math.sin(2 * Math.PI * 0.5 * state.seconds + motion.phase * 2 * Math.PI);
		var m = thejawnCanvasMatMul(
			thejawnCanvasMatMul(thejawnCanvasTranslate(motion.px, motion.py), thejawnCanvasScale(pulse, pulse)),
			thejawnCanvasTranslate(-motion.px, -motion.py)
		);
		dyn = thejawnCanvasMatMul(m, thejawnCanvasRotateAt(angle, motion.px, motion.py));
	} else if (gesture === 'tongue') {
		var envelope = model.fnPulse(state.seconds, motion.period, motion.length, motion.phase);
		var rad = motion.angle * Math.PI / 180;
		var dx = motion.reach * envelope * Math.cos(rad);
		var dy = motion.reach * envelope * Math.sin(rad);
		dyn = thejawnCanvasMatMul(
			thejawnCanvasTranslate(dx, dy),
			thejawnCanvasRotateAt(angle, motion.px, motion.py)
		);
		opacity = envelope > 0.02 ? 1 : 0;
	} else if (gesture === 'twitch') {
		var twitch = model.fnPulse(state.seconds, motion.period, motion.length, motion.phase);
		dyn = thejawnCanvasRotateAt(angle + motion.swing * 0.8 * twitch, motion.px, motion.py);
	} else {
		dyn = thejawnCanvasRotateAt(angle, motion.px, motion.py);
	}
	var matrix = (base && !thejawnCanvasIsIdentity(base))
		? thejawnCanvasMatMul(base, dyn)
		: dyn;
	return { matrix: matrix, opacity: opacity };
}

/* SVG group `opacity` is composited as a unit: overlapping children must not
   show through one another. Canvas has no group alpha, so a partially
   transparent group is painted once into a scratch canvas at full alpha and
   then blitted with the group opacity. Only groups that actually need it
   (the arms at 0 < arms < 1) take this path. The caller's transform and
   ancestor clip survive: the scratch copies the current transform and the
   final drawImage is still clipped by the destination context. */
function thejawnCanvasCompositeGroup(ctx, node, model, state, opacity, matrix) {
	var doc = model.svg && model.svg.ownerDocument;
	var main = ctx && ctx.canvas;
	if (!doc || !doc.createElement || !main || typeof ctx.getTransform !== 'function') { return false; }
	var tr = ctx.getTransform();
	var scratch = model._compositeCanvas;
	if (!scratch) { scratch = model._compositeCanvas = doc.createElement('canvas'); }
	if (scratch.width !== main.width || scratch.height !== main.height) {
		scratch.width = main.width;
		scratch.height = main.height;
	}
	var sctx = scratch.getContext ? scratch.getContext('2d') : null;
	if (!sctx) { return false; }
	sctx.setTransform(1, 0, 0, 1, 0, 0);
	sctx.globalAlpha = 1;
	sctx.globalCompositeOperation = 'source-over';
	sctx.clearRect(0, 0, scratch.width, scratch.height);
	sctx.setTransform(tr.a, tr.b, tr.c, tr.d, tr.e, tr.f);
	if (matrix && !thejawnCanvasIsIdentity(matrix)) { thejawnCanvasApplyMatrix(sctx, matrix); }
	thejawnCanvasDrawNodes(sctx, node.children, model, state);
	ctx.save();
	ctx.setTransform(1, 0, 0, 1, 0, 0);
	ctx.globalAlpha *= opacity;
	ctx.drawImage(scratch, 0, 0);
	ctx.restore();
	return true;
}

function thejawnCanvasDrawNode(ctx, node, model, state) {
	if (!node) { return; }

	/* Visibility. Outfit/accessory/weather groups are owned by the frame state,
	   mirroring thejawnFaceApply's show/hide writes. */
	var visible;
	if (node.outfitName !== null) {
		visible = !state.weather && node.outfitName === state.outfit;
	} else if (node.accessoryName !== null) {
		visible = !state.weather && state.accessories.indexOf(node.accessoryName) >= 0;
	} else if (node.role === 'weather') {
		visible = !!state.weather;
	} else {
		visible = node.display !== false;
	}
	if (!visible) { return; }

	var role = node.role;
	var opacity = node.opacity;
	var matrix = node.transform;
	var motionMatrix = null;
	var motionOpacity = null;
	var dynamicEllipseRy = 0;
	var dynamicCircleR = 0;
	var isDynamicEllipse = false;
	var isDynamicCircle = false;
	var useMouthPath = false;

	if (role === 'rig') {
		matrix = state.rigMatrix;
	} else if (role === 'arms') {
		if (node.armRaster) {
			/* Painted arm layers stay visible at rest; only the arm acts
			   raise them (the rotate is on armLeft/armRight). */
			opacity = 1;
			matrix = thejawnCanvasTranslate(0, -5 * state.arms);
		} else {
			if (!(state.arms > 0)) { return; }
			opacity = state.arms;
			matrix = thejawnCanvasTranslate(0, -5 * state.arms);
		}
	} else if (role === 'armLeft' || role === 'armRight') {
		if (!node.arm) { return; }
		var armAngle = node.arm.dir * node.arm.open * state.arms + node.arm.dir * state.armWave * 22;
		matrix = thejawnCanvasRotateAt(armAngle, node.arm.px, node.arm.py);
	} else if (role === 'pupilLeft' || role === 'pupilRight') {
		/* A raster eye carries its own gaze range (data-gaze-range); the
		   vector pupil keeps the original +-5 units. */
		var gazeRange = node.gazeRange || [5, 5];
		matrix = thejawnCanvasTranslate(state.gazeX * gazeRange[0], state.gazeY * gazeRange[1]);
	} else if (role === 'lidLeft' || role === 'lidRight') {
		/* data-lid-travel is how far the lid layer slides to close (default
		   34, the vector lid rect). It rests one full travel above the eye. */
		var lidTravel = node.lidTravel || 34;
		var lidShift = -lidTravel + (state.lidDroop * 0.4 + state.lidBlink) * lidTravel
			+ Math.max(0, state.gazeY || 0) * lidTravel * 0.5;
		matrix = thejawnCanvasTranslate(0, lidShift);
	} else if (role === 'browLeft') {
		matrix = state.browLeftMatrix;
		opacity = state.browOpacity;
	} else if (role === 'browRight') {
		matrix = state.browRightMatrix;
		opacity = state.browOpacity;
	} else if (role === 'warm') {
		opacity = state.warmOpacity;
		if (!(opacity > 0)) { return; }
	} else if (role === 'cool') {
		opacity = state.coolOpacity;
		if (!(opacity > 0)) { return; }
	} else if (role === 'scleraLeft' || role === 'scleraRight' ||
		role === 'scleraOutlineLeft' || role === 'scleraOutlineRight') {
		isDynamicEllipse = true;
		dynamicEllipseRy = state.scleraRy;
	} else if (role === 'pupilDotLeft' || role === 'pupilDotRight') {
		isDynamicCircle = true;
		dynamicCircleR = state.pupilR;
	} else if (role === 'mouthFill' || role === 'mouthRim') {
		useMouthPath = true;
	}

	if (node.motion) {
		var mot = thejawnCanvasMotionMatrix(node.motion, model, state);
		motionMatrix = mot.matrix;
		motionOpacity = mot.opacity;
		if (motionOpacity !== null) { opacity = motionOpacity; }
		matrix = motionMatrix;
	}

	if (opacity !== 1) {
		if (!(opacity > 0)) { return; }
	}

	if (node.type === 'g' && role === 'arms' && opacity > 0 && opacity < 1 &&
		node.children && node.children.length &&
		!node.clip && !node.cutout && !node.cutoutPath && !node.maskClip) {
		if (thejawnCanvasCompositeGroup(ctx, node, model, state, opacity, matrix)) { return; }
	}

	var needsSave = (opacity !== 1) || node.clip || node.cutout || node.cutoutPath ||
		node.maskClip || !thejawnCanvasIsIdentity(matrix);
	var saved = false;
	var ensureSave = function () {
		if (!saved) { ctx.save(); saved = true; }
	};
	if (needsSave) { ensureSave(); }

	if (!thejawnCanvasIsIdentity(matrix)) {
		thejawnCanvasApplyMatrix(ctx, matrix);
	}
	if (node.clip) {
		if (node.clip.mouthDynamic) {
			ctx.clip(state.mouthPath, node.clip.rule || 'nonzero');
		} else if (node.clip.path) {
			ctx.clip(node.clip.path, node.clip.rule || 'nonzero');
		}
	}
	if (node.cutout) {
		if (!state.mouthCutPath) {
			var cut = new Path2D();
			cut.addPath(node.cutout.rectPath);
			cut.addPath(state.mouthPath);
			state.mouthCutPath = cut;
		}
		ctx.clip(state.mouthCutPath, 'evenodd');
	}
	if (node.cutoutPath) {
		ctx.clip(node.cutoutPath, 'evenodd');
	}
	if (node.maskClip) {
		ctx.clip(node.maskClip, 'nonzero');
	}
	if (opacity !== 1) {
		ctx.globalAlpha *= opacity;
	}

	if (node.type === 'image') {
		var bitmap = node.image && node.image.entry;
		if (bitmap && bitmap.state === 'ready' && bitmap.img && node.image.w > 0 && node.image.h > 0) {
			var hadQuality = ctx.imageSmoothingQuality !== undefined;
			var prevQuality = ctx.imageSmoothingQuality;
			if (hadQuality) { ctx.imageSmoothingQuality = 'high'; }
			try { ctx.drawImage(bitmap.img, node.image.x, node.image.y, node.image.w, node.image.h); }
			catch (e) { /* a bitmap that cannot decode yet is skipped this frame */ }
			if (hadQuality) { ctx.imageSmoothingQuality = prevQuality; }
		}
	} else if (node.type === 'shape') {
		if (useMouthPath) {
			thejawnCanvasDrawFillStroke(ctx, node, state.mouthPath, null, false);
		} else if (isDynamicEllipse) {
			var eg = node.geom;
			if (eg) {
				ctx.beginPath();
				ctx.ellipse(eg.cx, eg.cy, eg.rx, dynamicEllipseRy, 0, 0, Math.PI * 2);
				thejawnCanvasDrawFillStroke(ctx, node, null, { x: eg.cx - eg.rx, y: eg.cy - dynamicEllipseRy, w: eg.rx * 2, h: dynamicEllipseRy * 2 }, false);
			}
		} else if (isDynamicCircle) {
			var cg = node.geom;
			if (cg) {
				ctx.beginPath();
				ctx.arc(cg.cx, cg.cy, dynamicCircleR, 0, Math.PI * 2);
				thejawnCanvasDrawFillStroke(ctx, node, null, { x: cg.cx - dynamicCircleR, y: cg.cy - dynamicCircleR, w: dynamicCircleR * 2, h: dynamicCircleR * 2 }, false);
			}
		} else if (node.path) {
			thejawnCanvasDrawFillStroke(ctx, node, node.path, node.bbox, false);
		}
	} else {
		if (role === 'weather') {
			thejawnCanvasDrawNodes(ctx, state.weatherChildren, model, state);
		} else {
			thejawnCanvasDrawNodes(ctx, node.children, model, state);
		}
	}

	if (saved) { ctx.restore(); }
}

function thejawnCanvasPaint(ctx, model, params, opts) {
	if (!ctx || !model || !params) { return; }
	opts = opts || {};

	var tilt = Number(params.tilt) || 0;
	var bob = Number(params.bob) || 0;
	var sway = Number(params.sway) || 0;
	var breath = Number(params.breath) || 0;
	var rigScale = 1 + breath * 0.012;
	var lookDown = params.gaze ? thejawnCanvasClamp(Number(params.gaze.y) || 0, 0, 1) : 0;

	var rigMatrix = thejawnCanvasMatMul(
		thejawnCanvasMatMul(
			thejawnCanvasMatMul(
				thejawnCanvasMatMul(
					thejawnCanvasTranslate(0, bob + lookDown * 1.6),
					thejawnCanvasTranslate(100, 140)
				),
				thejawnCanvasRotate(tilt + sway)
			),
			thejawnCanvasScale(rigScale, rigScale)
		),
		thejawnCanvasTranslate(-100, -140)
	);

	var mouthD = model.fnMouth(model.mouthCx, model.mouthCy,
		params.mouthAperture, params.mouthCurve, params.mouthClose,
		model.mouthSx || 1, model.mouthSy || 1);
	if (mouthD !== model._mouthD || !model._mouthPath) {
		model._mouthD = mouthD;
		model._mouthPath = new Path2D(mouthD);
	}
	var mouthPath = model._mouthPath;

	var gazeX = params.gaze ? params.gaze.x : 0;
	var gazeY = params.gaze ? params.gaze.y : 0;
	if (opts.gaze) {
		var gx = Number(opts.gaze.x);
		var gy = Number(opts.gaze.y);
		if (isFinite(gx)) { gazeX = thejawnCanvasClamp(gx, -1, 1); }
		if (isFinite(gy)) { gazeY = thejawnCanvasClamp(gy, -1, 1); }
	}
	var pupilR = 4.5 * (Number(params.pupil) || 1);
	var lidY = -34 + (Number(params.lidDroop) || 0) * 14 + (Number(params.blink) || 0) * 34;
	var narrow = thejawnCanvasClamp(Number(params.eyeNarrow) || 0, 0, 1);
	var scleraRy = 11 * (1 - 0.42 * narrow);
	var wink = Number(params.wink) || 0;
	var furrow = thejawnCanvasClamp(Number(params.browFurrow) || 0, 0, 1);
	var valence = Number(params.valence) || 0;
	var browRaise = Number(params.browRaise) || 0;

	var leftBase = (wink === 1) ? 0 : lidY;
	var rightBase = (wink === 2) ? 0 : lidY;
	if (gazeY > 0) {
		leftBase += gazeY * 18;
		rightBase += gazeY * 18;
	}

	var browLift = -browRaise * 5 + furrow * 3;
	var browAngleLeft = (valence * 5 + furrow * 14);
	var browAngleRight = -(valence * 5 + furrow * 14);
	var browLeftMatrix = thejawnCanvasMatMul(
		thejawnCanvasTranslate(0, browLift),
		thejawnCanvasRotateAt(browAngleLeft, 86, 88)
	);
	var browRightMatrix = thejawnCanvasMatMul(
		thejawnCanvasTranslate(0, browLift),
		thejawnCanvasRotateAt(browAngleRight, 104, 88)
	);

	var arms = thejawnCanvasClamp(Number(params.arms) || 0, 0, 1);
	var armWave = Number(params.armWave) || 0;

	var outfit = opts.outfit || params.outfit || 'doctor';
	var weather = thejawnCanvasWeatherKind();
	if (!model.hasWeather) { weather = ''; }
	var weatherChildren = [];
	if (weather) {
		weatherChildren = thejawnCanvasSyncWeather(model, weather);
	}
	var visibleOutfit = weather ? '' : outfit;

	var accessories = weather ? [] : (opts.accessories || params.accessories || []);
	if (!weather && (!accessories || !accessories.length)) {
		accessories = thejawnCanvasAccessoriesFor(model.svg, outfit);
	}
	if (!accessories) { accessories = []; }

	var motionSeconds = Number(params.seconds);
	if (!isFinite(motionSeconds)) { motionSeconds = 0; }
	var motionEnergy = Number(params.motionEnergy);
	if (!isFinite(motionEnergy)) { motionEnergy = 1; }
	var motionSpeed = Number(params.motionSpeed);
	if (!isFinite(motionSpeed) || motionSpeed <= 0) { motionSpeed = 1; }

	var temp = Number(params.colorTemperature) || 0;
	var warmOpacity = temp > 0 ? temp * 0.16 : 0;
	var coolOpacity = temp < 0 ? -temp * 0.16 : 0;

	var state = {
		rigMatrix: rigMatrix,
		mouthPath: mouthPath,
		mouthCutPath: null,
		pupilMatrix: thejawnCanvasTranslate(gazeX * 5, gazeY * 5),
		gazeX: gazeX,
		gazeY: gazeY,
		lidBlink: Number(params.blink) || 0,
		lidDroop: Number(params.lidDroop) || 0,
		pupilR: pupilR,
		scleraRy: scleraRy,
		lidLeftY: leftBase,
		lidRightY: rightBase,
		browLeftMatrix: browLeftMatrix,
		browRightMatrix: browRightMatrix,
		browOpacity: 0.5 + 0.5 * browRaise,
		arms: arms,
		armWave: armWave,
		outfit: visibleOutfit,
		weather: weather || '',
		accessories: accessories,
		weatherChildren: weatherChildren,
		seconds: motionSeconds,
		energy: motionEnergy,
		speed: motionSpeed,
		reduced: !!params.reducedMotion,
		warmOpacity: warmOpacity,
		coolOpacity: coolOpacity
	};

	thejawnCanvasDrawNodes(ctx, model.roots, model, state);
}

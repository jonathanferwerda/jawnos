/* Canvas2D backend for the Health body figure.

   The parametric figure is still built as SVG markup in health.js: the SVG
   stays the layout anchor, the source of truth for the geometry and the
   transparent hit ellipses on top. When Path2D and a 2D context are present
   this module paints the art group of that SVG onto the sibling canvas
   (#health_body_canvas), hides the SVG art with .health_canvas_on and leaves
   the hit group alone, so hover, clicks and double-clicks behave exactly as
   before. Without a context or a buildable canvas the SVG art stays visible.

   The drawing reads each mounted node and its computed paint style, so the
   CSS classes in templates/apps/health.html.ep stay the one style sheet for
   both paths. Glows pulse on the canvas like the CSS healthPulse animation
   (and rest at the same reduced-motion pose). */

function healthCanvasAvailable() {
	if (typeof document === 'undefined' || typeof Path2D !== 'function') { return false; }
	try {
		var c = document.createElement('canvas');
		return !!(c.getContext && c.getContext('2d'));
	} catch (e) { return false; }
}

function healthCanvasPrefersReducedMotion() {
	try {
		return !!(typeof window !== 'undefined' && window.matchMedia
			&& window.matchMedia('(prefers-reduced-motion: reduce)').matches);
	} catch (e) { return false; }
}

function healthCanvasCanvasFor(svg) {
	if (!svg || !svg.parentNode) { return null; }
	var prev = svg.previousElementSibling;
	var canvas = null;
	if (prev && prev.classList && prev.classList.contains('health_body_canvas')) {
		canvas = prev;
	} else {
		canvas = svg.parentNode.querySelector
			? svg.parentNode.querySelector(':scope > .health_body_canvas')
			: null;
	}
	if (!canvas) {
		canvas = svg.ownerDocument.createElement('canvas');
		canvas.id = 'health_body_canvas';
		canvas.className = 'health_body_canvas';
		canvas.setAttribute('aria-hidden', 'true');
		svg.parentNode.insertBefore(canvas, svg);
	}
	return canvas;
}

function healthCanvasAttach(svg) {
	if (!svg || !svg.ownerDocument) { return null; }
	if (svg.__healthCanvas && svg.__healthCanvas.canvas
		&& svg.__healthCanvas.canvas.parentNode) {
		return svg.__healthCanvas;
	}
	var canvas = healthCanvasCanvasFor(svg);
	if (!canvas) { return null; }
	var ctx = null;
	try { ctx = canvas.getContext('2d'); } catch (e) { ctx = null; }
	if (!ctx) { return null; }
	var box = {
		svg: svg, canvas: canvas, ctx: ctx, raf: 0,
		width: 0, height: 0, sx: 1, sy: 1, ox: 0, oy: 0, scale: 1, dpr: 1,
		viewW: 220, viewH: 460, glowStd: 7, hasGlow: false,
		reducedMotion: healthCanvasPrefersReducedMotion()
	};
	svg.__healthCanvas = box;
	if (typeof ResizeObserver === 'function') {
		try {
			box.observer = new ResizeObserver(function() {
				if (svg.__healthCanvas === box && svg.classList
					&& svg.classList.contains('health_canvas_on')) {
					healthCanvasDraw(svg, box, (typeof performance !== 'undefined' ? performance.now() : Date.now()));
				}
			});
			box.observer.observe(svg);
		} catch (e) { box.observer = null; }
	}
	return box;
}

function healthCanvasViewBox(svg) {
	var vb = svg && svg.viewBox && svg.viewBox.baseVal;
	if (vb && vb.width > 0 && vb.height > 0) {
		return { x: vb.x, y: vb.y, w: vb.width, h: vb.height };
	}
	var raw = (svg && svg.getAttribute) ? (svg.getAttribute('viewBox') || '') : '';
	var parts = raw.replace(/^\s+|\s+$/g, '').split(/[\s,]+/).map(Number);
	if (parts.length === 4 && parts[2] > 0 && parts[3] > 0) {
		return { x: parts[0], y: parts[1], w: parts[2], h: parts[3] };
	}
	return { x: 0, y: 0, w: 220, h: 460 };
}

function healthCanvasMeasure(svg, box) {
	var vb = healthCanvasViewBox(svg);
	box.viewW = vb.w;
	box.viewH = vb.h;
	var rect = null;
	try { rect = svg.getBoundingClientRect(); } catch (e) { rect = null; }
	var cssW = rect && rect.width ? rect.width : (svg.clientWidth || 220);
	var cssH = rect && rect.height ? rect.height : (svg.clientHeight || 460);
	var dpr = (typeof window !== 'undefined' && window.devicePixelRatio) ? window.devicePixelRatio : 1;
	if (!(dpr > 0)) { dpr = 1; }
	if (dpr > 2) { dpr = 2; }
	var bw = Math.max(1, Math.round(cssW * dpr));
	var bh = Math.max(1, Math.round(cssH * dpr));
	if (box.canvas.width !== bw) { box.canvas.width = bw; }
	if (box.canvas.height !== bh) { box.canvas.height = bh; }
	var scale = Math.min(cssW / vb.w, cssH / vb.h);
	if (!(scale > 0)) { scale = 1; }
	var ox = (cssW - vb.w * scale) / 2;
	var oy = (cssH - vb.h * scale) / 2;
	box.width = cssW; box.height = cssH;
	box.dpr = dpr;
	box.scale = scale;
	box.sx = dpr * scale;
	box.sy = dpr * scale;
	box.ox = dpr * (ox - vb.x * scale);
	box.oy = dpr * (oy - vb.y * scale);
}

function healthCanvasNumber(value, fallback) {
	var n = parseFloat(value);
	return isNaN(n) ? (fallback || 0) : n;
}

function healthCanvasPoints(text) {
	var nums = String(text || '').match(/[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?/g) || [];
	var out = [];
	for (var i = 0; i + 1 < nums.length; i += 2) {
		out.push([parseFloat(nums[i]), parseFloat(nums[i + 1])]);
	}
	return out;
}

function healthCanvasRoundRect(p, x, y, w, h, rx, ry) {
	rx = Math.max(0, Math.min(rx, w / 2));
	ry = Math.max(0, Math.min(ry, h / 2));
	p.moveTo(x + rx, y);
	p.lineTo(x + w - rx, y);
	if (rx > 0 || ry > 0) { p.quadraticCurveTo(x + w, y, x + w, y + ry); }
	p.lineTo(x + w, y + h - ry);
	if (rx > 0 || ry > 0) { p.quadraticCurveTo(x + w, y + h, x + w - rx, y + h); }
	p.lineTo(x + rx, y + h);
	if (rx > 0 || ry > 0) { p.quadraticCurveTo(x, y + h, x, y + h - ry); }
	p.lineTo(x, y + ry);
	if (rx > 0 || ry > 0) { p.quadraticCurveTo(x, y, x + rx, y); }
	p.closePath();
}

function healthCanvasPathFor(tag, node) {
	if (tag === 'path') {
		var d = node.getAttribute('d') || '';
		if (!d) { return null; }
		try { return new Path2D(d); } catch (e) { return null; }
	}
	var p = new Path2D();
	if (tag === 'rect') {
		var x = healthCanvasNumber(node.getAttribute('x'), 0);
		var y = healthCanvasNumber(node.getAttribute('y'), 0);
		var w = healthCanvasNumber(node.getAttribute('width'), 0);
		var h = healthCanvasNumber(node.getAttribute('height'), 0);
		var rx = node.getAttribute('rx');
		var ry = node.getAttribute('ry');
		if (rx === null && ry !== null) { rx = ry; }
		if (ry === null && rx !== null) { ry = rx; }
		healthCanvasRoundRect(p, x, y, w, h, healthCanvasNumber(rx, 0), healthCanvasNumber(ry, 0));
		return p;
	}
	if (tag === 'circle') {
		var cr = healthCanvasNumber(node.getAttribute('r'), 0);
		if (!(cr > 0)) { return null; }
		p.arc(healthCanvasNumber(node.getAttribute('cx'), 0),
			healthCanvasNumber(node.getAttribute('cy'), 0), cr, 0, Math.PI * 2);
		return p;
	}
	if (tag === 'ellipse') {
		var erx = healthCanvasNumber(node.getAttribute('rx'), 0);
		var ery = healthCanvasNumber(node.getAttribute('ry'), 0);
		if (!(erx > 0) || !(ery > 0)) { return null; }
		p.ellipse(healthCanvasNumber(node.getAttribute('cx'), 0),
			healthCanvasNumber(node.getAttribute('cy'), 0), erx, ery, 0, 0, Math.PI * 2);
		return p;
	}
	if (tag === 'line') {
		p.moveTo(healthCanvasNumber(node.getAttribute('x1'), 0), healthCanvasNumber(node.getAttribute('y1'), 0));
		p.lineTo(healthCanvasNumber(node.getAttribute('x2'), 0), healthCanvasNumber(node.getAttribute('y2'), 0));
		return p;
	}
	if (tag === 'polyline' || tag === 'polygon') {
		var pts = healthCanvasPoints(node.getAttribute('points'));
		if (!pts.length) { return null; }
		p.moveTo(pts[0][0], pts[0][1]);
		for (var i = 1; i < pts.length; i++) { p.lineTo(pts[i][0], pts[i][1]); }
		if (tag === 'polygon') { p.closePath(); }
		return p;
	}
	return null;
}

function healthCanvasSetPaint(ctx, style, mode, box) {
	if (mode === 'fill') {
		ctx.fillStyle = style.fill;
	} else {
		ctx.strokeStyle = style.stroke;
		ctx.lineWidth = style.strokeWidth;
		ctx.lineCap = style.lineCap;
		ctx.lineJoin = style.lineJoin;
		ctx.miterLimit = style.miterLimit;
		if (style.dash.length) {
			try { ctx.setLineDash(style.dash); ctx.lineDashOffset = style.dashOffset; } catch (e) {}
		}
	}
}

function healthCanvasHasFill(fill) {
	return !!fill && fill !== 'none' && fill !== 'transparent'
		&& fill !== 'rgba(0, 0, 0, 0)' && fill !== 'rgba(0,0,0,0)';
}

function healthCanvasHasStroke(stroke, width) {
	return !!stroke && stroke !== 'none' && stroke !== 'transparent' && width > 0;
}

function healthCanvasDrawShape(ctx, box, tag, node, cs) {
	if (tag === 'text') {
		var txt = node.textContent || '';
		if (!txt.replace(/^\s+|\s+$/g, '')) { return; }
		var fill = cs.fill;
		if (!healthCanvasHasFill(fill)) { return; }
		ctx.save();
		ctx.globalAlpha *= healthCanvasNumber(cs.opacity, 1) * healthCanvasNumber(cs.fillOpacity, 1);
		ctx.fillStyle = fill;
		var fs = healthCanvasNumber(cs.fontSize, 9);
		var fw = cs.fontWeight || 'normal';
		var ff = cs.fontFamily || 'sans-serif';
		ctx.font = fw + ' ' + fs + 'px ' + ff;
		var anchor = cs.textAnchor || 'start';
		ctx.textAlign = anchor === 'middle' ? 'center' : (anchor === 'end' ? 'right' : 'left');
		ctx.textBaseline = 'alphabetic';
		ctx.fillText(txt, healthCanvasNumber(node.getAttribute('x'), 0),
			healthCanvasNumber(node.getAttribute('y'), 0));
		ctx.restore();
		return;
	}
	var path = healthCanvasPathFor(tag, node);
	if (!path) { return; }
	var isGlow = !!(node.classList && node.classList.contains('health_glow'));
	var opacity = isGlow ? 1 : healthCanvasNumber(cs.opacity, 1);
	var fillOpacity = healthCanvasNumber(cs.fillOpacity, 1);
	var strokeOpacity = healthCanvasNumber(cs.strokeOpacity, 1);
	if (isGlow) {
		var wave = 0;
		if (!box.reducedMotion) {
			var now = box.now || 0;
			var phase = (now % 2600) / 2600;
			wave = 0.5 - 0.5 * Math.cos(phase * Math.PI * 2);
		}
		opacity *= 0.45 + 0.45 * wave;
	}
	var style = {
		fill: cs.fill,
		stroke: cs.stroke,
		strokeWidth: healthCanvasNumber(cs.strokeWidth, 1),
		lineCap: cs.strokeLinecap || 'butt',
		lineJoin: cs.strokeLinejoin || 'miter',
		miterLimit: healthCanvasNumber(cs.strokeMiterlimit, 4),
		dash: [], dashOffset: healthCanvasNumber(cs.strokeDashoffset, 0),
		fillRule: cs.fillRule || 'nonzero'
	};
	var dashRaw = cs.strokeDasharray || '';
	if (dashRaw && dashRaw !== 'none') {
		var dn = dashRaw.match(/[-+]?(?:\d+\.?\d*|\.\d+)/g) || [];
		for (var di = 0; di < dn.length; di++) { style.dash.push(parseFloat(dn[di])); }
	}
	var filterAttr = node.getAttribute('filter') || '';
	var blurPx = 0;
	if (isGlow && /url\(/.test(filterAttr)) {
		blurPx = box.glowStd * box.scale * box.dpr;
	}
	ctx.save();
	if (isGlow && wave > 0) {
		var cx = healthCanvasNumber(node.getAttribute('cx'), 0);
		var cy = healthCanvasNumber(node.getAttribute('cy'), 0);
		var sc = 1 + 0.18 * wave;
		ctx.translate(cx, cy);
		ctx.scale(sc, sc);
		ctx.translate(-cx, -cy);
	}
	if (healthCanvasHasFill(style.fill)) {
		ctx.globalAlpha = opacity * fillOpacity;
		ctx.filter = blurPx > 0 ? ('blur(' + blurPx.toFixed(2) + 'px)') : 'none';
		healthCanvasSetPaint(ctx, style, 'fill', box);
		if (style.fillRule === 'evenodd') { ctx.fill(path, 'evenodd'); }
		else { ctx.fill(path); }
		ctx.filter = 'none';
	}
	if (healthCanvasHasStroke(style.stroke, style.strokeWidth)) {
		ctx.globalAlpha = opacity * strokeOpacity;
		ctx.filter = 'none';
		healthCanvasSetPaint(ctx, style, 'stroke', box);
		try { ctx.stroke(path); } catch (e) {}
	}
	ctx.restore();
}

function healthCanvasPaintNode(ctx, box, node) {
	if (!node || node.nodeType !== 1) { return; }
	var tag = node.tagName ? node.tagName.toLowerCase() : '';
	if (!tag || tag === 'defs' || tag === 'filter' || tag === 'fegaussianblur'
		|| tag === 'clippath' || tag === 'lineargradient' || tag === 'radialgradient'
		|| tag === 'stop' || tag === 'mask' || tag === 'image') { return; }
	if (node.classList && (node.classList.contains('health_hits')
		|| node.classList.contains('health_hit'))) { return; }
	if (tag === 'g' || tag === 'svg') {
		var children = node.children;
		for (var i = 0; i < children.length; i++) { healthCanvasPaintNode(ctx, box, children[i]); }
		return;
	}
	var cs;
	try { cs = getComputedStyle(node); } catch (e) { return; }
	if (!cs || cs.display === 'none') { return; }
	healthCanvasDrawShape(ctx, box, tag, node, cs);
}

function healthCanvasGlowStd(svg) {
	try {
		var f = svg.querySelector('#health_blur feGaussianBlur');
		if (f) {
			var raw = f.getAttribute('stdDeviation') || '';
			var nums = raw.match(/[-+]?(?:\d+\.?\d*|\.\d+)/g) || [];
			if (nums.length) { return parseFloat(nums[0]) || 7; }
		}
	} catch (e) {}
	return 7;
}

function healthCanvasDraw(svg, box, now) {
	if (!box || !box.ctx) { return; }
	box.now = now || 0;
	healthCanvasMeasure(svg, box);
	box.glowStd = healthCanvasGlowStd(svg);
	box.reducedMotion = healthCanvasPrefersReducedMotion();
	var art = null;
	try { art = svg.querySelector('.health_art'); } catch (e) { art = null; }
	box.hasGlow = !!(art && art.querySelector && art.querySelector('.health_glow'));
	var ctx = box.ctx;
	ctx.save();
	ctx.setTransform(1, 0, 0, 1, 0, 0);
	ctx.clearRect(0, 0, box.canvas.width, box.canvas.height);
	ctx.restore();
	if (!art) { return; }
	ctx.save();
	ctx.setTransform(box.sx, 0, 0, box.sy, box.ox, box.oy);
	ctx.lineCap = 'butt';
	ctx.lineJoin = 'miter';
	ctx.miterLimit = 4;
	ctx.globalAlpha = 1;
	healthCanvasPaintNode(ctx, box, art);
	ctx.restore();
}

function healthCanvasLoop(svg, box) {
	if (!box || box.raf) { return; }
	if (!box.hasGlow || box.reducedMotion) { return; }
	var step = function(t) {
		box.raf = 0;
		if (!svg || svg.__healthCanvas !== box) { return; }
		if (!svg.parentNode || (svg.ownerDocument && svg.ownerDocument.body
			&& !svg.ownerDocument.body.contains(svg))) { return; }
		healthCanvasDraw(svg, box, t);
		if (box.hasGlow && !box.reducedMotion) {
			box.raf = requestAnimationFrame(step);
		}
	};
	box.raf = requestAnimationFrame(step);
}

/* Pointer gaze for the cartoon eyes. The iris, pupil and glints carry
   data-gaze / data-base-cx / data-base-cy (and their travel ranges); moving
   them is just rewriting cx/cy, which both the SVG fallback and the canvas
   traversal read. The aim is stored on the svg so a redraw from a feeling or
   a front/back switch keeps the eyes where the pointer was. */
function healthCanvasClamp(n, lo, hi) {
	return n < lo ? lo : (n > hi ? hi : n);
}

function healthCanvasApplyGaze(svg, gx, gy) {
	if (!svg || !svg.querySelectorAll) { return 0; }
	gx = healthCanvasClamp(Number(gx) || 0, -1, 1);
	gy = healthCanvasClamp(Number(gy) || 0, -1, 1);
	var nodes;
	try { nodes = svg.querySelectorAll('[data-gaze]'); } catch (e) { return 0; }
	var moved = 0;
	for (var i = 0; i < nodes.length; i++) {
		var node = nodes[i];
		if (!node || !node.getAttribute) { continue; }
		var bx = healthCanvasNumber(node.getAttribute('data-base-cx'), 0);
		var by = healthCanvasNumber(node.getAttribute('data-base-cy'), 0);
		var tx = healthCanvasNumber(node.getAttribute('data-gaze-range-x'), 1.7);
		var ty = healthCanvasNumber(node.getAttribute('data-gaze-range-y'), 2.0);
		var nx = Math.round((bx + gx * tx) * 1000) / 1000;
		var ny = Math.round((by + gy * ty) * 1000) / 1000;
		if (node.setAttribute) {
			node.setAttribute('cx', String(nx));
			node.setAttribute('cy', String(ny));
		}
		moved++;
	}
	return moved;
}

function healthCanvasGazeSet(svg, gx, gy) {
	if (!svg) { return false; }
	gx = healthCanvasClamp(Number(gx) || 0, -1, 1);
	gy = healthCanvasClamp(Number(gy) || 0, -1, 1);
	svg.__healthBodyGaze = { x: gx, y: gy };
	var moved = healthCanvasApplyGaze(svg, gx, gy);
	var box = svg.__healthCanvas;
	if (box && box.ctx && svg.classList && svg.classList.contains('health_canvas_on')) {
		healthCanvasDraw(svg, box, (typeof performance !== 'undefined' ? performance.now() : Date.now()));
	}
	return moved > 0;
}

function healthCanvasAim(svg, px, py) {
	if (!svg || typeof window === 'undefined') { return false; }
	var rect = null;
	try { rect = svg.getBoundingClientRect ? svg.getBoundingClientRect() : null; } catch (e) { rect = null; }
	if (!rect || !(rect.width > 0) || !(rect.height > 0)) { return false; }
	var vb = healthCanvasViewBox(svg);
	var scale = Math.min(rect.width / vb.w, rect.height / vb.h);
	if (!(scale > 0)) { scale = 1; }
	var left = rect.left + (rect.width - vb.w * scale) / 2;
	var top = rect.top + (rect.height - vb.h * scale) / 2;
	// Anchor on the first gaze dot (the left eye), mapped through the viewBox.
	// That keeps the same aim working for the whole body and for the zoomed
	// head and eye close-ups, which centre their eyes differently.
	var ax = left + (0.5 * vb.w - vb.x) * scale;
	var ay = top + (0.35 * vb.h - vb.y) * scale;
	var node = null;
	try { node = svg.querySelector ? svg.querySelector('[data-gaze]') : null; } catch (e) { node = null; }
	if (node && node.getAttribute) {
		var rawX = node.getAttribute('data-base-cx');
		var rawY = node.getAttribute('data-base-cy');
		var bx = parseFloat(rawX);
		var by = parseFloat(rawY);
		if (rawX !== null && rawY !== null && isFinite(bx) && isFinite(by)) {
			ax = left + (bx - vb.x) * scale;
			ay = top + (by - vb.y) * scale;
		}
	}
	var renderedW = vb.w * scale;
	var renderedH = vb.h * scale;
	var spanX = Math.max(90, Math.min(renderedW * 0.9, 360));
	var spanY = Math.max(70, Math.min(renderedH * 0.65, 320));
	var gx = healthCanvasClamp(((Number(px) || ax) - ax) / spanX * 1.4, -1, 1);
	var gy = healthCanvasClamp(((Number(py) || ay) - ay) / spanY * 1.4, -1, 1);
	return healthCanvasGazeSet(svg, gx, gy);
}

function healthCanvasGazeReset(svg) {
	return healthCanvasGazeSet(svg, 0, 0);
}

function healthCanvasPaint(svg, now) {
	if (!svg) { return false; }
	// Re-apply the last pointer aim to freshly rendered markup even when the
	// canvas is absent and the SVG fallback owns the paint.
	if (svg.__healthBodyGaze && typeof svg.querySelectorAll === 'function') {
		healthCanvasApplyGaze(svg, svg.__healthBodyGaze.x, svg.__healthBodyGaze.y);
	}
	if (!healthCanvasAvailable()) { return false; }
	if (!svg.parentNode || !svg.ownerDocument) { return false; }
	var box = healthCanvasAttach(svg);
	if (!box) { return false; }
	if (svg.classList) { svg.classList.add('health_canvas_on'); }
	healthCanvasDraw(svg, box, (now !== undefined && now !== null) ? now
		: ((typeof performance !== 'undefined' ? performance.now() : Date.now())));
	if (box.raf && (!box.hasGlow || box.reducedMotion)) {
		try { cancelAnimationFrame(box.raf); } catch (e) {}
		box.raf = 0;
	}
	if (box.hasGlow && !box.reducedMotion) { healthCanvasLoop(svg, box); }
	return true;
}

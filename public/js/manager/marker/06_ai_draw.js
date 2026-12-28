// ---- the AI's drawing plan: the text-model path -------------------------
// A chat model answers a drawing request with a JSON plan of Marker toolkit
// operations (the verbs in subs::marker_ai_toolkit). This part plays the plan
// back with Marker's own brushes, one operation at a time and progressively,
// so the person watches the picture being drawn. Every operation snapshots the
// pixels it is about to touch before it draws, so Ctrl+Z steps back through
// the AI's operations one at a time; Stop ends the playback where it stands.
// Coordinates are relative to the target rectangle (the selection or the whole
// sheet) and are translated into document space here.

var markerAgentPlayback = null;

function markerAgentIsPlaying() {
	return !!markerAgentPlayback;
}

function markerAgentColour(value) {
	return (typeof value === 'string' && value.length) ? value : '#000000';
}

function markerAgentPoint(rect, pair) {
	return { x: rect.x + pair[0], y: rect.y + pair[1] };
}

// A detached SVG path is the browser's own path parser: it tells us how long an
// SVG path is and where a point at a distance lies, which is how a path op is
// drawn a little at a time.
function markerAgentPathElement(d) {
	if (!d) { return null; }
	var holder = document.getElementById('marker_agent_svg_measure');
	if (!holder) {
		holder = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
		holder.setAttribute('id', 'marker_agent_svg_measure');
		holder.setAttribute('width', '0');
		holder.setAttribute('height', '0');
		holder.setAttribute('aria-hidden', 'true');
		holder.style.position = 'absolute';
		holder.style.left = '-9999px';
		holder.style.top = '-9999px';
		holder.style.width = '0';
		holder.style.height = '0';
		holder.style.overflow = 'hidden';
		if (document.body) { document.body.appendChild(holder); }
	}
	var path = holder.firstChild;
	if (!path) {
		path = document.createElementNS('http://www.w3.org/2000/svg', 'path');
		holder.appendChild(path);
	}
	path.setAttribute('d', d);
	return path;
}

function markerAgentPathLength(d) {
	var path = markerAgentPathElement(d);
	if (!path || typeof path.getTotalLength !== 'function') { return 0; }
	var len = 0;
	try { len = path.getTotalLength(); } catch (e) { len = 0; }
	return (isFinite(len) && len > 0) ? len : 0;
}

function markerAgentPathSamples(d, step) {
	var path = markerAgentPathElement(d);
	var out = [];
	if (!path || typeof path.getTotalLength !== 'function') { return out; }
	var len = 0;
	try { len = path.getTotalLength(); } catch (e) { len = 0; }
	if (!isFinite(len) || len <= 0) { return out; }
	step = step || 12;
	var n = Math.max(2, Math.ceil(len / step));
	for (var i = 0; i <= n; i++) {
		try {
			var p = path.getPointAtLength(len * i / n);
			out.push({ x: p.x, y: p.y });
		}
		catch (e) { }
	}
	return out;
}

// What an operation is about to touch, in document pixels, so one undo record
// and one dirty rectangle cover exactly that operation. A flood fill can reach
// any pixel on the layer, so it takes the whole layer.
function markerAgentBoundsOf(op, rect) {
	if (!op || !rect) { return null; }
	var layer = markerActiveLayer();
	if (!layer) { return null; }
	if (op.op === 'fill') {
		return { x: 0, y: 0, w: layer.canvas.width, h: layer.canvas.height };
	}
	var x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity;
	var add = function (x, y, pad) {
		pad = pad || 0;
		if (x - pad < x0) { x0 = x - pad; }
		if (y - pad < y0) { y0 = y - pad; }
		if (x + pad > x1) { x1 = x + pad; }
		if (y + pad > y1) { y1 = y + pad; }
	};
	if (op.op === 'stroke') {
		var pad = (op.size || 8) * 2 + 16;
		var pts = op.points || [];
		for (var i = 0; i < pts.length; i++) { add(rect.x + pts[i][0], rect.y + pts[i][1], pad); }
	}
	else if (op.op === 'path') {
		var pad2 = (op.width || 4) + 8;
		var samples = markerAgentPathSamples(op.d, 12);
		for (var j = 0; j < samples.length; j++) { add(rect.x + samples[j].x, rect.y + samples[j].y, pad2); }
		if (!samples.length) {
			add(rect.x, rect.y, 8);
			add(rect.x + rect.w, rect.y + rect.h, 8);
		}
	}
	else if (op.op === 'text') {
		var size = op.size || 32;
		var text = String(op.text || '');
		add(rect.x + op.x, rect.y + op.y - size, 8);
		add(rect.x + op.x + Math.max(size, text.length * size * 0.65), rect.y + op.y + size * 0.4, 8);
	}
	if (!isFinite(x0) || x1 < x0) { return null; }
	return { x: x0, y: y0, w: Math.max(1, x1 - x0), h: Math.max(1, y1 - y0) };
}

// The before-pixels of one operation, in the same rect record a brush stroke
// pushes: Ctrl+Z steps back through the AI's operations the same way it steps
// back through the person's own strokes.
function markerAgentSnapshotPush(bounds) {
	var layer = markerActiveLayer();
	if (!layer || !bounds) { return; }
	var x = Math.max(0, Math.floor(bounds.x));
	var y = Math.max(0, Math.floor(bounds.y));
	var w = Math.min(layer.canvas.width - x, Math.ceil(bounds.w) + 4);
	var h = Math.min(layer.canvas.height - y, Math.ceil(bounds.h) + 4);
	if (w <= 0 || h <= 0) { return; }
	markerHistoryPush({
		kind: 'rect',
		layers: [{ uuid: layer.uuid, x: x, y: y, w: w, h: h, data: layer.ctx.getImageData(x, y, w, h) }]
	});
}

// A stroke op borrows the real markerStroke settings for one segment, so the
// pencil, brush, spray, blur and erase behave exactly as they do under the
// person's hand; the settings are put back afterwards.
function markerAgentWithBrush(op, draw) {
	var saved = {
		tool: markerStroke.tool,
		colour: markerStroke.colour,
		size: markerStroke.size,
		alpha: markerStroke.alpha,
		erase: markerStroke.erase,
		pressure: markerStroke.pressure
	};
	markerStroke.tool = op.tool || 'pencil';
	markerStroke.colour = markerAgentColour(op.colour);
	markerStroke.size = (typeof op.size === 'number' && op.size > 0) ? op.size : 8;
	markerStroke.alpha = (typeof op.opacity === 'number' && op.opacity >= 0 && op.opacity <= 1) ? op.opacity : 1;
	markerStroke.erase = !!op.erase;
	markerStroke.pressure = 1;
	try { draw(); }
	finally {
		markerStroke.tool = saved.tool;
		markerStroke.colour = saved.colour;
		markerStroke.size = saved.size;
		markerStroke.alpha = saved.alpha;
		markerStroke.erase = saved.erase;
		markerStroke.pressure = saved.pressure;
	}
}

function markerAgentStrokeLength(points) {
	var total = 0;
	for (var i = 1; i < points.length; i++) {
		var dx = points[i][0] - points[i - 1][0];
		var dy = points[i][1] - points[i - 1][1];
		total += Math.sqrt(dx * dx + dy * dy);
	}
	return total;
}

// Draw the next piece of a freehand stroke, up to `budget` pixels of its
// length, through the same markerDrawSegment the pointer uses.
function markerAgentStrokeAdvance(op, rect, ctx, state, budget) {
	var pts = op.points || [];
	if (pts.length < 2) {
		if (pts.length === 1 && !state.dot) {
			var p = markerAgentPoint(rect, pts[0]);
			markerAgentWithBrush(op, function () { markerDrawSegment(ctx, p, p, 1); });
			state.dot = true;
		}
		return true;
	}
	while (budget > 0 && state.seg < pts.length - 1) {
		var a = markerAgentPoint(rect, pts[state.seg]);
		var b = markerAgentPoint(rect, pts[state.seg + 1]);
		var dx = b.x - a.x, dy = b.y - a.y;
		var len = Math.sqrt(dx * dx + dy * dy);
		if (len <= 0.0001) { state.seg++; state.offset = 0; continue; }
		var take = Math.min(len - state.offset, budget);
		var p0 = { x: a.x + dx * (state.offset / len), y: a.y + dy * (state.offset / len) };
		var p1 = { x: a.x + dx * ((state.offset + take) / len), y: a.y + dy * ((state.offset + take) / len) };
		(function (from, to) {
			markerAgentWithBrush(op, function () { markerDrawSegment(ctx, from, to, 1); });
		})(p0, p1);
		state.offset += take;
		budget -= take;
		if (state.offset >= len - 0.0001) { state.seg++; state.offset = 0; }
	}
	return state.seg >= pts.length - 1;
}

// A path op fills at once (the shape appears) and strokes on progressively by
// moving the dash window along the path's length; the canvas does its own
// curve flattening, so beziers and arcs are revealed faithfully.
function markerAgentPathPaint(op, rect, ctx, state) {
	ctx.save();
	ctx.translate(rect.x, rect.y);
	ctx.globalAlpha = (typeof op.opacity === 'number' && op.opacity >= 0 && op.opacity <= 1) ? op.opacity : 1;
	ctx.lineCap = 'round';
	ctx.lineJoin = 'round';
	if (state.fill_done && op.fill) {
		ctx.fillStyle = op.fill;
		ctx.fill(state.p2d);
		state.fill_done = false;
	}
	if (op.stroke && state.len > 0) {
		var from = state.dist;
		var to = Math.min(state.len, state.dist + state.budget);
		if (to > from) {
			ctx.strokeStyle = op.stroke;
			ctx.lineWidth = (typeof op.width === 'number' && op.width > 0) ? op.width : 4;
			ctx.setLineDash([Math.max(0.01, to - from), state.len + 2]);
			ctx.lineDashOffset = -from;
			ctx.stroke(state.p2d);
			ctx.setLineDash([]);
			ctx.lineDashOffset = 0;
			state.dist = to;
		}
	}
	else if (op.stroke && state.len <= 0) {
		ctx.strokeStyle = op.stroke;
		ctx.lineWidth = (typeof op.width === 'number' && op.width > 0) ? op.width : 4;
		ctx.stroke(state.p2d);
		state.dist = 0;
	}
	ctx.restore();
}

function markerAgentTextPaint(op, rect, ctx) {
	ctx.save();
	ctx.translate(rect.x, rect.y);
	ctx.globalAlpha = 1;
	ctx.fillStyle = markerAgentColour(op.colour);
	ctx.font = (op.size || 32) + 'px sans-serif';
	ctx.textBaseline = 'alphabetic';
	ctx.fillText(String(op.text || ''), op.x, op.y);
	ctx.restore();
}

function markerAgentLayerOp(op) {
	markerHistoryPush(markerStructureRecord());
	var doc = markerDocSize();
	var name = String(op.name || '').substring(0, 40) || ('AI layer ' + (markerLayers.length + 1));
	var nl = markerNewLayer(name);
	nl.canvas.width = doc.w;
	nl.canvas.height = doc.h;
	nl.ctx = nl.canvas.getContext('2d');
	nl.sessionDirty = true;
	markerLayers.push(nl);
	markerLayerActive = markerLayers.length - 1;
	markerLayerList();
	if (typeof markerStatusRefresh === 'function') { markerStatusRefresh(); }
	markerCompose();
}

function markerAgentOpDuration(op, len) {
	if (op.op === 'fill' || op.op === 'text' || op.op === 'layer') { return 140; }
	var d = 120 + len * 0.25;
	if (d < 90) { d = 90; }
	if (d > 900) { d = 900; }
	return Math.round(d);
}

// Prepare one operation: snapshot its before-pixels and set up its animation.
// Returns a state object, or null when the operation cannot be drawn.
function markerAgentBeginOp(pb, op) {
	var layer = markerActiveLayer();
	if (!layer) { return null; }
	var bounds = markerAgentBoundsOf(op, pb.rect);
	if (!bounds) { bounds = { x: 0, y: 0, w: layer.canvas.width, h: layer.canvas.height }; }
	markerAgentSnapshotPush(bounds);
	pb.bounds = bounds;
	var ctx = layer.ctx;
	if (op.op === 'stroke') {
		var pts = (op.points || []);
		var len = markerAgentStrokeLength(pts);
		return { kind: 'stroke', len: len, dur: markerAgentOpDuration(op, len), seg: 0, offset: 0, dot: false, elapsed: 0 };
	}
	if (op.op === 'path') {
		var p2d = null;
		try { p2d = new Path2D(String(op.d || '')); }
		catch (e) { p2d = null; }
		if (!p2d) { return null; }
		var plen = markerAgentPathLength(op.d);
		var pstate = {
			kind: 'path', p2d: p2d, len: plen, fill_done: !!op.fill,
			budget: 0, dist: 0, dur: markerAgentOpDuration(op, plen || 120), elapsed: 0
		};
		// the fill (the shape) lands when the operation starts; the outline draws
		markerAgentPathPaint(op, pb.rect, ctx, pstate);
		return pstate;
	}
	if (op.op === 'fill') {
		markerAgentWithBrush({ tool: 'fill', colour: op.colour, size: 1, alpha: 1 }, function () {
			markerFloodFill(pb.rect.x + op.x, pb.rect.y + op.y);
		});
		return { kind: 'fill', dur: 140, elapsed: 140 };
	}
	if (op.op === 'text') {
		markerAgentTextPaint(op, pb.rect, ctx);
		return { kind: 'text', dur: 140, elapsed: 140 };
	}
	return null;
}

// Advance the current operation by dt milliseconds. Returns true when it is
// finished.
function markerAgentAdvanceOp(pb, op, dt) {
	var state = pb.opState;
	var layer = markerActiveLayer();
	if (!layer || !state) { return true; }
	var ctx = layer.ctx;
	state.elapsed += dt;
	if (state.kind === 'stroke') {
		var speed = state.len > 0 ? (state.len / state.dur) : 1;
		var done = markerAgentStrokeAdvance(op, pb.rect, ctx, state, Math.max(0.5, speed * dt));
		return done || state.elapsed >= state.dur + 2000;
	}
	if (state.kind === 'path') {
		if (state.len <= 0 || !op.stroke) { return true; }
		var pspeed = state.len / state.dur;
		state.budget = Math.max(0.5, pspeed * dt);
		markerAgentPathPaint(op, pb.rect, ctx, state);
		return state.dist >= state.len - 0.01;
	}
	return state.elapsed >= state.dur;
}

function markerAgentTick(now) {
	var pb = markerAgentPlayback;
	if (!pb || pb.stopped) { return; }
	if (!pb.last) { pb.last = now; }
	var dt = Math.min(120, Math.max(0, now - pb.last));
	pb.last = now;
	var guard = 0;
	while (guard++ < 64) {
		if (pb.index >= pb.ops.length) { markerAgentFinish(pb); return; }
		var op = pb.ops[pb.index];
		if (!op || !op.op) { pb.index++; continue; }
		if (op.op === 'layer') {
			markerAgentLayerOp(op);
			pb.index++;
			markerAgentStatus(pb);
			continue;
		}
		if (!pb.opState) {
			pb.opState = markerAgentBeginOp(pb, op);
			if (!pb.opState) { pb.index++; continue; }
			markerComposeSoon(pb.bounds);
		}
		var done = markerAgentAdvanceOp(pb, op, dt);
		markerComposeSoon(pb.bounds);
		if (!done) { break; }
		pb.opState = null;
		pb.index++;
		markerAgentStatus(pb);
		markerAutosaveSoon();
		dt = 0;
	}
	if (pb.index >= pb.ops.length && !pb.opState) { markerAgentFinish(pb); return; }
	pb.raf = requestAnimationFrame(markerAgentTick);
}

function markerAgentStatus(pb) {
	if (typeof markerAiStatus !== 'function') { return; }
	var n = Math.min(pb.index, pb.ops.length);
	markerAiStatus(jawnosT('Drawing… {0} of {1}', n, pb.ops.length), false);
}

function markerAgentFinish(pb) {
	if (!pb) { return; }
	pb.stopped = true;
	if (pb.raf) { cancelAnimationFrame(pb.raf); pb.raf = null; }
	if (markerAgentPlayback === pb) { markerAgentPlayback = null; }
	markerCompose();
	markerAutosaveSoon();
	if (typeof markerAiBusy === 'function') { markerAiBusy(false); }
	if (typeof markerAiStatus === 'function') {
		var model = pb.model || '';
		if (pb.replacing) {
			if (model) { markerAiStatus(jawnosT('The AI redrew the picture on its layer. {0} answered.', model), false); }
			else { markerAiStatus(jawnosT('The AI redrew the picture on its layer.'), false); }
		}
		else {
			if (model) { markerAiStatus(jawnosT('The AI drew the picture on a new layer. {0} answered.', model), false); }
			else { markerAiStatus(jawnosT('The AI drew the picture on a new layer.'), false); }
		}
	}
}

// Stop the playback where it stands. The operations already drawn stay (and
// Ctrl+Z steps back through them); returns true when a playback was running.
function markerAgentStop(silent) {
	var pb = markerAgentPlayback;
	if (!pb) { return false; }
	pb.stopped = true;
	if (pb.raf) { cancelAnimationFrame(pb.raf); pb.raf = null; }
	markerAgentPlayback = null;
	markerCompose();
	if (typeof markerAiBusy === 'function') { markerAiBusy(false); }
	if (!silent) {
		markerAutosaveSoon();
		if (typeof markerAiStatus === 'function') {
			markerAiStatus(jawnosT('The drawing stopped. What was drawn stays; Ctrl+Z steps back through it.'), false);
		}
	}
	return true;
}

// Run a plan: ops is the validated list from POST /manager/marker/ai/edit
// (mode=text); opts carries the target rectangle, the prompt, the model and
// whether this replaces an earlier AI plan on the active layer.
function markerAgentStart(ops, opts) {
	ops = (ops && ops.length) ? ops : [];
	opts = opts || {};
	if (!ops.length) { return false; }
	var layer = markerActiveLayer();
	if (!layer || !opts.rect) { return false; }
	markerAgentStop(true);
	var prompt = String(opts.prompt || '');
	if (opts.replacing) {
		markerHistoryWholeLayer();
		layer.ctx.save();
		layer.ctx.setTransform(1, 0, 0, 1, 0, 0);
		layer.ctx.clearRect(0, 0, layer.canvas.width, layer.canvas.height);
		layer.ctx.restore();
		markerLayerDirty(layer.uuid);
	}
	else {
		markerHistoryPush(markerStructureRecord());
		var doc = markerDocSize();
		var nl = markerNewLayer('AI: ' + prompt.substring(0, 40));
		nl.canvas.width = doc.w;
		nl.canvas.height = doc.h;
		nl.ctx = nl.canvas.getContext('2d');
		nl.sessionDirty = true;
		markerLayers.push(nl);
		markerLayerActive = markerLayers.length - 1;
		layer = nl;
		markerLayerList();
		if (typeof markerStatusRefresh === 'function') { markerStatusRefresh(); }
	}
	layer.ai = { prompt: prompt, ops: ops };
	markerCompose();
	markerAgentPlayback = {
		ops: ops, rect: opts.rect, prompt: prompt, model: opts.model || '',
		replacing: !!opts.replacing, index: 0, opState: null, bounds: null,
		last: 0, raf: null, stopped: false
	};
	if (typeof markerAiBusy === 'function') { markerAiBusy(true); }
	markerAgentStatus(markerAgentPlayback);
	markerAgentPlayback.raf = requestAnimationFrame(markerAgentTick);
	return true;
}

/* Camera gaze for the Guide pill's eye tracking.

   face_tracking.js owns the one camera stream and face-api.js; this script
   turns the 68 face landmarks into two eye measurements and a head-pose
   estimate, learns a calibration on the screen (nine head-still dots plus four
   head-turn steps at the centre), and feeds the tracked screen point to
   eye_tracking.js. The pointer moves only while the owner's face is unlocked;
   the server enforces the same face lease. The camera gaze loop runs while the shared stream is held (a gaze
   hold, a bounded session or a calibration hold), never merely because the two
   switches happen to be on. No picture and no tracker sample is stored: only
   the calibration coefficients stay in this browser's localStorage. */

(function () {
	var CAL_KEY = 'jawnos_eye_gaze_cal_v2';
	var FRAME_MAX = 1920;
	var FRAME_W = 1280;
	var FRAME_H = 720;
	var TICK_MS = 100;
	var SETTLE_MS = 650;
	var COLLECT_N = 8;
	var CAL_FRAC = [0.04, 0.5, 0.96];
	var CAL_GRID = 9;
	var CAL_HEAD_STEPS = [
		{ key: 'left', text: 'Look at the dot and turn your head to your left. Press Esc to cancel.' },
		{ key: 'right', text: 'Look at the dot and turn your head to your right. Press Esc to cancel.' },
		{ key: 'up', text: 'Look at the dot and tilt your head up. Press Esc to cancel.' },
		{ key: 'down', text: 'Look at the dot and tilt your head down. Press Esc to cancel.' }
	];
	var CAL_TOTAL = CAL_GRID + CAL_HEAD_STEPS.length;
	var CAL_SESSION_MS = 120000;
	var FEATURES_X = 5;
	var FEATURES_Y = 5;
	var state = {
		running: false,
		starting: false,
		timer: null,
		busy: false,
		video: null,
		canvas: null,
		ctx: null,
		cal: null,
		calibrating: null,
		smooth: null,
		hist: [],
		lastSeen: 0,
		calOverlay: null,
		calHint: null,
		calDot: null
	};
	var SMOOTH_MIN_CUTOFF = 0.4;
	var SMOOTH_BETA = 1.2;
	var SMOOTH_D_CUTOFF = 1.0;

	function gazeT(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; }
	function gazeOn() { return !!window.jawnos_eye_tracking; }
	function gazeFaceOn() { return !!window.jawnos_face_tracking; }
	function gazeBackgroundAllowed() {
		if (window.jawnos_camera_shutter) { return false; }
		if (typeof window.jawnosCompanionCameraAllowed === 'function') {
			return window.jawnosCompanionCameraAllowed();
		}
		return !document.hidden;
	}
	function gazeClamp(v) {
		v = Number(v);
		if (!isFinite(v)) { return 0; }
		return v < 0 ? 0 : (v > 1 ? 1 : v);
	}
	function gazeUnit(v) {
		v = Number(v);
		if (!isFinite(v)) { return 0; }
		return v < -2 ? -2 : (v > 2 ? 2 : v);
	}
	function gazeNote(text) {
		var el = document.getElementById('health_eye_cal_note');
		var next = text || '';
		if (el && el.textContent !== next) { el.textContent = next; }
	}
	function gazeScreen() {
		var sw = (window.screen && window.screen.width) ? window.screen.width : (window.innerWidth || 1);
		var sh = (window.screen && window.screen.height) ? window.screen.height : (window.innerHeight || 1);
		var sx = (typeof window.screenX === 'number') ? window.screenX : (window.screenLeft || 0);
		var sy = (typeof window.screenY === 'number') ? window.screenY : (window.screenTop || 0);
		return { sx: sx, sy: sy, sw: sw || 1, sh: sh || 1 };
	}
	// The one camera stream lives in face_tracking.js and is now duty-cycled in
	// bounded sessions; the gaze loop joins them instead of holding the camera
	// open on its own. A session ending stops the loop; a new one restarts it.
	function gazeSessionActive() {
		var gate = window.jawnosFaceGate;
		return !!(gate && typeof gate.sessionActive === 'function' && gate.sessionActive());
	}
	// Calibration holds the shared stream through its ensureCamera call; it ends
	// its own session last so the close decision sees an idle calibration.
	function gazeCalSession(ms) {
		var gate = window.jawnosFaceGate;
		if (!gate || typeof gate.session !== 'function') { return null; }
		var p = gate.session(ms);
		if (p && typeof p.catch === 'function') { p.catch(function () {}); }
		return p;
	}
	function gazeCalSessionEnd() {
		var gate = window.jawnosFaceGate;
		if (gate && typeof gate.sessionEnd === 'function') { gate.sessionEnd(); }
	}
	// A named hold covers the whole calibration run, so a gesture session or the
	// gate's session timer cannot close the camera midway through the dots.
	function gazeCalHold() {
		var gate = window.jawnosFaceGate;
		if (!gate || typeof gate.holdStart !== 'function') { return; }
		var p = null;
		try { p = gate.holdStart('calibration'); } catch (e) { p = null; }
		if (p && typeof p.catch === 'function') { p.catch(function () {}); }
	}
	function gazeCalHoldEnd() {
		var gate = window.jawnosFaceGate;
		if (gate && typeof gate.holdStop === 'function') {
			try { gate.holdStop('calibration'); } catch (e) { /* already released */ }
		}
	}
	// The frame the calibration dots span. Calibration asks for fullscreen, so
	// its viewport is the whole display when the shell grants it; if fullscreen
	// is refused the overlay can only draw inside the window, so the dots stay
	// inside what is visible. Either way gazeScreenPoint maps them to full-screen
	// fractions through eyeScreen(), never to the WebUI window as the frame.
	function gazeFrame() {
		return { w: window.innerWidth || 1, h: window.innerHeight || 1 };
	}
	function gazeScreenPoint(cx, cy) {
		if (window.jawnosEyeScreen && typeof window.jawnosEyeScreen.toFraction === 'function') {
			return window.jawnosEyeScreen.toFraction(cx, cy);
		}
		var s = gazeScreen();
		return { nx: gazeClamp((s.sx + cx) / s.sw), ny: gazeClamp((s.sy + cy) / s.sh) };
	}
	function gazeCalDate(at) {
		if (!at) { return ''; }
		try { return new Date(at).toLocaleString(); } catch (e) { return ''; }
	}
	function gazeNums(list, n) {
		if (!list || list.length !== n) { return false; }
		for (var i = 0; i < list.length; i++) {
			if (typeof list[i] !== 'number' || !isFinite(list[i])) { return false; }
		}
		return true;
	}
	function gazeLoadCal() {
		try {
			var raw = localStorage.getItem(CAL_KEY);
			if (!raw) { return null; }
			var c = JSON.parse(raw);
			if (!c || c.v !== 2) { return null; }
			if (!gazeNums(c.coefX, FEATURES_X) || !gazeNums(c.coefY, FEATURES_Y)) { return null; }
			if (!gazeNums(c.muX, FEATURES_X) || !gazeNums(c.sdX, FEATURES_X)) { return null; }
			if (!gazeNums(c.muY, FEATURES_Y) || !gazeNums(c.sdY, FEATURES_Y)) { return null; }
			for (var i = 1; i < FEATURES_X; i++) { if (Math.abs(c.sdX[i]) < 1e-6) { return null; } }
			for (var j = 1; j < FEATURES_Y; j++) { if (Math.abs(c.sdY[j]) < 1e-6) { return null; } }
			return {
				coefX: c.coefX, muX: c.muX, sdX: c.sdX,
				coefY: c.coefY, muY: c.muY, sdY: c.sdY,
				at: c.at || 0
			};
		} catch (e) { return null; }
	}
	function gazeSaveCal(cal) {
		try {
			localStorage.setItem(CAL_KEY, JSON.stringify({
				v: 2, at: cal.at || Date.now(),
				coefX: cal.coefX, muX: cal.muX, sdX: cal.sdX,
				coefY: cal.coefY, muY: cal.muY, sdY: cal.sdY
			}));
		} catch (e) {}
	}
	function gazeClearCal() {
		try { localStorage.removeItem(CAL_KEY); } catch (e) {}
	}

	function gazeFieldMedian(rows, key) {
		var vals = [];
		for (var i = 0; i < rows.length; i++) { vals.push(rows[i][key]); }
		vals.sort(function (a, b) { return a - b; });
		var m = Math.floor(vals.length / 2);
		return (vals.length % 2) ? vals[m] : (vals[m - 1] + vals[m]) / 2;
	}
	function gazeMedianFeature(rows) {
		return {
			ex: gazeFieldMedian(rows, 'ex'),
			ey: gazeFieldMedian(rows, 'ey'),
			yaw: gazeFieldMedian(rows, 'yaw'),
			pitch: gazeFieldMedian(rows, 'pitch'),
			scale: gazeFieldMedian(rows, 'scale')
		};
	}
	// Each screen axis gets its own compact basis: the eyes, the head pose,
	// the angled-screen nonlinearity and the eye-by-head interaction. Keeping
	// the two axes separate avoids fitting eight parameters from nine points.
	function gazeVecX(m) {
		return [1, m.ex, m.yaw, m.ex * Math.abs(m.ex), m.ex * m.yaw];
	}
	function gazeVecY(m) {
		return [1, m.ey, m.pitch, m.ey * Math.abs(m.ey), m.ey * m.pitch];
	}
	function gazePredictFit(fit, row) {
		var sum = 0;
		for (var i = 0; i < fit.coef.length; i++) {
			var z = (row[i] - fit.mu[i]) / fit.sd[i];
			sum += fit.coef[i] * z;
		}
		return sum;
	}
	function gazePredict(cal, axis, row) {
		return gazePredictFit({
			coef: axis === 'y' ? cal.coefY : cal.coefX,
			mu: axis === 'y' ? cal.muY : cal.muX,
			sd: axis === 'y' ? cal.sdY : cal.sdX
		}, row);
	}

	// Least squares for one axis: standardize every non-intercept column so the
	// small ridge is scale-free, then solve the normal equations. Returns
	// { coef, mu, sd } so the same transform is applied at runtime.
	function gazeSolve(X, y) {
		var n = (X && X.length) ? X[0].length : 0;
		if (!n || X.length < n || !y || y.length !== X.length) { return null; }
		var rows = X.length;
		var mu = [], sd = [];
		for (var j = 0; j < n; j++) {
			if (j === 0) { mu.push(0); sd.push(1); continue; }
			var sum = 0, sum2 = 0;
			for (var i = 0; i < rows; i++) { sum += X[i][j]; sum2 += X[i][j] * X[i][j]; }
			var mean = sum / rows;
			var variance = sum2 / rows - mean * mean;
			var dev = Math.sqrt(variance > 0 ? variance : 0);
			if (!(dev > 1e-6)) { dev = 1; }
			mu.push(mean); sd.push(dev);
		}
		var A = [], b = [];
		for (var i = 0; i < n; i++) {
			A.push(new Array(n));
			for (var j = 0; j < n; j++) { A[i][j] = 0; }
			b.push(0);
		}
		for (var r = 0; r < rows; r++) {
			var z = [];
			for (var i = 0; i < n; i++) {
				z.push(i === 0 ? 1 : (X[r][i] - mu[i]) / sd[i]);
			}
			for (var i = 0; i < n; i++) {
				b[i] += z[i] * y[r];
				for (var j = 0; j < n; j++) { A[i][j] += z[i] * z[j]; }
			}
		}
		var ridge = 0.02;
		for (var i = 0; i < n; i++) { A[i][i] += (i === 0) ? 1e-6 : ridge; }
		for (var c = 0; c < n; c++) {
			var piv = c;
			for (var r = c + 1; r < n; r++) {
				if (Math.abs(A[r][c]) > Math.abs(A[piv][c])) { piv = r; }
			}
			if (Math.abs(A[piv][c]) < 1e-12) { return null; }
			if (piv !== c) {
				var tmp = A[c]; A[c] = A[piv]; A[piv] = tmp;
				var tb = b[c]; b[c] = b[piv]; b[piv] = tb;
			}
			for (var r = 0; r < n; r++) {
				if (r === c) { continue; }
				var f = A[r][c] / A[c][c];
				if (!f) { continue; }
				for (var q = c; q < n; q++) { A[r][q] -= f * A[c][q]; }
				b[r] -= f * b[c];
			}
		}
		var coef = [];
		for (var i = 0; i < n; i++) {
			var v = b[i] / A[i][i];
			if (!isFinite(v)) { return null; }
			coef.push(v);
		}
		return { coef: coef, mu: mu, sd: sd };
	}
	function gazeFitAxis(points, vecFn, targetKey) {
		var pts = points.slice();
		var fit = null;
		for (var pass = 0; pass < 3; pass++) {
			var X = [], y = [];
			for (var i = 0; i < pts.length; i++) {
				X.push(vecFn(pts[i].m));
				y.push(pts[i][targetKey]);
			}
			fit = gazeSolve(X, y);
			if (!fit) { return null; }
			if (pass >= 2 || pts.length <= CAL_TOTAL - 2) { break; }
			var worst = -1, worstErr = 0;
			for (var i = 0; i < pts.length; i++) {
				var err = Math.abs(gazePredictFit(fit, X[i]) - y[i]);
				if (err > worstErr) { worstErr = err; worst = i; }
			}
			if (worst < 0 || worstErr <= 0.12) { break; }
			pts.splice(worst, 1);
		}
		return fit;
	}
	function gazeModel(points) {
		if (!points || points.length < CAL_TOTAL) { return null; }
		var fx = gazeFitAxis(points, gazeVecX, 'nx');
		var fy = gazeFitAxis(points, gazeVecY, 'ny');
		if (!fx || !fy) { return null; }
		return {
			coefX: fx.coef, muX: fx.mu, sdX: fx.sd,
			coefY: fy.coef, muY: fy.mu, sdY: fy.sd,
			at: Date.now()
		};
	}

	function gazeDist(a, b) {
		var dx = a.x - b.x, dy = a.y - b.y;
		return Math.sqrt(dx * dx + dy * dy);
	}
	function gazeCentroid(pts) {
		var x = 0, y = 0;
		for (var i = 0; i < pts.length; i++) { x += pts[i].x; y += pts[i].y; }
		return { x: x / pts.length, y: y / pts.length };
	}
	function gazePointInPoly(x, y, poly) {
		var inside = false;
		for (var i = 0, j = poly.length - 1; i < poly.length; j = i++) {
			var xi = poly[i].x, yi = poly[i].y;
			var xj = poly[j].x, yj = poly[j].y;
			if (((yi > y) !== (yj > y)) && (x < (xj - xi) * (y - yi) / ((yj - yi) || 1e-9) + xi)) {
				inside = !inside;
			}
		}
		return inside;
	}
	// One eye: the iris/pupil centroid inside the inset eye-contour polygon,
	// projected onto the eye's own corner-to-corner axis and normalized by the
	// corner distance (not the blinking lid height). Both axes share that
	// scale so a head roll cannot skew them.
	function gazeEye(ctx, w, h, pos, start) {
		var pts = [];
		for (var i = start; i < start + 6; i++) { pts.push(pos[i]); }
		var a = pts[0], b = pts[3];
		if (!a || !b) { return null; }
		if (a.x > b.x) { var t = a; a = b; b = t; }
		var span = gazeDist(a, b);
		if (!(span > 5)) { return null; }
		var ux = (b.x - a.x) / span, uy = (b.y - a.y) / span;
		var vx = -uy, vy = ux;
		if (vy < 0) { vx = -vx; vy = -vy; }
		var ec = gazeCentroid(pts);
		var half = span / 2;
		var top = 1e9, bottom = -1e9;
		for (var i = 0; i < 6; i++) {
			var v = (pts[i].x - ec.x) * vx + (pts[i].y - ec.y) * vy;
			if (v < top) { top = v; }
			if (v > bottom) { bottom = v; }
		}
		if (!(bottom - top > span * 0.16)) { return null; }
		var poly = [];
		for (var i = 0; i < 6; i++) {
			poly.push({
				x: ec.x + (pts[i].x - ec.x) * 0.80,
				y: ec.y + (pts[i].y - ec.y) * 0.80
			});
		}
		var x0 = 1e9, y0 = 1e9, x1 = -1e9, y1 = -1e9;
		for (var i = 0; i < 6; i++) {
			if (poly[i].x < x0) { x0 = poly[i].x; }
			if (poly[i].x > x1) { x1 = poly[i].x; }
			if (poly[i].y < y0) { y0 = poly[i].y; }
			if (poly[i].y > y1) { y1 = poly[i].y; }
		}
		x0 = Math.max(0, Math.floor(x0)); x1 = Math.min(w - 1, Math.ceil(x1));
		y0 = Math.max(0, Math.floor(y0)); y1 = Math.min(h - 1, Math.ceil(y1));
		var bw = x1 - x0 + 1, bh = y1 - y0 + 1;
		if (bw < 3 || bh < 3) { return null; }
		var data;
		try { data = ctx.getImageData(x0, y0, bw, bh).data; } catch (e) { return null; }
		var xs = [], ys = [], gs = [];
		for (var y = 0; y < bh; y++) {
			for (var x = 0; x < bw; x++) {
				var px = x0 + x, py = y0 + y;
				if (!gazePointInPoly(px + 0.5, py + 0.5, poly)) { continue; }
				var idx = (y * bw + x) * 4;
				var g = 0.299 * data[idx] + 0.587 * data[idx + 1] + 0.114 * data[idx + 2];
				xs.push(px); ys.push(py); gs.push(g);
			}
		}
		var count = gs.length;
		if (count < 12) { return null; }
		var sorted = gs.slice().sort(function (p, q) { return p - q; });
		var dark = sorted[Math.floor(count * 0.10)];
		var light = sorted[Math.floor(count * 0.75)];
		if (!(light - dark >= 10)) { return null; }
		var threshold = dark + (light - dark) * 0.50;
		var su = 0, sv = 0, sw = 0, darkN = 0;
		for (var i = 0; i < count; i++) {
			if (gs[i] >= threshold) { continue; }
			var wt = threshold - gs[i] + 0.5;
			var du = (xs[i] - ec.x) * ux + (ys[i] - ec.y) * uy;
			var dv = (xs[i] - ec.x) * vx + (ys[i] - ec.y) * vy;
			su += du * wt; sv += dv * wt; sw += wt; darkN++;
		}
		if (sw <= 0 || darkN < 3 || darkN > count * 0.75) { return null; }
		return {
			x: gazeUnit((su / sw) / half),
			y: gazeUnit((sv / sw) / half),
			contrast: light - dark
		};
	}
	// Head pose from the landmarks: the nose tip's offset from the midpoint of
	// the two eyes, in the face's own eye-line frame and in eye-distance units.
	// Translation moves both together, so this is invariant to sitting sideways;
	// a turn or nod moves the nose across it. Scale is the inter-ocular distance
	// as a fraction of the frame width.
	function gazePose(pos, Lc, Rc, w) {
		var iod = gazeDist(Lc, Rc);
		if (!(iod > 4)) { return null; }
		var mx = (Lc.x + Rc.x) / 2, my = (Lc.y + Rc.y) / 2;
		var ux = (Rc.x - Lc.x) / iod, uy = (Rc.y - Lc.y) / iod;
		var vx = -uy, vy = ux;
		if (vy < 0) { vx = -vx; vy = -vy; }
		var nose = pos[30] || pos[33] || pos[29];
		if (!nose) { return null; }
		var dx = nose.x - mx, dy = nose.y - my;
		return {
			yaw: gazeUnit((dx * ux + dy * uy) / iod),
			pitch: gazeUnit((dx * vx + dy * vy) / iod),
			scale: iod / (w || 1)
		};
	}

	// Both eyes and the head pose together: the eye offsets average the two
	// eyes, and a frame is dropped when the eyes disagree (one is occluded or
	// catching a glint) or the eye contrast is too low to trust.
	function gazeFeatures(canvas, res) {
		if (!res || !res.detection || !res.detection.box || !res.landmarks) { return null; }
		var pos = res.landmarks.positions;
		if (!pos || pos.length < 48) { return null; }
		var box = res.detection.box;
		if (!box || !(box.width > 8 && box.height > 8)) { return null; }
		var w = canvas.width, h = canvas.height;
		var L = gazeEye(state.ctx, w, h, pos, 36);
		var R = gazeEye(state.ctx, w, h, pos, 42);
		if (!L || !R) { return null; }
		if (Math.abs(L.x - R.x) > 1.0 || Math.abs(L.y - R.y) > 1.2) { return null; }
		var Lc = gazeCentroid([pos[36], pos[37], pos[38], pos[39], pos[40], pos[41]]);
		var Rc = gazeCentroid([pos[42], pos[43], pos[44], pos[45], pos[46], pos[47]]);
		var pose = gazePose(pos, Lc, Rc, w);
		if (!pose) { return null; }
		return {
			ex: gazeUnit((L.x + R.x) / 2),
			ey: gazeUnit((L.y + R.y) / 2),
			yaw: pose.yaw,
			pitch: pose.pitch,
			scale: pose.scale
		};
	}

	// Adaptive smoothing: median-of-three rejects a single glitch, then a One
	// Euro filter holds still points quiet and follows a fast saccade with low
	// lag. A gap (the face left the frame) restarts it at the new point.
	function gazeMedianNum(list) {
		var v = list.slice().sort(function (a, b) { return a - b; });
		var m = Math.floor(v.length / 2);
		return (v.length % 2) ? v[m] : (v[m - 1] + v[m]) / 2;
	}
	function gazeFilterAlpha(cutoff, dt) {
		var tau = 1 / (2 * Math.PI * cutoff);
		return 1 / (1 + tau / dt);
	}
	function gazeResetFilter() {
		state.smooth = null;
		state.hist = [];
	}
	function gazeSmooth(nx, ny) {
		var now = Date.now();
		state.hist.push({ x: nx, y: ny });
		if (state.hist.length > 3) { state.hist.shift(); }
		var mx = gazeMedianNum(state.hist.map(function (p) { return p.x; }));
		var my = gazeMedianNum(state.hist.map(function (p) { return p.y; }));
		var s = state.smooth;
		if (!s) {
			state.smooth = { at: now, x: mx, y: my, dx: 0, dy: 0 };
			return { nx: mx, ny: my };
		}
		var dt = (now - s.at) / 1000;
		if (!(dt > 0) || dt > 0.7) {
			state.smooth = { at: now, x: mx, y: my, dx: 0, dy: 0 };
			return { nx: mx, ny: my };
		}
		s.at = now;
		var da = gazeFilterAlpha(SMOOTH_D_CUTOFF, dt);
		s.dx += da * (((mx - s.x) / dt) - s.dx);
		s.dy += da * (((my - s.y) / dt) - s.dy);
		var ax = gazeFilterAlpha(SMOOTH_MIN_CUTOFF + SMOOTH_BETA * Math.abs(s.dx), dt);
		var ay = gazeFilterAlpha(SMOOTH_MIN_CUTOFF + SMOOTH_BETA * Math.abs(s.dy), dt);
		s.x += ax * (mx - s.x);
		s.y += ay * (my - s.y);
		return { nx: s.x, ny: s.y };
	}
	function gazeEmit(f) {
		if (!state.cal) { return; }
		var nx = gazePredict(state.cal, 'x', gazeVecX(f));
		var ny = gazePredict(state.cal, 'y', gazeVecY(f));
		if (!isFinite(nx) || !isFinite(ny)) { return; }
		var out = gazeSmooth(gazeClamp(nx), gazeClamp(ny));
		nx = gazeClamp(out.nx); ny = gazeClamp(out.ny);
		var pt;
		if (window.jawnosEyeScreen && typeof window.jawnosEyeScreen.fromFraction === 'function') {
			pt = window.jawnosEyeScreen.fromFraction(nx, ny);
		} else {
			var s = gazeScreen();
			pt = { x: nx * s.sw - s.sx, y: ny * s.sh - s.sy };
		}
		var px = pt.x, py = pt.y;
		if (window.jawnosEyeTracking && typeof window.jawnosEyeTracking.sample === 'function') {
			window.jawnosEyeTracking.sample(px, py, null, { source: 'camera', nx: nx, ny: ny });
		}
	}

	function gazeCanvasSize(video) {
		var w = Number(video && video.videoWidth) || FRAME_W;
		var h = Number(video && video.videoHeight) || FRAME_H;
		var longest = Math.max(w, h);
		if (longest > FRAME_MAX) {
			var scale = FRAME_MAX / longest;
			w = Math.round(w * scale);
			h = Math.round(h * scale);
		}
		if (!(w > 0) || !(h > 0)) { w = FRAME_W; h = FRAME_H; }
		return { w: Math.round(w), h: Math.round(h) };
	}
	function gazeEnsureCanvas(video) {
		var size = gazeCanvasSize(video);
		if (!state.canvas) {
			var c = document.createElement('canvas');
			c.width = size.w;
			c.height = size.h;
			state.canvas = c;
			state.ctx = c.getContext('2d', { willReadFrequently: true });
			return;
		}
		if (state.canvas.width !== size.w || state.canvas.height !== size.h) {
			state.canvas.width = size.w;
			state.canvas.height = size.h;
		}
	}
	function gazeSchedule(delay) {
		if (!state.running || state.timer) { return; }
		state.timer = setTimeout(function () { state.timer = null; gazeTick(); }, delay);
	}
	function gazeTick() {
		if (!state.running) { return; }
		if (state.busy) { gazeSchedule(TICK_MS); return; }
		var gate = window.jawnosFaceGate;
		if (gate && typeof gate.engineActive === 'function' && gate.engineActive()
			&& typeof gate.engineStatus === 'function') {
			state.busy = true;
			gate.engineStatus().then(function (vision) {
				if (!state.running) { return; }
				var g = (vision && vision.face_gaze) ? vision.face_gaze : null;
				var f = g ? {
					ex: gazeUnit(g.ex), ey: gazeUnit(g.ey),
					yaw: gazeUnit(g.yaw), pitch: gazeUnit(g.pitch),
					scale: Number(g.scale) || 0
				} : null;
				var now = Date.now();
				if (!f) {
					if (state.lastSeen && (now - state.lastSeen) > 700) { gazeResetFilter(); }
					return;
				}
				state.lastSeen = now;
				if (state.calibrating) { gazeCalSample(f); }
				else if (state.cal) { gazeEmit(f); }
			}, function () {}).then(function () {
				state.busy = false;
				if (state.running) { gazeSchedule(TICK_MS); }
			});
			return;
		}
		var faceapi = window.faceapi;
		var gate = window.jawnosFaceGate;
		var hasVideoApi = !!(gate && typeof gate.video === 'function');
		var live = hasVideoApi ? gate.video() : null;
		if (live && live !== state.video) {
			state.video = live;
			state.lastSeen = 0;
			gazeResetFilter();
		}
		var video = hasVideoApi ? live : state.video;
		if (!faceapi || !video || !video.videoWidth || !state.ctx || video.__jawnosEngineVision) {
			gazeSchedule(TICK_MS);
			return;
		}
		state.video = video;
		gazeEnsureCanvas(video);
		state.ctx.drawImage(video, 0, 0, state.canvas.width, state.canvas.height);
		var big = Math.max(state.canvas.width, state.canvas.height) >= 960;
		var opts = new faceapi.TinyFaceDetectorOptions({ inputSize: big ? 416 : 320, scoreThreshold: 0.45 });
		state.busy = true;
		faceapi.detectSingleFace(state.canvas, opts).withFaceLandmarks().then(function (res) {
			if (!state.running) { return; }
			var f = res ? gazeFeatures(state.canvas, res) : null;
			var now = Date.now();
			if (!f) {
				if (state.lastSeen && (now - state.lastSeen) > 700) { gazeResetFilter(); }
				return;
			}
			state.lastSeen = now;
			if (state.calibrating) { gazeCalSample(f); }
			else if (state.cal) { gazeEmit(f); }
		}).catch(function () {}).then(function () {
			state.busy = false;
			gazeSchedule(TICK_MS);
		});
	}

	function gazeStart() {
		if (state.running || state.starting) { return; }
		if (!window.jawnosEyeTracking) { return; }
		var gate = window.jawnosFaceGate;
		if (!gate || typeof gate.ensureCamera !== 'function') {
			gazeNote(gazeT('The camera is not available.'));
			return;
		}
		// Only a live session (or a calibration) may hold the camera and run the
		// loop; the toggles alone leave the camera closed.
		if (!state.calibrating && !gazeSessionActive()) { return; }
		state.starting = true;
		window.jawnosEyeTracking.setSource('camera');
		gate.ensureCamera().then(function (video) {
			state.starting = false;
			if (!gazeOn() || !gazeFaceOn() || !gazeBackgroundAllowed() || !(state.cal || state.calibrating)) { return; }
			if (!state.calibrating && !gazeSessionActive()) { return; }
			state.video = video;
			if (state.running) { return; }
			state.running = true;
			gazeEnsureCanvas(video);
			gazeTick();
		}).catch(function (err) {
			state.starting = false;
			state.running = false;
			if (window.jawnosEyeTracking) { window.jawnosEyeTracking.setSource('mouse'); }
			gazeNote((err && err.message) ? err.message : gazeT('The camera is not available.'));
		});
	}
	function gazeStop() {
		state.starting = false;
		state.running = false;
		if (state.timer) { clearTimeout(state.timer); state.timer = null; }
		state.video = null;
		state.lastSeen = 0;
		gazeResetFilter();
		if (window.jawnosEyeTracking && typeof window.jawnosEyeTracking.source === 'function'
			&& window.jawnosEyeTracking.source() === 'camera') {
			window.jawnosEyeTracking.setSource('mouse');
		}
	}

	function gazeCalOverlay() {
		if (state.calOverlay && state.calOverlay.parentNode) { return state.calOverlay; }
		var box = document.createElement('div');
		box.id = 'jawnos_gaze_cal';
		box.setAttribute('aria-hidden', 'true');
		box.style.cssText = 'position:fixed;left:0;top:0;right:0;bottom:0;background:rgba(8,8,8,.94);'
			+ 'z-index:2147483647;display:none;cursor:var(--jawnos-cursor-default, default);';
		var hint = document.createElement('div');
		hint.id = 'jawnos_gaze_cal_hint';
		hint.style.cssText = 'position:absolute;left:0;right:0;top:18px;text-align:center;color:#ededed;'
			+ 'font:14px/1.4 system-ui,sans-serif;pointer-events:none;';
		var dot = document.createElement('div');
		dot.id = 'jawnos_gaze_cal_dot';
		dot.style.cssText = 'position:absolute;left:0;top:0;width:18px;height:18px;margin:-9px 0 0 -9px;'
			+ 'border-radius:50%;background:#ffcc00;box-shadow:0 0 0 3px rgba(0,0,0,.65),0 0 16px #ffcc00;'
			+ 'pointer-events:none;display:none;';
		box.appendChild(hint);
		box.appendChild(dot);
		document.body.appendChild(box);
		state.calOverlay = box;
		state.calHint = hint;
		state.calDot = dot;
		return box;
	}
	function gazeCalShow(i) {
		var c = state.calibrating;
		if (!c) { return; }
		gazeCalOverlay().style.display = 'block';
		var frame = gazeFrame();
		var cx, cy, text;
		if (i < CAL_GRID) {
			cx = Math.round(frame.w * CAL_FRAC[i % 3]);
			cy = Math.round(frame.h * CAL_FRAC[Math.floor(i / 3)]);
			text = gazeT('Look at the dot. Keep your head still. Press Esc to cancel.');
		} else {
			cx = Math.round(frame.w * CAL_FRAC[1]);
			cy = Math.round(frame.h * CAL_FRAC[1]);
			text = gazeT(CAL_HEAD_STEPS[i - CAL_GRID].text);
		}
		if (!document.fullscreenElement && !(window.JawnDisplay && typeof window.JawnDisplay.metrics === 'function')) {
			text += ' ' + gazeT('Calibrate in full screen so the dots reach the screen edges.');
		}
		state.calHint.textContent = gazeT('Calibration') + ' ' + (i + 1) + '/' + CAL_TOTAL + ' · ' + text;
		state.calDot.style.display = 'block';
		state.calDot.style.left = cx + 'px';
		state.calDot.style.top = cy + 'px';
		c.index = i;
		c.phase = i < CAL_GRID ? 'grid' : 'head';
		c.headKey = i < CAL_GRID ? '' : CAL_HEAD_STEPS[i - CAL_GRID].key;
		c.target = gazeScreenPoint(cx, cy);
		c.samples = [];
		c.settleUntil = Date.now() + SETTLE_MS;
		c.lastOk = Date.now();
		gazeNote(gazeT('Calibrating') + ' ' + (i + 1) + '/' + CAL_TOTAL + '…');
	}
	function gazeCalSample(f) {
		var c = state.calibrating;
		if (!c || !c.target) { return; }
		var now = Date.now();
		if (now < c.settleUntil) { return; }
		if (c.phase === 'grid') {
			if (!c.poseRef) {
				c.poseRef = { yaw: f.yaw, pitch: f.pitch, scale: f.scale };
			} else {
				var ref = c.poseRef;
				var moved = Math.abs(f.yaw - ref.yaw) > 0.5
					|| Math.abs(f.pitch - ref.pitch) > 0.5
					|| (ref.scale > 0 && Math.abs(f.scale / ref.scale - 1) > 0.2);
				if (moved) {
					if ((now - c.lastOk) > 1500) {
						c.poseRef = { yaw: f.yaw, pitch: f.pitch, scale: f.scale };
						c.samples = [];
						c.lastOk = now;
					}
					return;
				}
			}
			c.lastOk = now;
		}
		c.samples.push(f);
		if (c.samples.length < COLLECT_N) { return; }
		c.points.push({
			m: gazeMedianFeature(c.samples),
			nx: c.target.nx,
			ny: c.target.ny,
			phase: c.phase
		});
		var next = c.index + 1;
		if (next >= CAL_TOTAL) { gazeCalFinish(); return; }
		gazeCalShow(next);
	}
	function gazeCalClose() {
		if (state.calOverlay) { state.calOverlay.style.display = 'none'; }
		if (state.calDot) { state.calDot.style.display = 'none'; }
		var wasFs = state.calibrating && state.calibrating.enteredFs;
		state.calibrating = null;
		gazeResetFilter();
		if (wasFs && document.exitFullscreen) {
			try { document.exitFullscreen(); } catch (e) {}
		}
		// Calibration is done with the camera: release its hold and session so the
		// gate closes the stream unless another hold or session still needs it.
		gazeCalSessionEnd();
		gazeCalHoldEnd();
	}
	function gazeCalFinish() {
		var c = state.calibrating;
		if (!c) { return; }
		var cal = gazeModel(c.points);
		gazeCalClose();
		if (cal) {
			state.cal = cal;
			gazeResetFilter();
			gazeSaveCal(cal);
			gazeNote(gazeT('Calibrated') + ': ' + gazeCalDate(cal.at) + '.');
			// Re-apply the eye-tracking hold so tracking starts at once even if
			// the hold had lapsed while the dots were running.
			if (typeof window.jawnosEyeTrackingApply === 'function') { window.jawnosEyeTrackingApply(); }
		} else {
			gazeNote(gazeT('The calibration could not be measured. Try again in good light.'));
		}
		gazeSync();
	}
	function gazeCalStart() {
		if (state.calibrating) { return; }
		if (window.jawnos_camera_shutter) { gazeNote(gazeT('Open the privacy shutter first.')); return; }
		if (!gazeOn()) { gazeNote(gazeT('Turn on Eye tracking first.')); return; }
		if (!gazeFaceOn()) { gazeNote(gazeT('Turn on Facial recognition first.')); return; }
		var box = gazeCalOverlay();
		box.style.display = 'block';
		state.calibrating = {
			index: 0, points: [], samples: [], target: null,
			settleUntil: 0, enteredFs: false, phase: 'grid', headKey: '',
			poseRef: null, lastOk: 0
		};
		gazeResetFilter();
		if (window.jawnosEyeTracking) { window.jawnosEyeTracking.setSource('camera'); }
		gazeNote(gazeT('Calibrating') + '…');
		var gate = window.jawnosFaceGate;
		if (gate && typeof gate.session === 'function') {
			// The session covers the whole calibration; the hold keeps the camera
			// open past the session cap if the run is slow.
			gazeCalHold();
			gazeCalSession(CAL_SESSION_MS);
			gazeStart();
		} else if (gate && typeof gate.ensureCamera === 'function') {
			gate.ensureCamera().then(function () { gazeStart(); }).catch(function (err) {
				gazeCalClose();
				gazeNote((err && err.message) ? err.message : gazeT('The camera is not available.'));
				gazeSync();
			});
		}
		var begin = function () {
			setTimeout(function () {
				if (!state.calibrating) { return; }
				state.calibrating.enteredFs = !!(document.fullscreenElement);
				gazeCalShow(0);
			}, 300);
		};
		if (document.documentElement && document.documentElement.requestFullscreen) {
			try {
				var p = document.documentElement.requestFullscreen();
				if (p && typeof p.then === 'function') { p.then(begin, begin); }
				else { begin(); }
			} catch (e) { begin(); }
		} else { begin(); }
	}
	function gazeCalCancel() {
		if (!state.calibrating) { return; }
		gazeCalClose();
		if (state.cal) {
			gazeNote(gazeT('Calibrated') + ': ' + gazeCalDate(state.cal.at) + '.');
		} else {
			gazeNote(gazeT('Calibration cancelled.'));
		}
		gazeSync();
	}

	function gazeStateNote() {
		if (!gazeOn()) {
			gazeNote(gazeT('Turn on Eye tracking to use the camera.'));
			return;
		}
		if (!gazeFaceOn()) {
			gazeNote(gazeT('Turn on Facial recognition so only you can move the pointer.'));
			return;
		}
		if (state.calibrating) { return; }
		if (!state.cal) {
			gazeNote(gazeT('Calibrate your eyes to move the pointer.'));
			return;
		}
		gazeNote(gazeT('Calibrated') + ': ' + gazeCalDate(state.cal.at) + ' · '
			+ gazeT('Look around to move the pointer while your face is unlocked.'));
	}
	function gazeSync() {
		if (state.calibrating && (window.jawnos_camera_shutter || !gazeOn() || !gazeFaceOn())) { gazeCalClose(); }
		gazeStateNote();
		if (!gazeOn() || !gazeFaceOn() || !gazeBackgroundAllowed()) { gazeStop(); return; }
		if (state.calibrating || (state.cal && gazeSessionActive())) { gazeStart(); } else { gazeStop(); }
	}
	function gazeForgetCal() {
		state.cal = null;
		gazeResetFilter();
		gazeClearCal();
		gazeSync();
	}

	state.cal = gazeLoadCal();
	window.jawnosGazeSync = gazeSync;
	window.jawnosGazeCalibration = {
		start: gazeCalStart,
		cancel: gazeCalCancel,
		clear: gazeForgetCal,
		state: function () {
			return {
				calibrated: !!state.cal,
				at: state.cal ? state.cal.at : 0,
				calibrating: !!state.calibrating,
				running: state.running
			};
		}
	};

	document.addEventListener('keydown', function (ev) {
		if (state.calibrating && ev && ev.key === 'Escape') {
			ev.preventDefault();
			gazeCalCancel();
		}
	}, true);
	document.addEventListener('visibilitychange', function () { gazeSync(); });

	if (typeof $ === 'function') {
		$(document).on('click', '#health_eye_calibrate', function () { gazeCalStart(); });
		$(document).on('click', '#health_eye_cal_clear', function () {
			var forget = function () { gazeForgetCal(); };
			if (typeof jawnosConfirm === 'function') {
				jawnosConfirm(gazeT('Forget the eye calibration?'), forget);
			} else {
				forget();
			}
		});
		$(function () { gazeSync(); });
	}
})();

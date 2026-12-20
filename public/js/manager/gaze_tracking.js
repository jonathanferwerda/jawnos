/* Camera gaze for the Guide pill's eye tracking.

   face_tracking.js owns the one camera stream and face-api.js; this script
   turns the 68 face landmarks into two eye measurements, learns a 3x3
   calibration on the screen, and feeds the tracked screen point to
   eye_tracking.js. The pointer moves only while the owner's face is unlocked;
   the server enforces the same face lease. The camera gaze loop runs only
   during a bounded camera session (`jawnosFaceGate.session(ms)`) or a
   calibration, never whenever the two switches happen to be on. No picture and no tracker sample is
   stored: only the calibration coefficients stay in this browser's
   localStorage. */

(function () {
	var CAL_KEY = 'jawnos_eye_gaze_cal_v1';
	var FRAME_W = 320;
	var FRAME_H = 240;
	var TICK_MS = 100;
	var SETTLE_MS = 650;
	var COLLECT_N = 8;
	var CAL_FRAC = [0.04, 0.5, 0.96];
	var CAL_TOTAL = 9;
	var CAL_SESSION_MS = 120000;
	var FEATURES = 8;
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
		ema: null,
		calOverlay: null,
		calHint: null,
		calDot: null
	};

	function gazeT(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; }
	function gazeOn() { return !!window.jawnos_eye_tracking; }
	function gazeFaceOn() { return !!window.jawnos_face_tracking; }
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
	function gazeNums(list) {
		if (!list || list.length !== FEATURES) { return false; }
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
			if (!c || c.v !== 1 || !gazeNums(c.coefX) || !gazeNums(c.coefY)) { return null; }
			return { coefX: c.coefX, coefY: c.coefY, at: c.at || 0 };
		} catch (e) { return null; }
	}
	function gazeSaveCal(cal) {
		try {
			localStorage.setItem(CAL_KEY, JSON.stringify({
				v: 1, at: cal.at || Date.now(), coefX: cal.coefX, coefY: cal.coefY
			}));
		} catch (e) {}
	}
	function gazeClearCal() {
		try { localStorage.removeItem(CAL_KEY); } catch (e) {}
	}

	function gazeMedian(rows) {
		var out = [];
		for (var d = 0; d < FEATURES; d++) {
			var vals = [];
			for (var i = 0; i < rows.length; i++) { vals.push(rows[i][d]); }
			vals.sort(function (a, b) { return a - b; });
			var m = Math.floor(vals.length / 2);
			out.push((vals.length % 2) ? vals[m] : (vals[m - 1] + vals[m]) / 2);
		}
		return out;
	}
	function gazeDot(coef, f) {
		var sum = 0;
		for (var i = 0; i < coef.length; i++) { sum += coef[i] * f[i]; }
		return sum;
	}

	// Least squares (normal equations with a small ridge) for one axis.
	function gazeSolve(X, y) {
		var n = FEATURES;
		var k = X.length;
		var A = [], b = [];
		for (var i = 0; i < n; i++) {
			A.push(new Array(n));
			for (var j = 0; j < n; j++) { A[i][j] = 0; }
			b.push(0);
		}
		for (var r = 0; r < k; r++) {
			var row = X[r];
			for (var i = 0; i < n; i++) {
				b[i] += row[i] * y[r];
				for (var j = 0; j < n; j++) { A[i][j] += row[i] * row[j]; }
			}
		}
		var ridge = 1e-3;
		for (var i = 0; i < n; i++) { A[i][i] += (i === 0) ? ridge * 0.01 : ridge; }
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
		return coef;
	}
	function gazeModel(points) {
		if (!points || points.length < CAL_TOTAL) { return null; }
		var X = [], tx = [], ty = [];
		for (var i = 0; i < points.length; i++) {
			X.push(points[i].f);
			tx.push(points[i].nx);
			ty.push(points[i].ny);
		}
		var cx = gazeSolve(X, tx);
		var cy = gazeSolve(X, ty);
		if (!cx || !cy) { return null; }
		return { coefX: cx, coefY: cy, at: Date.now() };
	}

	function gazeDist(a, b) {
		var dx = a.x - b.x, dy = a.y - b.y;
		return Math.sqrt(dx * dx + dy * dy);
	}

	// Both eyes: the dark iris/pupil centroid inside each eye's landmark box,
	// normalized by the eye width, plus the face box position and scale so the
	// calibration can absorb a little head movement.
	function gazeFeatures(canvas, res) {
		if (!res || !res.detection || !res.detection.box || !res.landmarks) { return null; }
		var pos = res.landmarks.positions;
		if (!pos || pos.length < 48) { return null; }
		var box = res.detection.box;
		var w = canvas.width, h = canvas.height;
		if (!(box.width > 8 && box.height > 8)) { return null; }
		var data;
		try { data = state.ctx.getImageData(0, 0, w, h).data; } catch (e) { return null; }
		function eye(start) {
			var pts = [];
			for (var i = start; i < start + 6; i++) { pts.push(pos[i]); }
			var ear = (gazeDist(pts[1], pts[5]) + gazeDist(pts[2], pts[4])) / (2 * gazeDist(pts[0], pts[3]));
			if (!isFinite(ear) || ear < 0.15) { return null; }
			var x0 = 1e9, y0 = 1e9, x1 = -1e9, y1 = -1e9;
			for (var i = 0; i < 6; i++) {
				x0 = Math.min(x0, pts[i].x); x1 = Math.max(x1, pts[i].x);
				y0 = Math.min(y0, pts[i].y); y1 = Math.max(y1, pts[i].y);
			}
			var bw = x1 - x0, bh = y1 - y0;
			if (bw < 4 || bh < 3) { return null; }
			var sx0 = Math.max(0, Math.floor(x0 + bw * 0.10));
			var sx1 = Math.min(w - 1, Math.ceil(x1 - bw * 0.10));
			var sy0 = Math.max(0, Math.floor(y0 + bh * 0.18));
			var sy1 = Math.min(h - 1, Math.ceil(y1 - bh * 0.18));
			if (sx1 <= sx0 || sy1 <= sy0) { return null; }
			var count = 0, sum = 0, min = 255;
			var px = [], py = [], pg = [];
			for (var y = sy0; y <= sy1; y++) {
				for (var x = sx0; x <= sx1; x++) {
					var idx = (y * w + x) * 4;
					var g = 0.299 * data[idx] + 0.587 * data[idx + 1] + 0.114 * data[idx + 2];
					px.push(x); py.push(y); pg.push(g);
					sum += g; count++;
					if (g < min) { min = g; }
				}
			}
			if (count < 8) { return null; }
			var mean = sum / count;
			if (mean - min < 6) { return null; }
			var threshold = min + (mean - min) * 0.40;
			var wx = 0, wy = 0, wsum = 0, dark = 0;
			for (var i = 0; i < pg.length; i++) {
				if (pg[i] < threshold) {
					var wt = threshold - pg[i] + 1;
					wx += px[i] * wt; wy += py[i] * wt; wsum += wt; dark++;
				}
			}
			if (!wsum || dark < 3) { return null; }
			var cx = wx / wsum, cy = wy / wsum;
			return {
				x: gazeUnit((cx - (x0 + x1) / 2) / (bw / 2)),
				y: gazeUnit((cy - (y0 + y1) / 2) / (bh / 2))
			};
		}
		var L = eye(36), R = eye(42);
		if (!L || !R) { return null; }
		var fcx = (box.x + box.width / 2) / w;
		var fcy = (box.y + box.height / 2) / h;
		var fw = box.width / w;
		if (!(fw > 0.04 && fw < 2)) { return null; }
		return [1, L.x, L.y, R.x, R.y, fcx, fcy, fw];
	}

	function gazeEmit(f) {
		if (!state.cal) { return; }
		var nx = gazeDot(state.cal.coefX, f);
		var ny = gazeDot(state.cal.coefY, f);
		if (!isFinite(nx) || !isFinite(ny)) { return; }
		nx = gazeClamp(nx); ny = gazeClamp(ny);
		if (state.ema) {
			var a = 0.38;
			nx = state.ema.nx + a * (nx - state.ema.nx);
			ny = state.ema.ny + a * (ny - state.ema.ny);
		}
		state.ema = { nx: nx, ny: ny };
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

	function gazeEnsureCanvas() {
		if (state.canvas) { return; }
		var c = document.createElement('canvas');
		c.width = FRAME_W;
		c.height = FRAME_H;
		state.canvas = c;
		state.ctx = c.getContext('2d', { willReadFrequently: true });
	}
	function gazeSchedule(delay) {
		if (!state.running || state.timer) { return; }
		state.timer = setTimeout(function () { state.timer = null; gazeTick(); }, delay);
	}
	function gazeTick() {
		if (!state.running) { return; }
		if (state.busy) { gazeSchedule(TICK_MS); return; }
		var faceapi = window.faceapi;
		var video = state.video || ((window.jawnosFaceGate && typeof window.jawnosFaceGate.video === 'function')
			? window.jawnosFaceGate.video() : null);
		if (!faceapi || !video || !video.videoWidth || !state.ctx) { gazeSchedule(TICK_MS); return; }
		state.video = video;
		state.ctx.drawImage(video, 0, 0, FRAME_W, FRAME_H);
		var opts = new faceapi.TinyFaceDetectorOptions({ inputSize: 224, scoreThreshold: 0.45 });
		state.busy = true;
		faceapi.detectSingleFace(state.canvas, opts).withFaceLandmarks().then(function (res) {
			if (!state.running) { return; }
			var f = res ? gazeFeatures(state.canvas, res) : null;
			if (!f) { return; }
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
			if (!gazeOn() || !gazeFaceOn() || document.hidden || !(state.cal || state.calibrating)) { return; }
			if (!state.calibrating && !gazeSessionActive()) { return; }
			state.video = video;
			if (state.running) { return; }
			state.running = true;
			gazeEnsureCanvas();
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
		state.ema = null;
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
		state.calHint.textContent = gazeT('Calibration') + ' ' + (i + 1) + '/' + CAL_TOTAL + ' · '
			+ gazeT('Look at the dot. Press Esc to cancel.');
		var frame = gazeFrame();
		var cx = Math.round(frame.w * CAL_FRAC[i % 3]);
		var cy = Math.round(frame.h * CAL_FRAC[Math.floor(i / 3)]);
		state.calDot.style.display = 'block';
		state.calDot.style.left = cx + 'px';
		state.calDot.style.top = cy + 'px';
		c.index = i;
		c.target = gazeScreenPoint(cx, cy);
		c.samples = [];
		c.settleUntil = Date.now() + SETTLE_MS;
		gazeNote(gazeT('Calibrating') + ' ' + (i + 1) + '/' + CAL_TOTAL + '…');
	}
	function gazeCalSample(f) {
		var c = state.calibrating;
		if (!c || !c.target) { return; }
		if (Date.now() < c.settleUntil) { return; }
		c.samples.push(f);
		if (c.samples.length < COLLECT_N) { return; }
		c.points.push({
			f: gazeMedian(c.samples),
			nx: c.target.nx,
			ny: c.target.ny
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
		if (wasFs && document.exitFullscreen) {
			try { document.exitFullscreen(); } catch (e) {}
		}
		// Calibration is done with the camera: end its session so the gate
		// closes the stream unless another session still needs it.
		gazeCalSessionEnd();
	}
	function gazeCalFinish() {
		var c = state.calibrating;
		if (!c) { return; }
		var cal = gazeModel(c.points);
		gazeCalClose();
		if (cal) {
			state.cal = cal;
			state.ema = null;
			gazeSaveCal(cal);
			gazeNote(gazeT('Calibrated') + ': ' + gazeCalDate(cal.at) + '.');
		} else {
			gazeNote(gazeT('The calibration could not be measured. Try again in good light.'));
		}
		gazeSync();
	}
	function gazeCalStart() {
		if (state.calibrating) { return; }
		if (!gazeOn()) { gazeNote(gazeT('Turn on Eye tracking first.')); return; }
		if (!gazeFaceOn()) { gazeNote(gazeT('Turn on Facial recognition first.')); return; }
		var box = gazeCalOverlay();
		box.style.display = 'block';
		state.calibrating = {
			index: 0, points: [], samples: [], target: null,
			settleUntil: 0, enteredFs: false
		};
		if (window.jawnosEyeTracking) { window.jawnosEyeTracking.setSource('camera'); }
		gazeNote(gazeT('Calibrating') + '…');
		var gate = window.jawnosFaceGate;
		if (gate && typeof gate.session === 'function') {
			// The session covers the whole calibration; the cap is a safety net if
			// this tab is backgrounded mid-run without the cancel path firing.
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
		if (state.calibrating && (!gazeOn() || !gazeFaceOn())) { gazeCalClose(); }
		gazeStateNote();
		if (!gazeOn() || !gazeFaceOn() || document.hidden) { gazeStop(); return; }
		if (state.calibrating || (state.cal && gazeSessionActive())) { gazeStart(); } else { gazeStop(); }
	}
	function gazeForgetCal() {
		state.cal = null;
		state.ema = null;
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

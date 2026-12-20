/* Camera gestures for the Guide: the gesture engine, bindings and status.

   Two switches in the Guide panel (Intelligence) drive this script:

   - "Rate answers with a camera gesture" (window.jawnos_guide_camera_feedback)
     opens one short rating window (7 s) when a fresh verdict bar appears under
     a Guide answer; Thumb_Up / Thumb_Down press that bar's own verdict span, so
     the page's own click handler still POSTs /manager/help/feedback.
   - "Watch for camera gestures" (window.jawnos_guide_gestures_watch) runs a
     duty-cycled watch: a 6 s camera window every 15 s (6 s on, 9 s waiting),
     only while the page is visible. Off means no window and no camera.

   Seven gestures are recognised locally and assigned to actions in the panel:
   Thumb_Up, Thumb_Down, Wave, Middle_Finger, A_OK, Nod, Shake. Thumb_Up and
   Thumb_Down come from the vendored MediaPipe Gesture Recognizer's own labels;
   Middle_Finger and A_OK are derived from its 21 hand landmarks; Wave is an
   Open_Palm hand oscillating sideways; Nod and Shake are nose-tip motion read
   from face-api landmarks through window.jawnosFaceGate.load(). Motion and
   landmark helpers are pure functions exported on window so tests can call
   them without a camera.

   The camera belongs to face_tracking.js: this script only borrows the shared
   <video> through window.jawnosFaceGate.session(ms) / sessionEnd() for one
   bounded window at a time and never opens a camera itself. Recognition is
   local: no frame is uploaded or kept, no browser storage is written, and the
   head-landmark canvas is reused in memory only while a window is open. */

(function () {
	// --- timing and thresholds ------------------------------------------------
	var SESSION_MS = 7000;          // rating window after an answer
	var WATCH_WINDOW_MS = 6000;     // one watch window
	var WATCH_WAIT_MS = 9000;       // wait between watch windows (6 on / 9 off)
	var SAMPLE_MS = 200;            // hand sampling, ~5 Hz
	var FACE_SAMPLE_MS = 400;       // face landmark sampling, ~2.5 Hz
	var CONFIRM_SAMPLES = 3;
	var CONFIRM_SCORE = 0.7;
	var COOLDOWN_MS = 2500;         // one firing per gesture per cooldown
	var WAVE_WINDOW_MS = 1500;
	var WAVE_MIN_STEP = 0.01;
	var WAVE_AMP = 0.10;
	var WAVE_MAX_YDRIFT = 0.08;
	var HEAD_WINDOW_MS = 1600;
	var HEAD_MIN_STEP = 0.012;
	var HEAD_AMP = 0.05;
	var HEAD_MAX_CROSS = 0.06;
	var STATUS_MAX = 300;

	var GESTURE_ORDER = [ 'Thumb_Up', 'Thumb_Down', 'Wave', 'Middle_Finger', 'A_OK', 'Nod', 'Shake' ];
	var GESTURE_LABELS = {
		Thumb_Up: 'Thumbs up', Thumb_Down: 'Thumbs down', Wave: 'Wave hello',
		Middle_Finger: 'Middle finger', A_OK: 'A-OK', Nod: 'Nod yes', Shake: 'Shake head no'
	};
	var GESTURE_DEFAULTS = {
		Thumb_Up: { action: 'rate_good', text: '', compiled: '' },
		Thumb_Down: { action: 'rate_bad', text: '', compiled: '' },
		Wave: { action: 'wake', text: '', compiled: '' },
		Middle_Finger: { action: 'close_all', text: '', compiled: '' },
		A_OK: { action: 'none', text: '', compiled: '' },
		Nod: { action: 'yes', text: '', compiled: '' },
		Shake: { action: 'no', text: '', compiled: '' }
	};

	function gfT(s) {
		if (typeof window.jawnosT === 'function') { return window.jawnosT(s); }
		if (typeof jawnosT === 'function') { return jawnosT(s); }
		return s;
	}
	function nowMs() {
		return (typeof performance !== 'undefined' && performance && typeof performance.now === 'function')
			? performance.now() : Date.now();
	}
	function clip(s, n) {
		s = String(s == null ? '' : s);
		n = n || STATUS_MAX;
		return s.length > n ? s.slice(0, n) : s;
	}
	function feedbackOn() { return !!window.jawnos_guide_camera_feedback; }
	function watchWanted() { return !!window.jawnos_guide_gestures_watch; }
	function documentHidden() {
		return !!(typeof document !== 'undefined' && document
			&& (document.hidden || document.visibilityState === 'hidden'));
	}

	// --- pure seams (exported on window for the tests) -----------------------

	// The static-gesture confirmation state machine: the same label must appear
	// `need` times in a row at or above `min` before it confirms exactly once.
	// Static hand gestures are Thumb_Up, Thumb_Down, Middle_Finger and A_OK;
	// anything else breaks the streak.
	function jawnosGestureConfirmState(prev, name, score, need, min) {
		prev = (prev && typeof prev === 'object') ? prev : {};
		need = Math.max(1, parseInt(need, 10) || CONFIRM_SAMPLES);
		min = (typeof min === 'number' && isFinite(min)) ? min : CONFIRM_SCORE;
		var staticLabel = (name === 'Thumb_Up' || name === 'Thumb_Down'
			|| name === 'Middle_Finger' || name === 'A_OK') ? name : '';
		var ok = staticLabel && typeof score === 'number' && score >= min;
		var streak = (ok && prev.label === staticLabel)
			? ((parseInt(prev.streak, 10) || 0) + 1)
			: (ok ? 1 : 0);
		return {
			label: streak ? staticLabel : '',
			streak: streak,
			confirmed: (streak >= need) ? staticLabel : ''
		};
	}

	// Pure: the layout global after a settings reply ('on' -> 1, else 0).
	function jawnosFeedbackTogglePatch(r) {
		if (!r || !r.ok) { return 0; }
		return (r.value === 'on' || r.value === 1 || r.value === true) ? 1 : 0;
	}

	// Hand-landmark helpers. Landmarks are 21 normalized {x,y} points from the
	// MediaPipe hand model; distances scale x by the frame aspect so a hand at
	// any rotation is measured consistently. Wrist is 0, middle MCP is 9.
	function handDist(a, b, aspect) {
		if (!a || !b) { return 0; }
		var dx = (Number(a.x) - Number(b.x)) * (aspect || 1);
		var dy = Number(a.y) - Number(b.y);
		return Math.sqrt(dx * dx + dy * dy);
	}
	function fingerExtended(lm, tip, pip, mcp, aspect) {
		var dt = handDist(lm[0], lm[tip], aspect);
		var dp = handDist(lm[0], lm[pip], aspect);
		var dm = handDist(lm[0], lm[mcp], aspect);
		return dt > dp * 1.12 && dt > dm * 1.15;
	}
	// Pure: which hand gesture does this sample show?
	// label/score are the recognizer's built-in category; landmarks, when
	// present, refine Middle_Finger and A_OK. Returns one of the gesture ids,
	// 'Open_Palm' (wave candidate) or ''.
	function jawnosHandGesture(label, score, landmarks, aspect) {
		aspect = (typeof aspect === 'number' && isFinite(aspect) && aspect > 0) ? aspect : 1;
		score = (typeof score === 'number' && isFinite(score)) ? score : 0;
		var lm = (landmarks && typeof landmarks.length === 'number' && landmarks.length >= 21) ? landmarks : null;
		if (lm) {
			var wrist = lm[0];
			var scale = Math.max(1e-6, handDist(wrist, lm[9], aspect));
			var indexExt = fingerExtended(lm, 8, 6, 5, aspect);
			var middleExt = fingerExtended(lm, 12, 10, 9, aspect);
			var ringExt = fingerExtended(lm, 16, 14, 13, aspect);
			var pinkyExt = fingerExtended(lm, 20, 18, 17, aspect);
			// Middle finger: only the middle finger out, thumb either way.
			if (middleExt && !indexExt && !ringExt && !pinkyExt) { return 'Middle_Finger'; }
			// A-OK: thumb tip touches index tip, the other three fingers out.
			var pinch = handDist(lm[4], lm[8], aspect);
			if (pinch <= scale * 0.45 && middleExt && ringExt && pinkyExt) { return 'A_OK'; }
		}
		if ((label === 'Thumb_Up' || label === 'Thumb_Down') && score >= 0.5) { return label; }
		if (label === 'Open_Palm' && score >= 0.5) { return 'Open_Palm'; }
		return '';
	}

	// Pure: one sample of the wave motion state machine. Feed the wrist (0)
	// x/y and a timestamp in ms; returns the next state with `wave` true once
	// the hand has reversed horizontal direction twice with enough amplitude
	// and little vertical drift inside ~1.5 s. The event is one-shot (state
	// resets when it fires).
	function jawnosWaveState(prev, x, y, t) {
		prev = (prev && typeof prev === 'object') ? prev : {};
		var pts = Array.isArray(prev.pts) ? prev.pts.slice() : [];
		if (typeof x !== 'number' || typeof y !== 'number' || typeof t !== 'number'
			|| !isFinite(x) || !isFinite(y) || !isFinite(t)) {
			return { pts: pts, dir: 0, reversals: 0, wave: false };
		}
		pts.push({ x: x, y: y, t: t });
		while (pts.length && (t - pts[0].t) > WAVE_WINDOW_MS) { pts.shift(); }
		var dir = (prev.dir === 1 || prev.dir === -1) ? prev.dir : 0;
		var reversals = parseInt(prev.reversals, 10) || 0;
		if (pts.length >= 2) {
			var a = pts[pts.length - 2], b = pts[pts.length - 1];
			var dx = b.x - a.x;
			if (Math.abs(dx) >= WAVE_MIN_STEP) {
				var nd = dx > 0 ? 1 : -1;
				if (dir && nd !== dir) { reversals++; }
				dir = nd;
			}
		}
		var minx = Infinity, maxx = -Infinity, miny = Infinity, maxy = -Infinity;
		for (var i = 0; i < pts.length; i++) {
			if (pts[i].x < minx) { minx = pts[i].x; }
			if (pts[i].x > maxx) { maxx = pts[i].x; }
			if (pts[i].y < miny) { miny = pts[i].y; }
			if (pts[i].y > maxy) { maxy = pts[i].y; }
		}
		var amp = (pts.length >= 2) ? (maxx - minx) : 0;
		var ydrift = (pts.length >= 2) ? (maxy - miny) : 0;
		var wave = false;
		if (reversals >= 2 && amp >= WAVE_AMP && ydrift <= WAVE_MAX_YDRIFT) {
			wave = true;
			pts = [];
			dir = 0;
			reversals = 0;
		}
		return { pts: pts, dir: dir, reversals: reversals, wave: wave, amp: amp };
	}

	// Pure: one sample of the head motion state machine. x/y are the nose tip
	// (landmark 30) normalized inside the detection box, t in ms. Nod is >=2
	// vertical direction reversals with amplitude >= ~0.05 and little
	// horizontal range inside ~1.6 s; Shake is the horizontal mirror. One-shot.
	function jawnosHeadGestureState(prev, x, y, t) {
		prev = (prev && typeof prev === 'object') ? prev : {};
		var pts = Array.isArray(prev.pts) ? prev.pts.slice() : [];
		if (typeof x !== 'number' || typeof y !== 'number' || typeof t !== 'number'
			|| !isFinite(x) || !isFinite(y) || !isFinite(t)) {
			return { pts: pts, dirX: 0, dirY: 0, revX: 0, revY: 0, gesture: '' };
		}
		pts.push({ x: x, y: y, t: t });
		while (pts.length && (t - pts[0].t) > HEAD_WINDOW_MS) { pts.shift(); }
		var dirX = (prev.dirX === 1 || prev.dirX === -1) ? prev.dirX : 0;
		var dirY = (prev.dirY === 1 || prev.dirY === -1) ? prev.dirY : 0;
		var revX = parseInt(prev.revX, 10) || 0;
		var revY = parseInt(prev.revY, 10) || 0;
		if (pts.length >= 2) {
			var a = pts[pts.length - 2], b = pts[pts.length - 1];
			var dx = b.x - a.x;
			if (Math.abs(dx) >= HEAD_MIN_STEP) {
				var ndx = dx > 0 ? 1 : -1;
				if (dirX && ndx !== dirX) { revX++; }
				dirX = ndx;
			}
			var dy = b.y - a.y;
			if (Math.abs(dy) >= HEAD_MIN_STEP) {
				var ndy = dy > 0 ? 1 : -1;
				if (dirY && ndy !== dirY) { revY++; }
				dirY = ndy;
			}
		}
		var minx = Infinity, maxx = -Infinity, miny = Infinity, maxy = -Infinity;
		for (var i = 0; i < pts.length; i++) {
			if (pts[i].x < minx) { minx = pts[i].x; }
			if (pts[i].x > maxx) { maxx = pts[i].x; }
			if (pts[i].y < miny) { miny = pts[i].y; }
			if (pts[i].y > maxy) { maxy = pts[i].y; }
		}
		var xRange = (pts.length >= 2) ? (maxx - minx) : 0;
		var yRange = (pts.length >= 2) ? (maxy - miny) : 0;
		var gesture = '';
		if (revY >= 2 && yRange >= HEAD_AMP && xRange <= HEAD_MAX_CROSS) {
			gesture = 'Nod';
		} else if (revX >= 2 && xRange >= HEAD_AMP && yRange <= HEAD_MAX_CROSS) {
			gesture = 'Shake';
		}
		if (gesture) {
			pts = [];
			dirX = 0;
			dirY = 0;
			revX = 0;
			revY = 0;
		}
		return { pts: pts, dirX: dirX, dirY: dirY, revX: revX, revY: revY, gesture: gesture, xRange: xRange, yRange: yRange };
	}

	window.jawnosGestureConfirmState = jawnosGestureConfirmState;
	window.jawnosFeedbackTogglePatch = jawnosFeedbackTogglePatch;
	window.jawnosHandGesture = jawnosHandGesture;
	window.jawnosWaveState = jawnosWaveState;
	window.jawnosHeadGestureState = jawnosHeadGestureState;

	// --- status lines ---------------------------------------------------------
	var lastStatusText = '';
	function syncStatusDom() {
		var el = (typeof document !== 'undefined' && document && document.getElementById)
			? document.getElementById('health_gesture_status') : null;
		if (el && el.textContent !== lastStatusText) { el.textContent = lastStatusText; }
	}
	function setStatus(text) {
		lastStatusText = text ? clip(text) : '';
		syncStatusDom();
	}

	// MediaPipe Tasks Vision uploads each frame through WebGL. A window whose
	// Chromium flags disable the GPU (the software path, --disable-gpu) has no
	// WebGL context at all, so recognizeForVideo would throw on activeTexture.
	// Check first and say so plainly instead of opening the camera for a loop
	// that cannot run.
	function webglAvailable() {
		if (typeof document === 'undefined' || !document || typeof document.createElement !== 'function') { return true; }
		try {
			var c = document.createElement('canvas');
			if (!c || typeof c.getContext !== 'function') { return true; }
			return !!(c.getContext('webgl2') || c.getContext('webgl'));
		} catch (e) { return false; }
	}
	function setNote(text) {
		var el = (typeof document !== 'undefined' && document && document.getElementById)
			? document.getElementById('health_gesture_note') : null;
		if (el) { el.textContent = text ? clip(text) : ''; }
	}
	function gestureStatus(name, result) {
		var label = gfT(GESTURE_LABELS[name] || name);
		return result ? (label + ' - ' + gfT(result)) : label;
	}

	// --- vendored recognizer (lazy; nothing loads until a window opens) ------
	// TODO(model): if gesture_recognizer.task or the wasm loader is missing from
	// public/js/vendor/mediapipe/, gfLoad() rejects and the window closes with a
	// note - the toggle, observer and confirmation seams still work, but no
	// gesture is ever detected. Never fake a detection.
	var MP_SRC = '/js/vendor/mediapipe/vision_bundle.mjs';
	var MP_WASM = '/js/vendor/mediapipe/wasm';
	var MP_MODEL = '/js/vendor/mediapipe/gesture_recognizer.task';
	var gfRecognizer = null;
	var gfLoading = null;

	function gfLoad() {
		if (gfRecognizer) { return Promise.resolve(gfRecognizer); }
		if (gfLoading) { return gfLoading; }
		gfLoading = import(MP_SRC).then(function (mod) {
			if (!mod || typeof mod.GestureRecognizer !== 'function'
				|| !mod.FilesetResolver || typeof mod.FilesetResolver.forVisionTasks !== 'function') {
				throw new Error('vendored gesture bundle unusable');
			}
			function tryCreate(fileset, delegate) {
				return mod.GestureRecognizer.createFromOptions(fileset, {
					baseOptions: { modelAssetPath: MP_MODEL, delegate: delegate },
					runningMode: 'VIDEO',
					numHands: 1
				});
			}
			return mod.FilesetResolver.forVisionTasks(MP_WASM).then(function (fileset) {
				return tryCreate(fileset, 'GPU').catch(function () { return tryCreate(fileset, 'CPU'); });
			});
		}).then(function (rec) {
			gfRecognizer = rec;
			gfLoading = null;
			return rec;
		}).catch(function (err) {
			gfLoading = null;
			throw err;
		});
		return gfLoading;
	}

	// --- bindings (DOM rows, plus the contract's defaults) --------------------
	var bindings = {};
	function defaultBinding(gesture) {
		var d = GESTURE_DEFAULTS[gesture] || { action: 'none', text: '', compiled: '' };
		return { action: d.action, text: d.text || '', compiled: d.compiled || '', row: null };
	}
	function readRows() {
		bindings = {};
		for (var g = 0; g < GESTURE_ORDER.length; g++) {
			bindings[GESTURE_ORDER[g]] = defaultBinding(GESTURE_ORDER[g]);
		}
		var rows = (typeof document !== 'undefined' && document && document.querySelectorAll)
			? document.querySelectorAll('#health_gesture_rows .health_gesture_row') : [];
		for (var i = 0; i < rows.length; i++) {
			var row = rows[i];
			var gesture = row.getAttribute('data-gesture') || '';
			if (!gesture) { continue; }
			var def = GESTURE_DEFAULTS[gesture] || { action: 'none', text: '', compiled: '' };
			bindings[gesture] = {
				action: row.getAttribute('data-action') || def.action,
				text: row.getAttribute('data-text') || def.text || '',
				compiled: row.getAttribute('data-compiled') || def.compiled || '',
				row: row
			};
		}
		return bindings;
	}
	function bindingFor(gesture) {
		if (!bindings[gesture]) { bindings[gesture] = defaultBinding(gesture); }
		return bindings[gesture];
	}
	function needFaceGestures() {
		var n = bindingFor('Nod'), s = bindingFor('Shake');
		return (n.action && n.action !== 'none') || (s.action && s.action !== 'none');
	}

	// --- one camera window at a time ------------------------------------------
	var seenBars = (typeof WeakSet === 'function') ? new WeakSet() : null;
	var seenTurns = {};
	var windowActive = false;
	var windowToken = 0;
	var activeKind = '';
	var activeBar = null;
	var activeVideo = null;
	var latestBar = null;
	var windowTimers = [];
	var pendingBars = [];
	var watchRunning = false;
	var watchTimer = null;
	var activeConfirm = { label: '', streak: 0, confirmed: '' };
	var wavePrev = null;
	var headPrev = null;
	var lastFired = {};
	var faceCanvas = null;
	var faceBusy = false;

	function barSeen(bar) {
		var fresh = true;
		if (seenBars && seenBars.has(bar)) { fresh = false; }
		var turn = bar.getAttribute('data-turn') || '';
		if (fresh && turn && seenTurns[turn]) { fresh = false; }
		if (!fresh) { return false; }
		if (seenBars) { seenBars.add(bar); }
		if (turn) {
			seenTurns[turn] = 1;
			if (Object.keys(seenTurns).length > 500) { seenTurns = {}; seenTurns[turn] = 1; }
		}
		return true;
	}

	function clearWindowTimers() {
		while (windowTimers.length) { clearTimeout(windowTimers.pop()); }
	}
	function closeSession() {
		if (window.jawnosFaceGate && typeof window.jawnosFaceGate.sessionEnd === 'function') {
			try { window.jawnosFaceGate.sessionEnd(); } catch (e) { /* already closed */ }
		}
	}

	function setBarStatus(bar, text) {
		if (!bar || !bar.parentNode) { return; }
		var note = bar.nextSibling;
		if (!note || note.nodeType !== 1 || !note.classList || !note.classList.contains('guide_feedback_status')) {
			note = document.createElement('div');
			note.className = 'guide_feedback_status health_note';
			note.setAttribute('role', 'status');
			note.setAttribute('aria-live', 'polite');
			note.style.cssText = 'opacity:.65;font-size:12px;margin:-2px 0 6px 4px;';
			bar.parentNode.insertBefore(note, bar.nextSibling);
		}
		note.textContent = text || '';
	}

	function scheduleNextWindow() {
		if (windowActive) { return; }
		if (pendingBars.length && feedbackOn()) {
			windowTimers.push(setTimeout(function () { openNextPending(); }, 250));
			return;
		}
		if (watchRunning && watchWanted() && !documentHidden()) {
			if (watchTimer) { clearTimeout(watchTimer); }
			watchTimer = setTimeout(function () {
				watchTimer = null;
				if (!watchRunning || !watchWanted() || documentHidden() || windowActive) { return; }
				if (!window.jawnosFaceGate || typeof window.jawnosFaceGate.session !== 'function') {
					watchRunning = false;
					setStatus(gfT('The camera gesture is unavailable.'));
					return;
				}
				startWindow(WATCH_WINDOW_MS, null, 'watch');
			}, WATCH_WAIT_MS);
		}
	}

	function endWindow(msg) {
		var wasActive = windowActive;
		var bar = activeBar;
		windowActive = false;
		activeKind = '';
		activeBar = null;
		activeVideo = null;
		windowToken++;
		clearWindowTimers();
		closeSession();
		if (bar && msg) { setBarStatus(bar, msg); }
		if (msg) { setStatus(msg); }
		if (wasActive) { scheduleNextWindow(); }
	}

	function openNextPending() {
		if (windowActive || !feedbackOn()) { scheduleNextWindow(); return; }
		while (pendingBars.length) {
			var b = pendingBars.shift();
			if (!b || b.isConnected === false) { continue; }
			if (!b.querySelector || !b.querySelector('.help_chat_vote, .assistant_vote')) { continue; }
			latestBar = b;
			startWindow(SESSION_MS, b, 'rating');
			return;
		}
		scheduleNextWindow();
	}

	// The unified window: one session at a time. If a window is already open
	// and a verdict bar arrives, remember the bar on the open window instead of
	// asking the gate for a second session.
	function startWindow(ms, bar, kind) {
		if (windowActive) {
			if (bar && !activeBar) {
				activeBar = bar;
				activeKind = 'rating';
				setBarStatus(bar, gfT('Show 👍 or 👎 to the camera'));
			}
			return true;
		}
		if (!window.jawnosFaceGate || typeof window.jawnosFaceGate.session !== 'function') {
			return false; // the camera owner publishes no session API: dormant
		}
		if (!webglAvailable()) {
			watchRunning = false;
			if (watchTimer) { clearTimeout(watchTimer); watchTimer = null; }
			setStatus(gfT('Camera gestures need WebGL, which this window does not offer.'));
			return false;
		}
		var dur = Number(ms);
		if (!isFinite(dur) || dur <= 0) { dur = SESSION_MS; }
		windowActive = true;
		activeKind = kind || (bar ? 'rating' : 'watch');
		activeBar = bar || null;
		activeVideo = null;
		var token = ++windowToken;
		activeConfirm = { label: '', streak: 0, confirmed: '' };
		wavePrev = null;
		headPrev = null;
		setStatus(gfT('Watching for a gesture…'));
		if (bar) { setBarStatus(bar, gfT('Show 👍 or 👎 to the camera')); }
		// The gate closes itself at dur; this backstop ends our window even if
		// the session promise never settles, so no timer or state remains.
		windowTimers.push(setTimeout(function () {
			if (token !== windowToken || !windowActive) { return; }
			var hb = activeBar;
			if (hb) {
				endWindow(null);
				setBarStatus(hb, gfT('Rating window closed.'));
			} else {
				endWindow(gfT('Waiting for the next watch window…'));
			}
		}, dur + 1500));
		window.jawnosFaceGate.session(dur).then(function (video) {
			if (!windowActive || token !== windowToken) { return; }
			activeVideo = video;
			return gfLoad().then(function () {
				if (!windowActive || token !== windowToken) { return; }
				runHandLoop(token, video);
				if (needFaceGestures()) { runFaceLoop(token, video); }
			}, function () {
				if (!windowActive || token !== windowToken) { return; }
				endWindow(gfT('The gesture model is unavailable.'));
			});
		}, function () {
			if (!windowActive || token !== windowToken) { return; }
			endWindow(gfT('The camera gesture is unavailable.'));
		});
		return true;
	}

	function resetConfirm() {
		activeConfirm = { label: '', streak: 0, confirmed: '' };
	}

	function runHandLoop(token, video) {
		if (!windowActive || token !== windowToken) { return; }
		if (video && video.readyState >= 2 && gfRecognizer) {
			var result;
			try {
				result = gfRecognizer.recognizeForVideo(video, performance.now());
			} catch (e) {
				endWindow(gfT('The gesture model is unavailable.'));
				return;
			}
			var top = (result && result.gestures && result.gestures[0] && result.gestures[0][0]) || null;
			var label = top ? top.categoryName : '';
			var score = top ? top.score : 0;
			var lm = (result && result.landmarks && result.landmarks[0]) || null;
			var aspect = (video.videoWidth && video.videoHeight) ? (video.videoWidth / video.videoHeight) : 1;
			var hand = jawnosHandGesture(label, score, lm, aspect);
			if (hand === 'Open_Palm') {
				resetConfirm();
				if (lm && lm[0]) {
					var wst = jawnosWaveState(wavePrev, lm[0].x, lm[0].y, nowMs());
					wavePrev = wst;
					if (wst.wave) { wavePrev = null; dispatchGesture('Wave'); }
				} else { wavePrev = null; }
			} else {
				wavePrev = null;
				var state = jawnosGestureConfirmState(activeConfirm, hand, score, CONFIRM_SAMPLES, CONFIRM_SCORE);
				activeConfirm = state;
				if (state.confirmed) {
					resetConfirm();
					dispatchGesture(state.confirmed);
				}
			}
		}
		if (!windowActive || token !== windowToken) { return; }
		windowTimers.push(setTimeout(function () { runHandLoop(token, video); }, SAMPLE_MS));
	}

	function runFaceLoop(token, video) {
		if (!windowActive || token !== windowToken) { return; }
		var gate = window.jawnosFaceGate;
		if (!gate || typeof gate.load !== 'function') { return; }
		var loaded;
		try { loaded = gate.load(); } catch (e) { loaded = null; }
		if (!loaded || typeof loaded.then !== 'function') { return; }
		loaded.then(function (faceapi) {
			if (!windowActive || token !== windowToken) { return; }
			if (!faceapi || typeof faceapi.detectSingleFace !== 'function') { return; }
			sampleFace(token, video, faceapi);
		}).catch(function () {
			if (!windowActive || token !== windowToken) { return; }
			setNote(gfT('The face reader is unavailable, so nods and head shakes are off.'));
		});
	}

	function sampleFace(token, video, faceapi) {
		if (!windowActive || token !== windowToken) { return; }
		if (video && video.readyState >= 2 && !faceBusy) {
			faceBusy = true;
			try {
				if (!faceCanvas) { faceCanvas = document.createElement('canvas'); }
				var vw = video.videoWidth || 320;
				var vh = video.videoHeight || 240;
				var fw = 160;
				var fh = Math.max(1, Math.round(fw * vh / vw));
				faceCanvas.width = fw;
				faceCanvas.height = fh;
				var ctx = faceCanvas.getContext('2d');
				if (ctx && typeof ctx.drawImage === 'function') {
					ctx.drawImage(video, 0, 0, fw, fh);
					var opts = (typeof faceapi.TinyFaceDetectorOptions === 'function')
						? new faceapi.TinyFaceDetectorOptions({ inputSize: 160, scoreThreshold: 0.4 })
						: { inputSize: 160, scoreThreshold: 0.4 };
					faceapi.detectSingleFace(faceCanvas, opts).withFaceLandmarks().then(function (res) {
						faceBusy = false;
						if (!windowActive || token !== windowToken) { return; }
						if (!res || !res.landmarks) { headPrev = null; return; }
						var lm = res.landmarks.positions || res.landmarks._positions || [];
						var nose = lm[30];
						var box = (res.detection && res.detection.box) ? res.detection.box : null;
						if (!nose || !box || !box.width || !box.height) { headPrev = null; return; }
						var nx = (nose.x - box.x) / box.width;
						var ny = (nose.y - box.y) / box.height;
						var hs = jawnosHeadGestureState(headPrev, nx, ny, nowMs());
						headPrev = hs;
						if (hs.gesture) {
							headPrev = null;
							dispatchGesture(hs.gesture);
						}
					}, function () {
						faceBusy = false;
						headPrev = null;
					});
				} else {
					faceBusy = false;
				}
			} catch (e) {
				faceBusy = false;
				headPrev = null;
			}
		}
		if (!windowActive || token !== windowToken) { return; }
		windowTimers.push(setTimeout(function () { sampleFace(token, video, faceapi); }, FACE_SAMPLE_MS));
	}

	// --- action dispatch ------------------------------------------------------
	function pressVerdict(bar, verdict) {
		if (!bar || !bar.querySelector) { return false; }
		var span = bar.querySelector('span[verdict="' + verdict + '"]');
		if (!span) { return false; }
		setBarStatus(bar, verdict === 'good' ? gfT('Thumbs up noted.') : gfT('Thumbs down noted.'));
		span.click();
		return true;
	}

	function findVerdictBar() {
		var cands = [ activeBar, latestBar ];
		for (var c = 0; c < cands.length; c++) {
			var b = cands[c];
			if (b && b.isConnected !== false && b.querySelector && b.querySelector('span[verdict]')) { return b; }
		}
		var bars = (typeof document !== 'undefined' && document && document.querySelectorAll)
			? document.querySelectorAll('.assistant_thumbs, .help_chat_log .help_chat_vote, .help_chat_vote') : [];
		for (var i = bars.length - 1; i >= 0; i--) {
			var bar = bars[i];
			if (bar && bar.querySelector && bar.querySelector('span[verdict]')) { return bar; }
		}
		return null;
	}

	function visibleFirst(sel) {
		if (typeof document === 'undefined' || !document || !document.querySelectorAll) { return null; }
		var list = document.querySelectorAll(sel);
		for (var i = 0; i < list.length; i++) {
			var el = list[i];
			if (!el || el.hidden || el.disabled) { continue; }
			if (typeof el.getClientRects === 'function' && el.getClientRects().length === 0) { continue; }
			return el;
		}
		return null;
	}

	function wakeGuide() {
		try {
			if (typeof window.thejawnCompanionConverse === 'function') {
				window.thejawnCompanionConverse();
				return true;
			}
			if (typeof window.jawnConversationWake === 'function'
				&& document.querySelector && document.querySelector('.wind[app="help"]')) {
				window.jawnConversationWake();
				return true;
			}
			if (typeof window.assistantOpen === 'function') {
				var panel = window.assistantOpen();
				if (panel && typeof window.assistantConversationOn === 'function') { window.assistantConversationOn(panel); }
				if (panel && typeof window.assistantConversationListen === 'function') { window.assistantConversationListen(panel); }
				return true;
			}
		} catch (e) { return true; }
		return false;
	}

	function answerPending(yes) {
		var btn = visibleFirst(yes ? '.help_pending_confirm' : '.help_pending_cancel');
		if (!btn) { btn = visibleFirst(yes ? '.assistant_staged_approve' : '.assistant_staged_delete'); }
		if (btn) {
			btn.click();
			return { sync: true, ok: true };
		}
		if (typeof $ !== 'function') { return { sync: true, ok: false }; }
		$.get('/manager/help/pending', function (r) {
			var acts = (r && r.actions && r.actions.length) ? r.actions : [];
			var first = acts[0] || null;
			if (!first || !first.id) {
				setStatus(gfT('Nothing is waiting for a yes.'));
				return;
			}
			$.post(yes ? '/manager/help/pending/confirm' : '/manager/help/pending/cancel', { id: first.id }, function () {
				setStatus(yes ? gfT('Confirmed.') : gfT('Cancelled.'));
			}).fail(function () {
				setStatus(gfT('Nothing is waiting for a yes.'));
			});
		}).fail(function () {
			setStatus(gfT('Nothing is waiting for a yes.'));
		});
		return { sync: false, ok: true };
	}

	function runGuideBinding(name, binding) {
		var compiled = binding ? binding.compiled : '';
		var action = null;
		if (compiled) {
			try { action = (typeof compiled === 'string') ? JSON.parse(compiled) : compiled; }
			catch (e) { action = null; }
		}
		if (!action || typeof action !== 'object' || Array.isArray(action)) {
			setStatus(gestureStatus(name, 'That gesture has no saved action.'));
			return;
		}
		if (action.action === 'say') {
			setStatus(clip(String(action.text || ''), STATUS_MAX));
			return;
		}
		if (typeof window.helpDoAction === 'function') {
			try {
				window.helpDoAction(action, function (obs, friendly) {
					var msg = friendly || obs || 'Done.';
					setStatus(gestureStatus(name, clip(msg, STATUS_MAX)));
				});
			} catch (e) {
				setStatus(gestureStatus(name, 'The Guide could not run that here.'));
			}
			return;
		}
		setStatus(gestureStatus(name, 'The Guide could not run that here.'));
	}

	function applyAction(name, binding) {
		var action = (binding && binding.action) || 'none';
		if (action === 'none') {
			setStatus(gestureStatus(name, 'No action assigned.'));
			return;
		}
		if (action === 'rate_good' || action === 'rate_bad') {
			var bar = findVerdictBar();
			if (!bar) {
				setStatus(gestureStatus(name, 'No answer is waiting to be rated.'));
				return;
			}
			var verdict = (action === 'rate_good') ? 'good' : 'bad';
			if (!pressVerdict(bar, verdict)) {
				setStatus(gestureStatus(name, 'No answer is waiting to be rated.'));
				return;
			}
			setStatus(gestureStatus(name, 'Rated the answer.'));
			// Save battery: a verdict ends a rating window at once; the watch
			// cycle (if on) resumes from scheduleNextWindow().
			if (windowActive && activeBar === bar) { endWindow(null); }
			return;
		}
		if (action === 'wake') {
			if (wakeGuide()) { setStatus(gestureStatus(name, 'Woke the Guide.')); }
			else { setStatus(gestureStatus(name, 'The Guide is not available here.')); }
			return;
		}
		if (action === 'close_all') {
			if (typeof window.close_all === 'function') { window.close_all(); }
			else if (typeof window.fuck_you === 'function') { window.fuck_you(); }
			setStatus(gestureStatus(name, 'Closed all windows.'));
			return;
		}
		if (action === 'yes' || action === 'no') {
			var yes = (action === 'yes');
			var res = answerPending(yes);
			if (res.sync) {
				setStatus(gestureStatus(name, res.ok ? (yes ? 'Confirmed.' : 'Cancelled.') : 'Nothing is waiting for a yes.'));
			} else {
				setStatus(gestureStatus(name, yes ? 'Confirmed.' : 'Cancelled.'));
			}
			return;
		}
		if (action === 'guide') {
			runGuideBinding(name, binding);
			return;
		}
		setStatus(gestureStatus(name, 'No action assigned.'));
	}

	function dispatchGesture(name) {
		if (!windowActive || documentHidden()) { return; }
		var t = nowMs();
		if (lastFired[name] && (t - lastFired[name]) < COOLDOWN_MS) { return; }
		lastFired[name] = t;
		var binding = bindingFor(name);
		applyAction(name, binding);
	}

	// --- watching for fresh verdict bars --------------------------------------
	function consider(node) {
		if (!feedbackOn() || !node || node.nodeType !== 1) { return; }
		var bar = null;
		if (node.matches && node.matches('.assistant_thumbs')) { bar = node; }
		else if (node.matches && node.matches('.help_chat_vote')) { bar = node.parentNode; }
		if (!bar && node.querySelector) {
			bar = node.querySelector('.assistant_thumbs')
				|| (node.querySelector('.help_chat_vote') ? node : null);
		}
		if (!bar || !bar.querySelector || !bar.querySelector('.help_chat_vote, .assistant_vote')) { return; }
		if (windowActive) {
			if (activeKind === 'watch' && !activeBar && barSeen(bar)) {
				latestBar = bar;
				activeBar = bar;
				activeKind = 'rating';
				setBarStatus(bar, gfT('Show 👍 or 👎 to the camera'));
				return;
			}
			if (pendingBars.indexOf(bar) < 0 && !(seenBars && seenBars.has(bar)) && pendingBars.length < 4) {
				pendingBars.push(bar);
			}
			return;
		}
		if (!barSeen(bar)) { return; }
		latestBar = bar;
		startWindow(SESSION_MS, bar, 'rating');
	}

	function scanExisting() {
		if (!document.querySelectorAll) { return; }
		var bars = document.querySelectorAll('.assistant_thumbs, .help_chat_log > div');
		for (var i = 0; i < bars.length; i++) { consider(bars[i]); }
	}

	function observeLogs() {
		if (!window.MutationObserver) { return; }
		var mo = new MutationObserver(function (muts) {
			for (var m = 0; m < muts.length; m++) {
				var added = muts[m].addedNodes || [];
				for (var n = 0; n < added.length; n++) { consider(added[n]); }
			}
			syncStatusDom();
		});
		mo.observe(document.body, { childList: true, subtree: true });
	}

	// --- the Guide panel's switches and assignment rows -----------------------
	function bindToggles() {
		if (typeof $ !== 'function') { return; }
		// Camera feedback rating toggle (existing behaviour, unchanged route).
		$(document).on('change', '#health_guide_camera_feedback', function () {
			var box = this;
			var value = $(box).is(':checked') ? 'on' : 'off';
			if (value === 'off' && windowActive && activeKind === 'rating') { endWindow(null); }
			$.post('/manager/intelligence/guide', { op: 'guide_camera_feedback', value: value }, function (r) {
				window.jawnos_guide_camera_feedback = jawnosFeedbackTogglePatch(r);
				if (!window.jawnos_guide_camera_feedback && windowActive && activeKind === 'rating') { endWindow(null); }
			}, 'json').fail(function () {
				$(box).prop('checked', !!window.jawnos_guide_camera_feedback);
			});
		});
		// Gesture watch toggle: short duty-cycled windows.
		$(document).on('change', '#health_guide_gestures_watch', function () {
			var box = this;
			var value = $(box).is(':checked') ? 'on' : 'off';
			if (value === 'off') {
				// Optimistic off: stop the cycle and close any window at once.
				window.jawnos_guide_gestures_watch = 0;
				stopWatch();
			}
			$.post('/manager/intelligence/guide', { op: 'guide_gestures_watch', value: value }, function (r) {
				var on = jawnosFeedbackTogglePatch(r);
				window.jawnos_guide_gestures_watch = on;
				if (on) { startWatch(); } else { stopWatch(); }
			}, 'json').fail(function () {
				window.jawnos_guide_gestures_watch = $(box).is(':checked') ? 0 : 1;
				$(box).prop('checked', !!window.jawnos_guide_gestures_watch);
				if (window.jawnos_guide_gestures_watch) { startWatch(); } else { stopWatch(); }
			});
		});
		// Save binding: POST the row's gesture/action/text and keep the row's
		// data-* attributes (including compiled) in step with the reply.
		$(document).on('click', '.guide_gesture_save', function () {
			var btn = this;
			var row = (btn.closest) ? btn.closest('.health_gesture_row') : null;
			if (!row) { return; }
			var gesture = row.getAttribute('data-gesture') || '';
			var select = row.querySelector ? row.querySelector('.guide_gesture_action') : null;
			var input = row.querySelector ? row.querySelector('.guide_gesture_text') : null;
			var action = select ? (select.value || 'none') : 'none';
			var text = input ? (input.value || '') : '';
			setNote(gfT('Saving…'));
			$.post('/manager/intelligence/gesture', { gesture: gesture, action: action, text: text }, function (r) {
				if (!r || !r.ok) {
					setNote((r && r.error) ? String(r.error) : gfT('The gesture could not be saved.'));
					setStatus((r && r.error) ? String(r.error) : gfT('The gesture could not be saved.'));
					return;
				}
				var gotAction = r.action || action;
				var gotText = (r.text == null) ? text : String(r.text);
				var gotCompiled = (r.compiled == null) ? '' : (typeof r.compiled === 'string' ? r.compiled : JSON.stringify(r.compiled));
				row.setAttribute('data-action', gotAction);
				row.setAttribute('data-text', gotText);
				row.setAttribute('data-compiled', gotCompiled);
				if (input) { input.value = gotText; }
				if (select) { select.value = gotAction; }
				if (Array.isArray(r.rows)) {
					for (var i = 0; i < r.rows.length; i++) {
						var rr = r.rows[i];
						if (!rr || !rr.gesture) { continue; }
						var el = row.parentNode ? row.parentNode.querySelector('.health_gesture_row[data-gesture="' + rr.gesture + '"]') : null;
						if (!el) { continue; }
						el.setAttribute('data-action', rr.action || 'none');
						el.setAttribute('data-text', rr.text == null ? '' : String(rr.text));
						var rc = rr.compiled == null ? '' : (typeof rr.compiled === 'string' ? rr.compiled : JSON.stringify(rr.compiled));
						el.setAttribute('data-compiled', rc);
						var rs = el.querySelector ? el.querySelector('.guide_gesture_action') : null;
						var ri = el.querySelector ? el.querySelector('.guide_gesture_text') : null;
						if (rs) { rs.value = rr.action || 'none'; }
						if (ri && rr.text != null) { ri.value = String(rr.text); }
					}
				}
				readRows();
				setNote(gfT('Saved.'));
				setStatus(gfT('Saved.'));
			}, 'json').fail(function (xhr) {
				var err = (xhr && xhr.responseJSON && xhr.responseJSON.error)
					? String(xhr.responseJSON.error) : gfT('The gesture could not be saved.');
				setNote(err);
				setStatus(err);
			});
		});
	}

	// --- watch duty cycle -----------------------------------------------------
	function startWatch() {
		if (!watchWanted()) { stopWatch(); return; }
		watchRunning = true;
		if (documentHidden()) {
			setStatus(gfT('Watching is paused.'));
			return;
		}
		if (windowActive) { return; }
		if (watchTimer) { clearTimeout(watchTimer); watchTimer = null; }
		if (!window.jawnosFaceGate || typeof window.jawnosFaceGate.session !== 'function') {
			watchRunning = false;
			setStatus(gfT('The camera gesture is unavailable.'));
			return;
		}
		startWindow(WATCH_WINDOW_MS, null, 'watch');
	}

	function stopWatch() {
		watchRunning = false;
		if (watchTimer) { clearTimeout(watchTimer); watchTimer = null; }
		while (pendingBars.length) { pendingBars.pop(); }
		if (windowActive) { endWindow(null); }
		updateIdleStatus();
	}

	function updateIdleStatus() {
		if (windowActive) { return; }
		if (watchWanted()) {
			if (documentHidden()) { setStatus(gfT('Watching is paused.')); }
			return;
		}
		setStatus(gfT('Camera gestures are off.'));
		syncStatusDom();
	}

	function bindVisibility() {
		if (typeof document === 'undefined' || !document || typeof document.addEventListener !== 'function') { return; }
		document.addEventListener('visibilitychange', function () {
			if (documentHidden()) {
				if (watchTimer) { clearTimeout(watchTimer); watchTimer = null; }
				if (windowActive) { endWindow(null); }
				if (watchRunning) { setStatus(gfT('Watching is paused.')); }
			} else if (watchRunning && watchWanted() && !windowActive) {
				startWatch();
			}
		});
	}

	function start() {
		readRows();
		bindToggles();
		observeLogs();
		scanExisting();
		bindVisibility();
		if (watchWanted() && !documentHidden()) { startWatch(); }
		else { updateIdleStatus(); }
	}

	if (typeof document !== 'undefined' && document) {
		if (document.readyState === 'loading') {
			document.addEventListener('DOMContentLoaded', start);
		} else {
			start();
		}
	}
})();

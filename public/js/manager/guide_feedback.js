/* Camera gestures for the Guide: the gesture engine, bindings and status.

   Two switches in the Guide panel (Intelligence) drive this script:

   - "Rate answers with a camera gesture" (window.jawnos_guide_camera_feedback)
     opens one short rating window (7 s) when a fresh verdict bar appears under
     a Guide answer; for RATING_OVERRIDE_MS after each answer (followups
     included) the thumbs rate whatever they are assigned, then their
     assigned actions resume. Thumb_Up / Thumb_Down press that bar's own
     verdict span, so the page's own click handler still POSTs
     /manager/help/feedback.
   - "Watch for camera gestures" (window.jawnos_guide_gestures_watch) keeps
     the shared camera open continuously while the switch is on and the page is
     visible, or while hidden when the desktop/adaptive Jawn is on the glass
     (the same rule eye tracking uses for its camera hold). A named 'gesture'
     hold and one persistent watch window keep the light steady instead of
     stopping between checks. Off means no window and no camera.

   Seven gestures were recognised locally and assigned to actions in the panel:
   Thumb_Up, Thumb_Down, Wave, Middle_Finger, A_OK, Nod, Shake. Eight more
   joined them: Peace (the two-finger V), Vulcan (live long and prosper: all
   four fingers up and the thumb out, opened between middle and ring),
   holding up 1, 3, 4 or 5 fingers, Smile, and Gasp. Four more joined them:
   Point_Head, Point_Eyes and Point_Mouth (the index fingertip at that face
   feature) and Face_Hold (both hands holding the face; the recognizer runs
   with two hands for it). Thumb_Up and
   Thumb_Down come from the vendored MediaPipe Gesture Recognizer's own labels;
   Middle_Finger, A_OK, Peace, Vulcan and the finger counts are derived from
   its 21 hand landmarks; Wave is an
   Open_Palm hand oscillating sideways; Nod and Shake are nose-tip motion read
   from face-api landmarks through window.jawnosFaceGate.load(), and Smile
   and Gasp are the mouth's shape in those same landmarks. The face loop
   publishes its latest face in normalized frame coordinates
   (jawnosFaceFrame) for the pointing and face-hold checks in the hand
   loop. Motion and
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
	var WATCH_SESSION_MS = 30000;   // one session request; the gesture hold keeps it open
	var TRAIN_WINDOW_MS = 8000;     // one training window
	var SAMPLE_MS = 120;            // hand sampling, ~8 Hz
	var FACE_SAMPLE_MS = 250;       // face landmark sampling, ~4 Hz
	var CONFIRM_SAMPLES = 2;
	var CONFIRM_SCORE = 0.6;        // built-in thumb scores hover ~0.62-0.68 on a laptop webcam; landmark holds pass 0.9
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

	var GESTURE_ORDER = [ 'Thumb_Up', 'Thumb_Down', 'Wave', 'Middle_Finger', 'A_OK', 'Nod', 'Shake', 'Peace', 'Vulcan', 'Fingers_1', 'Fingers_3', 'Fingers_4', 'Fingers_5', 'Smile', 'Gasp', 'Point_Head', 'Point_Eyes', 'Point_Mouth', 'Face_Hold' ];
	// Static holds: the same label in a row at CONFIRM_SCORE confirms. Wave,
	// Nod and Shake are motion one-shots and are not in this set; Fingers_5
	// confirms through the palm-hold path in runHandLoop at a longer streak.
	var STATIC_GESTURES = {
		Thumb_Up: 1, Thumb_Down: 1, Middle_Finger: 1, A_OK: 1, Peace: 1, Vulcan: 1,
		Fingers_1: 1, Fingers_3: 1, Fingers_4: 1, Fingers_5: 1, Smile: 1, Gasp: 1,
		Point_Head: 1, Point_Eyes: 1, Point_Mouth: 1, Face_Hold: 1
	};
	var GESTURE_LABELS = {
		Thumb_Up: 'Thumbs up', Thumb_Down: 'Thumbs down', Wave: 'Wave hello',
		Middle_Finger: 'Middle finger', A_OK: 'A-OK', Nod: 'Nod yes', Shake: 'Shake head no',
		Peace: 'Peace sign', Vulcan: 'Live long and prosper',
		Fingers_1: 'Hold up 1 finger', Fingers_3: 'Hold up 3 fingers',
		Fingers_4: 'Hold up 4 fingers', Fingers_5: 'Hold up 5 fingers',
		Smile: 'Smile', Gasp: 'Gasp',
		Point_Head: 'Point at my head', Point_Eyes: 'Point at my eyes',
		Point_Mouth: 'Point at my mouth', Face_Hold: 'Hold my face in both hands'
	};
	var GESTURE_DEFAULTS = {
		Thumb_Up: { action: 'rate_good', text: '', compiled: '' },
		Thumb_Down: { action: 'rate_bad', text: '', compiled: '' },
		Wave: { action: 'wake', text: '', compiled: '' },
		Middle_Finger: { action: 'close_all', text: '', compiled: '' },
		A_OK: { action: 'none', text: '', compiled: '' },
		Nod: { action: 'yes', text: '', compiled: '' },
		Shake: { action: 'no', text: '', compiled: '' },
		Peace: { action: 'none', text: '', compiled: '' },
		Vulcan: { action: 'none', text: '', compiled: '' },
		Fingers_1: { action: 'none', text: '', compiled: '' },
		Fingers_3: { action: 'none', text: '', compiled: '' },
		Fingers_4: { action: 'none', text: '', compiled: '' },
		Fingers_5: { action: 'none', text: '', compiled: '' },
		Smile: { action: 'none', text: '', compiled: '' },
		Gasp: { action: 'none', text: '', compiled: '' },
		Point_Head: { action: 'none', text: '', compiled: '' },
		Point_Eyes: { action: 'none', text: '', compiled: '' },
		Point_Mouth: { action: 'none', text: '', compiled: '' },
		Face_Hold: { action: 'none', text: '', compiled: '' }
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
	function shutterClosed() { return !!window.jawnos_camera_shutter; }
	// The gesture windows pause on a hidden page, except while the desktop or
	// adaptive Jawn is on the glass: the shared camera stays open for it and the
	// gestures ride the same stream, so a minimized WebUI keeps watching. A
	// closed privacy shutter pauses them anywhere.
	function documentHidden() {
		if (typeof window.jawnosCompanionCameraAllowed === 'function') {
			return !window.jawnosCompanionCameraAllowed();
		}
		return !!(typeof document !== 'undefined' && document
			&& (document.hidden || document.visibilityState === 'hidden'));
	}
	function cameraBlocked() { return shutterClosed() || documentHidden(); }

	// --- pure seams (exported on window for the tests) -----------------------

	// The static-gesture confirmation state machine: the same label must appear
	// `need` times at or above `min` before it confirms exactly once. Static
	// holds are the hand holds and the face holds (STATIC_GESTURES); any other
	// label breaks the streak, but an empty sample (no hand / no face this
	// frame) merely holds it, so one flickered frame cannot discard a hold
	// that is already forming.
	function jawnosGestureConfirmState(prev, name, score, need, min) {
		prev = (prev && typeof prev === 'object') ? prev : {};
		need = Math.max(1, parseInt(need, 10) || CONFIRM_SAMPLES);
		min = (typeof min === 'number' && isFinite(min)) ? min : CONFIRM_SCORE;
		var staticLabel = STATIC_GESTURES[name] ? name : '';
		if (!staticLabel && !name && prev.label && STATIC_GESTURES[prev.label]) {
			return { label: prev.label, streak: parseInt(prev.streak, 10) || 0, confirmed: '' };
		}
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

	// Pure: a trained confirm floor from held samples of one gesture: just
	// under the weakest sample seen, bounded to [0.5, CONFIRM_SCORE], or
	// null when fewer than three usable samples were caught.
	function jawnosTrainFloor(scores) {
		if (!scores || scores.length < 3) { return null; }
		var min = Infinity;
		for (var i = 0; i < scores.length; i++) {
			var s = Number(scores[i]);
			if (!isFinite(s) || s < 0.5) { continue; }
			if (s < min) { min = s; }
		}
		if (!isFinite(min)) { return null; }
		var f = Math.min(CONFIRM_SCORE, Math.max(0.5, min - 0.04));
		return Math.round(f * 100) / 100;
	}
	// Pure: trained thresholds for the landmark gestures, from held samples:
	// the extension ratio / mouth raise / mouth open train just under the
	// weakest held sample; the pointing radius trains just over the
	// farthest held sample. Each is bounded to its sane range, or null
	// with fewer than three usable samples.
	function jawnosTrainBound(values, useMax, factor, lo, hi) {
		if (!values || values.length < 3) { return null; }
		var best = useMax ? -Infinity : Infinity;
		for (var i = 0; i < values.length; i++) {
			var v = Number(values[i]);
			if (!isFinite(v)) { continue; }
			if (useMax ? (v > best) : (v < best)) { best = v; }
		}
		if (!isFinite(best)) { return null; }
		var t = Math.min(hi, Math.max(lo, best * factor));
		return Math.round(t * 100) / 100;
	}
	function jawnosTrainExt(values) { return jawnosTrainBound(values, false, 0.92, 0.98, 1.12); }
	function jawnosTrainRaise(values) { return jawnosTrainBound(values, false, 0.85, 0.03, 0.12); }
	function jawnosTrainOpen(values) { return jawnosTrainBound(values, false, 0.85, 0.22, 0.42); }
	function jawnosTrainRadius(values) { return jawnosTrainBound(values, true, 1.25, 0.9, 2.2); }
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
	// How extended one finger reads: the smaller of its tip-to-wrist ratios
	// against PIP and MCP (1.0 = tip level with the joint). Training samples
	// collect this per finger; detection compares it to the row's ext.
	function jawnosFingerRatio(lm, tip, pip, mcp, aspect) {
		if (!lm || !lm[0] || !lm[tip] || !lm[pip] || !lm[mcp]) { return 0; }
		var dt = handDist(lm[0], lm[tip], aspect);
		var dp = handDist(lm[0], lm[pip], aspect);
		var dm = handDist(lm[0], lm[mcp], aspect);
		if (!dp || !dm || !isFinite(dt)) { return 0; }
		return Math.min(dt / dp, dt / dm);
	}
	function fingerExtended(lm, tip, pip, mcp, aspect, extT) {
		if (extT && isFinite(extT)) { return jawnosFingerRatio(lm, tip, pip, mcp, aspect) > extT; }
		var dt = handDist(lm[0], lm[tip], aspect);
		var dp = handDist(lm[0], lm[pip], aspect);
		var dm = handDist(lm[0], lm[mcp], aspect);
		return dt > dp * 1.08 && dt > dm * 1.10;
	}
	// The thumb extended out of the palm: tip (4) well past the thumb's own
	// knuckles (2, 3) measured from the wrist. A folded thumb held over the
	// palm stays near the knuckles and fails both.
	function thumbExtended(lm, aspect) {
		var dt = handDist(lm[0], lm[4], aspect);
		return dt > handDist(lm[0], lm[2], aspect) * 1.18 && dt > handDist(lm[0], lm[3], aspect) * 1.10;
	}
	// Pure: the action a Save must post for this row. Typed text saves as
	// `guide` only when the picker was left exactly as the row loaded
	// (`loadedAction`): typing an instruction beside the untouched default
	// is the common case, while deliberately changing the picker to a
	// built-in (e.g. back to Close all windows, text still in the box as a
	// note) is respected. Without text the pick stands.
	function jawnosGestureSaveAction(action, text, loadedAction) {
		var t = (text == null) ? '' : String(text);
		if (!t.replace(/^\s+|\s+$/g, '')) {
			// Blanking the text of a guide row clears it to Do nothing
			// (a guide action with no instruction cannot save at all).
			return action === 'guide' ? 'none' : (action || 'none');
		}
		var loaded = loadedAction || '';
		return (action !== 'guide' && loaded && action === loaded) ? 'guide' : (action || 'none');
	}
	function gestureTextNorm(s) {
		return String(s == null ? '' : s).replace(/\s+/g, ' ').replace(/^ | $/g, '').toLowerCase();
	}
	// Pure: the built-in action whose on-screen name the typed text exactly
	// matches ("close all windows" -> close_all), or '' — typing a built-in's
	// name chooses it deterministically instead of re-rolling a model
	// compile on every save.
	function jawnosGestureBuiltinForText(text, options) {
		var want = gestureTextNorm(text);
		if (!want || !options) { return ''; }
		for (var i = 0; i < options.length; i++) {
			var o = options[i];
			if (o && o[0] && o[0] !== 'guide' && gestureTextNorm(o[1]) === want) { return o[0]; }
		}
		return '';
	}
	// Pure: the compiled action name in a save reply's compiled JSON, or ''.
	function jawnosGestureCompiledName(compiled) {
		try {
			var a = (typeof compiled === 'string') ? JSON.parse(compiled) : compiled;
			return (a && typeof a === 'object' && a.action) ? String(a.action) : '';
		} catch (e) { return ''; }
	}
	// Pure: while the rating override is live (a fresh answer was rated-
	// windowed in the last RATING_OVERRIDE_MS, followups included), the
	// thumbs mean rate regardless of their assigned actions; afterwards
	// (or with the rating switch off) they fall back to their bindings.
	function jawnosRatingOverride(name, ratingOn, now, until) {
		if (!ratingOn || !(now < until)) { return ''; }
		if (name === 'Thumb_Up') { return 'rate_good'; }
		if (name === 'Thumb_Down') { return 'rate_bad'; }
		return '';
	}
	// Pure: one hand sample as { gesture, score }. Landmark-derived holds
	// (Middle_Finger, A_OK, Peace, Vulcan, the finger counts) carry a fixed
	// LANDMARK_SCORE, never the recognizer's top-category score: that score
	// describes a different label (often None or Closed_Fist for a middle
	// finger), and feeding it to the confirm machine meant derived holds
	// almost never reached the 0.7 floor, so they never fired. Built-in
	// labels keep their own score. An open palm stays 'Open_Palm' for the
	// wave machine; runHandLoop confirms a still open palm as Fingers_5.
	var LANDMARK_SCORE = 0.9;
	function jawnosHandSample(label, score, landmarks, aspect, faceFrame, calib) {
		aspect = (typeof aspect === 'number' && isFinite(aspect) && aspect > 0) ? aspect : 1;
		score = (typeof score === 'number' && isFinite(score)) ? score : 0;
		var lm = (landmarks && typeof landmarks.length === 'number' && landmarks.length >= 21) ? landmarks : null;
		if (lm) {
			var wrist = lm[0];
			var scale = Math.max(1e-6, handDist(wrist, lm[9], aspect));
			var extT = (calib && isFinite(calib.ext) && calib.ext >= 0.95 && calib.ext <= 1.2) ? calib.ext : null;
			var indexExt = fingerExtended(lm, 8, 6, 5, aspect, extT);
			var middleExt = fingerExtended(lm, 12, 10, 9, aspect, extT);
			var ringExt = fingerExtended(lm, 16, 14, 13, aspect, extT);
			var pinkyExt = fingerExtended(lm, 20, 18, 17, aspect, extT);
			var thumbExt = thumbExtended(lm, aspect);
			// Middle finger: only the middle finger out, thumb either way.
			if (middleExt && !indexExt && !ringExt && !pinkyExt) { return { gesture: 'Middle_Finger', score: LANDMARK_SCORE }; }
			// The same hold seen comparatively: the middle tip reaches clearly
			// farther from the wrist than every other fingertip, even when the
			// strict extension ratios above miss it (a foreshortened middle
			// finger next to a thumb-folded index). This must win over
			// Fingers_1, which a stray index extension would otherwise claim.
			var tipI = handDist(wrist, lm[8], aspect), tipM = handDist(wrist, lm[12], aspect);
			var tipR = handDist(wrist, lm[16], aspect), tipP = handDist(wrist, lm[20], aspect);
			if (tipM > tipI * 1.12 && tipM > tipR * 1.12 && tipM > tipP * 1.12 && handDist(wrist, lm[10], aspect) < tipM) { return { gesture: 'Middle_Finger', score: LANDMARK_SCORE }; }
			// A-OK: thumb tip touches index tip, the other three fingers out.
			var pinch = handDist(lm[4], lm[8], aspect);
			if (pinch <= scale * 0.45 && middleExt && ringExt && pinkyExt) { return { gesture: 'A_OK', score: LANDMARK_SCORE }; }
			var allFour = indexExt && middleExt && ringExt && pinkyExt;
			if (allFour && thumbExt) {
				// Vulcan: the live-long-and-prosper split - a wide gap opened
				// between the middle and ring tips, wider than both neighbours.
				var gapMR = handDist(lm[12], lm[16], aspect);
				var gapIM = handDist(lm[8], lm[12], aspect);
				var gapRP = handDist(lm[16], lm[20], aspect);
				if (gapMR > Math.max(gapIM, gapRP) * 1.7 && gapMR > scale * 0.5) { return { gesture: 'Vulcan', score: LANDMARK_SCORE }; }
				// A plain open palm, unless the recognizer confidently says fist.
				if (label !== 'Closed_Fist' && (label === 'Open_Palm' || !label || score < 0.5)) { return { gesture: 'Open_Palm', score: LANDMARK_SCORE }; }
				if (label === 'Open_Palm' && score >= 0.5) { return { gesture: 'Open_Palm', score: score }; }
			}
			if (allFour && !thumbExt) { return { gesture: 'Fingers_4', score: LANDMARK_SCORE }; }
			if (indexExt && middleExt && ringExt && !pinkyExt && !thumbExt) { return { gesture: 'Fingers_3', score: LANDMARK_SCORE }; }
			if (indexExt && middleExt && !ringExt && !pinkyExt && !thumbExt) { return { gesture: 'Peace', score: LANDMARK_SCORE }; }
			if (indexExt && !middleExt && !ringExt && !pinkyExt && !thumbExt) {
				// Pointing at a face feature beats the plain count when the
				// fingertip is at that feature in the shared frame.
				if (faceFrame) {
					var pg = jawnosFacePointGesture(lm[8], faceFrame, calib && calib.radii);
					if (pg) { return { gesture: pg, score: LANDMARK_SCORE }; }
				}
				return { gesture: 'Fingers_1', score: LANDMARK_SCORE };
			}
		}
		if ((label === 'Thumb_Up' || label === 'Thumb_Down') && score >= 0.5) { return { gesture: label, score: score }; }
		// With landmarks in hand they are authoritative for the finger holds:
		// a Pointing_Up/Victory/Open_Palm label must not relabel a landmark
		// frame that matched no hold (that read a middle finger as
		// Fingers_1). The built-ins stand in only when landmarks are absent.
		if (!lm && label === 'Victory' && score >= 0.5) { return { gesture: 'Peace', score: score }; }
		if (!lm && label === 'Pointing_Up' && score >= 0.5) { return { gesture: 'Fingers_1', score: score }; }
		if (!lm && label === 'Open_Palm' && score >= 0.5) { return { gesture: 'Open_Palm', score: score }; }
		return { gesture: '', score: 0 };
	}
	// Pure: which hand gesture does this sample show? (Name only; see
	// jawnosHandSample for the score the confirm machine must use.)
	function jawnosHandGesture(label, score, landmarks, aspect) {
		return jawnosHandSample(label, score, landmarks, aspect).gesture;
	}
	// Pure: the face hold in one 68-landmark sample (face-api order), or ''.
	// Mouth corners 48/54, top lip 51, bottom lip 57. A gasp opens the mouth
	// far taller than wide; a smile lifts the corners above the top lip
	// (image y grows downward, so a smile's corners sit at a smaller y than
	// the lip's centre) while the mouth stays comparatively shut.
	// Pure: the mouth metrics of one 68-landmark sample: openness (lip
	// distance over mouth width) and corner raise (corners above the top
	// lip, in mouth widths; image y grows downward).
	function jawnosFaceMouthMetrics(positions) {
		if (!positions || typeof positions.length !== 'number' || positions.length < 68) { return null; }
		var lc = positions[48], rc = positions[54], top = positions[51], bot = positions[57];
		if (!lc || !rc || !top || !bot) { return null; }
		var width = Math.sqrt(Math.pow(Number(rc.x) - Number(lc.x), 2) + Math.pow(Number(rc.y) - Number(lc.y), 2));
		if (!isFinite(width) || width <= 0) { return null; }
		return {
			open: Math.abs(Number(bot.y) - Number(top.y)) / width,
			raise: (Number(top.y) - (Number(lc.y) + Number(rc.y)) / 2) / width
		};
	}
	function jawnosFaceExpressionFromMetrics(m, calib) {
		if (!m) { return ''; }
		var openT = (calib && isFinite(calib.open) && calib.open >= 0.2 && calib.open <= 0.5) ? calib.open : 0.38;
		var raiseT = (calib && isFinite(calib.raise) && calib.raise >= 0.03 && calib.raise <= 0.15) ? calib.raise : 0.07;
		if (m.open >= openT) { return 'Gasp'; }
		if (m.raise >= raiseT && m.open >= 0.08) { return 'Smile'; }
		return '';
	}
	function jawnosFaceExpression(positions, calib) {
		return jawnosFaceExpressionFromMetrics(jawnosFaceMouthMetrics(positions), calib);
	}
	// Pure: the face in normalized frame coordinates, from one 68-landmark
	// sample drawn on a fw x fh canvas with detection box `box` (same
	// canvas units). Hand landmarks are already normalized, so both live
	// in the same frame for the pointing and face-hold checks below.
	function jawnosFaceFrame(positions, fw, fh, box) {
		if (!positions || typeof positions.length !== 'number' || positions.length < 68) { return null; }
		if (!fw || !fh || !box || !box.width || !box.height) { return null; }
		function np(i) { var p = positions[i]; return p ? { x: Number(p.x) / fw, y: Number(p.y) / fh } : null; }
		function avg(idxs) {
			var sx = 0, sy = 0, n = 0;
			for (var k = 0; k < idxs.length; k++) { var p = np(idxs[k]); if (p) { sx += p.x; sy += p.y; n++; } }
			return n ? { x: sx / n, y: sy / n } : null;
		}
		var boxN = { x: Number(box.x) / fw, y: Number(box.y) / fh, width: Number(box.width) / fw, height: Number(box.height) / fh };
		return {
			box: boxN, width: boxN.width,
			head: { x: boxN.x + boxN.width / 2, y: boxN.y },
			eyes: [avg([36, 37, 38, 39, 40, 41]), avg([42, 43, 44, 45, 46, 47])],
			mouth: avg([48, 51, 54, 57])
		};
	}
	// Pure: which face feature is this fingertip (normalized) pointing at?
	// The nearest target within a face-width-scaled radius wins; '' otherwise.
	function jawnosFacePointGesture(tip, face, radii) {
		if (!tip || !face || !face.width) { return ''; }
		var targets = [
			['Point_Head', face.head, 0.34],
			['Point_Eyes', face.eyes && face.eyes[0], 0.26],
			['Point_Eyes', face.eyes && face.eyes[1], 0.26],
			['Point_Mouth', face.mouth, 0.26]
		];
		var best = '', bestRatio = Infinity;
		for (var i = 0; i < targets.length; i++) {
			var t = targets[i][1];
			if (!t) { continue; }
			var rad = (radii && isFinite(radii[targets[i][0]])) ? radii[targets[i][0]] : 1;
			var d = Math.sqrt(Math.pow(Number(tip.x) - Number(t.x), 2) + Math.pow(Number(tip.y) - Number(t.y), 2));
			var ratio = d / (face.width * targets[i][2] * rad);
			if (ratio < bestRatio) { bestRatio = ratio; best = targets[i][0]; }
		}
		return bestRatio <= 1 ? best : '';
	}
	// Pure: this fingertip's distance ratio to one named feature (the
	// training sample for a radius learns from these).
	function jawnosFacePointRatio(tip, face, gesture, radii) {
		if (!tip || !face || !face.width) { return Infinity; }
		var targets = {
			Point_Head: [[face.head, 0.34]],
			Point_Eyes: [[face.eyes && face.eyes[0], 0.26], [face.eyes && face.eyes[1], 0.26]],
			Point_Mouth: [[face.mouth, 0.26]]
		};
		var list = targets[gesture] || [];
		var rad = (radii && isFinite(radii[gesture])) ? radii[gesture] : 1;
		var best = Infinity;
		for (var i = 0; i < list.length; i++) {
			var t = list[i][0];
			if (!t) { continue; }
			var d = Math.sqrt(Math.pow(Number(tip.x) - Number(t.x), 2) + Math.pow(Number(tip.y) - Number(t.y), 2));
			var ratio = d / (face.width * list[i][1] * rad);
			if (ratio < best) { best = ratio; }
		}
		return best;
	}
	// Pure: both hands holding the face? Two hand landmark sets (normalized)
	// whose centroids sit on opposite sides of the face centre inside the
	// face box (expanded a little), fingers pointing up from each palm.
	function jawnosFaceHoldGesture(hands, face) {
		if (!hands || hands.length < 2 || !face || !face.box) { return ''; }
		function cent(lm) {
			if (!lm || lm.length < 21) { return null; }
			var sx = 0, sy = 0;
			for (var i = 0; i < lm.length; i++) { sx += Number(lm[i].x); sy += Number(lm[i].y); }
			return { x: sx / lm.length, y: sy / lm.length };
		}
		function tips(lm) {
			var idx = [8, 12, 16, 20], sx = 0, sy = 0;
			for (var i = 0; i < idx.length; i++) { sx += Number(lm[idx[i]].x); sy += Number(lm[idx[i]].y); }
			return { x: sx / idx.length, y: sy / idx.length };
		}
		var ca = cent(hands[0]), cb = cent(hands[1]);
		if (!ca || !cb) { return ''; }
		var b = face.box, w = face.width || b.width, cx = b.x + b.width / 2;
		if ((ca.x - cx) * (cb.x - cx) >= 0) { return ''; }
		function inside(c) {
			return c.x >= b.x - w * 0.3 && c.x <= b.x + b.width + w * 0.3
				&& c.y >= b.y - b.height * 0.25 && c.y <= b.y + b.height * 1.1;
		}
		if (!inside(ca) || !inside(cb)) { return ''; }
		if (tips(hands[0]).y > ca.y + 0.02 || tips(hands[1]).y > cb.y + 0.02) { return ''; }
		return 'Face_Hold';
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
	window.jawnosHandSample = jawnosHandSample;
	window.jawnosFaceExpression = jawnosFaceExpression;
	window.jawnosFaceFrame = jawnosFaceFrame;
	window.jawnosFacePointGesture = jawnosFacePointGesture;
	window.jawnosFaceHoldGesture = jawnosFaceHoldGesture;
	window.jawnosRatingOverride = jawnosRatingOverride;
	window.jawnosTrainFloor = jawnosTrainFloor;
	window.jawnosTrainExt = jawnosTrainExt;
	window.jawnosTrainRaise = jawnosTrainRaise;
	window.jawnosTrainOpen = jawnosTrainOpen;
	window.jawnosTrainRadius = jawnosTrainRadius;
	window.jawnosFingerRatio = jawnosFingerRatio;
	window.jawnosFaceMouthMetrics = jawnosFaceMouthMetrics;
	window.jawnosFacePointRatio = jawnosFacePointRatio;
		window.jawnosGestureSaveAction = jawnosGestureSaveAction;
	window.jawnosGestureBuiltinForText = jawnosGestureBuiltinForText;
	window.jawnosGestureCompiledName = jawnosGestureCompiledName;
	window.jawnosWaveState = jawnosWaveState;
	window.jawnosHeadGestureState = jawnosHeadGestureState;

	// --- status lines ---------------------------------------------------------
	var lastStatusText = '';
	var lastStatusBase = '';
	function syncStatusDom() {
		var el = (typeof document !== 'undefined' && document && document.getElementById)
			? document.getElementById('health_gesture_status') : null;
		if (el && el.textContent !== lastStatusText) { el.textContent = lastStatusText; }
	}
	// Append the shared camera's chosen mode while a window has it open.
	function cameraStatusSuffix() {
		var text = '';
		try {
			if (window.jawnosFaceGate && typeof window.jawnosFaceGate.cameraText === 'function') {
				text = String(window.jawnosFaceGate.cameraText() || '');
			}
		} catch (e) { text = ''; }
		return text ? (' · ' + gfT('Camera') + ': ' + text) : '';
	}
	function refreshStatus() {
		lastStatusText = lastStatusBase ? clip(lastStatusBase + cameraStatusSuffix()) : '';
		syncStatusDom();
	}
	function setStatus(text) {
		lastStatusBase = text ? clip(text) : '';
		refreshStatus();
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
					numHands: 2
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
		return { action: d.action, text: d.text || '', compiled: d.compiled || '', floor: d.floor || '', ext: '', raise: '', open: '', radius: '', row: null };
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
				floor: row.getAttribute('data-floor') || '',
				ext: row.getAttribute('data-ext') || '',
				raise: row.getAttribute('data-raise') || '',
				open: row.getAttribute('data-open') || '',
				radius: row.getAttribute('data-radius') || '',
				row: row
			};
		}
		return bindings;
	}
	function bindingFor(gesture) {
		if (!bindings[gesture]) { bindings[gesture] = defaultBinding(gesture); }
		return bindings[gesture];
	}
	// A row's trained calibration as numbers (null when untrained/out of range).
	function calibNum(v, lo, hi) {
		var n = parseFloat(v);
		return (isFinite(n) && n >= lo && n <= hi) ? n : null;
	}
	function pointRadii() {
		var r = {};
		var names = ['Point_Head', 'Point_Eyes', 'Point_Mouth'];
		for (var i = 0; i < names.length; i++) {
			var v = calibNum(bindingFor(names[i]).radius, 0.8, 2.5);
			if (v != null) { r[names[i]] = v; }
		}
		return r;
	}
	function handCalibExt() {
		var best = null;
		var names = ['Middle_Finger', 'A_OK', 'Peace', 'Vulcan', 'Fingers_1', 'Fingers_3', 'Fingers_4', 'Fingers_5'];
		for (var i = 0; i < names.length; i++) {
			var v = calibNum(bindingFor(names[i]).ext, 0.95, 1.2);
			if (v != null && (best == null || v < best)) { best = v; }
		}
		return best;
	}
	// The training status line inside one gesture row (beside its Train
	// button; the row wraps, so it sits just below on narrow panels).
	function setTrainStatus(gesture, text) {
		var root = (typeof document !== 'undefined' && document && document.getElementById)
			? document.getElementById('health_gesture_rows') : null;
		var row = root && root.querySelector
			? root.querySelector('.health_gesture_row[data-gesture="' + gesture + '"]') : null;
		var el = row && row.querySelector ? row.querySelector('.health_gesture_train_status') : null;
		if (el) { el.textContent = text || ''; }
	}
	function trainSampleNote() {
		if (!training) { return; }
		var n = training.values.length + (training.count || 0);
		setTrainStatus(training.gesture, gfT('Training… ') + n + gfT(' samples'));
	}
	function needFaceGestures() {
		var names = [ 'Nod', 'Shake', 'Smile', 'Gasp', 'Point_Head', 'Point_Eyes', 'Point_Mouth', 'Face_Hold' ];
		for (var i = 0; i < names.length; i++) {
			var b = bindingFor(names[i]);
			if (b.action && b.action !== 'none') { return true; }
		}
		return false;
	}

	// --- one camera window at a time ------------------------------------------
	var seenBars = (typeof WeakSet === 'function') ? new WeakSet() : null;
	var seenTurns = {};
	var windowActive = false;
	var windowToken = 0;
	var activeKind = '';
	var activeBar = null;
	var activeVideo = null;
	var activeEngine = false;
	var engineHandSample = -1;
	var engineFaceSample = -1;
	var latestBar = null;
	var windowTimers = [];
	var pendingBars = [];
	var watchRunning = false;
	var watchHeld = false;
	var activeConfirm = { label: '', streak: 0, confirmed: '' };
	var faceConfirm = { label: '', streak: 0, confirmed: '' };
	var latestFaceFrame = null;
	var latestFaceAt = 0;
	var training = null;
	var saveInFlight = false;
	// What training a row learns, and (for the extension gestures) which
	// fingers define the hold, as [tip, pip, mcp] landmark triples.
	var TRAIN_KIND = {
		Thumb_Up: 'floor', Thumb_Down: 'floor', Middle_Finger: 'ext', A_OK: 'ext',
		Peace: 'ext', Vulcan: 'ext', Fingers_1: 'ext', Fingers_3: 'ext', Fingers_4: 'ext',
		Fingers_5: 'ext', Smile: 'raise', Gasp: 'open', Point_Head: 'radius',
		Point_Eyes: 'radius', Point_Mouth: 'radius', Face_Hold: 'count'
	};
	var TRAIN_FINGERS = {
		Middle_Finger: [[12, 10, 9]],
		A_OK: [[12, 10, 9], [16, 14, 13], [20, 18, 17]],
		Peace: [[8, 6, 5], [12, 10, 9]],
		Vulcan: [[8, 6, 5], [12, 10, 9], [16, 14, 13], [20, 18, 17]],
		Fingers_1: [[8, 6, 5]],
		Fingers_3: [[8, 6, 5], [12, 10, 9], [16, 14, 13]],
		Fingers_4: [[8, 6, 5], [12, 10, 9], [16, 14, 13], [20, 18, 17]],
		Fingers_5: [[8, 6, 5], [12, 10, 9], [16, 14, 13], [20, 18, 17]]
	};
	var ratingUntil = 0;
	var RATING_OVERRIDE_MS = 7000;
	var PALM_HOLD_SAMPLES = 9;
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
	// A recursive loop reschedules itself for as long as the continuous watch is
	// open; drop each fired id from the list so it cannot grow without bound.
	function windowTimer(fn, ms) {
		var id = setTimeout(function () {
			var at = windowTimers.indexOf(id);
			if (at >= 0) { windowTimers.splice(at, 1); }
			fn();
		}, ms);
		windowTimers.push(id);
		return id;
	}
	function closeSession() {
		if (window.jawnosFaceGate && typeof window.jawnosFaceGate.sessionEnd === 'function') {
			try { window.jawnosFaceGate.sessionEnd(); } catch (e) { /* already closed */ }
		}
	}
	// The shared camera stays open while gestures are enabled: a named hold
	// keeps the stream (and the webcam light) steady across rating windows and
	// the session timer, and is released only when watching stops or hides.
	function watchHoldOn() {
		if (watchHeld) { return; }
		var gate = window.jawnosFaceGate;
		if (!gate || typeof gate.holdStart !== 'function') { return; }
		watchHeld = true;
		var p = null;
		try { p = gate.holdStart('gesture'); } catch (e) { p = null; }
		if (p && typeof p.catch === 'function') {
			p.catch(function () { watchHeld = false; });
		}
	}
	function watchHoldOff() {
		if (!watchHeld) { return; }
		watchHeld = false;
		var gate = window.jawnosFaceGate;
		if (gate && typeof gate.holdStop === 'function') {
			try { gate.holdStop('gesture'); } catch (e) { /* already released */ }
		}
	}
	// Keep the engine's motion-gated hand pass awake while a training window
	// holds a pose still; 0 releases the lease at once.
	function holdEngineHands(ms) {
		var gate = window.jawnosFaceGate;
		if (!gate || typeof gate.engineHold !== 'function') { return; }
		try {
			var p = gate.engineHold(ms);
			if (p && typeof p.catch === 'function') { p.catch(function () {}); }
		} catch (e) {}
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
			windowTimer(function () { openNextPending(); }, 250);
			return;
		}
		if (watchRunning && watchWanted() && !cameraBlocked()) {
			if (!window.jawnosFaceGate || typeof window.jawnosFaceGate.session !== 'function') {
				watchRunning = false;
				watchHoldOff();
				setStatus(gfT('The camera gesture is unavailable.'));
				return;
			}
			watchHoldOn();
			startWindow(WATCH_SESSION_MS, null, 'watch', true);
		}
	}

	function endWindow(msg) {
		var wasActive = windowActive;
		var bar = activeBar;
		windowActive = false;
		activeKind = '';
		activeBar = null;
		activeVideo = null;
		activeEngine = false;
		windowToken++;
		clearWindowTimers();
		closeSession();
		if (!watchRunning || !watchWanted() || cameraBlocked()) { watchHoldOff(); }
		refreshStatus();
		if (bar && msg) { setBarStatus(bar, msg); }
		if (msg) { setStatus(msg); }
		if (training) { finishTraining(); }
		if (wasActive) { scheduleNextWindow(); }
	}

	// Training window closed: learn this gesture's threshold from the held
	// samples and save it (action/text/compiled on the row stand untouched).
	// Face_Hold has no threshold to learn: training only verifies the hold
	// is seen, and reports the count on its row.
	function finishTraining() {
		var t = training;
		training = null;
		if (!t) { return; }
		holdEngineHands(0);
		var label = gfT(GESTURE_LABELS[t.gesture] || t.gesture);
		var kind = TRAIN_KIND[t.gesture] || 'floor';
		if (kind === 'count') {
			var msg = (t.count >= 3)
				? label + gfT(' held ') + t.count + gfT(' times — already matching, nothing to adjust.')
				: gfT('Not detected — hold both hands to your cheeks, fingers up, and train again.');
			setTrainStatus(t.gesture, msg);
			setNote(msg);
			return;
		}
		var field = null, value = null, word = '';
		if (kind === 'floor') { field = 'floor'; value = jawnosTrainFloor(t.values); word = gfT('confirm floor'); }
		else if (kind === 'ext') { field = 'ext'; value = jawnosTrainExt(t.values); word = gfT('finger threshold'); }
		else if (kind === 'raise') { field = 'raise'; value = jawnosTrainRaise(t.values); word = gfT('smile threshold'); }
		else if (kind === 'open') { field = 'open'; value = jawnosTrainOpen(t.values); word = gfT('gasp threshold'); }
		else if (kind === 'radius') { field = 'radius'; value = jawnosTrainRadius(t.values); word = gfT('pointing radius'); }
		if (value == null) {
			var few = gfT('Training caught too few clear samples — hold it steady longer and try again.');
			setTrainStatus(t.gesture, few);
			setNote(few);
			return;
		}
		if (typeof $ !== 'function') { return; }
		if (saveInFlight) {
			var busy = gfT('A save is still in flight — train again in a moment.');
			setTrainStatus(t.gesture, busy);
			setNote(busy);
			return;
		}
		saveInFlight = true;
		var post = { gesture: t.gesture, train: '1' };
		post[field] = String(value);
		$.post('/manager/intelligence/gesture', post, function (r) {
			if (!r || !r.ok) {
				saveInFlight = false;
				var err = (r && r.error) ? String(r.error) : gfT('The trained values could not be saved.');
				setTrainStatus(t.gesture, err);
				setNote(err);
				return;
			}
			if (Array.isArray(r.rows)) {
				for (var i = 0; i < r.rows.length; i++) {
					var rr = r.rows[i];
					if (!rr || !rr.gesture) { continue; }
					var root = document.getElementById('health_gesture_rows');
					var el = root && root.querySelector ? root.querySelector('.health_gesture_row[data-gesture="' + rr.gesture + '"]') : null;
					if (el) {
						el.setAttribute('data-floor', rr.floor == null ? '' : String(rr.floor));
						el.setAttribute('data-ext', rr.ext == null ? '' : String(rr.ext));
						el.setAttribute('data-raise', rr.raise == null ? '' : String(rr.raise));
						el.setAttribute('data-open', rr.open == null ? '' : String(rr.open));
						el.setAttribute('data-radius', rr.radius == null ? '' : String(rr.radius));
					}
				}
			}
			readRows();
			var done = label + gfT(' trained: ') + word + ' ' + String(value) + gfT(' from ') + t.values.length + gfT(' samples.');
			setTrainStatus(t.gesture, done);
			setNote(done);
			setStatus(label + gfT(' trained.'));
			saveInFlight = false;
		}, 'json').fail(function () {
			saveInFlight = false;
			var err2 = gfT('The trained values could not be saved.');
			setTrainStatus(t.gesture, err2);
			setNote(err2);
		});
	}

	function nextPendingBar() {
		while (pendingBars.length) {
			var b = pendingBars.shift();
			if (!b || b.isConnected === false) { continue; }
			if (!b.querySelector || !b.querySelector('.help_chat_vote, .assistant_vote')) { continue; }
			return b;
		}
		return null;
	}
	function openNextPending() {
		if (windowActive || !feedbackOn()) { scheduleNextWindow(); return; }
		var b = nextPendingBar();
		if (b) {
			latestBar = b;
			startWindow(SESSION_MS, b, 'rating');
			return;
		}
		scheduleNextWindow();
	}

	// A verdict bar arriving on the continuous watch window reuses it for a
	// rating prompt and clears that prompt after SESSION_MS without closing the
	// watch; with watching off the same call ends the rating window.
	function attachRatingBar(bar) {
		if (!bar || activeBar) { return; }
		activeBar = bar;
		activeKind = 'rating';
		ratingUntil = nowMs() + RATING_OVERRIDE_MS;
		setBarStatus(bar, gfT('Show 👍 or 👎 to the camera'));
		var token = windowToken;
		windowTimer(function () {
			if (!windowActive || token !== windowToken || activeBar !== bar || activeKind !== 'rating') { return; }
			closeActiveBar(gfT('Rating window closed.'));
		}, SESSION_MS);
	}
	function closeActiveBar(msg) {
		var bar = activeBar;
		if (!bar) { return; }
		if (watchRunning && watchWanted() && !cameraBlocked()) {
			activeBar = null;
			activeKind = 'watch';
			ratingUntil = 0;
			if (msg) {
				setBarStatus(bar, msg);
				setStatus(gfT('Watching for a gesture…'));
			}
			if (feedbackOn()) {
				var next = nextPendingBar();
				if (next) { latestBar = next; attachRatingBar(next); }
			}
			return;
		}
		endWindow(msg);
	}

	// The unified window: one session at a time. If a window is already open
	// and a verdict bar arrives, remember the bar on the open window instead of
	// asking the gate for a second session.
	function startWindow(ms, bar, kind, persistent) {
		if (shutterClosed()) { return false; }
		if (windowActive) {
			if (bar && !activeBar) { latestBar = bar; attachRatingBar(bar); }
			return true;
		}
		if (!window.jawnosFaceGate || typeof window.jawnosFaceGate.session !== 'function') {
			return false; // the camera owner publishes no session API: dormant
		}
		var dur = Number(ms);
		if (!isFinite(dur) || dur <= 0) { dur = SESSION_MS; }
		windowActive = true;
		activeKind = kind || (bar ? 'rating' : 'watch');
		activeBar = bar || null;
		activeVideo = null;
		activeEngine = false;
		var token = ++windowToken;
		activeConfirm = { label: '', streak: 0, confirmed: '' };
		faceConfirm = { label: '', streak: 0, confirmed: '' };
		latestFaceFrame = null;
		latestFaceAt = 0;
		engineHandSample = -1;
		engineFaceSample = -1;
		if (bar && feedbackOn()) { ratingUntil = nowMs() + RATING_OVERRIDE_MS; }
		wavePrev = null;
		headPrev = null;
		setStatus(gfT('Watching for a gesture…'));
		if (bar) { setBarStatus(bar, gfT('Show 👍 or 👎 to the camera')); }
		// A bounded window gets a backstop even if its session promise never
		// settles; the continuous watch window lives until the switch or page
		// state changes, so it has none.
		if (!persistent) {
			windowTimer(function () {
				if (token !== windowToken || !windowActive) { return; }
				var hb = activeBar;
				if (hb) {
					endWindow(null);
					setBarStatus(hb, gfT('Rating window closed.'));
				} else {
					endWindow(null);
				}
			}, dur + 1500);
		}
		window.jawnosFaceGate.session(dur).then(function (video) {
			if (!windowActive || token !== windowToken) { return; }
			activeEngine = !!(window.jawnosFaceGate && typeof window.jawnosFaceGate.engineActive === 'function'
				&& window.jawnosFaceGate.engineActive());
			activeVideo = video;
			refreshStatus();
			if (activeEngine) {
				if (training) { holdEngineHands(TRAIN_WINDOW_MS + 3000); }
				runHandLoop(token, video);
				if (needFaceGestures() || training) { runFaceLoop(token, video); }
				return;
			}
			if (!webglAvailable()) {
				watchRunning = false;
				endWindow(gfT('Camera gestures need WebGL, which this window does not offer.'));
				return;
			}
			return gfLoad().then(function () {
				if (!windowActive || token !== windowToken) { return; }
				runHandLoop(token, video);
				if (needFaceGestures() || training) { runFaceLoop(token, video); }
			}, function () {
				if (!windowActive || token !== windowToken) { return; }
				watchRunning = false;
				endWindow(gfT('The gesture model is unavailable.'));
			});
		}, function () {
			if (!windowActive || token !== windowToken) { return; }
			watchRunning = false;
			endWindow(gfT('The camera gesture is unavailable.'));
		});
		return true;
	}

	function resetConfirm() {
		activeConfirm = { label: '', streak: 0, confirmed: '' };
	}
	// The face frame the hand loop may point at / hold: only while the face
	// loop saw a face within the last few seconds of this window.
	function freshFaceFrame() {
		if (!latestFaceFrame) { return null; }
		return (nowMs() - latestFaceAt <= 3000) ? latestFaceFrame : null;
	}

	function engineHandResult(vision) {
		if (!vision || !vision.running || !vision.models) { return null; }
		var hands = $.isArray(vision.hand_landmarks) ? vision.hand_landmarks : [];
		var landmarks = [];
		for (var i = 0; i < hands.length; i++) {
			var hand = hands[i];
			if (!hand || typeof hand.length !== 'number' || hand.length < 21) { continue; }
			var pts = [];
			var ok = true;
			for (var j = 0; j < 21; j++) {
				var p = hand[j];
				if (!p || typeof p.length !== 'number') { ok = false; break; }
				pts.push({ x: Number(p[0]), y: Number(p[1]) });
			}
			if (ok) { landmarks.push(pts); }
		}
		var label = vision.gesture ? String(vision.gesture) : '';
		var score = Number(vision.gesture_score) || 0;
		return {
			gestures: [[{ categoryName: label, score: score }]],
			landmarks: landmarks
		};
	}

	function runHandLoop(token, video) {
		if (!windowActive || token !== windowToken) { return; }
		if (activeEngine) {
			var gate = window.jawnosFaceGate;
			if (!gate || typeof gate.engineStatus !== 'function') {
				endWindow(gfT('The camera gesture is unavailable.'));
				return;
			}
			gate.engineStatus().then(function (vision) {
				if (!windowActive || token !== windowToken) { return; }
				// One engine inference is one sample: a cached status the loop
				// has already read must not confirm or re-fire a gesture.
				var sample = (vision && typeof vision.hand_sample === 'number') ? vision.hand_sample : null;
				if (sample !== null && sample === engineHandSample) {
					windowTimer(function () { runHandLoop(token, video); }, SAMPLE_MS);
					return;
				}
				if (sample !== null) { engineHandSample = sample; }
				var result = engineHandResult(vision);
				if (result) {
					var aspect = (vision && vision.width && vision.height) ? (vision.width / vision.height) : 1;
					processHandResult(result, aspect);
				}
				if (!windowActive || token !== windowToken) { return; }
				windowTimer(function () { runHandLoop(token, video); }, SAMPLE_MS);
			}, function () {
				if (!windowActive || token !== windowToken) { return; }
				windowTimer(function () { runHandLoop(token, video); }, SAMPLE_MS);
			});
			return;
		}
		if (video && video.readyState >= 2 && gfRecognizer) {
			var result;
			try {
				result = gfRecognizer.recognizeForVideo(video, performance.now());
			} catch (e) {
				endWindow(gfT('The gesture model is unavailable.'));
				return;
			}
			var aspect = (video.videoWidth && video.videoHeight) ? (video.videoWidth / video.videoHeight) : 1;
			processHandResult(result, aspect);
		}
		if (!windowActive || token !== windowToken) { return; }
		windowTimer(function () { runHandLoop(token, video); }, SAMPLE_MS);
	}

	function processHandResult(result, aspect) {
			var top = (result && result.gestures && result.gestures[0] && result.gestures[0][0]) || null;
			var label = top ? top.categoryName : '';
			var score = top ? top.score : 0;
			var lm = (result && result.landmarks && result.landmarks[0]) || null;
			var faceFrame = freshFaceFrame();
			// Both hands holding the face takes the whole sample.
			var hold = (result && result.landmarks && result.landmarks.length > 1 && faceFrame)
				? jawnosFaceHoldGesture(result.landmarks, faceFrame) : '';
			if (hold) {
				wavePrev = null;
				if (training && training.gesture === 'Face_Hold') { training.count = (training.count || 0) + 1; trainSampleNote(); }
				var hstate = jawnosGestureConfirmState(activeConfirm, hold, LANDMARK_SCORE, CONFIRM_SAMPLES, CONFIRM_SCORE);
				activeConfirm = hstate;
				if (hstate.confirmed) { resetConfirm(); dispatchGesture(hold); }
			} else if (hold === '') {
			var calib = { ext: null, radii: pointRadii() };
			if (training && (TRAIN_KIND[training.gesture] || '') === 'ext') {
				calib.ext = calibNum(bindingFor(training.gesture).ext, 0.95, 1.2);
				if (calib.ext == null) { calib.ext = handCalibExt(); }
			} else {
				calib.ext = handCalibExt();
			}
			var sample = jawnosHandSample(label, score, lm, aspect, faceFrame, calib);
			var hand = sample.gesture;
			if (training) {
				var tk = TRAIN_KIND[training.gesture] || 'floor';
				var hit = (hand === training.gesture) || (training.gesture === 'Fingers_5' && hand === 'Open_Palm');
				if (hit && tk === 'floor' && sample.score >= 0.5) {
					training.values.push(sample.score);
					trainSampleNote();
				} else if (hit && tk === 'ext' && lm && TRAIN_FINGERS[training.gesture]) {
					var worst = Infinity;
					var fl = TRAIN_FINGERS[training.gesture];
					for (var fi = 0; fi < fl.length; fi++) {
						var fr = jawnosFingerRatio(lm, fl[fi][0], fl[fi][1], fl[fi][2], aspect);
						if (fr < worst) { worst = fr; }
					}
					if (isFinite(worst)) { training.values.push(worst); trainSampleNote(); }
				} else if (hit && tk === 'radius' && lm && faceFrame) {
					var rr2 = jawnosFacePointRatio(lm[8], faceFrame, training.gesture, calib.radii);
					if (isFinite(rr2)) { training.values.push(rr2); trainSampleNote(); }
				}
			}
			if (hand === 'Open_Palm') {
				var waved = false;
				if (lm && lm[0]) {
					var wst = jawnosWaveState(wavePrev, lm[0].x, lm[0].y, nowMs());
					wavePrev = wst;
					if (wst.wave) { waved = true; wavePrev = null; resetConfirm(); dispatchGesture('Wave'); }
				} else { wavePrev = null; }
				// A still open palm held up is five fingers; a moving one is a
				// wave. The longer palm-hold streak lets the wave win the race.
				if (!waved) {
					var palm = jawnosGestureConfirmState(activeConfirm, 'Fingers_5', LANDMARK_SCORE, PALM_HOLD_SAMPLES, CONFIRM_SCORE);
					activeConfirm = palm;
					if (palm.confirmed) { resetConfirm(); dispatchGesture('Fingers_5'); }
				}
			} else {
				wavePrev = null;
				var trainedFloor = parseFloat(bindingFor(hand).floor);
				var minScore = (trainedFloor >= 0.5 && trainedFloor <= 0.75) ? trainedFloor : CONFIRM_SCORE;
				var state = jawnosGestureConfirmState(activeConfirm, hand, sample.score, CONFIRM_SAMPLES, minScore);
				activeConfirm = state;
				if (state.confirmed) {
					resetConfirm();
					dispatchGesture(state.confirmed);
				}
			}
			}
	}

	function runFaceLoop(token, video) {
		if (!windowActive || token !== windowToken) { return; }
		if (activeEngine) { sampleFaceEngine(token); return; }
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
			setNote(gfT('The face reader is unavailable, so face gestures are off.'));
		});
	}

	function faceExprCalib() {
		return {
			raise: calibNum(bindingFor('Smile').raise, 0.03, 0.15),
			open: calibNum(bindingFor('Gasp').open, 0.2, 0.5)
		};
	}

	function processEngineFace(vision) {
		if (!vision || !vision.running || !vision.face_models) {
			headPrev = null; latestFaceFrame = null;
			faceConfirm = { label: '', streak: 0, confirmed: '' };
			return;
		}
		var f = vision.face_features;
		if (!vision.face || !f || !f.rect || !f.nose || !f.eyes || !f.mouth) {
			headPrev = null; latestFaceFrame = null;
			faceConfirm = { label: '', streak: 0, confirmed: '' };
			return;
		}
		var rect = {
			x: Number(f.rect[0]), y: Number(f.rect[1]),
			width: Number(f.rect[2]), height: Number(f.rect[3])
		};
		if (!(rect.width > 0) || !(rect.height > 0)) {
			headPrev = null; latestFaceFrame = null;
			faceConfirm = { label: '', streak: 0, confirmed: '' };
			return;
		}
		var nose = { x: Number(f.nose[0]), y: Number(f.nose[1]) };
		latestFaceFrame = {
			box: rect, width: rect.width,
			head: { x: rect.x + rect.width / 2, y: rect.y },
			eyes: [
				{ x: Number(f.eyes[0][0]), y: Number(f.eyes[0][1]) },
				{ x: Number(f.eyes[1][0]), y: Number(f.eyes[1][1]) }
			],
			mouth: { x: Number(f.mouth[0]), y: Number(f.mouth[1]) }
		};
		latestFaceAt = nowMs();
		var nx = (nose.x - rect.x) / rect.width;
		var ny = (nose.y - rect.y) / rect.height;
		var hs = jawnosHeadGestureState(headPrev, nx, ny, nowMs());
		headPrev = hs;
		if (hs.gesture) {
			headPrev = null;
			dispatchGesture(hs.gesture);
		}
		var metrics = { open: Number(f.mouth_open) || 0, raise: Number(f.mouth_raise) || 0 };
		var expr = jawnosFaceExpressionFromMetrics(metrics, faceExprCalib());
		if (training && expr === training.gesture) {
			if (training.gesture === 'Smile') { training.values.push(metrics.raise); trainSampleNote(); }
			else if (training.gesture === 'Gasp') { training.values.push(metrics.open); trainSampleNote(); }
		}
		var fs = jawnosGestureConfirmState(faceConfirm, expr, expr ? LANDMARK_SCORE : 0, CONFIRM_SAMPLES, CONFIRM_SCORE);
		faceConfirm = fs;
		if (fs.confirmed) {
			faceConfirm = { label: '', streak: 0, confirmed: '' };
			dispatchGesture(fs.confirmed);
		}
	}

	function sampleFaceEngine(token) {
		if (!windowActive || token !== windowToken) { return; }
		var gate = window.jawnosFaceGate;
		if (!gate || typeof gate.engineStatus !== 'function') { return; }
		gate.engineStatus().then(function (vision) {
			if (!windowActive || token !== windowToken) { return; }
			var sample = (vision && typeof vision.face_sample === 'number') ? vision.face_sample : null;
			if (sample !== null && sample === engineFaceSample) {
				windowTimer(function () { sampleFaceEngine(token); }, FACE_SAMPLE_MS);
				return;
			}
			if (sample !== null) { engineFaceSample = sample; }
			processEngineFace(vision);
			windowTimer(function () { sampleFaceEngine(token); }, FACE_SAMPLE_MS);
		}, function () {
			if (!windowActive || token !== windowToken) { return; }
			windowTimer(function () { sampleFaceEngine(token); }, FACE_SAMPLE_MS);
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
						if (!res || !res.landmarks) { headPrev = null; latestFaceFrame = null; faceConfirm = { label: '', streak: 0, confirmed: '' }; return; }
						var lm = res.landmarks.positions || res.landmarks._positions || [];
						var nose = lm[30];
						var box = (res.detection && res.detection.box) ? res.detection.box : null;
						if (!nose || !box || !box.width || !box.height) { headPrev = null; latestFaceFrame = null; faceConfirm = { label: '', streak: 0, confirmed: '' }; return; }
						latestFaceFrame = jawnosFaceFrame(lm, fw, fh, box);
							latestFaceAt = nowMs();
							var nx = (nose.x - box.x) / box.width;
						var ny = (nose.y - box.y) / box.height;
						var hs = jawnosHeadGestureState(headPrev, nx, ny, nowMs());
						headPrev = hs;
						if (hs.gesture) {
							headPrev = null;
							dispatchGesture(hs.gesture);
						}
						// Smile/Gasp: a held face shape, confirmed on its own
						// streak so the hand loop cannot reset it between
						// face samples.
						var exprCalib = faceExprCalib();
						var expr = jawnosFaceExpression(lm, exprCalib);
						if (training && expr === training.gesture) {
							var mm = jawnosFaceMouthMetrics(lm);
							if (mm) {
								if (training.gesture === 'Smile') { training.values.push(mm.raise); trainSampleNote(); }
								else if (training.gesture === 'Gasp') { training.values.push(mm.open); trainSampleNote(); }
							}
						}
						var fs = jawnosGestureConfirmState(faceConfirm, expr, expr ? LANDMARK_SCORE : 0, CONFIRM_SAMPLES, CONFIRM_SCORE);
						faceConfirm = fs;
						if (fs.confirmed) {
							faceConfirm = { label: '', streak: 0, confirmed: '' };
							dispatchGesture(fs.confirmed);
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
		windowTimer(function () { sampleFace(token, video, faceapi); }, FACE_SAMPLE_MS);
	}

	// --- action dispatch ------------------------------------------------------
	function pressVerdict(bar, verdict) {
		if (!bar || !bar.querySelector) { return false; }
		var span = bar.querySelector('span[verdict="' + verdict + '"]');
		if (!span) { return false; }
		setBarStatus(bar, verdict === 'good' ? gfT('Thumbs up noted.') : gfT('Thumbs down noted.'));
		ratingUntil = 0;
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
				var why = (e && e.message) ? String(e.message) : '';
				setStatus(gestureStatus(name, clip('The Guide could not run that here (' + String(action.action || '?') + (why ? ': ' + why : '') + ').', STATUS_MAX)));
			}
			return;
		}
		setStatus(gestureStatus(name, clip('The Guide could not run that here (' + String(action.action || '?') + ': no executor loaded).', STATUS_MAX)));
	}

	function applyAction(name, binding) {
		var action = (binding && binding.action) || 'none';
		// Rating override: for a few seconds after an answer (and after each
		// followup answer) the thumbs rate, whatever they are assigned;
		// after that the assigned actions take over again.
		var override = jawnosRatingOverride(name, feedbackOn(), nowMs(), ratingUntil);
		if (override) { action = override; }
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
			// A verdict ends the rating prompt at once; the watch window stays
			// open when gestures are watching.
			if (windowActive && activeBar === bar) { closeActiveBar(null); }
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
		if (!windowActive || cameraBlocked()) { return; }
		if (training && name === training.gesture) { return; }
		var t = nowMs();
		if (lastFired[name] && (t - lastFired[name]) < COOLDOWN_MS) { return; }
		lastFired[name] = t;
		// Rows may have rendered after this script started (the panel is
		// built on first open): refresh bindings from the DOM whenever this
		// gesture has no row bound yet, instead of firing its default.
		if (!bindingFor(name).row) { readRows(); }
		var binding = bindingFor(name);
		applyAction(name, binding);
	}

	// --- watching for fresh verdict bars --------------------------------------
	function consider(node) {
		if (!feedbackOn() || shutterClosed() || !node || node.nodeType !== 1) { return; }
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
				attachRatingBar(bar);
				return;
			}
			if (pendingBars.indexOf(bar) < 0 && !(seenBars && seenBars.has(bar)) && pendingBars.length < 4) {
				pendingBars.push(bar);
			}
			return;
		}
		if (!barSeen(bar)) { return; }
		latestBar = bar;
		ratingUntil = nowMs() + RATING_OVERRIDE_MS;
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
			var sawRows = false;
			for (var m = 0; m < muts.length; m++) {
				var added = muts[m].addedNodes || [];
				for (var n = 0; n < added.length; n++) {
					consider(added[n]);
					var node = added[n];
					if (node && node.nodeType === 1 && ((node.classList && node.classList.contains('health_gesture_row')) || (node.querySelector && node.querySelector('.health_gesture_row')))) { sawRows = true; }
				}
			}
			// The panel rows may render long after this script started; bind
			// their actions as soon as they appear instead of keeping defaults.
			if (sawRows) { readRows(); }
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
			if (value === 'off') { ratingUntil = 0; if (windowActive && activeKind === 'rating') { closeActiveBar(null); } }
			$.post('/manager/intelligence/guide', { op: 'guide_camera_feedback', value: value }, function (r) {
				window.jawnos_guide_camera_feedback = jawnosFeedbackTogglePatch(r);
				if (!window.jawnos_guide_camera_feedback && windowActive && activeKind === 'rating') { closeActiveBar(null); }
			}, 'json').fail(function () {
				$(box).prop('checked', !!window.jawnos_guide_camera_feedback);
			});
		});
		// Gesture watch toggle: continuous watching while the switch is on.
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
		// Train: hold the gesture up through one camera window; the scores
		// seen become this row's personal confirm floor.
		$(document).on('click', '.guide_gesture_train', function () {
			var row = (this.closest) ? this.closest('.health_gesture_row') : null;
			if (!row) { return; }
			var gesture = row.getAttribute('data-gesture') || '';
			if (!gesture) { return; }
			if (shutterClosed()) { setStatus(gfT('Privacy shutter is closed.')); return; }
			training = { gesture: gesture, values: [], count: 0 };
			if (activeEngine) { holdEngineHands(TRAIN_WINDOW_MS + 3000); }
			var label = gfT(GESTURE_LABELS[gesture] || gesture);
			setNote(label + gfT(' — hold it up to the camera until the window closes…'));
			setTrainStatus(gesture, gfT('Training… hold it up to the camera'));
			setStatus(gfT('Training…'));
			if (!windowActive) {
				startWindow(TRAIN_WINDOW_MS, null, 'watch');
			} else if (activeKind === 'watch' && watchRunning) {
				var trainToken = windowToken;
				windowTimer(function () {
					if (!windowActive || trainToken !== windowToken || !training || training.gesture !== gesture) { return; }
					finishTraining();
					if (watchRunning && watchWanted() && !documentHidden()) { setStatus(gfT('Watching for a gesture…')); }
				}, TRAIN_WINDOW_MS);
			}
		});
		// Save binding: POST the row's gesture/action/text and keep the row's
		// data-* attributes (including compiled) in step with the reply.
		$(document).on('click', '.guide_gesture_save', function () {
			var btn = this;
			var row = (btn.closest) ? btn.closest('.health_gesture_row') : null;
			if (!row) { return; }
			// One save at a time: overlapping saves (each may take seconds to
			// compile) raced each other's whole-row rewrites and replies,
			// so a gesture that worked stopped working after the next save.
			if (saveInFlight) {
				setNote(gfT('Waiting for the current save to finish…'));
				return;
			}
			saveInFlight = true;
			var gesture = row.getAttribute('data-gesture') || '';
			var select = row.querySelector ? row.querySelector('.guide_gesture_action') : null;
			var input = row.querySelector ? row.querySelector('.guide_gesture_text') : null;
			var action = select ? (select.value || 'none') : 'none';
			var text = input ? (input.value || '') : '';
			// Typing a built-in action's exact name chooses that built-in
			// (deterministic), even if the picker still shows Ask the Guide.
			// Otherwise: typed text beside the untouched picker saves as Ask
			// the Guide; deliberately changing the picker to a built-in is
			// respected, text and all (text then reads as a note).
			var pickOpts = [];
			if (select && select.options) {
				for (var oi = 0; oi < select.options.length; oi++) { pickOpts.push([select.options[oi].value, select.options[oi].text]); }
			}
			var builtinPick = jawnosGestureBuiltinForText(text, pickOpts);
			if (builtinPick) { action = builtinPick; }
			else { action = jawnosGestureSaveAction(action, text, row.getAttribute('data-action') || ''); }
			if (select) { select.value = action; }
			setNote(gfT('Saving…'));
			$.post('/manager/intelligence/gesture', { gesture: gesture, action: action, text: text }, function (r) {
				if (!r || !r.ok) {
					saveInFlight = false;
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
						if (!rr || !rr.gesture || rr.gesture !== gesture) { continue; }
						var el = row.parentNode ? row.parentNode.querySelector('.health_gesture_row[data-gesture="' + rr.gesture + '"]') : null;
						if (!el) { continue; }
						el.setAttribute('data-action', rr.action || 'none');
						el.setAttribute('data-text', rr.text == null ? '' : String(rr.text));
						var rc = rr.compiled == null ? '' : (typeof rr.compiled === 'string' ? rr.compiled : JSON.stringify(rr.compiled));
						el.setAttribute('data-compiled', rc);
							el.setAttribute('data-floor', rr.floor == null ? '' : String(rr.floor));
							el.setAttribute('data-ext', rr.ext == null ? '' : String(rr.ext));
							el.setAttribute('data-raise', rr.raise == null ? '' : String(rr.raise));
							el.setAttribute('data-open', rr.open == null ? '' : String(rr.open));
							el.setAttribute('data-radius', rr.radius == null ? '' : String(rr.radius));
						var rs = el.querySelector ? el.querySelector('.guide_gesture_action') : null;
						var ri = el.querySelector ? el.querySelector('.guide_gesture_text') : null;
						if (rs) { rs.value = rr.action || 'none'; }
						if (ri && rr.text != null) { ri.value = String(rr.text); }
					}
				}
				readRows();
				var savedName = (gotAction === 'guide') ? jawnosGestureCompiledName(gotCompiled) : '';
				var savedMsg = savedName ? (gfT('Saved as ') + savedName + '.') : gfT('Saved.');
				setNote(savedMsg);
				setStatus(savedMsg);
				saveInFlight = false;
			}, 'json').fail(function (xhr) {
				saveInFlight = false;
				var err = (xhr && xhr.responseJSON && xhr.responseJSON.error)
					? String(xhr.responseJSON.error) : gfT('The gesture could not be saved.');
				setNote(err);
				setStatus(err);
			});
		});
	}

	// --- continuous watch ------------------------------------------------------
	function startWatch() {
		if (!watchWanted()) { stopWatch(); return; }
		watchRunning = true;
		if (cameraBlocked()) {
			watchHoldOff();
			setStatus(shutterClosed() ? gfT('Privacy shutter is closed.') : gfT('Watching is paused.'));
			return;
		}
		if (!window.jawnosFaceGate || typeof window.jawnosFaceGate.session !== 'function') {
			watchRunning = false;
			watchHoldOff();
			setStatus(gfT('The camera gesture is unavailable.'));
			return;
		}
		watchHoldOn();
		if (windowActive) { return; }
		startWindow(WATCH_SESSION_MS, null, 'watch', true);
	}

	function stopWatch() {
		watchRunning = false;
		while (pendingBars.length) { pendingBars.pop(); }
		if (windowActive) { endWindow(null); }
		watchHoldOff();
		updateIdleStatus();
	}

	function updateIdleStatus() {
		if (windowActive) { return; }
		if (watchWanted()) {
			if (documentHidden()) { setStatus(gfT('Watching is paused.')); }
			else if (shutterClosed()) { setStatus(gfT('Privacy shutter is closed.')); }
			else if (watchRunning) { setStatus(gfT('Watching for a gesture…')); }
			return;
		}
		setStatus(gfT('Camera gestures are off.'));
		syncStatusDom();
	}

	function gestureVisibilitySync() {
		if (shutterClosed()) {
			if (windowActive) { endWindow(null); }
			else { watchHoldOff(); }
			if (watchRunning) { setStatus(gfT('Privacy shutter is closed.')); }
			return;
		}
		if (documentHidden()) {
			if (windowActive) { endWindow(null); }
			else { watchHoldOff(); }
			if (watchRunning) { setStatus(gfT('Watching is paused.')); }
		} else if (watchRunning && watchWanted()) {
			if (!windowActive) { startWatch(); }
			else { watchHoldOn(); }
		}
	}
	if (typeof window !== 'undefined') { window.jawnosGestureWatchSync = gestureVisibilitySync; }

	function bindVisibility() {
		if (typeof document === 'undefined' || !document || typeof document.addEventListener !== 'function') { return; }
		document.addEventListener('visibilitychange', gestureVisibilitySync);
	}

	function start() {
		readRows();
		bindToggles();
		observeLogs();
		scanExisting();
		bindVisibility();
		if (watchWanted()) { startWatch(); }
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

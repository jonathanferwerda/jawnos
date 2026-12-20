/* Camera thumbs-up / thumbs-down feedback on Guide answers.

   When the house turns on "Rate answers with a camera gesture" in the Guide
   panel (Intelligence), a verdict bar that appears under a Guide answer opens
   one short rating window: the person shows the camera a thumb, and this script
   presses that thumb for them through the page's own click handler, so the
   existing POST to /manager/help/feedback runs unchanged (its gesture/plan
   behaviour included). The camera is owned by face_tracking.js; this script only
   borrows the shared <video> through jawnosFaceGate.session(ms) / sessionEnd()
   for the bounded window; it never asks the browser for a camera of its own.
   If the gate does not publish that API the feature stays dormant and closes
   nothing.

   Recognition is local: MediaPipe Gesture Recognizer (tasks-vision 0.10.14) is
   vendored under /js/vendor/mediapipe — no runtime CDN dependency. No picture
   is uploaded or kept: frames are read sample by sample from the borrowed
   video and dropped, nothing is written to any browser storage, and the model
   loads only while a window is open. */

(function () {
	// One rating window per answer: how long the camera stays open for it, and
	// how often the recognizer is fed (ms between samples, ~5 Hz).
	var SESSION_MS = 7000;
	var SAMPLE_MS = 200;
	// A call needs the same built-in label this many samples in a row at or
	// above the score floor; another label ends the streak, not the window.
	var CONFIRM_SAMPLES = 3;
	var CONFIRM_SCORE = 0.7;

	function gfT(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; }
	function feedbackOn() { return !!window.jawnos_guide_camera_feedback; }

	// --- pure seam: the confirmation state machine ---------------------------
	// feed(prev, name, score, need, min) takes the last sample's gesture label
	// and score and returns the next state {label, streak, confirmed}. Only
	// Thumb_Up and Thumb_Down count; any other label resets the streak, and
	// reaching `need` in a row at or above `min` confirms exactly once.
	function jawnosGestureConfirmState(prev, name, score, need, min) {
		prev = (prev && typeof prev === 'object') ? prev : {};
		need = Math.max(1, parseInt(need, 10) || CONFIRM_SAMPLES);
		min = (typeof min === 'number' && isFinite(min)) ? min : CONFIRM_SCORE;
		var label = (name === 'Thumb_Up' || name === 'Thumb_Down') ? name : '';
		var streak = (label && prev.label === label && score >= min)
			? ((parseInt(prev.streak, 10) || 0) + 1)
			: (label && score >= min ? 1 : 0);
		return {
			label: streak ? label : '',
			streak: streak,
			confirmed: (streak >= need) ? label : ''
		};
	}

	// Pure: the layout global after the settings reply ('on' -> 1, else 0).
	function jawnosFeedbackTogglePatch(r) {
		return (r && r.ok && r.value === 'on') ? 1 : 0;
	}
	window.jawnosGestureConfirmState = jawnosGestureConfirmState;
	window.jawnosFeedbackTogglePatch = jawnosFeedbackTogglePatch;

	// --- vendored recognizer (lazy; nothing downloads until a window opens) --
	// TODO(model): if gesture_recognizer.task or the wasm loader is missing from
	// public/js/vendor/mediapipe/, gfLoad() rejects and the window closes with a
	// note — the toggle, observer and confirmation seams still work, but no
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

	// --- one window at a time -------------------------------------------------
	// Bars already offered a window (a WeakSet for live nodes, plus a turn key so
	// a redraw of the same turn does not reopen it).
	var seenBars = (typeof WeakSet === 'function') ? new WeakSet() : null;
	var seenTurns = {};
	var windowActive = false;
	var windowTimers = [];
	var pendingBars = [];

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

	// A second answer can land while the first rating window is still open:
	// hold its bar and open it when the current window ends, rather than
	// marking it seen and losing it.
	function openNextPending() {
		if (windowActive || !feedbackOn()) { return; }
		while (pendingBars.length) {
			var b = pendingBars.shift();
			if (!b || b.isConnected === false) { continue; }
			if (!b.querySelector || !b.querySelector('.help_chat_vote, .assistant_vote')) { continue; }
			if (!barSeen(b)) { continue; }
			openWindow(b);
			return;
		}
	}

	function clearWindowTimers() {
		while (windowTimers.length) { clearTimeout(windowTimers.pop()); }
	}

	function setStatus(bar, text) {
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

	// Press the bar's own thumb span: help.js's delegated click handler then
	// posts to /manager/help/feedback with its full payload (turn, action, plan
	// offer) and assistant.js likewise — the existing gesture behaviour is
	// preserved because this script never posts the verdict itself.
	function pressVerdict(bar, name) {
		var verdict = (name === 'Thumb_Up') ? 'good' : 'bad';
		var span = bar.querySelector('span[verdict="' + verdict + '"]');
		if (!span) { return false; }
		setStatus(bar, name === 'Thumb_Up' ? gfT('Thumbs up noted.') : gfT('Thumbs down noted.'));
		span.click();
		return true;
	}

	function endWindow(bar, msg) {
		windowActive = false;
		clearWindowTimers();
		if (window.jawnosFaceGate && typeof window.jawnosFaceGate.sessionEnd === 'function') {
			try { window.jawnosFaceGate.sessionEnd(); } catch (e) { /* already closed */ }
		}
		if (bar && msg) { setStatus(bar, msg); }
		if (pendingBars.length && feedbackOn()) {
			windowTimers.push(setTimeout(function () { openNextPending(); }, 250));
		}
	}

	// Feed the borrowed video at a low rate; confirm a stable thumb; press it.
	function runWindow(bar, video) {
		if (!windowActive) { return; }
		if (!video || video.readyState < 2) {
			windowTimers.push(setTimeout(function () { runWindow(bar, video); }, SAMPLE_MS));
			return;
		}
		var result;
		try {
			result = gfRecognizer.recognizeForVideo(video, performance.now());
		} catch (e) {
			endWindow(bar, gfT('The gesture check stopped.'));
			return;
		}
		var top = (result && result.gestures && result.gestures[0] && result.gestures[0][0]) || null;
		var state = jawnosGestureConfirmState(bar._gfState, top ? top.categoryName : '',
			top ? top.score : 0, CONFIRM_SAMPLES, CONFIRM_SCORE);
		bar._gfState = state;
		if (state.confirmed) {
			var name = state.confirmed;
			endWindow(bar, null);
			pressVerdict(bar, name);
			return;
		}
		if (windowActive) {
			windowTimers.push(setTimeout(function () { runWindow(bar, video); }, SAMPLE_MS));
		}
	}

	function openWindow(bar) {
		if (windowActive || !feedbackOn()) { return; }
		if (!window.jawnosFaceGate || typeof window.jawnosFaceGate.session !== 'function') {
			return; // the camera owner has not published the session API: dormant
		}
		windowActive = true;
		bar._gfState = { label: '', streak: 0, confirmed: '' };
		setStatus(bar, gfT('Show 👍 or 👎 to the camera'));
		var closed = false;
		// The gate closes itself at ms; this backstop ends our window even if the
		// session promise never settles, so no timer or half-open state remains.
		var hardStop = setTimeout(function () {
			closed = true;
			endWindow(bar, gfT('Rating window closed.'));
		}, SESSION_MS + 1500);
		windowTimers.push(hardStop);
		window.jawnosFaceGate.session(SESSION_MS).then(function (video) {
			if (!windowActive || closed) { return; }
			return gfLoad().then(function () {
				if (!windowActive || closed) { return; }
				runWindow(bar, video);
			});
		}).catch(function () {
			if (closed) { return; }
			endWindow(bar, gfT('The camera gesture is unavailable.'));
		});
	}

	// --- watching for fresh verdict bars --------------------------------------
	// A verdict bar is either the pair inside .help_chat_log (the Help window)
	// or the .assistant_thumbs div (an Associate panel). Both are added by code
	// this script must not edit, so a document MutationObserver watches for the
	// spans appearing anywhere, at any nesting depth.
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
			if (pendingBars.indexOf(bar) < 0 && !(seenBars && seenBars.has(bar))) { pendingBars.push(bar); }
			return;
		}
		if (!barSeen(bar)) { return; }
		openWindow(bar);
	}

	function scanExisting() {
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
		});
		mo.observe(document.body, { childList: true, subtree: true });
	}

	// --- the Guide panel's toggle ---------------------------------------------
	// Same shape as eye_tracking.js's handler: post op/value to
	// /manager/intelligence/guide, then keep the layout global in step with the
	// reply (and stop any open window when the switch goes off).
	function bindToggle() {
		$(document).on('change', '#health_guide_camera_feedback', function () {
			var box = this;
			var value = $(box).is(':checked') ? 'on' : 'off';
			if (value === 'off') { endWindow(null, null); }
			$.post('/manager/intelligence/guide', { op: 'guide_camera_feedback', value: value }, function (r) {
				window.jawnos_guide_camera_feedback = jawnosFeedbackTogglePatch(r);
				if (!window.jawnos_guide_camera_feedback) { endWindow(null, null); }
			}, 'json').fail(function () {
				$(box).prop('checked', !!window.jawnos_guide_camera_feedback);
			});
		});
	}

	function start() {
		bindToggle();
		observeLogs();
		scanExisting();
	}

	if (document.readyState === 'loading') {
		document.addEventListener('DOMContentLoaded', start);
	} else {
		start();
	}
})();

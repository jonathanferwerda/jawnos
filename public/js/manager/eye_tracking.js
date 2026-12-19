/* The Guide pill's eye-tracking proof of concept.

   Until the camera reads eyes, the mouse stands in for them: while Eye
   tracking is on, pointer movement is the tracked gaze point. Facial
   recognition (face_tracking.js) gates it: when the Facial recognition
   switch is on, the tracked point unlocks only while the owner's face matches
   the enrolled profile. The POC draws a ring at the tracked point and a small
   badge with the lock state, and dispatches a `jawnos:gaze` event so a later
   eye-driven control can read the same feed. */

(function () {
	var FACE_FRESH_MS = 8000;
	var gaze = { last: null, samples: 0, locked: true, why: '', source: 'mouse' };
	var ring = null;
	var badge = null;
	var lastEventAt = 0;

	function eyeT(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; }
	function eyeOn() { return !!window.jawnos_eye_tracking; }
	function faceOn() { return !!window.jawnos_face_tracking; }
	function eyeParams() {
		return {
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
			browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
		};
	}
	function eyeStatus(text) {
		var el = document.getElementById('health_eye_status');
		if (el) { el.textContent = text || ''; }
	}
	function ensureRing() {
		if (ring && ring.parentNode) { return ring; }
		ring = document.createElement('div');
		ring.id = 'jawnos_gaze_ring';
		ring.setAttribute('aria-hidden', 'true');
		ring.style.cssText = 'position:fixed;left:0;top:0;width:34px;height:34px;'
			+ 'margin:-17px 0 0 -17px;border-radius:50%;border:2px solid #ffcc00;'
			+ 'box-shadow:0 0 0 2px rgba(0,0,0,.55),0 0 12px rgba(255,204,0,.65);'
			+ 'pointer-events:none;z-index:2147483646;display:none;box-sizing:border-box;';
		document.body.appendChild(ring);
		return ring;
	}
	function ensureBadge() {
		if (badge && badge.parentNode) { return badge; }
		badge = document.createElement('div');
		badge.id = 'jawnos_gaze_badge';
		badge.setAttribute('aria-hidden', 'true');
		badge.style.cssText = 'position:fixed;right:10px;bottom:10px;padding:4px 9px;'
			+ 'background:rgba(16,16,16,.86);color:#ededed;border:1px solid #ffcc00;'
			+ 'border-radius:8px;font:12px/1.35 system-ui,sans-serif;'
			+ 'pointer-events:none;z-index:2147483646;display:none;max-width:60vw;';
		document.body.appendChild(badge);
		return badge;
	}

	function faceGateInfo() {
		if (!faceOn()) { return { needed: false, ok: true, text: '' }; }
		var gate = (window.jawnosFaceGate && typeof window.jawnosFaceGate.state === 'function')
			? window.jawnosFaceGate.state() : null;
		if (!gate) { return { needed: true, ok: false, text: eyeT('Face check is not ready.') }; }
		if (gate.state === 'verified' && gate.at && (Date.now() - gate.at) <= FACE_FRESH_MS) {
			return { needed: true, ok: true, text: eyeT('Face verified.') };
		}
		if (gate.state === 'none') { return { needed: true, ok: false, text: eyeT('Looking for your face.') }; }
		if (gate.state === 'mismatch') { return { needed: true, ok: false, text: eyeT('That is not your face.') }; }
		if (gate.state === 'error') {
			return { needed: true, ok: false, text: gate.message || eyeT('The face check is unavailable.') };
		}
		if (gate.state === 'checking' || gate.state === 'idle') {
			return { needed: true, ok: false, text: eyeT('Waiting for the face check.') };
		}
		return { needed: true, ok: false, text: eyeT('Waiting for the face check.') };
	}

	function eyeRender() {
		if (!eyeOn()) {
			if (ring) { ring.style.display = 'none'; }
			if (badge) { badge.style.display = 'none'; }
			gaze.locked = true;
			gaze.why = '';
			if (faceOn()) {
				var offGate = faceGateInfo();
				eyeStatus(eyeT('Eye tracking is off.') + ' · ' + (offGate.text || eyeT('Facial recognition is on.')));
			} else {
				eyeStatus('');
			}
			return;
		}
		var gate = faceGateInfo();
		gaze.locked = gate.needed && !gate.ok;
		gaze.why = gate.needed ? gate.text : '';
		var b = ensureBadge();
		b.style.display = 'block';
		b.textContent = eyeT('Eye tracking (mouse)') + ' · '
			+ (gaze.locked ? eyeT('locked') : eyeT('unlocked'))
			+ (gaze.locked && gaze.why ? (' · ' + gaze.why) : '');
		if (gaze.last) {
			var r = ensureRing();
			r.style.display = 'block';
			r.style.left = gaze.last.x + 'px';
			r.style.top = gaze.last.y + 'px';
			r.style.borderStyle = gaze.locked ? 'dashed' : 'solid';
			r.style.borderColor = gaze.locked ? '#9a9a9a' : '#ffcc00';
			r.style.opacity = gaze.locked ? '0.6' : '1';
		}
		eyeStatus((gaze.locked ? eyeT('Eye tracking is locked') : eyeT('Eye tracking is active (mouse test)'))
			+ (gaze.why ? (': ' + gaze.why) : '')
			+ (faceOn() ? (' · ' + eyeT('Samples') + ': ' + gaze.samples) : ''));
	}

	function eyeSample(x, y, ev) {
		if (!eyeOn()) { return; }
		var w = window.innerWidth || 1;
		var h = window.innerHeight || 1;
		var now = Date.now();
		var sample = {
			x: x, y: y,
			nx: Math.max(0, Math.min(1, x / w)),
			ny: Math.max(0, Math.min(1, y / h)),
			t: now,
			source: gaze.source,
			pointerType: (ev && ev.pointerType) ? ev.pointerType : 'mouse',
			samples: ++gaze.samples
		};
		gaze.last = sample;
		eyeRender();
		if (now - lastEventAt >= 50) {
			lastEventAt = now;
			sample.locked = gaze.locked;
			sample.verified = !gaze.locked;
			window.jawnosGaze = {
				last: sample,
				locked: gaze.locked,
				samples: gaze.samples,
				source: gaze.source,
				state: function () { return gaze; }
			};
			try {
				document.dispatchEvent(new CustomEvent('jawnos:gaze', { detail: sample }));
			} catch (e) {}
		}
	}

	function eyeApply() {
		var eBox = document.getElementById('health_eye_tracking');
		if (eBox) { eBox.checked = eyeOn(); }
		var fBox = document.getElementById('health_face_tracking');
		if (fBox) { fBox.checked = faceOn(); }
		if (faceOn()) {
			if (window.jawnosFaceGate && typeof window.jawnosFaceGate.start === 'function') {
				window.jawnosFaceGate.start();
			}
		} else if (window.jawnosFaceGate && typeof window.jawnosFaceGate.stop === 'function') {
			window.jawnosFaceGate.stop();
		}
		eyeRender();
	}

	function eyePost(op, value, box, done) {
		$.ajax({
			url: '/manager/intelligence/guide',
			type: 'POST',
			data: $.extend({ op: op, value: value }, eyeParams()),
			dataType: 'json',
			timeout: 15000,
			success: function (r) {
				if (!r || !r.ok) {
					if (box) { box.checked = !box.checked; }
					eyeStatus((r && r.error) || eyeT('The switch could not be saved.'));
					return;
				}
				if (op === 'eye_tracking') { window.jawnos_eye_tracking = (r.value === 'on') ? 1 : 0; }
				else if (op === 'face_tracking') { window.jawnos_face_tracking = (r.value === 'on') ? 1 : 0; }
				eyeApply();
				if (typeof done === 'function') { done(r); }
			},
			error: function () {
				if (box) { box.checked = !box.checked; }
				eyeStatus(eyeT('The switch could not be saved.'));
			}
		});
	}

	window.jawnosEyeTrackingFaceUpdate = function () { eyeRender(); };
	window.jawnosEyeTrackingGuideReady = function () { eyeApply(); };
	window.jawnosEyeTrackingApply = function () { eyeApply(); };
	window.jawnosEyeTrackingRefresh = function () { eyeRender(); };

	if (typeof $ === 'function') {
		$(document).on('change', '#health_eye_tracking', function () {
			var box = this;
			eyePost('eye_tracking', $(box).is(':checked') ? 'on' : 'off', box);
		});
		$(document).on('change', '#health_face_tracking', function () {
			var box = this;
			eyePost('face_tracking', $(box).is(':checked') ? 'on' : 'off', box);
		});
		$(function () { eyeApply(); });
	}

	if (window.PointerEvent) {
		document.addEventListener('pointermove', function (ev) {
			if (ev && typeof ev.clientX === 'number') { eyeSample(ev.clientX, ev.clientY, ev); }
		}, true);
		document.addEventListener('pointerdown', function (ev) {
			if (ev && typeof ev.clientX === 'number') { eyeSample(ev.clientX, ev.clientY, ev); }
		}, true);
	} else {
		document.addEventListener('mousemove', function (ev) {
			if (ev && typeof ev.clientX === 'number') { eyeSample(ev.clientX, ev.clientY, ev); }
		}, true);
		document.addEventListener('touchmove', function (ev) {
			var t = (ev.touches && ev.touches[0]) || null;
			if (t) { eyeSample(t.clientX, t.clientY, ev); }
		}, { passive: true, capture: true });
	}
})();

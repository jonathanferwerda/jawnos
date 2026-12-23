/* The Guide pill's eye-tracking proof of concept.

   While Eye tracking is on, pointer movement is the tracked gaze point until a
   camera gaze source feeds the same tracker (gaze_tracking.js). That camera
   gaze — and with it the OS pointer — runs only during a bounded camera
   session (`jawnosFaceGate.session(ms)`), not whenever the switches are on.
   The tracked
   point draws a ring and a small badge with the lock state, and dispatches a
   `jawnos:gaze` event. Facial recognition gates it: the tracked point unlocks
   only while the owner's face matches the enrolled profile, and the OS pointer
   moves only while unlocked and the server holds the same face match. */

(function () {
	var FACE_FRESH_MS = 8000;
	var INJECT_EVERY_MS = 66;
	// Dwell click: hold one spot this long (screen fractions) to click it.
	var DWELL_MS = 1200;
	var DWELL_RADIUS = 0.035;
	// Edge push: rest the gaze in this band (screen fractions) to scroll.
	var EDGE_BAND = 0.03;
	var EDGE_DWELL_MS = 600;
	var EDGE_STEP_MS = 300;
	// Drag: a held drag is let go when the samples stall this long.
	var DRAG_STALE_MS = 1800;
	var gaze = { last: null, samples: 0, locked: true, why: '', source: 'mouse', suppressUntil: 0, recent: [], log: [], dwell: null, pendingInject: null, edge: null, drag: null };
	var ring = null;
	var badge = null;
	var lastEventAt = 0;
	var injectBusy = false;
	var lastInjectAt = 0;
	var edgeBusy = false;

	function eyeT(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; }
	function eyeOn() { return !!window.jawnos_eye_tracking; }
	function faceOn() { return !!window.jawnos_face_tracking; }
	function eyeShutterOn() { return !!window.jawnos_camera_shutter; }
	function eyeClickOn() { return !!window.jawnos_eye_click; }
	function eyePointerOn() { return window.jawnos_eye_pointer === undefined ? true : !!window.jawnos_eye_pointer; }
	function eyeEdgeOn() { return !!window.jawnos_eye_edge; }
	function eyeDragOn() { return !!window.jawnos_eye_drag; }
	function eyeRightClickOn() { return !!window.jawnos_eye_right_click; }
	function eyeParams() {
		return {
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
			browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
		};
	}
	function eyeStatus(text) {
		var el = document.getElementById('health_eye_status');
		var next = text || '';
		if (el && el.textContent !== next) { el.textContent = next; }
	}
	// Show the shared camera's chosen mode beside the gaze status while it is
	// driving the pointer (for example: Camera: 1280×720 @ 30 fps).
	function eyeCameraSuffix() {
		if (gaze.source !== 'camera') { return ''; }
		var gate = window.jawnosFaceGate;
		if (!gate || typeof gate.cameraText !== 'function') { return ''; }
		var text = '';
		try { text = String(gate.cameraText() || ''); } catch (e) { text = ''; }
		return text ? (' · ' + eyeT('Camera') + ': ' + text) : '';
	}
	// While this page is hidden the camera normally stops. It keeps running
	// when the desktop/adaptive Jawn is on the glass (the companion script
	// owns that fact), so minimizing the WebUI does not kill the pointer.
	function eyeBackgroundActive() {
		if (eyeShutterOn()) { return false; }
		if (typeof window.jawnosCompanionCameraAllowed === 'function') {
			return window.jawnosCompanionCameraAllowed();
		}
		return !document.hidden;
	}
	// The desktop shell can draw the ring in a native click-through overlay, so
	// it stays visible over every window instead of only inside this page. The
	// shell advertises that with window.JawnDesktop.gazeOverlay; a plain browser
	// keeps the DOM ring below.
	var eyeOverlay = { shown: false, nx: null, ny: null, state: '', at: 0 };
	function eyeOverlayAvailable() {
		return !!(window.JawnDesktop && window.JawnDesktop.gazeOverlay
			&& window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.jawnos);
	}
	function eyeOverlayPost(payload) {
		try {
			window.webkit.messageHandlers.jawnos.postMessage(JSON.stringify(payload));
		} catch (e) {}
	}
	function eyeOverlayHide() {
		if (eyeOverlay.shown) {
			eyeOverlay.shown = false;
			eyeOverlayPost({ action: 'gaze_overlay', op: 'hide' });
		}
		eyeOverlay.nx = null;
		eyeOverlay.ny = null;
		eyeOverlay.state = '';
	}
	function eyeOverlaySync(visible, sample, dwellPct, locked) {
		if (!eyeOverlayAvailable()) { return false; }
		if (!visible || !sample) { eyeOverlayHide(); return false; }
		var key = (locked ? 'L' : 'U')
			+ '|' + ((gaze.edge && gaze.edge.dir) ? gaze.edge.dir : '')
			+ '|' + (gaze.drag ? 'D' : '')
			+ '|' + Math.round((dwellPct || 0) * 20);
		var now = Date.now();
		var moved = eyeOverlay.nx === null
			|| Math.abs(sample.nx - eyeOverlay.nx) > 0.0015
			|| Math.abs(sample.ny - eyeOverlay.ny) > 0.0015;
		if (!eyeOverlay.shown || moved || key !== eyeOverlay.state || (now - eyeOverlay.at) > 500) {
			eyeOverlay.shown = true;
			eyeOverlay.nx = sample.nx;
			eyeOverlay.ny = sample.ny;
			eyeOverlay.state = key;
			eyeOverlay.at = now;
			eyeOverlayPost({
				action: 'gaze_overlay',
				op: 'show',
				nx: sample.nx,
				ny: sample.ny,
				locked: locked ? 1 : 0,
				dwell: Math.round((dwellPct || 0) * 100) / 100,
				edge: (gaze.edge && gaze.edge.dir) ? gaze.edge.dir : '',
				drag: gaze.drag ? 1 : 0
			});
		}
		return true;
	}
	var eyeScreenCache = { at: 0, value: null };
	function eyeNativeMetrics() {
		try {
			if (window.JawnDisplay && typeof window.JawnDisplay.metrics === 'function') {
				var raw = window.JawnDisplay.metrics();
				var m = (typeof raw === 'string') ? JSON.parse(raw) : raw;
				if (m && Number(m.width) > 0 && Number(m.height) > 0) { return m; }
			}
		} catch (e) {}
		return null;
	}
	function eyeScreen() {
		var now = Date.now();
		if (!eyeScreenCache.value || (now - eyeScreenCache.at) > 1000) {
			var cssW = window.innerWidth || 1;
			var cssH = window.innerHeight || 1;
			var n = eyeNativeMetrics();
			if (n) {
				var pw = Number(n.pageWidth) > 0 ? Number(n.pageWidth) : cssW;
				var ph = Number(n.pageHeight) > 0 ? Number(n.pageHeight) : cssH;
				eyeScreenCache.value = {
					sx: Number(n.pageLeft) || 0,
					sy: Number(n.pageTop) || 0,
					sw: Number(n.width),
					sh: Number(n.height),
					scaleX: pw / cssW,
					scaleY: ph / cssH,
					native: true
				};
			} else {
				// Gaze works in the full-display frame, never the WebUI window: take
				// the larger extent of the reported screen and the window chrome. On
				// a scaled desktop `screen.width` may be CSS pixels while the X11
				// hit-test uses device pixels; when an outer size exceeds it, that is
				// the real display extent.
				var scr = window.screen || {};
				var sw = Number(scr.width) || 0;
				var sh = Number(scr.height) || 0;
				sw = Math.max(sw, Number(window.outerWidth) || 0);
				sh = Math.max(sh, Number(window.outerHeight) || 0);
				if (!(sw > 0)) { sw = cssW; }
				if (!(sh > 0)) { sh = cssH; }
				var sx = (typeof window.screenX === 'number') ? window.screenX : (window.screenLeft || 0);
				var sy = (typeof window.screenY === 'number') ? window.screenY : (window.screenTop || 0);
				eyeScreenCache.value = { sx: sx, sy: sy, sw: sw || 1, sh: sh || 1, scaleX: 1, scaleY: 1, native: false };
			}
			eyeScreenCache.at = now;
		}
		return eyeScreenCache.value;
	}
	function eyeToFraction(cx, cy) {
		var s = eyeScreen();
		return {
			nx: eyeClamp((s.sx + cx * (s.scaleX || 1)) / s.sw),
			ny: eyeClamp((s.sy + cy * (s.scaleY || 1)) / s.sh)
		};
	}
	function eyeFromFraction(nx, ny) {
		var s = eyeScreen();
		return {
			x: (nx * s.sw - s.sx) / (s.scaleX || 1),
			y: (ny * s.sh - s.sy) / (s.scaleY || 1)
		};
	}
	function eyeClamp(v) {
		v = Number(v);
		if (!isFinite(v)) { return 0; }
		return v < 0 ? 0 : (v > 1 ? 1 : v);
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
		if (!faceOn()) { return { needed: true, ok: false, text: eyeT('Facial recognition is off.') }; }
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
			eyeOverlayHide();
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
		if (eyeShutterOn()) {
			if (ring) { ring.style.display = 'none'; }
			if (badge) { badge.style.display = 'none'; }
			eyeOverlayHide();
			gaze.locked = true;
			gaze.why = '';
			eyeStatus(eyeT('Privacy shutter is closed.'));
			return;
		}
		var gate = faceGateInfo();
		gaze.locked = gate.needed && !gate.ok;
		gaze.why = gate.needed ? gate.text : '';
		var b = ensureBadge();
		b.style.display = 'block';
		var btext = eyeT(gaze.source === 'camera' ? 'Eye tracking (camera)' : 'Eye tracking (mouse)') + ' · '
			+ (gaze.locked ? eyeT('locked') : eyeT('unlocked'))
			+ (!eyePointerOn() ? (' · ' + eyeT('pointer detached')) : '')
			+ (gaze.drag ? (' · ' + eyeT('Drag held')) : '')
			+ (gaze.locked && gaze.why ? (' · ' + gaze.why) : '');
		if (b.textContent !== btext) { b.textContent = btext; }
		var dwellPct = 0;
		if (gaze.dwell && !gaze.dwell.fired && gaze.source === 'camera' && !gaze.locked) {
			dwellPct = Math.min(1, Math.max(0, (Date.now() - gaze.dwell.since) / DWELL_MS));
		}
		var nativeRing = eyeOverlaySync(eyeBackgroundActive() && gaze.source === 'camera' && !!gaze.last,
			gaze.last, dwellPct, gaze.locked);
		if (gaze.last) {
			var r = ensureRing();
			r.style.display = nativeRing ? 'none' : 'block';
			r.style.left = gaze.last.x + 'px';
			r.style.top = gaze.last.y + 'px';
			r.style.borderStyle = gaze.locked ? 'dashed' : 'solid';
			r.style.borderColor = gaze.locked ? '#9a9a9a' : '#ffcc00';
			r.style.opacity = gaze.locked ? '0.6' : '1';
			r.setAttribute('data-dwell', String(Math.round(dwellPct * 100)));
			r.setAttribute('data-edge', (gaze.edge && gaze.edge.dir) ? gaze.edge.dir : '');
			r.setAttribute('data-drag', gaze.drag ? '1' : '');
			r.style.background = dwellPct > 0
				? 'radial-gradient(circle, rgba(255,204,0,' + (0.10 + 0.35 * dwellPct).toFixed(2) + ') 0%, rgba(255,204,0,0) 72%)'
				: '';
		}
		var active = gaze.source === 'camera'
			? eyeT('Eye tracking is active (camera)')
			: eyeT('Eye tracking is active (mouse test)');
		var paused = (gaze.source === 'camera' && Date.now() < gaze.suppressUntil)
			? (' · ' + eyeT('Paused for the mouse')) : '';
		var detached = !eyePointerOn() ? (' · ' + eyeT('Gaze pointer is off')) : '';
		var dragging = gaze.drag ? (' · ' + eyeT('Dragging')) : '';
		eyeStatus((gaze.locked ? eyeT('Eye tracking is locked') : active)
			+ (gaze.why ? (': ' + gaze.why) : '')
			+ paused + detached + dragging + eyeCameraSuffix()
			+ (faceOn() ? (' · ' + eyeT('Samples') + ': ' + gaze.samples) : ''));
	}

	// Dwell click: while the camera gaze is unlocked, holding one spot for about
	// a second presses the left button there. Moving away re-arms it; the server
	// enforces the same face lease and the dwell-click switch.
	function eyeDwellReset() {
		gaze.dwell = null;
		gaze.pendingInject = null;
	}
	function eyeDwellUpdate(sample) {
		if (!sample || sample.source !== 'camera' || !eyeOn() || !eyeClickOn()) {
			eyeDwellReset();
			return;
		}
		var gate = faceGateInfo();
		var unlocked = !(gate.needed && !gate.ok);
		if (!faceOn() || !eyeBackgroundActive() || !unlocked || Date.now() < gaze.suppressUntil) {
			eyeDwellReset();
			return;
		}
		if (eyePointerOn() && eyeEdgeOn() && !gaze.drag && eyeEdgeDir(sample)) {
			eyeDwellReset();
			return;
		}
		var now = sample.t;
		if (!gaze.dwell) {
			gaze.dwell = { nx: sample.nx, ny: sample.ny, since: now, fired: false };
			return;
		}
		var dx = sample.nx - gaze.dwell.nx;
		var dy = sample.ny - gaze.dwell.ny;
		if ((dx * dx + dy * dy) > (DWELL_RADIUS * DWELL_RADIUS)) {
			gaze.dwell = { nx: sample.nx, ny: sample.ny, since: now, fired: false };
			return;
		}
		if (gaze.dwell.fired) { return; }
		if ((now - gaze.dwell.since) >= DWELL_MS) {
			gaze.dwell.fired = true;
			if (gaze.drag || (eyeDragOn() && eyePointerOn())) {
				if (gaze.drag) { eyeDragRelease(sample, false); }
				else { eyeDragStart(sample); }
			} else {
				eyeInject(sample, { click: true, button: eyeRightClickOn() ? 'right' : 'left' });
			}
		}
	}

	// Drag by dwelling: first dwell grabs the spot (button down), the next dwell
	// drops it; the gaze moves the pointer while held. A held drag is let go when
	// the face locks, the pointer detaches, the switch goes off, the mouse takes
	// over, the session stalls or the page is hidden, so a button cannot stick.
	function eyeDragReset() {
		if (gaze.drag && gaze.drag.timer) { clearTimeout(gaze.drag.timer); }
		gaze.drag = null;
	}
	function eyeDragTouch() {
		if (!gaze.drag) { return; }
		if (gaze.drag.timer) { clearTimeout(gaze.drag.timer); }
		gaze.drag.timer = setTimeout(function () {
			if (!gaze.drag) { return; }
			eyeDragRelease(gaze.last, true);
		}, DRAG_STALE_MS);
	}
	function eyeDragStart(sample) {
		if (!sample || gaze.drag) { return; }
		gaze.drag = { nx: sample.nx, ny: sample.ny, timer: null };
		eyeDragTouch();
		eyeInject(sample, { drag: 'start' });
		eyeRender();
	}
	function eyeDragRelease(sample, immediate) {
		if (!gaze.drag) { return; }
		var d = gaze.drag;
		eyeDragReset();
		if (gaze.pendingInject && gaze.pendingInject.opts && gaze.pendingInject.opts.drag === 'start') {
			gaze.pendingInject = null;
		}
		var body = $.extend({
			drag: 'end',
			nx: (sample && typeof sample.nx === 'number') ? sample.nx : d.nx,
			ny: (sample && typeof sample.ny === 'number') ? sample.ny : d.ny,
			from_x: d.nx, from_y: d.ny,
		}, eyeParams());
		if (immediate && navigator.sendBeacon) {
			try {
				var blob = new Blob([new URLSearchParams(body).toString()], { type: 'application/x-www-form-urlencoded' });
				if (navigator.sendBeacon('/manager/intelligence/gaze', blob)) {
					eyeRender();
					return;
				}
			} catch (e) {}
		}
		$.ajax({
			url: '/manager/intelligence/gaze',
			type: 'POST',
			data: body,
			dataType: 'json',
			timeout: 4000,
			success: function (r) {
				if (r && r.ok) { return; }
				if (r && r.locked) { gaze.suppressUntil = Date.now() + 1500; }
				if (r && r.error) { eyeStatus(r.error); }
			},
			error: function () { gaze.suppressUntil = Date.now() + 1500; }
		});
		eyeRender();
	}
	function eyeDragWatch(sample) {
		if (!gaze.drag) { return; }
		var gate = faceGateInfo();
		var unlocked = !(gate.needed && !gate.ok);
		if (!sample || sample.source !== 'camera' || !eyeOn() || !faceOn() || !eyeClickOn()
			|| !eyeDragOn() || !eyePointerOn() || !eyeBackgroundActive() || !unlocked
			|| Date.now() < gaze.suppressUntil) {
			eyeDragRelease(sample, false);
			return;
		}
		eyeDragTouch();
	}

	// Edge push: resting the gaze in the outer band of the screen scrolls the
	// content under it (the wheel follows the same gaze point). Only while the
	// gaze is attached to the pointer and unlocked; moving out of the band stops
	// it, and the outer band does not dwell-click.
	function eyeEdgeDir(sample) {
		if (!sample || typeof sample.nx !== 'number' || typeof sample.ny !== 'number') { return null; }
		var nx = eyeClamp(sample.nx);
		var ny = eyeClamp(sample.ny);
		var dl = nx, dr = 1 - nx, dt = ny, db = 1 - ny;
		var m = Math.min(dl, dr, dt, db);
		if (m > EDGE_BAND) { return null; }
		if (m === dl) { return 'left'; }
		if (m === dr) { return 'right'; }
		if (m === dt) { return 'up'; }
		return 'down';
	}
	function eyeEdgeReset() { gaze.edge = null; }
	function eyeEdgeUpdate(sample) {
		if (!sample || sample.source !== 'camera' || !eyeOn() || !eyePointerOn() || !eyeEdgeOn() || gaze.drag) {
			eyeEdgeReset();
			return;
		}
		var gate = faceGateInfo();
		var unlocked = !(gate.needed && !gate.ok);
		if (!faceOn() || !eyeBackgroundActive() || !unlocked || Date.now() < gaze.suppressUntil) {
			eyeEdgeReset();
			return;
		}
		var dir = eyeEdgeDir(sample);
		if (!dir) { eyeEdgeReset(); return; }
		var now = sample.t;
		if (!gaze.edge || gaze.edge.dir !== dir) {
			gaze.edge = { dir: dir, since: now, last: 0 };
			return;
		}
		if ((now - gaze.edge.since) < EDGE_DWELL_MS) { return; }
		if (gaze.edge.last && (now - gaze.edge.last) < EDGE_STEP_MS) { return; }
		gaze.edge.last = now;
		eyePush(sample, dir);
	}

	function eyeSample(x, y, ev, opts) {
		if (!eyeOn()) { return; }
		opts = opts || {};
		var source = (opts.source === 'camera') ? 'camera' : 'mouse';
		if (source === 'mouse' && gaze.source === 'camera') { return; }
		if (source === 'camera' && gaze.source !== 'camera') {
			gaze.source = 'camera';
			gaze.suppressUntil = 0;
		}
		var frac = eyeToFraction(x, y);
		var nx = (typeof opts.nx === 'number') ? opts.nx : frac.nx;
		var ny = (typeof opts.ny === 'number') ? opts.ny : frac.ny;
		var now = Date.now();
		var sample = {
			x: x, y: y,
			nx: eyeClamp(nx),
			ny: eyeClamp(ny),
			t: now,
			source: source,
			pointerType: (ev && ev.pointerType) ? ev.pointerType : (source === 'camera' ? 'gaze' : 'mouse'),
			samples: ++gaze.samples
		};
		gaze.last = sample;
		gaze.recent.push({ x: x, y: y });
		if (gaze.recent.length > 4) { gaze.recent.shift(); }
		// A short in-memory log of where the camera saw the eyes, for the Guide's
		// turn context. It never leaves this array except as the next turn's
		// few samples, and is not written to storage.
		if (source === 'camera') {
			gaze.log.push({ nx: sample.nx, ny: sample.ny, t: now });
			if (gaze.log.length > 24) { gaze.log.shift(); }
		}
		eyeDwellUpdate(sample);
		eyeEdgeUpdate(sample);
		eyeDragWatch(sample);
		eyeRender();
		if (source === 'camera' && !gaze.locked && now >= gaze.suppressUntil && eyePointerOn()) {
			eyeInject(sample);
		}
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

	function eyeInject(sample, opts) {
		if (opts === true) { opts = { click: true }; }
		opts = opts || {};
		if (!eyeOn() || !faceOn()) { return; }
		if (!sample || typeof sample.nx !== 'number' || typeof sample.ny !== 'number') { return; }
		var urgent = !!(opts.click || opts.drag);
		var now = Date.now();
		if (now < gaze.suppressUntil) { return; }
		if (injectBusy) {
			if (urgent) { gaze.pendingInject = { sample: sample, opts: opts }; }
			return;
		}
		if (!urgent && (now - lastInjectAt) < INJECT_EVERY_MS) { return; }
		injectBusy = true;
		lastInjectAt = now;
		var s = eyeScreen();
		var body = $.extend({
			nx: sample.nx, ny: sample.ny,
			// The full-screen frame these fractions span (device px), so the
			// server hit-tests the eyes against the same extents the page used.
			frame_w: Math.round(s.sw), frame_h: Math.round(s.sh),
		}, eyeParams());
		if (opts.click) {
			body.click = 1;
			if (opts.button === 'right') { body.button = 'right'; }
		}
		if (opts.drag) { body.drag = opts.drag; }
		$.ajax({
			url: '/manager/intelligence/gaze',
			type: 'POST',
			data: body,
			dataType: 'json',
			timeout: 4000,
			success: function (r) {
				if (r && r.ok) { return; }
				if (r && r.locked) { gaze.suppressUntil = Date.now() + 1500; }
				if (r && r.error) { eyeStatus(r.error); }
			},
			error: function () {
				gaze.suppressUntil = Date.now() + 1500;
			},
			complete: function () {
				injectBusy = false;
				var pending = gaze.pendingInject;
				gaze.pendingInject = null;
				if (pending && pending.opts && pending.opts.drag === 'start' && !gaze.drag) { pending = null; }
				if (pending && Date.now() >= gaze.suppressUntil) { eyeInject(pending.sample, pending.opts); }
			}
		});
	}

	function eyePush(sample, dir) {
		if (edgeBusy || !eyeOn() || !faceOn() || !eyePointerOn() || !eyeEdgeOn() || gaze.drag) { return; }
		if (Date.now() < gaze.suppressUntil) { return; }
		edgeBusy = true;
		var s = eyeScreen();
		$.ajax({
			url: '/manager/intelligence/gaze',
			type: 'POST',
			data: $.extend({
				nx: sample.nx, ny: sample.ny,
				frame_w: Math.round(s.sw), frame_h: Math.round(s.sh),
				wheel: dir,
			}, eyeParams()),
			dataType: 'json',
			timeout: 4000,
			success: function (r) {
				if (r && r.ok) { return; }
				if (r && r.locked) { gaze.suppressUntil = Date.now() + 1500; }
				if (r && r.error) { eyeStatus(r.error); }
			},
			error: function () { gaze.suppressUntil = Date.now() + 1500; },
			complete: function () { edgeBusy = false; }
		});
	}

	function eyeBool(v) {
		if (v === true || v === 1 || v === '1' || v === 'on') { return 1; }
		if (v === false || v === 0 || v === '0' || v === 'off') { return 0; }
		return null;
	}
	function eyeSetState(on, face) {
		var e = eyeBool(on);
		if (e !== null) {
			window.jawnos_eye_tracking = e;
			var eBox = document.getElementById('health_eye_tracking');
			if (eBox) { eBox.checked = !!e; }
		}
		var f = eyeBool(face);
		if (f !== null) {
			window.jawnos_face_tracking = f;
			var fBox = document.getElementById('health_face_tracking');
			if (fBox) { fBox.checked = !!f; }
		}
		eyeApply();
	}

	function eyeApply() {
		if (!eyeOn()) { gaze.log = []; }
		var eBox = document.getElementById('health_eye_tracking');
		if (eBox) { eBox.checked = eyeOn(); }
		var fBox = document.getElementById('health_face_tracking');
		if (fBox) { fBox.checked = faceOn(); }
		var cBox = document.getElementById('health_eye_click');
		if (cBox) { cBox.checked = eyeClickOn(); }
		var pBox = document.getElementById('health_eye_pointer');
		if (pBox) { pBox.checked = eyePointerOn(); }
		var rBox = document.getElementById('health_eye_right_click');
		if (rBox) { rBox.checked = eyeRightClickOn(); }
		var dBox = document.getElementById('health_eye_drag');
		if (dBox) { dBox.checked = eyeDragOn(); }
		var gBox = document.getElementById('health_eye_edge');
		if (gBox) { gBox.checked = eyeEdgeOn(); }
		if (!eyeOn() || !eyeClickOn()) { eyeDwellReset(); }
		if (!eyePointerOn() || !eyeEdgeOn()) { eyeEdgeReset(); }
		if (gaze.drag && (!eyeOn() || !eyeClickOn() || !eyeDragOn() || !eyePointerOn() || !eyeBackgroundActive())) {
			eyeDragRelease(gaze.last, document.hidden);
		}
		if (typeof window.jawnosGazeSync === 'function') { window.jawnosGazeSync(); }
		// Facial recognition gates eye tracking; on its own it must not hold the
		// camera open. While both switches are on and the page is visible the gaze
		// holds the shared stream continuously (and re-verifies the owner face
		// inside the server's short lease), so gesture windows and Guide turns do
		// not end the gaze when their own session closes.
		if (eyeOn() && faceOn() && eyeBackgroundActive()) {
			if (window.jawnosFaceGate && typeof window.jawnosFaceGate.start === 'function') {
				window.jawnosFaceGate.start();
			}
			if (window.jawnosFaceGate && typeof window.jawnosFaceGate.holdStart === 'function') {
				var held = window.jawnosFaceGate.holdStart('gaze');
				if (held && typeof held.catch === 'function') { held.catch(function () {}); }
			}
		} else {
			if (window.jawnosFaceGate && typeof window.jawnosFaceGate.holdStop === 'function') {
				window.jawnosFaceGate.holdStop('gaze');
			}
			if (window.jawnosFaceGate && typeof window.jawnosFaceGate.stop === 'function') {
				window.jawnosFaceGate.stop();
			}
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
				else if (op === 'eye_click') { window.jawnos_eye_click = (r.value === 'on') ? 1 : 0; }
				else if (op === 'eye_pointer') { window.jawnos_eye_pointer = (r.value === 'on') ? 1 : 0; }
				else if (op === 'eye_edge') { window.jawnos_eye_edge = (r.value === 'on') ? 1 : 0; }
				else if (op === 'eye_drag') { window.jawnos_eye_drag = (r.value === 'on') ? 1 : 0; }
				else if (op === 'eye_right_click') { window.jawnos_eye_right_click = (r.value === 'on') ? 1 : 0; }
				eyeApply();
				if (typeof done === 'function') { done(r); }
			},
			error: function () {
				if (box) { box.checked = !box.checked; }
				eyeStatus(eyeT('The switch could not be saved.'));
			}
		});
	}

	// A physical pointer is the person taking over from the eyes: pause the
	// camera pointer for a moment instead of fighting the injected moves. Our
	// own injected moves land on the same point and stay inside this radius.
	function eyePointerLocal(ev) {
		if (gaze.source !== 'camera') { return false; }
		if (ev && ev.type === 'pointerdown') {
			gaze.suppressUntil = Date.now() + 1500;
			eyeDwellReset();
			eyeEdgeReset();
			eyeDragRelease(gaze.last, false);
			eyeRender();
			return true;
		}
		if (ev && typeof ev.clientX === 'number' && typeof ev.clientY === 'number' && gaze.recent.length) {
			// A gaze point outside the viewport makes the browser deliver a
			// boundary pointermove at the window edge; that is our own injected
			// move leaving the page, not the person taking the mouse.
			var latest = gaze.recent[gaze.recent.length - 1];
			var vw = window.innerWidth || 0;
			var vh = window.innerHeight || 0;
			var outside = latest.x < 0 || latest.y < 0 || latest.x > vw || latest.y > vh;
			if (!outside) {
				var near = false;
				for (var i = 0; i < gaze.recent.length; i++) {
					var dx = ev.clientX - gaze.recent[i].x;
					var dy = ev.clientY - gaze.recent[i].y;
					if ((dx * dx + dy * dy) <= (24 * 24)) { near = true; break; }
				}
				if (!near) {
					gaze.suppressUntil = Date.now() + 1500;
					eyeDwellReset();
					eyeEdgeReset();
					eyeDragRelease(gaze.last, false);
					eyeRender();
				}
			}
		}
		return true;
	}

	/* The last few camera gaze samples, in memory only, as a turn body the
	   Guide's page sends with its question. Fewer than three samples is not a
	   look at anything, so no body is sent then. No sample is stored. */
	var GAZE_TURN_AGE_MS = 2500;
	var GAZE_TURN_MIN = 3;
	var GAZE_TURN_MAX = 12;
	function eyeGazeTurn(opts) {
		if (!eyeOn() || gaze.source !== 'camera') { return null; }
		opts = opts || {};
		var age = (typeof opts.maxAgeMs === 'number' && opts.maxAgeMs > 0) ? opts.maxAgeMs : GAZE_TURN_AGE_MS;
		var cap = (typeof opts.maxCount === 'number' && opts.maxCount > 0) ? opts.maxCount : GAZE_TURN_MAX;
		var now = Date.now();
		var out = [];
		for (var i = gaze.log.length - 1; i >= 0 && out.length < cap; i--) {
			var s = gaze.log[i];
			if (!s || !isFinite(s.nx) || !isFinite(s.ny)) { continue; }
			if ((now - s.t) > age) { continue; }
			out.push({ nx: s.nx, ny: s.ny });
		}
		if (out.length < GAZE_TURN_MIN) { return null; }
		out.reverse();
		return { samples: out };
	}

	window.jawnosGazeTurn = eyeGazeTurn;
	window.jawnosEyeScreen = { screen: eyeScreen, toFraction: eyeToFraction, fromFraction: eyeFromFraction };
	window.jawnosEyeTrackingSet = eyeSetState;
	window.jawnosEyePointerSet = function (value) {
		var b = eyeBool(value);
		if (b !== null) { window.jawnos_eye_pointer = b; }
		var box = document.getElementById('health_eye_pointer');
		if (box) { box.checked = !!window.jawnos_eye_pointer; }
		if (!eyePointerOn()) { eyeEdgeReset(); }
		eyeApply();
	};
	window.jawnosEyeEdgeSet = function (value) {
		var b = eyeBool(value);
		if (b !== null) { window.jawnos_eye_edge = b; }
		var box = document.getElementById('health_eye_edge');
		if (box) { box.checked = !!window.jawnos_eye_edge; }
		if (!eyeEdgeOn()) { eyeEdgeReset(); }
		eyeApply();
	};
	window.jawnosEyeDragSet = function (value) {
		var b = eyeBool(value);
		if (b !== null) { window.jawnos_eye_drag = b; }
		var box = document.getElementById('health_eye_drag');
		if (box) { box.checked = !!window.jawnos_eye_drag; }
		if (!eyeDragOn()) { eyeDragRelease(gaze.last, false); }
		eyeApply();
	};
	window.jawnosEyeRightClickSet = function (value) {
		var b = eyeBool(value);
		if (b !== null) { window.jawnos_eye_right_click = b; }
		var box = document.getElementById('health_eye_right_click');
		if (box) { box.checked = !!window.jawnos_eye_right_click; }
		eyeApply();
	};
	window.jawnosEyeTracking = {
		sample: eyeSample,
		setSource: function (src) {
			src = (src === 'camera') ? 'camera' : 'mouse';
			if (gaze.source !== src) {
				if (gaze.drag) { eyeDragRelease(gaze.last, false); }
				gaze.source = src;
				gaze.last = null;
				gaze.recent = [];
				gaze.log = [];
				gaze.suppressUntil = 0;
				eyeDwellReset();
				eyeEdgeReset();
				eyeRender();
			}
		},
		source: function () { return gaze.source; },
		state: function () { return gaze; },
		status: eyeStatus
	};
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
		$(document).on('change', '#health_eye_click', function () {
			var box = this;
			eyePost('eye_click', $(box).is(':checked') ? 'on' : 'off', box);
		});
		$(document).on('change', '#health_eye_pointer', function () {
			var box = this;
			eyePost('eye_pointer', $(box).is(':checked') ? 'on' : 'off', box);
		});
		$(document).on('change', '#health_eye_edge', function () {
			var box = this;
			eyePost('eye_edge', $(box).is(':checked') ? 'on' : 'off', box);
		});
		$(document).on('change', '#health_eye_drag', function () {
			var box = this;
			eyePost('eye_drag', $(box).is(':checked') ? 'on' : 'off', box);
		});
		$(document).on('change', '#health_eye_right_click', function () {
			var box = this;
			eyePost('eye_right_click', $(box).is(':checked') ? 'on' : 'off', box);
		});
		$(function () { eyeApply(); });
	}

	window.addEventListener('resize', function () { eyeScreenCache.at = 0; });
	document.addEventListener('visibilitychange', function () { eyeApply(); });
	window.addEventListener('pagehide', function () {
		if (gaze.drag) { eyeDragRelease(gaze.last, true); }
		eyeOverlayHide();
	});
	if (window.PointerEvent) {
		document.addEventListener('pointermove', function (ev) {
			if (!ev || typeof ev.clientX !== 'number') { return; }
			if (eyePointerLocal(ev)) { return; }
			eyeSample(ev.clientX, ev.clientY, ev);
		}, true);
		document.addEventListener('pointerdown', function (ev) {
			if (!ev || typeof ev.clientX !== 'number') { return; }
			if (eyePointerLocal(ev)) { return; }
			eyeSample(ev.clientX, ev.clientY, ev);
		}, true);
	} else {
		document.addEventListener('mousemove', function (ev) {
			if (!ev || typeof ev.clientX !== 'number') { return; }
			if (eyePointerLocal(ev)) { return; }
			eyeSample(ev.clientX, ev.clientY, ev);
		}, true);
		document.addEventListener('touchmove', function (ev) {
			var t = (ev.touches && ev.touches[0]) || null;
			if (!t) { return; }
			if (eyePointerLocal({ type: ev.type, clientX: t.clientX, clientY: t.clientY })) { return; }
			eyeSample(t.clientX, t.clientY, ev);
		}, { passive: true, capture: true });
	}
})();

/* The Guide pill's face profile and the eye-tracking gate.

   face-api.js and its three small nets are vendored under
   /js/vendor/face-api and fetched only when a face is needed: an enrol, or the
   one check at the start of a bounded camera session. Ticking Facial
   recognition or Eye tracking on does NOT open the camera; the stream runs in
   sessions (`jawnosFaceGate.session(ms)`) that a Guide turn or a calibration
   opens, and closes when the last one ends. Only the 128-number
   descriptor leaves the page; no picture is uploaded or kept. The server
   compares it with the owner's sealed profile and answers verified or not. */

(function () {
	var FACE_API_SRC = '/js/vendor/face-api/face-api.min.js';
	var FACE_MODEL_URI = '/js/vendor/face-api/weights';
	var faceState = {
		api: 'idle',
		ready: null,
		stream: null,
		video: null,
		opening: null,
		starting: false,
		verifying: false,
		sessionTimer: null,
		sessionUntil: 0,
		sessions: 0,
		holds: {},
		verifyTimer: null,
		wantVerify: false,
		enrolling: false,
		enrollTimer: null,
		enrollTries: 0,
		gate: { state: 'idle', at: 0, distance: null, percent: null, message: '' }
	};
	// The engine's vision worker, when it owns the camera: the browser face
	// check reads its packed frames and face-api never opens the device.
	var visionState = {
		active: false,
		owned: false,
		wanted: false,
		starting: null,
		info: null,
		status: null,
		statusAt: 0,
		statusPending: null
	};

	function faceT(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; }
	function faceEsc(s) {
		if (typeof guideEsc === 'function') { return guideEsc(s); }
		return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
			return '&#' + c.charCodeAt(0) + ';';
		});
	}
	function faceNote(text) {
		var el = document.getElementById('health_face_note');
		if (el) { el.textContent = text || ''; }
	}
	// The camera normally stops while the page is hidden. It keeps running when
	// the desktop/adaptive Jawn is on the glass, so a minimized WebUI keeps the
	// pointer alive; the companion script owns that fact. A closed privacy
	// shutter always blocks the camera, even with the switches on.
	function faceShutterOn() { return !!window.jawnos_camera_shutter; }
	function faceCameraAllowed() {
		if (faceShutterOn()) { return false; }
		if (typeof window.jawnosCompanionCameraAllowed === 'function') {
			return window.jawnosCompanionCameraAllowed();
		}
		return !document.hidden;
	}
	function faceWhen(ms) {
		var n = parseInt(ms, 10);
		if (!isFinite(n) || n <= 0) { return ''; }
		try { return new Date(n).toLocaleString(); } catch (e) { return ''; }
	}
	function faceParams() {
		return {
			device_uuid: (typeof jawnDeviceUuid === 'function') ? jawnDeviceUuid() : '',
			browser_tab_id: (typeof jawnosMediaTab === 'function') ? jawnosMediaTab() : ''
		};
	}
	function facePost(data, opts) {
		opts = opts || {};
		return $.ajax($.extend({
			url: '/manager/intelligence/face',
			type: 'POST',
			data: $.extend({}, data, faceParams()),
			dataType: 'json',
			timeout: opts.timeout || 30000
		}, opts));
	}

	function faceProfilesRender(list) {
		var box = document.getElementById('health_face_profiles');
		if (!box) { return; }
		list = $.isArray(list) ? list : [];
		if (!list.length) {
			$(box).html('<div class="health_note">' + faceEsc(faceT('No face profiles yet.')) + '</div>');
			return;
		}
		var html = '';
		for (var i = 0; i < list.length; i++) {
			var p = (list[i] && typeof list[i] === 'object') ? list[i] : {};
			html += '<div class="health_voice_profile health_face_profile">'
				+ '<span class="health_voice_who">' + faceEsc(p.name || faceT('Unnamed')) + '</span>'
				+ '<span class="health_voice_when">' + faceEsc(p.when || faceWhen(p.created)) + '</span>'
				+ '<button type="button" class="health_remove health_face_forget"'
				+ ' data-uuid="' + faceEsc(p.uuid || '') + '"'
				+ ' data-name="' + faceEsc(p.name || '') + '">'
				+ faceEsc(faceT('Forget')) + '</button>'
				+ '</div>';
		}
		$(box).html(html);
	}

	function faceGateSet(state, message, distance, percent) {
		var fresh = (state === 'verified' || state === 'mismatch' || state === 'none');
		faceState.gate = {
			state: state,
			at: fresh ? Date.now() : 0,
			distance: (typeof distance === 'number') ? distance : null,
			percent: (typeof percent === 'number') ? percent : null,
			message: message || ''
		};
		if (typeof window.jawnosEyeTrackingFaceUpdate === 'function') {
			try { window.jawnosEyeTrackingFaceUpdate(); } catch (e) {}
		}
	}

	function faceLoadScript() {
		return new Promise(function (resolve, reject) {
			if (window.faceapi) { resolve(window.faceapi); return; }
			var s = document.createElement('script');
			s.src = FACE_API_SRC;
			s.async = true;
			s.onload = function () {
				if (window.faceapi) { resolve(window.faceapi); }
				else { reject(new Error(faceT('The face reader could not be loaded.'))); }
			};
			s.onerror = function () { reject(new Error(faceT('The face reader could not be loaded.'))); };
			(document.head || document.documentElement).appendChild(s);
		});
	}

	function faceLoad() {
		if (faceState.api === 'ready' && window.faceapi) { return Promise.resolve(window.faceapi); }
		if (faceState.ready) { return faceState.ready; }
		faceState.api = 'loading';
		faceState.ready = faceLoadScript().then(function (faceapi) {
			return Promise.all([
				faceapi.nets.tinyFaceDetector.loadFromUri(FACE_MODEL_URI),
				faceapi.nets.faceLandmark68Net.loadFromUri(FACE_MODEL_URI),
				faceapi.nets.faceRecognitionNet.loadFromUri(FACE_MODEL_URI)
			]).then(function () {
				faceState.api = 'ready';
				return faceapi;
			});
		}).catch(function (err) {
			faceState.api = 'error';
			faceState.ready = null;
			throw err;
		});
		return faceState.ready;
	}

	function faceOpenCamera() {
		if (faceShutterOn()) { return Promise.reject(new Error(faceT('The privacy shutter is closed.'))); }
		if (faceState.stream && faceState.video) { return Promise.resolve(faceState.video); }
		if (faceState.opening) { return faceState.opening; }
		if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
			return Promise.reject(new Error(faceT('This window cannot reach a camera.')));
		}
		faceState.opening = navigator.mediaDevices.getUserMedia({
			audio: false,
			video: { facingMode: 'user', width: { ideal: 1920 }, height: { ideal: 1080 }, frameRate: { ideal: 30 } }
		}).then(function (stream) {
			faceState.stream = stream;
			var video = document.createElement('video');
			video.autoplay = true;
			video.muted = true;
			video.defaultMuted = true;
			video.playsInline = true;
			video.setAttribute('playsinline', '');
			video.style.display = 'none';
			document.body.appendChild(video);
			faceState.video = video;
			video.srcObject = stream;
			try { video.play().catch(function () {}); } catch (e) {}
			return new Promise(function (resolve, reject) {
				var tries = 0;
				var tick = function () {
					if (video.videoWidth > 0 && video.videoHeight > 0) { resolve(video); return; }
					if (++tries > 120) { reject(new Error(faceT('The camera did not start.'))); return; }
					setTimeout(tick, 50);
				};
				tick();
			});
		}).then(function (video) {
			faceState.opening = null;
			return video;
		}, function (err) {
			faceState.opening = null;
			throw err;
		});
		return faceState.opening;
	}

	function faceEnsureCamera() {
		if (faceShutterOn()) { return Promise.reject(new Error(faceT('The privacy shutter is closed.'))); }
		if (faceState.stream && faceState.video) { return Promise.resolve(faceState.video); }
		return faceEnsureEngine().then(function (engine) {
			if (engine) { return faceEngineVideo(); }
			return faceLoad().then(function () { return faceOpenCamera(); });
		});
	}

	function faceCloseCamera() {
		if (faceState.video) {
			try { faceState.video.srcObject = null; } catch (e) {}
			try { if (faceState.video.parentNode) { faceState.video.parentNode.removeChild(faceState.video); } } catch (e) {}
			faceState.video = null;
		}
		if (faceState.stream) {
			try { faceState.stream.getTracks().forEach(function (t) { try { t.stop(); } catch (e) {} }); } catch (e) {}
			faceState.stream = null;
		}
	}

	// The chosen mode of the one shared camera: the engine's capture when it
	// owns the device, else the live video track's real settings (width, height
	// and frame rate), with the video's own extents as a fallback when
	// getSettings() is absent. Null while the camera is closed.
	function faceCameraReading() {
		if (visionState.active && visionState.info) {
			var info = visionState.info;
			if (info.width > 0 && info.height > 0) {
				return {
					width: Math.round(info.width),
					height: Math.round(info.height),
					frameRate: (info.fps > 0) ? Math.round(info.fps) : 0,
					label: String(info.device || '')
				};
			}
		}
		var video = faceState.video;
		var track = null;
		try {
			if (faceState.stream && typeof faceState.stream.getVideoTracks === 'function') {
				track = faceState.stream.getVideoTracks()[0] || null;
			}
		} catch (e) { track = null; }
		var settings = null;
		try {
			if (track && typeof track.getSettings === 'function') { settings = track.getSettings(); }
		} catch (e) { settings = null; }
		var width = Number(settings && settings.width) || Number(video && video.videoWidth) || 0;
		var height = Number(settings && settings.height) || Number(video && video.videoHeight) || 0;
		var fps = Number(settings && settings.frameRate) || 0;
		if (!(width > 0 && height > 0)) { return null; }
		var label = '';
		try { label = (track && track.label) ? String(track.label) : ''; } catch (e) { label = ''; }
		return {
			width: Math.round(width),
			height: Math.round(height),
			frameRate: (fps > 0) ? Math.round(fps) : 0,
			label: label
		};
	}
	function faceCameraFormat(reading) {
		if (!reading || !(reading.width > 0) || !(reading.height > 0)) { return ''; }
		var text = Math.round(reading.width) + '×' + Math.round(reading.height);
		var fps = Number(reading.frameRate);
		if (fps > 0) { text += ' @ ' + Math.round(fps) + ' fps'; }
		return text;
	}
	function faceCameraText() {
		return faceCameraFormat(faceCameraReading());
	}

	// --- engine vision (engine first, browser fallback) ----------------------
	function visionGet(url) {
		return $.ajax({ url: url, type: 'GET', dataType: 'json', timeout: 6000 });
	}
	function visionPost(url, data) {
		return $.ajax({ url: url, type: 'POST', data: data || {}, dataType: 'json', timeout: 6000 });
	}
	function visionStatus() {
		if (visionState.statusPending) { return visionState.statusPending; }
		var p = visionGet('/manager/vision/status').then(function (r) {
			visionState.statusPending = null;
			if (r && r.ok && r.vision) {
				visionState.status = r.vision;
				visionState.statusAt = Date.now();
				if (!r.vision.running) {
					visionState.active = false;
					visionState.owned = false;
					visionState.info = null;
				}
				return r.vision;
			}
			return null;
		}, function () {
			visionState.statusPending = null;
			return null;
		});
		visionState.statusPending = p;
		return p;
	}
	function visionReady(vision) {
		return !!(vision && vision.running && vision.models && vision.face_models);
	}
	function visionWaitReady(initial, deadline) {
		if (visionReady(initial)) { return Promise.resolve(initial); }
		return new Promise(function (resolve) {
			var tries = 0;
			var step = function () {
				visionStatus().then(function (vision) {
					if (visionReady(vision)) { resolve(vision); return; }
					if (vision && (!vision.running || vision.model_error || vision.face_error)) {
						resolve(null);
						return;
					}
					if (Date.now() >= deadline || ++tries > 30) { resolve(null); return; }
					setTimeout(step, 100);
				});
			};
			step();
		});
	}
	function visionStart() {
		visionState.wanted = true;
		if (visionState.active) { return Promise.resolve(true); }
		if (visionState.starting) { return visionState.starting; }
		visionState.starting = visionPost('/manager/vision/start').then(function (r) {
			visionState.starting = null;
			if (!visionState.wanted) {
				if (r && r.ok && r.owned) { visionPost('/manager/vision/stop').fail(function () {}); }
				return false;
			}
			if (!r || !r.ok || !r.vision || !r.vision.running) { return false; }
			visionState.active = true;
			visionState.owned = !!r.owned;
			visionState.status = r.vision;
			visionState.statusAt = Date.now();
			visionState.info = {
				width: Number(r.vision.width) || 0,
				height: Number(r.vision.height) || 0,
				fps: (r.vision.fps && Number(r.vision.fps.value)) || 0,
				device: String(r.vision.device || '')
			};
			return visionWaitReady(r.vision, Date.now() + 4000).then(function (ready) {
				if (!ready || !visionState.wanted) {
					visionState.active = false;
					visionState.info = null;
					if (visionState.owned) {
						visionState.owned = false;
						try { visionPost('/manager/vision/stop').fail(function () {}); } catch (e) {}
					}
					return false;
				}
				visionState.status = ready;
				return true;
			});
		}, function () {
			visionState.starting = null;
			return false;
		});
		return visionState.starting;
	}
	function visionStop() {
		visionState.wanted = false;
		var was = visionState.active;
		var owned = visionState.owned;
		visionState.active = false;
		visionState.owned = false;
		visionState.info = null;
		visionState.status = null;
		visionState.statusAt = 0;
		if (!was || !owned) { return; }
		try { visionPost('/manager/vision/stop').fail(function () {}); } catch (e) {}
	}
	// A bounded lease on the engine's motion-gated hand pass: gesture training
	// holds a pose still, so the motion tail alone would stop fresh hand samples
	// mid-window. 0 releases the lease immediately.
	function visionHold(ms) {
		var n = Number(ms);
		if (!isFinite(n) || n < 0) { n = 0; }
		n = Math.round(n);
		if (n > 30000) { n = 30000; }
		if (n > 0 && !visionState.active) { return Promise.resolve(false); }
		return visionPost('/manager/vision/hold', { ms: n }).then(function (r) {
			return !!(r && r.ok);
		}, function () { return false; });
	}
	function faceEnsureEngine() {
		if (visionState.active) { return Promise.resolve(true); }
		if (!faceCameraAllowed()) { return Promise.resolve(false); }
		return visionStart();
	}
	function faceEngineVideo() {
		var info = visionState.info || {};
		return {
			__jawnosEngineVision: true,
			readyState: 2,
			videoWidth: Number(info.width) || 0,
			videoHeight: Number(info.height) || 0
		};
	}
	function faceEngineCanvas() {
		return visionGet('/manager/vision/frame').then(function (r) {
			if (!r || !r.ok || !r.b64 || !(r.width > 0) || !(r.height > 0)) {
				throw new Error((r && r.error) || faceT('The camera frame could not be read.'));
			}
			var raw = atob(r.b64);
			var bytes = new Uint8Array(raw.length);
			for (var i = 0; i < raw.length; i++) { bytes[i] = raw.charCodeAt(i); }
			if (bytes.length !== r.width * r.height * 4) {
				throw new Error(faceT('The camera frame could not be read.'));
			}
			var canvas = document.createElement('canvas');
			canvas.width = r.width;
			canvas.height = r.height;
			var ctx = canvas.getContext('2d');
			if (!ctx || typeof ctx.createImageData !== 'function') {
				throw new Error(faceT('The camera frame could not be read.'));
			}
			var img = ctx.createImageData(r.width, r.height);
			img.data.set(bytes);
			ctx.putImageData(img, 0, 0);
			return canvas;
		});
	}

	function faceDescriptorFromCanvas(faceapi, canvas) {
		var opts = new faceapi.TinyFaceDetectorOptions({ inputSize: 224, scoreThreshold: 0.45 });
		return faceapi.detectSingleFace(canvas, opts)
			.withFaceLandmarks()
			.withFaceDescriptor()
			.then(function (res) {
				if (!res || !res.descriptor) { return null; }
				var out = [];
				for (var i = 0; i < res.descriptor.length; i++) {
					out.push(Number(res.descriptor[i]));
				}
				return { embedding: out, score: (res.detection && res.detection.score) || 0 };
			});
	}

	function faceDetect() {
		var faceapi = null;
		return faceLoad().then(function (api) {
			faceapi = api;
			if (visionState.active) { return faceEngineCanvas(); }
			return faceOpenCamera().then(function (video) {
				if (!video || !video.videoWidth) { return null; }
				var canvas = document.createElement('canvas');
				canvas.width = video.videoWidth || 320;
				canvas.height = video.videoHeight || 240;
				canvas.getContext('2d').drawImage(video, 0, 0, canvas.width, canvas.height);
				return canvas;
			});
		}).then(function (canvas) {
			if (!canvas) { return null; }
			return faceDescriptorFromCanvas(faceapi, canvas);
		});
	}

	function faceVerifyOnce(force) {
		if (!faceState.wantVerify && !force) { return Promise.resolve(faceState.gate); }
		if (faceState.verifying) { return Promise.resolve(faceState.gate); }
		faceState.verifying = true;
		if (faceState.gate.state !== 'verified' && faceState.gate.state !== 'checking') {
			faceGateSet('checking', faceT('Checking for your face…'));
		}
		return faceDetect().then(function (found) {
			if (!found) {
				faceGateSet('none', faceT('No face is in front of the camera.'));
				return null;
			}
			return facePost({ op: 'verify', embedding: JSON.stringify(found.embedding) }).then(function (r) {
				if (!r || !r.ok) {
					faceGateSet('error', (r && r.error) || faceT('The face could not be checked.'));
					return r;
				}
				if (r.verified && r.unlock === 0) {
					faceGateSet('error', faceT('The face check could not unlock the pointer.'), r.distance, r.percent);
				} else if (r.verified) {
					faceGateSet('verified', '', r.distance, r.percent);
				} else {
					faceGateSet('mismatch', faceT('That face does not match your profile.'), r.distance, r.percent);
				}
				return r;
			});
		}).catch(function (err) {
			faceGateSet('error', (err && err.message) ? err.message : faceT('The face check is unavailable.'));
			return null;
		}).then(function (r) {
			faceState.verifying = false;
			return r;
		});
	}

	// Bounded camera duty cycle. There is no default always-on path any more:
	// a session opens the ONE shared stream for at most SESSION_MAX_MS, runs one
	// face verify at its start when the gate is wanted (Facial recognition on),
	// and closes the stream when the last session ends and nothing else (an
	// enrol, a calibration hold, another session) still needs it. A session
	// works with Facial recognition off too (the feedback agent opens one with
	// its own toggle); then the verify is skipped and the stream simply opens.
	var SESSION_MIN_MS = 500;
	var SESSION_MAX_MS = 30000;
	var SESSION_DEFAULT_MS = 12000;
	// While eye tracking holds the camera, re-check the owner face inside the
	// server's short unlock lease so the pointer stays unlocked between checks.
	var FACE_VERIFY_EVERY_MS = 4500;
	// Calibration (gaze_tracking.js) holds the stream outside the gate's own
	// accounting; it releases the hold before ending its session so the close
	// decision sees an idle calibration.
	function faceCalibrationHold() {
		var cal = window.jawnosGazeCalibration;
		return !!(cal && typeof cal.state === 'function' && (cal.state() || {}).calibrating);
	}
	function faceSessionEndTimer() {
		if (faceState.sessionTimer) { clearTimeout(faceState.sessionTimer); faceState.sessionTimer = null; }
	}
	function faceHoldActive() {
		for (var name in faceState.holds) {
			if (Object.prototype.hasOwnProperty.call(faceState.holds, name) && faceState.holds[name]) { return true; }
		}
		return false;
	}
	function faceHoldCount() {
		var n = 0;
		for (var name in faceState.holds) {
			if (Object.prototype.hasOwnProperty.call(faceState.holds, name) && faceState.holds[name]) { n++; }
		}
		return n;
	}
	function faceNeedCamera() {
		return !!(faceState.enrolling || faceState.sessions > 0 || faceCalibrationHold() || faceHoldCount() > 0);
	}
	function faceCloseIfIdle() {
		if (!faceNeedCamera()) {
			faceCloseCamera();
			visionStop();
		}
	}
	function faceArmSessionTimer() {
		faceSessionEndTimer();
		if (faceState.sessions <= 0) { return; }
		var wait = faceState.sessionUntil - Date.now();
		if (wait < 0) { wait = 0; }
		faceState.sessionTimer = setTimeout(function () {
			faceState.sessionTimer = null;
			faceState.sessions = 0;
			faceState.sessionUntil = 0;
			faceCloseIfIdle();
			if (typeof window.jawnosGazeSync === 'function') { try { window.jawnosGazeSync(); } catch (e) {} }
		}, wait);
	}
	function faceVerifyStopTimer() {
		if (faceState.verifyTimer) { clearTimeout(faceState.verifyTimer); faceState.verifyTimer = null; }
	}
	function faceVerifyArm() {
		if (faceState.verifyTimer) { return; }
		if (!faceCameraAllowed() || !faceState.wantVerify || !faceNeedCamera()) { return; }
		faceState.verifyTimer = setTimeout(function () {
			faceState.verifyTimer = null;
			if (!faceCameraAllowed() || !faceState.wantVerify || !faceNeedCamera()) { return; }
			if (faceState.verifying) { faceVerifyArm(); return; }
			faceVerifyOnce(false).then(function () { faceVerifyArm(); }, function () { faceVerifyArm(); });
		}, FACE_VERIFY_EVERY_MS);
	}
	function faceOpenForSessions(video) {
		if (faceState.sessions > 0) { faceArmSessionTimer(); }
		faceVerifyArm();
		if (typeof window.jawnosGazeSync === 'function') { try { window.jawnosGazeSync(); } catch (e) {} }
		return video;
	}
	function faceSession(ms) {
		if (faceShutterOn()) { return Promise.reject(new Error(faceT('The privacy shutter is closed.'))); }
		var n = Number(ms);
		if (!isFinite(n) || n <= 0) { n = SESSION_DEFAULT_MS; }
		n = Math.max(SESSION_MIN_MS, Math.min(SESSION_MAX_MS, Math.round(n)));
		// Upstream rule: a hidden page never opens the camera; an open stream is
		// left to the session timer.
		if (!faceCameraAllowed() && !faceState.stream) {
			return Promise.reject(new Error(faceT('The page is hidden.')));
		}
		faceState.sessions++;
		var until = Date.now() + n;
		faceState.sessionUntil = (until > faceState.sessionUntil) ? until : faceState.sessionUntil;
		faceArmSessionTimer();
		// The gate wants a face for this session: verify once at its start when
		// Facial recognition is on, and reuse a fresh check across the steps of one
		// turn. With it off this is just a camera session and the face nets are
		// not loaded at all.
		var want = !!window.jawnos_face_tracking;
		var fresh = faceState.gate.state === 'verified' && faceState.gate.at
			&& (Date.now() - faceState.gate.at) <= 8000;
		if (want && !fresh && faceState.gate.state !== 'checking') {
			faceGateSet('checking', faceT('Checking for your face…'));
		}
		var opened = (faceState.stream && faceState.video)
			? faceOpenCamera()
			: faceEnsureEngine().then(function (engine) {
				if (engine) {
					if (!want) { return faceEngineVideo(); }
					return faceLoad().then(function () { return faceEngineVideo(); });
				}
				return want
					? faceLoad().then(function () { return faceOpenCamera(); })
					: faceOpenCamera();
			});
		return opened.then(function (video) {
			if (!want || fresh) { return faceOpenForSessions(video); }
			var p = faceVerifyOnce(true).then(function () { return video; });
			// Never keep the caller waiting on the network for the video element.
			return Promise.race([p, new Promise(function (res) { setTimeout(function () { res(video); }, 4000); })])
				.then(function (v) { return faceOpenForSessions(v); });
		}, function (err) {
			faceState.sessions = Math.max(0, faceState.sessions - 1);
			if (faceState.sessions <= 0) { faceState.sessionUntil = 0; }
			faceArmSessionTimer();
			faceCloseIfIdle();
			throw (err instanceof Error) ? err : new Error((err && err.message) ? err.message : faceT('This window cannot reach a camera.'));
		});
	}
	function faceSessionEnd() {
		if (faceState.sessions > 0) { faceState.sessions--; }
		if (faceState.sessions <= 0) {
			faceState.sessions = 0;
			faceState.sessionUntil = 0;
			faceSessionEndTimer();
			faceCloseIfIdle();
		} else {
			faceArmSessionTimer();
		}
		if (typeof window.jawnosGazeSync === 'function') { try { window.jawnosGazeSync(); } catch (e) {} }
	}
	function faceSessionActive() {
		if (faceShutterOn()) { return false; }
		if (faceHoldActive()) { return true; }
		if (faceState.sessions > 0 && faceState.sessionUntil > Date.now()) { return true; }
		if (faceState.sessions > 0) {
			faceState.sessions = 0;
			faceState.sessionUntil = 0;
			faceSessionEndTimer();
			faceCloseIfIdle();
		}
		return false;
	}
	// A hold is a named claim on the shared camera that does not expire with a
	// session: the gaze owns one while Eye tracking and Facial recognition are
	// on, so gesture windows and Guide turns open and close their own sessions
	// over it without ever closing the stream or stopping the gaze loop.
	function faceHoldStart(name) {
		name = name || 'gaze';
		if (faceShutterOn()) { return Promise.reject(new Error(faceT('The privacy shutter is closed.'))); }
		if (faceState.holds[name]) { faceVerifyArm(); return Promise.resolve(faceState.video); }
		faceState.holds[name] = true;
		return faceEnsureCamera().then(function (video) {
			if (!faceState.holds[name]) { faceCloseIfIdle(); return video; }
			faceVerifyArm();
			if (typeof window.jawnosGazeSync === 'function') { try { window.jawnosGazeSync(); } catch (e) {} }
			return video;
		}, function (err) {
			delete faceState.holds[name];
			faceCloseIfIdle();
			if (typeof window.jawnosGazeSync === 'function') { try { window.jawnosGazeSync(); } catch (e) {} }
			throw err;
		});
	}
	function faceHoldStop(name) {
		name = name || 'gaze';
		if (!faceState.holds[name]) { return; }
		delete faceState.holds[name];
		if (!faceNeedCamera()) { faceVerifyStopTimer(); }
		faceCloseIfIdle();
		if (typeof window.jawnosGazeSync === 'function') { try { window.jawnosGazeSync(); } catch (e) {} }
	}

	// Compatibility shim only: ticking Facial recognition (or Eye tracking) on
	// marks the gate as wanted but never opens the camera and never schedules a
	// permanent verify interval. Camera time comes from session(ms).
	function faceStartVerify() {
		if (!faceCameraAllowed()) { return; }
		faceState.wantVerify = true;
		faceVerifyArm();
	}

	function faceStopVerify() {
		faceState.wantVerify = false;
		faceVerifyStopTimer();
		faceGateSet('idle', '');
		faceCloseIfIdle();
	}

	// The software privacy shutter: close the camera and stop the engine at
	// once, then let the eye-tracking and gesture scripts re-apply themselves
	// (pausing while closed, resuming their holds when it opens).
	function faceShutterApply() {
		if (faceShutterOn()) {
			faceSessionEndTimer();
			faceVerifyStopTimer();
			faceState.sessions = 0;
			faceState.sessionUntil = 0;
			faceCloseCamera();
			visionStop();
		}
		if (typeof window.jawnosEyeTrackingApply === 'function') {
			try { window.jawnosEyeTrackingApply(); } catch (e) {}
		}
		if (typeof window.jawnosGestureWatchSync === 'function') {
			try { window.jawnosGestureWatchSync(); } catch (e) {}
		}
		if (typeof window.jawnosGazeSync === 'function') {
			try { window.jawnosGazeSync(); } catch (e) {}
		}
	}
	window.jawnosCameraShutterSet = function (value) {
		var on = (value === true || value === 1 || value === '1' || value === 'on');
		window.jawnos_camera_shutter = on ? 1 : 0;
		if (typeof document !== 'undefined' && document && document.querySelectorAll) {
			var boxes = document.querySelectorAll('.camera_shutter_toggle');
			for (var i = 0; i < boxes.length; i++) { boxes[i].checked = on; }
		}
		faceShutterApply();
	};

	function faceEnrollFinish(message) {
		faceState.enrolling = false;
		if (faceState.enrollTimer) { clearTimeout(faceState.enrollTimer); faceState.enrollTimer = null; }
		var stop = document.getElementById('health_face_stop');
		var go = document.getElementById('health_face_enroll');
		if (stop) { stop.setAttribute('hidden', 'hidden'); }
		if (go) { go.removeAttribute('hidden'); }
		if (message) { faceNote(message); }
		faceCloseIfIdle();
	}

	function faceEnrollAttempt() {
		if (!faceState.enrolling) { return; }
		faceDetect().then(function (found) {
			if (!faceState.enrolling) { return; }
			if (!found) {
				faceState.enrollTries++;
				if (faceState.enrollTries >= 40) {
					faceEnrollFinish(faceT('No face was found. Try again in good light.'));
					return;
				}
				faceState.enrollTimer = setTimeout(faceEnrollAttempt, 400);
				return;
			}
			faceNote(faceT('Saving your face profile…'));
			facePost({ op: 'enroll', embedding: JSON.stringify(found.embedding) }).then(function (r) {
				if (!r || !r.ok) {
					faceEnrollFinish((r && r.error) || faceT('The face could not be enrolled.'));
					return;
				}
				faceProfilesRender(r.profiles || []);
				faceEnrollFinish(faceT('Enrolled') + ': ' + (r.name || faceT('the owner')) + '.');
				if (faceState.wantVerify) { faceVerifyOnce(false); }
			}).catch(function () {
				faceEnrollFinish(faceT('The face could not be enrolled.'));
			});
		}).catch(function (err) {
			faceEnrollFinish((err && err.message) ? err.message : faceT('The face check is unavailable.'));
		});
	}

	function faceEnroll() {
		if (faceState.enrolling) { return; }
		faceState.enrolling = true;
		faceState.enrollTries = 0;
		var stop = document.getElementById('health_face_stop');
		var go = document.getElementById('health_face_enroll');
		if (go) { go.setAttribute('hidden', 'hidden'); }
		if (stop) { stop.removeAttribute('hidden'); }
		faceNote(faceT('Looking for your face…'));
		faceEnsureCamera().then(function () {
			faceEnrollAttempt();
		}).catch(function (err) {
			faceEnrollFinish((err && err.message) ? err.message : faceT('This window cannot reach a camera.'));
		});
	}

	function faceEnrollStop() {
		if (!faceState.enrolling) { return; }
		faceEnrollFinish(faceT('Stopped.'));
	}

	// One call for a turn path: open (or extend) a bounded camera session so the
	// gaze samples and the pointer exist for the length of the exchange. Silent
	// when this window has no face gate at all.
	function faceTurnSession(ms) {
		try {
			if (!window.jawnosFaceGate || typeof window.jawnosFaceGate.session !== 'function') { return null; }
			var p = window.jawnosFaceGate.session(ms);
			if (p && typeof p.catch === 'function') { p.catch(function () {}); }
			return p;
		} catch (e) { return null; }
	}
	window.jawnosFaceTurnSession = faceTurnSession;

	window.jawnosFaceGate = {
		load: faceLoad,
		ensureCamera: faceEnsureCamera,
		video: function () { return faceState.video; },
		start: faceStartVerify,
		stop: faceStopVerify,
		verifyNow: faceVerifyOnce,
		enroll: faceEnroll,
		stopEnroll: faceEnrollStop,
		session: faceSession,
		sessionEnd: faceSessionEnd,
		sessionActive: faceSessionActive,
		holdStart: faceHoldStart,
		holdStop: faceHoldStop,
		holdActive: faceHoldActive,
		camera: faceCameraReading,
		cameraText: faceCameraText,
		engineActive: function () { return visionState.active; },
		engineInfo: function () { return visionState.info; },
		engineStatus: visionStatus,
		engineStart: visionStart,
		engineStop: visionStop,
		engineHold: visionHold,
		state: function () { return faceState.gate; },
		profilesRender: faceProfilesRender
	};

	if (typeof $ === 'function') {
		$(document).on('change', '.camera_shutter_toggle', function () {
			var box = this;
			var value = $(box).is(':checked') ? 'on' : 'off';
			window.jawnosCameraShutterSet(value);
			$.post('/manager/intelligence/guide', { op: 'camera_shutter', value: value }, function (r) {
				var on = !!(r && r.ok && (r.value === 'on' || r.value === 1 || r.value === true));
				window.jawnosCameraShutterSet(on ? 'on' : 'off');
			}, 'json').fail(function () {
				window.jawnosCameraShutterSet(value === 'on' ? 'off' : 'on');
			});
		});
		$(document).on('click', '#health_face_enroll', function () { faceEnroll(); });
		$(document).on('click', '#health_face_stop', function () { faceEnrollStop(); });
		$(document).on('click', '.health_face_forget', function () {
			var uuid = $(this).attr('data-uuid') || '';
			if (!uuid) { return; }
			var name = $(this).attr('data-name') || '';
			var forget = function () {
				facePost({ op: 'forget', uuid: uuid }).then(function (r) {
					if (!r || !r.ok) {
						faceNote((r && r.error) || faceT('The profile could not be forgotten.'));
						return;
					}
					faceNote(faceT('Forgotten.'));
					faceProfilesRender(r.profiles || []);
				}).catch(function () {
					faceNote(faceT('The profile could not be forgotten.'));
				});
			};
			var ask = faceT('Forget this face profile') + (name ? (' - ' + name) : '') + '?';
			if (typeof jawnosConfirm === 'function') { jawnosConfirm(ask, forget); }
			else { forget(); }
		});
	}
})();

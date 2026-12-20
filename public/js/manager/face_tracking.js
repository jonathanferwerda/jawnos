/* The Guide pill's face profile and the eye-tracking gate.

   face-api.js and its three small nets are vendored under
   /js/vendor/face-api and fetched only when a face is needed: an enrol, or the
   periodic gate check while Facial recognition is on. Only the 128-number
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
		verifyTimer: null,
		wantVerify: false,
		enrolling: false,
		enrollTimer: null,
		enrollTries: 0,
		gate: { state: 'idle', at: 0, distance: null, percent: null, message: '' }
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
		if (faceState.stream && faceState.video) { return Promise.resolve(faceState.video); }
		if (faceState.opening) { return faceState.opening; }
		if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
			return Promise.reject(new Error(faceT('This window cannot reach a camera.')));
		}
		faceState.opening = navigator.mediaDevices.getUserMedia({
			audio: false,
			video: { facingMode: 'user', width: { ideal: 320 }, height: { ideal: 240 } }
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
		return faceLoad().then(function () { return faceOpenCamera(); });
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

	function faceDetect() {
		var faceapi = null;
		return faceLoad().then(function (api) {
			faceapi = api;
			return faceOpenCamera();
		}).then(function (video) {
			if (!video || !video.videoWidth) { return null; }
			var canvas = document.createElement('canvas');
			canvas.width = video.videoWidth || 320;
			canvas.height = video.videoHeight || 240;
			canvas.getContext('2d').drawImage(video, 0, 0, canvas.width, canvas.height);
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

	function faceSchedule() {
		if (faceState.verifyTimer) { return; }
		faceState.verifyTimer = setInterval(function () { faceVerifyOnce(false); }, 3000);
	}

	function faceStartVerify() {
		faceState.wantVerify = true;
		if (faceState.starting) { return; }
		if (document.hidden) { return; }
		if (faceState.verifyTimer && faceState.stream) { return; }
		faceState.starting = true;
		faceLoad().then(function () { return faceOpenCamera(); }).then(function () {
			faceState.starting = false;
			if (!faceState.wantVerify) {
				if (!faceState.enrolling) { faceCloseCamera(); }
				return;
			}
			faceSchedule();
			faceVerifyOnce(false);
		}).catch(function (err) {
			faceState.starting = false;
			faceState.wantVerify = true;
			faceGateSet('error', (err && err.message) ? err.message : faceT('The face check is unavailable.'));
		});
	}

	function faceStopVerify() {
		faceState.wantVerify = false;
		if (faceState.verifyTimer) { clearInterval(faceState.verifyTimer); faceState.verifyTimer = null; }
		faceGateSet('idle', '');
		if (!faceState.enrolling) { faceCloseCamera(); }
	}

	function faceEnrollFinish(message) {
		faceState.enrolling = false;
		if (faceState.enrollTimer) { clearTimeout(faceState.enrollTimer); faceState.enrollTimer = null; }
		var stop = document.getElementById('health_face_stop');
		var go = document.getElementById('health_face_enroll');
		if (stop) { stop.setAttribute('hidden', 'hidden'); }
		if (go) { go.removeAttribute('hidden'); }
		if (message) { faceNote(message); }
		if (!faceState.wantVerify) { faceCloseCamera(); }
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
		faceLoad().then(function () { return faceOpenCamera(); }).then(function () {
			faceEnrollAttempt();
		}).catch(function (err) {
			faceEnrollFinish((err && err.message) ? err.message : faceT('This window cannot reach a camera.'));
		});
	}

	function faceEnrollStop() {
		if (!faceState.enrolling) { return; }
		faceEnrollFinish(faceT('Stopped.'));
	}

	window.jawnosFaceGate = {
		load: faceLoad,
		ensureCamera: faceEnsureCamera,
		video: function () { return faceState.video; },
		start: faceStartVerify,
		stop: faceStopVerify,
		verifyNow: faceVerifyOnce,
		enroll: faceEnroll,
		stopEnroll: faceEnrollStop,
		state: function () { return faceState.gate; },
		profilesRender: faceProfilesRender
	};

	if (typeof $ === 'function') {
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

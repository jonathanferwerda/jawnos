// The Camera app. In the app it drives window.JawnCamera (the OS camera and its
// video recorder); in the desktop's embedded view - and any browser - it falls
// back to the machine's own webcam through getUserMedia. Either way the capture
// is posted to the ordinary upload route under the 'camera' app.
var jawnCameraApp = { stream: null, rec: null, chunks: [], source: 'auto', devices: [] };

// One Camera window, one view slot: the unclaimed media it has ticked and the
// appointment it is filing them onto. The stream, the recorder, the source
// picker and the orientation reading are shared - there is one camera and one
// sensor on this machine, and a capture belongs to the machine, not the window.
var cameraWindows = {};
var cameraWindowCurrent = '';

function cameraNewState() {
	return { selected: {}, target: null, status: '', timer: null, scroll: 0 };
}

// Resolve the `.wind` a node lives in, or the window an id / timestamp names.
function cameraWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' || typeof el === 'number') {
		var key = String(el);
		node = document.getElementById(key) || document.getElementById('window_' + key);
	}
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	var script = document.currentScript;
	if (script && script.closest) {
		var own = script.closest('.wind');
		if (own) { return $(own); }
	}
	return $();
}

// The Camera window in front, for an entry point handed no element.
function cameraFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="camera"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="camera"]').last();
}

function cameraWindowNow() {
	if (cameraWindowCurrent) {
		var current = document.getElementById(cameraWindowCurrent);
		if (current) { return $(current); }
	}
	var front = cameraFrontWindow();
	if (front.length) { cameraWindowCurrent = String(front.attr('id') || ''); }
	return front;
}

function cameraWindowResolve(el) {
	var w = cameraWind(el);
	if (w.length) { return w; }
	return cameraWindowNow();
}

// Every entry point (a press, an AJAX success, a native capture) binds the
// window it answers for; the `.wind` id is what keeps two windows apart.
function cameraWindowBind(el) {
	var w = cameraWindowResolve(el);
	cameraWindowCurrent = w.length ? String(w.attr('id') || '') : '';
	return w;
}

// The slot for one window. View state only; the capture itself stays shared.
function cameraState(el) {
	var w = cameraWind(el);
	if (!w.length) { w = cameraWindowNow(); }
	var id = w.length ? String(w.attr('id') || '') : '';
	if (!id) { return null; }
	if (!Object.prototype.hasOwnProperty.call(cameraWindows, id)) { cameraWindows[id] = cameraNewState(); }
	return cameraWindows[id];
}

// A selector inside one window. A leading `#` uses the window element's own
// query, because two windows repeat the inner ids on purpose.
function cameraSelect(el, selector) {
	var w = cameraWind(el);
	if (!w.length) { w = cameraWindowResolve(el); }
	if (!w.length) { return $(); }
	if (selector.charAt(0) === '#') { return $(w[0].querySelectorAll(selector)); }
	return w.find(selector);
}

function cameraEachWindow(fn) {
	$('.wind[app="camera"]').each(function() { fn($(this)); });
}

function cameraWindowIdFromHtml(html) {
	var match = /id=["'](window_\d+)["']/.exec(String(html || ''));
	return match ? match[1] : '';
}

function jawnCameraAppSourceLoad() {
	var saved = '';
	try { saved = localStorage.getItem('jawnos:camera_source') || ''; } catch (e) {}
	if (saved) { jawnCameraApp.source = saved; }
}
function jawnCameraAppSourceSave(value) {
	jawnCameraApp.source = value || 'auto';
	try { localStorage.setItem('jawnos:camera_source', jawnCameraApp.source); } catch (e) {}
	cameraEachWindow(function(w) { renderCameraSource(w); });
}
// Front/back names are all a browser gives us before permission; the label and
// facingMode are best-effort hints, and every real device is listed by id too.
function cameraSourceLabel(device, i) {
	var label = (device.label || '').replace(/\s+/g, ' ').trim();
	if (!label) { label = 'Camera ' + (i + 1); }
	return label;
}
function renderCameraSource(win) {
	var row = cameraSelect(win, '#camera_app .camera_app_source_row');
	if (!row.length) { return; }
	var sel = row.find('.camera_app_source');
	var chosen = jawnCameraApp.source || 'auto';
	var opts = [];
	$.each([['auto', 'camera_auto'], ['front', 'camera_front'], ['back', 'camera_back']], function (i, pair) {
		opts.push($('<option>').val(pair[0]).text(cameraT(pair[1])).prop('outerHTML'));
	});
	$.each(jawnCameraApp.devices, function (i, d) {
		opts.push($('<option>').val(d.deviceId).text(cameraSourceLabel(d, i)).prop('outerHTML'));
	});
	sel.html(opts.join(''));
	sel.val(chosen);
	if ((sel.val() || '') !== chosen) { sel.val('auto'); jawnCameraApp.source = 'auto'; }
}
function jawnCameraAppRefreshSources() {
	if (!navigator.mediaDevices || !navigator.mediaDevices.enumerateDevices) { return Promise.resolve(); }
	return navigator.mediaDevices.enumerateDevices().then(function (list) {
		jawnCameraApp.devices = $.grep(list || [], function (d) { return d.kind == 'videoinput'; });
		// The device list is the machine's, so every open picker shows it.
		cameraEachWindow(function(w) { renderCameraSource(w); });
	});
}
function jawnCameraAppConstraints() {
	var source = jawnCameraApp.source || 'auto';
	if (source == 'front') { return { video: { facingMode: 'user' }, audio: true }; }
	if (source == 'back') { return { video: { facingMode: { ideal: 'environment' } }, audio: true }; }
	if (source && source != 'auto') { return { video: { deviceId: { exact: source } }, audio: true }; }
	return { video: true, audio: true };
}
function jawnCameraAppStreamStop() {
	if (jawnCameraApp.stream) {
		jawnCameraApp.stream.getTracks().forEach(function (t) { try { t.stop(); } catch (e) {} });
		jawnCameraApp.stream = null;
	}
	// One camera, one stream: every window showing it drops the same feed.
	$('.wind[app="camera"] .camera_app_preview').each(function() {
		try { this.srcObject = null; } catch (e) {}
		this.style.display = 'none';
	});
}

function jawnCameraAppNative() {
	return !!(window.JawnCamera && window.JawnCamera.available && window.JawnCamera.available() === 'yes');
}
function jawnCameraAppWebcam() {
	return !!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia);
}
function jawnCameraAppStatus(text, win) {
	var w = cameraWindowResolve(win);
	var st = cameraState(w);
	if (st) { st.status = text || ''; }
	cameraSelect(w, '#camera_app .camera_app_status').text(text);
}
function cameraT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

// --- orientation ----------------------------------------------------------
// A picture remembers which way the phone was facing. The browser reports the
// device's attitude as deviceorientation events; iOS gates that sensor behind an
// explicit grant, which may only be asked for from a press. The latest reading
// rides on the upload and is filed on the picture's own record.
var jawnCameraAppOrientation = { reading: null, listening: false, absolute_at: 0, observer: null };

// The heading rule, mirrored from subs::camera_heading (Domain/Travel.pm): a
// webkitCompassHeading is true north and wins; otherwise alpha runs
// counter-clockwise, so the clockwise heading is 360 - alpha. Rounded to a
// tenth of a degree, the precision the record keeps.
function jawnCameraHeading(alpha, compass, absolute) {
	var heading = null;
	var source = null;
	if (typeof compass == 'number' && isFinite(compass)) {
		heading = compass;
		source = 'absolute';
	}
	else if (typeof alpha == 'number' && isFinite(alpha)) {
		heading = 360 - alpha;
		source = absolute ? 'absolute' : 'relative';
	}
	if (heading === null) { return { heading: null, source: null }; }
	heading = heading % 360;
	if (heading < 0) { heading += 360; }
	return { heading: Math.round(heading * 10) / 10, source: source };
}

function jawnCameraAppOrientationNote(e) {
	if (!e) { return; }
	var absolute_event = (e.type === 'deviceorientationabsolute') || (e.absolute === true);
	var compass = (typeof e.webkitCompassHeading == 'number') ? e.webkitCompassHeading : null;
	var rule = jawnCameraHeading(e.alpha, compass, absolute_event);
	if (rule.heading === null) { return; }
	var now = Date.now();
	// An absolute reading is the one that knows true north. Chrome fires both
	// events on a phone, so a plain relative event that follows must not
	// overwrite the provenance a moment later.
	if (rule.source !== 'absolute' && jawnCameraAppOrientation.reading
		&& jawnCameraAppOrientation.reading.heading_source === 'absolute'
		&& now - jawnCameraAppOrientation.absolute_at < 3000) { return; }
	var reading = { heading: rule.heading, heading_source: rule.source, at: now };
	// The server keeps pitch level-to-up/down and roll a half turn either way;
	// a value outside that is the device lying about its own attitude, so it is
	// left off rather than sent to be dropped on the other side.
	if (typeof e.beta == 'number' && isFinite(e.beta) && e.beta >= -90 && e.beta <= 90) {
		reading.pitch = Math.round(e.beta * 10) / 10;
	}
	if (typeof e.gamma == 'number' && isFinite(e.gamma) && e.gamma >= -180 && e.gamma <= 180) {
		reading.roll = Math.round(e.gamma * 10) / 10;
	}
	jawnCameraAppOrientation.reading = reading;
	if (rule.source === 'absolute') { jawnCameraAppOrientation.absolute_at = now; }
}

function jawnCameraAppOrientationStart() {
	if (jawnCameraAppOrientation.listening || !window.DeviceOrientationEvent) { return; }
	jawnCameraAppOrientation.listening = true;
	// Both are attached where the browser offers them: an absolute event names
	// true north, a plain one is the device's own frame. The note keeps the
	// stronger reading rather than letting a trailing relative event replace it.
	window.addEventListener('deviceorientationabsolute', jawnCameraAppOrientationNote, true);
	window.addEventListener('deviceorientation', jawnCameraAppOrientationNote, true);
}

function jawnCameraAppOrientationStop() {
	window.removeEventListener('deviceorientationabsolute', jawnCameraAppOrientationNote, true);
	window.removeEventListener('deviceorientation', jawnCameraAppOrientationNote, true);
	jawnCameraAppOrientation.listening = false;
	jawnCameraAppOrientation.reading = null;
	jawnCameraAppOrientation.absolute_at = 0;
	if (jawnCameraAppOrientation.observer) {
		jawnCameraAppOrientation.observer.disconnect();
		jawnCameraAppOrientation.observer = null;
	}
}

// The camera window is a direct child of #browser, so watching only its direct
// children keeps this off every keystroke elsewhere on the desk. The panel goes
// with the window, and the sensor listeners go with the panel.
function jawnCameraAppOrientationWatch() {
	if (jawnCameraAppOrientation.observer || typeof MutationObserver !== 'function') { return; }
	var browser = document.getElementById('browser');
	if (!browser) { return; }
	jawnCameraAppOrientation.observer = new MutationObserver(function () {
		if (!$('.wind[app="camera"] [id="camera_app"]').length) { jawnCameraAppOrientationStop(); }
	});
	jawnCameraAppOrientation.observer.observe(browser, { childList: true });
}

// Called from the photo press, never from page load: iOS refuses a sensor grant
// that does not come from a press. On every other browser this just starts the
// listeners.
function jawnCameraAppOrientationEnable() {
	if (!window.DeviceOrientationEvent) { return; }
	jawnCameraAppOrientationStart();
	jawnCameraAppOrientationWatch();
	if (typeof DeviceOrientationEvent.requestPermission != 'function') { return; }
	try {
		DeviceOrientationEvent.requestPermission().then(function (state) {
			if (state !== 'granted') { jawnCameraAppOrientationStop(); }
		}).catch(function () {});
	} catch (e) {}
}

function jawnCameraAppOrientationReading() {
	return jawnCameraAppOrientation.reading || null;
}

// The fields the upload and the native capture both send. An unknown part is
// omitted rather than sent as null, so a browser with only a heading still
// records the heading.
function jawnCameraAppOrientationFields(reading) {
	var fields = {};
	if (!reading) { return fields; }
	$.each(['heading', 'pitch', 'roll'], function (i, key) {
		if (typeof reading[key] == 'number' && isFinite(reading[key])) { fields[key] = reading[key]; }
	});
	if (reading.heading_source && typeof reading.heading == 'number') {
		fields.heading_source = reading.heading_source;
	}
	return fields;
}

$(document).ready(function () {
	jawnCameraAppSourceLoad();
	// the panel's buttons render for whichever camera this machine has
	if (jawnCameraAppNative()) { document.documentElement.classList.add('camera-native'); }
	else if (jawnCameraAppWebcam()) { document.documentElement.classList.add('camera-webcam'); }
	// a restored Camera window is already open, so its sensor listener should be
	// running before the first press
	if ($('.wind[app="camera"] [id="camera_app"]').length) {
		jawnCameraAppOrientationStart();
		jawnCameraAppOrientationWatch();
	}
	if (jawnCameraAppWebcam()) {
		jawnCameraAppRefreshSources();
		// a phone only learns its front/back at first permission, so ask once and
		// then fill the picker with the real names
		if (typeof navigator.mediaDevices.addEventListener == 'function') {
			navigator.mediaDevices.addEventListener('devicechange', function () { jawnCameraAppRefreshSources(); });
		}
	}
});

$(document).on('click', '#camera_toggle', function () {
	jawnCameraAppOpener();
});

function jawnCameraAppOpener(timestamp) {
	timestamp = timestamp || Date.now();
	$.ajax({
		url: '/manager/camera',
		type: 'GET',
		data: { timestamp: timestamp, window_maker: 'yes' },
		success: function (response) {
			var id = cameraWindowIdFromHtml(response);
			windowMaker(response);
			var win = id ? $('#' + id) : $('.wind[app="camera"]').last();
			var st = cameraState(win);
			if (st) { st.selected = {}; st.target = null; st.status = ''; }
			cameraWindowBind(win);
			jawnCameraAppPool(win);
			jawnCameraAppRefreshSources(win);
			jawnCameraAppOrientationStart();
			jawnCameraAppOrientationWatch();
		}
	});
}

function jawnCameraAppStreamStart() {
	if (jawnCameraApp.stream) { return Promise.resolve(jawnCameraApp.stream); }
	var show = function (stream) {
		jawnCameraApp.stream = stream;
		$('.wind[app="camera"] .camera_app_preview').each(function () {
			this.srcObject = stream;
			this.style.display = 'inline-block';
			if (this.play) { this.play(); }
		});
		// permission just revealed the real device names
		jawnCameraAppRefreshSources();
		return stream;
	};
	return navigator.mediaDevices.getUserMedia(jawnCameraAppConstraints()).then(show).catch(function (err) {
		// a remembered device that is gone must not lock the Camera app out
		if (jawnCameraApp.source && jawnCameraApp.source != 'auto' && jawnCameraApp.source != 'front' && jawnCameraApp.source != 'back') {
			jawnCameraAppSourceSave('auto');
			return navigator.mediaDevices.getUserMedia(jawnCameraAppConstraints()).then(show);
		}
		throw err;
	});
}

$(document).on('change', '#camera_app .camera_app_source', function () {
	var win = cameraWindowBind(this);
	jawnCameraAppSourceSave($(this).val());
	if (jawnCameraApp.stream) {
		jawnCameraAppStreamStop();
		jawnCameraAppStatus(cameraT('Switching camera...'), win);
		jawnCameraAppStreamStart().then(function () { jawnCameraAppStatus('', win); })
			.catch(function () { jawnCameraAppStatus(cameraT('Could not reach that camera.'), win); });
	}
});

function jawnCameraAppUpload(blob, name, kind, win) {
	var w = cameraWindowBind(win);
	var formData = new FormData();
	formData.append('app', 'camera');
	formData.append('timestamp', Date.now());
	formData.append('type', kind);
	formData.append('blob', blob, name);
	// Only a picture carries the reading: a video's heading would be the one it
	// started at, which is not the direction the whole clip faced.
	if (kind == 'image') {
		$.each(jawnCameraAppOrientationFields(jawnCameraAppOrientationReading()), function (key, value) {
			formData.append(key, value);
		});
	}
	// The webcam frame is already drawn in the page, so the person keeps seeing
	// it while the upload resizes and seals the file. A native capture opens the
	// OS camera's own view and has no blob here to preview.
	var preview = (kind == 'image' && typeof jawnUploadPreviewAdd === 'function')
		? jawnUploadPreviewAdd([ blob ]) : [];
	$.ajax({
		url: '/manager/upload_file',
		type: 'POST',
		data: formData,
		success: function (response) {
			if (typeof jawnUploadPreviewClear === 'function') { jawnUploadPreviewClear(preview); }
			jawnCameraAppStatus('Saved.', w);
			continent_record({ uuid: response.uuid, app: response.app, timestamp: response.timestamp });
			jawnCameraAppPool(w);
		},
		error: function () {
			if (typeof jawnUploadPreviewClear === 'function') { jawnUploadPreviewClear(preview); }
			jawnCameraAppStatus('Upload failed.', w);
		},
		cache: false,
		contentType: false,
		processData: false
	});
}

// A camera action asked for over the socket (the Guide's screen or voice path):
// press the same button the person would. The window may still be opening when
// the ask arrives, so wait a few seconds for it instead of dropping the press.
function jawnCameraCommand(what) {
	what = String(what || '');
	if (what !== 'photo' && what !== 'video') { return 0; }
	if (document.hidden) { return 0; }
	var sel = (what === 'photo') ? '#camera_app .camera_app_photo' : '#camera_app .camera_app_video';
	var fire = function () {
		// The Guide is talking to the Camera on screen, not to every copy.
		var win = cameraFrontWindow();
		var el = cameraSelect(win, sel);
		if (!el.length) { return 0; }
		el.trigger('click');
		return 1;
	};
	if (fire()) { return 1; }
	var tries = 0;
	var timer = setInterval(function () {
		if (fire() || ++tries > 20) { clearInterval(timer); }
	}, 150);
	return -1;
}

// Take a photo: the OS camera in the app, a webcam frame on the desktop.
$(document).on('click', '.camera_app_photo', function () {
	var win = cameraWindowBind(this);
	if (jawnCameraAppNative()) {
		// The bridge hands back a path, a kind, a name and a mime - no attitude of
		// its own. The page's own reading, taken while the Camera window was open,
		// rides on the pending capture instead; a WebView with no sensor sends
		// none, and the picture is filed without one.
		jawnCameraAppOrientationEnable();
		var pending = { app: 'camera', status: '#camera_app .camera_app_status' };
		var fields = jawnCameraAppOrientationFields(jawnCameraAppOrientationReading());
		if (!$.isEmptyObject(fields)) { pending.orientation = fields; }
		window.__jawnCameraPending = pending;
		// open the OS camera in image mode; the user picks front/back in its UI
		window.JawnCamera.photo();
		return;
	}
	if (!jawnCameraAppWebcam()) { jawnCameraAppStatus('No camera here.', win); return; }
	// the sensor grant is asked for on this press, before the stream starts
	jawnCameraAppOrientationEnable();
	jawnCameraAppStatus('Starting the webcam...', win);
	jawnCameraAppStreamStart().then(function () {
		var v = cameraSelect(win, '#camera_app .camera_app_preview')[0];
		if (!v) { jawnCameraAppStatus('Could not reach the webcam.', win); return; }
		var canvas = document.createElement('canvas');
		canvas.width = v.videoWidth || 1280;
		canvas.height = v.videoHeight || 720;
		canvas.getContext('2d').drawImage(v, 0, 0, canvas.width, canvas.height);
		canvas.toBlob(function (blob) {
			jawnCameraAppStatus('Saving...', win);
			jawnCameraAppUpload(blob, 'camera_' + Date.now() + '.jpg', 'image', win);
		}, 'image/jpeg', 0.92);
	}).catch(function () { jawnCameraAppStatus('Could not reach the webcam.', win); });
});

// Record a video: the OS recorder in the app, MediaRecorder on the desktop.
$(document).on('click', '.camera_app_video', function () {
	var win = cameraWindowBind(this);
	if (jawnCameraAppNative()) {
		window.__jawnCameraPending = { app: 'camera', status: '#camera_app .camera_app_status' };
		window.JawnCamera.video();
		return;
	}
	if (!jawnCameraAppWebcam()) { jawnCameraAppStatus('No camera here.', win); return; }
	if (jawnCameraApp.rec && jawnCameraApp.rec.state === 'recording') {
		jawnCameraApp.rec.stop();
		jawnCameraAppStatus('Saving the video...', win);
		return;
	}
	jawnCameraAppStreamStart().then(function (stream) {
		jawnCameraApp.chunks = [];
		var mime = (window.MediaRecorder && MediaRecorder.isTypeSupported('video/webm;codecs=vp9,opus'))
			? 'video/webm;codecs=vp9,opus' : 'video/webm';
		try { jawnCameraApp.rec = new MediaRecorder(stream, { mimeType: mime }); }
		catch (e) { jawnCameraAppStatus('Recording is not available here.', win); return; }
		jawnCameraApp.rec.ondataavailable = function (e) { if (e.data && e.data.size) { jawnCameraApp.chunks.push(e.data); } };
		jawnCameraApp.rec.onstop = function () {
			var blob = new Blob(jawnCameraApp.chunks, { type: 'video/webm' });
			jawnCameraAppUpload(blob, 'camera_' + Date.now() + '.webm', 'video', win);
		};
		jawnCameraApp.rec.start();
		jawnCameraAppStatus('Recording... tap Record a video again to stop.', win);
	}).catch(function () { jawnCameraAppStatus('Could not reach the webcam.', win); });
});

// --- Unclaimed media pool -------------------------------------------------
// A capture taken in the Camera app itself, or media an agent generated without
// an appointment, lands here with a week's warranty to be claimed onto an
// appointment. Select items (or select all), then either drop them onto the
// drop zone or type an appointment name and file them.
// The pool itself is the server's list and stays shared; what one window has
// ticked and where it is filing them lives in that window's slot (cameraState).
var jawnCameraUnclaimed = { items: [], previewWin: '' };
// One nonce per page load: a thumb cached as black by an earlier load is not
// reused, while this load's renders still share one cached picture.
var jawnCameraUnclaimedBoot = Date.now();

// Which windows a pool refresh answers: the one named, or every Camera window
// when a native capture arrives without one.
function cameraPoolTargets(win) {
	var one = cameraWind(win);
	if (one.length) { return [one]; }
	var list = [];
	cameraEachWindow(function(w) { list.push(w); });
	return list;
}

function jawnCameraAppPool(win) {
	var targets = cameraPoolTargets(win);
	targets = $.grep(targets, function(w) { return w.parent().length && cameraSelect(w, '#camera_app .camera_unclaimed').length > 0; });
	if (!targets.length) { return; }
	$.ajax({
		url: '/manager/unclaimed',
		type: 'GET',
		data: { timestamp: Date.now() },
		success: function (res) {
			jawnCameraUnclaimed.items = (res && res.items) || [];
			$.each(targets, function (i, w) {
				var st = cameraState(w);
				if (st) { st.selected = {}; st.target = null; }
				jawnCameraUnclaimedRender(w);
			});
		},
		error: function () {
			$.each(targets, function (i, w) {
				cameraSelect(w, '#camera_app .camera_unclaimed_status').text('Could not load unclaimed media.');
			});
		}
	});
}

function jawnCameraUnclaimedRemaining(ms) {
	var left = Number(ms || 0) - Date.now();
	if (left <= 0) { return 'expired'; }
	var m = Math.floor(left / 60000);
	var h = Math.floor(m / 60);
	var d = Math.floor(h / 24);
	if (d > 0) { return d + 'd ' + (h % 24) + 'h left'; }
	if (h > 0) { return h + 'h ' + (m % 60) + 'm left'; }
	return m + 'm left';
}

function jawnCameraUnclaimedSrc(item, thumb) {
	return '/file_open?appt_uuid=' + encodeURIComponent(item.appt_uuid) +
		'&file_uuid=' + encodeURIComponent(item.file_uuid) +
		'&app=camera&timestamp=' + encodeURIComponent(item.server_time || '') +
		(thumb ? '&thumb=ya&v=' + jawnCameraUnclaimedBoot : '');
}

// A tile's picture: the thumb route first, then (for an image) the full file,
// then a plain icon, so a thumb that cannot be made never leaves a black box.
function jawnCameraUnclaimedImage(item, thumb, fullFallback) {
	var img = $('<img class="camera_unclaimed_thumb" loading="lazy">').attr('src', jawnCameraUnclaimedSrc(item, thumb));
	img.on('error', function () {
		if (fullFallback && !img.data('full')) {
			img.data('full', 1);
			img.attr('src', jawnCameraUnclaimedSrc(item, false));
			return;
		}
		img.addClass('camera_unclaimed_icon').attr('src', '/images/decipherable/file.png');
	});
	return img;
}

function jawnCameraUnclaimedMedia(item) {
	if (item.type === 'image') {
		return jawnCameraUnclaimedImage(item, true, true);
	}
	if (item.type === 'video') {
		return $('<div class="camera_unclaimed_media"></div>')
			.append(jawnCameraUnclaimedImage(item, true, false))
			.append('<span class="camera_unclaimed_play">▶</span>');
	}
	if (item.type === 'audio') {
		return $('<img class="camera_unclaimed_thumb camera_unclaimed_icon">').attr('src', '/images/make believe/music.png');
	}
	return $('<img class="camera_unclaimed_thumb camera_unclaimed_icon">').attr('src', '/images/decipherable/file.png');
}

// Clicking a tile opens the media at full size over the desk. The tile's
// checkbox (or the Select box in this view) is still how an item is chosen.
function jawnCameraUnclaimedPreview(item) {
	var win = cameraWindowNow();
	jawnCameraUnclaimed.previewWin = win.length ? String(win.attr('id') || '') : '';
	var st = cameraState(win);
	jawnCameraUnclaimedPreviewClose();
	var view = $('<div id="camera_unclaimed_view" class="camera_unclaimed_view"></div>');
	var box = $('<div class="camera_unclaimed_view_box"></div>');
	var head = $('<div class="camera_unclaimed_view_head"></div>');
	head.append($('<span class="camera_unclaimed_view_title"></span>').text(item.name || item.type || 'media'));
	var pick = $('<label class="camera_unclaimed_view_pick"><input type="checkbox" class="camera_unclaimed_view_check"> Select</label>');
	var pickBox = pick.find('input').prop('checked', !!(st && st.selected[item.file_uuid]));
	pickBox.on('change', function () { jawnCameraUnclaimedPreviewPick(item, $(this).is(':checked')); });
	var close = $('<button class="camera_unclaimed_view_close" hint="Hide">Close</button>').on('click', jawnCameraUnclaimedPreviewClose);
	head.append(pick).append(close);
	var media;
	if (item.type === 'image') {
		media = $('<img class="camera_unclaimed_view_img">').attr('src', jawnCameraUnclaimedSrc(item, false));
	} else if (item.type === 'video') {
		media = $('<video class="camera_unclaimed_view_video" controls autoplay playsinline></video>').attr('src', jawnCameraUnclaimedSrc(item, false));
	} else if (item.type === 'audio') {
		media = $('<audio class="camera_unclaimed_view_audio" controls autoplay></audio>').attr('src', jawnCameraUnclaimedSrc(item, false));
	} else {
		media = $('<div class="camera_unclaimed_view_none">There is no preview for this file.</div>');
	}
	var foot = $('<div class="camera_unclaimed_view_foot"></div>').text(jawnCameraUnclaimedRemaining(item.warranty));
	box.append(head).append(media).append(foot);
	view.append(box).appendTo('body');
	view.on('click', function (e) { if (e.target === view[0]) { jawnCameraUnclaimedPreviewClose(); } });
	$(document).on('keydown.jawnCameraUnclaimedView', function (e) { if (e.key === 'Escape') { jawnCameraUnclaimedPreviewClose(); } });
}

function jawnCameraUnclaimedPreviewClose() {
	$(document).off('keydown.jawnCameraUnclaimedView');
	$('#camera_unclaimed_view').remove();
	jawnCameraUnclaimed.previewWin = '';
}

// The view's Select box and the tile's checkbox are one choice.
function jawnCameraUnclaimedPreviewPick(item, on) {
	var win = cameraWind(jawnCameraUnclaimed.previewWin) || cameraWindowNow();
	var st = cameraState(win);
	var c = cameraSelect(win, '#camera_app .camera_unclaimed_item').filter(function () { return $(this).attr('file_uuid') === item.file_uuid; }).find('.camera_unclaimed_check');
	if (c.length) {
		c.prop('checked', on).trigger('change');
		return;
	}
	if (!st) { return; }
	if (on) { st.selected[item.file_uuid] = 1; }
	else { delete st.selected[item.file_uuid]; }
	jawnCameraUnclaimedClaimState(win);
}

function jawnCameraUnclaimedRender(win) {
	var w = cameraWindowBind(win);
	var st = cameraState(w);
	if (!st) { return; }
	var poolEl = cameraSelect(w, '#camera_app .camera_unclaimed_pool');
	if (poolEl.length) { st.scroll = poolEl.scrollTop() || st.scroll; }
	var pool = poolEl.empty();
	var count = cameraSelect(w, '#camera_app .camera_unclaimed_count');
	var selAll = cameraSelect(w, '#camera_app .camera_unclaimed_select_all');
	var selWrap = cameraSelect(w, '#camera_app .camera_unclaimed_select_all_wrap');
	var status = cameraSelect(w, '#camera_app .camera_unclaimed_status');

	count.text(jawnCameraUnclaimed.items.length ? '(' + jawnCameraUnclaimed.items.length + ')' : '');
	selWrap.toggle(jawnCameraUnclaimed.items.length > 0);
	selAll.prop('checked', false);
	status.text(jawnCameraUnclaimed.items.length ? '' : 'Nothing is waiting here yet.');

	if (!jawnCameraUnclaimed.items.length) {
		cameraSelect(w, '#camera_app .camera_unclaimed_claim').hide();
		return;
	}

	$.each(jawnCameraUnclaimed.items, function (i, item) {
		var card = $('<div class="camera_unclaimed_item"></div>')
			.attr('file_uuid', item.file_uuid)
			.attr('title', item.name || item.type);
		var check = $('<input type="checkbox" class="camera_unclaimed_check">').attr('file_uuid', item.file_uuid).prop('checked', !!st.selected[item.file_uuid]);
		var media = jawnCameraUnclaimedMedia(item).on('mousedown', function (e) { e.stopPropagation(); });
		var meta = $('<div class="camera_unclaimed_meta">' +
			'<span class="camera_unclaimed_type">' + (item.type || 'file') + '</span>' +
			'<span class="camera_unclaimed_time">' + jawnCameraUnclaimedRemaining(item.warranty) + '</span>' +
			'</div>');
		card.toggleClass('selected', !!st.selected[item.file_uuid]);
		card.append(check).append(media).append(meta);
		card.on('click', function (e) {
			if ($(e.target).closest('.camera_unclaimed_check').length) { return; }
			if (Date.now() - (card.data('dragEnd') || 0) < 300) { return; }
			cameraWindowBind(w);
			jawnCameraUnclaimedPreview(item);
		});
		check.on('click', function (e) { e.stopPropagation(); });
		check.on('change', function () {
			var on = check.prop('checked');
			if (on) { st.selected[item.file_uuid] = 1; }
			else { delete st.selected[item.file_uuid]; }
			card.toggleClass('selected', on);
			jawnCameraUnclaimedClaimState(w);
		});
		pool.append(card);
	});
	if (poolEl.length) { poolEl.scrollTop(st.scroll || 0); }
	jawnCameraUnclaimedClaimState(w);
	jawnCameraUnclaimedArmDrag(w);
}

function jawnCameraUnclaimedSelectedIds(win) {
	var st = cameraState(win);
	return st ? $.map(st.selected, function (v, k) { return k; }) : [];
}

function jawnCameraUnclaimedClaimState(win) {
	var w = cameraWindowBind(win);
	var st = cameraState(w);
	var ids = jawnCameraUnclaimedSelectedIds(w);
	var claim = cameraSelect(w, '#camera_app .camera_unclaimed_claim');
	var fileBtn = cameraSelect(w, '#camera_app .camera_unclaimed_file');
	var notice = cameraSelect(w, '#camera_app .camera_unclaimed_target');
	claim.toggle(ids.length > 0);
	if (st && st.target) {
		notice.text(jawnCameraUnclaimedSummary(w) + ' to ' + st.target.name);
	} else {
		notice.text('');
	}
	fileBtn.toggle(!!(st && st.target) && ids.length > 0);
	jawnCameraUnclaimedDropState(w);
}

function jawnCameraUnclaimedSummary(win) {
	var st = cameraState(win);
	if (!st) { return 'media'; }
	var counts = { image: 0, video: 0, audio: 0, other: 0 };
	$.each(jawnCameraUnclaimed.items, function (i, item) {
		if (st.selected[item.file_uuid]) {
			if (item.type === 'image') { counts.image++; }
			else if (item.type === 'video') { counts.video++; }
			else if (item.type === 'audio') { counts.audio++; }
			else { counts.other++; }
		}
	});
	var parts = [];
	if (counts.image) { parts.push(counts.image + (counts.image === 1 ? ' image' : ' images')); }
	if (counts.video) { parts.push(counts.video + (counts.video === 1 ? ' video' : ' videos')); }
	if (counts.audio) { parts.push(counts.audio + ' audio'); }
	if (counts.other) { parts.push(counts.other + (counts.other === 1 ? ' file' : ' files')); }
	return parts.join(' and ') || 'media';
}

function jawnCameraUnclaimedDropState(win) {
	var w = cameraWindowBind(win);
	var st = cameraState(w);
	var drop = cameraSelect(w, '#camera_app .camera_unclaimed_drop');
	drop.toggle(!!(st && st.target));
	if (st && st.target) {
		cameraSelect(w, '#camera_app .camera_unclaimed_drop_name').text(st.target.name);
	}
}

function jawnCameraUnclaimedSearch(win) {
	var w = cameraWindowBind(win);
	var input = cameraSelect(w, '#camera_app .camera_unclaimed_search');
	var results = cameraSelect(w, '#camera_app .camera_unclaimed_results');
	var q = $.trim(input.val());
	if (!q) { results.empty().hide(); return; }
	$.ajax({
		url: '/manager/unclaimed/appointments',
		type: 'GET',
		data: { search: q, timestamp: Date.now() },
		success: function (res) {
			if (!w.length || !w.parent().length) { return; }
			var list = (res && res.appointments) || [];
			results.empty();
			if (!list.length) {
				results.append($('<div class="camera_unclaimed_result" style="opacity:.6;">No appointments match.</div>'));
			} else {
				$.each(list, function (i, a) {
					var row = $('<div class="camera_unclaimed_result"></div>')
						.attr('app', a.app).attr('uuid', a.uuid || '').text(a.name);
					row.on('click', function () {
						var st = cameraState(w);
						if (st) { st.target = { app: a.app, uuid: a.uuid || '', name: a.name }; }
						results.hide();
						input.val(a.name);
						jawnCameraUnclaimedClaimState(w);
					});
					results.append(row);
				});
			}
			results.show();
		}
	});
}

function jawnCameraUnclaimedFile(win) {
	var w = cameraWindowBind(win);
	var st = cameraState(w);
	var ids = jawnCameraUnclaimedSelectedIds(w);
	var target = st && st.target;
	if (!ids.length || !target) { return; }
	var status = cameraSelect(w, '#camera_app .camera_unclaimed_status');
	status.text('Filing…');
	$.ajax({
		url: '/manager/unclaimed/claim',
		type: 'POST',
		data: { app: target.app, uuid: target.uuid || '', file_uuids: ids.join(','), timestamp: Date.now() },
		success: function (res) {
			if (res && res.ok) {
				status.text('Filed ' + res.claimed + ' item(s) into ' + target.name + '.');
				jawnCameraAppPool(w);
			} else {
				status.text((res && res.error) || 'Could not file those items.');
			}
		},
		error: function () { status.text('Could not file those items.'); }
	});
}

function jawnCameraUnclaimedArmDrag(win) {
	if (typeof windowPhoneChecker === 'function' && windowPhoneChecker() === true) { return; }
	var w = cameraWindowBind(win);
	cameraSelect(w, '#camera_app .camera_unclaimed_item').each(function () {
		var card = $(this);
		if (card.hasClass('ui-draggable')) { return; }
		card.draggable({
			appendTo: 'body',
			helper: 'clone',
			revert: 'invalid',
			zIndex: 999999,
			cursorAt: { top: 20, left: 20 },
			cancel: 'input,textarea,button,select,option,video,audio',
			stop: function () { card.data('dragEnd', Date.now()); }
		});
	});
	cameraSelect(w, '#camera_app .camera_unclaimed_drop').each(function () {
		var drop = $(this);
		if (drop.hasClass('ui-droppable')) { return; }
		drop.droppable({
			hoverClass: 'camera_unclaimed_drop_hover',
			drop: function (e, ui) {
				var id = ui.draggable.attr('file_uuid');
				var st = cameraState(w);
				if (id && st && st.target && !st.selected[id]) { st.selected[id] = 1; }
				jawnCameraUnclaimedFile(w);
			}
		});
	});
}

$(document).ready(function () {
	cameraEachWindow(function(w) {
		if (cameraSelect(w, '#camera_app .camera_unclaimed').length) { jawnCameraAppPool(w); }
	});
});
$(document).on('input', '#camera_app .camera_unclaimed_search', function () {
	var win = cameraWindowBind(this);
	var st = cameraState(win);
	if (!st) { return; }
	clearTimeout(st.timer);
	st.timer = setTimeout(function () { jawnCameraUnclaimedSearch(win); }, 180);
});
$(document).on('click', '#camera_app .camera_unclaimed_file', function () { jawnCameraUnclaimedFile(this); });
$(document).on('change', '#camera_app .camera_unclaimed_select_all', function () {
	var win = cameraWindowBind(this);
	var on = $(this).prop('checked');
	cameraSelect(win, '#camera_app .camera_unclaimed_item').each(function () {
		var c = $(this).find('.camera_unclaimed_check');
		if (c.prop('checked') !== on) { c.prop('checked', on).trigger('change'); }
	});
});

// A part loaded alone by a focused harness has no studio.js window helpers.
// Fall back to the document so one window still works; in the bundle studio.js
// defines the window-scoped versions before any part runs.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

// ---- video switcher ---------------------------------------------------------
// The Video panel's program picture is the engine's preview. This part lists
// every video take in the song, then Test pattern and Music, and takes the
// chosen source to the program.
//
// While a preview runs, choosing a source asks the engine to switch in place:
// the socket, the canvas and the plan's effects stay put, and Cut/Fade/Wipe run
// in the engine's mixer. When the engine cannot take the switch (or is not
// running), the older path stops the preview, plans the source and starts
// again, drawing the fade or wipe here over the new frame.

var studioVideoSwitchMode = 'cut';
var studioVideoTransition = null;
// The manager's sentence for a take that only exists as a browser blob. Saying
// it here keeps the socket closed on a source the server cannot read.
var studioVideoSwitcherBlobText = 'The take is still a browser blob; save or import it as a server file first';

// ---- multi-camera -----------------------------------------------------------
// The Video panel shows every open camera as a monitor tile. One channel is the
// program and one is the preview; those two publish pixels to the engine (when
// it asks for them on a port) and carry their own track's FX board. Everything
// here is browser-side: the engine and the manager own the wire contract.
var studioVideoDisplayed = { program: null, preview: null };
// The plan's size per published camera, remembered so the plan and the
// publisher always send the same pixels even if the camera's intrinsic size
// arrives between the two.
var studioVideoCameraSizes = {};
// Camera mode is on while the program source is the selected camera. Choosing
// Test pattern, Music or a take (in the select or the source list) turns it off.
var studioVideoCameraMode = false;
// The ports the engine's last plan/status reply named, and the live publishers.
var studioVideoPublishPorts = {};
var studioVideoPublishers = {};
// Native V4L2 cameras the engine listed for the Studio picker, and whether the
// page has asked for them. A machine with no engine or no camera leaves the
// list empty and the existing browser camera path untouched.
var studioVideoEngineCameras = [];
var studioVideoEngineCamerasAsked = false;
var studioVideoEngineCamerasPending = null;
if (typeof studioVideoEngineCameraDevice === 'undefined') {
	var studioVideoEngineCameraDevice = '';
}
// Another active machine's engine cameras, read over the signed peer rail for
// the channel input picker. Cached briefly so reopening a jack does not query
// every peer again; an unreachable peer simply contributes no rows.
var studioRemoteCameras = [];
var studioRemoteCamerasAt = 0;
var studioRemoteCamerasPromise = null;
var studioRemoteCamerasTtl = 30000;

function studioVideoCameraLabel(ch) {
	ch = String(ch);
	var input = studioDom('.studio_track_name[channel="' + ch + '"]');
	if (input.length) {
		var named = $.trim(String(input.val() || ''));
		if (named) { return named; }
	}
	return studioVideoSwitcherText('Camera') + ' ' + ch;
}

// Every channel configured with a camera is a tile, open or not: the panel can
// open one on demand (the camera LED and permission prompt belong to that
// choice). A closed camera has no stream yet; the tile is a door, not a picture.
function studioVideoCameras() {
	var rows = [];
	var channels = [];
	$.each(mixer, function (ch) {
		if (/^[0-9]+$/.test(String(ch))) { channels.push(String(ch)); }
	});
	channels.sort(function (a, b) { return Number(a) - Number(b); });
	$.each(channels, function (_, ch) {
		var media = mixer[ch] && mixer[ch].media;
		var plug = (typeof studioChannelInput === 'function') ? studioChannelInput(ch) : null;
		if (!plug || plug['type'] !== 'usermedia') { return; }
		if (String(plug['av'] || '').indexOf('v') < 0) { return; }
		var live = !!(media && media.active && media.video && media.in);
		rows.push({ ch: Number(ch), stream: live ? media.in : null, open: live, label: studioVideoCameraLabel(ch) });
	});
	return rows;
}

// The program then the preview, never the same channel twice.
function studioVideoDisplayedList() {
	var list = [];
	$.each([studioVideoDisplayed.program, studioVideoDisplayed.preview], function (_, ch) {
		var n = parseInt(ch, 10);
		if (!isFinite(n) || n <= 0) { return; }
		if (list.indexOf(n) < 0) { list.push(n); }
	});
	return list;
}

function studioVideoCameraIsLive(ch) {
	var m = mixer[String(ch)] && mixer[String(ch)].media;
	return !!(m && m.active && m.video && m.in);
}

// One published size for every camera. The program and preview share a canvas
// so a fade, wipe or blend always has two frames of the same shape; two 720p
// chains fit the engine's frame budget (docs/video-engine.md), and a camera is
// a preview rather than a master. The publisher draws at exactly this size.
var STUDIO_VIDEO_CAMERA_SIZE = { width: 1280, height: 720, fps: 15 };

function studioVideoCameraSize(ch) {
	void ch;
	return { width: STUDIO_VIDEO_CAMERA_SIZE.width, height: STUDIO_VIDEO_CAMERA_SIZE.height, fps: STUDIO_VIDEO_CAMERA_SIZE.fps };
}

// The program as the engine's source. A camera source carries the channel so
// the manager can name it "cam<ch>" and the FX lookup finds its board.
function studioVideoCameraProgramSource() {
	var ch = parseInt(studioVideoDisplayed.program, 10);
	if (!isFinite(ch) || ch <= 0) { return null; }
	// An engine-backed channel already has the capture in the camera hub. With
	// no preview camera displayed, the program reads the engine camera source
	// directly (no browser publish round trip); with a preview, both cameras
	// stay published so the engine can switch between them in place.
	if (!studioVideoDisplayed.preview && typeof studioCameraEngineChannelSource === 'function') {
		var engine = studioCameraEngineChannelSource(ch);
		if (engine) {
			return {
				kind: 'camera', device: engine.device,
				width: engine.width, height: engine.height, fps: engine.fps, ch: ch
			};
		}
	}
	return { kind: 'publish', id: 'cam' + ch, ch: ch };
}

// The per-camera half of the engine plan: each displayed channel's board, its
// publish size and the names the binary frames are addressed by.
function studioVideoCameraPlanSources() {
	var sources = {};
	var displayed = [];
	$.each(studioVideoDisplayedList(), function (_, ch) {
		// The engine-backed program with no preview reads the engine camera
		// directly, so it needs no browser publish sink.
		if (parseInt(studioVideoDisplayed.program, 10) === ch && !studioVideoDisplayed.preview
			&& typeof studioCameraEngineChannelSource === 'function'
			&& studioCameraEngineChannelSource(ch)) {
			return;
		}
		var size = studioVideoCameraSize(ch);
		studioVideoCameraSizes['cam' + ch] = size;
		var row = { kind: 'publish', width: size.width, height: size.height, fps: size.fps };
		if (typeof studioVideoFxBuildPlan === 'function' && typeof studioVideoFxStateFor === 'function') {
			var board = studioVideoFxBuildPlan(studioVideoFxStateFor(ch));
			if (board.inserts) { row.inserts = board.inserts; }
			if (board.geometry) { row.geometry = board.geometry; }
			if (board.time) { row.time = board.time; }
		}
		var name = 'cam' + ch;
		sources[name] = row;
		displayed.push(name);
	});
	return { sources: sources, displayed: displayed };
}

// ---- native engine cameras --------------------------------------------------
// The engine's own V4L2 capture nodes, offered beside the browser camera in
// the source list. Choosing one makes the engine open the device itself; the
// browser camera (publish) path remains the fallback when the engine or a
// device is absent.
function studioVideoEngineCameraLabel(cam) {
	var name = (cam && cam.name) ? String(cam.name) : '';
	var path = (cam && cam.path) ? String(cam.path) : '';
	if (name && path) { return name + ' (' + path + ')'; }
	return name || path || '';
}

function studioVideoEngineCamerasLoad(force) {
	if (studioVideoEngineCamerasAsked && !force) { return studioVideoEngineCamerasPending; }
	studioVideoEngineCamerasAsked = true;
	var xhr = $.ajax({
		url: '/manager/studio/cameras',
		type: 'GET',
		dataType: 'json',
		timeout: 5000
	});
	studioVideoEngineCamerasPending = xhr;
	xhr.done(function (reply) {
		studioVideoEngineCamerasPending = null;
		if (reply && reply.ok && $.isArray(reply.cameras)) {
			studioVideoEngineCameras = reply.cameras;
			studioVideoSwitcherRender();
		}
		else {
			studioVideoEngineCamerasAsked = false;
		}
	}).fail(function () {
		studioVideoEngineCamerasPending = null;
		studioVideoEngineCamerasAsked = false;
	});
	return xhr;
}

// Resolve with the engine's camera list once the one request has answered; a
// page that has not asked yet asks now, and a failed request is an empty list
// (the browser camera path stays the fallback).
function studioVideoEngineCamerasReady() {
	return new Promise(function (resolve) {
		if (studioVideoEngineCamerasAsked && !studioVideoEngineCamerasPending) {
			resolve(studioVideoEngineCameras || []);
			return;
		}
		var xhr = studioVideoEngineCamerasPending || studioVideoEngineCamerasLoad(true);
		if (!xhr || !xhr.done) { resolve(studioVideoEngineCameras || []); return; }
		xhr.done(function (reply) {
			resolve((reply && reply.ok && $.isArray(reply.cameras)) ? reply.cameras : (studioVideoEngineCameras || []));
		}).fail(function () { resolve(studioVideoEngineCameras || []); });
	});
}

// ---- cameras on other machines ---------------------------------------------
// A linked machine's engine cameras are offered in the channel input picker
// beside this machine's browser cameras. Choosing one opens the same manager
// camera socket with the peer's uuid, so the peer's engine captures and the
// signed peer rail carries JVID frames here. This is the camera counterpart of
// routing an audio device between machines; a peer that is down or has no
// engine contributes nothing.
function studioRemoteCamerasLoad(force) {
	if (!force && studioRemoteCamerasAt && Date.now() - studioRemoteCamerasAt < studioRemoteCamerasTtl) {
		return Promise.resolve(studioRemoteCameras || []);
	}
	if (studioRemoteCamerasPromise && !force) { return studioRemoteCamerasPromise; }
	var promise = new Promise(function (resolve) {
		$.ajax({ url: '/manager/studio/remote_machines', type: 'GET', dataType: 'json', timeout: 3500 })
			.done(function (reply) {
				var machines = (reply && reply.ok && $.isArray(reply.machines)) ? reply.machines : [];
				var wait = [];
				$.each(machines, function (_, machine) {
					if (!machine || !machine.uuid) { return; }
					var uuid = String(machine.uuid);
					var label = String(machine.label || machine.hostname || uuid);
					wait.push(new Promise(function (done) {
						$.ajax({ url: '/manager/studio/cameras', type: 'GET', dataType: 'json', timeout: 3500, data: { target: uuid } })
							.done(function (answer) {
								var list = (answer && answer.ok && $.isArray(answer.cameras)) ? answer.cameras : [];
								var rows = [];
								$.each(list, function (_, cam) {
									if (!cam || !cam.path) { return; }
									rows.push({
										machine: uuid, machine_label: label,
										path: String(cam.path), name: String(cam.name || '')
									});
								});
								done(rows);
							})
							.fail(function () { done([]); });
					}));
				});
				Promise.all(wait).then(function (lists) {
					var flat = [];
					$.each(lists, function (_, rows) { flat = flat.concat(rows || []); });
					studioRemoteCameras = flat;
					studioRemoteCamerasAt = Date.now();
					resolve(flat);
				});
			})
			.fail(function () { resolve(studioRemoteCameras || []); });
	});
	studioRemoteCamerasPromise = promise;
	promise.then(function () { studioRemoteCamerasPromise = null; });
	return promise;
}

// Append the remote camera rows to an open plug picker. The rows carry the
// same class and data the browser camera rows do, plus the peer machine and
// device path, so the click handler saves one plug shape for both.
function studioRemoteCamerasFill(panel) {
	if (!panel || !panel.length) { return; }
	var table = panel.find('tbody').first();
	if (!table.length) { return; }
	var rows = studioRemoteCameras || [];
	if (!rows.length) { return; }
	var icon = panel.find('.studio_plug_selection[type="usermedia"] img').first().attr('src') || '';
	var channel = panel.attr('channel') || '';
	var word = (typeof jawnosT === 'function') ? jawnosT('Use this machine\'s camera on the channel') : 'Use this machine\'s camera on the channel';
	$.each(rows, function (_, cam) {
		if (!cam || !cam.path || !cam.machine) { return; }
		var label = (cam.machine_label ? cam.machine_label + ' \u00b7 ' : '') + (cam.name || cam.path);
		var row = $('<tr class="studio_plug_selection hover studio_plug_remote_camera"></tr>').attr({
			channel: channel,
			direction: 'input',
			type: 'usermedia',
			hint: word,
			sid: '',
			av: 'v',
			app: '',
			'data-machine': cam.machine,
			'data-machine-label': cam.machine_label || '',
			'data-device': cam.path
		});
		var cell = $('<td></td>');
		if (icon) { cell.append($('<img class="little_thumb"></img>').attr('src', icon).attr('alt', '')); }
		else { cell.text('\u25cf'); }
		row.append(cell);
		row.append($('<td style="font-size:20px;vertical-align:top;"></td>').text(label));
		table.append(row);
	});
}

// ---- engine camera channel stream ------------------------------------------
// A channel's camera is captured by the engine when it can open the device: the
// engine camera hub forks one capture between Studio and vision, and this page
// paints the JVID frames on a canvas whose captureStream() is the channel's
// video track (tiles, the program publish and MediaRecorder all keep working).
// When the engine is absent or refuses, the browser getUserMedia path stays the
// fallback.
var studioCameraEngineStreams = {};
var studioCameraEngineBusy = '';

function studioCameraEngineText(s) {
	return (typeof jawnosT === 'function') ? jawnosT(s) : s;
}

function studioCameraEngineNorm(s) {
	return String(s || '').toLowerCase().replace(/[^a-z0-9]+/g, '');
}

// Which native device matches the browser camera the channel picked. The
// browser names a camera by its hashed deviceId and label; the engine names
// the /dev/videoN node and its card name, so match by label and keep the
// lowest node (the capture node, not the metadata companion).
function studioCameraEngineDeviceMatch(label) {
	var list = [];
	$.each(studioVideoEngineCameras || [], function (_, cam) {
		if (!cam || !cam.path) { return; }
		var path = String(cam.path);
		var name = String(cam.name || '');
		var num = parseInt((path.match(/(\d+)$/) || [ 0, 0 ])[1], 10) || 0;
		list.push({ path: path, name: name, num: num, key: studioCameraEngineNorm(name) || path });
	});
	list.sort(function (a, b) { return a.num - b.num; });
	if (!list.length) { return ''; }
	var want = studioCameraEngineNorm(label);
	if (want) {
		for (var i = 0; i < list.length; i++) {
			var have = studioCameraEngineNorm(list[i].name);
			if (have && (want.indexOf(have) >= 0 || have.indexOf(want) >= 0)) { return list[i].path; }
		}
	}
	var seen = {};
	var distinct = [];
	$.each(list, function (_, d) {
		if (seen[d.key]) { return; }
		seen[d.key] = true;
		distinct.push(d);
	});
	if (distinct.length === 1) { return distinct[0].path; }
	return '';
}

// The browser's label for the plug's camera device, so the engine device can
// be matched to the camera the channel picked.
function studioCameraEngineBrowserLabel(plug) {
	var id = plug && plug['id'] ? String(plug['id']) : '';
	if (!(navigator.mediaDevices && navigator.mediaDevices.enumerateDevices)) { return Promise.resolve(''); }
	return navigator.mediaDevices.enumerateDevices().then(function (list) {
		var label = '';
		$.each(list || [], function (_, device) {
			if (!device || device.kind !== 'videoinput') { return; }
			if (id && String(device.deviceId) === id) { label = String(device.label || ''); return false; }
		});
		if (!label && !id) {
			$.each(list || [], function (_, device) {
				if (device && device.kind === 'videoinput' && device.label) { label = String(device.label); return false; }
			});
		}
		return label;
	}, function () { return ''; });
}

// The capture mode a channel asks of the engine (the channel settings cap it;
// the default 640x480 at 15 fps is the browser camera's usual shape and cheap).
function studioCameraEngineMode() {
	var height = (typeof studioSettingNumber === 'function') ? studioSettingNumber('video_height', 0) : 0;
	var fps = (typeof studioSettingNumber === 'function') ? studioSettingNumber('video_fps', 0) : 0;
	if (!(fps > 0)) { fps = 15; }
	if (fps > 30) { fps = 30; }
	if (fps < 1) { fps = 1; }
	var width = 640;
	var out_h = 480;
	if (height >= 1080) { width = 1920; out_h = 1080; }
	else if (height >= 720) { width = 1280; out_h = 720; }
	else if (height > 0 && height < 480) { width = 320; out_h = 240; }
	return { width: width, height: out_h, fps: Math.round(fps) };
}

// Decode one JVID loopback frame (32-byte header + stride * height RGBA).
function studioCameraEngineJvid(buffer) {
	if (!buffer || buffer.byteLength < 32) { return null; }
	var bytes = new Uint8Array(buffer);
	if (bytes[0] !== 0x4a || bytes[1] !== 0x56 || bytes[2] !== 0x49 || bytes[3] !== 0x44) { return null; }
	var view = new DataView(buffer);
	if (view.getUint16(4) !== 1) { return null; }
	var width = view.getUint32(8);
	var height = view.getUint32(12);
	var stride = view.getUint32(16);
	if (!width || !height || stride < width * 4 || bytes.length < 32 + stride * height) { return null; }
	return { width: width, height: height, stride: stride, bytes: bytes };
}

// Decode one MVID loopback frame (16-byte header + JPEG). The peer share uses
// this compressed framing so a raw 640x480 picture is a few tens of KB rather
// than 1.2 MB per frame.
function studioCameraEngineMvid(buffer) {
	if (!buffer || buffer.byteLength < 18) { return null; }
	var bytes = new Uint8Array(buffer);
	if (bytes[0] !== 0x44 || bytes[1] !== 0x49 || bytes[2] !== 0x56 || bytes[3] !== 0x4d) { return null; }
	var view = new DataView(buffer);
	var seq = view.getUint32(12, true);
	return { seq: seq, jpeg: new Uint8Array(buffer, 16) };
}

function studioCameraEngineStatus(text) {
	if (typeof studioVideoSwitcherStatus === 'function') { studioVideoSwitcherStatus(text || ''); }
}

// The camera source for an engine-backed channel, once its watch is live. A
// camera on another machine is not a local device, so it has no direct engine
// camera source: the program reaches the engine through the page publisher
// (the same fallback path a browser camera uses).
function studioCameraEngineChannelSource(ch) {
	var state = studioCameraEngineStreams && studioCameraEngineStreams[String(ch)];
	if (!state || !state.stream) { return null; }
	if (state.remote) { return null; }
	var cam = state.camera || { device: state.device, width: state.mode.width, height: state.mode.height, fps: state.mode.fps };
	if (!cam || !cam.device) { return null; }
	return {
		device: String(cam.device),
		width: parseInt(cam.width, 10) || state.mode.width,
		height: parseInt(cam.height, 10) || state.mode.height,
		fps: parseInt(cam.fps, 10) || state.mode.fps
	};
}

// The message a person sees when a device is held by another application.
function studioCameraBusyText(error) {
	var name = (error && error.name) ? String(error.name) : '';
	var message = String((error && error.message) || error || '');
	if (name === 'NotReadableError' || name === 'AbortError'
		|| /busy|in use|could not start|resource/i.test(message)) {
		return studioCameraEngineText('The camera is busy (another application is using it).');
	}
	return '';
}

function studioCameraEngineStop(ch) {
	ch = String(ch);
	var state = studioCameraEngineStreams[ch];
	if (!state) { return; }
	delete studioCameraEngineStreams[ch];
	state.stopped = true;
	if (state.timer) { clearTimeout(state.timer); state.timer = null; }
	if (state.socket) {
		try { if (state.socket.readyState === 1) { state.socket.send(JSON.stringify({ action: 'stop' })); } } catch (e) {}
		try { state.socket.close(); } catch (e) {}
		state.socket = null;
	}
	if (state.stream) {
		try { state.stream.getTracks().forEach(function (t) { t.stop(); }); } catch (e) {}
	}
	if (state.track) { try { state.track.stop(); } catch (e) {} }
	if (state.fail) { var fail = state.fail; state.fail = null; fail('stopped'); }
	if (state.canvas) { state.canvas.width = 0; state.canvas.height = 0; }
}

// Open the channel's camera in the engine. Resolves with a MediaStream (one
// canvas-captured video track) on the first frame, or null when the engine is
// absent. A refusal rejects with the engine's sentence so the caller can show
// a busy device and still try the browser fallback.
function studioCameraEngineOpen(ch, plug) {
	ch = String(ch);
	studioCameraEngineStop(ch);
	studioCameraEngineBusy = '';
	if (typeof WebSocket !== 'function' || !navigator.mediaDevices) { return Promise.resolve(null); }
	var remote = (plug && plug['machine']) ? String(plug['machine']) : '';
	var chosen = (plug && plug['device']) ? String(plug['device']) : '';
	if (chosen && !/^\/dev\//.test(chosen)) { chosen = ''; }
	var ready = (remote && chosen) ? Promise.resolve({ device: chosen, target: remote })
		: studioVideoEngineCamerasReady().then(function () {
			return studioCameraEngineBrowserLabel(plug);
		}).then(function (label) {
			var device = studioCameraEngineDeviceMatch(label);
			return device ? { device: device, target: '' } : null;
		});
	return ready.then(function (found) {
		if (!found || !found.device) { return null; }
		var device = found.device;
		var target = found.target || '';
		return new Promise(function (resolve, reject) {
			var mode = studioCameraEngineMode();
			var proto = (window.location.protocol === 'https:') ? 'wss://' : 'ws://';
			var socket;
			try { socket = new WebSocket(proto + window.location.host + '/manager/studio/camera'); }
			catch (e) { reject(null); return; }
			socket.binaryType = 'arraybuffer';
			var state = { socket: socket, ch: ch, device: device, mode: mode, remote: target, canvas: null, ctx: null, stream: null, track: null, mjpegSeq: -1 };
			studioCameraEngineStreams[ch] = state;
			var done = function (value) {
				if (state.timer) { clearTimeout(state.timer); state.timer = null; }
				state.fail = null;
				resolve(value);
			};
			var fail = function (why) {
				if (state.failed) { return; }
				state.failed = true;
				if (state.timer) { clearTimeout(state.timer); state.timer = null; }
				state.fail = null;
				studioCameraEngineStop(ch);
				reject(why || null);
			};
			state.fail = fail;
			state.timer = setTimeout(function () { fail('the engine camera did not answer'); }, 5000);
			socket.onopen = function () {
				try {
					var start = {
						action: 'start', id: 'cam' + ch, device: device,
						width: mode.width, height: mode.height, fps: mode.fps
					};
					if (target) { start.target = target; }
					socket.send(JSON.stringify(start));
				} catch (e) { fail('the engine camera could not be asked'); }
			};
			socket.onmessage = function (event) {
				var data = event.data;
				if (typeof data === 'string') {
					var reply = null;
					try { reply = JSON.parse(data); } catch (e) { reply = null; }
					if (reply && reply.ok) {
						// The manager reports the capture's real mode (which may have
						// adopted an active capture's shape): the program source and
						// any switch use that same mode so the hub shares one capture.
						if (reply.camera) {
							state.camera = {
								device: String(reply.camera.device || device),
								width: parseInt(reply.camera.width, 10) || mode.width,
								height: parseInt(reply.camera.height, 10) || mode.height,
								fps: parseInt(reply.camera.fps, 10) || mode.fps
							};
							if (reply.camera.machine) { state.camera.machine = String(reply.camera.machine); }
						}
						return;
					}
					var why = (reply && reply.error) ? String(reply.error) : 'the engine camera was refused';
					if (/already open|busy|in use/i.test(why)) { studioCameraEngineBusy = why; }
					fail(why);
					return;
				}
				var paintFrame = function (width, height, draw) {
					if (state.failed || state.stopped) { return; }
					if (!state.canvas) {
						state.canvas = document.createElement('canvas');
						state.canvas.width = width;
						state.canvas.height = height;
						state.ctx = state.canvas.getContext('2d');
						if (!state.ctx) { fail('this browser cannot draw the engine camera'); return; }
					}
					if (state.canvas.width !== width) { state.canvas.width = width; }
					if (state.canvas.height !== height) { state.canvas.height = height; }
					draw(state.ctx, width, height);
					if (!state.stream) {
						try {
							state.stream = state.canvas.captureStream(mode.fps);
							state.track = state.stream.getVideoTracks()[0];
						} catch (e) { state.stream = null; state.track = null; }
						if (!state.stream || !state.track) { fail('this browser cannot use the engine camera'); return; }
						var out = new MediaStream();
						out.addTrack(state.track);
						done(out);
					}
				};
				var paint = function (buffer) {
					if (state.failed || state.stopped) { return; }
					var frame = studioCameraEngineJvid(buffer);
					if (frame) {
						paintFrame(frame.width, frame.height, function (ctx, w, h) {
							var image = ctx.createImageData(w, h);
							if (frame.stride === w * 4) {
								image.data.set(frame.bytes.subarray(32, 32 + w * h * 4));
							}
							else {
								for (var y = 0; y < h; y++) {
									var from = 32 + y * frame.stride;
									image.data.set(frame.bytes.subarray(from, from + w * 4), y * w * 4);
								}
							}
							ctx.putImageData(image, 0, 0);
						});
						return;
					}
					var mvid = studioCameraEngineMvid(buffer);
					if (!mvid) { return; }
					if (mvid.seq <= state.mjpegSeq) { return; }
					state.mjpegSeq = mvid.seq;
					var seq = mvid.seq;
					var drawJpeg = function (source, width, height) {
						if (state.failed || state.stopped || state.mjpegSeq !== seq) {
							if (source && typeof source.close === 'function') { try { source.close(); } catch (e) {} }
							return;
						}
						paintFrame(width, height, function (ctx, w, h) { ctx.drawImage(source, 0, 0, w, h); });
						if (source && typeof source.close === 'function') { try { source.close(); } catch (e) {} }
					};
					if (typeof createImageBitmap === 'function' && typeof Blob !== 'undefined') {
						createImageBitmap(new Blob([ mvid.jpeg ], { type: 'image/jpeg' })).then(function (bitmap) {
							drawJpeg(bitmap, bitmap.width, bitmap.height);
						}, function () {});
						return;
					}
					if (typeof Blob !== 'undefined' && typeof URL !== 'undefined' && typeof URL.createObjectURL === 'function') {
						var url = URL.createObjectURL(new Blob([ mvid.jpeg ], { type: 'image/jpeg' }));
						var img = new Image();
						img.onload = function () { drawJpeg(img, img.naturalWidth || img.width, img.naturalHeight || img.height); URL.revokeObjectURL(url); };
						img.onerror = function () { URL.revokeObjectURL(url); };
						img.src = url;
					}
				};
				if (data instanceof ArrayBuffer) { paint(data); return; }
				if (typeof Blob !== 'undefined' && data instanceof Blob) {
					data.arrayBuffer().then(function (buffer) { paint(buffer); });
				}
			};
			socket.onerror = function () { fail('the engine camera socket failed'); };
			socket.onclose = function () {
				if (state.stopped || state.failed) { return; }
				if (state.stream) {
					studioCameraEngineStop(ch);
					studioCameraEngineStatus(studioCameraEngineBusy || studioCameraEngineText('The engine camera stream stopped.'));
				}
				else { fail(null); }
			};
		});
	});
}

// Paint the program/preview markers on the tiles. A channel can only be one of
// them, and program wins when a stale pair says otherwise.
function studioVideoDisplayedPaint() {
	studioDom('#studio_video_monitors .studio_video_monitor_tile').each(function () {
		var tile = $(this);
		var ch = parseInt(tile.attr('data-video-channel'), 10);
		var shown = '';
		if (ch === parseInt(studioVideoDisplayed.program, 10)) { shown = 'program'; }
		else if (ch === parseInt(studioVideoDisplayed.preview, 10)) { shown = 'preview'; }
		tile.attr('data-video-displayed', shown)
			.toggleClass('studio_video_monitor_program', shown === 'program')
			.toggleClass('studio_video_monitor_previewed', shown === 'preview');
		tile.find('.studio_video_monitor_preview')
			.attr('aria-pressed', shown === 'preview' ? 'true' : 'false');
	});
}

// Bind each live camera's stream to its tile, show only live tiles, and label
// them with their track. Called whenever a camera opens or closes, a track is
// created or removed, and after an arm or Monitor change.
function studioVideoCamerasRender() {
	var live = {};
	$.each(studioVideoCameras(), function (_, cam) { live[cam.ch] = cam; });
	studioDom('#studio_video_monitors .studio_video_monitor_tile').each(function () {
		var tile = $(this);
		var ch = parseInt(tile.attr('data-video-channel'), 10);
		var cam = live[ch];
		var video = tile.find('video').first()[0];
		if (!cam) {
			if (video && video.srcObject) { try { video.srcObject = null; } catch (e) {} }
			tile.hide().removeClass('studio_video_monitor_live');
			return;
		}
		if (video && video.srcObject !== cam.stream) {
			try {
				video.srcObject = cam.stream;
				video.muted = true;
				var played = video.play();
				if (played && played.catch) { played.catch(function () {}); }
			} catch (e) {}
		}
		tile.find('.studio_video_monitor_label').text(cam.label);
		tile.toggleClass('studio_video_monitor_closed', !cam.open)
			.show().addClass('studio_video_monitor_live');
	});
	studioVideoDisplayedPaint();
	studioVideoCameraSync();
	studioVideoCameraFallback();
	if (typeof studioVideoFxBrowserApplyAll === 'function') { studioVideoFxBrowserApplyAll(); }
	if (typeof studioVideoPublisherSync === 'function') { studioVideoPublisherSync(); }
}

// Open or close one channel's camera for the selection. Opening asks the browser
// for the device (a permission prompt the first time) and lights the camera LED;
// an armed track already owns its camera, so it is left alone. Only a channel
// this helper opened is closed again, and never while it is armed.
function studioVideoCameraEnsure(ch, on) {
	ch = String(ch);
	if (!/^[0-9]+$/.test(ch)) { return false; }
	if (!mixer[ch]) { mixer[ch] = {}; }
	if (!mixer[ch].media) { mixer[ch].media = {}; }
	var m = mixer[ch].media;
	var armed = studioDom('.studio_track_arm[channel="' + ch + '"]').attr('state');
	var armedOpen = (armed === 'rec' || armed === 'loop');
	if (on) {
		if (m.active && m.video) { m.previewOpen = true; return true; }
		if (armedOpen) { return true; }
		var plug = (typeof studioChannelInput === 'function') ? studioChannelInput(ch) : null;
		if (!plug || plug['type'] !== 'usermedia') { return false; }
		if (String(plug['av'] || '').indexOf('v') < 0) { return false; }
		m.previewOpen = true;
		if (typeof studioInputStreamGrabber === 'function') { studioInputStreamGrabber(ch, 'preview'); }
		return true;
	}
	if (armedOpen) { return false; }
	if (!m.previewOpen) { return false; }
	m.previewOpen = false;
	if (typeof studioInputStreamGrabber === 'function') { studioInputStreamGrabber(ch, 'off'); }
	return true;
}

// Keep exactly the displayed channels open; close only the cameras this panel
// opened, so an armed track's capture is never disturbed.
function studioVideoCameraSync() {
	var want = {};
	$.each(studioVideoDisplayedList(), function (_, ch) { want[String(ch)] = true; });
	$.each(want, function (ch) { studioVideoCameraEnsure(ch, true); });
	$.each(mixer, function (ch) {
		if (!/^[0-9]+$/.test(String(ch)) || want[String(ch)]) { return; }
		var m = mixer[ch] && mixer[ch].media;
		if (m && m.previewOpen) { studioVideoCameraEnsure(ch, false); }
	});
}

// The browser fallback for the program: while no engine runs, the selected
// camera is the program picture, drawn with its own track's board.
function studioVideoCameraFallback() {
	var node = studioEl('studio_video_program_camera');
	if (!node) { return; }
	var ch = parseInt(studioVideoDisplayed.program, 10);
	var m = isFinite(ch) ? (mixer[String(ch)] && mixer[String(ch)].media) : null;
	var running = (typeof studioVideoEngineRunning !== 'undefined') && studioVideoEngineRunning;
	if (running || !m || !m.video || !m.in) {
		if (node.srcObject) { try { node.srcObject = null; } catch (e) {} }
		$(node).hide();
		return;
	}
	if (node.srcObject !== m.in) {
		try {
			node.srcObject = m.in;
			node.muted = true;
			var played = node.play();
			if (played && played.catch) { played.catch(function () {}); }
		} catch (e) {}
	}
	if (typeof studioVideoFxBrowserApply === 'function' && typeof studioVideoFxStateFor === 'function') {
		studioVideoFxBrowserApply(studioVideoFxStateFor(ch), node);
	}
	$(node).show();
}

function studioVideoDisplayedApply() {
	studioVideoCamerasRender();
	studioVideoSwitcherRender();
}

function studioVideoCameraSet(kind, ch, quiet) {
	var n = parseInt(ch, 10);
	if (!isFinite(n) || n <= 0) { n = null; }
	if (kind === 'program') {
		studioVideoDisplayed.program = n;
		if (n && studioVideoDisplayed.preview === n) { studioVideoDisplayed.preview = null; }
		studioVideoCameraMode = !!n;
	}
	else if (kind === 'preview') {
		studioVideoDisplayed.preview = (n && n !== studioVideoDisplayed.program) ? n : null;
	}
	else { return; }
	studioVideoDisplayedApply();
	// A new program or preview changes the per-source chains and the publish
	// ports, and an in-place switch does not carry either. Re-plan so the new
	// camera's board and port are installed; the picture returns as soon as the
	// fresh source binds. A role swap inside the two planned cameras passes
	// `quiet`, because both are already in the plan and the switch is the point.
	if (!quiet && typeof studioVideoEngineRunning !== 'undefined' && studioVideoEngineRunning
		&& typeof studioVideoEngineStop === 'function' && typeof studioVideoEngineStart === 'function') {
		studioVideoEngineStop();
		studioVideoEngineStart();
	}
}

// A tile press makes that camera the program. A running engine switches to it
// in place when it is already the preview (so the chosen Cut/Fade/Wipe is what
// the person sees); any other camera is installed by a re-plan. Without an
// engine the fallback overlay shows it and the next Start uses the camera source.
function studioVideoCameraChooseProgram(ch) {
	var n = parseInt(ch, 10);
	var running = (typeof studioVideoEngineRunning !== 'undefined') && studioVideoEngineRunning;
	var isPreview = running && isFinite(n) && n > 0 && n === parseInt(studioVideoDisplayed.preview, 10);
	if (isPreview) {
		var previous = parseInt(studioVideoDisplayed.program, 10);
		studioVideoCameraSet('program', n, true);
		if (isFinite(previous) && previous > 0 && previous !== n) { studioVideoCameraSet('preview', previous, true); }
		studioVideoCameraMode = true;
		var source = studioVideoCameraProgramSource();
		if (source && typeof studioVideoSwitcherSwitch === 'function') {
			return studioVideoSwitcherSwitch(source, studioVideoCameraLabel(n));
		}
		return true;
	}
	studioVideoCameraSet('program', ch);
	return !!studioVideoDisplayed.program;
}

function studioVideoCameraChoosePreview(ch) {
	var n = parseInt(ch, 10);
	if (n === parseInt(studioVideoDisplayed.preview, 10)) { studioVideoCameraSet('preview', null); }
	else { studioVideoCameraSet('preview', n); }
}

// ---- the publisher ---------------------------------------------------------
// The engine names a port per published camera in its plan/status reply. For
// each displayed channel with a port, draw the camera stream into a canvas at
// the plan's size and send one binary frame on the existing engine socket:
//   [u8 id_len][id utf8][u32 BE payload_len][tightly packed RGBA]
function studioVideoPublisherIdBytes(name) {
	if (typeof TextEncoder !== 'undefined') { return new TextEncoder().encode(name); }
	var bytes = [];
	for (var i = 0; i < name.length; i++) {
		var c = name.charCodeAt(i);
		if (c < 128) { bytes.push(c); }
		else { bytes.push(0xc0 | (c >> 6)); bytes.push(0x80 | (c & 63)); }
	}
	return new Uint8Array(bytes);
}

function studioVideoPublisherStop(name) {
	var pub = studioVideoPublishers[name];
	if (!pub) { return; }
	if (pub.timer) { clearInterval(pub.timer); }
	if (pub.video) {
		try { pub.video.pause(); } catch (e) {}
		try { pub.video.srcObject = null; } catch (e) {}
	}
	delete studioVideoPublishers[name];
}

function studioVideoPublisherStopAll() {
	$.each(studioVideoPublishers, function (name) { studioVideoPublisherStop(name); });
	studioVideoPublishers = {};
	studioVideoPublishPorts = {};
}

function studioVideoPublisherFrame(name) {
	var pub = studioVideoPublishers[name];
	if (!pub) { return; }
	var socket = studioVideoEngineSocket;
	if (!socket || socket.readyState !== 1) { studioVideoPublisherStop(name); return; }
	var video = pub.video;
	if (!video || !video.videoWidth || !video.videoHeight) { return; }
	try { pub.ctx.drawImage(video, 0, 0, pub.width, pub.height); } catch (e) { return; }
	var image;
	try { image = pub.ctx.getImageData(0, 0, pub.width, pub.height); } catch (e) { return; }
	var id = studioVideoPublisherIdBytes(name);
	var header = 1 + id.length + 4;
	var buffer = new ArrayBuffer(header + image.data.length);
	var bytes = new Uint8Array(buffer);
	bytes[0] = id.length;
	bytes.set(id, 1);
	new DataView(buffer).setUint32(1 + id.length, image.data.length);
	bytes.set(image.data, header);
	try { socket.send(buffer); } catch (e) { studioVideoPublisherStop(name); }
}

function studioVideoPublisherStart(ch, name, stream, port) {
	var size = studioVideoCameraSizes[name] || studioVideoCameraSize(ch);
	var video = document.createElement('video');
	video.muted = true;
	video.autoplay = true;
	video.playsInline = true;
	video.srcObject = stream;
	try {
		var played = video.play();
		if (played && played.catch) { played.catch(function () {}); }
	} catch (e) {}
	var canvas = document.createElement('canvas');
	canvas.width = size.width;
	canvas.height = size.height;
	var ctx = canvas.getContext('2d');
	if (!ctx) { return; }
	var pub = {
		ch: ch, name: name, stream: stream, port: port, video: video,
		canvas: canvas, ctx: ctx, width: size.width, height: size.height, timer: null
	};
	studioVideoPublishers[name] = pub;
	pub.timer = setInterval(function () { studioVideoPublisherFrame(name); }, Math.max(16, Math.round(1000 / size.fps)));
	studioVideoPublisherFrame(name);
}

// Start, keep or stop one publisher per displayed channel, following the last
// publish_ports map. A channel that is not displayed is never published.
function studioVideoPublisherSync() {
	var wanted = {};
	$.each(studioVideoDisplayedList(), function (_, ch) {
		var name = 'cam' + ch;
		var port = studioVideoPublishPorts[name];
		if (port === undefined || port === null) { return; }
		var stream = mixer[String(ch)] && mixer[String(ch)].media && mixer[String(ch)].media.in;
		if (!stream) { return; }
		wanted[name] = true;
		var pub = studioVideoPublishers[name];
		var size = studioVideoCameraSizes[name] || studioVideoCameraSize(ch);
		if (pub && pub.stream === stream && String(pub.port) === String(port)
			&& pub.width === size.width && pub.height === size.height) { return; }
		studioVideoPublisherStop(name);
		studioVideoPublisherStart(ch, name, stream, port);
	});
	$.each(studioVideoPublishers, function (name) {
		if (!wanted[name]) { studioVideoPublisherStop(name); }
	});
}

function studioVideoPublisherApply(ports) {
	studioVideoPublishPorts = (ports && typeof ports === 'object') ? ports : {};
	studioVideoPublisherSync();
}

function studioVideoSwitcherText(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function studioVideoSwitcherStatus(text) {
	var status = studioDom('#studio_video_status');
	if (status.length) { status.text(text || ''); }
}

function studioVideoSwitcherNow() {
	if (typeof performance !== 'undefined' && performance.now) { return performance.now(); }
	return Date.now();
}

// A take is server-backed when the manager can resolve it: a recorded take URL,
// an imported file link, or the serverSrc an upload sets. Anything else (a blob
// in particular) stays in this browser and cannot feed the engine.
function studioVideoSwitcherServerSrc(take) {
	if (!take) { return ''; }
	// An upload's own serverSrc is already the server's URL.
	var server = String(take.serverSrc || '');
	if (server && !/^blob:/i.test(server)) { return server; }
	var src = String(take.src || '');
	if (!src) { return ''; }
	if (/^blob:/i.test(src)) { return ''; }
	if (/^\/manager\/studio\/take_file(?:\?|$)/i.test(src)) { return src; }
	if (/^\/file_open(?:\?|$)/i.test(src)) { return src; }
	return '';
}

// Every video take in the song, in track and then timeline order. A recording
// still in progress is not a source: its file is not finished yet.
function studioVideoSwitcherVideoTakes() {
	var rows = [];
	var channels = [];
	$.each(mixer, function (ch) {
		if (/^[0-9]+$/.test(String(ch))) { channels.push(String(ch)); }
	});
	channels.sort(function (a, b) { return Number(a) - Number(b); });
	$.each(channels, function (_, ch) {
		var media = mixer[ch] && mixer[ch].media;
		if (!media || !media.out) { return; }
		var track = 'Track ' + ch;
		var input = studioDom('.studio_track_name[channel="' + ch + '"]');
		if (input.length) {
			var named = $.trim(String(input.val() || ''));
			if (named) { track = named; }
		}
		$.each(media.out, function (ir, take) {
			if (!take) { return; }
			var encoding = String(take.encoding || '');
			if (!/video/i.test(encoding) || /recording/i.test(encoding)) { return; }
			if (String(take.status || '') === 'recording') { return; }
			rows.push({
				ch: Number(ch),
				index: Number(ir),
				take: take,
				track: track,
				name: (typeof studioMediaTakeName === 'function')
					? studioMediaTakeName(ch, take, ir)
					: ('Take ' + (Number(ir) + 1)),
				src: studioVideoSwitcherServerSrc(take),
				// A bounced take keeps its board in its own pixels; the source
				// and its plan must say so.
				video_printed: !!(take && take.video_printed)
			});
		});
	});
	rows.sort(function (a, b) { return (a.ch - b.ch) || (a.index - b.index); });
	// A take the engine recorded during a preview is not in the song yet, but it
	// is a server file the engine can play now, so it joins the list last as a
	// Recording row. One still being written is not a source.
	if (typeof studioVideoEngineRecordings !== 'undefined' && studioVideoEngineRecordings) {
		$.each(studioVideoEngineRecordings, function (_, recording) {
			if (!recording) { return; }
			if (String(recording.status || '') === 'recording') { return; }
			var recordingSrc = studioVideoSwitcherServerSrc(recording);
			if (!recordingSrc) { return; }
			rows.push({
				ch: 0,
				index: 0,
				take: recording,
				track: 'Recording',
				name: String(recording.name || 'Video take'),
				src: recordingSrc
			});
		});
	}
	return rows;
}

// Rebuild the take half of the source list. Test pattern and Music are stable
// markup; only the song's takes are replaced.
function studioVideoSwitcherRender() {
	var list = studioDom('#studio_video_take_sources');
	if (!list.length) { return; }
	list.empty();
	// The selected program camera is a source too, so the list can take it back
	// after a Test/Music/take choice.
	var program = parseInt(studioVideoDisplayed.program, 10);
	if (isFinite(program) && program > 0) {
		var camera = $('<button type="button" class="studio_video_source studio_video_source_camera hover"></button>');
		camera.attr({
			'data-video-kind': 'camera',
			'data-video-channel': program,
			'data-video-label': studioVideoCameraLabel(program),
			'aria-pressed': 'false'
		});
		$('<span class="studio_video_source_track"></span>')
			.text(studioVideoSwitcherText('Camera')).appendTo(camera);
		$('<span class="studio_video_source_name"></span>')
			.text(studioVideoCameraLabel(program)).appendTo(camera);
		list.append(camera);
	}
	// The preview camera is a switch target too: choosing it blends the two
	// cameras with the chosen Cut/Fade/Wipe, then the old program becomes the
	// preview so both stay published.
	var preview = parseInt(studioVideoDisplayed.preview, 10);
	if (isFinite(preview) && preview > 0 && preview !== program) {
		var pv = $('<button type="button" class="studio_video_source studio_video_source_camera studio_video_source_preview hover"></button>');
		pv.attr({
			'data-video-kind': 'camera',
			'data-video-channel': preview,
			'data-video-preview': '1',
			'data-video-label': studioVideoCameraLabel(preview),
			'aria-pressed': 'false'
		});
		$('<span class="studio_video_source_track"></span>')
			.text(studioVideoSwitcherText('Preview')).appendTo(pv);
		$('<span class="studio_video_source_name"></span>')
			.text(studioVideoCameraLabel(preview)).appendTo(pv);
		list.append(pv);
	}
	// Native engine cameras, when the engine listed them. They are program
	// sources of their own and never open the browser camera path.
	if (typeof studioVideoEngineCameras !== 'undefined' && studioVideoEngineCameras) {
		$.each(studioVideoEngineCameras, function (_, cam) {
			if (!cam || !cam.path) { return; }
			var label = studioVideoEngineCameraLabel(cam);
			var chosen = (typeof studioVideoEngineCameraDevice !== 'undefined')
				&& studioVideoEngineCameraDevice === String(cam.path);
			var engineCamera = $('<button type="button" class="studio_video_source studio_video_source_camera studio_video_source_engine_camera hover"></button>');
			engineCamera.attr({
				'data-video-kind': 'engine_camera',
				'data-video-device': cam.path,
				'data-video-label': studioVideoSwitcherText('Camera') + ' · ' + label,
				'aria-pressed': chosen ? 'true' : 'false'
			});
			if (chosen) { engineCamera.addClass('studio_video_source_selected'); }
			$('<span class="studio_video_source_track"></span>')
				.text(studioVideoSwitcherText('Camera')).appendTo(engineCamera);
			$('<span class="studio_video_source_name"></span>')
				.text(label).appendTo(engineCamera);
			list.append(engineCamera);
		});
	}
	var rows = studioVideoSwitcherVideoTakes();
	if (!rows.length) {
		$('<span class="studio_video_sources_empty"></span>')
			.text(studioVideoSwitcherText('No video takes in this song.'))
			.appendTo(list);
		return;
	}
	$.each(rows, function (_, row) {
		var button = $('<button type="button" class="studio_video_source studio_video_source_take hover"></button>');
		button.attr({
			'data-video-kind': 'take',
			'data-video-channel': row.ch || '',
			'data-video-src': row.src || String((row.take && (row.take.src || row.take.serverSrc)) || ''),
			'data-video-label': row.track + ' · ' + row.name,
			'data-video-selectable': row.src ? '1' : '0',
			'data-video-printed': row.video_printed ? '1' : '0',
			'aria-pressed': 'false'
		});
		if (!row.src) { button.addClass('studio_video_source_off'); }
		$('<span class="studio_video_source_track"></span>').text(row.track).appendTo(button);
		$('<span class="studio_video_source_name"></span>').text(row.name).appendTo(button);
		list.append(button);
	});
}

function studioVideoSwitcherCapture() {
	if (typeof studioVideoEngineRunning === 'undefined' || !studioVideoEngineRunning) { return null; }
	var canvas = studioEl('studio_video_engine');
	if (!canvas || !canvas.width || !canvas.height) { return null; }
	var copy = document.createElement('canvas');
	copy.width = canvas.width;
	copy.height = canvas.height;
	var ctx = copy.getContext('2d');
	if (!ctx) { return null; }
	try { ctx.drawImage(canvas, 0, 0); } catch (e) { return null; }
	return copy;
}

// Put the last good frame back when the new source never starts. The failure
// sentence is already in the status line, put there by the engine part.
function studioVideoSwitcherRestore(hold) {
	studioVideoTransition = null;
	if (!hold) { return; }
	var canvas = studioEl('studio_video_engine');
	if (!canvas) { return; }
	var ctx = canvas.getContext('2d');
	if (!ctx) { return; }
	try { ctx.drawImage(hold, 0, 0, canvas.width, canvas.height); } catch (e) {}
	$(canvas).css('display', '');
}

function studioVideoSwitcherDuration() {
	var value = parseFloat(studioDom('#studio_video_switch_duration').val());
	if (!isFinite(value) || value <= 0) { value = 0.5; }
	return Math.max(0.1, Math.min(5, value));
}

// The wipe's edge comes from the switcher's own controls when the panel offers
// them, and from the FX rack's wipe controls the FX part already builds
// otherwise. A page with neither still gets the engine's own defaults.
function studioVideoSwitcherWipe(kind, fallback) {
	var own = studioDom('#studio_video_switch_' + kind).val();
	if (own !== undefined && own !== null && String(own).length) { return String(own); }
	var fx = studioDom('#studio_video_fx_wipe_' + kind).val();
	if (fx !== undefined && fx !== null && String(fx).length) { return String(fx); }
	return fallback;
}

// The transition the engine should run, built from the Cut/Fade/Wipe and
// Duration controls. The engine keeps the plan's effects and timeline across
// it, so only the program source changes.
function studioVideoSwitcherTransition() {
	var mode = (studioVideoSwitchMode === 'fade' || studioVideoSwitchMode === 'wipe' || studioVideoSwitchMode === 'blend')
		? studioVideoSwitchMode : 'cut';
	var duration = studioVideoSwitcherDuration();
	var transition = {
		kind: mode,
		duration_ms: Math.round(duration * 1000)
	};
	if (mode === 'wipe') {
		transition.direction = studioVideoSwitcherWipe('direction', 'left');
		transition.feather = parseInt(studioVideoSwitcherWipe('feather', '0'), 10) || 0;
	}
	if (mode === 'blend') {
		transition.mode = String(studioDom('#studio_video_blend_mode').val() || 'multiply');
	}
	return transition;
}

// The older path: drop the preview, plan the chosen source, start it, and draw
// the transition here in this window. Used for a first start and whenever the
// engine cannot take a switch.
function studioVideoSwitcherFallback(source, transition, hold, label) {
	// The old preview goes first, so the engine never holds two sockets.
	if (typeof studioVideoEngineStop === 'function') { studioVideoEngineStop(); }
	var started = studioVideoEngineStart(source, {
		fail: function () { studioVideoSwitcherRestore(hold); }
	});
	if (!started) {
		studioVideoSwitcherRestore(hold);
		return false;
	}
	// A fade, wipe or blend with no previous frame is just a cut.
	var mode = transition && transition.kind;
	if ((mode === 'fade' || mode === 'wipe' || mode === 'blend') && hold) {
		studioVideoTransition = {
			mode: mode,
			blend: transition && transition.mode,
			old: hold,
			duration: studioVideoSwitcherDuration(),
			start: studioVideoSwitcherNow()
		};
	}
	else { studioVideoTransition = null; }
	studioVideoSwitcherStatus(label || '');
	return true;
}

function studioVideoSwitcherSwitch(source, label) {
	if (typeof studioVideoEngineStart !== 'function') { return false; }
	var transition = studioVideoSwitcherTransition();
	var hold = studioVideoSwitcherCapture();
	// A running preview takes the new source through the engine's mixer: the
	// socket, canvas and plan FX stay put, and the transition runs on the
	// server. A refused switch (or no engine) hands the work to the fallback.
	if (typeof studioVideoEngineRunning !== 'undefined' && studioVideoEngineRunning
		&& typeof studioVideoEngineSwitch === 'function') {
		var queued = studioVideoEngineSwitch(source, transition, {
			ok: function () {
				studioVideoTransition = null;
				studioVideoSwitcherStatus(label || '');
			},
			fail: function () {
				studioVideoSwitcherFallback(source, transition, hold, label);
			}
		});
		if (queued) { return true; }
	}
	return studioVideoSwitcherFallback(source, transition, hold, label);
}

function studioVideoSwitcherChoose(button) {
	var kind = String(button.attr('data-video-kind') || '');
	var label = String(button.attr('data-video-label') || $.trim(button.text()) || '');
	studioDom('#studio_video_sources .studio_video_source')
		.removeClass('studio_video_source_selected')
		.attr('aria-pressed', 'false');
	button.addClass('studio_video_source_selected').attr('aria-pressed', 'true');
	if (kind === 'take' && button.attr('data-video-selectable') !== '1') {
		studioVideoSwitcherStatus(studioVideoSwitcherText(studioVideoSwitcherBlobText));
		return false;
	}
	var source = null;
	if (kind === 'test') { studioVideoCameraMode = false; studioVideoEngineCameraDevice = ''; source = { kind: 'test' }; }
	else if (kind === 'music') { studioVideoCameraMode = false; studioVideoEngineCameraDevice = ''; source = { kind: 'music' }; }
	else if (kind === 'take') {
		studioVideoCameraMode = false;
		studioVideoEngineCameraDevice = '';
		var src = String(button.attr('data-video-src') || '');
		if (!src) {
			studioVideoSwitcherStatus(studioVideoSwitcherText(studioVideoSwitcherBlobText));
			return false;
		}
		source = { kind: 'take', src: src };
		var takeCh = parseInt(button.attr('data-video-channel'), 10);
		if (isFinite(takeCh) && takeCh > 0) { source.ch = takeCh; }
		if (button.attr('data-video-printed') === '1') { source.video_printed = true; }
	}
	else if (kind === 'camera') {
		var camera = parseInt(button.attr('data-video-channel'), 10);
		if (!isFinite(camera) || camera <= 0) { return false; }
		// Both planned cameras already carry a board and a publish port, so the
		// switch can blend them in place. The old program becomes the preview, so
		// the pair stays published and a switch back is one press away.
		var previous = parseInt(studioVideoDisplayed.program, 10);
		studioVideoEngineCameraDevice = '';
		studioVideoCameraSet('program', camera, true);
		if (isFinite(previous) && previous > 0 && previous !== camera) {
			studioVideoCameraSet('preview', previous, true);
		}
		studioVideoCameraMode = true;
		source = studioVideoCameraProgramSource();
		if (!source) { return false; }
	}
	else if (kind === 'engine_camera') {
		var device = String(button.attr('data-video-device') || '');
		if (!device) { return false; }
		studioVideoCameraMode = false;
		studioVideoEngineCameraDevice = device;
		var engineSize = (typeof STUDIO_VIDEO_CAMERA_SIZE !== 'undefined')
			? STUDIO_VIDEO_CAMERA_SIZE : { width: 1280, height: 720, fps: 15 };
		source = {
			kind: 'camera',
			device: device,
			width: engineSize.width,
			height: engineSize.height,
			fps: engineSize.fps
		};
	}
	else { return false; }
	return studioVideoSwitcherSwitch(source, label);
}

// The engine part calls this after each new JVID frame. The outgoing frame is
// painted over the new one, fading out (Fade) or uncovering it left to right
// (Wipe), until the Duration has passed.
function studioVideoEngineTransitionFrame(ctx, width, height) {
	var transition = studioVideoTransition;
	if (!transition || !transition.old || !width || !height) { return; }
	var elapsed = studioVideoSwitcherNow() - transition.start;
	var progress = transition.duration > 0 ? elapsed / transition.duration : 1;
	if (!(progress < 1)) { studioVideoTransition = null; return; }
	if (progress < 0) { progress = 0; }
	ctx.save();
	if (transition.mode === 'fade') {
		ctx.globalAlpha = 1 - progress;
		ctx.drawImage(transition.old, 0, 0, width, height);
	}
	else if (transition.mode === 'wipe') {
		ctx.beginPath();
		ctx.rect(0, 0, Math.max(0, width * (1 - progress)), height);
		ctx.clip();
		ctx.drawImage(transition.old, 0, 0, width, height);
	}
	else if (transition.mode === 'blend') {
		// The browser fallback uses the canvas compositor; the engine uses its
		// own integer blend, so the two paths agree on the visible modes.
		var ops = {
			multiply: 'multiply',
			screen: 'screen',
			overlay: 'overlay',
			add: 'lighter',
			difference: 'difference'
		};
		ctx.globalCompositeOperation = ops[transition.blend] || 'multiply';
		ctx.globalAlpha = 1 - progress;
		ctx.drawImage(transition.old, 0, 0, width, height);
		ctx.globalCompositeOperation = 'source-over';
	}
	ctx.restore();
}

// The engine part clears the transition whenever a preview stops or a start
// fails, so a stopped switch can never paint over the next one.
function studioVideoEngineTransitionReset() {
	studioVideoTransition = null;
}

$(document).on('click', '#studio_video_switcher .studio_video_switch', function (e) {
	e.preventDefault();
	var mode = String($(this).attr('data-video-switch') || 'cut');
	studioVideoSwitchMode = (mode === 'fade' || mode === 'wipe' || mode === 'blend') ? mode : 'cut';
	studioDom('#studio_video_switcher .studio_video_switch').each(function () {
		$(this).attr('aria-pressed',
			$(this).attr('data-video-switch') === studioVideoSwitchMode ? 'true' : 'false');
	});
});

$(document).on('click', '#studio_video_sources .studio_video_source', function (e) {
	e.preventDefault();
	studioVideoSwitcherChoose($(this));
});

// A select change is an explicit source choice: it leaves camera mode, so the
// camera selection is not silently substituted for the chosen Test/Music/take.
$(document).on('change', '#studio_video_engine_source', function () {
	studioVideoCameraMode = false;
	if (typeof studioVideoEngineCameraDevice !== 'undefined') { studioVideoEngineCameraDevice = ''; }
});

// A tile press makes its camera the program; the small Preview button toggles
// that camera as the preview instead.
$(document).on('click', '#studio_video_monitors .studio_video_monitor_tile', function (e) {
	if ($(e.target).closest('.studio_video_monitor_preview').length) { return; }
	e.preventDefault();
	var ch = parseInt($(this).attr('data-video-channel'), 10);
	if (typeof studioVideoCameraEnsure === 'function') { studioVideoCameraEnsure(ch, true); }
	studioVideoCameraChooseProgram(ch);
});
$(document).on('click', '#studio_video_monitors .studio_video_monitor_preview', function (e) {
	e.preventDefault();
	e.stopPropagation();
	studioVideoCameraChoosePreview(parseInt($(this).closest('.studio_video_monitor_tile').attr('data-video-channel'), 10));
});

// The take list changes when media is imported or a take is recorded, so refresh
// it when the panel is opened and when the Media sheet is rebuilt.
$(document).on('click', '.studio_panel_task[data-panel="video"]', function () {
	if (typeof studioVideoEngineCamerasLoad === 'function') { studioVideoEngineCamerasLoad(true); }
	setTimeout(studioVideoSwitcherRender, 0);
});
$(document).on('click', '#studio_media_refresh, #studio_media_close', function () {
	setTimeout(studioVideoSwitcherRender, 0);
});

$(document).on('click', '#studio_video_bounce_cancel, #studio_selection_bounce_cancel', function (e) {
	e.preventDefault();
	if (typeof studioVideoBounceCancelRequest === 'function') { studioVideoBounceCancelRequest(); }
});

// The Video panel's Bounce door: the selected range when it has video takes,
// otherwise the selected video take. It never bounces audio tracks in a mixed
// selection; the selection bar's Bounce is the audio and combined door.
$(document).on('click', '#studio_video_bounce', function (e) {
	e.preventDefault();
	if (typeof studioVideoBounceBusy !== 'undefined' && studioVideoBounceBusy) {
		studioVideoSwitcherStatus(studioVideoSwitcherText('A video bounce is already running.'));
		return;
	}
	var sel = (typeof studioSelection !== 'undefined') ? studioSelection : null;
	if (sel && sel.channels && typeof studioVideoBounceSelection === 'function') {
		var hasVideo = Object.keys(sel.channels).some(function (ch) {
			if (!sel.channels[ch]) { return false; }
			return studioChannelTakes(ch).some(function (take) {
				return take && take.status != 'recording' && studioVideoBounceIsVideo(take)
					&& studioBounceTakeOverlaps(take, sel.start, sel.end);
			});
		});
		if (hasVideo) { studioVideoBounceSelection(sel); return; }
	}
	var selected = (typeof studioSelectedTake !== 'undefined') ? studioSelectedTake : null;
	if (selected && selected.take && typeof studioVideoBounceIsVideo === 'function' && studioVideoBounceIsVideo(selected.take)) {
		studioVideoBounceRange(selected.ch, selected.take.startTime, selected.take.startTime + (selected.take.duration || 0));
		return;
	}
	studioVideoSwitcherStatus(studioVideoSwitcherText('Select a range or a video take with video in it first.'));
});

$(function () { studioVideoSwitcherRender(); studioVideoCamerasRender(); studioVideoEngineCamerasLoad(); });

// A part loaded alone by a focused harness has no studio.js window helpers.
// Fall back to the document so one window still works; in the bundle studio.js
// defines the window-scoped versions before any part runs.
if (typeof studioDom !== 'function') { var studioDom = function (selector) { return $(selector); }; }
if (typeof studioEl !== 'function') { var studioEl = function (id) { return document.getElementById(id); }; }

// ---- video engine preview ---------------------------------------------------
// The Studio video engine renders on the server and streams its frames back over
// /manager/studio/video as binary WebSocket messages. One socket at a time: a
// sequence number guards against a second socket, a stale one, and a close that
// arrives after the user has already stopped the preview.

var studioVideoEngineSocket = null;
var studioVideoEngineSeq = 0;
var studioVideoEngineRunning = false;
// A plan is sent first; start follows only after the manager answers ok, so a
// source it cannot resolve never starts the engine on an older plan.
var studioVideoEnginePlanPending = false;
// A switch and an overlay each wait for one reply on the same socket, in send
// order. Unlike a failed start, a refused switch or overlay leaves the running
// program on air, so its handler is told instead of the preview being torn
// down. The engine answers one command at a time, so a FIFO pairs every reply
// with the request that asked for it.
var studioVideoEngineRequests = [];
// A caller may want to know that a switch failed (the switcher restores its last
// good frame); the handlers live for the one preview that installed them.
var studioVideoEngineHandlers = null;
// A record take is written by the engine itself, after its overlay stage. The
// manager reserves the file and answers with its path and the take URL; the
// preview owns the state until it stops, then the take joins the source list.
var studioVideoEngineRecording = false;
// A bounce records a short silent-free intermediate file only to mux it with
// the printed audio. While this is set the stopped file stays out of the
// source list, so the muxed take is the only take the bounce leaves behind.
var studioVideoEngineSilentRecording = false;
var studioVideoEngineRecordingPath = '';
var studioVideoEngineRecordingSrc = '';
var studioVideoEngineRecordings = [];
// Frames painted from the engine since the preview started. A bounce waits for
// this to move after a seek, so the record starts on the seeked picture instead
// of an arbitrary delay.
var studioVideoEngineFrames = 0;
// The broadcast viewer is a second, independent socket: the engine's broadcast
// sink fans the same program out to every local viewer, while this window's
// preview keeps its own connection. It never shares the preview's request FIFO.
var studioVideoBroadcastSocket = null;
var studioVideoBroadcastSeq = 0;
var studioVideoBroadcastRunning = false;
var studioVideoBroadcastFrames = 0;
var studioVideoBroadcastAttempts = 0;
var studioVideoBroadcastRetryTimer = null;
var studioVideoBroadcastUserStopped = false;
// Bounded backoff for a broadcast that closes while the preview still runs.
// A plan rebind that leaves the preview up moves the engine's sink, so the
// viewer re-dials the program route and the manager re-polls the new port.
var studioVideoBroadcastRetryDelays = [300, 600, 1200, 2400, 4000];
// The last MVID sequence this viewer decoded. The engine numbers its Motion
// JPEG frames, so an older frame (a racing decode) is dropped rather than
// painted over a newer one. Raw JVID has no such reordering guard.
var studioVideoBroadcastMjpegSeq = -1;

// The source the manager resolves before the engine sees it. Test pattern is
// the default, so the button still works on a page with no media file. A program
// camera is the source while camera mode is on; choosing Test, Music or a take
// in the source list turns that mode off.
var studioVideoEngineCameraDevice = '';
function studioVideoEngineSource() {
	if (typeof studioVideoCameraMode !== 'undefined' && studioVideoCameraMode
		&& typeof studioVideoCameraProgramSource === 'function') {
		var camera = studioVideoCameraProgramSource();
		if (camera) { return camera; }
	}
	if (studioVideoEngineCameraDevice) {
		var size = (typeof STUDIO_VIDEO_CAMERA_SIZE !== 'undefined')
			? STUDIO_VIDEO_CAMERA_SIZE : { width: 1280, height: 720, fps: 15 };
		return {
			kind: 'camera',
			device: studioVideoEngineCameraDevice,
			width: size.width,
			height: size.height,
			fps: size.fps
		};
	}
	var choice = studioDom('#studio_video_engine_source').val() || 'test';
	if (choice === 'music') { return { kind: 'music' }; }
	if (choice === 'take') {
		var take = (typeof studioSelectedTake !== 'undefined' && studioSelectedTake)
			? studioSelectedTake.take : null;
		if (!take) {
			studioVideoEngineStatus(studioVideoEngineT('Select a video take first'));
			return null;
		}
		var src = take.src || '';
		if (!src) {
			studioVideoEngineStatus(studioVideoEngineT('The selected take has no file'));
			return null;
		}
		// The manager answers a blob with this sentence; saying it here keeps the
		// socket closed, so no engine starts on a take the server cannot read.
		if (/^blob:/i.test(src)) {
			studioVideoEngineStatus(studioVideoEngineT('The take is still a browser blob; save or import it as a server file first'));
			return null;
		}
		// A take carries its channel, so the plan uses that track's board.
		var takeSource = { kind: 'take', src: src };
		if (take && take.ch) { takeSource.ch = Number(take.ch); }
		// A bounced take already carries the board in its pixels; the plan must
		// not grade it a second time.
		if (take && take.video_printed) { takeSource.video_printed = true; }
		return takeSource;
	}
	return { kind: 'test' };
}

function studioVideoEngineT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function studioVideoEngineStatus(text) {
	var status = studioDom('#studio_video_status');
	if (status.length) { status.text(text || ''); }
	var note = studioDom('#studio_monitor_note');
	if (note.length) { note.text(text || ''); }
}

function studioVideoEngineButton(running) {
	studioVideoEngineRunning = !!running;
	var button = studioDom('#studio_video_engine_toggle');
	if (!button.length) { return; }
	button.attr('aria-pressed', running ? 'true' : 'false');
	button.toggleClass('on', !!running);
}

function studioVideoEngineSend(message) {
	var socket = studioVideoEngineSocket;
	if (!socket || socket.readyState !== 1) { return false; }
	try { socket.send(JSON.stringify(message)); return true; }
	catch (e) { return false; }
}

function studioVideoEngineRequestPending(kind) {
	for (var i = 0; i < studioVideoEngineRequests.length; i++) {
		if (studioVideoEngineRequests[i].kind === kind) { return true; }
	}
	return false;
}

// Ask the running program to change source through the engine's own mixer. The
// reply arrives on this same socket as text; the handlers hear it and the
// preview keeps running either way. Returns false when there is no open socket
// (or a plan is still pending), so the switcher can fall back to stop/plan/start.
function studioVideoEngineSwitch(source, transition, handlers) {
	if (studioVideoEnginePlanPending || studioVideoEngineRequestPending('switch')) { return false; }
	var socket = studioVideoEngineSocket;
	if (!socket || socket.readyState !== 1) { return false; }
	var message = { action: 'switch', source: source };
	if (transition) { message.transition = transition; }
	if (!studioVideoEngineSend(message)) { return false; }
	studioVideoEngineRequests.push({ kind: 'switch', handlers: handlers || {} });
	return true;
}

// The overlay is a full-frame PNG the manager converts to RGBA and hands to the
// engine; an empty png clears it. It rides this same socket, and its reply is
// queued beside the switch replies so a refusal never looks like a failed start.
function studioVideoEngineOverlay(png, handlers) {
	if (studioVideoEnginePlanPending) { return false; }
	var socket = studioVideoEngineSocket;
	if (!socket || socket.readyState !== 1) { return false; }
	var message = png ? { action: 'overlay', png: png } : { action: 'overlay' };
	if (!studioVideoEngineSend(message)) { return false; }
	studioVideoEngineRequests.push({ kind: 'overlay', handlers: handlers || {} });
	return true;
}

// Change the running program's rack in place: the engine applies it live, or
// answers rebind when the output size changed and the caller must restart. It
// rides the same FIFO as a switch, so the handlers hear the one reply that
// answers it; an extra never replaces the action.
function studioVideoEngineReplan(extras, handlers) {
	if (studioVideoEnginePlanPending || studioVideoEngineRequestPending('replan')) { return false; }
	var socket = studioVideoEngineSocket;
	if (!socket || socket.readyState !== 1) { return false; }
	var message = { action: 'replan' };
	if (extras && typeof extras === 'object') {
		for (var key in extras) {
			if (Object.prototype.hasOwnProperty.call(extras, key) && key !== 'action') { message[key] = extras[key]; }
		}
	}
	if (!studioVideoEngineSend(message)) { return false; }
	studioVideoEngineRequests.push({ kind: 'replan', handlers: handlers || {} });
	return true;
}

function studioVideoEngineRecordButton(recording) {
	studioVideoEngineRecording = !!recording;
	var button = studioDom('#studio_video_record');
	if (!button.length) { return; }
	button.attr('aria-pressed', recording ? 'true' : 'false');
	button.toggleClass('on', !!recording);
}

// A take the engine writes itself, so effects, switches and the overlay are in
// the file. Its reply is paired in the same FIFO as a switch; a start also sets
// the path and take URL the manager reserved.
function studioVideoEngineRecord(on, handlers) {
	if (studioVideoEnginePlanPending) { return false; }
	var socket = studioVideoEngineSocket;
	if (!socket || socket.readyState !== 1) { return false; }
	if (!studioVideoEngineSend({ action: 'record', on: !!on })) { return false; }
	studioVideoEngineRequests.push({ kind: 'record', on: !!on, handlers: handlers || {} });
	return true;
}

// Move the running program to a source position. The manager answers with a
// plain ok/error, so it joins the same FIFO as a switch (a refusal must not be
// mistaken for a failed plan).
function studioVideoEngineSeek(seconds) {
	var at = parseFloat(seconds);
	if (!isFinite(at) || at < 0) { return false; }
	if (studioVideoEnginePlanPending) { return false; }
	var socket = studioVideoEngineSocket;
	if (!socket || socket.readyState !== 1) { return false; }
	if (!studioVideoEngineSend({ action: 'seek', seconds: at })) { return false; }
	studioVideoEngineRequests.push({ kind: 'seek', handlers: {} });
	return true;
}

// Freeze the running program on the frame it shows, or continue from it. A
// bounce pauses after the seek, arms the record, then resumes: the first
// recorded frame is the paused one, so picture and printed audio share a start.
function studioVideoEnginePause(on) {
	if (studioVideoEnginePlanPending) { return false; }
	var socket = studioVideoEngineSocket;
	if (!socket || socket.readyState !== 1) { return false; }
	var action = on ? 'pause' : 'resume';
	if (!studioVideoEngineSend({ action: action })) { return false; }
	studioVideoEngineRequests.push({ kind: action, handlers: {} });
	return true;
}

// A seek publishes a master sample so the worker can land on it; after the
// paused seek frame is taken, the bounce clears that clock so the resume paces
// in wall mode instead of holding forever at the fixed sample.
function studioVideoEngineClockClear() {
	if (studioVideoEnginePlanPending) { return false; }
	var socket = studioVideoEngineSocket;
	if (!socket || socket.readyState !== 1) { return false; }
	if (!studioVideoEngineSend({ action: 'clock' })) { return false; }
	studioVideoEngineRequests.push({ kind: 'clock', handlers: {} });
	return true;
}

// A stopped preview keeps the file the engine wrote: it is renamed into the
// source list as a saved take, once, so the person can switch to it later.
function studioVideoEngineRecordingSaved() {
	if (!studioVideoEngineRecording) { return; }
	var path = studioVideoEngineRecordingPath;
	var src = studioVideoEngineRecordingSrc;
	studioVideoEngineRecordButton(false);
	studioVideoEngineRecordingPath = '';
	studioVideoEngineRecordingSrc = '';
	if (studioVideoEngineSilentRecording) { return; }
	if (!path || !src) { return; }
	var i;
	for (i = 0; i < studioVideoEngineRecordings.length; i++) {
		if (studioVideoEngineRecordings[i].path === path) { return; }
	}
	studioVideoEngineRecordings.push({
		kind: 'take',
		track: 'Recording',
		name: path.replace(/^.*\//, ''),
		src: src,
		serverSrc: src,
		path: path,
		status: 'saved'
	});
	if (typeof studioVideoSwitcherRender === 'function') { studioVideoSwitcherRender(); }
}

function studioVideoEngineShow(show) {
	var canvas = studioDom('#studio_video_engine');
	if (canvas.length) { canvas.css('display', show ? '' : 'none'); }
}

// Stop without sending anything: the socket is gone or the user asked. The
// sequence bump makes any callback still in flight see a stale socket and leave.
function studioVideoEngineTeardown() {
	studioVideoEngineRecordingSaved();
	studioVideoEngineSocket = null;
	studioVideoEnginePlanPending = false;
	studioVideoEngineRequests = [];
	studioVideoEngineHandlers = null;
	// The preview is gone, so the viewer must not keep retrying.
	if (typeof studioVideoBroadcastStop === 'function') { studioVideoBroadcastStop(); }
	if (typeof studioVideoPublisherStopAll === 'function') { studioVideoPublisherStopAll(); }
	if (typeof studioVideoEngineOverlayReset === 'function') { studioVideoEngineOverlayReset(); }
	if (typeof studioVideoEngineTransitionReset === 'function') { studioVideoEngineTransitionReset(); }
	studioVideoEngineShow(false);
	studioVideoEngineButton(false);
	if (typeof studioVideoCameraFallback === 'function') { studioVideoCameraFallback(); }
}

// A refusal before the preview starts: close the socket without clearing the
// sentence the person needs to read.
function studioVideoEngineFail(message) {
	studioVideoEngineRecordingSaved();
	var socket = studioVideoEngineSocket;
	var handlers = studioVideoEngineHandlers;
	studioVideoEngineSeq++;
	studioVideoEngineSocket = null;
	studioVideoEnginePlanPending = false;
	studioVideoEngineRequests = [];
	studioVideoEngineHandlers = null;
	if (typeof studioVideoEngineOverlayReset === 'function') { studioVideoEngineOverlayReset(); }
	if (socket) { try { socket.close(); } catch (e) {} }
	if (typeof studioVideoEngineTransitionReset === 'function') { studioVideoEngineTransitionReset(); }
	studioVideoEngineShow(false);
	studioVideoEngineButton(false);
	if (typeof studioVideoPublisherStopAll === 'function') { studioVideoPublisherStopAll(); }
	if (typeof studioVideoCameraFallback === 'function') { studioVideoCameraFallback(); }
	studioVideoEngineStatus(message || '');
	if (handlers && typeof handlers.fail === 'function') {
		try { handlers.fail(message || ''); } catch (e) {}
	}
	return false;
}

function studioVideoEngineStart(sourceOverride, handlers) {
	if (studioVideoEngineSocket) { return true; }
	if (typeof studioVideoEngineTransitionReset === 'function') { studioVideoEngineTransitionReset(); }
	var source = sourceOverride || studioVideoEngineSource();
	if (!source) { return false; }
	studioVideoEngineHandlers = handlers || null;
	var seq = ++studioVideoEngineSeq;
	var scheme = (location.protocol === 'https:') ? 'wss://' : 'ws://';
	var socket;
	try { socket = new WebSocket(scheme + location.host + '/manager/studio/video'); }
	catch (e) {
		studioVideoEngineHandlers = null;
		studioVideoEngineStatus(studioVideoEngineT('The video engine is not available here'));
		return false;
	}
	studioVideoEngineSocket = socket;
	socket.binaryType = 'arraybuffer';

	studioVideoEngineShow(true);
	studioVideoEngineButton(true);
	studioVideoEngineFrames = 0;
	studioVideoEngineStatus('');
	// The engine paints the program itself, so any browser FX approximation on
	// the camera preview it replaces must not linger underneath it.
	if (typeof studioVideoFxBrowserClear === 'function') { studioVideoFxBrowserClear(); }
	// The engine preview and the camera fallback share the program box, so the
	// camera video steps aside while the engine paints the canvas. The monitor
	// tiles below stay visible: they are the live cameras, not the program.
	studioDom('#studio_video_monitor, #studio_video_program_camera').css('display', 'none');
	// The tiles keep their own track's browser FX even while the engine runs;
	// only the program canvas is the engine's.
	if (typeof studioVideoFxBrowserApplyAll === 'function') { studioVideoFxBrowserApplyAll(); }

	socket.onopen = function () {
		if (studioVideoEngineSeq !== seq || studioVideoEngineSocket !== socket) { return; }
		studioVideoEnginePlanPending = true;
		// The plan is the source and the reserved FX controls the next round adds;
		// an extra never replaces the action or the resolved source.
		var plan = { action: 'plan', source: source, broadcast_format: studioVideoBroadcastFormat() };
		if (typeof studioVideoEnginePlanExtras === 'function') {
			var extras = studioVideoEnginePlanExtras(source);
			if (extras && typeof extras === 'object') {
				for (var key in extras) {
					if (Object.prototype.hasOwnProperty.call(extras, key)) { plan[key] = extras[key]; }
				}
			}
		}
		if (!studioVideoEngineSend(plan)) {
			studioVideoEngineFail(studioVideoEngineT('The video engine is not available here'));
		}
	};

	socket.onmessage = function (event) {
		if (studioVideoEngineSeq !== seq || studioVideoEngineSocket !== socket) { return; }
		var data = event.data;
		if (typeof data === 'string') {
			var reply = null;
			try { reply = JSON.parse(data); } catch (e) { reply = null; }
			// The manager answers a plan (or a status) with the port it listens on
			// for each published camera. The publisher follows that map, and only
			// the displayed channels are ever started.
			if (reply && reply.publish_ports && typeof studioVideoPublisherApply === 'function') {
				studioVideoPublisherApply(reply.publish_ports);
			}
			// A switch or overlay reply answers the request just sent: ok leaves the
			// program running, a refusal leaves the old picture on air and hands the
			// caller its fallback. Neither tears down the preview.
			if (studioVideoEngineRequests.length) {
				var pendingRequest = studioVideoEngineRequests.shift();
				var pendingHandlers = pendingRequest.handlers || {};
				if (pendingRequest.kind === 'overlay') {
					if (reply && reply.ok) {
						if (typeof pendingHandlers.ok === 'function') {
							try { pendingHandlers.ok(reply); } catch (e) {}
						}
					}
					else {
						if (reply && reply.error) { console.warn('studio video: ' + reply.error); }
						var overlayWhy = (reply && reply.error)
							? studioVideoEngineT(reply.error)
							: studioVideoEngineT('The video engine refused this overlay');
						if (typeof pendingHandlers.fail === 'function') {
							try { pendingHandlers.fail(overlayWhy); } catch (e) {}
						}
					}
					return;
				}
				if (pendingRequest.kind === 'record') {
					if (reply && reply.ok) {
						if (pendingRequest.on) {
							studioVideoEngineRecordButton(true);
							studioVideoEngineRecordingPath = reply.path || '';
							studioVideoEngineRecordingSrc = reply.src || '';
							studioVideoEngineStatus(studioVideoEngineT('Recording the program to a video take'));
						}
						else {
							studioVideoEngineRecordingSaved();
							studioVideoEngineStatus(studioVideoEngineT('Recording stopped; the take is in the recording folder'));
						}
						if (typeof pendingHandlers.ok === 'function') {
							try { pendingHandlers.ok(reply); } catch (e) {}
						}
					}
					else {
						if (pendingRequest.on) { studioVideoEngineRecordButton(false); }
						if (reply && reply.error) { console.warn('studio video: ' + reply.error); }
						var recordWhy = (reply && reply.error)
							? studioVideoEngineT(reply.error)
							: studioVideoEngineT('The video engine refused to record');
						studioVideoEngineStatus(recordWhy);
						if (typeof pendingHandlers.fail === 'function') {
							try { pendingHandlers.fail(recordWhy); } catch (e) {}
						}
					}
					return;
				}
				if (reply && reply.ok) {
					if (typeof pendingHandlers.ok === 'function') {
						try { pendingHandlers.ok(reply); } catch (e) {}
					}
				}
				else {
					var switchWhy = (reply && reply.error)
						? studioVideoEngineT(reply.error)
						: studioVideoEngineT('The video engine refused this switch');
					if (reply && reply.error) { console.warn('studio video: ' + reply.error); }
					if (typeof pendingHandlers.fail === 'function') {
						try { pendingHandlers.fail(switchWhy); } catch (e) {}
					}
				}
				return;
			}
			if (!reply || !reply.ok) {
				var why = (reply && reply.error)
					? studioVideoEngineT(reply.error)
					: studioVideoEngineT('The video engine refused this preview');
				if (reply && reply.error) { console.warn('studio video: ' + reply.error); }
				studioVideoEngineFail(why);
				return;
			}
			if (studioVideoEnginePlanPending) {
				studioVideoEnginePlanPending = false;
				studioVideoEngineSend({ action: 'start' });
			}
			return;
		}
		if (data instanceof ArrayBuffer) { studioVideoEngineFrame(data); return; }
		if (typeof Blob !== 'undefined' && data instanceof Blob) {
			data.arrayBuffer().then(function (buffer) {
				if (studioVideoEngineSeq !== seq || studioVideoEngineSocket !== socket) { return; }
				studioVideoEngineFrame(buffer);
			});
		}
	};

	socket.onclose = function () {
		if (studioVideoEngineSeq !== seq) { return; }
		studioVideoEngineTeardown();
	};

	socket.onerror = function () {
		if (studioVideoEngineSeq !== seq) { return; }
		studioVideoEngineStatus(studioVideoEngineT('The video engine is not available here'));
		studioVideoEngineTeardown();
	};

	return true;
}

function studioVideoEngineStop() {
	var socket = studioVideoEngineSocket;
	// A recording take stops before the preview, while the program is still
	// running, so the engine's writer closes its file cleanly. The file is kept
	// as a saved take either way.
	if (studioVideoEngineRecording) {
		if (socket && socket.readyState === 1) {
			try { socket.send(JSON.stringify({ action: 'record', on: false })); } catch (e) {}
		}
		studioVideoEngineRecordingSaved();
	}
	// A server overlay outlives a stop, so clear it while the socket is still
	// open; the reset then drops the client flag for the next preview.
	if (typeof studioVideoEngineOverlayStop === 'function') { studioVideoEngineOverlayStop(); }
	studioVideoEngineSeq++;
	studioVideoEngineSocket = null;
	studioVideoEnginePlanPending = false;
	studioVideoEngineRequests = [];
	studioVideoEngineHandlers = null;
	// A stopped preview must not leave a viewer retrying a sink that is gone.
	if (typeof studioVideoBroadcastStop === 'function') { studioVideoBroadcastStop(); }
	if (typeof studioVideoPublisherStopAll === 'function') { studioVideoPublisherStopAll(); }
	if (typeof studioVideoEngineTransitionReset === 'function') { studioVideoEngineTransitionReset(); }
	if (socket) {
		if (socket.readyState === 1) {
			try { socket.send(JSON.stringify({ action: 'stop' })); } catch (e) {}
		}
		try { socket.close(); } catch (e) {}
	}
	studioVideoEngineShow(false);
	studioVideoEngineButton(false);
	if (typeof studioVideoCameraFallback === 'function') { studioVideoCameraFallback(); }
	studioVideoEngineStatus('');
	return true;
}

function studioVideoEngineToggle() {
	if (studioVideoEngineRunning) { return studioVideoEngineStop(); }
	return studioVideoEngineStart();
}

function studioVideoEngineRecordToggle() {
	if (!studioVideoEngineRunning) {
		studioVideoEngineStatus(studioVideoEngineT('Start the preview before recording'));
		return false;
	}
	var on = !studioVideoEngineRecording;
	if (!studioVideoEngineRecord(on, {})) {
		studioVideoEngineStatus(studioVideoEngineT('The video engine is not ready to record'));
		return false;
	}
	studioVideoEngineStatus(studioVideoEngineT(on
		? 'Arming the video take'
		: 'Stopping the video take'));
	return true;
}

// One binary frame: the 32-byte JVID header, then stride*height RGBA bytes.
// bytes 0..4 magic, 4..6 version, 6..8 flags, 8..12 width, 12..16 height,
// 16..20 stride, 20..24 sequence, 24..32 pts; pixels begin at byte 32.
function studioVideoEngineFrame(buffer) {
	if (!buffer || !(buffer instanceof ArrayBuffer)) { return; }
	if (buffer.byteLength < 32) { return; }
	var view = new DataView(buffer);
	var magic = String.fromCharCode(view.getUint8(0), view.getUint8(1), view.getUint8(2), view.getUint8(3));
	if (magic !== 'JVID') { return; }
	if (view.getUint16(4) !== 1) { return; }
	var width = view.getUint32(8);
	var height = view.getUint32(12);
	var stride = view.getUint32(16);
	if (!width || !height || stride < width * 4) { return; }
	if (buffer.byteLength < 32 + stride * height) { return; }

	studioVideoEngineFrames++;
	var canvas = studioEl('studio_video_engine');
	if (!canvas) { return; }
	if (canvas.width !== width) { canvas.width = width; }
	if (canvas.height !== height) { canvas.height = height; }
	var ctx = canvas.getContext('2d');
	if (!ctx) { return; }

	var image = ctx.createImageData(width, height);
	var source = new Uint8Array(buffer);
	var pixels = image.data;
	for (var y = 0; y < height; y++) {
		var from = 32 + y * stride;
		var to = y * width * 4;
		pixels.set(source.subarray(from, from + width * 4), to);
	}
	ctx.putImageData(image, 0, 0);
	// The switcher's client-side fade/wipe paints the outgoing frame over this
	// one; the overlay (the next round) paints on top of both.
	if (typeof studioVideoEngineTransitionFrame === 'function') {
		studioVideoEngineTransitionFrame(ctx, width, height);
	}
	if (typeof studioVideoEngineDrawOverlay === 'function') {
		studioVideoEngineDrawOverlay(ctx, width, height);
	}
}

// ---- broadcast viewer ------------------------------------------------------
// A second live view of the same program. The manager relays one loopback
// broadcast connection per viewer, so this window and any other window on the
// machine watch independently; closing one does not stop the engine or the
// preview, and this socket never touches the preview's FIFO.

// The transport the broadcast sink is asked to send. Two formats are on offer:
// JVID is the raw RGBA frame, sharper and cheaper on this machine's own
// loopback; Motion JPEG (MVID) is the proven path to remote screens, far
// smaller over the signed peer rail. The select defaults to Motion JPEG because
// remote viewers are the common case, and a missing select keeps that default.
function studioVideoBroadcastFormat() {
	var select = studioEl('studio_video_broadcast_format');
	return (select && select.value === 'jvid') ? 'jvid' : 'mjpeg';
}
function studioVideoBroadcastButton(running) {
	studioVideoBroadcastRunning = !!running;
	var button = studioDom('#studio_video_broadcast_toggle');
	if (!button.length) { return; }
	button.attr('aria-pressed', running ? 'true' : 'false');
	button.toggleClass('on', !!running);
}

function studioVideoBroadcastStatus(text) {
	var status = studioDom('#studio_video_broadcast_status');
	if (status.length) { status.text(text || ''); }
}

function studioVideoBroadcastShow(show) {
	var viewer = studioEl('studio_video_broadcast');
	if (viewer) { viewer.style.display = show ? '' : 'none'; }
}

function studioVideoBroadcastStop() {
	studioVideoBroadcastUserStopped = true;
	studioVideoBroadcastAttempts = 0;
	studioVideoBroadcastRetryClear();
	studioVideoBroadcastMjpegSeq = -1;
	studioVideoBroadcastSeq++;
	var socket = studioVideoBroadcastSocket;
	studioVideoBroadcastSocket = null;
	if (socket) { try { socket.close(); } catch (e) {} }
	studioVideoBroadcastShow(false);
	studioVideoBroadcastButton(false);
	return true;
}

// The backoff for attempt 0, 1, …; an exhausted list returns 0 so the caller
// stops instead of scheduling another socket.
function studioVideoBroadcastRetryDelay(attempt) {
	var delays = studioVideoBroadcastRetryDelays;
	if (attempt < 0) { attempt = 0; }
	if (attempt >= delays.length) { return 0; }
	return delays[attempt];
}

function studioVideoBroadcastRetryClear() {
	if (studioVideoBroadcastRetryTimer) {
		clearTimeout(studioVideoBroadcastRetryTimer);
		studioVideoBroadcastRetryTimer = null;
	}
}

// A closed or refused socket while the preview still runs: keep the viewer
// open, say so, and re-dial the program route after the next delay. The manager
// re-polls the engine's sink on every connection, so a new port needs no extra
// state here. A user stop or a stopped preview ends the loop.
function studioVideoBroadcastRetry(lastError) {
	if (studioVideoBroadcastUserStopped || !studioVideoEngineRunning) {
		studioVideoBroadcastStop();
		return false;
	}
	var delay = studioVideoBroadcastRetryDelay(studioVideoBroadcastAttempts);
	if (!delay) {
		studioVideoBroadcastStatus(studioVideoEngineT(lastError || 'The video broadcast stopped'));
		studioVideoBroadcastStop();
		return false;
	}
	studioVideoBroadcastAttempts++;
	studioVideoBroadcastStatus(studioVideoEngineT('Reconnecting the video broadcast…'));
	studioVideoBroadcastRetryTimer = setTimeout(function () {
		studioVideoBroadcastRetryTimer = null;
		studioVideoBroadcastStart({ reconnect: true });
	}, delay);
	return true;
}

// Drop this attempt's socket before scheduling the next one, so the retry never
// finds a stale socket and refuses to open a second.
function studioVideoBroadcastDrop(lastError) {
	var socket = studioVideoBroadcastSocket;
	studioVideoBroadcastSeq++;
	studioVideoBroadcastSocket = null;
	if (socket) { try { socket.close(); } catch (e) {} }
	return studioVideoBroadcastRetry(lastError);
}

function studioVideoBroadcastStart(options) {
	var reconnect = !!(options && options.reconnect);
	if (!studioVideoEngineRunning) {
		if (reconnect) { studioVideoBroadcastStop(); }
		else { studioVideoEngineStatus(studioVideoEngineT('Start the preview before watching the broadcast')); }
		return false;
	}
	if (studioVideoBroadcastSocket) { return true; }
	// Every new socket reads the sequence from its own first frame. A re-plan
	// moves the engine's sink and it starts again at zero, so a reconnect must
	// not keep the old number and drop the new stream.
	studioVideoBroadcastMjpegSeq = -1;
	if (!reconnect) {
		// A fresh user start clears the last stop and its backoff; a reconnect
		// keeps them so it is not mistaken for a new start.
		studioVideoBroadcastUserStopped = false;
		studioVideoBroadcastAttempts = 0;
		studioVideoBroadcastRetryClear();
	}
	var scheme = (location.protocol === 'https:') ? 'wss://' : 'ws://';
	var socket;
	try { socket = new WebSocket(scheme + location.host + '/manager/studio/video/program'); }
	catch (e) {
		if (reconnect) { return studioVideoBroadcastRetry('The video broadcast is not available here'); }
		studioVideoEngineStatus(studioVideoEngineT('The video broadcast is not available here'));
		return false;
	}
	var seq = ++studioVideoBroadcastSeq;
	studioVideoBroadcastSocket = socket;
	if (!reconnect) { studioVideoBroadcastFrames = 0; }
	socket.binaryType = 'arraybuffer';
	studioVideoBroadcastShow(true);
	studioVideoBroadcastButton(true);
	if (!reconnect) { studioVideoBroadcastStatus(''); }

	socket.onmessage = function (event) {
		if (studioVideoBroadcastSeq !== seq || studioVideoBroadcastSocket !== socket) { return; }
		var data = event.data;
		if (typeof data === 'string') {
			var reply = null;
			try { reply = JSON.parse(data); } catch (e) { reply = null; }
			// Only an explicit ok:0 is the relay saying the program stopped. Other
			// text frames (a peer state from the remote bridge) are not ours, so they
			// are ignored instead of closing the viewer.
			if (reply && reply.ok === 0) {
				studioVideoBroadcastDrop(reply.error || 'The video broadcast stopped');
			}
			return;
		}
		if (data instanceof ArrayBuffer) { studioVideoBroadcastFrame(data); return; }
		if (typeof Blob !== 'undefined' && data instanceof Blob) {
			data.arrayBuffer().then(function (buffer) {
				if (studioVideoBroadcastSeq !== seq || studioVideoBroadcastSocket !== socket) { return; }
				studioVideoBroadcastFrame(buffer);
			});
		}
	};

	socket.onclose = function () {
		if (studioVideoBroadcastSeq !== seq || studioVideoBroadcastSocket !== socket) { return; }
		studioVideoBroadcastDrop('The video broadcast stopped');
	};
	socket.onerror = function () {
		if (studioVideoBroadcastSeq !== seq || studioVideoBroadcastSocket !== socket) { return; }
		studioVideoBroadcastDrop('The video broadcast is not available here');
	};
	return true;
}

function studioVideoBroadcastToggle() {
	if (studioVideoBroadcastRunning || studioVideoBroadcastSocket) { return studioVideoBroadcastStop(); }
	return studioVideoBroadcastStart();
}

// One binary frame from the broadcast. Two wire formats are possible, chosen
// when the preview starts: raw JVID (magic, version, width, height, stride,
// then the RGBA rows, as the preview reads it) or Motion JPEG, the proven path
// for remote screens, which reuses the Music player's MVID framing.
function studioVideoBroadcastFrame(buffer) {
	if (!buffer || !(buffer instanceof ArrayBuffer)) { return; }
	if (buffer.byteLength < 4) { return; }
	var view = new DataView(buffer);
	var magic = String.fromCharCode(view.getUint8(0), view.getUint8(1), view.getUint8(2), view.getUint8(3));
	// LE 0x4D564944 spells DIVM in byte order.
	if (magic === 'DIVM') { studioVideoBroadcastMjpegFrame(buffer, view); return; }
	if (magic !== 'JVID') { return; }
	if (buffer.byteLength < 32) { return; }
	if (view.getUint16(4) !== 1) { return; }
	var width = view.getUint32(8);
	var height = view.getUint32(12);
	var stride = view.getUint32(16);
	if (!width || !height || stride < width * 4) { return; }
	if (buffer.byteLength < 32 + stride * height) { return; }
	var canvas = studioEl('studio_video_broadcast_canvas');
	if (!canvas) { return; }
	if (canvas.width !== width) { canvas.width = width; }
	if (canvas.height !== height) { canvas.height = height; }
	var ctx = canvas.getContext('2d');
	if (!ctx) { return; }
	var image = ctx.createImageData(width, height);
	var source = new Uint8Array(buffer);
	var pixels = image.data;
	for (var y = 0; y < height; y++) {
		var from = 32 + y * stride;
		var to = y * width * 4;
		pixels.set(source.subarray(from, from + width * 4), to);
	}
	ctx.putImageData(image, 0, 0);
	studioVideoBroadcastFrames++;
	// A painted frame means the socket is live again: forget the backoff and
	// clear the reconnect sentence.
	studioVideoBroadcastAttempts = 0;
	studioVideoBroadcastRetryClear();
	studioVideoBroadcastStatus('');
}

// A Motion JPEG frame: a 16-byte little-endian MVID header (magic, f64 media
// seconds, u32 sequence) then one JPEG at byte 16. The image is decoded off the
// socket and painted only if this viewer is still the live one, so a slow
// decode can never paint over a reconnect.
function studioVideoBroadcastMjpegFrame(buffer, view) {
	if (buffer.byteLength < 17) { return; }
	view.getFloat64(4, true);
	var seq = view.getUint32(12, true);
	if (seq <= studioVideoBroadcastMjpegSeq) { return; }
	studioVideoBroadcastMjpegSeq = seq;
	var canvas = studioEl('studio_video_broadcast_canvas');
	if (!canvas) { return; }
	var token = studioVideoBroadcastSeq;
	var blob = new Blob([new Uint8Array(buffer, 16)], { type: 'image/jpeg' });
	var painted = function (source, width, height) {
		if (studioVideoBroadcastSeq !== token || !studioVideoBroadcastRunning) {
			if (typeof source.close === 'function') { try { source.close(); } catch (e) {} }
			return;
		}
		if (canvas.width !== width) { canvas.width = width; }
		if (canvas.height !== height) { canvas.height = height; }
		var ctx = canvas.getContext('2d');
		if (!ctx) { return; }
		ctx.drawImage(source, 0, 0);
		if (typeof source.close === 'function') { try { source.close(); } catch (e) {} }
		studioVideoBroadcastFrames++;
		studioVideoBroadcastAttempts = 0;
		studioVideoBroadcastRetryClear();
		studioVideoBroadcastStatus('');
	};
	if (typeof createImageBitmap === 'function') {
		createImageBitmap(blob).then(function (bitmap) {
			painted(bitmap, bitmap.width, bitmap.height);
		}).catch(function () {});
		return;
	}
	var url = URL.createObjectURL(blob);
	var image = new Image();
	image.onload = function () {
		painted(image, image.naturalWidth, image.naturalHeight);
		URL.revokeObjectURL(url);
	};
	image.onerror = function () { URL.revokeObjectURL(url); };
	image.src = url;
}

$(document).on('click', '#studio_video_broadcast_toggle', function (e) {
	e.preventDefault();
	studioVideoBroadcastToggle();
});

$(document).on('click', '#studio_video_broadcast_close', function (e) {
	e.preventDefault();
	studioVideoBroadcastStop();
});

$(document).on('click', '#studio_video_engine_toggle', function (e) {
	e.preventDefault();
	studioVideoEngineToggle();
});

$(document).on('click', '#studio_video_record', function (e) {
	e.preventDefault();
	studioVideoEngineRecordToggle();
});

// remote/01_viewer_iife.js - the viewer itself, kept as one IIFE so every
// inner name stays private to this app.
(function () {
	'use strict';

	var FRAME_MAGIC = 0x4D564944;
	var MAX_EVENTS = 300;
	var MAX_KEY_TEXT = 2000;
	var REL_CLAMP = 2000;

	var R = {
		ws: null,
		webrtc: null,
		mode: '',
		on: false,
		live: false,
		selfJti: '',
		agentJti: '',
		agent: {},
		screen: { w: 960, h: 540 },
		caps: [],
		session: '',
		revokeId: '',
		lastSeq: -1,
		drawnSeq: -1,
		lastAckSeq: -1,
		lastAckAt: 0,
		rxAt: 0,
		stale: false,
		liveStatus: '',
		queue: [],
		flushTimer: null,
		flushDelay: null,
		mods: {},
		pingTimer: null,
		ackTimer: null,
		apptApp: 'remote',
		apptUuid: ''
	};

	var canvas = null;
	var ctx = null;
	var logCount = 0;

	function T(text) { return (typeof jawnosT === 'function') ? jawnosT(text) : text; }
	function byId(id) { return document.getElementById(id); }

	function setStatus(text) {
		var el = byId('remote_status');
		if (el) { el.textContent = text || ''; }
	}

	function note(text) {
		var box = byId('remote_log');
		if (!box) { return; }
		logCount++;
		box.textContent += '[' + new Date().toLocaleTimeString() + '] ' + text + '\n';
		if (logCount > 24) {
			box.textContent = box.textContent.split('\n').slice(-18).join('\n');
			logCount = 18;
		}
		box.scrollTop = box.scrollHeight;
	}

	function setMeta(text) {
		var el = byId('remote_meta');
		if (el) { el.textContent = text || ''; }
	}

	function clipButton(id, on) {
		var el = byId(id);
		if (el) { el.disabled = !on; }
	}

	function editableInput(el, on) {
		if (el) { el.disabled = !on; }
	}

	// ------------------------------------------------------ desktop appointment

	// The running session is a regular start appointment with subtype `desktop` on
	// the app whose Connect group opened this viewer (the plain Remote screen
	// records under the app itself). It starts when the agent's contract hello
	// arrives and the same viewer closes that exact row, so the whole regular
	// start/stop logic runs; the subtype is what tells a helpdesk session apart.
	function startDeskAppointment() {
		if (R.apptUuid || !R.apptApp) { return; }
		$.post('/manager/reset', { app: R.apptApp, type: 'start', subtype: 'desktop', timestamp: Date.now() })
			.done(function (r) {
				if (!r || !r.uuid) { note(T('The desktop appointment did not start.')); return; }
				if (R.live) {
					R.apptUuid = r.uuid;
					R.apptApp = r.app || R.apptApp;
					note(T('Desktop appointment started'));
				}
				else {
					// The session ended before the House answered: close the row it
					// opened rather than leave a desktop session running.
					stopDeskUuid(r.app || R.apptApp, r.uuid, false);
				}
			})
			.fail(function () { note(T('The desktop appointment did not start.')); });
	}

	function stopDeskUuid(app, uuid, beacon) {
		if (!app || !uuid) { return; }
		var data = { app: app, type: 'stop', uuid: uuid, timestamp: Date.now() };
		if (beacon && navigator.sendBeacon) {
			try { navigator.sendBeacon('/manager/reset', new URLSearchParams(data)); return; } catch (e) {}
		}
		$.post('/manager/reset', data).fail(function () {});
	}

	function stopDeskAppointment(beacon) {
		var uuid = R.apptUuid || '';
		if (!uuid) { return; }
		R.apptUuid = '';
		stopDeskUuid(R.apptApp, uuid, beacon === true);
	}

	// ------------------------------------------------------------ transport

	function markRx() {
		R.rxAt = Date.now();
		if (R.stale && R.live) {
			R.stale = false;
			setStatus(R.liveStatus || T('Live'));
		}
	}

	function connect(url, mode) {
		tearDown(false);
		R.stale = false;
		R.liveStatus = '';
		if (!url) { setStatus(T('There is no address to connect to.')); return; }
		R.mode = mode || 'direct';
		setStatus(T('Connecting…'));
		note(T('Connecting') + ' ' + url.replace(/grant=[^&]+/, 'grant=…'));
		var ws;
		try { ws = new WebSocket(url); }
		catch (e) { setStatus(T('That address is not a WebSocket URL.')); return; }
		R.ws = ws;
		ws.binaryType = 'arraybuffer';
		ws.onopen = function () {
			setStatus(T('Connected. Waiting for the agent.'));
		};
		ws.onmessage = function (event) {
			markRx();
			onMessage(event.data);
		};
		ws.onerror = function () {
			setStatus(T('The connection failed.'));
		};
		ws.onclose = function () {
			if (R.ws !== ws) { return; }
			R.ws = null;
			R.on = false;
			R.live = false;
			stopDeskAppointment();
			stopTimers();
			clipboardReady(false);
			editableInput(byId('remote_stop'), false);
			setStatus(T('Disconnected.'));
		};
	}

	function sendJSON(msg) {
		// A production session rides the WebRTC data channel; a loopback test
		// still writes plain frames to its relay socket.
		if (R.webrtc) {
			try { return R.webrtc.send(msg); } catch (e) { return false; }
		}
		if (!R.ws || R.ws.readyState !== 1) { return false; }
		var direct = { input: 1, welcome: 1, ack: 1, stop: 1, ping: 1, pong: 1, clipboard: 1, error: 1 };
		if (R.agentJti && direct[msg.type] && msg.to === undefined) { msg.to = R.agentJti; }
		try { R.ws.send(JSON.stringify(msg)); return true; }
		catch (e) { return false; }
	}

	function sendEvents(events) {
		if (!events || !events.length) { return; }
		sendJSON({ type: 'input', events: events });
	}

	function tearDown(notify) {
		revokePass();
		stopDeskAppointment(notify === true);
		if (R.on && notify !== false) {
			// Release first, then end: the agent must let go of every key and
			// button this session holds before the channel closes.
			sendEvents([ { t: 'release' } ]);
			sendJSON({ type: 'stop' });
		}
		R.on = false;
		R.live = false;
		R.stale = false;
		R.liveStatus = '';
		R.queue = [];
		if (R.flushTimer) { clearTimeout(R.flushTimer); R.flushTimer = null; }
		R.flushDelay = null;
		R.mods = {};
		if (R.webrtc) {
			// The release and stop above already went through the data channel;
			// now end the peer connection and say bye on the room socket.
			try { R.webrtc.close(); } catch (e) {}
			R.webrtc = null;
		}
		if (R.ws) {
			try { R.ws.close(1000, 'stop'); } catch (e) {}
			R.ws = null;
		}
		stopTimers();
		clipboardReady(false);
		editableInput(byId('remote_stop'), false);
		setStatus(T('Stopped.'));
	}

	function stopTimers() {
		if (R.pingTimer) { clearInterval(R.pingTimer); R.pingTimer = null; }
		if (R.ackTimer) { clearInterval(R.ackTimer); R.ackTimer = null; }
	}

	function startTimers() {
		stopTimers();
		R.pingTimer = setInterval(function () {
			if (!R.ws && !R.webrtc) { return; }
			sendJSON({ type: 'ping', at: Date.now() });
			if (R.rxAt && Date.now() - R.rxAt > 30000) {
				R.stale = true;
				setStatus(T('The agent stopped answering.'));
			}
		}, 10000);
		R.ackTimer = setInterval(function () {
			if (R.lastSeq >= 0) { sendJSON({ type: 'ack', seq: R.lastSeq }); }
		}, 1000);
	}

	// ------------------------------------------------------------- messages

	function onMessage(data) {
		markRx();
		if (typeof data !== 'string') { drawFrame(data); return; }
		var msg;
		try { msg = JSON.parse(data); } catch (e) { return; }
		if (!msg || !msg.type) { return; }

		// A room relay may hand a peer message over in an envelope. Read the
		// sender and the inner message without assuming which shape the switch
		// uses; the protocol itself is the inner object.
		if (msg.from_jti && msg.from_jti !== R.selfJti) { R.agentJti = msg.from_jti; }
		if (msg.payload && typeof msg.payload === 'object' && msg.payload.type) { msg = msg.payload; }
		else if (msg.data && typeof msg.data === 'object' && msg.data.type) { msg = msg.data; }

		switch (msg.type) {
			case 'hello':
				if (typeof msg.version === 'number' || msg.agent) { onHello(msg); return; }
				// The switch's room hello names this socket. It is not the agent's
				// protocol hello, so it must never be answered with welcome.
				if (msg.jti) { R.selfJti = msg.jti; note(T('In the room') + ' · ' + msg.jti); }
				return;
			case 'consent':
				if (msg.state === 'pending') {
					setStatus(T('Waiting for the customer to allow…'));
					note(T('Waiting for the customer to allow'));
				}
				return;
			case 'join':
				if (msg.from_jti && msg.from_jti !== R.selfJti) {
					R.agentJti = msg.from_jti;
					note(T('Agent joined') + ' · ' + msg.from_jti);
				}
				return;
			case 'leave':
				if (msg.from_jti && msg.from_jti === R.agentJti) {
					R.agentJti = '';
					R.on = false;
					stopDeskAppointment();
					stopTimers();
					setStatus(T('The agent left.'));
				}
				return;
			case 'welcome':
				return;
			case 'ping':
				sendJSON({ type: 'pong', at: msg.at });
				return;
			case 'pong':
				return;
			case 'stop':
				tearDown(false);
				return;
			case 'error':
				note(T('Agent error') + ': ' + (msg.message || msg.code || 'error'));
				setStatus(T('The agent reported an error.'));
				return;
			case 'clipboard':
				onClipboard(msg);
				return;
			case 'geometry':
				if (msg.screen) { applyScreen(msg.screen); note(T('Screen size') + ' ' + msg.screen.w + '×' + msg.screen.h); }
				return;
			case 'stats':
				note(T('Stats') + ' ' + JSON.stringify(msg));
				return;
			default:
				return;
		}
	}

	function onHello(hello) {
		if (hello.version !== 1) {
			sendJSON({ type: 'error', code: 'version', message: 'this viewer speaks version 1' });
			note(T('The agent speaks a different protocol version.'));
			try { if (R.ws) { R.ws.close(1008, 'version'); } } catch (e) {}
			if (R.webrtc) { try { R.webrtc.close(); } catch (e) {} R.webrtc = null; }
			return;
		}
		R.agent = hello.agent || {};
		R.caps = Array.isArray(hello.caps) ? hello.caps : [];
		R.session = 'h-' + Date.now().toString(36);
		if (hello.screen) { applyScreen(hello.screen); }
		sendJSON({
			type: 'welcome',
			version: 1,
			session: R.session,
			fps: hello.fps || 15,
			quality: 75,
			clipboard: hasCap('clipboard')
		});
		R.on = true;
		R.live = true;
		startDeskAppointment();
		// The agent's contract hello arrived over the data channel, so the pass
		// has done its job. Revoke it at the switch now; the agent keeps the
		// channel after the switch closes its signaling socket.
		revokePass();
		R.rxAt = Date.now();
		startTimers();
		clipboardReady(hasCap('clipboard'));
		editableInput(byId('remote_stop'), true);
		var name = R.agent.name || T('the agent');
		var size = R.screen.w + '×' + R.screen.h;
		R.liveStatus = T('Live') + ' · ' + name + ' · ' + size;
		R.stale = false;
		setStatus(R.liveStatus);
		note(T('Session') + ' ' + R.session + ' · ' + (R.agent.os || '') + ' ' + (R.agent.arch || ''));
		var ph = byId('remote_placeholder');
		if (ph) { ph.hidden = true; }
		setMeta(name + ' · ' + size + ' · ' + R.caps.join(', '));
		if (!hasCap('clipboard')) { note(T('This agent does not offer the clipboard.')); }
	}

	function hasCap(name) { return R.caps.indexOf(name) !== -1; }

	function applyScreen(screen) {
		if (!screen || !screen.w || !screen.h) { return; }
		R.screen = { w: screen.w, h: screen.h };
		if (canvas && (canvas.width !== screen.w || canvas.height !== screen.h)) {
			canvas.width = screen.w;
			canvas.height = screen.h;
		}
	}

	// ---------------------------------------------------------------- picture

	function drawFrame(buf) {
		markRx();
		if (!buf) { return; }
		if (typeof buf !== 'object' || (typeof buf.byteLength !== 'number')) {
			if (buf && typeof buf.arrayBuffer === 'function') { buf.arrayBuffer().then(drawFrame); }
			return;
		}
		if (buf.byteLength < 16) { return; }
		var view = new DataView(buf);
		if (view.getUint32(0, true) !== FRAME_MAGIC) { return; }
		var media = view.getFloat64(4, true);
		var seq = view.getUint32(12, true);
		if (seq <= R.lastSeq) { return; }
		R.lastSeq = seq;
		var jpeg = new Uint8Array(buf, 16);
		if (jpeg.length < 3 || jpeg[0] !== 0xFF || jpeg[1] !== 0xD8 || jpeg[2] !== 0xFF) { return; }
		var blob = new Blob([ jpeg ], { type: 'image/jpeg' });
		var url = URL.createObjectURL(blob);
		var img = new Image();
		img.onload = function () {
			if (!canvas || !ctx || seq <= R.drawnSeq) { URL.revokeObjectURL(url); return; }
			R.drawnSeq = seq;
			if (canvas.width !== img.naturalWidth || canvas.height !== img.naturalHeight) {
				canvas.width = img.naturalWidth;
				canvas.height = img.naturalHeight;
			}
			ctx.drawImage(img, 0, 0);
			URL.revokeObjectURL(url);
			var ph = byId('remote_placeholder');
			if (ph) { ph.hidden = true; }
			ack(seq);
			setMeta((R.agent.name || T('Agent')) + ' · seq ' + seq + ' · ' + media.toFixed(2) + 's · ' +
				img.naturalWidth + '×' + img.naturalHeight);
		};
		img.onerror = function () { URL.revokeObjectURL(url); };
		img.src = url;
	}

	function ack(seq) {
		var now = Date.now();
		if (R.lastAckSeq === seq && now - R.lastAckAt < 1000) { return; }
		R.lastAckSeq = seq;
		R.lastAckAt = now;
		sendJSON({ type: 'ack', seq: seq });
	}

	// ----------------------------------------------------------------- input

	function clampDelta(value) {
		if (typeof value !== 'number' || !isFinite(value)) { return 0; }
		return Math.max(-REL_CLAMP, Math.min(REL_CLAMP, value));
	}

	function pushEvent(ev) {
		if (!R.on) { return; }
		var q = R.queue;
		var last = q.length ? q[q.length - 1] : null;
		if (ev.t === 'move' && last && last.t === 'move') {
			q[q.length - 1] = ev;
		}
		else if (ev.t === 'move_rel' && last && last.t === 'move_rel') {
			last.dx = clampDelta((last.dx || 0) + (ev.dx || 0));
			last.dy = clampDelta((last.dy || 0) + (ev.dy || 0));
		}
		else if (ev.t === 'type' && last && last.t === 'type') {
			last.s = (last.s + ev.s).slice(-MAX_KEY_TEXT);
		}
		else {
			q.push(ev);
			if (q.length > MAX_EVENTS) { q.splice(0, q.length - MAX_EVENTS); }
		}
		scheduleFlush((ev.t === 'move' || ev.t === 'move_rel') ? 12 : 6);
	}

	function scheduleFlush(delay) {
		if (R.flushTimer) {
			if (delay >= R.flushDelay) { return; }
			clearTimeout(R.flushTimer);
		}
		R.flushDelay = delay;
		R.flushTimer = setTimeout(function () {
			R.flushTimer = null;
			R.flushDelay = null;
			if (!R.queue.length) { return; }
			var batch = R.queue;
			R.queue = [];
			sendJSON({ type: 'input', events: batch });
		}, delay);
	}

	var KEY_NAMES = {
		Escape: 'Escape', Enter: 'Return', NumpadEnter: 'KP_Enter', Tab: 'Tab',
		Backspace: 'BackSpace', Delete: 'Delete', Insert: 'Insert',
		Home: 'Home', End: 'End', PageUp: 'Prior', PageDown: 'Next',
		ArrowUp: 'Up', ArrowDown: 'Down', ArrowLeft: 'Left', ArrowRight: 'Right',
		Space: 'space', CapsLock: 'Caps_Lock', ContextMenu: 'Menu',
		PrintScreen: 'Print', ScrollLock: 'Scroll_Lock', Pause: 'Pause',
		NumLock: 'Num_Lock',
		Minus: 'minus', Equal: 'equal', BracketLeft: 'bracketleft',
		BracketRight: 'bracketright', Backslash: 'backslash',
		Semicolon: 'semicolon', Quote: 'apostrophe', Backquote: 'grave',
		Comma: 'comma', Period: 'period', Slash: 'slash',
		IntlBackslash: 'backslash', IntlRo: 'Romaji', IntlYen: 'yen',
		NumpadAdd: 'KP_Add', NumpadSubtract: 'KP_Subtract',
		NumpadMultiply: 'KP_Multiply', NumpadDivide: 'KP_Divide',
		NumpadDecimal: 'KP_Decimal'
	};

	var MODIFIER_KEYS = {
		ShiftLeft: 'Shift_L', ShiftRight: 'Shift_R',
		ControlLeft: 'Control_L', ControlRight: 'Control_R',
		AltLeft: 'Alt_L', AltRight: 'Alt_R',
		MetaLeft: 'Super_L', MetaRight: 'Super_R'
	};

	function keyName(e) {
		if (KEY_NAMES[e.code]) { return KEY_NAMES[e.code]; }
		if (/^Key[A-Z]$/.test(e.code)) { return e.code.slice(3).toLowerCase(); }
		if (/^Digit[0-9]$/.test(e.code)) { return e.code.slice(5); }
		if (/^Numpad[0-9]$/.test(e.code)) { return 'KP_' + e.code.slice(6); }
		if (/^F(?:[1-9]|1[0-2])$/.test(e.code)) { return e.code; }
		if (e.key && e.key.length === 1 && /[A-Za-z0-9]/.test(e.key)) { return e.key.toLowerCase(); }
		return '';
	}

	function modifierKey(code) { return MODIFIER_KEYS[code] || ''; }

	function modHeld(kind) {
		if (kind === 'shift') { return !!(R.mods.Shift_L || R.mods.Shift_R); }
		if (kind === 'ctrl') { return !!(R.mods.Control_L || R.mods.Control_R); }
		if (kind === 'alt') { return !!(R.mods.Alt_L || R.mods.Alt_R); }
		if (kind === 'meta') { return !!(R.mods.Super_L || R.mods.Super_R); }
		return false;
	}

	function keySpec(e) {
		var name = keyName(e);
		if (!name) { return ''; }
		var mods = [];
		if (e.ctrlKey && !modHeld('ctrl')) { mods.push('ctrl'); }
		if (e.altKey && !modHeld('alt')) { mods.push('alt'); }
		if (e.shiftKey && !modHeld('shift')) { mods.push('shift'); }
		if (e.metaKey && !modHeld('meta')) { mods.push('super'); }
		return mods.concat([ name ]).join('+');
	}

	function typeFromKey(e) {
		if (!e.key || e.key.length !== 1) { return ''; }
		if (e.ctrlKey || e.altKey || e.metaKey) { return ''; }
		return e.key;
	}

	function normalized(e) {
		if (!canvas) { return { x: 0, y: 0 }; }
		var rect = canvas.getBoundingClientRect();
		var w = rect.width || 1;
		var h = rect.height || 1;
		var x = (e.clientX - rect.left) / w;
		var y = (e.clientY - rect.top) / h;
		return {
			x: Math.max(0, Math.min(1, x)),
			y: Math.max(0, Math.min(1, y))
		};
	}

	function onPointerMove(e) {
		if (!R.on) { return; }
		var p = normalized(e);
		pushEvent({ t: 'move', x: Math.round(p.x * 10000) / 10000, y: Math.round(p.y * 10000) / 10000 });
	}

	function pointerButton(e, down) {
		if (!R.on) { return; }
		e.preventDefault();
		e.stopPropagation();
		var b = e.button === 2 ? 'right' : (e.button === 1 ? 'middle' : 'left');
		pushEvent({ t: 'button', b: b, d: down ? 1 : 0 });
	}

	function onKeyDown(e) {
		if (!R.on) { return; }
		var mod = modifierKey(e.code);
		if (mod) {
			e.preventDefault();
			e.stopPropagation();
			if (!R.mods[mod] && !e.repeat) {
				R.mods[mod] = true;
				pushEvent({ t: 'key', k: mod, d: 1 });
			}
			return;
		}
		e.preventDefault();
		e.stopPropagation();
		var text = typeFromKey(e);
		if (text) { pushEvent({ t: 'type', s: text }); return; }
		var spec = keySpec(e);
		if (spec) { pushEvent({ t: 'key', k: spec }); }
	}

	function onKeyUp(e) {
		if (!R.on) { return; }
		var mod = modifierKey(e.code);
		if (!mod || !R.mods[mod]) { return; }
		e.preventDefault();
		e.stopPropagation();
		delete R.mods[mod];
		pushEvent({ t: 'key', k: mod, d: 0 });
	}

	function releaseHeld() {
		R.mods = {};
		if (R.on) { sendEvents([ { t: 'release' } ]); }
	}

	// -------------------------------------------------------------- clipboard

	function clipboardReady(on) {
		clipButton('remote_clip_get', on);
		clipButton('remote_clip_set', on);
		clipButton('remote_clip_paste', on);
	}

	function clipboardText(want, then) {
		if (!navigator.clipboard || !navigator.clipboard.readText) {
			note(T('This browser will not read the clipboard.'));
			return;
		}
		navigator.clipboard.readText().then(function (text) { then(text || '', want); }).catch(function () {
			note(T('This browser would not read the clipboard.'));
		});
	}

	function onClipboard(msg) {
		var box = byId('remote_clipboard');
		if (msg.kind === 'text' && typeof msg.text === 'string') {
			if (box) { box.value = msg.text; }
			note(T('Clipboard arrived') + ' · ' + msg.text.length + ' ' + T('characters'));
			return;
		}
		if (msg.kind === 'image') {
			note(T('An image is on the agent clipboard, but this viewer does not show images yet.'));
			return;
		}
		note(T('Clipboard') + ': ' + (msg.error || msg.kind || T('nothing')));
	}

	// ------------------------------------------------------------------ start

	function showPass(r) {
		var box = byId('remote_pass_box');
		if (!box) { return; }
		if (!r || (!r.agent_ws && !r.pass && !r.session && !r.invite_code)) { box.hidden = true; return; }
		byId('remote_agent_ws').value = r.agent_ws || '';
		byId('remote_pass').value = r.pass || r.session || '';
		var house = byId('remote_house_address');
		if (house) { house.value = r.house_address || ''; }
		var invite = byId('remote_invite_code');
		if (invite) { invite.value = r.invite_code || ''; }
		R.revokeId = r.revoke_id || '';
		box.hidden = false;
		var url = byId('remote_ws_url');
		var grant = byId('remote_grant');
		if (url && r.viewer_ws) { url.value = r.viewer_ws; }
		if (grant) { grant.value = r.grant || r.session || ''; }
	}

	// Spend the one-use revoke id the House kept beside the pass. The first
	// success (or the page going away) is the end of the pass's usefulness;
	// later calls are silent no-ops.
	function revokePass(beacon) {
		var id = R.revokeId;
		if (!id) { return; }
		R.revokeId = '';
		if (beacon && navigator.sendBeacon) {
			try {
				navigator.sendBeacon('/manager/remote/revoke', new URLSearchParams({ revoke_id: id }));
				return;
			} catch (e) {}
		}
		$.post('/manager/remote/revoke', { revoke_id: id }).fail(function () {});
	}

	// Read the invite code out loud one character at a time, so it can be given
	// over a phone without the customer mistaking B for 8 or O for 0. Speech is
	// best-effort: a browser without it simply says so.
	function speakInvite() {
		var el = byId('remote_invite_code');
		var code = el ? (el.value || '').replace(/\s+/g, '') : '';
		if (!code) { note(T('There is no invite code to read yet.')); return; }
		if (typeof window.speechSynthesis === 'undefined' || typeof window.SpeechSynthesisUtterance === 'undefined') {
			note(T('This browser cannot read text aloud.'));
			return;
		}
		var spelled = code.split('').join(', ');
		try {
			window.speechSynthesis.cancel();
			window.speechSynthesis.speak(new window.SpeechSynthesisUtterance(spelled));
			setStatus(T('Reading the invite code aloud.'));
		} catch (e) {
			note(T('This browser cannot read text aloud.'));
		}
	}

	function start(mode) {
		tearDown(false);
		setStatus(mode === 'switch' ? T('Minting a switch room…') : T('Opening a local test relay…'));
		var body = { mode: mode };
		// The pass lifetime is chosen on the page; the House validates it again.
		var ttl = byId('remote_pass_ttl');
		if (ttl && ttl.value) { body.pass_ttl = ttl.value; }
		$.post('/manager/remote/start', body).done(function (r) {
			if (!r || (r.error && !r.agent_ws)) {
				setStatus((r && r.error) || T('The House could not start the session.'));
				return;
			}
			showPass(r);
			if (!r.viewer_ws) {
				setStatus(r.error || T('The House could not join the room.'));
				return;
			}
			if (r.mode === 'local') {
				note(T('Local relay is a test path; both sockets must reach the same House worker. Give the agent this pass as its grant.'));
				connect(r.viewer_ws, r.mode);
				return;
			}
			// Production: the switch only rendezvous'; the desktop rides a WebRTC
			// data channel that this viewer offers (02_webrtc.js).
			if (window.jawnosRemoteWebrtc && window.jawnosRemoteWebrtc.start) {
				note(T('The switch is the rendezvous; the desktop rides a WebRTC data channel.'));
				R.webrtc = window.jawnosRemoteWebrtc.start(r, viewerApi);
			}
			else {
				note(T('The WebRTC transport is not loaded; this room is signaling only.'));
				connect(r.viewer_ws, r.mode);
			}
		}).fail(function () {
			setStatus(T('The House did not answer.'));
		});
	}

	// The page opened by a confirmed Remote access carries its room socket, grant
	// and revoke id as data attributes. Connect without asking the operator to
	// press anything: the Confirm they already pressed is the consent. A page
	// without them is the ordinary viewer and stays idle.
	function startFromPage() {
		var app = byId('remote_viewer_app');
		if (!app) { return; }
		var ws = app.getAttribute('data-remote-ws') || '';
		if (!ws) { return; }
		var grant = app.getAttribute('data-remote-grant') || '';
		R.revokeId = app.getAttribute('data-remote-revoke') || '';
		if (window.jawnosRemoteWebrtc && window.jawnosRemoteWebrtc.start) {
			note(T('The switch is the rendezvous; the desktop rides a WebRTC data channel.'));
			R.webrtc = window.jawnosRemoteWebrtc.start({ viewer_ws: ws, grant: grant, jti: '' }, viewerApi);
		}
		else {
			connect(ws + (grant && ws.indexOf('grant=') === -1 ? (ws.indexOf('?') === -1 ? '?' : '&') + 'grant=' + encodeURIComponent(grant) : ''), 'switch');
		}
	}

	// A customer-initiated help session: the customer mints a code at the customer
	// site and reads it to the operator, who types it here. The House signs the
	// redeem with its own crest and answers the same viewer socket and grant a
	// Confirm returns, so this viewer starts on it and waits for the customer's
	// agent. No House address is typed or given.
	function connectHelp() {
		var input = byId('remote_help_code');
		var status = byId('remote_help_status');
		var code = input ? (input.value || '').replace(/\s+/g, '').toUpperCase() : '';
		function say(text) { if (status) { status.textContent = text; } }
		if (!/^[A-Z0-9]{8}$/.test(code)) {
			say(T('Type the eight-character code the customer read to you.'));
			return;
		}
		say(T('Connecting…'));
		$.post('/manager/remote/help', { code: code, appt_app: R.apptApp || 'remote', timestamp: Date.now() }).done(function (r) {
			if (!r || !r.ok || !r.viewer_ws) {
				say((r && r.error) || T('The House could not connect to that code.'));
				return;
			}
			if (input) { input.value = ''; }
			if (r.app) { R.apptApp = r.app; }
			R.revokeId = r.revoke_id || '';
			var url = byId('remote_ws_url');
			var grantField = byId('remote_grant');
			if (url) { url.value = r.viewer_ws; }
			if (grantField) { grantField.value = r.grant || ''; }
			say(r.name ? (T('Connecting to') + ' ' + r.name + '…') : T('Connecting…'));
			if (window.jawnosRemoteWebrtc && window.jawnosRemoteWebrtc.start) {
				note(T('The switch is the rendezvous; the desktop rides a WebRTC data channel.'));
				R.webrtc = window.jawnosRemoteWebrtc.start({ viewer_ws: r.viewer_ws, grant: r.grant || '', jti: '' }, viewerApi);
			}
			else {
				connect(r.viewer_ws + (r.grant && r.viewer_ws.indexOf('grant=') === -1 ? (r.viewer_ws.indexOf('?') === -1 ? '?' : '&') + 'grant=' + encodeURIComponent(r.grant) : ''), 'switch');
			}
		}).fail(function () { say(T('The House did not answer.')); });
	}

	function copyField(id) {
		var el = byId(id);
		if (!el) { return; }
		el.select();
		try {
			if (document.execCommand('copy')) { setStatus(T('Copied.')); return; }
		} catch (e) {}
		if (navigator.clipboard && navigator.clipboard.writeText) {
			navigator.clipboard.writeText(el.value).then(function () { setStatus(T('Copied.')); }).catch(function () {
				setStatus(T('Copy failed.'));
			});
		}
	}

	// ------------------------------------------------------------------- bind

	function bind() {
		var appEl = byId('remote_viewer_app');
		if (appEl) { R.apptApp = appEl.getAttribute('data-remote-appt') || R.apptApp; }
		canvas = byId('remote_canvas');
		if (!canvas) { return; }
		ctx = canvas.getContext('2d');
		if (ctx) { ctx.fillStyle = '#000'; ctx.fillRect(0, 0, canvas.width, canvas.height); }

		byId('remote_start_switch').addEventListener('click', function () { start('switch'); });
		byId('remote_start_local').addEventListener('click', function () { start('local'); });
		byId('remote_stop').addEventListener('click', function () { tearDown(true); });
		byId('remote_connect').addEventListener('click', function () {
			var url = (byId('remote_ws_url').value || '').trim();
			var grant = (byId('remote_grant').value || '').trim();
			if (!/^wss?:\/\//i.test(url)) {
				setStatus(T('Type a ws:// or wss:// address first.'));
				return;
			}
			if (grant && url.indexOf('grant=') === -1) {
				url += (url.indexOf('?') === -1 ? '?' : '&') + 'grant=' + encodeURIComponent(grant);
			}
			connect(url, 'direct');
		});
		var helpConnect = byId('remote_help_connect');
		if (helpConnect) { helpConnect.addEventListener('click', connectHelp); }
		var helpCode = byId('remote_help_code');
		if (helpCode) {
			helpCode.addEventListener('keydown', function (e) {
				if (e.key === 'Enter') { e.preventDefault(); connectHelp(); }
			});
		}
		byId('remote_copy_agent').addEventListener('click', function () { copyField('remote_agent_ws'); });
		var copyHouse = byId('remote_copy_house');
		if (copyHouse) { copyHouse.addEventListener('click', function () { copyField('remote_house_address'); }); }
		byId('remote_copy_pass').addEventListener('click', function () { copyField('remote_pass'); });
		var copyInvite = byId('remote_copy_invite');
		if (copyInvite) { copyInvite.addEventListener('click', function () { copyField('remote_invite_code'); }); }
		var speakInviteBtn = byId('remote_speak_invite');
		if (speakInviteBtn) { speakInviteBtn.addEventListener('click', speakInvite); }

		byId('remote_clip_get').addEventListener('click', function () {
			if (!hasCap('clipboard')) { note(T('This agent does not offer the clipboard.')); return; }
			sendEvents([ { t: 'clipboard_get' } ]);
		});
		byId('remote_clip_set').addEventListener('click', function () {
			if (!hasCap('clipboard')) { note(T('This agent does not offer the clipboard.')); return; }
			clipboardText('clipboard_set', function (text, kind) {
				if (!text) { note(T('This device has no text on the clipboard.')); return; }
				sendEvents([ { t: kind, kind: 'text', s: text.slice(0, 65536) } ]);
			});
		});
		byId('remote_clip_paste').addEventListener('click', function () {
			if (!hasCap('clipboard')) { note(T('This agent does not offer the clipboard.')); return; }
			clipboardText('paste', function (text, kind) {
				if (!text) { note(T('This device has no text on the clipboard.')); return; }
				sendEvents([ { t: kind, kind: 'text', s: text.slice(0, 65536) } ]);
			});
		});

		canvas.addEventListener('pointerdown', function (e) {
			canvas.focus();
			pointerButton(e, true);
		}, { passive: false });
		canvas.addEventListener('pointerup', function (e) { pointerButton(e, false); }, { passive: false });
		canvas.addEventListener('pointercancel', function (e) { pointerButton(e, false); }, { passive: false });
		canvas.addEventListener('pointermove', onPointerMove, { passive: true });
		canvas.addEventListener('contextmenu', function (e) {
			if (R.on) { e.preventDefault(); e.stopPropagation(); }
		}, { passive: false });
		canvas.addEventListener('wheel', function (e) {
			if (!R.on) { return; }
			e.preventDefault();
			var dy = e.deltaY ? (e.deltaY > 0 ? 1 : -1) : 0;
			var dx = e.deltaX ? (e.deltaX > 0 ? 1 : -1) : 0;
			if (dy || dx) { pushEvent({ t: 'wheel', dy: dy, dx: dx }); }
		}, { passive: false });
		canvas.addEventListener('keydown', onKeyDown);
		canvas.addEventListener('keyup', onKeyUp);

		window.addEventListener('blur', releaseHeld);
		document.addEventListener('visibilitychange', function () {
			if (document.hidden) { releaseHeld(); }
		});
		window.addEventListener('beforeunload', function () { tearDown(true); });
	}

	// A transport closes on its own (ICE failure, bye, the 15 s limit). Clean
	// the local view without sending anything back down a dead channel.
	function transportClosed() {
		R.on = false;
		R.live = false;
		R.stale = false;
		R.liveStatus = '';
		stopDeskAppointment();
		stopTimers();
		clipboardReady(false);
		editableInput(byId('remote_stop'), false);
	}

	// The seam the WebRTC part (02_webrtc.js) uses: the viewer keeps its own
	// onMessage/drawFrame and exposes them, rather than the transport re-parsing
	// the contract. state is shared so signaling can name the room and agent.
	var viewerApi = {
		deliver: function (text) { onMessage(text); },
		drawFrame: function (buf) { drawFrame(buf); },
		state: R,
		status: setStatus,
		note: note,
		T: T,
		closed: transportClosed
	};
	if (typeof window !== 'undefined') {
		window.jawnosRemoteViewer = viewerApi;
		window.addEventListener('pagehide', function () { revokePass(true); stopDeskAppointment(true); });
	}

	$(function () {
		bind();
		setStatus(T('Not connected. Start a session, or connect to a local test address.'));
		startFromPage();
	});
})();

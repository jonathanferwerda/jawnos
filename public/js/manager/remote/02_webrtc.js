// remote/02_webrtc.js - the production transport for the House viewer:
// WebRTC, bound by docs/remote-desktop-protocol.md section 10. The switch room
// socket carries signaling only (offer/answer/ice/bye); the desktop contract
// (sections 2-6) rides one reliable, ordered data channel. This part also owns
// the JRC1 chunk envelope so the viewer needs no other transport code.
//
// The codec is exposed on window.jawnosRemoteChunk (and module.exports under
// node) so t/536 can exercise it without a browser.
(function () {
	'use strict';

	// ---------------------------------------------------- JRC1 chunk envelope
	// docs/remote-desktop-protocol.md section 10.3:
	//   offset 0  4  bytes  magic "JRC1" (4A 52 43 31)
	//   offset 4  1  u8     kind: 0 JSON text, 1 picture frame
	//   offset 5  4  u32 LE msg: per sender, strictly increasing
	//   offset 9  2  u16 LE part: 0-based index
	//   offset 11 2  u16 LE parts: total, 1..1024
	//   offset 13 n  bytes  payload, 1..16384
	var MAGIC = [0x4A, 0x52, 0x43, 0x31];
	var HEADER = 13;
	var MAX_PAYLOAD = 16384;
	var MAX_PARTS = 1024;
	var KIND_JSON = 0;
	var KIND_FRAME = 1;
	var KIND_CAMERA = 2;

	var DEFAULT_ICE = [{ urls: 'stun:stun.l.google.com:19302' }];
	var CHANNEL_LABEL = 'jawnos-remote';
	var OPEN_TIMEOUT = 15000;
	// The switch drops an idle room socket after 120 s and, once the data
	// channel is open, nothing else crosses it. Browsers cannot send a
	// WebSocket protocol Ping, so the viewer's half is a relayed no-op the
	// switch accepts and the agent ignores; well inside the 120 s window.
	var KEEPALIVE_MS = 30000;

	function utf8Encode(text) {
		if (typeof TextEncoder !== 'undefined') { return new TextEncoder().encode(text); }
		var out = [];
		for (var i = 0; i < text.length; i++) {
			var c = text.charCodeAt(i);
			if (c < 0x80) { out.push(c); }
			else if (c < 0x800) { out.push(0xC0 | (c >> 6), 0x80 | (c & 0x3F)); }
			else { out.push(0xE0 | (c >> 12), 0x80 | ((c >> 6) & 0x3F), 0x80 | (c & 0x3F)); }
		}
		return new Uint8Array(out);
	}

	function utf8Decode(bytes) {
		if (typeof TextDecoder !== 'undefined') { return new TextDecoder().decode(bytes); }
		var text = '';
		for (var i = 0; i < bytes.length; i++) { text += String.fromCharCode(bytes[i]); }
		return text;
	}

	function toBytes(data) {
		if (data instanceof Uint8Array) { return data; }
		if (data instanceof ArrayBuffer) { return new Uint8Array(data); }
		if (data && typeof data.byteLength === 'number') { return new Uint8Array(data); }
		return new Uint8Array(0);
	}

	function writeHeader(out, kind, msg, part, parts) {
		out[0] = MAGIC[0]; out[1] = MAGIC[1]; out[2] = MAGIC[2]; out[3] = MAGIC[3];
		out[4] = kind & 0xFF;
		msg = msg >>> 0;
		out[5] = msg & 0xFF;
		out[6] = (msg >>> 8) & 0xFF;
		out[7] = (msg >>> 16) & 0xFF;
		out[8] = (msg >>> 24) & 0xFF;
		out[9] = part & 0xFF;
		out[10] = (part >>> 8) & 0xFF;
		out[11] = parts & 0xFF;
		out[12] = (parts >>> 8) & 0xFF;
	}

	// encode(kind, msg, bytes) -> [Uint8Array, ...]. One chunk for <= 16 KiB,
	// else the payload is split in part order. An empty payload is not a chunk.
	function encode(kind, msg, bytes) {
		var data = toBytes(bytes);
		if (kind !== KIND_JSON && kind !== KIND_FRAME && kind !== KIND_CAMERA) { throw new Error('JRC1: bad kind'); }
		if (!data.length) { throw new Error('JRC1: empty payload'); }
		var parts = Math.ceil(data.length / MAX_PAYLOAD);
		if (parts > MAX_PARTS) { throw new Error('JRC1: too many parts'); }
		var chunks = [];
		for (var part = 0; part < parts; part++) {
			var start = part * MAX_PAYLOAD;
			var end = Math.min(data.length, start + MAX_PAYLOAD);
			var chunk = new Uint8Array(HEADER + (end - start));
			writeHeader(chunk, kind, msg, part, parts);
			chunk.set(data.subarray(start, end), HEADER);
			chunks.push(chunk);
		}
		return chunks;
	}

	function encodeText(msg, text) { return encode(KIND_JSON, msg >>> 0, utf8Encode(text)); }

	// Is candidate message a newer than b, allowing the u32 wrap? Half the range
	// is the wrap window, which is right for a per-sender counter.
	function newer(a, b) {
		if ((a >>> 0) === (b >>> 0)) { return false; }
		return (((a - b) >>> 0) < 0x80000000);
	}

	// Reassembles by (kind, msg). A sender never interleaves two messages of the
	// same kind, so at most one message is pending per kind; a newer msg of that
	// kind abandons an incomplete older one.
	function Reassembler() {
		this.pending = Object.create(null); // "kind:msg" -> {kind,msg,parts,chunks,got}
		this.latest = [-1, -1];             // newest msg seen per kind
	}

	// accept(chunk) -> {kind, msg, bytes} on completion, else null. A bad chunk
	// drops the message it names, as section 10.3 requires.
	Reassembler.prototype.accept = function (data) {
		var u8 = toBytes(data);
		if (u8.length < HEADER + 1) { return null; } // too short or 0-byte payload
		if (u8[0] !== MAGIC[0] || u8[1] !== MAGIC[1] || u8[2] !== MAGIC[2] || u8[3] !== MAGIC[3]) { return null; }
		var kind = u8[4];
		if (kind !== KIND_JSON && kind !== KIND_FRAME && kind !== KIND_CAMERA) { return null; }
		var msg = ((u8[5] | (u8[6] << 8) | (u8[7] << 16) | (u8[8] << 24)) >>> 0);
		var part = u8[9] | (u8[10] << 8);
		var parts = u8[11] | (u8[12] << 8);
		var key = kind + ':' + msg;

		if (parts < 1 || parts > MAX_PARTS) { delete this.pending[key]; return null; }
		if (part >= parts) { delete this.pending[key]; return null; }
		var payload = u8.subarray(HEADER);
		if (!payload.length || payload.length > MAX_PAYLOAD) { delete this.pending[key]; return null; }

		var latest = this.latest[kind];
		if (latest !== -1 && msg !== latest && !newer(msg, latest)) { return null; } // abandoned older msg
		if (latest === -1 || newer(msg, latest)) {
			// A newer msg of this kind abandons an incomplete older one.
			for (var k in this.pending) {
				if (this.pending[k].kind === kind && this.pending[k].msg !== msg) { delete this.pending[k]; }
			}
			this.latest[kind] = msg;
		}

		var entry = this.pending[key];
		if (!entry) {
			entry = { kind: kind, msg: msg, parts: parts, chunks: new Array(parts), got: 0 };
			this.pending[key] = entry;
		} else if (entry.parts !== parts) {
			delete this.pending[key]; // a parts disagreement drops the whole message
			return null;
		}
		if (entry.chunks[part]) { return null; } // duplicate part

		var copy = new Uint8Array(payload.length);
		copy.set(payload, 0);
		entry.chunks[part] = copy;
		entry.got++;
		if (entry.got < entry.parts) { return null; }

		delete this.pending[key];
		var total = 0;
		for (var i = 0; i < entry.parts; i++) { total += entry.chunks[i].length; }
		var bytes = new Uint8Array(total);
		var offset = 0;
		for (i = 0; i < entry.parts; i++) { bytes.set(entry.chunks[i], offset); offset += entry.chunks[i].length; }
		return { kind: entry.kind, msg: entry.msg, bytes: bytes };
	};

	var codec = {
		MAGIC: MAGIC,
		HEADER: HEADER,
		MAX_PAYLOAD: MAX_PAYLOAD,
		KIND_JSON: KIND_JSON,
		KIND_FRAME: KIND_FRAME,
		KIND_CAMERA: KIND_CAMERA,
		encode: encode,
		encodeText: encodeText,
		Reassembler: Reassembler,
		utf8Encode: utf8Encode,
		utf8Decode: utf8Decode
	};
	if (typeof window !== 'undefined') { window.jawnosRemoteChunk = codec; }
	if (typeof module !== 'undefined' && module.exports) { module.exports = codec; }

	// ------------------------------------------------------------ signaling
	// One viewer-side session. The room socket speaks the *switch* envelope
	// (hello/join/answer/ice/bye/error); the agent's contract hello only ever
	// arrives on the data channel and is fed to the viewer, never the switch.
	var W = {
		active: false,
		closing: false,
		roomWs: null,
		pc: null,
		dc: null,
		api: null,
		selfJti: '',
		agentJti: '',
		iceServers: [],
		sendMsg: 0,
		rx: null,
		answered: false,
		welcomed: false,
		pendingIce: [],
		openTimer: null,
		keepalive: null
	};

	function T(text) { return (typeof jawnosT === 'function') ? jawnosT(text) : text; }

	function status(text) {
		if (W.api && typeof W.api.status === 'function') { W.api.status(text); }
	}

	function note(text) {
		if (W.api && typeof W.api.note === 'function') { W.api.note(text); }
	}

	function isOpen(dc) { return !!dc && dc.readyState === 'open'; }

	function clearTimers() {
		if (W.openTimer) { clearTimeout(W.openTimer); W.openTimer = null; }
	}

	// The room keepalive outlives the data channel's open (the channel is why
	// the socket goes quiet), so it is cleared only when the room or session ends.
	function clearKeepalive() {
		if (W.keepalive) { clearInterval(W.keepalive); W.keepalive = null; }
	}

	// The room is signaling only. Once the data channel is live the House may
	// revoke the agent pass, and the switch then closes the agent's socket and
	// broadcasts `leave`. The desktop does not need the room any more, so drop
	// this side's socket without touching the peer connection.
	function dropRoom() {
		clearKeepalive();
		var ws = W.roomWs;
		W.roomWs = null;
		if (ws) { try { ws.close(1000, 'room done'); } catch (e) {} }
	}

	// The room socket carries signaling only, so once the data channel is live
	// neither side speaks on it and the switch would close it after two idle
	// minutes. `video` with `want:'off'` is one of the six relayed kinds, names
	// no media action, and the switch accepts `on`/`off`; `to` the agent when its
	// jti is known so the frame reaches (and refreshes) that one socket.
	function roomKeepalive() {
		var envelope = { type: 'video', want: 'off' };
		if (W.agentJti) { envelope.to = W.agentJti; }
		roomSend(envelope);
	}

	function roomSend(envelope) {
		if (!W.roomWs || W.roomWs.readyState !== 1) { return false; }
		try { W.roomWs.send(JSON.stringify(envelope)); return true; }
		catch (e) { return false; }
	}

	function exactBuffer(bytes) {
		if (bytes.byteOffset === 0 && bytes.byteLength === bytes.buffer.byteLength) { return bytes.buffer; }
		return bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
	}

	function messageType(text) {
		try { var parsed = JSON.parse(text); return (parsed && parsed.type) || ''; } catch (e) { return ''; }
	}

	function closePeer() {
		clearTimers();
		if (W.dc) {
			try {
				W.dc.onopen = null; W.dc.onmessage = null; W.dc.onclose = null; W.dc.onerror = null;
				W.dc.close();
			} catch (e) {}
			W.dc = null;
		}
		if (W.pc) {
			try {
				W.pc.onicecandidate = null;
				W.pc.onconnectionstatechange = null;
				W.pc.close();
			} catch (e) {}
			W.pc = null;
		}
		W.pendingIce = [];
	}

	function shutdown() {
		if (W.closing) { return; }
		W.closing = true;
		W.active = false;
		if (W.api && W.api.state) { W.api.state.webrtc = null; }
		clearTimers();
		clearKeepalive();
		closePeer();
		if (W.roomWs) {
			try { W.roomWs.close(1000, 'close'); } catch (e) {}
			W.roomWs = null;
		}
		W.closing = false;
		if (W.api && typeof W.api.closed === 'function') { W.api.closed(); }
	}

	// Stop ends the session: bye to the agent's jti when known, close the peer
	// connection and the room socket. `silent` is the reset before a new Start.
	function stop(silent) {
		var api = W.api;
		var had = W.active;
		W.active = false;
		W.closing = true;
		clearTimers();
		clearKeepalive();
		if (!silent && W.agentJti) { roomSend({ type: 'bye', to: W.agentJti }); }
		closePeer();
		if (W.roomWs) {
			try { W.roomWs.close(1000, 'stop'); } catch (e) {}
			W.roomWs = null;
		}
		W.closing = false;
		if (had && !silent) {
			if (api && typeof api.closed === 'function') { api.closed(); }
			status(T('Stopped.'));
		}
	}

	// The viewer is always the offerer and creates the data channel (section
	// 10.2). One reliable, ordered channel: ordered true, no retransmit limits.
	function ensurePeer() {
		if (W.pc) { return W.pc; }
		if (typeof RTCPeerConnection === 'undefined') {
			// No RTC in this engine (WebKitGTK on Debian, Ladybird): the
			// video engine terminates the data channel instead. Signaling
			// above stays the room socket's; only the peer moves.
			return startEnginePeer();
		}
		var pc;
		try {
			pc = new RTCPeerConnection({ iceServers: (W.iceServers && W.iceServers.length) ? W.iceServers : DEFAULT_ICE });
		} catch (e) {
			status(T('This browser could not open a peer connection.'));
			return null;
		}
		W.pc = pc;
		var dc = pc.createDataChannel(CHANNEL_LABEL, { ordered: true });
		W.dc = dc;
		wireChannel(dc);
		pc.onicecandidate = function (event) {
			if (!event.candidate) { return; } // end-of-candidates needs no envelope
			var envelope = { type: 'ice', candidate: event.candidate.toJSON() };
			// Broadcast until the agent's jti is known; then address it.
			if (W.agentJti) { envelope.to = W.agentJti; }
			roomSend(envelope);
		};
		pc.onconnectionstatechange = function () {
			var state = pc.connectionState;
			if (state === 'failed') {
				status(T('ICE failed — the network may need a TURN server.'));
				note(T('ICE failed — no TURN.'));
				shutdown();
			} else if (state === 'disconnected') {
				status(T('The peer connection was interrupted.'));
				note(T('The peer connection was interrupted.'));
				shutdown();
			}
		};
		W.openTimer = setTimeout(function () {
			W.openTimer = null;
			if (isOpen(W.dc)) { return; }
			status(T('No data channel after 15 seconds; the network may need a TURN server.'));
			note(T('No data channel after 15 seconds.'));
			shutdown();
		}, OPEN_TIMEOUT);
		return pc;
	}

	// ---- the video-engine transport -------------------------------------
	// A stand-in peer for engines with no RTCPeerConnection. The Manager
	// route /manager/remote_engine brokers strings to the engine session
	// (jawn-video's remote feature): begin returns the SDP offer, answer
	// and trickled ICE go up, input and camera go up as logical messages,
	// and poll drains the agent's JSON events plus the newest picture.
	// Downward logical messages are re-chunked through the same JRC1
	// envelope wireChannel reassembles, so every handler below (hello
	// gate, drawFrame, deliver) is shared unchanged with the RTC path.
	function engineCall(action, body) {
		var payload = { action: action };
		if (body) {
			for (var k in body) { if (Object.prototype.hasOwnProperty.call(body, k)) { payload[k] = body[k]; } }
		}
		return fetch('/manager/remote_engine', {
			method: 'POST',
			headers: { 'Content-Type': 'application/json' },
			body: JSON.stringify(payload)
		}).then(function (r) { return r.json(); });
	}

	function bytesToB64(bytes) {
		var bin = '';
		var step = 0x8000;
		for (var i = 0; i < bytes.length; i += step) {
			bin += String.fromCharCode.apply(null, bytes.subarray(i, i + step));
		}
		return btoa(bin);
	}

	function b64ToBytes(b64) {
		var bin = atob(b64);
		var out = new Uint8Array(bin.length);
		for (var i = 0; i < bin.length; i++) { out[i] = bin.charCodeAt(i); }
		return out;
	}

	function stopEnginePoll() {
		if (W.engineTimer) { clearInterval(W.engineTimer); W.engineTimer = null; }
	}

	function startEnginePeer() {
		var outRx = new Reassembler();
		var pc = {
			localDescription: null,
			remoteDescription: null,
			signalingState: 'new',
			onicecandidate: null,
			onconnectionstatechange: null,
			_offerP: null,
			createOffer: function () {
				if (!pc._offerP) {
					pc._offerP = engineCall('begin', { ice_servers: W.iceServers || DEFAULT_ICE })
						.then(function (r) {
							if (!r || !r.ok || !r.offer) { throw new Error('engine offer refused'); }
							return { type: 'offer', sdp: r.offer };
						});
				}
				return pc._offerP;
			},
			setLocalDescription: function (desc) {
				pc.localDescription = desc;
				pc.signalingState = 'have-local-offer';
				return Promise.resolve();
			},
			setRemoteDescription: function (desc) {
				return engineCall('answer', { sdp: desc.sdp }).then(function (r) {
					if (!r || !r.ok) { throw new Error('engine answer refused'); }
					pc.remoteDescription = desc;
				});
			},
			addIceCandidate: function (candidate) {
				return engineCall('ice', { candidate: candidate }).then(function () {});
			},
			close: function () {
				stopEnginePoll();
				engineCall('close', {}).catch(function () {});
			}
		};
		pc.onicecandidate = function (event) {
			if (!event.candidate) { return; }
			roomSend({ type: 'ice', candidate: event.candidate });
		};
		var dc = {
			binaryType: '',
			readyState: 'connecting',
			onopen: null, onmessage: null, onclose: null, onerror: null,
			send: function (data) {
				// Outbound JRC1 chunks from sendObject/sendCamera land
				// here; reassemble to the logical message the engine
				// session expects, exactly once.
				var done;
				try { done = outRx.accept(data); } catch (e) { return; }
				if (!done) { return; }
				if (done.kind === KIND_JSON) {
					var msg;
					try { msg = JSON.parse(utf8Decode(done.bytes)); } catch (e) { return; }
					engineCall('input', { message: msg }).catch(function () {});
				} else if (done.kind === KIND_CAMERA) {
					engineCall('camera', { jpeg_b64: bytesToB64(toBytes(done.bytes)) })
						.catch(function () {});
				}
			},
			close: function () {
				dc.readyState = 'closed';
				pc.close();
			}
		};
		W.pc = pc;
		W.dc = dc;
		wireChannel(dc);
		W.engineMsg = 0;
		function feed(kind, bytes) {
			W.engineMsg = (W.engineMsg + 1) >>> 0;
			var chunks = encode(kind, W.engineMsg, bytes);
			for (var i = 0; i < chunks.length; i++) {
				if (dc.onmessage) { dc.onmessage({ data: chunks[i] }); }
			}
		}
		W.engineTimer = setInterval(function () {
			engineCall('poll', {}).then(function (r) {
				if (!r || !r.ok || !Array.isArray(r.events)) { return; }
				for (var i = 0; i < r.events.length; i++) {
					var ev = r.events[i];
					if (ev.type === 'open') {
						dc.readyState = 'open';
						if (dc.onopen) { dc.onopen(); }
					} else if (ev.type === 'json') {
						feed(KIND_JSON, utf8Encode(ev.text || ''));
					} else if (ev.type === 'picture' && ev.jpeg_b64) {
						feed(KIND_FRAME, b64ToBytes(ev.jpeg_b64));
					} else if (ev.type === 'candidate' && pc.onicecandidate) {
						pc.onicecandidate({ candidate: ev.candidate });
					} else if (ev.type === 'closed') {
						stopEnginePoll();
						if (dc.onclose) { dc.onclose(); }
					}
				}
			}).catch(function () {});
		}, 120);
		note(T('No WebRTC in this engine; the video engine carries the session.'));
		return pc;
	}

	function wireChannel(dc) {
		dc.binaryType = 'arraybuffer';
		dc.onopen = function () {
			clearTimers();
			W.welcomed = false;
			status(T('Data channel open. Waiting for the agent.'));
			note(T('Data channel open.'));
		};
		dc.onclose = function () {
			if (W.dc !== dc) { return; }
			W.dc = null;
			if (W.active) {
				status(T('The data channel closed.'));
				shutdown();
			}
		};
		dc.onerror = function () { status(T('The data channel reported an error.')); };
		dc.onmessage = function (event) {
			// v1 sends no bare text data-channel messages: every logical message
			// is a JRC1 chunk carrying JSON or a picture.
			if (typeof event.data === 'string') {
				note(T('Ignored a bare text message on the data channel.'));
				return;
			}
			var done;
			try { done = W.rx.accept(event.data); } catch (e) { return; }
			if (!done) { return; }
			if (done.kind === KIND_FRAME) {
				W.api.drawFrame(exactBuffer(done.bytes));
				return;
			}
			if (done.kind === KIND_CAMERA) {
				if (W.api.camera) { W.api.camera(exactBuffer(done.bytes)); }
				return;
			}
			var text = utf8Decode(done.bytes);
			var type = messageType(text);
			// The agent asks the customer to allow before it sends its contract
			// hello, so a `consent` message may arrive first. Pass it to the viewer
			// to show the wait; `welcomed` stays false until the real hello.
			if (!W.welcomed && type !== 'hello' && type !== 'consent') {
				note(T('Ignored a message before the agent said hello.'));
				return;
			}
			W.api.deliver(text);
			if (type === 'hello') { W.welcomed = true; }
		};
	}

	function offer() {
		if (!W.active) { return; }
		var pc = ensurePeer();
		if (!pc) { return; }
		// A newcomer was not there to hear an earlier broadcast. Re-send the
		// pending offer rather than create a second one (which would glare).
		if (pc.localDescription && pc.signalingState === 'have-local-offer') {
			roomSend({ type: 'offer', sdp: pc.localDescription.sdp });
			note(T('Offer broadcast to the room.'));
			return;
		}
		pc.createOffer().then(function (desc) {
			return pc.setLocalDescription(desc);
		}).then(function () {
			// Broadcast: without `to` every other socket in the room receives it,
			// so the viewer need not know the agent's jti before it speaks.
			roomSend({ type: 'offer', sdp: pc.localDescription.sdp });
			note(T('Offer broadcast to the room.'));
		}).catch(function () {
			status(T('The offer could not be made.'));
		});
	}

	function flushIce() {
		var pc = W.pc;
		if (!pc) { return Promise.resolve(); }
		var queue = W.pendingIce;
		W.pendingIce = [];
		return Promise.all(queue.map(function (candidate) {
			return pc.addIceCandidate(candidate).catch(function () {});
		}));
	}

	function onRoomHello(msg) {
		// This is the switch's room hello, not the agent's protocol hello.
		if (msg.jti) {
			W.selfJti = msg.jti;
			if (W.api && W.api.state) { W.api.state.selfJti = msg.jti; }
		}
		if (Array.isArray(msg.ice_servers) && msg.ice_servers.length) { W.iceServers = msg.ice_servers; }
		else { W.iceServers = DEFAULT_ICE.slice(); }
		var peers = typeof msg.peers === 'number' ? msg.peers : 0;
		note(T('In the room') + ' · ' + peers + ' ' + T('peers') + ' · ' + W.iceServers.length + ' ' + T('ICE servers'));
		if (peers >= 1) {
			status(T('Offering to the room…'));
			offer();
		} else {
			status(T('Waiting for the agent to join the room.'));
			note(T('Waiting for the agent to join the room.'));
		}
	}

	function onJoin(msg) {
		if (!msg.from_jti || msg.from_jti === W.selfJti) { return; }
		W.agentJti = msg.from_jti;
		if (W.api && W.api.state) { W.api.state.agentJti = msg.from_jti; }
		note(T('Agent joined') + ' · ' + msg.from_jti);
		// Our earlier offer may have been broadcast into an empty room; the
		// newcomer was not there to hear it. Offer once more now that a peer is.
		if (!W.answered && !isOpen(W.dc)) {
			status(T('Offering to the room…'));
			offer();
		}
	}

	function onAnswer(msg) {
		if (!msg.sdp) { return; }
		if (msg.from_jti && msg.from_jti !== W.selfJti) {
			W.agentJti = msg.from_jti;
			if (W.api && W.api.state) { W.api.state.agentJti = msg.from_jti; }
		}
		var pc = W.pc;
		if (!pc) { return; }
		W.answered = true;
		pc.setRemoteDescription({ type: 'answer', sdp: msg.sdp }).then(function () {
			status(T('Answer applied.'));
			note(T('Answer applied.') + (W.agentJti ? ' · ' + W.agentJti : ''));
			return flushIce();
		}).catch(function () {
			note(T('The answer could not be applied.'));
		});
	}

	function onRemoteIce(msg) {
		if (!msg.candidate || typeof msg.candidate !== 'object') { return; }
		if (msg.from_jti && msg.from_jti !== W.selfJti && !W.agentJti) {
			W.agentJti = msg.from_jti;
			if (W.api && W.api.state) { W.api.state.agentJti = msg.from_jti; }
		}
		var candidate = msg.candidate;
		// An empty candidate string is end-of-candidates: nothing to add.
		if (typeof candidate.candidate !== 'string' || candidate.candidate === '') { return; }
		var copy = { candidate: candidate.candidate };
		// A sender without an sdpMid sends null; the receiver reads it as "0".
		copy.sdpMid = (candidate.sdpMid === undefined || candidate.sdpMid === null) ? '0' : candidate.sdpMid;
		if (typeof candidate.sdpMLineIndex === 'number') { copy.sdpMLineIndex = candidate.sdpMLineIndex; }
		if (!W.pc || !W.pc.remoteDescription) { W.pendingIce.push(copy); return; }
		W.pc.addIceCandidate(copy).catch(function () {});
	}

	function onBye(msg) {
		if (msg.from_jti && msg.from_jti !== W.selfJti && !W.agentJti) {
			W.agentJti = msg.from_jti;
			if (W.api && W.api.state) { W.api.state.agentJti = msg.from_jti; }
		}
		status(T('The agent ended the session.'));
		note(T('The agent ended the session.'));
		shutdown();
	}

	function onLeave(msg) {
		if (W.agentJti && msg.from_jti === W.agentJti) {
			if (isOpen(W.dc)) {
				// The House revokes the agent pass once its hello arrives, and the
				// switch then closes the agent's signaling socket. The desktop is
				// already on the data channel, so keep it and drop the idle room.
				note(T('The agent left the room; the data channel carries the session.'));
				dropRoom();
				return;
			}
			status(T('The agent left the room.'));
			note(T('The agent left the room.'));
			shutdown();
		}
	}

	function onRoomMessage(raw) {
		var msg;
		try { msg = JSON.parse(raw); } catch (e) { return; }
		if (!msg || !msg.type) { return; }
		if (msg.type === 'hello') { onRoomHello(msg); return; }
		if (msg.type === 'join') { onJoin(msg); return; }
		if (msg.type === 'leave') { onLeave(msg); return; }
		if (msg.type === 'answer') { onAnswer(msg); return; }
		if (msg.type === 'ice') { onRemoteIce(msg); return; }
		if (msg.type === 'bye') { onBye(msg); return; }
		if (msg.type === 'error') {
			note(T('Switch') + ': ' + (msg.error || 'error'));
			status(T('The switch refused a signaling message.'));
			return;
		}
		if (msg.type === 'offer') {
			// The viewer is always the offerer (section 10.1); an offer on this
			// socket is not ours to answer.
			note(T('Ignored a signaling offer; only this viewer offers.'));
			return;
		}
		// video/broadcast belong to other apps in the room; the desktop does not.
	}

	// sendObject is the viewer's outgoing logical message: JRC1 kind 0 only.
	// Pictures travel agent -> viewer and are decoded, never sent by the viewer.
	function sendObject(obj) {
		var dc = W.dc;
		if (!isOpen(dc)) { return false; }
		var text;
		try { text = JSON.stringify(obj); } catch (e) { return false; }
		W.sendMsg = (W.sendMsg + 1) >>> 0;
		var chunks;
		try { chunks = encode(KIND_JSON, W.sendMsg, utf8Encode(text)); }
		catch (e) {
			note(T('A message was too large to send.'));
			return false;
		}
		try {
			for (var i = 0; i < chunks.length; i++) { dc.send(chunks[i]); }
			return true;
		} catch (e) {
			return false;
		}
	}

	// sendCamera sends one complete JCAM message (kind 2) to the agent.
	function sendCamera(frame) {
		var dc = W.dc;
		if (!isOpen(dc)) { return false; }
		W.sendMsg = (W.sendMsg + 1) >>> 0;
		var chunks;
		try { chunks = encode(KIND_CAMERA, W.sendMsg, frame); }
		catch (e) { return false; }
		try {
			for (var i = 0; i < chunks.length; i++) { dc.send(chunks[i]); }
			return true;
		} catch (e) {
			return false;
		}
	}

	var transport = {
		send: sendObject,
		sendCamera: sendCamera,
		close: function () { stop(); }
	};

	// start(opts, api) opens the room socket and offers. `opts` is the
	// /manager/remote/start reply (viewer_ws, jti, ...). `api` is the viewer's
	// own onMessage/drawFrame/status/note/state, so this part never reaches into
	// the other IIFE's private names.
	function start(opts, api) {
		stop(true);
		W.active = true;
		W.closing = false;
		W.api = api || {};
		W.selfJti = (opts && opts.jti) || '';
		W.agentJti = '';
		W.iceServers = [];
		W.sendMsg = 0;
		W.rx = new Reassembler();
		W.answered = false;
		W.welcomed = false;
		W.pendingIce = [];
		if (W.api.state) { W.api.state.selfJti = W.selfJti; W.api.state.agentJti = ''; }
		if (!opts || !opts.viewer_ws) {
			status(T('The House did not return a room socket address.'));
			W.active = false;
			return null;
		}
		status(T('Joining the switch room…'));
		var ws;
		try { ws = new WebSocket(opts.viewer_ws); }
		catch (e) {
			status(T('That room address is not a WebSocket URL.'));
			W.active = false;
			return null;
		}
		W.roomWs = ws;
		ws.onopen = function () {
			status(T('Room socket open. Waiting for the room hello.'));
			note(T('Room socket open.'));
			clearKeepalive();
			W.keepalive = setInterval(roomKeepalive, KEEPALIVE_MS);
		};
		ws.onmessage = function (event) {
			if (typeof event.data !== 'string') { return; }
			onRoomMessage(event.data);
		};
		ws.onerror = function () { status(T('The switch room connection failed.')); };
		ws.onclose = function () {
			if (W.roomWs !== ws) { return; }
			W.roomWs = null;
			clearKeepalive();
			if (!W.closing && W.active) {
				status(T('The switch room closed.'));
				shutdown();
			}
		};
		return transport;
	}

	if (typeof window !== 'undefined') {
		window.jawnosRemoteChunk = codec;
		window.jawnosRemoteWebrtc = { start: start, stop: function () { stop(); }, KEEPALIVE_MS: KEEPALIVE_MS };
	}
})();

/*
 * Window share, guest side.
 *
 * The host page captures one browser window and POSTs JPEG frames to
 * /manager/window_share/frame. This page is opened on another machine as
 * /manager/window_share?share=<share> with a ticket; it connects its Manager
 * socket with remote=yes and app=<share>, so the server holds it in
 * $gb::remote_ws->{$share} and relays that share's frames to it.
 *
 * Public surface: window.jawnosWindowShareViewPushed(message), called by the
 * websocket message dispatcher (public/js/manager/websocket/01_message_handler.js)
 * for every message whose type begins "window_share_":
 *   window_share_frame { share, seq, w, h, jpeg }  draw one picture
 *   window_share_watch { share, state, title, name, ... }  begin / end
 *
 * Input is sent as a small ordered batch:
 *   { t:'move', x, y }            fractions 0..1 of the picture
 *   { t:'button', b, d }          left / middle / right, down 1 / up 0
 *   { t:'wheel', dx, dy }         scroll
 *   { t:'type', s }               printable text
 *   { t:'key', key, code, d }     any other key, with KeyboardEvent fields
 *
 * The host maps the fractions back through the window's rectangle and applies
 * the events (public/js/manager/window_share_host.js).
 */
(function () {
	'use strict';

	var MAX_EVENTS = 300;
	var FLUSH_MS = 40;
	var S = {
		share: '',
		root: null,
		canvas: null,
		ctx: null,
		status: null,
		placeholder: null,
		lastSeq: 0,
		drawnSeq: 0,
		queue: [],
		flushTimer: null,
		lastPoint: null,
		ended: false,
		joinTimer: null
	};

	function byId(id) { return document.getElementById(id); }

	function setStatus(text) {
		if (S.status) { S.status.textContent = text || ''; }
	}

	function shareTitle() {
		return S.root ? (S.root.getAttribute('data-window-share-title') || '') : '';
	}

	function postWatch(state) {
		if (!S.share) { return; }
		var viewer = '';
		try { viewer = sessionStorage.getItem('browser_tab_id') || ''; } catch (e) { viewer = ''; }
		var body = { share: S.share, state: state, viewer: viewer };
		if (state === 'leave' && navigator.sendBeacon) {
			try {
				var form = new FormData();
				Object.keys(body).forEach(function (k) { form.append(k, body[k]); });
				navigator.sendBeacon('/manager/window_share/watch', form);
				return;
			}
			catch (e) { /* fall through to the ordinary POST */ }
		}
		$.post('/manager/window_share/watch', body);
	}

	function base64Bytes(b64) {
		var bin = atob(b64);
		var out = new Uint8Array(bin.length);
		for (var i = 0; i < bin.length; i++) { out[i] = bin.charCodeAt(i); }
		return out;
	}

	function drawFrame(data) {
		if (!S.canvas || !S.ctx) { return; }
		var seq = Number(data.seq);
		if (!isFinite(seq) || seq <= S.lastSeq) { return; }
		S.lastSeq = seq;
		if (typeof data.jpeg !== 'string' || !data.jpeg.length) { return; }
		var bytes;
		try { bytes = base64Bytes(data.jpeg); }
		catch (e) { return; }
		if (bytes.length < 3 || bytes[0] !== 0xFF || bytes[1] !== 0xD8 || bytes[2] !== 0xFF) { return; }
		var blob = new Blob([ bytes ], { type: 'image/jpeg' });
		var url = URL.createObjectURL(blob);
		var img = new Image();
		img.onload = function () {
			if (!S.canvas || !S.ctx || seq <= S.drawnSeq) { URL.revokeObjectURL(url); return; }
			S.drawnSeq = seq;
			if (S.canvas.width !== img.naturalWidth || S.canvas.height !== img.naturalHeight) {
				S.canvas.width = img.naturalWidth;
				S.canvas.height = img.naturalHeight;
			}
			S.ctx.drawImage(img, 0, 0);
			URL.revokeObjectURL(url);
			if (S.placeholder) { S.placeholder.hidden = true; }
			setStatus(shareTitle() + ' · seq ' + seq + ' · ' + img.naturalWidth + '×' + img.naturalHeight);
		};
		img.onerror = function () { URL.revokeObjectURL(url); };
		img.src = url;
	}

	function watchState(data) {
		if (data.state === 'begin') {
			if (data.title && S.root) { S.root.setAttribute('data-window-share-title', data.title); }
			var host = byId('window_share_host');
			if (host && data.name) { host.textContent = data.name; }
			setStatus((data.title || shareTitle()) + (data.name ? ' · ' + data.name : ''));
			return;
		}
		if (data.state === 'end') {
			S.ended = true;
			setStatus('The host stopped sharing this window.');
			if (S.placeholder) { S.placeholder.hidden = false; }
		}
	}

	// Called by the Manager websocket dispatcher for every window_share_* frame.
	window.jawnosWindowShareViewPushed = function (data) {
		if (!data || !S.share || data.share !== S.share) { return; }
		if (data.type === 'window_share_frame') { drawFrame(data); }
		else if (data.type === 'window_share_watch') { watchState(data); }
	};

	function scheduleFlush() {
		if (S.flushTimer) { return; }
		S.flushTimer = setTimeout(flushInput, FLUSH_MS);
	}

	function flushInput() {
		S.flushTimer = null;
		if (!S.share || !S.queue.length) { return; }
		var batch = S.queue;
		S.queue = [];
		$.post('/manager/window_share/input', {
			share: S.share,
			events: JSON.stringify(batch)
		});
	}

	function pushEvent(ev) {
		if (S.ended || !ev) { return; }
		var last = S.queue.length ? S.queue[S.queue.length - 1] : null;
		if (ev.t === 'move' && last && last.t === 'move') {
			S.queue[S.queue.length - 1] = ev;
		}
		else if (ev.t === 'type' && last && last.t === 'type'
			&& String(last.s || '').length + String(ev.s || '').length <= 2000) {
			last.s = String(last.s || '') + String(ev.s || '');
		}
		else if (ev.t === 'wheel' && last && last.t === 'wheel') {
			last.dx = (last.dx || 0) + (ev.dx || 0);
			last.dy = (last.dy || 0) + (ev.dy || 0);
		}
		else if (S.queue.length < MAX_EVENTS) {
			S.queue.push(ev);
		}
		scheduleFlush();
	}

	function normalized(event) {
		var rect = S.canvas.getBoundingClientRect();
		var w = rect.width || 1;
		var h = rect.height || 1;
		var x = (event.clientX - rect.left) / w;
		var y = (event.clientY - rect.top) / h;
		return {
			x: Math.max(0, Math.min(1, x)),
			y: Math.max(0, Math.min(1, y))
		};
	}

	function buttonName(event) {
		return event.button === 2 ? 'right' : (event.button === 1 ? 'middle' : 'left');
	}

	function bindInput() {
		if (!S.canvas) { return; }
		S.canvas.addEventListener('pointermove', function (e) {
			var p = normalized(e);
			S.lastPoint = p;
			pushEvent({ t: 'move', x: Math.round(p.x * 10000) / 10000, y: Math.round(p.y * 10000) / 10000 });
		});
		S.canvas.addEventListener('pointerdown', function (e) {
			e.preventDefault();
			S.canvas.focus();
			var p = normalized(e);
			S.lastPoint = p;
			pushEvent({ t: 'move', x: Math.round(p.x * 10000) / 10000, y: Math.round(p.y * 10000) / 10000 });
			pushEvent({ t: 'button', b: buttonName(e), d: 1 });
		});
		S.canvas.addEventListener('pointerup', function (e) {
			e.preventDefault();
			pushEvent({ t: 'button', b: buttonName(e), d: 0 });
		});
		S.canvas.addEventListener('pointercancel', function () {
			pushEvent({ t: 'button', b: 'left', d: 0 });
		});
		S.canvas.addEventListener('wheel', function (e) {
			e.preventDefault();
			pushEvent({ t: 'wheel', dx: e.deltaX || 0, dy: e.deltaY || 0 });
		}, { passive: false });
		S.canvas.addEventListener('keydown', function (e) {
			if (e.ctrlKey || e.altKey || e.metaKey) {
				e.preventDefault();
				pushEvent({ t: 'key', key: e.key, code: e.code, d: 1 });
				return;
			}
			if (e.key && e.key.length === 1) {
				e.preventDefault();
				pushEvent({ t: 'type', s: e.key });
				return;
			}
			e.preventDefault();
			pushEvent({ t: 'key', key: e.key, code: e.code, d: 1 });
		});
		S.canvas.addEventListener('keyup', function (e) {
			if (e.key && e.key.length === 1 && !e.ctrlKey && !e.altKey && !e.metaKey) { return; }
			e.preventDefault();
			pushEvent({ t: 'key', key: e.key, code: e.code, d: 0 });
		});
	}

	function leave() {
		if (S.ended) { return; }
		S.ended = true;
		if (S.joinTimer) { clearInterval(S.joinTimer); S.joinTimer = null; }
		postWatch('leave');
		setStatus('You left the share. The other machine keeps its window.');
		if (S.placeholder) { S.placeholder.hidden = false; }
	}

	function start() {
		S.root = byId('window_share_view');
		if (!S.root) { return; }
		S.share = S.root.getAttribute('data-window-share') || '';
		if (!S.share) { return; }
		S.canvas = byId('window_share_canvas');
		S.status = byId('window_share_status');
		S.placeholder = byId('window_share_placeholder');
		if (S.canvas && S.canvas.getContext) { S.ctx = S.canvas.getContext('2d'); }
		bindInput();
		var leaveButton = byId('window_share_leave');
		if (leaveButton) { leaveButton.addEventListener('click', leave); }
		postWatch('join');
		// A viewer can arrive before the host has announced; the host may also
		// restart its announcement. Rejoining is cheap and repairs both.
		S.joinTimer = setInterval(function () {
			if (!S.ended) { postWatch('join'); }
		}, 20000);
		window.addEventListener('pagehide', leave);
		document.addEventListener('visibilitychange', function () {
			if (document.hidden && !S.ended) { postWatch('leave'); }
			else if (!document.hidden && !S.ended) { postWatch('join'); }
		});
	}

	if (document.readyState === 'loading') {
		document.addEventListener('DOMContentLoaded', start);
	}
	else {
		start();
	}
}());

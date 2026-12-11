/*
 * Window share, host side.
 *
 * Public surface (call these from a normal Manager page):
 *
 *   jawnosWindowShareHost(winId, shareId, opts) -> shareId
 *     Capture one window with getDisplayMedia and stream it to a guest page.
 *     winId may be an element, an element id, a data-window-id, or a selector.
 *     If shareId is omitted a random, URL-safe one is minted. opts:
 *       { fps: 8, quality: 0.6, maxWidth: 1920, host: '<tab id>',
 *         onError: function (message) {} }
 *     The host tab id defaults to sessionStorage.browser_tab_id, the same id
 *     the page's own websocket registered under.
 *
 *   jawnosWindowShareStop(shareId) -> boolean
 *     Stop the capture, release the display track, remove the local indicator,
 *     and tell the guests and the server the share has ended.
 *
 *   jawnosWindowShareInvite(shareId, opts) -> Promise<string>
 *     Mint a one-use citizen ticket whose box-office redirect lands on this
 *     server's /manager/window_share?share=<share>. Resolves to the ticket URL;
 *     hand it to the guest machine (QR, copy, message).
 *
 *   jawnosWindowShareHostPushed(message)
 *     Called by the Manager websocket dispatcher for window_share_* frames.
 *     window_share_input applies the guest's pointer, wheel and key events;
 *     window_share_watch updates the local "viewers" count.
 *
 * The picture is the window's getBoundingClientRect() region of the tab
 * surface, encoded as JPEG several times a second. Choosing a whole screen in
 * the browser's picker still captures something, but the rectangle mapping is
 * exact only for the current-tab surface the call asks for.
 *
 * This file binds nothing until one of the functions is called; it is not in
 * the core bundle, so an ordinary desk pays nothing for it.
 */
(function () {
	'use strict';

	var shares = {};
	var styled = false;

	function byId(id) { return document.getElementById(id); }

	function hostTab(opts) {
		if (opts && typeof opts.host === 'string' && opts.host) { return opts.host; }
		try { return sessionStorage.getItem('browser_tab_id') || ''; } catch (e) { return ''; }
	}

	function newShareId() {
		var value = '';
		try { value = (window.crypto && crypto.randomUUID) ? crypto.randomUUID() : ''; }
		catch (e) { value = ''; }
		value = String(value || '').replace(/-/g, '');
		if (!/^[A-Za-z0-9_-]{8,64}$/.test(value)) {
			value = 'ws' + Date.now().toString(36) + Math.random().toString(36).slice(2, 12);
		}
		return value.slice(0, 64);
	}

	function findWindow(winId) {
		if (winId && winId.jquery) { winId = winId[0] || ''; }
		if (winId && winId.nodeType === 1) { return winId; }
		if (typeof winId !== 'string' || !winId) { return null; }
		var direct = byId(winId);
		if (direct) { return direct; }
		var winds = document.querySelectorAll('.wind');
		for (var i = 0; i < winds.length; i++) {
			if (winds[i].getAttribute('data-window-id') === winId) { return winds[i]; }
		}
		try { return document.querySelector(winId); }
		catch (e) { return null; }
	}

	function windowTitle(el) {
		var title = '';
		if (el) {
			var node = el.querySelector('.name_text');
			if (node) { title = node.textContent || ''; }
			if (!title) { title = el.getAttribute('title') || el.getAttribute('data-window-title') || ''; }
		}
		if (!title) { title = document.title || 'window'; }
		return String(title).trim().slice(0, 300);
	}

	function ensureStyle() {
		if (styled) { return; }
		styled = true;
		var css = ''
			+ '.jawnos_window_share_badge{position:fixed;top:8px;left:50%;transform:translateX(-50%);z-index:2147483000;'
			+ 'display:flex;gap:8px;align-items:center;padding:6px 10px;background:#1b1b1b;color:#fff;border:1px solid #cc3333;'
			+ 'border-radius:8px;font:12px system-ui,sans-serif;box-shadow:0 2px 10px rgba(0,0,0,.4);}'
			+ '.jawnos_window_share_badge button{font:inherit;padding:3px 9px;border-radius:5px;border:1px solid #cc3333;'
			+ 'background:#cc3333;color:#fff;cursor:var(--jawnos-cursor-pointer, pointer);}'
			+ '.jawnos_window_share_target{outline:2px solid #cc3333 !important;outline-offset:2px !important;}';
		var style = document.createElement('style');
		style.textContent = css;
		(document.head || document.documentElement).appendChild(style);
	}

	function badge(st) {
		ensureStyle();
		if (!st.badge) {
			st.badge = document.createElement('div');
			st.badge.className = 'jawnos_window_share_badge';
			var label = document.createElement('span');
			label.textContent = 'Sharing this window';
			st.badge.appendChild(label);
			st.watchers = document.createElement('span');
			st.badge.appendChild(st.watchers);
			var stop = document.createElement('button');
			stop.type = 'button';
			stop.textContent = 'Stop';
			stop.addEventListener('click', function () { window.jawnosWindowShareStop(st.share); });
			st.badge.appendChild(stop);
			document.body.appendChild(st.badge);
		}
		if (st.watchers) {
			st.watchers.textContent = st.viewers > 0
				? (st.viewers === 1 ? '1 viewer' : st.viewers + ' viewers')
				: 'waiting for a viewer';
		}
	}

	function postWatch(st, state) {
		var rect = st.el ? st.el.getBoundingClientRect() : { left: 0, top: 0, width: 0, height: 0 };
		$.post('/manager/window_share/watch', {
			share: st.share,
			host: st.host,
			state: state,
			window: st.el ? (st.el.getAttribute('data-window-id') || st.el.id || '') : '',
			title: st.title,
			rect: JSON.stringify({ x: rect.left, y: rect.top, w: rect.width, h: rect.height })
		});
	}

	function beginCapture(st) {
		var fps = Math.max(1, Math.min(15, Number(st.fps) || 8));
		var quality = Math.max(0.2, Math.min(0.9, Number(st.quality) || 0.6));
		var maxWidth = Math.max(160, Math.min(3840, Number(st.maxWidth) || 1920));
		var frameMs = Math.max(60, Math.round(1000 / fps));

		navigator.mediaDevices.getDisplayMedia({
			video: {
				frameRate: { ideal: fps, max: fps + 2 },
				width: { ideal: maxWidth }
			},
			audio: false,
			preferCurrentTab: true,
			selfBrowserSurface: 'include'
		}).then(function (stream) {
			st.stream = stream;
			var video = document.createElement('video');
			video.muted = true;
			video.playsInline = true;
			video.srcObject = stream;
			st.video = video;
			var canvas = document.createElement('canvas');
			st.canvas = canvas;
			st.ctx = canvas.getContext('2d');

			var track = stream.getVideoTracks()[0];
			if (track && track.addEventListener) {
				track.addEventListener('ended', function () { window.jawnosWindowShareStop(st.share); });
			}

			var ready = function () {
				if (st.started) { return; }
				st.started = true;
				st.el.classList.add('jawnos_window_share_target');
				badge(st);
				postWatch(st, 'begin');
				st.watchTimer = setInterval(function () {
					if (!st.stopped) { postWatch(st, 'begin'); }
				}, 10000);
				st.frameTimer = setInterval(function () { captureFrame(st); }, frameMs);
			};

			video.addEventListener('loadedmetadata', ready);
			video.play().catch(function () {});
			setTimeout(ready, 1200);
		}).catch(function (err) {
			delete shares[st.share];
			var message = (err && err.name === 'NotAllowedError')
				? 'Sharing was cancelled.'
				: ('The window could not be captured: ' + ((err && err.message) || err));
			if (typeof st.onError === 'function') { st.onError(message); }
			else if (window.console) { console.warn('jawnos window share: ' + message); }
		});
	}

	function captureFrame(st) {
		if (st.stopped || !st.video || !st.ctx) { return; }
		// Two frames in flight at most; a slow link drops pictures, never input.
		if (st.inflight >= 2) { return; }
		var video = st.video;
		var vw = video.videoWidth || 0;
		var vh = video.videoHeight || 0;
		if (!vw || !vh) { return; }
		var rect = st.el.getBoundingClientRect();
		if (rect.width < 4 || rect.height < 4) { return; }

		// getDisplayMedia(preferCurrentTab) captures the tab's viewport, so the
		// element's CSS rectangle maps by the viewport-to-video scale.
		var scaleX = vw / Math.max(1, window.innerWidth);
		var scaleY = vh / Math.max(1, window.innerHeight);
		var sx = Math.max(0, Math.min(vw - 1, rect.left * scaleX));
		var sy = Math.max(0, Math.min(vh - 1, rect.top * scaleY));
		var sw = Math.max(1, Math.min(vw - sx, rect.width * scaleX));
		var sh = Math.max(1, Math.min(vh - sy, rect.height * scaleY));

		var cw = Math.max(1, Math.min(3840, Math.round(rect.width)));
		var ch = Math.max(1, Math.min(2160, Math.round(rect.height)));
		if (st.canvas.width !== cw || st.canvas.height !== ch) {
			st.canvas.width = cw;
			st.canvas.height = ch;
		}
		try { st.ctx.drawImage(video, sx, sy, sw, sh, 0, 0, cw, ch); }
		catch (e) { return; }

		var data;
		try { data = st.canvas.toDataURL('image/jpeg', st.quality); }
		catch (e) { return; }
		var comma = data.indexOf(',');
		if (comma < 0) { return; }
		var jpeg = data.slice(comma + 1);
		if (!jpeg.length) { return; }

		st.seq += 1;
		st.inflight += 1;
		$.post('/manager/window_share/frame', {
			share: st.share,
			host: st.host,
			seq: st.seq,
			w: cw,
			h: ch,
			jpeg: jpeg
		}).always(function () { st.inflight = Math.max(0, st.inflight - 1); });
	}

	// ---------------------------------------------------------------- input

	function editable(el) {
		return !!(el && (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA' || el.isContentEditable));
	}

	function pointFor(st, ev) {
		var rect = st.el.getBoundingClientRect();
		var x = Math.max(0, Math.min(1, Number(ev.x) || 0));
		var y = Math.max(0, Math.min(1, Number(ev.y) || 0));
		return {
			x: rect.left + x * rect.width,
			y: rect.top + y * rect.height
		};
	}

	function targetAt(point) {
		return document.elementFromPoint(point.x, point.y) || document.body;
	}

	function firePointer(target, type, point, button, buttons) {
		var init = {
			bubbles: true,
			cancelable: true,
			clientX: point.x,
			clientY: point.y,
			button: button || 0,
			buttons: buttons || 0,
			pointerId: 1,
			pointerType: 'mouse',
			isPrimary: true
		};
		var Ctor = (window.PointerEvent && type.indexOf('pointer') === 0) ? PointerEvent : MouseEvent;
		try { target.dispatchEvent(new Ctor(type, init)); }
		catch (e) { /* a WebView without PointerEvent still gets the mouse name */ }
	}

	function mouseButton(name) {
		return name === 'right' ? 2 : (name === 'middle' ? 1 : 0);
	}

	function dispatchText(text) {
		var el = document.activeElement;
		if (!editable(el)) {
			// No field has focus: let page keyboard handlers see the characters.
			for (var i = 0; i < text.length; i++) {
				document.dispatchEvent(new KeyboardEvent('keypress', { key: text.charAt(i), bubbles: true }));
			}
			return;
		}
		el.focus();
		if (document.execCommand && document.execCommand('insertText', false, text)) { return; }
		if ('value' in el) {
			var start = el.selectionStart || 0;
			var end = el.selectionEnd || start;
			el.value = String(el.value || '').slice(0, start) + text + String(el.value || '').slice(end);
			el.selectionStart = el.selectionEnd = start + text.length;
			el.dispatchEvent(new Event('input', { bubbles: true }));
		}
	}

	function removeText(forward) {
		var el = document.activeElement;
		if (!editable(el)) { return; }
		if (document.execCommand) {
			if (document.execCommand(forward ? 'forwardDelete' : 'delete', false)) { return; }
		}
		if ('value' in el) {
			var start = el.selectionStart || 0;
			var end = el.selectionEnd || start;
			if (start === end) {
				if (forward) { end = Math.min(String(el.value).length, end + 1); }
				else { start = Math.max(0, start - 1); }
			}
			el.value = String(el.value).slice(0, start) + String(el.value).slice(end);
			el.selectionStart = el.selectionEnd = start;
			el.dispatchEvent(new Event('input', { bubbles: true }));
		}
	}

	function applyKey(ev) {
		var el = document.activeElement || document.body;
		var target = editable(el) ? el : (document.elementFromPoint(
			ev.point ? ev.point.x : 0,
			ev.point ? ev.point.y : 0
		) || document.body);
		var init = { key: ev.key || '', code: ev.code || '', bubbles: true, cancelable: true };
		target.dispatchEvent(new KeyboardEvent(ev.d ? 'keydown' : 'keyup', init));
		if (!ev.d || !editable(el)) { return; }
		if (ev.key === 'Backspace') { removeText(false); }
		else if (ev.key === 'Delete') { removeText(true); }
		else if (ev.key === 'Enter') { dispatchText('\n'); }
	}

	function applyInput(st, data) {
		if (!st || st.stopped) { return; }
		var events = Array.isArray(data.events) ? data.events : [];
		var point = st.lastPoint || null;
		for (var i = 0; i < events.length; i++) {
			var ev = events[i] || {};
			if (ev.t === 'move') {
				point = pointFor(st, ev);
				st.lastPoint = point;
				var moveTarget = targetAt(point);
				firePointer(moveTarget, 'pointermove', point, 0, point.down ? 1 : 0);
				firePointer(moveTarget, 'mousemove', point, 0, point.down ? 1 : 0);
			}
			else if (ev.t === 'button') {
				if (!point) { point = pointFor(st, { x: 0.5, y: 0.5 }); }
				point.down = ev.d ? 1 : 0;
				var button = mouseButton(ev.b);
				var btnTarget = targetAt(point);
				firePointer(btnTarget, ev.d ? 'pointerdown' : 'pointerup', point, button, ev.d ? 1 : 0);
				firePointer(btnTarget, ev.d ? 'mousedown' : 'mouseup', point, button, ev.d ? 1 : 0);
			}
			else if (ev.t === 'wheel') {
				if (!point) { point = pointFor(st, { x: 0.5, y: 0.5 }); }
				var wheelTarget = targetAt(point);
				try {
					wheelTarget.dispatchEvent(new WheelEvent('wheel', {
						bubbles: true, cancelable: true, clientX: point.x, clientY: point.y,
						deltaX: Number(ev.dx) || 0, deltaY: Number(ev.dy) || 0
					}));
				}
				catch (e) { /* ignore a WebView without WheelEvent */ }
			}
			else if (ev.t === 'type') {
				dispatchText(String(ev.s || ''));
			}
			else if (ev.t === 'key') {
				ev.point = point;
				applyKey(ev);
			}
		}
	}

	// ------------------------------------------------------------- public API

	window.jawnosWindowShareHost = function (winId, shareId, opts) {
		opts = opts || {};
		if (!navigator.mediaDevices || !navigator.mediaDevices.getDisplayMedia) {
			throw new Error('This browser cannot share a window (getDisplayMedia is missing).');
		}
		var share = (typeof shareId === 'string' && /^[A-Za-z0-9_-]{8,64}$/.test(shareId)) ? shareId : newShareId();
		if (shares[share]) { return share; }
		var el = findWindow(winId);
		if (!el) {
			throw new Error('The window to share was not found.');
		}
		var st = {
			share: share,
			host: hostTab(opts),
			el: el,
			title: opts.title || windowTitle(el),
			fps: opts.fps || 8,
			quality: opts.quality || 0.6,
			maxWidth: opts.maxWidth || 1920,
			onError: opts.onError,
			seq: 0,
			inflight: 0,
			viewers: 0,
			lastPoint: null,
			stopped: false,
			started: false
		};
		shares[share] = st;
		beginCapture(st);
		return share;
	};

	window.jawnosWindowShareStop = function (shareId) {
		var st = shares[shareId];
		if (!st) { return false; }
		st.stopped = true;
		if (st.frameTimer) { clearInterval(st.frameTimer); }
		if (st.watchTimer) { clearInterval(st.watchTimer); }
		try {
			if (st.stream) { st.stream.getTracks().forEach(function (track) { track.stop(); }); }
		}
		catch (e) { /* the track is already gone */ }
		try { postWatch(st, 'end'); } catch (e) { /* the page is leaving */ }
		if (st.badge && st.badge.parentNode) { st.badge.parentNode.removeChild(st.badge); }
		if (st.el) { st.el.classList.remove('jawnos_window_share_target'); }
		delete shares[shareId];
		return true;
	};

	window.jawnosWindowShareInvite = function (shareId, opts) {
		opts = opts || {};
		var share = (typeof shareId === 'string' && /^[A-Za-z0-9_-]{8,64}$/.test(shareId)) ? shareId : '';
		if (!share) { return Promise.reject(new Error('A share id is required.')); }
		var next = '/manager/window_share?share=' + encodeURIComponent(share);
		return new Promise(function (resolve, reject) {
			$.getJSON('/manager/qrcode_generator', {
				privilege: 'citizen',
				warranty: '-2h',
				keep_warranty: '1',
				name: opts.name || 'guest',
				next: next
			}).done(function (r) {
				if (r && r.url) {
					var st = shares[share];
					if (st) { st.invite = r.url; }
					resolve(r.url);
				}
				else { reject(new Error('The ticket desk did not return a URL.')); }
			}).fail(function () {
				reject(new Error('The ticket desk did not answer.'));
			});
		});
	};

	// The share (and its invite) a window is offering right now, for the roster a
	// guest reads. Null when this window is not beaming.
	window.jawnosWindowShareFor = function (winId) {
		var el = findWindow(winId);
		if (!el) { return null; }
		var found = null;
		Object.keys(shares).forEach(function (id) {
			var st = shares[id];
			if (!st || st.stopped || st.el !== el) { return; }
			found = { share: id, url: st.invite || '' };
		});
		return found;
	};

	window.jawnosWindowShareHostPushed = function (data) {
		if (!data || !data.share) { return; }
		var st = shares[data.share];
		if (!st) { return; }
		if (data.type === 'window_share_input') { applyInput(st, data); }
		else if (data.type === 'window_share_watch') {
			if (data.state === 'join') { st.viewers += 1; }
			else if (data.state === 'leave' && st.viewers > 0) { st.viewers -= 1; }
			badge(st);
		}
	};
}());

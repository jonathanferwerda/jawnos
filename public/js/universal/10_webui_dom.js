/* 10_webui_dom.js - structured DOM answers for the Coding agent's webui tool.
 *
 * The Coding agent's `webui` verb (mode `dom`) sends the `webuiDom` console
 * command; console_router calls jawnosWebuiDomReport(rid, selector, text)
 * here. Unlike 09_webui_diag.js this samples nothing: it reads the page the
 * person is looking at and posts one snapshot to POST /manager/webui_diag
 * (answer files under ~/.president/webui_diag), for the agent to read back.
 *
 * Read-only and literal: the selector goes to document.querySelectorAll (never
 * JavaScript eval), the text check is a substring search of visible text, and
 * input values are never reported. No screenshot is taken.
 */
(function () {
	if (window.jawnosWebuiDomLoaded) { return; }
	window.jawnosWebuiDomLoaded = true;

	function cap(v, n) {
		var s = String(v === undefined || v === null ? '' : v).replace(/\s+/g, ' ').trim();
		var limit = n || 160;
		return s.length > limit ? s.slice(0, limit) + '...' : s;
	}

	function rectOf(el) {
		try {
			var r = el.getBoundingClientRect();
			if (!r || !isFinite(r.width) || !isFinite(r.height)) { return null; }
			return {
				x: Math.round(r.left), y: Math.round(r.top),
				width: Math.round(r.width), height: Math.round(r.height)
			};
		} catch (e) { return null; }
	}

	function isVisible(el) {
		try {
			var r = el.getBoundingClientRect();
			if (!(r.width > 0 && r.height > 0)) { return false; }
			if (typeof window.getComputedStyle === 'function') {
				var cs = window.getComputedStyle(el);
				if (cs && (cs.display === 'none' || cs.visibility === 'hidden'
					|| cs.visibility === 'collapse' || cs.opacity === '0')) { return false; }
			}
			return true;
		} catch (e) { return false; }
	}

	function surfaceName() {
		var ua = navigator.userAgent || '';
		try {
			if (window.JawnAdmin) { return 'app'; }
			if (window.__jawnQtShim || /QtWebEngine/.test(ua)) { return 'desktop-qt'; }
			if ((document.documentElement && document.documentElement.classList
					&& document.documentElement.classList.contains('jawnos_webview'))
				|| (window.webkit && window.webkit.messageHandlers
					&& window.webkit.messageHandlers.jawnos)) { return 'desktop-webkit'; }
			if (/Android/.test(ua) && /\bwv\b/.test(ua)) { return 'app'; }
		} catch (e) { /* no window */ }
		return 'browser';
	}

	function windowSummary() {
		var out = { total: 0, open: 0, minimized: 0, hidden: 0, apps: [] };
		var els = [];
		try { els = Array.prototype.slice.call(document.querySelectorAll('.wind')); } catch (e) {}
		var counts = {};
		for (var i = 0; i < els.length; i++) {
			var el = els[i];
			out.total++;
			var app = String(el.getAttribute('app') || '');
			var style = el.style || {};
			var isHidden = !!el.hasAttribute('hidden');
			var isMinimized = el.getAttribute('view') === 'minimized' || style.display === 'none';
			if (isHidden) { out.hidden++; }
			else if (isMinimized) { out.minimized++; }
			else { out.open++; }
			var key = app || '(none)';
			counts[key] = (counts[key] || 0) + 1;
		}
		out.apps = Object.keys(counts).map(function (k) {
			return { app: k, count: counts[k] };
		}).sort(function (a, b) {
			return (b.count - a.count) || (a.app < b.app ? -1 : (a.app > b.app ? 1 : 0));
		});
		return out;
	}

	function countOf(sel) {
		try { return document.querySelectorAll(sel).length; } catch (e) { return 0; }
	}

	function consoleSummary() {
		var ring = (window.__jawnosWebuiDiag && Array.isArray(window.__jawnosWebuiDiag.console))
			? window.__jawnosWebuiDiag.console : [];
		var out = { errors: 0, warnings: 0, logs: 0, recentErrors: [], recentWarnings: [] };
		for (var i = 0; i < ring.length; i++) {
			var e = ring[i] || {};
			var level = String(e.level || '');
			var msg = cap(e.message, 220);
			if (!msg) { continue; }
			if (level === 'error') {
				out.errors++;
				out.recentErrors.push(msg);
				if (out.recentErrors.length > 6) { out.recentErrors.shift(); }
			} else if (level === 'warn') {
				out.warnings++;
				out.recentWarnings.push(msg);
				if (out.recentWarnings.length > 4) { out.recentWarnings.shift(); }
			} else if (level === 'log') {
				out.logs++;
			}
		}
		return out;
	}

	function attrOf(el, name) {
		try {
			var v = el.getAttribute ? el.getAttribute(name) : null;
			return v === null || v === undefined ? '' : cap(v, 160);
		} catch (e) { return ''; }
	}

	function elementRecord(el) {
		var out = { tag: String(el.tagName || '').toLowerCase(), visible: isVisible(el) };
		if (el.id) { out.id = cap(el.id, 80); }
		var cls = '';
		try {
			cls = (typeof el.className === 'string') ? el.className : String(el.getAttribute('class') || '');
		} catch (e) { cls = ''; }
		cls = cap(cls, 120);
		if (cls) { out.className = cls; }
		var text = cap(el.innerText || el.textContent || '', 140);
		if (text) { out.text = text; }
		var r = rectOf(el);
		if (r) { out.rect = r; }
		var names = ['aria-label', 'title', 'placeholder', 'alt', 'role', 'type', 'name'];
		for (var i = 0; i < names.length; i++) {
			var name = names[i];
			var v = attrOf(el, name);
			if (!v) { continue; }
			if (name === 'aria-label') { out.ariaLabel = v; }
			else if (name === 'name' && (out.tag === 'input' || out.tag === 'select' || out.tag === 'textarea')) { out.name = v; }
			else if (name === 'type' && out.tag === 'input') { out.type = v; }
			else if (name === 'title' || name === 'placeholder' || name === 'alt' || name === 'role') { out[name] = v; }
		}
		try {
			if (out.tag === 'a') {
				var href = el.getAttribute('href');
				if (href) { out.href = cap(String(href).split('?')[0].split('#')[0], 200); }
			}
			if (el.disabled === true) { out.disabled = true; }
			if (out.type === 'checkbox' || out.type === 'radio') { out.checked = !!el.checked; }
			if ((out.tag === 'dialog' || out.tag === 'details') && el.open === true) { out.open = true; }
			if (el.getAttribute && el.getAttribute('aria-expanded') !== null) {
				out.expanded = el.getAttribute('aria-expanded') === 'true';
			}
		} catch (e) {}
		return out;
	}

	function querySummary(selector) {
		var sel = String(selector === undefined || selector === null ? '' : selector)
			.replace(/[\x00-\x1f\x7f]+/g, ' ').replace(/^\s+|\s+$/g, '');
		if (!sel) { return null; }
		sel = sel.slice(0, 200);
		var list;
		try {
			list = document.querySelectorAll(sel);
		} catch (e) {
			return { selector: sel, error: cap((e && e.message) || e, 200) };
		}
		var out = { selector: sel, count: list.length, matches: [] };
		for (var i = 0; i < list.length && out.matches.length < 20; i++) {
			out.matches.push(elementRecord(list[i]));
		}
		return out;
	}

	function textSearch(text) {
		var needle = String(text === undefined || text === null ? '' : text)
			.replace(/[\x00-\x1f\x7f]+/g, ' ').replace(/^\s+|\s+$/g, '');
		if (!needle) { return null; }
		needle = needle.slice(0, 200);
		var hay = '';
		try { hay = String((document.body && document.body.innerText) || ''); } catch (e) {}
		var lowerHay = hay.toLowerCase();
		var lowerNeedle = needle.toLowerCase();
		var count = 0;
		var first = -1;
		var idx = 0;
		while (lowerNeedle && (idx = lowerHay.indexOf(lowerNeedle, idx)) !== -1) {
			if (first < 0) { first = idx; }
			count++;
			idx += lowerNeedle.length;
			if (count >= 50) { break; }
		}
		var out = { text: needle, found: count > 0, count: count };
		if (first >= 0) {
			out.context = cap(hay.slice(Math.max(0, first - 80), first + needle.length + 120), 240);
		}
		return out;
	}

	window.jawnosWebuiDomReport = function (rid, selector, text) {
		rid = String(rid || '');
		if (!/^[A-Za-z0-9_\-]{4,80}$/.test(rid)) { return; }
		var domNodes = 0;
		try { domNodes = document.getElementsByTagName('*').length; } catch (e) {}
		var visibleText = '';
		try { visibleText = cap((document.body && document.body.innerText) || '', 1200); } catch (e) {}
		var snap = {
			kind: 'dom',
			at: Date.now(),
			href: String(location.origin || '') + String(location.pathname || ''),
			title: String(document.title || ''),
			readyState: String(document.readyState || ''),
			surface: surfaceName(),
			visibility: String(document.visibilityState || ''),
			hidden: !!document.hidden,
			fullscreen: !!(document.fullscreenElement || document.webkitFullscreenElement),
			viewport: { width: window.innerWidth || 0, height: window.innerHeight || 0, dpr: window.devicePixelRatio || 1 },
			screen: { width: (window.screen && screen.width) || 0, height: (window.screen && screen.height) || 0 },
			userAgent: String(navigator.userAgent || ''),
			platform: String(navigator.platform || ''),
			hardware: {
				cores: navigator.hardwareConcurrency || null,
				deviceMemoryGb: navigator.deviceMemory || null
			},
			online: (typeof navigator.onLine === 'boolean') ? navigator.onLine : null,
			landmarks: {
				startMenu: !!document.getElementById('start_menu_toggle'),
				taskbar: !!document.getElementById('taskbar'),
				desktop: !!window.JawnDesktop,
				bridge: !!(window.__jawnQtBridge
					|| (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.jawnos))
			},
			counts: {
				buttons: countOf('button,[role="button"]'),
				links: countOf('a[href]'),
				inputs: countOf('input:not([type=hidden]),select,textarea'),
				dialogs: countOf('dialog[open],[role="dialog"]'),
				images: countOf('img'),
				videos: countOf('video'),
				canvases: countOf('canvas'),
				headings: countOf('h1,h2,h3,h4,h5,h6')
			},
			windows: windowSummary(),
			domNodes: domNodes,
			console: consoleSummary(),
			visibleText: visibleText,
			selector: querySummary(selector),
			textSearch: textSearch(text)
		};
		var payload = JSON.stringify({ rid: rid, snapshot: snap });
		try { window.__jawnosWebuiDomLast = snap; } catch (e) {}
		try {
			fetch('/manager/webui_diag', {
				method: 'POST', credentials: 'same-origin',
				headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
				body: payload
			}).catch(function () {
				try {
					if (navigator.sendBeacon) {
						navigator.sendBeacon('/manager/webui_diag', new Blob([payload], { type: 'application/json' }));
					}
				} catch (e) {}
			});
		} catch (e) {
			try {
				var xhr = new XMLHttpRequest();
				xhr.open('POST', '/manager/webui_diag', true);
				xhr.setRequestHeader('Content-Type', 'application/json');
				xhr.setRequestHeader('X-Requested-With', 'XMLHttpRequest');
				xhr.send(payload);
			} catch (e2) {}
		}
	};
})();

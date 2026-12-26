/* webui_latency.js - measures how long the WebUI takes to respond.
 *
 * Three interactions are timed in the real page and posted in batches to
 * POST /manager/webui_latency with the general latency logged beside the power
 * samples (docs/power-log.md):
 *
 *   appointment_open   - the press that opens an app window (centre_view) until
 *                        the window is in the page;
 *   appointment_record - a save press until the appointment_header shows the
 *                        new timestamp (whichever path applied it first, the
 *                        reply or the websocket push);
 *   window_open        - any other window opened through windowMaker, from the
 *                        request start to the window landing.
 *   page_load          - the initial full WebUI page load, from navigation start
 *                        to the browser load event.
 *
 * Every collector is wrapped and the queue is capped, so a page with a broken
 * socket or a blocked fetch never loses its window or its timer.
 */
(function () {
	if (window.jawnosWebuiLatencyLoaded) { return; }
	window.jawnosWebuiLatencyLoaded = true;

	var MAX_MS = 600000;
	var QUEUE_MAX = 80;
	var queue = [];
	var flushTimer = null;

	function timeNow() {
		try {
			if (window.performance && typeof performance.now === 'function') { return performance.now(); }
		} catch (e) {}
		return Date.now();
	}

	function tabId() {
		try { return String(sessionStorage.getItem('browser_tab_id') || ''); } catch (e) { return ''; }
	}

	function deviceId() {
		try {
			if (typeof window.windowEventDeviceId === 'function') { return String(window.windowEventDeviceId() || ''); }
		} catch (e) {}
		return '';
	}

	function post(payload, beacon) {
		try {
			if (beacon && navigator.sendBeacon) {
				navigator.sendBeacon('/manager/webui_latency', new Blob([payload], { type: 'application/json' }));
				return;
			}
			if (typeof fetch === 'function') {
				fetch('/manager/webui_latency', {
					method: 'POST',
					credentials: 'same-origin',
					headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
					body: payload,
					keepalive: true
				}).catch(function () {});
				return;
			}
		} catch (e) {}
		try {
			var xhr = new XMLHttpRequest();
			xhr.open('POST', '/manager/webui_latency', true);
			xhr.setRequestHeader('Content-Type', 'application/json');
			xhr.setRequestHeader('X-Requested-With', 'XMLHttpRequest');
			xhr.send(payload);
		} catch (e2) {}
	}

	function flush(beacon) {
		if (flushTimer) { clearTimeout(flushTimer); flushTimer = null; }
		if (!queue.length) { return; }
		var batch = queue.splice(0, queue.length);
		post(JSON.stringify({ events: batch }), !!beacon);
	}

	function report(event, options) {
		try {
			if (!event || !event.kind) { return; }
			var ms = Number(event.ms);
			if (!isFinite(ms) || ms < 0) { return; }
			if (ms > MAX_MS) { ms = MAX_MS; }
			queue.push({
				kind: String(event.kind).slice(0, 50),
				app: String(event.app || '').slice(0, 255),
				ms: Math.round(ms * 10) / 10,
				at: Number(event.at) || Date.now(),
				browser_tab_id: tabId(),
				device_id: deviceId()
			});
			if (queue.length > QUEUE_MAX) { queue.splice(0, queue.length - QUEUE_MAX); }
			if ((!options || !options.defer) && !flushTimer) { flushTimer = setTimeout(function () { flush(false); }, 1500); }
		} catch (e) {}
	}

	function appFromResponse(response, url) {
		try {
			var html = String(response || '').slice(0, 4000);
			var m = html.match(/\bapp="([^"]{1,200})"/);
			if (m && m[1]) {
				return m[1].replace(/&amp;/g, '&').replace(/&quot;/g, '"').replace(/&#39;/g, "'").slice(0, 200);
			}
			var q = String(url || '').match(/[?&]app=([^&]+)/);
			if (q && q[1]) { return decodeURIComponent(q[1]).slice(0, 200); }
		} catch (e) {}
		return '';
	}

	// ---- other windows: time from the request start to the new .wind --------
	var requestStack = [];

	function wrapWindowMaker() {
		var orig = window.windowMaker;
		if (typeof orig !== 'function') { return false; }
		if (orig.__jawnosLatency) { return true; }
		var wrapped = function (response, fragment, refreshWin, options) {
			var ctx = requestStack.length ? requestStack[requestStack.length - 1] : null;
			var kind = '';
			if (ctx && ctx.start && !ctx.reported && typeof response === 'string' && response !== '' && !refreshWin) {
				if (!/\/centre_view\b/.test(ctx.url || '')) { kind = 'window_open'; }
			}
			var before = 0;
			try { before = document.querySelectorAll('.wind').length; } catch (e) {}
			var ret = orig.apply(this, arguments);
			try {
				if (kind && ctx) {
					var after = document.querySelectorAll('.wind').length;
					if (after > before) {
						ctx.reported = true;
						var ms = timeNow() - ctx.start;
						if (ms >= 0 && ms <= MAX_MS) {
							report({ kind: kind, app: appFromResponse(response, ctx.url), ms: ms, at: ctx.wall });
						}
					}
				}
			} catch (e) {}
			return ret;
		};
		wrapped.__jawnosLatency = true;
		window.windowMaker = wrapped;
		return true;
	}

	function wrapAjax() {
		var $ = window.jQuery;
		if (!$ || typeof $.ajax !== 'function') { return false; }
		if ($.ajax.__jawnosLatency) { return true; }
		var orig = $.ajax;
		var wrapped = function (url, options) {
			var opts, urlArg = null;
			if (typeof url === 'object' && url) { opts = $.extend({}, url); }
			else { opts = $.extend({}, options || {}); opts.url = url; urlArg = url; }
			var requestUrl = String(opts.url || '');
			var start = timeNow();
			var wall = Date.now();
			var success = opts.success;
			opts.success = function () {
				var ctx = { url: requestUrl, start: start, wall: wall, reported: false };
				requestStack.push(ctx);
				try { return (typeof success === 'function') ? success.apply(this, arguments) : undefined; }
				finally { requestStack.pop(); }
			};
			return urlArg !== null ? orig.call($, urlArg, opts) : orig.call($, opts);
		};
		wrapped.__jawnosLatency = true;
		$.ajax = wrapped;
		['get', 'post'].forEach(function (name) {
			if (typeof $[name] !== 'function') { return; }
			$[name] = function (url, data, success, dataType) {
				if (typeof data === 'function') { dataType = success; success = data; data = undefined; }
				var opts = { url: url, type: name === 'post' ? 'POST' : 'GET' };
				if (data !== undefined) { opts.data = data; }
				if (typeof success === 'function') { opts.success = success; }
				if (dataType) { opts.dataType = dataType; }
				return $['ajax'](opts);
			};
		});
		return true;
	}

	// ---- appointment record -> appointment_header shows the new timestamp ----
	var recordPending = {};

	function headerForApp(app) {
		var els;
		try { els = document.querySelectorAll('.wind'); } catch (e) { return null; }
		for (var i = 0; i < els.length; i++) {
			if (String(els[i].getAttribute('app') || '') !== app) { continue; }
			var header = els[i].querySelector('.appointment_header_background');
			if (header) { return header; }
		}
		return null;
	}

	function headerStamp(header) {
		if (!header || !header.getAttribute) { return 0; }
		var updated = Number(header.getAttribute('last_updated') || 0);
		var at = Number(header.getAttribute('last_update') || 0);
		if (!isFinite(updated)) { updated = 0; }
		if (!isFinite(at)) { at = 0; }
		return Math.max(updated, at);
	}

	window.jawnosLatencyRecordStart = function (app, at) {
		try {
			app = String(app || '');
			if (!app) { return; }
			var previous = recordPending[app];
			if (previous && previous.timer) { clearTimeout(previous.timer); }
			var pending = {
				wallAt: Number(at) || Date.now(),
				before: headerStamp(headerForApp(app)),
				timer: null
			};
			pending.timer = setTimeout(function () {
				if (recordPending[app] === pending) { delete recordPending[app]; }
			}, 15000);
			recordPending[app] = pending;
		} catch (e) {}
	};

	window.jawnosLatencyHeaderApplied = function (app, headerEl, stamp) {
		try {
			app = String(app || '');
			var pending = recordPending[app];
			if (!pending) { return; }
			var newStamp = Number(stamp) || headerStamp(headerEl);
			if (pending.before && newStamp && newStamp < pending.before) { return; }
			if (pending.timer) { clearTimeout(pending.timer); }
			delete recordPending[app];
			var ms = Date.now() - pending.wallAt;
			if (ms >= 0 && ms <= MAX_MS) {
				report({ kind: 'appointment_record', app: app, ms: ms, at: pending.wallAt });
			}
		} catch (e) {}
	};

	window.jawnosLatencyReport = report;
  window.jawnosLatencyFlush = function (beacon) { try { flush(!!beacon); } catch (e) {} };

  var pageLoadReported = false;
  function pageLoadMs() {
    try {
      var nav = performance.getEntriesByType && performance.getEntriesByType('navigation')[0];
      if (nav && nav.loadEventEnd > 0) { return nav.loadEventEnd; }
      var timing = performance.timing;
      if (timing && timing.loadEventEnd && timing.navigationStart) {
        return timing.loadEventEnd - timing.navigationStart;
      }
    } catch (e) {}
    return null;
  }
  function reportPageLoad() {
    if (pageLoadReported) { return; }
    var ms = pageLoadMs();
    if (ms === null || !isFinite(ms) || ms < 0) { return; }
    pageLoadReported = true;
    var app = 'webui';
    try { app = String(location.pathname || app).slice(0, 255); } catch (e) {}
    // Load timing only arms the existing batched drain; the power timer, next interaction, or page-hide beacon flushes it.
    report({ kind: 'page_load', app: app, ms: ms, at: Date.now() }, { defer: true });
  }
  if (document.readyState === 'complete') {
    setTimeout(reportPageLoad, 0);
  } else {
    window.addEventListener('load', function () { setTimeout(reportPageLoad, 0); });
  }

	try {
		wrapAjax();
		wrapWindowMaker();
		window.addEventListener('pagehide', function () { flush(true); });
		document.addEventListener('visibilitychange', function () {
			if (document.visibilityState === 'hidden') { flush(true); }
		});
	} catch (e) {}
})();

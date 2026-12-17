/* 09_webui_diag.js - diagnostics for the page a person is actually looking at.
 *
 * The Coding agent's `webui` verb (mode `live`) asks the pages connected to
 * this machine's manager for a snapshot of themselves by sending the named
 * console command `webuiDiag`; console_router calls jawnosWebuiDiagReport(rid,
 * seconds) here. The snapshot goes to POST /manager/webui_diag with the request
 * id, and the agent polls the answer back on the machine that asked.
 *
 * What it reports is measured in this real page, in this real browser profile:
 *   - frame pacing over the requested window and a rolling last-3-minutes
 *     history (fps, max frame gap, janky/long frames, long tasks);
 *   - every <video>: play state, size, playback rate, buffer ahead, total /
 *     dropped / corrupted frame counters and, for the window, media advance vs
 *     wall time, drift, dropped-frame delta and stall events;
 *   - the console ring (recent errors, warnings and logs, plus uncaught errors);
 *   - localStorage / sessionStorage (secret-looking keys masked and values
 *     truncated), IndexedDB databases/stores/counts/sample keys, Service Worker
 *     registrations, Cache Storage names, cookie names and storage estimate;
 *   - resource timing (slowest/recent entries) and JS heap memory.
 *
 * It never throws into the page: every collector is wrapped. The frame monitor
 * is not permanent: a requestAnimationFrame callback keeps the whole frame
 * pipeline turning even when it does nothing, which measured about a tenth of
 * a core on `table` with no GPU compositing (2026-12-16). It runs from load and
 * for four minutes after real input, so the rolling history still describes
 * the session a person just had; a page left on the desk is a still picture.
 */
(function () {
	if (window.jawnosWebuiDiagLoaded) { return; }
	window.jawnosWebuiDiagLoaded = true;
	var HIST_MAX = 180;
	var LOG_MAX = 80;
	var history = [];
	var consoleRing = [];
	var longTasks = { count: 0, totalMs: 0, maxMs: 0 };
	var videoStates = (typeof WeakMap === 'function') ? new WeakMap() : null;
	var state = {
		lastFrame: 0, frames: 0, janky: 0, long: 0,
		windowMaxGap: 0, sampleAt: 0, prevFrames: 0, prevJanky: 0, prevLong: 0
	};
	window.__jawnosWebuiDiag = { history: history, console: consoleRing, longTasks: longTasks };

	// ---- console / error ring ------------------------------------------------
	function pushLog(level, args) {
		try {
			var text = Array.prototype.map.call(args || [], function (a) {
				if (typeof a === 'string') { return a; }
				try { return JSON.stringify(a); } catch (e) { return String(a); }
			}).join(' ').replace(/\s+/g, ' ').trim().slice(0, 600);
			if (!text) { return; }
			consoleRing.push({ t: Date.now(), level: level, message: text });
			if (consoleRing.length > LOG_MAX) { consoleRing.splice(0, consoleRing.length - LOG_MAX); }
		} catch (e) { /* never break console */ }
	}
	['error', 'warn', 'log'].forEach(function (level) {
		try {
			var orig = console[level];
			console[level] = function () {
				pushLog(level, arguments);
				if (orig) { return orig.apply(console, arguments); }
			};
		} catch (e) { /* frozen console */ }
	});
	try {
		window.addEventListener('error', function (e) {
			var msg = e && e.message ? e.message : String(e);
			var where = e && e.filename ? ' (' + String(e.filename).split('?')[0].slice(-120) + ':' + (e.lineno || 0) + ')' : '';
			pushLog('error', ['window.error: ' + msg + where]);
		});
		window.addEventListener('unhandledrejection', function (e) {
			var r = e && e.reason;
			pushLog('error', ['unhandledrejection: ' + (r && r.message ? r.message : String(r))]);
		});
	} catch (e) { /* no window events */ }

	try {
		if (typeof PerformanceObserver === 'function') {
			var po = new PerformanceObserver(function (list) {
				var es = list.getEntries() || [];
				for (var i = 0; i < es.length; i++) {
					var d = Number(es[i].duration) || 0;
					longTasks.count++;
					longTasks.totalMs += d;
					if (d > longTasks.maxMs) { longTasks.maxMs = d; }
				}
			});
			po.observe({ entryTypes: ['longtask'] });
		}
	} catch (e) { /* longtask not supported */ }

	// ---- frame monitor -------------------------------------------------------
	// Only while the page has a reason to be looked at: from load, and again for
	// four minutes after real input. The on-demand window (measureWindow) never
	// depends on this, so a diagnostic is never blind.
	var MONITOR_IDLE_MS = 240000;
	var monitorOn = false, monitorFrame = null, monitorBucket = null, monitorIdle = null;
	function frameTick(ts) {
		if (!monitorOn) { return; }
		if (state.lastFrame) {
			var gap = ts - state.lastFrame;
			if (gap > 0 && gap < 5000) {
				state.frames++;
				if (gap > 50) { state.janky++; }
				if (gap > 100) { state.long++; }
				if (gap > state.windowMaxGap) { state.windowMaxGap = gap; }
			}
		}
		state.lastFrame = ts;
		if (typeof requestAnimationFrame === 'function') {
			monitorFrame = requestAnimationFrame(frameTick);
		}
	}
	function monitorStop() {
		monitorOn = false;
		if (monitorFrame != null) { try { cancelAnimationFrame(monitorFrame); } catch (e) {} }
		if (monitorBucket != null) { try { clearInterval(monitorBucket); } catch (e) {} }
		if (monitorIdle != null) { try { clearTimeout(monitorIdle); } catch (e) {} }
		monitorFrame = null; monitorBucket = null; monitorIdle = null;
		state.lastFrame = 0;
	}
	function monitorStart() {
		if (monitorIdle != null) { try { clearTimeout(monitorIdle); } catch (e) {} }
		monitorIdle = setTimeout(monitorStop, MONITOR_IDLE_MS);
		if (monitorOn) { return; }
		monitorOn = true;
		state.lastFrame = 0;
		// Drop buckets from before the quiet spell: the history stays a rolling
		// last-three-minutes, not a museum of the morning.
		var cutoff = Date.now() / 1000 - HIST_MAX;
		while (history.length && Number(history[0].t) < cutoff) { history.shift(); }
		if (typeof requestAnimationFrame === 'function') {
			monitorFrame = requestAnimationFrame(frameTick);
		}
		try { monitorBucket = setInterval(sampleBucket, 1000); } catch (e) {}
	}
	['pointerdown', 'keydown', 'wheel', 'touchstart'].forEach(function (ev) {
		try { document.addEventListener(ev, monitorStart, { passive: true, capture: true }); } catch (e) {}
	});
	try {
		document.addEventListener('visibilitychange', function () {
			if (document.hidden) { monitorStop(); } else { monitorStart(); }
		});
	} catch (e) { /* no document */ }
	monitorStart();

	// ---- videos --------------------------------------------------------------
	function allVideos() {
		try { return Array.prototype.slice.call(document.querySelectorAll('video')); }
		catch (e) { return []; }
	}
	function videoState(v) {
		var st = null;
		try { st = videoStates ? videoStates.get(v) : v.__jawnosDiagState; } catch (e) {}
		if (!st) {
			st = { stalls: 0, prev: null };
			try { if (videoStates) { videoStates.set(v, st); } else { v.__jawnosDiagState = st; } } catch (e) {}
			['waiting', 'stalled', 'error'].forEach(function (ev) {
				try { v.addEventListener(ev, function () { st.stalls++; }); } catch (e) {}
			});
		}
		return st;
	}
	function videoSnap(v) {
		var q = null;
		try { q = (v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : null); } catch (e) {}
		var ahead = 0;
		try {
			var b = v.buffered, t = Number(v.currentTime) || 0;
			for (var i = 0; i < b.length; i++) {
				if (b.end(i) >= t) {
					var d = b.end(i) - Math.max(t, b.start(i));
					if (d > ahead) { ahead = d; }
				}
			}
		} catch (e) {}
		var st = videoState(v);
		var total = q ? q.totalVideoFrames
			: (typeof v.webkitDecodedFrameCount === 'number' ? v.webkitDecodedFrameCount : null);
		var dropped = q ? q.droppedVideoFrames
			: (typeof v.webkitDroppedFrameCount === 'number' ? v.webkitDroppedFrameCount : null);
		var corrupted = q ? q.corruptedVideoFrames : null;
		var rect = null;
		try { rect = v.getBoundingClientRect(); } catch (e) {}
		var netStateKey = 'net' + 'workState';
		return {
			src: String(v.currentSrc || v.src || '').split('?')[0].slice(0, 260),
			visible: !!(rect && rect.width > 0 && rect.height > 0) && document.visibilityState !== 'hidden',
			paused: !!v.paused, ended: !!v.ended, muted: !!v.muted,
			readyState: v.readyState, netState: v[netStateKey],
			currentTime: Math.round((Number(v.currentTime) || 0) * 100) / 100,
			duration: isFinite(v.duration) ? Math.round(Number(v.duration) * 100) / 100 : null,
			playbackRate: Number(v.playbackRate) || 1,
			width: v.videoWidth || 0, height: v.videoHeight || 0,
			bufferedAhead: Math.round(ahead * 100) / 100,
			totalFrames: total, droppedFrames: dropped, corruptedFrames: corrupted,
			stalls: st ? st.stalls : 0
		};
	}

	// ---- rolling one-second history -----------------------------------------
	function sampleBucket() {
		try {
			var now = Date.now();
			if (document.hidden) {
				history.push({ t: Math.round(now / 1000), hidden: true });
				if (history.length > HIST_MAX) { history.shift(); }
				state.sampleAt = 0; state.prevFrames = 0; state.prevJanky = 0; state.prevLong = 0;
				state.windowMaxGap = 0; state.lastFrame = 0;
				return;
			}
			if (!state.sampleAt) {
				state.sampleAt = now;
				state.prevFrames = state.frames; state.prevJanky = state.janky;
				state.prevLong = state.long; state.windowMaxGap = 0;
				return;
			}
			var dt = (now - state.sampleAt) / 1000;
			if (dt <= 0) { return; }
			var frames = state.frames - state.prevFrames;
			var janky = state.janky - state.prevJanky;
			var long = state.long - state.prevLong;
			var bucket = {
				t: Math.round(now / 1000),
				fps: Math.round((frames / dt) * 10) / 10,
				maxGapMs: Math.round(state.windowMaxGap),
				jankyFrames: janky, longFrames: long
			};
			var vids = allVideos();
			var video = vids.length ? vids[0] : null;
			if (video) {
				var snap = videoSnap(video);
				var st = videoState(video);
				if (st.prev) {
					var wall = (now - st.prev.t) / 1000;
					bucket.video = {
						playing: !snap.paused && !snap.ended,
						readyState: snap.readyState, bufferAhead: snap.bufferedAhead,
						wallSeconds: Math.round(wall * 100) / 100,
						mediaAdvance: Math.round((snap.currentTime - st.prev.currentTime) * 100) / 100,
						driftSeconds: Math.round(((snap.currentTime - st.prev.currentTime) - wall * snap.playbackRate) * 100) / 100,
						droppedDelta: (snap.droppedFrames != null && st.prev.droppedFrames != null) ? snap.droppedFrames - st.prev.droppedFrames : null,
						totalDelta: (snap.totalFrames != null && st.prev.totalFrames != null) ? snap.totalFrames - st.prev.totalFrames : null,
						stallsDelta: snap.stalls - st.prev.stalls
					};
				}
				st.prev = {
					t: now, currentTime: snap.currentTime, droppedFrames: snap.droppedFrames,
					totalFrames: snap.totalFrames, stalls: snap.stalls
				};
			}
			history.push(bucket);
			if (history.length > HIST_MAX) { history.shift(); }
			state.sampleAt = now;
			state.prevFrames = state.frames; state.prevJanky = state.janky; state.prevLong = state.long;
			state.windowMaxGap = 0;
		} catch (e) { /* monitor must never throw */ }
	}
	// The one-second sampler is started and stopped with the frame monitor
	// (monitorStart/monitorStop); nothing here starts it unconditionally.

	// ---- window measurement (fresh rAF sample over the requested seconds) ----
	function measureWindow(seconds) {
		return new Promise(function (resolve) {
			var gaps = [];
			var frames = 0, janky = 0, long = 0, maxGap = 0, last = 0, hidden = false, done = false;
			var nowFn = (window.performance && performance.now) ? function () { return performance.now(); } : function () { return Date.now(); };
			var t0 = nowFn();
			var lt0 = { count: longTasks.count, totalMs: longTasks.totalMs };
			var vids = allVideos();
			vids.forEach(videoState);
			var before = vids.map(videoSnap);
			function frame(ts) {
				if (done) { return; }
				if (last) {
					var g = ts - last;
					if (g > 0 && g < 5000) {
						gaps.push(g); frames++;
						if (g > 50) { janky++; }
						if (g > 100) { long++; }
						if (g > maxGap) { maxGap = g; }
					}
				}
				last = ts;
				if (typeof requestAnimationFrame === 'function') { requestAnimationFrame(frame); }
			}
			if (typeof requestAnimationFrame === 'function') { requestAnimationFrame(frame); }
			var onVis = function () { if (document.hidden) { hidden = true; } };
			try { document.addEventListener('visibilitychange', onVis); } catch (e) {}
			setTimeout(function () {
				done = true;
				try { document.removeEventListener('visibilitychange', onVis); } catch (e) {}
				var wall = Math.max(0.001, (nowFn() - t0) / 1000);
				var sorted = gaps.slice().sort(function (a, b) { return a - b; });
				var p95 = sorted.length ? sorted[Math.min(sorted.length - 1, Math.floor(sorted.length * 0.95))] : 0;
				var totalGap = 0;
				for (var i = 0; i < gaps.length; i++) { totalGap += gaps[i]; }
				var avg = frames ? totalGap / frames : 0;
				var after = vids.map(videoSnap);
				var videos = after.map(function (a, idx) {
					var b = before[idx] || {};
					var rec = {};
					for (var k in a) { if (Object.prototype.hasOwnProperty.call(a, k)) { rec[k] = a[k]; } }
					var mediaAdvance = (Number(a.currentTime) || 0) - (Number(b.currentTime) || 0);
					rec.window = {
						wallSeconds: Math.round(wall * 100) / 100,
						mediaAdvance: Math.round(mediaAdvance * 100) / 100,
						driftSeconds: Math.round((mediaAdvance - wall * (a.playbackRate || 1)) * 100) / 100,
						droppedDelta: (a.droppedFrames != null && b.droppedFrames != null) ? a.droppedFrames - b.droppedFrames : null,
						totalDelta: (a.totalFrames != null && b.totalFrames != null) ? a.totalFrames - b.totalFrames : null,
						corruptedDelta: (a.corruptedFrames != null && b.corruptedFrames != null) ? a.corruptedFrames - b.corruptedFrames : null,
						stallsDelta: (a.stalls != null && b.stalls != null) ? a.stalls - b.stalls : null
					};
					return rec;
				});
				resolve({
					seconds: Math.round(wall * 100) / 100,
					jank: {
						frames: frames,
						fps: Math.round((frames / wall) * 100) / 100,
						avgFrameMs: Math.round(avg * 10) / 10,
						p95FrameMs: Math.round(p95 * 10) / 10,
						maxGapMs: Math.round(maxGap),
						jankyFrames: janky, longFrames: long, hiddenDuring: hidden
					},
					longTasks: {
						count: longTasks.count - lt0.count,
						totalMs: Math.round((longTasks.totalMs - lt0.totalMs) * 10) / 10,
						maxMs: Math.round(longTasks.maxMs * 10) / 10
					},
					videos: videos
				});
			}, Math.max(500, Math.round(seconds * 1000)));
		});
	}

	// ---- storage in this actual browser profile ------------------------------
	function redactStorageValue(key, val) {
		var k = String(key || '');
		if (/token|secret|pass|auth|api[-_]?key|credential|cookie|session|private/i.test(k)) { return '***'; }
		var s = String(val === undefined || val === null ? '' : val);
		return s.length > 200 ? s.slice(0, 200) + '...' : s;
	}
	function dumpStorage(store) {
		var out = [];
		try {
			for (var i = 0; i < store.length && out.length < 25; i++) {
				var k = store.key(i);
				out.push({ key: String(k), value: redactStorageValue(k, store.getItem(k)) });
			}
		} catch (e) { /* unavailable */ }
		return out;
	}
	function idbOpen(db) {
		return new Promise(function (resolve) {
			var done = false;
			function fin(v) { if (!done) { done = true; resolve(v); } }
			var timer = setTimeout(function () { fin(null); }, 2500);
			var rq;
			try { rq = indexedDB.open(String(db.name)); } catch (e) { clearTimeout(timer); fin(null); return; }
			rq.onerror = function () { clearTimeout(timer); fin(null); };
			rq.onblocked = function () { clearTimeout(timer); fin(null); };
			rq.onsuccess = function () { clearTimeout(timer); fin(rq.result); };
		});
	}
	function idbStoreInfo(db, name) {
		return new Promise(function (resolve) {
			var info = { name: String(name), count: null, keys: [] };
			var done = false;
			function fin() { if (!done) { done = true; resolve(info); } }
			var timer = setTimeout(fin, 1200);
			try {
				var tx = db.transaction(name, 'readonly');
				var os = tx.objectStore(name);
				var c = os.count();
				c.onsuccess = function () { info.count = c.result || 0; };
				c.onerror = function () {};
				var cur = os.openCursor();
				cur.onsuccess = function () {
					var cursor = cur.result;
					if (!cursor) { clearTimeout(timer); fin(); return; }
					try {
						var k = cursor.key;
						info.keys.push(String(typeof k === 'string' ? k : JSON.stringify(k)).slice(0, 120));
					} catch (e) {}
					if (info.keys.length >= 5) { clearTimeout(timer); fin(); return; }
					try { cursor.continue(); } catch (e) { clearTimeout(timer); fin(); }
				};
				cur.onerror = function () { clearTimeout(timer); fin(); };
			} catch (e) { clearTimeout(timer); fin(); }
		});
	}
	async function snapshotStorage() {
		var out = {
			localStorage: [], sessionStorage: [], indexedDB: [],
			serviceWorkers: [], caches: [], cookieCount: 0, cookieNames: []
		};
		try {
		try { out.localStorage = dumpStorage(window.localStorage); } catch (e) { out.localStorageError = String(e); }
		try { out.sessionStorage = dumpStorage(window.sessionStorage); } catch (e) { out.sessionStorageError = String(e); }
		try {
			if (window.indexedDB && indexedDB.databases) {
				var dbs = (await indexedDB.databases()).filter(function (d) { return d && d.name; }).slice(0, 12);
				for (var i = 0; i < dbs.length; i++) {
					var d = dbs[i];
					var info = { name: String(d.name), version: d.version || null, stores: [] };
					var db = await idbOpen(d);
					if (db) {
						try {
							var names = Array.prototype.slice.call(db.objectStoreNames || []).slice(0, 20);
							for (var j = 0; j < names.length; j++) {
								info.stores.push(await idbStoreInfo(db, names[j]));
							}
						} catch (e) { /* unreadable */ }
						try { db.close(); } catch (e) {}
					}
					out.indexedDB.push(info);
				}
			}
		} catch (e) { out.indexedDBError = String(e); }
		try {
			if (navigator.serviceWorker && navigator.serviceWorker.getRegistrations) {
				var regs = await navigator.serviceWorker.getRegistrations();
				out.serviceWorkers = regs.slice(0, 10).map(function (r) {
					return {
						scope: String(r.scope || ''),
						active: r.active ? String(r.active.scriptURL || '') : '',
						waiting: r.waiting ? String(r.waiting.scriptURL || '') : '',
						installing: r.installing ? String(r.installing.scriptURL || '') : ''
					};
				});
			}
		} catch (e) { out.serviceWorkersError = String(e); }
		try { if (window.caches) { out.caches = (await caches.keys()).slice(0, 20).map(String); } } catch (e) { out.cacheStorageError = String(e); }
		try {
			var names2 = String(document.cookie || '').split(';').map(function (x) { return x.split('=')[0].trim(); }).filter(Boolean);
			out.cookieCount = names2.length;
			out.cookieNames = names2.slice(0, 30);
		} catch (e) {}
		try {
			if (navigator.storage && navigator.storage.estimate) {
				var est = await navigator.storage.estimate();
				out.estimate = { usageBytes: est && est.usage || 0, quotaBytes: est && est.quota || 0 };
			}
		} catch (e) {}
		} catch (e) { out.storageError = String(e); }
		return out;
	}

	function resourceSummary() {
		var out = { count: 0, totalTransferBytes: 0, slowest: [], recent: [] };
		try {
			var entries = (performance.getEntriesByType ? performance.getEntriesByType('resource') : []) || [];
			out.count = entries.length;
			var list = [];
			for (var i = 0; i < entries.length; i++) {
				var e = entries[i];
				var transfer = Number(e.transferSize || 0);
				out.totalTransferBytes += transfer;
				list.push({ name: String(e.name || '').split('?')[0].slice(0, 300), durationMs: Math.round(Number(e.duration || 0)), transferBytes: transfer, startTime: Number(e.startTime || 0) });
			}
			out.slowest = list.slice().sort(function (a, b) { return b.durationMs - a.durationMs; }).slice(0, 8);
			out.recent = list.slice(-8);
		} catch (e) {}
		return out;
	}

	window.jawnosWebuiDiagReport = function (rid, seconds) {
		rid = String(rid || '');
		if (!/^[A-Za-z0-9_\-]{4,80}$/.test(rid)) { return; }
		var secs = Number(seconds) || 4;
		if (!(secs >= 1)) { secs = 1; }
		if (secs > 15) { secs = 15; }
		Promise.all([measureWindow(secs), snapshotStorage()]).then(function (all) {
			var win = all[0], store = all[1];
			var snap = {
				at: Date.now(),
				href: String(location.origin || '') + String(location.pathname || ''),
				title: document.title,
				visibility: document.visibilityState, hidden: !!document.hidden,
				viewport: { width: window.innerWidth || 0, height: window.innerHeight || 0, dpr: window.devicePixelRatio || 1 },
				screen: { width: (window.screen && screen.width) || 0, height: (window.screen && screen.height) || 0 },
				userAgent: navigator.userAgent || '', platform: navigator.platform || '',
				online: (typeof navigator.onLine === 'boolean') ? navigator.onLine : null,
				connection: (navigator.connection ? {
					effectiveType: navigator.connection.effectiveType || '',
					downlinkMbps: navigator.connection.downlink || null,
					rttMs: navigator.connection.rtt || null,
					saveData: !!navigator.connection.saveData
				} : null),
				fullscreen: !!(document.fullscreenElement || document.webkitFullscreenElement),
				memory: (window.performance && performance.memory) ? {
					usedBytes: performance.memory.usedJSHeapSize,
					totalBytes: performance.memory.totalJSHeapSize,
					limitBytes: performance.memory.jsHeapSizeLimit
				} : null,
				sampleSeconds: secs,
				jank: win.jank, longTasks: win.longTasks, videos: win.videos,
				history: history.slice(-120),
				console: consoleRing.slice(-50),
				storage: store,
				resources: resourceSummary()
			};
			var payload = JSON.stringify({ rid: rid, snapshot: snap });
			try { window.__jawnosWebuiDiagLast = snap; } catch (e) {}
			try {
				fetch('/manager/webui_diag', {
					method: 'POST', credentials: 'same-origin',
					headers: { 'Content-Type': 'application/json', 'X-Requested-With': 'XMLHttpRequest' },
					body: payload
				}).catch(function () {
					try {
						if (navigator.sendBeacon) { navigator.sendBeacon('/manager/webui_diag', new Blob([payload], { type: 'application/json' })); }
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
		}).catch(function () {});
	};
})();

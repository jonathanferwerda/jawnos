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

	// ---- live scheduler accounting ------------------------------------------
	// The browser exposes no list of pending timers, so wrap the scheduler once
	// at load and keep counts. Every open window's pollers and rAF loops live
	// here, and a window that closed without clearing its timers shows up as a
	// count that never falls. The diagnostic's own timers use the native calls
	// captured here, so they never appear in the page's numbers.
	var timerStats = { intervalRuns: 0, timeoutRuns: 0, rafRuns: 0 };
	var timerCounts = { intervals: 0, timeouts: 0, rafs: 0 };
	var liveTimers = {}, liveRafs = {};
	var nativeSetInterval = (typeof window.setInterval === 'function') ? window.setInterval.bind(window) : null;
	var nativeClearInterval = (typeof window.clearInterval === 'function') ? window.clearInterval.bind(window) : null;
	var nativeSetTimeout = (typeof window.setTimeout === 'function') ? window.setTimeout.bind(window) : null;
	var nativeClearTimeout = (typeof window.clearTimeout === 'function') ? window.clearTimeout.bind(window) : null;
	var nativeRaf = (typeof window.requestAnimationFrame === 'function') ? window.requestAnimationFrame.bind(window) : null;
	var nativeCancelRaf = (typeof window.cancelAnimationFrame === 'function') ? window.cancelAnimationFrame.bind(window) : null;
	function timerGone(id) {
		var key = 't' + id;
		var kind = liveTimers[key];
		if (kind === undefined) { return; }
		delete liveTimers[key];
		if (kind === 'interval' && timerCounts.intervals > 0) { timerCounts.intervals--; }
		else if (kind === 'timeout' && timerCounts.timeouts > 0) { timerCounts.timeouts--; }
	}
	function rafGone(id) {
		var key = 'r' + id;
		if (!liveRafs[key]) { return; }
		delete liveRafs[key];
		if (timerCounts.rafs > 0) { timerCounts.rafs--; }
	}
	try {
		if (nativeSetInterval) {
			window.setInterval = function (fn, ms) {
				var args = Array.prototype.slice.call(arguments, 2);
				var wrapped = (typeof fn === 'function') ? function () {
					timerStats.intervalRuns++;
					return fn.apply(this, arguments);
				} : fn;
				var id = nativeSetInterval.apply(null, [wrapped, ms].concat(args));
				liveTimers['t' + id] = 'interval';
				timerCounts.intervals++;
				return id;
			};
		}
		if (nativeSetTimeout) {
			window.setTimeout = function (fn, ms) {
				var args = Array.prototype.slice.call(arguments, 2);
				var id;
				var wrapped = (typeof fn === 'function') ? function () {
					timerGone(id);
					timerStats.timeoutRuns++;
					return fn.apply(this, arguments);
				} : fn;
				id = nativeSetTimeout.apply(null, [wrapped, ms].concat(args));
				liveTimers['t' + id] = 'timeout';
				timerCounts.timeouts++;
				return id;
			};
		}
		if (nativeClearInterval) {
			window.clearInterval = function (id) { timerGone(id); return nativeClearInterval(id); };
		}
		if (nativeClearTimeout) {
			window.clearTimeout = function (id) { timerGone(id); return nativeClearTimeout(id); };
		}
		if (nativeRaf) {
			window.requestAnimationFrame = function (fn) {
				if (typeof fn !== 'function') { return nativeRaf(fn); }
				var id;
				var wrapped = function (ts) {
					rafGone(id);
					timerStats.rafRuns++;
					return fn(ts);
				};
				id = nativeRaf(wrapped);
				liveRafs['r' + id] = 1;
				timerCounts.rafs++;
				return id;
			};
		}
		if (nativeCancelRaf) {
			window.cancelAnimationFrame = function (id) { rafGone(id); return nativeCancelRaf(id); };
		}
	} catch (e) { /* frozen scheduler */ }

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
		if (nativeRaf) {
			monitorFrame = nativeRaf(frameTick);
		}
	}
	function monitorStop() {
		monitorOn = false;
		if (monitorFrame != null && nativeCancelRaf) { try { nativeCancelRaf(monitorFrame); } catch (e) {} }
		if (monitorBucket != null && nativeClearInterval) { try { nativeClearInterval(monitorBucket); } catch (e) {} }
		if (monitorIdle != null && nativeClearTimeout) { try { nativeClearTimeout(monitorIdle); } catch (e) {} }
		monitorFrame = null; monitorBucket = null; monitorIdle = null;
		state.lastFrame = 0;
	}
	function monitorStart() {
		if (monitorIdle != null && nativeClearTimeout) { try { nativeClearTimeout(monitorIdle); } catch (e) {} }
		if (nativeSetTimeout) { monitorIdle = nativeSetTimeout(monitorStop, MONITOR_IDLE_MS); }
		if (monitorOn) { return; }
		monitorOn = true;
		state.lastFrame = 0;
		// Drop buckets from before the quiet spell: the history stays a rolling
		// last-three-minutes, not a museum of the morning.
		var cutoff = Date.now() / 1000 - HIST_MAX;
		while (history.length && Number(history[0].t) < cutoff) { history.shift(); }
		if (nativeRaf) {
			monitorFrame = nativeRaf(frameTick);
		}
		try { if (nativeSetInterval) { monitorBucket = nativeSetInterval(sampleBucket, 1000); } } catch (e) {}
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
				if (nativeRaf) { nativeRaf(frame); }
			}
			if (nativeRaf) { nativeRaf(frame); }
			var onVis = function () { if (document.hidden) { hidden = true; } };
			try { document.addEventListener('visibilitychange', onVis); } catch (e) {}
			nativeSetTimeout(function () {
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
			var timer = nativeSetTimeout(function () { fin(null); }, 2500);
			var rq;
			try { rq = indexedDB.open(String(db.name)); } catch (e) { nativeClearTimeout(timer); fin(null); return; }
			rq.onerror = function () { nativeClearTimeout(timer); fin(null); };
			rq.onblocked = function () { nativeClearTimeout(timer); fin(null); };
			rq.onsuccess = function () { nativeClearTimeout(timer); fin(rq.result); };
		});
	}
	function idbStoreInfo(db, name) {
		return new Promise(function (resolve) {
			var info = { name: String(name), count: null, keys: [] };
			var done = false;
			function fin() { if (!done) { done = true; resolve(info); } }
			var timer = nativeSetTimeout(fin, 1200);
			try {
				var tx = db.transaction(name, 'readonly');
				var os = tx.objectStore(name);
				var c = os.count();
				c.onsuccess = function () { info.count = c.result || 0; };
				c.onerror = function () {};
				var cur = os.openCursor();
				cur.onsuccess = function () {
					var cursor = cur.result;
					if (!cursor) { nativeClearTimeout(timer); fin(); return; }
					try {
						var k = cursor.key;
						info.keys.push(String(typeof k === 'string' ? k : JSON.stringify(k)).slice(0, 120));
					} catch (e) {}
					if (info.keys.length >= 5) { nativeClearTimeout(timer); fin(); return; }
					try { cursor.continue(); } catch (e) { nativeClearTimeout(timer); fin(); }
				};
				cur.onerror = function () { nativeClearTimeout(timer); fin(); };
			} catch (e) { nativeClearTimeout(timer); fin(); }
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

	// ---- the page's own shape ------------------------------------------------
	// The audit cares about how many jawnos windows the page carries and which
	// scheduler work they keep alive, not just the frame rate.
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
			var hidden = !!el.hasAttribute('hidden');
			var minimized = el.getAttribute('view') === 'minimized' || style.display === 'none';
			if (hidden) { out.hidden++; }
			else if (minimized) { out.minimized++; }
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
	function timerSummary() {
		return {
			intervals: timerCounts.intervals, timeouts: timerCounts.timeouts, rafs: timerCounts.rafs,
			intervalRuns: timerStats.intervalRuns, timeoutRuns: timerStats.timeoutRuns, rafRuns: timerStats.rafRuns
		};
	}
	function surfaceName() {
		var ua = navigator.userAgent || '';
		try {
			if (window.JawnAdmin) { return 'app'; }
			if (window.__jawnQtShim || /QtWebEngine/.test(ua)) { return 'desktop-qt'; }
			if ((document.documentElement && document.documentElement.classList && document.documentElement.classList.contains('jawnos_webview'))
				|| (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.jawnos)) { return 'desktop-webkit'; }
			if (/Android/.test(ua) && /\bwv\b/.test(ua)) { return 'app'; }
		} catch (e) { /* no window */ }
		return 'browser';
	}
	function domNodeCount() {
		try { return document.getElementsByTagName('*').length; } catch (e) { return 0; }
	}

	window.jawnosWebuiDiagReport = function (rid, seconds) {
		rid = String(rid || '');
		if (!/^[A-Za-z0-9_\-]{4,80}$/.test(rid)) { return; }
		var secs = Number(seconds) || 4;
		if (!(secs >= 1)) { secs = 1; }
		if (secs > 15) { secs = 15; }
		var timersBefore = timerSummary();
		Promise.all([measureWindow(secs), snapshotStorage()]).then(function (all) {
			var win = all[0], store = all[1];
			var timersAfter = timerSummary();
			var snap = {
				at: Date.now(),
				href: String(location.origin || '') + String(location.pathname || ''),
				title: document.title,
				surface: surfaceName(),
				visibility: document.visibilityState, hidden: !!document.hidden,
				viewport: { width: window.innerWidth || 0, height: window.innerHeight || 0, dpr: window.devicePixelRatio || 1 },
				screen: { width: (window.screen && screen.width) || 0, height: (window.screen && screen.height) || 0 },
				userAgent: navigator.userAgent || '', platform: navigator.platform || '',
				hardware: {
					cores: navigator.hardwareConcurrency || null,
					deviceMemoryGb: navigator.deviceMemory || null
				},
				online: (typeof navigator.onLine === 'boolean') ? navigator.onLine : null,
				connection: (navigator.connection ? {
					effectiveType: navigator.connection.effectiveType || '',
					downlinkMbps: navigator.connection.downlink || null,
					rttMs: navigator.connection.rtt || null,
					saveData: !!navigator.connection.saveData
				} : null),
				fullscreen: !!(document.fullscreenElement || document.webkitFullscreenElement),
				windows: windowSummary(),
				timers: {
					intervals: timersAfter.intervals, timeouts: timersAfter.timeouts, rafs: timersAfter.rafs,
					intervalRuns: timersAfter.intervalRuns - timersBefore.intervalRuns,
					timeoutRuns: timersAfter.timeoutRuns - timersBefore.timeoutRuns,
					rafRuns: timersAfter.rafRuns - timersBefore.rafRuns,
					windowSeconds: secs
				},
				domNodes: domNodeCount(),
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

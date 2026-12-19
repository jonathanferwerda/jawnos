#!/usr/bin/env node
// Attach to a running jawnos-desktop (Qt WebEngine) DevTools port and report
// structured facts about the real Manager page.
//
//   node scripts/desktop_webui_probe.js [port] [--json] [--expr JS]...
//        [--screenshot FILE] [--timeout MS] [--settle MS] [--selftest]
//
// No Chromium is spawned and no picture is taken unless --screenshot is given:
// unlike scripts/webui_probe.js (which loads a fresh headless profile), this
// asks the page the person is actually looking at over its own DevTools port.
//
// Enable the port on the desktop shell once:
//   QTWEBENGINE_REMOTE_DEBUGGING=9222
// in ~/.config/jawnos/qt.env (the shell's gpu.prepare_env copies every key
// from that file into the environment before Qt WebEngine starts), then
// restart jawnos-desktop. Qt also accepts --remote-debugging-port=9222 in
// QTWEBENGINE_CHROMIUM_FLAGS. The endpoint is loopback only:
//   curl -s http://127.0.0.1:9222/json/list
//
// Read-only diagnostics: --expr evaluates one expression in the page, so do
// not use it to write app state or click through flows; writes go through the
// app's routes.
'use strict';

const fs = require('fs');

const DEFAULTS = { port: 9222, timeout: 8000, settle: 300 };

function usage() {
	return [
		'usage: node scripts/desktop_webui_probe.js [port] [options]',
		'',
		'  port                 Qt WebEngine DevTools port (default 9222)',
		'  --port N             the same, named',
		'  --json               print the report as JSON',
		'  --expr JS            evaluate one expression in the page and add it',
		'                       to the report (repeatable; read-only diagnostics)',
		'  --screenshot FILE    also capture a PNG of the page (opt-in)',
		'  --timeout MS         endpoint/CDP timeout (default 8000)',
		'  --settle MS          collect console/network events this long after',
		'                       attach before probing (default 300)',
		'  --selftest           check arg parsing/target pick/formatting only',
		'  --help               this text',
		'',
		'Enable the port first: put QTWEBENGINE_REMOTE_DEBUGGING=9222 in',
		'~/.config/jawnos/qt.env and restart jawnos-desktop, then check',
		'curl -s http://127.0.0.1:9222/json/list. See the skill',
		'desktop-webui-diagnostics and docs/AGENTS-web.md.',
	].join('\n');
}

function sleep(ms) {
	return new Promise(resolve => setTimeout(resolve, ms));
}

function parseArgs(argv) {
	const out = {
		port: DEFAULTS.port, timeout: DEFAULTS.timeout, settle: DEFAULTS.settle,
		json: false, expr: [], screenshot: '', selftest: false, help: false,
		bad: [],
	};
	let portGiven = false;
	for (let i = 0; i < argv.length; i++) {
		const a = argv[i];
		if (a === '--json') { out.json = true; continue; }
		if (a === '--selftest') { out.selftest = true; continue; }
		if (a === '--help' || a === '-h') { out.help = true; continue; }
		if (a === '--port' || a === '--timeout' || a === '--settle' || a === '--expr' || a === '--screenshot') {
			const val = i + 1 < argv.length ? argv[++i] : '';
			if (a === '--port') {
				const n = parseInt(val, 10);
				if (n > 0 && n < 65536) { out.port = n; portGiven = true; } else out.bad.push('--port');
			} else if (a === '--timeout') {
				const n = parseInt(val, 10);
				if (n > 0) out.timeout = n; else out.bad.push('--timeout');
			} else if (a === '--settle') {
				const n = parseInt(val, 10);
				if (n >= 0) out.settle = n; else out.bad.push('--settle');
			} else if (a === '--expr') {
				if (val) out.expr.push(String(val));
				else out.bad.push('--expr');
			} else {
				if (val) out.screenshot = String(val);
				else out.bad.push('--screenshot');
			}
			continue;
		}
		if (!portGiven && /^\d+$/.test(a)) {
			const n = parseInt(a, 10);
			if (n > 0 && n < 65536) { out.port = n; portGiven = true; continue; }
		}
		out.bad.push(a);
	}
	return out;
}

function pickTarget(list) {
	const pages = (Array.isArray(list) ? list : [])
		.filter(t => t && t.type === 'page' && t.webSocketDebuggerUrl);
	if (!pages.length) return null;
	const manager = pages.find(t => /\/manager(?:[/?#]|$)/.test(String(t.url || '')));
	if (manager) return manager;
	const loaded = pages.find(t => t.url && !/^about:blank$/i.test(String(t.url)));
	return loaded || pages[0];
}

function capValue(value, max) {
	const limit = max || 4000;
	let text;
	try { text = JSON.stringify(value); } catch (e) { text = String(value); }
	if (text === undefined) return null;
	if (text.length <= limit) return value;
	return { truncated: text.slice(0, limit) + '...' };
}

function capText(text, max) {
	const s = String(text === undefined ? '' : text);
	const limit = max || 1500;
	return s.length > limit ? s.slice(0, limit) + '...' : s;
}

// The page-side probe. Every collector is wrapped so a hostile page cannot
// throw the probe away; storage values under secret-looking keys are masked.
const PROBE_EXPR = `(async () => {
	const LIMIT = 25;
	const redact = (key, val) => {
		const k = String(key || '');
		if (/token|secret|pass|auth|api[-_]?key|credential|cookie|session|private/i.test(k)) return '***';
		const s = String(val === undefined || val === null ? '' : val);
		return s.length > 160 ? s.slice(0, 160) + '...' : s;
	};
	const dump = store => {
		const items = [];
		try {
			for (let i = 0; i < store.length && items.length < LIMIT; i++) {
				const k = store.key(i);
				items.push({ key: String(k), value: redact(k, store.getItem(k)) });
			}
		} catch (e) { return { items: items, error: String(e) }; }
		return { items: items };
	};
	const withTimeout = (p, ms) => Promise.race([
		Promise.resolve(p).catch(() => null),
		new Promise(res => setTimeout(() => res(null), ms))
	]);
	const ring = (window.__jawnosWebuiDiag && Array.isArray(window.__jawnosWebuiDiag.console))
		? window.__jawnosWebuiDiag.console : [];
	const hist = (window.__jawnosWebuiDiag && Array.isArray(window.__jawnosWebuiDiag.history))
		? window.__jawnosWebuiDiag.history : [];
	const videos = [];
	try {
		for (const v of Array.from(document.querySelectorAll('video')).slice(0, 5)) {
			videos.push({
				src: String(v.currentSrc || v.src || '').split('?')[0].slice(0, 200),
				paused: !!v.paused, ended: !!v.ended, muted: !!v.muted, readyState: v.readyState,
				currentTime: Math.round((Number(v.currentTime) || 0) * 100) / 100,
				duration: isFinite(v.duration) ? Math.round(Number(v.duration) * 100) / 100 : null,
				width: v.videoWidth || 0, height: v.videoHeight || 0
			});
		}
	} catch (e) {}
	const storage = {
		localStorage: { items: [] }, sessionStorage: { items: [] },
		cookieNames: [], cookieCount: 0,
		indexedDB: [], serviceWorkers: [], caches: [], estimate: null
	};
	try {
		try { storage.localStorage = dump(window.localStorage); }
		catch (e) { storage.localStorage = { items: [], error: String(e) }; }
		try { storage.sessionStorage = dump(window.sessionStorage); }
		catch (e) { storage.sessionStorage = { items: [], error: String(e) }; }
	} catch (e) {}
	try {
		const names = String(document.cookie || '').split(';')
			.map(x => x.split('=')[0].trim()).filter(Boolean);
		storage.cookieNames = names.slice(0, 30);
		storage.cookieCount = names.length;
	} catch (e) {}
	try {
		if (window.indexedDB && indexedDB.databases) {
			const dbs = await withTimeout(indexedDB.databases(), 1500);
			storage.indexedDB = (dbs || []).filter(d => d && d.name).slice(0, 12)
				.map(d => ({ name: String(d.name), version: d.version || null }));
		}
	} catch (e) { storage.indexedDBError = String(e); }
	try {
		if (navigator.serviceWorker && navigator.serviceWorker.getRegistrations) {
			const regs = await withTimeout(navigator.serviceWorker.getRegistrations(), 1500);
			storage.serviceWorkers = (regs || []).slice(0, 10).map(r => ({
				scope: String(r.scope || ''),
				active: r.active ? String(r.active.scriptURL || '') : ''
			}));
		}
	} catch (e) { storage.serviceWorkersError = String(e); }
	try {
		if (window.caches) {
			const keys = await withTimeout(caches.keys(), 1500);
			storage.caches = (keys || []).slice(0, 20).map(String);
		}
	} catch (e) { storage.cachesError = String(e); }
	try {
		if (navigator.storage && navigator.storage.estimate) {
			const est = await withTimeout(navigator.storage.estimate(), 1500);
			if (est) storage.estimate = { usageBytes: est.usage || 0, quotaBytes: est.quota || 0 };
		}
	} catch (e) {}
	let text = '';
	try { text = ((document.body && document.body.innerText) || '').replace(/\\s+/g, ' ').trim(); } catch (e) {}
	return {
		href: String(location.href || ''),
		title: String(document.title || ''),
		readyState: String(document.readyState || ''),
		nodes: document.querySelectorAll('*').length,
		hasStartMenu: !!document.getElementById('start_menu_toggle'),
		desktop: !!window.JawnDesktop,
		bridge: !!window.__jawnQtBridge,
		visibility: String(document.visibilityState || ''),
		userAgent: String(navigator.userAgent || '').slice(0, 240),
		qtEngine: String(navigator.userAgent || '').indexOf('QtWebEngine/') !== -1,
		text: text.slice(0, 1000),
		consoleRing: ring.slice(-40).map(e => ({
			t: e && e.t ? e.t : 0,
			level: String(e && e.level || ''),
			message: String(e && e.message || '')
		})),
		historyBuckets: hist.length,
		historyTail: hist.length ? hist[hist.length - 1] : null,
		videos: videos,
		storage: storage,
		lastDiagAt: (window.__jawnosWebuiDiagLast && window.__jawnosWebuiDiagLast.at) || 0
	};
})()`;

function formatText(rec) {
	const lines = [];
	lines.push('title: ' + (rec.title || '(empty)'));
	lines.push('url: ' + (rec.href || ''));
	lines.push('ready: ' + (rec.readyState || '?')
		+ '  nodes: ' + (rec.nodes || 0)
		+ '  start_menu: ' + (rec.hasStartMenu ? 'yes' : 'no')
		+ '  desktop: ' + (rec.desktop ? 'yes' : 'no')
		+ '  bridge: ' + (rec.bridge ? 'yes' : 'no')
		+ '  engine: ' + (rec.qtEngine ? 'qt-webengine' : 'other')
		+ '  visibility: ' + (rec.visibility || '?'));
	const txt = String(rec.text || '');
	if (txt) lines.push('visible text: ' + (txt.length > 400 ? txt.slice(0, 400) + '...' : txt));
	const ring = Array.isArray(rec.consoleRing) ? rec.consoleRing : [];
	const errs = ring.filter(e => e && e.level === 'error');
	const warns = ring.filter(e => e && e.level === 'warn');
	lines.push('console ring: ' + ring.length + ' entry(ies), ' + errs.length + ' error(s), ' + warns.length + ' warning(s)');
	for (const e of errs.slice(-8)) lines.push('  error: ' + String(e.message || '').slice(0, 300));
	for (const e of warns.slice(-5)) lines.push('  warn: ' + String(e.message || '').slice(0, 300));
	const ev = rec.attachEvents || {};
	const freshLines = []
		.concat((ev.exceptions || []).map(x => '  exception: ' + x))
		.concat((ev.consoleErrors || []).map(x => '  console error: ' + x))
		.concat((ev.badResponses || []).map(x => '  bad response: ' + x))
		.concat((ev.failedRequests || []).map(x => '  failed request: ' + x));
	if (freshLines.length) {
		lines.push('events during attach:');
		for (const l of freshLines.slice(0, 20)) lines.push(l);
	}
	const st = rec.storage || {};
	const ls = st.localStorage && Array.isArray(st.localStorage.items) ? st.localStorage.items : [];
	const ss = st.sessionStorage && Array.isArray(st.sessionStorage.items) ? st.sessionStorage.items : [];
	const idb = Array.isArray(st.indexedDB) ? st.indexedDB : [];
	const sw = Array.isArray(st.serviceWorkers) ? st.serviceWorkers : [];
	const caches = Array.isArray(st.caches) ? st.caches : [];
	lines.push('storage: localStorage ' + ls.length + ', sessionStorage ' + ss.length
		+ ', cookies ' + (st.cookieCount || 0)
		+ (Array.isArray(st.cookieNames) && st.cookieNames.length ? ' (' + st.cookieNames.join(', ') + ')' : '')
		+ ', indexedDB ' + idb.length + ', serviceWorkers ' + sw.length + ', caches ' + caches.length);
	for (const it of ls.slice(0, 10)) lines.push('  local ' + it.key + ' = ' + it.value);
	for (const it of ss.slice(0, 5)) lines.push('  session ' + it.key + ' = ' + it.value);
	for (const d of idb.slice(0, 8)) lines.push('  indexedDB ' + d.name + (d.version ? ' v' + d.version : ''));
	for (const r of sw.slice(0, 5)) lines.push('  serviceWorker ' + (r.scope || '') + ' active=' + (r.active || ''));
	if (st.estimate) lines.push('  storage estimate: used ' + st.estimate.usageBytes + 'B of ' + st.estimate.quotaBytes + 'B');
	const vids = Array.isArray(rec.videos) ? rec.videos : [];
	if (vids.length) {
		lines.push('videos: ' + vids.length);
		for (const v of vids) {
			lines.push('  - ' + (v.paused ? 'paused' : 'playing') + ' ' + v.width + 'x' + v.height
				+ ' at ' + v.currentTime + 's/' + (v.duration === null ? '?' : v.duration) + 's'
				+ ' readyState=' + v.readyState + ' ' + (v.src || ''));
		}
	}
	if (rec.historyBuckets) lines.push('frame history buckets: ' + rec.historyBuckets
		+ (rec.historyTail ? ' (last: ' + JSON.stringify(rec.historyTail) + ')' : ''));
	if (rec.lastDiagAt) lines.push('last webuiDiag snapshot: ' + rec.lastDiagAt);
	for (const x of rec.expr || []) {
		if (x.ok) lines.push('expr ' + x.expr + ' => ' + capText(JSON.stringify(x.value)));
		else lines.push('expr ' + x.expr + ' => error: ' + x.error);
	}
	if (rec.screenshot) lines.push('screenshot: ' + rec.screenshot);
	return lines.join('\n');
}

function selftest() {
	const fail = msg => { throw new Error('selftest: ' + msg); };
	const a = parseArgs(['9333', '--json', '--expr', '1+1', '--expr', 'window.probeVal']);
	if (a.port !== 9333 || !a.json || a.expr.length !== 2 || a.expr[0] !== '1+1' || a.bad.length) fail('parse args');
	const b = parseArgs([]);
	if (b.port !== 9222 || b.json || b.expr.length || b.bad.length) fail('defaults');
	const c = parseArgs(['--port', '9444', '--timeout', '1200', '--settle', '0']);
	if (c.port !== 9444 || c.timeout !== 1200 || c.settle !== 0) fail('named options');
	const list = [
		{ type: 'other', url: 'devtools://devtools/bundled/inspector.html', webSocketDebuggerUrl: 'ws://x' },
		{ type: 'page', url: 'about:blank', webSocketDebuggerUrl: 'ws://a' },
		{ type: 'page', url: 'https://127.0.0.1:3001/manager', webSocketDebuggerUrl: 'ws://b' },
	];
	if (pickTarget(list).webSocketDebuggerUrl !== 'ws://b') fail('prefers the manager page');
	if (pickTarget([{ type: 'page', url: 'about:blank', webSocketDebuggerUrl: 'ws://a' }]).webSocketDebuggerUrl !== 'ws://a') fail('falls back to a page');
	if (pickTarget([{ type: 'service_worker', url: 'x', webSocketDebuggerUrl: 'ws://s' }]) !== null) fail('no page means null');
	const text = formatText({
		ok: true, title: 'Desk', href: 'https://127.0.0.1:3001/manager', readyState: 'complete',
		nodes: 5, hasStartMenu: true, desktop: true, bridge: true, visibility: 'visible',
		qtEngine: true, text: 'hello',
		consoleRing: [{ level: 'error', message: 'boom' }],
		storage: { localStorage: { items: [{ key: 'k', value: 'v' }] }, sessionStorage: { items: [] } },
		videos: [], expr: [{ expr: '1+1', ok: true, value: 2 }],
	});
	if (!/title: Desk/.test(text) || !/start_menu: yes/.test(text) || !/engine: qt-webengine/.test(text)
		|| !/error: boom/.test(text) || !/expr 1\+1 => 2/.test(text)) fail('formats the report');
	console.log('selftest ok');
}

async function main() {
	const args = parseArgs(process.argv.slice(2));
	if (args.help) { console.log(usage()); return 0; }
	if (args.selftest) { selftest(); return 0; }
	if (args.bad.length) {
		console.error('desktop_webui_probe: bad argument(s): ' + args.bad.join(' '));
		console.error(usage());
		return 2;
	}

	const listUrl = 'http://127.0.0.1:' + args.port + '/json/list';
	const record = { ok: false, port: args.port, endpoint: listUrl };
	let ws = null;
	try {
		let list;
		try {
			const resp = await fetch(listUrl, { signal: AbortSignal.timeout(args.timeout) });
			if (!resp.ok) throw new Error('HTTP ' + resp.status);
			list = await resp.json();
		} catch (e) {
			throw new Error('no Qt WebEngine DevTools endpoint at ' + listUrl + ' (' + String(e && e.message || e) + '). '
				+ 'Start the desktop app with a debug port: add QTWEBENGINE_REMOTE_DEBUGGING=' + args.port
				+ ' to ~/.config/jawnos/qt.env and restart jawnos-desktop (or set it in the environment when launching it), then curl -s ' + listUrl);
		}
		const target = pickTarget(list);
		if (!target) throw new Error('DevTools at ' + listUrl + ' exposes no page target (is the Manager page loaded?)');
		record.target = { type: 'page', url: String(target.url || ''), title: String(target.title || '') };

		if (typeof WebSocket !== 'function') throw new Error('this node has no global WebSocket; use Node 22+, or Node 20 with --experimental-websocket (Debian\'s /usr/bin/node is v20)');
		ws = new WebSocket(target.webSocketDebuggerUrl);
		await new Promise((resolve, reject) => {
			const timer = setTimeout(() => reject(new Error('CDP socket open timed out')), args.timeout);
			ws.onopen = () => { clearTimeout(timer); resolve(); };
			ws.onerror = () => { clearTimeout(timer); reject(new Error('CDP socket failed to open')); };
		});

		let id = 0;
		const pending = new Map();
		const events = { consoleErrors: [], exceptions: [], badResponses: [], failedRequests: [] };
		const push = (arr, line, cap) => {
			const s = String(line || '').slice(0, 600);
			if (s && arr.length < (cap || 15)) arr.push(s);
		};
		ws.onmessage = ev => {
			let m;
			try { m = JSON.parse(ev.data); } catch (e) { return; }
			if (m.id && pending.has(m.id)) {
				const p = pending.get(m.id);
				pending.delete(m.id);
				clearTimeout(p.timer);
				if (m.error) p.reject(new Error(JSON.stringify(m.error)));
				else p.resolve(m.result);
				return;
			}
			if (!m.method) return;
			const p = m.params || {};
			if (m.method === 'Runtime.exceptionThrown') {
				const d = p.exceptionDetails || {};
				push(events.exceptions, (d.exception && d.exception.description) || d.text || 'exception');
			} else if (m.method === 'Runtime.consoleAPICalled' && p.type === 'error') {
				push(events.consoleErrors, (p.args || []).map(a => a.value !== undefined ? String(a.value) : (a.description || '')).join(' '));
			} else if (m.method === 'Log.entryAdded' && p.entry && p.entry.level === 'error') {
				push(events.consoleErrors, p.entry.text || '');
			} else if (m.method === 'Network.responseReceived') {
				const r = p.response || {};
				if ((r.status || 0) >= 400) push(events.badResponses, r.status + ' ' + (r.url || ''));
			} else if (m.method === 'Network.loadingFailed' && !p.canceled) {
				push(events.failedRequests, (p.errorText || 'failed') + ' ' + (p.requestId || ''));
			}
		};
		const call = (method, params, ms) => new Promise((resolve, reject) => {
			const mid = ++id;
			const timer = setTimeout(() => {
				pending.delete(mid);
				reject(new Error('CDP timeout: ' + method));
			}, ms || args.timeout);
			pending.set(mid, { resolve, reject, timer });
			ws.send(JSON.stringify({ id: mid, method, params: params || {} }));
		});
		const evaluate = async expression => {
			const r = await call('Runtime.evaluate', {
				expression, returnByValue: true, awaitPromise: true,
			}, Math.max(args.timeout, 20000));
			if (r && r.exceptionDetails) {
				const d = r.exceptionDetails;
				throw new Error((d.exception && d.exception.description) || d.text || 'page exception');
			}
			return r && r.result ? r.result.value : undefined;
		};

		await call('Runtime.enable');
		try { await call('Log.enable'); } catch (e) { /* optional */ }
		try { await call('Network.enable'); } catch (e) { /* optional */ }
		if (args.settle > 0) await sleep(args.settle);

		const probed = await evaluate(PROBE_EXPR);
		if (!probed || typeof probed !== 'object') throw new Error('the page returned no probe object');
		Object.assign(record, probed);
		record.attachEvents = events;
		record.expr = [];
		for (const expression of args.expr) {
			try {
				const value = await evaluate(expression);
				record.expr.push({ expr: expression, ok: true, value: capValue(value) });
			} catch (e) {
				record.expr.push({ expr: expression, ok: false, error: String(e && e.message || e) });
			}
		}
		if (args.screenshot) {
			try {
				const shot = await call('Page.captureScreenshot', { format: 'png' }, Math.max(args.timeout, 15000));
				if (!shot || !shot.data) throw new Error('no screenshot data');
				fs.writeFileSync(args.screenshot, Buffer.from(shot.data, 'base64'));
				record.screenshot = args.screenshot;
			} catch (e) {
				record.screenshotError = String(e && e.message || e);
			}
		}
		record.ok = true;
		try { ws.close(); } catch (e) { /* gone */ }
		if (args.json) console.log(JSON.stringify(record, null, 2));
		else console.log(formatText(record));
		return 0;
	} catch (e) {
		record.error = String(e && e.message || e);
		try { if (ws) ws.close(); } catch (err) { /* gone */ }
		if (args.json) console.log(JSON.stringify(record, null, 2));
		else console.error('desktop_webui_probe: ' + record.error);
		return 1;
	}
}

main().then(code => { process.exitCode = code; }).catch(e => {
	console.error('desktop_webui_probe: ' + String(e && e.message || e));
	process.exitCode = 1;
});

#!/usr/bin/env node
// Load one JawnOS WebUI page in headless Chromium and report what happened,
// for the Coding agent's webui verb (scripts/ -> subs::coding_webui_probe).
//
//   node webui_probe.js <ticketUrl> <outdir> <path> [waitMs]
//
// The URL is the live box-office ticket (mints the session and lands on the
// manager). `path` may be '' (stay where the ticket lands) or a path such as
// /manager or /manager/coding. Writes <outdir>/probe.json and, when the page
// drew, <outdir>/screenshot.png. Never throws to the shell: a failure is
// written as {"ok":false,"error":...} so the Perl caller can report it.
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn } = require('child_process');

const [ticketUrl, outdir, whereArg, waitArg] = process.argv.slice(2);
const where = whereArg || '';
const navWait = Math.max(800, Math.min(15000, parseInt(waitArg || '3200', 10) || 3200));

function sleep(ms) { return new Promise(r => setTimeout(r, ms)); }

function finish(payload, code) {
	try {
		fs.mkdirSync(outdir, { recursive: true });
		fs.writeFileSync(path.join(outdir, 'probe.json'), JSON.stringify(payload, null, 2));
	} catch (e) { /* the caller reports a missing probe.json */ }
	process.exit(code || 0);
}

function chromiumPath() {
	for (const p of [process.env.CHROMIUM, '/usr/bin/chromium', '/usr/bin/chromium-browser',
		'/usr/bin/google-chrome', '/snap/bin/chromium']) {
		if (p && fs.existsSync(p)) return p;
	}
	return '';
}

async function main() {
	if (!ticketUrl || !outdir) {
		finish({ ok: false, error: 'usage: webui_probe.js <ticketUrl> <outdir> <path> [waitMs]' }, 2);
	}
	const chrome = chromiumPath();
	if (!chrome) finish({ ok: false, error: 'chromium is not installed on this machine' });
	const profile = fs.mkdtempSync(path.join(os.tmpdir(), 'jawnos-webui-'));
	const args = [
		'--headless=new', '--no-sandbox', '--disable-gpu', '--disable-dev-shm-usage',
		'--ignore-certificate-errors', '--no-first-run', '--no-default-browser-check',
		'--disable-background-networking', '--disable-extensions', '--mute-audio',
		'--window-size=1440,900', '--remote-debugging-port=0',
		'--user-data-dir=' + profile, 'about:blank',
	];
	const child = spawn(chrome, args, { detached: true, stdio: 'ignore' });
	let ws = null;
	const cleanup = () => {
		try { if (ws) ws.close(); } catch (e) { /* gone */ }
		try { process.kill(-child.pid, 'SIGKILL'); } catch (e) { /* gone */ }
		try { child.kill('SIGKILL'); } catch (e) { /* gone */ }
		try { fs.rmSync(profile, { recursive: true, force: true }); } catch (e) { /* best effort */ }
	};
	let ticketOrigin = '';
	try { ticketOrigin = new URL(ticketUrl).origin; } catch (e) { ticketOrigin = ''; }
	const result = {
		ok: false, origin: ticketOrigin, path: where, finalUrl: '', title: '', readyState: '',
		nodes: 0, hasStartMenu: false, text: '', consoleErrors: [], consoleWarnings: [],
		consoleLogs: [], exceptions: [], failedRequests: [], badResponses: [], screenshot: '',
		network: [], performance: {}, storage: {},
	};
	try {
		let port = 0;
		const portFile = path.join(profile, 'DevToolsActivePort');
		for (let i = 0; i < 80; i++) {
			try {
				const txt = fs.readFileSync(portFile, 'utf8').split('\n');
				const n = parseInt(txt[0], 10);
				if (n > 0) { port = n; break; }
			} catch (e) { /* not up yet */ }
			await sleep(200);
		}
		if (!port) throw new Error('chromium did not open its debug port');

		let target = null;
		for (let i = 0; i < 40 && !target; i++) {
			try {
				const list = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
				target = list.find(t => t.type === 'page');
			} catch (e) { /* not up yet */ }
			if (!target) await sleep(200);
		}
		if (!target) throw new Error('chromium exposed no page target');

		ws = new WebSocket(target.webSocketDebuggerUrl);
		await new Promise((res, rej) => { ws.onopen = res; ws.onerror = () => rej(new Error('CDP socket failed')); });
		let id = 0;
		const pending = new Map();
		const events = [];
		const requestUrl = new Map();
		const netByReq = new Map();
		ws.onmessage = ev => {
			const m = JSON.parse(ev.data);
			if (m.id && pending.has(m.id)) {
				const p = pending.get(m.id);
				pending.delete(m.id);
				clearTimeout(p.timer);
				m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result);
			} else if (m.method) {
				events.push(m);
				const np = m.params || {};
				if (m.method === 'Network.requestWillBeSent' && np.request) {
					requestUrl.set(np.requestId, np.request.url || '');
					netByReq.set(np.requestId, {
						method: np.request.method || 'GET',
						url: np.request.url || '',
						start: Number(np.timestamp || 0),
						status: 0, type: np.type || '', mime: '', durationMs: null, bytes: null, failed: '',
					});
				} else if (m.method === 'Network.responseReceived') {
					const rec = netByReq.get(np.requestId);
					if (rec) {
						const r = np.response || {};
						rec.status = Number(r.status || 0);
						rec.type = np.type || rec.type;
						rec.mime = String(r.mimeType || '').slice(0, 80);
						if (rec.start && np.timestamp) rec.durationMs = Math.round((np.timestamp - rec.start) * 1000);
					}
				} else if (m.method === 'Network.loadingFinished') {
					const rec = netByReq.get(np.requestId);
					if (rec) {
						if (np.encodedDataLength !== undefined) rec.bytes = Number(np.encodedDataLength || 0);
						if (rec.start && np.timestamp) rec.durationMs = Math.round((np.timestamp - rec.start) * 1000);
					}
				} else if (m.method === 'Network.loadingFailed') {
					const rec = netByReq.get(np.requestId);
					if (rec) rec.failed = String(np.errorText || 'failed').slice(0, 120);
				}
			}
		};
		const call = (method, params, ms) => new Promise((res, rej) => {
			const mid = ++id;
			const timer = setTimeout(() => { pending.delete(mid); rej(new Error('CDP timeout: ' + method)); }, ms || 20000);
			pending.set(mid, { res: v => { clearTimeout(timer); res(v); }, rej: e => { clearTimeout(timer); rej(e); } });
			ws.send(JSON.stringify({ id: mid, method, params: params || {} }));
		});
		const evaluate = async expression => {
			const r = await call('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
			return r && r.result ? r.result.value : undefined;
		};

		await call('Page.enable');
		await call('Runtime.enable');
		await call('Log.enable');
		await call('Network.enable');
		try { await call('Performance.enable'); } catch (e) { /* optional */ }
		// The box-office ticket answers with a page whose script assigns
		// window.location to the manager's working port. A client redirect like
		// that leaves Page.navigate's reply hanging, so never wait on it: send
		// it with a short bound, then poll the page until it has a real location.
		const navigate = async url => {
			try { await call('Page.navigate', { url }, 4000); } catch (e) { /* client redirect */ }
		};
		const current = async () => {
			try { return await evaluate('JSON.stringify({href:location.href,title:document.title,ready:document.readyState})'); }
			catch (e) { return ''; }
		};
		await navigate(ticketUrl);
		let state = null;
		// The ticket page redirects through the working port and the manager shell
		// can take many seconds to paint; wait for a title (or the bound) rather
		// than a fixed short sleep.
		const deadline = Date.now() + Math.max(28000, navWait * 5);
		while (Date.now() < deadline) {
			await sleep(500);
			const raw = await current();
			if (!raw) continue;
			try { state = JSON.parse(raw); } catch (e) { state = null; }
			if (state && state.href && state.href !== 'about:blank' && !/\/box_office\//.test(state.href) && state.title) break;
		}
		await sleep(2500);
		const landedRaw = await current();
		let landed = null;
		try { landed = landedRaw ? JSON.parse(landedRaw) : null; } catch (e) { landed = null; }
		if (where && landed && landed.href) {
			try {
				const targetUrl = new URL(where, landed.href).href;
				const here = new URL(landed.href).href;
				if (targetUrl !== here) {
					await navigate(targetUrl);
					await sleep(3000);
				}
			} catch (e) { /* keep the ticket landing */ }
		}
		await sleep(1200);

		const mark = 0;
		const slice = events.slice(mark);
		const pushCap = (arr, item, cap) => { if (arr.length < cap) arr.push(item); return arr; };
		for (const ev of slice) {
			const p = ev.params || {};
			if (ev.method === 'Runtime.exceptionThrown') {
				const d = p.exceptionDetails || {};
				const text = (d.exception && d.exception.description) || d.text || 'exception';
				pushCap(result.exceptions, String(text).slice(0, 800), 15);
			} else if (ev.method === 'Runtime.consoleAPICalled') {
				const line = (p.args || []).map(a => a.value !== undefined ? String(a.value) : (a.description || a.type || '')).join(' ').slice(0, 800);
				if (p.type === 'error') pushCap(result.consoleErrors, line, 25);
				else if (p.type === 'warning') pushCap(result.consoleWarnings, line, 15);
				else pushCap(result.consoleLogs, `${p.type || 'log'}: ${line}`.slice(0, 600), 20);
			} else if (ev.method === 'Log.entryAdded') {
				const e = p.entry || {};
				const line = (e.text || '').slice(0, 800) + (e.url ? ` (${e.url}${e.lineNumber !== undefined ? ':' + e.lineNumber : ''})` : '');
				if (e.level === 'error') pushCap(result.consoleErrors, line, 25);
				else if (e.level === 'warning') pushCap(result.consoleWarnings, line, 15);
				else pushCap(result.consoleLogs, `${e.level || 'log'}: ${line}`.slice(0, 600), 20);
			} else if (ev.method === 'Network.loadingFailed') {
				if (!p.canceled) {
					const u = requestUrl.get(p.requestId) || '';
					pushCap(result.failedRequests, `${p.errorText || 'failed'}${u ? ' ' + u : ''}`.slice(0, 600), 20);
				}
			} else if (ev.method === 'Network.responseReceived') {
				const r = p.response || {};
				if ((r.status || 0) >= 400) {
					pushCap(result.badResponses, `${r.status} ${p.type || ''} ${(r.url || '').slice(0, 500)}`.trim(), 20);
				}
			}
		}

		const probe = await evaluate(`(() => {
			const body = document.body;
			const text = ((body && body.innerText) || '').replace(/\\s+/g, ' ').trim();
			return {
				href: location.href,
				title: document.title,
				readyState: document.readyState,
				nodes: document.querySelectorAll('*').length,
				hasStartMenu: !!document.getElementById('start_menu_toggle'),
				text: text.slice(0, 1400)
			};
		})()`);
		if (probe && typeof probe === 'object') {
			result.finalUrl = String(probe.href || '');
			result.title = String(probe.title || '');
			result.readyState = String(probe.readyState || '');
			result.nodes = Number(probe.nodes || 0);
			result.hasStartMenu = !!probe.hasStartMenu;
			result.text = String(probe.text || '');
		}

		// Every request the page made, with status, type, time and bytes. Data
		// URLs are dropped (they are inline payloads, not network traffic); the
		// rest are capped so one busy page cannot fill the probe record.
		const netList = [];
		for (const rec of netByReq.values()) {
			if (!rec.url || /^data:/i.test(rec.url)) continue;
			netList.push({
				method: rec.method, url: String(rec.url).slice(0, 400), status: rec.status,
				type: rec.type, mime: rec.mime, durationMs: rec.durationMs,
				bytes: rec.bytes, failed: rec.failed,
			});
			if (netList.length >= 120) break;
		}
		result.network = netList;

		// Performance: CDP metrics plus the page's own navigation/resource timing.
		try {
			const m = await call('Performance.getMetrics', {}, 5000);
			const metrics = {};
			for (const it of (m && m.metrics) || []) {
				if (it && typeof it.name === 'string') metrics[it.name] = Math.round(Number(it.value || 0) * 1000) / 1000;
			}
			result.performance.metrics = metrics;
		} catch (e) { /* optional */ }
		try {
			const perf = await evaluate(`(() => {
				const nav = (performance.getEntriesByType && performance.getEntriesByType('navigation') || [])[0];
				const res = (performance.getEntriesByType && performance.getEntriesByType('resource') || []);
				const mem = performance.memory || null;
				return {
					timing: nav ? {
						ttfbMs: Math.round(nav.responseStart || 0),
						domContentLoadedMs: Math.round(nav.domContentLoadedEventEnd || 0),
						loadEventMs: Math.round(nav.loadEventEnd || 0),
						durationMs: Math.round(nav.duration || 0),
						transferBytes: nav.transferSize || 0,
						decodedBytes: nav.decodedBodySize || 0
					} : null,
					resourceCount: res.length,
					slowestResources: res.slice().sort((a, b) => (b.duration || 0) - (a.duration || 0)).slice(0, 5)
						.map(r => ({ name: String(r.name || '').slice(0, 300), durationMs: Math.round(r.duration || 0), transferBytes: r.transferSize || 0 })),
					memory: mem ? { usedBytes: mem.usedJSHeapSize || 0, totalBytes: mem.totalJSHeapSize || 0, limitBytes: mem.jsHeapSizeLimit || 0 } : null
				};
			})()`);
			if (perf && typeof perf === 'object') {
				result.performance.timing = perf.timing || null;
				result.performance.resourceCount = perf.resourceCount || 0;
				result.performance.slowestResources = perf.slowestResources || [];
				result.performance.memory = perf.memory || null;
			}
		} catch (e) { /* optional */ }

		// Storage and installed browser state: localStorage/sessionStorage (values
		// under secret-looking keys are masked, everything is truncated),
		// IndexedDB database/store names with counts and a few sample keys,
		// Service Worker registrations, Cache Storage names and cookie names.
		try {
			const st = await evaluate(`(async () => {
				const redact = (key, val) => {
					const k = String(key || '');
					if (/token|secret|pass|auth|api[-_]?key|credential|cookie|session|private/i.test(k)) return '***';
					const s = String(val === undefined || val === null ? '' : val);
					return s.length > 200 ? s.slice(0, 200) + '...' : s;
				};
				const dump = store => {
					const out = [];
					try {
						for (let i = 0; i < store.length && out.length < 25; i++) {
							const k = store.key(i);
							out.push({ key: String(k), value: redact(k, store.getItem(k)) });
						}
					} catch (e) { /* unavailable */ }
					return out;
				};
				const out = {
					localStorage: [], sessionStorage: [], indexedDB: [],
					serviceWorkers: [], caches: [], cookieCount: 0, cookieNames: [],
				};
				try { out.localStorage = dump(window.localStorage); } catch (e) { out.localStorageError = String(e); }
				try { out.sessionStorage = dump(window.sessionStorage); } catch (e) { out.sessionStorageError = String(e); }
				try {
					if (window.indexedDB && indexedDB.databases) {
						const dbs = (await indexedDB.databases()).filter(d => d && d.name).slice(0, 12);
						for (const d of dbs) {
							const info = { name: String(d.name), version: d.version || null, stores: [] };
							await new Promise(resolve => {
								let done = false;
								const fin = () => { if (!done) { done = true; resolve(); } };
								const timer = setTimeout(fin, 2500);
								let rq;
								try { rq = indexedDB.open(String(d.name)); } catch (e) { clearTimeout(timer); fin(); return; }
								rq.onerror = () => { clearTimeout(timer); fin(); };
								rq.onblocked = () => { clearTimeout(timer); fin(); };
								rq.onsuccess = async () => {
									const db = rq.result;
									try {
										const names = Array.from(db.objectStoreNames || []).slice(0, 20);
										for (const name of names) {
											const stInfo = { name: String(name), count: null, keys: [] };
											await new Promise(res2 => {
												let done2 = false;
												const fin2 = () => { if (!done2) { done2 = true; res2(); } };
												const t2 = setTimeout(fin2, 1200);
												try {
													const tx = db.transaction(name, 'readonly');
													const os = tx.objectStore(name);
													const c = os.count();
													c.onsuccess = () => { stInfo.count = c.result || 0; };
													c.onerror = () => {};
													const cur = os.openCursor();
													cur.onsuccess = () => {
														const cursor = cur.result;
														if (!cursor) { clearTimeout(t2); fin2(); return; }
														try {
															const k = cursor.key;
															stInfo.keys.push(String(typeof k === 'string' ? k : JSON.stringify(k)).slice(0, 120));
														} catch (e) { /* key not printable */ }
														if (stInfo.keys.length >= 5) { clearTimeout(t2); fin2(); return; }
														try { cursor.continue(); } catch (e) { clearTimeout(t2); fin2(); }
													};
													cur.onerror = () => { clearTimeout(t2); fin2(); };
												} catch (e) { clearTimeout(t2); fin2(); }
											});
											info.stores.push(stInfo);
										}
									} catch (e) { /* unreadable */ }
									try { db.close(); } catch (e) {}
									clearTimeout(timer); fin();
								};
							});
							out.indexedDB.push(info);
						}
					}
				} catch (e) { out.indexedDBError = String(e); }
				try {
					if (navigator.serviceWorker && navigator.serviceWorker.getRegistrations) {
						const regs = await navigator.serviceWorker.getRegistrations();
						out.serviceWorkers = regs.slice(0, 10).map(r => ({
							scope: String(r.scope || ''),
							active: r.active ? String(r.active.scriptURL || '') : '',
							waiting: r.waiting ? String(r.waiting.scriptURL || '') : '',
							installing: r.installing ? String(r.installing.scriptURL || '') : '',
						}));
					}
				} catch (e) { out.serviceWorkersError = String(e); }
				try { if (window.caches) out.caches = (await caches.keys()).slice(0, 20).map(String); } catch (e) { out.cacheStorageError = String(e); }
				try {
					const names = String(document.cookie || '').split(';').map(x => x.split('=')[0].trim()).filter(Boolean);
					out.cookieCount = names.length;
					out.cookieNames = names.slice(0, 30);
				} catch (e) { /* cookies unavailable */ }
				return out;
			})()`);
			if (st && typeof st === 'object') result.storage = st;
			try {
				const ck = await call('Network.getAllCookies', {}, 5000);
				const list = Array.isArray(ck && ck.cookies) ? ck.cookies : [];
				result.storage.cookieCount = list.length;
				result.storage.cookieNames = list.slice(0, 30).map(c => String(c && c.name || '')).filter(Boolean);
			} catch (e) { /* keep document.cookie names */ }
		} catch (e) { result.storageError = String(e); }
		try {
			const shot = await call('Page.captureScreenshot', { format: 'png' }, 15000);
			if (shot && shot.data) {
				const file = path.join(outdir, 'screenshot.png');
				fs.writeFileSync(file, Buffer.from(shot.data, 'base64'));
				result.screenshot = file;
			}
		} catch (e) { /* no picture is not a failed probe */ }
		result.ok = true;
		cleanup();
		finish(result, 0);
	} catch (e) {
		result.error = String((e && e.message) || e);
		cleanup();
		finish(result, 0);
	}
}

main().catch(e => { finish({ ok: false, error: String((e && e.message) || e) }, 0); });

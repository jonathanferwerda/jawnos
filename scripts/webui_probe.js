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
		exceptions: [], failedRequests: [], badResponses: [], screenshot: '',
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
		ws.onmessage = ev => {
			const m = JSON.parse(ev.data);
			if (m.id && pending.has(m.id)) {
				const p = pending.get(m.id);
				pending.delete(m.id);
				clearTimeout(p.timer);
				m.error ? p.rej(new Error(JSON.stringify(m.error))) : p.res(m.result);
			} else if (m.method) {
				events.push(m);
				if (m.method === 'Network.requestWillBeSent' && m.params && m.params.request) {
					requestUrl.set(m.params.requestId, m.params.request.url || '');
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
			} else if (ev.method === 'Log.entryAdded') {
				const e = p.entry || {};
				const line = (e.text || '').slice(0, 800) + (e.url ? ` (${e.url}${e.lineNumber !== undefined ? ':' + e.lineNumber : ''})` : '');
				if (e.level === 'error') pushCap(result.consoleErrors, line, 25);
				else if (e.level === 'warning') pushCap(result.consoleWarnings, line, 15);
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

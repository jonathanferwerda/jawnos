// Chromium CDP smoke probe for the JawnOS QA UI layer.
//
//   node probe.js <debugPort> <urls.json> <outdir>
//
// Visits every URL in one page, collecting console errors, failed requests and
// 4xx assets, then evaluates a small accessibility/layout probe. Screenshots go
// to <outdir>/shots (PNG, then WebP when ImageMagick is present) and the result
// to <outdir>/ui.json.
//
// Chromium is used for breadth, not as the real engine: the desktop app is
// Qt WebEngine, and qa/ui/webkit_probe.py is the engine check. A page that
// passes here can still be wrong in Qt WebEngine.

const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');

const [port, urlsFile, outdir] = process.argv.slice(2);
if (!port || !urlsFile || !outdir) {
	console.error('usage: probe.js <debugPort> <urls.json> <outdir>');
	process.exit(2);
}
const urls = JSON.parse(fs.readFileSync(urlsFile, 'utf8'));
const shots = path.join(outdir, 'shots');
fs.mkdirSync(shots, { recursive: true });

const PROBE = `(() => {
	const vis = el => !!(el.offsetWidth || el.offsetHeight || el.getClientRects().length);
	const q = s => [...document.querySelectorAll(s)].filter(vis);
	const name = el => ((el.innerText || '').trim() || el.getAttribute('aria-label')
		|| el.getAttribute('title') || el.getAttribute('hint') || el.getAttribute('alt') || '');
	const buttons = q('button,[role="button"]');
	const inputs = q('input:not([type=hidden]),select,textarea');
	const links = q('a,button,[role="button"]');
	const rectOf = el => { const r = el.getBoundingClientRect();
		return [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)]; };
	const selectorOf = el => {
		if (el.id) { return '#' + el.id; }
		const parts = [];
		let node = el;
		while (node && node.nodeType === 1 && parts.length < 3) {
			let part = node.tagName.toLowerCase();
			const cls = typeof node.className === 'string' && node.className.trim()
				? node.className.trim().split(/\\s+/)[0].replace(/[^A-Za-z0-9_-]/g, '') : '';
			if (cls) { part += '.' + cls; }
			const parent = node.parentElement;
			if (parent) { part += ':nth-child(' + (Array.prototype.indexOf.call(parent.children, node) + 1) + ')'; }
			parts.unshift(part);
			node = parent;
		}
		return parts.join(' > ');
	};
	const helpNear = el => {
		let out = '';
		const ids = (el.getAttribute('aria-describedby') || '').trim();
		for (const id of (ids ? ids.split(/\\s+/) : [])) {
			const d = id && document.getElementById(id);
			if (d) { out += ' ' + (d.innerText || d.textContent || ''); }
		}
		const dataHelp = el.getAttribute('data-help');
		if (dataHelp) { out += ' ' + dataHelp; }
		const scope = el.parentElement || el;
		const near = scope.querySelector('.help, .hint, .help-text, [data-help]');
		if (near && near !== el && !near.contains(el)) { out += ' ' + (near.innerText || near.textContent || ''); }
		return out.replace(/\\s+/g, ' ').trim();
	};
	const controls = q('button,[role="button"],input:not([type=hidden]),select,textarea,a').slice(0, 400)
		.map(el => ({
			selector: selectorOf(el), tag: el.tagName.toLowerCase(), rect: rectOf(el),
			name: name(el).replace(/\\s+/g, ' ').trim(),
			placeholder: el.getAttribute('placeholder') || '',
			title: el.getAttribute('title') || '',
			description: helpNear(el),
		}));
	const nameSeen = {}, descSeen = {};
	for (const c of controls) {
		if (c.name) { const k = c.name.toLowerCase(); nameSeen[k] = (nameSeen[k] || 0) + 1; }
		if (c.description) { const k = c.description.toLowerCase(); descSeen[k] = (descSeen[k] || 0) + 1; }
	}
	const totalChars = controls.reduce((s, c) => s + c.description.length, 0);
	const maxChars = controls.reduce((m, c) => Math.max(m, c.description.length), 0);
	const parseColor = raw => {
		const m = /rgba?\\(\\s*([\\d.]+)[,\\s]+([\\d.]+)[,\\s]+([\\d.]+)(?:[,\\s/]+([\\d.]+))?\\s*\\)/.exec(String(raw || ''));
		if (!m) { return null; }
		const a = m[4] === undefined ? 1 : parseFloat(m[4]);
		return a > 0 ? { r: Math.round(+m[1]), g: Math.round(+m[2]), b: Math.round(+m[3]), a } : null;
	};
	const toHex = c => '#' + [c.r, c.g, c.b].map(v => (v < 16 ? '0' : '') + Math.max(0, Math.min(255, v)).toString(16)).join('');
	const toHsl = c => {
		const r = c.r / 255, g = c.g / 255, b = c.b / 255;
		const max = Math.max(r, g, b), min = Math.min(r, g, b), l = (max + min) / 2, d = max - min;
		let h = 0, s = 0;
		if (d > 0) {
			s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
			h = max === r ? ((g - b) / d + (g < b ? 6 : 0))
				: max === g ? ((b - r) / d + 2) : ((r - g) / d + 4);
			h *= 60;
		}
		return { h: Math.round(h), s: Math.round(s * 1000) / 1000, l: Math.round(l * 1000) / 1000 };
	};
	const colorMap = new Map(), bgCounts = new Map(), textCounts = new Map(), borderCounts = new Map();
	const bump = (m, raw) => { const c = parseColor(raw); if (c) { const v = toHex(c); m.set(v, (m.get(v) || 0) + 1); } };
	const addColor = raw => {
		const c = parseColor(raw);
		if (!c) { return; }
		const value = toHex(c);
		let e = colorMap.get(value);
		if (!e) {
			const hsl = toHsl(c);
			e = { value, count: 0, hue: hsl.h, saturation: hsl.s, lightness: hsl.l, neutral: hsl.s <= 0.15 ? 1 : 0 };
			colorMap.set(value, e);
		}
		e.count++;
	};
	const most = m => { let best = null, n = 0; for (const [k, v] of m) { if (v > n) { best = k; n = v; } } return best; };
	const luminance = raw => {
		const c = parseColor(raw) || { r: 255, g: 255, b: 255 };
		const ch = [c.r, c.g, c.b].map(v => { const x = v / 255;
			return x <= 0.03928 ? x / 12.92 : Math.pow((x + 0.055) / 1.055, 2.4); });
		return 0.2126 * ch[0] + 0.7152 * ch[1] + 0.0722 * ch[2];
	};
	const contrastOf = (a, b) => { const la = luminance(a), lb = luminance(b);
		return Math.round(((Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05)) * 100) / 100; };
	const effectiveBg = el => {
		let node = el;
		while (node && node.nodeType === 1) {
			const c = getComputedStyle(node).backgroundColor;
			if (parseColor(c)) { return c; }
			node = node.parentElement;
		}
		return 'rgb(255, 255, 255)';
	};
	const visibleEls = [document.body].concat(Array.prototype.slice.call(document.querySelectorAll('body *')))
		.filter(el => el && vis(el)).slice(0, 400);
	const pairs = [];
	for (const el of visibleEls) {
		const cs = getComputedStyle(el);
		addColor(cs.color); addColor(cs.backgroundColor);
		bump(textCounts, cs.color); bump(bgCounts, cs.backgroundColor);
		if (parseFloat(cs.borderTopWidth) > 0 && cs.borderTopStyle && cs.borderTopStyle !== 'none') {
			addColor(cs.borderColor); bump(borderCounts, cs.borderColor);
		}
		if (cs.outlineStyle && cs.outlineStyle !== 'none') { addColor(cs.outlineColor); }
		if ((el.innerText || '').trim()) {
			const bg = effectiveBg(el);
			pairs.push({ fg: cs.color, bg, ratio: contrastOf(cs.color, bg), selector: selectorOf(el) });
		}
	}
	const colors = Array.from(colorMap.values()).sort((a, b) => b.count - a.count);
	const distinct = colors.length;
	const satList = colors.map(c => c.saturation);
	const hueList = colors.filter(c => !c.neutral).map(c => c.hue);
	const accentColor = colors.filter(c => !c.neutral).sort((a, b) => b.saturation - a.saturation || b.count - a.count)[0];
	pairs.sort((a, b) => a.ratio - b.ratio);
	const contrastPairs = pairs.slice(0, 3).map(p => ({ foreground: p.fg, background: p.bg, ratio: p.ratio, selector: p.selector }));
	const focusVisible = (() => {
		let checked = false, found = false;
		for (const sheet of Array.from(document.styleSheets || [])) {
			let rules;
			try { rules = sheet.cssRules; } catch (e) { continue; }
			if (!rules) { continue; }
			checked = true;
			for (const rule of Array.from(rules)) {
				if (/:focus-visible\\b/.test((rule.selectorText || '') + ' ' + (rule.cssText || ''))) { found = true; }
			}
		}
		return checked ? found : null;
	})();
	const help = {
		controls, count: controls.length,
		withHelp: controls.filter(c => c.description).length,
		totalChars, maxChars,
		avgChars: controls.length ? Math.round((totalChars / controls.length) * 10) / 10 : 0,
		duplicateNames: controls.filter(c => c.name && nameSeen[c.name.toLowerCase()] > 1).length,
		duplicateDescriptions: controls.filter(c => c.description && descSeen[c.description.toLowerCase()] > 1).length,
		duplicateLabelHelp: controls.filter(c => c.name && c.description && c.name.toLowerCase() === c.description.toLowerCase()).length,
	};
	const palette = {
		colors, distinct,
		neutralRatio: distinct ? Math.round((colors.filter(c => c.neutral).length / distinct) * 1000) / 1000 : 0,
		saturation: { mean: satList.length ? Math.round((satList.reduce((s, v) => s + v, 0) / satList.length) * 1000) / 1000 : 0,
			max: satList.length ? Math.max.apply(null, satList) : 0 },
		hueSpread: { count: hueList.length, min: hueList.length ? Math.min.apply(null, hueList) : null,
			max: hueList.length ? Math.max.apply(null, hueList) : null },
		background: most(bgCounts), text: most(textCounts), border: most(borderCounts),
		accent: accentColor ? accentColor.value : null,
		contrast: { min: contrastPairs.length ? contrastPairs[0].ratio : null, pairs: contrastPairs },
		focusVisible,
	};
	return {
		help,
		palette,
		title: document.title,
		url: location.href,
		hasMenu: !!document.getElementById('start_menu_toggle'),
		buttons: buttons.length,
		unlabeled: buttons.filter(b => !name(b)).length,
		inputs: inputs.length,
		unlabeledInputs: inputs.filter(i => !((i.labels && i.labels.length)
			|| i.getAttribute('aria-label') || i.getAttribute('placeholder')
			|| i.getAttribute('title'))).length,
		imgsNoAlt: q('img').filter(i => !i.getAttribute('alt')).length,
		smallTargets: links.filter(e => { const r = e.getBoundingClientRect();
			return r.width > 0 && (r.width < 24 || r.height < 24); }).length,
		overflow: document.documentElement.scrollWidth > window.innerWidth + 2,
		nodes: document.querySelectorAll('*').length
	};
})()`;

const sleep = ms => new Promise(r => setTimeout(r, ms));

async function listTargets() {
	for (let i = 0; i < 40; i++) {
		try {
			const r = await fetch(`http://127.0.0.1:${port}/json/list`);
			const list = await r.json();
			const page = list.find(t => t.type === 'page');
			if (page) return page;
		} catch (e) { /* not up yet */ }
		await sleep(250);
	}
	throw new Error('no CDP page target');
}

async function main() {
	const target = await listTargets();
	const ws = new WebSocket(target.webSocketDebuggerUrl);
	await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });

	let id = 0;
	const pending = new Map();
	const events = [];
	ws.onmessage = e => {
		const m = JSON.parse(e.data);
		if (m.id && pending.has(m.id)) {
			const { res, rej } = pending.get(m.id);
			pending.delete(m.id);
			m.error ? rej(new Error(JSON.stringify(m.error))) : res(m.result);
		} else if (m.method) {
			events.push(m);
		}
	};
	const call = (method, params, ms) => new Promise((res, rej) => {
		const mid = ++id;
		const timer = setTimeout(() => {
			pending.delete(mid);
			rej(new Error('CDP timeout: ' + method));
		}, ms || 20000);
		pending.set(mid, {
			res: v => { clearTimeout(timer); res(v); },
			rej: e => { clearTimeout(timer); rej(e); },
		});
		ws.send(JSON.stringify({ id: mid, method, params: params || {} }));
	});

	await call('Page.enable');
	await call('Network.enable');
	await call('Runtime.enable');
	await call('Log.enable');

	const pages = [];
	for (const url of urls) {
		try {
		const mark = events.length;
		let mainStatus = null;
		let loadResolve;
		const loaded = new Promise(r => { loadResolve = r; });
		const timer = setTimeout(() => loadResolve('timeout'), 25000);
		const onLoad = () => loadResolve('load');
		// Page.loadEventFired arrives as an event; watch the shared buffer.
		const waiter = setInterval(() => {
			for (const ev of events.slice(mark)) {
				if (ev.method === 'Page.loadEventFired') { onLoad(); }
			}
		}, 100);
		await call('Page.navigate', { url });
		const how = await loaded;
		clearTimeout(timer);
		clearInterval(waiter);
		await sleep(1200);

		const mine = events.slice(mark);
		for (const ev of mine) {
			if (ev.method === 'Network.responseReceived'
				&& ev.params.type === 'Document' && mainStatus === null) {
				mainStatus = ev.params.response.status;
			}
		}
		let probe = {};
		try {
			const r = await call('Runtime.evaluate', {
				expression: PROBE, returnByValue: true, awaitPromise: true,
			});
			probe = r.result.value || {};
		} catch (e) { probe = { error: e.message }; }

		const consoleErrors = [];
		const failed = [];
		const badAssets = [];
		for (const ev of mine) {
			if (ev.method === 'Runtime.exceptionThrown') {
				consoleErrors.push(ev.params.exceptionDetails.exception?.description
					|| ev.params.exceptionDetails.text || 'exception');
			}
			if (ev.method === 'Log.entryAdded' && ev.params.entry.level === 'error') {
				consoleErrors.push(ev.params.entry.text);
			}
			if (ev.method === 'Runtime.consoleAPICalled' && ev.params.type === 'error') {
				consoleErrors.push((ev.params.args || []).map(a => a.value ?? a.description).join(' '));
			}
			if (ev.method === 'Network.loadingFailed'
				&& !String(ev.params.errorText || '').includes('ERR_ABORTED')) {
				failed.push(ev.params.errorText || 'failed');
			}
			if (ev.method === 'Network.responseReceived'
				&& ev.params.response.status >= 400
				&& ['Script', 'Stylesheet', 'Image', 'Font'].includes(ev.params.type)) {
				badAssets.push(`${ev.params.type} ${ev.params.response.status} ${ev.params.response.url}`);
			}
		}

		const slug = url.replace(/^https?:\/\/[^/]+/, '').replace(/[^A-Za-z0-9]+/g, '_') || 'root';
		let shot = null;
		try {
			const r = await call('Page.captureScreenshot', { format: 'png' });
			const png = path.join(shots, slug + '.png');
			fs.writeFileSync(png, Buffer.from(r.data, 'base64'));
			shot = png;
			try {
				const webp = path.join(shots, slug + '.webp');
				execFileSync('magick', [png, '-quality', '80', webp], { stdio: 'ignore' });
				fs.unlinkSync(png);
				shot = webp;
			} catch (e) { /* keep the PNG */ }
		} catch (e) { /* no shot */ }

		pages.push({
			url, how, status: mainStatus, probe,
			consoleErrors: consoleErrors.slice(0, 20),
			failed: failed.slice(0, 20),
			badAssets: badAssets.slice(0, 20),
			shot,
		});
		} catch (e) {
			// One page (store, say) must not lose the seven already captured.
			pages.push({ url, error: e.message });
		}
		// write after every page: a later hang must not lose the earlier evidence.
		// Write then rename, so a kill mid-write cannot leave invalid JSON.
		const tmp = path.join(outdir, 'ui.json.tmp');
		fs.writeFileSync(tmp, JSON.stringify({ engine: 'chromium', pages }, null, 1));
		fs.renameSync(tmp, path.join(outdir, 'ui.json'));
	}

	ws.close();
	const out = { engine: 'chromium', pages };
	const tmpOut = path.join(outdir, 'ui.json.tmp');
	fs.writeFileSync(tmpOut, JSON.stringify(out, null, 1));
	fs.renameSync(tmpOut, path.join(outdir, 'ui.json'));
	console.log(JSON.stringify({ pages: pages.length }));
	// The CDP socket can keep the loop alive after close(); do not wait for it.
	process.exit(0);
}

main().catch(e => { console.error('probe: ' + e.message); process.exit(1); });

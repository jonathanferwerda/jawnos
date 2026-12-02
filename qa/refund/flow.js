// qa/refund/flow.js - drive the refund form in headless Chromium.
//
//   node flow.js <managerUrl> <expenseUuid> <incomeUuid> <vendor> <category> <account> <chromium>
//
// Opens the fixture category app, chooses Type Refund, searches the whole house
// for the fixture vendor, selects the expense original and then the income
// original, and verifies the filled figures, the recommended account/category
// and the direction the ledger will use. It never presses Save.
'use strict';

const { spawn } = require('child_process');
const net = require('net');

const [url, expenseUuid, incomeUuid, vendor, category, account, chromium] = process.argv.slice(2);
if (!url || !expenseUuid || !incomeUuid || !vendor || !category || !account || !chromium) {
	console.error('usage: flow.js <url> <expenseUuid> <incomeUuid> <vendor> <category> <account> <chromium>');
	process.exit(2);
}

const sleep = ms => new Promise(r => setTimeout(r, ms));

function freePort() {
	return new Promise((resolve, reject) => {
		const s = net.createServer();
		s.on('error', reject);
		s.listen(0, '127.0.0.1', () => {
			const p = s.address().port;
			s.close(() => resolve(p));
		});
	});
}

async function pageTarget(port) {
	for (let i = 0; i < 60; i++) {
		try {
			const r = await fetch('http://127.0.0.1:' + port + '/json/list');
			const list = await r.json();
			const page = list.find(t => t.type === 'page');
			if (page) return page;
		} catch (e) { /* not up yet */ }
		await sleep(250);
	}
	throw new Error('no CDP page target');
}

async function main() {
	const port = await freePort();
	const profile = '/tmp/refund_qa_' + process.pid;
	const chrome = spawn(chromium, [
		'--headless=new', '--no-sandbox', '--disable-gpu',
		'--ignore-certificate-errors', '--remote-debugging-port=' + port,
		'--user-data-dir=' + profile, 'about:blank',
	], { stdio: 'ignore' });
	const kill = () => { try { chrome.kill('SIGKILL'); } catch (e) {} };
	process.on('exit', kill);

	const target = await pageTarget(port);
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
		} else if (m.method) { events.push(m); }
	};
	const call = (method, params, ms) => new Promise((res, rej) => {
		const mid = ++id;
		const timer = setTimeout(() => { pending.delete(mid); rej(new Error('CDP timeout: ' + method)); }, ms || 30000);
		pending.set(mid, { res: v => { clearTimeout(timer); res(v); }, rej: e => { clearTimeout(timer); rej(e); } });
		ws.send(JSON.stringify({ id: mid, method, params: params || {} }));
	});
	const evaluate = async expression => {
		const r = await call('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true });
		return r.result.value;
	};

	await call('Page.enable');
	await call('Runtime.enable');
	await call('Log.enable');
	await call('Page.navigate', { url }, 60000);
	await sleep(2500);

	const boot = await evaluate(`(async () => {
		const sleep = ms => new Promise(r => setTimeout(r, ms));
		const t0 = Date.now();
		while (Date.now() - t0 < 15000) {
			if (typeof appointmentGrabber === 'function' && document.getElementById('start_menu_toggle')) {
				return { ok: true, href: location.href };
			}
			await sleep(200);
		}
		return { ok: false, href: location.href, body: (document.body && document.body.innerText || '').slice(0, 200) };
	})()`);
	if (!boot.ok) {
		console.log(JSON.stringify({ ok: false, stage: 'boot', boot }, null, 2));
		return 1;
	}

	const result = await evaluate(`(async () => {
		const sleep = ms => new Promise(r => setTimeout(r, ms));
		const waitFor = async (fn, ms) => { const t0 = Date.now(); while (Date.now() - t0 < ms) { const v = fn(); if (v && v.length) return v; await sleep(100); } return null; };
		const app = ${JSON.stringify(category)};
		const vendor = ${JSON.stringify(vendor)};
		const account = ${JSON.stringify(account)};
		appointmentGrabber(app, Date.now());
		const w = await waitFor(() => $('.appointment[app="' + app + '"]'), 15000);
		if (!w) return { error: 'app window did not open', app: app };
		if (!w.find('.app_details').first().is(':visible')) {
			w.find('.app_act.reset[app="' + app + '"]').first().trigger('click');
		}
		const movement = await waitFor(() => w.find('.app_details .movement'), 10000);
		if (!movement) return { error: 'no movement select' };
		movement.val('refund').trigger('change');
		const find = await waitFor(() => w.find('.refund_find'), 15000);
		if (!find) return { error: 'refund form did not render' };
		await sleep(700);
		const line = find.closest('.purchase_details');
		const v = a => line.find('[attribute="' + a + '"]').val();
		const read = () => ({
			vendor: v('vendor'), item: v('item'),
			amount: v('amount'), tax: v('tax'), total: v('total'),
			account: w.find('.app_details select.account').val(),
			category: line.find('.refund_category').val(),
			direction: line.find('.refund_direction').val(),
			plusminus: line.find('.plusminus').is(':visible')
		});
		const pick = async uuid => {
			find.val(vendor).trigger('input');
			let opt = $();
			const t0 = Date.now();
			while (Date.now() - t0 < 6000) {
				opt = line.find('.refund_of option[value="' + uuid + '"]');
				if (opt.length) break;
				await sleep(150);
			}
			if (!opt.length && typeof transactionRefundFind === 'function') {
				transactionRefundFind(line, vendor);
				const t1 = Date.now();
				while (Date.now() - t1 < 5000) {
					opt = line.find('.refund_of option[value="' + uuid + '"]');
					if (opt.length) break;
					await sleep(150);
				}
			}
			if (!opt.length) return { error: 'original not in search', uuid: uuid, values: line.find('.refund_of option').map(function () { return $(this).val(); }).get() };
			line.find('.refund_of').val(uuid).trigger('change');
			await sleep(400);
			return read();
		};
		const expense = await pick(${JSON.stringify(expenseUuid)});
		if (expense.error) return expense;
		const income = await pick(${JSON.stringify(incomeUuid)});
		if (income.error) return income;
		return { ok: true, expense: expense, income: income };
	})()`);

	result.href = boot.href;
	result.consoleErrors = [];
	for (const ev of events) {
		if (ev.method === 'Runtime.exceptionThrown') {
			result.consoleErrors.push(ev.params.exceptionDetails.exception?.description || ev.params.exceptionDetails.text || 'exception');
		}
		if (ev.method === 'Log.entryAdded' && ev.params.entry.level === 'error') {
			result.consoleErrors.push(ev.params.entry.text);
		}
	}

	const e = result.expense || {};
	const i = result.income || {};
	const checks = {
		expense_vendor: e.vendor === vendor,
		expense_item: e.item === 'qa_item',
		expense_amount: e.amount === '10.00',
		expense_tax: e.tax === '1.30',
		expense_total: e.total === '11.30',
		expense_account: e.account === account,
		expense_category: e.category === category,
		expense_direction_in: e.direction === 'in',
		plusminus_hidden: e.plusminus === false,
		income_vendor: i.vendor === vendor,
		income_amount: i.amount === '20.00',
		income_tax: i.tax === '0.00',
		income_total: i.total === '20.00',
		income_account: i.account === account,
		income_category: i.category === category,
		income_direction_out: i.direction === 'out',
		no_console_errors: result.consoleErrors.length === 0,
	};
	result.checks = checks;
	result.pass = !!result.ok && Object.values(checks).every(Boolean);
	console.log(JSON.stringify(result, null, 2));
	kill();
	return result.pass ? 0 : 1;
}

main().then(code => process.exit(code)).catch(err => {
	console.error('FAIL', err && err.stack || err);
	process.exit(1);
});

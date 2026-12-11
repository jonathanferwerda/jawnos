/* [[js-split]]
   market.js is part 1. The rest live in market/ in name order:
     01_tabs_and_receipts.js  - list/vendor/filter tabs, receipt chooser/panel and scan feeds
   /js/manager/bundle.js concatenates the index and these parts.
   [[/js-split]] */
// The Market app: the shopping side of the warehouse. A vendors dropdown scopes
// the list, the Shopping List tab holds what to buy (each row a need/want dial,
// Enter adds an item), and the Shopping tab reads the same list through a
// needs/wants/all filter. The server pushes marketReload() on every change.
//
// Today Shopping reads this house's own list. The planned shape is one library
// of what every reachable House has for sale - each row naming the peer that
// offers it - while the Store's Selling view stays this house's own stock.
// One Market window, one view slot: its tab, vendor, list and the scan session
// it owns. The shopping list itself, carts, receipts and settings are the
// house's records and stay shared, so two windows see the same list while each
// keeps its own view of it.
var marketWindows = {};
var marketCurrent = '';

function marketNewState() {
	return {
		id: '',
		tab: 'list',
		filter: 'all',
		vendor: '',
		list: '',
		scanSession: null,
		scanPollTimer: null,
		scanRapid: false,
		scanHouseDevices: [],
		scanCancelling: ''
	};
}

// Resolve the `.wind` a node lives in, or the window an id / timestamp names.
// A bare `#market_body` is ambiguous once two windows are open, so nothing here
// falls back to the document for it.
function marketWind(el) {
	var node = null;
	if (el && el.jquery) { node = el[0] || null; }
	else if (el && el.nodeType) { node = el; }
	else if (typeof el === 'string' || typeof el === 'number') {
		var key = String(el);
		node = document.getElementById(key) || document.getElementById('window_' + key);
	}
	if (node) {
		if (node.classList && node.classList.contains('wind')) { return $(node); }
		var owner = node.closest ? node.closest('.wind') : null;
		if (owner) { return $(owner); }
	}
	var script = document.currentScript;
	if (script && script.closest) {
		var own = script.closest('.wind');
		if (own) { return $(own); }
	}
	return $();
}

// The Market window in front, for an entry point handed no element.
function marketFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="market"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="market"]').last();
}

function marketWindowFor(el) {
	var w = marketWind(el);
	if (w.length) { return w; }
	var active = document.activeElement;
	if (active) {
		w = marketWind(active);
		if (w.length) { return w; }
	}
	return marketFrontWindow();
}

function marketState(win) {
	var w = marketWind(win);
	var id = w.length ? (w.attr('id') || '') : '';
	if (!id) { return null; }
	if (!marketWindows[id]) {
		var st = marketNewState();
		st.id = id;
		marketWindows[id] = st;
	}
	marketCurrent = id;
	return marketWindows[id];
}

// A selector inside one window. A leading `#` uses the window element's own
// query, because two windows repeat the inner ids on purpose.
function marketSelect(win, selector) {
	var w = marketWind(win);
	if (!w.length) { return $(); }
	if (selector.charAt(0) === '#') { return $(w[0].querySelectorAll(selector)); }
	return w.find(selector);
}

// The window id inside the rendered shell string (window_maker's id is numeric).
function marketWindowIdFromHtml(html) {
	var match = /id=["'](window_\d+)["']/.exec(String(html || ''));
	return match ? match[1] : '';
}

// A remembered choice is one page-wide key while a single Market is open, and
// one key per window once a second is open, so two views do not overwrite each
// other's list or scanner.
function marketListChoiceKey(win) {
	var w = marketWind(win);
	return ($('.wind[app="market"]').length > 1 && w.length) ? 'marketListChoice_' + w.attr('id') : 'marketListChoice';
}
function marketScanDeviceKey(win) {
	var w = marketWind(win);
	return ($('.wind[app="market"]').length > 1 && w.length) ? 'marketScanDevice_' + w.attr('id') : 'marketScanDevice';
}

$(document).on('click', '.market_toggle', function() {
	marketOpener();
});

function marketOpener(timestamp) {
	timestamp = timestamp || Date.now();
	$.ajax({
		url: '/manager/market/refresh',
		type: 'POST',
		data: { timestamp: timestamp },
		success: function(response) {
			var id = marketWindowIdFromHtml(response && response.window);
			windowMaker(response.window);
			var win = id ? $('#' + id) : $('.wind[app="market"]').last();
			var st = marketState(win);
			if (!st) { return; }
			st.tab = 'list';
			st.filter = 'all';
			st.vendor = '';
			// the list a person last shopped is the one they come back to
			try { st.list = localStorage.getItem(marketListChoiceKey(win)) || ''; } catch (e) { st.list = ''; }
			// at a shop the applicable list (or the only one) opens ready
			var nearby = marketSelect(win, '#market_nearby .market_nearby_list');
			if (nearby.length === 1) {
				st.list = nearby.attr('list');
				try { localStorage.setItem(marketListChoiceKey(win), st.list); } catch (e) {}
			}
			marketApply(win);
		}
	});
}

// The server pushes this the moment the list changes, so every open Market
// window stays live instead of waiting for a reopen. Each window keeps its own
// tab, vendor and list while the fresh body replaces only its own markup.
function marketReload() {
	var wins = $('.wind[app="market"]');
	if (!wins.length) { return; }
	wins.each(function() {
		var w = $(this);
		if (!w.length) { return; }
		$.get('/manager/market', { timestamp: Date.now() }, function(response) {
			if (!w.length || !w.parent().length) { return; }
			var fresh = $('<div></div>').append(response.html || '').find('#market_body');
			if (!fresh.length) { return; }
			marketSelect(w, '#market_body').replaceWith(fresh);
			marketApply(w);
		}, 'json');
	});
}

// Show the active tab, recall the vendor and filter, and hide rows the vendor or
// the needs/wants filter excludes.
function marketApply(win) {
	var w = marketWind(win) || marketFrontWindow();
	var st = marketState(w);
	if (!st) { return; }
	var body = marketSelect(w, '#market_body');
	if (!body.length) { return; }
	body.find('#market_list_panel').toggle(st.tab === 'list');
	body.find('#market_shopping').toggle(st.tab === 'shopping');
	body.find('#market_vendor').val(st.vendor);
	body.find('#market_filter').val(st.filter);
	body.find('#market_list').val(st.list);
	body.find('.market_row').each(function() {
		var r = $(this);
		var vendor_ok = (st.vendor === '') || (r.attr('data-vendor') === st.vendor);
		var list_ok = (st.list === '') || (r.attr('data-list') === st.list);
		var kind_ok = true;
		if (r.closest('#market_shopping_rows').length) {
			kind_ok = (st.filter === 'all') || (r.attr('data-kind') === st.filter);
		}
		r.toggle(vendor_ok && list_ok && kind_ok);
	});
	body.find('#market_cart_count').text(body.find('#market_list_rows .market_row[data-cart="1"]').length);
}

// Enter always adds an item (no shift-for-newline here), like Notes.
$(document).on('keydown', '#market_item_input', function(e) {
	if (e.key === 'Enter') {
		e.preventDefault();
		marketAdd(this);
	}
});

$(document).on('click', '#market_item_add', function() {
	marketAdd(this);
});

function marketAdd(el) {
	var win = marketWindowFor(el);
	var st = marketState(win);
	var input = marketSelect(win, '#market_item_input');
	var text = input.val();
	if (!st || text === undefined || text.replace(/\s/g, '') === '') { return; }
	$.post('/manager/market/item_add', { text: text, vendor: st.vendor, list: st.list, timestamp: Date.now() }, function() {
		input.val('');
	});
}

$(document).on('change', '.market_kind', function() {
	$.post('/manager/market/item_kind', { uuid: $(this).attr('uuid'), kind: $(this).val(), timestamp: Date.now() });
});

$(document).on('click', '.market_delete', function() {
	$.post('/manager/market/item_delete', { uuid: $(this).attr('uuid'), timestamp: Date.now() });
});

// The tick and the cart, and the two ways out: Checkout turns the cart into
// purchases, Cancel empties it back onto the list.
$(document).on('click', '.market_pick', function() {
	var r = $(this).closest('.market_row');
	$.post('/manager/market/item_flag', { uuid: $(this).attr('uuid'), flag: 'pick', on: (r.attr('data-picked') === '1' ? 0 : 1), timestamp: Date.now() });
});

$(document).on('click', '.market_cart', function() {
	var r = $(this).closest('.market_row');
	$.post('/manager/market/item_flag', { uuid: $(this).attr('uuid'), flag: 'cart', on: (r.attr('data-cart') === '1' ? 0 : 1), timestamp: Date.now() });
});

$(document).on('click', '#market_cancel', function() {
	$.post('/manager/market/cancel', { timestamp: Date.now() });
});

$(document).on('click', '#market_checkout', function() {
	var st = marketState(marketWindowFor(this));
	var vendor = st ? st.vendor : '';
	var list = st ? st.list : '';
	$.post('/manager/market/checkout', { vendor: vendor, list: list, timestamp: Date.now() }, function(response) {
		if (response && response.transaction) { marketCheckoutOpen(response.transaction); }
	}, 'json');
});

// Checkout leaves the money side to a person: open the list's category with its
// expense transaction filled from the cart, so the amounts (and the quantity and
// packaging) can be checked and saved by hand. The stored run is re-stamped just
// before the retrieve: opening the movement runs the form's own saver, which
// would otherwise see an empty form and drop it.
function marketCheckoutOpen(t) {
	if (!t || !t.app) { return; }
	var app = t.app;
	var stored = t.storage ? JSON.stringify(t.storage) : '';
	if (stored) { transactionDraftSeed(app, stored); }
	appointmentGrabber(app, Date.now());
	var tries = 0;
	var iv = setInterval(function() {
		var w = $('.appointment[app="' + app + '"]');
		if (!w.length) { if (++tries > 20) { clearInterval(iv); } return; }
		clearInterval(iv);
		// reset opens the form; a form already open must not be toggled shut
		if (!w.find('.app_details').first().is(':visible')) {
			w.find('.app_act.reset[app="' + app + '"]').first().trigger('click');
		}
		setTimeout(function() {
			var m = w.find('.app_details .movement');
			if (m.length) { m.val('expense').trigger('change'); }
			var fill = function() {
				if (stored) { transactionDraftSeed(app, stored); }
				if (t.account) { w.find('.app_details .account').val(t.account); }
				if (typeof transactionStorageRetriever === 'function') { transactionStorageRetriever(app); }
				// the receipt's own moment, so Save records the day it was printed
				var details = w.find('.app_details');
				if (t.timestamp || t.when) {
					// a left-over Ago would override the receipt on the server
					w.find('.ago').val('');
					if (t.timestamp) { details.attr('receipt_timestamp', t.timestamp); }
					if (t.when) { details.attr('receipt_when', t.when); }
					if (t.uuid) { details.attr('receipt_uuid', t.uuid); }
				}
				// The paper's tax and the vendor's Save policy ride with the form,
				// so the delta bar and the Save check work before any edit.
				if (t.receipt_tax !== undefined && t.receipt_tax !== null) { details.attr('receipt_tax', t.receipt_tax); }
				if (t.receipt_total !== undefined && t.receipt_total !== null) { details.attr('receipt_total', t.receipt_total); }
				if (t.tax_policy) { details.attr('tax_policy', t.tax_policy); }
				if (typeof txReceiptPaint === 'function') { txReceiptPaint(details); }
				if (typeof txTaxDeltaPaint === 'function') { txTaxDeltaPaint(details); }
				if (typeof transactionStorageSaver === 'function') { transactionStorageSaver(app); }
			};
			setTimeout(fill, 800);
			setTimeout(fill, 1600);
		}, 500);
	}, 300);
}

$(document).on('click', '#market_scan', function() { marketScan(this); });

// The phone (or the local bridge) hands a code here. A session on this machine
// collects it; a phone's session forwards it to the machine that started it.
window.jawnScanResult = function(code) {
	if (window.marketPhoneSession) { marketPhoneResult(code); return; }
	if (!code) { return; }
	var win = marketWindowFor();
	marketBarcode(code, win);
	var st = marketState(win);
	if (st && st.scanRapid && window.JawnScan && typeof window.JawnScan.scan === 'function') {
		setTimeout(function() { if (st.scanRapid) { window.JawnScan.scan(); } }, 450);
	}
};

// Record one code in the active session; the server resolves it and keeps it for
// the Done press. With no session, the old one-shot add still works.
function marketBarcode(code, win) {
	var w = marketWind(win) || marketFrontWindow();
	var st = marketState(w);
	if (st && st.scanSession && st.scanSession.uuid) {
		$.post('/manager/market/scan/collect', { session: st.scanSession.uuid, barcode: code, timestamp: Date.now() }, function(response) {
			if (response && response.item) { marketScanSessionRefresh(w); }
		}, 'json');
		return;
	}
	$.post('/manager/market/scan', { barcode: code, list: st ? st.list : '', vendor: st ? st.vendor : '', timestamp: Date.now() });
}

// The phone side of a session: post the code to our own server (which forwards
// it to the peer that owns the session), then re-open the scanner for the next.
function marketPhoneResult(code) {
	if (!window.marketPhoneSession) { return; }
	if (!code) {
		$.post('/manager/market/scan/collect', { session: window.marketPhoneSession, origin_machine: window.marketPhoneOrigin, device_id: window.marketPhoneDeviceId || '', stop: 1, timestamp: Date.now() });
		window.marketPhoneSession = '';
		window.marketPhoneRapid = false;
		return;
	}
	$.post('/manager/market/scan/collect', { session: window.marketPhoneSession, origin_machine: window.marketPhoneOrigin, device_id: window.marketPhoneDeviceId || '', barcode: code, timestamp: Date.now() }, function() {
		if (window.marketPhoneRapid) {
			setTimeout(function() {
				if (!window.marketPhoneRapid) { return; }
				if (window.JawnScan && typeof window.JawnScan.scan === 'function') { window.JawnScan.scan(); }
				else { window.marketPhoneCamera({ session: window.marketPhoneSession, origin_machine: window.marketPhoneOrigin, rapid: true }); }
			}, 450);
		}
	});
}

window.marketScanArrived = function() {
	var b = marketSelect(marketFrontWindow(), '#market_scan');
	if (!b.length) { return; }
	b.css('background-color', 'green');
	setTimeout(function() { b.css('background-color', ''); }, 1200);
};

// Scan a barcode. The machine remembers the device it used last (a phone, say)
// and starts there at once; with no memory it offers this machine and the house.
function marketScan(el) {
	var win = marketWindowFor(el);
	var st = marketState(win);
	if (!st) { return; }
	$.get('/manager/market/cameras', {
		timestamp: Date.now(),
		browser_tab_id: sessionStorage.getItem('browser_tab_id') || ''
	}, function(response) {
		var devices = (response && response.devices) || [];
		st.scanHouseDevices = devices;
		var remembered = null;
		try { remembered = JSON.parse(localStorage.getItem(marketScanDeviceKey(win)) || 'null'); } catch (e) { remembered = null; }
		if (remembered && remembered.kind === 'local') { marketScanBegin({ kind: 'local', label: 'this machine' }, win); return; }
		if (remembered && remembered.kind === 'remote') {
			var pick = null;
			devices.forEach(function(d) { if (d.machine === remembered.machine) { pick = d; } });
			if (pick) { marketScanBegin({ kind: 'remote', machine: pick.machine, browser_tab_id: pick.browser_tab_id, label: pick.label }, win); return; }
		}
		marketScanChooser(devices, win);
	}, 'json').fail(function() { marketScanChooser([], win); });
}

function marketScanHere(win) {
	var st = marketState(win);
	if (!st) { return; }
	if (window.JawnScan && typeof window.JawnScan.scan === 'function') {
		st.scanRapid = true;
		window.JawnScan.scan();
		return;
	}
	if ('BarcodeDetector' in window && navigator.mediaDevices && navigator.mediaDevices.getUserMedia) {
		st.scanRapid = true;
		marketScanCamera(win);
		return;
	}
	marketBarcodePrompt(win);
}

// A code typed by hand, in the app rather than the browser's own prompt (which
// wears the page URL and looks nothing like the rest of the house).
function marketBarcodePrompt(win) {
	var w = marketWind(win) || marketFrontWindow();
	marketReceiptPanel('<div style="padding:18px;max-width:560px;margin:0 auto;">'
		+ '<div style="font-size:22px;font-weight:700;">A code</div>'
		+ '<div style="margin-top:12px;display:flex;gap:8px;">'
		+ '<input id="market_barcode_typed" type="text" placeholder="Barcode / product code" style="flex:1 1 auto;font-size:18px;padding:6px;">'
		+ '<button id="market_barcode_typed_go" style="font-size:17px;padding:8px 14px;">Add</button>'
		+ '</div>'
		+ '<div style="margin-top:12px;"><button id="market_scan_chooser_close" style="font-size:15px;">Cancel</button></div>'
		+ '</div>', w);
	marketSelect(w, '#market_barcode_typed').focus();
}

$(document).on('keydown', '#market_barcode_typed', function(e) {
	if (e.key === 'Enter') { e.preventDefault(); var w = marketWindowFor(this); marketSelect(w, '#market_barcode_typed_go').trigger('click'); }
});

$(document).on('click', '#market_barcode_typed_go', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	var code = marketSelect(win, '#market_barcode_typed').val();
	if (code) { marketBarcode(code, win); }
	if (st && st.scanSession) { marketScanSessionShow(st.scanSession, win); }
	else { marketReceiptPanel(undefined, win); }
});

function marketScanChooser(devices, win) {
	var w = marketWind(win) || marketFrontWindow();
	var h = '<div style="padding:18px;max-width:560px;margin:0 auto;">'
		+ '<div style="font-size:22px;font-weight:700;margin-bottom:12px;">Scan a barcode</div>'
		+ '<div style="display:flex;gap:8px;flex-wrap:wrap;align-items:center;">'
		+ '<select id="market_scan_device" style="font-size:17px;padding:6px;flex:1 1 220px;"><option value="local">This machine</option>';
	devices.forEach(function(d) {
		h += '<option value="' + marketEsc(d.browser_tab_id) + '" data-machine="' + marketEsc(d.machine || '') + '">' + marketEsc(d.label) + '</option>';
	});
	h += '</select> <button id="market_scan_remote_go" style="font-size:17px;padding:8px 14px;">Start scanning</button>'
		+ '</div>'
		+ '<div style="margin-top:14px;"><button id="market_scan_chooser_close" style="font-size:15px;">Cancel</button></div>'
		+ '<div style="margin-top:10px;font-size:14px;opacity:.65;">The chosen device opens its own scanner and the reads collect here; Done puts them on the list.</div>'
		+ '</div>';
	marketReceiptPanel(h, w);
}

$(document).on('click', '#market_scan_chooser_close', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	if (st && st.scanSession) { marketScanSessionShow(st.scanSession, win); }
	else { marketReceiptPanel(undefined, win); }
});

$(document).on('click', '#market_scan_remote_go', function() {
	var win = marketWindowFor(this);
	var selected = marketSelect(win, '#market_scan_device option:selected');
	var value = selected.val();
	var device;
	if (value === 'local') { device = { kind: 'local', label: 'this machine' }; }
	else { device = { kind: 'remote', machine: selected.attr('data-machine') || '', browser_tab_id: value, label: selected.text() }; }
	marketReceiptPanel(undefined, win);
	marketScanBegin(device, win);
});

// Start a session: the server tells a remote device to begin, and a local one is
// opened here; either way the session page lists what was read.
function marketScanBegin(device, win) {
	var w = marketWind(win) || marketFrontWindow();
	var st = marketState(w);
	if (!st) { return; }
	st.scanSession = null;
	localStorage.setItem(marketScanDeviceKey(w), JSON.stringify(device));
	marketReceiptPanel('<div style="padding:18px;font-size:18px;">Starting the scanner...</div>', w);
	$.post('/manager/market/scan/session/start', {
		device: JSON.stringify(device), list: st.list, vendor: st.vendor, timestamp: Date.now()
	}, function(response) {
		if (!response || !response.session) {
			marketReceiptPanel('<div style="padding:18px;">The scan could not start. <button id="market_receipt_close">Close</button></div>', w);
			return;
		}
		st.scanSession = response.session;
		marketScanSessionShow(response.session, w);
		marketScanSessionPoll(response.session.uuid, w);
		// a computer with a webcam is read by zbar on the server, so the session
		// page itself is the live view; otherwise open the browser's own scanner
		if (device.kind === 'local' && !response.session.camera) { marketScanHere(w); }
	}, 'json');
}

function marketScanSessionShow(s, win) {
	var w = marketWind(win) || marketFrontWindow();
	var h = '<div style="padding:10px;font-size:18px;">';
	h += '<div style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">'
		+ '<b id="market_scan_session_heading"></b>'
		+ '<span id="market_scan_session_count" style="opacity:.6;font-size:14px;">' + (s.count || 0) + '</span>'
		+ '<span style="flex:1 1 auto;"></span>'
		+ '<button id="market_scan_session_done">Done</button>'
		+ '<button id="market_scan_session_cancel">Cancel</button>'
		+ '</div>';
	h += '<div id="market_scan_session_devices" style="margin-top:4px;font-size:14px;"></div>';
	// the picker stays here even after a device is chosen, so a second input can
	// join the run (a phone beside the webcam) or the machine can be switched
	h += '<div style="margin-top:6px;display:flex;gap:6px;align-items:center;">'
		+ '<select id="market_scan_session_device" style="font-size:15px;flex:1 1 200px;">' + marketScanDeviceOptions(w) + '</select>'
		+ '<button id="market_scan_session_device_add" style="font-size:15px;">Add input</button>'
		+ '</div>';
	h += '<div id="market_scan_session_note" style="font-size:14px;opacity:.65;margin-top:4px;"></div>';
	h += '<div id="market_scan_session_items" style="margin-top:8px;">';
	(s.items || []).forEach(function(it) { h += marketScanItemRow(it); });
	h += '</div></div>';
	marketReceiptPanel(h, w);
	marketScanSessionDevicesShow(s, w);
	marketScanDevicesLoad(w, function() {
		var sel = marketSelect(w, '#market_scan_session_device');
		if (!sel.length) { return; }
		var current = sel.val();
		sel.html(marketScanDeviceOptions(w));
		if (current && sel.find('option[value="' + current + '"]').length) { sel.val(current); }
	});
}

function marketScanDeviceOptions(win) {
	var st = marketState(win);
	var h = '<option value="">Add another input...</option>';
	h += '<option value="local">This machine</option>';
	((st && st.scanHouseDevices) || []).forEach(function(d) {
		h += '<option value="' + marketEsc(d.browser_tab_id) + '" data-machine="' + marketEsc(d.machine || '') + '">' + marketEsc(d.label) + '</option>';
	});
	return h;
}

// The house camera list, for a session page opened without it (a reload, or a
// remembered device that started straight away).
function marketScanDevicesLoad(win, done) {
	var w = marketWind(win) || marketFrontWindow();
	var st = marketState(w);
	if (!st) { if (done) { done(); } return; }
	if ((st.scanHouseDevices || []).length) { if (done) { done(); } return; }
	$.get('/manager/market/cameras', {
		timestamp: Date.now(),
		browser_tab_id: sessionStorage.getItem('browser_tab_id') || ''
	}, function(response) {
		st.scanHouseDevices = (response && response.devices) || [];
		if (done) { done(); }
	}, 'json').fail(function() { if (done) { done(); } });
}

// The inputs on this run: one chip each, with a way to stop just that one.
function marketScanSessionDevicesShow(s, win) {
	var w = marketWind(win) || marketFrontWindow();
	var devs = (s && s.devices) || [];
	var box = marketSelect(w, '#market_scan_session_devices');
	if (!box.length) { return; }
	if (!devs.length) {
		box.html('<span style="opacity:.6;">No input is scanning - add one below.</span>');
	}
	else {
		var h = '<span style="opacity:.65;">Scanning:</span> ';
		devs.forEach(function(d) {
			h += '<span style="display:inline-block;border:1px solid var(--line);border-radius:10px;padding:1px 6px;margin:2px 4px 2px 0;">'
				+ marketEsc(d.label || 'Device')
				+ ' <button class="market_scan_device_remove" data-id="' + marketEsc(d.id || '') + '" style="font-size:12px;padding:0 4px;" title="Stop this input">x</button></span>';
		});
		box.html(h);
	}
	var heading = 'Scanning';
	if (devs.length === 1) { heading = 'Scanning on ' + (devs[0].label || 'this machine'); }
	else if (devs.length > 1) { heading = 'Scanning on ' + devs.length + ' inputs'; }
	marketSelect(w, '#market_scan_session_heading').text(heading);
	marketSelect(w, '#market_scan_session_note').text((s && s.camera ? 'The webcam is reading as you go; ' : '')
		+ 'Scan as many as you like; Done puts them on the list, Cancel throws them away.');
}

$(document).on('click', '#market_scan_session_device_add', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	var selected = marketSelect(win, '#market_scan_session_device option:selected');
	var value = selected.val();
	if (!st || !value) { return; }
	var device;
	if (value === 'local') { device = { kind: 'local', label: 'this machine' }; }
	else { device = { kind: 'remote', machine: selected.attr('data-machine') || '', browser_tab_id: value, label: selected.text() }; }
	$.post('/manager/market/scan/session/device/add', { device: JSON.stringify(device), timestamp: Date.now() }, function(response) {
		if (!response || !response.session) { return; }
		st.scanSession = response.session;
		marketScanSessionDevicesShow(response.session, win);
		marketSelect(win, '#market_scan_session_device').val('');
		if (value === 'local' && !response.session.camera) { marketScanHere(win); }
	}, 'json');
});

$(document).on('click', '.market_scan_device_remove', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	var id = $(this).attr('data-id') || '';
	if (!st || !id) { return; }
	$.post('/manager/market/scan/session/device/remove', { id: id, timestamp: Date.now() }, function(response) {
		if (!response || !response.session) { return; }
		st.scanSession = response.session;
		marketScanSessionDevicesShow(response.session, win);
	}, 'json');
});

function marketScanItemRow(it) {
	var name = it.formatted || it.item || it.code;
	var h = '<div class="market_scan_item" data-code="' + marketEsc(it.code) + '" style="border-bottom:1px solid var(--line);padding:5px;font-size:17px;">'
		+ '<b>' + marketEsc(name) + '</b>';
	if (it.raw_formatted && it.raw_formatted.toLowerCase() !== String(name).toLowerCase()) {
		h += ' <span style="font-size:13px;opacity:.55;">' + marketEsc(it.raw_formatted) + '</span>';
	}
	h += ' <span style="font-size:13px;opacity:.5;float:right;">' + marketEsc(it.code) + '</span></div>';
	return h;
}

function marketScanSessionRefresh(win) {
	var w = marketWind(win) || marketFrontWindow();
	var st = marketState(w);
	if (!st || !st.scanSession || !st.scanSession.uuid) { return; }
	$.get('/manager/market/scan/session', { timestamp: Date.now() }, function(s) {
		if (!s || !st.scanSession || s.uuid !== st.scanSession.uuid) { return; }
		st.scanSession = s;
		var box = marketSelect(w, '#market_scan_session_items');
		if (!box.length) { clearInterval(st.scanPollTimer); return; }
		if (s.status === 'cancelled') {
			clearInterval(st.scanPollTimer);
			st.scanRapid = false;
			marketReceiptPanel('<div style="padding:18px;font-size:18px;">Scan stopped. <button id="market_receipt_close">Close</button></div>', w);
			return;
		}
		if (s.status === 'done') { clearInterval(st.scanPollTimer); marketReceiptPanel(undefined, w); return; }
		box.empty();
		(s.items || []).forEach(function(it) { box.append(marketScanItemRow(it)); });
		marketSelect(w, '#market_scan_session_count').text(s.count || 0);
		marketScanSessionDevicesShow(s, w);
	}, 'json');
}

function marketScanSessionPoll(uuid, win) {
	var w = marketWind(win) || marketFrontWindow();
	var st = marketState(w);
	if (!st) { return; }
	if (st.scanPollTimer) { clearInterval(st.scanPollTimer); }
	st.scanPollTimer = setInterval(function() { marketScanSessionRefresh(w); }, 1000);
}

$(document).on('click', '#market_scan_session_done', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	if (!st) { return; }
	clearInterval(st.scanPollTimer);
	st.scanRapid = false;
	$.post('/manager/market/scan/session/done', { timestamp: Date.now() }, function() {
		st.scanSession = null;
		marketReceiptPanel(undefined, win);
	});
});

$(document).on('click', '#market_scan_session_cancel', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	if (!st) { return; }
	clearInterval(st.scanPollTimer);
	st.scanRapid = false;
	$.post('/manager/market/scan/session/cancel', { timestamp: Date.now() }, function() {
		st.scanSession = null;
		marketReceiptPanel(undefined, win);
	});
});

// The phone side of a scan session: the Google scanner (via JawnScan) opens as
// if the phone had pressed Scan, each read goes back to the machine that started
// the session, and the scanner re-opens for the next one until the person backs
// out or the computer cancels.
window.marketPhoneCamera = function(opts) {
	opts = opts || {};
	window.marketPhoneSession = opts.session || '';
	window.marketPhoneOrigin = opts.origin_machine || '';
	window.marketPhoneDeviceId = opts.device_id || '';
	window.marketPhoneRapid = !!opts.rapid;
	if (window.JawnScan && typeof window.JawnScan.scan === 'function') {
		window.JawnScan.scan();
		return;
	}
	if (document.getElementById('market_phone_camera')) { return; }
	var everything = $('#everything');
	everything.hide();
	$('<div id="market_phone_camera" style="position:fixed;left:0;top:0;width:100%;height:100%;z-index:99999;background:#000;">'
		+ '<video id="market_phone_video" playsinline muted style="width:100%;height:100%;object-fit:cover;"></video>'
		+ '<button id="market_phone_cancel" style="position:absolute;top:12px;right:12px;font-size:18px;">Cancel</button>'
		+ '<div id="market_phone_hint" style="position:absolute;bottom:24px;left:0;width:100%;text-align:center;color:#fff;font-size:18px;">Point at the barcode</div>'
		+ '</div>').appendTo('body');
	var done = false;
	var stream = null;
	var iv = null;
	var finish = function(code) {
		if (done) { return; }
		done = true;
		if (iv) { clearInterval(iv); }
		if (stream) { stream.getTracks().forEach(function(t) { t.stop(); }); }
		$('#market_phone_camera').remove();
		everything.show();
		marketPhoneResult(code || '');
	};
	$('#market_phone_cancel').on('click', function() { finish(''); });
	if (!(navigator.mediaDevices && navigator.mediaDevices.getUserMedia)) {
		$('#market_phone_hint').text('This browser cannot open the camera.');
		return;
	}
	navigator.mediaDevices.getUserMedia({ video: { facingMode: 'environment' } }).then(function(s) {
		stream = s;
		var v = document.getElementById('market_phone_video');
		v.srcObject = s;
		v.play();
		var detector = null;
		try { detector = ('BarcodeDetector' in window) ? new BarcodeDetector() : null; } catch (e) { detector = null; }
		if (!detector) {
			// no in-browser reader: hand it to the app's own scanner
			finish('');
			if (window.JawnScan && typeof window.JawnScan.scan === 'function') { window.JawnScan.scan(); }
			else { jawnosAlertText('This browser cannot read barcodes.'); }
			return;
		}
		iv = setInterval(function() {
			detector.detect(v).then(function(codes) {
				if (codes && codes.length && codes[0].rawValue) { finish(codes[0].rawValue); }
			}).catch(function() {});
		}, 400);
		setTimeout(function() { if (!done) { finish(''); } }, 30000);
	}).catch(function() {
		$('#market_phone_hint').text('The camera could not be opened.');
	});
};

window.marketPhoneScanStop = function() {
	window.marketPhoneRapid = false;
	window.marketPhoneSession = '';
	window.marketPhoneDeviceId = '';
	// put the app's own scanner sheet away when the page is still running
	if (window.JawnScan && typeof window.JawnScan.close === 'function') {
		try { window.JawnScan.close(); } catch (e) {}
	}
};

function marketScanCamera(win) {
	var w = marketWind(win) || marketFrontWindow();
	var st = marketState(w);
	navigator.mediaDevices.getUserMedia({ video: { facingMode: 'environment' } }).then(function(stream) {
		var video = document.createElement('video');
		video.setAttribute('playsinline', 'playsinline');
		video.setAttribute('muted', 'muted');
		video.srcObject = stream;
		var done = false;
		var stop = function() { if (!done) { done = true; clearInterval(iv); stream.getTracks().forEach(function(t) { t.stop(); }); } };
		var detector;
		try { detector = new window.BarcodeDetector(); } catch (e) { detector = null; }
		if (!detector) { stop(); marketBarcodePrompt(w); return; }
		video.play();
		var iv = setInterval(function() {
			detector.detect(video).then(function(codes) {
				if (codes && codes.length && codes[0].rawValue) {
					var code = codes[0].rawValue;
					stop();
					marketBarcode(code, w);
					if (st && st.scanRapid) { setTimeout(function() { marketScanCamera(w); }, 400); }
				}
			}).catch(function() {});
		}, 400);
		setTimeout(stop, 30000);
	}).catch(function() {
		marketBarcodePrompt(w);
	});
}



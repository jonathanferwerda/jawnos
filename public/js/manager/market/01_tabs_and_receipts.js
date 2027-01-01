$(document).on('click', '.market_tab', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	if (!st) { return; }
	st.tab = $(this).attr('tab');
	marketApply(win);
});

$(document).on('change', '#market_vendor', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	if (!st) { return; }
	st.vendor = $(this).val();
	marketApply(win);
});

$(document).on('change', '#market_list', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	if (!st) { return; }
	st.list = $(this).val();
	try { localStorage.setItem(marketListChoiceKey(win), st.list); } catch (e) {}
	marketApply(win);
});

$(document).on('click', '.market_nearby_list', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	if (!st) { return; }
	st.list = $(this).attr('list');
	try { localStorage.setItem(marketListChoiceKey(win), st.list); } catch (e) {}
	marketApply(win);
});

$(document).on('change', '#market_filter', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	if (!st) { return; }
	st.filter = $(this).val();
	marketApply(win);
});

// Shops at: the learned links between a list and the shops it is shopped at.
// The section is an explicit editor over market_lists (the same setting
// market_lists_touch_vendor learns from adding an item with a vendor and a
// list), so an edit changes the Here: lists and a vendor's place at once.
$(document).on('click', '#market_shops_open', function() {
	var win = marketWindowFor(this);
	marketSelect(win, '#market_shops').show();
});

$(document).on('click', '#market_shops_close', function() {
	var win = marketWindowFor(this);
	marketSelect(win, '#market_shops').hide();
});

function marketShopsRead(win) {
	var raw = marketSelect(win, '#market_shops').attr('data-shops-at') || '{}';
	var data;
	try { data = JSON.parse(raw); } catch (e) { data = {}; }
	return (data && typeof data === 'object' && !Array.isArray(data)) ? data : {};
}

// Change one list's vendor links, remember the new map on the section, and
// write it through the same setting route the rest of the app uses.
function marketShopsSave(win, listKey, change) {
	var box = marketSelect(win, '#market_shops');
	var row = marketSelect(win, '.market_shops_row').filter(function() { return $(this).attr('data-list') === listKey; });
	if (!row.length) { return; }
	var data = marketShopsRead(win);
	data[listKey] = (data[listKey] && typeof data[listKey] === 'object') ? data[listKey] : {};
	data[listKey].name = data[listKey].name || row.attr('data-name') || listKey;
	data[listKey].vendors = (data[listKey].vendors && typeof data[listKey].vendors === 'object') ? data[listKey].vendors : {};
	change(data[listKey].vendors);
	var encoded = JSON.stringify(data);
	box.attr('data-shops-at', encoded);
	settingSetter({ app: 'market', setting: 'market_lists', value: encoded, force: true });
}

$(document).on('click', '.market_shops_add', function() {
	var win = marketWindowFor(this);
	var row = $(this).closest('.market_shops_row');
	var listKey = row.attr('data-list') || '';
	var sel = row.find('.market_shops_vendor');
	var vendor = sel.val() || '';
	if (!listKey || !vendor) { return; }
	var label = sel.find('option:selected').text();
	marketShopsSave(win, listKey, function(vendors) { vendors[vendor] = 1; });
	sel.find('option').filter(function() { return $(this).val() === vendor; }).prop('disabled', true);
	sel.val('');
	row.find('.market_shops_none').remove();
	var chip = $('<span class="market_shops_chip"></span>').attr('data-vendor', vendor)
		.css({ display: 'inline-block', border: '1px solid var(--line)', borderRadius: '10px', padding: '1px 6px', margin: '2px 4px 2px 0' })
		.text(label + ' ');
	var remove = $('<button class="market_shops_remove"></button>').attr('data-list', listKey).attr('data-vendor', vendor)
		.attr('title', jawnosT('Remove this shop from the list')).css({ fontSize: '12px', padding: '0 4px' }).text('x');
	chip.append(remove);
	row.find('.market_shops_chips').append(chip);
});

$(document).on('click', '.market_shops_remove', function() {
	var win = marketWindowFor(this);
	var row = $(this).closest('.market_shops_row');
	var listKey = row.attr('data-list') || '';
	var vendor = $(this).attr('data-vendor') || '';
	if (!listKey || !vendor) { return; }
	var chip = $(this).closest('.market_shops_chip');
	marketShopsSave(win, listKey, function(vendors) { delete vendors[vendor]; });
	chip.remove();
	row.find('.market_shops_vendor option').filter(function() { return $(this).val() === vendor; }).prop('disabled', false);
	if (!row.find('.market_shops_chip').length) {
		row.find('.market_shops_chips').append($('<span class="market_shops_none"></span>')
			.css({ opacity: '.6', fontSize: '14px' }).text(jawnosT('No shops linked yet.')));
	}
});

// Read a receipt. The scanner (the ADF takes the whole receipt in one pass) or a
// photo yields one or more pages; the server reads them with the vision model and
// hands back the lines, shown for a confirm before any of it is written. Adding
// to cart links the lines into the list in the cart, so Checkout still writes the
// purchases - the same two steps as a shopping run.
$(document).on('click', '#market_receipt', function() { marketReceiptChooser(this); });

function marketReceiptScanFeed(feed, scan_id, win) {
	var w = marketWind(win) || marketFrontWindow();
	var st = marketState(w);
	if (!st) { return; }
	scan_id = String(scan_id || (Date.now() + String(Math.floor(Math.random() * 1000000))));
	st.scanCancelling = '';
	marketReceiptPanel('<div style="padding:10px;font-size:20px;">Scanning... '
		+ '<button id="market_scan_cancel" scan_id="' + scan_id + '">Cancel</button>'
		+ '<div id="market_scan_log" style="font-size:19px;opacity:.85;margin-top:8px;min-height:1.4em;"></div>'
		+ '<div id="market_scan_pages" style="margin-top:8px;"></div></div>', w);
	marketScanPoll(scan_id, w);
	$.post('/manager/market/receipt', { feed: feed, scan_id: scan_id, vendor: st.vendor, list: st.list, timestamp: Date.now() }, function(response) {
		if (st.scanCancelling === scan_id) { st.scanCancelling = ''; return; }
		marketReceiptShow(response, w);
	}, 'json').fail(function() {
		if (st.scanCancelling === scan_id) { st.scanCancelling = ''; return; }
		marketReceiptShow({ error: 'the scan could not be read' }, w);
	});
}

$(document).on('click', '.market_receipt_go', function() {
	var win = marketWindowFor(this);
	var feed = $(this).attr('feed');
	if (!feed) { marketSelect(win, '#market_receipt_file').trigger('click'); return; }
	marketReceiptScanFeed(feed, undefined, win);
});

// The printer saw a receipt in its ADF. The notice reaches every device so the
// whole house can see it, but only the machine the job was delegated to takes
// the paper; the scan id's claim then keeps two windows on that machine from
// pulling it twice.
window.marketReceiptAdf = function(opts) {
	opts = opts || {};
	var win = marketFrontWindow();
	if (!win.length) { return; }
	if (opts.owner && typeof signatorial !== 'undefined' && String(opts.owner) !== String(signatorial)) { return; }
	var scan_id = String(opts.scan_id || (Date.now() + String(Math.floor(Math.random() * 1000000))));
	$.post('/manager/market/receipt/adf/claim', { scan_id: scan_id, timestamp: Date.now() }, function(r) {
		if (!r || !r.go) { return; }
		marketReceiptScanFeed('adf', scan_id, win);
	}, 'json');
};

$(document).on('click', '#market_scan_cancel', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	var id = $(this).attr('scan_id') || '';
	if (st) { st.scanCancelling = id; }
	if (id) { $.post('/manager/market/receipt/cancel', { scan_id: id, timestamp: Date.now() }); }
	marketReceiptPanel(undefined, win);
});

// While a scanner run is in progress, show the scanner's own line and each page
// the moment its file lands. scanimage writes a page only when it is complete,
// so the log is the truly live part and each page pops in as it finishes; the
// poll is short so a page shows the instant it does.
function marketScanPoll(scan_id, win) {
	var w = marketWind(win) || marketFrontWindow();
	var poll = setInterval(function() {
		$.get('/manager/market/receipt/progress', { scan_id: scan_id }, function(p) {
			var pages = marketSelect(w, '#market_scan_pages');
			if (!pages.length) { clearInterval(poll); return; }
			marketSelect(w, '#market_scan_log').text((p.log || []).slice(-1)[0] || '');
			(p.pages || []).forEach(function(pg) {
				if (pages.find('img[data-page="' + pg.page + '"]').length) { return; }
				pages.append('<a href="' + pg.url + '" target="_blank"><img data-page="' + pg.page + '" src="' + pg.url + '" style="height:180px;margin-right:6px;border:1px solid var(--line);"></a>');
			});
		}, 'json');
	}, 700);
}

$(document).on('change', '#market_receipt_file', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	var files = this.files;
	if (!st || !files || !files.length) { return; }
	var fd = new FormData();
	fd.append('image', files[0]);
	fd.append('vendor', st.vendor);
	fd.append('list', st.list);
	fd.append('timestamp', Date.now());
	marketReceiptPanel('<div style="padding:12px;font-size:17px;">Reading the receipt...</div>', win);
	$.ajax({
		url: '/manager/market/receipt', type: 'POST', data: fd, processData: false, contentType: false, dataType: 'json',
		success: function(response) { marketReceiptShow(response, win); },
		error: function() { marketReceiptShow({ error: 'the photo could not be read' }, win); }
	});
	this.value = '';
});

$(document).on('click', '#market_receipt_close', function() { marketReceiptPanel(undefined, marketWindowFor(this)); });

$(document).on('click', '#market_receipt_apply', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	if (!st) { return; }
	var lines = [];
	marketSelect(win, '#market_receipt_panel .market_receipt_line').each(function() {
		var r = $(this);
		if (!r.find('.market_receipt_include').prop('checked')) { return; }
		var code = r.find('.market_receipt_tax').val() || '';
		var codes = (code && code !== 'none') ? [code] : [];
		var known = r.find('.market_receipt_tax_known').val() === '1';
		lines.push({
			include: 1,
			item: r.find('.market_receipt_item').val(),
			description: r.attr('data-description'),
			code: r.attr('data-code'),
			marker: r.attr('data-marker') || '',
			qty: r.find('.market_receipt_qty').val(),
			price: r.find('.market_receipt_price').val(),
			tax_codes: codes,
			tax_known: known ? 1 : 0
		});
	});
	if (!lines.length) { marketReceiptPanel(undefined, win); return; }
	var panel = marketSelect(win, '#market_receipt_panel');
	var rdate = marketSelect(win, '#market_receipt_date').val() || '';
	var rtime = marketSelect(win, '#market_receipt_time').val() || '';
	$.post('/manager/market/receipt/apply', {
		lines: JSON.stringify(lines),
		vendor: st.vendor || panel.attr('data-vendor') || '', list: st.list,
		total: marketSelect(win, '#market_receipt_total').val() || '',
		date: rdate,
		time: rtime,
		receipt_timestamp: marketReceiptMoment(rdate, rtime),
		category: marketSelect(win, '#market_receipt_category').val() || '',
		payment_method: marketSelect(win, '#market_receipt_payment').val() || '',
		payment_ref: marketSelect(win, '#market_receipt_payment_ref').val() || '',
		account: marketSelect(win, '#market_receipt_account').val() || '',
		subtotal: marketSelect(win, '#market_receipt_subtotal').val() || '',
		tax_total: marketSelect(win, '#market_receipt_tax_total').val() || '',
		taxes: marketSelect(win, '#market_receipt_taxes').val() || '[]',
		tax_legend: marketSelect(win, '#market_receipt_tax_legend').val() || '[]',
		tax_included: marketSelect(win, '#market_receipt_tax_included').val() || '0',
		files: panel.attr('data-files') || '[]',
		timestamp: Date.now()
	}, function() { marketReceiptPanel(undefined, win); });
});

// The printed date and time are the person's local time, and the box is UTC, so
// the moment is resolved here (the browser's zone) and sent as an epoch. A bare
// date is local midnight, not the UTC midnight Date would pick for it alone.
function marketReceiptMoment(date, time) {
	date = (date || '').trim();
	if (!date) { return ''; }
	var t = (time || '').trim();
	var m = t.match(/^(\d{1,2}):(\d{2})(?::(\d{2}))?\s*(am|pm)?$/i);
	if (m) {
		var h = parseInt(m[1], 10), mi = parseInt(m[2], 10), se = parseInt(m[3] || 0, 10);
		var ap = (m[4] || '').toLowerCase();
		if (ap === 'pm' && h < 12) { h += 12; }
		if (ap === 'am' && h === 12) { h = 0; }
		t = (h < 10 ? '0' : '') + h + ':' + (mi < 10 ? '0' : '') + mi + ':' + (se < 10 ? '0' : '') + se;
	}
	else { t = '00:00:00'; }
	var ms = new Date(date + 'T' + t).getTime();
	return isNaN(ms) ? '' : ms;
}

// undefined hides the panel; a string fills and shows it. The panel belongs to
// one window, so a receipt read in one Market does not paint over another.
function marketReceiptPanel(html, win) {
	var w = marketWind(win) || marketFrontWindow();
	var panel = marketSelect(w, '#market_receipt_panel');
	if (html === undefined) { panel.hide().empty(); return; }
	panel.html(html).show();
}

function marketReceiptChooser(win) {
	var w = marketWind(win) || marketFrontWindow();
	var feeds = marketScanFeeds(w);
	var h = '<div style="padding:10px;">'
		+ '<b style="font-size:18px;">Read a receipt</b>'
		+ '<div style="margin-top:8px;">';
	if (feeds.indexOf('adf') !== -1) { h += '<button class="market_receipt_go" feed="adf">Scan (ADF)</button> '; }
	if (feeds.indexOf('flatbed') !== -1) { h += '<button class="market_receipt_go" feed="flatbed">Scan (flatbed)</button> '; }
	h += '<button class="market_receipt_go" feed="">Photo / file</button> '
		+ '<button id="market_receipt_close">Cancel</button>'
		+ '</div>'
		+ '<div style="margin-top:8px;font-size:14px;opacity:.7;">'
		+ (feeds.length ? 'The ADF takes the whole receipt in one pass; a long receipt is two flatbed pages.' : 'No scanner on this machine - load a photo or file of the receipt.')
		+ '</div>'
		+ '</div>';
	marketReceiptPanel(h, w);
}

// The scan feeds this machine offers, written on the body by the server from the
// capability table (a computer has the ADF and the flatbed, a server neither), so
// a machine with no scanner does not offer a scan that would only fail.
function marketScanFeeds(win) {
	var s = marketSelect(win, '#market_body').attr('data-scan') || '';
	return s ? s.split(',') : [];
}

// The kept receipts pane: open and close, and put a whole kept receipt back on
// the list (the same apply the confirm panel uses, so Checkout still writes it).
$(document).on('click', '#market_receipts_open', function() { marketSelect(marketWindowFor(this), '#market_receipts').show(); });

$(document).on('click', '#market_receipts_close', function() { marketSelect(marketWindowFor(this), '#market_receipts').hide(); });

// The × on a kept receipt throws it away: the house row loses it on every device
// and the pages this machine keeps go with it. A receipt already copied onto a
// saved transaction stays there, because that copy is the app's own file.
$(document).on('click', '.market_receipt_drop', function() {
	var row = $(this).closest('.market_receipt_row');
	var uuid = row.attr('data-uuid') || '';
	if (!uuid) { row.remove(); return; }
	jawnosConfirm(jawnosT('Throw this receipt away? The pages this machine keeps go with it.'), function() {
		$.post('/manager/market/receipt/remove', { uuid: uuid, timestamp: Date.now() }, function(r) {
			if (r && r.ok) { row.remove(); }
		}, 'json');
	});
});

$(document).on('click', '.market_receipt_readd', function() {
	var win = marketWindowFor(this);
	var st = marketState(win);
	if (!st) { return; }
	var row = $(this).closest('.market_receipt_row');
	var rdate = row.attr('data-date') || '';
	var rtime = row.attr('data-time') || '';
	$.post('/manager/market/receipt/apply', {
		lines: row.attr('data-apply'),
		files: row.attr('data-files'),
		total: row.attr('data-total') || '',
		date: rdate,
		time: rtime,
		receipt_timestamp: marketReceiptMoment(rdate, rtime),
		category: row.attr('data-category') || '',
		payment_method: row.attr('data-payment') || '',
		payment_ref: row.attr('data-payment-ref') || '',
		account: row.attr('data-account') || '',
		subtotal: row.attr('data-subtotal') || '',
		tax_total: row.attr('data-tax-total') || '',
		taxes: row.attr('data-taxes') || '[]',
		tax_legend: row.attr('data-tax-legend') || '[]',
		tax_included: row.attr('data-tax-included') || '0',
		vendor: st.vendor || row.attr('data-vendor') || '',
		list: st.list,
		timestamp: Date.now()
	}, function() { marketSelect(win, '#market_receipts').hide(); });
});

function marketReceiptShow(response, win) {
	var w = marketWind(win) || marketFrontWindow();
	if (!response || response.error) {
		marketReceiptPanel('<div style="padding:10px;font-size:17px;">' + marketEsc((response && response.error) || 'nothing to read') + ' <button id="market_receipt_close">Close</button></div>', w);
		return;
	}
	var lines = response.lines || [];
	var images = response.images || [];
	var catalog = (typeof jawnos_tax_catalog !== 'undefined' && jawnos_tax_catalog) ? jawnos_tax_catalog : [];
	var category_options = (response.categories || []).map(function(c) {
		return '<option value="' + marketEsc(c) + '"></option>';
	}).join('');
	var h = '<div style="display:flex;flex-wrap:wrap;gap:10px;align-items:flex-start;padding:6px;font-size:17px;">';
	// the paper, at the full width of its column (click a page to open it full size)
	h += '<div style="flex:1 1 380px;min-width:300px;max-height:78vh;overflow:auto;border:1px solid var(--line);">';
	if (images.length) {
		images.forEach(function(img) {
			h += '<a href="' + img.url + '" target="_blank"><img src="' + img.url + '" style="width:100%;display:block;"></a>';
		});
	}
	else { h += '<div style="padding:10px;font-size:15px;opacity:.7;">The pages are not on disk.</div>'; }
	h += '</div>';
	// what was read, editable, so the date and the tender can be checked against the paper
	h += '<div style="flex:1 1 380px;min-width:300px;">';
	h += '<div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap;">'
		+ '<b>' + marketEsc(response.vendor_formatted || response.vendor || 'Receipt') + '</b>'
		+ '<label style="font-size:14px;">date <input id="market_receipt_date" type="text" value="' + marketEsc(response.date || '') + '" style="width:110px;"></label>'
		+ '<label style="font-size:14px;">time <input id="market_receipt_time" type="text" value="' + marketEsc(response.time || '') + '" style="width:70px;"></label>'
		+ '<label style="font-size:14px;">total <input id="market_receipt_total" type="text" value="' + marketEsc(response.total === null || response.total === undefined ? '' : response.total) + '" style="width:80px;"></label>'
		+ '</div>';
	// The paper's tax facts ride with the confirm so the delta and the kept
	// receipt both carry them, even after the visible total is edited.
	h += '<input id="market_receipt_subtotal" type="hidden" value="' + marketEsc(response.subtotal === null || response.subtotal === undefined ? '' : response.subtotal) + '">'
		+ '<input id="market_receipt_tax_total" type="hidden" value="' + marketEsc(response.tax_total === null || response.tax_total === undefined ? '' : response.tax_total) + '">'
		+ '<input id="market_receipt_taxes" type="hidden" value="' + marketEsc(JSON.stringify(response.taxes || [])) + '">'
		+ '<input id="market_receipt_tax_legend" type="hidden" value="' + marketEsc(JSON.stringify(response.tax_legend || [])) + '">'
		+ '<input id="market_receipt_tax_included" type="hidden" value="' + (response.tax_included ? '1' : '0') + '">';
	h += '<div style="display:flex;gap:8px;align-items:center;margin-top:4px;flex-wrap:wrap;">'
		+ '<label style="font-size:14px;">category <input id="market_receipt_category" list="market_receipt_categories" type="text" value="' + marketEsc(response.category || '') + '" style="width:130px;" placeholder="' + ((typeof jawnosT === 'function') ? jawnosT('Food, Vape, Dinner...') : 'Food, Vape, Dinner...') + '"></label>'
		+ '<datalist id="market_receipt_categories">' + category_options + '</datalist>'
		+ '<label style="font-size:14px;">paid by <input id="market_receipt_payment" type="text" value="' + marketEsc(response.payment_method || '') + '" style="width:110px;"></label>'
		+ '<label style="font-size:14px;">ref <input id="market_receipt_payment_ref" type="text" value="' + marketEsc(response.payment_ref || '') + '" style="width:70px;"></label>'
		+ '<label style="font-size:14px;">account <select id="market_receipt_account"><option value="">(choose)</option>';
	(response.accounts || []).forEach(function(a) {
		h += '<option value="' + marketEsc(a.app) + '"' + (a.app === response.account ? ' selected' : '') + '>' + marketEsc(a.name) + '</option>';
	});
	h += '</select></label></div>';
	h += '<div style="margin-top:8px;"><button id="market_receipt_apply">Add to cart</button> <button id="market_receipt_close">Cancel</button> <span style="font-size:13px;opacity:.6;">tick the lines to keep</span></div>';
	h += '<div style="margin-top:6px;">';
	if (!lines.length) { h += '<div style="padding:8px;font-size:15px;opacity:.7;">No lines were read.</div>'; }
	lines.forEach(function(l) {
		var selected = (l.tax_codes || []).map(String); var unsure = marketReceiptLineUnsure(l); var nameFlag = unsure ? ('<span class="market_receipt_flag market_receipt_flag_unsure" title="' + ((typeof jawnosT === 'function') ? jawnosT('The house named this line from the receipt text; check the name.') : 'The house named this line from the receipt text; check the name.') + '">' + ((typeof jawnosT === 'function') ? jawnosT('check name') : 'check name') + '</span> ') : '';
		var tax_options = '<option value="">(tax?)</option>'
			+ '<option value="none"' + (l.tax_known && !selected.length ? ' selected' : '') + '>No tax</option>';
		catalog.forEach(function(t) {
			var rate = (t.rate === null || t.rate === undefined) ? '' : ' ' + t.rate + '%';
			tax_options += '<option value="' + marketEsc(t.code) + '"' + (selected.indexOf(String(t.code)) !== -1 ? ' selected' : '') + '>' + marketEsc((t.name || t.code) + rate) + '</option>';
		});
		h += '<div class="market_receipt_line' + (unsure ? ' market_receipt_line_unsure' : '') + '" data-description="' + marketEsc(l.description) + '" data-code="' + marketEsc(l.code || '') + '" data-marker="' + marketEsc(l.tax_marker || '') + '" style="border-bottom:1px solid var(--line);padding:4px;font-size:16px;">';
		h += '<input class="market_receipt_include" type="checkbox" checked style="vertical-align:middle;"> ';
		h += nameFlag + '<input class="market_receipt_item" type="text" value="' + marketEsc(l.item_formatted || l.item) + '" style="width:34%;"> ';
		h += 'x<input class="market_receipt_qty" type="text" value="' + marketEsc(l.qty) + '" style="width:9%;"> ';
		h += '@<input class="market_receipt_price" type="text" value="' + marketEsc(l.price === null || l.price === undefined ? '' : l.price) + '" style="width:14%;"> ';
		h += '<select class="market_receipt_tax" title="' + ((typeof jawnosT === 'function') ? jawnosT('Tax on this line') : 'Tax on this line') + '" style="max-width:34%;">' + tax_options + '</select> ';
		h += '<input class="market_receipt_tax_known" type="hidden" value="' + (l.tax_known ? '1' : '0') + '">';
		if (l.tax_marker) { h += '<span class="market_receipt_marker" style="font-size:12px;opacity:.6;">' + marketEsc(l.tax_marker) + '</span> '; }
		if (l.on_list) { h += '<span style="font-size:13px;opacity:.7;">on list</span> '; }
		else if (l.matched_by) { h += '<span style="font-size:13px;opacity:.7;">' + marketEsc(l.matched_by) + '</span> '; }
		if (l.description && l.description.toLowerCase() !== String(l.item || '').toLowerCase()) {
			h += '<span style="font-size:13px;opacity:.55;">' + marketEsc(l.description) + '</span>';
		}
		h += '</div>';
	});
	h += '<div id="market_receipt_tax_delta" class="market_receipt_tax_delta" style="margin-top:8px;padding:6px;border:1px solid var(--line);border-radius:4px;font-size:14px;"></div>' + '<div id="market_receipt_sum_delta" class="market_receipt_sum_delta" style="margin-top:6px;padding:6px;border:1px solid var(--line);border-radius:4px;font-size:14px;"></div>';
	h += '</div></div></div>';
	marketReceiptPanel(h, w);
	marketSelect(w, '#market_receipt_panel').attr('data-files', JSON.stringify(response.files || [])).attr('data-vendor', response.vendor || '')
		.attr('data-subtotal', response.subtotal === null || response.subtotal === undefined ? '' : response.subtotal)
		.attr('data-tax-total', response.tax_total === null || response.tax_total === undefined ? '' : response.tax_total)
		.attr('data-taxes', JSON.stringify(response.taxes || []))
		.attr('data-tax-legend', JSON.stringify(response.tax_legend || []))
		.attr('data-tax-included', response.tax_included ? '1' : '0');
	marketReceiptTaxPaint(w); marketReceiptSumPaint(w);
}

function marketReceiptCatalog() {
	return (typeof jawnos_tax_catalog !== 'undefined' && jawnos_tax_catalog) ? jawnos_tax_catalog : [];
}

function marketReceiptRate(code) {
	var catalog = marketReceiptCatalog();
	for (var i = 0; i < catalog.length; i++) {
		if (String(catalog[i].code) === String(code)) { return numeral(catalog[i].rate).value(); }
	}
	return 0;
}

// Which house code a printed tax row names: its rate first, then its label. An
// unmatched row still shows its own receipt figure, but no line can claim it.
function marketReceiptCodeForTax(t) {
	var catalog = marketReceiptCatalog();
	var rate = numeral(t && t.rate).value();
	for (var i = 0; i < catalog.length; i++) {
		if (rate && Math.abs(numeral(catalog[i].rate).value() - rate) < 0.0001) { return String(catalog[i].code); }
	}
	var label = String((t && t.label) || '').toLowerCase();
	for (var j = 0; j < catalog.length; j++) {
		var name = String(catalog[j].name || catalog[j].code || '').toLowerCase();
		var code = String(catalog[j].code || '').toLowerCase();
		if (label && (label.indexOf(name) !== -1 || label.indexOf(code) !== -1)) { return String(catalog[j].code); }
	}
	return '';
}

// The receipt's printed tax against what the chosen per-line codes add up to.
// Only included lines count; a line left on (tax?) is the reason for a delta.
function marketReceiptTaxPaint(win) {
	var w = marketWind(win) || marketFrontWindow();
	var panel = marketSelect(w, '#market_receipt_panel');
	var box = marketSelect(w, '#market_receipt_tax_delta');
	if (!panel.length || !box.length) { return; }
	var included = marketSelect(w, '#market_receipt_tax_included').val() === '1';
	var rawTax = marketSelect(w, '#market_receipt_tax_total').val() || '';
	if (rawTax === '') {
		box.html('<div>' + ((typeof jawnosT === 'function') ? jawnosT('The receipt tax total was not read; tick a line to set it.') : 'The receipt tax total was not read; tick a line to set it.') + '</div>').attr('data-ok', '0');
		return;
	}
	var receiptTax = numeral(rawTax).value() || 0;
	var taxes = [];
	try { taxes = JSON.parse(marketSelect(w, '#market_receipt_taxes').val() || '[]') || []; } catch (e) { taxes = []; }
	var byCode = {};
	var noTax = 0;
	panel.find('.market_receipt_line').each(function() {
		var r = $(this);
		if (!r.find('.market_receipt_include').prop('checked')) { return; }
		var code = r.find('.market_receipt_tax').val() || '';
		var price = numeral(r.find('.market_receipt_price').val()).value() || 0;
		var rate = (code && code !== 'none') ? marketReceiptRate(code) : 0;
		if (!(rate > 0)) { noTax++; return; }
		var amount = included ? (price - price / (1 + rate / 100)) : (price * rate / 100);
		byCode[code] = (byCode[code] || 0) + amount;
	});
	var rows = [];
	var hasAmounts = taxes.length && taxes.every(function(t) { return t && t.amount !== null && t.amount !== undefined && t.amount !== ''; });
	if (hasAmounts) {
		taxes.forEach(function(t) {
			var code = marketReceiptCodeForTax(t);
			rows.push({ label: t.label || ((t.rate || '') + '%'), receipt: numeral(t.amount).value() || 0, lines: code ? (byCode[code] || 0) : 0 });
		});
	}
	else {
		var coded = 0;
		Object.keys(byCode).forEach(function(k) { coded += byCode[k]; });
		rows.push({ label: 'Tax', receipt: receiptTax, lines: coded });
	}
	var html = '';
	var totalDiff = 0;
	rows.forEach(function(row) {
		var diff = Math.round((row.receipt - row.lines) * 100) / 100;
		totalDiff += diff;
		html += '<div>' + marketEsc(row.label) + ': receipt ' + numeral(row.receipt).format('0.00')
			+ ' · lines ' + numeral(row.lines).format('0.00') + ' · '
			+ (Math.abs(diff) < 0.02 ? 'matches' : 'difference ' + numeral(diff).format('0.00')) + '</div>';
	});
	totalDiff = Math.round(totalDiff * 100) / 100;
	var ok = Math.abs(totalDiff) < 0.02;
	html += '<div style="margin-top:4px;font-weight:bold;">' + (ok
		? ((typeof jawnosT === 'function') ? jawnosT('Reconciles') : 'Reconciles')
		: (noTax ? noTax + ' ' + ((typeof jawnosT === 'function') ? jawnosT('line(s) with no tax') : 'line(s) with no tax') + ' · ' : '')
			+ ((typeof jawnosT === 'function') ? jawnosT('difference') : 'difference') + ' ' + numeral(totalDiff).format('0.00')) + '</div>';
	box.html(html).attr('data-ok', ok ? '1' : '0');
}

$(document).on('change', '.market_receipt_tax', function() {
	var win = marketWindowFor(this);
	var r = $(this).closest('.market_receipt_line');
	var code = $(this).val() || '';
	// A blank picker is "not decided yet", not "untaxed": only No tax and a
	// chosen code are an explicit answer worth remembering.
	var known = code !== '';
	r.find('.market_receipt_tax_known').val(known ? '1' : '0');
	if (known) {
		var codes = (code === 'none') ? [] : [code];
		$.post('/manager/market/item_tax', {
			item: r.find('.market_receipt_item').val(),
			tax_known: 1,
			tax_codes: JSON.stringify(codes),
			timestamp: Date.now()
		});
	}
	marketReceiptTaxPaint(win);
});

$(document).on('input change', '.market_receipt_price, .market_receipt_qty, .market_receipt_include, #market_receipt_total', function() { var win = marketWindowFor(this); marketReceiptTaxPaint(win); marketReceiptSumPaint(win); });

// Which receipt lines the house named itself (the batch/model fold) rather than
// matching a barcode or a known list/app item. Those model names are the ones a
// person checks; the flag clears as soon as the line is edited.
function marketReceiptLineUnsure(l) {
  if (l && l.on_list) { return false; }
  var how = String((l && l.matched_by) || '').toLowerCase();
  if (how === 'barcode' || how === 'known') { return false; }
  return true;
}

// Do the read line prices add up to the paper's items total? Tax is reconciled
// separately by marketReceiptTaxPaint, so compare to the printed subtotal when the
// house read one, else total minus tax (tax extra) or the total (tax included).
function marketReceiptSumPaint(win) {
  var w = marketWind(win) || marketFrontWindow();
  var panel = marketSelect(w, '#market_receipt_panel');
  var box = marketSelect(w, '#market_receipt_sum_delta');
  if (!panel.length || !box.length) { return; }
  var totalRaw = marketSelect(w, '#market_receipt_total').val();
  if (totalRaw === undefined || totalRaw === null || String(totalRaw).trim() === '') { box.html('').attr('data-ok', '1'); return; }
  var printed = numeral(totalRaw).value();
  if (!isFinite(printed)) { box.html('').attr('data-ok', '1'); return; }
  var includedTax = marketSelect(w, '#market_receipt_tax_included').val() === '1';
  var taxTotal = numeral(marketSelect(w, '#market_receipt_tax_total').val()).value() || 0;
  var subtotalRaw = marketSelect(w, '#market_receipt_subtotal').val();
  var subtotal = (subtotalRaw !== undefined && subtotalRaw !== null && String(subtotalRaw).trim() !== '') ? numeral(subtotalRaw).value() : null;
  var sum = 0, count = 0;
  panel.find('.market_receipt_line').each(function() {
    var r = $(this);
    if (!r.find('.market_receipt_include').prop('checked')) { return; }
    var p = numeral(r.find('.market_receipt_price').val()).value();
    if (isFinite(p)) { sum += p; count++; }
  });
  if (!count) { box.html('').attr('data-ok', '1'); return; }
  sum = Math.round(sum * 100) / 100;
  var expected;
  if (subtotal !== null && isFinite(subtotal)) { expected = subtotal; }
  else if (!includedTax) { expected = Math.round((printed - taxTotal) * 100) / 100; }
  else { expected = printed; }
  var diff = Math.round((sum - expected) * 100) / 100;
  var ok = Math.abs(diff) < 0.05;
  var msg;
  if (ok) {
    msg = (typeof jawnosT === 'function') ? jawnosT('Line prices add up to the receipt.') : 'Line prices add up to the receipt.';
  } else {
    msg = ((typeof jawnosT === 'function') ? jawnosT('Line prices sum to') : 'Line prices sum to') + ' ' + numeral(sum).format('0.00')
      + ', ' + ((typeof jawnosT === 'function') ? jawnosT('but the receipt items total is') : 'but the receipt items total is') + ' ' + numeral(expected).format('0.00')
      + ' (' + ((typeof jawnosT === 'function') ? jawnosT('difference') : 'difference') + ' ' + numeral(diff).format('0.00') + '). '
      + ((typeof jawnosT === 'function') ? jawnosT('Check a line price or quantity.') : 'Check a line price or quantity.');
  }
  box.html('<div' + (ok ? '' : ' style="color:var(--danger,#b00);"') + '>' + marketEsc(msg) + '</div>').attr('data-ok', ok ? '1' : '0');
}

// Editing a flagged line is the review: drop its check-name badge and highlight.
$(document).on('input change', '.market_receipt_item, .market_receipt_qty, .market_receipt_price', function() {
  var r = $(this).closest('.market_receipt_line');
  if (r.hasClass('market_receipt_line_unsure')) {
    r.removeClass('market_receipt_line_unsure');
    r.find('.market_receipt_flag_unsure').remove();
  }
});

function marketEsc(s) {
	return $('<div></div>').text(s === null || s === undefined ? '' : String(s)).html();
}

// One Warehouse window, one view slot. The search debounce and the stock-in
// sheet belong to the window that started them; the stock, the ledger and the
// display/place settings are the house's own records and stay shared.
var warehouseWindows = {};

function warehouseNewState() {
	return { id: '', searchTimer: null, stockPrompt: null };
}

// Resolve the `.wind` a node lives in, or the window an id / timestamp names.
// A bare `#warehouse` is ambiguous once two windows are open, so nothing here
// falls back to the document for it.
function warehouseWind(el) {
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

// The Warehouse window in front, for an entry point handed no element.
function warehouseFrontWindow() {
	var pick = $();
	var z = -Infinity;
	$('.wind[app="warehouse"]').each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : $('.wind[app="warehouse"]').last();
}

function warehouseWindowFor(el) {
	var w = warehouseWind(el);
	if (w.length) { return w; }
	var active = document.activeElement;
	if (active) {
		w = warehouseWind(active);
		if (w.length) { return w; }
	}
	return warehouseFrontWindow();
}

function warehouseState(win) {
	var w = warehouseWind(win);
	var id = w.length ? (w.attr('id') || '') : '';
	if (!id) { return null; }
	if (!warehouseWindows[id]) {
		var st = warehouseNewState();
		st.id = id;
		warehouseWindows[id] = st;
	}
	return warehouseWindows[id];
}

// A selector inside one window. A leading `#` uses the window element's own
// query, because two windows repeat the inner ids on purpose.
function warehouseSelect(win, selector) {
	var w = warehouseWind(win);
	if (!w.length) { return $(); }
	if (selector.charAt(0) === '#') { return $(w[0].querySelectorAll(selector)); }
	return w.find(selector);
}

// The window id inside the rendered shell string (window_maker's id is numeric).
function warehouseWindowIdFromHtml(html) {
	var match = /id=["'](window_\d+)["']/.exec(String(html || ''));
	return match ? match[1] : '';
}

$(document).on('click', '.warehouse_toggle', function() {
	warehouseInitializer();
});

function warehouseInitializer(timestamp) {
	timestamp = timestamp || Date.now();
	$.ajax({
		url: '/manager/warehouse',
		type: 'GET',
		data: { timestamp: timestamp },
		success: function(response) {
			var id = warehouseWindowIdFromHtml(response && response.window);
			windowMaker(response.window);
			var win = id ? $('#' + id) : $('.wind[app="warehouse"]').last();
			// The window is now open; its search and stock sheet live in its slot.
			warehouseState(win);
		}
	});
}

$(document).on('change', '.warehouse_config', async function() {
	var c = $(this);
	var win = warehouseWindowFor(c);
	await warehouseConfigSetter(c);
	warehouseListingReload('', win);
});

function warehouseListingReload(search, win) {
	var w = warehouseWind(win) || warehouseFrontWindow();
	if (!w.length) { return; }
	$.ajax({
		url: '/manager/warehouse/listing',
		type: 'GET',
		data: { search: search || '', timestamp: Date.now() },
		success: function(response) {
			if (!w.length || !w.parent().length) { return; }
			warehouseSelect(w, '#warehouse_results').html(response.html);
		}
	});
}

$(document).on('keyup click', '#warehouse_search', function() {
	var search = $(this).val();
	var win = warehouseWindowFor(this);
	var st = warehouseState(win);
	if (!st) { return; }
	clearTimeout(st.searchTimer);
	st.searchTimer = setTimeout(function() {
		warehouseListingReload(search, win);
	}, 300);
});

$(document).on('click', '.warehouse_journal', function(e) {
	e.stopPropagation();
	var img = $(this);
	var host = img.closest('.warehouse_item, .warehouse_account, .warehouse_search_item');
	if (host.next('.warehouse_journal_panel').length) {
		host.next('.warehouse_journal_panel').remove();
		return;
	}
	$.ajax({
		url: '/manager/warehouse/journal',
		type: 'GET',
		data: { item: img.attr('item'), timestamp: Date.now() },
		success: function(response) {
			host.after(response.html);
		}
	});
});

$(document).on('click', '.warehouse_journal_close', function(e) {
	e.stopPropagation();
	$(this).closest('.warehouse_journal_panel').remove();
});

$(document).on('click', '.warehouse_journal_source_toggle', function(e) {
	e.stopPropagation();
	var img = $(this);
	var panel = img.closest('.warehouse_journal_source_block').find('.warehouse_journal_source_panel');
	if (panel.children().length) {
		panel.empty();
		return;
	}
	$.ajax({
		url: '/manager/warehouse/journal',
		type: 'GET',
		data: { source_uuid: img.attr('source_uuid'), timestamp: Date.now() },
		success: function(response) {
			panel.html(response.html);
		}
	});
});

async function warehouseConfigSetter(c) {
	var config = c.attr('config');
	var value = c.val();
	console.log(value);
	if (c.attr('type') == 'checkbox') {
		if (c.prop('checked') == true) {
			value = 'on';
		} else {
			value = 'off';
		}
	}
	if (typeof value == 'object') {
		value = JSON.stringify(value);
	}
	console.log(value);
	await settingSetter({ 'app': 'warehouse', 'setting': config, 'value': value });
}

// Stock in: what arrived without a purchase. The quantity accepts the same
// "12" or "355mL" shape as an appointment, so a gift and a bought pack are
// counted in one language.
function warehouseStockLabels() {
	var t = function(s) { return (typeof jawnosT === 'function') ? jawnosT(s) : s; };
	return { title: t('Stock in'), item: t('Item'), quantity: t('Quantity (12 or 355mL)'), place: t('Place'), reason: t('Reason'), add: t('Add'), cancel: t('Cancel'), noplace: t('Add a place first.') };
}

$(document).on('click', '#warehouse_stock_in', function() {
	var win = warehouseWindowFor(this);
	var st = warehouseState(win);
	if (st && st.stockPrompt) { st.stockPrompt.remove(); st.stockPrompt = null; }
	var L = warehouseStockLabels();
	var places = warehouseSelect(win, '#warehouse_place option').filter(function() { return this.value !== 'all'; }).map(function() {
		return { value: this.value, label: $(this).text() };
	}).get();
	var items = [];
	warehouseSelect(win, '.warehouse_item[item]').each(function() {
		var v = $(this).attr('item');
		if (v && items.indexOf(v) === -1) { items.push(v); }
	});
	var datalist = '<datalist id="warehouse_stock_items">' + items.map(function(v) { return '<option value="' + $('<div></div>').text(v).html() + '"></option>'; }).join('') + '</datalist>';
	var place_options = places.map(function(p) { return '<option value="' + $('<div></div>').text(p.value).html() + '">' + $('<div></div>').text(p.label).html() + '</option>'; }).join('');
	var reasons = [ ['gift', 'Gift'], ['found', 'Found'], ['transfer', 'Transferred in'], ['other', 'Other'] ].map(function(r) {
		return '<option value="' + r[0] + '">' + ((typeof jawnosT === 'function') ? jawnosT(r[1]) : r[1]) + '</option>';
	}).join('');
	var box = $('<div id="warehouse_stock_prompt" class="warehouse_stock_prompt" style="position:fixed;z-index:100000;left:50%;top:35%;transform:translate(-50%,-50%);background:var(--panel);border:2px solid var(--line);border-radius:8px;padding:14px;font-size:17px;min-width:340px;box-shadow:0 8px 30px rgba(0,0,0,.35);">'
		+ '<div style="font-weight:700;margin-bottom:8px;">' + L.title + '</div>'
		+ datalist
		+ '<input id="warehouse_stock_item" hint="Name the item that arrived" list="warehouse_stock_items" type="text" placeholder="' + L.item + '" style="width:100%;font-size:17px;padding:4px;">'
		+ '<div style="margin-top:8px;display:flex;gap:6px;">'
		+ '<input id="warehouse_stock_quantity" hint="Amount as a count or a measure, like 12 or 355mL" type="text" placeholder="' + L.quantity + '" style="flex:1;font-size:17px;padding:4px;">'
		+ '<select id="warehouse_stock_place" hint="The place the stock arrives in" style="flex:1;">' + (place_options || '<option value="">' + L.noplace + '</option>') + '</select>'
		+ '</div>'
		+ '<div style="margin-top:8px;"><select id="warehouse_stock_reason" hint="Why it arrived: a gift, something found, or a transfer in" style="width:100%;">' + reasons + '</select></div>'
		+ '<div style="margin-top:10px;"><button id="warehouse_stock_add">' + L.add + '</button> <button id="warehouse_stock_cancel">' + L.cancel + '</button></div>'
		+ '</div>');
	// the sheet hangs off the body, so it names its window rather than relying
	// on the DOM around it
	if (win.length) { box.attr('data-wind', win.attr('id') || ''); }
	$('body').append(box);
	if (st) { st.stockPrompt = box; }
	box.find('#warehouse_stock_item').focus();
});

$(document).on('click', '#warehouse_stock_cancel', function() {
	var box = $(this).closest('.warehouse_stock_prompt');
	var win = warehouseWind(box.attr('data-wind'));
	var st = warehouseState(win);
	if (st && st.stockPrompt) { st.stockPrompt = null; }
	box.remove();
});

$(document).on('keydown', '#warehouse_stock_item, #warehouse_stock_quantity', function(e) {
	if (e.key === 'Enter') { e.preventDefault(); $(this).closest('.warehouse_stock_prompt').find('#warehouse_stock_add').trigger('click'); }
});

$(document).on('click', '#warehouse_stock_add', function() {
	var box = $(this).closest('.warehouse_stock_prompt');
	var win = warehouseWind(box.attr('data-wind'));
	var item = box.find('#warehouse_stock_item').val() || '';
	var quantity = box.find('#warehouse_stock_quantity').val() || '';
	var place = box.find('#warehouse_stock_place').val() || '';
	var reason = box.find('#warehouse_stock_reason').val() || 'gift';
	if (item.replace(/\s/g, '') === '') { box.find('#warehouse_stock_item').focus(); return; }
	if (!place) { box.find('#warehouse_stock_place').focus(); return; }
	if (quantity.replace(/\s/g, '') === '') { box.find('#warehouse_stock_quantity').focus(); return; }
	$.post('/manager/warehouse/stock_in', {
		item: item, quantity: quantity, place: place, reason: reason, timestamp: Date.now()
	}, function(response) {
		if (!response || !response.ok) { jawnosAlertText((response && response.error) || 'Could not add stock'); return; }
		var st = warehouseState(win);
		if (st && st.stockPrompt === box) { st.stockPrompt = null; }
		box.remove();
		warehouseListingReload(warehouseSelect(win, '#warehouse_search').val() || '', win);
	}, 'json');
});

var cx_uuid = '';
var original_title;
var quote = { info: {}, model: [], options: {} };
// The cart, the chosen customer and the quote are page-wide: one set of
// records and one cart, whichever Store window is in front. Only the browse
// view - category, subcategory, filters, search, sort and item detail - is
// kept per window.
var storeState = {
	category: null,
	subcategory: null,
	types: {},
	sort: 'name',
	search: '',
	request: 0
};
var storeStates = {};

function storeNewState() {
	return { id: '', category: null, subcategory: null, types: {}, sort: 'name', search: '', request: 0, searchTimer: null };
}

// Resolve the `.wind` a node lives in, or the window an id / timestamp names.
// The standalone /store page has no window, so a resolver that finds none is
// the page scope and keeps the old single-store behaviour.
function storeWind(el) {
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

function storeWindows() { return $('.wind[app="store"]'); }

// The Store window in front, for an entry point handed no element.
function storeFrontWindow() {
	var pick = $();
	var z = -Infinity;
	storeWindows().each(function() {
		var v = $(this);
		if (typeof jawnosWindowOnScreen === 'function' && !jawnosWindowOnScreen(this)) { return; }
		var n = parseInt(v.css('z-index'), 10);
		if (isNaN(n)) { n = 0; }
		if (!pick.length || n >= z) { z = n; pick = v; }
	});
	return pick.length ? pick : storeWindows().last();
}

function storeWindowFor(el) {
	var w = storeWind(el);
	if (w.length) { return w; }
	var active = document.activeElement;
	if (active) {
		w = storeWind(active);
		if (w.length) { return w; }
	}
	return storeFrontWindow();
}

// One slot per window, or the legacy page object on the standalone store.
function storeStateFor(win) {
	var w = storeWind(win);
	var id = w.length ? (w.attr('id') || '') : 'page';
	if (!storeStates[id]) {
		if (id === 'page') { storeStates[id] = storeState; }
		else { storeStates[id] = storeNewState(); }
		storeStates[id].id = id;
	}
	return storeStates[id];
}

// A selector inside one window; no window is the standalone page's document.
function storeSelect(win, selector) {
	var w = storeWind(win);
	if (!w.length) { return $(selector); }
	if (selector.charAt(0) === '#') { return $(w[0].querySelectorAll(selector)); }
	return w.find(selector);
}

// A remembered browse choice is one page-wide key while a single Store is open,
// and one key per window once a second is open.
function storePrefKey(win, key) {
	var w = storeWind(win);
	return (storeWindows().length > 1 && w.length) ? key + '_' + w.attr('id') : key;
}

function storeWindowIdFromHtml(html) {
	var match = /id=["'](window_\d+)["']/.exec(String(html || ''));
	return match ? match[1] : '';
}

$(document).ready(function() {
	// On the manager the Store opens through storeOpener, which names its
	// window; only the standalone /store page initializes itself here.
	if (typeof jawnos_builtin_apps === 'undefined') { storeInitializer(); }
});

// Translate a generated label without inventing a second English copy in the JS.
function storeT(text) {
	var args = Array.prototype.slice.call(arguments);
	if (typeof jawnosT === 'function') {
		return jawnosT.apply(null, args);
	}
	return String(text).replace(/\{(\d+)\}/g, function(m, i) {
		return args[(+i) + 1] !== undefined ? args[(+i) + 1] : m;
	});
}

function storeOpener(timestamp) {
	var url = '/manager/store';

	timestamp = timestamp || Date.now();
	$.ajax({
		url: url,
		type: 'GET',
		data: { window_maker: 'yes', timestamp: timestamp },
		success: function(response) {
			var id = storeWindowIdFromHtml(response);
			windowMaker(response);
			var win = id ? $('#' + id) : storeWindows().last();
			storeInitializer(win);
			var q = localStorage.getItem('quote');
			if (isJson(q)) {
				q = JSON.parse(q);
				if (q && q['item']) {
					storeItem(q['item'], q, win);
				}
			}
		}, error: function (response) { }
	});
}

function storeInitializer(win) {
	var w = storeWind(win);
	var st = storeStateFor(w);
	// The ribbons are the page's own chrome, not a window's: one pair on the
	// manager either way.
	$('#right_ribbon').show();
	$('#bottom_ribbon').show();
	var search = localStorage.getItem(storePrefKey(w, 'store_search')) || '';
	storeSelect(w, '#store_search').val(search);
	st.search = search;
	storeSelect(w, '#store_search').off('.store').on('input.store search.store keyup.store', function() {
		storeSearch(false, w);
	});
	// The chosen customer is page-wide with the cart: one cart, one customer.
	cx_uuid = localStorage.getItem('cx_uuid') || '';
	if (cx_uuid) {
		customerGrabber(cx_uuid, w);
	}
	// The footer's Register till is for the walk-in with no account; when a
	// customer is loaded their own four actions take its place.
	storeSelect(w, '#store_register_bottom_open').toggle(!cx_uuid);

	// One chip per type, remembered as a filter rather than re-queried.
	st.types = {};
	storeSelect(w, '.store_item_type').each(function(i,v) {
		var type = $(v).attr('data-type');
		var status = localStorage.getItem(storePrefKey(w, 'sit_' + type));
		status = (status === 'on') ? 'on' : 'off';
		$(v).attr('status', status);
		st.types[type] = (status === 'on');
	});

	var sort = localStorage.getItem(storePrefKey(w, 'store_sort'));
	if (sort) {
		st.sort = sort;
		storeSelect(w, '#store_sort').val(sort);
	}

	st.category = localStorage.getItem(storePrefKey(w, 'store_category')) || null;
	// A shelf that has since emptied is no longer in the rail; do not open a dead
	// category just because an old visit remembered it.
	if (st.category && !storeSelect(w, '.store_category').filter(function() {
		return $(this).attr('category') === st.category;
	}).length) {
		st.category = null;
		localStorage.removeItem(storePrefKey(w, 'store_category'));
	}
	if (search.length >= 2) {
		storeSearch(true, w);
	}
	else if (st.category) {
		storeCategoryOpener(st.category, false, w);
	}
	else {
		// Open the fullest shelf so the middle of the window is never a blank room.
		var best = null;
		var best_count = -1;
		storeSelect(w, '.store_category').each(function() {
			var n = parseInt($(this).find('.store_category_count').text(), 10) || 0;
			if (n > best_count) {
				best_count = n;
				best = $(this);
			}
		});
		if (best) {
			storeCategoryOpener(best.attr('category'), false, w);
		}
		else {
			storeShowPrompt(w);
		}
	}
	original_title = $('title').text();
}

function storeTotalItems(win) {
	var total = 0;
	storeSelect(win, '.store_category_count').each(function() {
		total += parseInt($(this).text(), 10) || 0;
	});
	return total;
}

function storeShowPrompt(win) {
	storeSelect(win, '#store_browse_prompt').show();
	storeSelect(win, '#store_items_grid').empty();
	var total = storeTotalItems(win);
	storeSelect(win, '#store_result_count').text(storeT(total === 1 ? '{0} item' : '{0} items', total));
}

function storeCategoryOpener(category, keep_search, win) {
	var w = storeWindowFor(win);
	var st = storeStateFor(w);
	if (!category) {
		storeCloseCategory(w);
		return;
	}
	storeHideDetail(w);
	if (!keep_search && storeSelect(w, '#store_search').val()) {
		storeSelect(w, '#store_search').val('');
		localStorage.removeItem(storePrefKey(w, 'store_search'));
		st.search = '';
	}
	st.category = category;
	st.subcategory = null;
	localStorage.setItem(storePrefKey(w, 'store_category'), category);
	storeSelect(w, '.store_category').attr('status', 'closed').filter(function() {
		return $(this).attr('category') === category;
	}).attr('status', 'open');
	storeSelect(w, '#store_subcategory_bar').hide().empty();
	storeSelect(w, '#store_browse_prompt').hide();
	storeSelect(w, '#items_view').attr('aria-busy', 'true');
	var request = ++st.request;
	$.ajax({
		url: '/store/category_grabber',
		type: 'GET',
		data: { category: category, timestamp: Date.now() },
		success: function(response) {
			if (request != st.request) { return; }
			storeSelect(w, '#items_view').removeAttr('aria-busy');
			storeSelect(w, '#store_items_grid').html(response.content);
			storeSelect(w, '#store_browse_prompt').hide();
			storeSelect(w, '#items_view').scrollTop(0);
			storeRenderSubcategories(category, response.subcategories || [], w);
			storeApplyFilters(w);
		}
	});
}

function storeCloseCategory(win) {
	var w = storeWindowFor(win);
	var st = storeStateFor(w);
	st.category = null;
	st.subcategory = null;
	localStorage.removeItem(storePrefKey(w, 'store_category'));
	storeSelect(w, '.store_category').attr('status', 'closed');
	storeSelect(w, '#store_subcategory_bar').hide().empty();
	storeShowPrompt(w);
}

function storeRenderSubcategories(category, subs, win) {
	var bar = storeSelect(win, '#store_subcategory_bar').empty();
	if (!subs || subs.length === 0) {
		bar.hide();
		return;
	}
	var all = $('<button type="button" class="store_chip store_subcategory" data-subcategory="" status="on"></button>').text(storeT('All'));
	bar.append(all);
	$.each(subs, function(i, sub) {
		var chip = $('<button type="button" class="store_chip store_subcategory" status="closed"></button>')
			.attr({ 'data-subcategory': sub.name, 'subcategory': sub.name, 'category': category });
		chip.append($('<span>').text(sub.label || sub.name));
		chip.append($('<span class="store_chip_count">').text(sub.count));
		bar.append(chip);
	});
	bar.show();
}

// Everything the browse pane shows is already in the DOM: filtering and sorting
// are local, so a tap never waits for a round trip and the result count is exact.
function storeApplyFilters(win) {
	var w = storeWindowFor(win);
	var st = storeStateFor(w);
	var cards = storeSelect(w, '#store_items_grid .store_item');
	if (cards.length === 0) {
		storeUpdateCount(0, 0, w);
		return;
	}
	storeSelect(w, '#store_items_grid .store_filter_empty').remove();

	var type_filter = [];
	$.each(st.types, function(type, on) {
		if (on) { type_filter.push(type); }
	});
	var sub = st.subcategory;
	var counts = {};
	cards.each(function() {
		var card = $(this);
		var type = card.attr('data-type') || 'product';
		counts[type] = (counts[type] || 0) + 1;
		var show = true;
		if (type_filter.length && type_filter.indexOf(type) < 0) { show = false; }
		if (sub && card.attr('data-subcategory') !== sub) { show = false; }
		card.toggle(show);
	});

	var sorted = cards.get();
	sorted.sort(function(a, b) {
		var an = $(a).attr('data-name') || '';
		var bn = $(b).attr('data-name') || '';
		if (st.sort === 'price_asc' || st.sort === 'price_desc') {
			var ap = parseFloat($(a).attr('data-price')) || 0;
			var bp = parseFloat($(b).attr('data-price')) || 0;
			if (ap !== bp) { return st.sort === 'price_asc' ? ap - bp : bp - ap; }
		}
		return an.localeCompare(bn);
	});
	storeSelect(w, '#store_items_grid').append(sorted);

	storeSelect(w, '.store_item_type').each(function() {
		var chip = $(this);
		var type = chip.attr('data-type');
		var n = counts[type] || 0;
		chip.find('.store_chip_count').text(n);
		chip.prop('disabled', n === 0 && !st.types[type]);
	});

	var visible = cards.filter(':visible').length;
	storeUpdateCount(visible, cards.length, w);
	if (visible === 0) {
		var empty = $('<div class="store_empty_state store_empty_inline store_filter_empty"></div>');
		empty.append($('<h3>').text(storeT('Nothing matches these filters')));
		empty.append($('<p>').text(storeT('Clear a type or subcategory, or try another search.')));
		storeSelect(w, '#store_items_grid').append(empty);
	}
}

function storeUpdateCount(visible, total, win) {
	var st = storeStateFor(win);
	if (st.search) {
		storeSelect(win, '#store_result_count').text(storeT(visible === 1 ? '{0} result' : '{0} results', visible));
	}
	else if (visible === total) {
		storeSelect(win, '#store_result_count').text(storeT(total === 1 ? '{0} item' : '{0} items', total));
	}
	else {
		storeSelect(win, '#store_result_count').text(storeT('{0} of {1} items', visible, total));
	}
}

$(document).on('click', '.store_category', function() {
	var win = storeWindowFor(this);
	var category = $(this).attr('category');
	var status = $(this).attr('status');
	if (status === 'open') {
		storeCloseCategory(win);
	}
	else {
		storeCategoryOpener(category, false, win);
	}
});

$(document).on('click', '.store_subcategory', function() {
	var win = storeWindowFor(this);
	var st = storeStateFor(win);
	var chip = $(this);
	var sub = chip.attr('data-subcategory') || '';
	var was_on = chip.attr('status') === 'on';
	storeSelect(win, '#store_subcategory_bar .store_subcategory').attr('status', 'closed');
	if (!sub || was_on) {
		st.subcategory = null;
		storeSelect(win, '#store_subcategory_bar .store_subcategory[data-subcategory=""]').attr('status', 'on');
	}
	else {
		chip.attr('status', 'on');
		st.subcategory = sub;
	}
	storeApplyFilters(win);
});

$(document).on('click', '.store_item_type', function() {
	if ($(this).is(':disabled')) { return; }
	var win = storeWindowFor(this);
	var st = storeStateFor(win);
	var chip = $(this);
	var type = chip.attr('data-type');
	var on = chip.attr('status') === 'on';
	chip.attr('status', on ? 'off' : 'on');
	st.types[type] = !on;
	localStorage.setItem(storePrefKey(win, 'sit_' + type), on ? 'off' : 'on');
	storeApplyFilters(win);
});

$(document).on('change', '#store_sort', function() {
	var win = storeWindowFor(this);
	var st = storeStateFor(win);
	st.sort = $(this).val() || 'name';
	localStorage.setItem(storePrefKey(win, 'store_sort'), st.sort);
	storeApplyFilters(win);
});

$(document).on('click', '#store_clear_filters', function() {
	var win = storeWindowFor(this);
	var st = storeStateFor(win);
	storeSelect(win, '#store_search').val('');
	localStorage.removeItem(storePrefKey(win, 'store_search'));
	st.search = '';
	st.subcategory = null;
	st.sort = 'name';
	storeSelect(win, '#store_sort').val('name');
	localStorage.removeItem(storePrefKey(win, 'store_sort'));
	storeSelect(win, '.store_item_type').each(function() {
		var type = $(this).attr('data-type');
		$(this).attr('status', 'off');
		st.types[type] = false;
		localStorage.setItem(storePrefKey(win, 'sit_' + type), 'off');
	});
	if (st.category) {
		storeCategoryOpener(st.category, false, win);
	}
	else {
		storeCloseCategory(win);
	}
});

function storeSearch(immediate, win) {
	var w = storeWindowFor(win);
	var st = storeStateFor(w);
	clearTimeout(st.searchTimer);
	var run = function() {
		var search = $.trim(storeSelect(w, '#store_search').val() || '');
		st.search = search;
		if (search.length >= 2) {
			localStorage.setItem(storePrefKey(w, 'store_search'), search);
			storeHideDetail(w);
			storeSelect(w, '.store_category').attr('status', 'closed');
			storeSelect(w, '#store_subcategory_bar').hide().empty();
			st.subcategory = null;
			storeSelect(w, '#store_browse_prompt').hide();
			var request = ++st.request;
			$.ajax({
				url: '/store/search',
				type: 'POST',
				data: { search: search, timestamp: Date.now() },
				success: function(response) {
					if (request != st.request) { return; }
					storeSelect(w, '#store_items_grid').html(response.content);
					storeSelect(w, '#items_view').scrollTop(0);
					storeApplyFilters(w);
				}
			});
		}
		else {
			localStorage.removeItem(storePrefKey(w, 'store_search'));
			st.search = '';
			if (st.category) {
				storeCategoryOpener(st.category, true, w);
			}
			else {
				storeShowPrompt(w);
			}
		}
	};
	if (immediate) {
		run();
	}
	else {
		st.searchTimer = setTimeout(run, 250);
	}
}

$(document).on('click', '.store_item', function() {
	var win = storeWindowFor(this);
	var item = $(this).attr('item');
	if (!quote || quote.item !== item) {
		quote = { info: {}, model: [], options: {} };
	}
	storeItem(item, quote, win);
});

function storeItem(item, quote, win) {
	var w = storeWindowFor(win);
	if (!quote) { quote = { info: {}, model: [], options: {} }; }
	var manufacturer = storeSelect(w, '#item_manufacturer_select').val();
	var jQuote = JSON.stringify(quote);
	$.ajax({
		url: '/store/item',
		type: 'GET',
		data: { item: item, manufacturer: manufacturer, quote: jQuote },
		success: function(response) {
			storeSelect(w, '#item_view').html(response.template);
			storeSelect(w, '#item_view').prepend($('<button type="button" class="store_text_button store_detail_back"></button>').text(storeT('Back to items')));
			storeSelect(w, '#item_view').scrollTop(0);
			storeSelect(w, '#main_window').addClass('store_detail_open');
			storeSelect(w, '#item_manufacturer_select').val(manufacturer);
			storeSelect(w, '#specs').html(response.settings ? response.settings.specs : '');
			storeSelect(w, '#specs_toggle').show();
			if (cx_uuid != '') {
				storeSelect(w, '.save_quote').attr('cx', cx_uuid).show();
			}
			if (quote.item) {
				populateQuote(quote, w);
			}
			else {
				saveQuote(w);
			}
			storeItemTaxRefresh(w);
			if (!response.settings) {
				setTimeout(function() { storeCloseDetail(w); }, 2000);
			}
		}
	});
}

function storeHideDetail(win) {
	storeSelect(win, '#main_window').removeClass('store_detail_open');
	storeSelect(win, '#item_view').empty();
	storeSelect(win, '#specs_toggle, #specs_balloon').hide();
}

function storeCloseDetail(win) {
	storeHideDetail(win);
	// The quote is the page's one cart, so closing a detail does not erase it
	// for another Store window; only this view stops showing it.
	localStorage.removeItem('quote');
	quote = { info: {}, model: [], options: {} };
}

$(document).on('click', '.store_detail_back', function() {
	storeHideDetail(storeWindowFor(this));
});

$(document).on('change', '#item_manufacturer_select', function() {
	var win = storeWindowFor(this);
	var item = $(this).closest('.item').attr('item');
	storeItem(item, saveQuote(win), win);
});

function populateQuote(quote, win) {
	var w = storeWindowFor(win);
	storeSelect(w, '.item_model').attr('select', 'off');
	storeSelect(w, '.item_option').attr('select', 'off');
	storeSelect(w, '.item').find('.store_movement').val(quote['movement']);
	var model = storeSelect(w, '.item_model[uuid="' + quote.model.uuid + '"]');
	model.attr('select', 'on');
	model.attr('price', numeral(quote.model.price).value());
	model.attr('discount', numeral(quote.model.discount).value());
	model.find('.quantity').val(quote.model.quantity);
	model.find('.unit').val(quote.model.unit);
	console.log(quote.model);
	if (quote.model['description']) {
		model.find('.description').html(quote.model['description']);
	}
	storeSelect(w, '.price_display[uuid="' + model.attr('uuid') + '"]').text(numeral(model.attr('price')).format('$0.00'));
	$.each(quote.options, function(i,v) {
		$.each(v, function(o,option) {
			var optional = storeSelect(w, '.item_option[uuid="' + option.uuid + '"]');
			optional.attr('select','on');
			optional.attr('price', option.price);
			optional.attr('discount', option.discount);
			storeSelect(w, '.price_display[uuid="' + option.uuid + '"]').text(numeral(option.price).format('$0.00'));
			optional.find('.quantity').val(option.quantity || 1);
			optional.find('.unit').val(option.unit || 1);
			if (option['description']) {
				optional.find('.option_description').html(option['description']);
			}
		});
	});
	saveQuote(w);
}

$(document).on('change', '.store_movement', function() {
	var win = storeWindowFor(this);
	var value = $(this).val();
	storeSelect(win, '.store_movement').val(value);
	settingSetter({ 'app': 'store', 'setting': 'store_movement', 'value': value });
});

$(document).on('click', '#specs_toggle', function() {
	var win = storeWindowFor(this);
	if (storeSelect(win, '#specs_balloon').is(':visible')) {
		storeSelect(win, '#specs_balloon').hide();
	}
	else {
		storeSelect(win, '#specs_balloon').show();
	}
});
$(document).on('click', '.item_image_thumb', function() {
	var win = storeWindowFor(this);
	var t = $(this);
	var item = storeSelect(win, '.item');
	var st = item.parent().scrollTop();

	if (t.attr('type') == 'image') {
		var main_image = storeSelect(win, '#store_main_image');
		if (main_image.attr('src') == t.attr('pre_src')) {
			item.parent().scrollTop(st - main_image.height());
			main_image.attr('src','').hide();
		}
		else {
			var ps = main_image.attr('src');
			main_image.attr('src', t.attr('pre_src')).show();
			storeSelect(win, '#store_main_video').hide();
			if (ps == '') {
				item.parent().scrollTop(st - main_image.height());
			}
		}
	}
	else if (t.attr('type') == 'video') {
		var main_video = storeSelect(win, '#store_main_video');
		if (main_video.attr('src') == t.attr('pre_src')) {
			item.parent().scrollTop(st - main_video.height());
			main_video.attr('src','').hide();
		}
		else {
			var ps = main_video.attr('src');
			main_video.attr('src', t.attr('pre_src')).show();
			storeSelect(win, '#store_main_image').hide();
			if (ps == '') {
				item.parent().scrollTop(st - main_video.height());
			}
		}
	}
});

$(document).on('click', '.store_item_cancel_button', function() {
	storeCloseDetail(storeWindowFor(this));
});

$(document).on('click', '.save_quote', function() {
	storeWriter();
});

function saveQuote(win) {
	var w = storeWindowFor(win);
	var timestamp = Date.now();
	quote['item'] = storeSelect(w, '#item').attr('item');
	quote['uuid'] = storeSelect(w, '#item').attr('uuid') || 'new';
	quote['id'] = storeSelect(w, '.item').attr('quote_id');
	quote['movement'] = storeSelect(w, '.item').find('.store_movement').val();
	quote['timestamp'] = timestamp;
	storeSelect(w, '.item_model[select="on"]').each(function(i,v) {
		var model = $(v);
		var uuid = model.attr('uuid');
		var price = model.attr('price');
		var cost = model.attr('cost');
		var discount = model.attr('discount');
		var name = model.attr('name');
		var quantity = model.find('.quantity').val();
		var unit = model.find('.unit').val();
		var description = model.find('.model_description').html();
		console.log(description);
		var tax = price * sales_tax - price;
		quote['model'] = { 
			timestamp: timestamp, 
			uuid: uuid, 
			name: name, 
			price: price, 
			quantity: quantity, 
			unit: unit, 
			discount: discount, 
			cost: cost, 
			tax: tax, 
			tax_rate: sales_tax,
			description: description
		};
	});
	storeSelect(w, '.item_option[select="on"]').each(function(i,v) {
		var option = $(v);
		var uuid = $(v).attr('uuid');
		var category = $(v).attr('option_category');
		if (quote['options'][category] == undefined) {
			quote['options'][category] = [];
		}

		$.each(quote['options'][category], function(n,va) {
			console.log(va);
			console.log(uuid);
			if (va) {
				if (va.uuid == uuid) {
					quote['options'][category].splice(n,1);
				}
				else {

				}
			} else { console.log('missing'); console.log(va); }
		});

		var uuid = option.attr('uuid');
		var price = option.attr('price');
		var cost = option.attr('cost');
		var discount = option.attr('discount');
		var name = option.attr('name');
		var category = option.attr('option_category');
		var quantity = option.find('.quantity').val();
		var description = option.find('.option_description').html();
		var unit = option.find('.unit').val();
		var tax = price * sales_tax - price;
		var seen_it = 0;
		var data = { 
			uuid: uuid, 
			category: category, 
			cost: cost, 
			price: price, 
			description: description, 
			quantity: quantity, 
			unit: unit, 
			discount: discount, 
			name: name, 
			timestamp: timestamp, 
			tax: tax, 
			tax_rate: sales_tax 
		};
		quote['options'][category].push(data);


	});
	quote['numbers'] = doTheMath(w);
	localStorage.setItem('quote', JSON.stringify(quote));
	return quote;
}

$(document).on('click', '.delete_quote', function() {
	var win = storeWindowFor(this);
	var a = $(this);
	var timestamp = Date.now();
	var uuid = a.attr('uuid');
	var server_time = a.closest('.quote').attr('server_time');
	var cx_uuid = a.attr('cx_uuid');
	var type = a.attr('doc_type');
	var armed = a.attr('armed');
	if (armed == 'yes') {
		$.ajax({
			url: '/store/quote/delete',
			type: 'POST',
			data: { server_time: server_time, timestamp: timestamp, uuid: uuid, cx_uuid: cx_uuid, type: type },
			success: function(response) {
				customerList(cx_uuid, type, win);
			}
		});
	}
	else {
		a.attr('armed', 'yes');
		a.css({'background-color': '#d64570' });
		setTimeout(function() {
			a.css({'background-color': '' });
			a.attr('armed', 'no');			
		},2000);
	}
});

$(document).on('click', '.pi', function() {
	var win = storeWindowFor(this);
	var pi = $(this);
	if (pi.is('input')) {
		return;
	}
	storeSelect(win, '.pi').each(function(i,v) {
		if ($(v).is('input')) {
			$(v).hide();
		}
		else {
			$(v).show();
		}
	});
	var edit = storeSelect(win, '#' + pi.attr('id') + '_edit');
	edit.val(numeral(pi.text()).value());
	edit.show();
	edit.focus();
	
	pi.hide();
});

$(document).on('change', '.pi', function() {
	var win = storeWindowFor(this);
	var pi = $(this);
	if (!pi.is('input')) {
		return;
	}
	pi.hide();
	var id = pi.attr('id');
	markupCalculator(id, win);
	id = id.replace('_edit','');
	storeSelect(win, '#' + id).show();
});

$(document).on('click', '.quote_move', function() {
	var win = storeWindowFor(this);
	var a = $(this);
	var timestamp = Date.now();
	var uuid = a.attr('uuid');
	var cx_uuid = a.attr('cx_uuid');
	var action = a.attr('action');
	var type = a.attr('type');
	$.ajax({
		url: '/store/quote/move',
		type: 'POST',
		data: { timestamp: timestamp, uuid: uuid, cx_uuid: cx_uuid, action: action, type: type },
		success: function(response) {
			var r = {};
			try { r = JSON.parse(response); } catch (e) { r = response || {}; }
			if (r && r.ok) {
				customerList(cx_uuid, 'invoice', win);
				if (typeof storeCartAlert === 'function') {
					storeCartAlert(storeT('Invoice {0} created.').replace('{0}', r.id || ''));
				}
			}
			else if (typeof storeCartAlert === 'function') {
				storeCartAlert((r && r.error) || storeT('The invoice could not be created.'));
			}
		}
	});
});

$(document).on('click', '.print', function() {
	var timestamp = Date.now();
	var type = $(this).attr('type');
	var cx_uuid = $(this).attr('cx_uuid');
	var uuid = $(this).attr('uuid');
	$.ajax({
		url: '/store/print',
		type: 'GET',
		data: { 
			timestamp: timestamp, 
			type: type, 
			uuid: uuid, 
			cx_uuid: cx_uuid 
		},
		success: function(response) {
			storePrintPrepare(response, { type: type, uuid: uuid, cx_uuid: cx_uuid });
			if ($('#printer_title').length > 0) {
				$('title').text($('#printer_title').text());
			}
			
		}
	});
});

$(document).on('click', '.email', function() {
	var timestamp = Date.now()
	var type = $(this).attr('type');
	var cx_uuid = $(this).attr('cx_uuid');
	var uuid = $(this).attr('uuid');

	$.ajax({
		url: '/store/email',
		type: 'GET',
		data: {
			timestamp: timestamp,
			type: type,
			uuid: uuid,
			cx_uuid: cx_uuid
		},
		success: function(response) {
			windowDrawerOpener('store', response.html);
		}
	});


});


$(document).on('click', '#printer_view', function() {
	$('#everything').show();
	$('#printer_view').hide();
	$('title').text(original_title);
});


// The cart owns the document now; the save icon saves the cart as a quote.
// (The function lives in store/cart.js, loaded with this script.)
function storeWriter() {
	storeCartSaveQuote();
}

$(document).on('click', '.quote_title', function() {
	var win = storeWindowFor(this);
	var uuid = $(this).attr('uuid');
	$.ajax({
		url: '/store/quote/load',
		type: 'GET',
		data: { uuid: uuid },
		success: function(response) {
			storeItem(response.item, response, win);
			storeSelect(win, '#main_viewer').html('').hide().attr('type', '');
		}
	});


});

$(document).on('click', '.item_model', function(e) {
	if ($(e.target).is('.unit, .quantity, .description, .pricing')) {
		return;
	}
	var win = storeWindowFor(this);
	var model = $(this);
	var timestamp = Date.now();
	var selected = model.attr('select');
	var uuid = model.attr('uuid');
	var price = model.attr('price');
	var cost = model.attr('cost');
	var name = model.attr('name');
	storeSelect(win, '.item_model').attr('select', 'off');
	quote['model'] = { timestamp: timestamp, uuid: uuid, price: price, cost: cost, name: name };
	if (selected == 'on') {

	}
	else {
		model.attr('select', 'on');
	}
	saveQuote(win);
});

$(document).on('change blur focus', '.model_description, .option_description', function() {
	saveQuote(storeWindowFor(this));
});

$(document).on('change blur focus', '.pricing', function() {
	var win = storeWindowFor(this);
	var p = $(this);
	var price = p.html();
	var i;
	if (p.closest('.item_model').length > 0) {
		i = p.closest('.item_model');
	} else if (p.closest('.item_option').length > 0) {
		i = p.closest('.item_option');
	}
	if (i.length > 0) {
		price = price.replace(/[^0-9.]/, '');
		var fprice = '$' + numeral(price).format('0.00');
		if (p.hasClass('original_price_display')) {
			i.attr('original_price', price);
			i.attr('price', price);
			i.find('.original_price_display').html(fprice);
			i.find('.price_display').html(fprice);
		} else {
			i.attr('price', price);
			i.attr('original_price', price);
			i.find('.original_price_display').html(fprice);
			i.find('.price_display').html(fprice);
		}

		saveQuote(win);
	}



});


$(document).on('click', '.item_option', function(e) {
	if ($(e.target).is('.unit, .quantity, .description, .pricing')) {
		return;
	}
	var win = storeWindowFor(this);
	var option = $(this);
	var timestamp = Date.now();
	var category = option.attr('option_category');
	var selected = option.attr('select');

	var option_category = storeSelect(win, '.item_option_category[option_category="' + category + '"]');
	var grouping = option_category.attr('grouping') || 1;
	if (quote['options'][category] == undefined) {
		quote['options'][category] = [];
	}
	var selected_options = quote['options'][category].sort((a, b) => numeral(a.timestamp).value() - numeral(b.timestamp).value());;
	if (selected == 'on') {
		option.attr('select', 'off');
		$.each(selected_options, function(i,v) {
			if (v != undefined && option.attr('uuid') == v.uuid) {
				quote['options'][category].splice(i,1);
			}
			
		});
	}
	else {
		option.attr('select', 'on');
		var uuid = option.attr('uuid');
		var price = option.attr('price');
		var cost = option.attr('cost');
		var name = option.attr('name');
		var category = option.attr('option_category');
		var tax = (price * sales_tax) - price;
		quote['options'][category].push({ uuid: uuid, category: category, cost: cost, price: price, name: name, timestamp: timestamp, tax: tax, tax_rate: sales_tax });
	}

		storeSelect(win, '.item_option[option_category="' + category + '"]').attr('select', 'off');

		selected_options.splice(0, selected_options.length -  grouping);
		$.each(selected_options, function(i,v) {
			storeSelect(win, '.item_option[uuid="' + v.uuid + '"]').attr('select', 'on');
		});
		saveQuote(win);
	});

	$(document).on('change', '.quantity, .unit', function() {
		saveQuote(storeWindowFor(this));
	});

	$(document).on('click', '.quantity, .unit', function(e) {
		e.preventDefault();
	});

	$(document).on('click', '.custom_item_selection_add_toggle', function() {
		var win = storeWindowFor(this);
		var t = $(this);
		var type = t.attr('type');
		var item = t.closest('.item').attr('item');
		var ci = storeSelect(win, '.custom_item_selection[type="' + type + '"]');
		if (ci.is(':visible')) {
			ci.hide();
		} else {
			$.ajax({
				url: '/manager/store/custom_item/toggle',
				type: 'GET',
				data: { item: item, type: type },
				success: function(response) {
					console.log(response);
					ci.html(response['template']).show();
				}
			});
		}
	});

	$(document).on('click', '.custom_item_selection_save', function() {
		var win = storeWindowFor(this);
		var form = $(this).closest('.custom_item_selection');
	var item = form.attr('item');
	var type = form.attr('type');
	var data = { item: item, type: type };
	form.find('.custom_item_attribute').each(function(i,v) {
		var val = $(v).val();
		if ($(v).attr('type') == 'checkbox') {
			if ($(v).prop('checked') == true) {
				val = 'on';
			} else {
				val = 'off';
			}
		}
		data[$(v).attr('att')] = val;
	});

	$.ajax({
		url: '/manager/store/custom_item/add',
		type: 'POST',
		data: data,
		success: function(response) {
			console.log(response);
			if (response['name']) {
				if (!quote['custom']) {
					quote['custom'] = { model: [], option: [] };
				}
				quote['custom'][type].push(response);
				storeItem(item, quote, win);
			}
		}
	});

});

function doTheMath(win) {
	var w = storeWindowFor(win);
	var total_price = 0;
	var total_cost = 0;
	var total_discount = 0;
	var price = numeral(storeSelect(w, '.item').attr('price')).value();
	var model_quantity = numeral(storeSelect(w, '.item_model[select="on"]').find('.quantity').val() || 1).value();
	var model_price = numeral(storeSelect(w, '.item_model[select="on"]').attr('original_price')).value();

	var model_cost = numeral(storeSelect(w, '.item_model[select="on"]').attr('cost')).value();
	var model_discount = numeral(storeSelect(w, '.item_model[select="on"]').attr('discount')).value();
	var option_price = 0;
	var option_cost = 0;
	var option_discount = 0;
	var option_quantity = 1;
	storeSelect(w, '.item_option[select="on"]').each(function(i,v) {
		option_quantity = numeral($(v).find('.quantity').val() || 1).value();
		option_price += numeral($(v).attr('original_price')).value() * option_quantity;
		option_cost += numeral($(v).attr('cost')).value() * option_quantity;
		option_discount += numeral($(v).attr('discount')).value() * option_quantity;
		option_quantity = 1;
	});
	// the model is charged by its quantity as the options are: a quantity that
	// only rode along in the quote used to price as one
	total_discount = Math.abs(model_discount * model_quantity + option_discount) * -1;
	total_price = model_price * model_quantity + option_price + total_discount;
	total_cost = model_cost * model_quantity + option_cost;

	var markup = (total_price / total_cost - 1);
	if (markup == Infinity) {
		markup = 1;
	}
	var r = {
		subtotal: total_price,
		cost: total_cost,
		markup: markup,
		discount: total_discount,
		tax: (sales_tax * total_price) - total_price,
		total: sales_tax * total_price,
		tax_rate: sales_tax,
	};
	storeSelect(w, '.display_price').text(numeral(r.subtotal).format('$0.00'));
	storeSelect(w, '.display_cost').text(numeral(r.cost).format('$0.00'));
	storeSelect(w, '.display_markup').text(numeral(r.markup).format('0.00%'));
	storeSelect(w, '.display_discount').text(numeral(r.discount).format('$0.00'));
	storeSelect(w, '.display_tax').text(numeral(r.tax).format('$0.00'));
	storeSelect(w, '.display_total').text(numeral(r.total).format('$0.00'));
	storeItemTaxRefresh(w);

	return r;
}

// The item's own tax selection. The catalog is the server's list; a selection
// that names none uses the Store default, exactly as the register does. When
// the Store's tax switch is off there is no tax and the picker is inert.
function storeItemTaxSettings() {
	if (typeof jawnos_store_tax !== 'undefined' && jawnos_store_tax) { return jawnos_store_tax; }
	return { enabled: false, default_codes: [], catalog: (typeof jawnos_tax_catalog !== 'undefined' && jawnos_tax_catalog) ? jawnos_tax_catalog : [] };
}

function storeItemTaxPrice(win) {
	var w = storeWindowFor(win);
	var value = numeral(storeSelect(w, '.display_price').first().text()).value();
	if (isNaN(value) || value === null) { value = numeral(storeSelect(w, '.item').attr('price')).value(); }
	return isNaN(value) || value === null ? 0 : value;
}

function storeItemTaxRefresh(win) {
	var w = storeWindowFor(win);
	var picker = storeSelect(w, '#item_tax_codes');
	if (!picker.length) { return; }
	var settings = storeItemTaxSettings();
	var price = storeItemTaxPrice(w);
	if (!settings.enabled) {
		picker.prop('disabled', true);
		storeSelect(w, '.display_tax').text(numeral(0).format('$0.00'));
		storeSelect(w, '.display_total').text(numeral(price).format('$0.00'));
		return;
	}
	picker.prop('disabled', false);
	var codes = picker.val() || [];
	if (typeof codes === 'string') { codes = [codes]; }
	if (!codes.length) { codes = settings.default_codes || []; }
	var catalog = settings.catalog || [];
	var percent = 0;
	$.each(codes, function(i, code) {
		$.each(catalog, function(j, entry) {
			if (entry && String(entry.code).toLowerCase() === String(code).toLowerCase()) {
				percent += parseFloat(entry.rate) || 0;
			}
		});
	});
	var tax = Math.round(price * percent) / 100;
	storeSelect(w, '.display_tax').text(numeral(tax).format('$0.00'));
	storeSelect(w, '.display_total').text(numeral(price + tax).format('$0.00'));
}

$(document).on('change', '#item_tax_codes', function() {
	var win = storeWindowFor(this);
	var item = storeSelect(win, '#item').attr('item') || storeSelect(win, '.item').attr('item');
	var codes = $(this).val() || [];
	if (typeof codes === 'string') { codes = [codes]; }
	if (item) {
		$.ajax({
			url: '/manager/setting_setter',
			type: 'POST',
			data: {
				app: item,
				setting: 'tax_codes',
				device: (typeof device !== 'undefined' && device !== null) ? device : '',
				value: JSON.stringify(codes),
				timestamp: Date.now()
			}
		});
	}
	storeItemTaxRefresh(win);
});

function markupCalculator(id, win) {
	var w = storeWindowFor(win);
	var angle = storeSelect(w, '#' + id);
	var formatted_id = id.replace('_edit','');
	var type = angle.attr('angle');
	var value = angle.val();
	var quote = saveQuote(w);
	if (type == 'markup') {
		storeSelect(w, '#' + formatted_id).text(numeral(value).format('0.00%'));
	}
	else {
		storeSelect(w, '#' + formatted_id).text(numeral(value).format('$0.00'));
	}
	var r = {

	};
	if (type == 'total') {
		r.total = numeral(value).value();
		r.subtotal = r.total / sales_tax;
		r.tax = ( r.subtotal * sales_tax ) - r.subtotal;
		storeSelect(w, '.display_price').text(numeral(r.subtotal).format('$0.00'));
		storeSelect(w, '.display_tax').text(numeral(r.tax).format('$0.00'));

	}
	else if (type == 'price') {
		r.subtotal = numeral(value).value();
		r.total = r.subtotal * sales_tax;
		var tax = ( r.subtotal * sales_tax ) - r.subtotal;
		storeSelect(w, '.display_total').text(numeral(r.total).format('$0.00'));
		storeSelect(w, '.display_tax').text(numeral(r.tax).format('$0.00'));
	}
	else if (type == 'cost') {

	}
	else if (type == 'markup') {

	}
	else if (type == 'discount') {

	}

	var ratio = quote.numbers.subtotal / r.subtotal;
	var discount = 0;
	storeSelect(w, '.item_model,.item_option').each(function(i,v) {
		if ($(v).attr('select') == 'on') {
			var percentage = (numeral($(v).attr('price')).value() + numeral($(v).attr('discount')).value()) / quote['numbers']['subtotal'];
			var original_price = numeral($(v).attr('original_price')).value();
			var discounted = numeral($(v).attr('original_discount')).value();
			var new_price = r.subtotal * percentage;

			discounted = (new_price - original_price);
			discount += (new_price - original_price);
			$(v).attr('discount', discounted);
			$(v).attr('price', new_price);
			var uuid = $(v).attr('uuid');
			var opd = storeSelect(w, '.original_price_display[uuid="' + uuid + '"]');
			var pd = storeSelect(w, '.price_display[uuid="' + uuid + '"]');
			pd.text(numeral(new_price).format('$0.00'));
			if (discounted != 0) {
				opd.show();
				pd.attr('data-discounted', 'yes');
			}
			else {
				opd.hide();
				pd.removeAttr('data-discounted');
			}
		}

	});

	storeItemTaxRefresh(w);
}


$(document).on('keyup click change', '#customer_search', function() {
	var win = storeWindowFor(this);
	var search = $(this).val();
	var movement = storeSelect(win, '.store_movement').val();
	$.ajax({
		url: '/manager/store/customer_search',
		type: 'GET',
		data: { search: search, movement: movement },
		success: function(response) {
			if (response.count > 0) {
				storeSelect(win, '#customer_search_results').html(response.results).show();
			}
			else {
				storeSelect(win, '#customer_search_results').html('').hide();
			}
		}
	});
});

$(document).on('click', '.cx_result', function() {
	var win = storeWindowFor(this);
	var cx = $(this).attr('cx');
	storeSelect(win, '#customer_search_results').hide();
	storeSelect(win, '#customer_cancel').show();
	customerGrabber(cx, win);
});

function customerGrabber(cx, win) {
	var w = storeWindowFor(win);
	$.ajax({
		url: '/manager/store/customer_load',
		type: 'GET',
		data: { cx: cx },
		success: function(response) {
			storeSelect(w, '#customer').html(response.content);
			storeSelect(w, '#customer_search').val(response.formatted_name);
			cx_uuid = response.settings.uuid;
			storeSelect(w, '.save_quote').attr('cx', cx_uuid).show();
			storeSelect(w, '#store_register_bottom_open').hide();
			storeSelect(w, '#customer_cancel').show();
			localStorage.setItem('cx_uuid', cx_uuid);
			storeSelect(w, '#customer_search_results').hide();
			if (storeSelect(w, '#main_viewer').is(':visible')) {
				var list = storeSelect(w, '#main_viewer').attr('type');
				customerList(cx_uuid, list, w);
			}
			storeSelect(w, '#customer_search').hide();
			storeSelect(w, '.customer_name').text(response.formatted_name).attr('data-jw-action', 'appointment-grabber').attr('data-jw-app', response.settings.app);
		}
	});
}

$(document).on('click', '.customer_action', function() {
	var win = storeWindowFor(this);
	var list = $(this).attr('data-list');
	if (!list) { return; }
	if (storeSelect(win, '#main_viewer').is(':visible') && storeSelect(win, '#main_viewer').attr('type') == list) {
		storeSelect(win, '#main_viewer').html('').hide().attr('type','');
	}
	else {
		customerList(cx_uuid, list, win);
	}
});

function customerList(cx, list, win) {
	var w = storeWindowFor(win);
	var routes = {
		quotes: '/manager/store/customer_list',
		invoice: '/manager/store/customer_list',
		register: '/manager/store/customer_register',
		correspondence: '/manager/store/customer_correspondence'
	};
	var url = routes[list];
	if (!url) { return; }
	var data = { cx: cx };
	if (list === 'quotes' || list === 'invoice') {
		data.list = list;
	}
	$.ajax({
		url: url,
		type: 'GET',
		data: data,
		success: function(response) {
			storeSelect(w, '#main_viewer').html(response.content).show();
			storeSelect(w, '#main_viewer').attr('type', list);
		}
	});
}

$(document).on('click', '.main_viewer_cancel_button', function() {
	storeSelect(storeWindowFor(this), '#main_viewer').html('').hide().attr('type', '');
});

$(document).on('click', '#customer_cancel', function() {
	var win = storeWindowFor(this);
	cx_uuid = '';
	storeSelect(win, '#cx').remove();
	storeSelect(win, '.save_quote').hide();
	storeSelect(win, '#customer_search').val('');
	storeSelect(win, '#customer_cancel').hide();
	storeSelect(win, '#customer_search').show();
	storeSelect(win, '.customer_name').hide().text('');
	storeSelect(win, '#store_register_bottom_open').show();
	storeSelect(win, '#main_viewer').html('').hide().attr('type','');
	localStorage.removeItem('cx_uuid');
});

$(document).on('keydown', function(e) {
	if (topWindow() == 'store') {
/*
		if (e.keyCode == 37) {
			galleryImageControl('prev');
		}
		if (e.keyCode == 39) {
			galleryImageControl('next')
		}
*/
	}
});

// ---- crypto payment on an invoice ------------------------------------------
// The seller asks for a coin amount to an address, then records what arrived.
// A PAY1Z proof, when given, is verified by the server and countersigned; a
// device with an enrolled fingerprint asks for it before the record is made.
function cryptoPayWallets(scope) {
	try { return JSON.parse(scope.attr('data-wallets') || '[]'); } catch (e) { return []; }
}

function cryptoPayAddress(scope) {
	var opt = scope.find('#crypto_pay_wallet option:selected');
	var address = opt.attr('data-address') || '';
	scope.find('#crypto_pay_address').text(address || '(no address saved)');
	var img = scope.find('#crypto_pay_qr');
	if (address) {
		// Bitcoin wallets understand the BIP21 request; the amount pre-fills the
		// send screen, which is the best guard against a wrong or repeated amount.
		var asset = scope.find('#crypto_pay_asset').val() || '';
		var amount = (scope.find('#crypto_pay_amount').val() || '').replace(/[^0-9.]/g, '');
		var text = (asset === 'BTC' && amount && amount !== '.') ? ('bitcoin:' + address + '?amount=' + amount) : address;
		img.attr('src', '/manager/crypto/qr?text=' + encodeURIComponent(text)).show();
	}
	else {
		img.removeAttr('src').hide();
	}
}

function cryptoPayRefresh(scope) {
	var asset = scope.find('#crypto_pay_asset').val();
	var wallets = cryptoPayWallets(scope).filter(function(w) { return w.asset === asset; });
	var ws = scope.find('#crypto_pay_wallet');
	ws.empty();
	if (!wallets.length) {
		ws.append($('<option>').attr('value', '').text('(no wallet for this coin)'));
		scope.find('#crypto_pay_address').text('');
		scope.find('#crypto_pay_qr').removeAttr('src').hide();
		scope.find('#crypto_pay_fiat').text('no wallet');
		return;
	}
	wallets.forEach(function(w) {
		ws.append($('<option>')
			.attr('value', w.app)
			.attr('data-address', w.address || '')
			.text(w.formatted_name + (w.label ? ' · ' + w.label : '')));
	});
	cryptoPayAddress(scope);
	var balance = numeral(scope.attr('data-balance')).value();
	$.getJSON('/manager/crypto/rates', function(r) {
		var rate = (r && r.rates) ? r.rates[asset] : null;
		if (!rate) { scope.find('#crypto_pay_fiat').text('no rate loaded'); return; }
		scope.find('#crypto_pay_amount').val(numeral(balance / rate).format('0.00000000'));
		scope.find('#crypto_pay_fiat').text('≈ ' + numeral(balance).format('$0.00') + ' at ' + numeral(rate).format('$0,0.00'));
		cryptoPayAddress(scope);
	});
}

$(document).on('click', '.crypto_payment', function() {
	var icon = $(this);
	$.post('/manager/store/crypto_panel', {
		uuid: icon.attr('uuid'), cx_uuid: icon.attr('cx_uuid'), timestamp: Date.now()
	}, function(r) {
		if (!r || !r.ok) { alert((r && r.error) || 'could not open the crypto payment'); return; }
		$('#crypto_pay').remove();
		$('body').append(r.html);
		cryptoPayRefresh($('#crypto_pay'));
	}, 'json');
});

$(document).on('change', '#crypto_pay_asset', function() {
	cryptoPayRefresh($(this).closest('#crypto_pay'));
});

$(document).on('change', '#crypto_pay_wallet', function() {
	cryptoPayAddress($(this).closest('#crypto_pay'));
});

$(document).on('input change', '#crypto_pay_amount', function() {
	cryptoPayAddress($(this).closest('#crypto_pay'));
});

$(document).on('click', '#crypto_pay_close', function() {
	$('#crypto_pay').remove();
});

$(document).on('click', '#crypto_pay_copy', function() {
	var text = $(this).closest('#crypto_pay').find('#crypto_pay_address').text();
	if (!text) { return; }
	var input = $('<input>').val(text).appendTo('body').trigger('select');
	try { document.execCommand('copy'); } catch (e) {}
	input.remove();
});

$(document).on('click', '#crypto_pay_record', function() {
	var scope = $(this).closest('#crypto_pay');
	var status = scope.find('#crypto_pay_status');
	var data = {
		uuid: scope.attr('data-uuid'),
		cx_uuid: scope.attr('data-cx'),
		asset: scope.find('#crypto_pay_asset').val(),
		amount: scope.find('#crypto_pay_amount').val(),
		account: scope.find('#crypto_pay_wallet').val(),
		address: scope.find('#crypto_pay_address').text(),
		txid: scope.find('#crypto_pay_txid').val(),
		proof: scope.find('#crypto_pay_proof').val(),
		timestamp: Date.now()
	};
	function postPayment() {
		status.text('recording…');
		$.post('/manager/store/crypto_payment', data, function(r) {
			if (!r || !r.ok) {
				status.text((r && r.need_biometric)
					? (r.need_other_device ? 'another device must approve — press Verify again' : 'fingerprint confirmation is needed — try again')
					: ((r && r.error) || 'could not record'));
				return;
			}
			var label = r.verified === 'crest'
				? (r.payer_known ? 'attested by a known crest' : 'attested by a new crest')
				: (r.verified === 'crest-unsigned' ? 'proof verified (not countersigned)' : 'recorded (no crest proof)');
			status.text(label + ' · balance ' + numeral(r.balance).format('$0.00')
				+ ((r.overpaid && r.overpaid > 0) ? ' · overpaid by ' + numeral(r.overpaid).format('$0.00') + ' — return the extra' : ''));
			customerList(scope.attr('data-cx'), 'invoice', storeWindowFor(scope));
			setTimeout(function() { scope.remove(); }, 1400);
		}, 'json').fail(function() { status.text('could not record'); });
	}
	var mode = scope.attr('data-bio') || 'none';
	if (mode === 'self') {
		if (typeof jawnosBiometricVerify !== 'function' || !window.JawnBiometricKey) {
			status.text('This device has no fingerprint key here — record from the phone with the fingerprint.');
			return;
		}
		jawnosBiometricVerify(function(t) { status.text(t); }).then(function(proof) {
			data.bio_nonce = proof.nonce;
			data.bio_signature = proof.signature;
			postPayment();
		}).catch(function(err) {
			status.text((typeof jawnosBiometricError === 'function') ? jawnosBiometricError(err) : 'fingerprint not accepted');
		});
	}
	else if (mode === 'other') {
		status.text('asking another device in the house for a fingerprint…');
		$.post('/manager/crypto/payment_request', data, function(r) {
			if (!r || !r.ok) { status.text((r && r.error) || 'no device could be asked'); return; }
			var id = r.id;
			var started = Date.now();
			var iv = setInterval(function() {
				if (Date.now() - started > 120000) {
					clearInterval(iv);
					status.text('the request expired — try again');
					return;
				}
				$.getJSON('/manager/crypto/payment_request', { id: id }, function(s) {
					if (!s || !s.ok) { return; }
					if (s.approved) {
						clearInterval(iv);
						status.text('approved by ' + (s.by || 'another device') + '…');
						data.payment_request_id = id;
						postPayment();
					}
					else if (s.expired) {
						clearInterval(iv);
						status.text('the request expired — try again');
					}
				});
			}, 1500);
		}, 'json').fail(function() { status.text('no device could be asked'); });
	}
	else {
		postPayment();
	}
});

$(document).on('click', '#crypto_pay_crest_copy', function() {
	var text = $('#crypto_pay_crest').text();
	if (!text) { return; }
	var input = $('<input>').val(text).appendTo('body').trigger('select');
	try { document.execCommand('copy'); } catch (e) {}
	input.remove();
});

// ---- printing ---------------------------------------------------------------
// The receipt is paper in the browser. A default printer prints at once; with
// no default the bar asks which queue. Save to PDF always uses the same sheet,
// so the file and the ink are the same document.
function storePrintT(text) {
	return (typeof jawnosT === 'function') ? jawnosT(text) : text;
}

function storePrintPrepare(html, meta) {
	var bar = '<div id="store_print_bar">'
		+ '<label for="store_print_printer">' + storePrintT('Printer') + '</label>'
		+ '<select id="store_print_printer"></select>'
		+ '<button type="button" id="store_print_send">' + storePrintT('Print') + '</button>'
		+ '<button type="button" id="store_print_pdf">' + storePrintT('Save to PDF') + '</button>'
		+ '<button type="button" id="store_print_close">' + storePrintT('Close') + '</button>'
		+ '<span id="store_print_status"></span>'
		+ '</div>';
	$('#printer_view').html(bar + html).show();
	$('#printer_view').data('print_meta', meta || {});
	$('#everything').hide();
	storePrintFill();
}

function storePrintFill() {
	$.ajax({
		url: '/store/print/printers',
		type: 'GET',
		data: { timestamp: Date.now() },
		dataType: 'json',
		success: function(response) {
			var printers = (response && response.printers) || [];
			var fallback = (response && response.default) || '';
			var select = $('#store_print_printer').empty();
			if (!printers.length) {
				select.append($('<option>').val('').text(storePrintT('No CUPS printers')));
				$('#store_print_send').prop('disabled', true);
				var found = (response && response.discovered) || [];
				$('#store_print_status').text(found.length
					? storePrintT('A printer is on the network but not in CUPS. Add it in Dev Configuration.')
					: storePrintT('Save to PDF instead, or add a printer in Dev Configuration.'));
				return;
			}
			select.append($('<option>').val('').text(storePrintT('Choose a printer')));
			for (var i = 0; i < printers.length; i++) {
				var p = printers[i] || {};
				var label = p.name + (p.state && p.state !== 'idle' ? ' (' + p.state + ')' : '');
				select.append($('<option>').val(p.name).text(label));
			}
			if (fallback) {
				select.val(fallback);
				$('#store_print_status').text(storePrintT('Printing to') + ' ' + fallback + '…');
				storePrintSend();
			} else {
				select.val('');
			}
		},
		error: function() { $('#store_print_status').text(storePrintT('Could not read the printers.')); }
	});
}

function storePrintSend() {
	var meta = $('#printer_view').data('print_meta') || {};
	var printer = $('#store_print_printer').val() || '';
	if (!printer) {
		$('#store_print_status').text(storePrintT('Choose a printer first.'));
		return;
	}
	var button = $('#store_print_send').prop('disabled', true);
	$('#store_print_status').text(storePrintT('Printing…'));
	$.ajax({
		url: '/store/print/send',
		type: 'POST',
		data: $.extend({}, meta, { printer: printer, timestamp: Date.now() }),
		dataType: 'json',
		success: function(response) {
			if (response && response.ok) {
				$('#store_print_status').text(storePrintT('Sent to') + ' ' + (response.printer || printer) + '.');
			} else {
				$('#store_print_status').text((response && response.error) || storePrintT('The printer did not take it.'));
			}
		},
		error: function() { $('#store_print_status').text(storePrintT('The printer did not take it.')); },
		complete: function() { button.prop('disabled', false); }
	});
}

function storePrintPdf() {
	var meta = $('#printer_view').data('print_meta') || {};
	window.open('/store/print/pdf?' + $.param($.extend({}, meta, { timestamp: Date.now() })), '_blank');
}

$(document).on('click', '#store_print_send', storePrintSend);
$(document).on('click', '#store_print_pdf', storePrintPdf);
$(document).on('click', '#store_print_close', function() {
	$('#printer_view').hide().empty();
	$('#everything').show();
});

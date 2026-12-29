/* [[js-split]]
   universal.js is part 1. The rest live in universal/ in name order:
     01_inventory_time_readings.js - mouse, names, quality inventory, duration and time readings
     02_settings_ajax_hidden.js - fixed times, day processing, setting writes, ajaxSetup, hidden reload
     03_unlock_requests_media_locks.js - unlock confirmations, app-only access, media padlocks
     05_theme_ink_icon_swap.js - theme ink and the icon set swap
     06_biometric_unlock.js - the device's own biometric key
     07_hints_long_press_multiselect.js - hover/touch hints, the pointer hand on clickables, long press menus, multi-selects
     08_device_shares_shadow_mode.js - device shares and the shadow-mode page
     09_webui_diag.js - live page diagnostics the Coding agent's webui live mode asks for
     10_webui_dom.js - structured DOM answers the Coding agent's webui dom mode asks for
   Every page loads these through subs::js_script_urls('public/js/universal.js');
   the gate, homepage, public_view, store, music, manager, locked and
   app_required layouts all expand it, and perl/hooks.pl whitelists the whole
   /js/universal/ folder for a sessionless load. The manager's padlock poll and
   in-place prompt are not here: they are public/js/chunks/padlock.js, loaded on
   the manager only (the locked page owns its own single poll).
   [[/js-split]] */
// Justify items into rows that fill `width` edge to edge. Every item keeps its
// own width/height ratio (ratios[i]), each row shares one height, and items
// are added until the row reaches the preferred `target` height; the final
// short row keeps `target` without stretching. `extra` is fixed width each
// item adds beyond its ratio-scaled part (a card's padding and border), so the
// picture inside still fills its ratio. Returns
// [{ height, items: [{ index, width, ratio }] }].
function jawnosJustifiedRows(ratios, width, target, gap, extra) {
	var rows = [];
	var count = ratios ? ratios.length : 0;
	width = Number(width) || 0;
	target = Number(target) > 0 ? Number(target) : 150;
	gap = Number(gap) || 0;
	extra = Number(extra) || 0;
	if (!count || !(width > 0)) { return rows; }
	var finish = function (row, height, stretch) {
		if (!row.length) { return; }
		var items = [];
		var used = 0;
		for (var k = 0; k < row.length; k++) {
			var w = Math.max(1, Math.round(row[k].ratio * height + extra));
			if (stretch && k === row.length - 1) {
				w = Math.max(1, Math.round(width - used - gap * (row.length - 1)));
			}
			used += w;
			items.push({ index: row[k].index, width: w, ratio: row[k].ratio });
		}
		rows.push({ height: Math.max(1, Math.round(height)), items: items });
	};
	var row = [];
	var sum = 0;
	for (var i = 0; i < count; i++) {
		var ratio = Number(ratios[i]);
		if (!(ratio > 0)) { ratio = 1; }
		var n = row.length + 1;
		var fixed = n * extra + (n - 1) * gap;
		var h = (width - fixed) / (sum + ratio);
		if (h > 0 && h <= target && row.length) {
			row.push({ index: i, ratio: ratio });
			sum += ratio;
			finish(row, h, true);
			row = [];
			sum = 0;
		}
		else {
			row.push({ index: i, ratio: ratio });
			sum += ratio;
		}
	}
	if (row.length) {
		var last = row.length;
		var last_fixed = last * extra + (last - 1) * gap;
		var fit = (width - last_fixed) / sum;
		var h_last = (fit > 0 && fit < target) ? fit : target;
		finish(row, h_last, false);
	}
	return rows;
}

// A salon/scatter wall: like jawnosJustifiedRows, but each row aims at a
// different height (a fixed varied rhythm), so some pictures hang large and
// others small instead of every row and card being the same block. Rows still
// fill the width and each picture keeps its own width/height ratio. Returns
// the same [{ height, items: [{ index, width, ratio }] }] shape.
function jawnosSalonRows(ratios, width, target, gap, extra) {
	var rows = [];
	var count = ratios ? ratios.length : 0;
	width = Number(width) || 0;
	target = Number(target) > 0 ? Number(target) : 150;
	gap = Number(gap) || 0;
	extra = Number(extra) || 0;
	if (!count || !(width > 0)) { return rows; }
	var rhythm = [1.65, 0.8, 1.25, 0.7, 1.45, 0.95, 1.85, 0.75, 1.15, 0.85, 1.35, 1.0];
	var finish = function (row, height, stretch) {
		if (!row.length) { return; }
		var items = [];
		var used = 0;
		for (var k = 0; k < row.length; k++) {
			var w = Math.max(1, Math.round(row[k].ratio * height + extra));
			if (stretch && k === row.length - 1) {
				w = Math.max(1, Math.round(width - used - gap * (row.length - 1)));
			}
			used += w;
			items.push({ index: row[k].index, width: w, ratio: row[k].ratio });
		}
		rows.push({ height: Math.max(1, Math.round(height)), items: items });
	};
	var row = [];
	var sum = 0;
	var index = 0;
	for (var i = 0; i < count; i++) {
		var ratio = Number(ratios[i]);
		if (!(ratio > 0)) { ratio = 1; }
		var n = row.length + 1;
		var fixed = n * extra + (n - 1) * gap;
		var h = (width - fixed) / (sum + ratio);
		var want = target * rhythm[index % rhythm.length];
		if (h > 0 && h <= want && row.length) {
			row.push({ index: i, ratio: ratio });
			sum += ratio;
			finish(row, h, true);
			row = [];
			sum = 0;
			index++;
		}
		else {
			row.push({ index: i, ratio: ratio });
			sum += ratio;
		}
	}
	if (row.length) {
		var last = row.length;
		var last_fixed = last * extra + (last - 1) * gap;
		var fit = (width - last_fixed) / sum;
		var want_last = target * rhythm[index % rhythm.length];
		var stretch = row.length >= 2 && fit > 0 && fit <= want_last * 1.8;
		var h_last = stretch ? fit : Math.min(want_last, fit > 0 ? fit : want_last);
		if (!(h_last > 0)) { h_last = want_last; }
		finish(row, h_last, stretch);
	}
	return rows;
}

// Apply jawnosJustifiedRows (or a supplied row builder such as
// jawnosSalonRows) to the elements matching `selector` inside `container`: each element carries its own width/height ratio in `data-ar`.
// `extra` is the fixed horizontal chrome (padding+border) a card adds around
// its picture. Returns the rows that were applied.
function jawnosJustifyApply(container, selector, target, extra, rowsFn) {
	if (!container) { return []; }
	var width = container.clientWidth || 0;
	if (!(width > 0)) { return []; }
	var style = window.getComputedStyle ? getComputedStyle(container) : null;
	var pad = style ? ((parseFloat(style.paddingLeft) || 0) + (parseFloat(style.paddingRight) || 0)) : 0;
	var gap = style ? (parseFloat(style.columnGap) || parseFloat(style.gap) || 0) : 0;
	var avail = width - pad;
	if (!(avail > 0)) { return []; }
	var els = container.querySelectorAll(selector);
	var ratios = [];
	for (var i = 0; i < els.length; i++) {
		var r = parseFloat(els[i].getAttribute('data-ar'));
		ratios.push(r > 0 ? r : 1);
	}
	var rows = (typeof rowsFn == 'function' ? rowsFn : jawnosJustifiedRows)(ratios, avail, target, gap, extra || 0);
	for (var ri = 0; ri < rows.length; ri++) {
		var row = rows[ri];
		for (var k = 0; k < row.items.length; k++) {
			var item = row.items[k];
			var el = els[item.index];
			if (!el) { continue; }
			el.style.width = item.width + 'px';
			el.style.height = row.height + 'px';
		}
	}
	return rows;
}

function jawnosSalonApply(container, selector, target, extra) {
	return jawnosJustifyApply(container, selector, target, extra, jawnosSalonRows);
}

var tree = {};
var appointment_chronicler;
var appointment_windows = {};
var errorDotTimeout;
var errorInfo = [];
	// `!signatorial in window` parses as `(!signatorial) in window` and throws on
	// pages that never define it (the public homepage), so use typeof instead
	if (typeof signatorial === 'undefined' || !signatorial) {
		globalThis.signatorial = 'unknown';
	}
	// bti and bt are read by the ajaxSetup below. A layout that loads this file
	// before its own tab stamps (the locked page did) must not abort the whole
	// script here: a ReferenceError would leave every later handler unbound,
	// including the padlock's fingerprint button.
	if (typeof bti === 'undefined') { globalThis.bti = ''; }
	if (typeof bt === 'undefined') { globalThis.bt = ''; }

// The repaint work (the appointment chrons, the calculators, the little
// animations) only matters while the page is really being looked at. A hidden
// tab is the usual case; a fullscreen video is the other, and document.hidden
// stays false there - without this the chrons and the appointment poll keep
// churning behind the picture. Anything that must keep the app connected or
// aware (the websocket, the alarms, a recording in progress) must NOT be gated
// on this.
function jawn_resting() {
	return document.hidden || !!document.fullscreenElement || !!document.webkitFullscreenElement;
}
// The canvas printers are the heavy part: the timeline repaints its full
// surface on every appointment poll while it follows now, and the backdrop's
// watchdog reads pixels back. A window that is visible but unfocused (the
// person working in another app) has document.hidden false, yet nobody is
// looking at the canvas - pause the poll and resync on focus instead of
// burning a core behind the front window. Keep jawn_resting itself as the
// visibility test the socket retry rules expect.
function jawn_painting_resting() {
	if (jawn_resting()) { return true; }
	return typeof document !== 'undefined' && typeof document.hasFocus === 'function' && !document.hasFocus();
}
var jawn_was_painting_resting = jawn_painting_resting();
function jawn_paint_resume() {
	// back on screen or focused: paint the chrons at once, let the calculator
	// resync the view it stopped polling, and let the backdrop watchdog check
	// the pixels it skipped while nobody was looking
	appointment_chron();
	if (typeof calculator == 'function') { calculator(); }
	if (typeof backgroundWatchdog == 'function') { backgroundWatchdog(); }
}
function jawn_rest_change() {
	var resting = jawn_painting_resting();
	if (jawn_was_painting_resting && !resting) {
		jawn_paint_resume();
	}
	jawn_was_painting_resting = resting;
}
document.addEventListener('fullscreenchange', jawn_rest_change);
document.addEventListener('webkitfullscreenchange', jawn_rest_change);
document.addEventListener('visibilitychange', jawn_rest_change);
if (typeof window !== 'undefined' && window.addEventListener) {
	window.addEventListener('focus', jawn_rest_change);
	window.addEventListener('blur', jawn_rest_change);
}

$(document).ready(function() {
	appointment_chron();
});

$(document).on('keyup click change input', 'textarea, .text-editor', function() {
	var ta = $(this);
	var el = ta[0];
	if (el && el.tagName == 'TEXTAREA') {
		if (ta.val() == '') {
			ta.height(30);
			if (typeof chatKeepPinned === 'function') { chatKeepPinned(); }
			return;
		}
		// Grow only by the overflow. scrollHeight and clientHeight both count the
		// padding, so their difference is the real content overflow; the old pass
		// set the box's height to scrollHeight and so added the padding again on
		// every keyup, which is what made the box crawl open.
		var overflow = el.scrollHeight - el.clientHeight;
		if (overflow <= 1) { return; }
		var style = window.getComputedStyle(el);
		var pad = (parseFloat(style.paddingTop) || 0) + (parseFloat(style.paddingBottom) || 0);
		var target;
		if (style.boxSizing == 'border-box') {
			target = el.getBoundingClientRect().height + overflow;
		}
		else {
			target = (parseFloat(style.height) || (el.clientHeight - pad)) + overflow;
		}
		var max = parseFloat(style.maxHeight);
		if (!isNaN(max) && max > 0) { target = Math.min(target, max); }
		el.style.height = target + 'px';
		// the Chat thread follows its composer: a growing box must not swallow
		// the newest bubbles
		if (typeof chatKeepPinned === 'function') { chatKeepPinned(); }
		return;
	}
	var scrollHeight = el.scrollHeight;
	var height = ta.height();
	if (scrollHeight > (height + 5) || scrollHeight < (height - 5)) {
		if (scrollHeight < 700) {
			ta.height(scrollHeight);
		}
	}
	if (ta.val() == '') {
		ta.height(30);
	}
});


// Everything that paints time shares one second tick. The appointment clocks
// and the duration readouts used to run two separate 1 Hz intervals, each
// walking its own DOM; a page with both paid twice. A hidden page (or one
// covered by a fullscreen video) paints nothing.
var jawnos_tick_jobs = {};
function jawnos_tick_register(name, fn) {
	jawnos_tick_jobs[name] = fn;
	if (!appointment_chronicler) {
		appointment_chronicler = setInterval(function(){
			if (jawn_resting()) { return; }
			for (var key in jawnos_tick_jobs) {
				try { jawnos_tick_jobs[key](); } catch (e) {}
			}
		},1000);
	}
}

// The 1 Hz walk reads every .since/.time on the page. Wrapping each one, and
// climbing to its window for the display's saved preference, is the expensive
// part - and a clock does not move between ticks. Do that once and keep the
// list until the page's nodes change, so an idle second touches only the text
// that actually moved.
var jawnosChronNodes = null;
function jawnosChronDirty() { jawnosChronNodes = null; }
// The roots the clock paints. A predicted window is a closed shadow tree, so a
// document lookup cannot see its clock; the press preview keeps the scope it
// built on the host, and walking that scope as well is what lets the picture
// read its relative times on this second instead of the second it was taken.
function jawnosChronRoots() {
	var roots = [];
	if (typeof document == 'undefined') { return roots; }
	roots.push(document);
	if (!document.querySelectorAll) { return roots; }
	var ghosts = document.querySelectorAll('.jawnos_emerge_ghost');
	for (var g = 0; g < ghosts.length; g++) {
		if (ghosts[g] && ghosts[g].jawnosEmergeScope) { roots.push(ghosts[g].jawnosEmergeScope); }
	}
	return roots;
}
function jawnosChronNodeList() {
	if (jawnosChronNodes) { return jawnosChronNodes; }
	var nodes = [];
	var roots = jawnosChronRoots();
	for (var r = 0; r < roots.length; r++) {
		$(roots[r]).find('.since, .time').each(function(i, el) {
			var j = $(el);
			nodes.push({ j: j, app: j.closest('.wind').attr('app') || '' });
		});
	}
	jawnosChronNodes = nodes;
	return nodes;
}
(function jawnosChronWatch() {
	if (typeof MutationObserver !== 'function' || typeof document === 'undefined') { return; }
	var observer = new MutationObserver(function(mutations) {
		for (var m = 0; m < mutations.length; m++) {
			var lists = [mutations[m].addedNodes, mutations[m].removedNodes];
			for (var l = 0; l < lists.length; l++) {
				for (var n = 0; n < lists[l].length; n++) {
					// a clock rewriting its own text adds a text node, not a clock
					if (lists[l][n].nodeType === 1) { jawnosChronNodes = null; return; }
				}
			}
		}
	});
	var watch = function() {
		if (document.body) { observer.observe(document.body, { childList: true, subtree: true }); }
	};
	if (document.readyState == 'loading') { document.addEventListener('DOMContentLoaded', watch); }
	else { watch(); }
})();

function appointment_chron() {
	jawnosChronDirty();
	time_updater();
	// durations share the same tick; give them a pass here too so a freshly
	// loaded details panel wears its saved reading at once
	if (typeof jawnosDurationTick === 'function') { jawnosDurationTick(); }
	jawnos_tick_register('time', time_updater);
	function time_updater() {
		var now = Date.now();
		var nodes = jawnosChronNodeList();
		for (var n = 0; n < nodes.length; n++) {
			var header = nodes[n].j;
			if (!header[0]) { continue; }
			var mode = header.attr('mode');
			var timestamp = header.attr('timestamp');
			var display = nodes[n].app;
			var saved_mode = timeDisplaySaved(display);
			if (saved_mode == 'dynamic' || saved_mode == 'hours' || saved_mode == 'minutes' || saved_mode == 'fixed') {
				if (mode != saved_mode) {
					mode = saved_mode;
					header.attr('mode', saved_mode);
				}
			}

			if (mode == 'fixed') {
				// Fixed times never change, so paint one and skip the element for a
				// while. Clicking the element drops next_check, so the toggle back to
				// fixed paints straight away instead of waiting out this hour.
				var next_check = numeral(header.attr('next_check')).value();
				if (next_check && next_check > now) { continue; }
				if (!header.attr('formatted_time')) {
					header.attr('formatted_time', fixedTimeString(numeral(timestamp).value()));
				}
				if (header.is('input') && !header.hasClass('editing')) {
					header.val(header.attr('formatted_time')).css({'background-color': 'var(--time-fixed)'});
				}
				else if (header.hasClass('editing')) {
					header.css({'background-color': 'var(--time-fixed)'})
				}
				else {
					if (header.text() != header.attr('formatted_time')) { header.text(header.attr('formatted_time')); }
				}
				header.attr('next_check', now + 3600000);
			}
			else if (mode == 'hours' || mode == 'minutes') {
				// The same span read in one unit: 130h 10m, or 7810m 22s.
				var unit_text = mode == 'hours' ? quality_inventory_hours(timestamp) : quality_inventory_minutes(timestamp);
				if (header.is('input') && !header.hasClass('editing')) {
					if (header.val() != unit_text) { header.val(unit_text); }
					if (header[0] && header[0].style && header[0].style.backgroundColor) { header.css({'background-color': ''}); }
				}
				else if (header.hasClass('editing')) {
					if (header[0] && header[0].style && header[0].style.backgroundColor) { header.css({'background-color': ''}); }
					continue;
				}
				else {
					if (header.text() != unit_text) { header.text(unit_text); }
				}
				if (header.attr('mode') != mode) { header.attr('mode', mode); }
			}
			else {
				// Dynamic times read "in 3m 12s" or "3d 4h ago", so they are worked out
				// every second -- the DOM is only touched when the text really changed.
				if (header.is('input') && !header.hasClass('editing')) {
					var value = quality_inventory(timestamp);
					if (header.val() != value) { header.val(value); }
					if (header[0] && header[0].style && header[0].style.backgroundColor) { header.css({'background-color': ''}); }
				}
				else if (header.hasClass('editing')) {
					if (header[0] && header[0].style && header[0].style.backgroundColor) { header.css({'background-color': ''}); }
					if (header.attr('mode') != 'dynamic') { header.attr('mode', 'dynamic'); }
					// while typing, keep repainting so it settles as soon as they stop
					continue;
				}
				else {
					var text = quality_inventory(timestamp);
					if (header.text() != text) { header.text(text); }
				}
				if (header.attr('mode') != 'dynamic') { header.attr('mode', 'dynamic'); }
			}

		}
	}
}

